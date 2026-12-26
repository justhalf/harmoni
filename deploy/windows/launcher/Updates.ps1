. (Join-Path $PSScriptRoot 'WebUpdates.ps1')
. (Join-Path $PSScriptRoot 'ComponentLayout.ps1')
. (Join-Path $PSScriptRoot 'ComponentPlan.ps1')

function Test-NewerRelease([string]$Current, [string]$Tag) {
    $number = '(?:0|[1-9][0-9]{0,7})'
    $pattern = "($number\.$number\.$number)"
    if ($tag -cnotmatch "\Av?$pattern\z") { throw 'The GitHub release tag is not a supported version.' }
    $latest = [version]$Matches[1]
    if ([string]$Current -match "\Av?$pattern(-[a-z0-9.-]+)?\z") {
        $installed = [version]$Matches[1]
        return $latest -gt $installed -or ($latest -eq $installed -and [bool]$Matches[2])
    } elseif ([string]$Current -notmatch '^(pilot|pr-candidate(-[a-zA-Z0-9.-]+)?)$') {
        throw 'Cannot compare the installed version. Check About Harmoni.'
    }
    return $true
}

function Get-HarmoniUpdate($Active, $Release, $Base = $null) {
    if (-not $Release -or $Release.draft -or $Release.prerelease) {
        return @{ state = 'empty'; message = 'No stable Windows release has been published yet.' }
    }
    $tag = [string]$Release.tag_name
    $HostHash = $Base.host_hash
    $current = $Active.version
    $newer = Test-NewerRelease $current $tag
    $currentResult = @{ state = 'current'; version = $tag; message = 'You are up to date.' }
    $recover = Test-WebRecovery $Base $Active $tag
    $panelCurrent = $Base.panel_version -and -not (Test-NewerRelease $Base.panel_version $tag)
    if ($Active.incomplete -and -not $recover -and (-not $newer -or $panelCurrent)) {
        throw 'Website files are missing. A matching or newer release is required.'
    }
    if ($panelCurrent -and -not $recover) { return $currentResult }
    # If websites switched first, a restart or declined Windows prompt
    # must not hide a pending panel update from the same release.
    if (-not $newer -and -not $recover -and ($tag -cne $current -or -not $Base.parts -or
        -not (Test-NewerRelease $Base.version $tag))) { return $currentResult }
    # Compare this PC with the target release, including any skipped versions.
    # A compatible website bundle can switch live. Other updates must use
    # one consistent target release, even when the booth skipped a version.
    $webName = "GPBB-Harmoni-Web-$tag-$HostHash.zip"
    $web = $HostHash -cmatch '\A[a-f0-9]{64}\z' -and $Release.assets.name -ccontains $webName
    if ($recover -and -not $web) {
        throw 'The matching website package is unavailable. Check again later.'
    }
    if (-not $panelCurrent -and $Base) {
        $plan = Get-HarmoniPartPlan $Base $Release
        if ($plan -and ($newer -or ($plan.changed.Count -eq 1 -and $plan.changed[0] -ceq 'panel'))) {
            $plan.active_web_hash = if (-not $Active.incomplete) { $Active.web_hash }
            return $plan
        }
    }
    if (-not $newer -and -not $recover) { return $currentResult }
    $expected = if ($web) { $webName } else { "GPBB-Harmoni-Setup-$tag-win-x64.exe" }
    $kind = if ($web) { 'web' } else { 'host' }
    $limit = if ($web) { 64MB } else { 1GB }
    $assets = @($Release.assets | Where-Object { $_.name -ceq $expected })
    $uri = "https://github.com/justhalf/harmoni/releases/download/$tag/$expected"
    if ($assets.Count -ne 1 -or $assets[0].state -ne 'uploaded' -or $assets[0].browser_download_url -cne $uri) {
        throw 'The latest release has no verified matching package yet.'
    }
    $asset = $assets[0]
    if ($asset.digest -notmatch '\Asha256:([a-f0-9]{64})\z' -or [long]$asset.size -le 0 -or [long]$asset.size -gt $limit) {
        throw 'The GitHub package has no valid size or SHA-256 digest. Try again later.'
    }
    return @{ state = 'available'; kind = $kind; host_hash = $HostHash; version = $tag; url = $uri; filename = $expected
        size = [long]$asset.size; hash = $Matches[1]; message = "Harmoni $tag is available." }
}

