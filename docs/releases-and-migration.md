# Release and migration

Each Windows package records its source revision, component versions, bundle identities and file checksums. Record the tested Windows/browser versions, capture identity and channels, verified Soniox project region, nginx/tunnel profile, rollback version and hosted functionality in the private booth record.

1. Build and test Viewer, Admin and Verifier. Verify the private Windows interpreter and native dependency imports, distinct static roots, same-origin API and WebSocket use, and the bundled Help offline. Run the three-role browser path and the Windows package workflow against the intended release commit. [Admin Dashboard qualification](service-desk-qualification.md)
2. Record a rollback before replacing files. With Harmoni stopped, back up the approved installer/package, ProgramData site profile, recording directory and manifests, transcript/revision database, service-day transitions and transfer outbox. Restrict the backup to maintainers. Include the AV profile’s protected operator preferences in the backup. Restoring an older launcher that reads its audience passphrase from preferences requires that matching preferences backup. Reprovision Windows DPAPI settings when restoring to a different profile.
3. Run the verified setup executable with the AV profile signed in. **Maintenance → Repair installation** uses the cached package to reinstall program files and recreate shortcuts. If the cache is unavailable, run the setup executable for the same version with `-InstallAction Repair`. Running it with `-InstallAction Uninstall` removes the program and dedicated services and retains operational data. To roll back, run the verified installer for the previous version while stopped and restore the compatible data checkpoint.
4. Check cold and repeated launch, panel close, lock/unlock, unrelated occupied ports, connector failure and sign-out. Rehearse KU1-only, KU1/KU2, a custom service and stale skip. Exercise recordings, fallback local Admin, and the separate Viewer and Verifier on external phones.
5. Confirm a second maintainer can restore the stopped booth without starting a second connector. Check older recordings, authorized transcript text, current route state and a test support incident before using the release for a service.

For hosted Verifier access, update the archive service before enabling the new Admin Dashboard at the booth. Keep the existing database and test the migration with a copy before the first service. Wait for the archive to acknowledge the access sync. In **Verifiers**, check for duplicate names and confirm who needs all-service access. Existing invitations retain their original scope and expiry. Issue a new invitation to grant access across services. After restoring a backup, reapply current revocations and verify access before reopening the dashboard.

## Windows updates

The Control Panel checks stable GitHub Releases at startup and every five minutes while open. It downloads updates automatically, even while hosting. Choose **Updates → Check now** for an extra check. Harmoni compares this PC directly with the latest release, so you can skip versions. It checks the size and SHA-256 from GitHub before using a download. Reopening the panel or retrying a failed download reuses verified files from the same update. **Help → About Harmoni** lists the host and website versions separately.

**Websites only.** When the server and Windows components match, the panel automatically downloads a small website package. It prepares all three sites before switching them together. The host, recording, tunnel and nginx keep running. New visits use the updated sites immediately. An open tab on a changed site shows a dismissible notice. Finish edits and refresh when ready. A failed check or incomplete download leaves the current sites in place. Open **Updates** to retry.

**Host changes.** A blue arrow by **Updates** shows an update is available. Let the download finish in the background. Finish the session, wait for recording export and stop Harmoni. Choose **Close panel and install** and approve the Windows prompt. Keep the PC online while setup rechecks the selected release with GitHub. Reopen the panel, check both versions and test the sites. The Control Panel never stops a live session to install an update.

The panel downloads a small release record and the components that changed. A mixed release installs together, including its websites if they changed. Setup rebuilds the offline repair package locally using verified files from the previous repair archive. Allow space for the temporary unpacked package, backups and the new repair archive.

| Component | How Harmoni applies it |
| --- | --- |
| Server code | Replace the application modules, remove retired modules and test imports with the installed private Python. |
| Site configuration | Keep the configured site addresses, add missing defaults and enable all three localhost routes. Regenerate nginx.conf and check it with nginx. |
| Python packages | Replace the packaged libraries from the verified wheel build and test imports. No online pip install runs at the booth. |
| Python runtime | Update the embedded interpreter independently of the libraries. |
| nginx or cloudflared | Update each tool independently while the dedicated services are stopped. Keep the connector token. |
| FFmpeg or Windows application | Update the media tools or the Windows files and offline Help independently. |

If verification fails, setup keeps the previous version or restores the files it replaced. If the PC loses power during replacement, reopen the panel and follow the repair prompt before hosting. A missing or damaged repair archive requires the full installer. Older panels need a one-time full installation to recognize component releases. When a stable release offers only the older full installer, the new panel downloads it automatically and waits for approval.

To publish a qualified build, run **Windows qualification package** on the tested main commit with a new version such as `v1.2.3` and enable **Publish a stable Windows update from main to GitHub Releases**. The workflow publishes the full installer, website ZIP, release record, eight component ZIPs and their checksums. Publish the complete set so even a booth several versions behind can select only the downloads it needs. The website ZIP filename includes the aggregate host fingerprint. Each component ZIP filename identifies the contents of that component. Keep the version tag unique. Development commits, workflow artifacts, draft releases and prereleases are excluded from update checks. Deploy hosted archive changes separately.

The website files live under `ProgramData\GPBB Harmoni\web` in a directory for the installed host version and revision. Previous hashed assets stay available to open tabs. Restarting or repairing the same host keeps the active website version. For a website correction, publish a higher version containing the corrected frontend. For an emergency rollback while stopped, close the Control Panel and move both `a.json` and `b.json` markers out of that host directory if present. This restores the bundled sites. Withdraw the faulty release or publish the fix before reopening the panel to avoid applying it again.

Record the run, test role, expected outcome, observed result, revision and any remaining defect. Release artifacts built by CI are qualification candidates. Verify a trusted installer or signature before using it on the production booth.
