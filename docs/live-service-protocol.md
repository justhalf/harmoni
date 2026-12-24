# Live service protocol v2

The booth owns live service transitions and settled passage revisions. Send browser requests to the origin that served the app. Use the Viewer and Verifier's own host-scoped cookies. Admin sends its authenticated bearer token. The booth reads and writes the durable SQLite database locally. [Control Panel integration](control-panel-integration.md) · [Booth backup and sync](booth-archive.md)

## Service and access

| Role | Request | Result |
| --- | --- | --- |
| Viewer | `POST /api/viewer/resolve` with `{}` | Current access outcome and permitted service, if any. |
| Viewer | Same route with `{"passphrase":"example only"}` | Verifies the phrase and issues the host-only reader cookie. It records attendance if the browser joins a live production service. |
| Viewer | Same route with `{"service_id":"service-ku1"}` | Resolves an eligible pinned service for this tab. |
| Viewer | Same route with `{"service_id":"service-ku2","join":true}` | Explicitly joins KU2 if it is still admitting readers. This advances the browser's latest live join. |
| Admin | `POST /api/admin/services` with `{"name":"KU1","expected_sequence":0}` | Creates or reuses a prepared service and its durable ID. |
| Admin | `POST /api/admin/session/toggle` with `active`, `service_id`, `run_id`, `expected_sequence` and `action_id` | Applies the transition once at the given run and sequence. A stale sequence returns 409. |
| Admin | Same route with `active: true`, `resume: true`, the ended service ID, run, sequence, a fresh action ID, `expected_input` and `allow_end_rehearsal` | Resumes the last normally ended KU1 or KU2 in this open run. Retry a lost response with the same action ID. |
| Admin | `POST /api/admin/verifiers`, then `POST /api/admin/verifier-access/invitations` with `verifier_id`, `purpose` and `action_id` | Creates or reuses a pending invitation for all current and future services. First access and device sign-in use explicit purposes. |
| Admin | `GET /api/admin/verifier-access` | Returns the entire roster, invitation and assignment metadata, active device information, deadlines and identifiers of people with earlier service-specific access. |
| Admin | `POST /api/admin/verifier-access/invitations/{invitation_id}/reveal` | Returns the original unused code after checking current state. Put the code in the Verifier URL fragment to build the private link and QR. |
| Verifier | `POST /api/verifier/invitations/preview` with `{"code":"example only"}` | Returns the name, stable verifier ID, scope, accept-by time and server time. A roster invitation returns `all_services: true` and `service: null`. Preview leaves the invitation available for confirmation. |
| Verifier | `POST /api/verifier/invitations/accept` with the same body | Consumes the invitation, records assignment and issues the verifier cookie. `GET /api/verifier/session` returns the currently effective assignment while its sign-in remains valid. |

Viewer resolution returns `phase`, `service`, `services` and `current_service`. The phases are `auth`, `waiting`, `live`, `ended` and `pending`. For an authorized service, its separate state is `prepared`, `live`, `ending`, `ended` or `interrupted`. A KU1 attendee can keep reading KU1 during the gap and during KU2. A newcomer in the gap waits. A newcomer after confirmed day closure can open the final ended service. Only current live joins establish attendance. The Admin listener total (`active_clients`) includes authenticated waiting browsers (`waiting_clients`). Viewer polls every five seconds while waiting. An inactive waiting browser drops from the count after 15 seconds. Tabs with the same reader credential count once across the switch to live captions. Reader credential validity defaults to 90 days and can be set through `HARMONI_READER_RETENTION_DAYS`. An interruption leaves the service pending. Viewer snapshots, events, flags and streaming access close for that service, including for attendees. The booth retains the local record for reconciliation.

New invitations for first access and additional devices are single use and expire 200 hours after issue. Reopening or copying a link preserves its deadline. Under `/api/admin/verifier-access`, replace or withdraw a pending invitation, revoke one device or revoke the entire assignment.

New device sessions have `expires_at: null` and no server time limit. Each device stays signed in independently until sign-out or revocation. A successful `GET /api/verifier/session` renews its persistent cookie. If the browser discards that cookie, the verifier needs another invitation. For all-service access, this endpoint includes `services` and a suggested `service`, which is null while no services are available. The verifier chooses which service to view or edit.

Earlier invitations and assignments retain their original limits. Manage them under `/api/admin/services/{service_id}`. These routes and the roster-wide routes reject one another's invitation and assignment IDs. [KU quick guide](ku-quick-guide.md) · [Audience and verifier guide](audience-and-verifier.md)

## Resuming a KU

Use `can_resume` and the current service from `GET /api/admin/service-status`. The selection for a new Start is independent. The booth rechecks the run, sequence, service, audio input and rehearsal under the same lock as Start and shutdown. Another start, confirmed closure, a server restart or an interruption prevents resuming the previous KU.

Resume sends `service.changed` with state `live` on the existing cursor sequence. It keeps attendance, the original start time, edition, earlier corrections and current permissions. It opens a new recording segment and provider stream. The first new passage includes `gap: true` and an integer `resume_seconds` for the interruption. After the next End, subtitle downloads cover the complete service on the original clock. Only the latest sealed export is available.

