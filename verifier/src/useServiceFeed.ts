import { useEffect, useState } from 'react';
import { ApiError, isUnauthorized, request, servicePath, type FeedEvents, type FeedSnapshot, type LiveStatus, type Passage, type Service } from './api';

function mergePassage(passages: Passage[], incoming: Passage): Passage[] {
    const index = passages.findIndex((passage) => passage.passage_id === incoming.passage_id);
    if (index === -1) return [...passages, incoming].sort((left, right) => left.order - right.order);
    if (passages[index].revision > incoming.revision) return passages;
    return passages.map((passage, position) => position === index ? incoming : passage);
}

export function useServiceFeed(service: Service, onRevoked: () => void) {
    const [snapshot, setSnapshot] = useState<FeedSnapshot>({ service, passages: [], cursor: 0 });
    const [state, setState] = useState<'connecting' | 'ready' | 'offline'>('connecting');
    const [live, setLive] = useState<LiveStatus>();
    const id = service.service_id;

    useEffect(() => {
        let stopped = false;
        let timer: number | undefined;
        let current: FeedSnapshot | undefined;
        let requestController: AbortController | undefined;
        const path = servicePath(id);

        async function poll() {
            requestController = new AbortController();
            const signal = requestController.signal;
            const deadline = window.setTimeout(() => requestController?.abort(), 8_000);
            let interval = 1300;
            try {
                const previousCursor = current?.cursor;
                if (current) {
                    const update = await request<FeedEvents>(`${path}/events?after=${current.cursor}`, { signal });
                    if (update.gap) current = undefined;
                    for (const event of update.events) {
                        if (!current || event.service_id !== id || event.cursor > current.cursor + 1) {
                            current = undefined;
                            break;
                        }
                        if (event.cursor <= current.cursor) continue;
                        current = {
                            service: event.type === 'service.changed' ? event.service : current.service,
                            passages: event.type === 'service.changed' ? current.passages : mergePassage(current.passages, event.passage),
                            cursor: event.cursor,
                        };
                    }
                }
                if (!current) current = await request<FeedSnapshot>(`${path}/snapshot`, { signal });
                if (stopped) return;
                const next = current;
                if (next.cursor !== previousCursor) setSnapshot((previous) => {
                    // A correction receipt can arrive between the request and response.
                    const previousById = new Map(previous.passages.map((passage) => [passage.passage_id, passage]));
                    const passages = next.passages.map((incoming) => {
                        const locallyAcknowledged = previousById.get(incoming.passage_id);
                        return locallyAcknowledged && locallyAcknowledged.revision > incoming.revision ? locallyAcknowledged : incoming;
                    });
                    return { ...next, passages };
                });
                setState('ready');

                if (next.service.state === 'live' || next.service.state === 'ending') {
                    const status = await request<LiveStatus>(`${path}/live-status`, { signal }).catch((error: unknown) => {
                        if (isUnauthorized(error)) throw error;
                        return undefined;
                    });
                    if (!stopped) setLive(status);
                } else {
                    setLive(undefined);
                    interval = 3000;
                }
            } catch (error) {
                if (stopped) return;
                if (isUnauthorized(error)) {
                    stopped = true;
                    onRevoked();
                    return;
                }
                // A stale replay boundary is recoverable through a new authorized snapshot.
                if (error instanceof ApiError && error.status === 409) current = undefined;
                setState('offline');
                setLive(undefined);
                interval = 3000;
            } finally {
                window.clearTimeout(deadline);
                if (!stopped) timer = window.setTimeout(() => void poll(), interval);
            }
        }

        void poll();
        return () => {
            stopped = true;
            requestController?.abort();
            window.clearTimeout(timer);
        };
    }, [id, onRevoked]);

    function applyReceipt(passage: Passage) {
        setSnapshot((previous) => ({ ...previous, passages: mergePassage(previous.passages, passage) }));
    }

    return { ...snapshot, state, live, applyReceipt };
}
