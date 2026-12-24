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
    if ($canEdit -and $archiveMenu -and (Test-ArchiveRequest)) {
        $archiveMenu.Enabled = $false
        $archiveMenu.AccessibleDescription = 'Wait for archive sync before changing the settings.'
        $archiveMenu.ShortcutKeyDisplayString = 'Sync in progress'
    }
}

function Set-CenteredLink($Link, $X, $Y, $Width, $Height) {
    $size = $Link.PreferredSize
    $Link.Left = $form.Pixels($X) + [int](($form.Pixels($Width) - $size.Width) / 2)
    $Link.Top = $form.Pixels($Y) + [int](($form.Pixels($Height) - $size.Height) / 2)
}

function Set-PanelHeader($Title, $Phase, $Palette, [int]$Width) {
    $timeline.BackColor = $Palette.surface
    $header.BackColor = $Palette.masthead
    $header.ForeColor = $timelineHeading.ForeColor = $publicLinks.ForeColor = $Palette.'on-masthead'
    $publicLinks.BackColor = $header.BackColor
    $showLinks = $Phase -eq 'running' -and -not $ui.transition
    $publicLinks.Enabled = $publicLinks.Visible = $showLinks
    $small = $Width -lt 780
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
    $serverLamp.Font = $form.Typeface('Segoe UI Semibold', $(if ($small) { 11 } else { 13 }))
    $publicLinks.Font = $form.Typeface('Segoe UI Semibold', $(if ($small) { 11 } else { 12 }))
    $publicLinks.LinkColor = $publicLinks.ActiveLinkColor = $publicLinks.VisitedLinkColor = $header.ForeColor
    $timelineHeading.Font = $form.Typeface('Segoe UI Semibold', $(if ($small) { 11 } else { 14 }))
    $timelineHeading.AccessibleName = $Title
    $timelineHeading.AutoEllipsis = $true
    $timelineHeading.Text = if ($Width -lt 505) { ($Title -split '   /   ')[-1] } else { $Title }
    $brand.Visible = $null -ne $brand.Image
    # Reserve the two right-hand slots even while the link is unavailable.
    if ($Width -lt 688) {
        $h = 72
        Set-BoothBounds $brand 12 6 125 30
        Set-BoothBounds $timelineHeading 151 4 ($Width - 158) 32
        Set-CenteredLink $publicLinks 3 36 144 32
        Set-BoothBounds $serverLamp ($Width - 160) 36 148 32
    } else {
        $h = 52
        $lampWidth = if ($small) { 135 } else { 162 }
        $linkX = $Width - $lampWidth - 172
        $left = if ($small) { 154 } else { 182 }
        Set-BoothBounds $brand 12 10 ($left - 34) 32
        Set-BoothBounds $timelineHeading $left 2 ($linkX - $left) 48
        Set-CenteredLink $publicLinks $linkX 2 156 48
        Set-BoothBounds $serverLamp ($Width - $lampWidth - 16) 2 $lampWidth 48
    }
    Set-BoothBounds $header 0 0 $Width $h
    return $h + 10
}

function Switch-PanelDetails {
    $ui.detailsPage = 0
    $ui.archivePage = $null
    $request = if ($form.DetailsOpen) { 0 } else { $ui.detailsRequest }
    $form.SetDetailsHeight($request)
    Show-Status
}

function Set-PanelFrame {
    # Only the available client area determines these edges. Never derive a
    # button position from the length of a status, error or progress message.
    $timelineHeight = Set-Timeline $stages $workflow $current $servicePosition $palette $availableWidth
    Set-BoothBounds $timeline 16 0 $availableWidth $timelineHeight
    $top = $timelineHeight + 6
    $indicatorHeight = if ($narrow) { 68 } else { 54 }
    # At narrow widths stack the archive above the indicators. Reserve this
    # space for every state, even while there is nothing to send.
    $archiveHeight = if ($narrow -and $ui.status.archive.enabled) { 60 } else { 0 }
    $footer = $viewHeight - $indicatorHeight - $archiveHeight - 5
    return @{
        top = $top
        height = $footer - $top
        # Keep the heading and actions grouped in a maximized window.
        centerInset = [Math]::Max(0, [int](($footer - $top - 380) / 2))
        inset = if ($narrow) { 12 } else { 22 }
        footer = $footer
        indicatorHeight = $indicatorHeight
        archiveHeight = $archiveHeight
    }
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
    $points = if ($narrow) { 13 } elseif ($Strong -and $Width -ge 340) { 18 } elseif ($Width -ge 300) { 15 } else { 13 }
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
}

