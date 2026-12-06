# Analysis + codec self-check on synthetic signals. Run:  powershell -NoProfile -File tests\test-analysis.ps1
$ErrorActionPreference = 'Stop'
$src = Join-Path (Split-Path -Parent $PSScriptRoot) 'src'
Add-Type -TypeDefinition ([IO.File]::ReadAllText("$src\lab.cs")) -ReferencedAssemblies System.Management, System.Web.Extensions, System.Net, System.Windows.Forms
$fail = 0
function Check($name, $ok) { if ($ok) { Write-Host "PASS $name" -ForegroundColor Green } else { Write-Host "FAIL $name" -ForegroundColor Red; $script:fail++ } }
function Near($a, $b, $tol) { return [Math]::Abs($a - $b) -le $tol }

$rate = 16000
# ---- 1 kHz at -12 dBFS + -60 dBFS noise ----
$tone = [XSignal]::Tone($rate, 1000, -12, 3)
$noise = [XSignal]::Noise($rate, -60, 3, 7)
$x = [XSignal]::ToPcm([XSignal]::Mix($tone, $noise))
$lv = [XAnalysis]::LevelDb($x); $pk = [XAnalysis]::PeakDb($x)
Check "tone level -12 dBFS (got $([Math]::Round($lv,2)))" (Near $lv -12 0.3)
Check "tone peak ~-12 dBFS (got $([Math]::Round($pk,2)))" (Near $pk -12 0.5)
$snr = [XAnalysis]::SnrTone($x, $rate, 1000)
Check "SNR 45..51 dB (got $([Math]::Round($snr,2)))" ($snr -ge 45 -and $snr -le 51)
$thd = [XAnalysis]::ThdPct($x, $rate, 1000)
Check "THD < 1% (got $([Math]::Round($thd,4)))" ($thd -lt 1)
$dc = [XAnalysis]::Dc($x)
Check "no DC (got $([Math]::Round($dc,2)))" ([Math]::Abs($dc) -lt 5)
Check 'no clips' ([XAnalysis]::Clips($x) -eq 0)

# ---- full Analyze() returns numbers ----
$m = [XAnalysis]::Analyze($x, $rate, 'tone1k')
Check "Analyze snr_db ($($m['snr_db']))" ($m['snr_db'] -ge 45 -and $m['snr_db'] -le 51)
Check "Analyze thd_pct ($($m['thd_pct']))" ($m['thd_pct'] -lt 1)
Check "Analyze level_dbfs ($($m['level_dbfs']))" (Near $m['level_dbfs'] -12 0.3)

# ---- known 2nd harmonic: 10 % ----
$h1 = [XSignal]::Tone($rate, 1000, -6, 2); $h2 = [XSignal]::Tone($rate, 2000, -26, 2)
$thd2 = [XAnalysis]::ThdPct([XSignal]::ToPcm([XSignal]::Mix($h1, $h2)), $rate, 1000)
Check "THD 10% harmonic (got $([Math]::Round($thd2,2)))" (Near $thd2 10 0.5)

# ---- DC offset ----
$xd = [XSignal]::ToPcm([XSignal]::AddDc($tone, 1000 / 32768.0))
$d2 = [XAnalysis]::Dc($xd)
Check "DC offset 1000 LSB (got $([Math]::Round($d2,1)))" (Near $d2 1000 5)

# ---- clipping ----
$hot = [XSignal]::ToPcm([XSignal]::Tone($rate, 1000, 6, 1))
$cl = [XAnalysis]::Clips($hot)
Check "clipped tone counts clips (got $cl)" ($cl -gt 2000)
Check "clipped tone THD > 5% (got $([Math]::Round([XAnalysis]::ThdPct($hot, $rate, 1000),1)))" ([XAnalysis]::ThdPct($hot, $rate, 1000) -gt 5)

# ---- noise floor on silence + noise ----
$sil = [XSignal]::ToPcm([XSignal]::Noise($rate, -60, 3, 3))
$fl = [XAnalysis]::FloorDb($sil, $rate)
Check "noise floor ~-60 dBFS (got $([Math]::Round($fl,2)))" (Near $fl -60 2)
$sm = [XAnalysis]::Analyze($sil, $rate, 'silence')
Check "silence: no THD, floor number" ($null -eq $sm['thd_pct'] -and (Near $sm['floor_dbfs'] -60 2))

# ---- frequency response on a flat log sweep ----
$sw = [XSignal]::ToPcm([XSignal]::Sweep($rate, 100, 8000, 5, -12))
$fr = [XAnalysis]::FreqResponse($sw, $rate)
$bad = @(); foreach ($k in @('125', '250', '500', '1000', '2000', '4000', '6000')) { $v = $fr[$k]; if ($null -eq $v -or -not (Near $v 0 1.5)) { $bad += "$k=$v" } }
Check "flat sweep -> FR points within 1.5 dB ($($bad -join ' '))" ($bad.Count -eq 0)
# low-pass the sweep: 6 kHz point must drop
$lp = [XSignal]::ToPcm([XSignal]::OnePoleLowpass([XSignal]::Sweep($rate, 100, 8000, 5, -12), $rate, 700))
$frl = [XAnalysis]::FreqResponse($lp, $rate)
Check "low-passed sweep -> 6k below -10 dB (got $($frl['6000']))" ($frl['6000'] -lt -10)

