"""Signed snapshots and independent, resumable archive receipts."""

import base64
import hashlib
import hmac
import json
import sqlite3
import time
from collections.abc import Callable
from typing import Any

from clip_result import PassageClip
from hosted_editorial import HostedError, HostedStore, archive_upload_configured, canonical_json, digest

TRANSFER_SCHEMA = """
CREATE TABLE IF NOT EXISTS hosted_transfer_messages (
    sequence INTEGER PRIMARY KEY AUTOINCREMENT,
    service_id TEXT NOT NULL,
    component TEXT NOT NULL,
    sha256 TEXT NOT NULL,
    payload TEXT NOT NULL,
    acknowledged_at INTEGER
);
CREATE INDEX IF NOT EXISTS hosted_transfer_pending
    ON hosted_transfer_messages(acknowledged_at, sequence);
CREATE TABLE IF NOT EXISTS hosted_day_sequence (
    day TEXT PRIMARY KEY, sequence INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS hosted_day_checkpoints (
    day TEXT PRIMARY KEY,
    sequence INTEGER NOT NULL,
    service_id TEXT NOT NULL,
    service_state TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS hosted_clip_details (
    service_id TEXT NOT NULL,
    passage_id TEXT NOT NULL,
    sha256 TEXT NOT NULL,
    duration_ms INTEGER NOT NULL,
    requested_ms INTEGER,
    reason TEXT,
    PRIMARY KEY (service_id, passage_id, sha256)
);
CREATE TABLE IF NOT EXISTS hosted_audio_clips (
    service_id TEXT NOT NULL,
    passage_id TEXT NOT NULL,
    sha256 TEXT NOT NULL,
    status TEXT NOT NULL CHECK(status IN ('ready','partial')),
    wav BLOB NOT NULL,
    sequence INTEGER NOT NULL,
    PRIMARY KEY (service_id, passage_id, sha256)
);
"""

PROTOCOL_VERSION = 1
MAX_WIRE_BYTES = 32 * 1024 * 1024
MAX_CLIP_BYTES = 4 * 1024 * 1024
COMPONENTS = ("transcript", "eligibility", "audio")
AUDIO_CALLBACK = Callable[[str, str, int], PassageClip | tuple[bytes, str] | None]


def sign(key: bytes, purpose: str, raw: bytes) -> str:
    if len(key) < 32:
        raise ValueError("The archive key must be at least 32 bytes.")
    return hmac.new(key, f"harmoni-archive-{PROTOCOL_VERSION}/{purpose}/".encode() + raw, hashlib.sha256).hexdigest()


def verify(key: bytes, purpose: str, raw: bytes, signature: str) -> None:
    if not hmac.compare_digest(sign(key, purpose, raw), signature):
        raise HostedError(403, "Archive authorization failed.")


def _rows(connection: sqlite3.Connection, query: str, service_id: str) -> list[dict[str, Any]]:
    return [dict(row) for row in connection.execute(query, (service_id,))]


def _upsert(
    connection: sqlite3.Connection, table: str, row: dict[str, Any],
    *, conflict: str, updates: str = "",
) -> None:
    # Column names come from our installed schema, never from the transfer payload.
    installed = {column["name"] for column in connection.execute(f"PRAGMA table_info({table})")}
    if not row or not set(row) <= installed:
        raise HostedError(422, "Archive data is incompatible with this release.")
    fields = sorted(row)
    placeholders = ",".join("?" for _ in fields)
    on_conflict = f"DO UPDATE SET {updates}" if updates else "DO NOTHING"
    connection.execute(
        f"INSERT INTO {table} ({','.join(fields)}) VALUES ({placeholders}) ON CONFLICT({conflict}) {on_conflict}",
        tuple(row[field] for field in fields),
    )


