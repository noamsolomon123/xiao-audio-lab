# XIAO AUDIO LAB — design (2026-12-06)

Lab tool for characterising Seeed XIAO ESP32-S3 Sense as a tiny continuous-audio transmitter
(mic → radio → receiver 10–15 m). Owner has lab current gear (values typed by hand), several
XIAO S3 Sense + plain XIAO S3. Gemini's 16-row sheet was the starting point; this replaces it.

Owner decisions: receiver = second XIAO S3 as USB dongle · results live in the app, CSV export ·
audio quality = automatic numbers + owner 1–5 listening score · layout A (right sidebar +
top status bar) · test screen A (list + detail panel) · Boards/Flash + Live screens as mocked ·
**raw numbers only, never pass/fail or "best"** (owner rule from xiao-cam).

Out of v1 (ponytail): Opus codec, BLE Coded PHY, writing to Google Sheets, xlsx (CSV opens in Excel),
nRF52840 support. All can be added later without changing contracts.

## Shape

One file `XIAO-AUDIO-LAB.bat` (same build method as C:\dev\xiao-cam, new tool, new repo):
batch header → PowerShell → installs arduino-cli + esp32 core 3.3.x (first run) → compiles the
ONE firmware → starts C# host (Add-Type, C# 5, .NET Framework) on 127.0.0.1:8790 → opens browser.

```
[TX: XIAO S3 Sense, PDM mic] ~~radio~~> [RX dongle: XIAO S3] --USB--> [PC host + web UI]
```

Source layout:
- `src/fw.ino` — firmware, both roles (role stored in NVS, `role tx|rx`).
- `src/lab.cs` — host: ports/boards, flashing, run engine, audio analysis, results, web server, demo.
- `src/ui.html` — web UI (Hebrew, RTL, dark calm lab style).
- `src/tests.json` — test catalog (data, not code).
- `src/main.ps1` — bat skeleton. `scripts/assemble.ps1` builds the bat.
- `tests/test-demo.ps1` — headless test against demo mode.

The bat must stay ASCII: assemble embeds ui.html and tests.json as base64 (UTF-8).

## Firmware contract (`src/fw.ino`)

Board: `esp32:esp32:XIAO_ESP32S3:PSRAM=opi,USBMode=hwcdc,CDCOnBoot=default`. PDM mic CLK 42 / DATA 41.
Same binary for both roles. `@@FWVER@@` replaced at build.

USB packets board→PC: 4-byte magic + uint32 LE length + payload.
- `XAUD` audio: header 16 bytes LE `u32 seq, u32 txMs, u16 rate, u8 codec, u8 flags, i8 rssi, u8 lqi(0), u16 nBytes` + payload.
  Codec ids: 0 pcm16, 1 pcm8 (top 8 bits signed), 2 ulaw, 3 ima-adpcm (block = 4-byte header pred i16, idx u8, 0).
  On RX this is what arrived over radio (rssi = last packet). On TX in `link usb` the board sends its own audio.
- `XSTA` JSON, 1 Hz: `{role,fw,mac,link,cfg:{...all keys...},rssi,rxPkts,lostPkts,kbps,jitterMs,rttMs,peer:"connected|searching|none",peerMac,cpuMhz,heap,tempC,upMs,txFw}`.
- `XMSG` text log. `XPNG` `"<pcMs> <boardMs>"` reply to `ping`.

Commands PC→board (text lines, `\n`): `get` · `set <key> <value>` · `apply` · `save` · `defaults` ·
`role tx|rx` · `ping <pcMs>` · `reboot` · on RX only: `tx <line>` relays a command to the transmitter over
the radio control channel; TX replies (its XSTA) come back relayed as `XSTA` with `"relay":1`.

