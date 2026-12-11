"""Durable booth service state and service-scoped live review."""

from collections.abc import Callable, Iterator
from contextlib import contextmanager
from datetime import datetime, timedelta, timezone
from hashlib import sha256
import hmac
import json
import os
from pathlib import Path
import secrets
import sqlite3
from typing import Any, Literal
from uuid import NAMESPACE_URL, uuid4, uuid5


Record = dict[str, Any]
Language = Literal["id", "en", "both"] | None
SuggestionResolver = Callable[[sqlite3.Connection, str, str, str, str, int], None]
SINGAPORE = timezone(timedelta(hours=8))
VERIFIER_SESSION_SECONDS = 12 * 3600
INVITATION_SECONDS = 20 * 60
FLAG_LIMIT = 20
FLAG_WINDOW_SECONDS = 3600
FLAG_ACTION_LIMIT = 80


SCHEMA = """
CREATE TABLE IF NOT EXISTS booth_runs (
    run_id TEXT PRIMARY KEY, day TEXT NOT NULL, sequence INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE IF NOT EXISTS service_days (
    day TEXT PRIMARY KEY, closed_at REAL, final_service_id TEXT
);
CREATE TABLE IF NOT EXISTS services (
    service_id TEXT PRIMARY KEY, day TEXT NOT NULL REFERENCES service_days(day),
    run_id TEXT NOT NULL REFERENCES booth_runs(run_id), name TEXT NOT NULL,
    state TEXT NOT NULL, edition_id TEXT NOT NULL UNIQUE,
    created_at REAL NOT NULL, started_at REAL, ended_at REAL, cursor INTEGER NOT NULL DEFAULT 0
);
CREATE UNIQUE INDEX IF NOT EXISTS one_active_production ON services((1))
    WHERE state IN ('live', 'ending');
CREATE INDEX IF NOT EXISTS service_day_started ON services(day, started_at);
CREATE TABLE IF NOT EXISTS passages (
    passage_id TEXT PRIMARY KEY, service_id TEXT NOT NULL REFERENCES services(service_id),
    position INTEGER NOT NULL, revision INTEGER NOT NULL,
    id_text TEXT NOT NULL, en_text TEXT NOT NULL, original_id TEXT NOT NULL, original_en TEXT NOT NULL,
    id_editor TEXT, en_editor TEXT, origin TEXT NOT NULL, changed TEXT NOT NULL,
    start_ms INTEGER, end_ms INTEGER, audio_ranges TEXT NOT NULL, gap INTEGER NOT NULL DEFAULT 0,
    UNIQUE(service_id, position)
);
CREATE TABLE IF NOT EXISTS revisions (
    passage_id TEXT NOT NULL REFERENCES passages(passage_id), revision INTEGER NOT NULL,
    id_text TEXT NOT NULL, en_text TEXT NOT NULL, changed TEXT NOT NULL,
    actor_id TEXT, origin TEXT NOT NULL, created_at REAL NOT NULL,
    PRIMARY KEY(passage_id, revision)
);
CREATE TABLE IF NOT EXISTS events (
    service_id TEXT NOT NULL REFERENCES services(service_id), cursor INTEGER NOT NULL,
    payload TEXT NOT NULL, PRIMARY KEY(service_id, cursor)
);
CREATE TABLE IF NOT EXISTS actions (
    scope TEXT NOT NULL, actor TEXT NOT NULL, action_id TEXT NOT NULL,
    payload TEXT NOT NULL, receipt TEXT NOT NULL, created_at REAL NOT NULL,
    PRIMARY KEY(scope, actor, action_id)
);
CREATE INDEX IF NOT EXISTS recent_actor_actions ON actions(scope,actor,created_at);
CREATE TABLE IF NOT EXISTS readers (
    reader_id TEXT PRIMARY KEY, credential_digest TEXT NOT NULL UNIQUE,
    created_at REAL NOT NULL, expires_at REAL NOT NULL, revoked_at REAL,
    credential_version INTEGER NOT NULL DEFAULT 1
);
CREATE TABLE IF NOT EXISTS attendance (
    reader_id TEXT NOT NULL REFERENCES readers(reader_id),
    service_id TEXT NOT NULL REFERENCES services(service_id), joined_at REAL NOT NULL,
    PRIMARY KEY(reader_id, service_id)
);
CREATE TABLE IF NOT EXISTS archive_grants (
    reader_id TEXT NOT NULL REFERENCES readers(reader_id),
    service_id TEXT NOT NULL REFERENCES services(service_id), granted_at REAL NOT NULL,
    PRIMARY KEY(reader_id, service_id)
);
CREATE TABLE IF NOT EXISTS verifiers (
    verifier_id TEXT PRIMARY KEY, name TEXT NOT NULL COLLATE NOCASE UNIQUE
);
CREATE TABLE IF NOT EXISTS invitations (
    invitation_id TEXT PRIMARY KEY, service_id TEXT NOT NULL REFERENCES services(service_id),
    verifier_id TEXT NOT NULL REFERENCES verifiers(verifier_id), digest TEXT NOT NULL UNIQUE,
    expires_at REAL NOT NULL, accepted_at REAL, withdrawn_at REAL
);
CREATE TABLE IF NOT EXISTS assignments (
    assignment_id TEXT PRIMARY KEY, service_id TEXT NOT NULL REFERENCES services(service_id),
    verifier_id TEXT NOT NULL REFERENCES verifiers(verifier_id), accepted_at REAL NOT NULL,
    revoked_at REAL
);
CREATE UNIQUE INDEX IF NOT EXISTS active_assignment ON assignments(service_id, verifier_id)
    WHERE revoked_at IS NULL;
CREATE TABLE IF NOT EXISTS verifier_sessions (
    digest TEXT PRIMARY KEY, assignment_id TEXT NOT NULL REFERENCES assignments(assignment_id),
    session_id TEXT NOT NULL UNIQUE, created_at REAL NOT NULL, expires_at REAL NOT NULL, revoked_at REAL
);
CREATE TABLE IF NOT EXISTS flag_cases (
    case_id TEXT PRIMARY KEY, service_id TEXT NOT NULL REFERENCES services(service_id),
    edition_id TEXT NOT NULL, passage_id TEXT NOT NULL REFERENCES passages(passage_id),
    observed_revision INTEGER NOT NULL, source TEXT NOT NULL, created_at REAL NOT NULL,
    reported_id TEXT NOT NULL, reported_en TEXT NOT NULL, state TEXT NOT NULL DEFAULT 'open',
    version INTEGER NOT NULL DEFAULT 0, decided_at REAL, reviewer_id TEXT, resulting_revision INTEGER,
    resulting_draft_id TEXT,
    UNIQUE(service_id, edition_id, passage_id, observed_revision, source)
);
CREATE TABLE IF NOT EXISTS flag_reports (
    case_id TEXT NOT NULL REFERENCES flag_cases(case_id), browser_key TEXT NOT NULL,
    receipt_id TEXT NOT NULL UNIQUE, language TEXT, created_at REAL NOT NULL,
    PRIMARY KEY(case_id, browser_key)
);
CREATE TABLE IF NOT EXISTS flag_decisions (
    case_id TEXT NOT NULL REFERENCES flag_cases(case_id), version INTEGER NOT NULL,
    state TEXT NOT NULL, reviewer_id TEXT NOT NULL, decided_at REAL NOT NULL, resulting_revision INTEGER,
    resulting_draft_id TEXT,
    PRIMARY KEY(case_id, version)
);
CREATE TABLE IF NOT EXISTS transfer_outbox (
    item_id TEXT PRIMARY KEY, service_id TEXT NOT NULL REFERENCES services(service_id),
    kind TEXT NOT NULL, entity_id TEXT NOT NULL, version INTEGER NOT NULL, created_at REAL NOT NULL,
    acknowledged_at REAL, UNIQUE(service_id, kind, entity_id, version)
);
"""


