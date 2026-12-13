"""Exercise live reporting, concurrent review and recovery at one isolated booth."""

import asyncio
from contextlib import ExitStack
import json
import os
from pathlib import Path
import re
from types import ModuleType
from uuid import uuid4

from playwright.sync_api import Browser, Locator, Page, WebSocketRoute, expect, sync_playwright
from playwright.sync_api import Error as PlaywrightError

from service_desk import booth


def button(page: Page, name: str) -> Locator:
    return page.get_by_role("button", name=name, exact=True)


def capture(page: Page, name: str) -> None:
    """Record only synthetic session data and never an invitation or password."""
    assert page.evaluate("document.documentElement.scrollWidth <= innerWidth"), name
    if directory := os.environ.get("HARMONI_EVIDENCE_DIR"):
        target = Path(directory)
        target.mkdir(exist_ok=True, parents=True)
        page.screenshot(
            path=target / f"review-{name}.png",
            animations="disabled",
            mask=[page.locator('input[type="password"]'), page.get_by_label("Verifier invitation code")],
        )


def capture_appearances(page: Page, name: str, indicator: Locator) -> None:
    """Record the same transient state at both widths before resuming the journey."""
    if not os.environ.get("HARMONI_EVIDENCE_DIR"):
        return
    original = page.viewport_size
    assert original
    dark = page.evaluate("matchMedia('(prefers-color-scheme: dark)').matches")
    try:
        for device, width, height in (("desktop", 1280, 820), ("phone", 390, 844)):
            page.set_viewport_size({"width": width, "height": height})
            backgrounds = set()
            for mode, scheme in (("day", "light"), ("night", "dark")):
                page.emulate_media(color_scheme=scheme)
                backgrounds.add(page.evaluate("""async () => {
                    await document.fonts.ready;
                    await new Promise(requestAnimationFrame);
                    await new Promise(requestAnimationFrame);
                    return getComputedStyle(document.documentElement).getPropertyValue('--harmoni-canvas');
                }"""))
                expect(indicator).to_be_in_viewport()
                capture(page, f"{name}-{mode}-{device}")
            assert len(backgrounds) == 2, (name, device, "Appearance did not change")
    finally:
        page.set_viewport_size(original)
        page.emulate_media(color_scheme="dark" if dark else "light")


async def sample_audio(service_id: str) -> str:
    """Provide a short synthetic PCM tone for the clip player without using a microphone."""
    from recording import AudioRecording

    recording = AudioRecording.open("KU Browser", 16000, 1, service_id)
    recording.write((b"\x00\x04" * 20 + b"\x00\xfc" * 20) * 800)
    await recording.finish()
    return recording.segment_id


def accept_invitation(page: Page, origin: str, code: str, name: str, *, manual: bool) -> None:
    if manual:
        page.goto(origin)
        page.get_by_label("Verifier invitation code").fill(code)
        button(page, "Find my invitation").click()
    else:
        page.goto(f"{origin}/#invite={code}")
    accept = button(page, f"Accept as {name} · All services")
    expect(accept).to_be_visible()
    expect(page.get_by_text(re.compile(r"Accept this unused invitation by .* SGT"))).to_be_visible()
    assert code not in page.url and code not in page.locator("body").inner_text()
    if manual:
        capture(page, "verifier-invitation-phone")
    accept.click()
    expect(button(page, "Live")).to_be_visible()
    expect(button(page, "Review queue (0)")).to_be_visible()
    expect(button(page, "All passages")).to_have_attribute("aria-pressed", "true")


def check_reader_permissions(reader: Page, service_id: str, pid: str) -> None:
    """An authenticated reader must still lack access to private moderation actions."""
    root = f"/api/verifier/services/{service_id}"
    for path in ("/flags", f"/passages/{pid}/clip?context=1"):
        status = reader.evaluate("async url => (await fetch(url)).status", root + path)
        assert status in (401, 403), (path, status)
    status = reader.evaluate(
        """async ([url, payload]) => (await fetch(url, {
            method: 'POST', headers: {'Content-Type': 'application/json'}, body: JSON.stringify(payload)
        })).status""",
        [f"{root}/passages/{pid}/corrections",
         {"base_revision": 1, "changes": {"en": "Reader edit"}, "action_id": uuid4().hex}],
    )
    assert status in (401, 403), status


