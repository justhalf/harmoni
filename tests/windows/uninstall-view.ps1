# Exercise the real view and click handlers off-screen with a synthetic worker.
# No elevation, restart, clipboard, deletion or real operator profiles.
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
Add-Type -Path "$repo/deploy/windows/launcher/DisplayForm.cs" -ReferencedAssemblies 'System.Drawing','System.Windows.Forms'
$source = [IO.File]::ReadAllText("$repo/deploy/windows/installer/Uninstall-Wizard.ps1")
$source = $source.Replace('[void]$dialog.ShowDialog()', '& $inspect')
if (-not $source.Contains('& $inspect')) { throw 'Uninstall dialog could not be isolated.' }
# Make the command inert as well as replacing process creation. Fail closed if
# the restart path or confirmation dialog changes.
$source = $source.Replace('shutdown.exe', 'fixture-no-restart.invalid')
$source = $source.Replace('[Diagnostics.Process]::Start($restart)', '(Invoke-TestRestart $restart)')
$source = $source.Replace('[Windows.Forms.MessageBox]::Show($dialog,$question,$dialog.Text,''YesNo'',''Warning'',''Button2'')', '$fixture.answer')
$source = $source.Replace('[void][Windows.Forms.MessageBox]::Show($dialog, $Text, $dialog.Text, ''OK'', ''Warning'')', '$fixture.warning = $Text')
foreach ($mock in 'fixture-no-restart.invalid','(Invoke-TestRestart $restart)','$fixture.answer','$fixture.warning = $Text') {
    if (-not $source.Contains($mock)) { throw "Missing restart isolation: $mock" }
}
. ([scriptblock]::Create($source))
$ico = "$repo/shared/brand/assets/harmoni.ico"
$sample = @{
    program = 'C:\Program Files\GPBB Harmoni'; folders = @('D:\Recorder','D:\Earlier')
    recordings = 5; unsent = 3; history = 'D:\Recorder\Harmoni history.json'; resume = $false; move = ''
}
$fixture = @{ calls = 0; choice = ''; reply = 'blocked'; seen = $false }
$fake = {
    param($Choice, $Report)
    $fixture.calls++
    $fixture.choice = $Choice
    & $Report 'Checking fixture...'
    $fixture.seen = ($view.busy -and -not $next.Enabled -and -not $cancel.Enabled -and $removalStatus.Text -eq 'Checking fixture...')
    return @{
        outcome = $fixture.reply; message = 'Fixture status'; details = @('Fixture details')
        folders = @('E:\Saved'); history = 'E:\Saved\Harmoni history.json'; recordings = 5
    }
}
function Test-VisibleFlag($Control) {
    return -not [ComponentModel.TypeDescriptor]::GetProperties($Control)['Visible'].ShouldSerializeValue($Control)
}
function Invoke-TestClick($Button) {
    # PerformClick requires a visible form. Invoke the WinForms hook instead.
    $hook = [Windows.Forms.Button].GetMethod('OnClick', [Reflection.BindingFlags]'NonPublic,Instance')
    $hook.Invoke($Button, @([EventArgs]::Empty))
}
$inspect = {
    if ($view.page -ne 'review' -or -not $keep.Checked -or $destination.Enabled -or
        $notice.Text -notmatch 'Unsent' -or $locations.Items.Count -ne 4 -or $dialog.ActiveControl -ne $cancel) {
        throw 'Review must default to keeping recordings, show unsent work and focus Cancel.'
    }
    [void]$dialog.Handle
    foreach ($dpi in 96,144,192,288,96) {
        foreach ($area in @(@(570,340),@(1366,720),@(3840,2080))) {
            $work = [Drawing.Rectangle]::new(0,0,$area[0],$area[1])
            $dialog.FitDisplay($dpi,$work,[Drawing.Point]::Empty)
            if (-not $work.Contains($dialog.Bounds) -or $footer.Bottom -gt $dialog.DisplayRectangle.Bottom -or
                $next.Right -gt $cancel.Left -or $back.Right -gt $next.Left -or
                $destination.Right -gt $browse.Left -or $locations.Bottom -gt $keep.Top) {
                throw "Uninstall layout failed at $dpi DPI, $work. Form $($dialog.Bounds), display $($dialog.DisplayRectangle), footer $($footer.Bounds), locations $($locations.Bounds), options $($keep.Bounds), input $($destination.Bounds)."
            }
        }
    }
    $moveOption.Checked = $true
    $destination.Text = 'E:\Saved'
    if (-not $destination.Enabled -or $view.paths[-1] -ne 'E:\Saved\Harmoni history.json') { throw 'Wrong history destination.' }
    Invoke-TestClick $next
    if ($view.page -ne 'blocked' -or -not (Test-VisibleFlag $back) -or $fixture.calls -ne 1 -or
        -not $fixture.seen -or $fixture.choice -ne 'E:\Saved') { throw 'The failed prerequisite could not be retried.' }
    Invoke-TestClick $back
    if ($view.page -ne 'review' -or $destination.Text -ne 'E:\Saved') { throw 'Back lost the selected path.' }
    foreach ($case in 'incomplete','leftovers','pending','success','removed') {
        $fixture.reply = $case
        Set-RemovalPage 'review'
        Invoke-TestClick $next
        if ($view.page -ne $case -or $view.busy -or
            (Test-VisibleFlag $details) -ne ($case -notin 'success','removed') -or
            (Test-VisibleFlag $copyPath) -ne ($case -ne 'removed')) { throw "Unexpected result page for $case." }
        if ($case -eq 'pending' -and $dialog.ActiveControl -ne $cancel) { throw 'Restart must require a deliberate choice.' }
    }
}
$completion = Show-HarmoniUninstallWizard -Review $sample -Worker $fake -IconPath $ico
if ($completion.outcome -ne 'removed') { throw 'The wizard lost its outcome.' }
function Invoke-TestRestart($Command) {
    $fixture.verbs += $Command.Verb
    if ($Command.FileName -ne (Join-Path ([Environment]::SystemDirectory) 'fixture-no-restart.invalid') -or
        $Command.Arguments -ne '/r /t 0' -or -not $Command.UseShellExecute) {
        $fixture.invalid = $true
    }
    $code = $fixture.codes[$fixture.verbs.Count - 1]
    if ($code -eq 1223) { throw [ComponentModel.Win32Exception]::new(1223) }
    $fakeProcess = [pscustomobject]@{ ExitCode = $code }
    Add-Member -InputObject $fakeProcess -MemberType ScriptMethod -Name WaitForExit -Value {}
    Add-Member -InputObject $fakeProcess -MemberType ScriptMethod -Name Dispose -Value {}
    return $fakeProcess
}
$fixture.reply = 'pending'
$inspect = {
    [void]$dialog.Handle
    Invoke-TestClick $next
    if ($view.page -ne 'pending') { throw 'Restart test requires pending removal.' }
    Invoke-TestClick $next
    if ($fixture.invalid -or ($fixture.verbs -join ',') -ne $case.verbs -or
        $fixture.warning -notmatch $case.warning -or $dialog.IsDisposed -ne [bool]$case.closed) {
        throw "Unexpected restart behavior for $($case.name): $($fixture.verbs), $($fixture.warning)"
    }
}
foreach ($case in @(
    @{ name = 'declined'; answer = 'No'; codes = @(); verbs = ''; warning = '^$' }
    @{ name = 'operator'; codes = @(0); verbs = 'open'; warning = '^$'; closed = $true }
    @{ name = 'approved'; codes = @(1314,0); verbs = 'open,runas'; warning = '^$'; closed = $true }
    @{ name = 'cancelled'; codes = @(1314,1223); verbs = 'open,runas'; warning = 'cancelled' }
    @{ name = 'blocked'; codes = @(5,5); verbs = 'open,runas'; warning = 'administrator' }
    @{ name = 'other failure'; codes = @(87); verbs = 'open'; warning = 'could not restart' }
)) {
    $fixture.answer = if ($case.answer) { $case.answer } else { 'Yes' }
    $fixture.codes = $case.codes
    $fixture.verbs = @()
    $fixture.warning = ''
    $fixture.invalid = $false
    $completion = Show-HarmoniUninstallWizard -Review $sample -Worker $fake -IconPath $ico
    if ($completion.outcome -ne 'pending') { throw 'Restart must not mark removal verified.' }
}
$sample.resume = $true
$sample.move = 'F:\Previous choice'
$fixture.reply = 'success'
$inspect = {
    if ((Test-VisibleFlag $moveOption) -or (Test-VisibleFlag $destination) -or $next.Text -notmatch 'Retry') {
        throw 'A resumed removal must retain its original recording decision.'
    }
    Invoke-TestClick $next
    if ($fixture.choice -ne $sample.move) { throw 'Retry changed an existing move.' }
}
$completion = Show-HarmoniUninstallWizard -Review $sample -Worker $fake -IconPath $ico
if ($completion.outcome -ne 'success') { throw 'Resumed removal did not finish.' }
Write-Output 'Uninstall review, paths, status, outcomes, restart, retry and DPI checks passed.'
