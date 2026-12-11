import { useCallback, useEffect, useState, type FormEvent } from 'react';
import { ApiError, isUnauthorized, mutation, request, singaporeTime, type Assignment, type Invitation } from './api';
import { useAppearance } from './appearance';
import { AppearanceSelect, Brand } from './Identity';
import { card, field, primary, quiet } from './ui';
import Workspace from './Workspace';

function invitationFromLocation(): string {
    const url = new URL(window.location.href);
    return new URLSearchParams(url.hash.slice(1)).get('invite') ?? url.searchParams.get('invite') ?? '';
}

function removeInvitationFromLocation() {
    const url = new URL(window.location.href);
    if (!invitationFromLocation()) return;
    url.searchParams.delete('invite');
    const fragment = new URLSearchParams(url.hash.slice(1));
    fragment.delete('invite');
    url.hash = fragment.toString();
    window.history.replaceState(window.history.state, '', url);
}

function invitationError(error: unknown): string {
    if (error instanceof ApiError) {
        if (error.status === 429) return 'Too many attempts. Wait a moment before trying again.';
        if (error.status >= 400 && error.status < 500) return 'This invitation is invalid, expired or already used. Ask AV for a new code.';
    }
    return 'Harmoni is unavailable. Check your connection and try again.';
}

export default function App() {
    const { appearance, setAppearance } = useAppearance();
    const [code, setCode] = useState(invitationFromLocation);
    const [linkedCode] = useState(code);
    const [invitation, setInvitation] = useState<Invitation | null>(null);
    const [assignment, setAssignment] = useState<Assignment | null>(null);
    const [message, setMessage] = useState('');
    const [isChecking, setIsChecking] = useState(true);
    const [pending, setPending] = useState(false);

    useEffect(() => {
        const controller = new AbortController();
        const deadline = window.setTimeout(() => {
            controller.abort();
            setMessage('Harmoni is unavailable. Check your connection and try again.');
            setIsChecking(false);
        }, 8_000);
        removeInvitationFromLocation();
        async function start() {
            try {
                if (linkedCode) {
                    const nextInvitation = await request<Invitation>('/api/verifier/invitations/preview', {
                        method: 'POST', body: { code: linkedCode }, signal: controller.signal,
                    });
                    if (!controller.signal.aborted) setInvitation(nextInvitation);
                } else {
                    const saved = await request<Assignment>('/api/verifier/session', { signal: controller.signal });
                    if (!controller.signal.aborted) setAssignment(saved);
                }
            } catch (error) {
                if (!controller.signal.aborted && (linkedCode || !isUnauthorized(error))) setMessage(invitationError(error));
            } finally {
                window.clearTimeout(deadline);
                if (!controller.signal.aborted) setIsChecking(false);
            }
        }
        void start();
        return () => { controller.abort(); window.clearTimeout(deadline); };
    }, [linkedCode]);

    async function preview(event: FormEvent<HTMLFormElement>) {
        event.preventDefault();
        if (!code.trim() || pending) return;
        setPending(true);
        setMessage('');
        try {
            setInvitation(await mutation<Invitation>('/api/verifier/invitations/preview', { code: code.trim() }));
        } catch (error) {
            setMessage(invitationError(error));
        } finally {
            setPending(false);
        }
    }

    async function accept() {
        if (pending) return;
        setPending(true);
        setMessage('');
        try {
            const accepted = await mutation<Assignment>('/api/verifier/invitations/accept', { code: code.trim() });
            setAssignment(accepted);
            setInvitation(null);
            setCode('');
        } catch (error) {
            if (!(error instanceof ApiError) || error.status >= 500) {
                // A lost response may still have delivered the session cookie.
                const active = await request<Assignment>('/api/verifier/session').catch(() => null);
                if (active && active.name === invitation?.name && active.service.service_id === invitation.service.service_id) {
                    setAssignment(active);
                    setInvitation(null);
                    setCode('');
                    return;
                }
            }
            setMessage(invitationError(error));
        } finally {
            setPending(false);
        }
    }

    const leave = useCallback((reason: string) => { setMessage(reason); setAssignment(null); }, []);

    if (assignment) {
        return <Workspace
            key={assignment.assignment_id}
            assignment={assignment}
            appearance={appearance}
            onAppearance={setAppearance}
            onLeave={leave}
        />;
    }

    return <>
        <header className="bg-[var(--harmoni-masthead)] text-[var(--harmoni-on-masthead)]">
            <div className="mx-auto flex min-h-12 max-w-6xl flex-wrap items-center gap-x-3 px-4 py-2">
                <Brand />
                <span className="text-sm font-medium">Verifier</span>
            </div>
        </header>
        <main className="mx-auto grid max-w-xl gap-4 p-4 sm:p-8">
            <section className={`${card} grid gap-4 p-5 sm:p-6`} aria-labelledby="verifier-sign-in">
                <h1 id="verifier-sign-in" className="text-xl font-semibold">
                    {invitation ? 'Join as a named verifier' : 'Verifier sign-in'}
                </h1>
                {isChecking ? <p role="status">Checking verifier access…</p> : invitation ? <>
                    <div>
                        <p className="font-semibold">{invitation.name} · {invitation.service.name}</p>
                        <p className="text-sm text-[var(--harmoni-secondary)]">{invitation.service.day}</p>
                    </div>
                    <p>Awaiting invitation acceptance</p>
                    <p className="text-sm text-[var(--harmoni-secondary)]">Accept this unused invitation by {singaporeTime(invitation.expires_at)}. Your service assignment continues after acceptance.</p>
                    <button className={primary} type="button" disabled={pending} onClick={() => void accept()}>
                        {pending ? 'Accepting…' : `Accept as ${invitation.name} · ${invitation.service.name}`}
                    </button>
                    <button className={`${quiet} justify-self-start`} type="button" disabled={pending} onClick={() => { setInvitation(null); setCode(''); setMessage(''); }}>Use a different invitation</button>
                </> : <form className="grid gap-3" onSubmit={(event) => void preview(event)}>
                    <p>Use the invitation link or code issued by AV for your name and service.</p>
                    <label htmlFor="verifier-code" className="font-semibold">Verifier invitation code</label>
                    <input id="verifier-code" className={field} value={code} type="password" autoComplete="off"
                        autoCapitalize="none" spellCheck={false} maxLength={100} required
                        onChange={(event) => setCode(event.target.value)} />
                    <button className={`${primary} justify-self-start`} disabled={pending || !code.trim()}>
                        {pending ? 'Checking…' : 'Find my invitation'}
                    </button>
                </form>}
                {message && <p className="text-sm text-[var(--harmoni-fault)]" role="alert">{message}</p>}
            </section>
            <AppearanceSelect value={appearance} onChange={setAppearance} />
        </main>
    </>;
}
