"""Record, recover and replay indexed service PCM segments."""

import asyncio
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
import io
import json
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

import numpy as np
import soxr

from clip_result import PassageClip


logger = logging.getLogger("harmoni")
RECORDING_FLUSH_INTERVAL = 2.0
MAX_CLIP_SECONDS = 45
# Bound the size of each private WAV response, even for long stereo passages.
MAX_CLIP_BYTES = 4 * 1024 * 1024
MAX_CLIP_SAMPLE_RATE = 48000


def recording_root() -> Path:
    return Path(os.environ.get("HARMONI_RECORDINGS_DIR") or os.environ.get("AUDIO_SAVE_DIR", "audio_recordings")).resolve()


def _write_manifest(path: Path, metadata: dict) -> None:
    temporary = path.with_suffix(".part")
    with temporary.open("w", encoding="utf-8") as output:
        json.dump(metadata, output, ensure_ascii=False)
        output.flush()
        os.fsync(output.fileno())
    temporary.replace(path)


def _manifests() -> list[tuple[Path, dict]]:
    records = []
    for path in recording_root().glob("*/*.pcm.json"):
        try:
            with path.open(encoding="utf-8") as source:
                entry = json.load(source)
            if not isinstance(entry, dict):
                raise ValueError("Invalid recording manifest.")
            records.append((path, entry))
        except (OSError, ValueError):
            logger.warning("Could not read a recording manifest.")
    return records


def _has_export(manifest: Path, entry: dict) -> bool:
    name = entry.get("artifact")
    if not isinstance(name, str) or not name or Path(name).name != name:
        return False
    target = manifest.parent / name
    try:
        size = target.stat().st_size
        return target.is_file() and size > 0 and ("artifact_bytes" not in entry or entry["artifact_bytes"] == size)
    except OSError:
        return False


def _source_frames(path: Path, entry: dict) -> int:
    """Use the same PCM checks for offering a retry and performing the export."""
    if (not isinstance(entry.get("segment_id"), str) or not entry["segment_id"]
            or not isinstance(entry.get("started_at"), (int, float))
            or type(entry.get("channels")) is not int or entry["channels"] <= 0
            or type(entry.get("sample_rate")) is not int or entry["sample_rate"] <= 0
            or type(entry.get("frames")) is not int or entry["frames"] < 0
            or not path.is_file()):
        raise ValueError("Invalid PCM metadata or missing source.")
    with path.open("rb") as source:
        frames, remainder = divmod(os.fstat(source.fileno()).st_size, entry["channels"] * 2)
    # An interrupted writer may have complete frames beyond its last flush.
    if remainder or not frames or frames < entry["frames"] or (
        entry.get("state") != "recording" and frames != entry["frames"]
    ):
        raise ValueError("Unverified PCM frame boundary.")
    return frames


def recording_status(service_ids: set[str] | None = None) -> list[dict]:
    records = []
    for manifest, entry in _manifests():
        if not isinstance(entry.get("service_id"), str) or (
            service_ids is not None and entry["service_id"] not in service_ids
        ):
            continue
        record = {key: entry.get(key) for key in ("segment_id", "service_id", "state", "artifact", "error", "frames", "started_at")}
        if record["state"] == "ready" and not _has_export(manifest, entry):
            record.update(state="failed", error="Playable export is missing or incomplete.")
        if record["state"] != "ready":
            try:
                _source_frames(manifest.with_suffix(""), entry)
                record["raw_verified"] = True
            except (OSError, ValueError):
                record["raw_verified"] = False
        records.append(record)
    return records


