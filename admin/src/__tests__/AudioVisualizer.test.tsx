import { act, cleanup, render, screen } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import AudioVisualizer from '../components/AudioVisualizer';

class MeterSocket {
    static connections: MeterSocket[] = [];
    onopen: (() => void) | null = null;
    onclose: ((event: CloseEvent) => Promise<void>) | null = null;
    onmessage: ((event: MessageEvent) => void) | null = null;
    send = vi.fn();
    close = vi.fn();

    constructor() {
        MeterSocket.connections.push(this);
    }

    deliverSilentAudio() {
        this.onmessage?.(new MessageEvent('message', { data: new Int16Array(1).buffer }));
    }

    disconnect(code: number) {
        return this.onclose?.(new CloseEvent('close', { code }));
    }
}

class MeterAudioContext {
    state = 'suspended';
    createGain = () => ({ gain: { value: 0 }, connect: vi.fn() });
    createAnalyser = () => ({ frequencyBinCount: 1, connect: vi.fn() });
    createChannelSplitter = () => ({ connect: vi.fn() });
    close = vi.fn();
}

describe('Admin audio meter status', () => {
    const fetch = vi.fn();

    beforeEach(() => {
        vi.useFakeTimers();
        MeterSocket.connections = [];
        localStorage.clear();
        vi.stubGlobal('WebSocket', MeterSocket);
        vi.stubGlobal('AudioContext', MeterAudioContext);
        vi.stubGlobal('fetch', fetch);
        vi.stubGlobal('requestAnimationFrame', vi.fn(() => 1));
        vi.stubGlobal('cancelAnimationFrame', vi.fn());
        vi.spyOn(HTMLCanvasElement.prototype, 'getContext').mockImplementation(function (this: HTMLCanvasElement) {
            return {
                canvas: this,
                fillRect: vi.fn(),
                beginPath: vi.fn(),
                moveTo: vi.fn(),
                lineTo: vi.fn(),
                stroke: vi.fn(),
                fillText: vi.fn(),
            } as unknown as CanvasRenderingContext2D;
        });
    });

    afterEach(() => {
        cleanup();
        vi.restoreAllMocks();
        vi.unstubAllGlobals();
        vi.useRealTimers();
        fetch.mockReset();
        localStorage.clear();
    });

    const renderMeter = () => {
        render(<AudioVisualizer wsEndpoint="ws://localhost/ws/admin/audio" adminSessionToken="admin-access" numChannels={1} />);
        return MeterSocket.connections[0];
    };

    it('shows reconnecting until the socket returns and accepts silent audio as a valid feed', () => {
        const first = renderMeter();
        const status = screen.getByRole('status');
        expect(status).toHaveTextContent('Connecting audio meter');
        act(() => first.onopen?.());
        expect(status).toHaveTextContent('Waiting for meter audio');
        act(() => first.deliverSilentAudio());
        expect(status).toBeEmptyDOMElement();

        act(() => { void first.disconnect(1006); });
        expect(status).toHaveTextContent('Reconnecting audio meter');
        act(() => vi.advanceTimersByTime(2000));
        const recovered = MeterSocket.connections[1];
        expect(status).toHaveTextContent('Reconnecting audio meter');
        act(() => recovered.onopen?.());
        expect(status).toHaveTextContent('Waiting for meter audio');
        act(() => recovered.deliverSilentAudio());
        expect(status).toBeEmptyDOMElement();
    });

    it('asks for sign-in when the refresh token is rejected and stops reconnecting', async () => {
        localStorage.setItem('admin_refresh_token', 'expired-refresh');
        fetch.mockResolvedValue({ ok: false, status: 401 });
        const first = renderMeter();
        await act(async () => { await first.disconnect(1008); });

        expect(screen.getByRole('status')).toHaveTextContent('Sign in again to restore the audio meter.');
        act(() => vi.advanceTimersByTime(10000));
        expect(fetch).toHaveBeenCalledTimes(1);
        expect(MeterSocket.connections).toHaveLength(1);
    });

    it('uses a refreshed access token and asks for sign-in if it is also rejected', async () => {
        localStorage.setItem('admin_refresh_token', 'admin-refresh');
        fetch.mockResolvedValue({ ok: true, json: async () => ({ access_token: 'admin-renewed' }) });
        const first = renderMeter();
        await act(async () => { await first.disconnect(1008); });
        expect(screen.getByRole('status')).toHaveTextContent('Reconnecting audio meter');

        act(() => vi.advanceTimersByTime(1000));
        const renewed = MeterSocket.connections[1];
        act(() => renewed.onopen?.());
        expect(renewed.send).toHaveBeenCalledWith(JSON.stringify({ token: 'admin-renewed', is_admin: true }));
        await act(async () => { await renewed.disconnect(1008); });

        expect(screen.getByRole('status')).toHaveTextContent('Sign in again to restore the audio meter.');
        act(() => vi.advanceTimersByTime(10000));
        expect(fetch).toHaveBeenCalledTimes(1);
        expect(MeterSocket.connections).toHaveLength(2);
    });
});
