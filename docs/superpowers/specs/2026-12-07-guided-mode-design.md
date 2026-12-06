# XIAO AUDIO LAB v0.2: guided mode + reliability fixes (2026-12-07)

Extends `2026-12-06-xiao-audio-lab-design.md` (still the source of truth for everything not changed here).

Why: the owner opened v0.1 and felt it was "too cluttered". He knows the theory, but he is new to operating the lab gear.
He asked for:
- one test at a time;
- the app telling him exactly what to do at every moment (supply volts and limit, meter wiring, when to plug or unplug USB);
- the app detecting USB plug and unplug by itself.

A 3-agent audit (07.12) found the pipeline loses commands silently and the UI reports success on failure. Both are fixed here.
Review page for the owner: https://claude.ai/artifact/HAWZXRH6vtcd4wxWwxAF5J

## Owner decisions (07.12)

- **Board names everywhere in the UI, instructions and results: `מיקרופון`** = XIAO S3 Sense (role tx, red `#ff6b6b`, red sticker),
  **`דונגל`** = plain XIAO S3 (role rx, blue `#6aa9ff`, blue sticker, always plugged in BB).
  Never show TX / RX / משדר / קולט / Sense-A in the UI (internal code keeps tx/rx).
- Boards are plugged into BB (the owner's laptop). The home PC has no WiFi and no boards. Results come back to us as a CSV/zip over Telegram.
- Gear: bench supply, several multimeters (A = current in series, B = volts on the BAT pads), scope, small LiPo.
- **Mic USB cable, two modes** with a settings switch `cable: cut | regular` (default `cut`), changeable any time, even mid-run:
  - `cut`: a USB cable with the red 5 V wire cut. Data works, power comes only from the supply, and USB stays plugged in all the time. Nothing is ever plugged or unplugged.
  - `regular`: the fallback. The app tells the owner when to plug and unplug, and detects both.
- Per-step plug/unplug in `regular` mode (p02: plug → config → unplug → read, 3 times) is preferred over timed autonomous plans (owner: "more reliable").
- The format of every guided test: **why / what the PC does / what your hands do / what comes out**. One instruction card at a time.
- The owner trusts us with the content of the other tests and will not review them one by one.

## Catalog schema additions (`src/tests.json`)

Existing fields stay: `params`, `sweep`, `manual_sweep`, `step_s`, `signal`, `metrics`, `manual`, `why`, `setup`.
New fields:

| field | meaning |
|---|---|
| `mode` | where the מיקרופון is: `"power"` (on the bench supply, controlled over its USB data line; meters attached), `"usb"` (on USB, audio over USB, `link usb`), `"radio"` (away from the PC on battery or supply, controlled only through the דונגל) |
| `record` | `true` (default): record received audio each step. `false`: no audio; the step is a countdown plus a form (power tests with stream/radio off) |
| `settle_s` | seconds to wait after config is confirmed (default 2; power tests use 15) |
| `prep` | array of instruction cards shown once before the first step. Card = `{ "text": "...", "wait": "next" \| "mic_usb_on" \| "mic_usb_off" \| "mic_link" \| "mic_gone", "cable": "cut" \| "regular" (optional: show only in that mode) }` |
| `each` | array of cards shown before every step (after config). `{value}` in text = this step's sweep/manual value |
| `finish` | array of cards shown after the last step |
| `repeat` | integer ≥ 1, run all steps this many times (p03: 3), default 1 |
| `needs_usb_unplug` | `true` = the measurement needs USB unplugged even in `cut` mode (µA sleep tests) |
| `gear` | short list of what to have on the bench, shown at the top (e.g. `["ספק", "מולטימטר A (זרם)", "מולטימטר B (מתח)"]`) |

Text tokens: `{mic}` and `{dongle}` render as the coloured board-name chips. `{value}` is the step's value.
All text is Hebrew, short, imperative, one action per card.
Exact numbers belong in the text: volts, current limit, meter range, scope V/div, time/div, trigger.

Stage 0 `הכנה` (new) has two tests:
- `x00-cable-check`, the cut-cable self test:
  1. Supply on and cut cable in: wait `mic_usb_on`. This proves data passes.
  2. Supply off: wait `mic_gone`. This proves 5 V is cut.
  3. If the mic does not disappear within 10 s, the UI offers to switch to `regular`.
- `x01-usb-bias`: mA with the cut cable plugged in, then with it unplugged. This measures the current the USB data line itself draws.

## Run engine: guided flow (`src/lab.cs`)

Before the run (preflight, refuse with a Hebrew reason, `ok:false`):
- דונגל present, fresh, fw == expected.
- מיקרופון reachable: on USB for `usb`, and for `power` in `cut` mode. Through the דונגל (`peer connected`) for `radio`.
- In `power` + `regular` mode the run starts and the first card asks to plug in.

Per step, the engine sets `run.guide` and waits:

1. **`manual_sweep` / `each` cards**: `wait next`.
2. **Config**:
   - `power` + `regular`: card "חבר USB ל-{mic}" (`mic_usb_on`). Send config + `save`, then confirm. Card "נתק USB" (`mic_usb_off`).
   - `power` + `cut`, or `usb`: send directly, then confirm.
   - `radio`: send through the דונגל relay, then confirm.
   - **Confirm** = poll the מיקרופון STA (direct or `relay`) until every sent key equals `cfg` and `applied` increased, up to 8 s. Otherwise the step error is `"ההגדרה לא אושרה על ידי המיקרופון"` and the run pauses with retry / skip / stop.
3. **Settle**: countdown `settle_s`.
4. **Measure**:
   - `record:true`: record `step_s` and play the signal, as today.
   - `record:false`: countdown `step_s` with the card "קרא עכשיו את מולטימטר A".
5. **Manual fields**: if the test has `manual`, the card is an input form (`wait input`). The owner saves → next step. The fields stay editable afterwards, as today.

After the last step: the `finish` cards. In `power` + `regular`, the last card is "חבר USB בחזרה" (`mic_usb_on`). Then defaults are restored (`radio 1`, `stream 1`, …, `save`).

Repeat: the whole step list runs `repeat` times. Every row is kept. The UI shows "סבב 2 מתוך 3".

`run.guide` (in `/api/state` → `run`):

```
{ "card": n, "of": total, "kind": "next|auto|input|countdown|error",
  "text": "...", "wait": "next|mic_usb_on|mic_usb_off|mic_link|mic_gone|input|countdown",
  "fields": ["mA_avg","V"], "secsLeft": 12.5, "step": 2, "steps": 3, "round": 1, "rounds": 3,
  "value": 160, "err": "" }
```

New endpoints:
- `POST /api/next {fields?}`: advances a `next`/`input` card (input fields are saved into the current step's `manual`).
- `POST /api/retry`, `POST /api/skip`: answer an `error` card.
- `GET /api/settings`, `POST /api/settings {cable}`: persisted in `results/settings.json`. Default `cut`.

Demo:
- `POST /api/demo/usb {on}` and `POST /api/demo/supply {on}` simulate the מיקרופון USB and the bench supply.
- In the demo world the מיקרופון is "visible on USB" when (usb on) and (supply on, or cable regular).
- The demo UI shows two small simulation buttons, so the guided flow is testable without boards.

## Reliability fixes (audit 07.12)

Firmware (`src/fw.ino`):
- F1 `Serial.setRxBufferSize(4096)` before `Serial.begin`.
- F2 `cmdQ` 32 entries, `xQueueSend(..., pdMS_TO_TICKS(20))`.
- F3 `link usb` + `radio 1`: radio up idle (ESP-NOW beacon/peer), audio stays on USB. This makes m08 meaningful.
- F4 Link switch to WiFi:
  - The TX builds the SSID `XAL-<last4>` from the known dongle MAC and joins directly, with a rescan every 1.5 s if that fails.
  - The revert window for a link change is 20 s.
  - The dongle clears `rxFollow` only after ≥ 2 s of steady contact.
- F5 Set the ESP-NOW PHY rate explicitly (e.g. 11 Mbps / MCS) and report it as `espnowRate` in XSTA.
- F6 `rate 8000` with `src mic`: capture at 16 k and decimate by 2.
- F7 Safe BLE teardown: a stopping flag that `onDisconnect` checks; disconnect, wait, deinit. Connect timeout 3 s.
- F8 The RX loss counter resets `haveSeq` after 3 s without contact.
- F9 Count BLE notify failures in `sendFails`; update TX RSSI in BLE mode.
- F10 `wifi_ps` / `txpwr` changes apply in place without restarting the link.

Host (`src/lab.cs`, `src/main.ps1`):
- H1 Relayed config order: all non-link `tx set` lines, then `tx set link`, then one `tx apply`, then the dongle switches. Space relayed lines 5 ms apart.
- H2 Confirm the applied config (see the engine above).
- H3 Count leading and trailing gaps as dropouts. No frames → loss 100 %, dropouts 1, dropout_max = the step length.
- H4 No `AudioBoard` fallback to an arbitrary board.
- H5 Preflight (see above). A run whose every step failed has `state:"failed"`.
- H6 `lock(run)` around every mutation and the serialization of a run.
- H7 Serial close outside `lock(boards)` on a throwaway thread. `AppDomain.UnhandledException` → note + log.
- H8 Pin `esp32:esp32@3.3.12` in `main.ps1`.
- H9 All user-facing host errors in Hebrew.
- H10 Do not set `err:"no audio arrived"` when the step has `record:false` / `stream=0` / `radio=0`.
- H11 Snapshot uses the real `frame_ms`.
- H12 `r07`: the latency baseline is a `usb` step.
  - `ClickOnsets`: use a local threshold, i.e. a per-second window peak × 0.5.
- H13 Units map: `heap` in KB. The UI owns the Hebrew unit labels.
- H14 The HTTP server rejects POSTs without `Content-Type: application/json`, and requests whose `Host` is not `127.0.0.1` / `localhost`.

UI (`src/ui.html`):
- U1 `api.j` throws on `ok:false`. Every toast says what really happened.
- U2 Flash shows ✓ / ✗ with a Hebrew error. Buttons are disabled while flashing.
- U3 Board names and colours as above, everywhere.
- U4 Test screen = one big guided card, plus a small progress line. The step table is collapsed under "תוצאות הבדיקה". Hebrew labels for every config key and unit. No English chips.
- U5 First run with no boards: open on לוחות וצריבה with three numbered steps (plug in the דונגל → flash it; plug in the מיקרופון → flash it).
- U6 Stop is not in the Run button's spot and needs a confirm (in-page, no `confirm()`).
- U7 Settings: cable switch (cut/regular) with a one-line explanation of each, plus a link to run `x00-cable-check`.
- U8 Results:
  - Snapshots open.
  - Compare plots only runs that share the same x key.
  - Board column = name (מיקרופון/דונגל) + nick.
  - Rating and notes columns.

## Verification

- `tests/validate-catalog.ps1` validates the new fields:
  - `mode` is required;
  - `wait` values are legal;
  - every `{token}` is known;
  - `power` tests have `gear`;
  - all 46+2 tests have Hebrew `prep` or `each` cards.
- `tests/test-demo.ps1`:
  - runs a `power` test end to end in both cable modes, driving `/api/demo/usb` and `/api/demo/supply`;
  - covers the error card (config not confirmed → retry) and preflight refusal with no boards.
- Firmware compiles (3.3.12, FQBN in the base spec).
- The browser walk-through in demo uses the simulation buttons.
- Real hardware: only on BB, by the owner. It ships with a first-use checklist.