def recording_outcome(
    service: dict, segments: list[dict], inventory: dict[str, str | None], *, exporting: bool,
    capture_error: str | None = None,
) -> dict:
    """Summarise the entire production service, including absent segments."""
    sealed = service["state"] in {"ended", "interrupted"}
    priority = {"failed": 5, "recoverable": 4, "recording": 3, "finalizing": 2, "ready": 1}
    row = max(segments, key=lambda item: priority.get(str(item.get("state")), 5), default={})
    result = {
        **row, "service_id": service["service_id"], "service_name": service["name"],
        "started_at": service["started_at"], "ended_at": service["ended_at"],
        "problem": None, "retryable": False, "error": None,
    }
    expected = inventory.keys() - {""}
    found = {s["segment_id"] for s in segments if isinstance(s.get("segment_id"), str)}
    failure = inventory.get("") or capture_error
    if failure or (sealed and (not segments or expected - found or len(found) != len(segments))):
        problem = "incomplete" if segments else "missing"
        return {**result, "state": "failed", "problem": problem,
                "error": failure or "One or more recording segments could not be verified."}
    if not sealed:
        state = row.get("state", "pending")
        if state in ("failed", "recoverable"):
            return {**result, "state": "failed", "problem": "incomplete", "error": row.get("error")}
        return {**result, "state": state if state != "ready" else "pending"}
    if exporting:
        return {**result, "state": "finalizing"}
    unfinished = [s for s in segments if s["state"] != "ready"]
    if not unfinished:
        return {**result, "state": "ready"}
    if all(s.get("raw_verified") for s in unfinished):
        return {**result, "state": "recoverable", "problem": "export", "retryable": True,
                "error": "Raw audio is available. Retry the export in Control Panel."}
    problem = "incomplete" if any(s["state"] == "ready" or s.get("raw_verified") for s in segments) else "missing"
    return {**result, "state": "failed", "problem": problem,
            "error": "Original recording could not be verified. Keep this PC on."}


@dataclass
class AudioRecording:
    path: Path
    sample_rate: int
    channels: int
    file: BinaryIO | None
    last_flush: float
    segment_id: str
    service_id: str | None
    started_at: float
    frames: int = 0

    @classmethod
    def open(
        cls, session_name: str, sample_rate: int, channels: int, service_id: str | None = None
    ) -> "AudioRecording":
        now = datetime.now(timezone(timedelta(hours=8)))
        name = re.sub(r'[<>:"/\\|?*\x00-\x1f]', "_", session_name).strip(" .")[:80] or "service"
        directory = recording_root() / f"{now:%Y-%m-%d}"
        directory.mkdir(parents=True, exist_ok=True)
        segment_id = uuid4().hex
        path = directory / f"recording-{name}-{now:%H-%M-%S}-{segment_id}.pcm"
        recording = cls(path, sample_rate, channels, path.open("xb"), time.monotonic(), segment_id, service_id, now.timestamp())
        if service_id:
            try:
                recording._manifest("recording")
            except Exception:
                if recording.file is not None:
                    recording.file.close()
                raise
        return recording

    def _manifest(self, state: str, *, artifact: Path | None = None, error: str | None = None) -> None:
        if self.service_id:
            _write_manifest(self.path.with_suffix(".pcm.json"), {
                "segment_id": self.segment_id, "service_id": self.service_id,
                "sample_rate": self.sample_rate, "channels": self.channels,
                "frames": self.frames, "started_at": self.started_at,
                "state": state, "artifact": artifact.name if artifact else None, "error": error,
                **({"artifact_bytes": artifact.stat().st_size} if artifact else {}),
            })

    def write(self, data: bytes) -> None:
        if self.file is None or self.file.write(data) != len(data):
            raise OSError("Incomplete PCM write.")
        self.frames += len(data) // (self.channels * 2)
        now = time.monotonic()
        if now - self.last_flush >= RECORDING_FLUSH_INTERVAL:
            self.file.flush()
            self._manifest("recording")
            self.last_flush = now

    def finish(self) -> asyncio.Task[None]:
        # Close the exact writer before background export can read its frames.
        if self.file is None:
            raise OSError("The PCM writer is already closed.")
        try:
            self.file.flush()
            if self.service_id:
                os.fsync(self.file.fileno())
        finally:
            self.file.close()
            self.file = None
        self._manifest("finalizing")
        return asyncio.create_task(asyncio.to_thread(self._export))

    def _export(self) -> None:
        try:
            if self.frames <= 0 or self.path.stat().st_size != self.frames * self.channels * 2:
                raise ValueError("PCM frame count does not match the recording manifest.")
            ffmpeg = shutil.which("ffmpeg")
            if ffmpeg and self._export_mp3(ffmpeg):
                output = self.path.with_suffix(".mp3")
            else:
                output = self._export_wav()
            self._manifest("ready", artifact=output)
        except (OSError, ValueError, subprocess.SubprocessError, wave.Error):
            logger.warning("A recording export could not be verified.")
            try:
                raw = self.path.stat().st_size == self.frames * self.channels * 2
            except OSError:
                raw = False
            self._manifest("recoverable" if raw else "failed", error="Playable export could not be verified.")

    def _export_mp3(self, ffmpeg: str) -> bool:
        output = self.path.with_suffix(".mp3")
        temporary = output.with_suffix(".mp3.part")
        try:
            result = subprocess.run(
                [
                    ffmpeg, "-nostdin", "-v", "error", "-y",
                    "-f", "s16le", "-ar", str(self.sample_rate), "-ac", str(self.channels),
                    "-i", str(self.path), "-codec:a", "libmp3lame", "-qscale:a", "2", "-f", "mp3", str(temporary),
                ],
                capture_output=True, timeout=900,
            )
            if result.returncode != 0 or not temporary.is_file() or not temporary.stat().st_size:
                return False
            checked = subprocess.run(
                [ffmpeg, "-nostdin", "-v", "error", "-f", "mp3", "-i", str(temporary),
                 "-map", "0:a:0", "-f", "null", "-"], capture_output=True, timeout=900,
            )
            if checked.returncode != 0:
                return False
            temporary.replace(output)
            return True
        except subprocess.TimeoutExpired:
            return False
        finally:
            temporary.unlink(missing_ok=True)

    def _export_wav(self) -> Path:
        output = self.path.with_suffix(".wav")
        temporary = output.with_suffix(".wav.part")
        try:
            with self.path.open("rb") as pcm, wave.open(str(temporary), "wb") as wav:
                wav.setnchannels(self.channels)
                wav.setsampwidth(2)
                wav.setframerate(self.sample_rate)
                for chunk in iter(lambda: pcm.read(64 * 1024), b""):
                    wav.writeframesraw(chunk)
            with wave.open(str(temporary), "rb") as checked:
                if (checked.getnframes(), checked.getframerate(), checked.getnchannels()) != (
                    self.frames, self.sample_rate, self.channels,
                ):
                    raise ValueError("WAV verification failed.")
            temporary.replace(output)
            return output
        finally:
            temporary.unlink(missing_ok=True)


