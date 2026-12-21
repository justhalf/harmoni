# The panel and its dialogs share logical layout coordinates at 96 DPI.
$script:boothDisplayFile = Join-Path $PSScriptRoot 'DisplayForm.cs'
function New-BoothSize([int]$Width, [int]$Height) {
    return [Drawing.Size]::new(($Width * $boothScale), ($Height * $boothScale))
}

function Set-BoothBounds($Control, [int]$X, [int]$Y, [int]$Width, [int]$Height) {
    $Control.SetBounds(($X * $boothScale), ($Y * $boothScale), ($Width * $boothScale), ($Height * $boothScale))
}

function New-BoothDialog([string]$Title, [int]$Height = 580) {
    $dialog = [Harmoni.DisplayForm]::new($boothScale)
    $dialog.Text = $Title
    $dialog.AutoScaleMode = 'None'
    $dialog.ClientSize = New-BoothSize 609 ($Height - 39)
    $dialog.StartPosition = 'CenterParent'
    $dialog.Font = $dialog.Typeface('Segoe UI', 11)
    $dialog.AutoScroll = $true
    if (Test-Path -LiteralPath $iconPath) { $dialog.Icon = [Drawing.Icon]::new($iconPath) }
    return $dialog
}

function Add-SetupControl($Dialog, [string]$Type, [string]$LabelText, [int]$Y, [double]$InputPoints = 11, [int]$LabelWidth = 555) {
    $control = New-Object ("Windows.Forms." + $Type)
    if ($Type -eq 'CheckBox') {
        $control.Text = $LabelText
        Set-BoothBounds $control 22 $Y 555 31
    } else {
        $label = [Windows.Forms.Label]::new()
        $label.Text = $LabelText
        Set-BoothBounds $label 22 $Y $LabelWidth 23
        $Dialog.Controls.Add($label)
        # TextBox and ComboBox create native fonts from GDI+, which may still
        # use 96 DPI in PowerShell. Pass the scaled pixel height explicitly.
        $control.Font = $Dialog.InputFont($InputPoints)
        if ($Type -eq 'TextBox') { $control.AutoSize = $false }
        Set-BoothBounds $control 22 ($Y + 25) 555 31
    }
    $control.AccessibleName = $LabelText
    $Dialog.Controls.Add($control)
    return $control
}

function Add-DisabledButtonStyle($Button) {
    # WinForms still paints the primary fill behind disabled text. Keep the
    # enabled appearance intact and let Windows handle high contrast.
    $Button.Add_Paint({
        param($Sender, $Event)
        if ($Sender.Enabled -or -not $Sender.Parent -or [Windows.Forms.SystemInformation]::HighContrast) { return }
        $dark = $Sender.Parent.BackColor.GetBrightness() -lt 0.5
        $fill, $ink = if ($dark) { '#34393F', '#C0C5CB' } else { '#BCBEC0', '#494D52' }
        $Event.Graphics.Clear([Drawing.ColorTranslator]::FromHtml($fill))
        [Windows.Forms.TextRenderer]::DrawText($Event.Graphics, $Sender.Text, $Sender.Font,
            $Sender.ClientRectangle, [Drawing.ColorTranslator]::FromHtml($ink),
            [Windows.Forms.TextFormatFlags]'HorizontalCenter, VerticalCenter, WordBreak')
    })
}

function Add-SetupButton($Dialog, [string]$Text, [int]$X, [int]$Y, [int]$Width) {
    $button = [Windows.Forms.Button]::new()
    $button.Text = $Text
    Set-BoothBounds $button $X $Y $Width 37
    Add-DisabledButtonStyle $button
    $Dialog.Controls.Add($button)
    return $button
}

# Use both a distinct shape and a name so the meaning survives high contrast
# mode, reduced color vision and a screen reader's description of the label.
function Get-BoothCheck([ValidateSet('passed','pending','checking','failed')][string]$State, [switch]$Dark) {
    $name, $glyph, $lightColor, $darkColor = switch ($State) {
        'passed'   { 'Passed',   0x2713, '#116438', '#70E3A0' }
        'pending'  { 'Pending',  0x25CB, '#825100', '#FFD173' }
        'checking' { 'Checking', 0x2026, '#145C9B', '#81C7FF' }
        'failed'   { 'Failed',   0x2717, '#AB2430', '#FF959E' }
    }
    $color = if ([Windows.Forms.SystemInformation]::HighContrast) { [Drawing.SystemColors]::WindowText }
        elseif ($Dark) { [Drawing.ColorTranslator]::FromHtml($darkColor) }
        else { [Drawing.ColorTranslator]::FromHtml($lightColor) }
    return @{ name = $name; symbol = [string][char]$glyph; color = $color }
}

function Set-BoothCheck($Label, [string]$State, [string]$Text, [switch]$Dark, [switch]$MarkOnly) {
    $check = Get-BoothCheck $State -Dark:$Dark
    if ($Label -is [Windows.Forms.Label]) { $Label.UseMnemonic = $false }
    $Label.ForeColor = $check.color
    $Label.AccessibleName = "$($check.name). $Text"
    $Label.Text = if ($MarkOnly) { $check.symbol } else { "$($check.symbol) $Text" }
}

function Get-AudioCheckState($Result) {
    if (-not $Result.state) { return 'pending' }
    if ($Result.state -eq 'Listening') { return 'passed' }
    return 'failed'
}

# Only Japan is configured on first use. A pasted address selects a trusted
# region ID. Neither the credential check nor the host accepts arbitrary URLs.
$script:sonioxRegions = [ordered]@{ jp = 'Japan'; eu = 'European Union'; us = 'United States'; 'in' = 'India' }

function Get-SonioxDomain([string]$Region) {
    if ($Region -cnotin $sonioxRegions.Keys) { throw 'Select a supported Soniox region.' }
    if ($Region -eq 'us') { return 'soniox.com' }
    return "$Region.soniox.com"
}

function Find-SonioxRegion([string]$Address) {
    $value = $Address.Trim()
    foreach ($code in $sonioxRegions.Keys) {
        $domain = Get-SonioxDomain $code
        $api = "api.$domain"
        $stream = "stt-rt.$domain"
        if ($value -in @($api, "https://$api", "https://$api/", "https://$api/v1", "https://$api/v1/",
                $stream, "wss://$stream", "wss://$stream/", "wss://$stream/transcribe-websocket")) {
            return $code
        }
    }
}

