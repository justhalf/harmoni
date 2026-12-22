import { act, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import Viewer from '../Viewer';
import { ReaderServices } from '../components/ReaderPanels';
import type { Passage, Resolution, Service } from '../readerProtocol';

class ReaderSocket {
    static connections: ReaderSocket[] = [];
    onopen: (() => void) | null = null;
    onmessage: ((message: { data: string }) => void) | null = null;
    onclose: ((event: { code: number }) => void) | null = null;
    send = vi.fn();
    close = vi.fn();
    constructor() {
        ReaderSocket.connections.push(this);
        setTimeout(() => this.onopen?.(), 0);
    }
}

const service: Service = {
    service_id: 'ku1-20261213', name: 'KU1', day: '2026-12-13', state: 'live', edition_id: 'live-edition',
};
const nextService: Service = {
    service_id: 'ku2-20261213', name: 'KU2', day: '2026-12-13', state: 'live', edition_id: 'next-edition',
};
const passage: Passage = {
    passage_id: 'passage-a', order: 1, revision: 1, id: 'Jemaat di Filipina.', en: 'The church in the Philippines.',
    start_ms: 916_000, origin: 'machine',
};

function resolution(service: Service | null, phase: Resolution['phase'], services: Service[] = [], currentService: Service | null = service): Resolution {
    return { phase, service, services, current_service: currentService };
}

function json(body: object, status = 200) {
    return new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } });
}

function fixture(options: {
    getPassage?: () => Passage;
    getResolution?: (request: { passphrase?: string; service_id?: string; join?: boolean }) => Resolution;
    sendFlag?: (body: { language: string | null; action_id: string; observed_revision: number }) => Response | Promise<Response>;
} = {}) {
    return vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
        const url = String(input);
        if (url === '/api/viewer/resolve') {
            const body = JSON.parse(String(init?.body ?? '{}'));
            return json(options.getResolution?.(body) ?? resolution(service, 'live', [service]));
        }
        if (url === '/health') return json({ status: 'online' });
        if (url.endsWith('/snapshot')) {
            const current = url.includes(nextService.service_id) ? nextService : service;
            return json({ cursor: 3, service: current, passages: current === service ? [options.getPassage?.() ?? passage] : [] });
        }
        if (url.endsWith('/flags')) {
            const body = JSON.parse(String(init?.body));
            return options.sendFlag?.(body) ?? json({ receipt_id: 'receipt', language: body.language });
        }
        return json({}, 404);
    });
}

async function openPassage() {
    const trigger = await screen.findByRole('button', { name: passage.en });
    fireEvent.click(trigger);
    const flag = screen.getByRole('button', { name: 'Flag this passage' });
    return { trigger, flag };
}

async function openFlag() {
    const { flag, trigger } = await openPassage();
    fireEvent.click(flag);
    const dialog = screen.getByRole('dialog', { name: 'Flag passage' });
    return { trigger, dialog };
}

function stream(frame: object) {
    const socket = ReaderSocket.connections[ReaderSocket.connections.length - 1];
    act(() => socket.onmessage?.({ data: JSON.stringify(frame) }));
}

function transcriptLayout(pane: HTMLElement) {
    const layout = { width: 390, height: 300, content: 1_300 };
    let top = 0;
    Object.defineProperties(pane, {
        clientWidth: { get: () => layout.width },
        clientHeight: { get: () => layout.height },
        scrollHeight: { get: () => layout.content },
        scrollTop: {
            get: () => top,
            set: (value: number) => { top = Math.max(0, Math.min(value, layout.content - layout.height)); },
        },
    });
    return layout;
}

