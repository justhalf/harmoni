"""Playback metadata shared by the booth and archive, without a capture dependency."""

from dataclasses import dataclass


@dataclass(frozen=True)
class PassageClip:
    data: bytes
    state: str
    duration_ms: int
    requested_ms: int | None
    reason: str | None = None

    def __iter__(self):
        # Existing capture and upload callers unpack the WAV and state.
        yield self.data
        yield self.state

    def headers(self) -> dict[str, str]:
        result = {"X-Clip-Duration-Ms": str(self.duration_ms)}
        if self.requested_ms is not None:
            result["X-Clip-Requested-Ms"] = str(self.requested_ms)
        if self.reason:
            result["X-Clip-Reason"] = self.reason
        return result
