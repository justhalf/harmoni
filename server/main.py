"""FastAPI server for GPBB Harmoni live translation.

Architecture overview:
  - Audio ingest task reads from a local microphone and pushes PCM chunks into two queues.
  - Soniox translation task (toggled by admin) pulls from Queue A and streams to the
    Soniox API, broadcasting transcription tokens to all connected WebSocket clients.
  - Audio visualizer task pulls from Queue B and broadcasts raw PCM to admin dashboards.
  - Admin endpoints are protected by session tokens issued via POST /api/admin/login.
  - Public WebSocket clients authenticate with the session passphrase (admin_token).

See lessons.md for detailed bug history and design rationale.
"""
import asyncio
from contextlib import asynccontextmanager
import ipaddress
import json
import logging
import os
from pathlib import Path
import secrets
import sqlite3
import sys
import time
from typing import AsyncIterator, Literal, Optional, Union
from uuid import uuid4

from dotenv import load_dotenv
from fastapi import FastAPI, WebSocket, WebSocketDisconnect, Depends, HTTPException, Header, Request
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import FileResponse, JSONResponse
import jwt
from pydantic import BaseModel, Field
import pyaudio
from uvicorn.logging import DefaultFormatter

from models import ActiveSession, CaptionSubscription, ConnectionManager
from audio_buffer import LiveAudioBuffer
from clip_result import PassageClip
from audio_ingest import RATE, audio_ingest_task
from audio_samples import audio_sample_path, list_audio_samples, open_audio_sample
from hosted_api import load_producer_grants, make_hosted_router
from hosted_archive import ArchiveTransfer
from archive_sync import LiveArchive
from hosted_editorial import HostedStore
from invitation_authority import (
    DEFAULT_VERIFIER_ORIGIN, BoothServiceStore, HostedInvitationAuthority, configured_origin, invitation_key_settings,
)
from live_passages import LivePassages
from recording import passage_clip, recording_outcome, recording_status, recover_recordings
from rehearsal import (
    PrivateRehearsalRequest,
    RehearsalRequest,
    rehearsal_active,
    run_private_rehearsal,
    run_rehearsal_meter,
    stop_rehearsal_for_live_start,
)
from service_store import DomainError
from service_api import check_write_origin, make_service_router, same_origin, verifier_identity, viewer_identity
from soniox_client import soniox_translation_task
from subtitle_export import export_subtitles, subtitle_path, subtitle_status

# An enabled profile is passed only by the installed controller. Never load it
# from a working-directory .env file, or pass it on to media subprocesses.
_d1_profile = os.environ.pop("HARMONI_D1_PROFILE", None)
load_dotenv()
os.environ.pop("HARMONI_D1_PROFILE", None)
DATA_DIR = Path(os.environ.get("HARMONI_DATA_DIR", "harmoni_data")).resolve()
RUN_ID = os.environ.get("HARMONI_RUN_ID") or uuid4().hex
LOCAL_TOKEN = os.environ.get("HARMONI_LOCAL_TOKEN")

# 1. Provide a timestamped formatter format
log_format = "%(asctime)s | %(levelprefix)s %(name)s | %(message)s"
date_format = "%Y-%m-%d %H:%M:%S"

# 2. Re-configure existing Uvicorn handlers if it was launched via CLI
formatter = DefaultFormatter(log_format, datefmt=date_format, use_colors=True)

# Set base root logger
console_handler = logging.StreamHandler(sys.stdout)
console_handler.setFormatter(formatter)
logging.basicConfig(level=logging.WARNING, handlers=[console_handler])

for logger_name in ("uvicorn.access",):
    uv_logger = logging.getLogger(logger_name)
    uv_logger.setLevel(logging.WARNING)
    for handler in uv_logger.handlers:
        handler.setFormatter(formatter)

for logger_name in ("uvicorn", "uvicorn.error"):
    uv_logger = logging.getLogger(logger_name)
    uv_logger.setLevel(logging.INFO)
    for handler in uv_logger.handlers:
        handler.setFormatter(formatter)

logger = logging.getLogger("harmoni")
logger.setLevel(logging.INFO)

@asynccontextmanager
async def lifespan(app: FastAPI):
    """Manages server lifecycle: startup initialization and graceful shutdown.
    
    Startup (before yield):
      Creates audio queues and starts background tasks for audio ingest and
      visualization broadcasting.
    
    Shutdown (after yield):
      Uses cooperative shutdown for audio ingest (Lesson #1) to avoid segfaults,
      then cancels the remaining tasks.
    """
    session_state.stop_audio_ingest = False
    app.state.viewer_ready = False
    app.state.hosting_draining = False
    if os.getenv("HARMONI_LOCAL_PROBE") == "1":
        # The temporary Windows route probe checks sign-in and builds only.
        app.state.hosting_draining = True
        yield
        return
    await asyncio.to_thread(apply_saved_audio_device)
    # Attach before recovery so an enrolled interruption is held privately.
    app.state.archive = None
    if archive_profile:
        try:
            archive = LiveArchive(DATA_DIR, archive_profile, RUN_ID)
            store.journal = archive.journal
            app.state.archive = archive
        except Exception:
            store.journal = None
            logger.warning("Archive setup failed. Local hosting continues.")

    await asyncio.to_thread(store.reconcile_interrupted, RUN_ID)
    sealed_ids = set(await asyncio.to_thread(store.sealed_service_ids))
    recovery_task = asyncio.create_task(asyncio.to_thread(recover_local_artifacts, sealed_ids))
    app.state.recovery_task = recovery_task
    cutoff = asyncio.create_task(close_at_cutoff())
    manager.caption_observer = observe_live_captions
    # The provider discards frames that exceed the live latency budget.
    app.state.audio_queue_a = LiveAudioBuffer()
    # Queue B: Admin visualizer. maxsize=1 ensures only the latest frame is buffered,
    # providing zero-latency visualization. See Lesson #2.
    app.state.audio_queue_b = asyncio.Queue(maxsize=1)
    
    app.state.audio_ingest_task = asyncio.create_task(
        audio_ingest_task(app.state.audio_queue_a, app.state.audio_queue_b, session_state)
    )
    
    app.state.audio_viz_task = asyncio.create_task(
        audio_viz_broadcaster_task(app.state.audio_queue_b, manager)
    )
    
    if app.state.archive:
        try:
            app.state.archive.start()
        except RuntimeError:
            app.state.archive = None
            logger.warning("Archive upload unavailable. Keeping the local journal.")
    app.state.viewer_ready = True
    # The soniox_task is now triggered manually via the Admin Dashboard
    app.state.soniox_task = None
    
    try:
        yield
    finally:
        app.state.hosting_draining = True
        if app.state.archive:
            await asyncio.to_thread(app.state.archive.stop)
            app.state.archive = None
        store.journal = None
        cutoff.cancel()
        await asyncio.gather(cutoff, return_exceptions=True)
        await stop_rehearsal_for_live_start()
        await stop_soniox_task()
        await stop_audio_ingest()
        await session_state.drain_exports()
        await recovery_task
        if getattr(app.state, "audio_viz_task", None):
            app.state.audio_viz_task.cancel()
            await asyncio.gather(app.state.audio_viz_task, return_exceptions=True)

