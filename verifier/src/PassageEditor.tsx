import { useEffect, useId, useLayoutEffect, useRef, useState, type RefObject } from 'react';
import { changedFields, formatPosition, languageLabels, languages, passagePath, type Bilingual, type Correction, type Passage, type ReviewCase, type Suggestion } from './api';
import { field, primary, quiet, secondary } from './ui';
import { wordDiff } from './wordDiff';

export interface Draft {
    base: Passage;
    edited: Bilingual;
    pending?: Correction;
    caseTarget?: Pick<ReviewCase, 'case_id' | 'version'>;
    suggestionId?: string;
    editorialRevision?: number;
}

export function BilingualText({ text, labelled = false }: { text: Bilingual; labelled?: boolean }) {
    return <div className="grid min-w-0 gap-2 break-words">
        {languages.map((language) => <div key={language} className="min-w-0">
            {labelled && <span className="text-xs font-semibold uppercase tracking-wide text-[var(--harmoni-secondary)]">{languageLabels[language]} ({language.toUpperCase()})</span>}
            <p lang={language} className="whitespace-pre-wrap">{text[language] || (language === 'en' ? <span lang="en" className="text-[var(--harmoni-secondary)]">English pending</span> : '—')}</p>
        </div>)}
    </div>;
}

function Diff({ language, before, after }: { language: 'id' | 'en'; before: string; after: string }) {
    const diff = wordDiff(before, after);
    return <div className="grid gap-1 border-l-2 border-[var(--harmoni-gold-text)] pl-2 text-sm">
        <div className="flex flex-wrap gap-x-2 break-words">
            <span className="font-semibold">Before</span>
            <span lang={language} className="min-w-0 whitespace-pre-wrap">{diff.before.map((segment, index) => segment.changed
                ? <del key={index} className="decoration-2">{segment.value}</del>
                : <span key={index}>{segment.value}</span>)}</span>
        </div>
        <div className="flex flex-wrap gap-x-2 break-words">
            <span className="font-semibold">After</span>
            <span lang={language} className="min-w-0 whitespace-pre-wrap">{diff.after.map((segment, index) => segment.changed
                ? <ins key={index} className="text-[var(--harmoni-gold-text)] decoration-2 underline-offset-2">{segment.value}</ins>
                : <span key={index}>{segment.value}</span>)}</span>
        </div>
    </div>;
}

type Clip = { state: 'idle' | 'loading' | 'pending' | 'unavailable' } | { state: 'ready' | 'partial'; url: string };

