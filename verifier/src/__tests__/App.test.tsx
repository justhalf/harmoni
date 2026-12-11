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
        if (path === `${rootPath}/editorial`) return json({ suggestions: [], draft: null, current_edition_id: null, ready: false });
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

async function openEditor() {
    fireEvent.click(await screen.findByRole('button', { name: /Paulus menulis/ }));
    fireEvent.click(screen.getByRole('button', { name: 'Edit passage' }));
}

beforeEach(() => {
    vi.restoreAllMocks();
    sessionStorage.clear();
    localStorage.clear();
    window.history.replaceState(null, '', '/');
});

describe('Verifier assignment', () => {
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
        fireEvent.click(accept);
        expect(await screen.findByRole('button', { name: /Paulus menulis/ })).toBeInTheDocument();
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
        expect(await screen.findByRole('button', { name: /Paulus menulis/ })).toBeVisible();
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
            expect(await screen.findByRole('button', { name: /Paulus menulis/ })).toBeVisible();
        } else {
            expect(await screen.findByRole('alert')).toHaveTextContent('could not confirm acceptance');
            expect(screen.getByRole('button', { name: 'Accept as Maya · KU1' })).toBeEnabled();
        }
        expect(fetcher.mock.calls.filter(([path]) => path === acceptPath)).toHaveLength(1);
        expect(fetcher.mock.calls.filter(([path]) => path === '/api/verifier/session')).toHaveLength(1);
    });

    it('removes previous service drafts if the assignment is revoked', async () => {
        const key = `harmoni-verifier-draft-v1:${service.service_id}:${assignment.assignment_id}`;
        sessionStorage.setItem(key, JSON.stringify({ [passage.passage_id]: { base: passage, edited: passage } }));
        mockServer((path) => path === `${rootPath}/snapshot` ? json({}, 401) : undefined);
        render(<App />);
        expect(await screen.findByRole('alert')).toHaveTextContent('Verifier access ended');
        expect(sessionStorage.getItem(key)).toBeNull();
        expect(screen.queryByText(passage.id)).not.toBeInTheDocument();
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
        expect(screen.getByText(/Your draft stays on this device/)).toBeVisible();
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
        await screen.findByRole('button', { name: /Paulus menulis/ });
        fireEvent.click(await screen.findByRole('button', { name: 'Review queue (1)' }));
        fireEvent.click(await screen.findByRole('button', { name: 'Open flag' }));
        const details = within(screen.getByRole('region', { name: 'Private flag details' }));
        expect(details.getByText('4 reporting browsers')).toBeInTheDocument();
        expect(details.getByText('ID and EN')).toBeInTheDocument();
        fireEvent.click(details.getByRole('button', { name: 'Resolve as reviewed' }));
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
            if (path === `${rootPath}/editorial`) {
                return json({ draft: null, suggestions: [{ suggestion_id: 's1', passage_id: passage.passage_id,
                    base_revision: 1, state: 'open', changes: { en: 'Peace.' } }] });
            }
        });
        render(<App />);
        expect(await screen.findByRole('button', { name: 'Review queue (2)' })).toBeInTheDocument();
        fireEvent.click(screen.getByRole('button', { name: 'Review queue (2)' }));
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
        fireEvent.click(await screen.findByRole('button', { name: 'Review queue (1)' }));
        fireEvent.click(screen.getByRole('button', { name: 'Open flag' }));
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
        fireEvent.click(await screen.findByRole('button', { name: 'Review queue (0)' }));
        expect(screen.queryByText('Flag dismissed.')).not.toBeInTheDocument();
    });
});
