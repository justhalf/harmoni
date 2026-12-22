# The host release stays in Program Files. Each installation has an independent
# web directory in ProgramData, writable by its operator and readable by nginx.
function Get-WebUpdateRoot($HostRelease, [string]$DataRoot) {
    if (-not $DataRoot -or $HostRelease.host_hash -cnotmatch '\A[a-f0-9]{64}\z' -or
        $HostRelease.revision -cnotmatch '\A[a-f0-9]{40}\z' -or
        $HostRelease.version -cnotmatch '\A[A-Za-z0-9._-]{1,48}\z') { return }
    $root = Join-Path $DataRoot "web\$($HostRelease.version)-$($HostRelease.revision)"
    if ([IO.Directory]::Exists($root)) { return $root }
}

function Test-WebFiles([string]$Root, [string]$Slot, $Assets) {
    foreach ($role in 'viewer','admin','verifier') {
        foreach ($name in 'index.html','harmoni-build.json') {
            if (-not [IO.File]::Exists("$Root/$Slot/$role/$name")) { return $false }
        }
    }
    if (-not [IO.File]::Exists("$Root/$Slot/viewer/viewer-worker.js")) { return $false }
    # Only check assets supplied by the live update. Other assets are served
    # from Program Files and maintained by the Windows installer.
    if ($Assets.Count -gt 1024) { return $false }
    foreach ($name in $Assets) {
        if ($name -isnot [string] -or $name -cnotmatch '\A(viewer|admin|verifier)/assets/[A-Za-z0-9][A-Za-z0-9._-]{0,119}\z' -or
            -not [IO.File]::Exists("$Root/files/$name")) { return $false }
    }
    return $true
}

function Get-ActiveWebRelease($HostRelease, [string]$WebRoot) {
    if ($WebRoot) {
        # This order is also used by nginx. Readers never hold up a switch.
        foreach ($slot in 'b','a') {
            $marker = Join-Path $WebRoot "$slot.json"
            if (-not [IO.File]::Exists($marker)) { continue }
            try {
                $stream = [IO.File]::Open($marker, 'Open', 'Read', 'Read,Delete')
                try {
                    $reader = [IO.StreamReader]::new($stream)
                    $active = $reader.ReadToEnd() | ConvertFrom-Json
                } finally { $stream.Dispose() }
                if ($active.host_hash -ceq $HostRelease.host_hash -and
                    $active.version -cmatch '\Av?\d{1,8}\.\d{1,8}\.\d{1,8}\z' -and
                    $active.revision -cmatch '\A[a-f0-9]{40}\z') {
                    # Keep the version even if files disappeared. An older release
                    # must never replace a newer site just because it needs repair.
                    if (-not (Test-WebFiles $WebRoot $slot $active.assets)) {
                        $active | Add-Member -Force -NotePropertyName incomplete -NotePropertyValue $true
                    }
                    return $active
                }
                break
            } catch [IO.FileNotFoundException] { continue }
            catch { break }
        }
    }
    return $HostRelease
}

# A panel restart leaves the bundled websites and host version intact.
# The active sites may be older than the panel but identical in content.
function Test-WebRecovery($Base, $Active, [string]$Tag) {
    if (-not $Base.version -or -not (Test-NewerRelease $Base.version $Tag)) { return $false }
    if ($Base.panel_version -ceq $Tag) {
        return $Base.panel_web_hash -cmatch '\A[a-f0-9]{64}\z' -and $Base.panel_revision -cmatch '\A[a-f0-9]{40}\z' -and
            ($Active.version -ceq $Tag -or (Test-NewerRelease $Active.version $Tag)) -and
            ($Active.incomplete -or $Active.web_hash -cne $Base.panel_web_hash)
    }
    return $Active.incomplete -and $Active.version -ceq $Tag -and
        (-not $Base.panel_version -or (Test-NewerRelease $Base.panel_version $Tag))
}

function Test-WebBuild($Actual, $Expected) {
    return $Actual.revision -ceq $Expected.revision -and
        ($Actual.version -ceq $Expected.version -or (-not $Expected.host_hash -and -not $Actual.version))
}

