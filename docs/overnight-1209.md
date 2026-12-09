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

11. **r06 stuck forever on "waiting for the link"**: r05 sweeps channel 1-6-11 over the radio but the mic kept ch 1
    saved; after r06's supply cycle mic on ch 1, dongle on ch 11.
12. **LiPo tests**: "put the clamps back" (end of the range tests) right before "take the supply wires off"; every
    LiPo test ended with a long "take the battery off, clamps back" card.
13. **Same reminder card on every step** (a04: "press next, the recording is 20 s" x7; "go back to BB" x6 ...).
14. **USB plug / unplug on every step of power sweeps over the radio** (c02 c05 c06 c07 r04 r09: codec / rate / frame /
    MHz / power save / txpwr). The mic is linked, the config could go through the dongle.
15. **A finished test opened again looks like it was never run** (list click, or after a reload / host restart):
    bare start screen, "start" as the main button. Likely the rest of the owner's "returns me to its start".
16. Current tests that also record: countdown said "recording, quiet room" while the owner must read meter A.
    Readings card said "save", the button says "continue". Progress said 7/17 at the end of c02.
17. "מ-מיקרופון": hyphen between a Hebrew prefix and the Hebrew chip (about 270 catalog texts).
18. A run left "running" by a closed app stayed "running" in the history forever.

19. After m01 "next test" went into m02-m05 (external speaker) one by one, each to skip by hand; p06 -> p05 (3A fuse).
20. (my own fix 7) the remembered "supply on" would still be trusted the next morning.
21. Order: stages 1-4 switched supply <-> USB 6 times (m01 usb, m07 supply, m08 usb, c02 supply, c03 usb, c05 supply).
22. Every power test ended "plug the USB back" and the next one began "unplug it".

Not fixed (decided): "play the recording" on the readings card needs headphones (no speakers on BB) - left as is,
the score is optional. Radio-off and sleep steps still need the USB for each config.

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
- 11: radio tests save the confirmed step config on the mic.
- 12: mic place also LiPo / nothing; each move said once.
- 13: 16 reminder cards marked once (short mode: first step only).
- 14: power steps go over the radio when the link stays and the radio is on; USB card as fallback.
  Demo: c02 3 plug pairs -> 0, r09 6 -> 0.
- 15: done test: green "already done (time, N steps), results below", "next test" main button, "run again" second.
- 16: "read meter A now" countdown; "press continue"; progress counts only cards that show (c02 9/9).
- 17: UI joins the prefix to the chip ("ממיקרופון").
- 18: orphan "running" runs listed as stopped.

Full demo walk of all 47 tests at 01:02-01:27 (before 14-18): 45 done; r08 / r09 / b02 "failed" were the
driver's fault (it turned the supply off on "turn it off and on again" and on "connect the LiPo"); re-run done.
- 19: "next test" skips needs_gear tests while other tests are left (they stay in the list, come last).
- 20: supply state trusted 60 min after the last supply card.
- 21: m07 first in stage 2, c02 after c01 c03 c04: 2 switches.
- 22: power test end restores the defaults over the radio when linked on the default link; else the USB card.

Second full demo walk, all 47 in list order (02:14-02:37, build eff5561): 47 done, 0 step errors.
Plug cards per test (demo): c05 c06 c07 0 (before tonight 10 / 8 / 6).
- 23: link sweeps on the supply (r01 r02 r08) change the link over the radio too (firmware: 20 s, then revert);
  r01 r02 r08 0 plug cards (were 8).
- 24: radio tests (r03 r05 r06) skip "supply off" when the supply is known on (no power cycle just to turn it on).

Third full demo walk, all 47 (03:02-03:23, build 5efdf48): 47 done, 0 step errors.

## דוח לנועם (לילה 09.12)

הרצתי את כל 47 הבדיקות שלוש פעמים במצב הדגמה (בפעם האחרונה: 47 הסתיימו, אף צעד לא נכשל), דרך המסך, כמו שאתה עובד. הכל בענף overnight-1209. לא נגעתי ב-master, לא העליתי גרסה ולא דחפתי.