function Set-PanelActions {
    $on = $phase -eq 'running'
    $startScreen = $phase -eq 'stopped' -and $mainAction -eq 'start'
    $paired = $on -or $startScreen -or [bool]$second
    $gap = 18
    $width = if ($paired -and -not $narrow) { [int][Math]::Floor(($controlWidth - $gap) / 2) } else { $controlWidth }
    $height = if ($frame.archiveHeight) { 44 } elseif ($narrow) { 53 } else { [Math]::Min(96, [int]($frame.height * 0.29)) }
    $extraY = $frame.footer - $frame.centerInset - $(if ($frame.archiveHeight) { 49 } elseif ($narrow) { 59 } else { 52 })
    $y = $extraY - 5 - $height
    if ($narrow) { $y -= $height + 7 }
    Set-PanelButton $primary $main $mainAction $true $width
    Set-PanelButton $secondary $second $secondAction $false $width
    $primary.TabIndex = 0
    $secondary.TabIndex = 1
    $secondary.TabStop = $secondary.Enabled
    $startHint.Visible = $startScreen
    $startHint.Font = $form.Typeface('Segoe UI', $(if ($narrow) { 11 } else { 14 }))
    $hasSkip = $on -and $secondAction -eq 'skip_ku2'
    $skipHint.Visible = $hasSkip
    $skipHint.Font = $form.Typeface('Segoe UI', $(if ($narrow) { 10 } else { 12 }))

    # Preserve the position of server and Admin even as their priorities swap.
    $left, $right = if ($mainAction -eq 'admin') { $secondary,$primary } else { $primary,$secondary }
    if ($startScreen) { $right = $startHint }
    if ($on -and -not $ui.status.fresh) {
        $left.Enabled = $false
        $left.Symbol = 'lock'
        $left.AccessibleDescription = 'Checking current service status. Shutdown is locked.'
    }
    Set-BoothBounds $left $controlX $y $width $height
    if ($paired) {
        if ($narrow) { Set-BoothBounds $right $controlX ($y + $height + 7) $width $height }
        else { Set-BoothBounds $right ($controlX + $width + $gap) $y $width $height }
    }

    $routes = $ui.status.routes.admin
    $local = if ($on -and $routes.public -ne 'ready' -and $routes.local -eq 'ready') { 'Open local Admin Dashboard' }
    $emergency = $on -and $protected -and $ui.status.fresh -and $routes.local -eq 'unavailable' -and
        $routes.public -match '^(unavailable|origin unavailable|tunnel unavailable)'
    $recovery = if ($emergency) { 'Review emergency stop...' } elseif ($routeFailures) { 'Retry connection' }
    $recoveryAction = if ($emergency) { 'emergency' } else { 'routes' }
    $extra = @()
    if ($hasSkip) { $extra += $skipHint }
    foreach ($entry in @(@($openLocal,$local,'local'), @($alternate,$third,$thirdAction), @($recoveryLink,$recovery,$recoveryAction))) {
        $button,$label,$command = $entry
        Set-PanelButton $button $label $command $false $controlWidth
        if ($label) { $extra += $button }
    }
    if ($extra.Count) {
        $cell = [int][Math]::Floor(($controlWidth + 6) / $extra.Count)
        for ($i = 0; $i -lt $extra.Count; $i++) {
            $item = $extra[$i]
            $w = [Math]::Min($width, $cell - 6)
            if ($hasSkip -and $narrow -and $extra.Count -ge 3 -and $i -eq 0) {
                $skipHint.Font = $form.Typeface('Segoe UI', 9)
            }
            # Keep the full action in the accessible name on very narrow screens.
            if ($w -lt 200 -and $item -eq $openLocal) {
                $item.Text = 'Local Admin'
                $item.Symbol = ''
            }
            if ($w -lt 120 -and $item -eq $recoveryLink -and $recoveryAction -eq 'routes') {
                $item.Text = 'Retry sites'
            }
            if ($item -ne $skipHint) {
                $item.Font = $form.Typeface('Segoe UI Semibold', $(if ($w -lt 170) { 9 } else { 11 }))
            }
            Set-BoothBounds $item ($controlX + $i * $cell) $extraY $w ($frame.footer - $frame.centerInset - $extraY - 7)
        }
    }
    return $y
}

