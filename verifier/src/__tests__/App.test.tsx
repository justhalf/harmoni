import { beforeEach, describe, expect, it, vi } from 'vitest';
import { act, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import App from '../App';
import type { Changes, Correction, Passage, ReviewCase } from '../api';

const service = { service_id: 'ku1-service', name: 'KU1', day: '2026-12-11', state: 'live' };
const assignment = { assignment_id: 'maya-ku1', verifier_id: 'maya', name: 'Maya', service };
const invitation = { verifier_id: assignment.verifier_id, name: assignment.name, service, expires_at: 1_797_000_000 };
const previewPath = '/api/verifier/invitations/preview';
const acceptPath = '/api/verifier/invitations/accept';
const passage: Passage = {
    passage_id: 'philippi', order: 1, revision: 1, start_ms: 18_000,
    id: 'Paulus menulis kepada jemaat di Filipina.',
    en: 'Paul wrote to the church in the Philippines.',
};
const rootPath = `/api/verifier/services/${service.service_id}`;
const correctionPath = `${rootPath}/passages/${passage.passage_id}/corrections`;

function json(payload: unknown, status = 200) {
    return new Response(JSON.stringify(payload), { status, headers: { 'Content-Type': 'application/json' } });
}

function mockServer(overrides: (path: string, options?: RequestInit) => Response | Promise<Response> | undefined = () => undefined) {
    return vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, options) => {
        const path = String(input);
        const override = overrides(path, options);
        if (override) return override;
        if (path === '/api/verifier/session') return json(assignment);
        if (path === `${rootPath}/snapshot`) return json({ service, cursor: 1, passages: [passage] });
        if (path.startsWith(`${rootPath}/events?`)) return json({ events: [] });
        if (path === `${rootPath}/live-status`) return json({ status: 'live', interim: { id: '', en: '' } });
        if (path === `${rootPath}/flags`) return json({ cases: [] });
        if (path === `${rootPath}/suggestions`) return json({ suggestions: [] });
        return json({ detail: 'Not found' }, 404);
    });
}

function receipt(request: Correction, current = passage) {
    return {
        action_id: request.action_id,
        cursor: 2,
        changed: Object.keys(request.changes),
        passage: { ...current, ...request.changes, revision: current.revision + 1 },
    };
}

// Wait for the text before checking the accessible button once.
async function findPassageButton() {
    const text = await screen.findByText(passage.id, { selector: 'button [lang="id"]' });
    const row = screen.getByRole('button', { name: /Paulus menulis/ });
    expect(row).toContainElement(text);
    return row;
}

async function findViewButton(name: string) {
    const button = await screen.findByText(name, { selector: 'button' });
    expect(screen.getByRole('button', { name })).toBe(button);
    return button;
}

async function switchView(name: string) {
    const button = await findViewButton(name);
    // Switching views refreshes flags and suggestions.
    await act(async () => { fireEvent.click(button); });
}

async function openEditor() {
    fireEvent.click(await findPassageButton());
    fireEvent.click(screen.getByRole('button', { name: 'Edit passage' }));
}

beforeEach(() => {
    vi.restoreAllMocks();
    sessionStorage.clear();
    localStorage.clear();
    window.history.replaceState(null, '', '/');
});