def report(reader: Page) -> None:
    button(reader, "Lose hope.").click()
    button(reader, "Flag this passage").click()
    dialog = reader.get_by_role("dialog", name="Flag passage")
    dialog.get_by_role("button", name="English (EN)").click()
    capture(reader, "viewer-report-phone")
    dialog.get_by_role("button", name="Flag for review").click()
    expect(reader.get_by_text("Flag received", exact=True)).to_be_visible()
    reader.keyboard.press("Escape")
    expect(reader.get_by_role("button", name=re.compile(r"^Lose hope\."))).to_be_visible()


def check_receipt(page: Page, pid: str) -> None:
    """Lose the reply after the change reaches the booth, then reconcile by action ID."""
    writes = []

    def lose_reply(event: dict) -> None:
        assert event["responseStatusCode"] == 200
        writes.append(json.loads(event["request"]["postData"])["action_id"])
        session.send("Fetch.failRequest", {"requestId": event["requestId"], "errorReason": "Failed"})

    session = page.context.new_cdp_session(page)
    session.on("Fetch.requestPaused", lose_reply)
    session.send("Fetch.enable", {"patterns": [
        {"urlPattern": f"*/passages/{pid}/corrections", "requestStage": "Response"},
    ]})
    button(page, "Publish correction").click()
    check = button(page, "Check publication")
    expect(check).to_be_enabled()
    capture(page, "verifier-unconfirmed-desktop")
    with page.expect_response(f"**/actions/{writes[0]}") as receipt:
        check.click()
    assert receipt.value.ok and receipt.value.request.method == "GET"
    expect(button(page, "Undo")).to_be_enabled()
    session.detach()
    assert len(writes) == 1


def review_conflict(first: Page, second: Page, reader: Page, pid: str, main: ModuleType) -> str:
    row = first.locator(f'button[data-passage="{pid}"]')
    expect(row).to_contain_text("Kita teruss belajar.")
    expect(row).to_contain_text("Keep learning.")
    row.click()
    button(first, "Play Indonesian clip").click()
    expect(first.get_by_text("Audio unavailable. You can continue with text.")).to_be_visible()
    button(first, "Edit passage").click()
    draft = first.get_by_role("textbox", name="English (EN)")
    draft.fill("We keep learning.")
    report(reader)
    sid = main.session_state.current_service_id
    next_pid = main.store.append_passage(sid, "Terus berdoa.", "Keep praying.", start_ms=96000)["passage_id"]
    expect(button(first, "Review queue (1)")).to_be_visible()
    expect(button(second, "Review queue (1)")).to_be_visible()
    expect(button(second, "All passages")).to_have_attribute("aria-pressed", "true")
    expect(second.locator(f'button[data-passage="{next_pid}"]')).to_be_in_viewport()
    capture(second, "verifier-flag-arrived-phone")
    expect(button(first, "All passages")).to_have_attribute("aria-pressed", "true")
    expect(row).to_have_attribute("aria-pressed", "true")
    expect(draft).to_be_focused()
    expect(draft).to_have_value("We keep learning.")
    capture(first, "verifier-editing-desktop")
    print("Incoming audience flag left the active draft, passage and focus intact.")

    first.context.set_offline(True)
    expect(button(first, "Offline")).to_be_visible()
    expect(button(first, "Publish correction")).to_be_disabled()
    expect(draft).to_have_value("We keep learning.")
    capture(first, "verifier-offline-desktop")
    second.locator(f'button[data-passage="{pid}"]').click()
    button(second, "Edit passage").click()
    second.get_by_role("textbox", name="Indonesian (ID)").fill("Kita terus belajar.")
    button(second, "Publish correction").click()
    expect(button(second, "Undo")).to_be_enabled()
    button(second, "Close selected passage").click()

    first.context.set_offline(False)
    reapply = button(first, "Reapply changed fields to revision 2")
    expect(reapply).to_be_enabled()
    expect(button(first, "Publish correction")).to_be_disabled()
    expect(draft).to_have_value("We keep learning.")
    capture(first, "verifier-conflict-desktop")
    capture_appearances(first, "verifier-conflict", reapply)
    reapply.click()
    expect(first.get_by_role("textbox", name="Indonesian (ID)")).to_have_value("Kita terus belajar.")
    expect(draft).to_have_value("We keep learning.")
    check_receipt(first, pid)
    line = reader.locator(f'p[data-passage="{pid}"][lang="en"]')
    expect(line).to_contain_text("We keep learning.")
    button(first, "Undo").click()
    expect(line).to_contain_text("Keep learning.")
    button(first, "Back to live · 1 new").click()
    expect(first.locator(f'button[data-passage="{next_pid}"]')).to_be_in_viewport()
    with main.store.transaction() as db:
        actors = [row["actor_id"] for row in db.execute(
            "SELECT actor_id FROM revisions WHERE passage_id=? ORDER BY revision", (pid,),
        )]
    assert len(actors) == 4 and all(actors[1:]) and actors[1] != actors[2] == actors[3]
    print("Reconnected, preserved both edits, recovered a lost reply and undid one correction.")
    return next_pid


