"""Service-scoped HTTP routes for private editorial review and archive handoff."""

import hashlib
import hmac
import json
import os
import re
import sqlite3
from collections.abc import Awaitable, Callable
from email.headerregistry import Address
from typing import Annotated, Any, Literal

from fastapi import APIRouter, HTTPException, Query, Request, Response
from fastapi.routing import APIRoute
from pydantic import BaseModel, ConfigDict, Field, ValidationError, field_validator, model_validator

from hosted_archive import ArchiveTransfer, MAX_WIRE_BYTES, PROTOCOL_VERSION, sign, verify
from hosted_editorial import HostedError, HostedStore, canonical_json
from service_api import FlagIn, domain_http_error, verifier_identity, viewer_identity, same_origin
from service_store import DomainError

ID = Annotated[str, Field(min_length=1, max_length=180)]
EDIT = Annotated[str, Field(min_length=1, max_length=16000)]
ProducerGrants = dict[str, tuple[str, frozenset[str]]]


class PrivateRoute(APIRoute):
    def get_route_handler(self) -> Callable[[Request], Awaitable[Response]]:
        route = super().get_route_handler()

        async def handle(request: Request) -> Response:
            try:
                if not request.url.path.startswith("/api/archive/"):
                    _verify_same_origin(request)
                response = await route(request)
            except DomainError as exc:
                raise domain_http_error(exc) from exc
            except HostedError as exc:
                raise HTTPException(exc.status, exc.detail, headers={"Cache-Control": "no-store"}) from exc
            except sqlite3.OperationalError as exc:
                raise HTTPException(503, "Service storage is temporarily unavailable.",
                                    headers={"Cache-Control": "no-store", "Retry-After": "3"}) from exc
            response.headers["Cache-Control"] = "no-store"
            response.headers["Cross-Origin-Resource-Policy"] = "same-origin"
            response.headers["Referrer-Policy"] = "no-referrer"
            return response

        return handle


def _verify_same_origin(request: Request) -> None:
    if not same_origin(request):
        raise HostedError(403, "The request is from another origin.")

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
        raise HostedError(401, "Producer authorization required.")
    requested = hashlib.sha256(token.encode()).hexdigest()
    for configured, (producer_id, services) in grants.items():
        if hmac.compare_digest(requested, configured) and service_id in services:
            return producer_id
    raise HostedError(403, "Producer is not assigned to this service.")


class Action(BaseModel):
    model_config = ConfigDict(extra="forbid")
    action_id: ID


class Subscribe(Action):
    email: str = Field(max_length=254)
    consent: Literal[True]

    @field_validator("email")
    @classmethod
    def normalize_address(cls, raw: str) -> str:
        try:
            address = Address(addr_spec=raw.strip())
            domain = address.domain.encode("idna").decode()
            if not address.username or len(address.username.encode()) > 64 or "." not in domain:
                raise ValueError
            if not all(re.fullmatch(r"[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?", part)
                       for part in domain.split(".")):
                raise ValueError
            return Address(username=address.username, domain=domain.lower()).addr_spec
        except (UnicodeError, ValueError) as exc:
            raise ValueError("Enter a valid email address.") from exc


class Cancel(BaseModel):
    cancel_token: ID


class LanguageEdit(BaseModel):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)
    id: EDIT | None = None
    en: EDIT | None = None

    @model_validator(mode="after")
    def require_changes(self) -> "LanguageEdit":
        if not (self.id or self.en) or any(getattr(self, key) is None for key in self.model_fields_set & {"id", "en"}):
            raise ValueError("Enter the changed Indonesian and/or English wording.")
        return self


class PassageEdit(LanguageEdit):
    passage_id: ID


class DraftEdit(Action):
    base_revision: int = Field(ge=1)
    changes: list[PassageEdit] = Field(max_length=100)
    case_id: ID | None = None
    case_version: int | None = Field(default=None, ge=0)
    suggestion_id: ID | None = None

    @model_validator(mode="after")
    def check_payload(self) -> "DraftEdit":
        if (self.case_id is None) != (self.case_version is None):
            raise ValueError("The case and its disposition version are required together.")
        if not self.changes and self.case_id is None:
            raise ValueError("Enter a passage change or resolve a report.")
        if len({change.passage_id for change in self.changes}) != len(self.changes):
            raise ValueError("Each passage can be changed once per action.")
        return self


