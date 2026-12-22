"""A producer can propose changes, but only a named verifier can publish them."""

from hashlib import sha256
import json
from pathlib import Path

from fastapi import FastAPI
from fastapi.testclient import TestClient
import pytest

from service_api import make_service_router
from service_store import ServiceStore


@pytest.fixture
def live(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> tuple[ServiceStore, str, str, TestClient, TestClient]:
    store = ServiceStore(tmp_path / "booth.sqlite3", invitation_keys={"test": b"x" * 32}, invitation_key_id="test")
    sid = store.prepare_service("KU1", run_id="run")["service_id"]
    store.start_service(sid, run_id="run", action_id="start")
    pid = store.append_passage(sid, "Jangan putus asa.", "Lose hope.")["passage_id"]
    store.append_passage(sid, "Mari berdoa.", "Let us pray.")
    person = store.add_verifier("Maya")
    invite = store.invite(sid, person["verifier_id"])
    monkeypatch.setenv("HARMONI_PRODUCER_GRANTS", json.dumps({
        sha256(b"fixture").hexdigest(): {"producer_id": "test", "services": [sid]},
    }))
    app = FastAPI()
    app.include_router(make_service_router(store, lambda: None, lambda: "fixture", lambda: "run"))
    producer = TestClient(app, headers={"Authorization": "Bearer fixture"})
    verifier = TestClient(app)
    response = verifier.post("/api/verifier/invitations/accept", json={"code": invite["verification_code"]})
    assert response.status_code == 200
    return store, sid, pid, producer, verifier


def proposal(pid: str) -> dict:
    return {"external_id": "first", "passage_id": pid, "base_revision": 1, "changes": {"en": "Do not lose hope."}}


def test_suggestion_requires_named_human_and_stays_private(live: tuple) -> None:
    store, sid, pid, producer, verifier = live
    source = f"/api/producer/services/{sid}"
    queue = f"/api/verifier/services/{sid}/suggestions"
    assert verifier.get(source + "/passages").status_code == 401
    assert producer.get("/api/producer/services/unassigned/passages").status_code == 403
    stream = producer.get(source + "/passages")
    assert stream.headers["Cache-Control"] == "no-store"
    first = stream.json()["passages"][0]
    assert first["neighbors"][0]["en"] == "Let us pray."
    assert set(first) == {"cursor", "passage_id", "order", "en", "id", "revision", "neighbors"}
    assert not producer.get(source + "/passages", params={"after": stream.json()["next"]}).json()["passages"]
    path = source + "/suggestions"
    result = producer.post(path, json=proposal(pid)).json()
    assert producer.post(path, json=proposal(pid)).json() == result
    assert producer.post(path, json={**proposal(pid), "changes": {"en": "Never"}}).status_code == 409
    assert producer.post(path, json={**proposal(pid), "changes": {"en": " "}}).status_code == 422
    assert producer.get(queue).status_code == 401
    assert verifier.get(queue, headers={"Origin": "https://other.example"}).status_code == 403
    suggestion, = verifier.get(queue).json()["suggestions"]
    assert suggestion["suggestion_id"] == result["suggestion_id"] and "producer_id" not in suggestion
    assert "Do not lose hope." not in json.dumps(store.snapshot(sid))
    accept = f"{queue}/{result['suggestion_id']}/accept"
    action = {"action_id": "confirm"}
    assert producer.post(accept, json=action).status_code == 401
    receipt = verifier.post(accept, json=action).json()
    assert receipt["passage"]["en"] == "Do not lose hope."
    assert receipt["passage"]["id"] == "Jangan putus asa."
    assert verifier.post(accept, json=action).json() == receipt
    assert verifier.get(queue).json() == {"suggestions": []}
    assert store.passage_detail(sid, pid)["revision"] == 2


def test_edited_suggestion_and_correction_commit_together(live: tuple) -> None:
    store, sid, pid, producer, verifier = live
    proposal_url = f"/api/producer/services/{sid}/suggestions"
    root = f"/api/verifier/services/{sid}"
    suggestion = producer.post(proposal_url, json=proposal(pid)).json()["suggestion_id"]
    edit = {"action_id": "edit", "base_revision": 1, "suggestion_id": suggestion, "changes": {"en": "Keep hoping."}}
    other = store.snapshot(sid)["passages"][1]["passage_id"]
    assert verifier.post(f"{root}/passages/{other}/corrections", json=edit).status_code == 409
    assert store.passage_detail(sid, other)["revision"] == 1
    store.correct(verifier.cookies["harmoni_verifier"], sid, pid, 1, {"id": "Jangan menyerah."}, "prior")
    stale = verifier.post(f"{root}/suggestions/{suggestion}/accept", json={"action_id": "stale"})
    assert stale.status_code == 409 and stale.json()["detail"]["current"]["revision"] == 2
    edited = verifier.post(f"{root}/passages/{pid}/corrections", json={**edit, "base_revision": 2})
    assert edited.json()["passage"]["en"] == "Keep hoping."
    assert verifier.get(root + "/suggestions").json()["suggestions"] == []


def test_dismissal_and_end_cannot_publish(live: tuple) -> None:
    store, sid, pid, producer, verifier = live
    source = f"/api/producer/services/{sid}/suggestions"
    queue = f"/api/verifier/services/{sid}/suggestions"
    first = producer.post(source, json=proposal(pid)).json()["suggestion_id"]
    dismiss = verifier.post(f"{queue}/{first}/dismiss", json={"action_id": "dismiss"})
    assert dismiss.json()["state"] == "dismissed"
    assert verifier.post(f"{queue}/{first}/accept", json={"action_id": "late"}).status_code == 409
    other = producer.post(source, json={**proposal(pid), "external_id": "second"}).json()["suggestion_id"]
    store.begin_end(sid, action_id="end")
    store.end_service(sid, action_id="seal")
    assert verifier.post(f"{queue}/{other}/accept", json={"action_id": "closed"}).status_code == 409
    assert producer.post(source, json={**proposal(pid), "external_id": "third"}).status_code == 409
    assert store.passage_detail(sid, pid)["revision"] == 1
