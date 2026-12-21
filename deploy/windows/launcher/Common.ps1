$script:InstallRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../../..'))
$script:MachineRoot = Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'GPBB Harmoni'
$script:OperatorRoot = Join-Path $MachineRoot 'operator'
$script:ProfilePath = Join-Path $MachineRoot 'site-profile.json'
$script:PrivateSettings = Join-Path $OperatorRoot 'preferences.json'
$script:LegacyIdentityPath = Join-Path $OperatorRoot 'controller.json'
$script:IdentityPath = Join-Path $OperatorRoot 'controller-v2.json'
$script:JournalPath = Join-Path $OperatorRoot 'resources.json'
$script:HealthLogPath = Join-Path $OperatorRoot 'health.log'
$script:PowerShellPath = Join-Path $PSHOME 'powershell.exe'
$script:Sid = [Security.Principal.WindowsIdentity]::GetCurrent().User
# Keep the panel and capture locks shared with older installations. The new
# controller can retire on update and must never connect to an old script.
$script:LegacyPipeName = "GpbbHarmoni-$($Sid.Value)"
$script:MutexName = "Global\$LegacyPipeName"
$script:PipeName = "$LegacyPipeName-v2"
$script:ControllerMutexName = "Global\$PipeName"
$script:PythonPath = Join-Path $InstallRoot 'runtime/python.exe'

# The previous component updater finishes with its old script in memory,
# so it can leave a desktop link behind. The new launcher ignores arguments.
# Clean up only that link, under the operator's account, on first open.
function Repair-LegacyStartShortcut([string]$Desktop = [Environment]::GetFolderPath('DesktopDirectory')) {
    if (-not $Desktop) { return }
    try {
        $path = Join-Path $Desktop 'Start Harmoni.lnk'
        if (-not [IO.File]::Exists($path) -or
            ([IO.File]::GetAttributes($path) -band [IO.FileAttributes]::ReparsePoint)) { return }
        $shell = New-Object -ComObject WScript.Shell
        $link = $shell.CreateShortcut($path)
        if ($link.TargetPath -ieq (Join-Path $InstallRoot 'deploy/windows/launcher/Open-Harmoni.exe') -and
            $link.Arguments -ieq '-StartHosting') {
            $link.Arguments = ''
            $link.Save()
        }
    } catch { Write-Verbose 'Repair installation can refresh the desktop shortcut.' }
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
    # Old Windows PowerShell journals can contain {} for an absent backend.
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
    # The helper shares the booth database with the browser dashboard. The value
    # travels over stdin, including on Windows consoles with a legacy code page.
    $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Value))
    $process = Start-AudioHelper $Action @{ value = $encoded }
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

function Read-BoothAudienceAccess($Preferences) {
    $legacy = $null -ne $Preferences -and $null -ne $Preferences.PSObject.Properties['audience_passphrase']
    $seed = if ($legacy) { Read-ProfilePrivateValue $Preferences.audience_passphrase } else { '' }
    $access = Invoke-BoothAudiencePassphrase 'get-passphrase' $seed
    if ($legacy -and $access.state -eq 'ready') {
        $Preferences.PSObject.Properties.Remove('audience_passphrase')
        try { Write-JsonFile $PrivateSettings $Preferences }
        catch { throw 'The audience passphrase is saved. The old setting could not be removed. Check booth profile permissions.' }
    }
    return $access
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
    try {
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
        # reply can acknowledge a command, including with an older controller.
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
            return $reply.data
        }
    }
    finally { $pipe.Dispose() }
}
