import type { ReactNode } from 'react';

const icons = {
    wave: <path d="M3 12h2m2-4v8m5-12v16m5-12v8m2-4h2" />,
    arrowRight: <path d="M4 12h15m-6-6 6 6-6 6" />,
    arrowDown: <path d="M12 4v16m-6-6 6 6 6-6" />,
    captions: <><rect x="3" y="5" width="18" height="14" rx="3" /><path d="M10 10.5a2 2 0 1 0 0 3m7-3a2 2 0 1 0 0 3" /></>,
    headphones: <path d="M4 13v-2a8 8 0 0 1 16 0v2M4 13h3a1 1 0 0 1 1 1v4a1 1 0 0 1-1 1H6a2 2 0 0 1-2-2v-4Zm16 0h-3a1 1 0 0 0-1 1v4a1 1 0 0 0 1 1h1a2 2 0 0 0 2-2v-4Z" />,
    original: <><rect x="3" y="5" width="18" height="14" rx="3" /><path d="M12 5v14m-5-8h2m-2 3h2m6-3h2m-2 3h2" /></>,
    display: <path d="m2 18 5-12 5 12M4 14h6m5 4v-4a2.5 2.5 0 0 1 5 0v4m-5-2h5" />,
    close: <path d="m6 6 12 12M18 6 6 18" />,
} satisfies Record<string, ReactNode>;

export function Icon({ name, className = 'size-5' }: { name: keyof typeof icons; className?: string }) {
    return (
        <svg className={className} aria-hidden="true" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.65" strokeLinecap="round" strokeLinejoin="round">
            {icons[name]}
        </svg>
    );
}

export function HarmoniBrand() {
    return (
        <div className="flex min-w-0 items-center gap-3">
            <span className="grid size-10 shrink-0 place-items-center rounded-xl border border-gold/40 bg-gold/10 text-gold-ink dark:text-gold sm:size-11">
                <Icon name="wave" className="size-5 sm:size-6" />
            </span>
            <div className="min-w-0">
                <span className="block text-[11px] font-bold leading-tight tracking-[.16em] text-muted-light dark:text-muted">GPBB</span>
                <span className="block text-lg font-semibold leading-tight tracking-tight sm:text-xl">Harmoni</span>
            </div>
        </div>
    );
}

export function LanguagePair({ className = '' }: { className?: string }) {
    return (
        <span className={`inline-flex items-center gap-2 font-medium ${className}`}>
            Indonesian <Icon name="arrowRight" className="size-3.5" /><span className="sr-only">to</span> English
        </span>
    );
}

export function StatusBadge({ children, tone = 'neutral' }: { children: ReactNode; tone?: 'neutral' | 'live' | 'attention' }) {
    const toneClass = {
        neutral: 'border-line-light bg-paper text-muted-light dark:border-line dark:bg-navy dark:text-muted',
        live: 'border-live-ink/25 bg-live-ink/5 text-live-ink dark:border-live/30 dark:bg-live/10 dark:text-live',
        attention: 'border-gold-ink/20 bg-gold/10 text-gold-ink dark:border-gold/30 dark:text-gold',
    }[tone];
    return (
        <span role="status" className={`inline-flex min-h-8 shrink-0 select-none items-center gap-2 rounded-full border px-3 py-1 text-xs font-semibold ${toneClass}`}>
            <span className="size-1.5 shrink-0 rounded-full bg-current" aria-hidden="true" />
            {children}
        </span>
    );
}

export const focusRing = 'focus-visible:outline focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-gold-ink dark:focus-visible:outline-gold';
