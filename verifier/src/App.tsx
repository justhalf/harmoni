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
 *   isLineBreak spacer divs instead of \n text, preventing invisible clickable spans.
 */
import { useState, useEffect, useLayoutEffect, useRef, useCallback, useId } from 'react';
import TokenPrompt from './components/TokenPrompt';

interface CaptionToken {
    text: string;
    is_final?: boolean;
    translation_status?: 'original' | 'translation' | 'none';
    start_ms?: number | null;
    end_ms?: number | null;
}

interface TextSpan {
    id: string;
    en: string;
    orig: string;
    start_ms?: number;
    end_ms?: number;
    isLineBreak?: boolean;
    isSystemMessage?: boolean;
}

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

// --- HOOKS ---

// WAKE LOCK HOOK (Lesson #10):
// Keeps the screen on during live translation sessions. The Wake Lock API
// requires HTTPS and a user gesture. On non-HTTPS, it gracefully degrades.
// The hook also re-requests the lock when the tab becomes visible again,
// because browsers release wake locks when the tab is hidden.
function useWakeLock() {
    const wakeLockRef = useRef<any>(null);

    const requestWakeLock = useCallback(async () => {
        if ('wakeLock' in navigator) {
            try {
                wakeLockRef.current = await (navigator as any).wakeLock.request('screen');
            } catch (err: any) {
                console.log(`${err.name}, ${err.message}`);
            }
        }
    }, []);

    const releaseWakeLock = useCallback(async () => {
        if (wakeLockRef.current !== null) {
            await wakeLockRef.current.release();
            wakeLockRef.current = null;
        }
    }, []);

    // Re-request wake lock if tab becomes visible again
    useEffect(() => {
        const handleVisibilityChange = async () => {
            if (wakeLockRef.current !== null && document.visibilityState === 'visible') {
                await requestWakeLock();
            }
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

type FontSize = 'small' | 'regular' | 'large';

type CaptionState = 'standby' | 'starting' | 'live' | 'reconnecting' | 'ended';
type DisplayStatus = CaptionState | 'connecting' | 'offline';

const LIVE_EDGE_THRESHOLD = 24;

interface StreamStatusMessage {
    caption_state?: CaptionState;
    session_started_at?: number | null;
    soniox_activated?: boolean;
    soniox_connected?: boolean;
    soniox_active?: boolean;
}

const statusLabels: Record<DisplayStatus, { label: string; description: string; color: string }> = {
    connecting: { label: 'Connecting…', description: 'Connecting to Harmoni.', color: 'text-yellow-500' },
    standby: { label: 'Stand By', description: 'Waiting for the operator to start translation.', color: 'text-yellow-500' },
    starting: { label: 'Starting', description: 'The operator has started translation. Captions will appear shortly.', color: 'text-yellow-500' },
    live: { label: 'Live', description: 'Translation streaming is live.', color: 'text-emerald-500' },
    reconnecting: { label: 'Reconnecting', description: 'Harmoni is restoring the caption stream.', color: 'text-yellow-500' },
    ended: { label: 'Ended', description: 'Translation has ended. You can still review the captions.', color: 'text-gray-500 dark:text-gray-400' },
    offline: { label: 'Offline', description: 'Harmoni is unreachable. A reconnect is scheduled.', color: 'text-red-500' },
};

function readCaptionState(payload: StreamStatusMessage): CaptionState {
    if (payload.caption_state && Object.prototype.hasOwnProperty.call(statusLabels, payload.caption_state)) {
        return payload.caption_state;
    }
    if (payload.soniox_activated === undefined) return payload.soniox_active ? 'live' : 'standby';
    if (!payload.soniox_activated) return 'standby';
    return payload.soniox_connected ? 'live' : 'starting';
}

export default function App() {
    const [sessionToken, setSessionToken] = useState<string | null>(null);
    const [connectionState, setConnectionState] = useState<'idle' | 'connecting' | 'connected' | 'error'>('idle');
    const [errorMsg, setErrorMsg] = useState('');
    const [isValidating, setIsValidating] = useState(false);
    const [hasConnectedOnce, setHasConnectedOnce] = useState(false);
    const [captionState, setCaptionState] = useState<CaptionState>('standby');
    const [isStatusExplanationOpen, setIsStatusExplanationOpen] = useState(false);
    const statusExplanationId = useId();
    const statusDisclosureRef = useRef<HTMLDivElement>(null);
    const sessionStartedAtRef = useRef<number | null>(null);

    let displayStatus: DisplayStatus = captionState;
    if (connectionState !== 'connected') {
        if (hasConnectedOnce) displayStatus = 'reconnecting';
        else displayStatus = connectionState === 'error' ? 'offline' : 'connecting';
    }
    const status = statusLabels[displayStatus];

    // Desktop left panel Original stream
    const [draftTextOrig, setDraftTextOrig] = useState('');

    // Dynamic Popover English stream
    const [spans, setSpans] = useState<TextSpan[]>([]);
    const [draftTextEn, setDraftTextEn] = useState('');
    const [activePopover, setActivePopover] = useState<{ id: string; orig: string; } | null>(null);
    const [popoverRect, setPopoverRect] = useState<DOMRect | null>(null);
    const [topAlpha, setTopAlpha] = useState(1);
    const [showMoreBelow, setShowMoreBelow] = useState(false);

    const STORAGE_KEY = 'harmoni-transcription-v1';
    const EXPIRY_MS = 3 * 24 * 60 * 60 * 1000; // 3 days

    // Dark Mode Global State
    const [isDarkMode, setIsDarkMode] = useState(() => {
        // Hydrate from localStorage or default to system preference
        const saved = localStorage.getItem('theme');
        if (saved) return saved === 'dark';
        return window.matchMedia('(prefers-color-scheme: dark)').matches;
    });

    useEffect(() => {
        if (isDarkMode) {
            document.documentElement.classList.add('dark');
            localStorage.setItem('theme', 'dark');
        } else {
            document.documentElement.classList.remove('dark');
            localStorage.setItem('theme', 'light');
        }
    }, [isDarkMode]);

    // Display Settings Menu State
    const [isDisplayMenuOpen, setIsDisplayMenuOpen] = useState(false);
    const [fontSize, setFontSize] = useState<FontSize>(() => {
        return (localStorage.getItem('fontSize') as FontSize) || 'regular';
    });

    useEffect(() => {
        localStorage.setItem('fontSize', fontSize);
    }, [fontSize]);

    const getFontSizeClass = () => {
        switch (fontSize) {
            case 'small': return 'text-base sm:text-lg';   // 80% regular
            case 'large': return 'text-2xl sm:text-3xl';  // 125% regular
            default: return 'text-xl sm:text-2xl';        // 100% regular
        }
    };

    // TTS Options
    const [isTtsEnabled, setIsTtsEnabled] = useState(false);
    const [ttsVolume, setTtsVolume] = useState(() => {
        return parseFloat(localStorage.getItem('ttsVolume') || '1.0');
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

    useEffect(() => {
        const loadVoices = () => {
            const availableVoices = window.speechSynthesis.getVoices();
            setVoices(availableVoices);
            if (availableVoices.length > 0 && !selectedVoiceURI) {
                // Default to an English voice if available, otherwise first voice
                const defaultVoice = availableVoices.find(v => v.lang.startsWith('en')) || availableVoices[0];
                setSelectedVoiceURI(defaultVoice.voiceURI);
            }
        };

        loadVoices();
        if (window.speechSynthesis.onvoiceschanged !== undefined) {
            window.speechSynthesis.onvoiceschanged = loadVoices;
        }
    }, [selectedVoiceURI]);

    useEffect(() => {
        if (!isTtsEnabled) {
            window.speechSynthesis.cancel();
        }
    }, [isTtsEnabled]);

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

    const openUtteranceRef = useRef<TextSpan | null>(null);

    const wsRef = useRef<WebSocket | null>(null);
    const scrollRefEn = useRef<HTMLDivElement>(null);
    const scrollRefOrig = useRef<HTMLDivElement>(null);

    const [reconnectTrigger, setReconnectTrigger] = useState(0);
    const reconnectTimeoutRef = useRef<number | null>(null);

    const followLiveRef = useRef(true);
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
        followLiveRef.current = true;
        setShowMoreBelow(false);
        for (const panel of [scrollRefEn.current, scrollRefOrig.current]) {
            if (panel) moveScroll(panel, panel.scrollHeight);
        }
    }, [moveScroll]);

    const updatePopoverPosition = () => {
        if (!activePopover) return;
        const el = document.getElementById(`span-${activePopover.id}`);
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

    const handleScroll = (e: React.UIEvent<HTMLDivElement>) => {
        const target = e.currentTarget;
        const isEn = target === scrollRefEn.current;
        const previous = scrollOffsets.current.get(target) ?? 0;
        const expected = scriptedOffsets.current.get(target);
        const { scrollTop, scrollHeight, clientHeight } = target;
        scrollOffsets.current.set(target, scrollTop);
        scriptedOffsets.current.delete(target);

        // Calculate the fade even when the movement was caused by live following.
        if (isEn) {
            const contentH = target.firstElementChild?.clientHeight || 0;
            const fullness = clientHeight > 0 ? Math.min(1, contentH / clientHeight) : 0;
            setTopAlpha(1.0 - (0.7 * fullness));
        }

        if (scrollTop === expected) {
            updatePopoverPosition();
            return;
        }

        if (activePopover) {
            setActivePopover(null);
            setPopoverRect(null);
        }

        const limit = scrollHeight - clientHeight;
        if (limit - scrollTop <= LIVE_EDGE_THRESHOLD) {
            if (!followLiveRef.current && scrollTop > previous) followLatest();
            return;
        }
        if (scrollTop < previous) followLiveRef.current = false;

        if (!followLiveRef.current && limit > 0) {
            const other = isEn ? scrollRefOrig.current : scrollRefEn.current;
            if (other) moveScroll(other, (scrollTop / limit) * (other.scrollHeight - other.clientHeight));
        }
    };

    useLayoutEffect(() => {
        if (followLiveRef.current) followLatest();
    }, [sessionToken, spans, draftTextEn, draftTextOrig, fontSize, followLatest]);

    // Tap outside to dismiss
    useEffect(() => {
        const handleClickOutside = (e: MouseEvent) => {
            if (!activePopover) return;
            const target = e.target as HTMLElement;
            // Never dismiss if clicking inside the popover itself
            const isClickInPopover = target.closest('#translation-popover');

            // Allow dismissal when clicking the English box, UNLESS specifically clicking a span
            const isClickOnSpan = target.closest('span[id^="span-"]');
            const isClickInEnBox = scrollRefEn.current?.contains(target);

            if (!isClickInPopover && (!isClickInEnBox || !isClickOnSpan)) {
                setActivePopover(null);
                setPopoverRect(null);
            }
        };
        // Use mousedown instead of click to trigger before simulated/child bubbling
        document.addEventListener('mousedown', handleClickOutside);
        return () => document.removeEventListener('mousedown', handleClickOutside);
    }, [activePopover]);

    useEffect(() => {
        const handleResize = () => {
            if (followLiveRef.current) followLatest();
            updatePopoverPosition();
        };
        window.addEventListener('resize', handleResize);
        return () => window.removeEventListener('resize', handleResize);
    }, [activePopover, followLatest]);

    const hasLoadedFromStorageRef = useRef(false);

    // Initial load from localStorage
    useEffect(() => {
        if (!sessionToken) return; // Do not load into state while on login screen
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
    }, [sessionToken]);

    // Save to localStorage on change
    useEffect(() => {
        if (spans.length === 0) return;
        // Don't save if it's only the system message
        const realSpans = spans.filter(s => !s.isSystemMessage);
        if (realSpans.length === 0) return;

        const data = {
            expiry: Date.now() + EXPIRY_MS,
            lastSaved: Date.now(),
            spans: realSpans
        };
        localStorage.setItem(STORAGE_KEY, JSON.stringify(data));
    }, [spans]);



    const { requestWakeLock, releaseWakeLock } = useWakeLock();

    useEffect(() => {
        if (!sessionToken) return;

        // Try to grab wake lock when session starts (may require a user click first on some mobile browsers)
        requestWakeLock();

        setConnectionState('connecting');
        const wsHost = window.location.protocol === 'https:' ? 'wss:' : 'ws:';
        const wsUrl = `${wsHost}//${window.location.host}/ws/listen`;
        const ws = new WebSocket(wsUrl);
        wsRef.current = ws;

        ws.onopen = () => {
            ws.send(JSON.stringify({ token: sessionToken, is_admin: false }));
        };

        const clearPendingCaptions = () => {
            openUtteranceRef.current = null;
            ttsBufferRef.current = '';
            setDraftTextOrig('');
            setDraftTextEn('');
        };

        ws.onmessage = (event) => {
            try {
                const payload = JSON.parse(event.data);

                // Handle server-push status updates
                if (payload.type === 'status') {
                    const statusMessage: StreamStatusMessage = payload;
                    const nextCaptionState = readCaptionState(statusMessage);
                    const nextStartedAt = statusMessage.session_started_at;

                    if (typeof nextStartedAt === 'number' && nextStartedAt !== sessionStartedAtRef.current) {
                        if (sessionStartedAtRef.current !== null) {
                            clearPendingCaptions();
                            const boundary: TextSpan = { id: generateId(), en: '', orig: '', isLineBreak: true };
                            setSpans(prev => {
                                const last = prev[prev.length - 1];
                                if (!last || last.isLineBreak || last.isSystemMessage) return prev;
                                return [...prev, boundary];
                            });
                        }
                        sessionStartedAtRef.current = nextStartedAt;
                    }

                    if (nextCaptionState !== 'live') clearPendingCaptions();
                    setCaptionState(nextCaptionState);
                    setConnectionState('connected');
                    setHasConnectedOnce(true);
                    setErrorMsg('');
                    return;
                }

                if (!Array.isArray(payload.tokens)) return;
                const tokens: CaptionToken[] = payload.tokens;
                const incomingSpans: TextSpan[] = [];
                let draftOrig = '';
                let draftEn = '';
                let open = openUtteranceRef.current;
                let changed = false;

                for (const token of tokens) {
                    if (token.text === '<end>' || token.text === '<fin>') {
                        if (token.is_final && open) {
                            if (changed) incomingSpans.push(open);
                            incomingSpans.push({ id: generateId(), en: '', orig: '', isLineBreak: true });
                            open = null;
                            changed = false;

                            const tts = ttsSettingsRef.current;
                            const text = ttsBufferRef.current.trim();
                            if (tts.enabled && text && typeof SpeechSynthesisUtterance !== 'undefined') {
                                const utterance = new SpeechSynthesisUtterance(text);
                                utterance.lang = 'en';
                                utterance.volume = tts.volume;
                                const voice = tts.voices.find(v => v.voiceURI === tts.voiceURI);
                                if (voice) utterance.voice = voice;
                                window.speechSynthesis?.speak(utterance);
                            }
                            ttsBufferRef.current = '';
                        }
                        continue;
                    }

                    const isEnglish = token.translation_status === 'translation' || token.translation_status === 'none';
                    const isOriginal = token.translation_status !== 'translation';
                    if (!token.is_final) {
                        if (isEnglish) draftEn += token.text;
                        if (isOriginal) draftOrig += token.text;
                        continue;
                    }
                    if (!token.text) continue;

                    if (!open) open = { id: generateId(), en: '', orig: '' };
                    else if (!changed) open = { ...open };
                    changed = true;
                    if (isEnglish) {
                        open.en += token.text;
                        if (ttsSettingsRef.current.enabled) ttsBufferRef.current += token.text;
                    }
                    if (isOriginal) {
                        open.orig += token.text;
                        if (typeof token.start_ms === 'number') {
                            open.start_ms = Math.min(open.start_ms ?? token.start_ms, token.start_ms);
                        }
                        if (typeof token.end_ms === 'number') {
                            open.end_ms = Math.max(open.end_ms ?? token.end_ms, token.end_ms);
                        }
                    }
                }

                // Show finalized speech immediately. Later translation packets update the
                // same utterance until Soniox sends a finalized boundary token.
                if (open && changed) incomingSpans.push(open);
                openUtteranceRef.current = open;
                if (incomingSpans.length > 0) {
                    setSpans(previous => {
                        const last = previous[previous.length - 1];
                        return last?.id === incomingSpans[0].id
                            ? [...previous.slice(0, -1), ...incomingSpans]
                            : [...previous, ...incomingSpans];
                    });
                }
                setDraftTextOrig(draftOrig);
                setDraftTextEn(draftEn);

                if (!followLiveRef.current && (draftEn || draftOrig || incomingSpans.length > 0)) {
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
            clearPendingCaptions();
            if (event.code === 1008) {
                setIsStatusExplanationOpen(false);
                setErrorMsg('Invalid session token. You have been disconnected.');
                setSessionToken(null);
            } else {
                // Auto-reconnect for unexpected disconnections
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
            if (reconnectTimeoutRef.current) {
                clearTimeout(reconnectTimeoutRef.current);
            }
            releaseWakeLock();
        };
    }, [sessionToken, reconnectTrigger, requestWakeLock, releaseWakeLock]);

    // Pre-validate token via HTTP before attempting WebSocket connection
    const validateToken = async (token: string) => {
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
                setErrorMsg('Invalid session token. Please try again.');
            }
        } catch (err) {
            setErrorMsg('Could not verify token with the broadcast server.');
            console.error(err);
        } finally {
            setIsValidating(false);
        }
    };

    // Render the token gate if unauthenticated
    if (!sessionToken) {
        return <TokenPrompt onTokenSubmit={validateToken} error={errorMsg} isLoading={isValidating} />;
    }

    // Render the main viewer
    return (
        <div
            className="h-full overflow-hidden bg-[#f2f2f2] dark:bg-gray-900 p-2 sm:p-8 flex flex-col transition-colors duration-200"
            onClickCapture={(event) => {
                if (!statusDisclosureRef.current?.contains(event.target as Node)) setIsStatusExplanationOpen(false);
            }}
            onClick={() => {
                setIsDisplayMenuOpen(false);
                // Secondary attempt: Browsers often require a direct user interaction to grant Wake Lock. 
                // Any tap anywhere on the app will attempt to grab the lock if we don't already have it.
                requestWakeLock();
            }}
        >
            <div className="max-w-4xl mx-auto w-full flex-1 flex flex-col min-h-0">

                {/* Header Strip */}
                <div className="flex justify-between items-center mb-2 sm:mb-6 bg-white dark:bg-gray-800 p-3 sm:p-4 rounded-lg shadow shrink-0 transition-colors duration-200">
                    <div className="flex items-center space-x-4">
                        <h1 className="text-lg sm:text-xl font-bold text-gray-800 dark:text-gray-100">
                            <span className="hidden sm:inline">GPBB Harmoni Translation</span>
                            <span className="sm:hidden">GPBB Harmoni</span>
                        </h1>
                    </div>

                    {/* Desktop Center Menu Strip */}
                    <div className="hidden sm:flex items-center rounded-lg border border-gray-200 dark:border-gray-700 bg-white dark:bg-gray-800 shadow-sm mx-4 relative" onClick={(e) => e.stopPropagation()}>
                        <button
                            onClick={(e) => { e.stopPropagation(); setIsTtsEnabled(!isTtsEnabled); }}
                            className={`rounded-l-lg px-4 py-2 flex flex-row items-center justify-center transition-colors border-r border-gray-200 dark:border-gray-700 focus:outline-none ${isTtsEnabled ? 'bg-blue-100 dark:bg-blue-900/30 text-blue-600 dark:text-blue-400' : 'text-gray-600 dark:text-gray-400 hover:bg-gray-50 dark:hover:bg-gray-700 hover:text-gray-900 dark:hover:text-gray-100'}`}
                        >
                            <svg className="w-5 h-5 mr-1.5" fill="none" viewBox="-2 -2 28 28" stroke="currentColor"><path strokeLinecap="round" strokeLinejoin="round" strokeWidth={2} d="M21 12V9a9 9 0 00-18 0v3m0 0a3 3 0 00-3 3v2a3 3 0 003 3h2a1 1 0 001-1v-6a1 1 0 00-1-1H3m18 0a3 3 0 013 3v2a3 3 0 01-3 3h-2a1 1 0 01-1-1v-6a1 1 0 011-1h2z" /></svg>
                            <span className="text-sm font-medium">Listen</span>
                        </button>
                        <button
                            onClick={(e) => { e.stopPropagation(); setIsDisplayMenuOpen(!isDisplayMenuOpen); }}
                            className={`px-4 py-2 flex flex-row items-center justify-center transition-colors border-r border-gray-200 dark:border-gray-700 focus:outline-none ${isDisplayMenuOpen ? 'bg-gray-100 dark:bg-gray-700 text-gray-900 dark:text-white' : 'text-gray-600 dark:text-gray-400 hover:bg-gray-50 dark:hover:bg-gray-700 hover:text-gray-900 dark:hover:text-gray-100'}`}
                        >
                            <svg className="w-5 h-5 mr-1.5" fill="none" viewBox="0 0 24 24" stroke="currentColor"><path strokeLinecap="round" strokeLinejoin="round" strokeWidth={2} d="M10.325 4.317c.426-1.756 2.924-1.756 3.35 0a1.724 1.724 0 002.573 1.066c1.543-.94 3.31.826 2.37 2.37a1.724 1.724 0 001.065 2.572c1.756.426 1.756 2.924 0 3.35a1.724 1.724 0 00-1.066 2.573c.94 1.543-.826 3.31-2.37 2.37a1.724 1.724 0 00-2.572 1.065c-.426 1.756-2.924 1.756-3.35 0a1.724 1.724 0 00-2.573-1.066c-1.543.94-3.31-.826-2.37-2.37a1.724 1.724 0 00-1.065-2.572c-1.756-.426-1.756-2.924 0-3.35a1.724 1.724 0 001.066-2.573c-.94-1.543.826-3.31 2.37-2.37.996.608 2.296.07 2.572-1.065z" /><path strokeLinecap="round" strokeLinejoin="round" strokeWidth={2} d="M15 12a3 3 0 11-6 0 3 3 0 016 0z" /></svg>
                            <span className="text-sm font-medium">Options</span>
                        </button>
                        <button
                            disabled
                            onClick={(e) => { e.stopPropagation(); }}
                            className="rounded-r-lg px-4 py-2 flex flex-row items-center justify-center transition-colors text-gray-400 dark:text-gray-500 focus:outline-none opacity-50 cursor-not-allowed"
                        >
                            <svg className="w-5 h-5 mr-1.5" fill="none" viewBox="0 0 24 24" stroke="currentColor"><path strokeLinecap="round" strokeLinejoin="round" strokeWidth={2} d="M16 7a4 4 0 11-8 0 4 4 0 018 0zM12 14a7 7 0 00-7 7h14a7 7 0 00-7-7z" /></svg>
                            <span className="text-sm font-medium">You</span>
                        </button>

                        {/* Desktop Display Pull-down */}
                        {isDisplayMenuOpen && (
                            <div
                                className="absolute top-full left-1/2 -translate-x-1/2 mt-2 w-72 bg-white dark:bg-gray-800 rounded-xl shadow-xl border border-gray-200 dark:border-gray-700 z-50 p-4"
                                onClick={(e) => e.stopPropagation()}
                            >
                                <h3 className="text-sm font-bold text-gray-900 dark:text-white mb-4 uppercase tracking-wider">Display Settings</h3>

                                <div className="mb-4">
                                    <label className="text-xs text-gray-500 dark:text-gray-400 font-semibold mb-2 block">Text Size</label>
                                    <div className="flex bg-gray-100 dark:bg-gray-900 rounded-lg p-1">
                                        <button
                                            onClick={() => setFontSize('small')}
                                            className={`flex-1 py-1.5 text-sm font-medium rounded-md transition-colors ${fontSize === 'small' ? 'bg-white dark:bg-gray-700 shadow text-gray-900 dark:text-white' : 'text-gray-500 dark:text-gray-400 hover:text-gray-700 dark:hover:text-gray-200'}`}
                                        >
                                            Small
                                        </button>
                                        <button
                                            onClick={() => setFontSize('regular')}
                                            className={`flex-1 py-1.5 text-sm font-medium rounded-md transition-colors ${fontSize === 'regular' ? 'bg-white dark:bg-gray-700 shadow text-gray-900 dark:text-white' : 'text-gray-500 dark:text-gray-400 hover:text-gray-700 dark:hover:text-gray-200'}`}
                                        >
                                            Regular
                                        </button>
                                        <button
                                            onClick={() => setFontSize('large')}
                                            className={`flex-1 py-1.5 text-sm font-medium rounded-md transition-colors ${fontSize === 'large' ? 'bg-white dark:bg-gray-700 shadow text-gray-900 dark:text-white' : 'text-gray-500 dark:text-gray-400 hover:text-gray-700 dark:hover:text-gray-200'}`}
                                        >
                                            Large
                                        </button>
                                    </div>
                                </div>

                                <div className="mb-4">
                                    <label className="text-xs text-gray-500 dark:text-gray-400 font-semibold mb-2 block">Voice Volume</label>
                                    <input
                                        type="range" min="0" max="1" step="0.1"
                                        value={ttsVolume}
                                        onChange={(e) => setTtsVolume(parseFloat(e.target.value))}
                                        className="w-full h-2 bg-gray-200 rounded-lg appearance-none cursor-pointer dark:bg-gray-700 accent-blue-500"
                                    />
                                </div>

                                {voices.length > 0 && (
                                    <div className="mb-4">
                                        <label className="text-xs text-gray-500 dark:text-gray-400 font-semibold mb-2 block">Voice Selection</label>
                                        <select
                                            value={selectedVoiceURI}
                                            onChange={(e) => setSelectedVoiceURI(e.target.value)}
                                            className="w-full bg-gray-50 dark:bg-gray-900 border border-gray-300 dark:border-gray-600 text-gray-900 dark:text-white text-sm rounded-lg focus:ring-blue-500 focus:border-blue-500 block p-2"
                                        >
                                            {voices.filter(v => v.lang.startsWith('en') || v.lang.startsWith('id')).map(voice => (
                                                <option key={voice.voiceURI} value={voice.voiceURI}>
                                                    {voice.name}
                                                </option>
                                            ))}
                                        </select>
                                    </div>
                                )}

                                <div className="flex items-center justify-between pt-2 border-t border-gray-100 dark:border-gray-700">
                                    <div className="flex items-center space-x-2">
                                        {isDarkMode ? (
                                            <svg className="w-5 h-5 text-blue-500" fill="none" viewBox="0 0 24 24" stroke="currentColor"><path strokeLinecap="round" strokeLinejoin="round" strokeWidth={2} d="M20.354 15.354A9 9 0 018.646 3.646 9.003 9.003 0 0012 21a9.003 9.003 0 008.354-5.646z" /></svg>
                                        ) : (
                                            <svg className="w-5 h-5 text-yellow-500" fill="none" viewBox="0 0 24 24" stroke="currentColor"><path strokeLinecap="round" strokeLinejoin="round" strokeWidth={2} d="M12 3v1m0 16v1m9-9h-1M4 12H3m15.364 6.364l-.707-.707M6.343 6.343l-.707-.707m12.728 0l-.707.707M6.343 17.657l-.707.707M16 12a4 4 0 11-8 0 4 4 0 018 0z" /></svg>
                                        )}
                                        <span className="text-sm font-medium text-gray-700 dark:text-gray-300">Dark Mode</span>
                                    </div>
                                    <button
                                        onClick={() => setIsDarkMode(!isDarkMode)}
                                        className={`relative inline-flex h-6 w-11 items-center rounded-full transition-colors ${isDarkMode ? 'bg-blue-500' : 'bg-gray-300 dark:bg-gray-600'}`}
                                    >
                                        <span className={`inline-block h-4 w-4 transform rounded-full bg-white transition-transform ${isDarkMode ? 'translate-x-6' : 'translate-x-1'}`} />
                                    </button>
                                </div>
                            </div>
                        )}
                    </div>

                    <div ref={statusDisclosureRef} className="relative z-10 flex shrink-0 items-center gap-2">
                        <span aria-hidden="true" className="text-sm font-medium text-gray-500 dark:text-gray-400">Status:</span>
                        <span role="status" className="sr-only">{status.label}</span>
                        <button
                            type="button"
                            aria-label={`Caption status: ${status.label}`}
                            aria-controls={statusExplanationId}
                            aria-describedby={statusExplanationId}
                            aria-expanded={isStatusExplanationOpen}
                            onClick={() => setIsStatusExplanationOpen(open => !open)}
                            onKeyDown={(event) => {
                                if (event.key === 'Escape') setIsStatusExplanationOpen(false);
                            }}
                            className={`-my-2 -mx-1 flex min-h-11 min-w-11 touch-manipulation select-none items-center gap-1.5 rounded px-1 font-medium focus-visible:outline focus-visible:outline-2 focus-visible:outline-current ${status.color}`}
                        >
                            <span aria-hidden="true" className="relative flex h-2.5 w-2.5 shrink-0">
                                {displayStatus === 'live' && <span className="animate-ping motion-reduce:animate-none absolute inline-flex h-full w-full rounded-full bg-current opacity-75" />}
                                <span className="relative inline-flex rounded-full h-full w-full bg-current" />
                            </span>
                            <span className="underline decoration-dotted underline-offset-4">{status.label}</span>
                        </button>
                        <span id={statusExplanationId} hidden={!isStatusExplanationOpen} className="absolute top-full right-0 mt-2 w-max max-w-[min(14rem,70vw)] rounded-lg bg-gray-800 px-3 py-1.5 text-xs text-white shadow-lg after:absolute after:bottom-full after:right-4 after:-mb-px after:border-8 after:border-transparent after:border-b-gray-800 after:content-[''] dark:bg-gray-100 dark:text-gray-900 dark:after:border-b-gray-100">
                            {status.description}
                        </span>
                    </div>
                </div>

                {/* Translation Viewer Container */}
                <div className="flex-1 grid grid-cols-1 sm:grid-cols-2 gap-2 sm:gap-4 min-h-0">
                    {/* Indonesian Box */}
                    <div className="hidden sm:flex flex-col min-h-0 bg-white dark:bg-gray-800 rounded-lg shadow p-4 sm:p-6 border border-gray-100 dark:border-gray-700 transition-colors duration-200">
                        <div className="text-sm font-semibold text-gray-400 dark:text-gray-500 mb-4 border-b border-gray-200 dark:border-gray-700 pb-2 text-center shrink-0 transition-colors duration-200 select-none">
                            Original
                        </div>

                        <div
                            ref={scrollRefOrig}
                            onScroll={handleScroll}
                            role="region"
                            aria-label="Original Indonesian transcript"
                            tabIndex={0}
                            className={`flex-1 overflow-y-auto overflow-x-hidden leading-relaxed font-sans relative text-gray-900 dark:text-gray-100 transition-colors duration-200 ${getFontSizeClass()}`}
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
                                <div className="text-gray-400 dark:text-gray-500 italic mt-4 text-center">
                                    The original speech will appear here...
                                </div>
                            ) : (
                                <div className="flex flex-col">
                                    {(() => {
                                        const systemIdx = spans.findIndex(s => s.isSystemMessage);
                                        if (systemIdx === -1) {
                                            return (
                                                <p>
                                                    {spans.map((span, index) => {
                                                        if (span.isLineBreak) {
                                                            if (index === 0 || spans[index - 1]?.isLineBreak) return null;
                                                            return <span key={`${span.id}-id`} aria-hidden="true" className="block h-4 sm:h-6" />;
                                                        }
                                                        return <span key={`${span.id}-orig`} className="relative transition-colors">{span.orig}</span>;
                                                    })}
                                                    {draftTextOrig && <span className="text-gray-400 dark:text-gray-500 transition-opacity duration-200">{draftTextOrig}</span>}
                                                </p>
                                            );
                                        }

                                        const oldSpans = spans.slice(0, systemIdx);
                                        const systemSpan = spans[systemIdx];
                                        const newSpans = spans.slice(systemIdx + 1);

                                        return (
                                            <>
                                                <p>
                                                    {oldSpans.map((span, index) => {
                                                        if (span.isLineBreak) {
                                                            if (index === 0 || spans[index - 1]?.isLineBreak) return null;
                                                            return <span key={`${span.id}-id`} aria-hidden="true" className="block h-4 sm:h-6" />;
                                                        }
                                                        return <span key={`${span.id}-orig`} className="relative transition-colors">{span.orig}</span>;
                                                    })}
                                                </p>
                                                <div key={systemSpan.id} className="w-full flex items-center justify-center gap-2 sm:gap-4 mt-[3px] mb-3 opacity-90 select-none text-center">
                                                    <div className="h-[1px] w-4 sm:w-8 bg-gray-300 dark:bg-gray-600"></div>
                                                    <span className="text-[10px] sm:text-[11px] font-medium italic tracking-widest text-gray-500 dark:text-gray-400 whitespace-nowrap">{systemSpan.orig}</span>
                                                    <div className="h-[1px] w-4 sm:w-8 bg-gray-300 dark:bg-gray-600"></div>
                                                </div>
                                                <p>
                                                    {newSpans.map((span, index) => {
                                                        if (span.isLineBreak) {
                                                            if (index === 0 || newSpans[index - 1]?.isLineBreak) return null;
                                                            return <span key={`${span.id}-id`} aria-hidden="true" className="block h-4 sm:h-6" />;
                                                        }
                                                        return <span key={`${span.id}-orig`} className="relative transition-colors">{span.orig}</span>;
                                                    })}
                                                    {draftTextOrig && <span className="text-gray-400 dark:text-gray-500 transition-opacity duration-200">{draftTextOrig}</span>}
                                                </p>
                                            </>
                                        );
                                    })()}
                                </div>
                            )}
                        </div>
                    </div>

                    {/* English Box */}
                    <div className="relative flex flex-col min-h-0 bg-white dark:bg-gray-800 rounded-lg shadow p-4 sm:p-6 border border-gray-100 dark:border-gray-700 transition-colors duration-200">
                        <div className="text-sm font-semibold text-gray-400 dark:text-gray-500 mb-4 border-b border-gray-200 dark:border-gray-700 pb-2 text-center shrink-0 transition-colors duration-200 select-none">
                            English
                        </div>

                        <div
                            ref={scrollRefEn}
                            onScroll={handleScroll}
                            role="region"
                            aria-label="English caption transcript"
                            tabIndex={0}
                            className={`flex-1 overflow-y-auto overflow-x-hidden leading-relaxed font-sans relative text-gray-900 dark:text-gray-100 transition-colors duration-200 ${getFontSizeClass()}`}
                            style={{
                                // Dim text at the top of the scrolling viewport boundaries.
                                // The gradient opacity dynamically scales from 1.0 (no fade) to 0.3 (strong fade) based on how full the box is!
                                WebkitMaskImage: `linear-gradient(to bottom, rgba(0,0,0,${topAlpha.toFixed(2)}) 0%, rgba(0,0,0,1) 30%)`,
                                maskImage: `linear-gradient(to bottom, rgba(0,0,0,${topAlpha.toFixed(2)}) 0%, rgba(0,0,0,1) 30%)`,
                                WebkitMaskSize: '100% 100%',
                                maskSize: '100% 100%',
                                WebkitMaskRepeat: 'no-repeat',
                                maskRepeat: 'no-repeat',
                            }}
                        >
                            {spans.length === 0 && draftTextEn === '' ? (
                                <div className="text-gray-400 dark:text-gray-500 italic mt-4 text-center">
                                    Waiting for the speaker to begin...
                                </div>
                            ) : (
                                <div className="flex flex-col">
                                    {(() => {
                                        const systemIdx = spans.findIndex(s => s.isSystemMessage);
                                        if (systemIdx === -1) {
                                            return (
                                                <p>
                                                    {spans.map((span, index) => {
                                                        if (span.isLineBreak) {
                                                            if (index === 0 || spans[index - 1]?.isLineBreak) return null;
                                                            return <span key={span.id} aria-hidden="true" className="block h-4 sm:h-6" />;
                                                        }
                                                        return (
                                                            <span
                                                                key={span.id} id={`span-${span.id}`}
                                                                onClick={(e) => {
                                                                    e.stopPropagation();
                                                                    if (span.orig.trim() && span.orig !== '<end>') {
                                                                        if (activePopover?.id === span.id) {
                                                                            setActivePopover(null);
                                                                            setPopoverRect(null);
                                                                        } else {
                                                                            setActivePopover({ id: span.id, orig: span.orig });
                                                                            setPopoverRect(e.currentTarget.getBoundingClientRect());
                                                                        }
                                                                    }
                                                                }}
                                                                className={`relative transition-colors rounded ${span.orig.trim() && span.orig !== '<end>' ? 'cursor-pointer hover:bg-gray-200 dark:hover:bg-gray-600' : ''} ${activePopover?.id === span.id ? 'bg-blue-200 dark:bg-blue-800' : ''}`}
                                                            >
                                                                {span.en}
                                                            </span>
                                                        );
                                                    })}
                                                    {draftTextEn && <span className="text-gray-400 dark:text-gray-500 transition-opacity duration-200">{draftTextEn}</span>}
                                                </p>
                                            );
                                        }

                                        const oldSpans = spans.slice(0, systemIdx);
                                        const systemSpan = spans[systemIdx];
                                        const newSpans = spans.slice(systemIdx + 1);

                                        return (
                                            <>
                                                <p>
                                                    {oldSpans.map((span, index) => {
                                                        if (span.isLineBreak) {
                                                            if (index === 0 || spans[index - 1]?.isLineBreak) return null;
                                                            return <span key={span.id} aria-hidden="true" className="block h-4 sm:h-6" />;
                                                        }
                                                        return (
                                                            <span
                                                                key={span.id} id={`span-${span.id}`}
                                                                onClick={(e) => {
                                                                    e.stopPropagation();
                                                                    if (span.orig.trim() && span.orig !== '<end>') {
                                                                        if (activePopover?.id === span.id) {
                                                                            setActivePopover(null);
                                                                            setPopoverRect(null);
                                                                        } else {
                                                                            setActivePopover({ id: span.id, orig: span.orig });
                                                                            setPopoverRect(e.currentTarget.getBoundingClientRect());
                                                                        }
                                                                    }
                                                                }}
                                                                className={`relative transition-colors rounded ${span.orig.trim() && span.orig !== '<end>' ? 'cursor-pointer hover:bg-gray-200 dark:hover:bg-gray-600' : ''} ${activePopover?.id === span.id ? 'bg-blue-200 dark:bg-blue-800' : ''}`}
                                                            >
                                                                {span.en}
                                                            </span>
                                                        );
                                                    })}
                                                </p>
                                                <div key={systemSpan.id} className="w-full flex items-center justify-center gap-2 sm:gap-4 mt-[3px] mb-3 opacity-90 select-none text-center">
                                                    <div className="h-[1px] w-4 sm:w-8 bg-gray-300 dark:bg-gray-600"></div>
                                                    <span className="text-[10px] sm:text-[11px] font-medium italic tracking-widest text-gray-500 dark:text-gray-400 whitespace-nowrap">{systemSpan.en}</span>
                                                    <div className="h-[1px] w-4 sm:w-8 bg-gray-300 dark:bg-gray-600"></div>
                                                </div>
                                                <p>
                                                    {newSpans.map((span, index) => {
                                                        if (span.isLineBreak) {
                                                            if (index === 0 || newSpans[index - 1]?.isLineBreak) return null;
                                                            return <span key={span.id} aria-hidden="true" className="block h-4 sm:h-6" />;
                                                        }
                                                        return (
                                                            <span
                                                                key={span.id} id={`span-${span.id}`}
                                                                onClick={(e) => {
                                                                    e.stopPropagation();
                                                                    if (span.orig.trim() && span.orig !== '<end>') {
                                                                        if (activePopover?.id === span.id) {
                                                                            setActivePopover(null);
                                                                            setPopoverRect(null);
                                                                        } else {
                                                                            setActivePopover({ id: span.id, orig: span.orig });
                                                                            setPopoverRect(e.currentTarget.getBoundingClientRect());
                                                                        }
                                                                    }
                                                                }}
                                                                className={`relative transition-colors rounded ${span.orig.trim() && span.orig !== '<end>' ? 'cursor-pointer hover:bg-gray-200 dark:hover:bg-gray-600' : ''} ${activePopover?.id === span.id ? 'bg-blue-200 dark:bg-blue-800' : ''}`}
                                                            >
                                                                {span.en}
                                                            </span>
                                                        );
                                                    })}
                                                    {draftTextEn && <span className="text-gray-400 dark:text-gray-500 transition-opacity duration-200">{draftTextEn}</span>}
                                                </p>
                                            </>
                                        );
                                    })()}
                                </div>
                            )}

                        </div>
                        {showMoreBelow && (
                            <button
                                type="button"
                                onClick={() => {
                                    scrollRefEn.current?.focus({ preventScroll: true });
                                    followLatest();
                                }}
                                className={`absolute bottom-6 left-1/2 z-40 flex -translate-x-1/2 items-center space-x-2 rounded-full border px-4 py-2 shadow-lg transition-colors ${isDarkMode ? 'bg-indigo-600 border-indigo-500 text-white hover:bg-indigo-500' : 'bg-white border-slate-200 text-slate-700 hover:bg-slate-50'}`}
                            >
                                <svg className="h-4 w-4" aria-hidden="true" fill="none" viewBox="0 0 24 24" stroke="currentColor">
                                    <path strokeLinecap="round" strokeLinejoin="round" strokeWidth={3} d="M19 14l-7 7m0 0l-7-7m7 7V3" />
                                </svg>
                                <span className="text-xs font-bold uppercase tracking-wider">More Below</span>
                            </button>
                        )}
                    </div>
                </div>

                {/* Fixed Overlay Popover */}
                {(function renderPopover() {
                    if (!activePopover || !popoverRect) return null;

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

                    return (
                        <div
                            id="translation-popover"
                            className="fixed z-[100] p-3 bg-gray-900 dark:bg-gray-100 text-white dark:text-gray-900 text-sm rounded-lg shadow-2xl cursor-auto font-normal leading-snug"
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
                            <span className="block font-semibold text-gray-400 dark:text-gray-500 mb-1 text-[10px] uppercase tracking-wider">Original</span>
                            {orig}
                            <span
                                className={`absolute border-[6px] border-transparent ${isBottomHalf ? 'top-full border-t-gray-900 dark:border-t-gray-100' : 'bottom-full border-b-gray-900 dark:border-b-gray-100'}`}
                                style={{ left: Math.max(8, Math.min(pointerLeft - 6, popoverWidth - 20)) }}
                            ></span>
                        </div>
                    );
                })()}

                {/* Mobile Display Pulled-Drawer Settings Overlay */}
                {isDisplayMenuOpen && (
                    <div
                        className="sm:hidden fixed inset-x-0 bottom-16 bg-white dark:bg-gray-800 border-t border-gray-200 dark:border-gray-700 shadow-[0_-10px_20px_-5px_rgba(0,0,0,0.1)] z-30 p-5 rounded-t-2xl transition-transform"
                        onClick={(e) => e.stopPropagation()}
                    >
                        <div className="flex items-center justify-between mb-5">
                            <h3 className="text-sm font-bold text-gray-900 dark:text-white uppercase tracking-wider">Display Settings</h3>
                            <button onClick={() => setIsDisplayMenuOpen(false)} className="text-gray-400 hover:text-gray-600 dark:hover:text-gray-200 focus:outline-none">
                                <svg className="w-6 h-6" fill="none" viewBox="0 0 24 24" stroke="currentColor"><path strokeLinecap="round" strokeLinejoin="round" strokeWidth={2} d="M6 18L18 6M6 6l12 12" /></svg>
                            </button>
                        </div>

                        <div className="mb-6">
                            <label className="text-xs text-gray-500 dark:text-gray-400 font-semibold mb-3 block">Text Size</label>
                            <div className="flex bg-gray-100 dark:bg-gray-900 rounded-lg p-1.5 h-12">
                                <button
                                    onClick={() => setFontSize('small')}
                                    className={`flex-1 flex items-center justify-center text-sm font-medium rounded-md transition-colors ${fontSize === 'small' ? 'bg-white dark:bg-gray-700 shadow text-gray-900 dark:text-white' : 'text-gray-500 dark:text-gray-400'}`}
                                >
                                    Smaller
                                </button>
                                <button
                                    onClick={() => setFontSize('regular')}
                                    className={`flex-1 flex items-center justify-center text-sm font-medium rounded-md transition-colors ${fontSize === 'regular' ? 'bg-white dark:bg-gray-700 shadow text-gray-900 dark:text-white' : 'text-gray-500 dark:text-gray-400'}`}
                                >
                                    Regular
                                </button>
                                <button
                                    onClick={() => setFontSize('large')}
                                    className={`flex-1 flex items-center justify-center text-sm font-medium rounded-md transition-colors ${fontSize === 'large' ? 'bg-white dark:bg-gray-700 shadow text-gray-900 dark:text-white' : 'text-gray-500 dark:text-gray-400'}`}
                                >
                                    Larger
                                </button>
                            </div>
                        </div>

                        <div className="mb-5">
                            <label className="text-xs text-gray-500 dark:text-gray-400 font-semibold mb-3 block">Voice Volume</label>
                            <input
                                type="range" min="0" max="1" step="0.1"
                                value={ttsVolume}
                                onChange={(e) => setTtsVolume(parseFloat(e.target.value))}
                                className="w-full h-2 bg-gray-200 rounded-lg appearance-none cursor-pointer dark:bg-gray-700 accent-blue-500"
                            />
                        </div>

                        {voices.length > 0 && (
                            <div className="mb-6">
                                <label className="text-xs text-gray-500 dark:text-gray-400 font-semibold mb-3 block">Voice Selection</label>
                                <select
                                    value={selectedVoiceURI}
                                    onChange={(e) => setSelectedVoiceURI(e.target.value)}
                                    className="w-full bg-gray-50 dark:bg-gray-900 border border-gray-300 dark:border-gray-600 text-gray-900 dark:text-white text-sm rounded-lg focus:ring-blue-500 focus:border-blue-500 block p-2.5"
                                >
                                    {voices.filter(v => v.lang.startsWith('en') || v.lang.startsWith('id')).map(voice => (
                                        <option key={voice.voiceURI} value={voice.voiceURI}>
                                            {voice.name}
                                        </option>
                                    ))}
                                </select>
                            </div>
                        )}

                        <div className="flex items-center justify-between py-2 border-t border-gray-100 dark:border-gray-700 pt-5">
                            <div className="flex items-center space-x-3">
                                {isDarkMode ? (
                                    <svg className="w-6 h-6 text-blue-500" fill="none" viewBox="0 0 24 24" stroke="currentColor"><path strokeLinecap="round" strokeLinejoin="round" strokeWidth={2} d="M20.354 15.354A9 9 0 018.646 3.646 9.003 9.003 0 0012 21a9.003 9.003 0 008.354-5.646z" /></svg>
                                ) : (
                                    <svg className="w-6 h-6 text-yellow-500" fill="none" viewBox="0 0 24 24" stroke="currentColor"><path strokeLinecap="round" strokeLinejoin="round" strokeWidth={2} d="M12 3v1m0 16v1m9-9h-1M4 12H3m15.364 6.364l-.707-.707M6.343 6.343l-.707-.707m12.728 0l-.707.707M6.343 17.657l-.707.707M16 12a4 4 0 11-8 0 4 4 0 018 0z" /></svg>
                                )}
                                <span className="text-base font-medium text-gray-900 dark:text-white">Dark Mode</span>
                            </div>
                            <button
                                onClick={() => setIsDarkMode(!isDarkMode)}
                                className={`relative inline-flex h-7 w-12 items-center rounded-full transition-colors ${isDarkMode ? 'bg-blue-500' : 'bg-gray-300 dark:bg-gray-600'}`}
                            >
                                <span className={`inline-block h-5 w-5 transform rounded-full bg-white transition-transform ${isDarkMode ? 'translate-x-6' : 'translate-x-1'}`} />
                            </button>
                        </div>
                    </div>
                )}

                {/* Mobile Bottom Navigation Bar */}
                <div className="sm:hidden shrink-0 h-16 bg-white dark:bg-gray-800 border-t border-gray-200 dark:border-gray-700 flex justify-around items-center shadow-[0_-4px_6px_-1px_rgba(0,0,0,0.05)] z-40 transition-colors duration-200 relative">
                    <button
                        onClick={(e) => { e.stopPropagation(); setIsTtsEnabled(!isTtsEnabled); }}
                        className={`p-2 flex flex-col items-center justify-center focus:outline-none transition-colors ${isTtsEnabled ? 'text-blue-500' : 'text-gray-500 dark:text-gray-400 hover:text-gray-900 dark:hover:text-gray-100'}`}
                    >
                        <svg className="w-6 h-6 mb-1" fill="none" viewBox="-2 -2 28 28" stroke="currentColor"><path strokeLinecap="round" strokeLinejoin="round" strokeWidth={2} d="M21 12V9a9 9 0 00-18 0v3m0 0a3 3 0 00-3 3v2a3 3 0 003 3h2a1 1 0 001-1v-6a1 1 0 00-1-1H3m18 0a3 3 0 013 3v2a3 3 0 01-3 3h-2a1 1 0 01-1-1v-6a1 1 0 011-1h2z" /></svg>
                        <span className="text-xs font-medium">Listen</span>
                    </button>
                    <button
                        onClick={(e) => { e.stopPropagation(); setIsDisplayMenuOpen(!isDisplayMenuOpen); }}
                        className={`p-2 flex flex-col items-center justify-center focus:outline-none transition-colors ${isDisplayMenuOpen ? 'text-blue-500' : 'text-gray-500 dark:text-gray-400 hover:text-gray-900 dark:hover:text-gray-100'}`}
                    >
                        <svg className="w-6 h-6 mb-1" fill="none" viewBox="0 0 24 24" stroke="currentColor"><path strokeLinecap="round" strokeLinejoin="round" strokeWidth={2} d="M10.325 4.317c.426-1.756 2.924-1.756 3.35 0a1.724 1.724 0 002.573 1.066c1.543-.94 3.31.826 2.37 2.37a1.724 1.724 0 001.065 2.572c1.756.426 1.756 2.924 0 3.35a1.724 1.724 0 00-1.066 2.573c.94 1.543-.826 3.31-2.37 2.37a1.724 1.724 0 00-2.572 1.065c-.426 1.756-2.924 1.756-3.35 0a1.724 1.724 0 00-2.573-1.066c-1.543.94-3.31-.826-2.37-2.37a1.724 1.724 0 00-1.065-2.572c-1.756-.426-1.756-2.924 0-3.35a1.724 1.724 0 001.066-2.573c-.94-1.543.826-3.31 2.37-2.37.996.608 2.296.07 2.572-1.065z" /><path strokeLinecap="round" strokeLinejoin="round" strokeWidth={2} d="M15 12a3 3 0 11-6 0 3 3 0 016 0z" /></svg>
                        <span className="text-xs font-medium">Options</span>
                    </button>
                    <button disabled className="p-2 flex flex-col items-center justify-center text-gray-400 dark:text-gray-500 focus:outline-none transition-colors opacity-50 cursor-not-allowed">
                        <svg className="w-6 h-6 mb-1" fill="none" viewBox="0 0 24 24" stroke="currentColor"><path strokeLinecap="round" strokeLinejoin="round" strokeWidth={2} d="M16 7a4 4 0 11-8 0 4 4 0 018 0zM12 14a7 7 0 00-7 7h14a7 7 0 00-7-7z" /></svg>
                        <span className="text-xs font-medium">You</span>
                    </button>
                </div>

            </div>
        </div>
    );
}
