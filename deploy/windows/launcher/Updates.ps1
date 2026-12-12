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

function Get-HarmoniUpdate($Current, $Release, [string]$HostHash = '', $Base = $null) {
    if (-not $Release -or $Release.draft -or $Release.prerelease) {
        return @{ state = 'empty'; message = 'No stable Windows release has been published yet.' }
    }
    $tag = [string]$Release.tag_name
    if (-not (Test-NewerRelease $Current $tag)) {
        return @{ state = 'current'; version = $tag; message = 'You are up to date.' }
    }
    # Compare this PC with the target release, including any skipped versions.
    # A compatible website bundle can switch live. Other updates must use
    # one consistent target release, even when the booth skipped a version.
    $webName = "GPBB-Harmoni-Web-$tag-$HostHash.zip"
    $web = $HostHash -cmatch '\A[a-f0-9]{64}\z' -and $Release.assets.name -ccontains $webName
    if ($Base -and $Base.host_hash -ceq $HostHash) {
        $plan = Get-HarmoniPartPlan $Base $Release
        if ($plan) { return $plan }
    }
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

function Request-HarmoniUpdate([string]$Current, [string]$HostHash = '', $Base = $null) {
    Get-HarmoniUpdate $Current (Get-HarmoniLatestRelease) $HostHash $Base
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

function Save-HarmoniUpdate($Update, $Progress, [string]$Destination = '') {
    Add-Type -AssemblyName System.Net.Http
    $folder = if ($Destination) { $Destination } else {
        Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) ('GPBB Harmoni\Updates\' + $Update.hash.Substring(0,32))
    }
    if ($Progress.cancelled) { throw 'Download cancelled.' }
    $total = if ($Progress.total) { [long]$Progress.total } else { [long]$Update.size }
    $Progress.item = $Update.part
    if ([IO.Directory]::CreateDirectory($folder).Attributes -band [IO.FileAttributes]::ReparsePoint) {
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
                    $active = Get-ActiveWebRelease $base $webRoot
                    $fingerprint = if ($webRoot) { $base.host_hash } else { '' }
                    return Request-HarmoniUpdate $active.version $fingerprint $base
                }
                if ($available.kind -eq 'parts') {
                    $batch = Save-HarmoniParts $available $progress $dataRoot
                    return @{ file = $batch; size = $progress.total }
                }
                $file = Save-HarmoniUpdate $available $progress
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
            $updates.info = $result
            if ($updates.downloadHash -ine $result.hash -or $result.state -ne 'available' -or
                ($updates.file -and -not (Test-Path -LiteralPath $updates.file))) { $updates.file = $null }
            if ($updates.file -and $result.kind -eq 'parts') {
                foreach ($asset in $result.files) {
                    if ($asset.part -eq 'web' -and $updates.downloadSize -lt $result.size) { continue }
                    $local = [IO.FileInfo]::new((Join-Path $updates.file $asset.filename))
                    if (-not $local.Exists -or $local.Length -ne $asset.size) { $updates.file = $null; break }
                }
            }
            $updates.checked = Get-Date -Format 'dd MMM yyyy HH:mm'
            $download = $result.state -eq 'available' -and -not $updates.file
            Update-ReleaseBadge
        } elseif ($result.web) {
            $updates.web = $result.web
            $updates.info = @{ state = 'current'; message = "Websites updated to $($result.web.version). Open tabs can refresh when ready." }
            Update-ReleaseBadge
        } else {
            $updates.file = $result.file
            $updates.downloadSize = if ($result.size) { $result.size } else { $updates.info.size }
            $updates.downloadHash = $updates.info.hash
        }
    } catch { $updates.error = 'The update check was interrupted. Please try again.' }
    finally { $updates.worker.Dispose(); $updates.worker = $null }
    if ($download) { Start-UpdateTask -Download }
}

function Test-UpdateIdle {
    return $ui.status.phase -in @('stopped','complete') -and -not (Get-PanelAction) -and -not $ui.status.pending_command -and
        -not ($ui.status.checking_command_id -is [string] -and $ui.status.checking_command_id)
}

