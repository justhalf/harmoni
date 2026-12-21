export type Language = 'id' | 'en';
export type Bilingual = Record<Language, string>;
export type Changes = Partial<Bilingual>;
export const languages = ['id', 'en'] as const;
export const languageLabels = { id: 'Indonesian', en: 'English' };

export interface Service {
    service_id: string;
    name: string;
    day: string;
    state: 'prepared' | 'live' | 'ending' | 'ended' | 'interrupted';
}

export interface Assignment {
    assignment_id: string;
    verifier_id: string;
    name: string;
    service: Service;
}

export interface VerifierSession extends Omit<Assignment, 'service'> {
    service: Service | null;
    all_services?: boolean;
    services?: Service[];
}

export interface Invitation {
    verifier_id: string;
    name: string;
    service: Service | null;
    all_services?: boolean;
    expires_at: number;
    server_time?: number;
}

export interface Passage extends Bilingual {
    passage_id: string;
    order: number;
    revision: number;
    start_ms?: number | null;
    end_ms?: number | null;
    changed?: Language[];
    origin?: 'machine' | 'verifier';
    gap?: boolean;
}

export interface FeedSnapshot {
    cursor: number;
    passages: Passage[];
    service: Service;
}

export type FeedEvent = { cursor: number; service_id: string } & (
    | { type: 'passage.added' | 'passage.replaced'; passage: Passage }
    | { type: 'service.changed'; service: Service }
);

export interface FeedEvents {
    events: FeedEvent[];
    gap?: boolean;
}

export interface LiveStatus {
    status: 'standby' | 'starting' | 'live' | 'reconnecting' | 'error' | 'ended';
    interim: Bilingual;
    storage_pending?: boolean;
}

export interface Correction {
    base_revision: number;
    changes: Changes;
    action_id: string;
    case_id?: string;
    case_version?: number;
    suggestion_id?: string;
}

export interface CorrectionReceipt {
    action_id: string;
    passage: Passage;
    cursor: number;
    changed: Language[];
}

export interface ReviewCase {
    case_id: string;
    passage_id: string;
    source: 'audience' | 'verifier';
    observed_revision: number;
    edition_id?: string | null;
    version: number;
    state: 'open' | 'resolved' | 'dismissed';
    counts?: { passage: number; id: number; en: number; both: number };
    created_at: number;
    current?: Passage;
    reported?: Bilingual;
}

export function reportedLanguages(report?: ReviewCase): Language[] {
    const counts = report?.counts;
    return counts ? languages.filter((language) => counts[language] > 0 || counts.both > 0) : [];
}

export interface Suggestion {
    suggestion_id: string;
    passage_id: string;
    base_revision: number;
    changes: Changes;
    rationale?: string;
    state: string;
    created_at?: number;
}

export interface EditorialDraft {
    draft_id: string;
    base_edition_id: string | null;
    revision: number;
    passages: Passage[];
}

export interface EditorialState {
    current_edition_id: string | null;
    draft: EditorialDraft | null;
    suggestions: Suggestion[];
    ready?: boolean;
    handoff?: 'unavailable' | 'pending' | 'received';
    receipts?: Record<string, number>;
    delivery?: ReleaseReceipt['delivery'] | null;
}

export interface ReleaseReceipt {
    edition_id: string;
    service_id: string;
    published_at: number;
    number?: number;
    delivery: { queued: number; sent: number; failed: number; uncertain: number; canceled: number };
}

export class ApiError extends Error {
    constructor(public status: number, public detail: unknown) {
        super(typeof detail === 'string' ? detail : 'Harmoni could not complete the request.');
    }
}

export function actionId(): string {
    if (globalThis.crypto?.randomUUID) return globalThis.crypto.randomUUID();
    if (globalThis.crypto?.getRandomValues) {
        return Array.from(globalThis.crypto.getRandomValues(new Uint8Array(16)), (byte) =>
            byte.toString(16).padStart(2, '0'),
        ).join('');
    }
    return `${Date.now().toString(36)}-${Math.random().toString(36).slice(2)}-${Math.random().toString(36).slice(2)}`;
}

export function servicePath(id: string): string {
    return `/api/verifier/services/${encodeURIComponent(id)}`;
}

export function passagePath(serviceId: string, passageId: string): string {
    return `${servicePath(serviceId)}/passages/${encodeURIComponent(passageId)}`;
}

export async function request<T>(path: string, options: { method?: 'POST' | 'PUT'; body?: unknown; signal?: AbortSignal } = {}): Promise<T> {
    const response = await fetch(path, {
        method: options.method ?? 'GET',
        credentials: 'same-origin',
        cache: 'no-store',
        signal: options.signal,
        ...(options.body === undefined ? {} : {
            headers: { 'Content-Type': 'application/json' },
            body: JSON.stringify(options.body),
        }),
    });
    if (response.status === 204) return undefined as T;
    const payload = await response.json().catch(() => null);
    if (!response.ok) throw new ApiError(response.status, payload?.detail);
    if (payload === null) throw new ApiError(502, null);
    return payload as T;
}

export async function mutation<T>(path: string, body: unknown, method: 'POST' | 'PUT' = 'POST'): Promise<T> {
    const controller = new AbortController();
    const timeout = window.setTimeout(() => controller.abort(), 12_000);
    try {
        return await request<T>(path, { method, body, signal: controller.signal });
    } finally {
        window.clearTimeout(timeout);
    }
}

export function isUnauthorized(error: unknown): boolean {
    return error instanceof ApiError && (error.status === 401 || error.status === 403);
}

export function conflictPassage(error: unknown): Passage | null {
    if (!(error instanceof ApiError) || error.status !== 409 || typeof error.detail !== 'object' || !error.detail) return null;
    const detail = error.detail as { current?: Passage; passage?: Passage };
    const current = detail.current ?? detail.passage;
    return current?.passage_id && typeof current.revision === 'number' ? current : null;
}

export function changedFields(base: Bilingual, edited: Bilingual): Changes {
    const changes: Changes = {};
    for (const language of languages) {
        const value = edited[language].trim();
        if (value !== base[language].trim()) changes[language] = value;
    }
    return changes;
}

export function formatPosition(ms?: number | null): string {
    if (ms == null || !Number.isFinite(ms)) return '—';
    const seconds = Math.max(0, Math.floor(ms / 1000));
    return `${Math.floor(seconds / 60)}:${String(seconds % 60).padStart(2, '0')}`;
}

export function singaporeTime(unixSeconds: number): string {
    return new Intl.DateTimeFormat('en-SG', {
        dateStyle: 'medium', timeStyle: 'short', timeZone: 'Asia/Singapore',
    }).format(unixSeconds * 1000) + ' SGT';
}