manager = ConnectionManager()
service_controls_lock = asyncio.Lock()
store = BoothServiceStore(DATA_DIR / "harmoni.sqlite3", **invitation_key_settings())
# Keep the old external archive and its all-services scanner out of the booth.
# D1 enrolment happens in the local service transaction, never on a later scan.
store.legacy_outbox = False
store.archive_enabled = False
archive_profile = None
if _d1_profile and LOCAL_TOKEN and os.getenv("HARMONI_LOCAL_PROBE") != "1":
    try:
        archive_profile = json.loads(_d1_profile)
    except ValueError:
        logger.warning("Archive settings are unreadable. Local hosting continues.")
del _d1_profile
session_state = ActiveSession(admin_token=store.booth_passphrase(os.getenv("HARMONI_AUDIENCE_PASSPHRASE")))
hosted_store = HostedStore(store)
archive_transfer = ArchiveTransfer(hosted_store)
invitation_authority = HostedInvitationAuthority(store, None, None)
verifier_origin = configured_origin(os.getenv("HARMONI_VERIFIER_ORIGIN", DEFAULT_VERIFIER_ORIGIN))
live_passages = LivePassages()
admin_sessions: dict[str, tuple[int, str]] = {}
admin_sockets: dict[WebSocket, str] = {}
passage_backlog: dict[str, dict] = {}
pending_end: tuple[str, str, int, bool] | None = None
ADMIN_PASSWORD = os.getenv("ADMIN_PASSWORD")
if not ADMIN_PASSWORD:
    raise ValueError("ADMIN_PASSWORD not set. Aborting.")

async def audio_viz_broadcaster_task(audio_queue_b: asyncio.Queue, manager: ConnectionManager):
    """Pulls binary PCM data from Queue B and broadcasts to all connected Admin visualizers."""
    while True:
        try:
            chunk = await audio_queue_b.get()
            audio_queue_b.task_done()
            if manager.admin_viz_connections:
                await manager.broadcast_audio(chunk)
        except asyncio.CancelledError:
            break
        except Exception as e:
            logger.error(f"Broadcaster task error: {e}")
            break

app = FastAPI(title="GPBB Harmoni", version="2.0", lifespan=lifespan)

if extra_origins := os.environ.get("HARMONI_CORS_ORIGINS"):
    app.add_middleware(
        CORSMiddleware,
        allow_origins=[origin.strip() for origin in extra_origins.split(",") if origin.strip()],
        allow_credentials=True,
        allow_methods=["GET", "POST", "PATCH", "DELETE"],
        allow_headers=["Authorization", "Content-Type"],
    )


@app.exception_handler(DomainError)
async def domain_error(_request: Request, error: DomainError) -> JSONResponse:
    return JSONResponse({"detail": error.detail}, status_code=error.status)


@app.websocket("/ws/listen")
async def websocket_endpoint(websocket: WebSocket) -> None:
    """Authenticate an audience socket and deliver its snapshot before live packets."""
    await websocket.accept()
    try:
        auth_data = await asyncio.wait_for(websocket.receive_json(), timeout=5.0)
        if not isinstance(auth_data, dict):
            raise ValueError("Caption subscription must be an object.")
    except Exception:
        await websocket.close(code=1008, reason="Authentication timeout or invalid format")
        return

    if auth_data.get("version") == 2:
        await durable_listener(websocket, auth_data)
        return
    if session_state.current_service_id:
        await websocket.close(code=1008, reason="Refresh Harmoni to follow this service.")
        return
    try:
        subscription = CaptionSubscription.model_validate(auth_data)
        # Legacy clients use the audience passphrase. Only the dedicated
        # authenticated Admin socket may join the privileged connection pool.
        subscription.is_admin = False
    except ValueError:
        await websocket.close(code=1008, reason="Invalid caption subscription.")
        return
    connected = False
    try:
        connected = await manager.connect_caption_stream(websocket, session_state, subscription)
        if connected:
            while True:
                await websocket.receive_text()
    except WebSocketDisconnect:
        pass
    finally:
        if connected:
            manager.disconnect(websocket, subscription.is_admin)

class TokenVerifyReq(BaseModel):
    token: str

class TokenUpdateReq(BaseModel):
    new_token: str = Field(min_length=1, max_length=128)

@app.post("/api/verify-token")
async def verify_token(req: TokenVerifyReq):
    return {"valid": bool(session_state.admin_token) and secrets.compare_digest(
        req.token.encode(), session_state.admin_token.encode(),
    )}

@app.get("/health")
async def get_health():
    # Calculate audio liveness
    audio_is_live = False
    if time.time() - session_state.audio_last_received_ts < 5.0:
        audio_is_live = True

    return {
        "status": "online",
        "run_id": RUN_ID,
        "audio_live": audio_is_live,
        **session_state.caption_status().model_dump(),
        **manager.listener_counts(),
        "active_admins": len(manager.admin_connections),
        "audio_device_index": session_state.audio_device_index,
        "audio_device_channels": session_state.audio_device_channels
    }

# --- Admin API Endpoints ---

class AdminLoginReq(BaseModel):
    password: str = Field(max_length=4096)


class AdminRefreshReq(BaseModel):
    refresh_token: str


def _admin_tokens(session_id: str, expires_at: int) -> dict:
    refresh_id = uuid4().hex
    admin_sessions[session_id] = (expires_at, refresh_id)
    claims = {"role": "admin", "sid": session_id}
    return {
        "access_token": jwt.encode(
            {**claims, "type": "access", "exp": min(int(time.time()) + 900, expires_at)},
            session_state.jwt_secret, algorithm="HS256",
        ),
        "refresh_token": jwt.encode(
            {**claims, "type": "refresh", "exp": expires_at, "jti": refresh_id},
            session_state.jwt_secret, algorithm="HS256",
        ),
    }


def _admin_claims(token: str, token_type: str) -> dict:
    try:
        claims = jwt.decode(token, session_state.jwt_secret, algorithms=["HS256"])
    except jwt.InvalidTokenError as error:
        raise HTTPException(401, "Sign in to Admin again.") from error
    session = admin_sessions.get(claims.get("sid"))
    if (claims.get("role") != "admin" or claims.get("type") != token_type or not session
            or session[0] <= time.time() or (token_type == "refresh" and claims.get("jti") != session[1])):
        raise HTTPException(401, "Sign in to Admin again.")
    return claims


@app.post("/api/admin/login", dependencies=[Depends(check_write_origin)])
async def admin_login(req: AdminLoginReq) -> dict:
    if not secrets.compare_digest(req.password.encode(), ADMIN_PASSWORD.encode()):
        raise HTTPException(401, "Invalid Admin password.")
    now = int(time.time())
    for expired in [sid for sid, session in admin_sessions.items() if session[0] <= now]:
        admin_sessions.pop(expired, None)
    return _admin_tokens(uuid4().hex, now + 12 * 3600)


