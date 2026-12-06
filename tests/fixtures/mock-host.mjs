// Mock of the C# host API (spec "Host contract") for testing src/ui.html without hardware.
// Usage: node tests/fixtures/mock-host.mjs [port]   (default 8790)
import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..', '..');
const PORT = Number(process.argv[2] || process.env.PORT || 8790);
const catalog = JSON.parse(fs.readFileSync(path.join(root, 'src', 'tests.json'), 'utf8'));
// Mock flags: --no-boards (first-run screen), MOCK_SPEED (countdown scale, default 0.25)
const NO_BOARDS = process.argv.includes('--no-boards');
const SPEED = Number(process.env.MOCK_SPEED || 0.25);
// v0.2 guided tests (spec 2026-12-07): override / add so the UI can be driven without the real catalog.
const GEAR_P = ['ספק מעבדה', 'מולטימטר A (זרם)', 'מולטימטר B (מתח)'];
const guided = [
  { id: 'x00-cable-check', stage: 0, title: 'בדיקת הכבל החתוך', mode: 'power', record: false, step_s: 0, settle_s: 0, signal: 'none', params: {}, sweep: null, metrics: [], manual: [],
    why: 'מוודא שהכבל החתוך מעביר נתונים אבל לא מעביר 5 V. ככה אפשר להשאיר אותו מחובר כל הזמן.',
    gear: ['ספק מעבדה', 'כבל USB חתוך'],
    prep: [{ text: 'כוון את הספק ל-3.90 V, הגבלת זרם 500 mA, וחבר אותו לפדים BAT+ / BAT- של {mic}.', wait: 'next' },
      { text: 'הדלק את יציאת הספק וחבר את הכבל החתוך בין {mic} למחשב.', wait: 'mic_usb_on' },
      { text: 'כבה את יציאת הספק. הכבל נשאר מחובר.', wait: 'mic_gone' }],
    finish: [{ text: 'הכבל תקין: נתונים עוברים, 5 V חתוך. הדלק את הספק בחזרה.', wait: 'mic_usb_on' }] },
  { id: 'p01-baseline-radio-off', stage: 1, title: 'זרם בסיס: רדיו כבוי, בלי שידור', mode: 'power', record: false, settle_s: 15, step_s: 20, signal: 'none',
    why: 'נקודת אפס: כמה הלוח צורך לפני שהרדיו והאודיו מוסיפים משהו. כל מספר אחר נמדד מולה.',
    gear: GEAR_P, params: { link: 'usb', radio: 0, stream: 0, cpu: 240, led: 0, src: 'silence' }, sweep: null, metrics: ['temp_c', 'heap'], manual: ['mA_avg', 'V', 'notes'],
    prep: [{ text: 'כוון את הספק ל-3.90 V והגבלת זרם 500 mA. היציאה כבויה.', wait: 'next' },
      { text: 'חבר את מולטימטר A בטור ב-BAT+ של {mic}. טווח mA, מצב DC.', wait: 'next' },
      { text: 'חבר את מולטימטר B על הפדים BAT+ / BAT- של {mic}. טווח 20 V DC.', wait: 'next' },
      { text: 'הדלק את יציאת הספק. {mic} יופיע במחשב דרך הכבל החתוך.', wait: 'mic_usb_on', cable: 'cut' },
      { text: 'הדלק את יציאת הספק.', wait: 'next', cable: 'regular' }] },
  { id: 'p03-boot-inrush', stage: 1, title: 'זרם הדלקה (boot) ושקיעת מתח', mode: 'power', record: false, settle_s: 5, step_s: 15, signal: 'none', repeat: 3,
    why: 'בהדלקה הרדיו מתכייל ויש קפיצת זרם קצרה. סוללה קטנה או מווסת חלש יכולים לאתחל את הלוח בלולאה.',
    gear: GEAR_P, params: { link: 'espnow', radio: 1, stream: 1, txpwr: 20, cpu: 240 }, sweep: null, metrics: ['rssi_avg', 'loss_pct'], manual: ['mA_peak', 'V_sag', 'notes'],
    prep: [{ text: 'ספק 3.90 V, 500 mA על BAT+ / BAT- של {mic}. מולטימטר A במצב Peak (Max-hold), טווח A.', wait: 'next' },
      { text: 'מולטימטר B במצב Min על BAT+ / BAT-. {dongle} מחובר למחשב.', wait: 'next' }],
    each: [{ text: 'כבה את יציאת הספק. אפס את ה-Peak ב-A ואת ה-Min ב-B.', wait: 'next' },
      { text: 'הדלק את יציאת הספק.', wait: 'mic_usb_on', cable: 'cut' },
      { text: 'הדלק את יציאת הספק. {mic} יתחבר ל-{dongle} ברדיו.', wait: 'mic_link', cable: 'regular' }] },
  { id: 'r09-txpwr-current', stage: 4, title: 'הספק שידור מול זרם (3 מ\')', mode: 'radio', record: true, settle_s: 2, step_s: 15, signal: 'none',
    why: 'כמה כל dBm עולה בזרם, ומאיזה הספק אין יותר רווח ב-RSSI ובאובדן במרחק קצר.',
    gear: ['ספק מעבדה', 'מולטימטר A (זרם)', 'מטר מדידה'], params: { link: 'espnow', src: 'tone', rate: 16000, codec: 'adpcm', frame_ms: 20, ch: 6 },
    sweep: { key: 'txpwr', values: [2, 8, 14, 20] }, metrics: ['rssi_avg', 'rssi_min', 'loss_pct', 'jitter_ms'], manual: ['mA_avg', 'mA_peak', 'notes'],
    prep: [{ text: 'שים את {mic} על הספק (3.90 V) במרחק 3 מ\' מ-{dongle}, בקו ראייה.', wait: 'next' },
      { text: 'נתק את ה-USB מ-{mic} והדלק את הספק.', wait: 'mic_link' }],
    each: [{ text: 'הספק שידור {value} dBm. כשהמספר במולטימטר A מתייצב, לחץ הבא.', wait: 'next' }] }
];
if (!catalog.stages.some((s) => String(s.id) === '0')) catalog.stages.unshift({ id: 0, name: 'הכנה' });
for (const g of guided) { const i = catalog.tests.findIndex((t) => t.id === g.id); if (i >= 0) catalog.tests[i] = g; else catalog.tests.unshift(g); }
const byId = Object.fromEntries(catalog.tests.map((t) => [t.id, t]));
// demo world (spec: Demo) + settings
const settings = { cable: 'cut' };
const sim = { usb: true, supply: true };
const micVisible = () => sim.usb && (sim.supply || settings.cable === 'regular');
const micPowered = () => sim.supply || (sim.usb && settings.cable === 'regular');

