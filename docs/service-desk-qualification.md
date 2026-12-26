# Admin Dashboard qualification

Record the candidate revision, Windows version, browser profile and each observed outcome. These are checks to run on the current build. Use the qualification kit in the candidate checkout at `tests/qualification/README.md`. Run the applicable A–H service-day checks alongside the 09A worksheet. Keep R01–R08 archive-free and T01–T12 isolated with synthetic data and intercepted requests. The RC16 collector and archived results are specific to that older candidate.

The following paths exercise a service from booth setup to private review. Use separate browser contexts for the three roles so that each one has its own credentials.

| Path to exercise | Expected result | Regression coverage |
| --- | --- | --- |
| Start a new booth twice concurrently, then restart next week | Both starts use one booth-specific passphrase. Another booth gets its own. | Backend audience access |
| Rotate the booth passphrase under Audience passphrase in Admin, then restart hosting | The rotated value still admits readers. The old value and revoked reader session are rejected. | Backend audience access, three-role browser check |
| Change the passphrase from Windows settings, then from the dashboard | Both screens read the last saved value, including non-ASCII characters. | Windows helper and backend audience access |
| Interrupt a passphrase save, or lose its HTTP response after it commits | A storage failure rolls back reader revocation. The dashboard rechecks the active value after a lost reply. | Backend audience access, Admin |
| Open More on a narrow screen, then switch between dashboards | Service controls, dashboards and account controls form distinct groups. The public view links are inside the respective dashboards. | Admin, phone Chromium |
| Open Private rehearsal, speak, pause, switch to a file and start rehearsal | The pre-start meter follows the selected source. The rehearsal starts the file at the beginning. The preview creates no captions, recording or attendance. | Private rehearsal API and Admin |
| Change rehearsal sources, leave the desk, or start production from a separately signed-in phone | Previous meter readings clear. Closing the preview releases its resources. Production retains the capture device. | Private rehearsal API and Admin |
| Start and end a private rehearsal or a public service, then open More | Active work has a visible edge and a text indicator. End stays active while captions finish. | Admin and Chromium |
| Choose small, regular and large text in Day and Night appearances | The selected size has a filled background and is announced as pressed. Each label stays centered without a checkmark. | Admin, Viewer and Chromium |
| Scroll back in a long transcript while new words and status polls arrive, resize the window, then choose the live control | Reading position stays put until the operator resumes following. The transcript pane owns the scrollbar. | Admin transcript scroll and Verifier, phone and desktop Chromium |
| Tap the final English passage and open its Indonesian original | The selected original is readable above the bottom controls. An unchanged poll keeps the reading position. | Admin transcript scroll and Viewer |
| Flag the final passage from the Viewer, edit it in Verifier and publish | The queue count goes up, the first field focuses in the chosen flag, and publishing updates the reader and the count. | Three-role browser check |
| Dismiss a flag, change view, return to the queue, then receive another flag | The dismissal message clears. The badge counts outstanding flag cases, including while another view is open. | Verifier and Chromium |
| Replay a sermon passage with a deliberate pause or an unbalanced stereo signal | The matching-rate clip preserves captured samples and both channels through the pause. | Backend passage clips, including the repository sermon |
| Change from mono to stereo at a different sample rate during a passage, or lose a source segment | Available sections preserve pitch and duration. Missing original frames produce a partial clip. | Backend passage clips |
| Pause all audio frames, resume speech, then end a session | The SDK sends an idle keepalive, accepts new PCM and drains the final captions. | Local Soniox WebSocket fixture |
| Stall the provider, then resume it after a backlog | Stale queued audio is discarded from the caption feed, the affected passage records a gap, and healthy local capture continues. | Provider backlog and reconnect tests |
| Run a long stream, reconnect the operator's audio monitor, or attach a stalled browser | Audio queues remain bounded. The monitor resumes at the live edge. A slow peer cannot hold other listeners indefinitely. | Provider backlog, connection manager and Admin monitor |
| End KU1, start KU2, revoke an invitation, or request a private clip as a reader | Service boundaries, attendance, verifier permissions and private clip access still apply. | Service store, runtime and passage clips |
| End each KU early with a reader and verifier present, refresh Admin and resume | Same service, earlier edits and attendance. New words follow a gap marker, drafts stay private, and both audio segments and subtitle timing check out. A stale shutdown cannot stop the resumed service. | Service day, store, recordings and browser tests |

## Run the browser path

Build the production bundles in `admin`, `client` and `verifier` with `npm run build`. In the backend Python environment, install Playwright and its Chromium browser, then run from the repository root.

```sh
python -m pip install playwright==1.56.0
python -m playwright install chromium
python tests/browser/service_desk.py
python tests/browser/admin_tabs.py
```

The first check starts an isolated local service, joins all three roles at phone width and exercises rotation, reader re-entry, flagging and correction. The second uses the built Admin app with simulated HTTP and WebSocket services to check tab priority and recovery. Set `CHROMIUM_PATH` to use an existing Chromium executable.

## Installed Control Panel

Run these checks outside worship using a test installation. Use the booth display scale, Day and Night appearances, Windows high contrast, keyboard and pointer. Check the active step, focus and spoken button descriptions at every transition. Double clicks must produce only one command.

