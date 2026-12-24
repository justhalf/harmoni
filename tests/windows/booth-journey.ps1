# Run with Windows PowerShell -NoProfile -NonInteractive -STA in a fresh process.
# The fixture only touches a private test pipe and optional synthetic screenshots.
# No installed operator profile, host process, browser, service or audio device.
[CmdletBinding()]
param([string]$EvidenceDirectory = $env:HARMONI_EVIDENCE_DIR)

$ErrorActionPreference = 'Stop'
$launcher = (Resolve-Path (Join-Path $PSScriptRoot '../../deploy/windows/launcher')).Path
if ($EvidenceDirectory) {
    $EvidenceDirectory = [IO.Directory]::CreateDirectory($EvidenceDirectory).FullName
}
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
. "$launcher/Settings.ps1"
$site = @{ workflow = 'KU' }
$theme = Get-Content -Raw (Join-Path $PSScriptRoot '../../shared/theme.json') | ConvertFrom-Json
$appearance = 'Day'
$iconPath = Join-Path $PSScriptRoot 'fixture-missing-icon.ico'

# Load only the production control initialization and functions needed by
# this fixture. Exclude startup, controller creation, UI loop and updates.
$source = [IO.File]::ReadAllText("$launcher/ControlPanel.ps1")
$begin = $source.IndexOf('$previousDpi = [IntPtr]::Zero')
$end = $source.IndexOf('function Get-Palette')
if ($begin -lt 0 -or $end -lt $begin) { throw 'Panel initialization not found.' }
. ([scriptblock]::Create($source.Substring($begin, $end - $begin)))
$tunnelMenu = @{ Text = '' }
$commandItems.Add($tunnelMenu)
$required = @(
    'Get-PanelAction','Start-NextRequest','Invoke-Controller','Complete-PanelRequest','Resolve-PanelReceipt',
    'Get-CommandPayload','Get-ProgressText','Get-RouteTime','Get-SiteVerdict','Get-RecordingResult','New-SupportReport',
    'Get-Palette','Format-PanelStatus','Set-StopButtonStyle','Get-RouteDisplay','Measure-PanelText',
    'Set-PanelSummary','Set-Timeline','Update-PanelLayout','Show-Status','Show-HostProgress',
    'Get-StepDelay','Get-TransitionRows','Invoke-ProgressRetry','Get-HostTransition',
    'Write-ControllerStep'
)
foreach ($scriptName in 'ControlPanel','PanelCommands','Controller') {
    $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile("$launcher/$scriptName.ps1", [ref]$null, [ref]$errors)
    if ($errors) { throw ($errors -join [Environment]::NewLine) }
    foreach ($node in $ast.FindAll({
        param($item)
        $item -is [Management.Automation.Language.FunctionDefinitionAst] -and $item.Name -in $required
    }, $true)) { . ([scriptblock]::Create($node.Extent.Text)) }
}

$fixture = @{ calls = [Collections.Generic.List[string]]::new(); admin = 0 }
function Get-PanelSetup { @{ complete = $true; canStart = $true; tunnel = $true; rows = @() } }
function Open-Admin { $fixture.admin++ }

