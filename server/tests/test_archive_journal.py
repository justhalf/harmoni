"""Exercise the real booth mutations, journal and offline status without any cloud credentials."""

from hashlib import sha256
import hmac
import json
from pathlib import Path
import sqlite3

import pytest

from archive_journal import ArchiveJournal
from service_store import ServiceStore


KEY = b'p' * 32
FIRST = 1_792_000_000
SITE = "db-1"


@pytest.fixture
def booth(tmp_path: Path) -> ServiceStore:
    store = ServiceStore(tmp_path / "booth.sqlite3", invitation_keys={"x": b'x' * 32}, invitation_key_id="x")
    store.booth_passphrase("Bacaan baru")
    return store


def enable(store: ServiceStore, site: str = SITE) -> ArchiveJournal:
    store.journal = ArchiveJournal(store.path, site, KEY)
    return store.journal


def start(store: ServiceStore, name: str, day: str = "2026-12-20") -> str:
    sid = store.prepare_service(name, run_id=day, day=day)["service_id"]
    store.start_service(sid, run_id=day, action_id=f"start-{sid}")
    return sid


def end(store: ServiceStore, sid: str, *, close: bool = False, interrupted: bool = False) -> None:
    store.begin_end(sid, action_id=f"end-{sid}")
    store.end_service(sid, action_id=f"seal-{sid}", interrupted=interrupted)
    if close:
        run = store.service(sid)["run_id"]
        store.close_day(run, store.status(run)["sequence"], f"close-{sid}", skip=store.service(sid)["name"] == "KU1")


def test_off_prepared_no_backfill_or_retarget(booth: ServiceStore) -> None:
    sid = start(booth, "Old rehearsal", "2026-12-13")
    booth.append_passage(sid, "Private", "Private")
    end(booth, sid, close=True)
    with booth.connection() as db:
        names = {r[0] for r in db.execute("SELECT name FROM sqlite_schema WHERE type='table'")}
        assert "transfer_outbox" not in names
        assert not any(name.startswith(("hosted_", "d1_")) for name in names)
    journal = enable(booth)
    booth.prepare_service("KU1", run_id="2026-12-20", day="2026-12-20")
    assert not journal.pending() and journal.status()["state"] == "empty"
    sid = start(booth, "KU1")
    end(booth, sid, close=True)
    [original] = journal.pending()
    assert "Private" not in original["payload"]
    assert not enable(booth, "other-site").pending()
    with pytest.raises(ValueError):
        booth.journal.confirm(original, FIRST)
    assert enable(booth).pending() == [original]


def test_pending_bytes_replay_then_followup_and_no_secrets(booth: ServiceStore) -> None:
    journal = enable(booth)
    sid = start(booth, "KU1")
    booth.append_passage(sid, "Wahyu", "", passage_id="a", audio_ranges=[{"file": "do-not-export.wav"}])
    [first] = journal.pending()
    assert journal.change_hint() == "urgent"
    assert first["digest"] == sha256(first["payload"].encode()).hexdigest()
    original = json.loads(first["payload"])
    assert "Bacaan baru" not in first["payload"] and "do-not-export" not in first["payload"]
    salt = original["service"]["salt"]
    data = json.dumps(["viewer1", sid, salt, "Bacaan baru"], separators=(",", ":")).encode()
    assert original["service"]["phrase_hash"] == hmac.new(KEY, data, sha256).hexdigest()
    journal.mark_uncertain(first)
    assert journal.status()["state"] == "unconfirmed"
    booth.set_booth_passphrase("Frasa baru 🕊")
    booth.append_passage(sid, "Wahyu", "Revelation", passage_id="a")
    journal = enable(booth)
    assert journal.pending() == [first]
    journal.confirm(first, FIRST)
    [second] = journal.pending()
    changed = json.loads(second["payload"])
    assert second["parent"] == first["digest"] and second["sequence"] > first["sequence"]
    assert changed["service"]["phrase_hash"] != original["service"]["phrase_hash"]
    assert changed["passages"][0]["revision"] == 2
    assert changed["passages"][0]["translation"] == "Revelation"
    assert "Frasa" not in second["payload"]
    journal.confirm(first, FIRST + 1)
    assert journal.pending() == [second]
    journal.confirm(second, FIRST + 2)
    assert not journal.change_hint()
    booth.append_passage(sid, "Efesus", "Ephesians")
    assert journal.change_hint() == "normal"


