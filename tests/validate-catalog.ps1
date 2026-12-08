# Validates src/tests.json against the specs (2026-12-06 base + 2026-12-07 guided mode + 0.3 regular cable / wiring):
# config keys/values, schema, unique ids, guided-mode fields (mode, cards, waits, tokens, gear),
# wiring {diagram, steps} on every test, no cut-cable leftovers (cable field, 'cut' / Hebrew 'cut' wording).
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
$modes = @('power','usb','radio')
$waits = @('next','mic_usb_on','mic_usb_off','mic_link','mic_gone')
$diagrams = @('usb','dongle_usb','supply','supply_meters','scope','radio','radio_usb','battery')
# 0.3: the cut cable is gone (owner 08.12). Reject 'cut' and the Hebrew word for cut (escaped: file is ASCII for PS5)
$cutRx = '(?i)\bcut\b|\u05D7\u05EA\u05D5[\u05DA\u05DB]'
$heb = '[\u0590-\u05FF]'
# UI never shows these board words (TX, RX, Hebrew transmitter/receiver; escaped: file is ASCII for PS5) (owner decision 07.12); use {mic} / {dongle}
$banned = '(?<![A-Za-z])(TX|RX)(?![A-Za-z])|\u05DE\u05E9\u05D3\u05E8|\u05E7\u05D5\u05DC\u05D8|Sense-A'

function Test-Text($id, $where, $s, $allowValue) {
  if (-not $s) { Err "$id : empty text in $where"; return }
  foreach ($m in [regex]::Matches($s, '\{([^}]*)\}')) {
    $tok = $m.Groups[1].Value
    if ($tok -eq 'value') { if (-not $allowValue) { Err "$id : {value} only allowed in each cards ($where)" } }
    elseif (@('mic','dongle') -notcontains $tok) { Err "$id : unknown token {$tok} in $where" }
  }
  if ($s -match $banned) { Err "$id : banned board word in $where : '$($Matches[0])'" }
  if ($s -match $cutRx) { Err "$id : cut-cable wording in $where : '$($Matches[0])'" }
}

function Test-Cards($id, $name, $cards, $allowValue) {
  if ($null -eq $cards) { return }
  $i = 0
  foreach ($c in @($cards)) {
    $i++; $w = "$name[$i]"
    if ($null -eq $c -or $c -is [string]) { Err "$id : $w is not a card object"; continue }
    Test-Text $id $w $c.text $allowValue
    if ($c.text -and $c.text -notmatch $heb) { Err "$id : $w text not Hebrew" }
    if ($waits -notcontains $c.wait) { Err "$id : $w bad wait '$($c.wait)'" }
    if ($c.PSObject.Properties.Name -contains 'cable') { Err "$id : $w has a cable field (cable modes removed in 0.3)" }
  }
}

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
if ($stageIds.Count -ne 7) { Err "expected 7 stages (0..6), got $($stageIds.Count)" }
foreach ($k in 0..6) { if (-not $stageIds.ContainsKey([string]$k)) { Err "stage $k missing" } }

$ids = @{}
foreach ($t in $cat.tests) {
  $id = $t.id
  if (-not $id) { Err 'test without id'; continue }
  if ($ids.ContainsKey($id)) { Err "duplicate id $id" } else { $ids[$id] = 1 }
  foreach ($f in 'title','why') { if (-not $t.$f) { Err "$id : missing $f" } elseif ($t.$f -notmatch $heb) { Err "$id : $f not Hebrew" } }
  if ($t.title -match '\{') { Err "$id : tokens not allowed in title" }
  if ($t.title -match $banned) { Err "$id : banned board word in title" }
  Test-Text $id 'why' $t.why $false
  foreach ($s in @($t.setup)) { Test-Text $id 'setup' $s $false }
  foreach ($g in @($t.gear)) { if ($g -is [string] -and $g -match $cutRx) { Err "$id : cut-cable wording in gear" } }
  if ($t.title -match $cutRx) { Err "$id : cut-cable wording in title" }
  # wiring (0.3): diagram id the UI can draw + numbered physical steps
  if ($null -eq $t.wiring) { Err "$id : wiring missing" } else {
    if ($diagrams -notcontains $t.wiring.diagram) { Err "$id : wiring.diagram '$($t.wiring.diagram)' not in [$($diagrams -join ',')]" }
    $ws = @($t.wiring.steps | Where-Object { $_ -ne $null })
    if ($ws.Count -lt 1) { Err "$id : wiring.steps empty" }
    $k = 0; foreach ($s in $ws) { $k++; if (-not ($s -is [string])) { Err "$id : wiring.steps[$k] not a string"; continue }; Test-Text $id "wiring.steps[$k]" $s $false; if ($s -notmatch $heb) { Err "$id : wiring.steps[$k] not Hebrew" } }
  }
  # guided mode (spec 2026-12-07)
  if ($modes -notcontains $t.mode) { Err "$id : mode '$($t.mode)' not in [$($modes -join ',')]" }
  if ($null -ne $t.record -and -not ($t.record -is [bool])) { Err "$id : record must be true/false" }
  if ($null -ne $t.needs_usb_unplug -and -not ($t.needs_usb_unplug -is [bool])) { Err "$id : needs_usb_unplug must be true/false" }
  if ($null -ne $t.settle_s) { $n = 0.0; if (-not [double]::TryParse([string]$t.settle_s, [ref]$n) -or $n -lt 0) { Err "$id : bad settle_s" } }
  if ($null -ne $t.repeat) { $n = 0; if (-not [int]::TryParse([string]$t.repeat, [ref]$n) -or $n -lt 1) { Err "$id : repeat must be integer >= 1" } }
  $gear = @(); if ($null -ne $t.gear) { $gear = @($t.gear) }
  if ($t.mode -eq 'power' -and $gear.Count -lt 1) { Err "$id : power test without gear" }
  foreach ($g in $gear) { if (-not $g -or $g -is [array]) { Err "$id : bad gear item" } }
  $nCards = 0; foreach ($f in 'prep','each') { if ($null -ne $t.$f) { $nCards += @($t.$f).Count } }
  if ($nCards -lt 1) { Err "$id : no prep or each cards" }
  Test-Cards $id 'prep' $t.prep $false
  Test-Cards $id 'each' $t.each $true
  Test-Cards $id 'finish' $t.finish $false
  if ($t.record -eq $false -and $t.signal -ne 'none') { Err "$id : record false but signal '$($t.signal)'" }
  if ($t.params -and $t.params.radio -eq 0 -and $t.params.link -and $t.params.link -ne 'usb') { Err "$id : radio 0 with link $($t.params.link)" }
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
