import { useEffect, useRef, useState } from 'react';
import {
    orderedPassages, readerRequest, readTabValue, ReaderRequestError, resolveReader, saveTabValue, servicePath,
} from '../readerProtocol';
import type { CaptionState, Edition, Passage, Service, Snapshot, StreamMessage } from '../readerProtocol';

interface SavedSnapshot extends Snapshot {
    savedAt: number;
    edition: Edition | null;
    previous?: ReaderTranscript['previous'];
    corrections?: ReaderTranscript['corrections'];
}

export interface ReaderTranscript {
    serviceId: string;
    passages: Passage[];
    previous: Record<string, Passage>;
    corrections: string[];
    draft: { id: string; en: string };
    status: 'connecting' | CaptionState;
    lastReceived: number | null;
    edition: Edition | null;
    storagePending: boolean;
}

const emptyDraft = { id: '', en: '' };
const cacheLifetime = 24 * 60 * 60 * 1000;
const emptyTranscript = (serviceId: string): ReaderTranscript => ({
    serviceId, passages: [], previous: {}, corrections: [], draft: emptyDraft, status: 'connecting',
    lastReceived: null, edition: null, storagePending: false,
});

export const readerCacheKey = (serviceId: string) => `harmoni-reader-v2:${serviceId}`;

export function cachedReaderSnapshot(serviceId: string): SavedSnapshot | null {
    const snapshot = readTabValue<SavedSnapshot>(readerCacheKey(serviceId));
    return snapshot?.service?.service_id === serviceId && Array.isArray(snapshot.passages) &&
        Number.isSafeInteger(snapshot.cursor) && snapshot.cursor >= 0 &&
        Number.isFinite(snapshot.savedAt) && Date.now() - snapshot.savedAt <= cacheLifetime
        ? snapshot : null;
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
    onAccessLost: (serviceId: string) => void;
    onService: (service: Service) => void;
    onNewEnglish: (text: string) => void;
    onInterruption: () => void;
}

export default function useReaderTranscript(options: Options) {
    const { service, available, live, offline } = options;
    const serviceId = available ? service?.service_id : undefined;
    const archiveEditions = service?.archive_editions === true;
    const callbacks = useRef(options);
    const [transcript, setTranscript] = useState(() => emptyTranscript(''));

    useEffect(() => { callbacks.current = options; }, [options]);

    useEffect(() => {
        if (!serviceId) return;
        let disposed = false;
        let socket: WebSocket | undefined;
        let retryTimer: number | undefined;
        let failures = 0;
        let cursor: number | null = null;
        let recovering = true;
        let current = emptyTranscript(serviceId);
        let currentService = callbacks.current.service;
        let edition: Edition | null = null;
        const abortController = new AbortController();
        const cache = cachedReaderSnapshot(serviceId);

        const publish = (next: ReaderTranscript) => {
            if (disposed) return;
            current = next;
            setTranscript(next);
        };

        const persist = () => {
            if (!currentService || cursor === null || disposed || offline) return;
            saveTabValue(readerCacheKey(serviceId), {
                service: currentService, cursor, passages: current.passages,
                savedAt: current.lastReceived ?? Date.now(), edition,
                previous: current.previous, corrections: current.corrections,
            } satisfies SavedSnapshot);
        };

        if (cache && (!cache.edition || archiveEditions)) {
            cursor = cache.cursor;
            edition = cache.edition;
            publish({
                ...current, status: 'reconnecting', passages: cache.passages, lastReceived: cache.savedAt, edition,
                previous: cache.previous ?? {}, corrections: cache.corrections ?? [],
            });
        } else {
            publish(current);
        }

        const denied = () => {
            saveTabValue(readerCacheKey(serviceId), null);
            callbacks.current.onInterruption();
            callbacks.current.onAccessLost(serviceId);
            publish(emptyTranscript(serviceId));
        };

        const notifyService = (next: Service) => {
            currentService = next;
            callbacks.current.onService(next);
        };

        const acceptSnapshot = (snapshot: Snapshot, resetCursor = false) => {
            if (disposed || snapshot.service.service_id !== serviceId || !Number.isSafeInteger(snapshot.cursor)) return;
            if (!resetCursor && cursor !== null && snapshot.cursor < cursor) return;
            notifyService(snapshot.service);
            const advanced = cursor !== snapshot.cursor;
            cursor = snapshot.cursor;
            if (edition) return;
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

        const loadEdition = async () => {
            try {
                const next = await readerRequest<Edition>(servicePath(serviceId, 'editions/current'), {
                    signal: abortController.signal,
                });
                if (disposed || next.service_id !== serviceId || next.edition_id === edition?.edition_id) return;
                edition = next;
                const passages = orderedPassages(next.passages);
                const changes = snapshotChanges(current, passages);
                publish({
                    ...current, ...changes, passages, edition, status: 'ended', lastReceived: Date.now(),
                });
                persist();
            } catch (error) {
                if (error instanceof ReaderRequestError && [401, 403].includes(error.status)) denied();
                // A published edition may not exist yet.
            } finally {
                if (!disposed) retryTimer = window.setTimeout(() => void loadEdition(), 8_000);
            }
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
            if (event.caption_state) {
                if (event.caption_state !== 'live') callbacks.current.onInterruption();
                publish({
                    ...current, status: event.caption_state,
                    draft: event.caption_state === 'live' ? current.draft : emptyDraft,
                });
                return;
            }
            if (event.type === 'ready' || event.type === 'caught_up') {
                recovering = false;
                return;
            }
            if (event.cursor === undefined || !Number.isSafeInteger(event.cursor)) return;
            if (cursor !== null && event.cursor <= cursor) return;
            if (cursor === null || event.cursor !== cursor + 1 || event.gap) {
                cursor = null;
                socket?.close(4000, 'Snapshot required');
                return;
            }
            cursor = event.cursor;
            if (event.service) {
                notifyService(event.service);
                if (event.service.state === 'ended' || event.service.state === 'interrupted') {
                    callbacks.current.onInterruption();
                    publish({ ...current, status: 'ended', draft: emptyDraft, lastReceived: Date.now() });
                }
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
                if (reauthorize) {
                    const resolved = await resolveReader({ service_id: serviceId }, abortController.signal);
                    if (disposed) return;
                    if (resolved.phase === 'auth' || resolved.service?.service_id !== serviceId) {
                        denied();
                        return;
                    }
                    notifyService(resolved.service);
                    if (resolved.phase !== 'live') return;
                }
                if (cursor === null) await loadSnapshot();
                if (disposed) return;

                recovering = true;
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

        const loadClosedService = async () => {
            try {
                if (!edition) await loadSnapshot();
                // A closed booth transcript is a single snapshot. Only a
                // verified archive resolution may request a hosted edition.
                if (!disposed && archiveEditions) await loadEdition();
            } catch (error) {
                if (disposed) return;
                if (error instanceof ReaderRequestError && [401, 403, 404].includes(error.status)) {
                    denied();
                    return;
                }
                publish({ ...current, status: 'reconnecting' });
                retryTimer = window.setTimeout(() => void loadClosedService(), 8_000);
            }
        };

        if (!offline) {
            if (live) void connect(false);
            else void loadClosedService();
        }

        return () => {
            disposed = true;
            abortController.abort();
            window.clearTimeout(retryTimer);
            socket?.close();
        };
    }, [serviceId, live, offline, archiveEditions]);

    return transcript.serviceId === serviceId ? transcript : emptyTranscript(serviceId ?? '');
}
