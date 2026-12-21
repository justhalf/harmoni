"""Exercise the production Admin bundle in real Chromium tabs with synthetic booth I/O.

Run npm run build in admin, then python tests/browser/admin_tabs.py. Use the
Playwright Chromium install or set CHROMIUM_PATH. No booth credentials are used.
"""

import asyncio
from collections import defaultdict
from contextlib import asynccontextmanager
import json
import os
from pathlib import Path
from time import monotonic
from typing import AsyncIterator
from urllib.parse import urlsplit

from playwright.async_api import Browser, BrowserContext, Page, Route, WebSocketRoute, async_playwright, expect

DIST = Path(__file__).resolve().parents[2] / "admin" / "dist"
ORIGIN = "http://127.0.0.1:8047/"
TITLE = "Admin Dashboard | GPBB Harmoni"
BLOCKED = "Already open | Harmoni Admin"

# Detect even brief mounts or changes to the waiting screen. No change to the
# real browser's locks, storage, navigation, channels or scheduling here.
OBSERVE = """
    window.audit = {blocked: false, mounted: false, sockets: 0, wakes: 0};
    new MutationObserver(() => {
        audit.blocked ||= document.title === 'Already open | Harmoni Admin';
        audit.mounted ||= !!document.querySelector('input[type=password], #root select, [aria-label="Live service"]');
    }).observe(document, {subtree: true, childList: true, characterData: true});
    window.WebSocket = new Proxy(window.WebSocket, {
        construct(target, args) { audit.sockets++; return new target(...args); }
    });
    if (navigator.wakeLock) navigator.wakeLock.request = async () => {
        audit.wakes++;
        return {released: false, release: async () => {}};
    };
"""


class Booth:
    """Serve local Vite files and record each tab's requests independently."""

    def __init__(self) -> None:
        self.requests: dict[Page, list[str]] = defaultdict(list)
        self.starts = 0
        self.expired = False
        self.updated = False
        self.errors: list[str] = []

    async def serve(self, route: Route) -> None:
        request = route.request
        path = urlsplit(request.url).path
        if request.resource_type == "document":
            return await route.fulfill(path=DIST / "index.html")
        if path.startswith("/assets/"):
            return await route.fulfill(path=DIST / "assets" / Path(path).name)
        if path == "/harmoni-build.json":
            if self.updated:
                return await route.fulfill(json={"role": "admin", "asset": "/assets/index-new.js"})
            return await route.fulfill(json={})
        if path.startswith("/api/") or path == "/health":
            self.requests[request.frame.page].append(path)
        service = {"name": "KU1", "service_id": "ku1-id", "state": "live" if self.starts else "prepared"}
        if path == "/api/admin/refresh" and self.expired:
            return await route.fulfill(status=401, json={})
        if path in ("/api/admin/login", "/api/admin/refresh"):
            return await route.fulfill(json={"access_token": "test", "refresh_token": "fixture"})
        if path == "/api/admin/session/toggle":
            self.starts += 1
        if path == "/api/admin/service-status":
            return await route.fulfill(json={
                "run_id": "fixture", "sequence": self.starts, "input": {"index": 0, "signal": "moving"},
                "service": service if self.starts else None,
                "captions": {"caption_state": "live" if self.starts else "standby"},
            })
        if path == "/api/admin/services":
            return await route.fulfill(json=service)
        if path == "/api/admin/token":
            return await route.fulfill(json={"active_token": "test-phrase"})
        return await route.fulfill(json={})

    async def waiting(self, page: Page) -> None:
        await expect(page).to_have_title(BLOCKED)
        instruction = page.get_by_text("Close this tab and return to the other Admin tab.", exact=True)
        await expect(instruction).to_be_visible()
        await expect(page.locator("form, input, select, code, audio")).to_have_count(0)
        assert not self.requests[page], self.requests[page]
        audit = await page.evaluate("audit")
        assert not any(audit[key] for key in ("mounted", "sockets", "wakes")), audit


