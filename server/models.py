"""Data models and connection management for the Harmoni live translation server.

Key design decisions:
- ActiveSession is a singleton holding all mutable server state (audio config,
  Soniox status, admin session tokens). It is NOT persisted; a server restart
  resets all state.
- ConnectionManager tracks waiting readers, caption sockets, admin dashboards,
  and admin audio visualizers separately.
"""
from pydantic import BaseModel, Field, PrivateAttr
from typing import Literal, Optional, List, Set, Dict, Union
from fastapi import WebSocket
from dataclasses import dataclass
from collections import OrderedDict
from collections.abc import Awaitable, Callable
from hashlib import sha256
from threading import Lock
from time import monotonic
import asyncio
import secrets
import os
import logging
from caption_history import CaptionHistory
from audio_timeline import CapturedChunk
from recording import AudioRecording

def get_jwt_secret() -> str:
    """Use a separate service secret, or ephemeral sessions on an unconfigured host."""
    return os.environ.get("HARMONI_JWT_SECRET") or secrets.token_urlsafe(48)

logger = logging.getLogger("harmoni")
BROWSER_SEND_TIMEOUT_SECONDS = 0.5
BROWSER_CLOSE_TIMEOUT_SECONDS = 0.2
# A visible Viewer resolves every five seconds. Drop a silent waiting tab
# after three missed polls without adding a second connection or heartbeat.
WAITING_READER_TTL = 15

class TranslationToken(BaseModel):
    """Represents a token mapped from Soniox output."""
    text: str
    is_final: bool
    language: str

CaptionState = Literal["standby", "starting", "live", "reconnecting", "ended"]


class CaptionStatus(BaseModel):
    soniox_activated: bool
    soniox_connected: bool
    caption_state: CaptionState
    session_started_at: Optional[float]


class CaptionSubscription(BaseModel):
    token: str
    is_admin: bool = False
    caption_history: bool = False
    caption_history_session: float | None = None
    caption_history_after: int | None = Field(default=None, ge=0)


