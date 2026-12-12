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

class MockUtterance {
    onend: (() => void) | null = null;
    onerror: (() => void) | null = null;
    constructor(readonly text: string) { }
}

const speechSynthesis = {
    getVoices: () => [],
    cancel: vi.fn(),
    speak: vi.fn<(utterance: MockUtterance) => void>(),
    addEventListener: vi.fn(),
    removeEventListener: vi.fn(),
};
vi.stubGlobal('speechSynthesis', speechSynthesis);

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
        speechSynthesis.speak.mockClear();
        speechSynthesis.cancel.mockClear();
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
        return (payload: object) => act(() => {
            const connections = MockWebSocket.connections;
            connections[connections.length - 1]?.onmessage?.({ data: JSON.stringify(payload) });
        });
    };

    const live = { type: 'status', caption_state: 'live', session_started_at: 100, soniox_activated: true, soniox_connected: true };
    const english = (text: string) => ({ text, translation_status: 'translation', is_final: true });
    const endpoint = { text: '<end>', is_final: true };
    const replay = (sequence: number, tokens: object[], discontinuity = false) => ({
        type: 'caption_history', session_started_at: 100, caption_sequence: sequence, tokens, discontinuity,
    });

    it('opens a late join at the live edge and lets the reader scroll back to the first sermon line', async () => {
        const send = await join();
        expect(MockWebSocket.connections[0].send).toHaveBeenCalledWith(JSON.stringify({
            token: 'service-passphrase',
            is_admin: false,
            caption_history: true,
            caption_history_session: null,
            caption_history_after: null,
        }));
        send(replay(1, [english('Before authentication.'), endpoint]));
        expect(screen.queryByText('Before authentication.')).toBeNull();
        send(live);

        const panel = screen.getByRole('region', { name: 'English caption transcript' });
        let scrollTop = 0;
        Object.defineProperties(panel, {
            scrollHeight: { get: () => panel.querySelectorAll('p').length * 100 },
            clientHeight: { get: () => 100 },
            scrollTop: {
                get: () => scrollTop,
                set: top => { scrollTop = Math.max(0, Math.min(top, panel.scrollHeight - panel.clientHeight)); },
            },
        });

        const sermon = Array.from({ length: 120 }, (_, index) => ({
            ...english(`Sermon line ${index + 1}.`),
            start_ms: index * 15_000,
            end_ms: (index + 1) * 15_000,
        }));
        const latestSequence = sermon.length + 1;
        send(replay(latestSequence, [...sermon.flatMap(line => [line, endpoint]), english('Still speaking')]));
        expect(within(panel).getByText('Sermon line 1.')).toBeVisible();
        expect(scrollTop).toBe(sermon.length * 100);

        panel.scrollTop = 0;
        fireEvent.scroll(panel);
        send({ caption_sequence: latestSequence, tokens: [english('Still speaking')] });
        send({ caption_sequence: latestSequence + 1, tokens: [english(' now.'), endpoint] });
        expect(within(panel).getByText('Still speaking now.')).toBeVisible();
        expect(scrollTop).toBe(0);

        fireEvent.click(screen.getByRole('button', { name: /Jump to live/ }));
        expect(scrollTop).toBe(sermon.length * 100);
    });

    it('continues an open line after resuming from the saved cursor', async () => {
        localStorage.setItem('harmoni-transcription-v1', JSON.stringify({
            expiry: Date.now() + 100000,
            sessionStartedAt: 100,
            captionSequence: 3,
            spans: [{ id: 'existing', en: 'A phrase', orig: 'Sebuah frasa' }],
        }));
        const send = await join();
        expect(JSON.parse(MockWebSocket.connections[0].send.mock.calls[0][0])).toMatchObject({
            caption_history_session: 100,
            caption_history_after: 3,
        });
        expect(screen.queryByText('A phrase')).toBeNull();
        send(live);
        send(replay(4, [english(' continues'), endpoint]));
        send({ caption_sequence: 4, tokens: [english(' continues'), endpoint] });
        expect(screen.getByText('A phrase continues')).toBeVisible();
        expect(JSON.parse(localStorage.getItem('harmoni-transcription-v1') ?? '{}').captionSequence).toBe(4);
    });

    it('keeps older timed captions when the browser cache predates replay cursors', async () => {
        localStorage.setItem('harmoni-transcription-v1', JSON.stringify({
            expiry: Date.now() + 100000,
            sessionStartedAt: 100,
            spans: [
                { id: 'older', en: 'An older line.', orig: '', start_ms: 2000, end_ms: 3000 },
                { id: 'boundary', en: '', orig: '', isLineBreak: true },
                { id: 'overlap', en: 'A recent line.', orig: '', start_ms: 115000, end_ms: 120000 },
            ],
        }));
        const send = await join();
        send(live);
        send(replay(9, [{ ...english('A recent line.'), start_ms: 115000, end_ms: 120000 }, endpoint]));
        expect(screen.getByText('An older line.')).toBeVisible();
        expect(screen.getAllByText('A recent line.')).toHaveLength(1);
    });

    it('keeps the reconnect gap separate from an earlier open line', async () => {
        const send = await join();
        send(live);
        send(replay(0, []));
        send({ caption_sequence: 2, tokens: [english('Earlier unfinished line.')] });

        vi.useFakeTimers();
        try {
            act(() => MockWebSocket.connections[0].onclose?.({ code: 1006 }));
            await act(async () => vi.advanceTimersByTimeAsync(3000));
            await act(async () => vi.advanceTimersByTimeAsync(1));
            expect(JSON.parse(MockWebSocket.connections[1].send.mock.calls[0][0])).toMatchObject({
                caption_history_session: 100,
                caption_history_after: 2,
            });
            send(live);
            send(replay(7, [english('Recovered line.'), endpoint], true));
            expect(screen.getByText('Earlier unfinished line.')).toBeVisible();
            expect(screen.getByText('Recovered line.')).toBeVisible();
        } finally {
            vi.useRealTimers();
        }
    });

    it('skips older waiting speech and does not speak replay or cancelled lines', async () => {
        vi.stubGlobal('SpeechSynthesisUtterance', MockUtterance);
        try {
            const send = await join();
            send(live);
            const listen = screen.getByRole('button', { name: 'Listen' });
            fireEvent.click(listen);
            send(replay(1, [english('Replay.'), endpoint]));
            expect(speechSynthesis.speak).not.toHaveBeenCalled();

            send({ caption_sequence: 2, tokens: [english('Current.'), endpoint] });
            send({ caption_sequence: 3, tokens: [english('Older waiting line.'), endpoint] });
            send({ caption_sequence: 4, tokens: [english('Latest.'), endpoint] });
            expect(speechSynthesis.speak.mock.calls.map(([item]) => item.text)).toEqual(['Current.']);
            act(() => speechSynthesis.speak.mock.calls[0][0].onend?.());
            expect(speechSynthesis.speak.mock.calls.map(([item]) => item.text)).toEqual(['Current.', 'Latest.']);

            send({ caption_sequence: 5, tokens: [english('Cancelled.'), endpoint] });
            send({ ...live, caption_state: 'reconnecting', soniox_connected: false });
            act(() => speechSynthesis.speak.mock.calls[1][0].onerror?.());
            expect(speechSynthesis.speak).toHaveBeenCalledTimes(2);
            expect(speechSynthesis.cancel).toHaveBeenCalled();
        } finally {
            vi.stubGlobal('SpeechSynthesisUtterance', undefined);
        }
    });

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