def edit_both(page: Page, reader: Page, pid: str) -> None:
    row = page.locator(f'button[data-passage="{pid}"]')
    row.click()
    button(page, "Edit passage").click()
    page.get_by_role("textbox", name="Indonesian (ID)").fill("Teruslah berdoa.")
    page.get_by_role("textbox", name="English (EN)").fill("Keep on praying.")
    expect(page.locator("#verifier-passage-editor").get_by_text("After", exact=True)).to_have_count(2)
    capture(page, "verifier-bilingual-desktop")
    button(page, "Publish correction").click()
    expect(button(page, "Undo")).to_be_enabled()
    expect(row).to_contain_text("Teruslah berdoa.")
    expect(reader.locator(f'p[data-passage="{pid}"][lang="en"]')).to_contain_text("Keep on praying.")
    button(page, "Back to live").click()


def handle_flag(page: Page, admin: Page, reader: Page) -> None:
    queue = button(page, "Review queue (1)")
    queue.click()
    expect(queue).to_have_attribute("aria-pressed", "true")
    expect(button(page, "Open flag")).to_be_visible()
    capture(page, "verifier-queue-phone")
    button(page, "Open flag").click()
    expect(page.get_by_role("region", name="Private flag details")).to_contain_text("EN only")
    button(page, "Play Indonesian clip").click()
    expect(button(page, "Pause Indonesian clip")).to_be_visible()
    button(page, "More context").click()
    expect(button(page, "Less context")).to_be_visible()
    expect(button(page, "Replay Indonesian clip")).to_be_visible()
    button(page, "Edit passage").click()
    draft = page.get_by_role("textbox", name="English (EN)")
    expect(draft).to_be_focused()
    expect(page.get_by_role("checkbox", name="Resolve when published")).to_be_checked()
    draft.fill("Do not lose hope.")
    capture(page, "verifier-editing-phone")
    button(page, "Publish and resolve flag").click()
    expect(button(page, "Review queue (0)")).to_be_visible()
    expect(reader.get_by_role("button", name=re.compile("Do not lose hope"))).to_be_visible()
    expect(admin.get_by_role("region", name="Caption preview")).to_contain_text("Do not lose hope.")
    print("Reviewed synthetic clip and resolved audience flag with correction in Viewer and Admin.")


