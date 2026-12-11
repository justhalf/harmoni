# Windows setup

Install from the approved release in a maintenance window. First record the current booth profile and test the rollback described in [Release and migration](releases-and-migration.md).

For a qualification build, open a successful run and download the `.exe` under **Artifacts**. [Windows package workflow](https://github.com/justhalf/harmoni/actions/workflows/windows-package.yml)

1. Sign in to the intended AV profile and double-click **GPBB-Harmoni-Setup-…-win-x64.exe**. The installer unpacks its files and opens setup. If Windows asks for authorization, a maintainer can approve it with their own administrative account. The shortcuts are created for the initiating AV profile, including a redirected Desktop.
2. Check **Start Harmoni** on the Desktop and **Harmoni Control Panel** on the Start menu. Open the latter for stopped setup. **Finish and open Control Panel** also opens the stopped panel.
3. In Cloudflare, make sure two named maintainers have scoped access to the existing GPBB connector or its private vault entry. Confirm **I have set up the accounts** in **Maintenance → Replace Cloudflare tunnel token**. Paste the existing tunnel's connector token. **Saved** confirms local storage. Confirm the three public routes during a run to verify it.
4. In **Maintenance → Set Harmoni access and recordings**, enter the Admin password and Japan Soniox project key. The audience passphrase is filled in automatically. Keep it for the next service or change it here or in **Admin → Client Dashboard**. Both screens use the same saved value. **Check key** opens a short verification stream using synthetic silence. The same controls show and test the intended recording path. **Open recording folder in File Explorer** opens the displayed location.
5. In **Maintenance → Configure audio input**, use the selector to find the intended channel. **Audio test** starts off. Turn it on, speak at the mixer and check **Audio input level** or the meter. With testing on, switch inputs and confirm that stale values clear before new readings arrive. Save the input. Saving with the test off shows **Not tested**.
6. Start the host, validate the three routes separately, then run both private rehearsal sources. Stop again and check the recording and tunnel indicators. Repeat the [KU quick guide](ku-quick-guide.md) on the real booth and a separate cellular phone before the first service.

The example profile defines local Viewer, Admin and Verifier ports 18291, 18292 and 18293. Check the installed profile before using those addresses. Keep credentials, production reports and endpoint identities in the private booth handover.

When restoring the database to a different PC or Windows profile, stop hosting and open **Maintenance → Set Harmoni access and recordings**. If Windows cannot open the saved credentials, enter the Admin password, Soniox project key and a replacement audience passphrase. Choose **Save booth settings** and confirm **Replace audience passphrase**. Announce the replacement so readers can rejoin.
