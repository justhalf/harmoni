"""Exercise the private rehearsal with Harmoni and the SDK's actual WebSockets."""

import asyncio
import json
from collections.abc import Iterator
from dataclasses import dataclass, field
from pathlib import Path
import time
import wave

from fastapi.testclient import TestClient
import pytest
from soniox import AsyncSonioxClient
from starlette.websockets import WebSocketDisconnect
from websockets.asyncio.server import Server, ServerConnection, serve

import audio_samples
import main
from models import ActiveSession, ConnectionManager
import soniox_client


@pytest.fixture
def rehearsal_client(monkeypatch: pytest.MonkeyPatch, isolated_booth: None) -> Iterator[TestClient]:
    monkeypatch.setattr(main, "session_state", ActiveSession(audio_device_index=-1, admin_token="test-audience-passphrase"))
    monkeypatch.setattr(main, "manager", ConnectionManager())

    async def wait_for_initial_cutoff_check() -> None:
        # Startup checks the service day under this lock. Rehearsals correctly
        # reject a request made while that check is still in progress.
        async with main.service_controls_lock:
            pass

    with TestClient(main.app) as client:
        client.portal.call(wait_for_initial_cutoff_check)
        yield client


@dataclass
class UpstreamRun:
    chunks: list[bytes] = field(default_factory=list)
    sent_final: bool = False


@pytest.fixture
def upstream_runs(monkeypatch: pytest.MonkeyPatch, rehearsal_client: TestClient) -> Iterator[list[UpstreamRun]]:
    runs: list[UpstreamRun] = []

    async def receive_sample(websocket: ServerConnection) -> None:
        assert websocket.request is not None
        assert websocket.request.headers["Authorization"] == "Bearer local-test-key"
        configuration = json.loads(await websocket.recv())
        assert configuration["audio_format"] == "pcm_s16le"
        assert configuration["sample_rate"] == 16000
        assert configuration["num_channels"] == 1
        assert configuration["translation"]["target_language"] == "en"

        run = UpstreamRun()
        runs.append(run)
        async for frame in websocket:
            if frame == "":
                run.sent_final = True
                await websocket.send(json.dumps({"finished": True, "tokens": [
                    {"text": "Private sample caption", "is_final": True, "language": "en"},
                ]}))
                return
            assert isinstance(frame, bytes)
            run.chunks.append(frame)

    async def start_provider() -> Server:
        return await serve(receive_sample, "127.0.0.1", 0)

    provider = rehearsal_client.portal.call(start_provider)
    assert provider.sockets
    provider_port = provider.sockets[0].getsockname()[1]

    def connect_to_provider(**options: str) -> AsyncSonioxClient:
        options["websocket_base_url"] = f"ws://127.0.0.1:{provider_port}/transcribe-websocket"
        return AsyncSonioxClient(**options, trust_env=False)

    monkeypatch.setattr(soniox_client, "AsyncSonioxClient", connect_to_provider)
    try:
        yield runs
    finally:
        async def stop_provider() -> None:
            provider.close()
            await provider.wait_closed()

        rehearsal_client.portal.call(stop_provider)


def write_sample(monkeypatch: pytest.MonkeyPatch, directory: Path, *, frames: int = 2200) -> bytes:
    monkeypatch.setattr(audio_samples, "AUDIO_SAMPLES_DIR", directory)
    contents = b"\x11\x00" * 1024 + b"\x22\x00" * (frames - 1024)
    with wave.open(str(directory / "test sermon.wav"), "wb") as audio:
        audio.setnchannels(1)
        audio.setsampwidth(2)
        audio.setframerate(16000)
        audio.writeframes(contents)
    return contents


def get_access_token(client: TestClient) -> str:
    response = client.post("/api/admin/login", json={"password": main.ADMIN_PASSWORD})
    assert response.status_code == 200
    return response.json()["access_token"]


def file_request(token: str, sample: str = "test sermon.wav") -> dict:
    return {"access_token": token, "source": {"type": "file", "sample_id": sample}}