describe('Verifier assignment', () => {
    it('accepts a personal invite before the first service, then switches services on the same sign-in', async () => {
        window.history.replaceState(null, '', '/#invite=private-link-code');
        const ku2 = { ...service, name: 'KU2', service_id: 'ku2-service', state: 'prepared' };
        const fetcher = mockServer(path => {
            if (path === previewPath) return json({ ...invitation, all_services: true, service: null });
            if (path === acceptPath) return json({ ...assignment, all_services: true, service: null, services: [] });
            if (path === '/api/verifier/session') return json({ ...assignment, all_services: true, services: [service, ku2] });
            if (path.endsWith('/ku2-service/snapshot')) return json({ service: ku2, cursor: 1, passages: [] });
            if (path.includes('/ku2-service/events')) return json({ events: [] });
            if (path === '/api/verifier/logout') return new Response(null, { status: 204 });
        });
        render(<App />);
        fireEvent.click(await screen.findByRole('button', { name: 'Accept as Maya · All services' }));
        await screen.findByRole('heading', { name: 'Signed in as Maya' });
        fireEvent.click(screen.getByRole('button', { name: 'Refresh services' }));
        await findPassageButton();
        fireEvent.change(screen.getByRole('combobox', { name: 'Switch service' }), { target: { value: ku2.service_id } });
        await screen.findByText('Waiting for the assigned service to start.');
        expect(screen.queryByText(passage.id)).not.toBeInTheDocument();
        expect(screen.queryByRole('button', { name: /Paulus menulis/ })).toBeNull();
        expect(fetcher.mock.calls.filter(([path]) => path === acceptPath)).toHaveLength(1);
        fireEvent.click(screen.getByRole('button', { name: 'Workspace' }));
        fireEvent.click(screen.getByRole('button', { name: 'Sign out' }));
        await screen.findByText('Signed out.');
    });

    it('does not admit an audience passphrase and waits for explicit named confirmation', async () => {
        const fetcher = mockServer((path) => {
            if (path === '/api/verifier/session') return json({ detail: 'Sign in' }, 401);
            if (path === previewPath) return json(invitation);
            if (path === acceptPath) return json(assignment);
        });
        render(<App />);
        const input = await screen.findByLabelText('Verifier invitation code');
        fireEvent.change(input, { target: { value: 'private-code' } });
        fireEvent.click(screen.getByRole('button', { name: 'Find my invitation' }));
        const accept = await screen.findByRole('button', { name: 'Accept as Maya · KU1' });
        expect(fetcher.mock.calls.map(([path]) => path)).not.toContain(acceptPath);
        expect(screen.getByText('Awaiting invitation acceptance')).toBeInTheDocument();
        expect(screen.getByText(/Accept this unused invitation by/)).toHaveTextContent(
            'You stay signed in on this device until you sign out or AV revokes your access.',
        );
        fireEvent.click(accept);
        expect(await findPassageButton()).toBeInTheDocument();
        const acceptRequest = fetcher.mock.calls.find(([path]) => path === acceptPath);
        expect(acceptRequest?.[1]).toMatchObject({ method: 'POST', credentials: 'same-origin', body: '{"code":"private-code"}' });
        expect(fetcher.mock.calls.map(([path]) => path)).not.toContain('/api/verify-token');
    });

    it('opens a code link as a preview and removes the credential from the address', async () => {
        window.history.replaceState(null, '', '/#invite=private-link-code');
        const fetcher = mockServer((path) => path === previewPath ? json(invitation) : undefined);
        render(<App />);
        expect(await screen.findByRole('button', { name: 'Accept as Maya · KU1' })).toBeInTheDocument();
        expect(window.location.hash).toBe('');
        expect(fetcher.mock.calls.map(([path]) => path)).toEqual([previewPath]);
    });

    it('clears an unavailable invitation and lets the verifier choose to return to an existing session', async () => {
        window.history.replaceState(null, '', '/#invite=expired-link-code');
        const fetcher = mockServer((path) => path === previewPath ? json({}, 404) : undefined);
        render(<App />);

        expect(await screen.findByRole('alert')).toHaveTextContent('invalid, expired or already used');
        expect(screen.getByLabelText('Verifier invitation code')).toHaveValue('');
        expect(window.location.hash).toBe('');
        expect(fetcher.mock.calls.map(([path]) => path)).toEqual([previewPath]);

        fireEvent.click(screen.getByRole('button', { name: 'Return to my existing session' }));
        expect(await findPassageButton()).toBeVisible();
    });

    it('uses the server clock to clear a preview whose deadline has elapsed', async () => {
        window.history.replaceState(null, '', '/#invite=preview-near-deadline');
        const fetcher = mockServer((path) => path === previewPath
            ? json({ ...invitation, server_time: invitation.expires_at }) : undefined);
        render(<App />);

        expect(await screen.findByRole('alert')).toHaveTextContent('has reached its deadline');
        expect(screen.queryByRole('button', { name: 'Accept as Maya · KU1' })).not.toBeInTheDocument();
        expect(screen.getByLabelText('Verifier invitation code')).toHaveValue('');
        expect(fetcher.mock.calls.map(([path]) => path)).toEqual([previewPath]);
    });

    it('clears the preview when the code becomes unavailable during acceptance', async () => {
        window.history.replaceState(null, '', '/#invite=withdrawn-after-preview');
        mockServer((path) => {
            if (path === previewPath) return json(invitation);
            if (path === acceptPath) return json({}, 404);
        });
        render(<App />);

        fireEvent.click(await screen.findByRole('button', { name: 'Accept as Maya · KU1' }));
        expect(await screen.findByRole('alert')).toHaveTextContent('invalid, expired or already used');
        expect(screen.queryByRole('button', { name: 'Accept as Maya · KU1' })).not.toBeInTheDocument();
        expect(screen.getByLabelText('Verifier invitation code')).toHaveValue('');
    });

    it.each([
        ['the same verifier and service', { ...assignment, name: 'Maya S.' }, true],
        ['a different verifier with the same name', { ...assignment, verifier_id: 'another-maya' }, false],
        ['the same verifier assigned to KU2', { ...assignment, service: { ...service, service_id: 'ku2-service', name: 'KU2' } }, false],
    ])('checks stable IDs when acceptance loses its response and the cookie belongs to %s', async (_scenario, saved, matches) => {
        window.history.replaceState(null, '', '/#invite=private-link-code');
        const fetcher = mockServer((path) => {
            if (path === previewPath) return json(invitation);
            if (path === acceptPath) return Promise.reject(new TypeError('Connection lost'));
            if (path === '/api/verifier/session') return json(saved);
        });
        render(<App />);

        fireEvent.click(await screen.findByRole('button', { name: 'Accept as Maya · KU1' }));
        if (matches) {
            expect(await findPassageButton()).toBeVisible();
        } else {
            expect(await screen.findByRole('alert')).toHaveTextContent('could not confirm acceptance');
            expect(screen.getByRole('button', { name: 'Accept as Maya · KU1' })).toBeEnabled();
        }
        expect(fetcher.mock.calls.filter(([path]) => path === acceptPath)).toHaveLength(1);
        expect(fetcher.mock.calls.filter(([path]) => path === '/api/verifier/session')).toHaveLength(1);
    });

    it('removes previous service drafts if the assignment is revoked', async () => {
        const key = `harmoni-verifier-draft-v1:${service.service_id}:${assignment.assignment_id}`;
        const previous = `harmoni-verifier-draft-v1:other-service:${assignment.assignment_id}`;
        sessionStorage.setItem(previous, '{}');
        sessionStorage.setItem(key, JSON.stringify({ [passage.passage_id]: { base: passage, edited: passage } }));
        mockServer((path) => path === `${rootPath}/snapshot` ? json({}, 401) : undefined);
        render(<App />);
        expect(await screen.findByRole('alert')).toHaveTextContent('Verifier access ended');
        expect(sessionStorage.getItem(key)).toBeNull();
        expect(sessionStorage.getItem(previous)).toBeNull();
        expect(screen.queryByText(passage.id)).not.toBeInTheDocument();
    });
});

