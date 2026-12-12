"""Exercise the built Admin, Viewer and Verifier against one isolated booth."""

import base64
from contextlib import contextmanager
import os
from pathlib import Path
import re
import secrets
import socket
import sys
from tempfile import TemporaryDirectory
from threading import Thread
from time import monotonic, sleep
from typing import Iterator
from unittest.mock import patch

from fastapi import HTTPException, Request
from fastapi.staticfiles import StaticFiles
from playwright.sync_api import Locator, Page, expect, sync_playwright
import uvicorn


ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "server"))
ROLES = {"admin": "admin", "reader": "client", "verifier": "verifier"}


@contextmanager
def booth() -> Iterator[tuple[int, str]]:
    for folder in ROLES.values():
        if not (ROOT / folder / "dist/index.html").exists():
            raise RuntimeError(f"Run npm run build in {folder} before the browser check.")
    with TemporaryDirectory() as directory, socket.socket() as listener:
        # The service under test runs in this process with an isolated database.
        os.environ.update(HARMONI_DATA_DIR=directory, HARMONI_RECORDINGS_DIR=directory,
                          ADMIN_PASSWORD="browser-fixture", HARMONI_RUN_ID="browser-fixture")
        for key in ("HARMONI_AUDIENCE_PASSPHRASE", "HARMONI_INVITATION_KEYS", "HARMONI_INVITATION_KEY_ID",
                    "HARMONI_REVOKED_INVITATION_KEY_IDS", "HARMONI_ARCHIVE_URL", "HARMONI_ARCHIVE_MAINTENANCE_URL"):
            os.environ.pop(key, None)
        os.environ["HARMONI_INVITATION_KEY"] = base64.b64encode(secrets.token_bytes(32)).decode()
        import main

        service = main.store.prepare_service("KU Browser", run_id=main.RUN_ID)
        sid = service["service_id"]
        main.store.start_service(sid, run_id=main.RUN_ID, action_id="start")
        main.session_state.current_service_id = sid
        main.session_state.current_session_name = service["name"]
        main.session_state.soniox_activated = main.session_state.soniox_connected = True
        main.app.state.hosting_draining = False
        person = main.store.add_verifier("Browser Reviewer")
        code = main.store.invite(None, person["verifier_id"])["verification_code"]
        for i in range(1, 46):
            main.store.append_passage(sid, f"Kasih dan damai {i}.", f"Peace and love {i}.", start_ms=2000 * i)

        @main.app.get("/{path:path}")
        async def screen(path: str, request: Request):
            role = ROLES.get((request.url.hostname or "").split(".")[0])
            if not role:
                raise HTTPException(404)
            return await StaticFiles(directory=ROOT / role / "dist", html=True).get_response(
                path or "index.html", request.scope,
            )

        listener.bind(("127.0.0.1", 0))
        server = uvicorn.Server(uvicorn.Config(main.app, lifespan="off", log_level="error"))
        thread = Thread(target=server.run, kwargs={"sockets": [listener]}, daemon=True)
        with patch.object(main.pyaudio, "PyAudio") as audio:
            audio.return_value.get_host_api_count.return_value = 0
            audio.return_value.get_device_count.return_value = 0
            thread.start()
            try:
                deadline = monotonic() + 10
                while not server.started:
                    if monotonic() >= deadline or not thread.is_alive():
                        raise RuntimeError("Local browser fixture failed to start.")
                    sleep(0.05)
                yield listener.getsockname()[1], code
            finally:
                server.should_exit = True
                thread.join(timeout=8)


