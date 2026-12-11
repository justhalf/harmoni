"""The short, in-memory replay window for the current service."""

from collections import deque
from dataclasses import dataclass
from time import monotonic

HISTORY_SECONDS = 90
BOUNDARIES = {"<end>", "<fin>"}


@dataclass
class _FinalBatch:
    sequence: int
    received_at: float
    tokens: list[dict]


class CaptionHistory:
    def __init__(self) -> None:
        self._session_started_at: float | None = None
        self._sequence = 0
        self._open_caption = False
        self._batches: deque[_FinalBatch] = deque()

    def _expire(self, now: float) -> None:
        cutoff = now - HISTORY_SECONDS
        while self._batches and self._batches[0].received_at < cutoff:
            self._batches.popleft()

    def observe(self, message: dict) -> dict:
        """Store final tokens and identify their live packet for exact resume."""
        now = monotonic()
        self._expire(now)
        if message.get("type") == "status":
            started_at = message.get("session_started_at")
            if started_at != self._session_started_at:
                self._session_started_at = started_at
                self._sequence = 0
                self._open_caption = False
                self._batches.clear()
            if self._open_caption and message.get("caption_state") in {"reconnecting", "ended"}:
                # A new upstream connection starts a new utterance even if the last
                # connection dropped without a provider endpoint marker.
                tokens = [{"text": "<end>", "is_final": True}]
            else:
                return message
        elif self._session_started_at is not None:
            tokens = [token for token in message.get("tokens", []) if token.get("is_final")]
        else:
            return message

        if not tokens:
            return message
        self._open_caption = tokens[-1].get("text") not in BOUNDARIES
        self._sequence += 1
        self._batches.append(_FinalBatch(self._sequence, now, tokens))
        return {**message, "caption_sequence": self._sequence}

    def snapshot(
        self,
        session_started_at: float | None,
        resume_session: float | None,
        resume_after: int | None,
    ) -> dict:
        self._expire(monotonic())
        same_service = session_started_at is not None and session_started_at == self._session_started_at
        sequence = self._sequence if same_service else 0
        after = resume_after if resume_session == session_started_at and same_service else None
        if after is not None and after > sequence:
            after = None

        oldest = self._batches[0].sequence if self._batches else sequence + 1
        return {
            "type": "caption_history",
            "session_started_at": session_started_at,
            "caption_sequence": sequence,
            "discontinuity": after is not None and after + 1 < oldest,
            "tokens": [
                token
                for batch in self._batches
                if same_service and (after is None or batch.sequence > after)
                for token in batch.tokens
            ],
        }