describe('service-aware Viewer', () => {
    beforeEach(() => {
        vi.stubGlobal('WebSocket', ReaderSocket);
        ReaderSocket.connections = [];
        localStorage.clear();
        sessionStorage.clear();
        history.replaceState(null, '');
    });

    afterEach(() => {
        vi.useRealTimers();
        vi.restoreAllMocks();
        vi.unstubAllGlobals();
    });

    it.each([404, 405])('does not fall back to an unscoped feed when resolution returns %i', async status => {
        const requests = vi.spyOn(globalThis, 'fetch').mockResolvedValueOnce(json({}, status));
        render(<Viewer />);
        expect(await screen.findByText('This service is unavailable to this browser.')).toBeVisible();
        expect(requests.mock.calls.map(([url]) => url)).toEqual(['/api/viewer/resolve']);
        expect(requests.mock.calls[0][1]?.redirect).toBe('error');
        expect(ReaderSocket.connections).toHaveLength(0);
    });

    it.each([false, true])('loads one closed snapshot and checks editions only with archive support (%s)', async archive => {
        vi.useFakeTimers();
        const ended: Service = { ...service, state: 'ended', ...(archive ? { archive_editions: true } : {}) };
        const requests = vi.spyOn(globalThis, 'fetch').mockImplementation(async input => {
            const url = String(input);
            if (url === '/api/viewer/resolve') return json(resolution(ended, 'ended', [ended]));
            if (url.endsWith('/snapshot')) return json({ service: ended, cursor: 3, passages: [passage] });
            if (url.endsWith('/editions/current')) return json({
                service_id: ended.service_id, edition_id: 'published', published_at: '2026-12-13T14:10:00Z',
                passages: [{ ...passage, en: 'Approved correction.' }],
            });
            return json({}, 404);
        });
        render(<Viewer />);
        await act(async () => { await vi.advanceTimersByTimeAsync(0); });
        await act(async () => { await vi.advanceTimersByTimeAsync(20_000); });
        const paths = requests.mock.calls.map(([url]) => String(url));
        expect(paths.filter(path => path.endsWith('/snapshot'))).toHaveLength(1);
        expect(paths.filter(path => path.endsWith('/editions/current'))).toHaveLength(archive ? 3 : 0);
        expect(paths.some(path => path.startsWith('/v1/'))).toBe(false);
        expect(screen.getByRole('button', { name: archive ? 'Approved correction.' : passage.en })).toBeVisible();
    });

    it('gives English the primary reading pane when the original is visible', async () => {
        fixture();
        render(<Viewer />);
        await screen.findByRole('button', { name: passage.en });
        const toggle = screen.getByRole('switch', { name: 'Original' });
        fireEvent.click(toggle);
        const english = screen.getByRole('region', { name: 'English caption transcript' });
        const original = screen.getByRole('region', { name: 'Original Indonesian transcript' });
        expect(english).toHaveClass('bg-white', 'dark:bg-[var(--harmoni-surface)]');
        expect(original).toHaveClass('bg-[var(--harmoni-canvas)]', 'text-[var(--harmoni-secondary)]');
        expect(within(english).getByText(passage.en)).toBeVisible();
        expect(within(original).getByText(passage.id)).toBeVisible();
        fireEvent.click(toggle);
        expect(original).not.toBeInTheDocument();
        expect(english).toHaveClass('bg-[var(--harmoni-surface)]');
    });

    it('resolves the passphrase before requesting a scoped snapshot and socket', async () => {
        const fetcher = fixture({
            getResolution: body => body.passphrase === 'service-passphrase'
                ? resolution(service, 'live', [service]) : resolution(null, 'auth'),
        });
        render(<Viewer />);
        const field = await screen.findByLabelText('Session passphrase');
        await waitFor(() => expect(field).toBeEnabled());
        expect(fetcher.mock.calls.some(([input]) => String(input).includes('/snapshot'))).toBe(false);
        fireEvent.change(field, { target: { value: 'service-passphrase' } });
        fireEvent.click(screen.getByRole('button', { name: 'Open live captions' }));
        expect(await screen.findByRole('button', { name: passage.en })).toBeVisible();
        await waitFor(() => expect(ReaderSocket.connections[0]?.send).toHaveBeenCalledWith(JSON.stringify({
            version: 2, service_id: service.service_id, after: 3,
        })));
        expect(history.state.harmoniService).toBe(service.service_id);
    });

    it('reconnects live KU2 through the booth without fetching an archive or KU1', async () => {
        vi.useFakeTimers();
        const requests = fixture({ getResolution: () => resolution(nextService, 'live', [nextService, service]) });
        render(<Viewer />);
        await act(async () => { await vi.advanceTimersByTimeAsync(0); });
        act(() => ReaderSocket.connections[0].onclose?.({ code: 1006 }));
        await act(async () => { await vi.advanceTimersByTimeAsync(2_100); });
        expect(ReaderSocket.connections).toHaveLength(2);
        expect(ReaderSocket.connections[1].send).toHaveBeenCalledWith(JSON.stringify({
            version: 2, service_id: nextService.service_id, after: 3,
        }));
        expect(requests.mock.calls.map(([url]) => url)).toEqual([
            '/api/viewer/resolve', `/api/viewer/services/${nextService.service_id}/snapshot`, '/api/viewer/resolve',
        ]);
        expect(JSON.parse(String(requests.mock.calls[2][1]?.body))).toEqual({ service_id: nextService.service_id });
    });

    it('exposes a selected reading size without a checkmark', async () => {
        fixture({});
        render(<Viewer />);
        expect(await screen.findByRole('button', { name: passage.en })).toBeVisible();
        fireEvent.click(screen.getByRole('button', { name: 'Settings' }));
        const sizes = screen.getByRole('group', { name: 'Reading size' });
        expect(sizes).not.toHaveTextContent('✓');
        const regular = within(sizes).getByRole('button', { name: 'Regular' });
        const larger = within(sizes).getByRole('button', { name: 'Larger' });
        expect(regular).toHaveAttribute('aria-pressed', 'true');
        fireEvent.click(larger);
        expect(larger).toHaveAttribute('aria-pressed', 'true');
        expect(regular).toHaveAttribute('aria-pressed', 'false');
    });

    it('retains a KU1 tab while KU2 is available and joins KU2 only on explicit request', async () => {
        const fetcher = fixture({
            getResolution: body => body.join
                ? resolution(nextService, 'live', [nextService, service])
                : resolution(service, 'ended', [service], nextService),
        });
        render(<Viewer />);
        expect(await screen.findByRole('button', { name: passage.en })).toBeVisible();
        fireEvent.click(screen.getByRole('button', { name: 'User' }));
        const join = within(screen.getByRole('dialog')).getByRole('button', { name: 'Join KU2' });
        expect(fetcher.mock.calls.some(([, init]) => String(init?.body).includes('"join":true'))).toBe(false);
        fireEvent.click(join);
        await waitFor(() => expect(history.state.harmoniService).toBe(nextService.service_id));
        expect(screen.queryByRole('button', { name: passage.en })).not.toBeInTheDocument();
        expect(fetcher.mock.calls.some(([, init]) => String(init?.body).includes('"join":true'))).toBe(true);
    });

    it('opens a previously joined current service without sending a second join', async () => {
        const fetcher = fixture({
            getResolution: body => body.service_id === nextService.service_id
                ? resolution(nextService, 'live', [nextService, service])
                : resolution(service, 'ended', [service, nextService], nextService),
        });
        render(<Viewer />);
        await screen.findByRole('button', { name: passage.en });
        expect(screen.getByText('KU2 is live')).toBeVisible();
        expect(screen.getByRole('button', { name: 'Open KU2' })).toBeVisible();
        fireEvent.click(screen.getByRole('button', { name: 'User' }));
        const menu = within(screen.getByRole('dialog', { name: 'Your services' }));
        expect(menu.queryByRole('button', { name: /Join/ })).toBeNull();
        fireEvent.click(menu.getByRole('button', { name: /^Open KU2/ }));
        await waitFor(() => expect(history.state.harmoniService).toBe(nextService.service_id));
        expect(fetcher.mock.calls.some(([, init]) => String(init?.body).includes('"join":true'))).toBe(false);
    });

    it('keeps both panes live when reflow emits scroll before the resize observer', async () => {
        fixture();
        render(<Viewer />);
        await screen.findByRole('button', { name: passage.en });
        await waitFor(() => expect(ReaderSocket.connections[0]?.send).toHaveBeenCalled());
        fireEvent.click(screen.getByRole('switch', { name: 'Original' }));
        const panes = screen.getAllByRole('region', { name: /transcript$/ });
        expect(panes).toHaveLength(2);
        const layouts = panes.map(transcriptLayout);
        stream({ type: 'interim', status: 'live', en: 'Live translation' });
        panes.forEach((pane, index) => {
            expect(pane.scrollTop).toBe(1_000);
            // The browser clamps to an intermediate bottom. The final layout
            // has 124 px more content below that position when scroll arrives.
            layouts[index].width = 600;
            layouts[index].height = 650;
            pane.scrollTop = pane.scrollTop;
            layouts[index].content += 124;
            fireEvent.scroll(pane);
            expect(pane.scrollTop).toBe(774);
        });
        expect(screen.queryByRole('button', { name: 'Jump to live' })).toBeNull();
        layouts.forEach(layout => { layout.content += 50; });
        stream({ type: 'interim', status: 'live', en: 'Next translation' });
        panes.forEach(pane => expect(pane.scrollTop).toBe(824));
    });

    it('keeps a deliberately selected reading position when resizing rewraps earlier lines', async () => {
        fixture();
        render(<Viewer />);
        const text = await screen.findByRole('button', { name: passage.en });
        await waitFor(() => expect(ReaderSocket.connections[0]?.send).toHaveBeenCalled());
        const pane = screen.getByRole('region', { name: 'English caption transcript' });
        const layout = transcriptLayout(pane);
        let passageTop = 290;
        vi.spyOn(text.closest('[data-passage]')!, 'getBoundingClientRect')
            .mockImplementation(() => new DOMRect(0, passageTop - pane.scrollTop, layout.width, 60));
        stream({ type: 'interim', status: 'live', en: 'Live translation' });
        pane.scrollTop = 300;
        fireEvent.scroll(pane);
        layout.width = 720;
        passageTop = 260;
        fireEvent.scroll(pane);
        expect(pane.scrollTop).toBe(270);
        stream({ type: 'interim', status: 'live', en: 'Next translation' });
        expect(pane.scrollTop).toBe(270);
        fireEvent.click(screen.getByRole('button', { name: 'Jump to live' }));
        expect(pane.scrollTop).toBe(1_000);
    });

    it.each([1, 30])('holds a 60 px upward scroll in %i steps while a new caption arrives', async steps => {
        fixture();
        render(<Viewer />);
        await screen.findByRole('button', { name: passage.en });
        await waitFor(() => expect(ReaderSocket.connections[0]?.send).toHaveBeenCalled());
        const pane = screen.getByRole('region', { name: 'English caption transcript' });
        const layout = transcriptLayout(pane);
        stream({ type: 'interim', status: 'live', en: 'Current sentence' });
        expect(pane.scrollTop).toBe(1_000);
        for (let index = 0; index < steps; index++) {
            pane.scrollTop -= 60 / steps;
            fireEvent.scroll(pane);
        }
        layout.content += 100;
        stream({ type: 'passage.added', cursor: 4, passage: { ...passage, passage_id: 'later', order: 2, en: 'Current sentence' } });
        expect(pane.scrollTop).toBe(940);
        expect(screen.getByText('1 new passage')).toBeVisible();
        fireEvent.click(screen.getByRole('button', { name: 'Jump to live' }));
        expect(pane.scrollTop).toBe(1_100);
    });

    it('opens the original for the newest English line above the persistent dock', async () => {
        fixture();
        render(<Viewer />);
        await screen.findByRole('button', { name: passage.en });
        await waitFor(() => expect(ReaderSocket.connections[0]?.send).toHaveBeenCalled());
        const last = { ...passage, passage_id: 'last', order: 2, en: 'Do not lose hope.', id: 'Jangan putus asa.' };
        stream({ type: 'passage.added', service_id: service.service_id, cursor: 4, passage: last });
        const transcript = screen.getByRole('region', { name: 'English caption transcript' });
        const dock = screen.getByRole('group', { name: 'Reading controls' });
        const trigger = within(transcript).getByRole('button', { name: last.en });
        fireEvent.click(trigger);

        const sheet = screen.getByRole('dialog', { name: 'Selected passage' });
        expect(within(sheet).getByText(last.id)).toBeVisible();
        expect(transcript).not.toContainElement(sheet);
        expect(dock).not.toContainElement(sheet);
        fireEvent.click(within(sheet).getByRole('button', { name: 'Close selected passage' }));
        expect(trigger).toHaveFocus();
    });

    it('does not send or queue a report when opening, toggling or closing the composer', async () => {
        const fetcher = fixture();
        render(<Viewer />);
        let { dialog } = await openFlag();
        expect(document.querySelector('footer')).toHaveAttribute('inert');
        expect(document.querySelector('[aria-label="English caption transcript"]')?.parentElement).toHaveAttribute('inert');
        const id = within(dialog).getByRole('button', { name: 'Indonesian (ID)' });
        const en = within(dialog).getByRole('button', { name: 'English (EN)' });
        fireEvent.click(id);
        fireEvent.click(en);
        fireEvent.click(id);
        expect(id).toHaveAttribute('aria-pressed', 'false');
        expect(en).toHaveAttribute('aria-pressed', 'true');
        fireEvent.click(within(dialog).getByRole('button', { name: 'Cancel' }));
        await waitFor(() => expect(screen.getByRole('button', { name: 'Flag this passage' })).toHaveFocus());
        expect(screen.getByRole('group', { name: 'Reading controls' }).closest('footer')).not.toHaveAttribute('inert');
        fireEvent.click(screen.getByRole('button', { name: 'Flag this passage' }));
        dialog = screen.getByRole('dialog', { name: 'Flag passage' });
        expect(within(dialog).getByRole('button', { name: 'English (EN)' })).toHaveAttribute('aria-pressed', 'false');
        fireEvent.keyDown(dialog, { key: 'Escape' });
        expect(screen.getByRole('dialog', { name: 'Selected passage' })).toBeVisible();
        expect(fetcher.mock.calls.filter(([input]) => String(input).endsWith('/flags'))).toHaveLength(0);
        expect(sessionStorage.getItem(`harmoni-flag-v2:${service.service_id}:live:${passage.passage_id}:1`)).toBeNull();
    });

    it.each([
        { language: null, id: false, en: false },
        { language: 'id', id: true, en: false },
        { language: 'en', id: false, en: true },
        { language: 'both', id: true, en: true },
    ])('sends one durable report when the language is $language', async ({ language, id, en }) => {
        const fetcher = fixture();
        render(<Viewer />);
        const { dialog } = await openFlag();
        if (id) fireEvent.click(within(dialog).getByRole('button', { name: 'Indonesian (ID)' }));
        if (en) fireEvent.click(within(dialog).getByRole('button', { name: 'English (EN)' }));
        const submit = within(dialog).getByRole('button', { name: 'Flag for review' });
        fireEvent.click(submit);
        fireEvent.click(submit);
        const passageSheet = await screen.findByRole('dialog', { name: 'Selected passage' });
        expect(within(passageSheet).getByRole('status')).toHaveTextContent('Flag received · KU1 · 15:16');
        const posts = fetcher.mock.calls.filter(([input]) => String(input).endsWith('/flags'));
        expect(posts).toHaveLength(1);
        expect(JSON.parse(String(posts[0][1]?.body))).toEqual({
            action_id: expect.any(String), observed_revision: 1, language,
        });
    });

    it('keeps the receipt on its passage when the composer closes before the response', async () => {
        let complete!: (response: Response) => void;
        const response = new Promise<Response>(resolve => { complete = resolve; });
        const fetcher = fixture({ sendFlag: () => response });
        render(<Viewer />);
        const { dialog } = await openFlag();
        fireEvent.click(within(dialog).getByRole('button', { name: 'Flag for review' }));
        expect(within(dialog).queryByRole('button', { name: 'Cancel' })).toBeNull();
        fireEvent.click(within(dialog).getByRole('button', { name: 'Close' }));
        fireEvent.click(screen.getByRole('button', { name: 'Close selected passage' }));
        fireEvent.click(screen.getByRole('button', { name: 'Settings' }));
        await act(async () => { complete(json({ receipt_id: 'late', language: null })); });
        expect(screen.getByRole('dialog', { name: 'Settings' })).toBeVisible();
        fireEvent.click(screen.getByRole('button', { name: 'Close settings' }));
        expect(await screen.findByText('Reported privately')).toBeVisible();
        fireEvent.click(screen.getByRole('button', { name: passage.en }));
        expect(screen.getByText('Flag received')).toBeVisible();
        expect(fetcher.mock.calls.filter(([input]) => String(input).endsWith('/flags'))).toHaveLength(1);
    });

    it('hides the email field until provisioned and follows delayed delivery through synchronization', async () => {
        const fetcher = vi.spyOn(globalThis, 'fetch').mockResolvedValue(json({
            status: 'subscribed', cancel_token: 'token', email_delivery: 'pending',
        }));
        const form = (delivery?: Service['email_delivery']) =>
            <ReaderServices service={{ ...service, email_delivery: delivery }} services={[service]} current={null}
                editionId={null} busy={false} error="" onOpen={vi.fn()} onJoin={vi.fn()} />;
        const view = render(form());
        expect(screen.queryByLabelText('Email address')).toBeNull();
        view.rerender(form('disabled'));
        expect(screen.queryByLabelText('Email address')).toBeNull();
        view.rerender(form('pending'));
        fireEvent.change(screen.getByLabelText('Email address'), { target: { value: 'test@example.org' } });
        fireEvent.click(screen.getByRole('checkbox'));
        fireEvent.click(screen.getByRole('button', { name: 'Save email delivery' }));
        expect(await screen.findByText(/Waiting for the archive/)).toBeVisible();
        view.rerender(form('ready'));
        expect(screen.getByText(/one bilingual PDF when KU1/)).toBeVisible();
        view.rerender(form('disabled'));
        expect(screen.queryByLabelText('Email address')).toBeNull();
        expect(screen.getByRole('button', { name: 'Cancel email delivery' })).toBeVisible();
        expect(fetcher).toHaveBeenCalledTimes(1);
    });

    it('keeps a released PDF downloadable and confirms canceling an existing subscription', async () => {
        const key = `harmoni-pdf-subscription:${service.service_id}`;
        localStorage.setItem(key, 'fixture-token');
        const fetcher = vi.spyOn(globalThis, 'fetch').mockResolvedValue(json({ status: 'canceled' }));
        render(<ReaderServices service={service} services={[service]} current={null} editionId="released-1"
            busy={false} error="" onOpen={vi.fn()} onJoin={vi.fn()} />);
        const pdf = screen.getByRole('link', { name: 'Download the bilingual PDF' });
        expect(pdf).toHaveAttribute('href', expect.stringContaining('editions/released-1/pdf'));
        fireEvent.click(screen.getByRole('button', { name: 'Cancel email delivery' }));
        expect(await screen.findByText(/Future email delivery canceled for KU1/)).toBeVisible();
        expect(screen.queryByLabelText('Email address')).toBeNull();
        expect(pdf).toBeVisible();
        expect(localStorage.getItem(key)).toBeNull();
        expect(fetcher.mock.calls[0][1]?.body).toBe(JSON.stringify({ cancel_token: 'fixture-token' }));
    });

    it('revalidates the service and retries the same action after a lost report reply', async () => {
        const sendFlag = vi.fn()
            .mockRejectedValueOnce(new Error('Lost response'))
            .mockResolvedValueOnce(json({ receipt_id: 'receipt', language: 'both' }));
        let latest = passage;
        const fetcher = fixture({ sendFlag, getPassage: () => latest });
        render(<Viewer />);
        const { dialog } = await openFlag();
        fireEvent.click(within(dialog).getByRole('button', { name: 'Indonesian (ID)' }));
        fireEvent.click(within(dialog).getByRole('button', { name: 'English (EN)' }));
        fireEvent.click(within(dialog).getByRole('button', { name: 'Flag for review' }));
        expect(await within(dialog).findByRole('alert')).toHaveTextContent('Flag awaiting connection');
        latest = { ...passage, revision: 2, en: 'An updated translation.' };
        fireEvent.click(within(dialog).getByRole('button', { name: 'Retry flag' }));
        expect(await screen.findByText('Flag received')).toBeVisible();
        expect(sendFlag.mock.calls[1][0].observed_revision).toBe(1);
        expect(sendFlag.mock.calls.map(([action]) => action)).toEqual([sendFlag.mock.calls[0][0], sendFlag.mock.calls[0][0]]);
        expect(fetcher.mock.calls.some(([input, init]) => input === '/api/viewer/resolve' && init?.body === JSON.stringify({ service_id: service.service_id }))).toBe(true);
    });

    it('reads only new live machine translations and keeps just the latest waiting sentence', async () => {
        class Utterance {
            onend: (() => void) | null = null;
            onerror: (() => void) | null = null;
            constructor(readonly text: string) {}
        }
        const synth = {
            getVoices: () => [],
            speak: vi.fn<(utterance: Utterance) => void>(),
            cancel: vi.fn(),
            resume: vi.fn(),
            addEventListener: vi.fn(),
            removeEventListener: vi.fn(),
        };
        vi.stubGlobal('SpeechSynthesisUtterance', Utterance);
        vi.stubGlobal('speechSynthesis', synth);
        fixture();
        render(<Viewer />);
        await screen.findByRole('button', { name: passage.en });
        await waitFor(() => expect(ReaderSocket.connections[0]?.send).toHaveBeenCalled());
        fireEvent.click(screen.getByRole('switch', { name: 'Listen' }));
        stream({ type: 'ready', service_id: service.service_id });
        stream({ type: 'interim', service_id: service.service_id, status: 'live', id: '', en: '' });
        const machine = (cursor: number, en: string, replay = false) => ({
            type: 'passage.added', cursor, replay, service_id: service.service_id,
            passage: { ...passage, passage_id: `machine-${cursor}`, en, order: cursor },
        });
        stream(machine(4, 'Replayed caption.', true));
        stream(machine(5, 'Current caption.'));
        stream(machine(6, 'Obsolete waiting caption.'));
        stream(machine(7, 'Latest caption.'));
        stream({
            type: 'passage.replaced', cursor: 8, service_id: service.service_id,
            passage: { ...passage, revision: 2, en: 'Earlier correction.', origin: 'verifier' },
        });
        expect(synth.speak.mock.calls.map(([utterance]) => utterance.text)).toEqual(['Current caption.']);
        act(() => synth.speak.mock.calls[0][0].onend?.());
        expect(synth.speak.mock.calls.map(([utterance]) => utterance.text)).toEqual(['Current caption.', 'Latest caption.']);
    });

    it('applies an atomic bilingual revision to the selected passage and ignores duplicate events', async () => {
        fixture();
        render(<Viewer />);
        await openPassage();
        await waitFor(() => expect(ReaderSocket.connections[0]?.send).toHaveBeenCalled());
        const corrected = { ...passage, revision: 2, id: 'Jemaat di Filipi.', en: 'The church in Philippi.', origin: 'verifier' as const, changed: ['id', 'en'] };
        stream({ type: 'passage.replaced', service_id: service.service_id, cursor: 4, passage: corrected });
        stream({ type: 'passage.replaced', service_id: service.service_id, cursor: 4, passage });
        const text = within(screen.getByRole('region', { name: 'English caption transcript' }));
        expect(text.getByText('Philippi.')).toHaveClass('underline');
        expect(within(screen.getByRole('dialog', { name: 'Selected passage' })).getByText('Filipi.')).toHaveClass('underline');
        expect(screen.queryByText('Filipina.')).not.toBeInTheDocument();
    });
});