@app.post("/api/admin/refresh", dependencies=[Depends(check_write_origin)])
async def admin_refresh(req: AdminRefreshReq) -> dict:
    claims = _admin_claims(req.refresh_token, "refresh")
    return _admin_tokens(claims["sid"], claims["exp"])


async def verify_admin(authorization: str | None = Header(None)) -> dict:
    if not authorization or not authorization.startswith("Bearer "):
        raise HTTPException(401, "Sign in to Admin.")
    return _admin_claims(authorization[7:], "access")


@app.post("/api/admin/logout", dependencies=[Depends(check_write_origin)])
async def admin_logout(claims: dict = Depends(verify_admin)) -> dict:
    session_id = claims["sid"]
    admin_sessions.pop(session_id, None)
    for websocket, owner in tuple(admin_sockets.items()):
        if owner == session_id:
            await close_socket(websocket, 1008, "Signed out.")
    return {"status": "signed_out"}


class SessionToggleReq(BaseModel):
    active: bool
    expected_input: int | str | None = None
    allow_end_rehearsal: bool | None = None
    session_name: str | None = Field(default=None, max_length=100)
    service_id: str | None = Field(default=None, max_length=128)
    run_id: str | None = Field(default=None, max_length=128)
    expected_sequence: int | None = Field(default=None, ge=0)
    action_id: str | None = Field(default=None, max_length=128)


async def serialize_service_controls(_=Depends(verify_admin)) -> AsyncIterator[None]:
    async with service_controls_lock:
        yield


def start_soniox_task() -> None:
    finish_requested = asyncio.Event()
    app.state.soniox_finish_requested = finish_requested
    app.state.soniox_task = asyncio.create_task(
        soniox_translation_task(app.state.audio_queue_a, manager, session_state, finish_requested)
    )


async def stop_soniox_task(*, graceful: bool = False) -> None:
    task = getattr(app.state, "soniox_task", None)
    if task is not None:
        finish_requested = getattr(app.state, "soniox_finish_requested", None)
        if graceful and session_state.soniox_connected and finish_requested is not None:
            finish_requested.set()
            # Let final captions arrive before sending the ended status. Bound the
            # wait so a stalled network cannot block the operator indefinitely.
            await asyncio.wait((task,), timeout=3)
        if not task.done():
            task.cancel()
        await asyncio.gather(task, return_exceptions=True)
        app.state.soniox_task = None
        app.state.soniox_finish_requested = None


def _empty_queue(queue: asyncio.Queue) -> None:
    if isinstance(queue, LiveAudioBuffer):
        queue.reset()
        return
    while not queue.empty():
        queue.get_nowait()
        queue.task_done()


async def stop_audio_ingest() -> None:
    session_state.stop_audio_ingest = True
    if task := getattr(app.state, "audio_ingest_task", None):
        # PortAudio may be performing a blocking C-level read.
        await asyncio.shield(asyncio.gather(task, return_exceptions=True))


def apply_saved_audio_device() -> None:
    value = os.environ.get("HARMONI_AUDIO_DEVICE")
    if not value:
        return
    audio = None
    try:
        saved = json.loads(value)
        audio = pyaudio.PyAudio()
        matches = []
        for index in range(audio.get_device_count()):
            info = audio.get_device_info_by_index(index)
            api = audio.get_host_api_info_by_index(info["hostApi"])["name"]
            if (info["name"] == saved["name"] and api == saved["host_api"]
                    and info["maxInputChannels"] == int(saved["channels"]) > 0
                    and round(info["defaultSampleRate"]) == int(saved["sample_rate"])):
                matches.append((index, info))
        if len(matches) != 1:
            raise ValueError("Configured audio input is missing or ambiguous.")
        index, info = matches[0]
        session_state.audio_device_index = index
        session_state.audio_device_name = saved["name"]
        session_state.audio_host_api = saved["host_api"]
        session_state.audio_device_channels = min(int(saved["channels"]), int(info["maxInputChannels"]))
        session_state.audio_device_framerate = int(saved["sample_rate"])
    except (ValueError, KeyError, OSError, TypeError):
        session_state.audio_device_index = -1
        session_state.audio_device_channels = 0
        logger.warning("Saved audio input could not be matched. Select it in Control Panel.")
    finally:
        if audio is not None:
            audio.terminate()


async def _start_capture(name: str, service_id: str | None, started_at: float | None) -> None:
    global live_passages
    session_state.last_audio_sent_at = None
    session_state.last_caption_at = None
    session_state.last_captured_sent_at = None
    session_state.soniox_activated = True
    session_state.soniox_connected = False
    session_state.soniox_reconnecting = False
    await stop_rehearsal_for_live_start()
    _empty_queue(app.state.audio_queue_a)
    session_state.production_input_paused = False
    session_state.current_session_name = name
    session_state.current_service_id = service_id
    session_state.begin_recording(store.note_capture)
    session_state.session_start_ts = started_at or time.time()
    live_passages = LivePassages()
    if service_id:
        await manager.kick_unauthorized()
    await manager.broadcast(session_state.caption_status_message())
    start_soniox_task()


async def _end_capture() -> None:
    session_state.production_input_paused = True
    session_state.current_session_name = None
    session_state.finish_recording()
    await stop_soniox_task(graceful=True)
    session_state.soniox_activated = False
    session_state.soniox_connected = False
    session_state.soniox_reconnecting = False
    await manager.broadcast(session_state.caption_status_message())


async def _end_durable(service_id: str, action_id: str, expected: int, *, interrupted: bool = False) -> dict:
    global pending_end
    await asyncio.to_thread(store.begin_end, service_id, action_id=action_id, expected_sequence=expected)
    pending_end = (service_id, action_id, expected, interrupted)
    if service_id == session_state.current_service_id and session_state.soniox_activated:
        await _end_capture()
    if service_id == session_state.current_service_id:
        await session_state.seal_capture_inventory()
    await persist_passages(service_id, live_passages.flush())
    if service_id in passage_backlog and passage_backlog[service_id]:
        raise HTTPException(503, "Final captions are pending storage. Retry the same End command.")
    service = await asyncio.to_thread(store.end_service, service_id, action_id=action_id, interrupted=interrupted)
    pending_end = None
    await asyncio.to_thread(export_service_subtitles, service_id)
    if not interrupted:
        await asyncio.to_thread(store.close_due_days)
    return service


