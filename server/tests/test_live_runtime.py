"""Check the server entry points used by the Viewer, Verifier and Control Panel."""

import subprocess
from uuid import uuid4

from fastapi.testclient import TestClient
import pytest
from starlette.websockets import WebSocketDisconnect

import main
import recording
from audio_timeline import AudioTimeline, CapturedChunk
from live_passages import LivePassages
from models import ActiveSession, ConnectionManager


def test_timeline_excludes_audio_that_never_reached_provider():
    timeline = AudioTimeline(sample_rate=1000)
    timeline.sent(CapturedChunk(b"\x00\x00" * 100, "first", 0, 1000, 1, 300))
    timeline.sent(CapturedChunk(b"\x00\x00" * 100, "first", 300, 1000, 1, 600))
    token = timeline.map_token({"start_ms": 50, "end_ms": 150}, 300)
    assert (token["start_ms"], token["end_ms"]) == (350, 650)
    assert token["_audio_ranges"] == [
        {"segment_id": "first", "start_frame": 50, "end_frame": 100},
        {"segment_id": "first", "start_frame": 300, "end_frame": 350},
    ]


def test_delayed_translation_uses_its_original_passage_id():
    timeline = LivePassages()

    def token(text, status):
        return {"text": text, "translation_status": status, "is_final": True}

    first, second = timeline.observe({"tokens": [
        token("Selamat pagi.", "original"), token("<end>", "original"),
        token("Mari kita berdoa.", "original"), token("<end>", "original"),
    ]})
    assert first.en_text == ""
    translation, = timeline.observe({"tokens": [token("Good morning.", "translation"), token("<end>", "translation")]})
    assert translation.passage_id == first.passage_id
    assert translation.en_text == "Good morning."
    translation, = timeline.observe({"tokens": [token("Let us pray.", "translation"), token("<end>", "translation")]})
    assert translation.passage_id == second.passage_id
    assert translation.en_text == "Let us pray."


def test_translations_with_early_endpoints_stay_paired_through_final_flush():
    passages = LivePassages()

    def tokens(status: str, *words: str) -> dict:
        return {"tokens": [{"text": word, "is_final": True, "translation_status": status} for word in words]}

    passages.observe(tokens("translation", "Peace.", "<end>", "Amen.", "<end>"))
    first, = passages.observe(tokens("original", "Damai.", "<end>", "Amin."))
    last, = passages.flush()
    assert [(p.id_text, p.en_text) for p in (first, last)] == [("Damai.", "Peace."), ("Amin.", "Amen.")]
    assert first.passage_id != last.passage_id
    assert passages.flush() == []


@pytest.mark.asyncio
@pytest.mark.parametrize("failure", [None, subprocess.TimeoutExpired("upload", 8), OSError("unavailable")])
async def test_final_archive_attempt_is_bounded_and_outages_leave_closure_available(monkeypatch, failure):
    attempts = []

    def upload(args, *, cwd, env, stdout, stderr, timeout, check, creationflags):
        attempts.append((args, timeout))
        assert cwd.name == "server"
        assert creationflags == getattr(subprocess, "CREATE_NO_WINDOW", 0)
        assert env["HARMONI_DATA_DIR"] == str(main.DATA_DIR)
        assert env["HARMONI_RECORDINGS_DIR"] == str(recording.recording_root())
        if failure:
            raise failure
        return subprocess.CompletedProcess(args, 0)

    monkeypatch.setenv("HARMONI_ARCHIVE_URL", "https://fixture.invalid")
    monkeypatch.setenv("HARMONI_ARCHIVE_KEY", "fixture-handoff-key")
    monkeypatch.setattr(main.subprocess, "run", upload)
    await main.attempt_archive_handoff()
    assert attempts == [([main.sys.executable, "-m", "hosted_worker", "upload"], 8)]


