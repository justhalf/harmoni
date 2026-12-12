# Windows setup

Install from the approved release in a maintenance window. First record the current booth profile and test the rollback described in [Release and migration](releases-and-migration.md).

For a qualification build, open a successful run and download the `.exe` under **Artifacts**. [Windows package workflow](https://github.com/justhalf/harmoni/actions/workflows/windows-package.yml)

## Install for the AV account

1. Sign in to the intended AV profile and double-click **GPBB-Harmoni-Setup-…-win-x64.exe**. Choose **Install GPBB Harmoni**. A maintainer can authorize the requested Windows changes with a separate administrative account. Setup checks the files, copies the components, configures the services and verifies both shortcut targets and launch options.
2. If a step fails, correct the reported problem and choose **Retry**. After an interruption, run the verified installer again. Keep the same AV profile.
3. Check the shortcut paths on the finish screen. **Start Harmoni** is on the AV Desktop, including a redirected Desktop. **Harmoni Control Panel** is on the AV Start menu. Choose **Finish and open Control Panel** to continue with hosting stopped, or **Finish later** to resume from the Start menu.

## Finish booth setup

Choose **Continue setup** in the stopped Control Panel. The checklist shows which choices and checks were saved. You can reopen this guide from **Help → Windows setup**.

1. In Cloudflare, make sure two named maintainers have scoped access to the existing GPBB connector or its private vault entry. Choose **Configure tunnel**, confirm **I have set up the accounts** and paste the existing tunnel's connector token. A saved token still needs a public route check while hosting.
2. Choose **Set access**. Enter the Admin password and Japan Soniox project key. Keep the automatically filled audience passphrase or change it here or in **Admin → Client Dashboard**. Both screens use the same saved value. Choose **Check key** to open a short verification stream using synthetic silence. Changing the key clears the result.
3. Select the recording folder. **Save booth settings** tests write access. Use **Open folder** to check the saved location in File Explorer.
4. Choose **Choose input** and select the intended mixer. **Audio test** starts off. Turn it on and speak into the mixer. Confirm **Signal detected** and a moving **Audio input level**. After switching inputs, check that the old signal clears. If two inputs look identical, choose another host input. **Save this audio input** stores the choice and the most recent test result. **No signal** means the selected input was silent. Saving an input before setting up access is also supported.
5. After saving access, choose **Test locally**. Check the results for Viewer, Admin and Verifier. When run from the stopped panel this test leaves the public connector closed.
6. Start the host, validate the three public routes separately and run both private rehearsal sources. Stop again and check the recording and tunnel indicators. Repeat the [KU quick guide](ku-quick-guide.md) on the real booth and a separate cellular phone before the first service.

The example profile defines local Viewer, Admin and Verifier ports 18291, 18292 and 18293. Check the installed profile before using those addresses. Keep credentials, production reports and endpoint identities in the private booth handover.

When restoring the database to a different PC or Windows profile, stop hosting and open **Maintenance → Set Harmoni access and recordings**. If Windows cannot open the saved credentials, enter the Admin password, Soniox project key and a replacement audience passphrase. Choose **Save booth settings** and confirm **Replace audience passphrase**. Announce the replacement so readers can rejoin.
