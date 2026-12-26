# Disposable filesystem fixtures only. No real services, tasks or reboot queue.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../../deploy/windows/installer/Remove-OwnedFiles.ps1')
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('Harmoni cleanup ' + [guid]::NewGuid().ToString('N'))
$program = Join-Path $fixture 'Program'
$data = Join-Path $fixture 'Machine'
$recovery = Join-Path $fixture 'Recovery'
$connector = 'GpbbHarmoniConnector'
$nginx = 'GpbbHarmoniNginx'
$taskName = 'GPBB Harmoni orphan cleanup'
$registrations = @{}
$requested = [Collections.Generic.List[string]]::new()
$deleted = [Collections.Generic.List[string]]::new()
$fail = ''
$inventory = @{
    install_location = $program
    installation_id = [guid]::NewGuid().ToString('N')
    files = @(
        'deploy/windows/launcher/Open-Harmoni.exe','deploy/windows/installer/Install-Harmoni.ps1',
        'server/main.py','runtime/python.exe','runtime/site-packages/example/module.py',
        'tools/ffmpeg.exe','tools/cloudflared.exe','nginx/nginx.exe','admin/dist/index.html'
    )
}
function Get-HarmoniRemovalService($Name) { return $registrations[$Name] }
function Get-HarmoniRemovalTask { return $registrations[$taskName] }
function Remove-HarmoniRegistration($Entry, $Name) {
    if ($Entry -ne $registrations[$Name]) { throw 'Wrong registration.' }
    $deleted.Add($Name)
    if ($fail -ne $Name) { $registrations.Remove($Name) }
}
function Request-HarmoniRebootDeletion($Path) {
    $requested.Add($Path)
    return $allowSchedule
}
function Write-FixtureFile($Path, $Text = 'fixture') {
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path))
    [IO.File]::WriteAllText($Path, $Text)
}
function Invoke-FixtureRemoval {
    $result = Invoke-HarmoniRemoval -Program $program -MachineRoot $data -Inventory $inventory -RecoveryRoot $recovery
    if ($result -isnot [hashtable] -or $result.errors -isnot [array] -or $result.warnings -isnot [array] -or
        $result.pending -isnot [array]) { throw 'Expected one structured result.' }
    return $result
}
function Assert-FixtureClean($Result) {
    if ($Result.errors.Count -or $Result.warnings.Count -or $Result.pending.Count) {
        throw "Unexpected cleanup result. $($Result | ConvertTo-Json -Compress)"
    }
}

