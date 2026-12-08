# Wiring pictures: gaps and notes (catalog 0.3)

Every test in `src/tests.json` has `wiring.diagram` set to one of the 7 ids
(usb, dongle_usb, supply, supply_meters, scope, radio, battery). The tests below use the
closest id; their `wiring.steps` describe the real setup. Draw these variants later if wanted.

## Tests whose picture is only approximate

| test | diagram used | what the real setup adds or changes |
|---|---|---|
| r03-ble-phy | radio | mic on the supply with **meter A in series** (no meter B), 5 m from the dongle. Needs "radio + meter A". |
| b02-lipo-sag | scope | **LiPo instead of the supply** on the BAT wires, no meter A; meter B + scope probe on BAT+/BAT−. Needs "scope with LiPo". |
| b03-charge-current | battery | LiPo through meter A **and the mic on USB to BB** (charging; meter A reads negative). No dongle, no antenna. Needs "battery + USB". |
| p06-bat-vs-usb-path | supply_meters | 2nd step swaps to **USB through a USB tester** (supply wires off). Test is needs_gear (no USB tester). Needs "USB tester inline". |
| p03-boot-inrush | scope | meter A optional; the dongle 1 m away on BB. |
| a01-a03, a06-a09 (range / antenna / body / walls / dongle) | radio | mic on a **LiPo directly** (no meter); outdoors for a01-a03. The radio picture says "supply or LiPo". |
| a04-txpwr-10m, b06-low-power-profile | battery | mic 10 m from the dongle; meter A travels with the mic. |
| p04, c02, c05-c07, r01, r02, r04, r09, b01, b04, b05 | supply_meters | plus the dongle on BB 1 m away (c05, c06, b05: mic 30 cm from the BB speaker). The picture has no dongle. |
| m07, r08, a05 | supply | plus the dongle on BB 1 m away. |

## Notes for the engine / UI owner (not content)

- The catalog has no `cable` fields any more. The engine must behave as `regular` always
  (plug → config → unplug per power step, plug back at the end). With `Cable = "cut"` still the
  default in `src/lab.cs`, power tests would skip every plug/unplug card.
- p05 (sleep): config sends `sleep`; in deep sleep the mic drops off USB by itself, so the
  `mic_usb_off` card can pass before the owner pulls the cable. The each cards tell him to unplug
  right after the sleep command, even if the screen moved on.
- p03 and a05 power-cycle the mic in the `each` cards, which run before the step's config.
  The prep now ends with an unplug card (`mic_usb_off`) so USB 5 V does not keep the board alive.
  Step 1 of p03 boots with the previously saved config (defaults); rounds 2-3 use the test's config.
- While USB is plugged with the supply on the BAT pads, the charger pushes current back into the
  supply: meter A reads 0 / negative and the BAT voltage can rise toward 4.2 V. Cards say to read
  only after unplug.
- `wiring.steps` strings use `{mic}` / `{dongle}` tokens and contain `BAT+` / `BAT−` and number+unit
  runs: render them with the same chip + bidi isolation as the cards.
