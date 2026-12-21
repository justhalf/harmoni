import { useCallback, useEffect, useLayoutEffect, useRef, useState } from 'react';
import type { UIEvent } from 'react';
import LegacyViewer from './App';
import type { FontSize } from './components/DisplaySettings';
import { focusRing, HarmoniBrand, Icon, UpdateNotice } from './components/HarmoniUi';
import { FlagComposer, FlagReceipt, PassageDetails, PassageText, ReaderPanel, ReaderServices, ReaderSettings, primaryButton, secondaryButton } from './components/ReaderPanels';
import type { Appearance } from './components/ReaderPanels';
import TokenPrompt from './components/TokenPrompt';
import useReaderFlags, { flagKey } from './hooks/useReaderFlags';
import type { FlagTarget } from './hooks/useReaderFlags';
import { useReaderSpeech } from './hooks/useReaderSpeech';
import useReaderTranscript, { cachedReaderSnapshot, readerCacheKey } from './hooks/useReaderTranscript';
import useWakeLock from './hooks/useWakeLock';
import { readPreference, ReaderRequestError, readTabValue, resolveReader, savePreference, saveTabValue, serviceDate } from './readerProtocol';
import type { Passage, Resolution, ResolveRequest, Service } from './readerProtocol';

const resolutionRefresh = 5_000;
const appearanceKey = 'harmoni-reader-appearance';
const expiringCacheKey = 'harmoni-transcription-v1';
const sizeClasses: Record<FontSize, string> = {
    small: 'text-lg',
    regular: 'text-[1.375rem] lg:text-2xl',
    large: 'text-[1.75rem] lg:text-[2rem]',
};
const originalSizeClasses: Record<FontSize, string> = {
    // Keep single-line translations aligned across the two desktop columns.
    small: 'text-base lg:leading-[1.6875rem]',
    regular: 'text-xl lg:leading-8',
    large: 'text-2xl lg:text-[1.75rem] lg:leading-[3rem]',
};

function initialAppearance(): Appearance {
    const saved = readPreference(appearanceKey);
    if (saved === 'system' || saved === 'day' || saved === 'night') return saved;
    const legacy = readPreference('theme');
    return legacy === 'light' ? 'day' : legacy === 'dark' ? 'night' : 'system';
}

function pinnedService(): string | undefined {
    const pin: unknown = window.history.state?.harmoniService;
    return typeof pin === 'string' ? pin : undefined;
}

function rememberService(serviceId: string | undefined) {
    window.history.replaceState({ ...window.history.state, harmoniService: serviceId }, '');
}

const screenText = {
    connecting: ['Connecting', 'Connecting to Harmoni', 'Captions will appear here once you are connected.'],
    standby: ['On standby', 'Waiting for the next service', 'New captions will appear when the church team starts the service.'],
    starting: ['Starting', 'Captions are starting', 'Stay on this page while the translation service connects.'],
    live: ['Live', 'Waiting for the speaker', 'English captions appear as the service is spoken.'],
    reconnecting: ['Reconnecting', 'Reconnecting captions', 'Harmoni will check the connection again automatically.'],
    ended: ['Service ended', 'The service has ended', 'The transcript remains available for this service.'],
    pending: ['Pending', 'Transcript is unavailable', 'Harmoni has not confirmed that this service’s transcript is available yet.'],
    auth: ['Join', 'Join the service', 'Enter the audience passphrase to view eligible services.'],
} as const;

type Status = keyof typeof screenText;
type Panel = 'settings' | 'services' | 'passage' | 'flag' | null;

interface ReadingAnchor {
    id: string;
    offset: number;
}

function paneAnchor(pane: HTMLElement | null): ReadingAnchor | null {
    if (!pane) return null;
    const top = pane.getBoundingClientRect().top;
    const first = Array.from(pane.querySelectorAll<HTMLElement>('[data-passage]')).find(item => item.getBoundingClientRect().bottom > top);
    return first?.dataset.passage ? { id: first.dataset.passage, offset: first.getBoundingClientRect().top - top } : null;
}

function panePosition(pane: HTMLElement, beforeMove?: number) {
    const top = pane.scrollTop;
    return {
        top, width: pane.clientWidth, height: pane.clientHeight, anchor: paneAnchor(pane),
        scripted: beforeMove !== undefined && beforeMove !== top ? top : undefined,
    };
}

function findPassage(pane: HTMLElement | null, passageId: string) {
    if (!pane) return null;
    return Array.from(pane.querySelectorAll<HTMLElement>('[data-passage]')).find(item => item.dataset.passage === passageId) ?? null;
}

