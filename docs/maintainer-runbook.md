# Maintainer runbook

Open `shared/component-fixtures.html` from a repository checkout to compare loading, reading, editing, retry and completion states in System, Day and Night appearance.

Keep the current booth inventory and recovery credentials in the private GPBB profile. The [sanitized example](../deploy/windows/site-profile.example.json) documents the profile shape. Record the installed revision, Windows architecture, capture device/channel map, recording volume, FFmpeg, nginx ownership and routes, Cloudflare tunnel/DNS ownership, Access rules and rollback copy.

Setup uses the live Windows session to grant booth permissions. Harmoni saves no operator account ID in its installation or removal inventory. Windows retains its own access rules. The removal wizard uses the current desktop for file access and shortcuts, even when a different administrator approves the machine changes. Recovery checks a preservation receipt in the booth data folder against a protected digest for this installation.

| Surface | Public hostname | Local example | Live transport |
| --- | --- | --- | --- |
| Viewer | harmoni-gpbb.justhalf.page | http://127.0.0.1:18291 | WebSocket /ws/listen |
| Admin | harmoni-admin-gpbb.justhalf.page | http://127.0.0.1:18292 | WebSockets /ws/admin/audio, /ws/admin/captions and /ws/admin/rehearsal |
| Verifier | harmoni-verifier-gpbb.justhalf.page | http://127.0.0.1:18293 | Service-scoped HTTP events |

- Check the private Uvicorn runtime, each local nginx route, then each public connector hostname, in that order. Use the build and run identity from **Show component status**. Check actual WebSocket caption delivery separately on an authenticated browser.
- Local Admin still requires the regular Admin sign-in. The native control channel talks directly to the authenticated loopback runtime. It is blocked in nginx.
- The dedicated Windows services are `GpbbHarmoniNginx` and `GpbbHarmoniConnector`. Inspect them with `Get-Service -Name GpbbHarmoniNginx,GpbbHarmoniConnector`. Check a failed port with `Get-NetTCPConnection -State Listen`. Leave unrelated processes alone. Use the installed Control Panel to start/stop the components in order.
- Inspect nginx with the installed program and explicitly pass `-t`, its absolute `-p` prefix and `-c` ProgramData config. Its dedicated runtime state is under the ProgramData Harmoni directory. Treat raw third-party logs as private.
- When a recording fails, preserve the raw capture, recording metadata and service ID together. Restore the volume and permissions, then retry the matching export. Verify duration, sample rate, channels and playback. Keep interrupted services private for reconciliation. Check [D1 sync](booth-archive.md) separately if enabled.
- The connector token is stored for the dedicated connector identity. Replace it from the stopped panel after rotating it in Cloudflare. Two named maintainers keep access through the private handover. Domain/DNS ownership remains with the domain administrator. Reprovision DPAPI-protected AV credentials on replacement Windows profiles.
- Signing out can interrupt hosting. Session lock and closing either UI leave the capture worker in the AV user session. The scheduled cleanup task is a fallback for orphaned dedicated services.

## Verifier invitations

The booth issues and revokes verifier access locally. Windows setup stores the invitation key in protected operator settings and reads the HTTPS Verifier origin from the site profile. For a standalone booth, set `HARMONI_VERIFIER_ORIGIN` to that origin and `HARMONI_INVITATION_KEY` to a base64-encoded random 32-byte key. Keep credentials separate from database backups.

To rotate keys, replace the single-key setting with `HARMONI_INVITATION_KEYS` (a JSON map of key IDs to base64 values) and select the issuing key with `HARMONI_INVITATION_KEY_ID`. The default single-key ID is the first 16 hex characters of the decoded key’s SHA-256 digest. Retain the old key until its pending invitations expire. If compromised, switch to a fresh key and include the affected ID in the comma-separated `HARMONI_REVOKED_INVITATION_KEY_IDS`. Restart to close those pending invitations. Review accepted devices separately and reapply revocations after a restore.

## Windows checks

- The desktop and Start menu shortcuts both open the same Control Panel. If a shortcut is missing, use **Maintenance → Repair installation** after a verified stop. Check **Start server** with the browser closed and again with it open. Confirm a single launch of the configured public Admin URL per successful start.
- **Details** shows routine checks. **Diagnostics → View recent logs** shows controller transitions. Match the ID in a WhatsApp message to the file in **Diagnostics → Open saved reports** under `%ProgramData%\GPBB Harmoni\operator\reports`. Check the Singapore timestamp, service name, failed component and corresponding route results.
- During hosting, use **Maintenance** to check links or open Admin. To change the saved input, access, audience passphrase, recording folder or connector token, or to repair the booth, wait for a verified stop. The live Admin passphrase control keeps its own permissions.

## Verify the Admin browser

1. Check the Windows default browser and its HTTPS association. Try **Go to Admin Dashboard** and **Maintenance → Open public Admin Dashboard**. Compare the destination with the Admin address under **See public links**. If local Admin works, keep it open while checking the public route. Restoring the route should leave local Admin in front.
2. Use a browser with Web Locks and working site storage. Open tabs A, B and C for the same Admin site in that order. Refresh A while B and C wait. A should retain control. Close A. B should proceed automatically. Close B and check C. A successor reads the latest session, so sign in again if prompted and confirm the host state before issuing a command.
3. If a tab appears stuck, check other windows and close the unresponsive tab. After a crash, verify the successor reconnects to the original live service. A private rehearsal ends with its connection. If the browser reports limited checks, keep one tab open and verify browser permissions before relying on automatic handover.

[Both Admin addresses are unavailable](troubleshooting.md) · [Releases and updates](releases-and-migration.md) · [Control Panel integration](control-panel-integration.md)
