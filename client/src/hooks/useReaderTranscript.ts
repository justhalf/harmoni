import { useEffect, useRef, useState } from 'react';
import {
    orderedPassages, readerRequest, readTabValue, ReaderRequestError, resolveReader, saveTabValue, servicePath,
} from '../readerProtocol';
import type { CaptionState, Passage, Service, Snapshot, StreamMessage } from '../readerProtocol';

interface SavedSnapshot extends Snapshot {
    savedAt: number;
    previous?: ReaderTranscript['previous'];
    corrections?: ReaderTranscript['corrections'];
}

interface ReaderTranscript {
    serviceId: string;
    passages: Passage[];
    previous: Record<string, Passage>;
    corrections: string[];
    draft: { id: string; en: string };
    status: 'connecting' | CaptionState;
    lastReceived: number | null;
    storagePending: boolean;
}

const emptyDraft = { id: '', en: '' };
const cacheLifetime = 24 * 60 * 60 * 1000;
const emptyTranscript = (serviceId: string): ReaderTranscript => ({
    serviceId, passages: [], previous: {}, corrections: [], draft: emptyDraft, status: 'connecting',
    lastReceived: null, storagePending: false,
});

export const readerCacheKey = (serviceId: string) => `harmoni-reader-v3:${serviceId}`;

export function cachedReaderSnapshot(serviceId: string): SavedSnapshot | null {
    const key = readerCacheKey(serviceId);
    const snapshot = readTabValue<SavedSnapshot>(key);
    if (!snapshot) return null;
    const age = Date.now() - snapshot.savedAt;
    if (snapshot.service?.service_id === serviceId && ['live', 'ending', 'ended'].includes(snapshot.service.state) &&
        Array.isArray(snapshot.passages) && Number.isSafeInteger(snapshot.cursor) && snapshot.cursor >= 0 &&
        Number.isFinite(snapshot.savedAt) && age >= 0 && age < cacheLifetime) return snapshot;
    saveTabValue(key, null);
    return null;
}

function snapshotChanges(current: ReaderTranscript, passages: Passage[]) {
    const old = new Map(current.passages.map(passage => [passage.passage_id, passage]));
    const previous = { ...current.previous };
    const corrections = new Set(current.corrections);
    for (const passage of passages) {
        const prior = old.get(passage.passage_id);
        if (prior && passage.revision > prior.revision && passage.origin !== 'machine' &&
            (passage.en !== prior.en || passage.id !== prior.id)) {
            previous[passage.passage_id] = prior;
            corrections.add(passage.passage_id);
        }
    }
    return { previous, corrections: [...corrections] };
}

interface Options {
    service: Service | null;
    available: boolean;
    live: boolean;
    offline: boolean;
    onAccessLost: () => void;
    onService: (service: Service) => void;
    onNewEnglish: (text: string) => void;
    onInterruption: () => void;
}

