"""Open administrator-selected audio samples as seekable WAV streams."""

import asyncio
from collections.abc import AsyncIterator
from contextlib import ExitStack
from dataclasses import dataclass
from pathlib import Path
import shutil
import subprocess
from tempfile import TemporaryDirectory
import wave

import numpy as np


AUDIO_SAMPLES_DIR = Path(__file__).resolve().parents[1] / "audio_samples"


@dataclass
class AudioSample:
    stream: wave.Wave_read
    resources: ExitStack

    def close(self) -> None:
        self.resources.close()


def as_pcm16(raw_frames: bytes, sample_width: int) -> bytes:
    """Match Soniox's s16le input while keeping the source rate and channels."""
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


def audio_peaks(pcm: bytes, channels: int) -> tuple[float, ...]:
    """Return normalized Int16 peaks for the complete frames in this audio chunk."""
    frame_bytes = channels * 2
    end = len(pcm) - len(pcm) % frame_bytes
    if end == 0:
        return ()
    samples = np.frombuffer(memoryview(pcm)[:end], dtype="<i2").reshape(-1, channels)
    return tuple((np.abs(samples.astype(np.int32)).max(axis=0) / 32768).tolist())


async def play_audio_sample_once(sample: AudioSample) -> AsyncIterator[bytes]:
    """Yield one real-time pass over a sample, starting at its first frame."""
    audio = sample.stream
    audio.rewind()
    sample_width = audio.getsampwidth()
    bytes_per_second = sample_width * audio.getnchannels() * audio.getframerate()
    loop = asyncio.get_running_loop()
    next_chunk_time = loop.time()
    while raw_frames := audio.readframes(1024):
        await asyncio.sleep(max(0, next_chunk_time - loop.time()))
        yield as_pcm16(raw_frames, sample_width)
        next_chunk_time += len(raw_frames) / bytes_per_second


def list_audio_samples() -> list[str]:
    if not AUDIO_SAMPLES_DIR.is_dir():
        return []
    suffixes = {".wav", ".mp3"} if shutil.which("ffmpeg") else {".wav"}
    return sorted(
        path.name for path in AUDIO_SAMPLES_DIR.iterdir()
        if path.is_file() and path.suffix.lower() in suffixes
    )


def audio_sample_path(filename: str) -> Path:
    path = (AUDIO_SAMPLES_DIR / filename).resolve()
    if Path(filename).name != filename or path.parent != AUDIO_SAMPLES_DIR.resolve():
        raise ValueError("Select a file from the audio samples directory.")
    return path

def open_audio_sample(filename: str) -> AudioSample:
    path = audio_sample_path(filename)
    with ExitStack() as resources:
        if path.suffix.lower() == ".mp3":
            ffmpeg = shutil.which("ffmpeg")
            if ffmpeg is None:
                raise ValueError("FFmpeg is required to play an MP3 audio sample.")
            directory = resources.enter_context(TemporaryDirectory(prefix="harmoni-sample-"))
            decoded = Path(directory) / "sample.wav"
            result = subprocess.run(
                [ffmpeg, "-nostdin", "-v", "error", "-f", "mp3", "-i", str(path), "-map", "0:a:0",
                 "-c:a", "pcm_s16le", str(decoded)],
                capture_output=True,
            )
            if result.returncode:
                raise ValueError("Could not decode the MP3 audio sample.")
            path = decoded
        elif path.suffix.lower() != ".wav":
            raise ValueError("Select a WAV or MP3 audio sample.")

        try:
            audio = resources.enter_context(wave.open(str(path), "rb"))
        except (wave.Error, EOFError) as error:
            raise ValueError("Could not read the WAV audio sample.") from error
        if audio.getnframes() == 0:
            raise ValueError("The audio sample is empty.")
        return AudioSample(audio, resources.pop_all())