Config keys (TX meaningful; RX uses link/ch/phy to match):
| key | values | default |
|---|---|---|
| link | usb, udp, tcp, espnow, ble | espnow |
| rate | 8000, 16000, 22050, 32000, 44100 | 16000 |
| codec | pcm16, pcm8, ulaw, adpcm | pcm16 |
| frame_ms | 10, 20, 40, 60 | 20 |
| txpwr | 2..20 dBm (step 1; maps to esp_wifi_set_max_tx_power / BLE power levels) | 20 |
| cpu | 80, 160, 240 MHz | 240 |
| gain | 0..30 dB digital (shift/scale, saturating; report clip count) | 12 |
| wifi_ps | none, min, max | none |
| ch | 1..13 | 6 |
| ble_phy | 1m, 2m | 2m |
| stream | 0/1 | 1 |
| src | mic, tone (1 kHz −12 dBFS internal sine: tests the link without acoustics), silence | mic |
| radio | 0/1 (0 = radio fully off, for baseline current) | 1 |
| sleep | none, light:<s>, deep:<s> (one-shot power test, then wakes and resumes) | none |
| led | 0/1 | 0 |

Links: WiFi — RX is SoftAP `XAL-<last4mac>` pass `xiaoaudiolab` on `ch`; TX joins as STA, audio to
192.168.4.1 UDP 5005 or TCP 5005, control UDP 5006 both ways. ESP-NOW — RX broadcasts a beacon on `ch`
every 500 ms, TX pairs to the first beacon MAC; audio/control frames ≤ 250 bytes, frame type byte first.
BLE (arduino-esp32 BLE lib) — TX peripheral name `XAL-TX`, service with audio notify + control write/notify
characteristics, MTU 517, DLE, preferred PHY per `ble_phy`; RX = central, connects to strongest `XAL-TX`.
Audio frames larger than the link MTU are split; seq counts audio frames, loss = seq gaps at RX.

Safety: a config change that arrives over the radio is applied; if the TX hears no control/heartbeat from
the dongle for 10 s after the change, it reverts to the previous config and says so in XMSG. Link changes
are coordinated: dongle first sends `tx set link X` + `tx apply`, waits ≤ 1 s, then switches itself.

## Host contract (`src/lab.cs`) — HTTP on 127.0.0.1:8790 (next free if taken)

- `GET /` UI. `GET /api/catalog` tests.json. `GET /api/state` → `{version,fwExpected,demo,boards:[{port,
  model:"S3 Sense|S3|unknown",mac,nick,role,fw,ok,sta:{...XSTA...},log:[last 20]}],run:{...}|null,live:{...}}`.
- `POST /api/cmd {port,line}` raw command. `POST /api/nick {mac,nick}`.
- `POST /api/flash {port,role}` → closes the port, `arduino-cli upload` of the prebuilt bin, reopens,
  sends `role <role>` + `save`. Progress lines in state (`flash:{port,pct,log}`).
- `POST /api/run {testId}` runs a test; `POST /api/stop`. `POST /api/step {runId,step,fields:{...}}`
  saves manual fields / rating. `POST /api/done {testId,done:true|false}`.
- `GET /api/results` all runs (index). `GET /api/wav?f=` serves a step WAV. `GET /api/export.csv`
  (UTF-8 BOM, one row per step: test, stage, config, auto metrics, manual fields, notes, time, board nick).
- Live: `POST /api/live/rec {on}`; `GET /api/live/pcm?since=<n>` → latest decoded PCM16 chunks for
  in-browser playback (WebAudio) + waveform; `POST /api/live/snapshot {notes}` saves a free result.
- Demo mode (`XAL_MODE=demo`): two fake boards (TX + RX) producing synthetic tone/noise audio, stats
  that move with txpwr/distance, loss with distance; everything else identical.

