# Windows setup

Start on a clean Windows installation with a fresh Harmoni database. [Prepare the booth](booth-archive.md) before reusing the tunnel. This pilot does not support in-place upgrades or data migration from earlier test builds. Leave the online archive off.

Sign in to the Windows account the AV team will use. Have the GPBB Cloudflare connector token, Soniox project key and mixer ready. The installer includes nginx and cloudflared.

## Install Harmoni

1. For rehearsal, get the x64 installer and its matching SHA-256 checksum from the candidate’s [Windows workflow](https://github.com/justhalf/harmoni/actions/workflows/windows-package.yml). Use [Windows releases](https://github.com/justhalf/harmoni/releases) for a qualified stable build. Verify the checksum, then double-click **GPBB-Harmoni-Setup-…-win-x64.exe**.
2. Choose **Next**. Check the Windows account and keep the suggested folder or browse to a dedicated, empty local folder. Choose **Next → Install**. A maintainer can approve the Windows prompt.
3. At **Installation complete**, leave **Open the Harmoni Control Panel when I finish** selected and choose **Finish**.

To return later, open **Start Harmoni** on the desktop or **Harmoni Control Panel** in the Start menu. Both open the same window. Hosting stays off until you choose **Start server**.

## Finish booth setup

Choose **Continue setup** in the Control Panel. You can resume any unfinished check later.

1. **Configure tunnel**. Select the existing GPBB tunnel in [Cloudflare Tunnels](https://dash.cloudflare.com/?to=/:account/tunnels). Confirm **I have set up the accounts** once the maintainers have access. Paste only the connector token and choose **Save connector token**.
2. **Set access**. Enter the Admin Dashboard password. The eye shows only what you type. Switching windows or saving hides it again. On later visits, leave the field blank to keep the saved password. Enter the Soniox project key for the selected region. Japan is the default. Choose **Check key**, wait for **Real-time access verified**, then choose **Save access**.
3. **Choose folder**. Select where to keep recordings. **Save folder** checks that Harmoni can write there.
4. **Choose input**. Scroll through **KU audio input** and select the mixer. The test starts off. Choose **Start audio test**, ask someone to speak and look for a moving level and **Signal detected**. The meter follows your selection if you switch inputs. Choose **Save this audio input**.
5. **Test locally**. Wait for **Local check passed**. This checks Viewer, Admin and Verifier with the public tunnel closed.

## Check the public sites

Choose **Start server**. Sign in when Admin opens in the default browser. In the Control Panel, choose **See public links → Test public links** beside the server status. Before the first service, follow the [KU quick guide](ku-quick-guide.md) to rehearse and check the Viewer on a phone using cellular data.

## If a check fails

- **Installation folder**. Choose **Retry** and select an empty folder. If setup was interrupted, retry from the same Windows account. For missing files, see [repair and recovery](releases-and-migration.md).
- **Connector token**. Confirm that two named maintainers have access to the connector or its private vault entry. On a private screen, use **Show token** to check the pasted value. The public site test confirms the connection.
- **Soniox key**. If the project uses another region, choose **Region → + Setup region...**, select or paste the official server URL and choose **Use region**. Enter the matching key and check again. The test uses synthetic silence.
- **Audio**. For **No signal**, check the mixer and channel. Close other audio apps if the input is busy. Reconnect a missing device and choose **Refresh devices**.
- **Local sites**. Open **Diagnostics → Show component status** to identify the failed site. Retry with **Maintenance → Test locally**.
- **Public Admin**. Use **Open local Admin Dashboard** to control the same session from the booth. See [Troubleshooting](troubleshooting.md) for connection checks.

## Tunnel settings for maintainers

**Maintenance → Public links and tunnel settings** shows each public hostname and its HTTP destination. Use the copy icon beside the public URL, localhost address or dedicated loopback address. For a new tunnel, copy the HTTP origin and keep the public hostname. The example Viewer, Admin and Verifier origins use `127.0.0.1` ports 18191, 18192 and 18193 respectively. Harmoni also listens on `localhost` for Viewer (80), Admin (8080) and Verifier (8090) over IPv4 and IPv6. Setup configures both sets of addresses automatically and leaves your Cloudflare tunnel settings unchanged. If setup reports an occupied port, have the maintainer check which program owns it before retrying. Setup can replace manual edits to nginx.conf during an update.

The [example profile](../deploy/windows/site-profile.example.json) defines local Viewer, Admin and Verifier ports 18291, 18292 and 18293. Check the installed profile before using those addresses. Maintainers can set `cloudflare_account_id` to the 32-character account ID to open that account's Tunnels page directly. Leave it empty to choose an account in Cloudflare. Keep credentials and production reports in the private booth handover.

## Audience access and recovery

Harmoni creates an audience passphrase for a new booth. This entry code deters casual visitors and crawlers. The code stays with the service database across restarts and Windows profiles. To view or change it while hosting is stopped, open **Maintenance → Audience passphrase**. While hosting, use **Admin → Audience passphrase → Change passphrase**. Changing the code signs readers out, so announce the new code. When restoring the database to a different PC or profile, use **Maintenance → Set access** to restore private credentials.

## Uninstall Harmoni

These steps apply to fresh installations with a **GPBB Harmoni** entry in **Installed apps**. Earlier test builds such as Build 27 lack this recovery wizard.

1. Sign in to the booth’s Windows account. Stop hosting, finish recording exports and resolve any recovery prompts. If the wizard reports unsent archive changes you need, cancel and sync them before removing Harmoni.
2. Choose **Maintenance → Uninstall Harmoni** in the Control Panel. This closes the panel. Alternatively, close it yourself and choose **Windows Settings → Apps → Installed apps → GPBB Harmoni → Uninstall**, or open Setup and choose **Uninstall Harmoni**.
3. Review the listed folders. **Keep recordings here** leaves recordings in the current and remembered earlier folders. The default is `%ProgramData%\GPBB Harmoni\operator\recordings`. To move the recordings, select **Move recordings and history to** and browse to a separate empty folder outside Harmoni and all recording folders.
4. Choose **Uninstall** and approve the Windows prompt. Windows may also request approval when you first open the wizard. A different administrator can approve both prompts. If the prompt names Windows PowerShell, check **Show more details** for the Harmoni removal script under `Program Files\GPBB Harmoni Recovery`. The wizard checks recordings and shortcuts on your signed-in desktop. Harmoni verifies the export and any copies before removing originals. If a local database exists, it saves service history and transcripts in `Harmoni history.json` in the current recording folder or the move destination.
5. On the final screen, select a location and choose **Open folder** or **Copy path**. Removal clears the local database, settings and saved credentials. Cloudflare and Soniox accounts stay unchanged. In each browser used at the booth, open its site data settings and clear the Harmoni Admin, Viewer and Verifier addresses.

If removal stops, choose **View details**. You can resume an incomplete removal from **Installed apps**. See [removal outcomes and recovery](releases-and-migration.md).
