"""Durable private review, immutable editions, service opt-ins and mail jobs."""

import hashlib
import json
import os
from urllib.parse import urlsplit
import secrets
import sqlite3
import time
from dataclasses import dataclass
from email.message import EmailMessage
from email.utils import formataddr
from html import escape
from typing import Any, Literal, Protocol
from uuid import uuid4

from hosted_pdf import BRAND_DIR, render_edition_pdf
from service_store import DomainError, ServiceStore


SCHEMA = """
CREATE TABLE IF NOT EXISTS hosted_receipts (
    service_id TEXT NOT NULL,
    component TEXT NOT NULL CHECK(component IN ('transcript', 'eligibility', 'audio')),
    sequence INTEGER NOT NULL,
    sha256 TEXT NOT NULL,
    acknowledged_at INTEGER NOT NULL,
    PRIMARY KEY (service_id, component)
);
CREATE TABLE IF NOT EXISTS hosted_drafts (
    draft_id TEXT PRIMARY KEY,
    service_id TEXT NOT NULL,
    base_edition_id TEXT NOT NULL,
    revision INTEGER NOT NULL DEFAULT 1,
    passages TEXT NOT NULL,
    updated_by TEXT NOT NULL,
    published_edition_id TEXT
);
CREATE UNIQUE INDEX IF NOT EXISTS hosted_open_draft
    ON hosted_drafts(service_id) WHERE published_edition_id IS NULL;
CREATE TABLE IF NOT EXISTS hosted_previews (
    draft_id TEXT NOT NULL REFERENCES hosted_drafts(draft_id),
    actor TEXT NOT NULL,
    revision INTEGER NOT NULL,
    PRIMARY KEY (draft_id,actor,revision)
);
CREATE TABLE IF NOT EXISTS hosted_editions (
    edition_id TEXT PRIMARY KEY,
    service_id TEXT NOT NULL,
    parent_edition_id TEXT NOT NULL,
    draft_id TEXT NOT NULL UNIQUE,
    number INTEGER NOT NULL,
    service_name TEXT NOT NULL,
    service_date TEXT NOT NULL,
    passages TEXT NOT NULL,
    published_by TEXT NOT NULL,
    published_at INTEGER NOT NULL,
    UNIQUE(service_id, number)
);
CREATE TABLE IF NOT EXISTS hosted_pdfs (
    edition_id TEXT PRIMARY KEY REFERENCES hosted_editions(edition_id),
    payload BLOB NOT NULL
);
CREATE TABLE IF NOT EXISTS hosted_subscriptions (
    subscription_id TEXT PRIMARY KEY,
    service_id TEXT NOT NULL,
    reader_digest TEXT NOT NULL,
    email TEXT NOT NULL,
    cancel_token TEXT NOT NULL UNIQUE,
    consent_version TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    canceled_at INTEGER,
    version INTEGER NOT NULL DEFAULT 1,
    UNIQUE (service_id, email)
);
CREATE TABLE IF NOT EXISTS hosted_deliveries (
    edition_id TEXT NOT NULL REFERENCES hosted_editions(edition_id),
    subscription_id TEXT NOT NULL REFERENCES hosted_subscriptions(subscription_id),
    state TEXT NOT NULL CHECK(state IN ('queued','sending','sent','failed','uncertain','canceled')),
    attempts INTEGER NOT NULL DEFAULT 0,
    updated_at INTEGER NOT NULL,
    provider_receipt TEXT,
    retryable INTEGER NOT NULL DEFAULT 1,
    PRIMARY KEY (edition_id, subscription_id)
);
CREATE TABLE IF NOT EXISTS hosted_actions (
    service_id TEXT NOT NULL,
    kind TEXT NOT NULL,
    actor TEXT NOT NULL,
    action_id TEXT NOT NULL,
    payload_sha TEXT NOT NULL,
    receipt TEXT NOT NULL,
    PRIMARY KEY(service_id, kind, actor, action_id)
);
CREATE TABLE IF NOT EXISTS hosted_suggestions (
    suggestion_id TEXT PRIMARY KEY,
    service_id TEXT NOT NULL,
    passage_id TEXT NOT NULL,
    base_revision INTEGER NOT NULL,
    producer_id TEXT NOT NULL,
    external_id TEXT NOT NULL,
    changes TEXT NOT NULL,
    rationale TEXT,
    payload_sha TEXT NOT NULL,
    state TEXT NOT NULL DEFAULT 'open',
    created_at INTEGER NOT NULL,
    decided_by TEXT,
    decided_at INTEGER,
    decision_revision INTEGER,
    UNIQUE(producer_id, external_id)
);
"""

CONSENT_VERSION = "service-pdf-v1"
DELIVERY_STATES = ("queued", "sending", "sent", "failed", "uncertain", "canceled")


