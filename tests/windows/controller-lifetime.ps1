# Real Windows PowerShell workers, isolated from the booth's data, pipes and locks.
$ErrorActionPreference = 'Stop'
$windows = Join-Path $PSScriptRoot '../../deploy/windows'
$name = 'HarmoniLifetime-' + [Guid]::NewGuid().ToString('N')
$temp = (Get-Item -LiteralPath ([IO.Path]::GetTempPath())).FullName.TrimEnd('\')
$fixture = Join-Path $temp $name
$launcher = Join-Path $fixture 'deploy/windows/launcher'
$children = [Collections.Generic.List[Diagnostics.Process]]::new()
$upgrade = $null

function Start-FixtureController([string]$Folder = $launcher, [switch]$WaitForIdentity, [string]$Suffix = '') {
    $arguments = '-NoProfile -NonInteractive -ExecutionPolicy RemoteSigned -File "{0}\Controller.ps1"' -f $Folder
    $errors = Join-Path $fixture "child-$($children.Count).log"
    $child = Start-Process -FilePath $PowerShellPath -ArgumentList $arguments -WorkingDirectory $Folder -WindowStyle Hidden -PassThru -RedirectStandardError $errors
    $children.Add($child)
    if ($WaitForIdentity) {
        $IdentityPath = Join-Path $OperatorRoot "controller$Suffix.json"
        $PipeName = "$name$Suffix"
        $timer = [Diagnostics.Stopwatch]::StartNew()
        while (-not [IO.File]::Exists($IdentityPath)) {
            if ($child.WaitForExit(25) -or $timer.ElapsedMilliseconds -gt 8000) {
                throw "Controller failed to register. $(Get-Content -LiteralPath $errors -Raw)"
            }
        }
        if ((Read-JsonFile $IdentityPath).process.id -ne $child.Id -or (Send-ControlRequest 'status' $null 3000).phase -ne 'stopped') {
            throw 'Expected a reachable idle fixture controller.'
        }
    }
    return $child
}

function Assert-StartupBlocked([string]$Reason) {
    $other = Start-FixtureController
    if (-not $other.WaitForExit(8000) -or [IO.File]::Exists($IdentityPath)) {
        throw "Controller started despite $Reason."
    }
}

function Assert-ControllerLocks {
    # Mutexes are recursive. Check actual ownership from a different thread.
    $probe = [PowerShell]::Create()
    try {
        [void]$probe.AddScript({
            param($base)
            foreach ($key in $base,"$base-v2") {
                $lock = [Threading.Mutex]::OpenExisting($key)
                try { if ($lock.WaitOne(0)) { $lock.ReleaseMutex(); throw "Unheld lock $key" } }
                finally { $lock.Dispose() }
            }
        }).AddArgument($MutexName)
        [void]$probe.Invoke()
        if ($probe.HadErrors) { throw ($probe.Streams.Error -join ' ') }
    } finally { $probe.Dispose() }
}

try {
    [void][IO.Directory]::CreateDirectory($launcher)
    Get-ChildItem -LiteralPath "$windows/launcher" -Filter '*.ps1' | Copy-Item -Destination $launcher
    $common = Join-Path $launcher 'Common.ps1'
    $source = [IO.File]::ReadAllText($common)
    $source = $source.Replace("([Environment]::GetFolderPath('CommonApplicationData')) 'GPBB Harmoni'", '$InstallRoot ''data''')
    $source = $source.Replace('"GpbbHarmoni-$($Sid.Value)"', "'$name'").Replace('Global\$ControllerName', 'Local\$ControllerName')
    [IO.File]::WriteAllText($common, $source)
    . $common
    if ($OperatorRoot -ine "$fixture\data\operator" -or $ProfilePath -ine "$fixture\data\site-profile.json" -or
        $IdentityPath -ine "$OperatorRoot\controller.json" -or $PipeName -cne $name -or $MutexName -cne "Local\$name") {
        throw 'The controller fixture is not isolated.'
    }
    . (Join-Path $launcher 'PanelCommands.ps1')
    . (Join-Path $windows 'installer/Prepare-Upgrade.ps1')
    [void][IO.Directory]::CreateDirectory($OperatorRoot)
    Write-JsonFile $ProfilePath @{ nginx_service = 'GpbbHarmoniNginx'; connector_service = 'GpbbHarmoniConnector' }
    & {
        function Start-Process($FilePath, $WorkingDirectory, $WindowStyle, $ArgumentList) {
            if ($WorkingDirectory -ine $PSHOME -or $WindowStyle -ne 'Hidden') {
                throw 'The child process could keep the installation folder open.'
            }
            return $ArgumentList
        }
        if ((Connect-PanelController) -notmatch 'Controller\.ps1' -or
            (Start-PanelRepair) -notlike "*-InstallAction Repair -PanelPid $PID") {
            throw 'The panel did not pass the expected controller or repair arguments.'
        }
    }
    # Model slow process teardown after the controller releases its mutex.
    Add-Content -LiteralPath "$launcher/Controller.ps1" -Value 'Start-Sleep -Milliseconds 500'

    $older = [Threading.Mutex]::new($true, "$MutexName-v2")
    try { Assert-StartupBlocked 'another build owning the v2 lock' }
    finally { $older.ReleaseMutex(); $older.Dispose() }

    $owner = Start-FixtureController -WaitForIdentity
    $record = Read-JsonFile $IdentityPath
    Assert-ControllerLocks
    # A panel reconnect must work without starting another executable.
    & { $PowerShellPath = Join-Path $fixture 'missing.exe'; Connect-PanelController }
    $duplicate = Start-FixtureController
    if (-not $duplicate.WaitForExit(8000) -or (Read-JsonFile $IdentityPath).instance -cne $record.instance) {
        throw 'A second controller displaced the first.'
    }

    $upgrade = Open-HarmoniUpgrade 'fixture'
    if (-not $owner.HasExited -or [IO.File]::Exists($IdentityPath)) {
        throw 'Setup returned before the controller released its working directory.'
    }
    Assert-ControllerLocks
    Assert-StartupBlocked 'setup owning the controller locks'
    Close-HarmoniUpgrade $upgrade
    $upgrade = $null

    # Recreate two pre-fix builds sharing the profile but each claiming only
    # its own name. An unnamed mutex keeps the same shutdown code in both.
    $old = [IO.File]::ReadAllText("$launcher/Controller.ps1").Replace('Enter-HarmoniMutex "$MutexName-v2"', '[Threading.Mutex]::new($true)')
    $pair = foreach ($suffix in '', '-v2') {
        $copy = Join-Path $fixture "deploy/windows/old$suffix"
        Copy-Item -LiteralPath $launcher -Destination $copy -Recurse
        [IO.File]::WriteAllText("$copy/Controller.ps1", $old)
        $config = $source.Replace("'$name'", "'$name$suffix'").Replace("'controller.json'", "'controller$suffix.json'")
        [IO.File]::WriteAllText("$copy/Common.ps1", $config)
        Start-FixtureController -Folder $copy -WaitForIdentity -Suffix $suffix
    }
    Assert-ControllerLocks
    $upgrade = Open-HarmoniUpgrade 'fixture'
    if (-not $pair[0].HasExited -or -not $pair[1].HasExited -or [IO.File]::Exists($IdentityPath) -or
        [IO.File]::Exists("$OperatorRoot/controller-v2.json")) { throw 'Setup did not retire both earlier controllers.' }
    Assert-ControllerLocks
    Close-HarmoniUpgrade $upgrade
    $upgrade = $null

    # A lost identity must block removal without terminating the older owner.
    $unknown = Start-FixtureController -Folder "$fixture/deploy/windows/old-v2" -WaitForIdentity -Suffix '-v2'
    $v2 = Join-Path $OperatorRoot 'controller-v2.json'
    $record = Read-JsonFile $v2
    [IO.File]::Delete($v2)
    try { $upgrade = Open-HarmoniUpgrade 'fixture' }
    catch { if ($_.Exception.Message -notlike 'An older Harmoni controller*') { throw } }
    if ($upgrade -or $unknown.HasExited) { throw 'Setup proceeded without verifying the older controller.' }
    Write-JsonFile $v2 $record
    $upgrade = Open-HarmoniUpgrade 'fixture'
    if (-not $unknown.HasExited) { throw 'Retry did not wait for the verified older controller.' }
} finally {
    if ($upgrade) { Close-HarmoniUpgrade $upgrade }
    foreach ($child in $children) {
        if (-not $child.HasExited) { $child.Kill(); $child.WaitForExit() }
        $child.Dispose()
    }
    if ([IO.Directory]::Exists($fixture) -and (Resolve-Path -LiteralPath $fixture).Path -ieq (Join-Path $temp $name)) {
        [IO.Directory]::Delete($fixture, $true)
    }
}
Write-Output 'Controller exclusivity, panel reconnect and full setup handoff passed.'
