"""Versioned HTTP access to live Harmoni services and private review."""

from collections import defaultdict, deque
from collections.abc import Callable
import hashlib
import hmac
import inspect
import json
import logging
import os
import re
import sqlite3
from threading import Lock
from time import monotonic
from typing import Annotated, Awaitable, Literal, TypeVar
from urllib.parse import urlsplit

from fastapi import APIRouter, Depends, HTTPException, Query, Request, Response, WebSocket
from pydantic import BaseModel, ConfigDict, Field, StringConstraints, model_validator
from starlette.concurrency import run_in_threadpool

from clip_result import PassageClip
from service_store import DomainError, Language, Record, ServiceStore


READER_COOKIE = "harmoni_reader"
VERIFIER_COOKIE = "harmoni_verifier"
# Browsers cap persistent cookies. Renew on each successful session check, independently of the grant.
VERIFIER_COOKIE_SECONDS = 400 * 86400
VERIFIER_BASE_URL = "https://harmoni-verifier-gpbb.justhalf.page/"
ActionId = Annotated[str, StringConstraints(min_length=1, max_length=100)]
PassageText = Annotated[str, StringConstraints(max_length=20000)]
Clip = PassageClip | tuple[bytes, Literal["ready", "partial", "pending", "unavailable"]] | None
ClipProvider = Callable[[str, str, int], Clip | Awaitable[Clip]]
Result = TypeVar("Result")
logger = logging.getLogger("harmoni")


ProducerGrants = dict[str, tuple[str, frozenset[str]]]


def load_producer_grants() -> ProducerGrants:
    """Read SHA-256 token digests, producer IDs, and explicitly assigned service IDs."""
    configured = json.loads(os.environ.get("HARMONI_PRODUCER_GRANTS", "{}"))
    grants: ProducerGrants = {}
    for digest, grant in configured.items():
        if not re.fullmatch(r"[a-f0-9]{64}", digest):
            raise ValueError("Invalid producer token digest.")
        producer_id, services = grant["producer_id"], grant["services"]
        if not isinstance(producer_id, str) or not producer_id or not isinstance(services, list) or not all(
            isinstance(service, str) and service for service in services
        ):
            raise ValueError("Invalid producer grant.")
        grants[digest] = (producer_id, frozenset(services))
    return grants


def _verify_producer(request: Request, grants: ProducerGrants, service_id: str) -> str:
    prefix, _, token = request.headers.get("authorization", "").partition(" ")
    if prefix.lower() != "bearer" or not token:
        raise HTTPException(401, "Producer authorization required.")
    requested = hashlib.sha256(token.encode()).hexdigest()
    for configured, (producer_id, services) in grants.items():
        if hmac.compare_digest(requested, configured) and service_id in services:
            return producer_id
    raise HTTPException(403, "Producer is not assigned to this service.")


def viewer_identity(connection: Request | WebSocket) -> str | None:
    return connection.cookies.get(READER_COOKIE)


def verifier_identity(connection: Request | WebSocket) -> str | None:
    return connection.cookies.get(VERIFIER_COOKIE)


def same_origin(connection: Request | WebSocket) -> bool:
    if connection.headers.get("sec-fetch-site") in ("cross-site", "same-site"):
        return False
    origin = connection.headers.get("origin")
    if origin is None:
        return True
    try:
        url = urlsplit(origin)
    except ValueError:
        return False
    return (
        url.scheme in ("http", "https")
        and url.netloc.casefold() == connection.headers.get("host", "").casefold()
        and not (connection.url.scheme in ("https", "wss") and url.scheme != "https")
    )


def check_write_origin(request: Request) -> None:
    if not same_origin(request):
        raise HTTPException(status_code=403, detail={"message": "Open Harmoni from its own address."})


def _secure_cookie(request: Request) -> bool:
    return request.url.scheme == "https" or request.url.hostname in {
        "harmoni-gpbb.justhalf.page", "harmoni-verifier-gpbb.justhalf.page",
    }


def _set_cookie(request: Request, response: Response, name: str, value: str, seconds: int) -> None:
    response.set_cookie(name, value, max_age=seconds, httponly=True, samesite="strict", secure=_secure_cookie(request))


