# Native Control Panel presentation. All dimensions are logical 96-DPI units.
# Layout helpers use the same status snapshot as Update-PanelLayout so a
# background poll cannot change the meaning of one half of a rendered step.
function Test-MaintenanceReady {
    return $ui.status.phase -in 'stopped','complete' -and -not (Get-PanelAction) -and
        -not $ui.transition -and -not $ui.status.pending_command
}

function Set-MaintenanceState([switch]$Busy) {
    $canEdit = -not $Busy -and (Test-MaintenanceReady)
    foreach ($item in $commandItems) { $item.Enabled = -not $Busy }
    if ($maintenanceReason) { $maintenanceReason.Visible = -not $canEdit }
    foreach ($item in $stoppedItems) {
        $item.Enabled = $canEdit
        $item.AccessibleDescription = if ($canEdit) { '' } else { $maintenanceReason.Text }
        $item.ShortcutKeyDisplayString = if ($canEdit) { '' } else { 'Locked' }
    }
}

function Set-PanelHeader($Title, $Phase, $Palette, [int]$Width) {
    $timeline.BackColor = $Palette.surface
    $header.BackColor = $Palette.masthead
    $header.ForeColor = $timelineHeading.ForeColor = $publicLinks.ForeColor = $Palette.'on-masthead'
    $publicLinks.BackColor = $header.BackColor
    $publicLinks.FlatAppearance.MouseOverBackColor = $Palette.masthead
    $showLinks = $Phase -eq 'running' -and -not $ui.transition
    $publicLinks.Enabled = $publicLinks.Visible = $showLinks
    $small = $Width -lt 810
    $lamp = if ($ui.transition) { if ($ui.transition.action -eq 'start') { 'Starting' } else { 'Stopping' } }
        elseif ($Phase -in 'stopped','complete') { 'Server off' }
        elseif ($Phase -eq 'running' -and $ui.status.fresh) { 'Server on' }
        elseif ($Phase -in 'recovery','interrupted') { 'Check server' }
        else { 'Checking' }
    $glyph = if ($lamp -eq 'Server on') { [char]0x25CF } else { [char]0x25CB }
    $serverLamp.Text = "$glyph  $lamp"
    $serverLamp.AccessibleName = $lamp
    $serverLamp.ForeColor = if ($lamp -eq 'Server on' -and -not [Windows.Forms.SystemInformation]::HighContrast) {
        [Drawing.ColorTranslator]::FromHtml('#9CE8C0')
    } else { $header.ForeColor }
    $brand.Visible = $null -ne $brand.Image -and $Width -ge 268
    Set-BoothBounds $brand 12 13 ([Math]::Min(148, [Math]::Max(1, $Width - 176))) 34
    $linkWidth = if ($showLinks) { [Math]::Min(145,[int]($Width / 2)) } else { 0 }
    $lampX = if ($small) { [Math]::Max(8,$Width - 157) } else { $Width - 320 }
    Set-BoothBounds $serverLamp $lampX 6 ($Width - $lampX) 48
    $left = if ($small) { 10 } else { 190 }
    $top = if ($small) { 60 } else { 4 }
    $space = if ($small) { $Width - $linkWidth - 14 } else { $lampX - $left - 8 }
    $height = [Math]::Max(52, (Measure-PanelText $Title $timelineHeading.Font $space))
    $timelineHeading.Text = $Title
    Set-BoothBounds $timelineHeading $left $top $space $height
    if ($showLinks) {
        Set-BoothBounds $publicLinks ($Width - $linkWidth) $top $linkWidth $height
        if (-not $small) { $serverLamp.Width = [int](($Width - $lampX - $linkWidth) * $boothScale) }
    }
    Set-BoothBounds $header 0 0 $Width ($top + $height + 4)
    return $top + $height + 24
}

