import { useEffect, useRef, useState, type FormEvent } from 'react';
import { toDataURL } from 'qrcode';
import Confirmation from './Confirmation';
import { ACTION, FIELD, PANEL, PRIMARY, formatSingaporeTime, json, type RequestAdmin, type Service } from '../serviceDesk';

interface Verifier { verifier_id: string; name: string }
interface Invitation extends Verifier {
    invitation_id: string;
    verification_code?: string;
    expires_at: number | string;
    accepted_at?: number | string | null;
    withdrawn_at?: number | string | null;
}
interface Device {
    session_id: string;
    created_at?: string | number;
    last_seen_at?: string | number;
    revoked_at?: string | number | null;
}
interface Assignment extends Verifier {
    assignment_id: string;
    accepted_at: string | number;
    revoked_at?: string | number | null;
    devices?: Device[];
}
interface AccessRecords { invitations: Invitation[]; assignments: Assignment[] }
interface VerifierAccessProps {
    services: Service[];
    selectedServiceId?: string;
    verifierOrigin: string;
    request: RequestAdmin;
    prepare: (name?: string) => Promise<Service | null>;
    selectedName: string;
}
interface PendingAction { label: string; description: string; path: string }
const EMPTY_ACCESS: AccessRecords = { invitations: [], assignments: [] };
const expirationTime = (value: number | string) => typeof value === 'number' ? value * (value < 1e11 ? 1000 : 1) : new Date(value).getTime();

