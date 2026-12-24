"""The Control Panel and Admin both use the same per-service recording outcomes."""

import asyncio
from pathlib import Path
import tempfile
from threading import Event
from unittest import IsolatedAsyncioTestCase
from unittest.mock import patch
from uuid import uuid4

from fastapi import HTTPException

import main
from models import ActiveSession
import recording
from service_store import ServiceStore


class RecordingOutcomes(IsolatedAsyncioTestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.enterContext(patch.object(ServiceStore, "today", return_value="2026-12-13"))
        self.store = ServiceStore(self.root / "booth.sqlite3")
        self.session = ActiveSession()
        self.enterContext(patch.dict("os.environ", HARMONI_RECORDINGS_DIR=str(self.root / "audio")))
        self.enterContext(patch.object(recording.shutil, "which", return_value=None))
        self.enterContext(patch.multiple(main, RUN_ID="booth", session_state=self.session,
                                         service_controls_lock=asyncio.Lock(), store=self.store))
        self.enterContext(patch.object(main.app.state, "hosting_draining", False, create=True))

    def start(self, name):
        sid = self.store.prepare_service(name, run_id="booth")["service_id"]
        self.store.start_service(sid, run_id="booth", action_id=f"start-{sid}")
        self.session.current_service_id = sid
        self.session.current_session_name = name
        self.session.soniox_activated = True
        self.session.begin_recording(self.store.note_capture)
        return sid

    async def end(self, sid):
        self.store.begin_end(sid, action_id=f"end-{sid}")
        self.session.current_session_name = None
        self.session.soniox_activated = False
        self.session.finish_recording()
        await self.session.seal_capture_inventory()
        await self.session.drain_exports()
        self.store.end_service(sid, action_id=f"end-{sid}")

    def snapshot(self):
        return main._booth_snapshot(include_passages=False)

    def command(self, sid):
        return main.LocalCommand(command="retry_export", run_id="booth", service_id=sid,
                                 command_id=uuid4().hex, expected_sequence=self.snapshot()["sequence"])

    async def test_cancel_before_ku1_preserves_preparation_and_blocks_a_late_start(self) -> None:
        prepared = [self.store.prepare_service(name, run_id="booth") for name in ("KU1", "KU2")]
        before = self.snapshot()
        cancel = self.command(None).model_copy(update={"command": "cancel_start"})
        for change in ({"run_id": "past"}, {"expected_sequence": 1}, {"service_id": prepared[0]["service_id"]},
                       {"command": "close_day"}, {"command": "skip_ku2"}):
            with self.assertRaises(HTTPException) as stale:
                await main.local_command(cancel.model_copy(update={**change, "command_id": uuid4().hex}))
            assert stale.exception.status_code == 409
            assert not main.app.state.hosting_draining

        with patch.object(main, "stop_audio_ingest") as stop, patch.object(main, "attempt_archive_handoff") as handoff:
            result = await main.local_command(cancel)
            assert result == await main.local_command(cancel) == await main.command_receipt(cancel.command_id)
            stop.assert_awaited_once()
            handoff.assert_not_awaited()
        assert result["status"] == "acknowledged" and result["local_safe"]
        assert result["state"] == "standby" and result["service_id"] is None
        assert result["sequence"] == before["sequence"] and result["services"] == before["services"]
        assert result["service_day"]["closed_at"] is None and result["recording_outcomes"] == []
        assert main.app.state.hosting_draining
        with self.assertRaises(HTTPException) as late:
            await main.toggle_session(main.SessionToggleReq(
                active=True, service_id=prepared[0]["service_id"], run_id="booth",
                expected_sequence=before["sequence"], action_id=uuid4().hex,
            ))
        assert late.exception.status_code == 409 and not self.session.soniox_activated
        self.store.reconcile_interrupted("next")
        assert self.store.status("next")["service"] is None
        assert {s["service_id"] for s in self.store.services("next")} == {s["service_id"] for s in prepared}

    async def test_cancel_before_ku1_rechecks_live_and_ended_service(self) -> None:
        cancel = self.command(None).model_copy(update={"command": "cancel_start"})
        first = self.start("KU1")
        with self.assertRaises(HTTPException) as stale:
            await main.local_command(cancel)
        assert stale.exception.status_code == 409
        assert self.session.soniox_activated and not main.app.state.hosting_draining
        self.session.record_audio(b"\0\0" * 100)
        await self.end(first)
        with self.assertRaises(HTTPException) as ended:
            await main.local_command(self.command(first).model_copy(update={"command": "cancel_start"}))
        assert ended.exception.status_code == 409 and not main.app.state.hosting_draining
        assert self.snapshot()["service_day"]["closed_at"] is None

    async def test_new_run_after_skip_starts_on_standby_with_old_recording_intact(self) -> None:
        first = self.start("KU1")
        self.session.record_audio(b"\0\0" * 100)
        await self.end(first)
        self.store.close_day("booth", self.snapshot()["sequence"], "skip", skip=True)
        original = self.snapshot()
        self.store.reconcile_interrupted("next")
        with patch.multiple(main, RUN_ID="next", session_state=ActiveSession()), patch.object(main, "stop_audio_ingest"):
            status = self.snapshot()
            assert status["state"] == "standby" and status["service"] is None
            cancel = main.LocalCommand(command="cancel_start", run_id="next", expected_sequence=status["sequence"],
                                       command_id=uuid4().hex)
            result = await main.local_command(cancel)
            assert result["local_safe"] and result["recordings"] == original["recordings"]
            assert result["service_day"] == original["service_day"]

    async def test_stale_finish_does_not_close_ku2(self):
        first = self.start("KU1")
        self.session.record_audio(b"\0\0" * 100)
        await self.end(first)
        finish = self.command(first).model_copy(update={"command": "skip_ku2"})
        second = self.start("KU2")
        with self.assertRaises(HTTPException) as stale:
            await main.local_command(finish)
        assert stale.exception.status_code == 409
        assert self.session.soniox_activated and self.snapshot()["service_id"] == second
        self.session.record_audio(b"\0\0" * 100)
        await self.end(second)
        wrong_service = self.command(first).model_copy(update={"command": "close_day"})
        with self.assertRaises(HTTPException) as wrong:
            await main.local_command(wrong_service)
        assert wrong.exception.status_code == 409
        assert self.snapshot()["service_day"]["closed_at"] is None

    async def test_no_file_and_write_gap_survive_next_service_and_restart(self):
        first = self.start("KU1")
        with patch.object(recording.AudioRecording, "open", side_effect=OSError("unavailable")):
            self.session.record_audio(b"\0\0" * 100)
        assert self.snapshot()["recording"]["problem"] == "missing"
        await self.end(first)
        second = self.start("KU2")
        previous, current = self.snapshot()["recording_outcomes"]
        assert previous["service_id"] == first and previous["state"] == "failed"
        assert not previous["retryable"] and current["state"] == "pending"
        with self.assertRaises(HTTPException):
            await main.local_command(self.command(first))
        self.session.record_audio(b"\0\0" * 100)
        with patch.object(recording.AudioRecording, "write", side_effect=OSError("disk full")):
            self.session.record_audio(b"\0\0" * 100)
        await self.end(second)
        self.store.close_day("booth", self.snapshot()["sequence"], "close")
        with patch.multiple(main, store=ServiceStore(self.store.path), session_state=ActiveSession()):
            snapshot = self.snapshot()
        assert not snapshot["local_safe"]
        assert [row["problem"] for row in snapshot["recording_outcomes"]] == ["missing", "incomplete"]
        assert len(snapshot["recordings"]) == 1 and snapshot["recordings"][0]["state"] == "ready"

    async def test_resume_keeps_the_first_recording_and_replaces_sealed_subtitles(self) -> None:
        sid = self.start("KU1")
        started = self.store.service(sid)["started_at"]
        self.session.record_audio(b"\1\0" * 1600)
        self.store.append_passage(sid, "Satu", "One", start_ms=0, end_ms=100)
        self.enterContext(patch.object(main.app.state, "audio_queue_a", asyncio.Queue(), create=True))
        self.enterContext(patch.object(main, "manager", main.ConnectionManager()))
        self.enterContext(patch.object(main, "live_passages", main.LivePassages()))
        self.enterContext(patch.object(main, "stop_soniox_task"))
        provider = self.enterContext(patch.object(main, "start_soniox_task"))

        def command(active: bool) -> main.SessionToggleReq:
            return main.SessionToggleReq(
                active=active, resume=active, service_id=sid, run_id="booth", expected_input=None,
                expected_sequence=self.snapshot()["sequence"], action_id=uuid4().hex,
            )

        end = command(False)
        assert (await main.toggle_session(end))["can_resume"]
        await self.session.drain_exports()
        first, = self.root.rglob("*.wav")
        first_bytes = first.read_bytes()
        initial = main.get_admin_subtitles(sid, "en").path
        resume = command(True)
        for changes in ({"expected_input": 2}, {"run_id": "other"}, {"active": False}):
            with self.assertRaises(HTTPException):
                await main.toggle_session(resume.model_copy(update=changes))
        with patch.object(main, "rehearsal_active", return_value=True), self.assertRaises(HTTPException):
            await main.toggle_session(resume)
        provider.assert_not_called()
        await main.toggle_session(resume)
        await main.toggle_session(resume)
        await main.toggle_session(end)  # A delayed retry cannot end the new segment.
        provider.assert_called_once()
        assert self.session.soniox_activated and self.session.session_start_ts == started
        with self.assertRaises(HTTPException) as unavailable:
            main.get_admin_subtitles(sid, "en")
        assert unavailable.exception.status_code == 404
        chunk = self.session.record_audio(b"\2\0" * 1600, started + 23.1)
        assert chunk.service_start_ms == 23000
        self.store.append_passage(sid, "Dua", "Two", start_ms=chunk.service_start_ms, end_ms=23100)
        await main.toggle_session(command(False))
        await self.session.drain_exports()
        assert (await main.toggle_session(resume))["status"] == "no_change"
        provider.assert_called_once()
        assert not self.session.soniox_activated
        assert first.read_bytes() == first_bytes
        assert len(list(self.root.rglob("*.wav"))) == 2
        latest = main.get_admin_subtitles(sid, "en").path
        assert latest != initial
        self.assertIn("00:00:23,000 --> 00:00:23,100\nTwo", latest.read_text(encoding="utf-8"))
        assert "One" in latest.read_text(encoding="utf-8")
        assert self.snapshot()["recording"]["state"] == "ready"

    async def test_resume_without_new_audio_cannot_mask_a_missing_capture(self) -> None:
        sid = self.start("KU2")
        self.session.record_audio(b"\1\0" * 1600)
        await self.end(sid)
        self.store.resume_service(sid, run_id="booth", expected_sequence=self.snapshot()["sequence"], action_id="resume")
        self.session.begin_recording(self.store.note_capture)
        await self.session.seal_capture_inventory()
        self.store.begin_end(sid, action_id="final")
        self.store.end_service(sid, action_id="final")
        self.store.close_day("booth", self.snapshot()["sequence"], "close")
        assert self.snapshot()["recording"]["problem"] == "incomplete"
        assert not self.snapshot()["local_safe"]

    async def test_crash_before_first_resumed_frame_keeps_recording_incomplete(self) -> None:
        sid = self.start("KU2")
        self.session.record_audio(b"\1\0" * 100)
        await self.end(sid)
        self.store.resume_service(sid, run_id="booth", expected_sequence=self.snapshot()["sequence"], action_id="resume")
        self.store.reconcile_interrupted("restart")
        with patch.multiple(main, RUN_ID="restart", session_state=ActiveSession()):
            status = self.snapshot()
        assert status["state"] == "interrupted" and not status["can_resume"]
        assert status["recording"]["problem"] == "incomplete" and not status["local_safe"]

    async def test_pending_export_retry_cannot_finalize_resumed_audio(self) -> None:
        sid = self.start("KU1")
        self.session.record_audio(b"\1\0" * 100)
        await self.end(sid)
        wav, = self.root.rglob("*.wav")
        original = wav.read_bytes()
        wav.unlink()
        release = Event()

        def delayed(service_ids: set[str], **kwargs) -> None:
            release.wait(10)
            recording.recover_recordings(service_ids, **kwargs)

        with patch.object(main, "recover_recordings", side_effect=delayed):
            try:
                await main.local_command(self.command(sid))
                self.store.resume_service(sid, run_id="booth", expected_sequence=self.snapshot()["sequence"],
                                          action_id="resume")
                self.session.current_session_name = "KU1"
                self.session.soniox_activated = True
                self.session.begin_recording(self.store.note_capture)
                self.session.record_audio(b"\2\0" * 1600)
                release.set()
                await self.session.drain_exports()
                assert wav.read_bytes() == original
                assert sorted(row["state"] for row in self.snapshot()["recordings"]) == ["ready", "recording"]
                self.session.record_audio(b"\3\0" * 1600)
            finally:
                release.set()
                self.session.finish_recording()
                await self.session.drain_exports()
        self.store.reconcile_interrupted("restart")
        with patch.multiple(main, RUN_ID="restart", session_state=ActiveSession()):
            assert self.snapshot()["recording"]["state"] == "ready"

    async def test_missing_segment_prevents_safe_even_with_another_good_export(self):
        sid = self.start("KU1")
        self.session.record_audio(b"\0\0" * 100)
        self.session.finish_recording()
        self.session.record_audio(b"\1\0" * 100)
        await self.end(sid)
        self.store.close_day("booth", self.snapshot()["sequence"], "finish")
        assert self.snapshot()["local_safe"]
        manifest = next(self.root.rglob("*.pcm.json"))
        manifest.unlink()
        snapshot = self.snapshot()
        assert not snapshot["local_safe"]
        assert snapshot["recording"]["problem"] == "incomplete"
        assert not snapshot["recording"]["retryable"]

    async def test_online_retry_is_scoped_idempotent_and_does_not_block_ku2(self):
        first = self.start("KU1")
        self.session.record_audio(b"\1\0" * 100)
        await self.end(first)
        wav = next(self.root.rglob("*.wav"))
        original = wav.read_bytes()
        wav.unlink()
        pcm = wav.with_suffix(".pcm")
        raw = pcm.read_bytes()
        pcm.write_bytes(raw[:-1])
        assert not self.snapshot()["recording"]["retryable"]
        pcm.write_bytes(raw)
        assert self.snapshot()["recording"]["retryable"]
        stale = self.command(first)
        second = self.start("KU2")
        self.session.record_audio(b"\1\0" * 100)
        for invalid in (stale, self.command(second), self.command("another-day")):
            with self.assertRaises(HTTPException) as raised:
                await main.local_command(invalid)
            assert raised.exception.status_code == 409
        command = self.command(first)
        release = Event()
        recover = main.recover_recordings

        def delayed(sid, **kwargs):
            release.wait(10)
            recover(sid, **kwargs)

        with patch.object(main, "recover_recordings", side_effect=delayed) as retried:
            try:
                result = await asyncio.wait_for(main.local_command(command), timeout=3)
                assert result["status"] == "acknowledged"
                assert await main.local_command(command) == result
                assert self.snapshot()["recording_outcomes"][0]["state"] == "finalizing"
                with self.assertRaises(HTTPException):
                    await main.local_command(self.command(first))
                self.session.record_audio(b"\2\0" * 100)
                assert self.session.soniox_activated and not main.app.state.hosting_draining
            finally:
                release.set()
                await self.session.drain_exports()
            segments = {row["segment_id"] for row in self.snapshot()["recordings"] if row["service_id"] == first}
            retried.assert_called_once_with({first}, recheck_ready=True, segment_ids=segments)
        assert wav.read_bytes() == original
        snapshot = self.snapshot()
        assert [row["state"] for row in snapshot["recording_outcomes"]] == ["ready", "recording"]
        assert snapshot["service_day"]["closed_at"] is None
        await self.end(second)
        self.store.close_day("booth", self.snapshot()["sequence"], "close")
        assert self.snapshot()["local_safe"]
