# Synthetic GitHub metadata and downloads. No network, elevation or installed files.
$ErrorActionPreference = 'Stop'
$updater = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '../../deploy/windows/launcher/Updates.ps1')).Path
. $updater
$tag = 'v2.5.0'
$parts = @{}
foreach ($key in Get-HarmoniPartNames) { $parts[$key] = Get-HarmoniManifestHash @($key) }
$target = @{
    version = $tag; revision = 'b' * 40; parts = $parts; host_hash = Get-HarmoniPartsHostHash $parts
    components = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../../deploy/windows/package/components.json') -Raw | ConvertFrom-Json
}
$targetJson = $target | ConvertTo-Json -Depth 8

function New-TestAsset([string]$Name, [string]$Content = 'abc') {
    $bytes = [Text.Encoding]::UTF8.GetBytes($Content)
    $stream = [IO.MemoryStream]::new($bytes)
    try { $digest = (Get-FileHash -InputStream $stream -Algorithm SHA256).Hash.ToLowerInvariant() }
    finally { $stream.Dispose() }
    return @{
        name = $Name; state = 'uploaded'; size = $bytes.Length; digest = "sha256:$digest"
        browser_download_url = "https://github.com/justhalf/harmoni/releases/download/$tag/$Name"
    }
}
function New-TestFeed {
    $assets = @(
        New-TestAsset "GPBB-Harmoni-Release-$tag.json" $targetJson
        New-TestAsset "GPBB-Harmoni-Web-$tag-$($target.host_hash).zip"
        foreach ($key in Get-HarmoniPartNames) {
            $name = "GPBB-Harmoni-Part-$key-$tag-$($parts[$key]).zip"
            New-TestAsset $name
            New-TestAsset "$name.sha256"
        }
        New-TestAsset "GPBB-Harmoni-Setup-$tag-win-x64.exe"
    )
    return @{ tag_name = $tag; assets = $assets }
}
function New-TestBase([string[]]$Changed) {
    $before = $parts.Clone()
    foreach ($name in $Changed) { $before[$name] = '0' * 64 }
    return @{ version = 'v1.0.0'; parts = $before; host_hash = Get-HarmoniPartsHostHash $before }
}
function Assert-Rejected([scriptblock]$Action) {
    try { & $Action | Out-Null } catch { return }
    throw "Expected rejection of $Action"
}

$feed = New-TestFeed
$installed = New-TestBase @('server','config','packages')
if ((Get-HarmoniPartPlan @{version = 'v1.0.0'} $feed) -or
    (Get-HarmoniPartPlan $installed @{tag_name = $tag; assets = @($feed.assets[-1])}) -or
    (Get-HarmoniPartPlan (New-TestBase @()) $feed)) { throw 'Incorrect legacy or unchanged release routing.' }
foreach ($name in Get-HarmoniPartNames) {
    $one = Get-HarmoniPartPlan (New-TestBase $name) $feed
    if ($one.changed.Count -ne 1 -or ($one.files.part -join ',') -cne "release,web,$name" -or
        $one.size -ne $feed.assets[0].size + 6) { throw "A $name change included unrelated downloads." }
}
$plan = Get-HarmoniPartPlan $installed $feed
if ($plan.kind -ne 'parts' -or $plan.state -ne 'available' -or
    ($plan.files.part -join ',') -cne 'release,web,server,config,packages') { throw 'Mixed updates were not grouped correctly.' }