def check_resume(reader: Page, sockets: list[tuple[WebSocketRoute, WebSocketRoute]], main: ModuleType) -> None:
    reader.context.set_offline(True)
    inbound, outbound = sockets[-1]
    inbound.close(code=1012)
    outbound.close()
    status = reader.locator("header [role=status]")
    expect(status).to_contain_text("Reconnecting")
    expect(reader.get_by_role("button", name=re.compile("Do not lose hope"))).to_be_visible()
    capture(reader, "viewer-reconnecting-phone")
    capture_appearances(reader, "viewer-reconnecting", status.filter(has_text="Reconnecting"))
    main.store.append_passage(main.session_state.current_service_id, "Mari berdoa.", "Let us pray.", start_ms=98000)
    reader.context.set_offline(False)
    expect(status).to_contain_text("Live")
    expect(button(reader, "Let us pray.")).to_have_count(1)
    expect(reader.get_by_role("button", name=re.compile("Do not lose hope"))).to_have_count(1)
    capture(reader, "viewer-restored-phone")
    print("Viewer retained the correction and received the missed caption once after reconnecting.")


def check_end(first: Page, second: Page, reader: Page, main: ModuleType) -> dict[str, str]:
    sid = main.session_state.current_service_id
    main.store.begin_end(sid, action_id="stop")
    main.store.end_service(sid, action_id="stop")
    main.session_state.soniox_activated = main.session_state.soniox_connected = False
    button(first, "Ended").click()
    expect(first.get_by_text("Live publication is closed for this service.")).to_be_visible()
    capture(first, "verifier-ended-desktop")
    expect(reader.locator("header [role=status]")).to_contain_text("Service ended")
    expect(reader.get_by_role("button", name=re.compile("PDF|email"))).to_have_count(0)
    capture(reader, "viewer-ended-phone")
    with second.expect_response(f"**/services/{sid}/editorial") as state:
        second.reload()
    assert state.value.ok and not main.store.archive_enabled
    assert state.value.json()["ready"] is False
    review = second.get_by_role("region", name="Post-service errata")
    expect(review).to_be_visible()
    # Allow the availability request to settle before inspecting either the
    # original RC16 failure or its corrected read-only explanation.
    expect(review.get_by_role("status")).not_to_contain_text("Checking post-service")
    expect(button(second, "Open private draft")).to_have_count(0)
    capture(second, "verifier-ended-phone")
    findings = {}
    if review.get_by_text("Open a private draft to preview the reader edition.").is_visible():
        findings["H03"] = "Reloaded Verifier directs the reviewer to open an unavailable private draft."
    if review.get_by_text("Sealed transcript or eligibility handoff pending.").is_visible():
        findings["H04"] = "Verifier reports a pending handoff when this booth has no archive."
    if not findings:
        ended = "Live editing has ended. Post-service editing is unavailable for this service."
        expect(first.get_by_text(ended, exact=True)).to_be_visible()
        expect(review.get_by_text(ended, exact=True)).to_be_visible()
        expect(second.get_by_role("region", name="Reader edition")).to_have_count(0)
        second.get_by_role("button", name=re.compile("Let us pray")).click()
        expect(button(second, "Edit passage")).to_have_count(0)
        expect(button(second, "Publish correction")).to_have_count(0)
    return findings


