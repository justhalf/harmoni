# Run the actual stop sequence against a simulated Service Control Manager.
# No Windows service, machine journal, recording, host or pipe is accessed.
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.ServiceProcess
$launcher = Join-Path $PSScriptRoot '../../deploy/windows/launcher'
$tested = @('Stop-HarmoniService', 'Stop-OwnedService', 'Confirm-Stop', 'Read-Status',
    'Resolve-Command', 'Check-ExitedRuntime', 'Get-ControllerStatus', 'Assert-ShutdownRecordings', 'Test-CommandReceipt')
foreach ($file in 'Common', 'Controller') {
    $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $launcher "$file.ps1"), [ref]$null, [ref]$errors)
    if ($errors) { throw ($errors -join [Environment]::NewLine) }
    foreach ($node in $ast.FindAll({
        param($item)
        $item -is [Management.Automation.Language.FunctionDefinitionAst] -and $item.Name -in $tested
    }, $true)) { . ([scriptblock]::Create($node.Extent.Text)) }
}

$profile = @{ connector_service = 'tunnel'; nginx_service = 'web' }
function New-FixtureService([string]$Name, [double]$Delay) {
    $service = [pscustomobject]@{ Name = $Name; Status = 'Running'; Delay = $Delay; Stops = 0; Waits = 0 }
    $service | Add-Member ScriptMethod Stop {
        $this.Stops++
        $this.Status = 'StopPending'
    }
    $service | Add-Member ScriptMethod WaitForStatus {
        param($Target, $Timeout)
        $this.Waits++
        if ($Target -ne 'Stopped' -or $Timeout.TotalSeconds -gt 40) { throw 'Unexpected wait.' }
        if ($this.Delay -gt $Timeout.TotalSeconds) { throw 'Time out has expired.' }
        $this.Status = 'Stopped'
    }
    $service | Add-Member ScriptMethod Refresh {
        if ($this.Name -eq $stopAtBoundary) { $this.Status = 'Stopped' }
    }
    return $service
}
function Get-Service($Name) {
    if ($Name -notin 'tunnel','web') { throw 'Unexpected service query.' }
    return $services[$Name]
}
function Write-ControllerStep($Step) {}
function Write-HealthLog($Event) {}
function Set-ResourceJournal($State) { $journal.Add($State) }
function Release-Capture {}
function Stop-OwnedRuntime {
    if ($runtimeStalled) { throw 'Runtime did not exit.' }
    $backendProcess.HasExited = $true
    if ($restartWeb) { $services.web.Status = 'Running' }
}
function Get-PortOwners { if ($busyPort) { 8080 } }
function Read-Local($Path, $Body) {
    if ($Path -eq 'commands') {
        $requests.Add($Body.command)
        if ($Body.command -in 'close_day','skip_ku2') { $script:sequence++ }
        $id = if ($wrongReceipt) { 'unrelated' } else { $Body.command_id }
        return @{ status = 'acknowledged'; command_id = $id; run_id = $runId; service_id = $serviceId }
    }
    if ($Path -eq "commands/$($pendingCommand.command_id)") {
        $receiptRun = if ($wrongReceipt) { 'another-run' } else { $runId }
        return @{ status = 'acknowledged'; command_id = $pendingCommand.command_id; run_id = $receiptRun; service_id = $serviceId }
    }
    if ($Path) { throw 'Unexpected receipt lookup.' }
    $current = if ($stale -and $requests.Count) { 'earlier-run' } else { $runId }
    return @{ run_id = $current; state = $sessionState; sequence = $sequence; service_id = $serviceId; local_safe = $safe }
}
function Reset-ShutdownFixture([switch]$Standby) {
    $script:phase = 'running'
    $script:runId = 'run'
    $script:sequence = if ($Standby) { 0 } else { 7 }
    $script:serviceId = if ($Standby) { $null } else { 'two' }
    $script:sessionState = if ($Standby) { 'standby' } else { 'ended' }
    $script:confirmed = $script:pendingCommand = $script:completedCommand = $null
    $script:requests = [Collections.Generic.List[string]]::new()
    $script:journal = [Collections.Generic.List[string]]::new()
    $script:backendProcess = @{ HasExited = $false; ExitCode = 0 }
    $script:unconfirmed = $null
    $script:services = @{ tunnel = New-FixtureService tunnel 20.048; web = New-FixtureService web 0.25 }
    $script:safe = $true
    $script:stopAtBoundary = ''
    $script:stale = $script:busyPort = $script:restartWeb = $script:runtimeStalled = $script:wrongReceipt = $false
}
function Invoke-FixtureStop([string]$Action = 'close_day') {
    $payload = @{ command_id = [Guid]::NewGuid().ToString('N'); run_id = $runId; service_id = $serviceId; expected_sequence = $sequence }
    $script:failure = ''
    try { Confirm-Stop $payload $Action }
    catch { $script:failure = $_.Exception.Message }
}