# Substitute only the process boundary. The actual Send-ControlRequest
# must deal with progress frames, a delayed read, EOF and the final nonce.
function Start-PanelRequest($Request) {
    if ($fixture.pipe -or $ui.job) { throw 'A second request displaced an outstanding command.' }
    $name = 'HarmoniTest-' + [Guid]::NewGuid().ToString('N')
    $fixture.pipe = [IO.Pipes.NamedPipeServerStream]::new($name,'InOut',1,'Byte','Asynchronous')
    $wait = $fixture.pipe.BeginWaitForConnection($null,$null)
    $client = {
        param($Common, $Name, $Action, $Payload, $Progress)
        $ErrorActionPreference = 'Stop'
        . $Common
        $script:PipeName = $Name
        function Read-JsonFile { @{ instance = 'fixture'; process = Current-ProcessIdentity } }
        Send-ControlRequest $Action $Payload -TimeoutMilliseconds 30000 -Progress $Progress
    }
    if (-not $Request.background) { $Request.progress = [hashtable]::Synchronized(@{ step = '' }) }
    $Request.worker = [PowerShell]::Create()
    [void]$Request.worker.AddScript($client).AddArgument("$launcher/Common.ps1").AddArgument($name).AddArgument(
        $Request.action).AddArgument($Request.payload).AddArgument($Request.progress)
    $Request.timer = [Diagnostics.Stopwatch]::StartNew()
    $ui.job = $Request
    $Request.result = $Request.worker.BeginInvoke()
    if (-not $wait.AsyncWaitHandle.WaitOne(5000)) { throw 'Fixture pipe connection failed.' }
    $fixture.pipe.EndWaitForConnection($wait)
    $line = [IO.StreamReader]::new($fixture.pipe).ReadLineAsync()
    if (-not $line.Wait(5000)) { throw 'No request on fixture pipe.' }
    $wire = $line.Result | ConvertFrom-Json
    if ($wire.action -cne $Request.action -or $wire.identity -cne 'fixture' -or
        $wire.nonce -notmatch '^[a-f0-9]{32}$' -or $wire.payload.command_id -cne $Request.payload.command_id) {
        throw 'Request changed between the panel and controller.'
    }
    $fixture.calls.Add($wire.action)
    $fixture.request = $wire
    $script:progressWriter = [IO.StreamWriter]::new($fixture.pipe, [Text.UTF8Encoding]::new($false))
    $script:progressWriter.AutoFlush = $true
}

function Send-FixtureStep([string]$Text) {
    $instance = 'fixture'
    $reply = $fixture.request
    Write-ControllerStep $Text
    $wait = [Diagnostics.Stopwatch]::StartNew()
    while ($ui.job.progress.step -cne $Text -and $wait.ElapsedMilliseconds -lt 3000) { Start-Sleep -Milliseconds 10 }
    Show-Status
    if ($operationStep.Text -cne $Text) { throw "The panel missed the step $Text" }
}

function Complete-Fixture($Data) {
    if ($null -ne $Data) {
        $frame = @{ identity = 'fixture'; nonce = $fixture.request.nonce; ok = $true; data = $Data }
        $progressWriter.WriteLine(($frame | ConvertTo-Json -Depth 12 -Compress))
        if (-not $ui.job.result.AsyncWaitHandle.WaitOne(5000)) { throw 'Panel worker did not read its reply.' }
    }
    $fixture.pipe.Dispose()
    $fixture.pipe = $script:progressWriter = $null
    if (-not $ui.job.result.AsyncWaitHandle.WaitOne(5000)) { throw 'Panel worker did not settle.' }
    Complete-PanelRequest
    Show-Status
}

function Invoke-RetryLink {
    if (-not $operationRetry.Enabled) { throw 'Retry should be enabled.' }
    $eventArgs = [Windows.Forms.LinkLabelLinkClickedEventArgs]::new($operationRetry.Links[0])
    $method = [Windows.Forms.LinkLabel].GetMethod('OnLinkClicked', [Reflection.BindingFlags]'NonPublic,Instance')
    $method.Invoke($operationRetry, @($eventArgs))
}

function Test-BusyRetry {
    $original = $ui.job
    $count = $fixture.calls.Count
    Invoke-RetryLink
    Start-NextRequest
    $wait = [Diagnostics.Stopwatch]::StartNew()
    while ($ui.job.progress.retry -and $wait.ElapsedMilliseconds -lt 3000) { Start-Sleep -Milliseconds 10 }
    Show-Status
    if ($ui.job -ne $original -or $fixture.calls.Count -ne $count -or $ui.job.result.IsCompleted -or
        $operationMessage.Text -notlike 'Controller is running*' -or $ui.queued) {
        throw 'Retry lost, replayed or completed a pending request.'
    }
}

