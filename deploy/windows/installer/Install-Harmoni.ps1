[CmdletBinding()]
param(
    [ValidateSet('Install', 'Repair', 'Uninstall', 'Enroll')][string]$InstallAction = 'Install',
    [switch]$Elevated,
    [string]$OperatorSid,
    [int]$OperatorPid,
    [string]$Started,
    [string]$EnrollmentPipe,
    [switch]$Bundled,
    [switch]$VerifyPackage
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../launcher/Common.ps1')
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
if (-not $VerifyPackage) { [Windows.Forms.Application]::EnableVisualStyles() }
$package = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../../..'))
$program = Join-Path $env:ProgramFiles 'GPBB Harmoni'
$installer = $MyInvocation.MyCommand.Path
$taskName = 'GPBB Harmoni orphan cleanup'
$dedicated = @('GpbbHarmoniConnector', 'GpbbHarmoniNginx')
$repairStage = $null
$setupMutex = $null
$ownsSetup = $false

# Keep setup feedback responsive even while PowerShell waits on WinSW or a
# large integrity check. The UI runspace receives only a non-sensitive label.
$progressState = [hashtable]::Synchronized(@{ step = ''; finished = $false })
$progressShell = $null
function Set-SetupStep([string]$Step) {
    $progressState.step = $Step
    if ($script:progressShell) { return }
    $progressState.finished = $false
    $script:progressShell = [PowerShell]::Create()
    $script:progressRunspace = [RunspaceFactory]::CreateRunspace()
    $progressRunspace.ApartmentState = 'STA'
    $progressRunspace.Open()
    $progressShell.Runspace = $progressRunspace
    [void]$progressShell.AddScript({
        param($state)
        Add-Type -AssemblyName System.Windows.Forms
        Add-Type -AssemblyName System.Drawing
        $window = [Windows.Forms.Form]::new()
        $window.Text = 'GPBB Harmoni setup'
        $window.ClientSize = [Drawing.Size]::new(490, 110)
        $window.StartPosition = 'CenterScreen'
        $window.ControlBox = $false
        $window.FormBorderStyle = 'FixedDialog'
        $label = [Windows.Forms.Label]::new()
        $label.SetBounds(18, 16, 452, 50)
        $label.Font = [Drawing.Font]::new('Segoe UI', 11)
        $label.Text = $state.step
        $window.Controls.Add($label)
        $bar = [Windows.Forms.ProgressBar]::new()
        $bar.Style = 'Marquee'
        $bar.SetBounds(18, 68, 452, 21)
        $window.Controls.Add($bar)
        $timer = [Windows.Forms.Timer]::new()
        $timer.Interval = 100
        $timer.Add_Tick({
            if ($state.finished) { $window.Close() }
            elseif ($label.Text -ne $state.step) { $label.Text = $state.step }
        })
        $timer.Start()
        try { if (-not $state.finished) { [void]$window.ShowDialog() } }
        finally { $timer.Dispose(); $window.Dispose() }
    }).AddArgument($progressState)
    $script:progressHandle = $progressShell.BeginInvoke()
}
function Close-SetupProgress {
    if (-not $script:progressShell) { return }
    $progressState.finished = $true
    try { if ($progressHandle) { [void]$progressShell.EndInvoke($progressHandle) } }
    finally {
        $progressShell.Dispose()
        if ($progressRunspace) { $progressRunspace.Dispose() }
        $script:progressShell = $null
        $script:progressHandle = $null
    }
}

function Confirm-SetupStep([string]$Title, [string]$Text, [string]$Action, [string]$Cancel, [switch]$ShowGuide) {
    $dialog = [Windows.Forms.Form]::new()
    try {
        $dialog.Text = $Title
        $dialog.StartPosition = 'CenterScreen'
        $dialog.AutoScaleMode = 'Dpi'
        $dialog.AutoScroll = $true
        $dialog.Font = [Drawing.Font]::new('Segoe UI', 11)
        $dialog.ClientSize = [Drawing.Size]::new(590, 298)
        $message = [Windows.Forms.TextBox]::new()
        $message.Multiline = $true
        $message.ReadOnly = $true
        $message.ScrollBars = 'Vertical'
        $message.BorderStyle = 'None'
        $message.Text = $Text
        $message.SetBounds(22, 23, 546, 145)
        $message.AccessibleName = $Title
        $message.TabStop = $true
        $dialog.Controls.Add($message)
        if ($ShowGuide) {
            $guide = [Windows.Forms.LinkLabel]::new()
            $guide.Text = 'Open Windows setup guide'
            $guide.SetBounds(22, 180, 348, 30)
            $guide.Add_LinkClicked({ Start-Process -FilePath (Join-Path $program 'help/windows-setup.html') })
            $dialog.Controls.Add($guide)
        }
        $accept = [Windows.Forms.Button]::new()
        $accept.Text = $Action
        $accept.SetBounds(22, 231, 307, 43)
        $accept.DialogResult = 'OK'
        $dialog.Controls.Add($accept)
        $back = [Windows.Forms.Button]::new()
        $back.Text = $Cancel
        $back.SetBounds(343, 231, 215, 43)
        $back.DialogResult = 'Cancel'
        $dialog.Controls.Add($back)
        $dialog.CancelButton = $back
        $dialog.ActiveControl = if ($InstallAction -eq 'Uninstall') { $back } else { $accept }
        return $dialog.ShowDialog() -eq 'OK'
    } finally { $dialog.Dispose() }
}

function Set-VerifiedShortcut($Shell, $Entry, [string]$Launcher) {
    $link = $Shell.CreateShortcut($Entry.path)
    $link.TargetPath = $Launcher
    $link.Arguments = $Entry.arguments
    $link.WorkingDirectory = $program
    $link.IconLocation = (Join-Path $program 'shared/brand/assets/harmoni.ico') + ',0'
    $link.Save()
    $readback = $Shell.CreateShortcut($Entry.path)
    if (-not (Test-Path -LiteralPath $Entry.path -PathType Leaf) -or
        -not (Test-Path -LiteralPath $Launcher -PathType Leaf) -or
        $readback.TargetPath -ine $Launcher -or [string]$readback.Arguments -cne $Entry.arguments) {
        throw "Setup could not verify the program and launch options for $($Entry.path)."
    }
}

function Write-EnrollmentStatus {
    # Only the service and administrators can inspect the token directory.
    $saved = Test-Path -LiteralPath (Join-Path $MachineRoot 'connector/token.txt') -PathType Leaf
    Write-JsonFile (Join-Path $MachineRoot 'tunnel-status.json') @{ saved = $saved }
}

function Message([string]$Text) {
    [void][Windows.Forms.MessageBox]::Show($Text, 'GPBB Harmoni setup')
}
function Is-Administrator {
    $principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
    $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}
function Assert-Stopped {
    foreach ($name in $dedicated) {
        $running = Get-Service -Name $name -ErrorAction SilentlyContinue
        if ($running -and $running.Status -ne 'Stopped') { throw 'Stop Harmoni before changing its installation.' }
        if ($running) {
            $metadata = Get-CimInstance Win32_Service -Filter "Name='$name'"
            $expected = Join-Path $program ("services/$name.exe")
            $image = $metadata.PathName.Trim('"')
            if ($image -ine $expected) {
                throw "A service named $name belongs to a different installation. It was left untouched."
            }
        }
    }
    $journal = Read-JsonFile $JournalPath
    if ($journal -and (Test-ProcessIdentity $journal.backend)) { throw 'Close the active Harmoni capture before continuing.' }
}
function Invoke-Checked([string]$Command, [string[]]$Arguments) {
    & $Command @Arguments | Out-Null
    if (($Command -eq 'robocopy.exe' -and $LASTEXITCODE -ge 8) -or ($Command -ne 'robocopy.exe' -and $LASTEXITCODE -ne 0)) { throw "Windows setup failed while running $([IO.Path]::GetFileName($Command))." }
}
function Set-FolderAccess([string]$Path, [string[]]$Extra) {
    [void][IO.Directory]::CreateDirectory($Path)
    $permissions = @($Path, '/inheritance:r', '/grant:r', '*S-1-5-18:(OI)(CI)F', '*S-1-5-32-544:(OI)(CI)F') + $Extra
    Invoke-Checked 'icacls.exe' $permissions
}
function Grant-ServiceAccess([string]$Name) {
    $line = (& sc.exe sdshow $Name | Where-Object { $_ -match '^D:' } | Select-Object -First 1)
    if (-not $line) { throw "Could not read the dedicated $Name service security descriptor." }
    $descriptor = [Security.AccessControl.RawSecurityDescriptor]::new($line.Trim())
    $sidObject = [Security.Principal.SecurityIdentifier]::new($OperatorSid)
    for ($i = $descriptor.DiscretionaryAcl.Count - 1; $i -ge 0; $i--) {
        if ($descriptor.DiscretionaryAcl[$i].SecurityIdentifier -eq $sidObject) { $descriptor.DiscretionaryAcl.RemoveAce($i) }
    }
    $access = [Security.AccessControl.CommonAce]::new(
        [Security.AccessControl.AceFlags]::None, [Security.AccessControl.AceQualifier]::AccessAllowed,
        0x34, $sidObject, $false, $null)
    $descriptor.DiscretionaryAcl.InsertAce($descriptor.DiscretionaryAcl.Count, $access)
    Invoke-Checked 'sc.exe' @('sdset', $Name, $descriptor.GetSddlForm([Security.AccessControl.AccessControlSections]::All))
}
function Install-Service([string]$Name, [string]$Executable, [string]$Arguments, [string]$StopInfo = '') {
    $directory = Join-Path $program 'services'
    [void][IO.Directory]::CreateDirectory($directory)
    Copy-Item -LiteralPath (Join-Path $program 'tools/WinSW.exe') -Destination (Join-Path $directory "$Name.exe") -Force
    $exe = [Security.SecurityElement]::Escape($Executable)
    $arg = [Security.SecurityElement]::Escape($Arguments)
    $logs = [Security.SecurityElement]::Escape((Join-Path $MachineRoot 'service-logs'))
    $config = @"
<service>
  <id>$Name</id>
  <name>$Name</name>
  <description>Dedicated GPBB Harmoni booth component</description>
  <executable>$exe</executable>
  <arguments>$arg</arguments>
  $StopInfo
  <serviceaccount><username>NT AUTHORITY\LocalService</username></serviceaccount>
  <startmode>Manual</startmode>
  <stoptimeout>20 sec</stoptimeout>
  <logpath>$logs</logpath>
  <log mode="roll-by-size"><sizeThreshold>4096</sizeThreshold><keepFiles>2</keepFiles></log>
</service>
"@
    [IO.File]::WriteAllText((Join-Path $directory "$Name.xml"), $config, [Text.UTF8Encoding]::new($false))
    if (Get-Service -Name $Name -ErrorAction SilentlyContinue) { Invoke-Checked (Join-Path $directory "$Name.exe") @('refresh') }
    else { Invoke-Checked (Join-Path $directory "$Name.exe") @('install') }
    Grant-ServiceAccess $Name
}
function Install-Watchdog {
    $watchdog = Join-Path $program 'deploy/windows/installer/Watchdog.ps1'
    $action = New-ScheduledTaskAction -Execute $PowerShellPath -Argument ('-NoProfile -ExecutionPolicy RemoteSigned -File "{0}"' -f $watchdog)
    $first = (Get-Date).AddMinutes(1)
    $repeat = New-ScheduledTaskTrigger -Once -At $first -RepetitionInterval (New-TimeSpan -Minutes 1)
    $startup = New-ScheduledTaskTrigger -AtStartup
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable
    Register-ScheduledTask -TaskName $taskName -Action $action -Trigger @($repeat, $startup) -Settings $settings -User 'SYSTEM' -RunLevel Highest -Force | Out-Null
    $scheduler = New-Object -ComObject 'Schedule.Service'
    $scheduler.Connect()
    $task = $scheduler.GetFolder('\').GetTask($taskName)
    $descriptor = [Security.AccessControl.RawSecurityDescriptor]::new($task.GetSecurityDescriptor(4))
    $sidObject = [Security.Principal.SecurityIdentifier]::new($OperatorSid)
    $read = [Security.AccessControl.CommonAce]::new(
        [Security.AccessControl.AceFlags]::None, [Security.AccessControl.AceQualifier]::AccessAllowed,
        -2147483648, $sidObject, $false, $null)
    $descriptor.DiscretionaryAcl.InsertAce($descriptor.DiscretionaryAcl.Count, $read)
    $task.SetSecurityDescriptor($descriptor.GetSddlForm([Security.AccessControl.AccessControlSections]::Access), 0)
}
function Confirm-Package {
    $index = Read-JsonFile (Join-Path $package 'checksums.json')
    if (-not $index) { throw 'The release integrity manifest is missing.' }
    foreach ($entry in $index.files) {
        $fullPath = [IO.Path]::GetFullPath((Join-Path $package $entry.path))
        if (-not $fullPath.StartsWith($package + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
            throw 'The release manifest contains an invalid path.'
        }
        if (-not (Test-Path -LiteralPath $fullPath -PathType Leaf) -or (Get-FileHash -LiteralPath $fullPath).Hash -ine $entry.sha256) {
            throw "Release integrity check failed for $($entry.path)."
        }
    }
}

function Get-RepairArchivePath([string]$Hash) {
    if ($Hash -notmatch '^[a-f0-9]{64}$') { throw 'The cached setup record is invalid.' }
    Join-Path $MachineRoot "repair-$Hash.zip"
}
function Save-RepairSource([string]$Reference) {
    $previous = Read-JsonFile $Reference
    if ($Bundled) {
        $archive = Join-Path (Split-Path -Parent $package) 'package.zip'
        $hash = (Get-FileHash -LiteralPath $archive).Hash
        $cached = Get-RepairArchivePath $hash
        if (-not [IO.File]::Exists($cached) -or (Get-FileHash -LiteralPath $cached).Hash -ine $hash) {
            $pending = "$cached.$PID.pending"
            try {
                [IO.File]::Copy($archive, $pending)
                if ((Get-FileHash -LiteralPath $pending).Hash -ine $hash) { throw 'The setup archive changed during installation.' }
                if ([IO.File]::Exists($cached)) { [IO.File]::Replace($pending, $cached, [NullString]::Value) }
                else { [IO.File]::Move($pending, $cached) }
            } finally {
                Remove-Item -LiteralPath $pending -ErrorAction SilentlyContinue
            }
        }
        $source = @{ archive_sha256 = $hash }
    } else {
        $source = @{
            path = $package
            sha256 = (Get-FileHash -LiteralPath (Join-Path $package 'checksums.json')).Hash
        }
    }
    Write-JsonFile $Reference $source
    if ($previous.archive_sha256 -match '^[a-f0-9]{64}$' -and $previous.archive_sha256 -ine $source.archive_sha256) {
        Remove-Item -LiteralPath (Get-RepairArchivePath $previous.archive_sha256) -ErrorAction SilentlyContinue
    }
}

try {
    if ($VerifyPackage) {
        Confirm-Package
        exit 0
    }
    if (-not $Elevated) {
        if ($InstallAction -eq 'Enroll') { throw 'Open enrollment from the Control Panel.' }
        $identity = Current-ProcessIdentity
        $desktop = [Environment]::GetFolderPath('DesktopDirectory')
        $programs = [Environment]::GetFolderPath('Programs')
        if (-not $desktop -or -not $programs) { throw 'Sign in to the AV user''s desktop before running setup.' }
        $question = "$InstallAction GPBB Harmoni for the current AV profile? Windows may ask a maintainer to authorize the change. Hosting will stay stopped."
        if (-not (Confirm-SetupStep 'GPBB Harmoni setup' $question "$InstallAction GPBB Harmoni" 'Cancel')) { return }
        $arguments = '-NoProfile -STA -ExecutionPolicy Bypass -File "{0}" -Elevated -InstallAction {1} -OperatorSid {2} -OperatorPid {3} -Started {4}' -f
            $installer, $InstallAction, $Sid.Value, $PID, $identity.started
        if ($Bundled) { $arguments += ' -Bundled' }
        do {
            try {
                $helper = Start-Process -FilePath $PowerShellPath -ArgumentList $arguments -Verb RunAs -WindowStyle Hidden -Wait -PassThru
                if ($helper.ExitCode -ne 0) { throw 'The authorized step did not finish. Check the reported problem, then retry.' }
                break
            } catch {
                if (-not (Confirm-SetupStep 'Authorization or setup failed' $_.Exception.Message "Retry $InstallAction" 'Close setup')) { exit 1 }
            }
        } while ($true)
        $shortcuts = @(
            @{ path = (Join-Path $desktop 'Start Harmoni.lnk'); arguments = '-StartHosting' },
            @{ path = (Join-Path $programs 'Harmoni Control Panel.lnk'); arguments = '' }
        )
        if ($InstallAction -eq 'Uninstall') {
            foreach ($entry in $shortcuts) { Remove-Item -LiteralPath $entry.path -ErrorAction SilentlyContinue }
            Message 'Harmoni programs were removed. Recordings and preferences were retained.'
            return
        }
        # A previous build's local checks cannot certify the replacement.
        Remove-Item -LiteralPath (Join-Path $OperatorRoot 'local-check.json') -ErrorAction SilentlyContinue
        $launcher = Join-Path $program 'deploy/windows/launcher/Open-Harmoni.exe'
        $shell = New-Object -ComObject WScript.Shell
        foreach ($entry in $shortcuts) {
            do {
                try {
                    Set-SetupStep "Creating and checking $([IO.Path]::GetFileName($entry.path))..."
                    Set-VerifiedShortcut $shell $entry $launcher
                    break
                } catch {
                    Close-SetupProgress
                    if (-not (Confirm-SetupStep 'Check the shortcut location' $_.Exception.Message 'Retry shortcut' 'Close setup')) { exit 1 }
                }
            } while ($true)
        }
        Close-SetupProgress
        $summary = @"
Installed for this AV account. Hosting is stopped.
Open the Control Panel to finish the booth checks now or resume later from the Start menu.

Desktop shortcut: $($shortcuts[0].path)
Start menu: $($shortcuts[1].path)
"@
        if (Confirm-SetupStep 'Shortcuts verified' $summary 'Finish and open Control Panel' 'Finish later' -ShowGuide) {
            Start-Process -FilePath $launcher -WindowStyle Hidden
        }
        return
    }

    if (-not (Is-Administrator) -or -not (Test-ProcessIdentity @{ id = $OperatorPid; started = $Started })) {
        throw 'Setup could not verify the AV process that requested elevation.'
    }
    $owner = Get-CimInstance Win32_Process -Filter "ProcessId=$OperatorPid" | Invoke-CimMethod -MethodName GetOwnerSid
    if ($owner.Sid -cne $OperatorSid -or $owner.ReturnValue -ne 0) { throw 'The requesting Windows sign-in changed.' }
    $setupMutex = [Threading.Mutex]::new($false, 'Global\GpbbHarmoniWindowsSetup')
    try { $ownsSetup = $setupMutex.WaitOne(0) }
    catch [Threading.AbandonedMutexException] { $ownsSetup = $true }
    if (-not $ownsSetup) { throw 'Another Harmoni setup is already running.' }
    Assert-Stopped

    if ($InstallAction -eq 'Enroll') {
        if ($EnrollmentPipe -notmatch '^[a-f0-9]{32}$') { throw 'The connector enrollment request is invalid.' }
        $client = [IO.Pipes.NamedPipeClientStream]::new('.', "GpbbHarmoniEnroll-$EnrollmentPipe", 'In')
        try {
            $client.Connect(12000)
            $token = ([IO.StreamReader]::new($client)).ReadLine()
            if ($token -notmatch '^[A-Za-z0-9_+/=-]{30,4096}$') { throw 'The connector token format is invalid.' }
            $connector = Join-Path $MachineRoot 'connector'
            if (-not (Test-Path -LiteralPath $connector)) { throw 'Repair Harmoni before replacing its connector token.' }
            $pending = Join-Path $connector 'token.pending'
            $target = Join-Path $connector 'token.txt'
            [IO.File]::WriteAllText($pending, $token, [Text.UTF8Encoding]::new($false))
            if (Test-Path -LiteralPath $target) { [IO.File]::Replace($pending, $target, [NullString]::Value) }
            else { [IO.File]::Move($pending, $target) }
        } finally { $client.Dispose() }
        Write-EnrollmentStatus
        exit 0
    }

    if ($InstallAction -eq 'Uninstall') {
        foreach ($name in $dedicated) {
            if (Get-Service -Name $name -ErrorAction SilentlyContinue) {
                Invoke-Checked (Join-Path $program "services/$name.exe") @('uninstall')
            }
        }
        Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
        if (Test-Path -LiteralPath $program) { Remove-Item -LiteralPath $program -Recurse -Force }
        exit 0
    }

    Set-SetupStep 'Checking setup files and installation permissions...'
    $repairReference = Join-Path $MachineRoot 'repair-source.json'
    $installedSetup = $package -ieq $program
    if ($installedSetup) {
        if ($InstallAction -ne 'Repair') { throw 'Run the verified setup executable to install Harmoni.' }
        $source = Read-JsonFile $repairReference
        $restoreMessage = 'The repair package is unavailable or has changed. Run the verified installer for this version with -InstallAction Repair.'
        if ($source.archive_sha256) {
            $cached = Get-RepairArchivePath $source.archive_sha256
            if (-not [IO.File]::Exists($cached) -or (Get-FileHash -LiteralPath $cached).Hash -ine $source.archive_sha256) {
                throw $restoreMessage
            }
            Add-Type -AssemblyName System.IO.Compression.FileSystem
            $repairStage = Join-Path $MachineRoot ('repair-' + [Guid]::NewGuid().ToString('N'))
            [IO.Compression.ZipFile]::ExtractToDirectory($cached, $repairStage)
            $package = $repairStage
        } else {
            if (-not $source.path) { throw $restoreMessage }
            $manifest = Join-Path $source.path 'checksums.json'
            if (-not [IO.File]::Exists($manifest) -or (Get-FileHash -LiteralPath $manifest).Hash -ine $source.sha256) {
                throw $restoreMessage
            }
            $package = [IO.Path]::GetFullPath($source.path)
        }
    }
    Confirm-Package
    Set-FolderAccess $MachineRoot @("*$OperatorSid`:(OI)(CI)RX", '*S-1-5-19:(OI)(CI)RX')
    Set-FolderAccess $OperatorRoot @("*$OperatorSid`:(OI)(CI)M")
    Set-FolderAccess (Join-Path $MachineRoot 'connector') @('*S-1-5-19:(OI)(CI)RX')
    Set-FolderAccess (Join-Path $MachineRoot 'service-logs') @("*$OperatorSid`:(OI)(CI)RX", '*S-1-5-19:(OI)(CI)M')
    $runtime = Join-Path $MachineRoot 'nginx'
    Set-FolderAccess $runtime @("*$OperatorSid`:(OI)(CI)RX", '*S-1-5-19:(OI)(CI)RX')
    Set-FolderAccess (Join-Path $runtime 'state') @("*$OperatorSid`:(OI)(CI)RX", '*S-1-5-19:(OI)(CI)M')

    [void][IO.Directory]::CreateDirectory($program)
    foreach ($component in @('runtime', 'tools', 'nginx', 'server', 'client', 'admin', 'verifier', 'shared', 'deploy', 'help', 'audio_samples', 'licenses')) {
        Set-SetupStep "Copying Harmoni files - $component..."
        $source = Join-Path $package $component
        $destination = Join-Path $program $component
        [void][IO.Directory]::CreateDirectory($destination)
        Invoke-Checked 'robocopy.exe' @($source, $destination, '/MIR', '/NJH', '/NJS', '/R:1', '/W:1', '/NFL', '/NDL', '/NP')
    }
    Get-ChildItem -LiteralPath (Join-Path $program 'deploy/windows') -Recurse -Filter '*.ps1' | Unblock-File
    Copy-Item -LiteralPath (Join-Path $package 'release.json') -Destination (Join-Path $program 'release.json') -Force
    if (-not (Test-Path -LiteralPath $ProfilePath)) {
        Copy-Item -LiteralPath (Join-Path $program 'deploy/windows/site-profile.example.json') -Destination $ProfilePath
    }
    $profile = Read-JsonFile $ProfilePath
    if ($profile.nginx_service -cne 'GpbbHarmoniNginx' -or $profile.connector_service -cne 'GpbbHarmoniConnector') {
        throw 'The site profile does not name the dedicated services.'
    }
    Set-SetupStep 'Checking the Viewer, Admin and Verifier configuration...'
    & (Join-Path $program 'deploy/windows/nginx/Render-Config.ps1') -InstallRoot $program -RuntimeRoot $runtime -SiteProfile $ProfilePath
    $prefix = Join-Path $program 'nginx'
    $config = Join-Path $runtime 'nginx.conf'
    $nginx = Join-Path $prefix 'nginx.exe'
    $errorLog = Join-Path $runtime 'state/error.log'
    Invoke-Checked $nginx @('-p', "$prefix/", '-c', $config, '-e', $errorLog, '-t', '-q')
    $baseArgs = '-p "{0}/" -c "{1}" -e "{2}"' -f $prefix, $config, $errorLog
    $stop = '<stopexecutable>{0}</stopexecutable><stoparguments>{1}</stoparguments>' -f
        [Security.SecurityElement]::Escape($nginx), [Security.SecurityElement]::Escape("$baseArgs -s quit")
    Set-SetupStep 'Configuring the Windows services and cleanup task...'
    Install-Service 'GpbbHarmoniNginx' $nginx $baseArgs $stop
    $tokenPath = Join-Path $MachineRoot 'connector/token.txt'
    Install-Service 'GpbbHarmoniConnector' (Join-Path $program 'tools/cloudflared.exe') ('tunnel --no-autoupdate run --token-file "{0}"' -f $tokenPath)
    Install-Watchdog
    Write-EnrollmentStatus
    Set-SetupStep 'Saving the verified repair package...'
    if (-not $installedSetup) { Save-RepairSource $repairReference }
    exit 0
} catch {
    Close-SetupProgress
    if ($VerifyPackage) { [Console]::Error.WriteLine($_.Exception.Message) }
    else { Message $_.Exception.Message }
    exit 1
} finally {
    Close-SetupProgress
    if ($repairStage) { Remove-Item -LiteralPath $repairStage -Recurse -Force -ErrorAction SilentlyContinue }
    if ($ownsSetup) { $setupMutex.ReleaseMutex() }
    if ($setupMutex) { $setupMutex.Dispose() }
}
