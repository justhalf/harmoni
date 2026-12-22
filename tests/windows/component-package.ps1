# Windows PowerShell, synthetic files only. No network, service or installation changes.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../../deploy/windows/package/Component-Package.ps1')
$layout = [ordered]@{
    server = 'server/main.py','server/runtime.py','deploy/windows/launcher/runtime.py','deploy/windows/launcher/audio_setup.py'
    config = 'deploy/windows/site-profile.example.json','help/site-profile.example.json','deploy/windows/nginx/Render-Config.ps1'
    packages = 'server/requirements.txt','server/hosted_requirements.txt','deploy/windows/package/requirements-win-x64.txt',
        'wheel-manifest.json','runtime/site-packages/sample/__init__.py','runtime/site-packages/sample.dist-info/RECORD'
    python = 'runtime/python.exe','runtime/python313.zip','runtime/subfolder/library.dll'
    nginx = 'nginx/nginx.exe','nginx/mime.types','licenses/nginx/LICENSE'
    cloudflared = 'tools/cloudflared.exe','licenses/cloudflared-LICENSE.txt'
    ffmpeg = 'tools/ffmpeg.exe','tools/ffprobe.exe','licenses/FFmpeg-LICENSE.txt'
    windows = 'Install Harmoni.cmd','deploy/windows/launcher/Open-Harmoni.exe','deploy/windows/launcher/Controller.ps1',
        'deploy/windows/launcher/Updates.ps1','deploy/windows/launcher/SettingsStore.ps1','deploy/windows/launcher/PanelCommands.ps1','deploy/windows/installer/Install-Harmoni.ps1',
        'deploy/windows/launcher/Common.ps1','deploy/windows/package/ControlPanelLauncher.cs','shared/brand/assets/harmoni.ico','tools/WinSW.exe','licenses/winsw-LICENSE.txt'
    panel = 'deploy/windows/launcher/ControlPanel.ps1','deploy/windows/launcher/Settings.ps1','deploy/windows/launcher/DisplayForm.cs',
        'deploy/windows/launcher/PanelLayout.ps1','deploy/windows/launcher/UpdateView.ps1','help/index.html','help/images/viewer-day.png',
        'shared/theme.css','shared/theme.json'
    web = 'admin/dist/index.html','client/dist/index.html','verifier/dist/index.html'
    metadata = 'deploy/windows/package/components.json'
}
function Assert-Rejected([scriptblock]$Action) {
    try { & $Action | Out-Null } catch { return }
    throw "Unexpectedly accepted $Action."
}

$temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$leaf = 'harmoni-parts-' + [Guid]::NewGuid().ToString('N')
$root = Join-Path $temp $leaf
$output = Join-Path $root 'output'
$version = 'v1.2.3'
try {
    $files = @(foreach ($group in $layout.Keys) {
        foreach ($path in $layout[$group]) {
            if ((Get-HarmoniFilePart $path) -cne $group -or (Get-HarmoniFilePart $path.ToUpperInvariant()) -cne $group) {
                throw "Wrong owner for $path."
            }
            $file = Join-Path $root $path
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($file))
            [IO.File]::WriteAllText($file, "fixture $path")
            @{ path = $path; sha256 = (Get-FileHash -LiteralPath $file).Hash.ToLowerInvariant() }
        }
    })
    $parts = Get-HarmoniPartHashes $files
    $initial = Get-HarmoniPartsHostHash $parts
    [array]::Reverse($files)
    if ($initial -cne (Get-HarmoniPartsHostHash (Get-HarmoniPartHashes $files))) { throw 'File order changed the host identity.' }
    foreach ($entry in $files) {
        $old = $entry.sha256
        $entry.sha256 = 'a' * 64
        $next = Get-HarmoniPartHashes $files
        $entry.sha256 = $old
        $owner = Get-HarmoniFilePart $entry.path
        if ($entry.path -match '/Open-Harmoni\.exe$|\.dist-info/RECORD$') { $owner = 'generated' }
        foreach ($part in $parts.Keys) {
            if (($part -ceq $owner) -ne ($next[$part] -cne $parts[$part])) { throw "Unexpected $part change for $($entry.path)." }
        }
        if (($owner -in $parts.Keys -and $owner -ne 'panel') -ne ($initial -cne (Get-HarmoniPartsHostHash $next))) {
            throw "Wrong host identity after changing $($entry.path)."
        }
    }
    foreach ($bad in '../server/main.py','/nginx/nginx.exe','deployment','server/./main.py','tools/../server/main.py',
        'runtime/site-packages/CON.txt','runtime/site-packages/foo:bar','runtime/site-packages//a','server\main.py',
        'runtime/site-packages/bin/tool.exe','runtime/site-packages/module/__pycache__/mod.pyc',
        'connector/token.txt','services/unknown.exe','operator/preferences.json','site-profile.json','shared/web-fields.css',
        'shared/theme.json.ps1','shared/theme.css/extra','shared/theme.js') {
        Assert-Rejected { Get-HarmoniFilePart $bad }
    }
    Assert-Rejected { Get-HarmoniPartHashes ($files + $files[0]) }
    Assert-Rejected { Get-HarmoniPartHashes @($files | Where-Object { $_.path -notin $layout.python }) }
    Assert-Rejected { Get-HarmoniPartsHostHash @{ server = 'a' * 64 } }

    $release = @{version = $version; parts = $parts; host_hash = $initial}
    $manifest = Join-Path $root 'release.json'
    [IO.File]::WriteAllText($manifest, ($release | ConvertTo-Json -Depth 5))
    Assert-Rejected { New-HarmoniComponentPackages $root $output 'v1.2.4' $files }
    $assets = @(New-HarmoniComponentPackages $root $output $version $files)
    if ($assets.Count -ne ($parts.Count + 1)) { throw 'Missing release assets.' }
    foreach ($asset in $assets) {
        $hash = (Get-FileHash -LiteralPath $asset).Hash.ToLowerInvariant()
        $expected = "$hash  $([IO.Path]::GetFileName($asset))"
        if ([IO.File]::ReadAllText("$asset.sha256") -cne $expected) { throw "Bad checksum for $asset." }
    }
    if ((Get-FileHash -LiteralPath (Join-Path $output "GPBB-Harmoni-Release-$version.json")).Hash -cne
        (Get-FileHash -LiteralPath $manifest).Hash) { throw 'Published release metadata differs from the installer.' }
    foreach ($name in $parts.Keys) {
        $file = Join-Path $output "GPBB-Harmoni-Part-$name-$version-$($parts[$name]).zip"
        $archive = [IO.Compression.ZipFile]::OpenRead($file)
        try {
            if (Compare-Object @($layout[$name]) @($archive.Entries.FullName) -CaseSensitive) { throw "Incorrect $name archive contents." }
        } finally { $archive.Dispose() }
    }
    Write-Output 'Component ownership, independent changes, stable fingerprints, archive layout and SHA-256 checks passed.'
} finally {
    if ([IO.Path]::GetFullPath($root) -ceq "$temp\$leaf" -and (Test-Path -LiteralPath $root)) {
        Remove-Item -LiteralPath $root -Recurse -Force
    }
}
