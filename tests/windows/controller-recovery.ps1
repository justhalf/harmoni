# Exercise controller decisions without opening WinForms, starting a service or acquiring a device.
$ErrorActionPreference = 'Stop'
& (Join-Path $PSScriptRoot 'booth-archive.ps1')
$launcher = Join-Path $PSScriptRoot '../../deploy/windows/launcher'
$tested = @('Start-PublicConnector', 'Check-ExitedRuntime', 'Get-ControllerStatus', 'New-SupportReport', 'Confirm-Stop', 'Check-Routes', 'Save-LocalCheck', 'Write-HealthLog', 'Get-Palette', 'Test-IdleController')
$tested += 'Write-ControllerStep', 'Stop-OwnedService', 'Stop-HarmoniService', 'Assert-ShutdownRecordings', 'Test-CommandReceipt'
foreach ($file in @('Common', 'Controller', 'ControlPanel', 'PanelCommands')) {
    $scriptPath = (Resolve-Path (Join-Path $launcher "$file.ps1")).Path
    $ast = [Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$null, [ref]$null)
    foreach ($node in $ast.FindAll({
        param($item)
        $item -is [Management.Automation.Language.FunctionDefinitionAst] -and $item.Name -in $tested
    }, $true)) { . ([scriptblock]::Create($node.Extent.Text)) }
}

# Check that progress precedes service waits and a closed panel cannot interrupt cleanup.
& {
    Add-Type -AssemblyName System.ServiceProcess
    $instance = 'fixture'
    $reply = @{ nonce = 'current' }
    $profile = @{ nginx_service = 'fixture-web'; connector_service = 'fixture-tunnel' }
    $script:progressWriter = [IO.StringWriter]::new()
    $calls = [Collections.Generic.List[string]]::new()
    function Get-Service($Name) {
        $service = [pscustomobject]@{ Status = 'Running'; Name = $Name }
        $service | Add-Member ScriptMethod Stop { $calls.Add($this.Name) }
        $service | Add-Member ScriptMethod WaitForStatus {
            if ($script:progressWriter) {
                $frame = $script:progressWriter.ToString() | ConvertFrom-Json
                if ($frame.step -cne 'Waiting for nginx to stop...' -or
                    $frame.identity -ne 'fixture' -or $frame.nonce -ne 'current' -or $null -ne $frame.ok) {
                    throw 'The nginx wait must have a progress message before it blocks.'
                }
            }
        }
        return $service
    }
    Stop-OwnedService $profile.nginx_service
    $script:progressWriter.Dispose()
    Stop-OwnedService $profile.connector_service
    if ($script:progressWriter -or ($calls -join ',') -cne 'fixture-web,fixture-tunnel') {
        throw 'A lost progress pipe disrupted service cleanup.'
    }
}

# Windows PowerShell 5.1 can serialize an empty pipeline as a truthy JSON object.
# Exercise the same JSON boundary as the panel, including a past command.
& {
    $phase = 'stopped'
    function Test-ProcessIdentity { return $false }
    if (-not (Test-IdleController)) { throw 'An idle controller could not retire.' }
    $ownsCapture = $true
    if (Test-IdleController) { throw 'A controller could retire while capturing.' }
    $ownsCapture = $false
    $unconfirmed = $null
    $externalId = [Guid]::NewGuid().ToString('N')
    foreach ($lastCommandId in @($null, $externalId)) {
        $status = Get-ControllerStatus | ConvertTo-Json -Depth 12 -Compress | ConvertFrom-Json
        if ($null -ne $status.checking_command_id) { throw 'An idle controller reported a pending command.' }
    }
    $phase = 'recovery'
    if (Test-IdleController) { throw 'A recovering controller could retire.' }
    $runId = 'fixture-run'
    function Read-Status { return $false }
    # A follow-up drain has its own ID. The panel still tracks the original request.
    $unconfirmed = @{ command = 'drain'; command_id = [Guid]::NewGuid().ToString('N'); run_id = $runId }
    $status = Get-ControllerStatus | ConvertTo-Json -Depth 12 -Compress | ConvertFrom-Json
    if ($status.checking_command_id -cne $externalId) { throw 'An uncertain request lost its external command ID.' }
}

