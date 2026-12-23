# Optional D1 intake for Harmoni

The Windows build runs with the archive off. No Cloudflare changes are required to install, update, record or host live services. Nothing in the build job applies this schema, attaches a route or uploads a Worker.

## Boundary of this release

This is the private booth storage contract `harmoni-booth-1`. **Synced** means that D1 acknowledged the booth's records. It does not imply that an online reader, verifier or email service is available. The public Worker and its review and publication integration belong to the later rollout. The earlier Worker draft has a different schema. Do not point it at this database, apply its SQL on top of this schema, or enable archive access on a live booth before the matched integration is qualified.

## For later commissioning

1. Use a dedicated, empty D1 database. Record the Cloudflare account ID and the D1 database ID. Apply [0001_booth.sql](migrations/0001_booth.sql) once to that empty database. Never reset or replace an existing site.
2. On the trusted release computer, use the server's Python environment with `httpx` installed. Keep the site's protected `harmoni.secrets.json` outside source control. It holds independent, random 32-byte keys encoded as hex under `PHRASE_KEY`, `SNAPSHOT_KEY` and `RECEIPT_KEY`.
3. Run `python cloudflare/provision_booth.py ACCOUNT_ID DATABASE_ID /private/path/harmoni.secrets.json`. Use the printed single INSERT in the same D1 database. The tool works offline and outputs only the protocol, database identifier and a non-secret tag bound to the account, database and key set. It cannot overwrite a configured site.
4. Configure the stopped Control Panel with a dedicated D1 token with write permission, the same account and database IDs, and the protected key file. The explicit check verifies the site and writes only the setup probe. Keep tunnel, deployment and D1 credentials separate.
5. Keep the feature disabled until the release checks pass. Use a controlled commissioning site first. Test lost replies, blocked D1, an unavailable Worker, a second host and stopped recovery. Do not use live congregation data to test.

## Contract for the future consumer

- The booth uses the D1 query API directly. All dynamic parameters are bound. Setup, hosting leases, journal transfers and handoff proofs make zero Worker calls.
- A service has a stable ID and day. The empty service ID identifies a day manifest. Each receipt binds an operation ID, site, immutable target digest, parent, sequence and ordered part hashes. Private staging uses content-addressed parts and bounded batches. Unreferenced parts are **never** accepted data.
- The first part is the metadata object. The remaining parts are passage objects in order. Reassemble the service by assigning those objects to `passages` on the metadata. A day has just its metadata, including enrolled IDs and digests. Verify all part hashes, canonical UTF-8 JSON, the snapshot signature and the target digest before using a record. Reference serialization and HMAC inputs are in [archive_d1.py](../server/archive_d1.py). No audio, raw phrase or signing key belongs in this intake.
- An active host holds one generation, with a 120-second lease and a 20-second safety margin. Private intake does not claim publication authority. A guarded day transfer verifies the exact member heads and commits the proof and lease release in one database statement. An archive sync with the server stopped can use only a stable ARCHIVE or RECOVERY generation. It never claims BOOTH. Recovery first resolves any existing receipt and excludes unexpired writers.
- Read only verified receipt chains. The signed `booth_transfers.days` list identifies the requested handoffs. Require a matching `booth_confirmations` row and verify its transfer proof for each day. A missing service, changed revision or review hold leaves that date pending while other complete dates can finish. Never make a recovered or disputed service public or send mail on the strength of any intake receipt. Maintain interruption history and preserve holds across later snapshots.
- The later consumer must install a `booth_barriers` row in the **same transaction** as any conflicting online review, grant, hold, publication, opt-out or delivery change. Use the affected day and service ID, or an empty service ID for a day-wide barrier. The booth never clears barriers. Only a reconciler with proof of the combined state can settle them. Do not overwrite a later edition or promote an older day as latest on late intake.
- Keep the database private. No public handler may serve raw intake, grant or subscription records. After a Worker failure, restore public access independently. A successful D1 receipt never requires re-uploading because a public page was unavailable.
