import { useLayoutEffect, useRef, useState } from 'react';
import type { FormEvent, ReactNode } from 'react';
import { focusRing, Icon } from './HarmoniUi';
import { changedWords, flagLanguage, passageTime, serviceDate } from '../readerProtocol';
import type { FlagState, Receipt } from '../hooks/useReaderFlags';
import type { FlagLanguage, Passage, Service } from '../readerProtocol';

export const primaryButton = `min-h-11 rounded-lg bg-[var(--harmoni-primary)] px-4 py-2 text-sm font-semibold text-[var(--harmoni-on-primary)] underline-offset-2 enabled:hover:underline disabled:opacity-55 ${focusRing}`;
export const secondaryButton = `min-h-11 rounded-lg border border-[var(--harmoni-boundary)] bg-[var(--harmoni-surface)] px-3 py-2 text-sm font-semibold enabled:hover:bg-[var(--harmoni-field)] disabled:opacity-55 ${focusRing}`;
export const readerField = `harmoni-input min-h-11 min-w-0 w-full rounded-lg border border-[var(--harmoni-boundary)] px-3 py-2 text-base ${focusRing}`;

export function ReaderPanel({ id, title, titleAction, children, onClose, modal = false }: {
    id: string;
    title: string;
    titleAction?: ReactNode;
    children: ReactNode;
    onClose: () => void;
    modal?: boolean;
}) {
    const panel = useRef<HTMLElement>(null);
    const closeButton = useRef<HTMLButtonElement>(null);
    useLayoutEffect(() => {
        closeButton.current?.focus({ preventScroll: true });
    }, []);

    return (
        <section
            ref={panel}
            id={id}
            role="dialog"
            aria-modal={modal || undefined}
            aria-labelledby={`${id}-heading`}
            className="absolute inset-x-2 bottom-2 z-20 mx-auto max-h-[calc(100%-1rem)] max-w-xl overflow-auto overscroll-contain rounded-2xl border border-[var(--harmoni-boundary)] bg-[var(--harmoni-surface)] p-4 shadow-xl sm:p-5"
            onKeyDown={event => {
                if (event.key === 'Escape') {
                    event.stopPropagation();
                    onClose();
                }
                if (!modal || event.key !== 'Tab') return;
                const stops = panel.current?.querySelectorAll<HTMLElement>('button:not([disabled]), a[href], input:not([disabled]), select:not([disabled])');
                if (!stops?.length) return;
                const first = stops[0];
                const last = stops[stops.length - 1];
                if (event.shiftKey && document.activeElement === first) {
                    event.preventDefault();
                    last.focus();
                } else if (!event.shiftKey && document.activeElement === last) {
                    event.preventDefault();
                    first.focus();
                }
            }}
        >
            <div className="mb-2 flex min-w-0 items-center gap-3">
                <h2 id={`${id}-heading`} className="font-semibold">{title}</h2>
                {titleAction}
                <button ref={closeButton} type="button" className={`ml-auto grid size-11 shrink-0 place-items-center rounded-lg ${focusRing}`} aria-label={`Close ${title.toLowerCase()}`} onClick={onClose}>
                    <Icon name="close" className="size-4" />
                </button>
            </div>
            {children}
        </section>
    );
}

export type FontSize = 'small' | 'regular' | 'large';
export type Appearance = 'system' | 'day' | 'night';

const sizes: { value: FontSize; label: string }[] = [
    { value: 'small', label: 'Smaller' },
    { value: 'regular', label: 'Regular' },
    { value: 'large', label: 'Larger' },
];
const themes: { value: Appearance; label: string }[] = [
    { value: 'system', label: 'System' },
    { value: 'day', label: 'Day' },
    { value: 'night', label: 'Night' },
];

function PreferenceOptions<T extends string>({ label, options, value, onChange }: {
    label: string;
    options: { value: T; label: string }[];
    value: T;
    onChange: (value: T) => void;
}) {
    return (
        <fieldset>
            <legend className="mb-1 text-sm font-semibold">{label}</legend>
            <div className="grid grid-cols-[repeat(auto-fit,minmax(min(100%,4.65rem),1fr))] gap-1 rounded-xl border border-[var(--harmoni-boundary)] bg-[var(--harmoni-field)] p-1">
                {options.map(option => (
                    <button
                        key={option.value}
                        type="button"
                        aria-pressed={value === option.value}
                        onClick={() => onChange(option.value)}
                        className={`min-h-11 rounded-lg border-2 border-transparent px-1 text-sm font-medium aria-pressed:bg-[var(--harmoni-primary)] aria-pressed:font-bold aria-pressed:text-[var(--harmoni-on-primary)] forced-colors:aria-pressed:border-[Highlight] forced-colors:aria-pressed:underline ${focusRing}`}
                    >
                        {option.label}
                    </button>
                ))}
            </div>
        </fieldset>
    );
}

