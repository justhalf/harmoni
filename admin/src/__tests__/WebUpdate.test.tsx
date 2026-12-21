import { act, cleanup, fireEvent, render, screen } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { watchWebUpdate } from '../../../shared/web-update';
import AdminApp from '../AdminApp';

const loaded = '/assets/index-loaded.js';
const changed = '/assets/index-published.js';
const metadata = (asset: string, role = 'admin') => Response.json({ role, asset });

describe('Live web releases', () => {
    let script: HTMLScriptElement;
    const requests = vi.fn();
    let stop: (() => void) | undefined;

    beforeEach(() => {
        vi.useFakeTimers();
        requests.mockReset();
        vi.stubGlobal('fetch', requests);
        localStorage.clear();
        script = document.createElement('script');
        script.type = 'module';
        script.src = loaded;
        document.head.append(script);
    });

    afterEach(() => {
        stop?.();
        cleanup();
        script.remove();
        document.querySelector('meta[name="harmoni-page-hash"]')?.remove();
        vi.restoreAllMocks();
        vi.unstubAllGlobals();
        vi.useRealTimers();
    });

    it('keeps draft text and focus, and remembers dismissal for the same asset', async () => {
        requests.mockResolvedValueOnce(metadata(loaded))
            .mockResolvedValueOnce(metadata(changed))
            .mockResolvedValueOnce(metadata(changed));
        render(<AdminApp />);
        const input = screen.getByPlaceholderText(/admin password/i);
        input.focus();
        fireEvent.change(input, { target: { value: 'unsubmitted' } });
        await act(() => vi.advanceTimersByTimeAsync(60_000));
        expect(screen.getByText(/Dashboard updated/)).toBeVisible();
        expect(input).toHaveValue('unsubmitted');
        expect(input).toHaveFocus();
        const confirm = vi.spyOn(window, 'confirm').mockReturnValue(false);
        const refresh = screen.getByRole('button', { name: 'Refresh now' });
        expect(refresh).toBeVisible();
        fireEvent.click(refresh);
        expect(confirm).toHaveBeenCalledWith(expect.stringContaining('Unsaved changes'));
        expect(input).toHaveValue('unsubmitted');
        expect(refresh).toBeVisible();
        fireEvent.click(screen.getByRole('button', { name: 'Dismiss' }));
        expect(refresh).not.toBeInTheDocument();
        await act(() => vi.advanceTimersByTimeAsync(60_000));
        expect(screen.queryByText(/Dashboard updated/)).not.toBeInTheDocument();
        expect(input).toHaveValue('unsubmitted');
        expect(requests).toHaveBeenCalledTimes(3);
        for (const [path, options] of requests.mock.calls) {
            expect(path).toBe('/harmoni-build.json');
            expect(options).toMatchObject({ cache: 'no-store', redirect: 'error', referrerPolicy: 'no-referrer' });
        }
    });

    it('tracks CSS-only updates and dismissal per page even when the script URL stays the same', async () => {
        const meta = document.createElement('meta');
        meta.name = 'harmoni-page-hash';
        meta.content = 'a'.repeat(64);
        document.head.append(meta);
        const page = (hash: string, role = 'admin') => Response.json({ role, asset: loaded, page_hash: hash.repeat(64) });
        requests.mockResolvedValueOnce(page('a'))
            .mockResolvedValueOnce(page('b', 'viewer'))
            .mockResolvedValueOnce(page('z'))
            .mockResolvedValueOnce(page('b'))
            .mockResolvedValueOnce(page('b'))
            .mockResolvedValueOnce(page('c'))
            .mockResolvedValueOnce(page('a'));
        render(<AdminApp />);
        await act(() => vi.advanceTimersByTimeAsync(120_000));
        expect(screen.queryByText(/Dashboard updated/)).not.toBeInTheDocument();
        await act(() => vi.advanceTimersByTimeAsync(60_000));
        fireEvent.click(screen.getByRole('button', { name: 'Dismiss' }));
        await act(() => vi.advanceTimersByTimeAsync(60_000));
        expect(screen.queryByText(/Dashboard updated/)).not.toBeInTheDocument();
        await act(() => vi.advanceTimersByTimeAsync(60_000));
        expect(screen.getByText(/Dashboard updated/)).toBeVisible();
        await act(() => vi.advanceTimersByTimeAsync(60_000));
        expect(screen.queryByText(/Dashboard updated/)).not.toBeInTheDocument();
    });

    it('ignores access challenges, transient errors and incorrect roles, then reflects an update and rollback', async () => {
        requests.mockResolvedValueOnce(new Response('<html>Check access</html>'))
            .mockRejectedValueOnce(new TypeError('offline'))
            .mockResolvedValueOnce(metadata(changed, 'viewer'))
            .mockResolvedValueOnce(metadata('https://example.invalid/index.js'))
            .mockResolvedValueOnce(metadata(changed, 'verifier'))
            .mockResolvedValueOnce(metadata(loaded, 'verifier'));
        const notify = vi.fn();
        stop = watchWebUpdate('verifier', notify);
        await vi.advanceTimersByTimeAsync(180_000);
        expect(notify).not.toHaveBeenCalled();
        await vi.advanceTimersByTimeAsync(120_000);
        expect(notify.mock.calls).toEqual([[true], [false]]);
    });

    it('checks on return to a hidden tab and cancels pending work when unmounted', async () => {
        const hidden = vi.spyOn(document, 'hidden', 'get').mockReturnValue(true);
        requests.mockReturnValue(new Promise(() => {}));
        stop = watchWebUpdate('viewer', vi.fn());
        await vi.advanceTimersByTimeAsync(120_000);
        expect(requests).not.toHaveBeenCalled();
        hidden.mockReturnValue(false);
        document.dispatchEvent(new Event('visibilitychange'));
        document.dispatchEvent(new Event('visibilitychange'));
        expect(requests).toHaveBeenCalledTimes(1);
        stop?.();
        expect(requests.mock.calls[0][1].signal.aborted).toBe(true);
        await vi.advanceTimersByTimeAsync(120_000);
        expect(requests).toHaveBeenCalledTimes(1);
    });

    it('skips development modules and stops polling when no metadata is available', async () => {
        script.src = '/src/main.tsx';
        stop = watchWebUpdate('admin', vi.fn());
        expect(requests).not.toHaveBeenCalled();
        script.src = loaded;
        requests.mockResolvedValueOnce(new Response('', { status: 404 }));
        stop = watchWebUpdate('admin', vi.fn());
        await vi.advanceTimersByTimeAsync(120_000);
        expect(requests).toHaveBeenCalledTimes(1);
    });
});