def check_field_fill(field: Locator) -> None:
    """Check the fill against the surrounding panel independently of borders and shadows."""
    expect(field).to_be_visible()
    for scheme, expected_fill in (("dark", "rgb(64, 91, 114)"), ("light", "rgb(255, 255, 255)")):
        field.page.emulate_media(color_scheme=scheme)
        ratios = field.evaluate(r"""field => {
            const style = getComputedStyle(field);
            let panel = field.parentElement;
            while (panel && getComputedStyle(panel).backgroundColor === 'rgba(0, 0, 0, 0)') {
                panel = panel.parentElement;
            }
            if (!panel || !style.backgroundColor.startsWith('rgb(')) {
                throw new Error('Expected an opaque field fill and a surrounding panel');
            }
            const luminance = color => {
                const [r, g, b] = color.match(/\d+/g).map(n => n / 255)
                    .map(c => c <= 0.04045 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4);
                return 0.2126 * r + 0.7152 * g + 0.0722 * b;
            };
            const fill = luminance(style.backgroundColor);
            const ratio = color => {
                const other = luminance(color);
                return (Math.max(fill, other) + 0.05) / (Math.min(fill, other) + 0.05);
            };
            return {
                background: style.backgroundColor,
                panel: ratio(getComputedStyle(panel).backgroundColor),
                text: ratio(style.color),
                hint: field.placeholder ? ratio(getComputedStyle(field, '::placeholder').color) : null
            };
        }""")
        assert ratios["background"] == expected_fill, (field, scheme, ratios)
        if scheme == "dark":
            assert ratios["panel"] >= 1.5, (field, scheme, ratios)
        assert ratios["text"] >= 4.5, (field, scheme, ratios)
        assert ratios["hint"] is None or ratios["hint"] >= 4.5, (field, scheme, ratios)