class PublishEdition(Action):
    base_revision: int = Field(ge=1)
    confirm: Literal[True]
    resend: bool = False


class SuggestionInput(BaseModel):
    model_config = ConfigDict(extra="forbid")
    external_id: ID
    passage_id: ID
    base_revision: int = Field(ge=1)
    changes: LanguageEdit
    rationale: Annotated[str, Field(max_length=2048)] | None = None


class SuggestionDecision(Action):
    draft_id: ID | None = None
    base_revision: int | None = Field(default=None, ge=1)

    @model_validator(mode="after")
    def check_payload(self) -> "SuggestionDecision":
        if (self.draft_id is None) != (self.base_revision is None):
            raise ValueError("The draft and its revision are required together.")
        return self


class HostedFlag(FlagIn):
    action_id: ID
    edition_id: ID | None = None


class Envelope(BaseModel):
    model_config = ConfigDict(extra="forbid")
    version: Literal[PROTOCOL_VERSION]
    sequence: int = Field(ge=1)
    service_id: ID
    component: str = Field(pattern=r"^(?:day|transcript|eligibility|audio(?::[A-Za-z0-9-]{1,180})?)$")
    sha256: str = Field(pattern=r"^[a-f0-9]{64}$")
    payload: dict[str, Any]


def _pdf(content: bytes, *, inline: bool = False) -> Response:
    disposition = "inline" if inline else "attachment"
    return Response(content, media_type="application/pdf",
                    headers={"Content-Disposition": f'{disposition}; filename="GPBB-Harmoni-bilingual-transcript.pdf"'})


