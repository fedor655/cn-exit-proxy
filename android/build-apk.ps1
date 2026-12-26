$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$envFile = Join-Path $root '.env'
if (-not (Test-Path $envFile)) { throw "Missing .env in $root (copy from .env.example)" }

$envMap = @{}
Get-Content $envFile | ForEach-Object {
  if ($_ -match '^\s*([^#=]+?)\s*=\s*(.*)\s*$') {
    $envMap[$matches[1]] = $matches[2]
  }
}

$apiUrl = $envMap['CN_API_URL']
$apiKey = $envMap['CN_API_KEY']
if (-not $apiUrl -or -not $apiKey) { throw 'CN_API_URL and CN_API_KEY must be set in .env' }

$manifestText = Get-Content (Join-Path $PSScriptRoot 'AndroidManifest.xml') -Raw
$versionCode = if ($manifestText -match 'android:versionCode="(\d+)"') { [int]$matches[1] } else { 1 }
$versionName = if ($manifestText -match 'android:versionName="([^"]+)"') { $matches[1] } else { '1.0' }

# Generate BuildConfig.java (gitignored)
$buildCfgPath = Join-Path $PSScriptRoot 'src\ru\cnexit\node\BuildConfig.java'
$buildCfg = @"
package ru.cnexit.node;

public final class BuildConfig {
    public static final String API_URL = "$apiUrl";
    public static final String API_KEY = "$apiKey";
    public static final int VERSION_CODE = $versionCode;
    public static final String VERSION_NAME = "$versionName";
}
"@
[IO.File]::WriteAllText($buildCfgPath, $buildCfg, [System.Text.UTF8Encoding]::new($false))

