$ErrorActionPreference = 'Stop'
$dir = $PSScriptRoot
$cfgFile = Join-Path $dir 'node-config.json'
if (-not (Test-Path $cfgFile)) { throw "Missing node-config.json in $dir" }
$nodeCfg = Get-Content $cfgFile -Raw | ConvertFrom-Json
$apiUrl = $nodeCfg.api_url.TrimEnd('/')

$verFile = Join-Path $dir 'version.txt'
$localVerStr = if (Test-Path $verFile) { (Get-Content $verFile -Raw).Trim() } else { '0.0.0' }
$localVer = [version]$localVerStr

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
$xrayOutLog = Join-Path $stateDir 'xray.out.log'
$xrayErrLog = Join-Path $stateDir 'xray.err.log'
$frpcOutLog = Join-Path $stateDir 'frpc.out.log'
$frpcErrLog = Join-Path $stateDir 'frpc.err.log'

$script:LogQueue = New-Object 'System.Collections.Generic.List[string]'

function Add-NodeLog {
  param([string]$Message)
  $ts = (Get-Date).ToUniversalTime().ToString('HH:mm:ss')
  $script:LogQueue.Add("[$ts] $Message")
}

function Flush-NodeLogs {
  if ($script:LogQueue.Count -eq 0) { return }
  $batch = $script:LogQueue.ToArray()
  try {
    $payload = @{
      device_id = $deviceId
      platform  = 'windows'
      label     = $env:COMPUTERNAME
      version   = $localVerStr
      lines     = $batch
    } | ConvertTo-Json -Compress
    Invoke-RestMethod -Method Post -Uri "$apiUrl/logs" `
      -Headers @{ 'X-Api-Key' = $nodeCfg.api_key } `
      -ContentType 'application/json; charset=utf-8' `
      -Body ([System.Text.Encoding]::UTF8.GetBytes($payload)) `
      -TimeoutSec 6 | Out-Null
    $script:LogQueue.Clear()
  } catch {
    if ($script:LogQueue.Count -gt 600) {
      $script:LogQueue.RemoveRange(0, $script:LogQueue.Count - 400)
    }
  }
}

function Read-NewFileLines {
  param([string]$Path, [ref]$Offset, [string]$Prefix)
  if (-not (Test-Path $Path)) { return }
  try {
    $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    try {
      if ($fs.Length -lt $Offset.Value) { $Offset.Value = 0 }
      if ($fs.Length -gt $Offset.Value) {
        $fs.Seek($Offset.Value, [System.IO.SeekOrigin]::Begin) | Out-Null
        $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8, $true)
        $text = $sr.ReadToEnd()
        $Offset.Value = $fs.Position
        foreach ($ln in ($text -split "`r?`n")) {
          if ($ln.Trim()) { Add-NodeLog "$Prefix $ln" }
        }
      }
    } finally {
      $fs.Dispose()
    }
  } catch {
  }
}

function Stop-OwnProcesses {
  Get-CimInstance Win32_Process -Filter "Name='xray.exe' OR Name='frpc.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.ExecutablePath -in @($xrayExe, $frpcExe) } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
}

function Send-TaskResult {
  param([string]$TaskId, [string]$Action, [bool]$Ok, [string]$Output)
  try {
    $payload = @{
      device_id = $deviceId
      task_id   = $TaskId
      action    = $Action
      ok        = $Ok
      output    = $Output
    } | ConvertTo-Json -Compress
    Invoke-RestMethod -Method Post -Uri "$apiUrl/task-result" `
      -Headers @{ 'X-Api-Key' = $nodeCfg.api_key } `
      -ContentType 'application/json; charset=utf-8' `
      -Body ([System.Text.Encoding]::UTF8.GetBytes($payload)) `
      -TimeoutSec 6 | Out-Null
  } catch {
  }
}

