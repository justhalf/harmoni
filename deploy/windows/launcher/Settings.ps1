function New-BoothDialog([string]$Title, [int]$Height = 580) {
    $dialog = [Windows.Forms.Form]::new()
    $dialog.Text = $Title
    $dialog.Width = 625
    $dialog.Height = $Height
    $dialog.StartPosition = 'CenterParent'
    $dialog.AutoScaleMode = 'Dpi'
    $dialog.Font = [Drawing.Font]::new('Segoe UI', 11)
    $dialog.AutoScroll = $true
    if (Test-Path -LiteralPath $iconPath) { $dialog.Icon = [Drawing.Icon]::new($iconPath) }
    return $dialog
}

function Add-SetupControl($Dialog, [string]$Type, [string]$LabelText, [int]$Y) {
    $control = New-Object ("Windows.Forms." + $Type)
    if ($Type -eq 'CheckBox') {
        $control.Text = $LabelText
        $control.SetBounds(22, $Y, 555, 31)
    } else {
        $label = [Windows.Forms.Label]::new()
        $label.Text = $LabelText
        $label.SetBounds(22, $Y, 555, 23)
        $Dialog.Controls.Add($label)
        $control.SetBounds(22, ($Y + 25), 555, 31)
    }
    $control.AccessibleName = $LabelText
    $Dialog.Controls.Add($control)
    return $control
}

function Add-SetupButton($Dialog, [string]$Text, [int]$X, [int]$Y, [int]$Width) {
    $button = [Windows.Forms.Button]::new()
    $button.Text = $Text
    $button.SetBounds($X, $Y, $Width, 37)
    $Dialog.Controls.Add($button)
    return $button
}

function Get-BoothSetup {
    # Report saved checks only. This runs during stopped-panel refresh and never
    # starts capture, probes remote services or opens the connector's token.
    $prefs = Read-JsonFile $PrivateSettings
    $enrollment = Read-JsonFile (Join-Path $MachineRoot 'tunnel-status.json')
    $lastCheck = Read-JsonFile (Join-Path $OperatorRoot 'local-check.json')
    $access = (Read-ProfilePrivateValue $prefs.admin_password) -and
        (Read-ProfilePrivateValue $prefs.soniox_key) -and
        (Read-ProfilePrivateValue $prefs.signing_secret) -and
        ($env:HARMONI_INVITATION_KEYS -or (Read-ProfilePrivateValue $prefs.invitation_key))
    $key = $access -and $prefs.soniox_region -eq $site.soniox_region -and [bool]$prefs.soniox_verified_at
    $audio = [bool]$prefs.audio_device.name
    $signal = $audio -and $prefs.audio_test.state -eq 'Listening'
    $tunnel = [bool]$enrollment.saved
    $local = [bool]$lastCheck.checked_at
    $folder = [bool]$prefs.recording_checked_at
    $rows = @(
        @{ name = 'Windows components'; result = 'Installed for this AV account'; action = 'guide'; label = 'Setup guide' }
        @{ name = 'GPBB tunnel'; action = 'tunnel'; issue = -not $tunnel
           label = if ($tunnel) { 'Manage tunnel' } else { 'Configure tunnel' }
           result = if ($tunnel) { 'Token saved. Check public routes when hosting.' } else { 'Connector token required for public access' } }
        @{ name = 'Access and Japan key'; action = 'access'; label = 'Set access'; issue = -not $key
           result = if (-not $access) { 'Save access for this Windows profile' }
                    elseif ($key) { 'Access saved. Key verified.' } else { 'Access saved. Check key.' } }
        @{ name = 'Recording folder'; issue = -not $folder; action = if ($folder) { 'recordings' } else { 'access' }
           label = if ($folder) { 'Open folder' } else { 'Check folder' }
           result = if ($folder) { 'Write check passed when saved' } else { 'Save settings to test the folder' } }
        @{ name = 'KU audio input'; action = 'audio'; label = 'Choose input'; issue = -not $signal
           result = if (-not $audio) { 'Select a mixer input' } elseif ($signal) { 'Saved. Signal detected at last test.' }
                    elseif ($prefs.audio_test.state) { "Saved. Last test - $($prefs.audio_test.state)" } else { 'Saved. Not tested.' } }
        @{ name = 'Viewer, Admin and Verifier'; action = 'local_routes'; label = 'Test locally'; issue = -not $local
           result = if ($local) { 'All three sites passed the local check' } else { 'Local checks pending' } }
    )
    return @{
        access = $access; key = $key; tunnel = $tunnel; input = $audio; signal = $signal; local = $local
        canStart = $access
        complete = $access -and $folder -and $key -and $signal -and $local -and $tunnel
        rows = $rows
    }
}