@app.post("/api/admin/session/toggle", dependencies=[Depends(check_write_origin), Depends(serialize_service_controls)])
async def toggle_session(req: SessionToggleReq) -> dict:
    if req.active:
        if "expected_input" in req.model_fields_set and req.expected_input != session_state.audio_device_index:
            raise HTTPException(409, "The public input changed. Check the source and confirm Start again.")
        if req.allow_end_rehearsal is False and rehearsal_active():
            raise HTTPException(409, "A private rehearsal started. Confirm before ending it.")
    if req.active and getattr(app.state, "hosting_draining", False):
        raise HTTPException(409, "The booth is finishing. Start a new Harmoni run first.")
    if req.service_id is None:
        if session_state.current_service_id:
            raise HTTPException(409, "Refresh Admin before controlling this service.")
        if req.active and not getattr(app.state, "soniox_task", None):
            if not req.session_name or not req.session_name.strip():
                raise HTTPException(400, "Enter a service name.")
            if session_state.audio_device_index == -1:
                raise HTTPException(400, "Select an audio input before starting captions.")
            await _start_capture(req.session_name.strip(), None, None)
            return {"status": "started", "session_name": session_state.current_session_name}
        if not req.active and getattr(app.state, "soniox_task", None):
            await _end_capture()
            return {"status": "stopped"}
        return {"status": "no_change"}

    if req.run_id != RUN_ID or req.expected_sequence is None or not req.action_id:
        raise HTTPException(409, "Refresh the booth status and retry with the current service.")
    current_status = await asyncio.to_thread(store.status, RUN_ID)
    current = current_status["service"]
    service_id = req.service_id
    if req.active:
        if session_state.audio_device_index == -1:
            raise HTTPException(400, "Select an audio input before starting captions.")
        if session_state.soniox_activated and session_state.current_service_id != service_id:
            raise HTTPException(409, "End the active service first.")
        service = await asyncio.to_thread(store.start_service, service_id, run_id=RUN_ID,
                                          action_id=req.action_id, expected_sequence=req.expected_sequence)
        # A repeated Start must never reopen the provider or an already ended service.
        confirmed = (await asyncio.to_thread(store.status, RUN_ID))["service"]
        if (not session_state.soniox_activated and confirmed is not None
                and confirmed["service_id"] == service_id and confirmed["state"] == "live"):
            await _start_capture(service["name"], service_id, service["started_at"])
        outcome = "started" if confirmed and confirmed["service_id"] == service_id and confirmed["state"] == "live" else "no_change"
    else:
        receipt = await asyncio.to_thread(store.end_receipt, RUN_ID, service_id, req.action_id, req.expected_sequence)
        if receipt is not None:
            service = receipt
        elif not current or current["service_id"] != service_id or current["run_id"] != RUN_ID:
            raise HTTPException(409, "That service is no longer the current booth service.")
        else:
            service = await _end_durable(service_id, req.action_id, req.expected_sequence)
        outcome = "stopped"
    return {**await service_status(include_passages=False), "status": outcome, "service": service}


@app.get("/api/admin/token")
async def get_token(_=Depends(verify_admin)):
    return {"active_token": session_state.admin_token}

@app.post("/api/admin/token", dependencies=[Depends(check_write_origin), Depends(serialize_service_controls)])
async def update_token(req: TokenUpdateReq):
    new_passphrase = req.new_token.strip()
    if not new_passphrase or len(new_passphrase) > 128:
        raise HTTPException(422, "Enter an audience passphrase of up to 128 characters.")
    if new_passphrase != session_state.admin_token:
        try:
            await asyncio.to_thread(store.set_booth_passphrase, new_passphrase)
        except (OSError, sqlite3.Error) as error:
            raise HTTPException(503, "Could not save audience access. The prior passphrase still works.") from error
        session_state.admin_token = new_passphrase
        readers = manager.revoke_readers()
        await manager.kick_unauthorized()
        for websocket in readers:
            await close_socket(websocket, 1008, "Audience passphrase changed.")
    
    return {"status": "success", "active_token": session_state.admin_token}
    
@app.get("/api/admin/audio-devices")
async def get_audio_devices(_=Depends(verify_admin)):
    """List available audio input devices with deduplication.
    
    Windows exposes each physical microphone through multiple host APIs (WASAPI,
    DirectSound, MME, WDM-KS), each as a separate PyAudio device index. This
    endpoint deduplicates them using a two-step algorithm:
    
    1. PRIORITY SCORING: Each host API gets a score. WDM-KS is excluded entirely
       (score -1) because it exposes raw audio pins not suitable for application use.
       DirectSound/MME are preferred (score 3) over WASAPI (score 2) for compatibility.
    
    2. NAME GROUPING: Devices are grouped by the first 31 characters of their name.
       This 31-char boundary matches MME's name truncation limit — MME always truncates
       device names to 31 chars, so a WASAPI device named "Microphone (Realtek Audio)"
       and its MME counterpart "Microphone (Realtek Audio)" will share the same group key.
       Only the highest-scoring entry per group is kept.
    
    See Lesson #3 for more details.
    """
    p = pyaudio.PyAudio()
    
    host_apis = {}
    for i in range(p.get_host_api_count()):
        try:
            api_info = p.get_host_api_info_by_index(i)
            host_apis[api_info["index"]] = api_info["name"]
        except:
            pass
            
    api_scores = {
        "Windows WASAPI": 2,
        "Windows DirectSound": 3,
        "MME": 3,
        "Windows WDM-KS": -1  # Excluded: raw audio pins
    }
    
    unique_devices = {}
    
    for i in range(p.get_device_count()):
        try:
            dev = p.get_device_info_by_index(i)
            if dev.get('maxInputChannels', 0) > 0:
                api_index = dev.get('hostApi')
                api_name = host_apis.get(api_index, "Unknown")
                score = api_scores.get(api_name, 0)
                
                if score < 0:
                    continue
                    
                name = dev.get('name')
                # Group by first 31 chars (MME truncation boundary)
                group_key = name[:31]
                
                if group_key not in unique_devices or score > unique_devices[group_key]['score']:
                    unique_devices[group_key] = {
                        "index": i,
                        "name": f"{name} ({api_name})" if api_name != "Unknown" else name,
                        "channels": dev.get('maxInputChannels'),
                        "defaultSampleRate": dev.get('defaultSampleRate'),
                        "score": score
                    }
        except Exception as e:
            logger.warning(f"Error getting info for audio device {i}: {e}")
            
    p.terminate()
    
    # Prepend the "Disabled" pseudo-device
    devices = [
        {"index": -1, "name": "Disabled", "channels": 0, "defaultSampleRate": 0}
    ]
    
    unique_list = [
        {
            "index": d["index"], 
            "name": d["name"], 
            "channels": d["channels"], 
            "defaultSampleRate": d["defaultSampleRate"]
        } 
        for d in unique_devices.values()
    ]
    unique_list.sort(key=lambda x: x["index"])
    devices.extend(unique_list)
    
    return {
        "devices": devices, 
        "audio_files": list_audio_samples(),
        "active_device_index": session_state.audio_device_index,
        "active_channels": session_state.audio_device_channels
    }

class AudioDeviceUpdateReq(BaseModel):
    device_index: Optional[Union[int, str]] = None

