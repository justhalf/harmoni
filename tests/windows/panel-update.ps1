# Real component archives, web switch, download checks and installation on
# a disposable booth. Never contact GitHub, a service or the real AV profile.
$ErrorActionPreference = 'Stop'
$windows = Join-Path $PSScriptRoot '../../deploy/windows'
foreach ($module in 'launcher/Common','launcher/Updates','package/Component-Package','package/Web-Package',
    'installer/Stage-Components','installer/Apply-Components') { . (Join-Path $windows "$module.ps1") }
Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
$temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$leaf = 'harmoni-panel-' + [Guid]::NewGuid().ToString('N')
$fixture = Join-Path $temp $leaf
$booth = Join-Path $fixture 'Program'
$av = Join-Path $fixture 'Data'
$assets = Join-Path $fixture 'Assets'
$launcher = 'deploy/windows/launcher'
function Set-SetupStep($Text) {}
function Assert-ProgramAccess($Item) {
    if (-not $Item.FullName.StartsWith("$fixture\")) { throw 'Outside the test booth.' }
}
function Get-ExistingService($Name, [switch]$AllowRunning) {
    if (-not $AllowRunning) { throw 'The booth is hosting.' }
    return @{State='Running'}
}
function Assert-Stopped { throw 'The booth is hosting.' }
function Get-RepairArchivePath($Hash) { Join-Path $av "repair-$Hash.zip" }
function Get-HarmoniLatestRelease { return $script:feed }
$cachedDownload = (Get-Command Save-HarmoniUpdate).ScriptBlock
function Save-HarmoniUpdate($Asset, $Progress, $Destination) {
    if ($Asset.part -notin 'release','panel') { throw "Unnecessary download of $($Asset.part)." }
    [IO.File]::Copy((Join-Path $assets $Asset.filename), (Join-Path $Destination $Asset.filename), $true)
    $offline = $Asset.Clone()
    $offline.url = 'offline://fixture'
    & $cachedDownload $offline $Progress $Destination
}
function Write-File($File, $Text) {
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($File))
    [IO.File]::WriteAllText($File, $Text, [Text.UTF8Encoding]::new($false))
}
function Publish-Fixture([int]$Number) {
    $tree = Join-Path $fixture "build$Number"
    $tag = "v1.0.$Number"
    $revision = [string]$Number * 40
    foreach ($name in 'server/main.py','runtime/python.exe','runtime/site-packages/module.py','nginx/nginx.exe',
        'tools/cloudflared.exe','tools/ffmpeg.exe','deploy/windows/site-profile.example.json',
        "$launcher/Common.ps1","$launcher/Settings.ps1","$launcher/PanelLayout.ps1","$launcher/DisplayForm.cs","$launcher/UpdateView.ps1") {
        Write-File "$tree/$name" "# fixed $name"
    }
    Write-File "$tree/$launcher/Controller.ps1" $(if ($Number -eq 4) { '# changed' } else { '# running' })
    Write-File "$tree/$launcher/ControlPanel.ps1" "# panel $([Math]::Max(2,$Number))"
    Write-File "$tree/help/index.html" "Help $([Math]::Max(2,$Number))"
    $build = @{}
    $site = if ($Number -gt 4) { $Number } else { [Math]::Min($Number,2) }
    foreach ($role in 'viewer','admin','verifier') {
        $app = if ($role -eq 'viewer') { 'client' } else { $role }
        $entry = "/assets/app-abcdefgh$site.js"
        $build[$app] = @{role=$role;version=$tag;asset=$entry;revision=$revision} | ConvertTo-Json
        Write-File "$tree/$app/dist/harmoni-build.json" $build[$app]
        Write-File "$tree/$app/dist/index.html" ('<script src="' + $entry + '"></script>')
        Write-File "$tree/$app/dist$entry" "site $site"
    }
    Write-File "$tree/client/dist/viewer-worker.js" "worker $site"
    $files = @(Get-ChildItem $tree -Recurse -File | ForEach-Object {
        @{path=$_.FullName.Substring($tree.Length+1).Replace('\','/');sha256=(Get-FileHash -LiteralPath $_.FullName).Hash}
    })
    $parts = Get-HarmoniPartHashes $files
    $record = @{version=$tag;revision=$revision;parts=$parts;host_hash=Get-HarmoniPartsHostHash $parts
        web_hash=Get-HarmoniWebHash $files;web_build=$build;components=Read-JsonFile (Join-Path $windows 'package/components.json')}
    Write-JsonFile "$tree/release.json" $record
    $files += @{path='release.json';sha256=(Get-FileHash "$tree/release.json").Hash}
    if ($Number -eq 1) {
        Write-JsonFile "$tree/checksums.json" @{algorithm='SHA256';files=$files}
        [IO.Compression.ZipFile]::CreateFromDirectory($tree, "$av/cache.zip")
        $hash = (Get-FileHash "$av/cache.zip").Hash
        [IO.File]::Move("$av/cache.zip", (Get-RepairArchivePath $hash))
        Write-JsonFile "$av/repair-source.json" @{archive_sha256=$hash}
        [IO.Directory]::Move($tree, $booth)
        Write-JsonFile "$booth/harmoni-install.json" @{install_location=$booth;files=@($files.path)}
    } else {
        [void](New-HarmoniComponentPackages $tree $assets $tag $files)
        [void](New-HarmoniWebPackage $tree $assets $tag $record.host_hash)
        $script:feed = @{tag_name=$tag;assets=@(Get-ChildItem $assets -File -Filter "*-$tag*" | Where-Object Extension -ne '.sha256' | ForEach-Object {
            @{name=$_.Name;size=$_.Length;state='uploaded';digest='sha256:'+(Get-FileHash $_.FullName).Hash.ToLowerInvariant()
              browser_download_url="https://github.com/justhalf/harmoni/releases/download/$tag/$($_.Name)"}
        })}
    }
    return $record
}
function Install-FixturePanel($Plan) {
    Invoke-HarmoniComponentUpgrade $booth $av $Plan.hash.Substring(0,32) $Plan.hash -PanelOnly
}
function Assert-PanelBlocked($Plan, $Reason) {
    try { Install-FixturePanel $Plan } catch {
        if ($_.Exception.Message -notlike "*$Reason*") { throw }
        return
    }
    throw "Panel update should have stopped because $Reason."
}
try {
    Write-File "$av/nginx/nginx.conf" 'running'
    Write-File "$av/operator/controller.json" '{"run_id":"ku1","state":"live"}'
    Write-File "$av/operator/preferences.json" 'settings'
    $base = Publish-Fixture 1
    $web = [IO.Directory]::CreateDirectory("$av/web/$($base.version)-$($base.revision)").FullName
    $overlay = Publish-Fixture 2
    $update = Request-HarmoniUpdate $base.version $base.host_hash $base
    $active = Install-WebUpdate $update (Join-Path $assets $update.filename) $base $web $booth @{}
    if ($active.web_hash -cne $overlay.web_hash) { throw 'Live website fingerprint mismatch.' }
    $target = Publish-Fixture 3
    $plan = Request-HarmoniUpdate $active.version $base.host_hash $base
    $plan.active_web_hash = $active.web_hash
    $progress = @{}
    $batch = Save-HarmoniParts $plan $progress $av
    if (-not $progress.panelOnly -or [IO.Directory]::GetFiles($batch).Count -ne 2) { throw 'Expected only panel ZIP and release metadata.' }
    # The elevated check must reject an overlay rollback after download.
    [IO.File]::Move("$web/a.json", "$web/previous.json")
    Assert-PanelBlocked $plan 'no longer limited'
    [IO.File]::Move("$web/previous.json", "$web/a.json")

    # The downloaded ZIP must contain only view files, even if GitHub
    # advertises a valid digest for a mistakenly packaged controller.
    $panel = $feed.assets | Where-Object name -like 'GPBB-Harmoni-Part-panel-*'
    $file = Join-Path $assets $panel.name
    $original = $panel.Clone()
    $zip = [IO.Compression.ZipFile]::Open($file, 'Update')
    try { [void]$zip.CreateEntry("$launcher/Controller.ps1") } finally { $zip.Dispose() }
    $panel.size = ([IO.FileInfo]$file).Length
    $panel.digest = 'sha256:' + (Get-FileHash $file).Hash.ToLowerInvariant()
    $bad = Request-HarmoniUpdate $active.version $base.host_hash $base
    $bad.active_web_hash = $active.web_hash
    [void](Save-HarmoniParts $bad @{} $av)
    Assert-PanelBlocked $bad 'another component'
    $panel.size = $original.size
    $panel.digest = $original.digest
    $paths = @("$av/nginx/nginx.conf","$av/operator/controller.json","$av/operator/preferences.json","$web/a.json",
        "$booth/$launcher/Controller.ps1","$booth/server/main.py","$booth/admin/dist/harmoni-build.json")
    $before = Get-FileHash -LiteralPath $paths
    $recording = [IO.File]::Open("$av/live.wav",'CreateNew','Write','None')
    try {
        $recording.WriteByte(1)
        Install-FixturePanel $plan
        $recording.WriteByte(2)
    } finally { $recording.Dispose() }
    foreach ($prior in $before) {
        if ((Get-FileHash -LiteralPath $prior.Path).Hash -cne $prior.Hash) { throw "Live update changed $($prior.Path)." }
    }
    $now = Read-JsonFile "$booth/release.json"
    $stillActive = Get-ActiveWebRelease $now (Get-WebUpdateRoot $now $av)
    if ($now.version -cne $base.version -or $now.panel_version -cne $target.version -or $now.panel_revision -cne $target.revision -or
        $stillActive.version -cne $active.version -or [IO.File]::ReadAllText("$booth/$launcher/ControlPanel.ps1") -cne '# panel 3' -or
        (Request-HarmoniUpdate $stillActive.version $now.host_hash $now).state -ne 'current') { throw 'Incorrect installed versions.' }
    $repairHash = (Read-JsonFile "$av/repair-source.json").archive_sha256
    $repair = Get-RepairArchivePath $repairHash
    if ((Get-FileHash $repair).Hash -ine $repairHash) { throw 'Damaged repair archive.' }
    [IO.Compression.ZipFile]::ExtractToDirectory($repair, "$fixture/restored")
    foreach ($entry in (Read-JsonFile "$fixture/restored/checksums.json").files) {
        if ((Get-FileHash "$fixture/restored/$($entry.path)").Hash -ine $entry.sha256 -or
            (Get-FileHash "$booth/$($entry.path)").Hash -ine $entry.sha256) { throw "Repair mismatch for $($entry.path)." }
    }
    [void](Publish-Fixture 4)
    $mixed = Request-HarmoniUpdate $stillActive.version $now.host_hash $now
    if ('windows' -notin $mixed.changed -or 'panel' -notin $mixed.changed) { throw 'Missed mixed update.' }
    Assert-PanelBlocked $mixed 'changes the host'
    if ((Read-JsonFile "$booth/release.json").panel_version -cne $target.version) { throw 'Forced mixed update installed.' }
    # A release that changes both views uses the existing live site switch.
    # Reopen the panel before accepting setup, as after declining elevation.
    $combined = Publish-Fixture 5
    $InstallRoot = $booth
    $MachineRoot = $av
    $release = $now
    $updateMenu = @{ Image = $null }
    $mock = Join-Path $fixture 'offline.ps1'
    Write-JsonFile "$fixture/feed.json" $feed
    $source = ". '" + (Join-Path $windows 'launcher/Updates.ps1').Replace("'", "''") + "'" + [Environment]::NewLine
    $offline = @'
function Get-HarmoniLatestRelease {
    [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'feed.json')) | ConvertFrom-Json
}
$cached = (Get-Command Save-HarmoniUpdate).ScriptBlock
function Save-HarmoniUpdate($Asset, $Progress, $Destination) {
    if ($Asset.part -notin 'release','web','panel') { throw 'Unexpected host component.' }
    $path = Join-Path $Destination $Asset.filename
    if (-not [IO.File]::Exists($path)) { [IO.File]::Copy((Join-Path $PSScriptRoot "Assets/$($Asset.filename)"),$path) }
    $local = $Asset.Clone()
    $local.url = 'offline://fixture'
    & $cached $local $Progress $Destination
}
'@
    Write-File $mock ($source + $offline)
    foreach ($attempt in 1,2) {
        $updates = @{path=$mock;root=$web;web=(Get-ActiveWebRelease $release $web);badge='available'}
        Start-UpdateTask
        $timer = [Diagnostics.Stopwatch]::StartNew()
        while ($updates.worker -and $timer.Elapsed.TotalSeconds -lt 15) {
            Start-Sleep -Milliseconds 30
            Receive-UpdateTask
        }
        if ($updates.worker -or $updates.error -or -not (Test-PanelOnlyUpdate) -or
            $updates.web.version -cne $combined.version -or $updates.web.web_hash -cne $combined.web_hash) {
            throw "Website switch lost the panel update on attempt $attempt. $($updates.error)"
        }
    }
    Install-FixturePanel $updates.info
    $latest = Read-JsonFile "$booth/release.json"
    if ($latest.panel_version -cne $combined.version -or $latest.version -cne $base.version -or
        (Request-HarmoniUpdate $updates.web.version $latest.host_hash $latest).state -ne 'current') {
        throw 'Panel and website updates did not converge after a restart.'
    }
    Write-Output 'Panel-only download, live website and recording continuity, repair and mixed-update safeguards passed.'
} finally {
    if ([IO.Path]::GetFullPath($fixture) -ceq "$temp\$leaf" -and [IO.Directory]::Exists($fixture)) {
        Remove-Item -LiteralPath $fixture -Recurse -Force
    }
}
