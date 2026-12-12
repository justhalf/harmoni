# Use the actual panel dispatcher with an isolated worker. No host, devices
# or WinForms event loop are required for these checks.
$ErrorActionPreference = 'Stop'
$path = (Resolve-Path (Join-Path $PSScriptRoot '../../deploy/windows/launcher/ControlPanel.ps1')).Path
$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$errors)
if ($errors.Count) { throw ($errors -join [Environment]::NewLine) }
$functions = @(
    'Get-CommandPayload', 'Invoke-Controller', 'Get-PanelAction', 'Start-NextRequest',
    'Get-ProgressText', 'Resolve-PanelReceipt', 'Get-RouteTime', 'Get-RecordingResult'
)
foreach ($node in $ast.FindAll({
    param($item)
    $item -is [Management.Automation.Language.FunctionDefinitionAst] -and $item.Name -in $functions
}, $true)) { . ([scriptblock]::Create($node.Extent.Text)) }

$sent = [Collections.Generic.List[object]]::new()
function Start-PanelRequest($Request) {
    $sent.Add($Request)
    $ui.job = $Request
}
function Show-Status {}

foreach ($probe in @('status','routes')) {
    $sent.Clear()
    $ui = @{
        status = @{ phase = 'running'; snapshot = @{ run_id = 'fixture'; service_id = 'one'; sequence = 4 } }
        job = @{ action = $probe; background = $true }
        nextPoll = [DateTime]::MinValue
        nextRoutes = [DateTime]::MinValue
    }
    $payload = Get-CommandPayload
    Invoke-Controller 'skip_ku2' $payload
    if ((Get-PanelAction) -ne 'skip_ku2' -or $sent.Count) { throw 'A confirmed action did not wait for the probe.' }
    Invoke-Controller 'skip_ku2' (Get-CommandPayload)
    if ($ui.queued.payload.command_id -cne $payload.command_id) { throw 'A duplicate displaced the original confirmation.' }

    # A new Admin session began during the probe. Controller will reject the
    # original KU1 request. The panel must never rebase it onto KU2.
    $ui.status.snapshot = @{ run_id = 'fixture'; service_id = 'two'; sequence = 6 }
    $ui.job = $null
    Start-NextRequest
    Start-NextRequest
    if ($sent.Count -ne 1 -or $sent[0].action -ne 'skip_ku2' -or
        $sent[0].payload.command_id -cne $payload.command_id -or
        $sent[0].payload.service_id -cne 'one' -or $sent[0].payload.expected_sequence -ne 4) {
        throw 'The next request was duplicated, preempted or retargeted.'
    }
    $ui.job = $null
    $ui.reconcile = @{ action = 'skip_ku2'; payload = $payload }
    Start-NextRequest
    if ($sent.Count -ne 2 -or $ui.job.action -ne 'status' -or (Get-PanelAction) -ne 'reconcile') {
        throw 'An unconfirmed command must take priority over route checks and must never be resent.'
    }
    Resolve-PanelReceipt @{ last_command_id = $payload.command_id; last_command_error = 'Service changed' }
    if ($ui.reconcile -or $ui.error -ne 'Service changed') { throw 'The stale KU1 command was shown as successful.' }
    $ui.reconcile = @{ payload = $payload }
    Resolve-PanelReceipt @{ last_command_id = 'unrelated' }
    if ($ui.error -notlike 'Could not verify*') { throw 'An unrelated receipt confirmed a stop.' }
    $ui.reconcile = @{ payload = $payload }
    Resolve-PanelReceipt @{ last_command_id = $payload.command_id }
    if ($ui.error -or $ui.reconcile -or $ui.notice -notlike '*confirmed*') { throw 'Missing confirmation after a lost reply.' }
}
foreach ($action in @('start','local_routes','routes','retry_connector','close_day','skip_ku2','emergency_end','drain','retry_export','reconcile')) {
    if (-not (Get-ProgressText $action)) { throw "No progress text for $action." }
}
if ((Get-RouteTime ([DateTimeOffset]::UtcNow.AddMinutes(-3))) -notlike 'Stale*' -or
    (Get-RouteTime ([DateTimeOffset]::UtcNow)) -notlike 'Checked*' -or (Get-RouteTime $null) -ne 'Unchecked') {
    throw 'Public route age was lost.'
}
if ((Get-RecordingResult @{ state = 'failed'; problem = 'missing' }) -ne 'Missing' -or
    (Get-RecordingResult @{ state = 'failed'; problem = 'incomplete' }) -ne 'Incomplete' -or
    (Get-RecordingResult @{ state = 'recoverable'; problem = 'export' }) -notlike 'Raw saved*' -or
    (Get-RecordingResult @{ state = 'ready' }) -ne 'Saved') {
    throw 'The panel conflated missing, damaged, recoverable and saved recordings.'
}
Write-Output 'Control Panel action priority, stale receipts, recording results and route freshness passed.'

