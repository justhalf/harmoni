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
import { render, screen, fireEvent, waitFor, within } from '@testing-library/react';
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
        localStorage.clear();
        mockFetch.mockReset();
        vi.stubGlobal('fetch', mockFetch);
    });

    it('renders login form when unauthenticated', () => {
        render(<AdminApp />);
        expect(screen.getByPlaceholderText(/admin password/i)).toBeInTheDocument();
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
        // Subsequent calls: health + passphrase fetches after login
        mockFetch.mockResolvedValue({
            ok: true,
            json: () => Promise.resolve({
                status: 'online',
                soniox_connected: false,
                soniox_activated: false,
                active_clients: 0,
                active_admins: 0,
                audio_live: false,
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
                : { status: 'standby', sequence: 0, run_id: 'run' };
            return { ok: true, json: async () => data };
        });
        render(<AdminApp />);
        fireEvent.change(screen.getByLabelText('Admin password'), { target: { value: 'fixture' } });
        fireEvent.click(screen.getByRole('button', { name: 'Sign in' }));
        await screen.findByRole('button', { name: 'More' });
        const openMenuItem = (name: string) => {
            fireEvent.click(screen.getByRole('button', { name: 'More' }));
            fireEvent.click(screen.getByRole('button', { name }));
        };
        openMenuItem('Client Dashboard');
        await screen.findByText('first-week');
        openMenuItem('Live service');
        current = 'next-week';
        openMenuItem('Client Dashboard');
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

    it('keeps the service in standby when the server rejects the start request', async () => {
        mockFetch.mockImplementation(async (url) => {
            if (url === '/api/admin/session/toggle') return { ok: false, status: 503 };
            return {
                ok: true,
                json: async () => ({
                    access_token: 'test-access-token',
                    refresh_token: 'test-refresh-token',
                    active_token: 'blue-ocean-42',
                    audio_live: true,
                    soniox_activated: false,
                    caption_state: 'standby',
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

    const openWorkspace = async (live: boolean) => {
        const body = {
            access_token: 'test-access-token',
            refresh_token: 'test-refresh-token',
            active_token: 'blue-ocean-42',
            run_id: 'booth-run',
            sequence: live ? 1 : 0,
            service: live ? { name: 'KU1', service_id: 'ku1', state: 'live', day: '2026-12-11' } : null,
            captions: { caption_state: live ? 'live' : 'standby', soniox_activated: live },
            verifiers: [],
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

    it('groups More and puts the public links inside their dashboard pages', async () => {
        const { menu, more } = await openWorkspace(false);
        const service = within(menu).getByRole('group', { name: 'Service' });
        expect(within(service).getByRole('button', { name: 'Live service' })).toHaveAttribute('aria-current', 'page');
        expect(within(service).getByRole('button', { name: 'Private rehearsal' })).toBeInTheDocument();
        const dashboards = within(menu).getByRole('group', { name: 'Dashboards' });
        expect(within(dashboards).getByRole('button', { name: 'Client Dashboard' })).toBeInTheDocument();
        expect(within(within(menu).getByRole('group', { name: 'Account' })).getByRole('button', { name: 'Log out' })).toBeInTheDocument();
        expect(within(menu).queryByRole('link')).not.toBeInTheDocument();

        fireEvent.click(within(dashboards).getByRole('button', { name: 'Verifiers Dashboard' }));
        expect(screen.getByRole('region', { name: 'Verifiers Dashboard' })).toContainElement(
            screen.getByRole('link', { name: 'Open verifier view' }),
        );
        fireEvent.click(more);
        expect(screen.getByRole('button', { name: 'Verifiers Dashboard' })).toHaveAttribute('aria-current', 'page');
        fireEvent.click(screen.getByRole('button', { name: 'Client Dashboard' }));
        expect(screen.getByRole('region', { name: 'Client Dashboard' })).toContainElement(
            screen.getByRole('link', { name: 'Open audience view' }),
        );
        expect(screen.queryByRole('link', { name: 'Open verifier view' })).not.toBeInTheDocument();
    });

    it('accentuates the running live workspace after the host confirms the session', async () => {
        const { menu, more } = await openWorkspace(true);
        const liveService = within(menu).getByRole('button', { name: /Live service/ });
        expect(liveService).toHaveAttribute('data-in-session', 'true');
        expect(liveService).toHaveTextContent('In session');
        expect(liveService).toHaveAttribute('aria-current', 'page');
        expect(within(menu).getByRole('button', { name: 'Private rehearsal' })).toHaveAttribute('data-in-session', 'false');
        expect(screen.getByRole('region', { name: 'Live service' })).toHaveAttribute('data-in-session', 'true');

        liveService.focus();
        fireEvent.keyDown(liveService, { key: 'Escape' });
        expect(screen.queryByRole('navigation', { name: 'Admin workspace' })).not.toBeInTheDocument();
        expect(more).toHaveFocus();
    });
});
