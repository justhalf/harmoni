[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Common.ps1')
. (Join-Path $PSScriptRoot 'WebUpdates.ps1')

$controllerMutex = [Threading.Mutex]::new($false, $ControllerMutexName)
try {
    try { $ownsMutex = $controllerMutex.WaitOne(0) }
    catch [Threading.AbandonedMutexException] { $ownsMutex = $true }
    if (-not $ownsMutex) { return }
    $profile = Read-JsonFile $ProfilePath
    if ($null -eq $profile) { return }
    if ($profile.nginx_service -cne 'GpbbHarmoniNginx' -or $profile.connector_service -cne 'GpbbHarmoniConnector') {
        throw 'The installed site profile does not name the dedicated Harmoni services.'
    }

    $instance = [Guid]::NewGuid().ToString('N')
    $runId = $null
    $serviceToken = $null
    $backendProcess = $null
    $captureMutex = [Threading.Mutex]::new($false, "$MutexName-Capture")
    $ownsCapture = $false
    $confirmed = $null
    $phase = 'stopped'
    $startError = $null
    $focusRequest = 0
    $routeResults = $null
    $pendingCommand = $null
    $completedCommand = $null
    $lastCommandId = $null
    $lastCommandError = $null
    $unconfirmed = $null
    $previous = Read-JsonFile $JournalPath
    $backendBase = "http://127.0.0.1:$($profile.backend_port)"
    Write-JsonFile $IdentityPath @{ instance = $instance; process = (Current-ProcessIdentity) }

    function Write-ControllerStep([string]$Step) {
        # The panel can close while a shutdown is saving audio. Progress is
        # optional and must never interrupt the command or its recovery path.
        if (-not $script:progressWriter) { return }
        try {
            $update = @{ identity = $instance; nonce = $reply.nonce; step = $Step }
            $script:progressWriter.WriteLine(($update | ConvertTo-Json -Compress))
            $script:progressWriter.Flush()
        } catch { $script:progressWriter = $null }
    }

    function Write-HealthLog([string]$Event) {
        # Callers supply only controller states and probe outcomes.
        try {
            if ([IO.File]::Exists($HealthLogPath) -and (Get-Item -LiteralPath $HealthLogPath).Length -ge 131072) {
                Move-Item -LiteralPath $HealthLogPath -Destination "$HealthLogPath.previous" -Force
            }
            $time = [DateTimeOffset]::UtcNow.ToOffset([TimeSpan]::FromHours(8)).ToString('yyyy-MM-dd HH:mm:ss')
            [IO.File]::AppendAllText($HealthLogPath, "$time SGT  $Event" + [Environment]::NewLine)
        } catch [IO.IOException] { } catch [UnauthorizedAccessException] { }
    }

    function Set-ResourceJournal([string]$State) {
        $backendIdentity = if ($backendProcess -and -not $backendProcess.HasExited) {
            Current-ProcessIdentity $backendProcess.Id
        } else { $null }
        Write-JsonFile $JournalPath @{
            run_id = $runId
            state = $State
            controller = (Current-ProcessIdentity)
            backend = $backendIdentity
            updated_at = [DateTime]::UtcNow.ToString('o')
            owned_services = @($profile.nginx_service, $profile.connector_service)
            pending_command = if ($State -in @('complete', 'stopped')) { $null } else { $pendingCommand }
        }
        Write-HealthLog "Host $State"
    }

    function Read-Local([string]$Suffix = 'status', $Body = $null) {
        $request = @{
            Uri = "$backendBase/api/local/$Suffix"
            Headers = @{ Authorization = "Bearer $serviceToken" }
            TimeoutSec = 4
            UseBasicParsing = $true
            ErrorAction = 'Stop'
        }
        if ($Body) {
            $request.Method = 'Post'
            $request.ContentType = 'application/json'
            $request.Body = $Body | ConvertTo-Json -Depth 8 -Compress
            $request.TimeoutSec = 60
        }
        Invoke-RestMethod @request
    }

    function Read-Status {
        if (-not $runId) { return $false }
        try {
            $current = Read-Local
            if ($current.run_id -cne $runId -or $null -eq $current.sequence) { return $false }
            if (-not $confirmed -or [long]$current.sequence -ge [long]$confirmed.sequence) {
                $script:confirmed = $current
                return $true
            }
        } catch { }
        return $false
    }

    function Get-PortOwners {
        $ports = @([int]$profile.backend_port, 80, 8080, 8090)
        foreach ($role in @('viewer', 'admin', 'verifier')) {
            $ports += [int]$profile.hosts.$role.port
            $ports += [int]$profile.hosts.$role.local_port
        }
        $listeners = [Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners()
        $busy = @($listeners.Port | Where-Object { $_ -in $ports } | Sort-Object -Unique)
        if (-not $busy.Count) { return }
        $owners = @(Get-NetTCPConnection -State Listen -LocalPort $busy -ErrorAction SilentlyContinue)
        foreach ($port in $busy) {
            $owner = $owners | Where-Object LocalPort -EQ $port | Select-Object -First 1
            [pscustomobject]@{ LocalPort = $port; OwningProcess = $owner.OwningProcess }
        }
    }

    function Test-Route([string]$Origin, [string]$Role) {
        if (-not $runId) { return 'host stopped' }
        try {
            $client = [Net.Http.HttpClient]::new()
            try {
                $client.Timeout = [TimeSpan]::FromSeconds(3)
                $probe = [Guid]::NewGuid().ToString('N')
                $uri = "$Origin/health/probe?probe=$probe"
                $op = $client.GetAsync($uri).GetAwaiter().GetResult()
                if ($op.RequestMessage.RequestUri.AbsoluteUri -cne $uri -or
                    [int]$op.StatusCode -in @(401, 403)) {
                    return 'awaiting verification'
                }
                if ([int]$op.StatusCode -eq 502) { return 'origin unavailable (502)' }
                if ([int]$op.StatusCode -in @(503, 504, 530)) { return "tunnel unavailable ($([int]$op.StatusCode))" }
                if (-not $op.IsSuccessStatusCode) { return 'unavailable' }
                $raw = $op.Content.ReadAsStringAsync().GetAwaiter().GetResult()
                try { $health = $raw | ConvertFrom-Json }
                catch { return 'awaiting verification' }
                if ($health.run_id -cne $runId) { return 'different host run' }
                $release = Read-JsonFile (Join-Path $InstallRoot 'release.json')
                $webRoot = Get-WebUpdateRoot $release $MachineRoot
                $before = Get-ActiveWebRelease $release $webRoot
                $asset = $client.GetStringAsync("$Origin/harmoni-build.json?probe=$probe").GetAwaiter().GetResult() | ConvertFrom-Json
                if ($asset.role -cne $Role) { return 'incorrect web build' }
                # A check can span the switch. Both bundles are still usable.
                if ($release -and -not (Test-WebBuild $asset $before) -and
                    -not (Test-WebBuild $asset (Get-ActiveWebRelease $release $webRoot))) { return 'different web build version' }
                if ($asset.asset -notmatch '^/assets/[A-Za-z0-9._-]+$') { return 'incorrect web asset' }
                $web = $client.GetAsync("$Origin$($asset.asset)").GetAwaiter().GetResult()
                if (-not $web.IsSuccessStatusCode -or $web.Content.Headers.ContentType.MediaType -notmatch 'javascript') {
                    return 'web asset unavailable'
                }
                return 'ready'
            } finally { $client.Dispose() }
        } catch { return 'unavailable' }
    }

    function Test-AdminAuthentication([string]$Origin) {
        $handler = [Net.Http.HttpClientHandler]::new()
        $handler.AllowAutoRedirect = $false
        $client = [Net.Http.HttpClient]::new($handler)
        $client.Timeout = [TimeSpan]::FromSeconds(3)
        try {
            $preferences = Read-JsonFile $PrivateSettings
            $password = ConvertFrom-PrivateValue $preferences.admin_password
            if (-not $password) { return 'sign-in needs attention' }
            $payload = @{ password = $password } | ConvertTo-Json -Compress
            $body = [Net.Http.StringContent]::new($payload, [Text.Encoding]::UTF8, 'application/json')
            $login = $client.PostAsync("$Origin/api/admin/login", $body).GetAwaiter().GetResult()
            if ([int]$login.StatusCode -in @(301, 302, 303, 307, 308, 403)) { return 'awaiting verification' }
            if ([int]$login.StatusCode -eq 401) { return 'sign-in needs attention' }
            if (-not $login.IsSuccessStatusCode) { return 'unavailable' }
            $session = $login.Content.ReadAsStringAsync().GetAwaiter().GetResult() | ConvertFrom-Json
            if (-not $session.token -and -not $session.access_token) { return 'awaiting verification' }
            $token = if ($session.access_token) { $session.access_token } else { $session.token }
            $client.DefaultRequestHeaders.Authorization = [Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', $token)
            try {
                $result = $client.GetAsync("$Origin/api/admin/service-status").GetAwaiter().GetResult()
                if (-not $result.IsSuccessStatusCode) { return 'unavailable' }
                $status = $result.Content.ReadAsStringAsync().GetAwaiter().GetResult() | ConvertFrom-Json
                if ($status.run_id -cne $runId) { return 'different host run' }
                return 'ready'
            } finally {
                try {
                    $empty = [Net.Http.StringContent]::new('')
                    [void]$client.PostAsync("$Origin/api/admin/logout", $empty).GetAwaiter().GetResult()
                } catch { }
            }
        } catch { return 'unavailable' }
        finally { $client.Dispose() }
    }

    function Check-Routes([switch]$LocalOnly, [switch]$DeferHistory, [switch]$WaitForTunnel) {
        $result = [ordered]@{}
        $deadline = [DateTime]::UtcNow.AddSeconds(8)
        foreach ($role in @('admin', 'viewer', 'verifier')) {
            $site = $profile.hosts.$role
            $label = $role.Substring(0,1).ToUpperInvariant() + $role.Substring(1)
            $localOrigin = "http://127.0.0.1:$($site.local_port)"
            $publicOrigin = "https://$($site.hostname)"
            Write-ControllerStep "Checking local $label..."
            $local = Test-Route $localOrigin $role
            if ($role -eq 'admin' -and $local -eq 'ready') { $local = Test-AdminAuthentication $localOrigin }
            $localTime = [DateTime]::UtcNow.ToString('o')
            # A running connector service can still be registering its tunnel.
            # Share one bounded wait across sites. Never repeat a password POST.
            $public = if (-not $LocalOnly) {
                    Write-ControllerStep "Checking public $label..."
                    $probe = Test-Route $publicOrigin $role
                    $waiting = $false
                    while ($WaitForTunnel -and $probe -match '^(unavailable|origin unavailable|tunnel unavailable)' -and
                           [DateTime]::UtcNow -lt $deadline) {
                        if (-not $waiting) {
                            Write-ControllerStep "Waiting for the Cloudflare tunnel to reach $label..."
                            $waiting = $true
                        }
                        Start-Sleep -Milliseconds 750
                        $probe = Test-Route $publicOrigin $role
                    }
                    $probe
                }
                elseif ($routeResults) { $routeResults[$role].public }
                else { 'not probed' }
            if ($role -eq 'admin') {
                if (-not $LocalOnly -and $public -eq 'ready') { $public = Test-AdminAuthentication $publicOrigin }
            }
            if ($LocalOnly) { Write-HealthLog "$role local $local" }
            else { Write-HealthLog "$role local $local, public $public" }
            $publicTime = if (-not $LocalOnly) { [DateTime]::UtcNow.ToString('o') }
                elseif ($routeResults) { $routeResults[$role].public_checked_at }
                else { $null }
            $result[$role] = @{
                local = $local; public = $public
                local_checked_at = $localTime; public_checked_at = $publicTime
            }
        }
        $script:routeResults = $result
        if (-not $DeferHistory) { Save-LocalCheck $result }
        return $result
    }

    function Save-LocalCheck($Routes, [switch]$Clear) {
        if ($OperatorRoot) {
            $marker = Join-Path $OperatorRoot 'local-check.json'
            try {
                if ($Clear) {
                    if ([IO.File]::Exists($marker)) { [IO.File]::Delete($marker) }
                } elseif ($Routes.admin.local -ne 'ready' -or $Routes.viewer.local -ne 'ready' -or $Routes.verifier.local -ne 'ready') {
                    Write-JsonFile $marker @{ failed_at = [DateTime]::UtcNow.ToString('o') }
                } else {
                    Write-JsonFile $marker @{ checked_at = [DateTime]::UtcNow.ToString('o') }
                }
            } catch { Write-HealthLog 'Local check history unavailable' }
        }
    }

    function Stop-OwnedService([string]$Name) {
        $label = if ($Name -eq $profile.nginx_service) { 'nginx' } else { 'the Cloudflare connector' }
        try {
            $service = Get-Service -Name $Name -ErrorAction Stop
            if ($service.Status -eq 'Stopped') { return }
            Write-ControllerStep "Waiting for $label to stop..."
            Stop-HarmoniService $service
        } catch {
            Write-HealthLog "Stop unconfirmed for $label"
            throw "Could not confirm that $label stopped. Keep this PC on."
        }
    }

    function Start-PublicConnector {
        Write-ControllerStep 'Waiting for the Cloudflare connector to start...'
        $service = Get-Service -Name $profile.connector_service -ErrorAction SilentlyContinue
        try {
            if (-not $service) { throw 'Dedicated connector is missing.' }
            if ($service.Status -eq 'Stopped') { $service.Start() }
            $service.WaitForStatus('Running', [TimeSpan]::FromSeconds(10))
            $script:startError = $null
        } catch {
            $script:startError = 'The public connector could not start. Local Admin is available. Retry the public connector after checking its configuration.'
        }
    }

    function Release-Capture {
        if ($ownsCapture) {
            $captureMutex.ReleaseMutex()
            $script:ownsCapture = $false
        }
    }

    function Stop-OwnedRuntime {
        if ($backendProcess -and -not $backendProcess.HasExited) {
            Write-ControllerStep 'Waiting for the audio server to stop...'
            # runtime.py treats EOF as a graceful shutdown. Windows PowerShell
            # 5.1 can prefix the first text command with a UTF-8 byte order mark.
            try { $backendProcess.StandardInput.Close() }
            catch [IO.IOException] {
                if (-not $backendProcess.HasExited) { throw 'The runtime has not acknowledged its exit.' }
            }
            if (-not $backendProcess.WaitForExit(25000)) { throw 'The runtime is still closing audio. Keep the booth PC on.' }
        }
        Release-Capture
    }

    function Start-Host([switch]$LocalOnly) {
        if ($phase -eq 'running') { return }
        if ($phase -notin @('stopped', 'complete', 'interrupted')) { throw 'Recover the previous run before starting a new one.' }
        if ($previous -and (Test-ProcessIdentity $previous.backend)) {
            throw 'The previous runtime is still closing audio. Keep the PC on and retry after it exits.'
        }
        Write-ControllerStep 'Checking for other programs using Harmoni ports...'
        $listener = @(Get-PortOwners)
        if ($listener.Count) {
            $ports = ($listener | ForEach-Object {
                if ($_.OwningProcess) { "$($_.LocalPort) (PID $($_.OwningProcess))" }
                else { "$($_.LocalPort)" }
            }) -join ', '
            throw "An existing listener owns $ports. Ask the maintainer to identify it. Harmoni left it running."
        }
        Write-ControllerStep 'Checking Windows services...'
        foreach ($name in @($profile.nginx_service, $profile.connector_service)) {
            if ((Get-Service -Name $name).Status -ne 'Stopped') { throw "The dedicated $name service is already running." }
        }
        $watchdog = Get-ScheduledTask -TaskName 'GPBB Harmoni orphan cleanup' -ErrorAction SilentlyContinue
        if (-not $watchdog -or $watchdog.State -eq 'Disabled') { throw 'The Harmoni cleanup task needs installation repair.' }
        $nginxConfig = Join-Path $MachineRoot 'nginx/nginx.conf'
        if (-not (Test-Path -LiteralPath $nginxConfig -PathType Leaf)) { throw 'The installed nginx configuration needs maintenance.' }

        try { $script:ownsCapture = $captureMutex.WaitOne(0) }
        catch [Threading.AbandonedMutexException] { $script:ownsCapture = $true }
        if (-not $ownsCapture) { throw 'Close booth settings or Configure audio input before starting.' }
        try {
            Write-ControllerStep 'Checking booth settings and recording access...'
            $preferences = Read-JsonFile $PrivateSettings
            $recordings = $null
            if (-not $LocalOnly) {
                $recordings = Get-RecordingDirectory $profile $preferences
                Assert-RecordingDirectory $recordings
            }
            $values = @{
                ADMIN_PASSWORD = Read-ProfilePrivateValue $preferences.admin_password
                HARMONI_JWT_SECRET = Read-ProfilePrivateValue $preferences.signing_secret
                SONIOX_API_KEY = Read-ProfilePrivateValue $preferences.soniox_key
                SONIOX_REGION = if ($preferences.soniox_region) { $preferences.soniox_region } else { $profile.soniox_region }
                HARMONI_DATA_DIR = Join-Path $OperatorRoot 'data'
                HARMONI_RECORDINGS_DIR = $recordings
                HARMONI_AUDIO_DEVICE = ($preferences.audio_device | ConvertTo-Json -Compress)
                PYTHONUTF8 = '1'
                PATH = (Join-Path $InstallRoot 'tools') + ';' + $env:PATH
            }
            if ($values.SONIOX_REGION -cnotin @('jp','eu','us','in')) {
                throw 'Open Maintenance > Set access and select the Soniox region for your project key.'
            }
            if (-not $values.ADMIN_PASSWORD -or -not $values.SONIOX_API_KEY -or
                ($preferences.signing_secret -and -not $values.HARMONI_JWT_SECRET)) {
                throw 'Open Maintenance and save the booth access settings for this Windows profile before starting.'
            }
            if (-not $LocalOnly) { Write-ControllerStep 'Checking the audience passphrase...' }
            if (-not $LocalOnly -and (Read-BoothAudienceAccess $preferences).state -ne 'ready') {
                throw 'Open Maintenance > Audience passphrase and save a replacement before starting.'
            }
            if (-not $env:HARMONI_INVITATION_KEYS) {
                if (-not $preferences.invitation_key) {
                    $preferences | Add-Member -NotePropertyName invitation_key -NotePropertyValue (New-PrivateInvitationKey) -Force
                    Write-JsonFile $PrivateSettings $preferences
                }
                $values.HARMONI_INVITATION_KEY = Read-ProfilePrivateValue $preferences.invitation_key
                if (-not $values.HARMONI_INVITATION_KEY) {
                    throw 'Open Maintenance and save the booth access settings to restore the Verifier invitation key for this Windows profile.'
                }
            }
            $values.HARMONI_VERIFIER_ORIGIN = "https://$($profile.hosts.verifier.hostname)"
        } catch {
            Release-Capture
            throw
        }
        $script:runId = [Guid]::NewGuid().ToString('N')
        $script:lastCommandId = $null
        $script:lastCommandError = $null
        $script:unconfirmed = $null
        $script:serviceToken = [Guid]::NewGuid().ToString('N') + [Guid]::NewGuid().ToString('N')
        $script:confirmed = $null
        $script:pendingCommand = $null
        $script:completedCommand = $null
        $script:phase = 'starting'
        $script:routeResults = $null
        $script:startError = $null
        $values.HARMONI_RUN_ID = $runId
        $values.HARMONI_LOCAL_TOKEN = $serviceToken
        $probePath = $null
        try {
            if ($LocalOnly) {
                # A first-run probe must not reconcile a real service day or contact the archive.
                $probeRoot = [IO.Path]::GetFullPath($OperatorRoot).TrimEnd('\')
                $probePath = Join-Path $probeRoot ("local-probe-" + $runId)
                $values.HARMONI_DATA_DIR = Join-Path $probePath 'data'
                $values.HARMONI_RECORDINGS_DIR = Join-Path $probePath 'recordings'
                $values.HARMONI_ARCHIVE_URL = ''
                $values.HARMONI_ARCHIVE_MAINTENANCE_URL = ''
                $values.HARMONI_LOCAL_PROBE = '1'
            }
            Write-ControllerStep 'Starting the audio server...'
            Set-ResourceJournal 'starting'
            $server = Join-Path $InstallRoot 'server'
            $start = [Diagnostics.ProcessStartInfo]::new($PythonPath, ('"{0}" {1}' -f (Join-Path $server 'runtime.py'), $profile.backend_port))
            $start.WorkingDirectory = $server
            $start.UseShellExecute = $false
            $start.CreateNoWindow = $true
            $start.RedirectStandardInput = $true
            $start.RedirectStandardOutput = $true
            $start.RedirectStandardError = $true
            foreach ($key in $values.Keys) { $start.EnvironmentVariables[$key] = [string]$values[$key] }
            $script:backendProcess = [Diagnostics.Process]::Start($start)
            $backendProcess.BeginOutputReadLine()
            $backendProcess.BeginErrorReadLine()
            Set-ResourceJournal 'starting'
            Write-ControllerStep 'Waiting for the audio server to respond...'
            $deadline = [DateTime]::UtcNow.AddSeconds(30)
            while ([DateTime]::UtcNow -lt $deadline -and -not $backendProcess.HasExited) {
                if (Read-Status) { break }
                Start-Sleep -Milliseconds 200
            }
            if ($backendProcess.HasExited) { throw 'The local runtime exited during startup. Check Diagnostics > View recent logs.' }
            if (-not $confirmed) { throw 'The local runtime did not respond within 30 seconds. Retry the local test.' }
            Write-HealthLog 'Runtime ready. Starting local sites'
            Write-ControllerStep 'Waiting for nginx to start...'
            $webService = Get-Service -Name $profile.nginx_service
            try {
                $webService.Start()
                $webService.WaitForStatus('Running', [TimeSpan]::FromSeconds(10))
            } finally { $webService.Dispose() }
            # The service wrapper can report Running before nginx binds its ports.
            Write-ControllerStep 'Waiting for nginx to accept local connections...'
            $deadline = [DateTime]::UtcNow.AddSeconds(5)
            do {
                $ports = [Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners().Port
                if ($profile.hosts.admin.local_port -in $ports -and $profile.hosts.viewer.local_port -in $ports -and
                    $profile.hosts.verifier.local_port -in $ports) { break }
                Start-Sleep -Milliseconds 100
            } while ([DateTime]::UtcNow -lt $deadline)
            $localRoutes = Check-Routes -LocalOnly -DeferHistory:$LocalOnly
            $failedSites = foreach ($role in @('Viewer', 'Admin', 'Verifier')) {
                if ($localRoutes[$role].local -ne 'ready') { "$role - $($localRoutes[$role].local)" }
            }
            if ($failedSites) { throw "Local sites need attention. $($failedSites -join '. ')." }
            if ($LocalOnly) {
                Stop-OwnedRuntime
                Stop-OwnedService $profile.nginx_service
                Set-ResourceJournal 'stopped'
                $script:phase = 'stopped'
                $script:runId = $null
                $script:confirmed = $null
                # A temporary run only passes once it has also shut down cleanly.
                Save-LocalCheck $localRoutes
                return
            }
            Set-ResourceJournal 'running'
            Start-PublicConnector
            $script:phase = 'running'
            [void](Check-Routes -WaitForTunnel:(-not $startError))
        }
        catch {
            $script:startError = $_.Exception.Message
            try {
                Stop-OwnedService $profile.connector_service
                Stop-OwnedRuntime
                Stop-OwnedService $profile.nginx_service
                Set-ResourceJournal 'stopped'
                $script:phase = 'stopped'
                $script:runId = $null
            }
            catch {
                $script:phase = 'recovery'
                Set-ResourceJournal 'recovery'
            }
            throw $script:startError
        } finally {
            if ($LocalOnly -and $probePath -and $phase -eq 'stopped') {
                $probe = Get-Item -LiteralPath $probePath -Force -ErrorAction SilentlyContinue
                if ($probe -and $probe.Parent.FullName -eq $probeRoot -and $probe.Name -cmatch '^local-probe-[a-f0-9]{32}$' -and
                    -not ($probe.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                    Remove-Item -LiteralPath $probe.FullName -Recurse -Force -ErrorAction SilentlyContinue
                }
                $script:confirmed = $null
            }
        }
    }

    function Test-CommandReceipt($Request, $Receipt) {
        # Export receipts identify the target service but omit the run snapshot.
        return $Receipt.command_id -ceq $Request.command_id -and $Receipt.service_id -ceq $Request.service_id -and
            ($Request.command -eq 'retry_export' -or $Receipt.run_id -ceq $Request.run_id) -and
            ($Receipt.status -ceq 'acknowledged' -or
                ($Request.command -eq 'emergency_end' -and $Receipt.status -ceq 'accepted' -and $Receipt.requires_drain))
    }

    function Resolve-Command($Request) {
        try { $receipt = Read-Local 'commands' $Request }
        catch {
            if ($_.Exception.Response -and [int]$_.Exception.Response.StatusCode -in @(400, 403, 404, 409, 422)) {
                if ($pendingCommand.command_id -eq $Request.command_id) { $script:pendingCommand = $null }
                throw 'The host or service changed. Check the current state before trying again.'
            }
            # A missing response is not consent to issue another command.
            try { $receipt = Read-Local ("commands/" + $Request.command_id) }
            catch { $receipt = $null }
        }
        if (Test-CommandReceipt $Request $receipt) { return $receipt }
        $script:unconfirmed = $Request
        $script:missingReceipts = 0
        throw 'Checking the command outcome. Keep this PC on.'
    }

    function Request-Export($Payload) {
        if ($phase -ne 'running' -or -not (Read-Status) -or $Payload.run_id -cne $runId -or
            [long]$Payload.expected_sequence -ne [long]$confirmed.sequence -or
            $Payload.command_id -notmatch '^[a-f0-9]{32}$' -or -not $Payload.service_id) {
            throw 'The host or service changed. Review the current recording before retrying.'
        }
        $eligible = @($confirmed.recording_outcomes | Where-Object {
            $_.service_id -ceq $Payload.service_id -and $_.retryable
        })
        if ($eligible.Count -ne 1) { throw 'The selected recording is no longer available for retry.' }
        $response = Resolve-Command @{
            command = 'retry_export'; command_id = $Payload.command_id
            run_id = $runId; service_id = $Payload.service_id; expected_sequence = $Payload.expected_sequence
        }
        if ($response.status -notin @('acknowledged', 'accepted')) { throw 'Check the recording before retrying export.' }
    }

    function Assert-ShutdownRecordings {
        Write-ControllerStep 'Verifying saved recordings...'
        if (-not (Read-Status) -or $confirmed.service_id -cne $pendingCommand.service_id -or
            $confirmed.local_safe -isnot [bool] -or -not $confirmed.local_safe) {
            throw 'Recording export is pending or needs recovery. Keep the booth PC on.'
        }
        if ($pendingCommand.command -eq 'cancel_start' -and
            ($confirmed.state -cne 'standby' -or $confirmed.sequence -ne $pendingCommand.expected_sequence)) {
            throw 'The service changed during shutdown. Check the booth before continuing.'
        }
    }

    function Confirm-Stop($Payload, [string]$Command) {
        Write-ControllerStep 'Checking the current service...'
        if ($phase -eq 'recovery' -and $pendingCommand -and $Command -ne 'drain') {
            throw 'A shutdown is already pending. Continue recovery for the original request.'
        }
        if ($phase -notin @('running', 'recovery') -or ($Command -eq 'drain' -and $phase -ne 'recovery') -or
            -not (Read-Status) -or $Payload.run_id -cne $runId -or $null -eq $Payload.expected_sequence -or
            [long]$Payload.expected_sequence -ne [long]$confirmed.sequence) {
            throw 'The host or service changed while this dialog was open. Review fresh status and try again.'
        }
        if ($Payload.service_id -cne $confirmed.service_id -or
            ($Command -eq 'drain' -and $pendingCommand -and
                ($pendingCommand.run_id -cne $runId -or $pendingCommand.service_id -cne $confirmed.service_id))) {
            throw 'The host or service changed while this dialog was open. Review fresh status and try again.'
        }
        $resumeEmergency = $Command -eq 'drain' -and $pendingCommand.command -eq 'emergency_end'
        $live = $confirmed.state -in @('starting', 'live', 'reconnecting', 'ending')
        if ($Command -eq 'emergency_end') {
            if (-not $live -or $Payload.service_id -cne $confirmed.service_id) { throw 'The named service is no longer active.' }
            $routes = Check-Routes
            if ($routes.admin.local -ne 'unavailable' -or $routes.admin.public -notmatch '^(unavailable|origin unavailable|tunnel unavailable)') {
                throw 'At least one Admin route can still be checked. Open Admin to end the service.'
            }
        } elseif ($live -and -not $resumeEmergency) { throw 'End the live service in Admin before stopping Harmoni.' }
        if ($Command -eq 'cancel_start' -and ($confirmed.state -cne 'standby' -or $null -ne $confirmed.service_id)) {
            throw 'A service has started. Review the current service before stopping Harmoni.'
        }
        if ($Payload.command_id -notmatch '^[a-f0-9]{32}$') { throw 'This stop request has an invalid command ID.' }

        if ($resumeEmergency) {
            Write-ControllerStep 'Checking the interrupted service...'
            $outcome = Read-Local ("commands/" + $pendingCommand.command_id)
            if (-not (Test-CommandReceipt $pendingCommand $outcome)) {
                throw 'The stop receipt did not match this request. Keep this PC on.'
            }
        } else {
            $request = @{
                command = $Command
                run_id = $runId
                expected_sequence = $Payload.expected_sequence
                service_id = $Payload.service_id
                command_id = $Payload.command_id
                public_admin_failed = ($Command -eq 'emergency_end')
                local_admin_failed = ($Command -eq 'emergency_end')
            }
            if ($Command -ne 'drain' -or $pendingCommand.command -notin @('cancel_start', 'close_day', 'skip_ku2')) {
                $script:pendingCommand = $request
            }
            Set-ResourceJournal 'running'
            $step = switch ($Command) {
                'cancel_start' { 'Stopping the server before KU1...' }
                'emergency_end' { 'Ending the service and saving audio...' }
                'drain' { 'Finishing the recording export...' }
                default { 'Closing the service day and saving recordings...' }
            }
            Write-ControllerStep $step
            $outcome = Resolve-Command $request
        }
        if ($pendingCommand.command -eq 'emergency_end' -and (
            ($outcome.status -ceq 'accepted' -and $outcome.requires_drain) -or
            ($resumeEmergency -and $outcome.status -ceq 'acknowledged' -and -not $confirmed.local_safe))) {
            $script:phase = 'recovery'
            Set-ResourceJournal 'recovery'
            Stop-OwnedService $profile.connector_service
            Write-ControllerStep 'Checking the interrupted recording...'
            if (-not (Read-Status) -or $pendingCommand.service_id -cne $confirmed.service_id) {
                throw 'The service needs a fresh local check before the interrupted recording can drain.'
            }
            $drain = @{
                command = 'drain'
                run_id = $runId
                expected_sequence = $confirmed.sequence
                service_id = $pendingCommand.service_id
                command_id = [Guid]::NewGuid().ToString('N')
                resume_command_id = $pendingCommand.command_id
            }
            Write-ControllerStep 'Finishing the interrupted recording...'
            $outcome = Resolve-Command $drain
        }
        if ($outcome.status -cne 'acknowledged') { throw 'The stop command outcome is pending. Verify fresh status before retrying.' }
        $script:phase = 'saving'
        try {
            # The controller talks directly to the runtime. Keep it available
            # for an explicit drain if either wrapper cannot confirm its stop.
            $failures = @()
            try { Stop-OwnedService $profile.connector_service } catch { $failures += $_.Exception.Message }
            Assert-ShutdownRecordings
            try { Stop-OwnedService $profile.nginx_service } catch { $failures += $_.Exception.Message }
            if ($failures) { throw ($failures -join ' ') }
            Assert-ShutdownRecordings
            if (-not $backendProcess -or $backendProcess.HasExited) {
                throw 'The audio server exited before shutdown was requested. Keep this PC on.'
            }
            Stop-OwnedRuntime
            if (-not $backendProcess.HasExited -or $backendProcess.ExitCode -ne 0) {
                throw 'The audio server did not shut down cleanly. Keep this PC on.'
            }
            Write-ControllerStep 'Checking that all Harmoni connections have closed...'
            foreach ($name in @($profile.connector_service, $profile.nginx_service)) {
                if ((Get-Service -Name $name -ErrorAction Stop).Status -ne 'Stopped') {
                    throw 'A Harmoni Windows service is still running. Keep this PC on.'
                }
            }
            if (@(Get-PortOwners).Count -ne 0) { throw 'A port is still listening. Check component status before shutting down.' }
            # Recovery drains preserve the original intent. Only a verified
            # pre-service stop returns to setup without completing a KU day.
            $destination = if ($pendingCommand.command -eq 'cancel_start') { 'stopped' } else { 'complete' }
            Set-ResourceJournal $destination
        } catch {
            # Preserve the original closure identity. An exited runtime can
            # no longer supply a fresh recording check and must fail closed.
            $script:phase = 'recovery'
            if ($backendProcess -and $backendProcess.HasExited) { Check-ExitedRuntime }
            else { Set-ResourceJournal 'recovery' }
            throw
        }
        if ($destination -eq 'stopped') {
            $script:completedCommand = $null
            $script:confirmed = $null
            $script:previous = $null
            $script:startError = $null
            $script:routeResults = $null
        } else {
            $script:completedCommand = $pendingCommand.command
        }
        $script:pendingCommand = $null
        $script:phase = $destination
        $script:runId = $null
        $script:serviceToken = $null
    }

    function Check-ExitedRuntime {
        if ($phase -in @('running', 'saving', 'recovery') -and $backendProcess -and $backendProcess.HasExited) {
            $script:phase = 'interrupted'
            if ($unconfirmed) {
                $script:unconfirmed = $null
                $script:lastCommandError = 'The host exited before confirming the request. Check the recording before restarting.'
            }
            Release-Capture
            try { Stop-OwnedService $profile.connector_service } catch { }
            try { Stop-OwnedService $profile.nginx_service } catch { }
            Set-ResourceJournal 'interrupted'
        }
    }

    function Get-ControllerStatus {
        $fresh = $false
        Check-ExitedRuntime
        if ($runId -and $phase -notin @('complete', 'stopped')) {
            $fresh = Read-Status
        } elseif ($previous -and $previous.state -in @('starting', 'running', 'recovery') -and -not $confirmed) {
            $phase = 'interrupted'
        }
        if ($fresh -and $unconfirmed -and $unconfirmed.run_id -ceq $runId) {
            try {
                $receipt = Read-Local ("commands/" + $unconfirmed.command_id)
                $script:missingReceipts = 0
                if (Test-CommandReceipt $unconfirmed $receipt) {
                    # Keep an interrupted shutdown visible for explicit completion.
                    if ($unconfirmed.command -ne 'retry_export') {
                        $script:phase = 'recovery'
                        Set-ResourceJournal 'recovery'
                    }
                    $script:lastCommandError = $null
                    $script:unconfirmed = $null
                }
            } catch {
                if ($_.Exception.Response -and [int]$_.Exception.Response.StatusCode -eq 404) {
                    $script:missingReceipts += 1
                    if ($missingReceipts -ge 3) {
                        $script:lastCommandError = 'No command receipt found. Check the service and recording status before retrying.'
                        if ($pendingCommand.command_id -ceq $unconfirmed.command_id) { $script:pendingCommand = $null }
                        $script:unconfirmed = $null
                    }
                } else { $script:missingReceipts = 0 }
                Write-HealthLog 'Command receipt unavailable'
            }
        }
        @{
            phase = $phase
            fresh = $fresh
            snapshot = $confirmed
            error = $startError
            focus_request = $focusRequest
            routes = $routeResults
            pending_command = $pendingCommand
            completed_command = $completedCommand
            last_command_id = $lastCommandId
            last_command_error = $lastCommandError
            # Windows PowerShell 5.1 serializes an empty pipeline as {}. Send
            # JSON null explicitly when the panel has no receipt to wait for.
            checking_command_id = if ($unconfirmed) { $lastCommandId } else { $null }
            checking_command = if ($unconfirmed) { $unconfirmed.command } else { $null }
        }
    }

    function Test-IdleController {
        return $phase -in @('stopped','complete') -and -not $ownsCapture -and
            -not $unconfirmed -and -not $pendingCommand -and
            (-not $backendProcess -or $backendProcess.HasExited) -and
            -not (Test-ProcessIdentity $previous.backend)
    }

    Add-Type -AssemblyName System.Net.Http
    $security = [IO.Pipes.PipeSecurity]::new()
    $security.SetAccessRuleProtection($true, $false)
    $networkSid = [Security.Principal.SecurityIdentifier]::new('S-1-5-2')
    $security.AddAccessRule([IO.Pipes.PipeAccessRule]::new($networkSid, 'FullControl', 'Deny'))
    $security.AddAccessRule([IO.Pipes.PipeAccessRule]::new($Sid, 'ReadWrite', 'Allow'))
    $security.AddAccessRule([IO.Pipes.PipeAccessRule]::new($Sid, 'FullControl', 'Allow'))

    while ($true) {
        $pipe = [IO.Pipes.NamedPipeServerStream]::new($PipeName, 'InOut', 1, 'Byte', 'Asynchronous', 4096, 16384, $security)
        try {
            $waiting = $pipe.BeginWaitForConnection($null, $null)
            while (-not $waiting.AsyncWaitHandle.WaitOne(750)) {
                Check-ExitedRuntime
            }
            $pipe.EndWaitForConnection($waiting)
            $reader = [IO.StreamReader]::new($pipe, [Text.UTF8Encoding]::new($false), $false, 1024, $true)
            $writer = [IO.StreamWriter]::new($pipe, [Text.UTF8Encoding]::new($false), 1024, $true)
            $line = $reader.ReadLineAsync()
            if (-not $line.Wait(1600) -or $line.Result.Length -gt 8192) { continue }
            $request = $line.Result | ConvertFrom-Json
            if ($request.identity -cne $instance -or $request.nonce -notmatch '^[a-f0-9]{32}$') { continue }
            $reply = @{ identity = $instance; nonce = $request.nonce; ok = $true }
            # Older clients consume exactly one line. Stream steps only to
            # callers that explicitly opt in, on this request's existing pipe.
            if ($request.progress -is [bool] -and $request.progress) { $progressWriter = $writer }
            $isCommand = $request.action -in @('retry_export', 'cancel_start', 'close_day', 'skip_ku2', 'drain', 'emergency_end')
            try {
                if ($isCommand) {
                    if ($unconfirmed) { throw 'Checking the prior command outcome. Keep this PC on.' }
                    $lastCommandId = $request.payload.command_id
                    $lastCommandError = $null
                }
                $reply.data = switch -Exact ($request.action) {
                    'status' { Get-ControllerStatus }
                    'retire_if_idle' {
                        if (-not (Test-IdleController)) { throw 'Finish the current run before updating Harmoni.' }
                        @{ retiring = $true }
                    }
                    'focus' {
                        $focusRequest += 1
                        Get-ControllerStatus
                    }
                    'start' { Start-Host; Write-ControllerStep 'Confirming host status...'; Get-ControllerStatus }
                    'local_routes' {
                        # An aborted retest must not leave a green check from a prior run.
                        if ($phase -in @('complete','stopped','running')) { Save-LocalCheck -Clear }
                        if ($phase -in @('complete','stopped')) { $routeResults = $null }
                        if ($phase -eq 'complete') {
                            # The isolated test must preserve the previous production results.
                            $priorSnapshot = $confirmed
                            $priorCommand = $completedCommand
                            try { Start-Host -LocalOnly }
                            finally {
                                if ($phase -eq 'stopped') {
                                    $phase = 'complete'
                                    $confirmed = $priorSnapshot
                                    $completedCommand = $priorCommand
                                    Set-ResourceJournal 'complete'
                                }
                            }
                        } elseif ($phase -eq 'stopped' -and $previous.state -notin @('starting','running','recovery')) {
                            Start-Host -LocalOnly
                        } elseif ($phase -eq 'running') {
                            [void](Check-Routes -LocalOnly)
                        } else { throw 'Finish the previous run before testing local sites.' }
                        Get-ControllerStatus
                    }
                    'retry_export' { Request-Export $request.payload; Get-ControllerStatus }
                    'routes' {
                        if ($phase -ne 'running' -or -not $runId) {
                            throw 'Choose Start server to check public sites, or choose Maintenance > Test locally.'
                        }
                        [void](Check-Routes)
                        Get-ControllerStatus
                    }
                    'retry_connector' {
                        if ($phase -ne 'running' -or -not (Read-Status)) { throw 'Check the current booth run before retrying the public connector.' }
                        Start-PublicConnector
                        [void](Check-Routes -WaitForTunnel:(-not $startError))
                        Get-ControllerStatus
                    }
                    'cancel_start' { Confirm-Stop $request.payload 'cancel_start'; Get-ControllerStatus }
                    'close_day' { Confirm-Stop $request.payload 'close_day'; Get-ControllerStatus }
                    'skip_ku2' { Confirm-Stop $request.payload 'skip_ku2'; Get-ControllerStatus }
                    'drain' { Confirm-Stop $request.payload 'drain'; Get-ControllerStatus }
                    'emergency_end' { Confirm-Stop $request.payload 'emergency_end'; Get-ControllerStatus }
                    default { throw 'Unsupported Harmoni controller action.' }
                }
            }
            catch {
                $reply.ok = $false
                $reply.message = $_.Exception.Message
                if ($request.action -eq 'local_routes') {
                    Save-LocalCheck $null
                    Write-HealthLog 'Local check failed'
                }
                if ($isCommand -and $request.payload.command_id -ceq $lastCommandId) { $lastCommandError = $reply.message }
            }
            $writer.WriteLine(($reply | ConvertTo-Json -Depth 12 -Compress))
            $writer.Flush()
            if ($request.action -eq 'retire_if_idle' -and $reply.ok -and $reply.data.retiring) { break }
        }
        catch [IO.IOException] { }
        catch [ArgumentException] { }
        finally { $progressWriter = $null; $pipe.Dispose() }
    }
}
finally {
    if ($ownsMutex) {
        if ($captureMutex) {
            Release-Capture
            $captureMutex.Dispose()
        }
        Remove-Item -LiteralPath $IdentityPath -ErrorAction SilentlyContinue
        $controllerMutex.ReleaseMutex()
    }
    $controllerMutex.Dispose()
}