function Show-BoothSetup {
    while ($ui.status.phase -in @('stopped', 'complete')) {
        $checks = Get-BoothSetup
        $dialog = New-BoothDialog 'Booth setup - Hosting stopped' 625
        try {
            $dialog.ClientSize = [Drawing.Size]::new(710, 565)
            $intro = [Windows.Forms.Label]::new()
            $intro.SetBounds(22, 16, 650, 60)
            $intro.Text = if ($checks.complete) { 'Booth checks complete. When hosting, check the public routes and run a private rehearsal.' }
                else { 'Finish the checks below before Sunday. Save access first to test the three sites locally without opening the public tunnel.' }
            $dialog.Controls.Add($intro)
            $y = 80
            $firstPending = $null
            foreach ($row in $checks.rows) {
                $title = [Windows.Forms.Label]::new()
                $title.Text = $row.name
                $title.Font = [Drawing.Font]::new('Segoe UI Semibold', 11)
                $title.SetBounds(22, $y, 465, 24)
                $dialog.Controls.Add($title)
                $outcome = [Windows.Forms.Label]::new()
                $outcome.Text = $row.result
                $outcome.SetBounds(22, ($y + 24), 465, 41)
                $dialog.Controls.Add($outcome)
                $button = Add-SetupButton $dialog $row.label 500 ($y + 6) 177
                $button.Tag = $row.action
                $button.AccessibleName = "$($row.name) - $($row.label)"
                $button.Enabled = $row.action -ne 'local_routes' -or $checks.access
                if ($button.Enabled -and $row.issue -and -not $firstPending) { $firstPending = $button }
                $button.Add_Click({ $dialog.Tag = $this.Tag; $dialog.Close() })
                $y += 68
            }
            $later = Add-SetupButton $dialog 'Back to Control Panel' 22 $y 239
            $later.DialogResult = 'Cancel'
            $dialog.CancelButton = $later
            if ($firstPending) { $dialog.ActiveControl = $firstPending }
            [void]$dialog.ShowDialog($form)
            $selected = $dialog.Tag
        } finally { $dialog.Dispose() }
        if (-not $selected) { return }
        switch ($selected) {
            'guide' { Open-Guide 'windows-setup' }
            'tunnel' { Show-ConnectorSetup }
            'access' { Show-BoothSettings }
            'audio' { Show-AudioSetup }
            'recordings' {
                try { Open-RecordingDirectory (Get-RecordingDirectory $site (Read-JsonFile $PrivateSettings)) }
                catch { [void][Windows.Forms.MessageBox]::Show($_.Exception.Message) }
            }
            'local_routes' { Invoke-Controller 'local_routes'; return }
            default { return }
        }
    }
}

function Show-BoothSettings {
    if ($ui.status.phase -notin @('stopped', 'complete')) {
        [void][Windows.Forms.MessageBox]::Show('Stop Harmoni before changing the booth access settings.')
        return
    }
    $capture = [Threading.Mutex]::new($false, "$MutexName-Capture")
    try {
        try { $ownsCapture = $capture.WaitOne(0) }
        catch [Threading.AbandonedMutexException] { $ownsCapture = $true }
        if (-not $ownsCapture) {
            [void][Windows.Forms.MessageBox]::Show('Close the running host or audio test before changing booth access.')
            return
        }
        try { Show-BoothSettingsDialog }
        finally { $capture.ReleaseMutex() }
    } finally { $capture.Dispose() }
}