def exercise(admin: Page, reader: Page, verifier: Page) -> None:
    def button(page: Page, name: str):
        return page.get_by_role("button", name=name, exact=True)

    def join(phrase: str) -> None:
        reader.get_by_label("Session passphrase").fill(phrase)
        button(reader, "Open live captions").click()

    check_field_fill(admin.get_by_label("Admin password"))
    check_field_fill(reader.get_by_label("Session passphrase"))
    admin.get_by_label("Admin password").fill("browser-fixture")
    button(admin, "Sign in").click()
    expect(admin.get_by_role("banner")).to_contain_text("Admin Dashboard")
    service = admin.get_by_role("heading", name="KU Browser", exact=True)
    expect(service).to_be_visible()
    date_box = admin.locator("main time[datetime]").bounding_box()
    service_box = service.bounding_box()
    assert date_box and service_box and date_box["x"] + date_box["width"] <= service_box["x"]
    assert abs(date_box["y"] - service_box["y"]) < 8
    button(admin, "Options").click()
    check_field_fill(admin.get_by_role("combobox", name="Appearance"))
    sizes = admin.get_by_role("group", name="Text size")
    expect(sizes).not_to_contain_text("✓")
    large = sizes.get_by_role("button", name=re.compile("^large$", re.I))
    large.click()
    expect(large).to_have_attribute("aria-pressed", "true")
    admin.keyboard.press("Escape")
    expect(button(admin, "Options")).to_be_focused()
    button(admin, "More").click()
    navigation = admin.get_by_role("navigation", name="Admin workspace")
    live = navigation.get_by_role("button", name=re.compile("^Live service"))
    expect(live).to_have_attribute("aria-current", "page")
    button(admin, "Client Dashboard").click()
    current = admin.locator("section:has(#audience-heading) code").last
    expect(current).to_have_text(re.compile(r"^[a-z2-9]{4}-[a-z2-9]{4}$"))
    original = current.inner_text()
    join(original)
    last = button(reader, "Peace and love 45.")
    expect(last).to_be_visible()

    admin.get_by_text("Change passphrase", exact=True).click()
    admin.get_by_label("New passphrase").fill("next-service-browser-fixture")
    button(admin, "Apply").click()
    button(admin, "Apply passphrase").click()
    expect(admin.get_by_text("Passphrase updated.")).to_be_visible()
    join(original)
    expect(reader.get_by_role("alert")).to_be_visible()
    join("next-service-browser-fixture")
    last.click()
    expect(reader.get_by_text("Kasih dan damai 45.", exact=True).last).to_be_visible()
    button(reader, "Flag this passage").click()
    sheet = reader.get_by_role("dialog", name="Flag passage")
    expect(reader.locator("footer[inert]")).to_have_count(1)
    expect(reader.locator('[inert] [aria-label="English caption transcript"]')).to_have_count(1)
    sheet.get_by_role("button", name="Cancel").click()
    expect(button(reader, "Flag this passage")).to_be_focused()
    button(reader, "Flag this passage").click()
    sheet.get_by_role("button", name="English (EN)").click()
    sheet.get_by_role("button", name="Flag for review").click()
    expect(reader.get_by_text("Flag received", exact=True)).to_be_visible()

    verifier.get_by_role("button", name=re.compile("Accept as Browser Reviewer")).click()
    queue = button(verifier, "Review queue (1)")
    expect(queue).to_be_visible()
    pane = verifier.locator('[aria-label="Settled passages"]')
    for step in (60, 2):
        pane.evaluate("""async (node, step) => {
            for (let index = 0; index < 60; index += step) {
                node.scrollTop -= step;
                await new Promise(requestAnimationFrame);
            }
        }""", step)
        button(verifier, "Back to live").click()
        expect(button(verifier, "Back to live")).to_have_count(0)
    queue.click()
    expect(queue).to_have_attribute("aria-pressed", "true")
    expect(verifier.get_by_role("article").get_by_text("English", exact=True)).to_be_visible()
    button(verifier, "Open flag").click()
    button(verifier, "Edit passage").click()
    editor = verifier.get_by_role("article").filter(has=verifier.get_by_role("textbox"))
    expect(editor.get_by_role("textbox", name="Indonesian (ID)")).to_be_editable()
    expect(editor.get_by_role("textbox", name="English (EN)")).to_be_focused()
    check_field_fill(editor.get_by_role("textbox", name="English (EN)"))
    expect(editor.get_by_role("checkbox", name="Resolve when published")).to_be_checked()
    editor.get_by_role("textbox", name="English (EN)").fill("Peace and love for all.")
    button(verifier, "Publish and resolve flag").click()
    expect(button(verifier, "Review queue (0)")).to_be_visible()
    reader.keyboard.press("Escape")
    expect(reader.get_by_role("button", name=re.compile(r"Peace and love for all\."))).to_be_visible()
    admin.reload()
    expect(current).to_be_visible()
    expect(current).to_have_text("next-service-browser-fixture")
    for name in ("Verifiers Dashboard", "Private rehearsal", "Live service"):
        button(admin, "More").click()
        expect(live).to_have_attribute("data-in-session", "true")
        expect(live).not_to_have_attribute("aria-current", "page")
        navigation.get_by_role("button", name=re.compile(f"^{name}")).click()
        title = "Verifiers" if name == "Verifiers Dashboard" else name
        view = admin.get_by_role("region" if name == "Live service" else "heading", name=title, exact=True)
        expect(view).to_be_visible()
        if name == "Verifiers Dashboard":
            expect(admin.get_by_role("table", name="Verifiers").get_by_text("Browser Reviewer")).to_be_visible()
            button(admin, "Add verifier").click()
            field = admin.get_by_role("textbox", name="Verifier name").bounding_box()
            assert field and field["width"] >= 150
            button(admin, "Cancel").click()
            expect(admin.get_by_label("Verifier service")).to_have_count(0)
        admin.reload()
        expect(view).to_be_visible()
        if name == "Private rehearsal":
            expect(button(admin, "Start rehearsal")).to_be_visible()
            expect(button(admin, "End rehearsal")).to_have_count(0)


if __name__ == "__main__":
    with booth() as (port, invitation), sync_playwright() as playwright:
        browser = playwright.chromium.launch(executable_path=os.environ.get("CHROMIUM_PATH"))
        try:
            pages = []
            errors: list[str] = []
            for role in ROLES:
                context = browser.new_context(viewport={"width": 390, "height": 844}, is_mobile=True, has_touch=True)
                page = context.new_page()
                page.set_default_timeout(10_000)
                page.on("pageerror", lambda error: errors.append(str(error)))
                page.goto(f"http://{role}.localhost:{port}/" + (f"#invite={invitation}" if role == "verifier" else ""))
                pages.append(page)
            exercise(*pages)
            assert not errors, errors
            print("Passed the Admin Dashboard, Viewer and Verifier browser check.")
        finally:
            browser.close()
