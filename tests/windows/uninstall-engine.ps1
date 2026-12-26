# Exercise the independent worker and protocol with no registry writes,
# system service calls, administrator prompt, installed files or real profile.
$ErrorActionPreference = 'Stop'
$windows = (Resolve-Path (Join-Path $PSScriptRoot '../../deploy/windows')).Path
. "$windows/launcher/Common.ps1"
. "$windows/installer/RemovalRegistration.ps1"
. "$windows/installer/RemovalEngine.ps1"
Initialize-RemovalPipeCheck
$id = [Guid]::NewGuid().ToString('N')
$temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
$fixture = Join-Path $temp "Harmoni removal $id"
$MachineRoot = Join-Path $fixture 'Machine'
$OperatorRoot = Join-Path $MachineRoot 'operator'
$ProfilePath = Join-Path $MachineRoot 'site-profile.json'
$PrivateSettings = Join-Path $OperatorRoot 'preferences.json'
$program = Join-Path $fixture 'Program'
$root = Join-Path $fixture 'Recovery'
$marker = Join-Path $program 'harmoni-install.json'
$receipt = Join-Path $OperatorRoot "removal-$id.json"
$record = @{ installation_id = $id; install_location = $program; files = @('tools/ffmpeg.exe','server/main.py') }
$fake = @{ InstallLocation = $program; InstallationId = $id }
function Get-RemovalValue($Key,$Name) { $fake[$Name] }
function Assert-NoHarmoniController {}
function Assert-HarmoniRemovalReady {}
function Enter-HarmoniMutex { [Threading.Mutex]::new($true) }
function Set-RemovalPending($Record, [switch]$Cancel) {
    if ($Cancel) { $fake.Remove('RemovalPending') } else { $fake.RemovalPending = $Record.installation_id }
}
function Clear-RemovalRegistration { $fake.Clear() }
function Remove-RecoveryPayload { $fake.disposed = $true }
function Invoke-HarmoniRemovalRemainders {}
function Invoke-HarmoniRemoval {
    $fake.removes++
    return $fixtureResult
}
function Invoke-Fixture([string]$Answer) {
    $channel = @{writer=[IO.StringWriter]::new(); reader=[IO.StringReader]::new($Answer)}
    Invoke-RemovalAdministrator $channel $record $root
    $channel.writer.ToString().Trim().Split([char]10) | ForEach-Object { $_ | ConvertFrom-Json }
}

