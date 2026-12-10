$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$envFile = Join-Path $root '.env'
if (-not (Test-Path $envFile)) { throw "Missing .env in $root" }

$envMap = @{}
Get-Content $envFile | ForEach-Object {
  if ($_ -match '^\s*([^#=]+?)\s*=\s*(.*)\s*$') { $envMap[$matches[1]] = $matches[2] }
}

$cfgObj = @{
  api_url = $envMap['CN_API_URL']
  api_key = $envMap['CN_API_KEY']
}
[IO.File]::WriteAllText((Join-Path $PSScriptRoot 'node-config.json'), ($cfgObj | ConvertTo-Json), [System.Text.UTF8Encoding]::new($false))

$outDir = Join-Path $root 'out'
New-Item -ItemType Directory -Force -Path $outDir | Out-Null

$frpcBin = Join-Path $PSScriptRoot 'frpc.exe'
$xrayBin = Join-Path $PSScriptRoot 'xray.exe'
$legacyZip = Join-Path $outDir 'cn-Timofey-proxy.zip'
if ((-not (Test-Path $frpcBin) -or -not (Test-Path $xrayBin)) -and (Test-Path $legacyZip)) {
  $tmp = Join-Path $outDir '_bin_extract'
  if (Test-Path $tmp) { Remove-Item -Recurse -Force $tmp }
  Expand-Archive -Path $legacyZip -DestinationPath $tmp -Force
  Copy-Item "$tmp\cn-Timofey-proxy\frpc.exe" $frpcBin -Force
  Copy-Item "$tmp\cn-Timofey-proxy\xray.exe" $xrayBin -Force
  Remove-Item -Recurse -Force $tmp
}
if (-not (Test-Path $frpcBin) -or -not (Test-Path $xrayBin)) {
  throw 'Place frpc.exe and xray.exe in node-pc\ (or keep legacy zip in out\)'
}

$enc = [System.Text.Encoding]::ASCII
$startBat = @(
  '@echo off'
  'cd /d "%~dp0"'
  'title CN Exit Node (Keep Open)'
  ':run'
  'powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0node.ps1"'
  'if errorlevel 42 if not errorlevel 43 goto run'
) -join "`r`n"
[IO.File]::WriteAllText((Join-Path $PSScriptRoot 'start.bat'), $startBat + "`r`n", $enc)

$instBat = @(
  '@echo off'
  'cd /d "%~dp0"'
  'set "STARTUP=%APPDATA%\Microsoft\Windows\Start Menu\Programs\Startup"'
  'powershell -NoProfile -Command "$ws = New-Object -ComObject WScript.Shell; $s = $ws.CreateShortcut(''%STARTUP%\cn-exit-node.lnk''); $s.TargetPath = ''%~dp0start.bat''; $s.WorkingDirectory = ''%~dp0''; $s.WindowStyle = 7; $s.Save()"'
  'echo Autostart added (starts minimized on Windows login).'
  'pause'
) -join "`r`n"
[IO.File]::WriteAllText((Join-Path $PSScriptRoot 'install-autostart.bat'), $instBat + "`r`n", $enc)

# 1. Full zip (cn-node-win.zip)
$stage = Join-Path $outDir 'cn-node-win'
if (Test-Path $stage) { Remove-Item -Recurse -Force $stage }
New-Item -ItemType Directory -Force -Path $stage | Out-Null
foreach ($f in @('start.bat', 'install-autostart.bat', 'node.ps1', 'node-config.json', 'version.txt', 'frpc.exe', 'xray.exe')) {
  Copy-Item (Join-Path $PSScriptRoot $f) (Join-Path $stage $f) -Force
}
$zipOut = Join-Path $outDir 'cn-node-win.zip'
if (Test-Path $zipOut) { Remove-Item -Force $zipOut }
Compress-Archive -Path $stage -DestinationPath $zipOut
Remove-Item -Recurse -Force $stage

# 2. Lightweight script patch zip (cn-node-win-patch.zip) for remote auto-updates
$patchStage = Join-Path $outDir '_win_patch'
if (Test-Path $patchStage) { Remove-Item -Recurse -Force $patchStage }
New-Item -ItemType Directory -Force -Path $patchStage | Out-Null
foreach ($f in @('start.bat', 'install-autostart.bat', 'node.ps1', 'version.txt')) {
  Copy-Item (Join-Path $PSScriptRoot $f) (Join-Path $patchStage $f) -Force
}
$patchZip = Join-Path $outDir 'cn-node-win-patch.zip'
if (Test-Path $patchZip) { Remove-Item -Force $patchZip }
Compress-Archive -Path "$patchStage\*" -DestinationPath $patchZip
Remove-Item -Recurse -Force $patchStage

Write-Host "Built: $zipOut & $patchZip"
