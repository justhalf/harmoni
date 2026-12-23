"""Exercise the production SQL, request bindings, guards and receipts with no external requests."""

import json
import sqlite3
import subprocess
import sys
from hashlib import sha256
from pathlib import Path
from typing import Any
from uuid import uuid4

import httpx
import pytest

from archive_d1 import D1Archive, D1Error, PROTOCOL, site_verifier

PROFILE = {
    "account_id": "a" * 32,
    "database_id": "00000000-0000-4000-8000-000000000001",
    "host_id": "test-booth",
    "token": "simulated-api-token",
    "PHRASE_KEY": "ab" * 32,
    "SNAPSHOT_KEY": "cd" * 32,
    "RECEIPT_KEY": "ef" * 32,
    "viewer_origin": "https://harmoni-gpbb.justhalf.page",
}
MIGRATION = Path(__file__).resolve().parents[2] / "cloudflare" / "migrations" / "0001_booth.sql"


def install_d1(monkeypatch: pytest.MonkeyPatch, profile: dict[str, str] = PROFILE) -> sqlite3.Connection:
    db = sqlite3.connect(":memory:", isolation_level=None, check_same_thread=False)
    db.row_factory = sqlite3.Row
    db.execute("PRAGMA foreign_keys=ON")
    db.executescript(MIGRATION.read_text(encoding="utf-8"))
    account, site = profile["account_id"], profile["database_id"]
    db.execute("INSERT INTO booth_site(id,protocol,site,verifier) VALUES(1,?,?,?)",
               (PROTOCOL, site, site_verifier(account, site, profile)))

    def post(url: str, **kwargs: Any) -> httpx.Response:
        assert url == f"https://api.cloudflare.com/client/v4/accounts/{account}/d1/database/{site}/query"
        assert kwargs["headers"] == {"Authorization": f"Bearer {profile['token']}"}
        assert kwargs["follow_redirects"] is False and 0 < kwargs["timeout"] <= 5
        payload = kwargs["json"]
        assert all(isinstance(v, str) for v in payload["params"])
        try:
            rows = [dict(row) for row in db.execute(payload["sql"], payload["params"])]
        except sqlite3.IntegrityError:
            return httpx.Response(400, json={"success": False})
        return httpx.Response(200, json={"success": True, "result": [{"success": True, "results": rows}]})

    monkeypatch.setattr(httpx, "post", post)
    return db


def make_target(sid: str = "a", *, parent: str = "", sequence: int = 1,
                count: int = 2, day: str = "2026-12-20",
                services: list[dict[str, str]] | None = None) -> dict[str, Any]:
    doc = {"service": {"day": day, "sid": sid}, "passages": [
        {"passage_id": str(i), "original": f"Anugerah {i} 🕊", "translation": "Grace",
         "revision": 1, "position": i} for i in range(count)
    ]} if sid else {"day": day, "services": services}
    payload = json.dumps(doc, ensure_ascii=False, separators=(",", ":"), sort_keys=True)
    return dict(site_id=PROFILE["database_id"], sid=sid, day=day, operation_id=str(uuid4()),
                parent=parent, sequence=sequence, digest=sha256(payload.encode()).hexdigest(), payload=payload)


def day_for(service: dict[str, Any]) -> dict[str, Any]:
    return make_target("", day=service["day"], services=[{"sid": service["sid"], "digest": service["digest"]}])


def test_checks_cannot_claim_or_accept_wrong_identity(monkeypatch: pytest.MonkeyPatch) -> None:
    db = install_d1(monkeypatch)
    D1Archive(PROFILE).check()
    assert db.execute("SELECT setup_probe FROM booth_site").fetchone()[0]
    for field in ("PHRASE_KEY", "RECEIPT_KEY", "SNAPSHOT_KEY"):
        with pytest.raises(D1Error):
            D1Archive({**PROFILE, field: "99" * 32}).check()
    with pytest.raises(D1Error):
        D1Archive({**PROFILE, "database_id": "unexpected/path"})
    assert db.execute("SELECT mode FROM authority").fetchone()[0] == "ARCHIVE"
    assert not db.execute("SELECT * FROM booth_receipts").fetchall()


def test_live_deltas_and_day_proof(monkeypatch: pytest.MonkeyPatch) -> None:
    db = install_d1(monkeypatch)
    remote = D1Archive(PROFILE)
    remote.claim()
    remote.renew()
    first = make_target(count=201)
    assert remote.upload(first, stopped=False) == remote.receipt(first)
    assert db.execute("SELECT count(*) FROM booth_parts").fetchone()[0] == 202
    next_target = make_target(parent=first["digest"], sequence=2, count=202)
    remote.upload(next_target, stopped=False)
    assert db.execute("SELECT count(*) FROM booth_parts").fetchone()[0] == 203
    day = day_for(next_target)
    remote.upload(day, stopped=False)
    assert remote.receipt(day) is None
    remote.release()
    assert remote.receipt(day)
    assert db.execute("SELECT mode FROM authority").fetchone()[0] == "ARCHIVE"
    before = db.total_changes
    assert D1Archive(PROFILE).upload(day, stopped=True)
    assert db.total_changes == before


