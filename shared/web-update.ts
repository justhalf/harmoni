type Site = 'admin' | 'viewer' | 'verifier';

// Only the operator's explicit action may navigate a live tab.
export function refreshCurrentTab(unsaved = false) {
    if (unsaved && !window.confirm('Refresh this page? Unsaved changes may be lost.')) return;
    window.location.reload();
}

const modulePath = /^\/assets\/index-[\w-]+\.js$/;
const pageHash = /^[a-f0-9]{64}$/;

// Match this tab's loaded entry point, even when opened from the offline cache.
// A release that only changed one site should not disturb either of the others.
export function watchWebUpdate(site: Site, notify: (available: boolean) => void) {
    const loaded = Array.from(document.scripts)
        .find(script => script.type === 'module' && modulePath.test(script.getAttribute('src') ?? ''))
        ?.getAttribute('src');
    if (!loaded) return;

    // A stylesheet or HTML-only release can keep the same script URL.
    const meta = document.querySelector<HTMLMetaElement>('meta[name="harmoni-page-hash"]')?.content;
    const loadedPage = meta && pageHash.test(meta) ? meta : undefined;
    let previous = loaded;
    let previousPage = loadedPage;
    let timer: number | undefined;
    let pending: AbortController | undefined;
    let stopped = false;

    function stop() {
        stopped = true;
        window.clearInterval(timer);
        pending?.abort();
        document.removeEventListener('visibilitychange', onVisibility);
    }

    async function check() {
        if (stopped || document.hidden || pending || !navigator.onLine) return;
        const request = new AbortController();
        pending = request;
        const deadline = window.setTimeout(() => request.abort(), 8000);
        try {
            const response = await fetch('/harmoni-build.json', {
                signal: request.signal, cache: 'no-store', redirect: 'error', referrerPolicy: 'no-referrer',
            });
            // Other deployments may serve a fallback page instead of build metadata.
            if (response.status === 404) { stop(); return; }
            if (!response.ok || !response.headers.get('content-type')?.includes('application/json')) return;
            const build = await response.json();
            if (request.signal.aborted || build?.role !== site || typeof build.asset !== 'string' ||
                !modulePath.test(build.asset)) return;
            const page = loadedPage && typeof build.page_hash === 'string' && pageHash.test(build.page_hash)
                ? build.page_hash : undefined;
            if (previous === build.asset && (!page || previousPage === page)) return;
            previous = build.asset;
            previousPage = page;
            notify(previous !== loaded || (page !== undefined && page !== loadedPage));
        } catch {
            // Offline use, timeouts and access challenges must not interrupt a session.
        } finally {
            window.clearTimeout(deadline);
            pending = undefined;
        }
    }

    function onVisibility() {
        if (!document.hidden) void check();
    }

    document.addEventListener('visibilitychange', onVisibility);
    timer = window.setInterval(check, 60_000);
    void check();
    return stop;
}