export default function useReaderTranscript(options: Options) {
    const { service, available, live, offline } = options;
    const serviceId = available ? service?.service_id : undefined;
    const callbacks = useRef(options);
    const latest = useRef<SavedSnapshot | null>(null);
    const [transcript, setTranscript] = useState(() => emptyTranscript(''));

    useEffect(() => { callbacks.current = options; }, [options]);

    useEffect(() => {
        // Keep the same reading position and cursor across End and Resume even
        // when the browser can't fit the transcript in session storage.
        if (latest.current?.service.service_id !== serviceId) latest.current = null;
        if (!serviceId) return;
        let disposed = false;
        let socket: WebSocket | undefined;
        let retryTimer: number | undefined;
        let failures = 0;
        let cursor: number | null = null;
        let recovering = true;
        let current = emptyTranscript(serviceId);
        let currentService = callbacks.current.service;
        let replayedService: Service | undefined;
        const abortController = new AbortController();
        const cache = latest.current ?? cachedReaderSnapshot(serviceId);

        const publish = (next: ReaderTranscript) => {
            if (disposed) return;
            current = next;
            setTranscript(next);
        };

        const persist = () => {
            if (!currentService || cursor === null || disposed || offline || currentService.state === 'interrupted') return;
            latest.current = {
                service: currentService, cursor, passages: current.passages,
                savedAt: current.lastReceived ?? Date.now(),
                previous: current.previous, corrections: current.corrections,
            };
            saveTabValue(readerCacheKey(serviceId), latest.current);
        };

        if (cache) {
            cursor = cache.cursor;
            publish({
                ...current, status: 'reconnecting', passages: cache.passages, lastReceived: cache.savedAt,
                previous: cache.previous ?? {}, corrections: cache.corrections ?? [],
            });
        } else {
            publish(current);
        }

        const denied = () => {
            callbacks.current.onInterruption();
            callbacks.current.onAccessLost();
            publish(emptyTranscript(serviceId));
        };

        const notifyService = (next: Service) => {
            currentService = next;
            callbacks.current.onService(next);
        };

        const applyTransition = (next: Service) => {
            notifyService(next);
            if (next.state === 'ended' || next.state === 'interrupted') {
                callbacks.current.onInterruption();
                publish({ ...current, status: 'ended', draft: emptyDraft, lastReceived: Date.now() });
            }
        };

        const acceptSnapshot = (snapshot: Snapshot, resetCursor = false) => {
            if (disposed || snapshot.service.service_id !== serviceId || !Number.isSafeInteger(snapshot.cursor)) return;
            if (!resetCursor && cursor !== null && snapshot.cursor < cursor) return;
            notifyService(snapshot.service);
            const advanced = cursor !== snapshot.cursor;
            cursor = snapshot.cursor;
            const passages = orderedPassages(snapshot.passages);
            publish({
                ...current,
                ...snapshotChanges(current, passages),
                passages,
                draft: emptyDraft,
                lastReceived: advanced ? Date.now() : current.lastReceived,
                status: snapshot.service.state === 'ended' ? 'ended' : current.status,
            });
            persist();
        };

        const loadSnapshot = async () => {
            const snapshot = await readerRequest<Snapshot>(servicePath(serviceId, 'snapshot'), {
                signal: abortController.signal,
            });
            acceptSnapshot(snapshot);
        };

        const handleStreamEvent = (event: StreamMessage) => {
            if (event.service_id && event.service_id !== serviceId) return;
            if (event.type === 'snapshot' && event.service && event.passages && event.cursor !== undefined) {
                acceptSnapshot({ service: event.service, passages: event.passages, cursor: event.cursor }, true);
                return;
            }
            if (event.type === 'interim') {
                recovering = false;
                const status = event.status ?? 'live';
                if (status !== 'live') callbacks.current.onInterruption();
                publish({
                    ...current,
                    draft: status === 'live' ? { id: event.id ?? '', en: event.en ?? '' } : emptyDraft,
                    status,
                    storagePending: event.storage_pending === true,
                });
                return;
            }
            if (event.type === 'ready') {
                recovering = false;
                if (replayedService) {
                    applyTransition(replayedService);
                    replayedService = undefined;
                    persist();
                }
                return;
            }
            if (event.cursor === undefined || !Number.isSafeInteger(event.cursor)) return;
            if (cursor !== null && event.cursor <= cursor) return;
            if (cursor === null || event.cursor !== cursor + 1) {
                cursor = null;
                socket?.close(4000, 'Snapshot required');
                return;
            }
            cursor = event.cursor;
            if (event.service) {
                // A reconnect may replay End and Resume together. Closing the
                // socket at the historical End would discard the rest of replay.
                if (event.replay && event.service.state !== 'interrupted') replayedService = event.service;
                else applyTransition(event.service);
            }
            const passage = event.passage;
            if (passage) {
                const prior = current.passages.find(item => item.passage_id === passage.passage_id);
                if (!prior || passage.revision > prior.revision) {
                    const passages = orderedPassages([...current.passages.filter(item => item !== prior), passage]);
                    const isFinal = (!prior || !prior.en) && passage.en && passage.origin !== 'verifier';
                    if (isFinal && !recovering && !event.replay && current.status === 'live') {
                        callbacks.current.onNewEnglish(passage.en);
                    }
                    publish({
                        ...current, ...snapshotChanges(current, passages), passages, lastReceived: Date.now(),
                        draft: emptyDraft,
                    });
                }
            }
            persist();
        };

        const connect = async (reauthorize: boolean) => {
            if (disposed) return;
            try {
                if (reauthorize && live) {
                    const resolved = await resolveReader({ service_id: serviceId }, abortController.signal);
                    if (disposed) return;
                    if (resolved.phase === 'auth' || resolved.service?.service_id !== serviceId) {
                        denied();
                        return;
                    }
                    notifyService(resolved.service);
                    if (resolved.phase !== 'live') return;
                }
                // A closed service needs one final booth snapshot, even after a live cursor was saved.
                if (!live || cursor === null) await loadSnapshot();
                if (disposed || !live || currentService?.state === 'ended' || currentService?.state === 'interrupted') return;

                recovering = true;
                replayedService = undefined;
                const scheme = location.protocol === 'https:' ? 'wss:' : 'ws:';
                const connection = new WebSocket(`${scheme}//${location.host}/ws/listen`);
                socket = connection;
                connection.onopen = () => {
                    if (!disposed) connection.send(JSON.stringify({ version: 2, service_id: serviceId, after: cursor }));
                };
                connection.onmessage = ({ data }) => {
                    if (disposed || connection !== socket) return;
                    try {
                        const event = JSON.parse(data) as StreamMessage;
                        handleStreamEvent(event);
                        failures = 0;
                    } catch {
                        // An invalid frame cannot change the authorized transcript.
                    }
                };
                connection.onerror = () => connection.close();
                connection.onclose = ({ code }) => {
                    if (disposed || connection !== socket) return;
                    if (code === 1008) {
                        denied();
                        return;
                    }
                    reconnect();
                };
            } catch (error) {
                if (disposed) return;
                if (error instanceof ReaderRequestError && [401, 403, 404].includes(error.status)) denied();
                else reconnect();
            }
        };

        const reconnect = () => {
            callbacks.current.onInterruption();
            publish({ ...current, status: 'reconnecting', draft: emptyDraft });
            const delay = Math.min(2000 * 2 ** Math.min(failures++, 3), 15_000);
            retryTimer = window.setTimeout(() => void connect(true), delay);
        };

        if (!offline) void connect(false);

        return () => {
            disposed = true;
            abortController.abort();
            window.clearTimeout(retryTimer);
            socket?.close();
        };
    }, [serviceId, live, offline]);

    return transcript.serviceId === serviceId ? transcript : emptyTranscript(serviceId ?? '');
}
