import { useCallback, useEffect, useRef, useState, type FormEvent, type ReactNode } from 'react';
import AudioVisualizer from './components/AudioVisualizer';
import Confirmation from './components/Confirmation';
import LiveTranscription, { type BroadcastEvent, type CaptionState, type Passage } from './components/LiveTranscription';
import RecordingDetails, { recordingLabel, type Recording } from './components/RecordingDetails';
import RehearsalDesk from './components/RehearsalDesk';
import VerifierAccess from './components/VerifierAccess';
import { ACTION, FIELD, FOCUS, PANEL, PRIMARY, SINGAPORE, formatSingaporeTime, json, operationId, type Appearance, type RequestAdmin, type Service } from './serviceDesk';
import { configuredVerifierUrl } from './verifierAccess';
import brand from '../../shared/brand/assets/harmoni-lockup-night.svg';

const AUDIENCE_URL = 'https://harmoni-gpbb.justhalf.page';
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
    services?: Service[];
    observed_at?: number;
    captions?: BroadcastEvent;
    input?: HostInput;
    passages?: Passage[];
    interim?: { id?: string; en?: string } | null;
    recording?: Recording | null;
    recordings?: Recording[];
    handoff?: { text: string; eligibility: string; audio: string };
    active_clients?: number;
    active_admins?: number;
    audio_live?: boolean;
    admission?: boolean | string;
    storage_pending?: boolean;
}
interface Health extends BroadcastEvent { audio_live?: boolean }
interface SessionCommand { active: boolean; service_id?: string; run_id?: string; expected_sequence?: number; session_name?: string; action_id: string }
type Desk = 'live' | 'rehearsal' | 'audience' | 'verifiers';
type ConfirmationState = { kind: 'end'; command: SessionCommand; name: string } | { kind: 'passphrase'; value: string } | { kind: 'device'; value: string; name: string };

const isStatus = (value: unknown): value is HostStatus => typeof value === 'object' && value !== null
    && 'run_id' in value && typeof value.run_id === 'string' && 'sequence' in value && typeof value.sequence === 'number';
const today = () => new Intl.DateTimeFormat('sv-SE', { timeZone: SINGAPORE }).format(new Date());
const humanDay = (day: string) => new Intl.DateTimeFormat('en-SG', { timeZone: SINGAPORE, dateStyle: 'full' }).format(new Date(`${day}T00:00:00+08:00`));
const initialDesk = (): Desk => new URL(window.location.href).searchParams.get('desk') === 'verifiers' ? 'verifiers' : 'live';

function Masthead({ children }: { children?: ReactNode }) {
    return <header className="bg-harmoni-masthead text-harmoni-on-masthead">
        <div className="mx-auto flex min-h-12 max-w-[90rem] items-center gap-2 px-3 sm:gap-3 sm:px-5 lg:px-6">
            <img src={brand} alt="Harmoni" width="107" height="24" className="h-6 w-auto shrink-0" />
            <span className="shrink-0 border-l border-current/30 pl-2 text-xs font-semibold sm:pl-3 sm:text-sm">Service desk</span>
            {children}
        </div>
    </header>;
}

