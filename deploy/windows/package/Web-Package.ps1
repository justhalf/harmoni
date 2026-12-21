# The host fingerprint covers the inputs to the Windows build, not git history,
# compiler timestamps, or the release version. Compare to the installed host
# even if a booth skips one or more releases.
function Get-HarmoniHostHash {
    param([Parameter(Mandatory)][string]$Repository)
    $ErrorActionPreference = 'Stop'
    $root = (Get-Item -LiteralPath $Repository).FullName
    $inputs = @(
        # These are the files copied by Build-Package.ps1 and build_help.py.
        foreach ($file in 'server/main.py','server/requirements.txt','server/hosted_requirements.txt',
            'deploy/windows/package/components.json','deploy/windows/package/requirements-win-x64.txt') {
            if (-not [IO.File]::Exists((Join-Path $root $file))) { throw "Missing host input $file." }
        }
        Get-ChildItem -LiteralPath (Join-Path $root 'server') -File -Filter '*.py' | Where-Object Name -NotLike 'test_*'
        foreach ($file in 'server/requirements.txt','server/hosted_requirements.txt','shared/theme.json',
            'shared/theme.css','README.md','LICENSE') {
            Get-Item -LiteralPath (Join-Path $root $file)
        }
        foreach ($folder in 'deploy','audio_samples','shared/brand') {
            Get-ChildItem -LiteralPath (Join-Path $root $folder) -File -Recurse
        }
        Get-ChildItem -LiteralPath (Join-Path $root 'docs') -File -Filter '*.md'
        $images = Join-Path $root 'docs/images'
        if (Test-Path -LiteralPath $images -PathType Container) { Get-ChildItem -LiteralPath $images -File -Recurse }
    )
    [string[]]$paths = foreach ($inputFile in $inputs) {
        $path = $inputFile.FullName.Substring($root.Length + 1).Replace('\','/')
        if ($path -notmatch '(^|/)(__pycache__|\.pytest_cache)/|\.py[co]$|^deploy/windows/launcher/Open-Harmoni\.exe$') {
            $path
        }
    }
    [Array]::Sort($paths, [StringComparer]::Ordinal)
    $utf8 = [Text.UTF8Encoding]::new($false, $true)
    $manifest = [Text.StringBuilder]::new()
    $hash = [Security.Cryptography.SHA256]::Create()
    try {
        foreach ($path in $paths) {
            $file = Join-Path $root $path
            if ($path -match '\.(ps1|psm1|py|cs|cmd|json|md|txt|css|svg|conf|xml|html)$|^LICENSE$') {
                $source = $utf8.GetString([IO.File]::ReadAllBytes($file)).Replace("`r`n","`n")
                $digest = [BitConverter]::ToString($hash.ComputeHash($utf8.GetBytes($source))).Replace('-', '')
            } else {
                $digest = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash
            }
            [void]$manifest.Append($digest.ToLowerInvariant()).Append('  ').Append($path).Append("`n")
        }
        return [BitConverter]::ToString($hash.ComputeHash($utf8.GetBytes($manifest.ToString()))).Replace('-', '').ToLowerInvariant()
    } finally { $hash.Dispose() }
}

function New-HarmoniWebPackage {
    param(
        [Parameter(Mandatory)][string]$Package,
        [Parameter(Mandatory)][string]$OutputPath,
        [Parameter(Mandatory)][string]$Version,
        [Parameter(Mandatory)][string]$HostHash
    )
    $ErrorActionPreference = 'Stop'
    if ($Version -cnotmatch '\A[A-Za-z0-9._-]{1,48}\z' -or $HostHash -cnotmatch '\A[a-f0-9]{64}\z') {
        throw 'Invalid website release identity.'
    }
    Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
    $roles = [ordered]@{ viewer = 'client'; admin = 'admin'; verifier = 'verifier' }
    # Verify the actual ZIP with the same reader the Control Panel will use.
    . (Join-Path $PSScriptRoot '../launcher/WebUpdates.ps1')
    $content = [IO.MemoryStream]::new()
    try {
        $archive = [IO.Compression.ZipArchive]::new($content, 'Create', $true)
        try {
            foreach ($role in $roles.Keys) {
                $dist = (Get-Item -LiteralPath (Join-Path $Package "$($roles[$role])/dist")).FullName
                foreach ($file in Get-ChildItem -LiteralPath $dist -Recurse -File -Force) {
                    $relative = $file.FullName.Substring($dist.Length + 1).Replace('\','/')
                    [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($archive, $file.FullName, "$role/$relative")
                }
            }
        } finally { $archive.Dispose() }
        if ($content.Length -gt 64MB) { throw 'Website package exceeds 64 MiB.' }
        [void](Read-WebArchive -Stream $content -Version $Version)

        $output = [IO.Directory]::CreateDirectory($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputPath)).FullName
        $target = Join-Path $output "GPBB-Harmoni-Web-$Version-$HostHash.zip"
        $fileStream = [IO.File]::Open($target, 'CreateNew', 'Write', 'None')
        try { $content.WriteTo($fileStream) } finally { $fileStream.Dispose() }
    } finally { $content.Dispose() }
    return $target
}
