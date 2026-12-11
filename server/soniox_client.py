"""Stream the church audio input to Soniox and publish caption events."""

import asyncio
import logging
import os
import time

from dotenv import load_dotenv
from soniox import AsyncSonioxClient
from soniox.realtime.async_stt import AsyncRealtimeSTTSession
from soniox.types import RealtimeSTTConfig, TranslationConfig

from models import ActiveSession, ConnectionManager

logger = logging.getLogger("harmoni")

load_dotenv()
SONIOX_API_KEY = os.getenv("SONIOX_API_KEY", "missing_key")
RETRY_DELAY_SECONDS = 5


def _translation_config(session: ActiveSession) -> RealtimeSTTConfig:
    # Use the native PCM settings of the input and translate all speech to English.
    return RealtimeSTTConfig(
        model="stt-rt-v6",
        audio_format="pcm_s16le",
        sample_rate=session.audio_device_framerate,
        num_channels=session.audio_device_channels,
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
    audio_queue: asyncio.Queue[bytes],
    manager: ConnectionManager,
    offset_ms: int,
    finish_requested: asyncio.Event,
) -> None:
    async def send_audio() -> None:
        while True:
            await stream.send_byte_chunk(await audio_queue.get())

    async def receive_text() -> None:
        async for event in stream.receive_events():
            if event.error_code:
                logger.warning("Soniox API error (%s): %s", event.error_code, event.error_message)
                return

            payload = event.model_dump(exclude_none=True)
            for token in payload.get("tokens", []):
                for timestamp in ("start_ms", "end_ms"):
                    if timestamp in token:
                        token[timestamp] += offset_ms
            await manager.broadcast(payload)
            if event.finished:
                return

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
        if finish in completed and receiver not in completed:
            sender.cancel()
            await asyncio.gather(sender, return_exceptions=True)
            await stream.finish()
            await receiver
    finally:
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)


async def soniox_translation_task(
    audio_queue: asyncio.Queue[bytes],
    manager: ConnectionManager,
    session: ActiveSession,
    finish_requested: asyncio.Event | None = None,
) -> None:
    """Maintain the upstream connection for a single active service."""
    finish_requested = finish_requested if finish_requested is not None else asyncio.Event()
    async with AsyncSonioxClient(
        api_key=SONIOX_API_KEY,
        api_base_url="https://api.jp.soniox.com/v1",
        websocket_base_url="wss://stt-rt.jp.soniox.com/transcribe-websocket",
    ) as client:
        while True:
            if session.audio_device_index == -1:
                await asyncio.sleep(RETRY_DELAY_SECONDS)
                continue

            try:
                logger.info("Connecting to Soniox...")
                async with client.realtime.stt.connect(config=_translation_config(session)) as stream:
                    # Discard buffered audio so a reconnect returns to the live edge.
                    while not audio_queue.empty():
                        audio_queue.get_nowait()
                    offset_ms = int((time.time() - session.session_start_ts) * 1000) if session.session_start_ts else 0

                    session.soniox_connected = True
                    session.soniox_reconnecting = False
                    await manager.broadcast(session.caption_status_message())
                    await _stream_captions(stream, audio_queue, manager, offset_ms, finish_requested)
            except Exception as error:
                logger.warning("Soniox connection dropped: %s", error)

            if finish_requested.is_set():
                return
            session.soniox_connected = False
            session.soniox_reconnecting = True
            await manager.broadcast(session.caption_status_message())
            await asyncio.sleep(RETRY_DELAY_SECONDS)
