from concurrent.futures import ThreadPoolExecutor
from threading import Barrier

import pytest

from service_store import DomainError, ServiceStore, _encode_invite, _now


KEYS = {"first": b"a" * 32, "rotated": b"b" * 32}


@pytest.fixture
def roster(tmp_path):
    store = ServiceStore(tmp_path / "harmoni.sqlite3", invitation_keys=KEYS, invitation_key_id="first")
    service = store.prepare_service("KU1", run_id="fixture")["service_id"]
    person = store.add_verifier("Maya")["verifier_id"]
    return store, service, person


def _legacy_invites(store, service, person):
    for ordinal, code in enumerate(("ABCD-EFGH-JKLM", "MNPQ-RSTU-VWXY")):
        with store.transaction() as db:
            db.execute(
                """INSERT INTO invitations(invitation_id,service_id,verifier_id,digest,expires_at)
                   VALUES (?,?,?,?,?)""",
                (f"legacy-{ordinal}", service, person, _encode_invite(code), _now() + 60),
            )
    return ServiceStore(store.path, invitation_keys=KEYS, invitation_key_id="first")


def _assert_rejected(store, code):
    for redeem in (store.preview_invitation, store.accept_invitation):
        with pytest.raises(DomainError, match="Invitation expired, already used, or unavailable") as error:
            redeem(code)
        assert error.value.status == 404


def test_reopen_and_rotate_without_storing_the_code(roster):
    store, service, person = roster
    issue = store.invite(service, person, purpose="first_access", action_id="original")
    code = issue["verification_code"]
    iid = issue["invitation_id"]
    restarted = ServiceStore(store.path, invitation_keys=KEYS, invitation_key_id="rotated")
    copied = restarted.reveal_invitation(service, iid)
    assert copied["verification_code"] == code
    assert copied["expires_at"] == issue["expires_at"]
    assert restarted.preview_invitation(code)["verifier_id"] == person
    listing = restarted.invitations(service)
    assert len(listing["invitations"]) == 1
    assert listing["invitations"][0]["revealable"]
    for hidden in (code, "digest", "nonce", "key_id", "verification_code"):
        assert hidden not in repr(listing)
    with restarted.connection() as db:
        invitation = db.execute("SELECT digest, key_id FROM invitations").fetchone()
        receipt = db.execute("SELECT receipt FROM actions WHERE action_id='original'").fetchone()[0]
    assert invitation["digest"] == _encode_invite(code)
    assert invitation["key_id"] == "first"
    assert code not in receipt
    other = restarted.prepare_service("KU2", run_id="fixture")["service_id"]
    with pytest.raises(DomainError) as wrong:
        restarted.reveal_invitation(other, iid)
    assert wrong.value.status == 404


def test_concurrent_issue_and_first_access_retry_after_acceptance(roster):
    store, service, person = roster
    barrier = Barrier(2)

    def issue(action_id):
        barrier.wait(timeout=5)
        return store.invite(service, person, purpose="first_access", action_id=action_id)

    with ThreadPoolExecutor(2) as pool:
        first, second = pool.map(issue, ("operator-1", "operator-2"))
    assert first["invitation_id"] == second["invitation_id"]
    assert first["verification_code"] == second["verification_code"]
    assert first["expires_at"] == second["expires_at"]
    assert {first["created"], second["created"]} == {False, True}
    _, assignment = store.accept_invitation(first["verification_code"])
    for action in ("operator-1", "operator-2", "late-action"):
        state = store.invite(service, person, purpose="first_access", action_id=action)
        assert state["state"] == "assigned"
        assert state["assignment_id"] == assignment["assignment_id"]
        assert state["name"] == "Maya"
        assert "verification_code" not in state
    assert len(store.invitations(service)["invitations"]) == 1
    store.revoke_assignment(service, assignment["assignment_id"])
    for action in ("operator-1", "late-action"):
        state = store.invite(service, person, purpose="first_access", action_id=action)
        assert state["state"] == "closed"
        assert "verification_code" not in state
    assert len(store.invitations(service)["invitations"]) == 1


