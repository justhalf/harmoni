[CmdletBinding()]
param(
    [ValidatePattern('\AHarmoniRemoval-[a-f0-9]{32}\z')][string]$AdminChannel,
    [int]$RequestId,
    [string]$Started,
    [switch]$DesktopLaunch
)
$ErrorActionPreference = 'Stop'
$context = $null
$instance = $null
try {
    . (Join-Path $PSScriptRoot '../launcher/Common.ps1')
    . (Join-Path $PSScriptRoot 'RemovalRegistration.ps1')
    . (Join-Path $PSScriptRoot 'RemovalEngine.ps1')
    . (Join-Path $PSScriptRoot 'Remove-OwnedFiles.ps1')
    $snapshot = Read-JsonFile (Join-Path $InstallRoot 'snapshot.json')
    if (-not $snapshot -or $InstallRoot -ine (Get-RemovalRoot $snapshot.installation_id)) {
        throw 'The recovery path is invalid. Open GPBB Harmoni in Installed apps.'
    }
    Assert-HarmoniRemovalRoot $InstallRoot
    Assert-RecoveryPayload $InstallRoot $snapshot
    if ($AdminChannel) {
        Start-RemovalAdministrator $AdminChannel $snapshot $InstallRoot $RequestId $Started
        return
    }
    $principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
    if ($principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        if (-not $DesktopLaunch) {
            Open-RemovalOnDesktop $PSCommandPath
            return
        }
        if ($Sid.Value -cne (Get-RemovalDesktopSid)) {
            throw 'Open the verified Harmoni setup file from your desktop without Run as administrator and choose Uninstall.'
        }
    }
    Add-Type -AssemblyName System.Windows.Forms
    $instance = Enter-HarmoniMutex "$MutexName-Uninstall"
    if (-not $instance) { throw 'Another Harmoni removal window is already open.' }
    $activeId = Get-RemovalValue $RemovalProductKey 'InstallationId'
    if (-not $activeId) {
        [void][Windows.Forms.MessageBox]::Show('This copy of Harmoni is no longer installed.', 'GPBB Harmoni')
        return
    }
    $transaction = Read-JsonFile (Join-Path $InstallRoot 'removal.json')
    Assert-RemovalBinding $snapshot $transaction
    . (Join-Path $PSScriptRoot 'Prepare-Upgrade.ps1')
    . (Join-Path $PSScriptRoot 'Uninstall-Wizard.ps1')
    $context = @{
        root = $InstallRoot; record = $snapshot; worker = $PSCommandPath
        receipt = Join-Path $OperatorRoot "removal-$activeId.json"
    }
    # Before the administrator commits a receipt, no originals have moved.
    # A recording location or the database may have changed since that attempt.
    if (-not $transaction -and ([IO.File]::Exists($context.receipt) -or [IO.File]::Exists($context.receipt + '.pending'))) {
        $decision = [Windows.Forms.MessageBox]::Show(
            "Resume the previous recording choice? Choose No to review changed folders or history. Existing copies and exports will stay in place. Use a new destination if needed.",
            'GPBB Harmoni removal', 'YesNoCancel', 'Question')
        if ($decision -eq 'Cancel') { return }
        if ($decision -eq 'No') {
            $backup = [guid]::NewGuid().ToString('N')
            foreach ($path in $context.receipt, ($context.receipt + '.pending')) {
                if ([IO.File]::Exists($path)) { [IO.File]::Move($path, "$path.$backup") }
            }
        }
    }
    $review = Get-RemovalReview $context
    $context.review = $review
    $work = { param($Path, $Notify) Invoke-RemovalAttempt $context $Path $Notify }
    $icon = Join-Path $InstallRoot 'shared/brand/assets/harmoni.ico'
    [void](Show-HarmoniUninstallWizard -Review $review -Worker $work -IconPath $icon)
} catch {
    if ($AdminChannel) { exit 1 }
    Add-Type -AssemblyName System.Windows.Forms
    $problem = if ($_.Exception.WasThrownFromThrowStatement) { $_.Exception.Message }
               else { 'Windows could not verify the installation or recording locations. Check file access and retry from Installed apps.' }
    [void][Windows.Forms.MessageBox]::Show($problem, 'GPBB Harmoni removal', 'OK', 'Warning')
} finally {
    if ($context) {
        Close-RemovalSession $context
        if ($context.finished) {
            try {
                [IO.File]::Delete($context.receipt)
                [IO.File]::Delete($context.receipt + '.pending')
            } catch { } # An unrelated file must never be removed.
        }
    }
    if ($instance) { Exit-HarmoniMutex $instance }
}