const cfgDefaults = { link: 'espnow', rate: 16000, codec: 'pcm16', frame_ms: 20, txpwr: 20, cpu: 240, gain: 12, wifi_ps: 'none', ch: 6, ble_phy: '2m', stream: 1, src: 'mic', radio: 1, sleep: 'none', led: 0 };
const txCfg = { ...cfgDefaults };
const rxCfg = { ...cfgDefaults };
const nicks = { '34:85:18:A1:3A:F1': 'Sense-A', '34:85:18:B2:91:0C': 'Dongle-1' };
let rxPkts = 0, lostPkts = 0;
const t0 = Date.now();
const done = { 'p01-baseline-radio-off': true, 'm01-self-noise': true };
const runs = [];
let run = null, flash = null, liveRec = null, pcmSeq = 0;
const log = { COM5: ['boot ok', 'role tx', 'paired 34:85:18:B2:91:0C'], COM7: ['boot ok', 'role rx', 'beacon ch 6'] };

const rnd = (a, b) => a + Math.random() * (b - a);
const r1 = (v) => Math.round(v * 10) / 10;
function rssiNow() { return r1(-40 - (20 - txCfg.txpwr) * 1.1 + rnd(-3, 3)); }

function boards() {
  const up = Date.now() - t0;
  rxPkts += 50; lostPkts += Math.random() < 0.3 ? 1 : 0;
  const txSta = { role: 'tx', fw: '1.0', mac: '34:85:18:A1:3A:F1', link: txCfg.link, cfg: { ...txCfg }, rssi: rssiNow(), peer: 'connected', cpuMhz: txCfg.cpu, heap: 231000 - Math.floor(up / 1000), tempC: r1(41 + rnd(0, 1.5)), upMs: up };
  const rxSta = { role: 'rx', fw: '1.0', mac: '34:85:18:B2:91:0C', link: rxCfg.link, cfg: { ...rxCfg }, rssi: rssiNow(), rxPkts, lostPkts, kbps: r1(txCfg.codec === 'adpcm' ? 64 + rnd(-2, 2) : 256 + rnd(-6, 6)), jitterMs: r1(rnd(1, 4)), rttMs: r1(rnd(6, 11)), peer: 'connected', peerMac: '34:85:18:A1:3A:F1', cpuMhz: 240, heap: 250000, tempC: 39.5, upMs: up, txFw: '1.0' };
  if (NO_BOARDS) return [];
  if (!micPowered()) { rxSta.peer = 'searching'; rxSta.rssi = null; rxSta.kbps = 0; }
  return [
    micVisible() && { port: 'COM5', model: 'S3 Sense', mac: txSta.mac, nick: nicks[txSta.mac] || '', role: 'tx', fw: '1.0', ok: true, sta: txSta, log: log.COM5.slice(-20) },
    { port: 'COM7', model: 'S3', mac: rxSta.mac, nick: nicks[rxSta.mac] || '', role: 'rx', fw: '1.0', ok: true, sta: rxSta, remote: micPowered() ? { ...txSta, relay: 1 } : null, log: log.COM7.slice(-20) },
    { port: 'COM9', model: 'unknown', mac: '', nick: '', role: '', fw: '', ok: false, sta: null, log: [] }
  ].filter(Boolean);
}