function Set-PanelButton($Button, $Caption, $Action, [bool]$Strong, [int]$Width) {
    $Button.SurfaceColor = $card.BackColor
    $Button.Visible = [bool]$Caption
    $Button.Tag = $Action
    $Button.Text = $Button.AccessibleName = [string]$Caption
    $Button.Enabled = $Action -ne 'locked' -and (-not $busy -or $Action -in 'admin','local','report','details','guide','recordings')
    $Button.Symbol = switch ($Action) {
        'locked' { 'lock' }
        { $_ -in 'start','cancel_start','close_day','skip_ku2' } { 'power' }
        { $_ -in 'admin','local' } { 'admin' }
        default { '' }
    }
    $Button.AccessibleDescription = switch ($Action) {
        'skip_ku2' { $skipHint.Text }
        'locked' { 'End the active session in Admin. Wait for confirmed status before shutdown.' }
        'cancel_start' { 'Stop hosting and return to step 1 without finishing a service.' }
        'start' { 'Start hosting the three websites. Captions start separately in Admin.' }
        default { '' }
    }
    $points = if ($Strong -and $Width -ge 340) { 18 } elseif ($Width -ge 300) { 15 } else { 13 }
    $Button.Font = $form.Typeface('Segoe UI Semibold', $points)
    if ([Windows.Forms.SystemInformation]::HighContrast) {
        $Button.BackColor = if ($Strong) { $palette.primary } else { $palette.surface }
        $Button.ForeColor = if ($Strong) { $palette.'on-primary' } else { $palette.text }
        $Button.FlatAppearance.BorderColor = $Button.ForeColor
    } elseif ($Action -in 'cancel_start','skip_ku2' -or ($Action -eq 'close_day' -and -not $Strong)) {
        Set-StopButtonStyle $Button $palette
    } else {
        $fill, $ink, $border = if ($Strong) {
            if ($dark) { '#A8D3FE','#102B46','#A8D3FE' } else { '#1D4C78','#FFFFFF','#1D4C78' }
        } elseif ($dark) { '#244561','#C6E3FF','#8BC0F2' } else { '#D8EBFF','#18436C','#4277AA' }
        $Button.BackColor = [Drawing.ColorTranslator]::FromHtml($fill)
        $Button.ForeColor = [Drawing.ColorTranslator]::FromHtml($ink)
        $Button.FlatAppearance.BorderColor = [Drawing.ColorTranslator]::FromHtml($border)
    }
    if (-not $Caption) { return 0 }
    return (Measure-PanelText $Caption $Button.Font ($Width - 50)) + 20
}

function Set-PanelActions([int]$Y) {
    # The server owns the left slot and Admin the right, independent of
    # emphasis. Stack in the same order on a narrow or high-DPI display.
    $on = $phase -eq 'running'
    $startScreen = $phase -eq 'stopped' -and $mainAction -eq 'start'
    $paired = $on -or $startScreen -or $phase -eq 'complete'
    $columns = $paired -and $controlWidth -ge 600
    $gap = 22
    $width = if ($columns) { [int][Math]::Floor(($controlWidth - $gap) / 2) } else { $controlWidth }
    $mainHeight = Set-PanelButton $primary $main $mainAction $true $width
    $secondHeight = Set-PanelButton $secondary $second $secondAction $false $width
    $primary.TabIndex = 0
    $secondary.TabIndex = 1
    $secondary.TabStop = $secondary.Enabled
    $startHint.Visible = $startScreen
    $skipHint.Visible = $on -and $secondAction -eq 'skip_ku2'
    if ($paired) {
        $left, $right = if ($mainAction -eq 'admin') { $secondary,$primary } else { $primary,$secondary }
        if ($startScreen) { $right = $startHint }
        if ($on -and -not $ui.status.fresh) {
            $left.Enabled = $false
            $left.Symbol = 'lock'
            $left.AccessibleDescription = 'Checking current service status. Shutdown is locked.'
        }
        $height = [Math]::Max(82,[Math]::Max($mainHeight,$secondHeight))
        if ($startScreen) { $height = [Math]::Max($height, (Measure-PanelText $startHint.Text $startHint.Font $width)) }
        Set-BoothBounds $left $controlX $Y $width $height
        $rightX = if ($columns) { $controlX + $width + $gap } else { $controlX }
        $rightY = if ($columns) { $Y } else { $Y + $height + 10 }
        Set-BoothBounds $right $rightX $rightY $width $height
        $Y = $rightY + $height + 5
        # Reserve space in every stage so a change of service never moves
        # the buttons or their indicators when the KU2 exception appears.
        $hintHeight = Measure-PanelText $skipHint.Text $skipHint.Font $width
        Set-BoothBounds $skipHint $controlX $Y $width $hintHeight
        if (-not $columns) {
            Set-BoothBounds $skipHint $controlX ($rightY - 5) $width $hintHeight
            Set-BoothBounds $right $rightX ($rightY + $hintHeight) $width $height
        }
        $Y += $hintHeight
    } else {
        foreach ($item in @(@($primary,$mainHeight),@($secondary,$secondHeight))) {
            if (-not $item[1]) { continue }
            $h = [Math]::Max(55,$item[1])
            Set-BoothBounds $item[0] $controlX $Y $width $h
            $Y += $h + 9
        }
    }

    $routes = $ui.status.routes.admin
    $local = if ($on -and $routes.public -ne 'ready' -and $routes.local -eq 'ready') { 'Open local Admin Dashboard' }
    $emergency = $on -and $protected -and $ui.status.fresh -and $routes.local -eq 'unavailable' -and
        $routes.public -match '^(unavailable|origin unavailable|tunnel unavailable)'
    $recovery = if ($emergency) { 'Review emergency stop...' } elseif ($routeFailures) { 'Retry connection' }
    $recoveryAction = if ($emergency) { 'emergency' } else { 'routes' }
    foreach ($entry in @(@($openLocal,$local,'local'), @($alternate,$third,$thirdAction), @($recoveryLink,$recovery,$recoveryAction))) {
        $button,$label,$command = $entry
        $h = Set-PanelButton $button $label $command $false $controlWidth
        if ($h) {
            $h = [Math]::Max(50,$h)
            Set-BoothBounds $button $controlX $Y $controlWidth $h
            $Y += $h + 10
        }
    }
    return $Y + 10
}

