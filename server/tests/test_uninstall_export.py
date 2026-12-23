"""Fixture-only tests for the AV user's uninstall preservation helper."""

from argparse import Namespace
from contextlib import closing
import json
from pathlib import Path
import sqlite3
import subprocess
import sys
from uuid import uuid4

import pytest

from service_store import SCHEMA
import uninstall_export as export


@pytest.fixture
def options(tmp_path: Path) -> Namespace:
    operator = tmp_path / "GPBB Harmoni" / "operator"
    (operator / "data").mkdir(parents=True)
    return Namespace(action="preserve", operator=operator, recordings=operator / "recordings",
                     receipt=tmp_path / "recovery" / "receipt.json", program=tmp_path / "Program Files",
                     move=None)


def database(options: Namespace) -> Path:
    path = options.operator / "data" / "harmoni.sqlite3"
    with closing(sqlite3.connect(path)) as db:
        db.executescript(SCHEMA)
        db.executemany(
            """INSERT INTO services VALUES (?, '2026-12-21', 'PRIVATE', ?, 'ended', ?, ?, 2, 3, 4)""",
            [(str(i), f"祈祷 – Minggu {i}", f"edition{i}", i) for i in range(105)],
        )
        db.executemany(
            """INSERT INTO passages VALUES (?, '104', ?, 2, ?, ?, 'PRIVATE', 'PRIVATE',
               'PRIVATE','PRIVATE', 'manual', 'PRIVATE', ?, ?, 'PRIVATE', ?)""",
            [("b", 2, "", "", None, None, 1), ("a", 1, "Selamat pagi", "Good morning", 1, 500, 0),
             ("c", 3, "Āmin", "Amen", None, None, 0)],
        )
        db.executescript("""
            INSERT INTO booth_audience_access VALUES (1, 'PRIVATE');
            CREATE TABLE d1_heads (seq INTEGER, confirmed INTEGER, payload TEXT);
            INSERT INTO d1_heads VALUES (2,1,'PRIVATE'),(3,3,'PRIVATE'),(4,0,'PRIVATE');
        """)
        db.commit()
    return path


def recording_set(folder: Path) -> list[Path]:
    day = folder / "2026-12-21"
    day.mkdir(parents=True)
    stem = f"recording-KU1 🙏-08-30-02-{uuid4().hex}"
    paths = [day / (stem + ext) for ext in
             (".pcm", ".pcm.json", ".pcm.part", ".mp3", ".wav", ".mp3.part", ".wav.part")]
    sid = str(uuid4())
    subs = folder / "subtitles" / sid
    subs.mkdir(parents=True)
    paths.extend((subs / "edition.json", subs / f"Harmoni-{sid}-10-EN.srt",
                  subs / f"Harmoni-{sid}-10-ID.srt.{uuid4().hex}.part",
                  subs / f"edition.json.{uuid4().hex}.part"))
    for i, path in enumerate(paths):
        path.write_bytes(bytes([i]) * 16)
    return paths


def test_read_only_review_and_kept_history(options: Namespace, tmp_path: Path) -> None:
    path = database(options)
    default = options.recordings
    old = tmp_path / "earlier"
    options.recordings = tmp_path / "current"
    saved = [str(old), str(default), str(old)]
    (options.operator / "preferences.json").write_text(
        json.dumps({"previous_recordings_directories": saved, "private": "PRIVATE"}), encoding="utf-8-sig",
    )
    originals = {p: p.read_bytes() for folder in (default, old, options.recordings) for p in recording_set(folder)}
    original_db = path.read_bytes()
    options.action = "review"
    review = export.execute(options)
    assert review == {"folders": [str(options.recordings), str(old), str(default)],
                      "recordings": len(originals), "history": str(options.recordings / export.HISTORY), "unsent": 2}
    history = Path(review["history"])
    assert not history.exists() and not options.receipt.parent.exists()
    for options.action in ("preserve", "verify", "finalize", "preserve"):
        assert export.execute(options) == review
    assert path.read_bytes() == original_db
    assert all(p.read_bytes() == data for p, data in originals.items())
    for file in (history, options.receipt):
        assert b"PRIVATE" not in file.read_bytes()
    assert "Selamat pagi" not in options.receipt.read_text(encoding="utf-8")
    services = json.loads(history.read_text(encoding="utf-8"))["services"]
    assert len(services) == 105 and services[0]["passages"] == []
    assert services[-1]["name"] == "祈祷 – Minggu 104"
    assert services[-1]["passages"] == [
        dict(position=1, id="Selamat pagi", en="Good morning", start_ms=1, end_ms=500, gap=False),
        dict(position=2, id="", en="", start_ms=None, end_ms=None, gap=True),
        dict(position=3, id="Āmin", en="Amen", start_ms=None, end_ms=None, gap=False),
    ]
    assert len(list(tmp_path.rglob(export.HISTORY))) == 1


