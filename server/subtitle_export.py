"""Create timed Indonesian and English files from the same sealed transcript."""

import json
import os
from pathlib import Path
import re
from uuid import uuid4

from recording import recording_root


def _directory(service_id: str) -> Path:
    if not re.fullmatch(r"[A-Za-z0-9-]{1,128}", service_id):
        raise ValueError("Invalid service identifier.")
    return recording_root() / "subtitles" / service_id


def _time(milliseconds: int) -> str:
    seconds, remainder = divmod(milliseconds, 1000)
    minutes, seconds = divmod(seconds, 60)
    hours, minutes = divmod(minutes, 60)
    return f"{hours:02}:{minutes:02}:{seconds:02},{remainder:03}"


def _cues(passages: list[dict], language: str) -> str:
    cues = []
    for passage in passages:
        start = passage["start_ms"]
        end = passage["end_ms"]
        text = "\n".join(line.strip() for line in passage[language].splitlines() if line.strip())
        if start is not None and end is not None and text:
            begin = max(0, start)
            interval = f"{_time(begin)} --> {_time(max(begin + 1, end))}"
            cues.append(f"{len(cues) + 1}\n{interval}\n{text}\n")
    return "\n".join(cues)


def _atomic_write(path: Path, value: str) -> None:
    temporary = path.with_name(f"{path.name}.{uuid4().hex}.part")
    try:
        with temporary.open("w", encoding="utf-8", newline="\n") as file:
            file.write(value)
            file.flush()
            os.fsync(file.fileno())
        temporary.replace(path)
    finally:
        temporary.unlink(missing_ok=True)


def export_subtitles(snapshot: dict) -> None:
    service = snapshot["service"]
    directory = _directory(service["service_id"])
    directory.mkdir(parents=True, exist_ok=True)
    if subtitle_status(service["service_id"], snapshot["cursor"]):
        return
    files = {
        language: f"Harmoni-{service['service_id']}-{snapshot['cursor']}-{language.upper()}.srt"
        for language in ("id", "en")
    }
    for language, name in files.items():
        _atomic_write(directory / name, _cues(snapshot["passages"], language))
    _atomic_write(directory / "edition.json", json.dumps({
        "state": "ready", "edition_id": service["edition_id"], "cursor": snapshot["cursor"], "artifacts": files,
    }))


def subtitle_status(service_id: str, cursor: int) -> dict | None:
    directory = _directory(service_id)
    try:
        with (directory / "edition.json").open(encoding="utf-8") as file:
            manifest = json.load(file)
        if manifest.get("cursor") != cursor:
            return None
        if all((directory / name).is_file() and Path(name).name == name for name in manifest["artifacts"].values()):
            return manifest
    except (OSError, KeyError, ValueError, TypeError):
        pass
    return None


def subtitle_path(service_id: str, language: str, cursor: int) -> Path | None:
    if language not in {"id", "en"}:
        return None
    manifest = subtitle_status(service_id, cursor)
    return _directory(service_id) / manifest["artifacts"][language] if manifest else None
