<# : XIAO AUDIO LAB - one file: installs tools, builds the firmware, opens the lab in the browser.
@echo off
setlocal
set "XAL_SELF=%~f0"
if not "%~1"=="" set "XAL_MODE=%~1"
if /i "%~2"=="nobrowser" set "XAL_NOBROWSER=1"
if not defined XAL_MODE set "XAL_MODE=menu"
powershell -NoProfile -ExecutionPolicy Bypass -Command "iex ([IO.File]::ReadAllText($env:XAL_SELF))"
echo.
if not defined XAL_NOBROWSER pause
exit /b
#>

# ============================================================================
#  XIAO AUDIO LAB  -  Seeed XIAO ESP32-S3 (Sense) as a tiny audio transmitter
#   1. Downloads arduino-cli + the ESP32 core (first run only; reuses XIAO-CAM's copy if present)
#   2. Builds the ONE firmware (both roles: transmitter / USB dongle)
#   3. Opens the lab in the browser: flash boards, run tests, live view, results + CSV
#  Modes (first argument or XAL_MODE): menu | build | open | demo        XAL_NOBROWSER=1: no browser
#  XAL_PORT = web port (default 8790)   XAL_RESULTS = results folder (default: next to this file)
#  Test hooks: XAL_CATALOG = catalog json file instead of the built-in one, XAL_SETTLE_MS, XAL_CONFIRM_MS
# ============================================================================

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$LabVersion      = '0.4.2'      # bump on every release
$FirmwareVersion = '0.2'        # bump when the firmware changes (the lab then shows a flash banner)
$LabPort = 8790
if ($env:XAL_PORT) { $LabPort = [int]$env:XAL_PORT }

$Root      = Split-Path -Parent $env:XAL_SELF
$Data      = Join-Path $env:LOCALAPPDATA 'XiaoAudioLab'
$SketchDir = Join-Path $Data 'xal'
$BuildDir  = Join-Path $Data 'build'
$Fqbn      = 'esp32:esp32:XIAO_ESP32S3:PSRAM=opi,USBMode=hwcdc,CDCOnBoot=default'
$CoreVer   = '3.3.12'       # pinned ESP32 core (H8): the firmware is built and tested against this one
$Results   = if ($env:XAL_RESULTS) { $env:XAL_RESULTS } else { Join-Path $Root 'results' }

# arduino-cli + ESP32 core: reuse XIAO-CAM's install if it is there (no second 1 GB download)
$CamData = Join-Path $env:LOCALAPPDATA 'XiaoCam'
if (-not (Test-Path (Join-Path $Data 'arduino-cli\arduino-cli.exe')) -and (Test-Path (Join-Path $CamData 'arduino-cli\arduino-cli.exe')) -and (Test-Path (Join-Path $CamData 'arduino15'))) { $ToolData = $CamData } else { $ToolData = $Data }
$CliDir = Join-Path $ToolData 'arduino-cli'
$Cli    = Join-Path $CliDir 'arduino-cli.exe'
$env:ARDUINO_DIRECTORIES_DATA      = Join-Path $ToolData 'arduino15'
$env:ARDUINO_DIRECTORIES_DOWNLOADS = Join-Path $ToolData 'staging'
$env:ARDUINO_DIRECTORIES_USER      = Join-Path $ToolData 'user'
$env:ARDUINO_BOARD_MANAGER_ADDITIONAL_URLS = 'https://espressif.github.io/arduino-esp32/package_esp32_index.json'

function Say($m)  { Write-Host ""; Write-Host ">> $m" -ForegroundColor Cyan }
function Ok($m)   { Write-Host "   $m" -ForegroundColor Green }
function Warn($m) { Write-Host "   $m" -ForegroundColor Yellow }
function Run-Arduino { & $Cli @args; if ($LASTEXITCODE -ne 0) { throw "arduino-cli $($args -join ' ') failed (exit $LASTEXITCODE)" } }
function From-B64($s) { [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(($s -replace '\s', ''))) }

# ----------------------------------------------------------------------------
#  Firmware (Arduino sketch, both roles)
# ----------------------------------------------------------------------------
$Sketch = @'
##FW##
'@

# ----------------------------------------------------------------------------
#  PC side: boards, flash, run engine, analysis, results, web server (C#)
# ----------------------------------------------------------------------------
$LabCs = @'
##CS##
'@

# ----------------------------------------------------------------------------
#  Web page + test catalog (UTF-8, base64 so this file stays ASCII)
# ----------------------------------------------------------------------------
$UiB64 = @'
##UIB64##
'@
$CatalogB64 = @'
##CATB64##
'@

