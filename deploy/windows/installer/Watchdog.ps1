$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../launcher/Common.ps1')
$first = Read-JsonFile $JournalPath
if (-not $first -or $first.state -notin @('starting', 'running', 'recovery')) { return }
$backed = Test-ProcessIdentity $first.backend
if ((Test-ProcessIdentity $first.controller) -and ($first.state -eq 'starting' -or $backed)) { return }
# Re-read the journal immediately before touching the dedicated wrappers.
$current = Read-JsonFile $JournalPath
if ($current.run_id -cne $first.run_id -or $current.updated_at -cne $first.updated_at) { return }
foreach ($name in @('GpbbHarmoniConnector', 'GpbbHarmoniNginx')) {
    $service = Get-Service -Name $name -ErrorAction SilentlyContinue
    if ($service -and $service.Status -ne 'Stopped') {
        $service.Stop()
        $service.WaitForStatus('Stopped', [TimeSpan]::FromSeconds(20))
    }
}