function Invoke-NodeAction {
  param($Task, $FrpcProc, [int]$LocalSocksPort, [string]$SocksUser, [string]$SocksPass)
  $act = $Task.action
  $tid = $Task.task_id
  $ok = $true
  $out = ''
  try {
    switch ($act) {
      'ping_campus' {
        $c = New-Object System.Net.Sockets.TcpClient
        $ar = $c.BeginConnect('10.24.1.200', 443, $null, $null)
        $ok = $ar.AsyncWaitHandle.WaitOne(4000, $false) -and $c.Connected
        $c.Close()
        $out = if ($ok) { '10.24.1.200:443 OPEN' } else { '10.24.1.200:443 TIMEOUT' }
      }
      'check_ip' {
        $ip = (& curl.exe -s --max-time 6 --socks5-hostname "${SocksUser}:${SocksPass}@127.0.0.1:$LocalSocksPort" https://api.ipify.org 2>&1) -join ' '
        $out = "exit_ip=$ip"
      }
      'net_info' {
        $r = Find-NetRoute -RemoteIPAddress '10.24.1.200' -ErrorAction SilentlyContinue | Select-Object -First 1
        $ads = (Get-NetAdapter | Where-Object { $_.Status -eq 'Up' } | ForEach-Object { $_.Name }) -join ','
        $out = "up=[$ads] route_10.24=$($r.InterfaceAlias)"
      }
      'flush_logs' {
        Flush-NodeLogs
        $out = 'flushed'
      }
      'restart_node' {
        $out = 'restarting'
        Send-TaskResult -TaskId $tid -Action $act -Ok $true -Output $out
        if ($FrpcProc -and -not $FrpcProc.HasExited) { Stop-Process -Id $FrpcProc.Id -Force -ErrorAction SilentlyContinue }
        return 'restart'
      }
      'force_update' {
        if (Invoke-SelfUpdate) {
          Send-TaskResult -TaskId $tid -Action $act -Ok $true -Output 'updating'
          return 'update'
        }
        $out = 'already up to date'
      }
      default {
        $ok = $false
        $out = "unknown action: $act"
      }
    }
  } catch {
    $ok = $false
    $out = $_.Exception.Message
  }
  Add-NodeLog "Action $act ($tid) ok=$ok -> $out"
  Send-TaskResult -TaskId $tid -Action $act -Ok $ok -Output $out
  Flush-NodeLogs
  return 'ok'
}

function Test-UpdateAvailable {
  try {
    $m = Invoke-RestMethod -Method Get -Uri "$apiUrl/version" `
      -Headers @{ 'X-Api-Key' = $nodeCfg.api_key } -TimeoutSec 8
    if (-not $m.win_version -or -not $m.win_url -or -not $m.win_sha256) { return $null }
    $remoteVer = [version]$m.win_version
    $isNewer = $remoteVer -gt $localVer
    $isForced = ($m.force_win -eq $true) -and ($remoteVer -ne $localVer)
    $belowMin = $m.min_win_version -and ([version]$m.min_win_version -gt $localVer)
    if ($isNewer -or $isForced -or $belowMin) {
      return $m
    }
  } catch {
  }
  return $null
}

function Invoke-SelfUpdate {
  $m = Test-UpdateAvailable
  if (-not $m) { return $false }

  $msg = "Updating node from {0} to {1} (force={2})..." -f $localVerStr, $m.win_version, $m.force_win
  Write-Host $msg
  Add-NodeLog $msg
  Flush-NodeLogs

  $tmpZip = Join-Path $stateDir 'update.zip'
  $tmpExt = Join-Path $stateDir 'update_extract'
  if (Test-Path $tmpExt) { Remove-Item -Recurse -Force $tmpExt }
  Invoke-WebRequest -Uri $m.win_url -OutFile $tmpZip -UseBasicParsing -TimeoutSec 30

  $actualHash = (Get-FileHash -Path $tmpZip -Algorithm SHA256).Hash.ToLowerInvariant()
  if ($actualHash -ne $m.win_sha256.ToLowerInvariant()) {
    Remove-Item -Force $tmpZip -ErrorAction SilentlyContinue
    Add-NodeLog "Update SHA256 mismatch: $actualHash"
    Flush-NodeLogs
    throw "Update SHA256 mismatch: $actualHash"
  }

  Stop-OwnProcesses
  Expand-Archive -Path $tmpZip -DestinationPath $tmpExt -Force
  Get-ChildItem $tmpExt -File | Where-Object { $_.Name -ne 'node-config.json' } | ForEach-Object {
    Copy-Item $_.FullName (Join-Path $dir $_.Name) -Force
  }
  Remove-Item -Force $tmpZip -ErrorAction SilentlyContinue
  Remove-Item -Recurse -Force $tmpExt -ErrorAction SilentlyContinue
  Add-NodeLog ("Updated to {0}, restarting" -f $m.win_version)
  Flush-NodeLogs
  Write-Host ("Updated to {0}, restarting..." -f $m.win_version)
  return $true
}

function Write-XrayConfig {
  param([int]$ListenPort, [string]$SocksUser, [string]$SocksPass)

  $upAdapters = Get-NetAdapter | Where-Object { $_.Status -eq 'Up' } | ForEach-Object { "$($_.Name) ($($_.InterfaceDescription))" }
  Add-NodeLog ("Up adapters: " + ($upAdapters -join '; '))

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
  Add-NodeLog ("Find-NetRoute 10.24.1.200 -> alias=$campusRouteAlias prefix=$($campusRoute.DestinationPrefix) nexthop=$($campusRoute.NextHop)")

  $physSockopt = if ($physRoute) { @{ interface = $physRoute; domainStrategy = "UseIPv4" } } else { @{ domainStrategy = "UseIPv4" } }
  if ($campusRouteAlias -and ($campusRouteAlias -notmatch 'SCVPN|sing-tun')) {
    $campusSockopt = @{ domainStrategy = "UseIPv4" }
    $campusDesc = "OS-Route ($campusRouteAlias)"
  } else {
    $campusIf = (Get-NetAdapter | Where-Object { $_.Status -eq 'Up' -and ($_.Name -match 'Sangfor|EasyConnect|aTrust|TAP-' -or $_.InterfaceDescription -match 'Sangfor|EasyConnect|aTrust|TAP-|SSL VPN') } | Select-Object -First 1).Name
    if (-not $campusIf) { $campusIf = $physRoute }
    $campusSockopt = if ($campusIf) { @{ interface = $campusIf; domainStrategy = "UseIPv4" } } else { @{ domainStrategy = "UseIPv4" } }
    $campusDesc = $campusIf
  }

  $cfg = [ordered]@{
    log = @{ loglevel = "info" }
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
  $msg = "Physical NIC: {0} | Campus route: {1} | Local Port: {2}" -f $physRoute, $campusDesc, $ListenPort
  Write-Host $msg
  Add-NodeLog $msg
}

Write-Host '============================================'
Write-Host (" CN Exit Universal Node v{0} (Windows)" -f $localVerStr)
Write-Host ' Keep this window open (you can minimize it)'
Write-Host ' Press Ctrl+C to stop.'
Write-Host '============================================'

Add-NodeLog ("Node starting v{0} on {1} ({2})" -f $localVerStr, $env:COMPUTERNAME, [System.Environment]::OSVersion.VersionString)

try {
  while ($true) {
    Stop-OwnProcesses
    try {
      if (Invoke-SelfUpdate) { exit 42 }
    } catch {
      Write-Host ("Update check skipped: {0}" -f $_.Exception.Message)
      Add-NodeLog ("Update check error: {0}" -f $_.Exception.Message)
    }

    try {
      $body = @{
        device_id = $deviceId
        platform  = 'windows'
        label     = $env:COMPUTERNAME
      } | ConvertTo-Json -Compress

      $lease = Invoke-RestMethod -Method Post -Uri "$apiUrl/lease" `
        -Headers @{ 'X-Api-Key' = $nodeCfg.api_key } `
        -ContentType 'application/json' `
        -Body $body `
        -TimeoutSec 10

      $remotePort = [int]$lease.remote_port
      $localSocksPort = 28800 + ($remotePort - 11080)

      Add-NodeLog ("Lease granted: {0} remote_port={1} bridge_port={2}" -f $lease.proxy_name, $remotePort, $lease.bridge_port)
      Write-XrayConfig -ListenPort $localSocksPort -SocksUser $lease.socks_user -SocksPass $lease.socks_pass

      $frpcToml = @"
serverAddr = "$($lease.server_addr)"
serverPort = $($lease.server_port)
loginFailExit = false
log.level = "info"
log.disablePrintColor = true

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
      Remove-Item -Force $xrayOutLog, $xrayErrLog, $frpcOutLog, $frpcErrLog -ErrorAction SilentlyContinue

      Start-Process -FilePath $xrayExe -ArgumentList 'run', '-c', "`"$(Join-Path $dir 'xray.json')`"" `
        -RedirectStandardOutput $xrayOutLog -RedirectStandardError $xrayErrLog -WindowStyle Hidden
      Start-Sleep -Seconds 1

      $frpcProc = Start-Process -FilePath $frpcExe -ArgumentList '-c', "`"$frpcPath`"" `
        -RedirectStandardOutput $frpcOutLog -RedirectStandardError $frpcErrLog -WindowStyle Hidden -PassThru

      [long]$xo = 0; [long]$xe = 0; [long]$fo = 0; [long]$fe = 0
      $lastUpdateCheck = Get-Date
      $lastTaskCheck = Get-Date
      while (-not $frpcProc.HasExited) {
        Start-Sleep -Seconds 5
        Read-NewFileLines -Path $xrayOutLog -Offset ([ref]$xo) -Prefix '[xray]'
        Read-NewFileLines -Path $xrayErrLog -Offset ([ref]$xe) -Prefix '[xray-err]'
        Read-NewFileLines -Path $frpcOutLog -Offset ([ref]$fo) -Prefix '[frpc]'
        Read-NewFileLines -Path $frpcErrLog -Offset ([ref]$fe) -Prefix '[frpc-err]'
        Flush-NodeLogs

        if (((Get-Date) - $lastTaskCheck).TotalSeconds -ge 15) {
          $lastTaskCheck = Get-Date
          try {
            $tResp = Invoke-RestMethod -Method Get -Uri "$apiUrl/tasks?device_id=$deviceId" `
              -Headers @{ 'X-Api-Key' = $nodeCfg.api_key } -TimeoutSec 5
            foreach ($t in @($tResp.tasks)) {
              $res = Invoke-NodeAction -Task $t -FrpcProc $frpcProc -LocalSocksPort $localSocksPort -SocksUser $lease.socks_user -SocksPass $lease.socks_pass
              if ($res -eq 'update') { exit 42 }
              if ($res -eq 'restart') { break }
            }
          } catch {
          }
        }

        if (((Get-Date) - $lastUpdateCheck).TotalSeconds -ge 60) {
          $lastUpdateCheck = Get-Date
          if (Test-UpdateAvailable) {
            Write-Host 'New update detected while running; applying...'
            Add-NodeLog 'New update detected while running; stopping frpc to apply'
            if (-not $frpcProc.HasExited) { Stop-Process -Id $frpcProc.Id -Force -ErrorAction SilentlyContinue }
            if (Invoke-SelfUpdate) { exit 42 }
          }
        }
      }
      Read-NewFileLines -Path $xrayOutLog -Offset ([ref]$xo) -Prefix '[xray]'
      Read-NewFileLines -Path $xrayErrLog -Offset ([ref]$xe) -Prefix '[xray-err]'
      Read-NewFileLines -Path $frpcOutLog -Offset ([ref]$fo) -Prefix '[frpc]'
      Read-NewFileLines -Path $frpcErrLog -Offset ([ref]$fe) -Prefix '[frpc-err]'
      Add-NodeLog ("frpc exited with code {0}" -f $frpcProc.ExitCode)
      Flush-NodeLogs
    } catch {
      Write-Host ("Error: {0}" -f $_.Exception.Message)
      Add-NodeLog ("Loop error: {0}" -f $_.Exception.Message)
      Flush-NodeLogs
    } finally {
      Stop-OwnProcesses
    }

    Write-Host 'Reconnecting in 5 seconds...'
    Start-Sleep -Seconds 5
  }
} finally {
  Add-NodeLog 'Node stopping (finally)'
  Flush-NodeLogs
  Stop-OwnProcesses
}