def test_unfinished_and_playable_files_move_then_resume(options: Namespace, tmp_path: Path) -> None:
    path = database(options)
    originals = {p: p.read_bytes() for p in recording_set(options.recordings)}
    notes = [options.recordings / "personal.txt", next(iter(originals)).with_name("recording-family.wav"),
             options.recordings / "subtitles" / "family" / "edition.json"]
    for note in notes:
        note.parent.mkdir(exist_ok=True)
        note.write_text("mine")
    options.move = tmp_path / "elsewhere"
    response = export.execute(options)
    assert response["folders"] == [str(options.move)] and response["recordings"] == len(originals)
    assert all(p.exists() for p in originals)
    moved = {options.move / p.relative_to(options.recordings): data for p, data in originals.items()}
    damaged = list(moved)[-1]
    damaged.write_bytes(b"X" * 16)
    options.action = "finalize"
    with pytest.raises(export.Blocked):
        export.execute(options)
    assert all(p.exists() for p in originals) and path.exists()
    damaged.write_bytes(moved[damaged])
    next(iter(originals)).unlink()  # Interrupted finalize.
    assert export.execute(options) == response
    assert all(not p.exists() for p in originals)
    assert all(p.read_bytes() == data for p, data in moved.items())
    assert all(note.read_text() == "mine" for note in notes)
    path.unlink()
    for options.action in ("verify", "finalize"):
        assert export.execute(options) == response
    Path(response["history"]).write_bytes(b"{}")
    with pytest.raises(export.Blocked):
        export.execute(options)