def test_partial_day_receipt_and_offline_reopen(booth: ServiceStore) -> None:
    journal = enable(booth)
    first = start(booth, "KU1")
    end(booth, first)
    second = start(booth, "KU2")
    end(booth, second, close=True)
    a, b = journal.pending()
    assert [a["sid"], b["sid"]] == [first, second]
    journal.confirm(a, FIRST)
    journal.fail(b, "Try later.")
    status = journal.status()
    assert status["state"] == "partial" and status["confirmed"] == 1 and status["total"] == 2
    assert status["last_synced"].endswith("+08:00")
    assert journal.pending() == [b]
    journal.confirm(b, FIRST + 1)
    assert journal.status()["state"] == "unconfirmed"
    [day] = journal.pending()
    assert not day["sid"]
    closure = json.loads(day["payload"])
    assert closure["final_service_id"] == second
    assert {s["digest"] for s in closure["services"]} == {a["digest"], b["digest"]}
    journal.mark_uncertain(day)
    journal = enable(booth)
    assert journal.pending() == [day]
    journal.confirm(day, FIRST + 2)
    final = journal.status()
    assert final["state"] == "synced" and not final["can_sync"]
    assert enable(booth).status() == final
    start(booth, "Prayer", "2026-12-27")
    status = journal.status()
    assert status["state"] == "pending" and status["scope"] == "Prayer"
    assert status["last_synced"] == final["last_synced"]


def test_later_day_cannot_hide_old_gap_or_error(booth: ServiceStore) -> None:
    journal = enable(booth)
    first = start(booth, "KU1")
    end(booth, first, close=True)
    second = start(booth, "Christmas", "2026-12-25")
    end(booth, second, close=True)
    a, b = journal.pending()
    journal.fail(a, "Check site settings.", blocked=True)
    journal.confirm(b, FIRST)
    old, day = journal.pending()
    assert old == a and day["day"] == "2026-12-25"
    journal.confirm(day, FIRST + 1)
    status = journal.status()
    assert status["state"] == "attention" and not status["can_sync"]
    assert status["service_date"] == "2026-12-20"
    assert status["message"] == "Check site settings."
    journal.confirm(a, FIRST + 2)
    [older_day] = journal.pending()
    assert json.loads(older_day["payload"])["skipped_ku2"] is True


def test_mutation_and_journal_rollback_together(booth: ServiceStore) -> None:
    journal = enable(booth)
    sid = start(booth, "KU1")
    with booth.connection() as db:
        db.execute("""CREATE TRIGGER inject_failure BEFORE INSERT ON d1_changes
                   BEGIN SELECT RAISE(ABORT,'journal write failed'); END""")
    with pytest.raises(sqlite3.Error, match="journal write failed"):
        booth.append_passage(sid, "Tidak", "No")
    assert booth.snapshot(sid)["passages"] == []
    [item] = journal.pending()
    assert json.loads(item["payload"])["passages"] == []


