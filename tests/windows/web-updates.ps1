# No network, installation, service control or live data. Build the same ZIP
# that the release workflow publishes and apply it to a separate booth.
$ErrorActionPreference = 'Stop'
$windows = Join-Path $PSScriptRoot '../../deploy/windows'
. (Join-Path $windows 'launcher/Updates.ps1')
. (Join-Path $windows 'package/Web-Package.ps1')
$temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$leaf = 'harmoni-web-update-' + [Guid]::NewGuid().ToString('N')
$root = Join-Path $temp $leaf
$hostHash = '0' * 64
$release = @{ version='v1.0.0'; revision='1' * 40; host_hash=$hostHash }
$program = Join-Path $root 'installed'
$web = Join-Path $root "web\$($release.version)-$($release.revision)"
$encoding = [Text.UTF8Encoding]::new($false)
function Write-TestSite([string]$Path, [string]$Text) {
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path))
    [IO.File]::WriteAllText($Path, $Text, $encoding)
}
function New-TestWebRelease([string]$Tag, [int]$Number, [string]$Failure='') {
    $package = Join-Path $root $Tag
    foreach ($role in 'viewer','admin','verifier') {
        $dist = if ($role -eq 'viewer') { 'client' } else { $role }
        $folder = Join-Path $package "$dist/dist"
        $entry = "/assets/index-abcdefg$Number.js"
        $style = '/assets/style-0Bg8Kwdy.css'
        $info = @{role=$role;version=$Tag;asset=$entry;revision=([string]$Number * 40)}
        Write-TestSite "$folder/harmoni-build.json" ($info | ConvertTo-Json)
        Write-TestSite "$folder/index.html" ('<script src="' + $entry + '"></script><link href="' + $style + '">')
        Write-TestSite "$folder$($info.asset)" "$role $Number"
        Write-TestSite "$folder$style" $(if ($Failure -eq 'collision') { 'other' } else { 'same' })
        if ($role -eq 'viewer') { Write-TestSite "$folder/viewer-worker.js" $Tag }
    }
    $file = New-HarmoniWebPackage $package $root $Tag $hostHash
    if ($Failure -in 'path','missing') {
        $archive = [IO.Compression.ZipFile]::Open($file, 'Update')
        try {
            if ($Failure -eq 'path') { [void]$archive.CreateEntry('viewer/../../outside.js') }
            else { $archive.GetEntry("admin$entry").Delete() }
        } finally { $archive.Dispose() }
    }
    $name = [IO.Path]::GetFileName($file)
    $installer = "GPBB-Harmoni-Setup-$Tag-win-x64.exe"
    $url = "https://github.com/justhalf/harmoni/releases/download/$Tag"
    $asset = @{ name=$name; size=([IO.FileInfo]$file).Length; state='uploaded'
        digest="sha256:$((Get-FileHash $file).Hash.ToLowerInvariant())"; browser_download_url="$url/$name" }
    $setup = $asset.Clone()
    $setup.name=$installer
    $setup.browser_download_url="$url/$installer"
    $meta = @{tag_name=$Tag;assets=@($setup,$asset)}
    $update = Get-HarmoniUpdate $release $meta $release
    if ($update.kind -ne 'web' -or $update.filename -cne $name) { throw 'Live web package not recognized.' }
    foreach ($different in '', ('a' * 64)) {
        if ((Get-HarmoniUpdate $release $meta @{host_hash=$different}).kind -ne 'host') { throw 'Changed host incorrectly marked live.' }
    }
    if ($Failure -eq 'digest') { $update.hash = 'e' * 64 }
    if ($Failure -eq 'incompatible') { $update.host_hash = 'f' * 64 }
    return @{update=$update;file=$file;feed=$meta}
}
function Apply-TestWebRelease($Fixture, [switch]$Cancel) {
    Install-WebUpdate $Fixture.update $Fixture.file $release $web $program @{cancelled=$Cancel.IsPresent}
}
try {
    [void][IO.Directory]::CreateDirectory($web)
    if ((Get-WebUpdateRoot $release $root) -ne $web) { throw 'Incorrect website root.' }
    if ((Get-ActiveWebRelease $release $web).version -ne $release.version) { throw 'Wrong initial website version.' }
    Write-TestSite "$program/admin/dist/assets/style-0Bg8Kwdy.css" 'same'
    $first = New-TestWebRelease 'v1.0.1' 2
    $second = New-TestWebRelease 'v1.0.2' 3
    $third = New-TestWebRelease 'v1.0.3' 4
    foreach ($fixture in $first,$second,$third) {
        $after = Apply-TestWebRelease $fixture
        $active = Get-ActiveWebRelease $release $web
        $slot = if ($fixture.update.version -eq 'v1.0.2') { 'b' } else { 'a' }
        if ($active.version -ne $fixture.update.version -or -not (Test-WebBuild $active $after)) { throw 'Wrong live version.' }
        foreach ($role in 'viewer','admin','verifier') {
            $info = [IO.File]::ReadAllText("$web/$slot/$role/harmoni-build.json") | ConvertFrom-Json
            if (-not (Test-WebBuild $info $active) -or -not [IO.File]::Exists("$web/files/$role$($info.asset)")) { throw 'Incomplete site.' }
        }
    }
    if (-not [IO.File]::Exists("$web/files/viewer/assets/index-abcdefg2.js")) { throw 'An open tab lost its old assets.' }
    # A surviving marker must not hide a missing page, worker or shared asset.
    foreach ($item in 'admin/index.html','verifier/harmoni-build.json','viewer/viewer-worker.js','files/admin/assets/index-abcdefg4.js') {
        $slot = if ([IO.File]::Exists("$web/b.json")) { 'b' } else { 'a' }
        $missing = if ($item.StartsWith('files/')) { "$web/$item" } else { "$web/$slot/$item" }
        [IO.File]::Delete($missing)
        $broken = Get-ActiveWebRelease $release $web
        $rejected = $false
        try { [void](Get-HarmoniUpdate $broken $second.feed $release) }
        catch { $rejected = $_.Exception.Message -like '*matching or newer*' }
        if (-not $broken.incomplete -or -not $rejected) { throw 'Incomplete websites allowed a downgrade or falsely reported success.' }
        $restore = Get-HarmoniUpdate $broken $third.feed $release
        if ($restore.kind -ne 'web') { throw "Missing $item was ignored." }
        [void](Install-WebUpdate $restore $third.file $release $web $program @{})
        $active = Get-ActiveWebRelease $release $web
        if ($active.incomplete -or (Get-HarmoniUpdate $active $third.feed $release).state -ne 'current') {
            throw "Recovery of $item did not converge."
        }
        $rejected = $false
        try { [void](Install-WebUpdate $restore $third.file $release $web $program @{}) } catch { $rejected = $true }
        if (-not $rejected) { throw 'A stale recovery request replaced healthy sites.' }
    }
    $index = 0
    foreach ($failure in 'digest','collision','path','missing','incompatible','cancel','rollback') {
        $fixture = if ($failure -eq 'rollback') { $first } else { New-TestWebRelease "v1.1.$index" 5 $failure }
        $index++
        $rejected = $false
        try { [void](Apply-TestWebRelease $fixture -Cancel:($failure -eq 'cancel')) } catch { $rejected = $true }
        if (-not $rejected -or (Get-ActiveWebRelease $release $web).version -ne 'v1.0.3') { throw "Failed to isolate $failure." }
    }
    if ($release.version -ne 'v1.0.0' -or (Test-WebBuild $active $release)) { throw 'The installed host was modified.' }
    # Use the production background worker with a local feed and seeded cache.
    # The simulated running session must survive a website release and a host release.
    $InstallRoot = $program
    $MachineRoot = $root
    $ui = @{status=@{phase='running';snapshot=@{state='live';run_id='same-session'}}}
    function Get-PanelAction { return '' }
    $updateMenu = @{ Image=$null }
    $mock = Join-Path $root 'mock.ps1'
    $updates = @{path=$mock;root=$web;web=$active;badge='blue'}
    $nextRelease = New-TestWebRelease 'v1.1.9' 8
    $fakeFeed = Join-Path $root 'feed.json'
    $nextRelease.update.url = 'offline://fixture'
    $webCache = Join-Path $root "operator/Updates/$($nextRelease.update.hash.Substring(0,32))"
    [void][IO.Directory]::CreateDirectory($webCache)
    [IO.File]::Copy($nextRelease.file, (Join-Path $webCache $nextRelease.update.filename))
    Write-TestSite $fakeFeed ($nextRelease.update | ConvertTo-Json)
    $network = @'
function Request-HarmoniUpdate($Active,$Base) {
    if ($Base.host_hash -ne ('0' * 64)) { throw 'No installed host identity.' }
    [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'feed.json')) | ConvertFrom-Json
}
'@
    Write-TestSite $mock ('. (Join-Path $PSScriptRoot "Updates.ps1")' + [Environment]::NewLine + $network)
    foreach ($scriptName in 'Updates.ps1','WebUpdates.ps1','ComponentLayout.ps1','ComponentPlan.ps1') {
        Copy-Item -LiteralPath (Join-Path $windows "launcher/$scriptName") -Destination $root
    }
    function Wait-TestWorker {
        $timer = [Diagnostics.Stopwatch]::StartNew()
        while ($updates.worker -and $timer.Elapsed.TotalSeconds -lt 15) {
            Start-Sleep -Milliseconds 40
            Receive-UpdateTask
        }
        if ($updates.error -or $updates.worker) { throw "Background update failed: $($updates.error)" }
    }
    Start-UpdateTask
    Wait-TestWorker
    if ($updates.web.version -ne 'v1.1.9' -or $updates.info.state -ne 'current' -or $updateMenu.Image -or
        $updates.file -or $ui.status.snapshot.run_id -ne 'same-session') { throw 'Automatic live update failed.' }
    if ([IO.Directory]::Exists($webCache)) { throw 'The website update did not consume its cached ZIP.' }
    $name = 'GPBB-Harmoni-Setup-v1.2.0-win-x64.exe'
    $download = @{version='v1.2.0';state='available';kind='host';filename=$name;size=3;url='offline://fixture'
        hash='ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad'}
    $cachedSetup = Join-Path $root "operator/Updates/$($download.hash.Substring(0,32))/$name"
    Write-TestSite $cachedSetup 'abc'
    Write-TestSite $fakeFeed ($download | ConvertTo-Json)
    Start-UpdateTask
    Wait-TestWorker
    if ($updates.file -cne $cachedSetup -or -not [IO.File]::Exists($updates.file) -or
        $updates.info.kind -ne 'host' -or -not $updateMenu.Image) {
        throw 'The host installer should download automatically and wait for permission to install.'
    }
    # A second check must keep the verified installer ready.
    Start-UpdateTask
    Wait-TestWorker
    if (-not $updates.file -or (Test-UpdateIdle) -or $updates.web.version -ne 'v1.1.9') { throw 'Server update gate failed.' }
    $ui.status.phase = 'stopped'
    if (-not (Test-UpdateIdle)) { throw 'Installer should be available after stopping.' }
    Write-Output 'Live site releases, compatibility, three switches, previous assets and failure isolation passed.'
} finally {
    if ([IO.Path]::GetFullPath($root) -ceq "$temp\$leaf" -and [IO.Directory]::Exists($root)) {
        Remove-Item -LiteralPath $root -Recurse -Force
    }
}
