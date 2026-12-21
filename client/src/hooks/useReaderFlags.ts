import { useRef, useState } from 'react';
import { actionId, readerPost, ReaderRequestError, readTabValue, resolveReader, saveTabValue, servicePath } from '../readerProtocol';
import type { FlagLanguage, Passage } from '../readerProtocol';

interface FlagAction {
    action_id: string;
    observed_revision: number;
    language: FlagLanguage;
    edition_id?: string;
}

export interface Receipt {
    receipt_id: string;
    language: FlagLanguage;
}

export interface FlagState {
    action?: FlagAction;
    sending?: boolean;
    error?: string;
    refused?: boolean;
    receipt?: Receipt;
}

export interface FlagTarget {
    serviceId: string;
    passage: Passage;
    editionId: string | null;
}

// Each revision of the live or published passage has its own contribution.
export function flagKey(serviceId: string, passage: Passage, editionId: string | null) {
    return `${serviceId}:${editionId ?? 'live'}:${passage.passage_id}:${passage.revision}`;
}

const pendingKey = (key: string) => `harmoni-flag-v2:${key}`;
const receiptKey = (key: string) => `harmoni-flag-receipt-v2:${key}`;

function restore(key: string): FlagState {
    const receipt = readTabValue<Receipt>(receiptKey(key));
    if (receipt) return { receipt };
    const action = readTabValue<FlagAction>(pendingKey(key));
    return action ? { action, error: 'Flag awaiting connection. Retry when you are ready.' } : {};
}

// Own submissions in the reader. Closing the sheet only changes what is visible.
export default function useReaderFlags(online: boolean) {
    const [flags, setFlags] = useState<Record<string, FlagState>>({});
    const inFlight = useRef(new Set<string>());
    const lookup = (key: string) => flags[key] ?? restore(key);

    const send = async ({ serviceId, passage, editionId }: FlagTarget, language: FlagLanguage) => {
        const key = flagKey(serviceId, passage, editionId);
        const previous = lookup(key);
        if (inFlight.current.has(key) || previous.receipt || previous.refused) return;
        const action = previous.action ?? {
            action_id: actionId(), observed_revision: passage.revision, language,
            ...(editionId ? { edition_id: editionId } : {}),
        };
        const update = (state: FlagState) => setFlags(current => ({ ...current, [key]: state }));
        const refuse = () => {
            saveTabValue(pendingKey(key), null);
            update({ refused: true, error: 'This passage or its access has changed. Open it again to review the current wording.' });
        };
        inFlight.current.add(key);
        update({ action, sending: true });
        saveTabValue(pendingKey(key), action);
        try {
            if (!online) throw new Error('Offline');
            if (previous.action) {
                // Recheck access, but send the exact original ID and revision for a lost reply.
                const checked = await resolveReader({ service_id: serviceId });
                if (checked.service?.service_id !== serviceId || !['live', 'ended'].includes(checked.phase)) {
                    refuse();
                    return;
                }
            }
            const receipt = await readerPost<Receipt>(servicePath(
                serviceId, `passages/${encodeURIComponent(passage.passage_id)}/flags`,
            ), action);
            saveTabValue(receiptKey(key), receipt);
            saveTabValue(pendingKey(key), null);
            update({ receipt });
        } catch (failure) {
            if (failure instanceof ReaderRequestError && [401, 403, 404, 409, 422].includes(failure.status)) {
                refuse();
            } else if (failure instanceof ReaderRequestError && failure.status === 429) {
                const delay = Number(failure.retryAfter);
                update({ action, error: delay > 0 ? `Too many flags. Retry in ${delay} seconds.` : 'Too many flags. Wait a moment before retrying.' });
            } else {
                update({ action, error: 'Flag awaiting connection. Your report has not been confirmed.' });
            }
        } finally {
            inFlight.current.delete(key);
        }
    };

    const reopen = (key: string) => {
        if (!flags[key]?.refused) return;
        setFlags(current => {
            const next = { ...current };
            delete next[key];
            return next;
        });
    };

    return { flags, lookup, send, reopen };
}
