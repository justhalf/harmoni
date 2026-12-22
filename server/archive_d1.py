"""Direct, opt-in D1 transport for the booth. No public hosting or publication.

Only explicit check, lease and sync operations use the network. A receipt covers
one immutable target. A day also needs an atomic handoff before acknowledgement.
"""

import hashlib
import hmac
import json
import re
import time
import uuid
from collections.abc import Callable, Mapping
from datetime import date
from email.utils import parsedate_to_datetime
from typing import Any

import httpx

PROTOCOL = "harmoni-booth-1"
KEYS = ("PHRASE_KEY", "SNAPSHOT_KEY", "RECEIPT_KEY")
Record = Mapping[str, Any]
_HASH = re.compile("[a-f0-9]{64}")
_ID = re.compile("[A-Za-z0-9_-]{1,96}")
_DATABASE = re.compile("[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}")
_CHANGED = "Archive ownership changed. Check the current host before syncing."
_INTEGRITY = "The saved archive data could not be verified. Keep the original booth files."
_CONFIGURATION = "Check the archive account, database, token and key file."


class D1Error(Exception):
    """Only safe, operator-facing messages cross the controller boundary."""

    def __init__(self, message: str, code: str = "attention", retry_after: int = 0) -> None:
        super().__init__(message)
        self.code = code
        self.retry_after = retry_after


def _json(value: Any) -> str:
    return json.dumps(value, ensure_ascii=False, allow_nan=False, sort_keys=True, separators=(",", ":"))


def _hash(text: str) -> str:
    return hashlib.sha256(text.encode()).hexdigest()


def _mac(key: str, fields: list[Any]) -> str:
    return hmac.digest(bytes.fromhex(key), _json(fields).encode(), "sha256").hex()


def site_verifier(account: str, site: str, keys: Record) -> str:
    """Non-secret D1 setup challenge, bound to this exact site and key set."""
    if not re.fullmatch("[a-f0-9]{32}", account) or not _DATABASE.fullmatch(site):
        raise D1Error(_CONFIGURATION)
    tags = []
    for name in KEYS:
        key = keys.get(name)
        if not isinstance(key, str) or not _HASH.fullmatch(key.lower()):
            raise D1Error(_CONFIGURATION)
        tags.append(_mac(key, [PROTOCOL, account, site, name]))
    return _hash(_json(tags))


def _retry_delay(value: str) -> int:
    if re.fullmatch("[0-9]{1,9}", value):
        return max(1, int(value))
    try:
        return max(1, int(parsedate_to_datetime(value).timestamp() - time.time()) + 1)
    except (ValueError, TypeError, OverflowError):
        return 30


def _target(target: Record, site: str) -> tuple[dict[str, str], str]:
    """Validate before any write. Ordered references reuse unchanged passage bytes."""
    try:
        raw = target["payload"]
        sid, day = target["sid"], target["day"]
        if not (target["site_id"] == site and date.fromisoformat(day).isoformat() == day
                and (sid == "" or _ID.fullmatch(sid))
                and _ID.fullmatch(target["operation_id"])
                and type(target["sequence"]) is int and 0 < target["sequence"] < 2**53
                and (target["parent"] == "" or _HASH.fullmatch(target["parent"]))
                and _hash(raw) == target["digest"]):
            raise D1Error(_INTEGRITY)
        document = json.loads(raw)
        if not isinstance(document, dict) or _json(document) != raw:
            raise D1Error(_INTEGRITY)
        members: list[dict[str, str]] = []
        rows = {}
        if sid:
            service = document["service"]
            if service["sid"] != sid or service["day"] != day:
                raise D1Error(_INTEGRITY)
            passages = document.pop("passages")
            if not isinstance(passages, list) or len(passages) > 6000:
                raise D1Error(_INTEGRITY)
            seen: set[str] = set()
            previous = (-1, "")
            size = 2
            for passage in passages:
                pid = passage["passage_id"]
                if (not _ID.fullmatch(pid) or pid in seen
                        or any(type(passage[key]) is not int or not 0 <= passage[key] < 2**53
                               for key in ("position", "revision"))
                        or any(not isinstance(passage[key], str)
                               or len(passage[key].encode("utf-16-le")) > 16000
                               for key in ("original", "translation"))):
                    raise D1Error(_INTEGRITY)
                key = (passage["position"], pid)
                if key <= previous:
                    raise D1Error(_INTEGRITY)
                previous = key
                seen.add(pid)
                size += len(_json({key: passage[key] for key in
                                  ("passage_id", "revision", "original", "translation")}).encode()) + 1
                body = _json(passage)
                rows[_hash(body)] = body
            if size - 1 > 800000:
                raise D1Error("The transcript exceeds the archive size limit. Keep the booth copy.")
        else:
            members = document["services"]
            if not (document["day"] == day and isinstance(members, list) and members
                    and all(_ID.fullmatch(m["sid"]) and _HASH.fullmatch(m["digest"]) for m in members)
                    and len({m["sid"] for m in members}) == len(members)):
                raise D1Error(_INTEGRITY)
        metadata = _json(document)
        parts = {_hash(metadata): metadata, **rows}
        if any(len(body.encode()) > 256000 for body in parts.values()):
            raise D1Error("An archive record is too large. Keep the booth copy.")
        return parts, _json(members)
    except (KeyError, AttributeError, TypeError, ValueError, OverflowError, RecursionError):
        raise D1Error(_INTEGRITY) from None


