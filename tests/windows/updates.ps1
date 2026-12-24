# No network, executable launches or user preferences.
$ErrorActionPreference = 'Stop'
$path = (Resolve-Path (Join-Path $PSScriptRoot '../../deploy/windows/launcher/Updates.ps1')).Path
. $path
if ((Test-Path Function:Show-Updates) -or (Get-UpdatePartLabel panel) -cne 'Control Panel') {
    throw 'The updater must identify panel packages without loading the panel view.'
}
$filename = 'GPBB-Harmoni-Setup-v1.10.0-win-x64.exe'
$asset = @{name = $filename; size = 3; state = 'uploaded'
    digest = 'sha256:ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad'
    browser_download_url = "https://github.com/justhalf/harmoni/releases/download/v1.10.0/$filename"}
$metadata = @{tag_name = 'v1.10.0'; assets = @($asset)}
foreach ($installed in 'v1.9.1','0.1.0-rc.6','1.10.0-rc.2','pr-candidate-booth-5') {
    $found = Get-HarmoniUpdate @{version=$installed} $metadata
    if ($found.state -ne 'available' -or $found.hash.Length -ne 64) { throw "Did not recognize update from $installed." }
}
foreach ($installed in 'v1.10.0','v1.11.0','v2.0.0') {
    if ((Get-HarmoniUpdate @{version=$installed} $metadata).state -ne 'current') { throw 'An older or equal release was offered.' }
    if ((Get-HarmoniUpdate @{version='v1.0.0'} $metadata @{panel_version=$installed}).state -ne 'current') {
        throw 'An older host version caused an installed panel release to be offered again.'
    }
}
if ((Get-HarmoniUpdate @{version='v1.0.0'} $null).state -ne 'empty') { throw 'Empty feed must not claim an update.' }
foreach ($key in 'draft','prerelease') {
    $bad = $metadata.Clone(); $bad[$key] = $true
    if ((Get-HarmoniUpdate @{version='v1.0.0'} $bad).state -eq 'available') { throw "Accepted $key." }
}
foreach ($key in 'digest','size','browser_download_url','state','name','tag_name','duplicate') {
    $bad = $metadata.Clone(); $modified = $asset.Clone()
    $bad.assets = @($modified)
    if ($key -eq 'tag_name') { $bad.tag_name = 'v1.9.7/other' }
    elseif ($key -eq 'duplicate') { $bad.assets += $asset }
    elseif ($key -eq 'size') { $modified.size = 0 }
    else { $modified[$key] = 'other' }
    $accepted = $false
    try { [void](Get-HarmoniUpdate @{version='v1.0.0'} $bad); $accepted = $true } catch {}
    if ($accepted) { throw "Allowed invalid release field $key" }
}
foreach ($payload in 'abc','ab','bad') {
    $bytes = [IO.MemoryStream]::new([Text.Encoding]::ASCII.GetBytes($payload))
    $accepted = $false
    try { Assert-HarmoniDownload $found $bytes; $accepted = $true } catch {} finally { $bytes.Dispose() }
    if ($accepted -ne ($payload -eq 'abc')) { throw 'Download integrity check failed.' }
}
function Get-PanelAction { $ui.pending }
$ui = @{status=@{phase='running'}}
foreach ($phase in 'running','recovery','checking','interrupted','saving','stopped','complete') {
    $ui.status.phase = $phase
    if ((Test-UpdateIdle) -ne ($phase -in @('complete','stopped'))) { throw "Wrong update policy in $phase." }
}
$ui.pending = 'start'
if (Test-UpdateIdle) { throw 'An update can race a pending start.' }
$updateMenu = @{ Image = $null }
$updates = @{ info = $found; badge = 'indicator' }
Update-ReleaseBadge
if (-not $updateMenu.Image -or $updateMenu.AccessibleName -notlike '*1.10.0*') { throw 'Missing available update marker.' }
$updates.info = Get-HarmoniUpdate @{version='v1.10.0'} $metadata
Update-ReleaseBadge
if ($updateMenu.Image) { throw 'Stale update marker.' }

