$script:InstallRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../../..'))
$script:MachineRoot = Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'GPBB Harmoni'
$script:OperatorRoot = Join-Path $MachineRoot 'operator'
$script:ProfilePath = Join-Path $MachineRoot 'site-profile.json'
$script:PrivateSettings = Join-Path $OperatorRoot 'preferences.json'
$script:IdentityPath = Join-Path $OperatorRoot 'controller.json'
$script:JournalPath = Join-Path $OperatorRoot 'resources.json'
$script:HealthLogPath = Join-Path $OperatorRoot 'health.log'
$script:PowerShellPath = Join-Path $PSHOME 'powershell.exe'
$script:Sid = [Security.Principal.WindowsIdentity]::GetCurrent().User
# Keep the lock stable across releases, even if the pipe protocol changes.
$script:ControllerName = "GpbbHarmoni-$($Sid.Value)"
$script:MutexName = "Global\$ControllerName"
$script:PipeName = $ControllerName
$script:PythonPath = Join-Path $InstallRoot 'runtime/python.exe'

function Enter-HarmoniMutex([string]$Name, [int]$WaitMilliseconds = 0) {
    $mutex = [Threading.Mutex]::new($false, $Name)
    $held = $false
    try {
        try { $held = $mutex.WaitOne($WaitMilliseconds) }
        catch [Threading.AbandonedMutexException] { $held = $true }
        if ($held) { return $mutex }
    } finally {
        if (-not $held) { $mutex.Dispose() }
    }
}

function Exit-HarmoniMutex($Mutex) {
    if ($Mutex) {
        try { $Mutex.ReleaseMutex() } finally { $Mutex.Dispose() }
    }
}

function Read-JsonFile([string]$Path) {
    if (Test-Path -LiteralPath $Path) { Get-Content -Raw -Encoding UTF8 -LiteralPath $Path | ConvertFrom-Json }
}

function Write-JsonFile([string]$Path, $Value) {
    $pending = "$Path.$PID.tmp"
    [IO.File]::WriteAllText($pending, ($Value | ConvertTo-Json -Depth 12), [Text.UTF8Encoding]::new($false))
    if ([IO.File]::Exists($Path)) { [IO.File]::Replace($pending, $Path, [NullString]::Value) }
    else { [IO.File]::Move($pending, $Path) }
}

function Current-ProcessIdentity([int]$ProcessId = $PID) {
    $process = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
    if ($process) { @{ id = $process.Id; started = $process.StartTime.ToUniversalTime().Ticks.ToString() } }
}

function Test-ProcessIdentity($Identity) {
    if (-not $Identity.started -or [int]$Identity.id -le 0) { return $false }
    $current = Current-ProcessIdentity ([int]$Identity.id)
    return $null -ne $current -and $current.started -ceq $Identity.started
}

function Stop-HarmoniService($Service) {
    if ($Service.Status -eq 'Stopped') { return }
    # WinSW can spend 20 seconds stopping its child before SCM reports Stopped.
    # Allow the wrapper to finish, including when an earlier stop is still pending.
    try {
        if ($Service.Status -ne 'StopPending') { $Service.Stop() }
        $Service.WaitForStatus('Stopped', [TimeSpan]::FromSeconds(30))
    } catch {
        # The service can finish as the wait expires. Only trust a fresh SCM read.
        $Service.Refresh()
        if ($Service.Status -ne 'Stopped') { throw }
    }
}

function ConvertFrom-PrivateValue([string]$Cipher) {
    if (-not $Cipher) { return '' }
    $pointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR((ConvertTo-SecureString $Cipher))
    try { [Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer) }
}

function New-PrivateInvitationKey {
    $bytes = [byte[]]::new(32)
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $rng.GetBytes($bytes)
        $encoded = [Convert]::ToBase64String($bytes)
        ConvertTo-SecureString $encoded -AsPlainText -Force | ConvertFrom-SecureString
    } finally {
        [Array]::Clear($bytes, 0, $bytes.Length)
        $rng.Dispose()
    }
}

# Discard inherited cloud settings, including credentials from old installations.
# Only a verified DPAPI profile can be injected into the production runtime.
function Clear-BoothArchiveEnvironment($Start) {
    foreach ($key in @($Start.EnvironmentVariables.Keys)) {
        if ($key -match '^(HARMONI_(D1_|ARCHIVE_|MAIL_|EMAIL_|PRODUCER_|LOCAL_PROBE)|CLOUDFLARE_|D1_|CF_API_|PHRASE_KEY$|SNAPSHOT_KEY$|RECEIPT_KEY$|RESEND_)') {
            $Start.EnvironmentVariables.Remove($key)
        }
    }
}

