import { useCallback, useEffect, useRef, useState, type FormEvent, type ReactNode } from 'react';
import { browserStorage } from './browserStorage';
import AudioVisualizer from './components/AudioVisualizer';
import Confirmation from './components/Confirmation';
import LiveTranscription, { type BroadcastEvent, type CaptionState, type Passage } from './components/LiveTranscription';
import RecordingDetails, { recordingLabel, recordingTone, needsRecovery, recoveryGuide, type Recording } from './components/RecordingDetails';
import RehearsalDesk from './components/RehearsalDesk';
import VerifierAccess from './components/VerifierAccess';
import { ACTION, DISABLED, FIELD, FOCUS, PANEL, PRIMARY, SINGAPORE, formatSingaporeTime, json, operationId, type Appearance, type RequestAdmin, type Service } from './serviceDesk';
import { configuredVerifierUrl } from './verifierAccess';
import brand from '../../shared/brand/assets/harmoni-lockup-night.svg';
import { refreshCurrentTab, watchWebUpdate } from '../../shared/web-update';

const AUDIENCE_URL = 'https://harmoni-gpbb.justhalf.page';
const AUDIENCE_HOST = new URL(AUDIENCE_URL).host;
const VERIFIER_URL = configuredVerifierUrl(import.meta.env.VITE_HARMONI_VERIFIER_URL) ?? 'https://harmoni-verifier-gpbb.justhalf.page';
const SESSION_KEY = 'admin_refresh_token';
const THEME_KEY = 'harmoni-admin-appearance';
const NO_SERVICE: Service[] = [];
const SERVICE_STATUS: Record<CaptionState, string> = {
    standby: 'Standby', starting: 'Starting translation', live: 'Live', reconnecting: 'Reconnecting translation', ended: 'Session ended',
};
const WORD_BANK_NOUNS = ['ocean', 'coffee', 'mountain', 'river', 'sky', 'forest', 'island'];
const WORD_BANK_ADJ = ['blue', 'morning', 'quiet', 'swift', 'deep', 'cool', 'bright'];
const WORKSPACE_ACTION = `flex min-h-11 w-full items-center justify-between gap-2 rounded-lg border px-3 py-2 text-left text-sm font-semibold ${FOCUS}`;
const WORKSPACE_EDGE = 'relative min-w-0 before:pointer-events-none before:absolute before:inset-y-0 before:-left-2 before:w-1 before:rounded-full data-[in-session=true]:before:bg-harmoni-focus';

interface Device { index: number | string; name: string }
interface HostInput {
    index?: number | string | null;
    name?: string | null;
    channels?: number;
    sample_rate?: number;
    last_frame_at?: number | null;
    signal?: string | boolean | null;
}
interface HostStatus {
    run_id: string;
    sequence: number;
    service: Service | null;
    service_day?: { closed_at?: number | string | null } | null;
    services?: Service[];
    observed_at?: number;
    captions?: BroadcastEvent;
    input?: HostInput;
    passages?: Passage[];
    interim?: { id?: string; en?: string } | null;
    recording?: Recording | null;
    recordings?: Recording[];
    recording_outcomes?: Recording[];
    rehearsal_active?: boolean;
    provider?: {
        last_audio_sent_at?: number | null;
        last_caption_at?: number | null;
        audio_backlog_seconds?: number | null;
        delayed?: boolean;
    } | null;
    handoff?: { text: string; eligibility: string; audio: string };
    active_clients?: number;
    waiting_clients?: number;
    active_admins?: number;
    audio_live?: boolean;
    admission?: boolean | string;
    storage_pending?: boolean;
}
interface Health extends BroadcastEvent { audio_live?: boolean }
interface SessionCommand {
    active: boolean;
    service_id?: string;
    run_id?: string;
    expected_sequence?: number;
    session_name?: string;
    action_id: string;
    expected_input?: number | string | null;
    allow_end_rehearsal?: boolean;
}
interface StartReview {
    kind: 'start';
    name: string;
    source: string;
    input: number | string;
    rehearsal: boolean;
    runId?: string;
}
type Desk = 'live' | 'rehearsal' | 'verifiers';
type ConfirmationState = StartReview | { kind: 'end'; command: SessionCommand; name: string } | { kind: 'passphrase'; value: string } | { kind: 'device'; value: string; name: string };

const isStatus = (value: unknown): value is HostStatus => typeof value === 'object' && value !== null
    && 'run_id' in value && typeof value.run_id === 'string' && 'sequence' in value && typeof value.sequence === 'number';
const singaporeDay = new Intl.DateTimeFormat('sv-SE', { timeZone: SINGAPORE });
const serviceDate = new Intl.DateTimeFormat('en-SG', { timeZone: SINGAPORE, day: 'numeric', month: 'short', year: 'numeric' });
const serviceWeekday = new Intl.DateTimeFormat('en-SG', { timeZone: SINGAPORE, weekday: 'short' });
function initialDesk(): Desk {
    const desk = new URL(window.location.href).searchParams.get('desk');
    return desk === 'verifiers' || desk === 'rehearsal' ? desk : 'live';
}

function handoffLabel(value: string) {
    return value.charAt(0).toUpperCase() + value.slice(1).replace(/_/g, ' ');
}

function CopyButton({ label, onClick, disabled }: { label: string; onClick: () => void; disabled?: boolean }) {
    return <button type="button" aria-label={label} title={label} onClick={onClick} disabled={disabled}
        className={`grid size-11 shrink-0 place-items-center rounded-lg text-[var(--harmoni-link)] enabled:hover:bg-harmoni-divider ${FOCUS} ${DISABLED}`}>
        <svg aria-hidden="true" width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.8">
            <rect x="8" y="8" width="13" height="13" rx="2" />
            <path d="M15 5V4a1 1 0 0 0-1-1H5a2 2 0 0 0-2 2v9a1 1 0 0 0 1 1h1" />
        </svg>
    </button>;
}

export function Masthead({ unsaved = false, busy = false, waiting = false }: { unsaved?: boolean; busy?: boolean; waiting?: boolean }) {
    const [updated, setUpdated] = useState(false);
    useEffect(() => waiting ? undefined : watchWebUpdate('admin', setUpdated), [waiting]);
    return <header className="bg-harmoni-masthead text-harmoni-on-masthead">
        <div className="mx-auto flex min-h-12 max-w-[90rem] items-center gap-2 px-3 sm:gap-3 sm:px-5 lg:px-6">
            <img src={brand} alt="Harmoni" width="107" height="24" className="h-6 w-auto shrink-0" />
            <span className="border-l border-current/30 pl-2 text-sm font-semibold sm:pl-3 sm:text-base">Admin Dashboard</span>
        </div>
        {updated && <div className="mx-auto flex max-w-[90rem] items-center gap-3 border-t border-current/20 px-3 text-sm sm:px-5 lg:px-6">
            <span role="status">Dashboard updated.</span>
            <button type="button" className={`min-h-11 shrink-0 rounded-lg px-2 font-semibold underline underline-offset-4 ${DISABLED}`}
                disabled={busy} onClick={() => refreshCurrentTab(unsaved)}>Refresh now</button>
            <button type="button" className="min-h-11 shrink-0 font-semibold underline underline-offset-4" onClick={() => setUpdated(false)}>Dismiss</button>
        </div>}
    </header>;
}