@asynccontextmanager
async def profile(
    browser: Browser, init: str = "", touch: bool = False,
) -> AsyncIterator[tuple[BrowserContext, Booth]]:
    viewport = {"width": 390 if touch else 1280, "height": 820}
    context = await browser.new_context(has_touch=touch, viewport=viewport)
    booth = Booth()
    try:
        context.set_default_timeout(7000)
        context.on("weberror", lambda event: booth.errors.append(str(event.error)))
        await context.route("**/*", booth.serve)
        await context.route_web_socket("**/*", lambda socket: None)
        await context.add_init_script(OBSERVE + init)
        yield context, booth
        assert not booth.errors, booth.errors
    finally:
        await context.close()


async def tab(context: BrowserContext, path: str = "") -> Page:
    page = await context.new_page()
    await page.goto(ORIGIN + path)
    return page


async def active(page: Page, *, live: bool = False, reloaded: bool = False) -> None:
    if live:
        await expect(page.get_by_role("heading", name="KU1", exact=True)).to_be_visible()
        await expect(page.get_by_role("button", name="End session", exact=True)).to_be_enabled()
    else:
        await expect(page.get_by_label("Admin password")).to_be_visible()
    await expect(page).to_have_title(TITLE)
    if reloaded:
        assert not await page.evaluate("audit.blocked"), "Active tab flashed the duplicate instruction"


async def refresh_and_handover(browser: Browser) -> None:
    async with profile(browser) as (context, booth):
        a = await tab(context)
        await active(a)
        await a.reload()
        await active(a, reloaded=True)
        await a.get_by_label("Admin password").fill("fixture")
        await a.get_by_role("button", name="Sign in").click()
        await a.get_by_role("button", name="Start session").click()
        await active(a, live=True)
        b = await tab(context, "live?desk=live")
        await booth.waiting(b)
        async with a.expect_popup() as popup:
            await a.evaluate("window.open('/?desk=rehearsal', '_blank', 'popup'); void 0")
        c = await popup.value
        await booth.waiting(c)
        await c.locator("summary").focus()
        await c.keyboard.press("Enter")
        await c.keyboard.press("Tab")
        check = c.get_by_role("button", name="Check again")
        await expect(check).to_be_focused()
        for _ in range(3):
            await check.click()
        await booth.waiting(c)

        # Repeated ordinary, hard, scripted and in-app update reloads of A.
        for _ in range(3):
            await a.reload()
            await active(a, live=True, reloaded=True)
        cdp = await context.new_cdp_session(a)
        async with a.expect_navigation():
            await cdp.send("Page.reload", {"ignoreCache": True})
        await active(a, live=True, reloaded=True)
        async with a.expect_navigation():
            await a.evaluate("location.reload()")
        await active(a, live=True, reloaded=True)
        booth.updated = True
        await a.reload()
        await active(a, live=True, reloaded=True)
        async with a.expect_navigation():
            await a.get_by_role("button", name="Refresh now").click()
        await active(a, live=True, reloaded=True)
        for waiter in (b, c):
            await booth.waiting(waiter)
        assert await a.evaluate("audit.sockets > 0")

        start = monotonic()
        await a.close()
        await b.wait_for_function("harmoniAdminTab.state === 'active'")
        mounted = monotonic() - start
        await active(b, live=True)
        print(f"Handover from close to admission {mounted:.2f}s, live controls {monotonic() - start:.2f}s")
        await b.reload()
        await active(b, live=True, reloaded=True)
        await booth.waiting(c)
        await b.get_by_role("button", name="More", exact=True).click()
        await b.get_by_role("button", name="Log out").click()
        await active(b)
        await booth.waiting(c)
        await b.close()
        await active(c)
        assert not booth.requests[c]
        assert booth.starts == 1
        await c.close()
        await active(await tab(context))


async def simultaneous(browser: Browser) -> None:
    # Name each document with an independent diagnostic lock. Read the actual
    # browser order instead of assuming page creation or network arrival order.
    mark = """
        navigator.locks?.request('id-' + location.search, () => new Promise(() => {}));
    """
    async with profile(browser, mark) as (context, booth):
        pages = await asyncio.gather(*(tab(context, f"?{i}") for i in range(3)))
        for page in pages:
            await page.wait_for_function("['waiting','active'].includes(harmoniAdminTab.state)")
        order = await pages[0].evaluate("""async () => {
            const {held, pending} = await navigator.locks.query();
            const names = new Map(held.filter(x => x.name.startsWith('id-')).map(x => [x.clientId, x.name.slice(4)]));
            return ['harmoni-admin-active','harmoni-admin-admission'].flatMap(
                name => [...held, ...pending].filter(lock => lock.name === name).map(lock => names.get(lock.clientId))
            );
        }""")
        # The first waiter holds admission and also requests the active lock.
        assert sorted(set(order)) == ["0", "1", "2"], order
        a, b, c = [pages[int(i)] for i in dict.fromkeys(order)]
        await active(a)
        await booth.waiting(b)
        await booth.waiting(c)
        await a.close()
        await active(b)
        await booth.waiting(c)
        await b.close()
        await active(c)