function Set-PanelInstructions([int]$ActionY) {
    $alerts = [bool]($feedback.Text -or $routeFeedback.Text)
    $size = if ($narrow -and $alerts) { 13 } elseif ($narrow) { 17 } elseif ($controlWidth -lt 810 -or $alerts) { 23 } else { 29 }
    $statusHeading.Font = $form.Typeface('Segoe UI Semibold', $size)
    $instruction.Font = $form.Typeface('Segoe UI', $(if ($narrow) { 11 } elseif ($alerts) { 12 } else { 15 }))
    $feedback.Font = $form.Typeface('Segoe UI', $(if ($narrow) { 10 } else { 12 }))
    $statusHeading.Text = $head
    $instruction.Text = $next
    $top = $frame.top + $frame.centerInset + $(if ($alerts -or $narrow) { 8 } else { 16 })
    $room = $ActionY - $top - 6
    $labels = @($statusHeading,$instruction,$feedback,$routeFeedback)
    $heights = foreach ($label in $labels) { Measure-PanelText $label.Text $label.Font $controlWidth }
    # Keep urgent notices above the actions. Long messages remain available
    # in full via the native label tooltip and accessibility text.
    $excess = ($heights | Measure-Object -Sum).Sum - $room
    foreach ($i in 1,0,3,2) {
        if ($excess -le 0) { break }
        $min = if ($i -eq 1) { 0 } else { [int][Math]::Ceiling($labels[$i].Font.Height / $boothScale) + 2 }
        $cut = [Math]::Min([int]$excess,[Math]::Max(0, $heights[$i] - $min))
        $heights[$i] -= $cut
        $excess -= $cut
    }
    for ($i = 0; $i -lt $labels.Count; $i++) {
        $label = $labels[$i]
        $label.Visible = $heights[$i] -gt 0
        $label.AutoEllipsis = $true
        Set-BoothBounds $label $controlX $top $controlWidth $heights[$i]
        $top += $heights[$i]
    }
}

