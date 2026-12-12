# Drive the real request reader from a temporary pipe. No controller, host or services run.
$ErrorActionPreference = 'Stop'
$common = (Resolve-Path (Join-Path $PSScriptRoot '../../deploy/windows/launcher/Common.ps1')).Path
$client = {
    param($Source, $FixtureName, $State, $Timeout)
    $ErrorActionPreference = 'Stop'
    . $Source
    $script:PipeName = $FixtureName
    function Read-JsonFile { @{ instance = 'fixture' } }
    function Test-ProcessIdentity { $true }
    try {
        if ($null -eq $State) { Send-ControlRequest 'status' $null $Timeout }
        else { Send-ControlRequest 'close_day' $null $Timeout -Progress $State }
    } catch { @{ failure = $_.Exception.Message } }
}

foreach ($case in 'progress','plain','legacy','nonce','error','deadline') {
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
            if ($work.AsyncWaitHandle.WaitOne(1200)) { throw 'Request finished before its first step.' }
            $reply.step = 'Waiting for nginx to stop...'
        } else {
            if ($case -in 'progress','error') {
                foreach ($step in 'Closing the runtime...', 'Waiting for nginx to stop...') {
                    $reply.step = $step
                    $writer.WriteLine(($reply | ConvertTo-Json -Compress))
                    $wait = [Diagnostics.Stopwatch]::StartNew()
                    while ($state.step -cne $step -and -not $work.IsCompleted -and $wait.ElapsedMilliseconds -lt 3000) {
                        Start-Sleep -Milliseconds 10
                    }
                    if ($state.step -cne $step -or $work.IsCompleted) { throw "Progress did not update before the final reply for $case." }
                }
                $reply.Remove('step')
            }
            $reply.ok = $case -ne 'error'
            if ($reply.ok) { $reply.data = @{ phase = 'complete' } }
            else { $reply.message = 'Unable to stop nginx.' }
        }
        $writer.WriteLine(($reply | ConvertTo-Json -Compress))
        $limit = if ($case -eq 'deadline') { 1500 } else { 5000 }
        if (-not $work.AsyncWaitHandle.WaitOne($limit)) { throw "Request exceeded the original deadline for $case." }
        $results = $worker.EndInvoke($work)
        if ($results.Count -ne 1) { throw "Expected only the final result for $case." }
        $result = $results[0]
        switch ($case) {
            'nonce' { if ($state.step -or $result.failure -notlike '*identity changed*') { throw 'An unrelated step was accepted.' } }
            'error' { if ($result.failure -cne 'Unable to stop nginx.') { throw 'Progress hid a final failure.' } }
            'deadline' { if ($result.failure -notlike '*reply was unavailable*') { throw 'A partial reply did not time out.' } }
            default { if ($result.phase -cne 'complete') { throw "Missing final status for $case. $($result.failure)" } }
        }
    } finally {
        $pipe.Dispose()
        $worker.Dispose()
    }
}
Write-Output 'Controller progress, final replies, legacy compatibility and request deadline passed.'
