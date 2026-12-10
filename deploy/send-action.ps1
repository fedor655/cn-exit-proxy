param(
  [Parameter(Mandatory=$true)][string]$DeviceId,
  [Parameter(Mandatory=$true)][ValidateSet('ping_campus','check_ip','net_info','restart_node','force_update','flush_logs')][string]$Action
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$envFile = Join-Path $root '.env'
$envMap = @{}
Get-Content $envFile | ForEach-Object {
  if ($_ -match '^\s*([^#=]+?)\s*=\s*(.*)\s*$') { $envMap[$matches[1]] = $matches[2] }
}
$apiUrl = $envMap['CN_API_URL'].TrimEnd('/')
$apiKey = $envMap['CN_API_KEY']

$body = @{ device_id = $DeviceId; action = $Action } | ConvertTo-Json -Compress
$res = Invoke-RestMethod -Method Post -Uri "$apiUrl/tasks" `
  -Headers @{ 'X-Api-Key' = $apiKey } `
  -ContentType 'application/json; charset=utf-8' `
  -Body $body -TimeoutSec 8
Write-Host ("Queued: " + ($res.queued | ConvertTo-Json -Compress))
