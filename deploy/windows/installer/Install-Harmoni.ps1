[CmdletBinding()]
param(
    [ValidateSet('Install', 'Repair', 'Uninstall', 'Enroll', 'Update', 'RestorePanel')][string]$InstallAction = 'Install',
    [string]$UpdateId,
    [string]$UpdateHash,
    [int]$PanelPid,
    [switch]$PanelOnly,
    [switch]$Elevated,
    [string]$OperatorSid,
    [int]$OperatorPid,
    [string]$Started,
    [string]$EnrollmentPipe,
    [string]$WizardPipe,
    [string]$Destination,
    [switch]$Bundled,
    [switch]$VerifyPackage
)
$ErrorActionPreference = 'Stop'
if ($PanelOnly -and $InstallAction -ne 'Update') {
    throw 'Only a Control Panel update can run while Harmoni is hosting.'
}
$restorePanel = $InstallAction -eq 'RestorePanel'
$updateMode = $InstallAction -eq 'Update' -or $restorePanel
if ($restorePanel) {
    if ($UpdateId -cnotmatch '\A[a-f0-9]{32}\z' -or $Bundled -or $WizardPipe -or $VerifyPackage) {
        throw 'Reopen the installed Control Panel to restore the interrupted update.'
    }
    $PanelOnly = $true
}
if ($InstallAction -eq 'Update' -and ($UpdateId -cnotmatch '\A[a-f0-9]{32}\z' -or
    $UpdateHash -cnotmatch '\A[a-f0-9]{64}\z' -or $UpdateId -cne $UpdateHash.Substring(0,32) -or $Bundled -or $WizardPipe -or $VerifyPackage)) {
    throw 'Start component updates from the installed Control Panel.'
}
if ($PSBoundParameters.ContainsKey('WizardPipe') -and
    ($WizardPipe -cnotmatch '\A[0-9a-f]{32}\z' -or -not $Bundled -or $VerifyPackage -or $InstallAction -eq 'Enroll')) {
    throw 'Invalid setup wizard request.'
}
$wizardClient = $null
$wizardWriter = $null
$package = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../../..'))
$locationKey = 'HKEY_LOCAL_MACHINE\SOFTWARE\GPBB Harmoni'
$defaultProgram = Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'GPBB Harmoni'
$components = @('runtime', 'tools', 'nginx', 'server', 'client', 'admin', 'verifier', 'shared', 'deploy', 'help', 'audio_samples', 'licenses')
$installer = $MyInvocation.MyCommand.Path
$taskName = 'GPBB Harmoni orphan cleanup'
$dedicated = @('GpbbHarmoniConnector', 'GpbbHarmoniNginx')
$repairStage = $null
$setupMutex = $null
$ownsSetup = $false
$restartPanel = $false

# Each worker has its own one-way connection to the native setup dialog.
# Only short status messages go over this channel, never input or commands.
function Write-WizardLine([string]$Line) {
    $wizardWriter.WriteLine(($Line -replace '[\x00-\x1f\x7f-\x9f\u2028\u2029]+', ' '))
}

