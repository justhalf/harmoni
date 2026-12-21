import { type RequestAdmin } from './serviceDesk';

export interface Verifier {
    verifier_id: string;
    name: string;
    archived_at?: number | null;
    version: number;
    name_conflict?: boolean;
}
export type InvitePurpose = 'first_access' | 'device_sign_in';
export interface Invitation extends Verifier {
    invitation_id: string;
    state: 'pending' | 'expired' | 'withdrawn' | 'accepted' | 'replaced' | 'closed';
    purpose: InvitePurpose | null;
    expires_at: number;
    closed_at?: number | null;
    expired_at?: number | null;
    accepted_at?: number | null;
    withdrawn_at?: number | null;
    pending_count: number;
    revealable: boolean;
    legacy?: boolean;
    server_time: number;
}
export interface Handoff extends Invitation {
    verification_code: string;
}
export interface Device {
    session_id: string;
    created_at: number;
    expires_at: number | null;
    revoked_at?: number | null;
}
export interface Assignment extends Verifier {
    assignment_id: string;
    accepted_at: number;
    revoked_at?: number | null;
    devices?: Device[];
}
export interface AccessRecords {
    invitations: Invitation[];
    assignments: Assignment[];
    server_time: number;
    legacy_verifier_ids?: string[];
    can_invite: boolean;
    verifier_base_url?: string;
    issuing_available?: boolean;
    archive_sync_pending?: boolean;
    authority_pending?: boolean;
    authority_unavailable?: boolean;
    authority?: 'transfer_pending' | 'archive_unavailable' | 'archive';
}
export interface VerifierUsage extends Verifier {
    can_delete: boolean;
    can_archive: boolean;
    services: {
        service_id: string;
        service_day: string;
        name: string;
        active_assignment: boolean;
        pending_invitation: boolean;
        prior_assignment: boolean;
    }[];
}
export interface PersonAccess {
    person: Verifier;
    pending?: Invitation;
    assignment?: Assignment;
    earlierInvites: Invitation[];
    earlierAssignments: Assignment[];
}

export const rosterPath = '/api/admin/verifiers';
export const serviceAccessPath = (serviceId: string) => `/api/admin/services/${encodeURIComponent(serviceId)}`;
export const verifierPath = (verifierId: string) => `${rosterPath}/${encodeURIComponent(verifierId)}`;

export function configuredVerifierUrl(value: string | undefined) {
    if (!value) return null;
    try {
        const url = new URL(value);
        if (!['http:', 'https:'].includes(url.protocol) || url.username || url.password || url.hash || url.search) return null;
        return url.href.replace(/\/+$/, '');
    } catch {
        return null;
    }
}

export function inviteLink(origin: string, code: string) {
    return `${origin}/#invite=${encodeURIComponent(code)}`;
}

export function isDeviceActive(device: Device, now: number) {
    return device.revoked_at == null && (device.expires_at === null || device.expires_at > now);
}

export async function adminResult<T>(request: RequestAdmin, path: string, options?: RequestInit): Promise<T> {
    const response = await request(path, options);
    if (!response.ok) {
        const body = await response.json().catch(() => null);
        const detail = body && typeof body.detail === 'object' ? body.detail?.message : body?.detail;
        throw new Error(typeof detail === 'string' ? detail : 'The server could not confirm the request.');
    }
    return response.status === 204 ? undefined as T : await response.json() as T;
}

export function groupAccess(records: AccessRecords, now: number, verifiers: Verifier[]): PersonAccess[] {
    const people = new Map<string, PersonAccess>();
    const row = (person: Verifier) => {
        let entry = people.get(person.verifier_id);
        if (!entry) {
            entry = { person, earlierInvites: [], earlierAssignments: [] };
            people.set(person.verifier_id, entry);
        }
        return entry;
    };
    for (const verifier of verifiers) row(verifier);
    for (const invitation of records.invitations) {
        const entry = row(invitation);
        if (invitation.state === 'pending' && invitation.expires_at > now) {
            if (!entry.pending) entry.pending = invitation;
        } else if (invitation.state !== 'accepted') {
            entry.earlierInvites.push(invitation.state === 'pending' ? { ...invitation, state: 'expired' } : invitation);
        }
    }
    for (const assignment of records.assignments) {
        const entry = row(assignment);
        if (!assignment.revoked_at) entry.assignment = assignment;
        else entry.earlierAssignments.push(assignment);
    }
    return [...people.values()].sort((a, b) => a.person.name.localeCompare(b.person.name));
}
