# Windows PowerShell tests with synthetic files only.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../../deploy/windows/package/Web-Package.ps1')
$utf8 = [Text.UTF8Encoding]::new($false)
$leaf = 'harmoni-web-' + [Guid]::NewGuid().ToString('N')
$temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$root = Join-Path $temp $leaf
$tag = 'v1.2.3'
$revision = 'a' * 40

function Write-Fixture([string]$Name, [string]$Body = "a`nb`n") {
    $path = Join-Path $root $Name
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
    [IO.File]::WriteAllText($path, $Body, $utf8)
}

function Assert-Rejected([scriptblock]$Action) {
    try { & $Action | Out-Null } catch { return }
    throw "Unexpectedly accepted $Action."
}

try {
    $hostFiles = @(
        'server/main.py','server/extra.py','server/requirements.txt','server/hosted_requirements.txt',
        'deploy/windows/package/components.json','deploy/windows/package/requirements-win-x64.txt',
        'deploy/windows/launcher/Controller.ps1','deploy/windows/nginx/Render-Config.ps1',
        'shared/theme.json','shared/theme.css','shared/brand/sign.svg','audio_samples/test.wav',
        'README.md','LICENSE','docs/guide.md','docs/images/logo.png'
    )
    foreach ($name in $hostFiles) { Write-Fixture $name }
    $identity = Get-HarmoniHostHash -Repository $root
    if ($identity -cne '14c8d7a40d81633265a546440f79ee8bdb4b63f6b6dc7aebf885112d40e2d8b9') {
        throw "Host fingerprint drifted across platforms. Got $identity."
    }
    foreach ($name in $hostFiles) {
        Write-Fixture $name 'modified'
        if ((Get-HarmoniHostHash -Repository $root) -ceq $identity) { throw "Missed host change to $name." }
        Write-Fixture $name
    }
    Write-Fixture 'server/main.py' "a`r`nb`r`n"
    foreach ($name in 'admin/src/App.tsx','client/package-lock.json','verifier/src/index.css','shared/web-update.ts',
        'shared/tailwind-theme.cjs','docs/notes/plan.md','server/test_main.py','server/tests/a.py',
        'deploy/windows/launcher/__pycache__/a.pyc','deploy/windows/launcher/Open-Harmoni.exe') {
        Write-Fixture $name
    }
    if ((Get-HarmoniHostHash -Repository $root) -cne $identity) { throw 'Unrelated changes affect host compatibility.' }
    Write-Fixture 'server/new.py'
    if ((Get-HarmoniHostHash -Repository $root) -ceq $identity) { throw 'Added host file not detected.' }
    [IO.File]::Delete((Join-Path $root 'server/main.py'))
    Assert-Rejected { Get-HarmoniHostHash -Repository $root }

    $archivePaths = @('viewer/viewer-worker.js')
    foreach ($role in 'viewer','admin','verifier') {
        $folder = if ($role -eq 'viewer') { 'client' } else { $role }
        $module = 'assets/index-abcd1234.js'
        $style = 'assets/index-WXYZ7890.css'
        $archivePaths += @("$role/index.html","$role/harmoni-build.json","$role/$module","$role/$style")
        Write-Fixture "$folder/dist/$module" 'console.log("test")'
        Write-Fixture "$folder/dist/$style" 'html { color: navy }'
        Write-Fixture "$folder/dist/index.html" ('<script src="/{0}"></script>' -f $module)
        Write-Fixture "$folder/dist/harmoni-build.json" (@{
            version = $tag; revision = $revision; role = $role; asset = "/$module"
        } | ConvertTo-Json)
    }
    Write-Fixture 'client/dist/viewer-worker.js' '// service worker'
    $web = New-HarmoniWebPackage -Package $root -OutputPath $root -Version $tag -HostHash $identity
    if ([IO.Path]::GetFileName($web) -cne "GPBB-Harmoni-Web-$tag-$identity.zip") { throw 'Incorrect package name.' }
    $zip = [IO.Compression.ZipFile]::OpenRead($web)
    try {
        if (Compare-Object $archivePaths $zip.Entries.FullName -CaseSensitive) { throw 'Unexpected website archive layout.' }
    } finally { $zip.Dispose() }

    $other = Join-Path $root 'rejected'
    Assert-Rejected { New-HarmoniWebPackage $root $other 'v1.2.4' $identity }
    Write-Fixture 'admin/dist/unexpected.exe'
    Assert-Rejected { New-HarmoniWebPackage $root $other $tag $identity }
    [IO.File]::Delete((Join-Path $root 'admin/dist/unexpected.exe'))
    [IO.File]::Delete((Join-Path $root 'client/dist/viewer-worker.js'))
    Assert-Rejected { New-HarmoniWebPackage $root $other $tag $identity }
    Write-Output 'Host fingerprint, skipped releases, website archive layout and validation passed.'
} finally {
    if ([IO.Path]::GetFullPath($root) -ceq "$temp\$leaf" -and (Test-Path -LiteralPath $root)) {
        Remove-Item -LiteralPath $root -Recurse -Force
    }
}
