[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Common.ps1')
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

if ([IO.File]::Exists((Join-Path $MachineRoot 'component-update.json'))) {
    $notice = 'An update is in progress or was interrupted. If setup is still open, wait for it to finish. Otherwise choose Yes to restore the previous files and repair Harmoni.'
    if ([Windows.Forms.MessageBox]::Show($notice, 'GPBB Harmoni update', 'YesNo', 'Warning') -eq 'Yes') {
        $repair = Join-Path $InstallRoot 'deploy/windows/installer/Install-Harmoni.ps1'
        Start-Process -FilePath $PowerShellPath -WindowStyle Hidden -ArgumentList ('-NoProfile -STA -ExecutionPolicy RemoteSigned -File "{0}" -InstallAction Repair' -f $repair)
    }
    return
}
. (Join-Path $PSScriptRoot 'Settings.ps1')
. (Join-Path $PSScriptRoot 'Updates.ps1')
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
    try { [void](Send-ControlRequest 'focus' $null 1500) }
    catch { [void][Windows.Forms.MessageBox]::Show($_.Exception.Message, 'GPBB Harmoni', 'OK', 'Error') }
    finally { $uiMutex.Dispose() }
    return
}

Repair-LegacyStartShortcut
$iconPath = Join-Path $InstallRoot 'shared/brand/assets/harmoni.ico'
$theme = Read-JsonFile (Join-Path $InstallRoot 'shared/theme.json')
$appearancePath = Join-Path $OperatorRoot 'appearance.json'
$appearance = (Read-JsonFile $appearancePath).mode
if ($appearance -notin @('Day', 'Night', 'System')) { $appearance = 'System' }
$maker = Join-Path $InstallRoot 'release.json'
$release = Read-JsonFile $maker
# The actual window belongs to Windows PowerShell, not the shortcut launcher.
# Use system DPI on this UI thread before WinForms creates any controls. A
# host without this API keeps its existing DPI behavior.
$previousDpi = [IntPtr]::Zero
if (-not ('Harmoni.DisplayForm' -as [type])) {
    Add-Type -Path $boothDisplayFile -ReferencedAssemblies 'System.Drawing','System.Windows.Forms'
}
. (Join-Path (Split-Path -Parent $boothDisplayFile) 'PanelLayout.ps1')
$previousDpi = [Harmoni.DisplayForm]::EnableDisplayScaling()
[void][Harmoni.DisplayForm]::SetCurrentProcessExplicitAppUserModelID('GPBB.Harmoni.ControlPanel')
[Windows.Forms.Application]::EnableVisualStyles()
$boothScale = [Harmoni.DisplayForm]::SystemScale()
$form = [Harmoni.DisplayForm]::new($boothScale)
$form.Responsive = $true
$form.AutoScroll = $false
$form.Text = 'GPBB Harmoni Control Panel'
$form.AutoScaleMode = 'None'
$form.StartPosition = 'CenterScreen'
$form.ClientSize = New-BoothSize 1060 675
$form.MinimumSize = New-BoothSize 350 460
$form.Font = $form.Typeface('Segoe UI', 12)
if (Test-Path -LiteralPath $iconPath) { $form.Icon = [Drawing.Icon]::new($iconPath, 64, 64) }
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
# Progress replaces the action column. Keep it in the same scrollable child
# as the timeline and the last confirmed status.
$operation = [Windows.Forms.Panel]::new()
$operation.Visible = $false
$content.Controls.Add($operation)
$operationTitle = [Windows.Forms.Label]::new()
$operationStep = [Windows.Forms.Label]::new()
$operationStep.AccessibleRole = 'StatusBar'
$operationTime = [Windows.Forms.Label]::new()
$operationHint = [Windows.Forms.Label]::new()
foreach ($label in $operationTitle, $operationStep, $operationTime, $operationHint) {
    $label.UseMnemonic = $false
    $label.TextAlign = 'MiddleLeft'
    $operation.Controls.Add($label)
}
$operationTime.TextAlign = 'MiddleRight'
$operationMeter = [Windows.Forms.ProgressBar]::new()
$operationMeter.Style = 'Marquee'
$operationMeter.AccessibleName = 'Harmoni is working'
$operation.Controls.Add($operationMeter)
$operationDelay = [Windows.Forms.Panel]::new()
$operation.Controls.Add($operationDelay)
$operationBar = [Windows.Forms.Panel]::new()
$operationMessage = [Windows.Forms.Label]::new()
$operationMessage.TextAlign = 'MiddleLeft'
$operationMessage.UseMnemonic = $false
$operationRetry = [Windows.Forms.LinkLabel]::new()
$operationRetry.Text = 'Retry'
$operationRetry.AccessibleName = 'Retry status check'
$operationRetry.AccessibleDescription = 'Check the existing request without starting or stopping Harmoni again.'
$operationRetry.LinkBehavior = 'AlwaysUnderline'
$operationRetry.TextAlign = 'MiddleCenter'
$operationRetry.Add_LinkClicked({ Invoke-ProgressRetry })
$operationDelay.Controls.AddRange(@($operationBar,$operationMessage,$operationRetry))
$commandItems = [Collections.Generic.List[object]]::new()
$ui = @{
    status = @{ phase = 'checking' }
    focus = 0
    job = $null
    queued = $null
    reconcile = $null
    transition = $null
    nextRoutes = [DateTime]::UtcNow.AddSeconds(90)
    nextPoll = [DateTime]::MinValue
    nextDraw = [DateTime]::MinValue
    notice = ''
    error = ''
    detailsOpen = $false
    report = $null
}
$stoppedItems = [Collections.Generic.List[object]]::new()
$card = [Windows.Forms.Panel]::new()
$content.Controls.Add($card)
$timeline = [Windows.Forms.Panel]::new()
$timeline.AccessibleName = 'KU workflow'
$timeline.AccessibleRole = 'List'
$content.Controls.Add($timeline)
$header = [Windows.Forms.Panel]::new()
$timeline.Controls.Add($header)
$brand = [Windows.Forms.PictureBox]::new()
$brand.SizeMode = 'Zoom'
$brand.AccessibleName = 'Harmoni'
$brandFile = Join-Path (Split-Path -Parent $boothDisplayFile) '../../../shared/brand/assets/harmoni-lockup-night.png'
if (Test-Path -LiteralPath $brandFile) {
    $logo = [Drawing.Image]::FromFile($brandFile)
    try { $brand.Image = [Drawing.Bitmap]::new($logo) } finally { $logo.Dispose() }
}
$serverLamp = [Windows.Forms.Label]::new()
$serverLamp.TextAlign = 'MiddleLeft'
$serverLamp.AccessibleRole = 'StatusBar'
$timelineHeading = [Windows.Forms.Label]::new()
$timelineHeading.AutoSize = $false
$timelineHeading.TextAlign = 'MiddleLeft'
$header.Controls.AddRange(@($brand,$timelineHeading,$serverLamp))
$statusHeading = [Windows.Forms.Label]::new()
$statusHeading.AccessibleRole = 'StaticText'
$content.Controls.Add($statusHeading)
$instruction = [Windows.Forms.Label]::new()
$content.Controls.Add($instruction)
$feedback = [Windows.Forms.Label]::new()
$content.Controls.Add($feedback)
$routeFeedback = [Windows.Forms.Label]::new()
$content.Controls.Add($routeFeedback)
$summary = [Windows.Forms.Panel]::new()
$summaryStamp = [Windows.Forms.Label]::new()
$summary.Controls.Add($summaryStamp)
$summaryRows = [Collections.Generic.List[object]]::new()
foreach ($label in @($instruction, $statusHeading, $feedback, $timelineHeading)) { $label.UseMnemonic = $false }
$content.Controls.Add($summary)
$startHint = [Windows.Forms.Label]::new()
$skipHint = [Windows.Forms.Label]::new()
$startHint.TextAlign = $skipHint.TextAlign = 'MiddleCenter'
$startHint.Text = 'Admin opens when the server is ready.'
$skipHint.Text = "Only if there$([char]0x2019)s no KU2 today."
$content.Controls.AddRange(@($startHint,$skipHint))
$primary = [Harmoni.ActionButton]::new()
$secondary = [Harmoni.ActionButton]::new()
$alternate = [Harmoni.ActionButton]::new()
$openLocal = [Harmoni.ActionButton]::new()
$recoveryLink = [Harmoni.ActionButton]::new()
$detailsToggle = [Harmoni.ActionButton]::new()
$detailsToggle.Add_Click({ $ui.detailsOpen = -not $ui.detailsOpen; Show-Status })
$indicators = [Windows.Forms.Panel]::new()
$content.Controls.Add($indicators)
$indicatorList = foreach ($index in 0..2) {
    $key = [Windows.Forms.Label]::new()
    $value = [Windows.Forms.Label]::new()
    $value.AccessibleRole = 'StatusBar'
    $key.UseMnemonic = $value.UseMnemonic = $false
    $indicators.Controls.AddRange(@($key,$value))
    @{ key = $key; value = $value }
}
foreach ($button in @($primary, $secondary, $alternate, $openLocal, $recoveryLink, $detailsToggle)) {
    $button.FlatStyle = 'Flat'
    $button.UseMnemonic = $false
    $content.Controls.Add($button)
}
$card.SendToBack()
$publicLinks = [Windows.Forms.Button]::new()
$publicLinks.FlatStyle = 'Flat'
$publicLinks.FlatAppearance.BorderSize = 0
$header.Controls.Add($publicLinks)
$publicLinks.Text = 'Public links'
$publicLinks.Add_Click({ Show-PublicSites })
$stageList = [Collections.Generic.List[object]]::new()
for ($stageIndex = 0; $stageIndex -lt 6; $stageIndex++) {
    $stage = [Harmoni.StageLabel]::new()
    $stage.Number = $stageIndex + 1
    $stage.AccessibleRole = 'ListItem'
    $timeline.Controls.Add($stage)
    $stageList.Add($stage)
}

