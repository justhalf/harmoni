# Troubleshooting

Choose **Details** to expand the panel and see recent checks. Use **Previous** and **Next** for extra results. Choose **Details** again to restore the previous height. Urgent faults and recovery actions stay visible either way.

| What you see | First action | Recovery evidence |
| --- | --- | --- |
| The shortcut opens the panel and the server is off | Finish any pending setup, then choose **Start server**. | Admin opens when ready. Captions start only after **Start session**. |
| A startup or shutdown step takes longer than usual, or the controller does not reply | Select **Retry** in the amber notice. It checks the original command. If the problem persists, keep the PC on and choose **Help → Report a problem**. | A verified stop before KU1 returns to **Server off** at step 1. After a service, wait for **Safe to shut down the PC** for this run. |
| **Shutdown needs attention** after a connector or nginx delay | Keep the PC on. Once fresh host status is available, choose **Continue recovery**. Harmoni rechecks the same run and its recordings. If the message persists or the host is interrupted, use **Help → Report a problem**. | The panel confirms shutdown. Saved recordings and stopped Windows services alone cannot confirm shutdown. |
| Shutdown is locked or the service changed during confirmation | Check the current service in Admin. End it there only when it finishes. If status is stale, wait for a fresh reading. | The panel shows the current service or the next step after it ends. |
| A Maintenance command is locked | Read the reason in the menu. Leave the server running during KU. Schedule changes to booth setup, access, recording location, input, tunnel credentials or installation for a safe stop. | After the verified stop, authorised operators can change settings. Public links, Admin and the recordings folder remain accessible when available. |
| Host cannot start | Open **Show component status**. Ask the maintainer to identify any existing port owner. | All three local routes identify the same run and bundle. Unrelated processes still run. |
| Input level is flat or unavailable | Ask someone to speak, then check the intended input and channel in Admin. Check the saved connector and permissions if unavailable. | The expected channel moves when speech returns. |
| Translation is reconnecting | Keep the current service running. Check component status and a separate Viewer phone. | The same service resumes with earlier text still present. |
| KU1 or KU2 ended too soon | Keep hosting. Check the mixer and choose **Resume KU1** or **Resume KU2** in Admin beside **Session ended**. | The same transcript continues with a gap marker. Check every recording segment at shutdown. See the [KU quick guide](ku-quick-guide.md). |
| Live captions lag or show **Caption gap** | Check the input level in Admin and compare live captions on a separate Viewer phone. Note the service and time for the maintainer if the gap repeats. | New captions catch up. Play the corresponding local recording to recover speech that was skipped in live captioning. |
| One public route fails | Select **See public links → Test public links**. If Admin is affected, choose **Open local Admin Dashboard** from the booth and sign in. | The local dashboard shows the same active service and recording. An Access prompt still requires verification. |
| Local tests pass but public sites show **origin unavailable (502)** | Open **Maintenance → Public links and tunnel settings**. Check that each Cloudflare service uses the displayed HTTP destination. For existing localhost routes, see [Windows setup](windows-setup.md) before changing ports. | After starting Harmoni, **See public links → Test public links** reports all three sites ready. |
| Both Admin routes fail during a live service | Keep running while rechecking the routes. If the live service must end, choose **Review emergency stop...** from the failure notice. Verify the service name before confirming. | The interrupted service, capture outcome and pending day closure stay separate. |
| Recording is pending or cannot be verified | Keep the booth PC on. Check space, drive and permissions. Use **Retry recording export** if the controller offers it. | The matching recording is playable and the panel confirms local safety. |
| A verifier clip is unavailable | Continue checking the passage in text. Flag uncertain wording for a later check. | The same private passage stays available for review. |
| Archive sync is pending after shutdown | Check the service name and date. When D1 is available, use [Sync archive](booth-archive.md) with the server off. | **Synced** confirms the private backup. Public access still requires hosting. |

The live provider receives a keepalive when no audio frames arrive for five seconds. Silent PCM already keeps the stream active. Harmoni skips queued frames that exceed its live latency budget and marks the next affected passage. The recording is written before the provider buffer, so those frames remain available in a healthy local recording. [Soniox connection keepalive](https://docs.soniox.com/stt/rt/connection-keepalive)

## Admin tabs and windows

- If you see **Admin Dashboard is already open**, look for the first Admin tab in your other windows and close the waiting tab. If needed, open **Can’t find the other tab?** and choose **Check again** to check for changes while keeping your place. Switching windows preserves the active tab. A refresh can lose priority if storage is unavailable or the reload exceeds the [return window](control-panel-integration.md).
- If the original tab stops responding, close it in the browser. The next waiting tab opens automatically after a short pause. Confirm the service name and sign in if prompted. A live session continues. Closing or refreshing a private rehearsal ends it.
- If you see **Tab checks are limited**, keep just one Admin tab open. Ask a maintainer to check the booth browser settings before the next service.
- If Admin did not open, choose **Go to Admin Dashboard**. If the public test passes, check the default browser and try the address in **See public links**. If the app fails to load, restore connectivity and choose **Reload Admin**. For a public outage, use the local Admin link on the booth.

## Report a problem without booth internet

1. Open **Help → Report a problem**. Review **Message for maintainer** and keep its short ID. Use **Save report** after adding a local note. **Diagnostics → Open saved reports** opens the booth copies. Technical details and the local note stay on the PC.
2. Scan the QR code with a phone using cellular data. Choose the maintainer’s existing WhatsApp chat, review the short message and tap **Send**. If the scan fails, use **Copy message** or photograph just the preview.

Example excerpt from a fictional report

> GPBB Harmoni - KU1 - 13 Dec 2026 08:47 SGT - 6a7b892d. The public connector could not start.

Keep audio, transcript text and credentials out of the report.
