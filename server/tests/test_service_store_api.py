from concurrent.futures import ThreadPoolExecutor
from datetime import datetime
from threading import Barrier

from fastapi import FastAPI
from fastapi.testclient import TestClient
import pytest

from archive_journal import ArchiveJournal
from service_api import make_service_router
from service_store import DomainError, SINGAPORE, ServiceStore


@pytest.fixture
def store(tmp_path):
    store = ServiceStore(
        tmp_path / "harmoni.sqlite3", invitation_keys={"test": b"x" * 32}, invitation_key_id="test",
    )
    store.booth_passphrase("audiénce")
    return store


def start(store, name="KU1", sequence=None, day=None):
    service = store.prepare_service(name, run_id="run", day=day)
    return store.start_service(
        service["service_id"], run_id="run", action_id=f"start:{name}", expected_sequence=sequence,
    )


def end(store, service):
    service_id = service["service_id"]
    action = f"end:{service_id}"
    store.begin_end(service_id, action_id=action, expected_sequence=service["sequence"])
    return store.end_service(service_id, action_id=action)


def invite(store, service_id, name="Maya"):
    account = store.add_verifier(name)
    return store.invite(service_id, account["verifier_id"])


def test_audience_resolution_tracks_live_joins_and_final_service(store):
    first = start(store)
    first_id = first["service_id"]
    both, first_only, second_only, late = (store.issue_reader(passphrase="audiénce") for _ in range(4))
    assert store.resolve_reader(both)["service"]["service_id"] == first_id
    store.resolve_reader(first_only)
    first = end(store, first)
    assert store.resolve_reader(second_only)["phase"] == "waiting"
    with pytest.raises(DomainError):
        store.authorize_reader(second_only, first_id)

    second = start(store, "KU2", first["sequence"])
    second_id = second["service_id"]
    assert store.resolve_reader(second_only)["service"]["service_id"] == second_id
    assert store.resolve_reader(both)["service"]["service_id"] == first_id
    store.resolve_reader(both, second_id, join=True)
    assert store.resolve_reader(both, first_id)["service"]["service_id"] == first_id
    assert store.resolve_reader(both)["service"]["service_id"] == second_id
    second = end(store, second)

    assert store.resolve_reader(late)["phase"] == "waiting"
    store.close_day("run", second["sequence"], "close")
    assert store.resolve_reader(late)["service"]["service_id"] == second_id
    assert store.resolve_reader(first_only)["service"]["service_id"] == first_id
    assert store.resolve_reader(both)["service"]["service_id"] == second_id
    with pytest.raises(DomainError):
        store.authorize_reader(late, first_id)
    with pytest.raises(DomainError):
        store.authorize_reader(first_only, second_id)


def test_interrupted_service_keeps_private_review_but_closes_reader_access(store: ServiceStore) -> None:
    first = start(store)
    sid = first["service_id"]
    reader = store.issue_reader(passphrase="audiénce")
    store.resolve_reader(reader)
    token, _ = store.accept_invitation(invite(store, sid)["verification_code"])
    passage = store.append_passage(sid, "Damai", "Peace")
    store.authorize_reader(reader, sid)
    store.reconcile_interrupted("restarted")
    assert store.resolve_reader(reader)["phase"] == "pending"
    with pytest.raises(DomainError, match="Service access unavailable"):
        store.authorize_reader(reader, sid)
    with pytest.raises(DomainError, match="Service access unavailable"):
        store.report_flag(reader, sid, passage["passage_id"], 1, "flag", "en")
    assert store.verifier_assignment(token, sid)
    assert store.snapshot(sid)["passages"][0]["en"] == "Peace"


def test_live_review_freezes_at_end_and_keeps_receipts(store: ServiceStore) -> None:
    first = start(store)
    sid = first["service_id"]
    token, _ = store.accept_invitation(invite(store, sid)["verification_code"])
    pid = store.append_passage(sid, "Damai", "Peace")["passage_id"]
    report = store.report_flag(token, sid, pid, 1, "report", "en", source="verifier")
    case, = store.flag_cases(token, sid)
    decision = (token, sid, case["case_id"], case["version"], "resolved")
    receipt = store.dispose_flag(*decision, "resolve")
    end(store, first)
    assert store.report_flag(token, sid, pid, 1, "report", "en", source="verifier") == report
    assert store.dispose_flag(*decision, "resolve") == receipt
    with pytest.raises(DomainError, match="Live review has ended"):
        store.report_flag(token, sid, pid, 1, "new-report", "en", source="verifier")
    with pytest.raises(DomainError, match="Live review has ended"):
        store.dispose_flag(*decision, "new-decision")