def next_caption(socket) -> dict:
    message = socket.receive_json()
    while message.get("type") == "meter":
        message = socket.receive_json()
    return message


def test_public_passphrase_cannot_open_rehearsal(rehearsal_client: TestClient) -> None:
    with rehearsal_client.websocket_connect("/ws/admin/rehearsal") as socket:
        socket.send_json(file_request(main.session_state.admin_token))
        with pytest.raises(WebSocketDisconnect) as disconnect:
            socket.receive_json()
        assert disconnect.value.code == 1008


def test_rehearsal_runs_from_first_audio_frame_without_publishing_to_listeners(
    monkeypatch: pytest.MonkeyPatch,
    tmp_path: Path,
    rehearsal_client: TestClient,
    upstream_runs: list[UpstreamRun],
) -> None:
    contents = write_sample(monkeypatch, tmp_path)
    token = get_access_token(rehearsal_client)
    before = main.session_state.model_dump()

    with rehearsal_client.websocket_connect("/ws/admin/captions") as captions:
        captions.send_json({"token": token})
        assert captions.receive_json()["caption_state"] == "standby"
        assert captions.receive_json()["tokens"] == []
        for _ in range(2):
            with rehearsal_client.websocket_connect("/ws/admin/rehearsal") as socket:
                socket.send_json(file_request(token))
                assert socket.receive_json()["caption_state"] == "starting"
                assert socket.receive_json()["caption_state"] == "live"
                assert next_caption(socket)["tokens"][0]["text"] == "Private sample caption"
                assert socket.receive_json()["caption_state"] == "ended"
                with pytest.raises(WebSocketDisconnect) as disconnect:
                    socket.receive_json()
                assert disconnect.value.code == 1000

        public_caption = {"tokens": [{"text": "Public caption", "is_final": True}]}
        rehearsal_client.portal.call(main.manager.broadcast, public_caption)
        assert captions.receive_json() == public_caption

    assert main.session_state.model_dump() == before
    assert len(upstream_runs) == 2
    assert all(b"".join(run.chunks) == contents for run in upstream_runs)


def test_an_active_rehearsal_yields_when_a_live_service_starts(
    monkeypatch: pytest.MonkeyPatch,
    tmp_path: Path,
    rehearsal_client: TestClient,
    upstream_runs: list[UpstreamRun],
) -> None:
    write_sample(monkeypatch, tmp_path, frames=10 * 16000)
    token = get_access_token(rehearsal_client)
    main.session_state.audio_device_index = None

    with rehearsal_client.websocket_connect("/ws/admin/rehearsal") as socket:
        socket.send_json(file_request(token))
        assert socket.receive_json()["caption_state"] == "starting"
        assert socket.receive_json()["caption_state"] == "live"

        headers = {"Authorization": f"Bearer {token}"}
        status = rehearsal_client.get("/api/admin/service-status", headers=headers).json()
        service = rehearsal_client.post("/api/admin/services", headers=headers, json={"name": "Sunday service"}).json()
        start = rehearsal_client.post(
            "/api/admin/session/toggle", headers=headers,
            json={"active": True, "service_id": service["service_id"], "run_id": status["run_id"],
                  "expected_sequence": status["sequence"], "action_id": "start", "allow_end_rehearsal": True},
        )
        assert start.status_code == 200
        assert start.json()["status"] == "started"
        assert upstream_runs[0].sent_final
        assert next_caption(socket)["tokens"][0]["text"] == "Private sample caption"
        assert socket.receive_json() == {
            "type": "error", "detail": "Rehearsal stopped so the live service could start.",
        }