$profile = @{ connector_service = 'fixture-connector'; nginx_service = 'fixture-nginx'; hosts = @{} }
$failStart = $true
function Get-Service {
    param($Name, $ErrorAction)
    $service = [pscustomobject]@{ Status = 'Stopped'; Name = $Name }
    $service | Add-Member ScriptMethod Start { if ($failStart) { throw 'Connector offline.' } }
    $service | Add-Member ScriptMethod WaitForStatus {}
    return $service
}
Start-PublicConnector
if ($startError -notmatch 'Local Admin is available') { throw 'Missing local Admin fallback.' }
$failStart = $false
Start-PublicConnector
if ($startError) { throw 'A successful connector retry retained the error.' }

$backendProcess = @{ HasExited = $true }
$resources = [Collections.Generic.List[string]]::new()
function Stop-OwnedService($Name) { $resources.Add($Name) }
function Release-Capture { $resources.Add('capture') }
function Set-ResourceJournal($State) { $resources.Add($State) }
foreach ($priorPhase in @('running', 'saving', 'recovery')) {
    $phase = $priorPhase
    $resources.Clear()
    Check-ExitedRuntime
    Check-ExitedRuntime
    if (($resources -join ',') -cne 'capture,fixture-connector,fixture-nginx,interrupted' -or $phase -ne 'interrupted') {
        throw "A repeated status check after $priorPhase skipped or duplicated runtime cleanup."
    }
}

$ui = @{ status = @{
    phase = 'running'
    snapshot = @{ service_name = 'Private fixture'; state = 'live'; recording = @{ state = 'recording' } }
    routes = @{ admin = @{ local = 'ready'; public = 'unavailable' } }
} }
$release = @{ revision = 'fixture' }
$report = New-SupportReport 'start' 'Private exception detail'
if ($report.message -notmatch 'SGT' -or $report.message -notmatch 'admin local ready, public unavailable' -or $report.message -match 'Private') {
    throw 'The support handoff omitted the route outcomes or included private details.'
}

$runId = 'fixture-run'
$phase = 'recovery'
$confirmed = @{ sequence = 3; service_id = 'second'; state = 'interrupted'; local_safe = $false }
$pendingCommand = @{ command = 'emergency_end'; command_id = 'original'; service_id = 'second'; run_id = $runId }
$backendProcess = @{ HasExited = $false; ExitCode = 0 }
function Read-Status { return $true }
function Read-Local($Path) {
    if ($Path -cne 'commands/original') { throw 'The controller read a different command receipt.' }
    return @{ status = 'acknowledged'; command_id = 'original'; run_id = $runId; service_id = 'second' }
}
function Resolve-Command($Request) {
    if ($Request.resume_command_id -cne 'original' -or $Request.command -ne 'drain') { throw 'The original emergency drain was not resumed.' }
    $confirmed.local_safe = $true
    return @{ status = 'acknowledged'; command_id = $Request.command_id; run_id = $runId }
}
function Stop-OwnedRuntime { $backendProcess.HasExited = $true }
function Get-PortOwners {}
Confirm-Stop @{ run_id = $runId; expected_sequence = 3; command_id = [Guid]::NewGuid().ToString('N'); service_id = 'second' } 'drain'
if ($phase -ne 'complete' -or $completedCommand -ne 'emergency_end') { throw 'Recording recovery did not complete.' }