function ViewerSwitch({ label, checked, disabled, reason, onClick }: {
    label: string;
    checked: boolean;
    disabled: boolean;
    reason?: string;
    onClick: () => void;
}) {
    return (
        <button type="button" role="switch" aria-checked={checked} disabled={disabled} title={reason}
            className={`flex min-h-11 min-w-0 items-center justify-center gap-1.5 rounded-lg px-1.5 text-xs font-semibold disabled:opacity-55 sm:gap-2 sm:px-3 sm:text-sm ${focusRing}`}
            onClick={onClick}>
            {label}
            <span aria-hidden="true" className={`flex h-[1.125rem] w-8 shrink-0 items-center rounded-full border px-0.5 ${checked
                ? 'justify-end border-[var(--harmoni-boundary)] bg-[var(--harmoni-primary)] text-[var(--harmoni-on-primary)]'
                : 'justify-start border-[var(--harmoni-boundary)] bg-[var(--harmoni-field)] text-[var(--harmoni-secondary)]'}`}>
                <span className="size-3 shrink-0 rounded-full border border-current bg-current" />
            </span>
        </button>
    );
}

const dockIconClass = `grid size-11 place-items-center rounded-lg border border-[var(--harmoni-boundary)] aria-expanded:border-[var(--harmoni-boundary)] aria-expanded:ring-1 aria-expanded:ring-[var(--harmoni-boundary)] aria-expanded:bg-[var(--harmoni-primary)] aria-expanded:text-[var(--harmoni-on-primary)] ${focusRing}`;