מה עובד טוב יותר (איך לראות: הרץ את XIAO-AUDIO-LAB.bat מהענף):
1. "סיימתי בדיקה והיא חזרה להתחלה": מצאתי. אחרי "עצור" או כישלון חזר מסך ההתחלה. עכשיו יש כרטיס סיום עם "סמן כבוצע ועבור לבדיקה הבאה". בדיקה שכבר בוצעה מראה פס ירוק "הבדיקה הזו כבר בוצעה" וכפתור "לבדיקה הבאה".
2. Keysight בכל הכרטיסים: שקע 10A ו-LO, Shift+DCV. אין יותר COM / mA / חוגה. גם בציור.
3. בדיקות שצריכות רמקול מסומנות "דורש ציוד", ו"הבדיקה הבאה" מדלגת עליהן לבד. ציון השמיעה לא חובה.
4. הרבה פחות "חבר/נתק USB": בבדיקות חשמל ההגדרה עוברת ברדיו דרך הדונגל. c05: 10 כרטיסי USB, עכשיו 0. r01: 8, עכשיו 0.
5. האפליקציה זוכרת אם הספק דולק ואיפה המיקרופון (ספק / מטען נייד / סוללה), ואומרת כל שינוי פעם אחת. בדיקות טווח: "שחרר תפסנים" פעם אחת בהתחלה, "החזר" פעם אחת אחרי הבדיקה האחרונה. בדיקות רדיו לא מכבות ומדליקות את הספק סתם.
6. תיקנתי בדיקות שנכשלו בלי סיבה: m07 ו-c02 הקליטו שקט (אף אחד לא אמר "הדלק ספק"). r06 נתקע לתמיד על "מחכה לקישור" כי הערוץ לא נשמר.
7. תזכורות ("שמור על שקט", "חזור ל-BB") מופיעות רק בצעד הראשון. פס ההתקדמות נכון.
8. סדר: פחות מעברים בין ספק ל-USB (6 עכשיו 2). a05 לפני בדיקות הטווח.

מה עדיין לא בטוח:
- הכל נבדק רק בהדגמה. ההגדרה ברדיו בבדיקות חשמל (סעיף 4) עוד לא רצה על לוחות אמיתיים. אם המיקרופון לא מאשר, חוזר כרטיס ה-USB.
- בדיקות עם רדיו כבוי (p01, p02) ובדיקות שינה עדיין מבקשות USB בכל צעד. אי אפשר אחרת.
- "נגן את ההקלטה" צריך אוזניות.

החלטות שלקחתי:
- p05 (זרם שינה ב-µA) מסומנת "דורש ציוד: פיוז 3A תקין". בשקע 10A אין דיוק של µA.
- מצב הספק נשמר שעה. אחרי שעה (או למחרת) הכרטיסים אומרים אותו שוב.
- סדר שונה: m07, c02 ו-a05. המזהים והשמות לא השתנו.
- מצב הספק ומקום המיקרופון נשמרים ב-results\settings.json.

## סקירה שנייה (03:30-04:40, סוכן נפרד, עיניים חדשות)

עברתי על כל `git diff master..overnight-1209`, בעיקר על ההגדרה ברדיו בבדיקות חשמל (לא רצה על לוחות אמיתיים).

מה בדקתי ונראה תקין:
- ברדיו: אם המיקרופון לא מאשר תוך 8 שניות, או שאין דונגל, או שהקישור לא מחובר, חוזר כרטיס "חבר את ה-USB" ושולח שוב ישירות. ניסיון חוזר אחרי כרטיס שגיאה הולך ישר ל-USB.
- ערוץ / קישור לא נכון: האישור נבדק על הסטטוס של המיקרופון עצמו (cfg + מונה applied), לא על "נשלח".
- XIAO-AUDIO-LAB.bat היה בנוי מהמקור האחרון (בניתי מחדש ולא היה הבדל).
- ריצה שנעצרה שומרת צעדים שנמדדו. ריצה שהאפליקציה נסגרה באמצעה מוצגת "נעצר" ולא "רץ" לתמיד.

מה תיקנתי (קומיט לכל תיקון):
1. מצב ספק שנזכר "דולק" כשהוא בעצם כבוי: בבדיקת חשמל, אחרי ניתוק ה-USB המיקרופון מת והצעד הקליט שקט ו-0 mA כאילו תקין. עכשיו, אם הרדיו דולק והמיקרופון היה מחובר לדונגל, האפליקציה בודקת 5 שניות שהוא נשאר מחובר. אם נפל: כרטיס "{mic} כבה כשניתקת את ה-USB. הדלק את הספק" שממתין לקישור. בדיקה חדשה בהדגמה.
2. החזרת ברירת מחדל ברדיו בסוף בדיקת חשמל: אם הדונגל נותק באותו רגע, האפליקציה קרסה והריצה (שכל הצעדים שלה נמדדו) סומנה "שגיאה". עכשיו מבקשת לחבר USB ומחזירה ככה.

3. בדיקת ההדגמה (test-demo) המשיכה לעבור גם כשבניית ה-bat נכשלה, כלומר בדקה גרסה ישנה. עכשיו היא נכשלת אם הבנייה נכשלת.

מה עדיין פתוח:
- בדיקה עם רדיו כבוי (p01, p02) לא יכולה לזהות ספק כבוי אחרי ניתוק USB. שם רק המודד יגיד (0 mA).
- מקום המיקרופון (ספק / מטען נייד / סוללה) נשמר בלי תפוגה, בניגוד למצב הספק (שעה). אם הזזת אותו ביד בלי כרטיס, הכרטיס של המטען הנייד לא יופיע. כרטיס "ממתין לקישור" עדיין שם.
