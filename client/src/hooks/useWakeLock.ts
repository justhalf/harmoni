import { useCallback, useEffect, useRef } from 'react';

// WAKE LOCK HOOK (Lesson #10):
// Keeps the screen on during live translation sessions. The Wake Lock API
// requires HTTPS and a user gesture. On non-HTTPS, it gracefully degrades.
// The hook also re-requests the lock when the tab becomes visible again,
// because browsers release wake locks when the tab is hidden.
export default function useWakeLock() {
    const lock = useRef<WakeLockSentinel | null>(null);
    const wanted = useRef(false);
    const requesting = useRef(false);

    const requestWakeLock = useCallback(async () => {
        wanted.current = true;
        if (!navigator.wakeLock || requesting.current || (lock.current && !lock.current.released)) return;
        requesting.current = true;
        try {
            const nextLock = await navigator.wakeLock.request('screen');
            if (wanted.current) {
                lock.current = nextLock;
            } else {
                await nextLock.release();
            }
        } catch {
            // The browser may require a fresh user interaction before granting a lock.
        } finally {
            requesting.current = false;
        }
    }, []);

    const releaseWakeLock = useCallback(() => {
        wanted.current = false;
        if (lock.current && !lock.current.released) void lock.current.release();
        lock.current = null;
    }, []);

    useEffect(() => {
        const handleVisibilityChange = () => {
            if (wanted.current && document.visibilityState === 'visible') void requestWakeLock();
        };
        document.addEventListener('visibilitychange', handleVisibilityChange);
        return () => {
            document.removeEventListener('visibilitychange', handleVisibilityChange);
            releaseWakeLock();
        };
    }, [requestWakeLock, releaseWakeLock]);

    return { requestWakeLock, releaseWakeLock };
}