@app.post("/api/admin/audio-device", dependencies=[Depends(check_write_origin), Depends(serialize_service_controls)])
async def update_audio_device(req: AudioDeviceUpdateReq):
    """Validate the new source, then let the old ingest stop cooperatively."""
    if getattr(app.state, "hosting_draining", False):
        raise HTTPException(409, "The booth is finishing. Start a new Harmoni run first.")
    device_index = req.device_index
    sample = None
    device_name = None
    host_api = None
    rate = RATE
    channels = 1
    if isinstance(device_index, str):
        if not device_index.startswith("file:"):
            raise HTTPException(status_code=400, detail="Select a valid audio input.")
        try:
            sample = await asyncio.to_thread(open_audio_sample, device_index.removeprefix("file:"))
        except (OSError, ValueError) as error:
            logger.warning("Could not open the selected audio sample: %s", error)
            raise HTTPException(status_code=400, detail="Could not open the selected audio sample.") from error
        channels = sample.stream.getnchannels()
        rate = sample.stream.getframerate()
    elif device_index == -1:
        channels = 0
    elif device_index is not None:
        audio_interface = pyaudio.PyAudio()
        try:
            info = audio_interface.get_device_info_by_index(device_index)
            channels = info.get("maxInputChannels", 0)
            if channels <= 0:
                raise ValueError("The device has no input channels.")
            device_name = info.get("name")
            if info.get("hostApi") is not None:
                host_api = audio_interface.get_host_api_info_by_index(info["hostApi"])["name"]
            if actual_rate := info.get("defaultSampleRate"):
                rate = round(actual_rate)
        except (OSError, ValueError) as error:
            raise HTTPException(status_code=400, detail="Select an available audio input.") from error
        finally:
            audio_interface.terminate()

    await stop_rehearsal_for_live_start()
    # Finish the old upstream before switching the PCM format or starting a new connection.
    resume_translation = getattr(app.state, "soniox_task", None) is not None
    await stop_audio_ingest()
    if resume_translation:
        await stop_soniox_task(graceful=True)
        session_state.soniox_connected = False
        session_state.soniox_reconnecting = True
        await manager.broadcast(session_state.caption_status_message())

    session_state.audio_device_index = device_index
    session_state.audio_device_name = device_name
    session_state.audio_host_api = host_api
    session_state.audio_device_channels = channels
    session_state.audio_device_framerate = rate
    session_state.audio_last_received_ts = 0.0
    session_state.audio_input_levels = ()
    session_state.stop_audio_ingest = False
    for queue in (app.state.audio_queue_a, app.state.audio_queue_b):
        _empty_queue(queue)

    app.state.audio_ingest_task = asyncio.create_task(
        audio_ingest_task(app.state.audio_queue_a, app.state.audio_queue_b, session_state, sample)
    )

    # Step 5: Restart Soniox task if running to apply new channel count
    if resume_translation:
        start_soniox_task()
    
    # Step 6: Broadcast the device change to all connected admins
    await manager.broadcast({
        **session_state.caption_status_message(),
        "audio_device_index": session_state.audio_device_index,
        "audio_device_channels": session_state.audio_device_channels
    })
    
    return {
        "status": "success", 
        "active_device_index": session_state.audio_device_index,
        "active_channels": session_state.audio_device_channels
    }
    
async def receive_admin_auth(websocket: WebSocket, token: str) -> str:
    if not same_origin(websocket):
        raise HTTPException(401, "Invalid Admin origin.")
    claims = await verify_admin(f"Bearer {token}")
    admin_sockets[websocket] = claims["sid"]
    return claims["sid"]


@app.websocket("/ws/admin/rehearsal")
async def admin_rehearsal(websocket: WebSocket) -> None:
    await websocket.accept()
    meter_only = False
    try:
        auth_data = await asyncio.wait_for(websocket.receive_json(), timeout=5.0)
        versioned = "source" in auth_data
        if versioned:
            request = PrivateRehearsalRequest.model_validate(auth_data)
            await receive_admin_auth(websocket, request.access_token)
            filename = request.source.sample_id if request.source.type == "file" else None
            meter_only = request.meter_only
        else:
            legacy = RehearsalRequest.model_validate(auth_data)
            await receive_admin_auth(websocket, legacy.token)
            filename = legacy.filename
    except WebSocketDisconnect:
        return
    except Exception:
        await close_socket(websocket, 1008)
        return

    try:
        if getattr(app.state, "hosting_draining", False):
            await websocket.send_json({"type": "error", "detail": "The booth is finishing."})
            await close_socket(websocket, 1008)
            return
        if meter_only:
            await run_rehearsal_meter(websocket, filename, session_state)
            return
        # run_private_rehearsal registers the running task before its first await.
        if service_controls_lock.locked():
            await websocket.send_json({"type": "error", "detail": "The booth is changing state. Try again shortly."})
            await close_socket(websocket, 1008)
            return
        await run_private_rehearsal(
            websocket, filename, session=session_state, versioned=versioned,
            live_connecting=session_state.soniox_activated and not session_state.soniox_connected,
            live_active=session_state.soniox_activated,
        )
    finally:
        admin_sockets.pop(websocket, None)


async def admin_stream(websocket: WebSocket, *, audio: bool) -> None:
    await websocket.accept()
    connected = False
    try:
        auth = await asyncio.wait_for(websocket.receive_json(), timeout=5.0)
        await receive_admin_auth(websocket, auth["token"])
        if audio:
            await manager.connect_viz(websocket)
        else:
            await manager.connect_admin_captions(websocket, session_state)
        connected = True
        while True:
            await websocket.receive_text()
    except WebSocketDisconnect:
        pass
    except Exception:
        await close_socket(websocket, 1008)
    finally:
        admin_sockets.pop(websocket, None)
        if connected:
            if audio:
                manager.disconnect_viz(websocket)
            else:
                manager.disconnect(websocket, is_admin=True)


@app.websocket("/ws/admin/audio")
async def admin_audio_viz(websocket: WebSocket) -> None:
    await admin_stream(websocket, audio=True)


@app.websocket("/ws/admin/captions")
async def admin_captions(websocket: WebSocket) -> None:
    await admin_stream(websocket, audio=False)


async def close_socket(websocket: WebSocket, code: int, reason: str = "") -> None:
    try:
        await websocket.close(code=code, reason=reason)
    except (RuntimeError, WebSocketDisconnect):
        pass


async def persist_passages(service_id: str, passages: list) -> None:
    pending = passage_backlog.setdefault(service_id, {})
    pending.update((passage.passage_id, passage) for passage in passages)
    for passage in tuple(pending.values()):
        try:
            await asyncio.to_thread(
                store.append_passage, service_id, passage.id_text, passage.en_text,
                passage_id=passage.passage_id, start_ms=passage.start_ms, end_ms=passage.end_ms,
                audio_ranges=passage.audio_ranges, gap=passage.gap,
            )
        except sqlite3.Error:
            logger.warning("Caption storage unavailable. Machine captions remain active.")
            break
        pending.pop(passage.passage_id, None)


