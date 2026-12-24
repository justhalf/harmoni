"""Unit tests for main.py — FastAPI endpoint behavior."""
import pytest
import pytest_asyncio
from pathlib import Path
from unittest.mock import patch, AsyncMock
import asyncio
import os
import subprocess
import sys

# Ensure ADMIN_PASSWORD is set before importing main
os.environ["ADMIN_PASSWORD"] = "test-admin-password"

sys.path.insert(0, os.path.join(os.path.dirname(__file__), '..'))

from fastapi.testclient import TestClient
from httpx import AsyncClient, ASGITransport
from starlette.websockets import WebSocketDisconnect
from main import app, session_state, manager


def test_dotenv_cannot_enable_live_archive(tmp_path):
    # Inject a fake dotenv reader so this test never opens local settings.
    code = """
import os
import sys
import dotenv

def fake_settings():
    os.environ['HARMONI_D1_PROFILE'] = '{"source":"dotenv"}'

dotenv.load_dotenv = fake_settings
sys.path.insert(0, sys.argv[1])
import main

assert main.archive_profile is None
assert "HARMONI_D1_PROFILE" not in os.environ
"""
    env = {**os.environ, "HARMONI_DATA_DIR": str(tmp_path), "HARMONI_LOCAL_TOKEN": "controller-fixture"}
    subprocess.run([sys.executable, "-I", "-B", "-c", code, str(Path(__file__).resolve().parents[1])],
                   env=env, check=True, timeout=30)


@pytest.fixture(autouse=True)
def reset_session_state():
    """Reset global session state before each test to prevent leakage."""
    session_state.admin_token = "blue-ocean-42"
    session_state.soniox_activated = False
    session_state.soniox_connected = False
    session_state.soniox_reconnecting = False
    session_state.current_session_name = None
    session_state.current_service_id = None
    session_state.session_start_ts = 0.0
    session_state.audio_device_index = None
    session_state.audio_device_channels = 1
    session_state.stop_audio_ingest = False
    yield


@pytest_asyncio.fixture
async def admin_token(client):
    response = await client.post("/api/admin/login", json={"password": "test-admin-password"})
    return response.json()["access_token"]


@pytest_asyncio.fixture
async def client():
    """Async HTTP client for testing FastAPI endpoints."""
    transport = ASGITransport(app=app)
    async with AsyncClient(transport=transport, base_url="http://testserver") as c:
        yield c


# ============================================================
# POST /api/admin/login
# ============================================================

class TestAdminLogin:
    """Tests for admin authentication endpoint."""

    @pytest.mark.asyncio
    async def test_valid_password_returns_session_tokens(self, client):
        """A correct admin password should return an access and refresh token pair."""
        res = await client.post("/api/admin/login", json={"password": "test-admin-password"})
        assert res.status_code == 200
        data = res.json()
        assert "access_token" in data
        assert "refresh_token" in data
        assert len(data["access_token"]) > 0
        assert len(data["refresh_token"]) > 0

    @pytest.mark.asyncio
    async def test_invalid_password_returns_401(self, client):
        """An incorrect admin password should return 401."""
        res = await client.post("/api/admin/login", json={"password": "wrong-password"})
        assert res.status_code == 401

    @pytest.mark.asyncio
    async def test_empty_password_returns_401(self, client):
        """An empty password should return 401."""
        res = await client.post("/api/admin/login", json={"password": ""})
        assert res.status_code == 401

    @pytest.mark.asyncio
    async def test_multiple_logins_create_separate_tokens(self, client):
        """Each login should create uniquely signed session tokens."""
        res1 = await client.post("/api/admin/login", json={"password": "test-admin-password"})
        res2 = await client.post("/api/admin/login", json={"password": "test-admin-password"})
        token1 = res1.json()["access_token"]
        token2 = res2.json()["access_token"]
        assert token1 != token2


# ============================================================
# GET /health
# ============================================================

class TestHealth:
    """Tests for the public health check endpoint."""

    @pytest.mark.asyncio
    async def test_health_returns_status(self, client):
        """Health endpoint should return a structured status response."""
        res = await client.get("/health")
        assert res.status_code == 200
        data = res.json()
        assert "status" in data
        assert data["status"] == "online"
        assert "soniox_connected" in data
        assert "soniox_activated" in data
        assert "active_clients" in data
        assert "active_admins" in data

    @pytest.mark.asyncio
    async def test_health_reflects_soniox_state(self, client):
        """Health should reflect current soniox_activated state."""
        session_state.soniox_activated = True
        session_state.soniox_connected = True
        res = await client.get("/health")
        data = res.json()
        assert data["soniox_activated"] is True
        assert data["soniox_connected"] is True
        assert data["caption_state"] == "live"


