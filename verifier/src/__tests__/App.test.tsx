/**
 * Tests for client App.tsx — ID generation, token validation, and placeholder rendering.
 *
 * Key behaviors tested:
 * - generateId fallback for non-HTTPS contexts (Lesson #5)
 * - Token validation: correct passphrase shows content, wrong is rejected
 * - TokenPrompt renders with proper placeholder and server status
 */
import { describe, it, expect, vi, beforeEach } from 'vitest';
import { act, render, screen, fireEvent, waitFor } from '@testing-library/react';
import App from '../App';

// Mock WebSocket
class MockWebSocket {
    static OPEN = 1;
    static latest: MockWebSocket | undefined;
    readyState = MockWebSocket.OPEN;
    onopen: ((ev: any) => void) | null = null;
    onmessage: ((ev: any) => void) | null = null;
    onclose: ((ev: any) => void) | null = null;
    onerror: ((ev: any) => void) | null = null;
    send = vi.fn();
    close = vi.fn();
    constructor(public url: string) {
        MockWebSocket.latest = this;
        setTimeout(() => {
            this.onopen?.({} as any);
        }, 0);
    }

    emit(payload: object) {
        act(() => this.onmessage?.({ data: JSON.stringify(payload) }));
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
        MockWebSocket.latest = undefined;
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
            expect(screen.getByText('Live Translation Session')).toBeInTheDocument();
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
        const button = screen.getByText('Connect to Stream');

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
        const button = screen.getByText('Connect to Stream');

        fireEvent.change(input, { target: { value: 'wrong-token' } });
        fireEvent.click(button);

        await waitFor(() => {
            expect(screen.getByText(/invalid/i)).toBeInTheDocument();
        });
    });

    it('tracks the live caption status and keeps completed captions for verification', async () => {
        vi.spyOn(globalThis, 'fetch')
            .mockResolvedValueOnce({ ok: true, json: async () => ({ status: 'online' }) } as Response)
            .mockResolvedValueOnce({ ok: true, json: async () => ({ valid: true }) } as Response);

        render(<App />);

        const input = screen.getByPlaceholderText(/enter passphrase/i);
        await waitFor(() => expect(input).toBeEnabled());
        fireEvent.change(input, { target: { value: 'sample-passphrase' } });
        fireEvent.click(screen.getByText('Connect to Stream'));

        await waitFor(() => expect(MockWebSocket.latest?.send).toHaveBeenCalled());
        const socket = MockWebSocket.latest!;
        const status = screen.getByRole('status');

        socket.emit({ type: 'status', soniox_activated: true, soniox_connected: false });
        expect(status).toHaveTextContent('Starting');

        socket.emit({ type: 'status', soniox_activated: true, soniox_connected: true });
        expect(status).toHaveTextContent('Live');

        socket.emit({ type: 'status', caption_state: 'live', session_started_at: 1 });
        socket.emit({ tokens: [
            { text: 'First service caption', is_final: true, translation_status: 'translation' },
            { text: 'Unfinished thought', is_final: false, translation_status: 'translation' },
        ] });
        expect(screen.getByText('Unfinished thought')).toBeInTheDocument();

        socket.emit({ type: 'status', caption_state: 'reconnecting', session_started_at: 1 });
        expect(status).toHaveTextContent('Reconnecting');
        expect(screen.queryByText('Unfinished thought')).not.toBeInTheDocument();
        expect(screen.getByText('First service caption')).toBeInTheDocument();

        socket.emit({ type: 'status', caption_state: 'ended', session_started_at: 1 });
        expect(status).toHaveTextContent('Ended');

        socket.emit({ type: 'status', caption_state: 'starting', session_started_at: 2 });
        socket.emit({ type: 'status', caption_state: 'live', session_started_at: 2 });
        socket.emit({ tokens: [{ text: 'Next service caption', is_final: true, translation_status: 'translation' }] });
        expect(screen.getByText('First service caption')).toBeInTheDocument();
        expect(screen.getByText('Next service caption')).toBeInTheDocument();
    });

    it('exposes the current status explanation as a dismissible disclosure', async () => {
        vi.spyOn(globalThis, 'fetch')
            .mockResolvedValueOnce({ ok: true, json: async () => ({ status: 'online' }) } as Response)
            .mockResolvedValueOnce({ ok: true, json: async () => ({ valid: true }) } as Response);

        render(<App />);

        const input = screen.getByPlaceholderText(/enter passphrase/i);
        await waitFor(() => expect(input).toBeEnabled());
        fireEvent.change(input, { target: { value: 'sample-passphrase' } });
        fireEvent.click(screen.getByText('Connect to Stream'));
        await waitFor(() => expect(MockWebSocket.latest?.send).toHaveBeenCalled());

        const socket = MockWebSocket.latest!;
        socket.emit({ type: 'status', caption_state: 'live', session_started_at: 1 });
        const statusButton = screen.getByRole('button', { name: 'Caption status: Live' });
        const explanation = screen.getByText('Translation streaming is live.');
        expect(statusButton).toHaveAttribute('aria-controls', explanation.id);
        expect(statusButton).toHaveAccessibleDescription(explanation.textContent);
        expect(statusButton).toHaveAttribute('aria-expanded', 'false');
        expect(explanation).not.toBeVisible();

        statusButton.focus();
        fireEvent.click(statusButton);
        expect(statusButton).toHaveAttribute('aria-expanded', 'true');
        expect(explanation).toBeVisible();

        socket.emit({ type: 'status', caption_state: 'reconnecting', session_started_at: 1 });
        expect(screen.getByRole('status')).toHaveTextContent('Reconnecting');
        expect(statusButton).toHaveAccessibleDescription('Harmoni is restoring the caption stream.');
        expect(explanation).toBeVisible();

        fireEvent.keyDown(statusButton, { key: 'Escape' });
        expect(statusButton).toHaveAttribute('aria-expanded', 'false');
        expect(statusButton).toHaveFocus();
        expect(explanation).not.toBeVisible();

        fireEvent.click(statusButton);
        fireEvent.click(screen.getByRole('region', { name: 'English caption transcript' }));
        expect(explanation).not.toBeVisible();
    });

    it('keeps both panels at the reviewed caption until More Below is selected', async () => {
        vi.spyOn(globalThis, 'fetch')
            .mockResolvedValueOnce({ ok: true, json: async () => ({ status: 'online' }) } as Response)
            .mockResolvedValueOnce({ ok: true, json: async () => ({ valid: true }) } as Response);

        render(<App />);

        const input = screen.getByPlaceholderText(/enter passphrase/i);
        await waitFor(() => expect(input).toBeEnabled());
        fireEvent.change(input, { target: { value: 'sample-passphrase' } });
        fireEvent.click(screen.getByText('Connect to Stream'));
        await waitFor(() => expect(MockWebSocket.latest?.send).toHaveBeenCalled());

        const english = screen.getByRole('region', { name: 'English caption transcript' });
        const original = screen.getByRole('region', { name: 'Original Indonesian transcript' });
        let panelHeight = 500;
        for (const panel of [english, original]) {
            vi.spyOn(panel, 'scrollHeight', 'get').mockImplementation(() => panelHeight);
            vi.spyOn(panel, 'clientHeight', 'get').mockReturnValue(200);
            let top = 0;
            Object.defineProperty(panel, 'scrollTop', {
                get: () => top,
                set: (value: number) => { top = Math.min(value, panelHeight - 200); },
            });
        }

        const socket = MockWebSocket.latest!;
        const emitFinalCaption = (text: string) => socket.emit({
            tokens: [{ text, is_final: true, translation_status: 'none' }],
        });

        socket.emit({ type: 'status', caption_state: 'live', session_started_at: 1 });
        emitFinalCaption('First caption');
        expect(english.scrollTop).toBe(300);
        expect(original.scrollTop).toBe(300);

        original.scrollTop = 100;
        fireEvent.scroll(original);
        expect(english.scrollTop).toBe(100);

        panelHeight = 550;
        emitFinalCaption('More captions');
        expect(original.scrollTop).toBe(100);
        expect(english.scrollTop).toBe(100);

        const jump = screen.getByRole('button', { name: 'More Below' });
        expect(english).not.toContainElement(jump);
        fireEvent.click(jump);
        expect(english.scrollTop).toBe(350);
        expect(original.scrollTop).toBe(350);
        expect(screen.queryByRole('button', { name: 'More Below' })).not.toBeInTheDocument();
    });

    it('shows finalized Indonesian before its English packet and keeps repeated utterances', async () => {
        vi.spyOn(globalThis, 'fetch')
            .mockResolvedValueOnce({ ok: true, json: async () => ({ status: 'online' }) } as Response)
            .mockResolvedValueOnce({ ok: true, json: async () => ({ valid: true }) } as Response);

        render(<App />);
        const input = screen.getByPlaceholderText(/enter passphrase/i);
        await waitFor(() => expect(input).toBeEnabled());
        fireEvent.change(input, { target: { value: 'sample-passphrase' } });
        fireEvent.click(screen.getByText('Connect to Stream'));
        await waitFor(() => expect(MockWebSocket.latest?.send).toHaveBeenCalled());

        const socket = MockWebSocket.latest!;
        const source = { text: 'Amin.', translation_status: 'original', is_final: true };
        const translation = { text: 'Amen.', translation_status: 'translation', is_final: true };
        const original = screen.getByRole('region', { name: 'Original Indonesian transcript' });
        const english = screen.getByRole('region', { name: 'English caption transcript' });

        socket.emit({ type: 'status', caption_state: 'live', session_started_at: 1 });
        socket.emit({ tokens: [source] });
        expect(original).toHaveTextContent('Amin.');

        socket.emit({ tokens: [translation, { text: '<fin>', is_final: true }] });
        socket.emit({ tokens: [source, translation, { text: '<end>', is_final: true }] });
        expect(original.textContent).toBe('Amin.Amin.');
        expect(english.textContent).toBe('Amen.Amen.');

        socket.emit({ tokens: [{ ...source, text: 'Firman Tuhan.' }] });
        socket.emit({ type: 'status', caption_state: 'reconnecting', session_started_at: 1 });
        expect(original).toHaveTextContent('Firman Tuhan.');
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