class D1Archive:
    def __init__(self, profile: Record) -> None:
        try:
            account = profile["account_id"].lower()
            self.site = profile["database_id"].lower()
            self._verifier = site_verifier(account, self.site, profile)
            self._token = profile["token"]
            host = profile["host_id"]
            if not _ID.fullmatch(host) or not re.fullmatch(r"[!-~]{1,4096}", self._token):
                raise D1Error(_CONFIGURATION)
            self._host = f"{host}:{uuid.uuid4().hex}"
            self._snapshot = profile["SNAPSHOT_KEY"]
            self._receipt = profile["RECEIPT_KEY"]
        except (KeyError, AttributeError, TypeError):
            raise D1Error(_CONFIGURATION) from None
        self._url = f"https://api.cloudflare.com/client/v4/accounts/{account}/d1/database/{self.site}/query"
        self._generation = 0
        self._safe_until = 0.0
        self._days: set[str] = set()

    def _query(self, sql: str, *params: str | int) -> list[dict[str, Any]]:
        """One fixed SQL statement per REST request. Never relay provider errors or secrets."""
        failure = "pending" if sql.lstrip().upper().startswith("SELECT") else "unknown"
        try:
            response = httpx.post(
                self._url, json={"sql": sql, "params": [str(value) for value in params]},
                headers={"Authorization": f"Bearer {self._token}"},
                follow_redirects=False, trust_env=False, timeout=4.0,
            )
            if response.status_code == 429:
                raise D1Error("D1 is busy. Wait before trying again.", "pending",
                              _retry_delay(response.headers.get("Retry-After", "")))
            if response.status_code in (401, 403, 404):
                raise D1Error(_CONFIGURATION)
            if response.status_code in (400, 413, 422):
                raise D1Error("D1 rejected the operation. Check archive configuration and current records.")
            if response.status_code != 200:
                raise D1Error("D1 did not confirm the request.", failure)
            data = response.json()
            result = data["result"]
            if (data.get("success") is not True or data.get("errors")
                    or not isinstance(result, list) or len(result) != 1
                    or result[0].get("success") is not True or result[0].get("error")):
                raise D1Error("D1 did not confirm the statement.", failure)
            rows = result[0]["results"]
            if not isinstance(rows, list) or not all(isinstance(r, dict) for r in rows):
                raise D1Error("D1 returned an unexpected result.", failure)
            return rows
        except (httpx.HTTPError, ValueError, AttributeError, TypeError, KeyError, OSError):
            raise D1Error("D1 confirmation unavailable. Check the connection.", failure) from None

    def _one(self, sql: str, *params: str | int) -> dict[str, Any]:
        rows = self._query(sql, *params)
        if len(rows) != 1:
            raise D1Error(_CHANGED, "pending")
        return rows[0]

    def _state(self) -> dict[str, Any]:
        rows = self._query("""SELECT a.*, unixepoch() AS now, s.site, s.verifier, s.protocol
                              FROM authority a JOIN booth_site s ON s.id=a.id WHERE a.id=1""")
        if (len(rows) != 1 or rows[0].get("site") != self.site or rows[0].get("protocol") != PROTOCOL
                or rows[0].get("verifier") != self._verifier):
            raise D1Error(_CONFIGURATION)
        row = rows[0]
        if (row.get("mode") not in ("BOOTH", "TRANSFERRING", "ARCHIVE", "RECOVERY")
                or type(row.get("generation")) is not int or type(row.get("now")) is not int
                or type(row.get("lease_until")) is not int or abs(row["now"] - time.time()) > 60):
            raise D1Error("Check the computer clock and D1 connection.")
        return row

    def check(self) -> None:
        """Explicit setup only. Prove both site identity and write permission."""
        self._state()
        probe = uuid.uuid4().hex
        row = self._one("""UPDATE booth_site SET setup_probe=?
                           WHERE id=1 AND site=? AND protocol=? AND verifier=? RETURNING setup_probe""",
                        probe, self.site, PROTOCOL, self._verifier)
        if row.get("setup_probe") != probe:
            raise D1Error(_CONFIGURATION)

    def _eligible(self) -> dict[str, Any]:
        state = self._state()
        if state["mode"] in ("BOOTH", "TRANSFERRING"):
            # Recover only the exact expired generation, never a fresh lease.
            if (state["mode"] == "BOOTH" and state["lease_until"] > state["now"]
                    or state["mode"] == "TRANSFERRING" and (state.get("deadline") or 0) > state["now"]):
                raise D1Error(_CHANGED, "pending")
            self._one("""UPDATE authority SET
                      mode=CASE WHEN mode='TRANSFERRING' AND target='BOOTH' THEN source ELSE 'RECOVERY' END,
                      generation=generation+1,owner='',lease_until=0,tid=NULL,deadline=NULL,
                      source=NULL,target=NULL,proof=NULL
                      WHERE id=1 AND generation=? AND mode=? AND owner=? AND
                      EXISTS(SELECT 1 FROM booth_site WHERE id=1 AND site=? AND verifier=? AND protocol=?) AND
                      ((mode='BOOTH' AND lease_until=? AND lease_until<=unixepoch()) OR
                       (mode='TRANSFERRING' AND tid=? AND deadline=? AND deadline<=unixepoch()))
                      RETURNING generation""", state["generation"], state["mode"], state["owner"],
                      self.site, self._verifier, PROTOCOL, state["lease_until"], state.get("tid") or "", state.get("deadline") or 0)
            state = self._state()
        if state["mode"] not in ("ARCHIVE", "RECOVERY"):
            raise D1Error(_CHANGED, "pending")
        return state

    def _lease(self, row: Record, generation: int, sent: float) -> None:
        if (row.get("owner") != self._host or row.get("generation") != generation
                or type(row.get("lease_until")) is not int or type(row.get("now")) is not int):
            raise D1Error(_CHANGED, "pending")
        safe_until = sent + min(100, row["lease_until"] - row["now"] - 20)
        if safe_until <= time.monotonic():
            raise D1Error(_CHANGED, "pending")
        self._generation = generation
        self._safe_until = safe_until

    def claim(self) -> None:
        """Acquire the archive writer for a healthy live host. Never used by stopped sync."""
        state = self._state()
        if state["mode"] == "BOOTH" and state["owner"] == self._host and state["lease_until"] > state["now"] + 20:
            self._generation = state["generation"]
            self.renew()
            return
        if state["mode"] not in ("ARCHIVE", "RECOVERY"):
            state = self._eligible()
        sent = time.monotonic()
        row = self._one("""UPDATE authority SET mode='BOOTH',owner=?,generation=generation+1,
                           lease_until=unixepoch()+120,proof=NULL
                           WHERE id=1 AND generation=? AND mode=? AND mode IN ('ARCHIVE','RECOVERY')
                           AND EXISTS(SELECT 1 FROM booth_site WHERE id=1 AND site=? AND verifier=? AND protocol=?)
                           RETURNING owner,generation,lease_until,unixepoch() AS now""",
                        self._host, state["generation"], state["mode"], self.site, self._verifier, PROTOCOL)
        self._lease(row, state["generation"] + 1, sent)

    def renew(self) -> None:
        generation = self._generation
        sent = time.monotonic()
        row = self._one("""UPDATE authority SET lease_until=unixepoch()+120
                           WHERE id=1 AND owner=? AND generation=? AND mode='BOOTH' AND lease_until>unixepoch()+20
                           AND EXISTS(SELECT 1 FROM booth_site WHERE id=1 AND site=? AND verifier=? AND protocol=?)
                           RETURNING owner,generation,lease_until,unixepoch() AS now""",
                        self._host, generation, self.site, self._verifier, PROTOCOL)
        self._lease(row, generation, sent)

    def _live_generation(self) -> int:
        if not self._generation or self._safe_until <= time.monotonic():
            raise D1Error(_CHANGED, "pending")
        return self._generation

    def _signature(self, target: Record, manifest: str) -> str:
        return _mac(self._snapshot, [PROTOCOL, self.site, target["operation_id"], target["day"],
                                      target["sid"], target["sequence"], target["parent"],
                                      target["digest"], _hash(manifest)])

    def _proof(self, tid: str, generation: int, host: str, stopped: int, days: str) -> str:
        return _mac(self._receipt, [PROTOCOL, self.site, tid, generation, host, stopped, days])

    def _lookup(self, target: Record, manifest: str) -> tuple[int | None, int | None]:
        """Return (stored, confirmed). Day closure additionally requires a transfer proof."""
        rows = self._query("""
            SELECT r.site,r.day,r.sid,r.seq,r.parent,r.digest,r.signature,r.manifest,r.saved,
                   t.tid,t.generation,t.host,t.stopped,t.days,t.proof,t.committed,s.verifier,s.protocol
            FROM booth_receipts r JOIN booth_site s ON s.id=1 AND r.site=s.site
            LEFT JOIN booth_confirmations c ON r.op=c.op
            LEFT JOIN booth_transfers t ON t.tid=c.tid WHERE r.op=?""", target["operation_id"])
        if not rows:
            return None, None
        row = rows[0]
        expected = dict(site=self.site, verifier=self._verifier, protocol=PROTOCOL,
                        day=target["day"], sid=target["sid"], seq=target["sequence"],
                        parent=target["parent"], digest=target["digest"], manifest=manifest,
                        signature=self._signature(target, manifest))
        if (len(rows) != 1 or any(row.get(k) != value for k, value in expected.items())
                or type(row.get("saved")) is not int or row["saved"] < 1):
            raise D1Error(_INTEGRITY)
        if target["sid"]:
            return row["saved"], row["saved"]
        if row.get("tid") is None:
            return row["saved"], None
        try:
            days = json.loads(row["days"])
            proof = self._proof(row["tid"], row["generation"], row["host"], row["stopped"], row["days"])
            if (not isinstance(days, list) or target["operation_id"] not in days
                    or row.get("proof") != proof or type(row["committed"]) is not int
                    or row["committed"] < row["saved"]):
                raise D1Error(_INTEGRITY)
        except (TypeError, ValueError, KeyError):
            raise D1Error(_INTEGRITY) from None
        return row["saved"], row["committed"]

    def receipt(self, target: Record) -> int | None:
        parts, _ = _target(target, self.site)
        return self._lookup(target, _json(list(parts)))[1]

    def _stage(self, parts: dict[str, str], manifest: str, generation: int,
               stopped: bool, checkpoint: Callable[[], None]) -> None:
        # Only missing records travel to D1. Orphaned parts remain private and
        # can be reused after a crash. No arbitrary SQL or identifiers from inputs.
        missing = self._query("""SELECT value AS hash FROM json_each(?) m
                                 WHERE NOT EXISTS(SELECT 1 FROM booth_parts WHERE hash=m.value)""",
                              manifest)
        batch: list[str] = []
        size = 2

        def send() -> None:
            checkpoint()
            rows = self._query("""
                INSERT INTO booth_parts(hash,body)
                SELECT json_extract(j.value,'$[0]'),json_extract(j.value,'$[1]')
                FROM json_each(?) j JOIN authority a ON a.id=1 JOIN booth_site s ON s.id=1
                WHERE s.site=? AND s.verifier=? AND s.protocol=? AND a.generation=? AND
                      ((?='1' AND a.mode IN ('ARCHIVE','RECOVERY')) OR
                       (?='0' AND a.mode='BOOTH' AND a.owner=? AND a.lease_until>unixepoch()+20))
                ON CONFLICT(hash) DO NOTHING RETURNING hash""",
                "[" + ",".join(batch) + "]", self.site, self._verifier, PROTOCOL,
                generation, int(stopped), int(stopped), self._host)
            if len(rows) != len(batch) or {r.get("hash") for r in rows} != {json.loads(p)[0] for p in batch}:
                raise D1Error(_CHANGED, "pending")

        for row in missing:
            key = row.get("hash")
            if not isinstance(key, str) or key not in parts:
                raise D1Error(_INTEGRITY)
            item = _json([key, parts[key]])
            size_item = len(item.encode()) + 1
            if size_item + 2 > 256000:
                raise D1Error("An archive record exceeds the upload limit.")
            if len(batch) == 200 or size + size_item > 256000:
                send()
                batch.clear()
                size = 2
            batch.append(item)
            size += size_item
        if batch:
            send()

    def upload(self, target: Record, *, stopped: bool,
               should_stop: Callable[[], bool] | None = None) -> int:
        """For live day targets the return value is staged only. Release then verify receipt."""
        def checkpoint() -> None:
            if should_stop and should_stop():
                raise D1Error("Archive sync paused.", "pending")
            if not stopped:
                self._live_generation()

        checkpoint()
        parts, members = _target(target, self.site)
        manifest = _json(list(parts))
        saved, confirmed = self._lookup(target, manifest)
        if confirmed is not None:
            return confirmed
        checkpoint()
        generation = self._eligible()["generation"] if stopped else self._live_generation()
        op = target["operation_id"]
        if saved is None:
            self._stage(parts, manifest, generation, stopped, checkpoint)
            checkpoint()
            row = self._one("""
                INSERT INTO booth_receipts(op,site,day,sid,seq,parent,digest,manifest,members,
                                           signature,generation,host,stopped)
                SELECT ?,site,?,?,?,?,?,?,?,?,?,?,? FROM booth_site
                WHERE id=1 AND site=? AND verifier=? AND protocol=?
                RETURNING op,digest,saved""", op, target["day"], target["sid"], target["sequence"],
                target["parent"], target["digest"], manifest, members, self._signature(target, manifest),
                generation, self._host, int(stopped), self.site, self._verifier, PROTOCOL)
            if (row.get("op") != op or row.get("digest") != target["digest"]
                    or type(row.get("saved")) is not int or row["saved"] < 1):
                raise D1Error("D1 did not confirm the saved operation.", "unknown")
            saved = row["saved"]
            if stopped:
                saved, confirmed = self._lookup(target, manifest)
                if saved is None:
                    raise D1Error("D1 receipt missing.", "unknown")
        if target["sid"]:
            return saved
        if not stopped:
            self._days.add(op)
            return saved
        checkpoint()
        self._transfer(generation, [op], stopped=True)
        confirmed = self._lookup(target, manifest)[1]
        if confirmed is None:
            raise D1Error("D1 handoff confirmation pending.", "unknown")
        return confirmed

    def _transfer(self, generation: int, operations: list[str], *, stopped: bool) -> None:
        tid = uuid.uuid4().hex
        days = _json(operations)
        proof = self._proof(tid, generation, self._host, int(stopped), days)
        row = self._one("""
            INSERT INTO booth_transfers(tid,generation,host,stopped,proof,days)
            SELECT ?,?,?,?,?,? FROM booth_site WHERE id=1 AND site=? AND verifier=? AND protocol=?
            RETURNING tid,proof""", tid, generation, self._host, int(stopped), proof, days,
            self.site, self._verifier, PROTOCOL)
        if row.get("tid") != tid or row.get("proof") != proof:
            raise D1Error("D1 handoff confirmation pending.", "unknown")

    def release(self) -> None:
        if self._generation:
            self._transfer(self._live_generation(), sorted(self._days), stopped=False)
            self._days.clear()
            self._safe_until = 0.0
            self._generation = 0