$sameHost = New-TestBase @()
$legacy = @{ version = 'v1.0.0'; host_hash = 'a' * 64 }
if ((Get-HarmoniUpdate 'v2.0.0' $feed $installed.host_hash $installed).hash -cne $plan.hash -or
    (Get-HarmoniUpdate 'v2.0.0' $feed $sameHost.host_hash $sameHost).kind -ne 'web' -or
    (Get-HarmoniUpdate 'v2.0.0' $feed $legacy.host_hash $legacy).kind -ne 'host' -or
    (Get-HarmoniUpdate $tag $feed $installed.host_hash $installed).state -ne 'current') {
    throw 'The updater chose the wrong path after a prior website-only release.'
}
$conflict = New-TestFeed
$conflict.assets += New-TestAsset "GPBB-Harmoni-Web-$tag-$($installed.host_hash).zip"
Assert-Rejected { Get-HarmoniUpdate 'v2.0.0' $conflict $installed.host_hash $installed }
$fromJson = Get-HarmoniPartPlan ($installed | ConvertTo-Json -Depth 4 | ConvertFrom-Json) ($feed | ConvertTo-Json -Depth 5 | ConvertFrom-Json)
if ($fromJson.hash -cne $plan.hash) { throw 'Plan identity changed during JSON round trip.' }
$republished = New-TestFeed
$republished.assets[2].digest = 'sha256:' + ('0' * 64)
if ((Get-HarmoniPartPlan $installed $republished).hash -eq $plan.hash) { throw 'Stale cached downloads can be reused.' }
foreach ($problem in 'missing','duplicate','unexpected','tag','draft','prerelease','host','url','size','digest','state') {
    $bad = New-TestFeed
    switch ($problem) {
        'missing'    { $bad.assets = @($bad.assets | Where-Object { $_.name -notlike '*-nginx-*' }) }
        'duplicate'  { $bad.assets += $bad.assets[2] }
        'unexpected' { $bad.assets += New-TestAsset "GPBB-Harmoni-Part-other-$tag-$('1' * 64).zip" }
        'tag'        { $bad.tag_name = 'v2.5.0/other' }
        'draft'      { $bad.draft = $true }
        'prerelease' { $bad.prerelease = $true }
        'host'       { $bad.assets[1] = New-TestAsset "GPBB-Harmoni-Web-$tag-$('1' * 64).zip" }
        'url'        { $bad.assets[2].browser_download_url = 'https://example.invalid/download' }
        'size'       { $bad.assets[1].size = 65MB }
        'digest'     { $bad.assets[0].digest = 'sha256:missing' }
        'state'      { $bad.assets[2].state = 'new' }
    }
    Assert-Rejected { Get-HarmoniPartPlan $installed $bad }
}
Assert-HarmoniPartRelease $plan $target
foreach ($problem in 'version','revision','host_hash','parts','components') {
    $bad = $targetJson | ConvertFrom-Json
    switch ($problem) {
        'parts'      { $bad.parts.packages = 'f' * 64 }
        'components' { $bad.components.cloudflared.sha256 = 'broken' }
        default      { $bad.$problem = 'broken' }
    }
    Assert-Rejected { Assert-HarmoniPartRelease $plan $bad }
}

