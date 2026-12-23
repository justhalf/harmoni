# The elevated side accepts only phase changes and SHA-256 receipts. All file
# names it removes come from protected records, never from a pipe message.
function Get-RemovalValue($Key, $Name) {
    [Microsoft.Win32.Registry]::GetValue("HKEY_LOCAL_MACHINE\$Key", $Name, $null)
}

function Assert-RemovalBinding($Record, $State) {
    $id = $Record.installation_id
    $path = $Record.install_location
    $pending = Get-RemovalValue $RemovalProductKey 'RemovalPending'
    if ((Get-RemovalValue $RemovalProductKey 'InstallationId') -cne $id -or
        (Get-RemovalValue $RemovalProductKey 'InstallLocation') -ine $path -or
        (Get-RemovalValue $RemovalAppsKey 'InstallationId') -cne $id -or
        (Get-RemovalValue $RemovalAppsKey 'InstallLocation') -ine $path -or
        ($pending -and $pending -cne $id) -or ($State -and ($State.id -cne $id -or $pending -cne $id))) {
        throw 'The installation changed. Close this request and open GPBB Harmoni in Windows Installed apps.'
    }
    if ((Get-RemovalValue $RemovalProductKey 'PreviousLocation') -or
        [IO.File]::Exists((Join-Path $MachineRoot 'component-update.json'))) {
        throw 'Finish the interrupted installation or update before removing Harmoni.'
    }
    $marker = Read-JsonFile (Join-Path $path 'harmoni-install.json')
    if ($marker) {
        if ($marker.installation_id -cne $id -or $marker.install_location -ine $path -or
            -not $marker.files.Count -or (Compare-Object @($marker.files) @($Record.files))) {
            throw 'The installed inventory no longer matches this request. Repair Harmoni before removal.'
        }
    } elseif (-not $State) { throw 'The installed inventory is missing. Repair Harmoni before removal.' }
}

function Set-RemovalPending($Record, [switch]$Cancel) {
    $key = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($RemovalProductKey, $true)
    try {
        if ($Cancel) {
            Set-RemovalRegistration $Record
            $key.DeleteValue('RemovalPending', $false)
        } else {
            $key.SetValue('RemovalPending', $Record.installation_id)
            Set-RemovalRegistration $Record -Resume
        }
        $key.Flush()
    } finally { $key.Dispose() }
}

function Clear-RemovalRegistration($Record) {
    $key = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($RemovalProductKey, $true)
    try {
        if ($key.GetValue('InstallationId') -cne $Record.installation_id -or
            (Get-RemovalValue $RemovalAppsKey 'InstallationId') -cne $Record.installation_id) {
            throw 'The registered installation has changed.'
        }
        foreach ($name in 'PreviousLocation','InstallLocation','InstallationId','RemovalPending') {
            $key.DeleteValue($name, $false)
        }
        [Microsoft.Win32.Registry]::LocalMachine.DeleteSubKey($RemovalAppsKey, $false)
        $key.Flush()
        if ($key.GetValue('InstallLocation') -or $key.GetValue('RemovalPending') -or
            (Get-RemovalValue $RemovalAppsKey 'UninstallString')) { throw 'The installation entry is still present.' }
    } catch {
        $key.SetValue('InstallLocation', $Record.install_location)
        $key.SetValue('InstallationId', $Record.installation_id)
        $key.SetValue('RemovalPending', $Record.installation_id)
        Set-RemovalRegistration $Record -Resume
        throw
    } finally { $key.Dispose() }
}

function Remove-RecoveryPayload($Root, $Record) {
    $directories = [Collections.Generic.HashSet[string]]::new()
    foreach ($name in (@($Record.hashes.path) + @('removal.json','snapshot.json','pending-removal.json'))) {
        $path = Join-Path $Root $name
        try { [IO.File]::Delete($path) } catch [IO.DirectoryNotFoundException] {}
        $dir = [IO.Path]::GetDirectoryName($path)
        while ($dir -and $dir.StartsWith($Root, [StringComparison]::OrdinalIgnoreCase) -and $directories.Add($dir)) {
            $dir = [IO.Path]::GetDirectoryName($dir)
        }
    }
    foreach ($dir in ($directories | Sort-Object Length -Descending)) {
        if ([IO.Directory]::Exists($dir) -and -not [IO.Directory]::GetFileSystemEntries($dir).Length) {
            [IO.Directory]::Delete($dir, $false)
        }
    }
    $parent = [IO.Path]::GetDirectoryName($Root)
    if ([IO.Directory]::Exists($parent) -and -not [IO.Directory]::GetFileSystemEntries($parent).Length) {
        [IO.Directory]::Delete($parent, $false)
    }
}

