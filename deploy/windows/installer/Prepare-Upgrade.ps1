# Run in the AV user's setup worker. Even when a different account authorizes
# installation, the booth locks and the private pipe belong to the AV user.
function Enter-UpgradeMutex([string]$Name, [int]$WaitMilliseconds = 0) {
    $mutex = [Threading.Mutex]::new($false, $Name)
    $held = $false
    try {
        try { $held = $mutex.WaitOne($WaitMilliseconds) }
        catch [Threading.AbandonedMutexException] { $held = $true }
        if ($held) { return $mutex }
    } finally {
        if (-not $held) { $mutex.Dispose() }
    }
}

function Close-HarmoniUpgrade($Upgrade) {
    if (-not $Upgrade) { return }
    foreach ($name in 'controller', 'capture', 'panel') {
        $lock = $Upgrade[$name]
        if ($lock) {
            $Upgrade[$name] = $null
            try { $lock.ReleaseMutex() } finally { $lock.Dispose() }
        }
    }
}

function Open-HarmoniUpgrade([string]$InstallRoot, [switch]$PanelOnly) {
    $upgrade = @{}
    try {
        $upgrade.panel = Enter-UpgradeMutex "$MutexName-Panel"
        if (-not $upgrade.panel) { throw "Close the Harmoni Control Panel for $InstallRoot and retry setup." }
        # Only the panel needs to close. The elevated worker verifies the file
        # list independently before it can apply this type of update.
        if ($PanelOnly) { return $upgrade }
        $upgrade.capture = Enter-UpgradeMutex "$MutexName-Capture"
        if (-not $upgrade.capture) { throw 'Stop hosting and close any booth settings or audio test before updating Harmoni.' }

        # The controller mutex stays locked until all program files have been
        # replaced. A successful reply alone does not prove the worker exited.
        $upgrade.controller = Enter-UpgradeMutex $MutexName
        if (-not $upgrade.controller) {
            try { $reply = Send-ControlRequest 'retire_if_idle' $null 3000 }
            catch { throw 'Harmoni could not close its controller safely. Check the current run and recording status, then retry setup.' }
            if ($reply.retiring -is [bool] -and $reply.retiring) {
                $upgrade.controller = Enter-UpgradeMutex $MutexName 3000
            }
            if (-not $upgrade.controller) { throw 'The Harmoni controller is still busy. Wait for it to finish, then retry setup.' }
        }
        return $upgrade
    } catch {
        Close-HarmoniUpgrade $upgrade
        throw
    }
}
