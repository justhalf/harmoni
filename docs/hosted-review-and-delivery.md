# Hosted reader, review and delivery

The booth remains the authority for live captions, attendance and service end. The archive can run on a separate machine. It becomes authoritative for private editing and published editions of an acknowledged service. Keep the Viewer and Verifier addresses stable when routing switches. Choose the hosting operator, region, sender, provider and retention policy with GPBB before exposing production content.

## Start a test archive

Install the pinned dependencies from `server/requirements.txt` and retain the repository's `shared/brand/assets/` beside the server directory. Use a separate data directory for the archive and give only the archive runtime and its delivery worker access to it.

| Setting | Purpose |
| --- | --- |
| `HARMONI_ARCHIVE_DATA_DIR` | Writable directory on the hosted machine. Keep its database and backups together. |
| `HARMONI_AUDIENCE_PASSPHRASE` | Announced passphrase used on the standalone Viewer. Keep it synchronized with the live reader policy. |
| `HARMONI_ARCHIVE_KEY` | Shared transfer secret of at least 32 bytes. Supply it to the booth uploader and the archive receiver through private configuration. |
| `HARMONI_ARCHIVE_MAINTAINER_TOKEN` | Independent bearer token for archive-side invitation reissue and revocation. Route these operations through the maintainer's private ingress. |
| `HARMONI_INVITATION_KEY` | A base64-encoded 32-byte random issuing key held in the archive runtime's private configuration. Give the archive its own key. Installed Windows booths provision their key automatically in the operator's protected settings. A standalone booth needs its own key in this setting. |
| `HARMONI_VERIFIER_ORIGIN` | The HTTPS Verifier origin used in private links and QR codes. The Windows booth reads it from the installed site profile. Keep the origin stable across live and hosted routing. |
| `HARMONI_PRODUCER_GRANTS` | Optional JSON map from SHA-256 bearer-token digest to `{"producer_id":"fixture","services":["a-prepared-service-id"]}`. A grant has passage and suggestion access for those service IDs only. |

From `server/`, run `python -m uvicorn hosted_main:app_from_environment --factory --host 127.0.0.1 --port 8200`. A fresh health response identifies the archive and its protocol. Keep the public ingress HTTPS. Route the shipped Viewer and Verifier builds and their APIs at the appropriate existing origins, preserving host-only cookies and the request Host.

- Route live readership, captions, verification and Admin traffic to the booth while it owns the active service. Test WebSocket forwarding at the usual Viewer origin.
- Route archived service API operations and editorial work to the archive after the transcript and eligibility acknowledgments. Switch service-scoped flag writes to the same authority as the edition being displayed. Keep the booth routes for active and other unsealed services.
- Route `/api/archive/v1/transfer` only to the private archive intake. Restrict archive maintenance paths to named maintainers.
- Keep archived routing and the web bundles up while the booth is off. Probe the archive and the live application separately. A lost live route alone gives no new reading entitlement. An acknowledged recording on the booth and an acknowledged archive component have separate outcomes.

## Transfer a service

When the archive URL and key are configured, day closure gives the uploader up to eight seconds to obtain fresh receipts. Check transcript, reader access and private audio individually in Admin or the Control Panel. A previously acknowledged KU1 transcript can be available while the final-day access update is still pending. The scheduled uploader resumes outstanding work after a timeout or outage.

Start a test KU1, let a test phone join, and accept a named verifier invitation. Settle one pair, such as Indonesian **Paulus menulis kepada jemaat di Filipi.** and English **Paul wrote to the church in Philippi.** End the real test session in Admin. Confirm recording status independently.

On the booth, set `HARMONI_ARCHIVE_URL` to the HTTPS archive ingress and set `HARMONI_ARCHIVE_KEY` to the same approved transfer secret. Use the same `HARMONI_DATA_DIR` and `HARMONI_RECORDINGS_DIR` as the installed booth. To transfer the approved bounded verifier clips, set `HARMONI_ARCHIVE_CLIPS=1`. Then run `python -m hosted_worker upload` from `server/`. Schedule this command while booth hosting is running so service-day changes and later private reports, cancellations and revocations can be mirrored. Run it again after confirmed day closure. If an original recording was restored later, retry clips from that same service with `python -m hosted_worker upload --retry-audio-for SERVICE_ID`.

Update both the booth and archive before relying on all-service invitations for hosted review. The booth issues these invitations. Signed eligibility snapshots carry accepted grants, device sessions and revocations to the archive. Pending codes remain at the booth. Check the latest eligibility receipt before assuming an access change has reached the archive.

