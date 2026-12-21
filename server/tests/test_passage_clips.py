"""Verifiers replay the recorded passage at its original timing and level."""

import asyncio
from io import BytesIO
from pathlib import Path
import shutil
import wave

import numpy as np
import pytest

import audio_samples
import recording
from audio_buffer import LiveAudioBuffer, QueuedAudio
from audio_ingest import audio_ingest_task
from audio_timeline import AudioTimeline, CapturedChunk
from models import ActiveSession


SERVICE = "ku1"
FFMPEG = shutil.which("ffmpeg")


def clip_data(data: bytes) -> tuple[int, np.ndarray]:
    with wave.open(BytesIO(data), "rb") as audio:
        assert audio.getsampwidth() == 2
        frames = np.frombuffer(audio.readframes(audio.getnframes()), dtype="<i2")
        return audio.getframerate(), frames.reshape(-1, audio.getnchannels())


async def save_segment(rate: int, samples: np.ndarray) -> recording.AudioRecording:
    segment = recording.AudioRecording.open("KU1", rate, samples.shape[1], SERVICE)
    segment.write(samples.astype("<i2").tobytes())
    await segment.finish()
    return segment


def interval(segment: recording.AudioRecording, start: int, end: int) -> dict:
    return {"segment_id": segment.segment_id, "start_frame": start, "end_frame": end}


