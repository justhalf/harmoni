# Control Panel integration

The signed-in AV user's controller supervises one private Uvicorn worker, dedicated nginx and dedicated cloudflared. It uses a restricted per-user named pipe. Public nginx proxies three separately built origins and blocks the local operator endpoints. Session lock or a window close leaves the controller and worker running.

| Contract | Scope and authority |
| --- | --- |
| `GET /health/probe` | Unauthenticated run identity and protocol probe. Fetch with an uncached query, then check the web build and versioned asset for the intended role. |
| `GET /api/local/status` | Direct loopback with per-launch bearer token. Returns run ID, service day, named services, monotonic sequence, service, provider, recording and hosted statuses. |
| `POST /api/local/commands` | Same local authorization. Requests carry command ID, run ID, last seen transition sequence and service ID. The backend orders requests against Admin transitions. |
| `GET /api/local/commands/{command_id}` | Inspect the outcome if acknowledgment was lost before retrying. |
| Admin audio and rehearsal | Authenticated Admin WS sends audio levels and the initiating private rehearsal. File or live rehearsal is isolated and is released by production start. |
| Viewer and Verifier | Public reader outcome depends on entitled service and revision. Verifier assignments and source clips use separate, service-scoped authorizations. |

A live or stale session cannot be ended by an ordinary shutdown. A confirmed KU1-only finish records KU2 skipped. A named emergency stop interrupts the current service without closing the service day. The control panel keeps a last confirmed state while checks are stale. It reports local recording outcome separately from hosted acknowledgement. The service-day authority and attendance are derived from accepted transitions and explicit joins.

If the public connector fails while local Admin is healthy, open local Admin to continue operating the service. **Retry public connector** restarts only the dedicated connector and checks the public routes again. After a recording failure, keep the PC on, restore the recording volume and use **Retry recording export**. Recovery checks every production service in the affected day, including KU1 when KU2 was interrupted.

**Maintenance → Test locally** probes the three loopback sites without contacting a public host. **Diagnostics → View recent logs** shows the latest 60 controller transitions and route results in Singapore time, even when the host is offline.
