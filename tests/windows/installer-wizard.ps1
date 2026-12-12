# Test the wire protocol and hidden window layout without installing or elevating.
$ErrorActionPreference = 'Stop'
$path = (Resolve-Path (Join-Path $PSScriptRoot '../../deploy/windows/installer/Install-Harmoni.ps1')).Path
$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$errors)
if ($errors.Count) { throw ($errors -join [Environment]::NewLine) }
$statements = $ast.EndBlock.Statements
$guard = $statements | Where-Object { $_.Extent.Text.StartsWith('if ($PSBoundParameters.ContainsKey(') }
$header = $ast.ParamBlock.Extent.Text + [Environment]::NewLine + $guard.Extent.Text
$validate = [scriptblock]::Create($header)
$id = [Guid]::NewGuid().ToString('N')
foreach ($invalid in @(
    @{ WizardPipe = $id }
    @{ WizardPipe = 'A' * 32; Bundled = $true }
    @{ WizardPipe = $id + '0'; Bundled = $true }
    @{ WizardPipe = $id; Bundled = $true; VerifyPackage = $true }
    @{ WizardPipe = $id; Bundled = $true; InstallAction = 'Enroll' }
)) {
    try { & $validate @invalid; throw 'Accepted an invalid wizard request.' }
    catch { if ($_.Exception.Message -ne 'Invalid setup wizard request.') { throw } }
}

# Extract only connection, reporting and shortcut verification. No machine
# operations, shortcut writes or PowerShell dialogs are needed in the worker.
$main = $statements | Where-Object { $_ -is [Management.Automation.Language.TryStatementAst] }
$body = $main.Body.Statements
$connect = $body | Where-Object { $_.Extent.Text.StartsWith('if ($WizardPipe)') }
$folderSteps = $body | Where-Object {
    $_.Extent.Text.StartsWith('$progressState.checkingFolder =') -or
        $_.Extent.Text.StartsWith('Initialize-ProgramFolder $program -Create') -or
        $_.Extent.Text.StartsWith('if ($useLocalhost)')
}
if ($folderSteps.Count -ne 6) { throw 'Could not isolate folder and port validation.' }
$operator = $body | Where-Object { $_.Extent.Text.StartsWith('if (-not $Elevated)') }
$finish = $operator.Clauses[0].Item2.Statements | Where-Object {
    $_.Extent.Text.StartsWith('foreach ($entry in $shortcuts)') -or
        ($_.Extent.Text.StartsWith('if ($WizardPipe)') -and $_.Extent.Text.Contains("Write-WizardLine 'DONE'"))
}
if ($finish.Count -ne 2) { throw 'Could not isolate shortcut verification and completion.' }
$workerCode = @(
    $header
    '$ErrorActionPreference = "Stop"'
    ($statements | Where-Object Name -in 'Write-WizardLine','Set-SetupStep','Close-SetupProgress').Extent.Text
    {
        $progressState = @{}
        function Set-VerifiedShortcut($Shell, $Entry, $Launcher) {
            if ($Entry.path -eq 'broken.lnk') { throw "Shortcut failed`r`nDONE" }
        }
        function Initialize-ProgramFolder($Path, [switch]$Create) {
            if ($fixture -eq 'folder') { throw 'That folder contains other files.' }
        }
    }.ToString()
    'try {'
    $connect.Extent.Text
    '$useLocalhost = $fixture -eq "ports"'
    ($folderSteps.Extent.Text -replace '\[Net\.NetworkInformation\.IPGlobalProperties\]::GetIPGlobalProperties\(\).GetActiveTcpListeners\(\)', '@([pscustomobject]@{ Port = 8080 })')
    'if ($Elevated) { Set-SetupStep "Checking services"; throw "Stop Harmoni first." }'
    $finish.Extent.Text
    '}'
    $main.CatchClauses[0].Extent.Text
    'finally'
    $main.Finally.Extent.Text
) -join [Environment]::NewLine

