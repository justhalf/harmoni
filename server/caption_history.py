"""In-memory replay of finalized captions for the current service."""

BOUNDARIES = {"<end>", "<fin>"}


class CaptionHistory:
    def __init__(self) -> None:
        self._session_started_at: float | None = None
        self._open_caption = False
        self._batches: list[list[dict]] = []

    def observe(self, message: dict) -> dict:
        """Store final tokens and identify their live packet for exact resume."""
        if message.get("type") == "status":
            started_at = message.get("session_started_at")
            if started_at != self._session_started_at:
                self._session_started_at = started_at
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
        self._batches.append(tokens)
        return {**message, "caption_sequence": len(self._batches)}

    def snapshot(
        self,
        session_started_at: float | None,
        resume_session: float | None,
        resume_after: int | None,
    ) -> dict:
        same_service = session_started_at is not None and session_started_at == self._session_started_at
        sequence = len(self._batches) if same_service else 0
        # Sequence numbers count completed batches, so the cursor is also the
        # start index of the first batch the listener has not received.
        start = 0
        if resume_session == session_started_at and resume_after is not None and 0 <= resume_after <= sequence:
            start = resume_after
        return {
            "type": "caption_history",
            "session_started_at": session_started_at,
            "caption_sequence": sequence,
            "discontinuity": False,
            "tokens": [token for batch in self._batches[start:sequence] for token in batch],
        }