# An early shutdown never completes the day, including after recovery.
foreach ($case in 'normal','connector','stale','unsafe','crash','busyPort','restartWeb') {
    Reset-ShutdownFixture -Standby
    $previous = @{ state = 'recovery' }
    $routeResults = @{ admin = @{ public = 'ready' } }
    switch ($case) {
        'connector' { $services.tunnel.Delay = 90 }
        'unsafe' { $safe = $false }
        'crash' { $backendProcess.ExitCode = 1 }
        'normal' {}
        default { Set-Variable -Name $case -Value $true }
    }
    Invoke-FixtureStop cancel_start
    if ($case -ne 'normal') {
        if (-not $failure -or $phase -in 'stopped','complete' -or $journal.Contains('stopped') -or
            $journal.Contains('complete') -or $pendingCommand.command -ne 'cancel_start') {
            throw "An unverified pre-service shutdown reached an idle state for $case."
        }
        if ($case -notin 'connector','unsafe') { continue }
        $services.tunnel.Delay = 1
        $safe = $true
        Invoke-FixtureStop drain
    }
    $status = Get-ControllerStatus
    if ($failure -or $status.phase -ne 'stopped' -or $status.snapshot -or $status.routes -or
        $status.completed_command -or $status.pending_command -or $runId -or $journal[-1] -ne 'stopped' -or
        $journal.Contains('complete') -or -not $backendProcess.HasExited -or
        $services.web.Status -ne 'Stopped' -or $services.tunnel.Status -ne 'Stopped' -or
        @($requests | Where-Object { $_ -eq 'cancel_start' }).Count -ne 1) {
        throw "Pre-service shutdown failed to restore a clean step 1 for $case. $failure"
    }
}
foreach ($state in 'starting','live','reconnecting','ending','ended') {
    Reset-ShutdownFixture
    $sessionState = $state
    $serviceId = 'KU1'
    $cancel = @{ command_id = [Guid]::NewGuid().ToString('N'); run_id = $runId; service_id = $null; expected_sequence = 0 }
    $rejected = $false
    try { Confirm-Stop $cancel 'cancel_start' } catch { $rejected = $true }
    if (-not $rejected -or $phase -ne 'running' -or $requests.Count -or $services.tunnel.Stops -or $backendProcess.HasExited) {
        throw "A stale cancellation reached the host while KU1 was $state."
    }
    Invoke-FixtureStop cancel_start
    if (-not $failure -or $requests.Count) { throw 'A fresh service cannot be cancelled as an empty booth.' }
}

