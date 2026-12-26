<h1 align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="shared/brand/assets/harmoni-lockup-night.png">
    <img src="shared/brand/assets/harmoni-lockup-day.png" width="284" alt="GPBB Harmoni">
  </picture>
</h1>

<p align="center">
  <strong>Follow the sermon on your phone.</strong><br>
  GPBB Harmoni turns spoken Indonesian into live English captions during worship.
</p>

<p align="center">
  <a href=".github/images/viewer-mobile.png"><img src=".github/images/viewer-mobile.png" width="288" alt="Mobile Viewer in Day mode showing the three points on giving in large English text"></a>
  &nbsp;
  <a href=".github/images/viewer-bilingual.png"><img src=".github/images/viewer-bilingual.png" width="288" alt="Mobile Viewer in Night mode showing the English translation above the original Indonesian"></a>
</p>

<p align="center">
  <a href="docs/audience-and-verifier.md">Viewer guide</a> ·
  <a href="docs/ku-quick-guide.md">Hosting KU</a> ·
  <a href="docs/windows-setup.md">Windows setup</a> ·
  <a href="docs/troubleshooting.md">Troubleshooting</a>
</p>

## Mobile Viewer

Open the Viewer link announced at GPBB and enter the audience passphrase. The latest English captions appear automatically in your browser.

- **Read in both languages.** Tap a passage to see the Indonesian, or turn on **Original** to keep both languages on screen.
- **Listen with headphones.** Turn on **Listen** to hear new English captions read aloud by your device. Choose a voice, reading size and appearance in **Settings**.
- **Reread at your own pace.** Scroll back while new captions arrive. Choose **Jump to live** when you are ready to follow along again.
- **Report a passage privately.** Tap the passage, select its flag and choose the language you want a verifier to check.

> “Yang kedua, memberi berarti mempercayakan hidup kita kepada Tuhan.”
>
> “Second, giving means entrusting our lives to God.”

The screenshots use excerpts from [Pdt. Martus’s sermon on giving](audio_samples/Khotbah%20Pdt.%20Martus.wav). The example above begins at 0:25. The English translations were prepared for this demonstration.

## Admin Dashboard on desktop

The AV operator can rehearse privately with the mixer or a recording before starting KU1. During the service, the dashboard shows both languages side by side, the input level, recording status and listener count. The operator can also invite verifiers and share the audience passphrase.

Use one Admin tab per site in each browser profile. A prompt refresh normally keeps it in control when Web Locks and storage are available. If you close it, the next waiting tab opens automatically. Other devices can still sign in independently.

![Desktop Admin Dashboard with the sermon recording selected, bilingual captions, an audio meter and the audience passphrase masked](.github/images/admin-desktop.png)

[Run a service](docs/ku-quick-guide.md) · [Check the dashboard before a service](docs/service-desk-qualification.md)

## Verifier workspace

An invited verifier can replay the Indonesian audio for a passage, review a reader’s flag and edit either language. Here the verifier is considering “give **from** a joyful heart” for *memberi dari hati yang bersukacita*. The draft stays private until the verifier publishes it. Readers then see the correction in place.

![Verifier comparing the English draft with the published translation alongside the Indonesian transcript](.github/images/verifier-desktop.png)