describe('Following a live service', () => {
    it.each([60, 2, 1])('keeps the visible passage through %i px scroll steps and rows growing above it', async (step) => {
        mockServer();
        render(<App />);
        const row = await findPassageButton();
        const pane = screen.getByLabelText('Settled passages');
        let above = 0;
        let below = 0;
        Object.defineProperties(pane, {
            scrollHeight: { get: () => 1300 + above + below },
            clientHeight: { value: 300 },
        });
        vi.spyOn(row, 'getBoundingClientRect').mockImplementation(() => {
            const top = 930 + above - pane.scrollTop;
            return { top, bottom: top + 100 } as DOMRect;
        });
        const toggle = screen.getByRole('button', { name: 'Workspace' });
        // Re-render after each simulated layout change.
        fireEvent.click(toggle);
        expect(pane.scrollTop).toBe(1000);
        for (let distance = 0; distance < 60; distance += step) {
            pane.scrollTop -= step;
            fireEvent.scroll(pane);
        }
        below = 100;
        fireEvent.click(toggle);
        expect(pane.scrollTop).toBe(940);
        above = 37;
        fireEvent.click(toggle);
        expect(pane.scrollTop).toBe(977);
        fireEvent.click(screen.getByRole('button', { name: 'Back to live' }));
        expect(pane.scrollTop).toBe(1137);
    });
});

