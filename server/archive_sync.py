"""Booth archive operations. No audio, UI, or Worker dependency."""
from __future__ import annotations

from collections.abc import Callable, Iterator
from contextlib import contextmanager, suppress
import json
import logging
import os
from pathlib import Path
import re
import threading
import time
from typing import Any
from uuid import uuid4

import httpx

from archive_d1 import D1Archive, D1Error
from archive_journal import ArchiveJournal

log = logging.getLogger("harmoni.archive")
Status = dict[str, Any]
Profile = dict[str, str]


def write_status(folder: Path, status: Status) -> bool:
    """Atomic, non-secret projection for the Windows controller. SQLite is authoritative."""
    temp = folder / f".sync-{uuid4().hex}.tmp"
    try:
        temp.write_text(json.dumps(status, ensure_ascii=True, allow_nan=False), encoding="ascii")
        os.replace(temp, folder / "archive-status.json")
        return True
    except OSError:
        log.warning("Cannot refresh the archive status file.")
        return False
    finally:
        with suppress(OSError):
            temp.unlink(missing_ok=True)


@contextmanager
def writer(folder: Path) -> Iterator[bool]:
    """One archive writer across live server and stopped helper, released on crash."""
    with (folder / "archive-writer.lock").open("a+b") as lock:
        if os.name == "nt":
            import msvcrt
            lock.seek(0)
            try:
                msvcrt.locking(lock.fileno(), msvcrt.LK_NBLCK, 1)
            except OSError:
                yield False
                return
        else:
            import fcntl
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                yield False
                return
        yield True


class ArchiveSync:
    """Share receipt checking and local recovery between both execution paths."""

    def __init__(self, folder: Path, profile: Profile) -> None:
        self.folder = folder
        self.remote = D1Archive(profile)
        self.journal = ArchiveJournal(folder / "harmoni.sqlite3", profile["database_id"],
                                      bytes.fromhex(profile["PHRASE_KEY"]))
        self.journal.checked_at = profile.get("checked_at", "")
        self._previous: Status | None = None
        self._lease_lock = threading.Lock()

    def report(self, state: str = "", message: str = "") -> Status:
        status = self.journal.status()
        if state:
            status.update(state=state, can_sync=False, message=message)
        if status != self._previous and write_status(self.folder, status):
            self._previous = status
        return status

    def transfer(self, *, stopped: bool, final: bool, yield_now: Callable[[], bool]) -> None:
        """Flush service records before closure records. The lease is never claimed by the CLI."""
        staged: list[dict[str, Any]] = []
        deferred: set[str] = set()
        # Snapshot in-flight changes again after their previous revision is acknowledged.
        # Limit the live loop so a constantly changing service cannot starve other work.
        for _ in range(32 if final else 1):
            targets = self.journal.pending(include_days=final)
            jobs = [item for item in targets if item["sid"]]
            if not jobs:
                if not final:
                    return
                # A changed day stays pending. Try the other dates without
                # resubmitting the same handoff in this command's drain loop.
                jobs = [item for item in targets if item["operation_id"] not in deferred]
            for item in jobs:
                if yield_now():
                    return
                try:
                    if stopped:
                        self.report("checking", "Checking previous confirmations…")
                        proof = self.remote.receipt(item)
                        if proof is not None:
                            self.journal.confirm(item, proof)
                            continue
                        if yield_now():
                            return
                        self.report("syncing", "Saving missing archive records…")
                    when = self.remote.upload(item, stopped=stopped, should_stop=yield_now)
                    if when is None:
                        self.journal.mark_uncertain(item)
                        deferred.add(item["operation_id"])
                    elif not stopped and not item["sid"]:
                        staged.append(item)
                    else:
                        self.journal.confirm(item, when)
                except D1Error as error:
                    if error.code == "unknown":
                        self.journal.mark_uncertain(item)
                    elif not yield_now():
                        self.journal.fail(item, str(error), blocked=error.code == "attention",
                                          retry_after=error.retry_after)
                    raise
            if not jobs or staged:
                break
        if not stopped and final and not yield_now():
            try:
                # A renewal already in flight must settle before releasing authority.
                with self._lease_lock:
                    if yield_now():
                        raise D1Error("Archive handoff still pending.", "pending")
                    self.remote.release()
                for item in staged:
                    proof = self.remote.receipt(item)
                    if proof is None:
                        self.journal.mark_uncertain(item)
                    else:
                        self.journal.confirm(item, proof)
            except D1Error:
                for item in staged:
                    self.journal.mark_uncertain(item)
                raise

    def stopped_sync(self, command_id: str, expected: str) -> Status:
        if not re.fullmatch("[0-9a-fA-F-]{16,64}", command_id):
            raise ValueError("Invalid sync command.")
        signal = self.folder / f"archive-yield-{command_id}"
        with writer(self.folder) as exclusive:
            if not exclusive:
                return self.journal.status()
            status = self.report()
            if (not expected or status.get("target") != expected or not status["can_sync"]
                    or status.get("retry_at", 0) > time.time()):
                return status
            try:
                self.transfer(stopped=True, final=True, yield_now=signal.exists)
            except D1Error:
                # A durable pending/unknown receipt is retained for the next deliberate attempt.
                pass
            finally:
                signal.unlink(missing_ok=True)
            return self.report()


