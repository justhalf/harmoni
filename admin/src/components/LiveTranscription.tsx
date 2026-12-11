/**
 * LiveTranscription.tsx — Real-time dual-panel translation viewer for the admin dashboard.
 *
 * Displays synchronized Indonesian and English captions for a live service
 * or a private rehearsal.
 *
 * Key design decisions:
 * - createPortal for popover: The outer container uses backdrop-blur-xl which creates
 *   a new stacking context. Without createPortal, the popover would be clipped.
 * - activePopoverIdRef (useRef): Prevents stale closures in scroll/resize handlers.
 *   React state (activePopover) can be stale inside event handlers registered in
 *   useEffect. The ref always holds the latest ID. See Lesson #9 pattern.
 * - Keep both panes at the live edge until the operator scrolls back.
 * - overflow-hidden on grid: Prevents the Original text box from growing in height
 *   as new streamed text arrives. Both panels scroll internally instead.
 * - SRT export: Use the current service timeline and source speech timestamps.
 * - mousedown dismiss: Uses document-level mousedown (not click) to dismiss the
 *   popover before React's synthetic click phase, ensuring instant response.
 */
import { useState, useEffect, useLayoutEffect, useRef, useId } from 'react';
import { createPortal } from 'react-dom';
import { generateSrt, readCaptionBatch, selectSrtSpans } from './captionStream';
import type { CaptionSpan as TextSpan, CaptionToken } from './captionStream';

export type CaptionState = 'standby' | 'starting' | 'live' | 'reconnecting' | 'ended';

export interface BroadcastEvent {
    type?: string;
    soniox_activated?: boolean;
    soniox_connected?: boolean;
    caption_state?: CaptionState;
    session_started_at?: number | null;
    tokens?: CaptionToken[];
    active_clients?: number;
    active_admins?: number;
    audio_device_index?: number | string | null;
    audio_device_channels?: number;
    detail?: string;
}

interface RehearsalPreview {
    request: { token: string; filename: string } | null;
    stopping: boolean;
    onClose: () => void;
}

type LiveTranscriptionProps =
    | { sessionToken: string; onEvent?: (payload: BroadcastEvent) => void; visible?: boolean; rehearsal?: never }
    | { rehearsal: RehearsalPreview; sessionToken?: never; onEvent?: never; visible?: never };

type FontSize = 'small' | 'regular' | 'large';

const savedFontSize = (): FontSize => {
    const saved = localStorage.getItem('adminFontSize');
    return saved === 'small' || saved === 'large' ? saved : 'regular';
};
const savedDarkMode = () => localStorage.getItem('adminDarkMode') !== 'false';