class HostedError(Exception):
    def __init__(self, status: int, detail: str | dict[str, Any]) -> None:
        self.status = status
        self.detail = detail
        super().__init__(detail)


def canonical_json(value: Any) -> str:
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":"), allow_nan=False)


def digest(value: Any) -> str:
    return hashlib.sha256(canonical_json(value).encode()).hexdigest()


def action_receipt(
    connection: sqlite3.Connection, service_id: str, kind: str, actor: str, action_id: str, payload: Any,
) -> dict[str, Any] | None:
    row = connection.execute(
        """SELECT payload_sha, receipt FROM hosted_actions
           WHERE service_id=? AND kind=? AND actor=? AND action_id=?""",
        (service_id, kind, actor, action_id),
    ).fetchone()
    if row is None:
        return None
    if row["payload_sha"] != digest(payload):
        raise HostedError(409, "This action ID has already been used.")
    return json.loads(row["receipt"])


def save_action(
    connection: sqlite3.Connection, service_id: str, kind: str, actor: str, action_id: str,
    payload: Any, receipt: dict[str, Any],
) -> dict[str, Any]:
    connection.execute(
        "INSERT INTO hosted_actions VALUES (?,?,?,?,?,?)",
        (service_id, kind, actor, action_id, digest(payload), canonical_json(receipt)),
    )
    return receipt


def _actor_id(assignment: dict[str, Any]) -> str:
    return str(assignment.get("verifier_id") or assignment["assignment_id"])


def _reader_digest(identifier: str) -> str:
    return hashlib.sha256(identifier.encode()).hexdigest()


def _draft_payload(row: sqlite3.Row) -> dict[str, Any]:
    return {**{key: row[key] for key in ("draft_id", "base_edition_id", "revision")},
            "passages": json.loads(row["passages"])}


def _edition_payload(row: sqlite3.Row) -> dict[str, Any]:
    return {**{key: row[key] for key in ("edition_id", "service_id", "number", "published_at")},
            "passages": json.loads(row["passages"])}


@dataclass(frozen=True)
class DeliveryResult:
    status: Literal["sent", "failed", "uncertain", "not_sent"]
    provider_receipt: str | None = None
    retryable: bool = True


class MailProvider(Protocol):
    def send(self, message: EmailMessage, *, idempotency_key: str) -> DeliveryResult: ...
    def reconcile(self, *, idempotency_key: str, provider_receipt: str | None) -> DeliveryResult: ...


def archive_upload_configured() -> bool:
    """The maintenance endpoint and a local outbox alone cannot deliver a service."""
    try:
        target = urlsplit(os.getenv("HARMONI_ARCHIVE_URL", ""))
        loopback = target.scheme == "http" and target.hostname in {"127.0.0.1", "::1", "localhost"}
        _ = target.port  # Reject malformed ports.
        return bool((target.scheme == "https" or loopback) and target.hostname and not target.username
                    and not target.password and target.path in ("", "/") and not target.query
                    and not target.fragment and len(os.getenv("HARMONI_ARCHIVE_KEY", "").encode()) >= 32)
    except ValueError:
        return False