foreach ($case in 'success', 'shortcut', 'admin', 'folder', 'ports') {
    $role = if ($case -in 'admin','folder','ports') { 'admin' } else { 'user' }
    $server = [IO.Pipes.NamedPipeServerStream]::new("GpbbHarmoniSetup-$id-$role", 'In', 1, 'Byte', 'Asynchronous')
    $reader = $null
    $worker = [PowerShell]::Create()
    try {
        $last = if ($case -eq 'shortcut') { 'broken.lnk' } else { 'panel.lnk' }
        $worker.Runspace.SessionStateProxy.SetVariable('shortcuts', @(@{ path = 'start.lnk' }, @{ path = $last }))
        $worker.Runspace.SessionStateProxy.SetVariable('fixture', $case)
        [void]$worker.AddScript($workerCode).AddParameter('WizardPipe', $id).AddParameter('Bundled', $true)
        if ($role -eq 'admin') { [void]$worker.AddParameter('Elevated', $true) }
        $connection = $server.BeginWaitForConnection($null, $null)
        $work = $worker.BeginInvoke()
        if (-not $connection.AsyncWaitHandle.WaitOne(5000)) { throw "Missing $role connection." }
        $server.EndWaitForConnection($connection)
        $reader = [IO.StreamReader]::new($server, [Text.UTF8Encoding]::new($false, $true), $false)
        $read = $reader.ReadToEndAsync()
        if (-not $read.Wait(5000)) { throw "The $role pipe did not close." }
        [void]$worker.EndInvoke($work)
        if ($worker.Streams.Error.Count) { throw ($worker.Streams.Error -join '; ') }
        $expected = switch ($case) {
            'folder' { 'FOLDER_ERROR That folder contains other files.' }
            'ports' {
                'STEP Checking Cloudflare localhost ports...'
                'ERROR Cloudflare localhost ports already in use (8080). Close the other application and retry, or select Back and clear the Cloudflare localhost option to use the dedicated ports.'
            }
            'admin' { 'STEP Checking services'; 'ERROR Stop Harmoni first.' }
            default {
                'STEP Creating and checking start.lnk...'
                "STEP Creating and checking $last..."
                if ($case -eq 'success') { 'DONE' } else { 'ERROR Shortcut failed DONE' }
            }
        }
        if ($read.Result.TrimEnd() -cne ($expected -join [Environment]::NewLine)) {
            throw "Unexpected wizard messages for $case. Received $($read.Result)"
        }
    } finally {
        if ($reader) { $reader.Dispose() }
        $server.Dispose()
        $worker.Dispose()
    }
}

