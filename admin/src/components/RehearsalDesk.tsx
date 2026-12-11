import { useState } from 'react';
import LiveTranscription from './LiveTranscription';

interface RehearsalDeskProps {
    audioFiles: string[];
    currentSample: string;
    samplesLoading: boolean;
    sampleError: string;
    refreshSamples: () => void;
    getAccessToken: () => Promise<string>;
}

interface RehearsalRun {
    id: number;
    filename: string;
    token: string;
}

const focus = 'focus-visible:outline focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-harmoni-gold';

export default function RehearsalDesk({
    audioFiles, currentSample, samplesLoading, sampleError, refreshSamples, getAccessToken,
}: RehearsalDeskProps) {
    const [selectedSample, setSelectedSample] = useState('');
    const [run, setRun] = useState<RehearsalRun | null>(null);
    const [starting, setStarting] = useState(false);
    const [stopping, setStopping] = useState(false);
    const [finished, setFinished] = useState(false);
    const [startError, setStartError] = useState('');
    const running = run !== null && !finished;
    const fallbackSample = audioFiles.includes(currentSample) ? currentSample : audioFiles[0] ?? '';
    const filename = audioFiles.includes(selectedSample) ? selectedSample : fallbackSample;

    const startRehearsal = async () => {
        setStarting(true);
        setStartError('');
        try {
            const token = await getAccessToken();
            setFinished(false);
            setStopping(false);
            setRun(previous => ({ id: (previous?.id ?? 0) + 1, filename, token }));
        } catch {
            setStartError('Could not verify admin access. Try starting again.');
        } finally {
            setStarting(false);
        }
    };

    return (
        <main className="mx-auto max-w-[90rem] px-4 pb-8 pt-6 sm:px-6 sm:pt-8 lg:px-8">
            <div className="mb-5 sm:mb-7">
                <h1 className="font-serif text-4xl leading-tight sm:text-5xl">Private rehearsal</h1>
                <p className="mt-1 text-sm text-harmoni-muted">Rehearsal captions are visible only in this admin preview.</p>
            </div>
            <div className="grid items-start gap-4 sm:gap-5 lg:grid-cols-[minmax(0,23rem)_minmax(0,1fr)]">
                <section className="min-w-0 rounded-2xl border border-harmoni-border bg-harmoni-surface p-4 sm:p-5" aria-labelledby="rehearsal-sample-heading">
                    <h2 id="rehearsal-sample-heading" className="font-serif text-2xl">Test recording</h2>
                    <label htmlFor="rehearsal-sample" className="mb-2 mt-4 block text-sm font-medium">Sample recording</label>
                    <select
                        id="rehearsal-sample"
                        value={running ? run.filename : filename}
                        onChange={(event) => setSelectedSample(event.target.value)}
                        disabled={running || starting || samplesLoading || !audioFiles.length}
                        className={`min-h-11 w-full min-w-0 truncate rounded-lg border border-harmoni-border bg-harmoni-inset px-3 py-2 text-base disabled:opacity-60 ${focus}`}
                    >
                        {!audioFiles.length && <option value="">{samplesLoading ? 'Loading recordings…' : 'No sample recordings'}</option>}
                        {running && !audioFiles.includes(run.filename) && <option value={run.filename}>{run.filename}</option>}
                        {audioFiles.map(file => <option key={file} value={file}>{file}</option>)}
                    </select>
                    {sampleError && <p role="alert" className="mt-2 text-sm text-rose-300">{sampleError}</p>}
                    {!audioFiles.length && !samplesLoading && (
                        <button type="button" onClick={refreshSamples} className={`mt-2 min-h-11 rounded-lg px-2 text-sm font-semibold text-harmoni-gold hover:bg-white/10 ${focus}`}>
                            Refresh recordings
                        </button>
                    )}
                    <p className="mt-3 text-sm text-harmoni-muted">Starting a rehearsal plays the recording from the beginning.</p>
                    {running ? (
                        <button
                            type="button"
                            disabled={stopping}
                            onClick={() => setStopping(true)}
                            className={`mt-4 min-h-11 w-full rounded-lg border border-harmoni-gold bg-harmoni-inset px-4 py-2 text-sm font-bold text-harmoni-gold hover:bg-white/10 disabled:opacity-50 ${focus}`}
                        >
                            {stopping ? 'Ending rehearsal…' : 'End rehearsal'}
                        </button>
                    ) : (
                        <button
                            type="button"
                            disabled={starting || samplesLoading || !filename}
                            onClick={startRehearsal}
                            className={`mt-4 min-h-11 w-full rounded-lg bg-harmoni-gold px-4 py-2 text-sm font-bold text-harmoni-shell hover:bg-amber-200 disabled:opacity-50 ${focus}`}
                        >
                            {starting ? 'Verifying admin access…' : 'Start rehearsal'}
                        </button>
                    )}
                    {startError && <p role="alert" className="mt-3 text-sm text-rose-300">{startError}</p>}
                </section>
                <LiveTranscription
                    key={run?.id ?? 0}
                    rehearsal={{ request: run, stopping, onClose: () => setFinished(true) }}
                />
            </div>
        </main>
    );
}
