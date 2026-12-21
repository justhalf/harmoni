# Isolated Windows mutexes and synthetic pipe replies. Never contact a live
# controller, start the Control Panel, or read an operator's settings.
$ErrorActionPreference = 'Stop'
$windows = Join-Path $PSScriptRoot '../../deploy/windows'
. (Join-Path $windows 'launcher/Common.ps1')
. (Join-Path $windows 'installer/Prepare-Upgrade.ps1')
if ($MutexName -cne "Global\GpbbHarmoni-$($Sid.Value)" -or $ControllerMutexName -eq $MutexName -or
    $LegacyPipeName -eq $PipeName -or $LegacyIdentityPath -eq $IdentityPath) {
    throw 'The panel/capture locks must stay shared, with separate controller identities.'
}
$MutexName = 'Local\HarmoniFixture-' + [Guid]::NewGuid().ToString('N')
$ControllerMutexName = "$MutexName-v2"
$LegacyPipeName = 'old-pipe'
$PipeName = 'current-pipe'
$LegacyIdentityPath = 'old.json'
$IdentityPath = 'current.json'
$requests = [Collections.Generic.List[string]]::new()
function Send-ControlRequest($Action, $Payload, $TimeoutMilliseconds) {
    $requests.Add("$PipeName/$IdentityPath/$Action")
    if ($Action -eq 'status') {
        $id = if ($Scenario -eq 'pending') { [Guid]::NewGuid().ToString('N') } else { [pscustomobject]@{} }
        $phase = if ($Scenario -eq 'pending') { 'stopped' } else { $Scenario }
        return @{ phase = $phase; checking_command_id = $id }
    }
    if ($Action -ne 'retire_if_idle' -or $Scenario -ne 'retire') { throw 'Busy controller.' }
    $release.Set()
    return @{ retiring = $true }
}

function Test-Upgrade([string]$Held, [string]$Scenario, [bool]$Allowed, [string]$Expected) {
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
        try { $upgrade = Open-HarmoniUpgrade 'fixture' }
        catch { if ($Allowed) { throw } }
        if ([bool]$upgrade -ne $Allowed -or ($requests -join ',') -cne $Expected) {
            throw "Unexpected setup decision or pipe request for $Scenario."
        }
        if ($upgrade -and (-not $upgrade.panel -or -not $upgrade.capture -or -not $upgrade.controller)) {
            throw 'Setup proceeded without holding all update locks.'
        }
    } finally {
        Close-HarmoniUpgrade $upgrade
        $release.Set()
        if ($handle) { [void]$worker.EndInvoke($handle) }
        $worker.Dispose()
        $ready.Dispose()
        $release.Dispose()
    }
    foreach ($name in @("$MutexName-Panel", "$MutexName-Capture", $MutexName, $ControllerMutexName)) {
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
foreach ($phase in 'stopped', 'complete', 'running', 'recovery', 'pending') {
    Test-Upgrade $MutexName $phase ($phase -in 'stopped','complete') 'old-pipe/old.json/status'
}
Test-Upgrade $ControllerMutexName 'busy' $false 'current-pipe/current.json/retire_if_idle'
Test-Upgrade $ControllerMutexName 'retire' $true 'current-pipe/current.json/retire_if_idle'

# An empty journal entry from older Windows PowerShell must never query PID 0.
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
$previous = @{ backend = [pscustomobject]@{} }
Set-ResourceJournal $phase
if ($null -ne $journal.backend -or -not (Test-IdleController)) { throw 'Idle status did not survive the journal round trip.' }
$pendingCommand = @{ command_id = 'fixture' }
if (Test-IdleController) { throw 'An unresolved stop was treated as idle.' }
$pendingCommand = $null
$backendProcess = @{ HasExited = $false }
if (Test-IdleController) { throw 'A live backend was treated as idle.' }
Write-Output 'Windows controller update locks, legacy status and idle retirement passed.'
