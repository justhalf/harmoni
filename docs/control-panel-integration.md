# Control Panel integration

The signed-in AV user's controller supervises one private Uvicorn worker, dedicated nginx and dedicated cloudflared. It uses a restricted per-user named pipe. Public nginx proxies three separately built origins and blocks the local operator endpoints. Session lock or a window close leaves the controller and worker running.

The desktop and Start menu shortcuts open or focus the panel. **Start server** starts hosting. The panel sends the configured public Admin URL to the default browser once when ready and again for each **Go to Admin Dashboard** request. It passes no credentials. Reopening the panel and changing KU stages leave the browser alone. **Start session** in Admin begins live captions.

The header keeps **See public links** to the left of the read-only server status. The panel opens with **Details** collapsed, ending just below the indicators. Choosing **Details** extends the window downward for the checks. Choosing it again restores the previous height. Status updates and stage changes preserve the window height and the operator’s choice. On a small or maximized screen, extra checks appear on separate pages so the main controls stay in view.

During startup and shutdown, the current step and elapsed time replace the action buttons. Dimmed results reflect the last known status. The controller reports steps over the command pipe as it checks the sites, waits for services and verifies recordings. Each step carries the same identity and nonce as the final reply. A step cannot confirm shutdown or extend the request deadline. Closing the panel does not cancel cleanup.

The amber notice is timed from the last change of step. **Retry** checks the original controller process while the command owns the pipe. After a lost reply it requests status and checks any outstanding shutdown receipt. It never submits a second start or stop. A process check alone cannot confirm completion.

The Windows service wrapper allows 20 seconds for its child to stop. The controller waits up to 30 seconds per service and checks Windows again if the wait fails. It waits for a pending stop without sending it twice. After the host acknowledges closure, the controller keeps the local audio server available while stopping the connector and nginx. If either stop fails, **Continue recovery** requests a recording check for the same run and retains the original closure command. Shutdown requires fresh recording confirmation, audio server exit, both Windows services stopped and all Harmoni ports clear. If the audio server exits before the checks can finish, the panel reports an interrupted run.

| Contract | Scope and authority |
| --- | --- |
| `GET /health/probe` | Unauthenticated run identity and protocol probe. Fetch with an uncached query, then check the web build and versioned asset for the intended role. |
| `GET /api/local/status` | Direct loopback with per-launch bearer token. Returns run ID, service day, named services, monotonic sequence, service, provider and recording statuses. |
| `POST /api/local/commands` | Same local authorization. Requests carry command ID, run ID, last seen transition sequence and service ID. The backend orders requests against Admin transitions. |
| `GET /api/local/commands/{command_id}` | Inspect the outcome if acknowledgment was lost before retrying. |
| Admin audio and rehearsal | Authenticated Admin WS sends audio levels and the initiating private rehearsal. File or live rehearsal is isolated and is released by production start. |
| Viewer and Verifier | Public reader outcome depends on entitled service and revision. Verifier assignments and source clips use separate, service-scoped authorizations. |

## Shutdown decisions

Use the confirmed service state to select the command behind **Shut down Harmoni...**. **Keep hosting**, Escape and dismissing the dialog leave the run unchanged. Reject stale confirmations if the run or service changed while the dialog was open.

| KU step | Confirmed command | Expected outcome |
| --- | --- | --- |
| 2 · Before KU1 | `cancel_start` | Stop only if no service has started. After all checks, persist **Server off** at step 1. Both services remain unstarted. |
| 3 · KU1 or 5 · KU2 | Locked | Protect starting, live, reconnecting and ending sessions. End the service in Admin. |
| 4 · Before KU2 | `skip_ku2` | **Skip KU2 and finish** records the skip for this run, begins shutdown immediately and checks KU1’s recording. |
| 6 · Finish after KU2 | `close_day` | Verify both recordings and shut down. Show **Safe to shut down the PC** only after local safety checks pass. |

After KU1 the panel shows **Wait for KU2**. After KU2 it offers shutdown. Admin can resume the last normally ended KU while the same run is hosting. The panel returns to step 3 or 5 and locks shutdown again. A pending shutdown confirmation becomes stale when Resume advances the sequence. Confirmed shutdown prevents Resume. The 22:00 Singapore cutoff and overnight fallback still cover custom services and earlier runs after a restart. They leave the current hosted KU available to resume.

The panel keeps the last confirmed state and blocks ordinary shutdown while status is stale. If both Admin routes are confirmed unavailable, a named emergency stop interrupts the current service without closing the service day. The panel reports local recording outcomes independently of [optional D1 sync](booth-archive.md). The service-day authority and attendance are derived from accepted transitions and explicit joins.

If the public connector fails while local Admin is healthy, open local Admin to continue operating the service. **Retry public connector** restarts only the dedicated connector and checks the public routes again.

## One active Admin tab

The Admin site coordinates tabs and windows sharing an origin and browser storage partition before mounting the dashboard. A phone, another browser profile and loopback Admin have independent access. Server authentication and transition checks remain authoritative. Viewer and Verifier operate independently.

- The browser queues requests using the `harmoni-admin-admission` lock. Only the first waiter requests `harmoni-admin-active`. Waiting tabs show instructions without signing in, polling, opening sockets or sending commands.
- On departure the owner can reserve a short return window. A verified reload with matching single-use storage can reclaim control within 1.2 seconds. Otherwise the first waiter proceeds when the browser releases the lock and the reservation expires. It reads current credentials and host state. A failed or late reload cannot displace a successor.
- If browser storage or the departure event is unavailable, refresh priority may be lost. BroadcastChannel alone offers limited detection if Web Locks are denied. Check the actual booth profile during [Admin qualification](service-desk-qualification.md).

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
