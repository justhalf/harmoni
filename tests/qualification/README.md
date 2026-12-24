# 09A booth qualification

Use the worksheet definitions from the same revision as the installer. Keep previous runs with their original definitions. Use [booth-cases.tsv](booth-cases.tsv) for a fresh run on the candidate. Keep all production credentials and profiles out of the rehearsal. The worksheet tracks evidence only. It does not run the installer or contact the booth.

1. Repeat the [Control Panel and Admin checks](../../docs/service-desk-qualification.md) and applicable [A–H cases](cases.tsv), including A03, B01–B03, G01–G14, H04, H08 and H12. Keep these results separate from RC16.
2. Run **R01–R08** with archive off and the Worker absent. Repeat with archive traffic blocked. Capture attempted requests in both booth and browsers, including failed calls. Require zero archive attempts. Retain GitHub, the normal tunnel and Soniox. For R01, verify a clean Windows installation with a fresh database. Record pre-release upgrades and migration as out of scope in Observed. Check repair and uninstall on the new installation. Rehearse with the real mixer, recordings and cellular phones. Include KU1 only, both KUs, a custom service and restart.
3. Run **T01–T12** with intercepted requests and synthetic data only. Fail the test if a request escapes the fixture. Vary D1 and Worker availability independently. Include every sync status in the panel display matrix, a panel restart, recording errors and local shutdown. Keep destructive recovery drills on disposable Windows hosts.