try {
    Write-FixtureFile "$recovery/worker.ps1"
    $registrations[$connector] = @{ PathName = ('"{0}\services\{1}.exe"' -f $program,$connector); State = 'Stopped' }
    $registrations[$nginx] = @{ PathName = "$program\services\$nginx.exe"; State = 'Stopped' }
    $action = @{ Execute = Join-Path $PSHOME 'powershell.exe'; Arguments = '-NoProfile -ExecutionPolicy RemoteSigned -File "{0}\deploy\windows\installer\Watchdog.ps1"' -f $program }
    $registrations[$taskName] = @{ Actions = @($action); Principal = @{ UserId = 'SYSTEM' }; State = 'Ready' }
    $marker = "$program/harmoni-install.json"
    Write-FixtureFile $marker ($inventory | ConvertTo-Json)
    $owned = @($inventory.files) + @('release.json','services/GpbbHarmoniNginx.xml','services/GpbbHarmoniConnector.exe',
        'server/__pycache__/main.cpython-312.pyc','runtime/site-packages/example/__pycache__/module.cpython-312.opt-1.pyc')
    foreach ($file in $owned) { Write-FixtureFile "$program/$file" }

    $id = 'a' * 32
    $web = 'web/pr-candidate-' + ('b' * 40)
    $private = @('operator/preferences.json','operator/preferences.json.123.tmp','operator/archive-profile.json',
        'operator/data/harmoni.sqlite3','operator/data/harmoni.sqlite3-wal','operator/data/harmoni.sqlite3-shm',
        'operator/data/harmoni.sqlite3-journal','operator/reports/abc12345.txt','site-profile.json','connector/token.pending',
        'connector/token.txt','tunnel-status.json','repair-source.json','nginx/nginx.conf','nginx/state/error.log',
        'service-logs/GpbbHarmoniConnector.wrapper.log','operator/health.log.previous','operator/appearance.json',
        "operator/Updates/$id/GPBB-Harmoni-Part-server-v1.2.3-abc.zip","repair-$id$id.zip","update-$id/undo/42",
        "operator/Updates/$id/GPBB-Harmoni-Setup-1.2.3-win-x64.exe","operator/Updates/$id/$id.partial",
        "repair-$id/server/main.py","$web/files/viewer/assets/index-Cafebabe.js","$web/a/viewer/viewer-worker.js")
    foreach ($file in $private) { Write-FixtureFile "$data/$file" 'TEST-DO-NOT-LOG' }
    $preserved = @("$data/operator/recordings/raw.pcm","$data/operator/recordings/Harmoni history.json","$data/operator/reports/notes.txt",
        "$data/operator/data/personal.sqlite3","$data/operator/other.mp3","$program/server/unrelated.txt",
        "$program/server/__pycache__/personal.cpython-312.pyc","$program/private-python/python.exe",
        "$data/$web/files/viewer/assets/family.png","$data/update-$id/private.txt","$recovery/worker.ps1")
    foreach ($path in $preserved) { Write-FixtureFile $path 'kept' }

    # Refuse any foreign or busy owner before changing even the first service.
    $registrations[$nginx].PathName = 'D:\Other\nginx.exe'
    if (-not (Invoke-FixtureRemoval).errors.Count) { throw 'Removed a foreign service.' }
    $registrations[$nginx].PathName = "$program\services\$nginx.exe"
    $action.Arguments += ' -Other'
    if (-not (Invoke-FixtureRemoval).errors.Count) { throw 'Removed a different scheduled task.' }
    $action.Arguments = $action.Arguments.Replace(' -Other','')
    $registrations[$connector].State = 'Running'
    if (-not (Invoke-FixtureRemoval).errors.Count) { throw 'Removed an active service.' }
    $registrations[$connector].State = 'Stopped'
    $inventory.files += 'server/../secret.txt'
    if (-not (Invoke-FixtureRemoval).errors.Count) { throw 'Accepted a traversal in the inventory.' }
    $inventory.files = @($inventory.files | Where-Object { $_ -ne 'server/../secret.txt' })
    $journal = "$data/operator/resources.json"
    Write-FixtureFile $journal '{"state":"recovery"}'
    if (-not (Invoke-FixtureRemoval).errors.Count) { throw 'Allowed removal during recovery.' }
    Write-FixtureFile $journal '{"state":"stopped","pending_command":null}'
    $archive = "$data/operator/archive-operation.json"
    $identity = @{ id = $PID; started = (Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks.ToString() }
    Write-FixtureFile $archive (@{ identity = $identity } | ConvertTo-Json)
    if (-not (Invoke-FixtureRemoval).errors.Count) { throw 'Allowed removal during archive sync.' }
    Write-FixtureFile $archive '{"identity":null}'
    if ($deleted.Count -or -not [IO.File]::Exists($marker)) { throw 'Preflight changed the installation.' }

    foreach ($fail in $taskName,$connector) {
        $registrations[$connector] = @{ PathName = "$program\services\$connector.exe"; State = 'Stopped' }
        $result = Invoke-FixtureRemoval
        if (-not $result.errors.Count -or -not $registrations[$fail] -or -not [IO.File]::Exists($marker)) {
            throw "Did not retain the failed $fail registration for retry."
        }
    }
    $fail = ''
    $launcher = Join-Path $program 'deploy/windows/launcher'
    $pin = [Harmoni.RemovalIO]::Pin($launcher)
    $dataPin = [Harmoni.RemovalIO]::Pin("$data/nginx/state")
    $secret = [IO.File]::Open("$data/connector/token.txt",'Open','Read','None')
    try {
        $result = Invoke-FixtureRemoval
        if ($registrations.Count -or $result.errors.Count -ne 1 -or
            $result.errors[0] -notlike '*connector\token.txt*' -or ($result | ConvertTo-Json) -match 'TEST-DO-NOT-LOG') {
            throw "Bad secret lock result. $($result | ConvertTo-Json)"
        }
        $secret.Dispose()
        $result = Invoke-FixtureRemoval
        if ($result.errors.Count -or $result.pending.Count -or $result.warnings.Count -ne 2 -or
            -not $result.warnings[0].Contains($launcher)) { throw "Bad folder lock result. $($result | ConvertTo-Json)" }
        if (@(Invoke-HarmoniRemovalRemainders $program $data $inventory $recovery).Count -ne 2) { throw 'Lost warnings for open folders.' }
    } finally { $secret.Dispose(); $pin.Dispose(); $dataPin.Dispose() }
    $newFolder = "$data/operator/Updates"
    [void][IO.Directory]::CreateDirectory($newFolder)
    if (@(Invoke-HarmoniRemovalRemainders $program $data $inventory $recovery).Count -or
        [IO.Directory]::Exists($launcher) -or [IO.Directory]::Exists("$data/nginx/state") -or
        -not [IO.Directory]::Exists($newFolder)) { throw 'Retry must prune only previously locked folders.' }
    Assert-FixtureClean (Invoke-FixtureRemoval)
    if ([IO.Directory]::Exists($launcher) -or $requested.Count -or [IO.File]::Exists($marker)) { throw 'Folder cleanup did not complete.' }
    foreach ($file in $owned) { if ([IO.File]::Exists("$program/$file")) { throw "Kept $file" } }
    foreach ($file in $private) { if ([IO.File]::Exists("$data/$file")) { throw "Kept $file" } }

    $db = "$data/operator/data/harmoni.sqlite3"
    Write-FixtureFile $marker ($inventory | ConvertTo-Json)
    foreach ($suffix in '-wal','-shm','-journal','') { Write-FixtureFile "$db$suffix" }
    $lockedDb = [IO.File]::Open($db, 'Open', 'Read', 'None')
    try {
        if (-not (Invoke-FixtureRemoval).errors.Count) { throw 'Reported success with a locked database.' }
        foreach ($suffix in '-wal','-shm','-journal') {
            if (-not [IO.File]::Exists("$db$suffix")) { throw 'Discarded a journal needed to verify history on retry.' }
        }
    } finally { $lockedDb.Dispose() }
    Assert-FixtureClean (Invoke-FixtureRemoval)

    # A cached full installer is an essential cleanup item. Failure must keep
    # the inventory for Retry and must never queue a user-writable path.
    $cache = Join-Path $data "operator/Updates/$id"
    $setup = Join-Path $cache 'GPBB-Harmoni-Setup-v1.2.3-win-x64.exe'
    $other = @("$cache/personal.exe","$cache/GPBB-Harmoni-Setup-v1.2.3-copy-win-x64.exe",
        "$cache/GPBB-Harmoni-Setup-v01.2.3-win-x64.exe","$data/operator/Updates/manual/GPBB-Harmoni-Setup-v1.2.3-win-x64.exe")
    foreach ($path in $other) { Write-FixtureFile $path 'kept' }
    Write-FixtureFile $marker ($inventory | ConvertTo-Json)
    Write-FixtureFile $setup
    $busy = [IO.File]::Open($setup, 'Open', 'Read', 'None')
    try {
        $result = Invoke-FixtureRemoval
        if ($result.errors.Count -ne 1 -or -not $result.errors[0].Contains($setup) -or
            $requested.Count -or -not [IO.File]::Exists($marker)) { throw 'A locked cached installer did not block removal.' }
    } finally { $busy.Dispose() }
    Assert-FixtureClean (Invoke-FixtureRemoval)
    if ([IO.File]::Exists($setup) -or [IO.File]::Exists($marker)) { throw 'Retry did not remove the cached installer.' }
    foreach ($path in $other) { if ([IO.File]::ReadAllText($path) -cne 'kept') { throw "Changed $path" } }

    # A real exclusive lock cannot be quarantined. Never queue its reusable path.
    $exe = Join-Path $program 'tools/cloudflared.exe'
    Write-FixtureFile $exe
    if (-not (Invoke-FixtureRemoval).errors.Count -or -not [IO.File]::Exists($exe)) { throw 'Removed a payload after losing the inventory.' }
    Write-FixtureFile $marker ($inventory | ConvertTo-Json)
    $busy = [IO.File]::Open($exe, 'Open', 'Read', 'None')
    try {
        $result = Invoke-FixtureRemoval
        if (-not $result.errors.Count -or $requested.Count -or -not [IO.File]::Exists($marker)) { throw 'Lost a locked installation path.' }
    } finally { $busy.Dispose() }

    # Emulate an image section that permits rename but prevents deletion.
    $delete = (Get-Command Remove-HarmoniFile).ScriptBlock
    function Remove-HarmoniFile($Path) {
        if ($Path -eq $exe -or $Path -like '*\quarantine-*.pending') { return $false }
        return & $delete $Path
    }
    $allowSchedule = $false
    $result = Invoke-FixtureRemoval
    if (-not $result.errors.Count -or $result.pending.Count -or $requested.Count -ne 1) { throw "Refusal incorrectly reported as accepted. $($result | ConvertTo-Json)" }
    $pending = $requested[0]
    if ([IO.Path]::GetDirectoryName($pending) -ine $recovery -or [IO.File]::Exists($exe) -or
        -not [IO.File]::Exists($pending) -or -not [IO.File]::Exists("$recovery/pending-removal.json")) { throw 'Unsafe quarantine.' }
    $allowSchedule = $true
    $result = Invoke-FixtureRemoval
    if ($result.errors.Count -or $result.pending.Count -ne 1 -or $result.pending[0] -ne $pending) { throw "Pending restart could not resume. $($result | ConvertTo-Json)" }
    [IO.File]::Delete($pending)
    Assert-FixtureClean (Invoke-FixtureRemoval)
    Assert-FixtureClean (Invoke-FixtureRemoval)
    if ([IO.File]::Exists("$recovery/pending-removal.json")) { throw 'Restart queue was not cleared.' }
    foreach ($path in $preserved) { if ([IO.File]::ReadAllText($path) -cne 'kept') { throw "Changed $path" } }
    Write-FixtureFile $exe 'new'
    Write-FixtureFile $marker (@{ install_location = $program; installation_id = 'c' * 32 } | ConvertTo-Json)
    if (-not (Invoke-FixtureRemoval).errors.Count -or [IO.File]::ReadAllText($exe) -cne 'new') { throw 'Changed a replacement installation.' }
} finally {
    if ([IO.Directory]::Exists($fixture) -and (Resolve-Path -LiteralPath $fixture).Path -ieq [IO.Path]::GetFullPath($fixture)) {
        [IO.Directory]::Delete($fixture, $true)
    }
}
Write-Output 'Isolated machine cleanup, owner checks, folder and secret locks, safe deferral and retry passed.'
