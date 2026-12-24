"""Exercise the built web apps with separate AV, Viewer and Verifier identities.

Run this file without arguments for all three journeys. Each runs in a separate
process so FastAPI's module-level booth, database and session state are isolated.
Only capture and the translation provider are synthetic. Session changes go
through Admin, and the closing commands use the local controller API on loopback.
"""

import argparse
import asyncio
import os
from pathlib import Path
import re
import secrets
import subprocess
import sys
from time import monotonic, sleep, time
from types import ModuleType
from typing import Any
from uuid import uuid4

import httpx
from playwright.sync_api import Browser, Locator, Page, expect, sync_playwright

from service_desk import booth


SCENARIOS = ("two-services", "ku1-only", "custom")
LOCAL_SECRET = secrets.token_urlsafe(32)
WORDS = {
    "KU1": ("Kasih itu sabar.", "Love is patient."),
    "KU2": ("Bersukacitalah senantiasa.", "Rejoice always."),
    "Christmas": ("Damai di bumi.", "Peace on earth."),
}
KU1_LAST_LINE = "Love is kind."
CONTINUATION = ("Mari kita berdoa.", "Let us pray.")


def prepare(main: ModuleType) -> str:
    """Set up a standby booth, without accessing a real device or provider."""
    main.LOCAL_TOKEN = LOCAL_SECRET
    main.app.state.hosting_draining = False
    main.app.state.audio_queue_a = asyncio.Queue()
    # This journey controls closure explicitly, including late custom services.
    main.store.close_due_days = lambda **_: []

    async def provider(_queue: Any, _manager: Any, session: Any, finish: asyncio.Event) -> None:
        session.soniox_connected = True
        session.record_audio(bytes(session.audio_device_framerate * session.audio_device_channels * 2))
        sid = session.current_service_id
        resumed = bool(main.store.snapshot(sid)["passages"])
        offset = round((time() - session.session_start_ts) * 1000) if resumed else 0
        words = CONTINUATION if resumed else WORDS[session.current_session_name]
        await asyncio.to_thread(main.store.append_passage, sid, *words, start_ms=offset, end_ms=offset + 500)
        await finish.wait()

    main.soniox_translation_task = provider
    person = main.store.add_verifier("Day Reviewer")
    return main.store.invite(None, person["verifier_id"])["verification_code"]


def button(page: Page, name: str) -> Locator:
    # A corrected sentence (including Undo) also announces its revision.
    if name in {WORDS["KU1"][1], WORDS["KU2"][1], "Private wording"}:
        return page.get_by_role("button", name=re.compile(r"^(?:English translation corrected\. )?" + re.escape(name) + "$"))
    return page.get_by_role("button", name=name, exact=True)


def capture(page: Page, name: str) -> None:
    """Store optional redacted screenshots for the visual review."""
    assert page.evaluate("document.documentElement.scrollWidth <= innerWidth"), name
    if target := os.getenv("HARMONI_EVIDENCE_DIR"):
        folder = Path(target)
        folder.mkdir(parents=True, exist_ok=True)
        page.screenshot(path=folder / f"day-{name}.png", animations="disabled", mask_color="#64748b",
                        mask=[page.locator("code"), page.locator("input[type=password]")])


def capture_standby(page: Page, name: str) -> None:
    """Verify that the standby screen follows the OS theme before each capture."""
    device = "phone" if page.viewport_size["width"] == 390 else "desktop"
    initial = page.evaluate("getComputedStyle(document.documentElement).colorScheme")
    for mode, scheme in (("day", "light"), ("night", "dark")):
        page.emulate_media(color_scheme=scheme)
        expect(page.locator("html")).to_have_css("color-scheme", scheme)
        capture(page, f"{name}-{mode}-{device}")
    page.emulate_media(color_scheme=initial)


def status(local: httpx.Client) -> dict[str, Any]:
    return local.get("/api/local/status").raise_for_status().json()


