// This file is compiled into the first HTML response. It must be self-contained:
// downloading React (or even a stylesheet) cannot be part of the return deadline.
const ACTIVE = 'harmoni-admin-active';
const ADMISSION = 'harmoni-admin-admission';
const RETURN = 'harmoni-admin-return';
const WINDOW_MS = 1200;

type State = 'checking' | 'waiting' | 'active' | 'embedded' | 'failed';
interface AdminTab {
    state: State;
    limited: boolean;
    signal: AbortSignal;
    failed: () => void;
    check: () => void;
    connect: (render: () => void) => void;
}

declare global {
    interface Window { harmoniAdminTab: AdminTab }
}

function nonce() {
    return crypto.randomUUID?.() ?? Array.from(crypto.getRandomValues(new Uint32Array(4))).join('-');
}

function entryKey() {
    return (window as Window & { navigation?: { currentEntry?: { key: string } } }).navigation?.currentEntry?.key;
}

function reserveReturn() {
    try {
        const id = nonce();
        sessionStorage.setItem(RETURN, JSON.stringify({ id, entry: entryKey() }));
        localStorage.setItem(RETURN, JSON.stringify({ id, issued: Date.now() }));
    } catch { /* Without proof, the reloaded tab joins the ordinary queue. */ }
}

export function reservation() {
    try {
        const value = JSON.parse(localStorage.getItem(RETURN) ?? 'null');
        if (!value?.id || typeof value.id !== 'string' || !Number.isFinite(value.issued)) return;
        const age = Date.now() - value.issued;
        if (age >= 0 && age < WINDOW_MS) return { id: value.id as string, remaining: WINDOW_MS - age };
    } catch { /* Storage can be unavailable. */ }
}

function reloadProof() {
    try {
        const proof = JSON.parse(sessionStorage.getItem(RETURN) ?? 'null');
        sessionStorage.removeItem(RETURN);
        const navigation = performance.getEntriesByType('navigation')[0] as PerformanceNavigationTiming | undefined;
        if (navigation?.type === 'reload' && (!proof?.entry || proof.entry === entryKey())) return proof?.id;
    } catch { /* A copied tab or missing navigation data confers no priority. */ }
}

// One attempt per document lifetime. pagehide/freeze aborts queued requests and
// resolves the owner's promise only after its application has been torn down.
async function queue(locks: LockManager, signal: AbortSignal, proof: string | undefined, own: () => void) {
    const released = new Promise<void>(resolve => signal.addEventListener('abort', () => resolve(), { once: true }));
    const marker = reservation();
    if (marker && marker.id === proof) {
        const until = performance.now() + marker.remaining;
        const claim = new AbortController();
        const cancel = () => claim.abort();
        signal.addEventListener('abort', cancel, { once: true });
        const timer = window.setTimeout(cancel, marker.remaining);
        try {
            await locks.request(ACTIVE, { signal: claim.signal }, () => {
                if (signal.aborted || claim.signal.aborted || performance.now() >= until || reservation()?.id !== proof) return;
                try { localStorage.removeItem(RETURN); } catch { return; }
                clearTimeout(timer);
                own();
                return released;
            });
        } catch (error) {
            if (!claim.signal.aborted) throw error;
        } finally {
            clearTimeout(timer);
            signal.removeEventListener('abort', cancel);
        }
    }
    if (signal.aborted) return;

    // Keep the head waiter ahead of later arrivals even when it needs to
    // yield ACTIVE for a reload. The owner itself never holds ADMISSION.
    let admitNext!: () => void;
    const admitted = new Promise<void>(resolve => { admitNext = resolve; });
    async function waitForTurn() {
        let waitedFor: string | undefined;
        while (!signal.aborted) {
            const pause = await locks.request(ACTIVE, { signal }, () => {
                if (signal.aborted) return;
                const pending = reservation();
                if (pending && pending.id !== waitedFor) return pending;
                admitNext();
                own();
                return released;
            });
            if (!pause) return;
            waitedFor = pause.id;
            // A monotonic one-shot wait bounds even a backwards clock change.
            await Promise.race([released, new Promise(resolve => setTimeout(resolve, pause.remaining))]);
        }
    }
    await locks.request(ADMISSION, { signal }, () => {
        if (signal.aborted) return;
        return Promise.race([admitted, waitForTurn()]);
    });
}

