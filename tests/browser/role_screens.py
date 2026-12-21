"""Check the built role views in day and night mode at desktop and phone widths.

Set HARMONI_EVIDENCE_DIR to save redacted viewport screenshots. Each role uses a
fresh Chromium context connected to the same temporary, synthetic booth.
"""

import argparse
import os
from pathlib import Path
import re
import subprocess
import sys
from unittest.mock import patch

from playwright.sync_api import Locator, Page, expect, sync_playwright

from service_desk import ROLES, booth


VIEWPORTS = {
    "desktop": {"width": 1366, "height": 768}, "phone": {"width": 390, "height": 844},
    "landscape": {"width": 844, "height": 390}, "narrow": {"width": 900, "height": 720},
}


def button(page: Page, name: str) -> Locator:
    return page.get_by_role("button", name=name, exact=True)


def capture(page: Page, name: str) -> None:
    """Measure the actual page after layout and allow vertical scrolling."""
    device = next(key for key, size in VIEWPORTS.items() if page.viewport_size == size)
    viewport = VIEWPORTS[device]
    backgrounds = set()
    for mode, scheme in (("day", "light"), ("night", "dark")):
        label = f"ui-{name}-{mode}-{device}"
        page.emulate_media(color_scheme=scheme)
        metrics = page.evaluate("""async () => {
            await document.fonts.ready;
            await new Promise(requestAnimationFrame);
            await new Promise(requestAnimationFrame);
            const root = document.documentElement;
            return {
                viewport: {width: innerWidth, height: innerHeight},
                content: Math.max(root.scrollWidth, document.body.scrollWidth),
                canvas: getComputedStyle(root).getPropertyValue('--harmoni-canvas')
            };
        }""")
        backgrounds.add(metrics["canvas"])
        if folder := os.environ.get("HARMONI_EVIDENCE_DIR"):
            path = Path(folder) / f"{label}.png"
            path.parent.mkdir(parents=True, exist_ok=True)
            # All sign-in fields are still empty when login screens are captured.
            page.screenshot(path=path, animations="disabled", mask_color="#64748b",
                            mask=[page.locator("code:visible")])
        assert metrics["viewport"] == viewport, (label, metrics)
        assert metrics["content"] <= viewport["width"], (label, metrics)
    assert len(backgrounds) == 2, (name, device, "Appearance did not change")
    print(f"Checked {name} on {device} in day and night mode.", flush=True)