def command(snapshot: dict[str, Any], action: str) -> dict[str, Any]:
    return {
        "command": action, "command_id": uuid4().hex, "service_id": snapshot["service_id"],
        "run_id": snapshot["run_id"], "expected_sequence": snapshot["sequence"],
    }


def wait_recordings(local: httpx.Client, count: int) -> list[dict[str, Any]]:
    deadline = monotonic() + 20
    while True:
        outcomes = status(local)["recording_outcomes"]
        if len(outcomes) == count and all(item["state"] == "ready" for item in outcomes):
            return outcomes
        if monotonic() >= deadline:
            raise AssertionError([(item["service_name"], item["state"]) for item in outcomes])
        sleep(0.1)


def exercise(browser: Browser, scenario: str, port: int, code: str, local: httpx.Client) -> None:
    import main  # Only after booth() has isolated the app configuration and storage.

    full_day = scenario == "two-services"
    errors: list[str] = []

    def attendance() -> int:
        with main.store.connection() as database:
            return database.execute("SELECT count(*) FROM attendance").fetchone()[0]

    def new_page(role: str, *, desktop: bool = False, invite: str = "") -> Page:
        context = browser.new_context(
            viewport={"width": 1280 if desktop else 390, "height": 844},
            has_touch=not desktop, is_mobile=not desktop,
            color_scheme="dark" if role == "verifier" else "light",
        )
        page = context.new_page()
        page.on("pageerror", lambda error: errors.append(str(error)))
        page.goto(f"http://{role}.localhost:{port}/" + (f"#invite={invite}" if invite else ""))
        return page

    def open_admin(*, desktop: bool) -> Page:
        page = new_page("admin", desktop=desktop)
        page.get_by_label("Admin password").fill("browser-fixture")
        button(page, "Sign in").click()
        return page

    admin = open_admin(desktop=True)
    audience = admin.get_by_role("region", name="Audience passphrase")
    phrase = audience.locator("code").inner_text()
    service = admin.get_by_role("combobox", name="Service", exact=True)

    def join() -> Page:
        page = new_page("reader")
        page.get_by_label("Session passphrase").fill(phrase)
        button(page, "Open live captions").click()
        return page

    def start(name: str) -> str:
        button(admin, "Start session").click()
        expect(admin.get_by_role("heading", name=name, exact=True)).to_be_visible()
        expect(admin.get_by_role("region", name="Caption preview")).to_contain_text(WORDS[name][1])
        current = status(local)
        assert current["service_name"] == name and current["admission"] == "open"
        return current["service_id"]

    def end(name: str) -> None:
        button(admin, "End session").click()
        confirmation = admin.get_by_role("dialog")
        expect(confirmation).to_contain_text(f"End {name}?")
        confirmation.get_by_role("button", name="End session", exact=True).click()
        expect(service).to_be_visible()
        current = status(local)
        assert current["service_name"] == name and current["state"] == "ended"
        assert current["admission"] == "closed"

    def accidental_end(name: str, sid: str) -> None:
        attended = attendance()
        reviewer.locator("[data-passage]").first.click()
        button(reviewer, "Edit passage").click()
        draft = reviewer.get_by_role("textbox", name="English (EN)")
        draft.fill("Private wording")
        end(name)
        stale = command(status(local), "skip_ku2" if name == "KU1" else "close_day")
        expect(reader.get_by_text("Service ended", exact=True)).to_be_visible()
        expect(draft).not_to_be_editable()
        expect(service).to_have_value("KU2" if name == "KU1" else "KU1")
        admin.reload()
        resume = button(admin, f"Resume {name}")
        expect(resume).to_be_enabled()
        expect(resume).to_have_css("text-decoration-line", "underline")
        expect(resume).to_have_css("border-top-width", "0px")
        capture(admin, f"resume-{name}-admin")
        phone = open_admin(desktop=False)
        phone_resume = button(phone, f"Resume {name}")
        expect(phone_resume).to_be_enabled()
        expect(phone_resume).to_be_in_viewport()
        expect(phone_resume).to_have_css("text-decoration-line", "underline")
        assert phone_resume.evaluate("el => el.getBoundingClientRect().height") >= 44
        capture(phone, f"resume-{name}-admin-phone")
        phone.context.close()
        resume.click()
        expect(admin.get_by_role("heading", name=name, exact=True)).to_be_visible()
        assert local.post("/api/local/commands", json=stale).status_code == 409
        expect(button(reader, CONTINUATION[1])).to_be_visible()
        expect(button(reader, WORDS[name][1])).to_be_visible()
        expect(reader.get_by_text(re.compile("^Captions resumed"))).to_be_visible()
        expect(draft).to_be_editable()
        expect(draft).to_have_value("Private wording")
        expect(button(reviewer, "Publish correction")).to_be_enabled()
        expect(button(reader, "Private wording")).to_have_count(0)
        current = status(local)
        assert current["service_id"] == sid and current["admission"] == "open" and not current["can_resume"]
        assert attendance() == attended
        capture(reader, f"resumed-{name}-viewer")
        button(reviewer, "Publish correction").click()
        expect(button(reader, "Private wording")).to_be_visible()
        button(reviewer, "Undo").click()
        expect(button(reader, WORDS[name][1])).to_be_visible()
        button(reviewer, "Close selected passage").click()
        expect(reviewer.locator('[aria-label="Settled passages"]')).to_contain_text(CONTINUATION[1])
        print(f"G14 | {name} resumed after Admin refresh, same audience, draft and transcript", flush=True)

    reviewer = new_page("verifier", invite=code)
    reviewer.get_by_role("button", name=re.compile("^Accept as Day Reviewer")).click()
    expect(reviewer.get_by_text("Waiting for a service.", exact=False)).to_be_visible()
    reader = join()
    expect(reader.get_by_text("On standby", exact=True)).to_be_visible()
    if full_day:
        others = [join(), join()]
        for waiting in others:
            expect(waiting.get_by_text("On standby", exact=True)).to_be_visible()
        duplicate = reader.context.new_page()
        duplicate.goto(reader.url)
        expect(duplicate.get_by_text("On standby", exact=True)).to_be_visible()
        expect(audience).to_contain_text("3 listeners (3 waiting)")
        assert attendance() == 0
        capture_standby(admin, "waiting-admin")
        phone_admin = open_admin(desktop=False)
        phone_audience = phone_admin.get_by_role("region", name="Audience passphrase")
        expect(phone_audience).to_contain_text("3 listeners (3 waiting)")
        capture_standby(phone_admin, "waiting-admin")
        phone_admin.context.close()
        capture_standby(reader, "standby-viewer")
        capture_standby(reviewer, "waiting-verifier")
        print("C04 C05 C09 | Three waiting readers, one duplicate tab and pre-service verifier", flush=True)

    first = "Christmas" if scenario == "custom" else "KU1"
    if first == "Christmas":
        service.select_option("Custom")
        admin.get_by_label("Service name", exact=True).fill(first)
    else:
        expect(service).to_have_value("KU1")
    first_id = start(first)
    expect(button(reader, WORDS[first][1])).to_be_visible()
    expect(reviewer.get_by_text(f"{first} · Verifier", exact=True)).to_be_visible(timeout=15_000)
    expect(reviewer.locator('[aria-label="Settled passages"]')).to_contain_text(WORDS[first][1])
    if full_day:
        for page in [*others, duplicate]:
            expect(button(page, WORDS[first][1])).to_be_visible()
        expect(audience).to_contain_text("3 listeners")
        expect(audience).not_to_contain_text("waiting")
        late = join()
        expect(button(late, WORDS[first][1])).to_be_visible()
        expect(audience).to_contain_text("4 listeners")
        assert attendance() == 4
        person = main.store.add_verifier("KU1 Reviewer")
        code_for_one = main.store.invite(first_id, person["verifier_id"])["verification_code"]
        scoped = new_page("verifier", invite=code_for_one)
        scoped.get_by_role("button", name=re.compile("^Accept as KU1 Reviewer")).click()
        expect(scoped.locator('[aria-label="Settled passages"]')).to_contain_text(WORDS[first][1])
        capture(admin, "live-admin-desktop")
        capture(reviewer, "live-verifier-phone")
        capture(reader, "live-viewer-phone")
        button(admin, "End session").click()
        button(admin, "Keep live").click()
        expect(button(admin, "End session")).to_be_enabled()
        assert status(local)["admission"] == "open"
        main.store.append_passage(first_id, "Kasih itu murah hati.", KU1_LAST_LINE, start_ms=500, end_ms=1000)
        for page in [late, reader]:
            transcript = page.get_by_role("region", name="English caption transcript")
            expect(transcript.get_by_role("button")).to_have_text([WORDS[first][1], KU1_LAST_LINE])
        print("D01 D05 G01 | Live captions, late arrival, distinct listeners and cancelled end", flush=True)
        accidental_end("KU1", first_id)

    end(first)
    expect(reader.get_by_text("Service ended", exact=True)).to_be_visible()
    expect(button(reader, WORDS[first][1])).to_be_visible()
    final_id = first_id
    if first == "KU1":
        expect(service).to_have_value("KU2")
        assert status(local)["service_day"]["closed_at"] is None
    if full_day:
        previous = status(local)
        stale_skip = command(previous, "skip_ku2")
        newcomer = join()
        expect(newcomer.get_by_text("On standby", exact=True)).to_be_visible()
        expect(button(newcomer, WORDS[first][1])).to_have_count(0)
        assert attendance() == 4
        expect(button(reader, KU1_LAST_LINE)).to_be_visible()
        expect(button(reviewer, "Ended")).to_be_visible()
        capture(reviewer, "ended-verifier-phone")
        capture(admin, "between-admin-desktop")
        capture(reader, "ended-viewer-phone")
        final_id = start("KU2")
        assert final_id != first_id
        assert local.post("/api/local/commands", json=stale_skip).status_code == 409
        assert status(local)["admission"] == "open"
        expect(button(newcomer, WORDS["KU2"][1])).to_be_visible()
        expect(button(reader, "Join KU2")).to_be_visible()
        expect(button(reader, WORDS[first][1])).to_be_visible()
        expect(button(reader, WORDS["KU2"][1])).to_have_count(0)
        capture(reader, "join-ku2-viewer-phone")
        button(reader, "Join KU2").click()
        expect(button(reader, WORDS["KU2"][1])).to_be_visible()
        expect(button(reader, WORDS[first][1])).to_have_count(0)
        switch = reviewer.get_by_label("Switch service")
        expect(switch).to_have_value(first_id, timeout=15_000)
        switch.select_option(final_id)
        expect(reviewer.locator('[aria-label="Settled passages"]')).to_contain_text(WORDS["KU2"][1])
        expect(reviewer.get_by_text(WORDS[first][1], exact=True)).to_have_count(0)
        expect(scoped.get_by_label("Switch service")).to_have_count(0)
        expect(scoped.get_by_text("KU1 · Verifier", exact=True)).to_be_visible()
        for service_id, expected in ((first_id, 200), (final_id, 401)):
            assert scoped.evaluate("url => fetch(url).then(r => r.status)",
                                   f"/api/verifier/services/{service_id}/snapshot") == expected
        expect(button(others[0], WORDS[first][1])).to_be_visible()
        capture(reviewer, "ku2-verifier-phone")
        print("G02-G09 G12 | KU1 retained, newcomer waits, explicit KU2 join, scoped access", flush=True)
        accidental_end("KU2", final_id)
        end("KU2")
        expect(reader.get_by_text("Service ended", exact=True)).to_be_visible()
        button(reader, "User").click()
        reader.get_by_role("button", name=re.compile("^Open KU1")).click()
        expect(button(reader, WORDS[first][1])).to_be_visible()
        button(reader, "User").click()
        reader.get_by_role("button", name=re.compile("^Open KU2")).click()
        expect(button(reader, WORDS["KU2"][1])).to_be_visible()
        button(reader, "User").click()
        expect(button(reader, "Bilingual PDF and email delivery")).to_have_count(0)
        capture(reader, "history-viewer-phone")
        reviewer.reload()
        expect(reviewer.get_by_text("Live editing has ended. This transcript is read-only.", exact=True)).to_be_visible()
        expect(button(reviewer, "Open private draft")).to_have_count(0)
        capture(reviewer, "after-verifier-phone")
        print("H01 H02 H03 | Final captions, separate histories and ended Verifier controls", flush=True)

    outcomes = wait_recordings(local, 2 if full_day else 1)
    assert {item["service_id"] for item in outcomes} == {first_id, final_id}
    if full_day:
        segments = status(local)["recordings"]
        for name, sid in (("KU1", first_id), ("KU2", final_id)):
            assert len({s["segment_id"] for s in segments if s["service_id"] == sid}) == 2
            details = admin.locator("details").filter(has_text=f"{name} recording details")
            details.locator("summary").click()
            expect(details.get_by_role("listitem")).to_have_count(2)
            for index, language in enumerate(("Indonesian", "English")):
                with admin.expect_download() as download:
                    details.get_by_role("button", name=f"Download saved {language} SRT").click()
                subtitles = download.value.path().read_text(encoding="utf-8")
                assert subtitles.index(WORDS[name][index]) < subtitles.index(CONTINUATION[index])
                assert "Private wording" not in subtitles
        print("G14 | Verified both recording segments and both saved subtitle languages for each KU", flush=True)
    closing = command(status(local), "skip_ku2" if scenario == "ku1-only" else "close_day")
    response = local.post("/api/local/commands", json=closing).raise_for_status().json()
    assert response["status"] == "acknowledged" and response["local_safe"]
    assert response["service_day"]["final_service_id"] == final_id
    assert local.post("/api/local/commands", json=closing).raise_for_status().json() == response
    if scenario == "ku1-only":
        receipt = main.store.close_day(closing["run_id"], closing["expected_sequence"], closing["command_id"], skip=True)
        assert receipt["skipped_ku2"] and receipt["closed"]
    elif scenario == "custom":
        assert main.store.service(first_id)["name"] == first
    else:
        fresh = join()
        expect(button(fresh, WORDS["KU2"][1])).to_be_visible()
        expect(button(fresh, WORDS[first][1])).to_have_count(0)
        button(fresh, "User").click()
        expect(fresh.get_by_role("button", name=re.compile("^Open KU1"))).to_have_count(0)
    assert not errors, errors
    print(f"{scenario} | Recording outcomes ready, closure confirmed exactly once", flush=True)


def run(scenario: str) -> None:
    expect.set_options(timeout=12_000)
    with booth(prepare=prepare) as (port, code), sync_playwright() as playwright, httpx.Client(
        base_url=f"http://127.0.0.1:{port}", headers={"Authorization": f"Bearer {LOCAL_SECRET}"},
        trust_env=False, timeout=20,
    ) as local:
        browser = playwright.chromium.launch(executable_path=os.getenv("CHROMIUM_PATH"))
        try:
            exercise(browser, scenario, port, code, local)
        finally:
            browser.close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--scenario", choices=SCENARIOS)
    selected = parser.parse_args().scenario
    if selected:
        run(selected)
    else:
        for item in SCENARIOS:
            subprocess.run([sys.executable, __file__, "--scenario", item], check=True)