class DomainError(Exception):
    def __init__(self, status: int, message: str, **detail: Any) -> None:
        super().__init__(message)
        self.status = status
        self.detail = {"message": message, **detail}


def _now() -> float:
    return datetime.now(timezone.utc).timestamp()


def _digest(value: str) -> str:
    return sha256(value.encode()).hexdigest()


def _json(value: Any) -> str:
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":"))


def _encode_invite(code: str) -> str:
    return _digest(code.strip().upper().replace("-", "").replace(" ", ""))


def _found(row: sqlite3.Row | None, message: str = "Service access unavailable.") -> sqlite3.Row:
    if row is None:
        raise DomainError(404, message)
    return row


class ServiceStore:
    def __init__(self, path: str | Path) -> None:
        self.path = Path(path).resolve()
        self.reader_lifetime_seconds = int(os.getenv("HARMONI_READER_RETENTION_DAYS", "90")) * 86400
        if self.reader_lifetime_seconds <= 0:
            raise ValueError("HARMONI_READER_RETENTION_DAYS must be positive.")
        self.path.parent.mkdir(parents=True, exist_ok=True)
        with self.connection() as db:
            db.execute("PRAGMA journal_mode=WAL")
            db.executescript(SCHEMA)

    @contextmanager
    def connection(self) -> Iterator[sqlite3.Connection]:
        db = sqlite3.connect(self.path, isolation_level=None, timeout=2)
        try:
            db.row_factory = sqlite3.Row
            db.execute("PRAGMA foreign_keys=ON")
            yield db
        finally:
            db.close()

    @contextmanager
    def transaction(self, *, write: bool = True) -> Iterator[sqlite3.Connection]:
        with self.connection() as db:
            db.execute("BEGIN IMMEDIATE" if write else "BEGIN")
            try:
                yield db
                db.commit()
            except BaseException:
                db.rollback()
                raise

    def _service(self, db: sqlite3.Connection, service_id: str) -> sqlite3.Row:
        return _found(db.execute("SELECT * FROM services WHERE service_id=?", (service_id,)).fetchone())

    def _run(self, db: sqlite3.Connection, run_id: str) -> sqlite3.Row:
        db.execute("INSERT OR IGNORE INTO booth_runs(run_id,day) VALUES (?,?)", (run_id, self.today()))
        return _found(db.execute("SELECT * FROM booth_runs WHERE run_id=?", (run_id,)).fetchone())

    @staticmethod
    def today() -> str:
        return datetime.now(SINGAPORE).date().isoformat()

    def _prepare(self, db: sqlite3.Connection, name: str, run_id: str, day: str) -> Record:
        db.execute("INSERT OR IGNORE INTO service_days(day) VALUES (?)", (day,))
        service_id = str(uuid4())
        db.execute(
            """INSERT INTO services(service_id,day,run_id,name,state,edition_id,created_at)
            VALUES (?,?,?,?, 'prepared',?,?)""", (service_id, day, run_id, name, str(uuid4()), _now()),
        )
        return dict(self._service(db, service_id))

    def prepare_service(
        self, name: str, *, run_id: str, day: str | None = None, expected_sequence: int | None = None,
    ) -> Record:
        name = name.strip()
        if not name:
            raise DomainError(422, "Enter a service name.")
        with self.transaction() as db:
            run = self._run(db, run_id)
            if expected_sequence is not None and run["sequence"] != expected_sequence:
                raise DomainError(409, "Booth state changed. Refresh before trying again.", sequence=run["sequence"])
            planned_day = day or self.today()
            existing = db.execute(
                "SELECT * FROM services WHERE run_id=? AND day=? AND name=? COLLATE NOCASE AND state='prepared'",
                (run_id, planned_day, name),
            ).fetchone()
            return dict(existing) if existing is not None else self._prepare(db, name, run_id, planned_day)

    def services(self, run_id: str | None = None, *, include_service_day: bool = False) -> list[Record]:
        with self.connection() as db:
            if run_id is None:
                rows = db.execute("SELECT * FROM services ORDER BY created_at DESC LIMIT 100")
            elif include_service_day:
                rows = db.execute(
                    """SELECT * FROM services WHERE run_id=? OR day=(SELECT day FROM booth_runs WHERE run_id=?)
                    ORDER BY created_at DESC""", (run_id, run_id),
                )
            else:
                rows = db.execute(
                    "SELECT * FROM services WHERE run_id=? ORDER BY created_at DESC LIMIT 100", (run_id,),
                )
            return [dict(row) for row in rows]

    def _action(
        self, db: sqlite3.Connection, scope: str, actor: str, action_id: str, payload: Record,
    ) -> Record | None:
        row = db.execute(
            "SELECT payload,receipt FROM actions WHERE scope=? AND actor=? AND action_id=?",
            (scope, actor, action_id),
        ).fetchone()
        if row is None:
            return None
        if row["payload"] != _json(payload):
            raise DomainError(409, "This action identifier already belongs to a different request.")
        return json.loads(row["receipt"])

    def _save_action(
        self, db: sqlite3.Connection, scope: str, actor: str, action_id: str, payload: Record, receipt: Record,
    ) -> Record:
        db.execute("INSERT INTO actions VALUES (?,?,?,?,?,?)", (scope, actor, action_id, _json(payload), _json(receipt), _now()))
        return receipt

    def _event(self, db: sqlite3.Connection, service_id: str, kind: str, **value: Any) -> Record:
        cursor = db.execute(
            "UPDATE services SET cursor=cursor+1 WHERE service_id=? RETURNING cursor", (service_id,),
        ).fetchone()[0]
        if kind == "service.changed":
            value["service"] = dict(self._service(db, service_id))
        event = {"type": kind, "cursor": cursor, "service_id": service_id, **value}
        db.execute("INSERT INTO events VALUES (?,?,?)", (service_id, cursor, _json(event)))
        return event

    def _outbox(self, db: sqlite3.Connection, service_id: str, kind: str, entity_id: str, version: int) -> None:
        db.execute(
            "INSERT OR IGNORE INTO transfer_outbox VALUES (?,?,?,?,?,?,NULL)",
            (str(uuid4()), service_id, kind, entity_id, version, _now()),
        )

    def _advance(self, db: sqlite3.Connection, run_id: str, expected: int | None) -> int:
        run = self._run(db, run_id)
        if expected is not None and run["sequence"] != expected:
            raise DomainError(409, "Booth state changed. Refresh before trying again.", sequence=run["sequence"])
        return db.execute(
            "UPDATE booth_runs SET sequence=sequence+1 WHERE run_id=? RETURNING sequence", (run_id,),
        ).fetchone()[0]

    def start_service(
        self, service_id: str, *, run_id: str, action_id: str, expected_sequence: int | None = None,
    ) -> Record:
        payload = {"service_id": service_id, "expected_sequence": expected_sequence}
        with self.transaction() as db:
            scope = f"{run_id}:transitions"
            existing = self._action(db, scope, "booth", action_id, {"start": payload})
            if existing is not None:
                return existing
            service = self._service(db, service_id)
            if service["run_id"] != run_id or service["state"] != "prepared":
                raise DomainError(409, "Choose a prepared service for this booth run.")
            if db.execute("SELECT 1 FROM services WHERE state IN ('live','ending')").fetchone():
                raise DomainError(409, "End the active service before starting another.")
            sequence = self._advance(db, run_id, expected_sequence)
            db.execute("UPDATE booth_runs SET day=? WHERE run_id=?", (service["day"], run_id))
            db.execute("UPDATE service_days SET closed_at=NULL,final_service_id=NULL WHERE day=?", (service["day"],))
            db.execute("UPDATE services SET state='live',started_at=? WHERE service_id=?", (_now(), service_id))
            event = self._event(db, service_id, "service.changed")
            return self._save_action(db, scope, "booth", action_id, {"start": payload}, {**event["service"], "sequence": sequence})

    def begin_end(self, service_id: str, *, action_id: str, expected_sequence: int | None = None) -> Record:
        payload = {"service_id": service_id, "expected_sequence": expected_sequence}
        with self.transaction() as db:
            service = self._service(db, service_id)
            scope = f"{service['run_id']}:transitions"
            existing = self._action(db, scope, "booth", action_id, {"end": payload})
            if existing is not None:
                return existing
            if service["state"] != "live":
                raise DomainError(409, "The selected service is no longer live.")
            sequence = self._advance(db, service["run_id"], expected_sequence)
            db.execute("UPDATE services SET state='ending' WHERE service_id=?", (service_id,))
            event = self._event(db, service_id, "service.changed")
            return self._save_action(db, scope, "booth", action_id, {"end": payload}, {**event["service"], "sequence": sequence})

    def end_receipt(self, run_id: str, service_id: str, action_id: str, expected_sequence: int) -> Record | None:
        with self.transaction(write=False) as db:
            payload = {"end": {"service_id": service_id, "expected_sequence": expected_sequence}}
            if self._action(db, f"{run_id}:transitions", "booth", action_id, payload) is None:
                return None
            return self._action(db, f"{service_id}:seal", "booth", action_id,
                                {"service_id": service_id, "interrupted": False})

    def end_service(self, service_id: str, *, action_id: str, interrupted: bool = False) -> Record:
        with self.transaction() as db:
            service = self._service(db, service_id)
            scope = f"{service_id}:seal"
            payload = {"service_id": service_id, "interrupted": interrupted}
            existing = self._action(db, scope, "booth", action_id, payload)
            if existing is not None:
                return existing
            if service["state"] != "ending":
                raise DomainError(409, "End the active stream before sealing the service.")
            sequence = self._advance(db, service["run_id"], None)
            state = "interrupted" if interrupted else "ended"
            db.execute("UPDATE services SET state=?,ended_at=? WHERE service_id=?", (state, _now(), service_id))
            event = self._event(db, service_id, "service.changed")
            if not interrupted:
                self._outbox(db, service_id, "sealed_service", service_id, event["cursor"])
            return self._save_action(db, scope, "booth", action_id, payload, {**event["service"], "sequence": sequence})

    def close_day(self, run_id: str, expected_sequence: int, action_id: str, *, skip: bool = False) -> Record:
        with self.transaction() as db:
            run = self._run(db, run_id)
            scope = f"{run_id}:transitions"
            payload = {"close_day": {"sequence": expected_sequence, "skip": skip}}
            existing = self._action(db, scope, "booth", action_id, payload)
            if existing is not None:
                return existing
            if run["sequence"] != expected_sequence:
                raise DomainError(409, "Booth state changed. Refresh before finishing the day.", sequence=run["sequence"])
            working = db.execute(
                "SELECT 1 FROM services WHERE state IN ('live','ending') OR (state='interrupted' AND day=?)",
                (run["day"],),
            ).fetchone()
            if working is not None:
                raise DomainError(409, "End or reconcile the active service before finishing the day.")
            last = db.execute(
                "SELECT * FROM services WHERE day=? AND state='ended' ORDER BY started_at DESC LIMIT 1", (run["day"],),
            ).fetchone()
            if skip and (last is None or last["name"].casefold() != "ku1"):
                raise DomainError(409, "Only a day that finished KU1 can skip KU2.")
            day = db.execute("SELECT * FROM service_days WHERE day=?", (run["day"],)).fetchone()
            if day is not None and day["closed_at"] is not None:
                receipt = {"run_id": run_id, "day": run["day"], "sequence": run["sequence"],
                           "final_service_id": day["final_service_id"], "closed": True, "skipped_ku2": skip}
                return self._save_action(db, scope, "booth", action_id, payload, receipt)
            sequence = self._advance(db, run_id, expected_sequence)
            final_id = last["service_id"] if last is not None else None
            if final_id:
                db.execute(
                    "UPDATE service_days SET closed_at=?,final_service_id=? WHERE day=?", (_now(), final_id, run["day"]),
                )
                self._outbox(db, final_id, "closed_day", run["day"], sequence)
            receipt = {"run_id": run_id, "day": run["day"], "sequence": sequence,
                       "final_service_id": final_id, "closed": True, "skipped_ku2": skip}
            return self._save_action(db, scope, "booth", action_id, payload, receipt)

    def close_due_days(self, *, now: datetime | None = None) -> list[Record]:
        local = (now or datetime.now(SINGAPORE)).astimezone(SINGAPORE)
        last_due = local.date() if local.hour >= 22 else local.date() - timedelta(days=1)
        with self.connection() as db:
            rows = db.execute(
                """SELECT r.run_id,r.day,r.sequence FROM booth_runs r JOIN service_days d USING(day)
                WHERE d.day<=? AND d.closed_at IS NULL
                AND r.rowid=(SELECT MAX(r2.rowid) FROM booth_runs r2 WHERE r2.day=d.day) AND EXISTS (
                    SELECT 1 FROM services s WHERE s.state='ended' AND s.day=d.day
                ) ORDER BY d.day""", (last_due.isoformat(),),
            ).fetchall()
        closed = []
        for row in rows:
            try:
                closed.append(self.close_day(row["run_id"], row["sequence"], f"cutoff:{row['day']}:{row['sequence']}"))
            except DomainError as error:
                if error.status != 409:
                    raise
        return closed

    def reconcile_interrupted(self, run_id: str) -> None:
        with self.transaction() as db:
            self._run(db, run_id)
            rows = db.execute(
                "SELECT service_id,run_id,day FROM services WHERE state IN ('live','ending') AND run_id<>?", (run_id,),
            ).fetchall()
            for row in rows:
                self._advance(db, row["run_id"], None)
                db.execute("UPDATE services SET state='interrupted' WHERE service_id=?", (row["service_id"],))
                self._event(db, row["service_id"], "service.changed")
                # A service can still be live at midnight when the host fails.
                db.execute("UPDATE booth_runs SET day=? WHERE run_id=?", (row["day"], run_id))
            # A standby restart keeps planned services and their previously issued invitations.
            db.execute("UPDATE services SET run_id=? WHERE day=(SELECT day FROM booth_runs WHERE run_id=?) AND state='prepared'",
                       (run_id, run_id))

    def status(self, run_id: str) -> Record:
        with self.transaction() as db:
            run = dict(self._run(db, run_id))
            service = db.execute(
                """SELECT * FROM services WHERE day=? AND state<>'prepared'
                ORDER BY (state IN ('live','ending')) DESC,started_at DESC LIMIT 1""", (run["day"],),
            ).fetchone()
            day = db.execute("SELECT * FROM service_days WHERE day=?", (run["day"],)).fetchone()
            return {**run, "service": dict(service) if service else None, "service_day": dict(day) if day else None}

    def sealed_service_ids(self) -> list[str]:
        with self.connection() as db:
            return [row[0] for row in db.execute("SELECT service_id FROM services WHERE state IN ('ended','interrupted')")]

    def _passage(self, db: sqlite3.Connection, service_id: str, passage_id: str) -> sqlite3.Row:
        return _found(db.execute(
            "SELECT * FROM passages WHERE service_id=? AND passage_id=?", (service_id, passage_id),
        ).fetchone(), "Passage unavailable.")

    @staticmethod
    def _public_passage(row: sqlite3.Row) -> Record:
        return {
            "passage_id": row["passage_id"], "order": row["position"], "revision": row["revision"],
            "id": row["id_text"], "en": row["en_text"], "start_ms": row["start_ms"], "end_ms": row["end_ms"],
            "origin": row["origin"], "changed": json.loads(row["changed"]), "gap": bool(row["gap"]),
            "translation_pending": not row["en_text"],
        }

    def _write_revision(
        self, db: sqlite3.Connection, service_id: str, passage_id: str, kind: str, actor_id: str | None = None,
    ) -> Record:
        row = self._passage(db, service_id, passage_id)
        db.execute(
            """INSERT INTO revisions(passage_id,revision,id_text,en_text,changed,actor_id,origin,created_at)
            VALUES (?,?,?,?,?,?,?,?)""",
            (passage_id, row["revision"], row["id_text"], row["en_text"], row["changed"], actor_id, row["origin"], _now()),
        )
        return self._event(db, service_id, kind, passage=self._public_passage(row))

    def append_passage(
        self, service_id: str, id_text: str, en_text: str, *, passage_id: str | None = None,
        start_ms: int | None = None, end_ms: int | None = None,
        audio_ranges: list[Record] | None = None, gap: bool = False,
    ) -> Record:
        id_text, en_text = id_text.strip(), en_text.strip()
        with self.transaction() as db:
            service = self._service(db, service_id)
            if service["state"] not in ("live", "ending"):
                raise DomainError(409, "The service is not receiving captions.")
            passage_id = passage_id or str(uuid4())
            current = db.execute(
                "SELECT * FROM passages WHERE service_id=? AND passage_id=?", (service_id, passage_id),
            ).fetchone()
            if current is None:
                order = db.execute(
                    "SELECT COALESCE(MAX(position),0)+1 FROM passages WHERE service_id=?", (service_id,),
                ).fetchone()[0]
                db.execute(
                    """INSERT INTO passages
                    (passage_id,service_id,position,revision,id_text,en_text,original_id,original_en,origin,changed,
                    start_ms,end_ms,audio_ranges,gap) VALUES (?,?,?,1,?,?,?,?,'machine','[]',?,?,?,?)""",
                    (passage_id, service_id, order, id_text, en_text, id_text, en_text, start_ms, end_ms,
                     _json(audio_ranges or []), int(gap)),
                )
                return self._write_revision(db, service_id, passage_id, "passage.added")["passage"]

            # A provider tail may fill a missing field but can never replace a human field.
            original_id = current["original_id"] or id_text
            original_en = current["original_en"] or en_text
            next_id = current["id_text"] if current["id_editor"] else current["id_text"] or id_text
            next_en = current["en_text"] if current["en_editor"] else current["en_text"] or en_text
            changed = [
                field for field, value in (("id", next_id), ("en", next_en)) if current[f"{field}_text"] != value
            ]
            if not changed:
                if original_id != current["original_id"] or original_en != current["original_en"]:
                    db.execute(
                        "UPDATE passages SET original_id=?,original_en=? WHERE passage_id=?",
                        (original_id, original_en, passage_id),
                    )
                return self._public_passage(current)
            db.execute(
                """UPDATE passages SET revision=revision+1,id_text=?,en_text=?,original_id=?,original_en=?,
                changed=?,origin='machine',start_ms=COALESCE(start_ms,?),end_ms=COALESCE(end_ms,?),
                audio_ranges=CASE WHEN audio_ranges='[]' THEN ? ELSE audio_ranges END WHERE passage_id=?""",
                (next_id, next_en, original_id, original_en, _json(changed), start_ms, end_ms, _json(audio_ranges or []),
                 passage_id),
            )
            return self._write_revision(db, service_id, passage_id, "passage.replaced")["passage"]

    def snapshot(self, service_id: str, connection: sqlite3.Connection | None = None) -> Record:
        if connection is None:
            with self.transaction(write=False) as db:
                return self.snapshot(service_id, db)
        service = self._service(connection, service_id)
        rows = connection.execute("SELECT * FROM passages WHERE service_id=? ORDER BY position", (service_id,))
        return {"service": dict(service), "passages": [self._public_passage(row) for row in rows], "cursor": service["cursor"]}

    def events(
        self, service_id: str, after: int, connection: sqlite3.Connection | None = None,
    ) -> list[Record]:
        if connection is None:
            with self.transaction(write=False) as db:
                return self.events(service_id, after, db)
        service = self._service(connection, service_id)
        if after < 0 or after > service["cursor"]:
            raise DomainError(409, "Refresh the service snapshot before reconnecting.")
        rows = connection.execute(
            "SELECT payload FROM events WHERE service_id=? AND cursor>? ORDER BY cursor LIMIT 250",
            (service_id, after),
        )
        return [json.loads(row[0]) for row in rows]

    def passage_detail(self, service_id: str, passage_id: str) -> Record:
        with self.connection() as db:
            row = self._passage(db, service_id, passage_id)
            return {
                **self._public_passage(row),
                "original_id": row["original_id"], "original_en": row["original_en"],
                "audio_ranges": json.loads(row["audio_ranges"]),
            }

    def _reader(self, db: sqlite3.Connection, identity: str | None) -> str:
        if identity:
            active = db.execute(
                "SELECT reader_id FROM readers WHERE credential_digest=? AND expires_at>? AND revoked_at IS NULL",
                (_digest(identity), _now()),
            ).fetchone()
            if active:
                return active["reader_id"]
        raise DomainError(401, "Enter the audience passphrase.")

    def issue_reader(
        self, identity: str | None = None, *, passphrase: str | None = None,
        get_passphrase: Callable[[], str | None] | None = None,
    ) -> str:
        # Retain attendance for a browser after it proves the current passphrase again.
        with self.transaction() as db:
            if get_passphrase is not None:
                expected = get_passphrase()
                if not expected or passphrase is None or not hmac.compare_digest(passphrase.encode(), expected.encode()):
                    raise DomainError(401, "The audience passphrase is incorrect.")
            now = _now()
            existing = db.execute(
                "SELECT * FROM readers WHERE credential_digest=?", (_digest(identity),),
            ).fetchone() if identity else None
            if existing is not None and existing["revoked_at"] is None and existing["expires_at"] > now:
                return identity
            token = secrets.token_urlsafe(32)
            if existing is not None:
                version = existing["credential_version"] + 1
                db.execute(
                    "UPDATE readers SET credential_digest=?,expires_at=?,revoked_at=NULL,credential_version=? WHERE reader_id=?",
                    (_digest(token), now + self.reader_lifetime_seconds, version, existing["reader_id"]),
                )
                self._queue_reader(db, existing["reader_id"], version)
            else:
                db.execute(
                    "INSERT INTO readers (reader_id,credential_digest,created_at,expires_at) VALUES (?,?,?,?)",
                    (str(uuid4()), _digest(token), now, now + self.reader_lifetime_seconds),
                )
            return token

    def _queue_reader(self, db: sqlite3.Connection, reader_id: str, version: int) -> None:
        rows = db.execute(
            "SELECT service_id FROM attendance WHERE reader_id=? UNION SELECT service_id FROM archive_grants WHERE reader_id=?",
            (reader_id, reader_id),
        )
        for row in rows:
            self._outbox(db, row["service_id"], "reader_credential", reader_id, version)

    def revoke_readers(self) -> None:
        with self.transaction() as db:
            rows = db.execute(
                """UPDATE readers SET revoked_at=?,credential_version=credential_version+1 WHERE revoked_at IS NULL
                RETURNING reader_id,credential_version""", (_now(),),
            ).fetchall()
            for row in rows:
                self._queue_reader(db, row["reader_id"], row["credential_version"])

    def authorize_reader(
        self, identity: str | None, service_id: str, connection: sqlite3.Connection | None = None,
    ) -> str:
        if connection is None:
            with self.transaction(write=False) as db:
                return self.authorize_reader(identity, service_id, db)
        reader_id = self._reader(connection, identity)
        entitled = connection.execute(
            """SELECT 1 FROM attendance WHERE reader_id=? AND service_id=?
            UNION ALL
            SELECT 1 FROM archive_grants WHERE reader_id=? AND service_id=?
            UNION ALL
            SELECT 1 FROM service_days WHERE final_service_id=? AND closed_at IS NOT NULL
            AND day=(SELECT MAX(day) FROM service_days WHERE closed_at IS NOT NULL AND final_service_id IS NOT NULL)
            AND NOT EXISTS(SELECT 1 FROM attendance a JOIN services attended USING(service_id)
                WHERE a.reader_id=? AND attended.day=service_days.day)
            AND NOT EXISTS(SELECT 1 FROM services AS newer
                WHERE newer.day>service_days.day AND newer.started_at IS NOT NULL)""",
            (reader_id, service_id, reader_id, service_id, service_id, reader_id),
        ).fetchone()
        if entitled is None:
            raise DomainError(404, "Service access unavailable.")
        return reader_id

    def resolve_reader(
        self, identity: str | None, service_id: str | None = None, *, join: bool = False,
    ) -> Record:
        with self.transaction() as db:
            reader_id = self._reader(db, identity)
            latest = db.execute(
                "SELECT * FROM services WHERE started_at IS NOT NULL ORDER BY started_at DESC LIMIT 1",
            ).fetchone()
            active = db.execute("SELECT * FROM services WHERE state='live' LIMIT 1").fetchone()
            day = None if latest is None else db.execute("SELECT * FROM service_days WHERE day=?", (latest["day"],)).fetchone()
            attended = [] if day is None else db.execute(
                """SELECT s.* FROM services s JOIN attendance a USING(service_id)
                WHERE s.day=? AND a.reader_id=? ORDER BY a.joined_at DESC,s.started_at DESC""",
                (day["day"], reader_id),
            ).fetchall()
            selected = None
            if join:
                if active is None or (service_id is not None and service_id != active["service_id"]):
                    raise DomainError(409, "The current service changed. Try again.")
                selected = active
                db.execute(
                    "INSERT OR IGNORE INTO attendance VALUES (?,?,?)", (reader_id, active["service_id"], _now()),
                )
            elif service_id is not None:
                self.authorize_reader(identity, service_id, db)
                selected = self._service(db, service_id)
                if selected["day"] != (day["day"] if day else None):
                    attended = db.execute(
                        """SELECT s.* FROM services s JOIN attendance a USING(service_id)
                        WHERE s.day=? AND a.reader_id=? ORDER BY a.joined_at DESC""",
                        (selected["day"], reader_id),
                    ).fetchall()
            elif attended:
                selected = attended[0]
            elif active is not None:
                selected = active
                db.execute("INSERT OR IGNORE INTO attendance VALUES (?,?,?)", (reader_id, active["service_id"], _now()))
            elif day is not None and day["final_service_id"]:
                selected = self._service(db, day["final_service_id"])
            if selected is not None and day is not None and selected["service_id"] == day["final_service_id"]:
                created = db.execute(
                    "INSERT OR IGNORE INTO archive_grants VALUES (?,?,?)", (reader_id, selected["service_id"], _now()),
                )
                if created.rowcount:
                    self._outbox(db, selected["service_id"], "archive_grant", reader_id, 1)
            choices = [dict(row) for row in attended]
            if selected is not None and all(row["service_id"] != selected["service_id"] for row in choices):
                choices.insert(0, dict(selected))
            phase = "waiting"
            if selected is not None:
                phase = {"live": "live", "ending": "live", "ended": "ended", "interrupted": "pending"}.get(
                    selected["state"], "waiting",
                )
            elif latest is not None and latest["state"] == "interrupted":
                phase = "pending"
            return {
                "phase": phase, "service": dict(selected) if selected is not None else None,
                "services": choices, "current_service": dict(active) if active is not None else None,
            }

    def add_verifier(self, name: str) -> Record:
        name = " ".join(name.split())
        if not name:
            raise DomainError(422, "Enter the verifier’s name.")
        with self.transaction() as db:
            db.execute("INSERT OR IGNORE INTO verifiers VALUES (?,?)", (str(uuid4()), name))
            return dict(_found(db.execute("SELECT * FROM verifiers WHERE name=?", (name,)).fetchone()))

    def verifiers(self) -> list[Record]:
        with self.connection() as db:
            return [dict(row) for row in db.execute("SELECT * FROM verifiers ORDER BY name")]

    def invite(self, service_id: str, verifier_id: str) -> Record:
        alphabet = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"
        code = "-".join("".join(secrets.choice(alphabet) for _ in range(4)) for _ in range(3))
        with self.transaction() as db:
            service = self._service(db, service_id)
            verifier = _found(db.execute(
                "SELECT * FROM verifiers WHERE verifier_id=?", (verifier_id,),
            ).fetchone(), "Choose a named verifier.")
            assigned = db.execute(
                "SELECT 1 FROM assignments WHERE service_id=? AND verifier_id=? AND revoked_at IS NULL",
                (service_id, verifier_id),
            ).fetchone()
            if service["state"] not in ("prepared", "live") and not assigned:
                raise DomainError(409, "Only an existing assignment can sign in again after End.")
            invitation_id, expires = str(uuid4()), _now() + INVITATION_SECONDS
            db.execute(
                "INSERT INTO invitations VALUES (?,?,?,?,?,NULL,NULL)",
                (invitation_id, service_id, verifier_id, _encode_invite(code), expires),
            )
            return {"invitation_id": invitation_id, "verification_code": code, "verifier_id": verifier_id,
                    "name": verifier["name"], "expires_at": expires, "accepted_at": None}

    def invitations(self, service_id: str) -> Record:
        with self.connection() as db:
            self._service(db, service_id)
            pending = db.execute(
                """SELECT invitation_id,verifier_id,name,expires_at,accepted_at,withdrawn_at
                FROM invitations JOIN verifiers USING(verifier_id) WHERE service_id=? ORDER BY expires_at DESC""",
                (service_id,),
            )
            assigned = db.execute(
                """SELECT assignment_id,verifier_id,name,accepted_at,revoked_at
                FROM assignments JOIN verifiers USING(verifier_id) WHERE service_id=? ORDER BY accepted_at DESC""",
                (service_id,),
            )
            assignments = []
            for row in assigned:
                devices = db.execute(
                    """SELECT session_id,created_at,expires_at,revoked_at FROM verifier_sessions
                    WHERE assignment_id=? ORDER BY created_at DESC""", (row["assignment_id"],),
                )
                assignments.append({**dict(row), "devices": [dict(device) for device in devices]})
            return {"invitations": [dict(row) for row in pending], "assignments": assignments}

    def withdraw_invitation(self, service_id: str, invitation_id: str) -> None:
        with self.transaction() as db:
            invitation = _found(db.execute(
                "SELECT * FROM invitations WHERE service_id=? AND invitation_id=?", (service_id, invitation_id),
            ).fetchone(), "Invitation unavailable.")
            if invitation["accepted_at"] is not None:
                raise DomainError(409, "This invitation has already been accepted.")
            db.execute("UPDATE invitations SET withdrawn_at=COALESCE(withdrawn_at,?) WHERE invitation_id=?", (_now(), invitation_id))

    def revoke_assignment(self, service_id: str, assignment_id: str) -> None:
        with self.transaction() as db:
            assignment = _found(db.execute(
                "SELECT * FROM assignments WHERE assignment_id=? AND service_id=?", (assignment_id, service_id),
            ).fetchone())
            if assignment["revoked_at"] is not None:
                return
            now = _now()
            db.execute("UPDATE assignments SET revoked_at=? WHERE assignment_id=?", (now, assignment_id))
            db.execute("UPDATE verifier_sessions SET revoked_at=? WHERE assignment_id=? AND revoked_at IS NULL", (now, assignment_id))
            db.execute(
                "UPDATE invitations SET withdrawn_at=? WHERE service_id=? AND verifier_id=? AND accepted_at IS NULL AND withdrawn_at IS NULL",
                (now, service_id, assignment["verifier_id"]),
            )
            self._outbox(db, service_id, "assignment_revoked", assignment_id, 1)

    def revoke_device(self, service_id: str, assignment_id: str, session_id: str) -> None:
        with self.transaction() as db:
            row = _found(db.execute(
                """SELECT vs.digest,vs.revoked_at FROM verifier_sessions vs JOIN assignments a USING(assignment_id)
                WHERE a.service_id=? AND a.assignment_id=? AND vs.session_id=?""",
                (service_id, assignment_id, session_id),
            ).fetchone(), "Sign-in unavailable.")
            if row["revoked_at"] is None:
                db.execute("UPDATE verifier_sessions SET revoked_at=? WHERE session_id=?", (_now(), session_id))
                self._outbox(db, service_id, "verifier_session", row["digest"], 2)

    def _invitation(self, db: sqlite3.Connection, code: str) -> sqlite3.Row:
        row = db.execute(
            """SELECT i.*,v.name FROM invitations i JOIN verifiers v USING(verifier_id)
            WHERE digest=? AND expires_at>? AND accepted_at IS NULL AND withdrawn_at IS NULL""",
            (_encode_invite(code), _now()),
        ).fetchone()
        return _found(row, "Invitation expired, already used, or unavailable. Ask AV for a fresh code.")

    def preview_invitation(self, code: str) -> Record:
        with self.transaction(write=False) as db:
            row = self._invitation(db, code)
            return {"name": row["name"], "expires_at": row["expires_at"], "service": dict(self._service(db, row["service_id"]))}

    def accept_invitation(self, code: str) -> tuple[str, Record]:
        with self.transaction() as db:
            row = self._invitation(db, code)
            service = self._service(db, row["service_id"])
            assignment = db.execute(
                "SELECT * FROM assignments WHERE service_id=? AND verifier_id=? AND revoked_at IS NULL",
                (row["service_id"], row["verifier_id"]),
            ).fetchone()
            if assignment is None and service["state"] not in ("prepared", "live"):
                raise DomainError(409, "The pending invitation no longer applies to this service.")
            now = _now()
            assignment_id = assignment["assignment_id"] if assignment else str(uuid4())
            if assignment is None:
                db.execute(
                    "INSERT INTO assignments VALUES (?,?,?,?,NULL)",
                    (assignment_id, row["service_id"], row["verifier_id"], now),
                )
                self._outbox(db, row["service_id"], "assignment_accepted", assignment_id, 1)
            db.execute("UPDATE invitations SET accepted_at=? WHERE invitation_id=?", (now, row["invitation_id"]))
            token = secrets.token_urlsafe(32)
            session_key = _digest(token)
            db.execute(
                "INSERT INTO verifier_sessions VALUES (?,?,?,?,?,NULL)",
                (session_key, assignment_id, str(uuid4()), now, now + VERIFIER_SESSION_SECONDS),
            )
            self._outbox(db, row["service_id"], "verifier_session", session_key, 1)
            return token, self.verifier_assignment(token, row["service_id"], db)

    def verifier_assignment(
        self, token: str | None, service_id: str | None = None, connection: sqlite3.Connection | None = None,
    ) -> Record:
        if connection is None:
            with self.transaction(write=False) as db:
                return self.verifier_assignment(token, service_id, db)
        if not token:
            raise DomainError(401, "Enter a verifier invitation code.")
        row = connection.execute(
            """SELECT a.*,v.name,vs.expires_at FROM verifier_sessions vs JOIN assignments a USING(assignment_id)
            JOIN verifiers v USING(verifier_id)
            WHERE vs.digest=? AND vs.expires_at>? AND vs.revoked_at IS NULL AND a.revoked_at IS NULL""",
            (_digest(token), _now()),
        ).fetchone()
        if row is None or (service_id is not None and row["service_id"] != service_id):
            raise DomainError(401, "Verifier access expired or was revoked.")
        return {**dict(row), "service": dict(self._service(connection, row["service_id"]))}

    def sign_out_verifier(self, token: str | None) -> None:
        if not token:
            return
        with self.transaction() as db:
            session_key = _digest(token)
            row = db.execute(
                """SELECT a.service_id,vs.revoked_at FROM verifier_sessions vs JOIN assignments a USING(assignment_id)
                WHERE digest=?""", (session_key,),
            ).fetchone()
            if row and row["revoked_at"] is None:
                db.execute("UPDATE verifier_sessions SET revoked_at=? WHERE digest=?", (_now(), session_key))
                self._outbox(db, row["service_id"], "verifier_session", session_key, 2)

    def _apply_correction(
        self, db: sqlite3.Connection, service_id: str, passage_id: str, actor: str,
        base_revision: int, changes: dict[str, str],
    ) -> Record:
        service = self._service(db, service_id)
        if service["state"] != "live":
            raise DomainError(409, "Live publishing is closed for this service.")
        current = self._passage(db, service_id, passage_id)
        if current["revision"] != base_revision:
            raise DomainError(409, "The passage changed. Review the current wording before publishing.",
                              current=self._public_passage(current))
        if not changes.keys() <= {"id", "en"}:
            raise DomainError(422, "Select Indonesian or English for the correction.")
        changed = [field for field in ("id", "en") if field in changes and changes[field] != current[f"{field}_text"]]
        if not changed:
            raise DomainError(422, "Change at least one language before publishing.")
        db.execute(
            """UPDATE passages SET revision=revision+1,id_text=?,en_text=?,id_editor=?,en_editor=?,
            origin='verifier',changed=? WHERE passage_id=?""",
            (changes.get("id", current["id_text"]), changes.get("en", current["en_text"]),
             actor if "id" in changed else current["id_editor"], actor if "en" in changed else current["en_editor"],
             _json(changed), passage_id),
        )
        event = self._write_revision(db, service_id, passage_id, "passage.replaced", actor)
        return {"passage": event["passage"], "cursor": event["cursor"], "changed": changed}

    def publish_suggestion(
        self, connection: sqlite3.Connection, service_id: str, passage_id: str, actor: str,
        base_revision: int, changes: dict[str, str],
    ) -> Record:
        return self._apply_correction(connection, service_id, passage_id, actor, base_revision, changes)

    def correct(
        self, token: str | None, service_id: str, passage_id: str, base_revision: int,
        changes: dict[str, str], action_id: str, *, case_id: str | None = None, case_version: int | None = None,
        suggestion_id: str | None = None, resolve_suggestion: SuggestionResolver | None = None,
    ) -> Record:
        scope = f"{service_id}:correction"
        payload = {"passage_id": passage_id, "base_revision": base_revision, "changes": changes,
                   "case_id": case_id, "case_version": case_version, "suggestion_id": suggestion_id}
        with self.transaction() as db:
            actor = self.verifier_assignment(token, service_id, db)["verifier_id"]
            receipt = self._action(db, scope, actor, action_id, payload)
            if receipt is not None:
                return receipt
            receipt = self._apply_correction(db, service_id, passage_id, actor, base_revision, changes)
            if case_id is not None:
                self._dispose_flag(
                    db, service_id, actor, case_id, case_version, "resolved",
                    passage_id=passage_id, resulting_revision=receipt["passage"]["revision"],
                )
            if suggestion_id is not None:
                if resolve_suggestion is None:
                    raise DomainError(409, "The suggestion cannot be reviewed at this origin.")
                resolve_suggestion(db, service_id, passage_id, suggestion_id, actor, receipt["passage"]["revision"])
            return self._save_action(db, scope, actor, action_id, payload, {"action_id": action_id, **receipt})

    def correction_receipt(self, token: str | None, service_id: str, action_id: str) -> Record:
        with self.transaction(write=False) as db:
            actor = self.verifier_assignment(token, service_id, db)["verifier_id"]
            row = _found(db.execute(
                "SELECT receipt FROM actions WHERE scope=? AND actor=? AND action_id=?",
                (f"{service_id}:correction", actor, action_id),
            ).fetchone(), "Correction receipt unavailable.")
            return json.loads(row["receipt"])

    def report_flag(
        self, identity: str | None, service_id: str, passage_id: str, observed_revision: int, action_id: str,
        language: Language, *, source: Literal["audience", "verifier"] = "audience",
        edition_id: str | None = None, edition_text: tuple[str, str] | None = None,
    ) -> Record:
        with self.transaction() as db:
            if source == "audience":
                actor = self.authorize_reader(identity, service_id, db)
            else:
                actor = self.verifier_assignment(identity, service_id, db)["verifier_id"]
            key = hmac.new(actor.encode(), service_id.encode(), sha256).hexdigest()
            service = self._service(db, service_id)
            passage = self._passage(db, service_id, passage_id)
            if edition_id is None:
                edition_id = service["edition_id"]
            if edition_id == service["edition_id"]:
                revision = _found(db.execute(
                    "SELECT id_text,en_text FROM revisions WHERE passage_id=? AND revision=?",
                    (passage["passage_id"], observed_revision),
                ).fetchone(), "Passage unavailable.")
                edition_text = (revision["id_text"], revision["en_text"])
            elif edition_text is None:
                raise DomainError(404, "Passage unavailable.")
            scope = f"{service_id}:flag"
            payload = {"passage_id": passage_id, "observed_revision": observed_revision,
                       "edition_id": edition_id, "language": language, "source": source}
            previous = self._action(db, scope, key, action_id, payload)
            if previous is not None:
                return previous
            now = _now()
            action_count = db.execute(
                "SELECT count(*) FROM actions WHERE scope=? AND actor=? AND created_at>?",
                (scope, key, now - FLAG_WINDOW_SECONDS),
            ).fetchone()[0]
            if action_count >= FLAG_ACTION_LIMIT:
                raise DomainError(429, "Too many reports. Try again later.", retry_after=FLAG_WINDOW_SECONDS)
            case = db.execute(
                """SELECT * FROM flag_cases WHERE service_id=? AND edition_id=? AND passage_id=?
                AND observed_revision=? AND source=?""",
                (service_id, edition_id, passage_id, observed_revision, source),
            ).fetchone()
            if case is not None:
                duplicate = db.execute(
                    "SELECT receipt_id,language FROM flag_reports WHERE case_id=? AND browser_key=?", (case["case_id"], key),
                ).fetchone()
                if duplicate is not None:
                    return self._save_action(db, scope, key, action_id, payload, dict(duplicate))
            recent = db.execute(
                """SELECT count(*),MIN(r.created_at) FROM flag_reports r JOIN flag_cases c USING(case_id)
                WHERE c.service_id=? AND r.browser_key=? AND r.created_at>?""",
                (service_id, key, now - FLAG_WINDOW_SECONDS),
            ).fetchone()
            if recent[0] >= FLAG_LIMIT:
                raise DomainError(429, "Too many reports. Try again later.",
                                  retry_after=max(1, int(recent[1] + FLAG_WINDOW_SECONDS - now) + 1))
            case_id = case["case_id"] if case is not None else str(uuid5(
                NAMESPACE_URL, _json(["harmoni-flag", service_id, edition_id, passage_id, observed_revision, source]),
            ))
            if case is None:
                db.execute(
                    """INSERT INTO flag_cases(case_id,service_id,edition_id,passage_id,observed_revision,source,
                    created_at,reported_id,reported_en) VALUES (?,?,?,?,?,?,?,?,?)""",
                    (case_id, service_id, edition_id, passage_id, observed_revision, source, now, *edition_text),
                )
            receipt_id = str(uuid4())
            db.execute("INSERT INTO flag_reports VALUES (?,?,?,?,?)", (case_id, key, receipt_id, language, now))
            self._outbox(db, service_id, "flag_report", receipt_id, 1)
            return self._save_action(db, scope, key, action_id, payload, {"receipt_id": receipt_id, "language": language})

    def flag_cases(self, token: str | None, service_id: str) -> list[Record]:
        with self.transaction(write=False) as db:
            self.verifier_assignment(token, service_id, db)
            rows = db.execute(
                """SELECT c.*,SUM(r.language IS NULL) AS passage,SUM(r.language='id') AS id,
                   SUM(r.language='en') AS en,SUM(r.language='both') AS both
                   FROM flag_cases c JOIN flag_reports r USING(case_id) WHERE c.service_id=?
                   GROUP BY c.case_id ORDER BY (c.state='open') DESC,c.created_at DESC""", (service_id,),
            )
            cases = []
            for row in rows:
                case = dict(row)
                case["counts"] = {name: case.pop(name) or 0 for name in ("passage", "id", "en", "both")}
                case["reported"] = {"id": case.pop("reported_id"), "en": case.pop("reported_en")}
                case["current"] = self._public_passage(self._passage(db, service_id, row["passage_id"]))
                cases.append(case)
            return cases

    def _dispose_flag(
        self, db: sqlite3.Connection, service_id: str, actor: str, case_id: str, version: int | None,
        state: Literal["resolved", "dismissed"], *, passage_id: str | None = None,
        resulting_revision: int | None = None, resulting_draft_id: str | None = None,
    ) -> Record:
        case = _found(db.execute(
            "SELECT * FROM flag_cases WHERE service_id=? AND case_id=?", (service_id, case_id),
        ).fetchone(), "Review case unavailable.")
        if (case["version"] != version or case["state"] != "open" or
                (passage_id is not None and case["passage_id"] != passage_id)):
            raise DomainError(409, "The report changed. Refresh the review queue.", version=case["version"], state=case["state"])
        revision = case["version"] + 1
        now = _now()
        db.execute(
            """UPDATE flag_cases SET state=?,version=?,decided_at=?,reviewer_id=?,resulting_revision=?,
            resulting_draft_id=? WHERE case_id=?""",
            (state, revision, now, actor, resulting_revision, resulting_draft_id, case_id),
        )
        db.execute(
            "INSERT INTO flag_decisions VALUES (?,?,?,?,?,?,?)",
            (case_id, revision, state, actor, now, resulting_revision, resulting_draft_id),
        )
        self._outbox(db, service_id, "flag_disposition", case_id, revision)
        return {"case_id": case_id, "state": state, "version": revision, "decided_at": now}

    def dispose_flag(
        self, token: str | None, service_id: str, case_id: str, version: int,
        state: Literal["resolved", "dismissed"], action_id: str,
    ) -> Record:
        scope = f"{service_id}:flag_disposition"
        payload = {"case_id": case_id, "version": version, "state": state}
        with self.transaction() as db:
            actor = self.verifier_assignment(token, service_id, db)["verifier_id"]
            receipt = self._action(db, scope, actor, action_id, payload)
            if receipt is not None:
                return receipt
            receipt = self._dispose_flag(db, service_id, actor, case_id, version, state)
            return self._save_action(db, scope, actor, action_id, payload, receipt)

    def resolve_flag_in_draft(
        self, connection: sqlite3.Connection, service_id: str, actor: str, case_id: str,
        case_version: int | None, draft_id: str, draft_revision: int, edited: set[str],
    ) -> Record:
        case = _found(connection.execute(
            "SELECT passage_id FROM flag_cases WHERE service_id=? AND case_id=?", (service_id, case_id),
        ).fetchone(), "Review case unavailable.")
        if case["passage_id"] not in edited:
            raise DomainError(409, "This edit does not change the flagged passage.")
        return self._dispose_flag(connection, service_id, actor, case_id, case_version, "resolved",
                                  resulting_revision=draft_revision, resulting_draft_id=draft_id)