class HostedStore:
    def __init__(self, services: ServiceStore, *, archive_authority: bool = False) -> None:
        self.services = services
        self.archive_authority = archive_authority
        with services.connection() as connection:
            connection.executescript(SCHEMA)

    def _eligible_archived(self, connection: sqlite3.Connection, service_id: str) -> None:
        receipts = connection.execute(
            """SELECT COUNT(*) FROM hosted_receipts
               WHERE service_id=? AND component IN ('transcript','eligibility')""",
            (service_id,),
        ).fetchone()[0]
        if receipts != 2:
            raise HostedError(409, "The service transfer is pending.")

    def _current(self, connection: sqlite3.Connection, service_id: str) -> sqlite3.Row | None:
        return connection.execute(
            "SELECT * FROM hosted_editions WHERE service_id=? ORDER BY number DESC LIMIT 1", (service_id,),
        ).fetchone()

    def _draft(
        self, connection: sqlite3.Connection, service_id: str, draft_id: str | None = None,
    ) -> sqlite3.Row:
        if draft_id is None:
            row = connection.execute(
                "SELECT * FROM hosted_drafts WHERE service_id=? AND published_edition_id IS NULL",
                (service_id,),
            ).fetchone()
        else:
            row = connection.execute(
                "SELECT * FROM hosted_drafts WHERE service_id=? AND draft_id=?", (service_id, draft_id),
            ).fetchone()
        if not row:
            raise HostedError(404, "Draft unavailable.")
        return row

    def current(self, service_id: str, identity: str | None) -> dict[str, Any]:
        with self.services.connection() as connection:
            self.services.authorize_reader(identity, service_id, connection)
            row = self._current(connection, service_id)
            if row is None:
                raise HostedError(404, "The reader edition has not been released.")
            return _edition_payload(row)

    def editorial(self, service_id: str, token: str | None) -> dict[str, Any]:
        with self.services.connection() as connection:
            self.services.verifier_assignment(token, service_id, connection)
            current = self._current(connection, service_id)
            try:
                draft = _draft_payload(self._draft(connection, service_id))
            except HostedError:
                draft = None
            receipts = {row["component"]: row["acknowledged_at"] for row in connection.execute(
                "SELECT component, acknowledged_at FROM hosted_receipts WHERE service_id=?", (service_id,),
            )}
            suggestions = self._suggestions(connection, service_id)
            result = {
                "current_edition_id": current["edition_id"] if current else None,
                "draft": draft,
                "suggestions": suggestions,
                "ready": "transcript" in receipts and "eligibility" in receipts,
                "receipts": receipts,
                "delivery": self._delivery_counts(connection, current["edition_id"]) if current else None,
            }
            return result

    def open_draft(self, service_id: str, token: str | None, action_id: str) -> dict[str, Any]:
        with self.services.transaction() as connection:
            actor = _actor_id(self.services.verifier_assignment(token, service_id, connection))
            self._eligible_archived(connection, service_id)
            previous = action_receipt(connection, service_id, "open-draft", actor, action_id, {})
            if previous is not None:
                return previous
            try:
                draft = self._draft(connection, service_id)
            except HostedError:
                current = self._current(connection, service_id)
                if current:
                    base_edition_id, passages = current["edition_id"], current["passages"]
                else:
                    snapshot = self.services.snapshot(service_id, connection)
                    base_edition_id = snapshot["service"]["edition_id"]
                    passages = canonical_json(snapshot["passages"])
                draft_id = uuid4().hex
                connection.execute(
                    """INSERT INTO hosted_drafts(draft_id,service_id,base_edition_id,passages,updated_by)
                       VALUES (?,?,?,?,?)""", (draft_id, service_id, base_edition_id, passages, actor),
                )
                draft = self._draft(connection, service_id, draft_id)
            return save_action(connection, service_id, "open-draft", actor, action_id, {}, _draft_payload(draft))

    def _apply_changes(
        self, connection: sqlite3.Connection, service_id: str, draft_id: str, actor: str,
        base_revision: int, changes: list[dict[str, Any]], *, case_id: str | None = None,
        case_version: int | None = None, suggestion_passage_id: str | None = None,
    ) -> dict[str, Any]:
        draft = self._draft(connection, service_id, draft_id)
        if draft["published_edition_id"] or draft["revision"] != base_revision:
            raise HostedError(409, {"message": "The draft has changed.", "draft": _draft_payload(draft)})
        passages = json.loads(draft["passages"])
        by_id = {passage["passage_id"]: passage for passage in passages}
        patches: dict[str, dict[str, str]] = {}
        for change in changes:
            patches.setdefault(change["passage_id"], {}).update({key: change[key] for key in ("id", "en") if key in change})
        edited = set()
        for passage_id, patch in patches.items():
            passage = by_id.get(passage_id)
            if passage is None:
                raise HostedError(404, "Passage unavailable.")
            changed = [key for key in patch if passage[key] != patch[key]]
            if changed:
                edited.add(passage_id)
                for key in changed:
                    passage[key] = patch[key]
                passage["revision"] += 1
                passage["changed"] = changed
                passage["origin"] = "verifier"
                passage["translation_pending"] = not passage["en"]
        if not edited:
            raise HostedError(422, "Change at least one passage before saving the draft.")
        if suggestion_passage_id is not None and suggestion_passage_id not in edited:
            raise HostedError(409, "This edit does not change the suggested passage.")
        if case_id is not None:
            self.services.resolve_flag_in_draft(connection, service_id, actor, case_id, case_version,
                                                draft_id, base_revision + 1, edited)
        connection.execute(
            "UPDATE hosted_drafts SET passages=?, revision=revision+1, updated_by=? WHERE draft_id=?",
            (canonical_json(passages), actor, draft_id),
        )
        return _draft_payload(self._draft(connection, service_id, draft_id))

    def update_draft(
        self, service_id: str, token: str | None, draft_id: str, base_revision: int, action_id: str,
        changes: list[dict[str, Any]], case_id: str | None = None, case_version: int | None = None,
        suggestion_id: str | None = None,
    ) -> dict[str, Any]:
        payload = {"draft_id": draft_id, "base_revision": base_revision, "changes": changes,
                   "case_id": case_id, "case_version": case_version, "suggestion_id": suggestion_id}
        with self.services.transaction() as connection:
            actor = _actor_id(self.services.verifier_assignment(token, service_id, connection))
            self._eligible_archived(connection, service_id)
            previous = action_receipt(connection, service_id, "edit-draft", actor, action_id, payload)
            if previous is not None:
                return previous
            suggestion = None
            if suggestion_id is not None:
                suggestion = connection.execute(
                    "SELECT passage_id, state FROM hosted_suggestions WHERE service_id=? AND suggestion_id=?",
                    (service_id, suggestion_id),
                ).fetchone()
                if suggestion is None or suggestion["state"] != "open":
                    raise HostedError(409, "This suggestion is no longer available for this edit.")
            result = self._apply_changes(connection, service_id, draft_id, actor, base_revision, changes,
                                         case_id=case_id, case_version=case_version,
                                         suggestion_passage_id=suggestion["passage_id"] if suggestion else None)
            if suggestion_id is not None:
                connection.execute(
                    """UPDATE hosted_suggestions SET state='accepted',decided_by=?,decided_at=?,decision_revision=?
                       WHERE suggestion_id=?""", (actor, int(time.time()), result["revision"], suggestion_id),
                )
            return save_action(connection, service_id, "edit-draft", actor, action_id, payload, result)

    def publish(
        self, service_id: str, token: str | None, draft_id: str, base_revision: int, action_id: str,
        *, resend: bool,
    ) -> dict[str, Any]:
        payload = {"draft_id": draft_id, "base_revision": base_revision, "resend": resend}
        with self.services.transaction() as connection:
            actor = _actor_id(self.services.verifier_assignment(token, service_id, connection))
            self._eligible_archived(connection, service_id)
            prior = action_receipt(connection, service_id, "publish-edition", actor, action_id, payload)
            if prior is not None:
                return prior
            draft = self._draft(connection, service_id, draft_id)
            if draft["revision"] != base_revision:
                raise HostedError(409, {"message": "Preview the updated draft before publishing.",
                                        "draft": _draft_payload(draft)})
            edition_id = draft["published_edition_id"]
            if edition_id is None:
                previewed = connection.execute(
                    "SELECT 1 FROM hosted_previews WHERE draft_id=? AND actor=? AND revision=?",
                    (draft_id, actor, base_revision),
                ).fetchone()
                if previewed is None:
                    raise HostedError(409, "Open the complete bilingual preview before publishing.")
                current = self._current(connection, service_id)
                snapshot = self.services.snapshot(service_id, connection)
                service = snapshot["service"]
                passages = json.loads(draft["passages"])
                if not passages:
                    raise HostedError(409, "This service has no passages to publish.")
                if any(not passage.get("id") or not passage.get("en") for passage in passages):
                    raise HostedError(409, "Complete both languages for every passage before publishing.")
                number = current["number"] + 1 if current else 1
                now = int(time.time())
                edition_id = uuid4().hex
                connection.execute(
                    """INSERT INTO hosted_editions(edition_id,service_id,parent_edition_id,draft_id,
                           number,service_name,service_date,passages,published_by,published_at)
                       VALUES (?,?,?,?,?,?,?,?,?,?)""",
                    (edition_id, service_id, draft["base_edition_id"], draft_id, number, service["name"],
                     service["day"], draft["passages"], actor, now),
                )
                connection.execute("UPDATE hosted_drafts SET published_edition_id=? WHERE draft_id=?",
                                   (edition_id, draft_id))
                if number == 1 or resend:
                    connection.execute(
                        """INSERT INTO hosted_deliveries(edition_id, subscription_id, state, updated_at)
                           SELECT ?, subscription_id, 'queued', ? FROM hosted_subscriptions
                           WHERE service_id=? AND canceled_at IS NULL""", (edition_id, now, service_id),
                    )
            edition = connection.execute("SELECT * FROM hosted_editions WHERE edition_id=?", (edition_id,)).fetchone()
            result = {key: edition[key] for key in ("edition_id", "service_id", "published_at", "number")}
            result["delivery"] = self._delivery_counts(connection, edition_id)
            return save_action(connection, service_id, "publish-edition", actor, action_id, payload, result)

    def preview_pdf(self, service_id: str, token: str | None, draft_id: str, revision: int) -> bytes:
        with self.services.transaction(write=False) as connection:
            actor = _actor_id(self.services.verifier_assignment(token, service_id, connection))
            self._eligible_archived(connection, service_id)
            draft = self._draft(connection, service_id, draft_id)
            if draft["revision"] != revision:
                raise HostedError(409, {"message": "The draft changed. Refresh its preview.",
                                        "draft": _draft_payload(draft)})
            service = self.services.snapshot(service_id, connection)["service"]
        pdf = render_edition_pdf(service["name"], service["day"], str(revision),
                                 json.loads(draft["passages"]), preview=True)
        with self.services.transaction() as connection:
            self.services.verifier_assignment(token, service_id, connection)
            if self._draft(connection, service_id, draft_id)["revision"] != revision:
                raise HostedError(409, "The draft changed. Refresh its preview.")
            connection.execute("INSERT OR IGNORE INTO hosted_previews VALUES (?,?,?)", (draft_id, actor, revision))
        return pdf

    def audience_pdf(self, service_id: str, identity: str | None, edition_id: str) -> bytes:
        with self.services.connection() as connection:
            self.services.authorize_reader(identity, service_id, connection)
            if edition_id == "current":
                edition = self._current(connection, service_id)
            else:
                edition = connection.execute(
                    "SELECT * FROM hosted_editions WHERE service_id=? AND edition_id=?",
                    (service_id, edition_id),
                ).fetchone()
            if edition is None:
                raise HostedError(404, "Edition unavailable.")
        return self.pdf(edition)

    def pdf(self, edition: sqlite3.Row) -> bytes:
        with self.services.connection() as connection:
            prior = connection.execute(
                "SELECT payload FROM hosted_pdfs WHERE edition_id=?", (edition["edition_id"],),
            ).fetchone()
        if prior:
            return prior[0]
        payload = render_edition_pdf(edition["service_name"], edition["service_date"], str(edition["number"]),
                                     json.loads(edition["passages"]))
        with self.services.transaction() as connection:
            connection.execute("INSERT OR IGNORE INTO hosted_pdfs VALUES (?,?)", (edition["edition_id"], payload))
            return connection.execute("SELECT payload FROM hosted_pdfs WHERE edition_id=?",
                                      (edition["edition_id"],)).fetchone()[0]

    def email_delivery(self, service_id: str, connection: sqlite3.Connection | None = None) -> str:
        """Only collect contacts for services explicitly provisioned by the maintainer."""
        enabled = {item.strip() for item in os.getenv("HARMONI_EMAIL_SERVICES", "").split(",") if item.strip()}
        if not enabled:
            return "disabled"
        if connection is None:
            with self.services.transaction(write=False) as db:
                return self.email_delivery(service_id, db)
        name = self.services._service(connection, service_id)["name"]
        if not enabled.intersection({service_id, name}):
            return "disabled"
        if self.archive_authority:
            factory = os.getenv("HARMONI_MAIL_FACTORY", "").split(":")
            configured = len(factory) == 2 and all(factory) and "@" in os.getenv("HARMONI_MAIL_FROM", "")
            return "ready" if configured else "disabled"

        # The booth can prove eligibility handoff, not mail-worker health.
        if not self.services.legacy_outbox or not archive_upload_configured():
            return "disabled"
        if connection.execute(
            "SELECT 1 FROM transfer_outbox WHERE service_id=? AND acknowledged_at IS NULL LIMIT 1",
            (service_id,),
        ).fetchone():
            return "pending"
        row = connection.execute(
            """SELECT acknowledged_at FROM hosted_transfer_messages
               WHERE service_id=? AND component='eligibility' ORDER BY sequence DESC LIMIT 1""",
            (service_id,),
        ).fetchone()
        return "ready" if row and row[0] is not None else "pending"

    def subscribe(self, service_id: str, identity: str | None, email: str, action_id: str) -> dict[str, Any]:
        with self.services.transaction() as connection:
            reader_id = self.services.authorize_reader(identity, service_id, connection)
            if self.email_delivery(service_id, connection) == "disabled":
                raise HostedError(409, "Email delivery is unavailable for this service.")
            reader = _reader_digest(reader_id)
            payload = {"email": email, "consent": CONSENT_VERSION}
            prior = action_receipt(connection, service_id, "subscribe", reader, action_id, payload)
            if prior is not None:
                return prior
            row = connection.execute(
                "SELECT * FROM hosted_subscriptions WHERE service_id=? AND email=?", (service_id, email),
            ).fetchone()
            if row and row["reader_digest"] != reader:
                # Treat a repeated email generically without disclosing the original browser's receipt.
                result = {"status": "subscribed", "cancel_token": None}
            elif row and row["canceled_at"] is None:
                result = {"status": "subscribed", "cancel_token": row["cancel_token"]}
            else:
                if self._current(connection, service_id):
                    raise HostedError(409, "Email enrollment has closed. You can open the released PDF.")
                cancel_token = secrets.token_urlsafe(32)
                now = int(time.time())
                if row:
                    connection.execute(
                        """UPDATE hosted_subscriptions SET cancel_token=?, created_at=?, canceled_at=NULL,
                           version=version+1 WHERE subscription_id=?""",
                        (cancel_token, now, row["subscription_id"]),
                    )
                else:
                    connection.execute(
                        """INSERT INTO hosted_subscriptions(subscription_id,service_id,reader_digest,email,cancel_token,
                           consent_version,created_at) VALUES (?,?,?,?,?,?,?)""",
                        (uuid4().hex, service_id, reader, email, cancel_token, CONSENT_VERSION, now),
                    )
                result = {"status": "subscribed", "cancel_token": cancel_token}
                if not self.archive_authority:
                    self.services._outbox(connection, service_id, "subscription", _reader_digest(cancel_token), 1)
            return save_action(connection, service_id, "subscribe", reader, action_id, payload, result)

    def cancel(self, service_id: str, cancel_token: str) -> dict[str, Any]:
        with self.services.transaction() as connection:
            row = connection.execute(
                "SELECT subscription_id FROM hosted_subscriptions WHERE service_id=? AND cancel_token=?",
                (service_id, cancel_token),
            ).fetchone()
            if row:
                now = int(time.time())
                subscription_id = row["subscription_id"]
                connection.execute(
                    """UPDATE hosted_subscriptions SET canceled_at=?,version=version+1
                       WHERE subscription_id=? AND canceled_at IS NULL""", (now, subscription_id),
                )
                connection.execute(
                    """UPDATE hosted_deliveries SET state='canceled', updated_at=? WHERE subscription_id=?
                       AND state IN ('queued','failed')""", (now, subscription_id),
                )
                if not self.archive_authority:
                    self.services._outbox(connection, service_id, "subscription_canceled", subscription_id, now)
        return {"status": "canceled"}

    @staticmethod
    def _delivery_counts(connection: sqlite3.Connection, edition_id: str) -> dict[str, int]:
        counts = dict.fromkeys(DELIVERY_STATES, 0)
        for row in connection.execute(
            "SELECT state, COUNT(*) AS count FROM hosted_deliveries WHERE edition_id=? GROUP BY state", (edition_id,),
        ):
            counts[row["state"]] = row["count"]
        return counts

    @staticmethod
    def _suggestions(connection: sqlite3.Connection, service_id: str) -> list[dict[str, Any]]:
        return [
            {**{key: row[key] for key in ("suggestion_id", "passage_id", "base_revision", "rationale", "state", "created_at")},
             "changes": json.loads(row["changes"])}
            for row in connection.execute(
                "SELECT * FROM hosted_suggestions WHERE service_id=? AND state='open' ORDER BY created_at",
                (service_id,),
            )
        ]

    def submit_suggestion(
        self, service_id: str, producer_id: str, external_id: str, passage_id: str, base_revision: int,
        changes: dict[str, str], rationale: str | None,
    ) -> dict[str, Any]:
        payload = digest({"service_id": service_id, "passage_id": passage_id, "base_revision": base_revision,
                          "changes": changes, "rationale": rationale})
        with self.services.transaction() as connection:
            prior = connection.execute(
                "SELECT suggestion_id, payload_sha, state FROM hosted_suggestions WHERE producer_id=? AND external_id=?",
                (producer_id, external_id),
            ).fetchone()
            if prior:
                if prior["payload_sha"] != payload:
                    raise HostedError(409, "This suggestion identifier has already been used.")
                return {"suggestion_id": prior["suggestion_id"], "state": prior["state"]}
            passage = connection.execute(
                "SELECT revision FROM passages WHERE service_id=? AND passage_id=?", (service_id, passage_id),
            ).fetchone()
            if passage is None:
                raise HostedError(404, "Passage unavailable.")
            current = self._current(connection, service_id)
            public = next((row for row in json.loads(current["passages"]) if row["passage_id"] == passage_id), None) if current else None
            if base_revision < 1 or base_revision > (public or passage)["revision"]:
                raise HostedError(422, "Unknown base revision.")
            suggestion_id = uuid4().hex
            connection.execute(
                """INSERT INTO hosted_suggestions(suggestion_id,service_id,passage_id,base_revision,
                       producer_id,external_id,changes,rationale,payload_sha,created_at)
                   VALUES (?,?,?,?,?,?,?,?,?,?)""",
                (suggestion_id, service_id, passage_id, base_revision, producer_id, external_id,
                 canonical_json(changes), rationale, payload, int(time.time())),
            )
            if not self.archive_authority:
                self.services._outbox(connection, service_id, "automated_suggestion", suggestion_id, 1)
            return {"suggestion_id": suggestion_id, "state": "open"}

    def decide_suggestion(
        self, service_id: str, token: str | None, suggestion_id: str, action_id: str, decision: str,
        *, draft_id: str | None, base_revision: int | None,
    ) -> dict[str, Any]:
        payload = {"suggestion_id": suggestion_id, "decision": decision,
                   "draft_id": draft_id, "base_revision": base_revision}
        with self.services.transaction() as connection:
            actor = _actor_id(self.services.verifier_assignment(token, service_id, connection))
            prior = action_receipt(connection, service_id, "decide-suggestion", actor, action_id, payload)
            if prior is not None:
                return prior
            suggestion = connection.execute(
                "SELECT * FROM hosted_suggestions WHERE service_id=? AND suggestion_id=?", (service_id, suggestion_id),
            ).fetchone()
            if suggestion is None:
                raise HostedError(404, "Suggestion unavailable.")
            if suggestion["state"] != "open":
                raise HostedError(409, "This suggestion has been reviewed.")
            result = {"suggestion_id": suggestion_id, "state": "dismissed"}
            revision = None
            if decision == "accept":
                changes = json.loads(suggestion["changes"])
                passage_id = suggestion["passage_id"]
                if draft_id:
                    self._eligible_archived(connection, service_id)
                    draft = self._draft(connection, service_id, draft_id)
                    passage = next((item for item in json.loads(draft["passages"]) if item["passage_id"] == passage_id), None)
                    if passage is None or passage["revision"] != suggestion["base_revision"]:
                        raise HostedError(409, {"message": "Review the current passage before accepting.",
                                                "passage": passage})
                    updated = self._apply_changes(connection, service_id, draft_id, actor, base_revision or -1,
                                                  [{"passage_id": passage_id, **changes}])
                    revision = updated["revision"]
                    result["draft"] = updated
                else:
                    revised = self.services.publish_suggestion(
                        connection, service_id, passage_id, actor, suggestion["base_revision"], changes,
                    )
                    revision = revised["passage"]["revision"]
                    result.update(revised)
                result["state"] = "accepted"
            connection.execute(
                """UPDATE hosted_suggestions SET state=?, decided_by=?, decided_at=?, decision_revision=?
                   WHERE suggestion_id=?""", (result["state"], actor, int(time.time()), revision, suggestion_id),
            )
            if not self.archive_authority:
                self.services._outbox(connection, service_id, "automated_suggestion", suggestion_id, 2)
            return save_action(connection, service_id, "decide-suggestion", actor, action_id, payload, result)

    def producer_passages(self, service_id: str, after: int, edition_id: str | None) -> dict[str, Any]:
        fields = ("passage_id", "order", "revision", "id", "en")

        def public(passage: dict[str, Any]) -> dict[str, Any]:
            return {key: passage[key] for key in fields}

        with self.services.transaction(write=False) as connection:
            snapshot = self.services.snapshot(service_id, connection)
            current = self._current(connection, service_id)
            if current is not None:
                passages = json.loads(current["passages"])
                start = after if edition_id == current["edition_id"] else 0
                return {
                    "service_id": service_id,
                    "edition_id": current["edition_id"],
                    "next": min(start + 25, len(passages)),
                    "passages": [public(row) for row in passages[max(0, start - 2):start + 25]],
                }
            events = self.services.events(service_id, after, connection)[:25]
            latest = {row["passage_id"]: index for index, row in enumerate(snapshot["passages"])}
            changes = []
            for event in events:
                if "passage" not in event:
                    continue
                passage = event["passage"]
                index = latest[passage["passage_id"]]
                context = snapshot["passages"][max(0, index - 1):index + 2]
                changes.append({**public(passage), "cursor": event["cursor"],
                                "neighbors": [public(row) for row in context if row["passage_id"] != passage["passage_id"]]})
            return {
                "service_id": service_id,
                "edition_id": snapshot["service"]["edition_id"],
                "next": events[-1]["cursor"] if events else after,
                "passages": changes,
            }

    def _mail(self, edition: sqlite3.Row, recipient: str, sender: str, key: str) -> EmailMessage:
        name = edition["service_name"].replace("\n", " ").replace("\r", " ")
        message = EmailMessage()
        message["From"] = formataddr(("GPBB Harmoni", sender))
        message["To"] = recipient
        message["Subject"] = f"{name} · GPBB Harmoni transcript"
        message["Message-ID"] = f"<{key}@{sender.rsplit('@', 1)[-1]}>"
        message.set_content(
            f"Your {name} transcript is attached. The PDF includes the complete Indonesian transcript "
            "followed by the English translation.\n\nGPBB Harmoni"
        )
        message.add_alternative(
            '<html><body><p style="background:#f5f2e9;padding:12px">'
            '<img src="cid:harmoni-lockup" width="140" alt="Harmoni"></p>'
            f"<h1>{escape(name)}</h1><p>Your transcript is attached. The PDF includes the complete "
            "Indonesian transcript followed by the English translation.</p><p>GPBB Harmoni</p></body></html>",
            subtype="html",
        )
        html_part = message.get_payload()[1]
        html_part.add_related((BRAND_DIR / "harmoni-lockup-day.png").read_bytes(), "image", "png",
                              cid="<harmoni-lockup>", disposition="inline")
        message.add_attachment(self.pdf(edition), maintype="application", subtype="pdf",
                               filename="GPBB-Harmoni-bilingual-transcript.pdf")
        return message

    @staticmethod
    def _delivery_key(edition_id: str, subscription_id: str) -> str:
        return hashlib.sha256(f"{edition_id}/{subscription_id}".encode()).hexdigest()

    def process_delivery(self, provider: MailProvider, *, sender: str) -> bool:
        """Lease one delivery. A missing result after dispatch always needs reconciliation."""
        now = int(time.time())
        with self.services.transaction() as connection:
            connection.execute(
                "UPDATE hosted_deliveries SET state='uncertain', updated_at=? WHERE state='sending' AND updated_at<=?",
                (now, now - 300),
            )
            candidate = connection.execute(
                """SELECT d.*, s.email FROM hosted_deliveries d
                   JOIN hosted_subscriptions s USING(subscription_id)
                   WHERE s.canceled_at IS NULL AND
                       (d.state='queued' OR (d.state='failed' AND d.retryable=1 AND d.updated_at<=?))
                   ORDER BY d.updated_at, d.edition_id, d.subscription_id LIMIT 1""", (now - 60,),
            ).fetchone()
            if candidate is None:
                return False
            edition_id, subscription_id = candidate["edition_id"], candidate["subscription_id"]
            edition = connection.execute("SELECT * FROM hosted_editions WHERE edition_id=?", (edition_id,)).fetchone()
            connection.execute(
                """UPDATE hosted_deliveries SET state='sending', updated_at=?, attempts=attempts+1
                   WHERE edition_id=? AND subscription_id=?""", (now, edition_id, subscription_id),
            )
        key = self._delivery_key(edition_id, subscription_id)
        try:
            message = self._mail(edition, candidate["email"], sender, key)
        except Exception:
            self._finish_delivery(edition_id, subscription_id, DeliveryResult("failed"), ("sending",))
            return True
        with self.services.transaction() as connection:
            state = connection.execute(
                """SELECT d.state, s.canceled_at FROM hosted_deliveries d
                   JOIN hosted_subscriptions s USING(subscription_id)
                   WHERE d.edition_id=? AND d.subscription_id=?""", (edition_id, subscription_id),
            ).fetchone()
            if state["state"] != "sending":
                return True
            if state["canceled_at"] is not None:
                connection.execute(
                    "UPDATE hosted_deliveries SET state='canceled', updated_at=? WHERE edition_id=? AND subscription_id=?",
                    (int(time.time()), edition_id, subscription_id),
                )
                return True
        try:
            result = provider.send(message, idempotency_key=key)
        except Exception:
            result = DeliveryResult("uncertain")
        self._finish_delivery(edition_id, subscription_id, result, ("sending", "uncertain"))
        return True

    def _finish_delivery(
        self, edition_id: str, subscription_id: str, result: DeliveryResult, expected: tuple[str, ...],
    ) -> None:
        with self.services.transaction() as connection:
            row = connection.execute(
                """SELECT d.state, s.canceled_at FROM hosted_deliveries d
                   JOIN hosted_subscriptions s USING(subscription_id)
                   WHERE d.edition_id=? AND d.subscription_id=?""", (edition_id, subscription_id),
            ).fetchone()
            if row is None or row["state"] not in expected:
                return
            state = "failed" if result.status == "not_sent" else result.status
            if state == "sent" and not result.provider_receipt:
                state = "uncertain"
            if state == "failed" and row["canceled_at"] is not None:
                state = "canceled"
            connection.execute(
                """UPDATE hosted_deliveries SET state=?, updated_at=?, provider_receipt=?, retryable=?
                   WHERE edition_id=? AND subscription_id=?""",
                (state, int(time.time()), result.provider_receipt, result.retryable, edition_id, subscription_id),
            )

    def reconcile_delivery(self, provider: MailProvider, edition_id: str, subscription_id: str) -> bool:
        with self.services.connection() as connection:
            row = connection.execute(
                "SELECT state, provider_receipt FROM hosted_deliveries WHERE edition_id=? AND subscription_id=?",
                (edition_id, subscription_id),
            ).fetchone()
        if row is None or row["state"] != "uncertain":
            return False
        result = provider.reconcile(idempotency_key=self._delivery_key(edition_id, subscription_id),
                                    provider_receipt=row["provider_receipt"])
        # Only a provider's explicit confirmation that it did not send allows a retry.
        if result.status == "failed":
            return False
        self._finish_delivery(edition_id, subscription_id, result, ("uncertain",))
        return result.status in ("sent", "not_sent")

    @staticmethod
    def resolve_live_suggestion(
        connection: sqlite3.Connection, service_id: str, passage_id: str, suggestion_id: str,
        actor_id: str, resulting_revision: int,
    ) -> None:
        row = connection.execute(
            """SELECT state FROM hosted_suggestions WHERE service_id=? AND passage_id=? AND suggestion_id=?""",
            (service_id, passage_id, suggestion_id),
        ).fetchone()
        if row is None:
            raise DomainError(404, "Suggestion unavailable.")
        if row["state"] != "open":
            raise DomainError(409, "This suggestion has already been reviewed.")
        connection.execute(
            """UPDATE hosted_suggestions SET state='accepted',decided_by=?,decided_at=?,decision_revision=?
               WHERE suggestion_id=?""", (actor_id, int(time.time()), resulting_revision, suggestion_id),
        )
