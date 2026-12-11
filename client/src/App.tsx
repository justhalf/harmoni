/**
 * App.tsx — GPBB Harmoni Client (Public Consumer)
 *
 * This is the public-facing listener app. Users enter a passphrase to connect
 * via WebSocket and receive real-time Indonesian→English translation.
 *
 * Key design decisions (see lessons.md):
 * - generateId fallback (Lesson #5): crypto.randomUUID() is unavailable in
 *   non-HTTPS contexts. Falls back to Math.random() concatenation.
 * - TTS ref pattern (Lesson #9): TTS settings are mirrored to a useRef to avoid
 *   including them in the WebSocket useEffect dependency array, which would
 *   cause reconnection on every TTS toggle/volume/voice change.
 * - Wake Lock (Lesson #10): Requested on mount AND on the first user tap. Mobile
 *   browsers require an explicit user gesture before granting wake locks.
 * - WebSocket code 1008 (Lesson #8): Close code 1008 (Policy Violation) suppresses
 *   auto-reconnect and returns the user to the passphrase prompt.
 * - <end> token handling (Lesson #7): Soniox's <end> tokens are converted to
 *   paragraph boundaries, preventing invisible clickable spans.
 */
import { useState, useEffect, useLayoutEffect, useRef, useCallback } from 'react';
import type { UIEvent } from 'react';
import CaptionStream from './components/CaptionStream';
import type { TextSpan } from './components/CaptionStream';
import DisplaySettings from './components/DisplaySettings';
import type { FontSize } from './components/DisplaySettings';
import { focusRing, HarmoniBrand, Icon, LanguagePair, StatusBadge } from './components/HarmoniUi';
import TokenPrompt from './components/TokenPrompt';

const STORAGE_KEY = 'harmoni-transcription-v1';
const EXPIRY_MS = 3 * 24 * 60 * 60 * 1000;
const LIVE_EDGE_THRESHOLD = 30;

const captionStatus = {
    connecting: { label: 'Connecting', title: 'Connecting to Harmoni', description: 'Captions will appear here once you’re connected.', tone: 'neutral' },
    standby: { label: 'On standby', title: 'Waiting for the service', description: 'English captions will appear here when the church team starts the broadcast.', tone: 'neutral' },
    starting: { label: 'Starting', title: 'Captions are starting', description: 'Stay on this page while the translation service connects.', tone: 'attention' },
    live: { label: 'Live', title: 'Waiting for the speaker', description: 'English captions will appear here as the service is spoken.', tone: 'live' },
    reconnecting: { label: 'Reconnecting', title: 'Reconnecting captions', description: 'Harmoni will resume captions when the connection returns.', tone: 'attention' },
    ended: { label: 'Service ended', title: 'The broadcast has ended', description: 'You can still read any captions received on this device.', tone: 'neutral' },
} as const;

type CaptionState = Exclude<keyof typeof captionStatus, 'connecting'>;

interface StreamToken {
    text: string;
    translation_status?: 'original' | 'translation' | 'none';
    is_final: boolean;
    start_ms?: number | null;
    end_ms?: number | null;
}

interface StreamPayload {
    type?: string;
    caption_state?: CaptionState;
    session_started_at?: number | null;
    caption_sequence?: number;
    discontinuity?: boolean;
    soniox_activated?: boolean;
    soniox_connected?: boolean;
    tokens?: StreamToken[];
}

interface CaptionTranscript {
    spans: TextSpan[];
    sessionStartedAt: number | null;
    captionSequence: number | null;
}

interface SavedTranscript extends CaptionTranscript {
    expiry: number;
    lastSaved: number;
}

const captionSizeClasses: Record<FontSize, string> = {
    small: 'text-lg sm:text-[1.375rem]',
    regular: 'text-[1.375rem] sm:text-[1.75rem]',
    large: 'text-[1.75rem] sm:text-4xl',
};

const originalSizeClasses: Record<FontSize, string> = {
    small: 'text-base sm:text-lg',
    regular: 'text-lg sm:text-[1.375rem]',
    large: 'text-[1.375rem] sm:text-[1.75rem]',
};

const buttonStyle = `flex min-h-11 flex-1 items-center justify-center gap-1.5 rounded-xl px-1.5 text-xs font-semibold text-muted-light transition-colors hover:bg-paper hover:text-ink aria-pressed:bg-gold/15 aria-pressed:text-gold-ink aria-expanded:bg-gold/15 aria-expanded:text-gold-ink dark:text-muted dark:hover:bg-surface-raised dark:hover:text-ivory dark:aria-pressed:text-gold dark:aria-expanded:text-gold sm:flex-none sm:gap-2 sm:px-3 sm:text-sm ${focusRing}`;

// FALLBACK ID GENERATOR (Lesson #5):
// crypto.randomUUID() is only available in secure contexts (HTTPS or localhost).
// When accessed via HTTP (e.g., ngrok tunnel, direct IP), the Crypto API is
// entirely unavailable. This fallback uses Math.random() concatenation instead.
const generateId = () => {
    if (typeof crypto !== 'undefined' && crypto.randomUUID) {
        return crypto.randomUUID();
    }
    return Math.random().toString(36).substring(2, 15) + Math.random().toString(36).substring(2, 15);
};