@pytest.mark.parametrize("finish", ["KU2", "skip", "overnight"])
def test_late_ku1_keeps_the_current_booth_waiting_for_ku2(store, monkeypatch, finish):
    monkeypatch.setattr(store, "today", lambda: "2026-12-13")
    first = end(store, start(store))
    late = datetime(2026, 12, 13, 22, 11, tzinfo=SINGAPORE)
    assert store.close_due_days(now=late) == []
    assert store.status("run")["service_day"]["closed_at"] is None
    assert store.resolve_reader(store.issue_reader(passphrase="audiénce"))["phase"] == "waiting"
    if finish == "KU2":
        second = end(store, start(store, "KU2", first["sequence"]))
        closed, = store.close_due_days(now=late)
        assert closed["final_service_id"] == second["service_id"]
    elif finish == "skip":
        closed = store.close_day("run", first["sequence"], "finish", skip=True)
        assert closed["skipped_ku2"]
    else:
        closed, = store.close_due_days(now=datetime(2026, 12, 14, tzinfo=SINGAPORE))
        assert closed["final_service_id"] == first["service_id"]


def test_standby_restart_keeps_ku1_and_cutoff_advances_current_run(store, monkeypatch):
    monkeypatch.setattr(store, "today", lambda: "2026-12-13")
    first = end(store, start(store))
    prepared = store.prepare_service("KU2", run_id="run")
    store.reconcile_interrupted("restarted")
    standby = store.status("restarted")
    assert standby["service"]["service_id"] == first["service_id"]
    assert store.prepare_service("KU2", run_id="restarted")["service_id"] == prepared["service_id"]
    assert store.resolve_reader(store.issue_reader(passphrase="audiénce"))["phase"] == "waiting"
    closed, = store.close_due_days(now=datetime(2026, 12, 13, 22, 0, tzinfo=SINGAPORE))
    assert closed["run_id"] == "restarted"
    assert closed["final_service_id"] == first["service_id"]
    with pytest.raises(DomainError, match="state changed"):
        store.close_day("restarted", standby["sequence"], "stale-stop")
    assert store.close_due_days(now=datetime(2026, 12, 13, 23, 0, tzinfo=SINGAPORE)) == []


@pytest.mark.parametrize("name", ["KU1", "KU2"])
def test_overnight_start_closes_previous_day_atomically(
    store: ServiceStore, monkeypatch: pytest.MonkeyPatch, name: str,
) -> None:
    store.journal = ArchiveJournal(store.path, "test", b"x" * 32)
    monkeypatch.setattr(store, "today", lambda: "2026-12-13")
    first = end(store, start(store, name))
    monkeypatch.setattr(store, "today", lambda: "2026-12-14")
    midnight = datetime(2026, 12, 14, 0, 2, tzinfo=SINGAPORE)
    assert store.close_due_days(now=midnight, hosting_run_id="run") == []
    next_id = store.prepare_service("KU1", run_id="run")["service_id"]
    assert store.status("run")["can_resume"]

    def start_next() -> dict:
        return store.start_service(next_id, run_id="run", action_id="next", expected_sequence=first["sequence"])

    def fail_enrolment(*_args: object) -> None:
        raise RuntimeError("Simulated archive error")

    with monkeypatch.context() as patch:
        patch.setattr(store.journal, "enrol", fail_enrolment)
        with pytest.raises(RuntimeError, match="Simulated archive error"):
            start_next()
    assert store.status("run")["can_resume"]
    second = start_next()
    assert start_next() == second
    assert second["sequence"] == first["sequence"] + 1
    assert store.status("run")["day"] == "2026-12-14"
    assert store.status("run")["service_day"]["closed_at"] is None
    with store.connection() as db:
        old = db.execute("SELECT * FROM service_days WHERE day='2026-12-13'").fetchone()
        assert old["closed_at"] is not None and old["final_service_id"] == first["service_id"]
        closures = db.execute("SELECT day FROM d1_changes WHERE kind='closure'").fetchall()
        assert [row["day"] for row in closures] == ["2026-12-13"]


