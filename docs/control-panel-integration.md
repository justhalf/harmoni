# Control Panel integration

The signed-in AV user's controller supervises one private Uvicorn worker, dedicated nginx and dedicated cloudflared. It uses a restricted per-user named pipe. Public nginx proxies three separately built origins and blocks the local operator endpoints. Session lock or a window close leaves the controller and worker running.

During startup and shutdown the panel keeps the workflow timeline and status summary visible. The current step and elapsed time replace the action buttons. Dimmed results reflect the last known status. The controller reports steps over the command pipe as it checks the sites, waits for services and verifies recordings. Each step carries the same identity and nonce as the final reply. A step cannot confirm shutdown or extend the request deadline. Closing the panel does not cancel cleanup.

The amber notice is timed from the last change of step. **Retry** checks the original controller process while the command owns the pipe. After a lost reply it requests status and checks any outstanding shutdown receipt. It never submits a second start or stop. A process check alone cannot confirm completion.

The Windows service wrapper allows 20 seconds for its child to stop. The controller waits up to 30 seconds per service and checks Windows again if the wait fails. It waits for a pending stop without sending it twice. After the host acknowledges closure, the controller keeps the local audio server available while stopping the connector and nginx. If either stop fails, **Continue recovery** requests a recording check for the same run and retains the original closure command. Shutdown requires fresh recording confirmation, audio server exit, both Windows services stopped and all Harmoni ports clear. If the audio server exits before the checks can finish, the panel reports an interrupted run.

| Contract | Scope and authority |
| --- | --- |
| `GET /health/probe` | Unauthenticated run identity and protocol probe. Fetch with an uncached query, then check the web build and versioned asset for the intended role. |
| `GET /api/local/status` | Direct loopback with per-launch bearer token. Returns run ID, service day, named services, monotonic sequence, service, provider, recording and hosted statuses. |
| `POST /api/local/commands` | Same local authorization. Requests carry command ID, run ID, last seen transition sequence and service ID. The backend orders requests against Admin transitions. |
| `GET /api/local/commands/{command_id}` | Inspect the outcome if acknowledgment was lost before retrying. |
| Admin audio and rehearsal | Authenticated Admin WS sends audio levels and the initiating private rehearsal. File or live rehearsal is isolated and is released by production start. |
| Viewer and Verifier | Public reader outcome depends on entitled service and revision. Verifier assignments and source clips use separate, service-scoped authorizations. |

A live or stale session cannot be ended by an ordinary shutdown. After KU1 the panel shows **Waiting for KU2**. The automatic 22:00 Singapore time cutoff leaves that choice open until midnight while the same booth run continues. The cutoff still covers an earlier run after a restart, KU2 and custom services. A confirmed KU1-only finish records KU2 skipped. A named emergency stop interrupts the current service without closing the service day. The control panel keeps a last confirmed state while checks are stale. It reports local recording outcome separately from hosted acknowledgement. The service-day authority and attendance are derived from accepted transitions and explicit joins.

If the public connector fails while local Admin is healthy, open local Admin to continue operating the service. **Retry public connector** restarts only the dedicated connector and checks the public routes again.

## Recording outcomes and recovery

Control Panel and Admin share `recording_outcomes`. Each started service has a result, even when its recording never opened. The booth database tracks expected audio segments and write failures separately from the recording drive. The current service is also available as `recording` and individual files as `recordings`.

| Result | What to do |
| --- | --- |
| Missing or incomplete | Keep this PC on. Check the recording drive, inspect **Recording details** and report the problem. An export cannot replace audio lost during capture. |
| Raw saved, export pending | During hosting choose **Retry KU1 export** or the matching service action. The host stays online. A later service can start or continue while that export runs. |
| Finalizing | Wait for the next result. A command acknowledgement only confirms that work was scheduled. |
| Ready | Check the other services too. Wait for the panel to confirm safe shutdown. |

The local `retry_export` command uses the target service ID, current run ID, observed sequence and a unique command ID. The server rechecks the sealed service and its raw audio before offering a retry. A repeated command ID returns its original receipt. When the host is already in shutdown recovery, **Retry recording export** checks the entire day, including KU1 when KU2 was interrupted.

**Maintenance → Test locally** probes the three loopback sites without contacting a public host. **Diagnostics → View recent logs** shows the latest 60 controller transitions and route results in Singapore time, even when the host is offline.