function Show-BoothSettingsDialog {
    $prefs = Read-JsonFile $PrivateSettings
    try { $audience = Read-BoothAudienceAccess $prefs }
    catch { [void][Windows.Forms.MessageBox]::Show($_.Exception.Message); return }
    $access = @{ replaceUnreadable = $audience.state -eq 'unreadable' }
    $settings = New-BoothDialog 'Set Harmoni access and recordings' 600
    $admin = Add-SetupControl $settings 'TextBox' 'Admin password' 18
    $admin.UseSystemPasswordChar = $true
    $admin.Text = Read-ProfilePrivateValue $prefs.admin_password
    $pass = Add-SetupControl $settings 'TextBox' 'Audience passphrase' 89
    if (-not $access.replaceUnreadable) { $pass.Text = $audience.passphrase }
    $soniox = Add-SetupControl $settings 'TextBox' 'Soniox project key (Japan)' 160
    $soniox.UseSystemPasswordChar = $true
    $soniox.Text = Read-ProfilePrivateValue $prefs.soniox_key
    $verify = Add-SetupButton $settings 'Check key' 22 225 130
    $console = Add-SetupButton $settings 'Soniox Console' 162 225 150
    $console.Add_Click({ Start-Process 'https://console.soniox.com/' })
    $keySummary = [Windows.Forms.Label]::new()
    $keySummary.SetBounds(22, 270, 555, 30)
    $settings.Controls.Add($keySummary)
    $folder = Add-SetupControl $settings 'LinkLabel' 'Open recording folder in File Explorer' 305
    $folder.AutoEllipsis = $true
    $folder.UseMnemonic = $false
    $folder.Text = Get-RecordingDirectory $site $prefs
    $folder.Add_LinkClicked({
        try { Open-RecordingDirectory $folder.Text }
        catch { [void][Windows.Forms.MessageBox]::Show($_.Exception.Message) }
    })
    $browse = Add-SetupButton $settings 'Choose a different folder...' 22 365 245
    $browse.Add_Click({
        $picker = [Windows.Forms.FolderBrowserDialog]::new()
        $picker.SelectedPath = $folder.Text
        try {
            if ($picker.ShowDialog($settings) -eq 'OK') { $folder.Text = $picker.SelectedPath }
        } finally { $picker.Dispose() }
    })
    $status = [Windows.Forms.Label]::new()
    $status.SetBounds(22, 415, 555, 61)
    if ($access.replaceUnreadable) {
        $status.Text = 'This Windows profile cannot open the old audience passphrase. Enter a replacement.'
    } else { $status.Text = 'Saving checks that the recording folder is writable.' }
    $settings.Controls.Add($status)
    $keyTest = @{ process = $null; result = $null; revision = 0; checking = -1; verifiedAt = $null }
    if ($soniox.Text -and $prefs.soniox_region -eq $site.soniox_region) { $keyTest.verifiedAt = $prefs.soniox_verified_at }
    $keySummary.Text = if ($keyTest.verifiedAt) { 'Real-time access verified for the saved key.' } else { 'Key not yet verified.' }
    $soniox.Add_TextChanged({
        $keyTest.revision++
        $keyTest.verifiedAt = $null
        $keySummary.Text = 'Key changed. Check the new key.'
    })
    $keyTimer = [Windows.Forms.Timer]::new()
    $keyTimer.Interval = 150
    $keyTimer.Add_Tick({
        if ($keyTest.result -and $keyTest.result.IsCompleted) {
            try {
                $keystatus = $keyTest.result.GetAwaiter().GetResult()
                if ($keyTest.checking -eq $keyTest.revision) {
                    $reply = if ($keystatus) { $keystatus | ConvertFrom-Json }
                    $keySummary.Text = if ($reply.state) { $reply.state } else { 'Verification did not return a result.' }
                    if ($reply.verified -eq $true) { $keyTest.verifiedAt = [DateTime]::UtcNow.ToString('o') }
                }
            } catch {
                if ($keyTest.checking -eq $keyTest.revision) { $keySummary.Text = 'Could not check the key. Please try again.' }
            } finally {
                $keyTest.process.Dispose()
                $keyTest.process = $null
                $keyTest.result = $null
                $verify.Enabled = $true
            }
        }
    })
    $verify.Add_Click({
        if (-not $soniox.Text) { $keySummary.Text = 'Enter a Soniox project key.'; return }
        $explain = 'Check key opens a short Soniox test using synthetic silence. It can use a small amount of project quota. Continue?'
        if ([Windows.Forms.MessageBox]::Show($settings, $explain, 'Check key', 'OKCancel') -ne 'OK') { return }
        $verify.Enabled = $false
        $keyTest.checking = $keyTest.revision
        $keyTest.verifiedAt = $null
        $keySummary.Text = 'Checking real-time access...'
        try {
            $keyTest.process = Start-AudioHelper 'check-key' @{ key = $soniox.Text; region = $site.soniox_region }
            $keyTest.result = $keyTest.process.StandardOutput.ReadLineAsync()
        } catch {
            $keySummary.Text = 'Could not start the key check. Please try again.'
            if ($keyTest.process) { $keyTest.process.Dispose(); $keyTest.process = $null }
            $verify.Enabled = $true
        }
    })
    $save = Add-SetupButton $settings 'Save booth settings' 22 488 205
    $save.Add_Click({
        $audienceConfirmed = $false
        try {
            if ($keyTest.result) { $status.Text = 'Wait for the key check to finish, then save.'; return }
            if (-not $admin.Text -or -not $soniox.Text) { throw 'Enter the Admin password and Soniox project key.' }
            $pass.Text = $pass.Text.Trim()
            if (-not $pass.Text -or $pass.Text.Length -gt 128) { throw 'Enter an audience passphrase of up to 128 characters.' }
            $recordings = [IO.Path]::GetFullPath($folder.Text)
            Assert-RecordingDirectory $recordings
            $signing = $prefs.signing_secret
            if (-not (Read-ProfilePrivateValue $signing)) {
                $raw = [Guid]::NewGuid().ToString('N') + [Guid]::NewGuid().ToString('N')
                $signing = ConvertTo-SecureString $raw -AsPlainText -Force | ConvertFrom-SecureString
            }
            $invitationKey = $prefs.invitation_key
            if (-not (Read-ProfilePrivateValue $invitationKey)) {
                $invitationKey = if (-not $env:HARMONI_INVITATION_KEYS) { New-PrivateInvitationKey }
            }
            $updated = @{
                admin_password = ConvertTo-SecureString $admin.Text -AsPlainText -Force | ConvertFrom-SecureString
                soniox_key = ConvertTo-SecureString $soniox.Text -AsPlainText -Force | ConvertFrom-SecureString
                signing_secret = $signing
                invitation_key = $invitationKey
                soniox_region = $site.soniox_region
                soniox_verified_at = $keyTest.verifiedAt
                recordings_directory = $recordings
                recording_checked_at = [DateTime]::UtcNow.ToString('o')
                audio_device = $prefs.audio_device
                audio_test = $prefs.audio_test
            }
            $action = 'set-passphrase'
            if ($access.replaceUnreadable) {
                $message = 'Replace the saved audience passphrase? Readers will need the new passphrase to reconnect.'
                if ([Windows.Forms.MessageBox]::Show($settings, $message, 'Replace audience passphrase', 'YesNo') -ne 'Yes') { return }
                $action = 'replace-unreadable-passphrase'
            }
            $saved = Invoke-BoothAudiencePassphrase $action $pass.Text
            if ($saved.state -ne 'ready') { throw 'Audience access changed. Reopen booth settings and try again.' }
            $audienceConfirmed = $true
            $access.replaceUnreadable = $false
            Write-JsonFile $PrivateSettings $updated
            Remove-Item -LiteralPath (Join-Path $OperatorRoot 'local-check.json') -ErrorAction SilentlyContinue
            $settings.Close()
        }
        catch {
            $status.Text = if ($audienceConfirmed) {
                'Audience passphrase saved. Other booth settings were not saved. Check profile permissions and retry.'
            } else { $_.Exception.Message }
        }
    })
    $keyTimer.Start()
    try { [void]$settings.ShowDialog($form) }
    finally {
        $keyTimer.Dispose()
        if ($keyTest.process) { $keyTest.process.Dispose() }
        $settings.Dispose()
    }
}

