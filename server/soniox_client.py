"""Stream the church audio input to Soniox and publish caption events."""

import asyncio
from collections.abc import AsyncIterable, AsyncIterator, Awaitable, Callable
import logging
import os
import time

from dotenv import load_dotenv
from soniox import AsyncSonioxClient
from soniox.realtime.async_stt import AsyncRealtimeSTTSession
from soniox.types import RealtimeSTTConfig, TranslationConfig

from audio_buffer import LIVE_AUDIO_MAX_AGE_SECONDS, QueuedAudio
from audio_samples import AudioSample, play_audio_sample_once
from audio_timeline import AudioTimeline
from models import ActiveSession, ConnectionManager

logger = logging.getLogger("harmoni")

load_dotenv()
SONIOX_API_KEY = os.getenv("SONIOX_API_KEY", "missing_key")
RETRY_DELAY_SECONDS = 5
KEEPALIVE_SECONDS = 5.0
SEND_TIMEOUT_SECONDS = 2.0


def _translation_config(sample_rate: int, channels: int) -> RealtimeSTTConfig:
    # Use the native PCM settings of the input and translate all speech to English.
    return RealtimeSTTConfig(
        model="stt-rt-v6",
        audio_format="pcm_s16le",
        sample_rate=sample_rate,
        num_channels=channels,
        language_hints=["id", "en"],
        language_hints_strict=False,
        enable_endpoint_detection=True,
        translation=TranslationConfig(
            type="one_way",
            target_language="en"
        ),
        context={
            "general": [
                {
                "key": "domain",
                "value": "Christianity"
                },
                {
                "key": "country",
                "value": "Singapore"
                },
                {
                "key": "area",
                "value": "Bukit Batok"
                }
            ],
            "terms": [
                "Bukit Batok",
                "Joseph Theo",
                "Yudi Jatmiko",
                "Victor Wibowo",
                "Claudia Pajow",
                "Martus Maleachi"
            ],
            "text": "Gereja Presbyterian Bukit Batok (GPBB) is a local church in the west side of Singapore named Bukit Batok. The church hosts Indonesian congregation from multiple background, such as university students, domestic workers, seaman, and senior families, among those in the working age as well. GPBB is a church with reformed theology, beliving in the one God, the Father almighty, creator of heaven and earth, and in Jesus Christ His only Son, our Lord, and in the Holy Spirit.",
            "translation_terms": [
                {
                "source": "GPBB",
                "target": "GPBB"
                },
                {
                "source": "paskah",
                "target": "Easter"
                },
                {
                "source": "natal",
                "target": "Christmas"
                },
                {
                "source": "pra-paskah",
                "target": "Lent"
                },
                {
                "source": "adven",
                "target": "Advent"
                },
                {
                "source": "saat teduh",
                "target": "quiet time"
                },
                {
                "source": "Rabu Abu",
                "target": "Ash Wednesday"
                },
                {
                "source": "Kamis Putih",
                "target": "Maundy Thursday"
                },
                {
                "source": "Jumat Agung",
                "target": "Good Friday"
                },
                {
                "source": "Sabtu Sunyi",
                "target": "Silent Saturday"
                },
                {
                "source": "Minggu Palma",
                "target": "Palm Sunday"
                },
                {
                "source": "Minggu Paskah",
                "target": "Easter Sunday"
                },
                {
                "source": "KU1",
                "target": "first service"
                },
                {
                "source": "KU2",
                "target": "second service"
                },
                {
                "source": "K2N",
                "target": "nurture group"
                },
                {
                "source": "K2M",
                "target": "discipleship group"
                }
            ]
        }
    )


async def _stream_captions(
    stream: AsyncRealtimeSTTSession,
    chunks: AsyncIterable[bytes],
    publish: Callable[[dict], Awaitable[None]],
    offset_ms: int,
    finish_requested: asyncio.Event,
    finish_timeout: float | None = None,
    timeline: AudioTimeline | None = None,
    close_input: Callable[[], Awaitable[None]] | None = None,
    live: ActiveSession | None = None,
) -> bool:
    async def send_audio() -> None:
        iterator = aiter(chunks)
        reading = asyncio.ensure_future(anext(iterator))
        try:
            while True:
                ready, _ = await asyncio.wait((reading,), timeout=KEEPALIVE_SECONDS)
                if not ready:
                    # Preserve the pending read while Soniox has no PCM to consume.
                    async with asyncio.timeout(SEND_TIMEOUT_SECONDS):
                        await stream.keep_alive()
                    continue
                try:
                    chunk = reading.result()
                except StopAsyncIteration:
                    return
                async with asyncio.timeout(SEND_TIMEOUT_SECONDS):
                    await stream.send_byte_chunk(chunk)
                if live is not None:
                    live.last_audio_sent_at = time.time()
                if timeline is not None:
                    timeline.sent(chunk)
                reading = asyncio.ensure_future(anext(iterator))
        finally:
            reading.cancel()
            await asyncio.gather(reading, return_exceptions=True)

    async def receive_text() -> bool:
        async for event in stream.receive_events():
            if event.error_code:
                logger.warning("Soniox API returned error code %s.", event.error_code)
                return False

            payload = event.model_dump(exclude_none=True)
            if live is not None and any(t.get("text", "").strip() for t in payload.get("tokens", [])):
                live.last_caption_at = time.time()
            for token in payload.get("tokens", []):
                if timeline is not None:
                    timeline.map_token(token, offset_ms)
                else:
                    for timestamp in ("start_ms", "end_ms"):
                        if timestamp in token:
                            token[timestamp] += offset_ms
            await publish(payload)
            if event.finished:
                return True
        return False

    # A closed upstream can end the reader while the sender is still awaiting
    # audio. These tasks only do async queue and WebSocket I/O.
    sender = asyncio.create_task(send_audio())
    receiver = asyncio.create_task(receive_text())
    finish = asyncio.create_task(finish_requested.wait())
    tasks = (sender, receiver, finish)
    try:
        completed, _ = await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
        for task in completed:
            task.result()
        if receiver in completed:
            return receiver.result()
        async with asyncio.timeout(finish_timeout):
            if finish in completed and not sender.done():
                if close_input is None:
                    sender.cancel()
                    await asyncio.gather(sender, return_exceptions=True)
                else:
                    await close_input()
                    await sender
            await stream.finish()
            return await receiver
    finally:
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)


