# Exercise setup against a fake service registry and a disposable program tree.
# Do not dot-source the installer: its entry point requests elevation.
$ErrorActionPreference = 'Stop'
$path = (Resolve-Path (Join-Path $PSScriptRoot '../../deploy/windows/installer/Install-Harmoni.ps1')).Path
$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$errors)
if ($errors.Count) { throw ($errors -join [Environment]::NewLine) }
$guard = $ast.EndBlock.Statements | Where-Object { $_.Extent.Text.StartsWith('if ($PanelOnly -and') }
$validate = [scriptblock]::Create($ast.ParamBlock.Extent.Text + [Environment]::NewLine + $guard.Extent.Text)
foreach ($action in 'Install','Repair','Uninstall','Enroll','Update') {
    $accepted = $true
    try { & $validate -InstallAction $action -PanelOnly }
    catch { $accepted = $false }
    if ($accepted -ne ($action -eq 'Update')) { throw "Invalid panel-only setup action policy for $action." }
}
$functions = @('Get-ExistingService', 'Assert-Stopped', 'Install-Service', 'Resolve-ProgramFolder',
    'Save-ProgramInventory', 'Remove-RetiredArchiveFiles', 'Assert-ProgramAccess',
    'Initialize-ProgramFolder', 'Assert-ProgramTree', 'Test-ProgramInstallation', 'Get-RepairArchivePath', 'Get-RepairFileHashes')
foreach ($node in $ast.FindAll({
    param($item)
    $item -is [Management.Automation.Language.FunctionDefinitionAst] -and $item.Name -in $functions
}, $true)) { . ([scriptblock]::Create($node.Extent.Text)) }

$dedicated = @('GpbbHarmoniNginx', 'GpbbHarmoniConnector')
$registry = @{}
$calls = [Collections.Generic.List[string]]::new()
function Read-JsonFile($Path) {
    if ($Path -and [IO.File]::Exists($Path)) { [IO.File]::ReadAllText($Path) | ConvertFrom-Json }
}
function Write-JsonFile($Path, $Value) {
    [IO.File]::WriteAllText($Path, ($Value | ConvertTo-Json -Depth 6))
}
function Set-SetupStep($Step) { $script:reportedStep = $Step }
function Get-CimInstance($ClassName, $Filter) {
    if ($ClassName -ne 'Win32_Service' -or $Filter -notmatch "^Name='([^']+)'$" -or $Matches[1] -notin $dedicated) {
        throw "Unexpected service query: $ClassName $Filter"
    }
    return $registry[$Matches[1]]
}
function Invoke-CimMethod($InputObject, $MethodName, $Arguments) {
    if ($MethodName -ne 'Change' -or $Arguments.Count -ne 1 -or $InputObject.State -ne 'Stopped' -or
        $Arguments.PathName -notmatch '^".+\\services\\GpbbHarmoni(Nginx|Connector)\.exe"$') {
        throw 'Unexpected service path change.'
    }
    $InputObject.PathName = $Arguments.PathName
    return @{ ReturnValue = 0 }
}
function Invoke-Checked($Command, [string[]]$Arguments) {
    if ($Command -eq 'sc.exe') {
        $name = $Arguments[1]
        if (-not $registry[$name] -or ($Arguments -join ' ') -cne "config $name start= demand obj= NT AUTHORITY\LocalService") {
            throw "Unexpected service update: $Arguments"
        }
        $registry[$name].StartName = 'NT AUTHORITY\LocalService'
        $calls.Add("update $name")
    } else {
        $name = [IO.Path]::GetFileNameWithoutExtension($Command)
        if ($name -notin $dedicated -or $registry[$name] -or $Command -ine (Join-Path $program "services/$name.exe") -or
            ($Arguments -join ' ') -cne 'install') { throw "Unexpected wrapper invocation: $Command $Arguments" }
        $registry[$name] = @{ PathName = '"' + $Command + '"'; State = 'Stopped'; StartName = 'NT AUTHORITY\LocalService' }
        $calls.Add("install $name")
    }
}
function Grant-ServiceAccess($Name) { $calls.Add("grant $Name") }

