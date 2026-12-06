# Validates src/tests.json against the spec (config keys/values, schema, unique ids).
# PowerShell 5 compatible. Exit 0 = OK, 1 = errors.
param([string]$Path = (Join-Path $PSScriptRoot '..\src\tests.json'))
$ErrorActionPreference = 'Stop'
$raw = [IO.File]::ReadAllText((Resolve-Path $Path), [Text.Encoding]::UTF8)
$cat = $raw | ConvertFrom-Json
$errs = New-Object System.Collections.ArrayList
function Err($m) { [void]$errs.Add($m) }

$enum = @{
  link = @('usb','udp','tcp','espnow','ble'); rate = @('8000','16000','22050','32000','44100')
  codec = @('pcm16','pcm8','ulaw','adpcm'); frame_ms = @('10','20','40','60'); cpu = @('80','160','240')
  wifi_ps = @('none','min','max'); ble_phy = @('1m','2m'); stream = @('0','1'); src = @('mic','tone','silence')
  radio = @('0','1'); led = @('0','1')
}
$range = @{ txpwr = @(2,20); gain = @(0,30); ch = @(1,13) }
$signals = @('tone1k','sweep','silence','clicks','speech','none')
$metrics = @('level_dbfs','peak_dbfs','floor_dbfs','snr_db','thd_pct','fr','dc','clip','kbps','loss_pct',
  'dropouts','dropout_max_ms','jitter_ms','rssi_avg','rssi_min','rtt_ms','temp_c','heap','latency_ms')
$manual = @('mA_avg','mA_peak','uA_sleep','V','V_sag','distance_m','obstacle','rating','notes')

function Test-Val($id, $k, $v) {
  $s = [string]$v
  if ($enum.ContainsKey($k)) { if ($enum[$k] -notcontains $s) { Err "$id : $k = '$s' not in [$($enum[$k] -join ',')]" } ; return }
  if ($range.ContainsKey($k)) {
    $n = 0; if (-not [int]::TryParse($s, [ref]$n) -or $n -lt $range[$k][0] -or $n -gt $range[$k][1]) { Err "$id : $k = '$s' out of $($range[$k][0])..$($range[$k][1])" }
    return
  }
  if ($k -eq 'sleep') { if ($s -notmatch '^(none|(light|deep):[1-9][0-9]*)$') { Err "$id : sleep = '$s' illegal" } ; return }
  Err "$id : unknown config key '$k'"
}

$stageIds = @{}
foreach ($st in $cat.stages) { if (-not $st.name) { Err "stage $($st.id) has no name" }; $stageIds[[string]$st.id] = 0 }
if ($stageIds.Count -ne 6) { Err "expected 6 stages, got $($stageIds.Count)" }

$ids = @{}
foreach ($t in $cat.tests) {
  $id = $t.id
  if (-not $id) { Err 'test without id'; continue }
  if ($ids.ContainsKey($id)) { Err "duplicate id $id" } else { $ids[$id] = 1 }
  foreach ($f in 'title','why') { if (-not $t.$f) { Err "$id : missing $f" } }
  if (-not $stageIds.ContainsKey([string]$t.stage)) { Err "$id : bad stage $($t.stage)" } else { $stageIds[[string]$t.stage]++ }
  if (@($t.setup).Count -lt 1) { Err "$id : setup empty" }
  if ($null -eq $t.params) { Err "$id : params missing" } else {
    foreach ($p in $t.params.PSObject.Properties) { Test-Val $id $p.Name $p.Value }
  }
  if ($null -ne $t.sweep) {
    if (-not $t.sweep.key) { Err "$id : sweep without key" }
    elseif (@($t.sweep.values).Count -lt 2) { Err "$id : sweep needs >= 2 values" }
    else { foreach ($v in $t.sweep.values) { Test-Val $id $t.sweep.key $v } }
    if ($t.params -and ($t.params.PSObject.Properties.Name -contains $t.sweep.key)) { Err "$id : sweep key $($t.sweep.key) also in params" }
  }
  if ($null -ne $t.manual_sweep) {
    if ($manual -notcontains $t.manual_sweep.field) { Err "$id : manual_sweep field '$($t.manual_sweep.field)' not a manual field" }
    if (@($t.manual_sweep.values).Count -lt 2) { Err "$id : manual_sweep needs >= 2 values" }
    if ($null -ne $t.sweep) { Err "$id : both sweep and manual_sweep" }
  }
  $n = 0.0; if (-not [double]::TryParse([string]$t.step_s, [ref]$n) -or $n -le 0) { Err "$id : bad step_s" }
  if ($signals -notcontains $t.signal) { Err "$id : bad signal '$($t.signal)'" }
  if (@($t.metrics).Count -lt 1) { Err "$id : no metrics" }
  foreach ($m in $t.metrics) { if ($metrics -notcontains $m) { Err "$id : unknown metric '$m'" } }
  foreach ($m in $t.manual) { if ($manual -notcontains $m) { Err "$id : unknown manual field '$m'" } }
}

$total = @($cat.tests).Count
Write-Host ("tests: {0}" -f $total)
foreach ($st in $cat.stages) { Write-Host ("  stage {0} {1}: {2}" -f $st.id, $st.name, $stageIds[[string]$st.id]) }
if ($total -lt 35 -or $total -gt 50) { Err "test count $total outside 35..50" }
if ($errs.Count) { $errs | ForEach-Object { Write-Host "ERR $_" }; Write-Host "FAIL ($($errs.Count) errors)"; exit 1 }
Write-Host 'OK'; exit 0
