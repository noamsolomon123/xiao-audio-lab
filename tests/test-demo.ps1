# Headless end-to-end test of the assembled XIAO-AUDIO-LAB.bat in demo mode (no boards).
# Run:  powershell -NoProfile -File tests\test-demo.ps1        (-NoAssemble to test the bat as it is)
param([switch]$NoAssemble)
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
if (-not $NoAssemble) { & powershell -NoProfile -File (Join-Path $repo 'scripts\assemble.ps1') | Out-Host }
$bat = Join-Path $repo 'XIAO-AUDIO-LAB.bat'
$fail = 0
function Check($name, $ok) { if ($ok) { Write-Host "PASS $name" -ForegroundColor Green } else { Write-Host "FAIL $name" -ForegroundColor Red; $script:fail++ } }
function IsNum($v) { return ($v -is [int] -or $v -is [long] -or $v -is [double] -or $v -is [decimal]) }

# free port + temp results folder
$port = 8890; while ($true) { try { $l = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, $port); $l.Start(); $l.Stop(); break } catch { $port++ } }
$out = Join-Path $env:TEMP ("xal-demo-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
New-Item -ItemType Directory $out | Out-Null
$base = "http://127.0.0.1:$port"

$psi = New-Object Diagnostics.ProcessStartInfo 'cmd.exe', ('/c "' + $bat + '"')
$psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
$psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.RedirectStandardInput = $true
foreach ($kv in @{ XAL_MODE = 'demo'; XAL_NOBROWSER = '1'; XAL_PORT = "$port"; XAL_RESULTS = $out; XAL_SETTLE_MS = '600' }.GetEnumerator()) { $psi.EnvironmentVariables[$kv.Key] = $kv.Value }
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
  Check "catalog: $(@($cat.tests).Count) tests, $(@($cat.stages).Count) stages" (@($cat.tests).Count -gt 0 -and @($cat.stages).Count -eq 6)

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
  $t = @($cat.tests | Where-Object { $_.sweep -and $_.sweep.key -eq 'src' -and @($_.sweep.values) -contains 'tone' })[0]
  if (-not $t) { $t = @($cat.tests | Where-Object { $_.sweep })[0] }
  $nv = @($t.sweep.values).Count
  Write-Host "running sweep test $($t.id) ($($t.sweep.key) = $(@($t.sweep.values) -join ','))"
  $r = Post '/api/run' @{ testId = $t.id; stepS = 3 }
  Check "run starts (runId $($r.runId))" ($r.ok -and $r.runId)
  Check 'second run refused while running' (-not (Post '/api/run' @{ testId = $t.id }).ok)
  Check 'run state shows running' ((GetJson '/api/state').run.state -eq 'running')
  Check 'run finishes' (WaitFor { (GetJson '/api/state').run.state -eq 'done' } (20 + $nv * 8))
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
    Check "sweep-signal run $($ts.id) finishes" ($r2.ok -and (WaitFor { (GetJson '/api/state').run.state -eq 'done' } 30))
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
      Check "waits: phase wait, msg '$want'" (WaitFor { $q = (GetJson '/api/state').run; $q.phase -eq 'wait' -and $q.msg -eq $want } 25)
      Check 'next accepted' ((Post '/api/next' @{}).ok)
    }
    Check 'manual_sweep run finishes' (WaitFor { (GetJson '/api/state').run.state -eq 'done' } (10 + $tot * 5))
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
