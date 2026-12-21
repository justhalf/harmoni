"""Map provider audio offsets to the exact PCM accepted by each connection."""

from bisect import bisect_right
from collections import deque
from dataclasses import dataclass


class CapturedChunk(bytes):
    """A native PCM chunk with its location in the service recording."""

    def __new__(
        cls, data: bytes, segment_id: str, start_frame: int, sample_rate: int,
        channels: int, service_start_ms: int,
    ) -> "CapturedChunk":
        chunk = super().__new__(cls, data)
        chunk.segment_id = segment_id
        chunk.start_frame = start_frame
        chunk.sample_rate = sample_rate
        chunk.frame_count = len(data) // (channels * 2)
        chunk.service_start_ms = service_start_ms
        return chunk


@dataclass
class SentInterval:
    start: int
    end: int
    segment_id: str
    source_start: int
    service_start_ms: int


class AudioTimeline:
    """One monotonically ordered map per provider connection.

    Consecutive frames from one segment collapse into a single interval.
    Skipped queue frames start a new interval and are never assigned to token
    times. A clip can still play captured audio between mapped words in the
    same recording segment.
    """

    def __init__(self, sample_rate: int, channels: int = 1) -> None:
        self.sample_rate = sample_rate
        self.frame_width = channels * 2
        self.frame_count = 0
        self.intervals: list[SentInterval] = []
        self.starts: list[int] = []
        self._gaps: deque[int] = deque()

    def mark_gap(self) -> None:
        """Mark omitted capture frames at their boundary in the provider clock."""
        if not self._gaps or self._gaps[-1] != self.frame_count:
            self._gaps.append(self.frame_count)

    def sent(self, chunk: bytes) -> None:
        offset = self.frame_count
        self.frame_count += len(chunk) // self.frame_width
        if not isinstance(chunk, CapturedChunk) or not chunk.frame_count:
            return
        previous = self.intervals[-1] if self.intervals else None
        if (previous and previous.segment_id == chunk.segment_id
                and previous.end == offset
                and previous.source_start + previous.end - previous.start == chunk.start_frame):
            previous.end += chunk.frame_count
            return
        self.starts.append(offset)
        self.intervals.append(SentInterval(
            offset, offset + chunk.frame_count, chunk.segment_id, chunk.start_frame, chunk.service_start_ms
        ))

    def map_token(self, token: dict, fallback_ms: int) -> dict:
        first_ms = token.get("start_ms")
        last_ms = token.get("end_ms")
        for key in ("start_ms", "end_ms"):
            if isinstance(token.get(key), int):
                token[key] += fallback_ms
        if first_ms is None or last_ms is None:
            return token

        start = first_ms * self.sample_rate // 1000
        end = max(start + 1, (last_ms * self.sample_rate + 999) // 1000)
        if (token.get("is_final") and token.get("translation_status") != "translation"
                and token.get("text") not in ("<end>", "<fin>")):
            while self._gaps and self._gaps[0] < end:
                self._gaps.popleft()
                token["_audio_gap"] = True
        if not self.starts:
            return token
        index = max(0, bisect_right(self.starts, start) - 1)
        ranges = []
        start_time = end_time = None
        for interval in self.intervals[index:]:
            if interval.start >= end:
                break
            intersection_start = max(start, interval.start)
            intersection_end = min(end, interval.end)
            if intersection_end <= intersection_start:
                continue
            ranges.append({
                "segment_id": interval.segment_id,
                "start_frame": interval.source_start + intersection_start - interval.start,
                "end_frame": interval.source_start + intersection_end - interval.start,
            })
            if start_time is None:
                start_time = interval.service_start_ms + (intersection_start - interval.start) * 1000 // self.sample_rate
            end_time = interval.service_start_ms + (intersection_end - interval.start) * 1000 // self.sample_rate

        if ranges:
            token["start_ms"] = start_time
            token["end_ms"] = end_time
            token["_audio_ranges"] = ranges
        return token
