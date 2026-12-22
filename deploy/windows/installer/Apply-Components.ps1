# Only the elevated, installed worker enters this module. Retain the prior
# protected repair source until every selected change has passed.
function Merge-HarmoniSiteDefaults($Current, $Defaults) {
    foreach ($property in $Defaults.PSObject.Properties) {
        $saved = $Current.PSObject.Properties[$property.Name]
        if (-not $saved) {
            $Current | Add-Member -MemberType NoteProperty -Name $property.Name -Value $property.Value
        } elseif ($saved.Value -is [pscustomobject] -and $property.Value -is [pscustomobject]) {
            Merge-HarmoniSiteDefaults $saved.Value $property.Value
        }
    }
}

function Get-HarmoniChangeTarget($Entry, [string]$ProgramPath, [string]$DataPath) {
    $relative = [string]$Entry.path
    if ($Entry.machine) {
        if ($relative -cnotin 'site-profile.json','nginx/nginx.conf','repair-source.json') {
            throw 'The component update cannot change that machine file.'
        }
        return [IO.Path]::Combine($DataPath, $relative.Replace('/','\'))
    }
    if ($relative -cnotin 'harmoni-install.json','services/GpbbHarmoniConnector.exe','services/GpbbHarmoniNginx.exe') {
        [void](Get-HarmoniFilePart $relative)
        if ($relative -cin 'wheel-manifest.json','checksums.json','Install Harmoni.cmd') {
            throw 'This package file is not an installed program file.'
        }
    }
    return [IO.Path]::Combine($ProgramPath, $relative.Replace('/','\'))
}

function Set-HarmoniProgramFile([string]$Target, [string]$Source, [string]$Id) {
    $parent = [IO.Path]::GetDirectoryName($Target)
    $pending = [IO.Path]::Combine($parent, ".harmoni-$Id.pending")
    # Setup holds the machine mutex. Reuse the same sibling name for each
    # change so a power loss can leave at most one pending copy per directory.
    if ([IO.File]::Exists($pending)) { [IO.File]::Delete($pending) }
    if (-not $Source) {
        [IO.File]::Delete($Target)
        return
    }
    [void][IO.Directory]::CreateDirectory($parent)
    try {
        [IO.File]::Copy($Source, $pending)
        if ([IO.File]::Exists($Target)) { [IO.File]::Replace($pending, $Target, [NullString]::Value) }
        else { [IO.File]::Move($pending, $Target) }
    } finally {
        if ([IO.File]::Exists($pending)) { [IO.File]::Delete($pending) }
    }
}

function Assert-HarmoniPanelChanges($Entries) {
    foreach ($entry in $Entries) {
        if ($entry.machine -and $entry.path -ceq 'repair-source.json') { continue }
        if (-not $entry.machine -and ($entry.path -cin 'harmoni-install.json','release.json' -or
            (Test-HarmoniPanelFile $entry.path))) { continue }
        throw 'The panel update attempted to change the host.'
    }
}

function Undo-HarmoniChanges([string]$ProgramPath, [string]$DataPath, [string]$PanelId) {
    $marker = Join-Path $DataPath 'component-update.json'
    $undo = Read-JsonFile $marker
    if (-not $undo -or $undo.id -cnotmatch '\A[0-9a-f]{32}\z' -or $undo.program -ine $ProgramPath -or -not $undo.files.Count) {
        throw 'The interrupted update record could not be verified. Contact the Harmoni maintainer.'
    }
    if ($PSBoundParameters.ContainsKey('PanelId')) {
        if ($undo.panel_only -isnot [bool] -or -not $undo.panel_only -or $undo.id -cne $PanelId) {
            throw 'The pending update is not the selected Control Panel update.'
        }
        # Check the whole protected record before restoring even one file.
        Assert-HarmoniPanelChanges $undo.files
    }
    $dir = Join-Path $DataPath "update-$($undo.id)/undo"
    if (-not [IO.Directory]::Exists($dir)) { throw 'The recovery folder is unavailable. Run the full Windows installer.' }
    for ($i = $undo.files.Count - 1; $i -ge 0; $i--) {
        $entry = $undo.files[$i]
        $target = Get-HarmoniChangeTarget $entry $ProgramPath $DataPath
        $source = ''
        if ($entry.existed) {
            $source = Join-Path $dir "$i"
            if ((Get-FileHash -LiteralPath $source).Hash -ine $entry.sha256) { throw 'The backup did not pass verification.' }
            if ([IO.File]::Exists($target) -and (Get-FileHash -LiteralPath $target).Hash -ieq $entry.sha256) {
                $pending = Join-Path ([IO.Path]::GetDirectoryName($target)) ".harmoni-$($undo.id).pending"
                if ([IO.File]::Exists($pending)) { [IO.File]::Delete($pending) }
                continue
            }
        }
        Set-HarmoniProgramFile $target $source $undo.id
    }
    [IO.File]::Delete($marker)
}

function Install-HarmoniChanges([string]$ProgramPath, [string]$DataPath, [string]$Id, $Changes, [scriptblock]$Validate, [switch]$PanelOnly) {
    $marker = Join-Path $DataPath 'component-update.json'
    if ($Id -cnotmatch '\A[0-9a-f]{32}\z' -or [IO.File]::Exists($marker) -or -not $Changes.Count) {
        throw 'An earlier update still needs recovery.'
    }
    if ($PanelOnly) { Assert-HarmoniPanelChanges $Changes }
    $dir = [IO.Directory]::CreateDirectory((Join-Path $DataPath "update-$Id/undo")).FullName
    $i = 0
    $backup = @(foreach ($entry in $Changes) {
        $target = Get-HarmoniChangeTarget $entry $ProgramPath $DataPath
        $existed = [IO.File]::Exists($target)
        $sha = ''
        if ($existed) {
            $copy = Join-Path $dir "$i"
            [IO.File]::Copy($target, $copy)
            $sha = (Get-FileHash -LiteralPath $copy).Hash
        }
        $i++
        @{ path = $entry.path; machine = [bool]$entry.machine; existed = $existed; sha256 = $sha }
    })
    Write-JsonFile $marker @{ id = $Id; program = $ProgramPath; panel_only = [bool]$PanelOnly; files = $backup }
    try {
        foreach ($entry in $Changes) {
            $target = Get-HarmoniChangeTarget $entry $ProgramPath $DataPath
            Set-HarmoniProgramFile $target $entry.source $Id
        }
        & $Validate
        [IO.File]::Delete($marker)
    } catch {
        $reason = $_.Exception.Message
        try { Undo-HarmoniChanges $ProgramPath $DataPath }
        catch {
            if ($PanelOnly) { throw 'Reopen the Control Panel to restore its previous files. Hosting can continue.' }
            throw 'Recovery was interrupted. Keep Harmoni stopped and run Repair installation before hosting.'
        }
        throw "The previous files were restored. $reason"
    }
}

function Get-HarmoniProgramChanges($Staged, [string]$ProgramPath, [string]$Work, $Changed, [switch]$PanelOnly) {
    $inventory = Read-JsonFile (Join-Path $ProgramPath 'harmoni-install.json')
    if ($inventory.install_location -ine $ProgramPath -or -not $inventory.files.Count) {
        throw 'Repair Harmoni to restore its installation record before updating.'
    }
    $owned = @{}
    foreach ($name in $inventory.files) { $owned[$name] = $true }
    $before = @{}
    foreach ($file in $Staged.previous) { $before[$file.path] = $file.sha256 }
    $current = @{}
    $skip = 'checksums.json','Install Harmoni.cmd','wheel-manifest.json'
    foreach ($file in $Staged.files) {
        $name = $file.path
        if ($name -cin $skip -or $name -ceq 'release.json') { continue }
        $current[$name] = $true
        if ($PanelOnly -and -not (Test-HarmoniPanelFile $name)) { continue }
        $part = Get-HarmoniFilePart $name
        if ($part -notin 'web','metadata' -and $part -notin $Changed) { continue }
        $target = [IO.Path]::Combine($ProgramPath,$name)
        if ([IO.File]::Exists($target)) {
            if (-not $owned[$name]) { throw "An unrelated file occupies $name. Resolve the conflict before updating." }
            if ($before[$name] -ieq $file.sha256 -and (Get-FileHash -LiteralPath $target).Hash -ieq $file.sha256) { continue }
        }
        $source = [IO.Path]::Combine($Staged.package,$name)
        @{ path = $name; source = $source }
        if ($name -ceq 'tools/WinSW.exe') {
            foreach ($service in 'GpbbHarmoniConnector','GpbbHarmoniNginx') {
                @{ path = "services/$service.exe"; source = $source }
            }
        }
    }
    # A replacement wheel or server package can remove modules. Never delete
    # files merely because they happen to live in the same folder.
    foreach ($name in $before.Keys) {
        if ($name -in $skip -or $name -eq 'release.json' -or $current[$name] -or -not $owned[$name]) { continue }
        $part = Get-HarmoniFilePart $name
        if ($PanelOnly -and $part -ne 'panel') { throw "Panel update would remove $name." }
        if ($part -notin $Changed -and $part -ne 'web') { throw "Missing unchanged component file $name." }
        $target = [IO.Path]::Combine($ProgramPath,$name)
        if ([IO.File]::Exists($target)) {
            if ((Get-FileHash -LiteralPath $target).Hash -ine $before[$name]) { throw "A locally changed file needs review before removal: $name." }
            @{ path = $name; source = '' }
        }
        $owned.Remove($name)
    }
    $index = Join-Path $Work 'harmoni-install.json'
    $record = @($owned.Keys) + @($current.Keys)
    Write-JsonFile $index @{ install_location = $ProgramPath; files = @($record | Sort-Object -Unique) }
    @{ path = 'harmoni-install.json'; source = $index }
}

function Test-HarmoniRuntimeUpdate([string]$Root, [string]$Work, $Changed) {
    if ($Changed -contains 'server' -or $Changed -contains 'python' -or $Changed -contains 'packages') {
        Set-SetupStep 'Testing the server and its private Python environment...'
        $check = Join-Path $Work 'test-data'
        [void][IO.Directory]::CreateDirectory($check)
        $env:HARMONI_DATA_DIR = $check
        $env:HARMONI_RECORDINGS_DIR = $check
        $env:ADMIN_PASSWORD = 'harmoni-local-import-check'
        $env:HARMONI_AUDIENCE_PASSPHRASE = 'harmoni-local-import-check'
        $env:HARMONI_JWT_SECRET = [guid]::NewGuid().ToString('N')
        Push-Location -LiteralPath $check
        try {
            Invoke-Checked (Join-Path $Root 'runtime/python.exe') @('-I','-B','-c','import main, pyaudio, numpy, soxr, soniox, qrcode, PIL, reportlab')
        } finally { Pop-Location }
    }
    if ($Changed -contains 'cloudflared') {
        Set-SetupStep 'Checking the cloudflared executable...'
        Invoke-Checked (Join-Path $Root 'tools/cloudflared.exe') @('--version')
    }
    if ($Changed -contains 'ffmpeg') {
        foreach ($tool in 'ffmpeg','ffprobe') { Invoke-Checked (Join-Path $Root "tools/$tool.exe") @('-version') }
    }
}

function Remove-HarmoniWorkFolder([string]$DataPath, [string]$Id) {
    if ($Id -cnotmatch '\A[0-9a-f]{32}\z') { return }
    $dir = [IO.DirectoryInfo]::new([IO.Path]::Combine($DataPath, "update-$Id"))
    if ($dir.Exists -and $dir.Parent.FullName -ieq $DataPath -and $dir.Name -ceq "update-$Id" -and
        -not ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint) -and
        -not (Get-ChildItem -LiteralPath $dir.FullName -Force -Recurse -Attributes ReparsePoint | Select-Object -First 1)) {
        Remove-Item -LiteralPath $dir.FullName -Force -Recurse -ErrorAction SilentlyContinue
    }
}

function Save-HarmoniPanelRepair($Staged, [string]$Cache, [string]$Zip) {
    # Work on a copy. Do not unpack/recompress the server and its runtime
    # during a recording, or write anything to the active repair archive.
    [IO.File]::Copy($Cache, $Zip)
    $archive = [IO.Compression.ZipFile]::Open($Zip, 'Update')
    try {
        foreach ($entry in @($archive.Entries)) {
            $name = $entry.FullName.Replace('\','/')
            if ($name -cin 'release.json','checksums.json' -or (Test-HarmoniPanelFile $name)) { $entry.Delete() }
        }
        foreach ($name in @($Staged.files.path) + 'checksums.json') {
            if ($name -cin 'release.json','checksums.json' -or (Test-HarmoniPanelFile $name)) {
                [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($archive, (Join-Path $Staged.package $name), $name)
            }
        }
    } finally { $archive.Dispose() }
}

function Invoke-HarmoniComponentUpgrade([string]$ProgramPath, [string]$DataPath, [string]$Batch, [string]$ExpectedHash, [switch]$PanelOnly) {
    $ErrorActionPreference = 'Stop'
    Assert-ProgramAccess ([IO.DirectoryInfo]::new($DataPath))
    foreach ($service in 'GpbbHarmoniConnector','GpbbHarmoniNginx') {
        if (-not (Get-ExistingService $service -AllowRunning:$PanelOnly)) { throw 'A Harmoni service is missing. Repair the installation first.' }
    }
    $base = Read-JsonFile (Join-Path $ProgramPath 'release.json')
    $root = Get-WebUpdateRoot $base $DataPath
    if (-not $root) { throw 'Repair the installation to restore its website folder.' }
    Set-SetupStep 'Verifying the selected release with GitHub...'
    $active = Get-ActiveWebRelease $base $root
    $plan = Request-HarmoniUpdate $active.version $base.host_hash $base
    if ($plan.kind -ne 'parts' -or $plan.hash -cne $ExpectedHash) {
        throw 'The release or installation changed. Open Updates and check again.'
    }
    $plan.active_web_hash = $active.web_hash
    if ($PanelOnly -and ($plan.changed.Count -ne 1 -or $plan.changed[0] -cne 'panel')) {
        throw 'This release also changes the host. Stop Harmoni before installing.'
    }
    $repair = Read-JsonFile (Join-Path $DataPath 'repair-source.json')
    if (-not $repair.archive_sha256) { throw 'The local repair package is missing. Run the full Windows installer.' }
    $cache = Get-RepairArchivePath $repair.archive_sha256
    if (-not [IO.File]::Exists($cache) -or (Get-FileHash -LiteralPath $cache).Hash -ine $repair.archive_sha256) {
        throw 'The cached repair files did not pass verification. Run the full Windows installer.'
    }
    $id = [guid]::NewGuid().ToString('N')
    $nextCache = $null
    $work = [IO.Directory]::CreateDirectory((Join-Path $DataPath "update-$id")).FullName
    $marker = Join-Path $DataPath 'component-update.json'
    try {
        Set-SetupStep 'Checking downloads and recovering unchanged components from this PC...'
        $downloads = Join-Path $DataPath "operator/Updates/$Batch"
        $staged = New-HarmoniComponentStage $plan $downloads $cache $work $base -PanelOnly:$PanelOnly
        $entries = @(Get-HarmoniProgramChanges $staged $ProgramPath $work $plan.changed -PanelOnly:$PanelOnly)
        if (-not $PanelOnly) {
            Set-SetupStep 'Preparing the website configuration and checking the saved booth settings...'
            $settings = Join-Path $DataPath 'site-profile.json'
            $site = Read-JsonFile $settings
            if (-not $site) { throw 'The saved booth profile is missing. Repair Harmoni first.' }
            if ($plan.changed -contains 'config') {
                $original = $site | ConvertTo-Json -Depth 12 -Compress
                $defaults = Read-JsonFile (Join-Path $staged.package 'deploy/windows/site-profile.example.json')
                Merge-HarmoniSiteDefaults $site $defaults
                if (($site | ConvertTo-Json -Depth 12 -Compress) -cne $original) {
                    $settings = Join-Path $work 'site-profile.json'
                    Write-JsonFile $settings $site
                    $entries += @{ machine = $true; path = 'site-profile.json'; source = $settings }
                }
            }
            if ($site.nginx_service -cne 'GpbbHarmoniNginx' -or $site.connector_service -cne 'GpbbHarmoniConnector') {
                throw 'The saved profile does not match the dedicated Harmoni services.'
            }
            # Each host has its own website overlay. The old slot cannot override
            # the new bundled sites even if a booth skipped a series of releases.
            $web = Initialize-WebFolder $staged.release
            $runtime = Join-Path $DataPath 'nginx'
            Assert-ProgramAccess ([IO.DirectoryInfo]::new($runtime))
            $candidate = Join-Path $work 'nginx.conf'
            & (Join-Path $staged.package 'deploy/windows/nginx/Render-Config.ps1') -InstallRoot $ProgramPath -RuntimeRoot $runtime -SiteProfile $settings -WebRoot $web -OutputFile $candidate
            $entries += @{ machine = $true; path = 'nginx/nginx.conf'; source = $candidate }
        }
        $entries += @{ path = 'release.json'; source = (Join-Path $staged.package 'release.json') }

        Set-SetupStep 'Preparing the updated offline repair package...'
        $zip = Join-Path $work 'repair.zip'
        if ($PanelOnly) { Save-HarmoniPanelRepair $staged $cache $zip }
        else { [IO.Compression.ZipFile]::CreateFromDirectory($staged.package, $zip, 'Fastest', $false) }
        $hash = (Get-FileHash -LiteralPath $zip).Hash
        $nextCache = Get-RepairArchivePath $hash
        if ([IO.File]::Exists($nextCache)) {
            if ((Get-FileHash -LiteralPath $nextCache).Hash -ine $hash) { throw 'Unable to verify the new repair package.' }
        } else { [IO.File]::Move($zip, $nextCache) }
        $pointer = Join-Path $work 'repair-source.json'
        Write-JsonFile $pointer @{ archive_sha256 = $hash }
        $entries += @{ machine = $true; path = 'repair-source.json'; source = $pointer }

        if ($PanelOnly) {
            Set-SetupStep 'Updating the Control Panel...'
            Install-HarmoniChanges $ProgramPath $DataPath $id $entries -PanelOnly -Validate {
                foreach ($file in $staged.files) {
                    if ($file.path -cne 'release.json' -and -not (Test-HarmoniPanelFile $file.path)) { continue }
                    $target = Join-Path $ProgramPath $file.path
                    if ((Get-FileHash -LiteralPath $target).Hash -ine $file.sha256) {
                        throw "The installed panel file $($file.path) failed verification."
                    }
                }
            }
        } else {
            Assert-Stopped
            $names = @($plan.changed | ForEach-Object { Get-UpdatePartLabel $_ })
            Set-SetupStep "Updating $($names -join ', ') and websites..."
            Install-HarmoniChanges $ProgramPath $DataPath $id $entries {
                # Exercise the actual installed interpreter and libraries together
                # with the changed files before committing the new repair source.
                Test-HarmoniRuntimeUpdate $ProgramPath $work $plan.changed
                Set-SetupStep 'Checking the installed nginx configuration...'
                $prefix = Join-Path $ProgramPath 'nginx'
                Invoke-Checked (Join-Path $prefix 'nginx.exe') @('-p', "$prefix/", '-c', (Join-Path $runtime 'nginx.conf'), '-e', (Join-Path $work 'check.log'), '-t', '-q')
                Assert-Stopped
            }
        }
        if ($cache -ine $nextCache) {
            try { [IO.File]::Delete($cache) } catch { } # The verified pointer is already committed.
        }
    } finally {
        # Preserve undo files on interrupted recovery. The next setup attempt
        # restores them before any other operation can change this installation.
        if (-not [IO.File]::Exists($marker)) {
            if ($nextCache -and (Read-JsonFile (Join-Path $DataPath 'repair-source.json')).archive_sha256 -ieq $repair.archive_sha256 -and $nextCache -ine $cache) {
                try { [IO.File]::Delete($nextCache) } catch { }
            }
            Remove-HarmoniWorkFolder $DataPath $id
        }
    }
}
