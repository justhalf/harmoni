"""Booth-side D1 journal. No network or controller lifecycle dependencies.

Callers pass the ServiceStore connection to journal mutations in the same
transaction as the live change. Only the transfer process assembles a target.
Once issued, its bytes remain pinned until the exact receipt is confirmed.
"""

from collections.abc import Iterator
from contextlib import contextmanager
from datetime import datetime, timedelta, timezone
from hashlib import sha256
import hmac
import json
from pathlib import Path
import secrets
import sqlite3
import time
from typing import Any
from uuid import uuid4

from audience_access import AudiencePassphraseUnreadable, read_passphrase


Record = dict[str, Any]
SGT = timezone(timedelta(hours=8))

# Empty sid identifies the day handoff, never an audience service.
_SCHEMA = """
CREATE TABLE IF NOT EXISTS d1_heads (
    site TEXT NOT NULL, day TEXT NOT NULL, sid TEXT NOT NULL, name TEXT NOT NULL,
    seq INTEGER NOT NULL DEFAULT 0, urgent INTEGER NOT NULL DEFAULT 0,
    confirmed INTEGER NOT NULL DEFAULT 0, parent TEXT NOT NULL DEFAULT '',
    synced INTEGER, issue TEXT NOT NULL DEFAULT '', message TEXT NOT NULL DEFAULT '',
    checked_at TEXT NOT NULL DEFAULT '', retry_at INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY(site,day,sid)
);
CREATE UNIQUE INDEX IF NOT EXISTS d1_enrolment ON d1_heads(sid) WHERE sid<>'';
CREATE TABLE IF NOT EXISTS d1_changes (
    seq INTEGER PRIMARY KEY, operation_id TEXT NOT NULL UNIQUE,
    site TEXT NOT NULL, day TEXT NOT NULL, sid TEXT NOT NULL,
    kind TEXT NOT NULL, item TEXT NOT NULL, body TEXT NOT NULL, digest TEXT NOT NULL,
    FOREIGN KEY(site,day,sid) REFERENCES d1_heads
);
CREATE INDEX IF NOT EXISTS d1_changes_by_item ON d1_changes(site,day,sid,kind,item,seq);
CREATE TABLE IF NOT EXISTS d1_targets (
    site TEXT NOT NULL, day TEXT NOT NULL, sid TEXT NOT NULL, seq INTEGER NOT NULL,
    operation_id TEXT NOT NULL UNIQUE, parent TEXT NOT NULL, digest TEXT NOT NULL, payload TEXT NOT NULL,
    PRIMARY KEY(site,day,sid), FOREIGN KEY(site,day,sid) REFERENCES d1_heads
);
CREATE TABLE IF NOT EXISTS d1_receipts (
    operation_id TEXT PRIMARY KEY, site TEXT NOT NULL, day TEXT NOT NULL, sid TEXT NOT NULL,
    seq INTEGER NOT NULL, digest TEXT NOT NULL, confirmed_at INTEGER NOT NULL,
    UNIQUE(site,day,sid,seq)
);
"""


def _json(value: Any) -> str:
    return json.dumps(value, sort_keys=True, ensure_ascii=False, separators=(",", ":"), allow_nan=False)


def _digest(payload: str) -> str:
    return sha256(payload.encode()).hexdigest()