# Standalone setup and Control Panel repairs still provide their own UI.
$progressState = [hashtable]::Synchronized(@{ step = ''; finished = $false; shown = $false; icon = $null })
$progressShell = $null
function Get-SetupWindowLayout([double]$Scale, [int]$Width, [int]$Height) {
    # Leave room for the title bar, frame and taskbar. Keep controls at the
    # system scale even when the monitor has little usable space.
    $availableWidth = [Math]::Max(1, $Width - [int](40 * $Scale))
    $availableHeight = [Math]::Max(1, $Height - [int](64 * $Scale))
    $narrow = $availableWidth -lt 470 * $Scale
    $compact = $narrow -or $availableHeight -lt 298 * $Scale
    $padding = if ($compact) { [int](10 * $Scale) } else { [int](20 * $Scale) }
    $buttonHeight = if ($compact) { [int](36 * $Scale) } else { [int](43 * $Scale) }
    $gap = [int](8 * $Scale)
    if ($availableHeight -lt 200 * $Scale) {
        $padding = [int](6 * $Scale)
        $gap = [int](4 * $Scale)
        $buttonHeight = [int](32 * $Scale)
    }
    $contentWidth = [Math]::Min($availableWidth, [int](590 * $Scale)) - 2 * $padding
    $primaryWidth = if ($narrow) { $contentWidth } else { [int](($contentWidth - $gap) * 0.62) }
    $secondaryLeft = if ($narrow) { 0 } else { $primaryWidth + $gap }
    $secondaryTop = if ($narrow) { $buttonHeight + $gap } else { 0 }
    return @{
        scale = $Scale; padding = $padding; gap = $gap
        progressWidth = [Math]::Min($availableWidth, [int](490 * $Scale))
        progressHeight = [Math]::Min($availableHeight, [int](130 * $Scale))
        width = $contentWidth + 2 * $padding
        height = [Math]::Min($availableHeight, [int](298 * $Scale))
        primaryWidth = $primaryWidth; buttonHeight = $buttonHeight
        secondaryLeft = $secondaryLeft; secondaryTop = $secondaryTop
        secondaryWidth = $contentWidth - $secondaryLeft
    }
}
function Initialize-SetupWindows {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    if ($InstallAction -eq 'Enroll') { return }
    try {
        Add-Type -Namespace Harmoni -Name SetupWindow -MemberDefinition @'
            [System.Runtime.InteropServices.DllImport("shell32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode, ExactSpelling = true)]
            public static extern int SetCurrentProcessExplicitAppUserModelID(string appID);
            [System.Runtime.InteropServices.DllImport("user32.dll")]
            public static extern System.IntPtr SetThreadDpiAwarenessContext(System.IntPtr context);
            [System.Runtime.InteropServices.DllImport("user32.dll")]
            public static extern uint GetDpiForSystem();
'@
        [void][Harmoni.SetupWindow]::SetCurrentProcessExplicitAppUserModelID('GPBB.Harmoni.Setup')
        [void][Harmoni.SetupWindow]::SetThreadDpiAwarenessContext([IntPtr](-2))
        $scale = [double][Harmoni.SetupWindow]::GetDpiForSystem() / 96
    } catch {
        $screen = [Drawing.Graphics]::FromHwnd([IntPtr]::Zero)
        try { $scale = [double]$screen.DpiX / 96 }
        finally { $screen.Dispose() }
    }
    [Windows.Forms.Application]::EnableVisualStyles()
    $area = [Windows.Forms.Screen]::FromPoint([Windows.Forms.Cursor]::Position).WorkingArea
    $progressState.layout = Get-SetupWindowLayout $scale $area.Width $area.Height
    try {
        $iconPath = Join-Path $package 'shared/brand/assets/harmoni.ico'
        if (Test-Path -LiteralPath $iconPath) { $progressState.icon = [Drawing.Icon]::new($iconPath) }
    } catch { Write-Verbose 'Windows could not load the setup icon.' }
}
function Set-SetupStep([string]$Step) {
    $progressState.step = $Step
    if ($WizardPipe) {
        Write-WizardLine "STEP $Step"
        return
    }
    if ($script:progressShell) {
        if ($progressHandle.IsCompleted) { throw 'The setup progress window closed unexpectedly.' }
        return
    }
    $progressState.shown = $false
    $progressState.finished = $false
    $script:progressShell = [PowerShell]::Create()
    $script:progressRunspace = [RunspaceFactory]::CreateRunspace()
    $progressRunspace.ApartmentState = 'STA'
    $progressRunspace.Open()
    $progressShell.Runspace = $progressRunspace
    [void]$progressShell.AddScript({
        param($state)
        $ErrorActionPreference = 'Stop'
        Add-Type -AssemblyName System.Windows.Forms
        Add-Type -AssemblyName System.Drawing
        try { [void][Harmoni.SetupWindow]::SetThreadDpiAwarenessContext([IntPtr](-2)) }
        catch { Write-Verbose 'Using the default Windows display scale.' }
        $layout = $state.layout
        $window = [Windows.Forms.Form]::new()
        $window.Text = 'GPBB Harmoni Setup'
        if ($state.icon) { $window.Icon = $state.icon }
        $window.AutoScaleMode = 'None'
        $window.Font = [Drawing.Font]::new('Segoe UI', [single](14 * $layout.scale), [Drawing.GraphicsUnit]::Pixel)
        $window.Padding = [Windows.Forms.Padding]::new($layout.padding)
        $window.ClientSize = [Drawing.Size]::new($layout.progressWidth, $layout.progressHeight)
        $window.StartPosition = 'CenterScreen'
        $window.ControlBox = $false
        $window.FormBorderStyle = 'FixedDialog'
        $window.Add_Shown({
            $window.Activate()
            $state.shown = $true
        })
        $window.Add_FormClosing({
            param($sender, $eventArgs)
            if (-not $state.finished -and $eventArgs.CloseReason -eq 'UserClosing') { $eventArgs.Cancel = $true }
        })
        $status = [Windows.Forms.Panel]::new()
        $status.Dock = 'Fill'
        $status.AutoScroll = $true
        $window.Controls.Add($status)
        $label = [Windows.Forms.Label]::new()
        $label.AutoSize = $true
        $label.UseMnemonic = $false
        $label.MaximumSize = [Drawing.Size]::new(($layout.progressWidth - 2 * $layout.padding - [Windows.Forms.SystemInformation]::VerticalScrollBarWidth), 0)
        $label.Text = $state.step
        $status.Controls.Add($label)
        $bar = [Windows.Forms.ProgressBar]::new()
        $bar.Style = 'Marquee'
        $bar.Dock = 'Bottom'
        $bar.Height = [int](20 * $layout.scale)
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
    # Do not start work silently if WinForms failed to open.
    while (-not $progressState.shown) {
        if ($progressHandle.AsyncWaitHandle.WaitOne(40)) {
            Close-SetupProgress
            throw 'Windows could not open the setup progress window.'
        }
    }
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
    $layout = $progressState.layout
    $dialog = [Windows.Forms.Form]::new()
    try {
        $dialog.Text = $Title
        if ($progressState.icon) { $dialog.Icon = $progressState.icon }
        $dialog.StartPosition = 'CenterScreen'
        $dialog.Add_Shown({ $dialog.Activate() })
        $dialog.AutoScaleMode = 'None'
        $dialog.Font = [Drawing.Font]::new('Segoe UI', [single](15 * $layout.scale), [Drawing.GraphicsUnit]::Pixel)
        $dialog.Padding = [Windows.Forms.Padding]::new($layout.padding)
        $dialog.ClientSize = [Drawing.Size]::new($layout.width, $layout.height)
        $message = [Windows.Forms.TextBox]::new()
        $message.Multiline = $true
        $message.ReadOnly = $true
        $message.ScrollBars = 'Vertical'
        $message.BorderStyle = 'None'
        $message.Text = $Text
        $message.Dock = 'Fill'
        $message.AccessibleName = $Title
        $message.TabStop = $true
        $dialog.Controls.Add($message)
        if ($ShowGuide) {
            $guide = [Windows.Forms.LinkLabel]::new()
            $guide.Text = 'Open Windows setup guide'
            $guide.Dock = 'Bottom'
            $guide.Height = [int](30 * $layout.scale)
            $guide.TextAlign = 'MiddleLeft'
            $guide.Add_LinkClicked({ Start-Process -FilePath (Join-Path $program 'help/windows-setup.html') })
            $dialog.Controls.Add($guide)
        }
        $buttons = [Windows.Forms.Panel]::new()
        $buttons.Dock = 'Bottom'
        $buttons.Height = $layout.gap + $layout.buttonHeight + $layout.secondaryTop
        $dialog.Controls.Add($buttons)
        $accept = [Windows.Forms.Button]::new()
        $accept.Text = $Action
        $accept.SetBounds(0, $layout.gap, $layout.primaryWidth, $layout.buttonHeight)
        $accept.DialogResult = 'OK'
        $buttons.Controls.Add($accept)
        $back = [Windows.Forms.Button]::new()
        $back.Text = $Cancel
        $back.SetBounds($layout.secondaryLeft, ($layout.gap + $layout.secondaryTop), $layout.secondaryWidth, $layout.buttonHeight)
        $back.DialogResult = 'Cancel'
        $buttons.Controls.Add($back)
        $dialog.CancelButton = $back
        $dialog.MinimizeBox = $false
        $dialog.MaximizeBox = $false
        $dialog.FormBorderStyle = 'FixedDialog'
        $dialog.ActiveControl = if ($InstallAction -eq 'Uninstall') { $back } else { $accept }
        return $dialog.ShowDialog() -eq 'OK'
    } finally { $dialog.Dispose() }
}

function Invoke-AuthorizedSetup([string]$Arguments) {
    $helper = $null
    try {
        Set-SetupStep 'Waiting for Windows administrator approval...'
        if ($WizardPipe) {
            try {
                $helper = Start-Process -FilePath $PowerShellPath -ArgumentList $Arguments -Verb RunAs -WindowStyle Hidden -Wait -PassThru
            } catch {
                throw 'Windows could not start the administrator step. Retry setup and approve the Windows prompt.'
            }
            # The elevated worker reports the specific failure on the admin pipe.
            if ($helper.ExitCode -ne 0) { exit 1 }
            return
        }
        # Hide only the console. Keep our dialog up until the administrator's
        # progress or error window is visible, including during UAC startup.
        $helper = Start-Process -FilePath $PowerShellPath -ArgumentList $Arguments -Verb RunAs -WindowStyle Hidden -PassThru
        # Windows PowerShell 5.1 can lose ExitCode after a polling wait unless
        # the process handle is retained before the helper exits.
        [void]$helper.Handle
        Set-SetupStep 'Starting the authorized setup...'
        while (-not $helper.WaitForExit(100)) {
            $helper.Refresh()
            if ($helper.MainWindowHandle -ne [IntPtr]::Zero) {
                Close-SetupProgress
                $helper.WaitForExit()
                break
            }
        }
        if ($helper.ExitCode -ne 0) {
            throw "The authorized step did not finish (exit code $($helper.ExitCode)). Check the reported problem, then retry."
        }
    } finally {
        if ($helper) {
            # Even a failed progress dialog must not release the panel lock
            # or restart the panel while an authorized worker is still writing.
            try { if ($PanelOnly) { $helper.WaitForExit() } }
            finally { $helper.Dispose() }
        }
        Close-SetupProgress
    }
}

function Set-VerifiedShortcut($Shell, $Entry, [string]$Launcher) {
    $link = $Shell.CreateShortcut($Entry.path)
    $link.TargetPath = $Launcher
    # Overwrite, rather than inherit, the options on an existing desktop link.
    $link.Arguments = ''
    $link.WorkingDirectory = $program
    $link.IconLocation = (Join-Path $program 'shared/brand/assets/harmoni.ico') + ',0'
    $link.Save()
    $readback = $Shell.CreateShortcut($Entry.path)
    if (-not (Test-Path -LiteralPath $Entry.path -PathType Leaf) -or
        -not (Test-Path -LiteralPath $Launcher -PathType Leaf) -or
        $readback.TargetPath -ine $Launcher -or [string]$readback.Arguments -cne '') {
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
function Resolve-ProgramFolder([string]$Path) {
    $Path = $Path.Trim().Replace('/', '\').TrimEnd('\')
    if ($Path -notmatch '\A[A-Za-z]:\\[^<>:"|?*$%;\x00-\x1f]+\z' -or
        $Path -match '\\(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(\.|\\|$)|[ .](\\|$)' -or
        [IO.Path]::GetFullPath($Path) -ine $Path) {
        throw 'Choose a dedicated folder on a local drive, for example D:\GPBB Harmoni.'
    }
    $drive = [IO.DriveInfo]::new($Path.Substring(0, 3))
    if ($drive.DriveType -ne 'Fixed' -or -not $drive.IsReady -or $drive.DriveFormat -notin 'NTFS', 'ReFS') {
        throw 'Choose a fixed local NTFS or ReFS drive for the Harmoni services.'
    }
    foreach ($reserved in @($MachineRoot, [Environment]::SystemDirectory, $package)) {
        if ($Path.StartsWith($reserved + '\', [StringComparison]::OrdinalIgnoreCase) -or
            ($Path -ieq $reserved -and $reserved -ine $package)) { throw 'Choose a separate folder for the Harmoni programs.' }
    }
    return $Path
}

function Get-ProgramLocation([switch]$RegisteredOnly) {
    $saved = [Microsoft.Win32.Registry]::GetValue($locationKey, 'InstallLocation', $null)
    if (-not $saved -and $RegisteredOnly) { return $null }
    if (-not $saved) { return $defaultProgram }
    return Resolve-ProgramFolder $saved
}

# The service wrappers and SYSTEM cleanup task need a protected path all the
# way to the volume root. A drive can allow creating siblings, but must not
# allow deleting the protected child or changing the volume's permissions.
function Assert-ProgramAccess($Item, [switch]$DriveRoot, [switch]$Ancestor) {
    if ($Item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Choose a folder without links or junctions.' }
    $trusted = @('S-1-5-18', 'S-1-5-32-544', 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464')
    $sid = [Security.Principal.SecurityIdentifier]
    $acl = if ($PSVersionTable.PSEdition -eq 'Desktop') { $Item.GetAccessControl() }
           else { [IO.FileSystemAclExtensions]::GetAccessControl($Item) }
    $problem = "The folder $($Item.FullName) is not protected from changes by other users. Choose a new folder directly on a local drive or under Program Files."
    if ($acl.GetOwner($sid).Value -notin $trusted -or
        -not [Security.AccessControl.RawSecurityDescriptor]::new($acl.GetSecurityDescriptorBinaryForm(), 0).DiscretionaryAcl) {
        throw $problem
    }
    $unsafe = 0x100c0040 # GENERIC_ALL, WRITE_OWNER, WRITE_DAC, FILE_DELETE_CHILD
    if (-not $DriveRoot) { $unsafe = $unsafe -bor 0x40010116 } # GENERIC_WRITE, DELETE, Write
    foreach ($rule in $acl.GetAccessRules($true, $true, $sid)) {
        if ($rule.AccessControlType -ne 'Allow' -or $rule.IdentityReference.Value -in $trusted) { continue }
        if ($rule.PropagationFlags -band [Security.AccessControl.PropagationFlags]::InheritOnly) {
            # At and below the destination, also protect future inherited files.
            if ($DriveRoot -or $Ancestor -or $rule.IdentityReference.Value -eq 'S-1-3-0') { continue }
        }
        if ($rule.FileSystemRights -band $unsafe) { throw $problem }
    }
}

function Get-RepairFileHashes([string]$Path) {
    # A partial removal may leave program files but no inventory. Only the
    # registered destination can use the prior, checksum-verified repair cache.
    if ($Path -ine (Get-ProgramLocation -RegisteredOnly)) { return @{} }
    try {
        $source = Read-JsonFile (Join-Path $MachineRoot 'repair-source.json')
        if (-not $source.archive_sha256) { return @{} }
        $archive = Get-RepairArchivePath $source.archive_sha256
        if (-not [IO.File]::Exists($archive) -or (Get-FileHash -LiteralPath $archive).Hash -ine $source.archive_sha256) {
            return @{}
        }
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $zip = [IO.Compression.ZipFile]::OpenRead($archive)
        try {
            $reader = [IO.StreamReader]::new($zip.GetEntry('checksums.json').Open())
            try { $manifest = $reader.ReadToEnd() | ConvertFrom-Json }
            finally { $reader.Dispose() }
        } finally { $zip.Dispose() }
        $hashes = @{}
        foreach ($entry in $manifest.files) {
            if ($entry.path.Split('/')[0] -in $components -and $entry.sha256 -match '^[a-f0-9]{64}$') {
                $hashes[[IO.Path]::Combine($Path, $entry.path.Replace('/', [IO.Path]::DirectorySeparatorChar))] = $entry.sha256
            }
        }
        return $hashes
    } catch { return @{} }
}

function Assert-ProgramTree([IO.DirectoryInfo]$Directory, [switch]$RequireEmpty, $RepairFiles) {
    foreach ($child in $Directory.EnumerateFileSystemInfos()) {
        Assert-ProgramAccess $child
        if ($child -is [IO.DirectoryInfo]) {
            Assert-ProgramTree $child -RequireEmpty:$RequireEmpty -RepairFiles $RepairFiles
        } elseif ($RequireEmpty) {
            if (-not $RepairFiles -or -not $RepairFiles.ContainsKey($child.FullName) -or
                (Get-FileHash -LiteralPath $child.FullName).Hash -ine $RepairFiles[$child.FullName]) {
                throw 'That folder contains other files. Choose an empty folder or the existing Harmoni installation.'
            }
        }
    }
}

function Test-ProgramInstallation([string]$Path) {
    return [IO.File]::Exists([IO.Path]::Combine($Path, 'harmoni-install.json'))
}

function Initialize-ProgramFolder([string]$Path, [switch]$Create) {
    $part = $Path.Substring(0, 3)
    Assert-ProgramAccess ([IO.DirectoryInfo]::new($part)) -DriveRoot
    foreach ($segment in $Path.Substring(3).Split('\')) {
        $part = [IO.Path]::Combine($part, $segment)
        $directory = [IO.DirectoryInfo]::new($part)
        if (-not $directory.Exists) {
            if ([IO.File]::Exists($part)) { throw 'A file already uses that path. Choose a different folder.' }
            if (-not $Create) { return }
            # Apply the private DACL at creation, before files can be planted.
            $acl = [Security.AccessControl.DirectorySecurity]::new()
            $acl.SetSecurityDescriptorSddlForm('O:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;0x1200a9;;;BU)(A;OICI;0x1200a9;;;LS)')
            if ($PSVersionTable.PSEdition -eq 'Desktop') { $directory.Create($acl) }
            else { [IO.FileSystemAclExtensions]::Create($directory, $acl) }
            $directory.Refresh()
        }
        Assert-ProgramAccess $directory -Ancestor:($part -ine $Path)
    }
    $marker = [IO.Path]::Combine($Path, 'harmoni-install.json')
    $requireEmpty = -not (Test-ProgramInstallation $Path)
    $repairFiles = $null
    if ($requireEmpty -and $Create -and $Path -ieq $registeredProgram -and $InstallAction -in @('Install','Repair')) {
        $repairFiles = Get-RepairFileHashes $Path
    }
    Assert-ProgramTree $directory -RequireEmpty:$requireEmpty -RepairFiles $repairFiles
    if ([IO.File]::Exists($marker) -and (Read-JsonFile $marker).install_location -ine $Path) {
        throw 'This folder belongs to a different Harmoni installation.'
    }
}

function Get-ExistingService([string]$Name, [switch]$AllowRunning) {
    $service = Get-CimInstance Win32_Service -Filter "Name='$Name'" -ErrorAction Stop
    if (-not $service) { return }
    $allowed = foreach ($location in @($registeredProgram, $previousProgram)) {
        if ($location) {
            $expected = Join-Path $location "services/$Name.exe"
            $expected
            '"{0}"' -f $expected
        }
    }
    if ($service.PathName -notin $allowed) {
        throw "A service named $Name belongs to a different installation. It was left untouched."
    }
    if (-not $AllowRunning -and $service.State -ne 'Stopped') { throw "Stop Harmoni before changing its installation. $Name is $($service.State)." }
    return $service
}
function Assert-Stopped {
    foreach ($name in $dedicated) { [void](Get-ExistingService $name) }
    $journal = Read-JsonFile $JournalPath
    if ($journal -and (Test-ProcessIdentity $journal.backend)) { throw 'Close the active Harmoni capture before continuing.' }
    # A stopped sync can outlive its controller. It still uses the installed
    # Python runtime, even when the capture and controller locks are free.
    if ($InstallAction -eq 'Enroll') { return }
    $syncRunning = $false
    try {
        $operation = Read-JsonFile (Join-Path $OperatorRoot 'archive-operation.json')
        if ($operation.id -is [string] -and $operation.id -cmatch '\A[a-f0-9]{32}\z') {
            $syncRunning = Test-ProcessIdentity $operation.identity
        }
    } catch { } # Unreadable optional history cannot establish a live process.
    if ($syncRunning) { throw 'Wait for archive sync to finish before changing the installation.' }
}
function Assert-TunnelAvailability($Listeners = [Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners()) {
    Set-SetupStep 'Checking local tunnel connections...'
    $busy = @($Listeners.Port | Where-Object { $_ -in @(80,8080,8090) } | Sort-Object -Unique)
    if ($busy.Count) {
        throw "Another application is using a required localhost port ($($busy -join ', ')). Close that application and retry setup."
    }
}

function Invoke-Checked([string]$Command, [string[]]$Arguments) {
    & $Command @Arguments | Out-Null
    if (($Command -eq 'robocopy.exe' -and $LASTEXITCODE -ge 8) -or ($Command -ne 'robocopy.exe' -and $LASTEXITCODE -ne 0)) {
        throw "Windows setup failed while running $([IO.Path]::GetFileName($Command)) (exit code $LASTEXITCODE)."
    }
}
function Set-FolderAccess([string]$Path, [string[]]$Extra) {
    [void][IO.Directory]::CreateDirectory($Path)
    $permissions = @($Path, '/inheritance:r', '/grant:r', '*S-1-5-18:(OI)(CI)F', '*S-1-5-32-544:(OI)(CI)F') + $Extra
    Invoke-Checked 'icacls.exe' $permissions
}
function Initialize-WebFolder($Release) {
    if (-not $Release.host_hash) { return }
    if ($Release.host_hash -cnotmatch '\A[a-f0-9]{64}\z' -or $Release.revision -cnotmatch '\A[a-f0-9]{40}\z' -or
        $Release.version -cnotmatch '\A[A-Za-z0-9._-]{1,48}\z') { throw 'Invalid Windows website release identity.' }
    # ProgramData's protected parent is read-only for the AV account. Give
    # it create rights on this directory and Modify only on the children.
    # Do not traverse or reset user-writable descendants during a repair.
    $parent = [IO.Directory]::CreateDirectory((Join-Path $MachineRoot 'web'))
    if ($parent.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Unexpected link in the Windows website folder.' }
    $folder = [IO.DirectoryInfo]::new((Join-Path $parent.FullName "$($Release.version)-$($Release.revision)"))
    $acl = [Security.AccessControl.DirectorySecurity]::new()
    $acl.SetSecurityDescriptorSddlForm("O:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;0x1200a9;;;LS)(A;;0x1200af;;;$OperatorSid)(A;OICIIO;0x1301bf;;;$OperatorSid)")
    if (-not $folder.Exists) {
        if ($PSVersionTable.PSEdition -eq 'Desktop') { $folder.Create($acl) }
        else { [IO.FileSystemAclExtensions]::Create($folder, $acl) }
    } else {
        if ($folder.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Unexpected link in the Windows website folder.' }
        $stored = if ($PSVersionTable.PSEdition -eq 'Desktop') { $folder.GetAccessControl() }
                  else { [IO.FileSystemAclExtensions]::GetAccessControl($folder) }
        $sidType = [Security.Principal.SecurityIdentifier]
        if (-not $stored.AreAccessRulesProtected -or
            $stored.GetOwner($sidType).Value -notin @('S-1-5-18', 'S-1-5-32-544') -or
            $OperatorSid -notin $stored.GetAccessRules($true, $false, $sidType).IdentityReference.Value) {
            throw 'The Windows website folder has different permissions. Use the original AV account or ask a maintainer to check its access.'
        }
    }
    return $folder.FullName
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
    # Recheck after the package copy, immediately before replacing the wrapper.
    $existing = Get-ExistingService $Name
    if ($existing) { Set-SetupStep "Updating the existing $Name service..." }
    else { Set-SetupStep "Installing the $Name service..." }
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
  <serviceaccount><domain>NT AUTHORITY</domain><user>LocalService</user></serviceaccount>
  <startmode>Manual</startmode>
  <stoptimeout>20 sec</stoptimeout>
  <logpath>$logs</logpath>
  <log mode="roll-by-size"><sizeThreshold>4096</sizeThreshold><keepFiles>2</keepFiles></log>
</service>
"@
    [IO.File]::WriteAllText((Join-Path $directory "$Name.xml"), $config, [Text.UTF8Encoding]::new($false))
    # Repair and updates keep the service registration and restore its limited account.
    if ($existing) {
        $image = '"{0}"' -f (Join-Path $directory "$Name.exe")
        if ($existing.PathName -ine $image) {
            # Pass a literal quoted path through CIM, without sc.exe command-line escaping.
            $change = Invoke-CimMethod -InputObject $existing -MethodName Change -Arguments @{ PathName = $image }
            if ($change.ReturnValue -ne 0 -or (Get-ExistingService $Name).PathName -ine $image) {
                throw "Windows could not update the program location for $Name. Retry setup."
            }
        }
        Invoke-Checked 'sc.exe' @('config', $Name, 'start=', 'demand', 'obj=', 'NT AUTHORITY\LocalService')
    } else {
        Invoke-Checked (Join-Path $directory "$Name.exe") @('install')
    }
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
    $checked = 0
    foreach ($entry in $index.files) {
        if (-not $VerifyPackage -and $checked % 200 -eq 0) {
            Set-SetupStep "Verifying installation file $($checked + 1) of $($index.files.Count)..."
        }
        $fullPath = [IO.Path]::GetFullPath((Join-Path $package $entry.path))
        if (-not $fullPath.StartsWith($package + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
            throw 'The release manifest contains an invalid path.'
        }
        if (-not (Test-Path -LiteralPath $fullPath -PathType Leaf) -or (Get-FileHash -LiteralPath $fullPath).Hash -ine $entry.sha256) {
            throw "Release integrity check failed for $($entry.path)."
        }
        $checked++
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

# Keep the previous registration until both wrappers have been repointed.
# This lets a retry recognize a partially completed move without accepting
# arbitrary service paths supplied by the setup user.
function Save-ProgramLocation {
    if ($program -ine $registeredProgram) {
        [Microsoft.Win32.Registry]::SetValue($locationKey, 'PreviousLocation', $registeredProgram)
        $script:previousProgram = $registeredProgram
    }
    [Microsoft.Win32.Registry]::SetValue($locationKey, 'InstallLocation', $program)
    $script:registeredProgram = $program
}
function Clear-ProgramLocation([switch]$Uninstall) {
    $key = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('SOFTWARE\GPBB Harmoni', $true)
    if ($key) {
        try {
            $key.DeleteValue('PreviousLocation', $false)
            if ($Uninstall) { $key.DeleteValue('InstallLocation', $false) }
        } finally { $key.Dispose() }
    }
}
function Save-ProgramInventory {
    $inventory = Join-Path $program 'harmoni-install.json'
    $previous = Read-JsonFile $inventory
    $new = (Read-JsonFile (Join-Path $package 'checksums.json')).files.path
    $files = @($previous.files) + @($new)
    Write-JsonFile $inventory @{
        install_location = $program
        files = @($files | Where-Object { $_ -and $_.Split('/')[0] -in $components } | Sort-Object -Unique)
    }
}

function Remove-RetiredArchiveFiles {
    # Full setup copies files in place. Only clean up the previous archive
    # installation after setup passes and before replacing its repair image.
    if ($program -ine $registeredProgram) { return }
    $inventory = Join-Path $program 'harmoni-install.json'
    $record = Read-JsonFile $inventory
    if ('server/hosted_main.py' -notin $record.files) { return }
    $hashes = Get-RepairFileHashes $program
    if (-not $hashes.Count) { return }
    $current = @{}
    foreach ($entry in (Read-JsonFile (Join-Path $package 'checksums.json')).files) { $current[$entry.path] = $true }
    $retired = @{}
    foreach ($name in $record.files) {
        if ($current[$name] -or $name -match '[\\:]|(^|/)\.\.?(/|$)') { continue }
        if ($name -notmatch '\Aserver/hosted_([a-z_]+\.py|requirements\.txt)\z' -and
            $name -notmatch '\Aruntime/site-packages/reportlab(-[0-9.]+\.dist-info)?/.+\z' -and
            $name -ne 'help/hosted-review-and-delivery.html' -and
            $name -notmatch '\A(client|admin|verifier)/dist/assets/[a-z0-9._-]+\.js\z') { continue }
        $path = [IO.Path]::Combine($program, $name.Replace('/', [IO.Path]::DirectorySeparatorChar))
        if (-not $hashes[$path] -or -not [IO.File]::Exists($path)) { continue }
        if ((Get-FileHash -LiteralPath $path).Hash -ine $hashes[$path]) { continue }
        [IO.File]::Delete($path)
        $retired[$name] = $true
    }
    $record.files = @($record.files | Where-Object { -not $retired.ContainsKey($_) })
    Write-JsonFile $inventory $record
}
function Remove-ProgramFiles {
    if (-not [IO.Directory]::Exists($program)) { return }
    $record = Read-JsonFile (Join-Path $program 'harmoni-install.json')
    if (-not $record) { return }
    $names = @($record.files | Where-Object { $_ -and $_.Split('/')[0] -in $components })
    foreach ($name in $dedicated) { $names += @("services/$name.exe", "services/$name.xml") }
    $names += @('release.json', 'harmoni-install.json')
    $directories = [Collections.Generic.HashSet[string]]::new()
    foreach ($relative in $names) {
        $path = [IO.Path]::GetFullPath([IO.Path]::Combine($program, $relative))
        if (-not $path.StartsWith($program + '\', [StringComparison]::OrdinalIgnoreCase)) {
            throw 'An installed file record is outside the program folder.'
        }
        if ([IO.File]::Exists($path)) { [IO.File]::Delete($path) }
        $parent = [IO.Path]::GetDirectoryName($path)
        while ($parent -and $directories.Add($parent) -and $parent -ine $program) {
            $parent = [IO.Path]::GetDirectoryName($parent)
        }
    }
    foreach ($dir in ($directories | Sort-Object Length -Descending)) {
        if ([IO.Directory]::Exists($dir) -and -not [IO.Directory]::GetFileSystemEntries($dir).Length) {
            [IO.Directory]::Delete($dir)
        }
    }
}

try {
    if ($WizardPipe) {
        $role = if ($Elevated) { 'admin' } else { 'user' }
        $wizardClient = [IO.Pipes.NamedPipeClientStream]::new(
            '.', "GpbbHarmoniSetup-$WizardPipe-$role", [IO.Pipes.PipeDirection]::Out,
            [IO.Pipes.PipeOptions]::None, [Security.Principal.TokenImpersonationLevel]::Identification)
        $wizardClient.Connect(12000)
        $wizardWriter = [IO.StreamWriter]::new($wizardClient, [Text.UTF8Encoding]::new($false))
        $wizardWriter.AutoFlush = $true
    } elseif (-not $VerifyPackage) {
        Initialize-SetupWindows
    }
    . (Join-Path $PSScriptRoot '../launcher/Common.ps1')
    if ($VerifyPackage) {
        Confirm-Package
        exit 0
    }
    $registeredProgram = Get-ProgramLocation
    $progressState.checkingFolder = $InstallAction -eq 'Install'
    $program = if ($Destination) { Resolve-ProgramFolder $Destination } else { $registeredProgram }
    $progressState.checkingFolder = $false
    if ($program -ine $registeredProgram -and $InstallAction -ne 'Install') {
        throw 'The installation folder changed. Reopen setup to use the current location.'
    }
    if (($InstallAction -eq 'Enroll' -or [IO.File]::Exists((Join-Path $package 'harmoni-install.json'))) -and
        $package -ine $registeredProgram) {
        throw 'Open the Control Panel from the current Harmoni installation.'
    }
    if ($updateMode -and ($package -ine $registeredProgram -or -not (Get-ProgramLocation -RegisteredOnly))) {
        throw 'Run the update from the current installation.'
    }
    if (-not $Elevated) {
        if ($InstallAction -eq 'Enroll') { throw 'Open enrollment from the Control Panel.' }
        $identity = Current-ProcessIdentity
        $desktop = [Environment]::GetFolderPath('DesktopDirectory')
        $programs = [Environment]::GetFolderPath('Programs')
        if (-not $PanelOnly -and (-not $desktop -or -not $programs)) { throw 'Sign in to the AV user''s desktop before running setup.' }
        if ($updateMode) {
            # The AV user already chose to install or restore the panel.
            if ($PanelPid -gt 0) {
                $panelProcess = Get-Process -Id $PanelPid -ErrorAction SilentlyContinue
                if ($panelProcess) {
                    try { [void]$panelProcess.WaitForExit(10000) } finally { $panelProcess.Dispose() }
                }
            }
        } elseif (-not $WizardPipe) {
            $question = "$InstallAction GPBB Harmoni for the current AV profile?"
            if ($InstallAction -ne 'Uninstall') {
                $question += "`r`n`r`nSetup will update existing Harmoni services and install any missing ones."
            }
            $question += "`r`n`r`nWindows may ask for administrator approval."
            if (-not (Confirm-SetupStep 'GPBB Harmoni Setup' $question "$InstallAction GPBB Harmoni" 'Cancel')) { return }
        }
        $arguments = '-NoProfile -STA -ExecutionPolicy Bypass -File "{0}" -Elevated -InstallAction {1} -OperatorSid {2} -OperatorPid {3} -Started {4}' -f
            $installer, $InstallAction, $Sid.Value, $PID, $identity.started
        $arguments += ' -Destination "{0}"' -f $program
        if ($InstallAction -eq 'Update') { $arguments += " -UpdateId $UpdateId -UpdateHash $UpdateHash" }
        if ($restorePanel) { $arguments += " -UpdateId $UpdateId" }
        elseif ($PanelOnly) { $arguments += ' -PanelOnly' }
        if ($Bundled) { $arguments += ' -Bundled' }
        if ($WizardPipe) { $arguments = "-NonInteractive $arguments -WizardPipe $WizardPipe" }
        $lockUpgrade = $updateMode -or $InstallAction -eq 'Install' -or [IO.File]::Exists((Join-Path $MachineRoot 'component-update.json'))
        if ($lockUpgrade) { . (Join-Path $PSScriptRoot 'Prepare-Upgrade.ps1') }
        do {
            try {
                $upgrade = $null
                try {
                    if ($lockUpgrade) {
                        $upgrade = Open-HarmoniUpgrade -InstallRoot $registeredProgram -PanelOnly:$PanelOnly
                        $restartPanel = $PanelOnly
                    }
                    Invoke-AuthorizedSetup $arguments
                } finally {
                    if ($upgrade) { Close-HarmoniUpgrade $upgrade }
                }
                break
            } catch {
                if ($WizardPipe) { throw }
                if (-not (Confirm-SetupStep 'Authorization or setup failed' $_.Exception.Message "Retry $InstallAction" 'Close setup')) { exit 1 }
            }
        } while ($true)
        if ($restorePanel) { return }
        if ($InstallAction -eq 'Update') {
            # Only the AV account may clean its download folder.
            $download = Join-Path $OperatorRoot "Updates/$UpdateId"
            try {
                if (-not ([IO.File]::GetAttributes($download) -band [IO.FileAttributes]::ReparsePoint)) {
                    foreach ($asset in [IO.Directory]::EnumerateFiles($download, 'GPBB-Harmoni-*')) {
                        [IO.File]::Delete($asset)
                    }
                    [IO.Directory]::Delete($download)
                }
            } catch { } # A file still open in Explorer does not undo a successful update.
            if ($PanelOnly) { return } # Keep the certified local checks and existing shortcuts.
        }
        $shortcuts = @(
            @{ path = (Join-Path $desktop 'Start Harmoni.lnk') },
            @{ path = (Join-Path $programs 'Harmoni Control Panel.lnk') }
        )
        if ($InstallAction -eq 'Uninstall') {
            foreach ($entry in $shortcuts) {
                Remove-Item -LiteralPath $entry.path -ErrorAction SilentlyContinue
                if ($WizardPipe -and (Test-Path -LiteralPath $entry.path)) {
                    throw "Windows could not remove $([IO.Path]::GetFileName($entry.path))."
                }
            }
            if ($WizardPipe) { Write-WizardLine 'DONE' }
            else { Message 'Harmoni programs were removed. Recordings and preferences were retained.' }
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
                    if ($WizardPipe) { throw }
                    Close-SetupProgress
                    if (-not (Confirm-SetupStep 'Check the shortcut location' $_.Exception.Message 'Retry shortcut' 'Close setup')) { exit 1 }
                }
            } while ($true)
        }
        if ($InstallAction -eq 'Update') {
            Close-SetupProgress
            $updated = Read-JsonFile (Join-Path $program 'release.json')
            if (Confirm-SetupStep 'Harmoni updated' "Harmoni $($updated.version) is ready. Open the Control Panel to check the local sites." 'Open Control Panel' 'Finish later') {
                Start-Process -FilePath $launcher -WindowStyle Hidden
            }
            return
        }
        if ($WizardPipe) {
            Write-WizardLine 'DONE'
            return
        }
        Close-SetupProgress
        if ($InstallAction -eq 'Repair') {
            $title = 'Repair complete'
            $summary = 'Open the Control Panel to check your booth.'
        } else {
            $title = 'Installation complete'
            $summary = 'Continue booth setup in the Control Panel.'
        }
        if (Confirm-SetupStep $title $summary 'Finish and open Control Panel' 'Finish later' -ShowGuide) {
            Start-Process -FilePath $launcher -WindowStyle Hidden
        }
        return
    }

    if ($InstallAction -ne 'Enroll') { Set-SetupStep 'Checking the Windows account and Harmoni services...' }
    if (-not (Is-Administrator) -or -not (Test-ProcessIdentity @{ id = $OperatorPid; started = $Started })) {
        throw 'Setup could not verify the AV process that requested elevation.'
    }
    $owner = Get-CimInstance Win32_Process -Filter "ProcessId=$OperatorPid" | Invoke-CimMethod -MethodName GetOwnerSid
    if ($owner.Sid -cne $OperatorSid -or $owner.ReturnValue -ne 0) { throw 'The requesting Windows sign-in changed.' }
    $setupMutex = [Threading.Mutex]::new($false, 'Global\GpbbHarmoniWindowsSetup')
    try { $ownsSetup = $setupMutex.WaitOne(0) }
    catch [Threading.AbandonedMutexException] { $ownsSetup = $true }
    if (-not $ownsSetup) { throw 'Another Harmoni setup is already running.' }
    if ((Get-ProgramLocation) -ine $registeredProgram) { throw 'The installation changed. Reopen setup to continue.' }
    $previousProgram = [Microsoft.Win32.Registry]::GetValue($locationKey, 'PreviousLocation', $null)
    if ($previousProgram) {
        $previousProgram = Resolve-ProgramFolder $previousProgram
        if ($program -ine $registeredProgram -or $InstallAction -in 'Uninstall', 'Enroll', 'Update', 'RestorePanel') {
            throw 'Finish the interrupted installation in its current folder before changing it.'
        }
    }
    # A missing registry value falls back to Program Files. Leftovers there
    # are not a second destination when the user selected a different folder.
    # The service path and stopped-state checks still apply independently.
    if ($program -ine $registeredProgram -and (Test-ProgramInstallation $registeredProgram)) {
        Initialize-ProgramFolder $registeredProgram
    }
    if (-not $PanelOnly) { Assert-Stopped }

    $pendingUpdate = Join-Path $MachineRoot 'component-update.json'
    if ($updateMode -or [IO.File]::Exists($pendingUpdate)) {
        . (Join-Path $PSScriptRoot '../launcher/ComponentLayout.ps1')
        . (Join-Path $PSScriptRoot 'Apply-Components.ps1')
        Initialize-ProgramFolder $registeredProgram
        if ($restorePanel) {
            Assert-ProgramAccess ([IO.DirectoryInfo]::new($MachineRoot))
            Set-SetupStep 'Restoring the previous Control Panel...'
            Undo-HarmoniChanges $registeredProgram $MachineRoot -PanelId $UpdateId
            Remove-HarmoniWorkFolder $MachineRoot $UpdateId
            exit 0
        }
        if ([IO.File]::Exists($pendingUpdate)) {
            if ($PanelOnly) { throw 'An earlier update needs recovery. Reopen the Control Panel first.' }
            Set-SetupStep 'Restoring files from the interrupted update...'
            $previousId = (Read-JsonFile $pendingUpdate).id
            Undo-HarmoniChanges $registeredProgram $MachineRoot
            Remove-HarmoniWorkFolder $MachineRoot $previousId
        }
        if ($InstallAction -eq 'Update') {
            if (-not $PanelOnly) { Assert-TunnelAvailability }
            . (Join-Path $PSScriptRoot '../launcher/Updates.ps1')
            . (Join-Path $PSScriptRoot 'Stage-Components.ps1')
            Invoke-HarmoniComponentUpgrade $program $MachineRoot $UpdateId $UpdateHash -PanelOnly:$PanelOnly
            exit 0
        }
    }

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
        Initialize-ProgramFolder $program
        foreach ($name in $dedicated) {
            if (Get-ExistingService $name) {
                Set-SetupStep "Removing the $name service..."
                Invoke-Checked (Join-Path $program "services/$name.exe") @('uninstall')
            }
        }
        Set-SetupStep 'Removing the cleanup task and program files...'
        Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
        Remove-ProgramFiles
        Clear-ProgramLocation -Uninstall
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
    Set-SetupStep 'Verifying the installation files...'
    Confirm-Package
    $progressState.checkingFolder = $InstallAction -eq 'Install'
    if ($program -ine $registeredProgram -and
        ($program.StartsWith($registeredProgram + '\', [StringComparison]::OrdinalIgnoreCase) -or
         $registeredProgram.StartsWith($program + '\', [StringComparison]::OrdinalIgnoreCase))) {
        throw 'Choose a separate folder outside the existing Harmoni installation.'
    }
    Set-SetupStep "Checking the installation folder $program"
    Initialize-ProgramFolder $program -Create
    $progressState.checkingFolder = $false
    Assert-TunnelAvailability
    Save-ProgramInventory
    Set-SetupStep 'Checking access to the Harmoni data folders...'
    Set-FolderAccess $MachineRoot @("*$OperatorSid`:(OI)(CI)RX", '*S-1-5-19:(OI)(CI)RX')
    Set-FolderAccess $OperatorRoot @("*$OperatorSid`:(OI)(CI)M")
    Set-FolderAccess (Join-Path $MachineRoot 'connector') @('*S-1-5-19:(OI)(CI)RX')
    Set-FolderAccess (Join-Path $MachineRoot 'service-logs') @("*$OperatorSid`:(OI)(CI)RX", '*S-1-5-19:(OI)(CI)M')
    $runtime = Join-Path $MachineRoot 'nginx'
    Set-FolderAccess $runtime @("*$OperatorSid`:(OI)(CI)RX", '*S-1-5-19:(OI)(CI)RX')
    Set-FolderAccess (Join-Path $runtime 'state') @("*$OperatorSid`:(OI)(CI)RX", '*S-1-5-19:(OI)(CI)M')
    $webRoot = Initialize-WebFolder (Read-JsonFile (Join-Path $package 'release.json'))

    for ($i = 0; $i -lt $components.Count; $i++) {
        $component = $components[$i]
        Set-SetupStep "Copying component $($i + 1) of $($components.Count) - $component..."
        $source = Join-Path $package $component
        $destination = Join-Path $program $component
        [void][IO.Directory]::CreateDirectory($destination)
        Invoke-Checked 'robocopy.exe' @($source, $destination, '/E', '/XJ', '/NJH', '/NJS', '/R:1', '/W:1', '/NFL', '/NDL', '/NP')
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
    & (Join-Path $program 'deploy/windows/nginx/Render-Config.ps1') -InstallRoot $program -RuntimeRoot $runtime -SiteProfile $ProfilePath -WebRoot $webRoot
    $prefix = Join-Path $program 'nginx'
    $config = Join-Path $runtime 'nginx.conf'
    $nginx = Join-Path $prefix 'nginx.exe'
    $errorLog = Join-Path $runtime 'state/error.log'
    Invoke-Checked $nginx @('-p', "$prefix/", '-c', $config, '-e', $errorLog, '-t', '-q')
    $baseArgs = '-p "{0}/" -c "{1}" -e "{2}"' -f $prefix, $config, $errorLog
    $stop = '<stopexecutable>{0}</stopexecutable><stoparguments>{1}</stoparguments>' -f
        [Security.SecurityElement]::Escape($nginx), [Security.SecurityElement]::Escape("$baseArgs -s quit")
    Save-ProgramLocation
    Install-Service 'GpbbHarmoniNginx' $nginx $baseArgs $stop
    $tokenPath = Join-Path $MachineRoot 'connector/token.txt'
    Install-Service 'GpbbHarmoniConnector' (Join-Path $program 'tools/cloudflared.exe') ('tunnel --no-autoupdate run --token-file "{0}"' -f $tokenPath)
    Set-SetupStep 'Configuring the Windows cleanup task...'
    Install-Watchdog
    Write-EnrollmentStatus
    Set-SetupStep 'Saving the verified repair package...'
    Remove-RetiredArchiveFiles
    if (-not $installedSetup) { Save-RepairSource $repairReference }
    Clear-ProgramLocation
    exit 0
} catch {
    Close-SetupProgress
    if ($wizardWriter) {
        # Native errors can include configuration contents. Only forward our
        # deliberate setup messages or a short description of the failed step.
        $reason = if ($_.Exception.WasThrownFromThrowStatement) { $_.Exception.Message }
                  else { "Windows setup encountered a problem ($($_.CategoryInfo.Reason)). $($progressState.step)" }
        if ($progressState.checkingFolder) { Write-WizardLine "FOLDER_ERROR $reason" }
        else { Write-WizardLine "ERROR $reason" }
    }
    elseif ($VerifyPackage -or $WizardPipe) { [Console]::Error.WriteLine($_.Exception.Message) }
    else { Message $_.Exception.Message }
    exit 1
} finally {
    try { if ($wizardWriter) { $wizardWriter.Dispose() } }
    catch [IO.IOException] { } # A disconnected wizard must not prevent mutex cleanup.
    finally { if ($wizardClient) { $wizardClient.Dispose() } }
    Close-SetupProgress
    if ($progressState.icon) { $progressState.icon.Dispose() }
    if ($repairStage) { Remove-Item -LiteralPath $repairStage -Recurse -Force -ErrorAction SilentlyContinue }
    if ($ownsSetup) { $setupMutex.ReleaseMutex() }
    if ($setupMutex) { $setupMutex.Dispose() }
    # The AV process reopens the panel after install, declined approval or a
    # completed rollback. An unfinished transaction still needs recovery.
    if ($restartPanel -and -not [IO.File]::Exists((Join-Path $MachineRoot 'component-update.json'))) {
        try {
            if ((Get-ProgramLocation -RegisteredOnly) -ieq $program) {
                Start-Process -FilePath (Join-Path $program 'deploy/windows/launcher/Open-Harmoni.exe') -WindowStyle Hidden
            }
        } catch { Message 'The Control Panel could not reopen. Open it from your desktop.' }
    }
}
