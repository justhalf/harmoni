# Control Panel presentation only. The updater checks policy again on click.
function Format-UpdateSize([long]$Bytes) {
    if ($Bytes -lt 1MB) { return ('{0:N0} KB' -f [Math]::Ceiling($Bytes / 1KB)) }
    return ('{0:N1} MB' -f ($Bytes / 1MB))
}

function Show-Updates {
    $dialog = New-BoothDialog 'Harmoni updates' 457
    $refresh = [Windows.Forms.Timer]::new()
    try {
        $versionLabel = [Windows.Forms.Label]::new()
        $versionLabel.Font = $dialog.Typeface('Segoe UI Semibold', $(if ($release.panel_version) { 12 } else { 14 }))
        $versionLabel.TextAlign = 'MiddleLeft'
        Set-BoothBounds $versionLabel 22 6 562 50
        $dialog.Controls.Add($versionLabel)
        $source = [Windows.Forms.LinkLabel]::new()
        $source.Text = 'View releases on GitHub'
        $source.Add_LinkClicked({ Start-Process 'https://github.com/justhalf/harmoni/releases' })
        Set-BoothBounds $source 22 58 562 29
        $dialog.Controls.Add($source)
        $status = [Windows.Forms.Label]::new()
        Set-BoothBounds $status 22 102 560 67
        $dialog.Controls.Add($status)
        $bar = [Windows.Forms.ProgressBar]::new()
        Set-BoothBounds $bar 22 175 558 10
        $dialog.Controls.Add($bar)
        $hint = [Windows.Forms.Label]::new()
        Set-BoothBounds $hint 22 199 558 97
        $dialog.Controls.Add($hint)
        $primaryUpdate = Add-SetupButton $dialog 'Check now' 22 305 243
        $again = Add-SetupButton $dialog 'Check again' 277 305 150
        $close = Add-SetupButton $dialog 'Close' 439 305 143
        $close.DialogResult = 'Cancel'
        $dialog.CancelButton = $close
        $stamp = [Windows.Forms.Label]::new()
        Set-BoothBounds $stamp 22 362 555 34
        $dialog.Controls.Add($stamp)
        $draw = {
            $available = $updates.info.state -eq 'available'
            $web = $available -and $updates.info.kind -eq 'web'
            $parts = $available -and $updates.info.kind -eq 'parts'
            $panel = Test-PanelOnlyUpdate
            $versions = "Host  $($release.version)    Websites  $($updates.web.version)"
            $versionLabel.Text = if ($release.panel_version) { "Panel  $($release.panel_version)    $versions" } else { $versions }
            $idle = Test-UpdateIdle
            $busy = [bool]$updates.worker
            $downloading = $busy -and $updates.mode -eq 'download'
            $bar.Visible = $downloading
            $bar.Value = $updates.progress.percent
            $again.Visible = $available
            $again.Enabled = -not $busy
            $primaryUpdate.Enabled = -not $busy -and (-not $updates.file -or $idle)
            $primaryUpdate.Text = if ($downloading) { 'Downloading...' } elseif ($panel) { 'Install and restart panel' }
                elseif ($updates.file) { 'Close panel and install' } elseif ($available) { 'Retry download' } else { 'Check now' }
            if ($downloading -and $web) { Set-BoothCheck $status checking "Updating websites to $($updates.info.version)... $($bar.Value)%" }
            elseif ($downloading -and $parts -and $updates.progress.item) { Set-BoothCheck $status checking "Downloading $(Get-UpdatePartLabel $updates.progress.item)... $($bar.Value)%" }
            elseif ($downloading) { Set-BoothCheck $status checking "Downloading Harmoni $($updates.info.version)... $($bar.Value)%" }
            elseif ($busy) { Set-BoothCheck $status checking 'Checking GitHub for a newer release...' }
            elseif ($updates.error) { Set-BoothCheck $status failed $updates.error }
            elseif ($panel) { Set-BoothCheck $status passed "Control Panel $($updates.info.version) is ready to install. Verified $(Format-UpdateSize $updates.downloadSize)." }
            elseif ($updates.file) { Set-BoothCheck $status passed "Harmoni $($updates.info.version) is ready to install. Verified $(Format-UpdateSize $updates.downloadSize)." }
            elseif ($available) { Set-BoothCheck $status pending "Harmoni $($updates.info.version) is available. Download size is $(Format-UpdateSize $updates.info.size)." }
            elseif ($updates.info.state -eq 'current') { Set-BoothCheck $status passed $updates.info.message }
            else { Set-BoothCheck $status pending $updates.info.message }
            $hint.Text = if ($web) { 'Website updates keep hosting and recording running. Open tabs stay connected and can refresh when ready.' }
                elseif ($panel -and -not $idle) { 'Wait for Harmoni to confirm the current operation. Only the Control Panel will restart.' }
                elseif ($panel -and $ui.status.phase -eq 'running') { 'We recommend stopping Harmoni first. You can install now and keep hosting and recording. Windows will ask for approval, then the Control Panel will reopen.' }
                elseif ($panel) { 'Only the Control Panel will restart. Windows will ask for approval, then the panel will reopen.' }
                elseif ($updates.file -and -not $idle) { 'Ready to install. Finish the session, wait for recordings to save and stop Harmoni. Then return here to install.' }
                elseif ($parts -and $updates.file) { 'Setup will update the changed components together and keep your booth settings. Windows will ask for approval.' }
                elseif ($parts) { 'Updates download automatically. You can keep hosting until you are ready to install.' }
                elseif ($updates.file) { 'The setup wizard will open. Keep your current installation folder and follow the prompts. Your recordings and settings stay in place.' }
                elseif ($available) { 'The installer downloads automatically. Stop Harmoni before installing.' }
                else { 'Updates download automatically. Website updates apply immediately. You can install Control Panel updates while hosting. Other updates require stopping Harmoni.' }
            $stamp.Text = if ($updates.checked) { "Last successful check   $($updates.checked)" } else { '' }
        }
        $again.Add_Click({ Start-UpdateTask; & $draw })
        $primaryUpdate.Add_Click({
            if (Invoke-UpdateAction) { $dialog.DialogResult = 'OK'; return }
            & $draw
        })
        if (-not $updates.info -and -not $updates.worker) { Start-UpdateTask }
        & $draw
        $refresh.Interval = 350
        $refresh.Add_Tick($draw)
        $refresh.Start()
        if ($dialog.ShowDialog($form) -eq 'OK') { $form.Close() }
    } finally { $refresh.Dispose(); $dialog.Dispose() }
}