function Read-WebArchive([IO.Stream]$Stream, [string]$Version) {
    Add-Type -AssemblyName System.IO.Compression
    $Stream.Position = 0
    $archive = [IO.Compression.ZipArchive]::new($Stream, 'Read', $true)
    try {
        $files = @{}
        $total = 0L
        if ($archive.Entries.Count -gt 1024) { throw 'Too many files in the web update.' }
        foreach ($entry in $archive.Entries) {
            $name = $entry.FullName
            if (($name -cnotmatch '\A(viewer|admin|verifier)/(index\.html|harmoni-build\.json|assets/[A-Za-z0-9][A-Za-z0-9._-]*-[A-Za-z0-9_-]{8,}\.(js|css|png|jpg|jpeg|gif|svg|webp|avif|ico|woff|woff2|ttf|wasm|webmanifest|json))\z' -and
                $name -cne 'viewer/viewer-worker.js') -or $entry.Name.Length -gt 120 -or
                $entry.Name -match '^(con|prn|aux|nul|com[0-9]|lpt[0-9])\.' -or $files.ContainsKey($name)) {
                throw 'Unexpected or duplicate file in the web update.'
            }
            $total += $entry.Length
            if ($total -gt 128MB -or $entry.Length -le 0) { throw 'Invalid web update size.' }
            $bytes = [byte[]]::new($entry.Length)
            $inputStream = $entry.Open()
            try {
                $offset = 0
                while ($offset -lt $bytes.Length) {
                    $count = $inputStream.Read($bytes, $offset, $bytes.Length - $offset)
                    if (-not $count) { throw 'Incomplete web file.' }
                    $offset += $count
                }
                if ($inputStream.ReadByte() -ne -1) { throw 'Unexpected web file size.' }
            } finally { $inputStream.Dispose() }
            $files[$name] = $bytes
        }
    } finally { $archive.Dispose() }
    $revision = ''
    foreach ($role in 'viewer','admin','verifier') {
        if (-not $files["$role/index.html"] -or -not $files["$role/harmoni-build.json"] -or
            -not $files['viewer/viewer-worker.js']) { throw 'Missing a website in the update.' }
        $meta = [Text.Encoding]::UTF8.GetString($files["$role/harmoni-build.json"]) | ConvertFrom-Json
        $html = [Text.Encoding]::UTF8.GetString($files["$role/index.html"])
        $asset = [string]$meta.asset
        if ($meta.role -cne $role -or $meta.version -cne $Version -or $meta.revision -cnotmatch '\A[a-f0-9]{40}\z' -or
            ($revision -and $revision -cne $meta.revision) -or $asset -cnotmatch '\A/assets/[A-Za-z0-9._-]+\.js\z' -or
            -not $files["$role$asset"] -or -not $html.Contains('src="' + $asset + '"')) {
            throw "The $role site does not match this release."
        }
        foreach ($match in [regex]::Matches($html, '(?:src|href)="(/assets/[^"]+)"')) {
            if (-not $files[$role + $match.Groups[1].Value]) { throw "The $role site is missing an asset." }
        }
        $revision = $meta.revision
    }
    return @{ revision = $revision; files = $files }
}

function Write-WebFile([string]$Root, [string]$Name, [byte[]]$Bytes, [switch]$Immutable) {
    $path = $Root
    $parts = $Name.Split('/')
    for ($i = 0; $i -lt $parts.Length; $i++) {
        if (-not [IO.Directory]::Exists($path)) { [void][IO.Directory]::CreateDirectory($path) }
        if ([IO.File]::GetAttributes($path) -band [IO.FileAttributes]::ReparsePoint) { throw 'Unexpected link in the web update folder.' }
        $path = Join-Path $path $parts[$i]
    }
    $exists = [IO.File]::Exists($path)
    if ($exists -and $Immutable) {
        if (-not [Linq.Enumerable]::SequenceEqual([IO.File]::ReadAllBytes($path), $Bytes)) {
            throw 'An existing website asset has different content. The current sites are unchanged.'
        }
        return
    }
    $temp = Join-Path $Root ([guid]::NewGuid().ToString('N') + '.tmp')
    try {
        [IO.File]::WriteAllBytes($temp, $Bytes)
        if ($exists) { [IO.File]::Replace($temp, $path, [NullString]::Value) }
        else { [IO.File]::Move($temp, $path) }
    } finally { if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) } }
}

