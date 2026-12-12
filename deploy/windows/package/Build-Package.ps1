[CmdletBinding()]
param([Parameter(Mandatory)][string]$OutputPath, [string]$Version = 'pilot')
$ErrorActionPreference = 'Stop'
$repository = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../../..'))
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
    & powershell.exe -NoProfile -NonInteractive -File (Join-Path $repository 'tests/windows/panel-priority.ps1')
    Check-Exit 'Windows panel command priority checks failed.'
    & powershell.exe -NoProfile -NonInteractive -File (Join-Path $repository 'tests/windows/setup-readiness.ps1')
    Check-Exit 'Windows booth setup readiness checks failed.'
    foreach ($path in @('shared', 'deploy', 'audio_samples')) {
        Copy-Item -LiteralPath (Join-Path $repository $path) -Destination $package -Recurse
    }
    $server = Join-Path $package 'server'
    [void][IO.Directory]::CreateDirectory($server)
    Get-ChildItem -LiteralPath (Join-Path $repository 'server') -File -Filter '*.py' |
        Where-Object Name -NotLike 'test_*' | Copy-Item -Destination $server
    foreach ($file in @('requirements.txt', 'hosted_requirements.txt')) {
        Copy-Item -LiteralPath (Join-Path $repository "server/$file") -Destination $server
    }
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
            $html = Get-Content -Raw -LiteralPath (Join-Path $tree 'index.html')
            $entryMatch = [regex]::Match($html, 'src="(/assets/[A-Za-z0-9._-]+\.js)"')
            if (-not $entryMatch.Success -or -not (Test-Path -LiteralPath (Join-Path $tree $entryMatch.Groups[1].Value.TrimStart('/')))) {
                throw "The $frontend bundle lacks its versioned module asset."
            }
            Save-Json (Join-Path $tree 'harmoni-build.json') @{
                role = $roles[$frontend]; revision = $revision; asset = $entryMatch.Groups[1].Value
            }
        } finally { Pop-Location }
    }

    $nativeRuntime = Join-Path $package 'runtime'
    Expand-Archive -LiteralPath (Receive-Component 'python' 'python.zip') -DestinationPath $nativeRuntime
    $wheelhouse = Join-Path $staging 'wheels'
    $requirements = Join-Path $PSScriptRoot 'requirements-win-x64.txt'
    python -m pip download --only-binary=:all: --dest $wheelhouse -r $requirements
    Check-Exit 'Unable to download the pinned Windows runtime dependencies.'
    python -m pip install --no-index --find-links $wheelhouse --only-binary=:all: --target (Join-Path $nativeRuntime 'site-packages') -r $requirements
    Check-Exit 'Unable to install the verified wheelhouse into the private runtime.'
    $pth = @('python313.zip', '.', 'site-packages', '../server', 'import site') -join "`r`n"
    [IO.File]::WriteAllText((Join-Path $nativeRuntime 'python313._pth'), $pth, $utf8)
    $wheels = @(Get-ChildItem -LiteralPath $wheelhouse -File | ForEach-Object {
        @{ file = $_.Name; sha256 = (Get-FileHash -LiteralPath $_.FullName).Hash.ToLowerInvariant() }
    })
    Save-Json (Join-Path $package 'wheel-manifest.json') @{ platform = 'win-x64'; wheels = $wheels }
    $env:ADMIN_PASSWORD = 'windows-package-smoke'
    $env:HARMONI_AUDIENCE_PASSPHRASE = 'windows-package-audience'
    $env:HARMONI_JWT_SECRET = 'windows-package-signing-secret-test-only'
    $env:HARMONI_DATA_DIR = Join-Path $staging 'test-runtime'
    try {
        & (Join-Path $nativeRuntime 'python.exe') -B -c 'import main, pyaudio, numpy, soxr, soniox, qrcode, PIL, reportlab'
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
    } finally {
        $env:PATH = $originalPath
        Pop-Location
    }

    python (Join-Path $PSScriptRoot 'build_help.py') $repository (Join-Path $package 'help')
    Check-Exit 'The offline booth Help could not be generated.'
    $config = Join-Path $staging 'test-nginx'
    [void][IO.Directory]::CreateDirectory((Join-Path $config 'state'))
    & (Join-Path $repository 'deploy/windows/nginx/Render-Config.ps1') -InstallRoot $package -RuntimeRoot $config -SiteProfile (Join-Path $repository 'deploy/windows/site-profile.example.json')
    & (Join-Path $nginx 'nginx.exe') -p "$nginx/" -t -q -c (Join-Path $config 'nginx.conf') -e (Join-Path $config 'state/error.log')
    Check-Exit 'The rendered Windows nginx configuration did not validate.'

    $compiler = Join-Path $env:WINDIR 'Microsoft.NET/Framework64/v4.0.30319/csc.exe'
    $icon = Join-Path $package 'shared/brand/assets/harmoni.ico'
    $guiCompilerArguments = @(
        '/nologo', '/target:winexe', '/platform:x64', '/optimize+', '/warnaserror+'
        '/reference:System.Windows.Forms.dll', "/win32icon:$icon"
    )
    $panelLauncher = Join-Path $package 'deploy/windows/launcher/Open-Harmoni.exe'
    & $compiler @guiCompilerArguments "/out:$panelLauncher" (Join-Path $PSScriptRoot 'ControlPanelLauncher.cs')
    Check-Exit 'The Windows Control Panel launcher could not be compiled.'

    Save-Json (Join-Path $package 'release.json') @{
        version = $Version
        revision = $revision
        components = $versioned
        qualification = 'candidate'
    }
    $files = @(Get-ChildItem -LiteralPath $package -Recurse -File | ForEach-Object {
        @{
            path = $_.FullName.Substring($package.Length + 1).Replace('\', '/')
            sha256 = (Get-FileHash -LiteralPath $_.FullName).Hash.ToLowerInvariant()
        }
    })
    Save-Json (Join-Path $package 'checksums.json') @{ algorithm = 'SHA256'; files = $files }
    $zip = Join-Path $staging 'package.zip'
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [IO.Compression.ZipFile]::CreateFromDirectory($package, $zip)
    $setupName = "GPBB-Harmoni-Setup-$Version-win-x64.exe"
    $launcher = Join-Path $staging $setupName
    $setupCompilerArguments = @(
        '/reference:System.Drawing.dll'
        '/reference:System.IO.Compression.dll', '/reference:System.IO.Compression.FileSystem.dll'
        "/out:$launcher", "/resource:$zip,HarmoniPackage"
        (Join-Path $PSScriptRoot 'SetupLauncher.cs')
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
    $checksum = (Get-FileHash -LiteralPath $setup -Algorithm SHA256).Hash.ToLowerInvariant()
    [IO.File]::WriteAllText("$setup.sha256", "$checksum  $setupName", $utf8)
    Write-Output $setup
} finally {
    Remove-Item -LiteralPath $staging -Recurse -Force
}
