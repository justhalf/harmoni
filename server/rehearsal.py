"""Private, one-shot sample playback for the administrator who starts it."""

import asyncio
from dataclasses import dataclass
import json
import logging
import time

from fastapi import WebSocket, WebSocketDisconnect
from pydantic import BaseModel

from audio_samples import AudioSample, open_audio_sample
from models import CaptionState, CaptionStatus
from soniox_client import translate_rehearsal_sample

logger = logging.getLogger("harmoni")


class RehearsalRequest(BaseModel):
    token: str
    filename: str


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


async def run_private_rehearsal(websocket: WebSocket, filename: str, *, live_connecting: bool) -> None:
    global _running

    started_at = time.time()

    async def report_status(state: CaptionState) -> None:
        status = CaptionStatus(
            soniox_activated=state in ("starting", "live"),
            soniox_connected=state == "live",
            caption_state=state,
            session_started_at=started_at,
        )
        await websocket.send_json({"type": "status", **status.model_dump()})

    async def report_connected() -> None:
        await report_status("live")

    async def playback(finish_requested: asyncio.Event) -> None:
        await report_status("starting")
        sample = await _open_sample(filename)
        try:
            await translate_rehearsal_sample(sample, websocket.send_json, report_connected, finish_requested)
        finally:
            sample.close()

    async def close_with_error(detail: str) -> None:
        await websocket.send_json({"type": "error", "detail": detail})
        await websocket.close()

    if live_connecting:
        await close_with_error("Wait for the live service to connect before starting a rehearsal.")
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