class ActiveSession(BaseModel):
    """Mutable singleton holding all server-side session state.
    
    This model is NOT persisted. A server restart resets all fields to defaults.
    The admin_token is the public passphrase that clients use to connect via WebSocket.
    """
    admin_token: str = ""
    
    # Liveness monitoring: audio_last_received_ts is compared against time.time()
    # in the /health endpoint. If the gap exceeds 5 seconds, audio is considered dead.
    audio_last_received_ts: float = 0.0
    audio_signal: str = "unavailable"
    last_audio_sent_at: float | None = None
    last_caption_at: float | None = None
    last_captured_sent_at: float | None = None
    audio_input_levels: tuple[float, ...] = Field(default=(), exclude=True)
    rehearsal_queue: asyncio.Queue[bytes] | None = Field(default=None, exclude=True)
    soniox_connected: bool = False
    soniox_activated: bool = False  # True only when admin explicitly enables translation
    production_input_paused: bool = False
    soniox_reconnecting: bool = False
    current_session_name: Optional[str] = None # Captures the active "KU1" / "Custom" name for the recordings
    current_service_id: str | None = None
    recording_error: str | None = None
    session_start_ts: float = 0.0 # Absolute time.time() when the session started
    audio_device_index: Optional[Union[int, str]] = None
    audio_device_name: str | None = None
    audio_host_api: str | None = None
    audio_device_channels: int = 1
    # Sample rate is stored so Soniox knows what framerate the raw PCM input uses.
    audio_device_framerate: int = 16000
    # Cooperative shutdown flag for audio_ingest_task. Setting this to True causes
    # the ingest loop to break cleanly on the next iteration, avoiding segfaults
    # from cancelling a blocking PyAudio C-level read. See Lesson #1.
    stop_audio_ingest: bool = False
    jwt_secret: str = Field(default_factory=get_jwt_secret)
    model_config = {"arbitrary_types_allowed": True}
    _recording: AudioRecording | None = PrivateAttr(default=None)
    _exports: dict[asyncio.Task[None], str | None] = PrivateAttr(default_factory=dict)
    _segments: list[str] = PrivateAttr(default_factory=list)
    _note_capture: Callable[[str, tuple[str, ...], str | None], None] | None = PrivateAttr(default=None)

    def begin_recording(self, note_capture: Callable[[str, tuple[str, ...], str | None], None]) -> None:
        self.recording_error = None
        self._segments = []
        self._note_capture = note_capture

    def _note_segment(self, segment_id: str | None) -> None:
        if segment_id:
            self._segments.append(segment_id)
        if self._note_capture and self.current_service_id:
            # Only segment boundaries and the first failure touch SQLite. Keep the
            # recording loop independent of the database writer lock.
            task = asyncio.create_task(asyncio.to_thread(
                self._note_capture, self.current_service_id, (segment_id,) if segment_id else (), self.recording_error,
            ))
            self.track_export(task, self.current_service_id)

    async def seal_capture_inventory(self) -> None:
        if self._note_capture and self.current_service_id:
            # Idempotent final checkpoint, also covers a transient database error.
            await asyncio.to_thread(self._note_capture, self.current_service_id, tuple(self._segments), self.recording_error)

    def record_audio(self, data: bytes, captured_at: float | None = None) -> bytes:
        if self.current_session_name is None or not data:
            return data
        try:
            if self._recording is None:
                self._recording = AudioRecording.open(
                    self.current_session_name, self.audio_device_framerate, self.audio_device_channels,
                    self.current_service_id,
                )
                self._note_segment(self._recording.segment_id)
            recording = self._recording
            start_frame = recording.frames
            recording.write(data)
            if self.current_service_id and captured_at is not None:
                duration = (recording.frames - start_frame) / recording.sample_rate
                start_ms = round((captured_at - duration - self.session_start_ts) * 1000)
                return CapturedChunk(data, recording.segment_id, start_frame, recording.sample_rate,
                                     recording.channels, max(0, start_ms))
        except OSError as error:
            if not self.recording_error:
                self.recording_error = "Could not write the complete service recording."
                self._note_segment(None)
                logger.warning("The service recording writer failed (%s).", type(error).__name__)
        return data

    def finish_recording(self) -> None:
        if self._recording is None:
            return
        recording = self._recording
        self._recording = None
        try:
            self.track_export(recording.finish(), recording.service_id)
        except OSError as error:
            # The inventory and the last manifest still identify this segment.
            # A sealed service must recheck the original PCM before any retry.
            logger.warning("The service recording could not be flushed (%s).", type(error).__name__)

    def track_export(self, task: asyncio.Task[None], service_id: str | None) -> None:
        self._exports[task] = service_id
        task.add_done_callback(self._export_done)

    def exporting_services(self) -> set[str | None]:
        # gather() may finish before the event loop runs the cleanup callback.
        return {sid for task, sid in self._exports.copy().items() if not task.done()}

    def _export_done(self, task: asyncio.Task[None]) -> None:
        self._exports.pop(task, None)
        if not task.cancelled() and task.exception() is not None:
            # A background KU1 failure must not mark a later KU2 as failed.
            logger.warning("Recording verification needs attention (%s).", type(task.exception()).__name__)

    async def drain_exports(self) -> None:
        if self._exports:
            await asyncio.gather(*tuple(self._exports), return_exceptions=True)

    def caption_status(self) -> CaptionStatus:
        state: CaptionState
        if not self.soniox_activated:
            state = "ended" if self.session_start_ts else "standby"
        elif self.soniox_connected:
            state = "live"
        else:
            state = "reconnecting" if self.soniox_reconnecting else "starting"

        return CaptionStatus(
            soniox_activated=self.soniox_activated,
            soniox_connected=self.soniox_connected,
            caption_state=state,
            session_started_at=self.session_start_ts or None,
        )

    def caption_status_message(self) -> dict:
        return {"type": "status", **self.caption_status().model_dump()}
    
