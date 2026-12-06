// Mock of the C# host API (spec "Host contract") for testing src/ui.html without hardware.
// Usage: node tests/fixtures/mock-host.mjs [port]   (default 8790)
import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..', '..');
const PORT = Number(process.argv[2] || process.env.PORT || 8790);
const catalog = JSON.parse(fs.readFileSync(path.join(root, 'src', 'tests.json'), 'utf8'));
const byId = Object.fromEntries(catalog.tests.map((t) => [t.id, t]));

const cfgDefaults = { link: 'espnow', rate: 16000, codec: 'pcm16', frame_ms: 20, txpwr: 20, cpu: 240, gain: 12, wifi_ps: 'none', ch: 6, ble_phy: '2m', stream: 1, src: 'mic', radio: 1, sleep: 'none', led: 0 };
const txCfg = { ...cfgDefaults };
const rxCfg = { ...cfgDefaults };
const nicks = { '34:85:18:A1:3A:F1': 'Sense-A', '34:85:18:B2:91:0C': 'Dongle-1' };
let rxPkts = 0, lostPkts = 0;
const t0 = Date.now();
const done = { 'p01-baseline-radio-off': true, 'm01-self-noise': true };
const runs = [];
let run = null, flash = null, liveRec = null, pcmSeq = 0, runStep = 0, runPhase = '';
const log = { COM5: ['boot ok', 'role tx', 'paired 34:85:18:B2:91:0C'], COM7: ['boot ok', 'role rx', 'beacon ch 6'] };

const rnd = (a, b) => a + Math.random() * (b - a);
const r1 = (v) => Math.round(v * 10) / 10;
function rssiNow() { return r1(-40 - (20 - txCfg.txpwr) * 1.1 + rnd(-3, 3)); }

