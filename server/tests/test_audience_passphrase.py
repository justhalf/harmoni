"""Audience access through booth starts, reader re-entry and the native settings helper."""

from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys

import pytest

from audience_access import AudiencePassphraseUnreadable
from service_store import DomainError, ServiceStore


def test_new_booth_uses_one_private_default_across_concurrent_starts(tmp_path):
    path = tmp_path / "harmoni.sqlite3"
    stores = [ServiceStore(path), ServiceStore(path)]
    with ThreadPoolExecutor(2) as pool:
        a, b = pool.map(lambda store: store.booth_passphrase(), stores)
    assert a == b and len(a) >= 8
    assert ServiceStore(tmp_path / "spare.sqlite3").booth_passphrase() != a
    assert ServiceStore(path).booth_passphrase("different initial value") == a
    if os.name != "nt":
        assert path.stat().st_mode & 0o077 == 0


def test_rotation_and_revocation_are_atomic_across_booth_restarts(tmp_path):
    path = tmp_path / "harmoni.sqlite3"
    store = ServiceStore(path)
    assert store.booth_passphrase("existing booth phrase") == "existing booth phrase"
    token = store.issue_reader(passphrase="existing booth phrase")
    store.set_booth_passphrase("existing booth phrase")
    assert store.resolve_reader(token)["phase"] == "waiting"
    with store.connection() as db:
        db.execute("CREATE TRIGGER disk_failure BEFORE UPDATE ON readers BEGIN SELECT RAISE(ABORT, 'failure'); END")
    with pytest.raises(sqlite3.IntegrityError):
        store.set_booth_passphrase("rolled back")
    assert ServiceStore(path).booth_passphrase() == "existing booth phrase"
    assert store.resolve_reader(token)["phase"] == "waiting"
    with store.connection() as db:
        db.execute("DROP TRIGGER disk_failure")
    store.set_booth_passphrase("next week")
    next_run = ServiceStore(path)
    assert next_run.booth_passphrase("existing booth phrase") == "next week"
    with pytest.raises(DomainError):
        next_run.issue_reader(passphrase="existing booth phrase")
    with pytest.raises(DomainError):
        next_run.resolve_reader(token)
    assert next_run.resolve_reader(next_run.issue_reader(token, passphrase="next week"))["phase"] == "waiting"


def native_settings(path: Path, action: str, value: str | None = None) -> dict[str, str]:
    root = Path(__file__).resolve().parents[2]
    helper = root / "deploy/windows/launcher/audio_setup.py"
    env = {**os.environ, "HARMONI_DATA_DIR": str(path), "PYTHONPATH": str(root / "server")}
    result = subprocess.run(
        [sys.executable, str(helper), action], check=True, env=env,
        input=json.dumps({"value": value}, ensure_ascii=False) if value is not None else "",
        capture_output=True, encoding="utf-8", timeout=10,
    )
    return json.loads(result.stdout)


def test_windows_settings_helper_and_dashboard_share_a_single_value(tmp_path):
    first = native_settings(tmp_path, "get-passphrase")
    store = ServiceStore(tmp_path / "harmoni.sqlite3")
    assert first == {"state": "ready", "passphrase": store.booth_passphrase()}
    store.set_booth_passphrase("dari dasbor")
    assert native_settings(tmp_path, "get-passphrase")["passphrase"] == "dari dasbor"
    assert native_settings(tmp_path, "set-passphrase", "Sukacita é")["passphrase"] == "Sukacita é"
    assert store.booth_passphrase() == "Sukacita é"
    if os.name == "nt":
        with store.connection() as db:
            saved = db.execute("SELECT passphrase FROM booth_audience_access").fetchone()[0]
            assert "Sukacita".encode() not in saved


def test_restored_unreadable_passphrase_requires_explicit_replacement(tmp_path):
    store = ServiceStore(tmp_path / "harmoni.sqlite3")
    store.booth_passphrase("old booth")
    service_id = store.prepare_service("KU1", run_id="restore-fixture")["service_id"]
    store.start_service(service_id, run_id="restore-fixture", action_id="start")
    token = store.issue_reader(passphrase="old booth")
    assert store.resolve_reader(token, service_id, join=True)["phase"] == "live"
    # An unreadable ciphertext reproduces the Windows restore state without a second DPAPI identity.
    with store.transaction() as db:
        db.execute("UPDATE booth_audience_access SET passphrase=?", (b"\xff\xfe",))

    with pytest.raises(AudiencePassphraseUnreadable):
        store.booth_passphrase()
    assert native_settings(tmp_path, "get-passphrase") == {"state": "unreadable"}
    assert native_settings(tmp_path, "set-passphrase", "accidental change") == {"state": "unreadable"}
    assert native_settings(tmp_path, "replace-unreadable-passphrase", "new booth") == {
        "state": "ready", "passphrase": "new booth",
    }
    with pytest.raises(DomainError):
        store.resolve_reader(token, service_id)
    updated_token = store.issue_reader(token, passphrase="new booth")
    assert store.resolve_reader(updated_token, service_id)["service"]["service_id"] == service_id
    assert native_settings(tmp_path, "replace-unreadable-passphrase", "stale recovery") == {"state": "changed"}
    assert store.booth_passphrase() == "new booth"


def test_real_app_keeps_the_dashboard_change_after_a_process_restart(tmp_path):
    root = Path(__file__).resolve().parents[2]
    env = {**os.environ, "HARMONI_DATA_DIR": str(tmp_path), "ADMIN_PASSWORD": "operator-fixture",
           "HARMONI_AUDIENCE_PASSPHRASE": "migration-fixture"}
    workflow = """
import sys
from fastapi.testclient import TestClient
from main import app

operator, reader = TestClient(app), TestClient(app)
login = operator.post('/api/admin/login', json={'password': 'operator-fixture'})
headers = {'Authorization': 'Bearer ' + login.json()['access_token']}
read = lambda: operator.get('/api/admin/token', headers=headers).json()['active_token']
join = lambda phrase: reader.post('/api/viewer/resolve', json={'passphrase': phrase})
if sys.argv[1] == 'rotate':
    assert read() == 'migration-fixture'
    assert join('migration-fixture').json()['phase'] == 'waiting'
    assert operator.post('/api/admin/token', headers=headers, json={'new_token': 'saved-weekly'}).is_success
    assert reader.post('/api/viewer/resolve', json={}).json()['phase'] == 'auth'
assert read() == 'saved-weekly'
assert join('migration-fixture').status_code == 401
assert join('saved-weekly').json()['phase'] == 'waiting'
assert reader.get('/api/admin/token').status_code == 401
"""
    for action in ("rotate", "restart"):
        subprocess.run([sys.executable, "-c", workflow, action], cwd=root / "server", env=env,
                       capture_output=True, text=True, check=True, timeout=30)
