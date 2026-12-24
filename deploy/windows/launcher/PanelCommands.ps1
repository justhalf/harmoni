# The host owns command dispatch, receipt reconciliation and booth data
# access. A panel-only release replaces the view without changing this code.
function Connect-PanelController {
    $originalController = Read-JsonFile $IdentityPath
    if (-not $originalController -or -not (Test-ProcessIdentity $originalController.process)) {
        # Explain an older owner's lock before starting a hidden process.
        # Controller.ps1 takes both locks again for its entire lifetime.
        $previous = Enter-HarmoniMutex "$MutexName-v2"
        if (-not $previous) {
            throw 'Another Harmoni controller is still running. Finish any recording, save your work, sign out of Windows and sign back in before reopening Harmoni.'
        }
        Exit-HarmoniMutex $previous
        $controller = Join-Path $PSScriptRoot 'Controller.ps1'
        Start-Process -FilePath $PowerShellPath -WorkingDirectory $PSHOME -WindowStyle Hidden -ArgumentList ('-NoProfile -ExecutionPolicy RemoteSigned -File "{0}"' -f $controller)
    }
}

function Start-PanelRepair {
    $setup = Join-Path $InstallRoot 'deploy/windows/installer/Install-Harmoni.ps1'
    Start-Process -FilePath $PowerShellPath -WorkingDirectory $PSHOME -WindowStyle Hidden -ArgumentList ('-NoProfile -STA -ExecutionPolicy RemoteSigned -File "{0}" -InstallAction Repair -PanelPid {1}' -f $setup, $PID)
}

function Open-PanelRecordings {
    Open-RecordingDirectory (Get-RecordingDirectory $site (Read-JsonFile $PrivateSettings))
}

function Get-PanelAppearance {
    $mode = (Read-JsonFile (Join-Path $OperatorRoot 'appearance.json')).mode
    if ($mode -in 'Day', 'Night', 'System') { return $mode }
    return 'System'
}

function Save-PanelAppearance([string]$Mode) {
    Write-JsonFile (Join-Path $OperatorRoot 'appearance.json') @{ mode = $Mode }
}

function Get-PanelLogLines {
    $lines = foreach ($path in @("$HealthLogPath.previous", $HealthLogPath)) {
        if (Test-Path -LiteralPath $path) { Get-Content -LiteralPath $path -Tail 60 }
    }
    $lines | Select-Object -Last 60
}

function Get-SupportReportPath([string]$Id) {
    if ($Id -cnotmatch '\A[a-f0-9]{8}\z') { throw 'Invalid report identifier.' }
    return Join-Path $OperatorRoot "reports/$Id.txt"
}

function Get-SupportReportNote([string]$Id) {
    $path = Get-SupportReportPath $Id
    if (Test-Path -LiteralPath $path -PathType Leaf) {
        try { $lines = [IO.File]::ReadAllLines($path); if ($lines.Length -ge 3) { return $lines[2] } } catch { }
    }
    return ''
}

function Save-SupportReport($Record, [string]$Summary, [string]$Note) {
    $path = Get-SupportReportPath $Record.id
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
    [IO.File]::WriteAllLines($path, [string[]]@($Summary, $Record.details, $Note))
}

function Open-Admin([switch]$Local) {
    try {
        if ($Local) {
            Start-Process "http://127.0.0.1:$($site.hosts.admin.local_port)/"
        } else {
            Start-Process "https://$($site.hosts.admin.hostname)/"
        }
    } catch {
        $ui.error = 'Windows could not open the default browser. Choose See public links and copy the Admin address.'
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
            elseif ($Action -eq 'sync_archive') { Send-ControlRequest $Action $Payload -TimeoutMilliseconds 5000 }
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

# The controller owns the transfer. Use the pipe only to submit the request,
# leaving the primary action available and never resending a lost command.
function Test-ArchiveRequest {
    return $ui.archiveRequest -or $ui.syncUncertain -or $ui.job.action -eq 'sync_archive' -or
        $ui.status.archive.state -in 'checking','syncing'
}

function Test-ArchiveReady([string]$Target) {
    $archive = $ui.status.archive
    return $Target -and $Target -ceq $archive.target -and $archive.enabled -and $archive.can_sync -and
        $archive.state -in 'pending','partial','unconfirmed' -and
        (Test-MaintenanceReady) -and -not (Test-ArchiveRequest)
}

function Request-ArchiveSync([string]$Target) {
    if (-not (Test-ArchiveReady $Target)) { return }
    $ui.archiveRequest = @{
        action = 'sync_archive'; background = $true
        payload = @{ target = $Target; command_id = [Guid]::NewGuid().ToString('N') }
    }
    Start-NextRequest
    Show-Status
}

function Start-NextRequest {
    if ($ui.job) { return }
    if ($ui.queued) {
        $ui.archiveRequest = $null
        $request = $ui.queued
        $ui.queued = $null
        Start-PanelRequest $request
        return
    }
    if ($ui.archiveRequest) {
        $request = $ui.archiveRequest
        $ui.archiveRequest = $null
        if (Test-ArchiveReady $request.payload.target) {
            Start-PanelRequest $request
            return
        }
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

function Get-CommandPayload {
    $state = $ui.status.snapshot
    @{
        run_id = $state.run_id
        expected_sequence = $state.sequence
        service_id = $state.service_id
        command_id = [Guid]::NewGuid().ToString('N')
    }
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
        $ui.syncUncertain = $false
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
        if ($action -eq 'sync_archive') {
            $ui.syncUncertain = $true
            $ui.nextPoll = [DateTime]::MinValue
            return
        }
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
