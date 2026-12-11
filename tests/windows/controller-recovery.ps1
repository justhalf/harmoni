# Exercise controller decisions without opening WinForms, starting a service or acquiring a device.
$ErrorActionPreference = 'Stop'
$launcher = Join-Path $PSScriptRoot '../../deploy/windows/launcher'
$tested = @('Start-PublicConnector', 'Check-ExitedRuntime', 'New-SupportReport', 'Confirm-Stop', 'Check-Routes', 'Write-HealthLog', 'Get-Palette')
foreach ($file in @('Controller', 'ControlPanel')) {
    $scriptPath = (Resolve-Path (Join-Path $launcher "$file.ps1")).Path
    $ast = [Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$null, [ref]$null)
    foreach ($node in $ast.FindAll({
        param($item)
        $item -is [Management.Automation.Language.FunctionDefinitionAst] -and $item.Name -in $tested
    }, $true)) { . ([scriptblock]::Create($node.Extent.Text)) }
}

$profile = @{ connector_service = 'fixture-connector'; nginx_service = 'fixture-nginx'; hosts = @{} }
$failStart = $true
function Get-Service {
    param($Name, $ErrorAction)
    $service = [pscustomobject]@{ Status = 'Stopped'; Name = $Name }
    $service | Add-Member ScriptMethod WaitForStatus {}
    return $service
}
function Start-Service($Name) { if ($failStart) { throw 'Connector offline.' } }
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
$pendingCommand = @{ command = 'emergency_end'; command_id = 'original'; service_id = 'second' }
function Read-Status { return $true }
function Read-Local($Path) {
    if ($Path -cne 'commands/original') { throw 'The controller read a different command receipt.' }
    return @{ status = 'acknowledged' }
}
function Resolve-Command($Request) {
    if ($Request.resume_command_id -cne 'original' -or $Request.command -ne 'drain') { throw 'The original emergency drain was not resumed.' }
    $confirmed.local_safe = $true
    return @{ status = 'acknowledged' }
}
function Stop-OwnedRuntime {}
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