def test_flags_verifier_revocation_and_interruption(booth: ServiceStore) -> None:
    journal = enable(booth)
    sid = start(booth, "Named service")
    verifier = booth.add_verifier("Maya")
    code = booth.invite(sid, verifier["verifier_id"])["verification_code"]
    token, assignment = booth.accept_invitation(code)
    reader = booth.issue_reader(passphrase=booth.booth_passphrase())
    booth.resolve_reader(reader)
    passage = booth.append_passage(sid, "Mazmur", "Psalm")
    report = booth.report_flag(reader, sid, passage["passage_id"], 1, "my-flag", "en")
    booth.correct(token, sid, passage["passage_id"], 1, {"en": "Psalms"}, "fix")
    booth.revoke_assignment(sid, assignment["assignment_id"])
    booth.reconcile_interrupted("new-run")
    [target] = journal.pending()
    payload = json.loads(target["payload"])
    assert all(secret not in target["payload"] for secret in (reader, code, token, "Maya"))
    assert payload["service"]["held"] and payload["service"]["interrupted"]
    assert payload["service"]["ku"] is None
    assert payload["passages"][0]["translation"] == "Psalms"
    assert payload["assignments"][0]["revoked"]
    assert payload["flags"][0]["reports"][0]["receipt_id"] == report["receipt_id"]


def test_digest_tampering_rejected(booth: ServiceStore) -> None:
    journal = enable(booth)
    start(booth, "KU1")
    [target] = journal.pending()
    with pytest.raises(ValueError):
        journal.confirm({**target, "payload": "{}"}, FIRST)
    with booth.connection() as db:
        db.execute("UPDATE d1_targets SET payload='{}'")
    with pytest.raises(ValueError):
        journal.pending()
    assert journal.status()["confirmed"] == 0


@pytest.mark.parametrize("lost_ack", [False, True])
def test_late_revocation_invalidates_handoff(booth: ServiceStore, lost_ack: bool) -> None:
    journal = enable(booth)
    sid = start(booth, "KU1")
    verifier = booth.add_verifier("Maya")
    code = booth.invite(sid, verifier["verifier_id"])["verification_code"]
    _, assignment = booth.accept_invitation(code)
    end(booth, sid, close=True)
    [first] = journal.pending(include_days=False)
    journal.confirm(first, FIRST)
    assert not journal.pending(include_days=False)
    assert not journal.change_hint()
    [handoff] = journal.pending()
    if lost_ack:
        journal.mark_uncertain(handoff)
    else:
        journal.confirm(handoff, FIRST + 1)
        assert journal.status()["state"] == "synced"
    booth.revoke_assignment(sid, assignment["assignment_id"])
    assert journal.status()["can_sync"]
    if lost_ack:
        assert not journal.pending(include_days=False)
        assert journal.pending() == [handoff]
        journal.confirm(handoff, FIRST + 1)
    [revision] = journal.pending()
    assert revision["parent"] == first["digest"]
    assert json.loads(revision["payload"])["assignments"][0]["revoked"]
    journal.confirm(revision, FIRST + 2)
    [latest] = journal.pending()
    assert latest["parent"] == handoff["digest"] and latest["digest"] != handoff["digest"]
    assert json.loads(latest["payload"])["services"] == [{"sid": sid, "digest": revision["digest"]}]
    journal.confirm(handoff, FIRST + 1)
    assert journal.pending() == [latest]
    journal.confirm(latest, FIRST + 3)
    assert journal.status()["state"] == "synced"


def test_single_character_code_works_for_archived_and_live_services(booth: ServiceStore) -> None:
    journal = enable(booth)
    booth.set_booth_passphrase("A")
    booth.issue_reader(passphrase="A")
    first = start(booth, "KU1")
    end(booth, first)
    booth.set_booth_passphrase("Valid phrase")
    second = start(booth, "KU2")
    end(booth, second, close=True)
    old, later = [json.loads(t["payload"])["service"] for t in journal.pending()]
    assert old["valid"] and old["salt"] and old["phrase_hash"] and not old["held"]
    assert later["valid"] and later["phrase_hash"] and not later["held"]


