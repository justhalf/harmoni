import sqlite3

from fastapi import FastAPI, HTTPException, Request
from fastapi.testclient import TestClient
import pytest

from service_api import make_service_router
from service_store import SCHEMA, DomainError, ServiceStore, _digest, _now


@pytest.fixture
def roster_store(tmp_path):
    return ServiceStore(tmp_path / "book.sqlite3", invitation_keys={"test": b"i" * 32}, invitation_key_id="test")


@pytest.fixture
def admin(roster_store):
    def verify(request: Request):
        if request.headers.get("Authorization") != "Bearer test-admin":
            raise HTTPException(status_code=401)

    app = FastAPI()
    app.include_router(make_service_router(roster_store, verify, lambda: None, lambda: "run",
                                           verifier_base_url="https://verifier.test/"))
    return TestClient(app, headers={"Authorization": "Bearer test-admin"}, base_url="https://admin.test")


def test_roster_distinguishes_creation_and_reuse(admin):
    roster_url = "/api/admin/verifiers"
    created = admin.post(roster_url, json={"name": "  Jos\u00e9   Lim  "})
    duplicate = admin.post(roster_url, json={"name": "JOSE\u0301 LIM"})
    namesake = admin.post(roster_url, json={"name": "Jos\u00e9 N. Lim"})
    assert (created.status_code, duplicate.status_code, namesake.status_code) == (201, 200, 201)
    assert created.json()["verifier_id"] == duplicate.json()["verifier_id"]
    assert namesake.json()["verifier_id"] != created.json()["verifier_id"]
    assert created.json()["name"] == "José Lim"
    assert len(admin.get(roster_url).json()["verifiers"]) == 2
    assert admin.post(roster_url, json={"name": "\u3000"}).status_code == 422


def test_roster_upgrade_keeps_legacy_names_and_attribution(tmp_path):
    database = tmp_path / "old.sqlite3"
    with sqlite3.connect(database) as db:
        db.executescript(SCHEMA)
        db.executemany("INSERT INTO verifiers(verifier_id,name) VALUES (?,?)",
                       [("composed", "José"), ("decomposed", "Jose\u0301")])
        db.execute("INSERT INTO service_days(day) VALUES ('2026-12-13')")
        db.execute("INSERT INTO booth_runs(run_id,day) VALUES ('run','2026-12-13')")
        db.execute("""INSERT INTO services(service_id,day,run_id,name,state,edition_id,created_at)
                      VALUES ('ku1','2026-12-13','run','KU1','ended','edition',0)""")
        db.execute("INSERT INTO assignments VALUES ('past','ku1','decomposed',1,2)")
    store = ServiceStore(database)
    assert {row["verifier_id"] for row in store.verifiers() if row["name_conflict"]} == {"composed", "decomposed"}
    assert store.verifier_usage("decomposed")["can_archive"]
    store.update_verifier("decomposed", 0, name="José N.")
    assert not any(row["name_conflict"] for row in ServiceStore(database).verifiers())
    assert store.add_verifier("Jose\u0301")["verifier_id"] == "composed"
    with store.connection() as db:
        assert not db.execute("PRAGMA foreign_key_check").fetchall()
        assert db.execute("SELECT verifier_id FROM assignments WHERE assignment_id='past'").fetchone()[0] == "decomposed"


