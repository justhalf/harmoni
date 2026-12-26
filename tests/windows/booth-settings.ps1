# Synthetic preferences and folders only. No desktop, service, database, audio
# device, Windows credential store or Soniox connection is needed.
$ErrorActionPreference = 'Stop'
$launcher = Join-Path $PSScriptRoot '../../deploy/windows/launcher'
. (Join-Path $launcher 'Common.ps1')
. (Join-Path $launcher 'Settings.ps1')
$site = @{ soniox_region = 'jp' }
$MachineRoot = Join-Path $PSScriptRoot ('booth-settings-' + [Guid]::NewGuid().ToString('N'))
$OperatorRoot = Join-Path $MachineRoot 'operator'
$PrivateSettings = Join-Path $OperatorRoot 'preferences.json'
$first = Join-Path $MachineRoot 'First folder'
$second = Join-Path $MachineRoot 'Second folder'
$protected = @{}
function ConvertTo-SecureString([string]$Text, [switch]$AsPlainText, [switch]$Force) { return $Text }
function ConvertFrom-SecureString {
    process {
        $key = [Guid]::NewGuid().ToString('N')
        $protected[$key] = $_
        return $key
    }
}
function Read-ProfilePrivateValue([string]$Cipher) { return $protected[$Cipher] }
function New-PrivateInvitationKey { return 'fixture-invitation' | ConvertFrom-SecureString }
function Invoke-BoothAudiencePassphrase { throw 'Setup tried to use the audience database.' }
function Start-AudioHelper { throw 'Saving a setup step should not launch a helper.' }