async def lifecycle(browser: Browser) -> None:
    async with profile(browser) as (context, booth):
        a = await tab(context)
        await active(a)
        b = await tab(context)
        await booth.waiting(b)
        c = await tab(context)
        await booth.waiting(c)

        # A waiting document rejoins at the back, even if its tab is focused.
        await b.reload()
        await booth.waiting(b)
        await b.bring_to_front()
        await context.set_offline(True)
        await active(a)
        await booth.waiting(b)
        await context.set_offline(False)
        # Headless Chromium does not reliably freeze a visible renderer.
        # Exercise the page events directly, then crash a real renderer below.
        cdp = await context.new_cdp_session(a)
        await a.evaluate("document.dispatchEvent(new Event('freeze'))")
        await active(c)
        await booth.waiting(b)
        await a.evaluate("document.dispatchEvent(new Event('resume'))")
        await expect(a).to_have_title(BLOCKED)
        await b.close()
        await c.goto("about:blank")
        await active(a)
        await c.go_back()
        await booth.waiting(c)

        # Lose A's renderer mid-refresh, without a pagehide or cleanup
        # promise. C must re-check credentials and reopen the existing service.
        booth.starts = 1
        await a.evaluate("localStorage.setItem('admin_refresh_token', 'fixture')")
        await a.route("**/api/admin/refresh", lambda route: None, times=1)
        async with a.expect_request("**/api/admin/refresh"):
            await a.reload()
        await booth.waiting(c)
        async with a.expect_event("crash"):
            crash = asyncio.create_task(cdp.send("Page.crash"))
        await a.close()
        await asyncio.gather(crash, return_exceptions=True)
        await active(c, live=True)
        assert booth.starts == 1
        assert booth.requests[c].count("/api/admin/refresh") == 1


async def loading(browser: Browser) -> None:
    async with profile(browser) as (context, booth):
        a = await tab(context)
        await active(a)
        b = await tab(context)
        await booth.waiting(b)

        async def slow(route: Route) -> None:
            # Delay beyond the entire reload grace period. Neither the time
            # before navigation commits nor the Vite download should count.
            await asyncio.sleep(1.7)
            await booth.serve(route)

        for pattern in (ORIGIN, "**/assets/index-*.js"):
            await a.route(pattern, slow, times=1)
            await a.reload()
            await active(a, reloaded=True)
            await booth.waiting(b)

        await a.route("**/assets/index-*.js", lambda route: route.abort(), times=1)
        await a.reload()
        await expect(a.get_by_role("button", name="Reload Admin")).to_be_visible()
        await active(b)
        await a.reload()
        await booth.waiting(a)

        # Lose the returning document before its bootstrap can run. A new
        # entrant can't skip A, nor can the delayed owner displace it.
        gate = asyncio.Event()

        async def delayed_html(route: Route) -> None:
            html = (DIST / "index.html").read_text(encoding="utf-8")
            html = html.replace("<head>", '<head><script src="/hold.js"></script>')
            await route.fulfill(body=html, content_type="text/html")

        async def hold(route: Route) -> None:
            await gate.wait()
            await route.fulfill(body="", content_type="application/javascript")

        await b.route(ORIGIN, delayed_html, times=1)
        await b.route("**/hold.js", hold)
        await b.reload(wait_until="commit")
        c = await tab(context)
        await active(a)
        gate.set()
        await booth.waiting(b)
        await booth.waiting(c)
        await a.close()
        await active(c)
        await booth.waiting(b)