def test_withdrawn_row_can_be_dismissed_and_deleted(admin, roster_store):
    row = admin.post("/api/admin/verifiers", json={"name": "Maya"}).json()
    person = row["verifier_id"]
    service_id = roster_store.prepare_service("KU1", run_id="run")["service_id"]
    service = f"/api/admin/services/{service_id}"
    issued = admin.post(f"{service}/invitations", json={"verifier_id": person, "purpose": "first_access"}).json()
    invitation = f"{service}/invitations/{issued['invitation_id']}"
    verifier = f"/api/admin/verifiers/{person}"
    assert admin.delete(f"{verifier}?expected_version=0").status_code == 409
    assert admin.delete(f"{service}/verifiers/{person}/list-entry").status_code == 409
    assert admin.delete(invitation).status_code == 204
    assert admin.delete(f"{service}/verifiers/{person}/list-entry").status_code == 204
    listing = admin.get(f"{service}/invitations")
    assert listing.json()["dismissed_verifier_ids"] == [person]
    assert listing.json()["verifier_base_url"] == "https://verifier.test/"
    assert issued["verification_code"] not in listing.text
    assert listing.headers["Cache-Control"] == "no-store"
    assert admin.get(f"{verifier}/usage").json()["can_delete"]
    assert admin.delete(f"{verifier}?expected_version=0").status_code == 204
    assert admin.delete(f"{verifier}?expected_version=0").status_code == 204
    assert admin.get("/api/admin/verifiers").json()["verifiers"] == []


def test_dismissal_is_service_scoped_and_archive_preserves_used_identity(admin, roster_store):
    person = roster_store.add_verifier("Maya")["verifier_id"]
    first = roster_store.prepare_service("KU1", run_id="run")["service_id"]
    second = roster_store.prepare_service("KU2", run_id="prior", day="2025-12-14")["service_id"]
    pending = roster_store.invite(first, person, purpose="first_access")
    roster_store.withdraw_invitation(first, pending["invitation_id"])
    roster_store.dismiss_verifier(first, person)
    used = roster_store.invite(second, person, purpose="first_access")
    token, grant = roster_store.accept_invitation(used["verification_code"])
    path = f"/api/admin/verifiers/{person}"
    blocked = admin.delete(f"{path}?expected_version=0")
    assert blocked.status_code == 409
    assert [s["service_id"] for s in blocked.json()["detail"]["services"] if s["active_assignment"]] == [second]
    assert second not in [service["service_id"] for service in admin.get("/api/admin/services").json()["services"]]
    assert admin.get(f"/api/admin/services/{second}").json()["day"] == "2025-12-14"
    assert roster_store.verifier_assignment(token, second)["verifier_id"] == person
    roster_store.revoke_assignment(second, grant["assignment_id"])
    archived = admin.patch(path, json={"archived": True, "expected_version": 0})
    assert archived.json()["archived_at"] is not None
    assert admin.post("/api/admin/verifiers", json={"name": "MAYA"}).json()["archived_at"] is not None
    assert admin.delete(f"{path}?expected_version=1").status_code == 409
    assert admin.patch(path, json={"archived": False, "expected_version": 0}).status_code == 409
    assert admin.patch(path, json={"archived": False, "expected_version": 1}).json()["archived_at"] is None
    assert roster_store.verifier_usage(person)["services"]
    roster_store.invite(first, person, purpose="first_access")
    assert roster_store.dismissed_verifiers(first) == []


def test_private_reveal_requires_admin_and_the_right_service(admin, roster_store):
    person = roster_store.add_verifier("Maya")["verifier_id"]
    first = roster_store.prepare_service("KU1", run_id="run")["service_id"]
    second = roster_store.prepare_service("KU2", run_id="run")["service_id"]
    issued = roster_store.invite(first, person)
    suffix = f"/invitations/{issued['invitation_id']}/reveal"
    path = f"/api/admin/services/{first}{suffix}"
    assert admin.post(path, headers={"Authorization": "Bearer viewer"}).status_code == 401
    assert admin.post(path, headers={"Origin": "https://other.test"}).status_code == 403
    assert admin.post(f"/api/admin/services/{second}{suffix}").status_code == 404
    shown = admin.post(path)
    assert shown.status_code == 200
    assert shown.headers["Cache-Control"] == "no-store"
    assert shown.json()["verification_code"] == issued["verification_code"]