async def observe_live_captions(message: dict) -> None:
    service_id = session_state.current_service_id
    if not service_id:
        return
    if message.get("caption_state") in {"reconnecting", "ended"}:
        passages = live_passages.flush()
        if message["caption_state"] == "reconnecting":
            live_passages.mark_discontinuity()
    elif "tokens" in message or message.get("finished"):
        passages = live_passages.observe(message)
    else:
        return
    await persist_passages(service_id, passages)


def _read_delivery(identity: str | None, service_id: str, cursor: int | None) -> tuple[dict | None, list[dict]]:
    with store.transaction(write=False) as database:
        store.authorize_reader(identity, service_id, database)
        if cursor is not None:
            try:
                return None, store.events(service_id, cursor, database)
            except DomainError as error:
                if error.status != 409:
                    raise
        return store.snapshot(service_id, database), []


async def durable_listener(websocket: WebSocket, auth: dict) -> None:
    service_id = auth.get("service_id")
    cursor = auth.get("after")
    identity = viewer_identity(websocket)
    if (not identity or not same_origin(websocket)
            or not isinstance(service_id, str) or not service_id or len(service_id) > 128
            or (cursor is not None and (not isinstance(cursor, int) or cursor < 0))):
        await close_socket(websocket, 1008, "Service access unavailable.")
        return
    last_runtime = None
    live_ready = False
    disconnected = asyncio.create_task(websocket.receive())
    authorized_at = 0.0
    try:
        await asyncio.to_thread(store.authorize_reader, identity, service_id)
        manager.connect_reader(websocket, identity)
        while not disconnected.done():
            try:
                snapshot, events = await asyncio.to_thread(_read_delivery, identity, service_id, cursor)
                authorized_at = time.monotonic()
            except sqlite3.Error:
                if not live_ready or time.monotonic() - authorized_at > 30:
                    raise
                snapshot, events = None, []
            if snapshot is not None:
                await websocket.send_json({"type": "snapshot", **snapshot})
                cursor = snapshot["cursor"]
            for event in events:
                await websocket.send_json({**event, "replay": not live_ready})
                cursor = event["cursor"]
            if len(events) == 250:
                continue
            if not live_ready:
                await websocket.send_json({"type": "ready", "service_id": service_id})
                live_ready = True
            if service_id == session_state.current_service_id:
                state = session_state.caption_status().caption_state
                interim = dict(live_passages.interim)
                backlog = passage_backlog.get(service_id)
                if backlog and not any(interim.values()):
                    last = next(reversed(backlog.values()))
                    interim = {"id": last.id_text, "en": last.en_text}
                runtime = (state, interim, bool(backlog))
                if runtime != last_runtime:
                    await websocket.send_json({
                        "type": "interim", "service_id": service_id, **interim,
                        "status": state, "storage_pending": runtime[2],
                    })
                    last_runtime = runtime
            await asyncio.wait((disconnected,), timeout=0.30)
    except DomainError:
        await close_socket(websocket, 1008, "Service access unavailable.")
    except sqlite3.Error:
        await close_socket(websocket, 1013, "Caption history temporarily unavailable.")
    except (WebSocketDisconnect, RuntimeError):
        pass
    finally:
        manager.disconnect_reader(websocket)
        disconnected.cancel()
        await asyncio.gather(disconnected, return_exceptions=True)


async def attempt_archive_handoff() -> None:
    """Only explicit booth shutdown relinquishes the live archive lease."""
    archive = getattr(app.state, "archive", None)
    if archive is not None:
        try:
            await asyncio.to_thread(archive.finish)
        except Exception:
            logger.warning("Archive handoff pending. Check Sync archive after shutdown.")


async def close_at_cutoff() -> None:
    while True:
        try:
            async with service_controls_lock:
                if pending_end is not None:
                    service_id, action_id, expected, interrupted = pending_end
                    await _end_durable(service_id, action_id, expected, interrupted=interrupted)
                await asyncio.to_thread(store.close_due_days)
        except (sqlite3.Error, DomainError, HTTPException):
            logger.warning("Could not reconcile automatic day closure.")
        await asyncio.sleep(2 if pending_end is not None else 15)


def lookup_clip(service_id: str, passage_id: str, context: int = 0) -> PassageClip | tuple[bytes, str] | None:
    detail = store.passage_detail(service_id, passage_id)
    ranges = detail["audio_ranges"]
    result = passage_clip(service_id, ranges, context)
    if result is None and ranges and service_id == session_state.current_service_id and session_state.soniox_activated:
        return b"", "pending"
    return result


def export_service_subtitles(service_id: str) -> None:
    try:
        export_subtitles(store.snapshot(service_id))
    except (OSError, ValueError, sqlite3.Error):
        logger.warning("Sealed subtitle exports need recovery.")


def recover_local_artifacts(service_ids: set[str], *, recheck_ready: bool = False) -> None:
    recover_recordings(service_ids, recheck_ready=recheck_ready)
    for service_id in service_ids:
        export_service_subtitles(service_id)


def _provider_status(now: float) -> dict | None:
    if not session_state.soniox_activated:
        return None
    # Compare the last delivered frame with actual capture. Silence alone, or an
    # old caption timestamp, is never sufficient evidence of a delayed stream.
    delivered = session_state.last_captured_sent_at
    latest = session_state.audio_last_received_ts
    if delivered is None:
        backlog = max(0.0, latest - session_state.session_start_ts) if session_state.session_start_ts else 0.0
    else:
        backlog = max(0.0, time.monotonic() - delivered - max(0.0, now - latest))
    return {
        "last_audio_sent_at": session_state.last_audio_sent_at,
        "last_caption_at": session_state.last_caption_at,
        "audio_backlog_seconds": round(backlog, 2),
        "delayed": now - latest < 5 and backlog >= 1.5,
    }