export function ReaderSettings({ size, setSize, theme, setTheme, voices, voiceURI, setVoiceURI, volume, setVolume, listenReason }: {
    size: FontSize;
    setSize: (value: FontSize) => void;
    theme: Appearance;
    setTheme: (value: Appearance) => void;
    voices: SpeechSynthesisVoice[];
    voiceURI: string;
    setVoiceURI: (value: string) => void;
    volume: number;
    setVolume: (value: number) => void;
    listenReason: string | null;
}) {
    return (
        <div className="space-y-4">
            <PreferenceOptions label="Reading size" options={sizes} value={size} onChange={setSize} />
            <PreferenceOptions label="Appearance" options={themes} value={theme} onChange={setTheme} />
            <fieldset className="space-y-2 border-t border-[var(--harmoni-divider)] pt-2">
                <legend className="px-1 text-sm font-semibold">Listen</legend>
                <p className="text-sm text-[var(--harmoni-secondary)]">
                    {listenReason ?? 'New English captions are read aloud by your device. Use headphones during the service.'}
                </p>
                <label className="block text-sm font-medium">
                    Voice volume <span className="float-right tabular-nums">{Math.round(volume * 100)}%</span>
                    <input type="range" min="0" max="1" step="0.05" value={volume} onChange={event => setVolume(Number(event.target.value))}
                        className={`block min-h-11 w-full accent-[var(--harmoni-primary)] ${focusRing}`} />
                </label>
                {voices.length > 0 && (
                    <label className="block text-sm font-medium">
                        English voice
                        <select className={readerField} value={voices.some(voice => voice.voiceURI === voiceURI) ? voiceURI : ''} onChange={event => setVoiceURI(event.target.value)}>
                            <option value="">Device default</option>
                            {voices.map(voice => <option key={voice.voiceURI} value={voice.voiceURI}>{voice.name}</option>)}
                        </select>
                    </label>
                )}
            </fieldset>
        </div>
    );
}

export function PassageText({ passage, before, language }: { passage: Passage; before?: Passage; language: 'en' | 'id' }) {
    const current = passage[language];
    const old = before?.[language];
    if (old === undefined || current === old) return <>{current}</>;
    const words = changedWords(old, current);
    return (
        <>
            <span className="sr-only">{language === 'en' ? 'English translation corrected. ' : 'Indonesian transcript corrected. '}</span>
            {words.map(({ text, changed }, index) => changed
                ? <span key={index} className="underline decoration-[var(--harmoni-gold-text)] decoration-2 underline-offset-4">{text}</span>
                : text)}
        </>
    );
}

export function PassageDetails({ passage, before, both = false }: { passage: Passage; before?: Passage; both?: boolean }) {
    const time = passageTime(passage.start_ms);
    return (
        <div className="space-y-3 break-words">
            {time && <p className="text-xs tabular-nums text-[var(--harmoni-secondary)]">Passage time {time}</p>}
            <div>
                <p className="text-xs font-semibold text-[var(--harmoni-secondary)]">Original Indonesian</p>
                <p lang="id" className="font-display text-lg"><PassageText passage={passage} before={before} language="id" /></p>
            </div>
            {both && (
                <div>
                    <p className="text-xs font-semibold text-[var(--harmoni-secondary)]">English translation</p>
                    <p lang="en" className="font-display text-lg"><PassageText passage={passage} before={before} language="en" /></p>
                </div>
            )}
        </div>
    );
}

export function FlagReceipt({ receipt, service, passage }: { receipt: Receipt; service: Service; passage: Passage }) {
    const time = passageTime(passage.start_ms);
    const language = receipt.language === 'id' ? 'Indonesian'
        : receipt.language === 'en' ? 'English'
        : receipt.language === 'both' ? 'Indonesian and English' : 'Passage';
    return (
        <p className="mt-3 flex items-start gap-2 border-t border-[var(--harmoni-divider)] pt-3 text-sm" role="status">
            <Icon name="check" className="size-5 shrink-0 text-[var(--harmoni-live)]" />
            <span><strong>Flag received</strong> · {service.name}{time ? ` · ${time}` : ''} · {language}. Only the review team can see your report.</span>
        </p>
    );
}

