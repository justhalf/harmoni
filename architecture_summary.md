# GPBB Harmoni architecture

The booth owns live services, access and recordings. The [Windows controller](docs/control-panel-integration.md) starts a private FastAPI server, nginx and Cloudflare Tunnel. The Control Panel can close and reopen while the controller keeps hosting. nginx serves each browser app on its own origin and blocks local operator commands.

## From the mixer to the audience

1. Admin starts a named service. A private rehearsal uses a separate connection and never enters the live transcript.
2. PyAudio captures multichannel PCM. The audio pipeline streams it to Soniox, supplies the Admin meter and records locally. Bounded queues protect capture from slow consumers. Ingestion stops cooperatively so PortAudio can finish a blocking read.
3. The server groups speech into bilingual passages. The local SQLite store records service transitions, passage revisions, attendance, verifier access, private flags and action receipts. Recordings and timed subtitles stay on the booth.
4. Viewer exchanges the passphrase for a browser credential and resolves an eligible service. Its socket subscribes to that service with a cursor. Reconnection replays missing events or loads a snapshot. Raw caption replay is restricted to Admin. The [live protocol](docs/live-service-protocol.md) describes access, correction and retry rules.
5. Named verifiers can hear private clips and publish corrections during live service. A correction checks the passage revision and records any linked flag or suggestion decision atomically. End closes live review. An interruption blocks audience access to the affected transcript.

## Backup and recovery

Keep the [online archive off](docs/booth-archive.md) for the booth rollout. When enabled later, the booth journals only newly enrolled services and sends private backups directly to [D1](cloudflare/README.md). The stopped Control Panel can check receipts and retry pending work without starting the microphone, server or tunnel. A backup receipt confirms storage only. Public reading after shutdown, editorial approval and email delivery belong to a later release.
