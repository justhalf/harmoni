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
    const fragment = new URLSearchParams(url.hash.slice(1));
    if (!url.searchParams.has('invite') && !fragment.has('invite')) return;
    url.searchParams.delete('invite');
    if (fragment.has('invite')) {
        fragment.delete('invite');
        url.hash = fragment.toString();
    }
    window.history.replaceState(window.history.state, '', url);
}

const unavailableInvitation = 'This invitation is invalid, expired or already used. Ask AV for a new code.';
const expiredInvitation = 'This invitation has reached its deadline. Ask AV for a new code.';

function invitationUnavailable(error: unknown): boolean {
    return error instanceof ApiError && error.status >= 400 && error.status < 500 && error.status !== 429;
}

function invitationError(error: unknown): string {
    if (error instanceof ApiError && error.status === 429) return 'Too many attempts. Wait a moment before trying again.';
    if (invitationUnavailable(error)) return unavailableInvitation;
    return 'Harmoni is unavailable. Check your connection and try again.';
}

type InvitationPreview = Invitation & { localDeadline?: number };

function capturePreview(invitation: Invitation): InvitationPreview {
    return {
        ...invitation,
        localDeadline: invitation.server_time === undefined ? undefined
            : performance.now() + (invitation.expires_at - invitation.server_time) * 1000,
    };
}

async function currentSession(): Promise<Assignment> {
    const abort = new AbortController();
    const timeout = window.setTimeout(() => abort.abort(), 8_000);
    try {
        return await request<Assignment>('/api/verifier/session', { signal: abort.signal });
    } finally {
        window.clearTimeout(timeout);
    }
}

export default function App() {
    const { appearance, setAppearance } = useAppearance();
    const [code, setCode] = useState(invitationFromLocation);
    const [linkedCode] = useState(code);
    const [invitation, setInvitation] = useState<InvitationPreview | null>(null);
    const [assignment, setAssignment] = useState<Assignment | null>(null);
    const [message, setMessage] = useState('');
    const [isChecking, setIsChecking] = useState(true);
    const [pending, setPending] = useState(false);
    const [canReturn, setCanReturn] = useState(Boolean(linkedCode));

    useEffect(() => {
        function openLinkedInvitation() {
            // Following a fragment link from this tab may leave the current app mounted.
            if (new URLSearchParams(window.location.hash.slice(1)).has('invite')) window.location.reload();
        }
        window.addEventListener('hashchange', openLinkedInvitation);
        return () => window.removeEventListener('hashchange', openLinkedInvitation);
    }, []);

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
                    if (!controller.signal.aborted) setInvitation(capturePreview(nextInvitation));
                } else {
                    const saved = await request<Assignment>('/api/verifier/session', { signal: controller.signal });
                    if (!controller.signal.aborted) setAssignment(saved);
                }
            } catch (error) {
                if (!controller.signal.aborted && (linkedCode || !isUnauthorized(error))) {
                    if (linkedCode && invitationUnavailable(error)) setCode('');
                    setMessage(invitationError(error));
                }
            } finally {
                window.clearTimeout(deadline);
                if (!controller.signal.aborted) setIsChecking(false);
            }
        }
        void start();
        return () => { controller.abort(); window.clearTimeout(deadline); };
    }, [linkedCode]);

    useEffect(() => {
        if (invitation?.localDeadline === undefined || pending) return;
        const timeout = window.setTimeout(() => {
            setInvitation(null);
            setCode('');
            setMessage(expiredInvitation);
        }, Math.max(0, invitation.localDeadline - performance.now()));
        return () => window.clearTimeout(timeout);
    }, [invitation, pending]);

    async function preview(event: FormEvent<HTMLFormElement>) {
        event.preventDefault();
        if (!code.trim() || pending) return;
        setPending(true);
        setCanReturn(true);
        setMessage('');
        try {
            const found = await mutation<Invitation>('/api/verifier/invitations/preview', { code: code.trim() });
            setInvitation(capturePreview(found));
        } catch (error) {
            if (invitationUnavailable(error)) setCode('');
            setMessage(invitationError(error));
        } finally {
            setPending(false);
        }
    }

    function enter(accepted: Assignment) {
        setAssignment(accepted);
        setInvitation(null);
        setCode('');
    }

    async function accept() {
        if (!invitation || pending) return;
        setPending(true);
        setMessage('');
        try {
            enter(await mutation<Assignment>('/api/verifier/invitations/accept', { code: code.trim() }));
        } catch (error) {
            if (!(error instanceof ApiError) || error.status >= 500) {
                // A lost response may still have delivered the session cookie.
                const active = await currentSession().catch(() => null);
                if (invitation.verifier_id && active?.verifier_id === invitation.verifier_id
                    && active.service.service_id === invitation.service.service_id) {
                    enter(active);
                    return;
                }
                setMessage('Harmoni could not confirm acceptance. Try again, or ask AV for a fresh code if this one has already been used.');
                return;
            }
            if (invitationUnavailable(error)) {
                setInvitation(null);
                setCode('');
            }
            setMessage(invitationError(error));
        } finally {
            setPending(false);
        }
    }

    async function returnToSession() {
        if (pending) return;
        setPending(true);
        setMessage('');
        try {
            enter(await currentSession());
        } catch (error) {
            setMessage(isUnauthorized(error) ? 'There is no active verifier sign-in on this device. Use a fresh code from AV.' : invitationError(error));
        } finally {
            setPending(false);
        }
    }

    const leave = useCallback((reason: string) => {
        setCanReturn(false);
        setMessage(reason);
        setAssignment(null);
    }, []);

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
                </> : <>
                    <form className="grid gap-3" onSubmit={(event) => void preview(event)}>
                        <p>Use the invitation link or code issued by AV for your name and service.</p>
                        <label htmlFor="verifier-code" className="font-semibold">Verifier invitation code</label>
                        <input id="verifier-code" className={field} value={code} type="password" autoComplete="off"
                            autoCapitalize="none" spellCheck={false} maxLength={100} required disabled={pending}
                            onChange={(event) => setCode(event.target.value)} />
                        <button className={`${primary} justify-self-start`} disabled={pending || !code.trim()}>
                            {pending && code.trim() ? 'Checking…' : 'Find my invitation'}
                        </button>
                    </form>
                    {canReturn && <button className={`${quiet} justify-self-start`} type="button" disabled={pending}
                        onClick={() => void returnToSession()}>Return to my existing session</button>}
                </>}
                {message && <p className="text-sm text-[var(--harmoni-fault)]" role="alert">{message}</p>}
            </section>
            <AppearanceSelect value={appearance} onChange={setAppearance} />
        </main>
    </>;
}