function fakeMetrics(t, cfg) {
  const m = {};
  const pw = Number(cfg.txpwr ?? 14);
  for (const k of t.metrics) {
    switch (k) {
      case 'level_dbfs': m[k] = r1(-24 + (Number(cfg.gain ?? 12) - 12) + rnd(-1, 1)); break;
      case 'peak_dbfs': m[k] = r1(Math.min(0, -14 + (Number(cfg.gain ?? 12) - 12) + rnd(-1, 1))); break;
      case 'floor_dbfs': m[k] = r1(-68 + (Number(cfg.gain ?? 12) - 12) + rnd(-2, 2)); break;
      case 'snr_db': m[k] = r1(rnd(38, 48)); break;
      case 'thd_pct': m[k] = Math.round(rnd(0.2, 2.5) * 100) / 100; break;
      case 'fr': m[k] = { 125: r1(rnd(-9, -5)), 250: r1(rnd(-4, -2)), 500: r1(rnd(-1, 0)), 1000: 0, 2000: r1(rnd(0, 2)), 4000: r1(rnd(1, 4)), 6000: r1(rnd(-3, 2)) }; break;
      case 'dc': m[k] = Math.round(rnd(-0.004, 0.004) * 10000) / 10000; break;
      case 'clip': m[k] = Number(cfg.gain) >= 24 ? Math.floor(rnd(0, 400)) : 0; break;
      case 'kbps': m[k] = r1(cfg.codec === 'adpcm' ? 64 : cfg.codec === 'pcm16' ? Number(cfg.rate || 16000) * 16 / 1000 : Number(cfg.rate || 16000) * 8 / 1000); break;
      case 'loss_pct': m[k] = Math.round(Math.max(0, (14 - pw) * 0.15 + rnd(0, 0.4)) * 100) / 100; break;
      case 'dropouts': m[k] = Math.floor(rnd(0, 3)); break;
      case 'dropout_max_ms': m[k] = Math.floor(rnd(0, 180)); break;
      case 'jitter_ms': m[k] = r1(rnd(1, 5)); break;
      case 'rssi_avg': m[k] = r1(-40 - (20 - pw) * 1.1 + rnd(-2, 2)); break;
      case 'rssi_min': m[k] = r1(-46 - (20 - pw) * 1.1 + rnd(-2, 2)); break;
      case 'rtt_ms': m[k] = r1(rnd(6, 14)); break;
      case 'temp_c': m[k] = r1(rnd(40, 46)); break;
      case 'heap': m[k] = Math.floor(rnd(220000, 232000)); break;
      case 'latency_ms': m[k] = r1(40 + Number(cfg.frame_ms ?? 20) * 2 + rnd(0, 10)); break;
      default: m[k] = null;
    }
  }
  return m;
}

