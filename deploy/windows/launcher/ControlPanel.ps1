[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Common.ps1')
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$uiMutex = [Threading.Mutex]::new($false, "$MutexName-Panel")
try { $ownsPanel = $uiMutex.WaitOne(0) }
catch [Threading.AbandonedMutexException] { $ownsPanel = $true }
if (-not $ownsPanel) {
    try { [void](Send-ControlRequest 'focus' $null 1500) }
    catch { [void][Windows.Forms.MessageBox]::Show($_.Exception.Message, 'GPBB Harmoni', 'OK', 'Error') }
    finally { $uiMutex.Dispose() }
    return
}

# Setup owns the same lock while replacing panel files. Acquire it before
# loading any view dependencies or trying to start a controller.
$initialized = $false
try {
    if ([IO.File]::Exists((Join-Path $MachineRoot 'component-update.json'))) {
        $pending = Read-JsonFile (Join-Path $MachineRoot 'component-update.json')
        $action = 'Repair'
        $notice = 'An update is in progress or was interrupted. If setup is still open, wait for it to finish. Otherwise choose Yes to restore the previous files and repair Harmoni.'
        if ($pending.panel_only -eq $true -and $pending.id -cmatch '\A[a-f0-9]{32}\z') {
            $action = "RestorePanel -UpdateId $($pending.id) -PanelPid $PID"
            $notice = 'A Control Panel update was interrupted. Restore the previous panel now? Hosting and recording can continue.'
        }
        if ([Windows.Forms.MessageBox]::Show($notice, 'GPBB Harmoni update', 'YesNo', 'Warning') -eq 'Yes') {
            $repair = Join-Path $InstallRoot 'deploy/windows/installer/Install-Harmoni.ps1'
            Start-Process -FilePath $PowerShellPath -WindowStyle Hidden -ArgumentList ('-NoProfile -STA -ExecutionPolicy RemoteSigned -File "{0}" -InstallAction {1}' -f $repair, $action)
        }
        return
    }
    $site = Read-JsonFile $ProfilePath
    if (-not $site -or -not (Test-Path -LiteralPath $OperatorRoot)) {
        [void][Windows.Forms.MessageBox]::Show('Sign in to the installed AV profile or repair Harmoni from its setup package.', 'GPBB Harmoni')
        return
    }
    . (Join-Path $PSScriptRoot 'PanelCommands.ps1')
    . (Join-Path $PSScriptRoot 'Settings.ps1')
    . (Join-Path $PSScriptRoot 'Updates.ps1')
    . (Join-Path $PSScriptRoot 'UpdateView.ps1')
    try { Connect-PanelController }
    catch {
        [void][Windows.Forms.MessageBox]::Show($_.Exception.Message, 'GPBB Harmoni', 'OK', 'Warning')
        return
    }
    $initialized = $true
} finally {
    if (-not $initialized) {
        $uiMutex.ReleaseMutex()
        $uiMutex.Dispose()
    }
}

$iconPath = Join-Path $InstallRoot 'shared/brand/assets/harmoni.ico'
$theme = Read-JsonFile (Join-Path $InstallRoot 'shared/theme.json')
$appearance = Get-PanelAppearance
$release = Read-JsonFile (Join-Path $InstallRoot 'release.json')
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
$form.ClientSize = New-BoothSize 1040 520
$form.MinimumSize = New-BoothSize 350 490
$form.Font = $form.Typeface('Segoe UI', 12)
if (Test-Path -LiteralPath $iconPath) { $form.Icon = [Drawing.Icon]::new($iconPath, 64, 64) }
$menu = [Windows.Forms.MenuStrip]::new()
$menu.CanOverflow = $true
$form.MainMenuStrip = $menu
$form.Controls.Add($menu)
$viewport = [Windows.Forms.Panel]::new()
$viewport.Dock = 'Fill'
$viewport.AutoScroll = $false
$form.Controls.Add($viewport)
$viewport.BringToFront()
$content = [Windows.Forms.Panel]::new()
$content.Dock = 'Fill'
$viewport.Controls.Add($content)
# Progress and the action card share one rectangle in the fixed viewport.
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
$operationRetry.AutoSize = $true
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
    detailsPage = 0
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
$serverLamp.TextAlign = 'MiddleRight'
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
$archiveButton = [Harmoni.ActionButton]::new()
$archiveButton.Visible = $false
$archiveButton.Add_Click({ Request-ArchiveSync $archiveButton.Tag })
$archiveState = [Windows.Forms.Label]::new()
$archiveState.AccessibleRole = 'StatusBar'
$archiveScope = [Windows.Forms.Label]::new()
$archiveTime = [Windows.Forms.Label]::new()
foreach ($item in $archiveState,$archiveScope,$archiveTime) {
    $item.UseMnemonic = $item.Visible = $false
    $item.AutoEllipsis = $true
    $item.TextAlign = 'MiddleLeft'
    $content.Controls.Add($item)
}
$detailsToggle = [Harmoni.ActionButton]::new()
$detailsToggle.Add_Click({ Switch-PanelDetails })
$detailPager = New-PanelPager $summary 'details page'
$detailPager.prev.Add_Click({ $ui.detailsPage--; Show-Status })
$detailPager.next.Add_Click({ $ui.detailsPage++; Show-Status })
$summaryDivider = [Windows.Forms.Panel]::new()
$archiveStrip = [Windows.Forms.Panel]::new()
$archiveStrip.AccessibleName = 'Archive by service date'
$archiveTitle = [Windows.Forms.Label]::new()
$archiveTitle.TextAlign = 'MiddleLeft'
$archiveStrip.Controls.Add($archiveTitle)
$archiveCells = foreach ($index in 0..2) {
    $key = [Windows.Forms.Label]::new()
    $value = [Windows.Forms.Label]::new()
    $key.TextAlign = $value.TextAlign = 'MiddleLeft'
    $key.UseMnemonic = $value.UseMnemonic = $false
    $key.AutoEllipsis = $value.AutoEllipsis = $true
    $archiveStrip.Controls.AddRange(@($key,$value))
    @{ key = $key; value = $value }
}
$archivePager = New-PanelPager $archiveStrip 'archive page'
foreach ($arrow in $archivePager.prev,$archivePager.next) {
    $arrow.Add_PreviewKeyDown({
        param($Sender, $Event)
        if ($Event.KeyCode -in 'Left','Right') { $Event.IsInputKey = $true }
    })
    $arrow.Add_KeyDown({
        param($Sender, $Event)
        if ($Event.KeyCode -eq 'Left') { $archivePager.prev.PerformClick() }
        elseif ($Event.KeyCode -eq 'Right') { $archivePager.next.PerformClick() }
        else { return }
        $Event.SuppressKeyPress = $true
    })
    $arrow.Add_Click({
        param($Sender, $Event)
        $ui.archivePage = $Sender.Tag
        Show-Status
    })
}
$summary.Controls.AddRange(@($summaryDivider,$archiveStrip))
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
foreach ($button in @($primary, $secondary, $alternate, $openLocal, $recoveryLink, $archiveButton, $detailsToggle)) {
    $button.FlatStyle = 'Flat'
    $button.UseMnemonic = $false
    $content.Controls.Add($button)
}
$card.SendToBack()
$publicLinks = [Windows.Forms.LinkLabel]::new()
$publicLinks.Text = $publicLinks.AccessibleName = 'See public links'
$publicLinks.LinkBehavior = 'AlwaysUnderline'
$publicLinks.AutoSize = $true
$publicLinks.Cursor = [Windows.Forms.Cursors]::Hand
$publicLinks.Add_LinkClicked({ Show-PublicSites })
$header.Controls.Add($publicLinks)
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
    $operationHint.Font = $form.Typeface('Segoe UI Semibold', 12)
    $operationRetry.Font = $form.Typeface('Segoe UI Semibold', 13)
    $operationMessage.Font = $form.Typeface('Segoe UI', 13)
    $operationTime.Font = $form.Typeface('Segoe UI', 11)
    foreach ($stage in $stageList) { $stage.ScaleFactor = $boothScale }
    foreach ($item in $primary,$secondary,$alternate,$openLocal,$recoveryLink,$archiveButton,$detailsToggle) { $item.ScaleFactor = $boothScale }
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
        $lines = Get-PanelLogLines
        if ($lines) {
            foreach ($line in $lines) { Add-HealthLogLine $view $line }
            $view.ScrollToCaret()
        } else { Set-BoothCheck $view pending 'No host or route checks have been recorded yet.' }
    } catch { Set-BoothCheck $view failed 'The recent log could not be read. Check the operator folder permissions.' }
    $close = Add-SetupButton $window 'Close' 445 360 132
    $close.Add_Click({ $window.Close() })
    $window.CancelButton = $close
    try { [void]$window.ShowDialog($form) } finally { $window.Dispose() }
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
    $savedPath = Get-SupportReportPath $record.id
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
            Save-SupportReport $record $short $note.Text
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
    $note.Text = Get-SupportReportNote $record.id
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
Add-MenuAction $maintenance 'Set up online archive' {
    if (Test-ArchiveRequest) { return }
    Show-BoothSettings -Archive
    $ui.nextPoll = [DateTime]::MinValue
} -StoppedOnly
$archiveMenu = $stoppedItems[$stoppedItems.Count - 1]
Add-MenuAction $maintenance 'Repair installation' {
    Start-PanelRepair
    $form.Close()
} -StoppedOnly
Add-MenuAction $maintenance 'Uninstall Harmoni' {
    Start-Process -FilePath (Join-Path $PSScriptRoot 'Open-Harmoni.exe') -ArgumentList '-Uninstall' -WorkingDirectory $PSHOME -ErrorAction Stop
    $form.Close()
} -StoppedOnly
[void]$maintenance.DropDownItems.Add([Windows.Forms.ToolStripSeparator]::new())
Add-MenuAction $maintenance 'Test locally' { Invoke-Controller 'local_routes' } -Exclusive
Add-MenuAction $maintenance 'Public links and tunnel settings' { Show-PublicSites }
Add-MenuAction $maintenance 'Retry public connector' { Invoke-Controller 'retry_connector' } -Exclusive
Add-MenuAction $maintenance 'Open recording folder in File Explorer' {
    try { Open-PanelRecordings }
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
Add-MenuAction $help 'About Harmoni' {
    $about = "Harmoni host $($release.version)`r`nRevision $($release.revision)"
    if ($release.panel_version) { $about += "`r`n`r`nControl Panel $($release.panel_version)`r`nRevision $($release.panel_revision)" }
    $about += "`r`n`r`nWebsites $($updates.web.version)`r`nRevision $($updates.web.revision)"
    [void][Windows.Forms.MessageBox]::Show($about, 'About Harmoni')
}
$themeMenu = $menu.Items.Add('Appearance')
foreach ($choice in @('System', 'Day', 'Night')) {
    $item = $themeMenu.DropDownItems.Add($choice)
    $item.Add_Click({
        param($Sender, $Event)
        $script:appearance = [string]$Sender.Text
        Save-PanelAppearance $appearance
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

function Set-PanelSummary($Rows, $Palette, [int]$X, [int]$Y, [int]$Width, [string]$Stamp = '') {
    $stampHeight = if ($Stamp) { 20 } else { 0 }
    $days = @(Get-ArchivePages $ui.status.archive)
    $stripHeight = 0
    if ($days.Count) {
        # Set the height from the largest day, never the selected page.
        $stripHeight = if ($Width -lt 650) {
            $most = ($days | ForEach-Object { $_.items.Count } | Measure-Object -Maximum).Maximum
            38 + 22 * $most
        } elseif ($Width -lt 900) { 82 } else { 44 }
        # A height-constrained window, or a window resized while open, can
        # have only one check's worth of room. Keep every receipt reachable.
        if ($form.DetailsOpen -and $form.DetailsHeight -lt $stripHeight + 32 + $stampHeight) {
            $stripHeight = 0
            foreach ($entry in $ui.status.archive.details) {
                $Rows += @{ name = $entry.name; result = $entry.result; issue = ($entry.result -eq 'Needs attention') }
            }
        }
    } else { $ui.archivePage = $null }
    while ($summaryRows.Count -lt $Rows.Count) {
        $key = [Windows.Forms.Label]::new()
        $dot = [Windows.Forms.Label]::new()
        $dot.TextAlign = 'MiddleCenter'
        $value = [Windows.Forms.Label]::new()
        $key.UseMnemonic = $false
        $value.UseMnemonic = $false
        $key.AutoEllipsis = $value.AutoEllipsis = $true
        $key.TextAlign = $value.TextAlign = 'MiddleLeft'
        $summary.Controls.Add($key)
        $summary.Controls.Add($dot)
        $summary.Controls.Add($value)
        $summaryRows.Add(@{ key = $key; dot = $dot; value = $value })
    }
    $setupChecks = $phase -eq 'stopped' -and -not $ui.transition
    $columns = if ($setupChecks -and $Width -ge 688) { 2 }
        elseif ($setupChecks) { 1 }
        else { [Math]::Max(1, [int][Math]::Floor($Width / 275)) }
    $cell = [int][Math]::Floor($Width / $columns)
    # Measure the current checks for the next explicit expansion. While open,
    # fit new results into the existing area so polls and paging never resize it.
    $rowHeight = if ($narrow -or $setupChecks) { 44 } else { 26 }
    $needed = [int][Math]::Ceiling($Rows.Count / $columns)
    $maxRows = if ($setupChecks) { 6 } else { 4 }
    $ui.detailsRequest = [Math]::Max(52, $stampHeight + [Math]::Min($maxRows, $needed) * $rowHeight + $stripHeight)
    $height = if ($form.DetailsOpen) { $form.DetailsHeight } else { $ui.detailsRequest }
    $gridHeight = $height - $stripHeight - $stampHeight
    # On a short landscape screen, the six setup checks fit on single
    # lines at full width. Keep the second line available in narrow cells.
    $minimumRow = if ($setupChecks -and $cell -ge 480) { 24 } else { [Math]::Min($rowHeight, 36) }
    # Keep the two pagers apart. Give overflow checks a header when it fits.
    $pageHeader = $gridHeight -lt $needed * $minimumRow -and $gridHeight -ge 76 -and -not $Stamp
    if ($pageHeader) {
        $Stamp = 'Checks'
        $stampHeight = 34
        $gridHeight -= $stampHeight
    }
    $summaryStamp.Visible = [bool]$Stamp
    $summaryStamp.TextAlign = 'MiddleLeft'
    $summaryStamp.Font = $form.Typeface('Segoe UI', $(if ($narrow) { 9 } else { 10 }))
    $summaryStamp.Text = $Stamp
    $summaryStamp.ForeColor = $Palette.secondary
    $summaryStamp.AutoEllipsis = $true
    Set-BoothBounds $summaryStamp 10 0 $(if ($pageHeader) { $Width - 130 } else { $Width - 16 }) $stampHeight
    $lines = [Math]::Max(1, [int][Math]::Floor($gridHeight / $minimumRow))
    $perPage = $columns * $lines
    $pages = [int][Math]::Ceiling($Rows.Count / $perPage)
    $section = if ($ui.transition) { $ui.transition.action } else { $phase }
    if ($section -ne $ui.detailsSection) {
        $ui.detailsSection = $section
        $ui.detailsPage = 0
    }
    $ui.detailsPage = [Math]::Max(0, [Math]::Min([int]$ui.detailsPage, $pages - 1))
    $first = $ui.detailsPage * $perPage
    $lineHeight = [Math]::Min(52, [int][Math]::Floor($gridHeight / [Math]::Min($lines, $needed)))
    $summary.Visible = $form.DetailsOpen
    $summary.BackColor = $palette.field
    Set-BoothBounds $summary $X $Y $Width $height
    $summaryDivider.Visible = $columns -eq 2
    $summaryDivider.BackColor = if ($palette.divider) { $palette.divider } else { $palette.text }
    Set-BoothBounds $summaryDivider $cell ($stampHeight + 7) 1 ($gridHeight - 14)
    Set-ArchiveStrip $days $Width ($height - $stripHeight) $stripHeight
    $size = if ($pageHeader) { 30 } else { [Math]::Min(32, $lineHeight - 2) }
    $pagerTop = if ($pageHeader) { 2 } else { $stampHeight + [int](($lineHeight - $size) / 2) }
    Set-PanelPager $detailPager $ui.detailsPage $pages ($Width - 6) $pagerTop $size
    for ($i = 0; $i -lt $summaryRows.Count; $i++) {
        $line = $summaryRows[$i]
        if ($i -ge $Rows.Count) {
            $line.key.Visible = $false
            $line.dot.Visible = $false
            $line.value.Visible = $false
            continue
        }
        $row = $Rows[$i]
        $result = Format-PanelStatus $row.result
        $line.key.ForeColor = $Palette.secondary
        if ($row.cached) {
            $line.dot.Text = [string][char]0x25CF
            $line.dot.AccessibleName = 'Last known status'
            $line.dot.ForeColor = $Palette.secondary
        } elseif ($row.check) {
            Set-BoothCheck $line.dot $row.check $row.name -MarkOnly -Dark:($Palette.surface.GetBrightness() -lt 0.5)
            if ($row.check -eq 'passed') { $line.dot.Text = [string][char]0x25CF }
        } else {
            $pending = $row.result -in @('Pending','Confirmation pending','Awaiting start','Skipped','Saving','Starting','Stopping','Unconfirmed','Checking','Reconnecting','Waiting') -or ($row.issue -and $row.action)
            $line.dot.Text = if ($pending) { [string][char]0x25CB } else { [string][char]0x25CF }
            $line.dot.AccessibleName = if ($pending) { 'Pending' } elseif ($row.issue) { 'Needs attention' } elseif ($row.informational) { 'Information' } else { 'OK' }
            $line.dot.ForeColor = if ($pending) { $Palette.caution } elseif ($row.issue) { $Palette.fault } elseif ($row.informational) { $Palette.secondary } else { $Palette.live }
        }
        $line.value.ForeColor = if ($row.issue -or $row.cached) { $line.dot.ForeColor } else { $Palette.text }
        $slot = $i % $perPage
        $left = ($slot % $columns) * $cell
        $top = $stampHeight + [int][Math]::Floor($slot / $columns) * $lineHeight
        $space = if ($pages -gt 1 -and -not $pageHeader -and $slot -eq $columns - 1) { $cell - 116 } else { $cell }
        $split = [int]($space * 0.405)
        $line.key.Text = $row.name -replace '[\r\n]+', ' '
        $line.value.Text = $result
        $line.key.Font = $form.Typeface('Segoe UI', 10)
        $line.value.Font = $form.Typeface('Segoe UI Semibold', 10)
        $line.dot.Font = $form.Typeface('Segoe UI Symbol', 10)
        $line.key.Visible = $line.dot.Visible = $line.value.Visible = $i -ge $first -and $i -lt $first + $perPage
        Set-BoothBounds $line.key ($left + 10) $top ($split - 11) $lineHeight
        Set-BoothBounds $line.dot ($left + $split) $top 18 $lineHeight
        Set-BoothBounds $line.value ($left + $split + 20) $top ($space - $split - 24) $lineHeight
    }
}

function Set-Timeline($Stages, $Workflow, $Current, $ServicePosition, $Palette, [int]$Width) {
    $snapshot = $ui.status.snapshot
    $phase = $ui.status.phase
    $performed = @($snapshot.services | Where-Object { $_.state -in @('live', 'ending', 'ended', 'interrupted') }).Count
    $finishing = $ui.transition -and $ui.transition.action -notin 'start','cancel_start'
    $complete = $phase -eq 'complete' -and -not $ui.transition
    $title = if ($complete) { "$Workflow   /   Run complete" } else { "$Workflow   /   Step $($Current + 1) of $($Stages.Count)" }
    $top = Set-PanelHeader $title $phase $Palette $Width
    $cardWidth = [int][Math]::Floor($Width / $Stages.Count)
    $cardHeight = if ($Width -lt 580) { 36 } else { 64 }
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
        $stage.Font = $form.Typeface($(if ($i -eq $Current) { 'Segoe UI Semibold' } else { 'Segoe UI' }), $(if ($Width -lt 790) { 10 } else { 11 }))
        $stage.ForeColor = if ($i -eq $Current) { $Palette.text } else { $Palette.secondary }
        $stage.BackColor = $timeline.BackColor
        $stage.ConnectLeft = $i -gt 0
        $stage.ConnectRight = $i -lt ($Stages.Count - 1)
        $stage.Flag = $flag
        $stage.Tag = @{ flag = $flag }
        Set-BoothBounds $stage ($cardWidth * $i) $top $cardWidth $cardHeight
    }
    return $top + $cardHeight + 3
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
    if (-not $Starting) {
        foreach ($recording in $ui.status.snapshot.recording_outcomes) {
            @{ name = "$($recording.service_name) recording"; result = Get-RecordingResult $recording; cached = $true }
        }
    }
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
    foreach ($control in $card,$startHint,$skipHint,$recoveryLink,$statusHeading,$instruction,$feedback,$routeFeedback) { $control.Visible = $false }
    $current = if ($starting) { 0 } elseif ($Action -eq 'cancel_start') { 1 } else { $Stages.Count - 1 }
    $frame = Set-PanelFrame
    Set-ProgressCard
    $stamp = if ($starting) { 'Waiting for the first site check' }
        elseif ($ui.statusAt) { 'Last known status - ' + $ui.statusAt.ToOffset([TimeSpan]::FromHours(8)).ToString('HH:mm:ss') + ' SGT' }
        else { 'Last known status' }
    $rows = @(Get-TransitionRows $starting $unconfirmed)
    Set-PanelFooter $rows $stamp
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
    $availableWidth = [Math]::Max(318, [int][Math]::Floor($viewport.ClientSize.Width / $boothScale) - 32)
    # Subtract the actual pixel allocation before converting back to logical
    # units. This keeps the card still at fractional display scaling.
    $viewHeight = [int][Math]::Floor(($viewport.ClientSize.Height - $form.Pixels($form.DetailsHeight)) / $boothScale)
    $narrow = $availableWidth -lt 688
    $viewport.BackColor = $content.BackColor = $palette.surface
    $viewport.ForeColor = $palette.text
    $action = Get-HostTransition $busy
    if ($action) {
        Show-HostProgress $action $palette $stages $workflow $servicePosition
        return
    }
    $ui.transition = $null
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
        $next = 'Harmoni has stopped. Check the recordings before leaving.'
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
    $frame = Set-PanelFrame
    $controlWidth = $availableWidth - 2 * $frame.inset
    $controlX = 16 + $frame.inset
    Set-BoothBounds $card 16 $frame.top $availableWidth $frame.height
    $card.Visible = $true
    $card.BackColor = $palette.field
    foreach ($label in $statusHeading,$instruction,$startHint,$skipHint,$feedback,$routeFeedback) {
        $label.BackColor = $palette.field
        $label.ForeColor = $palette.secondary
    }
    $statusHeading.ForeColor = $palette.text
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
    if ($fault) { $messages += $fault }
    if ($routeFailures) { $messages += 'Check public access for ' + ($routeFailures -join ', ') + '.' }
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
    $feedback.Text = $messages -join [Environment]::NewLine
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
    $focusAdmin = $primary.Focused -and $primary.Tag -eq 'admin' -and $secondAction -eq 'admin'
    $actionY = Set-PanelActions
    Set-PanelInstructions $actionY
    if ($focusAdmin) { [void]$secondary.Focus() }
    Set-MaintenanceState -Busy:([bool]$busy)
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
            if ($phase -eq 'running' -and $outcome.service_id -eq $state.service_id) { continue }
            $rows += @{ name = "$($outcome.service_name) recording"; result = (Get-RecordingResult $outcome); issue = ($outcome.state -in @('failed','recoverable')) }
        }
        if ($phase -eq 'running' -and $current -eq 3) { $rows += @{ name = 'KU2'; result = 'Awaiting start' } }
        if ($phase -eq 'complete' -and $ui.status.completed_command -eq 'skip_ku2') { $rows += @{ name = 'KU2'; result = 'Skipped' } }
        if ($phase -eq 'running') {
            # Audio, captions and the current recording are already pinned
            # above Details. Group the six route checks on the first page.
            $otherRows = $rows
            $rows = @()
            foreach ($scope in 'Public','Local') {
                foreach ($role in 'Viewer','Admin','Verifier') {
                    $display = Get-RouteDisplay $ui.status.routes.$role $scope
                    $label = "$scope $role"
                    if ($display.check -ne 'passed') { $label += "`r`n$($display.age)" }
                    $rows += @{ name = $label; result = $display.result; check = $display.check; issue = ($display.check -ne 'passed') }
                }
            }
            $rows += $otherRows
        } else {
            $rows += @{ name = 'Host'; result = $phase; issue = ($phase -in @('recovery','interrupted')) }
        }
    }
    Set-PanelFooter $rows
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
    if ($ui.drawing -or $form.WindowState -eq 'Minimized') { return }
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
                try { Open-PanelRecordings }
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
    if (($ui.queued -or $ui.archiveRequest) -and $Event.CloseReason -eq 'UserClosing') {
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
