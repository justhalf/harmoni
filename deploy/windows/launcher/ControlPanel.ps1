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
$menu.BringToFront()
$ui = @{
    status = @{ phase = 'checking' }
    focus = 0
    start_request = 0
    job = $null
    action = ''
    error = ''
    firstLaunch = [bool]$StartHosting
    report = $null
}
$timeline = [Windows.Forms.Panel]::new()
$timeline.AccessibleName = 'KU workflow'
$timeline.AccessibleRole = 'List'
$viewport.Controls.Add($timeline)
$timelineHeading = [Windows.Forms.Label]::new()
$timelineHeading.AutoSize = $true
$timelineHeading.Font = [Drawing.Font]::new('Segoe UI Semibold', 15)
$timeline.Controls.Add($timelineHeading)
$statusHeading = [Windows.Forms.Label]::new()
$compactStatusFont = [Drawing.Font]::new('Segoe UI Semibold', 31)
$wideStatusFont = [Drawing.Font]::new('Segoe UI Semibold', 38)
$statusHeading.AccessibleRole = 'StaticText'
$viewport.Controls.Add($statusHeading)
$instruction = [Windows.Forms.Label]::new()
$instruction.Font = [Drawing.Font]::new('Segoe UI', 17)
$viewport.Controls.Add($instruction)
$feedback = [Windows.Forms.Label]::new()
$viewport.Controls.Add($feedback)
$summary = [Windows.Forms.Label]::new()
$summary.Font = [Drawing.Font]::new('Segoe UI', 16)
$viewport.Controls.Add($summary)
$primary = [Windows.Forms.Button]::new()
$secondary = [Windows.Forms.Button]::new()
$alternate = [Windows.Forms.Button]::new()
foreach ($button in @($primary, $secondary, $alternate)) {
    $button.FlatStyle = 'Flat'
    $button.Font = [Drawing.Font]::new('Segoe UI Semibold', 16)
    $viewport.Controls.Add($button)
}
$stageList = [Collections.Generic.List[object]]::new()
$arrowList = [Collections.Generic.List[object]]::new()
for ($stageIndex = 0; $stageIndex -lt 6; $stageIndex++) {
    $stage = [Windows.Forms.Label]::new()
    $stage.Tag = ''
    $stage.BorderStyle = 'FixedSingle'
    $stage.TextAlign = 'MiddleCenter'
    $stage.AccessibleRole = 'ListItem'
    $stage.Font = [Drawing.Font]::new('Segoe UI Semibold', 11)
    $timeline.Controls.Add($stage)
    $stageList.Add($stage)
    if ($stageIndex -lt 5) {
        $arrow = [Windows.Forms.Label]::new()
        $arrow.TextAlign = 'MiddleCenter'
        $arrow.AccessibleRole = 'None'
        $arrow.Font = [Drawing.Font]::new('Segoe UI Semibold', 25)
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
function Invoke-Controller([string]$Action, $Payload = $null) {
    if ($ui.job) { return }
    $ps = [PowerShell]::Create()
    $command = {
        param($ScriptPath, $Action, $Payload)
        $ErrorActionPreference = 'Stop'
        . $ScriptPath
        Send-ControlRequest $Action $Payload
    }
    [void]$ps.AddScript($command).AddArgument((Join-Path $PSScriptRoot 'Common.ps1')).AddArgument($Action).AddArgument($Payload)
    $ui.action = $Action
    $ui.job = @{ worker = $ps; result = $ps.BeginInvoke() }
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
    if ($live -and $Action -ne 'emergency_end' -and -not $resumeEmergency) {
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
    $continue = 'Keep hosting'
    switch ($Action) {
        'skip_ku2' {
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
        }
        default {
            $body.Text = 'Finish this run, save recordings and close public hosting?'
            $apply = 'Stop Harmoni'
        }
    }
    $confirmation.Controls.Add($body)
    $cancel = Add-SetupButton $confirmation $continue 22 130 155
    $submit = Add-SetupButton $confirmation $apply 190 130 370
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
        if ($route) { $text += "$role - local $($route.local), public $($route.public)" }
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
    $writeReport = {
        try {
            [void][IO.Directory]::CreateDirectory($directory)
            [IO.File]::WriteAllLines($savedPath, [string[]]@($short, $record.details, $note.Text))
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
    $image = Join-Path ([IO.Path]::GetTempPath()) ("harmoni-" + [Guid]::NewGuid().ToString('N') + '.png')
    try {
        $helper = Start-AudioHelper 'qr' @{ file = $image; message = $short }
        try {
            if ($helper.WaitForExit(5000) -and $helper.ExitCode -eq 0 -and (Test-Path -LiteralPath $image -PathType Leaf)) {
                $picture.Image = [Drawing.Image]::FromFile($image)
                $reportState.Text = 'Ready to send on your phone. Scan, choose the maintainer chat, review the message and send.'
            } elseif (-not $helper.HasExited) { $helper.Kill(); $helper.WaitForExit() }
        } finally { $helper.Dispose() }
    } catch { }
    try { [void]$report.ShowDialog($form) }
    finally {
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
function Add-MenuAction($Parent, [string]$Name, [scriptblock]$Handler) {
    $item = $Parent.DropDownItems.Add($Name)
    $item.Add_Click($Handler)
}
$maintenance = $menu.Items.Add('Maintenance')
Add-MenuAction $maintenance 'Set Harmoni access and recordings' { Show-BoothSettings }
Add-MenuAction $maintenance 'Configure audio input' { Show-AudioSetup }
Add-MenuAction $maintenance 'Replace Cloudflare tunnel token' { Show-ConnectorSetup }
Add-MenuAction $maintenance 'Repair installation' {
    if ($ui.status.phase -notin @('stopped', 'complete')) {
        [void][Windows.Forms.MessageBox]::Show('Stop Harmoni before repairing the installation.')
        return
    }
    $installedSetup = Join-Path $InstallRoot 'deploy/windows/installer/Install-Harmoni.ps1'
    Start-Process -FilePath $PowerShellPath -ArgumentList ('-NoProfile -STA -ExecutionPolicy RemoteSigned -File "{0}" -InstallAction Repair' -f $installedSetup)
}
Add-MenuAction $maintenance 'Test locally' { Invoke-Controller 'local_routes' }
Add-MenuAction $maintenance 'Validate site routes' { Invoke-Controller 'routes' }
Add-MenuAction $maintenance 'Retry public connector' { Invoke-Controller 'retry_connector' }
Add-MenuAction $maintenance 'Open recording folder in File Explorer' {
    try { Open-RecordingDirectory (Get-RecordingDirectory $site (Read-JsonFile $PrivateSettings)) }
    catch { [void][Windows.Forms.MessageBox]::Show($_.Exception.Message) }
}
Add-MenuAction $maintenance 'Use local Admin' { Open-Admin -Local }
$diagnostics = $menu.Items.Add('Diagnostics')
Add-MenuAction $diagnostics 'Run health checks' { Invoke-Controller 'routes' }
Add-MenuAction $diagnostics 'Show component status' { Show-ComponentStatus }
Add-MenuAction $diagnostics 'View recent logs' { Show-RecentLogs }
Add-MenuAction $diagnostics 'Open saved reports' {
    $reports = Join-Path $OperatorRoot 'reports'
    if (Test-Path -LiteralPath $reports) { Start-Process -FilePath $reports }
    else { [void][Windows.Forms.MessageBox]::Show('No saved reports.') }
}
$help = $menu.Items.Add('Help')
Add-MenuAction $help 'Report a problem' { Show-ProblemReport }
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

function Show-Status {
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
            if ($ui.status.routes.admin.public -eq 'unavailable') {
                $third = 'Use local Admin'; $thirdAction = 'local'
            }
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
    if ($ui.job -and $ui.action -notin @('status', 'routes')) {
        $head = if ($ui.action -eq 'start') { 'Starting Harmoni' } else { 'Finishing recording work' }
        $next = 'Keep this PC on while Harmoni checks the results.'
    }

    $availableWidth = $viewport.ClientSize.Width - 32
    $narrow = $availableWidth -le 680
    $sideBySide = $availableWidth -ge 870
    $timelineHeight = if ($narrow) { 54 + 92 * $stages.Count } else { 133 }
    $statusY = if ($narrow) { 17 } else { $timelineHeight + 24 }
    $controlWidth = if ($sideBySide) { [int]($availableWidth * 0.57) } else { $availableWidth }
    $height = if ($narrow) { 57 } else { 64 }
    $statusHeading.Font = if ($narrow) { $compactStatusFont } else { $wideStatusFont }
    $statusHeading.Text = $head
    $statusHeading.SetBounds(16, $statusY, $controlWidth, $(if ($narrow) { 88 } else { 101 }))
    $instruction.Text = $next
    $instruction.SetBounds(16, ($statusY + 104), $controlWidth, 110)
    $actionY = $statusY + 219
    foreach ($entry in @(@($primary, $main, $mainAction), @($secondary, $second, $secondAction), @($alternate, $third, $thirdAction))) {
        $button, $caption, $action = $entry
        $button.Visible = [bool]$caption
        $button.Text = $caption
        $button.Tag = $action
        $button.Enabled = -not ($ui.job -and $ui.action -ne 'status')
        if ($caption) {
            $button.SetBounds(16, $actionY, $controlWidth, $height)
            $actionY += $height + 9
        }
    }
    $feedback.Text = if ($ui.error) { $ui.error } elseif ($phase -eq 'running') { $ui.status.error } else { '' }
    $feedback.SetBounds(16, $actionY, $controlWidth, 53)
    $summaryX = if ($sideBySide) { $controlWidth + 37 } else { 16 }
    $summaryY = if ($sideBySide) { $statusY } else { $actionY + 61 }
    $summaryWidth = if ($sideBySide) { $availableWidth - $controlWidth - 19 } else { $availableWidth }
    $rows = @()
    if ($state) {
        foreach ($recording in @($state.recordings)) {
            $matchingService = $state.services | Where-Object { $_.service_id -eq $recording.service_id } | Select-Object -First 1
            $recordingName = if ($recording.service_name) { $recording.service_name } elseif ($matchingService.name) { $matchingService.name } else { $name }
            $outcome = switch ($recording.state) {
                'recording' { 'Capturing' }
                'ready' { 'Saved' }
                'finalizing' { 'Saving' }
                'failed' { 'Needs recovery' }
                'recoverable' { 'Raw retained' }
                default { $recording.state }
            }
            if ($outcome) { $rows += "$recordingName recording - $outcome" }
        }
        if ($phase -eq 'running' -and $name -eq 'KU1' -and $state.state -eq 'ended' -and $stages.Count -eq 6 -and -not $state.service_day.closed_at) { $rows += 'KU2 - Awaiting start' }
        if ($phase -eq 'running') {
            foreach ($role in @('viewer', 'admin', 'verifier')) { $rows += "Public $role - $($ui.status.routes.$role.public)" }
        }
        if ($state.handoff.text) { $rows += "Hosted transcript - $($state.handoff.text)" }
        if ($state.handoff.eligibility) { $rows += "Hosted reader access - $($state.handoff.eligibility)" }
        if ($state.handoff.audio) { $rows += "Hosted verifier clips - $($state.handoff.audio)" }
    }
    $summary.Text = $rows -join "`r`n`r`n"
    $summary.Visible = $rows.Count -gt 0
    $summary.SetBounds($summaryX, $summaryY, $summaryWidth, [Math]::Max(45, 60 * $rows.Count))
    $timelineY = if ($narrow) { $summaryY + $summary.Height + 15 } else { 15 }
    $timeline.SetBounds(16, $timelineY, $availableWidth, $timelineHeight)
    $timelineHeading.Text = if ($phase -eq 'complete') { "$workflow - Run complete" } else { $workflow }
    $timelineHeading.Location = [Drawing.Point]::new(0, 0)
    $arrowWidth = 32
    $cardWidth = [int](($availableWidth - $arrowWidth * ($stages.Count - 1)) / $stages.Count)
    for ($i = 0; $i -lt $stageList.Count; $i++) {
        $stage = $stageList[$i]
        $stage.Visible = $i -lt $stages.Count
        if ($i -ge $stages.Count) { continue }
        $flag, $glyph = if ($i -eq $current) { 'Now', [char]0x25CF } elseif ($i -lt $current) { 'Done', [char]0x2713 } else { 'Upcoming', [char]0x25CB }
        if ($phase -eq 'complete' -and $i -eq 4 -and $stages.Count -eq 6 -and $name -eq 'KU1') {
            if ($ui.status.completed_command -eq 'skip_ku2') { $flag, $glyph = 'Skipped', [char]0x21B7 }
            else { $flag, $glyph = 'Unrun', '-' }
        }
        $performed = @($state.services | Where-Object { $_.state -in @('live', 'ending', 'ended', 'interrupted') }).Count
        if ($phase -eq 'complete' -and $performed -eq 0 -and $i -ge 2 -and $i -lt ($stages.Count - 1)) {
            $flag, $glyph = 'Unrun', '-'
        }
        if ($phase -eq 'complete' -and $ui.status.completed_command -eq 'emergency_end' -and $i -eq $servicePosition) {
            $flag, $glyph = 'Interrupted', [char]0x25CF
        }
        $stage.Text = "$glyph $flag`r`n$($stages[$i])"
        $stage.AccessibleName = "$($i + 1) of $($stages.Count), $($stages[$i]), $flag"
        $stage.ForeColor = if ($i -eq $current) { $palette.link } else { $palette.text }
        $stage.BackColor = if ($i -eq $current) { $palette.field } else { $palette.surface }
        if ($narrow) { $stage.SetBounds(0, (36 + 92 * $i), $availableWidth, 58) }
        else { $stage.SetBounds(($i * ($cardWidth + $arrowWidth)), 40, $cardWidth, 81) }
    }
    for ($i = 0; $i -lt $arrowList.Count; $i++) {
        $arrow = $arrowList[$i]
        $arrow.Visible = $i -lt ($stages.Count - 1)
        $arrow.Text = [string][char]$(if ($narrow) { 0x2193 } else { 0x2192 })
        $arrow.ForeColor = $palette.link
        if ($narrow) { $arrow.SetBounds(0, (92 + 92 * $i), $availableWidth, 34) }
        else { $arrow.SetBounds(($cardWidth + $i * ($cardWidth + $arrowWidth)), 48, $arrowWidth, 63) }
    }
    $viewport.BackColor = $palette.canvas
    $viewport.ForeColor = $palette.text
    $summary.BackColor = $palette.surface
    $timelineHeading.ForeColor = $palette.text
    $feedback.ForeColor = $palette.fault
    $primary.BackColor = $palette.primary
    $primary.ForeColor = $palette.'on-primary'
    foreach ($button in @($secondary, $alternate)) { $button.BackColor = $palette.surface; $button.ForeColor = $palette.text }
}

foreach ($button in @($primary, $secondary, $alternate)) {
    $button.Add_Click({
        param($Sender, $Event)
        switch ($Sender.Tag) {
            'admin' { Open-Admin }
            'local' { Open-Admin -Local }
            'start' { Invoke-Controller 'start' }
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

$poll = [Windows.Forms.Timer]::new()
$poll.Interval = 1500
$poll.Add_Tick({
    if ($ui.job -and $ui.job.result.IsCompleted) {
        $finished = $ui.job
        $ui.job = $null
        try {
            $result = @($finished.worker.EndInvoke($finished.result)) | Select-Object -Last 1
            if ($finished.worker.HadErrors) { throw $finished.worker.Streams.Error[0].Exception.GetBaseException().Message }
            if (-not $result) { throw 'The local controller is unavailable.' }
            $ui.status = $result
            if ($ui.status.error -and (-not $ui.report -or $ui.report.run -ne $result.snapshot.run_id -or $ui.report.resolved)) {
                $ui.report = New-SupportReport $ui.action $ui.status.error
            } elseif ($ui.report -and $ui.action -in @($ui.report.action, 'routes', 'retry_connector') -and $ui.action -ne 'status') {
                $ui.report.resolved = -not $result.error
                $ui.report.retry = "Latest $($ui.action) check: Admin local $($result.routes.admin.local), public $($result.routes.admin.public)."
            }
            if ($ui.action -ne 'status') { $ui.error = '' }
            if ($ui.action -eq 'local_routes') { Show-ComponentStatus }
            if ($ui.status.focus_request -gt $ui.focus) {
                $ui.focus = $ui.status.focus_request
                if ($form.WindowState -eq 'Minimized') { $form.WindowState = 'Normal' }
                $form.Activate()
            }
            if ($ui.action -eq 'start' -and $ui.status.phase -eq 'running') { Open-Admin }
            if ($ui.status.start_request -gt $ui.start_request) {
                $ui.start_request = $ui.status.start_request
                if ($ui.status.phase -in @('stopped', 'complete')) { Invoke-Controller 'start' }
            }
            if ($ui.firstLaunch) {
                $ui.firstLaunch = $false
                if ($ui.status.phase -in @('stopped', 'complete')) { Invoke-Controller 'start' }
            }
        } catch {
            $ui.status.fresh = $false
            $failure = $_.Exception.GetBaseException().Message
            if ($ui.action -ne 'status') { $ui.error = $failure }
            if (-not $ui.report -or $ui.report.resolved -or ($ui.action -ne 'status' -and $ui.report.action -ne $ui.action)) {
                $ui.report = New-SupportReport $ui.action $failure
            } else { $ui.report.retry = "The latest $($ui.action) check was unconfirmed." }
        }
        finally { $finished.worker.Dispose() }
    }
    if (-not $ui.job) { Invoke-Controller 'status' }
    Show-Status
})
$form.Add_Resize({ Show-Status })
$form.Add_Shown({ Show-Status; Invoke-Controller 'status'; $poll.Start() })
try { [void]$form.ShowDialog() }
finally {
    $poll.Dispose()
    $form.Dispose()
    $compactStatusFont.Dispose()
    $wideStatusFont.Dispose()
    $uiMutex.ReleaseMutex()
    $uiMutex.Dispose()
}