// ---- guided run engine (spec 2026-12-07 "Run engine: guided flow") ----
let waiter = null; // { kind, resolve, reject }
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
class Stopped extends Error {}
function preflight(t) {
  const bs = boards(); const rx = bs.find((b) => b.role === 'rx');
  if (!rx) return 'הדונגל לא מחובר. חבר אותו ב-USB ובדוק בלשונית "לוחות וצריבה".';
  if (rx.fw !== '1.0') return 'גרסת התוכנה בדונגל ישנה. צרוב אותו מחדש.';
  const mode = t.mode || 'radio';
  if ((mode === 'usb' || (mode === 'power' && settings.cable === 'cut')) && t.id !== 'x00-cable-check' && !micVisible()) return 'המיקרופון לא נראה ב-USB. הדלק את הספק ובדוק שהכבל מחובר.';
  if (mode === 'radio' && !(t.prep || []).some((c) => c.wait === 'mic_link') && !micPowered()) return 'המיקרופון לא מחובר לדונגל ברדיו.';
  return '';
}
function startRun(testId) {
  const t = byId[testId]; if (!t) return { ok: false, err: 'בדיקה לא ידועה' };
  if (run) return { ok: false, err: 'בדיקה אחרת כבר רצה' };
  const why = preflight(t); if (why) return { ok: false, err: why };
  const now = new Date();
  const runId = now.toISOString().slice(0, 10) + '/' + testId + '-' + now.toTimeString().slice(0, 8).replace(/:/g, '');
  const values = t.sweep ? t.sweep.values : t.manual_sweep ? t.manual_sweep.values : (t.step_s === 0 && !(t.manual || []).length ? [] : [null]);
  const rounds = Math.max(1, t.repeat || 1);
  run = { id: runId, testId, title: t.title, stage: t.stage, started: now.toISOString().slice(0, 19), state: 'running', notes: '', params: t.params, sweep: t.sweep, boards: { tx: { port: 'COM5', nick: nicks['34:85:18:A1:3A:F1'] }, rx: { port: 'COM7', nick: nicks['34:85:18:B2:91:0C'] } }, steps: [], guide: null };
  runs.push(run);
  const R = run;
  const pos = { card: 0, of: 0, step: 0, steps: values.length, round: 1, rounds, value: null };
  const cardsFor = (arr) => (arr || []).filter((c) => !c.cable || c.cable === settings.cable);
  const est = () => cardsFor(t.prep).length + values.length * rounds * (cardsFor(t.each).length + 3 + ((t.manual || []).length ? 1 : 0) + (t.mode === 'power' && settings.cable === 'regular' ? 2 : 0)) + cardsFor(t.finish).length;
  const alive = () => run === R;
  const guideBase = () => ({ step: pos.step, steps: pos.steps, round: pos.round, rounds, value: pos.value });
  async function show(c) {
    if (!alive()) throw new Stopped();
    pos.card++; pos.of = Math.max(pos.of, est(), pos.card);
    const wait = c.wait || 'next';
    const kind = c.kind || (wait === 'next' ? 'next' : wait === 'input' ? 'input' : wait === 'countdown' ? 'countdown' : wait === 'error' ? 'error' : 'auto');
    R.guide = { card: pos.card, of: pos.of, kind, text: c.text || '', wait, fields: c.fields || [], secsLeft: null, ...guideBase(), err: c.err || '' };
    R.phase = kind;
    if (kind === 'countdown') {
      const total = c.secs; const end = Date.now() + total * 1000 * SPEED;
      while (Date.now() < end) { if (!alive()) throw new Stopped(); R.guide.secsLeft = Math.round(((end - Date.now()) / 1000 / SPEED) * 10) / 10; await sleep(100); }
      R.guide.secsLeft = 0; return 'done';
    }
    const checks = { mic_usb_on: micVisible, mic_usb_off: () => !sim.usb, mic_gone: () => !micVisible(), mic_link: micPowered };
    return new Promise((resolve, reject) => {
      const me = { kind, resolve, reject }; waiter = me;
      if (kind === 'auto') {
        const t0 = Date.now();
        const iv = setInterval(() => {
          if (!alive() || waiter !== me) { clearInterval(iv); return; }
          if (checks[wait] && checks[wait]()) { clearInterval(iv); waiter = null; R.guide.met = true; setTimeout(() => resolve('auto'), 900); }
          else if (c.timeout && Date.now() - t0 > c.timeout * 1000) { clearInterval(iv); waiter = null; resolve('timeout'); }
        }, 200);
      }
    });
  }
  async function configStep(cfg) {
    for (;;) {
      if (t.mode === 'power' && settings.cable === 'regular') await show({ text: 'חבר את כבל ה-USB ל-{mic}.', wait: 'mic_usb_on' });
      pos.card++; pos.of = Math.max(pos.of, est(), pos.card);
      R.guide = { card: pos.card, of: pos.of, kind: 'auto', wait: 'config', text: 'שולח הגדרות ל-{mic} ומחכה לאישור…', fields: [], secsLeft: null, ...guideBase(), err: '' };
      R.phase = 'config';
      let ok = false;
      for (let i = 0; i < 16; i++) { if (!alive()) throw new Stopped(); if (t.mode === 'radio' ? micPowered() : micVisible()) { ok = true; break; } await sleep(500); }
      if (ok) {
        Object.assign(txCfg, cfg);
        await sleep(600);
        if ((t.mode === 'power' && settings.cable === 'regular') || (t.needs_usb_unplug && settings.cable === 'cut')) await show({ text: 'נתק את כבל ה-USB מ-{mic}.', wait: 'mic_usb_off' });
        return true;
      }
      const ans = await show({ kind: 'error', wait: 'error', text: 'ההגדרה לא הגיעה ל-{mic}. בדוק שהספק דולק והכבל מחובר.', err: 'ההגדרה לא אושרה על ידי המיקרופון' });
      if (ans === 'skip') return false;
    }
  }
  (async () => {
    try {
      for (const c of cardsFor(t.prep)) {
        const r = await show({ ...c, timeout: c.wait === 'mic_gone' ? 10 : 0 });
        if (r === 'timeout') { // x00: the mic did not disappear
          const ans = await show({ kind: 'error', wait: 'error', text: c.text, err: 'המיקרופון לא נעלם תוך 10 שניות. כנראה שה-5 V לא חתוך בכבל הזה.' });
          if (ans === 'skip') continue;
        }
      }
      for (let rd = 1; rd <= rounds; rd++) {
        pos.round = rd;
        for (let i = 0; i < values.length; i++) {
          pos.step = i + 1; pos.value = values[i];
          const cfg = { ...cfgDefaults, ...t.params }; if (t.sweep) cfg[t.sweep.key] = values[i];
          const okCfg = await configStep(cfg);
          const row = { n: R.steps.length + 1, round: rd, key: t.sweep ? t.sweep.key : null, value: values[i], cfg, metrics: {}, manual: t.manual_sweep ? { [t.manual_sweep.field]: values[i] } : {}, wav: t.record === false ? '' : 'step-' + (R.steps.length + 1) + '.wav', err: '', warn: '' };
          if (!okCfg) { row.err = 'ההגדרה לא אושרה על ידי המיקרופון'; R.steps.push(row); continue; }
          for (const c of cardsFor(t.each)) await show({ ...c, text: String(c.text).replace(/\{value\}/g, values[i] ?? '') });
          if (t.settle_s) await show({ wait: 'countdown', text: 'ממתין שהמדידה תתייצב.', secs: t.settle_s });
          if (t.record === false) await show({ wait: 'countdown', text: (t.manual || []).some((m) => /^(mA|uA)/.test(m)) ? 'קרא עכשיו את מולטימטר A.' : 'מודד…', secs: t.step_s });
          else await show({ wait: 'countdown', text: 'מקליט אודיו דרך {dongle}…', secs: t.step_s });
          row.metrics = fakeMetrics(t, cfg);
          if (t.record === false && rd === 2) row.warn = 'הטמפרטורה עלתה ב-3 °C במהלך המדידה';
          R.steps.push(row);
          const fields = (t.manual || []).filter((m) => m !== 'notes' && m !== 'rating');
          if (fields.length) { const f = await show({ wait: 'input', text: 'רשום את מה שהמכשירים מראים.', fields }); if (f && typeof f === 'object') Object.assign(row.manual, f); }
        }
      }
      pos.step = values.length; pos.value = null;
      for (const c of cardsFor(t.finish)) await show(c);
      if (t.mode === 'power' && settings.cable === 'regular' && values.length) await show({ text: 'חבר בחזרה את כבל ה-USB ל-{mic}.', wait: 'mic_usb_on' });
      Object.assign(txCfg, cfgDefaults);
      R.state = R.steps.length && R.steps.every((x) => x.err) ? 'failed' : 'done'; R.guide = null; if (run === R) run = null;
    } catch (e) { if (!(e instanceof Stopped)) { console.error(e); R.state = 'error'; } R.guide = null; if (run === R) run = null; }
  })();
  return { ok: true, runId };
}
function answer(how, payload) {
  if (!run || !run.guide) return { ok: false, err: 'אין בדיקה שמחכה לתשובה' };
  const g = run.guide; const w = waiter;
  if (!w) return { ok: false, err: 'הכרטיס הזה ממשיך לבד' };
  if (how === 'next' && !(g.kind === 'next' || g.kind === 'input')) return { ok: false, err: 'הכרטיס הזה לא מחכה ל"הבא"' };
  if ((how === 'retry' || how === 'skip') && g.kind !== 'error') return { ok: false, err: 'אין שגיאה לענות עליה' };
  waiter = null; w.resolve(how === 'next' ? (payload || 'next') : how);
  return { ok: true };
}