def _booth_snapshot(include_passages: bool) -> dict:
    snapshot = store.status(RUN_ID)
    current = snapshot["service"]
    service_id = current["service_id"] if current else None
    runtime = session_state.caption_status().model_dump()
    state = current["state"] if current else runtime["caption_state"]
    if state == "live":
        state = runtime["caption_state"]
    services = sorted(store.services(RUN_ID, include_service_day=True), key=lambda item: item["created_at"])
    production = {item["service_id"]: item for item in services if item["state"] != "prepared"}
    inventory = store.capture_inventory(set(production))
    exporting = session_state.exporting_services()
    startup = getattr(app.state, "recovery_task", None)
    records = [{**item, "service_name": production[item["service_id"]]["name"]}
               for item in recording_status(set(production))]
    outcomes = {}
    for sid, service in production.items():
        outcome = recording_outcome(
            service, [record for record in records if record["service_id"] == sid], inventory[sid],
            exporting=sid in exporting or (startup is not None and not startup.done()),
            capture_error=session_state.recording_error if sid == session_state.current_service_id else None,
        )
        if service["state"] in {"ended", "interrupted"}:
            outcome["subtitles"] = subtitle_status(sid) or {"state": "pending"}
        outcomes[sid] = outcome

    receipts = {"text": "unavailable", "eligibility": "unavailable", "audio": "unavailable"}
    if service_id and current["state"] == "ended":
        receipts = archive_transfer.booth_handoff(service_id)

    now = time.time()
    service_day = snapshot.get("service_day") or {}
    safe = (not session_state.soniox_activated and not session_state.recording_error
            and all(result["state"] == "ready" for result in outcomes.values())
            and (not production or service_day.get("closed_at") is not None or state == "interrupted"))

    return {
        **snapshot,
        "service_day_id": snapshot["day"],
        "service_id": service_id,
        "service_name": current["name"] if current else None,
        "services": services,
        "sequence": snapshot["sequence"],
        "state": state,
        "admission": "open" if current and current["state"] == "live" else "closed",
        "local_safe": safe,
        "recording": outcomes.get(service_id),
        "recording_outcomes": list(outcomes.values()),
        "recordings": records,
        "handoff": receipts,
        "captions": runtime,
        "interim": dict(live_passages.interim) if service_id == session_state.current_service_id else {"id": "", "en": ""},
        "passages": store.snapshot(service_id)["passages"] if include_passages and service_id else [],
        "storage_pending": bool(passage_backlog.get(service_id)),
        "observed_at": now,
        "rehearsal_active": rehearsal_active(),
        "provider": _provider_status(now),
        "input": {
            "index": session_state.audio_device_index, "channels": session_state.audio_device_channels,
            "sample_rate": session_state.audio_device_framerate, "last_frame_at": session_state.audio_last_received_ts,
            "signal": session_state.audio_signal if now - session_state.audio_last_received_ts < 5 else "unavailable",
        },
        **manager.listener_counts(),
        "active_admins": len(manager.admin_connections),
    }


async def service_status(*, include_passages: bool) -> dict:
    return await asyncio.to_thread(_booth_snapshot, include_passages)


@app.get("/api/admin/service-status", dependencies=[Depends(verify_admin)])
async def admin_service_status() -> dict:
    return await service_status(include_passages=True)


@app.get("/api/admin/samples/{sample_id}", dependencies=[Depends(verify_admin)])
async def get_admin_sample(sample_id: str) -> FileResponse:
    try:
        path = audio_sample_path(sample_id)
    except ValueError as error:
        raise HTTPException(404, "Sample unavailable.") from error
    if sample_id not in list_audio_samples() or not path.is_file():
        raise HTTPException(404, "Sample unavailable.")
    return FileResponse(path, headers={"Cache-Control": "private, no-store"})


@app.get("/api/admin/services/{service_id}/subtitles/{language}", dependencies=[Depends(verify_admin)])
def get_admin_subtitles(service_id: str, language: Literal["id", "en"]) -> FileResponse:
    try:
        path = subtitle_path(service_id, language)
    except ValueError:
        path = None
    if path is None:
        raise HTTPException(404, "Sealed subtitle file unavailable.")
    return FileResponse(path, filename=path.name, media_type="text/plain", headers={"Cache-Control": "private, no-store"})


@app.get("/api/verifier/services/{service_id}/live-status")
async def verifier_live_status(service_id: str, request: Request) -> dict:
    await asyncio.to_thread(store.verifier_assignment, verifier_identity(request), service_id)
    if session_state.current_service_id == service_id:
        status = session_state.caption_status().caption_state
        interim = dict(live_passages.interim)
    else:
        service = (await asyncio.to_thread(store.snapshot, service_id))["service"]
        status = "ended" if service["state"] in {"ending", "ended", "interrupted"} else "standby"
        interim = {"id": "", "en": ""}
    return {"status": status, "interim": interim, "storage_pending": bool(passage_backlog.get(service_id))}


@app.get("/api/booth-ready")
async def booth_ready(request: Request) -> JSONResponse:
    """nginx admits only an anonymous Viewer GET. Never report D1 as live health."""
    headers = {"Cache-Control": "no-store"}
    if request.headers.get("x-harmoni-origin") != "viewer":
        return JSONResponse({}, status_code=404, headers=headers)
    if (request.url.query or any(h in request.headers for h in ("cookie", "authorization", "transfer-encoding"))
            or request.headers.get("content-length", "0") != "0" or await request.body()):
        return JSONResponse({}, status_code=400, headers=headers)
    if getattr(app.state, "hosting_draining", False):
        status = "OFFLINE"
    elif not getattr(app.state, "viewer_ready", False):
        status = "SYNCING"
    else:
        status = "SERVING"
    return JSONResponse({"status": status}, headers=headers)


@app.get("/health/probe")
async def probe() -> dict:
    return {"status": "online", "run_id": RUN_ID, "protocol": 2}


async def verify_local(request: Request, authorization: str | None = Header(None)) -> None:
    client = request.client
    try:
        is_loopback = client is not None and ipaddress.ip_address(client.host).is_loopback
    except ValueError:
        is_loopback = False
    # Local management is never forwarded by nginx. Reject proxied requests
    # independently, even if the loopback proxy itself is the socket peer.
    proxy_headers = {"forwarded", "x-forwarded-for", "x-forwarded-host", "x-forwarded-proto", "cf-connecting-ip"}
    if (not LOCAL_TOKEN or not is_loopback or proxy_headers.intersection(request.headers)
            or not authorization or not secrets.compare_digest(
                authorization.encode(), f"Bearer {LOCAL_TOKEN}".encode(),
            )):
        raise HTTPException(404, "Local management unavailable.")


class LocalCommand(BaseModel):
    command: Literal["cancel_start", "close_day", "skip_ku2", "emergency_end", "drain", "retry_export"]
    run_id: str = Field(max_length=128)
    expected_sequence: int = Field(ge=0)
    service_id: str | None = Field(default=None, max_length=128)
    command_id: str = Field(min_length=1, max_length=128)
    public_admin_failed: bool = False
    local_admin_failed: bool = False
    resume_command_id: str | None = Field(default=None, max_length=128)


def local_journal(command_id: str, payload: str | None = None, result: dict | None = None) -> dict | None:
    with store.transaction() as db:
        db.execute("""CREATE TABLE IF NOT EXISTS local_commands (
            command_id TEXT PRIMARY KEY, payload TEXT NOT NULL, result TEXT
        )""")
        existing = db.execute("SELECT * FROM local_commands WHERE command_id=?", (command_id,)).fetchone()
        if existing is not None:
            if payload is not None and existing["payload"] != payload:
                raise DomainError(409, "This command identifier is already in use.")
            if result is None:
                return json.loads(existing["result"]) if existing["result"] else {"status": "pending"}
            db.execute("UPDATE local_commands SET result=? WHERE command_id=?", (json.dumps(result), command_id))
        elif payload is not None:
            db.execute("INSERT INTO local_commands VALUES (?, ?, NULL)", (command_id, payload))
        return result


