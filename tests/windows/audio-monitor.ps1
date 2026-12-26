# Run from the project Python environment. Use the real PowerShell transport
# and Python helper with a fake driver, without opening any microphone or UI.
$ErrorActionPreference = 'Stop'
$launcher = Join-Path $PSScriptRoot '../../deploy/windows/launcher'
. (Join-Path $launcher 'SettingsStore.ps1')
$common = (Resolve-Path (Join-Path $launcher 'Common.ps1')).Path
$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($common, [ref]$null, [ref]$errors)
if ($errors.Count) { throw ($errors -join [Environment]::NewLine) }
# Use the same child-process environment filter as the installed audio helper.
$filter = ($ast.EndBlock.Statements | Where-Object Name -eq 'Clear-BoothArchiveEnvironment').Extent.Text
. ([scriptblock]::Create($filter))
$source = ($ast.EndBlock.Statements | Where-Object Name -eq 'Start-AudioHelper').Extent.Text
$fixtureDir = $PSScriptRoot
$fixture = (Resolve-Path (Join-Path $fixtureDir 'audio_fixture.py')).Path
$source = $source.Replace('(Join-Path $PSScriptRoot ''audio_setup.py'')', '$fixture')
$source = $source.Replace('Join-Path $InstallRoot ''server''', '$fixtureDir')
if ($source.Contains('audio_setup.py') -or -not $source.Contains('$fixture,')) {
    throw 'Refusing to run the helper without the synthetic audio fixture.'
}
. ([scriptblock]::Create($source))
$PythonPath = (Get-Command python -CommandType Application | Select-Object -First 1).Source
$OperatorRoot = $fixtureDir

function Wait-AudioReply($Probe) {
    if (-not $Probe.line.Wait(5000)) { throw 'Synthetic audio helper did not respond.' }
    Receive-InputProbe $Probe
}

$previousProfile = $env:HARMONI_D1_PROFILE
try {
    $env:HARMONI_D1_PROFILE = 'synthetic-archive-profile'
    $probe = Start-InputProbe 'list'
} finally { $env:HARMONI_D1_PROFILE = $previousProfile }
try {
    $devices = (Wait-AudioReply $probe).devices
    if ($devices.Count -ne 3 -or $devices[0].name -cne ('Mixer ' + [char]0x03bb)) {
        throw 'Failed to enumerate the Unicode mixer name.'
    }
} finally { Stop-InputProbe $probe -Wait }

foreach ($device in $devices) {
    $probe = Start-InputProbe 'monitor' $device
    try {
        $reading = Wait-AudioReply $probe
        switch ($device.index) {
            0 {
                if ($reading.state -ne 'Listening' -or $reading.level -ne 50) { throw 'Missing stereo signal.' }
                $silent = Wait-AudioReply $probe
                if ($silent.state -ne 'No signal' -or $silent.level -ne 0) { throw 'Missing silence.' }
            }
            1 { if ($reading.state -ne 'Busy') { throw 'Missing busy input warning.' } }
            2 { if ($reading.state -ne 'Disconnected') { throw 'Missing disconnect warning.' } }
        }
        Stop-InputProbe $probe
        if (-not $probe.closed) {
            if (-not $probe.process.WaitForExit(2000) -or $probe.process.ExitCode -ne 0) {
                throw 'Monitor did not release the input cooperatively.'
            }
            if ((Receive-InputProbe $probe) -or -not $probe.closed) { throw 'Stale sample after stop.' }
        }
    } finally { Stop-InputProbe $probe -Wait }
}

$probe = Start-InputProbe 'monitor' 'invalid descriptor'
try {
    Wait-AudioReply $probe
    throw 'Invalid selection was accepted.'
} catch {
    if ($_.Exception.Message -notlike '*Refresh devices*') { throw }
} finally { Stop-InputProbe $probe -Wait }

try {
    Receive-InputProbe @{ line = @{ IsCompleted = $false }; clock = @{ ElapsedMilliseconds = 13000 } }
    throw 'Missing input timeout.'
} catch {
    if ($_.Exception.Message -notlike '*did not respond*') { throw }
}
