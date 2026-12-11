# Release and migration

Each Windows package records its source revision, component versions, bundle identities and file checksums. Record the tested Windows/browser versions, capture identity and channels, verified Soniox project region, nginx/tunnel profile, rollback version and hosted functionality in the private booth record.

1. Build and test Viewer, Admin and Verifier. Verify the private Windows interpreter and native dependency imports, distinct static roots, same-origin API and WebSocket use, and the bundled Help offline. Run the Windows package workflow against the intended release commit.
2. Record a rollback before replacing files. With Harmoni stopped, back up the approved installer/package, ProgramData site profile, recording directory and manifests, transcript/revision database, service-day transitions and transfer outbox. Restrict the backup to maintainers. Windows DPAPI settings must be reprovisioned after restoring to a different profile.
3. Install the new revision with the AV profile signed in. Use `Install-Harmoni.cmd -InstallAction Repair` from the same verified package to reinstall program files and recreate shortcuts. `-InstallAction Uninstall` removes the program and dedicated services and retains operational data. To roll back, install the verified previous package while stopped and restore the compatible data checkpoint.
4. Check cold and repeated launch, panel close, lock/unlock, unrelated occupied ports, connector failure and sign-out. Rehearse KU1-only, KU1/KU2, a custom service and stale skip. Exercise recordings, fallback local Admin, and the separate Viewer and Verifier on external phones.
5. Confirm a second maintainer can restore the stopped booth without starting a second connector. Check older recordings, authorized transcript text, current route state and a test support incident before using the release for a service.

Record the run, test role, expected outcome, observed result, revision and any remaining defect. Release artifacts built by CI are qualification candidates. Verify a trusted installer or signature before using it on the production booth.
