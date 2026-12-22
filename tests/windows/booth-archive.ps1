# Exercise the production settings, child-process boundary and controller using
# an isolated Python module. Never load the booth profile, start a server or
# make an archive request. The helper itself has separate integration tests.
$ErrorActionPreference = 'Stop'
$launcher = Join-Path $PSScriptRoot '../../deploy/windows/launcher'
foreach ($source in 'Common','Controller') {
    $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $launcher "$source.ps1"), [ref]$null, [ref]$errors)
    if ($errors) { throw ($errors -join [Environment]::NewLine) }
    foreach ($node in $ast.FindAll({
        param($item)
        $item -is [Management.Automation.Language.FunctionDefinitionAst] -and ($source -eq 'Common' -or
            $item.Name -match 'Archive' -or $item.Name -eq 'Test-IdleController')
    }, $true)) { . ([scriptblock]::Create($node.Extent.Text)) }
}
. (Join-Path $launcher 'SettingsStore.ps1')
$token = 'test-only-D1-credential'
$account = 'f' * 32
$database = [Guid]::NewGuid().ToString()
$site = $profile = @{ hosts = @{viewer = @{ hostname = 'viewer.invalid' }} }
$MutexName = 'archive-test-' + [Guid]::NewGuid().ToString('N')
$InstallRoot = Join-Path ([IO.Path]::GetTempPath()) $MutexName
$OperatorRoot = Join-Path $InstallRoot 'operator'
$archiveJobPath = Join-Path $OperatorRoot 'archive-operation.json'
$archivePath = Join-Path $OperatorRoot 'archive-profile.json'
$keyPath = Join-Path $InstallRoot 'harmoni.secrets.json'
$state = Join-Path $OperatorRoot 'data/archive-status.json'
$journal = Join-Path $OperatorRoot 'data/harmoni.sqlite3'
$phase = 'stopped'
$runId = [Guid]::NewGuid().ToString('N')
$PythonPath = (Get-Command python -CommandType Application | Select-Object -First 1).Source
function Write-HealthLog($Event) { if ($Event.Contains($token)) { throw 'Leaked credential.' } }
function Wait-Checked($Probe) {
    $response = $null
    do { Start-Sleep -Milliseconds 25; $response = Receive-BoothArchiveCheck $Probe } until ($response)
    if (-not $response.ok -and $response.error) { Write-Host ("Synthetic check. " + $response.error) }
    return $response.ok
}
function Assert-Declined([scriptblock]$Action) {
    try { & $Action } catch { return }
    throw 'The operation should have been rejected.'
}
function Read-LocalConfirmation {
    $opening = Get-ArchiveSummary
    if ($opening.state -ne 'checking' -or $opening.can_sync -or -not $archiveJob.refresh) {
        throw 'The controller trusted an old projection instead of checking the local journal.'
    }
    if (-not $archiveJob.helper.process.WaitForExit(5000)) { throw 'Local status helper did not finish.' }
    Update-ArchiveJob
    return Get-ArchiveSummary
}
try {
    [void][IO.Directory]::CreateDirectory((Split-Path $state))
    [void][IO.Directory]::CreateDirectory((Join-Path $InstallRoot 'server'))
    @'
import json, os, sys, time
from pathlib import Path
root = Path(os.environ['HARMONI_DATA_DIR'])
# Match archive_cli.main. Do not decode any console preamble after the request.
try:
    data = json.loads(sys.stdin.buffer.readline(16384).decode('utf-8-sig'))
except ValueError:
    print(json.dumps({'ok': False, 'error': 'Test request encoding failed.'}))
    sys.exit(1)
assert data['viewer_origin'] == 'https://viewer.invalid' and len(data['host_id']) == 32
assert data['PHRASE_KEY'] == 'a'*64 and data['SNAPSHOT_KEY'] == 'b'*64
assert data['RECEIPT_KEY'] == 'c'*64
assert not os.environ.get('HARMONI_D1_PROFILE')
assert data['token'] not in sys.argv
if sys.argv[1] == 'check':
    print(json.dumps({'ok': data['token'] == 'test-only-D1-credential'}))
elif sys.argv[1] == 'status':
    assert data['checked_at'].endswith('Z')
    print(json.dumps(json.loads((root / 'harmoni.sqlite3').read_text(encoding='utf-8'))))
elif sys.argv[1] == 'sync':
    assert data['target'] == 'confirmed-scope'
    signal = root / ('archive-yield-' + data['command_id'])
    for i in range(300):
        if signal.exists():
            print('{}')
            break
        time.sleep(.02)
    else:
        sys.exit(1)
else:
    sys.exit(1)
'@ | Set-Content -LiteralPath (Join-Path $InstallRoot 'server/archive_cli.py') -Encoding ASCII
    if ($null -ne (Get-ArchiveSummary)) { throw 'Fresh install exposed archive controls.' }
    Write-JsonFile $keyPath @{ PHRASE_KEY = ('a' * 64); SNAPSHOT_KEY = ('b' * 64); RECEIPT_KEY = ('c' * 64) }
    $first = Start-BoothArchiveCheck $account $database $token $keyPath
    if (-not $first.process.WaitForExit(10000)) { throw 'Synthetic check timed out.' }
    if ($first.process.ExitCode -ne 0) { throw "Synthetic helper failed with exit code $($first.process.ExitCode)." }
    if (-not (Wait-Checked $first)) { throw 'The synthetic profile was not verified.' }
    Save-BoothArchiveDraft $first
    $initial = Get-BoothArchiveSettings
    if (-not $initial.draft -or $initial.enabled -or (Get-ArchiveSummary)) { throw 'A draft enabled uploads.' }
    if ((Get-Content $archivePath -Raw).Contains($token) -or ($initial | ConvertTo-Json).Contains($token)) {
        throw 'The archive token leaked from the protected store.'
    }
    Enable-BoothArchive
    $repeat = Start-BoothArchiveCheck $account $database '' ''
    if (-not (Wait-Checked $repeat)) { throw 'Blank fields did not reuse the verified profile.' }
    Stop-BoothArchiveCheck $repeat -Cancel
    Assert-Declined { Save-BoothArchiveDraft $repeat }
    Assert-Declined { Start-BoothArchiveCheck $account ([Guid]::NewGuid().ToString()) '' '' }
    $bad = Start-BoothArchiveCheck $account $database 'rejected' ''
    if (Wait-Checked $bad) { throw 'A rejected check succeeded.' }
    Assert-Declined { Save-BoothArchiveDraft $bad }
    if ((Get-ActiveArchive).host_id -ne $initial.host_id -or (Get-ArchiveSummary).state -ne 'empty') {
        throw 'The working profile was replaced.'
    }
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.UseShellExecute = $false
    $start.EnvironmentVariables['HARMONI_ARCHIVE_URL'] = 'https://invalid'
    $start.EnvironmentVariables['HARMONI_D1_PROFILE'] = 'invalid'
    $start.EnvironmentVariables['CLOUDFLARE_API_TOKEN'] = 'invalid'
    Set-RuntimeArchive $start -LocalOnly
    if ($start.EnvironmentVariables['HARMONI_D1_PROFILE'] -or $start.EnvironmentVariables['HARMONI_ARCHIVE_URL'] -or
        $start.EnvironmentVariables['CLOUDFLARE_API_TOKEN'] -or $archiveLivePath) {
        throw 'The local probe inherited cloud access.'
    }
    Set-RuntimeArchive $start
    if (($start.EnvironmentVariables['HARMONI_D1_PROFILE'] | ConvertFrom-Json).token -cne $token -or
        -not $archiveLivePath -or (Test-Path $archiveLivePath)) { throw 'The public runtime profile was not staged safely.' }
    Set-ArchiveReadiness -Ready
    if (-not (Test-Path $archiveLivePath)) { throw 'Missing live route signal.' }
    Set-ArchiveReadiness
    if (Test-Path $archiveLivePath) { throw 'Stale live route signal.' }

    $record = @{ site = $database; state = 'partial'; can_sync = $true; target = 'confirmed-scope'
        scope = 'KU1 and KU2'; confirmed = 1; total = 2; token = $token; last_synced = '2026-12-20T10:20:00+08:00' }
    Write-JsonFile $state @{site = $database; state = 'synced'}
    $record.retry_at = [DateTimeOffset]::UtcNow.AddHours(1).ToUnixTimeSeconds()
    Write-JsonFile $journal $record
    $summary = Read-LocalConfirmation
    if ($summary.can_sync -or $summary.message -notmatch 'SGT') { throw 'Ignored the D1 retry delay.' }
    $archiveRefresh.record.retry_at = [DateTimeOffset]::UtcNow.AddMinutes(-1).ToUnixTimeSeconds()
    $summary = Get-ArchiveSummary
    if (-not $summary.can_sync -or $summary.state -ne 'partial' -or ($summary | ConvertTo-Json).Contains($token)) {
        throw 'Incorrect local projection or secret leaked to the view.'
    }
    $request = @{ command_id = [Guid]::NewGuid().ToString('N'); target = 'stale' }
    Assert-Declined { Start-ArchiveSync $request }
    $request.target = $record.target
    $phase = 'running'
    Assert-Declined { Start-ArchiveSync $request }
    $phase = 'complete'
    Start-ArchiveSync $request
    $child = $archiveJob.helper.process
    Start-ArchiveSync $request
    if (-not $child -or $child.Id -ne $archiveJob.helper.process.Id -or (Get-ArchiveSummary).state -ne 'checking' -or
        (Test-IdleController)) { throw 'Stopped sync was not kept independent of view and host.' }
    Request-ArchiveYield
    if (-not $child.WaitForExit(12000) -or $child.ExitCode -ne 0) { throw 'The stopped helper did not yield.' }
    Update-ArchiveJob
    Start-ArchiveSync $request
    if ($archiveJob) { throw 'Replayed a completed command ID.' }
    $record.state = 'checking'
    $record.retry_at = 0
    Write-JsonFile $journal $record
    if ((Read-LocalConfirmation).state -ne 'unconfirmed') { throw 'A stale helper looked active.' }
    $record.state = 'synced'
    Write-JsonFile $journal $record
    $archiveRefresh = $null
    $summary = Read-LocalConfirmation
    if ($summary.can_sync -or -not $summary.last_synced) { throw 'Confirmed work was offered for resubmission.' }
    $archiveRefresh.record.site = [Guid]::NewGuid().ToString()
    $wrong = Get-ArchiveSummary
    if ($wrong.state -ne 'attention' -or $wrong.last_synced -or $wrong.can_sync) {
        throw 'The controller reused another site''s confirmations.'
    }
    Disable-BoothArchive
    Set-RuntimeArchive $start
    if ($start.EnvironmentVariables['HARMONI_D1_PROFILE'] -or (Get-ArchiveSummary) -or -not (Test-Path $state)) {
        throw 'Disabling the archive did not preserve private work or block cloud use.'
    }
    $unreadable = Get-BoothArchiveStore
    $unreadable.enabled = $true
    $unreadable.active.secret = 'invalid-profile'
    Write-JsonFile $archivePath $unreadable
    Set-RuntimeArchive $start
    if ($start.EnvironmentVariables['HARMONI_D1_PROFILE'] -or $archiveLivePath -or (Get-ArchiveSummary).state -ne 'attention') {
        throw 'An unreadable archive profile was accepted.'
    }
    Write-Output 'Booth archive profile, optional launch, progress, duplicate command and yield checks passed.'
} finally {
    if ($archiveJob) { Request-ArchiveYield; [void]$archiveJob.helper.process.WaitForExit(10000) }
    if (Test-Path -LiteralPath $InstallRoot) { Remove-Item -LiteralPath $InstallRoot -Recurse -Force }
}