# Keep the production downloader for a cache-only check with an offline URL.
$downloadFromCache = (Get-Command Save-HarmoniUpdate).ScriptBlock
function Save-HarmoniUpdate($Asset, $Progress, $Destination) {
    $total = $plan.size
    if ($progressFixture.reuse -and $Asset.part -ne 'release') { $total -= ($plan.files | Where-Object part -eq 'web').size }
    if ($Progress.offset -ne $progressFixture.bytes -or $Progress.total -ne $total) { throw 'Batch progress was reset.' }
    $progressFixture.bytes += $Asset.size
    $content = if ($Asset.part -eq 'release') { $targetJson } elseif ($Asset.part -eq $tamper) { 'bad' } else { 'abc' }
    $file = Join-Path $Destination $Asset.filename
    $bytes = [Text.Encoding]::UTF8.GetBytes($content)
    $stream = [IO.MemoryStream]::new($bytes)
    try { Assert-HarmoniDownload $Asset $stream } finally { $stream.Dispose() }
    [IO.File]::WriteAllBytes($file, $bytes)
    return $file
}
function Test-UnchangedWebDownload {
    $base = New-TestBase 'server'
    $base.web_hash = 'd' * 64
    $target = $target.Clone()
    $target.web_hash = $base.web_hash
    $target.web_build = @{}
    foreach ($app in 'client','admin','verifier') {
        $role = if ($app -eq 'client') { 'viewer' } else { $app }
        $target.web_build[$app] = @{ role=$role; version=$tag; revision=$target.revision } | ConvertTo-Json -Compress
    }
    $targetJson = $target | ConvertTo-Json -Depth 8
    $plan = Get-HarmoniPartPlan $base (New-TestFeed)
    $progressFixture = @{ bytes=0L; reuse=$true }
    $progress = @{}
    $folder = Save-HarmoniParts $plan $progress $root
    $webAsset = $plan.files | Where-Object part -eq 'web'
    if ([IO.File]::Exists((Join-Path $folder $webAsset.filename)) -or [IO.Directory]::GetFiles($folder).Count -ne 2 -or
        $progress.total -ne ($plan.size - $webAsset.size) -or $progress.offset -ne $progress.total) {
        throw 'An unchanged website should need only the release metadata and changed server package.'
    }
    $target.web_build.admin = $target.web_build.client
    Assert-Rejected { Test-HarmoniWebReuse $plan $target }
}
function Wait-TestTask {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    while ($updates.worker -and $timer.Elapsed.TotalSeconds -lt 15) {
        Start-Sleep -Milliseconds 40
        Receive-UpdateTask
    }
    if ($updates.error -or $updates.worker) { throw "Background update failed. $($updates.error)" }
}
$root = Join-Path ([IO.Path]::GetTempPath()) ('harmoni-plan-' + [guid]::NewGuid().ToString('N'))
$cache = Join-Path $root 'operator\Updates'
try {
    $progress = @{}
    $tamper = ''
    Test-UnchangedWebDownload
    $progressFixture = @{ bytes = 0L }
    $folder = Save-HarmoniParts $plan $progress $root
    if ([IO.Path]::GetDirectoryName($folder) -cne $cache -or [IO.Path]::GetFileName($folder) -cne $plan.hash.Substring(0,32) -or
        $progress.offset -ne $plan.size -or [IO.Directory]::GetFiles($folder).Count -ne $plan.files.Count) {
        throw 'Unexpected download cache or total.'
    }
    foreach ($asset in $plan.files) {
        $probe = $asset.Clone()
        $probe.url = 'offline://fixture'
        $saved = Join-Path $folder $probe.filename
        if ((& $downloadFromCache $probe @{} $folder) -cne $saved) { throw 'Verified download was not reused.' }
        if ($asset.part -eq 'server') {
            [IO.File]::WriteAllText($saved, 'bad')
            Assert-Rejected { & $downloadFromCache $probe @{} $folder }
        }
        [IO.File]::Delete($saved)
    }
    $tamper = 'config'
    $progressFixture.bytes = 0L
    Assert-Rejected { Save-HarmoniParts $plan @{} $root }
    if ($progressFixture.bytes -ne ($plan.size - $plan.files[-1].size)) { throw 'The download did not stop at the damaged component.' }
    Assert-Rejected { Save-HarmoniParts $plan @{cancelled=$true} $root }
    foreach ($asset in $plan.files) {
        $saved = Join-Path $folder $asset.filename
        if ([IO.File]::Exists($saved) -ne ($asset.part -in 'release','web','server')) {
            throw 'A failed download dropped a verified asset or retained an incomplete file.'
        }
        [IO.File]::Delete($saved)
    }

    # Run the production background worker with only GitHub calls replaced.
    $mock = Join-Path $root 'offline.ps1'
    $offline = @'
function Get-HarmoniLatestRelease {
    [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'feed.json')) | ConvertFrom-Json
}
function Save-HarmoniUpdate($Asset, $Progress, $Destination) {
    $file = Join-Path $Destination $Asset.filename
    if ($Asset.part -eq 'release') { [IO.File]::Copy((Join-Path $PSScriptRoot 'target.json'), $file) }
    else { [IO.File]::WriteAllText($file, 'abc') }
    return $file
}
'@
    $source = ". '" + $updater.Replace("'", "''") + "'" + [Environment]::NewLine
    [IO.File]::WriteAllText($mock, $source + $offline, [Text.UTF8Encoding]::new($true))
    [IO.File]::WriteAllText((Join-Path $root 'feed.json'), ($feed | ConvertTo-Json -Depth 5))
    [IO.File]::WriteAllText((Join-Path $root 'target.json'), $targetJson)
    $MachineRoot = $root
    $InstallRoot = $root
    $release = $installed
    $updates = @{path=$mock;root=$root;web=$installed;badge='blue'}
    $updateMenu = @{Image=$null}
    $ui = @{status=@{phase='running'}}
    function Get-PanelAction { return '' }
    Start-UpdateTask
    Wait-TestTask
    if ($updates.info.hash -cne $plan.hash -or $updates.file -cne $folder -or -not $updateMenu.Image) {
        throw 'Component changes must download automatically and wait for permission to install.'
    }
    # Re-checking the same release must not attempt another download.
    Start-UpdateTask
    Wait-TestTask
    if ((Test-UpdateIdle) -or $updates.downloadHash -cne $plan.hash -or $updates.web.version -ne $installed.version -or
        [IO.Directory]::GetFiles($updates.file).Count -ne $plan.files.Count) {
        throw 'Component download disturbed the session or used the wrong path.'
    }
} finally {
    foreach ($name in 'offline.ps1','feed.json','target.json') { [IO.File]::Delete((Join-Path $root $name)) }
    if ([IO.Directory]::Exists($cache)) {
        foreach ($dir in [IO.Directory]::GetDirectories($cache)) {
            foreach ($item in $plan.files) { [IO.File]::Delete((Join-Path $dir $item.filename)) }
            [IO.Directory]::Delete($dir)
        }
        [IO.Directory]::Delete($cache)
        [IO.Directory]::Delete((Join-Path $root 'operator'))
        [IO.Directory]::Delete($root)
    }
}
Write-Output 'Component selection, skipped versions, metadata, cache identity, integrity and batch downloads passed.'
