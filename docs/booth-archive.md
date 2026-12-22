# Update the booth first

The booth serves live captions, verification and recordings through the existing tunnel. **Leave the online archive off.** Keep the current Viewer address, QR code and audience passphrase. The Windows update requires no new hostname, Worker route, D1 database or archive credentials.

## Existing installation

1. Record the installed versions in **Help → About Harmoni**. Use a [qualified host release](releases-and-migration.md) that supports your installed version. A pull request package is for testing only.
2. Finish the service, check the local recordings and shut down Harmoni. Keep the previous installer and a protected backup of the site profile, operator settings, service database, pending work, receipts and recordings.
3. For a supported release, use **Updates → Check now**. When the host download is ready, choose **Close panel and install**. Use the same AV Windows account. Website or panel updates alone cannot add this support.
4. Reopen the Control Panel. Check the versions, recording folder, audio input and tunnel destinations. Choose **Maintenance → Test locally** and verify all three sites.
5. Choose **Start server** and check **See public links → Test public links**. On cellular data check the existing Viewer and Verifier links. Test the mixer in private rehearsal. Verify shutdown and a second start outside service time.

**Upgrading a test installation.** Earlier test builds that require ReportLab during their update check need the full verified setup EXE once in step 3. Run it over the existing installation while stopped. It removes unmodified obsolete program files when it can verify them against the previous repair package. Keep the original database intact. Old queued transfers stay local and are never imported into D1. Reopen existing browser tabs to load the matching sites.

Stop here. With the archive off, no archive prompts or sync controls appear. Earlier services stay local. Starting, ending and reconnecting to KU2 use the booth directly. New visits need the booth online.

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

Use the [booth qualification worksheet](../tests/qualification/README.md). Run R01–R08 with archive traffic blocked and no Worker, including an in-place update, repair, both KU flows, a named service, a real mixer, recordings and a restart. Run T01–T12 with isolated fixtures and repeat against the matched online integration before activation. Keep the actual booth unchanged during qualification.