function Get-HarmoniLatestRelease {
    $headers = @{ 'User-Agent' = 'GPBB-Harmoni-Control-Panel'; Accept = 'application/vnd.github+json' }
    try {
        $releaseData = Invoke-RestMethod -Uri 'https://api.github.com/repos/justhalf/harmoni/releases/latest' -Headers $headers -TimeoutSec 12 -UseBasicParsing -MaximumRedirection 0 -ErrorAction Stop
    } catch {
        if ($_.Exception.Response -and [int]$_.Exception.Response.StatusCode -eq 404) { return }
        if ($_.Exception.Response -and [int]$_.Exception.Response.StatusCode -in @(403,429)) { throw 'GitHub temporarily limited update checks. Try again later.' }
        throw 'Could not reach GitHub. Check your connection and try again.'
    }
    return $releaseData
}

function Request-HarmoniUpdate($Active, $Base = $null) {
    Get-HarmoniUpdate $Active (Get-HarmoniLatestRelease) $Base
}

function Assert-HarmoniDownload($Update, [IO.Stream]$Stream) {
    if ($Stream.Length -ne $Update.size) { throw 'Incomplete download. Please try again.' }
    $hasher = [Security.Cryptography.SHA256]::Create()
    try {
        $Stream.Position = 0
        $actual = [BitConverter]::ToString($hasher.ComputeHash($Stream)).Replace('-', '')
        if ($actual -ine $Update.hash) { throw 'The download failed the SHA-256 check. Nothing was installed.' }
    } finally { $hasher.Dispose() }
}

function Save-HarmoniUpdate($Update, $Progress, [Parameter(Mandatory)][string]$Folder) {
    Add-Type -AssemblyName System.Net.Http
    if ($Progress.cancelled) { throw 'Download cancelled.' }
    $total = if ($Progress.total) { [long]$Progress.total } else { [long]$Update.size }
    $Progress.item = $Update.part
    if ([IO.File]::GetAttributes($folder) -band [IO.FileAttributes]::ReparsePoint) {
        throw 'Unexpected link in the update cache.'
    }
    $file = Join-Path $folder $Update.filename
    # Reopen the panel or retry a partial batch without paying for the same
    # download twice. Never rely on the cache directory name for integrity.
    if ([IO.File]::Exists($file)) {
        if ([IO.File]::GetAttributes($file) -band [IO.FileAttributes]::ReparsePoint) {
            throw 'Unexpected link in the update cache.'
        }
        $cached = [IO.File]::Open($file, 'Open','Read','Read')
        try {
            Assert-HarmoniDownload $Update $cached
            $Progress.percent = [int](100 * ([long]$Progress.offset + $cached.Length) / $total)
            return $file
        } catch { } # Replace a corrupt cached file with a fresh, verified copy.
        finally { $cached.Dispose() }
    }
    $pending = Join-Path $folder ([guid]::NewGuid().ToString('N') + '.partial')
    $client = [Net.Http.HttpClient]::new()
    $client.DefaultRequestHeaders.UserAgent.ParseAdd('GPBB-Harmoni-Control-Panel')
    $cancel = [Threading.CancellationTokenSource]::new([TimeSpan]::FromMinutes(10))
    $outputStream = $null
    $response = $null
    try {
        $response = $client.GetAsync($Update.url, [Net.Http.HttpCompletionOption]::ResponseHeadersRead, $cancel.Token).GetAwaiter().GetResult()
        if (-not $response.IsSuccessStatusCode -or $response.RequestMessage.RequestUri.Scheme -ne 'https') { throw 'GitHub could not provide the update.' }
        $inputStream = $response.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
        $outputStream = [IO.File]::Open($pending, 'CreateNew', 'ReadWrite', 'None')
        try {
            $buffer = [byte[]]::new(131072)
            while (($read = $inputStream.ReadAsync($buffer,0,$buffer.Length,$cancel.Token).GetAwaiter().GetResult()) -gt 0) {
                if ($Progress.cancelled) { throw 'Download cancelled.' }
                if ($outputStream.Length + $read -gt $Update.size) { throw 'The update size changed. Check again.' }
                $outputStream.Write($buffer, 0, $read)
                $Progress.percent = [int](100 * ([long]$Progress.offset + $outputStream.Length) / $total)
            }
            Assert-HarmoniDownload $Update $outputStream
        } finally { $outputStream.Dispose() }
        if ([IO.File]::Exists($file)) { [IO.File]::Replace($pending,$file,[NullString]::Value) }
        else { [IO.File]::Move($pending,$file) }
        return $file
    } finally {
        if ($response) { $response.Dispose() }
        $client.Dispose()
        $cancel.Dispose()
        if ($outputStream -and [IO.File]::Exists($pending)) { [IO.File]::Delete($pending) }
    }
}