def test_overnight_start_leaves_interrupted_day_pending(store: ServiceStore) -> None:
    old_day = "2026-12-13"
    ku1 = start(store, day=old_day)
    store.begin_end(ku1["service_id"], action_id="emergency")
    store.end_service(ku1["service_id"], action_id="emergency", interrupted=True)
    end(store, start(store, "KU2", day=old_day))
    start(store, "Christmas", day="2026-12-14")
    with store.connection() as db:
        old = db.execute("SELECT * FROM service_days WHERE day=?", (old_day,)).fetchone()
        assert old["closed_at"] is None and old["final_service_id"] is None


@pytest.mark.parametrize("name", ["KU1", "KU2"])
def test_resume_preserves_review_and_attendance_across_cutoff(store, monkeypatch, name):
    monkeypatch.setattr(store, "today", lambda: "2026-12-13")
    live = start(store, name)
    sid = live["service_id"]
    reader = store.issue_reader(passphrase="audiénce")
    assert store.resolve_reader(reader)["service"]["service_id"] == sid
    token, _ = store.accept_invitation(invite(store, sid)["verification_code"])
    initial = store.append_passage(sid, "Damai", "Peace")
    corrected = store.correct(token, sid, initial["passage_id"], 1, {"en": "Peace."}, "fix")
    ended = end(store, live)
    assert store.status("run")["can_resume"]
    for when in [datetime(2026, 12, 13, 22, 10, tzinfo=SINGAPORE), datetime(2026, 12, 14, tzinfo=SINGAPORE)]:
        assert store.close_due_days(now=when, hosting_run_id="run") == []
    monkeypatch.setattr("service_store._now", lambda: ended["ended_at"] + 23)
    request = dict(run_id="run", action_id="continue", expected_sequence=ended["sequence"])
    resumed = store.resume_service(sid, **request)
    assert resumed == store.resume_service(sid, **request)
    assert resumed["started_at"] == live["started_at"] and resumed["ended_at"] is None
    assert resumed["edition_id"] == live["edition_id"] and resumed["day"] == live["day"]
    assert not store.status("run")["can_resume"]
    assert store.resolve_reader(reader, sid)["phase"] == "live"
    more = store.append_passage(sid, "Lagi", "Again")
    edit = store.correct(token, sid, more["passage_id"], 1, {"en": "Again."}, "after")
    last = store.append_passage(sid, "Amin", "Amen")
    assert store.snapshot(sid)["passages"] == [corrected["passage"], edit["passage"], last]
    assert edit["passage"]["resume_seconds"] == 23 and edit["passage"]["gap"]
    assert not last["gap"] and "resume_seconds" not in last
    event, first, changed, _ = store.events(sid, ended["cursor"])
    assert event["service"]["state"] == "live"
    assert first["passage"]["resume_seconds"] == changed["passage"]["resume_seconds"] == 23
    with store.connection() as db:
        assert db.execute("SELECT COUNT(*) FROM attendance").fetchone()[0] == 1


def test_resume_marker_counts_draining_and_repeated_stops_before_speech(store, monkeypatch):
    live = start(store)
    sid = live["service_id"]
    base = live["started_at"]
    for stop, restart in [(10, 18), (20, 32)]:
        monkeypatch.setattr("service_store._now", lambda: base + stop)
        store.begin_end(sid, action_id=f"end-{stop}")
        monkeypatch.setattr("service_store._now", lambda: base + stop + 5)
        ended = store.end_service(sid, action_id=f"end-{stop}")
        monkeypatch.setattr("service_store._now", lambda: base + restart)
        store.resume_service(sid, run_id="run", action_id=f"resume-{restart}", expected_sequence=ended["sequence"])
    assert store.append_passage(sid, "Salam", "Peace")["resume_seconds"] == 20
    assert not store.append_passage(sid, "Amin", "Amen")["gap"]


