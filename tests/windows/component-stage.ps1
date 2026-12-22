# Exercise the production builder, planner and elevated reader with isolated
# text fixtures. No networking, service access or installed files are needed.
$ErrorActionPreference = 'Stop'
$windows = Join-Path $PSScriptRoot '../../deploy/windows'
. (Join-Path $windows 'launcher/Updates.ps1')
. (Join-Path $windows 'package/Component-Package.ps1')
. (Join-Path $windows 'package/Web-Package.ps1')
. (Join-Path $windows 'installer/Stage-Components.ps1')
Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
$temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$leaf = 'harmoni-stage-' + [Guid]::NewGuid().ToString('N')
$root = Join-Path $temp $leaf
$downloads = Join-Path $root 'downloads'
$cache = Join-Path $root 'repair.zip'
$utf8 = [Text.UTF8Encoding]::new($false)

function Write-TestFile([string]$File, [string]$Text) {
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($File))
    [IO.File]::WriteAllText($File, $Text, $utf8)
}
function New-TestPackage([int]$Number, [int]$WebNumber = $Number) {
    $tree = Join-Path $root "tree$Number"
    $tag = "v1.0.$Number"
    $revision = [string]$Number * 40
    foreach ($name in 'runtime/python.exe','runtime/site-packages/library/__init__.py','wheel-manifest.json',
        'nginx/nginx.exe','tools/cloudflared.exe','tools/ffmpeg.exe','Install Harmoni.cmd',
        'deploy/windows/package/components.json','deploy/windows/launcher/ControlPanel.ps1') {
        Write-TestFile "$tree/$name" "unchanged $name"
    }
    if ($Number -eq 1) { Write-TestFile "$tree/server/obsolete.py" 'removed' }
    Write-TestFile "$tree/server/main.py" "server $Number"
    Write-TestFile "$tree/deploy/windows/nginx/Render-Config.ps1" "config $Number"
    $builds = @{}
    foreach ($role in 'viewer','admin','verifier') {
        $app = if ($role -eq 'viewer') { 'client' } else { $role }
        $asset = '/assets/index-abcdefgh.js'
        $info = @{role=$role;version=$tag;asset=$asset;revision=$revision}
        $builds[$app] = $info | ConvertTo-Json
        Write-TestFile "$tree/$app/dist/harmoni-build.json" $builds[$app]
        Write-TestFile "$tree/$app/dist/index.html" ('<script src="' + $asset + '"></script>')
        Write-TestFile "$tree/$app/dist$asset" "$app $WebNumber"
    }
    Write-TestFile "$tree/client/dist/viewer-worker.js" "worker $WebNumber"
    $files = @(Get-ChildItem -LiteralPath $tree -File -Recurse | ForEach-Object {
        @{path=$_.FullName.Substring($tree.Length + 1).Replace('\','/');sha256=(Get-FileHash -LiteralPath $_.FullName).Hash}
    })
    $parts = Get-HarmoniPartHashes $files
    $release = @{
        version = $tag; revision = $revision; parts = $parts; host_hash = Get-HarmoniPartsHostHash $parts
        web_hash = Get-HarmoniWebHash $files; web_build = $builds
        components = Get-Content -LiteralPath (Join-Path $windows 'package/components.json') -Raw | ConvertFrom-Json
    }
    Write-TestFile "$tree/release.json" ($release | ConvertTo-Json -Depth 12)
    $files += @{path='release.json';sha256=(Get-FileHash -LiteralPath "$tree/release.json").Hash}
    Write-TestFile "$tree/checksums.json" (@{algorithm='SHA256';files=$files} | ConvertTo-Json -Depth 12)
    if ($Number -eq 1) {
        $archive = [IO.Compression.ZipFile]::Open($cache, 'Create')
        try {
            foreach ($path in @($files.path) + 'checksums.json') {
                [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($archive, "$tree/$path", $path.Replace('/','\'))
            }
        } finally { $archive.Dispose() }
    } else {
        [void](New-HarmoniComponentPackages $tree $downloads $tag $files)
        [void](New-HarmoniWebPackage $tree $downloads $tag $release.host_hash)
    }
    return $release
}
function New-TestStage($Plan, $Base) {
    $stage = [IO.Directory]::CreateDirectory((Join-Path $root ([guid]::NewGuid().ToString('N'))))
    New-HarmoniComponentStage $Plan $downloads $cache $stage.FullName $Base
}
function Assert-StageFails($Plan, $Base, [string]$Case) {
    try { [void](New-TestStage $Plan $Base) } catch { return }
    throw "Staging accepted $Case."
}
function New-TestPlan($Base, $Target) {
    $assets = @(Get-ChildItem -LiteralPath $downloads -Filter "*-$($Target.version)*" -File | Where-Object Extension -ne '.sha256' | ForEach-Object {
        @{ name=$_.Name; size=$_.Length; state='uploaded'; digest='sha256:' + (Get-FileHash -LiteralPath $_.FullName).Hash.ToLowerInvariant()
           browser_download_url="https://github.com/justhalf/harmoni/releases/download/$($target.version)/$($_.Name)" }
    })
    $plan = Get-HarmoniPartPlan $Base @{tag_name=$Target.version; assets=$assets}
    if (($plan.changed -join ',') -cne 'server,config') { throw 'Incorrect component plan.' }
    # Make every unchanged component unavailable in the download directory.
    foreach ($asset in $assets) {
        if ($asset.name -notin $plan.files.filename -or
            ($asset.name -like 'GPBB-Harmoni-Web-*' -and $Base.web_hash -ceq $Target.web_hash)) {
            [IO.File]::Delete([IO.Path]::Combine($downloads, $asset.name))
        }
    }
    return $plan
}

try {
    $base = New-TestPackage 1
    $sameSites = New-TestPackage 3 -WebNumber 1
    $samePlan = New-TestPlan $base $sameSites
    $reused = New-TestStage $samePlan $base
    foreach ($app in 'client','admin','verifier') {
        $dist = "$($reused.package)/$app/dist"
        if ([IO.File]::ReadAllText("$dist/harmoni-build.json") -cne $sameSites.web_build.$app -or
            [IO.File]::ReadAllText("$dist/assets/index-abcdefgh.js") -cne "$app 1") {
            throw 'Reused website data or the new build record is incorrect.'
        }
    }
    $target = New-TestPackage 2
    $plan = New-TestPlan $base $target
    $result = New-TestStage $plan $base
    $folder = $result.package
    if ($result.release.version -cne $target.version -or 'server/obsolete.py' -notin $result.previous.path -or
        [IO.File]::Exists("$folder/server/obsolete.py") -or [IO.File]::ReadAllText("$folder/server/main.py") -cne 'server 2' -or
        [IO.File]::ReadAllText("$folder/client/dist/viewer-worker.js") -cne 'worker 2' -or
        [IO.File]::ReadAllText("$folder/deploy/windows/nginx/Render-Config.ps1") -cne 'config 2') {
        throw 'Staging retained old files or missed a replacement.'
    }
    $manifest = [IO.File]::ReadAllText("$folder/checksums.json") | ConvertFrom-Json
    if ($manifest.files.Count -ne $result.files.Count) { throw 'Missing repair records.' }
    foreach ($file in $manifest.files) {
        if ((Get-FileHash -LiteralPath "$folder/$($file.path)").Hash -ine $file.sha256) { throw 'Incorrect staged checksum.' }
    }
    $wrongBase = $base.Clone()
    $wrongBase.revision = '0' * 40
    Assert-StageFails $plan $wrongBase 'a mismatched cache'
    foreach ($asset in $plan.files) {
        $hash = $asset.hash
        $asset.hash = '0' * 64
        Assert-StageFails $plan $base "a tampered $($asset.part) file"
        $asset.hash = $hash
    }
    $release = $plan.files | Where-Object part -eq 'release'
    $file = Join-Path $downloads $release.filename
    $original = [IO.File]::ReadAllBytes($file)
    $wrong = $target.Clone()
    $wrong.web_hash = '0' * 64
    Write-TestFile $file ($wrong | ConvertTo-Json -Depth 12)
    $release.hash = (Get-FileHash -LiteralPath $file).Hash.ToLowerInvariant()
    $release.size = ([IO.FileInfo]$file).Length
    Assert-StageFails $plan $base 'an incorrect website fingerprint'
    [IO.File]::WriteAllBytes($file, $original)
    $release.hash = (Get-FileHash -LiteralPath $file).Hash.ToLowerInvariant()
    $release.size = $original.Length
    $server = $plan.files | Where-Object part -eq 'server'
    $path = Join-Path $downloads $server.filename
    $original = [IO.File]::ReadAllBytes($path)
    foreach ($name in 'server/../../../escape.py','server\other.py','server/main.py','server/MAIN.py',
        'server/aux.py','tools/cloudflared.exe','server/unlisted.py') {
        [IO.File]::WriteAllBytes($path, $original)
        $zip = [IO.Compression.ZipFile]::Open($path, 'Update')
        try { [void]$zip.CreateEntry($name) } finally { $zip.Dispose() }
        # Even if GitHub supplies a matching digest, file ownership, path
        # safety and the target fingerprint are independent checks.
        $server.hash = (Get-FileHash -LiteralPath $path).Hash.ToLowerInvariant()
        $server.size = ([IO.FileInfo]$path).Length
        Assert-StageFails $plan $base $name
    }
    if ([IO.File]::Exists("$root/escape.py")) { throw 'An archive escaped the stage.' }
    Write-Output 'Component staging, reuse, removal, integrity and path checks passed.'
} finally {
    if ([IO.Path]::GetFullPath($root) -ceq "$temp\$leaf" -and [IO.Directory]::Exists($root) -and
        -not ([IO.File]::GetAttributes($root) -band [IO.FileAttributes]::ReparsePoint)) {
        Remove-Item -LiteralPath $root -Recurse -Force
    }
}
