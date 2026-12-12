[CmdletBinding()]
param([switch]$StartHosting)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Common.ps1')
. (Join-Path $PSScriptRoot 'Settings.ps1')
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[Windows.Forms.Application]::EnableVisualStyles()

$site = Read-JsonFile $ProfilePath
if (-not $site -or -not (Test-Path -LiteralPath $OperatorRoot)) {
    [void][Windows.Forms.MessageBox]::Show('Sign in to the installed AV profile or repair Harmoni from its setup package.', 'GPBB Harmoni')
    return
}
$originalController = Read-JsonFile $IdentityPath
if (-not $originalController -or -not (Test-ProcessIdentity $originalController.process)) {
    $controller = Join-Path $PSScriptRoot 'Controller.ps1'
    Start-Process -FilePath $PowerShellPath -WindowStyle Hidden -ArgumentList ('-NoProfile -ExecutionPolicy RemoteSigned -File "{0}"' -f $controller)
}
$uiMutex = [Threading.Mutex]::new($false, "$MutexName-Panel")
try { $ownsPanel = $uiMutex.WaitOne(0) }
catch [Threading.AbandonedMutexException] { $ownsPanel = $true }
if (-not $ownsPanel) {
    try { [void](Send-ControlRequest 'focus' @{ start = [bool]$StartHosting } 1500) }
    catch {
        if ($StartHosting) {
            [void][Windows.Forms.MessageBox]::Show($_.Exception.Message, 'GPBB Harmoni', 'OK', 'Error')
        }
    } finally { $uiMutex.Dispose() }
    return
}

$iconPath = Join-Path $InstallRoot 'shared/brand/assets/harmoni.ico'
$theme = Read-JsonFile (Join-Path $InstallRoot 'shared/theme.json')
$appearancePath = Join-Path $OperatorRoot 'appearance.json'
$appearance = (Read-JsonFile $appearancePath).mode
if ($appearance -notin @('Day', 'Night', 'System')) { $appearance = 'System' }
$maker = Join-Path $InstallRoot 'release.json'
$release = Read-JsonFile $maker
$form = [Windows.Forms.Form]::new()
$form.Text = 'GPBB Harmoni Control Panel'
$form.AutoScaleMode = 'Dpi'
$form.StartPosition = 'CenterScreen'
$form.ClientSize = [Drawing.Size]::new(1060, 675)
$form.MinimumSize = [Drawing.Size]::new(350, 460)
$form.Font = [Drawing.Font]::new('Segoe UI', 12)
if (Test-Path -LiteralPath $iconPath) { $form.Icon = [Drawing.Icon]::new($iconPath) }
$menu = [Windows.Forms.MenuStrip]::new()
$form.MainMenuStrip = $menu
$form.Controls.Add($menu)
$viewport = [Windows.Forms.Panel]::new()
$viewport.Dock = 'Fill'
$viewport.AutoScroll = $true
$form.Controls.Add($viewport)
$viewport.BringToFront()
# Scroll a single child so repeated status refreshes preserve the scroll offset.
$content = [Windows.Forms.Panel]::new()
$viewport.Controls.Add($content)
$commandItems = [Collections.Generic.List[object]]::new()
$ui = @{
    status = @{ phase = 'checking' }
    focus = 0
    start_request = $null
    job = $null
    queued = $null
    reconcile = $null
    nextRoutes = [DateTime]::UtcNow.AddSeconds(90)
    nextPoll = [DateTime]::MinValue
    nextDraw = [DateTime]::MinValue
    notice = ''
    error = ''
    firstLaunch = [bool]$StartHosting
    report = $null
}
$timeline = [Windows.Forms.Panel]::new()
$timeline.AccessibleName = 'KU workflow'
$timeline.AccessibleRole = 'List'
$content.Controls.Add($timeline)
$timelineHeading = [Windows.Forms.Label]::new()
$timelineHeading.AutoSize = $false
$timelineHeading.Font = [Drawing.Font]::new('Segoe UI Semibold', 15)
$timeline.Controls.Add($timelineHeading)
$statusHeading = [Windows.Forms.Label]::new()
$compactStatusFont = [Drawing.Font]::new('Segoe UI Semibold', 26)
$wideStatusFont = [Drawing.Font]::new('Segoe UI Semibold', 32)
$statusHeading.AccessibleRole = 'StaticText'
$content.Controls.Add($statusHeading)
$instruction = [Windows.Forms.Label]::new()
$instruction.Font = [Drawing.Font]::new('Segoe UI', 17)
$content.Controls.Add($instruction)
$feedback = [Windows.Forms.Label]::new()
$content.Controls.Add($feedback)
$summary = [Windows.Forms.Panel]::new()
$summaryRows = [Collections.Generic.List[object]]::new()
$resultFont = [Drawing.Font]::new('Segoe UI Semibold', 13)
foreach ($label in @($instruction, $statusHeading, $feedback, $timelineHeading)) { $label.UseMnemonic = $false }
$content.Controls.Add($summary)
$primary = [Windows.Forms.Button]::new()
$secondary = [Windows.Forms.Button]::new()
$alternate = [Windows.Forms.Button]::new()
foreach ($button in @($primary, $secondary, $alternate)) {
    $button.FlatStyle = 'Flat'
    $button.Font = [Drawing.Font]::new('Segoe UI Semibold', 16)
    $content.Controls.Add($button)
}
$stageList = [Collections.Generic.List[object]]::new()
$arrowList = [Collections.Generic.List[object]]::new()
for ($stageIndex = 0; $stageIndex -lt 6; $stageIndex++) {
    $stage = [Windows.Forms.Label]::new()
    $stage.UseMnemonic = $false
    $stage.Add_Paint({
        param($Sender, $Event)
        if ($null -eq $Sender.Tag) { return }
        $outline = [Drawing.Pen]::new($Sender.ForeColor, 2)
        $marker = [Drawing.SolidBrush]::new([Drawing.Color]$Sender.Tag)
        try {
            $Event.Graphics.DrawRectangle($outline, 1, 1, ($Sender.Width - 3), ($Sender.Height - 3))
            $Event.Graphics.FillEllipse($marker, [int]($Sender.Width / 2 - 5), 5, 10, 10)
        } finally { $outline.Dispose(); $marker.Dispose() }
    })
    $stage.TextAlign = 'MiddleCenter'
    $stage.AccessibleRole = 'ListItem'
    $stage.Font = [Drawing.Font]::new('Segoe UI Semibold', 11)
    $timeline.Controls.Add($stage)
    $stageList.Add($stage)
    if ($stageIndex -lt 5) {
        $arrow = [Windows.Forms.Label]::new()
        $arrow.TextAlign = 'MiddleCenter'
        $arrow.AccessibleRole = 'None'
        $arrow.Add_Paint({
            param($Sender, $Event)
            $pen = [Drawing.Pen]::new($Sender.ForeColor, 2)
            try {
                $g = $Event.Graphics
                $g.TranslateTransform(($Sender.Width / 2), ($Sender.Height / 2))
                if ($Sender.Width -gt $Sender.Height) { $g.RotateTransform(90) }
                $g.DrawLine($pen, -9, 0, 9, 0)
                $g.DrawLine($pen, 3, -6, 9, 0)
                $g.DrawLine($pen, 3, 6, 9, 0)
            } finally { $pen.Dispose() }
        })
        $timeline.Controls.Add($arrow)
        $arrowList.Add($arrow)
    }
}

