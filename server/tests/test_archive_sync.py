"""Exercise controller commands, local booth data and the production D1 SQL together."""
import hmac
import json
import os
from pathlib import Path
import subprocess
import sys
import threading
import time
from typing import Any
from uuid import uuid4

from fastapi.testclient import TestClient
import httpx
import pytest

import archive_sync
from archive_cli import execute
from archive_sync import ArchiveSync, LiveArchive, check_live_run, writer
from service_store import ServiceStore
from tests.test_archive_d1 import PROFILE, install_d1, make_target
from tests.test_archive_journal import end, start


@pytest.fixture
def booth(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> ServiceStore:
    def offline(*args: Any, **kwargs: Any) -> None:
        pytest.fail("Unexpected external request")
    monkeypatch.setattr(httpx, "get", offline)
    monkeypatch.setattr(httpx, "post", offline)
    store = ServiceStore(tmp_path / "harmoni.sqlite3", invitation_keys={"x": b"x" * 32}, invitation_key_id="x")
    store.booth_passphrase("Sample phrase")
    store.journal = ArchiveSync(tmp_path, PROFILE).journal
    return store


def request(folder: Path) -> dict[str, str]:
    status = execute("status", PROFILE, folder)
    return {**PROFILE, "command_id": uuid4().hex, "target": status["target"]}


def test_stopped_partial_and_persistent_confirmation(booth: ServiceStore, tmp_path: Path,
                                                       monkeypatch: pytest.MonkeyPatch) -> None:
    assert execute("status", PROFILE, tmp_path)["state"] == "empty"
    first = start(booth, "KU1")
    booth.append_passage(first, "sensitive original", "translation")
    end(booth, first)
    second = start(booth, "KU2")
    end(booth, second, close=True)
    db = install_d1(monkeypatch)
    post = httpx.post

    def outage(url: str, **kwargs: Any) -> httpx.Response:
        if db.execute("SELECT 1 FROM booth_receipts WHERE sid=?", (first,)).fetchone():
            raise httpx.ConnectTimeout("offline")
        return post(url, **kwargs)

    # Let the KU1 insert be verified before losing access on the KU2 lookup.
    def partial(url: str, **kwargs: Any) -> httpx.Response:
        if "FROM booth_receipts r" in kwargs["json"]["sql"] and db.execute(
                "SELECT 1 FROM booth_receipts WHERE op=?", (kwargs["json"]["params"][0],)).fetchone():
            return post(url, **kwargs)
        return outage(url, **kwargs)

    monkeypatch.setattr(httpx, "post", partial)
    failed = execute("sync", request(tmp_path), tmp_path)
    assert failed["state"] == "partial" and failed["confirmed"] == 1 and failed["total"] == 2
    assert failed["can_sync"] and failed["last_synced"]
    monkeypatch.setattr(httpx, "post", post)
    result = execute("sync", request(tmp_path), tmp_path)
    assert result["state"] == "synced" and result["scope"] == "KU1 and KU2"
    assert not result["can_sync"] and result["last_synced"].endswith("+08:00")
    assert db.execute("SELECT count(*) FROM booth_receipts").fetchone()[0] == 3
    assert db.execute("SELECT stopped FROM booth_transfers").fetchone()[0] == 1
    assert db.execute("SELECT mode FROM authority").fetchone()[0] == "ARCHIVE"
    local = (tmp_path / "archive-status.json").read_text()
    assert json.loads(local) == result
    for private in ["Sample phrase", "sensitive original", PROFILE["token"], PROFILE["PHRASE_KEY"]]:
        assert private not in local
    proc = subprocess.run([sys.executable, "-m", "archive_cli", "status"], input=json.dumps(PROFILE),
                          env={**os.environ, "HARMONI_DATA_DIR": str(tmp_path)}, text=True,
                          capture_output=True, check=True, cwd=Path(__file__).parents[1], timeout=10)
    assert json.loads(proc.stdout) == result and not proc.stderr


def test_stopped_sync_leaves_only_incomplete_date_pending(booth: ServiceStore, tmp_path: Path,
                                                        monkeypatch: pytest.MonkeyPatch) -> None:
    db = install_d1(monkeypatch)
    # Another booth already saved a service missing from this local copy.
    remote = ArchiveSync(tmp_path, PROFILE).remote
    remote.upload(make_target("other-service"), stopped=True)
    end(booth, start(booth, "KU1"), close=True)
    end(booth, start(booth, "Christmas", day="2026-12-25"), close=True)

    status = execute("sync", request(tmp_path), tmp_path)
    assert status["state"] == "unconfirmed" and status["can_sync"]
    assert status["service_date"] == "2026-12-20"
    assert [r[0] for r in db.execute(
        "SELECT day FROM booth_confirmations JOIN booth_receipts USING(op)"
    )] == ["2026-12-25"]
    assert db.execute("SELECT count(*) FROM booth_transfers").fetchone()[0] <= 2
    assert db.execute("SELECT count(*) FROM booth_heads WHERE sid<>''").fetchone()[0] == 3


def test_lost_day_reply_reconciles_without_writes(booth: ServiceStore, tmp_path: Path,
                                                    monkeypatch: pytest.MonkeyPatch) -> None:
    end(booth, start(booth, "KU1"), close=True)
    db = install_d1(monkeypatch)
    post = httpx.post

    def lose_reply(url: str, **kwargs: Any) -> httpx.Response:
        response = post(url, **kwargs)
        if "INSERT INTO booth_transfers" in kwargs["json"]["sql"]:
            raise httpx.ReadTimeout("lost reply")
        return response

    monkeypatch.setattr(httpx, "post", lose_reply)
    status = execute("sync", request(tmp_path), tmp_path)
    assert status["state"] == "unconfirmed" and status["can_sync"]
    assert db.execute("SELECT count(*) FROM booth_transfers").fetchone()[0] == 1
    writes = db.total_changes
    params = request(tmp_path)
    assert execute("sync", params, tmp_path)["state"] == "synced"
    assert execute("sync", params, tmp_path)["state"] == "synced"
    assert db.total_changes == writes


def test_stale_target_yield_and_single_writer(booth: ServiceStore, tmp_path: Path) -> None:
    sid = start(booth, "KU1")
    old = request(tmp_path)
    end(booth, sid, close=True)
    assert execute("sync", old, tmp_path)["state"] == "pending"
    params = request(tmp_path)
    with writer(tmp_path) as acquired:
        assert acquired and execute("status", PROFILE, tmp_path) == {"ok": False}
        assert execute("sync", params, tmp_path)["state"] == "pending"
    signal = tmp_path / f"archive-yield-{params['command_id']}"
    signal.touch()
    assert execute("sync", params, tmp_path)["state"] == "pending"
    assert not signal.exists()


def test_retry_delay_and_credential_recheck(booth: ServiceStore, tmp_path: Path,
                                              monkeypatch: pytest.MonkeyPatch) -> None:
    end(booth, start(booth, "Special service"), close=True)
    params = request(tmp_path)
    before = int(time.time())
    with monkeypatch.context() as busy:
        busy.setattr(httpx, "post", lambda *a, **k: httpx.Response(429, headers={"Retry-After": "60"}))
        status = execute("sync", params, tmp_path)
    assert status["state"] == "pending" and status["retry_at"] >= before + 60
    assert execute("sync", params, tmp_path) == status
    with monkeypatch.context() as denied:
        denied.setattr(time, "time", lambda: before + 120)
        denied.setattr(httpx, "post", lambda *a, **k: httpx.Response(403))
        assert execute("sync", params, tmp_path)["state"] == "attention"
    db = install_d1(monkeypatch)
    before_retry = db.total_changes
    assert not execute("sync", params, tmp_path)["can_sync"] and db.total_changes == before_retry
    params["checked_at"] = "2026-12-22T01:00:00Z"
    assert execute("sync", params, tmp_path)["state"] == "synced"


def test_public_probe_is_run_specific(monkeypatch: pytest.MonkeyPatch) -> None:
    def get(url: str, **kwargs: Any) -> httpx.Response:
        assert url == PROFILE["viewer_origin"] + "/health/probe" and kwargs["params"]["probe"]
        assert kwargs["follow_redirects"] is False and kwargs["timeout"] <= 2
        return httpx.Response(200, json={"status": "online", "run_id": "current", "protocol": 2})
    monkeypatch.setattr(httpx, "get", get)
    assert check_live_run(PROFILE["viewer_origin"], "current")
    assert not check_live_run(PROFILE["viewer_origin"], "old")
    assert not check_live_run("http://other", "current")


def test_live_handoff(booth: ServiceStore, tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    db = install_d1(monkeypatch)
    monkeypatch.setattr(archive_sync, "check_live_run", lambda *_: True)
    archive = LiveArchive(tmp_path, PROFILE, "current")
    booth.journal = archive.journal
    sid = start(booth, "KU1")
    booth.append_passage(sid, "Indonesian", "English")
    archive.marker.touch()
    archive.start()
    try:
        deadline = time.monotonic() + 5
        while archive.journal.status()["confirmed"] == 0 and time.monotonic() < deadline:
            time.sleep(.02)
        assert db.execute("SELECT mode FROM authority").fetchone()[0] == "BOOTH"
        assert archive.journal.status()["confirmed"] == 1
        end(booth, sid, close=True)
        archive.finish(5)
    finally:
        archive.stop()
    assert archive.journal.status()["state"] == "synced"
    assert db.execute("SELECT mode FROM authority").fetchone()[0] == "ARCHIVE"
    assert db.execute("SELECT stopped FROM booth_transfers").fetchone()[0] == 0


@pytest.mark.parametrize("name", ["KU1", "KU2"])
def test_resume_keeps_one_archive_service(booth: ServiceStore, tmp_path: Path,
                                         monkeypatch: pytest.MonkeyPatch, name: str) -> None:
    db = install_d1(monkeypatch)
    sync = ArchiveSync(tmp_path, PROFILE)
    sync.remote.claim()
    run = booth.today()
    sid = start(booth, name, day=run)
    booth.append_passage(sid, "Satu", "One")
    booth.begin_end(sid, action_id="early")
    booth.end_service(sid, action_id="early")

    # The first End reached D1, but the booth missed its receipt.
    early, = sync.journal.pending()
    sync.remote.upload(early, stopped=False)
    sync.journal.mark_uncertain(early)
    booth.set_booth_passphrase("B")
    verifier = booth.add_verifier("Maya")
    invite = booth.invite(None, verifier["verifier_id"])
    _, assignment = booth.accept_invitation(invite["verification_code"])
    booth.resume_service(sid, run_id=run, expected_sequence=booth.status(run)["sequence"], action_id="resume")
    assert sync.journal.pending() == [early]
    sync.transfer(stopped=False, final=False, yield_now=lambda: False)
    resumed, = sync.journal.pending()
    assert resumed["sid"] == sid and resumed["parent"] == early["digest"]
    payload = json.loads(resumed["payload"])
    service = payload["service"]
    assert service["state"] == "live" and service["held"] and service["ended_at"] is None
    data = json.dumps(["viewer1", sid, service["salt"], "B"], separators=(",", ":")).encode()
    assert service["phrase_hash"] == hmac.digest(bytes.fromhex(PROFILE["PHRASE_KEY"]), data, "sha256").hex()
    assert [row["assignment_id"] for row in payload["assignments"]] == [assignment["assignment_id"]]

    sync.transfer(stopped=False, final=False, yield_now=lambda: False)
    booth.append_passage(sid, "Dua", "Two")
    end(booth, sid, close=True)
    final, = sync.journal.pending()
    assert final["parent"] == resumed["digest"]
    saved = json.loads(final["payload"])
    assert not saved["service"]["held"] and saved["service"]["state"] == "ended"
    assert [row["translation"] for row in saved["passages"]] == ["One", "Two"]
    sync.transfer(stopped=False, final=True, yield_now=lambda: False)
    assert sync.journal.status()["state"] == "synced"
    handoff, = db.execute("SELECT members FROM booth_confirmations JOIN booth_receipts USING(op)")
    assert json.loads(handoff["members"]) == [{"sid": sid, "digest": final["digest"]}]


def test_only_anonymous_viewer_can_check_readiness(monkeypatch: pytest.MonkeyPatch) -> None:
    import main
    client = TestClient(main.app)
    url = "/api/booth-ready"
    monkeypatch.setattr(main.app.state, "archive", None, raising=False)
    monkeypatch.setattr(main.app.state, "hosting_draining", False, raising=False)
    assert client.get(url).status_code == 404
    client.headers["x-harmoni-origin"] = "viewer"
    monkeypatch.setattr(main.app.state, "viewer_ready", False, raising=False)
    assert client.get(url).json() == {"status": "SYNCING"}
    monkeypatch.setattr(main.app.state, "viewer_ready", True)
    response = client.get(url)
    assert response.json() == {"status": "SERVING"} and response.headers["cache-control"] == "no-store"
    for name in ("cookie", "authorization"):
        assert client.get(url, headers={name: "hidden"}).status_code == 400
    assert client.get(url + "?user=1").status_code == 400
    assert client.request("GET", url, content=b"x").status_code == 400
    assert client.post(url).status_code == 405
    monkeypatch.setattr(main.app.state, "hosting_draining", True)
    assert client.get(url).json() == {"status": "OFFLINE"}


def test_d1_down_during_shutdown_recovers_without_worker(booth: ServiceStore, tmp_path: Path,
                                                         monkeypatch: pytest.MonkeyPatch) -> None:
    attempted = threading.Event()

    def offline(*args: Any, **kwargs: Any) -> None:
        attempted.set()
        raise httpx.ConnectTimeout("offline")

    monkeypatch.setattr(archive_sync, "check_live_run", lambda *_: True)
    monkeypatch.setattr(httpx, "post", offline)
    live = LiveArchive(tmp_path, PROFILE, "current")
    booth.journal = live.journal
    live.marker.touch()
    live.start()
    try:
        assert attempted.wait(5)
        sid = start(booth, "KU1")
        booth.append_passage(sid, "Perkara ini", "This matter")
        end(booth, sid, close=True)
        live.finish(1)
    finally:
        live.stop()
    status = execute("status", PROFILE, tmp_path)
    assert status["state"] == "pending" and not status["confirmed"]
    db = install_d1(monkeypatch)
    assert execute("sync", request(tmp_path), tmp_path)["state"] == "synced"
    assert db.execute("SELECT mode FROM authority").fetchone()[0] == "ARCHIVE"


def test_recover_interruption_after_a_confirmed_day(booth: ServiceStore, tmp_path: Path,
                                                     monkeypatch: pytest.MonkeyPatch) -> None:
    install_d1(monkeypatch)
    end(booth, start(booth, "KU1"), close=True)
    assert execute("sync", request(tmp_path), tmp_path)["state"] == "synced"
    sid = start(booth, "KU1", day="2026-12-27")
    booth.append_passage(sid, "Aku", "I")
    booth.journal = LiveArchive(tmp_path, PROFILE, "next").journal
    booth.reconcile_interrupted("next")
    entry, = booth.journal.pending()
    service = json.loads(entry["payload"])["service"]
    assert service["sid"] == sid and service["held"] and service["interrupted"]