@dataclass
class ConnectionManager:
    """Manages the connected React WebSocket clients."""
    active_connections: Set[WebSocket]
    admin_connections: Set[WebSocket]
    admin_viz_connections: Set[WebSocket]

    def __init__(self):
        self.active_connections = set()
        self.admin_connections = set()
        self.admin_viz_connections = set()
        # HTTP resolution and booth status run in worker threads, while live
        # sockets join on the event loop. Never retain a raw reader cookie.
        self._reader_lock = Lock()
        self._waiting: OrderedDict[bytes, float] = OrderedDict()
        self._reader_sockets: dict[WebSocket, bytes] = {}
        self._caption_stream_lock = asyncio.Lock()
        self._caption_history = CaptionHistory()
        self.caption_observer: Callable[[dict], Awaitable[None]] | None = None

    def _expire_waiting(self, now: float) -> None:
        while self._waiting and next(iter(self._waiting.values())) <= now:
            self._waiting.popitem(last=False)

    def reader_resolved(self, identity: str, phase: str) -> None:
        # Retain a waiting reader through the brief handoff to the live socket.
        if phase == "live":
            return
        key = sha256(identity.encode()).digest()
        with self._reader_lock:
            now = monotonic()
            self._expire_waiting(now)
            self._waiting.pop(key, None)
            if phase == "waiting":
                self._waiting[key] = now + WAITING_READER_TTL

    def connect_reader(self, websocket: WebSocket, identity: str) -> None:
        key = sha256(identity.encode()).digest()
        with self._reader_lock:
            self._waiting.pop(key, None)
            self._reader_sockets[websocket] = key

    def disconnect_reader(self, websocket: WebSocket) -> None:
        with self._reader_lock:
            self._reader_sockets.pop(websocket, None)

    def revoke_readers(self) -> tuple[WebSocket, ...]:
        with self._reader_lock:
            sockets = tuple(self._reader_sockets)
            self._reader_sockets.clear()
            self._waiting.clear()
            return sockets

    def listener_counts(self) -> dict[str, int]:
        with self._reader_lock:
            self._expire_waiting(monotonic())
            live = set(self._reader_sockets.values())
            waiting = len(self._waiting.keys() - live)
        return {
            "active_clients": len(self.active_connections) + len(live) + waiting,
            "waiting_clients": waiting,
        }

    async def connect_caption_stream(
        self,
        websocket: WebSocket,
        session: ActiveSession,
        subscription: CaptionSubscription,
    ) -> bool:
        # Publish the starting snapshot and then enroll the socket under the same
        # lock as live broadcast, so no packets can slip between those steps.
        async with self._caption_stream_lock:
            if session.current_service_id:
                await self._close_browser(websocket, 1008, "Refresh Harmoni to follow this service.")
                return False
            if not subscription.token or subscription.token != session.admin_token:
                await self._close_browser(websocket, 1008, "Invalid session token.")
                return False
            status = session.caption_status_message()
            history = None
            if subscription.caption_history and not subscription.is_admin:
                history = self._caption_history.snapshot(
                    status["session_started_at"],
                    subscription.caption_history_session,
                    subscription.caption_history_after,
                )
            if not await self._send_to_browser(websocket, status):
                return False
            if history is not None and not await self._send_to_browser(websocket, history):
                return False
            await self.connect(websocket, subscription.is_admin)
            return True

    async def connect_admin_captions(self, websocket: WebSocket, session: ActiveSession) -> None:
        async with self._caption_stream_lock:
            status = session.caption_status_message()
            history = self._caption_history.snapshot(status["session_started_at"], None, None)
            if not await self._send_to_browser(websocket, status) or not await self._send_to_browser(websocket, history):
                raise ConnectionError("The Admin caption socket closed during initial delivery.")
            await self.connect(websocket, is_admin=True)

    @staticmethod
    async def _close_browser(websocket: WebSocket, code: int, reason: str) -> None:
        try:
            async with asyncio.timeout(BROWSER_CLOSE_TIMEOUT_SECONDS):
                await websocket.close(code=code, reason=reason)
        except Exception:
            pass

    async def _send_to_browser(self, websocket: WebSocket, message: bytes | dict) -> bool:
        try:
            async with asyncio.timeout(BROWSER_SEND_TIMEOUT_SECONDS):
                if isinstance(message, bytes):
                    await websocket.send_bytes(message)
                else:
                    await websocket.send_json(message)
            return True
        except TimeoutError:
            await self._close_browser(websocket, 1013, "Live connection stalled. Reconnect to catch up.")
        except Exception:
            pass
        return False

    async def _broadcast_to_browsers(self, connections: set[WebSocket], message: bytes | dict) -> None:
        peers = tuple(connections)
        results = await asyncio.gather(*(self._send_to_browser(peer, message) for peer in peers))
        connections.difference_update(peer for peer, sent in zip(peers, results) if not sent)

    async def _broadcast_health_to_admins(self):
        message = {
            "type": "health",
            **self.listener_counts(),
            "active_admins": len(self.admin_connections)
        }
        await self._broadcast_to_browsers(self.admin_connections, message)

    async def connect(self, websocket: WebSocket, is_admin: bool = False):
        if is_admin:
            self.admin_connections.add(websocket)
            logger.info(f"Admin connected. Total admins: {len(self.admin_connections)}")
        else:
            self.active_connections.add(websocket)
            logger.info(f"Client connected. Total clients: {len(self.active_connections)}")
        await self._broadcast_health_to_admins()

    def disconnect(self, websocket: WebSocket, is_admin: bool = False):
        if is_admin and websocket in self.admin_connections:
            self.admin_connections.remove(websocket)
            logger.info(f"Admin disconnected. Total admins: {len(self.admin_connections)}")
        elif not is_admin and websocket in self.active_connections:
            self.active_connections.remove(websocket)
            logger.info(f"Client disconnected. Total clients: {len(self.active_connections)}")
            
        try:
            loop = asyncio.get_running_loop()
            loop.create_task(self._broadcast_health_to_admins())
        except Exception:
            pass

    async def connect_viz(self, websocket: WebSocket):
        self.admin_viz_connections.add(websocket)

    def disconnect_viz(self, websocket: WebSocket):
        self.admin_viz_connections.discard(websocket)

    async def kick_unauthorized(self):
        """Forcefully disconnect all standard client connections. Admins are immune.
        
        Uses WebSocket close code 1008 (Policy Violation). The client-side onclose
        handler checks for code 1008 and suppresses auto-reconnect, instead clearing
        the session token and returning to the passphrase prompt. See Lesson #8.
        """
        peers = tuple(self.active_connections)
        await asyncio.gather(*(self._close_browser(peer, 1008, "Token revoked") for peer in peers))
        self.active_connections.difference_update(peers)
        logger.info("Kicked %d clients. Active clients: %d", len(peers), len(self.active_connections))

    async def broadcast(self, message: dict):
        """Send a JSON event to a stable snapshot of live caption sockets."""
        if self.caption_observer is not None:
            await self.caption_observer(message)
        if "tokens" in message:
            message = {**message, "tokens": [
                {key: value for key, value in token.items() if key not in {"_audio_ranges", "_audio_gap"}}
                for token in message["tokens"]
            ]}
        async with self._caption_stream_lock:
            message = self._caption_history.observe(message)
            await asyncio.gather(
                self._broadcast_to_browsers(self.active_connections, message),
                self._broadcast_to_browsers(self.admin_connections, message),
            )

    async def broadcast_audio(self, chunk: bytes):
        """Fan-out binary audio PCM chunk to all admin dashboard visualizers."""
        await self._broadcast_to_browsers(self.admin_viz_connections, chunk)