const captionBoundary = (): TextSpan => ({ id: generateId(), en: '', orig: '', isLineBreak: true });

function appendCaptions(previous: TextSpan[], incoming: TextSpan[]): TextSpan[] {
    const next = [...previous];
    for (const span of incoming) {
        const last = next[next.length - 1];
        if (!last || last.isLineBreak || last.isSystemMessage) {
            if (!span.isLineBreak) next.push(span);
        } else if (span.isLineBreak) {
            next.push(span);
        } else {
            next[next.length - 1] = {
                ...last,
                en: last.en + span.en,
                orig: last.orig + span.orig,
                start_ms: last.start_ms ?? span.start_ms,
                end_ms: span.end_ms ?? last.end_ms,
            };
        }
    }
    return next;
}

function parseCaptionTokens(tokens: StreamToken[]) {
    const spans: TextSpan[] = [];
    let draftOrig = '';
    let draftEn = '';
    let finalized: TextSpan | undefined;

    for (const token of tokens) {
        if (token.text === '<end>' || token.text === '<fin>') {
            if (token.is_final) {
                if (finalized) spans.push(finalized);
                finalized = undefined;
                spans.push(captionBoundary());
            }
            continue;
        }

        const isTranslation = token.translation_status === 'translation' || token.translation_status === 'none';
        const isOriginal = token.translation_status !== 'translation';
        if (!token.is_final) {
            if (isTranslation) draftEn += token.text;
            if (isOriginal) draftOrig += token.text;
            continue;
        }

        finalized ??= { id: generateId(), en: '', orig: '' };
        if (isTranslation) finalized.en += token.text;
        if (isOriginal) finalized.orig += token.text;
        if (token.start_ms != null) {
            finalized.start_ms = Math.min(finalized.start_ms ?? token.start_ms, token.start_ms);
        }
        if (token.end_ms != null) {
            finalized.end_ms = Math.max(finalized.end_ms ?? token.end_ms, token.end_ms);
        }
    }

    // WebSocket packet boundaries do not tell us where an utterance ends.
    if (finalized) spans.push(finalized);
    return { spans, draftOrig, draftEn };
}

function getCaptionSequence(value: unknown): number | null {
    return typeof value === 'number' && Number.isSafeInteger(value) && value >= 0 ? value : null;
}

function readSavedTranscript(): SavedTranscript | null {
    try {
        const saved = localStorage.getItem(STORAGE_KEY);
        if (!saved) return null;

        const transcript: SavedTranscript = JSON.parse(saved);
        if (Date.now() < transcript.expiry && Array.isArray(transcript.spans)) {
            return {
                ...transcript,
                spans: transcript.spans.filter(span => !span.isSystemMessage),
                sessionStartedAt: typeof transcript.sessionStartedAt === 'number' ? transcript.sessionStartedAt : null,
                captionSequence: getCaptionSequence(transcript.captionSequence),
            };
        }
        localStorage.removeItem(STORAGE_KEY);
    } catch {
        // The live stream is still available if browser storage is unavailable.
    }
    return null;
}

function restoreLegacyDivider(saved: SavedTranscript): CaptionTranscript {
    if (saved.captionSequence !== null || saved.spans.length === 0) return saved;
    const when = new Date(saved.lastSaved || Date.now());
    const date = when.toLocaleDateString('en-GB', { day: 'numeric', month: 'short', year: 'numeric' });
    const time = when.toLocaleTimeString('en-GB', { hour: '2-digit', minute: '2-digit' });
    const label = `Earlier captions saved ${date} at ${time}`;
    return {
        ...saved,
        spans: [...saved.spans, { id: generateId(), orig: label, en: label, isSystemMessage: true }],
    };
}

function keepEarlierCaptions(previous: TextSpan[], incoming: TextSpan[]) {
    if (incoming.every(span => span.isLineBreak)) return previous;
    const firstReplayTime = incoming.find(span => span.start_ms != null)?.start_ms;
    if (firstReplayTime == null) return [];

    // Older browser caches lack a sequence. Keep only the prefix known to be
    // earlier than the replay, so captions in the overlapping window aren't duplicated.
    const overlap = previous.findIndex(span => !span.isLineBreak && (
        span.isSystemMessage || span.end_ms == null || span.end_ms > firstReplayTime
    ));
    return overlap === -1 ? previous : previous.slice(0, overlap);
}

// --- HOOKS ---

