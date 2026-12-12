# Render an isolated profile with placeholder assets. Never start nginx, open
# a port, contact public hosts or read the booth configuration in this test.
$ErrorActionPreference = 'Stop'
$windows = Join-Path $PSScriptRoot '../../deploy/windows'
$renderer = Join-Path $windows 'nginx/Render-Config.ps1'
$template = Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $windows 'site-profile.example.json')
$leaf = 'harmoni-tunnel-' + [Guid]::NewGuid().ToString('N')
$temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$root = Join-Path $temp $leaf
$profilePath = Join-Path $root 'fixture.json'
$configPath = Join-Path $root 'nginx.conf'
$encoding = [Text.UTF8Encoding]::new($false)
$roles = @('viewer', 'admin', 'verifier')
$aliases = @{ viewer = 80; admin = 8080; verifier = 8090 }

function Invoke-Render($Site, [string]$WebRoot, [hashtable]$LegacyArguments = @{}) {
    [IO.File]::WriteAllText($profilePath, ($Site | ConvertTo-Json -Depth 6), $encoding)
    & $renderer -InstallRoot $root -RuntimeRoot $root -SiteProfile $profilePath -WebRoot $WebRoot @LegacyArguments
}

function Assert-Set([string]$Name, $Actual, $Expected) {
    if (@(Compare-Object -ReferenceObject $Expected -DifferenceObject $Actual -CaseSensitive).Count) {
        throw "Unexpected $Name. Received $($Actual -join ', ')."
    }
}

try {
    $site = $template | ConvertFrom-Json
    foreach ($role in $roles) {
        $spec = $site.hosts.$role
        $spec.hostname = "$role.example.invalid"
        $folder = Join-Path $root "$($spec.build)/dist"
        [void][IO.Directory]::CreateDirectory($folder)
        [IO.File]::WriteAllText((Join-Path $folder 'index.html'), $role)
    }
    # Older Control Panels run the new renderer with the previous setting.
    # Every upgrade path must enable all three localhost destinations.
    foreach ($options in @(@{}, @{LocalhostPorts=$false}, @{LocalhostPorts=$true})) {
        if (@(Invoke-Render $site -LegacyArguments $options).Count) { throw 'Unexpected pipeline output.' }
        $config = [IO.File]::ReadAllText($configPath)
        $lines = @($config -split '\r?\n' | ForEach-Object { $_.Trim() })
        $blocks = @([regex]::Matches($config, '(?ms)^    server \{.*?^    \}'))
        if ($blocks.Count -ne 3 -or $lines -cnotcontains 'map "$server_port:$host" $harmoni_host_ok {' -or
            $lines -cnotcontains 'default 0;' -or $lines -cnotcontains 'default http;') {
            throw 'The host or transport mapping is missing its default rule.'
        }
        $origins = @()
        $schemes = @()
        foreach ($role in $roles) {
            $spec = $site.hosts.$role
            $block = @($blocks | Where-Object { $_.Value.Contains("server_name $($spec.hostname) localhost 127.0.0.1;") })
            if ($block.Count -ne 1 -or -not $block[0].Value.Contains('if ($harmoni_host_ok = 0) { return 421; }') -or
                -not $block[0].Value.Contains('location ^~ /api/local/ { return 404; }') -or
                -not $block[0].Value.Contains(('/{0}/dist";' -f $spec.build))) {
                throw "Wrong role, root or host guard for $role."
            }
            $listeners = @("listen 127.0.0.1:$($spec.port);", "listen 127.0.0.1:$($spec.local_port);")
            $origins += ('"{0}:{1}" 1;' -f $spec.port, $spec.hostname)
            $origins += ('"{0}:localhost" 1;' -f $spec.local_port)
            $origins += ('"{0}:127.0.0.1" 1;' -f $spec.local_port)
            $schemes += "$($spec.port) https;"
            $aliasPort = $aliases[$role]
            $listeners += @("listen 127.0.0.1:$aliasPort;", "listen [::1]:$aliasPort;")
            $origins += ('"{0}:{1}" 1;' -f $aliasPort, $spec.hostname)
            $schemes += "$aliasPort https;"
            $actual = @($block[0].Value -split '\r?\n' | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^listen\s' })
            Assert-Set "$role loopback listeners" $actual $listeners
        }
        Assert-Set 'allowed host and port pairs' @($lines -match '^".+" 1;$') $origins
        Assert-Set 'HTTPS mapping' @($lines -match '^\d+ https;$') $schemes
    }

    if ($config.Contains('harmoni_site')) { throw 'A legacy installation should use only its installed files.' }
    $web = (Join-Path $root 'web cache').Replace('\','/')
    Invoke-Render $site -WebRoot $web
    $config = [IO.File]::ReadAllText($configPath)
    foreach ($role in $roles) {
        $spec = $site.hosts.$role
        $block = [regex]::Matches($config, '(?ms)^    server \{.*?^    \}') |
            Where-Object { $_.Value.Contains("server_name $($spec.hostname) localhost 127.0.0.1;") }
        $a = $block.Value.IndexOf("if (-f `"$web/a.json`" ) { set `$harmoni_site `"$web/a/$role`"; }")
        $b = $block.Value.IndexOf("if (-f `"$web/b.json`" ) { set `$harmoni_site `"$web/b/$role`"; }")
        if ($a -lt 0 -or $b -le $a -or -not $block.Value.Contains("root `"$web/files/$role`";") -or
            -not $block.Value.Contains('try_files $uri @web_assets;') -or
            -not $block.Value.Contains('location ^~ /api/local/ { return 404; }')) { throw "Bad web root or slot priority for $role." }
    }
    # Check alias collisions in both directions and across every listener type.
    foreach ($bad in @('backend-low','backend-high','listener-low','listener-high','backend-conflict',
            'shared-role','earlier-alias','later-alias','backend-alias')) {
        $invalid = $template | ConvertFrom-Json
        switch ($bad) {
            'backend-low' { $invalid.backend_port = 0 }
            'backend-high' { $invalid.backend_port = 65536 }
            'listener-low' { $invalid.hosts.admin.port = 80 }
            'listener-high' { $invalid.hosts.viewer.local_port = 65536 }
            'backend-conflict' { $invalid.hosts.viewer.port = $invalid.backend_port }
            'shared-role' { $invalid.hosts.verifier.port = $invalid.hosts.admin.local_port }
            'earlier-alias' { $invalid.hosts.verifier.local_port = 8080 }
            'later-alias' { $invalid.hosts.viewer.port = 8090 }
            'backend-alias' { $invalid.backend_port = 8080 }
        }
        try { Invoke-Render $invalid; throw "Accepted $bad." }
        catch { if ($_.Exception.Message -notmatch '^(Invalid (private runtime|or duplicate listener)|Duplicate Cloudflare) port') { throw } }
        if ([IO.File]::ReadAllText($configPath) -cne $config) { throw "Invalid $bad profile overwrote the working configuration." }
    }
} finally {
    if ([IO.Directory]::Exists($root)) {
        $created = Get-Item -LiteralPath $root
        if ($created.Parent.FullName -ne $temp -or $created.Name -ne $leaf -or
            ($created.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Unexpected test folder.' }
        Remove-Item -LiteralPath $created.FullName -Recurse -Force
    }
}
Write-Output 'Automatic dual-loopback ports, legacy updates, host guards, web roots, slot priority and conflicting profiles passed.'
