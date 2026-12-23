# Booth operations stay with the host. The panel can refresh its dialogs
# independently without replacing account, audio or enrollment logic.

function Get-AudioCheckState($Result) {
    if (-not $Result.state) { return 'pending' }
    if ($Result.state -eq 'Listening') { return 'passed' }
    return 'failed'
}

# Only Japan is configured on first use. A pasted address selects a trusted
# region ID. Neither the credential check nor the host accepts arbitrary URLs.
$script:sonioxRegions = [ordered]@{ jp = 'Japan'; eu = 'European Union'; us = 'United States'; 'in' = 'India' }

function Get-SonioxDomain([string]$Region) {
    if ($Region -cnotin $sonioxRegions.Keys) { throw 'Select a supported Soniox region.' }
    if ($Region -eq 'us') { return 'soniox.com' }
    return "$Region.soniox.com"
}

function Find-SonioxRegion([string]$Address) {
    $value = $Address.Trim()
    foreach ($code in $sonioxRegions.Keys) {
        $domain = Get-SonioxDomain $code
        $api = "api.$domain"
        $stream = "stt-rt.$domain"
        if ($value -in @($api, "https://$api", "https://$api/", "https://$api/v1", "https://$api/v1/",
                $stream, "wss://$stream", "wss://$stream/", "wss://$stream/transcribe-websocket")) {
            return $code
        }
    }
}

function Enter-BoothCapture {
    $capture = [Threading.Mutex]::new($false, "$MutexName-Capture")
    $held = $false
    try {
        try { $held = $capture.WaitOne(0) }
        catch [Threading.AbandonedMutexException] { $held = $true }
        if ($held) { return $capture }
    } finally {
        if (-not $held) { $capture.Dispose() }
    }
}

function Exit-BoothCapture($Capture) {
    try { $Capture.ReleaseMutex() } finally { $Capture.Dispose() }
}

function Get-BoothSetupStatus {
    # Report saved checks only. This runs during stopped-panel refresh and never
    # starts capture, probes remote services or opens the connector's token.
    $prefs = Read-JsonFile $PrivateSettings
    $enrollment = Read-JsonFile (Join-Path $MachineRoot 'tunnel-status.json')
    $lastCheck = Read-JsonFile (Join-Path $OperatorRoot 'local-check.json')
    $access = (Read-ProfilePrivateValue $prefs.admin_password) -and
        (Read-ProfilePrivateValue $prefs.soniox_key) -and
        (Read-ProfilePrivateValue $prefs.signing_secret) -and
        ($env:HARMONI_INVITATION_KEYS -or (Read-ProfilePrivateValue $prefs.invitation_key))
    $region = $prefs.soniox_region
    $regionValid = $region -cin $sonioxRegions.Keys
    $key = $access -and $regionValid -and [bool]$prefs.soniox_verified_at
    $audio = [bool]$prefs.audio_device.name
    $signal = $audio -and $prefs.audio_test.state -eq 'Listening'
    $tunnel = [bool]$enrollment.saved
    $local = [bool]$lastCheck.checked_at
    $folder = [bool]$prefs.recording_checked_at

    return @{
        access = $access; key = $key; tunnel = $tunnel; input = $audio; signal = $signal; local = $local
        canStart = $access -and $regionValid
        complete = $access -and $folder -and $key -and $signal -and $local -and $tunnel
        region = $region; regionValid = $regionValid; folder = $folder
        audioTest = $prefs.audio_test; localFailed = [bool]$lastCheck.failed_at
    }
}

function Get-BoothRecordingFolder {
    $prefs = Read-JsonFile $PrivateSettings
    return @{ path = Get-RecordingDirectory $site $prefs; checked = [bool]$prefs.recording_checked_at }
}

# Each dialog updates only its own fields.
function Save-BoothRecordingFolder([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path)) { throw 'Choose a recording folder.' }
    $recordings = Get-RecordingDirectory $site @{ recordings_directory = $Path.Trim() }
    Assert-RecordingDirectory $recordings
    $prefs = Read-JsonFile $PrivateSettings
    if (-not $prefs) { $prefs = [pscustomobject]@{} }
    $previous = Get-RecordingDirectory $site $prefs
    $past = @(@($prefs.previous_recordings_directories) + @($previous) |
        Where-Object { $_ -and $_ -ine $recordings } | Select-Object -Unique)
    $prefs | Add-Member -NotePropertyMembers @{
        recordings_directory = $recordings
        previous_recordings_directories = $past
        recording_checked_at = [DateTime]::UtcNow.ToString('o')
    } -Force
    Write-JsonFile $PrivateSettings $prefs
}

