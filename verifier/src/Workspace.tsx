import { useCallback, useEffect, useEffectEvent, useLayoutEffect, useRef, useState, type UIEvent } from 'react';
import { changedFields, formatPosition, languageLabels, languages, mutation, type Assignment, type Passage, type ReviewCase, type Suggestion } from './api';
import type { Appearance } from './appearance';
import { AppearanceSelect, Brand } from './Identity';
import EditorialRelease from './EditorialRelease';
import PassageEditor, { BilingualText } from './PassageEditor';
import ReviewQueue from './ReviewQueue';
import { card, primary, quiet, secondary } from './ui';
import { useServiceFeed } from './useServiceFeed';
import { useVerifierWork, verifierDraftKey } from './useVerifierWork';

const statuses = {
    connecting: ['Connecting', 'Checking this verifier assignment.'],
    offline: ['Offline', 'The last confirmed passages remain visible. Publishing resumes after reconnection.'],
    prepared: ['Waiting', 'Waiting for AV to start the assigned service.'],
    standby: ['Starting', 'The operator has started this service. Captions are not yet confirmed.'],
    starting: ['Starting', 'Waiting for the translation stream to connect.'],
    live: ['Live', 'This service is on air.'],
    unconfirmed: ['Checking captions', 'The service has started. Translation is awaiting confirmation.'],
    reconnecting: ['Reconnecting', 'Harmoni is restoring translation. The last confirmed passages remain visible.'],
    error: ['Translation unavailable', 'An upstream error interrupted new machine captions.'],
    ending: ['Ending', 'Live publication is closing. Previously published wording remains visible.'],
    ended: ['Ended', 'Live publication is closed for this service.'],
    interrupted: ['Interrupted', 'This service stopped before its normal close.'],
} as const;

function stateLabel(feed: ReturnType<typeof useServiceFeed>) {
    if (feed.state !== 'ready') return statuses[feed.state];
    if (feed.service.state !== 'live') return statuses[feed.service.state];
    if (feed.live?.storage_pending) return ['Saving captions', 'Publication is paused until the booth saves the pending captions.'];
    return statuses[feed.live?.status ?? 'unconfirmed'];
}