[Accept an invitation and review a passage](docs/audience-and-verifier.md#assigned-verifier)

## Windows Control Panel

The desktop shortcut opens the Control Panel. Choose **Start server** to host the three websites. Admin opens in the default browser when ready. Start captions there with **Start session**.

Between services, leave the server running and choose **Go to Admin Dashboard** to prepare for KU2. If KU1 is the only service, choose **Shut down Harmoni... → Skip KU2 and finish**. After the last service, wait for **Safe to shut down the PC** before turning off the computer.

![Windows Control Panel between services with Go to Admin Dashboard highlighted and the KU1 recording status visible](.github/images/control-panel.png)

[Startup](.github/images/control-panel-starting.png) · [KU1 in night mode](.github/images/control-panel-night.png) · [KU2](.github/images/control-panel-ku2.png) · [KU2 with Details open](.github/images/control-panel-details.png)

Panel previews use simulated service data. Fonts and window styling vary by system.

### Install on a Windows booth PC

Use a clean Windows installation and a fresh Harmoni database. This pilot does not support upgrading or migrating data from PR #3 or earlier test builds. Leave the online archive off.

1. For rehearsal, use the x64 installer and matching SHA-256 checksum from the candidate’s [Windows package workflow artifacts](https://github.com/justhalf/harmoni/actions/workflows/windows-package.yml). For a qualified stable release, use [Windows releases](https://github.com/justhalf/harmoni/releases).
2. Sign in to the booth’s AV account, verify the checksum and run the installer. At **Installation complete**, choose **Finish** to open the Control Panel.
3. Choose **Continue setup**. Configure the Cloudflare tunnel, Admin password, Soniox project key and region, recording folder and mixer input.
4. Run **Test locally**, then **Start server** and **See public links → Test public links**. Rehearse with a phone on a separate network before the first service.

[Windows setup](docs/windows-setup.md) · [Clean installation and archive policy](docs/booth-archive.md) · [Maintainer runbook](docs/maintainer-runbook.md) · [Releases and updates](docs/releases-and-migration.md)

## Architecture

```mermaid
flowchart LR
    Audio["Mixer or recording"] --> Booth["FastAPI on the booth PC"]
    Booth <-->|Audio and captions| Soniox["Soniox"]
    Booth --> Store["SQLite, audio and subtitles"]
    Booth <-->|HTTP and WebSockets| Proxy["nginx"]
    Proxy <--> Tunnel["Cloudflare Tunnel"]
    Tunnel <--> Apps["Viewer, Admin and Verifier"]
    Booth -.-> D1["Optional private D1 backups"]
```

The Windows controller manages the local server, nginx and the tunnel. Each React app has its own address. When a reader reconnects, the server can replay missed passages and corrections for that service. The booth saves the recording and timed subtitles locally.

The booth works with the online archive off. Once hosting stops, new visits cannot load the transcript. The optional D1 connection stores private backups. Public access after shutdown, post-service editing and PDF delivery are planned for a later release.

[Live service protocol](docs/live-service-protocol.md) · [Control Panel integration](docs/control-panel-integration.md) · [Private D1 intake](cloudflare/README.md)

## Developer setup

For a Windows checkout, use 64-bit Python 3.13, Node.js 24 with npm, and FFmpeg on `PATH`. The [Windows build](.github/workflows/windows-package.yml) uses Python 3.13.12. Run these PowerShell commands from the repository root.

### Install dependencies and run the tests

```powershell
python -m venv .venv
.\.venv\Scripts\Activate.ps1

Push-Location server
python -m pip install -r ../deploy/windows/package/requirements-win-x64.txt -r requirements.txt
python -m pytest -q tests
Pop-Location

foreach ($app in 'client', 'admin', 'verifier') {
    npm.cmd --prefix $app ci
    npm.cmd --prefix $app run lint
    npm.cmd --prefix $app test
    npm.cmd --prefix $app run build
}
```

[Viewer](client/), [Admin](admin/) and [Verifier](verifier/) each have a Vite project. For UI development, run `npm.cmd --prefix client run dev` or substitute another app directory. The apps expect API and WebSocket routes on the same origin.

### Exercise all three roles locally

After building all three apps, run the browser check in the same Python environment. It starts a temporary booth, signs in to each role, flags a passage and publishes a correction. It uses test data and requires neither a mixer nor a Soniox key.

```powershell
python -m pip install playwright==1.56.0
python -m playwright install chromium
python tests/browser/service_desk.py
python tests/browser/admin_tabs.py
```

The second check runs the built Admin app against test responses in Chromium to exercise tab priority, refresh and handover.

See the [browser tests](tests/browser/), [Windows checks](tests/windows/) and [booth qualification guide](tests/qualification/README.md) for additional scenarios.

## License

GPBB Harmoni is licensed under the [GNU General Public License, version 3](LICENSE). The Windows package also includes [third-party components](deploy/windows/package/THIRD-PARTY.md).
