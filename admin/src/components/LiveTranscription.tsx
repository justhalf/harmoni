import { useEffect, useId, useLayoutEffect, useRef, useState } from 'react';
import { browserStorage } from '../browserStorage';
import { generateSrt, readCaptionBatch, selectSrtSpans } from './captionStream';
import type { CaptionSpan, CaptionToken } from './captionStream';
import useTranscriptScroll from './useTranscriptScroll';
import { ACTION, FIELD, FOCUS, type Appearance } from '../serviceDesk';

export type CaptionState = 'standby' | 'starting' | 'live' | 'reconnecting' | 'ended';
export type RehearsalSource = { type: 'mixer' } | { type: 'file'; sample_id: string };

export interface BroadcastEvent {
    type?: string;
    soniox_activated?: boolean;
    soniox_connected?: boolean;
    caption_state?: CaptionState;
    session_started_at?: number | null;
    tokens?: CaptionToken[];
    active_clients?: number;
    waiting_clients?: number;
    active_admins?: number;
    audio_device_index?: number | string | null;
    audio_device_channels?: number;
    detail?: string;
    level?: number;
    signal?: 'moving' | 'quiet';
}

export interface Passage {
    passage_id: string;
    id: string;
    en: string;
    start_ms?: number | null;
    end_ms?: number | null;
    revision: number;
    changed?: Array<'id' | 'en'>;
}

interface TranscriptSnapshot {
    serviceId?: string;
    serviceName?: string;
    passages?: Passage[];
    interim?: { id?: string; en?: string } | null;
    degraded?: boolean;
}

interface RehearsalPreview {
    request: { token: string; source: RehearsalSource } | null;
    stopping: boolean;
    onClose: () => void;
}

interface LiveTranscriptionProps {
    token?: string;
    onEvent?: (payload: BroadcastEvent) => void;
    onAccessExpired?: () => Promise<string | null>;
    visible?: boolean;
    snapshot?: TranscriptSnapshot;
    rehearsal?: RehearsalPreview;
    appearance?: Appearance;
    onAppearanceChange?: (appearance: Appearance) => void;
}

type FontSize = 'small' | 'regular' | 'large';
const STORAGE_KEY = 'harmoni-transcription-v1';
const EXPIRY_MS = 3 * 24 * 60 * 60 * 1000;
const LABELS: Record<CaptionState, string> = {
    standby: 'Standby', starting: 'Starting', live: 'Live', reconnecting: 'Reconnecting', ended: 'Ended',
};
const PAIR = 'grid min-w-0 gap-x-4 gap-y-1.5 min-[700px]:grid-cols-[4.25rem_minmax(0,1fr)_minmax(0,1fr)]';
const fontClasses: Record<FontSize, string> = { small: 'text-sm', regular: 'text-base', large: 'text-xl' };
const createId = () => Math.random().toString(36).slice(2);

function savedFontSize(): FontSize {
    const saved = browserStorage.getItem('adminFontSize');
    return saved === 'large' || saved === 'small' ? saved : 'regular';
}

function readCache(): CaptionSpan[] {
    try {
        const saved = JSON.parse(localStorage.getItem(STORAGE_KEY) ?? 'null');
        if (saved && Date.now() < saved.expiry && Array.isArray(saved.spans)) return saved.spans;
    } catch {
        // The server can rehydrate the preview after an unreadable local cache.
    }
    return [];
}

function elapsed(ms?: number) {
    if (ms === undefined) return '—';
    const seconds = Math.floor(Math.max(0, ms) / 1000);
    return `${Math.floor(seconds / 60)}:${String(seconds % 60).padStart(2, '0')}`;
}