function Get-UpdatePartLabel([string]$Key) {
    $names = @{ server = 'Server code'; config = 'Site configuration'; packages = 'Python packages'
        python = 'Python runtime'; nginx = 'nginx'; cloudflared = 'cloudflared'; ffmpeg = 'FFmpeg'
        windows = 'Windows application'; web = 'Websites'; release = 'Release information' }
    return $names[$Key]
}

function Format-UpdateSize([long]$Bytes) {
    if ($Bytes -lt 1MB) { return ('{0:N0} KB' -f [Math]::Ceiling($Bytes / 1KB)) }
    return ('{0:N1} MB' -f ($Bytes / 1MB))
}

function Start-HarmoniPartSetup($Plan, [string]$Folder) {
    $id = [IO.Path]::GetFileName($Folder)
    if ($id -cnotmatch '\A[a-f0-9]{32}\z' -or $Plan.hash -cnotmatch '\A[a-f0-9]{64}\z' -or $id -cne $Plan.hash.Substring(0,32) -or
        $Folder -ine (Join-Path $MachineRoot "operator/Updates/$id") -or -not [IO.Directory]::Exists($Folder)) {
        throw 'The downloaded files are missing. Download the update again.'
    }
    # The machine worker trusts only the installed updater and a fresh GitHub
    # response. Neither command lines nor AV-writable files supply a URL.
    $installer = Join-Path $InstallRoot 'deploy/windows/installer/Install-Harmoni.ps1'
    $arguments = '-NoProfile -STA -ExecutionPolicy RemoteSigned -File "{0}" -InstallAction Update -UpdateId {1} -UpdateHash {2} -PanelPid {3}' -f $installer, $id, $Plan.hash, $PID
    Start-Process -FilePath $PowerShellPath -ArgumentList $arguments -WorkingDirectory $InstallRoot -WindowStyle Hidden -ErrorAction Stop
}