def test_settings_recheck_and_retry_after_survive_restart(booth: ServiceStore, monkeypatch) -> None:
    journal = enable(booth)
    journal.checked_at = "2026-12-20T08:00:00Z"
    start(booth, "KU1")
    [target] = journal.pending()
    journal.fail(target, "Please check the settings.", blocked=True)
    old = enable(booth)
    old.checked_at = journal.checked_at
    assert not old.status()["can_sync"] and old.status()["state"] == "attention"
    old.checked_at = "2026-12-20T08:10:00Z"
    status = old.status()
    assert status["state"] == "pending" and status["can_sync"] and not status["message"]
    assert old.pending() == [target]
    monkeypatch.setattr("archive_journal.time.time", lambda: FIRST)
    old.fail(target, "Wait a moment.", retry_after=100)
    journal = enable(booth)
    status = journal.status()
    assert status["retry_at"] == FIRST + 100 and status["can_sync"]
    journal.confirm(target, FIRST + 101)
    assert not journal.status()["retry_at"]


def test_damaged_confirmation_cannot_show_success_or_supply_a_parent(booth: ServiceStore) -> None:
    journal = enable(booth)
    sid = start(booth, "KU1")
    [target] = journal.pending()
    journal.confirm(target, FIRST)
    with booth.connection() as db:
        db.execute("UPDATE d1_receipts SET digest='wrong'")
    status = journal.status()
    assert status["state"] == "attention" and not status["can_sync"]
    booth.append_passage(sid, "Iman", "Faith")
    with pytest.raises(ValueError, match="receipts"):
        journal.pending()


def test_upgrade_preserves_old_data_without_replaying_it(booth: ServiceStore) -> None:
    first = start(booth, "KU1", "2026-12-13")
    reader = booth.issue_reader(passphrase=booth.booth_passphrase())
    booth.resolve_reader(reader)
    end(booth, first, close=True)
    # A previous installation may have outstanding work. The new booth must
    # neither change those rows nor rely on their schema or delivery settings.
    with booth.connection() as db:
        db.executescript("""
            CREATE TABLE transfer_outbox (item_id TEXT PRIMARY KEY);
            INSERT INTO transfer_outbox VALUES ('old-pending');
            CREATE TABLE hosted_subscriptions (subscription_id TEXT PRIMARY KEY);
            INSERT INTO hosted_subscriptions VALUES ('old-private');
            ALTER TABLE flag_decisions ADD COLUMN resulting_draft_id TEXT;
            ALTER TABLE flag_cases ADD COLUMN resulting_draft_id TEXT;
        """)
    upgraded = ServiceStore(booth.path, invitation_keys={"x": b"x" * 32}, invitation_key_id="x")
    assert upgraded.authorize_reader(reader, first)
    journal = enable(upgraded)
    sid = start(upgraded, "KU1")
    person = upgraded.add_verifier("Maya")
    code = upgraded.invite(None, person["verifier_id"])["verification_code"]
    token, assignment = upgraded.accept_invitation(code)
    upgraded.resolve_reader(reader)
    pid = upgraded.append_passage(sid, "Damai", "Peace")["passage_id"]
    upgraded.report_flag(reader, sid, pid, 1, "flag", "id")
    case, = upgraded.flag_cases(token, sid)
    upgraded.dispose_flag(token, sid, case["case_id"], case["version"], "dismissed", "dismiss")
    device = upgraded.invitations(None)["assignments"][0]["devices"][0]["session_id"]
    upgraded.revoke_device(None, assignment["assignment_id"], device)
    end(upgraded, sid, close=True)
    target, = journal.pending()
    assert target["sid"] == sid and "old-private" not in target["payload"] and "old-pending" not in target["payload"]
    snapshot = json.loads(target["payload"])
    assert snapshot["flags"][0]["state"] == "dismissed"
    assert snapshot["assignments"][0]["revoked_devices"] == [device]
    with upgraded.connection() as db:
        assert [r[0] for r in db.execute("SELECT * FROM transfer_outbox")] == ["old-pending"]
        assert [r[0] for r in db.execute("SELECT * FROM hosted_subscriptions")] == ["old-private"]