function Get-BoothAccess {
    $prefs = Read-JsonFile $PrivateSettings
    $region = if ($prefs.soniox_region) { $prefs.soniox_region } else { $site.soniox_region }
    $valid = $region -cin $sonioxRegions.Keys
    return @{
        hasPassword = [bool](Read-ProfilePrivateValue $prefs.admin_password)
        region = if ($valid) { $region } else { 'jp' }
        regionValid = $valid; regions = $prefs.soniox_regions
        key = if ($valid) { Read-ProfilePrivateValue $prefs.soniox_key } else { $null }
        verifiedAt = if ($valid -and $prefs.soniox_region -ceq $region) { $prefs.soniox_verified_at } else { $null }
    }
}

function Save-BoothAccess([string]$AdminPassword, [string]$SonioxKey, $VerifiedAt, [string]$Region = $site.soniox_region, [string[]]$Regions) {
    $prefs = Read-JsonFile $PrivateSettings
    if (-not $prefs) { $prefs = [pscustomobject]@{} }
    $savedPassword = Read-ProfilePrivateValue $prefs.admin_password
    if (-not $AdminPassword) { $AdminPassword = $savedPassword }
    if ([string]::IsNullOrWhiteSpace($AdminPassword) -or [string]::IsNullOrWhiteSpace($SonioxKey)) {
        throw 'Enter the Admin Dashboard password and Soniox project key.'
    }
    if ($Region -cnotin $sonioxRegions.Keys) { throw 'Select a supported Soniox region.' }
    $configured = @('jp', $Region) + @($prefs.soniox_regions) + @($Regions)
    $updates = @{
        soniox_region = $Region; soniox_verified_at = $VerifiedAt
        soniox_regions = @($sonioxRegions.Keys | Where-Object { $_ -cin $configured })
    }
    if ($AdminPassword -cne $savedPassword) {
        $updates.admin_password = ConvertTo-SecureString $AdminPassword -AsPlainText -Force | ConvertFrom-SecureString
    }
    if ($SonioxKey -cne (Read-ProfilePrivateValue $prefs.soniox_key)) {
        $updates.soniox_key = ConvertTo-SecureString $SonioxKey -AsPlainText -Force | ConvertFrom-SecureString
    }
    if (-not (Read-ProfilePrivateValue $prefs.signing_secret)) {
        $raw = [Guid]::NewGuid().ToString('N') + [Guid]::NewGuid().ToString('N')
        $updates.signing_secret = ConvertTo-SecureString $raw -AsPlainText -Force | ConvertFrom-SecureString
    }
    if (-not $env:HARMONI_INVITATION_KEYS -and -not (Read-ProfilePrivateValue $prefs.invitation_key)) {
        $updates.invitation_key = New-PrivateInvitationKey
    }
    $prefs | Add-Member -NotePropertyMembers $updates -Force
    Write-JsonFile $PrivateSettings $prefs
    Remove-Item -LiteralPath (Join-Path $OperatorRoot 'local-check.json') -ErrorAction SilentlyContinue
}

function Start-BoothKeyCheck($KeyTest, [string]$Key) {
    $KeyTest.clock = [Diagnostics.Stopwatch]::StartNew()
    $KeyTest.process = Start-AudioHelper 'check-key' @{ key = $Key; region = $KeyTest.region }
    $KeyTest.result = $KeyTest.process.StandardOutput.ReadLineAsync()
}

function Stop-BoothKeyCheck($KeyTest, [switch]$Cancel) {
    if ($KeyTest.process) {
        # This is the short-lived check-key child we started, never the host.
        if ($Cancel) {
            try { if (-not $KeyTest.process.HasExited) { $KeyTest.process.Kill() } }
            catch [InvalidOperationException] { }
            catch [ComponentModel.Win32Exception] { }
        }
        $KeyTest.process.Dispose()
    }
    $KeyTest.process = $null
    $KeyTest.result = $null
    $KeyTest.clock = $null
}