export default function VerifierAccess({ services, selectedServiceId, verifierOrigin, request, prepare, selectedName }: VerifierAccessProps) {
    const [selectedService, setSelectedService] = useState(selectedServiceId ?? '');
    const serviceId = services.some(service => service.service_id === selectedService) ? selectedService : selectedServiceId ?? '';
    const service = services.find(row => row.service_id === serviceId);
    const [verifiers, setVerifiers] = useState<Verifier[]>([]);
    const [selectedVerifier, setSelectedVerifier] = useState('');
    const [verifierName, setVerifierName] = useState('');
    const [prepareType, setPrepareType] = useState('KU1');
    const [customName, setCustomName] = useState('');
    const [access, setAccess] = useState<AccessRecords>(EMPTY_ACCESS);
    const [issued, setIssued] = useState<Invitation | null>(null);
    const [qr, setQr] = useState('');
    const [error, setError] = useState('');
    const [notice, setNotice] = useState('');
    const [pending, setPending] = useState(false);
    const [confirm, setConfirm] = useState<PendingAction | null>(null);
    const [now, setNow] = useState(Date.now());
    const requestRef = useRef(request);
    requestRef.current = request;
    const accessPath = serviceId ? `/api/admin/services/${encodeURIComponent(serviceId)}` : '';
    const inviteLink = issued?.verification_code ? `${verifierOrigin.replace(/\/$/, '')}/#invite=${encodeURIComponent(issued.verification_code)}` : '';

    useEffect(() => {
        let stopped = false;
        void (async () => {
            try {
                const response = await requestRef.current('/api/admin/verifiers');
                if (!response.ok) throw new Error();
                const body = await response.json();
                if (!stopped) setVerifiers(body.verifiers ?? []);
            } catch {
                if (!stopped) setError('The named verifier roster could not be loaded. Reopen access to try again.');
            }
        })();
        return () => { stopped = true; };
    }, []);

    useEffect(() => {
        setIssued(null);
        setAccess(EMPTY_ACCESS);
        setNotice('');
        if (!accessPath) return;
        let stopped = false;
        const load = async () => {
            try {
                const response = await requestRef.current(`${accessPath}/invitations`);
                if (!response.ok) throw new Error();
                const body: AccessRecords = await response.json();
                if (!stopped) setAccess(body);
            } catch {
                if (!stopped) setError('Verifier access could not be loaded. Check the connection and try again.');
            }
        };
        void load();
        const interval = window.setInterval(() => { setNow(Date.now()); void load(); }, 5000);
        return () => { stopped = true; window.clearInterval(interval); };
    }, [accessPath]);

    useEffect(() => {
        let stopped = false;
        setQr('');
        if (inviteLink) void toDataURL(inviteLink, { width: 184, margin: 4, errorCorrectionLevel: 'M' }).then(src => {
            if (!stopped) setQr(src);
        }).catch(() => {});
        return () => { stopped = true; };
    }, [inviteLink]);

    const write = async (run: () => Promise<void>) => {
        if (pending) return;
        setError('');
        setNotice('');
        setPending(true);
        try { await run(); }
        catch { setError('The change could not be confirmed. Check the connection before trying again.'); }
        finally { setPending(false); }
    };

    const addVerifier = (event: FormEvent) => {
        event.preventDefault();
        const name = verifierName.trim();
        if (!name) return;
        void write(async () => {
            const response = await request('/api/admin/verifiers', json({ name }));
            if (!response.ok) throw new Error();
            const verifier: Verifier = await response.json();
            setVerifiers(previous => [...previous.filter(item => item.verifier_id !== verifier.verifier_id), verifier].sort((a, b) => a.name.localeCompare(b.name)));
            setSelectedVerifier(verifier.verifier_id);
            setVerifierName('');
        });
    };

    const issue = (verifierId: string) => {
        if (!accessPath || !verifierId) return;
        void write(async () => {
            const response = await request(`${accessPath}/invitations`, json({ verifier_id: verifierId }));
            if (!response.ok) throw new Error();
            const invitation: Invitation = await response.json();
            setIssued(invitation);
            setAccess(previous => ({ ...previous, invitations: [...previous.invitations.filter(item => item.invitation_id !== invitation.invitation_id), invitation] }));
        });
    };

    const copy = async (value: string, label: string) => {
        try {
            await navigator.clipboard.writeText(value);
            setNotice(`${label} copied.`);
        } catch {
            setNotice(`Select the ${label.toLowerCase()} to copy it manually.`);
        }
    };

    return <section aria-labelledby="verifier-access-heading" className="grid items-start gap-4 min-[700px]:grid-cols-2">
        <div className={PANEL}>
            <h2 id="verifier-access-heading" className="text-xl font-bold">Verifier access</h2>
            <label className="mt-3 grid gap-1 text-sm font-semibold">Service<select aria-label="Verifier service" value={serviceId} className={FIELD} disabled={pending} onChange={event => setSelectedService(event.target.value)}>
                <option value="">Choose a service</option>
                {services.map(row => <option key={row.service_id} value={row.service_id}>{row.name} · {row.day}</option>)}
            </select></label>
            <details className="mt-2">
                <summary className="cursor-pointer text-sm font-bold">Prepare a service</summary>
                <form className="mt-2 grid gap-2" onSubmit={event => {
                    event.preventDefault();
                    const name = prepareType === 'Custom' ? customName.trim() : prepareType || selectedName;
                    if (!name) return;
                    void write(async () => {
                        const prepared = await prepare(name);
                        if (!prepared) throw new Error();
                        setSelectedService(prepared.service_id);
                    });
                }}>
                    <label className="grid gap-1 text-sm font-semibold">Service to prepare<select value={prepareType} className={FIELD} disabled={pending} onChange={event => setPrepareType(event.target.value)}>
                        <option value="KU1">KU 1</option><option value="KU2">KU 2</option><option value="Custom">Custom service</option>
                    </select></label>
                    {prepareType === 'Custom' && <label className="grid gap-1 text-sm font-semibold">Custom service name<input type="text" className={FIELD} value={customName}
                        onChange={event => setCustomName(event.target.value)} maxLength={120} required /></label>}
                    <button type="submit" className={ACTION} disabled={pending || prepareType === 'Custom' && !customName.trim()}>Prepare service</button>
                </form>
            </details>
            <form className="mt-3 grid gap-2" onSubmit={event => { event.preventDefault(); issue(selectedVerifier); }}>
                <label className="grid gap-1 text-sm font-semibold">Named verifier<select aria-label="Named verifier" value={selectedVerifier} className={FIELD} disabled={pending} onChange={event => setSelectedVerifier(event.target.value)}>
                    <option value="">Choose a verifier</option>
                    {verifiers.map(person => <option key={person.verifier_id} value={person.verifier_id}>{person.name}</option>)}
                </select></label>
                <button type="submit" disabled={!selectedVerifier || !serviceId || pending} className={PRIMARY}>{pending ? 'Working…' : 'Issue invitation'}</button>
            </form>
            <details className="mt-4">
                <summary className="cursor-pointer text-sm font-bold">Add named verifier</summary>
                <form className="mt-2 flex flex-wrap items-end gap-2" onSubmit={addVerifier}>
                    <label className="grid flex-1 gap-1 text-sm font-semibold">Verifier name<input className={FIELD} value={verifierName} onChange={event => setVerifierName(event.target.value)} maxLength={120} required /></label>
                    <button type="submit" className={ACTION} disabled={!verifierName.trim() || pending}>Add</button>
                </form>
            </details>
            {issued && inviteLink && <div className="mt-4 space-y-2 rounded-lg border border-harmoni-divider bg-harmoni-inset p-3">
                <p className="font-semibold">{issued.name} · {service?.name ?? 'Selected service'}</p>
                <p className="text-sm text-harmoni-muted">Accept invitation by <strong>{formatSingaporeTime(issued.expires_at)}</strong></p>
                {qr && <img src={qr} alt="QR code for this private verifier invitation" width="184" height="184" className="max-w-full" />}
                <a className="block break-all text-sm underline" href={inviteLink} target="_blank" rel="noreferrer">{inviteLink}</a>
                <p className="text-sm">Manual code <code className="select-all break-all font-bold">{issued.verification_code}</code></p>
                <div className="flex flex-wrap gap-2">
                    <button type="button" className={ACTION} onClick={() => void copy(inviteLink, 'Private invitation link')}>Copy private link</button>
                    <button type="button" className={ACTION} onClick={() => void copy(issued.verification_code ?? '', 'Manual code')}>Copy code</button>
                </div>
                {notice && <p role="status" className="text-sm">{notice}</p>}
            </div>}
            {error && <p role="alert" className="mt-3 text-sm text-harmoni-fault">{error}</p>}
        </div>
        <div className={PANEL}>
            <h3 className="text-xl font-bold">{service ? `Verifiers for ${service.name}` : 'Service access'}</h3>
            {!access.assignments.length && !access.invitations.some(item => !item.accepted_at) && <p className="mt-3 text-sm text-harmoni-muted">{serviceId ? 'No invitations or assignments yet.' : 'Choose a service to see its verifiers.'}</p>}
            <ul className="mt-3 grid gap-2">
                {access.assignments.map(item => <li key={item.assignment_id} className="space-y-2 rounded-lg border border-harmoni-border p-3">
                    <strong>{item.name}</strong>
                    <p className={`text-sm ${item.revoked_at ? 'text-harmoni-muted' : 'text-harmoni-live'}`}><span aria-hidden="true">{item.revoked_at ? '○' : '✓'}</span> {item.revoked_at ? 'Assignment ended' : 'Assigned'}</p>
                    <p className="text-sm text-harmoni-muted">Accepted {formatSingaporeTime(item.accepted_at)}</p>
                    {!item.revoked_at && <button type="button" className={ACTION} disabled={pending} onClick={() => setConfirm({ label: 'End assignment', description: `${item.name} will lose live and post-service access on every device.`, path: `${accessPath}/assignments/${item.assignment_id}` })}>End assignment</button>}
                    {item.devices?.filter(device => !device.revoked_at).map(device => <div key={device.session_id} className="flex flex-wrap items-center justify-between gap-1 border-t border-harmoni-divider pt-2 text-sm">
                        <span>Device signed in {formatSingaporeTime(device.created_at)}</span>
                        <button type="button" className={ACTION} disabled={pending} onClick={() => setConfirm({ label: 'Revoke device', description: `${item.name} will need to sign in again on this device. Their assignment stays active.`, path: `${accessPath}/assignments/${item.assignment_id}/sessions/${device.session_id}` })}>Revoke device</button>
                    </div>)}
                </li>)}
                {access.invitations.filter(item => !item.accepted_at).map(item => {
                    const expired = expirationTime(item.expires_at) <= now;
                    const state = item.withdrawn_at ? 'Invitation withdrawn' : expired ? 'Invitation expired' : 'Awaiting invitation acceptance';
                    return <li key={item.invitation_id} className="space-y-2 rounded-lg border border-harmoni-border p-3">
                        <strong>{item.name}</strong>
                        <p className="text-sm text-harmoni-muted"><span aria-hidden="true">○</span> {state}</p>
                        <p className="text-sm">Accept invitation by {formatSingaporeTime(item.expires_at)}</p>
                        {expired || item.withdrawn_at
                            ? <button type="button" className={ACTION} disabled={pending} onClick={() => issue(item.verifier_id)}>Issue fresh invitation</button>
                            : <button type="button" className={ACTION} disabled={pending} onClick={() => setConfirm({ label: 'Withdraw invitation', description: `${item.name} will no longer be able to accept this link or code.`, path: `${accessPath}/invitations/${item.invitation_id}` })}>Withdraw invitation</button>}
                    </li>;
                })}
            </ul>
        </div>
        {confirm && <Confirmation title={`${confirm.label}?`} confirmLabel={confirm.label} onCancel={() => setConfirm(null)} onConfirm={() => {
            setConfirm(null);
            void write(async () => {
                const response = await request(confirm.path, { method: 'DELETE' });
                if (!response.ok) throw new Error();
                const refreshed = await request(`${accessPath}/invitations`);
                if (!refreshed.ok) throw new Error();
                setAccess(await refreshed.json());
                setIssued(null);
            });
        }}>{confirm.description}</Confirmation>}
    </section>;
}