class TestViewerTransport:
    @pytest.mark.asyncio
    async def test_direct_token_check_is_unavailable(self, client) -> None:
        response = await client.post("/api/verify-token", json={"token": session_state.admin_token})
        assert response.status_code == 404

    def test_passphrase_cannot_open_caption_history(self, monkeypatch, manager) -> None:
        """An idle or interrupted booth must never replay raw captions to a Viewer."""
        monkeypatch.setattr("main.manager", manager)
        assert session_state.current_service_id is None
        booth = TestClient(app)
        for path in ("/ws/listen", "/ws/admin/captions"):
            with booth.websocket_connect(path) as socket:
                socket.send_json({"token": session_state.admin_token, "caption_history": True})
                with pytest.raises(WebSocketDisconnect) as closed:
                    socket.receive_json()
                assert closed.value.code == 1008
        assert manager.listener_counts()["active_clients"] == 0
        assert not manager.admin_connections


# ============================================================
# GET /api/admin/token (requires admin auth)
# ============================================================

class TestGetToken:
    """Tests for the admin passphrase retrieval endpoint."""

    @pytest.mark.asyncio
    async def test_get_token_authenticated(self, client, admin_token):
        """Authenticated request should return the active passphrase."""
        res = await client.get(
            "/api/admin/token",
            headers={"Authorization": f"Bearer {admin_token}"}
        )
        assert res.status_code == 200
        assert res.json()["active_token"] == "blue-ocean-42"

    @pytest.mark.asyncio
    async def test_get_token_unauthenticated(self, client):
        """Request without auth should return 401."""
        res = await client.get("/api/admin/token")
        assert res.status_code == 401

    @pytest.mark.asyncio
    async def test_get_token_invalid_session(self, client):
        """Request with an invalid session token should return 401."""
        res = await client.get(
            "/api/admin/token",
            headers={"Authorization": "Bearer invalid-token"}
        )
        assert res.status_code == 401


# ============================================================
# POST /api/admin/token (requires admin auth)
# ============================================================

class TestUpdateToken:
    """Tests for updating the public passphrase."""

    @pytest.mark.asyncio
    async def test_update_token(self, client, admin_token):
        """Updating the passphrase should change admin_token and return success."""
        res = await client.post(
            "/api/admin/token",
            headers={"Authorization": f"Bearer {admin_token}"},
            json={"new_token": "new-passphrase-99"}
        )
        assert res.status_code == 200
        assert res.json()["status"] == "success"
        assert session_state.admin_token == "new-passphrase-99"

    @pytest.mark.asyncio
    async def test_update_token_kicks_clients(self, client, admin_token):
        """A revoked reader must stop reconnecting and return to the passphrase prompt."""
        reader = AsyncMock()
        manager.connect_reader(reader, "old-access")
        res = await client.post(
            "/api/admin/token",
            headers={"Authorization": f"Bearer {admin_token}"},
            json={"new_token": "rotated-token-77"}
        )
        assert res.status_code == 200
        reader.close.assert_awaited_once_with(code=1008, reason="Audience passphrase changed.")
        assert manager.listener_counts()["active_clients"] == 0

    @pytest.mark.asyncio
    async def test_update_token_requires_auth(self, client):
        """Updating the passphrase without admin auth should return 401."""
        res = await client.post(
            "/api/admin/token",
            json={"new_token": "sneaky-token"}
        )
        assert res.status_code == 401


# ============================================================
# verify_admin dependency edge cases
# ============================================================

class TestVerifyAdmin:
    """Tests for the verify_admin dependency that guards admin endpoints."""

    @pytest.mark.asyncio
    async def test_missing_bearer_prefix(self, client):
        """Authorization header without 'Bearer ' prefix should return 401."""
        res = await client.get(
            "/api/admin/token",
            headers={"Authorization": "NotBearer some-token"}
        )
        assert res.status_code == 401

    @pytest.mark.asyncio
    async def test_empty_authorization_header(self, client):
        """Empty Authorization header should return 401."""
        res = await client.get(
            "/api/admin/token",
            headers={"Authorization": ""}
        )
        assert res.status_code == 401


# ============================================================
# POST /api/admin/session/toggle (requires admin auth)
# ============================================================