function Set-Indicators([int]$Y) {
    $items = @()
    $running = $phase -eq 'running'
    $ready = $phase -eq 'stopped' -and $setup.complete
    if ($running) {
        $audio = switch ($state.input.signal) {
            'moving' { 'Signal detected' }
            'quiet' { 'No signal' }
            default { 'Input unavailable' }
        }
        $captions = if ($state.state -eq 'ended' -and $current -eq ($stages.Count - 1)) { 'Ended' }
            elseif ($state.state -eq 'standby' -or ($state.state -eq 'ended' -and $current -eq 3)) { 'Standby' }
            elseif ($state.captions.caption_state) { Format-PanelStatus $state.captions.caption_state }
            else { 'Checking' }
        $record = $outcomes | Where-Object { $_.service_id -eq $state.service_id } | Select-Object -First 1
        $result = if ($record) { Get-RecordingResult $record } elseif ($protected) { 'Checking' } else { 'Standby' }
        if ($record -and $result -eq 'Saving') { $result = "Saving $($record.service_name)" }
        if ($record -and $result -eq 'Saved') { $result = "$($record.service_name) saved" }
        $items = @(
            @('Audio input',$audio,($audio -eq 'Signal detected'),($audio -ne 'Signal detected')),
            @('Captions',$captions,($captions -eq 'Live'),($captions -eq 'Reconnecting')),
            @('Recording',$result,($record.state -in 'ready','recording'),($record.state -in 'failed','recoverable'))
        )
    } elseif ($ready) {
        $items += ,@('Server setup','Checks passed',$true,$false)
    } elseif ($phase -eq 'complete') {
        foreach ($outcome in $outcomes | Select-Object -Last 2) {
            $items += ,@("$($outcome.service_name) recording",(Get-RecordingResult $outcome),($outcome.state -eq 'ready'),$false)
        }
        if ($ui.status.completed_command -eq 'skip_ku2') { $items += ,@('KU2','Skipped',$false,$false) }
    }
    $toggle = $running -or $ready -or $phase -eq 'complete'
    $detailsToggle.Visible = $toggle
    $indicators.Visible = $items.Count -gt 0
    if (-not $toggle) { return $Y }
    $detailsToggle.Text = 'Details'
    $detailsToggle.AccessibleName = if ($ui.detailsOpen) { 'Details, expanded' } else { 'Details, collapsed' }
    $detailsToggle.Symbol = if ($ui.detailsOpen) { 'details-open' } else { 'details-closed' }
    $detailsToggle.BackColor = $detailsToggle.FlatAppearance.BorderColor = $palette.surface
    $detailsToggle.ForeColor = $palette.link
    $stack = $availableWidth -lt 660
    $width = if ($stack) { $availableWidth } else { $availableWidth - 142 }
    $cell = if ($stack) { $width } else { [int][Math]::Floor($width / 3) }
    $height = 0
    for ($i = 0; $i -lt 3; $i++) {
        $key = $indicatorList[$i].key
        $value = $indicatorList[$i].value
        $key.Visible = $value.Visible = $i -lt $items.Count
        if ($i -ge $items.Count) { continue }
        $label, $text, $good, $bad = $items[$i]
        $x = if ($stack) { 6 } else { 12 + $i * $cell }
        $top = if ($stack) { $height } else { 0 }
        $key.ForeColor = $palette.secondary
        $value.ForeColor = if ($running -and -not $ui.status.fresh) { $palette.secondary }
            elseif ($bad) { $palette.fault } elseif ($good) { $palette.live } else { $palette.text }
        $top += Set-PanelLabel $key $label $x $top ($cell - 20)
        $top += Set-PanelLabel $value $text $x $top ($cell - 20)
        $height = [Math]::Max($height, $top + 6)
    }
    Set-BoothBounds $indicators 16 $Y $width $height
    $toggleX = if ($stack) { 16 } else { 16 + $width }
    $toggleY = if ($stack) { $Y + $height } else { $Y }
    Set-BoothBounds $detailsToggle $toggleX $toggleY 140 50
    return [Math]::Max($Y + $height,$toggleY + 50) + 12
}
