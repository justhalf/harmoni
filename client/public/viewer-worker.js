const shellCache = 'harmoni-viewer-shell-v2';
const root = new URL('./', self.registration.scope);
const staticAsset = url => url.origin === root.origin &&
    url.pathname.startsWith(`${root.pathname}assets/`) &&
    /^[\w.-]+$/.test(url.pathname.slice(root.pathname.length + 'assets/'.length));

self.addEventListener('install', event => {
    event.waitUntil((async () => {
        const response = await fetch(root, { cache: 'reload' });
        if (!response.ok) return;
        const markup = await response.clone().text();
        const assets = [...markup.matchAll(/(?:src|href)="([^"]+)"/g)]
            .map(([, path]) => new URL(path, root))
            .filter(staticAsset);
        const cache = await caches.open(shellCache);
        await cache.addAll(assets.map(url => url.href));
        await cache.put(root.href, response);
    })());
});

self.addEventListener('activate', event => {
    event.waitUntil(self.clients.claim());
});

self.addEventListener('fetch', event => {
    const request = event.request;
    if (request.method !== 'GET') return;
    const url = new URL(request.url);
    if (request.mode === 'navigate' && url.origin === root.origin && url.pathname === root.pathname) {
        // Only the static entry is retained. Session data and APIs always bypass the worker.
        event.respondWith((async () => {
            const cache = await caches.open(shellCache);
            try {
                const response = await fetch(request);
                if (response.ok) await cache.put(root.href, response.clone());
                return response;
            } catch {
                return (await cache.match(root.href)) ?? Response.error();
            }
        })());
    } else if (staticAsset(url)) {
        event.respondWith((async () => {
            const cache = await caches.open(shellCache);
            const saved = await cache.match(request);
            if (saved) return saved;
            const response = await fetch(request);
            if (response.ok) await cache.put(request, response.clone());
            return response;
        })());
    }
});