function Receive-BoothKeyCheck($KeyTest) {
    if (-not $KeyTest.result) { return }
    if ($KeyTest.checking -ne $KeyTest.revision) {
        Stop-BoothKeyCheck $KeyTest -Cancel
        return
    }
    if (-not $KeyTest.result.IsCompleted) {
        # The worker allows 12 seconds for Soniox. Bound startup and a stalled
        # output pipe as well so the operator can retry without closing setup.
        if ($KeyTest.clock.ElapsedMilliseconds -lt 20000) { return }
        Stop-BoothKeyCheck $KeyTest -Cancel
        return @{ state = 'timeout' }
    }
    try {
        $line = $KeyTest.result.GetAwaiter().GetResult()
        $reply = if ($line) { ConvertFrom-Json -InputObject $line -ErrorAction Stop }
        if ($reply.verified -is [bool] -and $reply.verified -and $reply.region -ceq $KeyTest.region) {
            $KeyTest.verifiedAt = [DateTime]::UtcNow.ToString('o')
            return @{ state = 'passed' }
        } else {
            return @{ state = 'failed'; reason = if ($reply.state -and -not $reply.verified) { $reply.state } else { $null } }
        }
    } catch { return @{ state = 'error' } }
    finally { Stop-BoothKeyCheck $KeyTest }
}

function Find-MatchingInputs($Devices, $Target) {
    foreach ($candidate in $Devices) {
        if ($candidate.name -ceq $Target.name -and $candidate.host_api -ceq $Target.host_api -and
            $candidate.channels -eq $Target.channels -and $candidate.sample_rate -eq $Target.sample_rate) {
            $candidate
        }
    }
}

function Start-InputProbe([string]$Action, $Device = $null) {
    $process = $null
    try {
        $process = Start-AudioHelper $Action $Device
        return @{
            action = $Action; process = $process; line = $process.StandardOutput.ReadLineAsync()
            clock = [Diagnostics.Stopwatch]::StartNew(); releasing = $false; closed = $false
        }
    } catch {
        if ($process) { $process.Dispose() }
        throw 'Could not start the audio helper. Refresh devices or repair Harmoni.'
    }
}

function Stop-InputProbe($Probe, [switch]$Wait) {
    if (-not $Probe -or $Probe.closed) { return }
    if (-not $Probe.releasing) {
        $Probe.releasing = $true
        $Probe.clock.Restart()
        # EOF asks the reader to finish its current frame before closing PyAudio.
        if ($Probe.action -eq 'monitor') {
            try { $Probe.process.StandardInput.Close() } catch [IO.IOException] { }
        }
    }
    $remaining = [Math]::Max(0, 3000 - [int]$Probe.clock.ElapsedMilliseconds)
    if (-not $Wait -and $remaining -gt 0 -and -not $Probe.process.HasExited) { return }
    try {
        if (-not $Probe.process.WaitForExit($remaining)) {
            # Last resort for a hung driver in this isolated helper process.
            try { $Probe.process.Kill() } catch [InvalidOperationException] { }
            [void]$Probe.process.WaitForExit(1000)
        }
    } finally {
        $Probe.process.Dispose()
        $Probe.closed = $true
    }
}

function Receive-InputProbe($Probe) {
    if ($Probe.releasing) { Stop-InputProbe $Probe; return }
    if (-not $Probe.line.IsCompleted) {
        if ($Probe.clock.ElapsedMilliseconds -gt 12000) {
            throw 'The audio input did not respond. Reconnect the mixer and refresh devices.'
        }
        return
    }
    $line = $Probe.line.GetAwaiter().GetResult()
    if (-not $line) {
        $code = if ($Probe.process.HasExited) { " (exit code $($Probe.process.ExitCode))" } else { '' }
        throw "The audio helper exited$code. Refresh devices and retry. If this continues, repair Harmoni."
    }
    try { $reply = ConvertFrom-Json -InputObject $line -ErrorAction Stop }
    catch { throw 'Invalid audio response. Refresh devices and try again.' }
    if ($Probe.action -eq 'list' -and $line.TrimStart().StartsWith('[')) {
        return @{ devices = @(if ($null -ne $reply) { $reply | ForEach-Object { $_ } }) }
    }
    if ($reply.error) { throw $reply.error }
    if ($Probe.action -eq 'list') { throw 'Could not read the list of audio inputs.' }
    if (-not $reply.state -or $null -eq $reply.level) { throw 'The audio helper returned an invalid level.' }
    $Probe.clock.Restart()
    $Probe.line = $Probe.process.StandardOutput.ReadLineAsync()
    return $reply
}

function Get-BoothAudioInput {
    $prefs = Read-JsonFile $PrivateSettings
    return @{ audio_device = $prefs.audio_device; audio_test = $prefs.audio_test }
}

function Save-BoothAudioInput($Device, $Result) {
    $prefs = Read-JsonFile $PrivateSettings
    if (-not $prefs) { $prefs = [pscustomobject]@{} }
    $prefs | Add-Member -NotePropertyMembers @{ audio_device = $Device; audio_test = $Result } -Force
    Write-JsonFile $PrivateSettings $prefs
}

