# Exercise the installed configuration on temporary loopback ports. No
# Windows services, tunnel, booth data or real host process are involved.
[CmdletBinding()]
param([string]$NginxDirectory)
$ErrorActionPreference = 'Stop'
if (-not $NginxDirectory) {
    Write-Output 'Pass -NginxDirectory to run the packaged nginx switch test.'
    return
}
Add-Type -AssemblyName System.Net.Http
$windows = Join-Path $PSScriptRoot '../../deploy/windows'
$template = Join-Path $windows 'site-profile.example.json'
$site = Get-Content -Raw -Encoding UTF8 -LiteralPath $template | ConvertFrom-Json
$temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$leaf = 'Harmoni switch ' + [Guid]::NewGuid().ToString('N')
$root = Join-Path $temp $leaf
$web = Join-Path $root 'web cache'
$exe = (Resolve-Path -LiteralPath (Join-Path $NginxDirectory 'nginx.exe')).Path
$roles = @('viewer','admin','verifier')
$reservations = [Collections.Generic.List[Net.Sockets.TcpListener]]::new()
$handler = [Net.Http.HttpClientHandler]::new()
$handler.UseProxy = $false
$client = [Net.Http.HttpClient]::new($handler)
$client.Timeout = [TimeSpan]::FromSeconds(3)
$process = $null
$encoding = [Text.UTF8Encoding]::new($false)
function Get-FixturePort {
    $tcp = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback,0)
    $tcp.Start()
    $reservations.Add($tcp)
    $tcp.LocalEndpoint.Port
}
function Write-Fixture([string]$Path, [string]$Content) {
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path))
    [IO.File]::WriteAllText($Path, $Content, $encoding)
}
function New-Sites([string]$Slot) {
    foreach ($role in $roles) {
        $build = $site.hosts.$role.build
        if ($Slot -eq 'base') {
            $entry = $assets = Join-Path $root "$build/dist"
        } else {
            $entry = Join-Path $web "$Slot/$role"
            $assets = Join-Path $web "files/$role"
        }
        Write-Fixture "$entry/index.html" "$role-$Slot"
        Write-Fixture "$entry/harmoni-build.json" "metadata-$role-$Slot"
        Write-Fixture "$assets/assets/module-$Slot.js" "module-$role-$Slot"
        if ($role -eq 'viewer') { Write-Fixture "$entry/viewer-worker.js" "worker-$Slot" }
    }
}
function Assert-Route($Role, $Path, $Body, $Code = 200, [switch]$WrongHost, $Method = [Net.Http.HttpMethod]::Get) {
    $hostSpec = $site.hosts.$Role
    $uri = "http://127.0.0.1:$($hostSpec.port)/$Path"
    $request = [Net.Http.HttpRequestMessage]::new($Method, $uri)
    try {
        $request.Headers.Host = if ($WrongHost) { 'unrelated.example.invalid' } else { $hostSpec.hostname }
        $response = $client.SendAsync($request).GetAwaiter().GetResult()
        try {
            $content = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
            if ([int]$response.StatusCode -ne $Code -or ($Body -and $content -cne $Body)) {
                throw "Unexpected $Role /$Path response $([int]$response.StatusCode). Expected $Code $Body, got $content"
            }
            if ($Code -eq 200 -or $Code -eq 503) {
                $directive = if ($Path -like 'assets/*') { 'immutable' } else { 'no-store' }
                if ("$($response.Headers.CacheControl)" -notmatch $directive) { throw "Missing $directive for $Path" }
            }
        } finally { $response.Dispose() }
    } finally { $request.Dispose() }
}
function Assert-Sites($Slot) {
    foreach ($role in $roles) {
        Assert-Route $role '' "$role-$Slot"
        Assert-Route $role 'deep/session' "$role-$Slot"
        Assert-Route $role 'harmoni-build.json' "metadata-$role-$Slot"
        Assert-Route $role "assets/module-$Slot.js" "module-$role-$Slot"
        Assert-Route $role 'assets/missing.js' '' 404
        Assert-Route $role 'api/local/private' '' 404
        Assert-Route $role '' '' 421 -WrongHost
    }
    Assert-Route viewer 'viewer-worker.js' "worker-$Slot"
    Assert-Route viewer 'api/admin/login' '' 404
    Assert-Route verifier 'ws/admin/control' '' 404
    if ($process.HasExited -or (Get-Content -LiteralPath "$root/state/nginx.pid" -Raw).Trim() -ne "$($process.Id)") {
        throw 'The nginx process changed during website publication.'
    }
}
try {
    [void][IO.Directory]::CreateDirectory("$root/state")
    [void][IO.Directory]::CreateDirectory("$root/nginx")
    Copy-Item -LiteralPath (Join-Path $NginxDirectory 'mime.types') -Destination "$root/nginx"
    $site.backend_port = Get-FixturePort
    foreach ($role in $roles) {
        $site.hosts.$role.port = Get-FixturePort
        $site.hosts.$role.local_port = Get-FixturePort
        $site.hosts.$role.hostname = "$role.example.invalid"
    }
    Write-Fixture "$root/site.json" ($site | ConvertTo-Json -Depth 6)
    New-Sites base
    & (Join-Path $windows 'nginx/Render-Config.ps1') -InstallRoot $root -RuntimeRoot $root -SiteProfile "$root/site.json" -WebRoot $web
    # The renderer always includes the production tunnel listeners. This
    # switch test must bind only its own ephemeral ports. tunnel-ports.ps1
    # checks the production listeners separately without starting nginx.
    $config = [IO.File]::ReadAllLines("$root/nginx.conf")
    $aliasListeners = '^\s*listen (127\.0\.0\.1|\[::1\]):(80|8080|8090);$'
    if (@($config -match $aliasListeners).Count -ne 6) { throw 'Unexpected tunnel listeners.' }
    [IO.File]::WriteAllLines("$root/nginx.conf", ($config -notmatch $aliasListeners), $encoding)
    $arguments = '-p "{0}/" -c "{0}/nginx.conf" -e "{0}/state/error.log"' -f $root
    foreach ($tcp in $reservations) { $tcp.Stop() }
    $process = Start-Process -FilePath $exe -WorkingDirectory $root -ArgumentList $arguments -WindowStyle Hidden -PassThru
    $clock = [Diagnostics.Stopwatch]::StartNew()
    do {
        if ($process.HasExited) { throw 'The isolated nginx process exited before listening.' }
        try { Assert-Route viewer '' 'viewer-base'; break }
        catch { if ($clock.Elapsed.TotalSeconds -gt 5) { throw }; Start-Sleep -Milliseconds 100 }
    } while ($true)
    Assert-Sites base
    foreach ($role in $roles) {
        Assert-Route $role 'v1' '{"status":"UNAVAILABLE"}' 503
        Assert-Route $role 'v1/transcripts/route-check' '{"status":"UNAVAILABLE"}' 503
        Assert-Route $role 'v1/view/latest' '{"status":"UNAVAILABLE"}' 503 -Method ([Net.Http.HttpMethod]::Post)
        Assert-Route $role 'api/booth-ready/' '' 404
    }
    Assert-Route admin 'api/booth-ready' '' 404
    Assert-Route verifier 'api/booth-ready' '' 404
    Assert-Route viewer 'api/booth-ready' '' 421 -WrongHost
    Assert-Route viewer 'api/booth-ready?test=1' '' 400
    Assert-Route viewer 'api/booth-ready' '' 405 -Method ([Net.Http.HttpMethod]::Head)
    Assert-Route viewer 'api/booth-ready' '' 405 -Method ([Net.Http.HttpMethod]::Post)
    New-Sites a
    Assert-Sites base
    Write-Fixture "$web/a.json" '{"version":"a"}'
    Assert-Sites a
    New-Sites b
    Assert-Sites a
    Write-Fixture "$web/b.json" '{"version":"b"}'
    Assert-Sites b
    Assert-Route viewer 'assets/module-base.js' 'module-viewer-base'
    Assert-Route admin 'assets/module-a.js' 'module-admin-a'
    [IO.File]::Delete("$web/b.json")
    Assert-Sites a
    Assert-Route verifier 'assets/module-b.js' 'module-verifier-b'
    [IO.File]::Delete("$web/a.json")
    Assert-Sites base
} catch {
    if (Test-Path -LiteralPath "$root/state/error.log") { Get-Content -LiteralPath "$root/state/error.log" -Tail 6 }
    throw
} finally {
    $client.Dispose()
    foreach ($tcp in $reservations) { $tcp.Stop() }
    if ($process -and -not $process.HasExited) {
        $stop = Start-Process -FilePath $exe -WorkingDirectory $root -ArgumentList ($arguments + ' -s quit') -WindowStyle Hidden -Wait -PassThru
        if ($stop.ExitCode -ne 0 -or -not $process.WaitForExit(8000)) { throw 'The test nginx process did not finish.' }
    }
    if ([IO.Directory]::Exists($root)) {
        $created = Get-Item -LiteralPath $root
        if ($created.Parent.FullName -ne $temp -or $created.Name -ne $leaf -or
            ($created.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Unexpected test folder.' }
        Remove-Item -LiteralPath $created.FullName -Recurse -Force
    }
}
Write-Output 'Website publication, previous assets, fallback and role isolation passed with one nginx process.'