try {
    [void][IO.Directory]::CreateDirectory($OperatorRoot)
    # Stop at the dialog boundary. Opening either form must work before any
    # credentials, database or working recording directory are available.
    function New-BoothDialog { throw 'Reached dialog' }
    foreach ($dialogName in @('Show-BoothSettingsDialog', 'Show-RecordingFolderDialog')) {
        try { & $dialogName; throw 'A setup dialog did not open.' }
        catch { if ($_.Exception.Message -ne 'Reached dialog') { throw } }
    }
    & {
        $PrivateSettings = Join-Path $OperatorRoot 'access-first.json'
        try { Save-BoothAccess '' 'fixture-key' $null; throw 'Accepted a missing first password.' }
        catch { if ($_.Exception.Message -notlike 'Enter the Admin Dashboard password*') { throw } }
        if (Test-Path -LiteralPath $PrivateSettings) { throw 'An incomplete first save wrote settings.' }
        Save-BoothAccess 'fixture-admin' 'fixture-key' $null
        $fresh = Read-JsonFile $PrivateSettings
        if (-not (Get-BoothSetup).canStart -or $fresh.recording_checked_at -or $fresh.audience_passphrase) {
            throw 'A fresh access save should keep recordings and audience access separate.'
        }
        Save-BoothAccess 'replacement' 'fixture-key' $null
        $replaced = Read-JsonFile $PrivateSettings
        if ((Read-ProfilePrivateValue $replaced.admin_password) -cne 'replacement' -or
            $replaced.soniox_key -cne $fresh.soniox_key) { throw 'Replacing the Admin password failed.' }
    }
    $protected.Clear()
    foreach ($code in @('jp','eu','us','in')) {
        $domain = if ($code -eq 'us') { 'soniox.com' } else { "$code.soniox.com" }
        foreach ($address in @("api.$domain", "https://api.$domain/v1", "stt-rt.$domain", "wss://stt-rt.$domain/transcribe-websocket")) {
            if ((Find-SonioxRegion " $address ") -cne $code) { throw "Could not identify $code." }
        }
    }
    foreach ($address in @('http://api.jp.soniox.com/v1', 'https://api.us.soniox.com/v1',
            'https://api.eu.soniox.com.example.invalid/v1', 'https://api.jp.soniox.com@invalid.example/v1',
            'https://api.jp.soniox.com/v1?key=test', 'wss://stt-rt.soniox.com/wrong', '')) {
        if (Find-SonioxRegion $address) { throw 'An unrecognized endpoint was accepted.' }
    }
    & {
        $PrivateSettings = Join-Path $OperatorRoot 'extra-region.json'
        Save-BoothAccess 'fixture-admin' 'fixture-key' '2026-12-11T12:00:00Z' 'eu' @('jp','eu')
        $savedRegion = Read-JsonFile $PrivateSettings
        if ($savedRegion.soniox_region -ne 'eu' -or ($savedRegion.soniox_regions -join ',') -ne 'jp,eu' -or
            -not (Get-BoothSetup).key -or (Get-BoothSetup).rows[2].result -notlike '*European Union*') {
            throw 'The selected project region or its verification did not persist.'
        }
        Save-BoothAccess 'fixture-admin' 'japan-key' $null 'jp'
        $savedRegion = Read-JsonFile $PrivateSettings
        if (($savedRegion.soniox_regions -join ',') -ne 'jp,eu' -or (Get-BoothSetup).key) {
            throw 'Switching back lost a configured region or retained a previous check.'
        }
        $savedRegion.soniox_region = 'unknown'
        Write-JsonFile $PrivateSettings $savedRegion
        if ((Get-BoothSetup).canStart) { throw 'An unknown Soniox region was marked ready.' }
    }
    $protected.Clear()
    Write-JsonFile (Join-Path $OperatorRoot 'local-check.json') @{ failed_at = [DateTime]::UtcNow.ToString('o') }
    if ((Get-BoothSetup).rows[5].check -ne 'failed') { throw 'A failed local test was shown as pending.' }
    [IO.File]::Delete((Join-Path $OperatorRoot 'local-check.json'))
    $rows = (Get-BoothSetup).rows
    if ($rows[3].action -ne 'recordings') { throw 'A new profile cannot choose a folder directly.' }
    if (($rows.check -join ',') -ne 'passed,pending,pending,pending,pending,pending') {
        throw 'A new profile should show only the installed component check as passed.'
    }
    Save-BoothRecordingFolder $first
    $prefs = Read-JsonFile $PrivateSettings
    if ($prefs.recordings_directory -ne $first -or -not $prefs.recording_checked_at -or
        -not [IO.Directory]::Exists($first) -or (Get-BoothSetup).canStart -or $protected.Count) {
        throw 'A folder-only save should test the directory without creating access credentials.'
    }
    $failed = $false
    try { Save-BoothRecordingFolder $PrivateSettings } catch { $failed = $true }
    if (-not $failed -or (Read-JsonFile $PrivateSettings).recordings_directory -ne $first) {
        throw 'A failed write check replaced the last good folder.'
    }

    # Only data needed by the dialogs crosses the view boundary.
    Save-BoothAudioInput @{ name = 'Mixer' } @{ state = 'Listening' }
    $inputChoice = Get-BoothAudioInput
    if ($inputChoice.audio_device.name -ne 'Mixer' -or $inputChoice.audio_test.state -ne 'Listening' -or
        $inputChoice.Count -ne 2 -or (Get-BoothRecordingFolder).path -ne $first) {
        throw 'Saving the mixer changed the recording folder or returned unrelated settings.'
    }
    Save-BoothAccess 'fixture-admin' 'fixture-key' '2026-12-11T12:00:00Z'
    $access = Read-JsonFile $PrivateSettings
    $editor = Get-BoothAccess
    $fields = $editor | ConvertTo-Json -Depth 4
    if (-not $editor.hasPassword -or $editor.key -cne 'fixture-key' -or -not $editor.verifiedAt -or
        $fields.Contains('fixture-admin') -or $fields.Contains($access.admin_password)) {
        throw 'The settings view must only receive an indication of whether an Admin password is saved.'
    }
    if (((Get-BoothSetup).rows.check -join ',') -ne 'passed,pending,passed,passed,passed,pending') {
        throw 'Saved folder, audio and key checks should be distinct from the remaining checks.'
    }
    if (-not (Get-BoothSetup).key -or $access.recordings_directory -ne $first -or
        $access.audience_passphrase -or $access.audio_device.name -ne 'Mixer') {
        throw 'Access settings must stay separate from recordings, input and audience access.'
    }
    Save-BoothRecordingFolder $second
    Save-BoothRecordingFolder $second
    $changed = Read-JsonFile $PrivateSettings
    if (@($changed.previous_recordings_directories | Where-Object { $_ -eq $first }).Count -ne 1 -or
        $changed.previous_recordings_directories -contains $second) {
        throw 'Changing folders lost the earlier recordings or saved duplicate locations.'
    }
    if ($changed.recordings_directory -ne $second -or (Get-BoothSetup).rows[3].action -ne 'recordings' -or
        $changed.admin_password -cne $access.admin_password -or $changed.soniox_key -cne $access.soniox_key -or
        $changed.soniox_verified_at -cne $access.soniox_verified_at -or $changed.audio_test.state -ne 'Listening') {
        throw 'Changing folders lost a prior credential or check.'
    }
    Save-BoothAccess '' 'new-fixture-key' $null
    $updated = Read-JsonFile $PrivateSettings
    if ((Get-BoothSetup).rows[2].check -ne 'pending') { throw 'A new key retained a green indicator.' }
    $updated.audio_test.state = 'No signal'
    Write-JsonFile $PrivateSettings $updated
    if ((Get-BoothSetup).rows[4].check -ne 'failed') { throw 'A failed audio check was not flagged.' }
    if ((Get-BoothSetup).key -or $updated.soniox_key -ceq $access.soniox_key -or
        $updated.admin_password -cne $access.admin_password -or $updated.invitation_key -cne $access.invitation_key -or
        $updated.signing_secret -cne $access.signing_secret -or $updated.audience_passphrase) {
        throw 'Changing the Soniox key retained stale verification or replaced unrelated credentials.'
    }
} finally {
    if ((Test-Path -LiteralPath $MachineRoot) -and (Split-Path -Parent (Resolve-Path -LiteralPath $MachineRoot).Path) -eq $PSScriptRoot) {
        Remove-Item -LiteralPath $MachineRoot -Recurse -Force
    }
}

