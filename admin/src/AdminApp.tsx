/**
 * AdminApp.tsx — GPBB Harmoni Admin Dashboard
 *
 * This is the top-level admin component. It handles:
 * - Admin authentication via POST /api/admin/login (session token flow)
 * - Real-time server health polling (5-second interval)
 * - Passphrase management (generate, edit, apply + kick clients)
 * - Audio device selection (triggering cooperative restart on the server)
 * - Soniox translation control with server-confirmed status
 *
 * Security note (Lesson #11): The login flow MUST await a 200 OK from the
 * server before setting isAuthenticated=true. A previous bug allowed any
 * non-empty password to bypass authentication entirely.
 */
import React, { useState, useEffect, useRef, useCallback } from 'react';
import AudioVisualizer from './components/AudioVisualizer';
import LiveTranscription, { type BroadcastEvent, type CaptionState } from './components/LiveTranscription';
import RehearsalDesk from './components/RehearsalDesk';

const API_ENDPOINT = '/api/admin/token';
const HEALTH_ENDPOINT = '/health';
const AUDIENCE_URL = 'https://harmoni-gpbb.justhalf.page';
const VERIFIER_URL = 'https://harmoni-verifier-gpbb.justhalf.page';

const PANEL = 'min-w-0 rounded-2xl border border-harmoni-border bg-harmoni-surface p-4 sm:p-5';
const FOCUS = 'focus-visible:outline focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-harmoni-gold';
const FIELD = `min-h-11 min-w-0 rounded-lg border border-harmoni-border bg-harmoni-inset px-3 py-2 text-base text-harmoni-ivory placeholder:text-harmoni-muted disabled:opacity-60 ${FOCUS}`;
const SECONDARY_ACTION = `inline-flex min-h-11 items-center justify-center rounded-lg border border-harmoni-border px-3 py-2 text-sm font-semibold text-harmoni-ivory transition-colors hover:bg-white/10 disabled:opacity-50 ${FOCUS}`;

interface DashboardHealth {
    online: boolean;
    clients: number;
    admins: number;
    active: boolean;
    audioLive: boolean;
    captionState?: CaptionState;
}

const DEFAULT_HEALTH: DashboardHealth = { online: false, clients: 0, admins: 0, active: false, audioLive: false };
const SERVICE_STATUS: Record<CaptionState, string> = {
    standby: 'Standby',
    starting: 'Starting translation',
    live: 'Live',
    reconnecting: 'Reconnecting translation',
    ended: 'Session ended',
};

const WORD_BANK_NOUNS = ['ocean', 'coffee', 'mountain', 'river', 'sky', 'forest', 'island'];
const WORD_BANK_ADJ = ['blue', 'morning', 'quiet', 'swift', 'deep', 'cool', 'bright'];

async function refreshAdminAccess(refreshToken: string): Promise<string | null> {
    const response = await fetch('/api/admin/refresh', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ refresh_token: refreshToken }),
    });
    if (!response.ok) return null;
    const { access_token } = await response.json();
    return typeof access_token === 'string' && access_token ? access_token : null;
}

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

