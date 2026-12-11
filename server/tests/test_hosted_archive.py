"""End-to-end archive, private handoff, editorial publication and delivery."""

import wave
from concurrent.futures import ThreadPoolExecutor
from io import BytesIO

import pytest
from fastapi.testclient import TestClient

from hosted_archive import ArchiveTransfer, sign
from hosted_editorial import DeliveryResult, HostedError, HostedStore, canonical_json
from hosted_main import create_app
from service_store import DomainError, ServiceStore


def wav_clip(_service_id: str, _passage_id: str, _context: int) -> tuple[bytes, str]:
    output = BytesIO()
    with wave.open(output, "wb") as wav:
        wav.setnchannels(1)
        wav.setsampwidth(2)
        wav.setframerate(16000)
        wav.writeframes(b"\x00\x00" * 1600)
    return output.getvalue(), "ready"


def start(services: ServiceStore, name: str) -> str:
    service = services.prepare_service(name, run_id="fixture-run")
    service_id = service["service_id"]
    services.start_service(service_id, run_id="fixture-run", action_id=f"start-{name}")
    return service_id


def end(services: ServiceStore, service_id: str) -> None:
    services.begin_end(service_id, action_id=f"end-{service_id}")
    services.end_service(service_id, action_id=f"seal-{service_id}")


def assign(services: ServiceStore, service_id: str, name: str) -> tuple[str, dict]:
    verifier = services.add_verifier(name)
    code = services.invite(service_id, verifier["verifier_id"])["verification_code"]
    return services.accept_invitation(code)


@pytest.fixture
def setup(tmp_path):
    booth = ServiceStore(tmp_path / "booth.sqlite3")
    source = HostedStore(booth)
    sender = ArchiveTransfer(source)
    key = b"fixture-archive-key-for-tests-only"
    app = create_app(tmp_path / "archive", passphrase="fixture-readers", transfer_key=key)
    return booth, source, sender, app, key


def transfer(sender: ArchiveTransfer, client: TestClient, key: bytes, *, component: str | None = None):
    result = []
    for envelope in sender.pending(limit=100):
        if component and envelope["component"] != component:
            continue
        payload = canonical_json(envelope).encode()
        reply = client.post("/api/archive/v1/transfer", content=payload,
                            headers={"X-Harmoni-Signature": sign(key, "transfer", payload)})
        assert reply.status_code == 200, reply.text
        assert reply.headers["X-Harmoni-Signature"] == sign(key, "receipt", reply.content)
        sender.acknowledge(envelope, reply.json())
        result.append(envelope)
    return result


def test_ku1_and_ku2_eligibility_and_private_audio(setup):
    booth, source, sender, app, key = setup
    ku1 = start(booth, "KU1")
    maya, assignment = assign(booth, ku1, "Maya")
    reader = booth.issue_reader()
    booth.resolve_reader(reader)
    passage = booth.append_passage(ku1, "Paulus menulis kepada jemaat di Filipi.", "Paul wrote to the church in Philippi.")
    assert source.subscribe(ku1, reader, "reader@example.org", "enroll-ku1")["status"] == "subscribed"
    original_flag = booth.report_flag(reader, ku1, passage["passage_id"], 1, "same-action", "both")
    end(booth, ku1)
    sender.queue_service(ku1, wav_clip)
    ku2 = start(booth, "KU2")
    other = booth.issue_reader()
    booth.resolve_reader(other)
    booth.append_passage(ku2, "Damai bagimu.", "Peace be with you.")
    end(booth, ku2)
    booth.close_day("fixture-run", booth.status("fixture-run")["sequence"], "close")
    sender.queue_service(ku2, wav_clip)
    with TestClient(app) as client:
        denied = client.post("/api/archive/v1/transfer", content=b'{}', headers={"X-Harmoni-Signature": "forged"})
        assert denied.status_code == 403
        seed = transfer(sender, client, key, component="transcript")
        assert len(seed) == 2
        client.cookies.set("harmoni_reader", reader)
        assert client.get(f"/api/viewer/services/{ku1}/snapshot").status_code in (401, 404)
        transfer(sender, client, key)
        assert sender.status(ku1)["transcript"]["state"] == "acknowledged"
        assert sender.status(ku1)["audio"]["state"] == "acknowledged"
        assert client.post("/api/viewer/resolve", json={}).json()["service"]["service_id"] == ku1
        assert client.get(f"/api/viewer/services/{ku2}/snapshot").status_code == 404
        retry = client.post(f'/api/viewer/services/{ku1}/passages/{passage["passage_id"]}/flags',
                            json={"observed_revision": 1, "action_id": "same-action", "language": "both"})
        assert retry.json() == original_flag
        clip = f'/api/verifier/services/{ku1}/passages/{passage["passage_id"]}/clip'
        assert client.get(clip).status_code == 401
        client.cookies.set("harmoni_verifier", maya)
        assert client.get(clip).content[:4] == b"RIFF"
        booth.revoke_assignment(ku1, assignment["assignment_id"])
        sender.scan()
        transfer(sender, client, key)
        assert client.get(clip).status_code == 401
        client.cookies.clear()
        new = client.post("/api/viewer/resolve", json={"passphrase": "fixture-readers"}).json()
        assert new["service"]["service_id"] == ku2
        assert client.get(f"/api/viewer/services/{ku1}/snapshot").status_code == 404