function Get-CloudflareTunnelsUrl {
    $account = [string]$site.cloudflare_account_id
    if ($account -match '\A[a-f0-9]{32}\z') { return "https://dash.cloudflare.com/$account/tunnels" }
    return 'https://dash.cloudflare.com/?to=/:account/tunnels'
}

function Test-BoothConnectorToken([string]$Token) {
    return $Token -cmatch '\A[A-Za-z0-9_+/=-]{30,4096}\z'
}

function Save-BoothConnectorToken([string]$Token, [scriptblock]$OnApproved) {
    if (-not (Test-BoothConnectorToken $Token)) { throw 'Invalid token format.' }
    $pipe = $null
    $helper = $null
    try {
        $key = [Guid]::NewGuid().ToString('N')
        $security = [IO.Pipes.PipeSecurity]::new()
        $security.SetAccessRuleProtection($true, $false)
        $networkSid = [Security.Principal.SecurityIdentifier]::new('S-1-5-2')
        $security.AddAccessRule([IO.Pipes.PipeAccessRule]::new($networkSid, 'FullControl', 'Deny'))
        $security.AddAccessRule([IO.Pipes.PipeAccessRule]::new($Sid, 'FullControl', 'Allow'))
        $administrators = [Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')
        $security.AddAccessRule([IO.Pipes.PipeAccessRule]::new($administrators, 'Read', 'Allow'))
        $pipe = [IO.Pipes.NamedPipeServerStream]::new("GpbbHarmoniEnroll-$key", 'Out', 1, 'Byte', 'Asynchronous', 4096, 4096, $security)
        $installer = Join-Path $InstallRoot 'deploy/windows/installer/Install-Harmoni.ps1'
        $current = Current-ProcessIdentity
        $arguments = '-NoProfile -STA -ExecutionPolicy RemoteSigned -File "{0}" -Elevated -InstallAction Enroll -OperatorSid {1} -OperatorPid {2} -Started {3} -EnrollmentPipe {4}' -f
            $installer, $Sid.Value, $PID, $current.started, $key
        $waiting = $pipe.BeginWaitForConnection($null, $null)
        $helper = Start-Process -FilePath $PowerShellPath -Verb RunAs -WindowStyle Hidden -ArgumentList $arguments -PassThru
        [void]$helper.Handle
        & $OnApproved
        if (-not $waiting.AsyncWaitHandle.WaitOne(15000)) { throw 'Harmoni could not establish the authorized connection. The previous token still applies.' }
        $pipe.EndWaitForConnection($waiting)
        $writer = [IO.StreamWriter]::new($pipe, [Text.UTF8Encoding]::new($false), 1024, $true)
        try { $writer.WriteLine($token) } finally { $writer.Dispose() }
        $pipe.Dispose()
        if (-not $helper.WaitForExit(20000) -or $helper.ExitCode -ne 0) { throw 'The connector token could not be saved.' }
    } finally {
        if ($pipe) { $pipe.Dispose() }
        if ($helper) { $helper.Dispose() }
    }
}

# The archive is independent of the tunnel and of the required setup steps.
# Protect the entire checked profile with the AV user's Windows identity.
function Get-BoothArchiveStore {
    $saved = Read-JsonFile (Join-Path $OperatorRoot 'archive-profile.json')
    if ($saved) { return $saved }
    return [pscustomobject]@{ enabled = $false; active = $null; draft = $null }
}

function Get-BoothArchiveSettings {
    $saved = Get-BoothArchiveStore
    $entry = if ($saved.draft) { $saved.draft } else { $saved.active }
    return @{
        enabled = $saved.enabled -eq $true
        draft = [bool]$saved.draft
        account_id = if ($entry) { $entry.account_id } else { $site.cloudflare_account_id }
        database_id = $entry.database_id
        host_id = $entry.host_id
        checked_at = $entry.checked_at
        has_credentials = [bool](Read-BoothArchiveProfile $entry)
    }
}

function Start-BoothArchiveCheck([string]$Account, [string]$Database, [string]$Token, [string]$JsonPath) {
    $account = $Account.Trim().ToLowerInvariant()
    $database = $Database.Trim().ToLowerInvariant()
    if ($account -cnotmatch '\A[0-9a-f]{32}\z') { throw 'Enter the 32-character Cloudflare account ID.' }
    if ($database -cnotmatch '\A[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}\z') { throw 'Enter the D1 database UUID.' }
    $saved = Get-BoothArchiveStore
    $prior = if ($saved.draft) { $saved.draft } else { $saved.active }
    $keys = if ($prior.account_id -ceq $account -and $prior.database_id -ceq $database) {
        Read-BoothArchiveProfile $prior
    }
    if (-not $Token) { $Token = $keys.token }
    if (-not $Token -or $Token.Length -gt 2048 -or $Token -match '\s') {
        throw 'Enter the dedicated D1 token for this site.'
    }
    if ($JsonPath) {
        try {
            $file = Get-Item -LiteralPath $JsonPath -ErrorAction Stop
            if ($file.PSIsContainer -or $file.Length -gt 16384) { throw 'Invalid key file.' }
            $keys = Read-JsonFile $file.FullName
            if (@($keys.PSObject.Properties).Count -ne 3) { throw 'Unexpected fields.' }
        } catch { throw 'Choose the original three-key harmoni.secrets.json file.' }
    }
    $hostId = if ($prior.host_id) { $prior.host_id } else { [Guid]::NewGuid().ToString('N') }
    $config = @{
        account_id = $account; database_id = $database; token = $Token
        viewer_origin = "https://$($site.hosts.viewer.hostname)"; host_id = $hostId
    }
    foreach ($name in 'PHRASE_KEY','SNAPSHOT_KEY','RECEIPT_KEY') {
        if ($keys.PSObject.Properties.Name -cnotcontains $name -or $keys.$name -isnot [string] -or
            $keys.$name -notmatch '\A[a-f0-9]{64}\z') {
            throw 'Import all three 32-byte archive keys from harmoni.secrets.json.'
        }
        $config[$name] = $keys.$name.ToLowerInvariant()
    }
    $cipher = ConvertTo-SecureString ($config | ConvertTo-Json -Compress) -AsPlainText -Force | ConvertFrom-SecureString
    $probe = Start-BoothArchiveHelper 'check' $config
    $probe.entry = @{
        account_id = $account; database_id = $database; host_id = $hostId
        secret = $cipher; checked_at = $null
    }
    return $probe
}

function Stop-BoothArchiveCheck($Probe, [switch]$Cancel) {
    if (-not $Probe) { return }
    if ($Cancel) { $Probe.entry = $null }
    if ($Probe.process) {
        try {
            if ($Cancel -and -not $Probe.process.HasExited) { $Probe.process.Kill() }
        } catch [InvalidOperationException] { } catch [ComponentModel.Win32Exception] { }
        finally { $Probe.process.Dispose(); $Probe.process = $null }
    }
    $Probe.result = $null
}

function Receive-BoothArchiveCheck($Probe) {
    if (-not $Probe.result) { return }
    if (-not $Probe.result.IsCompleted) {
        if ($Probe.clock.ElapsedMilliseconds -lt 45000) { return }
        Stop-BoothArchiveCheck $Probe -Cancel
        return @{ ok = $false; error = 'D1 did not respond. Check the connection and try again.' }
    }
    try {
        $text = $Probe.result.GetAwaiter().GetResult()
        $answer = ConvertFrom-Json -InputObject $text -ErrorAction Stop
        if ($answer.ok -is [bool] -and $answer.ok) {
            $Probe.entry.checked_at = [DateTime]::UtcNow.ToString('o')
            return @{ ok = $true }
        }
        if ($answer.error -is [string] -and $answer.error.Length -le 200 -and $answer.error) {
            return @{ ok = $false; error = $answer.error }
        }
    } catch { }
    finally { Stop-BoothArchiveCheck $Probe }
    return @{ ok = $false; error = 'Could not verify D1 access. Check the settings and try again.' }
}

function Save-BoothArchiveDraft($Probe) {
    if (-not $Probe.entry.checked_at) { throw 'Check the archive connection before saving the draft.' }
    $saved = Get-BoothArchiveStore
    $saved.draft = $Probe.entry
    Write-JsonFile (Join-Path $OperatorRoot 'archive-profile.json') $saved
}

function Enable-BoothArchive {
    $saved = Get-BoothArchiveStore
    $entry = if ($saved.draft) { $saved.draft } else { $saved.active }
    $config = Read-BoothArchiveProfile $entry
    if (-not $config -or $config.viewer_origin -ine "https://$($site.hosts.viewer.hostname)") {
        throw 'Check the archive credentials for this booth before enabling.'
    }
    $saved.active = $entry
    $saved.draft = $null
    $saved.enabled = $true
    Write-JsonFile (Join-Path $OperatorRoot 'archive-profile.json') $saved
}

function Disable-BoothArchive {
    $saved = Get-BoothArchiveStore
    $saved.enabled = $false
    Write-JsonFile (Join-Path $OperatorRoot 'archive-profile.json') $saved
}
