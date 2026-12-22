"""End-to-end archive, private handoff, editorial publication and delivery."""

import wave
from concurrent.futures import ThreadPoolExecutor
from io import BytesIO

import httpx
import pytest
from fastapi import FastAPI
from fastapi.testclient import TestClient

from hosted_archive import ArchiveTransfer, sign
from hosted_editorial import DeliveryResult, HostedError, HostedStore, canonical_json
from hosted_main import create_app
from invitation_authority import BoothServiceStore, HostedInvitationAuthority
from service_api import make_service_router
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
def setup(tmp_path, monkeypatch):
    monkeypatch.setenv("HARMONI_EMAIL_SERVICES", "KU1")
    monkeypatch.setenv("HARMONI_ARCHIVE_URL", "https://archive.example.org")
    monkeypatch.setenv("HARMONI_ARCHIVE_KEY", "k" * 32)
    booth = BoothServiceStore(tmp_path / "booth.sqlite3",
                              invitation_keys={"fixture": b"b" * 32}, invitation_key_id="fixture")
    source = HostedStore(booth)
    sender = ArchiveTransfer(source)
    key = b"fixture-archive-key-for-tests-only"
    app = create_app(
        tmp_path / "archive", passphrase="fixture-readers", transfer_key=key, maintainer_token="test-private-ingress",
        invitation_keys={"fixture": b"a" * 32}, invitation_key_id="fixture",
    )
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