# Exercise the actual status renderer without showing a window.
Add-Type -AssemblyName System.Windows.Forms
$label = [Windows.Forms.Label]::new()
try {
    foreach ($dark in @($false, $true)) {
        $marks = @()
        $colors = @()
        foreach ($state in @('passed','pending','checking','failed')) {
            $check = Get-BoothCheck $state -Dark:$dark
            Set-BoothCheck $label $state 'Input & folder' -Dark:$dark
            if ($label.Text -ne "$($check.symbol) Input & folder" -or $label.AccessibleName -ne "$state. Input & folder" -or
                    $label.UseMnemonic -or $label.ForeColor -ne $check.color) { throw "Inaccessible $state indicator." }
            Set-BoothCheck $label $state 'Checklist' -Dark:$dark -MarkOnly
            if ($label.Text -ne $check.symbol -or $marks -contains $label.Text) { throw "Indistinct $state marker." }
            $marks += $label.Text
            if ([Windows.Forms.SystemInformation]::HighContrast) {
                if ($label.ForeColor -ne [Drawing.SystemColors]::WindowText) { throw 'High contrast color ignored.' }
            } elseif ($colors -contains $label.ForeColor) { throw "Indistinct $state color." }
            $colors += $label.ForeColor
        }
    }
    Set-LastAudioCheck $label $null
    if ($label.AccessibleName -notlike 'Pending.*Not tested*') { throw 'Untested input should be pending.' }
    foreach ($state in @('Listening','No signal','Permission denied','Busy','Disconnected','Ambiguous input')) {
        $expected = if ($state -eq 'Listening') { 'Passed' } else { 'Failed' }
        Set-LastAudioCheck $label @{ state = $state; checked_at = '2026-12-11T12:00:00Z' }
        if ($label.AccessibleName -notlike "$expected.*Last test*") { throw "Unexpected $state marker." }
    }

    # Simulate asynchronous replies, cancellation on edit and a hung child.
    foreach ($case in @('verified','rejected','malformed','wrong-region','stale','timeout')) {
        $task = [Threading.Tasks.TaskCompletionSource[string]]::new()
        $child = [pscustomobject]@{ HasExited = $false; killed = $false; disposed = $false }
        $child | Add-Member ScriptMethod Kill { $this.killed = $true }
        $child | Add-Member ScriptMethod Dispose { $this.disposed = $true }
        $test = @{ result = $task.Task; process = $child; clock = @{ ElapsedMilliseconds = 2000 }
                   checking = 1; revision = 1; region = 'jp'; verifiedAt = $null }
        Set-BoothCheck $label checking 'Checking key...'
        Update-BoothKeyCheck $test $label
        if ($label.AccessibleName -notlike 'Checking.*' -or $child.disposed) { throw 'Check did not stay in progress.' }
        switch ($case) {
            'rejected' { $task.SetResult('{"state":"Rejected","verified":false}') }
            'malformed' { $task.SetResult('{"verified":"false"}') }
            'timeout' { $test.clock.ElapsedMilliseconds = 20001 }
            'wrong-region' { $task.SetResult('{"verified":true,"region":"eu"}') }
            default { $task.SetResult('{"verified":true,"region":"jp"}') }
        }
        if ($case -eq 'stale') {
            $test.revision++
            Set-BoothCheck $label pending 'Key changed.'
        }
        Update-BoothKeyCheck $test $label
        $expected = switch ($case) { 'stale' { 'Pending' } 'verified' { 'Passed' } default { 'Failed' } }
        if ($label.AccessibleName -notlike "$expected.*" -or [bool]$test.verifiedAt -ne ($case -eq 'verified') -or
            $test.result -or $test.process -or -not $child.disposed -or $child.killed -ne ($case -in @('timeout','stale'))) {
            throw "Unexpected key check result or cleanup for $case."
        }
    }
} finally { $label.Dispose() }

