import { useEffect, useRef, useState } from 'react';
import { actionId, ApiError, changedFields, conflictPassage, isUnauthorized, languageLabels, mutation, passagePath, request, servicePath,
    type Assignment, type Correction, type CorrectionReceipt, type EditorialDraft, type EditorialState, type Passage, type ReviewCase, type Suggestion } from './api';
import type { Draft } from './PassageEditor';

export function verifierDraftKey(assignment: Assignment): string {
    return `harmoni-verifier-draft-v1:${assignment.service.service_id}:${assignment.assignment_id}`;
}

function draftKeys(assignmentId: string) {
    try {
        return Object.keys(sessionStorage).filter(key => key.startsWith('harmoni-verifier-draft-v1:') && key.endsWith(`:${assignmentId}`));
    } catch { return []; }
}

export function clearVerifierDrafts(assignmentId: string) {
    try {
        for (const key of draftKeys(assignmentId)) sessionStorage.removeItem(key);
    } catch { /* Storage may be disabled. */ }
}

export function hasOtherDrafts(assignment: Assignment) {
    return draftKeys(assignment.assignment_id).some(key => key !== verifierDraftKey(assignment));
}

function readDrafts(key: string): Record<string, Draft> {
    try {
        const value: unknown = JSON.parse(sessionStorage.getItem(key) ?? '{}');
        return value && typeof value === 'object' && !Array.isArray(value) ? value as Record<string, Draft> : {};
    } catch { return {}; }
}

interface PublishedCorrection { before: Passage; receipt: CorrectionReceipt; text: string }
type ReviewFeedback = (message: string, succeeded: boolean) => void;