Run engine: for a test = fixed `params` + optional `sweep {key, values}`. For each step: send config
(through RX `tx ...` relay when link ≠ usb, else direct), `apply`, settle 2 s, play `signal` on the PC
speaker while recording `step_s` seconds of received audio to WAV, compute auto metrics, store step.
Manual fields stay editable after the run. Runs never overwrite: results/<yyyy-MM-dd>/<testId>-<HHmmss>/
`run.json` + `step-<n>.wav`; `results/done.json` holds the V marks; `boards.json` nicknames by MAC.

Signals (generated in C#, played with SoundPlayer from a temp WAV): `tone1k` (1 kHz, 3 s), `sweep`
(log 100 Hz→8 kHz, 5 s), `silence`, `clicks` (1/s, for dropout listening), `speech` (owner speaks; prompt
in UI), `none`.

Auto metrics (raw numbers): level dBFS RMS, peak dBFS, noise floor dBFS (quietest 10% of 50 ms blocks),
SNR dB (tone level − floor), THD % (1 kHz, FFT, harmonics 2–5), freq response points (sweep, dB at
125/250/500/1k/2k/4k/6k Hz relative to 1k), DC offset, clipped samples, received kbps, packet loss %,
dropouts (count + longest ms), jitter ms (std dev of inter-arrival), RSSI avg/min, radio RTT ms (ping
relayed through dongle), TX temp °C, TX heap.

Manual fields per step (from catalog): any of `mA_avg, mA_peak, uA_sleep, V, V_sag, distance_m,
obstacle, rating(1-5), notes`.

## Test catalog (`src/tests.json`)

`{stages:[{id,name}], tests:[{id,stage,title,why,setup,params:{},sweep:{key,values}|null,step_s,
signal,metrics:[],manual:[]}]}` — ~40 tests over 6 stages:
1 חשמל בסיסי · 2 מיקרופון ואקוסטיקה · 3 קודק וקצב · 4 רדיו ופרוטוקול · 5 טווח ואנטנה · 6 סוללה ויציבות.
Includes the gaps Gemini missed: WiFi power-save modes, ESP-NOW, radio noise coupling into the mic
(src=silence, radio on/off/txpwr sweep), mic gain/clipping/max level, frequency response, DC offset,
self-noise, BLE PHY, channel/congestion, antenna orientation, reconnect time, end-to-end latency (clicks),
TX duty, boot current, regulator path (BAT vs USB), unit-to-unit variation (two Sense boards).
Antenna-off tests say: low txpwr only, short.

## UI (`src/ui.html`)

Hebrew RTL, dark calm lab palette, no emoji-heavy chrome. Right sidebar: בדיקות · לוחות וצריבה · חי · תוצאות.
Top status bar always: TX board (port, fw, link, temp) · RX dongle · RSSI · loss %.
- בדיקות: stage tree with counts (done/total) left of detail; detail = title, why, setup steps, config chips,
  ▶ הרץ / ⏹, step table (auto metrics + editable manual fields + 🎧 play WAV + 1–5), notes, ☐ בוצע.
- לוחות וצריבה: a card per detected ESP32 (VID 303A/2886) with model, MAC, fw, role, nick, buttons
  צרוב כמשדר / צרוב כדונגל / החלף תפקיד, flash progress + log; firmware-mismatch banner.
- חי: dropdown per config key (sent live), waveform + VU, 60 s graphs RSSI/loss/kbps, 🔊 listen,
  ⏺ record, 📌 save snapshot with notes.
- תוצאות: all runs, filter by stage/test/board, compare chart (pick metric vs sweep key), ⬇ CSV.

## Verification

- Firmware: compiles with the local arduino-cli (esp32 3.3.12) for the FQBN above.
- Host+UI: `tests/test-demo.ps1` starts demo mode headless, calls every API, runs one sweep test end to
  end, checks run.json/WAV/CSV exist and metrics are numbers (tone → SNR > 20 dB in demo).
- Analysis self-check: synthetic 1 kHz tone + known noise → SNR/THD within tolerance.
- Real radio links can only be verified on the owner's laptop (BB) with two boards; home PC has no WiFi.
