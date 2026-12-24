/**
 * Tests for AdminApp.tsx — Login flow and authentication behavior.
 *
 * Key behaviors tested:
 * - Login form renders when unauthenticated
 * - Server-side validation: password is POSTed to /api/admin/login (Lesson #11)
 * - Invalid password shows error message
 * - Successful login clears raw password from state and transitions to dashboard
 */
import { describe, it, expect, vi, beforeEach } from 'vitest';
import { act, cleanup, render, screen, fireEvent, waitFor, within } from '@testing-library/react';
import AdminApp from '../AdminApp';

// Mock child components to isolate AdminApp behavior
vi.mock('../components/LiveTranscription', () => ({
    default: () => <div data-testid="live-transcription">LiveTranscription Mock</div>,
}));
vi.mock('../components/AudioVisualizer', () => ({
    default: () => <div data-testid="audio-visualizer">AudioVisualizer Mock</div>,
}));

describe('AdminApp Login', () => {
    const mockFetch = vi.fn();

    beforeEach(() => {
        window.history.replaceState(null, '', '/');
        localStorage.clear();
        mockFetch.mockReset();
        vi.stubGlobal('fetch', mockFetch);
    });

    it('renders login form when unauthenticated', () => {
        render(<AdminApp />);
        expect(screen.getByRole('banner')).toHaveTextContent('Admin Dashboard');
        expect(screen.getByRole('heading')).toHaveTextContent('Sign in to the Admin Dashboard');
        expect(screen.getByPlaceholderText(/admin password/i)).toBeInTheDocument();
    });

    it('prevents a departed owner from persisting a late refresh result', async () => {
        const lifetime = new AbortController();
        localStorage.setItem('admin_refresh_token', 'original');
        let finish!: () => void;
        const response = new Promise(resolve => {
            finish = () => resolve({ access_token: 'stale-access', refresh_token: 'stale-refresh' });
        });
        const json = vi.fn(() => response);
        mockFetch.mockResolvedValueOnce({ ok: true, json });
        const app = render(<AdminApp lifetime={lifetime.signal} />);
        await waitFor(() => expect(json).toHaveBeenCalled());
        expect(mockFetch.mock.calls[0][1].signal).toBe(lifetime.signal);
        lifetime.abort();
        app.unmount();
        await act(async () => { finish(); });
        expect(localStorage.getItem('admin_refresh_token')).toBe('original');
        expect(mockFetch).toHaveBeenCalledTimes(1);
    });

    it('waits for fresh status before displaying a promoted dashboard', async () => {
        localStorage.setItem('admin_refresh_token', 'fixture');
        mockFetch.mockImplementation((path: string) => {
            if (path === '/api/admin/service-status') return new Promise(() => {});
            return Promise.resolve({ ok: true, json: async () => ({ access_token: 'fixture' }) });
        });
        render(<AdminApp lifetime={new AbortController().signal} />);
        expect(await screen.findByText('Checking the current service…')).toBeVisible();
        expect(screen.queryByRole('button', { name: 'Start session' })).toBeNull();
        expect(screen.queryByRole('button', { name: 'More' })).toBeNull();
    });

    it('shows error on invalid password', async () => {
        mockFetch.mockResolvedValueOnce({
            ok: false,
            status: 401,
        });

        render(<AdminApp />);
        const input = screen.getByPlaceholderText(/admin password/i);
        const form = input.closest('form')!;

        fireEvent.change(input, { target: { value: 'wrong-password' } });
        fireEvent.submit(form);

        await waitFor(() => {
            expect(screen.getByText(/invalid admin password/i)).toBeInTheDocument();
        });
    });

    it('does not call fetch with empty password', async () => {
        render(<AdminApp />);
        const input = screen.getByPlaceholderText(/admin password/i);
        const form = input.closest('form')!;

        fireEvent.change(input, { target: { value: '   ' } });
        fireEvent.submit(form);

        // fetch should not have been called for login
        expect(mockFetch).not.toHaveBeenCalledWith(
            '/api/admin/login',
            expect.anything()
        );
    });

    it('transitions to dashboard on successful login', async () => {
        // First call: login success
        mockFetch.mockResolvedValueOnce({
            ok: true,
            json: () => Promise.resolve({ access_token: 'test-token-123', refresh_token: 'test-refresh-token' }),
        });
        // Service status and passphrase after login.
        mockFetch.mockResolvedValue({
            ok: true,
            json: () => Promise.resolve({
                run_id: 'run', sequence: 0, service: null,
                active_clients: 0,
                active_admins: 0,
                active_token: 'blue-ocean-42',
            }),
        });

        render(<AdminApp />);
        const input = screen.getByPlaceholderText(/admin password/i);
        const form = input.closest('form')!;

        fireEvent.change(input, { target: { value: 'correct-password' } });
        fireEvent.submit(form);

        await waitFor(() => {
            // After successful login, the login form should be gone
            expect(screen.queryByPlaceholderText(/admin password/i)).not.toBeInTheDocument();
        });

        // Verify the password was sent to the server
        expect(mockFetch).toHaveBeenCalledWith('/api/admin/login', {
            method: 'POST',
            headers: { 'Content-Type': 'application/json' },
            body: JSON.stringify({ password: 'correct-password' }),
        });
    });

    it('shows the current saved phrase after another Admin changes it or a save reply is lost', async () => {
        let current = 'first-week';
        mockFetch.mockImplementation(async (path: string, options?: RequestInit) => {
            if (path === '/api/admin/token' && options?.method === 'POST') {
                current = JSON.parse(String(options.body)).new_token;
                throw new TypeError('Reply lost after save');
            }
            const data = path === '/api/admin/login' ? { access_token: 'admin', refresh_token: 'refresh' }
                : path === '/api/admin/token' ? { active_token: current }
                : path === '/api/admin/services' ? { services: [] }
                : { sequence: 0, run_id: 'run', service: null };
            return { ok: true, json: async () => data };
        });
        render(<AdminApp />);
        fireEvent.change(screen.getByLabelText('Admin password'), { target: { value: 'fixture' } });
        fireEvent.click(screen.getByRole('button', { name: 'Sign in' }));
        await screen.findByText('first-week');
        expect(screen.getByRole('button', { name: 'More' })).toBeVisible();
        current = 'next-week';
        fireEvent(document, new Event('visibilitychange'));
        await screen.findByText('next-week');
        fireEvent.click(screen.getByText('Change passphrase'));
        const draft = screen.getByLabelText('New passphrase');
        expect(draft).toHaveValue('next-week');
        fireEvent.change(draft, { target: { value: 'updated' } });
        fireEvent.click(screen.getByRole('button', { name: 'Apply' }));
        fireEvent.click(screen.getByRole('button', { name: 'Apply passphrase' }));
        expect(await screen.findByText('Passphrase updated.')).toBeVisible();
        expect(screen.getByText('updated')).toBeVisible();
    });

    it('shows "Server unreachable" on fetch failure', async () => {
        mockFetch.mockRejectedValueOnce(new Error('Network error'));

        render(<AdminApp />);
        const input = screen.getByPlaceholderText(/admin password/i);
        const form = input.closest('form')!;

        fireEvent.change(input, { target: { value: 'any-password' } });
        fireEvent.submit(form);

        await waitFor(() => {
            expect(screen.getByText(/server unreachable/i)).toBeInTheDocument();
        });
    });

    it.each([
        { status: 404, data: {} },
        { status: 200, data: { status: 'online' } },
        { status: 200, data: { run_id: 'run', sequence: 1, service: { state: 'live' } } },
    ])('keeps controls unavailable without a valid service status ($status, $data)', async ({ status, data }) => {
        mockFetch.mockImplementation(async (path: string) => {
            if (path === '/api/admin/service-status') return { ok: status === 200, status, json: async () => data };
            return { ok: true, json: async () => ({ access_token: 'access', refresh_token: 'refresh', status: 'online' }) };
        });
        render(<AdminApp />);
        fireEvent.change(screen.getByLabelText('Admin password'), { target: { value: 'fixture' } });
        fireEvent.click(screen.getByRole('button', { name: 'Sign in' }));
        expect(await screen.findByText('Waiting to reconnect to the host…')).toBeVisible();
        expect(screen.queryByRole('button', { name: /^(Start|End) session$/ })).toBeNull();
        expect(mockFetch.mock.calls.some(([url]) => url === '/health' || url === '/api/admin/session/toggle')).toBe(false);
    });

    it('keeps the service in standby when the server rejects the start request', async () => {
        mockFetch.mockImplementation(async (url) => {
            if (url === '/api/admin/session/toggle') return { ok: false, status: 503 };
            if (url === '/api/admin/services') return { ok: true, json: async () => ({ service_id: 'ku1', state: 'prepared' }) };
            return {
                ok: true,
                json: async () => ({
                    access_token: 'test-access-token',
                    refresh_token: 'test-refresh-token',
                    active_token: 'blue-ocean-42',
                    run_id: 'run', sequence: 1, service: null,
                    input: { last_frame_at: Date.now() / 1000 },
                    captions: { caption_state: 'standby' },
                }),
            };
        });

        render(<AdminApp />);
        const password = screen.getByLabelText('Admin password');
        fireEvent.change(password, { target: { value: 'correct-password' } });
        fireEvent.submit(password.closest('form')!);

        const start = await screen.findByRole('button', { name: 'Start session' });
        await waitFor(() => expect(start).toBeEnabled());
        expect(screen.getByText('Audio arriving')).toBeInTheDocument();
        fireEvent.click(start);

        expect(await screen.findByRole('alert')).toHaveTextContent('The session could not be started');
        expect(screen.getByRole('status')).toHaveTextContent('Standby');
        expect(start).toBeEnabled();
    });

    it('opens old audience bookmarks on the live desk and rechecks before copying a passphrase', async () => {
        const write = vi.fn().mockResolvedValue(undefined);
        const clipboard = Object.getOwnPropertyDescriptor(navigator, 'clipboard');
        Object.defineProperty(navigator, 'clipboard', { configurable: true, value: { writeText: write } });
        try {
            window.history.replaceState(null, '', '/?desk=audience&other=1');
            const { more } = await openWorkspace(false);
            fireEvent.click(more);
            expect(await screen.findByText('blue-ocean-42')).toBeVisible();
            expect(window.location.search).toBe('?other=1');
            expect(window.location.href).not.toContain('blue-ocean-42');
            const copy = () => fireEvent.click(screen.getByRole('button', { name: 'Copy passphrase' }));
            copy();
            expect(await screen.findByText('Passphrase copied.')).toBeVisible();
            let active = '';
            mockFetch.mockImplementation(async (url: string) => {
                if (url === '/api/admin/token') return { ok: Boolean(active), json: async () => ({ active_token: active }) };
                return { ok: true, json: async () => ({ access_token: 'renewed', run_id: 'run', sequence: 0, service: null }) };
            });
            copy();
            expect(await screen.findByRole('alert')).toHaveTextContent('Could not confirm');
            expect(screen.queryByText('Passphrase copied.')).toBeNull();
            expect(screen.queryByText('blue-ocean-42')).toBeNull();
            expect(write).toHaveBeenCalledTimes(1);

            active = 'new-value';
            fireEvent.click(screen.getByRole('button', { name: 'Check again' }));
            expect(await screen.findByText(active)).toBeVisible();
            active = 'changed-by-another-admin';
            copy();
            await waitFor(() => expect(write).toHaveBeenLastCalledWith(active));

            cleanup();
            render(<AdminApp />);
            expect(await screen.findByRole('heading', { name: 'Audience passphrase' })).toBeVisible();
            expect(await screen.findByText(active)).toBeVisible();
            expect(mockFetch.mock.calls.some(([url]) => url === '/api/admin/session/toggle')).toBe(false);
        } finally {
            if (clipboard) Object.defineProperty(navigator, 'clipboard', clipboard);
            else Reflect.deleteProperty(navigator, 'clipboard');
        }
    });

    it('names the public source and confirms ending a rehearsal before preparing the service', async () => {
        const source = 'file:Reading.wav';
        const response = {
            access_token: 'access', refresh_token: 'refresh', run_id: 'run', sequence: 2,
            input: { index: source, channels: 2 }, active_device_index: source, audio_files: ['Reading.wav'],
            rehearsal_active: true, service: null, service_id: 'ku1', name: 'KU1', state: 'prepared',
        };
        mockFetch.mockResolvedValue({ ok: true, json: async () => response });
        window.history.replaceState(null, '', '/?desk=audience');
        render(<AdminApp />);
        fireEvent.change(screen.getByLabelText('Admin password'), { target: { value: 'fixture' } });
        fireEvent.click(screen.getByRole('button', { name: 'Sign in' }));
        const start = await screen.findByRole('button', { name: 'Start session' });
        await waitFor(() => expect(start).toBeEnabled());
        fireEvent.click(start);
        const confirm = await screen.findByRole('dialog', { name: 'Start KU1 publicly with Reading.wav?' });
        expect(confirm).toHaveTextContent('private rehearsal will end');
        fireEvent.click(within(confirm).getByRole('button', { name: 'Keep rehearsing' }));
        expect(mockFetch.mock.calls.some(([url]) => url === '/api/admin/services' || url === '/api/admin/session/toggle')).toBe(false);
        fireEvent.click(start);
        fireEvent.click(screen.getByRole('button', { name: 'Start KU1 publicly' }));
        await waitFor(() => expect(mockFetch.mock.calls.filter(([url]) => url === '/api/admin/session/toggle')).toHaveLength(1));
        const sent = mockFetch.mock.calls.find(([url]) => url === '/api/admin/session/toggle');
        expect(JSON.parse(String(sent?.[1].body))).toMatchObject({
            active: true, run_id: 'run', service_id: 'ku1', action_id: expect.any(String),
            expected_input: source, allow_end_rehearsal: true, expected_sequence: 2,
        });
    });

    it('keeps a missing KU1 visible while KU2 is recording and identifies silence independently', async () => {
        mockFetch.mockResolvedValue({ ok: true, json: async () => ({
            access_token: 'access', refresh_token: 'refresh', active_token: 'current', run_id: 'run', sequence: 4,
            service: { name: 'KU2', service_id: 's2', state: 'live', day: '2026-12-12' },
            captions: { caption_state: 'live' }, input: { signal: 'quiet' },
            recording_outcomes: [
                { service_id: 's1', service_name: 'KU1', state: 'failed', problem: 'missing', retryable: false },
                { service_id: 's2', service_name: 'KU2', state: 'recording' },
            ],
        }) });
        render(<AdminApp />);
        fireEvent.change(screen.getByLabelText('Admin password'), { target: { value: 'fixture' } });
        fireEvent.click(screen.getByRole('button', { name: 'Sign in' }));
        const warning = await screen.findByRole('alert');
        expect(warning).toHaveTextContent('KU1 · Recording missing');
        expect(warning).toHaveTextContent('Keep this PC on');
        expect(warning).not.toHaveTextContent(/retry export/i);
        expect(screen.getByText('Mixer input · No signal')).toHaveClass('text-harmoni-caution');
        expect(screen.getByRole('meter', { name: 'Production input level' })).toBeVisible();
        expect(screen.getByRole('button', { name: 'End session' })).toBeEnabled();
    });

    const openWorkspace = async (live: boolean, overrides = {}) => {
        const body = {
            access_token: 'test-access-token',
            refresh_token: 'test-refresh-token',
            active_token: 'blue-ocean-42',
            run_id: 'booth-run',
            observed_at: Date.parse('2026-12-11T16:15:00Z') / 1000,
            sequence: live ? 1 : 0,
            service: live ? { name: 'KU1', service_id: 'ku1', state: 'live', day: '2026-12-11' } : null,
            captions: { caption_state: live ? 'live' : 'standby', soniox_activated: live },
            verifiers: [], assignments: [], invitations: [], server_time: Date.now() / 1000, can_invite: true, issuing_available: true,
            ...overrides,
        };
        mockFetch.mockResolvedValue({ ok: true, json: async () => body });
        render(<AdminApp />);
        const password = screen.getByLabelText('Admin password');
        fireEvent.change(password, { target: { value: 'correct-password' } });
        fireEvent.submit(password.closest('form')!);
        const session = await screen.findByRole('button', { name: live ? 'End session' : 'Start session' });
        await waitFor(() => expect(session).toBeEnabled());
        const more = screen.getByRole('button', { name: 'More' });
        fireEvent.click(more);
        return { menu: screen.getByRole('navigation', { name: 'Admin workspace' }), more };
    };

    it('puts the Singapore service date before the service field and retains the active day past midnight', async () => {
        await openWorkspace(false);
        const date = screen.getByRole('time');
        expect(date).toHaveAttribute('datetime', '2026-12-12');
        expect(date).toHaveTextContent('12 Dec 2026');
        expect(date.compareDocumentPosition(screen.getByRole('combobox', { name: 'Service' })) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
        cleanup();
        await openWorkspace(true);
        expect(screen.getByRole('time')).toHaveAttribute('datetime', '2026-12-11');
        expect(screen.getByRole('time')).toHaveTextContent('11 Dec 2026');
    });

    it('closes More after focus moves to another control', async () => {
        const { menu, more } = await openWorkspace(false);
        const item = within(menu).getByRole('button', { name: 'Verifiers Dashboard' });
        fireEvent.blur(item, { relatedTarget: screen.getByRole('button', { name: 'Start session' }) });
        expect(more).toHaveAttribute('aria-expanded', 'false');
    });

    it('ends only the confirmed service in the current run', async () => {
        const { more } = await openWorkspace(true);
        fireEvent.click(more);
        fireEvent.click(screen.getByRole('button', { name: 'End session' }));
        const prompt = await screen.findByRole('dialog', { name: 'End KU1?' });
        fireEvent.click(within(prompt).getByRole('button', { name: 'End session' }));
        await waitFor(() => {
            const sent = mockFetch.mock.calls.find(([url]) => url === '/api/admin/session/toggle');
            expect(JSON.parse(String(sent?.[1].body))).toEqual({
                active: false, service_id: 'ku1', run_id: 'booth-run', expected_sequence: 1, action_id: expect.any(String),
            });
        });
    });

    it('includes waiting listeners in the displayed total once', async () => {
        await openWorkspace(false, { active_clients: 5, waiting_clients: 2 });
        const audience = screen.getByRole('region', { name: 'Audience passphrase' });
        expect(within(audience).getByText('5 listeners (2 waiting)')).toBeVisible();
        cleanup();
        await openWorkspace(true, { active_clients: 1 });
        expect(screen.getByText('1 listener')).toBeVisible();
    });

    it('suggests KU2 after a repeat KU1 but respects an explicitly closed day', async () => {
        const service = { name: 'KU1', service_id: 'repeat', state: 'ended', day: '2026-12-12' };
        const services = [{ ...service, service_id: 'prior', name: 'KU2' }, service];
        await openWorkspace(false, { service, services, service_day: { closed_at: null } });
        expect(screen.getByRole('combobox', { name: 'Service' })).toHaveValue('KU2');
        expect(screen.getByText('KU1 ended. Waiting for KU2.')).toBeVisible();
        cleanup();
        await openWorkspace(false, { service, services, service_day: { closed_at: 1797000000 } });
        expect(screen.getByRole('combobox', { name: 'Service' })).toHaveValue('KU1');
        expect(screen.queryByText(/Waiting for KU2/)).toBeNull();
    });

    it.each(['KU1', 'KU2'])('resumes %s by ID without starting the suggested next service', async name => {
        const service = { name, service_id: 'ended-service', state: 'ended', day: '2026-12-12' };
        const { more } = await openWorkspace(false, { service, sequence: 6, can_resume: true });
        fireEvent.click(more);
        expect(screen.getByRole('combobox', { name: 'Service' })).toHaveValue(name === 'KU1' ? 'KU2' : 'KU1');
        const resume = screen.getByRole('button', { name: `Resume ${name}` });
        mockFetch.mockImplementation(async path => ({
            ok: true, json: async () => path === '/api/admin/service-status'
                ? { run_id: 'booth-run', sequence: 7, service: { ...service, state: 'live' }, can_resume: false }
                : {},
        }));
        fireEvent.click(resume);
        expect(resume).toBeDisabled();
        expect(await screen.findByRole('heading', { name })).toBeVisible();
        expect(screen.queryByRole('button', { name: /Resume/ })).toBeNull();
        expect(mockFetch.mock.calls.some(([url]) => url === '/api/admin/services')).toBe(false);
        const commands = mockFetch.mock.calls.filter(([url]) => url === '/api/admin/session/toggle');
        expect(commands).toHaveLength(1);
        expect(JSON.parse(commands[0][1].body)).toEqual({
            active: true, resume: true, run_id: 'booth-run', service_id: service.service_id, expected_sequence: 6,
            action_id: expect.any(String), expected_input: null, allow_end_rehearsal: false,
        });
    });

    it('offers Resume only for an eligible ended KU confirmed by the booth', async () => {
        const service = { name: 'KU1', service_id: 'first', state: 'ended', day: '2026-12-12' };
        await openWorkspace(false, { service, can_resume: false });
        expect(screen.queryByRole('button', { name: /Resume/ })).toBeNull();
        cleanup();
        await openWorkspace(false, { service: { ...service, state: 'interrupted' }, can_resume: true });
        expect(screen.queryByRole('button', { name: /Resume/ })).toBeNull();
    });

    it('reviews public audio before Resume and rejects a stale confirmation for the same KU', async () => {
        const source = 'file:Reading.wav';
        const ended = {
            run_id: 'booth-run', sequence: 6, can_resume: true, rehearsal_active: true,
            service: { name: 'KU2', service_id: 'current', state: 'ended', day: '2026-12-12' },
            input: { index: source }, active_device_index: source, audio_files: ['Reading.wav'],
        };
        const timers = vi.spyOn(window, 'setInterval');
        try {
            const { more } = await openWorkspace(false, ended);
            fireEvent.click(more);
            const resume = screen.getByRole('button', { name: 'Resume KU2' });
            fireEvent.click(resume);
            const dialog = await screen.findByRole('dialog', { name: 'Resume KU2 publicly with Reading.wav?' });
            expect(dialog).toHaveTextContent('private rehearsal will end');
            fireEvent.click(within(dialog).getByRole('button', { name: 'Keep rehearsing' }));
            fireEvent.click(resume);
            const poll = timers.mock.calls.find(([, delay]) => delay === 2500)?.[0];
            if (typeof poll !== 'function') throw new Error('Missing status poll');
            mockFetch.mockResolvedValueOnce({ ok: true, json: async () => ({ ...ended, sequence: 9 }) });
            await act(async () => { poll(); });
            fireEvent.click(screen.getByRole('button', { name: 'Resume KU2 publicly' }));
            expect(screen.getByText(/The service or audio input changed/)).toBeVisible();
            expect(mockFetch.mock.calls.some(([url]) => url === '/api/admin/session/toggle')).toBe(false);
            fireEvent.click(resume);
            fireEvent.click(screen.getByRole('button', { name: 'Resume KU2 publicly' }));
            await waitFor(() => expect(resume).toBeEnabled());
            const sent = mockFetch.mock.calls.find(([url]) => url === '/api/admin/session/toggle');
            expect(JSON.parse(String(sent?.[1].body))).toMatchObject({
                resume: true, service_id: 'current', expected_sequence: 9, expected_input: source, allow_end_rehearsal: true,
            });
        } finally {
            timers.mockRestore();
        }
    });

    it('only suggests KU2 on the same day and keeps a manual selection across status polls', async () => {
        const service = { name: 'KU1', service_id: 'first', state: 'ended', day: '2026-12-12' };
        const timers = vi.spyOn(window, 'setInterval');
        try {
            await openWorkspace(false, { service });
            const field = screen.getByRole('combobox', { name: 'Service' });
            expect(field).toHaveValue('KU2');
            fireEvent.change(field, { target: { value: 'KU1' } });
            const poll = timers.mock.calls.find(([, delay]) => delay === 2500)?.[0];
            if (typeof poll !== 'function') throw new Error('Missing status poll');
            const nextStatus = { run_id: 'booth-run', sequence: 1, service: { ...service }, observed_at: Date.parse('2026-12-12T12:00:00Z') / 1000 };
            mockFetch.mockResolvedValueOnce({ ok: true, json: async () => nextStatus });
            await act(async () => { poll(); });
            expect(field).toHaveValue('KU1');
            fireEvent.change(field, { target: { value: 'KU2' } });
            mockFetch.mockResolvedValueOnce({ ok: true, json: async () => ({ ...nextStatus, observed_at: nextStatus.observed_at + 86400 }) });
            await act(async () => { poll(); });
            expect(screen.getByRole('time')).toHaveAttribute('datetime', '2026-12-13');
            expect(field).toHaveValue('KU1');
        } finally {
            timers.mockRestore();
        }
    });

    it('keeps audience controls in Live service and verifier tools separate', async () => {
        const { menu, more } = await openWorkspace(false);
        const service = within(menu).getByRole('group', { name: 'Service' });
        expect(within(service).getByRole('button', { name: 'Live service' })).toHaveAttribute('aria-current', 'page');
        expect(within(service).getByRole('button', { name: 'Private rehearsal' })).toBeInTheDocument();
        const dashboards = within(menu).getByRole('group', { name: 'Dashboards' });
        expect(within(menu).queryByRole('button', { name: 'Client Dashboard' })).not.toBeInTheDocument();
        expect(within(within(menu).getByRole('group', { name: 'Account' })).getByRole('button', { name: 'Log out' })).toBeInTheDocument();
        expect(within(menu).queryByRole('link')).not.toBeInTheDocument();

        fireEvent.click(within(dashboards).getByRole('button', { name: 'Verifiers Dashboard' }));
        expect(screen.queryByText('blue-ocean-42')).toBeNull();
        expect(screen.getByRole('region', { name: 'Verifiers' })).toContainElement(
            screen.getByRole('link', { name: 'Open verifier view' }),
        );
        expect(mockFetch.mock.calls.some(([url]) => url === '/api/admin/services')).toBe(false);
        fireEvent.click(more);
        const selected = screen.getByRole('button', { name: 'Verifiers Dashboard' });
        expect(selected).toHaveAttribute('aria-current', 'page');
        expect(selected).toHaveClass('bg-harmoni-primary');
        const live = screen.getByRole('button', { name: 'Live service' });
        expect(live.querySelector('svg')).toBeInTheDocument();
        expect(live).not.toHaveAttribute('aria-current');
        expect(live).not.toHaveClass('bg-harmoni-primary');
        fireEvent.click(live);
        expect(await screen.findByText('blue-ocean-42')).toBeVisible();
        expect(screen.getByRole('region', { name: 'Live service' })).toContainElement(
            screen.getByRole('link', { name: 'Open audience view' }),
        );
        expect(screen.queryByRole('link', { name: 'Open verifier view' })).not.toBeInTheDocument();
    });

    it('accentuates the running live workspace after the host confirms the session', async () => {
        const { menu, more } = await openWorkspace(true);
        const liveService = within(menu).getByRole('button', { name: /Live service/ });
        expect(liveService).toHaveAttribute('data-in-session', 'true');
        expect(liveService).toHaveTextContent('In session');
        expect(liveService).toHaveTextContent('✓');
        expect(liveService).toHaveAttribute('aria-current', 'page');
        expect(within(menu).getByRole('button', { name: 'Private rehearsal' })).toHaveAttribute('data-in-session', 'false');
        expect(screen.getByRole('region', { name: 'Live service' })).toHaveAttribute('data-in-session', 'true');

        liveService.focus();
        fireEvent.keyDown(liveService, { key: 'Escape' });
        expect(screen.queryByRole('navigation', { name: 'Admin workspace' })).not.toBeInTheDocument();
        expect(more).toHaveFocus();
    });
});
