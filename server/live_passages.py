"""Assemble provider utterances without joining translations to the wrong source."""

from collections import deque
from dataclasses import dataclass, field
from uuid import uuid4


@dataclass
class Utterance:
    passage_id: str = field(default_factory=lambda: str(uuid4()))
    id_parts: list[str] = field(default_factory=list)
    en_parts: list[str] = field(default_factory=list)
    start_ms: int | None = None
    end_ms: int | None = None
    audio_ranges: list[dict] = field(default_factory=list)
    gap: bool = False

    @property
    def id_text(self) -> str:
        return "".join(self.id_parts).strip()

    @property
    def en_text(self) -> str:
        return "".join(self.en_parts).strip()

    def add_source(self, token: dict) -> None:
        self.id_parts.append(token["text"])
        self.gap |= bool(token.get("_audio_gap")) or len(token.get("_audio_ranges", ())) > 1
        if (start := token.get("start_ms")) is not None:
            self.start_ms = min(self.start_ms, start) if self.start_ms is not None else start
        if (end := token.get("end_ms")) is not None:
            self.end_ms = max(self.end_ms, end) if self.end_ms is not None else end
        for interval in token.get("_audio_ranges", ()):
            previous = self.audio_ranges[-1] if self.audio_ranges else None
            if (previous and previous["segment_id"] == interval["segment_id"]
                    and previous["start_frame"] <= interval["start_frame"] <= previous["end_frame"]):
                previous["end_frame"] = max(previous["end_frame"], interval["end_frame"])
            else:
                self.audio_ranges.append(dict(interval))


class LivePassages:
    """Keep source and translation endpoints independent until a pair settles."""

    def __init__(self) -> None:
        self.source = Utterance()
        self.pending: deque[Utterance] = deque()
        self.translation: list[str] = []
        self.completed_translations: deque[list[str]] = deque()
        self.interim = {"id": "", "en": ""}

    def _source_end(self) -> list[Utterance]:
        closed = self.source
        self.source = Utterance()
        if not closed.id_text:
            return []
        self.pending.append(closed)
        return [closed]

    def mark_discontinuity(self) -> None:
        self.source.gap = True

    def _translation_end(self) -> None:
        if self.translation:
            self.completed_translations.append(self.translation)
            self.translation = []

    def _pair_completed(self) -> list[Utterance]:
        paired = []
        while self.pending and self.completed_translations:
            passage = self.pending.popleft()
            passage.en_parts.extend(self.completed_translations.popleft())
            paired.append(passage)
        return paired

    def observe(self, message: dict) -> list[Utterance]:
        settled = []
        partial = {"id": [], "en": []}
        for token in message.get("tokens", ()):
            text = token.get("text", "")
            translation_status = token.get("translation_status")
            translated = translation_status == "translation"
            if text in {"<end>", "<fin>"}:
                if not token.get("is_final"):
                    continue
                if not translated:
                    settled.extend(self._source_end())
                if translation_status != "original":
                    self._translation_end()
                settled.extend(self._pair_completed())
                continue
            if not token.get("is_final"):
                partial["en" if translated else "id"].append(text)
                if translation_status == "none":
                    partial["en"].append(text)
                continue
            if translated:
                self.translation.append(text)
            else:
                self.source.add_source(token)
                if translation_status == "none":
                    self.translation.append(text)

        if message.get("finished"):
            settled.extend(self.flush())
        else:
            self.interim = {
                "id": ("".join(self.source.id_parts) + "".join(partial["id"])).strip(),
                "en": ("".join(self.translation) + "".join(partial["en"])).strip(),
            }
        return list({passage.passage_id: passage for passage in settled}.values())

    def flush(self) -> list[Utterance]:
        """Seal any outstanding source when upstream finishes or disconnects."""
        settled = self._source_end()
        self._translation_end()
        settled.extend(self._pair_completed())
        self.pending.clear()
        self.completed_translations.clear()
        self.interim = {"id": "", "en": ""}
        return list({passage.passage_id: passage for passage in settled}.values())