def test_invite_once_before_first_service_and_manage_all_devices(admin, roster_store):
    access = "/api/admin/verifier-access"
    person = admin.post("/api/admin/verifiers", json={"name": "Maya"}).json()["verifier_id"]
    invite = {"verifier_id": person, "purpose": "first_access", "action_id": "issue-roster"}
    issued = admin.post(f"{access}/invitations", json=invite)
    assert issued.status_code == 201, issued.text
    code = issued.json()["verification_code"]
    invite_id = issued.json()["invitation_id"]
    listing = admin.get(access)
    assert listing.headers["Cache-Control"] == "no-store"
    assert code not in listing.text
    assert [row["verifier_id"] for row in listing.json()["verifiers"]] == [person]
    assert listing.json()["invitations"][0]["invitation_id"] == invite_id
    preview = admin.post("/api/verifier/invitations/preview", json={"code": code}).json()
    assert preview["all_services"] and preview["service"] is None
    accept = "/api/verifier/invitations/accept"
    session = admin.post(accept, json={"code": code}).json()
    assert session["all_services"] and session["service"] is None and session["services"] == []
    assert admin.post(accept, json={"code": code}).status_code == 404
    assert not roster_store.verifier_usage(person)["can_archive"]

    ids = [roster_store.prepare_service(name, run_id="run")["service_id"] for name in ("KU1", "KU2")]
    assert {s["service_id"] for s in admin.get("/api/verifier/session").json()["services"]} == set(ids)
    for service_id in ids:
        assert admin.get(f"/api/verifier/services/{service_id}/snapshot").status_code == 200
    grant = admin.get(access).json()["assignments"][0]
    path = f"{access}/assignments/{grant['assignment_id']}"
    device = grant["devices"][0]["session_id"]
    assert admin.delete(f"{path}/sessions/{device}").status_code == 204
    rejected = admin.get("/api/verifier/session")
    assert rejected.status_code == 401
    assert "set-cookie" not in rejected.headers
    signin = {**invite, "purpose": "device_sign_in", "action_id": "sign-in-again"}
    new_code = admin.post(f"{access}/invitations", json=signin).json()["verification_code"]
    assert admin.post(accept, json={"code": new_code}).json()["assignment_id"] == grant["assignment_id"]
    assert admin.delete(path).status_code == 204
    assert admin.get("/api/verifier/session").status_code == 401
    assert roster_store.verifier_usage(person)["can_archive"]
    assert not roster_store.verifier_usage(person)["can_delete"]


def test_device_sign_ins_persist_until_logout_or_revocation(admin, roster_store, monkeypatch):
    person = roster_store.add_verifier("Maya")["verifier_id"]
    issued = roster_store.invite(None, person, purpose="first_access")
    deadline = issued["created_at"] + 200 * 3600
    monkeypatch.setattr("service_store._now", lambda: deadline - 1)
    accepted = admin.post("/api/verifier/invitations/accept", json={"code": issued["verification_code"]})
    assert accepted.json()["expires_at"] is None
    cookie = accepted.headers["set-cookie"]
    assert all(flag in cookie for flag in ("HttpOnly", "Secure", "SameSite=strict", f"Max-Age={400 * 86400}"))
    first = admin.cookies["harmoni_verifier"]
    invitation = roster_store.invite(None, person, purpose="device_sign_in")
    assert invitation["expires_at"] == invitation["created_at"] + 200 * 3600
    second, grant = roster_store.accept_invitation(invitation["verification_code"])

    monkeypatch.setattr("service_store._now", lambda: deadline + 5 * 365 * 86400)
    renewed = admin.get("/api/verifier/session")
    assert renewed.json()["assignment_id"] == grant["assignment_id"]
    assert renewed.headers["set-cookie"] == cookie
    devices = roster_store.invitations(None)["assignments"][0]["devices"]
    assert len(devices) == 2 and all(device["expires_at"] is None for device in devices)
    assert admin.post("/api/verifier/logout").status_code == 204
    assert "harmoni_verifier" not in admin.cookies
    with pytest.raises(DomainError):
        roster_store.verifier_assignment(first)
    assert roster_store.verifier_assignment(second)["assignment_id"] == grant["assignment_id"]
    roster_store.revoke_assignment(None, grant["assignment_id"])
    with pytest.raises(DomainError):
        roster_store.verifier_assignment(second)