def test_archived_verifier_sign_in_has_one_authority_and_survives_reveal(setup, monkeypatch):
    booth, _, sender, app, key = setup
    booth.archive_enabled = True
    ku1 = start(booth, "KU1")
    session, assignment = assign(booth, ku1, "Maya")
    _, other = assign(booth, ku1, "Lina")
    before_ack_session, before_ack = assign(booth, ku1, "Daniel")
    verifier_id = assignment["verifier_id"]
    original = booth.invite(ku1, verifier_id, purpose="device_sign_in")
    end(booth, ku1)
    sender.queue_service(ku1)
    path = f"/api/admin/services/{ku1}/invitations"
    issue = {"verifier_id": verifier_id, "purpose": "device_sign_in", "action_id": "hosted-device"}
    archive = TestClient(app, base_url="https://archive.example.test")
    relay = HostedInvitationAuthority(booth, "https://archive.example.test", "test-private-ingress")
    booth_app = FastAPI()
    booth_app.include_router(make_service_router(
        booth, lambda: None, lambda: None, lambda: "fixture-run", invitation_authority=relay.request,
    ))
    admin = TestClient(booth_app)
    assert admin.get(path).json()["authority"] == "transfer_pending"
    assert admin.post(path, json=issue).status_code == 503
    with pytest.raises(DomainError):
        booth.preview_invitation(original["verification_code"])
    assert archive.post(path, json=issue).status_code == 404

    transfer(sender, archive, key, component="transcript")
    assert admin.post(path, json=issue).status_code == 503
    queued = admin.delete(f"/api/admin/services/{ku1}/assignments/{before_ack['assignment_id']}")
    assert queued.status_code == 202
    assert queued.json() == {"transfer_pending": True}
    transfer(sender, archive, key)
    assert admin.get(path).json()["authority"] == "transfer_pending"
    sender.scan()
    transfer(sender, archive, key)
    with pytest.raises(DomainError):
        app.state.services.verifier_assignment(before_ack_session)
    with pytest.raises(DomainError):
        booth.verifier_assignment(session)
    assert archive.post(f"{path}/{original['invitation_id']}/reveal").status_code == 404

    real_client = httpx.Client

    def forward(request):
        return archive.request(request.method, request.url.raw_path.decode(), content=request.content,
                               headers=request.headers)

    monkeypatch.setattr("invitation_authority.httpx.Client",
                        lambda **kwargs: real_client(transport=httpx.MockTransport(forward), **kwargs))
    response = admin.post(path, json=issue)
    assert response.status_code == 201, response.text
    invitation = response.json()
    listing = admin.get(path).json()
    assert listing["authority"] == "archive"
    assert "verification_code" not in str(listing)
    assert any(row["invitation_id"] == original["invitation_id"] for row in listing["invitations"])
    reveal = admin.post(f"{path}/{invitation['invitation_id']}/reveal")
    assert reveal.status_code == 200, reveal.text
    code = reveal.json()["verification_code"]
    assert code == admin.post(f"{path}/{invitation['invitation_id']}/reveal").json()["verification_code"]
    assert admin.post(path, json=issue).json()["invitation_id"] == invitation["invitation_id"]
    assert archive.post("/api/verifier/invitations/accept", json={"code": code}).json()["assignment_id"] == assignment[
        "assignment_id"
    ]
    assert admin.post(f"{path}/{invitation['invitation_id']}/reveal").status_code == 410

    revoke_path = f"/api/admin/services/{ku1}/assignments/{assignment['assignment_id']}"
    assert admin.delete(revoke_path).status_code == 204
    assert archive.get("/api/verifier/session").status_code == 401
    assert admin.get(path).json()["authority"] == "archive"
    assert booth.verifier_usage(verifier_id)["can_archive"]

    # Direct private maintenance still works with the booth offline, and the
    # next authoritative read reflects that removal in the booth roster.
    other_revoke = f"/api/admin/services/{ku1}/assignments/{other['assignment_id']}"
    assert archive.delete(other_revoke, headers={"Authorization": "Bearer test-private-ingress"}).status_code == 204
    assert not booth.verifier_usage(other["verifier_id"])["can_archive"]
    assert admin.get(path).json()["authority"] == "archive"
    assert booth.verifier_usage(other["verifier_id"])["can_archive"]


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
        assert sender.booth_handoff(ku1) == {"text": "received", "eligibility": "pending", "audio": "pending"}
        client.cookies.set("harmoni_reader", reader)
        assert client.get(f"/api/viewer/services/{ku1}/snapshot").status_code in (401, 404)
        transfer(sender, client, key)
        assert sender.status(ku1)["transcript"]["state"] == "acknowledged"
        assert sender.status(ku1)["audio"]["state"] == "acknowledged"
        selected = client.post("/api/viewer/resolve", json={}).json()["service"]
        assert selected["service_id"] == ku1 and selected["archive_editions"] is True
        assert client.get(f"/api/viewer/services/{ku2}/snapshot").status_code == 404
        retry = client.post(f'/api/viewer/services/{ku1}/passages/{passage["passage_id"]}/flags',
                            json={"observed_revision": 1, "action_id": "same-action", "language": "both"})
        assert retry.json() == original_flag
        clip = f'/api/verifier/services/{ku1}/passages/{passage["passage_id"]}/clip'
        assert client.get(clip).status_code == 401
        client.cookies.set("harmoni_verifier", maya)
        assert client.get(f"/api/verifier/services/{ku1}/editorial").json()["ready"] is True
        assert sender.booth_handoff(ku1)["eligibility"] == "received"
        with pytest.raises(DomainError, match="archived service"):
            source.editorial(ku1, maya)
        response = client.get(clip)
        assert response.content[:4] == b"RIFF"
        assert response.headers["X-Clip-Context-Available"] == "false"
        assert source.email_delivery(ku1) == "ready"
        assert source.email_delivery(ku2) == "disabled"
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


def test_roster_grant_and_revocation_sync_across_archived_services(setup):
    booth, _, sender, app, key = setup
    booth.archive_enabled = True
    person = booth.add_verifier("Maya")["verifier_id"]
    code = booth.invite(None, person)["verification_code"]
    token, grant = booth.accept_invitation(code)
    assert grant["services"] == []
    archive = TestClient(app, base_url="https://archive.example.test")
    services = []
    for name in ("KU1", "KU2"):
        service_id = start(booth, name)
        services.append(service_id)
        assert booth.verifier_assignment(token, service_id)["service_id"] == service_id
        end(booth, service_id)
        sender.queue_service(service_id)
        transfer(sender, archive, key)
        synced = app.state.services.verifier_assignment(token, service_id)
        assert synced["all_services"] and synced["expires_at"] is None
    assert {s["service_id"] for s in app.state.services.verifier_assignment(token)["services"]} == set(services)
    booth.revoke_assignment(None, grant["assignment_id"])
    assert booth.invitations(None)["archive_sync_pending"]
    sender.scan()
    transfer(sender, archive, key)
    assert not booth.invitations(None)["archive_sync_pending"]
    for service_id in services:
        with pytest.raises(DomainError):
            app.state.services.verifier_assignment(token, service_id)
