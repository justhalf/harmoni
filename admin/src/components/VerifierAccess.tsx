import { Fragment, useCallback, useEffect, useLayoutEffect, useRef, useState, type FormEvent } from 'react';
import Confirmation from './Confirmation';
import VerifierHandoff from './VerifierHandoff';
import { ACTION, FIELD, FOCUS, PANEL, PRIMARY, formatSingaporeTime, json, operationId, type RequestAdmin } from '../serviceDesk';
import {
    adminResult, configuredVerifierUrl, groupAccess, inviteLink, rosterPath, serviceAccessPath, verifierPath,
    type AccessRecords, type Handoff, type Invitation, type InvitePurpose, type PersonAccess, type Verifier, type VerifierUsage,
} from '../verifierAccess';

interface VerifierAccessProps {
    verifierOrigin: string;
    request: RequestAdmin;
}
interface PendingAction {
    label: string;
    description: string;
    run: () => Promise<void>;
}
interface Snapshot {
    data: AccessRecords;
    observedAt: number;
}
const buttonRow = 'flex flex-wrap items-center gap-2';
const path = '/api/admin/verifier-access';
const invitationsPath = path + '/invitations';
const states = {
    eligible: 'No access', pending: 'Invited', active: 'Signed in', offline: 'Signed out',
    legacy: 'Earlier access', conflict: 'Name conflict', archived: 'Archived',
};
const roleStatus = (row: PersonAccess, now: number, legacy: boolean): keyof typeof states => {
    if (row.person.archived_at) return 'archived';
    if (row.person.name_conflict) return 'conflict';
    if (row.pending) return 'pending';
    if (row.assignment) return row.assignment.devices?.some(d => !d.revoked_at && d.expires_at > now) ? 'active' : 'offline';
    return legacy ? 'legacy' : 'eligible';
};
const inviteState = {
    expired: 'Invitation expired', withdrawn: 'Invitation withdrawn', replaced: 'Invitation replaced',
    closed: 'Invitation closed', accepted: 'Invitation accepted', pending: 'Awaiting invitation acceptance',
};
const errorMessage = (value: unknown) => value instanceof Error ? value.message : 'The request could not be confirmed.';