export default function LiveTranscription({
    token, onEvent, onAccessExpired, visible = true, snapshot, rehearsal, appearance, onAppearanceChange,
}: LiveTranscriptionProps) {
    const headingId = useId();
    const isRehearsal = rehearsal !== undefined;
    const rehearsalToken = rehearsal?.request?.token;
    const rehearsalSource = rehearsal?.request?.source;
    const socket = useRef<WebSocket | null>(null);
    const callbacks = useRef({ onEvent, onAccessExpired, onClose: rehearsal?.onClose });
    useLayoutEffect(() => {
        callbacks.current = { onEvent, onAccessExpired, onClose: rehearsal?.onClose };
    }, [onEvent, onAccessExpired, rehearsal?.onClose]);

    const tokenRef = useRef(token);
    tokenRef.current = token;
    const signedIn = Boolean(token);

    const [connection, setConnection] = useState<'idle' | 'opening' | 'connected' | 'reconnecting'>('idle');
    const [captionState, setCaptionState] = useState<CaptionState>('standby');
    const [error, setError] = useState('');
    const [spans, setSpans] = useState<CaptionSpan[]>(() => isRehearsal ? [] : readCache());
    const [draft, setDraft] = useState({ id: '', en: '' });
    const [startedAt, setStartedAt] = useState<number>();
    const [fontSize, setFontSize] = useState(savedFontSize);
    const [options, setOptions] = useState(false);
    const [selected, setSelected] = useState<string | null>(null);
    const [cacheCleared, setCacheCleared] = useState(false);
    const refreshSnapshot = useRef(false);
    const openSpan = useRef<CaptionSpan | null>(null);
    const currentStart = useRef<number | undefined>(undefined);
    const stopBeforeOpen = useRef(false);
    const displayMenu = useRef<HTMLDivElement>(null);
    const menuTrigger = useRef<HTMLButtonElement>(null);
    const transcriptService = snapshot?.serviceId ?? startedAt;
    const scroll = useTranscriptScroll(transcriptService, visible);

    useEffect(() => setSelected(null), [transcriptService]);

    // The live preview stays mounted during a private rehearsal. Pick up any
    // size change made there when the operator comes back to the live view.
    useEffect(() => {
        if (visible) setFontSize(savedFontSize());
        else setOptions(false);
    }, [visible]);

    useEffect(() => {
        if (!snapshot?.passages) return;
        setCacheCleared(false);
        refreshSnapshot.current = false;
    }, [snapshot?.passages]);

    useEffect(() => {
        if (isRehearsal || !spans.length || cacheCleared) return;
        try {
            localStorage.setItem(STORAGE_KEY, JSON.stringify({ expiry: Date.now() + EXPIRY_MS, spans }));
        } catch {
            // A full or blocked local cache does not interrupt live preview.
        }
    }, [spans, isRehearsal, cacheCleared]);

    useEffect(() => {
        if (!options) return;
        document.getElementById(`${headingId}-options`)?.scrollIntoView?.({ block: 'nearest' });
        const close = (event: PointerEvent) => {
            if (event.target instanceof Node && !displayMenu.current?.contains(event.target)) setOptions(false);
        };
        document.addEventListener('pointerdown', close);
        return () => document.removeEventListener('pointerdown', close);
    }, [headingId, options]);

    useEffect(() => {
        if (!signedIn && !(rehearsalToken && rehearsalSource)) return;
        let stopped = false;
        let timer: number | undefined;
        let refreshedToken: string | undefined;
        let authRetried = false;
        let receivedEnd = false;
        const server = `${location.protocol === 'https:' ? 'wss:' : 'ws:'}//${location.host}`;

        const clearPartial = () => {
            openSpan.current = null;
            setDraft({ id: '', en: '' });
        };

        const connect = (retry = false) => {
            setConnection(retry ? 'reconnecting' : 'opening');
            const ws = new WebSocket(`${server}${isRehearsal ? '/ws/admin/rehearsal' : '/ws/admin/captions'}`);
            socket.current = ws;
            ws.onopen = () => {
                ws.send(JSON.stringify(isRehearsal ? { access_token: rehearsalToken, source: rehearsalSource } : { token: refreshedToken ?? tokenRef.current }));
                setError('');
            };
            ws.onmessage = event => {
                let payload: BroadcastEvent;
                try { payload = JSON.parse(event.data); } catch { return; }
                callbacks.current.onEvent?.(payload);
                if (payload.type === 'error') {
                    receivedEnd = true;
                    clearPartial();
                    setError(payload.detail || 'The caption preview could not continue.');
                    return;
                }
                if (payload.type === 'status') {
                    setConnection('connected');
                    authRetried = false;
                    const state = payload.caption_state ?? (payload.soniox_activated ? (payload.soniox_connected ? 'live' : 'starting') : 'standby');
                    setCaptionState(state);
                    if (isRehearsal && state === 'ended') receivedEnd = true;
                    if (typeof payload.session_started_at === 'number' && payload.session_started_at !== currentStart.current) {
                        currentStart.current = payload.session_started_at;
                        setStartedAt(currentStart.current);
                        clearPartial();
                        setSpans(previous => previous.filter(span => span.sessionStartedAt === currentStart.current));
                    }
                    if (state !== 'live') clearPartial();
                    if (isRehearsal && payload.detail) setError(payload.detail);
                    return;
                }
                if (!Array.isArray(payload.tokens)) return;
                const replacing = payload.type === 'caption_history';
                const batch = readCaptionBatch(payload.tokens, replacing ? null : openSpan.current, currentStart.current, createId);
                openSpan.current = batch.openSpan;
                setDraft({ id: batch.draftOrig, en: batch.draftEn });
                if (replacing) {
                    if (batch.spans.length && !refreshSnapshot.current) setSpans(batch.spans);
                    return;
                }
                if (batch.spans.length === 0) return;
                refreshSnapshot.current = false;
                setCacheCleared(false);
                setSpans(previous => {
                    const first = batch.spans[0];
                    const updated = previous[previous.length - 1]?.id === first.id ? previous.slice(0, -1) : previous;
                    return [...updated, ...batch.spans];
                });
            };
            ws.onclose = async event => {
                clearPartial();
                if (isRehearsal) {
                    callbacks.current.onClose?.();
                    if (event.code === 1008) {
                        setError('Rehearsal access expired. Start again to refresh your admin access.');
                    } else if (stopBeforeOpen.current) {
                        setConnection('connected');
                        setCaptionState('ended');
                    } else if (!receivedEnd) {
                        setError('Rehearsal interrupted. Check the selected source and start again.');
                    }
                    return;
                }
                setConnection('reconnecting');
                if (event.code === 1008) {
                    if (authRetried || !callbacks.current.onAccessExpired) {
                        setError('Preview access expired. Sign in again.');
                        return;
                    }
                    authRetried = true;
                    try { refreshedToken = await callbacks.current.onAccessExpired() ?? undefined; }
                    catch { refreshedToken = undefined; }
                    if (stopped) return;
                    if (!refreshedToken) {
                        setError('Preview access expired. Sign in again.');
                        return;
                    }
                }
                if (!stopped) timer = window.setTimeout(() => connect(true), 2000);
            };
            ws.onerror = () => ws.close();
        };

        connect();
        return () => {
            stopped = true;
            clearTimeout(timer);
            const ws = socket.current;
            if (!ws) return;
            ws.onopen = null;
            ws.onmessage = null;
            ws.onclose = null;
            ws.onerror = null;
            ws.close();
            socket.current = null;
        };
    }, [signedIn, isRehearsal, rehearsalToken, rehearsalSource]);

    useEffect(() => {
        if (!rehearsal?.stopping || !socket.current) return;
        if (socket.current.readyState === WebSocket.OPEN) {
            socket.current.send(JSON.stringify({ type: 'stop' }));
        } else if (socket.current.readyState === WebSocket.CONNECTING) {
            stopBeforeOpen.current = true;
            socket.current.close();
        }
    }, [rehearsal?.stopping]);

    const authoritative = snapshot?.passages?.map<CaptionSpan>(passage => ({
        id: passage.passage_id, orig: passage.id, en: passage.en, changed: passage.changed,
        start_ms: passage.start_ms ?? undefined, end_ms: passage.end_ms ?? undefined,
    }));
    const machine = selectSrtSpans(spans, startedAt);
    const lastDurable = authoritative?.[authoritative.length - 1];
    const uncommitted = snapshot?.degraded && connection === 'connected' && authoritative
        ? machine.filter(span => !lastDurable || (span.start_ms ?? -1) > (lastDurable.end_ms ?? lastDurable.start_ms ?? 0))
        : [];
    const currentSpans = cacheCleared || refreshSnapshot.current ? [] : authoritative ? [...authoritative, ...uncommitted] : machine;
    const rows = currentSpans.filter(span => !span.isLineBreak && !span.isSystemMessage);
    const interim = captionState === 'reconnecting' || cacheCleared ? { id: '', en: '' }
        : snapshot?.degraded ? draft : snapshot?.interim ?? draft;
    const newest = rows[rows.length - 1]?.id;
    // Keep the newest row in view beneath the service controls. On phones
    // the audience panel sits above the preview, on larger screens beside it.
    const previewHeight = isRehearsal
        ? 'max-h-[min(62dvh,38rem)] min-h-[min(13rem,62dvh)]'
        : 'min-h-[min(10rem,50dvh)] max-h-[clamp(10rem,100dvh_-_35rem,38rem)] min-[700px]:min-h-[13rem] min-[700px]:max-h-[clamp(13rem,100dvh_-_22rem,38rem)]';
    const headerStatus = error || (connection === 'connected'
        ? isRehearsal && captionState === 'ended' ? 'Rehearsal ended'
            : isRehearsal && captionState === 'live' ? rehearsalSource?.type === 'mixer' ? 'Using live audio input' : 'Playing sample'
                : LABELS[captionState]
        : connection === 'reconnecting' ? 'Preview reconnecting'
            : isRehearsal && !rehearsalSource ? 'Ready to rehearse' : 'Opening preview');

    const downloadSrt = (language: 'en' | 'orig') => {
        const text = generateSrt(currentSpans, language);
        if (!text) return;
        const url = URL.createObjectURL(new Blob([text], { type: 'text/plain' }));
        const link = document.createElement('a');
        link.href = url;
        const name = (snapshot?.serviceName ?? (isRehearsal ? 'Rehearsal' : 'Transcript')).replace(/[^\p{L}\p{N}-]+/gu, '-');
        link.download = `Harmoni-${name}-${language === 'orig' ? 'ID' : 'EN'}.srt`;
        link.click();
        URL.revokeObjectURL(url);
    };

    const clearPreview = () => {
        if (!window.confirm('Clear the caption preview on this device?')) return;
        if (!isRehearsal) browserStorage.removeItem(STORAGE_KEY);
        refreshSnapshot.current = true;
        setCacheCleared(true);
        setSpans([]);
        setDraft({ id: '', en: '' });
        openSpan.current = null;
        setSelected(null);
        setOptions(false);
        menuTrigger.current?.focus();
    };

    return (
        <section aria-labelledby={headingId} className="min-w-0 rounded-xl border border-harmoni-divider bg-harmoni-surface shadow-sm">
            <div className="flex items-center justify-between gap-2 border-b border-harmoni-divider px-3 py-2 sm:px-4">
                <div className="min-w-0">
                    <h2 id={headingId} className="text-lg font-bold">{isRehearsal ? 'Rehearsal captions' : 'Caption preview'}</h2>
                    {(isRehearsal || error || connection !== 'connected') && <p role={error ? 'alert' : 'status'}
                        className="text-xs text-harmoni-muted">{headerStatus}</p>}
                </div>
                <div ref={displayMenu} className="relative shrink-0" onBlur={event => {
                    if (event.relatedTarget instanceof Node && !event.currentTarget.contains(event.relatedTarget)) setOptions(false);
                }} onKeyDown={event => {
                    if (event.key !== 'Escape' || !options) return;
                    event.stopPropagation();
                    setOptions(false);
                    menuTrigger.current?.focus();
                }}>
                    <button ref={menuTrigger} type="button" className={ACTION} aria-expanded={options} aria-controls={options ? `${headingId}-options` : undefined} onClick={() => setOptions(!options)}>Options</button>
                    {options && <div id={`${headingId}-options`} className="absolute right-0 top-full z-10 mt-2 grid max-h-[min(48dvh,24rem)] w-[min(18rem,calc(100vw_-_4rem))] scroll-mb-2 gap-2 overflow-y-auto overscroll-contain rounded-xl border border-harmoni-border bg-harmoni-surface p-3 shadow-lg">
                        <p className="text-sm font-bold">Text size</p>
                        <div role="group" aria-label="Text size" className="grid grid-cols-[1fr_1.2fr_1fr] gap-1.5">
                            {(['small', 'regular', 'large'] as const).map(size => <button key={size} type="button" aria-pressed={fontSize === size}
                                className={`${FOCUS} min-h-11 rounded-lg border border-harmoni-border px-1 py-2 text-sm font-semibold capitalize hover:bg-harmoni-inset aria-pressed:bg-harmoni-primary aria-pressed:font-bold aria-pressed:text-harmoni-on-primary aria-pressed:hover:bg-harmoni-primary forced-colors:aria-pressed:border-[Highlight] forced-colors:aria-pressed:underline`} onClick={() => {
                                setFontSize(size);
                                browserStorage.setItem('adminFontSize', size);
                            }}>{size}</button>)}
                        </div>
                        {onAppearanceChange && <label className="grid gap-1 text-sm font-bold">Appearance<select value={appearance} className={FIELD} onChange={event => onAppearanceChange(event.target.value as Appearance)}>
                            <option value="system">System</option><option value="day">Day</option><option value="night">Night</option>
                        </select></label>}
                        <button type="button" className={ACTION} disabled={!rows.some(row => row.en.trim())} onClick={() => downloadSrt('en')}>Download English (.srt)</button>
                        <button type="button" className={ACTION} disabled={!rows.some(row => row.orig.trim())} onClick={() => downloadSrt('orig')}>Download Indonesian (.srt)</button>
                        <button type="button" className={ACTION} disabled={!rows.length && !interim.id && !interim.en} onClick={clearPreview}>Clear saved preview</button>
                    </div>}
                </div>
            </div>
            <div className={`${PAIR} hidden px-3 py-2 text-xs font-bold text-harmoni-muted min-[700px]:grid sm:px-4`} aria-hidden="true">
                <span>Capture</span><span>Indonesian · source</span><span>English · translation</span>
            </div>
            <div ref={scroll.scroller} role="region" aria-label="Bilingual transcript" tabIndex={0}
                className={`relative overflow-y-auto overscroll-y-contain rounded-b-xl [overflow-anchor:none] ${previewHeight} ${FOCUS}`}
                onScroll={scroll.onScroll} onWheel={scroll.onWheel} onTouchStart={scroll.onTouchStart} onTouchMove={scroll.onTouchMove} onKeyDown={scroll.onKeyDown}>
                {!rows.length && !interim.id && !interim.en && <div className="grid min-h-[inherit] place-content-center justify-items-center gap-3 p-4 text-center text-sm text-harmoni-muted">
                    <svg aria-hidden="true" width="38" height="32" viewBox="0 0 38 32" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round">
                        <rect x="2" y="3" width="34" height="26" rx="5" />
                        <path d="M8 15h5m5 0h12M8 21h12m5 0h5" />
                    </svg>
                    <p>{captionState === 'live' ? 'Waiting for speech.' : 'Indonesian and English captions will appear here.'}</p>
                </div>}
                {rows.map(row => <div key={row.id} data-caption-row={row.id}
                    className={`${PAIR} border-t border-harmoni-divider px-3 py-2.5 sm:px-4 ${row.id === newest ? 'border-l-2 border-l-harmoni-accent bg-harmoni-inset' : ''}`}>
                    <div className="flex items-center gap-2 text-xs text-harmoni-muted min-[700px]:flex-col min-[700px]:items-start min-[700px]:gap-1">
                        <span>{elapsed(row.start_ms)}</span>{row.id === newest && <strong className="text-harmoni-gold">Newest</strong>}
                        {!!row.changed?.length && <strong className="text-harmoni-gold">Corrected</strong>}
                    </div>
                    <p lang="id" className={`break-words ${fontClasses[fontSize]}`}><span className="mr-2 text-xs font-semibold text-harmoni-muted min-[700px]:sr-only">ID</span>
                        <span className={row.changed?.includes('id') ? 'underline decoration-harmoni-gold decoration-2 underline-offset-2' : undefined}>{row.orig || '—'}</span>
                    </p>
                    <div lang="en" className={`min-w-0 break-words ${fontClasses[fontSize]}`}>
                        <div className="grid grid-cols-[auto_minmax(0,1fr)] items-baseline gap-2 min-[700px]:block">
                        <span className="text-xs font-semibold text-harmoni-muted min-[700px]:sr-only">EN</span>
                        {!row.en ? <span className="text-sm text-harmoni-muted">English pending</span> : !row.orig ? row.en :
                            <button type="button" aria-expanded={selected === row.id} aria-controls={selected === row.id ? `${headingId}-original` : undefined}
                                className={`max-w-full break-words text-left underline underline-offset-2 ${row.changed?.includes('en') ? 'decoration-harmoni-gold decoration-2' : 'decoration-harmoni-divider'} ${FOCUS}`} onClick={() => {
                                    if (selected === row.id) setSelected(null);
                                    else {
                                        scroll.reveal();
                                        setSelected(row.id);
                                    }
                                }} onKeyDown={event => { if (event.key === 'Escape') setSelected(null); }}>{row.en}</button>}
                        </div>
                        {selected === row.id && <p ref={scroll.detail} id={`${headingId}-original`} lang="id" className="mt-2 rounded border border-harmoni-divider bg-harmoni-inset p-2 text-sm"><strong lang="en" className="mr-2">Original Indonesian</strong>{row.orig}</p>}
                    </div>
                </div>)}
                {(interim.id || interim.en) && <div className={`${PAIR} border-t border-harmoni-divider px-3 py-2 text-harmoni-muted sm:px-4`}>
                    <strong className="text-xs">Partial</strong>
                    <p lang="id" className={`break-words ${fontClasses[fontSize]}`}><span className="mr-2 text-xs min-[700px]:sr-only">ID</span>{interim.id || '—'}</p>
                    <p lang="en" className={`break-words ${fontClasses[fontSize]}`}><span className="mr-2 text-xs min-[700px]:sr-only">EN</span>{interim.en || 'English pending'}</p>
                </div>}
            </div>
            {!scroll.following && <div className="border-t border-harmoni-divider p-2 text-right"><button type="button" onClick={() => {
                setSelected(null);
                scroll.jumpToLive();
            }} className={ACTION}>Jump to live</button></div>}
        </section>
    );
}
