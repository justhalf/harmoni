# Both the installed launcher and the recovery entry run this dedicated copy.
# No executable loaded by the administrator lives in the AV account's profile.
$script:RemovalProductKey = 'SOFTWARE\GPBB Harmoni'
$script:RemovalAppsKey = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\GPBB Harmoni'

function Get-RemovalRoot([string]$Id) {
    if ($Id -cnotmatch '\A[a-f0-9]{32}\z') { throw 'A valid Harmoni installation ID is required.' }
    Join-Path ([Environment]::GetFolderPath('ProgramFiles')) "GPBB Harmoni Recovery\$Id"
}

function New-RemovalDesktopLink([string]$Root) {
    # Explorer opens one protected file with fixed arguments. It needs neither
    # the installing account nor access to a particular user's profile.
    $worker = Join-Path $Root 'deploy/windows/installer/Uninstall-Harmoni.ps1'
    $path = Join-Path $Root 'Uninstall.lnk'
    $link = (New-Object -ComObject WScript.Shell).CreateShortcut($path)
    $link.TargetPath = $PowerShellPath
    $link.Arguments = '-NoProfile -STA -WindowStyle Hidden -ExecutionPolicy RemoteSigned -File "{0}" -DesktopLaunch' -f $worker
    $link.WorkingDirectory = $PSHOME
    $link.Save()
    @{ path = 'Uninstall.lnk'; sha256 = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash }
}

function Get-RemovalCommand($Record, [switch]$Resume) {
    if ($Resume) {
        $scriptFile = Join-Path (Get-RemovalRoot $Record.installation_id) 'deploy/windows/installer/Uninstall-Harmoni.ps1'
        return '"{0}" -NoProfile -STA -WindowStyle Hidden -ExecutionPolicy RemoteSigned -File "{1}"' -f $PowerShellPath, $scriptFile
    }
    return '"{0}" -Uninstall' -f (Join-Path $Record.install_location 'deploy/windows/launcher/Open-Harmoni.exe')
}

function Set-RemovalRegistration($Record, [switch]$Resume) {
    $apps = [Microsoft.Win32.Registry]::LocalMachine.CreateSubKey($RemovalAppsKey)
    try {
        $apps.SetValue('DisplayName', 'GPBB Harmoni')
        $apps.SetValue('Publisher', 'GPBB')
        $apps.SetValue('DisplayVersion', [string]$Record.version)
        $apps.SetValue('DisplayIcon', (Join-Path (Get-RemovalRoot $Record.installation_id) 'shared/brand/assets/harmoni.ico'))
        $apps.SetValue('InstallLocation', $Record.install_location)
        $apps.SetValue('InstallationId', $Record.installation_id)
        $apps.SetValue('NoModify', 1)
        $apps.SetValue('NoRepair', 1)
        $apps.SetValue('UninstallString', (Get-RemovalCommand $Record -Resume:$Resume))
        $apps.Flush()
    } finally { $apps.Dispose() }
}

function Assert-RecoveryPayload([string]$Root, $Record) {
    if (-not $Record.files.Count -or -not $Record.hashes -or $Record.installation_id -cnotmatch '\A[a-f0-9]{32}\z') {
        throw 'The saved Harmoni inventory is incomplete.'
    }
    foreach ($item in $Record.hashes) {
        if ($item.path -notmatch '\A[a-zA-Z0-9._/-]+\z' -or $item.path -match '(^|/)\.\.(/|$)|^/') { throw 'Invalid removal file name.' }
        $file = Join-Path $Root $item.path
        if (-not [IO.File]::Exists($file) -or (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash -ine $item.sha256) {
            throw 'The Harmoni recovery files failed verification. Use the verified installer to repair the installation.'
        }
    }
}

function Register-HarmoniRemoval([string]$ProgramPath) {
    $inventory = Read-JsonFile (Join-Path $ProgramPath 'harmoni-install.json')
    if ($inventory.install_location -ine $ProgramPath -or -not $inventory.files.Count) { throw 'Repair the installation inventory first.' }
    $id = $inventory.installation_id
    $root = Get-RemovalRoot $id
    if ([IO.Directory]::Exists($root)) {
        Assert-ProgramAccess ([IO.DirectoryInfo]::new((Split-Path -Parent $root)))
        Assert-ProgramAccess ([IO.DirectoryInfo]::new($root))
        Assert-ProgramTree ([IO.DirectoryInfo]::new($root))
    } else { Initialize-ProgramFolder $root -Create }
    $files = @(
        'deploy/windows/launcher/Common.ps1', 'deploy/windows/launcher/DisplayForm.cs',
        'deploy/windows/installer/Prepare-Upgrade.ps1', 'deploy/windows/installer/RemovalRegistration.ps1',
        'deploy/windows/installer/Remove-OwnedFiles.ps1', 'deploy/windows/installer/Uninstall-Harmoni.ps1',
        'deploy/windows/installer/Uninstall-Wizard.ps1', 'deploy/windows/installer/RemovalEngine.ps1',
        'server/uninstall_export.py', 'shared/brand/assets/harmoni.ico'
    )
    # Only the embedded interpreter and standard library are needed for export.
    $files += @($inventory.files | Where-Object { $_ -cmatch '\Aruntime/[^/\\]+\.(exe|dll|zip|pyd|_pth)\z' })
    if ('runtime/python.exe' -notin $files) { throw 'The private Python interpreter is missing.' }
    $hashes = foreach ($relative in $files) {
        $source = Join-Path $ProgramPath $relative
        $target = Join-Path $root $relative
        if (-not [IO.File]::Exists($source)) { throw "Missing removal file $relative." }
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($target))
        $hash = (Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash
        [IO.File]::Copy($source, $target, $true)
        @{ path = $relative; sha256 = $hash }
    }
    $hashes += New-RemovalDesktopLink $root
    $record = @{
        installation_id = $id; install_location = $ProgramPath
        files = @($inventory.files); hashes = @($hashes)
        version = (Read-JsonFile (Join-Path $ProgramPath 'release.json')).version
    }
    Assert-RecoveryPayload $root $record
    Write-JsonFile (Join-Path $root 'snapshot.json') $record
    [Microsoft.Win32.Registry]::SetValue("HKEY_LOCAL_MACHINE\$RemovalProductKey", 'InstallationId', $id)
    Set-RemovalRegistration $record
}
