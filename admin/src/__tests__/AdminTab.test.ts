import { afterEach, describe, expect, it, vi } from 'vitest';
import { reservation } from '../adminTab';

describe('Admin reload reservation', () => {
    afterEach(() => {
        vi.useRealTimers();
        vi.restoreAllMocks();
        localStorage.clear();
    });

    it('uses only the remaining time and expires without an owner heartbeat', () => {
        vi.useFakeTimers();
        localStorage.setItem('harmoni-admin-return', JSON.stringify({ id: 'owner', issued: Date.now() }));
        vi.advanceTimersByTime(1100);
        expect(reservation()).toEqual({ id: 'owner', remaining: 100 });
        vi.advanceTimersByTime(100);
        expect(reservation()).toBeUndefined();
    });

    it('does not reserve a place for malformed, stale or future markers', () => {
        for (const marker of ['{', 'null', '{}', '{"id":"old","issued":1000}', '{"id":"bad","issued":"1"}',
            JSON.stringify({ id: 'future', issued: Date.now() + 5000 })]) {
            localStorage.setItem('harmoni-admin-return', marker);
            expect(reservation()).toBeUndefined();
        }
    });

    it('ignores unavailable storage and allows ordinary browser ordering', () => {
        vi.spyOn(Storage.prototype, 'getItem').mockImplementation(() => { throw new DOMException('Denied', 'SecurityError'); });
        expect(reservation()).toBeUndefined();
    });
});