def _uncache(response: Response) -> None:
    response.headers["Cache-Control"] = "no-store"
    response.headers["Referrer-Policy"] = "no-referrer"
    response.headers["Cross-Origin-Resource-Policy"] = "same-origin"


def domain_http_error(error: DomainError) -> HTTPException:
    headers = {"Cache-Control": "no-store"}
    if "retry_after" in error.detail:
        headers["Retry-After"] = str(error.detail["retry_after"])
    return HTTPException(status_code=error.status, detail=error.detail, headers=headers)


def _call(operation: Callable[..., Result], *args: object, **kwargs: object) -> Result:
    try:
        return operation(*args, **kwargs)
    except DomainError as error:
        raise domain_http_error(error) from error
    except sqlite3.Error as error:
        logger.error("Harmoni storage failure (%s)", type(error).__name__)
        raise HTTPException(status_code=503, detail={"message": "Service storage is temporarily unavailable."}) from error


class PrepareIn(BaseModel):
    name: str = Field(min_length=1, max_length=100)
    expected_sequence: int | None = Field(default=None, ge=0)


class VerifierIn(BaseModel):
    name: str = Field(min_length=1, max_length=100)


class InviteIn(BaseModel):
    verifier_id: str = Field(min_length=1, max_length=100)
    purpose: Literal["first_access", "device_sign_in"] | None = None
    action_id: ActionId | None = None


class ReplaceInviteIn(BaseModel):
    action_id: ActionId
    expected_version: int = Field(ge=0)
    all_pending: bool = False


class UpdateVerifierIn(BaseModel):
    model_config = ConfigDict(extra="forbid")
    name: str | None = Field(default=None, min_length=1, max_length=100)
    archived: bool | None = None
    expected_version: int = Field(ge=0)

    @model_validator(mode="after")
    def one_change(self) -> "UpdateVerifierIn":
        if (self.name is None) == (self.archived is None):
            raise ValueError("Choose a name change, archive, or restore.")
        return self


class CodeIn(BaseModel):
    code: str = Field(min_length=1, max_length=100)


class ResolveIn(BaseModel):
    passphrase: str | None = Field(default=None, max_length=256)
    service_id: str | None = Field(default=None, max_length=100)
    join: bool = False


class CorrectionIn(BaseModel):
    model_config = ConfigDict(extra="forbid")

    base_revision: int = Field(ge=1)
    changes: dict[Literal["id", "en"], PassageText] = Field(min_length=1, max_length=2)
    action_id: ActionId
    case_id: str | None = Field(default=None, max_length=100)
    case_version: int | None = Field(default=None, ge=0)
    suggestion_id: str | None = Field(default=None, max_length=100)

    @model_validator(mode="after")
    def paired_case(self) -> "CorrectionIn":
        if (self.case_id is None) != (self.case_version is None):
            raise ValueError("A review case and its version must be submitted together.")
        return self


def _language(value: object) -> Language:
    if value is None or value in ("id", "en", "both"):
        return value
    if isinstance(value, (list, tuple, set)) and all(item in ("id", "en") for item in value):
        fields = set(value)
        if not fields:
            return None
        if len(fields) == 2:
            return "both"
        return fields.pop()
    raise ValueError("Choose Indonesian, English, both or neither.")


class FlagIn(BaseModel):
    model_config = ConfigDict(extra="forbid")

    observed_revision: int = Field(ge=1)
    action_id: ActionId
    language: Language = None
    edition_id: str | None = Field(default=None, max_length=100)

    @model_validator(mode="before")
    @classmethod
    def normalize_target(cls, value: object) -> object:
        if not isinstance(value, dict):
            return value
        data = dict(value)
        if "language" in data:
            data["language"] = _language(data["language"])
        if "target" in data:
            target = _language(data.pop("target"))
            if "language" in data and data["language"] != target:
                raise ValueError("The report applies to a single language selection.")
            data["language"] = target
        return data


class SuggestionInput(BaseModel):
    model_config = ConfigDict(extra="forbid")
    external_id: Annotated[str, Field(min_length=1, max_length=180)]
    passage_id: ActionId
    base_revision: int = Field(ge=1)
    changes: dict[Literal["id", "en"], Annotated[str, StringConstraints(
        strip_whitespace=True, min_length=1, max_length=16000,
    )]] = Field(min_length=1, max_length=2)
    rationale: Annotated[str, Field(max_length=2048)] | None = None