function Show-SonioxRegionSetup($Owner) {
    $dialog = New-BoothDialog 'Set up a Soniox region' 343
    try {
        $intro = [Windows.Forms.Label]::new()
        Set-BoothBounds $intro 22 17 555 47
        $intro.Text = 'Choose the API server for your Soniox project or paste its regional API or real-time transcription URL.'
        $dialog.Controls.Add($intro)
        $address = Add-SetupControl $dialog 'ComboBox' 'Soniox API server URL' 78
        $address.DropDownStyle = 'DropDown'
        foreach ($code in $sonioxRegions.Keys) {
            [void]$address.Items.Add("https://api.$(Get-SonioxDomain $code)/v1")
        }
        $result = [Windows.Forms.Label]::new()
        Set-BoothBounds $result 22 146 555 68
        $dialog.Controls.Add($result)
        $use = Add-SetupButton $dialog 'Use region' 22 234 136
        $cancel = Add-SetupButton $dialog 'Cancel' 170 234 116
        $guide = Add-SetupButton $dialog 'Soniox regions guide' 354 234 223
        $guide.Add_Click({ Start-Process 'https://docs.soniox.com/data-residency' })
        $refresh = {
            $code = Find-SonioxRegion $address.Text
            $use.Enabled = [bool]$code
            if ($code) {
                Set-BoothCheck $result passed "$($sonioxRegions[$code]) server recognized. Use a project key from this region."
            } elseif ($address.Text.Trim()) {
                Set-BoothCheck $result failed 'Unknown server. Choose an official Soniox address from the list.'
            } else { Set-BoothCheck $result pending 'Choose an address to see its region. The key stays private during setup.' }
        }
        $address.Add_TextChanged($refresh)
        & $refresh
        $use.DialogResult = 'OK'
        $cancel.DialogResult = 'Cancel'
        $dialog.AcceptButton = $use
        $dialog.CancelButton = $cancel
        if ($dialog.ShowDialog($Owner) -eq 'OK') { return Find-SonioxRegion $address.Text }
    } finally { $dialog.Dispose() }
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
    $region = $prefs.soniox_region
    $regionValid = $region -cin $sonioxRegions.Keys
    $key = $access -and $regionValid -and [bool]$prefs.soniox_verified_at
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
        @{ name = 'Access and Soniox key'; action = 'access'; label = 'Set access'; issue = -not $key
           result = if (-not $access) { 'Save access for this Windows profile' }
                    elseif (-not $regionValid) { 'Choose a valid Soniox region' }
                    elseif ($key) { "Access saved. $($sonioxRegions[$region]) key verified." } else { 'Access saved. Check key.' } }
        @{ name = 'Recording folder'; issue = -not $folder; action = 'recordings'
           label = if ($folder) { 'Change folder' } else { 'Choose folder' }
           result = if ($folder) { 'Write check passed when saved' } else { 'Choose and test the recording folder' } }
        @{ name = 'KU audio input'; action = 'audio'; label = 'Choose input'; issue = -not $signal
           result = if (-not $audio) { 'Select a mixer input' } elseif ($signal) { 'Saved. Signal detected at last test.' }
                    elseif ($prefs.audio_test.state) { "Saved. Last test - $($prefs.audio_test.state)" } else { 'Saved. Not tested.' } }
        @{ name = 'Viewer, Admin and Verifier'; action = 'local_routes'; label = 'Test locally'; issue = -not $local
           result = if ($local) { 'All three sites passed the local check' }
                    elseif ($lastCheck.failed_at) { 'Local check failed. Test again.' } else { 'Local checks pending' } }
    )
    foreach ($row in $rows) {
        $row.check = if ($row.action -eq 'audio' -and $audio) { Get-AudioCheckState $prefs.audio_test }
            elseif ($row.action -eq 'local_routes' -and $lastCheck.failed_at) { 'failed' }
            elseif ($row.issue) { 'pending' } else { 'passed' }
    }
    return @{
        access = $access; key = $key; tunnel = $tunnel; input = $audio; signal = $signal; local = $local
        canStart = $access -and $regionValid
        complete = $access -and $folder -and $key -and $signal -and $local -and $tunnel
        rows = $rows
    }
}

function Show-BoothSetup {
    while ($ui.status.phase -in @('stopped', 'complete')) {
        $checks = Get-BoothSetup
        $dialog = New-BoothDialog 'Booth setup - Hosting stopped' 625
        try {
            $dialog.ClientSize = New-BoothSize 710 565
            $intro = [Windows.Forms.Label]::new()
            Set-BoothBounds $intro 22 16 650 60
            $intro.Text = if ($checks.complete) { 'Booth checks complete. When hosting, check the public routes and run a private rehearsal.' }
                else { 'Finish the checks below before Sunday. Save access first to test the three sites locally without opening the public tunnel.' }
            $dialog.Controls.Add($intro)
            $y = 80
            $firstPending = $null
            foreach ($row in $checks.rows) {
                $mark = [Windows.Forms.Label]::new()
                $mark.Font = $dialog.Typeface('Segoe UI Symbol', 13)
                Set-BoothCheck $mark $row.check $row.name -MarkOnly
                Set-BoothBounds $mark 20 ($y - 2) 29 28
                $dialog.Controls.Add($mark)
                $title = [Windows.Forms.Label]::new()
                $title.Text = $row.name
                $title.Font = $dialog.Typeface('Segoe UI Semibold', 11)
                Set-BoothBounds $title 51 $y 440 24
                $dialog.Controls.Add($title)
                $outcome = [Windows.Forms.Label]::new()
                $outcome.Text = $row.result
                $outcome.ForeColor = $mark.ForeColor
                Set-BoothBounds $outcome 51 ($y + 24) 440 41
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
            'recordings' { Show-BoothSettings -RecordingFolder }
            'local_routes' { Invoke-Controller 'local_routes'; return }
            default { return }
        }
    }
}

function Show-BoothSettings([switch]$RecordingFolder, [switch]$Audience) {
    if ($ui.status.phase -notin @('stopped', 'complete')) {
        [void][Windows.Forms.MessageBox]::Show('Stop Harmoni before changing booth settings.')
        return
    }
    $capture = [Threading.Mutex]::new($false, "$MutexName-Capture")
    try {
        try { $ownsCapture = $capture.WaitOne(0) }
        catch [Threading.AbandonedMutexException] { $ownsCapture = $true }
        if (-not $ownsCapture) {
            [void][Windows.Forms.MessageBox]::Show('Close the running host or audio test before changing booth settings.')
            return
        }
        try {
            if ($RecordingFolder) { Show-RecordingFolderDialog }
            elseif ($Audience) { Show-AudiencePassphraseDialog }
            else { Show-BoothSettingsDialog }
        }
        catch { [void][Windows.Forms.MessageBox]::Show($form, $_.Exception.Message, 'Booth settings') }
        finally { $capture.ReleaseMutex() }
    } finally { $capture.Dispose() }
}

# Each dialog updates only its own fields.
function Save-BoothRecordingFolder([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path)) { throw 'Choose a recording folder.' }
    $recordings = Get-RecordingDirectory $site @{ recordings_directory = $Path.Trim() }
    Assert-RecordingDirectory $recordings
    $prefs = Read-JsonFile $PrivateSettings
    if (-not $prefs) { $prefs = [pscustomobject]@{} }
    $prefs | Add-Member -NotePropertyMembers @{
        recordings_directory = $recordings
        recording_checked_at = [DateTime]::UtcNow.ToString('o')
    } -Force
    Write-JsonFile $PrivateSettings $prefs
}

function Show-RecordingFolderDialog {
    $settings = New-BoothDialog 'Recording folder' 290
    $folder = Add-SetupControl $settings 'TextBox' 'Recording folder' 18
    $browse = Add-SetupButton $settings 'Browse...' 22 83 144
    $open = Add-SetupButton $settings 'Open folder' 178 83 155
    $status = [Windows.Forms.Label]::new()
    Set-BoothBounds $status 22 128 555 51
    $settings.Controls.Add($status)
    $prefs = Read-JsonFile $PrivateSettings
    Set-BoothCheck $status pending 'Save to create the folder if needed and test write access.'
    try {
        $folder.Text = Get-RecordingDirectory $site $prefs
        if ($prefs.recording_checked_at) { Set-BoothCheck $status passed 'Write access passed when this folder was saved.' }
    } catch { Set-BoothCheck $status failed 'The saved folder path is invalid. Choose a new recording folder.' }
    $folder.Add_TextChanged({ Set-BoothCheck $status pending 'Save to test write access to this folder.' })
    $browse.Add_Click({
        $picker = [Windows.Forms.FolderBrowserDialog]::new()
        try {
            $picker.SelectedPath = $folder.Text
            if ($picker.ShowDialog($settings) -eq 'OK') { $folder.Text = $picker.SelectedPath }
        } finally { $picker.Dispose() }
    })
    $open.Add_Click({
        try { Open-RecordingDirectory $folder.Text.Trim() }
        catch { Set-BoothCheck $status failed $_.Exception.Message }
    })
    $save = Add-SetupButton $settings 'Save folder' 22 185 175
    $save.Add_Click({
        try {
            Set-BoothCheck $status checking 'Testing write access and saving the folder...'
            $status.Refresh()
            Save-BoothRecordingFolder $folder.Text
            $settings.Close()
        } catch { Set-BoothCheck $status failed $_.Exception.Message }
    })
    $cancel = Add-SetupButton $settings 'Cancel' 212 185 125
    $cancel.DialogResult = 'Cancel'
    $settings.CancelButton = $cancel
    try { [void]$settings.ShowDialog($form) }
    finally { $settings.Dispose() }
}

