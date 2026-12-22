"""Durable booth state, named verifier access and live review."""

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
import unicodedata
from uuid import NAMESPACE_URL, uuid4, uuid5

from archive_journal import ArchiveJournal
from audience_access import AudiencePassphraseUnreadable, default_passphrase, protect_passphrase, read_passphrase


Record = dict[str, Any]
Language = Literal["id", "en", "both"] | None
SINGAPORE = timezone(timedelta(hours=8))
INVITATION_SECONDS = 200 * 3600
LEGACY_INVITATION_SECONDS = 20 * 60
INVITATION_ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"
OPEN_INVITATION = "accepted_at IS NULL AND withdrawn_at IS NULL AND expired_at IS NULL AND closed_at IS NULL"
INVALID_INVITATION = "Invitation expired, already used, or unavailable. Ask AV for a fresh code."
FLAG_LIMIT = 20
FLAG_WINDOW_SECONDS = 3600
FLAG_ACTION_LIMIT = 80


SCHEMA = """
CREATE TABLE IF NOT EXISTS booth_audience_access (
    singleton INTEGER PRIMARY KEY CHECK (singleton=1), passphrase BLOB NOT NULL
);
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
CREATE TABLE IF NOT EXISTS capture_inventory (
    service_id TEXT NOT NULL REFERENCES services(service_id),
    segment_id TEXT NOT NULL, error TEXT, PRIMARY KEY(service_id,segment_id)
);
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
    created_at REAL NOT NULL, expires_at REAL NOT NULL, revoked_at REAL
);
CREATE TABLE IF NOT EXISTS attendance (
    reader_id TEXT NOT NULL REFERENCES readers(reader_id),
    service_id TEXT NOT NULL REFERENCES services(service_id), joined_at REAL NOT NULL,
    PRIMARY KEY(reader_id, service_id)
);
-- Local permission to reopen a final service without recording live attendance.
CREATE TABLE IF NOT EXISTS archive_grants (
    reader_id TEXT NOT NULL REFERENCES readers(reader_id),
    service_id TEXT NOT NULL REFERENCES services(service_id), granted_at REAL NOT NULL,
    PRIMARY KEY(reader_id, service_id)
);
CREATE TABLE IF NOT EXISTS verifiers (
    verifier_id TEXT PRIMARY KEY, name TEXT NOT NULL COLLATE NOCASE UNIQUE
);
CREATE TABLE IF NOT EXISTS verifier_list_dismissals (
    service_id TEXT NOT NULL REFERENCES services(service_id),
    verifier_id TEXT NOT NULL REFERENCES verifiers(verifier_id) ON DELETE CASCADE,
    PRIMARY KEY(service_id, verifier_id)
);
CREATE TABLE IF NOT EXISTS verifier_roster_audit (
    verifier_id TEXT NOT NULL, operation TEXT NOT NULL, actor_role TEXT NOT NULL, created_at REAL NOT NULL
);
CREATE TABLE IF NOT EXISTS invitations (
    invitation_id TEXT PRIMARY KEY, service_id TEXT REFERENCES services(service_id),
    verifier_id TEXT NOT NULL REFERENCES verifiers(verifier_id), digest TEXT NOT NULL UNIQUE,
    expires_at REAL NOT NULL, accepted_at REAL, withdrawn_at REAL
);
CREATE TABLE IF NOT EXISTS verifier_invitation_audit (
    audit_id INTEGER PRIMARY KEY, service_id TEXT NOT NULL, verifier_id TEXT NOT NULL,
    invitation_id TEXT NOT NULL, action TEXT NOT NULL, actor TEXT NOT NULL, created_at REAL NOT NULL
);
CREATE TABLE IF NOT EXISTS revoked_invitation_keys (
    key_id TEXT PRIMARY KEY, revoked_at REAL NOT NULL
);
CREATE TABLE IF NOT EXISTS assignments (
    assignment_id TEXT PRIMARY KEY, service_id TEXT REFERENCES services(service_id),
    verifier_id TEXT NOT NULL REFERENCES verifiers(verifier_id), accepted_at REAL NOT NULL,
    revoked_at REAL
);
CREATE UNIQUE INDEX IF NOT EXISTS active_assignment ON assignments(service_id, verifier_id)
    WHERE revoked_at IS NULL;
CREATE TABLE IF NOT EXISTS verifier_sessions (
    digest TEXT PRIMARY KEY, assignment_id TEXT NOT NULL REFERENCES assignments(assignment_id),
    session_id TEXT NOT NULL UNIQUE, created_at REAL NOT NULL, expires_at REAL, revoked_at REAL
);
CREATE TABLE IF NOT EXISTS flag_cases (
    case_id TEXT PRIMARY KEY, service_id TEXT NOT NULL REFERENCES services(service_id),
    edition_id TEXT NOT NULL, passage_id TEXT NOT NULL REFERENCES passages(passage_id),
    observed_revision INTEGER NOT NULL, source TEXT NOT NULL, created_at REAL NOT NULL,
    reported_id TEXT NOT NULL, reported_en TEXT NOT NULL, state TEXT NOT NULL DEFAULT 'open',
    version INTEGER NOT NULL DEFAULT 0, decided_at REAL, reviewer_id TEXT, resulting_revision INTEGER,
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
    PRIMARY KEY(case_id, version)
);
CREATE TABLE IF NOT EXISTS live_suggestions (
    suggestion_id TEXT PRIMARY KEY, service_id TEXT NOT NULL REFERENCES services(service_id),
    passage_id TEXT NOT NULL REFERENCES passages(passage_id), base_revision INTEGER NOT NULL,
    producer_id TEXT NOT NULL, external_id TEXT NOT NULL, changes TEXT NOT NULL, rationale TEXT,
    state TEXT NOT NULL DEFAULT 'open', created_at REAL NOT NULL,
    decided_by TEXT, decided_at REAL, decision_revision INTEGER, UNIQUE(producer_id, external_id)
);
CREATE INDEX IF NOT EXISTS open_live_suggestions ON live_suggestions(service_id,created_at) WHERE state='open';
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


def verifier_name_key(name: str) -> str:
    folded = unicodedata.normalize("NFKC", name).casefold()
    return " ".join(unicodedata.normalize("NFKC", folded).split())


def _found(row: sqlite3.Row | None, message: str = "Service access unavailable.") -> sqlite3.Row:
    if row is None:
        raise DomainError(404, message)
    return row


class ServiceStore:
    journal: ArchiveJournal | None = None

    def __init__(
        self, path: str | Path, *,
        invitation_keys: dict[str, bytes] | None = None, invitation_key_id: str | None = None,
        revoked_invitation_key_ids: set[str] | None = None,
    ) -> None:
        self.path = Path(path).resolve()
        self.invitation_keys = dict(invitation_keys or {})
        self.invitation_key_id = invitation_key_id
        revoked_keys = revoked_invitation_key_ids or set()
        if invitation_key_id in revoked_keys:
            raise ValueError("The active invitation issuing key cannot be revoked.")
        if any(len(key) < 32 for key in self.invitation_keys.values()):
            raise ValueError("Invitation issuing keys must be at least 32 bytes.")
        self.reader_lifetime_seconds = int(os.getenv("HARMONI_READER_RETENTION_DAYS", "90")) * 86400
        if self.reader_lifetime_seconds <= 0:
            raise ValueError("HARMONI_READER_RETENTION_DAYS must be positive.")
        self.path.parent.mkdir(parents=True, exist_ok=True)
        with self.connection() as db:
            db.execute("PRAGMA journal_mode=WAL")
            db.executescript(SCHEMA)
            self._migrate_roster(db)
            self._migrate_verifier_access(db)
        with self.transaction() as db:
            self._migrate_invitations(db, revoked_keys)

    @staticmethod
    def _migrate_roster(db: sqlite3.Connection) -> None:
        if "name_key" in {row["name"] for row in db.execute("PRAGMA table_info(verifiers)")}:
            return
        db.execute("PRAGMA foreign_keys=OFF")
        db.execute("BEGIN IMMEDIATE")
        try:
            if "name_key" not in {row["name"] for row in db.execute("PRAGMA table_info(verifiers)")}:
                rows = [(row["verifier_id"], row["name"], verifier_name_key(row["name"]))
                        for row in db.execute("SELECT verifier_id,name FROM verifiers")]
                db.execute("""CREATE TABLE verifiers_with_name_key (
                    verifier_id TEXT PRIMARY KEY, name TEXT NOT NULL, name_key TEXT NOT NULL,
                    archived_at REAL, version INTEGER NOT NULL DEFAULT 0, name_conflict INTEGER NOT NULL DEFAULT 0
                )""")
                db.executemany("INSERT INTO verifiers_with_name_key(verifier_id,name,name_key) VALUES (?,?,?)", rows)
                db.execute("""UPDATE verifiers_with_name_key SET name_conflict=1 WHERE name_key IN (
                    SELECT name_key FROM verifiers_with_name_key GROUP BY name_key HAVING count(*)>1
                )""")
                db.execute("DROP TABLE verifiers")
                db.execute("ALTER TABLE verifiers_with_name_key RENAME TO verifiers")
                db.execute("CREATE INDEX verifier_name_lookup ON verifiers(name_key)")
                db.execute("CREATE UNIQUE INDEX verifier_unique_name ON verifiers(name_key) WHERE name_conflict=0")
                if db.execute("PRAGMA foreign_key_check").fetchone():
                    raise sqlite3.IntegrityError("Verifier migration found invalid references.")
            db.commit()
        except BaseException:
            db.rollback()
            raise
        finally:
            db.execute("PRAGMA foreign_keys=ON")

    @staticmethod
    def _migrate_verifier_access(db: sqlite3.Connection) -> None:
        """Allow roster grants and persistent sign-ins without changing existing scopes or deadlines."""
        def required_changes() -> list[tuple[str, str, str]]:
            return [
                (name, field, kind) for name, field, kind in (
                    ("assignments", "service_id", "TEXT"),
                    ("invitations", "service_id", "TEXT"),
                    ("verifier_sessions", "expires_at", "REAL"),
                )
                if any(col["name"] == field and col["notnull"]
                       for col in db.execute(f"PRAGMA table_info({name})"))
            ]
        if not required_changes():
            return
        db.execute("PRAGMA foreign_keys=OFF")
        db.execute("BEGIN IMMEDIATE")
        try:
            for name, field, kind in required_changes():
                # Keep all prior columns (including invitation key rotation data),
                # indexes, triggers and foreign keys while relaxing one constraint.
                ddl = db.execute("SELECT sql FROM sqlite_schema WHERE type='table' AND name=?", (name,)).fetchone()[0]
                extras = db.execute(
                    "SELECT sql FROM sqlite_schema WHERE tbl_name=? AND type IN ('index','trigger') AND sql IS NOT NULL",
                    (name,),
                ).fetchall()
                columns = ddl[ddl.index("("):]
                updated = columns.replace(f"{field} {kind} NOT NULL", f"{field} {kind}", 1)
                if updated == columns:
                    raise sqlite3.IntegrityError("Unrecognized verifier table definition.")
                db.execute(f"CREATE TABLE scoped_{name} {updated}")
                db.execute(f"INSERT INTO scoped_{name} SELECT * FROM {name}")
                db.execute(f"DROP TABLE {name}")
                db.execute(f"ALTER TABLE scoped_{name} RENAME TO {name}")
                for (query,) in extras:
                    db.execute(query)
            if db.execute("PRAGMA foreign_key_check").fetchone():
                raise sqlite3.IntegrityError("Verifier access migration found invalid references.")
            db.commit()
        except BaseException:
            db.rollback()
            raise
        finally:
            db.execute("PRAGMA foreign_keys=ON")

    def _migrate_invitations(self, db: sqlite3.Connection, revoked_keys: set[str]) -> None:
        columns = {row["name"] for row in db.execute("PRAGMA table_info(invitations)")}
        additions = {
            "created_at": "REAL", "purpose": "TEXT", "assignment_id": "TEXT",
            "key_id": "TEXT", "nonce": "TEXT", "version": "INTEGER NOT NULL DEFAULT 0",
            "replacement_id": "TEXT", "closed_at": "REAL", "expired_at": "REAL",
        }
        for name, definition in additions.items():
            if name not in columns:
                db.execute(f"ALTER TABLE invitations ADD COLUMN {name} {definition}")
        # A legacy device code was issued after its assignment was accepted.
        # Sibling first-access codes from before acceptance cannot sign in a new device.
        db.execute(
            """UPDATE invitations SET created_at=expires_at-?, assignment_id=(
                   SELECT a.assignment_id FROM assignments a
                   WHERE a.service_id IS invitations.service_id AND a.verifier_id=invitations.verifier_id
                   AND a.accepted_at<=invitations.expires_at-?
                   AND (a.revoked_at IS NULL OR a.revoked_at>invitations.expires_at-?)
                   ORDER BY a.accepted_at DESC LIMIT 1
               ) WHERE purpose IS NULL""",
            (LEGACY_INVITATION_SECONDS,) * 3,
        )
        db.execute(
            """UPDATE invitations SET purpose=CASE WHEN assignment_id IS NULL
               THEN 'first_access' ELSE 'device_sign_in' END WHERE purpose IS NULL""",
        )
        now = _now()
        self._expire_invitations(db, now)
        self._revoke_compromised_invitation_keys(db, revoked_keys, now)
        db.execute(
            f"""UPDATE invitations SET closed_at=?, nonce=NULL, version=version+1
                WHERE {OPEN_INVITATION} AND (
                  (purpose='first_access' AND (
                    EXISTS (SELECT 1 FROM services s WHERE s.service_id=invitations.service_id
                            AND s.state NOT IN ('prepared','live'))
                    OR EXISTS (SELECT 1 FROM assignments a WHERE a.service_id IS invitations.service_id
                               AND a.verifier_id=invitations.verifier_id AND a.revoked_at IS NULL)
                  )) OR (purpose='device_sign_in' AND NOT EXISTS (
                    SELECT 1 FROM assignments a WHERE a.assignment_id=invitations.assignment_id
                    AND a.revoked_at IS NULL
                  ))
                )""", (now,),
        )
        db.execute(
            f"""CREATE UNIQUE INDEX IF NOT EXISTS unspent_named_invite
                ON invitations(service_id, verifier_id)
                WHERE key_id IS NOT NULL AND {OPEN_INVITATION}""",
        )
        db.execute(f"CREATE INDEX IF NOT EXISTS pending_invite_expiry ON invitations(expires_at) WHERE {OPEN_INVITATION}")
        # SQLite treats each NULL as distinct in a compound unique index.
        db.execute(f"""CREATE UNIQUE INDEX IF NOT EXISTS unspent_roster_invite ON invitations(verifier_id)
                       WHERE service_id IS NULL AND {OPEN_INVITATION}""")
        db.execute("""CREATE UNIQUE INDEX IF NOT EXISTS active_roster_grant ON assignments(verifier_id)
                      WHERE service_id IS NULL AND revoked_at IS NULL""")

    def _revoke_compromised_invitation_keys(
        self, db: sqlite3.Connection, configured: set[str], now: float,
    ) -> None:
        db.executemany(
            "INSERT OR IGNORE INTO revoked_invitation_keys(key_id,revoked_at) VALUES (?,?)",
            ((key_id, now) for key_id in configured),
        )
        for (key_id,) in db.execute("SELECT key_id FROM revoked_invitation_keys"):
            if key_id == self.invitation_key_id:
                raise ValueError("The active invitation issuing key is recorded as revoked.")
            self.invitation_keys.pop(key_id, None)
            revoked = db.execute(
                f"""UPDATE invitations SET closed_at=?, nonce=NULL, version=version+1
                    WHERE key_id=? AND {OPEN_INVITATION} RETURNING service_id,verifier_id,invitation_id""",
                (now, key_id),
            ).fetchall()
            for row in revoked:
                self._audit_invitation(db, "issuing_key_revoked", row, now, actor="issuer")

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

    def service(self, service_id: str) -> Record:
        with self.connection() as db:
            return dict(self._service(db, service_id))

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
        if self.journal is not None:
            self.journal.event(db, event)
        return event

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
            if self.journal is not None:
                self.journal.enrol(db, service)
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
            self._close_invitations_on_end(db, service_id, _now())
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
                if self.journal is not None:
                    self.journal.close_day(db, final_id, skip)
            receipt = {"run_id": run_id, "day": run["day"], "sequence": sequence,
                       "final_service_id": final_id, "closed": True, "skipped_ku2": skip}
            return self._save_action(db, scope, "booth", action_id, payload, receipt)

    def close_due_days(self, *, now: datetime | None = None) -> list[Record]:
        local = (now or datetime.now(SINGAPORE)).astimezone(SINGAPORE)
        last_due = local.date() if local.hour >= 22 else local.date() - timedelta(days=1)
        with self.connection() as db:
            rows = db.execute(
                """SELECT r.run_id,r.day,r.sequence,s.name,s.run_id AS service_run
                FROM booth_runs r JOIN service_days d USING(day)
                JOIN services s ON s.service_id=(
                    SELECT service_id FROM services WHERE day=d.day AND state='ended' ORDER BY started_at DESC LIMIT 1
                )
                WHERE d.day<=? AND d.closed_at IS NULL
                AND r.rowid=(SELECT MAX(r2.rowid) FROM booth_runs r2 WHERE r2.day=d.day)
                ORDER BY d.day""", (last_due.isoformat(),),
            ).fetchall()
        closed = []
        for row in rows:
            # A late KU1 in the current run still has a KU2 decision pending.
            # Keep the overnight fallback for an unattended or restarted booth.
            if (row["day"] == local.date().isoformat() and row["run_id"] == row["service_run"]
                    and row["name"].casefold() == "ku1"):
                continue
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
                self._close_invitations_on_end(db, row["service_id"], _now())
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
            # A fresh run after a verified finish starts on standby even on
            # the same Singapore date. Keep an unfinished KU1 visible across
            # restarts, and retain all recording history in services().
            if (run["sequence"] == 0 and day and day["closed_at"] is not None and service
                    and service["state"] == "ended" and service["run_id"] != run_id):
                service = None
            return {**run, "service": dict(service) if service else None, "service_day": dict(day) if day else None}

    def sealed_service_ids(self) -> list[str]:
        with self.connection() as db:
            return [row[0] for row in db.execute("SELECT service_id FROM services WHERE state IN ('ended','interrupted')")]

    def note_capture(self, service_id: str, segments: tuple[str, ...], error: str | None) -> None:
        """Keep the expected segment IDs independently of the recording volume.

        An empty ID marks a write failure, including a writer that never opened.
        A later successful segment must not erase a gap in the recording.
        """
        with self.transaction() as db:
            db.executemany("INSERT OR IGNORE INTO capture_inventory VALUES (?,?,NULL)",
                           [(service_id, segment) for segment in segments])
            if error:
                db.execute("INSERT OR IGNORE INTO capture_inventory VALUES (?,'',?)", (service_id, error))

    def capture_inventory(self, service_ids: set[str]) -> dict[str, dict[str, str | None]]:
        with self.connection() as db:
            return {sid: dict(db.execute("SELECT segment_id,error FROM capture_inventory WHERE service_id=?", (sid,)))
                    for sid in service_ids}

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
            if get_passphrase is not None or passphrase is not None:
                if get_passphrase is None:
                    row = db.execute("SELECT passphrase FROM booth_audience_access WHERE singleton=1").fetchone()
                    expected = read_passphrase(row[0]) if row else None
                else:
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
                db.execute(
                    "UPDATE readers SET credential_digest=?,expires_at=?,revoked_at=NULL WHERE reader_id=?",
                    (_digest(token), now + self.reader_lifetime_seconds, existing["reader_id"]),
                )
            else:
                db.execute(
                    "INSERT INTO readers (reader_id,credential_digest,created_at,expires_at) VALUES (?,?,?,?)",
                    (str(uuid4()), _digest(token), now, now + self.reader_lifetime_seconds),
                )
            return token

    def booth_passphrase(self, initial: str | None = None) -> str:
        """Migrate a configured phrase or create the booth default once, including concurrent starts."""
        if os.name != "nt":
            # SQLite creates its rollback/WAL files with the database's permissions.
            self.path.chmod(0o600)
        with self.transaction() as db:
            row = db.execute("SELECT passphrase FROM booth_audience_access WHERE singleton=1").fetchone()
            if row:
                return read_passphrase(row[0])
            phrase = (initial or "").strip() or default_passphrase()
            db.execute("INSERT INTO booth_audience_access VALUES (1, ?)", (protect_passphrase(phrase),))
            return phrase

    def set_booth_passphrase(self, new_passphrase: str, *, replace_unreadable: bool = False) -> None:
        phrase = new_passphrase.strip()
        if not phrase or len(phrase) > 128:
            raise ValueError("Enter an audience passphrase of up to 128 characters.")
        with self.transaction() as db:
            row = db.execute("SELECT passphrase FROM booth_audience_access WHERE singleton=1").fetchone()
            try:
                current = read_passphrase(row[0]) if row else None
            except AudiencePassphraseUnreadable:
                if not replace_unreadable:
                    raise
            else:
                if replace_unreadable:
                    raise DomainError(409, "Audience access changed. Reopen booth settings before trying again.")
                if current == phrase:
                    return
            db.execute("INSERT OR REPLACE INTO booth_audience_access VALUES (1, ?)", (protect_passphrase(phrase),))
            if self.journal is not None:
                self.journal.rotate(db, phrase)
            self._revoke_readers(db)

    @staticmethod
    def _revoke_readers(db: sqlite3.Connection) -> None:
        db.execute("UPDATE readers SET revoked_at=? WHERE revoked_at IS NULL", (_now(),))

    def revoke_readers(self) -> None:
        with self.transaction() as db:
            self._revoke_readers(db)

    def authorize_reader(
        self, identity: str | None, service_id: str, connection: sqlite3.Connection | None = None,
    ) -> str:
        if connection is None:
            with self.transaction(write=False) as db:
                return self.authorize_reader(identity, service_id, db)
        reader_id = self._reader(connection, identity)
        entitled = connection.execute(
            """SELECT 1 FROM services s
            WHERE s.service_id=:sid AND s.state IN ('live','ending','ended') AND (
                EXISTS(SELECT 1 FROM attendance WHERE reader_id=:reader AND service_id=:sid)
                OR EXISTS(SELECT 1 FROM archive_grants WHERE reader_id=:reader AND service_id=:sid)
                OR EXISTS(
                    SELECT 1 FROM service_days d WHERE d.final_service_id=:sid AND d.closed_at IS NOT NULL
                    AND d.day=(SELECT MAX(day) FROM service_days WHERE closed_at IS NOT NULL AND final_service_id IS NOT NULL)
                    AND NOT EXISTS(SELECT 1 FROM attendance a JOIN services attended USING(service_id)
                        WHERE a.reader_id=:reader AND attended.day=d.day)
                    AND NOT EXISTS(SELECT 1 FROM services newer WHERE newer.day>d.day AND newer.started_at IS NOT NULL)
                )
            )""",
            {"reader": reader_id, "sid": service_id},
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
                db.execute(
                    "INSERT OR IGNORE INTO archive_grants VALUES (?,?,?)", (reader_id, selected["service_id"], _now()),
                )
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

    @staticmethod
    def _roster_view(row: sqlite3.Row) -> Record:
        return {"verifier_id": row["verifier_id"], "name": row["name"], "archived_at": row["archived_at"],
                "version": row["version"], "name_conflict": bool(row["name_conflict"])}

    @staticmethod
    def _refresh_name_conflict(db: sqlite3.Connection, key: str) -> None:
        db.execute("""UPDATE verifiers SET name_conflict=(
            SELECT count(*)>1 FROM verifiers WHERE name_key=?
        ) WHERE name_key=?""", (key, key))

    @staticmethod
    def _verifier_name(name: str) -> tuple[str, str]:
        name = " ".join(name.split())
        key = verifier_name_key(name)
        if not key or len(name) > 100:
            raise DomainError(422, "Enter a verifier name of up to 100 characters.")
        return name, key

    def _register_roster_name(
        self, db: sqlite3.Connection, verifier_id: str, name: str, *,
        allow_conflicts: bool = True, version: int = 0,
    ) -> Record:
        existing = db.execute("SELECT * FROM verifiers WHERE verifier_id=?", (verifier_id,)).fetchone()
        if existing is not None and existing["version"] >= version:
            return self._roster_view(existing)
        name, key = self._verifier_name(name)
        clash = db.execute("SELECT 1 FROM verifiers WHERE name_key=? AND verifier_id<>?", (key, verifier_id)).fetchone()
        if clash and not allow_conflicts:
            raise DomainError(409, "This name is already on the roster. Use a distinguishable name.")
        if clash:
            db.execute("UPDATE verifiers SET name_conflict=1 WHERE name_key=?", (key,))
        row = db.execute("""INSERT INTO verifiers(verifier_id,name,name_key,version,name_conflict) VALUES (?,?,?,?,?)
            ON CONFLICT(verifier_id) DO UPDATE SET name=excluded.name,name_key=excluded.name_key,
            version=excluded.version,name_conflict=excluded.name_conflict RETURNING *""",
            (verifier_id, name, key, version, int(bool(clash))),
        ).fetchone()
        if existing is not None and existing["name_key"] != key:
            self._refresh_name_conflict(db, existing["name_key"])
        return self._roster_view(row)

    def add_verifier(self, name: str) -> Record:
        name, key = self._verifier_name(name)
        with self.transaction() as db:
            matches = db.execute("SELECT * FROM verifiers WHERE name_key=? LIMIT 2", (key,)).fetchall()
            if len(matches) > 1:
                raise DomainError(409, "Several existing verifiers match this name. Choose Manage on each row and give each verifier a distinct name.")
            if matches:
                return {**self._roster_view(matches[0]), "created": False}
            record = self._register_roster_name(db, str(uuid4()), name, allow_conflicts=False)
            self._audit_roster(db, record["verifier_id"], "added")
            return {**record, "created": True}

    def verifiers(self) -> list[Record]:
        with self.connection() as db:
            return [self._roster_view(row) for row in db.execute(
                "SELECT * FROM verifiers ORDER BY name COLLATE NOCASE, verifier_id",
            )]

    @staticmethod
    def _audit_roster(db: sqlite3.Connection, verifier_id: str, operation: str) -> None:
        db.execute("INSERT INTO verifier_roster_audit VALUES (?,?,'admin',?)", (verifier_id, operation, _now()))

    def _verifier_usage(self, db: sqlite3.Connection, verifier: sqlite3.Row) -> Record:
        verifier_id = verifier["verifier_id"]
        services = db.execute(
            f"""WITH grants AS (
                SELECT service_id, MAX(revoked_at IS NULL) AS active_assignment
                FROM assignments WHERE verifier_id=:vid GROUP BY service_id
            ), invites AS (
                SELECT service_id, MAX(({OPEN_INVITATION}) AND expires_at>:now) AS pending_invitation,
                       MAX(accepted_at IS NOT NULL) AS used
                FROM invitations WHERE verifier_id=:vid GROUP BY service_id
            ), activity AS (SELECT service_id FROM grants UNION SELECT service_id FROM invites)
            SELECT s.service_id,s.name,s.day AS service_day, COALESCE(g.active_assignment,0) AS active_assignment,
                   COALESCE(i.pending_invitation,0) AS pending_invitation,
                   (g.service_id IS NOT NULL OR COALESCE(i.used,0)) AS prior_assignment
            FROM activity JOIN services s USING(service_id) LEFT JOIN grants g USING(service_id)
            LEFT JOIN invites i USING(service_id) ORDER BY s.day DESC,s.created_at DESC""",
            {"vid": verifier_id, "now": _now()},
        ).fetchall()
        history = any(row["prior_assignment"] for row in services) or bool(db.execute(
            """SELECT EXISTS (SELECT 1 FROM revisions WHERE actor_id=:vid) OR
                      EXISTS (SELECT 1 FROM flag_cases WHERE reviewer_id=:vid) OR
                      EXISTS (SELECT 1 FROM flag_decisions WHERE reviewer_id=:vid)""", {"vid": verifier_id},
        ).fetchone()[0])
        blocked = any(row["active_assignment"] or row["pending_invitation"] for row in services)
        roster_grant = db.execute("SELECT 1 FROM assignments WHERE verifier_id=? AND service_id IS NULL",
                                  (verifier_id,)).fetchone()
        history = history or bool(roster_grant)
        blocked = blocked or bool(self._active_verifier_assignment(db, None, verifier_id)
                                  or self._pending_invitations(db, None, verifier_id, _now()))
        return {**self._roster_view(verifier), "services": [dict(row) for row in services],
                "can_delete": not blocked and not history,
                "can_archive": not blocked and history and verifier["archived_at"] is None}

    def verifier_usage(self, verifier_id: str) -> Record:
        with self.transaction(write=False) as db:
            return self._verifier_usage(db, self._roster_row(db, verifier_id))

    @staticmethod
    def _roster_row(db: sqlite3.Connection, verifier_id: str) -> sqlite3.Row:
        return _found(db.execute("SELECT * FROM verifiers WHERE verifier_id=?", (verifier_id,)).fetchone(),
                      "Verifier unavailable.")

    @staticmethod
    def _require_roster_version(verifier: sqlite3.Row, expected_version: int) -> None:
        if verifier["version"] != expected_version:
            raise DomainError(409, "This verifier changed. Refresh the roster and review the action.")

    def delete_verifier(self, verifier_id: str, expected_version: int) -> None:
        with self.transaction() as db:
            row = db.execute("SELECT * FROM verifiers WHERE verifier_id=?", (verifier_id,)).fetchone()
            if row is None and db.execute(
                "SELECT 1 FROM verifier_roster_audit WHERE verifier_id=? AND operation='deleted'", (verifier_id,),
            ).fetchone():
                return
            row = _found(row, "Verifier unavailable.")
            self._require_roster_version(row, expected_version)
            usage = self._verifier_usage(db, row)
            if not usage["can_delete"]:
                raise DomainError(409, "This verifier still has access or retained history.", services=usage["services"])
            db.execute("DELETE FROM invitations WHERE verifier_id=?", (verifier_id,))
            db.execute("DELETE FROM verifiers WHERE verifier_id=?", (verifier_id,))
            self._refresh_name_conflict(db, row["name_key"])
            self._audit_roster(db, verifier_id, "deleted")

    def update_verifier(
        self, verifier_id: str, expected_version: int, *, name: str | None = None, archived: bool | None = None,
    ) -> Record:
        with self.transaction() as db:
            row = self._roster_row(db, verifier_id)
            self._require_roster_version(row, expected_version)
            if name is not None:
                record = self._register_roster_name(db, verifier_id, name, allow_conflicts=False,
                                                    version=row["version"] + 1)
                self._audit_roster(db, verifier_id, "renamed")
                return record
            if archived == (row["archived_at"] is not None):
                return self._roster_view(row)
            if archived:
                usage = self._verifier_usage(db, row)
                if not usage["can_archive"]:
                    raise DomainError(409, "This verifier cannot be archived.", services=usage["services"])
            updated = db.execute("""UPDATE verifiers SET archived_at=?,version=version+1
                WHERE verifier_id=? RETURNING *""", (_now() if archived else None, verifier_id)).fetchone()
            self._audit_roster(db, verifier_id, "archived" if archived else "restored")
            return self._roster_view(updated)

    def dismiss_verifier(self, service_id: str, verifier_id: str) -> None:
        with self.transaction() as db:
            self._service(db, service_id)
            usage = self._verifier_usage(db, self._roster_row(db, verifier_id))
            service = next((row for row in usage["services"] if row["service_id"] == service_id), None)
            if service is None:
                raise DomainError(404, "This verifier has no entry for the selected service.")
            if service["active_assignment"] or service["pending_invitation"]:
                raise DomainError(409, "Withdraw the pending invitation or end this assignment before removing the entry.")
            db.execute("INSERT OR IGNORE INTO verifier_list_dismissals VALUES (?,?)", (service_id, verifier_id))

    def dismissed_verifiers(self, service_id: str) -> list[str]:
        with self.connection() as db:
            return [row["verifier_id"] for row in db.execute(
                "SELECT verifier_id FROM verifier_list_dismissals WHERE service_id=?", (service_id,),
            )]

    def _invitation_service(self, db: sqlite3.Connection, service_id: str | None) -> sqlite3.Row | None:
        return self._service(db, service_id) if service_id is not None else None

    @staticmethod
    def _expire_invitations(db: sqlite3.Connection, now: float) -> None:
        db.execute(
            f"""UPDATE invitations SET expired_at=expires_at, nonce=NULL, version=version+1
                WHERE {OPEN_INVITATION} AND expires_at<=?""", (now,),
        )

    @staticmethod
    def _audit_invitation(
        db: sqlite3.Connection, action: str, row: sqlite3.Row, now: float, *, actor: str = "admin",
    ) -> None:
        db.execute(
            """INSERT INTO verifier_invitation_audit(service_id,verifier_id,invitation_id,action,actor,created_at)
               VALUES (?,?,?,?,?,?)""",
            (row["service_id"] or "all", row["verifier_id"], row["invitation_id"], action, actor, now),
        )

    def _close_invitations_on_end(self, db: sqlite3.Connection, service_id: str, now: float) -> None:
        self._expire_invitations(db, now)
        db.execute(
            f"""UPDATE invitations SET closed_at=?, nonce=NULL, version=version+1
                WHERE service_id=? AND {OPEN_INVITATION} AND purpose='first_access'""",
            (now, service_id),
        )

    @staticmethod
    def _active_verifier_assignment(
        db: sqlite3.Connection, service_id: str | None, verifier_id: str,
    ) -> sqlite3.Row | None:
        return db.execute(
            """SELECT * FROM assignments WHERE service_id IS ? AND verifier_id=? AND revoked_at IS NULL""",
            (service_id, verifier_id),
        ).fetchone()

    @staticmethod
    def _invitation_state(row: sqlite3.Row, now: float) -> str:
        if row["accepted_at"] is not None:
            return "accepted"
        if row["replacement_id"] is not None:
            return "replaced"
        if row["withdrawn_at"] is not None:
            return "withdrawn"
        if row["closed_at"] is not None:
            return "closed"
        if row["expired_at"] is not None or row["expires_at"] <= now:
            return "expired"
        return "pending"

    @staticmethod
    def _invitation_record(db: sqlite3.Connection, service_id: str | None, invitation_id: str) -> sqlite3.Row:
        return _found(db.execute(
            """SELECT i.*, v.name FROM invitations i JOIN verifiers v USING(verifier_id)
               WHERE i.service_id IS ? AND i.invitation_id=?""", (service_id, invitation_id),
        ).fetchone(), "Invitation unavailable.")

    @staticmethod
    def _pending_invitations(
        db: sqlite3.Connection, service_id: str | None, verifier_id: str, now: float,
    ) -> list[sqlite3.Row]:
        return db.execute(
            f"""SELECT i.*, v.name FROM invitations i JOIN verifiers v USING(verifier_id)
                WHERE service_id IS ? AND verifier_id=? AND {OPEN_INVITATION} AND expires_at>?
                ORDER BY created_at DESC, invitation_id""", (service_id, verifier_id, now),
        ).fetchall()

    def _invitation_metadata(self, row: sqlite3.Row, now: float, pending_count: int) -> Record:
        state = self._invitation_state(row, now)
        data = {key: row[key] for key in (
            "invitation_id", "service_id", "verifier_id", "name", "expires_at", "accepted_at", "withdrawn_at",
            "created_at", "purpose", "assignment_id", "version", "replacement_id", "closed_at", "expired_at",
        )}
        return {
            **data, "state": state, "legacy": row["key_id"] is None,
            "revealable": state == "pending" and row["nonce"] is not None and row["key_id"] in self.invitation_keys,
            "pending_count": pending_count, "server_time": now,
        }

    @staticmethod
    def _invitation_code(
        key: bytes, invitation_id: str, service_id: str | None, verifier_id: str, purpose: str, nonce: str,
    ) -> str:
        message = _json(["harmoni.verifier-invitation.v2", invitation_id, service_id, verifier_id, purpose, nonce])
        code = "".join(INVITATION_ALPHABET[value & 31] for value in hmac.digest(key, message.encode(), "sha256")[:12])
        return f"{code[:4]}-{code[4:8]}-{code[8:]}"

    def _redisplay_invitation(self, row: sqlite3.Row) -> str:
        if row["key_id"] is None:
            raise DomainError(409, "This invitation was issued by an earlier version. Replace it to get a shareable link.")
        key = self.invitation_keys.get(row["key_id"])
        if key is None or row["nonce"] is None:
            raise DomainError(503, "The original invitation cannot be displayed. Its issuing key is unavailable.")
        code = self._invitation_code(
            key, row["invitation_id"], row["service_id"], row["verifier_id"], row["purpose"], row["nonce"],
        )
        if not hmac.compare_digest(_encode_invite(code), row["digest"]):
            raise DomainError(503, "The original invitation cannot be displayed. Its issuing key is unavailable.")
        return code

    def _insert_invitation(
        self, db: sqlite3.Connection, service_id: str | None, verifier_id: str, purpose: str, assignment_id: str | None,
        now: float, *, invitation_id: str | None = None,
    ) -> sqlite3.Row:
        key = self.invitation_keys.get(self.invitation_key_id) if self.invitation_key_id else None
        if key is None or db.execute(
            "SELECT 1 FROM revoked_invitation_keys WHERE key_id=?", (self.invitation_key_id,),
        ).fetchone():
            raise DomainError(503, "Invitation issuing is unavailable. Check the server's issuing key.")
        invitation_id = invitation_id or str(uuid4())
        while True:
            nonce = secrets.token_hex(16)
            code = self._invitation_code(key, invitation_id, service_id, verifier_id, purpose, nonce)
            inserted = db.execute(
                """INSERT INTO invitations(
                    invitation_id, service_id, verifier_id, digest, created_at, expires_at, purpose, assignment_id,
                    key_id, nonce
                ) VALUES (?,?,?,?,?,?,?,?,?,?) ON CONFLICT(digest) DO NOTHING""",
                (invitation_id, service_id, verifier_id, _encode_invite(code), now, now + INVITATION_SECONDS,
                 purpose, assignment_id, self.invitation_key_id, nonce),
            )
            if inserted.rowcount:
                break
        db.execute("DELETE FROM verifier_list_dismissals WHERE service_id IS ? AND verifier_id=?", (service_id, verifier_id))
        return self._invitation_record(db, service_id, invitation_id)

    def _invitation_result(
        self, db: sqlite3.Connection, row: sqlite3.Row, now: float, *, created: bool,
    ) -> Record:
        pending_count = len(self._pending_invitations(db, row["service_id"], row["verifier_id"], now))
        result = {**self._invitation_metadata(row, now, pending_count), "created": created}
        if result["revealable"]:
            result["verification_code"] = self._redisplay_invitation(row)
        return result

    @staticmethod
    def _assigned_invitation_result(assignment: sqlite3.Row, name: str, now: float) -> Record:
        return {
            **dict(assignment), "name": name, "state": "closed" if assignment["revoked_at"] is not None else "assigned",
            "closed_at": assignment["revoked_at"], "created": False, "server_time": now,
        }

    def _replay_invitation_action(
        self, db: sqlite3.Connection, service_id: str | None, receipt: Record, now: float,
    ) -> Record:
        if invitation_id := receipt.get("invitation_id"):
            row = self._invitation_record(db, service_id, invitation_id)
            if row["purpose"] != "first_access" or row["accepted_at"] is None:
                return self._invitation_result(db, row, now, created=False)
            assignment_id = row["assignment_id"]
        else:
            assignment_id = receipt["assignment_id"]
        assignment = db.execute(
            """SELECT a.*, v.name FROM assignments a JOIN verifiers v USING(verifier_id)
               WHERE a.service_id IS ? AND a.assignment_id=?""",
            (service_id, assignment_id),
        ).fetchone()
        recalled = _found(assignment)
        return self._assigned_invitation_result(recalled, recalled["name"], now)

    def invite(
        self, service_id: str | None, verifier_id: str, *, purpose: str | None = None, action_id: str | None = None,
    ) -> Record:
        with self.transaction() as db:
            service = self._invitation_service(db, service_id)
            now = _now()
            self._expire_invitations(db, now)
            scope = f"{service_id}:verifier-invitations"
            payload = {"issue": verifier_id, "purpose": purpose}
            if action_id and (receipt := self._action(db, scope, "admin", action_id, payload)) is not None:
                return self._replay_invitation_action(db, service_id, receipt, now)

            verifier = _found(db.execute(
                "SELECT * FROM verifiers WHERE verifier_id=? AND archived_at IS NULL", (verifier_id,),
            ).fetchone(), "Choose a named verifier.")
            assignment = self._active_verifier_assignment(db, service_id, verifier_id)
            # Older browsers used the same endpoint for enrollment and another device.
            purpose = purpose or ("device_sign_in" if assignment is not None else "first_access")
            if purpose == "first_access" and assignment is not None:
                if action_id:
                    self._save_action(db, scope, "admin", action_id, payload, {"assignment_id": assignment["assignment_id"]})
                return self._assigned_invitation_result(assignment, verifier["name"], now)
            if purpose == "first_access" and service is not None and service["state"] not in ("prepared", "live"):
                raise DomainError(409, "Only an existing assignment can sign in again after End.")
            if purpose == "device_sign_in" and assignment is None:
                raise DomainError(409, "An active assignment is required to sign in another device.")
            if purpose not in ("first_access", "device_sign_in"):
                raise DomainError(422, "Choose a valid invitation purpose.")

            pending = self._pending_invitations(db, service_id, verifier_id, now)
            if pending:
                selected = pending[0]
                if selected["purpose"] != purpose:
                    raise DomainError(409, "Invitation purpose changed. Refresh the verifier's invitation.")
            else:
                if purpose == "first_access" and verifier["name_conflict"]:
                    raise DomainError(409, "Distinguish this roster name before inviting the verifier.")
                selected = self._insert_invitation(
                    db, service_id, verifier_id, purpose, assignment["assignment_id"] if assignment else None, now,
                )
                self._audit_invitation(db, "issued", selected, now)
            if action_id:
                self._save_action(db, scope, "admin", action_id, payload, {"invitation_id": selected["invitation_id"]})
            return self._invitation_result(db, selected, now, created=not pending)

    def invitations(self, service_id: str | None) -> Record:
        with self.transaction(write=False) as db:
            service = self._service(db, service_id) if service_id is not None else None
            now = _now()
            rows = db.execute(
                """SELECT i.*, v.name FROM invitations i JOIN verifiers v USING(verifier_id)
                   WHERE i.service_id IS ? ORDER BY i.created_at DESC, i.invitation_id""", (service_id,),
            ).fetchall()
            pending_count: dict[str, int] = {}
            for row in rows:
                if self._invitation_state(row, now) == "pending":
                    verifier_id = row["verifier_id"]
                    pending_count[verifier_id] = pending_count.get(verifier_id, 0) + 1
            assigned = db.execute(
                """SELECT assignment_id,verifier_id,name,accepted_at,revoked_at FROM assignments
                   JOIN verifiers USING(verifier_id) WHERE service_id IS ? ORDER BY accepted_at DESC""", (service_id,),
            )
            assignments = []
            for row in assigned:
                devices = db.execute(
                    """SELECT session_id,created_at,expires_at,revoked_at FROM verifier_sessions
                       WHERE assignment_id=? ORDER BY created_at DESC""", (row["assignment_id"],),
                )
                assignments.append({**dict(row), "devices": [dict(device) for device in devices]})
            result = {
                "invitations": [self._invitation_metadata(row, now, pending_count.get(row["verifier_id"], 0)) for row in rows],
                "assignments": assignments, "server_time": now, "can_invite": service is None or service["state"] in ("prepared", "live"),
                "issuing_available": self.invitation_key_id in self.invitation_keys,
            }
            if service_id is None:
                result["verifiers"] = [self._roster_view(row) for row in db.execute(
                    "SELECT * FROM verifiers ORDER BY name COLLATE NOCASE, verifier_id",
                )]
                result["legacy_verifier_ids"] = [row[0] for row in db.execute(
                    f"""SELECT verifier_id FROM assignments WHERE service_id IS NOT NULL AND revoked_at IS NULL
                        UNION SELECT verifier_id FROM invitations WHERE service_id IS NOT NULL
                        AND {OPEN_INVITATION} AND expires_at>?""", (now,),
                )]
        # Polling will retire expired derivation metadata even on an idle desk.
        if any(row["nonce"] is not None and self._invitation_state(row, now) == "expired" for row in rows):
            with self.transaction() as db:
                self._expire_invitations(db, now)
        return result

    def reveal_invitation(self, service_id: str | None, invitation_id: str) -> Record:
        with self.transaction(write=False) as db:
            row = self._invitation_record(db, service_id, invitation_id)
            now = _now()
            if self._invitation_state(row, now) != "pending":
                raise DomainError(410, "This invitation is no longer pending.")
            self._verify_invitation_scope(db, row, self._invitation_service(db, service_id))
            return {
                **self._invitation_metadata(row, now, 1),
                "verification_code": self._redisplay_invitation(row),
            }

    def _invitation_change(
        self, db: sqlite3.Connection, service_id: str | None, row: sqlite3.Row, expected_version: int | None,
        all_pending: bool, now: float,
    ) -> list[sqlite3.Row]:
        if self._invitation_state(row, now) != "pending":
            raise DomainError(409, "The invitation is no longer pending. Refresh before trying again.")
        if expected_version is not None and row["version"] != expected_version:
            raise DomainError(409, "The invitation changed. Refresh before trying again.")
        pending = self._pending_invitations(db, service_id, row["verifier_id"], now)
        if len(pending) > 1 and not all_pending:
            raise DomainError(409, "There are multiple pending legacy invitations. Confirm the action for all of them.")
        return pending

    def replace_invitation(
        self, service_id: str | None, invitation_id: str, *, action_id: str, expected_version: int,
        all_pending: bool = False,
    ) -> Record:
        with self.transaction() as db:
            service = self._invitation_service(db, service_id)
            scope = f"{service_id}:verifier-invitations"
            payload = {"replace": invitation_id, "version": expected_version, "all_pending": all_pending}
            now = _now()
            self._expire_invitations(db, now)
            if (receipt := self._action(db, scope, "admin", action_id, payload)) is not None:
                return self._replay_invitation_action(db, service_id, receipt, now)
            row = self._invitation_record(db, service_id, invitation_id)
            pending = self._invitation_change(db, service_id, row, expected_version, all_pending, now)
            self._verify_invitation_scope(db, row, service)
            successor = str(uuid4())
            for item in pending:
                db.execute(
                    """UPDATE invitations SET withdrawn_at=?, replacement_id=?, nonce=NULL, version=version+1
                       WHERE invitation_id=?""", (now, successor, item["invitation_id"]),
                )
                self._audit_invitation(db, "replaced", item, now)
            invite = self._insert_invitation(
                db, service_id, row["verifier_id"], row["purpose"], row["assignment_id"], now,
                invitation_id=successor,
            )
            self._audit_invitation(db, "issued", invite, now)
            self._save_action(db, scope, "admin", action_id, payload, {"invitation_id": successor})
            return self._invitation_result(db, invite, now, created=True)

    def withdraw_invitation(
        self, service_id: str | None, invitation_id: str, *, expected_version: int | None = None,
        all_pending: bool = False,
    ) -> None:
        with self.transaction() as db:
            row = self._invitation_record(db, service_id, invitation_id)
            now = _now()
            if self._invitation_state(row, now) == "withdrawn":
                return
            self._expire_invitations(db, now)
            for item in self._invitation_change(db, service_id, row, expected_version, all_pending, now):
                db.execute(
                    """UPDATE invitations SET withdrawn_at=?, nonce=NULL, version=version+1 WHERE invitation_id=?""",
                    (now, item["invitation_id"]),
                )
                self._audit_invitation(db, "withdrawn", item, now)

    def revoke_assignment(self, service_id: str | None, assignment_id: str) -> None:
        with self.transaction() as db:
            assignment = _found(db.execute(
                "SELECT * FROM assignments WHERE assignment_id=? AND service_id IS ?", (assignment_id, service_id),
            ).fetchone())
            if assignment["revoked_at"] is not None:
                return
            now = _now()
            db.execute("UPDATE assignments SET revoked_at=? WHERE assignment_id=?", (now, assignment_id))
            db.execute("UPDATE verifier_sessions SET revoked_at=? WHERE assignment_id=? AND revoked_at IS NULL", (now, assignment_id))
            self._expire_invitations(db, now)
            db.execute(
                f"""UPDATE invitations SET closed_at=?, nonce=NULL, version=version+1
                    WHERE service_id IS ? AND verifier_id=? AND {OPEN_INVITATION}""",
                (now, service_id, assignment["verifier_id"]),
            )
            if self.journal is not None:
                self.journal.verifier_changed(db, service_id, revoked=True)

    def revoke_device(self, service_id: str | None, assignment_id: str, session_id: str) -> None:
        with self.transaction() as db:
            row = _found(db.execute(
                """SELECT vs.revoked_at FROM verifier_sessions vs JOIN assignments a USING(assignment_id)
                WHERE a.service_id IS ? AND a.assignment_id=? AND vs.session_id=?""",
                (service_id, assignment_id, session_id),
            ).fetchone(), "Sign-in unavailable.")
            if row["revoked_at"] is None:
                db.execute("UPDATE verifier_sessions SET revoked_at=? WHERE session_id=?", (_now(), session_id))
                if self.journal is not None:
                    self.journal.verifier_changed(db, service_id, revoked=True)

    def _verify_invitation_scope(
        self, db: sqlite3.Connection, row: sqlite3.Row, service: sqlite3.Row | None,
    ) -> sqlite3.Row | None:
        assignment = self._active_verifier_assignment(db, row["service_id"], row["verifier_id"])
        if row["purpose"] == "device_sign_in":
            if assignment is not None and assignment["assignment_id"] == row["assignment_id"]:
                return assignment
            raise DomainError(409, "The verifier's assignment has ended. Refresh before trying again.")
        if (row["purpose"] != "first_access" or (service is not None and service["state"] not in ("prepared", "live"))
                or assignment is not None):
            raise DomainError(409, "This service no longer accepts the invitation. Refresh before trying again.")
        return None

    def _invitation(
        self, db: sqlite3.Connection, code: str, now: float,
    ) -> tuple[sqlite3.Row, sqlite3.Row | None, sqlite3.Row | None]:
        row = db.execute(
            f"""SELECT i.*,v.name FROM invitations i JOIN verifiers v USING(verifier_id)
                WHERE digest=? AND expires_at>? AND {OPEN_INVITATION} AND v.archived_at IS NULL""",
            (_encode_invite(code), now),
        ).fetchone()
        invitation = _found(row, INVALID_INVITATION)
        try:
            service = self._invitation_service(db, invitation["service_id"])
            assignment = self._verify_invitation_scope(db, invitation, service)
        except DomainError:
            raise DomainError(404, INVALID_INVITATION) from None
        return invitation, service, assignment

    def preview_invitation(self, code: str) -> Record:
        with self.transaction(write=False) as db:
            now = _now()
            row, service, _ = self._invitation(db, code, now)
            return {
                "name": row["name"], "verifier_id": row["verifier_id"],
                "service": dict(service) if service is not None else None, "all_services": service is None,
                "expires_at": row["expires_at"], "server_time": now,
            }

    def accept_invitation(self, code: str) -> tuple[str, Record]:
        with self.transaction() as db:
            now = _now()
            row, _, assignment = self._invitation(db, code, now)
            self._expire_invitations(db, now)
            assignment_id = assignment["assignment_id"] if assignment else str(uuid4())
            if assignment is None:
                db.execute(
                    "INSERT INTO assignments VALUES (?,?,?,?,NULL)",
                    (assignment_id, row["service_id"], row["verifier_id"], now),
                )
                if self.journal is not None:
                    self.journal.verifier_changed(db, row["service_id"], revoked=False)
            db.execute(
                """UPDATE invitations SET accepted_at=?, assignment_id=?, nonce=NULL, version=version+1
                   WHERE invitation_id=?""", (now, assignment_id, row["invitation_id"]),
            )
            self._audit_invitation(db, "accepted", row, now, actor="verifier")
            # Older databases can have siblings. Spending the first linked invitation ends the group.
            db.execute(
                f"""UPDATE invitations SET closed_at=?, nonce=NULL, version=version+1
                    WHERE service_id IS ? AND verifier_id=? AND {OPEN_INVITATION}""",
                (now, row["service_id"], row["verifier_id"]),
            )
            token = secrets.token_urlsafe(32)
            session_key = _digest(token)
            db.execute(
                "INSERT INTO verifier_sessions (digest,assignment_id,session_id,created_at) VALUES (?,?,?,?)",
                (session_key, assignment_id, str(uuid4()), now),
            )
            return token, self.verifier_assignment(token, row["service_id"], db)

    def _verifier_services(self, db: sqlite3.Connection) -> list[Record]:
        return [dict(row) for row in db.execute(
            """SELECT service_id,day,name,state FROM services
               ORDER BY state IN ('live','ending') DESC, day DESC, created_at DESC"""
        )]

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
            WHERE vs.digest=? AND (vs.expires_at IS NULL OR vs.expires_at>?)
                  AND vs.revoked_at IS NULL AND a.revoked_at IS NULL AND v.archived_at IS NULL""",
            (_digest(token), _now()),
        ).fetchone()
        if row is None or (service_id is not None and row["service_id"] not in (None, service_id)):
            raise DomainError(401, "Verifier access expired or was revoked.")
        if row["service_id"] is None:
            if service_id is not None:
                return {**dict(row), "all_services": True, "service_id": service_id,
                        "service": dict(self._service(connection, service_id))}
            available = self._verifier_services(connection)
            selected = available[0] if available else None
            return {**dict(row), "all_services": True, "services": available, "service": selected,
                    "service_id": selected["service_id"] if selected else None}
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
                if self.journal is not None:
                    self.journal.verifier_changed(db, row["service_id"], revoked=True)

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

    def producer_passages(self, service_id: str, after: int) -> Record:
        """Expose only text and adjacent context from the assigned live service."""
        def public(row: Record) -> Record:
            return {field: row[field] for field in ("passage_id", "order", "revision", "id", "en")}

        with self.transaction(write=False) as db:
            service = self._service(db, service_id)
            if service["state"] != "live":
                raise DomainError(409, "The service is not live.")
            events = self.events(service_id, after, db)[:25]
            changes = []
            for event in events:
                if "passage" not in event:
                    continue
                passage = event["passage"]
                neighbors = db.execute(
                    """SELECT passage_id,position AS "order",revision,id_text AS id,en_text AS en
                       FROM passages WHERE service_id=? AND position IN (?,?) ORDER BY position""",
                    (service_id, passage["order"] - 1, passage["order"] + 1),
                )
                changes.append({**public(passage), "cursor": event["cursor"],
                                "neighbors": [dict(row) for row in neighbors]})
            return {"service_id": service_id, "edition_id": service["edition_id"],
                    "next": events[-1]["cursor"] if events else after, "passages": changes}

    def submit_suggestion(
        self, service_id: str, producer_id: str, external_id: str, passage_id: str, base_revision: int,
        changes: dict[str, str], rationale: str | None,
    ) -> Record:
        with self.transaction() as db:
            prior = db.execute(
                "SELECT * FROM live_suggestions WHERE producer_id=? AND external_id=?", (producer_id, external_id),
            ).fetchone()
            if prior:
                if (prior["service_id"], prior["passage_id"], prior["base_revision"], prior["changes"],
                        prior["rationale"]) != (service_id, passage_id, base_revision, _json(changes), rationale):
                    raise DomainError(409, "This suggestion identifier has already been used.")
                return {"suggestion_id": prior["suggestion_id"], "state": prior["state"]}
            if self._service(db, service_id)["state"] != "live":
                raise DomainError(409, "The service is not live.")
            if not 1 <= base_revision <= self._passage(db, service_id, passage_id)["revision"]:
                raise DomainError(422, "Unknown base revision.")
            suggestion_id = uuid4().hex
            db.execute(
                """INSERT INTO live_suggestions(suggestion_id,service_id,passage_id,base_revision,
                   producer_id,external_id,changes,rationale,created_at) VALUES (?,?,?,?,?,?,?,?,?)""",
                (suggestion_id, service_id, passage_id, base_revision, producer_id, external_id,
                 _json(changes), rationale, _now()),
            )
            return {"suggestion_id": suggestion_id, "state": "open"}

    def suggestions(self, token: str | None, service_id: str) -> list[Record]:
        with self.transaction(write=False) as db:
            self.verifier_assignment(token, service_id, db)
            rows = db.execute(
                """SELECT suggestion_id,passage_id,base_revision,changes,rationale,state,created_at
                   FROM live_suggestions WHERE service_id=? AND state='open' ORDER BY created_at""",
                (service_id,),
            )
            return [{**dict(row), "changes": json.loads(row["changes"])} for row in rows]

    @staticmethod
    def _finish_suggestion(
        db: sqlite3.Connection, service_id: str, passage_id: str, suggestion_id: str,
        actor: str, revision: int | None,
    ) -> str:
        state = "accepted" if revision is not None else "dismissed"
        updated = db.execute(
            """UPDATE live_suggestions SET state=?,decided_by=?,decided_at=?,decision_revision=?
               WHERE service_id=? AND passage_id=? AND suggestion_id=? AND state='open'""",
            (state, actor, _now(), revision, service_id, passage_id, suggestion_id),
        )
        if not updated.rowcount:
            raise DomainError(409, "This suggestion is no longer available for this passage.")
        return state

    def decide_suggestion(
        self, token: str | None, service_id: str, suggestion_id: str, action_id: str,
        decision: Literal["accept", "dismiss"],
    ) -> Record:
        scope = f"{service_id}:suggestion"
        payload = {"suggestion_id": suggestion_id, "decision": decision}
        with self.transaction() as db:
            actor = self.verifier_assignment(token, service_id, db)["verifier_id"]
            prior = self._action(db, scope, actor, action_id, payload)
            if prior is not None:
                return prior
            if self._service(db, service_id)["state"] != "live":
                raise DomainError(409, "Live review has ended.")
            suggestion = _found(db.execute(
                "SELECT * FROM live_suggestions WHERE service_id=? AND suggestion_id=?", (service_id, suggestion_id),
            ).fetchone(), "Suggestion unavailable.")
            passage_id = suggestion["passage_id"]
            result: Record = {"suggestion_id": suggestion_id}
            revision = None
            if decision == "accept":
                result.update(self._apply_correction(
                    db, service_id, passage_id, actor, suggestion["base_revision"], json.loads(suggestion["changes"]),
                ))
                revision = result["passage"]["revision"]
            result["state"] = self._finish_suggestion(db, service_id, passage_id, suggestion_id, actor, revision)
            return self._save_action(db, scope, actor, action_id, payload, result)

    def correct(
        self, token: str | None, service_id: str, passage_id: str, base_revision: int,
        changes: dict[str, str], action_id: str, *, case_id: str | None = None, case_version: int | None = None,
        suggestion_id: str | None = None,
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
                self._finish_suggestion(db, service_id, passage_id, suggestion_id, actor, receipt["passage"]["revision"])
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
        edition_id: str | None = None,
    ) -> Record:
        with self.transaction() as db:
            if source == "audience":
                actor = self.authorize_reader(identity, service_id, db)
            else:
                actor = self.verifier_assignment(identity, service_id, db)["verifier_id"]
            key = hmac.new(actor.encode(), service_id.encode(), sha256).hexdigest()
            service = self._service(db, service_id)
            passage = self._passage(db, service_id, passage_id)
            if edition_id is not None and edition_id != service["edition_id"]:
                raise DomainError(404, "Passage unavailable.")
            edition_id = service["edition_id"]
            revision = _found(db.execute(
                "SELECT id_text,en_text FROM revisions WHERE passage_id=? AND revision=?",
                (passage["passage_id"], observed_revision),
            ).fetchone(), "Passage unavailable.")
            scope = f"{service_id}:flag"
            payload = {"passage_id": passage_id, "observed_revision": observed_revision,
                       "edition_id": edition_id, "language": language, "source": source}
            previous = self._action(db, scope, key, action_id, payload)
            if previous is not None:
                return previous
            if source == "verifier" and service["state"] != "live":
                raise DomainError(409, "Live review has ended.")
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
                    (case_id, service_id, edition_id, passage_id, observed_revision, source, now, *revision),
                )
            receipt_id = str(uuid4())
            db.execute("INSERT INTO flag_reports VALUES (?,?,?,?,?)", (case_id, key, receipt_id, language, now))
            if self.journal is not None:
                self.journal.flag_changed(db, service_id, case_id)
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
        resulting_revision: int | None = None,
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
            """UPDATE flag_cases SET state=?,version=?,decided_at=?,reviewer_id=?,resulting_revision=?
               WHERE case_id=?""", (state, revision, now, actor, resulting_revision, case_id),
        )
        db.execute(
            """INSERT INTO flag_decisions(case_id,version,state,reviewer_id,decided_at,resulting_revision)
               VALUES (?,?,?,?,?,?)""", (case_id, revision, state, actor, now, resulting_revision),
        )
        if self.journal is not None:
            self.journal.flag_changed(db, service_id, case_id)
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
            if self._service(db, service_id)["state"] != "live":
                raise DomainError(409, "Live review has ended.")
            receipt = self._dispose_flag(db, service_id, actor, case_id, version, state)
            return self._save_action(db, scope, actor, action_id, payload, receipt)