function WorkspaceButton({ children, current, inSession = false, onClick }: {
    children: ReactNode; current: boolean; inSession?: boolean; onClick: () => void;
}) {
    const style = inSession
        ? 'border-harmoni-primary bg-harmoni-primary text-harmoni-on-primary'
        : current ? 'border-harmoni-border bg-harmoni-surface' : 'border-transparent hover:bg-harmoni-surface';
    return <button type="button" aria-current={current ? 'page' : undefined} data-in-session={inSession}
        className={`${WORKSPACE_ACTION} ${style}`} onClick={onClick}>
        <span>{children}</span>
        {inSession ? <span className="shrink-0 rounded border border-current px-1.5 py-0.5 text-xs">In session</span>
            : current && <span aria-hidden="true">✓</span>}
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

export default function AdminApp() {
    const [appearance, setAppearance] = useState<Appearance>(() => {
        const stored = localStorage.getItem(THEME_KEY);
        return stored === 'day' || stored === 'night' ? stored : 'system';
    });
    const updateAppearance = (value: Appearance) => {
        document.documentElement.dataset.harmoniTheme = value;
        localStorage.setItem(THEME_KEY, value);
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
    const morePanel = useRef<HTMLDivElement>(null);
    const moreTrigger = useRef<HTMLButtonElement>(null);
    const contentHeading = useRef<HTMLDivElement>(null);
    const [confirmation, setConfirmation] = useState<ConfirmationState | null>(null);
    const [status, setStatus] = useState<HostStatus | null>(null);
    const [health, setHealth] = useState<Health>({});
    const [reachable, setReachable] = useState<boolean | null>(null);
    const pollNumber = useRef(0);
    const [services, setServices] = useState<Service[]>([]);
    const [sessionSelection, setSessionSelection] = useState('KU1');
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
        localStorage.removeItem(SESSION_KEY);
        localStorage.removeItem('harmoni-transcription-v1');
        applyToken('');
        pollNumber.current++;
        setStatus(null);
        setHealth({});
        setReachable(null);
        setServices([]);
        setDesk(initialDesk());
        setRehearsalActive(false);
        setMore(false);
        setConfirmation(null);
        setActivePassphrase('');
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
        const handle = localStorage.getItem(SESSION_KEY);
        if (!handle) return Promise.resolve(null);
        const request = (async () => {
            const response = await fetch('/api/admin/refresh', json({ refresh_token: handle }));
            if (localStorage.getItem(SESSION_KEY) !== handle) return null;
            if (response.status === 401 || response.status === 403) {
                clearLogin('Admin session expired. Sign in again.');
                return null;
            }
            if (!response.ok) throw new Error('Admin sign-in check unavailable');
            const data = await response.json();
            if (typeof data.access_token !== 'string' || !data.access_token) throw new Error('Invalid admin response');
            if (typeof data.refresh_token === 'string') localStorage.setItem(SESSION_KEY, data.refresh_token);
            applyToken(data.access_token);
            return data.access_token as string;
        })();
        refreshInFlight.current = request;
        void request.finally(() => { if (refreshInFlight.current === request) refreshInFlight.current = null; }).catch(() => {});
        return request;
    }, [applyToken, clearLogin]);

    const requestAdmin: RequestAdmin = useCallback(async (path, options = {}) => {
        const send = (value: string) => {
            const headers = new Headers(options.headers);
            headers.set('Authorization', `Bearer ${value}`);
            return fetch(path, { ...options, headers, cache: 'no-store' });
        };
        const response = await send(tokenRef.current);
        if (response.status !== 401) return response;
        const fresh = await refresh();
        return fresh ? send(fresh) : response;
    }, [refresh]);

    useEffect(() => { void refresh().catch(() => {}); }, [refresh]);

    const signIn = async (event: FormEvent) => {
        event.preventDefault();
        if (loginPending || !password.trim()) return;
        setLoginError('');
        setLoginPending(true);
        try {
            const response = await fetch('/api/admin/login', json({ password }));
            if (response.status === 401 || response.status === 403) {
                setLoginError('Invalid admin password.');
                return;
            }
            if (!response.ok) throw new Error();
            const data = await response.json();
            if (!data.access_token || !data.refresh_token) throw new Error();
            localStorage.setItem(SESSION_KEY, data.refresh_token);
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
                return body;
            }
            const legacyResponse = await fetch('/health');
            if (!legacyResponse.ok) throw new Error();
            const legacy: Health = await legacyResponse.json();
            if (requestNumber !== pollNumber.current) return null;
            setHealth(legacy);
            if (legacy.audio_device_index !== undefined) setInput(legacy.audio_device_index ?? 'default');
            if (legacy.audio_device_channels) setChannels(legacy.audio_device_channels);
            setReachable(true);
            return null;
        } catch {
            if (requestNumber === pollNumber.current) setReachable(false);
            return null;
        }
    }, [requestAdmin]);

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

    const loadPassphrase = useCallback(async (): Promise<string | null> => {
        const request = ++passphraseRequest.current;
        try {
            const response = await requestAdmin('/api/admin/token');
            if (!response.ok) return null;
            const data = await response.json();
            if (request !== passphraseRequest.current || typeof data.active_token !== 'string') return null;
            setActivePassphrase(data.active_token);
            return data.active_token;
        } catch { return null; }
    }, [requestAdmin]);

    const signedIn = Boolean(token);
    useEffect(() => {
        if (!signedIn) return;
        void reconcile();
        void loadDevices();
        void loadPassphrase();
        const polling = window.setInterval(() => void reconcile(), 2500);
        return () => window.clearInterval(polling);
    }, [signedIn, reconcile, loadDevices, loadPassphrase]);

    useEffect(() => {
        if (!more) return;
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

    useEffect(() => {
        const day = status?.service?.day ?? today();
        if (status?.service?.name === 'KU1' && status.service.state === 'ended'
            && !services.some(service => service.day === day && service.name === 'KU2' && service.state === 'ended')) {
            setSessionSelection(previous => previous === 'KU1' ? 'KU2' : previous);
        }
    }, [status?.service, services]);

    const captionState = status?.captions?.caption_state ?? health.caption_state ?? (health.soniox_activated ? health.soniox_connected ? 'live' : 'starting' : 'standby');
    const active = status ? Boolean(status.service?.state === 'live' || status.service?.state === 'ending' || status.captions?.soniox_activated) : Boolean(health.soniox_activated);
    const activeName = status?.service?.name ?? 'Current service';
    const selectedName = sessionSelection === 'Custom' ? customName.trim() : sessionSelection;
    const serviceDay = active ? status?.service?.day ?? today() : today();
    const latestServices = services.length ? services : status?.services ?? NO_SERVICE;
    const preparedService = latestServices.find(service => service.name === selectedName && service.day === serviceDay && service.state === 'prepared');
    const currentDeviceName = input === -1 ? 'Disabled' : sample || devices.find(device => device.index === input)?.name
        || status?.input?.name || (input === 'default' ? 'System default input' : 'Current input (unlisted)');
    const unlisted = typeof input === 'number' && input >= 0 && !devices.some(device => device.index === input);
    const arrived = status?.audio_live ?? (status?.input?.last_frame_at ? Date.now() / 1000 - status.input.last_frame_at < 5 : health.audio_live ?? false);
    const signal = status?.input?.signal === 'moving' || status?.input?.signal === true;
    const inputStatus = !reachable ? 'Audio status unavailable' : input === -1 ? 'Input disabled'
        : signal ? 'Signal moving' : status?.input?.signal === 'quiet' ? 'No signal'
            : status?.input?.signal === 'unavailable' ? 'Input unavailable' : arrived ? 'Audio arriving' : 'No recent audio';
    const records = status?.recordings?.filter(recording => recording.service_id === status.service?.service_id) ?? [];
    const record = status?.recording ?? null;
    const listeners = status?.active_clients ?? health.active_clients ?? 0;
    const admins = status?.active_admins ?? health.active_admins ?? 0;
    const statusLabel = reachable === null ? 'Checking server' : !reachable ? 'Server offline'
        : status?.service?.state === 'ending' ? 'Finishing captions'
            : status?.service?.state === 'interrupted' ? 'Session interrupted'
                : captionState === 'live' && status?.passages?.length === 0 ? 'Waiting for speech' : SERVICE_STATUS[captionState];
    const startProblem = reachable === false ? 'Reconnect to the host before starting captions.' : input === -1 ? 'Select an audio input before starting captions.'
        : !selectedName ? 'Enter a name for the custom service.' : devicesPending ? 'Checking audio input…' : '';
    const statusColor = reachable === false ? 'text-harmoni-fault' : captionState === 'live' ? 'text-harmoni-live' : active ? 'text-harmoni-caution' : 'text-harmoni-muted';

    const changeDesk = (next: Desk) => {
        const url = new URL(window.location.href);
        if (next === 'verifiers') url.searchParams.set('desk', 'verifiers');
        else url.searchParams.delete('desk');
        window.history.replaceState(window.history.state, '', url);
        setDesk(next);
        setMore(false);
        if (next !== 'rehearsal') setRehearsalActive(false);
        if (next === 'audience') void loadPassphrase();
        if (next !== 'live') audioRef.current?.pause();
        requestAnimationFrame(() => {
            if (next === 'live') moreTrigger.current?.focus();
            else contentHeading.current?.focus();
        });
    };

    const prepare = async (name = selectedName): Promise<Service | null> => {
        if (!name || !reachable) return null;
        const prior = latestServices.find(service => service.name === name && service.day === today() && service.state === 'prepared');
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

    const requestStart = async () => {
        if (commandPending || !reachable || startProblem) return;
        setCommandPending(true);
        setCommandError('');
        try {
            const service = status ? await prepare() : null;
            const updated = status ? await reconcile() : null;
            if (status && (!service || !updated || updated.service?.state === 'live' || updated.run_id !== status.run_id)) {
                setCommandError('The host or service changed. Review the confirmed status before starting.');
                return;
            }
            const before = updated ?? status;
            const previous = lastCommand.current;
            const action = previous?.active && previous.service_id === service?.service_id && previous.expected_sequence === before?.sequence ? previous.action_id : operationId();
            await runCommand({ active: true, service_id: service?.service_id, run_id: before?.run_id,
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
        passphraseRequest.current++;
        setSaving(true);
        setShareStatus('');
        try {
            const response = await requestAdmin('/api/admin/token', json({ new_token: value }));
            if (!response.ok) throw new Error();
            passphraseRequest.current++;
            setActivePassphrase(value);
            setPassphraseEdit(null);
            setShareStatus('Passphrase updated.');
        } catch {
            if (await loadPassphrase() === value) {
                setPassphraseEdit(null);
                setShareStatus('Passphrase updated.');
            } else {
                setShareStatus('The passphrase change could not be confirmed. The last confirmed passphrase is shown.');
            }
        }
        finally { setSaving(false); }
    };

    const copy = async (value: string, label: string) => {
        try { await navigator.clipboard.writeText(value); setShareStatus(`${label} copied.`); }
        catch { setShareStatus(`Select the ${label.toLowerCase()} to copy it manually.`); }
    };

    const handleCaptionEvent = (payload: BroadcastEvent) => {
        if (payload.type === 'status' || payload.type === 'health') {
            setHealth(previous => ({ ...previous, ...payload }));
            if (payload.type === 'status') void reconcile();
        }
    };

    if (!signedIn) return <div className="min-h-[100dvh] bg-harmoni-shell text-harmoni-ivory">
        <Masthead />
        <main className="mx-auto max-w-md px-4 py-10">
            <form onSubmit={signIn} className={`${PANEL} grid gap-4`}>
                <h1 className="text-2xl font-bold">Sign in to the service desk</h1>
                <label className="grid gap-1 text-sm font-semibold">Admin password<input type="password" autoComplete="current-password" className={FIELD}
                    value={password} onChange={event => setPassword(event.target.value)} placeholder="Enter Admin Password" required disabled={loginPending} /></label>
                {loginError && <p className="text-sm text-harmoni-fault" role="alert">{loginError}</p>}
                <button type="submit" disabled={loginPending} className={PRIMARY}>{loginPending ? 'Signing in…' : 'Sign in'}</button>
            </form>
        </main>
    </div>;

    return <div className="min-h-[100dvh] bg-harmoni-shell text-harmoni-ivory">
        <Masthead><span className="min-w-0 truncate text-xs opacity-90 sm:text-sm">{desk === 'rehearsal' && rehearsalActive
            ? 'Private rehearsal · In session' : active ? `${activeName} · ${statusLabel}` : statusLabel}</span></Masthead>
        <main className="mx-auto max-w-[90rem] space-y-3 px-3 py-3 sm:px-5 lg:px-6">
            <div className={`${PANEL} flex flex-wrap items-end justify-between gap-2`}>
                <div className="flex min-w-0 flex-wrap items-end gap-2 sm:gap-3">
                    {!active ? <>
                        <label className="grid gap-1 text-xs font-semibold">Service<select aria-label="Service" value={sessionSelection} className={FIELD} onChange={event => setSessionSelection(event.target.value)} disabled={commandPending || !reachable}>
                            <option value="KU1">KU 1</option><option value="KU2">KU 2</option><option value="Custom">Custom service</option>
                        </select></label>
                        {sessionSelection === 'Custom' && <label className="grid min-w-0 gap-1 text-xs font-semibold">Service name<input value={customName} className={FIELD} onChange={event => setCustomName(event.target.value)} maxLength={120} disabled={commandPending || !reachable} /></label>}
                    </> : <div className="min-w-0 py-1">
                        <h1 className="break-words text-xl font-bold">{activeName}</h1>
                        <p className={`text-xs font-semibold ${record ? 'text-harmoni-live' : 'text-harmoni-muted'}`}><span aria-hidden="true">{record ? '● ' : '○ '}</span>{record ? recordingLabel(record.state) : 'Recording status pending'}</p>
                    </div>}
                    <button type="button" onClick={active ? requestEnd : () => void requestStart()} disabled={!reachable || commandPending || (status?.service?.state === 'ending' && !retryEnd) || (!active && Boolean(startProblem))}
                        aria-describedby={!active && startProblem ? 'start-problem' : undefined} className={active ? `${ACTION} border-harmoni-fault text-harmoni-fault` : PRIMARY}>
                        {retryEnd && !commandPending ? 'Retry finalizing' : commandPending || status?.service?.state === 'ending' ? 'Confirming…' : active ? 'End session' : 'Start session'}
                    </button>
                </div>
                <div ref={morePanel} className="relative ml-auto shrink-0" onKeyDown={event => {
                    if (event.key === 'Escape' && more) { setMore(false); moreTrigger.current?.focus(); }
                }}>
                    <button ref={moreTrigger} type="button" className={ACTION} aria-expanded={more} aria-controls={more ? 'admin-menu' : undefined} onClick={() => setMore(!more)}>More</button>
                    {more && <nav id="admin-menu" aria-label="Admin workspace" className="absolute right-0 top-full z-20 mt-2 grid max-h-[65dvh] w-64 max-w-[calc(100vw_-_2rem)] gap-2 overflow-y-auto rounded-lg border border-harmoni-border bg-harmoni-inset p-2 shadow-lg">
                        <div role="group" aria-label="Service" className="grid gap-1">
                            <p aria-hidden="true" className="px-3 text-xs font-bold text-harmoni-muted">Service</p>
                            <WorkspaceButton current={desk === 'live'} inSession={active} onClick={() => changeDesk('live')}>Live service</WorkspaceButton>
                            <WorkspaceButton current={desk === 'rehearsal'} inSession={rehearsalActive} onClick={() => changeDesk('rehearsal')}>Private rehearsal</WorkspaceButton>
                        </div>
                        <div role="group" aria-label="Dashboards" className="grid gap-1 border-t border-harmoni-divider pt-2">
                            <p aria-hidden="true" className="px-3 text-xs font-bold text-harmoni-muted">Dashboards</p>
                            <WorkspaceButton current={desk === 'audience'} onClick={() => changeDesk('audience')}>Client Dashboard</WorkspaceButton>
                            <WorkspaceButton current={desk === 'verifiers'} onClick={() => changeDesk('verifiers')}>Verifiers Dashboard</WorkspaceButton>
                        </div>
                        <div role="group" aria-label="Account" className="border-t border-harmoni-divider pt-2">
                            <button type="button" className={`${WORKSPACE_ACTION} border-transparent hover:bg-harmoni-surface`} onClick={signOut}>Log out</button>
                        </div>
                    </nav>}
                </div>
                <div className="flex w-full flex-wrap gap-x-4 gap-y-1 text-xs">
                    <p role="status" className={`font-semibold ${statusColor}`}><span aria-hidden="true">{captionState === 'live' && reachable ? '● ' : reachable === false ? '! ' : '○ '}</span>{statusLabel}</p>
                    <p className="text-harmoni-muted">{humanDay(serviceDay)} · Singapore</p>
                    {!active && startProblem && <p id="start-problem" className="text-harmoni-caution">{startProblem}</p>}
                    {!active && status?.service?.state === 'ended' && <p className="text-harmoni-muted">{status.service.name} ended. Hosting continues. Finish or stop hosting from the booth Control Panel.</p>}
                </div>
                {commandError && <p role="alert" className="w-full text-sm text-harmoni-fault">{commandError}</p>}
            </div>
            <div hidden={desk !== 'live'} aria-label="Live service" role="region" className={WORKSPACE_EDGE} data-in-session={active}>
                <div className="grid items-start gap-3 min-[700px]:grid-cols-[minmax(0,2fr)_minmax(14rem,1fr)]">
                    <LiveTranscription token={token} onAccessExpired={refresh} onEvent={handleCaptionEvent} visible={desk === 'live'} appearance={appearance} onAppearanceChange={updateAppearance}
                        snapshot={status ? { serviceId: status.service?.service_id, serviceName: status.service?.name, passages: status.passages, interim: status.interim, degraded: status.storage_pending || reachable === false } : undefined} />
                    <aside className="grid min-w-0 gap-3">
                        <section className={PANEL} aria-labelledby="audio-heading">
                            <div className="flex flex-wrap items-baseline justify-between gap-2">
                                <h2 id="audio-heading" className="text-lg font-bold">Audio input level</h2>
                                <span className={`text-xs font-semibold ${signal || arrived ? 'text-harmoni-live' : 'text-harmoni-muted'}`}><span aria-hidden="true">{signal || arrived ? '● ' : '○ '}</span>{inputStatus}</span>
                            </div>
                            <p className="mt-1 text-xs text-harmoni-muted">{channels === 1 ? 'Mono' : `${channels} capture channels · ${Math.min(channels, 2)} monitored`}{status?.input?.sample_rate ? ` · ${status.input.sample_rate} Hz` : ''}</p>
                            <div className="mt-2">
                                <AudioVisualizer wsEndpoint={`${location.protocol === 'https:' ? 'wss:' : 'ws:'}//${location.host}/ws/admin/audio`} adminSessionToken={token}
                                    numChannels={sample ? 1 : Math.max(1, channels)} refreshAccess={refresh} />
                            </div>
                            <label className="mt-3 grid gap-1 text-xs font-semibold">Server audio source<select value={input} className={`${FIELD} w-full`} disabled={!reachable || devicesPending} onChange={event => {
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
                            <button type="button" className={`${ACTION} mt-2`} disabled={!reachable || devicesPending} onClick={() => void loadDevices()}>Refresh audio sources</button>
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
                                <dt className="text-harmoni-muted">Caption provider</dt><dd className={statusColor}>{statusLabel}</dd>
                                <dt className="text-harmoni-muted">Recording</dt><dd>{recordingLabel(record?.state)}</dd>
                                {status?.service?.state === 'ended' && status.handoff && <>
                                    <dt className="text-harmoni-muted">Hosted transcript</dt><dd>{status.handoff.text}</dd>
                                    <dt className="text-harmoni-muted">Hosted reader access</dt><dd>{status.handoff.eligibility}</dd>
                                    <dt className="text-harmoni-muted">Hosted verifier clips</dt><dd>{status.handoff.audio}</dd>
                                </>}
                                <dt className="text-harmoni-muted">Connections</dt><dd>{reachable ? `${listeners} ${listeners === 1 ? 'listener' : 'listeners'} · ${admins} ${admins === 1 ? 'admin' : 'admins'}` : 'Unavailable'}</dd>
                            </dl>
                            {status?.input?.last_frame_at != null && <p className="mt-2 text-xs text-harmoni-muted">Last audio frame {formatSingaporeTime(status.input.last_frame_at)}</p>}
                        </section>
                        {record && <RecordingDetails key={record.service_id} request={requestAdmin} recording={record} segments={records} serviceName={latestServices.find(service => service.service_id === record.service_id)?.name ?? status?.service?.name} />}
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
                {desk === 'verifiers' && <VerifierAccess selectedServiceId={active ? status?.service?.service_id : preparedService?.service_id}
                    services={latestServices} verifierOrigin={VERIFIER_URL} request={requestAdmin} prepare={prepare} />}
                {desk === 'audience' && <section aria-labelledby="audience-heading" className={`${PANEL} max-w-2xl`}>
                    <h2 id="audience-heading" className="text-xl font-bold">Client Dashboard</h2>
                    <div className="mt-3 flex flex-wrap gap-2">
                        <a href={AUDIENCE_URL} target="_blank" rel="noreferrer" className={ACTION}>Open audience view</a>
                        <button type="button" onClick={() => void copy(AUDIENCE_URL, 'Audience link')} className={ACTION}>Copy link</button>
                    </div>
                    <a href={AUDIENCE_URL} target="_blank" rel="noreferrer" className={`mt-2 block break-all text-sm underline ${FOCUS}`}>{AUDIENCE_URL}</a>
                    <div className="mt-4 rounded-lg border border-harmoni-divider bg-harmoni-inset p-3">
                        <p className="text-sm font-bold">Current passphrase</p>
                        <div className="mt-2 flex flex-wrap items-center gap-3">
                            <code className="select-all break-all font-semibold">{activePassphrase || 'Unavailable'}</code>
                            <button type="button" className={ACTION} onClick={() => void copy(activePassphrase, 'Passphrase')} disabled={!activePassphrase}>Copy passphrase</button>
                        </div>
                    </div>
                    <details className="mt-4">
                        <summary className={`cursor-pointer text-sm font-bold ${FOCUS}`}>Change passphrase</summary>
                        <form className="mt-3 grid gap-2" onSubmit={event => {
                            event.preventDefault();
                            if (draftPassphrase.trim() && draftPassphrase.trim() !== activePassphrase) setConfirmation({ kind: 'passphrase', value: draftPassphrase.trim() });
                        }}>
                            <p className="text-sm text-harmoni-muted">The booth keeps this passphrase for future services. Applying a new one disconnects current listeners.</p>
                            <label className="grid gap-1 text-sm font-semibold">New passphrase<input className={FIELD} spellCheck={false} autoComplete="off" autoCapitalize="none" disabled={!reachable || saving}
                                value={draftPassphrase} onChange={event => setPassphraseEdit(event.target.value)} /></label>
                            <div className="flex gap-2">
                                <button type="button" className={ACTION} disabled={!reachable || saving} onClick={() => {
                                    const choose = (bank: string[]) => bank[Math.floor(Math.random() * bank.length)];
                                    setPassphraseEdit(`${choose(WORD_BANK_ADJ)}-${choose(WORD_BANK_NOUNS)}-${Math.floor(Math.random() * 99) + 1}`);
                                }}>Generate</button>
                                <button type="submit" className={PRIMARY} disabled={!reachable || saving || !draftPassphrase.trim() || draftPassphrase.trim() === activePassphrase}>{saving ? 'Applying…' : 'Apply'}</button>
                            </div>
                        </form>
                    </details>
                    {shareStatus && <p role="status" className="mt-2 text-sm">{shareStatus}</p>}
                </section>}
            </div>}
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