@pytest.mark.parametrize("change", ["omitted", "added", "revised", "held"])
def test_live_release_confirms_only_complete_days(monkeypatch: pytest.MonkeyPatch, change: str) -> None:
    db = install_d1(monkeypatch)
    live = D1Archive(PROFILE)
    live.claim()
    first, second = make_target("ku1"), make_target("ku2")
    if change == "omitted":
        live.upload(first, stopped=False)
    live.upload(second, stopped=False)
    incomplete = day_for(second)
    live.upload(incomplete, stopped=False)
    if change == "added":
        live.upload(first, stopped=False)
    elif change == "revised":
        live.upload(make_target("ku2", parent=second["digest"], sequence=2, count=3), stopped=False)
    elif change == "held":
        db.execute("INSERT INTO booth_barriers VALUES(?,?,?)", (second["day"], second["sid"], "review"))

    # Another date and the host's release must not wait for reconciliation.
    custom = make_target("christmas", day="2026-12-25")
    complete = day_for(custom)
    live.upload(custom, stopped=False)
    live.upload(complete, stopped=False)
    live.release()
    assert live.receipt(incomplete) is None
    assert live.receipt(complete)
    assert db.execute("SELECT mode FROM authority").fetchone()[0] == "ARCHIVE"
    assert db.execute("SELECT count(*) FROM booth_confirmations").fetchone()[0] == 1


def test_complete_day_can_follow_a_skipped_handoff(monkeypatch: pytest.MonkeyPatch) -> None:
    db = install_d1(monkeypatch)
    remote = D1Archive(PROFILE)
    first, second = make_target("ku1"), make_target("ku2")
    for service in (first, second):
        remote.upload(service, stopped=True)
    partial = day_for(second)
    assert remote.upload(partial, stopped=True) is None

    # A corrected closure can reference the saved services in either order.
    members = [{"sid": t["sid"], "digest": t["digest"]} for t in (second, first)]
    complete = make_target("", parent=partial["digest"], sequence=2, services=members)
    assert remote.upload(complete, stopped=True)
    assert remote.receipt(partial) is None
    assert db.execute("SELECT count(*) FROM booth_receipts WHERE sid<>''").fetchone()[0] == 2


def test_day_after_lost_response_is_not_replayed(monkeypatch: pytest.MonkeyPatch) -> None:
    db = install_d1(monkeypatch)
    remote = D1Archive(PROFILE)
    service = make_target()
    day = day_for(service)
    remote.upload(service, stopped=True)
    original = httpx.post

    def lose_response(url: str, **kwargs: Any) -> httpx.Response:
        response = original(url, **kwargs)
        if "INSERT INTO booth_transfers" in kwargs["json"]["sql"]:
            raise httpx.ReadTimeout("after commit")
        return response

    monkeypatch.setattr(httpx, "post", lose_response)
    with pytest.raises(D1Error) as lost:
        remote.upload(day, stopped=True)
    assert lost.value.code == "unknown"
    before = db.total_changes
    assert D1Archive(PROFILE).upload(day, stopped=True)
    assert db.total_changes == before
    assert db.execute("SELECT count(*) FROM booth_transfers").fetchone()[0] == 1
    assert db.execute("SELECT count(*) FROM transitions").fetchone()[0] == 0


def test_stopped_sync_finishes_only_missing_day_after_expiry(monkeypatch: pytest.MonkeyPatch) -> None:
    db = install_d1(monkeypatch)
    live, stopped = D1Archive(PROFILE), D1Archive(PROFILE)
    service = make_target()
    day = day_for(service)
    live.claim()
    live.upload(service, stopped=False)
    live.upload(day, stopped=False)
    with pytest.raises(D1Error):
        stopped.upload(day, stopped=True)
    db.execute("UPDATE authority SET lease_until=1")
    assert stopped.upload(day, stopped=True)
    assert db.execute("SELECT mode FROM authority").fetchone()[0] == "RECOVERY"
    assert db.execute("SELECT count(*) FROM booth_receipts").fetchone()[0] == 2
    with pytest.raises(D1Error):
        live.renew()


def test_changed_authority_or_review_blocks_staged_data(monkeypatch: pytest.MonkeyPatch) -> None:
    db = install_d1(monkeypatch)
    remote = D1Archive(PROFILE)
    old = make_target()
    remote.upload(old, stopped=True)
    changed = make_target(parent=old["digest"], sequence=2, count=3)
    original = httpx.post

    def race(url: str, **kwargs: Any) -> httpx.Response:
        if "INSERT INTO booth_receipts" in kwargs["json"]["sql"]:
            db.execute("UPDATE authority SET generation=generation+1")
        return original(url, **kwargs)

    monkeypatch.setattr(httpx, "post", race)
    with pytest.raises(D1Error):
        remote.upload(changed, stopped=True)
    monkeypatch.setattr(httpx, "post", original)
    db.execute("INSERT INTO booth_barriers VALUES(?,?,?)", (old["day"], old["sid"], "newer-release"))
    with pytest.raises(D1Error):
        remote.upload(changed, stopped=True)
    assert remote.receipt(changed) is None
    assert db.execute("SELECT digest FROM booth_heads").fetchone()[0] == old["digest"]