export function startAdminTab() {
    let render: (() => void) | undefined;
    let lifetime: AbortController | undefined;
    let watchdog: number | undefined;
    const tab: AdminTab = {
        state: 'checking', limited: false, signal: new AbortController().signal, failed, check: () => {},
        connect(listener) {
            if (tab.state === 'failed') return;
            render = listener;
            clearTimeout(watchdog);
            render();
        },
    };
    window.harmoniAdminTab = tab;

    function show(state: State) {
        if (state === tab.state) return;
        tab.state = state;
        document.title = state === 'waiting' ? 'Already open | Harmoni Admin' : 'Admin Dashboard | GPBB Harmoni';
        render?.();
    }

    function leave(reserve = false) {
        if (!lifetime) return;
        if (reserve && tab.state === 'active') reserveReturn();
        // Abort also closes the channel, cancels fetches and releases the lock.
        // Promise callbacks run after the synchronous unmount below.
        lifetime.abort();
        lifetime = undefined;
        tab.check = () => {};
        show('checking');
    }

    function failed() {
        if (tab.state === 'failed') return;
        clearTimeout(watchdog);
        leave();
        tab.state = 'failed';
        const explain = () => {
            const root = document.getElementById('root');
            if (!root) return;
            const reload = document.createElement('button');
            reload.type = 'button';
            reload.textContent = 'Reload Admin';
            reload.onclick = () => location.reload();
            root.replaceChildren('Admin could not load. Check your connection. ', reload);
        };
        if (document.body) explain();
        else document.addEventListener('DOMContentLoaded', explain, { once: true });
    }
    window.addEventListener('error', event => {
        if (!render && event.target instanceof HTMLScriptElement && event.target.type === 'module') failed();
    }, true);

    function join(proof?: string) {
        if (('prerendering' in document && document.prerendering) || lifetime || tab.state === 'failed' || tab.state === 'embedded') return;
        if (!render) watchdog = window.setTimeout(failed, 25_000);
        lifetime = new AbortController();
        const signal = tab.signal = lifetime.signal;
        let channel: BroadcastChannel | undefined;
        let locks: LockManager | undefined;
        try {
            if (typeof navigator.locks?.request === 'function') locks = navigator.locks;
        } catch { /* Browser policy */ }
        try { channel = new BroadcastChannel('harmoni-admin-presence'); } catch { /* Optional */ }
        let timer: number | undefined;
        let request = '';
        let sentAt = 0;
        let missed = 0;
        let pending = false;

        const own = () => {
            if (signal.aborted) return;
            clearTimeout(timer);
            tab.limited = !locks;
            show('active');
        };
        const send = (message: { ask: string } | { reply: string }) => {
            try { channel?.postMessage(message); } catch { channel?.close(); channel = undefined; }
        };
        if (channel) channel.onmessage = ({ data }) => {
            if (signal.aborted) return;
            if (tab.state === 'active' && typeof data?.ask === 'string') send({ reply: data.ask });
            else if (tab.state !== 'active' && request && data?.reply === request) {
                missed = 0;
                request = '';
                show('waiting');
            }
        };

        function check() {
            if (signal.aborted || tab.state === 'active') return;
            clearTimeout(timer);
            // A throttled timer or repeated clicks count as at most one
            // missed probe. Give a responsive owner time to answer each one.
            if (!locks && request && performance.now() - sentAt >= 300) missed++;
            request = nonce();
            sentAt = performance.now();
            send({ ask: request });
            if (!locks) {
                // Presence alone is best effort. Old messages cannot hold a
                // successor indefinitely. Never enter this path for a busy lock.
                if (!channel || missed >= 4) return own();
                timer = window.setTimeout(check, 350);
                return;
            }
            if (!pending && locks.query) {
                pending = true;
                void locks.query().then(result => {
                    if (!signal.aborted && tab.state !== 'active' && result.held?.some(lock => lock.name === ACTIVE)) {
                        show('waiting');
                    }
                }).catch(() => {}).finally(() => { pending = false; });
            }
            if (tab.state !== 'waiting') timer = window.setTimeout(check, 400);
        }

        tab.check = check;
        signal.addEventListener('abort', () => {
            clearTimeout(timer);
            channel?.close();
            clearTimeout(watchdog);
        }, { once: true });
        if (locks) {
            void queue(locks, signal, proof, own).catch(error => {
                if (signal.aborted) return;
                if (error.name !== 'SecurityError' && error.name !== 'NotAllowedError') return failed();
                locks = undefined;
                request = '';
                check();
            });
            // Avoid observing our own freshly granted lock before its callback.
            timer = window.setTimeout(check, proof ? WINDOW_MS : 100);
        } else check();
    }
    if (window.top !== window) return show('embedded');
    const start = () => join(reloadProof());
    if ('prerendering' in document && document.prerendering) {
        document.addEventListener('prerenderingchange', start, { once: true });
    } else start();
    window.addEventListener('pagehide', event => leave(!event.persisted));
    document.addEventListener('freeze', () => leave());
    document.addEventListener('resume', () => join());
    window.addEventListener('pageshow', event => { if (event.persisted) join(); });
    document.addEventListener('visibilitychange', () => { if (!document.hidden) tab.check(); });
}
