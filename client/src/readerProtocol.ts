export type ReaderPhase = 'auth' | 'waiting' | 'live' | 'ended' | 'pending';
export type Language = 'id' | 'en';
export type FlagLanguage = Language | 'both' | null;

export interface Service {
    service_id: string;
    name: string;
    day: string;
    state: 'prepared' | 'live' | 'ending' | 'ended' | 'interrupted';
    edition_id: string | null;
    email_delivery?: 'disabled' | 'pending' | 'ready';
    archive_editions?: boolean;
}

export interface Resolution {
    phase: ReaderPhase;
    service: Service | null;
    services: Service[];
    current_service: Service | null;
}

export interface ResolveRequest {
    passphrase?: string;
    service_id?: string;
    join?: boolean;
}

export interface Passage {
    passage_id: string;
    order: number;
    revision: number;
    id: string;
    en: string;
    start_ms?: number | null;
    end_ms?: number | null;
    changed?: Language[];
    origin?: 'machine' | 'verifier';
    gap?: boolean;
}

export interface Snapshot {
    service: Service;
    passages: Passage[];
    cursor: number;
}

export interface Edition {
    edition_id: string;
    service_id: string;
    passages: Passage[];
    published_at: string;
}

export type CaptionState = 'starting' | 'live' | 'reconnecting' | 'standby' | 'ended';

export interface StreamMessage {
    type: string;
    service_id?: string;
    service?: Service;
    passages?: Passage[];
    passage?: Passage;
    cursor?: number;
    id?: string;
    en?: string;
    caption_state?: CaptionState;
    status?: CaptionState;
    storage_pending?: boolean;
    replay?: boolean;
    gap?: boolean;
}

export class ReaderRequestError extends Error {
    constructor(readonly status: number, readonly retryAfter: string | null = null) {
        super(`Reader request returned ${status}`);
    }
}

export async function readerRequest<T>(path: string, init?: RequestInit): Promise<T> {
    const response = await fetch(path, { credentials: 'same-origin', cache: 'no-store', redirect: 'error', ...init });
    if (!response.ok) throw new ReaderRequestError(response.status, response.headers.get('Retry-After'));
    return response.json() as Promise<T>;
}

export function readerPost<T>(path: string, body: object, signal?: AbortSignal) {
    return readerRequest<T>(path, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify(body),
        signal,
    });
}

export function servicePath(serviceId: string, resource: string) {
    return `/api/viewer/services/${encodeURIComponent(serviceId)}/${resource}`;
}

export async function resolveReader(request: ResolveRequest, signal?: AbortSignal): Promise<Resolution> {
    const result = await readerPost<Resolution>('/api/viewer/resolve', request, signal);
    if (!['auth', 'waiting', 'live', 'ended', 'pending'].includes(result?.phase)) {
        throw new ReaderRequestError(502);
    }
    return result;
}

export function actionId() {
    if (typeof globalThis.crypto?.randomUUID === 'function') return crypto.randomUUID();
    if (typeof globalThis.crypto?.getRandomValues === 'function') {
        return Array.from(crypto.getRandomValues(new Uint8Array(16)), byte => byte.toString(16).padStart(2, '0')).join('');
    }
    return `${Date.now().toString(36)}-${Math.random().toString(36).slice(2)}-${Math.random().toString(36).slice(2)}`;
}

export function flagLanguage(id: boolean, en: boolean): FlagLanguage {
    return id ? en ? 'both' : 'id' : en ? 'en' : null;
}

export function orderedPassages(passages: Passage[]) {
    return [...passages].sort((left, right) => left.order - right.order);
}

export function serviceDate(service: Service) {
    const date = new Date(`${service.day}T00:00:00+08:00`);
    if (Number.isNaN(date.getTime())) return service.day;
    return date.toLocaleDateString('en-SG', { dateStyle: 'long', timeZone: 'Asia/Singapore' });
}

export function passageTime(milliseconds: number | null | undefined) {
    if (milliseconds == null) return null;
    const seconds = Math.max(0, Math.floor(milliseconds / 1_000));
    return `${Math.floor(seconds / 60)}:${String(seconds % 60).padStart(2, '0')}`;
}

export interface ChangedWord {
    text: string;
    changed: boolean;
}

export function changedWords(previous: string, current: string): ChangedWord[] {
    const before = previous.trim().split(/\s+/);
    const words = current.split(/(\s+)/);
    const after = words.filter(word => word && !/^\s+$/.test(word));
    if (before.length * after.length > 65_536) return [{ text: current, changed: previous !== current }];

    // A longest common subsequence keeps unchanged words between separate edits plain.
    const common = Array.from({ length: before.length + 1 }, () => new Uint16Array(after.length + 1));
    for (let i = before.length - 1; i >= 0; i--) {
        for (let j = after.length - 1; j >= 0; j--) {
            common[i][j] = before[i] === after[j]
                ? 1 + common[i + 1][j + 1]
                : Math.max(common[i + 1][j], common[i][j + 1]);
        }
    }
    const matching = new Set<number>();
    let i = 0;
    let j = 0;
    while (i < before.length && j < after.length) {
        if (before[i] === after[j]) {
            matching.add(j++);
            i++;
        } else if (common[i + 1][j] >= common[i][j + 1]) {
            i++;
        } else {
            j++;
        }
    }
    let ordinal = 0;
    return words.map(text => ({ text, changed: Boolean(text) && !/^\s+$/.test(text) && !matching.has(ordinal++) }));
}

export function readPreference(key: string) {
    try {
        return localStorage.getItem(key);
    } catch {
        return null;
    }
}

export function savePreference(key: string, value: string | null) {
    try {
        if (value === null) localStorage.removeItem(key);
        else localStorage.setItem(key, value);
    } catch {
        // A private browser can deny persistent device preferences.
    }
}

export function readTabValue<T>(key: string): T | null {
    try {
        const raw = sessionStorage.getItem(key);
        return raw ? JSON.parse(raw) as T : null;
    } catch {
        return null;
    }
}

export function saveTabValue(key: string, value: object | null) {
    try {
        if (value === null) sessionStorage.removeItem(key);
        else sessionStorage.setItem(key, JSON.stringify(value));
    } catch {
        // Scoped reconnects still work in memory when storage is unavailable.
    }
}