function Get-ArchiveDisplay($Archive, [switch]$Checking) {
    $count = [int]$Archive.total
    $done = [int]$Archive.confirmed
    $divider = [char]0x00B7
    $state = if ($Checking) { 'checking' } else { $Archive.state }
    $mark, $text = switch ($state) {
        'empty'       { 'pending', 'Nothing to sync' }
        'pending'     {
            $units = if ($count -eq 1) { 'service' } else { 'services' }
            'pending', "Pending $divider $count $units"
        }
        'partial'     { 'pending', "Partly synced $divider $done of $count" }
        'unconfirmed' { 'pending', 'Confirmation pending' }
        'checking'    { 'checking', "Checking$([char]0x2026)" }
        'syncing'     { 'checking', "Syncing $divider $done of $count" }
        'synced'      { 'passed', 'Synced' }
        default       { 'failed', 'Needs attention' }
    }
    if ($state -eq 'pending' -and $phase -eq 'running' -and -not $Archive.last_synced) {
        $text = 'First backup pending'
    }
    $scope = [string]$Archive.scope
    if ($state -eq 'partial' -and $Archive.service_date -and $count - $done -eq 1) {
        $pending = @($Archive.details | Where-Object { $_.result -eq 'Pending' })
        if ($pending.Count -eq 1 -and $pending[0].name -and $pending[0].name.StartsWith("$($Archive.service_date) ")) {
            $scope = $pending[0].name.Substring($Archive.service_date.Length + 1) + ' pending'
        }
    }
    $day = [DateTime]::MinValue
    if ([DateTime]::TryParse($Archive.service_date, [ref]$day)) {
        $date = $day.ToString('d MMM', [cultureinfo]::InvariantCulture)
        $scope = if ($scope -match '^\d+ days$') { "$scope from $date" } else { "$date $scope" }
    }
    if (-not $scope) { $scope = 'Online archive' }
    if ($state -eq 'unconfirmed' -and $done) { $scope += " ($done of $count)" }
    $stamp = Format-ArchiveTime $Archive.last_synced
    if ($state -eq 'checking' -and -not $Archive.target) { $stamp = 'Reading saved status...' }
    elseif (-not $stamp) { $stamp = 'No confirmed sync yet' }
    elseif ($state -ne 'synced') { $stamp = "Last synced $stamp" }
    return @{ mark = $mark; text = $text; scope = $scope; stamp = $stamp }
}

function Set-ArchiveFooter([int]$X, [int]$Y, [int]$Width) {
    $archive = $ui.status.archive
    $checking = $ui.syncUncertain -or $ui.archiveRequest -or $ui.job.action -eq 'sync_archive'
    $display = Get-ArchiveDisplay $archive -Checking:$checking
    $line = if ($narrow) { 20 } else { 18 }
    $buttonWidth = 112
    $labelWidth = $Width - $buttonWidth - 8
    $archiveState.Font = $form.Typeface('Segoe UI Semibold', 10)
    $archiveScope.Font = $archiveTime.Font = $form.Typeface('Segoe UI', 9)
    $archiveScope.ForeColor = $archiveTime.ForeColor = $palette.secondary
    Set-BoothCheck $archiveState $display.mark $display.text -Dark:($palette.surface.GetBrightness() -lt 0.5)
    $archiveState.AccessibleName = "Archive. $($display.text)"
    $archiveScope.Text = $display.scope
    $archiveTime.Text = $display.stamp
    Set-BoothBounds $archiveState $X $Y $labelWidth $line
    Set-BoothBounds $archiveScope $X ($Y + $line) $labelWidth $line
    Set-BoothBounds $archiveTime $X ($Y + 2 * $line) $labelWidth $line
    $description = "$($display.text). $($display.scope). $($display.stamp)."
    if ($phase -eq 'running') { $description += ' Live backups run separately. Sync after shutdown.' }
    $changed = $description -cne $archiveButton.AccessibleDescription
    $archiveButton.Text = $archiveButton.AccessibleName = 'Sync archive'
    $archiveButton.Tag = $archive.target
    $archiveButton.Enabled = Test-ArchiveReady $archive.target
    $archiveButton.AccessibleDescription = $description
    $archiveButton.Font = $form.Typeface('Segoe UI Semibold', 10)
    $archiveButton.BackColor = $archiveButton.SurfaceColor = $palette.surface
    $archiveButton.ForeColor = $archiveButton.FlatAppearance.BorderColor = $palette.link
    Set-BoothBounds $archiveButton ($X + $labelWidth + 4) ($Y + 5) $buttonWidth 44
    if ($changed -and $archiveState.IsHandleCreated) {
        $accessible = $archiveState.AccessibilityObject
        if ($accessible.PSObject.Methods['RaiseAutomationNotification']) {
            [void]$accessible.RaiseAutomationNotification('Other','MostRecent',"Archive. $description")
        }
    }
}

