"""Private, one-shot sample playback for the administrator who starts it."""

import asyncio
from dataclasses import dataclass
import json
import logging
import time
from collections.abc import AsyncIterable, AsyncIterator
from typing import Literal
from uuid import uuid4

from fastapi import WebSocket, WebSocketDisconnect
import numpy as np
from pydantic import BaseModel

from audio_samples import AudioSample, open_audio_sample, play_audio_sample_once
from models import ActiveSession, CaptionState, CaptionStatus
from soniox_client import translate_rehearsal_audio, translate_rehearsal_sample

logger = logging.getLogger("harmoni")


class RehearsalRequest(BaseModel):
    token: str
    filename: str


class MixerSource(BaseModel):
    type: Literal["mixer"]


class FileSource(BaseModel):
    type: Literal["file"]
    sample_id: str


class PrivateRehearsalRequest(BaseModel):
    access_token: str
    source: MixerSource | FileSource


class RehearsalError(Exception):
    """A rehearsal failure that can be described to the operator."""


@dataclass
class RehearsalRun:
    finish_requested: asyncio.Event
    playback: asyncio.Task[None]
    interrupted_for_live: bool = False

    async def finish(self, timeout: float) -> None:
        self.finish_requested.set()
        done, _ = await asyncio.wait((self.playback,), timeout=timeout)
        if not done:
            self.playback.cancel()
            await asyncio.gather(self.playback, return_exceptions=True)


_running: RehearsalRun | None = None


async def stop_rehearsal_for_live_start() -> None:
    """Free the rehearsal's provider stream before the service connects."""
    if _running is not None:
        _running.interrupted_for_live = True
        await _running.finish(timeout=2.0)


def _close_opened_sample(opening: asyncio.Task[AudioSample]) -> None:
    if not opening.cancelled() and opening.exception() is None:
        opening.result().close()


async def _open_sample(filename: str) -> AudioSample:
    opening = asyncio.create_task(asyncio.to_thread(open_audio_sample, filename))
    try:
        return await asyncio.shield(opening)
    except (OSError, ValueError) as error:
        raise RehearsalError("Could not open the selected audio sample.") from error
    except asyncio.CancelledError:
        # An MP3 decode can still be finishing on its worker. Release its files
        # when it returns, without waiting to start a live service.
        opening.add_done_callback(_close_opened_sample)
        raise


async def _wait_for_stop(websocket: WebSocket) -> None:
    while True:
        frame = await websocket.receive_text()
        try:
            command = json.loads(frame)
        except json.JSONDecodeError:
            continue
        if isinstance(command, dict) and command.get("type") == "stop":
            return


async def run_private_rehearsal(
    websocket: WebSocket, filename: str | None, *,
    live_connecting: bool, session: ActiveSession | None = None,
    versioned: bool = False, live_active: bool = False,
) -> None:
    global _running

    started_at = time.time()
    rehearsal_id = uuid4().hex
    meter_at = 0.0

    async def send(message: dict) -> None:
        await websocket.send_json({**message, "rehearsal_id": rehearsal_id} if versioned else message)

    async def report_status(state: CaptionState) -> None:
        status = CaptionStatus(
            soniox_activated=state in ("starting", "live"),
            soniox_connected=state == "live",
            caption_state=state,
            session_started_at=started_at,
        )
        await send({"type": "status", **status.model_dump()})

    async def report_connected() -> None:
        await report_status("live")

    async def metered(chunks: AsyncIterable[bytes], channels: int) -> AsyncIterator[bytes]:
        nonlocal meter_at
        async for chunk in chunks:
            now = time.monotonic()
            if now - meter_at >= 0.15:
                channel_samples = np.frombuffer(chunk, dtype="<i2").reshape(-1, channels)
                levels = (np.abs(channel_samples.astype(np.int32)).max(axis=0) / 32768).tolist()
                level = max(levels)
                await send({"type": "meter", "level": level, "levels": levels,
                            "signal": "moving" if level > 0.008 else "quiet"})
                meter_at = now
            yield chunk

    async def play_mixer(finish_requested: asyncio.Event) -> None:
        if not session or session.audio_device_index == -1 or isinstance(session.audio_device_index, str):
            raise RehearsalError("Select an available booth mixer before rehearsing.")
        queue: asyncio.Queue[bytes] = asyncio.Queue(maxsize=12)
        session.rehearsal_queue = queue

        async def chunks() -> AsyncIterator[bytes]:
            while True:
                try:
                    yield await asyncio.wait_for(queue.get(), 3)
                except TimeoutError as error:
                    raise RehearsalError("The booth mixer stopped delivering audio. Check the selected input.") from error

        try:
            await translate_rehearsal_audio(
                metered(chunks(), session.audio_device_channels), session.audio_device_framerate,
                session.audio_device_channels, send, report_connected, finish_requested,
            )
        finally:
            session.rehearsal_queue = None

    async def playback(finish_requested: asyncio.Event) -> None:
        await report_status("starting")
        if filename is None:
            await play_mixer(finish_requested)
            return
        sample = await _open_sample(filename)
        try:
            chunks = metered(play_audio_sample_once(sample), sample.stream.getnchannels()) if versioned else None
            await translate_rehearsal_sample(sample, send, report_connected, finish_requested, chunks)
        finally:
            sample.close()

    async def close_with_error(detail: str) -> None:
        await send({"type": "error", "detail": detail})
        await websocket.close()

    if live_connecting:
        await close_with_error("Wait for the live service to connect before starting a rehearsal.")
        return
    if live_active:
        await close_with_error("End the live service before starting a private rehearsal.")
        return
    if _running is not None:
        await close_with_error("Another private rehearsal is already running.")
        return

    finish_requested = asyncio.Event()
    run = RehearsalRun(finish_requested, asyncio.create_task(playback(finish_requested)))
    _running = run
    controls = asyncio.create_task(_wait_for_stop(websocket))
    try:
        done, _ = await asyncio.wait((run.playback, controls), return_when=asyncio.FIRST_COMPLETED)
        if controls in done:
            controls.result()
            await run.finish(timeout=6.0)

        if run.interrupted_for_live:
            await close_with_error("Rehearsal stopped so the live service could start.")
        elif run.playback.cancelled():
            await close_with_error("The rehearsal stopped before Soniox sent its final captions.")
        else:
            run.playback.result()
            await report_status("ended")
            await websocket.close()
    except WebSocketDisconnect:
        pass
    except RehearsalError as error:
        await close_with_error(str(error))
    except Exception as error:
        logger.warning("Private rehearsal failed: %s", error)
        await close_with_error("Soniox could not complete the private rehearsal. Try again.")
    finally:
        for task in (run.playback, controls):
            task.cancel()
        await asyncio.gather(run.playback, controls, return_exceptions=True)
        _running = None
