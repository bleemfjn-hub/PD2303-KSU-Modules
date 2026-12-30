# build.ps1 — 本地编译 EqDaemon.java -> bin/pd2303_eq.jar 并打包正斜杠 KSU 模块 zip
$ErrorActionPreference = 'Stop'

$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
$OutZip = Join-Path (Split-Path -Parent $Root) 'pd2303_eq_v1.5.2.zip'

$Javac = 'C:\Program Files\Android\Android Studio\jbr\bin\javac.exe'
$Java  = 'C:\Program Files\Android\Android Studio\jbr\bin\java.exe'
$R8Jar = 'C:\Program Files\Android\Android Studio\plugins\android\lib\r8.jar'

if (-not (Test-Path $Javac)) { throw "javac not found: $Javac" }
if (-not (Test-Path $R8Jar)) { throw "r8.jar not found: $R8Jar" }

$BuildDir = Join-Path $Root '.build'
$ClassesDir = Join-Path $BuildDir 'classes'
$StubClassesDir = Join-Path $BuildDir 'stubs'
if (Test-Path $BuildDir) { Remove-Item -Recurse -Force $BuildDir }
New-Item -ItemType Directory -Force -Path $ClassesDir, $StubClassesDir | Out-Null
New-Item -ItemType Directory -Force -Path (Join-Path $Root 'bin') | Out-Null

Write-Output '[1/4] Compiling stubs & EqDaemon.java...'
$StubFiles = Get-ChildItem (Join-Path $Root 'stubs') -Recurse -Filter '*.java' | ForEach-Object { $_.FullName }
& $Javac --release 11 -encoding UTF-8 -d $StubClassesDir @StubFiles
if ($LASTEXITCODE -ne 0) { throw "javac stubs failed with code $LASTEXITCODE" }

$JavaSrc = Join-Path $Root 'java\com\pd2303\eq\EqDaemon.java'
& $Javac --release 11 -encoding UTF-8 -cp $StubClassesDir -d $ClassesDir $JavaSrc
if ($LASTEXITCODE -ne 0) { throw "javac failed with code $LASTEXITCODE" }

Write-Output '[2/4] Dexing with D8 -> bin/pd2303_eq.jar...'
$ClassFiles = @(Get-ChildItem $ClassesDir -Recurse -Filter '*.class' | ForEach-Object { $_.FullName })
$OutJar = Join-Path $Root 'bin\pd2303_eq.jar'
if (Test-Path $OutJar) { Remove-Item -Force $OutJar }
& $Java -cp $R8Jar com.android.tools.r8.D8 --min-api 28 --output $OutJar @ClassFiles
if ($LASTEXITCODE -ne 0) { throw "D8 failed with code $LASTEXITCODE" }
Write-Output "Built jar: $OutJar ($((Get-Item $OutJar).Length) bytes)"

Write-Output '[3/4] Normalizing UTF-8 (no BOM) + Unix LF...'
$Utf8NoBom = New-Object System.Text.UTF8Encoding $false
$TextFiles = @(
  'module.prop',
  'customize.sh',
  'service.sh',
  'action.sh',
  'uninstall.sh',
  'scripts\common.sh',
  'scripts\ctl.sh',
  'webroot\index.html'
)
foreach ($rel in $TextFiles) {
  $p = Join-Path $Root $rel
  $content = [System.IO.File]::ReadAllText($p, [System.Text.Encoding]::UTF8)
  $content = $content -replace "`r`n", "`n"
  $content = $content -replace "`r", "`n"
  [System.IO.File]::WriteAllText($p, $content, $Utf8NoBom)
}

Write-Output "[4/4] Packaging KSU zip with forward slashes -> $OutZip ..."
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem
if (Test-Path $OutZip) { Remove-Item -Force $OutZip }

$PackList = @(
  'module.prop',
  'customize.sh',
  'service.sh',
  'action.sh',
  'uninstall.sh',
  'bin\pd2303_eq.jar',
  'scripts\common.sh',
  'scripts\ctl.sh',
  'webroot\index.html'
)
$fs = [System.IO.File]::Open($OutZip, [System.IO.FileMode]::Create)
$za = New-Object System.IO.Compression.ZipArchive($fs, [System.IO.Compression.ZipArchiveMode]::Create)
try {
  foreach ($rel in $PackList) {
    $src = Join-Path $Root $rel
    $entryName = $rel -replace '\\', '/'
    [System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile($za, $src, $entryName, [System.IO.Compression.CompressionLevel]::Optimal) | Out-Null
  }
} finally {
  $za.Dispose()
  $fs.Dispose()
}
Remove-Item -Recurse -Force $BuildDir
Write-Output "DONE: $OutZip ($((Get-Item $OutZip).Length) bytes)"