def test_rehearsal_stop_returns_its_final_caption_and_a_second_admin_cannot_join(
    monkeypatch: pytest.MonkeyPatch,
    tmp_path: Path,
    rehearsal_client: TestClient,
    upstream_runs: list[UpstreamRun],
) -> None:
    contents = write_sample(monkeypatch, tmp_path, frames=10 * 16000)
    token = get_access_token(rehearsal_client)
    with rehearsal_client.websocket_connect("/ws/admin/rehearsal") as primary:
        primary.send_json(file_request(token))
        assert primary.receive_json()["caption_state"] == "starting"
        assert primary.receive_json()["caption_state"] == "live"

        with rehearsal_client.websocket_connect("/ws/admin/rehearsal") as second:
            second.send_json(file_request(token))
            assert second.receive_json() == {
                "type": "error", "detail": "Another private rehearsal is already running.",
            }

        primary.send_json({"type": "stop"})
        assert next_caption(primary)["tokens"][0]["text"] == "Private sample caption"
        assert primary.receive_json()["caption_state"] == "ended"

    assert len(upstream_runs) == 1
    assert upstream_runs[0].sent_final
    assert sum(map(len, upstream_runs[0].chunks)) < len(contents)


def test_rehearsal_reports_an_unavailable_sample_without_opening_soniox(
    monkeypatch: pytest.MonkeyPatch,
    tmp_path: Path,
    rehearsal_client: TestClient,
    upstream_runs: list[UpstreamRun],
) -> None:
    monkeypatch.setattr(audio_samples, "AUDIO_SAMPLES_DIR", tmp_path)
    token = get_access_token(rehearsal_client)
    with rehearsal_client.websocket_connect("/ws/admin/rehearsal") as socket:
        socket.send_json(file_request(token, "missing sample.wav"))
        assert socket.receive_json()["caption_state"] == "starting"
        assert socket.receive_json()["detail"] == "Could not open the selected audio sample."
    assert upstream_runs == []


def test_rehearsal_waits_for_live_provider_to_connect(rehearsal_client: TestClient) -> None:
    token = get_access_token(rehearsal_client)
    main.session_state.soniox_activated = True
    with rehearsal_client.websocket_connect("/ws/admin/rehearsal") as socket:
        socket.send_json(file_request(token))
        assert socket.receive_json() == {
            "type": "error", "detail": "Wait for the live service to connect before starting a rehearsal.",
        }



def test_live_production_refuses_new_rehearsal(rehearsal_client: TestClient) -> None:
    token = get_access_token(rehearsal_client)
    main.session_state.soniox_activated = True
    main.session_state.soniox_connected = True
    with rehearsal_client.websocket_connect("/ws/admin/rehearsal") as socket:
        socket.send_json(file_request(token))
        assert socket.receive_json() == {
            "type": "error", "detail": "End the live service before starting a private rehearsal.",
        }


def test_mixer_meter_reports_current_levels_without_starting_a_rehearsal(
    rehearsal_client: TestClient, upstream_runs: list[UpstreamRun],
) -> None:
    token = get_access_token(rehearsal_client)
    main.session_state.audio_device_index = None
    services_before = main.store.services()

    async def frames(levels: tuple[float, ...]) -> None:
        main.session_state.audio_input_levels = levels
        main.session_state.audio_last_received_ts = time.time()

    with rehearsal_client.websocket_connect("/ws/admin/captions") as captions:
        captions.send_json({"token": token})
        assert captions.receive_json()["caption_state"] == "standby"
        assert captions.receive_json()["tokens"] == []
        with rehearsal_client.websocket_connect("/ws/admin/rehearsal") as meter:
            meter.send_json({"access_token": token, "source": {"type": "mixer"}, "meter_only": True})
            assert meter.receive_json() == {"type": "meter", "signal": "waiting", "level": 0, "levels": []}
            rehearsal_client.portal.call(frames, (0.0, 0.0))
            assert meter.receive_json()["signal"] == "quiet"
            rehearsal_client.portal.call(frames, (0.18, 0.65))
            assert meter.receive_json() == {"type": "meter", "signal": "moving", "level": 0.65, "levels": [0.18, 0.65]}
            meter.send_json({"type": "stop"})
            with pytest.raises(WebSocketDisconnect) as disconnect:
                meter.receive_json()
            assert disconnect.value.code == 1000
        public_caption = {"tokens": [{"text": "The public stream stayed open", "is_final": True}]}
        rehearsal_client.portal.call(main.manager.broadcast, public_caption)
        assert captions.receive_json() == public_caption

    assert not main.session_state.soniox_activated
    assert main.session_state.rehearsal_queue is None
    assert main.store.services() == services_before
    assert upstream_runs == []