describe('Closed services', () => {
    it('unlocks the existing draft when the same service resumes without automatically publishing it', async () => {
        vi.useFakeTimers();
        try {
            const transition = (cursor: number, state: string) => ({
                type: 'service.changed', service_id: service.service_id, cursor, service: { ...service, state },
            });
            const fetcher = mockServer(path => {
                if (path === `${rootPath}/events?after=1`) return json({ events: [transition(2, 'ended')] });
                if (path === `${rootPath}/events?after=2`) return json({ events: [
                    transition(3, 'live'),
                    { type: 'passage.added', service_id: service.service_id, cursor: 4, passage: {
                        ...passage, passage_id: 'more', order: 2, id: 'Salam.', en: 'Greetings.', gap: true, resume_seconds: 23,
                    } },
                ] });
            });
            render(<App />);
            await act(async () => { await vi.advanceTimersByTimeAsync(0); });
            fireEvent.click(screen.getByRole('button', { name: /Paulus menulis/ }));
            fireEvent.click(screen.getByRole('button', { name: 'Edit passage' }));
            const field = screen.getByRole('textbox', { name: 'English (EN)' });
            fireEvent.change(field, { target: { value: 'Keep my wording.' } });
            await act(async () => { await vi.advanceTimersByTimeAsync(1300); });
            expect(screen.getByText(/This transcript is read-only/)).toBeVisible();
            expect(field).toHaveAttribute('readonly');
            await act(async () => { await vi.advanceTimersByTimeAsync(3000); });
            expect(screen.queryByText(/This transcript is read-only/)).toBeNull();
            expect(field).not.toHaveAttribute('readonly');
            expect(field).toHaveValue('Keep my wording.');
            expect(screen.getByRole('button', { name: 'Publish correction' })).toBeEnabled();
            expect(screen.getByText('Captions resumed')).toBeInTheDocument();
            expect(fetcher.mock.calls.every(([, options]) => options?.method === 'GET')).toBe(true);
        } finally {
            vi.useRealTimers();
        }
    });

    it.each(['ended', 'interrupted'])('shows a read-only %s transcript without contacting an archive', async state => {
        const closed = { ...service, state };
        const fetcher = mockServer(path => {
            if (path === '/api/verifier/session') return json({ ...assignment, service: closed });
            if (path === `${rootPath}/snapshot`) return json({ service: closed, cursor: 1, passages: [passage] });
        });
        render(<App />);
        expect(await screen.findByText('Live editing has ended. This transcript is read-only.')).toBeVisible();
        const workspace = screen.getByRole('button', { name: 'Workspace' });
        fireEvent.click(workspace);
        expect(screen.queryByRole('button', { name: 'Post-service errata' })).not.toBeInTheDocument();
        fireEvent.click(workspace);
        fireEvent.click(await findPassageButton());
        expect(screen.queryByRole('button', { name: 'Edit passage' })).not.toBeInTheDocument();
        expect(screen.queryByRole('button', { name: 'Back to live' })).not.toBeInTheDocument();
        expect(screen.queryByRole('button', { name: 'Flag for later' })).not.toBeInTheDocument();
        await switchView('Review queue (0)');
        await screen.findByText('No open review items.');
        const permittedPaths = ['/api/verifier/session', `${rootPath}/snapshot`, `${rootPath}/flags`, `${rootPath}/events?after=1`];
        expect(fetcher.mock.calls.every(([path, options]) =>
            permittedPaths.includes(String(path)) && options?.method === 'GET')).toBe(true);
    });

    it('checks an unconfirmed live correction after End without ever resubmitting it', async () => {
        const key = `harmoni-verifier-draft-v1:${service.service_id}:${assignment.assignment_id}`;
        const edited = { id: passage.id, en: 'Keep my change.' };
        const pending = { action_id: 'unconfirmed', changes: { en: edited.en }, base_revision: 1 };
        sessionStorage.setItem(key, JSON.stringify({ [passage.passage_id]: { base: passage, edited, pending } }));
        const fetcher = mockServer(path => path === `${rootPath}/snapshot`
            ? json({ service: { ...service, state: 'ended' }, cursor: 2, passages: [passage] }) : undefined);
        render(<App />);
        fireEvent.click(await findPassageButton());
        fireEvent.click(await screen.findByRole('button', { name: 'Check publication' }));
        await screen.findByText(/Publication was not recorded/);
        expect(screen.getByRole('textbox', { name: 'English (EN)' })).toHaveValue(edited.en);
        expect(fetcher.mock.calls.some(([path]) => path === `${rootPath}/actions/unconfirmed`)).toBe(true);
        expect(fetcher.mock.calls.every(([, options]) => options?.method === 'GET')).toBe(true);
    });

    it('retains unsent wording without offering publication when an open tab receives a closed service', async () => {
        const key = `harmoni-verifier-draft-v1:${service.service_id}:${assignment.assignment_id}`;
        const edited = { id: passage.id, en: 'Keep my change.' };
        sessionStorage.setItem(key, JSON.stringify({ [passage.passage_id]: { base: passage, edited } }));
        mockServer(path => path === `${rootPath}/snapshot`
            ? json({ service: { ...service, state: 'ended' }, cursor: 2, passages: [passage] }) : undefined);
        render(<App />);
        expect(await screen.findByText(/This transcript is read-only/)).toBeVisible();
        fireEvent.click(await findPassageButton());
        const field = screen.getByRole('textbox', { name: 'English (EN)' });
        expect(field).toHaveValue(edited.en);
        expect(field).toHaveAttribute('readonly');
        expect(screen.queryByRole('button', { name: 'Publish correction' })).not.toBeInTheDocument();
    });
});