# ---- WAV round trip ----
$wav = Join-Path $env:TEMP ("xal-" + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.wav')
[XWav]::Write($wav, $x, $rate)
$r = [XWav]::Read($wav)
Check 'wav round trip' ($r.Rate -eq $rate -and $r.Samples.Length -eq $x.Length -and $r.Samples[1234] -eq $x[1234])
Remove-Item $wav

# ---- signals ----
Check 'clicks: 1 per second' ([XAnalysis]::Clips([XSignal]::ToPcm([XSignal]::Clicks($rate, 3))) -eq 0 -and ([XSignal]::Clicks($rate, 3) | Where-Object { [Math]::Abs($_) -gt 0.4 }).Count -ge 3)
Check 'signal by name' ([XSignal]::ByName('tone1k', $rate, 2).Length -eq 2 * $rate -and [XSignal]::ByName('none', $rate, 2) -eq $null)

# ---- codecs (decoders must match the firmware) ----
$t2 = [XSignal]::ToPcm([XSignal]::Tone($rate, 1000, -12, 1))
function CodecSnr($a, $b) { return [XAnalysis]::ErrSnr($a, $b) }
$p16 = [XCodec]::Decode(0, [XCodec]::Encode(0, $t2))
Check 'pcm16 exact' ([XAnalysis]::MaxErr($t2, $p16) -eq 0)
$p8 = [XCodec]::Decode(1, [XCodec]::Encode(1, $t2))
Check "pcm8 err <= 256 (got $([XAnalysis]::MaxErr($t2, $p8)))" ($p8.Length -eq $t2.Length -and [XAnalysis]::MaxErr($t2, $p8) -le 256)
$ul = [XCodec]::Decode(2, [XCodec]::Encode(2, $t2))
Check "ulaw SNR > 35 dB (got $([Math]::Round((CodecSnr $t2 $ul),1)))" ($ul.Length -eq $t2.Length -and (CodecSnr $t2 $ul) -gt 35)
Check 'ulaw known values' ([XCodec]::UlawEnc(0) -eq 0xFF -and [XCodec]::UlawDec(0xFF) -eq 0 -and [XCodec]::UlawDec(0x00) -eq -32124 -and [XCodec]::UlawDec(0x80) -eq 32124)
# ADPCM frame by frame (20 ms frames, each frame one block with its own header)
$fr20 = 320; $dec = New-Object System.Collections.Generic.List[int16]; $st = New-Object XAdpcmState
for ($o = 0; $o + $fr20 -le $t2.Length; $o += $fr20) {
  $blk = [XCodec]::AdpcmEncodeBlock($t2, $o, $fr20, $st)
  if ($o -eq 0) { Check "adpcm block size ($($blk.Length) = 4 + (320-1) nibbles)" ($blk.Length -eq 4 + $fr20 / 2) }
  $dec.AddRange([XCodec]::Decode(3, $blk, [XCodec]::AdpcmFlags($fr20)))
}
$ad = $dec.ToArray()
Check "adpcm SNR > 20 dB (got $([Math]::Round((CodecSnr $t2 $ad),1)))" ($ad.Length -eq $t2.Length -and (CodecSnr $t2 $ad) -gt 20)

Check 'adpcm first sample is the header' ($ad[0] -eq $t2[0] -and $ad[320] -eq $t2[320])
$odd = [XCodec]::AdpcmEncodeBlock($t2, 0, 160, (New-Object XAdpcmState))
Check "adpcm 160 samples -> pad flag, decodes 160 (got $([XCodec]::Decode(3, $odd, [XCodec]::AdpcmFlags(160)).Length))" ([XCodec]::AdpcmFlags(160) -eq 1 -and [XCodec]::Decode(3, $odd, 1).Length -eq 160)

# ---- XAUD packet header ----
$pl = [XCodec]::Encode(0, $t2[0..159])
$pkt = [XPacket]::BuildAudio(77, 123456, 16000, 0, 0, -61, $pl)
$a = [XPacket]::ParseAudio($pkt, 0, $pkt.Length)
Check "XAUD parse seq=$($a.Seq) rate=$($a.Rate) rssi=$($a.Rssi) n=$($a.Pcm.Length)" ($a.Seq -eq 77 -and $a.TxMs -eq 123456 -and $a.Rate -eq 16000 -and $a.Rssi -eq -61 -and $a.Pcm.Length -eq 160 -and $a.Pcm[5] -eq $t2[5])

if ($fail) { Write-Host "$fail FAILED" -ForegroundColor Red; exit 1 } else { Write-Host 'ALL PASS' -ForegroundColor Green }