def recover_recordings(service_id: str | set[str] | None = None, *, recheck_ready: bool = False) -> None:
    selected = {service_id} if isinstance(service_id, str) else service_id
    for manifest, entry in _manifests():
        if not isinstance(entry.get("service_id"), str) or (
            selected is not None and entry["service_id"] not in selected
        ):
            continue
        state = entry.get("state")
        if state == "ready" and (not recheck_ready or _has_export(manifest, entry)):
            continue
        path = manifest.with_suffix("")
        try:
            frames = _source_frames(path, entry)
            recording = AudioRecording(path, entry["sample_rate"], entry["channels"], None, time.monotonic(),
                                       entry["segment_id"], entry["service_id"], entry["started_at"], frames)
            recording._manifest("finalizing")
            recording._export()
        except (OSError, KeyError, TypeError, ValueError, ZeroDivisionError):
            _write_manifest(manifest, {**entry, "state": "failed", "error": "Original PCM source could not be verified."})


@dataclass(frozen=True)
class ClipSegment:
    path: Path
    rate: int
    channels: int
    readable: int
    start: int
    end: int

    def read(self, start: int, end: int) -> bytes:
        frame_width = self.channels * 2
        with self.path.open("rb") as source:
            source.seek(start * frame_width)
            data = source.read((end - start) * frame_width)
        return data[:len(data) - len(data) % frame_width]