For earlier service-specific grants, give the booth backend `HARMONI_ARCHIVE_MAINTENANCE_URL` and `HARMONI_ARCHIVE_MAINTAINER_TOKEN` through private configuration. Set the URL to the dedicated HTTPS maintenance ingress. The booth forwards authorized service-scoped requests after receiving both transcript and eligibility receipts. Pending service-specific codes close when a hosted service ends. The archive's bearer belongs only on the booth and archive backends.

For scheduled key rotation, use `HARMONI_INVITATION_KEYS` as a JSON map from key ID to base64 value and `HARMONI_INVITATION_KEY_ID` for the new active key. Keep the old entry through the last pending deadline. The default ID for a single key is the first 16 hex characters of the SHA-256 digest of its decoded bytes. If a key is compromised, activate a fresh independent key and add the compromised ID to `HARMONI_REVOKED_INVITATION_KEY_IDS`. This comma-separated list closes pending invitations issued by those keys on startup. Keep keys in separate protected configuration when backing up or restoring the database. Apply current revocations before granting access from a restored archive.

The uploader signs ordered messages containing sealed text, entitlement and verification state, and optionally the bounded clip objects. A receipt verifies the exact payload and records its sequence. A retry sends durable pending work. The latest reviewed transcript remains readable when mail is unavailable. After an interruption, inspect the transcript, eligibility and audio acknowledgments individually and retry using the original booth database. New devices receive the last eligible closed-day service only after the required receipts exist. Known attendees retain their own service. Confirm both outcomes with the booth stopped before cutover.

## Enable email for a service

Email requests are off by default. After commissioning delivery, set `HARMONI_EMAIL_SERVICES` on the booth and archive to a comma-separated list of exact service names or service IDs. For example, `KU1,KU2` enables those recurring services. Use a dated service ID for a single occurrence. Restart the respective apps to apply changes.

The booth also requires the archive origin and signing key. It shows a request as waiting until the archive acknowledges eligibility, including the latest subscription changes. This receipt confirms synchronization only. The archive also requires `HARMONI_MAIL_FACTORY` and `HARMONI_MAIL_FROM`. Test the worker with a fixture address before enabling a service. Disabling new enrollment preserves existing cancellation links and published PDF access.

## Preview, publish and deliver

1. Sign in with a named verifier invitation. Use the service picker to check two transferred services with the same sign-in. Test revocation and verify that earlier service-specific invitations still reject the wrong service.
2. Open the private draft. Correct **karunya** to Indonesian **karunia**, leaving the correct English **We live by grace.** unchanged. Save, then preview the complete bilingual draft. A refreshed draft requires a refreshed preview.
3. Confirm the service name and draft version. Publishing stores one immutable edition and queues only opted-in recipients for that service. Concurrent confirmations of one draft return the same edition. A later release emails subscribers only when the verifier explicitly selects resend.
4. Open the released PDF from an eligible reader and with the phone offline. Check the Indonesian section followed by the English section, full text, order and page numbers. Try the old service while the new one is live.
5. Configure an approved provider adapter and set `HARMONI_MAIL_FACTORY` to its `module:factory` and `HARMONI_MAIL_FROM` to the authorized sender address. The factory returns an implementation of `MailProvider` in `server/hosted_editorial.py`. Each send has a stable idempotency key. Return a confirmed provider receipt for an accepted send, a proven failure for a rejection, or an uncertain result if no definitive receipt exists.
6. Run `python -m hosted_worker deliver --limit 25` on the archive. Test cancellation before dispatch. Use `python -m hosted_worker jobs` for recent outstanding job IDs. The listing omits addresses. For an uncertain send, use the private edition and subscription IDs with `python -m hosted_worker reconcile EDITION_ID SUBSCRIPTION_ID`. The adapter must prove the original send did not occur before a retry can be queued. A confirmed send is never dispatched again.

Use approved fixture addresses and delivery adapters for commissioning. Retain the transaction database during rollback or store migration, including its sequence, outstanding work and provider receipts. Configure and prove backups, restore, per-category retention and deletion before loading GPBB production data.

## Verify the integration with fixtures

Run `python -m pytest -q tests/test_hosted_archive.py` from `server/`. The archive fixture uses a signed handoff, two services, private audio, named verifier revocation, edited editions and a simulated uncertain delivery. It does not contact a mail provider or use production credentials.

A suggestion producer can fetch `GET /api/producer/services/{service_id}/passages?after=0` and submit a private suggestion to `POST /api/producer/services/{service_id}/suggestions`. For the pair Indonesian **Jangan putus asa.** and English **Lose hope.**, use the actual passage ID and current revision from the producer response. Resume with the returned `next` and `edition_id` values. Submit an external ID and `{"changes":{"en":"Do not lose hope."}}` alongside those fields. A scoped bearer credential permits those two actions only. Confirm that the Viewer still reads **Lose hope.** until a named verifier accepts or edits and publishes the correction.
