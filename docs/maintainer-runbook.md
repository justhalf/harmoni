# Maintainer runbook

Open the [offline component fixtures](../shared/component-fixtures.html) to compare loading, reading, editing, retry and completion states in System, Day and Night appearance.

Keep the current booth inventory and recovery credentials in the private GPBB profile. The [sanitized example](../deploy/windows/site-profile.example.json) documents the profile shape. Record the installed revision, Windows account and architecture, capture device/channel map, recording volume, FFmpeg, nginx ownership and routes, Cloudflare tunnel/DNS ownership, Access rules and rollback copy.

| Surface | Public hostname | Local example | WebSocket |
| --- | --- | --- | --- |
| Viewer | harmoni-gpbb.justhalf.page | http://127.0.0.1:18291 | /ws/listen |
| Admin | harmoni-admin-gpbb.justhalf.page | http://127.0.0.1:18292 | /ws/admin/audio and /ws/admin/rehearsal |
| Verifier | harmoni-verifier-gpbb.justhalf.page | http://127.0.0.1:18293 | Service-scoped verifier event stream |

- Check the private Uvicorn runtime, each local nginx route, then each public connector hostname, in that order. Use the build and run identity from **Show component status**. Check actual WebSocket caption delivery separately on an authenticated browser.
- Local Admin still requires the regular Admin sign-in. The native control channel talks directly to the authenticated loopback runtime. It is blocked in nginx.
- The dedicated Windows services are `GpbbHarmoniNginx` and `GpbbHarmoniConnector`. Inspect them with `Get-Service -Name GpbbHarmoniNginx,GpbbHarmoniConnector`. Check a failed port with `Get-NetTCPConnection -State Listen`. Leave unrelated processes alone. Use the installed Control Panel to start/stop the components in order.
- Inspect nginx with the installed program and explicitly pass `-t`, its absolute `-p` prefix and `-c` ProgramData config. Its dedicated runtime state is under the ProgramData Harmoni directory. Treat raw third-party logs as private.
- When a recording fails, preserve the raw capture, recording metadata and service ID together. Restore the volume and permissions, then retry the matching export. Verify duration, sample rate, channels and playback. Reconcile interrupted admission and hosted handoff separately.
- The connector token is stored for the dedicated connector identity. Replace it from the stopped panel after rotating it in Cloudflare. Two named maintainers keep access through the private handover. Domain/DNS ownership remains with the domain administrator. Reprovision DPAPI-protected AV credentials on replacement Windows profiles.
- Signing out can interrupt hosting. Session lock and closing either UI leave the capture worker in the AV user session. The scheduled cleanup task is a fallback for orphaned dedicated services.

[Both Admin addresses are unavailable](troubleshooting.md) · [Release and migration](releases-and-migration.md) · [Control Panel integration](control-panel-integration.md)
