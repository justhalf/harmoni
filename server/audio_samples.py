"""Open administrator-selected audio samples as seekable WAV streams."""

from contextlib import ExitStack
from dataclasses import dataclass
from pathlib import Path
import shutil
import subprocess
from tempfile import TemporaryDirectory
import wave


AUDIO_SAMPLES_DIR = Path(__file__).resolve().parents[1] / "audio_samples"


@dataclass
class AudioSample:
    stream: wave.Wave_read
    resources: ExitStack

    def close(self) -> None:
        self.resources.close()


def list_audio_samples() -> list[str]:
    if not AUDIO_SAMPLES_DIR.is_dir():
        return []
    suffixes = {".wav", ".mp3"} if shutil.which("ffmpeg") else {".wav"}
    return sorted(
        path.name for path in AUDIO_SAMPLES_DIR.iterdir()
        if path.is_file() and path.suffix.lower() in suffixes
    )


def open_audio_sample(filename: str) -> AudioSample:
    path = (AUDIO_SAMPLES_DIR / filename).resolve()
    if Path(filename).name != filename or path.parent != AUDIO_SAMPLES_DIR.resolve():
        raise ValueError("Select a file from the audio samples directory.")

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