// WAKE LOCK HOOK (Lesson #10):
// Keeps the screen on during live translation sessions. The Wake Lock API
// requires HTTPS and a user gesture. On non-HTTPS, it gracefully degrades.
// The hook also re-requests the lock when the tab becomes visible again,
// because browsers release wake locks when the tab is hidden.
function useWakeLock() {
    const lock = useRef<WakeLockSentinel | null>(null);
    const wanted = useRef(false);
    const requesting = useRef(false);

    const requestWakeLock = useCallback(async () => {
        wanted.current = true;
        if (!navigator.wakeLock || requesting.current || (lock.current && !lock.current.released)) return;
        requesting.current = true;
        try {
            const nextLock = await navigator.wakeLock.request('screen');
            if (wanted.current) {
                lock.current = nextLock;
            } else {
                await nextLock.release();
            }
        } catch {
            // The browser may require a fresh user interaction before granting a lock.
        } finally {
            requesting.current = false;
        }
    }, []);

    const releaseWakeLock = useCallback(() => {
        wanted.current = false;
        if (lock.current && !lock.current.released) void lock.current.release();
        lock.current = null;
    }, []);

    useEffect(() => {
        const handleVisibilityChange = () => {
            if (wanted.current && document.visibilityState === 'visible') void requestWakeLock();
        };
        document.addEventListener('visibilitychange', handleVisibilityChange);
        return () => {
            document.removeEventListener('visibilitychange', handleVisibilityChange);
            releaseWakeLock();
        };
    }, [requestWakeLock, releaseWakeLock]);

    return { requestWakeLock, releaseWakeLock };
}

// --- MAIN APP ---