# Audience access belongs to the service database. Only open it here on an
# explicit maintenance request, never while setting up Soniox or recordings.
function Show-AudiencePassphraseDialog {
    $audience = Invoke-BoothAudiencePassphrase 'get-passphrase'
    $replaceUnreadable = $audience.state -eq 'unreadable'
    $settings = New-BoothDialog 'Audience passphrase' 263
    $pass = Add-SetupControl $settings 'TextBox' 'Audience passphrase' 18
    if ($audience.state -eq 'ready') { $pass.Text = $audience.passphrase }
    $status = [Windows.Forms.Label]::new()
    Set-BoothBounds $status 22 83 555 65
    if ($replaceUnreadable) { Set-BoothCheck $status failed 'This Windows profile cannot open the saved passphrase. Enter a replacement.' }
    elseif ($audience.state -ne 'ready') { Set-BoothCheck $status failed 'Audience access changed. Reopen Audience passphrase and try again.' }
    else { Set-BoothCheck $status passed 'Audience access is saved. Changing the passphrase signs readers out.' }
    $pass.Add_TextChanged({ Set-BoothCheck $status pending 'Changing the passphrase signs readers out. Share the new passphrase with them.' })
    $settings.Controls.Add($status)
    $save = Add-SetupButton $settings 'Save passphrase' 22 156 193
    $save.Enabled = $replaceUnreadable -or $audience.state -eq 'ready'
    $pass.Enabled = $save.Enabled
    $save.Add_Click({
        try {
            $value = $pass.Text.Trim()
            if (-not $value -or $value.Length -gt 128) { throw 'Enter an audience passphrase of up to 128 characters.' }
            $action = 'set-passphrase'
            if ($replaceUnreadable) {
                $message = 'Replace the saved audience passphrase? Readers will need the new passphrase to reconnect.'
                if ([Windows.Forms.MessageBox]::Show($settings, $message, 'Replace audience passphrase', 'YesNo') -ne 'Yes') { return }
                $action = 'replace-unreadable-passphrase'
            }
            Set-BoothCheck $status checking 'Saving the audience passphrase...'
            $status.Refresh()
            $saved = Invoke-BoothAudiencePassphrase $action $value
            if ($saved.state -ne 'ready') { throw 'Audience access changed. Reopen Audience passphrase and try again.' }
            $settings.Close()
        } catch { Set-BoothCheck $status failed $_.Exception.Message }
    })
    $cancel = Add-SetupButton $settings 'Cancel' 228 156 125
    $cancel.DialogResult = 'Cancel'
    $settings.CancelButton = $cancel
    try { [void]$settings.ShowDialog($form) }
    finally { $settings.Dispose() }
}

function Save-BoothAccess([string]$AdminPassword, [string]$SonioxKey, $VerifiedAt, [string]$Region = $site.soniox_region, [string[]]$Regions) {
    $prefs = Read-JsonFile $PrivateSettings
    if (-not $prefs) { $prefs = [pscustomobject]@{} }
    $savedPassword = Read-ProfilePrivateValue $prefs.admin_password
    if (-not $AdminPassword) { $AdminPassword = $savedPassword }
    if ([string]::IsNullOrWhiteSpace($AdminPassword) -or [string]::IsNullOrWhiteSpace($SonioxKey)) {
        throw 'Enter the Admin Dashboard password and Soniox project key.'
    }
    if ($Region -cnotin $sonioxRegions.Keys) { throw 'Select a supported Soniox region.' }
    $configured = @('jp', $Region) + @($prefs.soniox_regions) + @($Regions)
    $updates = @{
        soniox_region = $Region; soniox_verified_at = $VerifiedAt
        soniox_regions = @($sonioxRegions.Keys | Where-Object { $_ -cin $configured })
    }
    if ($AdminPassword -cne $savedPassword) {
        $updates.admin_password = ConvertTo-SecureString $AdminPassword -AsPlainText -Force | ConvertFrom-SecureString
    }
    if ($SonioxKey -cne (Read-ProfilePrivateValue $prefs.soniox_key)) {
        $updates.soniox_key = ConvertTo-SecureString $SonioxKey -AsPlainText -Force | ConvertFrom-SecureString
    }
    if (-not (Read-ProfilePrivateValue $prefs.signing_secret)) {
        $raw = [Guid]::NewGuid().ToString('N') + [Guid]::NewGuid().ToString('N')
        $updates.signing_secret = ConvertTo-SecureString $raw -AsPlainText -Force | ConvertFrom-SecureString
    }
    if (-not $env:HARMONI_INVITATION_KEYS -and -not (Read-ProfilePrivateValue $prefs.invitation_key)) {
        $updates.invitation_key = New-PrivateInvitationKey
    }
    $prefs | Add-Member -NotePropertyMembers $updates -Force
    Write-JsonFile $PrivateSettings $prefs
    Remove-Item -LiteralPath (Join-Path $OperatorRoot 'local-check.json') -ErrorAction SilentlyContinue
    if ($ui) { $ui.routeVerdict = $null }
}

function Stop-BoothKeyCheck($KeyTest, [switch]$Cancel) {
    if ($KeyTest.process) {
        # This is the short-lived check-key child we started, never the host.
        if ($Cancel) {
            try { if (-not $KeyTest.process.HasExited) { $KeyTest.process.Kill() } }
            catch [InvalidOperationException] { }
            catch [ComponentModel.Win32Exception] { }
        }
        $KeyTest.process.Dispose()
    }
    $KeyTest.process = $null
    $KeyTest.result = $null
    $KeyTest.clock = $null
}

function Update-BoothKeyCheck($KeyTest, $Label) {
    if (-not $KeyTest.result) { return }
    if ($KeyTest.checking -ne $KeyTest.revision) {
        Stop-BoothKeyCheck $KeyTest -Cancel
        return
    }
    if (-not $KeyTest.result.IsCompleted) {
        # The worker allows 12 seconds for Soniox. Bound startup and a stalled
        # output pipe as well so the operator can retry without closing setup.
        if ($KeyTest.clock.ElapsedMilliseconds -lt 20000) { return }
        Stop-BoothKeyCheck $KeyTest -Cancel
        Set-BoothCheck $Label failed 'The key check timed out. Check your connection and retry.'
        return
    }
    try {
        $line = $KeyTest.result.GetAwaiter().GetResult()
        $reply = if ($line) { ConvertFrom-Json -InputObject $line -ErrorAction Stop }
        if ($reply.verified -is [bool] -and $reply.verified -and $reply.region -ceq $KeyTest.region) {
            $KeyTest.verifiedAt = [DateTime]::UtcNow.ToString('o')
            Set-BoothCheck $Label passed 'Real-time access verified. Save access to keep this result.'
        } else {
            $reason = if ($reply.state -and -not $reply.verified) { $reply.state } else { 'No matching verification result. Please retry.' }
            Set-BoothCheck $Label failed $reason
        }
    } catch { Set-BoothCheck $Label failed 'Could not check the key. Please try again.' }
    finally { Stop-BoothKeyCheck $KeyTest }
}

function Set-BoothSecretMask($Field, [bool]$Masked) {
    if ($Field.UseSystemPasswordChar -eq $Masked) { return }
    $start, $length = $Field.SelectionStart, $Field.SelectionLength
    $Field.UseSystemPasswordChar = $Masked
    $Field.Select($start, $length)
}