def _clip_segments(service_id: str, ranges: list[dict]) -> tuple[list[ClipSegment], bool]:
    sources = {entry.get("segment_id"): (path.with_suffix(""), entry) for path, entry in _manifests()
               if entry.get("service_id") == service_id}
    bounds: dict[str, tuple[int, int]] = {}
    partial = False
    for interval in ranges:
        segment_id = interval.get("segment_id")
        start, end = interval.get("start_frame"), interval.get("end_frame")
        if not isinstance(segment_id, str) or not isinstance(start, int) or not isinstance(end, int) or end <= start or start < 0:
            partial = True
            continue
        first, last = bounds.get(segment_id, (start, end))
        # Token ranges leave gaps between words. The same raw capture segment is
        # continuous, so replay the source between the first and last mapped frames.
        bounds[segment_id] = min(first, start), max(last, end)

    segments = []
    for segment_id, (start, end) in bounds.items():
        try:
            path, entry = sources[segment_id]
            rate, channels = int(entry["sample_rate"]), int(entry["channels"])
            if rate <= 0 or channels <= 0:
                raise ValueError("Invalid PCM format.")
            readable = min(int(entry["frames"]), path.stat().st_size // (channels * 2))
            if readable <= start:
                partial = True
                continue
            segments.append(ClipSegment(path, rate, channels, readable, start, end))
            partial |= end > readable
        except (OSError, KeyError, TypeError, ValueError):
            partial = True
    return segments, partial


def _clip_pcm(data: bytes, segment: ClipSegment, rate: int, channels: int) -> bytes:
    if segment.rate == rate and segment.channels == channels:
        return data
    samples = np.frombuffer(data, dtype="<i2").reshape(-1, segment.channels)
    if segment.channels == 1 and channels == 2:
        samples = np.repeat(samples, 2, axis=1)
    elif segment.channels > 2:
        buses = [samples[:, offset::2] for offset in (0, 1)]
        # Multichannel capture has no speaker-position metadata. Fold adjacent
        # channel pairs into stereo, ignoring digitally silent inputs.
        folded = []
        for bus in buses:
            audible = bus[:, np.any(bus != 0, axis=0)]
            folded.append(audible.mean(axis=1) if audible.shape[1] else np.zeros(len(bus)))
        samples = np.column_stack(folded)
    if segment.rate != rate:
        samples = soxr.resample(samples.astype(np.float32), segment.rate, rate)
    return np.clip(np.rint(samples), -32768, 32767).astype("<i2").tobytes()


def passage_clip(service_id: str, ranges: list[dict], context_seconds: float = 0) -> PassageClip | None:
    segments, partial = _clip_segments(service_id, ranges)
    if not segments:
        return None
    rate = min(MAX_CLIP_SAMPLE_RATE, max(segment.rate for segment in segments))
    channels = min(2, max(segment.channels for segment in segments))
    frame_width = channels * 2
    remaining = min(MAX_CLIP_SECONDS * rate, (MAX_CLIP_BYTES - 44) // frame_width)
    context = min(2.0, max(0.0, context_seconds))
    core_frames = sum(
        round((min(segment.end, segment.readable) - segment.start) * rate / segment.rate)
        for segment in segments
    )
    limit_hit = core_frames > remaining
    missing = partial
    context_budget = max(0, remaining - core_frames)
    pcm = bytearray()
    for index, segment in enumerate(segments):
        if not remaining:
            partial = True
            break
        context_frames = min(round(context * segment.rate), context_budget * segment.rate // rate)
        start = max(0, segment.start - context_frames) if index == 0 else segment.start
        context_budget -= round((segment.start - start) * rate / segment.rate)
        context_frames = min(round(context * segment.rate), context_budget * segment.rate // rate)
        end = segment.end + context_frames if index == len(segments) - 1 else segment.end
        stop = min(end, segment.readable, start + remaining * segment.rate // rate)
        if stop <= start:
            partial = True
            continue
        try:
            data = segment.read(start, stop)
        except OSError:
            partial = missing = True
            continue
        missing |= len(data) != (stop - start) * segment.channels * 2
        partial |= stop < segment.end or missing
        if data:
            converted = _clip_pcm(data, segment, rate, channels)[:remaining * frame_width]
            pcm.extend(converted)
            remaining -= len(converted) // frame_width
    if not pcm:
        return None
    output = io.BytesIO()
    with wave.open(output, "wb") as wav:
        wav.setframerate(rate)
        wav.setnchannels(channels)
        wav.setsampwidth(2)
        wav.writeframes(pcm)
    duration = round(1000 * len(pcm) / (frame_width * rate))
    if missing or (partial and not limit_hit):
        # An unavailable segment can have an unknown duration.
        return PassageClip(output.getvalue(), "partial", duration, None, "missing_audio")
    if limit_hit:
        return PassageClip(output.getvalue(), "partial", duration, round(1000 * core_frames / rate), "size_limit")
    return PassageClip(output.getvalue(), "ready", duration, duration)