def test_resume_rejects_earlier_custom_interrupted_and_closed_services(store):
    first = end(store, start(store))
    sid = first["service_id"]
    store.prepare_service("KU2", run_id="run")
    assert store.status("run")["can_resume"]

    def rejected(service_id, run="run"):
        with pytest.raises(DomainError) as error:
            store.resume_service(service_id, run_id=run, expected_sequence=store.status(run)["sequence"], action_id="bad")
        assert error.value.status == 409

    rejected(sid, "another-run")
    second = start(store, "KU2")
    rejected(sid)
    ended = end(store, second)
    rejected(sid)
    store.close_day("run", ended["sequence"], "shutdown")
    assert not store.status("run")["can_resume"]
    rejected(second["service_id"])
    custom = end(store, start(store, "Wedding"))
    assert not store.status("run")["can_resume"]
    rejected(custom["service_id"])
    repeat = store.prepare_service("KU1", run_id="run")["service_id"]
    store.start_service(repeat, run_id="run", action_id="new-ku")
    store.begin_end(repeat, action_id="emergency")
    rejected(repeat)
    store.end_service(repeat, action_id="emergency", interrupted=True)
    assert not store.status("run")["can_resume"]
    rejected(repeat)


@pytest.mark.parametrize("other", ["start", "shutdown"])
def test_resume_and_next_booth_decision_are_mutually_exclusive(store, other):
    ended = end(store, start(store))
    sid, sequence = ended["service_id"], ended["sequence"]
    barrier = Barrier(2)

    def attempt(action):
        barrier.wait()
        try:
            action()
            return 200
        except DomainError as error:
            return error.status

    with ThreadPoolExecutor(2) as workers:
        resume = workers.submit(attempt, lambda: store.resume_service(
            sid, run_id="run", action_id="resume", expected_sequence=sequence,
        ))
        decision = workers.submit(attempt, lambda: start(store, "KU2", sequence) if other == "start"
                                  else store.close_day("run", sequence, "skip", skip=True))
    assert sorted([resume.result(), decision.result()]) == [200, 409]
    status = store.status("run")
    assert status["sequence"] == sequence + 1
    assert not status["can_resume"]
    if resume.result() == 200:
        assert status["service"]["service_id"] == sid and status["service"]["state"] == "live"
        assert status["service_day"]["closed_at"] is None


def test_invitation_acceptance_and_device_revocation_are_separate(store):
    service_id = store.prepare_service("KU1", run_id="run")["service_id"]
    pending = invite(store, service_id)
    assert store.preview_invitation(pending["verification_code"])["service"]["state"] == "prepared"
    token, grant = store.accept_invitation(pending["verification_code"])
    with pytest.raises(DomainError, match="already used"):
        store.accept_invitation(pending["verification_code"])
    with store.transaction() as db:
        db.execute("UPDATE invitations SET expires_at=0 WHERE invitation_id=?", (pending["invitation_id"],))
    assert store.verifier_assignment(token, service_id)["assignment_id"] == grant["assignment_id"]
    device = store.invitations(service_id)["assignments"][0]["devices"][0]
    store.revoke_device(service_id, grant["assignment_id"], device["session_id"])
    with pytest.raises(DomainError):
        store.verifier_assignment(token, service_id)
    new_token, new_grant = store.accept_invitation(invite(store, service_id)["verification_code"])
    assert new_grant["assignment_id"] == grant["assignment_id"]
    store.revoke_assignment(service_id, grant["assignment_id"])
    with pytest.raises(DomainError):
        store.verifier_assignment(new_token, service_id)


def test_corrections_compare_revision_and_preserve_original_through_machine_tail(store):
    service_id = start(store)["service_id"]
    token, grant = store.accept_invitation(invite(store, service_id)["verification_code"])
    passage_id = store.append_passage(service_id, "Filipina", "")["passage_id"]
    before = store.snapshot(service_id)["cursor"]
    correction = {"id": "Filipi", "en": "Philippi"}
    receipt = store.correct(token, service_id, passage_id, 1, correction, "fix")
    assert receipt == store.correct(token, service_id, passage_id, 1, correction, "fix")
    assert receipt == store.correction_receipt(token, service_id, "fix")
    with pytest.raises(DomainError) as conflict:
        store.correct(token, service_id, passage_id, 1, {"en": "another result"}, "new")
    assert conflict.value.status == 409
    assert conflict.value.detail["current"]["id"] == "Filipi"
    late = store.append_passage(service_id, "Filipina", "the Philippines", passage_id=passage_id)
    assert late["en"] == "Philippi"
    assert store.passage_detail(service_id, passage_id)["original_en"] == "the Philippines"
    event, = store.events(service_id, before)
    assert event["type"] == "passage.replaced"
    assert event["passage"]["changed"] == ["id", "en"]
    assert event["passage"] == receipt["passage"]
    with store.connection() as db:
        assert db.execute(
            "SELECT actor_id FROM revisions WHERE passage_id=? AND revision=2", (passage_id,),
        ).fetchone()[0] == grant["verifier_id"]