def test_legacy_invites_cannot_cross_scope_and_new_grants_cover_existing_services(admin, roster_store):
    access = "/api/admin/verifier-access"
    person = roster_store.add_verifier("Maya")["verifier_id"]
    ku1, ku2 = [roster_store.prepare_service(name, run_id="run")["service_id"] for name in ("KU1", "KU2")]
    scoped = f"/api/admin/services/{ku1}"
    original = roster_store.invite(ku1, person)
    assert admin.post(f"{access}/invitations/{original['invitation_id']}/reveal").status_code == 404
    assert admin.get(access).json()["legacy_verifier_ids"] == [person]
    legacy_token, old = roster_store.accept_invitation(original["verification_code"])
    new = roster_store.invite(None, person)
    assert admin.post(f"{scoped}/invitations/{new['invitation_id']}/reveal").status_code == 404
    assert admin.delete(f"{access}/assignments/{old['assignment_id']}").status_code == 404
    token, grant = roster_store.accept_invitation(new["verification_code"])
    assert grant["all_services"]
    assert roster_store.verifier_assignment(token, ku2)["service_id"] == ku2
    assert roster_store.verifier_assignment(legacy_token, ku1)["service_id"] == ku1
    assert admin.delete(f"{scoped}/assignments/{grant['assignment_id']}").status_code == 404
    roster_store.revoke_assignment(None, grant["assignment_id"])
    assert roster_store.verifier_assignment(legacy_token, ku1)["service_id"] == ku1
    with pytest.raises(DomainError):
        roster_store.verifier_assignment(legacy_token, ku2)


def test_scope_upgrade_preserves_earlier_assignment_and_its_device(tmp_path):
    database = tmp_path / "previous.sqlite3"
    schema = SCHEMA.replace("expires_at REAL, revoked_at", "expires_at REAL NOT NULL, revoked_at")
    deadline = _now() + 60
    for table_id in ("assignment_id", "invitation_id"):
        prefix = f"{table_id} TEXT PRIMARY KEY, service_id TEXT"
        schema = schema.replace(prefix + " REFERENCES", prefix + " NOT NULL REFERENCES")
    with sqlite3.connect(database) as db:
        db.executescript(schema)
        db.execute("INSERT INTO verifiers(verifier_id,name) VALUES ('v','Maya')")
        db.execute("INSERT INTO service_days(day) VALUES ('2026-12-13')")
        db.execute("INSERT INTO booth_runs(run_id,day) VALUES ('run','2026-12-13')")
        db.execute("""INSERT INTO services(service_id,day,run_id,name,state,edition_id,created_at)
                      VALUES ('ku1','2026-12-13','run','KU1','ended','edition',0)""")
        db.execute("INSERT INTO assignments VALUES ('past','ku1','v',1,NULL)")
        db.execute("INSERT INTO verifier_sessions VALUES (?,'past','session',1,?,NULL)", (_digest("old"), deadline))
        db.execute("INSERT INTO verifier_sessions VALUES (?,'past','expired',1,2,NULL)", (_digest("expired"),))
        db.execute("INSERT INTO invitations VALUES ('invite','ku1','v','digest',2,1,NULL)")
    store = ServiceStore(database, invitation_keys={"test": b"i" * 32}, invitation_key_id="test")
    assert store.verifier_assignment("old", "ku1")["expires_at"] == deadline
    with pytest.raises(DomainError):
        store.verifier_assignment("expired", "ku1")
    code = store.invite(None, "v")["verification_code"]
    token, _ = store.accept_invitation(code)
    assert ServiceStore(database).verifier_assignment(token)["expires_at"] is None
    with store.connection() as db:
        assert not db.execute("PRAGMA foreign_key_check").fetchall()
        assert db.execute("SELECT service_id FROM assignments WHERE assignment_id='past'").fetchone()[0] == "ku1"
        assert db.execute("SELECT service_id FROM invitations WHERE invitation_id='invite'").fetchone()[0] == "ku1"
        assert db.execute("SELECT assignment_id FROM verifier_sessions WHERE session_id='session'").fetchone()[0] == "past"