function boards() {
  const up = Date.now() - t0;
  rxPkts += 50; lostPkts += Math.random() < 0.3 ? 1 : 0;
  const txSta = { role: 'tx', fw: '1.0', mac: '34:85:18:A1:3A:F1', link: txCfg.link, cfg: { ...txCfg }, rssi: rssiNow(), peer: 'connected', cpuMhz: txCfg.cpu, heap: 231000 - Math.floor(up / 1000), tempC: r1(41 + rnd(0, 1.5)), upMs: up };
  const rxSta = { role: 'rx', fw: '1.0', mac: '34:85:18:B2:91:0C', link: rxCfg.link, cfg: { ...rxCfg }, rssi: rssiNow(), rxPkts, lostPkts, kbps: r1(txCfg.codec === 'adpcm' ? 64 + rnd(-2, 2) : 256 + rnd(-6, 6)), jitterMs: r1(rnd(1, 4)), rttMs: r1(rnd(6, 11)), peer: 'connected', peerMac: '34:85:18:A1:3A:F1', cpuMhz: 240, heap: 250000, tempC: 39.5, upMs: up, txFw: '1.0' };
  return [
    { port: 'COM5', model: 'S3 Sense', mac: txSta.mac, nick: nicks[txSta.mac] || '', role: 'tx', fw: '1.0', ok: true, sta: txSta, log: log.COM5.slice(-20) },
    { port: 'COM7', model: 'S3', mac: rxSta.mac, nick: nicks[rxSta.mac] || '', role: 'rx', fw: '1.0', ok: true, sta: rxSta, remote: { ...txSta, relay: 1 }, log: log.COM7.slice(-20) },
    { port: 'COM9', model: 'unknown', mac: '', nick: '', role: '', fw: '', ok: false, sta: null, log: [] }
  ];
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

function startRun(testId) {
  const t = byId[testId]; if (!t) return null;
  const now = new Date();
  const runId = now.toISOString().slice(0, 10) + '/' + testId + '-' + now.toTimeString().slice(0, 8).replace(/:/g, '');
  const values = t.sweep ? t.sweep.values : [null];
  run = { id: runId, testId, title: t.title, stage: t.stage, started: now.toISOString().slice(0, 19), state: 'running', notes: '', params: t.params, sweep: t.sweep, boards: { tx: { port: 'COM5', nick: nicks['34:85:18:A1:3A:F1'] }, rx: { port: 'COM7', nick: nicks['34:85:18:B2:91:0C'] } }, steps: [] };
  runPhase = 'start'; runStep = 0;
  let i = 0;
  const tick = () => {
    if (!run || run.id !== runId) return;
    if (i >= values.length) { run.state = 'done'; run = null; return; }
    runStep = i + 1; runPhase = 'settle';
    setTimeout(() => {
      if (!run || run.id !== runId) return;
      runPhase = 'record';
      setTimeout(() => {
        if (!run || run.id !== runId) return;
        const cfg = { ...txCfg, ...t.params };
        if (t.sweep) cfg[t.sweep.key] = values[i];
        run.steps.push({ n: i + 1, key: t.sweep ? t.sweep.key : null, value: values[i], cfg, metrics: fakeMetrics(t, cfg), manual: {}, wav: 'step-' + (i + 1) + '.wav', err: '' });
        i++; tick();
      }, 1200);
    }, 500);
  };
  runs.push(run);
  tick();
  return { ok: true, runId };
}

function seedRuns() {
  for (const id of ['r09-txpwr-current', 'm02-gain-clipping', 'r09-txpwr-current', 'a01-range-espnow']) {
    const t = byId[id];
    const when = new Date(Date.now() - rnd(1, 48) * 3600e3);
    const values = t.sweep ? t.sweep.values : [null];
    const runId = when.toISOString().slice(0, 10) + '/' + id + '-' + when.toTimeString().slice(0, 8).replace(/:/g, '');
    runs.push({ id: runId, testId: id, title: t.title, stage: t.stage, started: when.toISOString().slice(0, 19), state: 'done', notes: '', boards: { tx: { port: 'COM5', nick: Math.random() < 0.5 ? 'Sense-A' : 'Sense-B' }, rx: { port: 'COM7', nick: 'Dongle-1' } },
      steps: values.map((v, i) => { const cfg = { ...cfgDefaults, ...t.params }; if (t.sweep) cfg[t.sweep.key] = v; return { n: i + 1, key: t.sweep ? t.sweep.key : null, value: v, cfg, metrics: fakeMetrics(t, cfg), manual: t.manual.includes('mA_avg') ? { mA_avg: Math.round(70 + Number(cfg.txpwr || 14) * 3 + rnd(-3, 3)) } : {}, wav: 'step-' + (i + 1) + '.wav', err: '' }; }) });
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
    if (p === '/api/state') return send(res, 200, { version: '0.1.0-mock', fwExpected: '1.0', demo: true, boards: boards(), link: txCfg.link, tx: 'COM5', rx: 'COM7', run: run && { id: run.id, testId: run.testId, title: run.title, state: run.state, step: runStep, steps: run.sweep ? run.sweep.values.length : 1, phase: runPhase, secsLeft: 1.2, msg: '' }, flash, live: { board: 'COM7', rate: 16000, levelDb: -24.3, peakDb: -14.8, rec: liveRec } });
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
        flash = { port: b.port, role: b.role, pct: 0, done: false, ok: false, err: '', log: ['arduino-cli upload -p ' + b.port] };
        const iv = setInterval(() => { flash.pct += 10; flash.log.push('Writing at 0x' + (flash.pct * 4096).toString(16) + '... (' + flash.pct + ' %)'); if (flash.pct >= 100) { clearInterval(iv); flash.log.push('Hard resetting via RTS pin...', 'role ' + b.role, 'save'); setTimeout(() => flash = null, 4000); } }, 400);
        return send(res, 200, { ok: true });
      }
      case '/api/run': { if (run) return send(res, 409, { error: 'busy' }); const r = startRun(b.testId); return r ? send(res, 200, r) : send(res, 404, { error: 'no test' }); }
      case '/api/stop': if (run) { run.state = 'stopped'; run = null; } return send(res, 200, { ok: true });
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