class SuggestionDecision(BaseModel):
    model_config = ConfigDict(extra="forbid")
    action_id: ActionId


class DispositionIn(BaseModel):
    state: Literal["resolved", "dismissed"]
    version: int = Field(ge=0)
    action_id: ActionId


class _AttemptLimit:
    """Bound in-process abuse buckets without retaining request contents."""

    def __init__(self, limit: int, seconds: int) -> None:
        self.limit = limit
        self.seconds = seconds
        self.attempts: dict[str, deque[float]] = defaultdict(deque)
        self.lock = Lock()

    def check(self, request: Request) -> None:
        key = request.client.host if request.client else "unknown"
        now = monotonic()
        with self.lock:
            if len(self.attempts) >= 1024 and key not in self.attempts:
                for address, attempts in list(self.attempts.items()):
                    if not attempts or now - attempts[-1] >= self.seconds:
                        del self.attempts[address]
                if len(self.attempts) >= 1024:
                    key = "overflow"
            attempts = self.attempts[key]
            while attempts and now - attempts[0] >= self.seconds:
                attempts.popleft()
            if len(attempts) >= self.limit:
                seconds = max(1, int(self.seconds - (now - attempts[0])) + 1)
                raise domain_http_error(DomainError(429, "Too many attempts. Try again shortly.", retry_after=seconds))
            attempts.append(now)


