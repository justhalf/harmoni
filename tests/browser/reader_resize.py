"""D07. Changing the available space must not look like deliberate scrollback."""

import os
from pathlib import Path

from playwright.sync_api import expect, sync_playwright

from service_desk import booth


def run() -> None:
    failures = 0
    with booth() as (port, _), sync_playwright() as pw:
        browser = pw.chromium.launch(executable_path=os.environ.get("CHROMIUM_PATH"))
        admin = browser.new_page()
        admin.goto(f"http://admin.localhost:{port}/")
        admin.get_by_label("Admin password").fill("browser-fixture")
        admin.get_by_role("button", name="Sign in", exact=True).click()
        phrase = admin.get_by_role("region", name="Audience passphrase").locator("code").inner_text()
        portrait = {"width": 390, "height": 844}
        for width, height, touch in ((844, 390, True), (1366, 768, True), (1366, 768, False)):
            reader = browser.new_page(viewport=portrait, is_mobile=touch, has_touch=touch)
            reader.goto(f"http://reader.localhost:{port}/")
            reader.get_by_label("Session passphrase").fill(phrase)
            reader.get_by_role("button", name="Open live captions").click()
            latest = reader.get_by_role("button", name="Peace and love 45.", exact=True)
            expect(latest).to_be_in_viewport()
            reader.get_by_role("switch", name="Original").click()
            expect(reader.get_by_text("Original Indonesian", exact=True)).to_be_in_viewport()
            jump = reader.get_by_role("button", name="Jump to live", exact=True)
            for size in ({"width": width, "height": height}, portrait):
                expect(latest).to_be_in_viewport()
                expect(jump).to_be_hidden()
                reader.set_viewport_size(size)
                # Allow both panes to settle, including any queued follow-to-end callbacks.
                reader.wait_for_timeout(1000)
                gaps = reader.locator('[aria-label$="transcript"]').evaluate_all(
                    "panes => panes.map(p => p.scrollHeight - p.scrollTop - p.clientHeight)")
                assert len(gaps) == 2, gaps
                print("D07", size, "touch", touch, "gaps", gaps, "jump", jump.is_visible())
                if jump.is_visible() or max(gaps) > 1:
                    failures += 1
                    if folder := os.environ.get("HARMONI_EVIDENCE_DIR"):
                        name = f"resize-viewer-{size['width']}-{'touch' if touch else 'mouse'}.png"
                        reader.screenshot(path=Path(folder) / name, animations="disabled")
                    if jump.is_visible():
                        jump.click()
                    expect(latest).to_be_in_viewport()
            reader.close()
        browser.close()
    if failures:
        print("FAIL D07", flush=True)
        raise AssertionError(f"Viewer left the live edge on {failures} of six resizes")


if __name__ == "__main__":
    run()