function Get-Palette {
    if ([Windows.Forms.SystemInformation]::HighContrast) {
        return @{
            canvas = [Drawing.SystemColors]::Window
            surface = [Drawing.SystemColors]::Window
            field = [Drawing.SystemColors]::Window
            text = [Drawing.SystemColors]::WindowText
            secondary = [Drawing.SystemColors]::WindowText
            primary = [Drawing.SystemColors]::Highlight
            'on-primary' = [Drawing.SystemColors]::HighlightText
            gold = [Drawing.SystemColors]::HighlightText
            link = [Drawing.SystemColors]::HotTrack
            fault = [Drawing.SystemColors]::WindowText
        }
    }
    $mode = $appearance
    if ($mode -eq 'System') {
        $personalization = Get-ItemProperty -LiteralPath 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' -ErrorAction SilentlyContinue
        $flag = $personalization.AppsUseLightTheme
        $mode = if ($flag -eq 0 -and $null -ne $flag) { 'Night' } else { 'Day' }
    }
    $colors = @{}
    foreach ($token in $theme.$mode.PSObject.Properties) {
        $colors[$token.Name] = [Drawing.ColorTranslator]::FromHtml($token.Value)
    }
    return $colors
}

function Open-Admin([switch]$Local) {
    if ($Local -or ($ui.status.routes.admin.local -eq 'ready' -and $ui.status.routes.admin.public -ne 'ready')) {
        Start-Process "http://127.0.0.1:$($site.hosts.admin.local_port)/"
    } else {
        Start-Process "https://$($site.hosts.admin.hostname)/"
    }
}
# A status probe never owns the user's action slot. Keep the confirmed
# payload intact while a probe finishes, including the command ID and sequence.
function Get-PanelAction {
    if ($ui.reconcile) { return 'reconcile' }
    if ($ui.queued) { return $ui.queued.action }
    if ($ui.job -and -not $ui.job.background) { return $ui.job.action }
    return ''
}

function Get-ProgressText([string]$Action) {
    switch ($Action) {
        'start' { 'Starting Harmoni' }
        'local_routes' { 'Checking local sites...' }
        'routes' { 'Checking site routes...' }
        'retry_connector' { 'Retrying public connector...' }
        'skip_ku2' { 'Checking the KU1 finish request...' }
        'close_day' { 'Stopping Harmoni...' }
        'emergency_end' { 'Ending the service and saving audio...' }
        'drain' { 'Retrying recording export...' }
        'retry_export' { "Retrying $($ui.exportName) export..." }
        'reconcile' {
            if ($ui.reconcile.action -eq 'retry_export') { 'Checking export outcome...' }
            else { 'Checking stop outcome...' }
        }
    }
}

function Start-PanelRequest($Request) {
    $ps = [PowerShell]::Create()
    try {
        $command = {
            param($ScriptPath, $Action, $Payload)
            $ErrorActionPreference = 'Stop'
            . $ScriptPath
            Send-ControlRequest $Action $Payload
        }
        [void]$ps.AddScript($command).AddArgument((Join-Path $PSScriptRoot 'Common.ps1')).AddArgument($Request.action).AddArgument($Request.payload)
        $Request.worker = $ps
        $Request.result = $ps.BeginInvoke()
        $ui.job = $Request
    } catch {
        $ps.Dispose()
        $ui.error = "Could not start the $($Request.action) request. Please try again."
    }
}

function Start-NextRequest {
    if ($ui.job) { return }
    if ($ui.queued) {
        $request = $ui.queued
        $ui.queued = $null
        Start-PanelRequest $request
        return
    }
    $now = [DateTime]::UtcNow
    if (-not $ui.reconcile -and $ui.status.phase -eq 'running' -and $now -ge $ui.nextRoutes) {
        $ui.nextRoutes = $now.AddSeconds(90)
        Start-PanelRequest @{ action = 'routes'; background = $true }
    } elseif ($now -ge $ui.nextPoll) {
        $ui.nextPoll = $now.AddMilliseconds(1500)
        Start-PanelRequest @{ action = 'status'; background = $true }
    }
}

function Invoke-Controller([string]$Action, $Payload = $null) {
    if (Get-PanelAction) {
        $ui.error = 'Wait for the current request to finish before taking another action.'
        Show-Status
        return
    }
    $ui.error = ''
    $ui.notice = ''
    if ($Action -eq 'local_routes') { $ui.setup = $null }
    $ui.queued = @{ action = $Action; payload = $Payload; background = $false }
    Start-NextRequest
    Show-Status
}

function Resolve-PanelReceipt($Result) {
    if (-not $ui.reconcile) { return }
    $original = $ui.reconcile
    # The controller handles pipe requests serially, so this status read
    # follows the failed request. Never resubmit an uncertain stop.
    if ($Result.last_command_id -ceq $original.payload.command_id) {
        $ui.error = [string]$Result.last_command_error
        if (-not $ui.error) {
            $ui.notice = if ($original.action -eq 'retry_export') { 'Export request confirmed. Check the recording result.' }
                else { 'Stop request confirmed. Check the host and recording results.' }
        }
    } else {
        $ui.error = "Could not verify the request. $($original.failure) Check the current service before retrying."
    }
    $ui.reconcile = $null
}

function Get-RouteTime($Time) {
    if (-not $Time) { return 'Unchecked' }
    try { $stamp = [DateTimeOffset]$Time } catch { return 'Unchecked' }
    $label = $stamp.ToOffset([TimeSpan]::FromHours(8)).ToString('HH:mm:ss')
    if (([DateTimeOffset]::UtcNow - $stamp).TotalSeconds -gt 120) { return "Stale - $label SGT" }
    return "Checked $label SGT"
}

function Get-RecordingResult($Recording) {
    switch ($Recording.problem) {
        'missing' { return 'Missing' }
        'incomplete' { return 'Incomplete' }
        'export' { return 'Raw saved - export pending' }
    }
    switch ($Recording.state) {
        'recording' { 'Capturing' }
        'ready' { 'Saved' }
        'finalizing' { 'Saving' }
        'failed' { 'Needs recovery' }
        'recoverable' { 'Raw saved' }
        default { 'Pending' }
    }
}

function Show-RecordingDetails {
    $snapshot = $ui.status.snapshot
    $rows = foreach ($outcome in $snapshot.recording_outcomes) {
        "$($outcome.service_name) - $(Get-RecordingResult $outcome)"
        if ($outcome.error) { $outcome.error }
        $files = @($snapshot.recordings | Where-Object { $_.service_id -ceq $outcome.service_id })
        if (-not $files.Count) { '  No file was verified.' }
        foreach ($file in $files) {
            $label = if ($file.artifact) { $file.artifact } else { "Segment $($file.segment_id)" }
            "  $label - $(Get-RecordingResult $file)"
            if ($file.error) { "  $($file.error)" }
        }
        ''
    }
    if (-not $rows) { $rows = 'No service recording was reported for this run.' }
    [void][Windows.Forms.MessageBox]::Show($form, ($rows -join [Environment]::NewLine), 'Recording details')
}


