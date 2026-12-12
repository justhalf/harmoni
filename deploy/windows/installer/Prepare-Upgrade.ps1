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
    foreach ($name in 'controller', 'legacy', 'capture', 'panel') {
        $lock = $Upgrade[$name]
        if ($lock) {
            $Upgrade[$name] = $null
            try { $lock.ReleaseMutex() } finally { $lock.Dispose() }
        }
    }
}

function Assert-IdleLegacyController {
    # Temporarily select the original pipe and identity for this one request.
    # Legacy controllers cannot retire. An idle one can safely wait for sign-out
    # without receiving the new panel's commands or overwriting its identity.
    $PipeName = $LegacyPipeName
    $IdentityPath = $LegacyIdentityPath
    try { $status = Send-ControlRequest 'status' $null 3000 }
    catch { throw 'Could not confirm the older Harmoni controller is idle. Check the booth and its recordings before retrying setup.' }
    if ($status.phase -notin @('stopped', 'complete') -or $status.pending_command -or
        ($status.checking_command_id -is [string] -and $status.checking_command_id)) {
        throw 'Finish the previous run and resolve any pending recording before updating Harmoni.'
    }
}

function Open-HarmoniUpgrade([string]$InstallRoot) {
    $upgrade = @{}
    try {
        $upgrade.panel = Enter-UpgradeMutex "$MutexName-Panel"
        if (-not $upgrade.panel) { throw "Close the Harmoni Control Panel for $InstallRoot and retry setup." }
        $upgrade.capture = Enter-UpgradeMutex "$MutexName-Capture"
        if (-not $upgrade.capture) { throw 'Stop hosting and close any booth settings or audio test before updating Harmoni.' }

        $upgrade.legacy = Enter-UpgradeMutex $MutexName
        if (-not $upgrade.legacy) { Assert-IdleLegacyController }

        # The controller mutex stays locked until all program files have been
        # replaced. A successful reply alone does not prove the worker exited.
        $upgrade.controller = Enter-UpgradeMutex $ControllerMutexName
        if (-not $upgrade.controller) {
            try { $reply = Send-ControlRequest 'retire_if_idle' $null 3000 }
            catch { throw 'Harmoni could not close its controller safely. Check the current run and recording status, then retry setup.' }
            if ($reply.retiring -eq $true) {
                $upgrade.controller = Enter-UpgradeMutex $ControllerMutexName 3000
            }
            if (-not $upgrade.controller) { throw 'The Harmoni controller is still busy. Wait for it to finish, then retry setup.' }
        }
        return $upgrade
    } catch {
        Close-HarmoniUpgrade $upgrade
        throw
    }
}