# The controller supplies display names in receipt order, prefixed with the
# service date. Keep duplicates and custom service names. A normal day fits
# KU1, KU2 and the handoff. Extra services continue on the same date.
function Get-ArchivePages($Archive) {
    if (-not $Archive.enabled) { return }
    $days = [ordered]@{}
    foreach ($entry in $Archive.details) {
        $name = [string]$entry.name
        $date = ''
        if ($name -match '^([0-9]{4}-[0-9]{2}-[0-9]{2}) (.+)$') {
            $date = $Matches[1]
            $name = $Matches[2]
        }
        if (-not $days.Contains($date)) { $days[$date] = [Collections.Generic.List[object]]::new() }
        $days[$date].Add(@{ name = $name; result = $entry.result })
    }
    foreach ($date in $days.Keys) {
        $items = $days[$date]
        $day = [DateTime]::MinValue
        $culture = [cultureinfo]::InvariantCulture
        $title = 'Archive'
        if ([DateTime]::TryParseExact($date, 'yyyy-MM-dd', $culture, 'None', [ref]$day)) {
            $title += " $([char]0x00B7) " + $day.ToString('d MMM yyyy', $culture)
        } elseif ($date) { $title += " $date" }
        for ($i = 0; $i -lt $items.Count; $i += 3) {
            @{ id = "$date/$i"; title = $title; items = $items.GetRange($i, [Math]::Min(3, $items.Count - $i)) }
        }
    }
}

function New-PanelPager($Parent, $Subject) {
    $prev = [Harmoni.ActionButton]::new()
    $next = [Harmoni.ActionButton]::new()
    $label = [Windows.Forms.Label]::new()
    $label.TextAlign = 'MiddleCenter'
    $prev.Text = [char]0x2039
    $next.Text = [char]0x203A
    $prev.AccessibleName = "Previous $Subject"
    $next.AccessibleName = "Next $Subject"
    $Parent.Controls.AddRange(@($prev,$label,$next))
    return @{ prev = $prev; next = $next; label = $label }
}

function Set-PanelPager($Pager, [int]$Index, [int]$Count, [int]$Right, [int]$Top, [int]$Size, [string]$Scope = 'Checks') {
    $prev, $label, $next = $Pager.prev, $Pager.label, $Pager.next
    # Disabling a focused arrow otherwise lets WinForms move focus to a
    # different action. Never take focus from elsewhere during a refresh.
    $focused = $prev.Focused -or $next.Focused
    if ($focused -and $Count -le 1) { [void]$detailsToggle.Focus() }
    $prev.Visible = $label.Visible = $next.Visible = $Count -gt 1
    if ($Count -le 1) { return }
    $label.Text = if ($Count -gt 9) { "$($Index + 1)/$Count" } else { "$($Index + 1) / $Count" }
    $label.AccessibleName = "$Scope, page $($Index + 1) of $Count"
    $prev.AccessibleDescription = $next.AccessibleDescription = $label.AccessibleName
    $label.Font = $form.Typeface('Segoe UI Semibold', $(if ($Count -gt 9) { 9 } else { 10 }))
    $label.ForeColor = $palette.text
    if ($Index -gt 0) { $prev.Enabled = $true }
    if ($Index -lt $Count - 1) { $next.Enabled = $true }
    if ($Index -eq 0) {
        if ($prev.Focused) { [void]$next.Focus() }
        $prev.Enabled = $false
    } elseif ($Index -eq $Count - 1) {
        if ($next.Focused) { [void]$prev.Focus() }
        $next.Enabled = $false
    }
    foreach ($button in $prev,$next) {
        $button.ScaleFactor = $boothScale
        $button.Font = $form.Typeface('Segoe UI Semibold', 14)
        $button.BackColor = $palette.field
        $button.ForeColor = $button.FlatAppearance.BorderColor = $palette.link
    }
    Set-BoothBounds $prev ($Right - 110) $Top $Size $Size
    Set-BoothBounds $label ($Right - 110 + $Size) $Top (110 - 2 * $Size) $Size
    Set-BoothBounds $next ($Right - $Size) $Top $Size $Size
}