function Get-CommandPayload {
    $state = $ui.status.snapshot
    @{
        run_id = $state.run_id
        expected_sequence = $state.sequence
        service_id = $state.service_id
        command_id = [Guid]::NewGuid().ToString('N')
    }
}
function Confirm-Action([string]$Action) {
    $state = $ui.status.snapshot
    if (-not $ui.status.fresh) {
        $ui.error = 'The last confirmed service remains visible. Refresh local status before stopping.'
        return
    }
    $live = $state.state -in @('starting', 'live', 'reconnecting', 'ending')
    $resumeEmergency = $Action -eq 'drain' -and $ui.status.pending_command.command -eq 'emergency_end'
    if ($live -and $Action -notin @('emergency_end','retry_export') -and -not $resumeEmergency) {
        $guard = New-BoothDialog "$($state.service_name) in progress" 245
        $text = [Windows.Forms.Label]::new()
        $text.Text = "End $($state.service_name) in Admin before stopping Harmoni."
        $text.SetBounds(22, 26, 555, 50)
        $guard.Controls.Add($text)
        $keep = Add-SetupButton $guard 'Keep running' 22 94 130
        $open = Add-SetupButton $guard 'Open Harmoni admin dashboard' 165 94 298
        $keep.Add_Click({ $guard.Close() })
        $open.Add_Click({ Open-Admin; $guard.Close() })
        if ($ui.status.routes.admin.local -eq 'unavailable' -and $ui.status.routes.admin.public -eq 'unavailable') {
            $emergency = Add-SetupButton $guard 'Review emergency stop...' 22 136 255
            $emergency.Add_Click({ $guard.DialogResult = 'Abort' })
        }
        $result = $guard.ShowDialog($form)
        $guard.Dispose()
        if ($result -eq 'Abort') { Confirm-Action 'emergency_end' }
        return
    }
    $payload = Get-CommandPayload
    $confirmation = New-BoothDialog 'Confirm Harmoni action' 265
    $body = [Windows.Forms.Label]::new()
    $body.SetBounds(22, 25, 550, 93)
    $continue = 'Cancel'
    switch ($Action) {
        'retry_export' {
            $target = $state.recording_outcomes | Where-Object { $_.retryable } | Select-Object -First 1
            if (-not $target) { $confirmation.Dispose(); $ui.error = 'Refresh the recording details before retrying.'; return }
            $payload.service_id = $target.service_id
            $ui.exportName = $target.service_name
            $body.Text = "Retry export of the saved raw audio for $($target.service_name)? Hosting stays online. Any live service continues."
            $apply = "Retry $($target.service_name) export"
        }
        'skip_ku2' {
            $continue = 'Keep hosting'
            $body.Text = 'KU1 is ended. Skip KU2 and finish this service day?'
            $apply = 'Skip KU2 and finish'
        }
        'emergency_end' {
            $body.Text = "Both Admin addresses are unavailable. Ending $($state.service_name) here interrupts it and drains its recording. Any later service remains unrun and the service day stays pending."
            $continue = 'Keep running'
            $apply = "End $($state.service_name) and drain recording"
        }
        'drain' {
            $body.Text = 'Retry saving the pending recording for this run. Keep the PC on until Harmoni verifies the result.'
            $apply = 'Retry recording export'
            if ($state.local_safe -or ($resumeEmergency -and $live)) {
                $body.Text = 'Continue the confirmed shutdown and check the recording outcome? Keep this PC on until the host confirms it is safe.'
                $apply = 'Continue recovery'
            }
        }
        default {
            $body.Text = 'Finish this run, save recordings and close public hosting?'
            $apply = 'Stop Harmoni'
        }
    }
    $confirmation.Controls.Add($body)
    $cancel = Add-SetupButton $confirmation $continue 22 130 155
    $submit = Add-SetupButton $confirmation $apply 190 130 370
    $confirmation.CancelButton = $cancel
    $cancel.Add_Click({ $confirmation.Close() })
    $submit.Add_Click({ $confirmation.DialogResult = 'OK' })
    $result = $confirmation.ShowDialog($form)
    $confirmation.Dispose()
    if ($result -eq 'OK') { Invoke-Controller $Action $payload }
}

function Show-ComponentStatus {
    $snapshot = $ui.status.snapshot
    $text = @(
        "Host: $($ui.status.phase)",
        "Last confirmed service: $($snapshot.service_name)",
        "State: $($snapshot.state)",
        "Run: $($snapshot.run_id)",
        "Transition: $($snapshot.sequence)"
    )
    foreach ($role in @('viewer', 'admin', 'verifier')) {
        $route = $ui.status.routes.$role
        if ($route) {
            $text += "$role - local $($route.local), $(Get-RouteTime $route.local_checked_at)"
            $text += "$role - public $($route.public), $(Get-RouteTime $route.public_checked_at)"
        }
    }
    [void][Windows.Forms.MessageBox]::Show(($text -join [Environment]::NewLine), 'Component status')
}

function Show-RecentLogs {
    $window = New-BoothDialog 'Recent Harmoni logs' 465
    $view = Add-SetupControl $window 'TextBox' 'Recent host and route checks (Singapore time)' 16
    $view.Multiline = $true
    $view.ReadOnly = $true
    $view.ScrollBars = 'Vertical'
    $view.SetBounds(22, 48, 555, 300)
    try {
        $lines = foreach ($path in @("$HealthLogPath.previous", $HealthLogPath)) {
            if (Test-Path -LiteralPath $path) { Get-Content -LiteralPath $path -Tail 60 }
        }
        $view.Text = if ($lines) { ($lines | Select-Object -Last 60) -join [Environment]::NewLine }
            else { 'No host or route checks have been recorded yet.' }
    } catch { $view.Text = 'The recent log could not be read. Check the operator folder permissions.' }
    $close = Add-SetupButton $window 'Close' 445 360 132
    $close.Add_Click({ $window.Close() })
    $window.CancelButton = $close
    try { [void]$window.ShowDialog($form) } finally { $window.Dispose() }
}

function New-SupportReport([string]$Action, [string]$Failure) {
    $status = $ui.status
    $service = $status.snapshot.service_name
    if (-not $service) { $service = 'Standby' }
    elseif ($service -notin @('KU1', 'KU2', 'Christmas', 'Maundy Thursday')) { $service = 'Custom service' }
    $time = [DateTimeOffset]::UtcNow.ToOffset([TimeSpan]::FromHours(8)).ToString('dd MMM yyyy HH:mm')
    $routes = foreach ($role in @('admin', 'viewer', 'verifier')) {
        $route = $status.routes.$role
        if ($route) { "$role local $($route.local), public $($route.public)" }
        else { "$role unchecked" }
    }
    # Share only the controller's known, operator-facing outcomes. Arbitrary
    # exception text can contain a private folder, account name or endpoint.
    $reason = switch -Regex ($Failure) {
        '^An existing listener owns' { 'A required port already has a listener.'; break }
        '^The public connector could not start' { 'The public connector could not start.'; break }
        '^Recording export is pending' { 'Recording export needs recovery. Keep the booth PC on.'; break }
        '^The host or service changed' { 'The service changed before the command was confirmed.'; break }
        '^The previous runtime is still closing' { 'The previous runtime is still saving audio.'; break }
        '^A local web route failed' { 'A local web route failed its run or build check.'; break }
        '^The private runtime did not confirm' { 'The local runtime did not confirm readiness.'; break }
        default { if ($Failure) { "The $Action action could not be confirmed." } else { 'Operator requested a check.' } }
    }
    foreach ($outcome in $status.snapshot.recording_outcomes) {
        if ($outcome.problem -in @('missing','incomplete','export')) {
            $label = if ($outcome.service_name -in @('KU1','KU2')) { $outcome.service_name } else { 'Service' }
            $reason += " $label recording needs attention ($($outcome.problem))."
        }
    }
    $id = [Guid]::NewGuid().ToString('N').Substring(0, 8)
    return @{
        id = $id; run = $status.snapshot.run_id; action = $Action; retry = ''; resolved = $false
        message = "GPBB Harmoni - $service - $time SGT - $id. $reason $($routes -join '. ')."
        details = "Host $($status.phase). Last confirmed service state: $($status.snapshot.state). Recording: $($status.snapshot.recording.state). Release: $($release.revision)."
    }
}