function seedRuns() {
  for (const id of ['r09-txpwr-current', 'm02-gain-clipping', 'r09-txpwr-current', 'a01-range-espnow']) {
    const t = byId[id];
    const when = new Date(Date.now() - rnd(1, 48) * 3600e3);
    const values = t.sweep ? t.sweep.values : [null];
    const runId = when.toISOString().slice(0, 10) + '/' + id + '-' + when.toTimeString().slice(0, 8).replace(/:/g, '');
    runs.push({ id: runId, testId: id, title: t.title, stage: t.stage, started: when.toISOString().slice(0, 19), state: 'done', notes: Math.random() < 0.5 ? 'אנטנה חיצונית, שולחן עבודה' : '', boards: { tx: { port: 'COM5', nick: Math.random() < 0.5 ? 'Sense-A' : 'Sense-B' }, rx: { port: 'COM7', nick: 'Dongle-1' } },
      steps: values.map((v, i) => { const cfg = { ...cfgDefaults, ...t.params }; if (t.sweep) cfg[t.sweep.key] = v; return { n: i + 1, key: t.sweep ? t.sweep.key : null, value: v, cfg, metrics: fakeMetrics(t, cfg), manual: Object.assign(t.manual.includes('mA_avg') ? { mA_avg: Math.round(70 + Number(cfg.txpwr || 14) * 3 + rnd(-3, 3)) } : {}, i % 2 ? { rating: 3 + (i % 3) } : {}), wav: 'step-' + (i + 1) + '.wav', err: '' }; }) });
  }
}
seedRuns();

