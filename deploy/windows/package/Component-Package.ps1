. (Join-Path $PSScriptRoot '../launcher/ComponentLayout.ps1')

function Write-HarmoniAssetHash([string]$File) {
    $hash = (Get-FileHash -LiteralPath $File -Algorithm SHA256).Hash.ToLowerInvariant()
    [IO.File]::WriteAllText("$File.sha256", "$hash  $([IO.Path]::GetFileName($File))", [Text.UTF8Encoding]::new($false))
}

function New-HarmoniComponentPackages([string]$Package, [string]$OutputPath, [string]$Version, $Files) {
    $ErrorActionPreference = 'Stop'
    $manifest = Join-Path $Package 'release.json'
    $release = Get-Content -LiteralPath $manifest -Raw -Encoding UTF8 | ConvertFrom-Json
    $actual = Get-HarmoniPartHashes $Files
    if ($Version -cnotmatch '\A[A-Za-z0-9._-]{1,48}\z' -or $release.version -cne $Version -or
        (Get-HarmoniPartsHostHash $release.parts) -cne $release.host_hash -or
        (Get-HarmoniPartsHostHash $actual) -cne $release.host_hash -or $actual.panel -cne $release.parts.panel) {
        throw 'The component manifest does not match the Windows release.'
    }
    $groups = [ordered]@{}
    foreach ($name in Get-HarmoniPartNames) { $groups[$name] = [Collections.Generic.List[string]]::new() }
    foreach ($entry in $Files) {
        $part = Get-HarmoniFilePart $entry.path
        if ($groups.Contains($part)) { $groups[$part].Add($entry.path) }
    }

    Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
    $output = [IO.Directory]::CreateDirectory($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputPath)).FullName
    foreach ($name in $groups.Keys) {
        $fingerprint = $release.parts.$name
        $target = Join-Path $output "GPBB-Harmoni-Part-$name-$Version-$fingerprint.zip"
        $archive = [IO.Compression.ZipFile]::Open($target, 'Create')
        try {
            foreach ($path in $groups[$name]) {
                [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($archive, (Join-Path $Package $path), $path)
            }
        } finally { $archive.Dispose() }
        Write-HarmoniAssetHash $target
        Write-Output $target
    }
    $target = Join-Path $output "GPBB-Harmoni-Release-$Version.json"
    [IO.File]::Copy($manifest, $target)
    Write-HarmoniAssetHash $target
    Write-Output $target
}
