# Build the same plan in the panel and in the elevated installer. Only GitHub
# release metadata supplies download locations and hashes, never the local cache.
function Get-HarmoniPartPlan($Base, $Release) {
    if (-not $Base.parts -or -not ($Release.assets.name -match '^GPBB-Harmoni-(Part|Release)-')) { return }
    $tag = [string]$Release.tag_name
    if ($Release.draft -or $Release.prerelease -or -not (Test-NewerRelease $Base.version $tag) -or
        ($Base.panel_version -and -not (Test-NewerRelease $Base.panel_version $tag))) {
        throw 'A newer stable release is required for component updates.'
    }
    if ((Get-HarmoniPartsHostHash $Base.parts) -cne $Base.host_hash) {
        throw 'The installed component record is inconsistent. Repair Harmoni before updating.'
    }
    $keys = @(Get-HarmoniPartNames)
    $escapedTag = [regex]::Escape($tag)
    $parts = @{}
    $assets = @{}
    foreach ($asset in $Release.assets) {
        $name = [string]$asset.name
        if ($name -notmatch '^GPBB-Harmoni-(Part|Release|Web)-' -or $name -cmatch '\.sha256\z') { continue }
        if ($name -cmatch "\AGPBB-Harmoni-Part-([a-z]+)-$escapedTag-([0-9a-f]{64})\.zip\z" -and $Matches[1] -cin $keys) {
            $key = $Matches[1]
            $parts[$key] = $Matches[2]
            $limit = 1GB
        } elseif ($name -cmatch "\AGPBB-Harmoni-Web-$escapedTag-([0-9a-f]{64})\.zip\z") {
            $key = 'web'
            $targetHash = $Matches[1]
            $limit = 64MB
        } elseif ($name -cmatch "\AGPBB-Harmoni-Release-$escapedTag\.json\z") {
            $key = 'release'
            $limit = 1MB
        } else { throw 'Unrecognized component in this release. Check again later.' }
        $url = "https://github.com/justhalf/harmoni/releases/download/$tag/$name"
        if ($assets.ContainsKey($key) -or $asset.state -cne 'uploaded' -or
            -not [string]::Equals($url, $asset.browser_download_url, [StringComparison]::Ordinal) -or
            ($asset.size -isnot [int] -and $asset.size -isnot [long]) -or $asset.size -le 0 -or $asset.size -gt $limit -or
            $asset.digest -isnot [string] -or $asset.digest -cnotmatch '\Asha256:([a-f0-9]{64})\z') {
            throw "GitHub has no unique verified $key package. Check again later."
        }
        $assets[$key] = @{ part = $key; filename = $name; url = $url; size = [long]$asset.size; hash = $Matches[1] }
    }
    if (-not $assets.release -or -not $assets.web -or $parts.Count -ne $keys.Count -or
        (Get-HarmoniPartsHostHash $parts) -cne $targetHash) {
        throw 'The components and websites do not form a complete release. Check again later.'
    }
    # Compare against this PC, including skipped releases. Never combine the
    # new backend with the previous release's active website overlay.
    $changed = @($keys | Where-Object { $parts[$_] -cne $Base.parts.$_ })
    if (-not $changed.Count) { return }
    $files = @($assets.release, $assets.web) + @($changed | ForEach-Object { $assets[$_] })
    $size = 0L
    foreach ($file in $files) { $size += $file.size }
    if ($size -gt 1GB) { throw 'The combined update is too large. Use the full installer.' }
    $identity = foreach ($file in $files) { "$($file.filename) $($file.hash) $($file.size)" }
    $hash = Get-HarmoniManifestHash $identity
    return @{
        state = 'available'; kind = 'parts'; version = $tag; host_hash = $targetHash; parts = $parts
        changed = $changed; hash = $hash; size = $size; files = $files; message = "Harmoni $tag is available."
        base_web_hash = $Base.web_hash; active_web_hash = $Base.web_hash
    }
}

function Test-HarmoniPanelUpdate($Plan, $Target) {
    return $Plan.changed.Count -eq 1 -and $Plan.changed[0] -ceq 'panel' -and
        $Plan.active_web_hash -is [string] -and $Plan.active_web_hash -cmatch '\A[a-f0-9]{64}\z' -and
        $Target.web_hash -is [string] -and $Target.web_hash -ceq $Plan.active_web_hash
}

