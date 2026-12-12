"""Regression coverage for the Soniox WebSocket authentication migration."""
import asyncio
import json
import time
from collections.abc import AsyncIterator, Awaitable, Callable
from contextlib import asynccontextmanager, suppress
from unittest.mock import Mock

import pytest
from soniox import AsyncSonioxClient
from soniox.realtime.async_stt import AsyncRealtimeSTTSession
from websockets.asyncio.server import ServerConnection, serve

from audio_buffer import LIVE_AUDIO_MAX_CHUNKS, LiveAudioBuffer
from audio_timeline import CapturedChunk
from live_passages import LivePassages
from models import ActiveSession, ConnectionManager
import soniox_client


TEST_API_KEY = "test-soniox-key"


@pytest.mark.parametrize("region, domain", [
    (None, "jp.soniox.com"), ("jp", "jp.soniox.com"), ("eu", "eu.soniox.com"),
    ("us", "soniox.com"), ("in", "in.soniox.com"),
])
def test_region_uses_paired_soniox_endpoints(
    monkeypatch: pytest.MonkeyPatch, region: str | None, domain: str,
) -> None:
    if region is None:
        monkeypatch.delenv("SONIOX_REGION", raising=False)
    else:
        monkeypatch.setenv("SONIOX_REGION", region)
    client = Mock()
    monkeypatch.setattr(soniox_client, "AsyncSonioxClient", client)
    monkeypatch.setattr(soniox_client, "SONIOX_API_KEY", TEST_API_KEY)
    soniox_client._make_soniox_client()
    client.assert_called_once_with(
        api_key=TEST_API_KEY,
        api_base_url=f"https://api.{domain}/v1",
        websocket_base_url=f"wss://stt-rt.{domain}/transcribe-websocket",
    )


def test_unknown_region_fails_before_building_client(monkeypatch: pytest.MonkeyPatch) -> None:
    client = Mock()
    monkeypatch.setattr(soniox_client, "AsyncSonioxClient", client)
    monkeypatch.setenv("SONIOX_REGION", "jp.example.invalid")
    with pytest.raises(ValueError, match="region"):
        soniox_client._make_soniox_client()
    client.assert_not_called()


@asynccontextmanager
async def run_translation_with_fixture(
    monkeypatch: pytest.MonkeyPatch,
    session: ActiveSession,
    manager: ConnectionManager,
    handle_connection: Callable[[ServerConnection], Awaitable[None]],
    finish_requested: asyncio.Event | None = None,
    opening: bytes = b"",
    audio_queue: LiveAudioBuffer | None = None,
) -> AsyncIterator[asyncio.Queue]:
    session.soniox_activated = True
    audio_queue = audio_queue if audio_queue is not None else asyncio.Queue()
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


async def test_idle_soniox_sends_keepalive_json_resumes_audio_then_finishes(
    monkeypatch: pytest.MonkeyPatch, session: ActiveSession, manager: ConnectionManager,
) -> None:
    monkeypatch.setattr(soniox_client, "KEEPALIVE_SECONDS", 0.02)
    finish_requested = asyncio.Event()
    stood_idle = asyncio.Event()
    messages: asyncio.Queue[dict] = asyncio.Queue()
    monkeypatch.setattr(manager, "broadcast", messages.put)
    silence = b"\x00\x00" * 32
    speech = b"\x01\x00" * 32

    async def provider(websocket: ServerConnection) -> None:
        await websocket.recv()  # Session configuration
        for _ in range(3):
            assert json.loads(await websocket.recv()) == {"type": "keepalive"}
        stood_idle.set()
        assert await websocket.recv() == silence
        assert await websocket.recv() == speech
        assert await websocket.recv() == ""
        await websocket.send(json.dumps({"finished": True, "tokens": []}))

    async with run_translation_with_fixture(monkeypatch, session, manager, provider, finish_requested) as queue:
        assert (await asyncio.wait_for(messages.get(), 1))["caption_state"] == "live"
        await asyncio.wait_for(stood_idle.wait(), 1)
        queue.put_nowait(silence)
        queue.put_nowait(speech)
        finish_requested.set()
        assert (await asyncio.wait_for(messages.get(), 1))["finished"]
        assert messages.empty()


