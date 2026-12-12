"""The booth counts people waiting for captions without granting service access."""

import pytest
from fastapi.testclient import TestClient

import main
import models


@pytest.fixture
def booth(isolated_booth, monkeypatch, manager, session):
    main.store.booth_passphrase(session.admin_token)
    monkeypatch.setattr(main, "manager", manager)
    monkeypatch.setattr(main, "session_state", session)
    admin = TestClient(main.app)
    token = admin.post("/api/admin/login", json={"password": main.ADMIN_PASSWORD}).json()["access_token"]
    admin.headers["Authorization"] = f"Bearer {token}"
    return admin


def assert_listeners(booth, total, waiting):
    for path in ("/health", "/api/admin/service-status"):
        status = booth.get(path).json()
        assert (status["active_clients"], status["waiting_clients"]) == (total, waiting)


def test_waiting_requires_access_and_expires_without_affecting_attendance(booth, session, monkeypatch):
    now = 0
    monkeypatch.setattr(models, "monotonic", lambda: now)
    first, second = TestClient(main.app), TestClient(main.app)
    path = "/api/viewer/resolve"
    assert first.post(path, json={}).json()["phase"] == "auth"
    assert first.post(path, json={"passphrase": "wrong"}).status_code == 401
    assert_listeners(booth, 0, 0)

    for reader in (first, second):
        assert reader.post(path, json={"passphrase": session.admin_token}).json()["phase"] == "waiting"
    now += 10
    assert first.post(path, json={}).json()["phase"] == "waiting"
    assert_listeners(booth, 2, 2)
    now += 6
    assert_listeners(booth, 1, 1)
    with main.store.connection() as db:
        assert not db.execute("SELECT 1 FROM attendance").fetchone()

    assert booth.post("/api/admin/token", json={"new_token": "new access"}).status_code == 200
    assert_listeners(booth, 0, 0)
    assert first.post(path, json={}).json()["phase"] == "auth"
    assert_listeners(booth, 0, 0)


def test_waiting_to_live_counts_each_reader_once_across_tabs(booth, session):
    reader, other = TestClient(main.app), TestClient(main.app)
    path = "/api/viewer/resolve"
    for browser in (reader, other):
        assert browser.post(path, json={"passphrase": session.admin_token}).json()["phase"] == "waiting"
    sid = main.store.prepare_service("KU1", run_id=main.RUN_ID)["service_id"]
    main.store.start_service(sid, run_id=main.RUN_ID, action_id="start")
    assert reader.post(path, json={}).json()["phase"] == "live"
    assert_listeners(booth, 2, 2)

    def subscribe(socket):
        socket.send_json({"version": 2, "service_id": sid})
        assert socket.receive_json()["type"] == "snapshot"
        assert socket.receive_json()["type"] == "ready"

    with reader.websocket_connect("/ws/listen") as first:
        subscribe(first)
        assert_listeners(booth, 2, 1)
        with reader.websocket_connect("/ws/listen") as duplicate:
            subscribe(duplicate)
            assert_listeners(booth, 2, 1)
        assert_listeners(booth, 2, 1)
    assert_listeners(booth, 1, 1)

    main.store.begin_end(sid, action_id="end")
    main.store.end_service(sid, action_id="end")
    assert reader.post(path, json={}).json()["phase"] == "ended"
    assert other.post(path, json={}).json()["phase"] == "waiting"
    assert_listeners(booth, 1, 1)
