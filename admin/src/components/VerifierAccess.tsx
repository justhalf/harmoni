import { useCallback, useEffect, useLayoutEffect, useRef, useState, type FormEvent } from 'react';
import Confirmation from './Confirmation';
import VerifierHandoff from './VerifierHandoff';
import { ACTION, FIELD, FOCUS, PANEL, PRIMARY, formatSingaporeTime, json, operationId, type RequestAdmin, type Service } from '../serviceDesk';
import {
    adminResult, configuredVerifierUrl, groupAccess, inviteLink, rosterPath, serviceAccessPath, serviceLabel, verifierPath,
    type AccessRecords, type Handoff, type Invitation, type InvitePurpose, type PersonAccess, type Verifier, type VerifierUsage,
} from '../verifierAccess';

interface VerifierAccessProps {
    services: Service[];
    selectedServiceId?: string;
    verifierOrigin: string;
    request: RequestAdmin;
    prepare: (name?: string) => Promise<Service | null>;
}
interface PendingAction {
    label: string;
    description: string;
    run: () => Promise<void>;
}
interface Snapshot {
    path: string;
    data: AccessRecords;
    observedAt: number;
}
const buttonRow = 'flex flex-wrap items-center gap-2';
const rowStyle = 'min-w-0 space-y-2 rounded-lg border border-harmoni-border p-3';
const inviteState = {
    expired: 'Invitation expired', withdrawn: 'Invitation withdrawn', replaced: 'Invitation replaced',
    closed: 'Invitation closed', accepted: 'Invitation accepted', pending: 'Awaiting invitation acceptance',
};
const errorMessage = (value: unknown) => value instanceof Error ? value.message : 'The request could not be confirmed.';