export default function Workspace({ assignment, appearance, onAppearance, onLeave }: {
    assignment: Assignment;
    appearance: Appearance;
    onAppearance: (appearance: Appearance) => void;
    onLeave: (reason: string) => void;
}) {
    const revoke = useCallback(() => {
        try { sessionStorage.removeItem(verifierDraftKey(assignment)); } catch { /* Storage may be disabled. */ }
        onLeave('Verifier access ended. Ask AV for a fresh code if you are still assigned to this service.');
    }, [assignment, onLeave]);
    const feed = useServiceFeed(assignment.service, revoke);
    const work = useVerifierWork({ assignment, onAuthorizedPassage: feed.applyReceipt, onRevoked: revoke });
    const service = feed.service;
    const [mode, setMode] = useState<'live' | 'editorial'>(service.state === 'ended' ? 'editorial' : 'live');
    const [view, setView] = useState<'passages' | 'queue'>('passages');
    const [selectedId, setSelectedId] = useState<string>();
    const [reportId, setReportId] = useState<string>();
    const [suggestionId, setSuggestionId] = useState<string>();
    const [pausedAt, setPausedAt] = useState<number>();
    const [statusExpanded, setStatusExpanded] = useState(false);
    const [workspaceExpanded, setWorkspaceExpanded] = useState(false);
    const [accessExpanded, setAccessExpanded] = useState(false);
    const [leaving, setLeaving] = useState(false);
    const list = useRef<HTMLDivElement>(null);
    const panel = useRef<HTMLElement>(null);
    const trigger = useRef<HTMLElement | null>(null);
    const scrollTop = useRef(0);
    const statusDisclosure = useRef<HTMLDivElement>(null);
    const queueTab = useRef<HTMLButtonElement>(null);

    const inEditorial = mode === 'editorial';
    const passages = inEditorial ? work.editorial?.draft?.passages ?? feed.passages : feed.passages;
    const selectedDraft = selectedId ? work.drafts[selectedId] : undefined;
    const report = work.reports.find((item) => item.case_id === (reportId ?? selectedDraft?.caseTarget?.case_id));
    const suggestion = work.editorial?.suggestions?.find((item) => item.suggestion_id === suggestionId && (item.state === 'open' || item.state === 'pending'));
    const selected = passages.find((item) => item.passage_id === selectedId) ?? report?.current;
    const ready = feed.state === 'ready';
    const hasEnded = service.state === 'ended' || service.state === 'interrupted';
    const liveWritable = service.state === 'live' && Boolean(feed.live) && !feed.live?.storage_pending;
    const canWrite = ready && (inEditorial ? Boolean(work.editorial?.draft) : liveWritable);
    const canAdjudicate = ready && (inEditorial ? Boolean(work.editorial?.ready) : liveWritable);
    const latestOrder = feed.passages[feed.passages.length - 1]?.order ?? 0;
    const unread = pausedAt === undefined ? 0 : feed.passages.filter((passage) => passage.order > pausedAt).length;
    const publication = work.published?.receipt.passage.passage_id === selectedId ? work.published : undefined;
    const nextReport = work.reports.find((item) => item.state === 'open' && item.case_id !== report?.case_id);
    const liveText = inEditorial ? feed.passages.find((passage) => passage.passage_id === selectedId) : undefined;
    const [status, explanation] = stateLabel(feed);

    const refreshPrivate = useEffectEvent((signal: AbortSignal) => work.refreshPrivate(view === 'queue', signal));
    useEffect(() => {
        if (!ready || (!inEditorial && view !== 'queue')) return;
        const controller = new AbortController();
        let timer = 0;
        async function update() {
            await refreshPrivate(controller.signal);
            if (!controller.signal.aborted) timer = window.setTimeout(() => void update(), 4500);
        }
        void update();
        return () => { controller.abort(); window.clearTimeout(timer); };
    }, [ready, inEditorial, view, service.state]);

    useLayoutEffect(() => {
        if (!inEditorial && pausedAt === undefined && view === 'passages' && list.current) {
            list.current.scrollTop = list.current.scrollHeight;
            scrollTop.current = list.current.scrollTop;
        }
    }, [inEditorial, latestOrder, pausedAt, view, feed.live?.interim.id, feed.live?.interim.en]);

    useLayoutEffect(() => { if (selectedId) panel.current?.focus({ preventScroll: true }); }, [selectedId]);

    useEffect(() => {
        if (!statusExpanded) return;
        const dismiss = (event: PointerEvent) => {
            if (event.target instanceof Node && !statusDisclosure.current?.contains(event.target)) setStatusExpanded(false);
        };
        document.addEventListener('pointerdown', dismiss);
        return () => document.removeEventListener('pointerdown', dismiss);
    }, [statusExpanded]);

    function select(passage: Passage, origin?: HTMLElement) {
        trigger.current = origin ?? (document.activeElement instanceof HTMLElement ? document.activeElement : null);
        if (pausedAt === undefined) setPausedAt(latestOrder);
        setSelectedId(passage.passage_id);
        setReportId(undefined);
        setSuggestionId(undefined);
        work.setNotice('');
        panel.current?.focus({ preventScroll: true });
    }

    function close() {
        setSelectedId(undefined);
        setReportId(undefined);
        setSuggestionId(undefined);
        const returnTarget = trigger.current?.isConnected ? trigger.current : queueTab.current;
        returnTarget?.focus({ preventScroll: true });
    }

    const handleEscape = useEffectEvent((event: KeyboardEvent) => {
        if (event.key !== 'Escape' || document.querySelector('dialog[open]')) return;
        if (statusExpanded) setStatusExpanded(false);
        else if (workspaceExpanded) setWorkspaceExpanded(false);
        else if (selectedId) close();
    });
    useEffect(() => {
        const handleKey = (event: KeyboardEvent) => handleEscape(event);
        document.addEventListener('keydown', handleKey);
        return () => document.removeEventListener('keydown', handleKey);
    }, []);

    function follow(event: UIEvent<HTMLDivElement>) {
        if (inEditorial || selectedId || view !== 'passages') return;
        const node = event.currentTarget;
        if (node.scrollTop < scrollTop.current - 4 && pausedAt === undefined) setPausedAt(latestOrder);
        scrollTop.current = node.scrollTop;
    }

    async function signOut() {
        setLeaving(true);
        try {
            await mutation('/api/verifier/logout', {});
            work.clearDrafts();
            onLeave('Signed out.');
        } catch {
            work.setNotice('Sign-out could not be confirmed. Try again when connected.');
        } finally {
            setLeaving(false);
        }
    }

    function chooseReport(item: ReviewCase) {
        const passage = passages.find((value) => value.passage_id === item.passage_id) ?? item.current;
        if (!passage) return;
        select(passage);
        setReportId(item.case_id);
    }

    function chooseSuggestion(item: Suggestion) {
        const passage = passages.find((value) => value.passage_id === item.passage_id);
        if (!passage) return;
        select(passage);
        setSuggestionId(item.suggestion_id);
    }

    function edit(passage: Passage, proposed?: Suggestion) {
        const existing = work.drafts[passage.passage_id];
        if (existing) return;
        work.putDraft({
            base: passage,
            edited: proposed ? { ...passage, ...proposed.changes } : { id: passage.id, en: passage.en },
            caseTarget: report?.state === 'open' ? { case_id: report.case_id, version: report.version } : undefined,
            suggestionId: proposed?.suggestion_id,
            editorialRevision: inEditorial ? work.editorial?.draft?.revision : undefined,
        });
        if (proposed && proposed.base_revision !== passage.revision) work.setNotice('This suggestion is based on older wording. Review both fields before publishing.');
    }

    function save() {
        if (!selectedDraft || !selected) return;
        if (inEditorial && !selectedDraft.pending) work.saveEditorial(selectedDraft);
        else work.publish(selectedDraft, { canPublish: canWrite && !inEditorial });
    }

    return <div className="min-h-dvh">
        <header className="sticky top-0 z-10 bg-[var(--harmoni-masthead)] text-[var(--harmoni-on-masthead)]">
            <div className="relative mx-auto flex min-h-12 max-w-6xl flex-wrap items-center gap-x-3 px-3">
                <Brand />
                <span className="min-w-0 break-words text-sm font-semibold">{service.name} · Verifier</span>
                <div ref={statusDisclosure} className="ml-auto">
                    <button type="button" aria-expanded={statusExpanded} aria-controls="verifier-service-status"
                        className="min-h-11 px-1 text-sm font-semibold underline decoration-current/50 underline-offset-4"
                        onClick={() => setStatusExpanded(!statusExpanded)}><span aria-hidden="true">{status === 'Live' ? '●' : '○'} </span>{status}</button>
                    <span className="sr-only" role="status">{status}</span>
                    {statusExpanded && <p id="verifier-service-status" className="absolute right-3 top-full z-30 max-w-[min(20rem,90vw)] rounded-md bg-[var(--harmoni-field)] p-3 text-sm text-[var(--harmoni-text)] shadow-md">{explanation}</p>}
                </div>
            </div>
        </header>
        <main className="mx-auto grid max-w-6xl gap-2 px-2 pt-1 sm:px-3">
            <div className="order-1 flex flex-wrap items-center justify-between gap-x-3 border-t border-[var(--harmoni-divider)] px-2 pb-[env(safe-area-inset-bottom)] lg:order-none lg:border-0">
                <div className="flex flex-wrap gap-1" aria-label="Verifier workspace views">
                    <button className={quiet} type="button" aria-pressed={view === 'passages'} onClick={() => setView('passages')}>All passages</button>
                    <button ref={queueTab} className={quiet} type="button" aria-pressed={view === 'queue'} onClick={() => setView('queue')}>Review queue</button>
                </div>
                {!inEditorial && !selected && pausedAt !== undefined && <button type="button" className={secondary} onClick={() => { close(); setView('passages'); setPausedAt(undefined); }}>
                    Back to live{unread > 0 && ` · ${unread} new`}
                </button>}
                <button type="button" className={quiet} aria-expanded={workspaceExpanded} aria-controls="workspace-options" onClick={() => setWorkspaceExpanded(!workspaceExpanded)}>Workspace</button>
            </div>
            {workspaceExpanded && <section id="workspace-options" className={`${card} order-2 grid gap-2 p-3 lg:order-none`}>
                <p className="font-semibold">Signed in as {assignment.name} · {service.name}</p>
                <p className="text-sm text-[var(--harmoni-secondary)]">{service.day} · Singapore</p>
                <div className="flex flex-wrap gap-2">
                    <button type="button" className={secondary} aria-pressed={!inEditorial} onClick={() => setMode('live')}>Live errata</button>
                    <button type="button" className={secondary} aria-pressed={inEditorial} onClick={() => setMode('editorial')}>Post-service errata</button>
                    <button type="button" className={secondary} aria-expanded={accessExpanded} onClick={() => setAccessExpanded(!accessExpanded)}>Verifier access</button>
                    <button type="button" className={secondary} disabled={leaving} onClick={() => void signOut()}>Sign out</button>
                </div>
                {accessExpanded && <p className="text-sm">Your accepted assignment is for {service.name}. Live correction is available during this service. For post-service access on a new device, ask AV for a fresh sign-in code. AV can revoke your assignment.</p>}
                <AppearanceSelect value={appearance} onChange={onAppearance} />
            </section>}
            {inEditorial && <section className={`${card} grid gap-2 p-3`} aria-label="Post-service errata">
                <h1 className="font-semibold">Post-service errata · {service.name}</h1>
                <p className="text-sm text-[var(--harmoni-secondary)]">{service.day} · Singapore</p>
                {!hasEnded && <p className="text-sm">Review opens after this service ends and its sealed transcript is received.</p>}
                {hasEnded && !work.editorial?.ready && <p role="status" className="text-sm">Sealed transcript or eligibility handoff pending.</p>}
                {hasEnded && work.editorial?.ready && <p className="text-sm text-[var(--harmoni-secondary)]">{work.editorial.receipts?.audio ? 'Transcript and audio received.' : 'Transcript received. Audio may still be pending.'}</p>}
                {hasEnded && work.editorial?.ready && !work.editorial.draft && <button type="button" className={`${primary} justify-self-start`} disabled={!ready || work.busy} onClick={work.startEditorial}>Open private draft</button>}
                {hasEnded && work.editorial && <EditorialRelease service={service} editorial={work.editorial} enabled={ready} onReleased={() => void work.refreshPrivate(true)} />}
            </section>}
            {work.notice && !selected && <p role="status" className="px-2 text-sm">{work.notice}</p>}
            <div className={`grid min-w-0 items-start gap-3 ${selected ? 'lg:grid-cols-[minmax(0,1.25fr)_minmax(0,1fr)]' : ''}`}>
                {view === 'queue' ? <ReviewQueue reports={work.reports} suggestions={work.editorial?.suggestions ?? []}
                    passages={passages} message={work.queueMessage} onReport={chooseReport} onSuggestion={chooseSuggestion} /> :
                    <div ref={list} onScroll={follow} aria-label="Settled passages" className="max-h-[calc(100dvh-7rem)] min-w-0 overflow-y-auto overscroll-contain rounded-md bg-[var(--harmoni-surface)] lg:max-h-[calc(100dvh-9rem)]">
                        <div className="sr-only lg:not-sr-only lg:grid lg:grid-cols-[4rem_1fr_1fr] lg:gap-3 lg:border-b lg:border-[var(--harmoni-divider)] lg:px-3 lg:py-2 lg:text-xs lg:font-semibold">
                            <span>Time</span><span>Indonesian transcript</span><span>English translation</span>
                        </div>
                        {!passages.length && <p className="p-3" role="status">{service.state === 'prepared' ? 'Waiting for the assigned service to start.' : 'Settled passages will appear here.'}</p>}
                        {passages.map((passage) => <button key={passage.passage_id} type="button" aria-pressed={selectedId === passage.passage_id}
                            className={`grid w-full min-w-0 grid-cols-[3rem_minmax(0,1fr)] items-start gap-2 border-b border-l-2 border-b-[var(--harmoni-divider)] px-2 py-3 text-left lg:grid-cols-[4rem_minmax(0,1fr)_minmax(0,1fr)] lg:gap-3 lg:px-3 ${selectedId === passage.passage_id ? 'border-l-[var(--harmoni-gold-text)] bg-[var(--harmoni-field)]' : 'border-l-transparent'}`}
                            onClick={(event) => select(passage, event.currentTarget)}>
                            <span className="pt-0.5 text-xs tabular-nums text-[var(--harmoni-secondary)]">{formatPosition(passage.start_ms)}</span>
                            {languages.map((language) => <span key={language} className={`col-start-2 grid min-w-0 grid-cols-[2rem_minmax(0,1fr)] items-baseline gap-1 text-sm lg:col-start-auto lg:row-start-auto lg:block ${language === 'id' ? 'row-start-1' : 'row-start-2'}`}>
                                <span aria-label={languageLabels[language]} className="text-xs font-semibold text-[var(--harmoni-secondary)] lg:sr-only">{language.toUpperCase()}</span>
                                <span lang={language} className="min-w-0 whitespace-pre-wrap break-words">{passage[language] || (language === 'en' ? <span lang="en" className="text-[var(--harmoni-secondary)]">English pending</span> : '—')}</span>
                            </span>)}
                            {passage.gap && <span className="col-start-2 text-xs font-semibold text-[var(--harmoni-caution)] lg:col-span-2">Capture gap</span>}
                            {(work.drafts[passage.passage_id] || (passage.origin === 'verifier' && passage.changed?.length)) && <span className="col-start-2 text-xs font-semibold text-[var(--harmoni-gold-text)] lg:col-span-2">{work.drafts[passage.passage_id] ? 'Draft on this device' : 'Edited'}</span>}
                        </button>)}
                        {!inEditorial && feed.live && (feed.live.interim.id || feed.live.interim.en) && <section className="grid gap-1 p-3 text-sm text-[var(--harmoni-secondary)]" aria-label="Transcribing">
                            <h2 className="font-semibold">Transcribing</h2><BilingualText text={feed.live.interim} />
                        </section>}
                    </div>}
                {selected && <PassageEditor key={selected.passage_id} serviceId={service.service_id}
                    passage={selected} liveText={liveText} draft={selectedDraft} ready={ready} canWrite={canWrite} canAdjudicate={canAdjudicate}
                    livePaused={service.state === 'live' && !inEditorial}
                    editorial={inEditorial} editorialRevision={inEditorial ? work.editorial?.draft?.revision : undefined} busy={work.busy} panel={panel} notice={work.notice}
                    report={report?.state === 'open' ? report : undefined} suggestion={suggestion}
                    onNextReport={view === 'queue' && nextReport ? () => chooseReport(nextReport) : undefined}
                    receipt={publication?.text} undoAvailable={Boolean(!inEditorial && publication && selected.revision === publication.receipt.passage.revision)}
                    backToLive={!inEditorial ? { unread, follow: () => { close(); setView('passages'); setPausedAt(undefined); } } : undefined}
                    onClose={close} onEdit={() => edit(selected)} onUpdate={work.putDraft}
                    onReconcileReport={(keep) => {
                        if (!selectedDraft) return;
                        work.putDraft({ ...selectedDraft, caseTarget: keep && report?.state === 'open' ? { case_id: report.case_id, version: report.version } : undefined });
                        if (!keep && report?.state !== 'open') setReportId(undefined);
                    }}
                    onReapply={() => {
                        if (!selectedDraft) return;
                        work.putDraft({ ...selectedDraft, base: selected,
                            edited: { ...selected, ...changedFields(selectedDraft.base, selectedDraft.edited) }, editorialRevision: work.editorial?.draft?.revision });
                        work.setNotice('Draft reapplied to the current wording. Review before publishing.');
                    }}
                    onDiscard={() => { work.discardDraft(selected.passage_id); work.setNotice(''); }} onSave={save}
                    onFlag={() => work.flag(selected)}
                    onDisposition={(state) => {
                        if (report) work.disposition(report, state);
                        else if (suggestion && state === 'dismissed') work.decideSuggestion(suggestion, selected, 'dismiss', inEditorial);
                    }}
                    onUseSuggestion={(publish) => {
                        if (!suggestion) return;
                        if (publish) work.decideSuggestion(suggestion, selected, 'accept', inEditorial);
                        else edit(selected, suggestion);
                    }}
                    onUndo={() => {
                        if (!publication) return;
                        const prior = { id: selected.id, en: selected.en };
                        for (const language of languages) {
                            if (publication.receipt.changed.includes(language)) prior[language] = publication.before[language];
                        }
                        work.publish({ base: selected, edited: prior }, { canPublish: canWrite && !inEditorial, undo: true });
                    }} />}
            </div>
        </main>
    </div>;
}