function Set-PanelDisplay {
    $script:boothScale = $form.LayoutScale
    $form.Font = $form.Typeface('Segoe UI', 12)
    $menu.Font = $form.Typeface('Segoe UI', 10)
    $timelineHeading.Font = $form.Typeface('Segoe UI Semibold', 14)
    $serverLamp.Font = $form.Typeface('Segoe UI Semibold', 13)
    $detailsToggle.Font = $form.Typeface('Segoe UI Semibold', 13)
    $startHint.Font = $form.Typeface('Segoe UI', 14)
    $skipHint.Font = $form.Typeface('Segoe UI', 12)
    foreach ($item in $indicatorList) {
        $item.key.Font = $form.Typeface('Segoe UI', 11)
        $item.value.Font = $form.Typeface('Segoe UI Semibold', 13)
    }
    $script:compactStatusFont = $form.Typeface('Segoe UI Semibold', 26)
    $script:wideStatusFont = $form.Typeface('Segoe UI Semibold', 32)
    $instruction.Font = $form.Typeface('Segoe UI', 17)
    $operationHint.Font = $form.Typeface('Segoe UI Semibold', 12)
    $operationRetry.Font = $form.Typeface('Segoe UI Semibold', 13)
    $operationMessage.Font = $form.Typeface('Segoe UI', 13)
    $operationTime.Font = $form.Typeface('Segoe UI', 11)
    $summaryStamp.Font = $form.Typeface('Segoe UI', 10)
    $script:resultFont = $form.Typeface('Segoe UI Semibold', 13)
    $script:stageStatusFont = $form.Typeface('Segoe UI', 9)
    foreach ($button in @($primary, $secondary, $alternate, $openLocal)) { $button.Font = $form.Typeface('Segoe UI Semibold', 16) }
    $publicLinks.Font = $form.Typeface('Segoe UI Semibold', 12)
    foreach ($stage in $stageList) { $stage.ScaleFactor = $boothScale }
    foreach ($item in $primary,$secondary,$alternate,$openLocal,$recoveryLink,$detailsToggle) { $item.ScaleFactor = $boothScale }
    foreach ($row in $summaryRows) {
        $row.value.Font = $resultFont
        $row.dot.Font = $form.Typeface('Segoe UI Symbol', 10)
    }
}
Set-PanelDisplay
$form.Add_LayoutScaleChanged({ Set-PanelDisplay; Show-Status })