function Set-ArchiveStrip($Pages, [int]$Width, [int]$Top, [int]$Height) {
    $archiveStrip.Visible = $Height -gt 0
    if (-not $Height) { return }
    # Track the date itself, not its old index, as confirmed days drop out.
    $index = [Math]::Max(0, [array]::IndexOf([array]$Pages.id, $ui.archivePage))
    $page = $Pages[$index]
    $ui.archivePage = $page.id
    $archiveStrip.BackColor = if ([Windows.Forms.SystemInformation]::HighContrast) { $palette.field }
        elseif ($palette.field.GetBrightness() -lt 0.5) { $palette.surface }
        else { [Drawing.ColorTranslator]::FromHtml('#EDF4FA') }
    Set-BoothBounds $archiveStrip 0 $Top $Width $Height
    $archiveTitle.Text = $page.title
    $archiveTitle.ForeColor = $palette.link
    $archiveTitle.Font = $form.Typeface('Segoe UI Semibold', 10)
    $right = $Width - 10
    $inline = $Height -eq 44
    $heading = if ($inline) { 44 } else { 38 }
    Set-PanelPager $archivePager $index $Pages.Count $right (($heading - 32) / 2) 32 $page.title
    if ($Pages.Count -gt 1) {
        $archivePager.prev.Tag = if ($index -gt 0) { $Pages[$index - 1].id }
        $archivePager.next.Tag = if ($index + 1 -lt $Pages.Count) { $Pages[$index + 1].id }
        $right -= 116
    }
    $left = if ($inline) { 210 } else { 10 }
    Set-BoothBounds $archiveTitle 10 0 $(if ($inline) { 196 } else { $right - 10 }) $heading
    $stack = $Width -lt 650
    $y = if ($inline) { 0 } else { $heading }
    $h = if ($stack) { 22 } else { 44 }
    if (-not $inline) { $right = $Width - 10 }
    # Give the last entry extra room for the handoff confirmation.
    $cell = [int][Math]::Floor(($right - $left - 70) / $page.items.Count)
    for ($i = 0; $i -lt $archiveCells.Count; $i++) {
        $key, $value = $archiveCells[$i].key, $archiveCells[$i].value
        $key.Visible = $value.Visible = $i -lt $page.items.Count
        if ($i -ge $page.items.Count) { continue }
        $item = $page.items[$i]
        $key.Text = $item.name
        $key.ForeColor = $palette.text
        $key.Font = $value.Font = $archiveTitle.Font
        $mark, $ink = switch ($item.result) {
            'Synced'          { 0x25CF, $palette.live }
            'Needs attention' { 0x2717, $palette.fault }
            default           { 0x25CB, $palette.caution }
        }
        $value.Text = "$([char]$mark)  $($item.result)"
        $value.ForeColor = $ink
        $value.AccessibleName = "$($item.name). $($item.result)"
        $end = if ($stack -or $i -eq $page.items.Count - 1) { $right } else { $left + $cell }
        $labelWidth = if ($stack) { $end - $left - 182 }
            elseif ($item.name -in 'KU1','KU2') { 42 }
            elseif ($item.name -eq 'Handoff') { 74 }
            else { [Math]::Max(64, [int](($end - $left) * 0.46)) }
        Set-BoothBounds $key $left $y $labelWidth $h
        Set-BoothBounds $value ($left + $labelWidth) $y ($end - $left - $labelWidth - 3) $h
        if ($stack) { $y += $h } else { $left = $end }
    }
}

