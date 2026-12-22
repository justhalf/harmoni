# Shared by the release builder and the installed updater. Each program file
# has one owner. Machine settings, service state and credentials have none.
function Get-HarmoniPartNames {
    'server', 'config', 'packages', 'python', 'nginx', 'cloudflared', 'ffmpeg', 'windows', 'panel'
}

function Get-HarmoniFilePart([string]$Path) {
    # Use canonical, package-relative ZIP names, including on Windows. Reject
    # alternate spellings that would alias another file during extraction.
    if (-not $Path -or $Path -match '[\\:<>|?*"~\x00-\x1f]|^/|/$|//|[ .](/|$)|(^|/) ' -or
        $Path -match '(^|/)(CON|PRN|AUX|NUL|COM[0-9]|LPT[0-9])(\.|/|$)') {
        throw 'The Harmoni package contains an unsafe file path.'
    }
    # More specific rules must also match Windows case variants. For example,
    # changing the case of components.json must not move it into Windows.
    # The panel and offline Help share the palette. Website builds bundle
    # their own styles. Keep installer artwork and service code in the host.
    if (Test-HarmoniPanelFile $Path) { return 'panel' }
    switch -Regex ($Path) {
        '^(release\.json|checksums\.json|deploy/windows/package/components\.json)$' { return 'metadata' }
        '^(admin|client|verifier)/dist/.+$' { return 'web' }
        '^(server/[^/]+\.py|deploy/windows/launcher/(runtime|audio_setup)\.py)$' { return 'server' }
        '^((deploy/windows|help)/site-profile\.example\.json|deploy/windows/nginx/Render-Config\.ps1)$' { return 'config' }
        '^(server/(hosted_)?requirements\.txt|deploy/windows/package/requirements-win-x64\.txt|wheel-manifest\.json)$' { return 'packages' }
        '^runtime/site-packages/((bin|Scripts)/|(.*/)?__pycache__/|.*\.py[co]$)' { throw 'Unexpected Python build output.' }
        '^runtime/site-packages/.+$' { return 'packages' }
        '^runtime/.+$' { return 'python' }
        '^(nginx/(nginx\.exe|mime\.types)|licenses/nginx/.+)$' { return 'nginx' }
        '^(tools/cloudflared\.exe|licenses/cloudflared-LICENSE\.txt)$' { return 'cloudflared' }
        '^(tools/ff(mpeg|probe)\.exe|licenses/FFmpeg-LICENSE\.txt)$' { return 'ffmpeg' }
        '^(tools/WinSW\.exe|licenses/((winsw|Harmoni)-LICENSE\.txt|THIRD-PARTY\.md)|Install Harmoni\.cmd)$' { return 'windows' }
        '^(deploy/windows/(installer|launcher|package)/[^/]+|audio_samples/.+|help/.+|shared/brand/.+)$' { return 'windows' }
        default { throw "No Harmoni component owns $Path." }
    }
}

function Test-HarmoniPanelFile([string]$Path) {
    return $Path -match '\Adeploy/windows/launcher/((ControlPanel|PanelLayout|Settings|UpdateView)\.ps1|DisplayForm\.cs)\z' -or
        $Path -match '\Ashared/theme\.(css|json)\z' -or
        $Path -match '\Ahelp/([a-z0-9_-]+\.html|images/[a-z0-9_-]+\.(png|jpg|svg|webp))\z'
}

function Get-HarmoniManifestHash([string[]]$Lines) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes(($Lines -join "`n") + "`n")
        return [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '').ToLowerInvariant()
    } finally { $sha.Dispose() }
}

function Get-HarmoniWebHash($Files) {
    # The metadata changes on every release. The pages, scripts, styles and
    # worker determine whether this PC actually needs another website ZIP.
    $lines = [Collections.Generic.List[string]]::new()
    foreach ($entry in $Files) {
        if ($entry.path -cmatch '^(client|admin|verifier)/dist/(?!harmoni-build\.json$)') {
            $lines.Add("$($entry.path) $($entry.sha256.ToLowerInvariant())")
        }
    }
    if (-not $lines.Count) { throw 'Missing website build files.' }
    $lines.Sort([StringComparer]::Ordinal)
    return Get-HarmoniManifestHash $lines.ToArray()
}

function Get-HarmoniPartsHostHash($Parts) {
    $keys = if ($Parts -is [Collections.IDictionary]) { @($Parts.Keys) } else { @($Parts.PSObject.Properties.Name) }
    $names = @(Get-HarmoniPartNames)
    if ($keys.Count -ne $names.Count) { throw 'Incorrect number of Harmoni components.' }
    $lines = foreach ($name in $names) {
        if ($keys -cnotcontains $name -or $Parts.$name -isnot [string] -or $Parts.$name -cnotmatch '\A[a-f0-9]{64}\z') {
            throw "Invalid fingerprint for $name."
        }
        # A new view never changes the server's website compatibility.
        # Its fingerprint is checked separately on every build and install.
        if ($name -cne 'panel') { "$name $($Parts.$name)" }
    }
    return Get-HarmoniManifestHash $lines
}

function Get-HarmoniPartHashes($Files) {
    $groups = [ordered]@{}
    foreach ($name in Get-HarmoniPartNames) { $groups[$name] = [Collections.Generic.List[string]]::new() }
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in $Files) {
        $path = $entry.path
        $part = Get-HarmoniFilePart $path
        if (-not $seen.Add($path) -or $entry.sha256 -notmatch '\A[a-f0-9]{64}\z') { throw "Invalid checksum entry for $path." }
        if ($part -in 'metadata','web') { continue }
        # The .NET compiler emits a new module identifier on every build.
        # Its sources, options and icon are in the Windows group. pip writes
        # machine-specific console launcher paths into its installation records.
        # The sorted wheel manifest covers the original wheels, including transitives.
        if ($path -ieq 'deploy/windows/launcher/Open-Harmoni.exe' -or
            $path -match '^runtime/site-packages/[^/]+\.dist-info/RECORD$') { continue }
        $groups[$part].Add("$path $($entry.sha256.ToLowerInvariant())")
    }
    $parts = [ordered]@{}
    foreach ($name in $groups.Keys) {
        if (-not $groups[$name].Count) { throw "Missing files for $name." }
        $groups[$name].Sort([StringComparer]::Ordinal)
        $parts[$name] = Get-HarmoniManifestHash $groups[$name].ToArray()
    }
    return $parts
}