function Show-ProblemReport {
    $report = New-BoothDialog 'Report a problem' 625
    $record = $ui.report
    if ($record -and ($record.run -cne $ui.status.snapshot.run_id -or $record.resolved)) { $record = $null }
    if (-not $record) { $record = New-SupportReport 'status' $ui.status.error }
    $short = ($record.message + ' ' + $record.retry).Trim()
    $preview = Add-SetupControl $report 'TextBox' 'Message for maintainer' 12
    $preview.Multiline = $true
    $preview.ReadOnly = $true
    $preview.ScrollBars = 'Vertical'
    $preview.SetBounds(22, 41, 555, 85)
    $preview.Text = $short
    $picture = [Windows.Forms.PictureBox]::new()
    $picture.SetBounds(22, 136, 245, 245)
    $picture.SizeMode = 'Zoom'
    $picture.AccessibleName = 'Scan to prepare the previewed WhatsApp message'
    $report.Controls.Add($picture)
    $reportState = [Windows.Forms.Label]::new()
    $reportState.SetBounds(280, 145, 295, 118)
    $reportState.Text = 'Copy the message or photograph the preview.'
    $report.Controls.Add($reportState)
    $details = Add-SetupButton $report 'Technical details' 280 275 190
    $details.Add_Click({ [void][Windows.Forms.MessageBox]::Show($record.details, 'Technical details') })
    $note = Add-SetupControl $report 'TextBox' 'Local note (optional)' 390
    $note.MaxLength = 180
    $directory = Join-Path $OperatorRoot 'reports'
    $savedPath = Join-Path $directory ($record.id + '.txt')
    $copy = Add-SetupButton $report 'Copy message' 22 474 143
    $copy.Add_Click({ [Windows.Forms.Clipboard]::SetText($short) })
    $save = Add-SetupButton $report 'Save report' 174 474 152
    $open = Add-SetupButton $report 'Open saved report' 335 474 215
    $saved = [Windows.Forms.Label]::new()
    $saved.SetBounds(22, 531, 555, 45)
    $report.Controls.Add($saved)
    $dirty = @{ value = $false }
    $writeReport = {
        try {
            [void][IO.Directory]::CreateDirectory($directory)
            [IO.File]::WriteAllLines($savedPath, [string[]]@($short, $record.details, $note.Text))
            $dirty.value = $false
            $saved.Text = 'Saved on this PC.'
            $open.Enabled = $true
        } catch {
            $saved.Text = 'Could not save. The message is still available to copy or photograph.'
            $open.Enabled = $false
        }
    }
    $save.Add_Click($writeReport)
    $open.Add_Click({ if (Test-Path -LiteralPath $savedPath -PathType Leaf) { Start-Process -FilePath $savedPath } })
    if (Test-Path -LiteralPath $savedPath -PathType Leaf) {
        try { $lines = [IO.File]::ReadAllLines($savedPath); if ($lines.Length -ge 3) { $note.Text = $lines[2] } } catch { }
    }
    & $writeReport
    $note.Add_TextChanged({
        $dirty.value = $true
        $open.Enabled = $false
        $saved.Text = 'Unsaved note. Local only, excluded from the shared message.'
    })
    $report.Add_FormClosing({
        param($Sender, $Event)
        if (-not $dirty.value) { return }
        $choice = [Windows.Forms.MessageBox]::Show($report, 'Save your local note before closing?', 'Unsaved note', 'YesNoCancel')
        if ($choice -eq 'Yes') { & $writeReport; $Event.Cancel = $dirty.value }
        elseif ($choice -eq 'Cancel') { $Event.Cancel = $true }
    })
    # The report, copy action and local note work even if QR generation fails.
    $image = Join-Path ([IO.Path]::GetTempPath()) ("harmoni-" + [Guid]::NewGuid().ToString('N') + '.png')
    $qr = @{ process = $null; deadline = $null }
    $qrTimer = [Windows.Forms.Timer]::new()
    $qrTimer.Interval = 150
    $qrTimer.Add_Tick({
        try {
            if (-not $qr.process) {
                $qr.process = Start-AudioHelper 'qr' @{ file = $image; message = $short }
                $qr.deadline = [DateTime]::UtcNow.AddSeconds(5)
                return
            }
            if (-not $qr.process.HasExited -and [DateTime]::UtcNow -lt $qr.deadline) { return }
            $qrTimer.Stop()
            if (-not $qr.process.HasExited) { $qr.process.Kill() }
            elseif ($qr.process.ExitCode -eq 0 -and (Test-Path -LiteralPath $image -PathType Leaf)) {
                $picture.Image = [Drawing.Image]::FromFile($image)
                $reportState.Text = 'Ready to send on your phone. Scan, choose the maintainer chat, review the message and send.'
                return
            }
        } catch { $qrTimer.Stop() }
        $reportState.Text = 'QR unavailable. Copy the message or photograph the preview.'
    })
    $report.Add_Shown({ $qrTimer.Start() })
    try { [void]$report.ShowDialog($form) }
    finally {
        $qrTimer.Dispose()
        if ($qr.process) {
            try { if (-not $qr.process.HasExited) { $qr.process.Kill() } } catch { }
            $qr.process.Dispose()
        }
        if ($picture.Image) { $picture.Image.Dispose() }
        Remove-Item -LiteralPath $image -ErrorAction SilentlyContinue
        $report.Dispose()
    }
}

