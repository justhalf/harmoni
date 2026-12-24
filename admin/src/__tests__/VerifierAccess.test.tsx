import { act, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import VerifierAccess from '../components/VerifierAccess';
import { type AccessRecords, type Invitation, type Verifier } from '../verifierAccess';

vi.mock('qrcode', () => ({ toDataURL: vi.fn(async () => 'data:image/png;base64,fixture') }));

const maya: Verifier = { verifier_id: 'v1', name: 'Maya', version: 0 };
const now = 1797124200;
const pending: Invitation = {
    ...maya, invitation_id: 'i1', version: 0, state: 'pending', purpose: 'first_access',
    expires_at: now + 200 * 3600, pending_count: 1, revealable: true, server_time: now,
};
const privateCode = 'ABCD-EFGH-JKLM';
const accessUrl = '/api/admin/verifier-access';
const invitesUrl = `${accessUrl}/invitations`;
const revealUrl = `${invitesUrl}/i1/reveal`;
const rosterUrl = '/api/admin/verifiers';

function harness() {
    const roster: Verifier[] = [maya];
    const access: AccessRecords = {
        invitations: [pending], assignments: [], server_time: now, legacy_verifier_ids: [],
        can_invite: true, issuing_available: true, verifier_base_url: 'https://verifier.example.test',
    };
    const reply = vi.fn((path: string, options?: RequestInit): unknown => {
        if (path === rosterUrl && options?.method === 'POST') return { ...maya, created: false };
        if (path === `${rosterUrl}/v1/usage`) return { ...maya, can_delete: false, can_archive: false, services: [] };
        if (path === accessUrl) return { verifiers: roster, ...access };
        if (path === revealUrl) return { ...pending, verification_code: privateCode };
        throw new Error(`Unexpected request ${path}`);
    });
    const request = vi.fn(async (path: string, options?: RequestInit) => {
        const data = reply(path, options);
        return data === undefined ? new Response(null, { status: 204 }) : Response.json(data);
    });
    const mount = () => render(<VerifierAccess verifierOrigin="https://fallback.example.test"
        request={request} />);
    return { mount, access, request, roster, reply };
}

afterEach(() => {
    window.history.replaceState(null, '', '/');
    vi.clearAllMocks();
});

describe('Verifier access', () => {
    it('reopens the same invitation after returning to the dashboard and uses the configured Verifier site', async () => {
        const { mount, request, access } = harness();
        const first = mount();
        await screen.findByText('Invited', { selector: 'table *' });
        expect(within(screen.getByRole('region', { name: 'Verifiers' })).getByRole('link', { name: 'Open verifier view' }))
            .toHaveAttribute('href', 'https://verifier.example.test');
        first.unmount();

        expect(new URL(window.location.href).searchParams.get('verifier_service')).toBeNull();
        mount();
        fireEvent.click(await screen.findByText('View invitation', { selector: 'button' }));
        const handoff = await screen.findByLabelText('Invitation for Maya', { selector: 'dialog' });
        expect(handoff).toHaveTextContent('200 hours left');
        access.server_time = pending.expires_at - 75 * 60;
        await act(async () => { window.dispatchEvent(new Event('focus')); });
        expect(handoff).toHaveTextContent('1 hour 15 min left');
        access.server_time = pending.expires_at - 30;
        await act(async () => { window.dispatchEvent(new Event('focus')); });
        expect(handoff).toHaveTextContent('1 min left');
        expect(within(handoff).getByText(privateCode)).toBeInTheDocument();
        expect(within(handoff).getByRole('link')).toHaveAttribute('href', `https://verifier.example.test/#invite=${privateCode}`);
        expect(await within(handoff).findByRole('img', { name: /private verifier invitation/ })).toBeInTheDocument();
        expect(request).toHaveBeenCalledWith(revealUrl, { method: 'POST' });
        expect(request).not.toHaveBeenCalledWith(invitesUrl, expect.objectContaining({ method: 'POST' }));
        expect(window.location.href).not.toContain(privateCode);

        fireEvent.click(within(handoff).getByText('Copy code', { selector: 'button' }));
        expect(await within(handoff).findByText(/select it to copy manually/i)).toBeInTheDocument();
        expect(request.mock.calls.filter(([path]) => path === revealUrl)).toHaveLength(2);
    });

    it('clears the private handoff when metadata shows another device accepted the invite', async () => {
        const { access, mount, request } = harness();
        mount();
        fireEvent.click(await screen.findByText('View invitation', { selector: 'button' }));
        await screen.findByLabelText('Invitation for Maya', { selector: 'dialog' });

        access.invitations = [{ ...pending, state: 'accepted', revealable: false, accepted_at: now + 5 }];
        access.assignments = [{
            ...maya, assignment_id: 'a1', accepted_at: now + 5,
            devices: [{ session_id: 'd1', created_at: now - 300, expires_at: now - 5 }],
        }];
        await act(async () => { window.dispatchEvent(new Event('focus')); });
        await waitFor(() => expect(screen.queryByRole('dialog')).not.toBeInTheDocument());
        expect(screen.getByText('Maya accepted the invitation.')).toBeInTheDocument();
        expect(within(screen.getByRole('table')).getByText('Signed out', { exact: true })).toBeInTheDocument();
        expect(screen.getByText(/0 active devices/)).toBeInTheDocument();
        expect(screen.queryByRole('button', { name: 'Revoke this device' })).not.toBeInTheDocument();
        expect(screen.queryByText(privateCode)).not.toBeInTheDocument();
        expect(request.mock.calls.filter(([path]) => path === revealUrl)).toHaveLength(1);

        access.assignments[0].devices!.push(
            { session_id: 'd2', created_at: now - 240, expires_at: null, revoked_at: now - 60 },
            { session_id: 'd3', created_at: now - 120, expires_at: null },
        );
        await act(async () => { window.dispatchEvent(new Event('focus')); });
        expect(within(screen.getByRole('table')).getByText('Signed in')).toBeInTheDocument();
        expect(screen.getByText('1 active device')).toBeInTheDocument();
        expect(screen.getByRole('button', { name: 'Invite another device' })).toBeEnabled();
        fireEvent.click(screen.getByRole('button', { name: 'Manage Maya' }));
        const details = await screen.findByRole('region', { name: 'Manage Maya' });
        expect(within(details).getByText(/· Expired$/)).toBeInTheDocument();
        expect(within(details).getByText(/· Revoked$/)).toBeInTheDocument();
        expect(within(details).getByText(/· Active$/)).toBeInTheDocument();
        expect(within(details).getByRole('button', { name: 'Revoke this device' })).toBeEnabled();
    });


    it('finds existing names on the roster and filters people without selecting a service', async () => {
        const { mount, roster } = harness();
        roster.push({ ...maya, verifier_id: 'v2', name: 'Adi' });
        mount();
        await screen.findByRole('table', { name: 'Verifiers' });
        expect(screen.queryByRole('combobox', { name: 'Named verifier' })).not.toBeInTheDocument();
        expect(screen.queryByRole('combobox', { name: 'Verifier service' })).not.toBeInTheDocument();
        fireEvent.change(screen.getByRole('searchbox', { name: 'Find verifier' }), { target: { value: 'adi' } });
        expect(screen.getByText('Adi')).toBeInTheDocument();
        expect(screen.queryByText('Maya')).not.toBeInTheDocument();
        fireEvent.change(screen.getByRole('combobox', { name: 'Access status' }), { target: { value: 'pending' } });
        fireEvent.click(screen.getByRole('button', { name: 'Clear filters' }));
        fireEvent.click(screen.getByRole('button', { name: 'Add verifier' }));
        fireEvent.change(screen.getByRole('textbox', { name: 'Verifier name' }), { target: { value: ' MAYA ' } });
        fireEvent.click(screen.getByRole('button', { name: 'Save verifier' }));
        expect(await screen.findByText('Maya is already on the roster.')).toBeInTheDocument();
        expect(screen.getAllByText('Maya')).toHaveLength(1);
    });

    it('adds the first person and issues one invitation without preparing a service', async () => {
        const { mount, roster, access, reply, request } = harness();
        roster.length = 0;
        access.invitations = [];
        reply.mockImplementation((path, options) => {
            if (path === accessUrl) return { ...access, verifiers: roster };
            if (path === rosterUrl && options?.method === 'POST') {
                roster.push(maya);
                return { ...maya, created: true };
            }
            if (path === invitesUrl && options?.method === 'POST') {
                access.invitations = [pending];
                return { ...pending, verification_code: privateCode };
            }
            throw new Error(`Unexpected request ${path}`);
        });
        mount();
        await screen.findByText('No verifiers yet');
        fireEvent.click(screen.getByRole('button', { name: 'Add verifier' }));
        fireEvent.change(screen.getByRole('textbox', { name: 'Verifier name' }), { target: { value: 'Maya' } });
        fireEvent.click(screen.getByRole('button', { name: 'Save verifier' }));
        await screen.findByText('Maya added to the roster.');
        fireEvent.click(screen.getByRole('button', { name: 'Invite verifier' }));
        const handoff = await screen.findByRole('dialog', { name: 'Invitation for Maya' });
        expect(within(handoff).getByText(/All current and future services/)).toBeInTheDocument();
        expect(request).toHaveBeenCalledWith(invitesUrl, expect.objectContaining({ method: 'POST', body: expect.stringContaining('"verifier_id":"v1"') }));
        expect(request.mock.calls.some(([path]) => path.includes('/services'))).toBe(false);
    });

    it('withdraws pending invitations and revokes earlier service access through the booth', async () => {
        const { access, mount, request, reply } = harness();
        access.invitations = [
            { ...pending, legacy: true, revealable: false, pending_count: 2 },
            { ...pending, invitation_id: 'i0', legacy: true, revealable: false, pending_count: 2 },
        ];
        access.legacy_verifier_ids = ['v1'];
        const assignment = '/api/admin/services/older-ku2/assignments/a1';
        reply.mockImplementation((path, options) => {
            if (path === accessUrl) return { ...access, verifiers: [maya] };
            if (path.startsWith(`${invitesUrl}/i1?`) && options?.method === 'DELETE') {
                access.invitations = access.invitations.map(item => ({ ...item, state: 'withdrawn', withdrawn_at: now }));
                return undefined;
            }
            if (path === `${rosterUrl}/v1/usage`) return { ...maya, can_delete: false, can_archive: false, services: [
                { service_id: 'older-ku2', name: 'KU2', service_day: '2026-12-06', active_assignment: access.legacy_verifier_ids?.includes('v1') },
            ] };
            if (path === assignment && options?.method === 'DELETE') {
                access.legacy_verifier_ids = [];
                return undefined;
            }
            if (path === '/api/admin/services/older-ku2/invitations') return { ...access, invitations: [], can_invite: false,
                assignments: [{ ...maya, assignment_id: 'a1', accepted_at: now - 60, devices: [] }] };
            throw new Error(`Unexpected request ${path}`);
        });
        mount();
        fireEvent.click(await screen.findByLabelText('Manage Maya', { selector: 'button' }));
        const withdraw = await screen.findByText('Withdraw all invitations', { selector: 'button' });
        expect(screen.getAllByText('Replace all invitations', { selector: 'button' })).toHaveLength(1);
        expect(screen.queryByRole('button', { name: 'Copy link' })).not.toBeInTheDocument();
        fireEvent.click(withdraw);
        fireEvent.click(within(screen.getByRole('dialog')).getByRole('button', { name: 'Withdraw all invitations' }));
        await screen.findByText('Invitations withdrawn for Maya.');
        expect(request).toHaveBeenCalledWith(`${invitesUrl}/i1?expected_version=0&all_pending=true`, { method: 'DELETE' });
        if (!screen.queryByText('Review earlier access')) fireEvent.click(screen.getByLabelText('Manage Maya', { selector: 'button' }));
        fireEvent.click(await screen.findByText('Review earlier access', { selector: 'button' }));
        const revoke = await screen.findByText('End earlier access', { selector: 'button' });
        expect(screen.queryByRole('button', { name: /delete verifier/i })).not.toBeInTheDocument();
        fireEvent.click(revoke);
        fireEvent.click(within(screen.getByRole('dialog')).getByRole('button', { name: 'End earlier access' }));
        expect(await screen.findByText('Access updated for Maya.')).toBeInTheDocument();
        expect(request).toHaveBeenCalledWith(assignment, { method: 'DELETE' });
        await waitFor(() => expect(screen.queryByText('Earlier service-specific access')).toBeNull());
    });

    it('deletes a never-used withdrawn verifier and removes their row after reload', async () => {
        const { access, mount, roster, reply, request } = harness();
        access.invitations = [{ ...pending, state: 'withdrawn', withdrawn_at: now }];
        reply.mockImplementation((path, options) => {
            if (path === accessUrl) return { ...access, verifiers: roster };
            if (path === `${rosterUrl}/v1/usage`) return { ...maya, can_delete: true, can_archive: false, services: [] };
            if (options?.method === 'DELETE') {
                roster.splice(0, 1);
                access.invitations = [];
                return undefined;
            }
        });
        const view = mount();
        fireEvent.click(await screen.findByRole('button', { name: 'Manage Maya' }));
        fireEvent.click(await screen.findByRole('button', { name: 'Delete verifier…' }));
        fireEvent.click(within(screen.getByRole('dialog')).getByRole('button', { name: 'Delete verifier' }));
        expect(await screen.findByText('Maya deleted.')).toBeInTheDocument();
        expect(request).toHaveBeenCalledWith(`${rosterUrl}/v1?expected_version=0`, { method: 'DELETE' });
        view.unmount();
        mount();
        await screen.findByText('No verifiers yet');
        expect(screen.queryByText('Maya')).not.toBeInTheDocument();
    });
});