export default function App() {
    const [sessionToken, setSessionToken] = useState<string | null>(null);
    const [connectionState, setConnectionState] = useState<'idle' | 'connecting' | 'connected' | 'error'>('idle');
    const [captionState, setCaptionState] = useState<CaptionState | null>(null);
    const [errorMsg, setErrorMsg] = useState('');
    const [isValidating, setIsValidating] = useState(false);
    const [hasConnectedOnce, setHasConnectedOnce] = useState(false);
    const serviceStartedAt = useRef<number | null>(null);
    const captionSequence = useRef<number | null>(null);
    const serviceWasActive = useRef(false);
    const serviceWasLive = useRef(false);

    const [draftTextOrig, setDraftTextOrig] = useState('');
    const [transcript, setTranscript] = useState<CaptionTranscript>({
        spans: [],
        sessionStartedAt: null,
        captionSequence: null,
    });
    const { spans } = transcript;
    const [draftTextEn, setDraftTextEn] = useState('');
    const [selectedSpanId, setSelectedSpanId] = useState<string | null>(null);
    const [followingLive, setFollowingLive] = useState(true);
    const [showMoreBelow, setShowMoreBelow] = useState(false);

    const [isDarkMode, setIsDarkMode] = useState(() => localStorage.getItem('theme') !== 'light');
    const [showOriginal, setShowOriginal] = useState(() => localStorage.getItem('showOriginal') === 'true');
    const [isDisplayMenuOpen, setIsDisplayMenuOpen] = useState(false);
    const [fontSize, setFontSize] = useState<FontSize>(() => {
        const saved = localStorage.getItem('fontSize');
        return saved === 'small' || saved === 'large' ? saved : 'regular';
    });

    useEffect(() => {
        document.documentElement.classList.toggle('dark', isDarkMode);
        localStorage.setItem('theme', isDarkMode ? 'dark' : 'light');
    }, [isDarkMode]);

    useEffect(() => {
        localStorage.setItem('fontSize', fontSize);
    }, [fontSize]);

    useEffect(() => {
        localStorage.setItem('showOriginal', String(showOriginal));
    }, [showOriginal]);

    // TTS Options
    const [isTtsEnabled, setIsTtsEnabled] = useState(false);
    const [ttsVolume, setTtsVolume] = useState(() => {
        const saved = Number(localStorage.getItem('ttsVolume') ?? '1');
        return Number.isFinite(saved) ? Math.min(1, Math.max(0, saved)) : 1;
    });
    const [selectedVoiceURI, setSelectedVoiceURI] = useState(() => {
        return localStorage.getItem('ttsVoice') || '';
    });
    const [voices, setVoices] = useState<SpeechSynthesisVoice[]>([]);

    useEffect(() => {
        localStorage.setItem('ttsVolume', ttsVolume.toString());
    }, [ttsVolume]);

    useEffect(() => {
        localStorage.setItem('ttsVoice', selectedVoiceURI);
    }, [selectedVoiceURI]);

    const speechAvailable = typeof window.speechSynthesis !== 'undefined' && typeof window.SpeechSynthesisUtterance !== 'undefined';

    useEffect(() => {
        if (!speechAvailable) return;
        const synth = window.speechSynthesis;
        const loadVoices = () => setVoices(synth.getVoices().filter(voice => voice.lang.toLowerCase().startsWith('en')));
        loadVoices();
        synth.addEventListener('voiceschanged', loadVoices);
        return () => synth.removeEventListener('voiceschanged', loadVoices);
    }, [speechAvailable]);

    // TTS REF PATTERN (Lesson #9):
    // These refs mirror the TTS state variables. The WebSocket onmessage handler
    // reads from the ref instead of the state closure, so changing TTS settings
    // does NOT trigger a WebSocket reconnection. The ref is synced via a separate
    // useEffect that is NOT in the WebSocket effect's dependency array.
    const ttsSettingsRef = useRef({
        enabled: isTtsEnabled,
        volume: ttsVolume,
        voiceURI: selectedVoiceURI,
        voices: voices
    });

    useEffect(() => {
        ttsSettingsRef.current = {
            enabled: isTtsEnabled,
            volume: ttsVolume,
            voiceURI: selectedVoiceURI,
            voices: voices
        };
    }, [isTtsEnabled, ttsVolume, selectedVoiceURI, voices]);

    const ttsBufferRef = useRef('');
    const currentSpeech = useRef<SpeechSynthesisUtterance | null>(null);
    const latestWaitingSpeech = useRef('');

    const stopReadingCaptions = useCallback(() => {
        ttsBufferRef.current = '';
        latestWaitingSpeech.current = '';
        currentSpeech.current = null;
        window.speechSynthesis?.cancel();
    }, []);

    useEffect(() => {
        if (!isTtsEnabled || !sessionToken) stopReadingCaptions();
    }, [isTtsEnabled, sessionToken, stopReadingCaptions]);

    const readLatestCaption = useCallback(function speakLatest(text: string) {
        const settings = ttsSettingsRef.current;
        if (!speechAvailable || !settings.enabled || !text) return;
        if (currentSpeech.current) {
            // Let the current sentence finish, but keep only the newest one waiting.
            latestWaitingSpeech.current = text;
            return;
        }

        const utterance = new SpeechSynthesisUtterance(text);
        utterance.lang = 'en';
        utterance.volume = settings.volume;
        const voice = settings.voices.find(item => item.voiceURI === settings.voiceURI);
        if (voice) utterance.voice = voice;

        const advance = () => {
            if (currentSpeech.current !== utterance) return;
            currentSpeech.current = null;
            const latest = latestWaitingSpeech.current;
            latestWaitingSpeech.current = '';
            speakLatest(latest);
        };
        utterance.onend = advance;
        utterance.onerror = advance;
        currentSpeech.current = utterance;
        window.speechSynthesis.speak(utterance);
    }, [speechAvailable]);

    const scrollRefEn = useRef<HTMLDivElement>(null);
    const scrollRefOrig = useRef<HTMLDivElement>(null);
    const settingsTriggerRef = useRef<HTMLButtonElement>(null);
    const toolsRef = useRef<HTMLDivElement>(null);
    const excerptTriggerRef = useRef<HTMLElement | null>(null);
    const [reconnectTrigger, setReconnectTrigger] = useState(0);

    const shouldAutoScrollRef = useRef(true);
    const scrollOffsets = useRef(new WeakMap<HTMLDivElement, number>());
    const scriptedOffsets = useRef(new WeakMap<HTMLDivElement, number>());

    const moveScroll = useCallback((panel: HTMLDivElement | null, top: number) => {
        if (!panel) return;
        const previous = panel.scrollTop;
        panel.scrollTop = top;
        scrollOffsets.current.set(panel, panel.scrollTop);
        if (panel.scrollTop !== previous) scriptedOffsets.current.set(panel, panel.scrollTop);
    }, []);

    const followLatest = useCallback(() => {
        shouldAutoScrollRef.current = true;
        setFollowingLive(true);
        setShowMoreBelow(false);
        for (const panel of [scrollRefEn.current, scrollRefOrig.current]) {
            if (panel) moveScroll(panel, panel.scrollHeight);
        }
    }, [moveScroll]);

    const handleScroll = (event: UIEvent<HTMLDivElement>) => {
        const panel = event.currentTarget;
        const previous = scrollOffsets.current.get(panel) ?? 0;
        const expected = scriptedOffsets.current.get(panel);
        const { scrollTop, scrollHeight, clientHeight } = panel;
        scrollOffsets.current.set(panel, scrollTop);
        scriptedOffsets.current.delete(panel);
        if (scrollTop === expected) return;

        const limit = scrollHeight - clientHeight;
        if (limit - scrollTop <= LIVE_EDGE_THRESHOLD) {
            if (!shouldAutoScrollRef.current && scrollTop > previous) followLatest();
            return;
        }
        if (scrollTop < previous) {
            shouldAutoScrollRef.current = false;
            setFollowingLive(false);
        }
        if (!shouldAutoScrollRef.current && limit > 0) {
            const other = panel === scrollRefEn.current ? scrollRefOrig.current : scrollRefEn.current;
            if (other) moveScroll(other, (scrollTop / limit) * (other.scrollHeight - other.clientHeight));
        }
    };

    useLayoutEffect(() => {
        if (shouldAutoScrollRef.current) followLatest();
    }, [spans, draftTextEn, draftTextOrig, fontSize, showOriginal, followLatest]);

    useEffect(() => {
        const resize = () => {
            if (shouldAutoScrollRef.current) followLatest();
        };
        window.addEventListener('resize', resize);
        return () => window.removeEventListener('resize', resize);
    }, [followLatest]);

    const closeSettings = useCallback(() => {
        setIsDisplayMenuOpen(false);
        settingsTriggerRef.current?.focus();
    }, []);

    const closeExcerpt = useCallback(() => {
        setSelectedSpanId(null);
        excerptTriggerRef.current?.focus({ preventScroll: true });
    }, []);

    useEffect(() => {
        if (!isDisplayMenuOpen && !selectedSpanId) return;
        const handleKey = (event: KeyboardEvent) => {
            if (event.key !== 'Escape') return;
            if (isDisplayMenuOpen) closeSettings();
            else closeExcerpt();
        };
        const handlePointer = (event: PointerEvent) => {
            if (isDisplayMenuOpen && event.target instanceof Node && !toolsRef.current?.contains(event.target)) {
                setIsDisplayMenuOpen(false);
            }
        };
        document.addEventListener('keydown', handleKey);
        document.addEventListener('pointerdown', handlePointer);
        return () => {
            document.removeEventListener('keydown', handleKey);
            document.removeEventListener('pointerdown', handlePointer);
        };
    }, [isDisplayMenuOpen, selectedSpanId, closeSettings, closeExcerpt]);

    const hasLoadedFromStorageRef = useRef(false);

    // Save to localStorage on change
    useEffect(() => {
        if (spans.length === 0) return;
        // Don't save if it's only the system message
        const realSpans = spans.filter(s => !s.isSystemMessage);
        if (realSpans.length === 0) return;

        const data = {
            expiry: Date.now() + EXPIRY_MS,
            lastSaved: Date.now(),
            sessionStartedAt: transcript.sessionStartedAt,
            captionSequence: transcript.captionSequence,
            spans: realSpans
        };
        try {
            localStorage.setItem(STORAGE_KEY, JSON.stringify(data));
        } catch {
            // Captions remain available on screen if local storage is full.
        }
    }, [spans, transcript.sessionStartedAt, transcript.captionSequence]);
    const { requestWakeLock, releaseWakeLock } = useWakeLock();

    useEffect(() => {
        if (!sessionToken) return;

        // Try to grab wake lock when session starts (may require a user click first on some mobile browsers)
        requestWakeLock();

        setConnectionState('connecting');
        const wsHost = window.location.protocol === 'https:' ? 'wss:' : 'ws:';
        const wsUrl = `${wsHost}//${window.location.host}/ws/listen`;
        const ws = new WebSocket(wsUrl);
        const saved = hasLoadedFromStorageRef.current ? null : readSavedTranscript();
        let reconnectTimeout: number | undefined;
        let socketConfirmed = false;
        let receivedHistory = false;

        ws.onopen = () => {
            ws.send(JSON.stringify({
                token: sessionToken,
                is_admin: false,
                caption_history: true,
                caption_history_session: saved?.sessionStartedAt ?? serviceStartedAt.current,
                caption_history_after: saved?.captionSequence ?? captionSequence.current,
            }));
        };

        ws.onmessage = (event) => {

            try {
                const payload: StreamPayload = JSON.parse(event.data);
                const sequence = getCaptionSequence(payload.caption_sequence);

                // Handle server-push status updates
                if (payload.type === 'status') {
                    const activated = payload.soniox_activated === true;
                    const connected = payload.soniox_connected === true;
                    const nextService = payload.session_started_at;
                    if (!hasLoadedFromStorageRef.current) {
                        hasLoadedFromStorageRef.current = true;
                        if (saved && (nextService === undefined || (nextService !== null && saved.sessionStartedAt === nextService))) {
                            serviceStartedAt.current = saved.sessionStartedAt;
                            captionSequence.current = saved.captionSequence;
                            setTranscript(restoreLegacyDivider(saved));
                        }
                    }
                    if (nextService !== undefined && nextService !== serviceStartedAt.current) {
                        captionSequence.current = null;
                        setTranscript({ spans: [], sessionStartedAt: nextService, captionSequence: null });
                        setSelectedSpanId(null);
                        localStorage.removeItem(STORAGE_KEY);
                        serviceStartedAt.current = nextService;
                        serviceWasActive.current = false;
                        serviceWasLive.current = false;
                        stopReadingCaptions();
                        followLatest();
                    }

                    let nextState: CaptionState;
                    switch (payload.caption_state) {
                        case 'standby':
                        case 'starting':
                        case 'live':
                        case 'reconnecting':
                        case 'ended':
                            nextState = payload.caption_state;
                            break;
                        default:
                            // Older servers send only the two connection flags.
                            if (!activated) nextState = serviceWasActive.current ? 'ended' : 'standby';
                            else if (connected) nextState = 'live';
                            else nextState = serviceWasLive.current ? 'reconnecting' : 'starting';
                    }

                    serviceWasActive.current = activated;
                    if (nextState === 'live') serviceWasLive.current = true;
                    const advancesCursor = sequence !== null && (captionSequence.current === null || sequence > captionSequence.current);
                    const closesLegacyCaption = sequence === null && captionSequence.current === null
                        && nextState === 'reconnecting' && serviceWasLive.current;
                    if (advancesCursor || closesLegacyCaption) {
                        if (advancesCursor) captionSequence.current = sequence;
                        setTranscript(previous => ({
                            ...previous,
                            spans: nextState === 'ended' || nextState === 'reconnecting'
                                ? appendCaptions(previous.spans, [captionBoundary()])
                                : previous.spans,
                            captionSequence: advancesCursor ? sequence : previous.captionSequence,
                        }));
                    }
                    if (!activated) serviceWasLive.current = false;
                    if (nextState !== 'live') {
                        if (nextState === 'ended' && advancesCursor) readLatestCaption(ttsBufferRef.current.trim());
                        setDraftTextEn('');
                        setDraftTextOrig('');
                        ttsBufferRef.current = '';
                        if (nextState === 'reconnecting') stopReadingCaptions();
                    }
                    socketConfirmed = true;
                    setConnectionState('connected');
                    setErrorMsg('');
                    setHasConnectedOnce(true);
                    setCaptionState(nextState);
                    return;
                }

                if (!socketConfirmed || !Array.isArray(payload.tokens)) return;

                if (payload.type === 'caption_history') {
                    if (receivedHistory || sequence === null || payload.session_started_at !== serviceStartedAt.current) return;
                    const previousSequence = captionSequence.current;
                    receivedHistory = true;
                    captionSequence.current = sequence;

                    // History is visual only. Reading it aloud would delay the live speech.
                    const history = parseCaptionTokens(payload.tokens.filter(token => token.is_final)).spans;
                    setTranscript(previous => {
                        const fullReplay = previousSequence === null || sequence < previousSequence;
                        const earlier = fullReplay ? keepEarlierCaptions(previous.spans, history) : previous.spans;
                        const additions = fullReplay || payload.discontinuity
                            ? [captionBoundary(), ...history]
                            : history;
                        return {
                            ...previous,
                            captionSequence: sequence,
                            spans: additions.length ? appendCaptions(earlier, additions) : earlier,
                        };
                    });
                    if (history.length > 0 && !shouldAutoScrollRef.current) setShowMoreBelow(true);
                    return;
                }

                if (sequence !== null && captionSequence.current !== null && sequence <= captionSequence.current) return;
                const captions = parseCaptionTokens(payload.tokens);
                if (ttsSettingsRef.current.enabled && speechAvailable) {
                    for (const span of captions.spans) {
                        if (span.isLineBreak) {
                            readLatestCaption(ttsBufferRef.current.trim());
                            ttsBufferRef.current = '';
                        } else {
                            ttsBufferRef.current += span.en;
                        }
                    }
                }
                if (sequence !== null) captionSequence.current = sequence;
                if (captions.spans.length > 0 || sequence !== null) {
                    setTranscript(previous => ({
                        ...previous,
                        spans: captions.spans.length > 0 ? appendCaptions(previous.spans, captions.spans) : previous.spans,
                        captionSequence: sequence ?? previous.captionSequence,
                    }));
                }
                setDraftTextEn(captions.draftEn);
                setDraftTextOrig(captions.draftOrig);

                if (shouldAutoScrollRef.current) {
                    setShowMoreBelow(false);
                } else if (captions.draftEn || captions.draftOrig || captions.spans.length > 0) {
                    setShowMoreBelow(true);
                }
            } catch (err) {
                console.error("Failed to parse token payload", err);
            }
        };

        // RECONNECT SUPPRESSION (Lesson #8):
        // Code 1008 = Policy Violation (token revoked by admin). Clear the session
        // and return to the passphrase prompt WITHOUT auto-reconnecting. Any other
        // close code triggers a 3-second reconnect attempt.
        ws.onclose = (event) => {
            setConnectionState('error');
            setCaptionState(null);
            setDraftTextEn('');
            setDraftTextOrig('');
            stopReadingCaptions();
            if (serviceWasLive.current && captionSequence.current === null) {
                setTranscript(previous => ({
                    ...previous,
                    spans: appendCaptions(previous.spans, [captionBoundary()]),
                }));
            }
            if (event.code === 1008) {
                setSelectedSpanId(null);
                setIsTtsEnabled(false);
                setIsDisplayMenuOpen(false);
                setHasConnectedOnce(false);
                followLatest();
                setErrorMsg('This passphrase changed. Ask the church team for the current one.');
                setSessionToken(null);
            } else {
                // Auto-reconnect for unexpected disconnections
                reconnectTimeout = window.setTimeout(() => {
                    setReconnectTrigger(prev => prev + 1);
                }, 3000);
            }
        };

        ws.onerror = (error) => {
            console.error("WebSocket Error:", error);
        };

        return () => {
            ws.onclose = null;
            ws.onerror = null;
            ws.onopen = null;
            ws.onmessage = null;
            ws.close();
            window.clearTimeout(reconnectTimeout);
            releaseWakeLock();
            stopReadingCaptions();
        };
    }, [sessionToken, reconnectTrigger, requestWakeLock, releaseWakeLock, followLatest, stopReadingCaptions, readLatestCaption, speechAvailable]);

    // Pre-validate token via HTTP before attempting WebSocket connection
    const validateToken = async (token: string) => {
        void requestWakeLock();
        setIsValidating(true);
        setErrorMsg('');
        try {
            const res = await fetch('/api/verify-token', {
                method: 'POST',
                headers: { 'Content-Type': 'application/json' },
                body: JSON.stringify({ token })
            });
            if (!res.ok) throw new Error("Server unreachable");

            const data = await res.json();
            if (data.valid) {
                setSessionToken(token);
            } else {
                releaseWakeLock();
                setErrorMsg('Invalid passphrase. Check it and try again.');
            }
        } catch (err) {
            releaseWakeLock();
            setErrorMsg('Could not verify the passphrase. Try again in a moment.');
            console.error(err);
        } finally {
            setIsValidating(false);
        }
    };

    // Render the token gate if unauthenticated
    if (!sessionToken) {
        return <TokenPrompt onTokenSubmit={validateToken} error={errorMsg} isLoading={isValidating} />;
    }

    const activeState = connectionState === 'connected' && captionState
        ? captionState
        : connectionState === 'error' || hasConnectedOnce ? 'reconnecting' : 'connecting';
    const status = captionStatus[activeState];
    const visibleSpans = hasConnectedOnce ? spans : [];
    const selectedSpan = visibleSpans.find(span => span.id === selectedSpanId);

    return (
        <main
            className="flex h-dvh min-w-0 flex-col bg-paper pb-[max(.65rem,env(safe-area-inset-bottom))] pl-[max(.75rem,env(safe-area-inset-left))] pr-[max(.75rem,env(safe-area-inset-right))] pt-[max(.65rem,env(safe-area-inset-top))] text-ink dark:bg-navy dark:bg-[radial-gradient(ellipse_at_30%_0%,#1e3043_0%,transparent_55%)] dark:text-ivory sm:pb-[max(1.5rem,env(safe-area-inset-bottom))] sm:pl-[max(1.5rem,env(safe-area-inset-left))] sm:pr-[max(1.5rem,env(safe-area-inset-right))] sm:pt-[max(1.5rem,env(safe-area-inset-top))]"
            onClick={() => void requestWakeLock()}
        >
            <div className="mx-auto flex min-h-0 w-full max-w-6xl flex-1 flex-col gap-3 sm:gap-5">
                <header className="flex min-w-0 shrink-0 items-center justify-between gap-3 px-1 sm:px-0">
                    <HarmoniBrand />
                    <StatusBadge tone={status.tone}>{status.label}</StatusBadge>
                </header>

                <div className={`grid min-h-0 flex-1 gap-2 sm:gap-4 ${showOriginal ? 'grid-rows-[minmax(0,3fr)_minmax(0,2fr)] md:grid-cols-[minmax(0,7fr)_minmax(0,4fr)] md:grid-rows-1' : 'grid-cols-1'}`}>
                    <section aria-labelledby="english-captions" className="relative flex min-h-0 min-w-0 flex-col rounded-2xl border border-line-light bg-paper-raised shadow-sm dark:border-line dark:bg-surface sm:rounded-3xl">
                        <header className="flex min-w-0 shrink-0 flex-wrap items-center justify-between gap-x-4 gap-y-1 border-b border-line-light px-4 py-3 dark:border-line sm:px-7 sm:py-4">
                            <div className="flex min-w-0 items-center gap-2">
                                <Icon name="captions" className="size-5 shrink-0 text-gold-ink dark:text-gold" />
                                <h1 id="english-captions" className="text-base font-semibold tracking-tight sm:text-lg">English captions</h1>
                            </div>
                            <LanguagePair className="text-xs text-muted-light dark:text-muted" />
                        </header>
                        <div ref={scrollRefEn} onScroll={handleScroll} role="region" aria-label="English caption transcript" tabIndex={0} className={`min-h-0 flex-1 overflow-y-auto overscroll-contain rounded-b-2xl sm:rounded-b-3xl ${focusRing}`}>
                            <CaptionStream
                                language="en"
                                spans={visibleSpans}
                                draft={draftTextEn}
                                emptyTitle={status.title}
                                emptyDescription={status.description}
                                sizeClass={captionSizeClasses[fontSize]}
                                selectedId={selectedSpan?.id}
                                onSelect={(span, trigger) => {
                                    excerptTriggerRef.current = trigger;
                                    setIsDisplayMenuOpen(false);
                                    setSelectedSpanId(current => current === span.id ? null : span.id);
                                }}
                            />
                        </div>
                        {!followingLive && (
                            <button
                                type="button"
                                onClick={() => {
                                    scrollRefEn.current?.focus({ preventScroll: true });
                                    followLatest();
                                }}
                                className={`absolute bottom-3 right-3 z-10 flex min-h-11 items-center gap-2 rounded-full border border-gold/40 bg-gold px-4 py-2 text-xs font-bold text-navy shadow-lg hover:bg-[#f2ce8b] sm:bottom-5 sm:right-5 ${focusRing}`}
                            >
                                <Icon name="arrowDown" className="size-4" />
                                {showMoreBelow && <span className="hidden sm:inline">New captions ·</span>}
                                Jump to live
                            </button>
                        )}
                    </section>

                    {showOriginal && (
                        <section aria-labelledby="original-captions" className="flex min-h-0 min-w-0 flex-col rounded-2xl border border-line-light bg-paper-raised dark:border-line dark:bg-surface sm:rounded-3xl">
                            <header className="flex shrink-0 items-center gap-2 border-b border-line-light px-4 py-3 dark:border-line sm:px-6 sm:py-4">
                                <Icon name="original" className="size-5 shrink-0 text-gold-ink dark:text-gold" />
                                <h2 id="original-captions" className="text-sm font-semibold sm:text-base">Original Indonesian</h2>
                            </header>
                            <div ref={scrollRefOrig} onScroll={handleScroll} role="region" aria-label="Original Indonesian transcript" tabIndex={0} className={`min-h-0 flex-1 overflow-y-auto overscroll-contain rounded-b-2xl sm:rounded-b-3xl ${focusRing}`}>
                                <CaptionStream language="id" spans={visibleSpans} draft={draftTextOrig} emptyTitle="Indonesian speech will appear here" sizeClass={originalSizeClasses[fontSize]} />
                            </div>
                        </section>
                    )}
                </div>

                <footer ref={toolsRef} className="relative z-20 flex shrink-0 items-center gap-1.5 rounded-xl border border-line-light bg-paper-raised p-1 dark:border-line dark:bg-surface sm:gap-2 sm:rounded-2xl sm:p-1.5">
                    <div className="hidden min-w-0 flex-1 pl-3 text-xs leading-relaxed text-muted-light dark:text-muted lg:block">
                        {activeState === 'reconnecting' ? status.description : 'Select a caption to see its Indonesian phrase when available.'}
                    </div>
                    {speechAvailable && (
                        <button
                            type="button"
                            aria-pressed={isTtsEnabled}
                            className={buttonStyle}
                            onClick={() => {
                                ttsBufferRef.current = '';
                                setIsTtsEnabled(current => !current);
                            }}
                        >
                            <Icon name="headphones" className="size-[1.125rem] shrink-0" />
                            Listen
                        </button>
                    )}
                    <button type="button" aria-pressed={showOriginal} className={buttonStyle} onClick={() => setShowOriginal(current => !current)}>
                        <Icon name="original" className="size-[1.125rem] shrink-0" />
                        Original
                    </button>
                    <button
                        ref={settingsTriggerRef}
                        type="button"
                        aria-expanded={isDisplayMenuOpen}
                        aria-controls={isDisplayMenuOpen ? 'caption-settings' : undefined}
                        className={buttonStyle}
                        onClick={() => {
                            setSelectedSpanId(null);
                            setIsDisplayMenuOpen(current => !current);
                        }}
                    >
                        <Icon name="display" className="size-[1.125rem] shrink-0" />
                        Display
                    </button>

                    {isDisplayMenuOpen && (
                        <DisplaySettings
                            fontSize={fontSize}
                            onFontSizeChange={setFontSize}
                            isDarkMode={isDarkMode}
                            onThemeChange={setIsDarkMode}
                            speechAvailable={speechAvailable}
                            ttsVolume={ttsVolume}
                            onVolumeChange={setTtsVolume}
                            voices={voices}
                            selectedVoiceURI={voices.some(voice => voice.voiceURI === selectedVoiceURI) ? selectedVoiceURI : ''}
                            onVoiceChange={setSelectedVoiceURI}
                            onClose={closeSettings}
                        />
                    )}

                    {selectedSpan && (
                        <aside id="indonesian-excerpt" aria-labelledby="excerpt-heading" className="absolute bottom-full left-0 right-0 z-10 mb-2 mx-auto max-h-[45dvh] max-w-lg overflow-y-auto rounded-2xl border border-gold/40 bg-paper-raised p-4 shadow-xl shadow-navy/15 dark:bg-surface-raised dark:shadow-black/30">
                            <div className="mb-2 flex items-center justify-between gap-2">
                                <h2 id="excerpt-heading" className="text-sm font-semibold text-gold-ink dark:text-gold">Original Indonesian</h2>
                                <button type="button" aria-label="Close Indonesian phrase" onClick={closeExcerpt} className={`grid size-10 shrink-0 place-items-center rounded-lg hover:bg-gold/10 ${focusRing}`}>
                                    <Icon name="close" className="size-5" />
                                </button>
                            </div>
                            <p lang="id" className="break-words text-lg leading-relaxed">{selectedSpan.orig}</p>
                        </aside>
                    )}
                </footer>
            </div>
        </main>
    );
}
