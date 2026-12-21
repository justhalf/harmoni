import { useState } from 'react';
import { ACTION, PANEL, formatSingaporeTime, type RequestAdmin } from '../serviceDesk';

type SubtitleLanguage = 'id' | 'en';
interface SubtitleFiles {
    state: string;
    edition_id?: string;
    cursor?: number;
    artifacts?: Partial<Record<SubtitleLanguage, string>>;
}

export interface Recording {
    service_id?: string;
    service_name?: string;
    problem?: 'missing' | 'incomplete' | 'export' | null;
    retryable?: boolean;
    segment_id?: string;
    state: string;
    artifact?: string | null;
    error?: string | null;
    started_at?: number | null;
    ended_at?: number | null;
    subtitles?: SubtitleFiles | null;
}
export const needsRecovery = (record: Recording) =>
    ['failed', 'raw_recoverable', 'recoverable'].includes(record.state);

export function recoveryGuide(record: Recording): string {
    if (record.retryable) return 'Raw audio saved. Retry export in the booth Control Panel.';
    return 'Keep this PC on. Report a problem in the booth Control Panel.';
}

export function recordingTone(state?: string) {
    if (state === 'failed') return 'text-harmoni-fault';
    if (state && ['capturing', 'recording', 'ready', 'saved'].includes(state)) return 'text-harmoni-live';
    return 'text-harmoni-caution';
}

export const recordingLabel = (state?: string, problem?: Recording['problem']) => problem === 'missing' ? 'Recording missing'
    : problem === 'incomplete' ? 'Recording incomplete' : problem === 'export' ? 'Export interrupted' : ({
    capturing: 'Recording', recording: 'Recording', pending: 'Recording pending', finalizing: 'Finalizing',
    ready: 'Ready', saved: 'Ready', raw_recoverable: 'Export interrupted', recoverable: 'Export interrupted', failed: 'Recording failed',
}[state ?? ''] ?? 'No recording');

export default function RecordingDetails({ recording, segments, serviceName, request }: {
    recording: Recording; segments: Recording[]; serviceName?: string; request: RequestAdmin;
}) {
    const [downloading, setDownloading] = useState<SubtitleLanguage | null>(null);
    const [subtitleError, setSubtitleError] = useState('');
    const label = recordingLabel(recording.state, recording.problem);
    const mark = needsRecovery(recording) ? '!' : recording.state === 'pending' ? '○' : '●';
    const shortArtifact = recording.artifact?.split(/[\\/]/).pop();
    const subtitles = recording.subtitles;
    const download = async (language: SubtitleLanguage) => {
        const serviceId = recording.service_id;
        if (!serviceId || downloading || subtitles?.state !== 'ready') return;
        setDownloading(language);
        setSubtitleError('');
        try {
            const response = await request(`/api/admin/services/${encodeURIComponent(serviceId)}/subtitles/${language}`);
            if (!response.ok) throw new Error();
            const url = URL.createObjectURL(await response.blob());
            const link = document.createElement('a');
            link.href = url;
            link.download = subtitles.artifacts?.[language]?.split(/[\\/]/).pop() || `Harmoni-${language.toUpperCase()}.srt`;
            link.click();
            window.setTimeout(() => URL.revokeObjectURL(url), 1000);
        } catch {
            setSubtitleError('The saved subtitle file could not be downloaded. Check the host and try again.');
        } finally { setDownloading(null); }
    };
    return <details className={PANEL}>
        <summary className="cursor-pointer break-words font-bold">{serviceName} recording details</summary>
        <dl className="mt-2 grid gap-x-3 gap-y-1 text-sm sm:grid-cols-[auto_1fr]">
            <dt className="text-harmoni-muted">Service</dt><dd>{serviceName || 'Production service'}</dd>
            {recording.service_id && <><dt className="text-harmoni-muted">Service ID</dt><dd className="break-all font-mono">{recording.service_id}</dd></>}
            <dt className="text-harmoni-muted">Status</dt><dd className={recordingTone(recording.state)}><span aria-hidden="true">{mark} </span>{label}</dd>
            {recording.started_at != null && <><dt className="text-harmoni-muted">Capture started</dt><dd>{formatSingaporeTime(recording.started_at)}</dd></>}
            {recording.ended_at != null && <><dt className="text-harmoni-muted">Capture ended</dt><dd>{formatSingaporeTime(recording.ended_at)}</dd></>}
            {shortArtifact && <><dt className="text-harmoni-muted">Audio artifact</dt><dd className="break-all">{shortArtifact}</dd></>}
            <dt className="text-harmoni-muted">Subtitles</dt><dd>
                {subtitles?.state === 'ready' ? 'Saved for this service' : subtitles?.state === 'failed' ? 'Needs attention'
                    : subtitles ? 'Finalizing subtitle exports' : 'Live SRTs are available in Caption preview → Options.'}
            </dd>
            {subtitles?.edition_id && <><dt className="text-harmoni-muted">Subtitle edition</dt><dd className="break-all font-mono">{subtitles.edition_id}</dd></>}
            {subtitles?.cursor != null && <><dt className="text-harmoni-muted">Transcript cursor</dt><dd>{subtitles.cursor}</dd></>}

        </dl>
        {subtitles?.state === 'ready' && <div className="mt-2 flex flex-wrap gap-2">
            <button type="button" className={ACTION} disabled={downloading !== null || !subtitles.artifacts?.id} onClick={() => void download('id')}>
                {downloading === 'id' ? 'Downloading…' : 'Download saved Indonesian SRT'}
            </button>
            <button type="button" className={ACTION} disabled={downloading !== null || !subtitles.artifacts?.en} onClick={() => void download('en')}>
                {downloading === 'en' ? 'Downloading…' : 'Download saved English SRT'}
            </button>
        </div>}
        {subtitleError && <p role="alert" className="mt-2 text-sm text-harmoni-fault">{subtitleError}</p>}
        {segments.length > 0 && <ul aria-label="Recording segments" className="mt-3 grid gap-2 border-t border-harmoni-divider pt-2 text-sm">
            {[...segments].sort((a, b) => (a.started_at ?? 0) - (b.started_at ?? 0)).map((segment, index) => <li key={segment.segment_id ?? index}>
                <span className="font-semibold">Segment {index + 1}</span> · {recordingLabel(segment.state)}
                {segment.artifact && <span className="block break-all text-harmoni-muted">{segment.artifact.split(/[\\/]/).pop()}</span>}
            </li>)}
        </ul>}
        {needsRecovery(recording) && <p className={`mt-2 text-sm ${recordingTone(recording.state)}`}>{recoveryGuide(recording)}</p>}
        <p className="mt-2 text-sm text-harmoni-muted">Open the recording folder from the booth Control Panel.</p>
    </details>;
}