def test_concurrent_publish_and_mail_reconciliation(setup):
    booth, source, sender, app, key = setup
    service_id = start(booth, "KU1")
    maya, _ = assign(booth, service_id, "Maya")
    peter, _ = assign(booth, service_id, "Peter")
    reader = booth.issue_reader()
    booth.resolve_reader(reader)
    first = source.subscribe(service_id, reader, "first@example.org", "subscriber-1")
    assert source.subscribe(service_id, reader, "first@example.org", "subscriber-1") == first
    second = source.subscribe(service_id, reader, "second@example.org", "subscriber-2")
    source.cancel(service_id, second["cancel_token"])
    passage = booth.append_passage(service_id, "Kita hidup oleh kasih karunya.", "We live by grace.")
    end(booth, service_id)
    sender.queue_service(service_id)
    hosted = app.state.hosted
    with TestClient(app) as client:
        transfer(sender, client, key)
        draft = hosted.open_draft(service_id, maya, "start-draft")
        edited = hosted.update_draft(service_id, maya, draft["draft_id"], 1, "edit-draft",
                                     [{"passage_id": passage["passage_id"], "id": "Kita hidup oleh kasih karunia."}])
        assert edited["passages"][0]["en"] == "We live by grace."
        with pytest.raises(HostedError, match="preview"):
            hosted.publish(service_id, maya, draft["draft_id"], 2, "no-preview", resend=False)
        client.cookies.set("harmoni_verifier", maya)
        preview = f'/api/verifier/services/{service_id}/editorial/drafts/{draft["draft_id"]}/pdf'
        assert client.get(preview + "?revision=1").status_code == 409
        assert client.get(preview + "?revision=2").content.startswith(b"%PDF")
        hosted.preview_pdf(service_id, peter, draft["draft_id"], 2)
        with ThreadPoolExecutor(2) as pool:
            futures = [pool.submit(hosted.publish, service_id, token, draft["draft_id"], 2, f"commit-{i}", resend=False)
                       for i, token in enumerate((maya, peter))]
        release, competing_release = [future.result() for future in futures]
        assert release["edition_id"] == competing_release["edition_id"]
        assert release["delivery"]["queued"] == 1
        client.cookies.set("harmoni_reader", reader)
        report = client.post(f'/api/viewer/services/{service_id}/passages/{passage["passage_id"]}/flags',
                             json={"edition_id": release["edition_id"], "observed_revision": 2,
                                   "action_id": "after-release", "language": "id"})
        assert report.status_code == 200, report.text
        assert hosted.current(service_id, reader)["passages"][0]["id"] == "Kita hidup oleh kasih karunia."
        public_pdf = hosted.audience_pdf(service_id, reader, release["edition_id"])

    class UncertainProvider:
        messages = []
        def send(self, message, *, idempotency_key):
            self.messages.append(message)
            return DeliveryResult("uncertain", "provider-fixture-receipt")

        def reconcile(self, *, idempotency_key, provider_receipt):
            assert provider_receipt == "provider-fixture-receipt"
            return DeliveryResult("sent", provider_receipt)

    provider = UncertainProvider()
    assert hosted.process_delivery(provider, sender="harmoni@example.org")
    assert not hosted.process_delivery(provider, sender="harmoni@example.org")
    assert len(provider.messages) == 1
    message = provider.messages[0]
    assert message["To"] == "first@example.org"
    attachments = list(message.iter_attachments())
    assert len(attachments) == 1
    assert attachments[0].get_content() == public_pdf
    with hosted.services.connection() as connection:
        delivery = connection.execute("SELECT subscription_id FROM hosted_deliveries").fetchone()
    assert hosted.reconcile_delivery(provider, release["edition_id"], delivery["subscription_id"])
    assert hosted.editorial(service_id, maya)["delivery"]["sent"] == 1