async def test_prolonged_backlog_only_sends_fresh_audio_and_marks_exact_passage(
    monkeypatch: pytest.MonkeyPatch, session: ActiveSession, manager: ConnectionManager,
    caplog: pytest.LogCaptureFixture,
) -> None:
    messages: asyncio.Queue[dict] = asyncio.Queue()
    monkeypatch.setattr(manager, "broadcast", messages.put)
    buffer = LiveAudioBuffer()
    finish_requested = asyncio.Event()
    session.audio_device_framerate = 1000
    now = time.monotonic()
    for position in range(84_375):  # 90 minutes of 1024-frame packets at 16 kHz
        buffer.offer(b"\x00\x00", now - 2.0)
    assert buffer.qsize() == LIVE_AUDIO_MAX_CHUNKS
    latest = CapturedChunk(b"\x01\x00" * 100, "real-segment", 950, 1000, 1, 6000)
    buffer.offer(latest, now)

    async def provider(websocket: ServerConnection) -> None:
        await websocket.recv()
        assert await websocket.recv() == bytes(latest)
        await websocket.send(json.dumps({"tokens": [
            {"text": "Amin.", "is_final": True, "language": "id", "translation_status": "original",
             "start_ms": 5, "end_ms": 90},
            {"text": "Amen.", "is_final": True, "language": "en", "translation_status": "translation"},
            {"text": "<end>", "is_final": True},
        ]}))
        assert await websocket.recv() == ""
        await websocket.send(json.dumps({"finished": True, "tokens": []}))

    async with run_translation_with_fixture(monkeypatch, session, manager, provider, finish_requested,
                                            audio_queue=buffer):
        assert (await asyncio.wait_for(messages.get(), 1))["caption_state"] == "live"
        payload = await asyncio.wait_for(messages.get(), 1)
        passage, = LivePassages().observe(payload)
        assert passage.id_text == "Amin."
        assert passage.en_text == "Amen."
        assert passage.gap is True
        assert (passage.start_ms, passage.end_ms) == (6005, 6090)
        assert passage.audio_ranges == [{"segment_id": "real-segment", "start_frame": 955, "end_frame": 1040}]
        assert "84375 delayed audio chunks" in caplog.text
        finish_requested.set()
        assert (await asyncio.wait_for(messages.get(), 1))["finished"]
        await asyncio.wait_for(buffer.join(), 1)


async def test_stalled_provider_send_reconnects_and_accepts_new_audio(
    monkeypatch: pytest.MonkeyPatch, session: ActiveSession, manager: ConnectionManager,
) -> None:
    monkeypatch.setattr(soniox_client, "SEND_TIMEOUT_SECONDS", 0.035)
    monkeypatch.setattr(soniox_client, "RETRY_DELAY_SECONDS", 0.015)
    original_send = AsyncRealtimeSTTSession.send_byte_chunk
    messages: asyncio.Queue[dict] = asyncio.Queue()
    new_audio = asyncio.Event()
    finish_requested = asyncio.Event()
    connections = 0
    monkeypatch.setattr(manager, "broadcast", messages.put)

    async def stalled_send(stream: AsyncRealtimeSTTSession, chunk: bytes) -> None:
        if chunk == b"stalled":
            await asyncio.Event().wait()
        await original_send(stream, chunk)

    monkeypatch.setattr(AsyncRealtimeSTTSession, "send_byte_chunk", stalled_send)

    async def provider(websocket: ServerConnection) -> None:
        nonlocal connections
        connections += 1
        await websocket.recv()
        if connections == 1:
            await websocket.wait_closed()
            return
        assert await websocket.recv() == b"fresh"
        new_audio.set()
        assert await websocket.recv() == ""
        await websocket.send(json.dumps({"finished": True, "tokens": []}))

    async with run_translation_with_fixture(monkeypatch, session, manager, provider, finish_requested, b"stalled") as queue:
        assert (await asyncio.wait_for(messages.get(), 1))["caption_state"] == "live"
        assert (await asyncio.wait_for(messages.get(), 1))["caption_state"] == "reconnecting"
        queue.put_nowait(b"fresh")
        assert (await asyncio.wait_for(messages.get(), 1))["caption_state"] == "live"
        await asyncio.wait_for(new_audio.wait(), 1)
        finish_requested.set()
        assert (await asyncio.wait_for(messages.get(), 1))["finished"]
        assert connections == 2