class ArchiveJournal:
    def __init__(self, path: Path | str, site: str, phrase_key: bytes) -> None:
        if not site or not isinstance(phrase_key, bytes) or len(phrase_key) != 32:
            raise ValueError("Check the archive database and phrase key.")
        self.path = Path(path).resolve()
        self.site = site.lower()
        self.checked_at = ""
        self._phrase_key = phrase_key
        with self._db() as db:
            db.executescript(_SCHEMA)

    @contextmanager
    def _db(self, *, write: bool = False) -> Iterator[sqlite3.Connection]:
        db = sqlite3.connect(self.path, isolation_level=None, timeout=2)
        try:
            db.row_factory = sqlite3.Row
            db.execute("PRAGMA foreign_keys=ON")
            with db:
                db.execute("BEGIN IMMEDIATE" if write else "BEGIN")
                yield db
        finally:
            db.close()

    def _record(
        self, db: sqlite3.Connection, day: str, sid: str, kind: str, value: Any,
        *, item: str = "", urgent: bool = True,
    ) -> None:
        body = _json(value)
        seq = db.execute(
            """INSERT INTO d1_changes(operation_id,site,day,sid,kind,item,body,digest)
               VALUES (?,?,?,?,?,?,?,?) RETURNING seq""",
            (str(uuid4()), self.site, day, sid, kind, item, body, _digest(body)),
        ).fetchone()[0]
        # A later edit changes the day manifest too, even if the day is already closed.
        db.execute(
            """UPDATE d1_heads SET seq=?, urgent=CASE WHEN ? THEN ? ELSE urgent END
               WHERE site=? AND day=? AND sid IN (?, '')""",
            (seq, urgent, seq, self.site, day, sid),
        )

    def _day(self, db: sqlite3.Connection, sid: str) -> str | None:
        row = db.execute("SELECT day FROM d1_heads WHERE site=? AND sid=?", (self.site, sid)).fetchone()
        return row[0] if row else None

    def enrol(self, db: sqlite3.Connection, service: sqlite3.Row) -> None:
        """Only called for a newly started real service, never at preparation or replay."""
        sid, day = service["service_id"], service["day"]
        db.execute("INSERT INTO d1_heads(site,day,sid,name) VALUES (?,?,?,?)", (self.site, day, sid, service["name"]))
        row = db.execute("SELECT passphrase FROM booth_audience_access WHERE singleton=1").fetchone()
        try:
            phrase = read_passphrase(row[0]) if row else ""
        except AudiencePassphraseUnreadable:
            phrase = ""
        self._access(db, day, sid, phrase)
        self._assignments(db, day, sid)

    def _access(self, db: sqlite3.Connection, day: str, sid: str, phrase: str) -> None:
        # Preserve live compatibility with older booth phrases. A missing or short
        # phrase must never provide usable archive access, or block other services.
        valid = 8 <= len(phrase) <= 128
        salt = tag = ""
        if valid:
            salt = secrets.token_hex(16)
            tag = hmac.new(self._phrase_key, _json(["viewer1", sid, salt, phrase]).encode(), sha256).hexdigest()
        self._record(db, day, sid, "access", {"salt": salt, "phrase_hash": tag, "valid": valid})

    def rotate(self, db: sqlite3.Connection, phrase: str) -> None:
        for row in db.execute(
            """SELECT h.day,h.sid FROM d1_heads h JOIN services s ON s.service_id=h.sid
               WHERE h.site=? AND s.state IN ('live','ending')""", (self.site,),
        ):
            self._access(db, row["day"], row["sid"], phrase)

    def event(self, db: sqlite3.Connection, event: Record) -> None:
        sid = event["service_id"]
        day = self._day(db, sid)
        if day is None:
            return
        if "service" in event:
            s = event["service"]
            self._record(db, day, sid, "service", {
                "sid": sid, "day": day, "name": s["name"], "state": s["state"],
                "ku": {"ku1": 1, "ku2": 2}.get(s["name"].casefold()),
                "interrupted": s["state"] == "interrupted", "held": s["state"] != "ended",
                "started_at": int(s["started_at"]), "ended_at": int(s["ended_at"]) if s["ended_at"] else None,
            })
        elif "passage" in event:
            p = event["passage"]
            self._record(db, day, sid, "passages", {
                "passage_id": p["passage_id"], "position": p["order"], "revision": p["revision"],
                "original": p["id"], "translation": p["en"], "deleted": 0,
            }, item=p["passage_id"], urgent=p["order"] == 1 or p["origin"] != "machine")

    def close_day(self, db: sqlite3.Connection, sid: str, skip: bool) -> None:
        day = self._day(db, sid)
        if day is None:
            return
        closed = db.execute("SELECT closed_at FROM service_days WHERE day=?", (day,)).fetchone()[0]
        db.execute("INSERT OR IGNORE INTO d1_heads(site,day,sid,name) VALUES (?,?,'','')", (self.site, day))
        self._record(db, day, "", "closure", {
            "day": day, "closed_at": int(closed), "final_service_id": sid, "skipped_ku2": skip,
        })

    def _assignments(self, db: sqlite3.Connection, day: str, sid: str) -> None:
        # Assignment IDs are eligibility metadata. Do not replicate bearer tokens or login digests.
        rows = db.execute(
            """SELECT assignment_id,verifier_id,revoked_at FROM assignments
               WHERE service_id=? OR (service_id IS NULL AND accepted_at<=COALESCE(
                    (SELECT ended_at FROM services WHERE service_id=?),accepted_at))
               ORDER BY assignment_id""", (sid, sid),
        )
        assignments = []
        for row in rows:
            revoked = db.execute(
                """SELECT session_id FROM verifier_sessions WHERE assignment_id=?
                   AND revoked_at IS NOT NULL ORDER BY session_id""", (row["assignment_id"],),
            )
            assignments.append({"assignment_id": row["assignment_id"], "verifier_id": row["verifier_id"],
                                "revoked": row["revoked_at"] is not None, "revoked_devices": [r[0] for r in revoked]})
        previous = db.execute(
            """SELECT body FROM d1_changes WHERE site=? AND day=? AND sid=? AND kind='assignments'
               ORDER BY seq DESC LIMIT 1""", (self.site, day, sid),
        ).fetchone()
        if not previous or previous["body"] != _json(assignments):
            self._record(db, day, sid, "assignments", assignments)

    def verifier_changed(self, db: sqlite3.Connection, sid: str | None, kind: str, version: int) -> None:
        if kind == "verifier_session" and version == 1:
            return  # Login credentials stay local. Only device revocations are exported.
        if sid is not None:
            day = self._day(db, sid)
            if day:
                self._assignments(db, day, sid)
            return
        # A general roster grant cannot enrol someone retroactively after End.
        revocation = "revok" in kind or "revocation" in kind or "session" in kind
        for head in db.execute(
            """SELECT h.day,h.sid FROM d1_heads h JOIN services s ON s.service_id=h.sid
               WHERE h.site=? AND (? OR s.state IN ('live','ending'))""", (self.site, revocation),
        ):
            self._assignments(db, head["day"], head["sid"])

    def review_changed(self, db: sqlite3.Connection, sid: str, kind: str, entity: str) -> None:
        day = self._day(db, sid)
        if day is None:
            return
        if kind in {"flag_report", "flag_disposition"}:
            case_id = entity
            if kind == "flag_report":
                case_id = db.execute("SELECT case_id FROM flag_reports WHERE receipt_id=?", (entity,)).fetchone()[0]
            case = dict(db.execute(
                """SELECT case_id,passage_id,observed_revision,source,state,version,resulting_revision
                   FROM flag_cases WHERE service_id=? AND case_id=?""", (sid, case_id),
            ).fetchone())
            case["reports"] = [dict(r) for r in db.execute(
                "SELECT receipt_id,language FROM flag_reports WHERE case_id=? ORDER BY receipt_id", (case_id,),
            )]
            self._record(db, day, sid, "flags", case, item=case_id)
        elif kind in {"subscription", "subscription_canceled"}:
            rows = db.execute(
                """SELECT subscription_id,consent_version,created_at,canceled_at,version
                   FROM hosted_subscriptions WHERE service_id=? ORDER BY subscription_id""", (sid,),
            )
            self._record(db, day, sid, "consents", [dict(r) for r in rows])

    def change_hint(self) -> str:
        with self._db() as db:
            row = db.execute(
                """SELECT max(urgent>confirmed) FROM d1_heads h WHERE site=? AND sid<>'' AND seq>confirmed
                   AND NOT EXISTS(SELECT 1 FROM d1_targets t WHERE t.site=h.site AND t.day=h.day AND t.sid='')""",
                (self.site,),
            ).fetchone()
        return "" if row[0] is None else "urgent" if row[0] else "normal"

    def _snapshot(self, db: sqlite3.Connection, row: sqlite3.Row) -> str:
        values: Record = {"flags": [], "passages": [], "consents": []}
        changes = db.execute(
            """SELECT kind,body,digest FROM d1_changes WHERE seq IN (
                 SELECT max(seq) FROM d1_changes WHERE site=? AND day=? AND sid=? AND seq<=?
                 GROUP BY kind,item) ORDER BY seq""", (self.site, row["day"], row["sid"], row["seq"]),
        )
        for change in changes:
            if _digest(change["body"]) != change["digest"]:
                raise ValueError("Check the local archive journal.")
            kind = change["kind"]
            value = json.loads(change["body"])
            if kind in {"flags", "passages"}:
                values[kind].append(value)
            else:
                values[kind] = value
        if not row["sid"]:
            payload = values["closure"]
            payload["services"] = [dict(r) for r in db.execute(
                """SELECT sid,parent AS digest FROM d1_heads WHERE site=? AND day=? AND sid<>''
                   ORDER BY rowid""", (self.site, row["day"]),
            )]
        else:
            payload = values
            access = payload.pop("access")
            if not access["valid"]:
                payload["service"]["held"] = True
            payload["service"].update(access)
            payload["passages"].sort(key=lambda p: (p["position"], p["passage_id"]))
        return _json(payload)

    def _damaged_receipt(self, db: sqlite3.Connection) -> bool:
        # A cached head alone can neither prove success nor supply a safe parent.
        return db.execute(
            """SELECT 1 FROM d1_heads h LEFT JOIN d1_receipts r
               ON r.site=h.site AND r.day=h.day AND r.sid=h.sid AND r.seq=h.confirmed
               WHERE h.site=? AND (h.confirmed>h.seq OR NOT EXISTS(SELECT 1 FROM d1_changes c
                    WHERE c.seq=h.seq AND c.site=h.site AND c.day=h.day AND (h.sid='' OR c.sid=h.sid))
                 OR (h.confirmed=0 AND (h.parent<>'' OR h.synced IS NOT NULL))
                 OR (h.confirmed>0 AND (r.digest IS NOT h.parent OR r.confirmed_at IS NOT h.synced)))
               LIMIT 1""", (self.site,),
        ).fetchone() is not None

    def pending(self, *, include_days: bool = True) -> list[Record]:
        """Pin bytes before I/O. Build projections under a read transaction, outside the writer lock."""
        ready: list[Record] = []
        with self._db() as db:
            if self._damaged_receipt(db):
                raise ValueError("Check the local archive receipts.")
            # An issued handoff signs the existing service digests. Resolve it
            # before superseding those digests, even after a lost response.
            rows = db.execute(
                """SELECT h.*,t.payload,t.digest,t.operation_id,t.seq AS issued,t.parent AS issued_parent,
                       CASE WHEN h.sid='' THEN 'day-' ELSE '' END || c.operation_id AS next_operation
                   FROM d1_heads h LEFT JOIN d1_targets t USING(site,day,sid)
                   JOIN d1_changes c ON c.seq=h.seq
                   WHERE h.site=? AND h.seq>h.confirmed AND (
                       (h.sid<>'' AND NOT EXISTS(SELECT 1 FROM d1_targets d
                           WHERE d.site=h.site AND d.day=h.day AND d.sid=''))
                       OR (h.sid='' AND ? AND (t.operation_id IS NOT NULL OR (
                           EXISTS(SELECT 1 FROM service_days WHERE day=h.day AND closed_at IS NOT NULL)
                           AND NOT EXISTS(SELECT 1 FROM d1_heads s WHERE s.site=h.site
                               AND s.day=h.day AND s.sid<>'' AND s.seq>s.confirmed)))))
                   ORDER BY h.day,h.rowid""", (self.site, include_days),
            )
            for row in rows:
                payload = row["payload"] if row["payload"] is not None else self._snapshot(db, row)
                digest = _digest(payload)
                if row["operation_id"] and (digest != row["digest"] or row["issued_parent"] != row["parent"]):
                    raise ValueError("Check the pending archive digest.")
                ready.append({
                    "site_id": self.site, "day": row["day"], "sid": row["sid"], "name": row["name"],
                    "sequence": row["issued"] or row["seq"], "parent": row["parent"],
                    "operation_id": row["operation_id"] or row["next_operation"], "payload": payload, "digest": digest,
                })
        if not ready:
            return []
        result = []
        with self._db(write=True) as db:
            for target in ready:
                db.execute(
                    """INSERT OR IGNORE INTO d1_targets(site,day,sid,seq,operation_id,parent,digest,payload)
                       SELECT site,day,sid,:sequence,:operation_id,parent,:digest,:payload FROM d1_heads
                       WHERE site=:site_id AND day=:day AND sid=:sid AND confirmed<:sequence AND parent=:parent
                       AND (:sid<>'' OR seq=:sequence)""",
                    target,
                )
                if db.execute(
                    "SELECT 1 FROM d1_targets WHERE operation_id=:operation_id AND digest=:digest", target,
                ).fetchone():
                    result.append(target)
        return result

    def _result(
        self, target: Record, *, issue: str = "", message: str = "", confirmed_at: int = 0, retry_at: int = 0,
    ) -> None:
        if target["site_id"] != self.site or _digest(target["payload"]) != target["digest"]:
            raise ValueError("Check the archive target.")
        params = {**target, "issue": issue, "message": message, "confirmed_at": confirmed_at,
                  "checked_at": str(self.checked_at), "retry_at": retry_at}
        with self._db(write=True) as db:
            pinned = db.execute(
                """SELECT 1 FROM d1_targets WHERE operation_id=:operation_id AND site=:site_id AND day=:day
                   AND sid=:sid AND digest=:digest AND seq=:sequence AND parent=:parent""", params,
            ).fetchone()
            if not pinned:
                return  # Already settled or stale command. Never acknowledge a different target.
            if confirmed_at:
                db.execute(
                    """INSERT INTO d1_receipts VALUES
                       (:operation_id,:site_id,:day,:sid,:sequence,:digest,:confirmed_at)""", params,
                )
                db.execute("DELETE FROM d1_targets WHERE operation_id=:operation_id", params)
                db.execute(
                    """UPDATE d1_heads SET confirmed=:sequence,parent=:digest,synced=:confirmed_at,
                       issue='',message='',checked_at='',retry_at=0 WHERE site=:site_id AND day=:day AND sid=:sid""", params,
                )
            else:
                db.execute(
                    """UPDATE d1_heads SET issue=CASE WHEN issue='unconfirmed' AND :issue='pending'
                           THEN issue ELSE :issue END,message=:message,checked_at=:checked_at,retry_at=:retry_at
                       WHERE site=:site_id AND day=:day AND sid=:sid""", params,
                )

    def confirm(self, target: Record, confirmed_at: int) -> None:
        if not isinstance(confirmed_at, int) or confirmed_at <= 0:
            raise ValueError("Check the archive confirmation time.")
        self._result(target, confirmed_at=confirmed_at)

    def mark_uncertain(self, target: Record) -> None:
        self._result(target, issue="unconfirmed")

    def fail(self, target: Record, reason: str, blocked: bool = False, retry_after: int = 0) -> None:
        retry_at = int(time.time()) + retry_after if retry_after > 0 else 0
        self._result(target, issue="attention" if blocked else "pending", message=reason, retry_at=retry_at)

    def status(self) -> Record:
        """Read local receipts only. Never count the handoff as an extra service."""
        with self._db() as db:
            damaged = self._damaged_receipt(db)
            rows = [dict(r) for r in db.execute(
                """SELECT h.*,c.operation_id FROM d1_heads h LEFT JOIN d1_changes c ON c.seq=h.seq
                   WHERE h.site=? ORDER BY h.day,h.rowid""", (self.site,),
            )]
        # Keep the issued target intact. A new successful settings check allows
        # another attempt without a destructive reset or a network-dependent read.
        for row in rows:
            if row["issue"] == "attention" and self.checked_at and row["checked_at"] != str(self.checked_at):
                row.update(issue="pending", message="")
        gaps = [r for r in rows if r["seq"] > r["confirmed"]]
        days = {r["day"] for r in gaps} or ({rows[-1]["day"]} if rows else set())
        visible = [r for r in rows if r["day"] in days]
        services = [r for r in visible if r["sid"]]
        done = sum(r["seq"] == r["confirmed"] for r in services)
        issues = {r["issue"] for r in gaps}
        if not rows:
            state = "empty"
        elif damaged or "attention" in issues:
            state = "attention"
        elif not gaps:
            state = "synced"
        elif "unconfirmed" in issues or done == len(services):
            state = "unconfirmed"
        else:
            state = "partial" if done else "pending"
        when = max((r["synced"] or 0 for r in rows), default=0)
        return {
            "site": self.site, "state": state, "total": len(services), "confirmed": done,
            "service_date": visible[0]["day"] if visible else "",
            "scope": " and ".join(r["name"] for r in services) if len(days) <= 1 else f"{len(days)} days",
            "last_synced": datetime.fromtimestamp(when, SGT).isoformat() if when else None,
            "message": "Check the local archive receipts." if damaged else next(
                (r["message"] for r in gaps if r["message"] and (state != "attention" or r["issue"] == state)), ""),
            "can_sync": bool(gaps) and state != "attention",
            "retry_at": max((r["retry_at"] for r in gaps), default=0),
            "details": [{"name": f"{r['day']} {r['name'] or 'Handoff'}",
                         "result": "Needs attention" if damaged else "Synced" if r["seq"] == r["confirmed"] else
                         {"unconfirmed": "Confirmation pending", "attention": "Needs attention"}.get(
                             r["issue"], "Pending" if r["sid"] else "Confirmation pending")}
                        for r in visible],
            "target": _digest(_json([self.site, [[r["day"], r["sid"], r["seq"], r["operation_id"]] for r in gaps]])),
        }
