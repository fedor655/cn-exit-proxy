$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$envFile = Join-Path $root '.env'
if (-not (Test-Path $envFile)) { throw "Missing .env in $root (copy from .env.example)" }

$envMap = @{}
Get-Content $envFile | ForEach-Object {
  if ($_ -match '^\s*([^#=]+?)\s*=\s*(.*)\s*$') { $envMap[$matches[1]] = $matches[2] }
}

$apiUrl = $envMap['CN_API_URL'].TrimEnd('/')
$apiKey = $envMap['CN_API_KEY']
$vpsHost = $envMap['CN_VPS_HOST']
$sshUser = if ($envMap['CN_VPS_SSH_USER']) { $envMap['CN_VPS_SSH_USER'] } else { 'root' }
$key = if ($envMap['CN_VPS_SSH_KEY']) {
  $envMap['CN_VPS_SSH_KEY'] -replace '^~', $env:USERPROFILE
} else {
  Join-Path $env:USERPROFILE '.ssh\id_ed25519'
}
if (-not [IO.Path]::IsPathRooted($key)) {
  # Key bundled next to .env: OpenSSH for Windows refuses keys readable by other users
  $key = Join-Path $root $key
  if (Test-Path $key) {
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    & icacls.exe $key /inheritance:r /grant:r "*${sid}:(R)" | Out-Null
  }
}
if (-not (Test-Path $key)) { throw "SSH key not found: $key" }
$vps = "$sshUser@$vpsHost"
$sshOpts = @('-o', 'StrictHostKeyChecking=accept-new', '-o', 'IdentitiesOnly=yes')

$chrome = 'C:\Program Files\Google\Chrome\Application\chrome.exe'
if (-not (Test-Path $chrome)) { $chrome = 'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe' }

function Open-SmbuChrome {
  Start-Process -FilePath $chrome -ArgumentList @(
    "--user-data-dir=$env:LOCALAPPDATA\cn-smbu-chrome",
    "--proxy-server=socks5://127.0.0.1:11080",
    # Chrome's post-quantum TLS key share (ML-KEM/Kyber) makes smbu close the connection (ERR_CONNECTION_CLOSED)
    "--disable-features=PostQuantumKyber,UseMLKEM,EncryptedClientHello",
    "--disable-quic",
    "https://smbu.yuanwuzhi.io/login"
  )
}

$listening = Get-NetTCPConnection -LocalAddress 127.0.0.1 -LocalPort 11080 -State Listen -ErrorAction SilentlyContinue
if ($listening) {
  Write-Host 'Tunnel is already running on 127.0.0.1:11080. Opening Chrome...'
  Open-SmbuChrome
  exit 0
}

$browserOpened = $false
while ($true) {
  Write-Host 'Checking online CN exit nodes...'
  $nodes = @()
  try {
    $resp = Invoke-RestMethod -Method Get -Uri "$apiUrl/nodes" -Headers @{ 'X-Api-Key' = $apiKey } -TimeoutSec 8
    if ($resp.nodes) { $nodes = @($resp.nodes) }
  } catch {
    Write-Host ("Registry API error: {0}" -f $_.Exception.Message)
  }

  if ($nodes.Count -eq 0) {
    Write-Host 'No nodes online yet. Retrying in 5s...'
    Start-Sleep -Seconds 5
    continue
  }

  $chosen = $nodes[0]
  if ($nodes.Count -gt 1) {
    $portsCsv = ($nodes | ForEach-Object { $_.bridge_port }) -join ' '
    $probeCmd = "for p in $portsCsv; do if curl -sk -m 3 --socks5-hostname 127.0.0.1:`$p -o /dev/null https://smbu.yuanwuzhi.io/login; then echo `$p; break; fi; done"
    $bestPort = (& ssh.exe -o BatchMode=yes -o ConnectTimeout=6 @sshOpts -i $key $vps $probeCmd 2>$null | Select-Object -First 1)
    if ($bestPort -match '^\d+$') {
      $match = $nodes | Where-Object { [int]$_.bridge_port -eq [int]$bestPort } | Select-Object -First 1
      if ($match) { $chosen = $match }
    }
  }

  $bridgePort = [int]$chosen.bridge_port
  Write-Host ("Using node: {0} ({1}, remote {2}) -> Local SOCKS5: 127.0.0.1:11080" -f $chosen.label, $chosen.platform, $chosen.remote_port)
  Write-Host 'Keep this window open (Ctrl+C to stop).'

  $sshProc = Start-Process -FilePath 'ssh.exe' -ArgumentList @(
    '-N', '-i', "`"$key`"",
    '-o', 'StrictHostKeyChecking=accept-new',
    '-o', 'IdentitiesOnly=yes',
    '-o', 'ExitOnForwardFailure=yes',
    '-o', 'ServerAliveInterval=30',
    '-o', 'ServerAliveCountMax=3',
    '-L', "11080:127.0.0.1:$bridgePort",
    $vps
  ) -NoNewWindow -PassThru

  Start-Sleep -Seconds 2
  if (-not $browserOpened -and -not $sshProc.HasExited) {
    $browserOpened = $true
    Open-SmbuChrome
  }

  $sshProc.WaitForExit()
  Write-Host 'Tunnel disconnected. Reconnecting in 3s...'
  Start-Sleep -Seconds 3
}
