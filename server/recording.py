"""Record and export stable per-source PCM segments."""

import asyncio
from dataclasses import dataclass
from datetime import datetime
import logging
import os
from pathlib import Path
import re
import shutil
import subprocess
import time
from typing import BinaryIO
from uuid import uuid4
import wave


logger = logging.getLogger("harmoni")
RECORDING_FLUSH_INTERVAL = 10.0


@dataclass
class AudioRecording:
    path: Path
    sample_rate: int
    channels: int
    file: BinaryIO
    last_flush: float

    @classmethod
    def open(cls, session_name: str, sample_rate: int, channels: int) -> "AudioRecording":
        started_at = datetime.now()
        name = re.sub(r'[<>:"/\\|?*\x00-\x1f]', "_", session_name).strip(" .")[:80] or "service"
        directory = Path(os.environ.get("AUDIO_SAVE_DIR", "audio_recordings")) / f"{started_at:%Y-%m-%d}"
        directory.mkdir(parents=True, exist_ok=True)
        path = directory / f"recording-{name}-{started_at:%H-%M-%S}-{uuid4().hex[:8]}.pcm"
        recording = cls(path, sample_rate, channels, path.open("xb"), time.monotonic())
        logger.info("Recording to %s", path)
        return recording

    def write(self, data: bytes) -> None:
        self.file.write(data)
        now = time.monotonic()
        if now - self.last_flush >= RECORDING_FLUSH_INTERVAL:
            self.file.flush()
            self.last_flush = now

    def finish(self) -> None:
        # Close the writer before the background export can read the last frames.
        self.file.close()
        asyncio.create_task(asyncio.to_thread(self._export))

    def _export(self) -> None:
        try:
            ffmpeg = shutil.which("ffmpeg")
            if ffmpeg and self._export_mp3(ffmpeg):
                return
            self._export_wav()
        except (OSError, wave.Error) as error:
            logger.error("Error exporting %s: %s", self.path, error)

    def _export_mp3(self, ffmpeg: str) -> bool:
        output = self.path.with_suffix(".mp3")
        temporary = output.with_suffix(".mp3.part")
        try:
            result = subprocess.run(
                [
                    ffmpeg, "-nostdin", "-y",
                    "-f", "s16le", "-ar", str(self.sample_rate), "-ac", str(self.channels),
                    "-i", str(self.path),
                    "-codec:a", "libmp3lame", "-qscale:a", "2", "-f", "mp3", str(temporary),
                ],
                capture_output=True,
                text=True,
            )
            if result.returncode != 0:
                logger.warning("MP3 export failed for %s: %s", self.path, result.stderr)
                return False
            temporary.replace(output)
            logger.info("Exported %s", output)
            return True
        finally:
            temporary.unlink(missing_ok=True)

    def _export_wav(self) -> None:
        output = self.path.with_suffix(".wav")
        temporary = output.with_suffix(".wav.part")
        try:
            with self.path.open("rb") as pcm, wave.open(str(temporary), "wb") as wav:
                wav.setnchannels(self.channels)
                wav.setsampwidth(2)
                wav.setframerate(self.sample_rate)
                for chunk in iter(lambda: pcm.read(64 * 1024), b""):
                    wav.writeframesraw(chunk)
            temporary.replace(output)
            logger.info("Exported %s", output)
        finally:
            temporary.unlink(missing_ok=True)
