"""Private invitation signing configuration and the booth-to-archive handoff."""

import base64
import binascii
from hashlib import sha256
import json
import os
import re
import sqlite3
from typing import Literal, TypedDict
from urllib.parse import quote, urlsplit

import httpx

from service_store import DomainError, Record, ServiceStore


DEFAULT_VERIFIER_ORIGIN = "https://harmoni-verifier-gpbb.justhalf.page"


class InvitationKeySettings(TypedDict):
    invitation_keys: dict[str, bytes]
    invitation_key_id: str | None
    revoked_invitation_key_ids: set[str]


def invitation_key_settings() -> InvitationKeySettings:
    """Load independently rotated, base64-encoded 32-byte issuer keys."""
    single = os.getenv("HARMONI_INVITATION_KEY")
    keyring = os.getenv("HARMONI_INVITATION_KEYS")
    current = os.getenv("HARMONI_INVITATION_KEY_ID")
    revoked_setting = os.getenv("HARMONI_REVOKED_INVITATION_KEY_IDS", "")
    revoked = {value.strip() for value in revoked_setting.split(",")} if revoked_setting.strip() else set()
    version_pattern = r"[\w-]{1,64}"

    def decode(value: object) -> bytes:
        if not isinstance(value, str):
            raise ValueError
        key = base64.b64decode(value, validate=True)
        if len(key) != 32:
            raise ValueError
        return key

    try:
        if keyring is not None:
            values = json.loads(keyring)
            if not isinstance(values, dict) or not all(re.fullmatch(version_pattern, name, re.ASCII) for name in values):
                raise ValueError
            keys = {name: decode(value) for name, value in values.items()}
            if single is not None or not current or current not in keys:
                raise ValueError
        elif single is not None:
            key = decode(single)
            current = current or sha256(key).hexdigest()[:16]
            if not re.fullmatch(version_pattern, current, re.ASCII):
                raise ValueError
            keys = {current: key}
        elif current is None:
            keys = {}
        else:
            raise ValueError
        if current in revoked or not all(re.fullmatch(version_pattern, key_id, re.ASCII) for key_id in revoked):
            raise ValueError
    except (ValueError, binascii.Error):
        raise ValueError("Configure valid Harmoni invitation keys, active key ID and revoked key IDs.") from None
    return {
        "invitation_keys": keys, "invitation_key_id": current, "revoked_invitation_key_ids": revoked,
    }


def configured_origin(raw: str) -> str:
    """Accept only a configured origin, with HTTP limited to loopback."""
    try:
        target = urlsplit(raw)
        local = target.scheme == "http" and target.hostname in {"127.0.0.1", "::1", "localhost"}
        if (
            (target.scheme != "https" and not local)
            or not target.hostname
            or target.username is not None
            or target.password is not None
            or target.path not in ("", "/")
            or target.query
            or target.fragment
            or any(char.isspace() or char in "\\?#" for char in raw)
        ):
            raise ValueError
        # Accessing the port validates its syntax and range.
        if target.port == 0:
            raise ValueError
        return f"{target.scheme}://{target.netloc}"
    except ValueError:
        raise ValueError("Configure a secure Harmoni origin without a path, query, or credentials.") from None


class BoothServiceStore(ServiceStore):
    """Prevent local issuance and redemption once an ended service is transferring."""

    def archive_invitation_state(
        self, db: sqlite3.Connection, service_id: str,
    ) -> Literal["local", "waiting", "syncing", "hosted"]:
        service = self._service(db, service_id)
        if service["state"] not in {"ending", "ended"}:
            return "local"
        if db.execute(
            "SELECT 1 FROM sqlite_schema WHERE type='table' AND name='hosted_transfer_messages'",
        ).fetchone():
            acknowledged = db.execute(
                """SELECT COUNT(DISTINCT component) FROM hosted_transfer_messages WHERE service_id=?
                   AND component IN ('transcript','eligibility') AND acknowledged_at IS NOT NULL""",
                (service_id,),
            ).fetchone()[0]
            if acknowledged == 2:
                needs_sync = db.execute(
                    """SELECT 1 FROM transfer_outbox WHERE service_id=? AND acknowledged_at IS NULL
                       AND kind IN ('assignment_revoked','assignment_accepted','verifier_session')""",
                    (service_id,),
                ).fetchone()
                return "syncing" if needs_sync else "hosted"
        return "waiting" if self.archive_enabled else "local"

    def _check_invitation_service(self, db: sqlite3.Connection, service_id: str) -> None:
        if self.archive_invitation_state(db, service_id) != "local":
            raise DomainError(503, "Verifier sign-in for this service is managed by the archive.")

    def _close_invitations_on_end(self, db: sqlite3.Connection, service_id: str, now: float) -> None:
        if self.archive_enabled:
            self._close_pending_invitations(db, service_id, now)
        else:
            super()._close_invitations_on_end(db, service_id, now)

    def _verifier_services(self, db: sqlite3.Connection) -> list[Record]:
        return [service for service in super()._verifier_services(db)
                if service["state"] not in {"ending", "ended"}
                or self.archive_invitation_state(db, service["service_id"]) not in {"syncing", "hosted"}]

    def verifier_assignment(
        self, token: str | None, service_id: str | None = None, connection: sqlite3.Connection | None = None,
    ) -> Record:
        if connection is None:
            with self.transaction(write=False) as db:
                return self.verifier_assignment(token, service_id, db)
        assignment = super().verifier_assignment(token, service_id, connection)
        if assignment["service_id"] and self.archive_invitation_state(connection, assignment["service_id"]) in {"syncing", "hosted"}:
            raise DomainError(401, "Open the Verifier address to review this archived service.")
        return assignment