# Construct the real controls without running startup, timers, or the message
# loop. Exercise the same layout functions the panel uses after a status poll.
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
$iconPath = Join-Path $PSScriptRoot 'fixture-missing-icon.ico'
$theme = (Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot '../../shared/theme.json')) | ConvertFrom-Json
$appearance = 'Day'
$site = @{ workflow = 'KU' }
$source = [IO.File]::ReadAllText($path)
$start = $source.IndexOf('$form = [Windows.Forms.Form]::new()')
$end = $source.IndexOf('function Get-Palette')
if ($start -lt 0 -or $end -lt $start) { throw 'Could not identify panel control initialization.' }
. ([scriptblock]::Create($source.Substring($start, ($end - $start))))
$layoutNames = @('Get-Palette','Measure-PanelText','Set-PanelLabel','Set-PanelSummary','Set-Timeline','Update-PanelLayout','Show-Status')
foreach ($node in $ast.FindAll({
    param($item)
    $item -is [Management.Automation.Language.FunctionDefinitionAst] -and $item.Name -in $layoutNames
}, $true)) { . ([scriptblock]::Create($node.Extent.Text)) }
try {
    $recording = @{ service_id = 'one'; service_name = 'KU1'; state = 'failed'; problem = 'missing' }
    $ui.status = @{
        phase = 'running'; fresh = $true
        snapshot = @{
            service_name = 'KU2'; state = 'live'; recording_outcomes = @($recording)
            input = @{ signal = 'moving' }; captions = @{ caption_state = 'live' }
        }
        routes = @{ admin = @{ local = 'ready'; public = 'unavailable' } }
    }
    foreach ($width in @(350,1060)) {
        $form.ClientSize = [Drawing.Size]::new($width, 640)
        $form.PerformLayout()
        $ui.error = 'Long recording warning that must remain visible before the next button. ' * 3
        Show-Status
        if ($feedback.Bottom -gt $primary.Top -or $instruction.Bottom -gt $feedback.Top) { throw 'A longer fault overlaps the panel controls.' }
        if ($primary.Tag -ne 'local' -or $alternate.Tag -ne 'report' -or $summaryRows[0].value.Text -ne 'Missing') {
            throw 'A missing KU1 recording lost visibility during KU2.'
        }
        if ($width -eq 350 -and $stageList[1].Top -lt $stageList[0].Bottom) { throw 'Compact stages overlap.' }
    }
    $appearance = 'Night'
    $recording.state = 'recoverable'
    $recording.problem = 'export'
    $recording.retryable = $true
    Show-Status
    if ($alternate.Tag -ne 'retry_export' -or $alternate.Text -ne 'Retry KU1 export') { throw 'KU1 recovery is unavailable during KU2.' }
    $ui.queued = @{ action = 'retry_export' }
    Show-Status
    if ($alternate.Enabled -or $secondary.Enabled -or -not $primary.Enabled) { throw 'A pending command should block duplicates but allow Admin.' }
} finally {
    $form.Dispose()
    $compactStatusFont.Dispose()
    $wideStatusFont.Dispose()
    $resultFont.Dispose()
}
Write-Output 'Control Panel hidden WinForms layout and action checks passed.'