function Open-Guide([string]$Name) {
    $path = Join-Path $InstallRoot "help/$Name.html"
    if (Test-Path -LiteralPath $path) { Start-Process -FilePath $path }
    else { [void][Windows.Forms.MessageBox]::Show('The installed guide is missing. Repair Harmoni to restore Help.') }
}
function Add-MenuAction($Parent, [string]$Name, [scriptblock]$Handler, [switch]$Exclusive) {
    $item = $Parent.DropDownItems.Add($Name)
    $item.Add_Click($Handler)
    if ($Exclusive) { $commandItems.Add($item) }
}
$maintenance = $menu.Items.Add('Maintenance')
Add-MenuAction $maintenance 'Booth setup' {
    if ($ui.status.phase -in @('stopped','complete')) { Show-BoothSetup; $ui.setup = $null; Show-Status }
    else { [void][Windows.Forms.MessageBox]::Show('Stop Harmoni before opening booth setup.') }
} -Exclusive
Add-MenuAction $maintenance 'Set Harmoni access and recordings' { Show-BoothSettings; $ui.setup = $null; Show-Status } -Exclusive
Add-MenuAction $maintenance 'Configure audio input' { Show-AudioSetup; $ui.setup = $null; Show-Status } -Exclusive
$tunnelMenu = $maintenance.DropDownItems.Add('Configure tunnel')
$tunnelMenu.Add_Click({ Show-ConnectorSetup; $ui.setup = $null; Show-Status })
$commandItems.Add($tunnelMenu)
Add-MenuAction $maintenance 'Repair installation' {
    if ($ui.status.phase -notin @('stopped', 'complete')) {
        [void][Windows.Forms.MessageBox]::Show('Stop Harmoni before repairing the installation.')
        return
    }
    $installedSetup = Join-Path $InstallRoot 'deploy/windows/installer/Install-Harmoni.ps1'
    Start-Process -FilePath $PowerShellPath -ArgumentList ('-NoProfile -STA -ExecutionPolicy RemoteSigned -File "{0}" -InstallAction Repair' -f $installedSetup)
} -Exclusive
Add-MenuAction $maintenance 'Test locally' { Invoke-Controller 'local_routes' } -Exclusive
Add-MenuAction $maintenance 'Validate site routes' { Invoke-Controller 'routes' } -Exclusive
Add-MenuAction $maintenance 'Retry public connector' { Invoke-Controller 'retry_connector' } -Exclusive
Add-MenuAction $maintenance 'Open recording folder in File Explorer' {
    try { Open-RecordingDirectory (Get-RecordingDirectory $site (Read-JsonFile $PrivateSettings)) }
    catch { [void][Windows.Forms.MessageBox]::Show($_.Exception.Message) }
}
Add-MenuAction $maintenance 'Use local Admin' { Open-Admin -Local }
$diagnostics = $menu.Items.Add('Diagnostics')
Add-MenuAction $diagnostics 'Run health checks' { Invoke-Controller 'routes' } -Exclusive
Add-MenuAction $diagnostics 'Show component status' { Show-ComponentStatus }
Add-MenuAction $diagnostics 'Recording details' { Show-RecordingDetails }
Add-MenuAction $diagnostics 'View recent logs' { Show-RecentLogs }
Add-MenuAction $diagnostics 'Open saved reports' {
    $reports = Join-Path $OperatorRoot 'reports'
    if (Test-Path -LiteralPath $reports) { Start-Process -FilePath $reports }
    else { [void][Windows.Forms.MessageBox]::Show('No saved reports.') }
}
$help = $menu.Items.Add('Help')
Add-MenuAction $help 'Report a problem' { Show-ProblemReport }
Add-MenuAction $help 'Windows setup' { Open-Guide 'windows-setup' }
Add-MenuAction $help 'KU quick guide' { Open-Guide 'ku-quick-guide' }
Add-MenuAction $help 'Troubleshooting' { Open-Guide 'troubleshooting' }
Add-MenuAction $help 'Maintainer runbook' { Open-Guide 'maintainer-runbook' }
Add-MenuAction $help 'About Harmoni' { [void][Windows.Forms.MessageBox]::Show("GPBB Harmoni $($release.version)`r`nRevision $($release.revision)", 'About Harmoni') }
$themeMenu = $menu.Items.Add('Appearance')
foreach ($choice in @('System', 'Day', 'Night')) {
    $item = $themeMenu.DropDownItems.Add($choice)
    $item.Add_Click({
        param($Sender, $Event)
        $script:appearance = [string]$Sender.Text
        Write-JsonFile $appearancePath @{ mode = $appearance }
        Show-Status
    })
}

function Measure-PanelText([string]$Text, $TextFont, [int]$Width) {
    if (-not $Text) { return 0 }
    $size = [Drawing.Size]::new([Math]::Max(1, $Width), [int]::MaxValue)
    $flags = [Windows.Forms.TextFormatFlags]'WordBreak,NoPrefix,TextBoxControl'
    return [Windows.Forms.TextRenderer]::MeasureText($Text, $TextFont, $size, $flags).Height + 5
}

function Set-PanelLabel($Label, [string]$Text, [int]$X, [int]$Y, [int]$Width) {
    $Label.Text = $Text
    $Label.Visible = [bool]$Text
    $height = Measure-PanelText $Text $Label.Font $Width
    $Label.SetBounds($X, $Y, $Width, $height)
    return $height
}

function Set-PanelSummary($Rows, $Palette, [int]$X, [int]$Y, [int]$Width) {
    while ($summaryRows.Count -lt $Rows.Count) {
        $key = [Windows.Forms.Label]::new()
        $value = [Windows.Forms.Label]::new()
        $key.UseMnemonic = $false
        $value.UseMnemonic = $false
        $value.Font = $resultFont
        $summary.Controls.Add($key)
        $summary.Controls.Add($value)
        $summaryRows.Add(@{ key = $key; value = $value })
    }
    $offset = 0
    for ($i = 0; $i -lt $summaryRows.Count; $i++) {
        $line = $summaryRows[$i]
        if ($i -ge $Rows.Count) {
            $line.key.Visible = $false
            $line.value.Visible = $false
            continue
        }
        $row = $Rows[$i]
        $line.key.ForeColor = $Palette.secondary
        $line.value.ForeColor = if ($row.issue) { $Palette.fault } else { $Palette.text }
        if ($Width -lt 340 * $ui.scale) {
            $offset += 7
            $offset += Set-PanelLabel $line.key $row.name 10 $offset ($Width - 20)
            $offset += Set-PanelLabel $line.value $row.result 10 $offset ($Width - 20)
        } else {
            $split = [int]($Width * 0.49)
            $keyHeight = Set-PanelLabel $line.key $row.name 10 ($offset + 8) ($split - 17)
            $valueHeight = Set-PanelLabel $line.value $row.result $split ($offset + 7) ($Width - $split - 10)
            $offset += [Math]::Max($keyHeight, $valueHeight) + 8
        }
    }
    $summary.Visible = $Rows.Count -gt 0
    $summary.BackColor = $Palette.surface
    $summary.SetBounds($X, $Y, $Width, ($offset + 8))
}