async def rehearsal(browser: Browser) -> None:
    async with profile(browser) as (context, booth):
        starts = 0

        def serve_rehearsal(socket: WebSocketRoute) -> None:
            def on_message(raw: str) -> None:
                nonlocal starts
                if not json.loads(raw).get("meter_only"):
                    starts += 1
                    socket.send('{"type":"status","caption_state":"live"}')

            socket.on_message(on_message)

        await context.route_web_socket("**/ws/admin/rehearsal", serve_rehearsal)
        a = await tab(context, "?desk=rehearsal")
        await a.get_by_label("Admin password").fill("fixture")
        await a.get_by_role("button", name="Sign in").click()
        await a.get_by_role("button", name="Start rehearsal").click()
        await expect(a.get_by_text("Rehearsal running", exact=True)).to_be_visible()
        async with a.expect_popup() as popup:
            await a.evaluate("window.open(location.href); void 0")
        b = await popup.value
        await booth.waiting(b)
        await a.reload()
        await expect(a.get_by_role("button", name="Start rehearsal")).to_be_enabled()
        await booth.waiting(b)
        await a.close()
        await expect(b.get_by_role("button", name="Start rehearsal")).to_be_enabled()
        assert starts == 1, "A private rehearsal must never auto-restart on reload or handover"


async def access(browser: Browser) -> None:
    async with profile(browser, touch=True) as (context, booth):
        a = await tab(context)
        await active(a)
        b = await tab(context)
        await booth.waiting(b)
        await expect(b.locator("kbd")).to_have_count(0)
        for scheme in ("light", "dark"):
            await b.emulate_media(color_scheme=scheme)
            await expect(b.locator("html")).to_have_css("color-scheme", scheme)
            assert await b.evaluate("document.documentElement.scrollWidth <= innerWidth")
        # Another origin or profile gets its own admission queue.
        local = await context.new_page()
        await local.goto(ORIGIN.replace("8047", "8048"))
        await active(local)
        async with profile(browser) as (other, _):
            await active(await tab(other))
        await a.evaluate("localStorage.setItem('admin_refresh_token', 'expired')")
        booth.expired = True
        await a.close()
        await expect(b.get_by_text("Admin session expired. Sign in again.")).to_be_visible()
        await active(b)
        assert booth.requests[b] == ["/api/admin/refresh"]


async def missing_storage(browser: Browser) -> None:
    for storage in ("sessionStorage", "localStorage"):
        deny = f"""Object.defineProperty(window, '{storage}', {{
            get() {{throw new DOMException('disabled', 'SecurityError')}}
        }});"""
        async with profile(browser, deny) as (context, booth):
            a = await tab(context)
            await active(a)
            b = await tab(context)
            await booth.waiting(b)
            await a.reload()
            await active(b)
            await booth.waiting(a)
            await b.close()
            await active(a)


async def compatibility(browser: Browser) -> None:
    no_locks = "Object.defineProperty(navigator, 'locks', {value: undefined});"
    denied = """Object.defineProperty(navigator, 'locks', {value: {
        request: () => Promise.reject(new DOMException('disabled', 'SecurityError'))
    }});"""
    no_channel = "window.BroadcastChannel = undefined;"
    for init in (no_locks, denied, no_channel):
        async with profile(browser, init) as (context, booth):
            a = await tab(context)
            await active(a)
            b = await tab(context)
            await booth.waiting(b)
            if init == no_channel:
                await a.reload()
                await active(a, reloaded=True)
                await booth.waiting(b)
            await a.close()
            await active(b)
    async with profile(browser, no_locks + no_channel) as (context, _):
        a = await tab(context)
        await active(a)
        await expect(a.get_by_text("Tab checks are limited. Keep one Admin tab open.")).to_be_visible()


async def main() -> None:
    if not (DIST / "index.html").is_file():
        raise RuntimeError("Build the Admin bundle first with npm run build in admin.")
    async with async_playwright() as playwright:
        browser = await playwright.chromium.launch(executable_path=os.getenv("CHROMIUM_PATH"))
        try:
            cases = (simultaneous, refresh_and_handover, lifecycle, loading,
                     rehearsal, access, missing_storage, compatibility)
            for case in cases:
                await case(browser)
                print(f"Passed Admin tabs: {case.__name__}", flush=True)
        finally:
            await browser.close()


if __name__ == "__main__":
    asyncio.run(main())
