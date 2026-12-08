# Overnight 2026-12-09 (branch overnight-1209)

Method: demo host (XAL_MODE=demo, port 8897, scratch results), Playwright driving the real UI like the owner:
read each card, click "הבא", toggle the simulated USB / supply when a card says so, type the readings.
Step length forced to 2 s (api.run stepS) so all 47 tests fit in the night.

## FRICTION (ranked, worst first)

1. **"Finished a test and it went back to its start"** - reproduced. The range tests (a01-a03) say "if there is no
   link at all, press stop: the range is the previous step". Stop = state `stopped` -> the UI only toasts
   "הבדיקה נעצרה" for 3.5 s and shows the test's start screen ("התחל") again, not marked done. Same for a run that
   ends `failed` (every step errored / skipped) or `error`. The end handling also keyed on `S.sel` (the test
   selected in the list) instead of the run that ended, and two polls could run at once (button poll + 1 s timer).
2. **No speakers on BB** - m02, m03, m04, m05, r07 (and the tone part of c05, c06, b05) play a tone / sweep / clicks
   from BB's speaker. Nothing said so; they are not marked "needs gear". And the 1-5 listening score was mandatory,
   so without speakers / headphones the form could not be passed without inventing a number.
3. **Meter cards still describe a generic meter** (COM, mA jack, turn the dial to DC mA, µA jack). Owner has a
   Keysight 34465A with the 3 A fuse blown: current only through the 10A jack + LO, Shift+DCV (= DCI), terminals 10A.
   The wiring drawing labels the jacks COM / mA / VΩ. The µA sleep test (p05) cannot resolve µA on the 10 A range.
4. **Needless USB plug / unplug** in power tests: every step / round re-sends the config over USB even when it is the
   same config that was already sent and saved (p03 3 rounds = 3 extra plug-unplug pairs, a05, b01, b04 ...).
5. Small wording: measure countdown says "קרא עכשיו את מולטימטר A" while every card says "מודד A";
   power tests without audio show "מקליט - שקט בחדר"; host texts "ל-{mic}" print "ל-מיקרופון".
6. First page load right after the host starts can jump to the Boards screen because the boards are not seen yet.
7. **Power test after a USB test recorded nothing** (m07, c02: "לא הגיע אודיו" on every step). USB tests say "supply
   off"; the next power test's "off + on" pair was hidden in short mode as a no-op, so nobody said "supply on".
   Consecutive USB tests each said "supply off" again.
8. **Stop marked a finished step as failed**: stop pressed on step N+1's cards labelled step N "נעצר".
9. **p03 / a05 power cycles**: after "supply off" the dongle still says "connected" for a moment, so the next
   "supply on, wait for the link" card passed at once and the step recorded a dead mic.
10. **Range tests churn**: every a-test ends "put the supply clamps back" and the next a-test starts "take the clamps
    off, power bank on". a05 (bench supply) sat between a04 and a06.

## Fixes (one commit each, tests green after each)

- 1: end card after stopped / failed / error (stopped with data: "mark done, next test" / "run again"); end handling
  by the run's own id; one poll at a time. Range cards say press stop, then mark done.
- 8: host marks only a step that measured nothing as stopped.
- 2: m02 m03 m04 m05 r07 b05 "needs gear: external speaker" (sorted last, skippable); c05 c06 say what is still
  measured without a speaker; listening score optional.
- 3: Keysight texts everywhere (10A + LO, Shift+DCV, Terminals 10A, never 3A); drawing jacks LO / 10A / HI;
  p05 needs_gear (3A fuse); "מודד A" everywhere.
- 7 + 4 + 9: host remembers the supply state the owner was told; first config of a power test sent before prep;
  same config = no plug cycle; supply-on card waits for the link to drop first.
- 10: host remembers mic on power bank / bench (saved in settings.json with the supply state); range tests
  release the clamps once; the first bench test after them says "power bank off, clamps back" once; a05 moved
  first in stage 5.