def make_service_router(
    store: ServiceStore, verify_admin: Callable, get_passphrase: Callable[[], str | None] | None,
    get_run_id: Callable[[], str], *, clip_provider: ClipProvider | None = None,
    verifier_base_url: str = VERIFIER_BASE_URL,
    on_reader_resolved: Callable[[str, str], None] | None = None,
) -> APIRouter:
    verifier_url = urlsplit(verifier_base_url)
    if (verifier_url.scheme not in ("http", "https") or not verifier_url.hostname
            or verifier_url.username is not None or verifier_url.query or verifier_url.fragment):
        raise ValueError("Configure a public Verifier URL without credentials, query or fragment.")
    router = APIRouter(dependencies=[Depends(_uncache), Depends(check_write_origin)])
    admin_auth = [Depends(verify_admin)]
    verifier_attempts = _AttemptLimit(12, 60)
    reader_attempts = _AttemptLimit(16, 60)

    @router.get("/api/admin/services", dependencies=admin_auth)
    def list_services() -> Record:
        run_id = get_run_id()
        return {"services": _call(store.services, run_id, include_service_day=True), "run": _call(store.status, run_id)}

    @router.post("/api/admin/services", status_code=201, dependencies=admin_auth)
    def prepare_service(body: PrepareIn) -> object:
        return _call(store.prepare_service, body.name, run_id=get_run_id(), expected_sequence=body.expected_sequence)

    @router.get("/api/admin/services/{service_id}", dependencies=admin_auth)
    def service_detail(service_id: str) -> Record:
        return _call(store.service, service_id)

    @router.get("/api/admin/verifiers", dependencies=admin_auth)
    def roster() -> Record:
        return {"verifiers": _call(store.verifiers)}

    @router.post("/api/admin/verifiers", status_code=201, dependencies=admin_auth)
    def add_verifier(body: VerifierIn, response: Response) -> object:
        result = _call(store.add_verifier, body.name)
        if not result["created"]:
            response.status_code = 200
        return result

    @router.get("/api/admin/verifiers/{verifier_id}/usage", dependencies=admin_auth)
    def verifier_usage(verifier_id: str) -> Record:
        return _call(store.verifier_usage, verifier_id)

    @router.patch("/api/admin/verifiers/{verifier_id}", dependencies=admin_auth)
    def update_verifier(verifier_id: str, body: UpdateVerifierIn) -> Record:
        return _call(store.update_verifier, verifier_id, body.expected_version, name=body.name, archived=body.archived)

    @router.delete("/api/admin/verifiers/{verifier_id}", status_code=204, dependencies=admin_auth)
    def delete_verifier(verifier_id: str, expected_version: int = Query(ge=0)) -> None:
        _call(store.delete_verifier, verifier_id, expected_version)

    # Roster access exists before a service is prepared. Use separate endpoints
    # so a missing or stale service ID can never widen a legacy invitation.
    @router.get("/api/admin/verifier-access", dependencies=admin_auth)
    def roster_access() -> Record:
        return {**_call(store.invitations, None), "verifier_base_url": verifier_base_url}

    @router.post("/api/admin/verifier-access/invitations", status_code=201, dependencies=admin_auth)
    def issue_roster_invitation(body: InviteIn, response: Response) -> Record:
        result = _call(store.invite, None, body.verifier_id, purpose=body.purpose, action_id=body.action_id)
        if not result["created"]:
            response.status_code = 200
        return result

    @router.post("/api/admin/verifier-access/invitations/{invitation_id}/reveal", dependencies=admin_auth)
    def reveal_roster_invitation(invitation_id: str) -> Record:
        return _call(store.reveal_invitation, None, invitation_id)

    @router.post("/api/admin/verifier-access/invitations/{invitation_id}/replace", dependencies=admin_auth)
    def replace_roster_invitation(invitation_id: str, body: ReplaceInviteIn) -> Record:
        return _call(store.replace_invitation, None, invitation_id, **body.model_dump())

    @router.delete("/api/admin/verifier-access/invitations/{invitation_id}", status_code=204, dependencies=admin_auth)
    def withdraw_roster_invitation(invitation_id: str, expected_version: int = Query(ge=0)) -> None:
        _call(store.withdraw_invitation, None, invitation_id, expected_version=expected_version)

    @router.delete("/api/admin/verifier-access/assignments/{assignment_id}", status_code=204, dependencies=admin_auth)
    def end_roster_access(assignment_id: str) -> None:
        _call(store.revoke_assignment, None, assignment_id)

    @router.delete("/api/admin/verifier-access/assignments/{assignment_id}/sessions/{session_id}",
                   status_code=204, dependencies=admin_auth)
    def revoke_roster_device(assignment_id: str, session_id: str) -> None:
        _call(store.revoke_device, None, assignment_id, session_id)

    @router.delete(
        "/api/admin/services/{service_id}/verifiers/{verifier_id}/list-entry", status_code=204, dependencies=admin_auth,
    )
    def dismiss_verifier(service_id: str, verifier_id: str) -> None:
        _call(store.dismiss_verifier, service_id, verifier_id)

    @router.get("/api/admin/services/{service_id}/invitations", dependencies=admin_auth)
    def invites(service_id: str) -> Record:
        return {**_call(store.invitations, service_id), "verifier_base_url": verifier_base_url,
                "dismissed_verifier_ids": _call(store.dismissed_verifiers, service_id)}

    @router.post("/api/admin/services/{service_id}/invitations", status_code=201, dependencies=admin_auth)
    def invite(service_id: str, body: InviteIn, response: Response) -> Record:
        result = _call(store.invite, service_id, body.verifier_id, purpose=body.purpose, action_id=body.action_id)
        if not result.get("created"):
            response.status_code = 200
        return result

    @router.post("/api/admin/services/{service_id}/invitations/{invitation_id}/reveal", dependencies=admin_auth)
    def reveal(service_id: str, invitation_id: str) -> Record:
        return _call(store.reveal_invitation, service_id, invitation_id)

    @router.post("/api/admin/services/{service_id}/invitations/{invitation_id}/replace", dependencies=admin_auth)
    def replace(service_id: str, invitation_id: str, body: ReplaceInviteIn) -> Record:
        return _call(store.replace_invitation, service_id, invitation_id, **body.model_dump())

    @router.delete("/api/admin/services/{service_id}/invitations/{invitation_id}", status_code=204, dependencies=admin_auth)
    def withdraw(service_id: str, invitation_id: str, expected_version: int | None = Query(default=None, ge=0),
                 all_pending: bool = False) -> None:
        _call(store.withdraw_invitation, service_id, invitation_id,
              expected_version=expected_version, all_pending=all_pending)

    @router.delete("/api/admin/services/{service_id}/assignments/{assignment_id}", status_code=204, dependencies=admin_auth)
    def revoke(service_id: str, assignment_id: str) -> None:
        _call(store.revoke_assignment, service_id, assignment_id)

    @router.delete(
        "/api/admin/services/{service_id}/assignments/{assignment_id}/sessions/{session_id}",
        status_code=204, dependencies=admin_auth,
    )
    def revoke_device(service_id: str, assignment_id: str, session_id: str) -> None:
        _call(store.revoke_device, service_id, assignment_id, session_id)

    @router.post("/api/viewer/resolve")
    def resolve(body: ResolveIn, request: Request, response: Response) -> object:
        identity = viewer_identity(request)
        if body.passphrase is not None:
            try:
                identity = _call(store.issue_reader, identity, passphrase=body.passphrase, get_passphrase=get_passphrase)
            except HTTPException as error:
                if error.status_code == 401:
                    reader_attempts.check(request)
                raise
            _set_cookie(request, response, READER_COOKIE, identity, store.reader_lifetime_seconds)
        try:
            resolution = _call(store.resolve_reader, identity, body.service_id, join=body.join)
            if on_reader_resolved and identity:
                on_reader_resolved(identity, resolution["phase"])
            return resolution
        except HTTPException as error:
            if error.status_code == 401 and not body.join and body.passphrase is None:
                return {"phase": "auth", "service": None, "services": [], "current_service": None}
            raise

    def reader_snapshot(request: Request, service_id: str) -> Record:
        with store.transaction(write=False) as db:
            store.authorize_reader(viewer_identity(request), service_id, db)
            return store.snapshot(service_id, db)

    @router.get("/api/viewer/services/{service_id}/snapshot")
    def get_reader_snapshot(request: Request, service_id: str) -> object:
        return _call(reader_snapshot, request, service_id)

    def reader_events(request: Request, service_id: str, after: int) -> Record:
        with store.transaction(write=False) as db:
            store.authorize_reader(viewer_identity(request), service_id, db)
            return {"events": store.events(service_id, after, db)}

    @router.get("/api/viewer/services/{service_id}/events")
    def get_reader_events(request: Request, service_id: str, after: int = Query(ge=0)) -> object:
        return _call(reader_events, request, service_id, after)

    @router.post("/api/viewer/services/{service_id}/passages/{passage_id}/flags")
    def viewer_flag(request: Request, service_id: str, passage_id: str, body: FlagIn) -> object:
        return _call(
            store.report_flag, viewer_identity(request), service_id, passage_id, body.observed_revision,
            body.action_id, body.language, edition_id=body.edition_id,
        )

    @router.post("/api/verifier/invitations/preview")
    def preview(request: Request, body: CodeIn) -> object:
        try:
            return _call(store.preview_invitation, body.code)
        except HTTPException as error:
            if error.status_code == 404:
                verifier_attempts.check(request)
            raise

    @router.post("/api/verifier/invitations/accept")
    def accept(request: Request, response: Response, body: CodeIn) -> object:
        try:
            token, assignment = _call(store.accept_invitation, body.code)
        except HTTPException as error:
            if error.status_code == 404:
                verifier_attempts.check(request)
            raise
        _set_cookie(request, response, VERIFIER_COOKIE, token, VERIFIER_COOKIE_SECONDS)
        return assignment

    @router.get("/api/verifier/session")
    def verifier_session(request: Request, response: Response) -> object:
        token = verifier_identity(request)
        assignment = _call(store.verifier_assignment, token)
        if token and assignment["expires_at"] is None:
            _set_cookie(request, response, VERIFIER_COOKIE, token, VERIFIER_COOKIE_SECONDS)
        return assignment

    @router.post("/api/verifier/logout", status_code=204)
    def logout(request: Request, response: Response) -> None:
        _call(store.sign_out_verifier, verifier_identity(request))
        response.delete_cookie(VERIFIER_COOKIE, httponly=True, samesite="strict", secure=_secure_cookie(request))

    def verifier_snapshot(request: Request, service_id: str) -> Record:
        with store.transaction(write=False) as db:
            store.verifier_assignment(verifier_identity(request), service_id, db)
            return store.snapshot(service_id, db)

    @router.get("/api/verifier/services/{service_id}/snapshot")
    def get_verifier_snapshot(request: Request, service_id: str) -> object:
        return _call(verifier_snapshot, request, service_id)

    def verifier_events(request: Request, service_id: str, after: int) -> Record:
        with store.transaction(write=False) as db:
            store.verifier_assignment(verifier_identity(request), service_id, db)
            return {"events": store.events(service_id, after, db)}

    @router.get("/api/verifier/services/{service_id}/events")
    def get_verifier_events(request: Request, service_id: str, after: int = Query(ge=0)) -> object:
        return _call(verifier_events, request, service_id, after)

    @router.post("/api/verifier/services/{service_id}/passages/{passage_id}/corrections")
    def correction(request: Request, service_id: str, passage_id: str, body: CorrectionIn) -> object:
        return _call(
            store.correct, verifier_identity(request), service_id, passage_id, body.base_revision, body.changes,
            body.action_id, case_id=body.case_id, case_version=body.case_version,
            suggestion_id=body.suggestion_id,
        )

    @router.get("/api/verifier/services/{service_id}/actions/{action_id}")
    def receipt(request: Request, service_id: str, action_id: str) -> object:
        return _call(store.correction_receipt, verifier_identity(request), service_id, action_id)

    @router.get("/api/verifier/services/{service_id}/suggestions")
    def suggestions(request: Request, service_id: str) -> Record:
        return {"suggestions": _call(store.suggestions, verifier_identity(request), service_id)}

    @router.post("/api/verifier/services/{service_id}/suggestions/{suggestion_id}/{decision}")
    def decide_suggestion(
        request: Request, service_id: str, suggestion_id: str, decision: Literal["accept", "dismiss"],
        body: SuggestionDecision,
    ) -> Record:
        return _call(store.decide_suggestion, verifier_identity(request), service_id, suggestion_id,
                     body.action_id, decision)

    producer_grants = load_producer_grants()
    if producer_grants:
        @router.get("/api/producer/services/{service_id}/passages")
        def producer_passages(request: Request, service_id: str, after: int = Query(0, ge=0)) -> Record:
            _verify_producer(request, producer_grants, service_id)
            return _call(store.producer_passages, service_id, after)

        @router.post("/api/producer/services/{service_id}/suggestions")
        def suggest(request: Request, service_id: str, body: SuggestionInput) -> Record:
            producer_id = _verify_producer(request, producer_grants, service_id)
            return _call(store.submit_suggestion, service_id, producer_id, **body.model_dump())

    @router.get("/api/verifier/services/{service_id}/flags")
    def review_queue(request: Request, service_id: str) -> Record:
        return {"cases": _call(store.flag_cases, verifier_identity(request), service_id)}

    @router.post("/api/verifier/services/{service_id}/passages/{passage_id}/flags")
    def verifier_flag(request: Request, service_id: str, passage_id: str, body: FlagIn) -> object:
        return _call(
            store.report_flag, verifier_identity(request), service_id, passage_id, body.observed_revision,
            body.action_id, body.language, source="verifier", edition_id=body.edition_id,
        )

    @router.post("/api/verifier/services/{service_id}/flags/{case_id}/disposition")
    def disposition(request: Request, service_id: str, case_id: str, body: DispositionIn) -> object:
        return _call(
            store.dispose_flag, verifier_identity(request), service_id, case_id, body.version, body.state, body.action_id,
        )

    @router.get("/api/verifier/services/{service_id}/passages/{passage_id}/clip")
    async def clip(request: Request, service_id: str, passage_id: str, context: int = Query(default=1, ge=0, le=10)) -> Response:
        token = verifier_identity(request)
        await run_in_threadpool(_call, store.verifier_assignment, token, service_id)
        await run_in_threadpool(_call, store.passage_detail, service_id, passage_id)
        result = await run_in_threadpool(clip_provider, service_id, passage_id, context) if clip_provider else None
        if inspect.isawaitable(result):
            result = await result
        await run_in_threadpool(_call, store.verifier_assignment, token, service_id)
        data, state = result if result is not None else (b"", "unavailable")
        headers = {"X-Clip-State": state, "Cache-Control": "no-store", "Cross-Origin-Resource-Policy": "same-origin"}
        if isinstance(result, PassageClip) and result.reason == "size_limit":
            headers["X-Clip-Context-Available"] = "false"
        if isinstance(result, PassageClip):
            headers.update(result.headers())
        if state == "pending":
            raise HTTPException(status_code=409, detail={"message": "The recording clip is still being prepared."}, headers=headers)
        if state == "unavailable" or not data:
            raise HTTPException(status_code=404, detail={"message": "No audio is available for this passage."}, headers=headers)
        return Response(data, media_type="audio/wav", headers=headers)

    return router
