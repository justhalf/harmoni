import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import AdminApp from '../AdminApp';

vi.mock('../components/AudioVisualizer', () => ({ default: () => null }));

class TestSocket {
    static readonly CONNECTING = 0;
    static readonly OPEN = 1;
    static readonly CLOSED = 3;
    static connections: TestSocket[] = [];

    readyState = TestSocket.CONNECTING;
    onopen: (() => void) | null = null;
    onmessage: ((event: MessageEvent) => void) | null = null;
    onclose: ((event: CloseEvent) => void) | null = null;
    send = vi.fn();
    close = vi.fn(() => this.finish());

    constructor(readonly url: string) {
        TestSocket.connections.push(this);
    }

    open() {
        this.readyState = TestSocket.OPEN;
        this.onopen?.();
    }

    deliver(payload: object) {
        this.onmessage?.(new MessageEvent('message', { data: JSON.stringify(payload) }));
    }

    finish(code = 1000) {
        this.readyState = TestSocket.CLOSED;
        this.onclose?.(new CloseEvent('close', { code }));
    }
}

const streamStatus = (captionState: 'live' | 'ended', startedAt = 1) => ({
    type: 'status',
    soniox_activated: captionState === 'live',
    soniox_connected: captionState === 'live',
    caption_state: captionState,
    session_started_at: startedAt,
});