function Get-Palette {
    if ([Windows.Forms.SystemInformation]::HighContrast) {
        return @{
            masthead = [Drawing.SystemColors]::Window
            'on-masthead' = [Drawing.SystemColors]::WindowText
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
            live = [Drawing.SystemColors]::WindowText
            caution = [Drawing.SystemColors]::WindowText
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
    try {
        if ($Local) {
            Start-Process "http://127.0.0.1:$($site.hosts.admin.local_port)/"
        } else {
            Start-Process "https://$($site.hosts.admin.hostname)/"
        }
    } catch {
        $ui.error = 'Windows could not open the default browser. Copy the Admin address from Public links.'
        Show-Status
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
        'start' { 'Starting Harmoni...' }
        'local_routes' { 'Checking local sites...' }
        'routes' { 'Checking site routes...' }
        'retry_connector' { 'Retrying public connector...' }
        'skip_ku2' { 'Checking the KU1 finish request...' }
        'cancel_start' { 'Stopping the server before the first service...' }
        'close_day' { 'Stopping Harmoni...' }
        'emergency_end' { 'Ending the service and saving audio...' }
        'drain' { if ($ui.status.snapshot.local_safe) { 'Continuing shutdown...' } else { 'Retrying recording export...' } }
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
            param($ScriptPath, $Action, $Payload, $State)
            $ErrorActionPreference = 'Stop'
            . $ScriptPath
            # Keep status-only retries responsive even when a controller
            # accepts a connection and then stops answering.
            if ($Action -eq 'status') { Send-ControlRequest 'status' $null -TimeoutMilliseconds 12000 }
            else { Send-ControlRequest $Action $Payload -Progress $State }
        }
        if (-not $Request.background) { $Request.progress = [hashtable]::Synchronized(@{ step = '' }) }
        [void]$ps.AddScript($command).AddArgument((Join-Path $PSScriptRoot 'Common.ps1')).AddArgument($Request.action).AddArgument($Request.payload).AddArgument($Request.progress)
        $Request.worker = $ps
        $Request.timer = [Diagnostics.Stopwatch]::StartNew()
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
    if (-not $ui.reconcile -and -not $ui.transition.retry -and $ui.status.phase -eq 'running' -and $now -ge $ui.nextRoutes) {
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
    $ui.routeVerdict = $null
    if ($Action -in @('routes','retry_connector') -and $ui.status.phase -in @('stopped','complete')) {
        $ui.error = 'Hosting is stopped. Choose Maintenance > Test locally, or start Harmoni to check public sites.'
        Show-Status
        return
    }
    if ($Action -eq 'local_routes') { $ui.setup = $null }
    $ui.queued = @{ action = $Action; payload = $Payload; background = $false }
    Start-NextRequest
    Show-Status
}

function Resolve-PanelReceipt($Result) {
    # An older controller can outlive a panel update and send {} while idle.
    # Only an actual command ID can put the panel into a waiting state.
    $checking = $Result.checking_command_id
    if ($checking -is [string] -and $checking -match '^[a-f0-9]{32}$') {
        if (-not $ui.reconcile -or $ui.reconcile.action -eq 'start') {
            $ui.reconcile = @{
                action = $Result.checking_command
                payload = @{ command_id = $checking }
                failure = 'The previous command was pending.'
            }
        }
        return
    }
    if (-not $ui.reconcile) { return }
    $original = $ui.reconcile
    # Startup has no command receipt. Only a new serialized status can
    # replace the previous run's cached completion after a lost reply.
    if ($original.action -eq 'start') {
        $ui.reconcile = $null
        $ui.error = if ($Result.phase -eq 'running') { '' } else { $original.failure }
        return
    }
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

function Format-PanelStatus([string]$Value) {
    if (-not $Value) { return '' }
    return $Value.Substring(0, 1).ToUpperInvariant() + $Value.Substring(1).Replace('_', ' ')
}

function Get-RouteDisplay($Route, [string]$Scope) {
    $value = $Route.$Scope
    $stamp = Get-RouteTime $Route.($Scope + '_checked_at')
    $actions = @('start','routes','retry_connector')
    if ($Scope -eq 'Local') { $actions += 'local_routes' }
    if ($ui.job.action -in $actions) { $state = 'checking'; $value = 'Checking...' }
    elseif ($ui.queued.action -in $actions) { $state = 'pending'; $value = 'Queued' }
    elseif ($value -isnot [string] -or -not $value.Trim() -or $value -eq 'not probed') {
        $state = 'pending'; $value = 'Not tested'
    } elseif ($value -ne 'ready') { $state = 'failed' }
    elseif ($stamp -notlike 'Checked*') { $state = 'pending'; $value = 'Ready at last check' }
    else { $state = 'passed'; $value = 'Ready' }
    return @{ check = $state; result = (Format-PanelStatus $value); age = $stamp }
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
    $rows = @(foreach ($outcome in $snapshot.recording_outcomes) {
        @{ name = $outcome.service_name; recording = $outcome; heading = $true }
        $files = @($snapshot.recordings | Where-Object { $_.service_id -ceq $outcome.service_id })
        if (-not $files.Count) { @{ name = 'No file was verified.' } }
        foreach ($file in $files) {
            $name = if ($file.artifact) { $file.artifact } else { "Segment $($file.segment_id)" }
            @{ name = $name; recording = $file }
        }
    })
    if (-not $rows.Count) { $rows = @(@{ name = 'No service recording was reported for this run.' }) }
    $window = New-BoothDialog 'Recording details' 478
    try {
        $palette = Get-Palette
        $dark = $palette.canvas.GetBrightness() -lt 0.5
        $window.BackColor = $palette.canvas
        $window.ForeColor = $palette.text
        $list = [Windows.Forms.Panel]::new()
        $list.AutoScroll = $true
        $list.BackColor = $palette.surface
        $list.AccessibleName = 'Last confirmed recording outcomes'
        Set-BoothBounds $list 20 18 569 347
        $window.Controls.Add($list)
        $y = 12
        foreach ($row in $rows) {
            $item = $row.recording
            $text = $row.name
            if ($item) { $text += " - $(Get-RecordingResult $item)" }
            if ($item.error) { $text += [Environment]::NewLine + $item.error }
            $state = if ($item.error -or $item.problem -in 'missing','incomplete','export' -or
                         $item.state -in 'failed','recoverable') { 'failed' }
                     elseif ($item.state -eq 'ready') { 'passed' }
                     elseif ($item.state -in 'recording','finalizing') { 'checking' }
                     else { 'pending' }
            $label = [Windows.Forms.Label]::new()
            $left = if ($row.heading) { 12 } else { 34 }
            if ($row.heading) { $label.Font = $window.Typeface('Segoe UI Semibold', 12) }
            $list.Controls.Add($label)
            Set-BoothCheck $label $state $text -Dark:$dark
            $height = Measure-PanelText $label.Text $label.Font (525 - $left)
            Set-BoothBounds $label $left $y (525 - $left) $height
            $y += $height + 10
        }
        $close = Add-SetupButton $window 'Close' 457 384 132
        $close.DialogResult = 'Cancel'
        $close.BackColor = $palette.surface
        $window.CancelButton = $close
        [void]$window.ShowDialog($form)
    } finally {
        $window.Dispose()
    }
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
function Set-StopButtonStyle($Button, $Palette) {
    if ([Windows.Forms.SystemInformation]::HighContrast) { return }
    $fill, $ink, $border = if ($Palette.canvas.GetBrightness() -lt 0.5) {
        '#582F38', '#FFC7C9', '#D98289'
    } else { '#FFE0E0', '#842631', '#BA6065' }
    $Button.FlatStyle = 'Flat'
    $Button.BackColor = [Drawing.ColorTranslator]::FromHtml($fill)
    $Button.ForeColor = [Drawing.ColorTranslator]::FromHtml($ink)
    $Button.FlatAppearance.BorderColor = [Drawing.ColorTranslator]::FromHtml($border)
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
        Set-BoothBounds $text 22 26 555 50
        $guard.Controls.Add($text)
        $keep = Add-SetupButton $guard 'Keep running' 22 94 130
        $fallback = $ui.status.routes.admin.public -ne 'ready' -and $ui.status.routes.admin.local -eq 'ready'
        $caption = if ($fallback) { 'Open local Admin Dashboard' } else { 'Open public Admin Dashboard' }
        $open = Add-SetupButton $guard $caption 165 94 298
        $keep.Add_Click({ $guard.Close() })
        $open.Add_Click({ Open-Admin -Local:$fallback; $guard.Close() })
        if ($ui.status.routes.admin.local -eq 'unavailable' -and $ui.status.routes.admin.public -match '^(unavailable|origin unavailable|tunnel unavailable)') {
            $emergency = Add-SetupButton $guard 'Review emergency stop...' 22 136 255
            $emergency.Add_Click({ $guard.DialogResult = 'Abort' })
        }
        $result = $guard.ShowDialog($form)
        $guard.Dispose()
        if ($result -eq 'Abort') { Confirm-Action 'emergency_end' }
        return
    }
    $payload = Get-CommandPayload
    $confirmation = New-BoothDialog 'Confirm Harmoni action' 285
    $confirmation.BackColor = (Get-Palette).surface
    $confirmation.ForeColor = (Get-Palette).text
    $body = [Windows.Forms.Label]::new()
    Set-BoothBounds $body 22 25 560 110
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
        'cancel_start' {
            $continue = 'Keep hosting'
            $confirmation.Text = if ($site.workflow -eq 'custom') { 'Shut down Harmoni before the service?' } else { 'Shut down Harmoni before KU1?' }
            $body.Text = 'No service has started. Harmoni will close all three websites and return to step 1. The Control Panel will stay open.'
            $apply = 'Shut down Harmoni'
        }
        'skip_ku2' {
            $continue = 'Keep hosting'
            $confirmation.Text = 'Skip KU2 and shut down Harmoni?'
            $body.Text = 'Only continue if KU1 was the last service today. Harmoni will close all three websites and check the KU1 recording. Keep the PC on.'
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
        'close_day' {
            $confirmation.Text = 'Shut down Harmoni?'
            $continue = 'Keep hosting'
            $body.Text = 'Harmoni will close all three websites and check the recordings. Keep the PC on until the Control Panel confirms it is safe.'
            $apply = 'Shut down Harmoni'
        }
        default { $confirmation.Dispose(); return }
    }
    $confirmation.Controls.Add($body)
    $cancel = Add-SetupButton $confirmation $continue 22 143 175
    $submit = Add-SetupButton $confirmation $apply 209 143 370
    $cancel.BackColor = $submit.BackColor = $confirmation.BackColor
    if ($Action -in 'cancel_start','skip_ku2','close_day','emergency_end') { Set-StopButtonStyle $submit (Get-Palette) }
    $confirmation.CancelButton = $cancel
    $cancel.Add_Click({ $confirmation.Close() })
    $submit.Add_Click({ $confirmation.DialogResult = 'OK' })
    $result = $confirmation.ShowDialog($form)
    $confirmation.Dispose()
    if ($result -ne 'OK') { return }
    # The poll timer keeps running during a modal confirmation. Never rebase
    # an old choice onto a newer service, even if its label is the same.
    $latest = $ui.status.snapshot
    if (-not $ui.status.fresh -or $latest.run_id -cne $payload.run_id -or
        $latest.sequence -ne $payload.expected_sequence -or $latest.service_id -cne $state.service_id) {
        $ui.error = 'Service status changed. Check the current step and try again.'
        return
    }
    Invoke-Controller $Action $payload
}

function Show-ComponentStatus {
    $window = New-BoothDialog 'Component status' 548
    $refresh = [Windows.Forms.Timer]::new()
    try {
        $palette = Get-Palette
        $dark = $palette.canvas.GetBrightness() -lt 0.5
        $window.ClientSize = New-BoothSize 668 508
        $window.BackColor = $palette.canvas
        $window.ForeColor = $palette.text
        function New-StatusLabel($Text, $X, $Y, $Width, $Height, [switch]$Strong) {
            $label = [Windows.Forms.Label]::new()
            $label.UseMnemonic = $false
            $label.Text = $Text
            $label.TextAlign = 'MiddleLeft'
            if ($Strong) { $label.Font = $window.Typeface('Segoe UI Semibold', 11) }
            Set-BoothBounds $label $X $Y $Width $Height
            $window.Controls.Add($label)
            return $label
        }
        [void](New-StatusLabel 'Host' 22 12 140 34 -Strong)
        $hostResult = New-StatusLabel '' 167 12 477 34 -Strong
        $service = New-StatusLabel '' 22 48 622 44
        $run = New-StatusLabel '' 22 93 622 27
        $run.ForeColor = $palette.secondary
        [void](New-StatusLabel 'Site' 22 132 140 30 -Strong)
        [void](New-StatusLabel 'Result' 167 132 267 30 -Strong)
        [void](New-StatusLabel 'Last check' 442 132 202 30 -Strong)
        $y = 165
        $rows = foreach ($role in 'Viewer', 'Admin', 'Verifier') {
            foreach ($scope in 'Local', 'Public') {
                $name = New-StatusLabel "  $scope $role" 21 $y 146 44
                $result = New-StatusLabel '' 167 $y 275 44
                $time = New-StatusLabel '' 442 $y 204 44
                $name.BackColor = $result.BackColor = $time.BackColor = $palette.surface
                $time.ForeColor = $palette.secondary
                @{ role = $role; scope = $scope; result = $result; time = $time }
                $y += 46
            }
        }
        $close = Add-SetupButton $window 'Close' 514 454 132
        $close.DialogResult = 'Cancel'
        $close.BackColor = $palette.surface
        $window.CancelButton = $close

        # The panel's existing poll continues during ShowDialog. Never submit
        # another probe or infer failure just because a local test stopped hosting.
        $update = {
            $status = $ui.status
            $snapshot = $status.snapshot
            $hostState = switch ($status.phase) {
                'running' { if ($status.fresh) { 'passed' } else { 'pending' } }
                'complete' { 'passed' }
                { $_ -in 'checking','starting','saving' } { 'checking' }
                { $_ -in 'interrupted','recovery' } { 'failed' }
                default { 'pending' }
            }
            $hostText = if ($status.phase -eq 'running' -and -not $status.fresh) { 'Running (last confirmed)' }
                        elseif ($status.phase) { Format-PanelStatus $status.phase } else { 'Waiting for status' }
            Set-BoothCheck $hostResult $hostState $hostText -Dark:$dark
            $service.Text = if ($snapshot.service_name) {
                "Last confirmed service    $($snapshot.service_name)    $(Format-PanelStatus $snapshot.state)"
            } elseif ($snapshot.state) { "Service state    $(Format-PanelStatus $snapshot.state)" }
              else { 'No service confirmed for this run.' }
            $run.Text = if ($snapshot.run_id) { "Run    $($snapshot.run_id)      Transition    $($snapshot.sequence)" } else { '' }
            foreach ($row in $rows) {
                $display = Get-RouteDisplay $status.routes.($row.role) $row.scope
                $row.time.Text = $display.age
                Set-BoothCheck $row.result $display.check $display.result -Dark:$dark
            }
        }
        & $update
        $refresh.Interval = 500
        $refresh.Add_Tick($update)
        $refresh.Start()
        [void]$window.ShowDialog($form)
    } finally {
        $refresh.Dispose()
        $window.Dispose()
    }
}

function Add-HealthLogLine($View, [string]$Line) {
    # Preserve the log text and classify only known controller messages.
    $entry = $Line -replace '^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d SGT  ', ''
    $state = switch -Regex ($entry) {
        '^(admin|viewer|verifier) local ready(, public ready)?$' { 'passed'; break }
        '^(admin|viewer|verifier) local |^Host (recovery|interrupted)$|^Stop unconfirmed for |^Local check failed$| unavailable$' { 'failed'; break }
        '^Host (running|complete)$' { 'passed'; break }
        '^Host (starting|saving)$|^Runtime ready\.' { 'checking'; break }
    }
    $View.SelectionStart = $View.TextLength
    if ($state) {
        $check = Get-BoothCheck $state -Dark:($View.BackColor.GetBrightness() -lt 0.5)
        $View.SelectionColor = $check.color
        $Line = "$($check.symbol) $Line"
    } else { $View.SelectionColor = $View.ForeColor }
    $View.AppendText($Line + [Environment]::NewLine)
}

function Show-RecentLogs {
    $window = New-BoothDialog 'Recent Harmoni logs' 465
    $view = Add-SetupControl $window 'RichTextBox' 'Recent host and route checks (Singapore time)' 16
    $view.DetectUrls = $false
    $view.ReadOnly = $true
    $view.ScrollBars = 'Vertical'
    Set-BoothBounds $view 22 48 555 300
    try {
        $lines = foreach ($path in @("$HealthLogPath.previous", $HealthLogPath)) {
            if (Test-Path -LiteralPath $path) { Get-Content -LiteralPath $path -Tail 60 }
        }
        if ($lines) {
            foreach ($line in ($lines | Select-Object -Last 60)) { Add-HealthLogLine $view $line }
            $view.ScrollToCaret()
        } else { Set-BoothCheck $view pending 'No host or route checks have been recorded yet.' }
    } catch { Set-BoothCheck $view failed 'The recent log could not be read. Check the operator folder permissions.' }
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
        '^Could not confirm that (the Cloudflare connector|nginx) stopped\.' { "Shutdown unconfirmed for $($Matches[1]). Keep this PC on."; break }
        '^A Harmoni Windows service is still running' { 'Windows service shutdown is unconfirmed. Keep this PC on.'; break }
        '^A port is still listening' { 'A Harmoni port is still in use. Keep this PC on.'; break }
        '^Recording export is pending' { 'Recording export needs recovery. Keep the booth PC on.'; break }
        '^The host or service changed' { 'The service changed before the command was confirmed.'; break }
        '^The previous runtime is still closing' { 'The previous runtime is still saving audio.'; break }
        '^A local web route failed' { 'A local web route failed its run or build check.'; break }
        '^(Local check failed\. )?The (private|local) runtime (did not|exited)' { 'The local runtime did not confirm readiness.'; break }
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
    Set-BoothBounds $preview 22 41 555 85
    $preview.Text = $short
    $picture = [Windows.Forms.PictureBox]::new()
    Set-BoothBounds $picture 22 136 245 245
    $picture.SizeMode = 'Zoom'
    $picture.AccessibleName = 'Scan to prepare the previewed WhatsApp message'
    $report.Controls.Add($picture)
    $reportState = [Windows.Forms.Label]::new()
    Set-BoothBounds $reportState 280 145 295 118
    Set-BoothCheck $reportState checking 'Preparing the QR code...'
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
    Set-BoothBounds $saved 22 531 555 45
    $report.Controls.Add($saved)
    $dirty = @{ value = $false }
    $writeReport = {
        try {
            [void][IO.Directory]::CreateDirectory($directory)
            [IO.File]::WriteAllLines($savedPath, [string[]]@($short, $record.details, $note.Text))
            $dirty.value = $false
            Set-BoothCheck $saved passed 'Saved on this PC.'
            $open.Enabled = $true
        } catch {
            Set-BoothCheck $saved failed 'Could not save. You can still copy or photograph the message.'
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
        Set-BoothCheck $saved pending 'Unsaved note. Only saved on this PC.'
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
                Set-BoothCheck $reportState passed 'QR code ready. Scan, choose the maintainer chat, review the message and send.'
                return
            }
        } catch { $qrTimer.Stop() }
        Set-BoothCheck $reportState failed 'QR code unavailable. Copy the message or photograph the preview.'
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
function Add-MenuAction($Parent, [string]$Name, [scriptblock]$Handler, [switch]$Exclusive, [switch]$StoppedOnly) {
    $item = $Parent.DropDownItems.Add($Name)
    if ($StoppedOnly) {
        $item.Tag = $Handler
        $item.Add_Click({
            param($Sender, $Event)
            if (Test-MaintenanceReady) { & $Sender.Tag }
            else { $ui.notice = 'Stop Harmoni before changing this setting.'; Show-Status }
        })
        $stoppedItems.Add($item)
    } else { $item.Add_Click($Handler) }
    if ($Exclusive -or $StoppedOnly) { $commandItems.Add($item) }
}
$maintenance = $menu.Items.Add('Maintenance')
$maintenanceReason = [Windows.Forms.ToolStripLabel]::new('Locked - stop Harmoni before changing these settings.')
$maintenanceReason.AccessibleName = $maintenanceReason.Text
[void]$maintenance.DropDownItems.Add($maintenanceReason)
Add-MenuAction $maintenance 'Booth setup' { Show-BoothSetup; $ui.setup = $null; Show-Status } -StoppedOnly
Add-MenuAction $maintenance 'Set access' { Show-BoothSettings; $ui.setup = $null; Show-Status } -StoppedOnly
Add-MenuAction $maintenance 'Recording folder' { Show-BoothSettings -RecordingFolder; $ui.setup = $null; Show-Status } -StoppedOnly
Add-MenuAction $maintenance 'Audience passphrase' { Show-BoothSettings -Audience; $ui.setup = $null; Show-Status } -StoppedOnly
Add-MenuAction $maintenance 'Configure audio input' { Show-AudioSetup; $ui.setup = $null; Show-Status } -StoppedOnly
Add-MenuAction $maintenance 'Configure tunnel' { Show-ConnectorSetup; $ui.setup = $null; Show-Status } -StoppedOnly
$tunnelMenu = $stoppedItems[$stoppedItems.Count - 1]
Add-MenuAction $maintenance 'Repair installation' {
    $installedSetup = Join-Path $InstallRoot 'deploy/windows/installer/Install-Harmoni.ps1'
    Start-Process -FilePath $PowerShellPath -ArgumentList ('-NoProfile -STA -ExecutionPolicy RemoteSigned -File "{0}" -InstallAction Repair' -f $installedSetup)
} -StoppedOnly
[void]$maintenance.DropDownItems.Add([Windows.Forms.ToolStripSeparator]::new())
Add-MenuAction $maintenance 'Test locally' { Invoke-Controller 'local_routes' } -Exclusive
Add-MenuAction $maintenance 'Public links and tunnel settings' { Show-PublicSites }
Add-MenuAction $maintenance 'Retry public connector' { Invoke-Controller 'retry_connector' } -Exclusive
Add-MenuAction $maintenance 'Open recording folder in File Explorer' {
    try { Open-RecordingDirectory (Get-RecordingDirectory $site (Read-JsonFile $PrivateSettings)) }
    catch { [void][Windows.Forms.MessageBox]::Show($_.Exception.Message) }
}
Add-MenuAction $maintenance 'Open public Admin Dashboard' { Open-Admin }
Add-MenuAction $maintenance 'Open local Admin Dashboard' { Open-Admin -Local }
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
Add-MenuAction $help 'About Harmoni' { [void][Windows.Forms.MessageBox]::Show("Harmoni host $($release.version)`r`nRevision $($release.revision)`r`n`r`nWebsites $($updates.web.version)`r`nRevision $($updates.web.revision)", 'About Harmoni') }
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
    $size = [Drawing.Size]::new([Math]::Max(1, [int]($Width * $boothScale)), [int]::MaxValue)
    $flags = [Windows.Forms.TextFormatFlags]'WordBreak,NoPrefix,TextBoxControl'
    $pixels = [Windows.Forms.TextRenderer]::MeasureText($Text, $TextFont, $size, $flags).Height
    return [int][Math]::Ceiling($pixels / $boothScale) + 5
}

function Set-PanelLabel($Label, [string]$Text, [int]$X, [int]$Y, [int]$Width) {
    $Label.Text = $Text
    $Label.Visible = [bool]$Text
    $height = Measure-PanelText $Text $Label.Font $Width
    Set-BoothBounds $Label $X $Y $Width $height
    return $height
}

function Set-PanelSummary($Rows, $Palette, [int]$X, [int]$Y, [int]$Width, [string]$Stamp = '') {
    while ($summaryRows.Count -lt $Rows.Count) {
        $key = [Windows.Forms.Label]::new()
        $dot = [Windows.Forms.Label]::new()
        $dot.Font = $form.Typeface('Segoe UI Symbol', 10)
        $dot.TextAlign = 'TopCenter'
        $value = [Windows.Forms.Label]::new()
        $key.UseMnemonic = $false
        $value.UseMnemonic = $false
        $value.Font = $resultFont
        $summary.Controls.Add($key)
        $summary.Controls.Add($dot)
        $summary.Controls.Add($value)
        $summaryRows.Add(@{ key = $key; dot = $dot; value = $value })
    }
    $offset = 0
    $summaryStamp.Visible = [bool]$Stamp
    for ($i = 0; $i -lt $summaryRows.Count; $i++) {
        $line = $summaryRows[$i]
        if ($i -ge $Rows.Count) {
            $line.key.Visible = $false
            $line.dot.Visible = $false
            $line.value.Visible = $false
            continue
        }
        $row = $Rows[$i]
        if ($i -eq 1 -and $Stamp) {
            $summaryStamp.ForeColor = $Palette.secondary
            $offset += 6
            $offset += Set-PanelLabel $summaryStamp $Stamp 10 $offset ($Width - 20)
        }
        $result = Format-PanelStatus $row.result
        $line.key.ForeColor = $Palette.secondary
        $line.dot.Visible = $true
        if ($row.cached) {
            $line.dot.Text = [string][char]0x25CF
            $line.dot.AccessibleName = 'Last known status'
            $line.dot.ForeColor = $Palette.secondary
        } elseif ($row.check) {
            Set-BoothCheck $line.dot $row.check $row.name -MarkOnly -Dark:($Palette.surface.GetBrightness() -lt 0.5)
            if ($row.check -eq 'passed') { $line.dot.Text = [string][char]0x25CF }
        } else {
            $pending = $row.result -in @('Pending','Awaiting start','Skipped','Saving','Starting','Stopping','Unconfirmed','Checking','Reconnecting','Waiting') -or ($row.issue -and $row.action)
            $line.dot.Text = if ($pending) { [string][char]0x25CB } else { [string][char]0x25CF }
            $line.dot.AccessibleName = if ($pending) { 'Pending' } elseif ($row.issue) { 'Needs attention' } elseif ($row.informational) { 'Information' } else { 'OK' }
            $line.dot.ForeColor = if ($pending) { $Palette.caution } elseif ($row.issue) { $Palette.fault } elseif ($row.informational) { $Palette.secondary } else { $Palette.live }
        }
        $line.value.ForeColor = if ($row.issue -or $row.cached) { $line.dot.ForeColor } else { $Palette.text }
        if ($Width -lt 340 -and (-not $Stamp -or $Width -lt 270)) {
            $offset += 7
            $offset += Set-PanelLabel $line.key $row.name 10 $offset ($Width - 20)
            Set-BoothBounds $line.dot 9 ($offset + 1) 19 22
            $offset += Set-PanelLabel $line.value $result 30 $offset ($Width - 40)
        } else {
            $split = [int]($Width * 0.5)
            $keyHeight = Set-PanelLabel $line.key $row.name 10 ($offset + 8) ($split - 17)
            Set-BoothBounds $line.dot ($split - 1) ($offset + 8) 19 22
            $valueHeight = Set-PanelLabel $line.value $result ($split + 20) ($offset + 7) ($Width - $split - 30)
            $offset += [Math]::Max($keyHeight, $valueHeight) + 8
        }
    }
    $summary.Visible = $Rows.Count -gt 0
    $summary.BackColor = $Palette.surface
    Set-BoothBounds $summary $X $Y $Width ($offset + 8)
    return $offset + 8
}

function Set-Timeline($Stages, $Workflow, $Current, $ServicePosition, $Palette, $Narrow, [int]$Width) {
    $snapshot = $ui.status.snapshot
    $phase = $ui.status.phase
    $performed = @($snapshot.services | Where-Object { $_.state -in @('live', 'ending', 'ended', 'interrupted') }).Count
    $finishing = $ui.transition -and $ui.transition.action -notin 'start','cancel_start'
    $complete = $phase -eq 'complete' -and -not $ui.transition
    $title = if ($complete) { "$Workflow   /   Run complete" } else { "$Workflow   /   Step $($Current + 1) of $($Stages.Count)" }
    $top = Set-PanelHeader $title $phase $Palette $Width
    $columns = if ($Narrow) { [int]($Stages.Count / 2) } else { $Stages.Count }
    $cardWidth = [int][Math]::Floor($Width / $columns)
    $cardHeight = 0
    for ($i = 0; $i -lt $stageList.Count; $i++) {
        $stage = $stageList[$i]
        $stage.Visible = $i -lt $Stages.Count
        if ($i -ge $Stages.Count) { continue }
        $flag = if ($i -eq $Current) { 'Now' } elseif ($i -lt $Current) { 'Done' } else { 'Upcoming' }
        if ($complete -or $finishing) {
            $command = if ($finishing) { $ui.transition.action } else { $ui.status.completed_command }
            if ($i -eq 4 -and $Stages.Count -eq 6 -and $snapshot.service_name -eq 'KU1') {
                $flag = if ($command -eq 'skip_ku2') { 'Skipped' } else { 'Unrun' }
            }
            if ($performed -eq 0 -and $i -ge 2 -and $i -lt ($Stages.Count - 1)) { $flag = 'Unrun' }
            if ($command -eq 'emergency_end' -and $i -eq $ServicePosition) { $flag = 'Interrupted' }
        }
        $stage.Text = $Stages[$i]
        $stage.AccessibleName = "$($i + 1) of $($Stages.Count), $($Stages[$i]), $flag"
        $stage.Font = $form.Typeface($(if ($i -eq $Current) { 'Segoe UI Semibold' } else { 'Segoe UI' }), 11)
        $stage.ForeColor = if ($i -eq $Current) { $Palette.text } else { $Palette.secondary }
        $stage.BackColor = $timeline.BackColor
        $stage.ConnectLeft = ($i % $columns) -ne 0
        $stage.ConnectRight = ($i % $columns) -ne ($columns - 1)
        $stage.Flag = $flag
        $stage.Tag = @{ flag = $flag }
        $measured = Measure-PanelText $stage.Text $stage.Font ($cardWidth - 10)
        $cardHeight = [Math]::Max($cardHeight, [int]($measured + 43))
    }
    for ($i = 0; $i -lt $Stages.Count; $i++) {
        $left = $cardWidth * ($i % $columns)
        $rowY = $top + ($cardHeight + 6) * [Math]::Floor($i / $columns)
        Set-BoothBounds $stageList[$i] $left $rowY $cardWidth $cardHeight
    }
    return [int]($rowY + $cardHeight + 3)
}

function Get-HostTransition($Busy) {
    if ($Busy -eq 'reconcile') { $Busy = $ui.reconcile.action }
    if ($Busy -in @('start','cancel_start','close_day','skip_ku2','emergency_end','drain')) { return $Busy }
}

function Get-StepDelay([string]$Step) {
    # This is a prompt to check progress, never a timeout for the operation.
    switch -Wildcard ($Step) {
        '*audio server to respond*' { return 20 }
        '*audio server to stop*' { return 18 }
        '*to stop*' { return 15 }
        '*to start*' { return 7 }
        '*recording*' { return 30 }
        '*saving audio*' { return 30 }
        '*local controller*' { return 15 }
        default { return 10 }
    }
}

function Invoke-ProgressRetry {
    # Commands are serialized. While one owns the pipe, check its original
    # controller in the worker. Otherwise wake the existing status poll.
    if (-not $ui.transition -or -not $operationRetry.Enabled) { return }
    if ($ui.job.progress -and -not $ui.job.background) {
        $ui.job.progress.retry = $true
    } else {
        $ui.transition.retry = $true
    }
    $ui.nextPoll = [DateTime]::MinValue
    Show-Status
}

function Get-TransitionRows([bool]$Starting, [bool]$Unconfirmed) {
    $hostState = if ($Unconfirmed) { 'Unconfirmed' } elseif ($Starting) { 'Starting' } else { 'Stopping' }
    @{ name = 'Host'; result = $hostState }
    foreach ($role in 'Viewer','Admin','Verifier') {
        $result = $ui.status.routes.$role.public
        if ($Starting -or -not $result -or $result -eq 'not probed') { $result = 'Unchecked' }
        @{ name = "Public $role"; result = $result; cached = $true }
    }
    foreach ($item in @(
        @{ name = 'Hosted transcript'; key = 'text' }
        @{ name = 'Hosted reader access'; key = 'eligibility' }
        @{ name = 'Hosted verifier clips'; key = 'audio' }
    )) {
        $result = $ui.status.snapshot.handoff.($item.key)
        if ($Starting -or -not $result) { $result = 'Unchecked' }
        @{ name = $item.name; result = $result; cached = $true }
    }
    if (-not $Starting) {
        foreach ($recording in $ui.status.snapshot.recording_outcomes) {
            @{ name = "$($recording.service_name) recording"; result = Get-RecordingResult $recording; cached = $true }
        }
    }
}

function Set-ProgressNotice($Palette, [string]$Message, [bool]$Checking, [int]$Width, [int]$Top) {
    $operationDelay.Visible = [bool]$Message
    $operationRetry.Enabled = [bool]$Message -and -not $Checking
    if (-not $Message) { return $Top }
    $dark = $Palette.canvas.GetBrightness() -lt 0.5
    $operationDelay.BackColor = if ([Windows.Forms.SystemInformation]::HighContrast) { $Palette.surface }
        elseif ($dark) { [Drawing.Color]::FromArgb(62,50,34) } else { [Drawing.Color]::FromArgb(255,243,216) }
    $operationBar.BackColor = $Palette.caution
    $operationMessage.ForeColor = $Palette.caution
    $operationRetry.LinkColor = $operationRetry.ActiveLinkColor = $Palette.link
    $operationRetry.DisabledLinkColor = $Palette.secondary
    $height = [Math]::Max(40, (Measure-PanelText $Message $operationMessage.Font ($Width - 100)))
    $operationMessage.Text = $Message
    Set-BoothBounds $operationMessage 14 6 ($Width - 100) $height
    Set-BoothBounds $operationRetry ($Width - 78) 6 70 $height
    # Round the same bottom edge as the parent. At fractional DPI, rounding
    # the top and height separately can put the notice one pixel outside it.
    $noticeTop = $Top + 13
    $bottom = $noticeTop + $height + 12
    $topPixels = $form.Pixels($noticeTop)
    $heightPixels = $form.Pixels($bottom) - $topPixels
    $operationDelay.SetBounds(0, $topPixels, $form.Pixels($Width), $heightPixels)
    $operationBar.SetBounds(0, 0, $form.Pixels(3), $heightPixels)
    return $bottom
}

function Show-HostProgress($Action, $Palette, $Stages, $Workflow, $ServicePosition) {
    $starting = $Action -eq 'start'
    $unconfirmed = [bool]$ui.reconcile
    $step = $ui.job.progress.step
    $ui.drawnStep = $step
    if ($unconfirmed) {
        $step = if ($starting) { 'Checking startup outcome...' } else { 'Checking stop outcome...' }
    } elseif ($ui.queued) { $step = 'Waiting for the current check to finish...' }
    elseif ($ui.status.phase -eq 'checking') { $step = 'Waiting for the local controller...' }
    elseif (-not $step) { $step = 'Waiting for the controller to confirm the request...' }

    if ($ui.transition.action -ne $Action) {
        $ui.transition = @{ action = $Action; timer = [Diagnostics.Stopwatch]::StartNew() }
        $viewport.AutoScrollPosition = [Drawing.Point]::Empty
    }
    $transition = $ui.transition
    $elapsed = $transition.timer.Elapsed
    if ($transition.step -cne $step) {
        $transition.step = $step
        $transition.since = $elapsed.TotalSeconds
        $transition.feedback = ''
        $transition.retry = $false
    }
    $slow = $elapsed.TotalSeconds - $transition.since -ge (Get-StepDelay $step)
    $checking = $transition.retry -or $ui.job.progress.retry
    $notice = if ($checking) { 'Checking the current request...' }
        elseif ($ui.job.progress.feedback) { $ui.job.progress.feedback }
        elseif ($transition.feedback) { $transition.feedback }
        elseif ($unconfirmed) { 'Waiting for confirmation from the controller.' }
        elseif ($slow) { 'This step is taking longer than usual.' }

    Set-MaintenanceState -Busy
    foreach ($control in $primary,$secondary,$alternate,$openLocal,$publicLinks) {
        $control.Visible = $false
        $control.Enabled = $false
    }
    foreach ($control in $card,$startHint,$skipHint,$detailsToggle,$indicators,$recoveryLink,$statusHeading,$instruction,$feedback,$routeFeedback) { $control.Visible = $false }
    $viewport.BackColor = $operation.BackColor = $Palette.canvas
    $viewport.ForeColor = $operation.ForeColor = $Palette.text
    $operationTitle.ForeColor = $Palette.link
    $operationTime.ForeColor = $Palette.secondary

    $width = [Math]::Max(200, [int][Math]::Floor($viewport.ClientSize.Width / $boothScale) - 32)
    $current = if ($starting) { 0 } elseif ($Action -eq 'cancel_start') { 1 } else { $Stages.Count - 1 }
    $timelineHeight = Set-Timeline $Stages $Workflow $current $ServicePosition $Palette ($width -le 680) $width
    Set-BoothBounds $timeline 16 12 $width $timelineHeight
    $top = $timelineHeight + 32
    $sideBySide = $width -ge 680
    $left = if ($sideBySide) { [int]($width * 0.57) } else { $width }
    $compact = $left -lt 430
    $operationTitle.Font = $form.Typeface('Segoe UI Semibold', $(if ($compact) { 13 } else { 16 }))
    $operationStep.Font = $form.Typeface('Segoe UI Semibold', $(if ($compact) { 19 } else { 24 }))
    $title = if ($starting) { 'Starting Harmoni' } else { 'Stopping Harmoni' }
    $time = 'Elapsed ' + [int][Math]::Floor($elapsed.TotalMinutes) + $elapsed.ToString('\:ss')
    $timeWidth = 122
    $titleHeight = Set-PanelLabel $operationTitle $title 0 0 ($left - $timeWidth - 4)
    $timeHeight = Set-PanelLabel $operationTime $time ($left - $timeWidth) 0 $timeWidth
    $operationTime.Height = $operationTitle.Height = [Math]::Max($operationTime.Height, $operationTitle.Height)
    $y = [Math]::Max($titleHeight, $timeHeight) + 10
    $y += Set-PanelLabel $operationStep $step 0 $y $left
    $y += 13
    $operationMeter.Visible = -not $unconfirmed
    if (-not $unconfirmed) {
        Set-BoothBounds $operationMeter 0 $y $left 7
        $y += 17
    }
    $operationHint.Visible = -not $starting
    if (-not $starting) { $y += Set-PanelLabel $operationHint 'Keep this PC on.' 0 $y $left }
    $y = Set-ProgressNotice $Palette $notice $checking $left $y
    Set-BoothBounds $operation 16 $top $left $y
    $operation.Visible = $true

    $stamp = if ($starting) { 'Waiting for the first site check' }
        elseif ($ui.statusAt) { 'Last known status - ' + $ui.statusAt.ToOffset([TimeSpan]::FromHours(8)).ToString('HH:mm:ss') + ' SGT' }
        else { 'Last known status' }
    $rows = @(Get-TransitionRows $starting $unconfirmed)
    $summaryX = if ($sideBySide) { $left + 37 } else { 16 }
    $summaryY = if ($sideBySide) { $top } else { $top + $y + 15 }
    $height = Set-PanelSummary $rows $Palette $summaryX $summaryY ($width + 16 - $summaryX) $stamp
    $content.Size = New-BoothSize ($width + 32) ([Math]::Max(($top + $y), ($summaryY + $height)) + 20)
}

function Update-PanelLayout {
    $palette = Get-Palette
    $state = $ui.status.snapshot
    $phase = $ui.status.phase
    $busy = Get-PanelAction
    $name = if ($state.service_name) { $state.service_name } else { 'Service' }
    $workflow = if ($site.workflow -eq 'custom') { $site.custom_service } else { 'KU workflow' }
    $stages = @('Start server', 'Before KU1', 'KU1', 'Before KU2', 'KU2', 'Finish')
    if ($state.service_name -and $state.service_name -notin @('KU1', 'KU2')) { $workflow = $state.service_name }
    if ($workflow -ne 'KU workflow') { $stages = @('Start server', 'Audio input', $workflow, 'Finish') }
    $servicePosition = if ($name -eq 'KU2' -and $stages.Count -eq 6) { 4 } else { 2 }
    $action = Get-HostTransition $busy
    if ($action) {
        Show-HostProgress $action $palette $stages $workflow $servicePosition
        return
    }
    if ($ui.transition) {
        $ui.transition = $null
        $viewport.AutoScrollPosition = [Drawing.Point]::Empty
    }
    $operation.Visible = $false
    $ui.drawnStep = $ui.job.progress.step
    $current = 0
    $head = 'Turn on the Harmoni server'
    $next = 'This starts the Viewer, Admin and Verifier sites. Start live captions separately in Admin.'
    $main = 'Start server'
    $mainAction = 'start'
    $second = ''
    $secondAction = ''
    $third = ''
    $thirdAction = ''
    $protected = $state.state -in @('starting','live','reconnecting','ending')
    if ($phase -eq 'checking') { $head = 'Connecting to Harmoni...'; $next = ''; $main = '' }
    if ($phase -eq 'running') {
        $head = 'Go to the Admin Dashboard'
        $next = 'Check the audio input and audience passphrase before starting captions.'
        $main = 'Go to Admin Dashboard'; $mainAction = 'admin'
        $second = 'Shut down Harmoni...'; $secondAction = 'cancel_start'
        $current = 1
        if ($protected) {
            $current = $servicePosition
            $head = "Check $name in the Admin Dashboard"
            $next = "Monitor audio and live captions. When $name ends, choose End session in Admin."
            $second = "Shutdown locked during $name"; $secondAction = 'locked'
        } elseif ($state.state -eq 'ended') {
            $current = $stages.Count - 1
            $head = 'Shut down Harmoni'
            $next = 'Keep this PC on while Harmoni checks the recordings and closes all three sites.'
            $main = 'Shut down Harmoni...'; $mainAction = 'close_day'
            $second = 'Go to Admin Dashboard'; $secondAction = 'admin'
            if ($name -eq 'KU1' -and $stages.Count -eq 6 -and -not $state.service_day.closed_at) {
                $current = 3
                $head = 'Wait for KU2'
                $next = 'Check the audio in Admin. Choose Start session only when KU2 begins.'
                $main = 'Go to Admin Dashboard'; $mainAction = 'admin'
                $second = 'Shut down Harmoni...'; $secondAction = 'skip_ku2'
            }
        } elseif ($state.state -eq 'interrupted') {
            $head = "$name was interrupted"
            $next = 'Check its recording and reconcile the service day with a maintainer.'
            $secondAction = 'close_day'
        } elseif ($state.state -ne 'standby' -or $state.service_id) {
            $second = 'Shutdown locked - check status'; $secondAction = 'locked'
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
        $head = 'Safe to shut down the PC'
        $next = 'Harmoni has stopped. Check the recordings and archive status before leaving.'
        if ($ui.status.completed_command -eq 'emergency_end') {
            $next = "$name was interrupted and its recording was checked. Reconcile the service day separately."
        }
        $main = 'Close Harmoni Control Panel'; $mainAction = 'close_panel'
        $second = 'Open Recordings folder'; $secondAction = 'recordings'
        $third = 'Start server for a new run'; $thirdAction = 'start'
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
        if ($state.local_safe -is [bool] -and $state.local_safe -and -not $failed -and -not $retry) {
            $head = 'Shutdown needs attention'
            $next = 'Keep this PC on. Continue recovery to recheck recordings and finish stopping Harmoni.'
            if ($ui.status.fresh) { $main = 'Continue recovery'; $mainAction = 'drain' }
            else {
                $next = 'Keep this PC on. Wait for fresh host status before continuing recovery.'
                $main = 'Report a problem'; $mainAction = 'report'
                $second = 'Recording details'; $secondAction = 'details'
            }
        } elseif ($emergencyLive) {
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
        if ($phase -eq 'stopped' -and (-not $setup.complete -or -not $setup.canStart)) {
            $head = 'Continue setting up this PC'
            $next = 'Hosting is stopped. Resume the remaining checks here or return from the Start menu.'
            $main = 'Continue setup'; $mainAction = 'setup'
            $third = 'Windows setup guide'; $thirdAction = 'guide'
        }
    }
    $routeCheck = $ui.job.action -in @('routes','local_routes','retry_connector')
    if ($busy) {
        $head = Get-ProgressText $busy
        $next = if ($ui.queued) { 'Your request is next. Waiting for the current check to finish.' }
            elseif ($ui.drawnStep -and -not $ui.reconcile) { $ui.drawnStep }
            elseif ($busy -eq 'local_routes') { 'Testing Viewer, Admin and Verifier on this PC.' }
            elseif ($busy -in @('routes','retry_connector') -and $ui.status.routes.admin.local -eq 'ready') { 'Local Admin remains available during the check.' }
            else { 'Keep this PC on while the controller confirms the result.' }
    }
    $availableWidth = [Math]::Max(200, [int][Math]::Floor($viewport.ClientSize.Width / $boothScale) - 32)
    $narrow = $availableWidth -le 680
    $timelineHeight = Set-Timeline $stages $workflow $current $servicePosition $palette $narrow $availableWidth
    Set-BoothBounds $timeline 16 0 $availableWidth $timelineHeight
    $inset = if ($narrow) { 12 } else { 26 }
    $controlWidth = $availableWidth - 2 * $inset
    $controlX = 16 + $inset
    $cardTop = $timelineHeight + 12
    $statusY = $cardTop + $inset
    $card.Visible = $true
    $card.BackColor = $palette.field
    foreach ($label in $statusHeading,$instruction,$startHint,$skipHint,$feedback,$routeFeedback) {
        $label.BackColor = $palette.field
        $label.ForeColor = $palette.secondary
    }
    $statusHeading.ForeColor = $palette.text
    $statusHeading.Font = if ($narrow) { $compactStatusFont } else { $wideStatusFont }
    $actionY = $statusY
    $headingHeight = Set-PanelLabel $statusHeading $head $controlX $actionY $controlWidth
    if ($stages.Count -eq 6 -and ($phase -eq 'running' -or $mainAction -eq 'start')) {
        $reserve = Measure-PanelText 'Check KU2 in the Admin Dashboard' $statusHeading.Font $controlWidth
        $headingHeight = [Math]::Max($headingHeight, $reserve)
    }
    $actionY += $headingHeight
    $actionY += 8
    $instructionHeight = Set-PanelLabel $instruction $next $controlX $actionY $controlWidth
    if ($stages.Count -eq 6 -and ($phase -eq 'running' -or $mainAction -eq 'start')) {
        $reserve = Measure-PanelText 'This starts the Viewer, Admin and Verifier sites. Start live captions separately in Admin.' $instruction.Font $controlWidth
        $instructionHeight = [Math]::Max($instructionHeight, $reserve)
    }
    $actionY += [Math]::Max(68, $instructionHeight)
    $actionY += 10

    $routeFailures = @()
    if ($phase -eq 'running') {
        foreach ($role in 'Viewer','Admin','Verifier') {
            $route = $ui.status.routes.$role
            if ($route.public -and $route.public -notin 'ready','not probed') {
                $routeFailures += "$role ($($route.public))"
            }
        }
    }
    $messages = @()
    if ($routeFailures) { $messages += 'Check public access for ' + ($routeFailures -join ', ') + '.' }
    if ($fault) { $messages += $fault }
    if ($ui.error) { $messages += $ui.error }
    elseif ($phase -eq 'recovery' -and $ui.status.last_command_error) { $messages += $ui.status.last_command_error }
    if ($phase -eq 'running' -and $ui.status.error) { $messages += $ui.status.error }
    if ($phase -eq 'running' -and $state.rehearsal_active) { $messages += 'Private rehearsal is running. Shutting down will end it.' }
    $feedback.ForeColor = if ($messages.Count) { $palette.fault } else { $palette.secondary }
    if ($messages.Count) { $messages[0] = [string][char]0x2717 + ' ' + $messages[0] }
    if ($ui.notice) { $messages += $ui.notice }
    if ($phase -eq 'running' -and -not $ui.status.fresh) {
        $stamp = if ($ui.statusAt) { ' at ' + $ui.statusAt.ToOffset([TimeSpan]::FromHours(8)).ToString('HH:mm:ss') + ' SGT' } else { '' }
        $messages += "Checking status. Last confirmed step$stamp. Shutdown is locked until we reconnect."
    }
    $actionY += Set-PanelLabel $feedback ($messages -join [Environment]::NewLine) $controlX $actionY $controlWidth
    if ($messages.Count) { $actionY += 10 }
    $dark = $palette.canvas.GetBrightness() -lt 0.5
    if ($phase -eq 'checking' -and -not $busy) {
        $waiting = if ($ui.waitingSince -and ([DateTime]::UtcNow - $ui.waitingSince).TotalSeconds -ge 15) {
            'Still waiting for the local controller. If this continues, reopen the Control Panel.'
        } else { 'Waiting for the local controller.' }
        Set-BoothCheck $routeFeedback checking $waiting -Dark:$dark
    } elseif ($routeCheck) {
        $seconds = [Math]::Floor($ui.job.timer.Elapsed.TotalSeconds)
        $progress = if ($ui.job.action -eq 'local_routes') { 'Local test' } else { 'Site check' }
        Set-BoothCheck $routeFeedback checking "$progress in progress ($seconds s)" -Dark:$dark
    } elseif ($ui.routeVerdict) {
        $verdictState = if ($ui.routeVerdict.passed) { 'passed' } else { 'failed' }
        Set-BoothCheck $routeFeedback $verdictState $ui.routeVerdict.message -Dark:$dark
    } else {
        $routeFeedback.Text = ''
        $routeFeedback.AccessibleName = ''
    }
    $actionY += Set-PanelLabel $routeFeedback $routeFeedback.Text $controlX $actionY $controlWidth
    if ($routeFeedback.Text) { $actionY += 10 }
    $focusAdmin = $primary.Focused -and $primary.Tag -eq 'admin' -and $secondAction -eq 'admin'
    $actionY = Set-PanelActions $actionY
    if ($focusAdmin) { [void]$secondary.Focus() }
    Set-BoothBounds $card 16 $cardTop $availableWidth ($actionY - $cardTop)
    Set-MaintenanceState -Busy:([bool]$busy)
    $summaryY = Set-Indicators ($actionY + 16)
    $rows = @()
    if ($phase -eq 'stopped' -and $setup) {
        $rows = @(foreach ($row in $setup.rows) {
            if ($row.action -eq 'local_routes' -and $busy -eq 'local_routes') {
                @{ name = $row.name; check = 'checking'; issue = $true; result = if ($ui.queued) { 'Queued' } else { 'Testing on this PC...' } }
            } elseif ($row.action -eq 'local_routes' -and $ui.routeVerdict.localOnly -and -not $ui.routeVerdict.passed) {
                @{ name = $row.name; check = 'failed'; issue = $true; result = 'Local check failed. Test again.' }
            } else { $row }
        })
    } elseif ($state) {
        foreach ($outcome in $outcomes) {
            $rows += @{ name = "$($outcome.service_name) recording"; result = (Get-RecordingResult $outcome); issue = ($outcome.state -in @('failed','recoverable')) }
        }
        if ($phase -eq 'running' -and $current -eq 3) { $rows += @{ name = 'KU2'; result = 'Awaiting start' } }
        if ($phase -eq 'complete' -and $ui.status.completed_command -eq 'skip_ku2') { $rows += @{ name = 'KU2'; result = 'Skipped' } }
        $rows += @{ name = 'Host'; result = $phase; issue = ($phase -in @('recovery','interrupted')) }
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
            foreach ($scope in 'Public','Local') {
                foreach ($role in 'Viewer','Admin','Verifier') {
                    $display = Get-RouteDisplay $ui.status.routes.$role $scope
                    $label = "$scope $role"
                    if ($display.check -ne 'passed') { $label += "`r`n$($display.age)" }
                    $rows += @{ name = $label; result = $display.result; check = $display.check; issue = ($display.check -ne 'passed') }
                }
            }
        }
        if ($state.handoff.text) { $rows += @{ name = 'Hosted transcript'; result = $state.handoff.text; informational = $true } }
        if ($state.handoff.eligibility) { $rows += @{ name = 'Hosted reader access'; result = $state.handoff.eligibility; informational = $true } }
        if ($state.handoff.audio) { $rows += @{ name = 'Hosted verifier clips'; result = $state.handoff.audio; informational = $true } }
    }
    $summaryHeight = Set-PanelSummary $rows $palette 16 $summaryY $availableWidth
    $showAll = $ui.detailsOpen -or ($phase -eq 'stopped' -and -not $setup.complete) -or $phase -in 'recovery','interrupted'
    $summary.Visible = $showAll -and $rows.Count -gt 0
    if (-not $showAll) { $summaryHeight = 0 }
    $content.Size = New-BoothSize ($availableWidth + 32) ($summaryY + $summaryHeight + 15)
    $viewport.BackColor = $content.BackColor = $palette.surface
    $viewport.ForeColor = $palette.text
}

function Get-PanelSetup {
    if (-not $ui.setup) {
        try { $ui.setup = Get-BoothSetup }
        catch {
            $ui.setup = @{ rows = @(@{ name = 'Setup'; result = 'Unable to read booth settings'; issue = $true; check = 'failed' }) }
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


foreach ($button in @($primary, $secondary, $alternate, $openLocal, $recoveryLink)) {
    $button.Add_Click({
        param($Sender, $Event)
        switch ($Sender.Tag) {
            'admin' { Open-Admin }
            'locked' { return }
            'routes' { Invoke-Controller 'routes' }
            'emergency' { Confirm-Action 'emergency_end' }
            'local' { Open-Admin -Local }
            'start' { Invoke-Controller 'start' }
            'close_panel' { $form.Close(); return }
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

function Get-SiteVerdict($Routes, [switch]$LocalOnly) {
    $scopes = if ($LocalOnly) { @('local') } else { @('local','public') }
    $title = if ($LocalOnly) { 'Local check' } else { 'Site check' }
    $failed = @()
    $total = 0
    foreach ($scope in $scopes) {
        foreach ($role in @('Viewer','Admin','Verifier')) {
            $total++
            $outcome = $Routes.$role.$scope
            if ($outcome -isnot [string] -or -not $outcome.Trim()) { $outcome = 'no result' }
            if ($outcome -ne 'ready') { $failed += "$role ($scope) - $outcome" }
        }
    }
    if ($failed.Count) {
        $count = $total - $failed.Count
        $hint = if ($failed -match 'origin unavailable') { "`r`nCheck Maintenance > Public links and tunnel settings." }
        return @{ passed = $false; localOnly = [bool]$LocalOnly; message = "$title failed. $count of $total passed.`r`n$($failed -join "`r`n")$hint" }
    }
    $message = if ($LocalOnly) { 'Local check passed. All three sites are ready on this PC.' }
               else { 'All three sites passed local and public checks.' }
    if (-not $LocalOnly) {
        $stamp = Get-RouteTime $Routes.viewer.public_checked_at
        if ($stamp -like 'Checked *') { $message += " $stamp" }
    }
    return @{ passed = $true; localOnly = [bool]$LocalOnly; message = $message }
}

function Complete-PanelRequest {
    $finished = $ui.job
    $action = $finished.action
    # One handoff per explicit start, including a lost reply reconciled
    # through the next status poll. Never launch from routine polling.
    $launch = $action -eq 'start' -or ($action -eq 'status' -and $ui.reconcile.action -eq 'start')
    $siteCheck = $action -in @('routes','local_routes','retry_connector')
    if ($siteCheck -or $action -eq 'start') { $ui.setup = $null }
    $ui.job = $null
    try {
        $result = @($finished.worker.EndInvoke($finished.result)) | Select-Object -Last 1
        if ($finished.worker.HadErrors) { throw $finished.worker.Streams.Error[0].Exception.GetBaseException().Message }
        if (-not $result) { throw 'The local controller is unavailable.' }
        if ($ui.status.phase -eq 'checking') { $ui.error = '' }
        $ui.status = $result
        if ($result.fresh) { $ui.statusAt = [DateTimeOffset]::UtcNow }
        if ($siteCheck -and (-not $finished.background -or $ui.routeVerdict)) {
            $ui.routeVerdict = Get-SiteVerdict $result.routes -LocalOnly:($action -eq 'local_routes')
        }
        if ($action -eq 'status') {
            Resolve-PanelReceipt $result
            if ($ui.transition.retry -or $ui.transition.feedback) {
                $ui.transition.retry = $false
                $ui.transition.feedback = 'Status checked. Still waiting for confirmation.'
            }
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
                default { '' }
            }
        }
        if ($result.focus_request -gt $ui.focus) {
            $ui.focus = $result.focus_request
            if ($form.WindowState -eq 'Minimized') { $form.WindowState = 'Normal' }
            $form.Activate()
        }
    } catch {
        $ui.status.fresh = $false
        $failure = $_.Exception.GetBaseException().Message
        if ($siteCheck) {
            if ($ui.routeVerdict -and $finished.background) {
                $ui.routeVerdict = @{ passed = $false; message = 'Site check unavailable. Run the check again.' }
            }
            $failure = if ($action -eq 'local_routes') { "Local check failed. $failure" } else { "Site check failed. $failure" }
            if (-not $finished.background) {
                $ui.routeVerdict = @{ passed = $false; localOnly = ($action -eq 'local_routes'); message = $failure }
            }
        }
        if ($action -eq 'status' -and $ui.transition.retry) {
            $ui.transition.retry = $false
            $ui.transition.feedback = 'Still no reply. Open Help > Report a problem.'
        }
        if ($finished.payload.command_id -or $action -eq 'start') {
            $ui.reconcile = @{ action = $action; payload = $finished.payload; failure = $failure }
            $ui.nextPoll = [DateTime]::MinValue
        } elseif (-not $finished.background -and -not $siteCheck) {
            $ui.error = $failure
        } elseif ($action -eq 'status' -and $ui.status.phase -eq 'checking') {
            # The new controller may still be opening its pipe. Keep polling.
            if (-not $ui.waitingSince) { $ui.waitingSince = [DateTime]::UtcNow }
            return
        }
        if (-not $ui.report -or $ui.report.resolved -or (-not $finished.background -and $ui.report.action -ne $action)) {
            $ui.report = New-SupportReport $action $failure
        } else { $ui.report.retry = "The latest $action check was unconfirmed." }
        return
    } finally { $finished.worker.Dispose() }
    if ($launch -and $result.phase -eq 'running' -and -not $ui.reconcile) {
        if ($result.routes.admin.public -eq 'ready') {
            try { Open-Admin } catch { $ui.error = 'The host is running. Open Admin from the Control Panel.' }
        } elseif ($result.routes.admin.local -eq 'ready') {
            $ui.notice = 'Public Admin did not pass. You can control this session from local Admin.'
        }
    }
}

$updateMenu = $menu.Items.Add('Updates')
$updates = @{
    path = Join-Path $PSScriptRoot 'Updates.ps1'
    root = Get-WebUpdateRoot $release $MachineRoot
    badge = [Drawing.Bitmap]::new(32,32)
    next = [DateTime]::UtcNow.AddSeconds(3)
    progress = @{ percent = 0 }
}
$updates.web = Get-ActiveWebRelease $release $updates.root
$graphics = [Drawing.Graphics]::FromImage($updates.badge)
try {
    $graphics.SmoothingMode = 'AntiAlias'
    $graphics.FillEllipse([Drawing.Brushes]::RoyalBlue, 2, 2, 28, 28)
    $pen = [Drawing.Pen]::new([Drawing.Color]::White, 3)
    try {
        $graphics.DrawLine($pen, 16, 23, 16, 9)
        $graphics.DrawLine($pen, 10, 15, 16, 9)
        $graphics.DrawLine($pen, 16, 9, 22, 15)
    } finally { $pen.Dispose() }
} finally { $graphics.Dispose() }
$updateMenu.Add_Click({ Show-Updates })
Update-ReleaseBadge
$poll = [Windows.Forms.Timer]::new()
$poll.Interval = 150
$poll.Add_Tick({
    if ($ui.ticking) { return }
    $ui.ticking = $true
    try {
        $finished = $ui.job -and $ui.job.result.IsCompleted
        if ($finished) { Complete-PanelRequest }
        Start-NextRequest
        Receive-UpdateTask
        if ([DateTime]::UtcNow -ge $updates.next -and -not $updates.worker -and $form.Enabled) {
            Start-UpdateTask
        }
        if ($finished -or $ui.job.progress.step -cne $ui.drawnStep -or [DateTime]::UtcNow -ge $ui.nextDraw) {
            Show-Status
            $interval = if ($ui.transition -or $ui.job.progress) { 1 } else { 2 }
            $ui.nextDraw = [DateTime]::UtcNow.AddSeconds($interval)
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
    $updates.progress.cancelled = $true
    if ($updates.worker) { $updates.worker.Dispose() }
    $updates.badge.Dispose()
    if ($ui.job) { $ui.job.worker.Dispose() }
    if ($brand.Image) { $brand.Image.Dispose() }
    $form.Dispose()
    $uiMutex.ReleaseMutex()
    $uiMutex.Dispose()
    [Harmoni.DisplayForm]::RestoreDisplayScaling($previousDpi)
}
