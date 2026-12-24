# Use the actual panel dispatcher with an isolated worker. No host, devices
# or WinForms event loop are required for these checks.
param([switch]$DispatcherOnly)

$ErrorActionPreference = 'Stop'
$path = (Resolve-Path (Join-Path $PSScriptRoot '../../deploy/windows/launcher/ControlPanel.ps1')).Path
$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$errors)
if ($errors.Count) { throw ($errors -join [Environment]::NewLine) }
. (Join-Path $PSScriptRoot '../../deploy/windows/launcher/PanelCommands.ps1')
$functions = @('Get-SiteVerdict', 'Get-ProgressText', 'Get-RouteTime', 'Get-RecordingResult', 'Get-PanelSetup')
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
function Open-Admin { throw 'Unexpected Admin Dashboard launch in the panel test.' }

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
foreach ($action in @('start','local_routes','routes','retry_connector','cancel_start','close_day','skip_ku2','emergency_end','drain','retry_export','reconcile')) {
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

$checks = @{}
foreach ($role in @('viewer','admin','verifier')) { $checks[$role] = @{ local = 'ready'; public = 'ready' } }
if (-not (Get-SiteVerdict $checks).passed) { throw 'Six healthy routes failed validation.' }
$checks.admin.public = 'awaiting verification'
$checks.verifier.public = $null
$mixed = Get-SiteVerdict $checks
if ($mixed.passed -or $mixed.message -notlike '*4 of 6*Admin (public) - awaiting verification*Verifier (public) - no result*') {
    throw 'The site check failed to identify missing or blocked routes.'
}
if (-not (Get-SiteVerdict $checks -LocalOnly).passed) { throw 'Public status blocked a local-only check.' }
if ((Get-SiteVerdict $null -LocalOnly).passed) { throw 'Missing results reported success.' }

# Only an explicit stopped request may queue a transfer. Preserve the target
# through a background poll, but let a queued Start server take priority.
. (Join-Path $PSScriptRoot '../../deploy/windows/launcher/PanelLayout.ps1')
. (Join-Path $PSScriptRoot '../../deploy/windows/launcher/Settings.ps1')
$sent.Clear()
$archiveFixture = @{
    enabled = $true; state = 'partial'; target = 'known'; can_sync = $true
    service_date = '2026-12-20'; scope = 'KU1 and KU2'; total = 2; confirmed = 1
    last_synced = '2026-12-20T04:24:00Z'
    details = @(
        @{ name = '2026-12-20 KU1'; result = 'Synced' }
        @{ name = '2026-12-20 KU2'; result = 'Pending' }
        @{ name = '2026-12-20 Handoff'; result = 'Confirmation pending' }
    )
}
$ui = @{ status = @{ phase = 'running'; archive = $archiveFixture }; nextPoll = [DateTime]::MaxValue }
Request-ArchiveSync 'known'
$ui.status.phase = 'stopped'
Request-ArchiveSync 'other'
if ($sent.Count) { throw 'Live or stale archive actions were accepted.' }
$ui.job = @{ action = 'status'; background = $true }
Request-ArchiveSync 'known'
$archiveFixture.target = 'changed'
$ui.job = $null
Start-NextRequest
if ($sent.Count) { throw 'A stale queued sync was silently retargeted.' }
$archiveFixture.target = 'known'
$ui.job = @{ action = 'status'; background = $true }
Request-ArchiveSync 'known'
Invoke-Controller 'start'
$ui.job = $null
Start-NextRequest
if ($sent.Count -ne 1 -or $ui.job.action -ne 'start' -or $ui.archiveRequest) { throw 'Sync blocked Start server.' }
$ui.job = $null
$sent.Clear()
Request-ArchiveSync 'known'
Request-ArchiveSync 'known'
if ((Get-PanelAction) -or $sent.Count -ne 1 -or $ui.job.action -ne 'sync_archive' -or
    $ui.job.payload.target -cne 'known' -or $ui.job.payload.command_id -cnotmatch '^[a-f0-9]{32}$') {
    throw 'Repeated input blocked hosting or sent duplicate sync requests.'
}
$worker = [PowerShell]::Create()
[void]$worker.AddScript({ throw 'Lost reply' })
$ui.job.worker = $worker
$ui.job.result = $worker.BeginInvoke()
Complete-PanelRequest
Start-NextRequest
if ($sent.Count -ne 2 -or $ui.job.action -ne 'status' -or (Get-PanelAction) -or (Test-ArchiveReady 'known')) {
    throw 'A lost sync reply triggered a resubmission or blocked live controls.'
}
$display = Get-ArchiveDisplay $archiveFixture
if ($display.text -notlike 'Partly synced*1 of 2' -or $display.scope -ne '20 Dec KU2 pending' -or
    $display.stamp -ne 'Last synced 20 Dec, 12:24 PM SGT' -or (Get-ArchiveDisplay @{}).stamp -ne 'No confirmed sync yet') {
    throw 'Service scope or the last confirmed Singapore time was lost.'
}
$unknown = Get-ArchiveDisplay @{ state = 'unconfirmed'; total = 2; confirmed = 0; scope = 'KU1 and KU2' }
$received = Get-ArchiveDisplay @{ state = 'synced'; last_synced = '2026-12-20T23:05:00Z' }
if ($unknown.text -cne 'Confirmation pending' -or $unknown.scope -ne 'KU1 and KU2' -or
    $received.text -ne 'Synced' -or $received.stamp -ne '21 Dec, 7:05 AM SGT') {
    throw 'An unknown receipt invented coverage or a verified time lost the Singapore date.'
}
Write-Output 'Stopped archive requests, lost replies, live priority and confirmed Singapore time passed.'
if (@(Get-ArchivePages @{}).Count -or @(Get-ArchivePages @{ enabled = $true; details = @() }).Count) {
    throw 'Empty or disabled archives must not add a page.'
}
$entries = @(foreach ($result in 'Synced','Pending','Needs attention','Confirmation pending') {
    @{ name = '2026-12-20 Christmas & Thanksgiving'; result = $result }
})
$pages = @(Get-ArchivePages @{ enabled = $true; details = $entries })
if ($pages.Count -ne 2 -or $pages[0].items.Count -ne 3 -or $pages[1].items.Count -ne 1 -or
    $pages[0].items[1].name -cne 'Christmas & Thanksgiving' -or $pages[0].items[2].result -ne 'Needs attention' -or
    $pages[1].items[0].result -ne 'Confirmation pending' -or $pages[1].id -eq $pages[0].id) {
    throw 'Named services, duplicate names or extra entries were lost.'
}
if ($DispatcherOnly) { return }

# Construct the real controls without running startup, timers, or the message
# loop. Exercise the same layout functions the panel uses after a status poll.
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
$iconPath = Join-Path $PSScriptRoot 'fixture-missing-icon.ico'
$theme = (Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot '../../shared/theme.json')) | ConvertFrom-Json
$appearance = 'Day'
$site = @{ workflow = 'KU' }
if ((Get-CloudflareTunnelsUrl) -ne 'https://dash.cloudflare.com/?to=/:account/tunnels') { throw 'Missing account selector.' }
$site.cloudflare_account_id = '0123456789abcdef0123456789abcdef'
if ((Get-CloudflareTunnelsUrl) -ne "https://dash.cloudflare.com/$($site.cloudflare_account_id)/tunnels") { throw 'Incorrect tunnel URL.' }
$source = [IO.File]::ReadAllText($path)
$start = $source.IndexOf('$previousDpi = [IntPtr]::Zero')
$end = $source.IndexOf('function Get-Palette')
if ($start -lt 0 -or $end -lt $start) { throw 'Could not identify panel control initialization.' }
. ([scriptblock]::Create($source.Substring($start, ($end - $start))))
$layoutNames = @('Get-Palette','Format-PanelStatus','Set-StopButtonStyle','Get-RouteDisplay','Add-HealthLogLine','Measure-PanelText','Set-PanelSummary','Set-Timeline','Update-PanelLayout','Show-Status')
$layoutNames += @('Show-HostProgress','Get-StepDelay','Get-TransitionRows','Invoke-ProgressRetry','Get-HostTransition')
foreach ($node in $ast.FindAll({
    param($item)
    $item -is [Management.Automation.Language.FunctionDefinitionAst] -and $item.Name -in $layoutNames
}, $true)) { . ([scriptblock]::Create($node.Extent.Text)) }
function Complete-FixtureStatus([string]$Json) {
    $worker = [PowerShell]::Create()
    [void]$worker.AddScript({ param($json) $json | ConvertFrom-Json }).AddArgument($Json)
    $ui.job = @{ action = 'status'; background = $true; worker = $worker; result = $worker.BeginInvoke() }
    Complete-PanelRequest
    Show-Status
}
function Test-VisibleInPanel($Control) {
    # The fixture form stays hidden. WinForms reports Visible = false for
    # every descendant, so check each local override from child to form.
    while ($Control -and $Control -ne $form) {
        if ([ComponentModel.TypeDescriptor]::GetProperties($Control)['Visible'].ShouldSerializeValue($Control)) { return $false }
        $Control = $Control.Parent
    }
    return $Control -eq $form
}
function Assert-FitsParent($Control) {
    $bounds = [Drawing.Rectangle]::Inflate($Control.Parent.ClientRectangle, 2, 2)
    if (-not $bounds.Contains($Control.Bounds) -or $Control.Width -le 0 -or $Control.Height -le 0) {
        throw "Clipped $($Control.Text) at $($Control.Bounds) inside $($Control.Parent.ClientSize) during $($ui.status.phase)."
    }
}
function Assert-StableBounds($Control, $Expected) {
    foreach ($dimension in 'Left','Top','Width','Height') {
        if ([Math]::Abs($Control.$dimension - $Expected.$dimension) -gt 2) {
            throw "Panel control $($Control.Text) shifted from $Expected to $($Control.Bounds) during $($ui.status.phase)."
        }
    }
}
function Invoke-DetailsClick($Button) {
    # PerformClick ignores a hidden form. Exercise the real Click handler.
    $method = $Button.GetType().GetMethod('OnClick', [Reflection.BindingFlags]'NonPublic,Instance')
    $method.Invoke($Button, @([EventArgs]::Empty))
}
function Assert-DetailsPage {
    Assert-FitsParent $summary
    foreach ($child in $summary.Controls) {
        if (Test-VisibleInPanel $child) { Assert-FitsParent $child }
    }
    if (Test-VisibleInPanel $archiveStrip) {
        $shown = @($archiveStrip.Controls | Where-Object { Test-VisibleInPanel $_ })
        foreach ($control in $shown) {
            Assert-FitsParent $control
            foreach ($other in $shown) {
                if ($control -ne $other -and $control.Bounds.IntersectsWith([Drawing.Rectangle]::Inflate($other.Bounds,-1,-1))) {
                    throw "Archive overlap between $($control.Text) and $($other.Text)."
                }
            }
        }
    }
}
$panelReference = @{}
function Assert-DetailsLayout {
    $mainPane = if ($ui.transition) { $operation } else { $card }
    if ($form.DetailsOpen -or (Test-VisibleInPanel $summary) -or -not (Test-VisibleInPanel $detailsToggle) -or
        -not $detailsToggle.Enabled -or $detailsToggle.AccessibleName -notlike '*collapsed') {
        throw "Details must start collapsed and remain available during $($ui.status.phase)."
    }
    if ($form.AutoScroll -or $viewport.AutoScroll -or $content.AutoScroll -or $summary.AutoScroll) {
        throw 'The main panel must fit without scrolling.'
    }
    # At a fixed client size every phase uses the same space, including
    # startup and shutdown progress in place of the action card.
    if ($form.ClientSize -eq [Drawing.Size]::new(1024,560)) {
        $parts = @{ timeline = $timeline; card = $mainPane; toggle = $detailsToggle }
        foreach ($key in $parts.Keys) {
            if (-not $panelReference[$key]) { $panelReference[$key] = $parts[$key].Bounds }
            Assert-StableBounds $parts[$key] $panelReference[$key]
        }
    }
    $closed = $form.Bounds
    $clientWidth = $form.ClientSize.Width
    $pad = $content.Height - [Math]::Max($indicators.Bottom, $detailsToggle.Bottom)
    if ($pad -lt -1 -or $pad -gt $form.Pixels(8)) {
        throw "Collapsed Details left $pad pixels below the indicators."
    }
    $before = @{}
    foreach ($control in $timeline, $mainPane, $primary, $secondary, $alternate, $openLocal,
        $startHint, $skipHint, $recoveryLink, $indicators, $detailsToggle, $serverLamp, $publicLinks,
        $archiveButton, $archiveScope, $archiveState, $archiveTime) {
        if (Test-VisibleInPanel $control) {
            Assert-FitsParent $control
            $before[$control] = $control.Bounds
        }
    }
    Invoke-DetailsClick $detailsToggle
    $opened = $form.Bounds
    Show-Status
    if ($opened.Height -le $closed.Height -or $opened.Width -ne $closed.Width -or
        $form.ClientSize.Width -ne $clientWidth -or
        $opened -ne $form.Bounds -or $summary.Bottom -gt $content.Height -or
        $summary.Top -lt $indicators.Bottom - 1) {
        throw "Details did not grow the window just once, from $closed to $opened."
    }
    if (-not $form.DetailsOpen -or -not (Test-VisibleInPanel $summary) -or
        -not (Test-VisibleInPanel $summaryRows[0].value) -or $detailsToggle.AccessibleName -notlike '*expanded' -or
        ($ui.transition -and -not (Test-VisibleInPanel $summaryStamp))) {
        throw "Details did not show current information after refresh during $($ui.status.phase)."
    }
    Assert-DetailsPage
    if ((Test-VisibleInPanel $detailPager.next) -and $detailPager.next.Enabled) {
        Invoke-DetailsClick $detailPager.next
        Show-Status
        if ($ui.detailsPage -ne 1 -or (Test-VisibleInPanel $summaryRows[0].value) -or
            -not (Test-VisibleInPanel $detailPager.prev) -or -not $detailPager.prev.Enabled) {
            throw 'Details did not retain its second page on refresh.'
        }
        Assert-DetailsPage
        Invoke-DetailsClick $detailPager.prev
        if ($ui.detailsPage -ne 0 -or -not (Test-VisibleInPanel $summaryRows[0].value)) {
            throw 'Could not return to the first page of Details.'
        }
    }
    foreach ($control in $before.Keys) {
        Assert-StableBounds $control $before[$control]
        if (-not (Test-VisibleInPanel $control) -or ($control.Parent -eq $content -and
            $summary.Bounds.IntersectsWith([Drawing.Rectangle]::Inflate($control.Bounds,-1,-1)))) {
            throw "Details obscured $($control.Text) at $($form.ClientSize)."
        }
    }
    if ($form.Bounds -ne $opened) { throw 'Paging resized the panel.' }
    Invoke-DetailsClick $detailsToggle
    if ($form.DetailsOpen -or (Test-VisibleInPanel $summary) -or $form.Bounds -ne $closed) {
        throw "Closing Details failed to restore $closed, got $($form.Bounds)."
    }
}
function Assert-TransitionLayout([bool]$Start, [bool]$Delayed) {
    foreach ($item in $operationStep, $operationTitle, $operationTime, $timelineHeading, $detailsToggle) {
        if (-not (Test-VisibleInPanel $item)) { throw "Hidden transition content: $($item.Text)." }
        Assert-FitsParent $item
    }
    foreach ($item in $statusHeading, $instruction, $feedback, $routeFeedback, $primary, $secondary, $alternate, $openLocal, $publicLinks, $summary) {
        if (Test-VisibleInPanel $item) { throw "Stale dashboard control during a transition: $($item.Text)." }
    }
    $index = if ($Start) { 0 } else { 5 }
    $title = if ($Start) { 'Starting Harmoni' } else { 'Stopping Harmoni' }
    if ($stageList[$index].Tag.flag -ne 'Now' -or $timelineHeading.Text -like '*complete*' -or
        $operationTitle.Text -cne $title -or $operationStep.Font.Size -le $operationTitle.Font.Size -or
        $operationTime.Text -notlike 'Elapsed *' -or (Test-VisibleInPanel $operationHint) -eq $Start -or $tunnelMenu.Enabled) {
        throw "Wrong operation, workflow, clock or shutdown reminder during $title."
    }
    Assert-FitsParent $operation
    if ($operation.Bounds.IntersectsWith($timeline.Bounds) -or
        $operationTitle.Bounds.IntersectsWith($operationTime.Bounds) -or $operationTitle.Bottom -gt $operationStep.Top -or
        $operationTime.Bottom -gt $operationStep.Top) {
        throw "Overlapping or clipped controls during $title at $($form.ClientSize)."
    }
    if ((Test-VisibleInPanel $operationRetry) -ne $Delayed -or (Test-VisibleInPanel $operationDelay) -ne $Delayed) {
        throw "Retry visibility did not match the current step during $title."
    }
    if ($Delayed -and ($operationRetry -isnot [Windows.Forms.LinkLabel] -or $operationRetry.Text -cne 'Retry' -or
        $operationRetry.LinkBehavior -ne 'AlwaysUnderline' -or $operationDelay.Bottom -gt $operation.Height -or
        $operationRetry.Bounds.IntersectsWith($operationMessage.Bounds) -or
        $operationRetry.Bottom -gt $operationDelay.Height -or $operationRetry.Right -gt $operationDelay.Width)) {
        throw ("The underlined Retry link is missing or clipped at scale $boothScale. " +
            "Panel $($operation.Size), notice $($operationDelay.Bounds), " +
            "message $($operationMessage.Bounds), link $($operationRetry.Bounds).")
    }
}
function Assert-StatusOnlyRetry {
    $sent.Clear()
    $ui.nextPoll = [DateTime]::MaxValue
    Invoke-ProgressRetry
    Start-NextRequest
    Invoke-ProgressRetry
    Start-NextRequest
    if ($sent.Count -ne 1 -or $sent[0].action -ne 'status' -or -not $sent[0].background) {
        throw 'Retry must refresh status once, without resubmitting an unconfirmed command.'
    }
    $ui.job = $null
}
try {
    # Logical sizes must agree with native pixel bounds, including child dialogs.
    if ($boothScale -le 0 -or $form.ClientSize -ne (New-BoothSize 1040 520) -or
        $boothScale -ne [Harmoni.DisplayForm]::SystemScale()) {
        throw 'The Control Panel did not retain its logical width at the desktop DPI.'
    }
    $dialog = New-BoothDialog 'Setup fixture' 625
    try {
        $log = Add-SetupControl $dialog 'RichTextBox' 'Health log' 210
        $log.ReadOnly = $true
        foreach ($event in @('viewer local ready','admin local ready, public unavailable','Host starting')) {
            Add-HealthLogLine $log "2026-12-12 03:05:45 SGT  $event"
        }
        $n = 0
        foreach ($state in @('passed','failed','checking')) {
            $log.Select($log.GetFirstCharIndexFromLine($n),1)
            $mark = Get-BoothCheck $state -Dark:($log.BackColor.GetBrightness() -lt 0.5)
            if ($log.SelectedText -ne $mark.symbol -or $log.SelectionColor.ToArgb() -ne $mark.color.ToArgb()) {
                throw "Unexpected $state log indicator."
            }
            $n++
        }
        $log.Dispose()
        $dialog.ClientSize = New-BoothSize 710 565
        $button = Add-SetupButton $dialog 'Configure tunnel' 500 86 177
        $dialog.PerformLayout()
        if ($dialog.ClientSize.Width -ne [int](710 * $boothScale) -or $button.Left -ne [int](500 * $boothScale) -or
            $button.Width -ne [int](177 * $boothScale) -or $button.Right -gt $dialog.ClientSize.Width) {
            throw 'The booth dialog did not scale with the Control Panel.'
        }
        $footer = Add-SetupButton $dialog 'Back to Control Panel' 22 488 239
        $inputBox = Add-SetupControl $dialog 'TextBox' 'Recording folder' 150
        $inputBox.Text = 'D:\Example'
        [void]$dialog.Handle
        # Fit small laptop, portrait and large monitor work areas in succession.
        # Negative coordinates cover a second monitor to the left of the primary.
        foreach ($dpi in @(96,120,144,168,192,216,240,288,336,384,480,132,96)) {
            foreach ($screenSize in @(@(570,340),@(800,540),@(1366,720),@(1080,1860),@(1920,1032),@(3840,2080))) {
                $w,$h = $screenSize
                $work = [Drawing.Rectangle]::new(-$w,0,$w,$h)
                $dialog.FitDisplay($dpi,$work,[Drawing.Point]::new(-$w,0))
                $scale = $dialog.LayoutScale
                if (-not $work.Contains($dialog.Bounds) -or $scale -gt ($dpi / 96.0) -or
                    $button.Right -gt $dialog.DisplayRectangle.Right -or $footer.Bottom -gt $dialog.DisplayRectangle.Bottom -or
                    $inputBox.Text -ne 'D:\Example' -or [Math]::Abs($button.Width - 177*$scale) -gt 1) {
                    throw "Booth layout clipped controls, drifted or lost the folder at $dpi DPI on $w x $h."
                }
            }
        }
    } finally { $dialog.Dispose() }

    # Exercise the actual menu construction and availability checks.
    $menuStart = $source.IndexOf('function Add-MenuAction')
    $menuEnd = $source.IndexOf('function Measure-PanelText')
    . ([scriptblock]::Create($source.Substring($menuStart, $menuEnd - $menuStart)))
    $ui.status = @{ phase = 'checking' }
    [void]$form.Handle
    $form.FitDisplay(96,[Drawing.Rectangle]::new(0,0,1366,720),[Drawing.Point]::Empty)
    $form.ClientSize = [Drawing.Size]::new(1024,560)
    $form.PerformLayout()
    $frameHeight = $form.Height - $form.ClientSize.Height
    $worker = [PowerShell]::Create()
    [void]$worker.AddScript({ throw 'Waiting for pipe' })
    $ui.job = @{ action = 'status'; background = $true; worker = $worker; result = $worker.BeginInvoke() }
    Complete-PanelRequest
    Show-Status
    if ($ui.error -or $feedback.Text -or $routeFeedback.AccessibleName -notlike 'Checking*Waiting*' -or
        (Get-ProgressText 'start') -cne 'Starting Harmoni...') { throw 'Waiting for startup must not look like a failed check.' }
    if ($ui.queued -or $ui.transition) { throw 'A disconnected panel must not invent a startup.' }
    Assert-DetailsLayout
    if (-not $panelReference.card) { throw 'The Control Panel could not fit a 1024 x 560 client area.' }

    # Keep the bottom edge inside the work area, then undo any temporary
    # shift when closing. A full-height window must fit the checks in place.
    $work = [Drawing.Rectangle]::new(0,0,1366,720)
    $form.Top = $work.Bottom - $form.Height
    $bottomAligned = $form.Bounds
    Invoke-DetailsClick $detailsToggle
    if ($form.Height -le $bottomAligned.Height -or -not $work.Contains($form.Bounds)) {
        throw 'Details failed to expand within the monitor at the bottom edge.'
    }
    Invoke-DetailsClick $detailsToggle
    if ($form.Bounds -ne $bottomAligned) { throw 'Details did not restore the bottom-aligned window.' }
    $form.Top = 0
    $form.Height = $work.Height
    $fullHeight = $form.Bounds
    Invoke-DetailsClick $detailsToggle
    Assert-DetailsPage
    if ($form.Bounds -ne $fullHeight -or $summary.Bounds.IntersectsWith($card.Bounds)) {
        throw 'Details moved a full-height window or covered the action card.'
    }
    Invoke-DetailsClick $detailsToggle
    $form.ClientSize = [Drawing.Size]::new(1024,560)
    $form.PerformLayout()
    Show-Status
    $ui.setup = @{ complete = $false; canStart = $false; rows = @(
        @{ name = 'Installed'; result = 'Ready'; action = 'guide' }
        @{ name = 'Example'; result = 'Choose a folder'; issue = $true; action = 'recordings' }
    ) }
    $idle = '{"phase":"stopped","checking_command_id":{},"last_command_id":null}'
    foreach ($value in @($idle, '{"phase":"stopped","checking_command_id":null}', '{"phase":"stopped","checking_command_id":"invalid"}')) {
        Complete-FixtureStatus $value
        if ((Get-PanelAction) -or -not $primary.Enabled -or $primary.Tag -ne 'setup' -or
            $primary.Text -ne 'Continue setup' -or -not $tunnelMenu.Enabled -or $statusHeading.Text -ne 'Continue setting up this PC') {
            throw 'A stopped controller blocked first-run setup.'
        }
    }
    $uninstallMenu = @($stoppedItems | Where-Object { $_.Text -eq 'Uninstall Harmoni' })
    if ($archiveMenu.Text -ne 'Set up online archive' -or $stoppedItems.Count -ne 9 -or
        $uninstallMenu.Count -ne 1 -or ($stoppedItems | Where-Object { -not $_.Enabled })) {
        throw 'Stopped maintenance actions failed to unlock.'
    }
    Assert-DetailsLayout
    $ui.setup.canStart = $true
    Show-Status
    if ($primary.Tag -ne 'setup' -or (Test-VisibleInPanel $secondary) -or $alternate.Tag -ne 'guide') {
        throw 'Saving access exposed Start server before the setup checks finished.'
    }
    $id = [Guid]::NewGuid().ToString('N')
    foreach ($command in @('close_day','retry_export')) {
        $expected = if ($command -eq 'retry_export') { 'Checking export outcome...' } else { 'Checking stop outcome...' }
        $pending = @{ phase = 'stopped'; checking_command_id = $id; checking_command = $command; last_command_id = $id } | ConvertTo-Json
        Complete-FixtureStatus $pending
        Complete-FixtureStatus $pending
        $heading = if ($command -eq 'retry_export') { $statusHeading } else { $operationStep }
        if ($command -eq 'close_day') {
            Assert-TransitionLayout $false $true
            Assert-StatusOnlyRetry
            if ($ui.reconcile.payload.command_id -cne $id) { throw 'Retry lost the original stop receipt.' }
        }
        if ((Get-PanelAction) -ne 'reconcile' -or $primary.Enabled -or $tunnelMenu.Enabled -or $uninstallMenu[0].Enabled -or
            -not (Test-VisibleInPanel $heading) -or $heading.Text -ne $expected) {
            throw 'A real pending command must still block duplicate actions.'
        }
        Complete-FixtureStatus ($idle.Replace('"last_command_id":null', ('"last_command_id":"' + $id + '"')))
        if ($ui.reconcile -or $ui.error -or $ui.notice -notlike '*confirmed*' -or -not $primary.Enabled -or
            -not (Test-VisibleInPanel $primary) -or (Test-VisibleInPanel $operation)) {
            throw 'A matching receipt did not unlock setup after the status check.'
        }
    }
    $ui.notice = ''
    Show-Status
    Assert-DetailsLayout
    if ($summaryRows[0].dot.AccessibleName -ne 'OK' -or $summaryRows[1].dot.AccessibleName -ne 'Pending') {
        throw 'The status circles do not distinguish completed and pending setup.'
    }
    Invoke-Controller 'routes'
    if ($ui.error -notlike '*Test locally*' -or $ui.job) { throw 'A stopped host must direct public checks to the local test.' }
    $ui.error = ''
    $worker = [PowerShell]::Create()
    [void]$worker.AddScript({ param($routes) @{ phase = 'running'; routes = $routes } }).AddArgument($checks)
    $ui.job = @{ action = 'routes'; background = $false; worker = $worker; result = $worker.BeginInvoke() }
    Complete-PanelRequest
    Show-Status
    if ($routeFeedback.Text -notlike '*Site check failed*4 of 6*' -or $routeFeedback.ForeColor -ne (Get-BoothCheck failed).color) {
        throw 'A failed check did not reach the panel.'
    }
    $ui.status = @{phase = 'stopped'}
    $localRow = @{ name = 'Local sites'; result = 'Local checks pending'; action = 'local_routes'; check = 'pending'; issue = $true }
    $ui.setup = @{ rows = @($localRow) }
    $ui.job = @{ action = 'local_routes'; timer = [Diagnostics.Stopwatch]::StartNew() }
    Show-Status
    if ((Get-RouteDisplay $null 'Local').check -ne 'checking' -or (Get-RouteDisplay $null 'Public').check -ne 'pending') {
        throw 'The local test must leave untested public routes pending.'
    }
    if ($primary.Enabled -or $routeFeedback.Text -notlike '*in progress* s)*' -or $summaryRows[0].dot.AccessibleName -notlike 'Checking*' -or
        $localRow.check -ne 'pending') { throw 'A local test should show progress without changing saved checks.' }
    $worker = [PowerShell]::Create()
    [void]$worker.AddScript({ throw 'The local runtime did not respond within 30 seconds.' })
    $ui.job = @{ action = 'local_routes'; worker = $worker; result = $worker.BeginInvoke() }
    Complete-PanelRequest
    $ui.setup = @{ rows = @($localRow) }
    Show-Status
    if ($routeFeedback.Text -notlike '*Local check failed*30 seconds*' -or $summaryRows[0].dot.AccessibleName -notlike 'Failed*' -or
        -not $primary.Enabled -or $ui.error) { throw 'A failed startup must unlock setup and show the failure once.' }
    $worker = [PowerShell]::Create()
    [void]$worker.AddScript({ param($routes) @{ phase = 'stopped'; routes = $routes } }).AddArgument($checks)
    $ui.job = @{ action = 'local_routes'; worker = $worker; result = $worker.BeginInvoke() }
    Complete-PanelRequest
    $ui.setup = @{ rows = @(@{ name = 'Local sites'; result = 'All three sites passed'; action = 'local_routes'; check = 'passed' }); complete = $true; canStart = $true }
    foreach ($appearance in @('Day','Night')) {
        Show-Status
        Assert-DetailsLayout
        if ($routeFeedback.Text -notlike '*Local check passed*' -or $routeFeedback.ForeColor -ne (Get-BoothCheck passed -Dark:($appearance -eq 'Night')).color -or
            $summaryRows[0].dot.AccessibleName -notlike 'Passed*' -or $primary.Tag -ne 'start' -or -not $primary.Enabled -or
            -not (Test-VisibleInPanel $primary) -or (Test-VisibleInPanel $secondary) -or $statusHeading.Text -ne 'Turn on the Harmoni server') {
            throw "A successful local retry failed to return to Start server in $appearance mode."
        }
    }
    $appearance = 'Day'
    $ui.routeVerdict = $null
    $ui.status = @{ phase = 'stopped'; archive = $archiveFixture }
    foreach ($width in 350,1024) {
        $height = if ($width -eq 350) { 590 } else { 560 }
        $form.ClientSize = [Drawing.Size]::new($width,$height)
        $form.PerformLayout()
        foreach ($appearance in 'Day','Night') {
            $archiveFixture.state = 'partial'
            Show-Status
            $mainBounds = $primary.Bounds
            $syncBounds = $archiveButton.Bounds
            Assert-DetailsLayout
            if ($archiveButton.Text -ne 'Sync archive' -or $archiveScope.Text -ne '20 Dec KU2 pending' -or
                $archiveTime.Text -notlike 'Last synced*SGT' -or $archiveCells[1].value.AccessibleName -ne 'KU2. Pending' -or
                $archiveState.Bounds.IntersectsWith($indicators.Bounds) -or $archiveButton.Bounds.IntersectsWith($detailsToggle.Bounds)) {
                throw 'The archive obscured the other checks or lost an outstanding service.'
            }
            foreach ($stateName in 'empty','pending','partial','unconfirmed','checking','syncing','synced','attention') {
                $archiveFixture.state = $stateName
                Show-Status
                Assert-StableBounds $primary $mainBounds
                Assert-StableBounds $archiveButton $syncBounds
                if (-not (Test-VisibleInPanel $archiveButton) -or -not (Test-VisibleInPanel $archiveState) -or
                    $archiveButton.Enabled -ne ($stateName -in 'pending','partial','unconfirmed') -or
                    $archiveMenu.Enabled -eq ($stateName -in 'checking','syncing') -or
                    $archiveButton.AccessibleDescription -notlike '*20 Dec*SGT*' -or
                    -not $primary.Enabled -or $primary.Tag -ne 'start' -or $form.DetailsOpen) {
                    throw "Wrong sync availability or primary action while $stateName in $appearance mode."
                }
            }
        }
    }
    $archiveFixture.state = 'pending'
    $sent.Clear()
    Show-Status
    Invoke-DetailsClick $archiveButton
    Invoke-DetailsClick $archiveButton
    if ($archiveButton.Enabled -or $sent.Count -ne 1 -or $ui.job.action -ne 'sync_archive' -or
        $archiveState.Text -notlike '*Checking*' -or -not $primary.Enabled) { throw 'Sync failed to coalesce taps.' }
    $ui.job = $null
    $ui.status = @{ phase = 'running'; fresh = $true; archive = $archiveFixture; snapshot = @{ state = 'live'; service_name = 'KU2' } }
    Show-Status
    if ($archiveButton.Enabled -or $archiveMenu.Enabled -or $archiveButton.AccessibleDescription -notlike '*after shutdown*' -or
        $primary.Tag -ne 'admin' -or -not $primary.Enabled -or $secondary.Enabled) { throw 'Archive changed live KU2 controls.' }
    $ui.status = @{ phase = 'stopped' }
    Show-Status
    if ((Test-VisibleInPanel $archiveButton) -or (Test-VisibleInPanel $archiveState) -or
        (Test-VisibleInPanel $archiveScope) -or (Test-VisibleInPanel $archiveTime)) { throw 'Disabled archive is visible.' }
    # Archive navigation is local to the strip. Exercise the real controls
    # with enough room for all six setup checks, including the stacked view.
    $oldSetup = $ui.setup
    $ui.setup = @{ complete = $true; canStart = $true; rows = @(foreach ($n in 1..6) {
        @{ name = "Setup $n"; result = 'Ready'; check = 'passed' }
    }) }
    $twoDays = $archiveFixture.Clone()
    $twoDays.state = 'partial'
    $twoDays.scope = '2 days'
    $twoDays.service_date = '2026-12-13'
    $twoDays.total = 4
    $twoDays.confirmed = 3
    $twoDays.details = @(
        @{ name = '2026-12-13 KU1'; result = 'Synced' }
        @{ name = '2026-12-13 KU2'; result = 'Synced' }
        @{ name = '2026-12-13 Handoff'; result = 'Confirmation pending' }
    ) + $archiveFixture.details
    $sent.Clear()
    foreach ($size in @(@(1040,96),@(350,96),@(750,120),@(1040,192))) {
        $width,$dpi = $size
        $form.FitDisplay($dpi,[Drawing.Rectangle]::new(0,0,2600,2200),[Drawing.Point]::Empty)
        $form.ClientSize = [Drawing.Size]::new(($width * $dpi / 96),(590 * $dpi / 96))
        $form.PerformLayout()
        foreach ($appearance in 'Day','Night') {
            $ui.status.archive = $twoDays
            Show-Status
            Invoke-DetailsClick $detailsToggle
            Assert-DetailsPage
            $open = $form.Bounds
            if (-not (Test-VisibleInPanel $archiveStrip) -or (Test-VisibleInPanel $detailPager.next) -or
                $archiveTitle.Text -notlike 'Archive*13 Dec 2026' -or $archiveCells[1].value.AccessibleName -ne 'KU2. Synced' -or
                $archiveCells[2].value.AccessibleName -ne 'Handoff. Confirmation pending' -or
                $archivePager.prev.Enabled -or -not $archivePager.next.Enabled -or $archivePager.label.Text -ne '1 / 2' -or
                [Math]::Abs($summary.Right - $detailsToggle.Right) -gt 1 -or $archiveStrip.Width -ne $summary.Width -or
                $archivePager.label.AccessibleName -notlike 'Archive*13 Dec 2026*page 1 of 2' -or
                ($width -eq 1040 -and $form.DetailsHeight -ne 176)) {
                throw "Wrong archive strip or setup grid at $width, $dpi DPI, $appearance."
            }
            $fixed = @{}
            foreach ($control in @($archiveButton,$detailsToggle,$archiveStrip,$archivePager.next,$archivePager.prev) +
                @($summaryRows[0..5] | ForEach-Object { $_.key; $_.dot; $_.value })) {
                $fixed[$control] = $control.Bounds
            }
            Invoke-DetailsClick $archivePager.next
            Show-Status
            Assert-DetailsPage
            foreach ($control in $fixed.Keys) {
                Assert-StableBounds $control $fixed[$control]
                if (-not (Test-VisibleInPanel $control)) { throw 'Paging hid a fixed control.' }
            }
            if ($archiveTitle.Text -notlike '*20 Dec 2026' -or $archiveCells[1].value.AccessibleName -ne 'KU2. Pending' -or
                $archivePager.next.Enabled -or -not $archivePager.prev.Enabled -or $archivePager.label.Text -ne '2 / 2' -or
                $archiveState.Text -notlike '*3 of 4' -or $archiveButton.Tag -ne 'known' -or $form.Bounds -ne $open -or $sent.Count) {
                throw 'Archive navigation lost the selected date, moved the window or affected sync.'
            }
            Invoke-DetailsClick $archivePager.prev
            if ($archiveTitle.Text -notlike '*13 Dec 2026') { throw 'The earlier date is not reachable.' }
            Invoke-DetailsClick $archivePager.next
            $ui.status.archive = $archiveFixture
            Show-Status
            if ($archiveTitle.Text -notlike '*20 Dec 2026' -or (Test-VisibleInPanel $archivePager.next) -or
                (Test-VisibleInPanel $archivePager.prev) -or (Test-VisibleInPanel $archivePager.label)) {
                throw 'A single archive date retained pagination.'
            }
            $ui.status.archive = $twoDays
            Show-Status
            if ($archiveTitle.Text -notlike '*20 Dec 2026') { throw 'Polling changed the selected archive date.' }
            Invoke-DetailsClick $detailsToggle
            $ui.status.archive = $null
            Show-Status
            Invoke-DetailsClick $detailsToggle
            if ((Test-VisibleInPanel $archiveStrip) -or (Test-VisibleInPanel $archivePager.next) -or
                ($width -eq 1040 -and $form.DetailsHeight -ne 132)) { throw 'Disabled archive reserved space.' }
            Invoke-DetailsClick $detailsToggle
        }
    }
    # FitDisplay changes the panel DPI, but Windows still draws the native
    # title bar and borders at the runner's DPI. Give the 96 DPI fixture the
    # same 680 client pixels (720 minus 40 for the frame) on every runner.
    $booth = [Drawing.Rectangle]::new(0,0,1366,(680 + $frameHeight))
    $short = [Drawing.Rectangle]::new(0,0,1366,(649 + $frameHeight))
    foreach ($work in $booth,$short) {
        $form.FitDisplay(96,$work,[Drawing.Point]::Empty)
        $form.ClientSize = [Drawing.Size]::new(1024,560)
        $form.PerformLayout()
        $ui.status.archive = $twoDays
        Show-Status
        Invoke-DetailsClick $detailsToggle
        Assert-DetailsPage
        if (-not $work.Contains($form.Bounds) -or -not (Test-VisibleInPanel $archiveStrip)) {
            throw 'Archive details did not fit the booth.'
        }
        if ($work -eq $booth) {
            if ((Test-VisibleInPanel $detailPager.next) -or -not (Test-VisibleInPanel $summaryRows[5].value)) {
                throw 'The standard booth hid setup checks.'
            }
        } else {
            if (-not (Test-VisibleInPanel $detailPager.next)) { throw 'Short booth cannot page setup checks.' }
            Invoke-DetailsClick $detailPager.next
            Invoke-DetailsClick $detailPager.next
            Assert-DetailsPage
            if (-not (Test-VisibleInPanel $summaryRows[5].value)) { throw 'Last setup check is unreachable.' }
        }
        Invoke-DetailsClick $detailsToggle
    }
    $ui.status.archive = $null
    $ui.setup = $oldSetup
    Write-Output 'Independent archive paging, status refresh and hidden strip checks passed.'
    $appearance = 'Day'
    $route = @{ local = 'ready'; public = 'ready'; local_checked_at = [DateTimeOffset]::UtcNow; public_checked_at = [DateTimeOffset]::UtcNow.AddMinutes(-4) }
    if ((Get-RouteDisplay $route 'Local').check -ne 'passed' -or (Get-RouteDisplay $route 'Public').check -ne 'pending' -or
        (Get-RouteDisplay $checks.admin 'Public').check -ne 'failed') { throw 'Stale, successful and failed routes must be distinct.' }
    foreach ($dpi in @(120,144,192,240,288,384,168,96)) {
        $work = [Drawing.Rectangle]::new(0,0,1366,720)
        $form.FitDisplay($dpi,$work,[Drawing.Point]::Empty)
        Show-Status
        if (-not $work.Contains($form.Bounds) -or $boothScale -ne $form.LayoutScale -or
            $primary.Bottom -gt $content.Height -or $detailsToggle.Bottom -gt $content.Height -or
            $instruction.Bottom -gt $primary.Top -or $summaryRows[0].dot.Right -gt $summaryRows[0].value.Left) {
            throw "Control Panel layout did not reflow at $dpi DPI."
        }
        $beforeDetails = $form.Bounds
        Invoke-DetailsClick $detailsToggle
        Assert-DetailsPage
        if (-not $work.Contains($form.Bounds)) { throw "Details left the work area at $dpi DPI." }
        $openDetails = $form.Bounds
        $ui.job = @{ action = 'start'; progress = @{ step = 'Waiting for the audio server to respond...' } }
        Show-Status
        if ($form.Bounds -ne $openDetails -or -not $form.DetailsOpen -or
            $summary.Bounds.IntersectsWith($operation.Bounds)) {
            throw "Starting the server changed the Details layout at $dpi DPI."
        }
        Invoke-DetailsClick $detailsToggle
        if ($form.Bounds -ne $beforeDetails) { throw "Details height drifted at $dpi DPI." }
        Show-Status
        $ui.transition.since = -12
        Show-Status
        Assert-TransitionLayout $true $false
        $ui.transition.since = -21
        Show-Status
        Assert-TransitionLayout $true $true
        $ui.job = $null
        Show-Status
    }
    # With room to grow, toggling should keep every control above the new
    # content in place, even when the panel is taller than its default size.
    $form.FitDisplay(96,$booth,[Drawing.Point]::Empty)
    # Request outer bounds for sizes beyond the runner's native desktop.
    # ClientSize can cache an unattainable width until the next height change.
    $frameSize = [Drawing.Size]::Subtract($form.Size, $form.ClientSize)
    foreach ($width in 350,1024,1060) {
        $appearance = if ($width -eq 350) { 'Night' } else { 'Day' }
        $height = if ($width -eq 1024) { 560 } else { 600 }
        $form.Size = [Drawing.Size]::Add([Drawing.Size]::new($width,$height), $frameSize)
        $form.PerformLayout()
        foreach ($action in 'start','close_day','skip_ku2','drain','emergency_end') {
            $starting = $action -eq 'start'
            $service = if ($action -eq 'skip_ku2') { 'KU1' } else { 'KU2' }
            $state = if ($action -eq 'emergency_end') { 'live' } else { 'ended' }
            $ui.status = if ($starting) { @{ phase = 'complete' } } else {
                @{ phase = 'running'; routes = $checks
                    snapshot = @{ service_name = $service; state = $state; services = @(@{ state = $state }) } }
            }
            Show-Status
            $ui.job = @{ action = $action; timer = [Diagnostics.Stopwatch]::StartNew()
                progress = [hashtable]::Synchronized(@{ step = 'Previous step' }) }
            Show-Status
            # A long earlier step must not make the new step look slow.
            $ui.transition.since = -45
            $step = if ($starting) { 'Waiting for the Cloudflare connector to start...' } else { 'Waiting for nginx to stop...' }
            $ui.job.progress.step = $step
            Show-Status
            Assert-TransitionLayout $starting $false
            Assert-DetailsLayout
            if (($action -eq 'skip_ku2' -and $stageList[4].Tag.flag -ne 'Skipped') -or
                ($action -eq 'emergency_end' -and $stageList[4].Tag.flag -ne 'Interrupted')) {
                throw "The workflow incorrectly marked KU2 as completed during $action."
            }
            if (-not $starting -and ($summaryRows[1].value.Text -ne 'Ready' -or
                $summaryRows[1].dot.AccessibleName -ne 'Last known status' -or (Test-VisibleInPanel $summaryStamp))) {
                throw 'The panel hid or represented previously checked sites as current.'
            }
            if ($operationStep.Text -cne $step -or $ui.drawnStep -cne $step -or -not (Test-VisibleInPanel $operationMeter) -or
                $operationStep.Bottom -ge $operationMeter.Top -or $operationMeter.Bottom -gt $operation.Height) {
                throw "A host step was lost or overlapped another control during $action."
            }
            $ui.transition.since = -35
            Show-Status
            Assert-TransitionLayout $starting $true
            $sent.Clear()
            $currentJob = $ui.job
            Invoke-ProgressRetry
            Start-NextRequest
            if ($sent.Count -or $ui.job -ne $currentJob -or -not $ui.job.progress.retry) {
                throw "Retry displaced the active $action request or ran another command."
            }
            $ui.job = $null
            Show-Status
            if ($ui.drawnStep -or ($tunnelMenu.Enabled -ne $starting) -or (Test-VisibleInPanel $operation) -or
                -not (Test-VisibleInPanel $primary) -or -not (Test-VisibleInPanel $statusHeading) -or
                (Test-VisibleInPanel $publicLinks) -eq $starting) { throw 'A completed operation leaked into the dashboard.' }
            if (-not $starting -and -not $publicLinks.Enabled) { throw 'Public links stayed disabled after the dashboard returned.' }
        }
    }
    # After Start server again, a lost reply must not restore a stale
    # "Safe to shut down" screen from the previous run.
    $ui.status = @{ phase = 'complete' }
    $worker = [PowerShell]::Create()
    [void]$worker.AddScript({ throw 'The controller reply was unavailable. Open fresh status before retrying.' })
    $ui.job = @{ action = 'start'; worker = $worker; result = $worker.BeginInvoke() }
    Complete-PanelRequest
    Show-Status
    Assert-TransitionLayout $true $true
    Assert-StatusOnlyRetry
    Complete-FixtureStatus '{"phase":"running","fresh":true,"snapshot":{"state":"standby"}}'
    if ($ui.reconcile -or (Test-VisibleInPanel $operation) -or $primary.Tag -ne 'admin') {
        throw 'Fresh status did not release a previously unconfirmed startup.'
    }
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
        $form.Size = [Drawing.Size]::Add([Drawing.Size]::new($width,640), $frameSize)
        $form.PerformLayout()
        $ui.error = 'Long recording warning that must remain visible before the next button. ' * 3
        $ui.routeVerdict = Get-SiteVerdict $checks
        Show-Status
        if ($feedback.Bottom -gt $routeFeedback.Top -or $routeFeedback.Bottom -gt $primary.Top) {
            throw 'Site results overlap a recording warning or the next action.'
        }
        if ($feedback.Bottom -gt $primary.Top -or $instruction.Bottom -gt $feedback.Top) { throw 'A longer fault overlaps the panel controls.' }
        if ($summaryRows[6].dot.Right -gt $summaryRows[6].value.Left -or $summaryRows[6].dot.AccessibleName -ne 'Needs attention') {
            throw 'A fault indicator overlapped the status or lost its description.'
        }
        if ($primary.Tag -ne 'admin' -or $openLocal.Tag -ne 'local' -or -not (Test-VisibleInPanel $publicLinks) -or
            $alternate.Tag -ne 'report' -or $summaryRows[6].value.Text -ne 'Missing' -or $feedback.Text -notlike '*KU1 recording is missing*') {
            throw 'A missing KU1 recording lost visibility during KU2.'
        }
        foreach ($i in 0..5) {
            Assert-FitsParent $stageList[$i]
            if (-not $stageList[$i].AccessibleName -or ($i -gt 0 -and
                $stageList[$i].Bounds.IntersectsWith([Drawing.Rectangle]::Inflate($stageList[$i-1].Bounds,-1,-1)))) {
                throw 'Workflow steps overlap or lost their accessible names.'
            }
        }
        if ($stageList[0].Tag.flag -ne 'Done' -or $stageList[4].Tag.flag -ne 'Now' -or $stageList[5].Tag.flag -ne 'Upcoming') {
            throw 'Timeline statuses lost their state.'
        }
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
    $ui.queued = $ui.error = $ui.routeVerdict = $null
    foreach ($view in @('Day', 'Night')) {
        $appearance = $view
        foreach ($width in @(350,1024,1060)) {
            $height = if ($width -eq 1024) { 560 } else { 590 }
            $form.Size = [Drawing.Size]::Add([Drawing.Size]::new($width,$height), $frameSize)
            $form.PerformLayout()
            $snapshot = @{ state = 'standby' }
            $ui.status = @{ phase = 'running'; fresh = $true; snapshot = $snapshot; routes = @{} }
            Show-Status
            if ($stageList[1].Text -cne 'Before KU1' -or $statusHeading.Text -cne 'Go to the Admin Dashboard' -or
                $serverLamp.AccessibleName -ne 'Server on' -or (Format-PanelStatus 'unavailable') -cne 'Unavailable' -or (Test-VisibleInPanel $archiveButton) -or
                $summaryRows[0].key.Text -notlike 'Public Viewer*' -or $summaryRows[5].key.Text -notlike 'Local Verifier*') {
                throw 'Standby lost the KU1 prompt or status capitalization.'
            }
            if (-not [Windows.Forms.SystemInformation]::HighContrast -and $secondary.BackColor.R -le $secondary.BackColor.B) {
                throw 'Stop Harmoni lost its red tint.'
            }
            if ($secondary.Tag -ne 'cancel_start' -or $secondary.Symbol -ne 'power' -or
                $secondary.Text -cne 'Shut down Harmoni...' -or $primary.Tag -ne 'admin' -or
                $tunnelMenu.Enabled -or -not $tunnelMenu.AccessibleDescription -or
                ($stoppedItems | Where-Object { $_.Enabled }) -or (Test-VisibleInPanel $summary)) {
                throw 'Step 2 did not distinguish cancellation, Admin and locked maintenance.'
            }
            $left = $secondary.Location
            $right = $primary.Location
            if ($width -gt 600 -and $secondary.Right -ge $primary.Left) { throw 'Shutdown and Admin overlap.' }
            if ($publicLinks -isnot [Windows.Forms.LinkLabel] -or $publicLinks.Text -cne 'See public links' -or
                $publicLinks.LinkBehavior -ne 'AlwaysUnderline' -or -not (Test-VisibleInPanel $publicLinks) -or
                $publicLinks.Bounds.IntersectsWith([Drawing.Rectangle]::Inflate($serverLamp.Bounds,-2,-2)) -or
                ($width -ge 810 -and $publicLinks.Right -gt $serverLamp.Left + 2)) {
                throw 'The public sites link must be underlined and separate from the server status.'
            }
            Assert-DetailsLayout
            $snapshot.service_name = 'KU1'
            foreach ($protectedState in 'starting','live','reconnecting','ending') {
                $snapshot.state = $protectedState
                Show-Status
                if ($protectedState -eq 'live') { Assert-DetailsLayout }
                if ($secondary.Enabled -or $secondary.Symbol -ne 'lock' -or $secondary.Text -notlike '*KU1' -or
                    -not $primary.Enabled -or $primary.Tag -ne 'admin' -or (Test-VisibleInPanel $summary)) {
                    throw 'Shutdown available during a protected state.'
                }
            }
            $ui.status.routes.admin = @{ local = 'unavailable'; public = 'origin unavailable' }
            Show-Status
            if ($recoveryLink.Tag -ne 'emergency' -or $feedback.Text -notlike '*Admin*') { throw 'Emergency fallback was hidden.' }
            $ui.status.routes = @{}
            $snapshot.state = 'ended'
            $snapshot.service_day = @{ closed_at = $null }
            Show-Status
            Assert-DetailsLayout
            if ($statusHeading.Text -cne 'Wait for KU2' -or $stageList[3].Text -cne 'Before KU2' -or
                -not (Test-VisibleInPanel $skipHint) -or $secondary.AccessibleDescription -ne $skipHint.Text -or
                $primary.Text -ne 'Go to Admin Dashboard' -or $secondary.Text -ne 'Shut down Harmoni...' -or
                $stageList[3].Tag.flag -ne 'Now' -or $primary.Tag -ne 'admin' -or $secondary.Tag -ne 'skip_ku2') {
                throw 'Ending KU1 must leave an explicit choice between KU2 and finishing the day.'
            }
            if ($width -gt 600 -and ($left -ne $secondary.Location -or $right -ne $primary.Location)) {
                throw 'KU1 completion moved the main controls.'
            }
            $ui.status.fresh = $false
            Show-Status
            if ($secondary.Enabled -or $feedback.Text -notlike '*locked*') { throw 'Stale state allowed shutdown.' }
            $ui.status.fresh = $true
            $snapshot.service_name = 'KU2'
            $snapshot.state = 'live'
            Show-Status
            Assert-DetailsLayout
            if ($secondary.Enabled -or $secondary.Text -notlike '*KU2' -or (Test-VisibleInPanel $skipHint)) { throw 'Stale KU1 option during KU2.' }
            $snapshot.state = 'ended'
            Show-Status
            Assert-DetailsLayout
            if ($width -gt 600 -and ($left -ne $primary.Location -or $right -ne $secondary.Location)) {
                throw 'End of KU2 moved the main controls.'
            }
            if ($primary.Tag -ne 'close_day' -or $stageList[5].Tag.flag -ne 'Now') { throw 'Ending KU2 must offer shutdown.' }
            $ui.status.phase = 'recovery'
            $ui.status.last_command_error = 'Could not confirm that the Cloudflare connector stopped. Keep this PC on.'
            $snapshot.local_safe = $true
            Show-Status
            Assert-DetailsLayout
            $report = New-SupportReport 'close_day' $ui.status.last_command_error
            if ($statusHeading.Text -ne 'Shutdown needs attention' -or $primary.Tag -ne 'drain' -or
                $primary.Text -ne 'Continue recovery' -or $feedback.Text -notlike '*Cloudflare connector*' -or
                $report.message -notlike '*Cloudflare connector*' -or $feedback.Bottom -gt $primary.Top) {
                throw 'A timed out connector needs a shutdown recovery action and a specific support message.'
            }
            $ui.status.fresh = $false
            Show-Status
            if ($primary.Tag -ne 'report' -or $secondary.Tag -ne 'details') { throw 'Stale safety allowed recovery.' }
            $ui.status.last_command_error = $null
            $ui.status.phase = 'complete'
            Show-Status
            Assert-DetailsLayout
            if ($primary.Text -cne 'Close Harmoni Control Panel' -or $primary.Tag -ne 'close_panel' -or
                $secondary.Text -cne 'Open Recordings folder' -or $secondary.Tag -ne 'recordings' -or
                $alternate.Text -cne 'Start server for a new run' -or $alternate.Tag -ne 'start' -or
                $primary.Bounds.IntersectsWith($secondary.Bounds) -or $secondary.Bottom -ge $alternate.Top -or
                -not $tunnelMenu.Enabled) {
                throw 'The verified finish must prioritise closing and recordings, with a separate new run.'
            }
        }
    }
} finally {
    $form.Dispose()
    [Harmoni.DisplayForm]::RestoreDisplayScaling($previousDpi)
}
Write-Output 'Control Panel hidden WinForms layout and action checks passed.'