class TestSessionToggle:
    """Tests for starting/stopping the Soniox translation session task."""

    @pytest.mark.asyncio
    async def test_session_is_bound_to_a_confirmed_service(self, isolated_booth, client, admin_token, monkeypatch):
        headers = {"Authorization": f"Bearer {admin_token}"}
        monkeypatch.setattr(app.state, "hosting_draining", False, raising=False)
        monkeypatch.setattr(app.state, "audio_queue_a", asyncio.Queue(), raising=False)
        monkeypatch.setattr(app.state, "soniox_task", None, raising=False)
        status = (await client.get("/api/admin/service-status", headers=headers)).json()
        service = (await client.post("/api/admin/services", headers=headers, json={"name": "KU1"})).json()
        start = {"active": True, "service_id": service["service_id"], "run_id": status["run_id"],
                 "expected_sequence": status["sequence"], "action_id": "start"}
        route = "/api/admin/session/toggle"

        async def provider(*args):
            await asyncio.Event().wait()

        with patch("main.soniox_translation_task", new=provider):
            response = await client.post(route, headers=headers, json=start)
            assert response.status_code == 200
            assert response.json()["status"] == "started"
            assert session_state.current_service_id == service["service_id"]
            assert session_state.current_session_name == "KU1"
            assert session_state.caption_status().caption_state == "starting"
            started_at = session_state.session_start_ts
            task = app.state.soniox_task

            end = {**start, "active": False, "expected_sequence": response.json()["sequence"], "action_id": "end"}
            stopped = await client.post(route, headers=headers, json=end)
            assert stopped.json()["status"] == "stopped"
            assert task.cancelled()
            assert session_state.caption_status().caption_state == "ended"
            assert session_state.caption_status().session_started_at == started_at
            assert (await client.post(route, headers=headers, json=start)).json()["status"] == "no_change"
            assert not session_state.soniox_activated

    @pytest.mark.asyncio
    @pytest.mark.parametrize("command", [{"active": True, "session_name": "KU1"}, {"active": False}])
    async def test_missing_service_cannot_control_capture(self, client, admin_token, command):
        with patch("main.soniox_translation_task") as provider:
            response = await client.post("/api/admin/session/toggle",
                                         headers={"Authorization": f"Bearer {admin_token}"}, json=command)
        assert response.status_code == 422
        provider.assert_not_called()
        assert not session_state.soniox_activated


# ============================================================
# POST /api/admin/audio-device (requires admin auth)
# ============================================================

class TestUpdateAudioDevice:
    """Tests for changing the active audio input device."""

    @pytest.mark.asyncio
    async def test_update_audio_device_stops_and_starts_ingest_task(self, client, admin_token):
        """Updating device should signal cooperative shutdown and restart ingest task."""
        async def existing_ingest() -> None:
            assert session_state.stop_audio_ingest is True

        app.state.audio_ingest_task = asyncio.create_task(existing_ingest())
        app.state.soniox_task = None
        app.state.audio_queue_a = asyncio.Queue(maxsize=1)
        app.state.audio_queue_b = asyncio.Queue(maxsize=1)
        session_state.audio_device_index = None

        with patch("main.audio_ingest_task", new_callable=AsyncMock) as mock_task_func:
            with patch("main.pyaudio.PyAudio") as audio_interface:
                audio_interface.return_value.get_device_info_by_index.return_value = {"maxInputChannels": 1}
                res = await client.post(
                    "/api/admin/audio-device",
                    headers={"Authorization": f"Bearer {admin_token}"},
                    json={"device_index": 2}
                )
                await app.state.audio_ingest_task

        assert res.status_code == 200
        assert res.json()["status"] == "success"
        
        # Verify cooperative shutdown flow
        assert session_state.stop_audio_ingest is False # should be reset to False
        # A new task should have been created
        mock_task_func.assert_awaited_once()
    
    @pytest.mark.asyncio
    async def test_update_audio_device_restarts_soniox_task_if_active(self, client, admin_token):
        """Updating device must restart Soniox task to propagate new num_channels."""
        app.state.audio_ingest_task = None
        soniox_task = asyncio.create_task(asyncio.Event().wait())
        app.state.soniox_task = soniox_task
        session_state.soniox_activated = True
        app.state.audio_queue_a = asyncio.Queue(maxsize=1)
        app.state.audio_queue_b = asyncio.Queue(maxsize=1)

        with (
            patch("main.audio_ingest_task", new_callable=AsyncMock) as new_ingest,
            patch("main.soniox_translation_task", new_callable=AsyncMock) as new_translation,
            patch("main.pyaudio.PyAudio") as pyaudio_factory,
        ):
            pyaudio_factory.return_value.get_device_info_by_index.return_value = {"maxInputChannels": 2}
            res = await client.post(
                "/api/admin/audio-device",
                headers={"Authorization": f"Bearer {admin_token}"},
                json={"device_index": 3}
            )
            await asyncio.gather(app.state.audio_ingest_task, app.state.soniox_task)

        assert res.status_code == 200
        assert session_state.audio_device_channels == 2
        assert soniox_task.cancelled()
        assert session_state.caption_status().caption_state == "reconnecting"
        new_ingest.assert_awaited_once()
        new_translation.assert_awaited_once()

    @pytest.mark.asyncio
    async def test_unavailable_sample_leaves_current_service_connected(self, client, admin_token):
        task = asyncio.create_task(asyncio.Event().wait())
        app.state.soniox_task = task
        session_state.soniox_activated = True
        session_state.soniox_connected = True
        session_state.audio_device_index = 3
        try:
            response = await client.post(
                "/api/admin/audio-device",
                headers={"Authorization": f"Bearer {admin_token}"},
                json={"device_index": "file:unavailable-audio-sample.wav"},
            )
            assert response.status_code == 400
            assert app.state.soniox_task is task and not task.done()
            assert session_state.soniox_connected is True
            assert session_state.audio_device_index == 3
        finally:
            task.cancel()
            await asyncio.gather(task, return_exceptions=True)
            app.state.soniox_task = None