class ArchiveTransfer:
    """Source outbox, host intake and validated clip access for one database."""

    def __init__(self, hosted: HostedStore) -> None:
        self.hosted = hosted
        self.services = hosted.services
        with self.services.connection() as connection:
            connection.executescript(TRANSFER_SCHEMA)

    def _queue(self, connection: sqlite3.Connection, service_id: str, component: str, payload: Any) -> int:
        sha = digest(payload)
        previous = connection.execute(
            """SELECT sequence, sha256 FROM hosted_transfer_messages WHERE service_id=? AND component=?
               ORDER BY sequence DESC LIMIT 1""", (service_id, component),
        ).fetchone()
        if previous and previous["sha256"] == sha:
            return previous["sequence"]
        sequence = connection.execute(
            """INSERT INTO hosted_transfer_messages(service_id, component, sha256, payload)
               VALUES (?,?,?,?)""", (service_id, component, sha, canonical_json(payload)),
        ).lastrowid
        assert sequence is not None
        return sequence

    def queue_service(self, service_id: str, clip_provider: AUDIO_CALLBACK | None = None) -> None:
        """Persist a fresh ordered snapshot before starting any network operation."""
        with self.services.transaction() as connection:
            service = connection.execute("SELECT * FROM services WHERE service_id=?", (service_id,)).fetchone()
            if service is None or service["state"] != "ended":
                return
            run = connection.execute("SELECT * FROM booth_runs WHERE run_id=?", (service["run_id"],)).fetchone()
            day = connection.execute("SELECT * FROM service_days WHERE day=?", (service["day"],)).fetchone()
            passages = _rows(connection, "SELECT * FROM passages WHERE service_id=? ORDER BY position", service_id)
            transcript = {
                "service": dict(service), "run": dict(run), "day": {"day": day["day"]},
                "passages": [{**row, "audio_ranges": "[]"} for row in passages],
                "revisions": _rows(connection, """SELECT r.* FROM revisions r JOIN passages p USING(passage_id)
                                                   WHERE p.service_id=? ORDER BY p.position, r.revision""", service_id),
                "events": _rows(connection, "SELECT * FROM events WHERE service_id=? ORDER BY cursor", service_id),
            }
            self._queue(connection, service_id, "transcript", transcript)
            joins = _rows(connection, "SELECT * FROM attendance WHERE service_id=? ORDER BY reader_id", service_id)
            grants = _rows(connection, "SELECT * FROM archive_grants WHERE service_id=? ORDER BY reader_id", service_id)
            readers = _rows(connection, """SELECT r.* FROM readers r WHERE reader_id IN (
                       SELECT reader_id FROM attendance WHERE service_id=?1
                       UNION SELECT reader_id FROM archive_grants WHERE service_id=?1) ORDER BY reader_id""", service_id)
            assignments = _rows(connection, "SELECT * FROM assignments WHERE service_id=? ORDER BY accepted_at", service_id)
            verifiers = _rows(connection, """SELECT DISTINCT v.verifier_id,v.name,v.version
                                            FROM verifiers v JOIN assignments a USING(verifier_id)
                                            WHERE a.service_id=? OR a.service_id IS NULL ORDER BY v.verifier_id""", service_id)
            sessions = _rows(connection, """SELECT s.* FROM verifier_sessions s JOIN assignments a USING(assignment_id)
                                            WHERE a.service_id=? ORDER BY s.digest""", service_id)
            flags = _rows(connection, "SELECT * FROM flag_cases WHERE service_id=? ORDER BY case_id", service_id)
            reports = _rows(connection, """SELECT r.* FROM flag_reports r JOIN flag_cases c USING(case_id)
                                          WHERE c.service_id=? ORDER BY r.case_id, r.browser_key""", service_id)
            decisions = _rows(connection, """SELECT d.* FROM flag_decisions d JOIN flag_cases c USING(case_id)
                                            WHERE c.service_id=? ORDER BY d.case_id, d.version""", service_id)
            eligibility = {
                "day": dict(day), "attendance": joins, "archive_grants": grants,
                "readers": readers, "assignments": assignments, "verifiers": verifiers, "verifier_sessions": sessions,
                "roster_grants": [dict(row) for row in connection.execute(
                    "SELECT * FROM assignments WHERE service_id IS NULL ORDER BY accepted_at,assignment_id"
                )],
                "roster_sessions": [dict(row) for row in connection.execute(
                    """SELECT s.* FROM verifier_sessions s JOIN assignments a USING(assignment_id)
                       WHERE a.service_id IS NULL ORDER BY s.digest"""
                )],
                "flag_cases": flags, "flag_reports": reports, "flag_decisions": decisions,
                "flag_actions": _rows(connection, "SELECT * FROM actions WHERE scope=? ORDER BY actor, action_id", f"{service_id}:flag"),
                "suggestions": _rows(connection, """SELECT * FROM hosted_suggestions
                                                     WHERE service_id=? ORDER BY suggestion_id""", service_id),
                "subscriptions": _rows(connection, """SELECT * FROM hosted_subscriptions
                                                       WHERE service_id=? ORDER BY subscription_id""", service_id),
                "subscription_receipts": _rows(connection, """SELECT * FROM hosted_actions
                                                 WHERE kind='subscribe' AND service_id=? ORDER BY actor,action_id""", service_id),
                "outbox_ids": [row["item_id"] for row in connection.execute(
                    """SELECT item_id FROM transfer_outbox WHERE service_id=? AND acknowledged_at IS NULL
                       ORDER BY created_at, item_id""", (service_id,),
                )],
            }
            self._queue(connection, service_id, "eligibility", eligibility)
        if clip_provider:
            self._queue_audio(service_id, passages, clip_provider)

    def _queue_audio(self, service_id: str, passages: list[dict[str, Any]], clip_provider: AUDIO_CALLBACK) -> None:
        """Send clips individually, then acknowledge the manifest when all listed clips arrive."""
        clips = []
        for passage in passages:
            passage_id = passage["passage_id"]
            result = clip_provider(service_id, passage_id, 0)
            if result is None:
                clips.append({"passage_id": passage_id, "status": "unavailable"})
                continue
            wav, status = result
            if len(wav) > MAX_CLIP_BYTES:
                clips.append({"passage_id": passage_id, "status": "unavailable"})
                continue
            details = {}
            if isinstance(result, PassageClip):
                details = {"duration_ms": result.duration_ms, "requested_ms": result.requested_ms, "reason": result.reason}
            clip_sha = hashlib.sha256(wav).hexdigest()
            with self.services.transaction() as connection:
                self._queue(connection, service_id, f"audio:{passage_id}",
                            {"passage_id": passage_id, "status": status, "sha256": clip_sha,
                             "wav": base64.b64encode(wav).decode("ascii"), **details})
            clips.append({"passage_id": passage_id, "status": status, "sha256": clip_sha})
        with self.services.transaction() as connection:
            self._queue(connection, service_id, "audio", {"clips": clips})

    def queue_day_checkpoint(self) -> None:
        with self.services.transaction() as connection:
            latest = connection.execute(
                """SELECT service_id, day, state FROM services WHERE started_at IS NOT NULL
                   ORDER BY started_at DESC LIMIT 1""",
            ).fetchone()
            if latest is None:
                return
            day = connection.execute("SELECT * FROM service_days WHERE day=?", (latest["day"],)).fetchone()
            self._queue(connection, latest["service_id"], "day", {"day": dict(day), "latest": dict(latest)})

    def scan(self, clip_provider: AUDIO_CALLBACK | None = None) -> None:
        self.queue_day_checkpoint()
        with self.services.connection() as connection:
            identifiers = [row[0] for row in connection.execute(
                """SELECT service_id FROM services WHERE state='ended' AND (
                   EXISTS (SELECT 1 FROM transfer_outbox o WHERE o.service_id=services.service_id AND o.acknowledged_at IS NULL)
                   OR NOT EXISTS (SELECT 1 FROM hosted_transfer_messages m WHERE m.service_id=services.service_id)
                   OR (? AND NOT EXISTS (SELECT 1 FROM hosted_transfer_messages m
                         WHERE m.service_id=services.service_id AND component='audio')))
                   ORDER BY ended_at""", (clip_provider is not None,),
            )]
        for service_id in identifiers:
            self.queue_service(service_id, clip_provider)

    def pending(self, after: int = 0, *, limit: int = 20) -> list[dict[str, Any]]:
        with self.services.connection() as connection:
            return [
                {"version": PROTOCOL_VERSION, "sequence": row["sequence"], "service_id": row["service_id"],
                 "component": row["component"], "sha256": row["sha256"], "payload": json.loads(row["payload"])}
                for row in connection.execute(
                    """SELECT * FROM hosted_transfer_messages WHERE acknowledged_at IS NULL AND sequence>?
                       ORDER BY sequence LIMIT ?""", (after, limit),
                )
            ]

    def acknowledge(self, envelope: dict[str, Any], receipt: dict[str, Any]) -> None:
        if any(receipt[key] != envelope[key] for key in ("sequence", "service_id", "component", "sha256")):
            raise HostedError(409, "The archive receipt is for a different snapshot.")
        with self.services.transaction() as connection:
            connection.execute(
                "UPDATE hosted_transfer_messages SET acknowledged_at=? WHERE sequence=? AND sha256=?",
                (receipt["acknowledged_at"], envelope["sequence"], envelope["sha256"]),
            )
            if envelope["component"] == "eligibility":
                connection.executemany(
                    "UPDATE transfer_outbox SET acknowledged_at=? WHERE service_id=? AND item_id=?",
                    [(receipt["acknowledged_at"], envelope["service_id"], item_id)
                     for item_id in envelope["payload"]["outbox_ids"]],
                )

    def receive(self, envelope: dict[str, Any]) -> dict[str, Any]:
        service_id, component = envelope["service_id"], envelope["component"]
        sequence, sha, payload = envelope["sequence"], envelope["sha256"], envelope["payload"]
        if sha != digest(payload):
            raise HostedError(422, "The archive checksum does not match.")
        with self.services.transaction() as connection:
            receipt = connection.execute(
                "SELECT * FROM hosted_receipts WHERE service_id=? AND component=?", (service_id, component),
            ).fetchone() if component in COMPONENTS else None
            if receipt is not None and sequence <= receipt["sequence"]:
                if sequence == receipt["sequence"] and sha != receipt["sha256"]:
                    raise HostedError(409, "This sequence already acknowledged different content.")
                return self._receipt(envelope, receipt["acknowledged_at"], superseded=sequence < receipt["sequence"])
            try:
                if component == "transcript":
                    self._import_transcript(connection, service_id, payload)
                elif component == "eligibility":
                    self._import_eligibility(connection, service_id, sequence, payload)
                elif component == "audio":
                    self._check_audio_manifest(connection, service_id, payload)
                elif component == "day":
                    self._import_day_checkpoint(connection, service_id, sequence, payload)
                else:
                    self._import_clip(connection, service_id, component, sequence, payload)
            except (KeyError, TypeError, ValueError, sqlite3.IntegrityError) as exc:
                raise HostedError(422, "Invalid archive snapshot.") from exc
            now = int(time.time())
            if component in COMPONENTS:
                connection.execute(
                    """INSERT INTO hosted_receipts VALUES (?,?,?,?,?) ON CONFLICT(service_id,component)
                       DO UPDATE SET sequence=excluded.sequence,sha256=excluded.sha256,acknowledged_at=excluded.acknowledged_at""",
                    (service_id, component, sequence, sha, now),
                )
            return self._receipt(envelope, now, superseded=False)

    @staticmethod
    def _receipt(envelope: dict[str, Any], now: int, *, superseded: bool) -> dict[str, Any]:
        receipt = {key: envelope[key] for key in ("sequence", "service_id", "component", "sha256")}
        return {**receipt, "acknowledged_at": now, "superseded": superseded}

    @staticmethod
    def _import_transcript(connection: sqlite3.Connection, service_id: str, payload: dict[str, Any]) -> None:
        service = payload["service"]
        if service["service_id"] != service_id or service["state"] != "ended":
            raise HostedError(422, "Only the named sealed service can be archived.")
        _upsert(connection, "booth_runs", payload["run"], conflict="run_id", updates="sequence=MAX(sequence,excluded.sequence)")
        _upsert(connection, "service_days", payload["day"], conflict="day")
        _upsert(connection, "services", service, conflict="service_id", updates="cursor=MAX(cursor,excluded.cursor)")
        for row in payload["passages"]:
            if row["service_id"] != service_id:
                raise HostedError(422, "Passage belongs to a different service.")
            _upsert(connection, "passages", row, conflict="passage_id")
        for row in payload["revisions"]:
            _upsert(connection, "revisions", row, conflict="passage_id,revision")
        for row in payload["events"]:
            _upsert(connection, "events", row, conflict="service_id,cursor")

    @staticmethod
    def _import_day_checkpoint(
        connection: sqlite3.Connection, service_id: str, sequence: int, payload: dict[str, Any],
    ) -> None:
        day, latest = payload["day"], payload["latest"]
        if latest["service_id"] != service_id or latest["day"] != day["day"] or latest["state"] not in (
            "live", "ending", "ended", "interrupted",
        ):
            raise HostedError(422, "Invalid service-day checkpoint.")
        connection.execute(
            """INSERT INTO hosted_day_checkpoints VALUES (?,?,?,?) ON CONFLICT(day) DO UPDATE
               SET sequence=excluded.sequence,service_id=excluded.service_id,service_state=excluded.service_state
               WHERE excluded.sequence>sequence""",
            (day["day"], sequence, service_id, latest["state"]),
        )
        ArchiveTransfer._update_day(connection, sequence, day)

    @staticmethod
    def _update_day(connection: sqlite3.Connection, sequence: int, day: dict[str, Any]) -> None:
        day_sequence = connection.execute(
            "SELECT sequence FROM hosted_day_sequence WHERE day=?", (day["day"],),
        ).fetchone()
        if day_sequence is not None and day_sequence["sequence"] >= sequence:
            return
        _upsert(connection, "service_days", day, conflict="day",
                updates="closed_at=excluded.closed_at,final_service_id=excluded.final_service_id")
        connection.execute(
            """INSERT INTO hosted_day_sequence VALUES (?,?) ON CONFLICT(day)
               DO UPDATE SET sequence=excluded.sequence""", (day["day"], sequence),
        )

    def _import_eligibility(
        self, connection: sqlite3.Connection, service_id: str, sequence: int, payload: dict[str, Any],
    ) -> None:
        service = connection.execute("SELECT day FROM services WHERE service_id=?", (service_id,)).fetchone()
        if service is None:
            raise HostedError(409, "The transcript must be acknowledged first.")
        day = payload["day"]
        if service["day"] != day["day"]:
            raise HostedError(422, "The service day does not match the transcript.")
        ArchiveTransfer._update_day(connection, sequence, day)
        for row in payload["verifiers"]:
            self.services._register_roster_name(
                connection, row["verifier_id"], row["name"], version=row.get("version", 0),
            )
        # All-service access is a distinct, explicit grant. A scoped transfer
        # cannot promote an old device. Revocations always win stale replays.
        grants = payload.get("roster_grants", [])
        grant_ids = {row["assignment_id"] for row in grants}
        for row in grants:
            if row["service_id"] is not None:
                raise HostedError(422, "A roster grant cannot name a service.")
            _upsert(connection, "assignments", row, conflict="assignment_id",
                    updates="revoked_at=COALESCE(revoked_at,excluded.revoked_at)")
        for row in payload.get("roster_sessions", []):
            if row["assignment_id"] not in grant_ids:
                raise HostedError(422, "The verifier device has no roster grant.")
            _upsert(connection, "verifier_sessions", row, conflict="digest",
                    updates="revoked_at=COALESCE(revoked_at,excluded.revoked_at)")
        rules = (
            ("readers", "readers", "reader_id",
             """expires_at=CASE WHEN excluded.credential_version>credential_version THEN excluded.expires_at
                               ELSE MAX(expires_at,excluded.expires_at) END,
                credential_digest=CASE WHEN excluded.credential_version>credential_version
                                       THEN excluded.credential_digest ELSE credential_digest END,
                revoked_at=CASE WHEN excluded.credential_version>credential_version
                                THEN excluded.revoked_at ELSE revoked_at END,
                credential_version=MAX(credential_version,excluded.credential_version)"""),
            ("attendance", "attendance", "reader_id,service_id", ""),
            ("archive_grants", "archive_grants", "reader_id,service_id", ""),
            ("assignments", "assignments", "assignment_id", "revoked_at=COALESCE(revoked_at,excluded.revoked_at)"),
            ("verifier_sessions", "verifier_sessions", "digest", "revoked_at=COALESCE(revoked_at,excluded.revoked_at)"),
            ("flag_cases", "flag_cases", "case_id",
             """state=CASE WHEN excluded.version>version THEN excluded.state ELSE state END,
                decided_at=CASE WHEN excluded.version>version THEN excluded.decided_at ELSE decided_at END,
                reviewer_id=CASE WHEN excluded.version>version THEN excluded.reviewer_id ELSE reviewer_id END,
                resulting_revision=CASE WHEN excluded.version>version THEN excluded.resulting_revision ELSE resulting_revision END,
                version=MAX(version,excluded.version)"""),
            ("flag_reports", "flag_reports", "case_id,browser_key", ""),
            ("flag_decisions", "flag_decisions", "case_id,version", ""),
            ("flag_actions", "actions", "scope,actor,action_id", ""),
            ("suggestions", "hosted_suggestions", "suggestion_id", ""),
            ("subscriptions", "hosted_subscriptions", "service_id,email",
             """cancel_token=excluded.cancel_token, created_at=excluded.created_at,
                canceled_at=excluded.canceled_at, version=excluded.version
                WHERE excluded.subscription_id=subscription_id AND excluded.version>version"""),
            ("subscription_receipts", "hosted_actions", "service_id,kind,actor,action_id", ""),
        )
        for field, table, key, updates in rules:
            for row in payload[field]:
                if row.get("service_id", service_id) != service_id or (field == "assignments" and "service_id" not in row):
                    raise HostedError(422, "Archive record belongs to a different service.")
                _upsert(connection, table, row, conflict=key, updates=updates)
        connection.execute(
            """UPDATE hosted_deliveries SET state='canceled',updated_at=?
               WHERE state IN ('queued','failed') AND subscription_id IN (
                   SELECT subscription_id FROM hosted_subscriptions
                   WHERE service_id=? AND canceled_at IS NOT NULL)""",
            (int(time.time()), service_id),
        )

    @staticmethod
    def _import_clip(
        connection: sqlite3.Connection, service_id: str, component: str, sequence: int, payload: dict[str, Any],
    ) -> None:
        passage_id = payload["passage_id"]
        if component != f"audio:{passage_id}" or not connection.execute(
            "SELECT 1 FROM passages WHERE service_id=? AND passage_id=?", (service_id, passage_id),
        ).fetchone():
            raise HostedError(409, "The clip passage has not been acknowledged.")
        if not isinstance(payload["wav"], str) or len(payload["wav"]) > MAX_CLIP_BYTES * 2:
            raise HostedError(422, "The clip exceeds the maximum size.")
        wav = base64.b64decode(payload["wav"], validate=True)
        if len(wav) > MAX_CLIP_BYTES or len(wav) < 44 or wav[:4] != b"RIFF" or wav[8:12] != b"WAVE":
            raise HostedError(422, "The attachment is not a bounded WAV clip.")
        sha = hashlib.sha256(wav).hexdigest()
        if sha != payload["sha256"]:
            raise HostedError(422, "The clip checksum does not match.")
        connection.execute(
            """INSERT INTO hosted_audio_clips VALUES (?,?,?,?,?,?) ON CONFLICT(service_id,passage_id,sha256)
               DO UPDATE SET sequence=MAX(sequence,excluded.sequence)""",
            (service_id, passage_id, sha, payload["status"], wav, sequence),
        )

        if "duration_ms" in payload:
            duration = payload["duration_ms"]
            requested = payload.get("requested_ms")
            reason = payload.get("reason")
            if (reason not in (None, "size_limit", "missing_audio") or type(duration) is not int
                    or not 0 <= duration <= 45000
                    or (requested is not None and (type(requested) is not int or not 0 <= requested < 2**63))):
                raise HostedError(422, "Invalid playback range.")
            connection.execute(
                "INSERT OR REPLACE INTO hosted_clip_details VALUES (?,?,?,?,?,?)",
                (service_id, passage_id, sha, duration, requested, reason),
            )

    @staticmethod
    def _check_audio_manifest(connection: sqlite3.Connection, service_id: str, payload: dict[str, Any]) -> None:
        for clip in payload["clips"]:
            if clip["status"] == "unavailable":
                continue
            row = connection.execute(
                "SELECT sha256 FROM hosted_audio_clips WHERE service_id=? AND passage_id=? AND sha256=?",
                (service_id, clip["passage_id"], clip["sha256"]),
            ).fetchone()
            if row is None or row["sha256"] != clip["sha256"]:
                raise HostedError(409, "A clip is still pending.")

    def clip(self, service_id: str, passage_id: str, context: int) -> PassageClip | tuple[bytes, str] | None:
        with self.services.connection() as connection:
            row = connection.execute(
                """SELECT wav,status,duration_ms,requested_ms,reason FROM hosted_audio_clips
                   LEFT JOIN hosted_clip_details USING(service_id, passage_id, sha256)
                   WHERE service_id=? AND passage_id=?
                   ORDER BY (status='ready') DESC,sequence DESC LIMIT 1""", (service_id, passage_id),
            ).fetchone()
            if row:
                if row["duration_ms"] is not None:
                    return PassageClip(row["wav"], row["status"], row["duration_ms"], row["requested_ms"], row["reason"])
                return row["wav"], row["status"]
            complete = connection.execute(
                "SELECT 1 FROM hosted_receipts WHERE service_id=? AND component='audio'", (service_id,),
            ).fetchone()
            return None if complete else (b"", "pending")

    def booth_handoff(self, service_id: str) -> dict[str, str]:
        """Only describe a queued item as pending if this booth can upload it."""
        if not self.services.legacy_outbox:
            return {"text": "unavailable", "eligibility": "unavailable", "audio": "unavailable"}
        configured = archive_upload_configured()
        states = {"acknowledged": "received", "not_queued": "unavailable",
                  "pending": "pending" if configured else "unavailable"}
        status = self.status(service_id)
        return {"text": states[status["transcript"]["state"]],
                "eligibility": states[status["eligibility"]["state"]],
                "audio": states[status["audio"]["state"]]}

    def status(self, service_id: str) -> dict[str, dict[str, Any]]:
        result = {}
        with self.services.transaction(write=False) as connection:
            for component in COMPONENTS:
                row = connection.execute(
                    """SELECT sequence, acknowledged_at FROM hosted_transfer_messages
                       WHERE service_id=? AND component=? ORDER BY sequence DESC LIMIT 1""", (service_id, component),
                ).fetchone()
                timestamp = row["acknowledged_at"] if row else None
                state = ("acknowledged" if timestamp is not None else "pending") if row else "not_queued"
                result[component] = {"state": state, "acknowledged_at": timestamp}
            if connection.execute(
                "SELECT 1 FROM transfer_outbox WHERE service_id=? AND acknowledged_at IS NULL LIMIT 1", (service_id,),
            ).fetchone():
                # A later closure, cancellation or revocation invalidates the
                # previous eligibility receipt before the uploader's next scan.
                result["eligibility"] = {"state": "pending", "acknowledged_at": None}
        return result
