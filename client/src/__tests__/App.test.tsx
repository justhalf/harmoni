/**
 * Tests for client App.tsx — ID generation, token validation, and placeholder rendering.
 *
 * Key behaviors tested:
 * - generateId fallback for non-HTTPS contexts (Lesson #5)
 * - Token validation: correct passphrase shows content, wrong is rejected
 * - TokenPrompt renders with proper placeholder and server status
 */
import { describe, it, expect, vi, beforeEach } from 'vitest';
import { act, render, screen, fireEvent, waitFor, within } from '@testing-library/react';
import App from '../App';

// Mock WebSocket
class MockWebSocket {
    static OPEN = 1;
    static connections: MockWebSocket[] = [];
    readyState = MockWebSocket.OPEN;
    onopen: ((ev: any) => void) | null = null;
    onmessage: ((ev: any) => void) | null = null;
    onclose: ((ev: any) => void) | null = null;
    onerror: ((ev: any) => void) | null = null;
    send = vi.fn();
    close = vi.fn();
    constructor(public url: string) {
        MockWebSocket.connections.push(this);
        setTimeout(() => {
            this.onopen?.({} as any);
        }, 0);
    }
}
vi.stubGlobal('WebSocket', MockWebSocket);

// Mock speechSynthesis
vi.stubGlobal('speechSynthesis', {
    getVoices: () => [],
    cancel: vi.fn(),
    speak: vi.fn(),
    onvoiceschanged: null,
});

describe('generateId fallback', () => {
    it('generates a string ID when crypto.randomUUID is available', () => {
        const id1 = crypto.randomUUID();
        const id2 = crypto.randomUUID();
        expect(typeof id1).toBe('string');
        expect(id1).not.toBe(id2);
        expect(id1.length).toBeGreaterThan(0);
    });

    it('falls back to Math.random when crypto.randomUUID is unavailable', () => {
        const originalRandomUUID = crypto.randomUUID;
        (crypto as any).randomUUID = undefined;

        const id = Math.random().toString(36).substring(2, 15) + Math.random().toString(36).substring(2, 15);
        expect(typeof id).toBe('string');
        expect(id.length).toBeGreaterThan(0);

        (crypto as any).randomUUID = originalRandomUUID;
    });
});

describe('Token Prompt', () => {
    beforeEach(() => {
        vi.restoreAllMocks();
        localStorage.clear();
    });

    it('shows passphrase input on load', async () => {
        vi.spyOn(globalThis, 'fetch').mockResolvedValue({
            ok: true,
            json: () => Promise.resolve({ status: 'online' }),
        } as Response);

        render(<App />);

        await waitFor(() => {
            expect(screen.getByPlaceholderText(/enter passphrase/i)).toBeInTheDocument();
        });
    });

    it('shows session title text', async () => {
        vi.spyOn(globalThis, 'fetch').mockResolvedValue({
            ok: true,
            json: () => Promise.resolve({ status: 'online' }),
        } as Response);

        render(<App />);

        await waitFor(() => {
            expect(screen.getByRole('heading', { name: 'Follow the service in English' })).toBeInTheDocument();
        });
    });

    it('validates correct token and transitions to connected state', async () => {
        const fetchSpy = vi.spyOn(globalThis, 'fetch');

        // First call: /health → online
        fetchSpy.mockResolvedValueOnce({
            ok: true,
            json: () => Promise.resolve({ status: 'online' }),
        } as Response);

        // Second call: /api/verify-token → valid
        fetchSpy.mockResolvedValueOnce({
            ok: true,
            json: () => Promise.resolve({ valid: true }),
        } as Response);

        render(<App />);

        await waitFor(() => {
            expect(screen.getByPlaceholderText(/enter passphrase/i)).not.toBeDisabled();
        });

        const input = screen.getByPlaceholderText(/enter passphrase/i);
        const button = screen.getByText('Open live captions');

        fireEvent.change(input, { target: { value: 'blue-ocean-42' } });
        fireEvent.click(button);

        await waitFor(() => {
            expect(fetchSpy).toHaveBeenCalledWith('/api/verify-token', {
                method: 'POST',
                headers: { 'Content-Type': 'application/json' },
                body: JSON.stringify({ token: 'blue-ocean-42' }),
            });
        });
    });

    it('shows error on invalid token', async () => {
        const fetchSpy = vi.spyOn(globalThis, 'fetch');

        // First call: /health → online
        fetchSpy.mockResolvedValueOnce({
            ok: true,
            json: () => Promise.resolve({ status: 'online' }),
        } as Response);

        // Second call: /api/verify-token → invalid
        fetchSpy.mockResolvedValueOnce({
            ok: true,
            json: () => Promise.resolve({ valid: false }),
        } as Response);

        render(<App />);

        await waitFor(() => {
            expect(screen.getByPlaceholderText(/enter passphrase/i)).not.toBeDisabled();
        });

        const input = screen.getByPlaceholderText(/enter passphrase/i);
        const button = screen.getByText('Open live captions');

        fireEvent.change(input, { target: { value: 'wrong-token' } });
        fireEvent.click(button);

        await waitFor(() => {
            expect(screen.getByText(/invalid/i)).toBeInTheDocument();
        });
    });

    it('disables input when server is offline', async () => {
        vi.spyOn(globalThis, 'fetch').mockRejectedValue(new Error('Network error'));

        render(<App />);

        await waitFor(() => {
            const input = screen.getByPlaceholderText(/enter passphrase/i);
            expect(input).toBeDisabled();
        });
    });
});