def test_four_flag_buckets_are_private_and_publication_and_disposition_are_atomic(store):
    service_id = start(store)["service_id"]
    token, _ = store.accept_invitation(invite(store, service_id)["verification_code"])
    passage_id = store.append_passage(service_id, "Filipina", "the Philippines")["passage_id"]
    before = store.snapshot(service_id)["cursor"]
    for selection in (None, "id", "en", "both"):
        reader = store.issue_reader(passphrase="audiénce")
        store.resolve_reader(reader)
        flag = store.report_flag(reader, service_id, passage_id, 1, "report", selection)
        assert flag == store.report_flag(reader, service_id, passage_id, 1, "another", "id")
        assert flag == store.report_flag(reader, service_id, passage_id, 1, "report", selection)
    case, = store.flag_cases(token, service_id)
    assert case["counts"] == {"passage": 1, "id": 1, "en": 1, "both": 1}
    assert "browser_key" not in case
    with pytest.raises(DomainError):
        store.correct(token, service_id, passage_id, 1, {"id": "Filipi"}, "resolve",
                      case_id=case["case_id"], case_version=1)
    assert store.events(service_id, before) == []
    store.correct(token, service_id, passage_id, 1, {"id": "Filipi"}, "resolve",
                  case_id=case["case_id"], case_version=0)
    assert len(store.events(service_id, before)) == 1
    assert store.flag_cases(token, service_id)[0]["state"] == "resolved"


def test_skipping_ku2_races_start_and_cutoff_waits_for_end(store):
    first = start(store, day="2026-12-10")
    overnight = datetime(2026, 12, 11, 0, 10, tzinfo=SINGAPORE)
    assert store.close_due_days(now=overnight) == []
    first = end(store, first)
    store.prepare_service("KU2", run_id="run", day="2026-12-10")
    barrier = Barrier(2)

    def contender(action):
        barrier.wait()
        try:
            return action()
        except DomainError as error:
            return error.status

    with ThreadPoolExecutor(2) as workers:
        skip = workers.submit(contender, lambda: store.close_day("run", first["sequence"], "skip", skip=True))
        next_ = workers.submit(contender, lambda: start(store, "KU2", first["sequence"], day="2026-12-10"))
    assert 409 in (skip.result(), next_.result())
    if next_.result() != 409:
        assert store.close_due_days(now=overnight) == []
        second = end(store, next_.result())
        assert store.close_due_days(now=overnight)[0]["final_service_id"] == second["service_id"]
    assert store.close_due_days(now=overnight) == []


def test_routes_use_scoped_secure_cookie_and_refuse_cross_origin_flags(store):
    app = FastAPI()
    app.include_router(make_service_router(store, lambda: None, lambda: "run"))
    client = TestClient(app, base_url="https://harmoni.test")
    resolver = "/api/viewer/resolve"
    assert client.post(resolver, json={}, headers={"Origin": "https://unrelated.test"}).status_code == 403
    assert client.post(resolver, json={}).json()["phase"] == "auth"
    assert client.post(resolver, json={"passphrase": "bad"}).status_code == 401
    service_id = start(store)["service_id"]
    passage_id = store.append_passage(service_id, "satu", "one")["passage_id"]
    snapshot = f"/api/viewer/services/{service_id}/snapshot"
    assert client.get(snapshot).status_code == 401
    response = client.post(resolver, json={"passphrase": "audiénce"})
    assert response.json()["service"]["service_id"] == service_id
    assert {"secure", "httponly", "samesite=strict"} <= set(
        part.strip().lower() for part in response.headers["set-cookie"].split(";")
    )
    route = f"/api/viewer/services/{service_id}/passages/{passage_id}/flags"
    flag = client.post(route, json={"target": ["en", "id"], "observed_revision": 1, "action_id": "flag"})
    assert flag.json()["language"] == "both"
    assert client.post(route, json={
        "target": ["en", "id"], "language": "id", "observed_revision": 1, "action_id": "bad-flag",
    }).status_code == 422
    assert client.get(f"/api/verifier/services/{service_id}/flags").status_code == 401
    assert "flag" not in client.get(snapshot).text
    store.set_booth_passphrase("B")
    assert client.get(snapshot).status_code == 401
    assert client.post(resolver, json={"passphrase": "B"}).json()["phase"] == "live"