function wav(seconds = 1, rate = 16000, f = 1000) {
  const n = seconds * rate; const b = Buffer.alloc(44 + n * 2);
  b.write('RIFF', 0); b.writeUInt32LE(36 + n * 2, 4); b.write('WAVEfmt ', 8); b.writeUInt32LE(16, 16); b.writeUInt16LE(1, 20); b.writeUInt16LE(1, 22);
  b.writeUInt32LE(rate, 24); b.writeUInt32LE(rate * 2, 28); b.writeUInt16LE(2, 32); b.writeUInt16LE(16, 34); b.write('data', 36); b.writeUInt32LE(n * 2, 40);
  for (let i = 0; i < n; i++) b.writeInt16LE(Math.round(8000 * Math.sin(2 * Math.PI * f * i / rate) + rnd(-300, 300)), 44 + i * 2);
  return b;
}
let phase = 0;
function livePcm(since) {
  const rate = 16000, n = 3200; const a = Buffer.alloc(n * 2);
  for (let i = 0; i < n; i++) { phase += 2 * Math.PI * 440 / rate; a.writeInt16LE(Math.round(6000 * Math.sin(phase) * (0.6 + 0.4 * Math.sin(phase / 900)) + rnd(-200, 200)), i * 2); }
  pcmSeq += n;
  const samples = []; for (let i = 0; i < n; i++) samples.push(a.readInt16LE(i * 2));
  return { board: 'COM7', rate, next: pcmSeq, samples };
}

