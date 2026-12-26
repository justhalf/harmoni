# The operator owns this dialog. Only the supplied worker can change the
# installation. Keep one UI thread so the booth mutexes stay on their owner.
function Show-HarmoniUninstallWizard {
    param(
        [Parameter(Mandatory)]$Review,
        [Parameter(Mandatory)][scriptblock]$Worker,
        [string]$IconPath
    )
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    if (-not ('Harmoni.DisplayForm' -as [type])) {
        Add-Type -Path (Join-Path $PSScriptRoot '../launcher/DisplayForm.cs') -ReferencedAssemblies 'System.Drawing','System.Windows.Forms'
    }
    $previousDpi = [Harmoni.DisplayForm]::EnableDisplayScaling()
    [void][Harmoni.DisplayForm]::SetCurrentProcessExplicitAppUserModelID('GPBB.Harmoni.Setup')
    [Windows.Forms.Application]::EnableVisualStyles()
    $dialog = [Harmoni.DisplayForm]::new()
    $icon = $null
    $mark = $null
    $view = @{
        page = 'review'; result = $null; move = [string]$Review.move; busy = $false
        paths = [Collections.Generic.List[string]]::new()
    }

    function Add-RemovalControl($Parent, $Control, $X, $Y, $Width, $Height, $Text = '') {
        $Control.SetBounds($dialog.Pixels($X), $dialog.Pixels($Y), $dialog.Pixels($Width), $dialog.Pixels($Height))
        if ($Control -is [Windows.Forms.Label]) { $Control.UseMnemonic = $false }
        if ($Text) { $Control.Text = $Text }
        $Parent.Controls.Add($Control)
        return $Control
    }
    function Add-RemovalPath($Label, $Path) {
        if (-not $Path) { return }
        $view.paths.Add($Path)
        [void]$locations.Items.Add("$Label    $Path")
    }
    function Update-RemovalPaths {
        $view.paths.Clear()
        $locations.Items.Clear()
        if ($view.page -eq 'review') {
            Add-RemovalPath 'Installation' $Review.program
            foreach ($path in $Review.folders) { Add-RemovalPath 'Recordings' $path }
            $export = $Review.history
            if ($view.move) {
                Add-RemovalPath 'Move to' $view.move
                if ($export) {
                    try { $export = [IO.Path]::Combine($view.move, [IO.Path]::GetFileName($export)) }
                    catch { $export = $null }
                }
            }
            Add-RemovalPath 'History export' $export
        } else {
            foreach ($path in $view.result.folders) { Add-RemovalPath 'Recordings' $path }
            Add-RemovalPath 'History' $view.result.history
        }
        $locations.Visible = $view.paths.Count -gt 0
        if ($view.paths.Count -and $view.page -ne 'review') { $locations.SelectedIndex = 0 }
        if ($view.page -eq 'review' -and $view.move) { $locations.TopIndex = [Math]::Max(0,$view.paths.Count - 2) }
        $browseSaved.Visible = $copyPath.Visible = $view.page -ne 'review' -and $view.paths.Count -gt 0
    }
    function Set-RemovalPage([string]$Page) {
        $view.page = $Page
        $reviewing = $Page -eq 'review'
        $progressing = $Page -eq 'working'
        $finished = $Page -in 'success','leftovers','removed','pending'
        $editable = $reviewing -and -not $Review.resume
        $step.Text = if ($reviewing) { '1 of 3    Review' } elseif ($finished) { '3 of 3    Finish' } else { '2 of 3    Removal' }
        $keep.Visible = $moveOption.Visible = $destination.Visible = $browse.Visible = $editable
        $destination.Enabled = $browse.Enabled = $moveOption.Checked
        $bar.Visible = $removalStatus.Visible = $progressing
        $details.Visible = $Page -in 'pending','blocked','incomplete','leftovers'
        $back.Visible = $Page -eq 'blocked' -and -not $Review.resume
        $next.Enabled = $cancel.Enabled = -not $progressing
        $cancel.Visible = $Page -notin 'success','removed'
        $cancel.Text = switch ($Page) {
            'pending' { 'Restart &later' }
            'leftovers' { '&Finish' }
            'incomplete' { '&Close' }
            default { 'Cancel' }
        }
        $notice.ForeColor = [Drawing.Color]::FromArgb(63,82,102)
        $notice.Text = ''
        $summary.Text = ''
        $locations.Visible = $browseSaved.Visible = $copyPath.Visible = $false
        if ($reviewing) {
            $heading.Text = 'Uninstall GPBB Harmoni?'
            $next.Text = '&Uninstall'
            $summary.Text = 'This removes Harmoni, both Windows services, local sign-ins, saved settings and the local database. Your Cloudflare and Soniox accounts stay unchanged.'
            $notice.Text = if ($Review.recordings -eq 1) { '1 recording found.' }
                           elseif ($Review.recordings) { "$($Review.recordings) recordings found." }
                           else { 'No recordings found.' }
            if ($Review.history) { $notice.Text += ' Service history will be exported.' }
            else { $notice.Text += ' No local database to export.' }
            if ($Review.unsent -gt 0) {
                $notice.ForeColor = [Drawing.Color]::FromArgb(145,63,21)
                $notice.Text += " Unsent archive changes will be lost ($($Review.unsent))."
            }
            if ($Review.resume) {
                $heading.Text = 'Resume removal'
                $summary.Text = 'An earlier removal needs a final check. Retry to verify what remains and finish the outstanding steps. The original recording choice stays in effect.'
                $next.Text = '&Retry'
                $notice.Text = 'Close this window to resume later from Windows Settings > Apps > Installed apps.'
            }
            Update-RemovalPaths
        } elseif ($progressing) {
            $heading.Text = 'Removing GPBB Harmoni'
            $summary.Text = 'Please keep this window open. Windows may ask for administrator approval.'
            $next.Text = 'Working...'
        } else {
            $heading.Text = switch ($Page) {
                'blocked'    { 'Unable to continue' }
                'incomplete' { 'Uninstall incomplete' }
                'pending'    { 'Restart required' }
                'leftovers'  { 'Uninstalled with leftovers' }
                'removed'    { 'Already removed' }
                default      { 'Uninstalled successfully' }
            }
            $next.Text = switch ($Page) {
                'blocked'    { '&Check again' }
                'incomplete' { '&Retry' }
                'pending'    { '&Restart now' }
                'leftovers'  { '&Retry cleanup' }
                default      { '&Finish' }
            }
            $summary.Text = [string]$view.result.message
            if ($Page -eq 'blocked') {
                $notice.Text = 'Resolve the problem above, then choose Check again.'
            } elseif ($Page -eq 'incomplete') {
                $notice.Text = 'Choose Retry, or resume later from Windows Settings > Apps > Installed apps > GPBB Harmoni.'
            } elseif ($Page -eq 'pending') {
                $notice.Text = 'Save your work before restarting. After restart, open GPBB Harmoni in Installed apps and retry to confirm removal.'
            } elseif ($Page -ne 'removed') {
                $notice.Text = 'In each browser, open Settings > Site data and clear data for the Harmoni Admin, Viewer and Verifier addresses.'
            }
            if ($Page -in 'success','leftovers','pending') {
                if (-not $view.result.recordings) { $summary.Text += ' No recordings were found.' }
                if (-not $view.result.history) { $summary.Text += ' There was no database to export.' }
            }
            if ($Page -notin 'blocked','removed') { Update-RemovalPaths }
        }
        if (-not $progressing) {
            $summary.ScrollBars = if ($summary.Lines.Count -gt 3 -or $summary.Text.Length -gt 175) { 'Vertical' } else { 'None' }
            # Enter should never trigger removal or a restart on first display.
            $dialog.ActiveControl = if ($Page -in 'success','removed') { $next } else { $cancel }
        }
    }
    function Show-RemovalDetails {
        $info = [Harmoni.DisplayForm]::new()
        try {
            $info.Text = 'GPBB Harmoni removal details'
            $info.StartPosition = 'CenterParent'
            $info.FormBorderStyle = 'FixedDialog'
            $info.MaximizeBox = $false
            $info.ClientSize = [Drawing.Size]::new($info.Pixels(610),$info.Pixels(370))
            $body = [Windows.Forms.TextBox]::new()
            $body.ReadOnly = $body.Multiline = $true
            $body.ScrollBars = 'Vertical'
            $body.Font = $info.InputFont(10)
            $body.AccessibleName = 'Removal details'
            $body.SetBounds($info.Pixels(18),$info.Pixels(18),$info.Pixels(574),$info.Pixels(286))
            $body.BackColor = [Drawing.Color]::White
            $body.Text = (@($heading.Text, $summary.Text, $notice.Text) + @($view.result.details) + @($locations.Items)) -join [Environment]::NewLine
            $body.Select(0,0)
            $info.Controls.Add($body)
            $done = [Windows.Forms.Button]::new()
            $done.Text = 'Close'
            $done.DialogResult = 'OK'
            $done.SetBounds($info.Pixels(478),$info.Pixels(316),$info.Pixels(114),$info.Pixels(36))
            $info.Controls.Add($done)
            $info.CancelButton = $done
            [void]$info.ShowDialog($dialog)
        } finally { $info.Dispose() }
    }
    function Show-RemovalWarning([string]$Text) {
        [void][Windows.Forms.MessageBox]::Show($dialog, $Text, $dialog.Text, 'OK', 'Warning')
    }
    function Invoke-RemovalRestart {
        # Restart rights can differ from permission to uninstall. Try the operator
        # first, then request approval for only Windows' own restart command.
        $system = [Environment]::SystemDirectory
        $restart = [Diagnostics.ProcessStartInfo]::new((Join-Path $system 'shutdown.exe'), '/r /t 0')
        $restart.WorkingDirectory = $system
        $restart.WindowStyle = 'Hidden'
        $restart.UseShellExecute = $true
        foreach ($verb in 'open','runas') {
            $restart.Verb = $verb
            try {
                $process = [Diagnostics.Process]::Start($restart)
                try {
                    $process.WaitForExit()
                    $code = $process.ExitCode
                } finally { $process.Dispose() }
            } catch {
                $cause = $_.Exception.GetBaseException()
                if ($cause -isnot [ComponentModel.Win32Exception]) { break }
                $code = $cause.NativeErrorCode
            }
            if ($code -eq 0) { $dialog.Close(); return }
            if ($code -eq 1223) {
                Show-RemovalWarning 'Restart was cancelled. Choose Restart now to try again, or Restart later.'
                return
            }
            # Access denied, elevation required, or shutdown privilege missing.
            if ($code -notin 5,740,1314) { break }
        }
        Show-RemovalWarning 'Windows could not restart. Choose Restart later and ask an administrator to restart this computer.'
    }

    try {
        $dialog.SuspendLayout()
        $dialog.Text = 'Uninstall GPBB Harmoni'
        $dialog.StartPosition = 'CenterScreen'
        $dialog.FormBorderStyle = 'FixedDialog'
        $dialog.MaximizeBox = $false
        $dialog.Font = $dialog.Typeface('Segoe UI',10)
        $dialog.ClientSize = [Drawing.Size]::new($dialog.Pixels(680), $dialog.Pixels(546))
        $dialog.ForeColor = [Drawing.Color]::FromArgb(35,48,68)
        $dialog.BackColor = [Drawing.Color]::White
        $banner = Add-RemovalControl $dialog ([Windows.Forms.Panel]::new()) 0 0 680 72
        $banner.BackColor = [Drawing.Color]::FromArgb(32,57,83)
        $banner.ForeColor = [Drawing.Color]::White
        if ($IconPath -and [IO.File]::Exists($IconPath)) {
            $icon = [Drawing.Icon]::new($IconPath,64,64)
            $dialog.Icon = $icon
            # Let Windows decode the PNG-compressed icon entries.
            $mark = [Drawing.Icon]::FromHandle($icon.Handle).ToBitmap()
            $brand = Add-RemovalControl $banner ([Windows.Forms.PictureBox]::new()) 26 14 44 44
            $brand.SizeMode = 'Zoom'
            $brand.Image = $mark
        }
        $nameLabel = Add-RemovalControl $banner ([Windows.Forms.Label]::new()) 82 11 308 50 'GPBB Harmoni'
        $nameLabel.TextAlign = 'MiddleLeft'
        $nameLabel.Font = $dialog.Typeface('Segoe UI Semibold',16)
        $step = Add-RemovalControl $banner ([Windows.Forms.Label]::new()) 390 14 260 44
        $step.TextAlign = 'MiddleRight'
        $step.ForeColor = [Drawing.Color]::FromArgb(242,224,172)
        $heading = Add-RemovalControl $dialog ([Windows.Forms.Label]::new()) 26 88 624 40
        $heading.Font = $dialog.Typeface('Segoe UI Semibold',17)
        $summary = Add-RemovalControl $dialog ([Windows.Forms.TextBox]::new()) 30 132 620 68
        $summary.ReadOnly = $summary.Multiline = $true
        $summary.Height = $dialog.Pixels(68)
        $summary.ForeColor = $dialog.ForeColor
        $summary.BorderStyle = 'None'
        $summary.Font = $dialog.InputFont(11)
        $summary.AccessibleName = 'Removal summary'
        $summary.BackColor = [Drawing.Color]::White
        $notice = Add-RemovalControl $dialog ([Windows.Forms.Label]::new()) 27 204 626 54
        $removalStatus = Add-RemovalControl $dialog ([Windows.Forms.Label]::new()) 27 258 626 72
        $removalStatus.AccessibleRole = 'StatusBar'
        $bar = Add-RemovalControl $dialog ([Windows.Forms.ProgressBar]::new()) 30 334 620 18
        $bar.Style = 'Marquee'
        $bar.AccessibleName = 'Removal progress'
        $locations = Add-RemovalControl $dialog ([Windows.Forms.ListBox]::new()) 30 262 620 110
        $locations.IntegralHeight = $false
        $locations.HorizontalScrollbar = $true
        $locations.AccessibleName = 'Recording and history locations'
        $keep = Add-RemovalControl $dialog ([Windows.Forms.RadioButton]::new()) 30 382 257 30 '&Keep recordings here'
        $moveOption = Add-RemovalControl $dialog ([Windows.Forms.RadioButton]::new()) 300 382 348 30 '&Move recordings and history to'
        $keep.Checked = -not $view.move
        $moveOption.Checked = [bool]$view.move
        $destination = Add-RemovalControl $dialog ([Windows.Forms.TextBox]::new()) 30 419 492 30
        $destination.AutoSize = $false
        $destination.Font = $dialog.InputFont(10)
        $destination.AccessibleName = 'Destination folder'
        $destination.Text = $view.move
        $browse = Add-RemovalControl $dialog ([Windows.Forms.Button]::new()) 532 415 118 36 '&Browse...'
        $browseSaved = Add-RemovalControl $dialog ([Windows.Forms.Button]::new()) 30 396 148 36 '&Open folder'
        $copyPath = Add-RemovalControl $dialog ([Windows.Forms.Button]::new()) 190 396 130 36 'Copy &path'
        $footer = Add-RemovalControl $dialog ([Windows.Forms.Panel]::new()) 0 474 680 72
        $footer.BackColor = [Drawing.Color]::FromArgb(244,245,247)
        $details = Add-RemovalControl $footer ([Windows.Forms.Button]::new()) 28 17 138 38 '&View details'
        $back = Add-RemovalControl $footer ([Windows.Forms.Button]::new()) 224 17 105 38 '&Back'
        $next = Add-RemovalControl $footer ([Windows.Forms.Button]::new()) 340 17 160 38
        $next.BackColor = [Drawing.Color]::FromArgb(41,75,115)
        $next.ForeColor = [Drawing.Color]::White
        $next.FlatStyle = 'Flat'
        $next.FlatAppearance.BorderSize = 0
        $cancel = Add-RemovalControl $footer ([Windows.Forms.Button]::new()) 512 17 138 38
        $dialog.CancelButton = $cancel
        $cancel.Add_Click({ if (-not $view.busy) { $dialog.Close() } })
        $dialog.Add_FormClosing({
            param($Sender,$Event)
            if ($view.busy -and $Event.CloseReason -eq 'UserClosing') { $Event.Cancel = $true }
        })
        $details.Add_Click({ Show-RemovalDetails })
        $back.Add_Click({ Set-RemovalPage 'review' })
        $moveOption.Add_CheckedChanged({
            $destination.Enabled = $browse.Enabled = $moveOption.Checked
            $view.move = if ($moveOption.Checked) { $destination.Text.Trim() } else { '' }
            Update-RemovalPaths
        })
        $destination.Add_TextChanged({
            $view.move = $destination.Text.Trim()
            Update-RemovalPaths
        })
        $browse.Add_Click({
            $picker = [Windows.Forms.FolderBrowserDialog]::new()
            try {
                $picker.Description = 'Choose a new folder for Harmoni recordings and history.'
                if ([IO.Directory]::Exists($view.move)) { $picker.SelectedPath = $view.move }
                if ($picker.ShowDialog($dialog) -eq 'OK') { $destination.Text = $picker.SelectedPath }
            } finally { $picker.Dispose() }
        })
        $browseSaved.Add_Click({
            if ($locations.SelectedIndex -lt 0) { return }
            $folder = $view.paths[$locations.SelectedIndex]
            try {
                if ($folder -eq $view.result.history) { $folder = [IO.Path]::GetDirectoryName($folder) }
                if (-not [IO.Directory]::Exists($folder)) { throw 'Missing folder' }
                [void][Diagnostics.Process]::Start([Diagnostics.ProcessStartInfo]::new($folder))
            } catch { Show-RemovalWarning 'Windows could not open that folder. Reconnect its drive and try again.' }
        })
        $copyPath.Add_Click({
            if ($locations.SelectedIndex -lt 0) { return }
            try { [Windows.Forms.Clipboard]::SetText($view.paths[$locations.SelectedIndex]) }
            catch { Show-RemovalWarning 'The clipboard is in use. Try copying the selected path again.' }
        })
        $reportStatus = {
            param([string]$StatusText)
            $removalStatus.Text = $StatusText
            [Windows.Forms.Application]::DoEvents()
        }.GetNewClosure()
        $next.Add_Click({
            if ($view.busy) { return }
            if ($view.page -in 'success','removed') { $dialog.Close(); return }
            if ($view.page -eq 'pending') {
                $question = 'Restart Windows now? Save your work first. Other applications will close. Windows may ask for administrator approval.'
                if ([Windows.Forms.MessageBox]::Show($dialog,$question,$dialog.Text,'YesNo','Warning','Button2') -eq 'Yes') {
                    Invoke-RemovalRestart
                }
                return
            }
            if ($view.page -eq 'review' -and $moveOption.Checked -and -not $Review.resume -and
                ($view.move -notmatch '^[a-z]:[\\/]|^\\\\' -or $view.move.IndexOfAny([IO.Path]::GetInvalidPathChars()) -ge 0)) {
                Show-RemovalWarning 'Choose a destination folder or enter its full path.'
                [void]$destination.Focus()
                return
            }
            $view.busy = $true
            try {
                Set-RemovalPage 'working'
                & $reportStatus 'Checking the installation and recording status...'
                $view.result = & $Worker $view.move $reportStatus
                if ($view.result.outcome -notin 'success','removed','pending','leftovers','incomplete','blocked') {
                    throw 'Missing completion status'
                }
            } catch {
                # Never put an unfiltered worker exception or a success claim in the dialog.
                $view.result = @{
                    outcome = 'incomplete'
                    message = 'Harmoni could not verify removal. Close any open Harmoni windows and retry.'
                    details = @('The removal worker did not return a verified result.')
                }
            } finally { $view.busy = $false }
            Set-RemovalPage $view.result.outcome
        })
        Set-RemovalPage 'review'
        $dialog.ResumeLayout($true)
        [void]$dialog.ShowDialog()
        return $view.result
    } finally {
        $dialog.Dispose()
        if ($mark) { $mark.Dispose() }
        if ($icon) { $icon.Dispose() }
        [Harmoni.DisplayForm]::RestoreDisplayScaling($previousDpi)
    }
}