def check_live_run(origin: str, run_id: str) -> bool:
    """Only the real booth's uncached challenge can renew its live D1 authority."""
    if not re.fullmatch(r"https://[A-Za-z0-9.-]+", origin):
        return False
    try:
        response = httpx.get(f"{origin}/health/probe", params={"probe": uuid4().hex},
                             timeout=2.0, follow_redirects=False, trust_env=False)
        if response.status_code != 200 or len(response.content) > 4096:
            return False
        answer = response.json()
        return (isinstance(answer, dict) and answer.get("status") == "online"
                and answer.get("run_id") == run_id and answer.get("protocol") == 2)
    except (httpx.HTTPError, ValueError, OSError):
        return False


class LiveArchive(ArchiveSync):
    """An optional, bounded background task. No network calls on FastAPI's event loop."""

    def __init__(self, folder: Path, profile: Profile, run_id: str) -> None:
        super().__init__(folder, profile)
        self.origin = profile["viewer_origin"]
        self.run_id = run_id
        self.marker = folder / f"archive-live-{run_id}"
        self.exiting = threading.Event()
        self.draining = threading.Event()
        self.done = threading.Event()
        self.wake = threading.Event()
        self._deadline = 0.0
        self._safe_until = 0.0
        self._sender = threading.Thread(target=self._run, name="archive-upload", daemon=True)

    def start(self) -> None:
        self._sender.start()

    def finish(self, seconds: float = 8) -> None:
        """Bound the final drain, independently of local shutdown checks."""
        self._deadline = time.monotonic() + seconds
        self.draining.set()
        self.wake.set()
        self.done.wait(seconds)
        self.exiting.set()

    def stop(self) -> None:
        self.exiting.set()
        self.wake.set()
        self._sender.join(timeout=3)

    def _unsafe(self) -> bool:
        now = time.monotonic()
        return (self.exiting.is_set() or now >= self._safe_until or not self.marker.exists()
                or (self.draining.is_set() and now >= self._deadline))

    def _renew(self) -> None:
        # Keep independent of uploads. A slow write must never extend a lease.
        while not self.draining.is_set() and not self.exiting.is_set():
            start = time.monotonic()
            retry = start + 30
            try:
                if self.marker.exists() and check_live_run(self.origin, self.run_id):
                    with self._lease_lock:
                        if self.draining.is_set() or self.exiting.is_set():
                            return
                        if not self.marker.exists():
                            self._safe_until = 0
                            continue
                        if start >= self._safe_until:
                            self.remote.claim()
                        else:
                            self.remote.renew()
                        self._safe_until = start + 100
                        self.wake.set()
                else:
                    self._safe_until = 0
            except D1Error as error:
                self._safe_until = 0
                retry = max(retry, time.monotonic() + error.retry_after)
            if self.exiting.wait(max(0.0, retry - time.monotonic())):
                return

    def _run(self) -> None:
        try:
            while not self.exiting.is_set():
                with writer(self.folder) as exclusive:
                    if exclusive:
                        self._serve()
                        return
                if self.draining.is_set():
                    return
                self.exiting.wait(.25)
        except Exception:
            # Never log transport payloads, secrets or a local private target.
            log.warning("Archive paused. Local services continue. Check archive settings.")
        finally:
            self.exiting.set()
            self.done.set()

    def _serve(self) -> None:
        self.report()
        while not self.marker.exists() and not self.draining.is_set():
            if self.exiting.wait(.25):
                return
        renewal = threading.Thread(target=self._renew, name="archive-lease", daemon=True)
        renewal.start()
        next_tick = time.monotonic() + 60
        retry_at = 0.0
        delay = 2
        while not self.exiting.is_set():
            final = self.draining.is_set()
            now = time.monotonic()
            tick = now >= next_tick
            if tick:
                next_tick += (1 + int((now - next_tick) // 60)) * 60
            hint = self.journal.change_hint()
            local = self.report()
            if (now >= retry_at and local.get("retry_at", 0) <= time.time()
                    and local["state"] != "attention" and not self._unsafe()
                    and (final or hint == "urgent" or (hint and tick))):
                try:
                    self.transfer(stopped=False, final=final, yield_now=self._unsafe)
                    delay = 2
                except D1Error as error:
                    retry_at = time.monotonic() + max(delay, error.retry_after or 0)
                    delay = min(120, delay * 2)
                self.report()
            if final:
                return
            self.wake.wait(1)
            self.wake.clear()