def test_replace_is_atomic_and_retries_reuse_the_successor(roster):
    store, service, person = roster
    invite = store.invite(service, person)
    old = invite["invitation_id"]
    replacement = {"expected_version": invite["version"], "action_id": "replace"}
    no_keys = ServiceStore(store.path)
    with pytest.raises(DomainError) as unavailable:
        no_keys.replace_invitation(service, old, **replacement)
    assert unavailable.value.status == 503
    assert store.preview_invitation(invite["verification_code"])["verifier_id"] == person
    successor = store.replace_invitation(service, old, **replacement)
    assert successor["expires_at"] == successor["created_at"] + 200 * 3600
    replay = store.replace_invitation(service, old, **replacement)
    assert successor["invitation_id"] == replay["invitation_id"] != old
    assert successor["verification_code"] == replay["verification_code"]
    assert successor["expires_at"] == replay["expires_at"]
    _assert_rejected(store, invite["verification_code"])
    with pytest.raises(DomainError) as gone:
        store.reveal_invitation(service, old)
    assert gone.value.status == 410
    with pytest.raises(DomainError) as stale:
        store.withdraw_invitation(service, old, expected_version=invite["version"])
    assert stale.value.status == 409
    with store.connection() as db:
        assert db.execute("SELECT nonce FROM invitations WHERE invitation_id=?", (old,)).fetchone()[0] is None


def test_explicit_key_revocation_invalidates_only_that_keys_pending_codes(roster):
    store, service, person = roster
    old = store.invite(service, person)
    other = store.add_verifier("Daniel")["verifier_id"]
    accepted = store.invite(service, other)
    token, grant = store.accept_invitation(accepted["verification_code"])
    rotated = ServiceStore(store.path, invitation_keys=KEYS, invitation_key_id="rotated")
    device = rotated.invite(service, other, purpose="device_sign_in")

    revoked = ServiceStore(
        store.path, invitation_keys=KEYS, invitation_key_id="rotated", revoked_invitation_key_ids={"first"},
    )
    _assert_rejected(revoked, old["verification_code"])
    assert revoked.reveal_invitation(service, device["invitation_id"])["verification_code"] == device["verification_code"]
    assert revoked.verifier_assignment(token)["assignment_id"] == grant["assignment_id"]
    with revoked.connection() as db:
        row = db.execute("SELECT nonce, version FROM invitations WHERE invitation_id=?", (old["invitation_id"],))
        assert tuple(row.fetchone()) == (None, old["version"] + 1)
    with pytest.raises(ValueError, match="recorded as revoked"):
        ServiceStore(store.path, invitation_keys=KEYS, invitation_key_id="first")
    with pytest.raises(DomainError) as old_process:
        store.invite(service, person)
    assert old_process.value.status == 503


def test_legacy_issued_codes_can_be_spent_and_first_accept_closes_siblings(roster):
    store, service, person = roster
    migrated = _legacy_invites(store, service, person)
    listed = migrated.invitations(service)["invitations"]
    assert len(listed) == 2
    assert all(row["created_at"] == row["expires_at"] - 20 * 60 for row in listed)
    assert all(row["legacy"] and row["pending_count"] == 2 and not row["revealable"] for row in listed)
    same = migrated.invite(service, person, purpose="first_access")
    assert same["invitation_id"] in {"legacy-0", "legacy-1"}
    assert "verification_code" not in same
    with pytest.raises(DomainError, match="multiple pending"):
        migrated.withdraw_invitation(service, "legacy-0")
    migrated.accept_invitation("ABCD-EFGH-JKLM")
    _assert_rejected(migrated, "MNPQ-RSTU-VWXY")
    assert {row["state"] for row in migrated.invitations(service)["invitations"]} == {"accepted", "closed"}