const flagButtonClass = `grid size-11 place-items-center rounded-lg ${focusRing}`;

export function FlagComposer({ service, passage, state, onCancel, onSend }: {
    service: Service;
    passage: Passage;
    state: FlagState;
    onCancel: () => void;
    onSend: (language: FlagLanguage) => void;
}) {
    const { action, sending, error, refused } = state;
    const [id, setId] = useState(action?.language === 'id' || action?.language === 'both');
    const [en, setEn] = useState(action?.language === 'en' || action?.language === 'both');

    const closeButton = useRef<HTMLButtonElement>(null);
    useLayoutEffect(() => {
        // Sending disables the focused submit control. Keep Escape and Tab inside the dialog.
        if (sending) closeButton.current?.focus({ preventScroll: true });
    }, [sending]);

    const submit = (event: FormEvent) => {
        event.preventDefault();
        if (!sending && !refused) onSend(flagLanguage(id, en));
    };

    return (
        <div className="space-y-3">
            <p className="text-sm text-[var(--harmoni-secondary)]">{service.name} · {serviceDate(service)}</p>
            <PassageDetails passage={passage} both />
            <form className="space-y-3 border-t border-[var(--harmoni-divider)] pt-3" onSubmit={submit}>
                <div role="group" aria-label="Language (optional)" className="flex flex-wrap items-center gap-1 text-sm">
                    <span className="mr-1">Language (optional)</span>
                    {([
                        ['ID', 'Indonesian (ID)', id, setId],
                        ['EN', 'English (EN)', en, setEn],
                    ] as const).map(([label, name, pressed, setPressed]) => (
                        <button key={label} type="button" aria-label={name} aria-pressed={pressed} disabled={Boolean(action || refused)}
                            className={flagButtonClass} onClick={() => setPressed(!pressed)}>
                            <span className={`grid h-6 w-8 place-items-center rounded border text-xs font-semibold ${pressed ? 'border-[var(--harmoni-boundary)] bg-[var(--harmoni-primary)] text-[var(--harmoni-on-primary)] shadow-[inset_0_-2px_var(--harmoni-gold)]' : 'border-[var(--harmoni-boundary)]'}`}>{label}</span>
                        </button>
                    ))}
                </div>
                {error && <p role="alert" className="text-sm text-[var(--harmoni-fault)]">{error}</p>}
                <div className="flex flex-wrap gap-2">
                    <button className={primaryButton} type="submit" disabled={sending || refused}>
                        {sending ? 'Sending…' : action ? 'Retry flag' : 'Flag for review'}
                    </button>
                    <button ref={closeButton} className={secondaryButton} type="button" onClick={onCancel}>{action || refused ? 'Close' : 'Cancel'}</button>
                </div>
            </form>
        </div>
    );
}

export function ReaderServices({ service, services, current, busy, error, onOpen, onJoin }: {
    service: Service | null;
    services: Service[];
    current: Service | null;
    busy: boolean;
    error: string;
    onOpen: (service: Service) => void;
    onJoin: (service: Service) => void;
}) {
    const join = current?.state === 'live' && current.service_id !== service?.service_id &&
        !services.some(item => item.service_id === current.service_id);
    const others = services.filter(item => item.service_id !== service?.service_id);
    return (
        <div className="space-y-4">
            {service
                ? <p><strong>{service.name} · Reading</strong> <span className="text-sm text-[var(--harmoni-secondary)]">· {serviceDate(service)}</span></p>
                : <p className="text-sm text-[var(--harmoni-secondary)]">This browser has no service open.</p>}
            {others.length > 0 && (
                <ul className="divide-y divide-[var(--harmoni-divider)] rounded-lg border border-[var(--harmoni-divider)]">
                    {others.map(item => (
                        <li key={item.service_id}>
                            <button type="button" disabled={busy}
                                onClick={() => onOpen(item)} className={`min-h-11 w-full rounded-lg px-3 text-left text-sm hover:bg-[var(--harmoni-surface)] ${focusRing}`}>
                                Open {item.name} · {serviceDate(item)}
                            </button>
                        </li>
                    ))}
                </ul>
            )}
            {join && current && <button className={primaryButton} type="button" disabled={busy} onClick={() => onJoin(current)}>Join {current.name}</button>}
            {error && <p role="alert" className="text-sm text-[var(--harmoni-fault)]">{error}</p>}
        </div>
    );
}