## Snapshot and replay

The negotiated Viewer WebSocket uses `/ws/listen`. Subscribe with the selected service and last applied cursor. Omit `after` for an initial snapshot. Use the same service ID through temporary disconnects.

```json
{"version":2,"service_id":"service-ku1","after":7}
```

A snapshot carries the service, the ordered settled passages and the cursor. Each event after that cursor adds or replaces a passage, or changes service state. The service records one event for a bilingual correction. The receipt below reflects a single revision of passage `p1`.

```json
{
  "type":"passage.replaced",
  "service_id":"service-ku1",
  "cursor":8,
  "passage":{
    "passage_id":"p1","order":1,"revision":2,
    "id":"Paulus menulis kepada jemaat di Filipi.",
    "en":"Paul wrote to the church in Philippi.",
    "start_ms":11000,"end_ms":14300,
    "origin":"verifier","changed":["id","en"],"gap":false
  }
}
```

Apply each event to its matching service in cursor order. Ignore a repeated event or an older passage revision. On a gap, fetch a fresh authorized snapshot before resuming. `GET /api/viewer/services/{service_id}/snapshot` and `GET /api/viewer/services/{service_id}/events?after=7` support the same boundary. `replay` on a socket event marks catch-up. `ready` identifies the end of catch-up, and `interim` carries separate live machine text and upstream status. A connection closed with code 1008 must return to authorization or refresh. Temporary transport or storage errors can retry against the selected service. Load the matching Viewer build after updating the host. A passphrase alone cannot subscribe to the socket.

A named verifier uses the parallel `/api/verifier/services/{service_id}/snapshot` and `/events?after=7` routes. `/live-status` supplies transient Indonesian and English updates with the provider state. `/passages/{passage_id}/clip?context=1` is an authorized WAV request. `X-Clip-State` distinguishes `ready`, `partial`, `pending` (409) and `unavailable` (404). Perform text review independently of clip availability.

## Corrections and private reports

A live correction is `POST /api/verifier/services/{service_id}/passages/{passage_id}/corrections`. Include only the edited language fields. English-only, Indonesian-only and bilingual edits use the same contract.

```json
{
  "base_revision":1,
  "changes":{"id":"Paulus menulis kepada jemaat di Filipi.","en":"Paul wrote to the church in Philippi."},
  "action_id":"ed0f4fbb-62e2-4db9-8a02-4a36b19928ab"
}
```

The committed receipt contains `action_id`, `passage`, `changed` and `cursor`. Retry an identical action with its original ID, or fetch `GET /api/verifier/services/{service_id}/actions/{action_id}` after a lost response. For 409 with `detail.current`, preserve the draft and compare against the current wording. Undo creates a new attributed revision. A publish can resolve a private flag by sending its `case_id` and `case_version` together. Edits to a private automated suggestion can send `suggestion_id` to record the disposition with the publication.

Audience reports use `POST /api/viewer/services/{service_id}/passages/{passage_id}/flags` with `observed_revision`, optional `edition_id`, `action_id` and nullable `language`. The four choices encode as `null`, `"id"`, `"en"` and `"both"`. The private receipt contains only the accepted `receipt_id` and `language`. The first accepted contribution from a browser holds for a service, edition, passage and revision. The assigned verifier can inspect grouped counts and wording via `GET /api/verifier/services/{service_id}/flags`. Private disposition accepts `state`, `version` and `action_id` at `POST /api/verifier/services/{service_id}/flags/{case_id}/disposition`.

Once live review ends, verifiers can read the record and retrieve earlier receipts. New corrections, verifier flags and decisions are closed. An eligible reader can still flag a passage in a normally ended service while the booth is available.

## Optional live suggestions

The booth accepts suggestions only from explicitly configured producers. Set `HARMONI_PRODUCER_GRANTS` to a JSON map from a bearer token’s SHA-256 digest to a grant such as `{"producer_id":"example","services":["service-id"]}`. Keep tokens private. With the setting absent, no producer has access.

A producer can fetch assigned live text and adjacent context with `GET /api/producer/services/{service_id}/passages?after=0` and submit a proposed change with `POST /api/producer/services/{service_id}/suggestions`. Reuse the external ID when retrying the same suggestion. The assigned verifier can read `GET /api/verifier/services/{service_id}/suggestions` and post an action ID to `/suggestions/{suggestion_id}/accept` or `/suggestions/{suggestion_id}/dismiss` under that service. Only an explicit verifier publication can change the public text.

## Request outcomes

| Result | Client response |
| --- | --- |
| 401 | Authenticate with the appropriate role. Revoked sessions lose scoped access. |
| 403 | Reopen the correct Harmoni origin. |
| 404 | The requested scope or private item is unavailable. |
| 409 | Refresh the current state or reconcile the action before retrying. |
| 422 | Correct the supplied fields or language selection. |
| 429 | Respect `Retry-After`. Retain the unsent intent. |
| 503 | Keep machine captioning available and show durable writes as pending until acknowledged. |