export default function VerifierAccess({ verifierOrigin, request }: VerifierAccessProps) {
    const [adding, setAdding] = useState(false);
    const [filter, setFilter] = useState('');
    const [verifiers, setVerifiers] = useState<Verifier[]>([]);
    const [search, setSearch] = useState('');
    const [verifierName, setVerifierName] = useState('');
    const [snapshot, setSnapshot] = useState<Snapshot | null>(null);
    const [fetchError, setFetchError] = useState('');
    const [tick, setTick] = useState(() => performance.now());
    const [error, setError] = useState('');
    const [notice, setNotice] = useState('');
    const [busy, setBusy] = useState(false);
    const [handoff, setHandoff] = useState<Handoff>();
    const [handoffNotice, setHandoffNotice] = useState('');
    const [confirm, setConfirm] = useState<PendingAction | null>(null);
    const [legacy, setLegacy] = useState<{ serviceId: string; data: AccessRecords }>();
    const [usage, setUsage] = useState<VerifierUsage>();
    const [rename, setRename] = useState('');
    const panel = useRef<HTMLDivElement>(null);
    const invocation = useRef<{ element: HTMLElement | null; verifierId: string } | null>(null);
    const shareAttempt = useRef(0);
    const loadSequence = useRef(0);
    const loadInFlight = useRef<number | null>(null);
    const writeLock = useRef(false);
    const operationIds = useRef(new Map<string, string>());
    const mounted = useRef(false);
    const requestRef = useRef(request);
    requestRef.current = request;

    const data = snapshot?.data;
    const now = data && snapshot ? data.server_time + Math.max(0, tick - snapshot.observedAt) / 1000 : Date.now() / 1000;
    const origin = configuredVerifierUrl(data?.verifier_base_url) ?? verifierOrigin;
    const people = data ? groupAccess(data, now, verifiers) : [];
    const handoffRow = handoff ? people.find(row => row.person.verifier_id === handoff.verifier_id) : undefined;
    const isSamePending = handoffRow?.pending?.invitation_id === handoff?.invitation_id;
    const visibleHandoff = !fetchError && isSamePending && handoffRow?.pending?.revealable ? handoff : undefined;

    const invalidateShare = useCallback(() => { shareAttempt.current++; }, []);
    useLayoutEffect(() => {
        mounted.current = true;
        return () => { mounted.current = false; invalidateShare(); };
    }, [invalidateShare]);

    const loadAccess = useCallback(async (background = false) => {
        if (background && loadInFlight.current) return;
        const id = ++loadSequence.current;
        loadInFlight.current = id;
        try {
            const result = await adminResult<AccessRecords & { verifiers: Verifier[] }>(requestRef.current, path);
            if (id !== loadSequence.current || !mounted.current) return;
            setVerifiers(result.verifiers);
            const observedAt = performance.now();
            setSnapshot({ data: result, observedAt });
            setTick(observedAt);
            setFetchError('');
            return result;
        } catch {
            if (id !== loadSequence.current || !mounted.current) return;
            setFetchError('Verifier access could not be refreshed. Check the connection and try again.');
        } finally {
            if (loadInFlight.current === id) loadInFlight.current = null;
        }
    }, []);

    useEffect(() => {
        void loadAccess();
        const timer = window.setInterval(() => void loadAccess(true), 5000);
        const clock = window.setInterval(() => setTick(performance.now()), 1000);
        const refresh = () => {
            if (document.visibilityState === 'visible') {
                setTick(performance.now());
                void loadAccess(true);
            } else {
                setHandoff(undefined);
            }
        };
        window.addEventListener('focus', refresh);
        document.addEventListener('visibilitychange', refresh);
        return () => {
            window.clearInterval(timer);
            window.clearInterval(clock);
            window.removeEventListener('focus', refresh);
            document.removeEventListener('visibilitychange', refresh);
        };
    }, [loadAccess]);

    const focusRow = useCallback((id: string) => {
        requestAnimationFrame(() => {
            (document.getElementById(`verifier-row-${id}`) ?? panel.current)?.focus();
        });
    }, []);
    const closeHandoff = useCallback((resolved?: string) => {
        invalidateShare();
        const origin = invocation.current;
        setHandoff(undefined);
        setHandoffNotice('');
        if (!origin) return;
        invocation.current = null;
        if (resolved) {
            focusRow(origin.verifierId);
            setNotice(resolved);
        } else {
            requestAnimationFrame(() => {
                if (origin.element?.isConnected && !origin.element.hasAttribute('disabled')) origin.element.focus();
                else focusRow(origin.verifierId);
            });
        }
    }, [focusRow, invalidateShare]);

    useEffect(() => {
        if (handoff && !visibleHandoff) {
            if (fetchError) {
                closeHandoff();
                return;
            }
            const accepted = data?.invitations.some(invite => invite.invitation_id === handoff.invitation_id && invite.state === 'accepted');
            closeHandoff(accepted ? `${handoff.name} accepted the invitation.` : isSamePending
                ? 'The original invitation can no longer be displayed.' : 'The displayed invitation is no longer pending.');
        }
    }, [closeHandoff, data, fetchError, handoff, isSamePending, visibleHandoff]);

    const write = async (run: () => Promise<void>) => {
        if (writeLock.current) return;
        writeLock.current = true;
        setBusy(true);
        setError('');
        setNotice('');
        try {
            await run();
        } catch (cause) {
            const reconciled = await loadAccess();
            setError(`${errorMessage(cause)}${!reconciled ? ' Reload the verifier list to confirm its latest state.' : ''}`);
        } finally {
            writeLock.current = false;
            setBusy(false);
        }
    };

    const updatePerson = (person: Verifier) => setVerifiers(previous => [
        ...previous.filter(item => item.verifier_id !== person.verifier_id), person,
    ].sort((a, b) => a.name.localeCompare(b.name)));

    const openUsage = async (id: string) => {
        const result = await adminResult<VerifierUsage>(request, `${verifierPath(id)}/usage`);
        setUsage(result);
        setLegacy(undefined);
        setRename(result.name);
        requestAnimationFrame(() => document.getElementById('verifier-roster-inspection')?.focus());
    };

    const addVerifier = (event: FormEvent) => {
        event.preventDefault();
        if (!verifierName.trim()) return;
        void write(async () => {
            const person = await adminResult<Verifier & { created: boolean }>(request, rosterPath, json({ name: verifierName }));
            updatePerson(person);
            await loadAccess();
            setVerifierName('');
            setSearch('');
            setFilter('');
            setAdding(false);
            if (person.archived_at || person.name_conflict) {
                await openUsage(person.verifier_id);
            } else {
                setUsage(undefined);
                focusRow(person.verifier_id);
            }
            setNotice(person.created ? `${person.name} added to the roster.`
                : person.archived_at ? `${person.name} is archived. Restore this verifier to invite them again.`
                : `${person.name} is already on the roster.`);
        });
    };

    const reveal = (id: string) => adminResult<Handoff>(request, `${invitationsPath}/${encodeURIComponent(id)}/reveal`, { method: 'POST' });
    const openHandoff = (record: Handoff) => {
        if (!mounted.current || !record.verification_code) return;
        setHandoffNotice('');
        setHandoff(record);
    };
    const rememberedId = (key: string) => {
        const id = operationIds.current.get(key) ?? operationId();
        operationIds.current.set(key, id);
        return id;
    };
    const issue = (id: string, purpose: InvitePurpose = 'first_access') => {
        if (!id) return;
        const old = people.find(row => row.person.verifier_id === id)?.pending;
        invocation.current = { element: document.activeElement as HTMLElement | null, verifierId: id };
        void write(async () => {
            if (old) {
                if (old.revealable) openHandoff(await reveal(old.invitation_id));
                else {
                    setNotice('An earlier invitation is still pending. Use Replace invitation for a shareable link.');
                    focusRow(id);
                }
                return;
            }
            const key = `${path}/${id}/${purpose}`;
            const issued = await adminResult<Omit<Invitation, 'state'> & { verification_code?: string; state: Invitation['state'] | 'assigned' }>(
                request, invitationsPath, json({ verifier_id: id, purpose, action_id: rememberedId(key) }));
            operationIds.current.delete(key);
            await loadAccess();
            if (!mounted.current) return;
            if (issued.verification_code) openHandoff(issued as Handoff);
            else if (issued.invitation_id && issued.revealable) openHandoff(await reveal(issued.invitation_id));
            else if (issued.state === 'assigned') {
                const name = verifiers.find(person => person.verifier_id === id)?.name ?? 'This verifier';
                setNotice(`${name} already has access to all services.`);
            }
            else setNotice('This invitation is no longer current or was issued by an earlier version.');
        });
    };

    const share = (invite: Invitation, field?: 'link' | 'code') => {
        invocation.current ??= { element: document.activeElement as HTMLElement | null, verifierId: invite.verifier_id };
        if (writeLock.current) return;
        // A fresh reveal protects copy from other operators' changes since the last poll.
        writeLock.current = true;
        const attempt = ++shareAttempt.current;
        setBusy(true);
        setError('');
        setHandoffNotice('');
        void (async () => {
            try {
                const fresh = await reveal(invite.invitation_id);
                if (attempt !== shareAttempt.current || !mounted.current) return;
                if (!field) {
                    openHandoff(fresh);
                    return;
                }
                const name = field === 'link' ? 'Private link' : 'Manual code';
                try {
                    await navigator.clipboard.writeText(field === 'link'
                        ? inviteLink(origin, fresh.verification_code) : fresh.verification_code);
                    if (attempt !== shareAttempt.current || !mounted.current) return;
                    setHandoffNotice(`${name} copied.`);
                    setNotice(`${name} copied.`);
                } catch {
                    if (attempt !== shareAttempt.current || !mounted.current) return;
                    openHandoff(fresh);
                    setHandoffNotice(`${name} could not be copied. Select it to copy manually.`);
                }
            } catch (cause) {
                if (attempt !== shareAttempt.current || !mounted.current) return;
                setHandoff(undefined);
                setError(errorMessage(cause));
                await loadAccess();
                invocation.current = null;
                focusRow(invite.verifier_id);
            } finally {
                writeLock.current = false;
                setBusy(false);
            }
        })();
    };

    const replaceInvite = (invite: Invitation) => {
        const all = invite.pending_count > 1;
        const label = all ? 'Replace all invitations' : 'Replace invitation';
        invocation.current = { element: document.activeElement as HTMLElement | null, verifierId: invite.verifier_id };
        setConfirm({
            label,
            description: `${all ? `All ${invite.pending_count} pending invitations` : 'The current code, link and QR'} for ${invite.name} will stop working. The new invitation will have a fresh deadline.`,
            run: async () => {
                const key = `${invitationsPath}/${invite.invitation_id}/replace`;
                const replacement = await adminResult<Invitation>(request, key,
                    json({ action_id: rememberedId(key), expected_version: invite.version, all_pending: all }));
                operationIds.current.delete(key);
                await loadAccess();
                if (!mounted.current) return;
                openHandoff(await reveal(replacement.invitation_id));
            },
        });
    };

    const withdrawInvite = (invite: Invitation) => {
        const all = invite.pending_count > 1;
        const label = all ? 'Withdraw all invitations' : 'Withdraw invitation';
        setConfirm({
            label,
            description: `${invite.name} will lose access to ${all ? `all ${invite.pending_count} pending codes, links and QR codes` : 'this invitation’s code, link and QR'}.`,
            run: async () => {
                await adminResult<void>(request, `${invitationsPath}/${invite.invitation_id}?expected_version=${invite.version}&all_pending=${all}`, { method: 'DELETE' });
                setNotice(`${label === 'Withdraw invitation' ? 'Invitation withdrawn' : 'Invitations withdrawn'} for ${invite.name}.`);
                await loadAccess();
                await openUsage(invite.verifier_id);
            },
        });
    };

    const changeRoster = (person: VerifierUsage, action: 'delete' | 'archive' | 'restore') => {
        const label = action === 'delete' ? 'Delete verifier' : action === 'archive' ? 'Archive verifier' : 'Restore verifier';
        const description = action === 'delete'
            ? `${person.name} will be permanently removed from the roster and the obsolete invitation records for all services.`
            : action === 'archive' ? `${person.name} will be archived. Past corrections will still show their name.`
                : `${person.name} will appear on the active roster again. To grant access, send a new invitation.`;
        setConfirm({
            label, description, run: async () => {
                const url = verifierPath(person.verifier_id);
                if (action === 'delete') {
                    await adminResult<void>(request, `${url}?expected_version=${person.version}`, { method: 'DELETE' });
                    setVerifiers(previous => previous.filter(item => item.verifier_id !== person.verifier_id));
                    setUsage(undefined);
                } else {
                    const result = await adminResult<Verifier>(request, url,
                        { ...json({ archived: action === 'archive', expected_version: person.version }), method: 'PATCH' });
                    updatePerson(result);
                    setUsage(undefined);
                }
                setNotice(`${person.name} ${action === 'delete' ? 'deleted' : action === 'archive' ? 'archived' : 'restored'}.`);
                await loadAccess();
                requestAnimationFrame(() => (document.getElementById(`verifier-row-${person.verifier_id}`) ?? panel.current)?.focus());
            },
        });
    };

    const blocked = busy || !data || Boolean(fetchError);
    const canIssue = !blocked && data?.issuing_available !== false && data?.can_invite;
    const isLegacy = (person: Verifier) => Boolean(data?.legacy_verifier_ids?.includes(person.verifier_id));
    const status = (row: PersonAccess) => roleStatus(row, now, isLegacy(row.person));
    const filtered = people.filter(row => (!filter || status(row) === filter)
        && row.person.name.toLocaleLowerCase().includes(search.trim().toLocaleLowerCase()));
    const addButton = <button type="button" aria-expanded={adding} disabled={blocked} className={people.length ? ACTION : PRIMARY}
        onClick={() => { setAdding(true); setUsage(undefined); requestAnimationFrame(() => document.getElementById('new-verifier')?.focus()); }}>
        <span className="mr-1 text-lg" aria-hidden="true">+</span>Add verifier
    </button>;

    const endAccess = (person: Verifier, url: string, label: string, description: string) => {
        setConfirm({
            label, description, run: async () => {
                const result = await adminResult<{ transfer_pending?: boolean } | undefined>(request, url, { method: 'DELETE' });
                setNotice(result?.transfer_pending ? 'Revoked at the booth. Archive confirmation is pending.' : `Access updated for ${person.name}.`);
                await loadAccess();
                await openUsage(person.verifier_id);
            },
        });
    };

    const details = (row: PersonAccess, person: VerifierUsage) => {
        const item = row.assignment;
        const old = legacy?.data;
        const oldGrant = old?.assignments.find(a => a.verifier_id === person.verifier_id && !a.revoked_at);
        const oldInvite = old?.invitations.find(i => i.verifier_id === person.verifier_id && i.state === 'pending');
        const canRevoke = !blocked && !old?.authority_unavailable;
        return <section id="verifier-roster-inspection" tabIndex={-1} aria-label={`Manage ${person.name}`} className={`grid gap-3 text-sm ${FOCUS}`}>
            <div className="flex flex-wrap justify-between gap-2">
                <h3 className="self-center break-words text-base font-bold">Manage {person.name}</h3>
                <button type="button" className={ACTION} onClick={() => { setUsage(undefined); focusRow(person.verifier_id); }}>Close details</button>
            </div>
            {row.pending && <div className={buttonRow}>
                <button type="button" className={ACTION} disabled={!canIssue} onClick={() => replaceInvite(row.pending!)}>
                    {row.pending.pending_count > 1 ? 'Replace all invitations' : 'Replace invitation'}
                </button>
                <button type="button" className={ACTION} disabled={blocked} onClick={() => withdrawInvite(row.pending!)}>
                    {row.pending.pending_count > 1 ? 'Withdraw all invitations' : 'Withdraw invitation'}
                </button>
            </div>}
            {item && <div className="grid gap-2">
                <strong>All services · accepted {formatSingaporeTime(item.accepted_at)}</strong>
                {item.devices?.map(device => {
                    const active = !device.revoked_at && device.expires_at > now;
                    return <div key={device.session_id} className="flex flex-wrap items-center justify-between gap-2">
                        <span>Signed in {formatSingaporeTime(device.created_at)} · {device.revoked_at ? 'Revoked' : active ? 'Active' : 'Expired'}</span>
                        {active && <button type="button" className={ACTION} disabled={blocked} onClick={() =>
                            endAccess(person, `${path}/assignments/${item.assignment_id}/sessions/${device.session_id}`, 'Revoke this device',
                                `${person.name} will need a new sign-in code on this device. Other devices keep access.`)}>Revoke this device</button>}
                    </div>;
                })}
                <button type="button" className={`${ACTION} justify-self-start text-harmoni-fault`} disabled={blocked} onClick={() =>
                    endAccess(person, `${path}/assignments/${item.assignment_id}`, 'Revoke access across services',
                        `Sign ${person.name} out on every device and cancel any pending device invitation. Earlier access granted to individual services must be revoked separately.`)}>
                    Revoke access across services
                </button>
            </div>}
            {person.services.some(entry => entry.active_assignment || entry.pending_invitation) && <div className="grid gap-2">
                <strong>Earlier service-specific access</strong>
                {person.services.filter(entry => entry.active_assignment || entry.pending_invitation).map(entry => {
                    const root = serviceAccessPath(entry.service_id);
                    return <div key={entry.service_id} className={buttonRow}>
                        <span>{entry.name} · {entry.service_day}</span>
                        {legacy?.serviceId !== entry.service_id
                            ? <button type="button" className={ACTION} disabled={blocked} onClick={() => void write(async () => {
                                const record = await adminResult<AccessRecords>(request, root + '/invitations');
                                setLegacy({ serviceId: entry.service_id, data: record });
                            })}>Review earlier access</button>
                            : <>
                                {old?.authority_unavailable && <span role="status">Archive unavailable. Try again later.</span>}
                                {oldGrant && <button type="button" className={ACTION} disabled={!canRevoke} onClick={() =>
                                    endAccess(person, root + '/assignments/' + oldGrant.assignment_id, 'End earlier access',
                                        `End the original assignment for ${entry.name} on ${entry.service_day}.`)}>End earlier access</button>}
                                {oldInvite && <button type="button" className={ACTION} disabled={!canRevoke} onClick={() =>
                                    endAccess(person, `${root}/invitations/${oldInvite.invitation_id}?expected_version=${oldInvite.version}&all_pending=true`, 'Withdraw earlier invitations',
                                        `Close every pending invitation for ${person.name} for ${entry.name} on ${entry.service_day}.`)}>Withdraw earlier invitations</button>}
                                {!oldGrant && !oldInvite && !old?.authority_unavailable && <span>No active access found.</span>}
                            </>}
                    </div>;
                })}
            </div>}
            {!!(row.earlierInvites.length || row.earlierAssignments.length) && <details>
                <summary className="min-h-11 cursor-pointer py-3 font-semibold">Invitation history</summary>
                <ul className="space-y-1 text-harmoni-muted">
                    {row.earlierInvites.map(invite => <li key={invite.invitation_id}>{inviteState[invite.state]} · {formatSingaporeTime(invite.withdrawn_at ?? invite.closed_at ?? invite.expired_at ?? invite.expires_at)}</li>)}
                    {row.earlierAssignments.map(grant => <li key={grant.assignment_id}>Access revoked · {formatSingaporeTime(grant.revoked_at)}</li>)}
                </ul>
            </details>}
            <form className="flex flex-wrap items-end gap-2" onSubmit={event => {
                event.preventDefault();
                if (!rename.trim() || rename.trim() === person.name) return;
                void write(async () => {
                    const result = await adminResult<Verifier>(request, verifierPath(person.verifier_id),
                        { ...json({ name: rename, expected_version: person.version }), method: 'PATCH' });
                    await loadAccess();
                    await openUsage(result.verifier_id);
                    setNotice(`Verifier renamed to ${result.name}.`);
                });
            }}>
                <label className="grid min-w-0 gap-1 font-semibold">Verifier name
                    <input className={FIELD} value={rename} onChange={event => setRename(event.target.value)} maxLength={100} required />
                </label>
                <button type="submit" className={ACTION} disabled={blocked || !rename.trim() || rename.trim() === person.name}>Rename verifier</button>
            </form>
            <div className={buttonRow}>
                {person.can_delete && !row.pending && !item && <button type="button" className={ACTION} disabled={blocked} onClick={() => changeRoster(person, 'delete')}>Delete verifier…</button>}
                {!person.archived_at && person.can_archive && !row.pending && !item && <button type="button" className={ACTION} disabled={blocked} onClick={() => changeRoster(person, 'archive')}>Archive verifier…</button>}
                {!!person.archived_at && <button type="button" className={ACTION} disabled={blocked} onClick={() => changeRoster(person, 'restore')}>Restore verifier…</button>}
            </div>
        </section>;
    };

    return <section aria-labelledby="verifier-access-heading" className={`${PANEL} space-y-4`}>
        <div className="flex flex-wrap items-center justify-between gap-3">
            <div>
                <h2 id="verifier-access-heading" className="text-xl font-bold">Verifiers</h2>
                <p className="mt-1 text-sm text-harmoni-muted">Each new invitation covers all services, including future ones.</p>
            </div>
            <div className={buttonRow}>
                <a className={ACTION} href={origin} target="_blank" rel="noreferrer">Open verifier view</a>
                {!!people.length && !adding && addButton}
            </div>
        </div>
        <div className={`space-y-3 ${FOCUS}`} ref={panel} tabIndex={-1}>
            {fetchError && <div role="alert" className={`${buttonRow} text-sm text-harmoni-fault`}>
                {fetchError}<button type="button" className={ACTION} onClick={() => void loadAccess()}>Retry</button>
            </div>}
            {!data && !fetchError && <p role="status">Loading verifiers…</p>}
            {data?.issuing_available === false && <p role="status" className="text-sm text-harmoni-fault">Invitation codes are unavailable. Check the invitation key in booth settings.</p>}
            {data?.archive_sync_pending && <p role="status" className="text-sm font-semibold">
                <span aria-hidden="true">◷ </span>Access changed at the booth. The archive has yet to confirm the changes.
            </p>}
            {error && <p role="alert" className="break-words text-sm text-harmoni-fault">{error}</p>}
            {notice && <p role="status" className="break-words text-sm">{notice}</p>}
            {adding && <form className="flex flex-wrap items-end gap-2 rounded-lg border border-harmoni-border p-3" onSubmit={addVerifier}>
                <label className="grid min-w-0 flex-[1_1_13rem] gap-1 text-sm font-semibold">Verifier name
                    <input id="new-verifier" className={FIELD} value={verifierName} disabled={busy} onChange={event => setVerifierName(event.target.value)} maxLength={100} required />
                </label>
                <button className={PRIMARY} disabled={blocked || !verifierName.trim()}>Save verifier</button>
                <button type="button" className={ACTION} disabled={busy} onClick={() => { setAdding(false); setVerifierName(''); }}>Cancel</button>
            </form>}
            {data && !people.length && !adding && !fetchError && <div className="grid justify-items-center gap-3 rounded-lg border border-dashed border-harmoni-border p-8">
                <p className="font-semibold">No verifiers yet</p>
                {addButton}
            </div>}
            {!!people.length && <>
                <div className="flex flex-wrap items-end gap-3">
                    <label className="grid min-w-0 grow basis-52 gap-1 text-sm font-semibold">Find verifier
                        <input type="search" value={search} placeholder="Search by name" className={FIELD} onChange={event => setSearch(event.target.value)} />
                    </label>
                    <label className="grid min-w-0 grow basis-44 gap-1 text-sm font-semibold sm:grow-0">Access status
                        <select className={FIELD} value={filter} onChange={event => setFilter(event.target.value)}>
                            <option value="">All statuses</option>
                            {Object.entries(states).map(([key, label]) => <option key={key} value={key}>{label}</option>)}
                        </select>
                    </label>
                    <p className="py-3 text-sm text-harmoni-muted" aria-live="polite">{filtered.length} of {people.length}</p>
                </div>
                {!filtered.length ? <div className={buttonRow}>
                    <span>No matching verifiers.</span>
                    <button type="button" className={ACTION} onClick={() => { setSearch(''); setFilter(''); }}>Clear filters</button>
                </div> : <table aria-label="Verifiers" className="block w-full table-fixed text-left text-sm md:table">
                    <thead className="sr-only text-harmoni-muted md:not-sr-only md:table-header-group">
                        <tr className="border-b border-harmoni-divider">
                            <th scope="col" className="w-[23%] px-2 py-3">Name</th>
                            <th scope="col" className="w-[28%] px-2 py-3">Access</th>
                            <th scope="col" className="px-2 py-3 md:text-right">Actions</th>
                        </tr>
                    </thead>
                    <tbody className="grid gap-2 md:table-row-group">
                        {filtered.map(row => {
                            const { person, pending, assignment } = row;
                            const id = person.verifier_id;
                            const state = status(row);
                            const devices = assignment?.devices?.filter(d => !d.revoked_at && d.expires_at > now).length ?? 0;
                            const expanded = usage?.verifier_id === id;
                            const tone = state === 'active' ? 'text-harmoni-live' : state === 'conflict' ? 'text-harmoni-fault' : 'text-harmoni-muted';
                            return <Fragment key={id}>
                                <tr id={`verifier-row-${id}`} tabIndex={-1} className={`grid gap-2 rounded-lg border border-harmoni-divider p-3 md:table-row md:border-0 md:border-b ${FOCUS}`}>
                                    <th scope="row" id={`verifier-name-${id}`} className="min-w-0 break-words text-base [overflow-wrap:anywhere] md:px-2 md:py-4">{person.name}</th>
                                    <td className="md:px-2 md:py-3">
                                        <span className={`font-semibold ${tone}`}>{states[state]}</span>
                                        {pending && <p className="text-harmoni-muted">Expires {formatSingaporeTime(pending.expires_at)}</p>}
                                        {pending && !pending.revealable && <p className="text-harmoni-muted">Replace this invitation to share a link.</p>}
                                        {assignment && <p className="text-harmoni-muted">{devices} active {devices === 1 ? 'device' : 'devices'}</p>}
                                        {isLegacy(person) && <p className="text-harmoni-muted">Service-specific access remains.</p>}
                                        {person.name_conflict && <p className="text-harmoni-muted">Rename before inviting.</p>}
                                    </td>
                                    <td className="md:px-2 md:py-3">
                                        <div className={`${buttonRow} md:justify-end`}>
                                            {pending?.revealable && <>
                                                <button type="button" className={PRIMARY} aria-describedby={`verifier-name-${id}`} disabled={blocked} onClick={() => { invocation.current = null; share(pending, 'link'); }}>Copy link</button>
                                                <button type="button" className={ACTION} aria-describedby={`verifier-name-${id}`} disabled={blocked} onClick={() => { invocation.current = null; share(pending); }}>View invitation</button>
                                            </>}
                                            {!pending && !person.archived_at && !person.name_conflict &&
                                                <button type="button" aria-describedby={`verifier-name-${id}`} className={devices ? ACTION : PRIMARY} disabled={!canIssue}
                                                    onClick={() => issue(id, assignment ? 'device_sign_in' : 'first_access')}>
                                                    {assignment ? devices ? 'Invite another device' : 'Get sign-in code' : 'Invite verifier'}
                                                </button>}
                                            <button type="button" className={ACTION} aria-label={`Manage ${person.name}`} aria-expanded={expanded}
                                                disabled={blocked} onClick={() => expanded ? setUsage(undefined) : void write(() => openUsage(id))}>Manage</button>
                                        </div>
                                    </td>
                                </tr>
                                {expanded && <tr className="block md:table-row"><td colSpan={3} className="block rounded-lg border border-harmoni-divider p-4 md:table-cell">{details(row, usage)}</td></tr>}
                            </Fragment>;
                        })}
                    </tbody>
                </table>}
            </>}
        </div>
        {visibleHandoff && <VerifierHandoff key={visibleHandoff.invitation_id} handoff={visibleHandoff} origin={origin}
            serviceLabel="Private invitation · All current and future services" now={now} pending={busy} notice={handoffNotice}
            onClose={() => closeHandoff()} onCopy={field => share(visibleHandoff, field)} />}
        {confirm && <Confirmation title={`${confirm.label}?`} confirmLabel={confirm.label} onCancel={() => setConfirm(null)} onConfirm={() => {
            setConfirm(null);
            void write(confirm.run);
        }}>{confirm.description}</Confirmation>}
    </section>;
}