function Get-RemovalOutcome($Result) {
    if ($null -eq $Result.errors -or $null -eq $Result.pending -or $null -eq $Result.warnings) {
        throw 'The removal result is incomplete. Retry from Windows Installed apps.'
    }
    if ($Result.errors.Count) { return 'incomplete' }
    if ($Result.pending.Count) { return 'pending' }
    if ($Result.warnings.Count) { return 'leftovers' }
    return 'success'
}

function Assert-NoHarmoniController($Record) {
    # The normal and previous mutexes are held in the operator process.
    # Also catch another Windows account or an unrecognized host version.
    $scriptPath = Join-Path $Record.install_location 'deploy/windows/launcher/Controller.ps1'
    $workers = Get-CimInstance Win32_Process -Filter "Name='powershell.exe' OR Name='pwsh.exe'" -ErrorAction Stop
    foreach ($worker in $workers) {
        if ($worker.CommandLine -and $worker.CommandLine.IndexOf($scriptPath, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
            throw 'A Harmoni controller is still open. Check other Windows sessions and finish any recording before retrying.'
        }
    }
}

function New-RemovalStream($Pipe) {
    $utf8 = [Text.UTF8Encoding]::new($false)
    $writer = [IO.StreamWriter]::new($Pipe,$utf8,4096,$true)
    $writer.AutoFlush = $true
    @{ reader = [IO.StreamReader]::new($Pipe,$utf8,$false,4096,$true); writer = $writer }
}
function Send-RemovalMessage($Stream, $Body) {
    $Stream.writer.WriteLine(($Body | ConvertTo-Json -Compress -Depth 5))
}

function Receive-RemovalMessage($Stream, $Report, [string]$Status) {
    $task = $Stream.reader.ReadLineAsync()
    while (-not $task.Wait(200)) { & $Report $Status }
    if (-not $task.Result) { throw 'The removal worker closed. Retry from Windows Installed apps.' }
    $message = $task.Result | ConvertFrom-Json
    if ($message.failure) { throw $message.failure }
    return $message
}

function Invoke-RemovalAdministrator($Stream, $Record, [string]$Root) {
    $setup = Enter-HarmoniMutex 'Global\GpbbHarmoniWindowsSetup'
    $transaction = Join-Path $Root 'removal.json'
    $state = $null
    $armed = $false
    $complete = $false
    try {
        if (-not $setup) { throw 'Another installation is open. Close it and retry.' }
        $state = Read-JsonFile $transaction
        Assert-RemovalBinding $Record $state
        Assert-NoHarmoniController $Record
        Assert-HarmoniRemovalReady -Program $Record.install_location -MachineRoot $MachineRoot
        Set-RemovalPending $Record
        $armed = $true
        Send-RemovalMessage $Stream @{ stage = 'ready'; hash = $state.hash }
        $hash = $Stream.reader.ReadLine()
        if ($hash -cnotmatch '\A[0-9A-F]{64}\z' -or ($state -and $hash -cne $state.hash)) {
            throw 'The preservation receipt is missing or changed. Check the saved copies before continuing.'
        }
        if (-not $state) {
            Write-JsonFile $transaction @{ id = $Record.installation_id; hash = $hash }
            $state = Read-JsonFile $transaction
            if ($state.hash -cne $hash) { throw 'Could not verify the recovery record.' }
        }
        Send-RemovalMessage $Stream @{ stage = 'preserved' }
        if ($Stream.reader.ReadLine() -cne 'remove') { return }
        Assert-RemovalBinding $Record $state
        Assert-NoHarmoniController $Record
        $result = Invoke-HarmoniRemoval -Program $Record.install_location -MachineRoot $MachineRoot -Inventory $Record -RecoveryRoot $Root
        $outcome = Get-RemovalOutcome $result
        if ($outcome -in 'success','leftovers') {
            Assert-NoHarmoniController $Record
            Clear-RemovalRegistration $Record
            $complete = $true
        }
        Send-RemovalMessage $Stream @{
            stage = $outcome
            details = @($result.errors) + @($result.pending) + @($result.warnings)
        }
        if ($complete) {
            # Keep this verified worker (and the global setup lock) until the
            # dialog closes. A warning retry only prunes known empty folders.
            while ($Stream.reader.ReadLine() -ceq 'prune') {
                $remaining = @(Invoke-HarmoniRemovalRemainders -Program $Record.install_location -MachineRoot $MachineRoot -Inventory $Record -RecoveryRoot $Root)
                Send-RemovalMessage $Stream @{ stage = 'pruned'; details = $remaining }
            }
        }
    } catch {
        $reason = if ($_.Exception.WasThrownFromThrowStatement) { $_.Exception.Message }
                  else { 'Windows could not finish removal. Check permissions and close Harmoni applications, then retry.' }
        try { Send-RemovalMessage $Stream @{ failure = $reason } } catch {}
    } finally {
        try {
            if ($armed -and -not $state -and -not [IO.File]::Exists($transaction)) { Set-RemovalPending $Record -Cancel }
            if ($complete) { Remove-RecoveryPayload $Root $Record }
        } finally { Exit-HarmoniMutex $setup }
    }
}

function Initialize-RemovalPipeCheck {
    if ('Harmoni.PipeOwner' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using Microsoft.Win32.SafeHandles;
using System.Runtime.InteropServices;
namespace Harmoni {
    public static class PipeOwner {
        [DllImport("kernel32.dll", SetLastError=true)]
        public static extern bool GetNamedPipeClientProcessId(SafePipeHandle pipe, out uint pid);
        [DllImport("kernel32.dll", SetLastError=true)]
        public static extern bool GetNamedPipeServerProcessId(SafePipeHandle pipe, out uint pid);
        [DllImport("user32.dll")]
        public static extern IntPtr GetShellWindow();
        [DllImport("user32.dll")]
        public static extern uint GetWindowThreadProcessId(IntPtr window, out uint pid);
    }
}
'@
}

function Get-RemovalDesktopSid {
    Initialize-RemovalPipeCheck
    [uint32]$shellId = 0
    $window = [Harmoni.PipeOwner]::GetShellWindow()
    if ($window -ne [IntPtr]::Zero -and [Harmoni.PipeOwner]::GetWindowThreadProcessId($window,[ref]$shellId)) {
        $shell = Get-CimInstance Win32_Process -Filter "ProcessId=$shellId"
        if ($shell.SessionId -eq [Diagnostics.Process]::GetCurrentProcess().SessionId) {
            $owner = $shell | Invoke-CimMethod -MethodName GetOwnerSid
            if ($owner.ReturnValue -eq 0 -and $owner.Sid) { return $owner.Sid }
        }
    }
    throw 'Open Uninstall from the Windows desktop where you use Harmoni.'
}

function Open-RemovalOnDesktop([string]$Worker) {
    # Installed apps can start a machine-wide uninstall as the approving
    # administrator. Ask the desktop's Explorer to run just the verified UI.
    # Shell.Application created in this process would inherit the wrong token.
    try {
        $windows = [Activator]::CreateInstance([Type]::GetTypeFromCLSID([Guid]'9BA05972-F6A8-11CF-A442-00A0C90A8F39'))
        $location = $null
        $root = $null
        [int]$hwnd = 0
        $desktop = $windows.FindWindowSW([ref]$location, [ref]$root, 8, [ref]$hwnd, 1)
        $argsText = '-NoProfile -STA -WindowStyle Hidden -ExecutionPolicy RemoteSigned -File "{0}" -DesktopLaunch' -f $Worker
        $desktop.Document.Application.ShellExecute($PowerShellPath, $argsText, $PSHOME, 'open', 0)
    } catch {
        throw 'Windows could not open the removal wizard on your desktop. Open the verified Harmoni setup file normally and choose Uninstall.'
    }
}

function Assert-RemovalRequester([uint32]$ServerId, [int]$RequestId, [string]$Started) {
    if ($ServerId -ne $RequestId -or -not (Test-ProcessIdentity @{ id = $RequestId; started = $Started })) {
        throw 'The requesting removal window changed. Open Uninstall again.'
    }
    $caller = Get-CimInstance Win32_Process -Filter "ProcessId=$ServerId"
    if ($caller.SessionId -ne [Diagnostics.Process]::GetCurrentProcess().SessionId -or $caller.ExecutablePath -ine $PowerShellPath) {
        throw 'The requesting Windows session could not be verified.'
    }
    $owner = $caller | Invoke-CimMethod -MethodName GetOwnerSid
    if ($owner.ReturnValue -ne 0 -or $owner.Sid -cne (Get-RemovalDesktopSid)) {
        throw 'Open Uninstall from the Windows desktop where you use Harmoni.'
    }
}

function Connect-RemovalAdministrator($Context, $Report) {
    Initialize-RemovalPipeCheck
    $name = 'HarmoniRemoval-' + [Guid]::NewGuid().ToString('N')
    $acl = [IO.Pipes.PipeSecurity]::new()
    $acl.SetAccessRuleProtection($true, $false)
    $acl.AddAccessRule([IO.Pipes.PipeAccessRule]::new([Security.Principal.SecurityIdentifier]::new('S-1-5-2'), 'FullControl', 'Deny'))
    foreach ($account in $Sid, [Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')) {
        $acl.AddAccessRule([IO.Pipes.PipeAccessRule]::new($account, 'FullControl', 'Allow'))
    }
    $pipe = [IO.Pipes.NamedPipeServerStream]::new($name,'InOut',1,'Byte','Asynchronous',4096,4096,$acl)
    $Context.pipe = $pipe
    $wait = $pipe.BeginWaitForConnection($null,$null)
    $arguments = '-NoProfile -NonInteractive -ExecutionPolicy RemoteSigned -File "{0}" -AdminChannel {1} -RequestId {2} -Started {3}' -f
        $Context.worker, $name, $PID, (Current-ProcessIdentity).started
    try {
        $admin = Start-Process -FilePath $PowerShellPath -ArgumentList $arguments -WorkingDirectory $PSHOME -WindowStyle Hidden -Verb RunAs -PassThru
    } catch { throw 'Windows administrator approval is required. Retry and approve the prompt to continue.' }
    $Context.admin = $admin
    $timer = [Diagnostics.Stopwatch]::StartNew()
    while (-not $wait.AsyncWaitHandle.WaitOne(150)) {
        if ($admin.HasExited -or $timer.ElapsedMilliseconds -gt 30000) { throw 'The administrator step did not start. Retry removal.' }
        & $Report 'Connecting to the approved removal worker...'
    }
    $pipe.EndWaitForConnection($wait)
    [uint32]$clientId = 0
    if (-not [Harmoni.PipeOwner]::GetNamedPipeClientProcessId($pipe.SafePipeHandle,[ref]$clientId) -or $clientId -ne $admin.Id) {
        throw 'Could not verify the removal worker. Close setup and try again.'
    }
    $Context.stream = New-RemovalStream $pipe
}

function Start-RemovalAdministrator([string]$Channel, $Record, $Root, [int]$RequestId, [string]$Started) {
    $principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Administrator approval required.' }
    Initialize-RemovalPipeCheck
    $pipe = [IO.Pipes.NamedPipeClientStream]::new('.', $Channel,'InOut','None','Identification')
    try {
        $pipe.Connect(10000)
        [uint32]$serverId = 0
        if (-not [Harmoni.PipeOwner]::GetNamedPipeServerProcessId($pipe.SafePipeHandle,[ref]$serverId)) { throw 'The operator could not be verified.' }
        Assert-RemovalRequester $serverId $RequestId $Started
        Invoke-RemovalAdministrator (New-RemovalStream $pipe) $Record $Root
    } finally { $pipe.Dispose() }
}

function Close-RemovalSession($Context) {
    if ($Context.pipe) {
        $Context.pipe.Dispose()
        $Context.pipe = $null
        $Context.stream = $null
    }
    if ($Context.admin) {
        try { [void]$Context.admin.WaitForExit(5000) } finally { $Context.admin.Dispose(); $Context.admin = $null }
    }
    if ($Context.locks) {
        Close-HarmoniUpgrade $Context.locks
        $Context.locks = $null
    }
}

function Invoke-RemovalExport($Context, [string]$Action, $Report) {
    $arguments = @('-I','-B','-X','utf8',(Join-Path $Context.root 'server/uninstall_export.py'),$Action,
        '--operator',$OperatorRoot,'--recordings',$Context.current,'--receipt',$Context.receipt,'--program',$Context.record.install_location)
    if ($Context.move) { $arguments += @('--move',$Context.move) }
    $quoted = foreach ($arg in $arguments) {
        if ($arg -match '["\x00-\x1f]') { throw 'Check the recording folder path.' }
        '"' + ($arg -replace '(\\+)$','$1$1') + '"'
    }
    $start = [Diagnostics.ProcessStartInfo]::new((Join-Path $Context.root 'runtime/python.exe'), ($quoted -join ' '))
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.WorkingDirectory = $PSHOME
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $process = [Diagnostics.Process]::Start($start)
    try {
        $output = $process.StandardOutput.ReadToEndAsync()
        $errors = $process.StandardError.ReadToEndAsync()
        while (-not $process.WaitForExit(200)) { & $Report 'Checking recordings and service history...' }
        $reply = $output.Result | ConvertFrom-Json
        if ($process.ExitCode -ne 0 -or -not $reply -or $null -eq $reply.recordings) {
            if ($reply.error) { throw [string]$reply.error }
            throw 'The history or recordings could not be verified. Check folder access and free space, then retry.'
        }
        return $reply
    } finally { $process.Dispose() }
}

function Remove-OperatorShortcuts($Record) {
    $launcher = Join-Path $Record.install_location 'deploy/windows/launcher/Open-Harmoni.exe'
    $links = @(
        (Join-Path ([Environment]::GetFolderPath('DesktopDirectory')) 'Start Harmoni.lnk'),
        (Join-Path ([Environment]::GetFolderPath('Programs')) 'Harmoni Control Panel.lnk')
    )
    foreach ($link in $links) {
        try {
            if (-not [IO.File]::Exists($link)) { continue }
            $shortcut = (New-Object -ComObject WScript.Shell).CreateShortcut($link)
            if ($shortcut.TargetPath -ine $launcher -or $shortcut.Arguments) { continue }
            [IO.File]::Delete($link)
            if ([IO.File]::Exists($link)) { throw 'Shortcut still exists.' }
        } catch { "Windows could not remove the shortcut at $link." }
    }
    $cache = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'GPBB Harmoni\Updates'
    try {
        if (-not [IO.Directory]::Exists($cache)) { return }
        Assert-HarmoniRemovalRoot $cache
        foreach ($folder in [IO.Directory]::GetDirectories($cache)) {
            if ([IO.Path]::GetFileName($folder) -cnotmatch '^[a-f0-9]{32}$') { continue }
            Assert-HarmoniRemovalRoot $folder
            foreach ($file in [IO.Directory]::GetFiles($folder)) {
                if ([IO.Path]::GetFileName($file) -match '^(GPBB-Harmoni-[\w.-]+\.(exe|zip)|[0-9a-f]{32}\.partial)$') { [IO.File]::Delete($file) }
            }
            if (-not [IO.Directory]::GetFileSystemEntries($folder).Length) { [IO.Directory]::Delete($folder,$false) }
        }
    } catch { "Windows could not clear the download cache at $cache." }
}


function Get-RemovalReview($Context) {
    $plan = Read-JsonFile $Context.receipt
    if (-not $plan) { $plan = Read-JsonFile ($Context.receipt + '.pending') }
    $Context.current = if ($plan) { $plan.roots[0] }
                       else { Get-RecordingDirectory (Read-JsonFile $ProfilePath) (Read-JsonFile $PrivateSettings) }
    $Context.move = [string]$plan.move
    $review = Invoke-RemovalExport $Context 'review' {}
    return @{
        program = $Context.record.install_location; resume = [bool]$plan; move = $Context.move
        folders = @($review.folders); history = $review.history; recordings = $review.recordings; unsent = $review.unsent
    }
}

function Invoke-RemovalAttempt($Context, [string]$Move, [scriptblock]$Report) {
    $keepWorker = $false
    $transaction = Join-Path $Context.root 'removal.json'
    $out = @{ details = @(); folders = @(); recordings = 0; history = $null; move = $Move }
    try {
        if ($Context.finished) {
            $keepWorker = $true
            $Context.stream.writer.WriteLine('prune')
            $response = Receive-RemovalMessage $Context.stream $Report 'Checking the remaining empty folders...'
            if ($response.stage -ne 'pruned') { throw 'Could not confirm the remaining folders.' }
            $out.outcome = 'success'
        } else {
            $Context.saved = $null
            $Context.move = $Move
            & $Report 'Waiting for the booth and its background controllers to close...'
            $Context.locks = Open-HarmoniUpgrade -InstallRoot $Context.record.install_location
            & $Report 'Waiting for Windows administrator approval...'
            Connect-RemovalAdministrator $Context $Report
            $ready = Receive-RemovalMessage $Context.stream $Report 'Checking the installation, recordings and Windows services...'
            if ($ready.stage -ne 'ready') { throw 'Windows could not verify the installation.' }
            $receipt = $Context.receipt
            if (-not $ready.hash -and (Get-RecordingDirectory (Read-JsonFile $ProfilePath) (Read-JsonFile $PrivateSettings)) -ine $Context.current) {
                throw 'The recording folder changed. Close this window and reopen Uninstall to review the new location.'
            }
            if ($ready.hash -and (-not [IO.File]::Exists($receipt) -or (Get-FileHash -LiteralPath $receipt).Hash -cne $ready.hash)) {
                throw 'The saved preservation receipt is missing or has changed. Restore the original receipt before retrying.'
            }
            & $Report 'Preserving recordings and exporting service history...'
            $step = if ($ready.hash) { 'verify' } else { 'preserve' }
            [void](Invoke-RemovalExport $Context $step $Report)
            $hash = (Get-FileHash -LiteralPath $receipt -Algorithm SHA256).Hash
            $Context.stream.writer.WriteLine($hash)
            $ack = Receive-RemovalMessage $Context.stream $Report 'Saving the recovery record...'
            if ($ack.stage -ne 'preserved' -or (Get-FileHash -LiteralPath $receipt).Hash -cne $hash) {
                throw 'The preservation record could not be confirmed. Retry from Installed apps.'
            }
            & $Report 'Verifying preserved files before removing any originals...'
            $Context.saved = Invoke-RemovalExport $Context 'finalize' $Report
            & $Report 'Removing the services, application and private settings...'
            $Context.stream.writer.WriteLine('remove')
            $response = Receive-RemovalMessage $Context.stream $Report 'Removing Harmoni and checking the result...'
            if ($response.stage -notin 'success','incomplete','leftovers','pending') { throw 'The removal result could not be confirmed.' }
            $out.outcome = $response.stage
            $Context.finished = $out.outcome -in 'success','leftovers'
            $keepWorker = $Context.finished
        }
        $out.details = @($response.details)
        if ($out.outcome -ne 'incomplete') {
            $out.details += @(Remove-OperatorShortcuts $Context.record)
            if ($out.outcome -eq 'success' -and $out.details.Count) { $out.outcome = 'leftovers' }
        }
        $out.message = switch ($out.outcome) {
            'success'    { 'GPBB Harmoni has been uninstalled. Local sign-ins have expired.' }
            'leftovers'  { 'Harmoni has been uninstalled. Close any program using the listed items to retry cleanup.' }
            'pending'    { 'Windows scheduled the remaining files for removal. After restarting, reopen GPBB Harmoni in Installed apps to verify removal.' }
            'incomplete' { 'Some required items remain. Check the details and retry here or from Windows Installed apps.' }
        }
    } catch {
        if ($Context.review -and ([IO.File]::Exists($Context.receipt) -or [IO.File]::Exists($Context.receipt + '.pending'))) {
            $Context.review.resume = $true
        }
        $out.outcome = if ([IO.File]::Exists($transaction)) { 'incomplete' } else { 'blocked' }
        $out.message = if ($_.Exception.WasThrownFromThrowStatement) { $_.Exception.Message }
                       else { 'Windows could not confirm this step. Check file access, then retry from Installed apps.' }
        $out.details = @($out.message)
    } finally {
        if (-not $keepWorker) { Close-RemovalSession $Context }
    }
    if ($Context.saved) {
        $out.folders = @($Context.saved.folders)
        $out.history = $Context.saved.history
        $out.recordings = $Context.saved.recordings
    }
    return $out
}
