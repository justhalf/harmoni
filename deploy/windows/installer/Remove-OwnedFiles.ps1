# Called only from the protected recovery worker after preservation. The caller
# owns setup, panel and capture locks and validates the protected snapshot.
function Initialize-HarmoniRemovalIO {
    if ('Harmoni.RemovalIO' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
namespace Harmoni {
    public static class RemovalIO {
        [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
        static extern SafeFileHandle CreateFile(string path, uint access, uint share, IntPtr security,
                                                uint disposition, uint flags, IntPtr template);
        [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
        public static extern bool MoveFileEx(string source, IntPtr dest, uint flags);

        // Pin the directory without sharing DELETE. A writable child cannot
        // be swapped for a junction while an administrator walks its contents.
        public static SafeFileHandle Pin(string path) {
            var handle = CreateFile(path, 0x81, 3, IntPtr.Zero, 3, 0x02200000, IntPtr.Zero);
            try {
                if (handle.IsInvalid ||
                    (File.GetAttributes(path) & (FileAttributes.Directory | FileAttributes.ReparsePoint)) != FileAttributes.Directory)
                    throw new IOException("Unsafe directory.");
                return handle;
            } catch { handle.Dispose(); throw; }
        }
    }
}
'@
}

function Get-HarmoniRemovalService([string]$Name) {
    Get-CimInstance Win32_Service -Filter "Name='$Name'" -ErrorAction Stop
}

function Get-HarmoniRemovalTask {
    Get-ScheduledTask -ErrorAction Stop | Where-Object { $_.TaskPath -eq '\' -and $_.TaskName -eq 'GPBB Harmoni orphan cleanup' }
}

function Get-HarmoniOwnedRegistration([string]$Program, [string]$Name) {
    if ($Name -eq 'GPBB Harmoni orphan cleanup') {
        $task = Get-HarmoniRemovalTask
        if (-not $task) { return }
        $expected = '-NoProfile -ExecutionPolicy RemoteSigned -File "{0}\deploy\windows\installer\Watchdog.ps1"' -f $Program
        if (@($task.Actions).Count -ne 1 -or $task.Actions[0].Execute -ine (Join-Path $PSHOME 'powershell.exe') -or
            $task.Actions[0].Arguments -ine $expected -or $task.Principal.UserId -notin 'SYSTEM','NT AUTHORITY\SYSTEM','S-1-5-18') {
            throw "The task $Name belongs to another installation. Check Task Scheduler."
        }
        if ($task.State -notin 'Ready','Disabled') { throw "Wait for the $Name task to finish and retry." }
        return $task
    }
    $service = Get-HarmoniRemovalService $Name
    if (-not $service) { return }
    $exe = "$Program\services\$Name.exe"
    if ($service.PathName -notin $exe,('"{0}"' -f $exe)) {
        throw "The $Name service belongs to another installation. Check its executable path in Services."
    }
    if ($service.State -ne 'Stopped') { throw "Stop $Name before removing Harmoni." }
    return $service
}

function Remove-HarmoniRegistration($Entry, [string]$Name) {
    if ($Name -eq 'GPBB Harmoni orphan cleanup') {
        Unregister-ScheduledTask -InputObject $Entry -Confirm:$false -ErrorAction Stop
    } else {
        # Never run a partially removed service wrapper as administrator.
        $result = Invoke-CimMethod -InputObject $Entry -MethodName Delete -ErrorAction Stop
        if ($result.ReturnValue -ne 0) { throw 'Service deletion failed.' }
    }
}

function Assert-HarmoniRemovalRoot([string]$Path) {
    if ($Path -notmatch '^[A-Za-z]:\\.' -or $Path -ine [IO.Path]::GetFullPath($Path).TrimEnd('\')) {
        throw 'Check the original Harmoni folder location.'
    }
    for ($dir = [IO.DirectoryInfo]::new($Path); $dir; $dir = $dir.Parent) {
        try { $flags = [IO.File]::GetAttributes($dir.FullName) }
        catch [IO.FileNotFoundException] { continue }
        catch [IO.DirectoryNotFoundException] { continue }
        if (($flags -band [IO.FileAttributes]::ReparsePoint) -or -not ($flags -band [IO.FileAttributes]::Directory)) {
            throw "A folder is redirected or unavailable. Check $($dir.FullName)."
        }
    }
}

function Assert-HarmoniRemovalReady([string]$Program, [string]$MachineRoot) {
    $ErrorActionPreference = 'Stop'
    Assert-HarmoniRemovalRoot $Program
    Assert-HarmoniRemovalRoot $MachineRoot
    foreach ($name in 'GPBB Harmoni orphan cleanup','GpbbHarmoniConnector','GpbbHarmoniNginx') {
        [void](Get-HarmoniOwnedRegistration $Program $name)
    }
    $operator = Join-Path $MachineRoot 'operator'
    Assert-HarmoniRemovalRoot $operator
    foreach ($file in 'resources.json','archive-operation.json') {
        $path = Join-Path $operator $file
        if (-not [IO.File]::Exists($path)) { continue }
        if ([IO.File]::GetAttributes($path) -band [IO.FileAttributes]::ReparsePoint) { throw "Check the link at $path." }
        try { $record = [IO.File]::ReadAllText($path) | ConvertFrom-Json }
        catch { throw "Unable to confirm idle status. Check $path." }
        if ($file -eq 'resources.json' -and ($record.state -notin 'complete','stopped' -or $record.pending_command)) {
            throw 'Finish hosting, recording or recovery before removing Harmoni.'
        }
        foreach ($identity in $record.backend,$record.identity) {
            if (-not $identity.started -or $identity.id -le 0) { continue }
            $process = Get-Process -Id $identity.id -ErrorAction SilentlyContinue
            if ($process -and $process.StartTime.ToUniversalTime().Ticks.ToString() -ceq $identity.started) {
                throw 'Wait for Harmoni hosting or archive sync to finish before removing it.'
            }
        }
    }
}

function Request-HarmoniRebootDeletion([string]$Path) {
    # MOVEFILE_DELAY_UNTIL_REBOOT. Only called for our unique recovery path.
    return [Harmoni.RemovalIO]::MoveFileEx($Path, [IntPtr]::Zero, 4)
}

function Save-HarmoniPendingRemoval($State) {
    $path = $State.list
    if (-not $State.queue.Count) { [IO.File]::Delete($path); [IO.File]::Delete("$path.tmp"); return }
    $json = @{ installation_id = $State.id; files = $State.queue.ToArray() } | ConvertTo-Json -Compress
    $temp = "$path.tmp"
    [IO.File]::WriteAllText($temp, $json)
    if ([IO.File]::Exists($path)) { [IO.File]::Replace($temp, $path, [NullString]::Value) }
    else { [IO.File]::Move($temp, $path) }
}

function Remove-HarmoniFile([string]$Path) {
    for ($attempt = 0; $attempt -lt 3; $attempt++) {
        try { [IO.File]::Delete($Path); return $true }
        catch { if ($attempt -lt 2) { Start-Sleep -Milliseconds 80 } }
    }
    return $false
}

function Set-HarmoniDeferredRemoval($State, [string]$Path) {
    if ([IO.Path]::GetPathRoot($Path) -ine [IO.Path]::GetPathRoot($State.recovery)) { return }
    $key = [guid]::NewGuid().ToString('N')
    $target = Join-Path $State.recovery "quarantine-$key.pending"
    # Commit the intent first. A crash can leave a missing item, never an
    # untracked executable. No path in Program Files is scheduled for deletion.
    $State.queue.Add($key)
    Save-HarmoniPendingRemoval $State
    try { [IO.File]::Move($Path, $target) }
    catch { [void]$State.queue.Remove($key) }
}

function Resolve-HarmoniPendingRemoval($State) {
    foreach ($key in $State.queue.ToArray()) {
        $path = Join-Path $State.recovery "quarantine-$key.pending"
        try {
            if (Test-Path -LiteralPath $path) {
                if ([IO.File]::GetAttributes($path) -band ([IO.FileAttributes]::ReparsePoint -bor [IO.FileAttributes]::Directory)) {
                    throw 'Unexpected recovery file.'
                }
                if (-not (Remove-HarmoniFile $path)) {
                    if (-not (Request-HarmoniRebootDeletion $path)) { throw 'Windows did not accept deferred removal.' }
                    $State.pending.Add($path)
                    continue
                }
            }
            [void]$State.queue.Remove($key)
        } catch { $State.errors.Add("Windows could not remove or schedule $path. Close the program using it and retry.") }
    }
    Save-HarmoniPendingRemoval $State
}

# Exact product files and generated names only. Neither a directory's presence
# nor its name authorizes recursive deletion of personal files.
function Test-HarmoniDataEntry([string]$Relative, [bool]$Directory) {
    $web = 'web/[a-z0-9._-]{1,48}-[a-f0-9]{40}'
    $probe = 'operator/local-probe-[a-f0-9]{32}'
    # Match the stable release tags accepted by Test-NewerRelease.
    $number = '(?:0|[1-9][0-9]{0,7})'
    if ($Directory) {
        return $Relative -match '^(connector|service-logs|nginx|nginx/state(/(client_body|proxy|fastcgi|uwsgi|scgi))?|operator(/(data|reports|Updates(/[a-f0-9]{32})?))?|web)$' -or
            $Relative -match "^$web(/(a|b|files)(/(viewer|admin|verifier)(/assets)?)?)?$" -or
            $Relative -match "^$probe(/data)?$"
    }
    if ($Relative -match '^((tunnel-status|site-profile|repair-source|component-update)\.json|operator/(appearance|archive-operation|archive-profile|controller(-v2)?|local-check|preferences|resources)\.json)(\.\d+\.tmp)?$' -or
        $Relative -match '^(connector/token\.(txt|pending)|operator/health\.log(\.previous)?|operator/reports/[a-f0-9]{8}\.txt|repair-[a-f0-9]{64}\.zip(\.\d+\.pending)?)$' -or
        $Relative -match '^nginx/(nginx\.conf|state/((client_body|proxy|fastcgi|uwsgi|scgi)/\d{10}|nginx\.pid(\.oldbin)?|error\.log))$' -or
        $Relative -match '^service-logs/GpbbHarmoni(Connector|Nginx)(\.(out|err|wrapper))?(\.\d+)?\.log(\.\d+)?$' -or
        $Relative -match '^operator/data/(archive-(status\.json|writer\.lock|(yield|live)-[a-f0-9]{32})|\.sync-[a-f0-9]{32}\.tmp)$' -or
        $Relative -match "^(operator|$probe)/data/harmoni\.sqlite3(-(wal|shm|journal))?$" -or
        $Relative -match '^operator/Updates/[a-f0-9]{32}/(GPBB-Harmoni-(Release|Part|Web)-[a-z0-9._-]+\.(json|zip)|[a-f0-9]{32}\.partial)$' -or
        $Relative -match "\Aoperator/Updates/[a-f0-9]{32}/GPBB-Harmoni-Setup-v?$number\.$number\.$number-win-x64\.exe\z" -or
        $Relative -match "^$web/([ab]\.json|update\.lock|[a-f0-9]{32}\.tmp|[ab]/((viewer|verifier|admin)/(index\.html|harmoni-build\.json)|viewer/viewer-worker\.js))$" -or
        $Relative -match "^$web/files/(viewer|admin|verifier)/assets/[a-z0-9][a-z0-9._-]*-[a-z0-9_-]{8,}\.(js|css|png|jpg|jpeg|gif|svg|webp|avif|ico|woff2?|ttf|wasm|webmanifest|json)$") { return $true }
    return $false
}

function Test-HarmoniProgramEntry([string]$Relative, [bool]$Directory, $State) {
    if ($Directory) {
        return $State.folders.Contains($Relative) -or ($Relative -match '^(.+)/__pycache__$' -and $State.folders.Contains($Matches[1]))
    }
    if ($State.files.Contains($Relative) -or $Relative -match '(^|/)\.harmoni-[0-9a-f]{32}\.pending$|^harmoni-install\.json\.\d+\.tmp$') { return $true }
    if ($Relative -match '^(.+)/__pycache__/(.+)\.(?:cpython|pypy)-\d+[a-z]?(\.opt-\d+)?\.pyc$') {
        return $State.files.Contains("$($Matches[1])/$($Matches[2]).py")
    }
    return $false
}

function Test-HarmoniStageEntry([string]$Relative, [bool]$Directory, $State) {
    if ($Relative -notmatch '^(repair|update)-[0-9a-f]{32}(/(.*))?$') { return $false }
    $update = $Matches[1] -eq 'update'
    $part = $Matches[3]
    if (-not $part) { return $Directory }
    if ($update) {
        if ($Directory -and $part -in 'package','undo','test-data') { return $true }
        if (-not $Directory -and $part -match '^(undo/\d+|check\.log|nginx\.conf|site-profile\.json|harmoni-install\.json|repair(-source\.json|\.zip)|test-data/harmoni\.sqlite3(-(shm|wal|journal))?)$') { return $true }
        if (-not $part.StartsWith('package/')) { return $false }
        $part = $part.Substring(8)
    }
    if (-not $Directory -and $part -in 'wheel-manifest.json','checksums.json') { return $true }
    return Test-HarmoniProgramEntry $part $Directory $State
}

function Invoke-HarmoniRemovalPass($State, [string]$Folder, [string]$Relative, [bool]$ProgramFiles, [string]$Pass) {
    $pin = $null
    try {
        $pin = [Harmoni.RemovalIO]::Pin($Folder)
        $entries = [IO.DirectoryInfo]::new($Folder).GetFileSystemInfos()
        if ($Pass -eq 'Remove' -and $Relative -eq 'operator/data') {
            # A locked database may need its journal to reproduce the export on retry.
            $entries = $entries | Sort-Object Name
        }
        foreach ($entry in $entries) {
            $key = if ($Relative) { "$Relative/$($entry.Name)" } else { $entry.Name }
            $directory = $entry -is [IO.DirectoryInfo]
            if ($Pass -eq 'Prune' -and (-not $directory -or -not $State.prune.Contains($entry.FullName))) { continue }
            if ($ProgramFiles) {
                $owned = Test-HarmoniProgramEntry $key $directory $State
            } elseif ($key -match '^(update|repair)-[0-9a-f]{32}(/|$)') {
                $owned = Test-HarmoniStageEntry $key $directory $State
            } else {
                $owned = Test-HarmoniDataEntry $key $directory
            }
            if ($ProgramFiles -and $Pass -eq 'Inspect' -and -not $directory) {
                if (-not $owned -and $entry.Extension -in '.exe','.dll','.pyd','.ps1','.cmd','.bat') {
                    $State.errors.Add("An unverified program file remains at $($entry.FullName). Check the installation before retrying.")
                }
                if ($owned -and -not $State.hasMarker) {
                    $State.errors.Add("The inventory is missing but $($entry.FullName) remains. Check the original installation before retrying.")
                }
            }
            if (-not $owned -or ($ProgramFiles -and $key -eq 'harmoni-install.json')) { continue }
            $path = $entry.FullName
            if ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                $State.errors.Add("Check the unexpected link at $path before retrying.")
            } elseif ($directory) {
                Invoke-HarmoniRemovalPass $State $path $key $ProgramFiles $Pass
            } elseif ($Pass -eq 'Remove') {
                if ($key -match '^operator/data/harmoni\.sqlite3-(wal|shm|journal)$' -and
                    [IO.File]::Exists((Join-Path $Folder 'harmoni.sqlite3'))) { continue }
                if (-not (Remove-HarmoniFile $path) -and $ProgramFiles -and $entry.Extension -in '.exe','.dll','.pyd') {
                    Set-HarmoniDeferredRemoval $State $path
                }
            } elseif ($Pass -eq 'Verify') {
                $State.errors.Add("A required file remains at $path. Close other programs using it and retry.")
            }
        }
    } catch {
        $State.errors.Add("Windows could not check $Folder safely. Check access and retry.")
        return
    } finally {
        if ($pin) { $pin.Dispose() }
    }
    if ($Pass -eq 'Inspect') { return }

    # Each parent is still pinned. Never recurse on delete. A directory with
    # unrelated files or preserved recordings is intentionally left in place.
    try {
        $flags = [IO.File]::GetAttributes($Folder)
        if ($flags -band [IO.FileAttributes]::ReparsePoint) { throw 'Folder changed during uninstall.' }
        if ([IO.Directory]::GetFileSystemEntries($Folder).Length) { return }
        try { [IO.Directory]::Delete($Folder, $false) }
        catch {
            if ($Pass -in 'Verify','Prune') { Add-HarmoniFolderWarning $State $Folder }
        }
    } catch {
        if ($Pass -in 'Verify','Prune') { $State.errors.Add("Unable to verify $Folder. Check its permissions and retry.") }
    }
}

function Add-HarmoniFolderWarning($State, [string]$Folder) {
    $State.warnings.Add("Windows is still using the empty folder $Folder. You can leave it or close the program using it and retry cleanup.")
    # Keep only the previously blocked folder and its parents in this wizard.
    while ($Folder -and $State.prune.Add($Folder) -and $Folder -notin $State.program,$State.machine) {
        $Folder = [IO.Path]::GetDirectoryName($Folder)
    }
}

function Invoke-HarmoniRemovalRemainders([string]$Program, [string]$MachineRoot, $Inventory, [string]$RecoveryRoot) {
    $ErrorActionPreference = 'Stop'
    $state = $script:HarmoniRemainders
    if (-not $state) { return }
    if ($state.id -cne $Inventory.installation_id -or $state.program -ine $Program -or
        $state.machine -ine $MachineRoot -or $state.recovery -ine $RecoveryRoot) { return 'The installation has changed. Close this window.' }
    $state.errors.Clear()
    $state.warnings.Clear()
    try {
        Assert-HarmoniRemovalRoot $Program
        Assert-HarmoniRemovalRoot $MachineRoot
        if (Test-Path -LiteralPath (Join-Path $Program 'harmoni-install.json')) { return 'A new installation is present. Close this window.' }
        foreach ($root in $Program,$MachineRoot) {
            if ($state.prune.Contains($root) -and (Test-Path -LiteralPath $root)) {
                Invoke-HarmoniRemovalPass $state $root '' ($root -ieq $Program) 'Prune'
            }
        }
    } catch { return 'Could not verify the previously locked folders. Check folder permissions.' }
    if (-not $state.errors.Count -and -not $state.warnings.Count) { $script:HarmoniRemainders = $null }
    return @($state.errors) + @($state.warnings)
}

function Get-HarmoniRemovalIndex($Inventory, [string]$Program, [string]$RecoveryRoot) {
    if ($Inventory.install_location -ine $Program -or $Inventory.installation_id -cnotmatch '^[a-f0-9]{32}$' -or
        -not $Inventory.files.Count -or $Inventory.files -is [string]) {
        throw 'The recovery inventory does not match the original installation.'
    }
    $state = @{
        id = $Inventory.installation_id; recovery = $RecoveryRoot; program = $Program
        prune = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        list = Join-Path $RecoveryRoot 'pending-removal.json'
        queue = [Collections.Generic.List[string]]::new()
        files = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        folders = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        errors = [Collections.Generic.List[string]]::new()
        warnings = [Collections.Generic.List[string]]::new()
        pending = [Collections.Generic.List[string]]::new()
    }
    foreach ($key in $Inventory.files) {
        if ($key -isnot [string] -or $key -notmatch '^(admin|audio_samples|client|deploy|help|licenses|nginx|runtime|server|shared|tools|verifier)/.+' -or
            $key -match '[\\:<>|?*"~\x00-\x1f]|//|/$|[ .](/|$)|(^|/) |(^|/)(CON|PRN|AUX|NUL|COM[0-9]|LPT[0-9])(\.|/|$)') {
            throw 'The original installation inventory contains an invalid program path.'
        }
        [void]$state.files.Add($key)
    }
    foreach ($key in 'harmoni-install.json','release.json','services/GpbbHarmoniConnector.exe','services/GpbbHarmoniConnector.xml',
            'services/GpbbHarmoniNginx.exe','services/GpbbHarmoniNginx.xml') {
        [void]$state.files.Add($key)
    }
    foreach ($key in $state.files) {
        $parent = $key
        while ($parent.Contains('/')) {
            $parent = $parent.Substring(0, $parent.LastIndexOf('/'))
            if (-not $state.folders.Add($parent)) { break }
        }
    }

    $marker = Join-Path $Program 'harmoni-install.json'
    $state.hasMarker = Test-Path -LiteralPath $marker
    if ($state.hasMarker) {
        if ([IO.File]::GetAttributes($marker) -band [IO.FileAttributes]::ReparsePoint) { throw 'Check the original installation marker.' }
        $installed = [IO.File]::ReadAllText($marker) | ConvertFrom-Json
        if ($installed.installation_id -cne $state.id -or $installed.install_location -ine $Program) {
            throw 'A different installation occupies this folder. No files were removed.'
        }
    }
    if (Test-Path -LiteralPath $state.list) {
        if ([IO.File]::GetAttributes($state.list) -band [IO.FileAttributes]::ReparsePoint) { throw 'Check the protected pending list.' }
        $saved = [IO.File]::ReadAllText($state.list) | ConvertFrom-Json
        if ($saved.installation_id -cne $state.id -or -not $saved.files.Count) {
            throw 'The pending operations do not match this installation.'
        }
        foreach ($id in $saved.files) {
            if ($id -isnot [string] -or $id -cnotmatch '^[a-f0-9]{32}$' -or $state.queue.Contains($id)) {
                throw 'Check the protected pending list before retrying.'
            }
            $state.queue.Add($id)
        }
    }
    foreach ($file in [IO.Directory]::GetFiles($RecoveryRoot, 'quarantine-*.pending')) {
        if ([IO.Path]::GetFileName($file) -cnotmatch '^quarantine-([a-f0-9]{32})\.pending$' -or -not $state.queue.Contains($Matches[1])) {
            throw 'An unverified binary remains in recovery. Check the protected pending list.'
        }
    }
    return $state
}

function Invoke-HarmoniRemoval([string]$Program, [string]$MachineRoot, $Inventory, [string]$RecoveryRoot) {
    $ErrorActionPreference = 'Stop'
    $script:HarmoniRemainders = $null
    $state = @{ errors = [Collections.Generic.List[string]]::new(); warnings = @(); pending = @() }
    try {
        Initialize-HarmoniRemovalIO
        Assert-HarmoniRemovalReady $Program $MachineRoot
        Assert-HarmoniRemovalRoot $RecoveryRoot
        foreach ($first in $Program,$MachineRoot,$RecoveryRoot) {
            foreach ($second in $Program,$MachineRoot,$RecoveryRoot) {
                if ($first.StartsWith("$second\", [StringComparison]::OrdinalIgnoreCase)) {
                    throw 'Harmoni program, data and recovery locations must be separate.'
                }
            }
        }
        if ($Program -ieq $MachineRoot -or $RecoveryRoot -in $Program,$MachineRoot) { throw 'Check the recovery folder location.' }
        $state = Get-HarmoniRemovalIndex $Inventory $Program $RecoveryRoot
        $state.machine = $MachineRoot
        $names = 'GPBB Harmoni orphan cleanup','GpbbHarmoniConnector','GpbbHarmoniNginx'
        foreach ($pass in 'Inspect','Remove','Verify') {
            if ($pass -eq 'Remove') {
                # Verify each action immediately before invoking it and confirm
                # actual disappearance independently of its reported result.
                foreach ($name in $names) {
                    for ($i = 0; $i -lt 3; $i++) {
                        $entry = Get-HarmoniOwnedRegistration $Program $name
                        if (-not $entry) { break }
                        try { Remove-HarmoniRegistration $entry $name }
                        catch { } # Delayed service deletion can still succeed.
                        Start-Sleep -Milliseconds 125
                    }
                    if (Get-HarmoniOwnedRegistration $Program $name) {
                        $state.errors.Add("Windows did not remove $name. Close service and task management windows and retry.")
                    }
                }
                if ($state.errors.Count) { break }
            }
            foreach ($root in $Program,$MachineRoot) {
                if (Test-Path -LiteralPath $root) {
                    Invoke-HarmoniRemovalPass $state $root '' ($root -ieq $Program) $pass
                }
            }
            if ($pass -eq 'Inspect' -and $state.errors.Count) { break }
            if ($pass -eq 'Remove') {
                Resolve-HarmoniPendingRemoval $state
                Start-Sleep -Milliseconds 100
            }
            if ($pass -eq 'Verify') {
                foreach ($name in $names) {
                    if (Get-HarmoniOwnedRegistration $Program $name) { $state.errors.Add("Check $name and retry removal.") }
                }
                if ($state.hasMarker -and -not $state.errors.Count) {
                    $marker = Join-Path $Program 'harmoni-install.json'
                    if (-not (Remove-HarmoniFile $marker) -or (Test-Path -LiteralPath $marker)) {
                        $state.errors.Add("Windows could not remove $marker. Close other programs and retry.")
                    } elseif (-not [IO.Directory]::GetFileSystemEntries($Program).Length) {
                        try { [IO.Directory]::Delete($Program, $false) }
                        catch { Add-HarmoniFolderWarning $state $Program }
                    }
                }
            }
        }
    } catch {
        if ($_.Exception.WasThrownFromThrowStatement) { $state.errors.Add($_.Exception.Message) }
        else { $state.errors.Add("Windows could not verify cleanup ($($_.CategoryInfo.Reason)). Check access and retry.") }
    }
    if ($state.warnings.Count -and -not $state.errors.Count -and -not $state.pending.Count) { $script:HarmoniRemainders = $state }
    return @{ errors = @($state.errors); warnings = @($state.warnings); pending = @($state.pending) }
}
