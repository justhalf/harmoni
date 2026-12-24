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
    # Run each suite in a fresh Windows PowerShell session, including the WinForms fixtures.
    foreach ($test in @(
        'controller-recovery','controller-shutdown','panel-priority','booth-guards','booth-journey',
        'setup-readiness','booth-settings','audio-monitor','runtime-stop','installer-services',
        'installer-wizard','upgrade-controller','controller-lifetime','uninstall-engine',
        'uninstall-cleanup','uninstall-view','updates','web-package','component-package',
        'component-plan','component-stage','component-apply','panel-update','web-updates','tunnel-ports'
    )) {
        & powershell.exe -NoProfile -NonInteractive -STA -File (Join-Path $repository "tests/windows/$test.ps1")
        Check-Exit "Windows $test checks failed."
    }
    # Stage only the Windows files used by setup, the panel, Help and recovery.
    # DisplayForm.cs is loaded by PowerShell at runtime. The launcher sources
    # and build scripts stay on the build machine.
    $windows = Join-Path $package 'deploy/windows'
    foreach ($folder in 'installer','launcher','nginx') {
        $target = [IO.Directory]::CreateDirectory((Join-Path $windows $folder)).FullName
        Get-ChildItem -LiteralPath (Join-Path $repository "deploy/windows/$folder") -File -Filter '*.ps1' |
            Copy-Item -Destination $target
    }
    foreach ($path in 'deploy/windows/launcher/DisplayForm.cs','deploy/windows/launcher/audio_setup.py',
        'deploy/windows/site-profile.example.json','shared/theme.css','shared/theme.json',
        'shared/brand/assets/harmoni.ico','shared/brand/assets/harmoni-lockup-night.png',
        'shared/brand/assets/harmoni-lockup-night.svg','audio_samples/Khotbah Pdt. Martus.wav') {
        $target = Join-Path $package $path
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($target))
        Copy-Item -LiteralPath (Join-Path $repository $path) -Destination $target
    }
    $server = Join-Path $package 'server'
    [void][IO.Directory]::CreateDirectory($server)
    Get-ChildItem -LiteralPath (Join-Path $repository 'server') -File -Filter '*.py' |
        Where-Object Name -NotLike 'test_*' | Copy-Item -Destination $server
    Copy-Item -LiteralPath (Join-Path $repository 'deploy/windows/launcher/runtime.py') -Destination $server
    Copy-Item -LiteralPath (Join-Path $repository 'LICENSE') -Destination (Join-Path $licenses 'Harmoni-LICENSE.txt')
    Copy-Item -LiteralPath (Join-Path $repository 'deploy/windows/package/THIRD-PARTY.md') -Destination $licenses

    & node (Join-Path $repository 'shared/build-theme.mjs') --check
    Check-Exit 'Generated theme assets differ from the manifest.'
    $roles = @{ client = 'viewer'; admin = 'admin'; verifier = 'verifier' }
    foreach ($frontend in @('client', 'admin', 'verifier')) {
        Push-Location (Join-Path $repository $frontend)
        try {
            & npm.cmd ci
            Check-Exit "Unable to install the $frontend frontend dependencies."
            & npm.cmd run lint
            Check-Exit "The $frontend lint checks failed."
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
    Copy-HarmoniRuntimeLibraries $libraries (Join-Path $nativeRuntime 'site-packages')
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
        $python = Join-Path $nativeRuntime 'python.exe'
        & $python -I -B -c 'import main, pyaudio, numpy, soxr, soniox, qrcode, png'
        Check-Exit 'The private interpreter cannot import the installed runtime.'
        $qr = Join-Path $staging 'report.png'
        @{ message = 'Harmoni test & report'; file = $qr } | ConvertTo-Json -Compress |
            & $python -I -B (Join-Path $windows 'launcher/audio_setup.py') qr
        Check-Exit 'The packaged support QR code could not be generated.'
        Add-Type -AssemblyName System.Drawing
        $image = [Drawing.Image]::FromFile($qr)
        try {
            if ($image.Width -ne $image.Height -or $image.RawFormat.Guid -ne [Drawing.Imaging.ImageFormat]::Png.Guid) {
                throw 'The support QR code must be a square PNG.'
            }
        } finally { $image.Dispose() }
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
    $nginxLicenses = [IO.Directory]::CreateDirectory((Join-Path $licenses 'nginx')).FullName
    Get-ChildItem -LiteralPath (Join-Path $nginxSource 'docs') -File -Filter '*LICEN?E*' |
        Copy-Item -Destination $nginxLicenses
    foreach ($binary in @(@('cloudflared', 'cloudflared.exe'), @('winsw', 'WinSW.exe'))) {
        $name, $filename = $binary
        Copy-Item -LiteralPath (Receive-Component $name $filename) -Destination $tools
        Invoke-WebRequest -Uri $versioned.$name.notice -OutFile (Join-Path $licenses "$name-LICENSE.txt") -UseBasicParsing
    }
    Expand-Archive -LiteralPath (Receive-Component 'ffmpeg' 'ffmpeg.zip') -DestinationPath $assets
    $ffmpeg = Join-Path $assets ("ffmpeg-" + $versioned.ffmpeg.version + '-essentials_build')
    Copy-Item -LiteralPath (Join-Path $ffmpeg 'bin/ffmpeg.exe') -Destination $tools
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
    $mark = Join-Path $repository 'shared/brand/assets/harmoni-app-512.png'
    $guiCompilerArguments = @(
        '/nologo', '/target:winexe', '/platform:x64', '/optimize+', '/warnaserror+'
        '/reference:System.Windows.Forms.dll'
    )
    $panelLauncher = Join-Path $package 'deploy/windows/launcher/Open-Harmoni.exe'
    $removalLauncher = Join-Path $PSScriptRoot 'RemovalLauncher.cs'
    $panelSources = @((Join-Path $PSScriptRoot 'ControlPanelLauncher.cs'), $removalLauncher)
    & $compiler @guiCompilerArguments "/win32icon:$icon" "/out:$panelLauncher" @panelSources
    Check-Exit 'The Windows Control Panel launcher could not be compiled.'
    # csc assigns a new module ID on each build. Fingerprint stable inputs
    # for the updater without shipping compiler sources or build paths.
    $inputs = $guiCompilerArguments + (Get-FileHash -LiteralPath $panelSources -Algorithm SHA256).Hash
    [IO.File]::WriteAllText([IO.Path]::ChangeExtension($panelLauncher,'inputs'), (Get-HarmoniManifestHash $inputs), $utf8)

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
    & $compiler @guiCompilerArguments "/win32icon:$icon" @setupCompilerArguments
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
