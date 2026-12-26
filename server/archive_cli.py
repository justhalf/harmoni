"""Private Windows controller helper. Receives one protected JSON request on stdin."""

import json
import os
from pathlib import Path
import sys
from typing import Any

from archive_d1 import D1Archive, D1Error
from archive_sync import ArchiveSync, write_status, writer


def execute(action: str, data: dict[str, Any], folder: Path) -> dict[str, Any]:
    if action == "check":
        D1Archive(data).check()
        return {"ok": True}
    if action not in {"status", "sync"} or not (folder / "harmoni.sqlite3").is_file():
        raise ValueError("Missing booth database or command.")
    if action == "status":
        with writer(folder) as exclusive:
            if not exclusive:
                return {"ok": False}
            return ArchiveSync(folder, data).report()
    return ArchiveSync(folder, data).stopped_sync(data.get("command_id", ""), data.get("target", ""))


def main() -> None:
    action = sys.argv[1] if len(sys.argv) == 2 else ""
    folder = Path(os.environ["HARMONI_DATA_DIR"])
    data: dict[str, Any] = {}
    try:
        value = json.loads(sys.stdin.buffer.readline(16384).decode("utf-8-sig"))
        if not isinstance(value, dict) or os.getenv("HARMONI_LOCAL_PROBE") == "1":
            raise ValueError()
        data = value
        result = execute(action, data, folder)
    except Exception as exc:
        # Only local, predefined D1 errors are suitable for the restricted pipe.
        message = str(exc) if isinstance(exc, D1Error) else "Check the archive settings and local data."
        result = {"ok": False, "error": message}
        if action == "sync":
            result.update(state="attention", can_sync=False, message=message,
                          site=data.get("database_id", ""), details=[])
            write_status(folder, result)
    print(json.dumps(result, ensure_ascii=True))


if __name__ == "__main__":
    main()
