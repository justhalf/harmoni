# No network, executable launches or user preferences.
$ErrorActionPreference = 'Stop'
$path = (Resolve-Path (Join-Path $PSScriptRoot '../../deploy/windows/launcher/Updates.ps1')).Path
. $path
$filename = 'GPBB-Harmoni-Setup-v1.10.0-win-x64.exe'
$asset = @{name = $filename; size = 3; state = 'uploaded'
    digest = 'sha256:ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad'
    browser_download_url = "https://github.com/justhalf/harmoni/releases/download/v1.10.0/$filename"}
$metadata = @{tag_name = 'v1.10.0'; assets = @($asset)}
foreach ($installed in 'v1.9.1','0.1.0-rc.6','1.10.0-rc.2','pr-candidate-booth-5') {
    $found = Get-HarmoniUpdate $installed $metadata
    if ($found.state -ne 'available' -or $found.hash.Length -ne 64) { throw "Did not recognize update from $installed." }
}
foreach ($installed in 'v1.10.0','v1.11.0','v2.0.0') {
    if ((Get-HarmoniUpdate $installed $metadata).state -ne 'current') { throw 'An older or equal release was offered.' }
}
if ((Get-HarmoniUpdate 'v1.0.0' $null).state -ne 'empty') { throw 'Empty feed must not claim an update.' }
foreach ($key in 'draft','prerelease') {
    $bad = $metadata.Clone(); $bad[$key] = $true
    if ((Get-HarmoniUpdate 'v1.0.0' $bad).state -eq 'available') { throw "Accepted $key." }
}
foreach ($key in 'digest','size','browser_download_url','state','name','tag_name','duplicate') {
    $bad = $metadata.Clone(); $modified = $asset.Clone()
    $bad.assets = @($modified)
    if ($key -eq 'tag_name') { $bad.tag_name = 'v1.9.7/other' }
    elseif ($key -eq 'duplicate') { $bad.assets += $asset }
    elseif ($key -eq 'size') { $modified.size = 0 }
    else { $modified[$key] = 'other' }
    $accepted = $false
    try { [void](Get-HarmoniUpdate 'v1.0.0' $bad); $accepted = $true } catch {}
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
$updates.info = Get-HarmoniUpdate 'v1.10.0' $metadata
Update-ReleaseBadge
if ($updateMenu.Image) { throw 'Stale update marker.' }
Write-Output 'Update versions, feed validation, integrity, availability and idle gates passed.'
