"""Audio ingest pipeline: reads from a local microphone and feeds two async queues.

Architecture:
  Microphone (PyAudio) → asyncio.to_thread(stream.read) → Queue A (Soniox) + Queue B (Admin visualizer)

Key design decisions (see lessons.md):
  - Cooperative shutdown (Lesson #1): The task checks `session.stop_audio_ingest` on
    every loop iteration. Never use task.cancel() because PyAudio's C-level stream.read()
    is a blocking call that segfaults if interrupted mid-execution.
  - Multi-channel passthrough (Lesson #4): Instead of downmixing stereo to mono with
    audioop (removed in Python 3.13), the raw multi-channel PCM is passed through to
    Soniox, which natively supports num_channels > 1 in RealtimeSTTConfig.
  - Drop-oldest queueing (Lesson #2): Both queues use a try/put_nowait pattern that pops
    the oldest chunk on QueueFull instead of blocking. This ensures Queue A (Soniox)
    is never starved by Queue B (visualizer) backpressure.
"""
import asyncio
import logging
import time

import numpy as np
import pyaudio
import soxr

from audio_samples import AudioSample, open_audio_sample
from models import ActiveSession


logger = logging.getLogger("harmoni")

CHUNK = 1024
FORMAT = pyaudio.paInt16
RATE = 16000


def _as_pcm16(raw_frames: bytes, sample_width: int) -> bytes:
    """Match Soniox's s16le input format while keeping the source rate and channels."""
    if sample_width == 1:
        samples = np.frombuffer(raw_frames, dtype=np.uint8).astype("<i2")
        return ((samples - 128) * 256).tobytes()
    if sample_width == 3:
        samples = np.frombuffer(raw_frames, dtype=np.uint8).reshape(-1, 3)
        return samples[:, 1:].tobytes()
    if sample_width == 4:
        samples = np.frombuffer(raw_frames, dtype="<i4")
        return (samples >> 16).astype("<i2").tobytes()
    return raw_frames


def _resample_for_viz(data: bytes, channels: int, sample_rate: int) -> bytes:
    """Downmix and resample a recording for the mono 16 kHz visualizer."""
    audio = np.frombuffer(data, dtype="<i2").astype(np.float32)
    if channels > 1:
        audio = audio.reshape(-1, channels).mean(axis=1)
    if sample_rate != RATE:
        audio = soxr.resample(audio, sample_rate, RATE)
    return np.clip(audio, -32768, 32767).astype("<i2").tobytes()


async def audio_ingest_task(
    queue_a: asyncio.Queue[bytes],
    queue_b: asyncio.Queue[bytes],
    session: ActiveSession,
    sample: AudioSample | None = None,
) -> None:
    """Stream a microphone or test recording to captions and the visualizer."""
    device_index = session.audio_device_index
    disabled = device_index == -1
    pyaudio_instance = None
    microphone = None

    try:
        if isinstance(device_index, str) and device_index.startswith("file:"):
            if sample is None:
                sample = await asyncio.to_thread(open_audio_sample, device_index.removeprefix("file:"))
            audio = sample.stream
            sample_width = audio.getsampwidth()
            channels = audio.getnchannels()
            rate = audio.getframerate()
            session.audio_device_channels = channels
            session.audio_device_framerate = rate
            next_chunk_time = time.perf_counter()
            logger.info("Audio sample started: %s (%s channels at %s Hz)", device_index, channels, rate)
        elif not disabled:
            pyaudio_instance = pyaudio.PyAudio()
            input_kwargs = {
                "format": FORMAT,
                "channels": session.audio_device_channels,
                "rate": RATE,
                "input": True,
                "frames_per_buffer": CHUNK,
            }
            if device_index is not None:
                input_kwargs["input_device_index"] = device_index
            microphone = pyaudio_instance.open(**input_kwargs)
            session.audio_device_framerate = RATE
            logger.info("Audio input started: %s (%s channels at %s Hz)", device_index, session.audio_device_channels, RATE)

        while not session.stop_audio_ingest:
            if disabled:
                await asyncio.sleep(0.1)
                continue

            if sample is not None:
                source_data = audio.readframes(CHUNK)
                if not source_data:
                    audio.rewind()
                    source_data = audio.readframes(CHUNK)
                if not source_data:
                    raise ValueError("The audio sample contains no frames.")
                data = _as_pcm16(source_data, sample_width)
                if rate != RATE or channels > 1:
                    visualization = await asyncio.to_thread(_resample_for_viz, data, channels, rate)
                else:
                    visualization = data

                # Keep the recording on a real-time clock, including at the loop boundary.
                remaining = next_chunk_time - time.perf_counter()
                if remaining > 0:
                    await asyncio.sleep(remaining)
                next_chunk_time += len(source_data) / (sample_width * channels * rate)
            else:
                # Leave C-level stream.read to finish when stop_audio_ingest changes.
                data = await asyncio.to_thread(microphone.read, CHUNK, exception_on_overflow=False)
                visualization = data

            if session.stop_audio_ingest:
                break

            session.audio_last_received_ts = time.time()
            if queue_a.full():
                queue_a.get_nowait()
            queue_a.put_nowait(data)
            if queue_b.full():
                queue_b.get_nowait()
            queue_b.put_nowait(visualization)
            session.record_audio(data)

            await asyncio.sleep(0.001)
    except Exception as error:
        logger.error("Audio ingest stopped: %s", error)
    finally:
        session.finish_recording()
        if microphone is not None:
            try:
                try:
                    microphone.stop_stream()
                finally:
                    microphone.close()
            except OSError as error:
                logger.warning("Could not close the audio input: %s", error)
        if pyaudio_instance is not None:
            pyaudio_instance.terminate()
        if sample is not None:
            sample.close()