def _make_soniox_client() -> AsyncSonioxClient:
    # Share the exact regional endpoint pair across checks, rehearsals and live
    # sessions. Never send a project key to an arbitrary URL from preferences.
    region = os.getenv("SONIOX_REGION", "jp")
    if region not in ("jp", "eu", "us", "in"):
        raise ValueError("Choose a supported Soniox project region.")
    domain = "soniox.com" if region == "us" else f"{region}.soniox.com"
    return AsyncSonioxClient(
        api_key=SONIOX_API_KEY,
        api_base_url=f"https://api.{domain}/v1",
        websocket_base_url=f"wss://stt-rt.{domain}/transcribe-websocket",
    )


async def translate_rehearsal_sample(
    sample: AudioSample,
    publish: Callable[[dict], Awaitable[None]],
    report_connected: Callable[[], Awaitable[None]],
    finish_requested: asyncio.Event,
    chunks: AsyncIterable[bytes] | None = None,
) -> None:
    """Translate one sample on its own connection without publishing to the live service."""
    await translate_rehearsal_audio(
        chunks if chunks is not None else play_audio_sample_once(sample),
        sample.stream.getframerate(), sample.stream.getnchannels(), publish, report_connected, finish_requested,
    )


async def translate_rehearsal_audio(
    chunks: AsyncIterable[bytes],
    sample_rate: int,
    channels: int,
    publish: Callable[[dict], Awaitable[None]],
    report_connected: Callable[[], Awaitable[None]],
    finish_requested: asyncio.Event,
) -> None:
    config = _translation_config(sample_rate, channels)
    async with _make_soniox_client() as client:
        if finish_requested.is_set():
            return
        async with client.realtime.stt.connect(config=config) as stream:
            if finish_requested.is_set():
                return
            await report_connected()
            finalized = await _stream_captions(
                stream, chunks, publish, 0, finish_requested, finish_timeout=5.0
            )
            if not finalized:
                raise ConnectionError("Soniox ended the rehearsal before sending final captions.")


async def soniox_translation_task(
    audio_queue: asyncio.Queue[QueuedAudio | bytes],
    manager: ConnectionManager,
    session: ActiveSession,
    finish_requested: asyncio.Event | None = None,
) -> None:
    """Maintain the upstream connection for a single active service."""
    finish_requested = finish_requested if finish_requested is not None else asyncio.Event()
    last_sequence = 0

    async def queued_audio(timeline: AudioTimeline) -> AsyncIterator[bytes]:
        nonlocal last_sequence
        last_expired = last_sequence
        while True:
            chunk = await audio_queue.get()
            audio_queue.task_done()
            if not chunk:
                if last_expired > last_sequence:
                    logger.warning("Live captions skipped %d delayed audio chunks at End.", last_expired - last_sequence)
                return
            if isinstance(chunk, QueuedAudio):
                if time.monotonic() - chunk.captured_at > LIVE_AUDIO_MAX_AGE_SECONDS:
                    last_expired = chunk.sequence
                    continue
                missed = chunk.sequence - last_sequence - 1
                if missed > 0:
                    timeline.mark_gap()
                    logger.warning("Live captions skipped %d delayed audio chunks.", missed)
                last_sequence = chunk.sequence
                yield chunk.pcm
                # The sender asks for the next chunk only after the prior send succeeds.
                session.last_captured_sent_at = chunk.captured_at
            else:
                yield chunk

    async def close_input() -> None:
        # The producer is paused. A FIFO marker lets the in-flight send and all
        # accepted frames finish before Soniox receives its end-of-stream.
        await audio_queue.put(b"")

    async def wait_to_retry() -> None:
        try:
            await asyncio.wait_for(finish_requested.wait(), RETRY_DELAY_SECONDS)
        except TimeoutError:
            pass

    async with _make_soniox_client() as client:
        while not finish_requested.is_set():
            if session.audio_device_index == -1:
                await wait_to_retry()
                continue

            try:
                logger.info("Connecting to Soniox...")
                config = _translation_config(session.audio_device_framerate, session.audio_device_channels)
                async with client.realtime.stt.connect(config=config) as stream:
                    if finish_requested.is_set():
                        return
                    offset_ms = int((time.time() - session.session_start_ts) * 1000) if session.session_start_ts else 0
                    timeline = AudioTimeline(session.audio_device_framerate, session.audio_device_channels)

                    session.soniox_connected = True
                    session.soniox_reconnecting = False
                    await manager.broadcast(session.caption_status_message())
                    await _stream_captions(
                        stream, queued_audio(timeline), manager.broadcast, offset_ms, finish_requested,
                        timeline=timeline,
                        close_input=close_input, live=session,
                    )
            except Exception as error:
                logger.warning("Soniox connection dropped (%s).", type(error).__name__)

            if finish_requested.is_set():
                return
            session.soniox_connected = False
            session.soniox_reconnecting = True
            await manager.broadcast(session.caption_status_message())
            await wait_to_retry()
