# Isolated Windows mutexes and synthetic pipe replies. Never contact a live
# controller, start the Control Panel, or read an operator's settings.
$ErrorActionPreference = 'Stop'
$windows = Join-Path $PSScriptRoot '../../deploy/windows'
. (Join-Path $windows 'launcher/Common.ps1')
. (Join-Path $windows 'installer/Prepare-Upgrade.ps1')
if ($PipeName -cne "GpbbHarmoni-$($Sid.Value)" -or $MutexName -cne "Global\$PipeName" -or
    $IdentityPath -cne (Join-Path $OperatorRoot 'controller.json')) {
    throw 'The controller identity must belong to the AV account.'
}
$MutexName = 'Local\HarmoniFixture-' + [Guid]::NewGuid().ToString('N')
$requests = [Collections.Generic.List[string]]::new()
function Send-ControlRequest($Action, $Payload, $TimeoutMilliseconds) {
    $requests.Add($Action)
    if ($Scenario -in 'busy','missing') { throw 'Controller unavailable.' }
    $release.Set()
    if ($Scenario -eq 'lost') { throw 'Controller reply lost.' }
    if ($Scenario -eq 'invalid') { return @{ retiring = 'true' } }
    return @{ retiring = $true }
}

function Test-Upgrade([string]$Held, [string]$Scenario, [bool]$Allowed, [string]$Expected, [switch]$PanelOnly) {
    # Use a separate thread because Windows mutexes allow recursive acquisition.
    $requests.Clear()
    $ready = [Threading.ManualResetEventSlim]::new()
    $release = [Threading.ManualResetEventSlim]::new()
    $worker = [PowerShell]::Create()
    $upgrade = $null
    try {
        [void]$worker.AddScript({
            param($name, $ready, $release)
            $mutex = [Threading.Mutex]::new($true, $name)
            try { $ready.Set(); [void]$release.Wait(10000) }
            finally { $mutex.ReleaseMutex(); $mutex.Dispose() }
        }).AddArgument($Held).AddArgument($ready).AddArgument($release)
        $handle = $worker.BeginInvoke()
        if (-not $ready.Wait(3000)) { throw 'The fixture lock did not start.' }
        try { $upgrade = Open-HarmoniUpgrade 'fixture' -PanelOnly:$PanelOnly }
        catch { if ($Allowed) { throw } }
        if ([bool]$upgrade -ne $Allowed -or ($requests -join ',') -cne $Expected) {
            throw "Unexpected setup decision or pipe request for $Scenario."
        }
        $lockHost = -not $PanelOnly
        if ($upgrade -and (-not $upgrade.panel -or [bool]$upgrade.capture -ne $lockHost -or
            [bool]$upgrade.controller -ne $lockHost -or [bool]$upgrade.previous -ne $lockHost)) {
            throw "Incorrect update locks for $Scenario."
        }
    } finally {
        Close-HarmoniUpgrade $upgrade
        $release.Set()
        if ($handle) { [void]$worker.EndInvoke($handle) }
        $worker.Dispose()
        $ready.Dispose()
        $release.Dispose()
    }
    foreach ($name in @("$MutexName-Panel", "$MutexName-Capture", $MutexName, "$MutexName-v2")) {
        $leak = $null
        if ([Threading.Mutex]::TryOpenExisting($name, [ref]$leak)) {
            $leak.Dispose()
            throw "Setup left a lock open after $Scenario."
        }
    }
}
Test-Upgrade "$MutexName-Unrelated" 'new' $true ''
Test-Upgrade "$MutexName-Panel" 'panel' $false ''
Test-Upgrade "$MutexName-Capture" 'capture' $false ''
Test-Upgrade "$MutexName-v2" 'missing' $false 'retire_if_idle'
Test-Upgrade "$MutexName-Panel" 'panel still open' $false '' -PanelOnly
Test-Upgrade "$MutexName-Capture" 'panel during capture' $true '' -PanelOnly
Test-Upgrade $MutexName 'panel during hosting' $true '' -PanelOnly
foreach ($scenario in 'busy','lost','invalid','retire') {
    Test-Upgrade $MutexName $scenario ($scenario -eq 'retire') 'retire_if_idle'
    Test-Upgrade "$MutexName-v2" $scenario ($scenario -eq 'retire') 'retire_if_idle'
}

# An empty journal entry must never query PID 0.
function Current-ProcessIdentity([int]$ProcessId = 1) {
    if ($ProcessId -le 0) { throw 'Missing process data triggered a PID lookup.' }
    return @{ id = $ProcessId; started = 'fixture' }
}
if ((Test-ProcessIdentity ('{}' | ConvertFrom-Json)) -or (Test-ProcessIdentity $null)) {
    throw 'An absent process was considered active.'
}
$path = (Resolve-Path (Join-Path $windows 'launcher/Controller.ps1')).Path
$ast = [Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$null)
foreach ($node in $ast.FindAll({
    param($item)
    $item -is [Management.Automation.Language.FunctionDefinitionAst] -and $item.Name -in 'Set-ResourceJournal','Test-IdleController'
}, $true)) { . ([scriptblock]::Create($node.Extent.Text)) }
function Write-HealthLog {}
function Write-JsonFile($Path, $Value) { $script:journal = $Value | ConvertTo-Json -Depth 12 | ConvertFrom-Json }
$phase = 'stopped'
$previous = @{ backend = $null }
Set-ResourceJournal $phase
if ($null -ne $journal.backend -or -not (Test-IdleController)) { throw 'Idle status did not survive the journal round trip.' }
foreach ($phase in 'running','saving','recovery','interrupted') {
    if (Test-IdleController) { throw "A controller in $phase was treated as idle." }
}
$phase = 'complete'
if (-not (Test-IdleController)) { throw 'A confirmed clean shutdown blocked an update.' }
$unconfirmed = @{ command_id = 'fixture' }
if (Test-IdleController) { throw 'An unconfirmed command was treated as idle.' }
$unconfirmed = $null
$pendingCommand = @{ command_id = 'fixture' }
if (Test-IdleController) { throw 'An unresolved stop was treated as idle.' }
$pendingCommand = $null
$backendProcess = @{ HasExited = $false }
if (Test-IdleController) { throw 'A live backend was treated as idle.' }
Write-Output 'Panel updates during capture and hosting, controller locks, reply loss and idle retirement passed.'
