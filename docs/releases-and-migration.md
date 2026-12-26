# Releases and updates

## Qualify a Windows release

1. Build and test Viewer, Admin and Verifier. Check the private Windows interpreter and native imports, separate static roots, same-origin API and WebSockets, and offline Help. Run the three-role browser tests and the [Windows package workflow](https://github.com/justhalf/harmoni/actions/workflows/windows-package.yml) on the intended release commit with publishing disabled.
2. Use the installer and matching checksum from the successful workflow’s **Artifacts**. Follow [Windows setup](windows-setup.md) on a clean test PC and run the [installed Control Panel and Admin tab checks](service-desk-qualification.md). Check both shortcuts, lock and unlock, occupied ports, connector failure and sign-out. Repeat the launch checks after repair.
3. Rehearse cancellation before KU1, KU1-only, KU1/KU2, a custom service and a stale skip. Verify recordings and local Admin recovery. Open Viewer and Verifier on external phones. Have a second maintainer restore the stopped test booth without starting a second connector.
4. Record the revision, Windows and browser versions, audio source and channels, Soniox region, nginx and tunnel profile, observed outcomes and outstanding defects in the private booth record.

For this pilot, use a fresh database on a clean Windows installation. Keep earlier test data separate. The repair, rollback and update procedures below apply to compatible releases on the new installation. They do not migrate a pre-release booth. Before release, [qualify with the archive off](booth-archive.md). Sign in with a test invitation. Check for duplicate names and the intended access scope in **Verifiers Dashboard**. Replace a pending invitation to give it a fresh 200-hour acceptance window. Check each device’s access and reapply any revocations after a restore.

## Repair and recovery

- **Repair**. With Harmoni stopped, choose **Maintenance → Repair installation**. The cached package restores program files and shortcuts. If the cache is unavailable, run the same version’s verified installer with `-InstallAction Repair`. After either route, open the Control Panel and choose **Test locally** before hosting.
- **Backup**. Before a host upgrade, stop hosting and keep the working installer, ProgramData site profile, protected operator preferences, recordings and manifests, transcript database, service-day transitions, journal, archive settings and sync receipts. Restrict access to maintainers.
- **Rollback**. Stop hosting and run the previous release’s verified installer. Restore its matching backup. On a different Windows profile, set up the protected credentials again. Check recordings, site routes and access revocations before reopening the booth.

Closing the Control Panel can leave a background controller running. Setup asks an idle controller to exit and waits for it to close before changing host files. If setup reports an older controller, finish any recording, save your work, sign out of Windows and sign back in. Retry setup before reopening the panel.

## Removal outcomes and recovery

Fresh installations include a separate uninstaller that stays available during removal, even if the original program folder is gone. See [Windows setup](windows-setup.md) for the recording and history choices. For maintainers, the installed `Open-Harmoni.exe -Uninstall` and the verified setup executable with `-InstallAction Uninstall` open the same wizard. Earlier builds without this registration use their own removal process.

| Wizard result | What to do |
| --- | --- |
| **Unable to continue** | Resolve the blocker, then choose **Check again**. Use **Back** to change the destination before removal starts. |
| **Uninstall incomplete** | Read **View details**, resolve the problem and choose **Retry**. To resume after closing the wizard, use a desktop with access to the booth files and choose **Installed apps → GPBB Harmoni → Uninstall**. Keep the saved files and drives available for verification. |
| **Restart required** | Save your work. Choose **Restart now** and confirm, or **Restart later**. Windows may ask for administrator approval if your account lacks restart permission. After Windows restarts, reopen removal through **Installed apps** and choose **Retry** to verify completion before reinstalling. |
| **Uninstalled with leftovers** | An empty folder or another harmless item remains. Choose **Finish**, or close the program holding the folder and choose **Retry cleanup** while the wizard is open. An empty folder alone needs no restart. |
| **Uninstalled successfully** | Check the reported recording locations and history file, then choose **Finish**. |

## Windows updates

The Control Panel checks stable GitHub Releases at startup and every five minutes while open. A blue arrow by **Updates** shows an update is available. Downloads start automatically, even while hosting. Choose **Updates → Check now** for an extra check. Harmoni compares this PC directly with the latest release, so you can skip versions. It checks the size and SHA-256 from GitHub before using a download. Reopening the panel or retrying a failed download reuses verified files from the same update. The panel, host and websites can have different versions. See **Help → About Harmoni**.

**Control Panel only.** We recommend waiting until you shut down Harmoni so the panel stays available throughout the service. If you need the update now, choose **Install and restart panel** while hosting. Approve the Windows prompt and stay online while setup verifies the release. Only the panel closes and reopens. The same session, recording and browser tabs continue, and your settings stay in place.

**Websites only.** When the server and Windows components match, the panel automatically downloads a small website package. It prepares all three sites before switching them together. The host, recording, tunnel and nginx keep running. New visits use the updated sites immediately. An open tab on a changed site shows a dismissible notice. Finish edits and end private rehearsal before refreshing. A failed check or incomplete download leaves the current sites in place. Open **Updates** to retry.

**Control Panel and websites together.** Harmoni applies the compatible website update first. You can restart the panel whenever you are ready. Declining Windows approval leaves the new websites active and the panel update available for another attempt.

**Missing website files.** Choose **Updates → Check now**. Harmoni checks the active websites separately from the panel. If files are missing from a live website update, or a repair restored older bundled sites, Harmoni can download the matching website package again while hosting. An older website version with identical content needs no download. If the entire protected website folder is missing, stop hosting and run **Maintenance → Repair installation** to recreate it, then check for updates again.

**Any release that changes the host.** Finish the session, wait for recording export and stop Harmoni. Choose **Close panel and install** and approve the Windows prompt. Keep the PC online while setup rechecks the selected release with GitHub. Reopen the panel, check the versions and test the sites. The Control Panel never stops a live session to install an update.

The panel downloads a small release record and the components that changed. A host release installs together with its matching websites and panel. Setup rebuilds the offline repair package locally using verified files from the previous repair archive. Allow space for the temporary unpacked package, backups and the new repair archive.

| Component | How Harmoni applies it |
| --- | --- |
| Server code | Replace the application modules, remove retired modules and test imports with the installed private Python. |
| Site configuration | Keep the configured site addresses, add missing defaults and enable all three localhost routes. Regenerate nginx.conf and check it with nginx. |
| Python packages | Replace the packaged libraries from the verified wheel build and test imports. No online pip install runs at the booth. |
| Python runtime | Update the embedded interpreter independently of the libraries. |
| nginx or cloudflared | Update each tool independently while the dedicated services are stopped. Keep the connector token. |
| FFmpeg | Replace the media tools after shutdown. |
| Control Panel | Install the view, shared theme colours and offline Help while hosting. Restart only the panel. |
| Windows application | Stop Harmoni before changing the controller, installer, settings storage or installer artwork. |

If verification fails, setup keeps the previous version or restores the files it replaced. If panel setup closes unexpectedly, reopen the Control Panel and accept the prompt to restore its previous files. Hosting can continue during panel recovery. For an interrupted host update, follow the repair prompt before hosting. A missing or damaged repair archive requires the full installer.

## Publish a stable release

The Control Panel has its own small ZIP. The panel view, settings and update dialogs, display helpers, `shared/theme.json`, `shared/theme.css` and offline Help belong there. If a palette change also changes the compiled website styles, Harmoni updates both views while hosting. Keep command dispatch, storage, controller logic and update installation in the Windows component. A new view must work with its matching host interface. Changes to that interface belong in the same release as the affected controller code.

The panel fingerprint is independent of the host fingerprint used for website compatibility. For a live panel restart, the updater verifies that only this component changed and the target websites match the active content, including any previous website update. The elevated installer checks the archive against the panel file list and the full set of release fingerprints before replacing files. A booth that skipped a host change still needs to shut down.

To publish a qualified build, run **Windows qualification package** on the tested main commit with a new version such as `v1.2.3` and enable **Publish a stable Windows update from main to GitHub Releases**. The workflow publishes the full installer, website ZIP, release record, nine component ZIPs and their checksums. Publish the complete set so even a booth several versions behind can select only the downloads it needs. The website ZIP filename includes the aggregate host fingerprint. Each component ZIP filename identifies the contents of that component. Keep the version tag unique. Development commits, workflow artifacts, draft releases and prereleases are excluded from update checks.

## Website rollback

The website files live under `ProgramData\GPBB Harmoni\web` in a directory for the installed host version and revision. Previous hashed assets stay available to open tabs. Restarting or repairing the same host keeps the active website version. For a website correction, publish a higher version containing the corrected frontend. For an emergency rollback while stopped, close the Control Panel and move both `a.json` and `b.json` markers out of that host directory if present. This restores the bundled sites. Withdraw the faulty release or publish the fix before reopening the panel to avoid applying it again.