describe('Live corrections', () => {
    it('keeps a local draft and pauses publication while the booth saves captions', async () => {
        const fetcher = mockServer((path) => path === `${rootPath}/live-status`
            ? json({ status: 'live', storage_pending: true, interim: { id: '', en: '' } }) : undefined);
        render(<App />);
        await screen.findAllByText('Saving captions');
        await openEditor();
        const field = screen.getByRole('textbox', { name: 'English (EN)' });
        fireEvent.change(field, { target: { value: 'Peace.' } });
        expect(field).toHaveValue('Peace.');
        expect(screen.getByRole('button', { name: 'Publish correction' })).toBeDisabled();
        expect(screen.getByText(/Your draft stays in this tab/)).toBeVisible();
        expect(fetcher.mock.calls.some(([path]) => path === correctionPath)).toBe(false);
    });

    it.each<[string, Changes]>([
        ['Indonesian-only', { id: 'Paulus menulis kepada jemaat di Filipi.' }],
        ['English-only', { en: 'Paul wrote to the church in Philippi.' }],
        ['bilingual', { id: 'Paulus menulis kepada jemaat di Filipi.', en: 'Paul wrote to the church in Philippi.' }],
    ])('commits the %s changed fields in one attributed revision', async (_case, changes) => {
        const requests: Correction[] = [];
        mockServer((path, options) => {
            if (path !== correctionPath) return;
            const request = JSON.parse(String(options?.body)) as Correction;
            requests.push(request);
            return json(receipt(request));
        });
        render(<App />);
        await openEditor();
        if (changes.id) fireEvent.change(screen.getByRole('textbox', { name: 'Indonesian (ID)' }), { target: { value: changes.id } });
        if (changes.en) fireEvent.change(screen.getByRole('textbox', { name: 'English (EN)' }), { target: { value: changes.en } });
        fireEvent.click(screen.getByRole('button', { name: 'Publish correction' }));
        expect(await screen.findByText(/correction published for KU1/)).toBeInTheDocument();
        expect(requests).toHaveLength(1);
        expect(requests[0]).toMatchObject({ base_revision: 1, changes, action_id: expect.any(String) });
        expect(requests[0].changes).toEqual(changes);
    });

    it('keeps an edit on conflict and preserves the other verifier’s field when reapplied', async () => {
        const current = { ...passage, revision: 2, id: 'Paulus menulis kepada saudara-saudara di Filipi.' };
        const requests: Correction[] = [];
        mockServer((path, options) => {
            if (path !== correctionPath) return;
            const request = JSON.parse(String(options?.body)) as Correction;
            requests.push(request);
            return requests.length === 1 ? json({ detail: { current } }, 409) : json(receipt(request, current));
        });
        render(<App />);
        await openEditor();
        fireEvent.change(screen.getByRole('textbox', { name: 'English (EN)' }), { target: { value: 'Paul wrote to the church in Philippi.' } });
        fireEvent.click(screen.getByRole('button', { name: 'Publish correction' }));
        expect(await screen.findByText(/A newer revision is published/)).toBeInTheDocument();
        expect(screen.getByRole('textbox', { name: 'English (EN)' })).toHaveValue('Paul wrote to the church in Philippi.');
        fireEvent.click(screen.getByRole('button', { name: 'Reapply changed fields to revision 2' }));
        expect(screen.getByRole('textbox', { name: 'Indonesian (ID)' })).toHaveValue(current.id);
        fireEvent.click(screen.getByRole('button', { name: 'Publish correction' }));
        expect(await screen.findByText('English correction published for KU1.')).toBeInTheDocument();
        expect(requests[1]).toMatchObject({ base_revision: 2, changes: { en: 'Paul wrote to the church in Philippi.' } });
        expect(requests[1].changes.id).toBeUndefined();
    });

    it('checks an unconfirmed request by its existing action ID before resubmitting', async () => {
        let written: Correction | undefined;
        const fetcher = mockServer((path, options) => {
            if (path === correctionPath) {
                written = JSON.parse(String(options?.body)) as Correction;
                return Promise.reject(new TypeError('Connection lost'));
            }
            if (written && path === `${rootPath}/actions/${written.action_id}`) return json(receipt(written));
        });
        render(<App />);
        await openEditor();
        fireEvent.change(screen.getByRole('textbox', { name: 'English (EN)' }), { target: { value: 'Paul wrote to the church in Philippi.' } });
        fireEvent.click(screen.getByRole('button', { name: 'Publish correction' }));
        fireEvent.click(await screen.findByRole('button', { name: 'Check publication' }));
        expect(await screen.findByText('English correction published for KU1.')).toBeInTheDocument();
        expect(fetcher.mock.calls.filter(([path]) => path === correctionPath)).toHaveLength(1);
        expect(fetcher.mock.calls.some(([path]) => path === `${rootPath}/actions/${written?.action_id}`)).toBe(true);
    });
});