def test_suggestion_requires_named_human_and_stays_private(setup):
    booth, source, sender, app, key = setup
    service_id = start(booth, "KU1")
    maya, _ = assign(booth, service_id, "Maya")
    passage = booth.append_passage(service_id, "Jangan putus asa.", "Lose hope.")
    sid = source.submit_suggestion(service_id, "fixture", "ext1", passage["passage_id"], 1,
                                   {"en": "Do not lose hope."}, None)["suggestion_id"]
    assert booth.snapshot(service_id)["passages"][0]["en"] == "Lose hope."
    with pytest.raises(DomainError):
        source.decide_suggestion(service_id, None, sid, "deny", "accept", draft_id=None, base_revision=None)
    fixed = source.decide_suggestion(service_id, maya, sid, "accept", "accept", draft_id=None, base_revision=None)
    assert fixed["passage"]["en"] == "Do not lose hope."
    assert fixed["passage"]["id"] == "Jangan putus asa."


def test_hosted_edit_resolves_only_the_passage_that_changed(setup):
    booth, _, sender, app, key = setup
    service_id = start(booth, "KU1")
    token, _ = assign(booth, service_id, "Maya")
    reader = booth.issue_reader()
    booth.resolve_reader(reader)
    flagged = booth.append_passage(service_id, "Damai.", "Piece.")
    other = booth.append_passage(service_id, "Amin.", "Amen.")
    booth.report_flag(reader, service_id, flagged["passage_id"], 1, "flag", "en")
    end(booth, service_id)
    sender.scan()
    with TestClient(app) as client:
        transfer(sender, client, key)
        client.cookies.set("harmoni_reader", reader)
        flags_url = f'/api/viewer/services/{service_id}/passages/{flagged["passage_id"]}/flags'
        repeated = client.post(flags_url, json={"observed_revision": 1, "action_id": "retry", "language": ["en"]})
        assert repeated.status_code == 200 and repeated.json()["language"] == "en"
        hosted = app.state.hosted
        draft = hosted.open_draft(service_id, token, "open")
        case, = hosted.services.flag_cases(token, service_id)

        def edit(action: str, changes: list[dict]) -> dict:
            return hosted.update_draft(service_id, token, draft["draft_id"], draft["revision"], action, changes,
                                       case_id=case["case_id"], case_version=case["version"])

        with pytest.raises(DomainError, match="flagged passage"):
            edit("wrong", [{"passage_id": other["passage_id"], "en": "Amen!"}])
        with pytest.raises(HostedError, match="Change at least one"):
            edit("same", [{"passage_id": flagged["passage_id"], "en": flagged["en"]}])
        saved = edit("correct", [{"passage_id": flagged["passage_id"], "en": "Peace."}])
        assert saved["revision"] == draft["revision"] + 1
        assert saved["passages"][1]["en"] == "Amen."
        assert hosted.services.flag_cases(token, service_id)[0]["state"] == "resolved"


def test_checkpoint_prevents_new_readers_from_falling_back_during_unconfirmed_live_day(setup):
    booth, source, sender, app, key = setup
    first = booth.prepare_service("First Sunday", run_id="fixture-run", day="2026-11-29")
    first_id = first["service_id"]
    booth.start_service(first_id, run_id="fixture-run", action_id="first")
    booth.append_passage(first_id, "Damai bagimu.", "Peace be with you.")
    end(booth, first_id)
    booth.close_day("fixture-run", booth.status("fixture-run")["sequence"], "close-first")
    sender.scan()
    with TestClient(app) as client:
        transfer(sender, client, key)
        greeting = client.post("/api/viewer/resolve", json={"passphrase": "fixture-readers"}).json()
        assert greeting["service"]["service_id"] == first_id
        pinned = client.cookies.get("harmoni_reader")
        newest = booth.prepare_service("Maundy Thursday", run_id="fixture-run", day="2026-12-03")
        booth.start_service(newest["service_id"], run_id="fixture-run", action_id="next")
        sender.scan()
        transfer(sender, client, key)
        assert client.post("/api/viewer/resolve", json={"service_id": first_id}).status_code == 200
        client.cookies.clear()
        assert client.post("/api/viewer/resolve", json={"passphrase": "fixture-readers"}).json()["phase"] == "pending"
        assert client.get(f"/api/viewer/services/{first_id}/snapshot").status_code == 404
        client.cookies.set("harmoni_reader", pinned)
        assert client.get(f"/api/viewer/services/{first_id}/snapshot").status_code == 200


def test_day_closure_requires_a_new_eligibility_receipt(setup):
    booth, _, sender, app, key = setup
    service_id = start(booth, "KU1")
    end(booth, service_id)
    with TestClient(app) as client:
        sender.scan()
        transfer(sender, client, key)
        assert sender.status(service_id)["eligibility"]["state"] == "acknowledged"
        booth.close_day("fixture-run", booth.status("fixture-run")["sequence"], "close", skip=True)
        status = sender.status(service_id)
        assert status["transcript"]["state"] == "acknowledged"
        assert status["eligibility"]["state"] == "pending"
        sender.scan()
        transfer(sender, client, key)
        assert sender.status(service_id)["eligibility"]["state"] == "acknowledged"