function Set-PanelFooter($Rows, [string]$Stamp = '') {
    if (-not $Rows.Count) { $Rows = @(@{ name = 'Host'; result = $phase }) }
    $items = @()
    $running = $phase -eq 'running'
    $ready = $phase -eq 'stopped' -and $setup.complete -and $setup.canStart
    if ($ui.transition) {
        $items += ,@('Server',$Rows[0].result,$false,$false)
    } elseif ($running) {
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
    if (-not $items.Count) {
        $label = if ($phase -eq 'stopped') { 'Server setup' } else { 'Server' }
        $text = if ($phase -eq 'stopped') { 'Checks pending' }
            elseif ($phase -in 'interrupted','recovery') { 'Needs attention' }
            elseif ($phase -eq 'complete') { 'Stopped' }
            else { Format-PanelStatus $phase }
        $items += ,@($label,$text,$false,($phase -in 'interrupted','recovery'))
    }
    $rail = if ($narrow) { 110 } else { 142 }
    $width = $availableWidth - $rail
    $archive = $ui.status.archive
    $y = $frame.footer + $frame.archiveHeight
    $indicatorWidth = $width
    foreach ($control in $archiveButton,$archiveState,$archiveScope,$archiveTime) {
        $control.Visible = [bool]$archive.enabled
    }
    if ($archive.enabled) {
        if ($narrow) { Set-ArchiveFooter 16 $frame.footer $availableWidth }
        else {
            $archiveWidth = if ($width -lt 790) { 334 } else { 370 }
            $indicatorWidth -= $archiveWidth
            Set-ArchiveFooter (16 + $indicatorWidth) $y $archiveWidth
        }
        if ($running -and $archive.message -notlike 'Live backups run separately*') {
            $Rows += @{ name = 'Archive'; result = 'Live backups run separately. Sync after shutdown.'; informational = $true }
        }
        if ($archive.message) {
            $Rows += @{ name = 'Archive'; result = $archive.message; informational = $true; issue = ($archive.state -eq 'attention') }
        }
    }
    $detailsToggle.Text = 'Details'
    $detailsToggle.AccessibleName = if ($form.DetailsOpen) { 'Details, expanded' } else { 'Details, collapsed' }
    $detailsToggle.Symbol = if ($form.DetailsOpen) { 'details-open' } else { 'details-closed' }
    $detailsToggle.BackColor = $detailsToggle.SurfaceColor = $detailsToggle.FlatAppearance.BorderColor = $palette.surface
    $detailsToggle.ForeColor = $palette.link
    $detailsToggle.Font = $form.Typeface('Segoe UI Semibold', $(if ($narrow) { 10 } else { 13 }))
    $height = $frame.indicatorHeight
    $cell = [int][Math]::Floor($indicatorWidth / $items.Count)
    Set-BoothBounds $indicators 16 $Y $indicatorWidth $height
    Set-BoothBounds $detailsToggle (16 + $width) ($Y + 5) $rail 48
    for ($i = 0; $i -lt 3; $i++) {
        $key = $indicatorList[$i].key
        $value = $indicatorList[$i].value
        $key.Visible = $value.Visible = $i -lt $items.Count
        if ($i -ge $items.Count) { continue }
        $label, $text, $good, $bad = $items[$i]
        $key.ForeColor = $palette.secondary
        $value.ForeColor = if ($running -and -not $ui.status.fresh) { $palette.secondary }
            elseif ($bad) { $palette.fault } elseif ($good) { $palette.live } else { $palette.text }
        $key.Text = $label
        $value.Text = $text
        $key.AutoEllipsis = $value.AutoEllipsis = $true
        $key.Font = $form.Typeface('Segoe UI', $(if ($narrow) { 10 } else { 11 }))
        $value.Font = $form.Typeface('Segoe UI Semibold', $(if ($narrow) { 10 } else { 13 }))
        if ($cell -lt 145) {
            $key.TextAlign = $value.TextAlign = 'MiddleLeft'
            $split = [int]($indicatorWidth * 0.42)
            $line = if ($narrow) { 21 } else { 18 }
            $offset = if ($narrow) { 3 } else { 0 }
            if (-not $narrow) {
                $key.Font = $form.Typeface('Segoe UI', 9)
                $value.Font = $form.Typeface('Segoe UI Semibold', 9)
            }
            Set-BoothBounds $key 1 ($offset + $i * $line) ($split - 2) $line
            Set-BoothBounds $value $split ($offset + $i * $line) ($indicatorWidth - $split) $line
        } else {
            $key.TextAlign = $value.TextAlign = 'TopLeft'
            $x = 8 + $i * $cell
            Set-BoothBounds $key $x 7 ($cell - 10) 21
            Set-BoothBounds $value $x 28 ($cell - 10) ($height - 28)
        }
    }
    Set-PanelSummary $Rows $palette 16 ($Y + $height + 2) $availableWidth $Stamp
}

function Set-ProgressCard {
    Set-BoothBounds $operation 16 $frame.top $availableWidth $frame.height
    $operation.BackColor = $Palette.field
    $operation.ForeColor = $Palette.text
    $operationTitle.ForeColor = $Palette.link
    $operationTime.ForeColor = $Palette.secondary
    $x = $frame.inset
    $width = $availableWidth - 2 * $x

    # Keep the meter and clock still when the current step wraps or Retry appears.
    $stepHeight = if ($frame.archiveHeight) { 78 } elseif ($narrow) { 108 } else { 86 }
    $noticeHeight = if ($frame.archiveHeight) { 58 } elseif ($narrow) { 80 } else { 56 }
    $top = [int][Math]::Floor(($frame.height - $stepHeight - $noticeHeight - 90) / 2)
    $timeWidth = if ($narrow) { 110 } else { 136 }
    $operationTitle.Text = if ($starting) { 'Starting Harmoni' } else { 'Stopping Harmoni' }
    $operationTitle.Font = $form.Typeface('Segoe UI Semibold', $(if ($narrow) { 12 } else { 16 }))
    $operationTime.Text = 'Elapsed ' + [int][Math]::Floor($elapsed.TotalMinutes) + $elapsed.ToString('\:ss')
    $operationTime.Font = $form.Typeface('Segoe UI', $(if ($narrow) { 10 } else { 11 }))
    Set-BoothBounds $operationTitle $x $top ($width - $timeWidth - 4) 36
    Set-BoothBounds $operationTime ($x + $width - $timeWidth) $top $timeWidth 36

    $stepTop = $top + 39
    $points = if ($narrow) { 20 } else { 24 }
    do {
        $operationStep.Font = $form.Typeface('Segoe UI Semibold', $points)
        $points--
    } while ($points -ge 14 -and (Measure-PanelText $step $operationStep.Font $width) -gt $stepHeight)
    $operationStep.Text = $step
    Set-BoothBounds $operationStep $x $stepTop $width $stepHeight
    $meterTop = $stepTop + $stepHeight + 6
    $operationMeter.Visible = -not $unconfirmed
    Set-BoothBounds $operationMeter $x $meterTop $width 7
    $operationHint.Visible = -not $starting
    $operationHint.Text = 'Keep this PC on.'
    Set-BoothBounds $operationHint $x ($meterTop + 11) $width 30
    $operation.Visible = $true

    $operationDelay.Visible = [bool]$notice
    $operationRetry.Enabled = [bool]$notice -and -not $checking
    if (-not $notice) { return }
    $operationDelay.BackColor = if ([Windows.Forms.SystemInformation]::HighContrast) { $Palette.surface }
        elseif ($Palette.canvas.GetBrightness() -lt 0.5) { [Drawing.Color]::FromArgb(62,50,34) }
        else { [Drawing.Color]::FromArgb(255,243,216) }
    $operationBar.BackColor = $Palette.caution
    $operationMessage.ForeColor = $Palette.caution
    $operationMessage.Font = $form.Typeface('Segoe UI', $(if ($narrow) { 11 } else { 13 }))
    $operationMessage.AutoEllipsis = $true
    $operationMessage.Text = $notice
    $operationRetry.LinkColor = $operationRetry.ActiveLinkColor = $Palette.link
    $operationRetry.DisabledLinkColor = $Palette.secondary
    Set-BoothBounds $operationDelay $x ($meterTop + 45) $width $noticeHeight
    Set-BoothBounds $operationBar 0 0 3 $noticeHeight
    Set-BoothBounds $operationMessage 12 4 ($width - 92) ($noticeHeight - 8)
    Set-CenteredLink $operationRetry ($width - 76) 4 70 ($noticeHeight - 8)
}
