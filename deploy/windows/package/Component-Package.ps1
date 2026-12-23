. (Join-Path $PSScriptRoot '../launcher/ComponentLayout.ps1')

function Copy-HarmoniRuntimeLibraries([string]$Source, [string]$Destination) {
    # Use the prebuilt wheels as installed by pip. Keep modules, native libraries,
    # certificates, version metadata and notices. The checksums and wheel manifest
    # describe the shipped files and inputs, unlike pip's build-machine RECORD.
    $devModules = @(
        '__main__.py','cli.py','conftest.py','pytest_plugin.py','test_cases.py','testclient.py',
        'testing.py','testutils.py','mypy.py','mypy_plugin.py','_hypothesis_plugin.py','_configtool.py'
    )
    foreach ($file in Get-ChildItem -LiteralPath $Source -File -Recurse -Force) {
        $path = $file.FullName.Substring($Source.Length + 1).Replace('\','/')
        if ($path -match '^(bin|Scripts)/|(^|/)(__pycache__|tests|_examples|_pyinstaller|f2py|testing)/') { continue }
        # NumPy imports _pytesttester and AnyIO imports _testing during normal use.
        if ($file.Name -in $devModules -or $file.Name -like '_*_tests.*.pyd') { continue }
        if ($file.Extension -notin '.py','.pyd','.dll','.pem' -and
            $file.Name -notmatch '^(METADATA|WHEEL|LICENSE.*|LICENCE.*|NOTICE.*|COPYING.*)$' -and
            $path -notmatch '\.dist-info/licenses/') { continue }
        $target = Join-Path $Destination $path
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($target))
        [IO.File]::Copy($file.FullName, $target)
    }
}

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