class HostedInvitationAuthority:
    """Relay authenticated, service-scoped Admin requests via the private ingress."""

    def __init__(self, store: BoothServiceStore, origin: str | None, token: str | None) -> None:
        self.store = store
        self.origin = configured_origin(origin) if origin else None
        self.token = token

    def _local_read_only(
        self, service_id: str, reason: Literal["transfer_pending", "archive_unavailable"],
    ) -> Record:
        return {
            **self.store.invitations(service_id), "authority": reason, "authority_available": False,
            "can_invite": False, "issuing_available": False,
        }

    def _mirror_revocation(self, service_id: str, assignment_id: str, session_id: str | None = None) -> None:
        try:
            if session_id is None:
                self.store.revoke_assignment(service_id, assignment_id, mirrored=True)
            else:
                self.store.revoke_device(service_id, assignment_id, session_id, mirrored=True)
        except DomainError as exc:
            if exc.status != 404:
                raise

    def request(
        self, method: str, service_id: str, *parts: str,
        body: Record | None = None, params: dict[str, str | int] | None = None,
    ) -> Record | None:
        with self.store.transaction(write=False) as db:
            state = self.store.archive_invitation_state(db, service_id)
        if state == "local":
            return None
        listing = method == "GET" and parts == ("invitations",)
        revoking = method == "DELETE" and parts and parts[0] == "assignments"
        if state == "waiting" or state == "syncing":
            if listing:
                return self._local_read_only(service_id, "transfer_pending")
            if state == "waiting" and revoking:
                # The archive might have applied eligibility before the booth
                # received its receipt. Keep the revocation queued for transfer.
                if len(parts) == 2:
                    self.store.revoke_assignment(service_id, parts[1])
                elif len(parts) == 4:
                    self.store.revoke_device(service_id, parts[1], parts[3])
                return {"transfer_pending": True}
            if state == "waiting" and method == "DELETE" and parts and parts[0] == "invitations":
                return None
            if state == "waiting" or not revoking:
                raise DomainError(503, "Verifier invitation changes are pending archive synchronization.")
        if not self.origin or not self.token:
            if listing:
                return self._local_read_only(service_id, "archive_unavailable")
            raise DomainError(503, "The private archive maintenance connection is unavailable.")
        if any(not re.fullmatch(r"[A-Za-z0-9_-]{1,128}", part) for part in (service_id, *parts)):
            raise DomainError(404, "Service access unavailable.")
        path = "/api/admin/services/" + "/".join(quote(part, safe="") for part in (service_id, *parts))
        try:
            with httpx.Client(timeout=4, follow_redirects=False) as client:
                reply = client.request(
                    method, self.origin + path, json=body, params=params,
                    headers={"Authorization": f"Bearer {self.token}"},
                )
            result = {} if reply.status_code == 204 else reply.json()
            if not isinstance(result, dict) or not (reply.is_success or reply.is_error):
                raise ValueError
            if listing and reply.is_success and not all(
                isinstance(result.get(key), list) for key in ("invitations", "assignments")
            ):
                raise ValueError
        except (httpx.HTTPError, ValueError):
            if listing:
                return self._local_read_only(service_id, "archive_unavailable")
            raise DomainError(503, "The archive did not confirm the change. Check the invitation before retrying.") from None
        if reply.is_error:
            if listing:
                return self._local_read_only(service_id, "archive_unavailable")
            detail = result.get("detail")
            if not isinstance(detail, dict) or not isinstance(detail.get("message"), str):
                raise DomainError(503, "The archive did not confirm the change. Check the invitation before retrying.")
            raise DomainError(reply.status_code, detail["message"], **{
                key: value for key, value in detail.items() if key not in {"message", "status"}
            })

        if revoking:
            # Keep booth history and future transfer snapshots consistent with
            # the already-committed archive revocation.
            if len(parts) == 2:
                self._mirror_revocation(service_id, parts[1])
            elif len(parts) == 4:
                self._mirror_revocation(service_id, parts[1], parts[3])
        if listing:
            local = self.store.invitations(service_id)
            # A maintainer can revoke directly on the archive while the booth
            # is offline. Reconcile only confirmed archive tombstones.
            known_assignments = {row["assignment_id"]: row for row in local["assignments"]}
            for assignment in result["assignments"]:
                assignment_id = assignment["assignment_id"]
                previous = known_assignments.get(assignment_id)
                if previous is None or previous["revoked_at"] is not None:
                    continue
                if assignment["revoked_at"] is not None:
                    self._mirror_revocation(service_id, assignment_id)
                    continue
                live_sessions = {row["session_id"] for row in previous["devices"] if row["revoked_at"] is None}
                for session in assignment["devices"]:
                    if session["revoked_at"] is not None and session["session_id"] in live_sessions:
                        self._mirror_revocation(service_id, assignment_id, session["session_id"])
            result["invitations"] += [row for row in local["invitations"] if row["state"] != "pending"]
            return {**result, "authority": "archive", "authority_available": True}
        return result