foreach ($boundary in '', 'tunnel') {
    Reset-ShutdownFixture
    $stopAtBoundary = $boundary
    if ($boundary) { $services.tunnel.Delay = 90 }
    Invoke-FixtureStop
    if ($failure -or $phase -ne 'complete' -or $journal[-1] -ne 'complete' -or $pendingCommand -or
        -not $backendProcess.HasExited -or $services.web.Stops -ne 1 -or $services.tunnel.Stops -ne 1) {
        throw "The delayed connector did not finish one verified shutdown. $failure"
    }
}
foreach ($name in 'tunnel','web') {
    Reset-ShutdownFixture
    $services[$name].Delay = 90
    Invoke-FixtureStop
    $status = Get-ControllerStatus
    if ($failure -notlike '*stop*' -or $status.phase -ne 'recovery' -or $journal[-1] -ne 'recovery' -or
        $status.pending_command.command -ne 'close_day' -or $backendProcess.HasExited -or
        $services.web.Stops -ne 1 -or $services.tunnel.Stops -ne 1) {
        throw "A stalled $name skipped cleanup or stranded the controller. $failure"
    }
    $originalId = $pendingCommand.command_id
    Invoke-FixtureStop
    if (-not $failure -or $requests.Count -ne 1 -or $pendingCommand.command_id -cne $originalId) {
        throw 'A new close request displaced the original shutdown.'
    }
    $services[$name].Delay = 1
    Invoke-FixtureStop drain
    if ($failure -or $phase -ne 'complete' -or $completedCommand -ne 'close_day' -or
        ($requests -join ',') -ne 'close_day,drain' -or $services[$name].Waits -ne 2 -or
        $services.web.Stops -ne 1 -or $services.tunnel.Stops -ne 1) {
        throw "Continuing $name shutdown repeated a stop or lost the original command. $failure"
    }
}
foreach ($case in 'unsafe','malformed','stale','wrongReceipt','runtimeStalled','crash','busyPort','restartWeb') {
    Reset-ShutdownFixture
    switch ($case) {
        'unsafe' { $safe = $false }
        'malformed' { $safe = 'false' }
        'crash' { $backendProcess.ExitCode = 1 }
        default { Set-Variable -Name $case -Value $true }
    }
    Invoke-FixtureStop
    $status = Get-ControllerStatus
    if (-not $failure -or $status.phase -in 'complete','saving' -or $completedCommand -or $journal.Contains('complete')) {
        throw "Unsafe final state for $case."
    }
    if ($case -in 'unsafe','malformed','stale','wrongReceipt' -and $backendProcess.HasExited) {
        throw "Runtime exited without a fresh recording check for $case."
    }
    if ($case -eq 'wrongReceipt') {
        if (-not $unconfirmed -or $services.tunnel.Stops) { throw 'A mismatched receipt advanced shutdown.' }
        $wrongReceipt = $false
        $status = Get-ControllerStatus
        if ($unconfirmed -or $status.phase -ne 'recovery' -or $requests.Count -ne 1) {
            throw 'The original receipt was lost or close_day was resent.'
        }
    }
}
Reset-ShutdownFixture
$services.tunnel.Status = 'Stopped'
$safe = $false
Invoke-FixtureStop skip_ku2
if ($phase -ne 'recovery' -or $services.tunnel.Stops -or $backendProcess.HasExited) { throw 'Unsafe skip recovery.' }
$safe = $true
Invoke-FixtureStop drain
if ($phase -ne 'complete' -or $completedCommand -ne 'skip_ku2' -or ($requests -join ',') -ne 'skip_ku2,drain') {
    throw 'Recovery lost the original KU2 skip decision.'
}

# Run the watchdog body with fake identities and services, excluding its
# Common.ps1 initialization so no installed paths are ever read.
$source = [IO.File]::ReadAllText((Join-Path $launcher '../installer/Watchdog.ps1'))
$offset = $source.IndexOf('$first = Read-JsonFile')
if ($offset -lt 0) { throw 'Watchdog guard not found.' }
$watchdog = [scriptblock]::Create($source.Substring($offset))
foreach ($changed in $true,$false) {
    Reset-ShutdownFixture
    $services.tunnel.Delay = 90
    & {
        function Test-ProcessIdentity { $false }
        function Read-JsonFile {
            $stamp = if ($changed -and $services.tunnel.Waits) { 'new' } else { 'original' }
            return @{ state = 'recovery'; run_id = 'run'; updated_at = $stamp }
        }
        function Get-Service($Name) {
            switch ($Name) {
                'GpbbHarmoniConnector' { return $services.tunnel }
                'GpbbHarmoniNginx' { return $services.web }
                default { throw 'Unexpected service name.' }
            }
        }
        $errorText = ''
        try { & $watchdog } catch { $errorText = $_.Exception.Message }
        if ($services.tunnel.Stops -ne 1 -or ($changed -and $services.web.Stops) -or
            (-not $changed -and ($services.web.Stops -ne 1 -or $errorText -notlike '*GpbbHarmoniConnector*'))) {
            throw 'The watchdog skipped an orphan or touched a newer run.'
        }
    }
}
Write-Output 'Shutdown timing, pending service recovery, command identity and safety checks passed.'