# Hand a verified download to the dialog and recheck the same release. Setup
# must only receive the panel switch for this batch, including during KU1/KU2.
function Receive-TestResult($Mode, $Result) {
    $updates.mode = $Mode
    $updates.worker = [PowerShell]::Create()
    [void]$updates.worker.AddScript({ param($reply) return $reply }).AddArgument($Result)
    $updates.async = $updates.worker.BeginInvoke()
    if (-not $updates.async.AsyncWaitHandle.WaitOne(5000)) { throw 'Update worker fixture timed out.' }
    Receive-UpdateTask
    if ($updates.error) { throw $updates.error }
}
function Start-Process($FilePath, $ArgumentList) { $script:arguments = $ArgumentList; $script:launched = $FilePath }
function Start-UpdateTask { $script:downloadRequested = $true }
$MachineRoot = Join-Path ([IO.Path]::GetTempPath()) ('harmoni-test-' + [guid]::NewGuid().ToString('N'))
$InstallRoot = $MachineRoot
$folder = Join-Path $MachineRoot "operator/Updates/$($found.hash.Substring(0,32))"
$file = Join-Path $folder 'panel.zip'
$setup = Join-Path $folder $filename
$linked = Join-Path $MachineRoot 'other'
try {
    [void][IO.Directory]::CreateDirectory($folder)
    [IO.File]::WriteAllText($file, 'abc')
    $ui = @{ status = @{ phase = 'running'; fresh = $true; snapshot = @{ state = 'live' } } }
    $plan = @{ state='available'; kind='parts'; changed=@('panel'); hash=$found.hash; files=@(@{filename='panel.zip';size=3}) }
    $updates.info = $plan
    $updates.progress = @{ panelOnly=$true }
    if (Test-UpdateIdle) { throw 'An incomplete download enabled a live install.' }
    Receive-TestResult download @{file=$folder;size=3}
    $updates.progress = @{}
    Receive-TestResult check $plan
    if (-not (Test-PanelOnlyUpdate) -or $downloadRequested) { throw 'Recheck lost the verified batch.' }
    foreach ($state in 'standby','live','ended','starting','ending','interrupted') {
        $ui.status.snapshot.state = $state
        if ((Test-UpdateIdle) -ne ($state -in 'standby','live','ended')) { throw "Wrong panel update policy in $state." }
    }
    $ui.status.snapshot.state = 'live'
    foreach ($phase in 'running','recovery','checking','starting','interrupted','saving','stopped','complete') {
        $ui.status.phase = $phase
        if ((Test-UpdateIdle) -ne ($phase -in 'running','stopped','complete')) { throw "Wrong panel update policy in $phase." }
    }
    $ui.status.phase = 'running'
    $ui.pending = 'close_day'
    if (Test-UpdateIdle) { throw 'Panel restart could discard a queued request.' }
    $ui.pending = $null
    foreach ($property in 'pending_command','checking_command_id') {
        $ui.status[$property] = 'pending'
        if (Test-UpdateIdle) { throw "Panel restart allowed during $property." }
        $ui.status[$property] = $null
    }
    $ui.status.fresh = $false
    if (Test-UpdateIdle) { throw 'Panel restart accepted stale status.' }
    $ui.status.fresh = $true
    $plan.changed = @('panel','windows')
    if ((Invoke-UpdateAction) -or $arguments) { throw 'A mixed update bypassed the stopped-host check.' }
    $plan.changed = @('panel')
    if (-not (Invoke-UpdateAction) -or $arguments -notlike '* -PanelOnly') { throw 'Missing panel-only setup request.' }
    $updates.info = $found
    if (Test-UpdateIdle) { throw 'Panel permission leaked to the full installer.' }
    $updates.info = $plan
    $updates.downloadHash = 'f' * 64
    if (Test-UpdateIdle) { throw 'Panel permission leaked to another batch.' }
    $updates.downloadHash = $plan.hash
    $changed = $plan.Clone()
    $changed.active_web_hash = '1' * 64
    Receive-TestResult check $changed
    if ($updates.panelOnly -or (Test-UpdateIdle) -or -not $downloadRequested) { throw 'Website change kept panel permission.' }
    $script:downloadRequested = $false
    $updates.progress = @{ panelOnly=$true }
    Receive-TestResult download @{file=$folder;size=3}
    $updates.progress = @{}
    [IO.File]::Delete($file)
    Receive-TestResult check $changed
    if ($updates.panelOnly -or (Test-UpdateIdle) -or -not $downloadRequested) { throw 'Missing download kept panel permission.' }
    Receive-TestResult download @{file=$folder;size=3}
    if (Invoke-UpdateAction) { throw 'Ordinary update inherited panel permission.' }
    $ui.status.phase = 'stopped'
    if (-not (Invoke-UpdateAction) -or $arguments -like '* -PanelOnly*') { throw 'Expected normal installer handoff.' }

    $updates.info = $found
    $updates.file = $setup
    [IO.File]::WriteAllText($setup, 'abc')
    if (-not (Invoke-UpdateAction) -or $launched -cne $setup) { throw 'Verified setup did not reach the launcher.' }
    $script:launched = $null
    [IO.File]::WriteAllText($setup, 'bad')
    if ((Invoke-UpdateAction) -or $launched -or $updates.file) { throw 'Launched a modified installer.' }

    # Refuse a redirected cache both during download and just before launch,
    # even when the redirected file would pass the digest check.
    [IO.File]::Delete($setup)
    [IO.Directory]::Delete($folder)
    [void][IO.Directory]::CreateDirectory($linked)
    [IO.File]::WriteAllText((Join-Path $linked $filename), 'abc')
    [void](New-Item -ItemType Junction -Path $folder -Target $linked)
    try {
        $rejected = $false
        try { [void](Get-HarmoniUpdateFolder $MachineRoot $found.hash -Create) }
        catch { $rejected = $_.Exception.Message -like '*Unexpected link*' }
        if (-not $rejected) { throw 'Accepted a linked update folder.' }
        $updates.file = $setup
        if ((Invoke-UpdateAction) -or $launched) { throw 'Launched a redirected installer.' }
    } finally { [IO.Directory]::Delete($folder,$false) }
} finally {
    foreach ($item in $file, $setup, (Join-Path $linked $filename)) {
        if ([IO.File]::Exists($item)) { [IO.File]::Delete($item) }
    }
    foreach ($dir in $linked, $folder, "$MachineRoot/operator/Updates", "$MachineRoot/operator", $MachineRoot) {
        if ([IO.Directory]::Exists($dir)) { [IO.Directory]::Delete($dir) }
    }
}
Write-Output 'Update versions, feed validation, integrity, live panel restart and host install gates passed.'
