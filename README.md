# XIAO AUDIO LAB

A lab tool for testing a Seeed XIAO ESP32-S3 Sense as a tiny audio transmitter: microphone → radio → USB dongle → PC.
One file: `XIAO-AUDIO-LAB.bat`. It installs its own tools, builds the firmware, flashes the boards from the browser, runs 46 tests, analyses the audio and saves the results with CSV export.

User guide (Hebrew, with screenshots): [docs/XIAO-AUDIO-LAB-guide.pdf](docs/XIAO-AUDIO-LAB-guide.pdf)

## Install on the laptop (BB)
1. Download `XIAO-AUDIO-LAB.bat` into its own folder, e.g. `C:\XiaoAudioLab\` (results are saved next to it, in `results\`).
2. Right-click → Properties → tick **Unblock** if it shows (file came from the internet).
3. Double-click → choose **1** (first time: downloads arduino-cli + ESP32 core if not already there from XIAO CAM, ~1 GB, then builds the firmware).
4. The browser opens on `http://127.0.0.1:8790`. Plug in both boards → **Boards & flash** screen → "Flash as TX" on the Sense, "Flash as dongle" on the plain S3.
5. Next times: double-click → **2**. Try without boards: **3** (demo).

## Development
- `src/fw.ino` firmware (TX + RX roles) · `src/lab.cs` host · `src/ui.html` UI · `src/tests.json` test catalog · `src/main.ps1` bat skeleton.
- Build the bat: `powershell -File scripts/assemble.ps1` (must stay ASCII; UI and catalog are embedded as base64).
- Tests: `tests/test-analysis.ps1`, `tests/test-demo.ps1` (headless demo end-to-end), `tests/validate-catalog.ps1`.
- Spec: `docs/superpowers/specs/2026-12-06-xiao-audio-lab-design.md`.
