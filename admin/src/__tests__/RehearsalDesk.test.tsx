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
        window.history.replaceState(null, '', '/');
        localStorage.clear();
        production = false;
        TestSocket.connections = [];
        vi.stubGlobal('WebSocket', TestSocket);
        vi.stubGlobal('fetch', mockFetch);
        mockFetch.mockImplementation(async (url: string) => {
            if (url.startsWith('/api/admin/samples/')) return { ok: false, status: 404 };

            const responses: Record<string, object> = {
                '/api/admin/login': { access_token: 'admin-first', refresh_token: 'refresh-only' },
                '/api/admin/refresh': { access_token: 'admin-renewed' },
                '/api/admin/token': { active_token: 'public-passphrase' },
                '/api/admin/audio-devices': {
                    audio_files: ['Reading.wav', 'Sermon.mp3'],
                    active_device_index: 'default',
                },
                '/api/admin/service-status': {
                    run_id: 'run', sequence: 1,
                    service: production ? { service_id: 'ku1', name: 'KU1', state: 'live' } : null,
                    captions: { caption_state: production ? 'live' : 'standby' },
                },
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
        await act(async () => { fireEvent.submit(password.closest('form')!); });
        // The caption socket mounts only after the initial service status resolves.
        await waitFor(() => expect(TestSocket.connections).toHaveLength(1));
        expect(screen.getByText('Caption preview', { selector: 'h2' })).toHaveRole('heading');
        return TestSocket.connections[0];
    };

    const button = (label: string) => screen.getByText(label, { selector: 'button' });

    const openServiceMenu = (desk: 'Live service' | 'Private rehearsal') => {
        fireEvent.click(button('More'));
        const group = screen.getByLabelText('Service', { selector: '[role="group"]' });
        const item = within(group).getByText(desk).closest('button')!;
        expect(item).toHaveRole('button');
        return item;
    };

    const enterRehearsal = async () => {
        fireEvent.click(openServiceMenu('Private rehearsal'));
        const preview = await screen.findByLabelText('Rehearsal captions', { selector: 'section' });
        expect(preview).toHaveRole('region');
        const start = button('Start rehearsal');
        const source = screen.getByLabelText('Source');
        expect(source).toHaveDisplayValue('Same as Live');
        expect(source).toHaveValue('mixer');
        await waitFor(() => expect(start).toBeEnabled());
        return { start };
    };

    const returnToLive = async () => {
        fireEvent.click(openServiceMenu('Live service'));
        expect(await screen.findByText('public-passphrase')).toBeVisible();
    };

    it('uses refreshed admin access and keeps rehearsal captions out of the live preview and archive', async () => {
        const live = await login();
        await act(async () => {
            live.open();
            live.deliver(streamStatus('live'));
            live.deliver({ tokens: [{ text: 'Public broadcast', is_final: true, translation_status: 'translation' }] });
        });
        const savedLiveArchive = localStorage.getItem('harmoni-transcription-v1');
        expect(savedLiveArchive).toContain('Public broadcast');

        const { start } = await enterRehearsal();
        expect(TestSocket.connections).toHaveLength(2);
        expect(button('Start session')).toBeInTheDocument();
        fireEvent.change(screen.getByLabelText('Source'), { target: { value: 'file' } });
        fireEvent.change(screen.getByLabelText('Sample recording'), { target: { value: 'Sermon.mp3' } });
        const meter = TestSocket.connections[TestSocket.connections.length - 1];
        await act(async () => { fireEvent.click(start); });
        expect(meter.close).toHaveBeenCalledOnce();
        await waitFor(() => expect(TestSocket.connections).toHaveLength(5));

        const rehearsal = TestSocket.connections[4];
        expect(new URL(rehearsal.url).pathname).toBe('/ws/admin/rehearsal');
        expect(new URL(rehearsal.url).search).toBe('');
        act(() => {
            rehearsal.open();
            rehearsal.deliver(streamStatus('live', 2));
            rehearsal.deliver({ tokens: [{ text: 'Practice only', is_final: true, translation_status: 'translation' }] });
        });
        expect(rehearsal.send).toHaveBeenCalledWith(JSON.stringify({ access_token: 'admin-renewed', source: { type: 'file', sample_id: 'Sermon.mp3' } }));
        // Starting a run replaces the preview, so query the new labelled section.
        const preview = screen.getByLabelText('Rehearsal captions', { selector: 'section' });
        expect(preview).toHaveRole('region');
        expect(within(preview).getByText('Practice only')).toBeVisible();
        expect(within(preview).queryByText('Public broadcast')).not.toBeInTheDocument();
        expect(localStorage.getItem('harmoni-transcription-v1')).toBe(savedLiveArchive);
        const workspace = screen.getByText('Private rehearsal', { selector: 'h1' }).closest('[data-in-session]');
        expect(workspace).toHaveAttribute('data-in-session', 'true');
        const activeDesk = openServiceMenu('Private rehearsal');
        expect(activeDesk).toHaveAccessibleName(/Private rehearsal/);
        expect(activeDesk).toHaveAttribute('data-in-session', 'true');
        expect(activeDesk).toHaveAttribute('aria-current', 'page');
        fireEvent.click(button('More'));

        fireEvent.click(button('End rehearsal'));
        expect(workspace).toHaveAttribute('data-in-session', 'true');
        expect(rehearsal.send).toHaveBeenCalledWith(JSON.stringify({ type: 'stop' }));
        act(() => {
            rehearsal.deliver(streamStatus('ended', 2));
            rehearsal.finish();
        });
        expect(within(preview).getByText('Rehearsal ended')).toHaveRole('status');
        expect(workspace).toHaveAttribute('data-in-session', 'false');
        await returnToLive();
        expect(rehearsal.close).toHaveBeenCalled();
        expect(live.close).not.toHaveBeenCalled();
        expect(screen.getByText('Public broadcast')).toBeVisible();
        expect(screen.queryByText('Practice only')).not.toBeInTheDocument();
        expect(mockFetch.mock.calls.some(([url]) => url === '/api/admin/session/toggle' || url === '/api/admin/audio-device')).toBe(false);
    });

    it.each([
        'The booth is finishing.',
        'The booth is changing state. Try again shortly.',
        undefined,
    ])('preserves the booth reason on a 1008 close and handles a bare rejection (%s)', async detail => {
        await login();
        const { start } = await enterRehearsal();
        fireEvent.click(start);
        await waitFor(() => expect(TestSocket.connections).toHaveLength(3));
        const rejected = TestSocket.connections[2];
        act(() => {
            rejected.open();
            if (detail) rejected.deliver({ type: 'error', detail });
            rejected.finish(1008);
        });
        expect(screen.getByRole('alert')).toHaveTextContent(detail ?? 'Rehearsal access expired.');
        expect(button('Start rehearsal')).toBeEnabled();
    });

    it('allows a deliberate retry after a server error and closes an active rehearsal on exit', async () => {
        await login();
        const { start } = await enterRehearsal();
        fireEvent.click(start);
        await waitFor(() => expect(TestSocket.connections).toHaveLength(3));
        const rejected = TestSocket.connections[2];
        act(() => {
            rejected.open();
            rejected.deliver({ type: 'error', detail: 'A rehearsal is already running.' });
            rejected.finish();
        });
        expect(screen.getByRole('alert')).toHaveTextContent('A rehearsal is already running.');
        expect(TestSocket.connections).toHaveLength(4);

        fireEvent.click(button('Start rehearsal'));
        await waitFor(() => expect(TestSocket.connections).toHaveLength(5));
        const active = TestSocket.connections[4];
        act(() => active.open());
        expect(active.send).toHaveBeenCalledWith(JSON.stringify({ access_token: 'admin-renewed', source: { type: 'mixer' } }));
        await returnToLive();
        expect(active.close).toHaveBeenCalledOnce();
        expect(TestSocket.connections).toHaveLength(5);
    });

    it('meters the selected input before Start and drops old readings when the source changes', async () => {
        await login();
        const { start } = await enterRehearsal();
        const microphone = TestSocket.connections[1];
        const level = screen.getByRole('meter', { name: 'Private audio input level' }) as HTMLMeterElement;
        act(() => {
            microphone.open();
            microphone.deliver({ type: 'meter', level: 0, signal: 'quiet' });
        });
        expect(microphone.send).toHaveBeenCalledWith(JSON.stringify({
            access_token: 'admin-first', source: { type: 'mixer' }, meter_only: true,
        }));
        expect(screen.getByText('No signal')).toBeVisible();
        act(() => microphone.deliver({ type: 'meter', level: 0.44, signal: 'moving' }));
        expect(level.value).toBe(0.44);
        expect(start).toBeEnabled();
        expect(screen.getByText('Signal moving')).toBeVisible();

        fireEvent.change(screen.getByLabelText('Source'), { target: { value: 'file' } });
        expect(microphone.close).toHaveBeenCalledOnce();
        act(() => microphone.deliver({ type: 'meter', level: 0.98, signal: 'moving' }));
        expect(level.value).toBe(0);

        const file = TestSocket.connections[2];
        act(() => {
            file.open();
            file.deliver({ type: 'meter', level: 0.21, signal: 'moving' });
        });
        expect(file.send).toHaveBeenCalledWith(JSON.stringify({
            access_token: 'admin-first', source: { type: 'file', sample_id: 'Reading.wav' }, meter_only: true,
        }));
        expect(level.value).toBe(0.21);
        fireEvent.change(screen.getByLabelText('Sample recording'), { target: { value: 'Sermon.mp3' } });
        expect(file.close).toHaveBeenCalledOnce();
        expect(level.value).toBe(0);
        const selected = TestSocket.connections[3];
        act(() => selected.open());
        expect(selected.send).toHaveBeenCalledWith(JSON.stringify({
            access_token: 'admin-first', source: { type: 'file', sample_id: 'Sermon.mp3' }, meter_only: true,
        }));

        await returnToLive();
        expect(selected.close).toHaveBeenCalledOnce();
        expect(mockFetch.mock.calls.some(([url]) => url === '/api/admin/session/toggle' || url === '/api/admin/audio-device')).toBe(false);
    });

    it('restores the private screen after reload with only its input preview connected', async () => {
        await login();
        const { start } = await enterRehearsal();
        expect(screen.getByText('Input preview')).toBeVisible();
        fireEvent.click(start);
        await waitFor(() => expect(TestSocket.connections).toHaveLength(3));
        const active = TestSocket.connections[2];
        act(() => {
            active.open();
            active.deliver(streamStatus('live'));
        });
        expect(screen.getByText('Rehearsal running')).toBeVisible();
        expect(window.location.search).toBe('?desk=rehearsal');
        cleanup();
        expect(active.close).toHaveBeenCalledOnce();
        TestSocket.connections = [];
        render(<AdminApp />);
        expect(await screen.findByText('Start rehearsal', { selector: 'button' })).toBeVisible();
        expect(screen.queryByRole('button', { name: 'End rehearsal' })).toBeNull();
        // The restored screen can render before the audio source has loaded.
        const meter = await waitFor(() => {
            const meters = TestSocket.connections.filter(socket => socket.url.endsWith('/rehearsal'));
            expect(meters).toHaveLength(1);
            return meters[0];
        });
        act(() => meter.open());
        expect(JSON.parse(meter.send.mock.calls[0][0])).toMatchObject({ meter_only: true });
        expect(mockFetch.mock.calls.some(([url]) => url === '/api/admin/session/toggle')).toBe(false);
    });

    it('refuses to start a private run when production is already active', async () => {
        production = true;
        await login();
        expect(button('End session')).toBeVisible();
        fireEvent.click(openServiceMenu('Private rehearsal'));

        const start = button('Start rehearsal');
        expect(start).toBeDisabled();
        expect(screen.getByText('KU1 is live. End the live session before starting a rehearsal.')).toBeVisible();
        expect(TestSocket.connections).toHaveLength(1);
    });
});