def exercise(
    browser: Browser, main: ModuleType, port: int, first_code: str, segment_id: str, failures: list[str],
) -> tuple[Page, Page, dict[str, str]]:

    def workspace(phone: bool = False) -> Page:
        page = browser.new_page(
            viewport={"width": 390, "height": 844} if phone else {"width": 1280, "height": 820},
            is_mobile=phone, has_touch=phone, color_scheme="dark" if phone else "light",
        )
        page.set_default_timeout(12000)
        page.on("pageerror", lambda error: failures.append(str(error)))
        return page

    sid = main.session_state.current_service_id
    person = main.store.add_verifier("Second Reviewer")
    second_code = main.store.invite(None, person["verifier_id"])["verification_code"]
    reported = main.store.append_passage(
        sid, "Jangan putus asa.", "Lose hope.", start_ms=92000,
        audio_ranges=[{"segment_id": segment_id, "start_frame": 0, "end_frame": 32000}],
    )["passage_id"]
    conflict = main.store.append_passage(sid, "Kita teruss belajar.", "Keep learning.", start_ms=94000)["passage_id"]

    admin, reader, first, second = workspace(), workspace(True), workspace(), workspace(True)
    admin.goto(f"http://admin.localhost:{port}/")
    admin.get_by_label("Admin password").fill("browser-fixture")
    button(admin, "Sign in").click()
    phrase = admin.get_by_role("region", name="Audience passphrase").locator("code")
    expect(phrase).to_be_visible()
    sockets = []

    def relay(socket: WebSocketRoute) -> None:
        sockets.append((socket, socket.connect_to_server()))

    reader.route_web_socket("**/ws/listen", relay)
    reader_origin = f"http://reader.localhost:{port}"
    reader.goto(reader_origin)
    reader.get_by_label("Session passphrase").fill(phrase.inner_text())
    button(reader, "Open live captions").click()
    expect(button(reader, "Lose hope.")).to_be_visible()
    check_reader_permissions(reader, sid, reported)
    verifier_origin = f"http://verifier.localhost:{port}"
    accept_invitation(first, verifier_origin, first_code, "Browser Reviewer", manual=False)
    accept_invitation(second, verifier_origin, second_code, "Second Reviewer", manual=True)
    capture(first, "verifier-live-desktop")
    capture(second, "verifier-live-phone")
    print("Two independent invitations accepted. Viewer denied private flags, audio and corrections.")
    additional = review_conflict(first, second, reader, conflict, main)
    handle_flag(second, admin, reader)
    edit_both(first, reader, additional)
    passages = {row["passage_id"]: row for row in main.store.snapshot(sid)["passages"]}
    latest = passages[conflict]
    assert (latest["revision"], latest["id"], latest["en"]) == (4, "Kita terus belajar.", "Keep learning.")
    assert passages[reported]["revision"] == 2 and passages[reported]["id"] == "Jangan putus asa."
    assert set(passages[additional]["changed"]) == {"id", "en"}
    check_resume(reader, sockets, main)
    assert not failures, failures
    return reader, first, check_end(first, second, reader, main)


def check_shutdown(browser: Browser, reader: Page, verifier: Page) -> dict[str, str]:
    """Compare retained content to two clean visits after the booth process stops."""
    expect(reader.locator("header [role=status]")).to_contain_text("Reconnecting", timeout=20000)
    expect(reader.get_by_text(re.compile("^Last received"))).to_be_visible()
    expect(reader.get_by_text("Let us pray.", exact=True)).to_be_visible()
    capture(reader, "viewer-after-shutdown-phone")
    offline = button(verifier, "Offline")
    expect(offline).to_be_visible()
    if offline.get_attribute("aria-expanded") != "true":
        offline.click()
    disclosure = verifier.locator("#verifier-service-status")
    expect(disclosure).to_be_visible()
    expect(verifier.get_by_text("Let us pray.", exact=True)).to_be_visible()
    expect(button(verifier, "Publish correction")).to_have_count(0)
    capture(verifier, "verifier-after-shutdown-desktop")
    findings = {}
    if "Live publication is closed" not in disclosure.inner_text() or "read-only" not in disclosure.inner_text():
        findings["H12"] = "Offline Verifier no longer explains that the ended service is read-only."
    for page in (reader, verifier):
        new_page = browser.new_page()
        try:
            new_page.goto(page.url, timeout=12000)
        except PlaywrightError as error:
            assert "ERR_CONNECTION_REFUSED" in str(error)
        else:
            raise AssertionError("The closed booth still served a new visitor.")
        finally:
            new_page.close()
    print("Existing screens indicated lost connection, two clean visits could not reach the stopped booth.")
    return findings


if __name__ == "__main__":
    expect.set_options(timeout=12000)
    with ExitStack() as stack:
        with booth() as (port, code):
            import main

            segment = asyncio.run(sample_audio(main.session_state.current_service_id))
            playwright = stack.enter_context(sync_playwright())
            browser = playwright.chromium.launch(executable_path=os.environ.get("CHROMIUM_PATH"))
            stack.callback(browser.close)
            errors = []
            reader, verifier, findings = exercise(browser, main, port, code, segment, errors)
        findings.update(check_shutdown(browser, reader, verifier))
        assert not errors, errors
    if findings:
        print("FAIL", *sorted(findings), flush=True)
        raise AssertionError("\n".join(f"{case} {detail}" for case, detail in findings.items()))
