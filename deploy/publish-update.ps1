param(
  [switch]$ForceWin,
  [switch]$ForceAndroid,
  [string]$MinWinVersion = '',
  [int]$MinAndroidCode = 0
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$envFile = Join-Path $root '.env'
if (-not (Test-Path $envFile)) { throw "Missing .env in $root" }

$envMap = @{}
Get-Content $envFile | ForEach-Object {
  if ($_ -match '^\s*([^#=]+?)\s*=\s*(.*)\s*$') { $envMap[$matches[1]] = $matches[2] }
}

$apiUrl = $envMap['CN_API_URL'].TrimEnd('/')
$apiKey = $envMap['CN_API_KEY']
$updatesBase = $apiUrl -replace '/cn-api$', '/cn-updates'
$vpsHost = $envMap['CN_VPS_HOST']
$sshUser = if ($envMap['CN_VPS_SSH_USER']) { $envMap['CN_VPS_SSH_USER'] } else { 'root' }
$key = if ($envMap['CN_VPS_SSH_KEY']) {
  $envMap['CN_VPS_SSH_KEY'] -replace '^~', $env:USERPROFILE
} else {
  Join-Path $env:USERPROFILE '.ssh\id_ed25519'
}
$vps = "$sshUser@$vpsHost"

Write-Host '1. Building Windows node packages...'
& powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $root 'node-pc\build-node-win.ps1')
if ($LASTEXITCODE -ne 0) { throw 'Windows build failed' }

Write-Host '2. Building Android APK...'
& powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $root 'android\build-apk.ps1')
if ($LASTEXITCODE -ne 0) { throw 'Android build failed' }

$outDir = Join-Path $root 'out'
$winPatch = Join-Path $outDir 'cn-node-win-patch.zip'
$winFull = Join-Path $outDir 'cn-node-win.zip'
$apkPath = Join-Path $outDir 'CN-Exit.apk'

$winVer = (Get-Content (Join-Path $root 'node-pc\version.txt') -Raw).Trim()
$manifestXml = Get-Content (Join-Path $root 'android\AndroidManifest.xml') -Raw
$andCode = if ($manifestXml -match 'android:versionCode="(\d+)"') { [int]$matches[1] } else { 1 }
$andName = if ($manifestXml -match 'android:versionName="([^"]+)"') { $matches[1] } else { '1.0' }

$winSha = (Get-FileHash -Path $winPatch -Algorithm SHA256).Hash.ToLowerInvariant()
$apkSha = (Get-FileHash -Path $apkPath -Algorithm SHA256).Hash.ToLowerInvariant()

$versionObj = [ordered]@{
  win_version              = $winVer
  win_url                  = "$updatesBase/cn-node-win-patch.zip"
  win_sha256               = $winSha
  force_win                = [bool]$ForceWin
  min_win_version          = if ($MinWinVersion) { $MinWinVersion } else { $winVer }
  android_version_code     = $andCode
  android_version_name     = $andName
  android_url              = "$updatesBase/CN-Exit.apk"
  android_sha256           = $apkSha
  force_android            = [bool]$ForceAndroid
  min_android_version_code = if ($MinAndroidCode -gt 0) { $MinAndroidCode } else { $andCode }
}
$verJsonPath = Join-Path $outDir 'version.json'
[IO.File]::WriteAllText($verJsonPath, ($versionObj | ConvertTo-Json -Depth 5), [System.Text.UTF8Encoding]::new($false))

Write-Host '3. Uploading updates to VPS...'
& scp -i $key -o BatchMode=yes $winPatch $winFull $apkPath $verJsonPath "${vps}:/var/www/cn-updates/"
if ($LASTEXITCODE -ne 0) { throw 'scp failed' }

Write-Host '4. Verifying /cn-api/version...'
$live = Invoke-RestMethod -Method Get -Uri "$apiUrl/version" -Headers @{ 'X-Api-Key' = $apiKey } -TimeoutSec 10
Write-Host ($live | ConvertTo-Json -Compress)