$HealthLogPath = Join-Path ([IO.Path]::GetTempPath()) ('harmoni-fixture-' + [Guid]::NewGuid())
$routeResults = @{}
$probes = [Collections.Generic.List[string]]::new()
foreach ($role in @('admin', 'viewer', 'verifier')) {
    $profile.hosts[$role] = @{ local_port = 12345; hostname = 'public.invalid' }
    $routeResults[$role] = @{ local = 'unavailable'; public = 'ready' }
}
function Test-Route($Origin, $Role) { $probes.Add($Origin); return 'ready' }
function Test-AdminAuthentication($Origin) { $probes.Add($Origin); return 'ready' }
try {
    $result = Check-Routes -LocalOnly
    if ($probes.Count -ne 4 -or @($probes | Where-Object { $_ -notlike 'http://127.0.0.1:*' }).Count) {
        throw 'The local check skipped a route or contacted a public host.'
    }
    $lines = @(Get-Content -LiteralPath $HealthLogPath)
    if ($result.viewer.public -ne 'ready' -or $result.admin.local -ne 'ready' -or $lines.Count -ne 3 -or $lines -match 'public.invalid') {
        throw 'The local check lost a confirmed route or recorded unexpected log details.'
    }
    $routeResults = $null
    $result = Check-Routes -LocalOnly | ConvertTo-Json -Depth 6 | ConvertFrom-Json
    if ($null -ne $result.admin.public_checked_at) { throw 'An untested public site received a check time.' }
    & {
        $script:attempts = 0
        $script:publicLogins = 0
        function Test-Route($Origin, $Role) {
            if ($Origin.StartsWith('https:') -and $Role -eq 'admin' -and ++$script:attempts -eq 1) { return 'origin unavailable (502)' }
            return 'ready'
        }
        function Test-AdminAuthentication($Origin) {
            if ($Origin.StartsWith('https:')) { $script:publicLogins++ }
            return 'ready'
        }
        function Start-Sleep($Milliseconds) {}
        $after = Check-Routes -WaitForTunnel
        if ($after.admin.public -ne 'ready' -or $attempts -ne 2 -or $publicLogins -ne 1) {
            throw 'A cold tunnel should retry health and sign in only once.'
        }
    }
    & {
        $OperatorRoot = [IO.Path]::GetTempPath()
        $history = [Collections.Generic.List[object]]::new()
        function Write-JsonFile($Path, $Value) { $history.Add($Value) }
        $checks = Check-Routes -LocalOnly -DeferHistory
        if ($history.Count) { throw 'A temporary check was marked complete before shutdown.' }
        Save-LocalCheck $checks
        $checks.admin.local = 'sign-in needs attention'
        Save-LocalCheck $checks
        Save-LocalCheck $null
        if ($history.Count -ne 3 -or -not $history[0].checked_at -or -not $history[1].failed_at -or
            -not $history[2].failed_at -or $history[1].checked_at -or $history[2].checked_at) {
            throw 'Local check history did not distinguish success, failure and interrupted startup.'
        }
    }
} finally {
    if ([IO.File]::Exists($HealthLogPath)) { [IO.File]::Delete($HealthLogPath) }
}
# Windows can leave the system theme value unset on a new profile.
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
if (-not [Windows.Forms.SystemInformation]::HighContrast) {
    $appearance = 'System'
    $theme = (Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot '../../shared/theme.json')) | ConvertFrom-Json
    function Get-ItemPropertyValue { throw 'The optional registry value is absent.' }
    function Get-ItemProperty { return @{} }
    if ((Get-Palette).canvas -ne [Drawing.ColorTranslator]::FromHtml($theme.Day.canvas)) {
        throw 'A profile without a saved Windows theme did not use the day palette.'
    }
    function Get-ItemProperty { return @{ AppsUseLightTheme = 0 } }
    if ((Get-Palette).canvas -ne [Drawing.ColorTranslator]::FromHtml($theme.Night.canvas)) {
        throw 'A Windows dark-mode profile did not use the night palette.'
    }
}
Write-Output 'Windows controller recovery and Control Panel theme checks passed.'
& (Join-Path $PSScriptRoot 'controller-progress.ps1')
