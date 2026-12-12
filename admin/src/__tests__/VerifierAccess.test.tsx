import { act, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import VerifierAccess from '../components/VerifierAccess';
import { type Service } from '../serviceDesk';
import { type AccessRecords, type Invitation, type Verifier } from '../verifierAccess';

vi.mock('qrcode', () => ({ toDataURL: vi.fn(async () => 'data:image/png;base64,fixture') }));

const services: Service[] = [
    { service_id: 's1', name: 'KU1', day: '2026-12-13', state: 'prepared' },
    { service_id: 's2', name: 'KU2', day: '2026-12-13', state: 'prepared' },
];
const maya: Verifier = { verifier_id: 'v1', name: 'Maya', version: 0 };
const now = 1797124200;
const pending: Invitation = {
    ...maya, invitation_id: 'i1', version: 0, state: 'pending', purpose: 'first_access',
    expires_at: now + 1200, pending_count: 1, revealable: true, server_time: now,
};
const privateCode = 'ABCD-EFGH-JKLM';
const invitesUrl = '/api/admin/services/s1/invitations';
const revealUrl = `${invitesUrl}/i1/reveal`;
const rosterUrl = '/api/admin/verifiers';

function harness() {
    const roster: Verifier[] = [maya];
    const access: AccessRecords = {
        invitations: [pending], assignments: [], server_time: now, dismissed_verifier_ids: [],
        can_invite: true, issuing_available: true, verifier_base_url: 'https://verifier.example.test',
    };
    const reply = vi.fn((path: string, options?: RequestInit): unknown => {
        if (path === rosterUrl && options?.method === 'POST') return { ...maya, created: false };
        if (path === rosterUrl) return { verifiers: roster };
        if (path === revealUrl) return { ...pending, verification_code: privateCode };
        if (path === invitesUrl) return access;
        throw new Error(`Unexpected request ${path}`);
    });
    const request = vi.fn(async (path: string, options?: RequestInit) => {
        const data = reply(path, options);
        return data === undefined ? new Response(null, { status: 204 }) : Response.json(data);
    });
    const mount = () => render(<VerifierAccess services={services} selectedServiceId="s1" verifierOrigin="https://fallback.example.test"
        request={request} prepare={async () => null} />);
    return { mount, access, request, roster, reply };
}

afterEach(() => {
    window.history.replaceState(null, '', '/');
    vi.clearAllMocks();
});

describe('Verifier access', () => {
    it('reopens the same invitation after returning to the desk and uses the configured Verifier site', async () => {
        const { mount, request } = harness();
        const first = mount();
        await screen.findByText('Awaiting invitation acceptance');
        expect(within(screen.getByRole('region', { name: 'Verifiers Dashboard' })).getByRole('link', { name: 'Open verifier view' }))
            .toHaveAttribute('href', 'https://verifier.example.test');
        first.unmount();

        expect(new URL(window.location.href).searchParams.get('verifier_service')).toBe('s1');
        mount();
        fireEvent.click(await screen.findByRole('button', { name: 'View invitation' }));
        const handoff = await screen.findByRole('dialog', { name: 'Invitation for Maya' });
        expect(within(handoff).getByText(privateCode)).toBeInTheDocument();
        expect(within(handoff).getByRole('link')).toHaveAttribute('href', `https://verifier.example.test/#invite=${privateCode}`);
        expect(await within(handoff).findByRole('img', { name: /private verifier invitation/ })).toBeInTheDocument();
        expect(request).toHaveBeenCalledWith(revealUrl, { method: 'POST' });
        expect(request).not.toHaveBeenCalledWith(invitesUrl, expect.objectContaining({ method: 'POST' }));
        expect(window.location.href).not.toContain(privateCode);

        fireEvent.click(within(handoff).getByRole('button', { name: 'Copy code' }));
        expect(await within(handoff).findByText(/select it to copy manually/i)).toBeInTheDocument();
        expect(request.mock.calls.filter(([path]) => path === revealUrl)).toHaveLength(2);
    });

    it('clears the private handoff when metadata shows another device accepted the invite', async () => {
        const { access, mount, request } = harness();
        mount();
        fireEvent.click(await screen.findByRole('button', { name: 'View invitation' }));
        await screen.findByRole('dialog');

        access.invitations = [{ ...pending, state: 'accepted', revealable: false, accepted_at: now + 5 }];
        access.assignments = [{
            ...maya, assignment_id: 'a1', accepted_at: now + 5,
            devices: [{ session_id: 'd1', created_at: now - 300, expires_at: now - 5 }],
        }];
        await act(async () => { window.dispatchEvent(new Event('focus')); });
        await waitFor(() => expect(screen.queryByRole('dialog')).not.toBeInTheDocument());
        expect(screen.getByText('Maya accepted the invitation.')).toBeInTheDocument();
        expect(screen.getByText('Assigned', { exact: true })).toBeInTheDocument();
        expect(screen.getByText(/0 active devices/)).toBeInTheDocument();
        expect(screen.queryByRole('button', { name: 'Revoke this device' })).not.toBeInTheDocument();
        expect(screen.queryByText(privateCode)).not.toBeInTheDocument();
        expect(request.mock.calls.filter(([path]) => path === revealUrl)).toHaveLength(1);
    });

    it('selects the existing verifier after a duplicate-name response', async () => {
        const { mount } = harness();
        mount();
        const picker = await screen.findByRole('combobox', { name: 'Named verifier' });
        fireEvent.click(screen.getByText('Add named verifier'));
        fireEvent.change(screen.getByRole('textbox', { name: 'Verifier name' }), { target: { value: ' MAYA ' } });
        fireEvent.click(screen.getByRole('button', { name: 'Add to roster' }));
        expect(await screen.findByText('Maya is already on the roster.')).toBeInTheDocument();
        expect(picker).toHaveValue(maya.verifier_id);
        expect(within(picker).getAllByRole('option', { name: 'Maya' })).toHaveLength(1);
    });

    it('withdraws grouped legacy invitations and shows the service blocking roster cleanup', async () => {
        const { access, mount, request, reply } = harness();
        access.invitations = [
            { ...pending, legacy: true, revealable: false, pending_count: 2 },
            { ...pending, invitation_id: 'i0', legacy: true, revealable: false, pending_count: 2 },
        ];
        reply.mockImplementation((path, options) => {
            if (path === rosterUrl) return { verifiers: [maya] };
            if (path === invitesUrl) return access;
            if (path.startsWith(`${invitesUrl}/i1?`) && options?.method === 'DELETE') {
                access.invitations = access.invitations.map(item => ({ ...item, state: 'withdrawn', withdrawn_at: now }));
                return undefined;
            }
            if (path === `${rosterUrl}/v1/usage`) return { ...maya, can_delete: false, can_archive: false, services: [
                { service_id: 'older-ku2', name: 'KU2', service_day: '2026-12-06', active_assignment: true },
            ] };
            if (path === '/api/admin/services/older-ku2') return { service_id: 'older-ku2', name: 'KU2', day: '2026-12-06', state: 'ended' };
            if (path === '/api/admin/services/older-ku2/invitations') return { ...access, invitations: [], can_invite: false };
            return access;
        });
        mount();
        fireEvent.click(await screen.findByLabelText('More invitation actions for Maya'));
        const withdraw = await screen.findByRole('button', { name: 'Withdraw all invitations' });
        expect(screen.getAllByRole('button', { name: 'Replace all invitations' })).toHaveLength(1);
        expect(screen.queryByRole('button', { name: 'Copy link' })).not.toBeInTheDocument();
        fireEvent.click(withdraw);
        fireEvent.click(within(screen.getByRole('dialog')).getByRole('button', { name: 'Withdraw all invitations' }));
        fireEvent.click(await screen.findByRole('button', { name: 'View in History' }));
        fireEvent.click(await screen.findByRole('button', { name: 'Manage roster entry' }));
        expect(await screen.findByText(/assigned to/i)).toBeInTheDocument();
        expect(screen.queryByRole('button', { name: /delete verifier/i })).not.toBeInTheDocument();
        expect(request).toHaveBeenCalledWith(`${invitesUrl}/i1?expected_version=0&all_pending=true`, { method: 'DELETE' });
        fireEvent.click(screen.getByRole('button', { name: 'Open KU2' }));
        await screen.findByRole('heading', { name: 'Verifiers for KU2' });
        expect(screen.getByRole('combobox', { name: 'Verifier service' })).toHaveValue('older-ku2');
        expect(new URL(window.location.href).searchParams.get('verifier_service')).toBe('older-ku2');
    });

    it('deletes a never-used withdrawn verifier and drops it from the picker after reload', async () => {
        const { access, mount, roster, reply, request } = harness();
        access.invitations = [{ ...pending, state: 'withdrawn', withdrawn_at: now }];
        reply.mockImplementation((path, options) => {
            if (path === rosterUrl) return { verifiers: roster };
            if (path === invitesUrl) return access;
            if (path === `${rosterUrl}/v1/usage`) return { ...maya, can_delete: true, can_archive: false, services: [] };
            if (options?.method === 'DELETE') {
                roster.splice(0, 1);
                access.invitations = [];
                return undefined;
            }
        });
        const view = mount();
        expect(await screen.findByRole('option', { name: 'Maya' })).toBeInTheDocument();
        fireEvent.click(screen.getByRole('button', { name: 'History' }));
        fireEvent.click(await screen.findByRole('button', { name: 'Manage roster entry' }));
        fireEvent.click(await screen.findByRole('button', { name: 'Delete verifier…' }));
        fireEvent.click(within(screen.getByRole('dialog')).getByRole('button', { name: 'Delete verifier' }));
        expect(await screen.findByText('Maya deleted.')).toBeInTheDocument();
        expect(request).toHaveBeenCalledWith(`${rosterUrl}/v1?expected_version=0`, { method: 'DELETE' });
        view.unmount();
        mount();
        await screen.findByText('No current invitations or assignments.');
        expect(screen.queryByRole('option', { name: 'Maya' })).not.toBeInTheDocument();
    });
});
