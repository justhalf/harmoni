[CmdletBinding()]
param([Parameter(Mandatory)][string]$OutputPath, [string]$Version = 'pilot')
$ErrorActionPreference = 'Stop'
$repository = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../../..'))
. (Join-Path $PSScriptRoot 'Web-Package.ps1')
. (Join-Path $PSScriptRoot 'Component-Package.ps1')
$hostHash = Get-HarmoniHostHash -Repository $repository
$versioned = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot 'components.json') | ConvertFrom-Json
if ($Version -notmatch '^[A-Za-z0-9._-]{1,48}$') { throw 'Pass a version that can be used in a Windows filename.' }
if ((python -c 'import platform; print(platform.python_version())') -ne $versioned.python.version) {
    throw "Build using Python $($versioned.python.version) x64."
}
$revision = (& git -C $repository rev-parse HEAD).Trim()
if ($LASTEXITCODE -ne 0 -or $revision -notmatch '^[a-f0-9]{40}$') { throw 'A checked-out Git revision is required.' }
$output = [IO.Path]::GetFullPath($OutputPath)
[void][IO.Directory]::CreateDirectory($output)
$staging = Join-Path ([IO.Path]::GetTempPath()) ('harmoni-build-' + [Guid]::NewGuid().ToString('N'))
$package = Join-Path $staging 'GPBB Harmoni'
$assets = Join-Path $staging 'downloads'
$licenses = Join-Path $package 'licenses'
$tools = Join-Path $package 'tools'
$utf8 = [Text.UTF8Encoding]::new($false)
[void][IO.Directory]::CreateDirectory($assets)
foreach ($folder in @($package, $licenses, $tools)) { [void][IO.Directory]::CreateDirectory($folder) }
function Save-Json([string]$Filename, $Data) {
    [IO.File]::WriteAllText($Filename, ($Data | ConvertTo-Json -Depth 12), $utf8)
}
function Check-Exit([string]$Message) {
    if ($LASTEXITCODE -ne 0) { throw $Message }
}
function Receive-Component([string]$Name, [string]$Filename) {
    $spec = $versioned.$Name
    $destination = Join-Path $assets $Filename
    Invoke-WebRequest -Uri $spec.url -OutFile $destination -UseBasicParsing
    if ((Get-FileHash -LiteralPath $destination -Algorithm SHA256).Hash -ine $spec.sha256) {
        throw "The $Name download does not match the pinned SHA-256."
    }
    return $destination
}
try {
    & powershell.exe -NoProfile -NonInteractive -File (Join-Path $repository 'tests/windows/controller-recovery.ps1')
    Check-Exit 'Windows controller recovery checks failed.'
    & powershell.exe -NoProfile -NonInteractive -File (Join-Path $repository 'tests/windows/controller-shutdown.ps1')
    Check-Exit 'Windows controller shutdown checks failed.'
    & powershell.exe -NoProfile -NonInteractive -File (Join-Path $repository 'tests/windows/panel-priority.ps1')
    Check-Exit 'Windows panel command priority checks failed.'
    foreach ($test in 'booth-guards','booth-journey') {
        & powershell.exe -NoProfile -NonInteractive -STA -File (Join-Path $repository "tests/windows/$test.ps1")
        Check-Exit "Windows $test checks failed."
    }
    & powershell.exe -NoProfile -NonInteractive -File (Join-Path $repository 'tests/windows/setup-readiness.ps1')
    Check-Exit 'Windows booth setup readiness checks failed.'
    & powershell.exe -NoProfile -NonInteractive -STA -File (Join-Path $repository 'tests/windows/booth-settings.ps1')
    Check-Exit 'Windows booth settings checks failed.'
    & powershell.exe -NoProfile -NonInteractive -STA -File (Join-Path $repository 'tests/windows/audio-monitor.ps1')
    Check-Exit 'Windows audio monitor checks failed.'
    & powershell.exe -NoProfile -NonInteractive -File (Join-Path $repository 'tests/windows/runtime-stop.ps1')
    Check-Exit 'Windows runtime shutdown checks failed.'
    & powershell.exe -NoProfile -NonInteractive -File (Join-Path $repository 'tests/windows/installer-services.ps1')
    Check-Exit 'Windows service installation and repair checks failed.'
    & powershell.exe -NoProfile -NonInteractive -STA -File (Join-Path $repository 'tests/windows/installer-wizard.ps1')
    Check-Exit 'Windows setup wizard checks failed.'
    & powershell.exe -NoProfile -NonInteractive -File (Join-Path $repository 'tests/windows/upgrade-controller.ps1')
    Check-Exit 'Windows controller upgrade checks failed.'
    & powershell.exe -NoProfile -NonInteractive -File (Join-Path $repository 'tests/windows/controller-lifetime.ps1')
    Check-Exit 'Windows controller lifetime checks failed.'
    foreach ($test in 'uninstall-engine','uninstall-cleanup','uninstall-view') {
        & powershell.exe -NoProfile -NonInteractive -STA -File (Join-Path $repository "tests/windows/$test.ps1")
        Check-Exit "Windows $test checks failed."
    }
    & powershell.exe -NoProfile -NonInteractive -STA -File (Join-Path $repository 'tests/windows/updates.ps1')
    Check-Exit 'Windows update checks failed.'
    & powershell.exe -NoProfile -NonInteractive -File (Join-Path $repository 'tests/windows/web-package.ps1')
    Check-Exit 'Windows website package checks failed.'
    foreach ($test in 'component-package','component-plan','component-stage','component-apply','panel-update') {
        & powershell.exe -NoProfile -NonInteractive -STA -File (Join-Path $repository "tests/windows/$test.ps1")
        Check-Exit "Windows $test checks failed."
    }
    & powershell.exe -NoProfile -NonInteractive -File (Join-Path $repository 'tests/windows/web-updates.ps1')
    Check-Exit 'Windows live website update checks failed.'
    & powershell.exe -NoProfile -NonInteractive -File (Join-Path $repository 'tests/windows/tunnel-ports.ps1')
    Check-Exit 'Windows tunnel port checks failed.'
    foreach ($path in @('shared', 'deploy', 'audio_samples')) {
        # Web-only shared styles and TypeScript are compiled into the three
        # website bundles. Do not turn their changes into Windows updates.
        if ($path -eq 'shared') {
            $shared = [IO.Directory]::CreateDirectory((Join-Path $package 'shared')).FullName
            foreach ($item in 'brand','theme.css','theme.json') {
                Copy-Item -LiteralPath (Join-Path $repository "shared/$item") -Destination $shared -Recurse
            }
        } else {
            Copy-Item -LiteralPath (Join-Path $repository $path) -Destination $package -Recurse -Exclude '__pycache__','*.pyc','*.pyo'
        }
    }
    $server = Join-Path $package 'server'
    [void][IO.Directory]::CreateDirectory($server)
    Get-ChildItem -LiteralPath (Join-Path $repository 'server') -File -Filter '*.py' |
        Where-Object Name -NotLike 'test_*' | Copy-Item -Destination $server
    Copy-Item -LiteralPath (Join-Path $repository 'server/requirements.txt') -Destination $server
    Copy-Item -LiteralPath (Join-Path $repository 'deploy/windows/launcher/runtime.py') -Destination $server
    Copy-Item -LiteralPath (Join-Path $repository 'LICENSE') -Destination (Join-Path $licenses 'Harmoni-LICENSE.txt')
    Copy-Item -LiteralPath (Join-Path $repository 'deploy/windows/package/THIRD-PARTY.md') -Destination $licenses
    $entry = '@echo off' + [Environment]::NewLine + ('call "%~dp0deploy\windows\installer\Install-Harmoni.cmd" %*')
    [IO.File]::WriteAllText((Join-Path $package 'Install Harmoni.cmd'), $entry, $utf8)

    & node (Join-Path $repository 'shared/build-theme.mjs') --check
    Check-Exit 'Generated theme assets differ from the manifest.'
    $roles = @{ client = 'viewer'; admin = 'admin'; verifier = 'verifier' }
    foreach ($frontend in @('client', 'admin', 'verifier')) {
        Push-Location (Join-Path $repository $frontend)
        try {
            & npm.cmd ci --legacy-peer-deps
            Check-Exit "Unable to install the $frontend frontend dependencies."
            & npm.cmd test
            Check-Exit "The $frontend test suite failed."
            & npm.cmd run build
            Check-Exit "The $frontend production build failed."
            $target = Join-Path $package $frontend
            [void][IO.Directory]::CreateDirectory($target)
            Copy-Item -LiteralPath 'dist' -Destination $target -Recurse
            $tree = Join-Path $target 'dist'
            $entryFile = Join-Path $tree 'index.html'
            $html = [IO.File]::ReadAllText($entryFile)
            $entryMatch = [regex]::Match($html, 'src="(/assets/[A-Za-z0-9._-]+\.js)"')
            if (-not $entryMatch.Success -or -not (Test-Path -LiteralPath (Join-Path $tree $entryMatch.Groups[1].Value.TrimStart('/')))) {
                throw "The $frontend bundle lacks its versioned module asset."
            }
            # Include CSS and other links even when the entry script is unchanged.
            $pageHash = (Get-FileHash -LiteralPath $entryFile -Algorithm SHA256).Hash.ToLowerInvariant()
            if (-not $html.Contains('</head>')) { throw "Missing document head in $frontend." }
            $tag = '<meta name="harmoni-page-hash" content="' + $pageHash + '">'
            [IO.File]::WriteAllText($entryFile, $html.Replace('</head>', $tag + '</head>'), $utf8)
            Save-Json (Join-Path $tree 'harmoni-build.json') @{
                page_hash = $pageHash
                role = $roles[$frontend]; version = $Version; revision = $revision; asset = $entryMatch.Groups[1].Value
            }
        } finally { Pop-Location }
    }

    $nativeRuntime = Join-Path $package 'runtime'
    Expand-Archive -LiteralPath (Receive-Component 'python' 'python.zip') -DestinationPath $nativeRuntime
    $wheelhouse = Join-Path $staging 'wheels'
    $requirements = Join-Path $PSScriptRoot 'requirements-win-x64.txt'
    python -m pip download --only-binary=:all: --dest $wheelhouse -r $requirements
    Check-Exit 'Unable to download the pinned Windows runtime dependencies.'
    $libraries = Join-Path $staging 'libraries'
    python -m pip install --no-index --find-links $wheelhouse --only-binary=:all: --no-compile --target $libraries -r $requirements
    Check-Exit 'Unable to install the verified wheelhouse into the private runtime.'
    # pip's CLI wrappers refer to the build machine's interpreter. Harmoni
    # imports the libraries with its own interpreter and needs no wrappers.
    $sitePackages = [IO.Directory]::CreateDirectory((Join-Path $nativeRuntime 'site-packages')).FullName
    Get-ChildItem -LiteralPath $libraries -Force -Exclude bin, Scripts | Copy-Item -Destination $sitePackages -Recurse -Force
    $pth = @('python313.zip', '.', 'site-packages', '../server', 'import site') -join "`r`n"
    [IO.File]::WriteAllText((Join-Path $nativeRuntime 'python313._pth'), $pth, $utf8)
    $wheels = @(Get-ChildItem -LiteralPath $wheelhouse -File | Sort-Object Name | ForEach-Object {
        [ordered]@{ file = $_.Name; sha256 = (Get-FileHash -LiteralPath $_.FullName).Hash.ToLowerInvariant() }
    })
    Save-Json (Join-Path $package 'wheel-manifest.json') ([ordered]@{ platform = 'win-x64'; wheels = $wheels })
    $env:ADMIN_PASSWORD = 'windows-package-smoke'
    $env:HARMONI_AUDIENCE_PASSPHRASE = 'windows-package-audience'
    $env:HARMONI_JWT_SECRET = 'windows-package-signing-secret-test-only'
    $env:HARMONI_DATA_DIR = Join-Path $staging 'test-runtime'
    try {
        & (Join-Path $nativeRuntime 'python.exe') -B -c 'import main, pyaudio, numpy, soxr, soniox, qrcode, PIL'
        Check-Exit 'The private interpreter cannot import the installed runtime.'
    } finally {
        Remove-Item Env:\ADMIN_PASSWORD -ErrorAction SilentlyContinue
        Remove-Item Env:\HARMONI_AUDIENCE_PASSPHRASE -ErrorAction SilentlyContinue
        Remove-Item Env:\HARMONI_JWT_SECRET -ErrorAction SilentlyContinue
        Remove-Item Env:\HARMONI_DATA_DIR -ErrorAction SilentlyContinue
    }

    Expand-Archive -LiteralPath (Receive-Component 'nginx' 'nginx.zip') -DestinationPath $assets
    $nginxSource = Join-Path $assets ("nginx-" + $versioned.nginx.version)
    $nginx = Join-Path $package 'nginx'
    [void][IO.Directory]::CreateDirectory($nginx)
    Copy-Item -LiteralPath (Join-Path $nginxSource 'nginx.exe') -Destination $nginx
    Copy-Item -LiteralPath (Join-Path $nginxSource 'conf/mime.types') -Destination $nginx
    & powershell.exe -NoProfile -NonInteractive -File (Join-Path $repository 'tests/windows/web-switch.ps1') -NginxDirectory $nginx
    Check-Exit 'Windows live website switch checks failed.'
    Copy-Item -LiteralPath (Join-Path $nginxSource 'docs') -Destination (Join-Path $licenses 'nginx') -Recurse
    foreach ($binary in @(@('cloudflared', 'cloudflared.exe'), @('winsw', 'WinSW.exe'))) {
        $name, $filename = $binary
        Copy-Item -LiteralPath (Receive-Component $name $filename) -Destination $tools
        Invoke-WebRequest -Uri $versioned.$name.notice -OutFile (Join-Path $licenses "$name-LICENSE.txt") -UseBasicParsing
    }
    Expand-Archive -LiteralPath (Receive-Component 'ffmpeg' 'ffmpeg.zip') -DestinationPath $assets
    $ffmpeg = Join-Path $assets ("ffmpeg-" + $versioned.ffmpeg.version + '-essentials_build')
    foreach ($binary in @('ffmpeg.exe', 'ffprobe.exe')) {
        Copy-Item -LiteralPath (Join-Path $ffmpeg "bin/$binary") -Destination $tools
    }
    Copy-Item -LiteralPath (Join-Path $ffmpeg 'LICENSE') -Destination (Join-Path $licenses 'FFmpeg-LICENSE.txt')

    $testEnv = Join-Path $staging 'test-env'
    python -m venv $testEnv
    Check-Exit 'Unable to create the isolated backend test environment.'
    $testPython = Join-Path $testEnv 'Scripts/python.exe'
    $originalPath = $env:PATH
    Push-Location (Join-Path $repository 'server')
    try {
        $env:PATH = $tools + [IO.Path]::PathSeparator + $originalPath
        & $testPython -m pip install --find-links $wheelhouse -r $requirements -r requirements.txt
        Check-Exit 'Unable to install the backend test dependencies.'
        & $testPython -m pip check
        Check-Exit 'Backend dependencies are inconsistent.'
        & $testPython -m pytest -q tests
        Check-Exit 'The booth or archive backend test suite failed.'
        & $testPython -m unittest discover -s (Join-Path $repository 'tests/qualification') -p test_booth.py
        Check-Exit 'Booth evidence checks failed.'
    } finally {
        $env:PATH = $originalPath
        Pop-Location
    }

    python (Join-Path $PSScriptRoot 'build_help.py') $repository (Join-Path $package 'help')
    Check-Exit 'The offline booth Help could not be generated.'
    $config = Join-Path $staging 'test-nginx'
    [void][IO.Directory]::CreateDirectory((Join-Path $config 'state'))
    & (Join-Path $repository 'deploy/windows/nginx/Render-Config.ps1') -InstallRoot $package -RuntimeRoot $config -SiteProfile (Join-Path $repository 'deploy/windows/site-profile.example.json')
    # On Windows even nginx -t binds the listeners. Use free loopback ports
    # in the syntax check only. tunnel-ports.ps1 checks the exact production
    # listeners and host maps, and setup validates them on the booth PC.
    $rendered = [IO.File]::ReadAllText((Join-Path $config 'nginx.conf'))
    $checkConfig = Join-Path $config 'nginx-check.conf'
    $reservations = [Collections.Generic.List[Net.Sockets.Socket]]::new()
    try {
        $listen = '(?m)^([ \t]*listen (127\.0\.0\.1|\[::1\]):)\d+(?=;\r?$)'
        $isolated = [regex]::Replace($rendered, $listen, {
            param($line)
            $address = [Net.IPAddress]::Parse($line.Groups[2].Value.Trim('[', ']'))
            $socket = [Net.Sockets.Socket]::new($address.AddressFamily, 'Stream', 'Tcp')
            $reservations.Add($socket)
            $socket.Bind([Net.IPEndPoint]::new($address, 0))
            $line.Groups[1].Value + $socket.LocalEndPoint.Port
        })
        if ($reservations.Count -ne 12 -or [regex]::Matches($rendered, '(?m)^\s*listen\b').Count -ne $reservations.Count) {
            throw 'Expected four loopback listeners for each of the three sites.'
        }
        [IO.File]::WriteAllText($checkConfig, $isolated, $utf8)
    } finally {
        foreach ($socket in $reservations) { $socket.Dispose() }
    }
    & (Join-Path $nginx 'nginx.exe') -p "$nginx/" -t -q -c $checkConfig -e (Join-Path $config 'state/error.log')
    Check-Exit 'The rendered Windows nginx configuration did not validate.'

    $compiler = Join-Path $env:WINDIR 'Microsoft.NET/Framework64/v4.0.30319/csc.exe'
    $icon = Join-Path $package 'shared/brand/assets/harmoni.ico'
    $mark = Join-Path $package 'shared/brand/assets/harmoni-app-512.png'
    $guiCompilerArguments = @(
        '/nologo', '/target:winexe', '/platform:x64', '/optimize+', '/warnaserror+'
        '/reference:System.Windows.Forms.dll', "/win32icon:$icon"
    )
    $panelLauncher = Join-Path $package 'deploy/windows/launcher/Open-Harmoni.exe'
    $removalLauncher = Join-Path $PSScriptRoot 'RemovalLauncher.cs'
    & $compiler @guiCompilerArguments "/out:$panelLauncher" (Join-Path $PSScriptRoot 'ControlPanelLauncher.cs') $removalLauncher
    Check-Exit 'The Windows Control Panel launcher could not be compiled.'

    if ((Get-HarmoniHostHash -Repository $repository) -cne $hostHash) {
        throw 'Host inputs changed during the build. Rebuild from a consistent source tree.'
    }
    # Derive compatibility from the actual packaged build, including
    # transitive wheels. The release version and revision are metadata.
    $files = @(Get-ChildItem -LiteralPath $package -Recurse -File -Force | ForEach-Object {
        @{
            path = $_.FullName.Substring($package.Length + 1).Replace('\', '/')
            sha256 = (Get-FileHash -LiteralPath $_.FullName).Hash.ToLowerInvariant()
        }
    })
    $parts = Get-HarmoniPartHashes $files
    $hostHash = Get-HarmoniPartsHostHash $parts
    $webBuild = @{}
    foreach ($frontend in 'client','admin','verifier') {
        $webBuild[$frontend] = [IO.File]::ReadAllText((Join-Path $package "$frontend/dist/harmoni-build.json"))
    }
    $manifest = Join-Path $package 'release.json'
    Save-Json $manifest @{
        version = $Version
        revision = $revision
        host_hash = $hostHash
        parts = $parts
        web_hash = Get-HarmoniWebHash $files
        web_build = $webBuild
        components = $versioned
        qualification = 'candidate'
    }
    $files += @{ path = 'release.json'; sha256 = (Get-FileHash -LiteralPath $manifest).Hash.ToLowerInvariant() }
    Save-Json (Join-Path $package 'checksums.json') @{ algorithm = 'SHA256'; files = $files }
    $zip = Join-Path $staging 'package.zip'
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [IO.Compression.ZipFile]::CreateFromDirectory($package, $zip)
    $setupName = "GPBB-Harmoni-Setup-$Version-win-x64.exe"
    $launcher = Join-Path $staging $setupName
    $setupCompilerArguments = @(
        '/reference:System.Drawing.dll'
        '/reference:System.IO.Compression.dll', '/reference:System.IO.Compression.FileSystem.dll'
        "/out:$launcher", "/resource:$zip,HarmoniPackage", "/resource:$icon,HarmoniIcon"
        "/resource:$mark,HarmoniMark"
        (Join-Path $PSScriptRoot '../launcher/DisplayForm.cs')
        (Join-Path $PSScriptRoot 'SetupLauncher.cs')
        $removalLauncher
    )
    & $compiler @guiCompilerArguments @setupCompilerArguments
    Check-Exit 'The Windows setup executable could not be compiled.'
    $setupLog = Join-Path $staging 'setup-verification.log'
    $check = Start-Process -FilePath $launcher -ArgumentList '-VerifyPackage' -WindowStyle Hidden -RedirectStandardError $setupLog -Wait -PassThru
    if ($check.ExitCode -ne 0) {
        $details = [string](Get-Content -Raw -LiteralPath $setupLog)
        throw "Windows setup verification failed (exit $($check.ExitCode)). $($details.Trim())"
    }
    $setup = Join-Path $output $setupName
    Copy-Item -LiteralPath $launcher -Destination $setup -Force
    Write-HarmoniAssetHash $setup
    $web = New-HarmoniWebPackage -Package $package -OutputPath $output -Version $Version -HostHash $hostHash
    Write-HarmoniAssetHash $web
    New-HarmoniComponentPackages -Package $package -OutputPath $output -Version $Version -Files $files
    Write-Output $web
    Write-Output $setup
} finally {
    Remove-Item -LiteralPath $staging -Recurse -Force
}
