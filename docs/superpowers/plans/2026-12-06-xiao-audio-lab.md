# XIAO AUDIO LAB Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: superpowers:subagent-driven-development. Steps use `- [ ]`.
> Contracts (packets, commands, config keys, HTTP API, catalog schema, metrics) are in
> `docs/superpowers/specs/2026-12-06-xiao-audio-lab-design.md` — that file is the source of truth.

**Goal:** One-file `XIAO-AUDIO-LAB.bat` that flashes TX/RX firmware to XIAO ESP32-S3 boards and runs a
web lab app to execute, measure and document ~40 audio/radio/power tests.

**Architecture:** Same build method as `C:\dev\xiao-cam` (bat → PowerShell → arduino-cli + Add-Type C# host
→ local web UI). Three parallel tracks with fixed contracts, then integration.

**Tech Stack:** Arduino-ESP32 3.3.12 (ESP_I2S PDM, WiFi, esp_now, BLE), C# 5 / .NET Framework via
Windows PowerShell Add-Type, plain HTML/JS (no framework, no CDN — offline-safe), JSON.

Local tools: arduino-cli at `%LOCALAPPDATA%\XiaoCam\arduino-cli\arduino-cli.exe` with
`ARDUINO_DIRECTORIES_DATA=%LOCALAPPDATA%\XiaoCam\arduino15`, `ARDUINO_DIRECTORIES_USER=%LOCALAPPDATA%\XiaoCam\user`
(esp32 core 3.3.12 already installed). Reference implementation for patterns: `C:\dev\xiao-cam\src\`
(fw.ino framing + PDM mic, studio.cs serial reader/web server, main.ps1, scripts/assemble.ps1).

## Files

| File | Responsibility | Track |
|---|---|---|
| `src/fw.ino` | firmware, TX+RX roles | A |
| `src/lab.cs` | host: boards/serial, flash, run engine, analysis, results, HTTP, demo | B |
| `src/ui.html` | web UI | C |
| `src/tests.json` | test catalog | C |
| `src/main.ps1`, `scripts/assemble.ps1` | bat skeleton + assembler | B |
| `tests/test-demo.ps1`, `tests/test-analysis.ps1` | headless checks | B |

## Track A — firmware (`src/fw.ino`)

- [ ] A1 Skeleton: framing (`XAUD/XSTA/XMSG/XPNG`), USB command parser, NVS config with all keys + defaults, role, `get/set/apply/save/defaults/role/ping/reboot`, XSTA at 1 Hz (incl. internal temp sensor, heap, cpu MHz). Compile.
- [ ] A2 Audio source: PDM mic task (CLK 42 / DATA 41) at `rate`, `src` mic/tone/silence, digital `gain` with clip count, frame by `frame_ms`, encoders pcm16/pcm8/ulaw/ima-adpcm. `link usb` streams XAUD to USB. Compile.
- [ ] A3 ESP-NOW link (RX beacon, TX pairs, audio + control frames, split ≤ 250 B, seq/loss/jitter/rssi at RX, `tx <line>` relay, relayed XSTA). Compile.
- [ ] A4 WiFi UDP/TCP links (RX SoftAP, TX STA, ports 5005/5006), `wifi_ps`, `txpwr`, `ch`. Compile.
- [ ] A5 BLE link (TX peripheral, RX central, MTU/DLE/PHY). Compile.
- [ ] A6 Power controls: `cpu` (setCpuFrequencyMhz), `radio 0`, `sleep light:/deep:`, `led`; safety revert after 10 s without dongle contact; coordinated link switch. Compile with `@@FWVER@@` replaced. Commit after each step.

Verification: `arduino-cli compile --fqbn esp32:esp32:XIAO_ESP32S3:PSRAM=opi,USBMode=hwcdc,CDCOnBoot=default` → exit 0, report flash/RAM use.

## Track B — host (`src/lab.cs`, `src/main.ps1`, `scripts/assemble.ps1`, tests)

- [ ] B1 `XAnalysis` static class (pure functions on short[] + rate): rms/peak dBFS, noise floor, SNR, THD via FFT, freq-response points, DC, clip count; WAV write/read; signal generators (tone1k, sweep, silence, clicks). `tests/test-analysis.ps1` asserts on synthetic signals (1 kHz −12 dBFS + −60 dBFS noise → SNR 45–51 dB, THD < 1 %). Run → PASS. Commit.
- [ ] B2 Codec decoders matching the firmware (pcm16/pcm8/ulaw/ima-adpcm) + round-trip self-check in test-analysis.ps1 (encode in C# too). Commit.
- [ ] B3 Boards: scan COM ports (VID 303A/2886) every 2 s, one serial reader per port, frame parser, XSTA/XMSG/XPNG handling, ping-based RTT, audio ring buffer per board, nicknames `boards.json` by MAC. Demo source (two fake boards, synthetic audio + stats) behind the same interface.
- [ ] B4 Flash: `POST /api/flash` closes port → `arduino-cli upload -p <port> --fqbn ... --input-dir <build>` (paths passed from main.ps1) → reopen → `role X` + `save`; progress + log in state. Demo: fake progress.
- [ ] B5 Run engine + results store per spec (steps, settle, signal playback via SoundPlayer, record WAV, metrics, run.json, done.json, manual fields, CSV export with BOM).
- [ ] B6 HTTP server (HttpListener or TcpListener as in xiao-cam) with every endpoint in the spec, live PCM endpoint, snapshot.
- [ ] B7 `main.ps1` (menu: 1 build+open, 2 open, 3 demo; env `XAL_MODE`, `XAL_NOBROWSER`), `assemble.ps1` (base64-embeds ui.html + tests.json, ASCII check, CRLF, version.json). `tests/test-demo.ps1` runs bat in demo headless, hits all APIs, runs one sweep test, checks files + CSV + metric numbers. Run → PASS. Commit.

## Track C — UI + catalog (`src/ui.html`, `src/tests.json`)

- [ ] C1 `tests.json`: 6 stages, ~40 tests per spec schema, Hebrew text, each with why/setup/params/sweep/step_s/signal/metrics/manual. Validate: JSON parses, every params/sweep key is a spec config key with legal values, ids unique.
- [ ] C2 UI shell: RTL, dark calm palette, right sidebar 4 screens, top status bar polling `/api/state` 1 Hz.
- [ ] C3 בדיקות screen (tree + detail, run/stop, step table with metrics + editable manual fields + WAV play + rating, notes, done checkbox).
- [ ] C4 לוחות וצריבה screen (cards, flash buttons + progress/log, nick edit, fw-mismatch banner).
- [ ] C5 חי screen (config dropdowns sending `set`+`apply` via RX relay when link≠usb, waveform/VU canvas, 60 s graphs, WebAudio listen from `/api/live/pcm`, record, snapshot).
- [ ] C6 תוצאות screen (runs list, filters, compare chart canvas metric vs sweep value, CSV link).
- Verification: opens against demo host with no console errors (checked in integration).

## Integration (main session)

- [ ] I1 Assemble bat, run `tests/test-demo.ps1` → PASS. Compile firmware via bat `build` mode.
- [ ] I2 Drive the UI in the browser against demo mode: every screen, one run, rating, export. Fix issues.
- [ ] I3 Independent review (fresh agent) of firmware against spec; fix confirmed bugs.
- [ ] I4 README (short, Hebrew usage), commit. Report to owner what is verified vs needs real hardware.