function Initialize-ScreenHandles($Control) {
    [void]$Control.Handle
    foreach ($child in $Control.Controls) { Initialize-ScreenHandles $child }
}

function Test-VisibleInPanel($Control) {
    # The fixture never shows its form. Check local visibility overrides.
    while ($Control -and $Control -ne $form) {
        if ([ComponentModel.TypeDescriptor]::GetProperties($Control)['Visible'].ShouldSerializeValue($Control)) { return $false }
        $Control = $Control.Parent
    }
    return $Control -eq $form
}

function Test-Screen([string]$Name, [string]$Heading, [int]$Stage, [int]$Seconds = 0) {
    # Freeze the synthetic elapsed time only. The pipe continues on its own deadline.
    $ui.statusAt = [DateTimeOffset]'2026-12-13T12:04:16+08:00'
    if ($ui.transition) { $ui.transition.timer = @{ Elapsed = [TimeSpan]::FromSeconds($Seconds) } }
    foreach ($appearance in 'Day','Night') {
        foreach ($width in 350,1060) {
            $form.Size = [Drawing.Size]::Add([Drawing.Size]::new($width,650), $frameSize)
            $form.PerformLayout()
            Show-Status
            $headingControl = if ($ui.transition) { $operationStep } else { $statusHeading }
            $pane = if ($ui.transition) { $operation } else { $card }
            $showLinks = $ui.status.phase -eq 'running' -and -not $ui.transition
            $area = [Drawing.Rectangle]::Inflate($content.ClientRectangle, 2, 2)
            if ($headingControl.Text -cne $Heading -or ($Stage -ge 0 -and $stageList[$Stage].Tag.flag -ne 'Now') -or
                $viewport.AutoScroll -or $content.Bottom -gt $viewport.ClientSize.Height + 2 -or
                $content.Right -gt $viewport.ClientSize.Width + 2 -or -not $area.Contains($pane.Bounds) -or
                -not $area.Contains($detailsToggle.Bounds) -or -not (Test-VisibleInPanel $detailsToggle) -or
                $form.DetailsOpen -or (Test-VisibleInPanel $summary) -or (Test-VisibleInPanel $publicLinks) -ne $showLinks) {
                throw "Incorrect $Name layout at $width."
            }
            if ($ui.transition -and ($operation.Bounds.IntersectsWith($timeline.Bounds) -or $primary.Enabled -or
                $publicLinks.Enabled -or $tunnelMenu.Enabled -or $operationStep.Font.Size -le $operationTitle.Font.Size)) {
                throw "Stale actions or overlapping progress at $Name."
            }
            if (-not $EvidenceDirectory) { continue }
            Initialize-ScreenHandles $content
            $bitmap = [Drawing.Bitmap]::new($content.Width, $content.Height)
            try {
                $content.DrawToBitmap($bitmap, [Drawing.Rectangle]::new(0,0,$content.Width,$content.Height))
                $file = "panel-$Name-$($appearance.ToLowerInvariant())-$width.png"
                $bitmap.Save((Join-Path $EvidenceDirectory $file), [Drawing.Imaging.ImageFormat]::Png)
            } finally { $bitmap.Dispose() }
        }
    }
}

function Send-FixtureStatus($Status, [switch]$Retry) {
    if ($Retry) {
        $ui.nextPoll = [DateTime]::MaxValue
        Invoke-RetryLink
    } else { $ui.nextPoll = [DateTime]::MinValue }
    $ui.nextRoutes = [DateTime]::MaxValue
    Start-NextRequest
    if (-not $ui.job -or $fixture.request.action -ne 'status') { throw 'Expected read-only status.' }
    Complete-Fixture $Status
}