function ClipPlayer({ serviceId, passage, onEdit, onFlag, allowFlag, editing }: {
    serviceId: string;
    passage: Passage;
    onEdit: () => void;
    onFlag: () => void;
    allowFlag: boolean;
    editing: boolean;
}) {
    const [clip, setClip] = useState<Clip>({ state: 'idle' });
    const [more, setMore] = useState(false);
    const [playing, setPlaying] = useState(false);
    const [elapsed, setElapsed] = useState(0);
    const [duration, setDuration] = useState(0);
    const controller = useRef<AbortController | null>(null);
    const audio = useRef<HTMLAudioElement>(null);
    const objectUrl = useRef<string | null>(null);

    useEffect(() => () => {
        controller.current?.abort();
        if (objectUrl.current) URL.revokeObjectURL(objectUrl.current);
    }, []);

    async function play(context: number) {
        controller.current?.abort();
        const next = new AbortController();
        controller.current = next;
        audio.current?.pause();
        if (objectUrl.current) {
            URL.revokeObjectURL(objectUrl.current);
            objectUrl.current = null;
        }
        setClip({ state: 'loading' });
        setPlaying(false);
        setElapsed(0);
        setDuration(0);
        try {
            const response = await fetch(`${passagePath(serviceId, passage.passage_id)}/clip?context=${context}`, {
                credentials: 'same-origin', cache: 'no-store', signal: next.signal,
            });
            if (next.signal.aborted) return;
            if (response.status === 202 || response.status === 409) {
                setClip({ state: 'pending' });
                return;
            }
            if (!response.ok || !response.headers.get('Content-Type')?.includes('audio/')) {
                setClip({ state: 'unavailable' });
                return;
            }
            const data = await response.blob();
            if (next.signal.aborted) return;
            const url = URL.createObjectURL(data);
            objectUrl.current = url;
            const partial = (response.headers.get('X-Clip-State') ?? response.headers.get('X-Harmoni-Clip-State')) === 'partial';
            setClip({ state: partial ? 'partial' : 'ready', url });
        } catch {
            if (!next.signal.aborted) setClip({ state: 'unavailable' });
        }
    }

    return <div className="grid gap-2">
        <div className="flex flex-wrap items-center gap-2">
            <button className={secondary} type="button" disabled={clip.state === 'loading'} onClick={() => void play(1)}>Play Indonesian clip</button>
            {!editing && <button className={secondary} type="button" onClick={onEdit}>Edit passage</button>}
            <button className={quiet} type="button" aria-expanded={more} onClick={() => setMore(!more)}>More</button>
        </div>
        {more && <div className="flex flex-wrap gap-2">
            <button className={secondary} type="button" disabled={clip.state === 'loading'} onClick={() => void play(3)}>Play with more context</button>
            {allowFlag && <button className={secondary} type="button" onClick={onFlag}>Flag for later</button>}
        </div>}
        {clip.state === 'loading' && <p role="status" className="text-sm">Loading Indonesian clip…</p>}
        {clip.state === 'pending' && <p role="status" className="text-sm">This clip is pending. Try again or continue with text.</p>}
        {clip.state === 'unavailable' && <p role="status" className="text-sm">Audio unavailable. You can continue with text.</p>}
        {clip.state === 'partial' && <p role="status" className="text-sm">Partial clip. Some original audio is unavailable.</p>}
        {'url' in clip && <div className="flex flex-wrap items-center gap-2">
            <audio ref={audio} autoPlay src={clip.url}
                onPlay={() => setPlaying(true)} onPause={() => setPlaying(false)} onEnded={() => setPlaying(false)}
                onTimeUpdate={(event) => setElapsed(event.currentTarget.currentTime)}
                onLoadedMetadata={(event) => setDuration(event.currentTarget.duration)}
                onError={() => setClip({ state: 'unavailable' })} />
            <button className={secondary} type="button" onClick={() => {
                if (playing) audio.current?.pause();
                else void audio.current?.play().catch(() => setClip({ state: 'unavailable' }));
            }}>{playing ? 'Pause Indonesian clip' : 'Resume Indonesian clip'}</button>
            <span className="text-sm tabular-nums" aria-label="Clip position and length">{formatPosition(elapsed * 1000)} / {formatPosition(duration * 1000)}</span>
        </div>}
    </div>;
}

interface Props {
    serviceId: string;
    inline: boolean;
    passage: Passage;
    liveText?: Passage;
    draft?: Draft;
    ready: boolean;
    livePaused: boolean;
    canWrite: boolean;
    canAdjudicate: boolean;
    editorial: boolean;
    editorialRevision?: number;
    busy: boolean;
    panel: RefObject<HTMLElement | null>;
    notice: string;
    report?: ReviewCase;
    suggestion?: Suggestion;
    receipt?: string;
    undoAvailable: boolean;
    backToLive?: { unread: number; follow: () => void };
    onReconcileReport: (keep: boolean) => void;
    onClose: () => void;
    onEdit: () => void;
    onUpdate: (draft: Draft) => void;
    onReapply: () => void;
    onDiscard: () => void;
    onSave: () => void;
    onFlag: () => void;
    onDisposition: (state: 'resolved' | 'dismissed') => void;
    onUseSuggestion: (publish: boolean) => void;
    onNextReport?: () => void;
    onUndo: () => void;
}

