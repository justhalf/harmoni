"""Unit tests for models.py — ActiveSession and ConnectionManager."""
import asyncio
from unittest.mock import AsyncMock

import pytest

import models
from models import ActiveSession


class TestActiveSession:
    """Tests for ActiveSession default values and behavior."""

    def test_no_shipped_audience_passphrase(self):
        """The booth must configure its own audience passphrase."""
        session = ActiveSession()
        assert session.admin_token == ""

    def test_default_soniox_state(self):
        """Soniox should be inactive and disconnected by default."""
        session = ActiveSession()
        assert session.soniox_activated is False
        assert session.soniox_connected is False

    def test_default_audio_config(self):
        """Audio defaults to system device (None), 1 channel, no shutdown signal."""
        session = ActiveSession()
        assert session.audio_device_index is None
        assert session.audio_device_channels == 1
        assert session.stop_audio_ingest is False


        """audio_last_received_ts should default to 0.0 (no audio received yet)."""
        session = ActiveSession()
        assert session.audio_last_received_ts == 0.0


class TestConnectionManager:
    """Tests for ConnectionManager WebSocket pool management."""

    def test_connect_client(self, manager, mock_websocket) -> None:
        manager.connect_reader(mock_websocket, "first")
        assert manager.listener_counts() == {"active_clients": 1, "waiting_clients": 0}
        assert mock_websocket not in manager.admin_connections

    @pytest.mark.asyncio
    async def test_connect_admin(self, manager, mock_websocket, session) -> None:
        await manager.connect_admin_captions(mock_websocket, session)
        assert mock_websocket in manager.admin_connections
        assert manager.listener_counts()["active_clients"] == 0

    def test_disconnect_client(self, manager, mock_websocket) -> None:
        manager.connect_reader(mock_websocket, "first")
        manager.disconnect_reader(mock_websocket)
        assert manager.listener_counts()["active_clients"] == 0

    @pytest.mark.asyncio
    async def test_disconnect_admin(self, manager, mock_websocket, session) -> None:
        await manager.connect_admin_captions(mock_websocket, session)
        await manager.disconnect_admin_captions(mock_websocket)
        assert mock_websocket not in manager.admin_connections

    @pytest.mark.asyncio
    async def test_disconnect_nonexistent_is_safe(self, manager, mock_websocket) -> None:
        manager.disconnect_reader(mock_websocket)
        await manager.disconnect_admin_captions(mock_websocket)

    @pytest.mark.asyncio
    async def test_raw_captions_reach_only_admins(self, manager, session) -> None:
        reader = AsyncMock()
        admin = AsyncMock()
        manager.connect_reader(reader, "first")
        await manager.connect_admin_captions(admin, session)
        admin.send_json.reset_mock()

        message = {"tokens": [{"text": "Admin only", "is_final": True}]}
        await manager.broadcast(message)

        reader.send_json.assert_not_awaited()
        admin.send_json.assert_awaited_once_with(message)

    @pytest.mark.asyncio
    async def test_broadcast_cleans_dead_connections(self, manager, session) -> None:
        alive_ws = AsyncMock()
        dead_ws = AsyncMock()
        await manager.connect_admin_captions(alive_ws, session)
        await manager.connect_admin_captions(dead_ws, session)
        dead_ws.send_json.side_effect = ConnectionError("Connection closed")

        await manager.broadcast({"test": True})

        assert alive_ws in manager.admin_connections
        assert dead_ws not in manager.admin_connections

    @pytest.mark.asyncio
    async def test_slow_browser_receives_reconnect_without_blocking_healthy_delivery(
        self, manager, monkeypatch, session,
    ) -> None:
        monkeypatch.setattr(models, "BROWSER_SEND_TIMEOUT_SECONDS", 0.05)
        healthy_delivered = asyncio.Event()
        healthy = AsyncMock()
        slow = AsyncMock()
        await manager.connect_admin_captions(healthy, session)
        await manager.connect_admin_captions(slow, session)
        healthy.send_json.reset_mock()

        async def slow_send(_message):
            await asyncio.Event().wait()

        async def healthy_send(_message):
            healthy_delivered.set()

        slow.send_json.side_effect = slow_send
        healthy.send_json.side_effect = healthy_send
        first, second = {"type": "fixture", "event": 1}, {"type": "fixture", "event": 2}
        delivery = asyncio.create_task(manager.broadcast(first))
        await asyncio.wait_for(healthy_delivered.wait(), 1)
        assert not delivery.done()
        await asyncio.wait_for(delivery, 1)
        await manager.broadcast(second)

        assert slow not in manager.admin_connections
        assert [call.args[0] for call in healthy.send_json.await_args_list] == [first, second]
        assert slow.close.await_args.kwargs["code"] == 1013

    @pytest.mark.asyncio
    async def test_revoke_readers_clears_live_and_waiting_only(self, manager, session) -> None:
        first, duplicate, admin = AsyncMock(), AsyncMock(), AsyncMock()
        manager.connect_reader(first, "first")
        manager.connect_reader(duplicate, "first")
        manager.reader_resolved("second", "waiting")
        await manager.connect_admin_captions(admin, session)
        assert manager.listener_counts() == {"active_clients": 2, "waiting_clients": 1}

        assert set(manager.revoke_readers()) == {first, duplicate}
        assert manager.listener_counts() == {"active_clients": 0, "waiting_clients": 0}
        admin.close.assert_not_awaited()
        assert admin in manager.admin_connections

    @pytest.mark.asyncio
    async def test_connect_viz(self, manager, mock_websocket):
        """connect_viz should add to admin_viz_connections."""
        await manager.connect_viz(mock_websocket)
        assert mock_websocket in manager.admin_viz_connections

    @pytest.mark.asyncio
    async def test_disconnect_viz(self, manager, mock_websocket):
        """disconnect_viz should remove from admin_viz_connections."""
        await manager.connect_viz(mock_websocket)
        manager.disconnect_viz(mock_websocket)
        assert mock_websocket not in manager.admin_viz_connections

    @pytest.mark.asyncio
    async def test_broadcast_audio_sends_bytes(self, manager):
        """broadcast_audio should send bytes to all viz connections."""
        viz_ws = AsyncMock()
        await manager.connect_viz(viz_ws)

        chunk = b'\x00\x01\x02\x03'
        await manager.broadcast_audio(chunk)

        viz_ws.send_bytes.assert_called_once_with(chunk)

    @pytest.mark.asyncio
    async def test_broadcast_audio_cleans_dead_viz(self, manager):
        """Dead viz connections should be removed after broadcast_audio."""
        alive_viz = AsyncMock()
        dead_viz = AsyncMock()
        dead_viz.send_bytes.side_effect = Exception("Broken pipe")

        await manager.connect_viz(alive_viz)
        await manager.connect_viz(dead_viz)

        await manager.broadcast_audio(b'\x00')

        assert alive_viz in manager.admin_viz_connections
        assert dead_viz not in manager.admin_viz_connections
