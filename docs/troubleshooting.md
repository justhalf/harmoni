# Troubleshooting

| What you see | First action | Recovery evidence |
| --- | --- | --- |
| A startup or shutdown step takes longer than usual, or the controller does not reply | Select **Retry** in the amber notice. It checks the controller while work continues or asks for fresh status after a lost reply. It never repeats the start or stop command. If the problem persists, keep the PC on and choose **Help → Report a problem**. | The current step advances or the panel confirms the outcome. Before turning off the PC, wait for **Safe to shut down** for this run. |
| **Shutdown needs attention** after a connector or nginx delay | Keep the PC on. Once fresh host status is available, choose **Continue recovery**. Harmoni rechecks the same run and its recordings. If the message persists or the host is interrupted, use **Help → Report a problem**. | Wait for **Safe to shut down** for this run. Saved recordings and stopped Windows services alone cannot confirm shutdown. |
| Host cannot start | Open **Show component status**. Ask the maintainer to identify any existing port owner. | All three local routes identify the same run and bundle. Unrelated processes still run. |
| Input level is flat or unavailable | Ask someone to speak, then check the intended input and channel in Admin. Check the saved connector and permissions if unavailable. | The expected channel moves when speech returns. |
| Translation is reconnecting | Keep the current service running. Check component status and a separate Viewer phone. | The same service resumes with earlier text still present. |
| Live captions lag or show **Caption gap** | Check the input level in Admin and compare live captions on a separate Viewer phone. Note the service and time for the maintainer if the gap repeats. | New captions catch up. Play the corresponding local recording to recover speech that was skipped in live captioning. |
| One public route fails | Select **Public links → Test public links**. If Admin is affected, choose **Open local Admin Dashboard** from the booth and sign in. | The local dashboard shows the same active service and recording. An Access prompt still requires verification. |
| Local tests pass but public sites show **origin unavailable (502)** | Open **Maintenance → Public links and tunnel settings**. Check that each Cloudflare service uses the displayed HTTP destination. For existing localhost routes, see [Windows setup](windows-setup.md) before changing ports. | After starting Harmoni, **Public links → Test public links** reports all three sites ready. |
| Both Admin routes fail during a live service | Keep running while rechecking the routes. If the named live service must end, review the explicit emergency action in the Control Panel. | The interrupted service, capture outcome and pending day closure stay separate. |
| Recording is pending or cannot be verified | Keep the booth PC on. Check space, drive and permissions. Use **Retry recording export** if the controller offers it. | The matching recording is playable and the panel confirms local safety. |
| A verifier clip is unavailable | Continue checking the passage in text. Flag uncertain wording for a later check. | The same private passage stays available for review. |
| Hosted transcript is pending | Retain the service and transfer reference. Ask the maintainer to check the separate text and access receipts. | The usual Viewer address can resolve the same service on a separate phone after booth shutdown. |

The live provider receives a keepalive when no audio frames arrive for five seconds. Silent PCM already keeps the stream active. Harmoni skips queued frames that exceed its live latency budget and marks the next affected passage. The recording is written before the provider buffer, so those frames remain available in a healthy local recording. [Soniox connection keepalive](https://docs.soniox.com/stt/rt/connection-keepalive)

### Report a problem without booth internet

Open **Help → Report a problem**. Read the summary and keep its short ID. Scan the QR with a phone, then choose the maintainer's existing WhatsApp chat, review the message and press Send. Use **Copy message** or photograph the short summary if the scan is unavailable. Save the report when you need a booth copy.

Sample message: “GPBB Harmoni support report 6a7b892d0f. Host interrupted. Please check with the booth operator.” Keep audio, transcript text and credentials out of the report.
