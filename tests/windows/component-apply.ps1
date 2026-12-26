# Real commit, rollback, configuration rendering and repair archive creation
# on a disposable booth. All network, process and service calls are fakes.
$ErrorActionPreference = 'Stop'
$windows = Join-Path $PSScriptRoot '../../deploy/windows'
. (Join-Path $windows 'launcher/Common.ps1')
. (Join-Path $windows 'launcher/Updates.ps1')
. (Join-Path $windows 'installer/Apply-Components.ps1')
Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
$temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$leaf = 'Harmoni-upgrade-' + [guid]::NewGuid().ToString('N')
$fixture = Join-Path $temp $leaf
$av = Join-Path $fixture 'Data'
$booth = Join-Path $fixture 'Custom folder'
$old = Join-Path $fixture 'previous.zip'
$script:commands = [Collections.Generic.List[string]]::new()
function Set-SetupStep($Text) {}
function Assert-ProgramAccess($Item) {
    if (-not $Item.FullName.StartsWith("$fixture\")) { throw 'Outside the test booth.' }
}
function Get-ExistingService($Name) { return @{State='Stopped'} }
function Assert-Stopped { if ($script:live) { throw 'Fixture is live.' } }
function Get-RepairArchivePath($Hash) { Join-Path $av "repair-$Hash.zip" }
function Initialize-WebFolder($Release) { return (Join-Path $av "web/$($Release.version)-$($Release.revision)") }
function Invoke-Checked($Command,$Arguments) {
    $script:commands.Add([IO.Path]::GetFileName($Command))
    if ($Command -like '*nginx.exe' -and $script:invalid) { throw 'Invalid nginx configuration.' }
}
function Request-HarmoniUpdate {
    return @{ version = 'v2.0.0'; kind = 'parts'; hash = 'a' * 64; changed = @('config','server','ffmpeg') }
}
function Write-TestFile([string]$Name, [string]$Text) {
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Name))
    [IO.File]::WriteAllText($Name, $Text)
}
function Get-Record([string]$Tree,[string]$Name) {
    return @{path=$Name; sha256=(Get-FileHash -LiteralPath (Join-Path $Tree $Name)).Hash}
}
function New-HarmoniComponentStage($Plan,$Downloads,$Cache,$Stage,$Base) {
    $tree = Join-Path $Stage 'package'
    Write-TestFile "$tree/server/main.py" 'updated server'
    Write-TestFile "$tree/server/added.py" 'new file'
    Write-TestFile "$tree/tools/ffmpeg.exe" 'retained'
    Write-TestFile "$tree/admin/dist/index.html" 'new site'
    $defaults = Read-JsonFile (Join-Path $windows 'site-profile.example.json')
    $defaults.hosts.viewer | Add-Member -NotePropertyName new_setting -NotePropertyValue 'new default'
    [void][IO.Directory]::CreateDirectory("$tree/deploy/windows/nginx")
    Write-JsonFile "$tree/deploy/windows/site-profile.example.json" $defaults
    [IO.File]::Copy((Join-Path $windows 'nginx/Render-Config.ps1'),"$tree/deploy/windows/nginx/Render-Config.ps1")
    $new = @{ version='v2.0.0';revision='e'*40;host_hash='c'*64 }
    Write-JsonFile "$tree/release.json" $new
    $files = @(Get-ChildItem -LiteralPath $tree -Recurse -File | ForEach-Object {
        Get-Record $tree $_.FullName.Substring($tree.Length+1).Replace('\','/')
    })
    # The unchanged tools are in the repair image but never copied over the installed ones.
    foreach ($name in 'runtime/python.exe','nginx/nginx.exe','tools/cloudflared.exe') {
        Write-TestFile "$tree/$name" 'cached'
        $files += Get-Record $tree $name
    }
    Write-JsonFile "$tree/checksums.json" @{files=$files}
    return @{ package=$tree; release=$new; files=$files; previous=$initial }
}
function Assert-Failure([scriptblock]$Action,[string]$Reason) {
    try { & $Action } catch {
        if ($_.Exception.Message -notlike "*$Reason*") { throw }
        return
    }
    throw "Missing error for $Reason."
}
try {
    $baseRelease = @{version='v1.0.0';revision='d'*40;host_hash='b'*64}
    [void][IO.Directory]::CreateDirectory("$av/web/v1.0.0-$('d'*40)")
    $site = Read-JsonFile (Join-Path $windows 'site-profile.example.json')
    $site.hosts.viewer.hostname = 'my-custom.example.org'
    $site.recordings_directory = 'D:\recordings'
    Write-JsonFile "$av/site-profile.json" $site
    Write-TestFile "$av/nginx/nginx.conf" 'previous nginx config'
    Write-TestFile "$av/connector/token.txt" 'untouched'
    Write-TestFile "$av/operator/preferences.json" 'untouched'
    Write-TestFile $old 'previous repair package'
    $originalHash = (Get-FileHash -LiteralPath $old).Hash
    [IO.File]::Move($old,(Get-RepairArchivePath $originalHash))
    Write-JsonFile "$av/repair-source.json" @{archive_sha256=$originalHash}
    $initial = @(foreach ($name in 'server/main.py','deploy/windows/launcher/runtime.py','tools/ffprobe.exe',
        'admin/dist/index.html','client/dist/index.html',
        'verifier/dist/index.html','runtime/python.exe','nginx/nginx.exe','tools/cloudflared.exe') {
        Write-TestFile "$booth/$name" 'unchanged'
        Get-Record $booth $name
    })
    Write-TestFile "$booth/server/unrelated.txt" 'keep'
    Write-JsonFile "$booth/release.json" $baseRelease
    Write-JsonFile "$booth/harmoni-install.json" @{install_location=$booth;files=@($initial.path)}
    $action = { Invoke-HarmoniComponentUpgrade $booth $av ('a'*32) ('a'*64) }
    Assert-Failure { Invoke-HarmoniComponentUpgrade $booth $av ('b'*32) ('b'*64) } 'changed'
    $script:live = $true
    Assert-Failure $action 'Fixture is live'
    $script:live = $false
    $script:invalid = $true
    Assert-Failure $action 'previous files were restored'
    if ((Read-JsonFile "$booth/release.json").version -ne 'v1.0.0' -or
        (Read-JsonFile "$av/repair-source.json").archive_sha256 -ne $originalHash -or
        [IO.File]::Exists("$booth/server/added.py") -or -not [IO.File]::Exists("$booth/deploy/windows/launcher/runtime.py") -or
        -not [IO.File]::Exists("$booth/tools/ffprobe.exe") -or
        [IO.File]::ReadAllText("$av/nginx/nginx.conf") -ne 'previous nginx config' -or
        [IO.File]::ReadAllText("$booth/server/main.py") -ne 'unchanged' -or
        [IO.File]::Exists("$av/component-update.json")) { throw 'Failed rollback.' }
    $script:invalid = $false
    & $action
    if ((Read-JsonFile "$booth/release.json").version -ne 'v2.0.0' -or
        (Read-JsonFile "$av/repair-source.json").archive_sha256 -eq $originalHash -or
        [IO.File]::Exists("$booth/deploy/windows/launcher/runtime.py") -or -not [IO.File]::Exists("$booth/server/added.py") -or
        [IO.File]::Exists("$booth/tools/ffprobe.exe") -or -not [IO.File]::Exists("$booth/tools/ffmpeg.exe") -or
        [IO.File]::ReadAllText("$booth/server/main.py") -ne 'updated server' -or
        [IO.File]::ReadAllText("$booth/server/unrelated.txt") -ne 'keep' -or
        [IO.File]::ReadAllText("$av/connector/token.txt") -ne 'untouched' -or
        [IO.File]::ReadAllText("$av/operator/preferences.json") -ne 'untouched') { throw 'Unexpected program or booth changes.' }
    $saved = Read-JsonFile "$av/site-profile.json"
    $config = [IO.File]::ReadAllText("$av/nginx/nginx.conf")
    if ($saved.hosts.viewer.hostname -ne 'my-custom.example.org' -or $saved.hosts.viewer.new_setting -ne 'new default' -or
        $saved.recordings_directory -ne 'D:\recordings' -or -not $config.Contains('my-custom.example.org') -or
        -not $config.Contains('web/v2.0.0-')) { throw 'Configuration migration failed.' }
    foreach ($port in 80,8080,8090) {
        if (-not $config.Contains("listen [::1]:$port;") -or -not $config.Contains("listen 127.0.0.1:$port;")) {
            throw "The upgrade failed to add both localhost listeners for $port."
        }
    }
    foreach ($name in 'runtime/python.exe','nginx/nginx.exe','tools/cloudflared.exe') {
        if ([IO.File]::ReadAllText("$booth/$name") -ne 'unchanged') { throw "Replaced unchanged $name." }
    }
    if ('python.exe' -notin $commands -or 'nginx.exe' -notin $commands -or 'cloudflared.exe' -in $commands) { throw 'Wrong update checks.' }
    $commands.Clear()
    Test-HarmoniRuntimeUpdate $booth $av @('packages','cloudflared','ffmpeg')
    if (($commands -join ',') -cne 'python.exe,cloudflared.exe,ffmpeg.exe') { throw 'Incorrect dependency checks.' }
    $id = [guid]::NewGuid().ToString('N')
    $undoFile = "$av/update-$id/undo/0"
    Write-TestFile $undoFile 'recovered'
    Write-JsonFile "$av/component-update.json" @{id=$id;program=$booth;files=@(@{
        path='server/main.py';existed=$true;sha256=(Get-FileHash -LiteralPath $undoFile).Hash
    })}
    # A panel recovery request must not restore a host transaction, even
    # with the right ID or an incorrectly labeled file list.
    Assert-Failure { Undo-HarmoniChanges $booth $av -PanelId $id } 'not the selected'
    $record = Read-JsonFile "$av/component-update.json"
    $record | Add-Member -NotePropertyName panel_only -NotePropertyValue $true
    Write-JsonFile "$av/component-update.json" $record
    Assert-Failure { Undo-HarmoniChanges $booth $av -PanelId $id } 'change the host'
    if ([IO.File]::ReadAllText("$booth/server/main.py") -ne 'updated server') { throw 'Panel recovery changed the host.' }
    Undo-HarmoniChanges $booth $av
    if ([IO.File]::ReadAllText("$booth/server/main.py") -ne 'recovered') { throw 'Interrupted update could not be restored.' }
    $script:live = $true
    $panelFile = 'deploy/windows/launcher/ControlPanel.ps1'
    Write-TestFile "$booth/$panelFile" 'previous panel'
    $previous = Get-Record $booth $panelFile
    $programEntry = @{ path=$panelFile; source=$undoFile }
    $transactionId = [guid]::NewGuid().ToString('N')
    Assert-Failure {
        Install-HarmoniChanges $booth $av $transactionId @($programEntry) -PanelOnly -Validate {
            $record = Read-JsonFile "$av/component-update.json"
            if (-not $record.panel_only -or $record.id -ne $transactionId) { throw 'Panel recovery marker missing.' }
            throw 'simulated panel validation failure'
        }
    } 'simulated panel validation failure'
    if ((Get-Record $booth $panelFile).sha256 -ne $previous.sha256) { throw 'Panel rollback failed.' }
    # Simulate power to the host staying on while only the setup process dies.
    $panelId = [guid]::NewGuid().ToString('N')
    Write-TestFile "$av/update-$panelId/undo/0" 'previous panel'
    Write-TestFile "$booth/$panelFile" 'partially updated panel'
    Write-JsonFile "$av/component-update.json" @{id=$panelId;program=$booth;panel_only=$true;files=@(@{
        path=$panelFile;existed=$true;sha256=$previous.sha256
    })}
    Assert-Failure { Undo-HarmoniChanges $booth $av -PanelId $transactionId } 'not the selected'
    Undo-HarmoniChanges $booth $av -PanelId $panelId
    if ((Get-Record $booth $panelFile).sha256 -ne $previous.sha256 -or [IO.File]::Exists("$av/component-update.json")) {
        throw 'Live panel recovery did not restore access.'
    }
    Assert-Failure { Get-HarmoniChangeTarget @{machine=$true;path='connector/token.txt'} $booth $av } 'cannot change'
    Assert-Failure { Get-HarmoniChangeTarget @{path='server/../bad.py'} $booth $av } 'unsafe'
    Write-Output 'Component update, profile preservation, skipped binaries, validation, rollback and interruption recovery passed.'
} finally {
    if ([IO.Path]::GetFullPath($fixture) -ceq "$temp\$leaf" -and (Test-Path -LiteralPath $fixture)) {
        Remove-Item -LiteralPath $fixture -Recurse -Force
    }
}
