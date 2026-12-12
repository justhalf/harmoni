"""Bound the audio waiting to reach the live caption provider."""

import asyncio
from dataclasses import dataclass


LIVE_AUDIO_MAX_AGE_SECONDS = 1.5
LIVE_AUDIO_MAX_CHUNKS = 96


@dataclass(frozen=True, slots=True)
class QueuedAudio:
    pcm: bytes
    captured_at: float
    sequence: int


class LiveAudioBuffer(asyncio.Queue[QueuedAudio | bytes]):
    def __init__(self) -> None:
        super().__init__(maxsize=LIVE_AUDIO_MAX_CHUNKS)
        self.sequence = 0

    def offer(self, pcm: bytes, captured_at: float) -> None:
        if not pcm:
            return
        self.sequence += 1
        if self.full():
            self.get_nowait()
            self.task_done()
        self.put_nowait(QueuedAudio(pcm, captured_at, self.sequence))

    def reset(self) -> None:
        while not self.empty():
            self.get_nowait()
            self.task_done()
        self.sequence = 0
