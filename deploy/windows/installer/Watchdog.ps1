$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../launcher/Common.ps1')
$first = Read-JsonFile $JournalPath
if (-not $first -or $first.state -notin @('starting', 'running', 'recovery')) { return }
$backed = Test-ProcessIdentity $first.backend
if ((Test-ProcessIdentity $first.controller) -and ($first.state -eq 'starting' -or $backed)) { return }
$failed = @()
foreach ($name in @('GpbbHarmoniConnector', 'GpbbHarmoniNginx')) {
    # The first wait can span a change of run. Never touch a newer host.
    $current = Read-JsonFile $JournalPath
    if ($current.run_id -cne $first.run_id -or $current.updated_at -cne $first.updated_at) { return }
    try {
        $service = Get-Service -Name $name -ErrorAction Stop
        Stop-HarmoniService $service
    } catch { $failed += $name }
}
if ($failed) { throw "Could not confirm service shutdown for $($failed -join ', ')." }
