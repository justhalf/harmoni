import { useEffect, useRef, useState } from 'react';
import type { RehearsalSource } from './LiveTranscription';

type MeterSignal = 'waiting' | 'quiet' | 'moving' | 'unavailable' | 'connecting' | 'reconnecting';
interface MeterReading {
    level: number;
    signal: MeterSignal;
    detail?: string;
}

const CONNECTING: MeterReading = { level: 0, signal: 'connecting' };

export default function useRehearsalMeter(
    enabled: boolean,
    mode: RehearsalSource['type'],
    filename: string,
    adminToken: string,
    getAccessToken: () => Promise<string>,
) {
    const sourceKey = mode === 'mixer' ? 'mixer' : `file:${filename}`;
    const [latest, setLatest] = useState<{ sourceKey: string; reading: MeterReading } | null>(null);
    const auth = useRef({ adminToken, getAccessToken });
    auth.current = { adminToken, getAccessToken };

    useEffect(() => {
        if (!enabled) {
            setLatest(null);
            return;
        }
        const source: RehearsalSource = mode === 'mixer' ? { type: 'mixer' } : { type: 'file', sample_id: filename };
        const protocol = location.protocol === 'https:' ? 'wss:' : 'ws:';
        let disposed = false;
        let socket: WebSocket;
        let reconnect: number | undefined;
        let freshnessTimer: number | undefined;
        let refreshed = false;

        function show(reading: MeterReading) {
            if (!disposed) setLatest({ sourceKey, reading });
        }

        function connect(token?: string) {
            let terminal = false;
            socket = new WebSocket(`${protocol}//${location.host}/ws/admin/rehearsal`);
            socket.onopen = () => {
                socket.send(JSON.stringify({ access_token: token ?? auth.current.adminToken, source, meter_only: true }));
            };
            socket.onmessage = event => {
                let payload: { type?: string; signal?: MeterSignal; level?: number; detail?: string } | null;
                try { payload = JSON.parse(event.data); } catch { return; }
                if (!payload) return;
                if (payload.type === 'error') {
                    terminal = true;
                    window.clearTimeout(freshnessTimer);
                    show({ level: 0, signal: 'unavailable', detail: payload.detail });
                } else if (payload.type === 'meter' && payload.signal && Number.isFinite(payload.level)) {
                    refreshed = false;
                    show({ level: Math.min(1, Math.max(0, payload.level ?? 0)), signal: payload.signal });
                    window.clearTimeout(freshnessTimer);
                    freshnessTimer = window.setTimeout(() => show({ level: 0, signal: 'waiting' }), 2000);
                }
            };
            socket.onclose = async ({ code }) => {
                window.clearTimeout(freshnessTimer);
                if (disposed || terminal) return;
                if (code === 1008) {
                    if (refreshed) {
                        show({ level: 0, signal: 'unavailable', detail: 'Sign in again to restore the input level.' });
                        return;
                    }
                    refreshed = true;
                    try {
                        const access = await auth.current.getAccessToken();
                        if (!disposed) connect(access);
                    } catch {
                        show({ level: 0, signal: 'unavailable', detail: 'Could not verify admin access for the input level.' });
                    }
                    return;
                }
                if (code === 1000) {
                    show({ level: 0, signal: 'waiting' });
                    return;
                }
                show({ level: 0, signal: 'reconnecting' });
                reconnect = window.setTimeout(connect, 1200);
            };
        }

        show(CONNECTING);
        connect();
        return () => {
            disposed = true;
            window.clearTimeout(reconnect);
            window.clearTimeout(freshnessTimer);
            socket.onopen = null;
            socket.onmessage = null;
            socket.onclose = null;
            socket.close();
        };
    }, [enabled, mode, filename, sourceKey]);

    if (!enabled) return null;
    return latest?.sourceKey === sourceKey ? latest.reading : CONNECTING;
}