@pytest.mark.parametrize("replace", [False, True])
def test_legacy_bulk_change_ends_all_pending_credentials(roster, replace):
    store, service, person = roster
    migrated = _legacy_invites(store, service, person)
    if replace:
        migrated.replace_invitation(service, "legacy-0", action_id="replace-all", expected_version=0, all_pending=True)
    else:
        migrated.withdraw_invitation(service, "legacy-0", expected_version=0, all_pending=True)
        migrated.withdraw_invitation(service, "legacy-0", expected_version=0, all_pending=True)
    for code in ("ABCD-EFGH-JKLM", "MNPQ-RSTU-VWXY"):
        _assert_rejected(migrated, code)
    rows = migrated.invitations(service)["invitations"]
    assert sum(row["state"] == "pending" for row in rows) == int(replace)
    assert {row["state"] for row in rows if row["legacy"]} == {"replaced" if replace else "withdrawn"}


def test_end_closes_first_access_and_preserves_existing_assignment(roster):
    store, service, first = roster
    waiting = store.invite(service, first, purpose="first_access")
    second = store.add_verifier("Daniel")["verifier_id"]
    initial = store.invite(service, second, purpose="first_access")
    session, grant = store.accept_invitation(initial["verification_code"])
    store.start_service(service, run_id="fixture", action_id="start")
    store.begin_end(service, action_id="end")
    store.end_service(service, action_id="end")
    _assert_rejected(store, waiting["verification_code"])
    assert store.verifier_assignment(session)["assignment_id"] == grant["assignment_id"]
    device = store.invite(service, second, purpose="device_sign_in")
    assert device["assignment_id"] == grant["assignment_id"]
    store.revoke_assignment(service, grant["assignment_id"])
    _assert_rejected(store, device["verification_code"])


def test_two_devices_and_a_withdrawal_cannot_spend_the_same_code(roster):
    store, service, person = roster
    invite = store.invite(service, person)
    barrier = Barrier(3)

    def perform(operation):
        barrier.wait(timeout=5)
        try:
            if operation == "withdraw":
                store.withdraw_invitation(service, invite["invitation_id"], expected_version=invite["version"])
            else:
                store.accept_invitation(invite["verification_code"])
        except DomainError as error:
            return operation, error.status
        return operation, 200

    with ThreadPoolExecutor(3) as pool:
        results = list(pool.map(perform, ("device-1", "device-2", "withdraw")))
    assert sorted(status for _, status in results if status != 200) in ([404, 404], [404, 409])
    committed, = (name for name, status in results if status == 200)
    state = store.invitations(service)
    if committed == "withdraw":
        assert not state["assignments"]
        assert state["invitations"][0]["state"] == "withdrawn"
    else:
        assignment, = state["assignments"]
        assert len(assignment["devices"]) == 1
        assert state["invitations"][0]["state"] == "accepted"


def test_expiry_prunes_nonce_without_affecting_other_services(roster, monkeypatch):
    store, service, person = roster
    expired = store.invite(service, person)
    deadline = expired["created_at"] + 200 * 3600
    assert expired["expires_at"] == deadline
    monkeypatch.setattr("service_store._now", lambda: deadline - 1)
    assert store.preview_invitation(expired["verification_code"])["expires_at"] == deadline
    other = store.prepare_service("KU2", run_id="fixture")["service_id"]
    current = store.invite(other, person)
    monkeypatch.setattr("service_store._now", lambda: deadline)
    _assert_rejected(store, expired["verification_code"])
    row, = store.invitations(service)["invitations"]
    assert row["state"] == "expired"
    assert not row["revealable"]
    with store.connection() as db:
        assert db.execute(
            "SELECT nonce FROM invitations WHERE invitation_id=?", (expired["invitation_id"],),
        ).fetchone()[0] is None
    assert store.invite(service, person)["invitation_id"] != expired["invitation_id"]
    assert store.reveal_invitation(other, current["invitation_id"])["verification_code"] == current["verification_code"]