function Find-MatchingInputs($Devices, $Target) {
    foreach ($candidate in $Devices) {
        if ($candidate.name -ceq $Target.name -and $candidate.host_api -ceq $Target.host_api -and
            $candidate.channels -eq $Target.channels -and $candidate.sample_rate -eq $Target.sample_rate) {
            $candidate
        }
    }
}

function Get-AudioCheckText($Result) {
    if (-not $Result.checked_at) { return 'Not tested' }
    $when = ([DateTime]$Result.checked_at).ToLocalTime().ToString('dd MMM HH:mm')
    $what = switch ($Result.state) {
        'Listening' { 'Signal detected' }
        'No signal' { 'No signal detected' }
        default { $Result.state }
    }
    return "Last test $when - $what"
}

function Show-AudioSetup {
    if ($ui.status.phase -notin @('stopped', 'complete')) {
        [void][Windows.Forms.MessageBox]::Show('Release the production audio input before testing in the Control Panel.')
        return
    }
    $settings = New-BoothDialog 'Choose the KU audio input' 510
    $deviceSelector = Add-SetupControl $settings 'ComboBox' 'KU audio input' 18
    $deviceSelector.DropDownStyle = 'DropDownList'
    $deviceSelector.MaxDropDownItems = 5
    $deviceSelector.IntegralHeight = $true
    $savedChoice = [Windows.Forms.Label]::new()
    $savedChoice.SetBounds(22, 82, 555, 48)
    $settings.Controls.Add($savedChoice)
    $test = Add-SetupControl $settings 'CheckBox' 'Audio test' 133
    $test.Checked = $false
    $refresh = Add-SetupButton $settings 'Refresh devices' 22 176 170
    $closeList = Add-SetupButton $settings 'Close input list' 203 176 170
    $closeList.Add_Click({ $deviceSelector.DroppedDown = $false; [void]$deviceSelector.Focus() })
    $status = [Windows.Forms.Label]::new()
    $status.SetBounds(22, 230, 555, 48)
    $settings.Controls.Add($status)
    $bar = [Windows.Forms.ProgressBar]::new()
    $bar.SetBounds(22, 282, 555, 22)
    $bar.AccessibleName = 'Audio input level'
    $settings.Controls.Add($bar)
    $lastTest = [Windows.Forms.Label]::new()
    $lastTest.SetBounds(22, 323, 555, 43)
    $settings.Controls.Add($lastTest)
    $save = Add-SetupButton $settings 'Save this audio input' 22 378 225
    $done = Add-SetupButton $settings 'Done' 265 378 147
    $done.DialogResult = 'Cancel'
    $settings.CancelButton = $done
    $prefs = Read-JsonFile $PrivateSettings
    if (-not $prefs) { $prefs = [pscustomobject]@{} }
    $meter = @{ devices = @(); process = $null; line = $null; setting = $false; pending = $false; releasing = $false; result = $null }
    function Stop-Monitor {
        $bar.Value = 0
        $meter.pending = $false
        if ($meter.process -and -not $meter.releasing) {
            try { $meter.process.StandardInput.Close() } catch [IO.IOException] { }
            $meter.releasing = $true
        }
    }
    function Reset-Monitor([switch]$SelectionChanged) {
        Stop-Monitor
        if ($SelectionChanged) { $meter.result = $null }
        $lastTest.Text = Get-AudioCheckText $meter.result
        $index = $deviceSelector.SelectedIndex
        $valid = $index -ge 0 -and @(Find-MatchingInputs $meter.devices $meter.devices[$index]).Count -eq 1
        $save.Enabled = $valid
        $test.Enabled = $valid
        if (-not $valid) {
            $savedChoice.Text = if ($index -ge 0) { 'These inputs are indistinguishable. Choose a different host input before saving.' }
                elseif ($meter.devices.Count) { 'Select an available input.' } else { 'No inputs found. Connect a mixer and refresh devices.' }
            $status.Text = 'Audio test unavailable'
            return
        }
        $saved = @(Find-MatchingInputs @($meter.devices[$index]) $prefs.audio_device).Count -eq 1
        $savedChoice.Text = if ($saved) { 'Saved as the KU input' } else { 'This selection has not been saved.' }
        $meter.pending = $test.Checked
        $status.Text = if ($meter.pending) { 'Opening selected input...' } else { 'Audio test off' }
    }
    function Read-Devices {
        $previous = if ($deviceSelector.SelectedIndex -ge 0) { $meter.devices[$deviceSelector.SelectedIndex] } else { $prefs.audio_device }
        $meter.setting = $true
        try {
            $list = Start-AudioHelper 'list'
            try { $listed = $list.StandardOutput.ReadLine() }
            finally { $list.Dispose() }
            $meter.devices = @(if ($listed) { (ConvertFrom-Json $listed) | ForEach-Object { $_ } })
            $deviceSelector.Items.Clear()
            $selected = -1
            foreach ($device in $meter.devices) {
                $index = $deviceSelector.Items.Add("$($device.name) - $($device.host_api), input $($device.index)")
                if (($previous -and (Find-MatchingInputs @($device) $previous)) -or (-not $previous -and $device.default)) {
                    $selected = $index
                }
            }
            $deviceSelector.SelectedIndex = $selected
        } finally { $meter.setting = $false }
        Reset-Monitor -SelectionChanged
        if ($selected -ge 0 -and $save.Enabled -and (Find-MatchingInputs @($meter.devices[$selected]) $prefs.audio_device)) {
            $meter.result = $prefs.audio_test
            $lastTest.Text = Get-AudioCheckText $meter.result
        }
    }
    $refresh.Add_Click({ Read-Devices })
    $test.Add_CheckedChanged({ Reset-Monitor -SelectionChanged:($test.Checked) })
    $deviceSelector.Add_SelectedIndexChanged({ if (-not $meter.setting) { Reset-Monitor -SelectionChanged } })
    $timer = [Windows.Forms.Timer]::new()
    $timer.Interval = 55
    $timer.Add_Tick({
        if ($meter.process -and $meter.line -and $meter.line.IsCompleted) {
            $data = $meter.line.GetAwaiter().GetResult()
            if ($data -and -not $meter.releasing) {
                $sample = $data | ConvertFrom-Json
                $status.Text = switch ($sample.state) {
                    'Listening' { 'Signal detected' }
                    'No signal' { 'No signal. Speak into the mixer and check the input and channel.' }
                    default { $sample.state }
                }
                $bar.Value = [Math]::Min(100, [int]$sample.level)
                $meter.result = @{ state = $sample.state; checked_at = [DateTime]::UtcNow.ToString('o') }
                $lastTest.Text = Get-AudioCheckText $meter.result
            }
            $meter.line = if ($data) { $meter.process.StandardOutput.ReadLineAsync() }
        }
        if ($meter.process -and $meter.process.HasExited -and -not $meter.line) {
            if (-not $meter.releasing) {
                $bar.Value = 0
                $status.Text = 'Monitor stopped. Turn the test off and on to try again.'
                $meter.result = $null
                $lastTest.Text = Get-AudioCheckText $meter.result
            }
            $meter.process.Dispose()
            $meter.process = $null
            $meter.releasing = $false
        }
        if ($meter.pending -and -not $meter.process) {
            $meter.pending = $false
            $meter.process = Start-AudioHelper 'monitor' ($meter.devices[$deviceSelector.SelectedIndex])
            $meter.line = $meter.process.StandardOutput.ReadLineAsync()
        }
    })
    $save.Add_Click({
        if ($deviceSelector.SelectedIndex -lt 0) { return }
        $device = $meter.devices[$deviceSelector.SelectedIndex]
        if (@(Find-MatchingInputs $meter.devices $device).Count -ne 1) { Reset-Monitor -SelectionChanged; return }
        try {
            $prefs | Add-Member -NotePropertyName audio_device -NotePropertyValue $device -Force
            $prefs | Add-Member -NotePropertyName audio_test -NotePropertyValue $meter.result -Force
            Write-JsonFile $PrivateSettings $prefs
            $savedChoice.Text = 'Saved as the KU input. ' + (Get-AudioCheckText $meter.result)
        } catch { $savedChoice.Text = 'Could not save this input. Check the AV profile permissions and try again.' }
    })
    $capture = [Threading.Mutex]::new($false, "$MutexName-Capture")
    try { $ownsCapture = $capture.WaitOne(0) }
    catch [Threading.AbandonedMutexException] { $ownsCapture = $true }
    if (-not $ownsCapture) {
        $capture.Dispose()
        $timer.Dispose()
        $settings.Dispose()
        [void][Windows.Forms.MessageBox]::Show('Production capture already owns the audio input.')
        return
    }
    try {
        Read-Devices
        $timer.Start()
        [void]$settings.ShowDialog($form)
    } finally {
        $timer.Dispose()
        if ($meter.process) {
            try { $meter.process.StandardInput.Close() } catch [IO.IOException] { }
            if (-not $meter.process.WaitForExit(3000)) { $meter.process.Kill(); $meter.process.WaitForExit() }
            $meter.process.Dispose()
        }
        $capture.ReleaseMutex()
        $capture.Dispose()
        $settings.Dispose()
    }
}

