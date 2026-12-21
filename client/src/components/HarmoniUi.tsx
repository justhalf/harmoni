import { useEffect, useState, type ReactNode } from 'react';
import brandDay from '../../../shared/brand/assets/harmoni-lockup-day.svg';
import brandNight from '../../../shared/brand/assets/harmoni-lockup-night.svg';
import { refreshCurrentTab, watchWebUpdate } from '../../../shared/web-update';

export function UpdateNotice() {
    const [updated, setUpdated] = useState(false);
    useEffect(() => watchWebUpdate('viewer', setUpdated), []);
    if (!updated) return null;
    return <div className="mx-auto flex w-full max-w-6xl shrink-0 items-center gap-3 border-t border-current/20 text-xs sm:text-sm">
        <span role="status">Viewer updated.</span>
        <button type="button" className="min-h-11 shrink-0 font-semibold underline underline-offset-4" onClick={() => refreshCurrentTab()}>Refresh now</button>
        <button type="button" className="min-h-11 shrink-0 font-semibold underline underline-offset-4" onClick={() => setUpdated(false)}>Dismiss</button>
    </div>;
}

const icons = {
    wave: <path d="M3 12h2m2-4v8m5-12v16m5-12v8m2-4h2" />,
    arrowRight: <path d="M4 12h15m-6-6 6 6-6 6" />,
    arrowDown: <path d="M12 4v16m-6-6 6 6 6-6" />,
    captions: <><rect x="3" y="5" width="18" height="14" rx="3" /><path d="M10 10.5a2 2 0 1 0 0 3m7-3a2 2 0 1 0 0 3" /></>,
    headphones: <path d="M4 13v-2a8 8 0 0 1 16 0v2M4 13h3a1 1 0 0 1 1 1v4a1 1 0 0 1-1 1H6a2 2 0 0 1-2-2v-4Zm16 0h-3a1 1 0 0 0-1 1v4a1 1 0 0 0 1 1h1a2 2 0 0 0 2-2v-4Z" />,
    original: <><rect x="3" y="5" width="18" height="14" rx="3" /><path d="M12 5v14m-5-8h2m-2 3h2m6-3h2m-2 3h2" /></>,
    display: <path d="m2 18 5-12 5 12M4 14h6m5 4v-4a2.5 2.5 0 0 1 5 0v4m-5-2h5" />,
    user: <><circle cx="12" cy="8" r="3.25" /><path d="M4.5 20v-1.5a5 5 0 0 1 5-5h5a5 5 0 0 1 5 5V20" /></>,
    settings: <><path d="m10 3-.5 2.4-1.8 1-2.4-.8-2 3.4 1.8 1.7v2.4L3.3 15l2 3.4 2.4-.8 1.8 1 .5 2.4h4l.5-2.4 1.8-1 2.4.8 2-3.4-1.8-1.9v-2.4l1.8-1.7-2-3.4-2.4.8-1.8-1-.5-2.4z" /><circle cx="12" cy="12" r="3" /></>,
    flag: <path d="M5 21V4m0 1c4-4 8 4 14 0v10c-6 4-10-4-14 0" />,
    check: <path d="m5 12 4 4L19 6" />,
    clock: <><circle cx="12" cy="12" r="9" /><path d="M12 7v5l3 2" /></>,
    refresh: <path d="M20 10a8 8 0 1 0-2 8m2-14v6h-6" />,
    close: <path d="m6 6 12 12M18 6 6 18" />,
} satisfies Record<string, ReactNode>;

export function Icon({ name, className = 'size-5' }: { name: keyof typeof icons; className?: string }) {
    return (
        <svg className={className} aria-hidden="true" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.65" strokeLinecap="round" strokeLinejoin="round">
            {icons[name]}
        </svg>
    );
}

export function HarmoniBrand({ masthead = false }: { masthead?: boolean }) {
    if (masthead) {
        return <img src={brandNight} alt="GPBB Harmoni" width="107" height="24" className="h-6 w-[98px] shrink-0 object-contain sm:w-[107px]" />;
    }
    return (
        <span className="inline-block h-8 w-36 shrink-0">
            <img src={brandDay} alt="GPBB Harmoni" width="144" height="32" className="h-8 w-36 object-contain dark:hidden" />
            <img src={brandNight} alt="GPBB Harmoni" width="144" height="32" className="hidden h-8 w-36 object-contain dark:block" />
        </span>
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