def test_private_mixer_translation_uses_only_the_rehearsal_queue(
    rehearsal_client: TestClient, upstream_runs: list[UpstreamRun],
) -> None:
    token = get_access_token(rehearsal_client)
    main.session_state.audio_device_index = None
    pcm = b"\x10\x04" * 1024
    with rehearsal_client.websocket_connect("/ws/admin/rehearsal") as socket:
        socket.send_json({"access_token": token, "source": {"type": "mixer"}})
        assert socket.receive_json()["caption_state"] == "starting"
        assert socket.receive_json()["caption_state"] == "live"
        rehearsal_client.portal.call(main.session_state.rehearsal_queue.put, pcm)
        assert socket.receive_json()["signal"] == "moving"
        socket.send_json({"type": "stop"})
        assert socket.receive_json()["tokens"][0]["text"] == "Private sample caption"
        assert socket.receive_json()["caption_state"] == "ended"
    assert upstream_runs[0].chunks == [pcm]
    assert main.session_state.rehearsal_queue is None
    assert not main.store.services()


def test_recording_meter_is_private_and_does_not_advance_the_rehearsal_file(
    monkeypatch: pytest.MonkeyPatch,
    tmp_path: Path,
    rehearsal_client: TestClient,
    upstream_runs: list[UpstreamRun],
) -> None:
    contents = write_sample(monkeypatch, tmp_path)
    token = get_access_token(rehearsal_client)
    source = {"type": "file", "sample_id": "test sermon.wav"}
    with rehearsal_client.websocket_connect("/ws/admin/rehearsal") as meter:
        meter.send_json({"access_token": token, "source": source, "meter_only": True})
        assert meter.receive_json()["level"] == 17 / 32768
        assert meter.receive_json()["level"] > 0
        meter.send_json({"type": "stop"})
        with pytest.raises(WebSocketDisconnect) as disconnect:
            meter.receive_json()
        assert disconnect.value.code == 1000
    assert upstream_runs == []

    with rehearsal_client.websocket_connect("/ws/admin/rehearsal") as rehearsal:
        rehearsal.send_json({"access_token": token, "source": source})
        captions = []
        while True:
            try:
                captions.append(rehearsal.receive_json())
            except WebSocketDisconnect as disconnect:
                assert disconnect.code == 1000
                break
    assert any(message.get("type") == "meter" for message in captions)
    assert captions[-1]["caption_state"] == "ended"
    assert len(upstream_runs) == 1
    assert b"".join(upstream_runs[0].chunks) == contents


def test_mixer_meter_rejects_reader_access_and_stops_when_production_is_live(rehearsal_client: TestClient) -> None:
    with rehearsal_client.websocket_connect("/ws/admin/rehearsal") as meter:
        meter.send_json({"access_token": main.session_state.admin_token, "source": {"type": "mixer"}, "meter_only": True})
        with pytest.raises(WebSocketDisconnect) as disconnect:
            meter.receive_json()
        assert disconnect.value.code == 1008

    token = get_access_token(rehearsal_client)
    main.session_state.audio_device_index = None

    async def go_live() -> None:
        main.session_state.soniox_activated = True

    with rehearsal_client.websocket_connect("/ws/admin/rehearsal") as meter:
        meter.send_json({"access_token": token, "source": {"type": "mixer"}, "meter_only": True})
        assert meter.receive_json()["type"] == "meter"
        rehearsal_client.portal.call(go_live)
        with pytest.raises(WebSocketDisconnect) as disconnect:
            while True:
                meter.receive_json()
        assert disconnect.value.code == 1000