The 09A worksheet instructions use Python 3.12. For the Windows application build, follow the [developer setup](../../README.md#developer-setup) with Python 3.13. Run these commands from the candidate source root in PowerShell. Verify the installer against the trusted release record first. Use the matching build commit and replace the example installer path.

```powershell
$revision = git rev-parse HEAD
$setup = '../candidate/GPBB-Harmoni-Setup-VERSION-win-x64.exe'
New-Item -ItemType Directory -Path ../booth-evidence
python tests/qualification/booth.py prepare ../booth-evidence/09A.tsv --revision $revision --setup $setup
```

In the private UTF-8 tab-separated worksheet, edit only the columns from `Result` through `EvidenceFile`. Supply actual observations, tester, date (YYYY-MM-DD), environment, redacted run and operation IDs, owner generation and cutoff. Use `n/a` for inapplicable metadata. Reference a nonempty, redacted screenshot or log by relative path inside the evidence directory. Never include tokens, passphrases or service content.

Use `Pass`, `Fail`, `Blocked` or `Pending`. Blank results are pending. Each A row needs automated proof. Each H row needs separate human observations. Verify all 34 rows against the same build.

```powershell
python tests/qualification/booth.py check ../booth-evidence/09A.tsv --revision $revision --setup $setup
```

Exit 0 means all 20 cases have recorded passes. Exit 1 means outstanding results. Exit 2 means an invalid worksheet, build mismatch or file error. Review the evidence and the separate PR #3 checks before sign-off. For the A–H checklist, A means automated evidence, H means human observation and A+H requires both. Check real port contention (A05), shortcut activation (B04) and cancellation of the actual skip dialog (G12) on the installed candidate as well as in fixtures. Repeat T01–T12 separately during 09B before enabling the archive.

## Current test mappings

[checks.tsv](checks.tsv) maps each application JUnit identity to related A–H scenarios in [cases.tsv](cases.tsv). [booth-checks.tsv](booth-checks.tsv) adds the relevant R and T cases from [booth-cases.tsv](booth-cases.tsv) for the subset supporting 09A. Keep those IDs separate because the service-day report accepts only A–H. For example, H08 concerns the local shutdown decision, while T03 exercises the D1 outage during that decision. A related check can cover just one part of a scenario. It cannot supply an installed result or human observation.

To verify a change, collect pytest JUnit XML from the repository root with `python -m pytest server/tests --junitxml=server.xml`. In each app run `npm test -- --reporter=junit --outputFile=results.xml`. Keep these local results out of commits. Compare each suite and exact `classname / name` pair with the map in both directions. Preserve parameter values, punctuation and spaces. Reject duplicates, obsolete entries and unknown scenario IDs. At this revision the application suites comprise 211 server, 68 Admin, 38 Viewer and 38 Verifier checks.

The five tests in `test_booth.py` check the worksheet itself separately. They verify pending status and overwrite protection, distinct human evidence, build identity, complete unique rows and nonempty evidence files. Run them with `python -m unittest discover -s tests/qualification -p test_booth.py`. Use the matching RC16 checkout for historical reporting.

# RC16 booth qualification

For a current build, follow the [Control Panel and Admin checks](../../docs/service-desk-qualification.md) and use [cases.tsv](cases.tsv) for a fresh rehearsal. The worksheet includes the current manual startup and tab handover steps. The collector, probe and historical findings below are pinned to RC16. To reproduce that run, use the matching checkout and its original worksheet.

This is the acceptance kit for the Windows RC16 candidate based on `09dfaed9433ca54b2211ec50974deff757f6dfad`. It exercises the AV operator, audience and verifier through setup, startup, KU1, KU2, closure and recovery. Keep Verifier on the live bilingual transcript while reports arrive. Archive operation, post-service publishing and email delivery are outside acceptance. Accurate unavailable states are required.

## Collect isolated evidence

Use a clean Windows test checkout with the same application sources and this test kit. Keep any real booth profile, secrets and local .env files out of it. The collector reads the default installed manifest, runs the candidate setup with its verification-only switch, then uses independent fixtures. It does not install, enroll, start or stop the installed booth. Use a test machine for the Windows scripts. They launch transient local processes and exercise disposable data.

1. Activate the project Conda environment. Use Python 3.12 with the server requirements, pytest, pytest-asyncio, Playwright 1.56 and qrcode 8.2, plus FFmpeg on PATH. Install Playwright Chromium or point `CHROMIUM_PATH` at local Chrome. Use Windows PowerShell 5.1 with desktop components and a working user profile for DPAPI.
2. Run `npm ci` in admin, client and verifier for Vitest. If using a separate dependency checkout, use the same source revision and pass its root to `--ui-root`.
3. Collect the locally built RC16 setup, the versioned web and nginx ZIPs and their SHA-256 sidecars under a sibling directory named candidate. Check their hashes against the trusted release record. Use a new workspace with empty dist directories. Avoid rebuilding the websites for this check.
4. In PowerShell from the project root, prepare and run the following. The collector refuses changed packaged pages, extra files, wrong roles, a different installer digest, optimized Python or reused output directories.

```powershell
$ErrorActionPreference = 'Stop'
$web = Get-Item ../candidate/GPBB-Harmoni-Web-0.1.0-rc.16-*.zip
$proxy = Get-Item ../candidate/GPBB-Harmoni-Part-nginx-0.1.0-rc.16-*.zip
$setup = Get-Item ../candidate/GPBB-Harmoni-Setup-0.1.0-rc.16-win-x64.exe
foreach ($asset in $web,$proxy,$setup) {
    $expected = ((Get-Content -Raw -LiteralPath ($asset.FullName + '.sha256')) -split '\s+')[0]
    if ((Get-FileHash -LiteralPath $asset.FullName).Hash -ne $expected) { throw 'Checksum mismatch' }
}
Expand-Archive -LiteralPath $proxy.FullName -DestinationPath ../proxy16
Expand-Archive -LiteralPath $web.FullName -DestinationPath ../sites16
Copy-Item ../sites16/admin admin/dist -Recurse
Copy-Item ../sites16/viewer client/dist -Recurse
Copy-Item ../sites16/verifier verifier/dist -Recurse
python tests/qualification/run.py --setup $setup.FullName --web $web.FullName --nginx ../proxy16/nginx --out ../run16
$testExit = $LASTEXITCODE
python tests/qualification/report.py ../run16 ../report16
if ($LASTEXITCODE -ne 0 -or $testExit -ne 0) { throw 'Review the run before sign-off' }
```

A nonzero suite exit is meaningful. The collector continues independent suites, capturing per-process logs, JUnit files, screenshots and runs.json. Report generation remains available after a completed run with failures. Do not publish raw logs, application directories or credentials. Review screenshots before distribution. Tests use nonproduction identities and mask access fields.

## Check the installed candidate separately

After an operator has installed RC16 and started the test host, run `python tests/qualification/probe.py` on that PC. Use `--root` for a nondefault installation. With a different or missing version or revision the probe exits 2 before making requests. It checks the role and revision from each site's build metadata over localhost and loopback. Add `--public` followed by the three approved test HTTPS origins in Viewer, Admin, Verifier order. No login, cookies or redirects are used. A blocked access challenge needs investigation using an authorized browser. A successful probe does not verify external cellular access, a full login or speech.

Use the installed checklist and rehearse on real devices. Avoid failure injection on an operating booth. Treat a fresh safe-shutdown result, both recordings and one complete uninterrupted KU1-to-KU2 run as required evidence. Use separate runs for KU1-only, a custom service and disruptive recovery. Preserve before-and-after references and participant counts.

## Interpret the evidence

- `cases.tsv` records task, acceptance criteria, primary cue and related suites for A01–H12. A means automated, H requires a person, A+H requires both. A supporting test may check only a component. Real occupied ports, shortcut activation and cancelling the actual skip dialog remain installed checks.
- `checks.tsv` maps each JUnit identity to related scenarios. Keep it synchronized when tests change. A related unit check never signs off the human task. The report also maps each browser journey and Windows script. Use `Coverage.csv` to trace an individual check.
- `service_desk.py` covers sign-in, layout, contrast samples, passphrase rotation, re-entry and a live correction. `service_day.py` covers standby, duplicate tabs, day progression, fresh and returning readers, restricted access, skip and custom closure. It drives Admin actions and the local closure API using synthetic capture and speech.
- `live_review.py` checks independent reviewers, draft focus, conflict resolution, playback, undo, lost responses, reconnect and shutdown. The explicit H03, H04 and H12 checks run after the other steps. `reader_resize.py` checks live following versus accidental scrollback. Both scripts return a failing exit status on reproduced defects.
- `role_screens.py` checks 17 states at 1366 × 768, 900 × 720, 390 × 844 and 844 × 390 in both themes. The recoverable recording response is injected. `booth-journey.ps1` exercises panel controls and request progress with fixture replies at both widths in both themes. `booth-guards.ps1` isolates port checks and duplicate launch handling. These are simulated conditions.
- `findings.tsv` holds editorial observations specific to this RC16 candidate. The additional Viewer diagnostic repeated 20 cycles per condition. The shorter automated test checks both directions once per condition. Refresh findings and the editorial overview when evaluating a different candidate. For exact PNG differences pass `--baseline ../older-run/screens` to report.py. Timestamps and test data can change pixels, so review changed, missing and new images manually.
- Open `Harmoni-RC16.html` locally. It includes the original run and all images. The Rehearsal tab gives unassisted prompts. Use Screens for timed first impressions. Record one observation per participant and attempt. Export CSV at the end of every sitting. Browser storage for local files varies by browser and location. Observations are separate from the fixed run snapshot. Use the blank CSV if storage is unavailable.

## Acceptance

Assess each role before, during and after KU. Record current-state recognition within 3 seconds, next action within 5 and recovery within 10. Count participants and attempts. Require at least 90% of routine attempts unaided, all critical operations unaided, and zero accidental broadcasts or terminations. Every reader must recognize English first, every verifier must notice a flag without losing live context, and every AV operator must recognize safe shutdown. Verify keyboard access, visible focus, touch reach, zoom, scaling, contrast, overflow, disabled controls, readability and intentional scrollback on real devices.

Keep release on hold for any incomplete P0, unresolved critical defect, wrong transition, duplicate command, access leak, recording uncertainty or unclear hosted limitation. Resolve or document each lower-priority risk with a workaround and retest. Never infer a human success from automation.
