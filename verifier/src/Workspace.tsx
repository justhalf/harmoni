import { useCallback, useEffect, useEffectEvent, useLayoutEffect, useRef, useState } from 'react';
import { changedFields, formatPosition, languageLabels, languages, mutation, type Assignment, type EditorialState, type Service, type Passage, type ReviewCase, type Suggestion } from './api';
import type { Appearance } from './appearance';
import { AppearanceSelect, Brand, UpdateNotice } from './Identity';
import EditorialRelease from './EditorialRelease';
import PassageEditor, { BilingualText } from './PassageEditor';
import ReviewQueue from './ReviewQueue';
import { card, primary, quiet, secondary } from './ui';
import { usePassageScroll } from './usePassageScroll';
import { useServiceFeed } from './useServiceFeed';
import { hasOtherDrafts, useVerifierWork } from './useVerifierWork';

const statuses = {
    connecting: ['Connecting', 'Checking this verifier assignment.'],
    offline: ['Offline', 'The last confirmed passages remain visible. Reconnect to check the service status.'],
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
    if (feed.state === 'offline' && (feed.service.state === 'ended' || feed.service.state === 'interrupted')) {
        return ['Offline', 'Live publication is closed for this service. The last confirmed passages are read-only.'];
    }
    if (feed.state !== 'ready') return statuses[feed.state];
    if (feed.service.state !== 'live') return statuses[feed.service.state];
    if (feed.live?.storage_pending) return ['Saving captions', 'Publication is paused until the booth saves the pending captions.'];
    return statuses[feed.live?.status ?? 'unconfirmed'];
}

function reviewStatus(editorial: EditorialState | undefined, failed: boolean, offline: boolean): string {
    if (offline) return 'You can read the last confirmed passages offline.';
    if (failed) return 'Post-service editing status could not be checked. Retrying automatically.';
    if (!editorial) return 'Checking post-service editing availability…';
    if (editorial.ready) return 'Post-service editing is available.';
    if (editorial.handoff === 'pending') return 'Waiting for the archive to receive the transcript and reader access details.';
    if (editorial.handoff === 'received') return 'The archive received this service. Post-service editing requires a connection to the archive.';
    return 'Post-service editing is unavailable for this service.';
}

