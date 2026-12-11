import { useEffect, useId, useRef, useState } from 'react';
import type { FormEvent, ReactNode } from 'react';
import type { FontSize } from './DisplaySettings';
import { focusRing, Icon } from './HarmoniUi';
import { actionId, changedWords, flagLanguage, passageTime, readerPost, ReaderRequestError, readPreference, readTabValue, savePreference, saveTabValue, serviceDate, servicePath } from '../readerProtocol';
import type { FlagLanguage, Passage, Service } from '../readerProtocol';

export const primaryButton = `min-h-11 rounded-lg bg-[var(--harmoni-primary)] px-4 py-2 text-sm font-semibold text-[var(--harmoni-on-primary)] enabled:hover:brightness-110 disabled:opacity-55 ${focusRing}`;
export const secondaryButton = `min-h-11 rounded-lg border border-[var(--harmoni-boundary)] px-3 py-2 text-sm font-semibold enabled:hover:bg-[var(--harmoni-surface)] disabled:opacity-55 ${focusRing}`;
export const readerField = `min-h-11 w-full rounded-lg border border-[var(--harmoni-boundary)] bg-[var(--harmoni-field)] px-3 py-2 text-base ${focusRing}`;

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
    useEffect(() => {
        closeButton.current?.focus({ preventScroll: true });
    }, []);

    return (
        <section
            ref={panel}
            id={id}
            role="dialog"
            aria-modal={modal || undefined}
            aria-labelledby={`${id}-heading`}
            className="absolute inset-x-2 bottom-2 z-20 mx-auto max-h-[calc(100%-1rem)] max-w-xl overflow-auto overscroll-contain rounded-2xl border border-[var(--harmoni-boundary)] bg-[var(--harmoni-field)] p-4 shadow-xl sm:p-5"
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
            <div className="grid grid-cols-3 gap-1 rounded-xl border border-[var(--harmoni-divider)] p-1">
                {options.map(option => (
                    <button
                        key={option.value}
                        type="button"
                        aria-pressed={value === option.value}
                        onClick={() => onChange(option.value)}
                        className={`flex min-h-11 items-center justify-center gap-1 rounded-lg px-1 text-sm aria-pressed:bg-[var(--harmoni-primary)] aria-pressed:font-bold aria-pressed:text-[var(--harmoni-on-primary)] ${focusRing}`}
                    >
                        <span aria-hidden="true" className={value === option.value ? undefined : 'invisible'}>✓</span>{option.label}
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

interface FlagAction {
    action_id: string;
    observed_revision: number;
    language: FlagLanguage;
    edition_id?: string;
}
export interface Receipt {
    receipt_id: string;
    language: FlagLanguage;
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

export function FlagComposer({ service, passage, editionId, online, recheck, onCancel, onReceipt }: {
    service: Service;
    passage: Passage;
    editionId: string | null;
    online: boolean;
    recheck: () => Promise<boolean>;
    onCancel: () => void;
    onReceipt: (receipt: Receipt) => void;
}) {
    const pendingKey = `harmoni-flag-v2:${service.service_id}:${editionId ?? 'live'}:${passage.passage_id}:${passage.revision}`;
    const [action, setAction] = useState(() => readTabValue<FlagAction>(pendingKey));
    const [id, setId] = useState(action?.language === 'id' || action?.language === 'both');
    const [en, setEn] = useState(action?.language === 'en' || action?.language === 'both');
    const [error, setError] = useState(action ? 'Flag awaiting connection. Retry when you are ready.' : '');
    const [refused, setRefused] = useState(false);
    const [sending, setSending] = useState(false);
    const inFlight = useRef(false);
    const mounted = useRef(true);
    useEffect(() => {
        mounted.current = true;
        return () => { mounted.current = false; };
    }, []);

    const submit = async (event: FormEvent) => {
        event.preventDefault();
        if (inFlight.current || refused) return;
        inFlight.current = true;
        setSending(true);
        setError('');
        const nextAction = action ?? {
            action_id: actionId(), observed_revision: passage.revision, language: flagLanguage(id, en),
            ...(editionId ? { edition_id: editionId } : {}),
        };
        setAction(nextAction);
        saveTabValue(pendingKey, nextAction);
        try {
            if (!online) throw new Error('Offline');
            if (action && !(await recheck())) {
                saveTabValue(pendingKey, null);
                setRefused(true);
                setError('This passage or its access has changed. Open it again to review the current wording.');
                return;
            }
            const result = await readerPost<Receipt>(servicePath(
                service.service_id, `passages/${encodeURIComponent(passage.passage_id)}/flags`,
            ), nextAction);
            saveTabValue(pendingKey, null);
            if (mounted.current) onReceipt(result);
        } catch (failure) {
            if (failure instanceof ReaderRequestError && [401, 403, 404, 409, 422].includes(failure.status)) {
                saveTabValue(pendingKey, null);
                setRefused(true);
                setError('This passage or its access has changed. Open it again to review the current wording.');
            } else if (failure instanceof ReaderRequestError && failure.status === 429) {
                const delay = Number(failure.retryAfter);
                setError(delay > 0 ? `Too many flags. Retry in ${delay} seconds.` : 'Too many flags. Wait a moment before retrying.');
            } else {
                setError('Flag awaiting connection. Your report has not been confirmed.');
            }
        } finally {
            inFlight.current = false;
            setSending(false);
        }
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
                        <button key={label} type="button" aria-label={name} aria-pressed={pressed} disabled={action !== null}
                            className={flagButtonClass} onClick={() => setPressed(!pressed)}>
                            <span className={`grid h-6 w-8 place-items-center rounded border text-xs font-semibold ${pressed ? 'border-[var(--harmoni-primary)] bg-[var(--harmoni-primary)] text-[var(--harmoni-on-primary)] shadow-[inset_0_-2px_var(--harmoni-gold)]' : 'border-[var(--harmoni-boundary)]'}`}>{label}</span>
                        </button>
                    ))}
                </div>
                {error && <p role="alert" className="text-sm text-[var(--harmoni-fault)]">{error}</p>}
                <div className="flex flex-wrap gap-2">
                    <button className={primaryButton} type="submit" disabled={sending || refused}>
                        {sending ? 'Sending…' : action ? 'Retry flag' : 'Flag for review'}
                    </button>
                    <button className={secondaryButton} type="button" onClick={onCancel}>Cancel</button>
                </div>
            </form>
        </div>
    );
}

interface SubscriptionResult {
    status: 'subscribed' | 'canceled';
    cancel_token?: string;
}

function SubscriptionForm({ service, released }: { service: Service; released: boolean }) {
    const subscriptionKey = `harmoni-pdf-subscription:${service.service_id}`;
    const emailId = useId();
    const [token, setToken] = useState(() => readPreference(subscriptionKey));
    const [email, setEmail] = useState('');
    const [consent, setConsent] = useState(false);
    const [result, setResult] = useState<'subscribed' | 'canceled' | null>(token ? 'subscribed' : null);
    const [error, setError] = useState('');
    const [busy, setBusy] = useState(false);
    const request = useRef<{ email: string; id: string } | null>(null);
    const inFlight = useRef(false);

    const send = async (event: FormEvent) => {
        event.preventDefault();
        if (inFlight.current || !consent) return;
        inFlight.current = true;
        setBusy(true);
        setError('');
        const address = email.trim();
        if (request.current?.email !== address) request.current = { email: address, id: actionId() };
        try {
            const response = await readerPost<SubscriptionResult>(servicePath(service.service_id, 'subscriptions'), {
                email: address, consent: true, action_id: request.current.id,
            });
            setResult(response.status);
            setToken(response.cancel_token ?? null);
            savePreference(subscriptionKey, response.cancel_token ?? null);
        } catch (failure) {
            if (failure instanceof ReaderRequestError && failure.status === 422) {
                setError('Enter a valid email address.');
            } else if (failure instanceof ReaderRequestError && [404, 405, 501].includes(failure.status)) {
                setError('Email delivery is unavailable for this service.');
            } else if (failure instanceof ReaderRequestError && failure.status === 409) {
                setError('Email enrollment has closed. Open the released PDF for this service.');
            } else {
                setError('Email delivery could not be saved. Try again.');
            }
        } finally {
            inFlight.current = false;
            setBusy(false);
        }
    };

    const cancel = async () => {
        if (!token || inFlight.current) return;
        inFlight.current = true;
        setBusy(true);
        setError('');
        try {
            await readerPost<SubscriptionResult>(servicePath(service.service_id, 'subscriptions/cancel'), { cancel_token: token });
            setResult('canceled');
            savePreference(subscriptionKey, null);
            setToken(null);
            setConsent(false);
            request.current = null;
        } catch {
            setError('Email delivery could not be canceled. Try again.');
        } finally {
            inFlight.current = false;
            setBusy(false);
        }
    };

    if (result === 'subscribed') {
        return (
            <div className="space-y-2 text-sm">
                <p role="status">Email delivery saved for {service.name} on {serviceDate(service)}.</p>
                {token && <button className={secondaryButton} type="button" disabled={busy} onClick={() => void cancel()}>Cancel email delivery</button>}
                {error && <p role="alert" className="text-[var(--harmoni-fault)]">{error}</p>}
            </div>
        );
    }
    if (released) return <div className="space-y-2 text-sm">
        {result === 'canceled' && <p role="status">Future email delivery canceled for {service.name} on {serviceDate(service)}.</p>}
        <p>Email enrollment has closed for this edition. You can download the bilingual PDF.</p>
    </div>;
    return (
        <form onSubmit={send} className="space-y-3 text-sm">
            {result === 'canceled' && <p role="status">Email delivery canceled for {service.name} on {serviceDate(service)}.</p>}
            <p>Get one email for {service.name} on {serviceDate(service)} with one PDF containing the complete Indonesian transcript and English translation.</p>
            <label htmlFor={emailId} className="block font-semibold">Email address</label>
            <input id={emailId} className={readerField} type="email" autoComplete="email" value={email} required onChange={event => setEmail(event.target.value)} />
            <label className={`flex min-h-11 items-center gap-3 rounded ${focusRing}`}>
                <input type="checkbox" required checked={consent} onChange={event => setConsent(event.target.checked)} className="size-4 accent-[var(--harmoni-primary)]" />
                Send me this service’s bilingual PDF when it is released.
            </label>
            {error && <p role="alert" className="text-[var(--harmoni-fault)]">{error}</p>}
            <button className={primaryButton} type="submit" disabled={busy}>{busy ? 'Saving…' : 'Save email delivery'}</button>
        </form>
    );
}

export function ReaderServices({ service, services, current, editionId, busy, error, onOpen, onJoin }: {
    service: Service | null;
    services: Service[];
    current: Service | null;
    editionId: string | null;
    busy: boolean;
    error: string;
    onOpen: (service: Service) => void;
    onJoin: (service: Service) => void;
}) {
    const join = current && current.service_id !== service?.service_id;
    return (
        <div className="space-y-4">
            {service
                ? <p><strong>{service.name}</strong> <span className="text-sm text-[var(--harmoni-secondary)]">· {serviceDate(service)}</span></p>
                : <p className="text-sm text-[var(--harmoni-secondary)]">This browser has no service open.</p>}
            {services.length > 1 && (
                <ul className="divide-y divide-[var(--harmoni-divider)] rounded-lg border border-[var(--harmoni-divider)]">
                    {services.map(item => (
                        <li key={item.service_id}>
                            <button type="button" disabled={busy} aria-current={item.service_id === service?.service_id ? 'true' : undefined}
                                onClick={() => onOpen(item)} className={`min-h-11 w-full rounded-lg px-3 text-left text-sm hover:bg-[var(--harmoni-surface)] aria-[current=true]:font-bold ${focusRing}`}>
                                {item.name} · {serviceDate(item)}
                            </button>
                        </li>
                    ))}
                </ul>
            )}
            {join && <button className={primaryButton} type="button" disabled={busy} onClick={() => onJoin(current)}>Join current service · {current.name}</button>}
            {error && <p role="alert" className="text-sm text-[var(--harmoni-fault)]">{error}</p>}
            {service && (
                <section className="space-y-2 border-t border-[var(--harmoni-divider)] pt-3" aria-label="Bilingual PDF">
                    <h3 className="text-sm font-semibold">Bilingual PDF</h3>
                    {editionId && <a className={`${secondaryButton} inline-flex items-center`} href={servicePath(service.service_id, `editions/${encodeURIComponent(editionId)}/pdf`)} download>Download the bilingual PDF</a>}
                    <SubscriptionForm key={service.service_id} service={service} released={Boolean(editionId)} />
                </section>
            )}
        </div>
    );
}
