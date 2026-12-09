# Headless end-to-end test of the assembled XIAO-AUDIO-LAB.bat in demo mode (no boards).
# Run:  powershell -NoProfile -File tests\test-demo.ps1        (-NoAssemble to test the bat as it is)
param([switch]$NoAssemble)
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
if (-not $NoAssemble) { & powershell -NoProfile -File (Join-Path $repo 'scripts\assemble.ps1') | Out-Host; if ($LASTEXITCODE -ne 0) { throw 'assemble failed: the bat would be stale' } }
$bat = Join-Path $repo 'XIAO-AUDIO-LAB.bat'
$fail = 0
function Check($name, $ok) { if ($ok) { Write-Host "PASS $name" -ForegroundColor Green } else { Write-Host "FAIL $name" -ForegroundColor Red; $script:fail++ } }
function IsNum($v) { return ($v -is [int] -or $v -is [long] -or $v -is [double] -or $v -is [decimal]) }

# free port + temp results folder
$port = 8890; while ($true) { try { $l = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, $port); $l.Start(); $l.Stop(); break } catch { $port++ } }
$out = Join-Path $env:TEMP ("xal-demo-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
New-Item -ItemType Directory $out | Out-Null
[IO.File]::WriteAllText((Join-Path $out 'settings.json'), '{"cable":"cut"}')   # an old v0.2 settings file must load as regular
$base = "http://127.0.0.1:$port"

# catalog = the real one + small guided test entries (mode / record / prep / each / finish / repeat / settle_s / gear)
$extra = @'
{ "id": "zz-power", "stage": 1, "title": "guided power test", "mode": "power", "record": false, "settle_s": 15, "repeat": 2,
  "gear": ["supply", "meter A"], "wiring": { "diagram": "supply_meters", "steps": ["supply + to meter A mA", "meter A COM to BAT+"] }, "params": { "link": "usb", "radio": 0, "stream": 0, "src": "silence" },
  "sweep": { "key": "cpu", "values": [80, 160] }, "step_s": 1, "signal": "none", "metrics": ["temp_c"], "manual": ["mA_avg", "V", "notes"],
  "prep": [ { "text": "supply 3.90 V, limit 500 mA", "wait": "next" }, { "text": "regular cable only", "wait": "next", "cable": "regular" } ],
  "each": [ { "text": "cpu {value} MHz: meter A on mA", "wait": "next" } ],
  "finish": [ { "text": "supply off", "wait": "next" } ] },
{ "id": "zz-power-radio", "stage": 1, "title": "power test, radio on", "mode": "power", "record": false, "params": { "link": "espnow", "radio": 1, "stream": 1 },
  "step_s": 1, "signal": "none", "metrics": ["temp_c"], "manual": [] },
{ "id": "zz-usb", "stage": 2, "title": "guided usb test", "mode": "usb", "params": { "link": "usb", "txpwr": 7, "src": "tone" },
  "step_s": 1, "signal": "none", "metrics": ["level_dbfs"], "manual": [] },
'@
$catText = [IO.File]::ReadAllText((Join-Path $repo 'src\tests.json'), [Text.Encoding]::UTF8)
$mt = [regex]::Match($catText, '"tests"\s*:\s*\[')
if (-not $mt.Success) { throw 'src\tests.json has no "tests" array' }
$catFile = Join-Path $out 'catalog-test.json'
[IO.File]::WriteAllText($catFile, $catText.Insert($mt.Index + $mt.Length, "`n" + $extra + "`n"), (New-Object Text.UTF8Encoding $false))
$null = [IO.File]::ReadAllText($catFile, [Text.Encoding]::UTF8) | ConvertFrom-Json   # must parse

$psi = New-Object Diagnostics.ProcessStartInfo 'cmd.exe', ('/c "' + $bat + '"')
$psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
$psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.RedirectStandardInput = $true
foreach ($kv in @{ XAL_MODE = 'demo'; XAL_NOBROWSER = '1'; XAL_PORT = "$port"; XAL_RESULTS = $out; XAL_SETTLE_MS = '600'; XAL_CONFIRM_MS = '2500'; XAL_CATALOG = $catFile }.GetEnumerator()) { $psi.EnvironmentVariables[$kv.Key] = $kv.Value }
$proc = [Diagnostics.Process]::Start($psi)
$proc.StandardInput.Close()
$logOut = $proc.StandardOutput.ReadToEndAsync(); $logErr = $proc.StandardError.ReadToEndAsync()
Write-Host "started cmd PID $($proc.Id) on port $port, results $out"

$wc = New-Object Net.WebClient; $wc.Encoding = [Text.Encoding]::UTF8
function GetBytes($path) { return (New-Object Net.WebClient).DownloadData("$base$path") }
function GetJson($path) { $c = New-Object Net.WebClient; $c.Encoding = [Text.Encoding]::UTF8; return ($c.DownloadString("$base$path") | ConvertFrom-Json) }
function Post($path, $obj) {
  $c = New-Object Net.WebClient; $c.Headers['Content-Type'] = 'application/json; charset=utf-8'
  $b = $c.UploadData("$base$path", 'POST', [Text.Encoding]::UTF8.GetBytes(($obj | ConvertTo-Json -Depth 6 -Compress)))
  return ([Text.Encoding]::UTF8.GetString($b) | ConvertFrom-Json)
}
# answer any next / input card of the running run (old-style tests now pass through guided cards)
function Hands($g) {   # the owner's hands on the simulated USB cable for auto cards
  if ($g.wait -eq 'mic_usb_off') { $null = Post '/api/demo/usb' @{ on = $false } } elseif ($g.wait -eq 'mic_usb_on') { $null = Post '/api/demo/usb' @{ on = $true } }
}
function Pump { $q = (GetJson '/api/state').run; if ($q -and $q.state -eq 'running' -and $q.guide) { if ($q.guide.kind -eq 'next' -or $q.guide.kind -eq 'input') { $null = Post '/api/next' @{} } else { Hands $q.guide } }; return $q }
function WaitFor([scriptblock]$cond, $secs) { $t = 0; while ($t -lt $secs * 4) { try { if (& $cond) { return $true } } catch { }; Start-Sleep -Milliseconds 250; $t++ }; return $false }

$pids = @()
try {
  Check 'host answers /api/state' (WaitFor { (GetJson '/api/state').demo -eq $true } 90)
  $pids = @($proc.Id) + @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$($proc.Id)" | ForEach-Object { $_.ProcessId })
  Check 'boards report status' (WaitFor { $s = GetJson '/api/state'; @($s.boards | Where-Object { $_.sta }).Count -eq 2 } 15)
  $s = GetJson '/api/state'
  Check "state shape: version=$($s.version) fwExpected=$($s.fwExpected) port=$($s.port)" ($s.version -and $s.fwExpected -and $s.port -eq $port -and $s.resultsDir -eq $out)
  $tx = $s.boards | Where-Object { $_.role -eq 'tx' }; $rx = $s.boards | Where-Object { $_.role -eq 'rx' }
  Check "two boards: tx $($tx.port) ($($tx.model)) + rx $($rx.port) ($($rx.model)), fw ok" ($tx -and $rx -and $tx.ok -and $rx.ok -and $tx.mac -and $tx.model -eq 'S3 Sense')
  Check "link espnow, peer connected ($($s.link), $($rx.sta.peer))" ($s.link -eq 'espnow' -and $rx.sta.peer -eq 'connected')
  Check 'tx status relayed through the dongle' ($null -ne $rx.remote -and $rx.remote.relay -eq 1)
  Check "live block: board=$($s.live.board) level=$($s.live.levelDb)" ($s.live.board -eq $rx.port -and (IsNum $s.live.rate))

  $html = [Text.Encoding]::UTF8.GetString((GetBytes '/'))
  Check 'GET / serves the UI' ($html -match '<html' -and $html -match 'dir="rtl"')
  $cat = GetJson '/api/catalog'
  Check "catalog: $(@($cat.tests).Count) tests, $(@($cat.stages).Count) stages" (@($cat.tests).Count -gt 0 -and @($cat.stages).Count -ge 6)

  # ---- live pcm ----
  Check 'live pcm arrives' (WaitFor { (GetJson '/api/live/pcm?since=0').samples.Count -gt 100 } 10)
  $p = GetJson '/api/live/pcm?since=0'; Start-Sleep -Milliseconds 400; $p2 = GetJson "/api/live/pcm?since=$($p.next)"
  Check "live pcm since: rate $($p2.rate), $($p2.samples.Count) new samples, next grows" ($p2.rate -eq 16000 -and $p2.next -gt $p.next -and $p2.samples.Count -gt 0 -and $p2.samples.Count -le 2 * 16000)

  # ---- raw commands: txpwr through the dongle relay moves RSSI ----
  $rssi20 = (GetJson '/api/state').boards | Where-Object { $_.role -eq 'rx' } | ForEach-Object { $_.sta.rssi }
  Check 'cmd tx set txpwr 2' ((Post '/api/cmd' @{ port = $rx.port; line = 'tx set txpwr 2' }).ok)
  Check 'cmd tx apply' ((Post '/api/cmd' @{ port = $rx.port; line = 'tx apply' }).ok)
  Check 'relayed config reached the transmitter' (WaitFor { ((GetJson '/api/state').boards | Where-Object { $_.role -eq 'tx' }).sta.cfg.txpwr -eq 2 } 5)
  Start-Sleep 2
  $rssi2 = (GetJson '/api/state').boards | Where-Object { $_.role -eq 'rx' } | ForEach-Object { $_.sta.rssi }
  Check "rssi drops with txpwr ($rssi20 -> $rssi2)" ($rssi2 -lt $rssi20 - 8)
  $null = Post '/api/cmd' @{ port = $rx.port; line = 'tx set txpwr 20' }; $null = Post '/api/cmd' @{ port = $rx.port; line = 'tx apply' }
  Check 'cmd to unknown port refused' (-not (Post '/api/cmd' @{ port = 'COM99'; line = 'get' }).ok)
  Check 'cmd with newline refused' (-not (Post '/api/cmd' @{ port = $rx.port; line = "get`nreboot" }).ok)

  # ---- nick ----
  Check 'nick saved' ((Post '/api/nick' @{ mac = $tx.mac; nick = 'Sense-A' }).ok)
  Check 'nick shows in state' (WaitFor { ((GetJson '/api/state').boards | Where-Object { $_.role -eq 'tx' }).nick -eq 'Sense-A' } 4)
  Check 'boards.json written' (Test-Path (Join-Path $out 'boards.json'))

  # ---- flash (fake progress in demo) ----
  Check 'flash starts' ((Post '/api/flash' @{ port = $tx.port; role = 'tx' }).ok)
  Check 'flash shows progress' (WaitFor { $f = (GetJson '/api/state').flash; $f.pct -gt 0 -and -not $f.done } 5)
  Check 'flash finishes ok' (WaitFor { $f = (GetJson '/api/state').flash; $f.done -and $f.ok -and $f.pct -eq 100 } 15)
  Check 'board back after flash, still tx' (WaitFor { $b = (GetJson '/api/state').boards | Where-Object { $_.port -eq $tx.port }; $b.ok -and $b.role -eq 'tx' } 6)
  Check 'bad flash role refused' (-not (Post '/api/flash' @{ port = $tx.port; role = 'xx' }).ok)

  # ---- one sweep test end to end ----
  $t = @($cat.tests | Where-Object { $_.id -notlike 'zz-*' -and $_.sweep -and $_.sweep.key -eq 'src' -and @($_.sweep.values) -contains 'tone' })[0]
  if (-not $t) { $t = @($cat.tests | Where-Object { $_.id -notlike 'zz-*' -and $_.sweep })[0] }
  $nv = @($t.sweep.values).Count
  Write-Host "running sweep test $($t.id) ($($t.sweep.key) = $(@($t.sweep.values) -join ','))"
  $r = Post '/api/run' @{ testId = $t.id; stepS = 3 }
  Check "run starts (runId $($r.runId))" ($r.ok -and $r.runId)
  Check 'second run refused while running' (-not (Post '/api/run' @{ testId = $t.id }).ok)
  Check 'run state shows running' ((GetJson '/api/state').run.state -eq 'running')
  Check 'run finishes' (WaitFor { (Pump).state -eq 'done' } (20 + $nv * 8))
  $null = Post '/api/demo/usb' @{ on = $true }
  $rs = (GetJson '/api/state').run
  Check "run state: step $($rs.step)/$($rs.steps)" ($rs.step -eq $nv -and $rs.steps -eq $nv)
  $rdir = Join-Path $out ($r.runId -replace '/', '\')
  Check "run folder results\<date>\<test>-<HHmmss> ($($r.runId))" ($r.runId -match "^\d{4}-\d{2}-\d{2}/$([regex]::Escape($t.id))-\d{6}$" -and (Test-Path "$rdir\run.json"))
  $run = [IO.File]::ReadAllText("$rdir\run.json", [Text.Encoding]::UTF8) | ConvertFrom-Json
  Check "run.json: $(@($run.steps).Count) steps, state $($run.state)" (@($run.steps).Count -eq $nv -and $run.state -eq 'done' -and $run.testId -eq $t.id)
  foreach ($st in $run.steps) {
    $w = Join-Path $rdir $st.wav; $wb = [IO.File]::ReadAllBytes($w)
    Check "step $($st.n) ($($st.key)=$($st.value)): wav $($wb.Length) bytes" ($wb.Length -gt 44 + 16000 * 2 * 2 -and [Text.Encoding]::ASCII.GetString($wb, 0, 4) -eq 'RIFF')
    $m = $st.metrics
    $nums = @('level_dbfs', 'peak_dbfs', 'floor_dbfs', 'snr_db', 'dc', 'clip', 'kbps', 'loss_pct', 'dropouts', 'jitter_ms', 'rssi_avg', 'rssi_min', 'rtt_ms', 'temp_c', 'heap') | Where-Object { -not (IsNum $m.$_) }
    Check "step $($st.n) metrics are numbers (missing: $($nums -join ','))" ($nums.Count -eq 0)
    Check "step $($st.n) cfg has $($t.sweep.key)" ("$($st.cfg.($t.sweep.key))" -eq "$($st.value)")
    if ($st.value -eq 'tone') {
      Check "tone step: SNR > 20 dB ($($m.snr_db)), THD number ($($m.thd_pct)), level ~-12 ($($m.level_dbfs))" ($m.snr_db -gt 20 -and (IsNum $m.thd_pct) -and [Math]::Abs($m.level_dbfs + 12) -lt 1.5)
    }
  }
  Check "loss is low at 2 m ($($run.steps[0].metrics.loss_pct) %)" ($run.steps[0].metrics.loss_pct -lt 10)

  # ---- manual fields / rating / notes / done ----
  $hb = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('16nXnNeV150='))   # Hebrew test text
  Check 'manual fields saved' ((Post '/api/step' @{ runId = $r.runId; step = 1; fields = @{ mA_avg = 85.5; rating = 4; notes = $hb } }).ok)
  Check 'run notes saved (step 0)' ((Post '/api/step' @{ runId = $r.runId; step = 0; fields = @{ notes = 'run note' } }).ok)
  Check 'bad rating refused' (-not (Post '/api/step' @{ runId = $r.runId; step = 1; fields = @{ rating = 9 } }).ok)
  Check 'unknown field refused' (-not (Post '/api/step' @{ runId = $r.runId; step = 1; fields = @{ evil = 1 } }).ok)
  Check 'bad run id refused' (-not (Post '/api/step' @{ runId = '../x'; step = 1; fields = @{ rating = 3 } }).ok)
  $run = [IO.File]::ReadAllText("$rdir\run.json", [Text.Encoding]::UTF8) | ConvertFrom-Json
  Check "manual in run.json (mA_avg $($run.steps[0].manual.mA_avg), rating $($run.steps[0].manual.rating))" ($run.steps[0].manual.mA_avg -eq 85.5 -and $run.steps[0].manual.rating -eq 4 -and $run.steps[0].manual.notes -eq $hb -and $run.notes -eq 'run note')
  Check 'done mark' ((Post '/api/done' @{ testId = $t.id; done = $true }).ok -and (Test-Path (Join-Path $out 'done.json')))
  $res = GetJson '/api/results'
  Check "results: $(@($res.runs).Count) run(s), done mark" (@($res.runs).Count -ge 1 -and $res.done.($t.id) -eq $true -and @($res.runs)[0].steps.Count -eq $nv)

  # ---- wav + csv ----
  $wv = GetBytes "/api/wav?f=$([Uri]::EscapeDataString($r.runId + '/step-1.wav'))"
  Check "GET /api/wav ($($wv.Length) bytes)" ($wv.Length -gt 1000 -and [Text.Encoding]::ASCII.GetString($wv, 0, 4) -eq 'RIFF')
  $trav = $false; try { $null = GetBytes '/api/wav?f=..%2F..%2Fboards.json' } catch { $trav = $true }
  Check 'wav traversal refused' $trav
  $csv = GetBytes '/api/export.csv'
  $ctext = [Text.Encoding]::UTF8.GetString($csv, 3, $csv.Length - 3); $lines = @($ctext -split "`r`n" | Where-Object { $_ })
  Check 'csv has UTF-8 BOM' ($csv[0] -eq 0xEF -and $csv[1] -eq 0xBB -and $csv[2] -eq 0xBF)
  Check "csv header + $($lines.Count - 1) rows" ($lines[0] -match '^run,test,stage' -and $lines[0] -match 'level_dbfs' -and $lines[0] -match 'mA_avg' -and ($lines.Count - 1) -eq $nv)
  Check 'csv carries manual value + Hebrew' ($ctext -match '85\.5' -and $ctext.Contains($hb))

  # ---- a sweep-signal step: frequency response numbers ----
  $ts = @($cat.tests | Where-Object { $_.signal -eq 'sweep' -and -not $_.sweep })[0]
  if ($ts) {
    $r2 = Post '/api/run' @{ testId = $ts.id; stepS = 6 }
    Check "sweep-signal run $($ts.id) finishes" ($r2.ok -and (WaitFor { (Pump).state -eq 'done' } 30))
    $run2 = [IO.File]::ReadAllText((Join-Path $out (($r2.runId -replace '/', '\') + '\run.json')), [Text.Encoding]::UTF8) | ConvertFrom-Json
    $fr = $run2.steps[0].metrics.fr
    Check "freq response points: 125=$($fr.'125') 1000=$($fr.'1000') 4000=$($fr.'4000')" ((IsNum $fr.'1000') -and (IsNum $fr.'125') -and (IsNum $fr.'4000') -and $fr.'1000' -eq 0)
  }

  # ---- manual_sweep: waits for /api/next before each hand-set value ----
  $tm = @($cat.tests | Where-Object { $_.manual_sweep } | Sort-Object { @($_.manual_sweep.values).Count * [Math]::Max(1, @($_.sweep.values).Count) })[0]
  if ($tm) {
    $mv = @($tm.manual_sweep.values); $ns = [Math]::Max(1, @($tm.sweep.values).Count); $tot = $mv.Count * $ns
    Write-Host "manual_sweep test $($tm.id): $($tm.manual_sweep.field) = $($mv -join ',') x $ns"
    Check 'next refused when nothing waits' (-not (Post '/api/next' @{}).ok)
    $r4 = Post '/api/run' @{ testId = $tm.id; stepS = 1.5 }
    for ($k = 0; $k -lt $mv.Count; $k++) {
      $want = "$($tm.manual_sweep.field) = $($mv[$k])"
      Check "waits: phase wait, msg '$want'" (WaitFor { $q = (GetJson '/api/state').run; if ($q.phase -eq 'wait' -and $q.msg -eq $want) { return $true }; if ($q.guide -and ($q.guide.kind -eq 'input' -or $q.guide.kind -eq 'next')) { $null = Post '/api/next' @{} } elseif ($q.guide) { Hands $q.guide }; $false } 25)
      Check 'next accepted' ((Post '/api/next' @{}).ok)
    }
    Check 'manual_sweep run finishes' (WaitFor { (Pump).state -eq 'done' } (10 + $tot * 5))
    $null = Post '/api/demo/usb' @{ on = $true }
    $q = (GetJson '/api/state').run
    Check "steps = $tot ($($q.steps))" ($q.steps -eq $tot)
    $run4 = [IO.File]::ReadAllText((Join-Path $out (($r4.runId -replace '/', '\') + '\run.json')), [Text.Encoding]::UTF8) | ConvertFrom-Json
    $f = $tm.manual_sweep.field
    Check "manual prefilled per step ($(@($run4.steps | ForEach-Object { $_.manual.$f }) -join ','))" (@($run4.steps).Count -eq $tot -and "$($run4.steps[$tot - 1].manual.$f)" -eq "$($mv[$mv.Count - 1])" -and $run4.steps[0].manualKey -eq $f)
  }
  Check 'units map in state' ((GetJson '/api/state').units.snr_db -eq 'dB')

  # ---- stop ----
  $r3 = Post '/api/run' @{ testId = $t.id; stepS = 30 }
  Start-Sleep 2
  Check 'stop' ((Post '/api/stop' @{}).ok)
  Check 'run state stopped' (WaitFor { (GetJson '/api/state').run.state -eq 'stopped' } 8)

  # ---- live rec + snapshot ----
  Check 'live rec on' ((Post '/api/live/rec' @{ on = $true }).ok)
  Check 'live rec shows in state' (WaitFor { (GetJson '/api/state').live.rec.secs -ge 0 } 3)
  Start-Sleep 2
  $lr = Post '/api/live/rec' @{ on = $false }
  Check "live rec off -> wav ($($lr.file), $((Get-Item $lr.file).Length) bytes)" ($lr.ok -and (Test-Path $lr.file) -and (Get-Item $lr.file).Length -gt 44 + 16000 * 2)
  $sn = Post '/api/live/snapshot' @{ notes = 'snap' }
  $snf = Join-Path $out (($sn.runId -replace '/', '\') + '\run.json')
  Check "snapshot saved ($($sn.runId))" ($sn.ok -and (Test-Path $snf))
  $snr = [IO.File]::ReadAllText($snf, [Text.Encoding]::UTF8) | ConvertFrom-Json
  Check 'snapshot has metrics + notes' ($snr.testId -eq 'live' -and $snr.notes -eq 'snap' -and (IsNum $snr.steps[0].metrics.level_dbfs))

  # ==== v0.2 guided mode ====
  function Raw($req) { try { $c = New-Object Net.Sockets.TcpClient('127.0.0.1', $port); $s = $c.GetStream(); $bb = [Text.Encoding]::ASCII.GetBytes($req); $s.Write($bb, 0, $bb.Length); $rd = New-Object IO.StreamReader($s); $x = $rd.ReadToEnd(); $c.Close(); return $x } catch { return "error: $($_.Exception.Message)" } }
  $hdr = Raw "POST /api/stop HTTP/1.1`r`nHost: 127.0.0.1:$port`r`nContent-Length: 2`r`n`r`n{}"
  Check "POST without Content-Type refused ($(($hdr -split "`r`n")[0]))" ($hdr -match '^HTTP/1.1 415')
  $hdr = Raw "GET /api/state HTTP/1.1`r`nHost: evil.example:$port`r`n`r`n"
  Check "foreign Host refused ($(($hdr -split "`r`n")[0]))" ($hdr -match '^HTTP/1.1 403')
  $hdr = Raw "GET /api/state HTTP/1.1`r`nHost: localhost:$port`r`n`r`n"
  Check 'Host localhost accepted' ($hdr -match '^HTTP/1.1 200')

  # settings: v0.3 has no cable switch; an old settings.json with cable "cut" (written before start) loads without error
  $sg = GetJson '/api/settings'
  Check "settings answer without a cable field ($($sg | ConvertTo-Json -Compress))" ($sg.ok -and $null -eq $sg.cable)
  Check 'old cable value posted: ignored, ok' ((Post '/api/settings' @{ cable = 'cut' }).ok -and $null -eq (GetJson '/api/state').settings.cable)
  Check 'retry / skip refused when no error card' (-not (Post '/api/retry' @{}).ok -and -not (Post '/api/skip' @{}).ok)
  Check 'catalog passes wiring through' ((@($cat.tests | Where-Object { $_.id -eq 'zz-power' })[0]).wiring.diagram -eq 'supply_meters')

  # drive a guided run: answer next / input cards, play the owner's hands on the simulated USB / supply
  function Drive($secs, $log, [scriptblock]$until) {
    $end = (Get-Date).AddSeconds($secs); $last = ''
    while ((Get-Date) -lt $end) {
      $s = GetJson '/api/state'; $q = $s.run
      if (-not $q -or $q.state -ne 'running') { return $q.state }
      $g = $q.guide
      if ($until -and (& $until $q)) { return 'until' }
      if ($g) {
        $key = "$($g.card)/$($g.kind)/$($g.wait)"
        if ($key -ne $last) { $last = $key; $log.Add("$($g.kind):$($g.wait)") | Out-Null; if ($g.kind -eq 'input' -and -not $script:sample) { $script:sample = $q | ConvertTo-Json -Depth 6 } }
        switch ($g.wait) {
          'next' { $null = Post '/api/next' @{} }
          'input' { $null = Post '/api/next' @{ fields = @{ mA_avg = 42.5; V = 3.9 } } }
          'mic_usb_off' { $null = Post '/api/demo/usb' @{ on = $false } }
          'mic_usb_on' { $null = Post '/api/demo/usb' @{ on = $true } }
        }
      }
      Start-Sleep -Milliseconds 150
    }
    return 'timeout'
  }
  function LoadRunJson($id) { return ([IO.File]::ReadAllText((Join-Path $out (($id -replace '/', '\') + '\run.json')), [Text.Encoding]::UTF8) | ConvertFrom-Json) }

  # power test (always a regular cable now): plug -> config + save -> unplug, per step; plug back at the end
  # a test before may have left the mic on the power bank: the bench test then starts with one 'back to the supply wires' card
  $back = @('bank', 'battery', 'none') -contains "$((GetJson '/api/state').settings.place)"
  $log = New-Object Collections.ArrayList
  $rp2 = Post '/api/run' @{ testId = 'zz-power' }
  Check "power run starts ($($rp2.err))" ($rp2.ok)
  $st2 = Drive 90 $log
  Check "power run done ($st2), cards: $($log -join ' ')" ($st2 -eq 'done')
  Check "unplug card per step (4), plug card for steps 2-4 + end (4), cable:regular prep card shown ($(@($log -match 'mic_usb_off').Count) / $(@($log -match 'mic_usb_on').Count))" (@($log -match 'mic_usb_off').Count -eq 4 -and @($log -match 'mic_usb_on').Count -eq 4 -and @($log | Where-Object { $_ -eq 'next:next' }).Count -eq 2 + 4 + 1 + [int]$back)
  $pr2 = LoadRunJson $rp2.runId
  Check "power run.json: 4 rows, rounds 1,1,2,2, manual saved, no audio errors, no cable field" (@($pr2.steps).Count -eq 4 -and "$(@($pr2.steps | ForEach-Object { $_.round }) -join ',')" -eq '1,1,2,2' -and @($pr2.steps | Where-Object { $_.manual.mA_avg -eq 42.5 -and $_.err -eq '' -and $null -eq $_.wav }).Count -eq 4 -and $pr2.state -eq 'done' -and $null -eq $pr2.cable)
  Check "power run applied cpu on the mic (step 2 cfg.cpu $($pr2.steps[1].cfg.cpu))" ($pr2.steps[1].cfg.cpu -eq 160)
  Check 'mic back on USB after the run' (WaitFor { $s = GetJson '/api/state'; $s.sim.micVisible -and @($s.boards | Where-Object { $_.role -eq 'tx' }).Count -eq 1 } 6)
  Check 'defaults restored on the mic after the power test' (WaitFor { $m = (GetJson '/api/state').boards | Where-Object { $_.role -eq 'tx' }; $m.sta.cfg.radio -eq 1 -and $m.sta.cfg.stream -eq 1 -and $m.sta.cfg.link -eq 'espnow' } 6)
  # supply remembered "on" but really off: after the USB comes out the mic dies -> a "turn the supply on" card, no silent step
  $null = Post '/api/demo/supply' @{ on = $false }
  $rpr = Post '/api/run' @{ testId = 'zz-power-radio' }
  Check "radio-on power run starts ($($rpr.err))" ($rpr.ok)
  $logr = New-Object Collections.ArrayList; $lastr = ''; $endr = (Get-Date).AddSeconds(60); $str = 'timeout'
  while ((Get-Date) -lt $endr) {
    $q = (GetJson '/api/state').run; if (-not $q -or $q.state -ne 'running') { $str = $q.state; break }
    $g = $q.guide
    if ($g) {
      $k = "$($g.card)/$($g.kind)/$($g.wait)"; if ($k -ne $lastr) { $lastr = $k; $logr.Add("$($g.kind):$($g.wait)") | Out-Null }
      switch ($g.wait) { 'next' { $null = Post '/api/next' @{} } 'mic_usb_off' { $null = Post '/api/demo/usb' @{ on = $false } } 'mic_usb_on' { $null = Post '/api/demo/usb' @{ on = $true } } 'mic_link' { $null = Post '/api/demo/supply' @{ on = $true } } }
    }
    Start-Sleep -Milliseconds 150
  }
  Check "dead mic after unplug -> supply-on card, run done ($str), cards: $($logr -join ' ')" ($str -eq 'done' -and @($logr -match 'auto:mic_link').Count -eq 1)
  $null = Post '/api/demo/supply' @{ on = $true }; $null = Post '/api/demo/usb' @{ on = $true }
  $null = WaitFor { @((GetJson '/api/state').boards | Where-Object { $_.role -eq 'tx' -and $_.sta }).Count -eq 1 } 8
  if ($script:sample) { Write-Host "---- run sample (input card) ----`n$script:sample" }

  # ==== v0.3 skip a whole test ====
  # a) from the list, before it starts: a "skipped" record, nothing on the boards
  $sk = Post '/api/skip-test' @{ testId = 'zz-usb' }
  Check "skip-test (not running) accepted ($($sk.err))" ($sk.ok)
  Check 'bad test id refused' (-not (Post '/api/skip-test' @{ testId = 'nope-xx' }).ok)
  $skr = @((GetJson '/api/results').runs | Where-Object { $_.testId -eq 'zz-usb' -and $_.state -eq 'skipped' })
  Check "results: zz-usb skipped record ($($skr.Count), steps $(@($skr[0].steps).Count))" ($skr.Count -eq 1 -and @($skr[0].steps).Count -eq 0)
  # b) mid-run, with the mic unplugged on the supply: ends as skipped, asks to plug back, restores defaults
  $log = New-Object Collections.ArrayList
  $rs1 = Post '/api/run' @{ testId = 'zz-power' }
  Check "power run for skip starts ($($rs1.err))" ($rs1.ok)
  $u = Drive 60 $log { param($q) $q.step -ge 2 -and $q.guide -and $q.guide.kind -eq 'countdown' -and -not (GetJson '/api/state').sim.micVisible }
  Check "reached step 2 with the mic unplugged ($u)" ($u -eq 'until')
  Check 'skip-test for another test refused while running' (-not (Post '/api/skip-test' @{ testId = 'zz-usb' }).ok)
  Check 'skip-test accepted mid-run' ((Post '/api/skip-test' @{ testId = 'zz-power' }).ok)
  $saw = $false
  $done = WaitFor { $q = (GetJson '/api/state').run; if ($q.guide -and $q.guide.wait -eq 'mic_usb_on') { $script:saw = $true; $null = Post '/api/demo/usb' @{ on = $true } }; $q.state -eq 'skipped' } 25
  Check "skipped run ends as skipped (plug-back card shown: $saw)" ($done -and $saw)
  $ps = LoadRunJson $rs1.runId
  Check "run.json: state skipped, finished steps kept, unfinished step dropped ($(@($ps.steps).Count) rows: $(@($ps.steps | ForEach-Object { "$($_.n):'$($_.err)'" }) -join ' '))" ($ps.state -eq 'skipped' -and @($ps.steps).Count -eq 1 -and @($ps.steps | Where-Object { $_.err -ne '' }).Count -eq 0)
  Check 'board sane after skip: defaults restored' (WaitFor { $m = (GetJson '/api/state').boards | Where-Object { $_.role -eq 'tx' }; $m.sta.cfg.radio -eq 1 -and $m.sta.cfg.stream -eq 1 -and $m.sta.cfg.link -eq 'espnow' } 8)
  # c) the next test starts and finishes normally; the skipped test can be run again later
  $rn = Post '/api/run' @{ testId = 'zz-usb' }
  Check "next test starts after the skip ($($rn.err))" ($rn.ok)
  Check 'next test done' (WaitFor { (Pump).state -eq 'done' } 25)
  $null = Post '/api/cmd' @{ port = $tx.port; line = 'set txpwr 20' }; $null = Post '/api/cmd' @{ port = $tx.port; line = 'apply' }   # so the error-card test below sees a change
  # d) CSV: status column; skipped rows say skipped, never failed
  $csv = GetBytes '/api/export.csv'; $ctext = [Text.Encoding]::UTF8.GetString($csv, 3, $csv.Length - 3); $lines = @($ctext -split "`r`n" | Where-Object { $_ })
  $hdrc = $lines[0] -split ','; $si = [Array]::IndexOf($hdrc, 'status'); $ti = [Array]::IndexOf($hdrc, 'test'); $ri = [Array]::IndexOf($hdrc, 'run')
  $rowsOf = { param($id) @($lines | Select-Object -Skip 1 | Where-Object { ($_ -split ',')[$ri] -eq $id }) }
  $skRows = @(& $rowsOf $skr[0].id); $psRows = @(& $rowsOf $rs1.runId); $okRows = @(& $rowsOf $rn.runId)
  Check "csv status column ($si); list-skip row: $($skRows -join '|')" ($si -ge 0 -and $skRows.Count -eq 1 -and ($skRows[0] -split ',')[$si] -eq 'skipped' -and ($skRows[0] -split ',')[$ti] -eq 'zz-usb')
  Check "csv mid-run skip rows all skipped ($(@($psRows | ForEach-Object { ($_ -split ',')[$si] }) -join ','))" ($psRows.Count -eq 1 -and @($psRows | Where-Object { ($_ -split ',')[$si] -ne 'skipped' }).Count -eq 0)
  Check "csv normal run row ok ($(@($okRows | ForEach-Object { ($_ -split ',')[$si] }) -join ','))" ($okRows.Count -eq 1 -and ($okRows[0] -split ',')[$si] -eq 'ok')
  # config not confirmed -> error card -> retry
  Check 'demo: mic drops config lines' ((Post '/api/demo/deaf' @{ on = $true }).ok)
  $ru = Post '/api/run' @{ testId = 'zz-usb' }
  Check "usb run starts ($($ru.err))" ($ru.ok)
  Check 'error card: config not confirmed' (WaitFor { $g = (GetJson '/api/state').run.guide; $g.kind -eq 'error' -and $g.err -match '[֐-׿]' } 15)
  $null = Post '/api/demo/deaf' @{ on = $false }
  Check 'retry accepted' ((Post '/api/retry' @{}).ok)
  Check 'usb run done after retry' (WaitFor { (Pump).state -eq 'done' } 20)
  $pu = LoadRunJson $ru.runId
  Check "retried step ok, txpwr 7 on the mic (err '$($pu.steps[0].err)')" ($pu.steps[0].err -eq '' -and @($pu.steps).Count -eq 1 -and $pu.steps[0].metrics.level_dbfs -is [object])
  # skip -> every step failed -> state failed
  $null = Post '/api/cmd' @{ port = $tx.port; line = 'set txpwr 20' }; $null = Post '/api/cmd' @{ port = $tx.port; line = 'apply' }
  $null = Post '/api/demo/deaf' @{ on = $true }
  $ru2 = Post '/api/run' @{ testId = 'zz-usb' }
  Check 'error card again' (WaitFor { (GetJson '/api/state').run.guide.kind -eq 'error' } 15)
  Check 'skip accepted' ((Post '/api/skip' @{}).ok)
  Check "all steps failed -> state failed" (WaitFor { (GetJson '/api/state').run.state -eq 'failed' } 10)
  $null = Post '/api/demo/deaf' @{ on = $false }

  # preflight: mic gone (USB out, supply off) -> usb-mode run refused with a Hebrew reason
  $null = Post '/api/demo/usb' @{ on = $false }; $null = Post '/api/demo/supply' @{ on = $false }
  Check 'mic disappears from USB' (WaitFor { $s = GetJson '/api/state'; -not $s.sim.micPowered -and @($s.boards | Where-Object { $_.role -eq 'tx' }).Count -eq 0 } 6)
  $rf = Post '/api/run' @{ testId = 'zz-usb' }
  Check "preflight refuses ($($rf.err))" (-not $rf.ok -and $rf.err -match '[֐-׿]' -and $rf.err -match 'USB')
  $null = Post '/api/demo/usb' @{ on = $true }
  Check 'regular cable: USB alone powers the mic, it is back' (WaitFor { @((GetJson '/api/state').boards | Where-Object { $_.role -eq 'tx' }).Count -eq 1 } 6)
  $null = Post '/api/demo/supply' @{ on = $true }
  Check 'supply on: mic still on USB' (WaitFor { @((GetJson '/api/state').boards | Where-Object { $_.role -eq 'tx' -and $_.sta }).Count -eq 1 } 6)

  Check 'unknown endpoint -> 404' ($(try { $null = GetBytes '/api/nope'; $false } catch { $true }))
} finally {
  # ---- clean stop: ask, then kill the whole tree by PID ----
  try { $null = GetBytes '/api/quit' } catch { }
  $exited = $proc.WaitForExit(10000)
  Check "host quit by itself after /api/quit" $exited
  if ($pids.Count -eq 0) { $pids = @($proc.Id) }
  foreach ($id in $pids) { if (Get-Process -Id $id -ErrorAction SilentlyContinue) { try { & cmd /c "taskkill /PID $id /T /F >nul 2>&1" } catch { } } }
  Start-Sleep 1
  $left = @($pids | Where-Object { Get-Process -Id $_ -ErrorAction SilentlyContinue })
  Check "no leftover process (PIDs $($pids -join ','))" ($left.Count -eq 0)
  $busy = $false; try { $l = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, $port); $l.Start(); $l.Stop() } catch { $busy = $true }
  Check "port $port free again" (-not $busy)
  if ($fail) { Write-Host '---- host output ----'; Write-Host $logOut.Result; Write-Host $logErr.Result }
  Remove-Item $out -Recurse -Force -ErrorAction SilentlyContinue
}
if ($fail) { Write-Host "$fail FAILED" -ForegroundColor Red; exit 1 } else { Write-Host 'ALL PASS' -ForegroundColor Green }
