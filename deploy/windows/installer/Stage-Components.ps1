# The caller owns the empty, protected stage and verifies the repair archive.
# Never extract a download over the program folder or reuse an installed file.
function Add-HarmoniStageFile($State, [string]$Name, [IO.Stream]$Stream, [long]$Length, [string]$PreviousHash = '') {
    if ($Length -lt 0 -or $Length -gt 512MB -or $State.bytes + $Length -gt 2GB -or
        $State.files.Count -ge 32768 -or -not $State.names.Add($Name)) {
        throw 'Duplicate file or invalid size in the component update.'
    }
    $path = [IO.Path]::GetFullPath([IO.Path]::Combine($State.package, $Name))
    if (-not $path.StartsWith($State.package + '\', [StringComparison]::OrdinalIgnoreCase)) {
        throw 'A component file is outside the staging folder.'
    }
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
    $output = [IO.File]::Open($path, 'CreateNew', 'Write', 'None')
    try {
        $State.sha.Initialize()
        # Bound actual decompressed bytes, even if a ZIP length is incorrect.
        while ($output.Length -lt $Length) {
            $count = $Stream.Read($State.buffer, 0, [Math]::Min([long]$State.buffer.Length, $Length - $output.Length))
            if (-not $count) { throw 'Incomplete file in the component update.' }
            $output.Write($State.buffer, 0, $count)
            [void]$State.sha.TransformBlock($State.buffer, 0, $count, $State.buffer, 0)
        }
        if ($Stream.ReadByte() -ne -1) { throw 'Incorrect file length in the component update.' }
        [void]$State.sha.TransformFinalBlock($State.buffer, 0, 0)
        $digest = [BitConverter]::ToString($State.sha.Hash).Replace('-', '').ToLowerInvariant()
        if ($PreviousHash -and $digest -ine $PreviousHash) { throw 'The saved repair package is damaged.' }
        $State.files.Add(@{ path = $Name; sha256 = $digest })
        $State.bytes += $Length
    } finally { $output.Dispose() }
}

function Read-HarmoniCacheJson($Entry, [int]$Limit) {
    if (-not $Entry -or $Entry.Length -gt $Limit) { throw 'Invalid saved repair package metadata.' }
    $reader = [IO.StreamReader]::new($Entry.Open())
    try { return $reader.ReadToEnd() | ConvertFrom-Json }
    finally { $reader.Dispose() }
}

function Copy-HarmoniCachedParts($State, [string]$Cache, $Base, $Changed, [bool]$ReuseWeb, [switch]$PanelOnly) {
    $zip = [IO.Compression.ZipFile]::OpenRead($Cache)
    try {
        $cached = Read-HarmoniCacheJson $zip.GetEntry('release.json') 1MB
        if ($cached.version -cne $Base.version -or $cached.revision -cne $Base.revision -or
            ($ReuseWeb -and $cached.web_hash -cne $Base.web_hash) -or
            $cached.parts.panel -cne $Base.parts.panel -or
            $cached.host_hash -cne $Base.host_hash -or (Get-HarmoniPartsHostHash $cached.parts) -cne $Base.host_hash) {
            throw 'The saved repair package belongs to a different Harmoni release.'
        }
        $index = Read-HarmoniCacheJson $zip.GetEntry('checksums.json') 16MB
        if ($index.algorithm -cne 'SHA256' -or -not $index.files -or $index.files.Count -gt 32768) {
            throw 'Invalid repair package inventory.'
        }
        $entries = @{}
        foreach ($entry in $zip.Entries) {
            # .NET Framework can use backslashes in a locally created repair ZIP.
            $name = $entry.FullName.Replace('\', '/')
            if ($name.EndsWith('/') -and $entry.Length -eq 0) { continue }
            if ($entries.ContainsKey($name)) { throw 'Duplicate file in the repair package.' }
            $entries[$name] = $entry
        }
        [void]$entries.Remove('checksums.json')
        foreach ($file in $index.files) {
            $name = $file.path
            $part = Get-HarmoniFilePart $name
            $entry = $entries[$name]
            if (-not $entry -or $entry.FullName.Replace('\','/') -cne $name -or $file.sha256 -notmatch '\A[a-f0-9]{64}\z') {
                throw 'The repair package does not match its inventory.'
            }
            [void]$entries.Remove($name)
            if ($PanelOnly) {
                # The verified archive stays compressed during a live service.
                # Keep its controller, launcher EXE and bundled websites intact.
                if ($name -cne 'release.json' -and -not (Test-HarmoniPanelFile $name)) {
                    $State.files.Add($file)
                }
                continue
            }
            # Replace changed groups as a whole. This drops obsolete files too.
            if ($part -eq 'metadata' -or $part -in $Changed) { continue }
            if ($part -eq 'web' -and (-not $ReuseWeb -or $name -like '*/dist/harmoni-build.json')) { continue }
            $stream = $entry.Open()
            try { Add-HarmoniStageFile $State $name $stream $entry.Length $file.sha256 }
            finally { $stream.Dispose() }
        }
        if ($entries.Count) { throw 'Unlisted files in the repair package.' }
        return $index.files
    } finally { $zip.Dispose() }
}

function New-HarmoniComponentStage($Plan, [string]$Downloads, [string]$Cache, [string]$Stage, $Base, [switch]$PanelOnly) {
    $ErrorActionPreference = 'Stop'
    Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
    $directory = [IO.DirectoryInfo]::new($Stage)
    if (-not $directory.Exists -or ($directory.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
        $directory.GetFileSystemInfos().Length) { throw 'The component staging folder is unavailable.' }
    if ($Downloads -notmatch '\A[A-Za-z]:\\') { throw 'A local update folder is required.' }
    for ($parent = [IO.DirectoryInfo]::new($Downloads); $parent; $parent = $parent.Parent) {
        if (-not $parent.Exists -or ($parent.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw 'The component download folder is missing or contains a link.'
        }
    }
    $state = @{
        package = [IO.Path]::Combine($directory.FullName, 'package')
        names = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        files = [Collections.Generic.List[object]]::new()
        sha = [Security.Cryptography.SHA256]::Create()
        buffer = [byte[]]::new(131072)
        bytes = 0L
    }
    $utf8 = [Text.UTF8Encoding]::new($false, $true)
    try {
        $expected = @('release', 'web') + @($Plan.changed)
        $seen = @{}
        $release = $null
        $web = $null
        $reuseWeb = $false
        foreach ($asset in $Plan.files) {
            $part = $asset.part
            if ($part -cnotin $expected -or $seen.ContainsKey($part) -or
                $asset.filename -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9_.-]*\.(zip|json)\z') {
                throw 'Unexpected component in the update plan.'
            }
            $seen[$part] = $true
            if ($part -ceq 'web' -and ($reuseWeb -or $PanelOnly)) { continue }
            $path = [IO.Path]::Combine($Downloads, $asset.filename)
            if ([IO.File]::GetAttributes($path) -band [IO.FileAttributes]::ReparsePoint) {
                throw 'Unexpected link in a component download.'
            }
            # The AV account owns this folder. Keep the same read-only handle
            # from hash verification through consumption of the entire asset.
            $source = [IO.File]::Open($path, 'Open', 'Read', 'Read')
            try {
                Assert-HarmoniDownload $asset $source
                $source.Position = 0
                if ($part -ceq 'release') {
                    if ($source.Length -gt 1MB) { throw 'Invalid release metadata size.' }
                    Add-HarmoniStageFile $state 'release.json' $source $source.Length
                    $release = [IO.File]::ReadAllText([IO.Path]::Combine($state.package, 'release.json'), $utf8) | ConvertFrom-Json
                    Assert-HarmoniPartRelease $Plan $release
                    if ($PanelOnly) {
                        if (-not (Test-HarmoniPanelUpdate $Plan $release)) {
                            throw 'This update is no longer limited to the Control Panel. Check for updates again.'
                        }
                    } else { $reuseWeb = Test-HarmoniWebReuse $Plan $release }
                } elseif ($part -ceq 'web') {
                    $web = Read-WebArchive $source $Plan.version
                } else {
                    $archive = [IO.Compression.ZipArchive]::new($source, 'Read', $true)
                    try {
                        if (-not $archive.Entries.Count -or $archive.Entries.Count -gt 32768) { throw 'Invalid component archive size.' }
                        foreach ($entry in $archive.Entries) {
                            if ((Get-HarmoniFilePart $entry.FullName) -cne $part) {
                                throw "The $part update contains a file from another component."
                            }
                            $stream = $entry.Open()
                            try { Add-HarmoniStageFile $state $entry.FullName $stream $entry.Length }
                            finally { $stream.Dispose() }
                        }
                    } finally { $archive.Dispose() }
                }
            } finally { $source.Dispose() }
        }
        if ($seen.Count -ne $expected.Count -or -not $release -or (-not $PanelOnly -and -not $reuseWeb -and $web.revision -cne $release.revision)) {
            throw 'The downloaded components and websites do not match the target release.'
        }
        if ($PanelOnly) {
            # Recompute the full target fingerprint using ONLY the approved
            # panel files and the original protected cache for everything else.
            # A mislabeled controller or installer change cannot pass this test.
            $previous = @(Copy-HarmoniCachedParts $state $Cache $Base $Plan.changed $true -PanelOnly)
            $files = $state.files.ToArray()
            $parts = Get-HarmoniPartHashes $files
            if ((Get-HarmoniPartsHostHash $parts) -cne $release.host_hash -or $parts.panel -cne $release.parts.panel) {
                throw 'The update also changes files outside the Control Panel. Stop Harmoni before installing.'
            }
            foreach ($name in 'deploy/windows/launcher/ControlPanel.ps1','deploy/windows/launcher/PanelLayout.ps1',
                'deploy/windows/launcher/Settings.ps1','deploy/windows/launcher/DisplayForm.cs',
                'deploy/windows/launcher/UpdateView.ps1','shared/theme.json','shared/theme.css') {
                if (-not $state.names.Contains($name)) { throw "Missing panel file $name." }
            }
            # Retain the version and revision used for nginx and its active
            # sites. Only the panel identity advances.
            $installed = $Base | ConvertTo-Json -Depth 12 | ConvertFrom-Json
            $installed | Add-Member -Force -NotePropertyMembers @{
                panel_version = $release.version; panel_revision = $release.revision
                panel_web_hash = $release.web_hash
            }
            $installed.parts.panel = $release.parts.panel
            $manifest = Join-Path $state.package 'release.json'
            [IO.File]::WriteAllText($manifest, ($installed | ConvertTo-Json -Depth 12), $utf8)
            ($files | Where-Object path -ceq 'release.json').sha256 = (Get-FileHash -LiteralPath $manifest).Hash.ToLowerInvariant()
            $index = @{ algorithm = 'SHA256'; files = $files } | ConvertTo-Json -Depth 12
            [IO.File]::WriteAllText((Join-Path $state.package 'checksums.json'), $index, $utf8)
            return @{ package = $state.package; release = $installed; files = $files; previous = $previous }
        }
        if ($reuseWeb) {
            # Refresh just the version records. Page and asset bytes come only
            # from the protected repair cache, never the writable live overlay.
            $web = @{ files = @{} }
            foreach ($app in 'client','admin','verifier') {
                $web.files["$app/harmoni-build.json"] = $utf8.GetBytes($release.web_build.$app)
            }
        }
        foreach ($path in $web.files.Keys) {
            $role, $relative = $path.Split('/', 2)
            if ($role -ceq 'viewer') { $role = 'client' }
            $stream = [IO.MemoryStream]::new($web.files[$path], $false)
            try { Add-HarmoniStageFile $state "$role/dist/$relative" $stream $stream.Length }
            finally { $stream.Dispose() }
        }
        $bytes = $utf8.GetBytes(($release.components | ConvertTo-Json -Depth 12))
        $stream = [IO.MemoryStream]::new($bytes, $false)
        try { Add-HarmoniStageFile $state 'deploy/windows/package/components.json' $stream $stream.Length }
        finally { $stream.Dispose() }

        $previous = @(Copy-HarmoniCachedParts $state $Cache $Base $Plan.changed $reuseWeb)
        $files = $state.files.ToArray()
        $parts = Get-HarmoniPartHashes $files
        if ((Get-HarmoniPartsHostHash $parts) -cne $release.host_hash -or $parts.panel -cne $release.parts.panel -or
            ($release.web_hash -and (Get-HarmoniWebHash $files) -cne $release.web_hash)) {
            throw 'The combined update does not match the release fingerprints.'
        }
        $manifest = @{ algorithm = 'SHA256'; files = $files } | ConvertTo-Json -Depth 12
        [IO.File]::WriteAllText([IO.Path]::Combine($state.package, 'checksums.json'), $manifest, $utf8)
        return @{ package = $state.package; release = $release; files = $files; previous = $previous }
    } finally { $state.sha.Dispose() }
}