function Test-ResumedService($Recording, [int]$Stage) {
    # G14. Admin resumes the same service while this panel is still hosting.
    $name = $snapshot.service_name
    $prior = $Recording.state
    $snapshot.sequence++
    $Recording.state = 'recording'
    foreach ($state in 'starting','live') {
        $snapshot.state = $state
        Send-FixtureStatus $status
        Test-Screen "resume-$name-$state" "Check $name in the Admin Dashboard" $Stage
        if ($secondary.Enabled -or $secondary.Tag -ne 'locked' -or $primary.Tag -ne 'admin' -or
            $ui.status.snapshot.service_id -ne $Recording.service_id) {
            throw "Resuming $name left a stale shutdown action or selected a different service."
        }
    }
    $snapshot.state = 'ended'
    $snapshot.sequence += 2
    $Recording.state = $prior
    Send-FixtureStatus $status
}

try {
    # Create the native frame before fitting the synthetic monitor. Otherwise
    # CenterScreen can move this hidden window onto the physical desktop.
    $form.StartPosition = 'Manual'
    [void]$form.Handle
    $work = [Drawing.Rectangle]::new(0,0,1360,820)
    $form.FitDisplay(96,$work,[Drawing.Point]::Empty)
    # Use native bounds to avoid caching a client width larger than the screen.
    $frameSize = [Drawing.Size]::Subtract($form.Size, $form.ClientSize)
    $snapshot = @{
        run_id = 'fixture'; sequence = 1; state = 'standby'
        input = @{ signal = 'moving' }; captions = @{ caption_state = 'live' }
    }
    $status = @{ phase = 'running'; fresh = $true; snapshot = $snapshot; routes = @{} }
    foreach ($role in 'viewer','admin','verifier') {
        $status.routes[$role] = @{ public = 'ready'; local = 'ready'; public_checked_at = [DateTimeOffset]::UtcNow.ToString('o') }
    }

    # B01-B06. Opening the panel must leave the booth stopped.
    Send-FixtureStatus @{ phase = 'stopped' }
    Test-Screen stopped 'Turn on the Harmoni server' 0
    if ($ui.job -or $ui.queued -or $fixture.calls.Count -ne 1) { throw 'Startup ran without an explicit request.' }
    Invoke-Controller 'start'
    if ($fixture.request.action -cne 'start') { throw 'The explicit start request was lost.' }
    $step = 'Waiting for the audio server to respond...'
    Send-FixtureStep $step
    Test-Screen startup $step 0 4
    if ($operationRetry.Enabled) { throw 'Early Retry during normal startup.' }
    Test-Screen stalled $step 0 24
    Test-BusyRetry
    Send-FixtureStep 'Waiting for nginx to start...'
    if ($operationRetry.Enabled) { throw 'The delay leaked into the next step.' }
    Complete-Fixture $status
    Send-FixtureStatus $status
    if ($fixture.admin -ne 1 -or ($fixture.calls -join ',') -ne 'status,start,status') { throw 'Repeated shortcut launched another host or Admin.' }
    Test-Screen waiting 'Go to the Admin Dashboard' 1

    # The booth reports all KU states, including the KU1/KU2 decision.
    $snapshot.service_name = $snapshot.service_id = 'KU1'
    $snapshot.state = 'live'
    $ku1 = @{ service_name = 'KU1'; service_id = 'KU1'; state = 'recording' }
    $snapshot.recording_outcomes = @($ku1)
    Send-FixtureStatus $status
    Test-Screen ku1 'Check KU1 in the Admin Dashboard' 2
    # Keep an operator's open diagnostics in place across a real status poll.
    $closedBounds = $form.Bounds
    if (-not $work.Contains($closedBounds)) { throw 'The collapsed booth window is outside the test monitor.' }
    Switch-PanelDetails
    $openedBounds = $form.Bounds
    if (-not $work.Contains($openedBounds)) { throw 'Details expanded past the test monitor.' }
    $status.routes.admin.public = 'unavailable'
    Send-FixtureStatus $status
    if ($openedBounds.Height -le $closedBounds.Height -or $form.Bounds -ne $openedBounds -or
        -not $form.DetailsOpen -or -not (Test-VisibleInPanel $summary) -or
        $summary.Bounds.IntersectsWith($card.Bounds) -or $summary.Bounds.IntersectsWith($detailsToggle.Bounds) -or
        $summary.Bottom -gt $content.ClientSize.Height + 2 -or $summary.Right -gt $content.ClientSize.Width + 2) {
        throw 'A public route change closed Details or obscured the current action.'
    }
    Switch-PanelDetails
    if ($form.Bounds -ne $closedBounds) { throw 'Details did not restore the original booth window.' }
    if ($openLocal.Tag -ne 'local' -or -not $openLocal.Enabled -or $ui.status.snapshot.service_id -ne 'KU1') {
        throw 'A lost public route did not offer local control of KU1.'
    }
    $report = New-SupportReport 'status' 'Sensitive fixture text'
    if ($report.message -like '*Sensitive fixture*' -or $report.details -like '*Sensitive fixture*') {
        throw 'Unexpected exception contents in support message.'
    }
    $status.routes.admin.public = 'ready'
    $snapshot.state = 'ended'
    $ku1.state = 'ready'
    Send-FixtureStatus $status
    Test-Screen gap 'Wait for KU2' 3
    if ($primary.Tag -ne 'admin' -or $secondary.Tag -ne 'skip_ku2') { throw 'KU1 ended the day prematurely.' }
    Test-ResumedService $ku1 2
    if ($secondary.Tag -ne 'skip_ku2') { throw 'Ending the resumed KU1 lost the choice of KU2.' }
    $snapshot.service_name = $snapshot.service_id = 'KU2'
    $snapshot.state = 'live'
    $ku2 = @{ service_name = 'KU2'; service_id = 'KU2'; state = 'recording' }
    $snapshot.recording_outcomes += $ku2
    Send-FixtureStatus $status
    Test-Screen ku2 'Check KU2 in the Admin Dashboard' 4
    $snapshot.state = 'ended'
    $snapshot.services = @(@{ state = 'ended' },@{ state = 'ended' })
    $ku2.state = 'finalizing'
    Send-FixtureStatus $status
    Test-Screen finish 'Shut down Harmoni' 5
    if ($primary.Tag -ne 'close_day') { throw 'No Stop option after KU2.' }
    Test-ResumedService $ku2 4
    if ($primary.Tag -ne 'close_day') { throw 'Ending the resumed KU2 lost the shutdown action.' }

    # H05-H07 and F11. Lose the stop reply and reconcile the original ID.
    $payload = Get-CommandPayload
    Invoke-Controller 'close_day' $payload
    $step = 'Waiting for the Cloudflare connector to stop...'
    Send-FixtureStep $step
    Test-Screen stopping $step 5 4
    Test-Screen stalled-stop $step 5 24
    Test-BusyRetry
    Complete-Fixture $null
    Test-Screen unconfirmed 'Checking stop outcome...' 5 185
    $status.last_command_id = $payload.command_id
    $status.last_command_error = 'Recording export is pending or needs recovery. Keep the booth PC on.'
    $status.phase = 'recovery'
    $ku2.state = 'recoverable'
    $ku2.problem = 'export'
    $ku2.retryable = $true
    Send-FixtureStatus $status -Retry
    Test-Screen recovery 'Recording needs attention' 5
    if ($ui.reconcile -or $primary.Tag -ne 'drain' -or $feedback.Text -notlike '*Raw audio saved*' -or
        @($fixture.calls | Where-Object { $_ -eq 'close_day' }).Count -ne 1) { throw 'Unsafe or duplicate recovery.' }

    foreach ($problem in 'missing','incomplete') {
        $ku2.problem = $problem
        $ku2.retryable = $false
        $ku2.state = 'failed'
        Send-FixtureStatus $status
        if ($primary.Tag -ne 'report' -or $secondary.Tag -ne 'details' -or $summaryRows[1].value.Text -ne $problem) {
            throw "Offered an unsafe recovery for a $problem recording."
        }
    }
    $ku2.state = 'recoverable'
    $ku2.problem = 'export'
    $ku2.retryable = $true
    Send-FixtureStatus $status
    # Simulate a successful, explicitly requested recovery and confirmed completion.
    $recovery = Get-CommandPayload
    Invoke-Controller 'drain' $recovery
    Send-FixtureStep 'Verifying saved recordings...'
    $ui.transition.since = -35
    Show-Status
    Test-BusyRetry
    Send-FixtureStep 'Waiting for nginx to stop...'
    if ($operationRetry.Enabled) { throw 'A previous delay leaked into nginx shutdown.' }
    $ui.transition.since = -17
    Show-Status
    Test-BusyRetry
    Send-FixtureStep 'Checking that all Harmoni connections have closed...'
    $ku2.state = 'ready'
    $ku2.problem = $null
    $ku2.retryable = $false
    $snapshot.local_safe = $true
    $status.phase = 'complete'
    $status.completed_command = 'close_day'
    $status.last_command_id = $recovery.command_id
    $status.last_command_error = $null
    Complete-Fixture $status
    Test-Screen complete 'Safe to shut down the PC' -1
    if ($primary.Tag -ne 'close_panel' -or $secondary.Tag -ne 'recordings' -or $alternate.Tag -ne 'start' -or
        $primary.Bounds.IntersectsWith($secondary.Bounds) -or $alternate.Top -lt $secondary.Bottom) { throw 'Unexpected final actions.' }

    # H11. A new attempt must suppress the old shutdown confirmation even on EOF.
    Invoke-Controller 'start'
    Complete-Fixture $null
    Test-Screen restart 'Checking startup outcome...' 0 185
    if ($ui.reconcile.action -ne 'start' -or $summaryRows[0].value.Text -ne 'Unconfirmed') { throw 'Stale completion after restart.' }
    Send-FixtureStatus @{ phase = 'running'; fresh = $true; snapshot = @{ state = 'standby' }; routes = $status.routes } -Retry
    if ($ui.reconcile -or $statusHeading.Text -ne 'Go to the Admin Dashboard' -or -not $publicLinks.Enabled -or
        @($fixture.calls | Where-Object { $_ -eq 'start' }).Count -ne 2) { throw 'Reconnection replayed the command or left controls blocked.' }
    # A confirmed pre-service stop has no completion card or skip marker.
    $idle = @{ phase = 'running'; fresh = $true; snapshot = @{ run_id = 'new'; state = 'standby'; sequence = 0 }; routes = $status.routes }
    Send-FixtureStatus $idle
    if ($secondary.Tag -ne 'cancel_start' -or -not $secondary.Enabled -or $fixture.admin -ne 2) {
        throw 'The new run did not return to ordinary standby with a single Admin launch.'
    }
    $stop = Get-CommandPayload
    Invoke-Controller $secondary.Tag $stop
    Send-FixtureStep 'Stopping the server before KU1...'
    if ($stageList[1].Flag -ne 'Now' -or $stageList[2].Flag -ne 'Upcoming') {
        throw 'An unconfirmed stop advanced the workflow.'
    }
    $off = @{ phase = 'stopped'; last_command_id = $stop.command_id }
    Complete-Fixture $off
    Send-FixtureStatus $off
    if ($primary.Tag -ne 'start' -or -not $primary.Enabled -or $serverLamp.AccessibleName -ne 'Server off' -or
        $stageList[0].Flag -ne 'Now' -or ($stageList | Select-Object -Skip 1 | Where-Object Flag -ne 'Upcoming') -or
        @($fixture.calls | Where-Object { $_ -eq 'cancel_start' }).Count -ne 1) {
        throw 'A verified pre-service cancellation did not return to step 1.'
    }
    Write-Output 'Booth fixture passed startup, Resume for each KU, lost stop reply, recovery and lost restart reply.'
} finally {
    if ($fixture.pipe) { $fixture.pipe.Dispose() }
    if ($ui.job.worker) { $ui.job.worker.Dispose() }
    $form.Dispose()
    [Harmoni.DisplayForm]::RestoreDisplayScaling($previousDpi)
}