function ScopedViewer({ onLegacy }: { onLegacy: () => void }) {
    const [resolution, setResolution] = useState<Resolution | null>(null);
    const [offline, setOffline] = useState(false);
    const [error, setError] = useState('');
    const [busy, setBusy] = useState(false);
    const [panel, setPanel] = useState<Panel>(null);
    const [theme, setTheme] = useState<Appearance>(initialAppearance);
    const [size, setSize] = useState<FontSize>(() => {
        const stored = readPreference('fontSize');
        return stored === 'large' || stored === 'small' ? stored : 'regular';
    });
    const [showOriginal, setShowOriginal] = useState(() => readPreference('showOriginal') === 'true');
    const [following, setFollowing] = useState(true);
    const [selected, setSelected] = useState<string | null>(null);
    const [flag, setFlag] = useState<FlagTarget | null>(null);
    const reports = useReaderFlags(!offline);
    const pausedAt = useRef(0);
    const [seenCorrections, setSeenCorrections] = useState<Record<string, number>>({});
    const main = useRef<HTMLElement>(null);
    const english = useRef<HTMLDivElement>(null);
    const indonesian = useRef<HTMLDivElement>(null);
    const settingsTrigger = useRef<HTMLButtonElement>(null);
    const servicesTrigger = useRef<HTMLButtonElement>(null);
    const passageTrigger = useRef<HTMLElement | null>(null);
    const flagTrigger = useRef<HTMLButtonElement>(null);
    const backToFlag = useRef(false);
    const pin = useRef(pinnedService());
    const activeRequest = useRef<AbortController | null>(null);
    const resolutionRef = useRef<Resolution | null>(null);
    const trackScroll = useRef(new WeakMap<HTMLDivElement, ReturnType<typeof panePosition>>());
    const savedReturn = useRef<{ anchor: ReadingAnchor | null; top: number; following: boolean } | null>(null);
    const followingRef = useRef(true);

    const selectedService = resolution?.service ?? null;
    const serviceId = selectedService?.service_id;
    const isLive = resolution?.phase === 'live';
    const hasContent = resolution?.phase === 'live' || resolution?.phase === 'ended';
    const speech = useReaderSpeech(Boolean(isLive && !offline), serviceId);
    const { requestWakeLock, releaseWakeLock } = useWakeLock();

    const updateResolution = useCallback((value: Resolution) => {
        if (value.service && value.service.service_id !== pin.current) {
            pin.current = value.service.service_id;
            rememberService(pin.current);
        }
        resolutionRef.current = value;
        setResolution(value);
    }, []);

    const loseAccess = useCallback((id: string) => {
        saveTabValue(readerCacheKey(id), null);
        updateResolution({ phase: 'auth', service: null, services: [], current_service: null });
        setPanel(null);
        setError('Enter the current passphrase to restore access.');
    }, [updateResolution]);

    const updateService = useCallback((service: Service) => {
        const current = resolutionRef.current;
        if (!current || current.service?.service_id !== service.service_id) return;
        const phase = service.state === 'interrupted' ? 'pending'
            : service.state === 'ended' ? 'ended' : current.phase;
        // Stream events can omit delivery provisioning. Do not infer readiness from a snapshot.
        updateResolution({ ...current, phase, service: { ...current.service, ...service } });
    }, [updateResolution]);

    const transcript = useReaderTranscript({
        service: selectedService,
        available: hasContent,
        live: Boolean(isLive),
        offline,
        onAccessLost: loseAccess,
        onService: updateService,
        onNewEnglish: speech.speakLatest,
        onInterruption: speech.cancel,
    });

    const resolve = useCallback(async (request: ResolveRequest, explicit = false) => {
        if (activeRequest.current && !explicit) return false;
        activeRequest.current?.abort();
        const controller = new AbortController();
        activeRequest.current = controller;
        if (explicit) {
            setBusy(true);
            setError('');
        }
        try {
            const value = await resolveReader(request, controller.signal);
            if (controller.signal.aborted) return false;
            setOffline(false);
            if (value.phase === 'auth' && pin.current) saveTabValue(readerCacheKey(pin.current), null);
            if (value.phase !== 'auth') {
                savePreference(expiringCacheKey, null);
                setError('');
            }
            updateResolution(value);
            return value.phase !== 'auth';
        } catch (failure) {
            if (controller.signal.aborted) return false;
            const restoreOffline = () => {
                setOffline(true);
                const cached = pin.current && !resolutionRef.current ? cachedReaderSnapshot(pin.current) : null;
                if (cached) {
                    updateResolution({ phase: cached.service.state === 'live' ? 'live' : 'ended', service: cached.service, services: [], current_service: null });
                }
            };
            if (failure instanceof ReaderRequestError) {
                if ([404, 405].includes(failure.status) && !pin.current && !resolutionRef.current) {
                    onLegacy();
                } else if (failure.status === 401) {
                    if (pin.current) saveTabValue(readerCacheKey(pin.current), null);
                    updateResolution({ phase: 'auth', service: null, services: [], current_service: null });
                    setError('Invalid passphrase. Ask the church team for the current passphrase.');
                } else if ([403, 404].includes(failure.status)) {
                    if (pin.current) saveTabValue(readerCacheKey(pin.current), null);
                    if (!explicit || !resolutionRef.current) {
                        updateResolution({ phase: 'pending', service: null, services: [], current_service: null });
                    }
                    setError('This service is unavailable to this browser.');
                } else if (failure.status === 409 && explicit) {
                    setError('The current service changed. Check the available service and try again.');
                } else {
                    restoreOffline();
                    setError('Harmoni could not confirm service access. Try again when the connection returns.');
                }
            } else {
                restoreOffline();
                if (explicit) setError('Harmoni could not confirm service access. Try again when the connection returns.');
            }
            return false;
        } finally {
            if (activeRequest.current === controller) {
                activeRequest.current = null;
                if (explicit) setBusy(false);
            }
        }
    }, [onLegacy, updateResolution]);

    useEffect(() => {
        const refresh = () => {
            if (document.visibilityState === 'hidden') return;
            if (resolutionRef.current?.phase === 'auth') return;
            void resolve(pin.current ? { service_id: pin.current } : {});
        };
        refresh();
        const poll = window.setInterval(refresh, resolutionRefresh);
        window.addEventListener('online', refresh);
        document.addEventListener('visibilitychange', refresh);
        return () => {
            window.clearInterval(poll);
            window.removeEventListener('online', refresh);
            document.removeEventListener('visibilitychange', refresh);
            activeRequest.current?.abort();
            activeRequest.current = null;
        };
    }, [resolve]);

    useEffect(() => {
        const scheme = typeof matchMedia === 'function' ? matchMedia('(prefers-color-scheme: dark)') : null;
        const apply = () => {
            const dark = theme === 'night' || (theme === 'system' && Boolean(scheme?.matches));
            document.documentElement.dataset.harmoniTheme = theme;
            document.documentElement.classList.toggle('dark', dark);
        };
        apply();
        savePreference(appearanceKey, theme);
        if (theme !== 'system' || !scheme) return;
        scheme.addEventListener('change', apply);
        return () => scheme.removeEventListener('change', apply);
    }, [theme]);
    useEffect(() => savePreference('fontSize', size), [size]);
    useEffect(() => savePreference('showOriginal', String(showOriginal)), [showOriginal]);
    useEffect(() => {
        if (isLive) void requestWakeLock();
        else releaseWakeLock();
    }, [isLive, requestWakeLock, releaseWakeLock]);

    useEffect(() => {
        const viewport = window.visualViewport;
        if (!viewport) return;
        const resize = () => {
            if (viewport.scale !== 1) {
                main.current?.style.removeProperty('--reader-viewport');
                return;
            }
            main.current?.style.setProperty('--reader-viewport', `${viewport.height}px`);
            if (document.activeElement instanceof HTMLInputElement) {
                document.activeElement.scrollIntoView?.({ block: 'nearest' });
            }
        };
        resize();
        viewport.addEventListener('resize', resize);
        return () => viewport.removeEventListener('resize', resize);
    }, []);

    const moveScroll = useCallback((pane: HTMLDivElement | null, top: number) => {
        if (!pane) return;
        const previous = pane.scrollTop;
        pane.scrollTop = top;
        trackScroll.current.set(pane, panePosition(pane, previous));
    }, []);

    const anchorScroll = useCallback((pane: HTMLDivElement | null, anchor: ReadingAnchor | null) => {
        const item = anchor && findPassage(pane, anchor.id);
        if (pane && item && anchor) {
            moveScroll(pane, pane.scrollTop + item.getBoundingClientRect().top - pane.getBoundingClientRect().top - anchor.offset);
        }
    }, [moveScroll]);

    const setFollow = useCallback((value: boolean) => {
        followingRef.current = value;
        setFollowing(value);
    }, []);

    const followLive = useCallback(() => {
        setFollow(true);
        for (const pane of [english.current, indonesian.current]) {
            if (pane) moveScroll(pane, pane.scrollHeight);
        }
    }, [moveScroll, setFollow]);

    useEffect(() => {
        savedReturn.current = null;
        trackScroll.current = new WeakMap();
        setSelected(null);
        setFlag(null);
        setPanel(previous => previous === 'passage' || previous === 'flag' ? null : previous);
        setSeenCorrections(readTabValue<Record<string, number>>(`harmoni-corrections-seen:${serviceId}`) ?? {});
        setFollow(Boolean(resolutionRef.current?.phase === 'live'));
        if (english.current) moveScroll(english.current, 0);
        if (indonesian.current) moveScroll(indonesian.current, 0);
    }, [serviceId, moveScroll, setFollow]);

    useLayoutEffect(() => {
        if (!panel && isLive && followingRef.current) {
            followLive();
            return;
        }
        for (const pane of [english.current, indonesian.current]) {
            if (!pane) continue;
            const saved = trackScroll.current.get(pane);
            const initialAnchor = pane === indonesian.current && !saved ? paneAnchor(english.current) : null;
            anchorScroll(pane, saved?.anchor ?? initialAnchor);
        }
    // Dismissal must not move a reading anchor held while the panel was open.
    // eslint-disable-next-line react-hooks/exhaustive-deps
    }, [transcript.passages, transcript.draft, reports.flags, showOriginal, size, isLive, followLive, anchorScroll]);

    const resizePane = useCallback((pane: HTMLDivElement) => {
        const saved = trackScroll.current.get(pane);
        if (!panel && isLive && followingRef.current) moveScroll(pane, pane.scrollHeight);
        else if (saved?.anchor) anchorScroll(pane, saved.anchor);
        else trackScroll.current.set(pane, panePosition(pane));
    }, [panel, isLive, moveScroll, anchorScroll]);

    useLayoutEffect(() => {
        if (typeof ResizeObserver === 'undefined') return;
        const observer = new ResizeObserver(() => {
            for (const pane of [english.current, indonesian.current]) {
                if (pane) resizePane(pane);
            }
        });
        if (english.current) observer.observe(english.current);
        if (showOriginal && indonesian.current) observer.observe(indonesian.current);
        return () => observer.disconnect();
    }, [hasContent, resizePane, showOriginal]);

    const handleScroll = (event: UIEvent<HTMLDivElement>) => {
        const pane = event.currentTarget;
        const stored = trackScroll.current.get(pane);
        // The browser may clamp scrollTop during reflow and fire scroll before
        // ResizeObserver runs. Preserve the previous live or reading position.
        if (stored && (pane.clientWidth !== stored.width || pane.clientHeight !== stored.height)) {
            resizePane(pane);
            return;
        }
        const position = panePosition(pane);
        trackScroll.current.set(pane, position);
        const { anchor, top } = position;
        if (stored?.scripted === top) return;
        // Compare with the live edge, not the size of one wheel or touch event.
        const remaining = pane.scrollHeight - top - pane.clientHeight;
        if (followingRef.current && top < (stored?.top ?? 0) && remaining > 1) {
            pausedAt.current = transcript.passages.length;
            setFollow(false);
        }
        if (isLive && top > (stored?.top ?? 0) && remaining <= 1) setFollow(true);
        if (!followingRef.current) anchorScroll(pane === english.current ? indonesian.current : english.current, anchor);
    };

    const closePanel = () => {
        if (panel === 'flag') {
            backToFlag.current = true;
            setPanel('passage');
            setFlag(null);
            return;
        }
        if (panel === 'passage' && savedReturn.current) {
            const previous = savedReturn.current;
            savedReturn.current = null;
            if (previous.anchor) anchorScroll(english.current, previous.anchor);
            else moveScroll(english.current, previous.top);
            anchorScroll(indonesian.current, previous.anchor);
            setFollow(previous.following);
        }
        const returnTo = panel === 'settings' ? settingsTrigger.current : panel === 'services' ? servicesTrigger.current : passageTrigger.current;
        setPanel(null);
        const previousPassage = findPassage(english.current, paneAnchor(english.current)?.id ?? '')?.querySelector('button');
        (returnTo?.isConnected ? returnTo : previousPassage)?.focus({ preventScroll: true });
    };

    useLayoutEffect(() => {
        if (panel === 'passage' && backToFlag.current) {
            backToFlag.current = false;
            // Run after the new sheet's default focus.
            queueMicrotask(() => flagTrigger.current?.focus({ preventScroll: true }));
        }
    }, [panel]);

    const openPassage = (passage: Passage, trigger: HTMLElement) => {
        passageTrigger.current = trigger;
        setSelected(passage.passage_id);
        if (transcript.corrections.includes(passage.passage_id)) {
            const next = { ...seenCorrections, [passage.passage_id]: passage.revision };
            setSeenCorrections(next);
            saveTabValue(`harmoni-corrections-seen:${serviceId}`, next);
        }
        setPanel('passage');
    };

    const currentPassage = transcript.passages.find(item => item.passage_id === selected);
    const earlier = transcript.corrections.map(id => transcript.passages.find(passage => passage.passage_id === id))
        .filter((passage): passage is Passage => {
            if (!passage || seenCorrections[passage.passage_id] === passage.revision) return false;
            const element = findPassage(english.current, passage.passage_id);
            return Boolean(element && english.current && element.getBoundingClientRect().bottom < english.current.getBoundingClientRect().top);
        });
    const openEarlier = (trigger: HTMLElement) => {
        const passage = earlier[0];
        if (!passage) return;
        savedReturn.current = { anchor: paneAnchor(english.current), top: english.current?.scrollTop ?? 0, following: followingRef.current };
        if (followingRef.current) pausedAt.current = transcript.passages.length;
        setFollow(false);
        anchorScroll(english.current, { id: passage.passage_id, offset: 0 });
        anchorScroll(indonesian.current, { id: passage.passage_id, offset: 0 });
        openPassage(passage, trigger);
    };

    const openService = async (service: Service, join = false) => {
        if (await resolve({ service_id: service.service_id, ...(join ? { join: true } : {}) }, true)) closePanel();
    };
    const openLatest = () => {
        pin.current = undefined;
        rememberService(undefined);
        void resolve({}, true);
    };
    const status: Status = resolution?.phase === 'auth' ? 'auth'
        : offline ? 'reconnecting'
        : resolution?.phase === 'waiting' ? 'standby'
        : resolution?.phase === 'pending' ? 'pending'
        : isLive ? transcript.status
        : resolution?.phase === 'ended' ? 'ended' : 'connecting';
    const [statusLabel, heading, description] = screenText[status];
    const editionId = transcript.edition?.edition_id ?? null;
    const passageFlag = currentPassage && serviceId ? reports.lookup(flagKey(serviceId, currentPassage, editionId)) : null;
    const composerKey = flag && flag.serviceId === serviceId && hasContent
        ? flagKey(flag.serviceId, flag.passage, flag.editionId) : null;
    const composerState = composerKey ? reports.lookup(composerKey) : null;
    const modal = panel === 'flag' && Boolean(composerState);

    // A late reply may update its own passage, never close another sheet.
    useLayoutEffect(() => {
        if (panel === 'flag' && composerState?.receipt) {
            backToFlag.current = true;
            setPanel('passage');
            setFlag(null);
        }
    }, [panel, composerState?.receipt]);

    const next = !offline && resolution?.phase === 'ended' && resolution.current_service?.state === 'live' &&
        resolution.current_service.service_id !== serviceId ? resolution.current_service : null;
    const joinedNext = next && resolution?.services.some(item => item.service_id === next.service_id);
    const unread = Math.max(0, transcript.passages.length - pausedAt.current);
    // The resolve response owns delivery state. Transcript snapshots do not confirm a sync.
    const serviceDetails = resolution?.services.find(service => service.service_id === serviceId) ?? selectedService;
    const delivery = serviceDetails?.email_delivery;
    const canSubscribe = !editionId && (delivery === 'pending' || delivery === 'ready');
    const previousSubscription = Boolean(!isLive && serviceId && readPreference(`harmoni-pdf-subscription:${serviceId}`));
    const lastReceived = transcript.lastReceived === null ? null : new Date(transcript.lastReceived);
    const listenReason = !speech.available ? 'Read-aloud is unavailable on this device.'
        : !isLive || offline ? 'Read-aloud is available during a connected live service.' : null;
    const textClass = `break-words font-display leading-[1.5] ${sizeClasses[size]}`;
    const originalClass = `break-words font-display leading-[1.5] ${originalSizeClasses[size]}`;
    const canShowSource = hasContent && (transcript.passages.length > 0 || isLive);
    const showSource = showOriginal && canShowSource;
    const restartLabel = selectedService ? 'Check connection again' : 'Open latest available service';
    const headerLabel = selectedService ? `${selectedService.name} · ${showSource ? 'English + Indonesian' : 'English'}` : 'English captions';

    return (
        <main ref={main} onClick={() => { if (isLive) void requestWakeLock(); }}
            onKeyDown={event => { if (event.key === 'Escape' && panel) closePanel(); }}
            className="grid h-[var(--reader-viewport,100dvh)] grid-rows-[auto_minmax(0,1fr)_auto] bg-[var(--harmoni-canvas)] text-[var(--harmoni-text)]">
            <header inert={modal} className="bg-[var(--harmoni-masthead)] px-[max(0.75rem,env(safe-area-inset-left))] pt-[env(safe-area-inset-top)] text-[var(--harmoni-on-masthead)]">
                <div className="mx-auto flex min-h-11 max-w-6xl items-center gap-2 py-1 sm:gap-4">
                    <HarmoniBrand masthead />
                    <span title={headerLabel} className="min-w-0 flex-1 truncate text-xs font-medium sm:text-sm">{headerLabel}</span>
                    <span role="status" className="flex shrink-0 items-center gap-1 text-xs font-semibold sm:text-sm">
                        <Icon name={status === 'live' ? 'wave' : status === 'ended' ? 'check' : status === 'reconnecting' ? 'refresh' : 'clock'}
                            className={`size-3.5 ${status === 'live' ? 'text-[#A2D2BA]' : 'text-[#EDC463]'}`} />
                        {statusLabel}
                    </span>
                </div>
                <UpdateNotice />
            </header>
            <div className="relative min-h-0">
                {resolution?.phase === 'auth' ? (
                    <div className="h-full overflow-y-auto">
                        <TokenPrompt embedded error={error} isLoading={busy}
                            onTokenSubmit={passphrase => void resolve({ passphrase, ...(pin.current ? { service_id: pin.current } : {}) }, true)} />
                        {error && pin.current && <button className={`${secondaryButton} m-3`} type="button" onClick={openLatest}>Open latest available service</button>}
                    </div>
                ) : hasContent ? (
                    <div inert={modal} className={`mx-auto grid h-full grid-cols-1 ${showSource ? 'max-w-6xl grid-rows-[minmax(0,3fr)_minmax(0,2fr)] lg:grid-cols-[minmax(0,11fr)_minmax(0,9fr)] lg:grid-rows-1' : 'max-w-3xl'}`}>
                        <div ref={english} role="region" aria-label="English caption transcript" onScroll={handleScroll}
                            className={`relative min-h-0 overflow-y-auto overscroll-contain px-4 [overflow-anchor:none] sm:px-8 ${showSource ? 'scroll-pt-10 bg-white pb-6 dark:bg-[var(--harmoni-surface)] lg:pb-16' : 'bg-[var(--harmoni-surface)] pb-20 pt-2'}`}>
                            {showSource && <p className="sticky top-0 z-[1] bg-inherit py-2.5 text-sm font-bold text-[var(--harmoni-link)]">English translation</p>}
                            {editionId && selectedService && (
                                <p className="mb-3 flex flex-wrap items-center gap-2 text-xs font-semibold text-[var(--harmoni-secondary)]">
                                    <Icon name="check" className="size-4 text-[var(--harmoni-live)]" /> Polished edition · {serviceDate(selectedService)}
                                </p>
                            )}
                            {transcript.passages.length === 0 && !transcript.draft.en && (
                                <div className="p-4 sm:p-8">
                                    <h1 className="text-2xl font-semibold">{heading}</h1>
                                    <p className="mt-2 text-sm text-[var(--harmoni-secondary)]">{description}</p>
                                </div>
                            )}
                            {transcript.passages.map(passage => {
                                const report = serviceId && reports.flags[flagKey(serviceId, passage, editionId)];
                                return <div key={passage.passage_id}>
                                    {passage.gap && <p className="my-3 border-y border-[var(--harmoni-divider)] py-1 text-center text-xs text-[var(--harmoni-secondary)]">Captions skipped some audio</p>}
                                    {passage.en && (
                                        <p data-passage={passage.passage_id} lang="en" className={`mb-3 ${textClass}`}>
                                            {passage.id ? (
                                                <button type="button" onClick={event => {
                                                    if (!event.detail || !window.getSelection()?.toString().trim()) openPassage(passage, event.currentTarget);
                                                }}
                                                    aria-expanded={(panel === 'passage' || panel === 'flag') && selected === passage.passage_id}
                                                    aria-controls={(panel === 'passage' || panel === 'flag') && selected === passage.passage_id ? `reader-${panel}` : undefined}
                                                    className={`inline select-text rounded text-left hover:bg-[var(--harmoni-canvas)] ${focusRing}`}>
                                                    <PassageText passage={passage} before={transcript.previous[passage.passage_id]} language="en" />
                                                </button>
                                            ) : <PassageText passage={passage} before={transcript.previous[passage.passage_id]} language="en" />}
                                        </p>
                                    )}
                                    {report && (
                                        <p role="status" className="mb-2 flex items-center gap-1 text-xs font-semibold text-[var(--harmoni-secondary)]">
                                            <Icon name="flag" className="size-3.5" />
                                            {report.receipt ? 'Reported privately' : report.sending ? 'Sending flag…'
                                                : report.refused ? 'Report unavailable' : 'Flag unconfirmed · Open passage to retry'}
                                        </p>
                                    )}
                                </div>;
                            })}
                            {transcript.draft.en && <p lang="en" className={`mb-3 text-[var(--harmoni-secondary)] ${textClass}`}>{transcript.draft.en}</p>}
                            {transcript.storagePending && <p className="text-xs text-[var(--harmoni-caution)]">Recent captions are waiting to be saved.</p>}
                            {(offline || status === 'reconnecting') && lastReceived && (
                                <p className="mt-2 text-xs text-[var(--harmoni-secondary)]">Last received <time dateTime={lastReceived.toISOString()}>{lastReceived.toLocaleString('en-SG')}</time></p>
                            )}
                            {!isLive && selectedService && transcript.passages.length > 0 && (
                                <div className="mt-5 border-t border-[var(--harmoni-divider)] pt-3">
                                    <p className="mb-2 text-sm font-semibold">{selectedService.name} · {serviceDate(selectedService)}</p>
                                    {(editionId || canSubscribe || previousSubscription) && (
                                        <button className={secondaryButton} type="button" onClick={() => setPanel('services')}>
                                            {editionId ? 'Bilingual PDF' : canSubscribe ? 'Bilingual PDF and email delivery' : 'Manage email request'}
                                        </button>
                                    )}
                                </div>
                            )}
                        </div>
                        {showSource && (
                            <div ref={indonesian} role="region" aria-label="Original Indonesian transcript" onScroll={handleScroll}
                                className="relative min-h-0 scroll-pt-10 overflow-y-auto overscroll-contain border-t border-[var(--harmoni-divider)] bg-[var(--harmoni-canvas)] px-4 pb-6 text-[var(--harmoni-secondary)] [overflow-anchor:none] sm:px-8 lg:border-l lg:border-t-0 lg:pb-16">
                                <p className="sticky top-0 z-[1] bg-inherit py-2.5 text-sm font-semibold">Original Indonesian</p>
                                {transcript.passages.filter(passage => passage.id).map(passage => (
                                    <p key={passage.passage_id} data-passage={passage.passage_id} lang="id" className={`mb-3 ${originalClass}`}>
                                        <PassageText passage={passage} before={transcript.previous[passage.passage_id]} language="id" />
                                    </p>
                                ))}
                                {transcript.draft.id && <p lang="id" className={`italic ${originalClass}`}>{transcript.draft.id}</p>}
                            </div>
                        )}
                    </div>
                ) : (
                    <div className="mx-auto flex h-full max-w-lg flex-col items-start justify-center gap-3 overflow-y-auto px-6 py-4">
                        <h1 className="text-2xl font-semibold">{heading}</h1>
                        <p className="text-sm leading-relaxed text-[var(--harmoni-secondary)]">{description}</p>
                        {(offline || resolution?.phase === 'pending') && (
                            <button className={secondaryButton} type="button" onClick={selectedService ? () => void resolve({ service_id: selectedService.service_id }, true) : openLatest} disabled={busy}>{restartLabel}</button>
                        )}
                        {error && <p role="alert" className="text-sm text-[var(--harmoni-fault)]">{error}</p>}
                    </div>
                )}

                {panel === 'settings' && (
                    <ReaderPanel id="reader-settings" title="Settings" onClose={closePanel}>
                        <ReaderSettings size={size} setSize={setSize} theme={theme} setTheme={setTheme} voices={speech.voices}
                            voiceURI={speech.voiceURI} setVoiceURI={speech.setVoiceURI} volume={speech.volume}
                            setVolume={speech.setVolume} listenReason={listenReason} />
                    </ReaderPanel>
                )}
                {panel === 'services' && (
                    <ReaderPanel id="reader-services" title="Your services" onClose={closePanel}>
                        <ReaderServices service={hasContent ? serviceDetails : null} services={resolution?.services ?? []}
                            current={resolution?.current_service ?? null} editionId={editionId} busy={busy} error={error}
                            onOpen={service => void openService(service)} onJoin={service => void openService(service, true)} />
                    </ReaderPanel>
                )}
                {panel === 'passage' && currentPassage && (
                    <ReaderPanel id="reader-passage" title="Selected passage" onClose={closePanel}
                        titleAction={<button ref={flagTrigger} type="button" title={passageFlag?.receipt ? 'Flag received' : 'Flag this passage'}
                            className={`relative grid size-[22px] shrink-0 place-items-center rounded after:absolute after:-inset-[11px] after:content-[''] ${focusRing}`}
                            aria-disabled={Boolean(passageFlag?.receipt)}
                            aria-label={passageFlag?.receipt ? 'Flag received for this passage' : 'Flag this passage'}
                            onClick={() => {
                                if (!serviceId || passageFlag?.receipt) return;
                                reports.reopen(flagKey(serviceId, currentPassage, editionId));
                                setFlag({ serviceId, passage: currentPassage, editionId });
                                setPanel('flag');
                            }}>
                            <Icon name="flag" className="size-3.5" />
                        </button>}>
                        <PassageDetails passage={currentPassage} before={transcript.previous[currentPassage.passage_id]} />
                        {passageFlag?.receipt && selectedService && <FlagReceipt receipt={passageFlag.receipt} passage={currentPassage} service={selectedService} />}
                        {passageFlag?.sending && <p className="mt-2 text-sm" role="status">Sending flag… You can continue reading.</p>}
                        {passageFlag?.error && (
                            <p role="alert" className="mt-2 text-sm text-[var(--harmoni-caution)]">
                                {passageFlag.error} {!passageFlag.refused && 'Open the flag to retry.'}
                            </p>
                        )}
                        {savedReturn.current && <button className={`${secondaryButton} mt-3`} type="button" onClick={closePanel}>Back to reading</button>}
                    </ReaderPanel>
                )}
                {modal && flag && selectedService && composerState && (
                    <>
                        <div className="absolute inset-0 z-10 bg-black/30" aria-hidden="true" />
                        <ReaderPanel id="reader-flag" title="Flag passage" onClose={closePanel} modal>
                            <FlagComposer key={composerKey} service={selectedService} passage={flag.passage}
                                state={composerState} onCancel={closePanel}
                                onSend={language => void reports.send(flag, language)} />
                        </ReaderPanel>
                    </>
                )}
            </div>
            <footer inert={modal} className="border-t border-[var(--harmoni-divider)] bg-[var(--harmoni-field)] pb-[max(0.25rem,env(safe-area-inset-bottom))] pt-1">
                {!panel && hasContent && (earlier.length > 0 || (!following && isLive) || next) && (
                    <div className="mx-auto flex max-w-3xl flex-wrap items-center justify-center gap-2 px-2 pb-1 text-sm">
                        {earlier.length > 0 && (
                            <button className={secondaryButton} type="button" onClick={event => openEarlier(event.currentTarget)}>
                                Earlier correction{earlier.length > 1 ? ` · ${earlier.length}` : ''}
                            </button>
                        )}
                        {!following && isLive && (
                            <>
                                <span>{unread ? `${unread} new passage${unread === 1 ? '' : 's'}` : 'Reading earlier passages'}</span>
                                <button className={`${primaryButton} inline-flex items-center gap-2`} type="button" onClick={followLive}>
                                    Jump to live <Icon name="arrowDown" className="size-4" />
                                </button>
                            </>
                        )}
                        {next && (
                            <>
                                <span role="status">{next.name} is live</span>
                                <button className={secondaryButton} type="button" disabled={busy} onClick={() => void openService(next, !joinedNext)}>
                                    {joinedNext ? 'Open' : 'Join'} {next.name}
                                </button>
                                {error && <p role="alert" className="text-[var(--harmoni-fault)]">{error}</p>}
                            </>
                        )}
                    </div>
                )}
                <div role="group" aria-label="Reading controls" className="mx-auto grid w-fit grid-cols-[minmax(0,auto)_minmax(0,auto)_44px_44px] gap-1 px-2 sm:gap-2">
                    <ViewerSwitch label="Listen" checked={speech.enabled && !listenReason} disabled={Boolean(listenReason)} reason={listenReason ?? undefined} onClick={speech.toggle} />
                    <ViewerSwitch label="Original" checked={showSource} disabled={!canShowSource} reason={!canShowSource ? 'Original Indonesian is available with a service transcript.' : undefined} onClick={() => setShowOriginal(value => !value)} />
                    <button ref={servicesTrigger} type="button" title="Your services" aria-label="User" aria-expanded={panel === 'services'}
                        aria-controls={panel === 'services' ? 'reader-services' : undefined} className={dockIconClass}
                        onClick={() => panel === 'services' ? closePanel() : setPanel('services')}>
                        <Icon name="user" />
                    </button>
                    <button ref={settingsTrigger} type="button" title="Reading settings" aria-label="Settings" aria-expanded={panel === 'settings'}
                        aria-controls={panel === 'settings' ? 'reader-settings' : undefined} className={dockIconClass}
                        onClick={() => panel === 'settings' ? closePanel() : setPanel('settings')}>
                        <Icon name="settings" />
                    </button>
                </div>
            </footer>
        </main>
    );
}

export default function Viewer() {
    const [legacy, setLegacy] = useState(false);
    const useLegacy = useCallback(() => setLegacy(true), []);
    return legacy ? <LegacyViewer /> : <ScopedViewer onLegacy={useLegacy} />;
}
