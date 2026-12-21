# Drive the real request reader from a temporary pipe. No controller, host or services run.
$ErrorActionPreference = 'Stop'
$common = (Resolve-Path (Join-Path $PSScriptRoot '../../deploy/windows/launcher/Common.ps1')).Path
$client = {
    param($Source, $FixtureName, $State, $Timeout)
    $ErrorActionPreference = 'Stop'
    . $Source
    $script:PipeName = $FixtureName
    function Read-JsonFile {
        $record = @{ instance = 'fixture'; process = Current-ProcessIdentity }
        switch ($State.identityMode) {
            'replaced' { $record.instance = 'other' }
            'reused' { $record.process.started = '0' }
            'missing' { throw 'Identity unavailable.' }
        }
        return $record
    }
    try {
        if ($null -eq $State) { Send-ControlRequest 'status' $null $Timeout }
        else { Send-ControlRequest 'close_day' $null $Timeout -Progress $State }
    } catch { @{ failure = $_.Exception.Message } }
}

function Assert-ProgressRetry([string]$Mode, [string]$Expected) {
    $state.identityMode = $Mode
    $state.retry = $true
    $wait = [Diagnostics.Stopwatch]::StartNew()
    while ($state.retry -and -not $work.IsCompleted -and $wait.ElapsedMilliseconds -lt 2000) {
        Start-Sleep -Milliseconds 10
    }
    if ($work.IsCompleted -or $state.retry -or $state.feedback -cne $Expected) {
        throw "Retry did not check $Mode identity while awaiting the original reply."
    }
}

foreach ($case in 'progress','retry','plain','lost','nonce','error','deadline') {
    $name = 'HarmoniTest-' + [Guid]::NewGuid().ToString('N')
    $state = if ($case -ne 'plain') { [hashtable]::Synchronized(@{ step = '' }) }
    $timeout = if ($case -eq 'deadline') { 2000 } else { 5000 }
    $pipe = [IO.Pipes.NamedPipeServerStream]::new($name, 'InOut', 1, 'Byte', 'Asynchronous')
    $worker = [PowerShell]::Create()
    try {
        [void]$worker.AddScript($client).AddArgument($common).AddArgument($name).AddArgument($state).AddArgument($timeout)
        $connection = $pipe.BeginWaitForConnection($null, $null)
        $work = $worker.BeginInvoke()
        if (-not $connection.AsyncWaitHandle.WaitOne(5000)) { throw "Missing fixture connection for $case." }
        $pipe.EndWaitForConnection($connection)
        $reader = [IO.StreamReader]::new($pipe)
        $writer = [IO.StreamWriter]::new($pipe, [Text.UTF8Encoding]::new($false))
        $writer.AutoFlush = $true
        $line = $reader.ReadLineAsync()
        if (-not $line.Wait(5000)) { throw "Missing request for $case." }
        $request = $line.Result | ConvertFrom-Json
        if ($request.identity -cne 'fixture' -or -not $request.nonce -or
            [bool]$request.progress -ne ($case -ne 'plain')) { throw "Unexpected request for $case." }
        $reply = @{ identity = $request.identity; nonce = $request.nonce }
        if ($case -eq 'nonce') {
            $reply.nonce = 'unrelated'
            $reply.step = 'Wrong request'
        } elseif ($case -eq 'deadline') {
            # A late step must not start a second two-second deadline.
            $state.retry = $true
            if ($work.AsyncWaitHandle.WaitOne(1200)) { throw 'Request finished before its first step.' }
            if ($state.retry -or -not $state.feedback) { throw 'Retry before the first step was ignored.' }
            $reply.step = 'Waiting for nginx to stop...'
        } else {
            if ($case -in 'progress','error','retry','lost') {
                foreach ($step in 'Closing the runtime...', 'Waiting for nginx to stop...') {
                    $reply.step = $step
                    $writer.WriteLine(($reply | ConvertTo-Json -Compress))
                    $wait = [Diagnostics.Stopwatch]::StartNew()
                    while ($state.step -cne $step -and -not $work.IsCompleted -and $wait.ElapsedMilliseconds -lt 3000) {
                        Start-Sleep -Milliseconds 10
                    }
                    if ($state.step -cne $step -or $work.IsCompleted) { throw "Progress did not update before the final reply for $case." }
                    if ($case -eq 'retry' -and $step -eq 'Closing the runtime...') {
                        $healthy = 'Controller is running. Waiting for an update.'
                        Assert-ProgressRetry 'matching' $healthy
                        $writer.WriteLine(($reply | ConvertTo-Json -Compress))
                        if ($work.AsyncWaitHandle.WaitOne(250) -or $state.feedback -cne $healthy) {
                            throw 'A repeated step erased the current retry result.'
                        }
                        foreach ($mode in 'replaced','reused','missing') {
                            Assert-ProgressRetry $mode 'No reply. Open Help > Report a problem.'
                        }
                    } elseif ($state.retry -or $state.feedback) {
                        throw 'Feedback for the previous step survived a step change.'
                    }
                }
                $reply.Remove('step')
            }
            $reply.ok = $case -ne 'error'
            if ($reply.ok) { $reply.data = @{ phase = 'complete' } }
            else { $reply.message = 'Unable to stop nginx.' }
        }
        if ($case -eq 'lost') { $pipe.Dispose() }
        else { $writer.WriteLine(($reply | ConvertTo-Json -Compress)) }
        $limit = if ($case -eq 'deadline') { 1500 } else { 5000 }
        if (-not $work.AsyncWaitHandle.WaitOne($limit)) { throw "Request exceeded the original deadline for $case." }
        $results = $worker.EndInvoke($work)
        if ($results.Count -ne 1) { throw "Expected only the final result for $case." }
        $result = $results[0]
        switch ($case) {
            'lost' {
                if (-not $result.failure -or $result.phase -or $state.step -cne 'Waiting for nginx to stop...') {
                    throw 'Progress was mistaken for a final reply after the controller disconnected.'
                }
            }
            'nonce' { if ($state.step -or $result.failure -notlike '*identity changed*') { throw 'An unrelated step was accepted.' } }
            'error' { if ($result.failure -cne 'Unable to stop nginx.') { throw 'Progress hid a final failure.' } }
            'deadline' {
                if ($result.failure -notlike '*reply was unavailable*' -or $state.feedback -or $state.step -cne $reply.step) {
                    throw 'The late step did not clear feedback and time out on the original deadline.'
                }
            }
            default { if ($result.phase -cne 'complete') { throw "Missing final status for $case. $($result.failure)" } }
        }
    } finally {
        $pipe.Dispose()
        $worker.Dispose()
    }
}
Write-Output 'Controller progress, read-only retry, final replies, disconnect and request deadline passed.'