function Show-BoothSettingsDialog {
    $prefs = Read-JsonFile $PrivateSettings
    $settings = New-BoothDialog 'Set Harmoni access' 448
    $admin = Add-SetupControl $settings 'TextBox' 'Set Admin Dashboard Password' 25 -LabelWidth 240
    Set-BoothBounds $admin 22 50 506 31
    $admin.UseSystemPasswordChar = $true
    # Keep the saved password out of the editable field on a shared booth PC.
    $hasPassword = [bool](Read-ProfilePrivateValue $prefs.admin_password)
    $adminHelp = 'Sign in to the Admin Dashboard to start and end sessions.'
    $admin.AccessibleDescription = $adminHelp
    if ($hasPassword) {
        $savedHint = [Windows.Forms.Label]::new()
        $savedHint.Text = 'Leave blank to keep the saved password.'
        Set-BoothBounds $savedHint 22 83 322 24
        $settings.Controls.Add($savedHint)
        $admin.AccessibleDescription += ' ' + $savedHint.Text
    }
    $eye = [Windows.Forms.Button]::new()
    $eye.Cursor = [Windows.Forms.Cursors]::Hand
    Set-BoothBounds $eye 534 50 43 31
    $settings.Controls.Add($eye)
    $tip = [Windows.Forms.ToolTip]::new()
    $setMask = {
        param([bool]$Masked)
        Set-BoothSecretMask $admin $Masked
        $eye.AccessibleName = if ($Masked) { 'Show password' } else { 'Hide password' }
        $tip.SetToolTip($eye, $eye.AccessibleName)
        $eye.Invalidate()
    }
    $eye.Add_Paint({
        param($sender, $e)
        # Draw at the actual button size so the eye also scales between monitors.
        $g = $e.Graphics
        $state = $g.Save()
        $pen = [Drawing.Pen]::new($sender.ForeColor, 1.8)
        try {
            $g.SmoothingMode = 'AntiAlias'
            $g.TranslateTransform($sender.Width / 2, $sender.Height / 2)
            $scale = $sender.Height / 31
            $g.ScaleTransform($scale, $scale)
            $pen.StartCap = $pen.EndCap = 'Round'
            $g.DrawBezier($pen, -11, 0, -5, -10, 5, -10, 11, 0)
            $g.DrawBezier($pen, -11, 0, -5, 10, 5, 10, 11, 0)
            $g.DrawEllipse($pen, -3, -3, 6, 6)
            if (-not $admin.UseSystemPasswordChar) { $g.DrawLine($pen, -10, -10, 10, 10) }
        } finally { $pen.Dispose(); $g.Restore($state) }
    })
    $eye.Add_Click({ & $setMask (-not $admin.UseSystemPasswordChar) })
    $settings.Add_Deactivate({ & $setMask $true })
    & $setMask $true

    # Reserve space beside the icon so help never covers or moves a field.
    $info = [Windows.Forms.Button]::new()
    $info.Text = [string][char]0x24D8
    $info.Font = $settings.Typeface('Segoe UI Symbol', 14)
    $info.FlatStyle = 'Flat'
    $info.FlatAppearance.BorderSize = 0
    $info.ForeColor = [Drawing.SystemColors]::HotTrack
    $info.Cursor = [Windows.Forms.Cursors]::Hand
    $info.AccessibleName = 'How the Admin Dashboard password is used'
    $info.AccessibleDescription = $adminHelp
    Set-BoothBounds $info 265 16 32 33
    $settings.Controls.Add($info)
    $hint = [Windows.Forms.Label]::new()
    $hint.Text = $adminHelp
    $hint.AccessibleRole = 'ToolTip'
    $hint.TextAlign = 'MiddleLeft'
    $hint.Visible = $false
    Set-BoothBounds $hint 299 3 278 46
    $settings.Controls.Add($hint)
    $showHint = { $hint.Visible = $true }
    $hideHint = {
        $cursor = [Windows.Forms.Cursor]::Position
        if (-not $info.Focused -and -not $info.ClientRectangle.Contains($info.PointToClient($cursor)) -and
            -not $hint.ClientRectangle.Contains($hint.PointToClient($cursor))) { $hint.Visible = $false }
    }
    $info.Add_MouseEnter($showHint)
    $info.Add_Enter($showHint)
    $info.Add_Click($showHint)
    $info.Add_MouseLeave($hideHint)
    $info.Add_Leave($hideHint)
    $hint.Add_MouseLeave($hideHint)
    $info.Add_PreviewKeyDown({ param($sender, $e) if ($e.KeyCode -eq 'Escape' -and $hint.Visible) { $e.IsInputKey = $true } })
    $info.Add_KeyDown({
        param($sender, $e)
        if ($e.KeyCode -eq 'Escape' -and $hint.Visible) { $hint.Visible = $false; $e.SuppressKeyPress = $true }
    })

    $region = if ($prefs.soniox_region) { $prefs.soniox_region } else { $site.soniox_region }
    $regionValid = $region -cin $sonioxRegions.Keys
    if (-not $regionValid) { $region = 'jp' }
    $keyTest = @{ process = $null; result = $null; clock = $null; revision = 0; checking = -1; verifiedAt = $null; region = $region }
    $soniox = Add-SetupControl $settings 'TextBox' 'Soniox project key' 111 -LabelWidth 240
    $soniox.UseSystemPasswordChar = $true
    if ($regionValid) { $soniox.Text = Read-ProfilePrivateValue $prefs.soniox_key }
    $regionLabel = [Windows.Forms.Label]::new()
    $regionLabel.Text = 'Region'
    Set-BoothBounds $regionLabel 283 109 62 23
    $settings.Controls.Add($regionLabel)
    $arrow = [string][char]0x25BE
    $picker = Add-SetupButton $settings "$($sonioxRegions[$region])   $arrow" 348 94 229
    $picker.AccessibleName = 'Change Soniox region'
    $picker.AccessibleDescription = $sonioxRegions[$region]
    $regionMenu = [Windows.Forms.ContextMenuStrip]::new()
    $picker.ContextMenuStrip = $regionMenu
    $picker.Add_Click({
        $regionMenu.Font = $picker.Font
        $regionMenu.Show($picker, 0, $picker.Height)
    })
    $codes = [Collections.Generic.List[string]]::new()
    foreach ($code in $sonioxRegions.Keys) {
        if ($code -in @('jp', $region) -or $code -cin $prefs.soniox_regions) {
            $codes.Add($code)
            $item = [Windows.Forms.ToolStripMenuItem]::new($sonioxRegions[$code])
            $item.Tag = $code
            $item.Checked = $code -eq $region
            [void]$regionMenu.Items.Add($item)
        }
    }
    [void]$regionMenu.Items.Add('+ Setup region...')
    $verify = Add-SetupButton $settings 'Check key' 22 182 130
    $console = Add-SetupButton $settings 'Soniox Console' 162 182 150
    $console.Add_Click({ Start-Process 'https://console.soniox.com/' })
    $keySummary = [Windows.Forms.Label]::new()
    Set-BoothBounds $keySummary 22 229 555 48
    $settings.Controls.Add($keySummary)
    $status = [Windows.Forms.Label]::new()
    Set-BoothBounds $status 22 281 555 55
    if ($hasPassword -and $soniox.Text) { Set-BoothCheck $status passed 'Access saved for this Windows account.' }
    else { Set-BoothCheck $status pending 'Enter both credentials. Windows protects them for this AV account.' }
    $settings.Controls.Add($status)
    if ($soniox.Text -and $prefs.soniox_region -ceq $region) { $keyTest.verifiedAt = $prefs.soniox_verified_at }
    if (-not $regionValid) { Set-BoothCheck $keySummary failed 'Unknown saved region. Choose a Soniox region and enter its project key.' }
    elseif ($keyTest.verifiedAt) { Set-BoothCheck $keySummary passed 'Real-time access verified for the saved key.' }
    else { Set-BoothCheck $keySummary pending 'Key not yet verified.' }
    $admin.Add_TextChanged({ Set-BoothCheck $status pending 'Save access to keep these changes for this Windows account.' })
    $soniox.Add_TextChanged({
        $keyTest.revision++
        $keyTest.verifiedAt = $null
        Set-BoothCheck $keySummary pending 'Key changed. Check the new key.'
        Set-BoothCheck $status pending 'Save access to keep these changes for this Windows account.'
    })
    # Keep edits while switching back and forth, but never send a key to a
    # different region. Only Save access persists the active project key.
    $drafts = @{}
    $regionMenu.Add_ItemClicked({
        param($sender, $e)
        $chosen = $e.ClickedItem.Tag
        if (-not $chosen) {
            $regionMenu.Close()
            $chosen = Show-SonioxRegionSetup $settings
            if (-not $chosen) { return }
            if (-not $codes.Contains($chosen)) {
                $item = [Windows.Forms.ToolStripMenuItem]::new($sonioxRegions[$chosen])
                $item.Tag = $chosen
                $regionMenu.Items.Insert($codes.Count, $item)
                $codes.Add($chosen)
            }
        }
        if ($keyTest.region -ceq $chosen) { return }
        foreach ($item in $regionMenu.Items) { $item.Checked = $item.Tag -eq $chosen }
        $drafts[$keyTest.region] = $soniox.Text
        $keyTest.region = $chosen
        $keyTest.revision++
        $keyTest.verifiedAt = $null
        $soniox.Text = [string]$drafts[$keyTest.region]
        $name = $sonioxRegions[$keyTest.region]
        $picker.Text = "$name   $arrow"
        $picker.AccessibleDescription = $name
        Set-BoothCheck $keySummary pending "Enter a project key for $name and choose Check key."
        Set-BoothCheck $status pending 'Save access to use this region for rehearsals and live sessions.'
        [void]$soniox.Focus()
    })
    $keyTimer = [Windows.Forms.Timer]::new()
    $keyTimer.Interval = 150
    $keyTimer.Add_Tick({
        if ($keyTest.result) {
            Update-BoothKeyCheck $keyTest $keySummary
            $save.Enabled = $verify.Enabled = -not $keyTest.result
        }
    })
    $verify.Add_Click({
        if ([string]::IsNullOrWhiteSpace($soniox.Text)) { Set-BoothCheck $keySummary failed 'Enter a Soniox project key.'; return }
        $explain = "Check this key in $($sonioxRegions[$keyTest.region]) using synthetic silence? This can use a small amount of Soniox project quota."
        if ([Windows.Forms.MessageBox]::Show($settings, $explain, 'Check key', 'OKCancel') -ne 'OK') { return }
        $save.Enabled = $verify.Enabled = $false
        $keyTest.checking = $keyTest.revision
        $keyTest.verifiedAt = $null
        Set-BoothCheck $keySummary checking 'Checking real-time access...'
        $keySummary.Refresh()
        try {
            $keyTest.clock = [Diagnostics.Stopwatch]::StartNew()
            $keyTest.process = Start-AudioHelper 'check-key' @{ key = $soniox.Text; region = $keyTest.region }
            $keyTest.result = $keyTest.process.StandardOutput.ReadLineAsync()
        } catch {
            Set-BoothCheck $keySummary failed 'Could not start the key check. Please try again.'
            Stop-BoothKeyCheck $keyTest -Cancel
            $save.Enabled = $verify.Enabled = $true
        }
    })
    $save = Add-SetupButton $settings 'Save access' 22 347 163
    $save.Add_Click({
        try {
            & $setMask $true
            if ($keyTest.result) { return }
            Set-BoothCheck $status checking 'Saving access for this Windows account...'
            $status.Refresh()
            Save-BoothAccess $admin.Text $soniox.Text $keyTest.verifiedAt $keyTest.region $codes.ToArray()
            $settings.Close()
        } catch { Set-BoothCheck $status failed $_.Exception.Message }
    })
    $cancel = Add-SetupButton $settings 'Cancel' 198 347 125
    $cancel.DialogResult = 'Cancel'
    $settings.CancelButton = $cancel
    $keyTimer.Start()
    try { [void]$settings.ShowDialog($form) }
    finally {
        $tip.Dispose()
        $regionMenu.Dispose()
        $keyTimer.Dispose()
        Stop-BoothKeyCheck $keyTest -Cancel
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

function Set-LastAudioCheck($Label, $Result) {
    $state = if ($Result.checked_at) { Get-AudioCheckState $Result } else { 'pending' }
    Set-BoothCheck $Label $state (Get-AudioCheckText $Result)
}

function Start-InputProbe([string]$Action, $Device = $null) {
    $process = $null
    try {
        $process = Start-AudioHelper $Action $Device
        return @{
            action = $Action; process = $process; line = $process.StandardOutput.ReadLineAsync()
            clock = [Diagnostics.Stopwatch]::StartNew(); releasing = $false; closed = $false
        }
    } catch {
        if ($process) { $process.Dispose() }
        throw 'Could not start the audio helper. Refresh devices or repair Harmoni.'
    }
}

function Stop-InputProbe($Probe, [switch]$Wait) {
    if (-not $Probe -or $Probe.closed) { return }
    if (-not $Probe.releasing) {
        $Probe.releasing = $true
        $Probe.clock.Restart()
        # EOF asks the reader to finish its current frame before closing PyAudio.
        if ($Probe.action -eq 'monitor') {
            try { $Probe.process.StandardInput.Close() } catch [IO.IOException] { }
        }
    }
    $remaining = [Math]::Max(0, 3000 - [int]$Probe.clock.ElapsedMilliseconds)
    if (-not $Wait -and $remaining -gt 0 -and -not $Probe.process.HasExited) { return }
    try {
        if (-not $Probe.process.WaitForExit($remaining)) {
            # Last resort for a hung driver in this isolated helper process.
            try { $Probe.process.Kill() } catch [InvalidOperationException] { }
            [void]$Probe.process.WaitForExit(1000)
        }
    } finally {
        $Probe.process.Dispose()
        $Probe.closed = $true
    }
}

function Receive-InputProbe($Probe) {
    if ($Probe.releasing) { Stop-InputProbe $Probe; return }
    if (-not $Probe.line.IsCompleted) {
        if ($Probe.clock.ElapsedMilliseconds -gt 12000) {
            throw 'The audio input did not respond. Reconnect the mixer and refresh devices.'
        }
        return
    }
    $line = $Probe.line.GetAwaiter().GetResult()
    if (-not $line) {
        $code = if ($Probe.process.HasExited) { " (exit code $($Probe.process.ExitCode))" } else { '' }
        throw "The audio helper exited$code. Refresh devices and retry. If this continues, repair Harmoni."
    }
    try { $reply = ConvertFrom-Json -InputObject $line -ErrorAction Stop }
    catch { throw 'Invalid audio response. Refresh devices and try again.' }
    if ($Probe.action -eq 'list' -and $line.TrimStart().StartsWith('[')) {
        return @{ devices = @(if ($null -ne $reply) { $reply | ForEach-Object { $_ } }) }
    }
    if ($reply.error) { throw $reply.error }
    if ($Probe.action -eq 'list') { throw 'Could not read the list of audio inputs.' }
    if (-not $reply.state -or $null -eq $reply.level) { throw 'The audio helper returned an invalid level.' }
    $Probe.clock.Restart()
    $Probe.line = $Probe.process.StandardOutput.ReadLineAsync()
    return $reply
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
    Set-BoothBounds $savedChoice 22 82 555 48
    $settings.Controls.Add($savedChoice)
    $test = Add-SetupButton $settings 'Start audio test' 22 132 200
    $refresh = Add-SetupButton $settings 'Refresh devices' 235 132 180
    $hint = [Windows.Forms.Label]::new()
    $hint.Text = 'Speak into the mixer microphone and watch the level. The test stays on this computer and saves no audio.'
    Set-BoothBounds $hint 22 180 555 48
    $settings.Controls.Add($hint)
    $status = [Windows.Forms.Label]::new()
    Set-BoothBounds $status 22 230 555 48
    $settings.Controls.Add($status)
    $bar = [Windows.Forms.ProgressBar]::new()
    Set-BoothBounds $bar 22 282 555 22
    $bar.AccessibleName = 'Audio input level'
    $settings.Controls.Add($bar)
    $lastTest = [Windows.Forms.Label]::new()
    Set-BoothBounds $lastTest 22 323 555 43
    $settings.Controls.Add($lastTest)
    $save = Add-SetupButton $settings 'Save this audio input' 22 378 225
    $done = Add-SetupButton $settings 'Close' 265 378 147
    $done.DialogResult = 'Cancel'
    $settings.CancelButton = $done
    $prefs = Read-JsonFile $PrivateSettings
    if (-not $prefs) { $prefs = [pscustomobject]@{} }
    $meter = @{ devices = @(); probe = $null; setting = $false; pending = ''; testing = $false; result = $null }
    function Reset-Monitor([switch]$SelectionChanged) {
        Stop-InputProbe $meter.probe
        $meter.pending = ''
        $bar.Value = 0
        if ($SelectionChanged) { $meter.result = $null }
        Set-LastAudioCheck $lastTest $meter.result
        $index = $deviceSelector.SelectedIndex
        $valid = $index -ge 0 -and @(Find-MatchingInputs $meter.devices $meter.devices[$index]).Count -eq 1
        $save.Enabled = $valid
        $test.Enabled = $valid
        if (-not $valid) { $meter.testing = $false }
        $test.Text = if ($meter.testing) { 'Stop audio test' } else { 'Start audio test' }
        if (-not $valid) {
            if ($index -ge 0) { Set-BoothCheck $savedChoice failed 'These inputs are indistinguishable. Choose a different host input before saving.' }
            elseif ($meter.devices.Count) { Set-BoothCheck $savedChoice pending 'Select an available input.' }
            else { Set-BoothCheck $savedChoice failed 'No inputs found. Connect a mixer and refresh devices.' }
            Set-BoothCheck $status pending 'Audio test unavailable'
            return
        }
        $saved = @(Find-MatchingInputs @($meter.devices[$index]) $prefs.audio_device).Count -eq 1
        if ($saved) { Set-BoothCheck $savedChoice passed 'Saved as the KU input' }
        else { Set-BoothCheck $savedChoice pending 'This selection has not been saved.' }
        if ($meter.testing) {
            $meter.pending = 'monitor'
            Set-BoothCheck $status checking 'Opening selected input...'
        } else { Set-BoothCheck $status pending 'Audio test off' }
    }
    function Read-Devices {
        Stop-InputProbe $meter.probe
        $meter.pending = 'list'
        $deviceSelector.Enabled = $refresh.Enabled = $test.Enabled = $save.Enabled = $false
        Set-BoothCheck $status checking 'Looking for audio inputs...'
        $bar.Value = 0
    }
    function Set-InputList($Devices) {
        $previous = if ($deviceSelector.SelectedIndex -ge 0) { $meter.devices[$deviceSelector.SelectedIndex] } else { $prefs.audio_device }
        $meter.setting = $true
        try {
            $meter.devices = $Devices
            $deviceSelector.Items.Clear()
            $selected = -1
            foreach ($device in $meter.devices) {
                $index = $deviceSelector.Items.Add("$($device.name) - $($device.host_api), input $($device.index)")
                if (($previous -and (Find-MatchingInputs @($device) $previous)) -or (-not $previous -and $device.default)) {
                    $selected = $index
                }
            }
            $deviceSelector.SelectedIndex = $selected
        } finally {
            $meter.setting = $false
            $deviceSelector.Enabled = $refresh.Enabled = $true
        }
        Reset-Monitor -SelectionChanged
        if (-not $meter.testing -and $selected -ge 0 -and $save.Enabled -and (Find-MatchingInputs @($meter.devices[$selected]) $prefs.audio_device)) {
            $meter.result = $prefs.audio_test
            Set-LastAudioCheck $lastTest $meter.result
        }
    }
    $refresh.Add_Click({ Read-Devices })
    $test.Add_Click({
        $meter.testing = -not $meter.testing
        Reset-Monitor -SelectionChanged:($meter.testing)
    })
    $deviceSelector.Add_SelectedIndexChanged({ if (-not $meter.setting) { Reset-Monitor -SelectionChanged } })
    $timer = [Windows.Forms.Timer]::new()
    $timer.Interval = 55
    $timer.Add_Tick({
        try {
            if ($meter.probe) {
                $reply = Receive-InputProbe $meter.probe
                if ($meter.probe.closed) { $meter.probe = $null }
                elseif ($reply -and $meter.probe.action -eq 'list') { Set-InputList $reply.devices }
                elseif ($reply) {
                    $message = switch ($reply.state) {
                        'Listening' { 'Signal detected' }
                        'No signal' { 'No signal. Speak into the mixer and check the input and channel.' }
                        'Permission denied' { 'Allow microphone access for desktop apps in Windows Settings.' }
                        'Busy' { 'Input busy. Close other apps using this input.' }
                        'Disconnected' { 'Input disconnected. Reconnect the mixer or refresh devices.' }
                        'Ambiguous input' { 'Multiple inputs match. Refresh devices and choose another host input.' }
                        default { 'Input unavailable. Check the mixer connection and microphone permissions.' }
                    }
                    Set-BoothCheck $status (Get-AudioCheckState $reply) $message
                    $bar.Value = [Math]::Min(100, [Math]::Max(0, [int]$reply.level))
                    # A pause after speech should not erase a successful check.
                    if ($reply.state -ne 'No signal' -or $meter.result.state -ne 'Listening') {
                        $meter.result = @{ state = $reply.state; checked_at = [DateTime]::UtcNow.ToString('o') }
                        Set-LastAudioCheck $lastTest $meter.result
                    }
                }
            }
            if ($meter.pending -and -not $meter.probe) {
                $action = $meter.pending
                $meter.pending = ''
                $device = if ($action -eq 'monitor') { $meter.devices[$deviceSelector.SelectedIndex] }
                $meter.probe = Start-InputProbe $action $device
            }
        } catch {
            $problem = $_.Exception.Message
            $meter.testing = $false
            $deviceSelector.Enabled = $refresh.Enabled = $true
            Reset-Monitor -SelectionChanged
            Set-BoothCheck $status failed $problem
        }
    })
    $save.Add_Click({
        if ($deviceSelector.SelectedIndex -lt 0) { return }
        $device = $meter.devices[$deviceSelector.SelectedIndex]
        if (@(Find-MatchingInputs $meter.devices $device).Count -ne 1) { Reset-Monitor -SelectionChanged; return }
        try {
            Set-BoothCheck $savedChoice checking 'Saving this audio input...'
            $savedChoice.Refresh()
            $updated = $prefs.PSObject.Copy()
            $updated | Add-Member -NotePropertyName audio_device -NotePropertyValue $device -Force
            $updated | Add-Member -NotePropertyName audio_test -NotePropertyValue $meter.result -Force
            Write-JsonFile $PrivateSettings $updated
            $prefs | Add-Member -NotePropertyMembers @{ audio_device = $device; audio_test = $meter.result } -Force
            Set-BoothCheck $savedChoice passed 'Saved as the KU input.'
        } catch { Set-BoothCheck $savedChoice failed 'Could not save this input. Check the AV profile permissions and try again.' }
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
        try { Stop-InputProbe $meter.probe -Wait }
        finally {
            $capture.ReleaseMutex()
            $capture.Dispose()
            $settings.Dispose()
        }
    }
}

function Add-PublicAddress($Panel, $Role, $Kind, $Url, $X, $Y, $Width, $Tips, $Palette) {
    # Only the public link works directly in a browser. Both tunnel origins
    # expect the public hostname in the Host header sent by Cloudflare.
    if ($Kind -eq 'public link') {
        $address = [Windows.Forms.LinkLabel]::new()
        $address.LinkColor = $Palette.link
        $address.ActiveLinkColor = $Palette.text
        $address.Add_LinkClicked({ Start-Process $this.Tag })
    } else {
        $address = [Windows.Forms.Label]::new()
        $address.ForeColor = $Palette.text
    }
    $address.Text = $address.Tag = $Url
    $address.AccessibleName = "$Role $Kind. $Url"
    $address.UseMnemonic = $false
    $address.AutoEllipsis = $true
    $address.TextAlign = 'MiddleLeft'
    $Panel.Controls.Add($address)
    $Tips.SetToolTip($address, $Url)
    $natural = [Math]::Ceiling($address.PreferredWidth / $boothScale) + 6
    $length = [Math]::Min([int]$natural, [int]($Width - 36))
    Set-BoothBounds $address $X $Y $length 32

    $copy = [Windows.Forms.Button]::new()
    $copy.Tag = $Url
    $copy.AccessibleName = "Copy $Role $Kind"
    $copy.AccessibleDescription = $Url
    $copy.FlatStyle = 'Flat'
    $copy.FlatAppearance.BorderSize = 0
    $copy.ForeColor = $Palette.link
    $copy.Cursor = [Windows.Forms.Cursors]::Hand
    Set-BoothBounds $copy ($X + $length + 2) $Y 32 32
    $Tips.SetToolTip($copy, $copy.AccessibleName)
    $copy.Add_Paint({
        param($Sender, $Event)
        $pen = [Drawing.Pen]::new($Sender.ForeColor, 1.6)
        try {
            $g = $Event.Graphics
            $g.ScaleTransform(($Sender.Width / 32.0), ($Sender.Height / 32.0))
            $g.SmoothingMode = 'AntiAlias'
            $g.DrawRectangle($pen, 12, 12, 11, 13)
            $g.DrawLine($pen, 8, 20, 8, 7)
            $g.DrawLine($pen, 8, 7, 19, 7)
            $g.DrawLine($pen, 19, 7, 19, 9)
            $g.DrawLine($pen, 8, 20, 10, 20)
        } finally { $pen.Dispose() }
    })
    $copy.Add_Click({
        $message = $this.FindForm().Controls['testResult']
        $message.Tag = [DateTime]::UtcNow.AddSeconds(3)
        $dark = $message.BackColor.GetBrightness() -lt 0.5
        try {
            [Windows.Forms.Clipboard]::SetText($this.Tag)
            Set-BoothCheck $message passed ($this.AccessibleName -replace '^Copy ', 'Copied ') -Dark:$dark
        } catch { Set-BoothCheck $message failed 'Copy failed. Try again.' -Dark:$dark }
    })
    $Panel.Controls.Add($copy)
}

function Update-PublicSitesCheck($Window) {
    $test = $Window.Controls['testPublic']
    $result = $Window.Controls['testResult']
    $running = $ui.status.phase -eq 'running'
    $actions = 'start','routes','retry_connector'
    $checking = $ui.job.action -in $actions -or $ui.queued.action -in $actions
    $test.Enabled = $running -and -not $checking -and -not (Get-PanelAction)
    # A copy confirmation shares the same space, then yields to the live check.
    if ($result.Tag -and $result.Tag -gt [DateTime]::UtcNow) { return }
    $state = 'pending'
    if (-not $running) { $text = 'Choose Start server in the Control Panel to test public links.' }
    elseif ($checking) { $state = 'checking'; $text = 'Checking Viewer, Admin and Verifier...' }
    elseif ($ui.routeVerdict -and -not $ui.routeVerdict.localOnly -and -not $ui.routeVerdict.passed) {
        $state = 'failed'
        $text = $ui.routeVerdict.message -replace '[\r\n]+', ' '
    } else {
        $routes = foreach ($role in 'Viewer','Admin','Verifier') {
            Get-RouteDisplay $ui.status.routes.$role 'Public'
        }
        if ($routes.check -contains 'failed') {
            $state = 'failed'
            $text = 'Check public access in Diagnostics > Show component status.'
        } elseif ($routes.check -contains 'pending') { $text = 'Test public links to check all three sites.' }
        else {
            $state = 'passed'
            $text = "Viewer, Admin and Verifier are ready. $($routes[0].age)"
        }
    }
    Set-BoothCheck $result $state $text -Dark:($Window.BackColor.GetBrightness() -lt 0.5)
}

function Show-PublicSites {
    $window = New-BoothDialog 'Public links and tunnel settings' 475
    $tips = [Windows.Forms.ToolTip]::new()
    $refresh = [Windows.Forms.Timer]::new()
    $bold = [Drawing.Font]::new($window.Typeface('Segoe UI', 12), [Drawing.FontStyle]::Bold)
    try {
        $palette = Get-Palette
        $window.BackColor = $palette.canvas
        $window.ForeColor = $palette.text
        $ports = @{ Viewer = 80; Admin = 8080; Verifier = 8090 }
        $black = if ($palette.surface.GetBrightness() -lt 0.5 -or [Windows.Forms.SystemInformation]::HighContrast) {
            $palette.text
        } else { [Drawing.Color]::Black }
        $intro = [Windows.Forms.Label]::new()
        $intro.Text = 'Open a public link or copy either HTTP origin for Cloudflare.'
        $intro.TextAlign = 'MiddleLeft'
        Set-BoothBounds $intro 18 8 573 45
        $window.Controls.Add($intro)

        $y = 62
        foreach ($role in 'Viewer','Admin','Verifier') {
            $target = $site.hosts.$role
            $panel = [Windows.Forms.Panel]::new()
            $panel.BackColor = $palette.surface
            $panel.AccessibleName = $role
            Set-BoothBounds $panel 18 $y 573 80
            $window.Controls.Add($panel)
            $heading = [Windows.Forms.Label]::new()
            $heading.Text = $role
            $heading.Font = $bold
            $heading.ForeColor = $black
            $heading.TextAlign = 'MiddleLeft'
            Set-BoothBounds $heading 12 7 84 32
            $panel.Controls.Add($heading)
            Add-PublicAddress $panel $role 'public link' "https://$($target.hostname)/" 100 7 460 $tips $palette
            $origins = [Windows.Forms.Label]::new()
            $origins.Text = 'Origins'
            $origins.ForeColor = $palette.secondary
            $origins.TextAlign = 'MiddleLeft'
            Set-BoothBounds $origins 12 41 84 32
            $panel.Controls.Add($origins)
            Add-PublicAddress $panel $role 'localhost origin' "http://localhost:$($ports[$role])" 100 41 225 $tips $palette
            Add-PublicAddress $panel $role 'loopback origin' "http://127.0.0.1:$($target.port)" 331 41 229 $tips $palette
            $y += 88
        }
        $result = [Windows.Forms.Label]::new()
        $result.Name = 'testResult'
        $result.AccessibleRole = 'StatusBar'
        $result.AutoEllipsis = $true
        $result.TextAlign = 'MiddleLeft'
        Set-BoothBounds $result 18 323 573 53
        $window.Controls.Add($result)
        $test = Add-SetupButton $window 'Test public links' 18 381 178
        $test.Name = 'testPublic'
        $test.Add_Click({
            $result.Tag = $null
            Invoke-Controller 'routes'
            Update-PublicSitesCheck $window
        })
        $configure = Add-SetupButton $window 'Cloudflare Tunnels' 206 381 190
        $configure.Add_Click({ Start-Process (Get-CloudflareTunnelsUrl) })
        $close = Add-SetupButton $window 'Close' 470 381 121
        $close.DialogResult = 'Cancel'
        $window.CancelButton = $close
        foreach ($button in $test,$configure,$close) {
            $button.FlatStyle = 'Flat'
            $button.BackColor = $palette.surface
        }
        $test.BackColor = $palette.primary
        $test.ForeColor = $palette.'on-primary'
        $test.FlatAppearance.BorderSize = 0
        Update-PublicSitesCheck $window
        $refresh.Interval = 500
        $refresh.Add_Tick({ Update-PublicSitesCheck $window })
        $refresh.Start()
        [void]$window.ShowDialog($form)
    } finally { $refresh.Dispose(); $tips.Dispose(); $window.Dispose(); $bold.Dispose() }
}

function Get-CloudflareTunnelsUrl {
    $account = [string]$site.cloudflare_account_id
    if ($account -match '\A[a-f0-9]{32}\z') { return "https://dash.cloudflare.com/$account/tunnels" }
    return 'https://dash.cloudflare.com/?to=/:account/tunnels'
}

function Update-ConnectorTokenCheck($Tokens, $Acknowledge, $ShowToken, $Count, $Status, $Save) {
    $Tokens.Enabled = $ShowToken.Enabled = $Acknowledge.Checked
    if (-not $Acknowledge.Checked) { $ShowToken.Checked = $false }
    Set-BoothSecretMask $Tokens (-not $ShowToken.Checked)
    $token = $Tokens.Text.Trim()
    $Count.Text = "$($token.Length) characters"
    $Save.Enabled = $Acknowledge.Checked -and $token -cmatch '\A[A-Za-z0-9_+/=-]{30,4096}\z'
    if (-not $Acknowledge.Checked) { Set-BoothCheck $Status pending 'Confirm the Cloudflare accounts to enter a token.' }
    elseif (-not $token) { Set-BoothCheck $Status pending 'Paste the connector token, without the installation command.' }
    elseif (-not $Save.Enabled) { Set-BoothCheck $Status failed 'Check the token format. Paste only the complete connector token.' }
    else { Set-BoothCheck $Status passed 'Token format looks valid. Check the public routes when hosting.' }
}

function Show-ConnectorSetup {
    if ($ui.status.phase -notin @('stopped', 'complete')) {
        [void][Windows.Forms.MessageBox]::Show('Stop Harmoni before replacing the tunnel connector token.')
        return
    }
    $dialog = New-BoothDialog 'Connect the GPBB Harmoni tunnel' 393
    # Use the same native password mask as the other credential fields. Never
    # truncate a paste at the validation limit, which could change the token.
    $tokens = Add-SetupControl $dialog 'TextBox' 'Cloudflare connector token' 111
    $tokens.UseSystemPasswordChar = $true
    $showToken = Add-SetupControl $dialog 'CheckBox' 'Show token' 173
    Set-BoothBounds $showToken 22 173 230 31
    $showToken.Checked = $false
    $count = [Windows.Forms.Label]::new()
    $count.TextAlign = 'MiddleRight'
    Set-BoothBounds $count 280 173 297 31
    $dialog.Controls.Add($count)
    $status = [Windows.Forms.Label]::new()
    Set-BoothBounds $status 22 213 555 55
    $dialog.Controls.Add($status)
    $accounts = Add-SetupButton $dialog 'Cloudflare Members' 22 20 180
    $tunnels = Add-SetupButton $dialog 'Cloudflare Tunnels' 215 20 180
    $accounts.Add_Click({ Start-Process 'https://dash.cloudflare.com/?to=/:account/members' })
    $tunnels.Add_Click({ Start-Process (Get-CloudflareTunnelsUrl) })
    $acknowledge = Add-SetupControl $dialog 'CheckBox' 'I have set up the accounts' 75
    $save = Add-SetupButton $dialog 'Save connector token' 22 278 215
    $refreshCheck = { Update-ConnectorTokenCheck $tokens $acknowledge $showToken $count $status $save }
    $tokens.Add_TextChanged($refreshCheck)
    $acknowledge.Add_CheckedChanged($refreshCheck)
    $showToken.Add_CheckedChanged($refreshCheck)
    & $refreshCheck
    $save.Add_Click({
        $showToken.Checked = $false
        & $refreshCheck
        if (-not $save.Enabled) { return }
        $token = $tokens.Text.Trim()
        Set-BoothCheck $status checking 'Waiting for Windows approval to save the connector token...'
        $dialog.Refresh()
        $pipe = $null
        $helper = $null
        try {
            $key = [Guid]::NewGuid().ToString('N')
            $security = [IO.Pipes.PipeSecurity]::new()
            $security.SetAccessRuleProtection($true, $false)
            $networkSid = [Security.Principal.SecurityIdentifier]::new('S-1-5-2')
            $security.AddAccessRule([IO.Pipes.PipeAccessRule]::new($networkSid, 'FullControl', 'Deny'))
            $security.AddAccessRule([IO.Pipes.PipeAccessRule]::new($Sid, 'FullControl', 'Allow'))
            $administrators = [Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')
            $security.AddAccessRule([IO.Pipes.PipeAccessRule]::new($administrators, 'Read', 'Allow'))
            $pipe = [IO.Pipes.NamedPipeServerStream]::new("GpbbHarmoniEnroll-$key", 'Out', 1, 'Byte', 'Asynchronous', 4096, 4096, $security)
            $installer = Join-Path $InstallRoot 'deploy/windows/installer/Install-Harmoni.ps1'
            $current = Current-ProcessIdentity
            $arguments = '-NoProfile -STA -ExecutionPolicy RemoteSigned -File "{0}" -Elevated -InstallAction Enroll -OperatorSid {1} -OperatorPid {2} -Started {3} -EnrollmentPipe {4}' -f
                $installer, $Sid.Value, $PID, $current.started, $key
            $waiting = $pipe.BeginWaitForConnection($null, $null)
            $helper = Start-Process -FilePath $PowerShellPath -Verb RunAs -WindowStyle Hidden -ArgumentList $arguments -PassThru
            [void]$helper.Handle
            Set-BoothCheck $status checking 'Saving the connector token...'
            $status.Refresh()
            if (-not $waiting.AsyncWaitHandle.WaitOne(15000)) { throw 'Harmoni could not establish the authorized connection. The previous token still applies.' }
            $pipe.EndWaitForConnection($waiting)
            $writer = [IO.StreamWriter]::new($pipe, [Text.UTF8Encoding]::new($false), 1024, $true)
            try { $writer.WriteLine($token) } finally { $writer.Dispose() }
            $pipe.Dispose()
            if (-not $helper.WaitForExit(20000) -or $helper.ExitCode -ne 0) { throw 'The connector token could not be saved.' }
            Set-BoothCheck $status passed 'Token saved. Check all three routes during the next host run.'
            $status.Refresh()
            [void][Windows.Forms.MessageBox]::Show('Saved. Validate the three routes during the next host run.')
            $dialog.Close()
        } catch { Set-BoothCheck $status failed 'Could not confirm the save. Approve the Windows prompt and retry.' }
        finally {
            if ($pipe) { $pipe.Dispose() }
            if ($helper) { $helper.Dispose() }
        }
    })
    try { [void]$dialog.ShowDialog($form) }
    finally { $dialog.Dispose() }
}
