# These checks use synthetic preferences. No control panel, Windows services,
# microphone, project key or real user profile is needed.
$ErrorActionPreference = 'Stop'
$windows = Join-Path $PSScriptRoot '../../deploy/windows'
. (Join-Path $windows 'launcher/Settings.ps1')
$MachineRoot = [IO.Path]::GetTempPath()
$OperatorRoot = Join-Path $MachineRoot 'operator'
$PrivateSettings = Join-Path $OperatorRoot 'preferences.json'
$site = @{ soniox_region = 'jp' }
$settings = @{}
$enrollment = @{ saved = $false }
$routes = @{}
function Read-JsonFile($Path) {
    switch ([IO.Path]::GetFileName($Path)) {
        'preferences.json' { return $settings }
        'tunnel-status.json' { return $enrollment }
        'local-check.json' { return $routes }
        default { throw "Unexpected file read during checklist refresh: $Path" }
    }
}
function Read-ProfilePrivateValue($Value) {
    if ($Value -eq 'opaque') { return 'available' }
    return ''
}
$empty = Get-BoothSetup
if ($empty.canStart -or $empty.complete -or $empty.rows.Count -ne 6 -or $empty.tunnel) {
    throw 'The first run should lead to the unfinished setup checks.'
}
$device = @{ name = 'Mixer'; host_api = 'MME'; channels = 2; sample_rate = 48000; index = 1 }
$duplicate = $device.Clone()
$duplicate.index = 2
if (@(Find-MatchingInputs @($device, $duplicate) $device).Count -ne 2) {
    throw 'An index alone cannot distinguish two otherwise identical devices.'
}
$duplicate.host_api = 'Windows WASAPI'
if (@(Find-MatchingInputs @($device, $duplicate) $device).Count -ne 1) { throw 'Distinct host inputs did not separate.' }
$settings.audio_device = $device
$settings.audio_test = @{ state = 'No signal'; checked_at = '2026-12-11T12:00:00Z' }
$silent = Get-BoothSetup
if (-not $silent.input -or $silent.signal -or $silent.access -or $silent.complete) {
    throw 'Input selection, detected signal and access must be independent.'
}
if ((Get-AudioCheckText $settings.audio_test) -notmatch 'No signal detected' -or (Get-AudioCheckText $null) -ne 'Not tested') {
    throw 'Silent and untested inputs need separate messages.'
}
foreach ($name in @('admin_password', 'soniox_key', 'signing_secret', 'invitation_key')) { $settings[$name] = 'opaque' }
if ((Get-BoothSetup).canStart) { throw 'An unsaved region must not count as a configured project.' }
$settings.soniox_region = 'jp'
$settings.recording_checked_at = '2026-12-11T12:00:00Z'
$enrollment.saved = $true
$unfinished = Get-BoothSetup
if (-not $unfinished.canStart -or $unfinished.complete -or $unfinished.local -or $unfinished.key) {
    throw 'Saving credentials alone should not count as a successful key or route check.'
}
$settings.soniox_verified_at = '2026-12-11T12:00:00Z'
$settings.audio_test.state = 'Listening'
$routes.checked_at = '2026-12-11T12:00:00Z'
if (-not (Get-BoothSetup).complete) { throw 'Previous successful checks did not survive reopening the checklist.' }
$settings.soniox_key = 'unreadable'
if ((Get-BoothSetup).key -or (Get-BoothSetup).complete) { throw 'An unreadable project key retained its verification.' }