function Show-Updates {
    $dialog = New-BoothDialog 'Harmoni updates' 457
    $refresh = [Windows.Forms.Timer]::new()
    try {
        $versionLabel = [Windows.Forms.Label]::new()
        $versionLabel.Font = $dialog.Typeface('Segoe UI Semibold', 14)
        Set-BoothBounds $versionLabel 22 18 562 36
        $dialog.Controls.Add($versionLabel)
        $source = [Windows.Forms.LinkLabel]::new()
        $source.Text = 'View releases on GitHub'
        $source.Add_LinkClicked({ Start-Process 'https://github.com/justhalf/harmoni/releases' })
        Set-BoothBounds $source 22 58 562 29
        $dialog.Controls.Add($source)
        $status = [Windows.Forms.Label]::new()
        Set-BoothBounds $status 22 102 560 67
        $dialog.Controls.Add($status)
        $bar = [Windows.Forms.ProgressBar]::new()
        Set-BoothBounds $bar 22 175 558 10
        $dialog.Controls.Add($bar)
        $hint = [Windows.Forms.Label]::new()
        Set-BoothBounds $hint 22 199 558 97
        $dialog.Controls.Add($hint)
        $primaryUpdate = Add-SetupButton $dialog 'Check now' 22 305 243
        $again = Add-SetupButton $dialog 'Check again' 277 305 150
        $close = Add-SetupButton $dialog 'Close' 439 305 143
        $close.DialogResult = 'Cancel'
        $dialog.CancelButton = $close
        $stamp = [Windows.Forms.Label]::new()
        Set-BoothBounds $stamp 22 362 555 34
        $dialog.Controls.Add($stamp)
        $draw = {
            $available = $updates.info.state -eq 'available'
            $web = $available -and $updates.info.kind -eq 'web'
            $parts = $available -and $updates.info.kind -eq 'parts'
            $versionLabel.Text = "Host  $($release.version)      Websites  $($updates.web.version)"
            $idle = Test-UpdateIdle
            $busy = [bool]$updates.worker
            $downloading = $busy -and $updates.mode -eq 'download'
            $bar.Visible = $downloading
            $bar.Value = $updates.progress.percent
            $again.Visible = $available
            $again.Enabled = -not $busy
            $primaryUpdate.Enabled = -not $busy -and (-not $updates.file -or $idle)
            $primaryUpdate.Text = if ($downloading) { 'Downloading...' } elseif ($updates.file) { 'Close panel and install' } elseif ($available) { 'Retry download' } else { 'Check now' }
            if ($downloading -and $web) { Set-BoothCheck $status checking "Updating websites to $($updates.info.version)... $($bar.Value)%" }
            elseif ($downloading -and $parts -and $updates.progress.item) { Set-BoothCheck $status checking "Downloading $(Get-UpdatePartLabel $updates.progress.item)... $($bar.Value)%" }
            elseif ($downloading) { Set-BoothCheck $status checking "Downloading Harmoni $($updates.info.version)... $($bar.Value)%" }
            elseif ($busy) { Set-BoothCheck $status checking 'Checking GitHub for a newer release...' }
            elseif ($updates.error) { Set-BoothCheck $status failed $updates.error }
            elseif ($updates.file) { Set-BoothCheck $status passed "Harmoni $($updates.info.version) is ready to install. Verified $(Format-UpdateSize $updates.downloadSize)." }
            elseif ($available) { Set-BoothCheck $status pending "Harmoni $($updates.info.version) is available. Download size is $(Format-UpdateSize $updates.info.size)." }
            elseif ($updates.info.state -eq 'current') { Set-BoothCheck $status passed $updates.info.message }
            else { Set-BoothCheck $status pending $updates.info.message }
            $hint.Text = if ($web) { 'Website updates keep hosting and recording running. Open tabs stay connected and can refresh when ready.' }
                elseif ($updates.file -and -not $idle) { 'Ready to install. Finish the session, wait for recordings to save and stop Harmoni. Then return here to install.' }
                elseif ($parts -and $updates.file) { 'Setup will update the changed components together and keep your booth settings. Windows will ask for approval.' }
                elseif ($parts) { 'Updates download automatically. You can keep hosting until you are ready to install.' }
                elseif ($updates.file) { 'The setup wizard will open. Keep your current installation folder and follow the prompts. Your recordings and settings stay in place.' }
                elseif ($available) { 'The installer downloads automatically. Stop Harmoni before installing.' }
                else { 'Updates download automatically. Website updates apply immediately. Other updates wait for you to stop Harmoni and choose Install.' }
            $stamp.Text = if ($updates.checked) { "Last successful check   $($updates.checked)" } else { '' }
        }
        $again.Add_Click({ Start-UpdateTask; & $draw })
        $primaryUpdate.Add_Click({
            if ($updates.worker) { return }
            if ($updates.info.state -ne 'available') { Start-UpdateTask }
            elseif (-not $updates.file) { Start-UpdateTask -Download }
            elseif (-not (Test-UpdateIdle)) { return }
            elseif ($updates.info.kind -eq 'parts') {
                try {
                    Start-HarmoniPartSetup $updates.info $updates.file
                    $dialog.DialogResult = 'OK'
                    return
                } catch {
                    $updates.error = 'Unable to start the component update. Download it again or run the full installer.'
                    $updates.file = $null
                }
            }
            else {
                try {
                    $stream = [IO.File]::Open($updates.file, 'Open','Read','Read')
                    try {
                        Assert-HarmoniDownload $updates.info $stream
                        Start-Process -FilePath $updates.file -WorkingDirectory (Split-Path -Parent $updates.file) -ErrorAction Stop
                    } finally { $stream.Dispose() }
                    $dialog.DialogResult = 'OK'
                    return
                } catch {
                    $updates.error = 'Unable to verify or open the downloaded file. Download the update again.'
                    $updates.file = $null
                }
            }
            & $draw
        })
        if (-not $updates.info -and -not $updates.worker) { Start-UpdateTask }
        & $draw
        $refresh.Interval = 350
        $refresh.Add_Tick($draw)
        $refresh.Start()
        if ($dialog.ShowDialog($form) -eq 'OK') { $form.Close() }
    } finally { $refresh.Dispose(); $dialog.Dispose() }
}