function Set-Timeline($Stages, $Workflow, $Current, $ServicePosition, $Palette, $Narrow, [int]$Width) {
    $snapshot = $ui.status.snapshot
    $phase = $ui.status.phase
    $performed = @($snapshot.services | Where-Object { $_.state -in @('live', 'ending', 'ended', 'interrupted') }).Count
    $title = if ($phase -eq 'complete') { "$Workflow - Run complete" } else { "$Workflow - Step $($Current + 1) of $($Stages.Count)" }
    $titleHeight = Set-PanelLabel $timelineHeading $title 0 0 $Width
    $arrowWidth = [int](27 * $ui.scale)
    $cardWidth = if ($Narrow) { $Width } else { [int][Math]::Floor(($Width - $arrowWidth * ($Stages.Count - 1)) / $Stages.Count) }
    $cardHeight = 0
    for ($i = 0; $i -lt $stageList.Count; $i++) {
        $stage = $stageList[$i]
        $stage.Visible = $i -lt $Stages.Count
        if ($i -ge $Stages.Count) { continue }
        $flag = if ($i -eq $Current) { 'Now' } elseif ($i -lt $Current) { 'Done' } else { 'Upcoming' }
        if ($phase -eq 'complete') {
            if ($i -eq 4 -and $Stages.Count -eq 6 -and $snapshot.service_name -eq 'KU1') {
                $flag = if ($ui.status.completed_command -eq 'skip_ku2') { 'Skipped' } else { 'Unrun' }
            }
            if ($performed -eq 0 -and $i -ge 2 -and $i -lt ($Stages.Count - 1)) { $flag = 'Unrun' }
            if ($ui.status.completed_command -eq 'emergency_end' -and $i -eq $ServicePosition) { $flag = 'Interrupted' }
        }
        $stage.Text = "$flag`r`n$($Stages[$i])"
        $stage.AccessibleName = "$($i + 1) of $($Stages.Count), $($Stages[$i]), $flag"
        $stage.ForeColor = if ($i -eq $Current) { $Palette.link } else { $Palette.text }
        $stage.BackColor = if ($i -eq $Current) { $Palette.field } else { $Palette.surface }
        $stage.Tag = if ($i -eq $Current) { $Palette.gold } else { $null }
        $stage.Padding = [Windows.Forms.Padding]::new(4, 16, 4, 5)
        $measured = Measure-PanelText $stage.Text $stage.Font ($cardWidth - 10)
        $cardHeight = [Math]::Max($cardHeight, [int]($measured + 23))
    }
    $top = $titleHeight + 6
    for ($i = 0; $i -lt $Stages.Count; $i++) {
        $stage = $stageList[$i]
        if ($Narrow) { $stage.SetBounds(0, ($top + ($cardHeight + $arrowWidth) * $i), $cardWidth, $cardHeight) }
        else { $stage.SetBounds(($i * ($cardWidth + $arrowWidth)), $top, $cardWidth, $cardHeight) }
    }
    for ($i = 0; $i -lt $arrowList.Count; $i++) {
        $arrow = $arrowList[$i]
        $arrow.Visible = $i -lt ($Stages.Count - 1)
        $arrow.ForeColor = $Palette.link
        if ($Narrow) { $arrow.SetBounds(0, ($top + $cardHeight + ($cardHeight + $arrowWidth) * $i), $Width, $arrowWidth) }
        else { $arrow.SetBounds(($cardWidth + $i * ($cardWidth + $arrowWidth)), $top, $arrowWidth, $cardHeight) }
    }
    $timelineHeading.ForeColor = $Palette.text
    $timeline.Width = $Width
    $timeline.Height = $stageList[$Stages.Count - 1].Bottom + 3
}