def make_hosted_router(
    hosted: HostedStore,
    *,
    archive: ArchiveTransfer | None = None,
    booth_handoff: Callable[[str], dict[str, str]] | None = None,
    transfer_key: bytes | None = None,
    producer_grants: ProducerGrants | None = None,
    reader_flags: bool = False,
) -> APIRouter:
    router = APIRouter(route_class=PrivateRoute)
    viewer = "/api/viewer/services/{service_id}"
    editorial = "/api/verifier/services/{service_id}/editorial"
    producer = "/api/producer/services/{service_id}"

    @router.post(viewer + "/subscriptions")
    def subscribe(service_id: str, content: Subscribe, request: Request) -> dict[str, Any]:
        receipt = hosted.subscribe(service_id, viewer_identity(request), str(content.email).casefold(), content.action_id)
        return {**receipt, "email_delivery": hosted.email_delivery(service_id)}

    @router.post(viewer + "/subscriptions/cancel")
    def cancel(service_id: str, content: Cancel) -> dict[str, Any]:
        return hosted.cancel(service_id, content.cancel_token)

    @router.get(viewer + "/editions/current")
    def current_edition(service_id: str, request: Request) -> dict[str, Any]:
        return hosted.current(service_id, viewer_identity(request))

    @router.get(viewer + "/editions/{edition_id}/pdf")
    def edition_pdf(service_id: str, edition_id: str, request: Request) -> Response:
        return _pdf(hosted.audience_pdf(service_id, viewer_identity(request), edition_id))

    if reader_flags:
        @router.post(viewer + "/passages/{passage_id}/flags")
        def flag_edition(service_id: str, passage_id: str, content: HostedFlag, request: Request) -> dict[str, Any]:
            wording = None
            with hosted.services.connection() as connection:
                hosted.services.authorize_reader(viewer_identity(request), service_id, connection)
                if content.edition_id is not None:
                    row = connection.execute(
                        "SELECT passages FROM hosted_editions WHERE service_id=? AND edition_id=?",
                        (service_id, content.edition_id),
                    ).fetchone()
                    if row is not None:
                        passage = next((passage for passage in json.loads(row["passages"])
                                        if passage["passage_id"] == passage_id and
                                        passage["revision"] == content.observed_revision), None)
                        if passage is None:
                            raise HostedError(404, "This passage is unavailable.")
                        wording = passage["id"], passage["en"]
            return hosted.services.report_flag(
                viewer_identity(request), service_id, passage_id, content.observed_revision, content.action_id,
                content.language, edition_id=content.edition_id, edition_text=wording,
            )

    @router.get(editorial)
    def review(service_id: str, request: Request) -> dict[str, Any]:
        review = hosted.editorial(service_id, verifier_identity(request))
        # Only the archive's own receipts can authorize a draft. An outbound
        # acknowledgement means the booth sent the data, not that it can edit it.
        if not review["ready"] and booth_handoff is not None:
            handoff = booth_handoff(service_id)
            required = {handoff["text"], handoff["eligibility"]}
            review["handoff"] = ("unavailable" if "unavailable" in required else
                                 "pending" if "pending" in required else "received")
        elif not review["ready"] and hosted.archive_authority:
            review["handoff"] = "pending"
        return review

    @router.post(editorial + "/drafts")
    def open_draft(service_id: str, content: Action, request: Request) -> dict[str, Any]:
        return hosted.open_draft(service_id, verifier_identity(request), content.action_id)

    @router.put(editorial + "/drafts/{draft_id}")
    def update_draft(service_id: str, draft_id: str, content: DraftEdit, request: Request) -> dict[str, Any]:
        changes = [change.model_dump(exclude_none=True) for change in content.changes]
        return hosted.update_draft(
            service_id, verifier_identity(request), draft_id, content.base_revision, content.action_id, changes,
            content.case_id, content.case_version, content.suggestion_id,
        )

    @router.get(editorial + "/drafts/{draft_id}/pdf")
    def preview(service_id: str, draft_id: str, request: Request, revision: int = Query(ge=1)) -> Response:
        return _pdf(hosted.preview_pdf(service_id, verifier_identity(request), draft_id, revision), inline=True)

    @router.post(editorial + "/drafts/{draft_id}/publish")
    def publish(service_id: str, draft_id: str, content: PublishEdition, request: Request) -> dict[str, Any]:
        return hosted.publish(service_id, verifier_identity(request), draft_id, content.base_revision, content.action_id,
                              resend=content.resend)

    @router.post(editorial + "/suggestions/{suggestion_id}/{decision}")
    def decide_suggestion(
        service_id: str, suggestion_id: str, decision: Literal["accept", "dismiss"],
        content: SuggestionDecision, request: Request,
    ) -> dict[str, Any]:
        return hosted.decide_suggestion(service_id, verifier_identity(request), suggestion_id, content.action_id, decision,
                                        draft_id=content.draft_id, base_revision=content.base_revision)

    if producer_grants:
        @router.get(producer + "/passages")
        def producer_stream(
            service_id: str, request: Request, after: int = Query(0, ge=0), edition_id: str | None = None,
        ) -> dict[str, Any]:
            _verify_producer(request, producer_grants, service_id)
            return hosted.producer_passages(service_id, after, edition_id)

        @router.post(producer + "/suggestions")
        def suggest(service_id: str, content: SuggestionInput, request: Request) -> dict[str, Any]:
            producer_id = _verify_producer(request, producer_grants, service_id)
            return hosted.submit_suggestion(service_id, producer_id, content.external_id, content.passage_id,
                                            content.base_revision, content.changes.model_dump(exclude_none=True),
                                            content.rationale)

    if archive is not None and transfer_key is not None:
        @router.post("/api/archive/v1/transfer")
        async def receive(request: Request) -> Response:
            from starlette.concurrency import run_in_threadpool

            raw = bytearray()
            async for chunk in request.stream():
                raw.extend(chunk)
                if len(raw) > MAX_WIRE_BYTES:
                    raise HostedError(413, "Archive snapshot is too large.")
            verify(transfer_key, "transfer", bytes(raw), request.headers.get("x-harmoni-signature", ""))
            try:
                envelope = Envelope.model_validate_json(bytes(raw))
            except ValidationError as exc:
                raise HostedError(422, "Unrecognized archive protocol or snapshot.") from exc
            receipt = await run_in_threadpool(archive.receive, envelope.model_dump())
            receipt_bytes = canonical_json(receipt).encode()
            return Response(receipt_bytes, media_type="application/json",
                            headers={"X-Harmoni-Signature": sign(transfer_key, "receipt", receipt_bytes)})

    return router
