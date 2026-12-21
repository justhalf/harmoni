# Releases and updates

## Qualify a Windows release

1. Build and test Viewer, Admin and Verifier. Check the private Windows interpreter and native imports, separate static roots, same-origin API and WebSockets, and offline Help. Run the three-role browser tests and the [Windows package workflow](https://github.com/justhalf/harmoni/actions/workflows/windows-package.yml) on the intended release commit with publishing disabled.
2. Use the installer and matching checksum from the successful workflow’s **Artifacts**. Follow [Windows setup](windows-setup.md) on a clean test PC and run the [installed Control Panel and Admin tab checks](service-desk-qualification.md). Check both shortcuts, lock and unlock, occupied ports, connector failure and sign-out. Repeat the launch checks after repair.
3. Rehearse cancellation before KU1, KU1-only, KU1/KU2, a custom service and a stale skip. Verify recordings and local Admin recovery. Open Viewer and Verifier on external phones. Have a second maintainer restore the stopped test booth without starting a second connector.
4. Record the revision, Windows and browser versions, audio source and channels, Soniox region, nginx and tunnel profile, observed outcomes and outstanding defects in the private booth record.

For hosted Verifier access, prepare the archive service first. Verify the access acknowledgement and check for duplicate names and the intended access scope in **Verifiers Dashboard**. Replace a pending invitation to give it a fresh 200-hour acceptance window. Check each device’s access and reapply any revocations after a restore.

## Repair and recovery

- **Repair**. With Harmoni stopped, choose **Maintenance → Repair installation**. The cached package restores program files and shortcuts. If the cache is unavailable, run the same version’s verified installer with `-InstallAction Repair`. After either route, open the Control Panel and choose **Test locally** before hosting.
- **Backup**. Before updating an installed booth, stop hosting and keep the working installer, ProgramData site profile, protected operator preferences, recordings and manifests, transcript database, service-day transitions and transfer outbox. Restrict access to maintainers.
- **Rollback**. Stop hosting and run the previous release’s verified installer. Restore its matching backup. On a different Windows profile, set up the protected credentials again. Check recordings, site routes and access revocations before reopening the booth.
- **Removal**. Running the installer with `-InstallAction Uninstall` removes Harmoni and its dedicated services while retaining operational data.

## Windows updates

The Control Panel checks stable GitHub Releases at startup and every five minutes while open. It downloads updates automatically, even while hosting. Choose **Updates → Check now** for an extra check. Harmoni compares this PC directly with the latest release, so you can skip versions. It checks the size and SHA-256 from GitHub before using a download. Reopening the panel or retrying a failed download reuses verified files from the same update. **Help → About Harmoni** lists the host and website versions separately.

**Websites only.** When the server and Windows components match, the panel automatically downloads a small website package. It prepares all three sites before switching them together. The host, recording, tunnel and nginx keep running. New visits use the updated sites immediately. An open tab on a changed site shows a dismissible notice. Finish edits and end private rehearsal before refreshing. A failed check or incomplete download leaves the current sites in place. Open **Updates** to retry.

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

If verification fails, setup keeps the previous version or restores the files it replaced. If the PC loses power during replacement, reopen the panel and follow the repair prompt before hosting. A missing or damaged repair archive requires the full installer.

## Publish a stable release

To publish a qualified build, run **Windows qualification package** on the tested main commit with a new version such as `v1.2.3` and enable **Publish a stable Windows update from main to GitHub Releases**. The workflow publishes the full installer, website ZIP, release record, eight component ZIPs and their checksums. Publish the complete set so even a booth several versions behind can select only the downloads it needs. The website ZIP filename includes the aggregate host fingerprint. Each component ZIP filename identifies the contents of that component. Keep the version tag unique. Development commits, workflow artifacts, draft releases and prereleases are excluded from update checks. Deploy hosted archive changes separately.

## Website rollback

The website files live under `ProgramData\GPBB Harmoni\web` in a directory for the installed host version and revision. Previous hashed assets stay available to open tabs. Restarting or repairing the same host keeps the active website version. For a website correction, publish a higher version containing the corrected frontend. For an emergency rollback while stopped, close the Control Panel and move both `a.json` and `b.json` markers out of that host directory if present. This restores the bundled sites. Withdraw the faulty release or publish the fix before reopening the panel to avoid applying it again.
