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
    $label = [Windows.Forms.Label]::new()
    $label.Text = $LabelText
    $label.SetBounds(22, $Y, 555, 23)
    $Dialog.Controls.Add($label)
    $control = New-Object ("Windows.Forms." + $Type)
    $control.SetBounds(22, ($Y + 25), 555, 31)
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
    $settings = New-BoothDialog 'Set Harmoni access and recordings' 570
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
    $folder = Add-SetupControl $settings 'LinkLabel' 'Open recording folder in File Explorer' 276
    $folder.Text = Get-RecordingDirectory $site $prefs
    $folder.Add_LinkClicked({
        try { Open-RecordingDirectory $folder.Text }
        catch { [void][Windows.Forms.MessageBox]::Show($_.Exception.Message) }
    })
    $browse = Add-SetupButton $settings 'Choose a different folder...' 22 337 245
    $browse.Add_Click({
        $picker = [Windows.Forms.FolderBrowserDialog]::new()
        $picker.SelectedPath = $folder.Text
        try {
            if ($picker.ShowDialog($settings) -eq 'OK') { $folder.Text = $picker.SelectedPath }
        } finally { $picker.Dispose() }
    })
    $status = [Windows.Forms.Label]::new()
    $status.SetBounds(22, 394, 555, 61)
    if ($access.replaceUnreadable) {
        $status.Text = 'This Windows profile cannot open the old audience passphrase. Enter a replacement.'
    }
    $settings.Controls.Add($status)
    $keyTest = @{ process = $null; result = $null }
    $keyTimer = [Windows.Forms.Timer]::new()
    $keyTimer.Interval = 150
    $keyTimer.Add_Tick({
        if ($keyTest.result -and $keyTest.result.IsCompleted) {
            $keystatus = $keyTest.result.GetAwaiter().GetResult()
            $status.Text = if ($keystatus) { ($keystatus | ConvertFrom-Json).state } else { 'Verification did not return a result.' }
            $keyTest.process.Dispose()
            $keyTest.process = $null
            $keyTest.result = $null
            $verify.Enabled = $true
        }
    })
    $verify.Add_Click({
        if (-not $soniox.Text) { $status.Text = 'Enter a Soniox project key.'; return }
        $explain = 'Check key opens a short Soniox test using synthetic silence. It can use a small amount of project quota. Continue?'
        if ([Windows.Forms.MessageBox]::Show($settings, $explain, 'Check key', 'OKCancel') -ne 'OK') { return }
        $verify.Enabled = $false
        $status.Text = 'Checking real-time access...'
        $keyTest.process = Start-AudioHelper 'check-key' @{ key = $soniox.Text; region = $site.soniox_region }
        $keyTest.result = $keyTest.process.StandardOutput.ReadLineAsync()
    })
    $save = Add-SetupButton $settings 'Save booth settings' 22 459 205
    $save.Add_Click({
        $audienceConfirmed = $false
        try {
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
                recordings_directory = $recordings
                audio_device = $prefs.audio_device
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

function Show-AudioSetup {
    if ($ui.status.phase -notin @('stopped', 'complete')) {
        [void][Windows.Forms.MessageBox]::Show('Release the production audio input before testing in the Control Panel.')
        return
    }
    $settings = New-BoothDialog 'Choose the KU audio input' 430
    $deviceSelector = Add-SetupControl $settings 'ComboBox' 'KU audio input' 25
    $deviceSelector.DropDownStyle = 'DropDownList'
    $deviceSelector.MaxDropDownItems = 5
    $deviceSelector.IntegralHeight = $true
    $test = Add-SetupControl $settings 'CheckBox' 'Audio test' 114
    $test.Text = 'Audio test'
    $refresh = Add-SetupButton $settings 'Refresh devices' 22 174 170
    $closeList = Add-SetupButton $settings 'Close input list' 203 174 170
    $closeList.Add_Click({ $deviceSelector.DroppedDown = $false; [void]$deviceSelector.Focus() })
    $status = [Windows.Forms.Label]::new()
    $status.Text = 'Not tested'
    $status.SetBounds(22, 226, 555, 28)
    $settings.Controls.Add($status)
    $bar = [Windows.Forms.ProgressBar]::new()
    $bar.SetBounds(22, 261, 555, 22)
    $bar.AccessibleName = 'Audio input level'
    $settings.Controls.Add($bar)
    $prefs = Read-JsonFile $PrivateSettings
    $meter = @{ devices = @(); process = $null; line = $null; setting = $false; pending = $false; releasing = $false; tested = $false }
    function Find-SelectedDevice($Target) {
        for ($i = 0; $i -lt $meter.devices.Count; $i++) {
            $device = $meter.devices[$i]
            if ($device.name -ceq $Target.name -and $device.host_api -ceq $Target.host_api -and
                $device.channels -eq $Target.channels -and $device.sample_rate -eq $Target.sample_rate) { return $i }
        }
        return -1
    }
    function Reset-Monitor {
        $bar.Value = 0
        $meter.tested = $false
        $meter.pending = $test.Checked -and $deviceSelector.SelectedIndex -ge 0
        $status.Text = if ($meter.pending) { 'Opening selected input...' } else { 'Not tested' }
        if ($meter.process -and -not $meter.releasing) {
            try { $meter.process.StandardInput.Close() } catch [IO.IOException] { }
            $meter.releasing = $true
        }
    }
    function Read-Devices {
        $previous = if ($deviceSelector.SelectedIndex -ge 0) { $meter.devices[$deviceSelector.SelectedIndex] } else { $prefs.audio_device }
        $meter.setting = $true
        try {
            $list = Start-AudioHelper 'list'
            try { $listed = $list.StandardOutput.ReadLine() }
            finally { $list.Dispose() }
            $meter.devices = if ($listed) { @($listed | ConvertFrom-Json) } else { @() }
            $deviceSelector.Items.Clear()
            foreach ($device in $meter.devices) {
                [void]$deviceSelector.Items.Add("$($device.name) - $($device.host_api), input $($device.index)")
            }
            $selected = Find-SelectedDevice $previous
            if ($selected -lt 0 -and -not $previous) {
                for ($i = 0; $i -lt $meter.devices.Count; $i++) {
                    if ($meter.devices[$i].default) { $selected = $i; break }
                }
            }
            $deviceSelector.SelectedIndex = $selected
            if ($selected -lt 0) {
                $status.Text = if ($meter.devices.Count) { 'Select an available input' } else { 'No inputs found' }
            }
        } finally { $meter.setting = $false }
    }
    $refresh.Add_Click({
        $oldIndex = $deviceSelector.SelectedIndex
        $before = if ($oldIndex -ge 0) { $meter.devices[$oldIndex] }
        Read-Devices
        if ($deviceSelector.SelectedIndex -lt 0 -or ($before -and (Find-SelectedDevice $before) -ne $deviceSelector.SelectedIndex)) {
            Reset-Monitor
        }
        if ($test.Checked -and -not $meter.process -and $deviceSelector.SelectedIndex -ge 0) { $meter.pending = $true }
    })
    $test.Add_CheckedChanged({ Reset-Monitor })
    $deviceSelector.Add_SelectionChangeCommitted({ if (-not $meter.setting) { Reset-Monitor } })
    $timer = [Windows.Forms.Timer]::new()
    $timer.Interval = 55
    $timer.Add_Tick({
        if ($meter.process -and $meter.line -and $meter.line.IsCompleted) {
            $data = $meter.line.GetAwaiter().GetResult()
            if ($data -and -not $meter.releasing) {
                $sample = $data | ConvertFrom-Json
                $status.Text = $sample.state
                $bar.Value = [Math]::Min(100, [int]$sample.level)
                if ($sample.state -in @('Listening', 'No signal')) { $meter.tested = $true }
            }
            $meter.line = if ($data) { $meter.process.StandardOutput.ReadLineAsync() }
        }
        if ($meter.process -and $meter.process.HasExited -and -not $meter.line) {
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
    $save = Add-SetupButton $settings 'Save this audio input' 22 306 225
    $save.Add_Click({
        if (-not $prefs) { $status.Text = 'Save booth access settings first.'; return }
        if ($deviceSelector.SelectedIndex -lt 0) { $status.Text = 'Select an input first.'; return }
        $device = $meter.devices[$deviceSelector.SelectedIndex]
        $matches = @($meter.devices | Where-Object {
            $_.name -ceq $device.name -and $_.host_api -ceq $device.host_api -and
            $_.channels -eq $device.channels -and $_.sample_rate -eq $device.sample_rate
        })
        if ($matches.Count -ne 1) { $status.Text = 'The endpoints are indistinguishable. Choose a different host input.'; return }
        $prefs.audio_device = $device
        Write-JsonFile $PrivateSettings $prefs
        $status.Text = if ($meter.tested) { 'Saved - tested' } else { 'Saved - Not tested' }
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
            while (-not $meter.process.HasExited) {
                [void]$meter.process.WaitForExit(250)
            }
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
    $acknowledge.Text = 'I have set up the accounts'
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