# ----------------------------------------------------------------------------
function Install-Tools {
  if ($ToolData -eq $CamData) { Ok "using arduino-cli + ESP32 core from XIAO-CAM ($CamData)" }
  if (-not (Test-Path $Cli)) {
    Say "Downloading arduino-cli (first time only)"
    New-Item -ItemType Directory -Force $CliDir | Out-Null
    $zip = Join-Path $Data 'arduino-cli.zip'
    Invoke-WebRequest 'https://downloads.arduino.cc/arduino-cli/arduino-cli_latest_Windows_64bit.zip' -OutFile $zip -UseBasicParsing
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    Remove-Item $CliDir -Recurse -Force -ErrorAction SilentlyContinue
    [IO.Compression.ZipFile]::ExtractToDirectory($zip, $CliDir)
    Remove-Item $zip
    Ok "arduino-cli ready"
  }
  $installed = (& $Cli core list 2>$null | Out-String) -match ('esp32:esp32\s+' + [regex]::Escape($CoreVer))
  if (-not $installed) {
    Say "Installing the ESP32 board package $CoreVer (first time only, ~1 GB, can take 5-15 min)"
    Run-Arduino core update-index
    Run-Arduino core install "esp32:esp32@$CoreVer"
    Ok "ESP32 package ready"
  }
}

function Build-Firmware {
  Say "Building the firmware ($FirmwareVersion)"
  New-Item -ItemType Directory -Force $SketchDir, $BuildDir | Out-Null
  [IO.File]::WriteAllText((Join-Path $SketchDir 'xal.ino'), $Sketch.Replace('@@FWVER@@', $FirmwareVersion))
  Run-Arduino compile --fqbn $Fqbn --output-dir $BuildDir $SketchDir
  Ok "build OK  ($BuildDir)"
}

# a lab that is still open keeps the COM ports busy: ask it to quit
function Stop-OtherLab {
  foreach ($p in $LabPort..($LabPort + 5)) {
    try {
      $r = Invoke-WebRequest "http://127.0.0.1:$p/api/state" -UseBasicParsing -TimeoutSec 2
      if ($r.Content -match '"fwExpected"') {
        Warn "Closing the lab that is still open on port $p"
        try { Invoke-WebRequest "http://127.0.0.1:$p/api/quit" -UseBasicParsing -TimeoutSec 3 | Out-Null } catch { }
        Start-Sleep -Seconds 3
      }
    } catch { }
  }
}

function Start-Lab([bool]$demo) {
  Say "Starting XIAO AUDIO LAB$(if ($demo) { ' (demo, no boards needed)' })"
  if (-not ('XLab' -as [type])) { Add-Type -TypeDefinition $LabCs -ReferencedAssemblies System.Management, System.Web.Extensions, System.Net, System.Windows.Forms }
  $lab = New-Object XLab
  $lab.Html = From-B64 $UiB64
  $lab.CatalogJson = if ($env:XAL_CATALOG) { [IO.File]::ReadAllText($env:XAL_CATALOG, [Text.Encoding]::UTF8) } else { From-B64 $CatalogB64 }
  $lab.Version = $LabVersion; $lab.FwExpected = $FirmwareVersion; $lab.Demo = $demo
  $lab.ResultsDir = $Results
  $lab.Cli = $Cli; $lab.Fqbn = $Fqbn; $lab.BuildDir = $BuildDir; $lab.SketchDir = $SketchDir
  if ($env:XAL_SETTLE_MS) { $lab.SettleMs = [int]$env:XAL_SETTLE_MS; $lab.SettleForce = $true }
  if ($env:XAL_CONFIRM_MS) { $lab.ConfirmMs = [int]$env:XAL_CONFIRM_MS }
  [XLab]::HookConsole($lab)
  $lab.Start()
  $web = New-Object XWeb $lab
  $port = $web.Start($LabPort)
  $url = "http://127.0.0.1:$port/"
  Ok "Lab is running:  $url"
  Write-Host "   Results: $Results"
  Write-Host ""
  Write-Host "   Keep this window open.  B = open the browser again,  Q = quit." -ForegroundColor White
  if (-not $env:XAL_NOBROWSER) { Start-Process $url }
  $console = $true
  while (-not $lab.QuitRequested) {
    Start-Sleep -Milliseconds 250
    if (-not $console) { continue }
    try {
      if ([Console]::KeyAvailable) {
        $k = [Console]::ReadKey($true).Key
        if ($k -eq 'Q') { break }
        if ($k -eq 'B') { Start-Process $url }
      }
    } catch { $console = $false }
  }
  Say "Stopping"
  $web.Stop()
  $lab.Shutdown()
  Ok "bye"
}

# ----------------------------------------------------------------------------
try {
  $mode = $env:XAL_MODE
  if ($mode -eq 'menu') {
    Write-Host ""
    Write-Host "  XIAO AUDIO LAB  (Seeed XIAO ESP32-S3 / S3 Sense)" -ForegroundColor Cyan
    Write-Host ""
    Write-Host "  1 = Install + build the firmware, then open the lab   (first time / new version)"
    Write-Host "  2 = Open the lab"
    Write-Host "  3 = Demo  (try the lab without boards)"
    Write-Host ""
    $c = Read-Host "Choose 1, 2 or 3 [2]"
    $mode = if ($c -eq '1') { 'install' } elseif ($c -eq '3') { 'demo' } else { 'open' }
  }
  switch ($mode) {
    'build'   { Install-Tools; Build-Firmware }
    'install' { Install-Tools; Build-Firmware; Stop-OtherLab; Start-Lab $false }
    'open'    { Stop-OtherLab; Start-Lab $false }
    'demo'    { Start-Lab $true }
    default   { throw "unknown XAL_MODE '$mode' (menu, build, install, open, demo)" }
  }
} catch {
  Write-Host ""
  Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
}