function Show-ConnectorSetup {
    if ($ui.status.phase -notin @('stopped', 'complete')) {
        [void][Windows.Forms.MessageBox]::Show('Stop Harmoni before replacing the tunnel connector token.')
        return
    }
    $dialog = New-BoothDialog 'Connect the GPBB Harmoni tunnel' 367
    $tokens = Add-SetupControl $dialog 'TextBox' 'Cloudflare connector token' 155
    $tokens.UseSystemPasswordChar = $true
    $tokens.Enabled = $false
    $accounts = Add-SetupButton $dialog 'Cloudflare Members' 22 20 180
    $tunnels = Add-SetupButton $dialog 'Cloudflare Tunnels' 215 20 180
    $accounts.Add_Click({ Start-Process 'https://dash.cloudflare.com/?to=/:account/members' })
    $tunnels.Add_Click({ Start-Process 'https://one.dash.cloudflare.com/' })
    $acknowledge = Add-SetupControl $dialog 'CheckBox' 'I have set up the accounts' 75
    $acknowledge.Add_CheckedChanged({ $tokens.Enabled = $acknowledge.Checked })
    $save = Add-SetupButton $dialog 'Save connector token' 22 224 215
    $save.Add_Click({
        if (-not $acknowledge.Checked -or $tokens.Text -notmatch '^[A-Za-z0-9_+/=-]{30,4096}$') {
            [void][Windows.Forms.MessageBox]::Show('Confirm the Cloudflare accounts and enter a valid connector token.')
            return
        }
        $key = [Guid]::NewGuid().ToString('N')
        $security = [IO.Pipes.PipeSecurity]::new()
        $security.SetAccessRuleProtection($true, $false)
        $networkSid = [Security.Principal.SecurityIdentifier]::new('S-1-5-2')
        $security.AddAccessRule([IO.Pipes.PipeAccessRule]::new($networkSid, 'FullControl', 'Deny'))
        $security.AddAccessRule([IO.Pipes.PipeAccessRule]::new($Sid, 'FullControl', 'Allow'))
        $administrators = [Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')
        $security.AddAccessRule([IO.Pipes.PipeAccessRule]::new($administrators, 'Read', 'Allow'))
        $pipe = [IO.Pipes.NamedPipeServerStream]::new("GpbbHarmoniEnroll-$key", 'Out', 1, 'Byte', 'Asynchronous', 4096, 4096, $security)
        try {
            $installer = Join-Path $InstallRoot 'deploy/windows/installer/Install-Harmoni.ps1'
            $current = Current-ProcessIdentity
            $arguments = '-NoProfile -STA -ExecutionPolicy RemoteSigned -File "{0}" -Elevated -InstallAction Enroll -OperatorSid {1} -OperatorPid {2} -Started {3} -EnrollmentPipe {4}' -f
                $installer, $Sid.Value, $PID, $current.started, $key
            $waiting = $pipe.BeginWaitForConnection($null, $null)
            $helper = Start-Process -FilePath $PowerShellPath -Verb RunAs -ArgumentList $arguments -PassThru
            if (-not $waiting.AsyncWaitHandle.WaitOne(15000)) { throw 'Harmoni could not establish the authorized connection. The previous token still applies.' }
            $pipe.EndWaitForConnection($waiting)
            $writer = [IO.StreamWriter]::new($pipe, [Text.UTF8Encoding]::new($false), 1024, $true)
            $writer.WriteLine($tokens.Text)
            $writer.Flush()
            $pipe.Dispose()
            if (-not $helper.WaitForExit(20000) -or $helper.ExitCode -ne 0) { throw 'The connector token could not be saved.' }
            [void][Windows.Forms.MessageBox]::Show('Saved. Validate the three routes during the next host run.')
            $dialog.Close()
        } catch { [void][Windows.Forms.MessageBox]::Show($_.Exception.Message) }
        finally { $pipe.Dispose() }
    })
    try { [void]$dialog.ShowDialog($form) }
    finally { $dialog.Dispose() }
}