export default function LiveTranscription({ sessionToken, onEvent, rehearsal, visible = true }: LiveTranscriptionProps) {
    const [connectionState, setConnectionState] = useState<'idle' | 'connecting' | 'connected' | 'error'>('idle');
    const [hasConnectedOnce, setHasConnectedOnce] = useState(false);
    const [captionState, setCaptionState] = useState<CaptionState>('standby');
    const [errorMsg, setErrorMsg] = useState<string>('');
    const previewId = useId();
    const isRehearsal = rehearsal !== undefined;
    const rehearsalFilename = rehearsal?.request?.filename;
    const rehearsalToken = rehearsal?.request?.token;
    const rehearsalStopping = rehearsal?.stopping;
    const socketRef = useRef<WebSocket | null>(null);
    const stopBeforeOpenRef = useRef(false);
    const callbacksRef = useRef({ onEvent, onRehearsalClose: rehearsal?.onClose });
    useLayoutEffect(() => {
        callbacksRef.current = { onEvent, onRehearsalClose: rehearsal?.onClose };
    }, [onEvent, rehearsal?.onClose]);

    // Display Settings Menu State
    const [isDisplayMenuOpen, setIsDisplayMenuOpen] = useState(false);
    const [fontSize, setFontSize] = useState(savedFontSize);

    const [isDarkMode, setIsDarkMode] = useState(savedDarkMode);

    useEffect(() => {
        // The live preview stays mounted during rehearsal. Reapply preferences
        // made in rehearsal when switching back to it.
        if (!visible) return;
        setFontSize(savedFontSize());
        setIsDarkMode(savedDarkMode());
    }, [visible]);

    useEffect(() => {
        localStorage.setItem('adminFontSize', fontSize);
    }, [fontSize]);

    useEffect(() => {
        localStorage.setItem('adminDarkMode', JSON.stringify(isDarkMode));
        if (isDarkMode) {
            document.documentElement.classList.add('dark');
        } else {
            document.documentElement.classList.remove('dark');
        }
    }, [isDarkMode]);

    const getFontSizeClass = () => {
        switch (fontSize) {
            case 'small': return 'text-base sm:text-lg';
            case 'large': return 'text-2xl sm:text-3xl';
            default: return 'text-xl sm:text-2xl';
        }
    };

    // --- Transcription data state ---
    // spans: finalized text segments with IDs, original text, English text, and timestamps.
    // draftTextEn/draftTextOrig: in-progress text from Soniox (not yet finalized).
    // Keep a segment open across messages until Soniox marks its end.
    const [spans, setSpans] = useState<TextSpan[]>([]);
    const [draftTextEn, setDraftTextEn] = useState<string>('');
    const [draftTextOrig, setDraftTextOrig] = useState<string>('');
    const openSpanRef = useRef<TextSpan | null>(null);
    const sessionStartedAtRef = useRef<number>(undefined);
    const [sessionStartedAt, setSessionStartedAt] = useState<number>();

    // --- Popover state ---
    // activePopover: React state for rendering (contains id + orig text).
    // activePopoverIdRef: Mirror ref for use in event handlers that may capture
    //   stale closures (handleScroll, updatePopoverPosition, handleClickOutside).
    //   Both must be kept in sync on every popover open/close/switch.
    // popoverRect: DOMRect of the clicked span, used for positioning the popover.
    const [activePopover, setActivePopover] = useState<{ id: string; orig: string; } | null>(null);
    const activePopoverIdRef = useRef<string | null>(null);
    const [popoverRect, setPopoverRect] = useState<DOMRect | null>(null);

    const scrollRefEn = useRef<HTMLDivElement>(null);
    const scrollRefOrig = useRef<HTMLDivElement>(null);

    const STORAGE_KEY = 'harmoni-transcription-v1';
    const EXPIRY_MS = 3 * 24 * 60 * 60 * 1000; // 3 days

    const displayMenuRef = useRef<HTMLDivElement>(null);

    // Determines if we should force scroll-to-bottom on the next layout paint.
    const shouldAutoScrollRef = useRef(true);
    // Record programmatic writes so the resulting scroll event is not mistaken for review.
    const scrollPositions = useRef({ en: 0, orig: 0 });
    // Determines if the "More Below" button should be shown
    const [showMoreBelow, setShowMoreBelow] = useState(false);

    // Fade-out parameters
    const [topAlpha, setTopAlpha] = useState(1);

    const generateId = () => Math.random().toString(36).substring(2, 11);

    const exportSpans = selectSrtSpans(spans, sessionStartedAt);

    const downloadSrt = (lang: 'en' | 'orig') => {
        const srtContent = generateSrt(exportSpans, lang);
        if (!srtContent) return;
        const blob = new Blob([srtContent], { type: 'text/plain' });
        const url = URL.createObjectURL(blob);
        const a = document.createElement('a');
        a.href = url;
        const datestring = new Date().toISOString().replace(/[:.]/g, '-').slice(0, 19);
        const prefix = isRehearsal ? 'GPBB_Rehearsal' : 'GPBB_Transcription';
        a.download = `${prefix}_${lang}_${datestring}.srt`;
        document.body.appendChild(a);
        a.click();
        document.body.removeChild(a);
        URL.revokeObjectURL(url);
    };

    const updatePopoverPosition = () => {
        if (!activePopoverIdRef.current) return;
        const el = document.getElementById(`span-${activePopoverIdRef.current}`);
        if (!el) {
            setPopoverRect(null);
            return;
        }

        const rect = el.getBoundingClientRect();
        const container = scrollRefEn.current?.getBoundingClientRect();

        if (container) {
            if (rect.bottom < container.top || rect.top > container.bottom) {
                setPopoverRect(null);
                return;
            }
        }
        setPopoverRect(rect);
    };

    const setScrollPosition = (panel: 'en' | 'orig', top: number) => {
        const scroller = panel === 'en' ? scrollRefEn.current : scrollRefOrig.current;
        if (!scroller) return;
        scroller.scrollTop = top;
        scrollPositions.current[panel] = scroller.scrollTop;
    };

    const handleScroll = (e: React.UIEvent<HTMLDivElement>) => {
        const target = e.currentTarget;
        const isEnglish = target === scrollRefEn.current;
        const panel = isEnglish ? 'en' : 'orig';
        const { scrollTop, scrollHeight, clientHeight } = target;

        if (isEnglish) {
            const opacity = scrollHeight <= clientHeight + 10 ? 1 : Math.max(0.2, 1 - scrollTop / 200);
            setTopAlpha(opacity);
        }

        if (Math.abs(scrollTop - scrollPositions.current[panel]) < 1) {
            updatePopoverPosition();
            return;
        }

        scrollPositions.current[panel] = scrollTop;
        const scrollableHeight = scrollHeight - clientHeight;
        const atBottom = scrollableHeight - scrollTop < 32;
        shouldAutoScrollRef.current = atBottom;
        setShowMoreBelow(!atBottom);

        const other = isEnglish ? scrollRefOrig.current : scrollRefEn.current;
        if (other) {
            const ratio = atBottom ? 1 : scrollTop / (scrollableHeight || 1);
            setScrollPosition(isEnglish ? 'orig' : 'en', ratio * (other.scrollHeight - other.clientHeight));
        }

        activePopoverIdRef.current = null;
        setActivePopover(null);
        setPopoverRect(null);
    };

    const scrollToBottom = () => {
        shouldAutoScrollRef.current = true;
        setShowMoreBelow(false);
        setScrollPosition('en', scrollRefEn.current?.scrollHeight ?? 0);
        setScrollPosition('orig', scrollRefOrig.current?.scrollHeight ?? 0);
    };

    // Update position whenever activePopover changes, or on window resize
    useEffect(() => {
        const handleResize = () => {
            updatePopoverPosition();
            if (shouldAutoScrollRef.current) {
                scrollToBottom();
            }
        };
        window.addEventListener('resize', handleResize);
        return () => window.removeEventListener('resize', handleResize);
    }, [activePopover]);
    // Tap outside to dismiss
    useEffect(() => {
        const handleClickOutside = (e: MouseEvent) => {
            const target = e.target as HTMLElement;

            // Handle Popover dismissal
            if (activePopover) {
                const isClickInPopover = target.closest('#translation-popover');
                const isClickOnSpan = target.closest('span[id^="span-"]');
                const isClickInEnBox = scrollRefEn.current?.contains(target);

                if (!isClickInPopover && (!isClickInEnBox || !isClickOnSpan)) {
                    activePopoverIdRef.current = null;
                    setActivePopover(null);
                    setPopoverRect(null);
                }
            }

            // Handle Display Menu dismissal
            if (isDisplayMenuOpen && !displayMenuRef.current?.contains(target)) {
                setIsDisplayMenuOpen(false);
            }
        };
        // Use mousedown instead of click to trigger before simulated/child bubbling
        document.addEventListener('mousedown', handleClickOutside);
        return () => document.removeEventListener('mousedown', handleClickOutside);
    }, [activePopover, isDisplayMenuOpen]);

    const hasLoadedFromStorageRef = useRef(false);

    // Initial load from localStorage - only runs ONCE when refs are ready
    useEffect(() => {
        if (isRehearsal || !scrollRefEn.current) return;
        if (hasLoadedFromStorageRef.current) return; // Only do this once
        hasLoadedFromStorageRef.current = true;

        const saved = localStorage.getItem(STORAGE_KEY);
        if (saved) {
            try {
                const { expiry, lastSaved, spans: savedSpans } = JSON.parse(saved);
                if (Date.now() < expiry) {
                    const filteredSpans = savedSpans.filter((s: TextSpan) => !s.isSystemMessage);

                    if (filteredSpans.length > 0) {
                        const savedDate = new Date(lastSaved || Date.now());
                        const months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
                        const dateStr = `${savedDate.getDate()} ${months[savedDate.getMonth()]} ${savedDate.getFullYear()}`;
                        const timeStr = `${String(savedDate.getHours()).padStart(2, '0')}:${String(savedDate.getMinutes()).padStart(2, '0')}`;

                        const indicatorSpan: TextSpan = {
                            id: `system-${Date.now()}`,
                            orig: `loaded data from ${dateStr}, ${timeStr}`,
                            en: `loaded data from ${dateStr}, ${timeStr}`,
                            isSystemMessage: true
                        };
                        setSpans([...filteredSpans, indicatorSpan]);
                    }
                } else {
                    localStorage.removeItem(STORAGE_KEY);
                }
            } catch (e) {
                console.error("Failed to parse saved transcription", e);
                localStorage.removeItem(STORAGE_KEY);
            }
        }
    }, [sessionToken, isRehearsal]);

    // Save to localStorage on change
    useEffect(() => {
        if (isRehearsal || spans.length === 0) return;
        // Don't save if it's only the system message
        const realSpans = spans.filter(s => !s.isSystemMessage);
        if (realSpans.length === 0) return;

        const data = {
            expiry: Date.now() + EXPIRY_MS,
            lastSaved: Date.now(),
            spans: realSpans
        };
        localStorage.setItem(STORAGE_KEY, JSON.stringify(data));
    }, [spans, isRehearsal]);
    const [reconnectTrigger, setReconnectTrigger] = useState(0);
    const reconnectTimeoutRef = useRef<number | null>(null);



    useLayoutEffect(() => {
        if (visible && shouldAutoScrollRef.current) {
            scrollToBottom();
            updatePopoverPosition();
        }
    }, [spans, draftTextEn, draftTextOrig, fontSize, visible]);

    useEffect(() => {
        const auth = isRehearsal
            ? rehearsalToken && rehearsalFilename && { token: rehearsalToken, filename: rehearsalFilename }
            : sessionToken && { token: sessionToken, is_admin: true };
        if (!auth) return;

        setConnectionState('connecting');
        const wsHost = window.location.protocol === 'https:' ? 'wss:' : 'ws:';
        const endpoint = isRehearsal ? '/ws/admin/rehearsal' : '/ws/listen';
        const wsUrl = `${wsHost}//${window.location.host}${endpoint}`;
        const ws = new WebSocket(wsUrl);
        socketRef.current = ws;
        let receivedRehearsalEnd = false;

        ws.onopen = () => {
            ws.send(JSON.stringify(auth));
            setErrorMsg('');
        };

        const clearPending = () => {
            openSpanRef.current = null;
            setDraftTextEn('');
            setDraftTextOrig('');
        };

        ws.onmessage = (event) => {
            try {
                const payload: BroadcastEvent = JSON.parse(event.data);
                callbacksRef.current.onEvent?.(payload);

                if (isRehearsal && payload.type === 'error') {
                    receivedRehearsalEnd = true;
                    clearPending();
                    setErrorMsg(payload.detail || 'The rehearsal could not continue.');
                    return;
                }

                if (payload.type === 'status') {
                    setConnectionState('connected');
                    setHasConnectedOnce(true);
                    const fallbackState = payload.soniox_activated ? (payload.soniox_connected ? 'live' : 'starting') : 'standby';
                    const nextState = payload.caption_state ?? fallbackState;
                    setCaptionState(nextState);
                    if (isRehearsal && nextState === 'ended') receivedRehearsalEnd = true;

                    const nextSession = payload.session_started_at;
                    if (typeof nextSession === 'number' && nextSession !== sessionStartedAtRef.current) {
                        clearPending();
                        sessionStartedAtRef.current = nextSession;
                        setSessionStartedAt(nextSession);
                        const boundary: TextSpan = { id: generateId(), orig: '', en: '', isLineBreak: true };
                        setSpans(previous => {
                            const last = previous[previous.length - 1];
                            return last && !last.isLineBreak && !last.isSystemMessage
                                ? [...previous, boundary]
                                : previous;
                        });
                    }

                    if (nextState !== 'live') clearPending();
                    return;
                }

                if (!Array.isArray(payload.tokens)) return;
                const batch = readCaptionBatch(
                    payload.tokens,
                    openSpanRef.current,
                    sessionStartedAtRef.current,
                    generateId,
                );
                openSpanRef.current = batch.openSpan;
                setDraftTextOrig(batch.draftOrig);
                setDraftTextEn(batch.draftEn);

                if (batch.spans.length > 0) {
                    setSpans(previous => {
                        const last = previous[previous.length - 1];
                        return last?.id === batch.spans[0].id
                            ? [...previous.slice(0, -1), ...batch.spans]
                            : [...previous, ...batch.spans];
                    });
                }
            } catch (err) {
                console.error("Failed to parse token payload", err);
            }
        };

        ws.onclose = (event) => {
            clearPending();
            if (isRehearsal) {
                callbacksRef.current.onRehearsalClose?.();
                if (event.code === 1008) {
                    setErrorMsg('Rehearsal access expired. Start again to refresh your admin access.');
                } else if (stopBeforeOpenRef.current) {
                    setConnectionState('connected');
                    setCaptionState('ended');
                } else if (!receivedRehearsalEnd) {
                    setErrorMsg('Rehearsal interrupted. Start again to play the sample from the beginning.');
                }
                return;
            }
            setConnectionState('error');
            if (event.code === 1008) {
                setErrorMsg('Preview access expired.');
            } else {
                // setErrorMsg('Lost connection. Reconnecting in 3s...');
                // Auto-reconnect
                reconnectTimeoutRef.current = window.setTimeout(() => {
                    setReconnectTrigger(prev => prev + 1);
                }, 3000);
            }
        };

        ws.onerror = (error) => {
            console.error("WebSocket Error:", error);
        };

        return () => {
            ws.onopen = null;
            ws.onmessage = null;
            ws.onclose = null;
            ws.onerror = null;
            ws.close();
            socketRef.current = null;
            if (reconnectTimeoutRef.current) {
                clearTimeout(reconnectTimeoutRef.current);
            }
        };
    }, [sessionToken, reconnectTrigger, isRehearsal, rehearsalFilename, rehearsalToken]);

    useEffect(() => {
        if (!rehearsalStopping || !socketRef.current) return;
        const socket = socketRef.current;
        if (socket.readyState === WebSocket.OPEN) {
            socket.send(JSON.stringify({ type: 'stop' }));
        } else if (socket.readyState === WebSocket.CONNECTING) {
            stopBeforeOpenRef.current = true;
            socket.close();
        }
    }, [rehearsalStopping]);

    const liveLabels: Record<CaptionState, string> = {
        live: 'Live', starting: 'Starting', reconnecting: 'Reconnecting', ended: 'Ended', standby: 'Standby',
    };
    const rehearsalLabels: Record<CaptionState, string> = {
        live: 'Playing sample', starting: 'Starting rehearsal', reconnecting: 'Reconnecting rehearsal',
        ended: 'Rehearsal ended', standby: 'Ready to rehearse',
    };
    const previewStatus = errorMsg || (connectionState === 'connected'
        ? (isRehearsal ? rehearsalLabels : liveLabels)[captionState]
        : isRehearsal ? (rehearsalFilename ? 'Opening rehearsal' : 'Ready to rehearse')
            : hasConnectedOnce ? 'Preview reconnecting' : sessionToken ? 'Opening preview' : 'Preview unavailable');
    const previewLive = connectionState === 'connected' && captionState === 'live';
    const controlClass = `min-h-11 rounded-lg border px-3 text-sm font-semibold transition-colors focus-visible:outline focus-visible:outline-2 focus-visible:outline-offset-2 ${isDarkMode
        ? 'border-harmoni-border text-harmoni-ivory hover:bg-white/10 focus-visible:outline-harmoni-gold'
        : 'border-slate-300 text-slate-800 hover:bg-slate-100 focus-visible:outline-slate-700'}`;

    const clearPreview = () => {
        if (!window.confirm('Clear the caption preview on this device?')) return;
        if (!isRehearsal) localStorage.removeItem(STORAGE_KEY);
        setSpans([]);
        setDraftTextEn('');
        setDraftTextOrig('');
        openSpanRef.current = null;
        activePopoverIdRef.current = null;
        setActivePopover(null);
        setPopoverRect(null);
        scrollToBottom();
        setIsDisplayMenuOpen(false);
    };

    return (
        <section
            aria-labelledby={previewId}
            className={`flex h-[min(43rem,calc(100dvh-2rem))] min-h-[30rem] min-w-0 flex-col rounded-2xl border p-4 sm:min-h-[34rem] sm:p-5 ${isDarkMode
                ? 'border-harmoni-border bg-harmoni-surface text-harmoni-ivory'
                : 'border-slate-300 bg-slate-50 text-slate-900'}`}
        >
            <div className={`mb-4 flex shrink-0 items-start justify-between gap-2 border-b pb-3 ${isDarkMode ? 'border-harmoni-border' : 'border-slate-300'}`}>
                <div className="min-w-0">
                    <h2 id={previewId} className="font-serif text-2xl">{isRehearsal ? 'Rehearsal captions' : 'Caption preview'}</h2>
                    <p role={isRehearsal ? (errorMsg ? 'alert' : 'status') : undefined} className={`mt-1 text-xs font-semibold ${previewLive && !errorMsg
                        ? (isDarkMode ? 'text-harmoni-live' : 'text-emerald-700')
                        : (isDarkMode ? 'text-harmoni-muted' : 'text-slate-600')}`}>
                        {previewStatus}
                    </p>
                </div>
                <div
                    className="relative shrink-0"
                    ref={displayMenuRef}
                    onKeyDown={(e) => {
                        if (e.key === 'Escape' && isDisplayMenuOpen) {
                            setIsDisplayMenuOpen(false);
                            displayMenuRef.current?.querySelector('button')?.focus();
                        }
                    }}
                >
                    <button
                        type="button"
                        onClick={() => setIsDisplayMenuOpen(!isDisplayMenuOpen)}
                        aria-controls={isDisplayMenuOpen ? `${previewId}-options` : undefined}
                        aria-expanded={isDisplayMenuOpen}
                        className={controlClass}
                    >
                        Options
                    </button>
                    {isDisplayMenuOpen && (
                        <div
                            id={`${previewId}-options`}
                            className={`absolute right-0 top-full z-50 mt-2 w-[min(17rem,calc(100vw-4rem))] space-y-3 rounded-xl border p-3 shadow-lg ${isDarkMode
                                ? 'border-harmoni-border bg-harmoni-inset'
                                : 'border-slate-300 bg-white'}`}
                        >
                            <p className="text-sm font-semibold">Text size</p>
                            <div className="grid grid-cols-3 gap-1" role="group" aria-label="Text size">
                                {(['small', 'regular', 'large'] as const).map(size => (
                                    <button
                                        key={size}
                                        type="button"
                                        onClick={() => setFontSize(size)}
                                        aria-pressed={fontSize === size}
                                        className={`${controlClass} px-1 capitalize ${fontSize === size ? (isDarkMode ? 'bg-harmoni-surface' : 'bg-slate-200') : ''}`}
                                    >
                                        {size}
                                    </button>
                                ))}
                            </div>
                            <div className="grid gap-2">
                                <button type="button" onClick={() => setIsDarkMode(!isDarkMode)} className={controlClass}>
                                    {isDarkMode ? 'Use light theme' : 'Use dark theme'}
                                </button>
                                <button type="button" onClick={() => downloadSrt('en')} disabled={!exportSpans.some(span => !span.isSystemMessage && span.en.trim())} className={`${controlClass} disabled:opacity-50`}>Download English (.srt)</button>
                                <button type="button" onClick={() => downloadSrt('orig')} disabled={!exportSpans.some(span => !span.isSystemMessage && span.orig.trim())} className={`${controlClass} disabled:opacity-50`}>Download Indonesian (.srt)</button>
                                <button type="button" onClick={clearPreview} className={controlClass}>Clear saved preview</button>
                            </div>
                        </div>
                    )}
                </div>
            </div>

            {/* Translation Viewer Container */}
            <div className="grid min-h-0 flex-1 grid-rows-2 gap-3 sm:grid-cols-2 sm:grid-rows-1">
                {/* English Box */}
                <div className={`relative flex min-h-0 min-w-0 flex-col rounded-xl border p-3 sm:p-4 ${isDarkMode ? 'border-harmoni-gold/40 bg-harmoni-inset' : 'border-amber-700/30 bg-white'}`}>
                    <h3 className={`mb-3 shrink-0 border-b pb-2 text-sm font-semibold ${isDarkMode ? 'border-harmoni-border text-harmoni-gold' : 'border-slate-200 text-amber-900'}`}>
                        English captions
                    </h3>

                    <div
                        ref={scrollRefEn}
                        lang="en"
                        role="region"
                        aria-label="English transcript"
                        tabIndex={0}
                        onScroll={handleScroll}
                        className={`overflow-y-auto overflow-x-hidden [overflow-anchor:none] break-words leading-relaxed font-sans outline-offset-2 focus-visible:outline focus-visible:outline-1 focus-visible:outline-harmoni-gold scrollbar-thin scrollbar-thumb-slate-600 scrollbar-track-transparent pr-2 flex-1 relative transition-colors duration-200 ${getFontSizeClass()} ${isDarkMode ? 'text-harmoni-ivory' : 'text-slate-800'}`}
                        style={{
                            WebkitMaskImage: `linear-gradient(to bottom, rgba(0,0,0,${topAlpha.toFixed(2)}) 0%, rgba(0,0,0,1) 30%)`,
                            maskImage: `linear-gradient(to bottom, rgba(0,0,0,${topAlpha.toFixed(2)}) 0%, rgba(0,0,0,1) 30%)`,
                            WebkitMaskSize: '100% 100%',
                            maskSize: '100% 100%',
                            WebkitMaskRepeat: 'no-repeat',
                            maskRepeat: 'no-repeat',
                        }}
                    >
                        {spans.length === 0 && draftTextEn === '' ? (
                            <div className={`mt-2 text-sm ${isDarkMode ? 'text-harmoni-muted' : 'text-slate-600'}`}>
                                {captionState === 'live' ? 'Waiting for speech.' : 'English captions will appear here when the session is live.'}
                            </div>
                        ) : (
                            <>
                                {(() => {
                                    const systemIdx = spans.findIndex(s => s.isSystemMessage);
                                    if (systemIdx === -1) {
                                        return (
                                            <div>
                                                {spans.map((span, index) => {
                                                    if (span.isLineBreak) {
                                                        if (index === 0 || spans[index - 1]?.isLineBreak) return null;
                                                        return <div key={span.id} className="h-4 sm:h-6 w-full shrink-0"></div>;
                                                    }
                                                    return (
                                                        <span
                                                            key={span.id} id={`span-${span.id}`}
                                                            onClick={(e) => {
                                                                e.stopPropagation();
                                                                if (span.orig.trim() && span.orig !== '<end>') {
                                                                    if (activePopover?.id === span.id) {
                                                                        activePopoverIdRef.current = null;
                                                                        setActivePopover(null);
                                                                        setPopoverRect(null);
                                                                    } else {
                                                                        activePopoverIdRef.current = span.id;
                                                                        setActivePopover({ id: span.id, orig: span.orig });
                                                                        setPopoverRect(e.currentTarget.getBoundingClientRect());
                                                                    }
                                                                }
                                                            }}
                                                            className={`relative transition-colors rounded ${span.orig.trim() && span.orig !== '<end>' ? (isDarkMode ? 'cursor-pointer hover:bg-slate-700' : 'cursor-pointer hover:bg-slate-200') : ''} ${activePopover?.id === span.id ? (isDarkMode ? 'bg-indigo-900/50' : 'bg-indigo-100') : ''}`}
                                                        >
                                                            {span.en}
                                                        </span>
                                                    );
                                                })}
                                                {draftTextEn && <span className={`transition-opacity duration-200 ${isDarkMode ? 'text-slate-500' : 'text-slate-400'}`}>{draftTextEn}</span>}
                                            </div>
                                        );
                                    }

                                    const oldSpans = spans.slice(0, systemIdx);
                                    const systemSpan = spans[systemIdx];
                                    const newSpans = spans.slice(systemIdx + 1);

                                    return (
                                        <>
                                            <div>
                                                {oldSpans.map((span, index) => {
                                                    if (span.isLineBreak) {
                                                        if (index === 0 || spans[index - 1]?.isLineBreak) return null;
                                                        return <div key={span.id} className="h-4 sm:h-6 w-full shrink-0"></div>;
                                                    }
                                                    return (
                                                        <span
                                                            key={span.id} id={`span-${span.id}`}
                                                            onClick={(e) => {
                                                                e.stopPropagation();
                                                                if (span.orig.trim() && span.orig !== '<end>') {
                                                                    if (activePopover?.id === span.id) {
                                                                        activePopoverIdRef.current = null;
                                                                        setActivePopover(null);
                                                                        setPopoverRect(null);
                                                                    } else {
                                                                        activePopoverIdRef.current = span.id;
                                                                        setActivePopover({ id: span.id, orig: span.orig });
                                                                        setPopoverRect(e.currentTarget.getBoundingClientRect());
                                                                    }
                                                                }
                                                            }}
                                                            className={`relative transition-colors rounded ${span.orig.trim() && span.orig !== '<end>' ? (isDarkMode ? 'cursor-pointer hover:bg-slate-700' : 'cursor-pointer hover:bg-slate-200') : ''} ${activePopover?.id === span.id ? (isDarkMode ? 'bg-indigo-900/50' : 'bg-indigo-100') : ''}`}
                                                        >
                                                            {span.en}
                                                        </span>
                                                    );
                                                })}
                                            </div>
                                            <div key={systemSpan.id} className="w-full flex items-center justify-center gap-2 sm:gap-4 mt-[3px] mb-3 opacity-90 select-none text-center">
                                                <div className="h-[1px] w-4 sm:w-8 bg-slate-200 dark:bg-slate-700/50"></div>
                                                <span className="text-[10px] sm:text-[11px] font-medium italic tracking-widest text-slate-500 dark:text-slate-400 whitespace-nowrap">{systemSpan.en}</span>
                                                <div className="h-[1px] w-4 sm:w-8 bg-slate-200 dark:bg-slate-700/50"></div>
                                            </div>
                                            <div>
                                                {newSpans.map((span, index) => {
                                                    if (span.isLineBreak) {
                                                        if (index === 0 || newSpans[index - 1]?.isLineBreak) return null;
                                                        return <div key={span.id} className="h-4 sm:h-6 w-full shrink-0"></div>;
                                                    }
                                                    return (
                                                        <span
                                                            key={span.id} id={`span-${span.id}`}
                                                            onClick={(e) => {
                                                                e.stopPropagation();
                                                                if (span.orig.trim() && span.orig !== '<end>') {
                                                                    if (activePopover?.id === span.id) {
                                                                        activePopoverIdRef.current = null;
                                                                        setActivePopover(null);
                                                                        setPopoverRect(null);
                                                                    } else {
                                                                        activePopoverIdRef.current = span.id;
                                                                        setActivePopover({ id: span.id, orig: span.orig });
                                                                        setPopoverRect(e.currentTarget.getBoundingClientRect());
                                                                    }
                                                                }
                                                            }}
                                                            className={`relative transition-colors rounded ${span.orig.trim() && span.orig !== '<end>' ? (isDarkMode ? 'cursor-pointer hover:bg-slate-700' : 'cursor-pointer hover:bg-slate-200') : ''} ${activePopover?.id === span.id ? (isDarkMode ? 'bg-indigo-900/50' : 'bg-indigo-100') : ''}`}
                                                        >
                                                            {span.en}
                                                        </span>
                                                    );
                                                })}
                                                {draftTextEn && <span className={`transition-opacity duration-200 ${isDarkMode ? 'text-slate-500' : 'text-slate-400'}`}>{draftTextEn}</span>}
                                            </div>
                                        </>
                                    );
                                })()}
                            </>
                        )}
                    </div>

                    {/* Floating "More Below" indicator */}
                    {showMoreBelow && (
                        <div
                            className="absolute bottom-4 left-1/2 z-40 -translate-x-1/2"
                        >
                            <button
                                onClick={scrollToBottom}
                                className={`flex min-h-11 min-w-max items-center space-x-2 rounded-full border px-4 py-2 shadow-lg focus-visible:outline focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-harmoni-gold ${isDarkMode ? 'border-harmoni-gold bg-harmoni-gold text-harmoni-shell hover:bg-amber-200' : 'bg-white border-slate-200 text-slate-700 hover:bg-slate-50'}`}
                            >
                                <svg className="w-4 h-4" fill="none" viewBox="0 0 24 24" stroke="currentColor">
                                    <path strokeLinecap="round" strokeLinejoin="round" strokeWidth={3} d="M19 14l-7 7m0 0l-7-7m7 7V3" />
                                </svg>
                                <span className="text-xs font-bold uppercase tracking-wider">Back to latest</span>
                            </button>
                        </div>
                    )}
                </div>

                {/* Indonesian Box */}
                <div className={`flex min-h-0 min-w-0 flex-col rounded-xl border p-3 sm:p-4 ${isDarkMode ? 'border-harmoni-border bg-harmoni-inset' : 'border-slate-200 bg-white'}`}>
                    <h3 className={`mb-3 shrink-0 border-b pb-2 text-sm font-semibold ${isDarkMode ? 'border-harmoni-border text-harmoni-muted' : 'border-slate-200 text-slate-600'}`}>
                        Indonesian transcript
                    </h3>

                    <div
                        ref={scrollRefOrig}
                        lang="id"
                        role="region"
                        aria-label="Indonesian transcript"
                        tabIndex={0}
                        onScroll={handleScroll}
                        className={`overflow-y-auto overflow-x-hidden [overflow-anchor:none] break-words leading-relaxed font-sans outline-offset-2 focus-visible:outline focus-visible:outline-1 focus-visible:outline-harmoni-gold scrollbar-thin scrollbar-thumb-slate-600 scrollbar-track-transparent pr-2 flex-1 transition-colors duration-200 ${getFontSizeClass()} ${isDarkMode ? 'text-harmoni-ivory' : 'text-slate-800'}`}
                        style={{
                            WebkitMaskImage: `linear-gradient(to bottom, rgba(0,0,0,${topAlpha.toFixed(2)}) 0%, rgba(0,0,0,1) 30%)`,
                            maskImage: `linear-gradient(to bottom, rgba(0,0,0,${topAlpha.toFixed(2)}) 0%, rgba(0,0,0,1) 30%)`,
                            WebkitMaskSize: '100% 100%',
                            maskSize: '100% 100%',
                            WebkitMaskRepeat: 'no-repeat',
                            maskRepeat: 'no-repeat',
                        }}
                    >
                        {spans.length === 0 && draftTextOrig === '' ? (
                            <div lang="en" className={`mt-2 text-sm ${isDarkMode ? 'text-harmoni-muted' : 'text-slate-600'}`}>
                                Indonesian speech will appear here.
                            </div>
                        ) : (
                            <>
                                {(() => {
                                    const systemIdx = spans.findIndex(s => s.isSystemMessage);
                                    if (systemIdx === -1) {
                                        return (
                                            <div>
                                                {spans.map((span, index) => {
                                                    if (span.isLineBreak) {
                                                        if (index === 0 || spans[index - 1]?.isLineBreak) return null;
                                                        return <div key={`${span.id}-id`} className="h-4 sm:h-6 w-full shrink-0"></div>;
                                                    }
                                                    return <span key={`${span.id}-orig`} className="relative transition-colors">{span.orig}</span>;
                                                })}
                                                {draftTextOrig && <span className={`transition-opacity duration-200 ${isDarkMode ? 'text-slate-500' : 'text-slate-400'}`}>{draftTextOrig}</span>}
                                            </div>
                                        );
                                    }

                                    const oldSpans = spans.slice(0, systemIdx);
                                    const systemSpan = spans[systemIdx];
                                    const newSpans = spans.slice(systemIdx + 1);

                                    return (
                                        <>
                                            <div>
                                                {oldSpans.map((span, index) => {
                                                    if (span.isLineBreak) {
                                                        if (index === 0 || spans[index - 1]?.isLineBreak) return null;
                                                        return <div key={`${span.id}-id`} className="h-4 sm:h-6 w-full shrink-0"></div>;
                                                    }
                                                    return <span key={`${span.id}-orig`} className="relative transition-colors">{span.orig}</span>;
                                                })}
                                            </div>
                                            <div key={systemSpan.id} className="w-full flex items-center justify-center gap-2 sm:gap-4 mt-[3px] mb-3 opacity-90 select-none text-center">
                                                <div className="h-[1px] w-4 sm:w-8 bg-slate-200 dark:bg-slate-700/50"></div>
                                                <span className="text-[10px] sm:text-[11px] font-medium italic tracking-widest text-slate-500 dark:text-slate-400 whitespace-nowrap">{systemSpan.orig}</span>
                                                <div className="h-[1px] w-4 sm:w-8 bg-slate-200 dark:bg-slate-700/50"></div>
                                            </div>
                                            <div>
                                                {newSpans.map((span, index) => {
                                                    if (span.isLineBreak) {
                                                        // index is relative to newSpans here, but checking local index is usually fine for formatting
                                                        if (index === 0 || newSpans[index - 1]?.isLineBreak) return null;
                                                        return <div key={`${span.id}-id`} className="h-4 sm:h-6 w-full shrink-0"></div>;
                                                    }
                                                    return <span key={`${span.id}-orig`} className="relative transition-colors">{span.orig}</span>;
                                                })}
                                                {draftTextOrig && <span className={`transition-opacity duration-200 ${isDarkMode ? 'text-slate-500' : 'text-slate-400'}`}>{draftTextOrig}</span>}
                                            </div>
                                        </>
                                    );
                                })()}
                            </>
                        )}
                    </div>
                </div>
            </div>

            {/* Fixed Overlay Popover */}
            {(function renderPopover() {
                if (!visible || !activePopover || !popoverRect) return null;

                const rect = popoverRect;
                const { orig } = activePopover;
                // Auto-flip tracking: if we're near the bottom of the screen, flip above
                const spaceBelow = window.innerHeight - rect.bottom;
                const isBottomHalf = spaceBelow < 150 && rect.top > 150;

                // Exact screen dimension tracking for X clamping
                const centerX = rect.left + rect.width / 2;
                const popoverWidth = Math.min(window.innerWidth * 0.85, 320);

                let leftPos = centerX - popoverWidth / 2;
                const padding = 16;
                // Force the box to stay fully on-screen
                if (leftPos < padding) leftPos = padding;
                if (leftPos + popoverWidth > window.innerWidth - padding) leftPos = window.innerWidth - popoverWidth - padding;

                // Ensure triangle precisely targets the word center regardless of box clamp
                const pointerLeft = centerX - leftPos;

                return createPortal(
                    <div
                        key={activePopover.id}
                        id="translation-popover"
                        className={`fixed z-[100] p-3 text-sm rounded-lg shadow-2xl cursor-auto font-normal leading-snug ${isDarkMode ? 'bg-slate-100 text-slate-900' : 'bg-slate-800 text-white'}`}
                        style={{
                            width: popoverWidth,
                            left: leftPos,
                            ...(isBottomHalf ? {
                                bottom: window.innerHeight - rect.top + 8
                            } : {
                                top: rect.bottom + 8
                            })
                        }}
                        onClick={(e) => e.stopPropagation()}
                    >
                        <span className={`block font-semibold mb-1 text-[10px] uppercase tracking-wider ${isDarkMode ? 'text-slate-500' : 'text-slate-400'}`}>Original</span>
                        {orig}
                        <span
                            className={`absolute border-[6px] border-transparent ${isBottomHalf ? (isDarkMode ? 'top-full border-t-slate-100' : 'top-full border-t-slate-800') : (isDarkMode ? 'bottom-full border-b-slate-100' : 'bottom-full border-b-slate-800')}`}
                            style={{ left: Math.max(8, Math.min(pointerLeft - 6, popoverWidth - 20)) }}
                        ></span>
                    </div>,
                    document.body
                );
            })()}

        </section>
    );
}