function WorkspaceButton({ children, current, inSession = false, live = false, onClick }: {
    children: ReactNode; current: boolean; inSession?: boolean; live?: boolean; onClick: () => void;
}) {
    const style = current
        ? 'border-transparent bg-harmoni-primary text-harmoni-on-primary'
        : 'border-transparent hover:bg-harmoni-inset';
    return <button type="button" aria-current={current ? 'page' : undefined} data-in-session={inSession}
        className={`${WORKSPACE_ACTION} ${style}`} onClick={onClick}>
        <span className={live ? 'flex items-center gap-2 text-base font-bold' : ''}>
            {live && <svg aria-hidden="true" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" className="size-5 shrink-0">
                <path d="M3 10v4m4-8v12m5-15v18m5-14v10m4-7v4" />
            </svg>}
            {children}
        </span>
        <span className="flex shrink-0 items-center gap-2">
            {inSession && <span className={`rounded-full border border-current px-2 py-0.5 text-xs ${current ? '' : 'text-harmoni-live'}`}>In session</span>}
            {current && <span aria-hidden="true" className="text-base">✓</span>}
        </span>
    </button>;
}

function useWakeLock() {
    const lock = useRef<WakeLockSentinel | null>(null);
    const wantsLock = useRef(false);
    const release = useCallback(() => {
        wantsLock.current = false;
        void lock.current?.release().catch(() => {});
        lock.current = null;
    }, []);
    const hold = useCallback(async () => {
        wantsLock.current = true;
        if (!('wakeLock' in navigator) || lock.current?.released === false || document.visibilityState !== 'visible') return;
        try {
            const next = await navigator.wakeLock.request('screen');
            if (wantsLock.current) lock.current = next;
            else await next.release();
        } catch { /* Wake lock requires browser support and can be declined. */ }
    }, []);
    useEffect(() => {
        const onVisibility = () => { if (wantsLock.current) void hold(); };
        document.addEventListener('visibilitychange', onVisibility);
        return () => { document.removeEventListener('visibilitychange', onVisibility); release(); };
    }, [hold, release]);
    return { hold, release };
}