function csv() {
  const rows = [['test', 'stage', 'config', 'metrics', 'fields', 'time', 'board']];
  for (const r of runs) for (const s of r.steps) rows.push([r.testId, r.stage, JSON.stringify(s.cfg), JSON.stringify(s.metrics), JSON.stringify(s.manual), r.started, r.boards && r.boards.tx && r.boards.tx.nick]);
  return '﻿' + rows.map((r) => r.map((c) => '"' + String(c ?? '').replace(/"/g, '""') + '"').join(',')).join('\r\n');
}

function body(req) { return new Promise((res) => { let d = ''; req.on('data', (c) => d += c); req.on('end', () => { try { res(d ? JSON.parse(d) : {}); } catch { res({}); } }); }); }
function send(res, code, data, type = 'application/json; charset=utf-8') {
  res.writeHead(code, { 'Content-Type': type, 'Cache-Control': 'no-store' });
  res.end(typeof data === 'string' || Buffer.isBuffer(data) ? data : JSON.stringify(data));
}

http.createServer(async (req, res) => {
  const u = new URL(req.url, 'http://x'); const p = u.pathname;
  try {
    if (req.method === 'GET' && (p === '/' || p === '/index.html')) return send(res, 200, fs.readFileSync(path.join(root, 'src', 'ui.html')), 'text/html; charset=utf-8');
    if (p === '/api/catalog') return send(res, 200, catalog);
    if (p === '/api/state') return send(res, 200, { version: '0.2.0-mock', fwExpected: '1.0', demo: true, sim: { ...sim }, settings: { ...settings }, units: { heap: 'KB', dc: 'LSB', clip: 'samples', temp_c: 'C' }, boards: boards(), link: txCfg.link, tx: micVisible() ? 'COM5' : null, rx: NO_BOARDS ? null : 'COM7', run: run && { id: run.id, testId: run.testId, title: run.title, state: run.state, step: run.guide ? run.guide.step : 0, steps: run.guide ? run.guide.steps : 0, phase: run.phase || '', secsLeft: run.guide ? run.guide.secsLeft : null, msg: '', guide: run.guide }, flash, live: { board: 'COM7', rate: 16000, levelDb: -24.3, peakDb: -14.8, rec: liveRec } });
    if (p === '/api/settings' && req.method === 'GET') return send(res, 200, { ...settings });
    if (p === '/api/results') return send(res, 200, { runs, done });
    if (p === '/api/wav') return send(res, 200, wav(), 'audio/wav');
    if (p === '/api/export.csv') return send(res, 200, csv(), 'text/csv; charset=utf-8');
    if (p === '/api/live/pcm') return send(res, 200, livePcm(u.searchParams.get('since')));
    if (req.method !== 'POST') return send(res, 404, { error: 'not found' });
    const b = await body(req);
    switch (p) {
      case '/api/cmd': {
        const line = String(b.line || ''); (log[b.port] ||= []).push('> ' + line);
        const m = line.match(/^(tx )?set (\w+) (\S+)$/);
        if (m) { const tgt = m[1] || b.port === 'COM5' ? txCfg : rxCfg; tgt[m[2]] = isFinite(Number(m[3])) ? Number(m[3]) : m[3]; }
        return send(res, 200, { ok: true });
      }
      case '/api/nick': nicks[b.mac] = b.nick; return send(res, 200, { ok: true });
      case '/api/flash': {
        if (flash && !flash.done) return send(res, 200, { ok: false, err: 'צריבה אחרת עדיין רצה' });
        flash = { port: b.port, role: b.role, pct: 0, done: false, ok: false, err: '', log: ['arduino-cli upload -p ' + b.port] };
        const fail = b.port === 'COM9';
        const iv = setInterval(() => { flash.pct += 10; flash.log.push('Writing at 0x' + (flash.pct * 4096).toString(16) + '... (' + flash.pct + ' %)');
          if (fail && flash.pct >= 30) { clearInterval(iv); flash.log.push('A fatal error occurred: Failed to connect to ESP32-S3'); Object.assign(flash, { done: true, ok: false, err: 'הלוח לא נכנס למצב צריבה. החזק BOOT, חבר מחדש ונסה שוב.' }); { const me = flash; setTimeout(() => { if (flash === me) flash = null; }, 8000); }; return; }
          if (flash.pct >= 100) { clearInterval(iv); flash.log.push('Hard resetting via RTS pin...', 'role ' + b.role, 'save'); Object.assign(flash, { done: true, ok: true }); { const me = flash; setTimeout(() => { if (flash === me) flash = null; }, 6000); }; } }, 400);
        return send(res, 200, { ok: true });
      }
      case '/api/run': return send(res, 200, startRun(b.testId));
      case '/api/stop': if (run) { run.state = 'stopped'; run.guide = null; run = null; if (waiter) { const w = waiter; waiter = null; w.reject(new Stopped()); } return send(res, 200, { ok: true }); } return send(res, 200, { ok: false, err: 'אין בדיקה רצה' });
      case '/api/next': return send(res, 200, answer('next', b.fields));
      case '/api/retry': return send(res, 200, answer('retry'));
      case '/api/skip': return send(res, 200, answer('skip'));
      case '/api/settings': if (b.cable !== 'cut' && b.cable !== 'regular') return send(res, 200, { ok: false, err: 'ערך כבל לא חוקי' }); settings.cable = b.cable; return send(res, 200, { ok: true, ...settings });
      case '/api/demo/usb': sim.usb = !!b.on; return send(res, 200, { ok: true, ...sim });
      case '/api/demo/supply': sim.supply = !!b.on; return send(res, 200, { ok: true, ...sim });
      case '/api/step': {
        const r = runs.find((x) => x.id === b.runId);
        if (!r) return send(res, 200, { ok: false, err: 'unknown run' });
        if (b.step === 0) { r.notes = String((b.fields || {}).notes ?? ''); return send(res, 200, { ok: true }); }
        const s = r.steps.find((x) => x.n === b.step); if (!s) return send(res, 200, { ok: false, err: 'bad step' });
        Object.assign(s.manual, b.fields || {}); return send(res, 200, { ok: true });
      }
      case '/api/done': done[b.testId] = !!b.done; return send(res, 200, { ok: true });
      case '/api/live/rec': liveRec = b.on ? { file: 'live-' + Date.now() + '.wav', secs: 0 } : null; return send(res, 200, { ok: true });
      case '/api/live/snapshot': { const id = new Date().toISOString().slice(0, 10) + '/live-' + Date.now(); runs.push({ id, testId: 'live', title: 'live snapshot', stage: null, started: new Date().toISOString().slice(0, 19), state: 'done', notes: b.notes || '', boards: { tx: { port: 'COM5', nick: 'Sense-A' } }, steps: [{ n: 1, key: null, value: null, cfg: { ...txCfg }, metrics: fakeMetrics({ metrics: ['level_dbfs', 'rssi_avg', 'loss_pct'] }, txCfg), manual: {}, wav: 'step-1.wav', err: '' }] }); return send(res, 200, { ok: true, runId: id }); }
    }
    send(res, 404, { error: 'not found' });
  } catch (e) { send(res, 500, { error: String(e) }); }
}).listen(PORT, '127.0.0.1', () => console.log('mock host on http://127.0.0.1:' + PORT));