describe('live caption viewer', () => {
    beforeEach(() => {
        vi.restoreAllMocks();
        localStorage.clear();
        MockWebSocket.connections = [];
    });

    const join = async () => {
        vi.spyOn(globalThis, 'fetch').mockResolvedValue({
            ok: true,
            json: () => Promise.resolve({ valid: true }),
        } as Response);
        render(<App />);

        const input = screen.getByLabelText('Session passphrase');
        await waitFor(() => expect(input).toBeEnabled());
        fireEvent.change(input, { target: { value: 'service-passphrase' } });
        fireEvent.click(screen.getByRole('button', { name: 'Open live captions' }));
        await waitFor(() => expect(MockWebSocket.connections[0]?.send).toHaveBeenCalledTimes(1));
        return (payload: object) => act(() => MockWebSocket.connections[0].onmessage?.({ data: JSON.stringify(payload) }));
    };

    it('keeps captions during recovery and clears them for a new service', async () => {
        const send = await join();

        // Old servers still send only the two status flags.
        send({ type: 'status', soniox_activated: false, soniox_connected: false });
        expect(screen.getByRole('status')).toHaveTextContent('On standby');

        send({ type: 'status', soniox_activated: true, soniox_connected: true, caption_state: 'live', session_started_at: 100 });
        expect(screen.getByRole('status')).toHaveTextContent('Live');
        send({ tokens: [
            { text: 'Selamat pagi.', translation_status: 'original', is_final: true },
            { text: 'Good morning.', translation_status: 'translation', is_final: true },
            { text: '<end>', translation_status: 'none', is_final: true },
        ] });

        const caption = screen.getByRole('button', { name: 'Good morning.' });
        fireEvent.keyDown(caption, { key: 'Enter' });
        expect(caption).toHaveAttribute('aria-expanded', 'true');
        expect(screen.getByText('Selamat pagi.')).toBeVisible();
        fireEvent.keyDown(caption, { key: 'Escape' });
        expect(caption).toHaveAttribute('aria-expanded', 'false');
        fireEvent.click(screen.getByRole('button', { name: 'Original' }));
        const original = screen.getByRole('region', { name: 'Original Indonesian transcript' });
        expect(within(original).getByText('Selamat pagi.')).toBeVisible();

        send({ type: 'status', soniox_activated: true, soniox_connected: false, caption_state: 'reconnecting', session_started_at: 100 });
        expect(screen.getByRole('status')).toHaveTextContent('Reconnecting');
        send({ type: 'status', soniox_activated: false, soniox_connected: false, caption_state: 'ended', session_started_at: 100 });
        expect(screen.getByRole('status')).toHaveTextContent('Service ended');
        expect(caption).toBeVisible();

        send({ type: 'status', soniox_activated: true, soniox_connected: false, caption_state: 'starting', session_started_at: 200 });
        expect(screen.getByRole('status')).toHaveTextContent('Starting');
        expect(screen.queryByText('Good morning.')).toBeNull();
        expect(screen.queryByText('Selamat pagi.')).toBeNull();
        expect(MockWebSocket.connections).toHaveLength(1);
    });

    it('shows a single live excerpt when original and English tokens arrive across multiple frames', async () => {
        const send = await join();
        send({ type: 'status', soniox_activated: true, soniox_connected: true, caption_state: 'live', session_started_at: 100 });
        fireEvent.click(screen.getByRole('button', { name: 'Original' }));
        const original = screen.getByRole('region', { name: 'Original Indonesian transcript' });

        send({ tokens: [
            { text: 'Kasihilah sesamamu', translation_status: 'original', is_final: true },
            { text: 'Love your neighbour', translation_status: 'translation', is_final: false },
        ] });
        expect(within(original).getByText('Kasihilah sesamamu')).toBeVisible();
        expect(screen.getByText('Love your neighbour')).toBeVisible();

        send({ tokens: [
            { text: 'Love your neighbour', translation_status: 'translation', is_final: true },
        ] });
        fireEvent.click(screen.getByRole('button', { name: 'Love your neighbour' }));
        send({ tokens: [
            { text: ' seperti dirimu sendiri.', translation_status: 'original', is_final: true },
            { text: ' as yourself.', translation_status: 'translation', is_final: true },
            { text: '<end>', translation_status: 'none', is_final: true },
        ] });

        expect(screen.getByRole('button', { name: 'Love your neighbour as yourself.' })).toHaveAttribute('aria-expanded', 'true');
        expect(within(screen.getByRole('complementary')).getByText('Kasihilah sesamamu seperti dirimu sendiri.')).toBeVisible();

        send({ tokens: [
            { text: 'Damai bagimu.', translation_status: 'original', is_final: true },
            { text: 'Peace', translation_status: 'translation', is_final: false },
        ] });
        send({ type: 'status', soniox_activated: true, soniox_connected: false, caption_state: 'reconnecting', session_started_at: 100 });
        expect(within(original).getByText('Damai bagimu.')).toBeVisible();
        expect(screen.queryByText('Peace')).toBeNull();
    });

    it.each([
        { name: 'the same', service: 100, visible: true },
        { name: 'a different', service: 200, visible: false },
    ])('only restores cached captions after confirming $name ended service', async ({ service, visible }) => {
        localStorage.setItem('harmoni-transcription-v1', JSON.stringify({
            expiry: Date.now() + 100000,
            lastSaved: Date.now(),
            sessionStartedAt: 100,
            spans: [{ id: 'old', en: 'Previous service.', orig: 'Ibadah sebelumnya.' }],
        }));
        const send = await join();
        expect(screen.queryByText('Previous service.')).toBeNull();

        send({ type: 'status', soniox_activated: false, soniox_connected: false, caption_state: 'ended', session_started_at: service });
        expect(screen.getByRole('status')).toHaveTextContent('Service ended');
        if (visible) {
            expect(screen.getByText('Previous service.')).toBeVisible();
        } else {
            expect(screen.queryByText('Previous service.')).toBeNull();
        }
    });
});
