[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$InstallRoot,
    [Parameter(Mandatory)][string]$RuntimeRoot,
    [Parameter(Mandatory)][string]$SiteProfile
)
$ErrorActionPreference = 'Stop'
$profile = Get-Content -Raw -Encoding UTF8 -LiteralPath $SiteProfile | ConvertFrom-Json
function NginxPath([string]$Path) {
    $absolute = [IO.Path]::GetFullPath($Path).Replace('\', '/')
    if ($absolute -match '["\r\n$]') { throw 'An installation path contains an unsupported nginx character.' }
    return $absolute
}
$directory = NginxPath $RuntimeRoot
$mime = NginxPath (Join-Path $InstallRoot "nginx/mime.types")
$backend = [int]$profile.backend_port
if ($backend -lt 1024 -or $backend -gt 65535) { throw 'Invalid private runtime port.' }
$assignedPorts = @{$backend = $true}
$originRules = @()
$schemeRules = @()
$blocks = foreach ($role in @('viewer', 'admin', 'verifier')) {
    $site = $profile.hosts.$role
    $hostName = [string]$site.hostname
    $expectedBuild = if ($role -eq 'viewer') { 'client' } else { $role }
    if ($hostName -notmatch '^[A-Za-z0-9.-]+$' -or $site.build -cne $expectedBuild) { throw "Invalid site identity for $role." }
    $publicPort = [int]$site.port
    $localPort = [int]$site.local_port
    foreach ($portNumber in @($publicPort, $localPort)) {
        if ($portNumber -lt 1024 -or $portNumber -gt 65535 -or $assignedPorts.ContainsKey($portNumber)) {
            throw "Invalid or duplicate listener port $portNumber."
        }
        $assignedPorts[$portNumber] = $true
    }
    $originRules += ('        "{0}:{1}" 1;' -f $publicPort, $hostName)
    $originRules += ('        "{0}:127.0.0.1" 1;' -f $localPort)
    $originRules += ('        "{0}:localhost" 1;' -f $localPort)
    $schemeRules += ('        {0} https;' -f $publicPort)
    $root = NginxPath (Join-Path $InstallRoot "$expectedBuild/dist")
    if (-not (Test-Path -LiteralPath "$root/index.html")) { throw "The installed $role distribution is missing." }
    $roleRoutes = switch ($role) {
        'viewer' { 'location ~ ^/(api/admin|api/verifier|ws/admin|ws/verifier)(/|$) { return 404; }' }
        'verifier' { 'location ~ ^/(api/admin|ws/admin)(/|$) { return 404; }' }
        'admin' { '' }
    }
    $directives = @"
        if (`$harmoni_host_ok = 0) { return 421; }
        root "$root";
        location = /harmoni-build.json {
            add_header Cache-Control "no-store" always;
            try_files `$uri =404;
        }
        location = /health {
            add_header Cache-Control "no-store" always;
            proxy_pass http://127.0.0.1:$backend;
            proxy_set_header Host `$http_host;
            proxy_set_header X-Forwarded-Proto `$harmoni_scheme;
        }
        location = /health/probe {
            add_header Cache-Control "no-store" always;
            proxy_pass http://127.0.0.1:$backend;
            proxy_set_header Host `$http_host;
            proxy_set_header X-Forwarded-Proto `$harmoni_scheme;
        }
        location = /api/local { return 404; }
        location ^~ /api/local/ { return 404; }
        $roleRoutes
        location /api/ {
            proxy_pass http://127.0.0.1:$backend;
            proxy_set_header Host `$http_host;
            proxy_set_header X-Forwarded-Proto `$harmoni_scheme;
            proxy_set_header X-Harmoni-Origin $role;
        }
        location /ws/ {
            proxy_pass http://127.0.0.1:$backend;
            proxy_set_header Host `$http_host;
            proxy_set_header X-Forwarded-Proto `$harmoni_scheme;
            proxy_set_header X-Harmoni-Origin $role;
            proxy_http_version 1.1;
            proxy_set_header Upgrade `$http_upgrade;
            proxy_set_header Connection `$connection_upgrade;
            proxy_read_timeout 120s;
        }
        location /assets/ {
            add_header Cache-Control "public, max-age=31536000, immutable";
            try_files `$uri =404;
        }
        location / {
            add_header Cache-Control "no-store";
            try_files `$uri `$uri/ /index.html;
        }
"@
    @"
    server {
        listen 127.0.0.1:$publicPort;
        listen 127.0.0.1:$localPort;
        server_name $hostName localhost 127.0.0.1;
$directives
    }
"@
}
$config = @"
worker_processes 1;
pid "$directory/state/nginx.pid";
error_log "$directory/state/error.log" warn;
events { worker_connections 1024; }
http {
    include "$mime";
    default_type application/octet-stream;
    access_log off;
    server_tokens off;
    proxy_buffering off;
    client_max_body_size 4m;
    map_hash_bucket_size 128;
    server_names_hash_bucket_size 128;
    client_body_temp_path "$directory/state/client_body";
    proxy_temp_path "$directory/state/proxy";
    fastcgi_temp_path "$directory/state/fastcgi";
    uwsgi_temp_path "$directory/state/uwsgi";
    scgi_temp_path "$directory/state/scgi";
    map "`$server_port:`$host" `$harmoni_host_ok {
        default 0;
$($originRules -join [Environment]::NewLine)
    }
    map `$server_port `$harmoni_scheme {
        default http;
$($schemeRules -join [Environment]::NewLine)
    }
    map `$http_upgrade `$connection_upgrade {
        default upgrade;
        '' close;
    }
$($blocks -join [Environment]::NewLine)
}
"@
[IO.File]::WriteAllText((Join-Path $RuntimeRoot 'nginx.conf'), $config, [Text.UTF8Encoding]::new($false))