$temp = [IO.Path]::GetTempPath()
$root = Join-Path $temp ('harmoni-test-' + [Guid]::NewGuid().ToString('N'))
$program = Join-Path $root 'GPBB & Harmoni'
$registeredProgram = $program
$previousProgram = $null
$package = Join-Path $root 'package'
$MachineRoot = Join-Path $root 'ProgramData'
$OperatorRoot = Join-Path $MachineRoot 'operator'
$JournalPath = Join-Path $OperatorRoot 'resources.json'
$wrapper = Join-Path $program 'tools/WinSW.exe'
$nginx, $connector = $dedicated
try {
    # Simulate a surviving helper with this test process. No controller or
    # archive is started, and a reused PID must not prevent future repair.
    & {
        $common = Join-Path $PSScriptRoot '../../deploy/windows/launcher/Common.ps1'
        $scriptAst = [Management.Automation.Language.Parser]::ParseFile($common, [ref]$null, [ref]$null)
        foreach ($node in $scriptAst.FindAll({
            param($item)
            $item -is [Management.Automation.Language.FunctionDefinitionAst] -and
                $item.Name -in 'Current-ProcessIdentity','Test-ProcessIdentity'
        }, $true)) { . ([scriptblock]::Create($node.Extent.Text)) }
        [void][IO.Directory]::CreateDirectory($OperatorRoot)
        $file = Join-Path $OperatorRoot 'archive-operation.json'
        $operation = @{ id = [Guid]::NewGuid().ToString('N'); identity = Current-ProcessIdentity }
        Write-JsonFile $file $operation
        foreach ($InstallAction in 'Install','Update','Repair','Uninstall') {
            try { Assert-Stopped; throw "Allowed $InstallAction during archive sync." }
            catch { if ($_.Exception.Message -notlike 'Wait for archive sync*') { throw } }
        }
        $operation.identity.started = '1'
        Write-JsonFile $file $operation
        Assert-Stopped
        [IO.File]::WriteAllText($file, '{')
        Assert-Stopped
        [IO.File]::Delete($file)
    }
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $wrapper))
    [IO.File]::WriteAllText($wrapper, 'fixture')
    foreach ($scenario in @('fresh', 'repeat', 'repair', 'partial')) {
        $calls.Clear()
        if ($scenario -eq 'repair') {
            $registry[$nginx].StartName = 'LocalSystem'
            $registry[$nginx].PathName = $registry[$nginx].PathName.Trim('"')
        }
        if ($scenario -eq 'partial') { $registry.Remove($connector) }
        Assert-Stopped
        foreach ($name in $dedicated) {
            $expected = if ($registry[$name]) { 'update' } else { 'install' }
            $exe = Join-Path $program "$name.exe"
            $options = '--config "A & B" <' + $scenario + '>'
            $reportedStep = ''
            Install-Service $name $exe $options
            if ($reportedStep -notlike "*$name*") { throw "Missing setup progress for $name." }
            if (($calls -join ',') -cne "$expected $name,grant $name" -or $registry[$name].StartName -cne 'NT AUTHORITY\LocalService') {
                throw "Incorrect $scenario registration or permissions for $name."
            }
            $calls.Clear()
            $service = ([xml](Get-Content -Raw -LiteralPath (Join-Path $program "services/$name.xml"))).service
            if ($service.id -cne $name -or $service.executable -cne $exe -or $service.arguments -cne $options -or
                $service.serviceaccount.domain -cne 'NT AUTHORITY' -or $service.serviceaccount.user -cne 'LocalService' -or
                $service.startmode -cne 'Manual') { throw "Incorrect $scenario wrapper configuration for $name." }
        }
    }

    # Move a stopped service pair in place and simulate a retry between services.
    $previousProgram = $program
    $program = $registeredProgram = Join-Path $root 'Different installation folder'
    [void][IO.Directory]::CreateDirectory((Join-Path $program 'tools'))
    Copy-Item -LiteralPath $wrapper -Destination (Join-Path $program 'tools/WinSW.exe')
    foreach ($name in $dedicated) {
        Assert-Stopped
        Install-Service $name 'new.exe' '--config'
        $newImage = '"{0}"' -f (Join-Path $program "services/$name.exe")
        if ($registry[$name].PathName -cne $newImage -or
            -not [IO.File]::Exists((Join-Path $previousProgram "services/$name.exe"))) {
            throw 'A service was not relocated safely.'
        }
    }
    $previousProgram = $null
    $calls.Clear()
    Assert-Stopped
    $target = Join-Path $program "services/$nginx.exe"
    [IO.File]::WriteAllText($target, 'keep')
    foreach ($conflict in @('running', 'foreign')) {
        $registry[$nginx].State = if ($conflict -eq 'running') { 'Running' } else { 'Stopped' }
        if ($conflict -eq 'foreign') { $registry[$nginx].PathName = Join-Path $root 'other.exe' }
        $accepted = $true
        try { [void](Get-ExistingService $nginx -AllowRunning) }
        catch { $accepted = $false }
        if ($accepted -ne ($conflict -eq 'running')) { throw "Wrong panel update service check for $conflict." }
        foreach ($check in @({ Assert-Stopped }, { Install-Service $nginx 'other.exe' 'other' })) {
            $rejected = $false
            try { & $check } catch { $rejected = $_.Exception.Message -like "*$nginx*" }
            if (-not $rejected -or $calls.Count -or [IO.File]::ReadAllText($target) -cne 'keep') {
                throw "Setup must reject a $conflict service before replacing its wrapper."
            }
        }
    }

    if ((Resolve-ProgramFolder ($program + '\')) -ine $program) { throw 'A local path with spaces was rejected.' }
    foreach ($invalid in @('C:\', '\\server\share\Harmoni', 'C:folder', 'C:\foo\..\bar', 'C:\CON',
        'C:\Harmoni:stream', 'C:\Harmoni" -VerifyPackage', 'C:\A$B', $MachineRoot, (Join-Path $MachineRoot 'nested'))) {
        $accepted = $true
        try { [void](Resolve-ProgramFolder $invalid) } catch { $accepted = $false }
        if ($accepted) { throw "Accepted an invalid program folder: $invalid" }
    }
    $link = @{ Attributes = [IO.FileAttributes]::ReparsePoint }
    try { Assert-ProgramAccess $link; throw 'Accepted a junction.' }
    catch { if ($_.Exception.Message -notlike '*junctions*') { throw } }

    # Mimic a prior removal leaving empty subdirectories and stopped service
    # registrations. Only substitute ACL checks for the temporary test root.
    & {
        function Assert-ProgramAccess($Item, [switch]$DriveRoot, [switch]$Ancestor) {
            if ($Item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Unexpected junction.' }
        }
        $defaultProgram = $registeredProgram = Join-Path $root 'Old install'
        $nested = Join-Path $defaultProgram 'deploy/windows/launcher'
        [void][IO.Directory]::CreateDirectory($nested)
        Initialize-ProgramFolder $defaultProgram -Create
        # Program names alone do not establish ownership of a directory.
        [IO.File]::WriteAllText((Join-Path $defaultProgram 'release.json'), '{}')
        $installer = Join-Path $defaultProgram 'deploy/windows/installer'
        [void][IO.Directory]::CreateDirectory($installer)
        [IO.File]::WriteAllText((Join-Path $installer 'Install-Harmoni.ps1'), '')
        if (Test-ProgramInstallation $defaultProgram) { throw 'Accepted a folder without an installation inventory.' }
        $unowned = Join-Path $nested 'keep.txt'
        [IO.File]::WriteAllText($unowned, 'keep')
        try { Initialize-ProgramFolder $defaultProgram -Create; throw 'Accepted unrelated files.' }
        catch { if ($_.Exception.Message -notlike '*contains other files*') { throw } }
        $program = Join-Path $root 'New install'
        [void][IO.Directory]::CreateDirectory($program)
        $main = $ast.EndBlock.Statements | Where-Object { $_ -is [Management.Automation.Language.TryStatementAst] }
        $oldCheck = $main.Body.Statements | Where-Object { $_.Extent.Text.Contains('Initialize-ProgramFolder $registeredProgram') }
        if (-not $oldCheck) { throw 'Missing source-folder check.' }
        & ([scriptblock]::Create($oldCheck.Extent.Text))
        Initialize-ProgramFolder $program -Create
        if ([IO.File]::ReadAllText($unowned) -ne 'keep') { throw 'Modified a file in the old destination.' }
    }

    # A registered installation with only the launcher left can be restored.
    # Names alone, an unregistered default or a bad cache do not prove ownership.
    & {
        function Get-ProgramLocation([switch]$RegisteredOnly) {
            if (-not $RegisteredOnly) { throw 'A fallback path cannot prove installation ownership.' }
            return $registration
        }
        function Assert-ProgramAccess($Item, [switch]$DriveRoot, [switch]$Ancestor) {
            if ($Item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Unexpected junction.' }
        }
        $components = @('deploy')
        $InstallAction = 'Install'
        $defaultProgram = $registration = $registeredProgram = Join-Path $root 'Partial'
        $partial = Join-Path $registeredProgram 'deploy/windows/launcher/Settings.ps1'
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $partial))
        [IO.File]::WriteAllText($partial, 'known launcher')
        $staging = Join-Path $root 'old-release'
        [void][IO.Directory]::CreateDirectory($staging)
        [void][IO.Directory]::CreateDirectory($MachineRoot)
        $entry = @{ path = 'deploy/windows/launcher/Settings.ps1'; sha256 = (Get-FileHash -LiteralPath $partial).Hash }
        Write-JsonFile (Join-Path $staging 'checksums.json') @{ files = @($entry) }
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $archive = Join-Path $root 'old.zip'
        [IO.Compression.ZipFile]::CreateFromDirectory($staging, $archive)
        $hash = (Get-FileHash -LiteralPath $archive).Hash
        $cache = Get-RepairArchivePath $hash
        Copy-Item -LiteralPath $archive -Destination $cache
        Write-JsonFile (Join-Path $MachineRoot 'repair-source.json') @{ archive_sha256 = $hash }
        Initialize-ProgramFolder $registeredProgram -Create
        foreach ($case in @('unregistered','modified','unknown','corrupt cache')) {
            $registration = $registeredProgram
            [IO.File]::WriteAllText($partial, 'known launcher')
            $extra = Join-Path $registeredProgram 'deploy/keep.txt'
            switch ($case) {
                'unregistered' { $registration = $null }
                'modified' { [IO.File]::WriteAllText($partial, 'changed') }
                'unknown' { [IO.File]::WriteAllText($extra, 'preserve') }
                'corrupt cache' { [IO.File]::Delete($extra); [IO.File]::AppendAllText($cache, 'changed') }
            }
            try { Initialize-ProgramFolder $registeredProgram -Create; throw "Accepted $case leftovers." }
            catch { if ($_.Exception.Message -notlike '*contains other files*') { throw } }
        }
    }

    # Full setup replaces files in place. The previous repair image and
    # inventory must agree before any retired executable code can be removed.
    & {
        function Get-ProgramLocation([switch]$RegisteredOnly) { return $registeredProgram }
        $program = $registeredProgram = Join-Path $root 'Upgrade'
        $package = Join-Path $root 'replacement'
        $MachineRoot = Join-Path $root 'machine-upgrade'
        $components = @('server','runtime','help','client')
        $retiredFiles = 'server/hosted_main.py','server/hosted_requirements.txt','runtime/site-packages/reportlab/lib/core.py',
            'runtime/site-packages/reportlab-4.4.9.dist-info/METADATA','help/hosted-review-and-delivery.html','client/dist/assets/old.js'
        $preserved = 'server/main.py','runtime/site-packages/other/lib.py','server/hosted_api.py','client/dist/assets/current.js'
        $unowned = 'server/hosted_local.py'
        $inventory = Join-Path $program 'harmoni-install.json'
        $installed = $retiredFiles + $preserved
        $old = foreach ($name in ($installed + $unowned)) {
            $file = Join-Path $program $name
            [void][IO.Directory]::CreateDirectory((Split-Path -Parent $file))
            [IO.File]::WriteAllText($file, 'original')
            @{ path = $name; sha256 = (Get-FileHash -LiteralPath $file).Hash }
        }
        Write-JsonFile $inventory @{ install_location = $program; files = $installed }
        [void][IO.Directory]::CreateDirectory($package)
        [void][IO.Directory]::CreateDirectory($MachineRoot)
        $checksums = Join-Path $package 'checksums.json'
        Write-JsonFile $checksums @{ files = $old }
        $archive = Join-Path $root 'prior.zip'
        [IO.Compression.ZipFile]::CreateFromDirectory($package, $archive)
        $hash = (Get-FileHash -LiteralPath $archive).Hash
        Write-JsonFile $checksums @{ files = @(@{ path = 'server/main.py' }, @{ path = 'client/dist/assets/current.js' }) }
        $modified = Join-Path $program 'server/hosted_api.py'
        [IO.File]::WriteAllText($modified, 'changed')
        Save-ProgramInventory
        Remove-RetiredArchiveFiles # No repair source yet.
        foreach ($name in $installed) {
            if (-not [IO.File]::Exists((Join-Path $program $name))) { throw 'Removed an unverified file.' }
        }
        [IO.File]::Move($archive, (Get-RepairArchivePath $hash))
        Write-JsonFile (Join-Path $MachineRoot 'repair-source.json') @{ archive_sha256 = $hash }
        Remove-RetiredArchiveFiles
        $saved = Read-JsonFile $inventory
        foreach ($name in $retiredFiles) {
            if ($name -in $saved.files -or [IO.File]::Exists((Join-Path $program $name))) { throw "Kept retired file $name." }
        }
        foreach ($name in $preserved) {
            if ($name -notin $saved.files -or -not [IO.File]::Exists((Join-Path $program $name))) { throw "Removed $name." }
        }
        if ([IO.File]::ReadAllText($modified) -ne 'changed' -or
            -not [IO.File]::Exists((Join-Path $program $unowned))) { throw 'Setup changed unrelated files.' }
    }

    $components = @('tools', 'server')
    [void][IO.Directory]::CreateDirectory($package)
    $manifest = Join-Path $package 'checksums.json'
    Write-JsonFile $manifest @{ files = @(@{ path = 'tools/WinSW.exe' }, @{ path = 'Install Harmoni.cmd' }) }
    Save-ProgramInventory
    Write-JsonFile $manifest @{ files = @(@{ path = 'server/new.py' }) }
    Save-ProgramInventory
    $unrelated = Join-Path $program 'tools/unrelated.txt'
    [IO.File]::WriteAllText($unrelated, 'keep')
    $tracked = Read-JsonFile (Join-Path $program 'harmoni-install.json')
    if ($tracked.installation_id -cnotmatch '^[a-f0-9]{32}$' -or 'tools/WinSW.exe' -notin $tracked.files -or
        'server/new.py' -notin $tracked.files -or 'tools/unrelated.txt' -in $tracked.files) {
        throw 'The removal inventory must cover only installed program files.'
    }
} finally {
    if ((Test-Path -LiteralPath $root) -and (Resolve-Path -LiteralPath $root).Path -eq [IO.Path]::GetFullPath($root)) {
        Remove-Item -LiteralPath $root -Recurse -Force
    }
}
