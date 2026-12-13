# Admin Dashboard qualification

For the full RC16 service day, use the [three-role qualification kit](../tests/qualification/README.md).
It links the automated evidence to the installed booth checks and the unassisted rehearsal.

The following paths exercise a service from booth setup to private review. Use separate browser contexts for the three roles so that each one has its own credentials.

| Path to exercise | Expected result | Regression coverage |
| --- | --- | --- |
| Start a new booth twice concurrently, then restart next week | Both starts use one booth-specific passphrase. Another booth gets its own. | Backend audience access |
| Upgrade a booth with a configured passphrase, rotate it in Admin under Audience passphrase, restart with the old configuration | The rotated value still admits readers. The old value and revoked reader session are rejected. | Backend audience access, three-role browser check |
| Change the passphrase from Windows settings, then from the dashboard | Both screens read the last saved value, including non-ASCII characters. | Windows helper and backend audience access |
| Interrupt a passphrase save, or lose its HTTP response after it commits | A storage failure rolls back reader revocation. The dashboard rechecks the active value after a lost reply. | Backend audience access, Admin |
| Open More on a narrow screen, then switch between dashboards | Service controls, dashboards and account controls form distinct groups. The public view links are inside the respective dashboards. | Admin, phone Chromium |
| Open Private rehearsal, speak, pause, switch to a file and start rehearsal | The pre-start meter follows the selected source. The rehearsal starts the file at the beginning. The preview creates no captions, recording or attendance. | Private rehearsal API and Admin |
| Change rehearsal sources, leave the desk, or start production from a second dashboard | Previous meter readings clear. Closing the preview releases its resources. Production retains the capture device. | Private rehearsal API and Admin |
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
| End KU1, start KU2, revoke an invitation, or request an archived clip as a reader | Service boundaries, attendance, verifier permissions and private clip access still apply. | Service store, runtime and hosted archive |

## Run the browser path

Build the production bundles in `admin`, `client` and `verifier` with `npm run build`. In the backend Python environment, install Playwright and its Chromium browser, then run from the repository root.

```sh
python -m pip install playwright
python -m playwright install chromium
python tests/browser/service_desk.py
```

The check starts an isolated local service, joins all three roles at phone width and exercises rotation, reader re-entry, flagging and correction. It uses generated fixture passages. Set `CHROMIUM_PATH` to use an existing Chromium executable.

## Booth acceptance

With the installed Windows package, use the GPBB mixer and the actual Soniox Japan project to rehearse a quiet interval followed by speech. Compare the local monitor and a verifier clip on the intended phone or headphones. Record the input device, sample rate, channel layout, selected playback device and observed delay. The automated fixtures verify the software paths and digital audio. This booth run checks the physical signal chain, operating-system mixer and live network together.