def test_no_receipt_for_wrong_parent_or_changed_bytes(monkeypatch: pytest.MonkeyPatch) -> None:
    db = install_d1(monkeypatch)
    remote = D1Archive(PROFILE)
    target = make_target()
    remote.upload(target, stopped=True)
    with pytest.raises(D1Error):
        remote.upload(make_target(parent="a" * 64, sequence=2), stopped=True)
    with pytest.raises(D1Error):
        remote.upload({**target, "payload": "{}"}, stopped=True)
    with pytest.raises(D1Error):
        remote.upload({**make_target(count=1), "operation_id": target["operation_id"]}, stopped=True)
    with pytest.raises(D1Error):
        remote.upload(make_target("b"), stopped=True, should_stop=lambda: True)
    assert db.execute("SELECT count(*) FROM booth_receipts").fetchone()[0] == 1


@pytest.mark.parametrize("status,body,code", [
    (429, {}, "pending"), (403, {}, "attention"), (503, {}, "pending"),
    (302, {}, "pending"), (200, {"success": False}, "pending"),
    (200, {"success": True, "result": [{"success": False}]}, "pending"),
])
def test_untrusted_http_failure(monkeypatch: pytest.MonkeyPatch, status: int,
                                body: dict[str, Any], code: str) -> None:
    response = httpx.Response(status, json={**body, "extra": PROFILE["token"]}, headers={"Retry-After": "42"})
    monkeypatch.setattr(httpx, "post", lambda *a, **kw: response)
    with pytest.raises(D1Error) as exc:
        D1Archive(PROFILE).check()
    assert exc.value.code == code
    if status == 429:
        assert exc.value.retry_after == 42
    assert PROFILE["token"] not in str(exc.value)


def test_rotation_invalidates_stale_session_and_proof(monkeypatch: pytest.MonkeyPatch) -> None:
    db = install_d1(monkeypatch)
    remote = D1Archive(PROFILE)
    remote.claim()
    service = make_target()
    remote.upload(service, stopped=False)
    db.execute("UPDATE booth_site SET verifier='changed'")
    with pytest.raises(D1Error):
        remote.receipt(service)
    with pytest.raises(D1Error):
        remote.renew()
    with pytest.raises(D1Error):
        remote.release()


def test_live_owner_exclusion_and_single_release_for_two_days(monkeypatch: pytest.MonkeyPatch) -> None:
    db = install_d1(monkeypatch)
    live, other = D1Archive(PROFILE), D1Archive(PROFILE)
    live.claim()
    with pytest.raises(D1Error):
        other.claim()
    targets = []
    for sid, date in (("a", "2026-12-20"), ("b", "2026-12-13")):
        service = make_target(sid, day=date)
        live.upload(service, stopped=False)
        targets.append(day_for(service))
        live.upload(targets[-1], stopped=False)
    live.release()
    assert all(other.receipt(day) for day in targets)
    assert db.execute("SELECT count(*) FROM booth_transfers").fetchone()[0] == 1


def test_oversized_projection_and_cancel_during_upload(monkeypatch: pytest.MonkeyPatch) -> None:
    db = install_d1(monkeypatch)
    remote = D1Archive(PROFILE)
    with pytest.raises(D1Error):
        remote.upload(make_target(count=6001), stopped=True)
    target = make_target(count=403)

    def pause() -> bool:
        return db.execute("SELECT count(*) FROM booth_parts").fetchone()[0] >= 200

    with pytest.raises(D1Error):
        remote.upload(target, stopped=True, should_stop=pause)
    assert not remote.receipt(target)
    assert db.execute("SELECT count(*) FROM booth_parts").fetchone()[0] == 200
    assert remote.upload(target, stopped=True)
    assert db.execute("SELECT count(*) FROM booth_parts").fetchone()[0] == 404


def test_offline_provisioning_emits_bound_verifier_once(tmp_path: Path) -> None:
    keys = {k: v for k, v in PROFILE.items() if k.endswith("_KEY")}
    key_file = tmp_path / "site.secrets.json"
    key_file.write_text(json.dumps(keys), encoding="utf-8")
    setup = MIGRATION.parents[1] / "provision_booth.py"
    statement = subprocess.check_output(
        [sys.executable, str(setup), PROFILE["account_id"], PROFILE["database_id"], str(key_file)],
        text=True,
    )
    assert not any(key in statement for key in keys.values())
    with sqlite3.connect(":memory:") as db:
        db.executescript(MIGRATION.read_text(encoding="utf-8"))
        db.execute(statement)
        assert db.execute("SELECT verifier FROM booth_site").fetchone()[0] == site_verifier(
            PROFILE["account_id"], PROFILE["database_id"], PROFILE
        )
        with pytest.raises(sqlite3.IntegrityError):
            db.execute(statement)