def test_interrupted_copy_resumes(options: Namespace, tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    path = database(options)
    options.move = tmp_path / "out"
    originals = recording_set(options.recordings)
    copy = export.shutil.copyfileobj
    attempts = []

    def fail_second(*args: object) -> None:
        attempts.append(1)
        if len(attempts) == 2:
            raise OSError("Insufficient disk space")
        copy(*args)

    monkeypatch.setattr(export.shutil, "copyfileobj", fail_second)
    with pytest.raises(OSError):
        export.execute(options)
    assert path.exists() and all(p.exists() for p in originals)
    assert not options.receipt.exists() and not list(options.move.rglob("*.tmp"))
    assert export.execute(options)["recordings"] == len(originals)
    assert len(attempts) == len(originals) + 1
    assert len(list(options.move.rglob(export.HISTORY))) == 1


def test_empty_booth_and_unreadable_database(options: Namespace) -> None:
    command = [sys.executable, "-I", export.__file__, "preserve",
               "--operator", str(options.operator), "--recordings", str(options.recordings),
               "--receipt", str(options.receipt), "--program", str(options.program)]
    db = options.operator / "data" / "harmoni.sqlite3"
    db.write_bytes(b"PRIVATE")
    result = subprocess.run(command, capture_output=True)
    assert result.returncode != 0 and b"PRIVATE" not in result.stdout + result.stderr
    assert not options.receipt.exists() and db.read_bytes() == b"PRIVATE"
    db.unlink()
    result = subprocess.run(command, capture_output=True, check=True)
    assert json.loads(result.stdout) == {"history": None, "folders": [],
                                         "recordings": 0, "unsent": 0}
    assert not options.recordings.exists() and not db.exists()


@pytest.mark.parametrize("blocker", ["inside", "ancestor", "collision", "history", "link", "program"])
def test_unsafe_destination(options: Namespace, tmp_path: Path, blocker: str) -> None:
    database(options)
    files = recording_set(options.recordings)
    options.move = tmp_path / "out"
    if blocker == "inside":
        options.move = options.recordings / "nested"
    elif blocker == "ancestor":
        options.move = tmp_path
    elif blocker == "program":
        options.move = options.program / "data"
    else:
        target = options.move / files[0].relative_to(options.recordings)
        if blocker == "history":
            target = options.move / export.HISTORY
        target.parent.mkdir(parents=True, exist_ok=True)
        if blocker == "link":
            target.hardlink_to(files[0])
        else:
            target.write_bytes(b"mine")
    with pytest.raises(export.Blocked):
        export.execute(options)
    assert all(p.exists() for p in files)
    assert not options.receipt.exists()
    if blocker in ("collision", "history"):
        assert target.read_bytes() == b"mine"


def test_retry_after_operator_cleanup(options: Namespace, tmp_path: Path) -> None:
    db = database(options)
    old = tmp_path / "previous"
    files = recording_set(old)
    settings = options.operator / "preferences.json"
    settings.write_text(json.dumps({"previous_recordings_directories": [str(old)]}))
    options.move = tmp_path / "preserved"
    result = export.execute(options)
    options.action = "finalize"
    assert export.execute(options) == result
    settings.unlink()
    db.unlink()
    db.parent.rmdir()
    options.operator.rmdir()
    for options.action in ("verify", "finalize"):
        assert export.execute(options) == result
    options.action = "preserve"
    with pytest.raises(export.Blocked, match="history changed"):
        export.execute(options)
    assert all((options.move / item.relative_to(old)).is_file() for item in files)
    assert len(list(options.move.rglob(export.HISTORY))) == 1
    assert not options.operator.exists()


def test_same_history_without_our_receipt_is_a_collision(options: Namespace) -> None:
    db = database(options)
    outcome = export.execute(options)
    path = Path(outcome["history"])
    before = path.stat()
    options.receipt = options.receipt.with_name("different-installation.json")
    with pytest.raises(export.Blocked, match="already exists"):
        export.execute(options)
    assert path.stat().st_mtime_ns == before.st_mtime_ns and path.stat().st_ino == before.st_ino
    assert db.is_file() and not options.receipt.exists()


def test_wal_committed_edits_and_changed_snapshot(options: Namespace) -> None:
    with closing(sqlite3.connect(database(options))) as db:
        assert db.execute("PRAGMA journal_mode = WAL").fetchone()[0] == "wal"
        db.execute("UPDATE passages SET en_text='Latest' WHERE passage_id='a'")
        db.commit()
        db.execute("UPDATE passages SET en_text='Not confirmed' WHERE passage_id='a'")
        path = Path(export.execute(options)["history"])
        content = path.read_text(encoding="utf-8")
        assert "Latest" in content and "Not confirmed" not in content
        db.commit()
        options.action = "finalize"
        with pytest.raises(export.Blocked, match="history changed"):
            export.execute(options)


def test_changed_copy_plan_cannot_widen_deletion(options: Namespace, tmp_path: Path) -> None:
    options.move = tmp_path / "move"
    originals = recording_set(options.recordings)
    export.execute(options)
    receipt = json.loads(options.receipt.read_text(encoding="utf-8"))
    receipt["files"][-1]["path"] = "../personal.txt"
    options.receipt.write_bytes(export.encode(receipt))
    options.action = "finalize"
    with pytest.raises(export.Blocked):
        export.execute(options)
    assert all(p.is_file() for p in originals)


@pytest.mark.parametrize("pending", [False, True])
def test_unbound_receipt_rechecks_source_folders_and_files(
    options: Namespace, tmp_path: Path, pending: bool,
) -> None:
    options.move = tmp_path / "saved"
    originals = recording_set(options.recordings)
    export.execute(options)
    if pending:
        options.receipt.rename(options.receipt.with_name("receipt.json.pending"))
    prev = options.operator / "preferences.json"
    prev.write_text(json.dumps({"previous_recordings_directories": [str(tmp_path / "more")]}))
    with pytest.raises(export.Blocked, match="folders changed"):
        export.execute(options)
    prev.unlink()
    options.move = tmp_path / "different"
    with pytest.raises(export.Blocked, match="original uninstall"):
        export.execute(options)
    options.move = tmp_path / "saved"
    extra = originals[0].with_name(f"recording-extra-15-30-02-{uuid4().hex}.pcm")
    extra.write_bytes(b"New recording")
    with pytest.raises(export.Blocked, match="archive status changed"):
        export.execute(options)
    assert all(p.is_file() for p in originals) and extra.read_bytes() == b"New recording"