# Give the dialogs a non-visual host. Exercise the registered change handlers,
# never a button that would contact a service or request elevation.
$ui = @{ status = @{ phase = 'stopped' } }
function Read-JsonFile { return $access }
function New-BoothDialog {
    $hostDialog = [pscustomobject]@{
        Controls = [Collections.Generic.List[Windows.Forms.Control]]::new()
        points = 0; CancelButton = $null; AcceptButton = $null
        onDeactivate = $null
    }
    $hostDialog | Add-Member ScriptMethod Add_Deactivate { param($handler) $this.onDeactivate = $handler }
    $hostDialog | Add-Member ScriptMethod InputFont {
        param($points)
        $this.points = $points
        return [Drawing.SystemFonts]::DefaultFont
    }
    $hostDialog | Add-Member ScriptMethod Typeface { return [Drawing.SystemFonts]::DefaultFont }
    $hostDialog | Add-Member ScriptMethod Dispose { foreach ($item in $this.Controls) { $item.Dispose() } }
    $hostDialog | Add-Member ScriptMethod ShowDialog {
        foreach ($item in $this.Controls) {
            foreach ($other in $this.Controls) {
                if ($item -ne $other -and $item.Bounds.IntersectsWith($other.Bounds)) {
                    throw "Setup controls overlap at scale $boothScale. $($item.AccessibleName) $($item.Bounds) and $($other.AccessibleName) $($other.Bounds)"
                }
            }
        }
        $folderBox = $this.Controls | Where-Object AccessibleName -eq 'Recording folder'
        if ($folderBox) {
            $marker = $this.Controls | Where-Object AccessibleName -like 'Passed.*Write access*'
            if (-not $marker) { throw 'Saved folder check missing.' }
            $folderBox.Text = $second
            if ($marker.AccessibleName -notlike 'Pending.*') { throw 'An edited folder retained a passed check.' }
            return
        }
        $code = $this.Controls | Where-Object AccessibleName -eq 'Audience passphrase'
        if ($code) {
            $saveCode = $this.Controls | Where-Object Text -eq 'Save passphrase'
            if ($code.UseSystemPasswordChar -or -not $code.Enabled -or -not $saveCode.Enabled -or
                $code.Text -cne [string]$audienceFixture.passphrase) { throw 'Audience entry code is hidden or unavailable.' }
            $code.Text = 'new code'
            if (-not ($this.Controls | Where-Object AccessibleName -like 'Pending.*signs readers out*')) {
                throw 'Editing the entry code must explain the effect on readers.'
            }
            return
        }
        $address = $this.Controls | Where-Object AccessibleName -eq 'Soniox API server URL'
        if ($address) {
            $address.Text = 'https://api.eu.soniox.com.example.invalid/v1'
            if ($this.AcceptButton.Enabled) { throw 'An unrelated endpoint enabled region setup.' }
            $address.Text = 'wss://stt-rt.eu.soniox.com/transcribe-websocket'
            if (-not $this.AcceptButton.Enabled) { throw 'An approved region was not recognized.' }
            return 'OK'
        }
        $keyBox = $this.Controls | Where-Object AccessibleName -eq 'Soniox project key'
        if ($keyBox) {
            $adminBox = $this.Controls | Where-Object AccessibleName -eq 'Set Admin Dashboard Password'
            $infoButton = $this.Controls | Where-Object AccessibleName -like 'How the Admin*'
            $adminHelp = $this.Controls | Where-Object AccessibleRole -eq 'ToolTip'
            if (-not $adminBox.UseSystemPasswordChar -or $infoButton.Text -ne [string][char]0x24D8 -or
                $infoButton.AccessibleDescription -notlike '*start and end sessions*' -or $adminHelp.Visible) {
                throw 'Admin Dashboard information is missing or not initially hidden.'
            }
            $infoButton.PerformClick()
            if (-not $adminHelp.Visible) { throw 'Admin help did not open on tap.' }
            $marker = $this.Controls | Where-Object AccessibleName -like 'Passed.*verified*'
            $saved = $this.Controls | Where-Object AccessibleName -like 'Passed.*Access saved*'
            if (-not $marker -or -not $saved -or -not $keyBox.UseSystemPasswordChar) { throw 'Saved key state missing.' }
            $toggle = $this.Controls | Where-Object AccessibleName -eq 'Show password'
            if (-not $toggle.TabStop -or $toggle.Left -lt $adminBox.Right -or $adminBox.Text -or
                $adminBox.AccessibleDescription -notlike '*Leave blank to keep the saved password*') {
                throw 'Expected a keyboard-accessible eye and an empty password field on reopen.'
            }
            $toggle.PerformClick()
            if ($adminBox.Text -or $saved.AccessibleName -notlike 'Passed.*') {
                throw 'The eye exposed the stored password or marked unchanged access as edited.'
            }
            $toggle.PerformClick()
            $draft = 'My test & #42'
            $adminBox.Text = $draft
            $adminBox.Select(3, 4)
            foreach ($masked in $false, $true, $false) {
                $toggle.PerformClick()
                $expected = if ($masked) { 'Show password' } else { 'Hide password' }
                if ($toggle.AccessibleName -cne $expected -or $adminBox.UseSystemPasswordChar -ne $masked -or
                    $adminBox.Text -cne $draft -or $adminBox.SelectionStart -ne 3 -or $adminBox.SelectionLength -ne 4 -or
                    -not $keyBox.UseSystemPasswordChar -or $marker.AccessibleName -notlike 'Passed.*') {
                    throw 'The eye failed to toggle only the new Admin password or disturbed the selection.'
                }
            }
            & $this.onDeactivate
            if (-not $adminBox.UseSystemPasswordChar -or $toggle.AccessibleName -cne 'Show password' -or $adminBox.Text -cne $draft) {
                throw 'Switching away should hide the password without losing edits.'
            }
            $pickerButton = $this.Controls | Where-Object AccessibleName -eq 'Change Soniox region'
            $menu = $pickerButton.ContextMenuStrip
            if (($menu.Items.Text -join '|') -ne 'Japan|+ Setup region...' -or -not $menu.Items[0].Checked) {
                throw 'Initial region choices changed.'
            }
            $menu.Items[1].PerformClick()
            if ($pickerButton.Text -notlike 'European Union*' -or $keyBox.Text -or $marker.AccessibleName -notlike 'Pending.*') {
                throw 'Choosing a new region reused another region key or verification.'
            }
            $menu.Items[0].PerformClick()
            if ($keyBox.Text -ne 'fixture-key' -or $marker.AccessibleName -notlike 'Pending.*') {
                throw 'Going back lost the draft or skipped verification.'
            }
            $keyBox.Text = 'changed-fixture-key'
            if ($marker.AccessibleName -notlike 'Pending.*' -or $saved.AccessibleName -notlike 'Pending.*') {
                throw 'Edited credentials retained stale check marks.'
            }
            return
        }
        $entry = $this.Controls | Where-Object AccessibleName -eq 'Cloudflare connector token'
        $reveal = $this.Controls | Where-Object Text -eq 'Show token'
        $confirm = $this.Controls | Where-Object Text -eq 'I have set up the accounts'
        $button = $this.Controls | Where-Object Text -eq 'Save connector token'
        $indicator = $this.Controls | Where-Object AccessibleName -like 'Pending.*'
        if (-not $entry.UseSystemPasswordChar -or $this.points -ne 11 -or $entry.Enabled -or
            -not $reveal -or $reveal.Checked -or $reveal.Enabled -or $button.Enabled -or -not $indicator) {
            throw 'Token must start hidden at the normal input size with entry disabled.'
        }
        $confirm.Checked = $true
        $entry.Text = 'short'
        if ($button.Enabled -or $indicator.AccessibleName -notlike 'Failed.*') { throw 'Short token accepted.' }
        $entry.Text = 'X' * 4097
        if ($entry.MaxLength -le 4096 -or $button.Enabled) { throw 'Overlong token truncated or accepted.' }
        $value = 'X' * 128
        $entry.Text = $value
        if (-not $button.Enabled -or $indicator.AccessibleName -notlike 'Passed.*format*' -or
            $indicator.Text.Contains($value)) { throw 'Token check should confirm format without showing the value.' }
        $reveal.Checked = $true
        if ($entry.UseSystemPasswordChar -or $entry.Text -cne $value) { throw 'Show token failed.' }
        $reveal.Checked = $false
        if (-not $entry.UseSystemPasswordChar -or $entry.Text -cne $value) { throw 'Hide token changed its contents.' }
        $reveal.Checked = $true
        $confirm.Checked = $false
        if (-not $entry.UseSystemPasswordChar -or $reveal.Checked -or $button.Enabled) { throw 'Token stayed exposed.' }
    }
    return $hostDialog
}
foreach ($boothScale in @(1, 1.25, 1.5, 2)) {
    Show-ConnectorSetup
    Show-BoothSettingsDialog
    Show-RecordingFolderDialog
    & {
        function Invoke-BoothAudiencePassphrase($Action) {
            if ($Action -cne 'get-passphrase') { throw 'Unexpected audience change.' }
            return $audienceFixture
        }
        foreach ($audienceFixture in @{ state = 'ready'; passphrase = 'A' },@{ state = 'invalid' }) {
            Show-AudiencePassphraseDialog
        }
    }
}

