# Run in the AV user's setup worker. Even when a different account authorizes
# installation, the booth locks and the private pipe belong to the AV user.
function Close-HarmoniUpgrade($Upgrade) {
    if (-not $Upgrade) { return }
    foreach ($name in 'previous', 'controller', 'capture', 'panel') {
        Exit-HarmoniMutex $Upgrade[$name]
        $Upgrade[$name] = $null
    }
}

function Enter-ControllerMutexForSetup([switch]$Previous) {
    $name = $MutexName
    if ($Previous) {
        # Select the earlier candidate's pipe and identity for this call only.
        $name = "$MutexName-v2"
        $PipeName = "$PipeName-v2"
        $IdentityPath = Join-Path $OperatorRoot 'controller-v2.json'
    }
    $lock = Enter-HarmoniMutex $name
    if ($lock) { return $lock }

    try { $reply = Send-ControlRequest 'retire_if_idle' $null 3000 }
    catch {
        if ($Previous) {
            throw 'An older Harmoni controller could not close safely. Finish any recording, save your work, sign out of Windows and sign back in before retrying setup.'
        }
        throw 'Harmoni could not close its controller safely. Check the current run and recording status, then retry setup.'
    }
    if ($reply.retiring -is [bool] -and $reply.retiring) {
        $lock = Enter-HarmoniMutex $name 3000
    }
    if (-not $lock) { throw 'The Harmoni controller is still busy. Wait for it to finish, then retry setup.' }
    return $lock
}

function Open-HarmoniUpgrade([string]$InstallRoot, [switch]$PanelOnly) {
    $upgrade = @{}
    try {
        $upgrade.panel = Enter-HarmoniMutex "$MutexName-Panel"
        if (-not $upgrade.panel) { throw "Close the Harmoni Control Panel for $InstallRoot and retry setup." }
        # Only the panel needs to close. The elevated worker verifies the file
        # list independently before it can apply this type of update.
        if ($PanelOnly) { return $upgrade }
        $upgrade.capture = Enter-HarmoniMutex "$MutexName-Capture"
        if (-not $upgrade.capture) { throw 'Stop hosting and close any booth settings or audio test before continuing.' }

        # A fixed controller holds both names. If the second is still taken
        # after the first exits, a separate earlier controller owns it.
        $upgrade.controller = Enter-ControllerMutexForSetup
        $upgrade.previous = Enter-ControllerMutexForSetup -Previous
        return $upgrade
    } catch {
        Close-HarmoniUpgrade $upgrade
        throw
    }
}
