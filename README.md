# XIAO AUDIO LAB

A lab tool for testing a Seeed XIAO ESP32-S3 Sense as a tiny audio transmitter: microphone → radio → USB dongle → PC.
One file: `XIAO-AUDIO-LAB.bat`. It installs its own tools, builds the firmware, flashes the boards from the browser, runs 47 tests, analyses the audio and saves the results with CSV export.

v0.3 (2026-12-08): **regular USB cable only.** The cut cable is gone (x00 removed). In power tests the app asks to plug the מיקרופון USB in for config and to unplug it before every measurement (USB 5 V would feed the board and spoil the reading), and detects both. Every test now has a wiring picture (`wiring.diagram`: usb, dongle_usb, supply, supply_meters, scope, radio, battery) and step-by-step wiring (`wiring.steps`). Boards: **מיקרופון** (Sense, red) and **דונגל** (plain S3, blue). Meters: **מודד A** = current, in series; **מודד B** = volts, on the BAT pads.
First use: flash both boards → run stage 0 `x01-bench-check` (supply + meters + USB unplug) → stage 1.
Guide (Hebrew, with "how to connect" per diagram): [docs/guide.html](docs/guide.html) / [docs/XIAO-AUDIO-LAB-guide.pdf](docs/XIAO-AUDIO-LAB-guide.pdf). Wiring pictures still needed: [NOTES-WIRING.md](NOTES-WIRING.md).

## התקנה ראשונה ב-BB
פעם אחת בלבד. צריך git ‏(Git for Windows) וגישה לריפו הפרטי ב-GitHub.
1. פותחים חלון PowerShell או cmd ומריצים:
   ```
   cd C:\
   git clone https://github.com/noamsolomon123/xiao-audio-lab
   ```
   נוצרת התיקייה `C:\xiao-audio-lab`.
2. קיצור דרך בשולחן העבודה: נכנסים לתיקייה, קליק ימני על `START-XIAO-AUDIO-LAB.bat` ← **Show more options** ← **Send to** ← **Desktop (create shortcut)**.
3. מעכשיו לוחצים רק על הקיצור. הוא מוריד את הגרסה החדשה (`git pull --ff-only`) ופותח את המעבדה. בלי אינטרנט הוא כותב שורה אחת ופותח את הגרסה שכבר יש.
4. בפעם הראשונה בוחרים **1** (מתקין כלים ובונה קושחה). אחרי עדכון גרסה שוב **1**, אחרת **2**.

התוצאות נשמרות ב-`results\` בתוך התיקייה. git לא נוגע בה, אז העדכון אף פעם לא מתנגש בתוצאות.

## Install on the laptop (BB), without git
1. Download `XIAO-AUDIO-LAB.bat` into its own folder, e.g. `C:\XiaoAudioLab\` (results are saved next to it, in `results\`).
2. Right-click → Properties → tick **Unblock** if it shows (file came from the internet).
3. Double-click → choose **1** (first time: downloads arduino-cli + ESP32 core if not already there from XIAO CAM, ~1 GB, then builds the firmware).
4. The browser opens on `http://127.0.0.1:8790`. Plug in both boards → **Boards & flash** screen → "Flash as TX" on the Sense, "Flash as dongle" on the plain S3.
5. Next times: double-click → **2**. Try without boards: **3** (demo).

## Development
- `src/fw.ino` firmware (TX + RX roles) · `src/lab.cs` host · `src/ui.html` UI · `src/tests.json` test catalog · `src/main.ps1` bat skeleton.
- Build the bat: `powershell -File scripts/assemble.ps1` (must stay ASCII; UI and catalog are embedded as base64).
- Tests: `tests/test-analysis.ps1`, `tests/test-demo.ps1` (headless demo end-to-end), `tests/validate-catalog.ps1` (catalog schema, wiring, no cut-cable leftovers).
- PDF guide: `chrome --headless=new --no-pdf-header-footer --print-to-pdf=docs\XIAO-AUDIO-LAB-guide.pdf file:///<repo>/docs/guide.html`.
- Spec: `docs/superpowers/specs/2026-12-06-xiao-audio-lab-design.md` + v0.2 `docs/superpowers/specs/2026-12-07-guided-mode-design.md`.
- UI mock without the C# host: `node tests/fixtures/mock-host.mjs [port]`.
