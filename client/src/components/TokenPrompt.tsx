import { useEffect, useState } from 'react';
import type { FormEvent } from 'react';
import { focusRing, HarmoniBrand, Icon, LanguagePair, StatusBadge } from './HarmoniUi';

interface TokenPromptProps {
    onTokenSubmit: (token: string) => void;
    error?: string;
    isLoading?: boolean;
    embedded?: boolean;
}

export default function TokenPrompt({ onTokenSubmit, error, isLoading = false, embedded = false }: TokenPromptProps) {
    const [inputVal, setInputVal] = useState('');
    const [serverStatus, setServerStatus] = useState<'checking' | 'online' | 'offline'>('checking');

    useEffect(() => {
        const controller = new AbortController();
        const checkServer = async () => {
            try {
                const res = await fetch('/health', { signal: controller.signal, cache: 'no-store' });
                if (!controller.signal.aborted) setServerStatus(res.ok ? 'online' : 'offline');
            } catch {
                if (!controller.signal.aborted) setServerStatus('offline');
            }
        };
        void checkServer();
        const interval = setInterval(checkServer, 5000);
        return () => {
            controller.abort();
            clearInterval(interval);
        };
    }, []);

    const handleSubmit = (event: FormEvent<HTMLFormElement>) => {
        event.preventDefault();
        if (inputVal.trim() && !isLoading && serverStatus === 'online') {
            onTokenSubmit(inputVal.trim());
        }
    };

    const Container = embedded ? 'div' : 'main';

    return (
        <Container className={`grid ${embedded ? 'min-h-full [@media(max-height:30rem)]:py-1' : 'min-h-dvh'} place-items-center bg-paper pb-[max(1.25rem,env(safe-area-inset-bottom))] pl-[max(1rem,env(safe-area-inset-left))] pr-[max(1rem,env(safe-area-inset-right))] pt-[max(1.25rem,env(safe-area-inset-top))] text-ink dark:bg-navy dark:bg-[radial-gradient(ellipse_at_23%_12%,#203448_0%,transparent_55%)] dark:text-ivory sm:pl-[max(2rem,env(safe-area-inset-left))] sm:pr-[max(2rem,env(safe-area-inset-right))]`}>
            <div className={`mx-auto grid w-full max-w-md overflow-hidden rounded-3xl border border-[var(--harmoni-divider)] bg-[var(--harmoni-surface)] shadow-xl shadow-navy/10 dark:shadow-black/20 md:max-w-[59rem] md:grid-cols-[1.15fr_1fr] ${embedded ? '[@media(max-height:30rem)]:max-w-lg' : ''}`}>
                <section className={`flex min-w-0 flex-col gap-7 border-b border-line-light bg-[radial-gradient(ellipse_at_right_top,#e9ddc5_0%,transparent_70%)] p-6 dark:border-line dark:bg-[radial-gradient(ellipse_at_right_top,#2d3a46_0%,transparent_80%)] sm:p-9 md:min-h-[25rem] md:gap-12 md:border-b-0 md:border-r md:p-10 ${embedded ? 'max-md:[@media(max-height:46rem)]:hidden [@media(max-height:30rem)]:hidden' : ''}`}>
                    {!embedded && <HarmoniBrand />}
                    <div className="my-auto">
                        <h1 className="max-w-[11ch] text-pretty font-display text-[clamp(2.25rem,6vw,4rem)] leading-[1.02] tracking-tight">Follow the service in English</h1>
                        <LanguagePair className="mt-5 text-sm text-gold-ink dark:text-gold" />
                    </div>
                    <p className="hidden text-sm text-muted-light dark:text-muted md:block">Gereja Presbyterian Bukit Batok</p>
                </section>
                <section aria-labelledby="join-title" className={`self-center p-6 sm:p-9 md:p-10 ${embedded ? '[@media(max-height:30rem)]:col-span-full [@media(max-height:30rem)]:p-3' : ''}`}>
                    <div className="[@media(max-height:30rem)]:flex [@media(max-height:30rem)]:flex-wrap-reverse [@media(max-height:30rem)]:items-center [@media(max-height:30rem)]:justify-between">
                        <StatusBadge tone={serverStatus === 'offline' ? 'attention' : 'neutral'}>
                            {serverStatus === 'online' ? 'Ready to join' : serverStatus === 'offline' ? 'Service unavailable' : 'Checking connection'}
                        </StatusBadge>
                        <h2 id="join-title" className="mt-4 text-2xl font-semibold tracking-tight [@media(max-height:30rem)]:order-first [@media(max-height:30rem)]:mt-0 [@media(max-height:30rem)]:text-xl">Join the service</h2>
                    </div>
                    <p id="passphrase-help" className="mt-2 text-sm leading-relaxed text-muted-light dark:text-muted">
                        {serverStatus === 'offline'
                            ? 'Harmoni will check the connection again automatically.'
                            : 'Ask the church team for today’s passphrase to open the live captions.'}
                    </p>
                    <form onSubmit={handleSubmit} className="mt-6 space-y-4 [@media(max-height:30rem)]:mt-2 [@media(max-height:30rem)]:space-y-2">
                        <div>
                            <label htmlFor="token" className="mb-2 block text-sm font-semibold">Session passphrase</label>
                            <input
                                id="token"
                                type="text"
                                autoComplete="off"
                                autoCapitalize="none"
                                spellCheck={false}
                                aria-describedby="passphrase-help"
                                aria-invalid={error ? true : undefined}
                                value={inputVal}
                                onChange={(event) => setInputVal(event.target.value)}
                                disabled={serverStatus !== 'online'}
                                className={`harmoni-input min-h-12 w-full rounded-xl border border-[var(--harmoni-boundary)] px-4 py-3 text-base disabled:opacity-60 ${focusRing}`}
                                placeholder="Enter passphrase"
                                required
                            />
                        </div>
                        {error && <p role="alert" className="rounded-xl bg-red-100 px-3 py-2 text-sm text-red-900 dark:bg-red-950/50 dark:text-red-200">{error}</p>}
                        <button
                            type="submit"
                            disabled={isLoading || serverStatus !== 'online'}
                            className={`flex min-h-12 w-full items-center justify-center gap-2 rounded-xl bg-[var(--harmoni-primary,#294B73)] px-4 py-3 text-sm font-bold text-[var(--harmoni-on-primary,#F5F1E7)] underline-offset-2 enabled:hover:underline disabled:opacity-45 ${focusRing}`}
                        >
                            {isLoading ? 'Verifying…' : 'Open live captions'}
                            {!isLoading && <Icon name="arrowRight" className="size-4" />}
                        </button>
                    </form>
                </section>
            </div>
        </Container>
    );
}