function Assert-HarmoniPartRelease($Plan, $Target) {
    if ($Target.version -isnot [string] -or $Target.version -cne $Plan.version -or
        $Target.revision -isnot [string] -or $Target.revision -cnotmatch '\A[0-9a-f]{40}\z' -or
        $Target.host_hash -isnot [string] -or $Target.host_hash -cne $Plan.host_hash -or
        (Get-HarmoniPartsHostHash $Target.parts) -cne $Plan.host_hash) {
        throw 'The downloaded release does not match the selected Harmoni update.'
    }
    foreach ($key in Get-HarmoniPartNames) {
        if ($Target.parts.$key -cne $Plan.parts.$key) { throw "The $key fingerprint changed. Check for updates again." }
    }
    foreach ($name in 'python','nginx','cloudflared','ffmpeg','winsw') {
        $spec = $Target.components.$name
        if ($spec.version -isnot [string] -or $spec.version -cnotmatch '\A[0-9][a-zA-Z0-9._+-]{0,47}\z' -or
            $spec.sha256 -isnot [string] -or $spec.sha256 -cnotmatch '\A[0-9a-f]{64}\z') {
            throw "The release contains invalid $name version information."
        }
    }
}

function Test-HarmoniWebReuse($Plan, $Target) {
    if ($Plan.base_web_hash -cnotmatch '\A[a-f0-9]{64}\z' -or $Plan.base_web_hash -cne $Target.web_hash) { return $false }
    foreach ($app in 'client','admin','verifier') {
        $json = $Target.web_build.$app
        if ($json -isnot [string] -or $json.Length -gt 4096) { throw 'The website build record is invalid.' }
        $item = $json | ConvertFrom-Json
        $role = if ($app -eq 'client') { 'viewer' } else { $app }
        if ($item.version -cne $Target.version -or $item.revision -cne $Target.revision -or $item.role -cne $role) {
            throw 'The website build record does not match this release.'
        }
    }
    return $true
}

# Use the same booth cache for parts, websites and full installers so removal
# can verify the downloads even when resumed from another Windows desktop.
function Get-HarmoniUpdateFolder([string]$DataRoot, [string]$Hash, [switch]$Create) {
    if (-not $DataRoot -or $Hash -notmatch '\A[a-f0-9]{64}\z') { throw 'Invalid update cache identity.' }
    $operator = Join-Path $DataRoot 'operator'
    $cache = Join-Path $operator 'Updates'
    $folder = Join-Path $cache $Hash.Substring(0,32).ToLowerInvariant()
    foreach ($path in $DataRoot,$operator,$cache,$folder) {
        if ($Create) { [void][IO.Directory]::CreateDirectory($path) }
        if ([IO.File]::GetAttributes($path) -band [IO.FileAttributes]::ReparsePoint) {
            throw 'Unexpected link in the update folder.'
        }
    }
    return $folder
}

function Save-HarmoniParts($Update, $Progress, [Parameter(Mandatory)][string]$DataRoot) {
    $folder = Get-HarmoniUpdateFolder $DataRoot $Update.hash -Create
    $Progress.total = $Update.size
    $Progress.offset = 0L
    $Progress.panelOnly = $false
    $Progress.viewWeb = $null
    $reuseWeb = $false
    foreach ($asset in $Update.files) {
        if ($Progress.cancelled) { throw 'Download cancelled.' }
        if ($asset.part -eq 'web' -and $reuseWeb) { continue }
        $path = Save-HarmoniUpdate $asset $Progress $folder
        if ($asset.part -eq 'release') {
            $target = [IO.File]::ReadAllText($path) | ConvertFrom-Json
            Assert-HarmoniPartRelease $Update $target
            $panelOnly = Test-HarmoniPanelUpdate $Update $target
            # A combined view release switches its sites with the existing
            # unprivileged web updater before offering the panel restart.
            if ($Update.changed.Count -eq 1 -and $Update.changed[0] -ceq 'panel') {
                if ($target.web_hash -isnot [string] -or $target.web_hash -cnotmatch '\A[a-f0-9]{64}\z') {
                    throw 'Missing website fingerprint in the panel release.'
                }
                $reuseWeb = $panelOnly
                if (-not $panelOnly) {
                    $Progress.viewWeb = @{ web_hash = $target.web_hash; revision = $target.revision }
                }
            } else { $reuseWeb = Test-HarmoniWebReuse $Update $target }
            if ($reuseWeb) { $Progress.total -= ($Update.files | Where-Object part -eq 'web').size }
        }
        $Progress.offset += $asset.size
    }
    $Progress.panelOnly = $panelOnly
    return $folder
}
