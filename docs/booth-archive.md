# Prepare a clean booth

**Keep the online archive off for this pilot.** The booth serves live captions and verification through the existing tunnel and records locally. No new hostname, Worker route, D1 database or archive credentials are required.

## First installation

1. Use a clean Windows installation and a fresh Harmoni database. In-place upgrades and data migration from PR #3 or other pre-release builds are unsupported. Save any earlier recordings and history separately. Setup cannot be relied on to remove obsolete files.
2. Follow [Windows setup](windows-setup.md) with the AV account. Use a verified candidate package for rehearsal only. Record the versions in **Help → About Harmoni**.
3. Configure the existing tunnel to keep the Viewer address and QR code. Avoid running two connectors for the same booth. A new booth generates a new audience passphrase. To reuse a familiar code, set it under **Maintenance → Audience passphrase** while hosting is stopped.
4. Check the input and recording folder. Run **Test locally** for all three sites, then **Start server** and **See public links → Test public links**. Check Viewer and Verifier on cellular data and the mixer in private rehearsal.
5. Verify shutdown and a second start outside service time. Use [repair and future updates](releases-and-migration.md) for this installation.

Stop here. With the archive off, no archive prompts or sync controls appear. Services stay local. Starting, ending and reconnecting to KU2 use the booth directly. New visits need the booth online.

## After a later archive rollout

Commission the [private D1 intake](../cloudflare/README.md) separately. Only use a matched, qualified Worker and Viewer. While stopped, open **Maintenance → Set up online archive**, check the Viewer address, enter the account ID, database UUID and dedicated D1 token, then import the three keys. Choose **Check connection** and **Save draft**. The saved draft stays inactive until you choose **Enable online archive**. Only newly started services are enrolled. **Disable online archive** stops future transfers and retains local work.

If D1 is unavailable at shutdown, follow the local recording and shutdown checks as usual. Later, open the Control Panel and leave the server off. Reopening reads saved information locally. Check the service date, scope and Singapore time beside **Sync archive**.

Open **Details** to see each service and the day handoff in the archive strip. Use the arrows to browse dates with unfinished work, oldest first. **Sync archive** covers all outstanding work across those dates.

| Status | What to do |
| --- | --- |
| Nothing to sync | No enrolled work awaits transfer. |
| Synced | D1 confirmed the current records and any required day handoff. No action is needed. |
| Pending or Partly synced | When D1 is available, choose **Sync archive** once. |
| Confirmation pending | Choose **Sync archive** to check the receipt before sending missing work. |
| Checking or Syncing | Wait for the result. **Start server** remains available if the next service needs to start. |
| Needs attention | Check Details and the saved settings. Preserve the local database and receipts for the maintainer. |

**Last synced** refers to the previous confirmation while work is pending. Sync uses D1 directly and leaves the microphone, server and connector stopped. A Worker outage alone requires no retry. D1 confirmation does not publish a transcript, send mail or prove that a page is reachable.

## Release checks

Use the [booth qualification worksheet](../tests/qualification/README.md). Run R01–R08 with archive traffic blocked and no Worker, including a clean installation, repair, uninstall, both KU flows, a named service, a real mixer, recordings and a restart. Run T01–T12 with isolated fixtures and repeat against the matched online integration before activation. Keep the actual booth unchanged during qualification.