# Exercise public links with a real, hidden form. The overrides keep the test
# away from the clipboard, installed site profile, network and controller.
& {
    . (Join-Path $launcher 'Settings.ps1')
    Add-Type -Path $boothDisplayFile -ReferencedAssemblies System.Windows.Forms,System.Drawing
    $prior = [Harmoni.DisplayForm]::EnableDisplayScaling()
    [Windows.Forms.Application]::EnableVisualStyles()
    $boothScale = [Harmoni.DisplayForm]::SystemScale()
    $iconPath = Join-Path $launcher '../../../shared/brand/assets/harmoni.ico'
    $theme = Get-Content -Raw -LiteralPath (Join-Path $launcher '../../../shared/theme.json') | ConvertFrom-Json
    $site = Get-Content -Raw -LiteralPath (Join-Path $launcher '../site-profile.example.json') | ConvertFrom-Json
    $expectedPorts = @{ Viewer = 80; Admin = 8080; Verifier = 8090 }
    function Get-Palette {
        $colors = @{}
        foreach ($token in $theme.$appearance.PSObject.Properties) {
            $colors[$token.Name] = [Drawing.ColorTranslator]::FromHtml($token.Value)
        }
        return $colors
    }
    function Get-PanelAction { return $ui.queued.action }
    function Get-RouteDisplay { @{ check = 'passed'; age = 'Checked 11:30:00 SGT' } }
    function Invoke-Controller($action) { $ui.queued = @{ action = $action } }
    $factory = (Get-Command New-BoothDialog).ScriptBlock
    function New-BoothDialog {
        $dialog = & $factory @args
        $dialog | Add-Member -Force ScriptMethod ShowDialog {
            $panels = @($this.Controls | Where-Object { $_ -is [Windows.Forms.Panel] })
            if ($panels.Count -ne 3) { throw 'One row is required for each site.' }
            foreach ($panel in $panels) {
                $role = $panel.AccessibleName
                $target = $site.hosts.$role
                $heading = $panel.Controls | Where-Object Text -ceq $role
                if (-not $heading.Font.Bold -or $heading -is [Windows.Forms.LinkLabel]) { throw "Unexpected $role heading." }
                if ($appearance -eq 'Day' -and -not [Windows.Forms.SystemInformation]::HighContrast -and
                    $heading.ForeColor -ne [Drawing.Color]::Black) { throw "$role should be black in the day theme." }
                $urls = @("https://$($target.hostname)/", "http://localhost:$($expectedPorts[$role])", "http://127.0.0.1:$($target.port)")
                $copies = @($panel.Controls | Where-Object { $_ -is [Windows.Forms.Button] })
                if ($copies.Count -ne $urls.Count) { throw "Incorrect number of $role copy actions." }
                foreach ($url in $urls) {
                    $button = $copies | Where-Object Tag -ceq $url
                    $label = $panel.Controls | Where-Object Text -ceq $url
                    if (-not $label -or -not $button -or $button.Text -or $button.AccessibleName -notlike "Copy $role *" -or
                        $button.Left -lt $label.Right -or $button.Top -ne $label.Top -or $button.Right -gt $panel.Width) {
                        throw "Missing or misplaced copy action for $url."
                    }
                    if (($label -is [Windows.Forms.LinkLabel]) -ne $url.StartsWith('https://')) {
                        throw 'Only the public URL may be opened directly in a browser.'
                    }
                }
            }
            $check = $this.Controls['testPublic']
            $result = $this.Controls['testResult']
            if ($check.Enabled -or $result.Text -notlike '*Start server*') { throw 'Offline site test must be disabled.' }
            if (-not [Windows.Forms.SystemInformation]::HighContrast) {
                $expected = if ($appearance -eq 'Day') { '#BCBEC0' } else { '#34393F' }
                $bitmap = [Drawing.Bitmap]::new($check.Width, $check.Height)
                try {
                    $check.DrawToBitmap($bitmap, $check.ClientRectangle)
                    if ($bitmap.GetPixel(4,4).ToArgb() -ne [Drawing.ColorTranslator]::FromHtml($expected).ToArgb()) {
                        throw "Incorrect disabled button color for $appearance."
                    }
                } finally { $bitmap.Dispose() }
            }
            $ui.status.phase = 'running'
            Update-PublicSitesCheck $this
            if (-not $check.Enabled -or $result.AccessibleName -notlike 'Passed.*') { throw 'Ready routes are missing.' }
            $result.Tag = [DateTime]::UtcNow.AddSeconds(3)
            $result.Text = 'Copied Admin public link'
            Update-PublicSitesCheck $this
            if ($result.Text -notlike 'Copied Admin*') { throw 'Copy feedback disappeared before it could be read.' }
            $click = $check.GetType().GetMethod('OnClick', [Reflection.BindingFlags]'NonPublic,Instance')
            [void]$click.Invoke($check, @([EventArgs]::Empty))
            if ($ui.queued.action -ne 'routes' -or $check.Enabled -or $result.AccessibleName -notlike 'Checking.*') {
                throw 'A manual test should immediately show progress and queue a single route check.'
            }
            $ui.queued = $null
            $ui.job = @{ action = 'routes' }
            Update-PublicSitesCheck $this
            if ($check.Enabled -or $result.AccessibleName -notlike 'Checking.*') { throw 'Duplicate test allowed.' }
            $ui.job = $null
            $ui.routeVerdict = @{ passed = $false; message = 'Admin public route unavailable' }
            Update-PublicSitesCheck $this
            if (-not $check.Enabled -or $result.AccessibleName -notlike 'Failed.*Admin*') { throw 'Failed check is missing.' }
            $ui.routeVerdict = $null
            Update-PublicSitesCheck $this

            [void]$this.Handle
            foreach ($dpi in @(96,144,192,288,120,96)) {
                $work = [Drawing.Rectangle]::new(0,0,1366,768)
                $this.FitDisplay($dpi,$work,$work.Location)
                if (-not $work.Contains($this.Bounds) -or $check.Bottom -gt $this.DisplayRectangle.Bottom) {
                    throw "The public links toolbar is clipped at $dpi DPI."
                }
                foreach ($panel in @($this) + $panels) {
                    foreach ($item in $panel.Controls) {
                        foreach ($other in $panel.Controls) {
                            if ($item -ne $other -and $item.Bounds.IntersectsWith($other.Bounds)) {
                                throw "Public link controls overlap at $dpi DPI. $($item.AccessibleName) and $($other.AccessibleName)"
                            }
                        }
                    }
                }
            }
        }
        return $dialog
    }
    try {
        foreach ($appearance in 'Day','Night') {
            $ui = @{ status = @{ phase = 'stopped' } }
            if ($appearance -eq 'Night') {
                $site.hosts.verifier.hostname = ('very-long.' * 12) + 'fixture.invalid'
            }
            Show-PublicSites
        }
    } finally { [Harmoni.DisplayForm]::RestoreDisplayScaling($prior) }
}
