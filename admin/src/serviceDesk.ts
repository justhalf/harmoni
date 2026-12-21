export const FOCUS = 'focus-visible:outline focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-harmoni-focus';
export const PANEL = 'min-w-0 rounded-xl border border-harmoni-divider bg-harmoni-surface p-3 shadow-sm sm:p-4';
export const FIELD = `harmoni-input min-h-11 min-w-0 rounded-lg border border-harmoni-border px-3 py-2 text-base disabled:opacity-60 ${FOCUS}`;
export const DISABLED = 'disabled:cursor-not-allowed disabled:border-transparent disabled:bg-[color:light-dark(#cfceca,#111416)] disabled:text-[color:light-dark(#484846,#b8baba)]';
export const ACTION = `inline-flex min-h-11 items-center justify-center rounded-lg border border-harmoni-border bg-harmoni-surface px-3 py-2 text-sm font-semibold transition-colors enabled:hover:bg-harmoni-inset ${DISABLED} ${FOCUS}`;
export const PRIMARY = `inline-flex min-h-11 items-center justify-center rounded-lg bg-harmoni-primary px-4 py-2 text-sm font-bold text-harmoni-on-primary underline-offset-2 enabled:hover:underline ${DISABLED} ${FOCUS}`;
export const SINGAPORE = 'Asia/Singapore';
export type Appearance = 'system' | 'day' | 'night';

export interface Service {
    service_id: string;
    name: string;
    day: string;
    state: string;
    edition_id?: string | null;
}

export type RequestAdmin = (path: string, options?: RequestInit) => Promise<Response>;
export const json = (body: unknown): RequestInit => ({
    method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body),
});
export function operationId() {
    return globalThis.crypto?.randomUUID?.() ?? `${Date.now()}-${Math.random().toString(36).slice(2)}`;
}
export const formatSingaporeTime = (value: string | number | null | undefined) => {
    if (value === null || value === undefined) return '';
    const date = new Date(typeof value === 'number' && value < 1e11 ? value * 1000 : value);
    if (!Number.isFinite(date.getTime())) return '';
    return `${new Intl.DateTimeFormat('en-SG', {
        timeZone: SINGAPORE, dateStyle: 'medium', timeStyle: 'short',
    }).format(date)} SGT`;
};