function Start-UpdateTask([switch]$Download) {
    if ($updates.worker) { return }
    if (-not $Download) { $updates.next = [DateTime]::UtcNow.AddMinutes(5) }
    $updates.progress = [hashtable]::Synchronized(@{ percent = 0; cancelled = $false })
    $updates.mode = if ($Download) { 'download' } else { 'check' }
    $updates.error = ''
    $ps = [PowerShell]::Create()
    try {
        $task = {
            param($path, $mode, $base, $available, $progress, $webRoot, $programRoot, $dataRoot)
            $ErrorActionPreference = 'Stop'
            try {
                . $path
                if ($mode -eq 'check') {
                    if ($base.host_hash -and -not [IO.Directory]::Exists($webRoot)) {
                        throw 'Repair Harmoni to restore its website folder, then check for updates again.'
                    }
                    $active = Get-ActiveWebRelease $base $webRoot
                    return Request-HarmoniUpdate $active $base
                }
                if ($available.kind -eq 'parts') {
                    $batch = Save-HarmoniParts $available $progress $dataRoot
                    $result = @{ file = $batch; size = $progress.total }
                    if ($progress.viewWeb) {
                        $asset = ($available.files | Where-Object part -eq 'web').Clone()
                        $asset.kind = 'web'
                        $asset.version = $available.version
                        $asset.host_hash = $available.host_hash
                        $asset.web_hash = $progress.viewWeb.web_hash
                        $asset.revision = $progress.viewWeb.revision
                        $file = Join-Path $batch $asset.filename
                        $result.sites = Install-WebUpdate $asset $file $base $webRoot $programRoot $progress
                        $progress.panelOnly = $true
                    }
                    return $result
                }
                $folder = Get-HarmoniUpdateFolder $dataRoot $available.hash -Create
                $file = Save-HarmoniUpdate $available $progress $folder
                if ($available.kind -ne 'web') { return @{ file = $file } }
                try {
                    $installed = Install-WebUpdate $available $file $base $webRoot $programRoot $progress
                    return @{ web = $installed }
                } finally {
                    try { [IO.File]::Delete($file); [IO.Directory]::Delete([IO.Path]::GetDirectoryName($file)) } catch {}
                }
            } catch { return @{ error = $_.Exception.Message } }
        }
        [void]$ps.AddScript($task).AddArgument($updates.path).AddArgument($updates.mode).AddArgument($release).AddArgument($updates.info).AddArgument($updates.progress).AddArgument($updates.root).AddArgument($InstallRoot).AddArgument($MachineRoot)
        $updates.async = $ps.BeginInvoke()
        $updates.worker = $ps
    } catch {
        $ps.Dispose()
        $updates.error = 'Could not start the update check. Please try again.'
    }
}

function Update-ReleaseBadge {
    $available = $updates.info.state -eq 'available'
    $updateMenu.Image = if ($available) { $updates.badge } else { $null }
    $updateMenu.AccessibleName = if ($available) { "Updates. Harmoni $($updates.info.version) available." } else { 'Updates' }
    $updateMenu.ToolTipText = if ($available) { $updates.info.message } else { 'Check for updates' }
}

function Receive-UpdateTask {
    if (-not $updates.worker -or -not $updates.async.IsCompleted) { return }
    $download = $false
    try {
        $result = @($updates.worker.EndInvoke($updates.async)) | Select-Object -Last 1
        if (-not $result -or $updates.worker.HadErrors) { throw 'Update check interrupted.' }
        if ($result.error) { $updates.error = $result.error }
        elseif ($updates.mode -eq 'check') {
            # The same release may need a different download if the active
            # websites changed. Revalidate the batch against the new plan.
            if ($updates.downloadHash -ine $result.hash -or $result.state -ne 'available' -or
                $updates.info.active_web_hash -cne $result.active_web_hash -or
                ($updates.file -and -not (Test-Path -LiteralPath $updates.file))) { $updates.file = $null }
            $updates.info = $result
            if ($updates.file -and $result.kind -eq 'parts') {
                foreach ($asset in $result.files) {
                    if ($asset.part -eq 'web' -and $updates.downloadSize -lt $result.size) { continue }
                    $local = [IO.FileInfo]::new((Join-Path $updates.file $asset.filename))
                    if (-not $local.Exists -or $local.Length -ne $asset.size) { $updates.file = $null; break }
                }
            }
            if (-not $updates.file) { $updates.panelOnly = $false }
            $updates.checked = Get-Date -Format 'dd MMM yyyy HH:mm'
            $download = $result.state -eq 'available' -and -not $updates.file
            Update-ReleaseBadge
        } elseif ($result.web) {
            $updates.web = $result.web
            $updates.info = @{ state = 'current'; message = "Websites updated to $($result.web.version). Open tabs can refresh when ready." }
            Update-ReleaseBadge
        } else {
            if ($result.sites) {
                $updates.web = $result.sites
                $updates.info.active_web_hash = $result.sites.web_hash
            }
            $updates.file = $result.file
            $updates.downloadSize = if ($result.size) { $result.size } else { $updates.info.size }
            $updates.downloadHash = $updates.info.hash
            # Keep this decision with the verified download across rechecks.
            # A partially downloaded batch never reaches this branch.
            $updates.panelOnly = $updates.progress.panelOnly -is [bool] -and $updates.progress.panelOnly
        }
    } catch { $updates.error = 'The update check was interrupted. Please try again.' }
    finally { $updates.worker.Dispose(); $updates.worker = $null }
    if ($download) { Start-UpdateTask -Download }
}

