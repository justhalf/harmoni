"""Regression coverage for the Soniox WebSocket authentication migration."""
import asyncio
import json
from collections.abc import AsyncIterator, Awaitable, Callable
from contextlib import asynccontextmanager, suppress

import pytest
from soniox import AsyncSonioxClient
from websockets.asyncio.server import ServerConnection, serve

from models import ActiveSession, ConnectionManager
import soniox_client


TEST_API_KEY = "test-soniox-key"


@asynccontextmanager
async def run_translation_with_fixture(
    monkeypatch: pytest.MonkeyPatch,
    session: ActiveSession,
    manager: ConnectionManager,
    handle_connection: Callable[[ServerConnection], Awaitable[None]],
    finish_requested: asyncio.Event | None = None,
    opening: bytes = b"",
) -> AsyncIterator[asyncio.Queue[bytes]]:
    session.soniox_activated = True
    audio_queue: asyncio.Queue[bytes] = asyncio.Queue()
    if opening:
        audio_queue.put_nowait(opening)

    async with serve(handle_connection, "127.0.0.1", 0) as server:
        assert server.sockets
        port = server.sockets[0].getsockname()[1]

        def connect_to_fixture(**options: str) -> AsyncSonioxClient:
            options["websocket_base_url"] = f"ws://127.0.0.1:{port}/transcribe-websocket"
            return AsyncSonioxClient(**options, trust_env=False)

        monkeypatch.setattr(soniox_client, "AsyncSonioxClient", connect_to_fixture)
        monkeypatch.setattr(soniox_client, "SONIOX_API_KEY", TEST_API_KEY)
        task = asyncio.create_task(
            soniox_client.soniox_translation_task(audio_queue, manager, session, finish_requested)
        )
        try:
            yield audio_queue
        finally:
            task.cancel()
            with suppress(asyncio.CancelledError):
                await task


@pytest.mark.asyncio
async def test_harmoni_sends_soniox_key_in_websocket_handshake(
    monkeypatch: pytest.MonkeyPatch,
    session: ActiveSession,
    manager: ConnectionManager,
) -> None:
    session.audio_device_framerate = 48000
    session.audio_device_channels = 2
    handshake: asyncio.Future[tuple[str | None, dict]] = (
        asyncio.get_running_loop().create_future()
    )

    async def receive_start(websocket: ServerConnection) -> None:
        assert websocket.request is not None
        authorization = websocket.request.headers.get("Authorization")
        settings = json.loads(await websocket.recv())
        handshake.set_result((authorization, settings))
        await websocket.wait_closed()

    async with run_translation_with_fixture(monkeypatch, session, manager, receive_start):
        authorization, settings = await asyncio.wait_for(handshake, timeout=5)

        assert authorization == f"Bearer {TEST_API_KEY}"
        assert "api_key" not in settings
        assert settings["model"] == "stt-rt-v6"
        assert settings["language_hints"] == ["id", "en"]
        assert settings["translation"] == {"type": "one_way", "target_language": "en"}
        assert settings["audio_format"] == "pcm_s16le"
        assert settings["sample_rate"] == 48000
        assert settings["num_channels"] == 2
        assert settings["enable_endpoint_detection"] is True


@pytest.mark.asyncio
async def test_clean_upstream_close_reports_reconnecting_while_audio_is_idle(
    monkeypatch: pytest.MonkeyPatch,
    session: ActiveSession,
    manager: ConnectionManager,
) -> None:
    broadcasts: asyncio.Queue[dict[str, object]] = asyncio.Queue()
    monkeypatch.setattr(manager, "broadcast", broadcasts.put)

    async def close_after_start(websocket: ServerConnection) -> None:
        await websocket.recv()
        await websocket.close(code=1000)

    async with run_translation_with_fixture(monkeypatch, session, manager, close_after_start):
        connected = await asyncio.wait_for(broadcasts.get(), timeout=5)
        reconnecting = await asyncio.wait_for(broadcasts.get(), timeout=5)

        assert connected["caption_state"] == "live"
        assert connected["soniox_connected"] is True
        assert reconnecting["caption_state"] == "reconnecting"
        assert reconnecting["soniox_activated"] is True
        assert reconnecting["soniox_connected"] is False


@pytest.mark.asyncio
async def test_finish_publishes_last_captions_without_reconnecting(
    monkeypatch: pytest.MonkeyPatch,
    session: ActiveSession,
    manager: ConnectionManager,
) -> None:
    broadcasts: asyncio.Queue[dict[str, object]] = asyncio.Queue()
    monkeypatch.setattr(manager, "broadcast", broadcasts.put)
    finish_requested = asyncio.Event()

    async def finish_connection(websocket: ServerConnection) -> None:
        await websocket.recv()
        assert await websocket.recv() == b"opening"
        assert await websocket.recv() == b"last frames"
        assert await websocket.recv() == ""
        await websocket.send(json.dumps({
            "finished": True,
            "tokens": [
                {"text": "Amin.", "is_final": True, "language": "id", "translation_status": "original"},
                {"text": "Amen.", "is_final": True, "language": "en", "translation_status": "translation"},
            ],
        }))

    async with run_translation_with_fixture(monkeypatch, session, manager, finish_connection, finish_requested, b"opening") as queue:
        connected = await asyncio.wait_for(broadcasts.get(), timeout=2)
        assert connected["caption_state"] == "live"
        queue.put_nowait(b"last frames")
        finish_requested.set()
        final = await asyncio.wait_for(broadcasts.get(), timeout=2)
        assert final["finished"] is True
        assert final["tokens"][1]["text"] == "Amen."
        assert broadcasts.empty()
