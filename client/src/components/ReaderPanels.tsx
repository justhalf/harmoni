import { useLayoutEffect, useId, useRef, useState } from 'react';
import type { FormEvent, ReactNode } from 'react';
import type { FontSize } from './DisplaySettings';
import { focusRing, Icon } from './HarmoniUi';
import { actionId, changedWords, flagLanguage, passageTime, readerPost, ReaderRequestError, readPreference, savePreference, serviceDate, servicePath } from '../readerProtocol';
import type { FlagState, Receipt } from '../hooks/useReaderFlags';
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
            <div className="grid grid-cols-[repeat(auto-fit,minmax(min(100%,5.25rem),1fr))] gap-1 rounded-xl border border-[var(--harmoni-divider)] p-1">
                {options.map(option => (
                    <button
                        key={option.value}
                        type="button"
                        aria-pressed={value === option.value}
                        onClick={() => onChange(option.value)}
                        className={`flex min-h-11 items-center justify-center gap-1 rounded-lg border-2 border-transparent px-1 text-sm aria-pressed:border-[var(--harmoni-boundary)] aria-pressed:bg-[var(--harmoni-primary)] aria-pressed:font-bold aria-pressed:text-[var(--harmoni-on-primary)] ${focusRing}`}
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

interface SubscriptionResult {
    status: 'subscribed' | 'canceled';
    cancel_token?: string;
    email_delivery?: Service['email_delivery'];
}

function SubscriptionForm({ service, released }: { service: Service; released: boolean }) {
    const subscriptionKey = `harmoni-pdf-subscription:${service.service_id}`;
    const emailId = useId();
    const [token, setToken] = useState(() => readPreference(subscriptionKey));
    const [email, setEmail] = useState('');
    const [confirmedDelivery, setConfirmedDelivery] = useState<{ service: Service; status: Service['email_delivery'] }>();
    // The receipt covers the immediate response. A newer service poll can confirm synchronization.
    const latestDelivery = confirmedDelivery && confirmedDelivery.service === service ? confirmedDelivery.status : service.email_delivery;
    const delivery = latestDelivery === 'pending' || latestDelivery === 'ready'
        ? latestDelivery : 'disabled';
    const requestedFor = `${service.name} on ${serviceDate(service)}`;
    const [consent, setConsent] = useState(false);
    const [result, setResult] = useState<'subscribed' | 'canceled' | null>(token ? 'subscribed' : null);
    const [error, setError] = useState('');
    const [busy, setBusy] = useState(false);
    const request = useRef<{ email: string; id: string } | null>(null);
    const inFlight = useRef(false);

    const send = async (event: FormEvent) => {
        event.preventDefault();
        if (inFlight.current || !consent || released || delivery === 'disabled') return;
        inFlight.current = true;
        setBusy(true);
        setError('');
        const address = email.trim();
        if (request.current?.email !== address) request.current = { email: address, id: actionId() };
        try {
            const response = await readerPost<SubscriptionResult>(servicePath(service.service_id, 'subscriptions'), {
                email: address, consent: true, action_id: request.current.id,
            });
            setConfirmedDelivery({ service, status: response.email_delivery ?? delivery });
            setResult(response.status);
            setToken(response.cancel_token ?? null);
            savePreference(subscriptionKey, response.cancel_token ?? null);
        } catch (failure) {
            if (failure instanceof ReaderRequestError && failure.status === 422) {
                setError('Enter a valid email address.');
            } else if (failure instanceof ReaderRequestError && [404, 405, 501].includes(failure.status)) {
                setError('Email delivery is unavailable for this service.');
            } else if (failure instanceof ReaderRequestError && failure.status === 409) {
                setError('Email enrollment is unavailable. Check Your services for a released PDF.');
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
            setConfirmedDelivery(undefined);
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
                <p role="status">
                    {delivery === 'disabled'
                        ? `Email delivery is unavailable for ${requestedFor}. You can still cancel your earlier request.`
                        : released
                            ? `The bilingual PDF for ${requestedFor} has been released.`
                            : delivery === 'pending'
                                ? `Request saved for ${requestedFor}. Waiting for the archive.`
                                : `You’ll receive one bilingual PDF when ${requestedFor} is released.`}
                </p>
                {token && <button className={secondaryButton} type="button" disabled={busy} onClick={() => void cancel()}>Cancel email delivery</button>}
                {error && <p role="alert" className="text-[var(--harmoni-fault)]">{error}</p>}
            </div>
        );
    }
    if (released) return <div className="space-y-2 text-sm">
        {result === 'canceled' && <p role="status">Future email delivery canceled for {service.name} on {serviceDate(service)}.</p>}
        {delivery !== 'disabled' && <p>Email enrollment has closed for this edition. You can download the bilingual PDF.</p>}
    </div>;
    if (delivery === 'disabled') {
        return result === 'canceled' ? <p role="status" className="text-sm">Email delivery canceled for {requestedFor}.</p> : null;
    }
    return (
        <form onSubmit={send} className="space-y-3 text-sm">
            {result === 'canceled' && <p role="status">Email delivery canceled for {service.name} on {serviceDate(service)}.</p>}
            <p>Get one email for {service.name} on {serviceDate(service)} with one PDF containing the complete Indonesian transcript and English translation.</p>
            {delivery === 'pending' && <p>Requests are saved here until the archive connects.</p>}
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
    const join = current?.state === 'live' && current.service_id !== service?.service_id &&
        !services.some(item => item.service_id === current.service_id);
    const others = services.filter(item => item.service_id !== service?.service_id);
    const showPdf = service && (editionId || service.email_delivery === 'pending' || service.email_delivery === 'ready' ||
        readPreference(`harmoni-pdf-subscription:${service.service_id}`));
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
            {service && showPdf && (
                <section className="space-y-2 border-t border-[var(--harmoni-divider)] pt-3" aria-label="Bilingual PDF">
                    <h3 className="text-sm font-semibold">Bilingual PDF</h3>
                    {editionId && <a className={`${secondaryButton} inline-flex items-center`} href={servicePath(service.service_id, `editions/${encodeURIComponent(editionId)}/pdf`)} download>Download the bilingual PDF</a>}
                    <SubscriptionForm key={service.service_id} service={service} released={Boolean(editionId)} />
                </section>
            )}
        </div>
    );
}
