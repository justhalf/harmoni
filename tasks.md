# Design and regression notes

Review these proposals against the [current qualification checks](docs/service-desk-qualification.md) before scheduling work.

- Define a repeating server-side Demo Mode with synthetic text every few seconds. Keep it separate from private rehearsal with a real input or sample file.
- Recheck the Admin audio monitor on expired or revoked credentials. Require a clear sign-in prompt without an endless retry loop. See [F08](tests/qualification/cases.tsv).
- Explore a more Christ-centered reading and service-management experience in Viewer and Admin.
- Consider reserving “Connecting…” for initial connection in captions and the Admin monitor. Keep later interruptions and recovery visible.
- Test nonselectable status labels on desktop and mobile. Preserve tap, keyboard and popup access when suppressing default selection behavior.