def exercise(admin: Page, reader: Page, verifier: Page, invitation: str) -> None:
    # Import only after booth() has set the temporary data and recording paths.
    import main

    password = admin.get_by_label("Admin password")
    phrase = reader.get_by_label("Session passphrase")
    code = verifier.get_by_label("Verifier invitation code")
    for field, name in ((password, "admin-login"), (phrase, "viewer-login"), (code, "verifier-code")):
        expect(field).to_be_visible()
        expect(field).to_have_value("")
        capture(field.page, name)

    password.fill("browser-fixture")
    button(admin, "Sign in").click()
    current = admin.get_by_role("region", name="Audience passphrase").locator("code")
    expect(current).to_be_visible()
    phrase.fill(current.inner_text())
    button(reader, "Open live captions").click()
    latest = button(reader, "Peace and love 45.")
    expect(latest).to_be_in_viewport()

    code.fill(invitation)
    button(verifier, "Find my invitation").click()
    button(verifier, "Accept as Browser Reviewer · All services").click()
    expect(button(verifier, "Review queue (0)")).to_be_visible()
    expect(verifier.get_by_label("Settled passages")).to_contain_text("Peace and love 45.")
    capture(verifier, "verifier-live")
    expect(admin.get_by_role("region", name="Caption preview")).to_contain_text("Peace and love 45.")
    expect(admin.get_by_text("1 listener", exact=True)).to_be_visible()
    capture(admin, "admin-live")
    capture(reader, "viewer-english")

    original = reader.get_by_role("switch", name="Original")
    original.click()
    expect(reader.get_by_text("Original Indonesian", exact=True)).to_be_in_viewport()
    expect(latest).to_be_in_viewport()
    capture(reader, "viewer-bilingual")
    original.click()
    reader.get_by_label("English caption transcript").evaluate("pane => pane.scrollTop = 0")
    jump = button(reader, "Jump to live")
    expect(jump).to_be_visible()
    capture(reader, "viewer-earlier")
    jump.click()
    expect(latest).to_be_in_viewport()
    latest.click()
    button(reader, "Flag this passage").click()
    dialog = reader.get_by_role("dialog", name="Flag passage")
    dialog.get_by_role("button", name="English (EN)").click()
    capture(reader, "viewer-report")
    dialog.get_by_role("button", name="Flag for review").click()
    expect(reader.get_by_text("Flag received", exact=True)).to_be_visible()
    reader.keyboard.press("Escape")

    button(verifier, "Review queue (1)").click()
    expect(button(verifier, "Open flag")).to_be_visible()
    capture(verifier, "verifier-queue")
    button(verifier, "Open flag").click()
    button(verifier, "Edit passage").click()
    verifier.get_by_role("textbox", name="English (EN)").fill("Peace and love for all.")
    capture(verifier, "verifier-editor")
    button(verifier, "Publish and resolve flag").click()
    expect(button(verifier, "Review queue (0)")).to_be_visible()
    expect(reader.get_by_role("button", name=re.compile("Peace and love for all"))).to_be_visible()

    def navigate(title: str) -> None:
        button(admin, "More").click()
        navigation = admin.get_by_role("navigation", name="Admin workspace")
        navigation.get_by_role("button", name=re.compile(f"^{title}")).click()

    navigate("Verifiers Dashboard")
    expect(admin.get_by_role("table", name="Verifiers").get_by_text("Browser Reviewer")).to_be_visible()
    capture(admin, "admin-roster")
    navigate("Private rehearsal")
    expect(button(admin, "Start rehearsal")).to_be_visible()
    capture(admin, "admin-rehearsal")
    navigate("Live service")
    expect(current).to_be_visible()
    admin.context.set_offline(True)
    try:
        expect(admin.get_by_text("Listeners unavailable", exact=True)).to_be_visible(timeout=12_000)
        capture(admin, "admin-offline")
    finally:
        admin.context.set_offline(False)

    sid = main.session_state.current_service_id
    main.store.begin_end(sid, action_id="stop")
    main.store.end_service(sid, action_id="stop")
    main.session_state.soniox_activated = main.session_state.soniox_connected = False
    expect(reader.locator("header [role=status]")).to_contain_text("Service ended", timeout=10_000)
    capture(reader, "viewer-ended")
    # Isolate the presentation of a recoverable export from real filesystem faults.
    with patch.object(main, "recording_outcome", return_value={
        "service_id": sid, "service_name": "KU Browser", "state": "raw_recoverable",
        "problem": "export", "retryable": True,
    }):
        expect(admin.get_by_role("alert").filter(has_text="Retry export").first).to_be_visible()
        capture(admin, "admin-recovery")
    verifier.reload()
    expect(verifier.get_by_role("region", name="Post-service errata")).to_be_visible()
    capture(verifier, "verifier-ended")


def run(device: str) -> None:
    os.environ["HARMONI_EMAIL_SERVICES"] = ""
    expect.set_options(timeout=10_000)
    with booth() as (port, invitation), sync_playwright() as playwright:
        browser = playwright.chromium.launch(executable_path=os.environ.get("CHROMIUM_PATH"))
        try:
            pages = {}
            errors = []
            for role in ROLES:
                touch = device in ("phone", "landscape")
                page = browser.new_page(viewport=VIEWPORTS[device], is_mobile=touch,
                                        has_touch=touch, locale="en-SG",
                                        timezone_id="Asia/Singapore", reduced_motion="reduce")
                page.on("pageerror", lambda error: errors.append(str(error)))
                page.set_default_timeout(10_000)
                page.goto(f"http://{role}.localhost:{port}/")
                pages[role] = page
            exercise(pages["admin"], pages["reader"], pages["verifier"], invitation)
            assert not errors, errors
        finally:
            browser.close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--device", choices=VIEWPORTS)
    selected = parser.parse_args().device
    if selected:
        run(selected)
    else:
        # Give each device its own booth and fresh invitation, without resizing mid-session.
        for device in VIEWPORTS:
            subprocess.run([sys.executable, "-B", __file__, "--device", device], check=True)
