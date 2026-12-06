# Builds XIAO-AUDIO-LAB.bat (ASCII, CRLF) from src/. Run:  powershell -NoProfile -File scripts\assemble.ps1
# ui.html / tests.json / fw.ino missing in src -> stand-ins from tests/fixtures (warned).
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$s = Join-Path $repo 'src'
$fx = Join-Path $repo 'tests\fixtures'
function Pick($name) {
  $p = Join-Path $s $name
  if (Test-Path $p) { return $p }
  $f = Join-Path $fx $name
  if (Test-Path $f) { Write-Host "WARNING: src\$name missing - using tests\fixtures\$name" -ForegroundColor Yellow; return $f }
  throw "missing src\$name (and no fixture)"
}
function B64($path) {
  $b = [IO.File]::ReadAllBytes($path)
  if ($b.Length -ge 3 -and $b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF) { $b = $b[3..($b.Length - 1)] }
  $t = [Convert]::ToBase64String($b)
  return (($t -split '(.{76})' | Where-Object { $_ }) -join "`n")
}
$m = [IO.File]::ReadAllText("$s\main.ps1")
$cat = Pick 'tests.json'
$null = [IO.File]::ReadAllText($cat, [Text.Encoding]::UTF8) | ConvertFrom-Json   # must parse
$parts = @{
  FW     = [IO.File]::ReadAllText((Pick 'fw.ino')).TrimEnd()
  CS     = [IO.File]::ReadAllText("$s\lab.cs").TrimEnd()
  UIB64  = B64 (Pick 'ui.html')
  CATB64 = B64 $cat
}
foreach ($k in $parts.Keys) {
  $c = $parts[$k]
  if ($c -match "(?m)^'@") { throw "bad $k (contains a line starting with '@)" }
  if (($c.ToCharArray() | Where-Object { [int]$_ -gt 126 }).Count) { throw "non-ascii in $k" }
  $m = $m.Replace("##$k##", $c)
}
$m = ($m -replace "`r`n", "`n") -replace "`n", "`r`n"
if (($m.ToCharArray() | Where-Object { [int]$_ -gt 126 }).Count) { throw "non-ascii" }
[IO.File]::WriteAllText((Join-Path $repo 'XIAO-AUDIO-LAB.bat'), $m, [Text.Encoding]::ASCII)
"assembled XIAO-AUDIO-LAB.bat ($([Math]::Round($m.Length / 1024)) KB)"
$lv = [regex]::Match($m, "\`$LabVersion\s*=\s*'([^']+)'").Groups[1].Value
$fv = [regex]::Match($m, "\`$FirmwareVersion\s*=\s*'([^']+)'").Groups[1].Value
@{ lab = $lv; firmware = $fv } | ConvertTo-Json | Set-Content (Join-Path $repo 'version.json') -Encoding ASCII
"version $lv / firmware $fv"
