# Use the actual panel dispatcher with an isolated worker. No host, devices
# or WinForms event loop are required for these checks.
$ErrorActionPreference = 'Stop'
$path = (Resolve-Path (Join-Path $PSScriptRoot '../../deploy/windows/launcher/ControlPanel.ps1')).Path
$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$errors)
if ($errors.Count) { throw ($errors -join [Environment]::NewLine) }
$functions = @(
    'Get-CommandPayload', 'Invoke-Controller', 'Get-PanelAction', 'Start-NextRequest', 'Get-SiteVerdict',
    'Get-ProgressText', 'Complete-PanelRequest', 'Resolve-PanelReceipt', 'Get-RouteTime', 'Get-RecordingResult', 'Get-PanelSetup', 'New-SupportReport'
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

# Construct the real controls without running startup, timers, or the message
# loop. Exercise the same layout functions the panel uses after a status poll.
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
. (Join-Path $PSScriptRoot '../../deploy/windows/launcher/Settings.ps1')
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
$layoutNames = @('Get-Palette','Format-PanelStatus','Set-StopButtonStyle','Get-RouteDisplay','Add-HealthLogLine','Measure-PanelText','Set-PanelLabel','Set-PanelSummary','Set-Timeline','Update-PanelLayout','Show-Status')
$layoutNames += 'Show-HostProgress'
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
try {
    # Logical sizes must agree with native pixel bounds, including child dialogs.
    if ($boothScale -le 0 -or $form.ClientSize.Width -ne [int](1060 * $boothScale) -or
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

    # An existing controller can still return the old empty-object value
    # after the panel is updated. Exercise the actual poll and button layout.
    $tunnelMenu = @{ Text = '' }
    $commandItems.Add($tunnelMenu)
    $ui.status = @{ phase = 'checking' }
    $worker = [PowerShell]::Create()
    [void]$worker.AddScript({ throw 'Waiting for pipe' })
    $ui.job = @{ action = 'status'; background = $true; worker = $worker; result = $worker.BeginInvoke() }
    Complete-PanelRequest
    Show-Status
    if ($ui.error -or $feedback.Text -or $routeFeedback.AccessibleName -notlike 'Checking*Waiting*' -or
        (Get-ProgressText 'start') -cne 'Starting Harmoni...') { throw 'Waiting for startup must not look like a failed check.' }
    $ui.setup = @{ rows = @(); complete = $false; canStart = $false }
    $idle = '{"phase":"stopped","checking_command_id":{},"last_command_id":null}'
    foreach ($value in @($idle, '{"phase":"stopped","checking_command_id":null}', '{"phase":"stopped","checking_command_id":"invalid"}')) {
        Complete-FixtureStatus $value
        if ((Get-PanelAction) -or -not $primary.Enabled -or $primary.Tag -ne 'setup' -or
            $primary.Text -ne 'Continue setup' -or -not $tunnelMenu.Enabled -or $statusHeading.Text -ne 'Continue setting up this PC') {
            throw 'A stopped controller blocked first-run setup.'
        }
    }
    $id = [Guid]::NewGuid().ToString('N')
    foreach ($command in @('close_day','retry_export')) {
        $expected = if ($command -eq 'retry_export') { 'Checking export outcome...' } else { 'Checking stop outcome...' }
        $pending = @{ phase = 'stopped'; checking_command_id = $id; checking_command = $command; last_command_id = $id } | ConvertTo-Json
        Complete-FixtureStatus $pending
        Complete-FixtureStatus $pending
        if ((Get-PanelAction) -ne 'reconcile' -or $primary.Enabled -or $tunnelMenu.Enabled -or $statusHeading.Text -ne $expected) {
            throw 'A real pending command must still block duplicate actions.'
        }
        Complete-FixtureStatus ($idle.Replace('"last_command_id":null', ('"last_command_id":"' + $id + '"')))
        if ($ui.reconcile -or $ui.error -or $ui.notice -notlike '*confirmed*' -or -not $primary.Enabled) {
            throw 'A matching receipt did not unlock setup after a legacy status reply.'
        }
    }
    $ui.notice = ''
    $ui.setup.rows = @(
        @{ name = 'Installed'; result = 'Ready'; action = 'guide' }
        @{ name = 'Example'; result = 'Choose a folder'; issue = $true; action = 'recordings' }
    )
    Show-Status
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
    $ui.setup = @{ rows = @(@{ name = 'Local sites'; result = 'All three sites passed'; action = 'local_routes'; check = 'passed' }); complete = $true }
    foreach ($appearance in @('Day','Night')) {
        Show-Status
        if ($routeFeedback.Text -notlike '*Local check passed*' -or $routeFeedback.ForeColor -ne (Get-BoothCheck passed -Dark:($appearance -eq 'Night')).color -or
            $summaryRows[0].dot.AccessibleName -notlike 'Passed*' -or $primary.Tag -ne 'start' -or -not $primary.Enabled -or
            $statusHeading.Text -ne 'Harmoni setup complete!') {
            throw "A successful local retry failed to return to Start Harmoni in $appearance mode."
        }
    }
    $appearance = 'Day'
    $ui.routeVerdict = $null
    $route = @{ local = 'ready'; public = 'ready'; local_checked_at = [DateTimeOffset]::UtcNow; public_checked_at = [DateTimeOffset]::UtcNow.AddMinutes(-4) }
    if ((Get-RouteDisplay $route 'Local').check -ne 'passed' -or (Get-RouteDisplay $route 'Public').check -ne 'pending' -or
        (Get-RouteDisplay $checks.admin 'Public').check -ne 'failed') { throw 'Stale, successful and failed routes must be distinct.' }
    [void]$form.Handle
    foreach ($dpi in @(120,144,192,240,288,384,96)) {
        $work = [Drawing.Rectangle]::new(0,0,1366,720)
        $form.FitDisplay($dpi,$work,[Drawing.Point]::Empty)
        Show-Status
        if (-not $work.Contains($form.Bounds) -or $boothScale -ne $form.LayoutScale -or
            $primary.Bottom -gt $content.Height -or $summary.Bottom -gt $content.Height -or
            $instruction.Bottom -gt $primary.Top -or $summaryRows[0].dot.Right -gt $summaryRows[0].value.Left) {
            throw "Control Panel layout did not reflow at $dpi DPI."
        }
    }
    foreach ($width in 350,1060) {
        $form.ClientSize = New-BoothSize $width 600
        $form.PerformLayout()
        foreach ($action in 'start','close_day','skip_ku2','drain','emergency_end') {
            $ui.job = @{ action = $action; timer = [Diagnostics.Stopwatch]::StartNew()
                progress = [hashtable]::Synchronized(@{ step = 'Previous step' }) }
            Show-Status
            $step = if ($action -eq 'start') { 'Waiting for the Cloudflare connector to start...' } else { 'Waiting for nginx to stop...' }
            $ui.job.progress.step = $step
            Show-Status
            if ($operationStep.Text -cne $step -or $ui.drawnStep -cne $step -or $operationTitle.Bottom -ge $operationStep.Top -or
                $operationStep.Bottom -ge $operationMeter.Top -or $operationTime.Bottom -gt $operation.Height -or
                $operation.Right -gt $viewport.ClientSize.Width -or $tunnelMenu.Enabled) {
                throw "A host step was lost or overlapped another control during $action."
            }
            $ui.job = $null
            Show-Status
            if ($ui.drawnStep -or -not $tunnelMenu.Enabled) { throw 'A completed operation leaked into the dashboard.' }
        }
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
        $form.ClientSize = New-BoothSize $width 640
        $form.PerformLayout()
        $ui.error = 'Long recording warning that must remain visible before the next button. ' * 3
        $ui.routeVerdict = Get-SiteVerdict $checks
        Show-Status
        if ($feedback.Bottom -gt $routeFeedback.Top -or $routeFeedback.Bottom -gt $primary.Top) {
            throw 'Site results overlap a recording warning or the next action.'
        }
        if ($feedback.Bottom -gt $primary.Top -or $instruction.Bottom -gt $feedback.Top) { throw 'A longer fault overlaps the panel controls.' }
        if ($summaryRows[0].dot.Right -gt $summaryRows[0].value.Left -or $summaryRows[0].dot.AccessibleName -ne 'Needs attention') {
            throw 'A fault indicator overlapped the status or lost its description.'
        }
        if ($primary.Tag -ne 'admin' -or $openLocal.Tag -ne 'local' -or $publicLinks.Width -ne $summary.Width -or
            $alternate.Tag -ne 'report' -or $summaryRows[0].value.Text -ne 'Missing') {
            throw 'A missing KU1 recording lost visibility during KU2.'
        }
        if ($width -eq 350 -and $stageList[1].Top -lt $stageList[0].Bottom) { throw 'Compact stages overlap.' }
        if ($stageList[0].Tag.flag -ne 'Done' -or $stageList[4].Tag.flag -ne 'Now' -or $stageList[5].Tag.flag -ne 'Upcoming' -or
            $stageStatusFont.Size -ge $stageList[0].Font.Size) { throw 'Timeline statuses lost their hierarchy or state.' }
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
        foreach ($width in @(350, 1060)) {
            $form.ClientSize = New-BoothSize $width 680
            $form.PerformLayout()
            $snapshot = @{ state = 'standby'; handoff = @{ text = 'unavailable' } }
            $ui.status = @{ phase = 'running'; fresh = $true; snapshot = $snapshot; routes = @{} }
            Show-Status
            if ($stageList[1].Text -cne 'Waiting for KU1' -or $statusHeading.Text -cne 'Waiting for KU1' -or
                $summaryRows[0].value.Text -cne 'Running' -or $summaryRows[4].value.Text -cne 'Unavailable') {
                throw 'Standby lost the KU1 prompt or status capitalization.'
            }
            if (-not [Windows.Forms.SystemInformation]::HighContrast -and $secondary.BackColor.R -le $secondary.BackColor.B) {
                throw 'Stop Harmoni lost its red tint.'
            }
            $snapshot.state = 'ended'
            $snapshot.service_name = 'KU1'
            $snapshot.service_day = @{ closed_at = $null }
            Show-Status
            if ($statusHeading.Text -cne 'Waiting for KU2' -or $stageList[3].Text -cne $statusHeading.Text -or
                $stageList[3].Tag.flag -ne 'Now' -or $primary.Tag -ne 'admin' -or $secondary.Tag -ne 'skip_ku2') {
                throw 'Ending KU1 must leave an explicit choice between KU2 and finishing the day.'
            }
            $snapshot.service_name = 'KU2'
            Show-Status
            if ($primary.Tag -ne 'close_day' -or $stageList[5].Tag.flag -ne 'Now') { throw 'Ending KU2 must offer shutdown.' }
            $ui.status.phase = 'complete'
            Show-Status
            if ($primary.Text -cne 'Close Harmoni Control Panel' -or $primary.Tag -ne 'close_panel' -or
                $secondary.Text -cne 'Start Harmoni again' -or $secondary.Tag -ne 'start' -or
                $alternate.Text -cne 'Open Recordings folder' -or $alternate.Tag -ne 'recordings' -or
                $primary.Bottom -ge $secondary.Top -or $secondary.Top -ne $alternate.Top -or
                $secondary.Right -ge $alternate.Left -or $alternate.Right -ne $primary.Right) {
                throw 'The final Close, Start and Recordings actions must fit two rows.'
            }
        }
    }
} finally {
    $form.Dispose()
    [Harmoni.DisplayForm]::RestoreDisplayScaling($previousDpi)
}
Write-Output 'Control Panel hidden WinForms layout and action checks passed.'