# Native frpc libraries are too big for git: fetch them from the GitHub release, always verify SHA-256
$libsDir = Join-Path $PSScriptRoot 'libs'
$libSums = @(Get-Content (Join-Path $PSScriptRoot 'libs.sha256') | Where-Object { $_.Trim() } | ForEach-Object {
  $hash, $rel = $_.Trim() -split '\s+', 2
  [pscustomobject]@{ Hash = $hash; Path = (Join-Path $libsDir $rel) }
})
if ($libSums | Where-Object { -not (Test-Path $_.Path) }) {
  $libsUrl = 'https://github.com/fedor655/cn-exit-proxy/releases/download/v2.3.0/android-libs-frpc.zip'
  $libsZip = Join-Path ([IO.Path]::GetTempPath()) ("android-libs-frpc-{0}.zip" -f [guid]::NewGuid().ToString('N'))
  Write-Host "Downloading native libraries: $libsUrl"
  [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
  $ProgressPreference = 'SilentlyContinue'
  try {
    Invoke-WebRequest -UseBasicParsing -Uri $libsUrl -OutFile $libsZip
    Expand-Archive -Path $libsZip -DestinationPath $libsDir -Force
  } finally {
    Remove-Item -Force $libsZip -ErrorAction SilentlyContinue
  }
}
foreach ($lib in $libSums) {
  if ((Get-FileHash -Algorithm SHA256 $lib.Path).Hash -ne $lib.Hash) {
    throw "SHA-256 mismatch: $($lib.Path) (update android\libs.sha256 if you replaced it on purpose)"
  }
}

$sdk = @($env:ANDROID_HOME, $env:ANDROID_SDK_ROOT, "$env:LOCALAPPDATA\Android\Sdk") | Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1
if (-not $sdk) { throw 'Android SDK not found: install it or set ANDROID_HOME' }
$bt = (Get-ChildItem "$sdk\build-tools" -ErrorAction SilentlyContinue | Sort-Object Name | Select-Object -Last 1).FullName
if (-not $bt) { throw "Android SDK build-tools not found in $sdk" }
$androidJar = (Get-ChildItem "$sdk\platforms\*\android.jar" -ErrorAction SilentlyContinue | Sort-Object FullName | Select-Object -Last 1).FullName
if (-not $androidJar) { throw "Android SDK platform (android.jar) not found in $sdk" }
if (-not (Get-Command javac -ErrorAction SilentlyContinue)) { throw 'javac not found: install JDK 11 or newer and add it to PATH' }

# Stage in ASCII-only path because Android build-tools (aapt2/apksigner) fail on Cyrillic paths
$stage = "$env:LOCALAPPDATA\cn-exit-proxy\build_stage"
if (Test-Path $stage) { Remove-Item -Recurse -Force $stage }
New-Item -ItemType Directory -Force -Path "$stage\res_compiled", "$stage\classes", "$stage\gen", "$stage\dex" | Out-Null

Copy-Item (Join-Path $PSScriptRoot 'res') "$stage\res" -Recurse -Force
Copy-Item (Join-Path $PSScriptRoot 'src') "$stage\src" -Recurse -Force
Copy-Item (Join-Path $PSScriptRoot 'libs') "$stage\libs" -Recurse -Force
Copy-Item (Join-Path $PSScriptRoot 'AndroidManifest.xml') "$stage\AndroidManifest.xml" -Force

# 1. Compile resources with aapt2
& "$bt\aapt2.exe" compile --dir "$stage\res" -o "$stage\res_compiled\res.zip"
if ($LASTEXITCODE -ne 0) { throw 'aapt2 compile failed' }

& "$bt\aapt2.exe" link `
  -I $androidJar `
  --manifest "$stage\AndroidManifest.xml" `
  --java "$stage\gen" `
  -o "$stage\unaligned.apk" `
  "$stage\res_compiled\res.zip"
if ($LASTEXITCODE -ne 0) { throw 'aapt2 link failed' }

# 2. Compile Java sources
$javaFiles = @(Get-ChildItem "$stage\src", "$stage\gen" -Filter '*.java' -Recurse | ForEach-Object { $_.FullName })
& javac --release 11 -encoding UTF-8 -cp $androidJar -d "$stage\classes" $javaFiles
if ($LASTEXITCODE -ne 0) { throw 'javac failed' }

# 3. Convert to classes.dex with d8
$classFiles = @(Get-ChildItem "$stage\classes" -Filter '*.class' -Recurse | ForEach-Object { $_.FullName })
& "$bt\d8.bat" --min-api 26 --lib $androidJar --output "$stage\dex" $classFiles
if ($LASTEXITCODE -ne 0) { throw 'd8 failed' }

# 4. Pack classes.dex + lib/*/libfrpc.so into unaligned.apk
Add-Type -AssemblyName System.IO.Compression.FileSystem
$zip = [IO.Compression.ZipFile]::Open("$stage\unaligned.apk", 'Update')
[IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip, "$stage\dex\classes.dex", 'classes.dex', 'Optimal') | Out-Null
foreach ($so in Get-ChildItem "$stage\libs" -Filter 'libfrpc.so' -Recurse) {
  $abi = $so.Directory.Name
  [IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip, $so.FullName, "lib/$abi/libfrpc.so", 'Optimal') | Out-Null
}
$zip.Dispose()

# 5. Zipalign
& "$bt\zipalign.exe" -f -p 4 "$stage\unaligned.apk" "$stage\aligned.apk"
if ($LASTEXITCODE -ne 0) { throw 'zipalign failed' }

# 6. Sign with persistent local keystore (outside git)
$ksDir = "$env:LOCALAPPDATA\cn-exit-proxy"
New-Item -ItemType Directory -Force -Path $ksDir | Out-Null
$ks = Join-Path $ksDir 'release.keystore'
if (-not (Test-Path $ks)) {
  $keytool = (Get-ChildItem "C:\Program Files\Java","C:\Program Files\Android" -Filter "keytool.exe" -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1).FullName
  if (-not $keytool) { $keytool = 'keytool' }
  & $keytool -genkeypair -v -keystore $ks -alias cnexit -keyalg RSA -keysize 2048 -validity 10000 -storepass cnexitpass -keypass cnexitpass -dname "CN=CNExit,O=CNExit,C=RU"
  if ($LASTEXITCODE -ne 0) { throw 'keytool failed' }
}

$signedAscii = "$stage\CN-Exit.apk"
& "$bt\apksigner.bat" sign --ks $ks --ks-pass pass:cnexitpass --key-pass pass:cnexitpass --out $signedAscii "$stage\aligned.apk"
if ($LASTEXITCODE -ne 0) { throw 'apksigner failed' }

& "$bt\apksigner.bat" verify $signedAscii
if ($LASTEXITCODE -ne 0) { throw 'apksigner verify failed' }

$outDir = Join-Path $root 'out'
New-Item -ItemType Directory -Force -Path $outDir | Out-Null
$finalApk = Join-Path $outDir 'CN-Exit.apk'
Copy-Item $signedAscii $finalApk -Force
Remove-Item -Recurse -Force $stage -ErrorAction SilentlyContinue

Write-Host "Built and verified APK: $finalApk"
Get-Item $finalApk | Select-Object Name, @{N='SizeMB';E={[math]::Round($_.Length/1MB, 2)}}
