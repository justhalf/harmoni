"""Exercise the test-recording ingest and recording export without audio hardware."""

import asyncio
from pathlib import Path
import shutil
import subprocess
import wave

import pytest

import audio_samples
import recording
from audio_ingest import audio_ingest_task
from models import ActiveSession


def write_sample(path: Path, sample_width: int, data: bytes) -> None:
    with wave.open(str(path), "wb") as audio:
        audio.setnchannels(1)
        audio.setsampwidth(sample_width)
        audio.setframerate(16000)
        audio.writeframes(data)


@pytest.mark.asyncio
@pytest.mark.parametrize(("sample_width", "source"), [(1, b"\x00\x80\xff"), (3, b"\xaa\x00\x80\xbb\x00\x00\xcc\x00\x7f")])
async def test_wav_samples_are_sent_as_signed_16_bit_pcm(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path, sample_width: int, source: bytes
) -> None:
    monkeypatch.setattr(audio_samples, "AUDIO_SAMPLES_DIR", tmp_path)
    write_sample(tmp_path / "sermon.wav", sample_width, source)
    session = ActiveSession(audio_device_index="file:sermon.wav")
    captions, visualizer = asyncio.Queue(), asyncio.Queue()
    ingest = asyncio.create_task(audio_ingest_task(captions, visualizer, session))
    try:
        expected = b"\x00\x80\x00\x00\x00\x7f"
        assert await asyncio.wait_for(captions.get(), 2) == expected
        assert await asyncio.wait_for(visualizer.get(), 2) == expected
    finally:
        session.stop_audio_ingest = True
        await asyncio.wait_for(ingest, 2)


@pytest.mark.skipif(shutil.which("ffmpeg") is None, reason="MP3 sample playback requires optional FFmpeg")
def test_mp3_sample_opens_and_rewinds(monkeypatch: pytest.MonkeyPatch, tmp_path: Path) -> None:
    monkeypatch.setattr(audio_samples, "AUDIO_SAMPLES_DIR", tmp_path)
    wav_file = tmp_path / "sermon.wav"
    mp3_file = tmp_path / "sermon.mp3"
    write_sample(wav_file, 2, b"\x01\x00" * 4096)
    subprocess.run(
        ["ffmpeg", "-nostdin", "-v", "error", "-i", str(wav_file), str(mp3_file)],
        check=True,
    )
    assert "sermon.mp3" in audio_samples.list_audio_samples()
    sample = audio_samples.open_audio_sample("sermon.mp3")
    try:
        first_frames = sample.stream.readframes(32)
        assert len(first_frames) == 64
        assert sample.stream.getframerate() == 16000
        assert sample.stream.getsampwidth() == 2
        sample.stream.rewind()
        assert sample.stream.readframes(32) == first_frames
    finally:
        sample.close()


@pytest.mark.asyncio
async def test_exports_keep_same_named_recordings_and_pcm_formats_separate(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    monkeypatch.setenv("AUDIO_SAVE_DIR", str(tmp_path))
    monkeypatch.delenv("HARMONI_RECORDINGS_DIR", raising=False)
    monkeypatch.setattr(recording.shutil, "which", lambda executable: None)
    session = ActiveSession(current_session_name="KU1", audio_device_framerate=44100, audio_device_channels=2)
    session.record_audio(b"\x01\x00" * 64)
    session.finish_recording()
    session.audio_device_framerate = 16000
    session.audio_device_channels = 1
    session.record_audio(b"\x02\x00" * 64)
    session.finish_recording()

    async with asyncio.timeout(2):
        while len(list(tmp_path.rglob("*.wav"))) != 2:
            await asyncio.sleep(0.01)
    exports = {}
    for path in tmp_path.rglob("*.wav"):
        with wave.open(str(path), "rb") as audio:
            exports[(audio.getframerate(), audio.getnchannels())] = audio.readframes(audio.getnframes())
    assert exports == {(44100, 2): b"\x01\x00" * 64, (16000, 1): b"\x02\x00" * 64}