function Read-BoothArchiveProfile($Saved) {
    if (-not $Saved.secret) { return }
    try {
        $plain = Read-ProfilePrivateValue $Saved.secret
        if (-not $plain) { return }
        $config = ConvertFrom-Json -InputObject $plain -ErrorAction Stop
        if ($config.account_id -ceq $Saved.account_id -and $config.database_id -ceq $Saved.database_id -and
            $config.host_id -ceq $Saved.host_id -and $config.token -and $Saved.checked_at) { return $config }
    } catch { } # An unreadable profile must never block live hosting.
}

function Start-BoothArchiveHelper([ValidateSet('check','status','sync')][string]$Action, $Body) {
    $start = [Diagnostics.ProcessStartInfo]::new($PythonPath, "-m archive_cli $Action")
    $start.WorkingDirectory = Join-Path $InstallRoot 'server'
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardOutputEncoding = [Text.Encoding]::UTF8
    Clear-BoothArchiveEnvironment $start
    $start.EnvironmentVariables['PYTHONUTF8'] = '1'
    $start.EnvironmentVariables['HARMONI_DATA_DIR'] = Join-Path $OperatorRoot 'data'
    # Configuration travels over a private stdin pipe, never the command
    # line. Drain stderr without copying process output into the health log.
    $process = [Diagnostics.Process]::Start($start)
    try {
        $process.BeginErrorReadLine()
        $result = $process.StandardOutput.ReadLineAsync()
        $bytes = [Text.Encoding]::UTF8.GetBytes(($Body | ConvertTo-Json -Depth 6 -Compress) + "`n")
        $pipe = $process.StandardInput.BaseStream
        $pipe.Write($bytes, 0, $bytes.Length)
        $pipe.Flush()
        $process.StandardInput.Dispose()
        return @{ process = $process; result = $result; clock = [Diagnostics.Stopwatch]::StartNew() }
    } catch {
        $process.StandardInput.Dispose()
        $process.Dispose()
        throw 'Could not submit the archive request.'
    }
}

function Start-AudioHelper([string]$Action, $Body = $null) {
    $runtime = Join-Path $InstallRoot 'server'
    $helperArgs = '"{0}" {1}' -f (Join-Path $PSScriptRoot 'audio_setup.py'), $Action
    $start = [Diagnostics.ProcessStartInfo]::new($PythonPath, $helperArgs)
    $start.WorkingDirectory = $runtime
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.EnvironmentVariables['PYTHONUTF8'] = '1'
    Clear-BoothArchiveEnvironment $start
    $start.EnvironmentVariables['PYTHONPATH'] = $runtime
    $start.EnvironmentVariables['HARMONI_DATA_DIR'] = Join-Path $OperatorRoot 'data'
    $process = [Diagnostics.Process]::Start($start)
    try {
        if ($null -ne $Body) {
            # .NET Framework's StandardInput inherits the console code page.
            # Send device names and other JSON directly as UTF-8 on every PC.
            $json = ($Body | ConvertTo-Json -Depth 5 -Compress) + "`n"
            $bytes = [Text.Encoding]::UTF8.GetBytes($json)
            $pipe = $process.StandardInput.BaseStream
            $pipe.Write($bytes, 0, $bytes.Length)
            $pipe.Flush()
        }
        if ($Action -ne 'monitor') { $process.StandardInput.Dispose() }
        return $process
    } catch {
        try { $process.StandardInput.Dispose() }
        finally { $process.Dispose() }
        throw
    }
}

function Invoke-BoothAudiencePassphrase([string]$Action, [string]$Value) {
    # Reads use the booth database. Only a change sends a value over the helper's UTF-8 stdin.
    $body = if ($Action -ne 'get-passphrase') { @{ value = $Value } }
    $process = Start-AudioHelper $Action $body
    try {
        $read = $process.StandardOutput.ReadLineAsync()
        if (-not $process.WaitForExit(10000)) {
            try { $process.Kill() } catch { }
            throw 'Could not confirm the audience passphrase. Reopen booth settings and check the saved value.'
        }
        $line = $read.GetAwaiter().GetResult()
        if ($process.ExitCode -ne 0 -or -not $line) { throw 'Could not confirm the audience passphrase. Reopen booth settings and check the saved value.' }
        return $line | ConvertFrom-Json
    } finally { $process.Dispose() }
}

function Read-ProfilePrivateValue([string]$Cipher) {
    try { ConvertFrom-PrivateValue $Cipher }
    catch { '' }
}

function Get-RecordingDirectory($Profile, $Preferences) {
    $value = $Preferences.recordings_directory
    if (-not $value) { $value = $Profile.recordings_directory }
    if (-not $value) { $value = Join-Path $OperatorRoot 'recordings' }
    if (-not [IO.Path]::IsPathRooted($value)) { throw 'Choose an absolute recording folder.' }
    [IO.Path]::GetFullPath($value)
}

