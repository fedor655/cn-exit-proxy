param(
  [string]$DeviceId = '',
  [int]$Tail = 100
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

if (-not $DeviceId) {
  $res = Invoke-RestMethod -Method Get -Uri "$apiUrl/logs" -Headers @{ 'X-Api-Key' = $apiKey } -TimeoutSec 8
  $res.logs | Format-Table -AutoSize
} else {
  $res = Invoke-RestMethod -Method Get -Uri "$apiUrl/logs?device_id=$DeviceId&tail=$Tail" -Headers @{ 'X-Api-Key' = $apiKey } -TimeoutSec 8
  $res.lines
}