export function useVerifierWork({ assignment, onAuthorizedPassage, onRevoked }: {
    assignment: Assignment;
    onAuthorizedPassage: (passage: Passage) => void;
    onRevoked: () => void;
}) {
    const serviceId = assignment.service.service_id;
    const root = servicePath(serviceId);
    const storageKey = verifierDraftKey(assignment);
    const [drafts, setDrafts] = useState(() => readDrafts(storageKey));
    const [published, setPublished] = useState<PublishedCorrection>();
    const [editorial, setEditorial] = useState<EditorialState>();
    const [reports, setReports] = useState<ReviewCase[]>([]);
    const [flagsChecked, setFlagsChecked] = useState(false);
    const [suggestionError, setSuggestionError] = useState(false);
    const [queueMessage, setQueueMessage] = useState('');
    const [notice, setNotice] = useState('');
    const [busy, setBusy] = useState(false);
    const inFlight = useRef(false);
    const editorialRefresh = useRef(0);
    const flagsRefresh = useRef(0);
    const editorialAttempt = useRef<{ payload: string; actionId: string } | undefined>(undefined);

    function clearDrafts() {
        try { sessionStorage.removeItem(storageKey); } catch { /* Storage may be disabled. */ }
        setDrafts({});
    }

    useEffect(() => {
        try {
            if (Object.keys(drafts).length) sessionStorage.setItem(storageKey, JSON.stringify(drafts));
            else sessionStorage.removeItem(storageKey);
        } catch { /* Keep the draft in memory. */ }
    }, [drafts, storageKey]);

    function putDraft(value: Draft) {
        setDrafts((current) => ({ ...current, [value.base.passage_id]: value }));
    }

    function discardDraft(passageId: string) {
        setDrafts((current) => {
            const next = { ...current };
            delete next[passageId];
            return next;
        });
    }

    async function refreshPrivate(withReports: boolean, signal?: AbortSignal, withEditorial = true) {
        const pending = new AbortController();
        const abort = () => pending.abort();
        if (signal?.aborted) return;
        signal?.addEventListener('abort', abort, { once: true });
        const deadline = window.setTimeout(abort, 8_000);
        const calls: Promise<void>[] = [];
        if (withEditorial) {
            const generation = ++editorialRefresh.current;
            calls.push(request<EditorialState>(`${root}/editorial`, { signal: pending.signal }).then((data) => {
                if (!signal?.aborted && editorialRefresh.current === generation) {
                    setEditorial(data);
                    setSuggestionError(false);
                }
            }).catch((error: unknown) => {
                if (!signal?.aborted && editorialRefresh.current === generation) setSuggestionError(true);
                throw error;
            }));
        }
        if (withReports) {
            const generation = ++flagsRefresh.current;
            calls.push(request<{ cases: ReviewCase[] }>(`${root}/flags`, { signal: pending.signal }).then((data) => {
                if (!Array.isArray(data.cases)) throw new Error('Missing flag list');
                if (!signal?.aborted && flagsRefresh.current === generation) {
                    setReports(data.cases);
                    setFlagsChecked(true);
                    setQueueMessage('');
                }
            }).catch((error: unknown) => {
                if (!signal?.aborted && flagsRefresh.current === generation) {
                    setQueueMessage('The review queue could not be refreshed.');
                }
                throw error;
            }));
        }
        const results = await Promise.allSettled(calls);
        window.clearTimeout(deadline);
        signal?.removeEventListener('abort', abort);
        if (signal?.aborted) return;
        if (results.some((result) => result.status === 'rejected' && isUnauthorized(result.reason))) onRevoked();
    }

    async function run(operation: () => Promise<void>, failure: string, feedback?: ReviewFeedback) {
        if (inFlight.current) return;
        inFlight.current = true;
        setBusy(true);
        setNotice('');
        try {
            await operation();
        } catch (error) {
            if (isUnauthorized(error)) onRevoked();
            else if (feedback) feedback(failure, false);
            else setNotice(failure);
        } finally {
            inFlight.current = false;
            setBusy(false);
        }
    }

    function applyCorrection(draft: Draft, receipt: CorrectionReceipt, undo = false) {
        const changed = (receipt.changed ?? Object.keys(draft.pending?.changes ?? {})) as (keyof typeof languageLabels)[];
        const wording = changed.map((language) => languageLabels[language]).join(' and ');
        onAuthorizedPassage(receipt.passage);
        discardDraft(draft.base.passage_id);
        setPublished({ before: draft.base, receipt, text: `${wording} correction ${undo ? 'undone' : 'published'} for ${assignment.service.name}.` });
        if (undo) setNotice('Undo was recorded as a new revision.');
    }

    function publish(draft: Draft, options: { canPublish: boolean; undo?: boolean }) {
        if (!draft.pending && !options.canPublish) return;
        const { base } = draft;
        const requestBody = draft.pending ?? {
            base_revision: base.revision,
            changes: changedFields(base, draft.edited),
            action_id: actionId(),
            case_id: draft.caseTarget?.case_id,
            case_version: draft.caseTarget?.version,
            suggestion_id: draft.suggestionId,
        } satisfies Correction;
        if (!Object.keys(requestBody.changes).length) return;
        void run(async () => {
            const pending = { ...draft, pending: requestBody };
            if (draft.pending) {
                try {
                    const receipt = await request<CorrectionReceipt>(`${root}/actions/${encodeURIComponent(requestBody.action_id)}`);
                    applyCorrection(pending, receipt, options.undo);
                    await refreshPrivate(Boolean(requestBody.case_id));
                    return;
                } catch (error) {
                    if (!(error instanceof ApiError) || error.status !== 404) throw error;
                }
                if (!options.canPublish) {
                    putDraft({ ...draft, pending: undefined });
                    setNotice('Publication was not recorded. The draft remains in this tab.');
                    return;
                }
            }
            putDraft(pending);
            try {
                const receipt = await mutation<CorrectionReceipt>(`${passagePath(serviceId, base.passage_id)}/corrections`, requestBody);
                applyCorrection(pending, receipt, options.undo);
                if (requestBody.case_id || requestBody.suggestion_id) await refreshPrivate(Boolean(requestBody.case_id));
            } catch (error) {
                const current = conflictPassage(error);
                if (current) onAuthorizedPassage(current);
                if (error instanceof ApiError && error.status < 500) {
                    putDraft({ ...draft, pending: undefined });
                    setNotice(current ? 'Compare the current wording and reapply your changes.' : 'Publication was refused. Your draft remains in this tab.');
                    if (isUnauthorized(error)) throw error;
                    if (requestBody.case_id || requestBody.suggestion_id) await refreshPrivate(Boolean(requestBody.case_id));
                } else {
                    setNotice('Publication is unconfirmed. Check publication before trying again.');
                }
            }
        }, 'Publication could not be checked. Your draft remains in this tab.');
    }

    function startEditorial() {
        void run(async () => {
            const draft = await mutation<EditorialDraft>(`${root}/editorial/drafts`, { action_id: actionId() });
            setEditorial((current) => ({ current_edition_id: null, suggestions: [], ...current, draft }));
            setNotice('Private draft opened.');
        }, 'Post-service review is unavailable until the sealed transcript is received.');
    }

    function saveEditorial(draft: Draft) {
        const active = editorial?.draft;
        if (!active) return;
        const changes = changedFields(draft.base, draft.edited);
        if (!Object.keys(changes).length) return;
        const payload = {
            base_revision: draft.editorialRevision ?? active.revision,
            changes: [{ passage_id: draft.base.passage_id, ...changes }],
            case_id: draft.caseTarget?.case_id,
            case_version: draft.caseTarget?.version,
            suggestion_id: draft.suggestionId,
        };
        const key = JSON.stringify({ draft_id: active.draft_id, ...payload });
        const id = editorialAttempt.current?.payload === key ? editorialAttempt.current.actionId : actionId();
        void run(async () => {
            editorialAttempt.current = { payload: key, actionId: id };
            try {
                const updated = await mutation<EditorialDraft>(`${root}/editorial/drafts/${encodeURIComponent(active.draft_id)}`, { ...payload, action_id: id }, 'PUT');
                editorialAttempt.current = undefined;
                setEditorial((current) => ({ current_edition_id: null, suggestions: [], ...current, draft: updated }));
                discardDraft(draft.base.passage_id);
                setNotice(draft.caseTarget ? 'Private draft saved and flag resolved.' : 'Private draft saved.');
                if (draft.caseTarget || draft.suggestionId) await refreshPrivate(Boolean(draft.caseTarget));
            } catch (error) {
                if (!(error instanceof ApiError) || error.status !== 409) throw error;
                editorialAttempt.current = undefined;
                await refreshPrivate(Boolean(draft.caseTarget));
                setNotice('The private draft changed. Review the current wording before saving again.');
            }
        }, 'The private draft was not confirmed. Your edit remains in this tab.');
    }

    function flag(passage: Passage) {
        void run(async () => {
            await mutation(`${passagePath(serviceId, passage.passage_id)}/flags`, {
                observed_revision: passage.revision, action_id: actionId(), language: null,
            });
            setNotice('Flag added to the private review queue.');
            await refreshPrivate(true);
        }, 'Flag not confirmed. Check the review queue before retrying.');
    }

    function disposition(report: ReviewCase, state: 'resolved' | 'dismissed', feedback: ReviewFeedback) {
        void run(async () => {
            await mutation(`${root}/flags/${encodeURIComponent(report.case_id)}/disposition`, {
                state, version: report.version, action_id: actionId(),
            });
            flagsRefresh.current += 1;
            setReports((current) => current.map((item) => item.case_id === report.case_id ? { ...item, state } : item));
            feedback(state === 'resolved' ? 'Flag resolved.' : 'Flag dismissed.', true);
            await refreshPrivate(true);
        }, 'The flag could not be updated. Reopen the queue to check its current status.', feedback);
    }

    function decideSuggestion(suggestion: Suggestion, passage: Passage, decision: 'accept' | 'dismiss', inEditorial: boolean, feedback?: ReviewFeedback) {
        void run(async () => {
            const active = inEditorial ? editorial?.draft : null;
            const payload = { action_id: actionId(), draft_id: active?.draft_id, base_revision: active?.revision };
            try {
                const result = await mutation<{ passage?: Passage; draft?: EditorialDraft }>(`${root}/editorial/suggestions/${encodeURIComponent(suggestion.suggestion_id)}/${decision}`, payload);
                if (decision === 'accept' && 'passage' in result && result.passage) onAuthorizedPassage(result.passage);
                if (decision === 'accept' && result.draft) {
                    const draft = result.draft;
                    setEditorial((current) => ({ current_edition_id: null, suggestions: [], ...current, draft }));
                }
                const message = decision === 'dismiss' ? 'Suggestion dismissed.' : active ? 'Suggestion saved in the private draft.' : 'Suggestion accepted.';
                if (feedback) feedback(message, true);
                else setNotice(message);
            } catch (error) {
                const current = conflictPassage(error);
                if (!current) throw error;
                onAuthorizedPassage(current);
                putDraft({ base: passage, edited: { ...passage, ...suggestion.changes }, suggestionId: suggestion.suggestion_id });
                setNotice('The suggested revision is out of date. Compare it with the current wording before publishing.');
            }
            await refreshPrivate(true);
        }, 'The suggestion was not updated. Refresh the queue and compare the current revision.', feedback);
    }

    return { drafts, published, editorial, reports, flagsChecked, suggestionError, queueMessage, notice, busy, clearDrafts, putDraft, discardDraft,
        setNotice, refreshPrivate, publish, startEditorial, saveEditorial, flag, disposition, decideSuggestion };
}