export default function Workspace({ assignment, services, onSwitch, appearance, onAppearance, onLeave }: {
    assignment: Assignment;
    services?: Service[];
    onSwitch: (service: Service) => void;
    appearance: Appearance;
    onAppearance: (appearance: Appearance) => void;
    onLeave: (reason: string) => void;
}) {
    const revoke = useCallback(() => {
        onLeave('Verifier access ended. Ask AV for a fresh code if you are still assigned to this service.');
    }, [onLeave]);
    const feed = useServiceFeed(assignment.service, revoke);
    const work = useVerifierWork({ assignment, onAuthorizedPassage: feed.applyReceipt, onRevoked: revoke });
    const service = feed.service;
    const [mode, setMode] = useState<'live' | 'editorial'>(service.state === 'ended' ? 'editorial' : 'live');
    const [view, setView] = useState<'passages' | 'queue'>('passages');
    const [selectedId, setSelectedId] = useState<string>();
    const [reportId, setReportId] = useState<string>();
    const [suggestionId, setSuggestionId] = useState<string>();
    const [statusExpanded, setStatusExpanded] = useState(false);
    const [workspaceExpanded, setWorkspaceExpanded] = useState(false);
    const [accessExpanded, setAccessExpanded] = useState(false);
    const [leaving, setLeaving] = useState(false);
    const [reviewNotice, setReviewNotice] = useState<{ text: string; succeeded: boolean }>();
    const panel = useRef<HTMLElement>(null);
    const trigger = useRef<HTMLElement | null>(null);
    const statusDisclosure = useRef<HTMLDivElement>(null);
    const queueTab = useRef<HTMLButtonElement>(null);
    const selectionVersion = useRef(0);

    const inEditorial = mode === 'editorial';
    const inQueue = view === 'queue';
    const passages = inEditorial ? work.editorial?.draft?.passages ?? feed.passages : feed.passages;
    const selectedDraft = selectedId ? work.drafts[selectedId] : undefined;
    const report = work.reports.find((item) => item.case_id === (reportId ?? selectedDraft?.caseTarget?.case_id));
    const suggestion = work.editorial?.suggestions?.find((item) => item.suggestion_id === suggestionId && (item.state === 'open' || item.state === 'pending'));
    const selected = passages.find((item) => item.passage_id === selectedId) ?? report?.current;
    const ready = feed.state === 'ready';
    const hasEnded = service.state === 'ended' || service.state === 'interrupted';
    const editorialReady = hasEnded && ready && !work.suggestionError && work.editorial?.ready;
    const endMessage = hasEnded && <p role="status" className="text-sm">
        Live editing has ended. {reviewStatus(work.editorial, work.suggestionError, feed.state === 'offline')}
    </p>;
    const liveWritable = service.state === 'live' && Boolean(feed.live) && !feed.live?.storage_pending;
    const canWrite = inEditorial ? Boolean(editorialReady && work.editorial?.draft) : ready && liveWritable;
    const canAdjudicate = inEditorial ? Boolean(editorialReady) : ready && liveWritable;
    const latestOrder = feed.passages[feed.passages.length - 1]?.order ?? 0;
    const { attachList, follow, pausedAt, pause, resume } = usePassageScroll(latestOrder, inEditorial, inQueue);
    const unread = pausedAt === undefined ? 0 : feed.passages.filter((passage) => passage.order > pausedAt).length;
    const publication = work.published?.receipt.passage.passage_id === selectedId ? work.published : undefined;
    const nextReport = work.reports.find((item) => item.state === 'open' && item.case_id !== report?.case_id);
    const openFlagCount = work.flagsChecked ? work.reports.filter((item) => item.state === 'open').length : undefined;
    const flagsStale = Boolean(work.queueMessage || !ready);
    const flagWarning = ready ? work.queueMessage : 'Waiting for a connection to check flags.';
    const liveText = inEditorial ? feed.passages.find((passage) => passage.passage_id === selectedId) : undefined;
    const [status, explanation] = stateLabel(feed);

    const refreshPrivate = useEffectEvent((signal: AbortSignal) => work.refreshPrivate(true, signal, hasEnded || inEditorial || inQueue));
    useEffect(() => {
        if (!ready) return;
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
        if (!selectedId || !panel.current) return;
        panel.current.focus({ preventScroll: true });
        if (inQueue) panel.current.scrollIntoView?.({ block: 'nearest' });
    }, [selectedId, reportId, suggestionId, inQueue]);

    useEffect(() => {
        if (!reviewNotice?.succeeded) return;
        const timer = window.setTimeout(() => setReviewNotice(undefined), 5000);
        return () => window.clearTimeout(timer);
    }, [reviewNotice]);

    useEffect(() => {
        if (!statusExpanded) return;
        const dismiss = (event: PointerEvent) => {
            if (event.target instanceof Node && !statusDisclosure.current?.contains(event.target)) setStatusExpanded(false);
        };
        document.addEventListener('pointerdown', dismiss);
        return () => document.removeEventListener('pointerdown', dismiss);
    }, [statusExpanded]);

    function select(passage: Passage, origin?: HTMLElement) {
        selectionVersion.current += 1;
        trigger.current = origin ?? (document.activeElement instanceof HTMLElement ? document.activeElement : null);
        if (pausedAt === undefined) pause();
        setSelectedId(passage.passage_id);
        setReportId(undefined);
        setSuggestionId(undefined);
        work.setNotice('');
        setReviewNotice(undefined);
    }

    function clearSelection() {
        selectionVersion.current += 1;
        setSelectedId(undefined);
        setReportId(undefined);
        setSuggestionId(undefined);
    }

    function close(focusQueue = false) {
        clearSelection();
        const returnTarget = !focusQueue && trigger.current?.isConnected ? trigger.current : queueTab.current;
        returnTarget?.focus({ preventScroll: !inQueue });
    }

    function clearViewFeedback() {
        setReviewNotice(undefined);
        work.setNotice('');
        clearSelection();
    }

    function changeView(next: typeof view) {
        if (next === view) return;
        clearViewFeedback();
        setView(next);
    }

    function changeMode(next: typeof mode) {
        if (next === mode) return;
        clearViewFeedback();
        setMode(next);
    }

    function backToLive() {
        clearViewFeedback();
        resume();
        setView('passages');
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

    const hasChanges = Object.values(work.drafts).some(draft => draft.pending || Object.keys(changedFields(draft.base, draft.edited)).length);

    function switchService(id: string) {
        const next = services?.find(item => item.service_id === id);
        if (!next || next.service_id === service.service_id || leaving || work.busy) return;
        if (hasChanges && !window.confirm('Switch service with unsent edits? Edits will stay in this tab if browser storage is available.')) return;
        onSwitch(next);
    }

    async function signOut() {
        if ((hasChanges || hasOtherDrafts(assignment)) && !window.confirm('Sign out and clear all drafts in this tab? Unsent edits will be lost.')) return;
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

    function chooseReport(item: ReviewCase, origin?: HTMLButtonElement) {
        if (reportId === item.case_id) {
            close();
            return;
        }
        const passage = passages.find((value) => value.passage_id === item.passage_id) ?? item.current;
        if (!passage) return;
        select(passage, origin);
        setReportId(item.case_id);
    }

    function chooseSuggestion(item: Suggestion, origin: HTMLButtonElement) {
        if (suggestionId === item.suggestion_id) {
            close();
            return;
        }
        const passage = passages.find((value) => value.passage_id === item.passage_id);
        if (!passage) return;
        select(passage, origin);
        setSuggestionId(item.suggestion_id);
    }

    function reviewFeedback() {
        const version = selectionVersion.current;
        return (message: string, succeeded: boolean) => {
            if (selectionVersion.current !== version) return;
            setReviewNotice({ text: message, succeeded });
            if (succeeded) close(true);
        };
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

    const editor = selected && (!inQueue || (reportId && report) || suggestion) && (
        <PassageEditor key={reportId ?? suggestionId ?? selected.passage_id} inline={inQueue} serviceId={service.service_id}
                passage={selected} liveText={liveText} draft={selectedDraft} ready={ready} canWrite={canWrite} canAdjudicate={canAdjudicate}
                livePaused={service.state === 'live' && !inEditorial}
                editorial={inEditorial} editorialRevision={inEditorial ? work.editorial?.draft?.revision : undefined} busy={work.busy} panel={panel} notice={work.notice}
                report={report?.state === 'open' ? report : undefined} suggestion={suggestion}
                onNextReport={view === 'queue' && nextReport ? () => chooseReport(nextReport) : undefined}
                receipt={publication?.text} undoAvailable={Boolean(!inEditorial && publication && selected.revision === publication.receipt.passage.revision)}
                backToLive={!inEditorial && !hasEnded ? { unread, follow: backToLive } : undefined}
                onClose={() => close()} onEdit={() => edit(selected)} onUpdate={work.putDraft}
                onReconcileReport={(keep) => {
                    if (!selectedDraft) return;
                    work.putDraft({ ...selectedDraft, caseTarget: keep && report?.state === 'open' ? { case_id: report.case_id, version: report.version } : undefined });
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
                    if (report) work.disposition(report, state, reviewFeedback());
                    else if (suggestion && state === 'dismissed') work.decideSuggestion(suggestion, selected, 'dismiss', inEditorial, reviewFeedback());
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
                }} />
    );

    return <div className="flex h-dvh flex-col">
        <header className="verifier-masthead relative z-10 shrink-0 bg-[var(--harmoni-masthead)] text-[var(--harmoni-on-masthead)]">
            <div className="relative mx-auto flex min-h-12 max-w-6xl flex-wrap items-center gap-x-3 px-3">
                <Brand />
                {services && services.length > 1 ? <select aria-label="Switch service" value={service.service_id}
                    disabled={work.busy || leaving} onChange={event => switchService(event.target.value)}
                    className="harmoni-input my-1 min-h-11 min-w-0 max-w-[min(55vw,24rem)] rounded-md border border-[var(--harmoni-boundary)] px-2 text-sm font-semibold focus-visible:outline-2 focus-visible:outline-offset-2">
                    {services.map(item => <option key={item.service_id} value={item.service_id}>
                        {item.name} · {item.day}{item.state === 'live' ? ' · Live' : ''}
                    </option>)}
                </select> : <span className="min-w-0 break-words text-sm font-semibold">{service.name} · Verifier</span>}
                <div ref={statusDisclosure} className="ml-auto">
                    <button type="button" aria-expanded={statusExpanded} aria-controls="verifier-service-status"
                        className="min-h-11 px-1 text-sm font-semibold underline decoration-current/50 underline-offset-4"
                        onClick={() => setStatusExpanded(!statusExpanded)}><span aria-hidden="true">{status === 'Live' ? '●' : '○'} </span>{status}</button>
                    <span className="sr-only" role="status">{status}</span>
                    {statusExpanded && <p id="verifier-service-status" className="absolute right-3 top-full z-30 max-w-[min(20rem,90vw)] rounded-md bg-[var(--harmoni-field)] p-3 text-sm text-[var(--harmoni-text)] shadow-md">{explanation}</p>}
                </div>
            </div>
            <UpdateNotice unsaved={hasChanges} busy={work.busy || leaving} />
        </header>
        <main className="mx-auto flex min-h-0 w-full max-w-6xl flex-1 flex-col gap-2 px-2 pt-1 sm:px-3">
            <div className="order-1 flex shrink-0 flex-wrap items-center justify-between gap-x-3 border-t border-[var(--harmoni-divider)] px-2 pb-[env(safe-area-inset-bottom)] lg:order-none lg:border-0">
                <div className="flex flex-wrap gap-1" aria-label="Verifier workspace views">
                    <button className="verifier-switch" type="button" aria-pressed={view === 'passages'} onClick={() => changeView('passages')}>All passages</button>
                    <button ref={queueTab} className="verifier-switch" type="button" aria-pressed={view === 'queue'} onClick={() => changeView('queue')}>Review queue ({openFlagCount ?? '—'}){flagsStale && (work.flagsChecked ? ' · Stale' : work.queueMessage ? ' · Unavailable' : '')}</button>
                </div>
                {!inEditorial && !hasEnded && !selected && pausedAt !== undefined && <button type="button" className={secondary} onClick={backToLive}>
                    Back to live{unread > 0 && ` · ${unread} new`}
                </button>}
                <button type="button" className={quiet} aria-expanded={workspaceExpanded} aria-controls="workspace-options" onClick={() => setWorkspaceExpanded(!workspaceExpanded)}>Workspace</button>
            </div>
            {workspaceExpanded && <section id="workspace-options" className={`${card} order-2 grid max-h-[40dvh] shrink-0 gap-2 overflow-y-auto p-3 lg:order-none`}>
                <p className="font-semibold">Signed in as {assignment.name} · {service.name}</p>
                <p className="text-sm text-[var(--harmoni-secondary)]">{service.day} · Singapore</p>
                <div className="flex flex-wrap gap-2">
                    {editorialReady && <>
                        <button type="button" className="verifier-switch" aria-pressed={!inEditorial} onClick={() => changeMode('live')}>Live errata</button>
                        <button type="button" className="verifier-switch" aria-pressed={inEditorial} onClick={() => changeMode('editorial')}>Post-service errata</button>
                    </>}
                    <button type="button" className={secondary} aria-expanded={accessExpanded} onClick={() => setAccessExpanded(!accessExpanded)}>Verifier access</button>
                    <button type="button" className={secondary} disabled={leaving} onClick={() => void signOut()}>Sign out</button>
                </div>
                {accessExpanded && <p className="text-sm">{services ? 'Your invitation covers current and future services.' : `Your accepted assignment is for ${service.name}.`} Live corrections are available only during the service. Ask AV for a new code to sign in on another device. AV can revoke your assignment.</p>}
                <AppearanceSelect value={appearance} onChange={onAppearance} />
            </section>}
            {!inEditorial && hasEnded && <div className={`${card} flex shrink-0 flex-wrap items-center justify-between gap-2 p-3`}>
                {endMessage}
                {editorialReady && <button type="button" className={secondary} onClick={() => changeMode('editorial')}>Review after service</button>}
            </div>}
            {inEditorial && <section className={`${card} grid max-h-[40dvh] shrink-0 gap-2 overflow-y-auto p-3`} aria-label="Post-service errata">
                <h1 className="font-semibold">Post-service errata · {service.name}</h1>
                <p className="text-sm text-[var(--harmoni-secondary)]">{service.day} · Singapore</p>
                {!hasEnded && <p className="text-sm">Post-service editing requires an archived service. You can make live corrections during the service.</p>}
                {endMessage}
                {editorialReady && work.editorial && <>
                    <p className="text-sm text-[var(--harmoni-secondary)]">{work.editorial.receipts?.audio ? 'Transcript and audio received.' : 'Transcript received. Audio may still be pending.'}</p>
                    {!work.editorial.draft && <button type="button" className={`${primary} justify-self-start`} disabled={work.busy} onClick={work.startEditorial}>Open private draft</button>}
                </>}
                {hasEnded && work.editorial?.ready && <EditorialRelease service={service} editorial={work.editorial}
                    enabled={Boolean(editorialReady) && !work.busy} onReleased={() => void work.refreshPrivate(true)} />}
            </section>}
            {inQueue && reviewNotice && <p role="status" className="shrink-0 px-2 text-sm">{reviewNotice.text}</p>}
            {work.notice && !editor && <p role="status" className="shrink-0 px-2 text-sm">{work.notice}</p>}
            <div className={`grid min-h-0 min-w-0 flex-1 grid-rows-[minmax(0,1fr)] gap-3 ${!inQueue && selected ? 'lg:grid-cols-[minmax(0,1.25fr)_minmax(0,1fr)]' : ''}`}>
                {inQueue ? <div data-review-list="" className="min-h-0 min-w-0 overflow-y-auto overscroll-contain">
                    <ReviewQueue reports={work.reports} openFlagCount={openFlagCount}
                        checkingSuggestions={!work.editorial && !work.suggestionError} suggestionError={work.suggestionError}
                        onRetry={ready ? () => void work.refreshPrivate(true) : undefined} suggestions={work.editorial?.suggestions ?? []}
                        passages={passages} message={flagWarning} reportId={reportId} suggestionId={suggestionId}
                        editor={editor} onReport={chooseReport} onSuggestion={chooseSuggestion} />
                </div> :
                    <div key="passages" ref={attachList} onScroll={follow} aria-label="Settled passages" tabIndex={0}
                        className="relative min-h-0 min-w-0 overflow-y-auto overscroll-contain [overflow-anchor:none] rounded-md bg-[var(--harmoni-surface)]">
                        <div className="sr-only lg:not-sr-only lg:grid lg:grid-cols-[4rem_1fr_1fr] lg:gap-3 lg:border-b lg:border-[var(--harmoni-divider)] lg:px-3 lg:py-2 lg:text-xs lg:font-semibold">
                            <span>Time</span><span>Indonesian transcript</span><span>English translation</span>
                        </div>
                        {!passages.length && <p className="p-3" role="status">{service.state === 'prepared' ? 'Waiting for the assigned service to start.' : 'Settled passages will appear here.'}</p>}
                        {passages.map((passage) => <button key={passage.passage_id} data-passage={passage.passage_id} type="button" aria-pressed={selectedId === passage.passage_id}
                            className={`grid w-full min-w-0 grid-cols-[3rem_minmax(0,1fr)] items-start gap-2 border-b border-l-2 border-b-[var(--harmoni-divider)] px-2 py-3 text-left lg:grid-cols-[4rem_minmax(0,1fr)_minmax(0,1fr)] lg:gap-3 lg:px-3 ${selectedId === passage.passage_id ? 'border-l-[var(--harmoni-gold-text)] bg-[var(--harmoni-field)]' : 'border-l-transparent'}`}
                            onClick={(event) => select(passage, event.currentTarget)}>
                            <span className="pt-0.5 text-xs tabular-nums text-[var(--harmoni-secondary)]">{formatPosition(passage.start_ms)}</span>
                            {languages.map((language) => <span key={language} className={`col-start-2 grid min-w-0 grid-cols-[2rem_minmax(0,1fr)] items-baseline gap-1 text-sm lg:col-start-auto lg:row-start-auto lg:block ${language === 'id' ? 'row-start-1' : 'row-start-2'}`}>
                                <span aria-label={languageLabels[language]} className="text-xs font-semibold text-[var(--harmoni-secondary)] lg:sr-only">{language.toUpperCase()}</span>
                                <span lang={language} className="min-w-0 whitespace-pre-wrap break-words">{passage[language] || (language === 'en' ? <span lang="en" className="text-[var(--harmoni-secondary)]">English pending</span> : '—')}</span>
                            </span>)}
                            {passage.gap && <span className="col-start-2 text-xs font-semibold text-[var(--harmoni-caution)] lg:col-span-2">Caption gap</span>}
                            {(work.drafts[passage.passage_id] || (passage.origin === 'verifier' && passage.changed?.length)) && <span className="col-start-2 text-xs font-semibold text-[var(--harmoni-gold-text)] lg:col-span-2">{work.drafts[passage.passage_id] ? 'Draft in this tab' : 'Edited'}</span>}
                        </button>)}
                        {!inEditorial && feed.live && (feed.live.interim.id || feed.live.interim.en) && <section className="grid gap-1 p-3 text-sm text-[var(--harmoni-secondary)]" aria-label="Transcribing">
                            <h2 className="font-semibold">Transcribing</h2><BilingualText text={feed.live.interim} />
                        </section>}
                    </div>}
                {!inQueue && editor}
            </div>
        </main>
    </div>;
}
