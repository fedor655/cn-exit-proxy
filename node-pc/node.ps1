$ErrorActionPreference = 'Stop'
$dir = $PSScriptRoot
$cfgFile = Join-Path $dir 'node-config.json'
if (-not (Test-Path $cfgFile)) { throw "Missing node-config.json in $dir" }
$nodeCfg = Get-Content $cfgFile -Raw | ConvertFrom-Json

$stateDir = Join-Path $env:LOCALAPPDATA 'cn-exit-node'
New-Item -ItemType Directory -Force -Path $stateDir | Out-Null
$idFile = Join-Path $stateDir 'device-id.txt'
if (Test-Path $idFile) {
  $deviceId = (Get-Content $idFile -Raw).Trim()
} else {
  $deviceId = 'win-' + ([guid]::NewGuid().ToString('N').Substring(0, 16))
  [IO.File]::WriteAllText($idFile, $deviceId, [System.Text.UTF8Encoding]::new($false))
}

$xrayExe = Join-Path $dir 'xray.exe'
$frpcExe = Join-Path $dir 'frpc.exe'

function Stop-OwnXray {
  Get-CimInstance Win32_Process -Filter "Name='xray.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.ExecutablePath -eq $xrayExe } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
}

function Write-XrayConfig {
  param([int]$ListenPort, [string]$SocksUser, [string]$SocksPass)

  $excludeRegex = 'SCVPN|sing-tun|Wintun|WireGuard|Tailscale|Radmin|VMware|VirtualBox|Hyper-V|vEthernet|Sangfor|EasyConnect|ZeroTier|Loopback|TAP-|TUN'
  $physRoute = Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
    Where-Object { $_.NextHop -ne '0.0.0.0' } |
    Sort-Object { $_.RouteMetric + $_.InterfaceMetric } |
    ForEach-Object {
      $a = Get-NetAdapter -InterfaceIndex $_.InterfaceIndex -ErrorAction SilentlyContinue
      if ($a -and $a.Status -eq 'Up' -and $a.Name -notmatch $excludeRegex -and $a.InterfaceDescription -notmatch $excludeRegex) {
        $a.Name
      }
    } | Select-Object -First 1

  if (-not $physRoute) {
    $physRoute = (Get-NetAdapter | Where-Object { $_.Status -eq 'Up' -and $_.Name -notmatch $excludeRegex -and $_.InterfaceDescription -notmatch $excludeRegex } | Select-Object -First 1).Name
  }

  $campusRoute = Find-NetRoute -RemoteIPAddress '10.24.1.200' -ErrorAction SilentlyContinue | Select-Object -First 1
  $campusRouteAlias = $campusRoute.InterfaceAlias

  $physSockopt = if ($physRoute) { @{ interface = $physRoute; domainStrategy = "UseIPv4" } } else { @{ domainStrategy = "UseIPv4" } }
  if ($campusRouteAlias -and ($campusRouteAlias -notmatch 'SCVPN|sing-tun')) {
    # Windows already routes 10.24.1.200 directly (e.g. EasyConnect/aTrust or campus Wi-Fi) -> do not override!
    $campusSockopt = @{ domainStrategy = "UseIPv4" }
    $campusDesc = "OS-Route ($campusRouteAlias)"
  } else {
    $campusIf = (Get-NetAdapter | Where-Object { $_.Status -eq 'Up' -and ($_.Name -match 'Sangfor|EasyConnect|aTrust|TAP-' -or $_.InterfaceDescription -match 'Sangfor|EasyConnect|aTrust|TAP-|SSL VPN') } | Select-Object -First 1).Name
    if (-not $campusIf) { $campusIf = $physRoute }
    $campusSockopt = if ($campusIf) { @{ interface = $campusIf; domainStrategy = "UseIPv4" } } else { @{ domainStrategy = "UseIPv4" } }
    $campusDesc = $campusIf
  }

  $cfg = [ordered]@{
    log = @{ loglevel = "warning" }
    dns = @{
      hosts = @{ "smbu.yuanwuzhi.io" = "10.24.1.200" }
      servers = @("https://223.5.5.5/dns-query", "https://1.12.12.12/dns-query")
      queryStrategy = "UseIPv4"
    }
    inbounds = @(
      @{
        tag = "socks-in"
        listen = "127.0.0.1"
        port = $ListenPort
        protocol = "socks"
        settings = @{
          auth = "password"
          accounts = @(@{ user = $SocksUser; pass = $SocksPass })
          udp = $true
        }
      }
    )
    outbounds = @(
      @{ tag = "direct-phys"; protocol = "freedom"; streamSettings = @{ sockopt = $physSockopt } },
      @{ tag = "direct-campus"; protocol = "freedom"; streamSettings = @{ sockopt = $campusSockopt } }
    )
    routing = @{
      rules = @(
        @{ type = "field"; ip = @("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"); outboundTag = "direct-campus" },
        @{ type = "field"; network = "tcp,udp"; outboundTag = "direct-phys" }
      )
    }
  }

  $xrayJsonPath = Join-Path $dir 'xray.json'
  [IO.File]::WriteAllText($xrayJsonPath, ($cfg | ConvertTo-Json -Depth 10), [System.Text.UTF8Encoding]::new($false))
  Write-Host ("Physical NIC: {0} | Campus route: {1} | Local Port: {2}" -f $physRoute, $campusDesc, $ListenPort)
}

Write-Host '============================================'
Write-Host ' CN Exit Universal Node (Windows)'
Write-Host ' Keep this window open (you can minimize it)'
Write-Host ' Press Ctrl+C to stop.'
Write-Host '============================================'

try {
  while ($true) {
    Stop-OwnXray
    try {
      $body = @{
        device_id = $deviceId
        platform  = 'windows'
        label     = $env:COMPUTERNAME
      } | ConvertTo-Json -Compress

      $lease = Invoke-RestMethod -Method Post -Uri ($nodeCfg.api_url.TrimEnd('/') + '/lease') `
        -Headers @{ 'X-Api-Key' = $nodeCfg.api_key } `
        -ContentType 'application/json' `
        -Body $body `
        -TimeoutSec 10

      $remotePort = [int]$lease.remote_port
      $localSocksPort = 28800 + ($remotePort - 11080)

      Write-XrayConfig -ListenPort $localSocksPort -SocksUser $lease.socks_user -SocksPass $lease.socks_pass

      $frpcToml = @"
serverAddr = "$($lease.server_addr)"
serverPort = $($lease.server_port)
loginFailExit = false

[auth]
method = "token"
token = "$($lease.frp_token)"

[transport]
protocol = "$($lease.transport)"

[[proxies]]
name = "$($lease.proxy_name)"
type = "tcp"
localIP = "127.0.0.1"
localPort = $localSocksPort
remotePort = $remotePort
"@
      $frpcPath = Join-Path $dir 'frpc.toml'
      [IO.File]::WriteAllText($frpcPath, $frpcToml, [System.Text.UTF8Encoding]::new($false))

      Write-Host ("Leased slot: {0} (remote port {1})" -f $lease.proxy_name, $remotePort)
      Start-Process -FilePath $xrayExe -ArgumentList 'run', '-c', "`"$(Join-Path $dir 'xray.json')`"" -WindowStyle Hidden
      Start-Sleep -Seconds 1

      & $frpcExe -c $frpcPath
    } catch {
      Write-Host ("Error: {0}" -f $_.Exception.Message)
    } finally {
      Stop-OwnXray
    }

    Write-Host 'Reconnecting in 5 seconds...'
    Start-Sleep -Seconds 5
  }
} finally {
  Stop-OwnXray
}