try {
    foreach ($dir in $root,$program,$OperatorRoot) { [void][IO.Directory]::CreateDirectory($dir) }
    Write-JsonFile $marker $record
    $entry = New-RemovalDesktopLink $root
    $linkPath = Join-Path $root $entry.path
    $link = (New-Object -ComObject WScript.Shell).CreateShortcut($linkPath)
    if ($entry.sha256 -cne (Get-FileHash -LiteralPath $linkPath).Hash -or
        $link.TargetPath -ine $PowerShellPath -or $link.WorkingDirectory -ine $PSHOME -or
        $link.Arguments -cne ('-NoProfile -STA -WindowStyle Hidden -ExecutionPolicy RemoteSigned -File "{0}\deploy\windows\installer\Uninstall-Harmoni.ps1" -DesktopLaunch' -f $root)) {
        throw 'Desktop handoff must start only the verified recovery wizard.'
    }
    # Exercise the actual desktop API when an interactive shell is available.
    # Headless build agents have no Windows desktop.
    if ([Harmoni.PipeOwner]::GetShellWindow() -ne [IntPtr]::Zero -and -not (Get-RemovalDesktopSid)) {
        throw 'Could not identify the current desktop.'
    }
    $expectedCommand = '"{0}" -NoProfile -STA -WindowStyle Hidden -ExecutionPolicy RemoteSigned -File "{1}\deploy\windows\installer\Uninstall-Harmoni.ps1"' -f $PowerShellPath, (Get-RemovalRoot $id)
    if ((Get-RemovalCommand $record) -cne $expectedCommand) {
        throw 'Registration does not point to the correct removal path.'
    }

    # UAC may use a different account from the desktop. Authenticate the
    # current pipe peer, never the account that installed this copy.
    & {
        $started = (Current-ProcessIdentity).started
        $desktopSid = 'S-1-5-21-101-202-303-1001'
        $peer = @{ SessionId = [Diagnostics.Process]::GetCurrentProcess().SessionId; ExecutablePath = $PowerShellPath }
        $owner = @{ ReturnValue = 0; Sid = $desktopSid }
        function Get-CimInstance { $peer }
        function Invoke-CimMethod { $owner }
        function Get-RemovalDesktopSid { $desktopSid }
        Assert-RemovalRequester $PID $PID $started
        foreach ($case in 'pid','reused','session','executable','account') {
            $server = $PID
            $ticks = $started
            if ($case -eq 'pid') { $server++ }
            if ($case -eq 'reused') { $ticks = '1' }
            if ($case -eq 'session') { $peer.SessionId++ }
            if ($case -eq 'executable') { $peer.ExecutablePath = 'other.exe' }
            if ($case -eq 'account') { $owner.Sid = 'S-1-5-18' }
            $rejected = $false
            try { Assert-RemovalRequester $server $PID $ticks } catch { $rejected = $true }
            if (-not $rejected) { throw "Accepted a changed pipe peer ($case)." }
            $peer.SessionId = [Diagnostics.Process]::GetCurrentProcess().SessionId
            $peer.ExecutablePath = $PowerShellPath
        }
    }
    if ((Get-Command Register-HarmoniRemoval).Definition -match 'operator_sid|AccountSid' -or
        (Get-Content -Raw "$windows/installer/Uninstall-Harmoni.ps1") -match 'operator_sid|LocalApplicationData') {
        throw 'Removal must be bound to the installation, not the installer account or its profile.'
    }

    # The AV account runs the packaged helper. Substitute only the interpreter
    # for this test, before the release builder downloads embedded Python.
    & {
        $python = (Get-Command python.exe -CommandType Application | Select-Object -First 1).Source
        $source = (Get-Command Invoke-RemovalExport).Definition.Replace('(Join-Path $Context.root ''runtime/python.exe'')','$python')
        Set-Item -Path Function:Invoke-RemovalExport -Value ([scriptblock]::Create($source))
        $context = @{ record=$record; root=(Resolve-Path "$windows/../..").Path; receipt=$receipt }
        $review = Get-RemovalReview $context
        if ($review.resume -or $review.history -or $review.recordings) { throw 'Unexpected history for a new booth.' }
        $context.move = Join-Path $fixture 'New recording folder'
        foreach ($phase in 'preserve','verify','finalize') {
            $result = Invoke-RemovalExport $context $phase {}
            if ($result.history -or $result.recordings) { throw "Unexpected export in $phase." }
        }
        if (-not (Get-RemovalReview $context).resume) { throw 'No resume path to the saved receipt.' }
    }

    $hash = (Get-FileHash -LiteralPath $receipt).Hash
    $fixtureResult = @{errors=@('Service still present');pending=@('file');warnings=@('folder')}
    $cancelled = @(Invoke-Fixture '')
    if (-not $cancelled[-1].failure -or $fake.RemovalPending -or $fake.removes) { throw 'Preservation failure started deletion.' }
    $fake.InstallationId = 'changed'
    if (-not (Invoke-Fixture $hash).failure -or $fake.removes) { throw 'A different installation was accepted.' }
    $fake.InstallationId = $id
    $answer = $hash + [Environment]::NewLine + 'remove'
    $first = @(Invoke-Fixture $answer)
    if (($first.stage -join ',') -ne 'ready,preserved,incomplete' -or $fake.removes -ne 1 -or
        $fake.RemovalPending -ne $id) { throw 'Essential failure did not preserve the retry path.' }
    # The original files and inventory disappear before the resumed step.
    [IO.File]::Delete($marker)
    [IO.Directory]::Delete($program,$false)
    if ((Get-RemovalCommand $record) -cne $expectedCommand) { throw 'The recovery command changed after deleting the program.' }
    if (-not (@(Invoke-Fixture ('B' * 64))[-1].failure) -or $fake.removes -ne 1) { throw 'Changed receipt was accepted.' }
    $fixtureResult.errors = @()
    $second = @(Invoke-Fixture $answer)
    if ($second[-1].stage -ne 'pending' -or $fake.RemovalPending -ne $id) { throw 'Restart did not preserve recovery.' }
    $fixtureResult.pending = @()
    $last = @(Invoke-Fixture ($answer + [Environment]::NewLine + 'prune'))
    if (($last.stage -join ',') -ne 'ready,preserved,leftovers,pruned' -or $fake.RemovalPending -or -not $fake.disposed) {
        throw 'An empty folder blocked essential cleanup or a safe retry.'
    }
    if (-not (Invoke-Fixture $answer).failure -or $fake.removes) { throw 'An old request was accepted again.' }
    if ((Get-RemovalOutcome @{errors=@();pending=@();warnings=@()}) -ne 'success') { throw 'Missing successful result.' }
    Write-Output 'Registration, export, cancellation, interrupted uninstall, pending restart and safe retry passed.'
} finally {
    if ([IO.Directory]::Exists($fixture) -and (Resolve-Path -LiteralPath $fixture).Path -ieq [IO.Path]::GetFullPath((Join-Path $temp "Harmoni removal $id"))) {
        [IO.Directory]::Delete($fixture,$true)
    }
}
