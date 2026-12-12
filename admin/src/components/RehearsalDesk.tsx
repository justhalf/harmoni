import { useEffect, useRef, useState } from 'react';
import LiveTranscription, { type BroadcastEvent, type RehearsalSource } from './LiveTranscription';
import { ACTION, FIELD, PANEL, PRIMARY, type Appearance } from '../serviceDesk';
import useRehearsalMeter from './useRehearsalMeter';

interface RehearsalDeskProps {
    audioFiles: string[];
    currentSample: string;
    mixerName: string;
    mixerDisabled: boolean;
    samplesLoading: boolean;
    sampleError: string;
    activeService?: string;
    appearance: Appearance;
    onAppearanceChange: (theme: Appearance) => void;
    refreshSamples: () => void;
    adminToken: string;
    getAccessToken: () => Promise<string>;
    onActiveChange?: (active: boolean) => void;
}

interface RehearsalRun {
    id: number;
    source: RehearsalSource;
    token: string;
}

export default function RehearsalDesk({
    audioFiles, currentSample, mixerName, mixerDisabled, samplesLoading, sampleError, activeService,
    appearance, onAppearanceChange, refreshSamples, adminToken, getAccessToken, onActiveChange,
}: RehearsalDeskProps) {
    const [mode, setMode] = useState<'mixer' | 'file'>(mixerDisabled ? 'file' : 'mixer');
    const [selectedSample, setSelectedSample] = useState('');
    const [run, setRun] = useState<RehearsalRun | null>(null);
    const [starting, setStarting] = useState(false);
    const [stopping, setStopping] = useState(false);
    const [finished, setFinished] = useState(false);
    const [error, setError] = useState('');
    const [meter, setMeter] = useState<Pick<BroadcastEvent, 'level' | 'signal'> | null>(null);
    const [connected, setConnected] = useState(false);
    const [ended, setEnded] = useState(false);
    const running = run !== null && !finished;
    const fallbackSample = audioFiles.includes(currentSample) ? currentSample : audioFiles[0] ?? '';
    const filename = audioFiles.includes(selectedSample) ? selectedSample : fallbackSample;
    const sampleMode = mode === 'file';
    const sourceMissing = sampleMode ? !filename || samplesLoading : mixerDisabled;
    const preview = useRehearsalMeter(
        !starting && !running && !activeService && !sourceMissing, mode, sampleMode ? filename : '', adminToken, getAccessToken,
    );
    const notifyActive = useRef(onActiveChange);
    notifyActive.current = onActiveChange;
    useEffect(() => () => notifyActive.current?.(false), []);

    const startRehearsal = async () => {
        if (starting || activeService || sourceMissing) return;
        setStarting(true);
        setError('');
        setMeter(null);
        setEnded(false);
        setConnected(false);
        try {
            const token = await getAccessToken();
            const source: RehearsalSource = mode === 'mixer' ? { type: 'mixer' } : { type: 'file', sample_id: filename };
            setFinished(false);
            setStopping(false);
            setRun(previous => ({ id: (previous?.id ?? 0) + 1, source, token }));
        } catch {
            setError('Could not verify admin access. Try starting again.');
        } finally {
            setStarting(false);
        }
    };
    const reading = running && !ended ? meter : preview;
    const meterStatus = preview?.detail ?? (
        reading?.signal === 'moving' ? 'Signal moving' : reading?.signal === 'quiet' ? 'No signal'
            : reading?.signal === 'unavailable' ? 'Input level unavailable'
                : reading?.signal === 'reconnecting' ? 'Reconnecting input meter…'
                    : preview || (running && !ended) ? sampleMode ? 'Waiting for recording audio' : 'Waiting for mixer audio'
                        : 'Rehearsal input idle'
    );

    return <section aria-labelledby="rehearsal-heading" className="space-y-3">
        <div>
            <h1 id="rehearsal-heading" className="text-xl font-bold">Private rehearsal</h1>
            <p className="text-sm text-harmoni-muted">Rehearsal captions are visible only in this admin preview.</p>
        </div>
        <div className="grid items-start gap-3 min-[700px]:grid-cols-[minmax(0,2fr)_minmax(14rem,1fr)]">
            <LiveTranscription key={run?.id ?? 0} appearance={appearance} onAppearanceChange={onAppearanceChange}
                onEvent={event => {
                    if (event.type === 'meter') setMeter({ level: event.level, signal: event.signal });
                    if (event.type === 'status' && event.caption_state === 'live') {
                        setConnected(true);
                        notifyActive.current?.(true);
                    }
                    if (event.type === 'error' || event.caption_state === 'ended') {
                        setEnded(true);
                        notifyActive.current?.(false);
                    }
                }} rehearsal={{ request: run, stopping, onClose: () => {
                    setFinished(true);
                    notifyActive.current?.(false);
                } }} />
            <section className={`${PANEL} order-first min-[700px]:order-none`} aria-labelledby="rehearsal-source-heading">
                <h2 id="rehearsal-source-heading" className="text-lg font-bold">Rehearsal source</h2>
                <label className="mt-3 grid gap-1 text-sm font-semibold">Source<select className={FIELD} value={mode} onChange={event => setMode(event.target.value as typeof mode)} disabled={running || starting}>
                    <option value="mixer">Same as Live</option>
                    <option value="file">Prerecorded file</option>
                </select></label>
                {sampleMode ? <>
                    <label className="mt-3 grid gap-1 text-sm font-semibold">Sample recording<select className={FIELD}
                        value={filename} onChange={event => setSelectedSample(event.target.value)} disabled={running || starting || samplesLoading || !audioFiles.length}>
                        {!audioFiles.length && <option value="">{samplesLoading ? 'Loading recordings…' : 'No sample recordings'}</option>}
                        {audioFiles.map(file => <option value={file} key={file}>{file}</option>)}
                    </select></label>
                    {sampleError && <p className="mt-2 text-sm text-harmoni-fault">{sampleError}</p>}
                    <button type="button" onClick={refreshSamples} disabled={running || starting || samplesLoading} className={`${ACTION} mt-2`}>Refresh recordings</button>
                    <p className="mt-2 text-sm text-harmoni-muted">The recording starts from the beginning.</p>
                </> : <p className="mt-2 text-sm text-harmoni-muted">{mixerDisabled ? 'Select a booth input in the live desk before rehearsing with the mixer.' : mixerName}</p>}
                <div className="mt-3 space-y-1 border-t border-harmoni-divider pt-2">
                    <p className="text-sm font-semibold">
                        {stopping && running ? 'Stopping rehearsal…' : running && !ended ? connected ? 'Rehearsal running' : 'Connecting rehearsal…' : activeService ? 'Preview unavailable' : 'Input preview'}
                    </p>
                    <label className="sr-only" htmlFor="private-level">Private audio input level</label>
                    <meter className="block w-full" id="private-level" max={1} min={0} value={reading?.level ?? 0} />
                    <p className="text-xs text-harmoni-muted" aria-live="polite">{meterStatus}</p>
                </div>
                {activeService && <p className="mt-2 text-sm text-harmoni-caution">{activeService} is live. End the live session before starting a rehearsal.</p>}
                {running ? <button type="button" onClick={() => setStopping(true)} disabled={stopping || ended} className={`${ACTION} mt-3 w-full`}>
                    {stopping || ended ? 'Ending rehearsal…' : 'End rehearsal'}
                </button> : <button type="button" onClick={() => void startRehearsal()}
                    disabled={starting || Boolean(activeService) || sourceMissing} className={`${PRIMARY} mt-3 w-full`}>
                    {starting ? 'Verifying admin access…' : 'Start rehearsal'}
                </button>}
                {error && <p role="alert" className="mt-3 text-sm text-harmoni-fault">{error}</p>}
            </section>
        </div>
    </section>;
}