At 200% Windows scaling, start with a **1024 × 560** client area and **Details** closed. Compare setup, all six steps, progress, errors, repair and completion. Check both heights for readable labels and no clipping, overlaps or panel scrolling.

| Exercise | Required result |
| --- | --- |
| Install on a clean PC. Choose **Finish** at **Installation complete**. Open each shortcut twice. | One panel opens with hosting off and **Details** collapsed even before setup is complete. **Continue setup** leads to the remaining checks. |
| In **Set access**, toggle the eye by mouse and keyboard. Switch windows, save, then reopen. | The eye reveals only new input. Switching away or saving masks it. Saving with a blank field retains the existing password. |
| Leave room below the window. Open **Details** and keep it open through status updates and stage changes. Collapse it and repeat. | The window grows down once. The main actions and indicators stay in place. The height stays steady until collapse restores the original height with no blank space for checks. |
| Repeat near the bottom of a small screen and with the window maximized. Reopen the panel. | The panel stays within the desktop work area. **Previous** and **Next** reach any extra checks without scrolling. Reopening starts collapsed. |
| After setup passes, press **Start server** twice quickly. Test with the browser open and closed, then repeat after repair. | One host starts and public Admin opens once when ready. Record the launch time. No live session starts. |
| At step 2, dismiss shutdown, then confirm it. Repeat with a failed stop and with KU1 starting on another device during confirmation. | Dismissal keeps hosting. Only a verified stop returns to step 1, including after reopen. Neither service is completed or skipped. A stale confirmation cannot end KU1. |
| During KU1 and KU2, inspect the header and locked actions. Interrupt a public route with **Details** closed. | The underlined **See public links** sits to the left of the read-only server status at the top right. The lock names the service. Restricted settings explain why they are disabled. Urgent recovery stays visible and the service stays current. |
| End KU1. Try **Keep hosting**, then prepare for KU2. Test a KU1-only run separately. | **Wait for KU2** leaves the current window in front. Admin stays primary on the right. The red shutdown option on the left explains when to use it. Confirming **Skip KU2 and finish** goes straight to shutdown, yields one playable KU1 file and marks KU2 skipped for this run. A concurrent KU2 start and skip cannot both succeed. |
| End KU2 and check **Shut down Harmoni...**. Simulate a failed export in a separate run. | Shutdown becomes primary on the left. Admin is secondary. Recovery appears for unresolved recordings. Require **Safe to shut down the PC**, two playable recordings, closed routes and restored Maintenance actions. |

## Control Panel updates during a test service

1. During a recorded test KU, keep Admin and Viewer open. Note the controller and server process IDs, session ID and versions. With a verified panel-only update ready, check that shutdown is recommended and **Install and restart panel** is enabled. Cancel Windows approval once and verify the previous panel still works. Retry and approve.
2. Verify that one panel reopens at the correct KU step. Only the panel version should advance. Check that the same processes and session continue, both tabs receive new captions without refreshing, and another check does not offer the same update. Play back speech spanning the restart to check for gaps.
3. Repeat with a website update already active. Verify the site versions stay in place. Then update both the websites and panel together. Check that open tabs stay connected and that the panel restart remains available after declining approval and reopening the panel.
4. Try a release that also changes the controller. Installation must wait for shutdown. On a disposable booth, interrupt panel setup during replacement. Reopen the panel, restore its previous files, and verify hosting continued without a controller restart. Check that a host repair still requires shutdown and retains settings.

## Admin tab handover

1. In one profile open Admin A, then B and C across two windows. Use the browser’s **Duplicate tab**, different Admin paths, the panel button, Maintenance and **See public links**. Repeat with parallel launches, recording actual admission order. Only the first tab can use Admin. Check that waiting tabs expose no login or dashboard controls and make no Admin API, token or socket requests.
2. Try switching windows and pressing **Check again**. Refresh A repeatedly using F5, Ctrl+R, Ctrl+Shift+R, the toolbar and a website update. A should reconnect to the same live service without showing a waiting screen. B and C stay inactive. Closing A promotes B, then closing B promotes C. Repeat with B closed first and with all tabs closed before reopening.
3. Measure from browser lock release to the successor showing sign-in or beginning dashboard loading. Target two seconds on a responsive booth, including the short return window. Record network readiness separately. Test a background waiter. Check for stale credentials after sign-out and expiry.
4. On a disposable installation, interrupt a reload, delay HTML and scripts separately, fail a bundle, crash the active renderer during token refresh, restore tabs after restart and test Back, sleep, real tab suspension and network loss. A late tab must never interrupt a successor. Fail on a permanent wait, duplicate owner, replayed command or lost priority during ordinary refresh.
5. Check that a phone, a separate profile and loopback Admin work independently. Fail the public route and then both routes. Verify local recovery and the emergency confirmation respectively. A failed default-browser launch must leave the server on. Check keyboard access, screen-reader announcements and phone instructions. Confirm real KU capture continues through tab handover and a private rehearsal ends when its connection closes.

## Booth acceptance

With the installed Windows package, use the GPBB mixer and the actual Soniox Japan project to rehearse a quiet interval followed by speech. Compare the local monitor and a verifier clip on the intended phone or headphones. Record the input device, sample rate, channel layout, selected playback device and observed delay. The automated fixtures verify the software paths and digital audio. This booth run checks the physical signal chain, operating-system mixer and live network together.