# Compile exactly the wizard and shared layout code used by the package.
# Construct the form directly and visit pages without starting a worker.
$repo = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
$sources = @(
    (Join-Path $repo 'deploy/windows/launcher/DisplayForm.cs')
    (Join-Path $repo 'deploy/windows/package/SetupLauncher.cs')
)
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
$types = Add-Type -Path $sources -ReferencedAssemblies System.Windows.Forms,System.Drawing,System.IO.Compression,System.IO.Compression.FileSystem -PassThru
$wizardType = ($types | Where-Object Name -eq 'SetupLauncher').GetNestedType('SetupWizard','NonPublic')
$pageType = $wizardType.GetNestedType('Page','NonPublic')
$showPage = $wizardType.GetMethod('ShowPage',[Reflection.BindingFlags]'NonPublic,Instance')
$prior = [Harmoni.DisplayForm]::EnableDisplayScaling()
$icon = [Drawing.Icon]::new((Join-Path $repo 'shared/brand/assets/harmoni.ico'), 64, 64)
$mark = [Drawing.Image]::FromFile((Join-Path $repo 'shared/brand/assets/harmoni-app-512.png'))
$config = [IO.Path]::Combine([IO.Path]::GetTempPath(), "harmoni-ports-$id.conf")
try {
    $portDefault = $wizardType.GetMethod('UseLocalhostPorts',[Reflection.BindingFlags]'NonPublic,Static')
    if (-not $portDefault.Invoke($null, @($config, $true)) -or $portDefault.Invoke($null, @($config, $false))) {
        throw 'Only a new installation should default to localhost when the configuration is missing.'
    }
    foreach ($enabled in $false,$true) {
        $contents = if ($enabled) { 'listen [::1]:80;' } else { 'listen 127.0.0.1:18191;' }
        [IO.File]::WriteAllText($config, $contents)
        if ($portDefault.Invoke($null, @($config, $true)) -ne $enabled) { throw 'The saved port choice was lost.' }
    }
    if ($mark.Width -lt 512 -or $mark.Height -lt 512) { throw 'Wizard artwork is undersized.' }
    $wizard = [Activator]::CreateInstance($wizardType, @('Install',$repo,$icon,$mark))
    [void]$wizard.Handle
    $folder = $wizardType.GetField('folder','NonPublic,Instance').GetValue($wizard)
    $folder.Text = 'D:\GPBB Harmoni'
    $next = $wizardType.GetField('next','NonPublic,Instance').GetValue($wizard)
    $browse = $wizardType.GetField('browse','NonPublic,Instance').GetValue($wizard)
    $flags = [Reflection.BindingFlags]'NonPublic,Instance'
    $ready = $wizardType.GetMethod('ReadyToRun',$flags)
    $handleLine = $wizardType.GetMethod('HandleProgress',$flags)
    $current = $wizardType.GetField('page',$flags)
    $program = $wizardType.GetField('program',$flags)
    $message = $wizardType.GetField('body',$flags).GetValue($wizard)
    $ports = $wizardType.GetField('localhostPorts',$flags).GetValue($wizard)
    foreach ($choice in $false,$true) {
        $ports.Checked = $choice
        $showPage.Invoke($wizard, @([Enum]::Parse($pageType,'Review')))
        if ($message.Text.Contains('80, 8080 and 8090 enabled') -ne $choice) { throw 'Review shows the wrong ports.' }
        $showPage.Invoke($wizard, @([Enum]::Parse($pageType,'Options')))
        if ($ports.Checked -ne $choice) { throw 'Back lost the Cloudflare setting.' }
    }
    $typedPath = Join-Path $env:ProgramFiles 'Harmoni Custom Location'
    $folder.Text = $typedPath
    $showPage.Invoke($wizard, @([Enum]::Parse($pageType,'Options')))
    if ($ready.Invoke($wizard,@()) -or $current.GetValue($wizard) -ne 'Review' -or
        $program.GetValue($wizard) -cne $typedPath -or -not $message.Text.Contains($typedPath)) {
        throw 'A typed destination did not reach the review screen.'
    }
    $handleLine.Invoke($wizard,@('ERROR Approval cancelled.',$false))
    $showPage.Invoke($wizard, @([Enum]::Parse($pageType,'Failed')))
    if (-not $ready.Invoke($wizard,@())) { throw 'An unrelated failure unexpectedly changed the destination.' }
    $handleLine.Invoke($wizard,@('FOLDER_ERROR That folder contains other files.',$false))
    $handleLine.Invoke($wizard,@('ERROR Generic failure.',$true))
    $showPage.Invoke($wizard, @([Enum]::Parse($pageType,'Failed')))
    if (-not $message.Text.Contains($typedPath) -or -not $message.Text.Contains('other files') -or
        $ready.Invoke($wizard,@()) -or $current.GetValue($wizard) -ne 'Options' -or $folder.Text -cne $typedPath) {
        throw 'Retry did not return to the rejected installation folder for editing.'
    }
    $newPath = Join-Path $env:ProgramFiles 'New Harmoni folder'
    $folder.Text = $newPath
    if ($ready.Invoke($wizard,@()) -or $current.GetValue($wizard) -ne 'Review' -or
        $program.GetValue($wizard) -cne $newPath -or -not $message.Text.Contains($newPath) -or
        -not $ready.Invoke($wizard,@())) { throw 'The replacement folder did not reach the next install attempt.' }
    $folder.Text = 'D:\GPBB Harmoni'
    foreach ($dpi in @(96,120,144,168,192,216,240,288,336,384,480,132,96)) {
        foreach ($size in @(@(570,340),@(800,540),@(1366,720),@(1080,1860),@(1920,1032),@(3840,2080))) {
            $work = [Drawing.Rectangle]::new(0,0,$size[0],$size[1])
            $wizard.FitDisplay($dpi,$work,[Drawing.Point]::Empty)
            foreach ($page in @('Welcome','Options','Review','Working','Complete','Failed')) {
                $showPage.Invoke($wizard, @([Enum]::Parse($pageType,$page)))
                if (-not $work.Contains($wizard.Bounds) -or $next.Right -gt $next.Parent.ClientSize.Width -or
                    $next.Bottom -gt $next.Parent.ClientSize.Height -or $next.Parent.Bottom -gt $wizard.DisplayRectangle.Bottom -or
                    $folder.Right -ge $browse.Left -or $folder.Text -ne 'D:\GPBB Harmoni') {
                    throw "Wizard layout failed on $page at $dpi DPI with work area $work, window $($wizard.Bounds), display $($wizard.DisplayRectangle) and footer $($next.Parent.Bounds)."
                }
            }
        }
    }

    # A small desktop can cap a window sized for a larger monitor. Fit the
    # next monitor using the actual window frame, even after that cap.
    $desktop = [Drawing.Rectangle]::new(0,0,1024,768)
    $wizard.MaximumSize = $desktop.Size
    $wizard.FitDisplay(168,[Drawing.Rectangle]::new(0,0,3840,2080),[Drawing.Point]::Empty)
    $showPage.Invoke($wizard, @([Enum]::Parse($pageType,'Welcome')))
    $small = [Drawing.Rectangle]::new(0,0,570,340)
    $wizard.FitDisplay(192,$small,$small.Location)
    if (-not $small.Contains($wizard.Bounds) -or $next.Parent.Bottom -gt $wizard.DisplayRectangle.Bottom) {
        throw "After a capped resize, wizard $($wizard.Bounds) or its footer did not fit $small."
    }
    $wizard.FitDisplay(96,$desktop,$desktop.Location)
    if (-not $wizard.AutoScrollPosition.IsEmpty -or -not $wizard.ClientRectangle.Contains($next.Parent.Bounds)) {
        throw "The wizard retained a scroll offset or clipped the footer after returning to $desktop."
    }
} finally {
    [IO.File]::Delete($config)
    if ($wizard) { $wizard.Dispose() }
    $icon.Dispose()
    $mark.Dispose()
    [Harmoni.DisplayForm]::RestoreDisplayScaling($prior)
}
Write-Output 'Windows wizard protocol, artwork and six-page display checks passed.'
