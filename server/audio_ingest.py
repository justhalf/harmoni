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
  - Drop-oldest queueing (Lesson #2): the live audio buffer and visualizer keep
    recent frames without blocking capture. Recording precedes provider queueing.
"""
import asyncio
import logging
import time

import numpy as np
import pyaudio
import soxr

from audio_samples import AudioSample, as_pcm16, audio_peaks, open_audio_sample
from audio_buffer import LiveAudioBuffer
from models import ActiveSession


logger = logging.getLogger("harmoni")

CHUNK = 1024
FORMAT = pyaudio.paInt16
RATE = 16000


def _resample_for_viz(data: bytes, channels: int, resampler: soxr.ResampleStream) -> bytes:
    """Follow one 16 kHz clock across packet boundaries, retaining input channels."""
    audio = np.frombuffer(data, dtype="<i2").astype(np.float32)
    if channels > 1:
        audio = audio.reshape(-1, channels)
    audio = resampler.resample_chunk(audio)
    return np.clip(audio, -32768, 32767).astype("<i2").tobytes()


def _matching_input(portaudio: pyaudio.PyAudio, session: ActiveSession) -> int:
    candidates = []
    for index in range(portaudio.get_device_count()):
        info = portaudio.get_device_info_by_index(index)
        host = portaudio.get_host_api_info_by_index(info["hostApi"])["name"]
        if (info["name"] == session.audio_device_name and host == session.audio_host_api
                and info["maxInputChannels"] == session.audio_device_channels
                and round(info["defaultSampleRate"]) == session.audio_device_framerate):
            candidates.append(index)
    if len(candidates) != 1:
        raise OSError("The selected audio endpoint is missing or ambiguous.")
    return candidates[0]


async def audio_ingest_task(
    queue_a: LiveAudioBuffer,
    queue_b: asyncio.Queue[bytes],
    session: ActiveSession,
    sample: AudioSample | None = None,
) -> None:
    """Recover the same physical input when PortAudio reports a disconnect."""
    while not session.stop_audio_ingest:
        had_error = await _ingest(queue_a, queue_b, session, sample)
        if not had_error or isinstance(session.audio_device_index, str):
            break
        await asyncio.sleep(1)


async def _ingest(
    queue_a: LiveAudioBuffer,
    queue_b: asyncio.Queue[bytes],
    session: ActiveSession,
    sample: AudioSample | None,
) -> bool:
    device_index = session.audio_device_index
    disabled = device_index == -1
    pyaudio_instance = None
    microphone = None
    had_error = False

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
            if session.audio_device_name and session.audio_host_api:
                device_index = _matching_input(pyaudio_instance, session)
                session.audio_device_index = device_index
            input_kwargs = {
                "format": FORMAT,
                "channels": session.audio_device_channels,
                "rate": session.audio_device_framerate,
                "input": True,
                "frames_per_buffer": CHUNK,
            }
            if device_index is not None:
                input_kwargs["input_device_index"] = device_index
            microphone = pyaudio_instance.open(**input_kwargs)
            rate = session.audio_device_framerate
            channels = session.audio_device_channels
            logger.info("Audio input started (%s channels at %s Hz).", channels, rate)

        resampler = soxr.ResampleStream(rate, RATE, channels, dtype="float32") if not disabled and rate != RATE else None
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
                data = as_pcm16(source_data, sample_width)

                # Keep the recording on a real-time clock, including at the loop boundary.
                remaining = next_chunk_time - time.perf_counter()
                if remaining > 0:
                    await asyncio.sleep(remaining)
                next_chunk_time += len(source_data) / (sample_width * channels * rate)
            else:
                # Leave C-level stream.read to finish when stop_audio_ingest changes.
                data = await asyncio.to_thread(microphone.read, CHUNK, exception_on_overflow=False)

            if session.stop_audio_ingest:
                break

            captured_at = time.monotonic()
            session.audio_last_received_ts = time.time()
            recorded = session.record_audio(data, session.audio_last_received_ts)
            if session.soniox_activated and not session.production_input_paused:
                queue_a.offer(recorded, captured_at)

            peaks = audio_peaks(data, channels)
            session.audio_input_levels = peaks
            session.audio_signal = "moving" if max(peaks, default=0.0) > 250 / 32768 else "quiet"
            rehearsal_queue = session.rehearsal_queue
            if rehearsal_queue is not None:
                if rehearsal_queue.full():
                    rehearsal_queue.get_nowait()
                    rehearsal_queue.task_done()
                rehearsal_queue.put_nowait(data)
            visualization = (
                await asyncio.to_thread(_resample_for_viz, data, channels, resampler)
                if resampler is not None else data
            )
            if visualization:
                if queue_b.full():
                    queue_b.get_nowait()
                    queue_b.task_done()
                queue_b.put_nowait(visualization)
    except Exception as error:
        had_error = True
        logger.warning("Audio input unavailable (%s).", type(error).__name__)
    finally:
        session.audio_signal = "unavailable"
        session.audio_input_levels = ()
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
    return had_error
