# A05 and B04. Run in a fresh Windows PowerShell process. No installer,
# listener, production mutex, controller, window or installed profile is used.
$ErrorActionPreference = 'Stop'
$windows = (Resolve-Path (Join-Path $PSScriptRoot '../../deploy/windows')).Path

function Read-GuardSource([string]$Path) {
    $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $windows $Path), [ref]$null, [ref]$errors)
    if ($errors) { throw ($errors -join [Environment]::NewLine) }
    return $ast
}

$setup = Read-GuardSource 'installer/Install-Harmoni.ps1'
$panel = Read-GuardSource 'launcher/ControlPanel.ps1'
$controller = Read-GuardSource 'launcher/Controller.ps1'
foreach ($ast in $setup, $panel, $controller) {
    foreach ($node in $ast.FindAll({
        param($item)
        $item -is [Management.Automation.Language.FunctionDefinitionAst] -and $item.Name -in @(
            'Assert-TunnelAvailability','Complete-PanelRequest','Get-PanelAction','Resolve-PanelReceipt','Get-ControllerStatus'
        )
    }, $true)) { . ([scriptblock]::Create($node.Extent.Text)) }
}

# Pass endpoint values explicitly. The default argument would inspect real listeners.
function Set-SetupStep($Text) { $script:step = $Text }
function Test-PortConflict([Net.IPEndPoint[]]$Occupied, [string]$Expected) {
    $other = [Net.IPEndPoint]::new([Net.IPAddress]::Loopback, 18080)
    $script:step = ''
    $failure = ''
    try { Assert-TunnelAvailability -Listeners ($Occupied + $other) }
    catch { $failure = $_.Exception.Message }
    if ($step -cne 'Checking local tunnel connections...' -or
        $failure -cne "Another application is using a required localhost port ($Expected). Close that application and retry setup.") {
        throw "Wrong setup failure for $Expected."
    }
    # Release only the conflicting endpoints, then repeat with an unrelated listener.
    Assert-TunnelAvailability -Listeners @($other)
}
$all = foreach ($port in 8090,80,8080) {
    foreach ($address in [Net.IPAddress]::Loopback,[Net.IPAddress]::IPv6Loopback) {
        $endpoint = [Net.IPEndPoint]::new($address, $port)
        Test-PortConflict @($endpoint) "$port"
        $endpoint
    }
}
Test-PortConflict $all '80, 8080, 8090'
Write-Output 'A05 passed the setup guard for IPv4, IPv6, combined conflicts and a retry with unrelated ports.'

# Isolate just the panel entry guard, before any UI initialization. Run it
# on separate threads because a Windows mutex allows recursive acquisition.
$statements = $panel.EndBlock.Statements
$start = [Array]::IndexOf($statements.Extent.Text, '$uiMutex = [Threading.Mutex]::new($false, "$MutexName-Panel")')
if ($start -lt 0 -or -not $statements[$start + 2].Extent.Text.StartsWith('if (-not $ownsPanel)')) {
    throw 'Could not isolate the panel entry guard.'
}
$guard = $statements[$start..($start + 2)].Extent.Text -join [Environment]::NewLine
$dispatch = $controller.Find({
    param($node)
    $node -is [Management.Automation.Language.SwitchStatementAst] -and $node.Condition.Extent.Text -eq '$request.action'
}, $true)
$clause = $dispatch.Clauses | Where-Object { $_.Item1.Value -eq 'focus' }
if (-not $clause) { throw 'Could not find the controller focus handler.' }
$focus = [scriptblock]::Create(($clause.Item2.Statements.Extent.Text -join [Environment]::NewLine))

# Replace IPC and the window boundary. Use the actual focus counters, status
# serialization fields and panel decision about whether to issue a start.
function Check-ExitedRuntime {}
function Read-Status { $true }
function Get-PanelSetup { @{ canStart = $true } }
function Invoke-Controller($Action) { $commands.Add($Action) }
function Receive-PanelPoll {
    $worker = [pscustomobject]@{ HadErrors = $false; status = Get-ControllerStatus }
    $worker | Add-Member ScriptMethod EndInvoke { $this.status }
    $worker | Add-Member ScriptMethod Dispose {}
    $ui.job = @{ action = 'status'; background = $true; worker = $worker }
    Complete-PanelRequest
}
$commands = [Collections.Generic.List[string]]::new()
$form = [pscustomobject]@{ Enabled = $true; WindowState = 'Normal'; activations = 0 }
$form | Add-Member ScriptMethod Activate { $this.activations++ }
$ui = @{ focus = 0; firstLaunch = $true }
$phase = 'stopped'
$focusRequest = $startRequest = 0
$MutexName = 'Local\HarmoniFixture-' + [Guid]::NewGuid().ToString('N')
. ([scriptblock]::Create($guard))
if (-not $ownsPanel) { throw 'First panel did not acquire its own test lock.' }
try {
    Receive-PanelPoll
    if (($commands -join ',') -cne 'start') { throw 'First shortcut did not request a start.' }
    $runId = 'fixture'
    $confirmed = @{ run_id = $runId; state = 'standby' }
    foreach ($case in 'starting','live','reopen') {
        $phase = if ($case -eq 'starting') { 'starting' } else { 'running' }
        if ($case -eq 'live') { $confirmed.state = 'live'; $confirmed.service_id = 'KU1' }
        $form.WindowState = 'Minimized'
        $requests = [Collections.Generic.List[object]]::new()
        $duplicate = [PowerShell]::Create()
        try {
            [void]$duplicate.AddScript({
                param($MutexName, $StartHosting, $requests)
                function Send-ControlRequest($Action, $Payload, $TimeoutMilliseconds) {
                    $requests.Add(@{ action = $Action; payload = $Payload })
                }
            }).AddArgument($MutexName).AddArgument($case -ne 'reopen').AddArgument($requests)
            [void]$duplicate.AddScript($guard + [Environment]::NewLine + "throw 'Second panel reached initialization.'")
            [void]$duplicate.Invoke()
            if ($duplicate.HadErrors) { throw ($duplicate.Streams.Error -join '; ') }
        } finally { $duplicate.Dispose() }
        $request = $requests[0]
        if ($requests.Count -ne 1 -or $request.action -cne 'focus' -or $request.payload.start -ne ($case -ne 'reopen')) {
            throw "Duplicate shortcut sent an unexpected request during $case."
        }
        $prior = $form.activations
        $null = . $focus
        Receive-PanelPoll
        Receive-PanelPoll
        if ($form.activations -ne $prior + 1 -or $form.WindowState -ne 'Normal' -or
            ($commands -join ',') -cne 'start' -or $ui.status.snapshot.run_id -cne $runId -or
            ($case -ne 'starting' -and $ui.status.snapshot.service_id -cne 'KU1')) {
            throw "Lost focus or restarted the fixture during $case."
        }
    }
    if ($ui.start_request -ne 2 -or $ui.focus -ne 3) { throw 'Incorrect focus or shortcut counters.' }
} finally {
    $uiMutex.ReleaseMutex()
    $uiMutex.Dispose()
}
Write-Output 'B04 passed private mutex contention, focus forwarding, activation requests and start suppression on synthetic polls.'