export default function AdminApp() {
    const { requestWakeLock, releaseWakeLock } = useWakeLock();
    const [adminPassword, setAdminPassword] = useState('');
    const [adminSessionToken, setAdminSessionToken] = useState('');
    const [isAuthenticated, setIsAuthenticated] = useState(false);
    const [loginError, setLoginError] = useState('');
    const [showRehearsal, setShowRehearsal] = useState(false);

    const [stats, setStats] = useState(DEFAULT_HEALTH);
    const [serverReachable, setServerReachable] = useState<boolean | null>(null);
    const [sessionPending, setSessionPending] = useState(false);
    const [sessionError, setSessionError] = useState('');
    const statusRevisionRef = useRef(0);

    const [draftPassphrase, setDraftPassphrase] = useState('');
    const [activePassphrase, setActivePassphrase] = useState('');
    const [saveStatus, setSaveStatus] = useState<'idle' | 'saving' | 'saved' | 'error'>('idle');
    const [shareStatus, setShareStatus] = useState('');

    const [audioDevices, setAudioDevices] = useState<{ index: number | string, name: string }[]>([]);
    const [audioFiles, setAudioFiles] = useState<string[]>([]);
    const [selectedAudioDevice, setSelectedAudioDevice] = useState<number | string>('default');
    const [activeChannels, setActiveChannels] = useState(1);
    const [devicesPending, setDevicesPending] = useState(false);
    const [audioError, setAudioError] = useState('');
    const [audioPlaybackError, setAudioPlaybackError] = useState('');
    const [audioPlaybackMuted, setAudioPlaybackMuted] = useState(true);
    const audioPlaybackRef = useRef<HTMLAudioElement>(null);

    const toggleAudioPlayback = async () => {
        const audioEl = audioPlaybackRef.current;
        if (!audioEl) return;
        setAudioPlaybackError('');

        if (audioPlaybackMuted) {
            audioEl.muted = false;
            try {
                await audioEl.play();
                setAudioPlaybackMuted(false);
            } catch {
                audioEl.muted = true;
                setAudioPlaybackMuted(true);
                setAudioPlaybackError('The sample could not be played on this device.');
            }
        } else {
            audioEl.muted = true;
            audioEl.pause();
            setAudioPlaybackMuted(true);
        }
    };

    const [sessionNameSelection, setSessionNameSelection] = useState('KU1');
    const [customSessionName, setCustomSessionName] = useState('');

    const handleLogin = async (e: React.FormEvent) => {
        e.preventDefault();
        requestWakeLock();
        setLoginError('');
        if (adminPassword.trim() !== "") {
            try {
                // AUTH FLOW (Lesson #11): We POST the password to the server and
                // only grant access on a 200 OK with a valid session token. The
                // raw password is cleared from React state immediately after.
                const res = await fetch('/api/admin/login', {
                    method: 'POST',
                    headers: { 'Content-Type': 'application/json' },
                    body: JSON.stringify({ password: adminPassword })
                });

                if (res.ok) {
                    const data = await res.json();
                    if (data.access_token && data.refresh_token) {
                        const sToken = data.access_token;
                        setAdminSessionToken(sToken);

                        // Persist refresh token for auto-reconnects
                        localStorage.setItem('admin_refresh_token', data.refresh_token);

                        // SECURITY: Clear the raw password from React state. From this
                        // point forward, only the opaque session token is used for auth.
                        setAdminPassword('');

                        setIsAuthenticated(true);
                        // Immediately fetch dashboard data with the new token
                        fetchStats(sToken);
                        fetchInitialPassphrase(sToken);
                    } else {
                        setLoginError('Server returned unexpected format');
                    }
                } else {
                    setLoginError('Invalid Admin Password');
                }
            } catch (err) {
                setLoginError('Server unreachable');
            }
        }
    };

    /**
     * Intercepts 401 Unauthorized errors from fetch calls, attempts to refresh the access
     * token via the stored refresh token, and retries the original request if successful.
     */
    const fetchWithAuth = async (url: string, options: RequestInit = {}) => {
        let res = await fetch(url, options);

        if (res.status === 401) {
            const refreshToken = localStorage.getItem('admin_refresh_token');
            if (!refreshToken) {
                handleLogout();
                throw new Error("Session expired. No refresh token available.");
            }

            const newAccessToken = await refreshAdminAccess(refreshToken);
            if (newAccessToken) {
                // Update React state safely (if it hasn't unmounted)
                setAdminSessionToken(newAccessToken);

                // Retry the original request with the *new* token
                const newOptions = { ...options };
                if (newOptions.headers) {
                    (newOptions.headers as Record<string, string>)['Authorization'] = `Bearer ${newAccessToken}`;
                }
                return fetch(url, newOptions);
            } else {
                // Refresh failed (e.g. 12 hours expired or invalid)
                handleLogout();
                throw new Error("Session expired. Refresh failed.");
            }
        }

        return res;
    };

    const handleLogout = () => {
        setIsAuthenticated(false);
        setAdminSessionToken('');
        setServerReachable(null);
        setStats(DEFAULT_HEALTH);
        setDraftPassphrase('');
        setActivePassphrase('');
        setShareStatus('');
        setShowRehearsal(false);
        localStorage.removeItem('admin_refresh_token');
        releaseWakeLock();
    };

    useEffect(() => {
        // Auto-login if a refresh token exists on mount
        const attemptAutoLogin = async () => {
            const refreshToken = localStorage.getItem('admin_refresh_token');
            if (refreshToken) {
                try {
                    const token = await refreshAdminAccess(refreshToken);
                    if (token) {
                        setAdminSessionToken(token);
                        setIsAuthenticated(true);
                        requestWakeLock();
                        // Wait a moment and try connecting again, this time the
                        // parent component will eventually pass down the new token
                        fetchStats(token);
                        fetchInitialPassphrase(token);
                    } else {
                        localStorage.removeItem('admin_refresh_token');
                    }
                } catch (e) {
                    // Silently fail on network error, user can manually login when it's back
                    console.error("Auto-login failed:", e);
                }
            }
        };
        attemptAutoLogin();
    }, []);

    const getRehearsalAccessToken = async () => {
        const refreshToken = localStorage.getItem('admin_refresh_token');
        if (!refreshToken) throw new Error('Admin session expired');
        // The dashboard may have been idle past the current access token's expiry.
        const token = await refreshAdminAccess(refreshToken);
        if (localStorage.getItem('admin_refresh_token') !== refreshToken) {
            throw new Error('Admin session changed');
        }
        if (!token) {
            handleLogout();
            throw new Error('Admin session expired');
        }
        setAdminSessionToken(token);
        return token;
    };

    const fetchInitialPassphrase = async (sToken: string) => {
        try {
            const res = await fetchWithAuth('/api/admin/token', {
                headers: { 'Authorization': `Bearer ${sToken}` }
            });
            if (res.ok) {
                const data = await res.json();
                if (data.active_token) {
                    setActivePassphrase(data.active_token);
                    setDraftPassphrase(prev => prev === '' ? data.active_token : prev);
                }
            }
        } catch (e) {
            console.error("Failed to fetch initial passphrase", e);
        }
    };

    const fetchStats = async (sToken: string = adminSessionToken) => {
        if (!sToken) return;
        const statusRevision = statusRevisionRef.current;
        try {
            const res = await fetch(HEALTH_ENDPOINT);
            if (!res.ok) throw new Error("Server offline");
            const data = await res.json();
            const isCurrentStatus = statusRevision === statusRevisionRef.current;
            setStats(prev => ({
                ...prev,
                clients: data.active_clients ?? 0,
                admins: data.active_admins ?? 0,
                audioLive: data.audio_live ?? false,
                ...(isCurrentStatus && {
                    online: data.soniox_connected ?? false,
                    active: data.soniox_activated ?? false,
                    captionState: data.caption_state,
                }),
            }));
            setServerReachable(true);
            // Sync audio device from health poll (for multi-admin consistency)
            if (isCurrentStatus && data.audio_device_index !== undefined) {
                setSelectedAudioDevice(data.audio_device_index ?? 'default');
                setActiveChannels(data.audio_device_channels ?? 1);
            }
        } catch (e) {
            // Silently handle expected network failures when the server is down
            setServerReachable(false);
        }
    };

    const handleLiveTranscriptionEvent = (payload: BroadcastEvent) => {
        if (payload.type === 'status') {
            statusRevisionRef.current++;
            setStats(prev => ({
                ...prev,
                active: payload.soniox_activated ?? prev.active,
                online: payload.soniox_activated === false ? false : payload.soniox_connected ?? prev.online,
                captionState: payload.caption_state,
            }));
            // Sync audio device selection from other admins
            if (payload.audio_device_index !== undefined) {
                setSelectedAudioDevice(payload.audio_device_index ?? 'default');
                setActiveChannels(payload.audio_device_channels ?? 1);
            }
        } else if (payload.type === 'health') {
            setStats(prev => ({ ...prev, clients: payload.active_clients ?? prev.clients, admins: payload.active_admins ?? prev.admins }));
        }
    };

    const toggleSession = async () => {
        const newActiveState = !stats.active;
        setSessionPending(true);
        setSessionError('');
        let sessionNameToSend = '';
        if (newActiveState) {
            const dateStr = new Intl.DateTimeFormat('sv-SE').format(new Date());
            const baseName = sessionNameSelection === 'Custom' ? customSessionName.trim() : sessionNameSelection;
            sessionNameToSend = `${dateStr}-${baseName}`;
        }

        try {
            const res = await fetchWithAuth('/api/admin/session/toggle', {
                method: 'POST',
                headers: {
                    'Content-Type': 'application/json',
                    'Authorization': `Bearer ${adminSessionToken}`
                },
                body: JSON.stringify({ active: newActiveState, session_name: sessionNameToSend })
            });
            if (!res.ok) {
                const detail = res.status === 400 ? (await res.json().catch(() => null))?.detail : null;
                if (detail === 'Select an audio input before starting captions.') {
                    setSessionError(detail);
                    await fetchStats();
                    return;
                }
                throw new Error('Session update failed');
            }
            await fetchStats();
        } catch {
            setSessionError(newActiveState ? 'The session could not be started. Try again.' : 'The session could not be ended. Try again.');
        } finally {
            setSessionPending(false);
        }
    };

    const fetchAudioDevices = async () => {
        if (!adminSessionToken) return;
        const statusRevision = statusRevisionRef.current;
        setDevicesPending(true);
        setAudioError('');
        try {
            const res = await fetchWithAuth('/api/admin/audio-devices', {
                headers: { 'Authorization': `Bearer ${adminSessionToken}` }
            });
            if (!res.ok) throw new Error('Audio inputs unavailable');
            const data = await res.json();
            setAudioDevices(data.devices ?? []);
            setAudioFiles(data.audio_files ?? []);
            if (statusRevision === statusRevisionRef.current) {
                setSelectedAudioDevice(data.active_device_index ?? 'default');
                setActiveChannels(data.active_channels ?? 1);
            }
        } catch {
            setAudioError('Audio sources could not be loaded. Try refreshing them.');
        } finally {
            setDevicesPending(false);
        }
    };

    const handleAudioDeviceChange = async (e: React.ChangeEvent<HTMLSelectElement>) => {
        const value = e.target.value;
        const newDeviceIndex = value === 'default' ? null : value.startsWith('file:') ? value : Number(value);
        setDevicesPending(true);
        setAudioError('');

        try {
            const res = await fetchWithAuth('/api/admin/audio-device', {
                method: 'POST',
                headers: {
                    'Content-Type': 'application/json',
                    'Authorization': `Bearer ${adminSessionToken}`
                },
                body: JSON.stringify({ device_index: newDeviceIndex })
            });
            if (!res.ok) throw new Error('Audio input update failed');
            const data = await res.json();
            statusRevisionRef.current++;
            setSelectedAudioDevice(data.active_device_index ?? 'default');
            setActiveChannels(data.active_channels ?? 1);
            setStats(prev => ({ ...prev, audioLive: false }));
        } catch {
            setAudioError('The audio source could not be changed. Check the source and try again.');
        } finally {
            setDevicesPending(false);
        }
    };

    useEffect(() => {
        if (!isAuthenticated || !adminSessionToken) return;
        const interval = setInterval(() => fetchStats(adminSessionToken), 5000); // Poll health stats
        fetchAudioDevices();
        return () => clearInterval(interval);
    }, [isAuthenticated, adminSessionToken]);

    useEffect(() => {
        setAudioPlaybackMuted(true);
        setAudioPlaybackError('');
    }, [selectedAudioDevice]);

    const generateRandomPassphrase = () => {
        const adj = WORD_BANK_ADJ[Math.floor(Math.random() * WORD_BANK_ADJ.length)];
        const noun = WORD_BANK_NOUNS[Math.floor(Math.random() * WORD_BANK_NOUNS.length)];
        const num = Math.floor(Math.random() * 99) + 1;
        setDraftPassphrase(`${adj}-${noun}-${num}`);
    };

    const savePassphrase = async () => {
        const passphrase = draftPassphrase.trim();
        if (!passphrase || passphrase === activePassphrase || saveStatus === 'saving') return;
        setSaveStatus('saving');
        try {
            const res = await fetchWithAuth(API_ENDPOINT, {
                method: 'POST',
                headers: {
                    'Authorization': `Bearer ${adminSessionToken}`,
                    'Content-Type': 'application/json'
                },
                body: JSON.stringify({ new_token: passphrase })
            });
            if (res.ok) {
                setSaveStatus('saved');
                setActivePassphrase(passphrase);
                setDraftPassphrase(passphrase);
                setShareStatus('');
            } else {
                setSaveStatus('error');
            }
        } catch (e) {
            setSaveStatus('error');
        }
    };

    const copyToClipboard = async (value: string, label: string) => {
        try {
            await navigator.clipboard.writeText(value);
            setShareStatus(`${label} copied.`);
        } catch {
            setShareStatus(`Could not copy. Select the ${label.toLowerCase()} and copy it manually.`);
        }
    };

    if (!isAuthenticated) {
        return (
            <main className="grid min-h-[100dvh] place-items-center bg-harmoni-shell px-4 py-12 text-harmoni-ivory">
                <form onSubmit={handleLogin} className="w-full max-w-md rounded-2xl border border-harmoni-border bg-harmoni-surface p-6 sm:p-8">
                    <p className="text-sm font-semibold text-harmoni-gold">GPBB Harmoni</p>
                    <h1 className="mt-2 font-serif text-4xl leading-tight">Service desk</h1>
                    <p className="mt-3 text-sm leading-relaxed text-harmoni-muted">
                        Sign in to manage the live English captions for your service.
                    </p>
                    <label htmlFor="admin-password" className="mb-2 mt-6 block text-sm font-medium">Admin password</label>
                    <input
                        id="admin-password"
                        type="password"
                        autoComplete="current-password"
                        value={adminPassword}
                        onChange={(e) => setAdminPassword(e.target.value)}
                        placeholder="Enter Admin Password"
                        className={`${FIELD} w-full`}
                    />
                    {loginError && <p className="mt-3 text-sm text-rose-300" role="alert">{loginError}</p>}
                    <button
                        type="submit"
                        className={`mt-4 min-h-11 w-full rounded-lg bg-harmoni-gold px-4 py-2 text-sm font-bold text-harmoni-shell hover:bg-amber-200 ${FOCUS}`}
                    >
                        Sign in
                    </button>
                </form>
            </main>
        );
    }

    const isSample = typeof selectedAudioDevice === 'string' && selectedAudioDevice.startsWith('file:');
    const sampleFilename = isSample ? String(selectedAudioDevice).slice(5) : '';
    const isUnlistedDevice = typeof selectedAudioDevice === 'number' && selectedAudioDevice >= 0
        && !audioDevices.some(device => device.index === selectedAudioDevice);
    const canChangePassphrase = serverReachable && draftPassphrase.trim()
        && draftPassphrase.trim() !== activePassphrase && saveStatus !== 'saving';
    const audioInputDisabled = selectedAudioDevice === -1;
    const cannotStartSession = audioInputDisabled || (sessionNameSelection === 'Custom' && !customSessionName.trim());

    const captionState = stats.captionState ?? (stats.active ? (stats.online ? 'live' : 'starting') : 'standby');
    const serviceStatus = serverReachable === null ? 'Checking server'
        : !serverReachable ? 'Server offline'
            : SERVICE_STATUS[captionState];
    const statusColor = !serverReachable && serverReachable !== null ? 'text-rose-300'
        : captionState === 'live' ? 'text-harmoni-live'
            : stats.active ? 'text-harmoni-gold'
                : 'text-harmoni-muted';
    const inputStatus = !serverReachable ? 'Audio status unavailable'
        : audioInputDisabled ? 'Input disabled'
            : stats.audioLive ? 'Audio arriving'
                : 'No recent audio';

    return (
        <div className="min-h-[100dvh] bg-harmoni-shell text-harmoni-ivory">
            <header className="border-b border-harmoni-border bg-harmoni-inset">
                <div className="mx-auto flex max-w-[90rem] flex-wrap items-center justify-between gap-4 px-4 py-4 sm:px-6 lg:px-8">
                    <span className="font-serif text-xl text-harmoni-gold">GPBB Harmoni</span>
                    <nav aria-label="Admin workspace" className="order-last flex w-full flex-wrap gap-2 sm:order-none sm:w-auto">
                        <button
                            type="button"
                            aria-pressed={!showRehearsal}
                            onClick={() => setShowRehearsal(false)}
                            className={`${SECONDARY_ACTION} aria-pressed:border-harmoni-gold aria-pressed:text-harmoni-gold`}
                        >
                            Live service
                        </button>
                        <button
                            type="button"
                            aria-pressed={showRehearsal}
                            onClick={() => {
                                const audio = audioPlaybackRef.current;
                                if (audio && !audio.paused) audio.pause();
                                setAudioPlaybackMuted(true);
                                setShowRehearsal(true);
                            }}
                            className={`${SECONDARY_ACTION} aria-pressed:border-harmoni-gold aria-pressed:text-harmoni-gold`}
                        >
                            Private rehearsal
                        </button>
                    </nav>
                    <div className="flex flex-wrap gap-2">
                        {!showRehearsal && <a href="#audience-access" className={`${SECONDARY_ACTION} lg:hidden`}>Audience</a>}
                        <button type="button" onClick={handleLogout} className={SECONDARY_ACTION}>Log out</button>
                    </div>
                </div>
            </header>

            {showRehearsal && (
                <RehearsalDesk
                    audioFiles={audioFiles}
                    currentSample={sampleFilename}
                    samplesLoading={devicesPending}
                    sampleError={audioError}
                    refreshSamples={fetchAudioDevices}
                    getAccessToken={getRehearsalAccessToken}
                />
            )}
            <main hidden={showRehearsal} className="mx-auto max-w-[90rem] px-4 pb-8 pt-6 sm:px-6 sm:pt-8 lg:px-8">
                <div className="mb-5 flex flex-wrap items-end justify-between gap-4 sm:mb-7">
                    <div>
                        <h1 className="font-serif text-4xl leading-tight sm:text-5xl">Service desk</h1>
                        <p className="mt-1 text-sm text-harmoni-muted">Indonesian audio to English captions</p>
                    </div>
                    <div className={`inline-flex min-h-9 items-center gap-2 rounded-full border border-harmoni-border bg-harmoni-inset px-3 text-sm font-semibold ${statusColor}`} role="status">
                        <span className="h-2 w-2 shrink-0 rounded-full bg-current" aria-hidden="true" />
                        {serviceStatus}
                    </div>
                </div>

                <div className="grid items-start gap-4 sm:gap-5 lg:grid-cols-[minmax(0,23rem)_minmax(0,1fr)]">
                    <section className={PANEL} aria-labelledby="session-heading">
                        <h2 id="session-heading" className="font-serif text-2xl">Service session</h2>
                        <div className="mt-4">
                            <label htmlFor="session-name" className="mb-2 block text-sm font-medium">Service</label>
                            <select
                                id="session-name"
                                value={sessionNameSelection}
                                onChange={(e) => setSessionNameSelection(e.target.value)}
                                disabled={stats.active || !serverReachable || sessionPending}
                                className={`${FIELD} w-full`}
                            >
                                <option value="KU1">KU 1</option>
                                <option value="KU2">KU 2</option>
                                <option value="Custom">Custom service</option>
                            </select>
                            {sessionNameSelection === 'Custom' && (
                                <div className="mt-3">
                                    <label htmlFor="custom-session-name" className="mb-2 block text-sm font-medium">Service name</label>
                                    <input
                                        id="custom-session-name"
                                        type="text"
                                        value={customSessionName}
                                        onChange={(e) => setCustomSessionName(e.target.value)}
                                        disabled={stats.active || !serverReachable || sessionPending}
                                        className={`${FIELD} w-full`}
                                    />
                                </div>
                            )}
                        </div>
                        <button
                            type="button"
                            onClick={toggleSession}
                            disabled={!serverReachable || sessionPending || (!stats.active && cannotStartSession)}
                            aria-describedby={!stats.active && audioInputDisabled ? 'audio-input-required' : undefined}
                            className={`mt-4 min-h-11 w-full rounded-lg border px-4 py-2 text-sm font-bold transition-colors disabled:opacity-50 ${FOCUS} ${stats.active
                                ? 'border-rose-300/30 bg-rose-950/40 text-rose-200 hover:bg-rose-950/70'
                                : 'border-transparent bg-harmoni-gold text-harmoni-shell hover:bg-amber-200'}`}
                        >
                            {sessionPending ? 'Updating session…' : stats.active ? 'End session' : 'Start session'}
                        </button>
                        {!stats.active && audioInputDisabled && (
                            <p id="audio-input-required" className="mt-2 text-sm text-harmoni-muted">Select an audio input before starting captions.</p>
                        )}
                        {sessionError && <p className="mt-3 text-sm text-rose-300" role="alert">{sessionError}</p>}
                    </section>

                    <section className={`${PANEL} lg:col-start-1 lg:row-start-2`} aria-labelledby="audio-heading">
                        <div className="flex flex-wrap items-center justify-between gap-2">
                            <h2 id="audio-heading" className="font-serif text-2xl">Audio input</h2>
                            <span className={`text-xs font-semibold ${serverReachable && stats.audioLive && selectedAudioDevice !== -1 ? 'text-harmoni-live' : 'text-harmoni-muted'}`}>
                                {inputStatus}
                            </span>
                        </div>
                        <label htmlFor="audio-input" className="mb-2 mt-3 block text-sm font-medium">Server audio source</label>
                        <div className="flex gap-2">
                            <select
                                id="audio-input"
                                value={selectedAudioDevice}
                                onChange={handleAudioDeviceChange}
                                disabled={!serverReachable || devicesPending}
                                className={`${FIELD} flex-1 truncate`}
                            >
                                <option value="default">System default input</option>
                                <option value={-1}>Disabled</option>
                                {isUnlistedDevice && <option value={selectedAudioDevice}>Current input (unlisted)</option>}
                                {audioDevices.some(device => device.index !== -1) && (
                                    <optgroup label="Connected inputs">
                                        {audioDevices.filter(device => device.index !== -1).map(device => (
                                            <option key={device.index} value={device.index}>{device.name}</option>
                                        ))}
                                    </optgroup>
                                )}
                                {audioFiles.length > 0 && (
                                    <optgroup label="Test recordings">
                                        {audioFiles.map(file => (
                                            <option key={file} value={`file:${file}`}>{file}</option>
                                        ))}
                                    </optgroup>
                                )}
                            </select>
                            <button
                                type="button"
                                onClick={fetchAudioDevices}
                                disabled={!serverReachable || devicesPending}
                                className={SECONDARY_ACTION}
                                aria-label="Refresh audio sources"
                            >
                                Refresh
                            </button>
                        </div>
                        {audioError && <p className="mt-3 text-sm text-rose-300" role="alert">{audioError}</p>}
                        <div className="mt-3">
                            <AudioVisualizer
                                wsEndpoint={`${window.location.protocol === 'https:' ? 'wss:' : 'ws:'}//${window.location.host}/ws/admin/audio`}
                                adminSessionToken={adminSessionToken}
                                numChannels={isSample ? 1 : Math.max(1, activeChannels)}
                            />
                        </div>
                        {isSample && (
                            <div className="mt-3 space-y-2">
                                <div className="flex flex-wrap items-center gap-2">
                                    <button type="button" onClick={toggleAudioPlayback} className={SECONDARY_ACTION}>
                                        {audioPlaybackMuted ? 'Listen to sample' : 'Stop playback'}
                                    </button>
                                    <audio
                                        key={sampleFilename}
                                        ref={audioPlaybackRef}
                                        aria-label="Audio sample playback"
                                        playsInline
                                        loop
                                        muted={audioPlaybackMuted}
                                        src={`/audio_samples/${encodeURIComponent(sampleFilename)}`}
                                        className="h-9 min-w-0 max-w-full flex-1 basis-36"
                                        controls
                                        preload="metadata"
                                        onVolumeChange={(e) => setAudioPlaybackMuted(e.currentTarget.muted)}
                                    />
                                </div>
                                {audioPlaybackError && <p className="text-sm text-rose-300" role="alert">{audioPlaybackError}</p>}
                            </div>
                        )}
                    </section>

                    <div className="min-w-0 lg:sticky lg:top-5 lg:col-start-2 lg:row-span-3 lg:row-start-1">
                        <LiveTranscription sessionToken={activePassphrase} onEvent={handleLiveTranscriptionEvent} visible={!showRehearsal} />
                    </div>

                    <section id="audience-access" className={`${PANEL} scroll-mt-4 lg:col-start-1 lg:row-start-3`} aria-labelledby="audience-heading">
                        <div className="flex flex-wrap items-baseline justify-between gap-x-3 gap-y-1">
                            <h2 id="audience-heading" className="font-serif text-2xl">Audience access</h2>
                            <span className="text-xs text-harmoni-muted">
                                {serverReachable ? `${stats.clients} ${stats.clients === 1 ? 'listener' : 'listeners'} · ${stats.admins} ${stats.admins === 1 ? 'admin' : 'admins'}` : 'Connection counts unavailable'}
                            </span>
                        </div>
                        <div className="mt-4 flex flex-wrap gap-2">
                            <a href={AUDIENCE_URL} target="_blank" rel="noopener noreferrer" className={SECONDARY_ACTION}>
                                Open audience view
                            </a>
                            <button type="button" onClick={() => copyToClipboard(AUDIENCE_URL, 'Audience link')} className={SECONDARY_ACTION}>Copy link</button>
                        </div>
                        <a href={AUDIENCE_URL} target="_blank" rel="noopener noreferrer" className={`mt-2 block break-all text-xs text-harmoni-muted underline decoration-harmoni-border underline-offset-4 hover:text-harmoni-ivory ${FOCUS}`}>
                            {AUDIENCE_URL}
                        </a>
                        <div className="mt-4 rounded-lg border border-harmoni-border bg-harmoni-inset p-3">
                            <p className="text-xs font-semibold text-harmoni-muted">Current passphrase</p>
                            <div className="mt-2 flex flex-wrap items-center justify-between gap-2">
                                <code className="min-w-0 break-all text-base font-semibold text-harmoni-gold">{activePassphrase || 'Unavailable'}</code>
                                <button
                                    type="button"
                                    onClick={() => copyToClipboard(activePassphrase, 'Passphrase')}
                                    disabled={!activePassphrase}
                                    className={SECONDARY_ACTION}
                                >
                                    Copy passphrase
                                </button>
                            </div>
                        </div>
                        {shareStatus && <p className="mt-2 text-sm text-harmoni-muted" role="status">{shareStatus}</p>}
                        <details className="mt-4">
                            <summary className={`cursor-pointer text-sm font-semibold text-harmoni-ivory ${FOCUS}`}>Change passphrase</summary>
                            <form onSubmit={(e) => { e.preventDefault(); void savePassphrase(); }} className="mt-3 space-y-3">
                                <p className="text-sm leading-relaxed text-harmoni-muted">Applying a new passphrase disconnects current listeners.</p>
                                <label htmlFor="draft-passphrase" className="sr-only">New passphrase</label>
                                <input
                                    id="draft-passphrase"
                                    type="text"
                                    autoComplete="off"
                                    autoCapitalize="none"
                                    spellCheck={false}
                                    value={draftPassphrase}
                                    onChange={(e) => { setDraftPassphrase(e.target.value); setSaveStatus('idle'); }}
                                    disabled={!serverReachable || saveStatus === 'saving'}
                                    className={`${FIELD} w-full font-mono`}
                                />
                                <div className="flex flex-wrap gap-2">
                                    <button
                                        type="button"
                                        onClick={() => { generateRandomPassphrase(); setSaveStatus('idle'); }}
                                        disabled={!serverReachable || saveStatus === 'saving'}
                                        className={SECONDARY_ACTION}
                                    >
                                        Generate
                                    </button>
                                    <button type="submit" disabled={!canChangePassphrase} className={SECONDARY_ACTION}>
                                        {saveStatus === 'saving' ? 'Applying…' : 'Apply'}
                                    </button>
                                </div>
                                {saveStatus === 'saved' && <p className="text-sm text-harmoni-live" role="status">Passphrase updated.</p>}
                                {saveStatus === 'error' && <p className="text-sm text-rose-300" role="alert">The passphrase could not be updated.</p>}
                            </form>
                        </details>
                        <a href={VERIFIER_URL} target="_blank" rel="noopener noreferrer" className={`mt-4 inline-flex min-h-11 items-center text-sm text-harmoni-muted underline decoration-harmoni-border underline-offset-4 hover:text-harmoni-ivory ${FOCUS}`}>
                            Open testing verifier
                        </a>
                    </section>
                </div>
            </main>
        </div>
    );
}