function Test-PanelOnlyUpdate {
    return $updates.panelOnly -and $updates.file -and $updates.info.state -eq 'available' -and
        $updates.info.kind -eq 'parts' -and $updates.info.changed.Count -eq 1 -and $updates.info.changed[0] -ceq 'panel' -and
        $updates.downloadHash -and $updates.downloadHash -ceq $updates.info.hash
}

function Test-UpdateIdle {
    if ((Get-PanelAction) -or $ui.status.pending_command -or
        ($ui.status.checking_command_id -is [string] -and $ui.status.checking_command_id)) { return $false }
    if ($ui.status.phase -in 'stopped','complete') { return $true }
    # Closing the panel is safe during a service. Wait for startup, shutdown
    # and unconfirmed controller requests to settle before handing off.
    return (Test-PanelOnlyUpdate) -and $ui.status.phase -eq 'running' -and $ui.status.fresh -and
        $ui.status.snapshot.state -in 'standby','live','ended'
}

function Get-UpdatePartLabel([string]$Key) {
    $names = @{ server = 'Server code'; config = 'Site configuration'; packages = 'Python packages'
        python = 'Python runtime'; nginx = 'nginx'; cloudflared = 'cloudflared'; ffmpeg = 'FFmpeg'
        windows = 'Windows application'; panel = 'Control Panel'; web = 'Websites'; release = 'Release information' }
    return $names[$Key]
}

function Start-HarmoniPartSetup($Plan, [string]$Folder, [switch]$PanelOnly) {
    $id = [IO.Path]::GetFileName($Folder)
    if ($id -cnotmatch '\A[a-f0-9]{32}\z' -or $Plan.hash -cnotmatch '\A[a-f0-9]{64}\z' -or $id -cne $Plan.hash.Substring(0,32) -or
        $Folder -ine (Get-HarmoniUpdateFolder $MachineRoot $Plan.hash) -or -not [IO.Directory]::Exists($Folder)) {
        throw 'The downloaded files are missing. Download the update again.'
    }
    # The machine worker trusts only the installed updater and a fresh GitHub
    # response. Neither command lines nor AV-writable files supply a URL.
    $installer = Join-Path $InstallRoot 'deploy/windows/installer/Install-Harmoni.ps1'
    $arguments = '-NoProfile -STA -ExecutionPolicy RemoteSigned -File "{0}" -InstallAction Update -UpdateId {1} -UpdateHash {2} -PanelPid {3}' -f $installer, $id, $Plan.hash, $PID
    if ($PanelOnly) { $arguments += ' -PanelOnly' }
    Start-Process -FilePath $PowerShellPath -ArgumentList $arguments -WorkingDirectory $PSHOME -WindowStyle Hidden -ErrorAction Stop
}

function Invoke-UpdateAction {
    if ($updates.worker) { return }
    if ($updates.info.state -ne 'available') { Start-UpdateTask }
    elseif (-not $updates.file) { Start-UpdateTask -Download }
    elseif (-not (Test-UpdateIdle)) { return }
    elseif ($updates.info.kind -eq 'parts') {
        try {
            Start-HarmoniPartSetup $updates.info $updates.file -PanelOnly:(Test-PanelOnlyUpdate)
            return $true
        } catch {
            $updates.error = 'Unable to start the component update. Download it again or run the full installer.'
            $updates.file = $null
        }
    }
    else {
        try {
            $folder = Get-HarmoniUpdateFolder $MachineRoot $updates.info.hash
            if ($updates.file -ine (Join-Path $folder $updates.info.filename) -or
                ([IO.File]::GetAttributes($updates.file) -band [IO.FileAttributes]::ReparsePoint)) {
                throw 'Unexpected installer path.'
            }
            $stream = [IO.File]::Open($updates.file, 'Open','Read','Read')
            try {
                Assert-HarmoniDownload $updates.info $stream
                Start-Process -FilePath $updates.file -WorkingDirectory (Split-Path -Parent $updates.file) -ErrorAction Stop
            } finally { $stream.Dispose() }
            return $true
        } catch {
            $updates.error = 'Unable to verify or open the downloaded file. Download the update again.'
            $updates.file = $null
        }
    }
    return $false
}