describe('Private review', () => {
    const openFlag: ReviewCase = {
        case_id: 'report-1', source: 'audience', version: 2, state: 'open', passage_id: passage.passage_id,
        observed_revision: 1, created_at: 1_797_000_000, counts: { passage: 1, id: 1, en: 1, both: 1 }, current: passage,
    };

    const suggestion = {
        suggestion_id: 's1', passage_id: passage.passage_id, base_revision: 1,
        state: 'open', changes: { en: 'Paul wrote to the church in Philippi.' },
    };

    it.each(['accept', 'dismiss'])('uses only the live suggestion API to %s a proposal', async decision => {
        const path = `${rootPath}/suggestions`;
        const decisionPath = `${path}/s1/${decision}`;
        let decided = false;
        const fetcher = mockServer(url => {
            if (url === path) return json({ suggestions: decided ? [] : [suggestion] });
            if (url === decisionPath) {
                decided = true;
                return json(decision === 'accept' ? { passage: { ...passage, ...suggestion.changes, revision: 2 } } : {});
            }
        });
        render(<App />);
        await switchView('Review queue (0)');
        fireEvent.click(await screen.findByRole('button', { name: 'Open suggestion' }));
        const name = decision === 'accept' ? 'Accept and publish' : 'Dismiss suggestion';
        fireEvent.click(screen.getByRole('button', { name }));
        await screen.findByText('No open review items.');
        const writes = fetcher.mock.calls.filter(([, options]) => options?.method === 'POST');
        expect(writes).toHaveLength(1);
        expect(writes[0][0]).toBe(decisionPath);
        expect(JSON.parse(String(writes[0][1]?.body))).toEqual({ action_id: expect.any(String) });
        await switchView('All passages');
        expect(screen.getByText(decision === 'accept' ? suggestion.changes.en : passage.en)).toBeVisible();
    });

    it('links an edited live suggestion to its correction', async () => {
        let edited: Correction | undefined;
        mockServer((path, options) => {
            if (path === `${rootPath}/suggestions`) return json({ suggestions: edited ? [] : [suggestion] });
            if (path === correctionPath) {
                edited = JSON.parse(String(options?.body)) as Correction;
                return json(receipt(edited));
            }
        });
        render(<App />);
        await switchView('Review queue (0)');
        fireEvent.click(await screen.findByRole('button', { name: 'Open suggestion' }));
        fireEvent.click(screen.getByRole('button', { name: 'Edit first' }));
        const input = screen.getByRole('textbox', { name: 'English (EN)' });
        expect(input).toHaveValue(suggestion.changes.en);
        expect(screen.queryByRole('button', { name: 'Accept and publish' })).not.toBeInTheDocument();
        const en = 'Paul wrote to the Philippians.';
        fireEvent.change(input, { target: { value: en } });
        fireEvent.click(screen.getByRole('button', { name: 'Publish correction' }));
        await screen.findByText('No open review items.');
        expect(edited).toMatchObject({ base_revision: 1, suggestion_id: suggestion.suggestion_id, changes: { en } });
    });

    it('keeps an unknown or stale count distinct from a verified empty queue', async () => {
        let failing = true;
        mockServer(path => {
            if (path === `${rootPath}/flags`) return failing ? json({}, 503) : json({ cases: [openFlag] });
        });
        render(<App />);
        await switchView('Review queue (—) · Unavailable');
        const retry = screen.getByRole('button', { name: 'Try again' });
        expect(screen.queryByText('No open review items.')).not.toBeInTheDocument();

        failing = false;
        fireEvent.click(retry);
        expect(await findViewButton('Review queue (1)')).toHaveAttribute('aria-pressed', 'true');

        failing = true;
        fireEvent.click(screen.getByRole('button', { name: 'All passages' }));
        expect(await findViewButton('Review queue (1) · Stale')).toBeVisible();
    });

    it.each([
        { id: 0, en: 1, both: 0, language: 'English', focus: 'English (EN)' },
        { id: 1, en: 0, both: 0, language: 'Indonesian', focus: 'Indonesian (ID)' },
        { id: 0, en: 0, both: 1, language: 'Indonesian and English', focus: 'Indonesian (ID)' },
    ])('shows $language before expanding the flag and focuses $focus', async ({ id, en, both, language, focus }) => {
        const report = { ...openFlag, counts: { passage: 0, id, en, both } };
        mockServer(path => path === `${rootPath}/flags` ? json({ cases: [report] }) : undefined);
        render(<App />);
        await switchView('Review queue (1)');
        expect(within(screen.getByRole('article')).getByText(language)).toBeVisible();
        fireEvent.click(screen.getByRole('button', { name: 'Open flag' }));
        fireEvent.click(screen.getByRole('button', { name: 'Edit passage' }));
        expect(screen.getByRole('textbox', { name: focus })).toHaveFocus();
        expect(screen.getAllByRole('textbox')).toHaveLength(2);
        const resolve = screen.getByRole('checkbox', { name: 'Resolve when published' });
        expect(resolve).toBeChecked();
        fireEvent.click(resolve);
        expect(screen.getByRole('button', { name: 'Publish correction' })).toBeDisabled();
        fireEvent.click(resolve);
        expect(screen.getByRole('button', { name: 'Publish and resolve flag' })).toBeDisabled();
    });

    it('retains changes when the verifier cancels discarding an edit or signing out', async () => {
        const confirm = vi.spyOn(window, 'confirm').mockReturnValue(false);
        const fetcher = mockServer();
        render(<App />);
        await openEditor();
        const field = screen.getByRole('textbox', { name: 'English (EN)' });
        fireEvent.change(field, { target: { value: 'Keep this change.' } });
        fireEvent.click(screen.getByRole('button', { name: 'Discard draft' }));
        fireEvent.click(screen.getByRole('button', { name: 'Workspace' }));
        fireEvent.click(screen.getByRole('button', { name: 'Sign out' }));
        expect(confirm).toHaveBeenCalledTimes(2);
        expect(fetcher.mock.calls.some(([path]) => path === '/api/verifier/logout')).toBe(false);
        expect(field).toHaveValue('Keep this change.');
    });

    it('explains a truncated clip and offers one playback control through to replay', async () => {
        const original = URL;
        class AudioURL extends original {
            static createObjectURL() { return 'blob:test-audio'; }
            static revokeObjectURL() { /* local fake */ }
        }
        vi.stubGlobal('URL', AudioURL);
        mockServer(path => path.endsWith('/clip?context=1') ? new Response('clip', { headers: {
            'Content-Type': 'audio/wav', 'X-Clip-State': 'partial', 'X-Clip-Reason': 'size_limit',
            'X-Clip-Duration-Ms': '21845', 'X-Clip-Requested-Ms': '25000',
        } }) : undefined);
        const { container, unmount } = render(<App />);
        try {
            fireEvent.click(await findPassageButton());
            fireEvent.click(screen.getByRole('button', { name: 'Play Indonesian clip' }));
            expect(await screen.findByText(/first 21.85 of 25.00 seconds/)).toBeVisible();
            expect(screen.queryByRole('button', { name: 'More context' })).not.toBeInTheDocument();
            const audio = container.querySelector('audio')!;
            fireEvent.play(audio);
            expect(screen.getByRole('button', { name: 'Pause Indonesian clip' })).toBeVisible();
            fireEvent.ended(audio);
            expect(screen.getByRole('button', { name: 'Replay Indonesian clip' })).toBeVisible();
            expect(screen.getAllByRole('button', { name: /Indonesian clip/ })).toHaveLength(1);
        } finally {
            unmount();
            vi.unstubAllGlobals();
        }
    });

    it('ignores a prior queue refresh after switching views and opening a new flag', async () => {
        let pending: ((response: Response) => void) | undefined;
        let poll = 0;
        const newFlag = { ...openFlag, case_id: 'next', counts: { passage: 0, en: 1, id: 0, both: 0 } };
        mockServer(path => {
            if (path !== `${rootPath}/flags`) return;
            poll += 1;
            if (poll === 2) return new Promise<Response>(resolve => { pending = resolve; });
            return json({ cases: poll === 1 ? [openFlag] : [newFlag] });
        });
        render(<App />);
        await switchView('Review queue (1)');
        await waitFor(() => expect(pending).toBeDefined());
        fireEvent.click(screen.getByRole('button', { name: 'All passages' }));
        const queue = screen.getByRole('button', { name: 'Review queue (1)' });
        expect(queue).toHaveAttribute('aria-pressed', 'false');
        fireEvent.click(queue);
        await screen.findByText('English');
        fireEvent.click(screen.getByRole('button', { name: 'Open flag' }));
        await act(async () => { pending?.(json({ cases: [] })); });
        expect(screen.getByRole('button', { name: 'Close flag' })).toBeVisible();
        expect(screen.getByRole('button', { name: 'Review queue (1)' })).toBeVisible();
    });

    it('shows exclusive reporting groups and resolves a case with its reviewed version', async () => {
        let resolved = false;
        const reports = [openFlag];
        const fetcher = mockServer((path) => {
            if (path === `${rootPath}/flags`) return json({ cases: resolved ? [] : reports });
            if (path === `${rootPath}/flags/report-1/disposition`) {
                resolved = true;
                return json({ state: 'resolved' });
            }
        });
        render(<App />);
        await findPassageButton();
        await switchView('Review queue (1)');
        fireEvent.click(await screen.findByRole('button', { name: 'Open flag' }));
        const details = within(screen.getByRole('region', { name: 'Private flag details' }));
        expect(details.getByText('4 reporting browsers')).toBeInTheDocument();
        expect(details.getByText('ID and EN')).toBeInTheDocument();
        fireEvent.click(details.getByText('Other flag actions'));
        fireEvent.click(details.getByRole('button', { name: 'Resolve without editing' }));
        await waitFor(() => expect(resolved).toBe(true));
        const [, options] = fetcher.mock.calls.find(([path]) => String(path).endsWith('/disposition'))!;
        expect(JSON.parse(String(options?.body))).toMatchObject({ state: 'resolved', version: 2 });
        expect(await screen.findByText('Flag resolved.')).toBeInTheDocument();
        expect(screen.getByRole('button', { name: 'Review queue (0)' })).toBeInTheDocument();
        expect(fetcher.mock.calls.some(([path]) => path === correctionPath)).toBe(false);
    });

    it('counts open flag cases and focuses the editor inside the flag chosen', async () => {
        const second: ReviewCase = { ...openFlag, case_id: 'report-2', source: 'verifier', counts: undefined };
        const resolved: ReviewCase = { ...openFlag, case_id: 'closed', state: 'resolved' };
        mockServer((path) => {
            if (path === `${rootPath}/flags`) return json({ cases: [openFlag, second, resolved] });
            if (path === `${rootPath}/suggestions`) return json({ suggestions: [suggestion] });
        });
        render(<App />);
        await switchView('Review queue (2)');
        expect(await screen.findByRole('button', { name: 'Open suggestion' })).toBeInTheDocument();
        const [firstCard, secondCard] = screen.getAllByRole('article');
        const open = within(secondCard).getByRole('button', { name: 'Open flag' });
        fireEvent.click(open);
        expect(open).toHaveAttribute('aria-expanded', 'true');
        fireEvent.click(within(secondCard).getByRole('button', { name: 'Edit passage' }));
        const field = within(secondCard).getByRole('textbox', { name: 'Indonesian (ID)' });
        expect(field).toHaveFocus();
        expect(within(firstCard).queryByRole('textbox')).not.toBeInTheDocument();
        fireEvent.keyDown(field, { key: 'Escape' });
        expect(open).toHaveFocus();
        expect(open).toHaveAttribute('aria-expanded', 'false');
        expect(screen.getByRole('button', { name: 'Review queue (2)' })).toBeInTheDocument();
    });

    it.each(['before', 'after'])('clears a dismissal when changing views %s the response', async (timing) => {
        let dismissed = false;
        let confirmDismissal: (response: Response) => void = () => { throw new Error('Dismissal not requested'); };
        mockServer((path) => {
            if (path === `${rootPath}/flags`) return json({ cases: dismissed ? [] : [openFlag] });
            if (path === `${rootPath}/flags/report-1/disposition`) {
                return new Promise<Response>((resolve) => { confirmDismissal = resolve; });
            }
        });
        render(<App />);
        await switchView('Review queue (1)');
        fireEvent.click(screen.getByRole('button', { name: 'Open flag' }));
        fireEvent.click(screen.getByText('Other flag actions'));
        const dismiss = await screen.findByRole('button', { name: 'Dismiss flag' });
        await waitFor(() => expect(dismiss).toBeEnabled());
        fireEvent.click(dismiss);
        if (timing === 'before') fireEvent.click(screen.getByRole('button', { name: 'All passages' }));
        await act(async () => {
            dismissed = true;
            confirmDismissal(json({ state: 'dismissed' }));
        });
        if (timing === 'after') {
            expect(await screen.findByText('Flag dismissed.')).toBeInTheDocument();
            fireEvent.click(screen.getByRole('button', { name: 'All passages' }));
        }
        expect(screen.queryByText('Flag dismissed.')).not.toBeInTheDocument();
        await switchView('Review queue (0)');
        expect(screen.queryByText('Flag dismissed.')).not.toBeInTheDocument();
    });
});