export default function VerifierAccess({ services, selectedServiceId, verifierOrigin, request, prepare }: VerifierAccessProps) {
    const [selectedService, setSelectedService] = useState(() => new URL(window.location.href).searchParams.get('verifier_service'));
    const selection = selectedService ?? selectedServiceId;
    const listedService = services.find(item => item.service_id === selection);
    const [extraService, setExtraService] = useState<Service>();
    const [serviceError, setServiceError] = useState<string>();
    const service = listedService ?? (extraService?.service_id === selection ? extraService : undefined);
    const serviceOptions = service && !listedService ? [...services, service] : services;
    const missingService = selection && !service ? selection : '';
    const serviceId = service?.service_id ?? '';
    const path = serviceId ? serviceAccessPath(serviceId) : '';
    const invitationsPath = `${path}/invitations`;
    const [verifiers, setVerifiers] = useState<Verifier[]>([]);
    const [rosterError, setRosterError] = useState('');
    const [selectedVerifier, setSelectedVerifier] = useState('');
    const [search, setSearch] = useState('');
    const [verifierName, setVerifierName] = useState('');
    const [prepareType, setPrepareType] = useState('KU1');
    const [customName, setCustomName] = useState('');
    const [snapshot, setSnapshot] = useState<Snapshot | null>(null);
    const [fetchError, setFetchError] = useState('');
    const [tick, setTick] = useState(() => performance.now());
    const [error, setError] = useState('');
    const [notice, setNotice] = useState<{ text: string; historyId?: string }>();
    const [pane, setPane] = useState<'current' | 'history' | 'roster'>('current');
    const [busy, setBusy] = useState(false);
    const [handoff, setHandoff] = useState<{ path: string; data: Handoff }>();
    const [handoffNotice, setHandoffNotice] = useState('');
    const [confirm, setConfirm] = useState<PendingAction | null>(null);
    const [usage, setUsage] = useState<VerifierUsage>();
    const [rename, setRename] = useState('');
    const panel = useRef<HTMLDivElement>(null);
    const invocation = useRef<{ element: HTMLElement | null; verifierId: string } | null>(null);
    const shareAttempt = useRef(0);
    const loadSequence = useRef(0);
    const loadInFlight = useRef<{ path: string; id: number } | null>(null);
    const writeLock = useRef(false);
    const operationIds = useRef(new Map<string, string>());
    const currentPath = useRef(path);
    const requestRef = useRef(request);
    requestRef.current = request;

    const data = snapshot?.path === path ? snapshot.data : null;
    const now = data && snapshot ? data.server_time + Math.max(0, tick - snapshot.observedAt) / 1000 : Date.now() / 1000;
    const origin = configuredVerifierUrl(data?.verifier_base_url) ?? verifierOrigin;
    const authorityPending = data?.authority_pending || data?.authority === 'transfer_pending';
    const authorityUnavailable = data?.authority_unavailable || data?.authority === 'archive_unavailable';
    const authorityBlocked = authorityPending || authorityUnavailable;
    const people = data ? groupAccess(data, now) : [];
    const handoffRow = handoff ? people.find(row => row.person.verifier_id === handoff.data.verifier_id) : undefined;
    const isSamePending = handoffRow?.pending?.invitation_id === handoff?.data.invitation_id;
    const visibleHandoff = !fetchError && !authorityBlocked && handoff?.path === path && isSamePending
        && handoffRow?.pending?.revealable
        ? handoff.data : undefined;

    const changeService = (id: string) => {
        setSelectedService(id);
        setPane('current');
        setUsage(undefined);
        setConfirm(null);
        setHandoff(undefined);
        setError('');
        setNotice(undefined);
        setServiceError(undefined);
    };

    useEffect(() => {
        if (!missingService) return;
        let active = true;
        void adminResult<Service>(requestRef.current, serviceAccessPath(missingService)).then(result => {
            if (active) {
                setExtraService(result);
                setServiceError(undefined);
            }
        }).catch(() => {
            if (active) setServiceError(missingService);
        });
        return () => { active = false; };
    }, [missingService]);

    useEffect(() => {
        const id = selectedService ?? serviceId;
        if (!id && selectedService !== '') return;
        const url = new URL(window.location.href);
        if (id) url.searchParams.set('verifier_service', id);
        else url.searchParams.delete('verifier_service');
        window.history.replaceState(window.history.state, '', url);
    }, [selectedService, serviceId]);

    useLayoutEffect(() => {
        currentPath.current = path;
        return () => { currentPath.current = ''; };
    }, [path]);

    const loadRoster = useCallback(async () => {
        try {
            const result = await adminResult<{ verifiers: Verifier[] }>(requestRef.current, rosterPath);
            setVerifiers(result.verifiers);
            setRosterError('');
        } catch {
            setRosterError('The verifier roster could not be loaded.');
        }
    }, []);
    useEffect(() => { void loadRoster(); }, [loadRoster]);

    const loadAccess = useCallback(async (scope: string, background = false) => {
        if (background && loadInFlight.current?.path === scope) return;
        const id = ++loadSequence.current;
        loadInFlight.current = { id, path: scope };
        try {
            const result = await adminResult<AccessRecords>(requestRef.current, `${scope}/invitations`);
            if (id !== loadSequence.current || currentPath.current !== scope) return;
            const observedAt = performance.now();
            setSnapshot({ path: scope, data: result, observedAt });
            setTick(observedAt);
            setFetchError('');
            return result;
        } catch {
            if (id !== loadSequence.current || currentPath.current !== scope) return;
            setFetchError('Verifier access could not be refreshed. Check the connection and try again.');
        } finally {
            if (loadInFlight.current?.id === id) loadInFlight.current = null;
        }
    }, []);

    useEffect(() => {
        if (!path) return;
        void loadAccess(path);
        const timer = window.setInterval(() => void loadAccess(path, true), 5000);
        const clock = window.setInterval(() => setTick(performance.now()), 1000);
        const refresh = () => {
            if (document.visibilityState === 'visible') {
                setTick(performance.now());
                void loadAccess(path, true);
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
    }, [loadAccess, path]);

    const focusRow = useCallback((id: string) => {
        requestAnimationFrame(() => {
            (document.getElementById(`verifier-row-${id}`) ?? panel.current)?.focus();
        });
    }, []);
    const closeHandoff = useCallback((resolved?: { next: 'history' | 'current'; text: string }) => {
        shareAttempt.current++;
        const origin = invocation.current;
        setHandoff(undefined);
        setHandoffNotice('');
        if (!origin) return;
        invocation.current = null;
        if (resolved) {
            setPane(resolved.next);
            focusRow(origin.verifierId);
            setNotice({ text: resolved.text, historyId: resolved.next === 'history' ? origin.verifierId : undefined });
        } else {
            requestAnimationFrame(() => {
                if (origin.element?.isConnected && !origin.element.hasAttribute('disabled')) origin.element.focus();
                else focusRow(origin.verifierId);
            });
        }
    }, [focusRow]);

    useEffect(() => {
        if (handoff && !visibleHandoff) {
            if (handoff.path !== path || fetchError || authorityBlocked) {
                closeHandoff();
                return;
            }
            const accepted = data?.invitations.some(invite => invite.invitation_id === handoff.data.invitation_id && invite.state === 'accepted');
            closeHandoff({
                next: handoffRow?.assignment || handoffRow?.pending ? 'current' : 'history',
                text: accepted ? `${handoff.data.name} accepted the invitation.` : isSamePending
                    ? 'The original invitation can no longer be displayed.' : 'The displayed invitation is no longer pending.',
            });
        }
    }, [authorityBlocked, closeHandoff, data, fetchError, handoff, handoffRow, isSamePending, path, visibleHandoff]);

    const write = async (run: () => Promise<void>) => {
        if (writeLock.current) return;
        writeLock.current = true;
        setBusy(true);
        setError('');
        setNotice(undefined);
        try {
            await run();
        } catch (cause) {
            const reconciled = path ? await loadAccess(path) : undefined;
            setError(`${errorMessage(cause)}${path && !reconciled ? ' Reopen this service to confirm its latest state.' : ''}`);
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
        setRename(result.name);
        requestAnimationFrame(() => document.getElementById('verifier-roster-inspection')?.focus());
    };

    const addVerifier = (event: FormEvent) => {
        event.preventDefault();
        if (!verifierName.trim()) return;
        void write(async () => {
            const person = await adminResult<Verifier & { created: boolean }>(request, rosterPath, json({ name: verifierName }));
            updatePerson(person);
            setVerifierName('');
            setSearch('');
            if (person.archived_at || person.name_conflict) {
                setPane('roster');
                await openUsage(person.verifier_id);
            } else {
                setSelectedVerifier(person.verifier_id);
            }
            setNotice({ text: person.created ? `${person.name} added to the roster.`
                : person.archived_at ? `${person.name} is archived. Restore this verifier to invite them again.`
                : `${person.name} is already on the roster.` });
        });
    };

    const reveal = (id: string) => adminResult<Handoff>(request, `${invitationsPath}/${encodeURIComponent(id)}/reveal`, { method: 'POST' });
    const openHandoff = (record: Handoff) => {
        if (currentPath.current !== path || !record.verification_code) return;
        setHandoffNotice('');
        setHandoff({ path, data: record });
    };
    const rememberedId = (key: string) => {
        const id = operationIds.current.get(key) ?? operationId();
        operationIds.current.set(key, id);
        return id;
    };
    const issue = (id: string, purpose: InvitePurpose = 'first_access') => {
        if (!path || !id) return;
        const old = people.find(row => row.person.verifier_id === id)?.pending;
        invocation.current = { element: document.activeElement as HTMLElement | null, verifierId: id };
        void write(async () => {
            if (old) {
                if (old.revealable) openHandoff(await reveal(old.invitation_id));
                else {
                    setNotice({ text: 'An earlier invitation is still pending. Use Replace invitation for a shareable link.' });
                    focusRow(id);
                }
                return;
            }
            const key = `${path}/${id}/${purpose}`;
            const issued = await adminResult<Omit<Invitation, 'state'> & { verification_code?: string; state: Invitation['state'] | 'assigned' }>(
                request, invitationsPath, json({ verifier_id: id, purpose, action_id: rememberedId(key) }));
            operationIds.current.delete(key);
            await loadAccess(path);
            if (currentPath.current !== path) return;
            setPane('current');
            if (issued.verification_code) openHandoff(issued as Handoff);
            else if (issued.invitation_id && issued.revealable) openHandoff(await reveal(issued.invitation_id));
            else if (issued.state === 'assigned') {
                const name = verifiers.find(person => person.verifier_id === id)?.name ?? 'This verifier';
                setNotice({ text: `${name} is already assigned to this service.` });
            }
            else setNotice({ text: 'This invitation is no longer current or was issued by an earlier version.' });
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
                if (attempt !== shareAttempt.current || currentPath.current !== path) return;
                if (!field) {
                    openHandoff(fresh);
                    return;
                }
                const name = field === 'link' ? 'Private link' : 'Manual code';
                try {
                    await navigator.clipboard.writeText(field === 'link'
                        ? inviteLink(origin, fresh.verification_code) : fresh.verification_code);
                    if (attempt !== shareAttempt.current || currentPath.current !== path) return;
                    setHandoffNotice(`${name} copied.`);
                    setNotice({ text: `${name} copied.` });
                } catch {
                    if (attempt !== shareAttempt.current || currentPath.current !== path) return;
                    openHandoff(fresh);
                    setHandoffNotice(`${name} could not be copied. Select it to copy manually.`);
                }
            } catch (cause) {
                if (attempt !== shareAttempt.current || currentPath.current !== path) return;
                setHandoff(undefined);
                setError(errorMessage(cause));
                await loadAccess(path);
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
                await loadAccess(path);
                if (currentPath.current !== path) return;
                setPane('current');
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
                setNotice({ text: `${label === 'Withdraw invitation' ? 'Invitation withdrawn' : 'Invitations withdrawn'} for ${invite.name}.`, historyId: invite.verifier_id });
                await loadAccess(path);
            },
        });
    };

    const changeRoster = (person: VerifierUsage, action: 'delete' | 'archive' | 'restore') => {
        const label = action === 'delete' ? 'Delete verifier' : action === 'archive' ? 'Archive verifier' : 'Restore verifier';
        const description = action === 'delete'
            ? `${person.name} will be permanently removed from the roster and the obsolete invitation records for all services.`
            : action === 'archive' ? `${person.name} will be removed from the invite picker. Assignments and correction history will retain their attribution.`
                : `${person.name} will be selectable in the roster again. A new invitation is required for service access.`;
        setConfirm({
            label, description, run: async () => {
                const url = verifierPath(person.verifier_id);
                if (action === 'delete') {
                    await adminResult<void>(request, `${url}?expected_version=${person.version}`, { method: 'DELETE' });
                    setVerifiers(previous => previous.filter(item => item.verifier_id !== person.verifier_id));
                    if (selectedVerifier === person.verifier_id) setSelectedVerifier('');
                    setUsage(undefined);
                } else {
                    const result = await adminResult<Verifier>(request, url,
                        { ...json({ archived: action === 'archive', expected_version: person.version }), method: 'PATCH' });
                    updatePerson(result);
                    setUsage(undefined);
                }
                setNotice({ text: `${person.name} ${action === 'delete' ? 'deleted' : action === 'archive' ? 'archived' : 'restored'}.` });
                if (path) await loadAccess(path);
                requestAnimationFrame(() => (document.getElementById(`verifier-roster-${person.verifier_id}`) ?? panel.current)?.focus());
            },
        });
    };

    const canManageService = Boolean(data && !fetchError && !authorityUnavailable);
    const canIssue = canManageService && !authorityBlocked && data?.issuing_available !== false;
    const canInvite = canIssue && Boolean(data?.can_invite);
    const choices = verifiers.filter(person => !person.archived_at && !person.name_conflict &&
        (person.verifier_id === selectedVerifier || person.name.toLocaleLowerCase().includes(search.trim().toLocaleLowerCase())));
    const selectedRow = people.find(row => row.person.verifier_id === selectedVerifier);
    const current = people.filter(row => row.pending || row.assignment);
    const history = people.filter(row => !data?.dismissed_verifier_ids.includes(row.person.verifier_id)
        && (row.earlierInvites.length || row.earlierAssignments.length));
    const actionDisabled = busy || !canManageService;

    const invitationControls = (invite: Invitation, forDevice = false) => <div className={forDevice ? 'space-y-2 border-t border-harmoni-divider pt-3' : 'space-y-2'}>
        <p className="text-sm font-semibold">{forDevice ? 'Device invitation awaiting acceptance' : 'Awaiting invitation acceptance'}</p>
        <p className="text-sm">Accept invitation by <strong>{formatSingaporeTime(invite.expires_at)}</strong></p>
        {!invite.revealable && <p className="text-sm text-harmoni-muted">{invite.legacy
            ? `Issued by an earlier version.${invite.pending_count > 1 ? ` ${invite.pending_count} links are still pending.` : ''} Replace to get a shareable link.`
            : 'Original invite cannot be displayed.'}</p>}
        <div className={buttonRow}>
            {invite.revealable && <>
                <button type="button" className={ACTION} disabled={actionDisabled || authorityBlocked} onClick={() => { invocation.current = null; share(invite); }}>View invitation</button>
                <button type="button" className={PRIMARY} disabled={actionDisabled || authorityBlocked} onClick={() => { invocation.current = null; share(invite, 'link'); }}>Copy link</button>
            </>}
            <details className="min-w-0">
                <summary className={`${ACTION} cursor-pointer`} aria-label={`More invitation actions for ${invite.name}`}>More ▾</summary>
                <div className="mt-2 flex flex-wrap gap-2">
                    <button type="button" className={ACTION} disabled={actionDisabled || !canIssue} onClick={() => replaceInvite(invite)}>
                        {invite.pending_count > 1 ? 'Replace all invitations' : 'Replace invitation'}
                    </button>
                    <button type="button" className={`${ACTION} text-harmoni-fault`} disabled={actionDisabled} onClick={() => withdrawInvite(invite)}>
                        {invite.pending_count > 1 ? 'Withdraw all invitations' : 'Withdraw invitation'}
                    </button>
                </div>
            </details>
        </div>
    </div>;

    const currentRow = (row: PersonAccess) => {
        const item = row.assignment;
        const devices = item?.devices ?? [];
        const activeDevices = devices.filter(device => !device.revoked_at && device.expires_at > now);
        return <li id={`verifier-row-${row.person.verifier_id}`} tabIndex={-1} key={row.person.verifier_id} className={`${rowStyle} ${FOCUS}`}>
            <strong className="break-words">{row.person.name}</strong>
            {item && <div className="space-y-2">
                <p className="text-sm font-semibold text-harmoni-live">Assigned</p>
                <p className="text-sm text-harmoni-muted">Accepted {formatSingaporeTime(item.accepted_at)} · {activeDevices.length} active {activeDevices.length === 1 ? 'device' : 'devices'}</p>
                <details>
                    <summary className="min-h-11 cursor-pointer py-2 text-sm font-bold">Manage access</summary>
                    <div className="grid gap-2">
                        {devices.map(device => {
                            const revocable = activeDevices.includes(device);
                            return <div key={device.session_id} className="flex flex-wrap items-center justify-between gap-1 border-t border-harmoni-divider pt-2 text-sm">
                                <span>Device signed in {formatSingaporeTime(device.created_at)} · {device.revoked_at ? 'Revoked' : revocable ? 'Active' : 'Expired'}</span>
                                {revocable && <button type="button" className={ACTION} disabled={actionDisabled} onClick={() => setConfirm({
                                    label: 'Revoke this device', description: `${item.name} will need to sign in again on this device. Their service assignment and other devices stay active.`,
                                    run: async () => {
                                        const result = await adminResult<{ transfer_pending?: boolean } | undefined>(
                                            request, `${path}/assignments/${item.assignment_id}/sessions/${device.session_id}`, { method: 'DELETE' });
                                        setNotice({ text: result?.transfer_pending
                                            ? 'Device access revoked at the booth. Archive confirmation is pending.' : 'Device access revoked.' });
                                        await loadAccess(path);
                                    },
                                })}>Revoke this device</button>}
                            </div>;
                        })}
                        <div className={buttonRow}>
                            {!row.pending && <button type="button" className={ACTION} disabled={actionDisabled || !canIssue} onClick={() => issue(item.verifier_id, 'device_sign_in')}>Invite another device</button>}
                            <button type="button" className={ACTION} disabled={actionDisabled} onClick={() => setConfirm({
                                label: `End ${service?.name ?? 'service'} assignment`, description: `${item.name} will lose live and post-service access for this service on every device. Their past work stays attributed to them.`,
                                run: async () => {
                                    const result = await adminResult<{ transfer_pending?: boolean } | undefined>(
                                        request, `${path}/assignments/${item.assignment_id}`, { method: 'DELETE' });
                                    setNotice({ text: result?.transfer_pending ? `Assignment ended at the booth for ${item.name}. Archive confirmation is pending.`
                                        : `Assignment ended for ${item.name}.`, historyId: item.verifier_id });
                                    await loadAccess(path);
                                },
                            })}>End assignment</button>
                        </div>
                    </div>
                </details>
            </div>}
            {row.pending && invitationControls(row.pending, Boolean(item))}
        </li>;
    };

    return <section aria-labelledby="verifier-access-heading" className="grid items-start gap-4 min-[700px]:grid-cols-[minmax(0,2fr)_minmax(0,3fr)]">
        <div className={PANEL}>
            <h2 id="verifier-access-heading" className="text-xl font-bold">Verifiers Dashboard</h2>
            <a className={`${ACTION} mt-3`} href={origin} target="_blank" rel="noreferrer">Open verifier view</a>
            <label className="mt-3 grid gap-1 text-sm font-semibold">Service
                <select aria-label="Verifier service" value={serviceId} className={FIELD} disabled={busy} onChange={event => changeService(event.target.value)}>
                    <option value="">Choose a service</option>
                    {serviceOptions.map(row => <option key={row.service_id} value={row.service_id}>{serviceLabel(row)}</option>)}
                </select>
            </label>
            {missingService && <p role="status" className="mt-2 text-sm text-harmoni-muted">
                {serviceError === missingService ? 'The selected service could not be opened. Choose a service from the list.' : 'Opening the selected service…'}
            </p>}
            <details className="mt-2">
                <summary className="min-h-11 cursor-pointer py-2 text-sm font-bold">Prepare a service</summary>
                <form className="mt-2 grid gap-2" onSubmit={event => {
                    event.preventDefault();
                    const name = prepareType === 'Custom' ? customName.trim() : prepareType;
                    if (!name) return;
                    void write(async () => {
                        const prepared = await prepare(name);
                        if (!prepared) throw new Error('The service could not be prepared.');
                        changeService(prepared.service_id);
                    });
                }}>
                    <label className="grid gap-1 text-sm font-semibold">Service to prepare
                        <select value={prepareType} className={FIELD} disabled={busy} onChange={event => setPrepareType(event.target.value)}>
                            <option value="KU1">KU 1</option><option value="KU2">KU 2</option><option value="Custom">Custom service</option>
                        </select>
                    </label>
                    {prepareType === 'Custom' && <label className="grid gap-1 text-sm font-semibold">Custom service name
                        <input className={FIELD} value={customName} onChange={event => setCustomName(event.target.value)} maxLength={100} required />
                    </label>}
                    <button type="submit" className={ACTION} disabled={busy || prepareType === 'Custom' && !customName.trim()}>Prepare service</button>
                </form>
            </details>
            <form className="mt-3 grid gap-2" onSubmit={event => { event.preventDefault(); issue(selectedVerifier); }}>
                <label className="grid gap-1 text-sm font-semibold">Find verifier
                    <input type="search" value={search} className={FIELD} onChange={event => setSearch(event.target.value)} />
                </label>
                <label className="grid gap-1 text-sm font-semibold">Named verifier
                    <select className={FIELD} value={selectedVerifier} disabled={busy} onChange={event => setSelectedVerifier(event.target.value)}>
                        <option value="">Choose a verifier</option>
                        {choices.map(person => <option key={person.verifier_id} value={person.verifier_id}>{person.name}</option>)}
                    </select>
                </label>
                {service && authorityBlocked && <p role="status" className="text-sm text-harmoni-muted">{authorityPending ? 'Invitation sharing will resume after the service synchronizes.' : 'The service’s invitation authority is unavailable.'}</p>}
                {service && !authorityBlocked && data?.issuing_available === false && <p role="status" className="text-sm text-harmoni-muted">New invitation codes are currently unavailable.</p>}
                {service && canManageService && !authorityBlocked && data?.can_invite === false && <p className="text-sm text-harmoni-muted">Existing assignments can sign in again for this service.</p>}
                <button type="submit" disabled={!selectedVerifier || actionDisabled || authorityBlocked || !selectedRow?.pending && (!canInvite || Boolean(selectedRow?.assignment))} className={PRIMARY}>
                    {selectedRow?.pending ? 'Open existing invitation' : selectedRow?.assignment ? 'Already assigned' : 'Invite verifier'}
                </button>
            </form>
            <details className="mt-3">
                <summary className="min-h-11 cursor-pointer py-2 text-sm font-bold">Add named verifier</summary>
                <form className="mt-2 grid gap-2" onSubmit={addVerifier}>
                    <label className="grid gap-1 text-sm font-semibold">Verifier name
                        <input className={FIELD} value={verifierName} onChange={event => setVerifierName(event.target.value)} maxLength={100} required />
                    </label>
                    <button type="submit" className={ACTION} disabled={!verifierName.trim() || busy}>Add to roster</button>
                </form>
            </details>
            {rosterError && <div role="alert" className="mt-3 flex flex-wrap items-center gap-2 text-sm text-harmoni-fault">
                {rosterError}<button type="button" className={ACTION} onClick={() => void loadRoster()}>Reload roster</button>
            </div>}
            {error && <p role="alert" className="mt-3 break-words text-sm text-harmoni-fault">{error}</p>}
        </div>

        <div className={`${PANEL} ${FOCUS}`} ref={panel} tabIndex={-1}>
            <h3 className="break-words text-xl font-bold">{pane === 'roster' ? 'Verifier roster' : service ? `Verifiers for ${service.name}` : 'Service access'}</h3>
            {pane !== 'roster' && service && <p className="mt-1 text-sm text-harmoni-muted">{serviceLabel(service)}</p>}
            <div role="group" aria-label="Verifier views" className={`my-3 ${buttonRow}`}>
                {(['current', 'history', 'roster'] as const).map(key => <button key={key} type="button" aria-pressed={pane === key}
                    className={pane === key ? `${PRIMARY} border border-harmoni-border` : ACTION} onClick={() => { setPane(key); setUsage(undefined); if (key === 'roster') void loadRoster(); }}>
                    {key === 'current' ? 'Current' : key === 'history' ? 'History' : 'Manage roster'}
                </button>)}
            </div>
            {notice && <div className={`mb-3 ${buttonRow}`}>
                <p role="status" className="text-sm">{notice.text}</p>
                {notice.historyId && <button type="button" className={ACTION} onClick={() => { if (notice.historyId) { setPane('history'); focusRow(notice.historyId); } }}>View in History</button>}
            </div>}
            {pane !== 'roster' && <div>
                {fetchError && <div role="alert" className="mb-3 flex flex-wrap items-center gap-2 text-sm text-harmoni-fault">
                    {fetchError}<button type="button" className={ACTION} onClick={() => void loadAccess(path)}>Retry</button>
                </div>}
                {!service && <p className="text-sm text-harmoni-muted">Choose a service to see its verifiers.</p>}
                {service && !data && !fetchError && <p role="status" className="text-sm text-harmoni-muted">Loading verifier access…</p>}
                {service && data && pane === 'current' && (current.length
                    ? <ul className="grid gap-2">{current.map(currentRow)}</ul>
                    : <p className="text-sm text-harmoni-muted">No current invitations or assignments.</p>)}
                {service && data && pane === 'history' && (history.length
                    ? <ul className="grid gap-2">{history.map(row => <li key={row.person.verifier_id} id={`verifier-row-${row.person.verifier_id}`} tabIndex={-1} className={`${rowStyle} ${FOCUS}`}>
                        <strong className="break-words">{row.person.name}</strong>
                        <ul className="space-y-1 text-sm text-harmoni-muted">
                            {row.earlierInvites.map(item => <li key={item.invitation_id}>{inviteState[item.state]} · {formatSingaporeTime(item.withdrawn_at ?? item.closed_at ?? item.expired_at ?? item.expires_at)}</li>)}
                            {row.earlierAssignments.map(item => <li key={item.assignment_id}>Assignment ended · {formatSingaporeTime(item.revoked_at)}</li>)}
                        </ul>
                        {!row.assignment && !row.pending && <div className={buttonRow}>
                            {canInvite && verifiers.some(person => person.verifier_id === row.person.verifier_id && !person.archived_at && !person.name_conflict) &&
                                <button type="button" disabled={busy} className={ACTION} onClick={() => issue(row.person.verifier_id)}>Invite again</button>}
                            <button type="button" disabled={actionDisabled} className={ACTION} onClick={() => setConfirm({
                                label: 'Remove from this service list', description: `${row.person.name} will be hidden from this service’s list. Their roster entry, other services and audit history stay available.`,
                                run: async () => {
                                    await adminResult<void>(request, `${path}/verifiers/${row.person.verifier_id}/list-entry`, { method: 'DELETE' });
                                    setNotice({ text: `${row.person.name} removed from this service list.` });
                                    await loadAccess(path);
                                    requestAnimationFrame(() => panel.current?.focus());
                                },
                            })}>Remove from this service list</button>
                        </div>}
                        <button type="button" disabled={busy} className={ACTION} onClick={() => void write(() => openUsage(row.person.verifier_id))}>Manage roster entry</button>
                    </li>)}</ul>
                    : <p className="text-sm text-harmoni-muted">No past invitations or assignments in this list.</p>)}
            </div>}
            {pane === 'roster' && <ul className="grid gap-2">
                {verifiers.map(person => <li id={`verifier-roster-${person.verifier_id}`} tabIndex={-1} key={person.verifier_id} className={`${rowStyle} ${FOCUS}`}>
                    <div className="flex flex-wrap items-center justify-between gap-2">
                        <div className="min-w-0 break-words"><strong>{person.name}</strong>
                            {person.archived_at && <p className="text-sm text-harmoni-muted">Archived</p>}
                            {person.name_conflict && <p className="text-sm text-harmoni-muted">Distinguish this name before inviting.</p>}
                        </div>
                        <button type="button" className={ACTION} disabled={busy} onClick={() => void write(() => openUsage(person.verifier_id))}>Manage {person.name}</button>
                    </div>
                </li>)}
                {!verifiers.length && <li className="text-sm text-harmoni-muted">No verifiers on the roster.</li>}
            </ul>}
            {usage && <section id="verifier-roster-inspection" tabIndex={-1} aria-labelledby="verifier-usage-heading" className={`mt-3 ${rowStyle} ${FOCUS}`}>
                <div className="flex flex-wrap items-center justify-between gap-2">
                    <h4 id="verifier-usage-heading" className="break-words font-bold">{usage.name}</h4>
                    <button type="button" className={ACTION} onClick={() => { setUsage(undefined); focusRow(usage.verifier_id); }}>Close roster entry</button>
                </div>
                {usage.services.length ? <ul className="space-y-2 text-sm text-harmoni-muted">
                    {usage.services.map(item => <li key={item.service_id} className="flex flex-wrap items-center justify-between gap-2">
                        <span className="min-w-0 break-words">
                            {item.active_assignment ? 'Assigned to ' : item.pending_invitation ? 'Pending invitation for ' : item.prior_assignment ? 'Past assignment for ' : 'Invitation history for '}
                            <strong>{item.name} · {item.service_day}</strong>
                        </span>
                        <button type="button" className={ACTION} onClick={() => changeService(item.service_id)}>Open {item.name}</button>
                    </li>)}
                </ul> : <p className="text-sm text-harmoni-muted">No service usage recorded.</p>}
                {(usage.name_conflict || verifiers.some(person => person.verifier_id === usage.verifier_id && person.name_conflict)) && <form className="grid gap-2" onSubmit={event => {
                    event.preventDefault();
                    if (!rename.trim()) return;
                    void write(async () => {
                        const result = await adminResult<Verifier>(request, verifierPath(usage.verifier_id),
                            { ...json({ name: rename, expected_version: usage.version }), method: 'PATCH' });
                        updatePerson(result);
                        await openUsage(result.verifier_id);
                        await loadRoster();
                        if (path) await loadAccess(path);
                        setNotice({ text: `Verifier renamed to ${result.name}.` });
                    });
                }}>
                    <label className="grid gap-1 text-sm font-semibold">Distinguishable verifier name
                        <input className={FIELD} value={rename} onChange={event => setRename(event.target.value)} maxLength={100} required />
                    </label>
                    <button type="submit" className={ACTION} disabled={busy || !rename.trim() || rename === usage.name}>Rename verifier</button>
                </form>}
                <div className={buttonRow}>
                    {usage.can_delete && <button type="button" className={ACTION} disabled={busy} onClick={() => changeRoster(usage, 'delete')}>Delete verifier…</button>}
                    {!usage.archived_at && usage.can_archive && <button type="button" className={ACTION} disabled={busy} onClick={() => changeRoster(usage, 'archive')}>Archive verifier…</button>}
                    {usage.archived_at && <button type="button" className={ACTION} disabled={busy} onClick={() => changeRoster(usage, 'restore')}>Restore verifier…</button>}
                </div>
                {!usage.can_delete && !usage.can_archive && !usage.archived_at &&
                    <p className="text-sm text-harmoni-muted">Resolve active access or pending invitations before removing this verifier from the roster.</p>}
            </section>}
        </div>
        {visibleHandoff && service && <VerifierHandoff key={visibleHandoff.invitation_id} handoff={visibleHandoff} origin={origin}
            serviceLabel={serviceLabel(service)} now={now} pending={busy} notice={handoffNotice}
            onClose={() => closeHandoff()} onCopy={field => share(visibleHandoff, field)} />}
        {confirm && <Confirmation title={`${confirm.label}?`} confirmLabel={confirm.label} onCancel={() => setConfirm(null)} onConfirm={() => {
            setConfirm(null);
            void write(confirm.run);
        }}>{confirm.description}</Confirmation>}
    </section>;
}