function Update-PanelLayout {
    $palette = Get-Palette
    $state = $ui.status.snapshot
    $phase = $ui.status.phase
    $name = if ($state.service_name) { $state.service_name } else { 'Service' }
    $workflow = if ($site.workflow -eq 'custom') { $site.custom_service } else { 'KU workflow' }
    $stages = @('Start host', 'KU audio input', 'KU1', 'Between services', 'KU2', 'Finish')
    if ($state.service_name -and $state.service_name -notin @('KU1', 'KU2')) { $workflow = $state.service_name }
    if ($workflow -ne 'KU workflow') { $stages = @('Start host', 'Audio input', $workflow, 'Finish') }
    $servicePosition = if ($name -eq 'KU2' -and $stages.Count -eq 6) { 4 } else { 2 }
    $current = 0
    $head = 'Harmoni is stopped'
    $next = 'Start Harmoni when the booth is ready for the service.'
    $main = 'Start Harmoni'
    $mainAction = 'start'
    $second = ''
    $secondAction = ''
    $third = ''
    $thirdAction = ''
    if ($phase -eq 'checking') { $head = 'Checking host'; $next = 'Waiting for the local Control Panel controller.'; $main = '' }
    if ($phase -eq 'running') {
        $head = 'Check KU audio input'
        $next = 'Open Admin. Ask someone to speak and confirm the audio input level before you start captions.'
        $main = 'Open Harmoni admin dashboard'; $mainAction = 'admin'
        $second = 'Stop Harmoni'; $secondAction = 'close_day'
        $current = 1
        if ($state.state -in @('starting', 'live', 'reconnecting', 'ending')) {
            $current = $servicePosition
            $head = "$name in progress"
            $next = 'Monitor captions and the input in Admin. End this service there when it finishes.'
            if (-not $ui.status.fresh) { $next = 'Last confirmed live. Wait for fresh local status before taking action.' }
        } elseif ($state.state -eq 'ended') {
            $current = $stages.Count - 1
            $head = "$name ended"
            $next = 'Stop Harmoni to finish the day and check recording and archive results.'
            $main = 'Stop Harmoni'; $mainAction = 'close_day'
            $second = 'Open Harmoni admin dashboard'; $secondAction = 'admin'
            if ($name -eq 'KU1' -and $stages.Count -eq 6 -and -not $state.service_day.closed_at) {
                $current = 3
                $head = 'Between services'
                $next = 'Start KU2 from Admin when it actually begins. If KU1 was the only service today, finish here.'
                $main = 'Open Harmoni admin dashboard'; $mainAction = 'admin'
                $second = 'Finish after KU1'; $secondAction = 'skip_ku2'
            }
        } elseif ($state.state -eq 'interrupted') {
            $head = "$name was interrupted"
            $next = 'Check its recording and reconcile the service day with a maintainer.'
        }
        if ($ui.status.routes.admin.local -eq 'ready' -and $ui.status.routes.admin.public -ne 'ready') {
            if ($mainAction -eq 'admin') { $main = 'Open local Admin'; $mainAction = 'local' }
            if ($secondAction -eq 'admin') { $second = 'Open local Admin'; $secondAction = 'local' }
        }
        if ($ui.status.error) {
            $third = 'Retry public connector'; $thirdAction = 'retry_connector'
        }
    }
    if ($phase -eq 'recovery') {
        $current = $stages.Count - 1
        $head = 'Recording needs attention'
        $next = 'Keep the booth PC on until Harmoni verifies the recording outcome.'
        $main = 'Retry recording export'; $mainAction = 'drain'
        $second = 'Report a problem'; $secondAction = 'report'
    }
    if ($phase -eq 'interrupted') {
        $head = 'Host interrupted'
        $next = 'Keep the PC on. Ask a maintainer to reconcile the last service and check its recording.'
        $main = 'Report a problem'; $mainAction = 'report'
        $second = 'Start a recovery run'; $secondAction = 'recover'
    }
    if ($phase -eq 'complete') {
        $current = $stages.Count
        $head = 'Safe to shut down'
        $next = 'The managed processes are stopped. Check the service recordings and archive status before leaving.'
        if ($ui.status.completed_command -eq 'emergency_end') {
            $next = "$name was interrupted and its recording was checked. Reconcile the service day separately."
        }
        $main = 'Start Harmoni'; $mainAction = 'start'
        $second = 'Open recordings'; $secondAction = 'recordings'
    }
    $outcomes = @($state.recording_outcomes | Where-Object { $_.service_id })
    $failed = $outcomes | Where-Object { $_.problem -in @('missing','incomplete') -or $_.state -eq 'failed' } | Select-Object -First 1
    $retry = $outcomes | Where-Object { $_.retryable } | Select-Object -First 1
    $fault = ''
    if ($phase -in @('running', 'recovery')) {
        if ($failed) {
            $fault = "$($failed.service_name) recording is $((Get-RecordingResult $failed).ToLowerInvariant()). Keep this PC on. Open Diagnostics > Recording details and report the problem."
        } elseif ($retry) {
            $fault = "$($retry.service_name) export interrupted. Raw audio saved. Keep this PC on."
        }
    }
    if ($phase -eq 'recovery') {
        $emergencyLive = $ui.status.pending_command.command -eq 'emergency_end' -and $state.state -in @('starting','live','reconnecting','ending')
        if ($state.local_safe -or $emergencyLive) {
            $main = 'Continue recovery'; $mainAction = 'drain'
        } elseif (-not $retry) {
            $main = 'Report a problem'; $mainAction = 'report'
            $second = 'Recording details'; $secondAction = 'details'
        }
    }
    if ($phase -eq 'running') {
        if ($retry) {
            $third = "Retry $($retry.service_name) export"
            $thirdAction = 'retry_export'
            if ($current -eq 3) {
                $next = "Retry the $($retry.service_name) export without stopping hosting. Start KU2 from Admin when it begins."
            }
        } elseif ($failed) {
            $third = 'Report a problem'; $thirdAction = 'report'
        }
    }
    if ($phase -eq 'saving') {
        $head = 'Saving recordings'
        $next = 'Keep this PC on until the host confirms shutdown.'
        $main = 'Report a problem'; $mainAction = 'report'
    }
    $setup = $null
    if ($phase -in @('stopped','complete')) {
        $setup = Get-PanelSetup
        $tunnelMenu.Text = if ($setup.tunnel) { 'Replace Cloudflare tunnel token' } else { 'Configure tunnel' }
        if (-not $setup.complete -and $phase -eq 'stopped') {
            $head = 'Continue setting up this PC'
            $next = 'Hosting is stopped. Resume the remaining checks here or return from the Start menu.'
            $main = 'Continue setup'; $mainAction = 'setup'
            if ($setup.canStart) { $second = 'Start Harmoni'; $secondAction = 'start' }
            $third = 'Windows setup guide'; $thirdAction = 'guide'
        }
    }
    $busy = Get-PanelAction
    $routeCheck = $ui.job -and $ui.job.action -eq 'routes'
    if ($busy) {
        $head = Get-ProgressText $busy
        $next = if ($ui.queued) { 'Your request is next. Waiting for the current check to finish.' }
            elseif ($busy -eq 'local_routes') { 'Testing Viewer, Admin and Verifier on this PC.' }
            elseif ($busy -in @('routes','retry_connector') -and $ui.status.routes.admin.local -eq 'ready') { 'Local Admin remains available during the check.' }
            else { 'Keep this PC on while the controller confirms the result.' }
    }
    $ui.scale = [Math]::Max(1.0, ([double]$form.DeviceDpi / 96))
    $availableWidth = [Math]::Max(200, $viewport.ClientSize.Width - 32)
    $narrow = $availableWidth -le (680 * $ui.scale)
    $sideBySide = $availableWidth -ge (870 * $ui.scale)
    Set-Timeline $stages $workflow $current $servicePosition $palette $narrow $availableWidth
    $statusY = if ($narrow) { 15 } else { $timeline.Height + 32 }
    $controlWidth = if ($sideBySide) { [int]($availableWidth * 0.57) } else { $availableWidth }
    $statusHeading.Font = if ($narrow) { $compactStatusFont } else { $wideStatusFont }
    $actionY = $statusY
    $actionY += Set-PanelLabel $statusHeading $head 16 $actionY $controlWidth
    $actionY += 8
    $actionY += Set-PanelLabel $instruction $next 16 $actionY $controlWidth
    $actionY += 10

    $messages = @()
    if ($fault) { $messages += $fault }
    if ($ui.error) { $messages += $ui.error }
    if ($phase -eq 'running' -and $ui.status.error) { $messages += $ui.status.error }
    $feedback.ForeColor = if ($messages.Count) { $palette.fault } else { $palette.secondary }
    if ($ui.notice) { $messages += $ui.notice }
    if ($routeCheck -and -not $busy) { $messages += 'Refreshing site checks...' }
    if ($phase -eq 'running' -and -not $ui.status.fresh) { $messages += 'Status unavailable. Showing the last confirmed result.' }
    $actionY += Set-PanelLabel $feedback ($messages -join [Environment]::NewLine) 16 $actionY $controlWidth
    if ($messages.Count) { $actionY += 10 }
    foreach ($entry in @(@($primary, $main, $mainAction), @($secondary, $second, $secondAction), @($alternate, $third, $thirdAction))) {
        $button, $caption, $action = $entry
        $button.Visible = [bool]$caption
        $button.Text = $caption
        $button.Tag = $action
        $button.Enabled = (-not $busy -or $action -in @('admin','local','report','details','guide','recordings'))
        if ($caption) {
            $height = [Math]::Max([int](55 * $ui.scale), [int](Measure-PanelText $caption $button.Font ($controlWidth - 20)) + 18)
            $button.SetBounds(16, $actionY, $controlWidth, $height)
            $actionY += $height + 9
        }
    }
    foreach ($item in $commandItems) { $item.Enabled = -not $busy }
    $summaryX = if ($sideBySide) { $controlWidth + 37 } else { 16 }
    $summaryY = if ($sideBySide) { $statusY } else { $actionY + 6 }
    $summaryWidth = if ($sideBySide) { $availableWidth - $controlWidth - 21 } else { $availableWidth }
    $rows = @()
    if ($phase -eq 'stopped' -and $setup) {
        $rows = @($setup.rows)
    } elseif ($state) {
        foreach ($outcome in $outcomes) {
            $rows += @{ name = "$($outcome.service_name) recording"; result = (Get-RecordingResult $outcome); issue = ($outcome.state -in @('failed','recoverable')) }
        }
        if ($phase -eq 'running' -and $current -eq 3) { $rows += @{ name = 'KU2'; result = 'Awaiting start' } }
        if ($phase -eq 'complete' -and $ui.status.completed_command -eq 'skip_ku2') { $rows += @{ name = 'KU2'; result = 'Skipped' } }
        $rows += @{ name = 'Host'; result = $phase }
        if ($phase -eq 'running') {
            if ($state.state -in @('starting','live','reconnecting')) {
                $signal = switch ($state.input.signal) {
                    'moving' { 'Signal detected' }
                    'quiet' { 'No signal' }
                    default { 'Input unavailable' }
                }
                $rows += @{ name = 'Audio input'; result = $signal; issue = ($state.input.signal -ne 'moving') }
                $rows += @{ name = 'Captions'; result = $state.captions.caption_state; issue = ($state.captions.caption_state -eq 'reconnecting') }
            }
            foreach ($role in @('viewer', 'admin', 'verifier')) {
                $route = $ui.status.routes.$role
                $age = Get-RouteTime $route.public_checked_at
                $outcome = if ($route.public) { $route.public } else { 'Pending' }
                $rows += @{ name = "Public $role`r`n$age"; result = $outcome; issue = ($outcome -ne 'ready' -or $age -notlike 'Checked*') }
            }
        }
        if ($state.handoff.text) { $rows += @{ name = 'Hosted transcript'; result = $state.handoff.text } }
        if ($state.handoff.eligibility) { $rows += @{ name = 'Hosted reader access'; result = $state.handoff.eligibility } }
        if ($state.handoff.audio) { $rows += @{ name = 'Hosted verifier clips'; result = $state.handoff.audio } }
    }
    Set-PanelSummary $rows $palette $summaryX $summaryY $summaryWidth
    $timelineY = if ($narrow) { $summaryY + $summary.Height + 17 } else { 12 }
    $timeline.Location = [Drawing.Point]::new(16, $timelineY)
    $content.Size = [Drawing.Size]::new(($availableWidth + 32), ([Math]::Max($actionY, [Math]::Max($summary.Bottom, $timeline.Bottom)) + 20))
    $viewport.BackColor = $palette.canvas
    $viewport.ForeColor = $palette.text
    $primary.BackColor = $palette.primary
    $primary.ForeColor = $palette.'on-primary'
    foreach ($button in @($secondary, $alternate)) { $button.BackColor = $palette.surface; $button.ForeColor = $palette.text }
}