describe('Private rehearsal', () => {
    const mockFetch = vi.fn();
    let production = false;

    beforeEach(() => {
        localStorage.clear();
        production = false;
        TestSocket.connections = [];
        vi.stubGlobal('WebSocket', TestSocket);
        vi.stubGlobal('fetch', mockFetch);
        mockFetch.mockImplementation(async (url: string) => {
            if (url === '/api/admin/service-status') return { ok: false, status: 404 };
            if (url.startsWith('/api/admin/samples/')) return { ok: false, status: 404 };

            const responses: Record<string, object> = {
                '/api/admin/login': { access_token: 'admin-first', refresh_token: 'refresh-only' },
                '/api/admin/refresh': { access_token: 'admin-renewed' },
                '/api/admin/token': { active_token: 'public-passphrase' },
                '/api/admin/audio-devices': {
                    audio_files: ['Reading.wav', 'Sermon.mp3'],
                    active_device_index: 'default',
                },
                '/health': { audio_live: true, soniox_activated: production, soniox_connected: production, caption_state: production ? 'live' : 'standby' },
            };
            if (!(url in responses)) throw new Error(`Unexpected request ${url}`);
            return { ok: true, json: async () => responses[url] };
        });
    });

    afterEach(() => {
        cleanup();
        vi.unstubAllGlobals();
        mockFetch.mockReset();
    });

    const login = async () => {
        render(<AdminApp />);
        const password = screen.getByLabelText('Admin password');
        fireEvent.change(password, { target: { value: 'test-password' } });
        fireEvent.submit(password.closest('form')!);
        await screen.findByRole('heading', { name: 'Caption preview' });
        await waitFor(() => expect(TestSocket.connections).toHaveLength(1));
        return TestSocket.connections[0];
    };

    const enterRehearsal = async () => {
        fireEvent.click(screen.getByRole('button', { name: 'More' }));
        fireEvent.click(screen.getByRole('button', { name: 'Private rehearsal' }));
        const preview = await screen.findByRole('region', { name: 'Rehearsal captions' });
        const start = await screen.findByRole('button', { name: 'Start rehearsal' });
        await waitFor(() => expect(start).toBeEnabled());
        return { preview, start };
    };

    it('uses refreshed admin access and keeps rehearsal captions out of the live preview and archive', async () => {
        const live = await login();
        act(() => {
            live.open();
            live.deliver(streamStatus('live'));
            live.deliver({ tokens: [{ text: 'Public broadcast', is_final: true, translation_status: 'translation' }] });
        });
        const savedLiveArchive = localStorage.getItem('harmoni-transcription-v1');
        expect(savedLiveArchive).toContain('Public broadcast');

        const { start } = await enterRehearsal();
        expect(TestSocket.connections).toHaveLength(1);
        expect(screen.getByRole('button', { name: 'Start session' })).toBeInTheDocument();
        fireEvent.change(screen.getByLabelText('Source'), { target: { value: 'file' } });
        fireEvent.change(screen.getByLabelText('Sample recording'), { target: { value: 'Sermon.mp3' } });
        fireEvent.click(start);
        await waitFor(() => expect(TestSocket.connections).toHaveLength(2));

        const rehearsal = TestSocket.connections[1];
        expect(new URL(rehearsal.url).pathname).toBe('/ws/admin/rehearsal');
        expect(new URL(rehearsal.url).search).toBe('');
        act(() => {
            rehearsal.open();
            rehearsal.deliver(streamStatus('live', 2));
            rehearsal.deliver({ tokens: [{ text: 'Practice only', is_final: true, translation_status: 'translation' }] });
        });
        expect(rehearsal.send).toHaveBeenCalledWith(JSON.stringify({ access_token: 'admin-renewed', source: { type: 'file', sample_id: 'Sermon.mp3' } }));
        const preview = screen.getByRole('region', { name: 'Rehearsal captions' });
        expect(within(preview).getByText('Practice only')).toBeVisible();
        expect(within(preview).queryByText('Public broadcast')).not.toBeInTheDocument();
        expect(localStorage.getItem('harmoni-transcription-v1')).toBe(savedLiveArchive);

        fireEvent.click(screen.getByRole('button', { name: 'End rehearsal' }));
        expect(rehearsal.send).toHaveBeenCalledWith(JSON.stringify({ type: 'stop' }));
        act(() => {
            rehearsal.deliver(streamStatus('ended', 2));
            rehearsal.finish();
        });
        expect(within(preview).getByRole('status')).toHaveTextContent('Rehearsal ended');
        fireEvent.click(screen.getByRole('button', { name: 'More' }));
        fireEvent.click(screen.getByRole('button', { name: 'Live service' }));
        expect(rehearsal.close).toHaveBeenCalled();
        expect(live.close).not.toHaveBeenCalled();
        expect(screen.getByText('Public broadcast')).toBeVisible();
        expect(screen.queryByText('Practice only')).not.toBeInTheDocument();
        expect(mockFetch.mock.calls.some(([url]) => url === '/api/admin/session/toggle' || url === '/api/admin/audio-device')).toBe(false);
    });

    it('allows a deliberate retry after a server error and closes an active rehearsal on exit', async () => {
        await login();
        const { start } = await enterRehearsal();
        fireEvent.click(start);
        await waitFor(() => expect(TestSocket.connections).toHaveLength(2));
        const rejected = TestSocket.connections[1];
        act(() => {
            rejected.open();
            rejected.deliver({ type: 'error', detail: 'A rehearsal is already running.' });
            rejected.finish();
        });
        expect(screen.getByRole('alert')).toHaveTextContent('A rehearsal is already running.');
        expect(TestSocket.connections).toHaveLength(2);

        fireEvent.click(screen.getByRole('button', { name: 'Start rehearsal' }));
        await waitFor(() => expect(TestSocket.connections).toHaveLength(3));
        const active = TestSocket.connections[2];
        act(() => active.open());
        expect(active.send).toHaveBeenCalledWith(JSON.stringify({ access_token: 'admin-renewed', source: { type: 'mixer' } }));
        fireEvent.click(screen.getByRole('button', { name: 'More' }));
        fireEvent.click(screen.getByRole('button', { name: 'Live service' }));
        expect(active.close).toHaveBeenCalledOnce();
        expect(TestSocket.connections).toHaveLength(3);
    });

    it('refuses to start a private run when production is already active', async () => {
        production = true;
        await login();
        await screen.findByRole('button', { name: 'End session' });
        fireEvent.click(screen.getByRole('button', { name: 'More' }));
        fireEvent.click(screen.getByRole('button', { name: 'Private rehearsal' }));

        const start = screen.getByRole('button', { name: 'Start rehearsal' });
        expect(start).toBeDisabled();
        expect(screen.getByText('Current service is live. End the live session before starting a rehearsal.')).toBeVisible();
        expect(TestSocket.connections).toHaveLength(1);
    });
});
