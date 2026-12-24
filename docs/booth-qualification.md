# Booth qualification worksheet

Use this guide to plan the 09A rehearsal. Use the matching source checkout and verified installer to record evidence. The worksheet never operates the booth. Keep real credentials, profiles and congregation data out of the rehearsal.

## What to exercise

Run the [Control Panel and Admin checks](service-desk-qualification.md) and applicable A–H cases in `tests/qualification/cases.tsv`. Include A03, B01–B03, G01–G11, H04, H08 and H12. Keep the historical RC16 results separate.

Use `tests/qualification/booth-cases.tsv` for the exact steps and expected results.

| Cases | Required conditions and observations |
| --- | --- |
| R01–R04 | Install on clean Windows with a fresh database. Verify startup, real mixer, external phones, both KU flows, custom service, recording faults and safe shutdown. Pre-release upgrades and migration are outside scope. |
| R05–R08 | Verify Viewer reconnect and offline behavior, website updates, repair, removal and inactive settings. For all R cases leave the archive off and Worker absent. Repeat with archive traffic blocked. Capture booth and browser attempts and require zero archive requests. Keep GitHub, the tunnel and Soniox available. |
| T01–T04 | Intercept requests and use synthetic data for all T cases. Fail on any escaped request. Check off, draft, empty, confirmed and pending states. Vary D1 and Worker availability independently. Check local recording safety during outages. |
| T05–T08 | Reconcile partial transfers, lost receipts, repeated commands, panel restarts and interrupted updates. Verify retry limits, invalid credentials and damaged data. |
| T09–T12 | Exercise competing owners, newer online work, multiple dates, accessible paging and starting the server during stopped sync. Use disposable hosts for destructive drills. |

## Record and check evidence

From the candidate source root in PowerShell with Python 3.12, substitute the verified installer path. Confirm the checkout revision matches the installer. Use a fresh private directory outside the checkout.

```powershell
$revision = git rev-parse HEAD
$setup = '../candidate/GPBB-Harmoni-Setup-VERSION-win-x64.exe'
New-Item -ItemType Directory -Path ../booth-evidence
python tests/qualification/booth.py prepare ../booth-evidence/09A.tsv --revision $revision --setup $setup
```

Edit only **Result** through **EvidenceFile** in the UTF-8 tab-separated worksheet. Enter Pass, Fail, Blocked or Pending. Blank means pending. Record observations, tester, date (YYYY-MM-DD), environment, redacted run and operation IDs, owner generation and cutoff. Use `n/a` where inapplicable. Reference a nonempty redacted file by relative path inside the evidence folder. Keep automated proof (A) separate from human observations (H).

```powershell
python tests/qualification/booth.py check ../booth-evidence/09A.tsv --revision $revision --setup $setup
```

Exit 0 means all 34 rows across 20 cases have recorded passes. Exit 1 indicates outstanding results. Exit 2 indicates a worksheet, build or file error. Review the evidence and A–H results before sign-off. Repeat the T cases during 09B with the matched integration before enabling the archive.

[Return to booth setup and sync recovery](booth-archive.md)
