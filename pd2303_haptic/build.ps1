# build.ps1 - 规范化 UTF-8 无 BOM + Unix LF 并打包正斜杠 KSU 模块 zip
$ErrorActionPreference = 'Stop'

$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
$OutZipLocal = Join-Path $Root 'pd2303_haptic_v1.4.1.zip'
$OutZipParent = Join-Path (Split-Path -Parent $Root) 'pd2303_haptic_v1.4.1.zip'

Write-Output '[1/2] Normalizing UTF-8 (no BOM) + Unix LF...'
$Utf8NoBom = New-Object System.Text.UTF8Encoding $false
$TextFiles = @(
  'module.prop',
  'customize.sh',
  'service.sh',
  'action.sh',
  'uninstall.sh',
  'scripts\common.sh',
  'scripts\waves.sh',
  'scripts\ctl.sh',
  'webroot\index.html'
)

foreach ($rel in $TextFiles) {
  $p = Join-Path $Root $rel
  if (-not (Test-Path $p)) { throw "Missing file: $p" }
  $content = [System.IO.File]::ReadAllText($p, [System.Text.Encoding]::UTF8)
  $content = $content -replace "`r`n", "`n"
  $content = $content -replace "`r", "`n"
  [System.IO.File]::WriteAllText($p, $content, $Utf8NoBom)
}

Write-Output "[2/2] Packaging KSU zip with forward slashes -> $OutZipLocal ..."
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem
if (Test-Path $OutZipLocal) { Remove-Item -Force $OutZipLocal }

$fs = [System.IO.File]::Open($OutZipLocal, [System.IO.FileMode]::Create)
$za = New-Object System.IO.Compression.ZipArchive($fs, [System.IO.Compression.ZipArchiveMode]::Create)
try {
  foreach ($rel in $TextFiles) {
    $src = Join-Path $Root $rel
    $entryName = $rel -replace '\\', '/'
    [System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile($za, $src, $entryName, [System.IO.Compression.CompressionLevel]::Optimal) | Out-Null
  }
} finally {
  $za.Dispose()
  $fs.Dispose()
}

Copy-Item -Force $OutZipLocal $OutZipParent
Write-Output "DONE: $OutZipLocal ($((Get-Item $OutZipLocal).Length) bytes)"
Write-Output "COPY: $OutZipParent"
