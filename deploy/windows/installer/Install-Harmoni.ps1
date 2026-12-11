[CmdletBinding()]
param(
    [ValidateSet('Install', 'Repair', 'Uninstall', 'Enroll')][string]$InstallAction = 'Install',
    [switch]$Elevated,
    [string]$OperatorSid,
    [int]$OperatorPid,
    [string]$Started,
    [string]$EnrollmentPipe
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../launcher/Common.ps1')
Add-Type -AssemblyName System.Windows.Forms
$package = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../../..'))
$program = Join-Path $env:ProgramFiles 'GPBB Harmoni'
$installer = $MyInvocation.MyCommand.Path
$taskName = 'GPBB Harmoni orphan cleanup'
$dedicated = @('GpbbHarmoniConnector', 'GpbbHarmoniNginx')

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

try {
    if (-not $Elevated) {
        if ($InstallAction -eq 'Enroll') { throw 'Open enrollment from the Control Panel.' }
        $identity = Current-ProcessIdentity
        $desktop = [Environment]::GetFolderPath('DesktopDirectory')
        $programs = [Environment]::GetFolderPath('Programs')
        if (-not $desktop -or -not $programs) { throw 'Sign in to the AV user''s desktop before running setup.' }
        $question = "$InstallAction GPBB Harmoni for the current AV profile? Windows may ask a maintainer to authorize the change. Hosting will stay stopped."
        if ([Windows.Forms.MessageBox]::Show($question, 'GPBB Harmoni setup', 'OKCancel') -ne 'OK') { return }
        $arguments = '-NoProfile -STA -ExecutionPolicy Bypass -File "{0}" -Elevated -InstallAction {1} -OperatorSid {2} -OperatorPid {3} -Started {4}' -f
            $installer, $InstallAction, $Sid.Value, $PID, $identity.started
        $helper = Start-Process -FilePath $PowerShellPath -ArgumentList $arguments -Verb RunAs -Wait -PassThru
        if ($helper.ExitCode -ne 0) { throw 'The authorized setup did not finish. Review its error before trying again.' }
        $shortcuts = @(
            @{ path = (Join-Path $desktop 'Start Harmoni.lnk'); arguments = '-StartHosting' },
            @{ path = (Join-Path $programs 'Harmoni Control Panel.lnk'); arguments = '' }
        )
        if ($InstallAction -eq 'Uninstall') {
            foreach ($entry in $shortcuts) { Remove-Item -LiteralPath $entry.path -ErrorAction SilentlyContinue }
            Message 'Harmoni programs were removed. Recordings and preferences were retained.'
            return
        }
        $launcher = Join-Path $program 'deploy/windows/launcher/ControlPanel.ps1'
        $shell = New-Object -ComObject WScript.Shell
        foreach ($entry in $shortcuts) {
            $link = $shell.CreateShortcut($entry.path)
            $link.TargetPath = $PowerShellPath
            $link.Arguments = '-NoProfile -STA -ExecutionPolicy RemoteSigned -WindowStyle Hidden -File "{0}" {1}' -f $launcher, $entry.arguments
            $link.WorkingDirectory = $program
            $link.IconLocation = (Join-Path $program 'shared/brand/assets/harmoni.ico') + ',0'
            $link.Save()
            if (-not (Test-Path -LiteralPath $entry.path) -or -not (Test-Path -LiteralPath $launcher)) {
                throw 'Setup could not verify the program or its shortcut.'
            }
        }
        $summary = "Installed for the current AV profile. Start Harmoni is on $desktop. The local Viewer, Admin and Verifier routes are listed in the setup guide. Use Maintenance to save access, test the recording directory and select the input. Hosting is stopped."
        if ([Windows.Forms.MessageBox]::Show($summary, 'Finish and open Control Panel', 'OKCancel') -eq 'OK') {
            Start-Process -FilePath $PowerShellPath -WindowStyle Hidden -ArgumentList ('-NoProfile -STA -ExecutionPolicy RemoteSigned -File "{0}"' -f $launcher)
        }
        return
    }

    if (-not (Is-Administrator) -or -not (Test-ProcessIdentity @{ id = $OperatorPid; started = $Started })) {
        throw 'Setup could not verify the AV process that requested elevation.'
    }
    $owner = Get-CimInstance Win32_Process -Filter "ProcessId=$OperatorPid" | Invoke-CimMethod -MethodName GetOwnerSid
    if ($owner.Sid -cne $OperatorSid -or $owner.ReturnValue -ne 0) { throw 'The requesting Windows sign-in changed.' }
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
            if (Test-Path -LiteralPath $target) { [IO.File]::Replace($pending, $target, $null) }
            else { [IO.File]::Move($pending, $target) }
        } finally { $client.Dispose() }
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

    $repairReference = Join-Path $MachineRoot 'repair-source.json'
    if ($package -ieq $program) {
        if ($InstallAction -ne 'Repair') { throw 'Run Install Harmoni from the verified release package.' }
        $source = Read-JsonFile $repairReference
        if (-not $source -or -not (Test-Path -LiteralPath (Join-Path $source.path 'checksums.json'))) {
            throw 'The original package is unavailable. Extract the verified release and start repair from that copy.'
        }
        $manifest = Join-Path $source.path 'checksums.json'
        if ((Get-FileHash -LiteralPath $manifest).Hash -ine $source.sha256) {
            throw 'The original package changed. Extract a verified release and start repair from that copy.'
        }
        $package = [IO.Path]::GetFullPath($source.path)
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
    & (Join-Path $program 'deploy/windows/nginx/Render-Config.ps1') -InstallRoot $program -RuntimeRoot $runtime -SiteProfile $ProfilePath
    $prefix = Join-Path $program 'nginx'
    $config = Join-Path $runtime 'nginx.conf'
    $nginx = Join-Path $prefix 'nginx.exe'
    $errorLog = Join-Path $runtime 'state/error.log'
    Invoke-Checked $nginx @('-p', "$prefix/", '-c', $config, '-e', $errorLog, '-t', '-q')
    $baseArgs = '-p "{0}/" -c "{1}" -e "{2}"' -f $prefix, $config, $errorLog
    $stop = '<stopexecutable>{0}</stopexecutable><stoparguments>{1}</stoparguments>' -f
        [Security.SecurityElement]::Escape($nginx), [Security.SecurityElement]::Escape("$baseArgs -s quit")
    Install-Service 'GpbbHarmoniNginx' $nginx $baseArgs $stop
    $tokenPath = Join-Path $MachineRoot 'connector/token.txt'
    Install-Service 'GpbbHarmoniConnector' (Join-Path $program 'tools/cloudflared.exe') ('tunnel --no-autoupdate run --token-file "{0}"' -f $tokenPath)
    Install-Watchdog
    Write-JsonFile $repairReference @{
        path = $package
        sha256 = (Get-FileHash -LiteralPath (Join-Path $package 'checksums.json')).Hash
    }
    exit 0
} catch {
    Message $_.Exception.Message
    exit 1
}