export default function AdminApp({ lifetime }: { lifetime?: AbortSignal }) {
    // A stale callback must never issue another command after its tab left
    // the queue, even when the same document resumes and becomes active again.
    const request = useCallback(async (path: string, options: RequestInit = {}) => {
        if (!lifetime) return fetch(path, options);
        if (lifetime.aborted) throw new DOMException('Admin tab closed', 'AbortError');
        // The sample preview has its own cancellation on unmount.
        return fetch(path, { ...options, signal: options.signal ?? lifetime });
    }, [lifetime]);
    const [appearance, setAppearance] = useState<Appearance>(() => {
        const stored = browserStorage.getItem(THEME_KEY);
        return stored === 'day' || stored === 'night' ? stored : 'system';
    });
    const updateAppearance = (value: Appearance) => {
        document.documentElement.dataset.harmoniTheme = value;
        browserStorage.setItem(THEME_KEY, value);
        setAppearance(value);
    };
    const { hold, release } = useWakeLock();
    const [password, setPassword] = useState('');
    const [token, setToken] = useState('');
    const tokenRef = useRef('');
    const [loginPending, setLoginPending] = useState(false);
    const [loginError, setLoginError] = useState('');
    const [desk, setDesk] = useState<Desk>(initialDesk);
    const [rehearsalActive, setRehearsalActive] = useState(false);
    const [more, setMore] = useState(false);
    const [showAudio, setShowAudio] = useState(false);
    const compactMeter = useRef<HTMLMeterElement>(null);
    const morePanel = useRef<HTMLDivElement>(null);
    const moreTrigger = useRef<HTMLButtonElement>(null);
    const contentHeading = useRef<HTMLDivElement>(null);
    const [confirmation, setConfirmation] = useState<ConfirmationState | null>(null);
    const [status, setStatus] = useState<HostStatus | null>(null);
    const [health, setHealth] = useState<Health>({});
    const [reachable, setReachable] = useState<boolean | null>(null);
    const pollNumber = useRef(0);
    const [confirmed, setConfirmed] = useState(false);
    const [services, setServices] = useState<Service[]>([]);
    const [serviceChoice, setServiceChoice] = useState<{ day: string; name: string }>();
    const [customName, setCustomName] = useState('');
    const [commandPending, setCommandPending] = useState(false);
    const [commandError, setCommandError] = useState('');
    const lastCommand = useRef<SessionCommand | null>(null);
    const [devices, setDevices] = useState<Device[]>([]);
    const [files, setFiles] = useState<string[]>([]);
    const [input, setInput] = useState<number | string>('default');
    const [channels, setChannels] = useState(1);
    const [devicesPending, setDevicesPending] = useState(false);
    const [audioError, setAudioError] = useState('');
    const [sampleUrl, setSampleUrl] = useState('');
    const [sampleError, setSampleError] = useState('');
    const [playing, setPlaying] = useState(false);
    const audioRef = useRef<HTMLAudioElement>(null);
    const [activePassphrase, setActivePassphrase] = useState('');
    const [passphraseState, setPassphraseState] = useState<'checking' | 'current' | 'unavailable'>('checking');
    const [lastVerified, setLastVerified] = useState<number>();
    const [passphraseEdit, setPassphraseEdit] = useState<string | null>(null);
    const draftPassphrase = passphraseEdit ?? activePassphrase;
    const passphraseRequest = useRef(0);
    const [saving, setSaving] = useState(false);
    const [shareStatus, setShareStatus] = useState('');
    const refreshInFlight = useRef<Promise<string | null> | null>(null);

    const applyToken = useCallback((value: string) => {
        tokenRef.current = value;
        setToken(value);
    }, []);

    const clearLogin = useCallback((error = '') => {
        browserStorage.removeItem(SESSION_KEY);
        browserStorage.removeItem('harmoni-transcription-v1');
        applyToken('');
        pollNumber.current++;
        setStatus(null);
        setHealth({});
        setReachable(null);
        setConfirmed(false);
        setServices([]);
        setServiceChoice(undefined);
        setCustomName('');
        setDesk(initialDesk());
        setShowAudio(false);
        setRehearsalActive(false);
        setMore(false);
        setConfirmation(null);
        setActivePassphrase('');
        setPassphraseState('checking');
        setLastVerified(undefined);
        setPassphraseEdit(null);
        passphraseRequest.current++;
        setLoginError(error);
        setShareStatus('');
        setCommandError('');
        lastCommand.current = null;
        release();
    }, [applyToken, release]);

    const refresh = useCallback((): Promise<string | null> => {
        if (refreshInFlight.current) return refreshInFlight.current;
        const handle = browserStorage.getItem(SESSION_KEY);
        if (!handle) return Promise.resolve(null);
        const refreshing = (async () => {
            const response = await request('/api/admin/refresh', json({ refresh_token: handle }));
            if (lifetime?.aborted || browserStorage.getItem(SESSION_KEY) !== handle) return null;
            if (response.status === 401 || response.status === 403) {
                clearLogin('Admin session expired. Sign in again.');
                return null;
            }
            if (!response.ok) throw new Error('Admin sign-in check unavailable');
            const data = await response.json();
            if (lifetime?.aborted || browserStorage.getItem(SESSION_KEY) !== handle) return null;
            if (typeof data.access_token !== 'string' || !data.access_token) throw new Error('Invalid admin response');
            if (typeof data.refresh_token === 'string') browserStorage.setItem(SESSION_KEY, data.refresh_token);
            applyToken(data.access_token);
            return data.access_token as string;
        })();
        refreshInFlight.current = refreshing;
        void refreshing.finally(() => { if (refreshInFlight.current === refreshing) refreshInFlight.current = null; }).catch(() => {});
        return refreshing;
    }, [applyToken, clearLogin, lifetime, request]);

    const requestAdmin: RequestAdmin = useCallback(async (path, options = {}) => {
        const send = (value: string) => {
            const headers = new Headers(options.headers);
            headers.set('Authorization', `Bearer ${value}`);
            return request(path, { ...options, headers, cache: 'no-store' });
        };
        const response = await send(tokenRef.current);
        if (response.status !== 401) return response;
        const fresh = await refresh();
        return fresh ? send(fresh) : response;
    }, [refresh, request]);

    useEffect(() => { void refresh().catch(() => {}); }, [refresh]);

    const signIn = async (event: FormEvent) => {
        event.preventDefault();
        if (loginPending || !password.trim()) return;
        setLoginError('');
        setLoginPending(true);
        try {
            const response = await request('/api/admin/login', json({ password }));
            if (response.status === 401 || response.status === 403) {
                setLoginError('Invalid admin password.');
                return;
            }
            if (!response.ok) throw new Error();
            const data = await response.json();
            if (lifetime?.aborted) return;
            if (!data.access_token || !data.refresh_token) throw new Error();
            browserStorage.setItem(SESSION_KEY, data.refresh_token);
            applyToken(data.access_token);
            setPassword('');
            void hold();
        } catch {
            setLoginError('Server unreachable. Try signing in again.');
        } finally { setLoginPending(false); }
    };

    const signOut = () => {
        if (tokenRef.current) {
            void fetch('/api/admin/logout', {
                method: 'POST', keepalive: true, headers: { Authorization: `Bearer ${tokenRef.current}` },
            }).catch(() => {});
        }
        clearLogin();
    };

    const reconcile = useCallback(async (): Promise<HostStatus | null> => {
        const requestNumber = ++pollNumber.current;
        try {
            const response = await requestAdmin('/api/admin/service-status');
            if (!response.ok && response.status !== 404) throw new Error();
            const body: unknown = response.ok ? await response.json() : null;
            if (isStatus(body)) {
                if (requestNumber !== pollNumber.current) return null;
                setStatus(previous => previous?.run_id === body.run_id && previous.sequence > body.sequence ? previous : body);
                if (body.services) setServices(body.services);
                if (body.input && 'index' in body.input) setInput(body.input.index ?? 'default');
                if (body.input?.channels) setChannels(body.input.channels);
                setReachable(true);
                setConfirmed(true);
                return body;
            }
            const legacyResponse = await request('/health');
            if (!legacyResponse.ok) throw new Error();
            const legacy: Health = await legacyResponse.json();
            if (requestNumber !== pollNumber.current) return null;
            setHealth(legacy);
            if (legacy.audio_device_index !== undefined) setInput(legacy.audio_device_index ?? 'default');
            if (legacy.audio_device_channels) setChannels(legacy.audio_device_channels);
            setReachable(true);
            setConfirmed(true);
            return null;
        } catch {
            if (requestNumber === pollNumber.current) setReachable(false);
            return null;
        }
    }, [requestAdmin, request]);

    const loadDevices = useCallback(async () => {
        setDevicesPending(true);
        setAudioError('');
        try {
            const response = await requestAdmin('/api/admin/audio-devices');
            if (!response.ok) throw new Error();
            const data = await response.json();
            setDevices(data.devices ?? []);
            setFiles(data.audio_files ?? []);
            if (data.active_device_index !== undefined) setInput(data.active_device_index ?? 'default');
            if (data.active_channels) setChannels(data.active_channels);
        } catch { setAudioError('Audio sources could not be loaded. Try refreshing them.'); }
        finally { setDevicesPending(false); }
    }, [requestAdmin]);

    const confirmPassphrase = useCallback((value: string) => {
        setActivePassphrase(value);
        setLastVerified(Date.now());
        setPassphraseState('current');
    }, []);

    const loadPassphrase = useCallback(async (): Promise<string | null> => {
        const request = ++passphraseRequest.current;
        setPassphraseState('checking');
        setShareStatus('');
        try {
            const response = await requestAdmin('/api/admin/token');
            if (!response.ok) throw new Error();
            const data = await response.json();
            if (request !== passphraseRequest.current) return null;
            if (typeof data.active_token !== 'string' || !data.active_token) throw new Error();
            confirmPassphrase(data.active_token);
            return data.active_token;
        } catch {
            if (request === passphraseRequest.current) {
                setActivePassphrase('');
                setPassphraseState('unavailable');
            }
            return null;
        }
    }, [confirmPassphrase, requestAdmin]);

    const signedIn = Boolean(token);
    useEffect(() => {
        if (!signedIn) return;
        void reconcile();
        void loadDevices();
        const polling = window.setInterval(() => void reconcile(), 2500);
        return () => window.clearInterval(polling);
    }, [signedIn, reconcile, loadDevices]);

    useEffect(() => {
        if (!signedIn || desk !== 'live') return;
        // Old Client Dashboard bookmarks now open the live workspace.
        const url = new URL(window.location.href);
        if (url.searchParams.get('desk') === 'audience') {
            url.searchParams.delete('desk');
            window.history.replaceState(window.history.state, '', url);
        }
        void loadPassphrase();
    }, [signedIn, desk, loadPassphrase]);

    useEffect(() => {
        if (!signedIn || desk !== 'live' || saving) return;
        const check = () => { if (document.visibilityState === 'visible') void loadPassphrase(); };
        document.addEventListener('visibilitychange', check);
        return () => document.removeEventListener('visibilitychange', check);
    }, [signedIn, desk, saving, loadPassphrase]);

    useEffect(() => {
        if (!more) return;
        document.getElementById('admin-menu')?.scrollIntoView?.({ block: 'nearest' });
        const close = (event: PointerEvent) => {
            if (event.target instanceof Node && !morePanel.current?.contains(event.target)) setMore(false);
        };
        document.addEventListener('pointerdown', close);
        return () => document.removeEventListener('pointerdown', close);
    }, [more]);

    const sample = typeof input === 'string' && input.startsWith('file:') ? input.slice(5) : '';
    useEffect(() => {
        setSampleUrl('');
        setSampleError('');
        setPlaying(false);
        if (!signedIn || !sample || desk !== 'live') return;
        let stopped = false;
        let url = '';
        const abort = new AbortController();
        void (async () => {
            try {
                const response = await requestAdmin(`/api/admin/samples/${encodeURIComponent(sample)}`, { signal: abort.signal });
                if (!response.ok) throw new Error();
                const blob = await response.blob();
                if (stopped) return;
                url = URL.createObjectURL(blob);
                setSampleUrl(url);
            } catch { if (!stopped) setSampleError('The selected sample could not be loaded for audition.'); }
        })();
        return () => {
            stopped = true;
            abort.abort();
            if (url) URL.revokeObjectURL(url);
        };
    }, [signedIn, desk, sample, requestAdmin]);

    const captionState = status?.captions?.caption_state ?? health.caption_state ?? (health.soniox_activated ? health.soniox_connected ? 'live' : 'starting' : 'standby');
    const active = status ? Boolean(status.service?.state === 'live' || status.service?.state === 'ending' || status.captions?.soniox_activated) : Boolean(health.soniox_activated);
    const activeName = status?.service?.name ?? 'Current service';
    // The booth prepares a service on its current Singapore date. A live
    // service keeps its original date even if it crosses midnight.
    const boothDay = singaporeDay.format(status?.observed_at ? status.observed_at * 1000 : Date.now());
    const serviceDay = active && status?.service?.day ? status.service.day : boothDay;
    const latestServices = services.length ? services : status?.services ?? NO_SERVICE;
    const serviceDateValue = new Date(`${serviceDay}T00:00:00+08:00`);
    // Suggest KU2 once KU1 finishes today, while respecting a manual choice
    // across status polls until the service starts or the booth day changes.
    const suggestKU2 = status?.service?.day === boothDay && status.service.name === 'KU1' && status.service.state === 'ended'
        && !status.service_day?.closed_at;
    const sessionSelection = serviceChoice?.day === boothDay ? serviceChoice.name : suggestKU2 ? 'KU2' : 'KU1';
    const selectedName = sessionSelection === 'Custom' ? customName.trim() : sessionSelection;
    useEffect(() => {
        if (active) setServiceChoice(undefined);
    }, [active]);
    const currentDeviceName = input === -1 ? 'Disabled' : sample || devices.find(device => device.index === input)?.name
        || status?.input?.name || (input === 'default' ? 'System default input' : 'Current input (unlisted)');
    const unlisted = typeof input === 'number' && input >= 0 && !devices.some(device => device.index === input);
    const age = (stamp?: number | null) => stamp ? Math.max(0, (status?.observed_at ?? Date.now() / 1000) - stamp) : null;
    const ageLabel = (stamp?: number | null) => {
        const seconds = age(stamp);
        return !reachable ? 'Unavailable' : seconds === null ? 'Waiting' : seconds < 60 ? `${seconds.toFixed(1)} s ago` : formatSingaporeTime(stamp);
    };
    const arrived = status?.audio_live ?? (status?.input?.last_frame_at ? (age(status.input.last_frame_at) ?? Infinity) < 5 : health.audio_live ?? false);
    const signal = status?.input?.signal === 'moving' || status?.input?.signal === true;
    const inputStatus = reachable === null ? 'Checking audio input…' : !reachable ? 'Audio status unavailable' : input === -1 ? 'Input disabled'
        : signal ? 'Signal moving' : status?.input?.signal === 'quiet' ? 'No signal'
            : status?.input?.signal === 'unavailable' ? 'Input unavailable' : arrived ? 'Audio arriving' : 'No recent audio';
    const inputColor = reachable === null ? 'text-harmoni-muted' : !reachable || input === -1 || status?.input?.signal === 'unavailable'
        ? 'text-harmoni-fault' : signal ? 'text-harmoni-live' : 'text-harmoni-caution';
    const outcomes = status?.recording_outcomes?.length ? status.recording_outcomes : status?.recording ? [status.recording] : [];
    const recordingName = (record: Recording) => record.service_name ??
        latestServices.find(service => service.service_id === record.service_id)?.name ?? activeName;
    const record = outcomes.find(item => item.service_id === status?.service?.service_id) ?? status?.recording;
    const faults = outcomes.filter(needsRecovery).sort((a, b) => Number(b.state === 'failed') - Number(a.state === 'failed'));
    const delayed = active && status?.provider?.delayed;
    const provider = status?.provider;
    const listeners = status?.active_clients ?? health.active_clients ?? 0;
    // Waiting audience members are already included in active_clients.
    const waiting = status?.active_clients != null ? status.waiting_clients : health.waiting_clients;
    const admins = status?.active_admins ?? health.active_admins ?? 0;
    const statusLabel = reachable === null ? 'Checking server' : !reachable ? 'Server offline'
        : status?.service?.state === 'ending' ? 'Finishing captions'
            : status?.service?.state === 'interrupted' ? 'Session interrupted'
                : delayed && captionState === 'live' ? 'Translation delayed'
                    : captionState === 'live' && status?.passages?.length === 0 ? 'Waiting for speech' : SERVICE_STATUS[captionState];
    const startProblem = reachable === false ? 'Reconnect to the host before starting captions.' : input === -1 ? 'Select an audio input before starting captions.'
        : !selectedName ? 'Enter a name for the custom service.' : devicesPending ? 'Checking audio input…' : '';
    const statusColor = reachable === false ? 'text-harmoni-fault' : !delayed && captionState === 'live' ? 'text-harmoni-live' : active ? 'text-harmoni-caution' : 'text-harmoni-muted';

    const changeDesk = (next: Desk) => {
        const url = new URL(window.location.href);
        if (next !== 'live') url.searchParams.set('desk', next);
        else url.searchParams.delete('desk');
        window.history.replaceState(window.history.state, '', url);
        setDesk(next);
        setMore(false);
        setShowAudio(false);
        if (next !== 'rehearsal') setRehearsalActive(false);
        if (next === 'live' && !saving) {
            setPassphraseState('checking');
            if (next === desk) void loadPassphrase();
        } else if (desk === 'live' && !saving) {
            passphraseRequest.current++;
            setActivePassphrase('');
            setPassphraseState('checking');
            setShareStatus('');
        }
        if (next !== 'live') audioRef.current?.pause();
        requestAnimationFrame(() => {
            // A sticky live toolbar otherwise covers the newly focused heading.
            document.documentElement.scrollTop = 0;
            (next === 'live' ? moreTrigger : contentHeading).current?.focus({ preventScroll: true });
        });
    };

    const prepare = async (name = selectedName): Promise<Service | null> => {
        if (!name || !reachable) return null;
        const prior = latestServices.find(service => service.name === name && service.day === serviceDay && service.state === 'prepared');
        if (prior) return prior;
        const response = await requestAdmin('/api/admin/services', json({ name, expected_sequence: status?.sequence }));
        if (!response.ok) throw new Error();
        const service: Service = await response.json();
        setServices(previous => [...previous.filter(item => item.service_id !== service.service_id), service]);
        return service;
    };

    const runCommand = async (command: SessionCommand) => {
        lastCommand.current = command;
        try {
            const response = await requestAdmin('/api/admin/session/toggle', json(command));
            if (!response.ok) {
                const body = await response.json().catch(() => ({}));
                if (response.status === 409) {
                    lastCommand.current = null;
                    await reconcile();
                    setCommandError('The service changed before your request was applied. Review the confirmed status and try again.');
                    return;
                }
                if (response.status === 503 && !command.active && typeof body.detail === 'string') {
                    await reconcile();
                    setCommandError(body.detail);
                    return;
                }
                if (response.status === 400 && typeof body.detail === 'string') {
                    lastCommand.current = null;
                    setCommandError(body.detail);
                    return;
                }
                throw new Error();
            }
            lastCommand.current = null;
            await reconcile();
        } catch {
            const known = await reconcile();
            if (known?.service?.service_id === command.service_id && (known?.service?.state === (command.active ? 'live' : 'ended'))) {
                lastCommand.current = null;
                return;
            }
            setCommandError(command.active ? 'The session could not be started. Check the confirmed status and try again.' : 'The session could not be ended. Check the confirmed status and try again.');
        }
    };

    const requestStart = async (review?: StartReview) => {
        const rehearsal = rehearsalActive || Boolean(status?.rehearsal_active);
        if (review && (active || !reachable || startProblem || review.runId !== status?.run_id || review.name !== selectedName
            || review.input !== input || (rehearsal && !review.rehearsal))) {
            setCommandError('The service or audio input changed. Check the current settings before starting.');
            return;
        }
        if (commandPending || !reachable || startProblem || active) return;
        if (!review && (sample || rehearsal)) {
            setConfirmation({ kind: 'start', name: selectedName, source: currentDeviceName,
                input, rehearsal, runId: status?.run_id });
            return;
        }
        setCommandPending(true);
        setCommandError('');
        try {
            const service = status ? await prepare() : null;
            const updated = status ? await reconcile() : null;
            if (status && (!service || !updated || updated.service?.state === 'live' || updated.run_id !== status.run_id)) {
                setCommandError('The host or service changed. Review the confirmed status before starting.');
                return;
            }
            if ((updated?.input && 'index' in updated.input && (updated.input.index ?? 'default') !== input)
                || (updated?.rehearsal_active && !review?.rehearsal)) {
                setCommandError('The production source or rehearsal changed. Check the current settings before starting.');
                return;
            }
            const before = updated ?? status;
            const previous = lastCommand.current;
            const action = previous?.active && previous.service_id === service?.service_id && previous.expected_sequence === before?.sequence ? previous.action_id : operationId();
            await runCommand({ active: true, service_id: service?.service_id, run_id: before?.run_id,
                expected_input: input === 'default' ? null : input, allow_end_rehearsal: review?.rehearsal ?? false,
                expected_sequence: before?.sequence, session_name: status ? undefined : `${serviceDay}-${selectedName}`, action_id: action });
        } catch {
            setCommandError('The session could not be prepared. Check the confirmed status and try again.');
        } finally { setCommandPending(false); }
    };

    const retryEnd = status?.service?.state === 'ending' && lastCommand.current?.active === false
        && status.service.service_id === lastCommand.current?.service_id;
    const requestEnd = () => {
        const previous = lastCommand.current;
        if (retryEnd && previous) {
            setCommandPending(true);
            setCommandError('');
            void runCommand(previous).finally(() => setCommandPending(false));
            return;
        }
        const action = previous?.active === false && previous.service_id === status?.service?.service_id && previous.expected_sequence === status?.sequence ? previous.action_id : operationId();
        setConfirmation({ kind: 'end', name: activeName, command: { active: false, service_id: status?.service?.service_id,
            run_id: status?.run_id, expected_sequence: status?.sequence, action_id: action } });
    };

    const applyDevice = async (value: string) => {
        setDevicesPending(true);
        setAudioError('');
        const index = value === 'default' ? null : value.startsWith('file:') ? value : Number(value);
        try {
            const response = await requestAdmin('/api/admin/audio-device', json({ device_index: index }));
            if (!response.ok) throw new Error();
            const data = await response.json();
            setInput(data.active_device_index ?? 'default');
            setChannels(data.active_channels ?? 1);
            await reconcile();
        } catch { setAudioError('The audio source could not be changed. Check the source and try again.'); }
        finally { setDevicesPending(false); }
    };

    const toggleSample = async () => {
        const audio = audioRef.current;
        if (!audio) return;
        if (!audio.paused) { audio.pause(); audio.muted = true; return; }
        setSampleError('');
        try { audio.muted = false; await audio.play(); }
        catch { audio.muted = true; setSampleError('The sample could not be played on this device.'); }
    };

    const applyPassphrase = async (value: string) => {
        const request = ++passphraseRequest.current;
        setSaving(true);
        setShareStatus('');
        try {
            const response = await requestAdmin('/api/admin/token', json({ new_token: value }));
            if (request !== passphraseRequest.current) return;
            if (!response.ok) throw new Error();
            confirmPassphrase(value);
            setPassphraseEdit(null);
            setShareStatus('Passphrase updated.');
        } catch {
            if (request !== passphraseRequest.current) return;
            const current = await loadPassphrase();
            if (current === value) {
                setPassphraseEdit(null);
                setShareStatus('Passphrase updated.');
            } else if (current) {
                setShareStatus('The change was not applied. The current passphrase is shown.');
            }
        } finally { setSaving(false); }
    };

    const copy = async (value: string, label: string) => {
        const request = passphraseRequest.current;
        try {
            await navigator.clipboard.writeText(value);
            if (request === passphraseRequest.current) setShareStatus(`${label} copied.`);
        } catch {
            if (request === passphraseRequest.current) setShareStatus(`Select the ${label.toLowerCase()} to copy it manually.`);
        }
    };

    const copyPassphrase = async () => {
        // Another operator may have changed the passphrase since the desk opened.
        const confirmed = await loadPassphrase();
        if (confirmed) await copy(confirmed, 'Passphrase');
    };

    const handleCaptionEvent = (payload: BroadcastEvent) => {
        if (payload.type === 'status' || payload.type === 'health') {
            setHealth(previous => ({ ...previous, ...payload }));
            if (payload.type === 'status') void reconcile();
        }
    };

    if (!signedIn) return <div className="min-h-[100dvh] bg-harmoni-shell text-harmoni-ivory">
        <Masthead busy={loginPending} unsaved={Boolean(password)} />
        <main className="mx-auto max-w-md px-4 py-10">
            <form onSubmit={signIn} className={`${PANEL} grid gap-4`}>
                <h1 className="text-2xl font-bold">Sign in to the Admin Dashboard</h1>
                <label className="grid gap-1 text-sm font-semibold">Admin password<input type="password" autoComplete="current-password" className={FIELD}
                    value={password} onChange={event => { setPassword(event.target.value); setLoginError(''); }} placeholder="Enter admin password"
                    aria-describedby="password-help" required disabled={loginPending} /></label>
                <p id="password-help" className="text-sm text-harmoni-muted">Use the password from <strong>Maintenance → Set access</strong> in the Harmoni Control Panel.</p>
                {loginError && <p className="text-sm text-harmoni-fault" role="alert">{loginError}</p>}
                <button type="submit" disabled={loginPending} className={PRIMARY}>{loginPending ? 'Signing in…' : 'Sign in'}</button>
            </form>
        </main>
    </div>;

    if (!confirmed) return <>
        <Masthead />
        <main className="mx-auto max-w-md px-4 py-10">
            <div className={PANEL} role="status">
                {reachable === false ? 'Waiting to reconnect to the host…' : 'Checking the current service…'}
            </div>
            <button className={`${ACTION} mt-3`} onClick={signOut}>Log out</button>
        </main>
    </>;

    return <div className="min-h-[100dvh] bg-harmoni-shell text-harmoni-ivory">
        <Masthead busy={saving || commandPending} unsaved={passphraseEdit !== null && passphraseEdit !== activePassphrase} />
        <main className="mx-auto max-w-[90rem] space-y-3 px-3 py-3 sm:px-5 lg:px-6">
            <div className={`${PANEL} grid grid-cols-[minmax(0,1fr)_auto] items-end gap-2 sm:grid-cols-[minmax(0,1fr)_auto_auto] sm:gap-x-3 ${active ? 'active-service-controls' : ''}`}>
                <div className="col-span-full flex min-w-0 flex-wrap items-end gap-x-4 gap-y-2 sm:col-span-1">
                    <div className="grid gap-1 text-xs font-semibold">
                        <span>Date <span className="font-normal text-harmoni-muted">(SGT)</span></span>
                        <time dateTime={serviceDay} className={`flex items-center text-base font-bold tabular-nums ${active ? 'min-h-7 sm:min-h-11' : 'min-h-11'}`}>
                            <span className="mr-1 hidden min-[430px]:inline">{serviceWeekday.format(serviceDateValue)},</span>
                            {serviceDate.format(serviceDateValue)}
                        </time>
                    </div>
                    {!active ? <>
                        <label className="grid min-w-0 flex-[1_1_7rem] gap-1 text-xs font-semibold sm:flex-none">Service<select aria-label="Service" value={sessionSelection} className={`${FIELD} w-full`} onChange={event => setServiceChoice({ day: boothDay, name: event.target.value })} disabled={commandPending || !reachable}>
                            <option value="KU1">KU 1</option><option value="KU2">KU 2</option><option value="Custom">Custom service</option>
                        </select></label>
                        {sessionSelection === 'Custom' && <label className="grid min-w-0 flex-[1_1_12rem] gap-1 text-xs font-semibold">Service name<input value={customName} className={FIELD} onChange={event => setCustomName(event.target.value)} maxLength={100} disabled={commandPending || !reachable} /></label>}
                    </> : <div className="grid min-w-0 flex-1 gap-1 text-xs font-semibold">
                        Service
                        <h1 title={activeName} className="flex min-h-7 items-center text-lg font-bold sm:min-h-11 sm:text-xl"><span className="line-clamp-2 break-words [overflow-wrap:anywhere]">{activeName}</span></h1>
                    </div>}
                </div>
                <button type="button" onClick={active ? requestEnd : () => void requestStart()} disabled={!reachable || commandPending || (status?.service?.state === 'ending' && !retryEnd) || (!active && Boolean(startProblem))}
                    aria-describedby={!active && startProblem ? 'start-problem' : undefined} className={active ? `${ACTION} text-harmoni-fault` : PRIMARY}>
                    {retryEnd && !commandPending ? 'Retry finalizing' : commandPending || status?.service?.state === 'ending' ? 'Confirming…' : active ? 'End session' : 'Start session'}
                </button>
                <div ref={morePanel} className="relative ml-auto shrink-0" onBlur={event => {
                    if (event.relatedTarget instanceof Node && !event.currentTarget.contains(event.relatedTarget)) setMore(false);
                }} onKeyDown={event => {
                    if (event.key === 'Escape' && more) { setMore(false); moreTrigger.current?.focus(); }
                }}>
                    <button ref={moreTrigger} type="button" className={ACTION} disabled={saving} aria-expanded={more} aria-controls={more ? 'admin-menu' : undefined} onClick={() => setMore(!more)}>More</button>
                    {more && <nav id="admin-menu" aria-label="Admin workspace" className="absolute right-0 top-full z-20 mt-2 grid max-h-[min(65dvh,calc(100dvh_-_11rem))] w-72 max-w-[calc(100vw_-_3rem)] gap-2 overflow-y-auto overscroll-contain rounded-xl border border-harmoni-border bg-harmoni-surface p-2 shadow-lg">
                        <div role="group" aria-label="Service" className="grid gap-1">
                            <p aria-hidden="true" className="px-3 text-xs font-bold text-harmoni-muted">Service</p>
                            <WorkspaceButton live current={desk === 'live'} inSession={active} onClick={() => changeDesk('live')}>Live service</WorkspaceButton>
                            <WorkspaceButton current={desk === 'rehearsal'} inSession={rehearsalActive} onClick={() => changeDesk('rehearsal')}>Private rehearsal</WorkspaceButton>
                        </div>
                        <div role="group" aria-label="Dashboards" className="grid gap-1 border-t border-harmoni-divider pt-2">
                            <WorkspaceButton current={desk === 'verifiers'} onClick={() => changeDesk('verifiers')}>Verifiers Dashboard</WorkspaceButton>
                        </div>
                        <div role="group" aria-label="Account" className="border-t border-harmoni-divider pt-2">
                            <button type="button" className={`${WORKSPACE_ACTION} border-transparent hover:bg-harmoni-inset`} onClick={signOut}>Log out</button>
                        </div>
                    </nav>}
                </div>
                <div className="col-span-full flex w-full flex-wrap items-center gap-x-3 gap-y-1 text-xs">
                    <p role="status" className={`font-semibold ${statusColor}`}><span aria-hidden="true">{captionState === 'live' && reachable && !delayed ? '● ' : reachable === false || delayed ? '! ' : '○ '}</span>{statusLabel}</p>
                    {active && <p className={`font-semibold ${recordingTone(reachable ? record?.state : undefined)}`}>
                        <span aria-hidden="true">{!reachable || !record || record.state === 'pending' ? '○ ' : needsRecovery(record) ? '! ' : '● '}</span>
                        {!reachable ? 'Recording unknown' : record ? recordingLabel(record.state, record.problem) : 'Recording status pending'}
                    </p>}
                    {!active && startProblem && <p id="start-problem" className="text-harmoni-caution">{startProblem}</p>}
                    {!active && status?.service?.state === 'ended' && <p className="text-harmoni-muted">{status.service.name} ended. {suggestKU2 && sessionSelection === 'KU2' ? 'Waiting for KU2.' : 'Hosting continues. Finish or stop hosting from the booth Control Panel.'}</p>}
                </div>
                {active && <div className="col-span-full flex w-full flex-wrap items-center gap-2 border-t border-harmoni-divider pt-1 text-xs">
                    <div className="min-w-0 flex-1">
                        <p className={`line-clamp-2 break-words font-semibold ${sample ? 'text-harmoni-caution' : inputColor}`}>
                            {sample ? `Test file · ${sample}` : 'Mixer input'} · {inputStatus}
                        </p>
                        <meter ref={compactMeter} className="block h-3 w-full" min={0} max={1} aria-label="Production input level" />
                    </div>
                    {desk === 'live' && <button type="button" className={`${ACTION} min-[700px]:hidden`} aria-controls="audio-details"
                        aria-expanded={showAudio} onClick={() => {
                            if (showAudio) audioRef.current?.pause();
                            setShowAudio(!showAudio);
                            if (!showAudio) requestAnimationFrame(() => document.getElementById('audio-details')?.scrollIntoView?.({ block: 'start' }));
                        }}>{showAudio ? 'Hide details' : 'Audio details'}</button>}
                </div>}
                {commandError && <p role="alert" className="col-span-full w-full text-sm text-harmoni-fault">{commandError}</p>}
            </div>
            {faults.length > 0 && <div role="alert" className={`${PANEL} space-y-1 text-sm`}>
                {faults.map(fault => <p className="break-words" key={fault.service_id}>
                    <strong className={recordingTone(fault.state)}>{!reachable && 'Last seen · '}{recordingName(fault)} · {recordingLabel(fault.state, fault.problem)}. </strong>
                    {recoveryGuide(fault)}
                </p>)}
            </div>}
            <div hidden={desk !== 'live'} aria-label="Live service" role="region" className={WORKSPACE_EDGE} data-in-session={active}>
                <div className="grid items-start gap-3 min-[700px]:grid-cols-[minmax(0,2fr)_minmax(17rem,1fr)] min-[700px]:grid-rows-[auto_1fr]">
                    {desk === 'live' && <section aria-labelledby="audience-heading" className={`${PANEL} min-[700px]:col-start-2 min-[700px]:row-start-1`}>
                        <div className="mb-2 flex flex-wrap items-center justify-between gap-x-2 gap-y-1">
                            <h2 id="audience-heading" className="text-lg font-bold">Audience passphrase</h2>
                            <p className="flex items-center gap-1 text-xs font-semibold tabular-nums text-harmoni-muted">
                                <svg aria-hidden="true" width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.8" strokeLinecap="round">
                                    <circle cx="9" cy="8" r="4" />
                                    <path d="M2 20v-1a4 4 0 0 1 4-4h6a4 4 0 0 1 4 4v1M16 4a4 4 0 0 1 0 8M19 15a4 4 0 0 1 3 4v1" />
                                </svg>
                                {reachable ? `${listeners} ${listeners === 1 ? 'listener' : 'listeners'}${waiting ? ` (${waiting} waiting)` : ''}` : 'Listeners unavailable'}
                            </p>
                        </div>
                        <div className="rounded-lg border border-harmoni-divider bg-harmoni-inset">
                            <div className="flex min-h-14 items-center justify-between gap-1 py-1 pl-3 pr-1">
                                {passphraseState === 'unavailable' ? <div className="flex flex-wrap items-center gap-2 py-1">
                                    <p role="alert" className="text-sm font-semibold text-harmoni-caution">Could not confirm the current passphrase. Check again before sharing.</p>
                                    <button type="button" className={ACTION} disabled={saving} onClick={() => void loadPassphrase()}>Check again</button>
                                </div> : <>
                                    {passphraseState === 'current' && !saving
                                        ? <code className="select-all break-all text-xl font-bold">{activePassphrase}</code>
                                        : <p className="text-sm text-harmoni-muted">{saving ? 'Applying…' : 'Checking passphrase…'}</p>}
                                    <CopyButton label="Copy passphrase" onClick={() => void copyPassphrase()} disabled={saving || passphraseState !== 'current'} />
                                </>}
                            </div>
                            <div className="flex items-center justify-between gap-1 border-t border-harmoni-divider pl-3 pr-1">
                                <a href={AUDIENCE_URL} aria-label="Open audience view" title={AUDIENCE_URL} target="_blank" rel="noreferrer"
                                    className={`inline-flex min-h-11 min-w-0 items-center gap-1 text-xs text-[var(--harmoni-link)] underline underline-offset-2 [overflow-wrap:anywhere] min-[360px]:text-sm min-[700px]:text-xs min-[1024px]:text-sm ${FOCUS}`}>
                                    {AUDIENCE_HOST}
                                    <svg aria-hidden="true" width="15" height="15" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.6">
                                        <path d="M4 12 12 4M4 4h8v8" />
                                    </svg>
                                </a>
                                <CopyButton label="Copy link" onClick={() => void copy(AUDIENCE_URL, 'Audience link')} />
                            </div>
                        </div>
                        {shareStatus && <p role="status" className="mt-2 text-sm font-semibold">{shareStatus}</p>}
                        <details className="-mb-3 open:mb-0">
                            <summary className={`cursor-pointer py-3 text-sm font-semibold text-[var(--harmoni-link)] ${FOCUS}`}>Change passphrase</summary>
                            {lastVerified && <p className="mb-2 text-xs text-harmoni-muted">Last confirmed {formatSingaporeTime(lastVerified)}</p>}
                            <form className="grid gap-2 border-t border-harmoni-divider pt-3" onSubmit={event => {
                                event.preventDefault();
                                if (passphraseState === 'current' && draftPassphrase.trim() && draftPassphrase.trim() !== activePassphrase) setConfirmation({ kind: 'passphrase', value: draftPassphrase.trim() });
                            }}>
                                <p className="text-sm text-harmoni-muted">The booth keeps this passphrase for future services. Applying a new one disconnects current listeners.</p>
                                <label className="grid gap-1 text-sm font-semibold">New passphrase<input className={FIELD} spellCheck={false} autoComplete="off" autoCapitalize="none" disabled={!reachable || saving || passphraseState !== 'current'}
                                    maxLength={128} value={passphraseState === 'current' ? draftPassphrase : passphraseEdit ?? ''} onChange={event => setPassphraseEdit(event.target.value)} /></label>
                                <div className="grid grid-cols-2 gap-2">
                                    <button type="button" className={ACTION} disabled={!reachable || saving || passphraseState !== 'current'} onClick={() => {
                                        const choose = (bank: string[]) => bank[Math.floor(Math.random() * bank.length)];
                                        setPassphraseEdit(`${choose(WORD_BANK_ADJ)}-${choose(WORD_BANK_NOUNS)}-${Math.floor(Math.random() * 99) + 1}`);
                                    }}>Generate</button>
                                    <button type="submit" className={PRIMARY} disabled={!reachable || saving || passphraseState !== 'current' || !draftPassphrase.trim() || draftPassphrase.trim() === activePassphrase}>{saving ? 'Applying…' : 'Apply'}</button>
                                </div>
                            </form>
                        </details>
                    </section>}
                    <div className="min-w-0 min-[700px]:col-start-1 min-[700px]:row-span-2 min-[700px]:row-start-1">
                        <LiveTranscription token={token} onAccessExpired={refresh} onEvent={handleCaptionEvent} visible={desk === 'live'} appearance={appearance} onAppearanceChange={updateAppearance}
                            snapshot={status ? { serviceId: status.service?.service_id, serviceName: status.service?.name, passages: status.passages, interim: status.interim, degraded: status.storage_pending || reachable === false } : undefined} />
                    </div>
                    <aside id="audio-details" className={`min-w-0 gap-3 min-[700px]:order-none min-[700px]:col-start-2 min-[700px]:row-start-2 min-[700px]:grid ${!active ? 'grid' : showAudio ? 'order-first grid' : 'hidden'}`}>
                        <section className={PANEL} aria-labelledby="audio-heading">
                            <div className="flex flex-wrap items-baseline justify-between gap-2">
                                <h2 id="audio-heading" className="text-lg font-bold">Audio input level</h2>
                                {!active && <span className={`text-xs font-semibold ${inputColor}`}><span aria-hidden="true">{reachable && signal ? '● ' : '○ '}</span>{inputStatus}</span>}
                            </div>
                            <p className="mt-1 text-xs text-harmoni-muted">{channels === 1 ? 'Mono' : `${channels} capture channels · ${Math.min(channels, 2)} monitored`}{status?.input?.sample_rate ? ` · ${status.input.sample_rate} Hz` : ''}</p>
                            <div className="mt-2">
                                <AudioVisualizer wsEndpoint={`${location.protocol === 'https:' ? 'wss:' : 'ws:'}//${location.host}/ws/admin/audio`} adminSessionToken={token}
                                    numChannels={Math.max(1, channels)} refreshAccess={refresh} compactMeter={compactMeter} />
                            </div>
                            <label className="mt-3 grid gap-1 text-xs font-semibold">Server audio source<select value={input} className={`${FIELD} w-full`} disabled={!reachable || devicesPending || commandPending} onChange={event => {
                                const value = event.target.value;
                                const label = event.target.selectedOptions[0]?.textContent ?? value;
                                if (active || value.startsWith('file:')) setConfirmation({ kind: 'device', value, name: label });
                                else void applyDevice(value);
                            }}>
                                <option value="default">System default input</option><option value={-1}>Disabled</option>
                                {unlisted && <option value={input}>Current input (unlisted)</option>}
                                {devices.some(device => device.index !== -1) && <optgroup label="Connected inputs">
                                    {devices.filter(device => device.index !== -1).map(device => <option key={device.index} value={device.index}>{device.name}</option>)}
                                </optgroup>}
                                {!!files.length && <optgroup label="Test recordings">{files.map(file => <option key={file} value={`file:${file}`}>{file}</option>)}</optgroup>}
                            </select></label>
                            <button type="button" className={`${ACTION} mt-2`} disabled={!reachable || devicesPending || commandPending} onClick={() => void loadDevices()}>Refresh audio sources</button>
                            {audioError && <p className="mt-2 text-sm text-harmoni-fault">{audioError}</p>}
                            {sample && <div className="mt-3 grid gap-2 border-t border-harmoni-divider pt-3">
                                <p className="text-xs text-harmoni-caution">This recording is selected as the production input. Choose Private rehearsal for isolated captions.</p>
                                <button type="button" className={ACTION} disabled={!sampleUrl} onClick={() => void toggleSample()}>{playing ? 'Stop playback' : 'Listen to sample'}</button>
                                {sampleUrl && <audio ref={audioRef} key={sampleUrl} src={sampleUrl} aria-label="Audio sample playback" className="w-full" controls muted playsInline
                                    preload="metadata" onPlay={() => setPlaying(true)} onPause={() => setPlaying(false)} onEnded={() => setPlaying(false)} />}
                                {sampleError && <p className="text-sm text-harmoni-fault">{sampleError}</p>}
                            </div>}
                            {!active && input !== -1 && reachable && !arrived && !signal && <p className="mt-2 text-xs text-harmoni-muted">Check the mixer meter before starting.</p>}
                        </section>
                        <section className={PANEL} aria-label="Host status">
                            <h2 className="text-lg font-bold">Host status</h2>
                            <dl className="mt-2 grid grid-cols-2 gap-y-1 text-sm">
                                <dt className="text-harmoni-muted">Last audio input</dt><dd>{ageLabel(status?.input?.last_frame_at)}</dd>
                                {active && provider && <>
                                    <dt className="text-harmoni-muted">Sent to provider</dt><dd>{ageLabel(provider.last_audio_sent_at)}</dd>
                                    <dt className="text-harmoni-muted">Last caption</dt><dd>{ageLabel(provider.last_caption_at)}</dd>
                                    {provider.audio_backlog_seconds != null && <><dt className="text-harmoni-muted">Queued audio</dt>
                                        <dd className={delayed ? 'text-harmoni-caution' : undefined}>{reachable ? `${provider.audio_backlog_seconds.toFixed(1)} s` : 'Unavailable'}</dd></>}
                                </>}
                                {outcomes.map(item => <div key={item.service_id} className="contents">
                                    <dt className="break-words text-harmoni-muted">{recordingName(item)} audio</dt>
                                    <dd className={recordingTone(reachable ? item.state : undefined)}>{reachable ? recordingLabel(item.state, item.problem) : 'Unavailable'}</dd>
                                </div>)}
                                {status?.service?.state === 'ended' && status.handoff && <>
                                    <dt className="text-harmoni-muted">Hosted transcript</dt><dd>{handoffLabel(status.handoff.text)}</dd>
                                    <dt className="text-harmoni-muted">Hosted reader access</dt><dd>{handoffLabel(status.handoff.eligibility)}</dd>
                                    <dt className="text-harmoni-muted">Hosted verifier clips</dt><dd>{handoffLabel(status.handoff.audio)}</dd>
                                </>}
                                <dt className="text-harmoni-muted">Connected admins</dt><dd>{reachable ? admins : 'Unavailable'}</dd>
                            </dl>
                        </section>
                        {outcomes.map(item => <RecordingDetails key={item.service_id} request={requestAdmin}
                            recording={item}
                            segments={status?.recordings?.filter(segment => segment.service_id === item.service_id) ?? []}
                            serviceName={recordingName(item)} />)}
                    </aside>
                </div>
            </div>
            {desk !== 'live' && <div ref={contentHeading} tabIndex={-1}
                className={`${FOCUS} ${desk === 'rehearsal' ? WORKSPACE_EDGE : ''}`} data-in-session={desk === 'rehearsal' ? rehearsalActive : undefined}>
                {desk === 'rehearsal' && <RehearsalDesk adminToken={token} audioFiles={files} currentSample={sample} mixerName={currentDeviceName} mixerDisabled={input === -1 || Boolean(sample)}
                    onActiveChange={setRehearsalActive}
                    samplesLoading={devicesPending} sampleError={audioError} refreshSamples={() => void loadDevices()} activeService={active ? activeName : undefined}
                    appearance={appearance} onAppearanceChange={updateAppearance} getAccessToken={async () => {
                        const credential = await refresh();
                        if (!credential) throw new Error();
                        return credential;
                    }} />}
                {desk === 'verifiers' && <VerifierAccess verifierOrigin={VERIFIER_URL} request={requestAdmin} />}
            </div>}
            {confirmation?.kind === 'start' && <Confirmation title={`Start ${confirmation.name} publicly with ${confirmation.source}?`}
                confirmLabel={`Start ${confirmation.name} publicly`} cancelLabel={confirmation.rehearsal ? 'Keep rehearsing' : 'Cancel'}
                onCancel={() => setConfirmation(null)} onConfirm={() => {
                    setConfirmation(null);
                    void requestStart(confirmation);
                }}>
                {confirmation.rehearsal && 'The private rehearsal will end. '}
                {String(confirmation.input).startsWith('file:') ? 'This test recording will be the source for public captions.' : 'The production input will supply public captions.'}
            </Confirmation>}
            {confirmation?.kind === 'end' && <Confirmation title={`End ${confirmation.name}?`} confirmLabel="End session" cancelLabel="Keep live" onCancel={() => setConfirmation(null)} onConfirm={() => {
                setConfirmation(null);
                setCommandPending(true);
                setCommandError('');
                void runCommand(confirmation.command).finally(() => setCommandPending(false));
            }}>Harmoni will finish the captions and save this service’s recording. Hosting continues.</Confirmation>}
            {confirmation?.kind === 'device' && <Confirmation title={`Use ${confirmation.name}?`} confirmLabel="Change input" onCancel={() => setConfirmation(null)} onConfirm={() => {
                setConfirmation(null);
                void applyDevice(confirmation.value);
            }}>{confirmation.value.startsWith('file:') ? 'This recording will go to the congregation when production is running. Use Private rehearsal for isolated captions.' : 'This changes the source for the current service.'}</Confirmation>}
            {confirmation?.kind === 'passphrase' && <Confirmation title="Apply the new audience passphrase?" confirmLabel="Apply passphrase" onCancel={() => setConfirmation(null)} onConfirm={() => {
                setConfirmation(null);
                void applyPassphrase(confirmation.value);
            }}>Current listeners will need to rejoin with the new passphrase.</Confirmation>}
        </main>
    </div>;
}