def local_request(command_id: str) -> LocalCommand | None:
    with store.connection() as db:
        row = db.execute("SELECT payload FROM local_commands WHERE command_id=?", (command_id,)).fetchone()
    return LocalCommand.model_validate_json(row["payload"]) if row else None


@app.get("/api/local/status", dependencies=[Depends(verify_local)])
async def local_status() -> dict:
    return await service_status(include_passages=False)


@app.get("/api/local/commands/{command_id}", dependencies=[Depends(verify_local)])
async def command_receipt(command_id: str) -> dict:
    result = await asyncio.to_thread(local_journal, command_id)
    if result is None:
        raise HTTPException(404, "Command receipt unavailable.")
    return result


app.include_router(make_service_router(
    store, verify_admin, None, lambda: RUN_ID,
    clip_provider=lookup_clip, email_delivery=hosted_store.email_delivery, resolve_suggestion=hosted_store.resolve_live_suggestion,
    invitation_authority=invitation_authority.request, verifier_base_url=verifier_origin,
    on_reader_resolved=lambda identity, phase: manager.reader_resolved(identity, phase),
))
app.include_router(make_hosted_router(hosted_store, producer_grants=load_producer_grants(),
                                      booth_handoff=archive_transfer.booth_handoff))


async def recover_service_day_recordings(service_id: str | None) -> None:
    await app.state.recovery_task
    await session_state.drain_exports()
    services = await asyncio.to_thread(store.services, RUN_ID, include_service_day=True)
    recoverable = {item["service_id"] for item in services if item["state"] in {"ended", "interrupted"}}
    if service_id and service_id not in recoverable:
        raise HTTPException(409, "The recording does not belong to this service day.")
    await asyncio.to_thread(recover_local_artifacts, recoverable, recheck_ready=True)


@app.post("/api/local/commands", dependencies=[Depends(verify_local)])
async def local_command(req: LocalCommand) -> dict:
    if req.run_id != RUN_ID:
        raise HTTPException(409, "Recheck the current Harmoni run.")
    async with service_controls_lock:
        payload = req.model_dump_json()
        previous = await asyncio.to_thread(local_journal, req.command_id, payload)
        if previous and previous.get("status") != "pending":
            return previous
        snapshot = await asyncio.to_thread(store.status, RUN_ID)
        current = snapshot["service"]
        if req.command == "retry_export":
            # This is a local, service-specific operation. It never closes the
            # day, waits for KU2, or redirects the active capture or connector.
            status = await service_status(include_passages=False)
            target = next((item for item in status["recording_outcomes"] if item["service_id"] == req.service_id), None)
            if (req.expected_sequence != status["sequence"] or not target or not target["retryable"]
                    or req.resume_command_id or not req.service_id or getattr(app.state, "hosting_draining", False)):
                raise HTTPException(409, "Refresh recording details. A verified, sealed source is required.")
            session_state.track_export(asyncio.create_task(asyncio.to_thread(
                recover_recordings, req.service_id, recheck_ready=True,
            )), req.service_id)
            # Acknowledgement confirms scheduling only. The same status checks
            # as normal export determine when this service is ready.
            result = {"status": "acknowledged", "command_id": req.command_id, "service_id": req.service_id}
            await asyncio.to_thread(local_journal, req.command_id, payload, result)
            return result
        if req.command == "emergency_end":
            if (not req.public_admin_failed or not req.local_admin_failed or not req.service_id
                    or not current or current["service_id"] != req.service_id):
                raise HTTPException(409, "Recheck both Admin routes and the named live service.")
            await asyncio.to_thread(store.begin_end, req.service_id, action_id=req.command_id,
                                    expected_sequence=req.expected_sequence)
            app.state.hosting_draining = True
            session_state.production_input_paused = True
            session_state.current_session_name = None
            result = {**await service_status(include_passages=False), "status": "accepted",
                      "requires_drain": True, "command_id": req.command_id}
            await asyncio.to_thread(local_journal, req.command_id, payload, result)
            return result
        if req.command == "drain" and req.resume_command_id:
            original = await asyncio.to_thread(local_request, req.resume_command_id)
            receipt = await asyncio.to_thread(local_journal, req.resume_command_id)
            if (not original or original.command != "emergency_end" or not receipt
                    or original.run_id != RUN_ID or not current or not req.service_id
                    or original.service_id != req.service_id or current["service_id"] != req.service_id
                    or req.expected_sequence != snapshot["sequence"]):
                raise HTTPException(409, "The confirmed emergency command no longer matches the booth state.")
            if receipt["status"] == "accepted" and current["state"] == "ending":
                await _end_durable(req.service_id, original.command_id, original.expected_sequence, interrupted=True)
            elif current["state"] != "interrupted":
                raise HTTPException(409, "The selected service is not awaiting emergency drain.")
            await stop_audio_ingest()
            await recover_service_day_recordings(req.service_id)
            await attempt_archive_handoff()
            result = {**await service_status(include_passages=False), "status": "acknowledged",
                      "command_id": original.command_id}
            await asyncio.to_thread(local_journal, original.command_id, original.model_dump_json(), result)
            response = {**result, "command_id": req.command_id}
            await asyncio.to_thread(local_journal, req.command_id, payload, response)
            return response
        if req.command == "cancel_start":
            # Admin Start takes the same lock. Either it already won and this
            # confirmation is stale, or admission closes before audio stops.
            # Leave the service day, prepared services and archive untouched.
            if (current is not None or req.service_id is not None or req.expected_sequence != snapshot["sequence"]
                    or session_state.caption_status().caption_state != "standby"
                    or getattr(app.state, "hosting_draining", False)):
                raise HTTPException(409, "Hosting changed. Check the current service before stopping Harmoni.")
            app.state.hosting_draining = True
            if getattr(app.state, "archive", None):
                await attempt_archive_handoff()
        elif req.command in {"close_day", "skip_ku2"}:
            if current is None and session_state.caption_status().caption_state == "standby":
                raise HTTPException(409, "No service has started. Check the current booth state.")
            if req.service_id != (current["service_id"] if current else None):
                raise HTTPException(409, "The named service has changed. Review the current service before finishing.")
            if session_state.soniox_activated:
                raise HTTPException(409, "End the live service in Admin first.")
            await asyncio.to_thread(
                store.close_day, RUN_ID, req.expected_sequence, req.command_id, skip=req.command == "skip_ku2",
            )
            app.state.hosting_draining = True
            await attempt_archive_handoff()
        elif snapshot["sequence"] != req.expected_sequence or session_state.soniox_activated:
            raise HTTPException(409, "Refresh the service state before retrying recording recovery.")
        if req.command == "drain":
            await recover_service_day_recordings(req.service_id)
        else:
            await stop_rehearsal_for_live_start()
            await stop_audio_ingest()
            await session_state.drain_exports()
        result = {**await service_status(include_passages=False), "status": "acknowledged",
                  "command_id": req.command_id}
        await asyncio.to_thread(local_journal, req.command_id, payload, result)
        return result