function Install-WebUpdate($Update, [string]$File, $HostRelease, [string]$WebRoot, [string]$ProgramRoot, $Progress) {
    if (-not $WebRoot -or -not [IO.Directory]::Exists($WebRoot) -or $Update.kind -cne 'web' -or
        $HostRelease.host_hash -cnotmatch '\A[a-f0-9]{64}\z' -or $Update.host_hash -cne $HostRelease.host_hash -or
        $Update.filename -cne "GPBB-Harmoni-Web-$($Update.version)-$($HostRelease.host_hash).zip") {
        throw 'These sites require a different version of the Windows host.'
    }
    $stream = [IO.File]::Open($File, 'Open','Read','Read')
    try {
        Assert-HarmoniDownload $Update $stream
        $package = Read-WebArchive $stream $Update.version
    } finally { $stream.Dispose() }
    $guard = [IO.File]::Open((Join-Path $WebRoot 'update.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
    try {
        $current = Get-ActiveWebRelease $HostRelease $WebRoot
        $recover = Test-WebRecovery $HostRelease $current $Update.version
        if (-not $recover -and (-not (Test-NewerRelease $current.version $Update.version) -or
            ($HostRelease.panel_version -and -not (Test-NewerRelease $HostRelease.panel_version $Update.version)))) {
            throw 'The website version changed. Check again.'
        }
        # Compare future panel releases with what is actually being served,
        # even when a previous website update superseded the bundled pages.
        $webFiles = foreach ($name in $package.files.Keys) {
            $role, $relative = $name.Split('/', 2)
            if ($role -eq 'viewer') { $role = 'client' }
            $stream = [IO.MemoryStream]::new($package.files[$name], $false)
            try { @{ path = "$role/dist/$relative"; sha256 = (Get-FileHash -InputStream $stream -Algorithm SHA256).Hash } }
            finally { $stream.Dispose() }
        }
        $active = @{ version = $Update.version; revision = $package.revision; host_hash = $HostRelease.host_hash
            web_hash = Get-HarmoniWebHash $webFiles }
        if ($Update.web_hash -and ($active.web_hash -cne $Update.web_hash -or $active.revision -cne $Update.revision)) {
            throw 'The websites do not match the selected Control Panel release.'
        }
        if ($recover -and $HostRelease.panel_version -ceq $Update.version -and
            ($active.web_hash -cne $HostRelease.panel_web_hash -or $active.revision -cne $HostRelease.panel_revision)) {
            throw 'The websites do not match the installed Control Panel release.'
        }
        if ($recover -and $current.version -ceq $Update.version -and $HostRelease.panel_version -cne $Update.version -and
            ($active.web_hash -cne $current.web_hash -or $active.revision -cne $current.revision)) {
            throw 'The replacement websites do not match the active release.'
        }
        $a = Join-Path $WebRoot 'a.json'
        $b = Join-Path $WebRoot 'b.json'
        $slot = if ([IO.File]::Exists($b) -or -not [IO.File]::Exists($a)) { 'a' } else { 'b' }
        $assets = [Collections.Generic.List[string]]::new()
        foreach ($name in $package.files.Keys) {
            $bytes = $package.files[$name]
            if ($name -match '^([^/]+)/assets/') {
                $base = if ($Matches[1] -eq 'viewer') { 'client' } else { $Matches[1] }
                $original = Join-Path $ProgramRoot "$base/dist/assets/$([IO.Path]::GetFileName($name))"
                if ([IO.File]::Exists($original)) {
                    if (-not [Linq.Enumerable]::SequenceEqual([IO.File]::ReadAllBytes($original), $bytes)) {
                        throw 'A bundled website asset has different content. The current sites are unchanged.'
                    }
                } else {
                    Write-WebFile $WebRoot "files/$name" $bytes -Immutable
                    $assets.Add($name)
                }
            } else { Write-WebFile $WebRoot "$slot/$name" $bytes }
        }
        if ($Progress.cancelled) { throw 'Update cancelled.' }
        $active.assets = $assets.ToArray()
        $marker = [Text.Encoding]::UTF8.GetBytes(($active | ConvertTo-Json -Compress))
        # A single atomic marker operation switches all three entry points.
        # When B is serving, A is fully prepared before B is unselected.
        Write-WebFile $WebRoot "$slot.json" $marker
        if ($slot -eq 'a' -and [IO.File]::Exists($b)) { [IO.File]::Delete($b) }
        return $active
    } finally { $guard.Dispose() }
}