export default function PassageEditor({ serviceId, inline, passage, liveText, draft, ready, livePaused, canWrite, canAdjudicate, editorial, editorialRevision, busy, panel, notice, report, suggestion, receipt, undoAvailable, backToLive, onClose, onEdit, onUpdate, onReconcileReport, onReapply, onDiscard, onSave, onFlag, onDisposition, onUseSuggestion, onNextReport, onUndo }: Props) {
    const title = useId();
    const draftChanges = draft && changedFields(draft.base, draft.edited);
    const dirty = Boolean(draftChanges?.id !== undefined || draftChanges?.en !== undefined);
    const privateDraftChanged = draft?.editorialRevision != null && draft.editorialRevision !== editorialRevision;
    const changedSinceDraft = draft && (draft.base.revision !== passage.revision || (editorial && privateDraftChanged));
    const changedReport = draft?.caseTarget && (!report || draft.caseTarget.version !== report.version);
    const titleText = draft ? 'Edit passage' : 'Selected passage';
    const saveLabel = editorial
        ? draft?.caseTarget ? 'Save private draft and resolve flag' : 'Save private draft'
        : draft?.caseTarget ? 'Publish and resolve flag' : 'Publish correction';

    const firstField = useRef<HTMLTextAreaElement>(null);
    const focusEditOnMount = useRef(false);
    const isEditing = Boolean(draft);

    function focusEditor() {
        const node = firstField.current;
        node?.focus({ preventScroll: true });
        node?.scrollIntoView?.({ block: 'nearest' });
    }

    function revealEditor(edit: () => void) {
        if (inline) {
            if (firstField.current) focusEditor();
            else focusEditOnMount.current = true;
        }
        edit();
    }

    useLayoutEffect(() => {
        if (isEditing && focusEditOnMount.current) {
            focusEditOnMount.current = false;
            focusEditor();
        }
    }, [isEditing]);

    useEffect(() => {
        if (inline) return;
        const viewport = window.visualViewport;
        const node = panel.current;
        if (!viewport || !node) return;
        const resize = () => {
            const inset = viewport.scale === 1 ? Math.max(0, window.innerHeight - viewport.height - viewport.offsetTop) : 0;
            node.style.setProperty('--verifier-keyboard', `${inset}px`);
            node.style.setProperty('--verifier-visible-height', `${viewport.height}px`);
        };
        resize();
        viewport.addEventListener('resize', resize);
        viewport.addEventListener('scroll', resize);
        return () => {
            viewport.removeEventListener('resize', resize);
            viewport.removeEventListener('scroll', resize);
        };
    }, [inline, panel]);

    const fields = draft && <div className="grid min-w-0 gap-3">
        {changedReport && !draft.pending && <section className="grid gap-2 rounded-md border border-[var(--harmoni-boundary)] p-3">
            <p role="status" className="text-sm">The flag changed while you were editing. Your draft is still here.</p>
            <div className="flex flex-wrap gap-2">
                {report && <button className={secondary} type="button" disabled={busy} onClick={() => onReconcileReport(true)}>Use current flag version</button>}
                <button className={secondary} type="button" disabled={busy} onClick={() => onReconcileReport(false)}>Continue without flag resolution</button>
            </div>
        </section>}
        {changedSinceDraft && <section className="grid gap-2 rounded-md border border-[var(--harmoni-boundary)] p-3">
            <p className="font-semibold" role="status">{editorial ? 'The private draft changed. Your edit is still here.' : 'A newer revision is published. Your draft is still here.'}</p>
            <p className="text-sm">Current revision {passage.revision}</p>
            <BilingualText text={passage} labelled />
            <button className={`${secondary} justify-self-start`} type="button" disabled={busy || Boolean(draft.pending)} onClick={onReapply}>{editorial ? 'Reapply changed fields to the current draft' : `Reapply changed fields to revision ${passage.revision}`}</button>
        </section>}
        {languages.map((language) => <div key={language} className="grid gap-1">
            <label className="flex flex-wrap items-center justify-between gap-1">
                <span className="font-semibold">{languageLabels[language]} ({language.toUpperCase()})</span>
                <span className="text-xs text-[var(--harmoni-secondary)]">{draftChanges?.[language] === undefined ? 'Unchanged' : 'Changed'}</span>
                <textarea ref={language === 'id' ? firstField : undefined} className={field} rows={3} lang={language} disabled={Boolean(draft.pending) || busy}
                    aria-label={`${languageLabels[language]} (${language.toUpperCase()})`} value={draft.edited[language]}
                    onChange={(event) => onUpdate({ ...draft, edited: { ...draft.edited, [language]: event.target.value } })} />
            </label>
            {draftChanges?.[language] !== undefined && <Diff language={language} before={draft.base[language]} after={draft.edited[language]} />}
        </div>)}
    </div>;
    const placement = inline
        ? 'rounded-lg'
        : 'fixed inset-x-0 bottom-[var(--verifier-keyboard,0px)] z-20 max-h-[min(calc(var(--verifier-visible-height,100dvh)*.78),42rem)] rounded-t-xl shadow-xl lg:static lg:max-h-full lg:self-start lg:rounded-lg';

    return <aside ref={panel} id="verifier-passage-editor" tabIndex={-1} aria-labelledby={title}
        className={`flex min-w-0 flex-col border border-[var(--harmoni-boundary)] bg-[var(--harmoni-field)] ${placement}`}>
        <div className="flex items-center justify-between gap-2 border-b border-[var(--harmoni-divider)] px-3">
            <h2 className="font-semibold" id={title}>{titleText} <span className="text-sm font-normal text-[var(--harmoni-secondary)]">· {formatPosition(passage.start_ms)}</span></h2>
            <div className="flex flex-wrap justify-end">
                {backToLive && <button className={quiet} type="button" onClick={backToLive.follow}>Back to live{backToLive.unread > 0 && ` · ${backToLive.unread} new`}</button>}
                <button className={quiet} type="button" onClick={onClose} aria-label="Close selected passage">Close</button>
            </div>
        </div>
        <div className={`grid min-h-0 gap-3 p-3 ${inline ? '' : 'overflow-y-auto overscroll-contain'}`}>
            {inline && fields}
            {!draft && <BilingualText text={passage} labelled />}
            {liveText && (liveText.id !== passage.id || liveText.en !== passage.en) && <details className="grid gap-1 text-sm">
                <summary className="min-h-11 cursor-pointer content-center font-semibold">Live wording before private review</summary>
                <BilingualText text={liveText} labelled />
            </details>}
            <ClipPlayer serviceId={serviceId} passage={passage} onEdit={() => revealEditor(onEdit)} onFlag={onFlag}
                allowFlag={canWrite && !busy && !editorial} editing={Boolean(draft)} />
            {report && <section className="grid gap-2 rounded-md border border-[var(--harmoni-divider)] p-3" aria-label="Private flag details">
                <h3 className="font-semibold">{report.source === 'audience' ? 'Audience flag' : 'Verifier flag'}</h3>
                <p className="text-sm">Reported revision {report.observed_revision} · Current revision {passage.revision}</p>
                {report.counts && report.source === 'audience' && <>
                    <p className="text-sm">{Object.values(report.counts).reduce((sum, count) => sum + count, 0)} reporting browsers</p>
                    <dl className="grid grid-cols-2 gap-1 text-sm">
                        <div><dt>Passage only</dt><dd>{report.counts.passage}</dd></div>
                        <div><dt>ID only</dt><dd>{report.counts.id}</dd></div>
                        <div><dt>EN only</dt><dd>{report.counts.en}</dd></div>
                        <div><dt>ID and EN</dt><dd>{report.counts.both}</dd></div>
                    </dl>
                </>}
                {report.reported && report.observed_revision !== passage.revision && <div className="grid gap-1">
                    <h4 className="text-sm font-semibold">Reported wording</h4>
                    <BilingualText text={report.reported} labelled />
                </div>}
                {draft && !draft.pending && report.state === 'open' && !changedReport && <button
                    className={`${secondary} justify-self-start`} type="button" disabled={busy}
                    aria-pressed={Boolean(draft.caseTarget)} onClick={() => onReconcileReport(!draft.caseTarget)}>
                    Resolve this flag with the draft
                </button>}
                {report.state === 'open' && <div className="flex flex-wrap gap-2">
                    <button className={secondary} type="button" disabled={!canAdjudicate || busy} onClick={() => onDisposition('resolved')}>Resolve as reviewed</button>
                    <button className={secondary} type="button" disabled={!canAdjudicate || busy} onClick={() => onDisposition('dismissed')}>Dismiss flag</button>
                </div>}
            </section>}
            {suggestion && <section className="grid gap-2 rounded-md border border-[var(--harmoni-divider)] p-3" aria-label="Private suggestion details">
                <h3 className="font-semibold">Automated suggestion</h3>
                <p className="text-sm">Based on revision {suggestion.base_revision} · Current revision {passage.revision}</p>
                {suggestion.rationale && <p className="break-words text-sm">{suggestion.rationale}</p>}
                {languages.map((language) => suggestion.changes[language] !== undefined && <div key={language}>
                    <p className="text-xs font-semibold">Suggested {languageLabels[language]}</p>
                    <p lang={language} className="break-words">{suggestion.changes[language]}</p>
                </div>)}
                <div className="flex flex-wrap gap-2">
                    <button className={primary} type="button" disabled={!canWrite || busy || suggestion.base_revision !== passage.revision}
                        onClick={() => onUseSuggestion(true)}>{editorial ? 'Accept into private draft' : 'Accept and publish'}</button>
                    <button className={secondary} type="button" disabled={busy} onClick={() => revealEditor(() => onUseSuggestion(false))}>Edit first</button>
                    <button className={secondary} type="button" disabled={!canAdjudicate || busy} onClick={() => onDisposition('dismissed')}>Dismiss suggestion</button>
                </div>
            </section>}
            {!inline && fields}
            {receipt && <div className="flex flex-wrap items-center gap-2" role="status">
                <span>{receipt}</span>
                {undoAvailable && <button className={secondary} type="button" disabled={!canWrite || busy} onClick={onUndo}>Undo</button>}
            </div>}
            {onNextReport && <button className={`${secondary} justify-self-start`} type="button" disabled={busy} onClick={onNextReport}>Next flag</button>}
            {notice && <p className="break-words text-sm" role="status">{notice}</p>}
            {draft && !ready && <p role="status" className="text-sm">Draft on this device. Reconnect to check the current revision.</p>}
            {draft && ready && !canWrite && <p role="status" className="text-sm">{livePaused
                ? 'Publishing is paused. Your draft stays on this device until the booth is ready.'
                : 'Live publishing is closed. Your draft is on this device for post-service review.'}</p>}
        </div>
        {draft && <div className="flex flex-wrap gap-2 border-t border-[var(--harmoni-divider)] p-3 pb-[max(.75rem,env(safe-area-inset-bottom))]">
            <button className={primary} type="button" disabled={busy || !ready || (!draft.pending && (!canWrite || !dirty || changedSinceDraft || changedReport))}
                onClick={onSave}>{busy ? 'Working…' : draft.pending ? 'Check publication' : saveLabel}</button>
            <button className={quiet} type="button" disabled={busy || Boolean(draft.pending)} onClick={onDiscard}>Discard draft</button>
        </div>}
    </aside>;
}