@pytest.mark.usefixtures("isolated_booth")
def test_live_correction_replays_to_same_service_and_local_controls_keep_scope(monkeypatch, tmp_path):
    session = ActiveSession(admin_token=main.store.booth_passphrase())
    monkeypatch.setattr(main, "session_state", session)
    monkeypatch.setattr(main, "manager", ConnectionManager())
    monkeypatch.setattr(main, "RUN_ID", uuid4().hex)
    monkeypatch.setattr(main, "LOCAL_TOKEN", "local-integration-token")
    monkeypatch.setattr(main.app.state, "hosting_draining", False, raising=False)
    monkeypatch.setenv("HARMONI_RECORDINGS_DIR", str(tmp_path))
    monkeypatch.setattr(recording.shutil, "which", lambda _: None)
    monkeypatch.setattr(main.store, "close_due_days", lambda: [])

    async def no_hardware(*_args):
        return

    async def provider(_queue, _manager, _session, finish):
        await finish.wait()

    monkeypatch.setattr(main, "audio_ingest_task", no_hardware)
    monkeypatch.setattr(main, "soniox_translation_task", provider)

    local = {"Authorization": "Bearer local-integration-token"}
    with TestClient(main.app, client=("127.0.0.1", 43100)) as admin:
        spare = TestClient(main.app)
        token = admin.post("/api/admin/login", json={"password": main.ADMIN_PASSWORD}).json()["access_token"]
        credentials = {"Authorization": f"Bearer {token}"}
        snapshot = admin.get("/api/admin/service-status", headers=credentials).json()
        service = admin.post("/api/admin/services", json={"name": "KU1"}, headers=credentials).json()
        sid = service["service_id"]
        person = admin.post("/api/admin/verifiers", json={"name": uuid4().hex}, headers=credentials).json()
        invite = admin.post(f"/api/admin/services/{sid}/invitations", headers=credentials,
                            json={"verifier_id": person["verifier_id"]}).json()
        verifier = TestClient(main.app)
        accepted = verifier.post("/api/verifier/invitations/accept", json={"code": invite["verification_code"]})
        assert accepted.status_code == 200
        start = {"active": True, "service_id": sid, "run_id": snapshot["run_id"],
                 "expected_sequence": snapshot["sequence"], "action_id": uuid4().hex}
        changed = {**start, "expected_input": "file:previous.wav"}
        assert admin.post("/api/admin/session/toggle", headers=credentials, json=changed).status_code == 409
        assert not session.soniox_activated
        assert admin.post("/api/admin/session/toggle", headers=credentials, json=start).status_code == 200
        monkeypatch.setenv("HARMONI_EMAIL_SERVICES", "")
        selected = spare.post("/api/viewer/resolve", json={"passphrase": session.admin_token}).json()["service"]
        assert selected["service_id"] == sid and selected["email_delivery"] == "disabled"
        subscriptions = f"/api/viewer/services/{sid}/subscriptions"
        opt_in = {"action_id": "mail-test", "email": "test@example.org", "consent": True}
        assert spare.post(subscriptions, json=opt_in).status_code == 409
        with main.store.connection() as db:
            assert not db.execute("SELECT 1 FROM hosted_subscriptions WHERE service_id=?", (sid,)).fetchone()
        monkeypatch.setenv("HARMONI_EMAIL_SERVICES", sid)
        monkeypatch.setenv("HARMONI_ARCHIVE_URL", "https://archive.example.org")
        monkeypatch.setenv("HARMONI_ARCHIVE_KEY", "k" * 32)
        receipt = spare.post(subscriptions, json=opt_in).json()
        assert receipt["email_delivery"] == "pending"
        monkeypatch.setenv("HARMONI_ARCHIVE_URL", "")
        assert spare.post(subscriptions + "/cancel", json={"cancel_token": receipt["cancel_token"]}).json()["status"] == "canceled"


        async def publish_sample():
            captured = session.record_audio(b"\x01\x00" * 1600, session.session_start_ts + 0.1)
            timeline = AudioTimeline(16000)
            timeline.sent(captured)
            await main.manager.broadcast({"tokens": [
                timeline.map_token({"text": "Filipina.", "start_ms": 0, "end_ms": 100,
                                    "translation_status": "original", "is_final": True}, 0),
                {"text": "Philippines.", "translation_status": "translation", "is_final": True},
                {"text": "<end>", "is_final": True},
            ]})

        admin.portal.call(publish_sample)
        with spare.websocket_connect("/ws/listen") as viewer:
            viewer.send_json({"version": 2, "service_id": sid})
            frame = viewer.receive_json()
            assert frame["type"] == "snapshot"
            assert viewer.receive_json() == {"type": "ready", "service_id": sid}
            passage, = frame["passages"]
            pid = passage["passage_id"]
            correction = {"base_revision": passage["revision"], "action_id": uuid4().hex,
                          "changes": {"id": "Filipi.", "en": "Philippi."}}
            response = verifier.post(f"/api/verifier/services/{sid}/passages/{pid}/corrections", json=correction)
            assert response.status_code == 200, response.text
            message = viewer.receive_json()
            if message["type"] == "interim":
                message = viewer.receive_json()
            assert message["passage"]["passage_id"] == pid
            assert (message["passage"]["id"], message["passage"]["en"]) == ("Filipi.", "Philippi.")

        with spare.websocket_connect("/ws/listen") as legacy:
            legacy.send_json({"token": session.admin_token, "caption_history": True})
            with pytest.raises(WebSocketDisconnect) as closed:
                legacy.receive_json()
            assert closed.value.code == 1008

        assert spare.get("/api/local/status", headers=local).status_code == 404
        current = admin.get("/api/local/status", headers=local).json()
        end = {**start, "active": False, "expected_sequence": current["sequence"], "action_id": uuid4().hex}
        response = admin.post("/api/admin/session/toggle", headers=credentials, json=end)
        assert response.status_code == 200, response.text
        clip = verifier.get(f"/api/verifier/services/{sid}/passages/{pid}/clip")
        assert clip.status_code == 200 and clip.content.startswith(b"RIFF")
        assert int(clip.headers["X-Clip-Duration-Ms"]) == 100
        for lang, wording in (("id", "Filipi."), ("en", "Philippi.")):
            subtitle_path = f"/api/admin/services/{sid}/subtitles/{lang}"
            assert spare.get(subtitle_path).status_code == 401
            subtitle = admin.get(subtitle_path, headers=credentials)
            assert subtitle.status_code == 200 and "00:00:00,100" in subtitle.text and wording in subtitle.text
        snapshot = admin.get("/api/local/status", headers=local).json()
        # A normal End queues durable snapshots even on a booth with no archive.
        # The operator and verifier should see the same availability.
        editorial = f"/api/verifier/services/{sid}/editorial"
        assert main.archive_transfer.status(sid)["transcript"]["state"] == "pending"
        assert set(snapshot["handoff"].values()) == {"unavailable"}
        assert verifier.get(editorial).json()["handoff"] == "unavailable"
        with monkeypatch.context() as configured:
            configured.setenv("HARMONI_ARCHIVE_URL", "https://archive.example.org")
            configured.setenv("HARMONI_ARCHIVE_KEY", "incomplete")
            assert verifier.get(editorial).json()["handoff"] == "unavailable"
            configured.setenv("HARMONI_ARCHIVE_KEY", "k" * 32)
            assert admin.get("/api/local/status", headers=local).json()["handoff"]["text"] == "pending"
            review = verifier.get(editorial).json()
            assert review["handoff"] == "pending" and not review["ready"]
        first_export, = tmp_path.rglob("*.wav")
        expected_audio = first_export.read_bytes()
        second = admin.post("/api/admin/services", json={"name": "KU2"}, headers=credentials).json()["service_id"]
        second_start = {**start, "service_id": second, "action_id": uuid4().hex, "expected_sequence": snapshot["sequence"]}
        assert admin.post("/api/admin/session/toggle", headers=credentials, json=second_start).status_code == 200
        assert admin.post("/api/admin/session/toggle", headers=credentials, json=end).json()["service"]["service_id"] == sid
        assert session.soniox_activated and session.current_service_id == second
        admin.portal.call(publish_sample)

        current = admin.get("/api/local/status", headers=local).json()
        command = {"run_id": current["run_id"], "expected_sequence": current["sequence"], "service_id": second,
                   "command_id": uuid4().hex, "command": "emergency_end", "public_admin_failed": True, "local_admin_failed": True}
        accepted = admin.post("/api/local/commands", headers=local, json=command)
        assert accepted.status_code == 200 and accepted.json()["requires_drain"], accepted.text
        assert admin.post("/api/local/commands", headers=local, json=command).json() == accepted.json()

        first_export.write_bytes(expected_audio[:44])
        assert next(row for row in recording.recording_status() if row["service_id"] == sid)["state"] == "failed"
        original = first_export.with_suffix(".pcm")
        offline = original.rename(original.with_suffix(".offline"))
        drain = {"run_id": current["run_id"], "service_id": second, "command": "drain",
                 "resume_command_id": command["command_id"], "command_id": uuid4().hex,
                 "expected_sequence": accepted.json()["sequence"]}
        result = admin.post("/api/local/commands", headers=local, json=drain)
        assert result.status_code == 200 and not result.json()["local_safe"], result.text
        assert result.json()["state"] == "interrupted"
        offline.rename(original)
        (original.parent / "another-day.pcm.json").write_text('{"service_id":"unrelated","state":"failed"}')
        retry = {**drain, "command_id": uuid4().hex, "expected_sequence": result.json()["sequence"]}
        recovered = admin.post("/api/local/commands", headers=local, json=retry)
        assert recovered.status_code == 200 and recovered.json()["local_safe"], recovered.text
        assert first_export.read_bytes() == expected_audio
        assert {row["service_name"] for row in recovered.json()["recordings"]} == {"KU1", "KU2"}
        assert admin.get(f"/api/local/commands/{command['command_id']}", headers=local).json()["local_safe"]