@pytest.fixture(autouse=True)
def use_wave_export(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(recording.shutil, "which", lambda _: None)


@pytest.mark.asyncio
async def test_real_sermon_capture_replays_exact_stereo_frames_between_words() -> None:
    caption_queue, visualization = LiveAudioBuffer(), asyncio.Queue(maxsize=1)
    sample = audio_samples.open_audio_sample("Khotbah Pdt. Martus.wav")
    a = sample.stream
    assert (a.getframerate(), a.getnchannels(), a.getsampwidth()) == (44100, 2, 2)
    original = a.readframes(20 * 1024)
    a.rewind()
    session = ActiveSession(
        audio_device_index="file:Khotbah Pdt. Martus.wav", current_session_name="KU1", current_service_id=SERVICE,
        soniox_activated=True,
    )
    capture = asyncio.create_task(audio_ingest_task(caption_queue, visualization, session, sample))
    timeline = AudioTimeline(44100, 2)
    try:
        for _ in range(20):
            chunk = await asyncio.wait_for(caption_queue.get(), 3)
            assert isinstance(chunk, QueuedAudio)
            timeline.sent(chunk.pcm)
            caption_queue.task_done()
    finally:
        session.stop_audio_ingest = True
        await asyncio.wait_for(capture, 3)
        await session.drain_exports()

    tokens = [timeline.map_token({"start_ms": start, "end_ms": end}, 0)
              for start, end in [(50, 120), (250, 380)]]
    ranges = [mapped for token in tokens for mapped in token["_audio_ranges"]]
    output, status = recording.passage_clip(SERVICE, ranges)
    rate, samples = clip_data(output)
    assert status == "ready"
    assert rate == 44100 and samples.shape == (14553, 2)
    assert samples.tobytes() == original[2205 * 4:16758 * 4]


@pytest.mark.asyncio
async def test_keep_pauses_and_unbalanced_stereo_at_source_level() -> None:
    source = np.array(
        [[12000, -3000]] * 4000 + [[0, 0]] * 8000 + [[-9000, 0]] * 4000, dtype="<i2",
    )
    segment = await save_segment(16000, source)
    before = segment.path.read_bytes()
    output, status = recording.passage_clip(SERVICE, [
        interval(segment, 0, 4000), interval(segment, 12000, 16000),
    ])
    rate, samples = clip_data(output)
    assert status == "ready" and rate == 16000 and len(samples) == rate
    np.testing.assert_array_equal(samples, source)
    assert segment.path.read_bytes() == before


@pytest.mark.asyncio
async def test_same_segment_clip_keeps_raw_audio_omitted_by_provider() -> None:
    source = np.arange(4800, dtype="<i2")[:, None]
    segment = await save_segment(16000, source)
    timeline = AudioTimeline(16000)
    timeline.sent(CapturedChunk(source[:1600].tobytes(), segment.segment_id, 0, 16000, 1, 0))
    timeline.mark_gap()
    timeline.sent(CapturedChunk(source[3200:].tobytes(), segment.segment_id, 3200, 16000, 1, 200))
    mapped = timeline.map_token({"start_ms": 50, "end_ms": 150}, 0)
    assert [(row["start_frame"], row["end_frame"]) for row in mapped["_audio_ranges"]] == [(800, 1600), (3200, 4000)]
    output, status = recording.passage_clip(SERVICE, mapped["_audio_ranges"])
    assert status == "ready"
    np.testing.assert_array_equal(clip_data(output)[1], source[800:4000])


@pytest.mark.asyncio
async def test_mixed_format_clip_preserves_pitch_duration_and_active_channels() -> None:
    mono_rate = 16000
    stereo_rate = 48000
    mono = np.rint(10000 * np.sin(2 * np.pi * 440 * np.arange(mono_rate) / mono_rate)).astype("<i2")
    stereo = np.column_stack((np.zeros(stereo_rate, dtype="<i2"),
                              np.rint(7000 * np.sin(2 * np.pi * 523 * np.arange(stereo_rate) / stereo_rate))))
    original = await save_segment(mono_rate, mono[:, None])
    next_input = await save_segment(stereo_rate, stereo)
    output, status = recording.passage_clip(SERVICE, [
        interval(original, 0, mono_rate), interval(next_input, 0, stereo_rate),
    ])
    rate, samples = clip_data(output)
    assert status == "ready" and rate == stereo_rate and samples.shape == (stereo_rate * 2, 2)
    np.testing.assert_array_equal(samples[:rate, 0], samples[:rate, 1])
    assert np.max(np.abs(samples[100:rate - 100, 0])) == pytest.approx(10000, abs=20)
    assert np.abs(np.fft.rfft(samples[:rate, 0])).argmax() == 440
    np.testing.assert_array_equal(samples[rate:], stereo)


@pytest.mark.asyncio
async def test_clip_reports_loss_and_respects_recorded_frames_and_context() -> None:
    source = np.arange(600, dtype="<i2")[:, None]
    segment = await save_segment(100, source)
    ranges = [interval(segment, 200, 400)]
    output, status = recording.passage_clip(SERVICE, ranges, 1)
    np.testing.assert_array_equal(clip_data(output)[1], source[100:500])
    assert status == "ready"
    more, status = recording.passage_clip(SERVICE, ranges, 3)
    np.testing.assert_array_equal(clip_data(more)[1], source)
    assert status == "ready"
    segment.path.write_bytes(source[:350].tobytes() + b"\x01")
    output, status = recording.passage_clip(SERVICE, ranges)
    assert status == "partial"
    np.testing.assert_array_equal(clip_data(output)[1], source[200:350])
    assert recording.passage_clip("ku2", ranges) is None


@pytest.mark.asyncio
async def test_playable_sections_remain_available_when_a_segment_is_missing() -> None:
    first = await save_segment(16000, np.full((800, 1), 10, dtype="<i2"))
    lost = await save_segment(44100, np.full((441, 2), 11, dtype="<i2"))
    last = await save_segment(16000, np.full((800, 1), 12, dtype="<i2"))
    lost.path.unlink()
    output, status = recording.passage_clip(SERVICE, [
        interval(first, 0, 800), interval(lost, 0, 441), interval(last, 0, 800),
    ])
    rate, samples = clip_data(output)
    assert status == "partial" and rate == 16000
    np.testing.assert_array_equal(samples[:, 0], [10] * 800 + [12] * 800)


@pytest.mark.skipif(FFMPEG is None, reason="MP3 conversion requires FFmpeg")
@pytest.mark.asyncio
async def test_private_rehearsal_mp3_decoding_and_lossless_clip_share_native_timing(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path,
) -> None:
    monkeypatch.setattr(recording.shutil, "which", lambda _: FFMPEG)
    rate = 44100
    frame_count = rate // 2
    source = audio_samples.open_audio_sample("Khotbah Pdt. Martus.wav")
    try:
        source.stream.setpos(rate * 5)
        samples = np.frombuffer(source.stream.readframes(frame_count), dtype="<i2").reshape(-1, 2)
    finally:
        source.close()
    segment = await save_segment(rate, samples)
    mp3 = segment.path.with_suffix(".mp3")
    if not mp3.is_file():
        pytest.skip("The installed FFmpeg does not provide MP3 encoding.")
    shutil.copyfile(mp3, tmp_path / "rehearsal.mp3")
    monkeypatch.setattr(audio_samples, "AUDIO_SAMPLES_DIR", tmp_path)
    rehearsal = audio_samples.open_audio_sample("rehearsal.mp3")
    try:
        assert (rehearsal.stream.getframerate(), rehearsal.stream.getnchannels()) == (rate, 2)
        chunks = [chunk async for chunk in audio_samples.play_audio_sample_once(rehearsal)]
    finally:
        rehearsal.close()
    decoded = np.frombuffer(b"".join(chunks), dtype="<i2").reshape(-1, 2)
    assert len(decoded) == frame_count
    assert np.corrcoef(samples[:, 0], decoded[:, 0])[0, 1] > 0.98
    output, status = recording.passage_clip(SERVICE, [interval(segment, 0, frame_count)])
    assert status == "ready"
    np.testing.assert_array_equal(clip_data(output)[1], samples)


@pytest.mark.asyncio
async def test_long_stereo_clip_is_bounded_for_private_archive_transfer() -> None:
    rate = 48000
    source = np.zeros((rate * 25, 2), dtype="<i2")
    segment = await save_segment(rate, source)
    result = recording.passage_clip(SERVICE, [interval(segment, 0, len(source))])
    assert result is not None
    assert result.headers() == {
        "X-Clip-Reason": "size_limit", "X-Clip-Requested-Ms": "25000", "X-Clip-Duration-Ms": "21845",
    }
    output, status = result
    assert status == "partial"
    assert len(output) <= recording.MAX_CLIP_BYTES
    assert len(clip_data(output)[1]) == (recording.MAX_CLIP_BYTES - 44) // 4