function Get-PanelSetup {
    if (-not $ui.setup) {
        try { $ui.setup = Get-BoothSetup }
        catch {
            $ui.setup = @{ rows = @(@{ name = 'Setup'; result = 'Unable to read booth settings'; issue = $true }) }
        }
    }
    return $ui.setup
}

function Show-Status {
    if ($ui.drawing) { return }
    $ui.drawing = $true
    $content.SuspendLayout()
    try { Update-PanelLayout }
    finally {
        $content.ResumeLayout()
        $ui.drawing = $false
    }
}


foreach ($button in @($primary, $secondary, $alternate)) {
    $button.Add_Click({
        param($Sender, $Event)
        switch ($Sender.Tag) {
            'admin' { Open-Admin }
            'local' { Open-Admin -Local }
            'start' { Invoke-Controller 'start' }
            'setup' { Show-BoothSetup; $ui.setup = $null }
            'details' { Show-RecordingDetails }
            'guide' { Open-Guide 'windows-setup' }
            'retry_connector' { Invoke-Controller 'retry_connector' }
            'recover' {
                $question = 'Check the prior recording with a maintainer before beginning another service. Start a fresh standby run to reconcile the interrupted one?'
                if ([Windows.Forms.MessageBox]::Show($question, 'Start a recovery run', 'OKCancel') -eq 'OK') { Invoke-Controller 'start' }
            }
            'report' { Show-ProblemReport }
            'recordings' {
                try { Open-RecordingDirectory (Get-RecordingDirectory $site (Read-JsonFile $PrivateSettings)) }
                catch { $ui.error = $_.Exception.Message }
            }
            default { Confirm-Action $Sender.Tag }
        }
        Show-Status
    })
}

function Complete-PanelRequest {
    $finished = $ui.job
    $action = $finished.action
    if ($action -eq 'local_routes') { $ui.setup = $null }
    $ui.job = $null
    try {
        $result = @($finished.worker.EndInvoke($finished.result)) | Select-Object -Last 1
        if ($finished.worker.HadErrors) { throw $finished.worker.Streams.Error[0].Exception.GetBaseException().Message }
        if (-not $result) { throw 'The local controller is unavailable.' }
        if ($ui.status.phase -eq 'checking') { $ui.error = '' }
        $ui.status = $result
        if ($action -eq 'status') {
            if ($result.checking_command_id -and -not $ui.reconcile) {
                $ui.reconcile = @{ payload = @{ command_id = $result.checking_command_id }; failure = 'The previous command was pending.' }
            }
            if (-not $result.checking_command_id) { Resolve-PanelReceipt $result }
        }
        if ($result.error -and (-not $ui.report -or $ui.report.run -ne $result.snapshot.run_id -or $ui.report.resolved)) {
            $ui.report = New-SupportReport $action $result.error
        } elseif ($ui.report -and $action -in @($ui.report.action, 'routes', 'retry_connector') -and -not $finished.background) {
            $ui.report.resolved = -not $result.error
            $ui.report.retry = "Latest $action check: Admin local $($result.routes.admin.local), public $($result.routes.admin.public)."
        }
        if ($action -in @('start','routes','retry_connector')) { $ui.nextRoutes = [DateTime]::UtcNow.AddSeconds(90) }
        if (-not $finished.background) {
            $ui.notice = switch ($action) {
                'retry_export' { 'Export request confirmed. Check the recording result.' }
                'local_routes' { 'Local checks finished. Review the results in Component status.' }
                'routes' { 'Site checks finished.' }
                default { '' }
            }
        }
        if ($result.focus_request -gt $ui.focus) {
            $ui.focus = $result.focus_request
            if ($form.WindowState -eq 'Minimized') { $form.WindowState = 'Normal' }
            $form.Activate()
        }
        # A counter may predate this instance of the panel. Restoring an old
        # panel after a stop must never replay an earlier desktop Start.
        $fromShortcut = $ui.firstLaunch -or ($null -ne $ui.start_request -and $result.start_request -gt $ui.start_request)
        $ui.start_request = $result.start_request
        $ui.firstLaunch = $false
        if ($fromShortcut -and $result.phase -in @('stopped','complete') -and -not (Get-PanelAction) -and $finished.background -and $form.Enabled) {
            if ((Get-PanelSetup).canStart) { Invoke-Controller 'start' }
            else { $ui.notice = 'Finish setting up this PC before starting.' }
        }
    } catch {
        $ui.status.fresh = $false
        $failure = $_.Exception.GetBaseException().Message
        if ($finished.payload.command_id) {
            $ui.reconcile = @{ action = $action; payload = $finished.payload; failure = $failure }
            $ui.nextPoll = [DateTime]::MinValue
        } elseif (-not $finished.background) {
            $ui.error = $failure
        } elseif ($action -eq 'status' -and $ui.status.phase -eq 'checking') {
            $ui.error = 'Waiting for the local controller. If this continues, reopen the Control Panel.'
        }
        if (-not $ui.report -or $ui.report.resolved -or (-not $finished.background -and $ui.report.action -ne $action)) {
            $ui.report = New-SupportReport $action $failure
        } else { $ui.report.retry = "The latest $action check was unconfirmed." }
        return
    } finally { $finished.worker.Dispose() }
    if ($action -eq 'local_routes') { Show-ComponentStatus }
    if ($action -eq 'start' -and $result.phase -eq 'running') {
        try { Open-Admin } catch { $ui.error = 'The host is running. Open Admin from the Control Panel.' }
    }
}

$poll = [Windows.Forms.Timer]::new()
$poll.Interval = 150
$poll.Add_Tick({
    if ($ui.ticking) { return }
    $ui.ticking = $true
    try {
        $finished = $ui.job -and $ui.job.result.IsCompleted
        if ($finished) { Complete-PanelRequest }
        Start-NextRequest
        if ($finished -or [DateTime]::UtcNow -ge $ui.nextDraw) {
            Show-Status
            $ui.nextDraw = [DateTime]::UtcNow.AddSeconds(2)
        }
    } finally { $ui.ticking = $false }
})
$form.Add_Resize({ Show-Status })
$form.Add_Shown({ Show-Status; Start-NextRequest; $poll.Start() })
$form.Add_FormClosing({
    param($Sender, $Event)
    if ($ui.queued -and $Event.CloseReason -eq 'UserClosing') {
        $ui.notice = 'Wait until your request reaches the controller before closing.'
        $Event.Cancel = $true
        Show-Status
    }
})
try { [void]$form.ShowDialog() }
finally {
    $poll.Dispose()
    if ($ui.job) { $ui.job.worker.Dispose() }
    $form.Dispose()
    $compactStatusFont.Dispose()
    $wideStatusFont.Dispose()
    $resultFont.Dispose()
    $uiMutex.ReleaseMutex()
    $uiMutex.Dispose()
}