function Assert-RecordingDirectory([string]$Path) {
    [void][IO.Directory]::CreateDirectory($Path)
    $probe = Join-Path $Path ('.harmoni-write-' + [Guid]::NewGuid().ToString('N'))
    try { [IO.File]::WriteAllText($probe, 'Harmoni write check') }
    finally { if (Test-Path -LiteralPath $probe) { Remove-Item -LiteralPath $probe } }
}

function Open-RecordingDirectory([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
        throw 'The recording folder is unavailable. Check its drive and permissions, then try again.'
    }
    $directory = (Get-Item -LiteralPath $Path).FullName
    $start = [Diagnostics.ProcessStartInfo]::new($directory)
    $start.UseShellExecute = $true
    [void][Diagnostics.Process]::Start($start)
}

function Get-ControllerRetryFeedback($Original) {
    # The controller serves one request at a time. While it owns this pipe
    # only the original process can be checked, never command completion.
    try {
        $current = Read-JsonFile $IdentityPath
        if ($current.instance -ceq $Original.instance -and
            $current.process.id -eq $Original.process.id -and
            $current.process.started -ceq $Original.process.started -and
            (Test-ProcessIdentity $Original.process)) {
            return 'Controller is running. Waiting for an update.'
        }
    } catch { } # An unreadable identity must not interrupt a pending shutdown.
    return 'No reply. Open Help > Report a problem.'
}

function Send-ControlRequest([string]$Action, $Payload, [int]$TimeoutMilliseconds = 175000, [hashtable]$Progress) {
    $identity = Read-JsonFile $IdentityPath
    if (-not $identity -or -not (Test-ProcessIdentity $identity.process)) { throw 'The controller is unavailable.' }
    $pipe = [IO.Pipes.NamedPipeClientStream]::new('.', $PipeName, [IO.Pipes.PipeDirection]::InOut)
    $retiringProcess = $null
    try {
        if ($Action -eq 'retire_if_idle') {
            # Pin the process before asking it to exit. An acknowledgement
            # can arrive before Windows releases its working directory.
            $retiringProcess = Get-Process -Id $identity.process.id -ErrorAction Stop
            [void]$retiringProcess.Handle
            if ($retiringProcess.StartTime.ToUniversalTime().Ticks.ToString() -cne $identity.process.started) {
                throw 'The controller identity changed. Retry setup.'
            }
        }
        $pipe.Connect(2500)
        $writer = [IO.StreamWriter]::new($pipe, [Text.UTF8Encoding]::new($false), 1024, $true)
        $reader = [IO.StreamReader]::new($pipe, [Text.UTF8Encoding]::new($false), $false, 1024, $true)
        $nonce = [Guid]::NewGuid().ToString('N')
        $request = @{
            identity = $identity.instance
            nonce = $nonce
            action = $Action
            payload = $Payload
        }
        if ($null -ne $Progress) { $request.progress = $true }
        $writer.WriteLine(($request | ConvertTo-Json -Depth 8 -Compress))
        $writer.Flush()
        # All progress messages share the original deadline. Only the final
        # reply can acknowledge a command.
        $timer = [Diagnostics.Stopwatch]::StartNew()
        while ($true) {
            $read = $reader.ReadLineAsync()
            $remaining = $TimeoutMilliseconds - $timer.ElapsedMilliseconds
            # Keep the same read pending across retries and use the original
            # deadline for the final fraction of a second and plain callers.
            while ($null -ne $Progress -and $remaining -gt 200 -and -not $read.Wait(200)) {
                if ($Progress.retry) {
                    $Progress.feedback = Get-ControllerRetryFeedback $identity
                    $Progress.retry = $false
                }
                $remaining = $TimeoutMilliseconds - $timer.ElapsedMilliseconds
            }
            if ($remaining -le 0 -or -not $read.Wait([int]$remaining) -or -not $read.Result) {
                throw 'The controller reply was unavailable. Open fresh status before retrying.'
            }
            $reply = $read.Result | ConvertFrom-Json
            if ($reply.identity -cne $identity.instance -or $reply.nonce -cne $nonce) {
                throw 'The controller identity changed. Try again.'
            }
            if ($null -ne $Progress -and $reply.step -is [string] -and $null -eq $reply.ok) {
                if ($Progress.step -cne $reply.step) {
                    $Progress.feedback = ''
                    $Progress.retry = $false
                    $Progress.step = $reply.step
                }
                continue
            }
            if (-not $reply.ok) { throw $reply.message }
            if ($retiringProcess -and $reply.data.retiring -and -not $retiringProcess.WaitForExit(3000)) {
                throw 'The Harmoni controller is still closing. Retry setup.'
            }
            return $reply.data
        }
    }
    finally {
        $pipe.Dispose()
        if ($retiringProcess) { $retiringProcess.Dispose() }
    }
}
