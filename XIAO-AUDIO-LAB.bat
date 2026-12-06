<# : XIAO AUDIO LAB - one file: installs tools, builds the firmware, opens the lab in the browser.
@echo off
setlocal
set "XAL_SELF=%~f0"
if not "%~1"=="" set "XAL_MODE=%~1"
if /i "%~2"=="nobrowser" set "XAL_NOBROWSER=1"
if not defined XAL_MODE set "XAL_MODE=menu"
powershell -NoProfile -ExecutionPolicy Bypass -Command "iex ([IO.File]::ReadAllText($env:XAL_SELF))"
echo.
if not defined XAL_NOBROWSER pause
exit /b
#>

# ============================================================================
#  XIAO AUDIO LAB  -  Seeed XIAO ESP32-S3 (Sense) as a tiny audio transmitter
#   1. Downloads arduino-cli + the ESP32 core (first run only; reuses XIAO-CAM's copy if present)
#   2. Builds the ONE firmware (both roles: transmitter / USB dongle)
#   3. Opens the lab in the browser: flash boards, run tests, live view, results + CSV
#  Modes (first argument or XAL_MODE): menu | build | open | demo        XAL_NOBROWSER=1: no browser
#  XAL_PORT = web port (default 8790)   XAL_RESULTS = results folder (default: next to this file)
# ============================================================================

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$LabVersion      = '0.1.0'      # bump on every release
$FirmwareVersion = '0.1'        # bump when the firmware changes (the lab then shows a flash banner)
$LabPort = 8790
if ($env:XAL_PORT) { $LabPort = [int]$env:XAL_PORT }

$Root      = Split-Path -Parent $env:XAL_SELF
$Data      = Join-Path $env:LOCALAPPDATA 'XiaoAudioLab'
$SketchDir = Join-Path $Data 'xal'
$BuildDir  = Join-Path $Data 'build'
$Fqbn      = 'esp32:esp32:XIAO_ESP32S3:PSRAM=opi,USBMode=hwcdc,CDCOnBoot=default'
$Results   = if ($env:XAL_RESULTS) { $env:XAL_RESULTS } else { Join-Path $Root 'results' }

# arduino-cli + ESP32 core: reuse XIAO-CAM's install if it is there (no second 1 GB download)
$CamData = Join-Path $env:LOCALAPPDATA 'XiaoCam'
if (-not (Test-Path (Join-Path $Data 'arduino-cli\arduino-cli.exe')) -and (Test-Path (Join-Path $CamData 'arduino-cli\arduino-cli.exe')) -and (Test-Path (Join-Path $CamData 'arduino15'))) { $ToolData = $CamData } else { $ToolData = $Data }
$CliDir = Join-Path $ToolData 'arduino-cli'
$Cli    = Join-Path $CliDir 'arduino-cli.exe'
$env:ARDUINO_DIRECTORIES_DATA      = Join-Path $ToolData 'arduino15'
$env:ARDUINO_DIRECTORIES_DOWNLOADS = Join-Path $ToolData 'staging'
$env:ARDUINO_DIRECTORIES_USER      = Join-Path $ToolData 'user'
$env:ARDUINO_BOARD_MANAGER_ADDITIONAL_URLS = 'https://espressif.github.io/arduino-esp32/package_esp32_index.json'

function Say($m)  { Write-Host ""; Write-Host ">> $m" -ForegroundColor Cyan }
function Ok($m)   { Write-Host "   $m" -ForegroundColor Green }
function Warn($m) { Write-Host "   $m" -ForegroundColor Yellow }
function Run-Arduino { & $Cli @args; if ($LASTEXITCODE -ne 0) { throw "arduino-cli $($args -join ' ') failed (exit $LASTEXITCODE)" } }
function From-B64($s) { [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(($s -replace '\s', ''))) }

# ----------------------------------------------------------------------------
#  Firmware (Arduino sketch, both roles)
# ----------------------------------------------------------------------------
$Sketch = @'
// XIAO AUDIO LAB firmware - Seeed XIAO ESP32-S3 (Sense = PDM mic for TX). One binary, both roles.
// USB packets board->PC: 4-byte magic + u32 LE length + payload
//   XAUD audio (16-byte header + payload)  XSTA status JSON 1 Hz  XMSG text log  XPNG ping reply
// Commands PC->board (text lines): get | set <key> <value> | apply | save | defaults | role tx|rx |
//   ping <pcMs> | reboot | (RX only) tx <line> = relay to the transmitter over the radio
#include <WiFi.h>
#include <Preferences.h>
#include <ESP_I2S.h>
#include "esp_wifi.h"
#include "esp_now.h"
#include "esp_sleep.h"
#include "esp_mac.h"
#include "lwip/sockets.h"
#include <BLEDevice.h>

#define FW_VERSION "@@FWVER@@"
#define LED_PIN 21
#define MAX_SAMPLES 2646            // 44100 Hz * 60 ms
#define RPKT_MAX 512                // largest radio packet we queue
#define AHDR 17                     // radio audio chunk header

enum { L_USB, L_UDP, L_TCP, L_ESPNOW, L_BLE };
enum { C_PCM16, C_PCM8, C_ULAW, C_ADPCM };
enum { S_MIC, S_TONE, S_SILENCE };
enum { R_TX, R_RX };
static const char* LINKS[] = {"usb", "udp", "tcp", "espnow", "ble"};
static const char* CODECS[] = {"pcm16", "pcm8", "ulaw", "adpcm"};
static const char* PSS[] = {"none", "min", "max"};
static const char* SRCS[] = {"mic", "tone", "silence"};
static const char* PHYS[] = {"1m", "2m"};

struct Cfg {
  uint8_t ver;
  uint8_t link, codec, wifiPs, blePhy, src, stream, radio, led;
  uint16_t rate, frameMs, cpu;
  int8_t txpwr, gain, ch;
  char sleep[16];                   // none | light:<s> | deep:<s>  (one-shot, never saved)
};
struct RPkt { uint16_t len; int8_t rssi; uint8_t mac[6]; uint8_t d[RPKT_MAX]; };
struct CmdLine { uint8_t radio; char s[200]; };

static Preferences prefs;
static I2SClass i2s;
static Cfg cfg, act, prevCfg;       // cfg = edited, act = applied, prevCfg = before last radio change
static uint8_t role = R_TX;
static char macStr[18], ssid[16];
static uint8_t myMac[6];
static SemaphoreHandle_t usbLock, cfgLock, sendLock;
static QueueHandle_t rxQ, cmdQ;

// ---------- stats ----------
static volatile uint32_t txBytes = 0, clipCount = 0, sendFails = 0;
static volatile uint32_t rxPkts = 0, lostPkts = 0, rxBytes = 0;
static volatile int8_t lastRssi = 0;
static float kbps = 0, jitterMs = 0, rttMs = -1;
static double jSum = 0, jSq = 0; static uint32_t jN = 0, lastArrive = 0;
static volatile uint32_t lastContact = 0;   // last radio packet from the peer (ms)
static uint8_t peerMac[6]; static bool peerKnown = false;
static char txFw[24] = "";
RTC_DATA_ATTR static Cfg rtcCfg;                  // survives deep sleep: resume the live (maybe unsaved) config
RTC_DATA_ATTR static uint32_t rtcMagic = 0;

// ---------- config ----------
static void cfgDefaults(Cfg& c) {
  memset(&c, 0, sizeof c);
  c.ver = 3; c.link = L_ESPNOW; c.rate = 16000; c.codec = C_PCM16; c.frameMs = 20; c.txpwr = 20;
  c.cpu = 240; c.gain = 12; c.wifiPs = 0; c.ch = 6; c.blePhy = 1; c.stream = 1; c.src = S_MIC;
  c.radio = 1; c.led = 0; strcpy(c.sleep, "none");
}

static int findName(const char* const* t, int n, const char* v) {
  for (int i = 0; i < n; i++) if (!strcmp(t[i], v)) return i;
  return -1;
}
#define NAMES(t) t, (int)(sizeof(t) / sizeof(t[0]))

static bool cfgSet(Cfg& c, const char* k, const char* v) {
  int n = atoi(v), i;
  if (!strcmp(k, "link")) { if ((i = findName(NAMES(LINKS), v)) < 0) return false; c.link = i; }
  else if (!strcmp(k, "rate")) { if (n != 8000 && n != 16000 && n != 22050 && n != 32000 && n != 44100) return false; c.rate = n; }
  else if (!strcmp(k, "codec")) { if ((i = findName(NAMES(CODECS), v)) < 0) return false; c.codec = i; }
  else if (!strcmp(k, "frame_ms")) { if (n != 10 && n != 20 && n != 40 && n != 60) return false; c.frameMs = n; }
  else if (!strcmp(k, "txpwr")) { if (n < 2 || n > 20) return false; c.txpwr = n; }
  else if (!strcmp(k, "cpu")) { if (n != 80 && n != 160 && n != 240) return false; c.cpu = n; }
  else if (!strcmp(k, "gain")) { if (n < 0 || n > 30) return false; c.gain = n; }
  else if (!strcmp(k, "wifi_ps")) { if ((i = findName(NAMES(PSS), v)) < 0) return false; c.wifiPs = i; }
  else if (!strcmp(k, "ch")) { if (n < 1 || n > 13) return false; c.ch = n; }
  else if (!strcmp(k, "ble_phy")) { if ((i = findName(NAMES(PHYS), v)) < 0) return false; c.blePhy = i; }
  else if (!strcmp(k, "stream")) c.stream = n ? 1 : 0;
  else if (!strcmp(k, "src")) { if ((i = findName(NAMES(SRCS), v)) < 0) return false; c.src = i; }
  else if (!strcmp(k, "radio")) c.radio = n ? 1 : 0;
  else if (!strcmp(k, "led")) c.led = n ? 1 : 0;
  else if (!strcmp(k, "sleep")) {
    if (strcmp(v, "none") && !((!strncmp(v, "light:", 6) || !strncmp(v, "deep:", 5)) && atoi(strchr(v, ':') + 1) > 0)) return false;
    strlcpy(c.sleep, v, sizeof c.sleep);
  } else return false;
  return true;
}

static void cfgJson(String& j, const Cfg& c) {
  char b[300];
  snprintf(b, sizeof b, "{\"link\":\"%s\",\"rate\":%u,\"codec\":\"%s\",\"frame_ms\":%u,\"txpwr\":%d,\"cpu\":%u,"
           "\"gain\":%d,\"wifi_ps\":\"%s\",\"ch\":%d,\"ble_phy\":\"%s\",\"stream\":%u,\"src\":\"%s\",\"radio\":%u,"
           "\"sleep\":\"%s\",\"led\":%u}",
           LINKS[c.link], c.rate, CODECS[c.codec], c.frameMs, c.txpwr, c.cpu, c.gain, PSS[c.wifiPs], c.ch,
           PHYS[c.blePhy], c.stream, SRCS[c.src], c.radio, c.sleep, c.led);
  j += b;
}

static void saveCfg() {
  Cfg s = cfg; strcpy(s.sleep, "none");     // never boot straight into a sleep test
  prefs.begin("xal", false); prefs.putBytes("cfg", &s, sizeof s); prefs.putUChar("role", role); prefs.end();
}

static void loadCfg() {
  cfgDefaults(cfg);
  prefs.begin("xal", true);
  Cfg s;
  if (prefs.getBytesLength("cfg") == sizeof s && prefs.getBytes("cfg", &s, sizeof s) == sizeof s && s.ver == cfg.ver) cfg = s;
  role = prefs.getUChar("role", R_TX) ? R_RX : R_TX;
  prefs.end();
  strcpy(cfg.sleep, "none");
}

// ---------- USB-C framing ----------
static void usbPacket(const char* magic, const uint8_t* a, size_t na, const uint8_t* b = nullptr, size_t nb = 0) {
  if (!Serial) return;                      // no host: never block the audio path
  uint32_t n = na + nb;
  uint8_t h[8]; memcpy(h, magic, 4);
  h[4] = n; h[5] = n >> 8; h[6] = n >> 16; h[7] = n >> 24;
  xSemaphoreTake(usbLock, portMAX_DELAY);
  Serial.write(h, 8); if (na) Serial.write(a, na); if (nb) Serial.write(b, nb);
  xSemaphoreGive(usbLock);
}
static void radioMsg(const char* s);
static void logMsg(const char* fmt, ...) {
  char b[200]; va_list ap; va_start(ap, fmt); int n = vsnprintf(b, sizeof b, fmt, ap); va_end(ap);
  if (n < 0) return; if (n >= (int)sizeof b) n = sizeof b - 1;
  usbPacket("XMSG", (const uint8_t*)b, n);
  radioMsg(b);
}

// ---------- codecs ----------
static uint8_t ulawEnc(int16_t s) {
  const int BIAS = 0x84, CLIP = 32635;
  int sign = (s >> 8) & 0x80, v = s;
  if (sign) v = -v;
  if (v > CLIP) v = CLIP;
  v += BIAS;
  int exp = 7;
  for (int m = 0x4000; (v & m) == 0 && exp > 0; m >>= 1) exp--;
  int man = (v >> (exp + 3)) & 0x0F;
  return ~(sign | (exp << 4) | man);
}

static const int16_t imaStep[89] = {7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31, 34, 37, 41, 45, 50, 55, 60, 66,
  73, 80, 88, 97, 107, 118, 130, 143, 157, 173, 190, 209, 230, 253, 279, 307, 337, 371, 408, 449, 494, 544, 598, 658, 724, 796,
  876, 963, 1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066, 2272, 2499, 2749, 3024, 3327, 3660, 4026, 4428, 4871, 5358, 5894,
  6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899, 15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767};
static const int8_t imaIdx[16] = {-1, -1, -1, -1, 2, 4, 6, 8, -1, -1, -1, -1, 2, 4, 6, 8};
static int adpcmIndex = 0;

// one IMA block per frame: header = first sample (i16 LE), step index (u8), 0; then samples 1..n-1,
// low nibble first. flags bit0 = last high nibble is padding (n-1 odd).
static size_t adpcmEnc(const int16_t* s, int n, uint8_t* o, uint8_t& flags) {
  int pred = s[0], idx = adpcmIndex;
  o[0] = pred & 0xFF; o[1] = (pred >> 8) & 0xFF; o[2] = idx; o[3] = 0;
  size_t w = 4; uint8_t cur = 0; bool hi = false;
  for (int i = 1; i < n; i++) {
    int step = imaStep[idx], diff = s[i] - pred, nib = 0;
    if (diff < 0) { nib = 8; diff = -diff; }
    int dq = step >> 3;
    if (diff >= step) { nib |= 4; diff -= step; dq += step; }
    if (diff >= step >> 1) { nib |= 2; diff -= step >> 1; dq += step >> 1; }
    if (diff >= step >> 2) { nib |= 1; dq += step >> 2; }
    pred += (nib & 8) ? -dq : dq;
    pred = constrain(pred, -32768, 32767);
    idx = constrain(idx + imaIdx[nib], 0, 88);
    if (!hi) { cur = nib; hi = true; } else { o[w++] = cur | (nib << 4); hi = false; }
  }
  if (hi) { o[w++] = cur; flags |= 1; }
  adpcmIndex = idx;
  return w;
}

static size_t encode(uint8_t codec, const int16_t* s, int n, uint8_t* o, uint8_t& flags) {
  switch (codec) {
    case C_PCM8: for (int i = 0; i < n; i++) o[i] = (uint8_t)(int8_t)(s[i] >> 8); return n;
    case C_ULAW: for (int i = 0; i < n; i++) o[i] = ulawEnc(s[i]); return n;
    case C_ADPCM: return adpcmEnc(s, n, o, flags);
    default: memcpy(o, s, n * 2); return n * 2;
  }
}

// ---------- radio (filled in by the link sections below) ----------
static bool radioUp = false;
static void radioSendAudio(const uint8_t* hdr12, const uint8_t* p, size_t n);
static void radioText(char kind, const char* s, size_t n);
static void radioMsg(const char* s) { if (role == R_TX && radioUp) radioText('M', s, strlen(s)); }

// ---------- audio task (TX): mic / tone / silence -> gain -> codec -> link ----------
static int16_t pcm[MAX_SAMPLES];
static uint8_t enc[MAX_SAMPLES * 2 + 16];
static volatile bool micRunning = false, holdAudio = false, audioParked = false;
static uint32_t micRate = 0, seq = 0;

static void micStop() { if (micRunning) { i2s.end(); micRunning = false; micRate = 0; } }
static bool micStart(uint32_t rate) {
  if (micRunning && micRate == rate) return true;
  micStop();
  i2s.setPinsPdmRx(42, 41);
  if (!i2s.begin(I2S_MODE_PDM_RX, rate, I2S_DATA_BIT_WIDTH_16BIT, I2S_SLOT_MODE_MONO)) return false;
  micRunning = true; micRate = rate;
  return true;
}

static void audioTask(void*) {
  float phase = 0; TickType_t wake = xTaskGetTickCount();
  bool micFailLogged = false;
  for (;;) {
    xSemaphoreTake(cfgLock, portMAX_DELAY); Cfg c = act; xSemaphoreGive(cfgLock);
    bool wantRadio = c.link != L_USB;
    if (holdAudio || role != R_TX || !c.stream || (wantRadio && (!radioUp || !c.radio))) {
      micStop(); audioParked = holdAudio; vTaskDelay(pdMS_TO_TICKS(20)); wake = xTaskGetTickCount(); continue;
    }
    int n = c.rate * c.frameMs / 1000;
    uint32_t t0 = millis();
    if (c.src == S_MIC) {
      if (!micStart(c.rate)) {
        if (!micFailLogged) { logMsg("mic start failed (rate %u)", c.rate); micFailLogged = true; }
        vTaskDelay(pdMS_TO_TICKS(200)); continue;
      }
      micFailLogged = false;
      size_t got = 0, want = n * 2;
      while (got < want) {
        size_t r = i2s.readBytes((char*)pcm + got, want - got);
        if (!r) break;
        got += r;
      }
      if (got < want) continue;
      float g = powf(10.0f, c.gain / 20.0f);
      uint32_t clips = 0;
      for (int i = 0; i < n; i++) {
        int32_t v = (int32_t)lrintf(pcm[i] * g);
        if (v > 32767) { v = 32767; clips++; } else if (v < -32768) { v = -32768; clips++; }
        pcm[i] = v;
      }
      clipCount += clips;
    } else {
      micStop();
      if (xTaskGetTickCount() - wake > pdMS_TO_TICKS(3 * c.frameMs)) wake = xTaskGetTickCount();   // no catch-up burst
      vTaskDelayUntil(&wake, pdMS_TO_TICKS(c.frameMs));      // keep real-time pace without the mic
      if (c.src == S_TONE) {                                  // 1 kHz -12 dBFS, gain not applied (known level)
        float inc = 2 * PI * 1000.0f / c.rate;
        for (int i = 0; i < n; i++) { pcm[i] = (int16_t)(8231.0f * sinf(phase)); phase += inc; if (phase > 2 * PI) phase -= 2 * PI; }
      } else memset(pcm, 0, n * 2);
    }
    uint8_t flags = 0;
    size_t nb = encode(c.codec, pcm, n, enc, flags);
    // XAUD header: u32 seq, u32 txMs, u16 rate, u8 codec, u8 flags, i8 rssi, u8 lqi, u16 nBytes
    uint8_t h[16];
    uint32_t s = seq++;
    memcpy(h, &s, 4); memcpy(h + 4, &t0, 4); memcpy(h + 8, &c.rate, 2); h[10] = c.codec; h[11] = flags;
    h[12] = 0; h[13] = 0; uint16_t nb16 = nb; memcpy(h + 14, &nb16, 2);
    if (c.link == L_USB) usbPacket("XAUD", h, 16, enc, nb);
    else radioSendAudio(h, enc, nb);
    txBytes += nb;
  }
}

// ---------- status ----------
static String statusJson(bool relay) {
  xSemaphoreTake(cfgLock, portMAX_DELAY); Cfg c = cfg, a = act; xSemaphoreGive(cfgLock);
  String j; j.reserve(700);
  char b[420];
  const char* peer = "none";
  bool connected = peerKnown && millis() - lastContact < 3000;
  if (a.link != L_USB && a.radio) peer = connected ? "connected" : "searching";
  char pm[18] = "";
  if (peerKnown) snprintf(pm, sizeof pm, "%02X:%02X:%02X:%02X:%02X:%02X", peerMac[0], peerMac[1], peerMac[2], peerMac[3], peerMac[4], peerMac[5]);
  snprintf(b, sizeof b, "{\"role\":\"%s\",\"fw\":\"%s\",\"mac\":\"%s\",\"link\":\"%s\",\"cfg\":",
           role == R_TX ? "tx" : "rx", FW_VERSION, macStr, LINKS[a.link]);
  j += b;
  cfgJson(j, c);
  snprintf(b, sizeof b, ",\"rssi\":%d,\"rxPkts\":%lu,\"lostPkts\":%lu,\"kbps\":%.1f,\"jitterMs\":%.2f,\"rttMs\":%.1f,"
           "\"peer\":\"%s\",\"peerMac\":\"%s\",\"cpuMhz\":%lu,\"heap\":%lu,\"tempC\":%.1f,\"upMs\":%lu,\"txFw\":\"%s\","
           "\"clips\":%lu,\"sendFails\":%lu,\"applied\":%d%s}",
           lastRssi, (unsigned long)rxPkts, (unsigned long)lostPkts, kbps, jitterMs, rttMs, peer, pm,
           (unsigned long)getCpuFrequencyMhz(), (unsigned long)ESP.getFreeHeap(), temperatureRead(), (unsigned long)millis(),
           role == R_TX ? FW_VERSION : txFw, (unsigned long)clipCount, (unsigned long)sendFails,
           memcmp(&c, &a, sizeof c) == 0 ? 1 : 0, relay ? ",\"relay\":1" : "");
  j += b;
  return j;
}
static void sendStatus() {
  String j = statusJson(false);
  usbPacket("XSTA", (const uint8_t*)j.c_str(), j.length());
  if (role == R_TX && radioUp) { String r = statusJson(true); radioText('S', r.c_str(), r.length()); }
}

// ---------- apply ----------
static void linkStop();
static void linkStart();
static void applyNow(bool fromRadio);

static void applyHw(const Cfg& old) {
  if (act.cpu != getCpuFrequencyMhz()) setCpuFrequencyMhz(act.cpu);
  digitalWrite(LED_PIN, act.led ? LOW : HIGH);    // XIAO user LED is active low
  bool radioChange = old.link != act.link || old.ch != act.ch || old.radio != act.radio ||
                     old.blePhy != act.blePhy || old.txpwr != act.txpwr || old.wifiPs != act.wifiPs;
  if (radioChange || !radioUp) { linkStop(); linkStart(); }
}

static void doSleep(const char* s) {
  int sec = atoi(strchr(s, ':') + 1);
  bool deep = s[0] == 'd';
  logMsg("%s sleep %d s", deep ? "deep" : "light", sec);
  Serial.flush(); delay(50);
  esp_sleep_enable_timer_wakeup((uint64_t)sec * 1000000ULL);
  if (deep) { rtcCfg = act; rtcMagic = 0xA0D10; esp_deep_sleep_start(); }               // wakes as a fresh boot with the saved config
  holdAudio = true;
  for (int i = 0; i < 50 && !audioParked; i++) delay(5);   // I2S belongs to the audio task
  linkStop();
  esp_light_sleep_start();
  linkStart();
  holdAudio = false; audioParked = false;
  logMsg("woke from light sleep");
}

// ---------- commands ----------
static bool revertArmed = false, rxFollow = false;
static uint32_t armedAt = 0, pendingApplyAt = 0;
static void radioCtl(const char* line) { radioText('C', line, strlen(line)); }

static void runCmd(char* l, bool fromRadio) {
  char* arg = strchr(l, ' ');
  if (arg) *arg++ = 0;
  if (!strcmp(l, "tx") && arg) {
    if (role != R_RX) logMsg("tx relay: only on the RX dongle");
    else if (!radioUp) logMsg("tx relay: radio is off");
    else radioCtl(arg);
    return;
  }
  if (!strcmp(l, "get")) { sendStatus(); return; }
  if (!strcmp(l, "set") && arg) {
    char* val = strchr(arg, ' ');
    bool ok = false;
    if (val) {
      *val++ = 0;
      xSemaphoreTake(cfgLock, portMAX_DELAY); ok = cfgSet(cfg, arg, val); xSemaphoreGive(cfgLock);
    }
    if (!ok) logMsg("set %s: bad value", arg);
    return;
  }
  if (!strcmp(l, "apply")) { applyNow(fromRadio); return; }
  if (!strcmp(l, "save")) { saveCfg(); logMsg("saved"); return; }
  if (!strcmp(l, "defaults")) {
    xSemaphoreTake(cfgLock, portMAX_DELAY); cfgDefaults(cfg); xSemaphoreGive(cfgLock);
    saveCfg(); applyNow(fromRadio); logMsg("defaults restored"); return;
  }
  if (!strcmp(l, "role") && arg) {
    uint8_t r = !strcmp(arg, "rx") ? R_RX : !strcmp(arg, "tx") ? R_TX : 0xFF;
    if (r == 0xFF) { logMsg("role: tx|rx"); return; }
    if (r != role) {
      linkStop(); role = r; peerKnown = false; txFw[0] = 0; rxPkts = lostPkts = 0; rttMs = -1;
      prefs.begin("xal", false); prefs.putUChar("role", role); prefs.end();
      linkStart();
    }
    logMsg("role %s", role == R_TX ? "tx" : "rx"); sendStatus(); return;
  }
  if (!strcmp(l, "ping")) {
    char r[48]; int n = snprintf(r, sizeof r, "%s %lu", arg ? arg : "0", (unsigned long)millis());
    if (fromRadio) radioText('P', r, n); else usbPacket("XPNG", (const uint8_t*)r, n);
    return;
  }
  if (!strcmp(l, "reboot")) { logMsg("reboot"); delay(100); ESP.restart(); }
  logMsg("unknown command: %s", l);
}

static bool radioKeysDiffer(const Cfg& a, const Cfg& b) {
  return a.link != b.link || a.ch != b.ch || a.blePhy != b.blePhy || a.radio != b.radio;
}

static void applyReal(bool fromRadio) {
  xSemaphoreTake(cfgLock, portMAX_DELAY);
  Cfg old = act;
  act = cfg;
  char sl[16]; strcpy(sl, act.sleep);
  strcpy(cfg.sleep, "none"); strcpy(act.sleep, "none");   // sleep is one-shot
  xSemaphoreGive(cfgLock);
  applyHw(old);
  if (strcmp(sl, "none")) doSleep(sl);
  if (fromRadio && role == R_TX) { prevCfg = old; revertArmed = true; armedAt = millis(); }
}

static void applyNow(bool fromRadio) {
  // Coordinated switch: the dongle tells the TX first, then follows ~0.5 s later.
  if (role == R_RX && radioUp && peerKnown && millis() - lastContact < 3000) {
    xSemaphoreTake(cfgLock, portMAX_DELAY); Cfg c = cfg, a = act; xSemaphoreGive(cfgLock);
    if (radioKeysDiffer(c, a) && c.radio) {
      char b[48];
      snprintf(b, sizeof b, "set link %s", LINKS[c.link]); radioCtl(b);
      snprintf(b, sizeof b, "set ch %d", c.ch); radioCtl(b);
      snprintf(b, sizeof b, "set ble_phy %s", PHYS[c.blePhy]); radioCtl(b);
      radioCtl("apply");
      prevCfg = a; rxFollow = true;
      pendingApplyAt = millis() + 500; if (!pendingApplyAt) pendingApplyAt = 1;
      logMsg("link change sent to TX, switching in 0.5 s");
      return;
    }
  }
  applyReal(fromRadio);
}

// ---------- radio wire format ----------
// 'A' audio chunk: [A][12 bytes of XAUD header: seq txMs rate codec flags][u16 total][u16 offset][data]
// 'C' cmd (RX->TX), 'S' status, 'M' log, 'P' ping reply (TX->RX): [kind][msgId][part][parts][text]
// 'Q' heartbeat RX->TX [Q][u32 rxMs], 'R' echo TX->RX, 'B' ESP-NOW beacon from RX
static int linkMtu();
static bool radioRaw(const uint8_t* p, size_t n, bool audio);

static void radioSendAudio(const uint8_t* h, const uint8_t* p, size_t n) {
  static uint8_t b[RPKT_MAX];
  int chunk = linkMtu() - AHDR;
  if (chunk <= 0) { sendFails++; return; }
  b[0] = 'A'; memcpy(b + 1, h, 12);
  uint16_t tot = n; memcpy(b + 13, &tot, 2);
  for (size_t off = 0; off < n || (n == 0 && off == 0); off += chunk) {
    size_t m = n - off < (size_t)chunk ? n - off : chunk;
    uint16_t o = off; memcpy(b + 15, &o, 2);
    memcpy(b + AHDR, p + off, m);
    if (!radioRaw(b, AHDR + m, true)) { sendFails++; return; }   // rest of the frame is useless
    if (n == 0) break;
  }
}

static void radioText(char kind, const char* s, size_t n) {
  static uint8_t id = 0;
  uint8_t b[RPKT_MAX];
  int chunk = linkMtu() - 4;
  if (chunk <= 0) return;
  int parts = n ? (n + chunk - 1) / chunk : 1;
  if (parts > 255) return;
  xSemaphoreTake(cfgLock, portMAX_DELAY); uint8_t myId = ++id; xSemaphoreGive(cfgLock);
  for (int i = 0; i < parts; i++) {
    size_t off = i * chunk, m = n - off < (size_t)chunk ? n - off : chunk;
    b[0] = kind; b[1] = myId; b[2] = i; b[3] = parts;
    memcpy(b + 4, s + off, m);
    if (!radioRaw(b, 4 + m, false)) return;
  }
}

// text reassembly, one slot per kind (parts arrive in order on all our links)
struct TextSlot { uint8_t id, next, parts; uint16_t len; char buf[1024]; };
static TextSlot slots[4];
static int slotOf(char k) { return k == 'C' ? 0 : k == 'S' ? 1 : k == 'M' ? 2 : 3; }
static bool textIn(const uint8_t* d, size_t n, char** out, size_t* outLen) {
  if (n < 4) return false;
  TextSlot& t = slots[slotOf(d[0])];
  if (d[2] == 0) { t.id = d[1]; t.next = 0; t.parts = d[3]; t.len = 0; }
  if (d[1] != t.id || d[2] != t.next || t.len + (n - 4) >= sizeof t.buf) { t.next = 0xFF; return false; }
  memcpy(t.buf + t.len, d + 4, n - 4); t.len += n - 4; t.next++;
  if (t.next < t.parts) return false;
  t.buf[t.len] = 0; *out = t.buf; *outLen = t.len; t.next = 0xFF;
  return true;
}

// audio reassembly (RX)
static uint8_t aFrame[MAX_SAMPLES * 2 + 16];
static uint32_t aSeq = 0, aGot = 0, lastSeq = 0; static bool aActive = false, haveSeq = false;
static uint16_t aTot = 0;
static uint8_t aHdr[12];

static void audioChunkIn(const uint8_t* d, size_t n) {
  if (n < AHDR) return;
  uint32_t s; memcpy(&s, d + 1, 4);
  uint16_t tot, off; memcpy(&tot, d + 13, 2); memcpy(&off, d + 15, 2);
  size_t m = n - AHDR;
  if (tot > sizeof aFrame - 16 || off + m > tot) return;
  if (!aActive || s != aSeq) { aActive = true; aSeq = s; aGot = 0; aTot = tot; memcpy(aHdr, d + 1, 12); }
  memcpy(aFrame + 16 + off, d + AHDR, m); aGot += m;
  if (aGot < aTot) return;
  aActive = false;
  if (haveSeq) {
    if (s > lastSeq) lostPkts += s - lastSeq - 1;
    else if (s + 200 < lastSeq) { /* TX restarted: resync without counting loss */ }
    else return;                                  // duplicate or late
  }
  haveSeq = true; lastSeq = s;
  rxPkts++; rxBytes += aTot;
  uint32_t now = micros();
  if (lastArrive) { double dt = (now - lastArrive) / 1000.0; jSum += dt; jSq += dt * dt; jN++; }
  lastArrive = now;
  memcpy(aFrame, aHdr, 12); aFrame[12] = (uint8_t)lastRssi; aFrame[13] = 0; memcpy(aFrame + 14, &aTot, 2);
  usbPacket("XAUD", aFrame, 16 + aTot);
}

static void espnowAddPeer(const uint8_t* mac);

static void handlePacket(RPkt& p) {
  const uint8_t* d = p.d; size_t n = p.len;
  if (!n) return;
  char k = d[0];
  if (role == R_TX) {
    if (k == 'B') {
      if (!peerKnown || (millis() - lastContact > 3000 && memcmp(peerMac, p.mac, 6))) {
        memcpy(peerMac, p.mac, 6); peerKnown = true; espnowAddPeer(peerMac);
        logMsg("paired with dongle %02X:%02X:%02X:%02X:%02X:%02X", p.mac[0], p.mac[1], p.mac[2], p.mac[3], p.mac[4], p.mac[5]);
      }
      if (!memcmp(peerMac, p.mac, 6)) { lastContact = millis(); lastRssi = p.rssi; }
      return;
    }
    lastContact = millis(); if (p.rssi) lastRssi = p.rssi;
    if (k == 'Q' && n >= 5) { uint8_t r[5]; memcpy(r, d, 5); r[0] = 'R'; radioRaw(r, 5, false); }
    else if (k == 'C') {
      char* t; size_t tl;
      if (textIn(d, n, &t, &tl)) { CmdLine c; c.radio = 1; strlcpy(c.s, t, sizeof c.s); xQueueSend(cmdQ, &c, 0); }
    }
    return;
  }
  // RX role
  if (k == 'B') return;                           // another dongle's beacon
  if (!peerKnown && p.mac[0] | p.mac[1] | p.mac[2] | p.mac[3] | p.mac[4] | p.mac[5]) {
    memcpy(peerMac, p.mac, 6); peerKnown = true; if (act.link == L_ESPNOW) espnowAddPeer(peerMac);
  }
  if (act.link == L_ESPNOW && peerKnown && memcmp(peerMac, p.mac, 6)) {
    if (millis() - lastContact < 3000) return;    // another TX while ours is alive: ignore
    memcpy(peerMac, p.mac, 6); espnowAddPeer(peerMac); haveSeq = false;
  }
  lastContact = millis(); if (p.rssi) lastRssi = p.rssi;
  if (k == 'A') audioChunkIn(d, n);
  else if (k == 'R' && n >= 5) { uint32_t t; memcpy(&t, d + 1, 4); rttMs = millis() - t; }
  else if (k == 'S' || k == 'M' || k == 'P') {
    char* t; size_t tl;
    if (!textIn(d, n, &t, &tl)) return;
    if (k == 'S') {
      usbPacket("XSTA", (const uint8_t*)t, tl);
      const char* f = strstr(t, "\"fw\":\"");
      if (f) { f += 6; const char* e = strchr(f, '"'); if (e && e - f < (int)sizeof txFw) { memcpy(txFw, f, e - f); txFw[e - f] = 0; } }
    } else if (k == 'M') { char b[220]; int m = snprintf(b, sizeof b, "tx: %s", t); usbPacket("XMSG", (const uint8_t*)b, m > 219 ? 219 : m); }
    else usbPacket("XPNG", (const uint8_t*)t, tl);
  }
}

static void rxTask(void*) {
  static RPkt p;
  for (;;) if (xQueueReceive(rxQ, &p, portMAX_DELAY)) handlePacket(p);
}

// queue from radio callbacks/tasks: never block there (520 B on the caller's stack is fine)
static void pushPkt(const uint8_t* d, size_t n, int8_t rssi, const uint8_t* mac) {
  if (!rxQ || n == 0 || n > RPKT_MAX) return;
  RPkt p; p.len = n; p.rssi = rssi;
  if (mac) memcpy(p.mac, mac, 6); else memset(p.mac, 0, 6);
  memcpy(p.d, d, n);
  xQueueSend(rxQ, &p, 0);
}

// ---------- links ----------
static SemaphoreHandle_t linkMx;                  // held by linkTask per poll and by linkStart/linkStop
static const uint8_t BCAST[6] = {0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF};
static const char* WIFI_PASS = "xiaoaudiolab";
static uint8_t curLink = L_USB;                  // link that is actually running

// ESP-NOW
static void espnowRecv(const esp_now_recv_info_t* info, const uint8_t* d, int n) {
  pushPkt(d, n, info->rx_ctrl ? info->rx_ctrl->rssi : 0, info->src_addr);
}
static void espnowAddPeer(const uint8_t* mac) {
  if (curLink != L_ESPNOW || esp_now_is_peer_exist(mac)) return;
  esp_now_peer_info_t pi = {};
  memcpy(pi.peer_addr, mac, 6); pi.channel = 0; pi.ifidx = WIFI_IF_STA; pi.encrypt = false;
  esp_now_add_peer(&pi);
}
static void setPs() {
  wifi_ps_type_t ps = role == R_RX || act.wifiPs == 0 ? WIFI_PS_NONE : act.wifiPs == 1 ? WIFI_PS_MIN_MODEM : WIFI_PS_MAX_MODEM;
  WiFi.setSleep(ps);
}
static void espnowStart() {
  WiFi.mode(WIFI_STA); WiFi.disconnect();
  setPs();
  esp_wifi_set_channel(act.ch, WIFI_SECOND_CHAN_NONE);
  esp_now_init();
  esp_now_register_recv_cb(espnowRecv);
  curLink = L_ESPNOW;
  espnowAddPeer(BCAST);
  peerKnown = false;   // a MAC learned on WiFi/BLE (AP BSSID / BLE addr) is not the peer's ESP-NOW (STA) MAC: re-learn
}

// WiFi UDP/TCP: RX = SoftAP + listeners, TX = STA
static int udpS = -1, tcpL = -1, tcpS = -1, udpA = -1;
static struct sockaddr_in peerAddr; static bool peerAddrOk = false;
static uint32_t wifiNextScan = 0;
static uint8_t tcpBuf[2048]; static size_t tcpLen = 0;

static int udpBind(int port) {
  int s = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
  if (s < 0) return -1;
  struct sockaddr_in a = {}; a.sin_family = AF_INET; a.sin_port = htons(port); a.sin_addr.s_addr = htonl(INADDR_ANY);
  if (bind(s, (struct sockaddr*)&a, sizeof a) < 0) { close(s); return -1; }
  return s;
}
static void sockClose(int& s) { if (s >= 0) { close(s); s = -1; } }

static void wifiStart() {
  curLink = act.link;
  if (role == R_RX) {
    WiFi.mode(WIFI_AP);
    setPs();
    WiFi.softAP(ssid, WIFI_PASS, act.ch, 0, 1);
    udpS = udpBind(5006);
    if (act.link == L_UDP) udpA = udpBind(5005);
    else {
      tcpL = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
      int one = 1; setsockopt(tcpL, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
      struct sockaddr_in a = {}; a.sin_family = AF_INET; a.sin_port = htons(5005); a.sin_addr.s_addr = htonl(INADDR_ANY);
      if (bind(tcpL, (struct sockaddr*)&a, sizeof a) < 0 || listen(tcpL, 1) < 0) sockClose(tcpL);
    }
  } else {
    WiFi.mode(WIFI_STA);
    setPs();
    udpS = udpBind(5006);
    memset(&peerAddr, 0, sizeof peerAddr);
    peerAddr.sin_family = AF_INET; peerAddr.sin_addr.s_addr = inet_addr("192.168.4.1"); peerAddrOk = true;
    wifiNextScan = millis() + 1500;              // give the dongle time to bring its AP up
  }
}
static void wifiStop() {
  sockClose(udpS); sockClose(udpA); sockClose(tcpL); sockClose(tcpS); tcpLen = 0;
  if (role == R_RX) peerAddrOk = false;
  WiFi.softAPdisconnect(true); WiFi.disconnect(true);
}

static void tcpFrames() {                         // u16 LE length + radio packet
  size_t i = 0;
  while (tcpLen - i >= 2) {
    uint16_t m = tcpBuf[i] | (tcpBuf[i + 1] << 8);
    if (m == 0 || m > RPKT_MAX) { tcpLen = 0; sockClose(tcpS); return; }   // out of sync
    if (tcpLen - i - 2 < m) break;
    pushPkt(tcpBuf + i + 2, m, lastRssi, peerKnown ? peerMac : nullptr);
    i += 2 + m;
  }
  memmove(tcpBuf, tcpBuf + i, tcpLen - i); tcpLen -= i;
}

static void wifiPoll() {
  if (role == R_TX && WiFi.status() != WL_CONNECTED) {
    if (tcpS >= 0) { xSemaphoreTake(sendLock, portMAX_DELAY); sockClose(tcpS); xSemaphoreGive(sendLock); }
    if ((int32_t)(millis() - wifiNextScan) < 0) { vTaskDelay(pdMS_TO_TICKS(50)); return; }
    wifiNextScan = millis() + 6000;
    int n = WiFi.scanNetworks(false, false, false, 120);
    int best = -1;
    for (int i = 0; i < n; i++) if (WiFi.SSID(i).startsWith("XAL-") && (best < 0 || WiFi.RSSI(i) > WiFi.RSSI(best))) best = i;
    if (best >= 0) {
      memcpy(peerMac, WiFi.BSSID(best), 6); peerKnown = true;
      WiFi.begin(WiFi.SSID(best).c_str(), WIFI_PASS, WiFi.channel(best), WiFi.BSSID(best));
    }
    WiFi.scanDelete();
    return;
  }
  if (role == R_TX && act.link == L_TCP && tcpS < 0) {
    int s = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    struct sockaddr_in a = peerAddr; a.sin_port = htons(5005);
    struct timeval tv = {2, 0};
    setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
    if (s >= 0 && connect(s, (struct sockaddr*)&a, sizeof a) == 0) {
      int one = 1; setsockopt(s, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
      tv = {0, 200000}; setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
      xSemaphoreTake(sendLock, portMAX_DELAY); tcpS = s; xSemaphoreGive(sendLock);
    } else { if (s >= 0) close(s); vTaskDelay(pdMS_TO_TICKS(500)); return; }
  }
  fd_set rf; FD_ZERO(&rf); int mx = -1;
  int fds[4] = {udpS, udpA, tcpL, tcpS};
  for (int f : fds) if (f >= 0) { FD_SET(f, &rf); if (f > mx) mx = f; }
  if (mx < 0) { vTaskDelay(pdMS_TO_TICKS(50)); return; }
  struct timeval tv = {0, 50000};
  if (select(mx + 1, &rf, nullptr, nullptr, &tv) <= 0) return;
  static uint8_t b[RPKT_MAX];
  for (int f : {udpS, udpA}) if (f >= 0 && FD_ISSET(f, &rf)) {
    struct sockaddr_in from; socklen_t fl = sizeof from;
    int r = recvfrom(f, b, sizeof b, 0, (struct sockaddr*)&from, &fl);
    if (r <= 0) continue;
    if (role == R_RX) { peerAddr = from; peerAddrOk = true; }
    pushPkt(b, r, lastRssi, peerKnown ? peerMac : nullptr);
  }
  if (tcpL >= 0 && FD_ISSET(tcpL, &rf)) {
    struct sockaddr_in from; socklen_t fl = sizeof from;
    int c = accept(tcpL, (struct sockaddr*)&from, &fl);
    if (c >= 0) {
      xSemaphoreTake(sendLock, portMAX_DELAY); sockClose(tcpS); tcpS = c; tcpLen = 0; xSemaphoreGive(sendLock);
      peerAddr = from; peerAddrOk = true;
    }
  } else if (tcpS >= 0 && FD_ISSET(tcpS, &rf)) {
    int r = recv(tcpS, tcpBuf + tcpLen, sizeof tcpBuf - tcpLen, 0);
    if (r <= 0) { xSemaphoreTake(sendLock, portMAX_DELAY); sockClose(tcpS); tcpLen = 0; xSemaphoreGive(sendLock); }
    else { tcpLen += r; tcpFrames(); }
  }
}

// BLE (NimBLE): TX = peripheral "XAL-TX", RX = central
#define SVC_UUID "6a1f0001-58a4-4b2c-9f3e-7a10c0de0a1b"
#define AUD_UUID "6a1f0002-58a4-4b2c-9f3e-7a10c0de0a1b"
#define CTL_UUID "6a1f0003-58a4-4b2c-9f3e-7a10c0de0a1b"
static BLEServer* bSrv = nullptr;
static BLECharacteristic *bAud = nullptr, *bCtl = nullptr;
static BLEClient* bCli = nullptr;
static BLERemoteCharacteristic* bRCtl = nullptr;
static volatile bool bConnected = false, bPhyPending = false;
static volatile uint16_t bConn = 0xFFFF, bMtu = 23;

class SrvCb : public BLEServerCallbacks {
  void onConnect(BLEServer*, ble_gap_conn_desc* d) override {
    bConn = d->conn_handle; bConnected = true; bPhyPending = true; bMtu = 23;
    for (int i = 0; i < 6; i++) peerMac[i] = d->peer_id_addr.val[5 - i];
    peerKnown = true; lastContact = millis();
  }
  void onDisconnect(BLEServer*, ble_gap_conn_desc*) override { bConnected = false; bConn = 0xFFFF; BLEDevice::startAdvertising(); }
  void onMtuChanged(BLEServer*, ble_gap_conn_desc*, uint16_t mtu) override { bMtu = mtu; }
};
class CtlCb : public BLECharacteristicCallbacks {
  void onWrite(BLECharacteristic* c) override { pushPkt(c->getData(), c->getLength(), lastRssi, peerMac); }
};
static SrvCb srvCb; static CtlCb ctlCb;

static esp_power_level_t blePower(int dbm) {
  int lvl = dbm >= 20 ? ESP_PWR_LVL_P20 : ESP_PWR_LVL_N0 + dbm / 3;   // 2..20 dBm -> 0..+20 dBm steps of 3
  return (esp_power_level_t)lvl;
}

static void bleStart() {
  curLink = L_BLE;
  BLEDevice::init(role == R_TX ? "XAL-TX" : "XAL-RX");
  BLEDevice::setMTU(517);
  BLEDevice::setPower(blePower(act.txpwr));
  BLEDevice::setPower(blePower(act.txpwr), ESP_BLE_PWR_TYPE_ADV);
  if (role == R_TX) {
    bSrv = BLEDevice::createServer();
    bSrv->setCallbacks(&srvCb);
    BLEService* s = bSrv->createService(SVC_UUID);
    bAud = s->createCharacteristic(AUD_UUID, BLECharacteristic::PROPERTY_NOTIFY);
    bCtl = s->createCharacteristic(CTL_UUID, BLECharacteristic::PROPERTY_WRITE | BLECharacteristic::PROPERTY_WRITE_NR | BLECharacteristic::PROPERTY_NOTIFY);
    bCtl->setCallbacks(&ctlCb);
    s->start();
    BLEAdvertising* adv = BLEDevice::getAdvertising();
    adv->addServiceUUID(SVC_UUID); adv->setScanResponse(true);
    BLEDevice::startAdvertising();
  }
}
static void bleStop() {
  if (bCli && bCli->isConnected()) bCli->disconnect();
  BLEDevice::deinit(false);                       // deletes server/client objects
  bSrv = nullptr; bAud = bCtl = nullptr; bCli = nullptr; bRCtl = nullptr;
  bConnected = false; bConn = 0xFFFF; bMtu = 23;
}
static void blePhy(uint16_t h) {
  uint8_t m = act.blePhy ? BLE_GAP_LE_PHY_2M_MASK : BLE_GAP_LE_PHY_1M_MASK;
  ble_gap_set_prefered_le_phy(h, m, m, 0);
  ble_gap_set_data_len(h, 251, 2120);             // DLE: max LL payload
}
static void bleNotify(BLERemoteCharacteristic*, uint8_t* d, size_t n, bool) { pushPkt(d, n, lastRssi, peerMac); }

static void blePoll() {
  if (role == R_TX) {
    if (bPhyPending && bConnected) { bPhyPending = false; blePhy(bConn); }
    vTaskDelay(pdMS_TO_TICKS(20));
    return;
  }
  if (bCli && bCli->isConnected()) {
    static uint32_t lastR = 0;
    if (millis() - lastR > 1000) { lastR = millis(); int r = bCli->getRssi(); if (r) lastRssi = r; }
    vTaskDelay(pdMS_TO_TICKS(20));
    return;
  }
  xSemaphoreTake(sendLock, portMAX_DELAY); bConnected = false; bRCtl = nullptr; xSemaphoreGive(sendLock);
  BLEScan* sc = BLEDevice::getScan();
  sc->setActiveScan(true); sc->setInterval(100); sc->setWindow(99);
  BLEScanResults* r = sc->start(2, false);
  int best = -1, bestRssi = -999;
  BLEAdvertisedDevice dev;
  for (int i = 0; r && i < r->getCount(); i++) {
    BLEAdvertisedDevice d = r->getDevice(i);
    if (d.haveName() && d.getName() == "XAL-TX" && d.getRSSI() > bestRssi) { best = i; bestRssi = d.getRSSI(); dev = d; }
  }
  sc->clearResults();
  if (best < 0) return;
  if (!bCli) bCli = BLEDevice::createClient();
  if (!bCli->connect(&dev)) return;
  bCli->setMTU(517);
  BLERemoteService* s = bCli->getService(SVC_UUID);
  BLERemoteCharacteristic* a = s ? s->getCharacteristic(AUD_UUID) : nullptr;
  BLERemoteCharacteristic* c = s ? s->getCharacteristic(CTL_UUID) : nullptr;
  if (!a || !c) { bCli->disconnect(); return; }
  BLEAddress ad = dev.getAddress();
  memcpy(peerMac, ad.getNative(), 6); peerKnown = true; lastRssi = bestRssi; lastContact = millis();
  a->registerForNotify(bleNotify);
  c->registerForNotify(bleNotify);
  blePhy(bCli->getConnId());
  bMtu = bCli->getMTU();
  bRCtl = c; bConnected = true;
  logMsg("BLE connected, mtu %u", (unsigned)bMtu);
}

static int linkMtu() {
  switch (curLink) {
    case L_ESPNOW: return 250;
    case L_UDP: case L_TCP: return RPKT_MAX;
    case L_BLE: { int m = bMtu - 3; return m > RPKT_MAX ? RPKT_MAX : m; }
    default: return 0;
  }
}

static bool radioRaw(const uint8_t* p, size_t n, bool audio) {
  if (!radioUp) return false;
  bool ok = false;
  xSemaphoreTake(sendLock, portMAX_DELAY);
  if (radioUp) switch (curLink) {
    case L_ESPNOW: {
      const uint8_t* to = (p[0] == 'B' || !peerKnown) ? BCAST : peerMac;
      if (role == R_TX && !peerKnown) break;      // TX waits for a beacon before talking
      ok = esp_now_send(to, p, n) == ESP_OK;
      break;
    }
    case L_UDP: case L_TCP: {
      if (audio && curLink == L_TCP) {
        if (tcpS < 0) break;
        uint8_t b[RPKT_MAX + 2]; b[0] = n; b[1] = n >> 8; memcpy(b + 2, p, n);
        int r = send(tcpS, b, n + 2, 0);
        ok = r == (int)(n + 2);
        if (r > 0 && !ok) shutdown(tcpS, SHUT_RDWR);   // partial frame = stream out of sync: linkTask sees EOF, closes, reconnects
        break;
      }
      if (udpS < 0 || !peerAddrOk) break;
      if (role == R_TX && WiFi.status() != WL_CONNECTED) break;
      struct sockaddr_in a = peerAddr; a.sin_port = htons(audio ? 5005 : 5006);
      ok = sendto(udpS, p, n, 0, (struct sockaddr*)&a, sizeof a) == (int)n;
      break;
    }
    case L_BLE:
      if (role == R_TX) {
        if (!bConnected) break;
        BLECharacteristic* c = audio ? bAud : bCtl;
        if (c) { c->setValue(p, n); c->notify(); ok = true; }
      } else if (bRCtl && bConnected) { bRCtl->writeValue((uint8_t*)p, n, false); ok = true; }
      break;
  }
  xSemaphoreGive(sendLock);
  return ok;
}

static void linkStart() {
  xSemaphoreTake(linkMx, portMAX_DELAY);
  if (act.radio && act.link != L_USB) {
    if (act.link == L_ESPNOW) espnowStart();
    else if (act.link == L_BLE) bleStart();
    else wifiStart();
    if (act.link != L_BLE) esp_wifi_set_max_tx_power(act.txpwr * 4);   // units of 0.25 dBm
    radioUp = true;
  } else WiFi.mode(WIFI_OFF);
  xSemaphoreGive(linkMx);
}

static void linkStop() {
  xSemaphoreTake(linkMx, portMAX_DELAY);
  xSemaphoreTake(sendLock, portMAX_DELAY);
  radioUp = false;
  xSemaphoreGive(sendLock);
  if (curLink == L_ESPNOW) { esp_now_deinit(); WiFi.mode(WIFI_OFF); }
  else if (curLink == L_UDP || curLink == L_TCP) { wifiStop(); WiFi.mode(WIFI_OFF); }
  else if (curLink == L_BLE) bleStop();
  curLink = L_USB;
  if (role == R_RX) { aActive = false; haveSeq = false; }
  xSemaphoreGive(linkMx);
}

static void linkTask(void*) {
  for (;;) {
    xSemaphoreTake(linkMx, portMAX_DELAY);
    if (radioUp) {
      if (curLink == L_UDP || curLink == L_TCP) wifiPoll();
      else if (curLink == L_BLE) blePoll();
    }
    xSemaphoreGive(linkMx);
    vTaskDelay(pdMS_TO_TICKS(curLink == L_UDP || curLink == L_TCP ? 1 : 20));
  }
}

static void updateRssi() {
  if (!radioUp) return;
  if (curLink == L_UDP || curLink == L_TCP) {
    if (role == R_TX) { if (WiFi.status() == WL_CONNECTED) lastRssi = WiFi.RSSI(); }
    else {
      wifi_sta_list_t l;
      if (esp_wifi_ap_get_sta_list(&l) == ESP_OK && l.num > 0) {
        lastRssi = l.sta[0].rssi;
        if (!peerKnown) { memcpy(peerMac, l.sta[0].mac, 6); peerKnown = true; }
      }
    }
  }
}

// ---------- main ----------

static void handleSerial() {
  static char line[200]; static int len = 0;
  while (Serial.available()) {
    int c = Serial.read();
    if (c < 0) break;
    if (c == '\n' || c == '\r') { if (len) { line[len] = 0; runCmd(line, false); len = 0; } }
    else if (len < (int)sizeof(line) - 1) line[len++] = (char)c;
  }
}

void setup() {
  pinMode(LED_PIN, OUTPUT); digitalWrite(LED_PIN, HIGH);
  Serial.setTxBufferSize(16384);
  Serial.begin(921600);
  usbLock = xSemaphoreCreateMutex(); cfgLock = xSemaphoreCreateMutex();
  sendLock = xSemaphoreCreateMutex(); linkMx = xSemaphoreCreateMutex();
  rxQ = xQueueCreate(48, sizeof(RPkt)); cmdQ = xQueueCreate(8, sizeof(CmdLine));
  loadCfg();
  if (esp_sleep_get_wakeup_cause() == ESP_SLEEP_WAKEUP_TIMER && rtcMagic == 0xA0D10 && rtcCfg.ver == cfg.ver) cfg = rtcCfg;
  rtcMagic = 0;
  esp_read_mac(myMac, ESP_MAC_WIFI_STA);
  snprintf(macStr, sizeof macStr, "%02X:%02X:%02X:%02X:%02X:%02X", myMac[0], myMac[1], myMac[2], myMac[3], myMac[4], myMac[5]);
  snprintf(ssid, sizeof ssid, "XAL-%02X%02X", myMac[4], myMac[5]);
  Cfg none; cfgDefaults(none); none.link = L_USB; none.radio = 0; act = none;
  xTaskCreatePinnedToCore(rxTask, "rx", 6144, nullptr, 5, nullptr, 1);
  xTaskCreatePinnedToCore(linkTask, "link", 6144, nullptr, 3, nullptr, 0);
  xTaskCreatePinnedToCore(audioTask, "audio", 6144, nullptr, 4, nullptr, 1);
  applyReal(false);
  logMsg("XIAO AUDIO LAB %s role %s", FW_VERSION, role == R_TX ? "tx" : "rx");
}

void loop() {
  handleSerial();
  CmdLine c;
  while (xQueueReceive(cmdQ, &c, 0)) runCmd(c.s, c.radio);
  uint32_t now = millis();

  if (pendingApplyAt && (int32_t)(now - pendingApplyAt) >= 0) { pendingApplyAt = 0; applyReal(false); armedAt = millis(); }

  // Safety: a radio-delivered change must be confirmed by dongle contact on the new settings within 10 s.
  if (revertArmed && role == R_TX) {
    if ((int32_t)(lastContact - armedAt) > 200) revertArmed = false;
    else if (now - armedAt > 10000) {
      revertArmed = false;
      xSemaphoreTake(cfgLock, portMAX_DELAY); cfg = prevCfg; xSemaphoreGive(cfgLock);
      applyReal(false);
      logMsg("no dongle contact 10 s after a radio config change: reverted to previous config");
    }
  }
  // The dongle follows the same rule after a coordinated switch, so both ends meet again.
  if (rxFollow && role == R_RX && !pendingApplyAt) {
    if ((int32_t)(lastContact - armedAt) > 200) rxFollow = false;
    else if (now - armedAt > 12000) {
      rxFollow = false;
      xSemaphoreTake(cfgLock, portMAX_DELAY); cfg = prevCfg; xSemaphoreGive(cfgLock);
      applyReal(false);
      logMsg("TX not heard 12 s after link change: dongle reverted too");
    }
  }

  static uint32_t lastStat = 0, lastBeacon = 0, lastTx = 0, lastRx = 0;
  if (role == R_RX && radioUp && now - lastBeacon >= 500) {
    lastBeacon = now;
    if (curLink == L_ESPNOW) { uint8_t b = 'B'; radioRaw(&b, 1, false); }
  }
  if (now - lastStat >= 1000) {
    float dt = (now - lastStat) / 1000.0f; lastStat = now;
    uint32_t tb = txBytes, rb = rxBytes;
    kbps = ((role == R_TX ? tb - lastTx : rb - lastRx) * 8.0f / 1000.0f) / dt;
    lastTx = tb; lastRx = rb;
    if (jN > 1) { double m = jSum / jN, v = jSq / jN - m * m; jitterMs = v > 0 ? sqrt(v) : 0; }
    else if (role == R_RX) jitterMs = 0;
    jSum = jSq = 0; jN = 0;
    if (role == R_RX && now - lastContact > 3000) lastArrive = 0;
    updateRssi();
    if (role == R_RX && radioUp) { uint8_t q[5]; q[0] = 'Q'; memcpy(q + 1, &now, 4); radioRaw(q, 5, false); }
    if (role == R_RX && radioUp && now - lastContact > 5000) rttMs = -1;
    sendStatus();
  }
  delay(2);
}
'@

# ----------------------------------------------------------------------------
#  PC side: boards, flash, run engine, analysis, results, web server (C#)
# ----------------------------------------------------------------------------
$LabCs = @'
using System;
using System.Collections;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.IO.Ports;
using System.Management;
using System.Media;
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Web.Script.Serialization;

// XIAO AUDIO LAB host. C# 5 only (Windows PowerShell Add-Type / .NET Framework).
// Levels are dBFS per AES17: a full-scale sine = 0 dBFS (RMS + 3.01 dB).

// ============================================================================
//  Signals (PC side generators + synthetic test signals), values in -1..1
// ============================================================================
public static class XSignal {
  public static double[] Tone(int rate, double freq, double dbPeak, double secs) {
    int n = (int)(rate * secs); var x = new double[n]; double a = Math.Pow(10, dbPeak / 20);
    for (int i = 0; i < n; i++) x[i] = a * Math.Sin(2 * Math.PI * freq * i / rate);
    return x;
  }
  public static double[] Noise(int rate, double dbfs, double secs, int seed) {
    int n = (int)(rate * secs); var x = new double[n]; var r = new Random(seed);
    double s = Math.Pow(10, dbfs / 20) / Math.Sqrt(2);
    for (int i = 0; i < n; i++) {
      double u1 = 1.0 - r.NextDouble(), u2 = r.NextDouble();
      x[i] = s * Math.Sqrt(-2 * Math.Log(u1)) * Math.Cos(2 * Math.PI * u2);
    }
    return x;
  }
  public static double[] Sweep(int rate, double f0, double f1, double secs, double dbPeak) {
    int n = (int)(rate * secs); var x = new double[n]; double a = Math.Pow(10, dbPeak / 20);
    double k = Math.Log(f1 / f0), fade = rate * 0.01;
    for (int i = 0; i < n; i++) {
      double t = (double)i / rate;
      double ph = 2 * Math.PI * f0 * secs / k * (Math.Exp(t / secs * k) - 1);
      double g = Math.Min(1.0, Math.Min(i / fade, (n - 1 - i) / fade));
      x[i] = a * g * Math.Sin(ph);
    }
    return x;
  }
  public static double[] Clicks(int rate, double secs) {
    int n = (int)(rate * secs); var x = new double[n]; int w = Math.Max(4, rate / 1000);
    for (int s = 0; s * rate < n; s++) for (int i = 0; i < w && s * rate + i < n; i++) x[s * rate + i] = 0.5;
    return x;
  }
  public static double[] Mix(double[] a, double[] b) {
    int n = Math.Min(a.Length, b.Length); var x = new double[n];
    for (int i = 0; i < n; i++) x[i] = a[i] + b[i];
    return x;
  }
  public static double[] AddDc(double[] a, double dc) {
    var x = new double[a.Length]; for (int i = 0; i < a.Length; i++) x[i] = a[i] + dc; return x;
  }
  public static double[] OnePoleLowpass(double[] a, int rate, double fc) {
    var x = new double[a.Length]; double k = 1 - Math.Exp(-2 * Math.PI * fc / rate), y = 0;
    for (int i = 0; i < a.Length; i++) { y += k * (a[i] - y); x[i] = y; }
    return x;
  }
  public static short[] ToPcm(double[] a) {
    var x = new short[a.Length];
    for (int i = 0; i < a.Length; i++) {
      double v = Math.Round(a[i] * 32768);
      x[i] = (short)(v > 32767 ? 32767 : v < -32768 ? -32768 : v);
    }
    return x;
  }
  // the PC test signals played on the speaker. null = nothing to play (none, silence, speech)
  public static double[] ByName(string name, int rate, double secs) {
    switch (name) {
      case "tone1k": return Tone(rate, 1000, -12, secs);
      case "sweep": return Sweep(rate, 100, 8000, Math.Min(secs, 5), -12);
      case "clicks": return Clicks(rate, secs);
      default: return null;
    }
  }
}

// ============================================================================
//  WAV (PCM16 mono)
// ============================================================================
public class XWavData { public int Rate; public short[] Samples; }
public static class XWav {
  public static byte[] Bytes(short[] x, int rate) {
    var ms = new MemoryStream(); var w = new BinaryWriter(ms);
    w.Write(Encoding.ASCII.GetBytes("RIFF")); w.Write(36 + x.Length * 2); w.Write(Encoding.ASCII.GetBytes("WAVEfmt "));
    w.Write(16); w.Write((short)1); w.Write((short)1); w.Write(rate); w.Write(rate * 2); w.Write((short)2); w.Write((short)16);
    w.Write(Encoding.ASCII.GetBytes("data")); w.Write(x.Length * 2);
    foreach (short s in x) w.Write(s);
    w.Flush(); return ms.ToArray();
  }
  public static void Write(string path, short[] x, int rate) { File.WriteAllBytes(path, Bytes(x, rate)); }
  public static XWavData Read(string path) {
    byte[] b = File.ReadAllBytes(path); var d = new XWavData(); int i = 12;
    while (i + 8 <= b.Length) {
      string id = Encoding.ASCII.GetString(b, i, 4); int len = BitConverter.ToInt32(b, i + 4);
      if (id == "fmt ") d.Rate = BitConverter.ToInt32(b, i + 12);
      if (id == "data") {
        len = Math.Min(len, b.Length - i - 8); d.Samples = new short[len / 2];
        Buffer.BlockCopy(b, i + 8, d.Samples, 0, d.Samples.Length * 2); return d;
      }
      i += 8 + len + (len & 1);
    }
    d.Samples = new short[0]; return d;
  }
}

// ============================================================================
//  Codecs: must match src/fw.ino. ids 0 pcm16, 1 pcm8, 2 ulaw, 3 ima-adpcm
//  ADPCM block (one per XAUD frame) = header (first sample i16 LE, step index u8, 0) + nibbles for
//  samples 1..n-1, low nibble first; XAUD flags bit0 = the last high nibble is padding (as fw.ino).
// ============================================================================
public class XAdpcmState { public int Pred; public int Index; }
public static class XCodec {
  public static readonly string[] Names = { "pcm16", "pcm8", "ulaw", "adpcm" };
  public static int Id(string name) { int i = Array.IndexOf(Names, name); return i < 0 ? 0 : i; }
  static readonly int[] Steps = {
    7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31, 34, 37, 41, 45, 50, 55, 60, 66, 73, 80, 88, 97, 107, 118,
    130, 143, 157, 173, 190, 209, 230, 253, 279, 307, 337, 371, 408, 449, 494, 544, 598, 658, 724, 796, 876, 963, 1060,
    1166, 1282, 1411, 1552, 1707, 1878, 2066, 2272, 2499, 2749, 3024, 3327, 3660, 4026, 4428, 4871, 5358, 5894, 6484,
    7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899, 15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767 };
  static readonly int[] IdxAdj = { -1, -1, -1, -1, 2, 4, 6, 8, -1, -1, -1, -1, 2, 4, 6, 8 };

  public static byte UlawEnc(int s) {
    int sign = 0; if (s < 0) { sign = 0x80; s = -s; }
    if (s > 32635) s = 32635; s += 0x84;
    int exp = 7; for (int mask = 0x4000; (s & mask) == 0 && exp > 0; exp--, mask >>= 1) { }
    int mant = (s >> (exp + 3)) & 0x0F;
    return (byte)(~(sign | (exp << 4) | mant) & 0xFF);
  }
  public static short UlawDec(int u) {
    u = ~u & 0xFF; int sign = u & 0x80, exp = (u >> 4) & 7, mant = u & 0x0F;
    int s = (((mant << 3) + 0x84) << exp) - 0x84;
    return (short)(sign != 0 ? -s : s);
  }
  static int AdpcmStep(int nib, XAdpcmState st) {
    int step = Steps[st.Index], diff = step >> 3;
    if ((nib & 4) != 0) diff += step; if ((nib & 2) != 0) diff += step >> 1; if ((nib & 1) != 0) diff += step >> 2;
    st.Pred += (nib & 8) != 0 ? -diff : diff;
    if (st.Pred > 32767) st.Pred = 32767; if (st.Pred < -32768) st.Pred = -32768;
    st.Index += IdxAdj[nib]; if (st.Index < 0) st.Index = 0; if (st.Index > 88) st.Index = 88;
    return st.Pred;
  }
  public static byte[] AdpcmEncodeBlock(short[] x, int off, int n, XAdpcmState st) {
    if (n <= 0) return new byte[0];
    var b = new byte[4 + n / 2];
    st.Pred = x[off];
    b[0] = (byte)(st.Pred & 0xFF); b[1] = (byte)((st.Pred >> 8) & 0xFF); b[2] = (byte)st.Index; b[3] = 0;
    for (int i = 1; i < n; i++) {
      int diff = x[off + i] - st.Pred, nib = 0, step = Steps[st.Index];
      if (diff < 0) { nib = 8; diff = -diff; }
      if (diff >= step) { nib |= 4; diff -= step; } step >>= 1;
      if (diff >= step) { nib |= 2; diff -= step; } step >>= 1;
      if (diff >= step) nib |= 1;
      AdpcmStep(nib, st);
      int k = i - 1;
      if ((k & 1) == 0) b[4 + k / 2] = (byte)nib; else b[4 + k / 2] |= (byte)(nib << 4);
    }
    return b;
  }
  public static int AdpcmFlags(int n) { return (n > 0 && (n - 1) % 2 == 1) ? 1 : 0; }
  public static byte[] Encode(int codec, short[] x) {
    if (codec == 1) { var b = new byte[x.Length]; for (int i = 0; i < x.Length; i++) b[i] = (byte)(sbyte)(x[i] >> 8); return b; }
    if (codec == 2) { var b = new byte[x.Length]; for (int i = 0; i < x.Length; i++) b[i] = UlawEnc(x[i]); return b; }
    if (codec == 3) return AdpcmEncodeBlock(x, 0, x.Length, new XAdpcmState());  // caller passes flags = AdpcmFlags(n)
    var o = new byte[x.Length * 2]; Buffer.BlockCopy(x, 0, o, 0, o.Length); return o;
  }
  public static short[] Decode(int codec, byte[] b) { return Decode(codec, b, 0, b.Length, -1); }
  public static short[] Decode(int codec, byte[] b, int flags) { return Decode(codec, b, 0, b.Length, flags); }
  // flags < 0: unknown (ADPCM decodes every nibble)
  public static short[] Decode(int codec, byte[] b, int off, int n, int flags) {
    if (codec == 1) { var x = new short[n]; for (int i = 0; i < n; i++) x[i] = (short)(((sbyte)b[off + i]) << 8); return x; }
    if (codec == 2) { var x = new short[n]; for (int i = 0; i < n; i++) x[i] = UlawDec(b[off + i]); return x; }
    if (codec == 3) {
      if (n < 4) return new short[0];
      var st = new XAdpcmState(); st.Pred = (short)(b[off] | (b[off + 1] << 8)); st.Index = Math.Min(88, (int)b[off + 2]);
      int cnt = 1 + (n - 4) * 2 - ((flags > 0 && (flags & 1) != 0) ? 1 : 0);
      var x = new short[cnt]; x[0] = (short)st.Pred;
      for (int i = 1; i < cnt; i++) { int k = i - 1, by = b[off + 4 + k / 2]; x[i] = (short)AdpcmStep((k & 1) == 0 ? by & 15 : by >> 4, st); }
      return x;
    }
    var p = new short[n / 2]; Buffer.BlockCopy(b, off, p, 0, p.Length * 2); return p;
  }
}

// ============================================================================
//  XAUD packet: header 16 bytes LE u32 seq, u32 txMs, u16 rate, u8 codec, u8 flags, i8 rssi, u8 lqi, u16 nBytes
// ============================================================================
public class XAudioFrame { public uint Seq, TxMs; public int Rate, Codec, Flags, Rssi, NBytes; public short[] Pcm; public double PcMs; }
public static class XPacket {
  public static byte[] BuildAudio(uint seq, uint txMs, int rate, int codec, int flags, int rssi, byte[] payload) {
    var b = new byte[16 + payload.Length];
    BitConverter.GetBytes(seq).CopyTo(b, 0); BitConverter.GetBytes(txMs).CopyTo(b, 4);
    BitConverter.GetBytes((ushort)rate).CopyTo(b, 8); b[10] = (byte)codec; b[11] = (byte)flags; b[12] = (byte)(sbyte)rssi; b[13] = 0;
    BitConverter.GetBytes((ushort)payload.Length).CopyTo(b, 14); payload.CopyTo(b, 16);
    return b;
  }
  public static byte[] Frame(string magic, byte[] payload) {
    var b = new byte[8 + payload.Length]; Encoding.ASCII.GetBytes(magic).CopyTo(b, 0);
    BitConverter.GetBytes(payload.Length).CopyTo(b, 4); payload.CopyTo(b, 8); return b;
  }
  public static XAudioFrame ParseAudio(byte[] b, int off, int len) {
    if (len < 16) return null;
    var f = new XAudioFrame();
    f.Seq = BitConverter.ToUInt32(b, off); f.TxMs = BitConverter.ToUInt32(b, off + 4);
    f.Rate = BitConverter.ToUInt16(b, off + 8); f.Codec = b[off + 10]; f.Flags = b[off + 11]; f.Rssi = (sbyte)b[off + 12];
    f.NBytes = Math.Min(BitConverter.ToUInt16(b, off + 14), len - 16);
    if (f.Codec > 3 || f.Rate < 1000) return null;
    f.Pcm = XCodec.Decode(f.Codec, b, off + 16, f.NBytes, f.Flags);
    return f;
  }
}

// ============================================================================
//  Analysis (pure functions on PCM16)
// ============================================================================
public static class XAnalysis {
  const double FS = 32768.0, AES = 3.0103;
  static double Db(double p) { return p > 0 ? 10 * Math.Log10(p) : -200; }
  public static double LevelDb(short[] x) {
    if (x.Length == 0) return double.NaN; double s = 0; foreach (short v in x) s += (double)v * v;
    return Db(s / x.Length / (FS * FS)) + AES;
  }
  public static double PeakDb(short[] x) {
    int m = 0; foreach (short v in x) { int a = Math.Abs((int)v); if (a > m) m = a; }
    return x.Length == 0 ? double.NaN : (m == 0 ? -200 : 20 * Math.Log10(m / FS));
  }
  public static double Dc(short[] x) { if (x.Length == 0) return double.NaN; double s = 0; foreach (short v in x) s += v; return s / x.Length; }
  public static int Clips(short[] x) { int c = 0; foreach (short v in x) if (v >= 32767 || v <= -32767) c++; return c; }
  // quietest 10 % of 50 ms blocks
  public static double FloorDb(short[] x, int rate) {
    int bl = Math.Max(1, rate / 20), nb = x.Length / bl;
    if (nb == 0) return LevelDb(x);
    var p = new double[nb];
    for (int b = 0; b < nb; b++) { double s = 0; for (int i = b * bl; i < (b + 1) * bl; i++) s += (double)x[i] * x[i]; p[b] = s / bl; }
    Array.Sort(p); int k = Math.Max(1, nb / 10); double t = 0; for (int i = 0; i < k; i++) t += p[i];
    return Db(t / k / (FS * FS)) + AES;
  }
  public static int MaxErr(short[] a, short[] b) { int m = 0, n = Math.Min(a.Length, b.Length); for (int i = 0; i < n; i++) m = Math.Max(m, Math.Abs(a[i] - b[i])); return m; }
  public static double ErrSnr(short[] a, short[] b) {
    double s = 0, e = 0; int n = Math.Min(a.Length, b.Length);
    for (int i = 0; i < n; i++) { s += (double)a[i] * a[i]; double d = a[i] - b[i]; e += d * d; }
    return e == 0 ? 200 : 10 * Math.Log10(s / e);
  }

  // ---- FFT ----
  public static void Fft(double[] re, double[] im) {
    int n = re.Length;
    for (int i = 1, j = 0; i < n; i++) {
      int bit = n >> 1; for (; (j & bit) != 0; bit >>= 1) j ^= bit; j ^= bit;
      if (i < j) { double t = re[i]; re[i] = re[j]; re[j] = t; t = im[i]; im[i] = im[j]; im[j] = t; }
    }
    for (int len = 2; len <= n; len <<= 1) {
      double ang = -2 * Math.PI / len, wr = Math.Cos(ang), wi = Math.Sin(ang);
      for (int i = 0; i < n; i += len) {
        double cr = 1, ci = 0;
        for (int k = 0; k < len / 2; k++) {
          int a = i + k, b = a + len / 2;
          double xr = re[b] * cr - im[b] * ci, xi = re[b] * ci + im[b] * cr;
          re[b] = re[a] - xr; im[b] = im[a] - xi; re[a] += xr; im[a] += xi;
          double t = cr * wr - ci * wi; ci = cr * wi + ci * wr; cr = t;
        }
      }
    }
  }
  // Blackman-Harris power spectrum of x[off .. off+n), n power of two
  static double[] Power(short[] x, int off, int n) {
    var re = new double[n]; var im = new double[n];
    for (int i = 0; i < n; i++) {
      double w = 0.35875 - 0.48829 * Math.Cos(2 * Math.PI * i / n) + 0.14128 * Math.Cos(4 * Math.PI * i / n) - 0.01168 * Math.Cos(6 * Math.PI * i / n);
      re[i] = x[off + i] / FS * w;
    }
    Fft(re, im);
    var p = new double[n / 2]; for (int i = 0; i < n / 2; i++) p[i] = re[i] * re[i] + im[i] * im[i];
    return p;
  }
  static int Pow2Below(int n, int cap) { int p = 1; while (p * 2 <= n && p * 2 <= cap) p *= 2; return p; }
  static double Band(double[] p, int k, int w) { double s = 0; for (int i = Math.Max(1, k - w); i <= Math.Min(p.Length - 1, k + w); i++) s += p[i]; return s; }
  static int Peak(double[] p, int lo, int hi) { int k = lo; for (int i = lo; i <= hi && i < p.Length; i++) if (p[i] > p[k]) k = i; return k; }
  const int W = 6;   // half width of the Blackman-Harris main lobe (+ margin) in bins

  // spectral SNR of a tone: fundamental / (everything except DC, fundamental, harmonics 2..5)
  public static double SnrTone(short[] x, int rate, double f0) { double snr, thd; ToneStats(x, rate, f0, out snr, out thd); return snr; }
  public static double ThdPct(short[] x, int rate, double f0) { double snr, thd; ToneStats(x, rate, f0, out snr, out thd); return thd; }
  static void ToneStats(short[] x, int rate, double f0, out double snr, out double thd) {
    snr = double.NaN; thd = double.NaN;
    if (x.Length < 1024) return;
    int n = Pow2Below(x.Length, 65536);
    double[] p = Power(x, (x.Length - n) / 2, n);
    double bin = (double)rate / n;
    int k0 = Peak(p, (int)(f0 * 0.9 / bin), (int)(f0 * 1.1 / bin) + 1);
    double fund = Band(p, k0, W), harm = 0, total = 0;
    for (int i = W + 1; i < p.Length; i++) total += p[i];
    for (int h = 2; h <= 5; h++) {
      int kh = k0 * h; if (kh + W >= p.Length) break;
      harm += Band(p, Peak(p, kh - 2, kh + 2), W);
    }
    double noise = total - fund - harm;
    if (fund <= 0) return;
    snr = noise > 0 ? 10 * Math.Log10(fund / noise) : 200;
    thd = 100 * Math.Sqrt(harm / fund);
  }

  public static readonly int[] FrPoints = { 125, 250, 500, 1000, 2000, 4000, 6000 };
  // sweep response: per block (~100 ms, half overlap) dominant frequency + RMS; per point the loudest block
  // within 1/6 octave; dB relative to 1 kHz. Point missing (null) when the sweep never got there.
  public static Dictionary<string, object> FreqResponse(short[] x, int rate) {
    var res = new Dictionary<string, object>();
    int n = Pow2Below(Math.Max(256, rate / 10) * 2 - 1, 8192);
    var best = new double[FrPoints.Length];
    for (int off = 0; off + n <= x.Length; off += n / 2) {
      double[] p = Power(x, off, n);
      int k = Peak(p, 2, p.Length - 1);
      double f = (double)k * rate / n, s = 0;
      for (int i = off; i < off + n; i++) s += (double)x[i] * x[i];
      for (int j = 0; j < FrPoints.Length; j++)
        if (Math.Abs(Math.Log(f / FrPoints[j], 2)) < 1.0 / 6 && s > best[j]) best[j] = s;
    }
    double r = best[3];
    for (int j = 0; j < FrPoints.Length; j++)
      res[FrPoints[j].ToString()] = (r > 0 && best[j] > 0 && FrPoints[j] < rate / 2) ? (object)Math.Round(10 * Math.Log10(best[j] / r), 2) : null;
    return res;
  }

  // sample indices where a click starts (above half the peak, at least 0.5 s apart)
  public static List<int> ClickOnsets(short[] x, int rate) {
    var r = new List<int>(); int pk = 0; foreach (short v in x) pk = Math.Max(pk, Math.Abs((int)v));
    if (pk < 1000) return r;
    int th = pk / 2, last = -rate;
    for (int i = 0; i < x.Length; i++) if (Math.Abs((int)x[i]) >= th && i - last > rate / 2) { r.Add(i); last = i; }
    return r;
  }

  public static object Num(double d) { return (double.IsNaN(d) || double.IsInfinity(d)) ? null : (object)Math.Round(d, 3); }

  // all audio metrics of one recording. signal: tone1k (or src=tone) -> SNR/THD spectral; sweep -> freq response
  public static Dictionary<string, object> Analyze(short[] x, int rate, string signal) {
    var m = new Dictionary<string, object>();
    bool any = x != null && x.Length > 0;
    if (!any) x = new short[0];
    double lv = LevelDb(x), fl = FloorDb(x, rate);
    m["seconds"] = Num(rate > 0 ? (double)x.Length / rate : 0);
    m["level_dbfs"] = any ? Num(lv) : null;
    m["peak_dbfs"] = any ? Num(PeakDb(x)) : null;
    m["floor_dbfs"] = any ? Num(fl) : null;
    m["dc"] = any ? Num(Dc(x)) : null;
    m["clip"] = Clips(x);
    m["snr_db"] = null; m["thd_pct"] = null; m["fr"] = null;
    if (!any) return m;
    if (signal == "tone1k" || signal == "tone") { double s, t; ToneStats(x, rate, 1000, out s, out t); m["snr_db"] = Num(s); m["thd_pct"] = Num(t); }
    else m["snr_db"] = Num(lv - fl);
    if (signal == "sweep") m["fr"] = FreqResponse(x, rate);
    return m;
  }
}

// ============================================================================
//  JSON helpers (JavaScriptSerializer; NaN never reaches it - use XAnalysis.Num)
// ============================================================================
public static class XJson {
  public static JavaScriptSerializer New() { var j = new JavaScriptSerializer(); j.MaxJsonLength = int.MaxValue; j.RecursionLimit = 200; return j; }
  public static string Ser(object o) { return New().Serialize(o); }
  public static object Parse(string s) { try { return New().DeserializeObject(s); } catch { return null; } }
  public static Dictionary<string, object> Obj(string s) { return Parse(s) as Dictionary<string, object>; }
  public static string S(Dictionary<string, object> d, string k) { object v; return d != null && d.TryGetValue(k, out v) && v != null ? Convert.ToString(v, CultureInfo.InvariantCulture) : ""; }
  public static double D(Dictionary<string, object> d, string k) {
    object v; if (d == null || !d.TryGetValue(k, out v) || v == null) return double.NaN;
    double r; return double.TryParse(Convert.ToString(v, CultureInfo.InvariantCulture), NumberStyles.Float, CultureInfo.InvariantCulture, out r) ? r : double.NaN;
  }
  public static Dictionary<string, object> Sub(Dictionary<string, object> d, string k) { object v; return d != null && d.TryGetValue(k, out v) ? v as Dictionary<string, object> : null; }
  public static string Val(object v) {   // config value as the firmware wants it in "set k v"
    if (v is double || v is decimal || v is float) return Convert.ToDouble(v).ToString("0.###", CultureInfo.InvariantCulture);
    return Convert.ToString(v, CultureInfo.InvariantCulture);
  }
}

// one recorder attached to a board: gets every decoded audio frame
public class XRec {
  public readonly List<short> Pcm = new List<short>();
  public readonly List<XAudioFrame> Frames = new List<XAudioFrame>();   // Pcm emptied, PcMs + sample offset kept
  public readonly List<int> Offsets = new List<int>();
  public int Rate = 0; public double StartMs = XLab.NowMs, EndMs = double.NaN;
  public void Add(XAudioFrame f) {
    lock (this) {
      Rate = f.Rate; Offsets.Add(Pcm.Count); Pcm.AddRange(f.Pcm);
      var c = new XAudioFrame(); c.Seq = f.Seq; c.TxMs = f.TxMs; c.Rate = f.Rate; c.Codec = f.Codec; c.Rssi = f.Rssi; c.NBytes = f.NBytes; c.PcMs = f.PcMs;
      Frames.Add(c);
    }
  }
}

// ============================================================================
//  Board (USB serial or demo)
// ============================================================================
public class XBoard {
  public XLab Lab; public string Port = "", Model = "unknown", Nick = "";
  public volatile bool Gone;
  public Dictionary<string, object> Sta, Remote; public DateTime StaAt = DateTime.MinValue, RemoteAt = DateTime.MinValue;
  public double UsbRttMs = double.NaN;
  readonly LinkedList<string> log = new LinkedList<string>();
  // audio ring (last 60 s at up to 44.1 kHz) + live counters
  const int RING = 44100 * 60;
  readonly short[] ring = new short[RING]; long total; public volatile int Rate = 16000;
  readonly List<XRec> recs = new List<XRec>();
  readonly LinkedList<XAudioFrame> recent = new LinkedList<XAudioFrame>();   // last 10 s of frame info
  public long Frames; public DateTime LastAudioAt = DateTime.MinValue;

  public string Mac { get { string m = XJson.S(Sta, "mac"); return m; } }
  public string Role { get { return XJson.S(Sta, "role"); } }
  public string Fw { get { return XJson.S(Sta, "fw"); } }
  public string Link { get { return XJson.S(Sta, "link"); } }
  public bool Fresh { get { return Sta != null && (DateTime.Now - StaAt).TotalSeconds < 3.5; } }
  public bool RemoteFresh { get { return Remote != null && (DateTime.Now - RemoteAt).TotalSeconds < 4; } }

  public virtual bool Send(string line) { return false; }
  public virtual void Close() { Gone = true; }

  public void Log(string s) { lock (log) { log.AddLast(DateTime.Now.ToString("HH:mm:ss") + " " + s); while (log.Count > 20) log.RemoveFirst(); } }
  public List<string> LogLines() { lock (log) { return new List<string>(log); } }

  public void OnSta(string json) {
    var d = XJson.Obj(json); if (d == null) return;
    if (XJson.S(d, "relay") == "1") { Remote = d; RemoteAt = DateTime.Now; return; }
    Sta = d; StaAt = DateTime.Now;
    string m = XJson.S(d, "model"); if (m.Length > 0) Model = m;
    if (Lab != null) Nick = Lab.NickFor(Mac);
  }
  public void OnMsg(string m) { Log(m); }
  public void OnPong(string s) {
    string[] p = s.Trim().Split(' '); double t;
    if (p.Length >= 1 && double.TryParse(p[0], NumberStyles.Float, CultureInfo.InvariantCulture, out t)) UsbRttMs = Math.Round(XLab.NowMs - t, 2);
  }
  public void OnAudio(XAudioFrame f) {
    if (f == null || f.Pcm == null) return;
    if (double.IsNaN(f.PcMs) || f.PcMs == 0) f.PcMs = XLab.NowMs;
    lock (ring) {
      if (f.Rate != Rate) { Rate = f.Rate; }
      foreach (short v in f.Pcm) { ring[total % RING] = v; total++; }
      var info = new XAudioFrame(); info.Seq = f.Seq; info.Rssi = f.Rssi; info.NBytes = f.NBytes; info.PcMs = f.PcMs; info.Rate = f.Rate; info.Codec = f.Codec;
      recent.AddLast(info); while (recent.Count > 0 && f.PcMs - recent.First.Value.PcMs > 10000) recent.RemoveFirst();
    }
    Frames++; LastAudioAt = DateTime.Now;
    XRec[] rs; lock (recs) rs = recs.ToArray();
    foreach (XRec r in rs) r.Add(f);
  }
  public XRec StartRec() { var r = new XRec(); r.Rate = Rate; lock (recs) recs.Add(r); return r; }
  public void StopRec(XRec r) { if (r == null) return; lock (recs) recs.Remove(r); r.EndMs = XLab.NowMs; }
  public long Total { get { lock (ring) return total; } }
  public short[] Since(long since, int max, out long next) {
    lock (ring) {
      next = total;
      long from = Math.Max(since, total - max); from = Math.Max(from, total - RING); if (from < 0) from = 0;
      var x = new short[total - from];
      for (long i = from; i < total; i++) x[i - from] = ring[i % RING];
      return x;
    }
  }
  public List<XAudioFrame> RecentFrames(double ms) {
    lock (ring) { var l = new List<XAudioFrame>(); double now = XLab.NowMs; foreach (var f in recent) if (now - f.PcMs <= ms) l.Add(f); return l; }
  }
  public double KbpsNow() {
    var fr = RecentFrames(2000); if (fr.Count < 2) return 0; long b = 0; foreach (var f in fr) b += f.NBytes;
    return b * 8 / 1000.0 / 2.0;
  }
  public Dictionary<string, object> ToJson(string fwExpected) {
    var d = new Dictionary<string, object>();
    d["port"] = Port; d["model"] = Model; d["mac"] = Mac; d["nick"] = Nick; d["role"] = Role; d["fw"] = Fw;
    d["ok"] = Fresh && Fw == fwExpected;
    d["sta"] = Sta; d["remote"] = RemoteFresh ? Remote : null;
    d["log"] = LogLines();
    d["usbRttMs"] = XAnalysis.Num(UsbRttMs);
    var a = new Dictionary<string, object>();
    a["frames"] = Frames; a["rate"] = Rate; a["kbps"] = XAnalysis.Num(Math.Round(KbpsNow(), 1));
    a["live"] = (DateTime.Now - LastAudioAt).TotalSeconds < 1.5;
    d["audio"] = a;
    return d;
  }
}

// ============================================================================
//  USB serial board: frames XAUD / XSTA / XMSG / XPNG (magic + u32 LE length + payload)
// ============================================================================
public class XSerialBoard : XBoard {
  SerialPort sp; Thread th; volatile bool running; readonly object wl = new object();
  public XSerialBoard(XLab lab, string port) { Lab = lab; Port = port; }
  public void Start() { running = true; th = new Thread(Loop); th.IsBackground = true; th.Start(); }
  public override void Close() { running = false; Gone = true; try { if (sp != null) sp.Close(); } catch { } }
  public override bool Send(string line) {
    SerialPort s = sp;
    if (s == null || !s.IsOpen) { Log("send failed: port not open"); return false; }
    byte[] b = Encoding.UTF8.GetBytes(line + "\n");
    try { lock (wl) { s.BaseStream.Write(b, 0, b.Length); } return true; }
    catch (Exception e) { Log("send failed: " + e.Message.Trim()); return false; }
  }
  public static List<string> FindPorts() {
    var r = new List<string>();
    try {
      using (var q = new ManagementObjectSearcher("SELECT Name, PNPDeviceID FROM Win32_PnPEntity WHERE Name LIKE '%(COM%'")) {
        foreach (ManagementObject o in q.Get()) {
          string id = Convert.ToString(o["PNPDeviceID"]), name = Convert.ToString(o["Name"]);
          if (id.IndexOf("VID_303A", StringComparison.OrdinalIgnoreCase) >= 0 || id.IndexOf("VID_2886", StringComparison.OrdinalIgnoreCase) >= 0) {
            Match m = Regex.Match(name, @"\((COM\d+)\)");
            if (m.Success) r.Add(m.Groups[1].Value);
          }
        }
      }
    } catch { }
    return r;
  }
  static int Find(byte[] a, int from, int len) {
    for (int i = from; i + 3 < len; i++) {
      if (a[i] != 0x58) continue;
      byte b1 = a[i + 1], b2 = a[i + 2], b3 = a[i + 3];
      if ((b1 == 'A' && b2 == 'U' && b3 == 'D') || (b1 == 'S' && b2 == 'T' && b3 == 'A') ||
          (b1 == 'M' && b2 == 'S' && b3 == 'G') || (b1 == 'P' && b2 == 'N' && b3 == 'G')) return i;
    }
    return -1;
  }
  void Loop() {
    byte[] acc = new byte[1 << 20]; int len = 0; byte[] chunk = new byte[65536]; double lastPing = 0;
    while (running) {
      try {
        if (sp == null || !sp.IsOpen) {
          var s = new SerialPort(Port, 921600);
          s.DtrEnable = true; s.RtsEnable = false; s.ReadTimeout = 500; s.WriteTimeout = 1000; s.ReadBufferSize = 1 << 20;
          s.Open(); sp = s; len = 0; Log("opened " + Port);
          Send("get");
        }
        if (XLab.NowMs - lastPing > 3000) { lastPing = XLab.NowMs; Send("ping " + ((long)XLab.NowMs).ToString()); }
        int n;
        try { n = sp.BaseStream.Read(chunk, 0, chunk.Length); } catch (TimeoutException) { continue; }
        if (n <= 0) continue;
        if (len + n > acc.Length) len = 0;
        Buffer.BlockCopy(chunk, 0, acc, len, n); len += n;
        int pos = 0;
        while (true) {
          int m = Find(acc, pos, len);
          if (m < 0) { pos = Math.Max(pos, len - 3); break; }
          if (len - m < 8) { pos = m; break; }
          int L = acc[m + 4] | (acc[m + 5] << 8) | (acc[m + 6] << 16) | (acc[m + 7] << 24);
          char k = (char)acc[m + 1];
          int max = k == 'A' ? 65536 : k == 'S' ? 16000 : 2000;
          if (L < 1 || L > max) { pos = m + 1; continue; }
          if (len - m - 8 < L) { pos = m; break; }
          int d = m + 8;
          if (k == 'A') {
            XAudioFrame f = XPacket.ParseAudio(acc, d, L);
            if (f != null) { f.PcMs = XLab.NowMs; OnAudio(f); pos = d + L; } else pos = m + 1;
          } else if (k == 'S') {
            string j = Encoding.UTF8.GetString(acc, d, L);
            if (j.StartsWith("{") && j.EndsWith("}")) { OnSta(j); pos = d + L; } else pos = m + 1;
          } else if (k == 'P') { OnPong(Encoding.ASCII.GetString(acc, d, L)); pos = d + L; }
          else { OnMsg(Encoding.UTF8.GetString(acc, d, L)); pos = d + L; }
        }
        if (pos > 0) { Buffer.BlockCopy(acc, pos, acc, 0, len - pos); len -= pos; }
      } catch (Exception e) {
        if (!running) break;
        Log("port error: " + e.Message.Trim());
        try { if (sp != null) sp.Close(); } catch { }
        sp = null; Thread.Sleep(1000);
      }
    }
    try { if (sp != null) sp.Close(); } catch { }
  }
}

// ============================================================================
//  Demo: two fake boards (TX S3 Sense + RX S3) with the firmware's command set
// ============================================================================
public class XDemoBoard : XBoard {
  public XDemoWorld World; public string RoleNow = "tx", FwNow = "";
  public Dictionary<string, string> Cfg, Act; public string MacNow; public double UpAt = XLab.NowMs, OffUntil = 0;
  public long RxPkts, LostPkts, Clips; public double JitterMs, RttMs = -1; public int LastRssi;
  public override bool Send(string line) { if (Gone) return false; World.Cmd(this, line, false); return true; }
}

public class XDemoWorld {
  public static readonly string[] Keys = { "link", "rate", "codec", "frame_ms", "txpwr", "cpu", "gain", "wifi_ps", "ch", "ble_phy", "stream", "src", "radio", "sleep", "led" };
  static readonly string Defaults = "link=espnow,rate=16000,codec=pcm16,frame_ms=20,txpwr=20,cpu=240,gain=12,wifi_ps=none,ch=6,ble_phy=2m,stream=1,src=mic,radio=1,sleep=none,led=0";
  readonly XLab lab; public readonly List<XDemoBoard> Boards = new List<XDemoBoard>();
  public volatile string PcSignal = "none"; public double PcSignalAt = 0;
  public double DistanceM = 2;
  readonly Random rnd = new Random(5); readonly object l = new object();
  Thread th; volatile bool running; uint seq; double nextFrameMs, lastStaMs, phase, sampT; XAdpcmState adpcm = new XAdpcmState();
  double lastArrive = 0, jSum, jSq; int jN;

  public XDemoWorld(XLab lab) {
    this.lab = lab;
    Boards.Add(Make("DEMO1", "S3 Sense", "tx", "34:85:18:A1:00:01"));
    Boards.Add(Make("DEMO2", "S3", "rx", "34:85:18:A1:00:02"));
  }
  XDemoBoard Make(string port, string model, string role, string mac) {
    var b = new XDemoBoard(); b.Lab = lab; b.World = this; b.Port = port; b.Model = model; b.RoleNow = role; b.MacNow = mac; b.FwNow = lab.FwExpected;
    b.Cfg = Parse(Defaults); b.Act = Parse(Defaults);
    return b;
  }
  static Dictionary<string, string> Parse(string s) { var d = new Dictionary<string, string>(); foreach (string kv in s.Split(',')) { string[] p = kv.Split('='); d[p[0]] = p[1]; } return d; }
  public void Start() { running = true; th = new Thread(Loop); th.IsBackground = true; th.Start(); }
  public void Stop() { running = false; }
  XDemoBoard Tx { get { foreach (var b in Boards) if (b.RoleNow == "tx" && !Off(b)) return b; return null; } }
  XDemoBoard Rx { get { foreach (var b in Boards) if (b.RoleNow == "rx" && !Off(b)) return b; return null; } }
  bool Off(XDemoBoard b) { return XLab.NowMs < b.OffUntil; }

  static bool Valid(string k, string v) {
    int n; bool num = int.TryParse(v, out n);
    switch (k) {
      case "link": return Array.IndexOf(new[] { "usb", "udp", "tcp", "espnow", "ble" }, v) >= 0;
      case "rate": return Array.IndexOf(new[] { "8000", "16000", "22050", "32000", "44100" }, v) >= 0;
      case "codec": return Array.IndexOf(XCodec.Names, v) >= 0;
      case "frame_ms": return Array.IndexOf(new[] { "10", "20", "40", "60" }, v) >= 0;
      case "txpwr": return num && n >= 2 && n <= 20;
      case "cpu": return Array.IndexOf(new[] { "80", "160", "240" }, v) >= 0;
      case "gain": return num && n >= 0 && n <= 30;
      case "wifi_ps": return Array.IndexOf(new[] { "none", "min", "max" }, v) >= 0;
      case "ch": return num && n >= 1 && n <= 13;
      case "ble_phy": return v == "1m" || v == "2m";
      case "stream": case "radio": case "led": return v == "0" || v == "1";
      case "src": return v == "mic" || v == "tone" || v == "silence";
      case "sleep": return v == "none" || Regex.IsMatch(v, "^(light|deep):[0-9]{1,5}$");
    }
    return false;
  }
  bool Linked() {
    XDemoBoard t = Tx, r = Rx; if (t == null || r == null) return false;
    string lk = t.Act["link"];
    return lk != "usb" && t.Act["radio"] == "1" && r.Act["link"] == lk && (lk == "ble" || t.Act["ch"] == r.Act["ch"] || lk == "udp" || lk == "tcp");
  }
  double Rssi(XDemoBoard t) {
    double d = Math.Max(0.2, DistanceM);
    double r = -38 + (int.Parse(t.Act["txpwr"]) - 20) - 22 * Math.Log10(d) + (t.Act["link"] == "ble" ? -6 : 0);
    return r + (rnd.NextDouble() - 0.5) * 3;
  }

  public void Cmd(XDemoBoard b, string line, bool relayed) {
    if (Off(b)) return;
    string[] p = line.Trim().Split(new[] { ' ' }, 3);
    lock (l) {
      switch (p[0]) {
        case "get": break;
        case "set":
          if (p.Length < 3 || Array.IndexOf(Keys, p[1]) < 0 || !Valid(p[1], p[2])) { Msg(b, "bad set: " + line, relayed); return; }
          b.Cfg[p[1]] = p[2]; break;
        case "apply":
          foreach (var kv in b.Cfg) b.Act[kv.Key] = kv.Value;
          if (b.Act["sleep"] != "none") {
            int s = int.Parse(b.Act["sleep"].Split(':')[1]); b.OffUntil = XLab.NowMs + s * 1000.0;
            Msg(b, "sleeping " + b.Act["sleep"], relayed); b.Act["sleep"] = "none"; b.Cfg["sleep"] = "none"; return;
          }
          Msg(b, "applied", relayed); break;
        case "save": Msg(b, "saved", relayed); break;
        case "defaults": b.Cfg = Parse(Defaults); b.Act = Parse(Defaults); Msg(b, "defaults restored", relayed); break;
        case "role": if (p.Length > 1 && (p[1] == "tx" || p[1] == "rx")) b.RoleNow = p[1]; break;
        case "ping": if (p.Length > 1) b.OnPong(p[1] + " " + ((long)(XLab.NowMs - b.UpAt)).ToString()); return;
        case "reboot": b.UpAt = XLab.NowMs; b.OffUntil = XLab.NowMs + 1500; return;
        case "tx":
          if (b.RoleNow != "rx" || p.Length < 2) { Msg(b, "tx: not a dongle", false); return; }
          XDemoBoard t = Tx;
          if (t == null || !Linked()) { Msg(b, "tx: transmitter not connected", false); return; }
          string rest = line.Trim().Substring(3);
          Cmd(t, rest, true);
          return;
        case "demo":   // demo only: "demo dist <m>"
          double dm; if (p.Length > 2 && p[1] == "dist" && double.TryParse(p[2], NumberStyles.Float, CultureInfo.InvariantCulture, out dm)) DistanceM = dm;
          break;
        default: Msg(b, "unknown command: " + line, relayed); return;
      }
    }
    SendSta(b, relayed);
  }
  void Msg(XDemoBoard b, string m, bool relayed) { b.OnMsg(m); XDemoBoard r = Rx; if (relayed && r != null) r.OnMsg("tx: " + m); }

  string StaJson(XDemoBoard b, bool relay) {
    var d = new Dictionary<string, object>();
    XDemoBoard t = Tx, r = Rx; bool lk = Linked();
    d["role"] = b.RoleNow; d["fw"] = b.FwNow; d["mac"] = b.MacNow; d["link"] = b.Act["link"]; d["model"] = b.Model;
    var c = new Dictionary<string, object>(); foreach (var kv in b.Cfg) { int n; c[kv.Key] = int.TryParse(kv.Value, out n) ? (object)n : kv.Value; } d["cfg"] = c;
    d["rssi"] = b.LastRssi; d["rxPkts"] = b.RxPkts; d["lostPkts"] = b.LostPkts;
    d["kbps"] = Math.Round(b.KbpsNow(), 1); d["jitterMs"] = Math.Round(b.JitterMs, 2); d["rttMs"] = Math.Round(b.RttMs, 1);
    d["peer"] = b.Act["link"] == "usb" || b.Act["radio"] == "0" ? "none" : lk ? "connected" : "searching";
    d["peerMac"] = lk ? (b == t ? r.MacNow : t.MacNow) : "";
    int cpu = int.Parse(b.Act["cpu"]);
    d["cpuMhz"] = cpu; d["heap"] = 214000 - (b.Act["link"] == "ble" ? 60000 : b.Act["link"] == "usb" ? 0 : 45000) + rnd.Next(800);
    double up = (XLab.NowMs - b.UpAt) / 60000.0;
    d["tempC"] = Math.Round(31 + cpu / 30.0 + (b.Act["radio"] == "1" ? int.Parse(b.Act["txpwr"]) * 0.25 : 0) + Math.Min(6, up) + rnd.NextDouble() * 0.4, 1);
    d["upMs"] = (long)(XLab.NowMs - b.UpAt);
    d["txFw"] = b.RoleNow == "tx" ? b.FwNow : (lk ? t.FwNow : "");
    bool same = true; foreach (var kv in b.Cfg) { string av; if (!b.Act.TryGetValue(kv.Key, out av) || av != kv.Value) same = false; }
    d["clips"] = b.Clips; d["sendFails"] = 0; d["applied"] = same ? 1 : 0;
    if (relay) d["relay"] = 1;
    return XJson.Ser(d);
  }
  void SendSta(XDemoBoard b, bool relayed) {
    b.OnSta(StaJson(b, false));
    XDemoBoard r = Rx;
    if (relayed && r != null) r.OnSta(StaJson(b, true));
  }

  public void Flash(XDemoBoard b, string role, XFlash fl) {
    b.OffUntil = XLab.NowMs + 60000; b.Sta = null;
    for (int i = 0; i <= 100 && running; i += 5) { fl.Pct = i; if (i % 20 == 0) fl.Add("Writing at 0x" + (0x10000 + i * 0x3000).ToString("x8") + "... (" + i + " %)"); Thread.Sleep(120); }
    b.FwNow = lab.FwExpected; b.UpAt = XLab.NowMs; b.OffUntil = 0;
    Thread.Sleep(300);
    Cmd(b, "role " + role, false); Cmd(b, "save", false);
  }

  void Loop() {
    nextFrameMs = XLab.NowMs;
    while (running) {
      try {
        double now = XLab.NowMs;
        if (now - lastStaMs >= 1000) {
          lastStaMs = now;
          foreach (var b in Boards) if (!Off(b)) SendSta(b, false);
          XDemoBoard t0 = Tx, r0 = Rx; if (t0 != null && r0 != null && Linked()) r0.OnSta(StaJson(t0, true));
        }
        XDemoBoard t = Tx;
        if (t == null || t.Act["stream"] != "1" || (t.Act["link"] != "usb" && !Linked())) { Thread.Sleep(10); nextFrameMs = XLab.NowMs; continue; }
        int fms = int.Parse(t.Act["frame_ms"]);
        if (now < nextFrameMs) { Thread.Sleep(Math.Max(1, Math.Min(10, (int)(nextFrameMs - now)))); continue; }
        nextFrameMs += fms; if (XLab.NowMs - nextFrameMs > 500) nextFrameMs = XLab.NowMs;
        Frame(t, fms);
      } catch (Exception e) { lab.Note("demo: " + e.Message); Thread.Sleep(100); }
    }
  }

  double PcSample(double t) {          // what the PC speaker plays (as the mic hears it, before gain)
    string sig = PcSignal; double ts = t - PcSignalAt;
    if (ts < 0) return 0;
    double a = Math.Pow(10, -32 / 20.0);
    switch (sig) {
      case "tone1k": return a * Math.Sin(2 * Math.PI * 1000 * ts);
      case "sweep": { if (ts > 5) return 0; double k = Math.Log(80.0); double g = ts * 1000 < 60 ? 0.4 + 0.6 * Math.Min(1, ts / 2) : 1; double f = 100 * Math.Exp(ts / 5 * k); double roll = 1 / Math.Sqrt(1 + Math.Pow(f / 7000, 4)); return a * g * roll * Math.Sin(2 * Math.PI * 100 * 5 / k * (Math.Exp(ts / 5 * k) - 1)); }
      case "clicks": { double fr = ts - Math.Floor(ts); return fr < 0.001 ? 8 * a : 0; }
      case "speech": { double env = Math.Max(0, Math.Sin(2 * Math.PI * 2.5 * ts)) * (0.5 + 0.5 * Math.Sin(2 * Math.PI * 0.4 * ts)); return a * 1.5 * env * (Math.Sin(2 * Math.PI * 180 * ts) + 0.5 * Math.Sin(2 * Math.PI * 360 * ts) + 0.3 * (rnd.NextDouble() - 0.5)); }
    }
    return 0;
  }
  static readonly Dictionary<string, double> LinkLatency = new Dictionary<string, double> { { "usb", 4 }, { "espnow", 9 }, { "udp", 14 }, { "tcp", 28 }, { "ble", 35 } };

  void Frame(XDemoBoard t, int fms) {
    var a = t.Act; int rate = int.Parse(a["rate"]); int n = rate * fms / 1000; string lk = a["link"];
    double g = Math.Pow(10, int.Parse(a["gain"]) / 20.0), lat = LinkLatency[lk] / 1000.0;
    bool radioOn = a["radio"] == "1"; int txp = int.Parse(a["txpwr"]);
    double buzz = !radioOn ? 0 : Math.Pow(10, (lk == "usb" ? -88 : -84 + txp * 1.1) / 20);
    var x = new double[n]; double wall = XLab.NowMs / 1000.0 - fms / 1000.0;
    // continuous sample clock (wall clock per frame would tear the waveform at every frame edge)
    if (Math.Abs(sampT - wall) > 0.2) sampT = wall; double t0 = sampT; sampT += (double)n / rate;
    for (int i = 0; i < n; i++) {
      double ts = t0 + (double)i / rate;
      double bz = buzz * (Math.Sin(2 * Math.PI * 217 * ts) > 0 ? 1 : -1);
      double self = 0.00002 * (rnd.NextDouble() - 0.5) * 3.4;
      if (a["src"] == "tone") { x[i] = 0.2512 * Math.Sin(phase); phase += 2 * Math.PI * 1000 / rate; if (phase > 2 * Math.PI) phase -= 2 * Math.PI; }
      else if (a["src"] == "silence") x[i] = 0;
      else x[i] = g * (PcSample(ts - lat) + 0.0003 * (rnd.NextDouble() - 0.5) * 3.4 + bz + self);
    }
    short[] pcm = XSignal.ToPcm(x);
    long clips = XAnalysis.Clips(pcm); t.Clips += clips;
    int codec = XCodec.Id(a["codec"]);
    byte[] enc = codec == 3 ? XCodec.AdpcmEncodeBlock(pcm, 0, n, adpcm) : XCodec.Encode(codec, pcm);
    int flags = codec == 3 ? XCodec.AdpcmFlags(n) : 0;
    var f = new XAudioFrame(); f.Seq = seq++; f.TxMs = (uint)(XLab.NowMs - t.UpAt); f.Rate = rate; f.Codec = codec; f.Flags = flags; f.NBytes = enc.Length;
    f.Pcm = XCodec.Decode(codec, enc, 0, enc.Length, flags);
    if (lk == "usb") { f.Rssi = 0; f.PcMs = XLab.NowMs; t.OnAudio(f); return; }
    XDemoBoard r = Rx; if (r == null) return;
    double rssi = Rssi(t);
    double loss = Math.Max(0, Math.Min(0.95, (-rssi - 74) / 18.0)) + 0.002 + (a["wifi_ps"] == "max" ? 0.02 : 0);
    r.LastRssi = t.LastRssi = (int)Math.Round(rssi);
    double baseRtt = LinkLatency[lk] * 0.6 + (a["wifi_ps"] == "max" && (lk == "udp" || lk == "tcp") ? 40 : 0);
    r.RttMs = Math.Round(baseRtt + rnd.NextDouble() * 3 + Math.Max(0, -rssi - 70) * 0.3, 1);
    if (rnd.NextDouble() < loss) { r.LostPkts++; return; }
    r.RxPkts++;
    double jit = (rnd.NextDouble() + rnd.NextDouble()) * (1 + Math.Max(0, -rssi - 65) * 0.15) + (lk == "ble" ? 3 * rnd.NextDouble() : 0);
    f.Rssi = r.LastRssi; f.PcMs = XLab.NowMs + jit;
    if (lastArrive > 0) { double d = f.PcMs - lastArrive - fms; jSum += d; jSq += d * d; jN++; if (jN > 50) { r.JitterMs = Math.Sqrt(Math.Max(0, jSq / jN - (jSum / jN) * (jSum / jN))); jN = 0; jSum = 0; jSq = 0; } }
    lastArrive = f.PcMs;
    r.OnAudio(f);
  }
}

// ============================================================================
//  Flash job (arduino-cli upload of the prebuilt firmware)
// ============================================================================
public class XFlash {
  public string Port = "", Role = "", Err = ""; public volatile int Pct; public volatile bool Done, Ok;
  readonly List<string> log = new List<string>();
  public void Add(string s) { lock (log) { log.Add(s); if (log.Count > 200) log.RemoveAt(0); } }
  public Dictionary<string, object> ToJson() {
    var d = new Dictionary<string, object>();
    d["port"] = Port; d["role"] = Role; d["pct"] = Pct; d["done"] = Done; d["ok"] = Ok; d["err"] = Err;
    lock (log) { d["log"] = log.Count > 40 ? log.GetRange(log.Count - 40, 40) : new List<string>(log); }
    return d;
  }
}

// ============================================================================
//  Lab hub: boards, run engine, results, live, flash
// ============================================================================
public class XLab {
  static readonly Stopwatch clock = Stopwatch.StartNew();
  public static double NowMs { get { return clock.Elapsed.TotalMilliseconds; } }
  public static readonly CultureInfo IC = CultureInfo.InvariantCulture;

  public string Html = "", CatalogJson = "{\"stages\":[],\"tests\":[]}", Version = "0", FwExpected = "", ResultsDir = "";
  public string Cli = "", Fqbn = "", BuildDir = "", SketchDir = "";
  public bool Demo; public int HttpPort; public int SettleMs = 2000;
  public volatile bool QuitRequested;
  public XDemoWorld World;
  readonly Dictionary<string, XBoard> boards = new Dictionary<string, XBoard>();
  readonly HashSet<string> flashing = new HashSet<string>();
  public XFlash Flash;
  volatile bool shutdown; Thread scan;
  readonly object fileLock = new object();
  public volatile string LastNote = "";

  public void Note(string s) { LastNote = s; }
  public List<XBoard> Boards() { lock (boards) { var l = new List<XBoard>(boards.Values); l.Sort(delegate(XBoard a, XBoard b) { return string.Compare(a.Port, b.Port, StringComparison.Ordinal); }); return l; } }
  public XBoard ByPort(string p) { lock (boards) { XBoard b; return boards.TryGetValue(p ?? "", out b) ? b : null; } }

  public void Start() {
    Directory.CreateDirectory(ResultsDir);
    LoadNicks();
    if (Demo) {
      World = new XDemoWorld(this);
      lock (boards) foreach (var b in World.Boards) boards[b.Port] = b;
      World.Start();
    } else { scan = new Thread(ScanLoop); scan.IsBackground = true; scan.Start(); }
  }
  void ScanLoop() {
    while (!shutdown) {
      try {
        List<string> ports = XSerialBoard.FindPorts();
        lock (boards) {
          foreach (string p in ports) if (!boards.ContainsKey(p) && !flashing.Contains(p)) { var b = new XSerialBoard(this, p); boards[p] = b; b.Start(); }
          foreach (string p in new List<string>(boards.Keys)) if (!ports.Contains(p) && !flashing.Contains(p)) { boards[p].Close(); boards.Remove(p); }
        }
      } catch (Exception e) { Note("scan: " + e.Message); }
      for (int i = 0; i < 20 && !shutdown; i++) Thread.Sleep(100);
    }
  }
  public void Shutdown() {
    shutdown = true;
    StopRun(); StopLiveRec();
    if (World != null) World.Stop();
    foreach (var b in Boards()) b.Close();
  }

  // ---- nicknames by MAC (results/boards.json) ----
  Dictionary<string, object> nicks = new Dictionary<string, object>();
  string NickFile { get { return Path.Combine(ResultsDir, "boards.json"); } }
  void LoadNicks() { try { if (File.Exists(NickFile)) nicks = XJson.Obj(File.ReadAllText(NickFile, Encoding.UTF8)) ?? nicks; } catch { } }
  public string NickFor(string mac) { lock (nicks) { object v; return mac != null && nicks.TryGetValue(mac, out v) ? Convert.ToString(v) : ""; } }
  public bool SetNick(string mac, string nick) {
    if (string.IsNullOrEmpty(mac) || mac.Length > 40) return false;
    nick = (nick ?? "").Trim(); if (nick.Length > 40) nick = nick.Substring(0, 40);
    lock (nicks) { if (nick.Length == 0) nicks.Remove(mac); else nicks[mac] = nick; lock (fileLock) File.WriteAllText(NickFile, XJson.Ser(nicks), new UTF8Encoding(false)); }
    foreach (var b in Boards()) if (b.Mac == mac) b.Nick = nick;
    return true;
  }

  // ---- which board is what ----
  public XBoard TxBoard() { foreach (var b in Boards()) if (b.Fresh && b.Role == "tx") return b; return null; }
  public XBoard RxBoard() { foreach (var b in Boards()) if (b.Fresh && b.Role == "rx") return b; return null; }
  public string CurrentLink() {
    XBoard t = TxBoard(), r = RxBoard();
    if (t != null) return t.Link;
    if (r != null && r.RemoteFresh) return XJson.S(r.Remote, "link");
    if (r != null) return r.Link;
    return "";
  }
  public XBoard AudioBoard() {
    string lk = CurrentLink(); XBoard b = lk == "usb" ? TxBoard() : RxBoard();
    if (b != null) return b;
    XBoard best = null; foreach (var x in Boards()) if (best == null || x.LastAudioAt > best.LastAudioAt) best = x;
    return best;
  }
  // a command for the transmitter: direct when it is on USB (most reliable), else relayed by the dongle
  public bool SendTx(string line) {
    XBoard t = TxBoard(), r = RxBoard();
    if (t != null) return t.Send(line);
    if (r != null) return r.Send("tx " + line);
    return false;
  }
  Dictionary<string, object> TxSta() { XBoard t = TxBoard(); if (t != null) return t.Sta; XBoard r = RxBoard(); return r != null && r.RemoteFresh ? r.Remote : null; }

  // ---- state ----
  public string StateJson() {
    var d = new Dictionary<string, object>();
    d["version"] = Version; d["fwExpected"] = FwExpected; d["demo"] = Demo; d["port"] = HttpPort; d["resultsDir"] = ResultsDir;
    var bl = new List<object>(); foreach (var b in Boards()) bl.Add(b.ToJson(FwExpected)); d["boards"] = bl;
    d["link"] = CurrentLink();
    XBoard t = TxBoard(), r = RxBoard();
    d["tx"] = t != null ? t.Port : (r != null && r.RemoteFresh ? "radio" : null);
    d["rx"] = r != null ? r.Port : null;
    d["run"] = RunState();
    d["live"] = LiveState();
    d["flash"] = Flash == null ? null : Flash.ToJson();
    d["note"] = LastNote;
    d["units"] = Units;
    return XJson.Ser(d);
  }

  public static readonly Dictionary<string, string> Units = new Dictionary<string, string> {
    { "level_dbfs", "dBFS" }, { "peak_dbfs", "dBFS" }, { "floor_dbfs", "dBFS" }, { "snr_db", "dB" }, { "thd_pct", "%" },
    { "dc", "LSB" }, { "clip", "samples" }, { "kbps", "kbps" }, { "loss_pct", "%" }, { "lost", "frames" }, { "frames", "frames" },
    { "dropouts", "count" }, { "dropout_max_ms", "ms" }, { "jitter_ms", "ms" }, { "rssi_avg", "dBm" }, { "rssi_min", "dBm" },
    { "rtt_ms", "ms" }, { "temp_c", "C" }, { "heap", "bytes" }, { "latency_ms", "ms" }, { "fr", "dB re 1 kHz" }, { "seconds", "s" } };

  // ---- flash ----
  public string StartFlash(string port, string role) {
    if (role != "tx" && role != "rx") return "role must be tx or rx";
    if (Flash != null && !Flash.Done) return "a flash is already running";
    XBoard b = ByPort(port); if (b == null) return "no board on " + port;
    var fl = new XFlash(); fl.Port = port; fl.Role = role; Flash = fl;
    var th = new Thread(delegate() {
      try {
        if (Demo) { World.Flash((XDemoBoard)b, role, fl); fl.Ok = true; fl.Add("done"); return; }
        if (!Directory.Exists(BuildDir) || Directory.GetFiles(BuildDir, "*.bin").Length == 0) throw new Exception("firmware is not built yet - run the bat with option 1 (build) first");
        lock (boards) { flashing.Add(port); b.Close(); boards.Remove(port); }
        Thread.Sleep(800);
        var psi = new ProcessStartInfo(Cli, "upload -p " + port + " --fqbn " + Fqbn + " --input-dir \"" + BuildDir + "\" \"" + SketchDir + "\"");
        psi.UseShellExecute = false; psi.RedirectStandardOutput = true; psi.RedirectStandardError = true; psi.CreateNoWindow = true;
        var pr = new Process(); pr.StartInfo = psi;
        DataReceivedEventHandler h = delegate(object s, DataReceivedEventArgs e) {
          if (e.Data == null) return; fl.Add(e.Data);
          Match m = Regex.Match(e.Data, @"\((\d+)\s*%\)"); if (m.Success) fl.Pct = int.Parse(m.Groups[1].Value);
        };
        pr.OutputDataReceived += h; pr.ErrorDataReceived += h;
        pr.Start(); pr.BeginOutputReadLine(); pr.BeginErrorReadLine();
        if (!pr.WaitForExit(240000)) { try { pr.Kill(); } catch { } throw new Exception("upload timed out"); }
        pr.WaitForExit();
        if (pr.ExitCode != 0) throw new Exception("arduino-cli upload failed (exit " + pr.ExitCode + ") - hold BOOT, replug, try again");
        fl.Pct = 100; fl.Add("uploaded, waiting for the board to restart");
        lock (boards) flashing.Remove(port);
        XBoard nb = null;
        for (int i = 0; i < 100 && nb == null; i++) { Thread.Sleep(200); XBoard c = ByPort(port); if (c != null && c.Fresh) nb = c; }
        if (nb == null) throw new Exception("board did not come back on " + port + " - press RESET");
        nb.Send("role " + role); Thread.Sleep(200); nb.Send("save"); Thread.Sleep(200); nb.Send("get");
        fl.Ok = true; fl.Add("role " + role + " saved");
      } catch (Exception e) { fl.Err = e.Message; fl.Add("ERROR: " + e.Message); }
      finally { lock (boards) flashing.Remove(port); fl.Done = true; }
    });
    th.IsBackground = true; th.Start();
    return "";
  }

  // ---- catalog ----
  public Dictionary<string, object> FindTest(string id) {
    var cat = XJson.Obj(CatalogJson); if (cat == null) return null;
    var tests = cat.ContainsKey("tests") ? cat["tests"] as object[] : null; if (tests == null) return null;
    foreach (object o in tests) { var t = o as Dictionary<string, object>; if (t != null && XJson.S(t, "id") == id) return t; }
    return null;
  }

  // ---- run engine ----
  volatile bool stopReq; Thread runTh;
  public Dictionary<string, object> Run;     // the run.json object being written
  public volatile string RunPhase = "", RunMsg = ""; public volatile int RunStep; double phaseEndsMs;
  static readonly Regex IdRx = new Regex(@"^[A-Za-z0-9_.\-]{1,80}$");
  public bool Running { get { Thread t = runTh; return t != null && t.IsAlive; } }

  public string StartRun(string testId, double stepOverride) {
    if (Running) return "a test is already running";
    if (!IdRx.IsMatch(testId ?? "")) return "bad test id";
    var test = FindTest(testId); if (test == null) return "unknown test " + testId;
    stopReq = false;
    DateTime now = DateTime.Now;
    string rel = now.ToString("yyyy-MM-dd", IC) + "/" + testId + "-" + now.ToString("HHmmss", IC);
    string dir = Path.Combine(ResultsDir, rel.Replace('/', Path.DirectorySeparatorChar));
    for (int i = 2; Directory.Exists(dir); i++) { rel = now.ToString("yyyy-MM-dd", IC) + "/" + testId + "-" + now.ToString("HHmmss", IC) + "-" + i; dir = Path.Combine(ResultsDir, rel.Replace('/', Path.DirectorySeparatorChar)); }
    Directory.CreateDirectory(dir);
    var run = new Dictionary<string, object>();
    run["id"] = rel; run["testId"] = testId; run["title"] = XJson.S(test, "title"); run["stage"] = test.ContainsKey("stage") ? test["stage"] : null;
    run["started"] = now.ToString("yyyy-MM-ddTHH:mm:ss", IC); run["ended"] = null; run["state"] = "running";
    run["params"] = test.ContainsKey("params") ? test["params"] : new Dictionary<string, object>();
    run["sweep"] = test.ContainsKey("sweep") ? test["sweep"] : null;
    run["manual_sweep"] = test.ContainsKey("manual_sweep") ? test["manual_sweep"] : null;
    run["signal"] = XJson.S(test, "signal");
    double stepS = XJson.D(test, "step_s"); if (double.IsNaN(stepS) || stepS <= 0) stepS = 10; if (stepOverride > 0) stepS = stepOverride;
    run["step_s"] = stepS; run["notes"] = ""; run["boards"] = BoardsInfo(); run["steps"] = new List<object>();
    Run = run; RunStep = 0; RunPhase = "start"; RunMsg = "";
    runTh = new Thread(delegate() { RunLoop(run, dir, test); }); runTh.IsBackground = true; runTh.Start();
    return "";
  }
  volatile bool nextReq;
  public bool Next() { if (!Running || RunPhase != "wait") return false; nextReq = true; return true; }
  public void StopRun() { stopReq = true; Thread t = runTh; if (t != null) t.Join(5000); }
  Dictionary<string, object> BoardsInfo() {
    var d = new Dictionary<string, object>();
    XBoard t = TxBoard(), r = RxBoard();
    foreach (var p in new[] { new KeyValuePair<string, XBoard>("tx", t), new KeyValuePair<string, XBoard>("rx", r) }) {
      if (p.Value == null) { d[p.Key] = null; continue; }
      var b = new Dictionary<string, object>(); b["port"] = p.Value.Port; b["mac"] = p.Value.Mac; b["nick"] = p.Value.Nick; b["fw"] = p.Value.Fw; b["model"] = p.Value.Model;
      d[p.Key] = b;
    }
    if (t == null && r != null && r.RemoteFresh) {
      var b = new Dictionary<string, object>(); b["port"] = "radio"; b["mac"] = XJson.S(r.Remote, "mac"); b["nick"] = NickFor(XJson.S(r.Remote, "mac")); b["fw"] = XJson.S(r.Remote, "fw"); b["model"] = "unknown";
      d["tx"] = b;
    }
    return d;
  }
  bool Sleep(double ms) { double end = NowMs + ms; phaseEndsMs = end; while (NowMs < end) { if (stopReq || shutdown) return false; Thread.Sleep(50); } return true; }
  public void SaveRun(Dictionary<string, object> run) {
    string dir = Path.Combine(ResultsDir, Convert.ToString(run["id"]).Replace('/', Path.DirectorySeparatorChar));
    lock (fileLock) File.WriteAllText(Path.Combine(dir, "run.json"), XJson.Ser(run), new UTF8Encoding(false));
  }

  // every step sends the full config (spec defaults + test params + sweep value): tests never inherit state
  public static readonly string DefaultCfg = "link=espnow,rate=16000,codec=pcm16,frame_ms=20,txpwr=20,cpu=240,gain=12,wifi_ps=none,ch=6,ble_phy=2m,stream=1,src=mic,radio=1,sleep=none,led=0";
  public static Dictionary<string, object> Defaults() {
    var d = new Dictionary<string, object>();
    foreach (string kv in DefaultCfg.Split(',')) { string[] p = kv.Split('='); int n; d[p[0]] = int.TryParse(p[1], out n) ? (object)n : p[1]; }
    return d;
  }
  void ApplyConfig(Dictionary<string, object> cfg) {
    string cur = CurrentLink(); string want = cfg.ContainsKey("link") ? XJson.Val(cfg["link"]) : cur;
    XBoard t = TxBoard(), r = RxBoard();
    if (t != null) {                       // transmitter on USB: everything direct, link last
      foreach (var kv in cfg) if (kv.Key != "link") t.Send("set " + kv.Key + " " + XJson.Val(kv.Value));
      t.Send("set link " + want); t.Send("apply");
    } else if (r != null) {                // relayed: coordinated link switch first (dongle follows), then the rest
      if (want != cur && want.Length > 0) {
        r.Send("tx set link " + want); r.Send("tx apply");
        Thread.Sleep(1000);
      }
      foreach (var kv in cfg) if (kv.Key != "link") r.Send("tx set " + kv.Key + " " + XJson.Val(kv.Value));
      r.Send("tx apply");
    }
    if (r != null && want != "usb") {      // dongle matches link / channel / BLE PHY
      r.Send("set link " + want);
      foreach (string k in new[] { "ch", "ble_phy" }) if (cfg.ContainsKey(k)) r.Send("set " + k + " " + XJson.Val(cfg[k]));
      r.Send("apply");
    }
    if (want != cur) Sleep(1500);          // let the radio link come up before settling
  }

  void RunLoop(Dictionary<string, object> run, string dir, Dictionary<string, object> test) {
    try {
      var pars = run["params"] as Dictionary<string, object> ?? new Dictionary<string, object>();
      var sweep = run["sweep"] as Dictionary<string, object>;
      var values = new List<object>(); string skey = null;
      if (sweep != null && sweep.ContainsKey("values") && sweep["values"] is object[]) { skey = XJson.S(sweep, "key"); values.AddRange((object[])sweep["values"]); }
      if (values.Count == 0) values.Add(null);
      var ms = run["manual_sweep"] as Dictionary<string, object>; string mkey = null; var mvals = new List<object>();
      if (ms != null && ms["values"] is object[] && Array.IndexOf(ManualKeys, XJson.S(ms, "field")) >= 0) { mkey = XJson.S(ms, "field"); mvals.AddRange((object[])ms["values"]); }
      if (mvals.Count == 0) { mkey = null; mvals.Add(null); }
      string signal = XJson.S(run, "signal"); double stepS = Convert.ToDouble(run["step_s"], IC);
      var steps = (List<object>)run["steps"];
      int total = mvals.Count * values.Count;
      for (int i = 0; i < total && !stopReq; i++) {
        int mi = i / values.Count, si = i % values.Count;
        RunStep = i + 1;
        if (mkey != null && si == 0) {     // hand-set condition: wait for the owner (POST /api/next)
          nextReq = false; RunPhase = "wait"; RunMsg = mkey + " = " + XJson.Val(mvals[mi]);
          if (Demo && mkey == "distance_m") { double dm; if (double.TryParse(XJson.Val(mvals[mi]), NumberStyles.Float, IC, out dm)) World.DistanceM = dm; }
          while (!nextReq && !stopReq && !shutdown) Thread.Sleep(50);
          RunMsg = "";
          if (stopReq || shutdown) break;
        }
        var cfg = Defaults();
        foreach (var kv in pars) cfg[kv.Key] = kv.Value;
        if (skey != null) cfg[skey] = values[si];
        var st = new Dictionary<string, object>();
        st["n"] = i + 1; st["key"] = skey; st["value"] = values[si];
        st["manualKey"] = mkey; st["manualValue"] = mvals[mi]; st["cfg"] = cfg; st["wav"] = null; st["rate"] = null;
        st["metrics"] = null; st["manual"] = new Dictionary<string, object>(); if (mkey != null) ((Dictionary<string, object>)st["manual"])[mkey] = mvals[mi]; st["time"] = DateTime.Now.ToString("yyyy-MM-ddTHH:mm:ss", IC); st["err"] = "";
        st["link"] = cfg.ContainsKey("link") ? XJson.Val(cfg["link"]) : CurrentLink();
        lock (run) steps.Add(st);
        st["warn"] = "";
        if (XJson.Val(cfg.ContainsKey("radio") ? cfg["radio"] : "1") == "0" && TxBoard() == null)
          st["warn"] = "radio 0 sent over the radio is reverted by the transmitter after 10 s - connect the transmitter by USB for this step";
        RunPhase = "config"; ApplyConfig(cfg);
        RunPhase = "settle"; if (!Sleep(SettleMs)) { st["err"] = "stopped"; break; }
        XBoard ab = AudioBoard();
        if (ab == null) { st["err"] = "no board with audio"; SaveRun(run); continue; }
        string src = cfg.ContainsKey("src") ? XJson.Val(cfg["src"]) : XJson.S(XJson.Sub(TxSta(), "cfg"), "src");
        RunPhase = "record";
        var samples = new List<Dictionary<string, object>>();
        XRec rec = ab.StartRec();
        double playAt = NowMs; SoundPlayer sp = Play(signal, stepS);
        double end = NowMs + stepS * 1000, nextSample = 0; phaseEndsMs = end;
        while (NowMs < end && !stopReq && !shutdown) {
          if (NowMs >= nextSample) { nextSample = NowMs + 500; var s = new Dictionary<string, object>(); s["rx"] = RxBoard() != null ? RxBoard().Sta : null; s["tx"] = TxSta(); samples.Add(s); }
          Thread.Sleep(50);
        }
        ab.StopRec(rec);
        if (sp != null) { try { sp.Stop(); sp.Dispose(); } catch { } }
        if (Demo) World.PcSignal = "none";
        RunPhase = "analyse";
        short[] pcm; lock (rec) pcm = rec.Pcm.ToArray();
        int rate = rec.Rate > 0 ? rec.Rate : ab.Rate;
        string wav = "step-" + (i + 1) + ".wav";
        XWav.Write(Path.Combine(dir, wav), pcm, rate);
        st["wav"] = wav; st["rate"] = rate; st["board"] = ab.Port;
        st["metrics"] = Metrics(rec, pcm, rate, src == "tone" ? "tone" : src == "silence" ? "silence" : signal, samples, playAt, cfg);
        if (pcm.Length == 0) st["err"] = "no audio arrived";
        if (stopReq) st["err"] = "stopped";
        SaveRun(run);
      }
      run["state"] = stopReq ? "stopped" : "done";
    } catch (Exception e) { run["state"] = "error"; RunMsg = e.Message; run["err"] = e.Message; }
    finally {
      if (Demo && World != null) World.PcSignal = "none";
      run["ended"] = DateTime.Now.ToString("yyyy-MM-ddTHH:mm:ss", IC); RunPhase = "";
      try { SaveRun(run); } catch { }
    }
  }

  SoundPlayer Play(string signal, double secs) {
    if (Demo) { World.PcSignalAt = NowMs / 1000.0; World.PcSignal = signal; return null; }
    double[] x = XSignal.ByName(signal, 44100, secs); if (x == null) return null;
    try { var sp = new SoundPlayer(new MemoryStream(XWav.Bytes(XSignal.ToPcm(x), 44100))); sp.Play(); return sp; } catch (Exception e) { Note("sound: " + e.Message); return null; }
  }

  static double Avg(List<double> l) { if (l.Count == 0) return double.NaN; double s = 0; foreach (double v in l) s += v; return s / l.Count; }
  static double Min(List<double> l) { if (l.Count == 0) return double.NaN; double m = double.MaxValue; foreach (double v in l) m = Math.Min(m, v); return m; }

  public Dictionary<string, object> Metrics(XRec rec, short[] pcm, int rate, string signal, List<Dictionary<string, object>> samples, double playAt, Dictionary<string, object> cfg) {
    var m = XAnalysis.Analyze(pcm, rate, signal);
    List<XAudioFrame> fr; List<int> offs; lock (rec) { fr = new List<XAudioFrame>(rec.Frames); offs = new List<int>(rec.Offsets); }
    double dur = ((double.IsNaN(rec.EndMs) ? NowMs : rec.EndMs) - rec.StartMs) / 1000.0;
    long bytes = 0; foreach (var f in fr) bytes += f.NBytes;
    m["frames"] = fr.Count;
    m["kbps"] = fr.Count == 0 ? null : XAnalysis.Num(bytes * 8 / 1000.0 / Math.Max(0.1, dur));
    double frameMs = fr.Count > 0 && fr[0].Rate > 0 && offs.Count > 1 ? (offs[1] - offs[0]) * 1000.0 / fr[0].Rate : 20;
    long lost = 0; int drops = 0; double dropMax = 0; var iat = new List<double>(); var rs = new List<double>();
    for (int i = 0; i < fr.Count; i++) {
      if (fr[i].Rssi != 0) rs.Add(fr[i].Rssi);
      if (i == 0) continue;
      long gap = (long)fr[i].Seq - (long)fr[i - 1].Seq - 1;
      double dt = fr[i].PcMs - fr[i - 1].PcMs; iat.Add(dt);
      bool stall = dt > Math.Max(100, 4 * frameMs);
      if (gap > 0 && gap < 100000) { lost += gap; }
      if ((gap > 0 && gap < 100000) || stall) { drops++; dropMax = Math.Max(dropMax, Math.Max(gap > 0 ? (gap + 1) * frameMs : 0, dt)); }
    }
    m["loss_pct"] = fr.Count == 0 ? null : XAnalysis.Num(100.0 * lost / (lost + fr.Count));
    m["lost"] = lost;
    m["dropouts"] = fr.Count == 0 ? null : (object)drops;
    m["dropout_max_ms"] = fr.Count == 0 ? null : XAnalysis.Num(dropMax);
    double mean = Avg(iat), sd = double.NaN;
    if (iat.Count > 1) { double s = 0; foreach (double v in iat) s += (v - mean) * (v - mean); sd = Math.Sqrt(s / (iat.Count - 1)); }
    m["jitter_ms"] = XAnalysis.Num(sd);
    var staR = new List<double>(); var rtt = new List<double>(); var temp = new List<double>(); var heap = new List<double>();
    foreach (var s in samples) {
      var rx = s["rx"] as Dictionary<string, object>; var tx = s["tx"] as Dictionary<string, object>;
      double v = XJson.D(rx, "rssi"); if (!double.IsNaN(v) && v != 0) staR.Add(v);
      v = XJson.D(rx, "rttMs"); if (!double.IsNaN(v) && v > 0) rtt.Add(v);
      v = XJson.D(tx, "tempC"); if (!double.IsNaN(v)) temp.Add(v);
      v = XJson.D(tx, "heap"); if (!double.IsNaN(v)) heap.Add(v);
    }
    if (rs.Count == 0) rs = staR;
    m["rssi_avg"] = XAnalysis.Num(Avg(rs)); m["rssi_min"] = XAnalysis.Num(Min(rs));
    m["rtt_ms"] = XAnalysis.Num(Avg(rtt));
    m["temp_c"] = XAnalysis.Num(Avg(temp)); m["heap"] = XAnalysis.Num(Min(heap));
    m["latency_ms"] = null;
    if (signal == "clicks" && fr.Count > 0) {
      var lat = new List<double>();
      foreach (int on in XAnalysis.ClickOnsets(pcm, rate)) {
        int fi = offs.BinarySearch(on); if (fi < 0) fi = ~fi - 1; if (fi < 0) continue;
        double arrive = fr[fi].PcMs; double since = arrive - playAt; double emitted = playAt + Math.Floor(since / 1000.0) * 1000.0;
        double l = arrive - emitted; if (l >= 0 && l < 900) lat.Add(l);
      }
      m["latency_ms"] = XAnalysis.Num(Avg(lat));
    }
    return m;
  }

  public Dictionary<string, object> RunState() {
    var run = Run; if (run == null) return null;
    var d = new Dictionary<string, object>();
    d["id"] = run["id"]; d["testId"] = run["testId"]; d["title"] = run["title"]; d["state"] = run["state"];
    d["step"] = RunStep; var sw = run["sweep"] as Dictionary<string, object>; var ms = run.ContainsKey("manual_sweep") ? run["manual_sweep"] as Dictionary<string, object> : null;
    d["steps"] = (sw != null && sw["values"] is object[] ? Math.Max(1, ((object[])sw["values"]).Length) : 1) * (ms != null && ms["values"] is object[] ? Math.Max(1, ((object[])ms["values"]).Length) : 1);
    d["phase"] = RunPhase; d["secsLeft"] = RunPhase == "settle" || RunPhase == "record" ? Math.Max(0, Math.Round((phaseEndsMs - NowMs) / 1000, 1)) : 0;
    d["msg"] = RunMsg;
    return d;
  }

  // ---- results ----
  static readonly Regex RunIdRx = new Regex(@"^\d{4}-\d{2}-\d{2}/[A-Za-z0-9_.\-]{1,100}$");
  public string RunDir(string id) {
    if (id == null || !RunIdRx.IsMatch(id) || id.Contains("..")) return null;
    string d = Path.GetFullPath(Path.Combine(ResultsDir, id.Replace('/', Path.DirectorySeparatorChar)));
    return d.StartsWith(Path.GetFullPath(ResultsDir), StringComparison.OrdinalIgnoreCase) && Directory.Exists(d) ? d : null;
  }
  public Dictionary<string, object> LoadRun(string id) {
    var cur = Run; if (cur != null && Convert.ToString(cur["id"]) == id) return cur;
    string d = RunDir(id); if (d == null || !File.Exists(Path.Combine(d, "run.json"))) return null;
    return XJson.Obj(File.ReadAllText(Path.Combine(d, "run.json"), Encoding.UTF8));
  }
  public List<object> AllRuns() {
    var l = new List<object>();
    if (!Directory.Exists(ResultsDir)) return l;
    var files = new List<string>();
    foreach (string day in Directory.GetDirectories(ResultsDir)) foreach (string rd in Directory.GetDirectories(day)) { string f = Path.Combine(rd, "run.json"); if (File.Exists(f)) files.Add(f); }
    files.Sort(); files.Reverse();
    var cur = Run; string curId = cur == null ? null : Convert.ToString(cur["id"]);
    foreach (string f in files) {
      try {
        Dictionary<string, object> r;
        lock (fileLock) r = XJson.Obj(File.ReadAllText(f, Encoding.UTF8));
        if (r == null) continue;
        if (curId != null && Convert.ToString(r["id"]) == curId) { lock (cur) l.Add(XJson.Obj(XJson.Ser(cur))); } else l.Add(r);
      } catch { }
    }
    return l;
  }
  static readonly string[] ManualKeys = { "mA_avg", "mA_peak", "uA_sleep", "V", "V_sag", "distance_m", "obstacle", "rating", "notes" };
  public string SaveStep(string id, int step, Dictionary<string, object> fields) {
    var run = LoadRun(id); if (run == null) return "unknown run";
    if (fields == null) return "no fields";
    lock (run) {
      if (step == 0) { if (fields.ContainsKey("notes")) run["notes"] = Convert.ToString(fields["notes"]); }
      else {
        var steps = run["steps"] as IList; if (steps == null || step < 1 || step > steps.Count) return "bad step";
        var st = (Dictionary<string, object>)steps[step - 1];
        var man = st["manual"] as Dictionary<string, object>; if (man == null) { man = new Dictionary<string, object>(); st["manual"] = man; }
        foreach (var kv in fields) {
          if (Array.IndexOf(ManualKeys, kv.Key) < 0) return "unknown field " + kv.Key;
          object v = kv.Value; string sv = Convert.ToString(v, IC);
          if (sv != null && sv.Length > 2000) return "field too long";
          if (kv.Key == "rating") { double r; if (sv != "" && (!double.TryParse(sv, NumberStyles.Float, IC, out r) || r < 1 || r > 5)) return "rating must be 1-5"; }
          if (v == null || sv == "") man.Remove(kv.Key); else man[kv.Key] = v;
          if (Demo && kv.Key == "distance_m") { double dm; if (double.TryParse(sv, NumberStyles.Float, IC, out dm)) World.DistanceM = dm; }
        }
      }
      SaveRun(run);
    }
    return "";
  }
  string DoneFile { get { return Path.Combine(ResultsDir, "done.json"); } }
  public Dictionary<string, object> DoneMarks() { lock (fileLock) { try { if (File.Exists(DoneFile)) return XJson.Obj(File.ReadAllText(DoneFile, Encoding.UTF8)) ?? new Dictionary<string, object>(); } catch { } } return new Dictionary<string, object>(); }
  public bool SetDone(string testId, bool done) {
    if (!IdRx.IsMatch(testId ?? "")) return false;
    var d = DoneMarks(); if (done) d[testId] = true; else d.Remove(testId);
    lock (fileLock) File.WriteAllText(DoneFile, XJson.Ser(d), new UTF8Encoding(false));
    return true;
  }
  public string WavPath(string f) {
    if (f == null) return null; int k = f.LastIndexOf('/'); if (k < 0) return null;
    string d = RunDir(f.Substring(0, k)); string n = f.Substring(k + 1);
    if (d == null || !Regex.IsMatch(n, @"^[A-Za-z0-9_\-]{1,40}\.wav$")) return null;
    string p = Path.Combine(d, n); return File.Exists(p) ? p : null;
  }

  // ---- CSV ----
  static readonly string[] MetricCols = { "level_dbfs", "peak_dbfs", "floor_dbfs", "snr_db", "thd_pct", "dc", "clip", "kbps", "loss_pct", "dropouts", "dropout_max_ms", "jitter_ms", "rssi_avg", "rssi_min", "rtt_ms", "temp_c", "heap", "latency_ms" };
  static string Csv(object v) {
    string s = v == null ? "" : (v is double || v is decimal || v is float) ? Convert.ToDouble(v).ToString("0.###", IC) : Convert.ToString(v, IC);
    if (s.IndexOfAny(new[] { ',', '"', '\n', '\r' }) >= 0) s = "\"" + s.Replace("\"", "\"\"") + "\"";
    return s;
  }
  public byte[] ExportCsv() {
    var sb = new StringBuilder();
    var cols = new List<string> { "run", "test", "stage", "title", "time", "tx_board", "rx_board", "step", "sweep_key", "sweep_value", "link", "config" };
    cols.AddRange(MetricCols); foreach (int f in XAnalysis.FrPoints) cols.Add("fr_" + f);
    cols.AddRange(ManualKeys); cols.Add("run_notes"); cols.Add("wav"); cols.Add("error");
    sb.Append(string.Join(",", cols)).Append("\r\n");
    foreach (object o in AllRuns()) {
      var r = (Dictionary<string, object>)o; var bi = XJson.Sub(r, "boards");
      var tx = XJson.Sub(bi, "tx"); var rx = XJson.Sub(bi, "rx");
      string txn = tx == null ? "" : (XJson.S(tx, "nick").Length > 0 ? XJson.S(tx, "nick") : XJson.S(tx, "mac"));
      string rxn = rx == null ? "" : (XJson.S(rx, "nick").Length > 0 ? XJson.S(rx, "nick") : XJson.S(rx, "mac"));
      var steps = r.ContainsKey("steps") ? r["steps"] as IList : null; if (steps == null) continue;
      foreach (object so in steps) {
        var st = (Dictionary<string, object>)so; var m = XJson.Sub(st, "metrics"); var man = XJson.Sub(st, "manual"); var cfg = XJson.Sub(st, "cfg");
        var row = new List<string>();
        row.Add(Csv(r["id"])); row.Add(Csv(r["testId"])); row.Add(Csv(r.ContainsKey("stage") ? r["stage"] : null)); row.Add(Csv(r["title"]));
        row.Add(Csv(st.ContainsKey("time") ? st["time"] : r["started"])); row.Add(Csv(txn)); row.Add(Csv(rxn));
        row.Add(Csv(st["n"])); row.Add(Csv(st.ContainsKey("key") ? st["key"] : null)); row.Add(Csv(st.ContainsKey("value") ? st["value"] : null));
        row.Add(Csv(st.ContainsKey("link") ? st["link"] : null));
        var cs = new List<string>(); if (cfg != null) foreach (var kv in cfg) cs.Add(kv.Key + "=" + XJson.Val(kv.Value)); row.Add(Csv(string.Join(" ", cs)));
        foreach (string c in MetricCols) row.Add(Csv(m != null && m.ContainsKey(c) ? m[c] : null));
        var frd = XJson.Sub(m, "fr"); foreach (int f in XAnalysis.FrPoints) row.Add(Csv(frd != null && frd.ContainsKey(f.ToString()) ? frd[f.ToString()] : null));
        foreach (string k in ManualKeys) row.Add(Csv(man != null && man.ContainsKey(k) ? man[k] : null));
        row.Add(Csv(r.ContainsKey("notes") ? r["notes"] : null)); row.Add(Csv(st["wav"])); row.Add(Csv(((st.ContainsKey("err") ? Convert.ToString(st["err"]) : "") + " " + (st.ContainsKey("warn") ? Convert.ToString(st["warn"]) : "")).Trim()));
        sb.Append(string.Join(",", row)).Append("\r\n");
      }
    }
    var pre = Encoding.UTF8.GetPreamble(); var body = Encoding.UTF8.GetBytes(sb.ToString());
    var all = new byte[pre.Length + body.Length]; pre.CopyTo(all, 0); body.CopyTo(all, pre.Length); return all;
  }

  // ---- live ----
  XRec liveRec; XBoard liveRecBoard; string liveRecFile; DateTime liveRecAt;
  public string StartLiveRec() {
    if (liveRec != null) return "";
    XBoard b = AudioBoard(); if (b == null) return "no board with audio";
    string day = Path.Combine(ResultsDir, DateTime.Now.ToString("yyyy-MM-dd", IC)); Directory.CreateDirectory(day);
    liveRecFile = Path.Combine(day, "live-" + DateTime.Now.ToString("HHmmss", IC) + ".wav");
    liveRecBoard = b; liveRecAt = DateTime.Now; liveRec = b.StartRec(); return "";
  }
  public string StopLiveRec() {
    XRec r = liveRec; if (r == null) return null;
    liveRec = null; liveRecBoard.StopRec(r);
    short[] pcm; lock (r) pcm = r.Pcm.ToArray();
    XWav.Write(liveRecFile, pcm, r.Rate > 0 ? r.Rate : 16000);
    return liveRecFile;
  }
  public Dictionary<string, object> LiveState() {
    var d = new Dictionary<string, object>();
    XBoard b = AudioBoard();
    d["board"] = b == null ? null : b.Port; d["rate"] = b == null ? 0 : b.Rate; d["total"] = b == null ? 0 : b.Total;
    if (b != null) { long nx; short[] x = b.Since(0, b.Rate / 2, out nx); d["levelDb"] = x.Length > 0 ? XAnalysis.Num(XAnalysis.LevelDb(x)) : null; d["peakDb"] = x.Length > 0 ? XAnalysis.Num(XAnalysis.PeakDb(x)) : null; }
    else { d["levelDb"] = null; d["peakDb"] = null; }
    XRec r = liveRec;
    if (r != null) { var rd = new Dictionary<string, object>(); rd["file"] = Path.GetFileName(liveRecFile); rd["secs"] = Math.Round((DateTime.Now - liveRecAt).TotalSeconds, 1); d["rec"] = rd; } else d["rec"] = null;
    return d;
  }
  public string LivePcm(long since) {
    var d = new Dictionary<string, object>();
    XBoard b = AudioBoard();
    if (b == null) { d["board"] = null; d["rate"] = 0; d["next"] = 0; d["samples"] = new short[0]; return XJson.Ser(d); }
    long next; short[] x = b.Since(since <= 0 ? b.Total - b.Rate / 4 : since, b.Rate * 2, out next);
    d["board"] = b.Port; d["rate"] = b.Rate; d["next"] = next; d["samples"] = x;
    return XJson.Ser(d);
  }
  public string Snapshot(string notes) {
    XBoard b = AudioBoard(); if (b == null) return null;
    DateTime now = DateTime.Now;
    string rel = now.ToString("yyyy-MM-dd", IC) + "/live-" + now.ToString("HHmmss", IC);
    string dir = Path.Combine(ResultsDir, rel.Replace('/', Path.DirectorySeparatorChar));
    for (int i = 2; Directory.Exists(dir); i++) { rel = now.ToString("yyyy-MM-dd", IC) + "/live-" + now.ToString("HHmmss", IC) + "-" + i; dir = Path.Combine(ResultsDir, rel.Replace('/', Path.DirectorySeparatorChar)); }
    Directory.CreateDirectory(dir);
    long nx; short[] pcm = b.Since(0, b.Rate * 10, out nx);
    var rec = new XRec(); rec.Rate = b.Rate; rec.EndMs = NowMs; rec.StartMs = NowMs - (b.Rate > 0 ? pcm.Length * 1000.0 / b.Rate : 0);
    int off = 0; foreach (var f in b.RecentFrames(10000)) { rec.Frames.Add(f); rec.Offsets.Add(off); off += b.Rate * 20 / 1000; }
    var txs = TxSta(); string src = XJson.S(XJson.Sub(txs, "cfg"), "src");
    var samples = new List<Dictionary<string, object>>(); var s = new Dictionary<string, object>(); s["rx"] = RxBoard() != null ? RxBoard().Sta : null; s["tx"] = txs; samples.Add(s);
    var cfg = XJson.Sub(txs, "cfg") ?? new Dictionary<string, object>();
    var run = new Dictionary<string, object>();
    run["id"] = rel; run["testId"] = "live"; run["title"] = "live snapshot"; run["stage"] = null;
    run["started"] = now.ToString("yyyy-MM-ddTHH:mm:ss", IC); run["ended"] = run["started"]; run["state"] = "done";
    run["params"] = cfg; run["sweep"] = null; run["signal"] = "none"; run["step_s"] = Math.Round(pcm.Length / (double)Math.Max(1, b.Rate), 2);
    run["notes"] = notes ?? ""; run["boards"] = BoardsInfo();
    var st = new Dictionary<string, object>();
    st["n"] = 1; st["key"] = null; st["value"] = null; st["cfg"] = cfg; st["wav"] = "step-1.wav"; st["rate"] = b.Rate; st["board"] = b.Port;
    st["link"] = CurrentLink(); st["time"] = run["started"]; st["err"] = ""; st["manual"] = new Dictionary<string, object>();
    st["metrics"] = Metrics(rec, pcm, b.Rate, src == "tone" ? "tone" : src == "silence" ? "silence" : "none", samples, 0, cfg);
    run["steps"] = new List<object> { st };
    XWav.Write(Path.Combine(dir, "step-1.wav"), pcm, b.Rate);
    SaveRun(run);
    return rel;
  }

  // finish recordings if the console window is closed with X
  public delegate bool CtrlHandler(int type);
  [DllImport("kernel32.dll")] static extern bool SetConsoleCtrlHandler(CtrlHandler h, bool add);
  static CtrlHandler keep;
  public static void HookConsole(XLab lab) {
    keep = delegate(int t) { try { lab.Shutdown(); } catch { } return false; };
    try { SetConsoleCtrlHandler(keep, true); } catch { }
  }
}

// ============================================================================
//  Local web server (127.0.0.1 only)
// ============================================================================
public class XWeb {
  readonly XLab lab; TcpListener lst; public int Port;
  public XWeb(XLab l) { lab = l; }
  public void Stop() { try { lst.Stop(); } catch { } }
  public int Start(int port) {
    for (int i = 0; i < 30; i++) {
      try {
        lst = new TcpListener(IPAddress.Loopback, port + i); lst.Start(); Port = port + i; lab.HttpPort = Port;
        var t = new Thread(Accept); t.IsBackground = true; t.Start();
        return Port;
      } catch (SocketException) { }
    }
    throw new Exception("no free local port for the lab");
  }
  void Accept() {
    while (true) {
      TcpClient c;
      try { c = lst.AcceptTcpClient(); } catch { return; }
      var t = new Thread(Handle); t.IsBackground = true; t.Start(c);
    }
  }
  static string ReadHead(NetworkStream ns) {
    var buf = new List<byte>(); int b;
    while (buf.Count < 16384 && (b = ns.ReadByte()) >= 0) {
      buf.Add((byte)b); int n = buf.Count;
      if (n >= 4 && buf[n - 1] == 10 && buf[n - 2] == 13 && buf[n - 3] == 10 && buf[n - 4] == 13) return Encoding.ASCII.GetString(buf.ToArray());
    }
    return null;
  }
  static Dictionary<string, string> Query(string q) {
    var d = new Dictionary<string, string>();
    foreach (string part in q.Split('&')) {
      if (part.Length == 0) continue; int e = part.IndexOf('=');
      string k = e < 0 ? part : part.Substring(0, e), v = e < 0 ? "" : part.Substring(e + 1);
      d[Uri.UnescapeDataString(k.Replace('+', ' '))] = Uri.UnescapeDataString(v.Replace('+', ' '));
    }
    return d;
  }
  static void Send(NetworkStream ns, string code, string type, byte[] body, string extra) {
    string h = "HTTP/1.1 " + code + "\r\nContent-Type: " + type + "\r\nContent-Length: " + body.Length + "\r\nCache-Control: no-store\r\nConnection: close\r\n" + (extra ?? "") + "\r\n";
    byte[] hb = Encoding.ASCII.GetBytes(h); ns.Write(hb, 0, hb.Length); ns.Write(body, 0, body.Length);
  }
  static void Json(NetworkStream ns, string j) { Send(ns, "200 OK", "application/json; charset=utf-8", Encoding.UTF8.GetBytes(j), null); }
  static void Err(NetworkStream ns, string code, string msg) { Send(ns, code, "application/json; charset=utf-8", Encoding.UTF8.GetBytes("{\"ok\":false,\"err\":\"" + Esc(msg) + "\"}"), null); }
  static string Esc(string s) { return XJson.Ser(s ?? "").Trim('"'); }
  static string Ok(string err) { return err == null || err == "" ? "{\"ok\":true}" : "{\"ok\":false,\"err\":\"" + Esc(err) + "\"}"; }
  static readonly Regex CmdRx = new Regex(@"^[ -~]{1,200}$");

  void Handle(object o) {
    var c = (TcpClient)o;
    try {
      c.NoDelay = true;
      NetworkStream ns = c.GetStream(); ns.ReadTimeout = 10000;
      string head = ReadHead(ns); if (head == null) return;
      string[] first = head.Split('\n')[0].Trim().Split(' '); if (first.Length < 2) return;
      string method = first[0], url = first[1], path = url, qs = "";
      int qi = url.IndexOf('?'); if (qi >= 0) { path = url.Substring(0, qi); qs = url.Substring(qi + 1); }
      Match cl = Regex.Match(head, @"(?im)^content-length:\s*(\d+)");
      int blen = cl.Success ? int.Parse(cl.Groups[1].Value) : 0;
      if (blen > 1 << 20) { Err(ns, "413 Too Large", "body too large"); return; }
      byte[] body = new byte[blen]; int got = 0;
      while (got < blen) { int n = ns.Read(body, got, blen - got); if (n <= 0) break; got += n; }
      var js = blen > 0 ? XJson.Obj(Encoding.UTF8.GetString(body, 0, got)) : null;
      if (method == "POST" && blen > 0 && js == null) { Err(ns, "400 Bad Request", "body must be a JSON object"); return; }
      Route(ns, method, path, Query(qs), js ?? new Dictionary<string, object>());
    } catch (Exception e) { try { lab.Note("http: " + e.Message); } catch { } }
    finally { try { c.Close(); } catch { } }
  }

  void Route(NetworkStream ns, string method, string path, Dictionary<string, string> q, Dictionary<string, object> b) {
    bool post = method == "POST";
    switch (path) {
      case "/": Send(ns, "200 OK", "text/html; charset=utf-8", Encoding.UTF8.GetBytes(lab.Html), null); return;
      case "/api/catalog": Json(ns, lab.CatalogJson); return;
      case "/api/state": Json(ns, lab.StateJson()); return;
      case "/api/results": {
        var d = new Dictionary<string, object>(); d["runs"] = lab.AllRuns(); d["done"] = lab.DoneMarks();
        Json(ns, XJson.Ser(d)); return;
      }
      case "/api/wav": {
        string p; q.TryGetValue("f", out p); p = lab.WavPath(p);
        if (p == null) { Err(ns, "404 Not Found", "no such wav"); return; }
        Send(ns, "200 OK", "audio/wav", File.ReadAllBytes(p), null); return;
      }
      case "/api/export.csv":
        Send(ns, "200 OK", "text/csv; charset=utf-8", lab.ExportCsv(), "Content-Disposition: attachment; filename=\"xiao-audio-lab-" + DateTime.Now.ToString("yyyy-MM-dd") + ".csv\"\r\n"); return;
      case "/api/live/pcm": {
        string s; long since = 0; if (q.TryGetValue("since", out s)) long.TryParse(s, out since);
        Json(ns, lab.LivePcm(since)); return;
      }
      case "/api/quit": lab.QuitRequested = true; Json(ns, Ok(null)); return;
    }
    if (!post) { Err(ns, "404 Not Found", "unknown " + path); return; }
    switch (path) {
      case "/api/cmd": {
        string port = XJson.S(b, "port"), line = XJson.S(b, "line").Trim();
        XBoard bd = lab.ByPort(port);
        if (bd == null) { Json(ns, Ok("no board on " + port)); return; }
        if (!CmdRx.IsMatch(line)) { Json(ns, Ok("bad command")); return; }
        bd.Log("> " + line);
        Json(ns, Ok(bd.Send(line) ? null : "send failed")); return;
      }
      case "/api/nick": Json(ns, Ok(lab.SetNick(XJson.S(b, "mac"), XJson.S(b, "nick")) ? null : "bad mac")); return;
      case "/api/flash": Json(ns, Ok(lab.StartFlash(XJson.S(b, "port"), XJson.S(b, "role")))); return;
      case "/api/run": {
        double so = XJson.D(b, "stepS");
        string e = lab.StartRun(XJson.S(b, "testId"), double.IsNaN(so) ? 0 : Math.Min(600, so));
        Json(ns, e == "" ? "{\"ok\":true,\"runId\":\"" + Esc(Convert.ToString(lab.Run["id"])) + "\"}" : Ok(e)); return;
      }
      case "/api/stop": lab.StopRun(); Json(ns, Ok(null)); return;
      case "/api/next": Json(ns, Ok(lab.Next() ? null : "run is not waiting")); return;
      case "/api/step": {
        double st = XJson.D(b, "step");
        Json(ns, Ok(lab.SaveStep(XJson.S(b, "runId"), double.IsNaN(st) ? -1 : (int)st, XJson.Sub(b, "fields")))); return;
      }
      case "/api/done": {
        object dv; bool done = b.TryGetValue("done", out dv) && dv is bool && (bool)dv;
        Json(ns, Ok(lab.SetDone(XJson.S(b, "testId"), done) ? null : "bad test id")); return;
      }
      case "/api/live/rec": {
        object ov; bool on = b.TryGetValue("on", out ov) && ov is bool && (bool)ov;
        if (on) Json(ns, Ok(lab.StartLiveRec()));
        else { string f = lab.StopLiveRec(); Json(ns, "{\"ok\":true,\"file\":" + XJson.Ser(f) + "}"); }
        return;
      }
      case "/api/live/snapshot": {
        string id = lab.Snapshot(XJson.S(b, "notes"));
        Json(ns, id == null ? Ok("no board with audio") : "{\"ok\":true,\"runId\":" + XJson.Ser(id) + "}"); return;
      }
    }
    Err(ns, "404 Not Found", "unknown " + path);
  }
}
'@

# ----------------------------------------------------------------------------
#  Web page + test catalog (UTF-8, base64 so this file stays ASCII)
# ----------------------------------------------------------------------------
$UiB64 = @'
PCFET0NUWVBFIGh0bWw+CjxodG1sIGxhbmc9ImhlIiBkaXI9InJ0bCI+CjxoZWFkPgo8bWV0YSBj
aGFyc2V0PSJ1dGYtOCI+CjxtZXRhIG5hbWU9InZpZXdwb3J0IiBjb250ZW50PSJ3aWR0aD1kZXZp
Y2Utd2lkdGgsIGluaXRpYWwtc2NhbGU9MSI+Cjx0aXRsZT5YSUFPIEFVRElPIExBQjwvdGl0bGU+
CjxsaW5rIHJlbD0iaWNvbiIgaHJlZj0iZGF0YTosIj4KPHN0eWxlPgo6cm9vdHstLWJnOiMwZDEy
MTk7LS1wYTojMTIxODIzOy0tcGEyOiMxNjFlMmI7LS1sbjojMmIzYTUyOy0tc2VsOiMyNDMyNGE7
LS10eDojY2ZkOGUzOy0tbXU6Izg2OTZhYjstLWhpOiNlOGVlZjU7LS1hYzojMmQ2Y2RmOy0tb2s6
IzNkOWE2YTstLXdhOiNjODk2M2E7LS1yOjZweH0KKntib3gtc2l6aW5nOmJvcmRlci1ib3h9Cmh0
bWwsYm9keXttYXJnaW46MDtoZWlnaHQ6MTAwJTtiYWNrZ3JvdW5kOnZhcigtLWJnKTtjb2xvcjp2
YXIoLS10eCk7Zm9udDoxM3B4LzEuNDUgc3lzdGVtLXVpLCJTZWdvZSBVSSIsQXJpYWwsc2Fucy1z
ZXJpZn0KYm9keXtkaXNwbGF5OmZsZXg7ZmxleC1kaXJlY3Rpb246Y29sdW1uO292ZXJmbG93Omhp
ZGRlbn0KYnV0dG9uLHNlbGVjdCxpbnB1dCx0ZXh0YXJlYXtmb250OmluaGVyaXQ7Y29sb3I6dmFy
KC0tdHgpO2JhY2tncm91bmQ6dmFyKC0tcGEyKTtib3JkZXI6MXB4IHNvbGlkIHZhcigtLWxuKTti
b3JkZXItcmFkaXVzOnZhcigtLXIpO3BhZGRpbmc6NHB4IDlweH0KYnV0dG9ue2N1cnNvcjpwb2lu
dGVyfWJ1dHRvbjpob3Zlcntib3JkZXItY29sb3I6IzNkNTI3MztiYWNrZ3JvdW5kOiMxYjI0MzN9
CmJ1dHRvbi5wcml7YmFja2dyb3VuZDp2YXIoLS1hYyk7Ym9yZGVyLWNvbG9yOnZhcigtLWFjKTtj
b2xvcjojZmZmfWJ1dHRvbi5wcmk6aG92ZXJ7YmFja2dyb3VuZDojM2E3OGU2fQpidXR0b246ZGlz
YWJsZWR7b3BhY2l0eTouNDU7Y3Vyc29yOmRlZmF1bHR9CmlucHV0OmZvY3VzLHNlbGVjdDpmb2N1
cyx0ZXh0YXJlYTpmb2N1c3tvdXRsaW5lOjFweCBzb2xpZCAjM2Q1YThhO291dGxpbmUtb2Zmc2V0
OjB9CmF7Y29sb3I6IzdmYTZlYX0KLm51bSwubHRye2RpcmVjdGlvbjpsdHI7dW5pY29kZS1iaWRp
Omlzb2xhdGU7Zm9udC12YXJpYW50LW51bWVyaWM6dGFidWxhci1udW1zfQoubXV7Y29sb3I6dmFy
KC0tbXUpfS5zbXtmb250LXNpemU6MTJweH0ueHN7Zm9udC1zaXplOjExcHh9Cjo6LXdlYmtpdC1z
Y3JvbGxiYXJ7d2lkdGg6OHB4O2hlaWdodDo4cHh9Ojotd2Via2l0LXNjcm9sbGJhci10aHVtYnti
YWNrZ3JvdW5kOiMyNDMwNDY7Ym9yZGVyLXJhZGl1czo0cHh9Ojotd2Via2l0LXNjcm9sbGJhci10
cmFja3tiYWNrZ3JvdW5kOnRyYW5zcGFyZW50fQovKiB0b3Agc3RhdHVzIGJhciAqLwojdG9we2Rp
c3BsYXk6ZmxleDtnYXA6MThweDthbGlnbi1pdGVtczpjZW50ZXI7YmFja2dyb3VuZDojMWIyMjMw
O3BhZGRpbmc6NnB4IDEycHg7Ym9yZGVyLWJvdHRvbToxcHggc29saWQgdmFyKC0tbG4pO2ZvbnQt
c2l6ZToxMnB4O3doaXRlLXNwYWNlOm5vd3JhcDtvdmVyZmxvdzpoaWRkZW59CiN0b3AgLmJyYW5k
e2ZvbnQtd2VpZ2h0OjYwMDtsZXR0ZXItc3BhY2luZzouMDZlbTtjb2xvcjp2YXIoLS1oaSk7ZGly
ZWN0aW9uOmx0cn0KI3RvcCAuaXR7ZGlzcGxheTpmbGV4O2dhcDo2cHg7YWxpZ24taXRlbXM6Y2Vu
dGVyfQouZG90e3dpZHRoOjhweDtoZWlnaHQ6OHB4O2JvcmRlci1yYWRpdXM6NTAlO2JhY2tncm91
bmQ6IzQ2NTM2YTtkaXNwbGF5OmlubGluZS1ibG9jaztmbGV4Om5vbmV9Ci5kb3Qub257YmFja2dy
b3VuZDp2YXIoLS1vayl9LmRvdC53YXtiYWNrZ3JvdW5kOnZhcigtLXdhKX0KLmJhZGdle2JvcmRl
cjoxcHggc29saWQgdmFyKC0tbG4pO2JvcmRlci1yYWRpdXM6NHB4O3BhZGRpbmc6MCA2cHg7Zm9u
dC1zaXplOjExcHg7Y29sb3I6dmFyKC0tbXUpfQojbWFpbntmbGV4OjE7ZGlzcGxheTpmbGV4O21p
bi1oZWlnaHQ6MH0KLyogc2lkZWJhciAoZmlyc3QgY2hpbGQgPSByaWdodCBzaWRlIGluIFJUTCkg
Ki8KI3NpZGV7d2lkdGg6MTUwcHg7YmFja2dyb3VuZDp2YXIoLS1wYSk7Ym9yZGVyLWxlZnQ6MXB4
IHNvbGlkIHZhcigtLWxuKTtwYWRkaW5nOjEwcHggOHB4O2Rpc3BsYXk6ZmxleDtmbGV4LWRpcmVj
dGlvbjpjb2x1bW47Z2FwOjJweH0KI3NpZGUgYXtkaXNwbGF5OmJsb2NrO3BhZGRpbmc6NnB4IDEw
cHg7Ym9yZGVyLXJhZGl1czp2YXIoLS1yKTtjb2xvcjojOWZiMGMzO3RleHQtZGVjb3JhdGlvbjpu
b25lO2N1cnNvcjpwb2ludGVyfQojc2lkZSBhLm9ue2JhY2tncm91bmQ6dmFyKC0tc2VsKTtjb2xv
cjojZmZmfQojc2lkZSBhOmhvdmVye2NvbG9yOiNmZmZ9CiNzaWRlIC5mb290e21hcmdpbi10b3A6
YXV0bztmb250LXNpemU6MTFweDtjb2xvcjp2YXIoLS1tdSk7ZGlyZWN0aW9uOmx0cjt0ZXh0LWFs
aWduOnJpZ2h0fQojdmlld3tmbGV4OjE7bWluLXdpZHRoOjA7b3ZlcmZsb3c6YXV0b30KLnNjcntk
aXNwbGF5Om5vbmU7aGVpZ2h0OjEwMCV9LnNjci5vbntkaXNwbGF5OmZsZXh9Ci8qIHRlc3RzIHNj
cmVlbiAqLwojdHJlZXt3aWR0aDoyNzBweDtmbGV4Om5vbmU7Ym9yZGVyLWxlZnQ6MXB4IHNvbGlk
IHZhcigtLWxuKTtvdmVyZmxvdzphdXRvO3BhZGRpbmc6OHB4IDZweH0KLnN0Z3ttYXJnaW4tYm90
dG9tOjRweH0KLnN0Zz4uaHtjdXJzb3I6cG9pbnRlcjtjb2xvcjp2YXIoLS1tdSk7cGFkZGluZzo0
cHggNnB4O3VzZXItc2VsZWN0Om5vbmV9Ci5zdGc+LmggYntjb2xvcjp2YXIoLS10eCk7Zm9udC13
ZWlnaHQ6NTAwfQoudGl7ZGlzcGxheTpmbGV4O2dhcDo2cHg7cGFkZGluZzozcHggOHB4O2JvcmRl
ci1yYWRpdXM6NHB4O2N1cnNvcjpwb2ludGVyO2FsaWduLWl0ZW1zOmJhc2VsaW5lfQoudGk6aG92
ZXJ7YmFja2dyb3VuZDojMTgyMDJkfS50aS5vbntiYWNrZ3JvdW5kOnZhcigtLXNlbCl9Ci50aSAu
Y2t7d2lkdGg6MTRweDtmbGV4Om5vbmU7Y29sb3I6dmFyKC0tbXUpfQoudGkgLmlke2NvbG9yOnZh
cigtLW11KTtmb250LXNpemU6MTFweDtkaXJlY3Rpb246bHRyO2ZsZXg6bm9uZTttaW4td2lkdGg6
MjJweH0KI2RldHtmbGV4OjE7bWluLXdpZHRoOjA7b3ZlcmZsb3c6YXV0bztwYWRkaW5nOjE0cHgg
MThweH0KaDF7Zm9udC1zaXplOjE3cHg7Zm9udC13ZWlnaHQ6NjAwO21hcmdpbjowIDAgMnB4O2Nv
bG9yOnZhcigtLWhpKX0KaDJ7Zm9udC1zaXplOjEzcHg7Zm9udC13ZWlnaHQ6NjAwO21hcmdpbjox
NHB4IDAgNnB4O2NvbG9yOnZhcigtLW11KX0KLndoeXtjb2xvcjojYWFiN2M4O21hcmdpbjo0cHgg
MCA4cHh9Cm9sLnNldHVwe21hcmdpbjo0cHggMDtwYWRkaW5nLWlubGluZS1zdGFydDoyMHB4fW9s
LnNldHVwIGxpe21hcmdpbjoycHggMH0KLmNoaXBze2Rpc3BsYXk6ZmxleDtnYXA6NnB4O2ZsZXgt
d3JhcDp3cmFwO21hcmdpbjo4cHggMH0KLmNoaXB7dW5pY29kZS1iaWRpOnBsYWludGV4dDtib3Jk
ZXI6MXB4IHNvbGlkIHZhcigtLWxuKTtwYWRkaW5nOjJweCA4cHg7Ym9yZGVyLXJhZGl1czo0cHg7
Zm9udC1zaXplOjEycHg7YmFja2dyb3VuZDojMTExODIzfQouY2hpcC5zd3tib3JkZXItY29sb3I6
IzNkNWE4YX0KLnJvd3tkaXNwbGF5OmZsZXg7Z2FwOjhweDthbGlnbi1pdGVtczpjZW50ZXI7Zmxl
eC13cmFwOndyYXB9Ci5wcm9ne2ZsZXg6MTttaW4td2lkdGg6MTYwcHg7aGVpZ2h0OjZweDtiYWNr
Z3JvdW5kOiMxYjI0MzM7Ym9yZGVyLXJhZGl1czozcHg7b3ZlcmZsb3c6aGlkZGVufQoucHJvZz5p
e2Rpc3BsYXk6YmxvY2s7aGVpZ2h0OjEwMCU7YmFja2dyb3VuZDojNGE2ZmE4O3dpZHRoOjB9Ci5w
cm9tcHR7Ym9yZGVyOjFweCBzb2xpZCAjM2Q1YThhO2JhY2tncm91bmQ6IzEzMjAzNjtwYWRkaW5n
OjhweCAxMHB4O2JvcmRlci1yYWRpdXM6dmFyKC0tcik7bWFyZ2luOjhweCAwfQp0YWJsZS5zdHt3
aWR0aDoxMDAlO2JvcmRlci1jb2xsYXBzZTpjb2xsYXBzZTttYXJnaW4tdG9wOjhweDtmb250LXNp
emU6MTJweH0KdGFibGUuc3QgdGh7Zm9udC13ZWlnaHQ6NTAwO2NvbG9yOnZhcigtLW11KTt0ZXh0
LWFsaWduOnJpZ2h0O3BhZGRpbmc6NHB4IDZweDtib3JkZXItYm90dG9tOjFweCBzb2xpZCB2YXIo
LS1sbik7d2hpdGUtc3BhY2U6bm93cmFwO3ZlcnRpY2FsLWFsaWduOmJvdHRvbX0KdGFibGUuc3Qg
dGggLnV7ZGlzcGxheTpibG9jaztmb250LXNpemU6MTBweDtjb2xvcjojNmM3YjkwfQp0YWJsZS5z
dCB0ZHtwYWRkaW5nOjNweCA2cHg7Ym9yZGVyLWJvdHRvbToxcHggc29saWQgIzFiMjQzMzt2ZXJ0
aWNhbC1hbGlnbjptaWRkbGV9CnRhYmxlLnN0IHRkLm57ZGlyZWN0aW9uOmx0cjt0ZXh0LWFsaWdu
OnJpZ2h0O2ZvbnQtdmFyaWFudC1udW1lcmljOnRhYnVsYXItbnVtczt3aGl0ZS1zcGFjZTpub3dy
YXB9CnRhYmxlLnN0IHRyLmN1ciB0ZHtiYWNrZ3JvdW5kOiMxMzFjMmF9CnRhYmxlLnN0IGlucHV0
e3dpZHRoOjcwcHg7cGFkZGluZzoycHggNXB4O2JhY2tncm91bmQ6IzFiMjIzMDtmb250LXZhcmlh
bnQtbnVtZXJpYzp0YWJ1bGFyLW51bXN9CnRhYmxlLnN0IGlucHV0Lnd7d2lkdGg6MTUwcHh9CnRh
YmxlLnN0IHNlbGVjdHtwYWRkaW5nOjFweCAzcHg7YmFja2dyb3VuZDojMWIyMjMwfQouZnJ7Zm9u
dC1zaXplOjEwcHg7bGluZS1oZWlnaHQ6MS4yNTtjb2xvcjojYWFiN2M4O2RpcmVjdGlvbjpsdHI7
d2hpdGUtc3BhY2U6bm93cmFwfQouZW1wdHl7Y29sb3I6dmFyKC0tbXUpO3BhZGRpbmc6MTZweCAw
fQouYm94e2JvcmRlcjoxcHggc29saWQgdmFyKC0tbG4pO2JvcmRlci1yYWRpdXM6dmFyKC0tcik7
cGFkZGluZzoxMHB4O2JhY2tncm91bmQ6dmFyKC0tcGEpfQovKiBib2FyZHMgKi8KLnBhZHtwYWRk
aW5nOjE0cHggMThweDtmbGV4OjE7bWluLXdpZHRoOjA7b3ZlcmZsb3c6YXV0b30KLmNhcmRze2Rp
c3BsYXk6Z3JpZDtncmlkLXRlbXBsYXRlLWNvbHVtbnM6cmVwZWF0KGF1dG8tZmlsbCxtaW5tYXgo
MzYwcHgsMWZyKSk7Z2FwOjEwcHh9Ci5jYXJke2JvcmRlcjoxcHggc29saWQgdmFyKC0tbG4pO2Jv
cmRlci1yYWRpdXM6dmFyKC0tcik7cGFkZGluZzoxMHB4O2JhY2tncm91bmQ6dmFyKC0tcGEpfQou
Y2FyZC51bmt7Ym9yZGVyLXN0eWxlOmRhc2hlZH0KLmNhcmQgLnR7Zm9udC1zaXplOjE0cHg7ZGlz
cGxheTpmbGV4O2dhcDo4cHg7YWxpZ24taXRlbXM6Y2VudGVyfQouY2FyZCAubWV0YXtjb2xvcjp2
YXIoLS1tdSk7bWFyZ2luOjRweCAwIDhweH0KLmJhbm5lcntib3JkZXI6MXB4IHNvbGlkIHZhcigt
LXdhKTtjb2xvcjojZTZjOThmO2JhY2tncm91bmQ6IzJhMjMxMjtwYWRkaW5nOjhweCAxMHB4O2Jv
cmRlci1yYWRpdXM6dmFyKC0tcik7bWFyZ2luLWJvdHRvbToxMHB4fQpwcmUubG9ne2JhY2tncm91
bmQ6IzBhMGUxNDtib3JkZXI6MXB4IHNvbGlkICMxYjI0MzM7Ym9yZGVyLXJhZGl1czo0cHg7cGFk
ZGluZzo2cHg7Zm9udDoxMXB4LzEuNCBDb25zb2xhcyxtb25vc3BhY2U7bWF4LWhlaWdodDoxNTBw
eDtvdmVyZmxvdzphdXRvO2RpcmVjdGlvbjpsdHI7dGV4dC1hbGlnbjpsZWZ0O21hcmdpbjo2cHgg
MCAwO3doaXRlLXNwYWNlOnByZS13cmFwfQovKiBsaXZlICovCi5jZmd7ZGlzcGxheTpmbGV4O2dh
cDo4cHg7ZmxleC13cmFwOndyYXB9Ci5jZmcgbGFiZWx7ZGlzcGxheTpmbGV4O2ZsZXgtZGlyZWN0
aW9uOmNvbHVtbjtmb250LXNpemU6MTFweDtjb2xvcjp2YXIoLS1tdSk7Z2FwOjJweH0KLmNmZyBz
ZWxlY3R7bWluLXdpZHRoOjg0cHh9CmNhbnZhc3tkaXNwbGF5OmJsb2NrO3dpZHRoOjEwMCU7YmFj
a2dyb3VuZDp2YXIoLS1wYSk7Ym9yZGVyOjFweCBzb2xpZCAjMWIyNDMzO2JvcmRlci1yYWRpdXM6
dmFyKC0tcil9Ci5zdGF0c3tkaXNwbGF5OmZsZXg7Z2FwOjE2cHg7ZmxleC13cmFwOndyYXA7bWFy
Z2luOjhweCAwfQouc3RhdHttaW4td2lkdGg6OTBweH0uc3RhdCAudntmb250LXNpemU6MTdweDtj
b2xvcjp2YXIoLS1oaSk7ZGlyZWN0aW9uOmx0cjt0ZXh0LWFsaWduOnJpZ2h0O2ZvbnQtdmFyaWFu
dC1udW1lcmljOnRhYnVsYXItbnVtc30KLnN0YXQgLmt7Zm9udC1zaXplOjExcHg7Y29sb3I6dmFy
KC0tbXUpfQouZzN7ZGlzcGxheTpncmlkO2dyaWQtdGVtcGxhdGUtY29sdW1uczpyZXBlYXQoMywx
ZnIpO2dhcDo4cHh9Ci5ndHtmb250LXNpemU6MTFweDtjb2xvcjp2YXIoLS1tdSk7bWFyZ2luOjJw
eCAycHh9Ci8qIHJlc3VsdHMgKi8KdGFibGUucnN7d2lkdGg6MTAwJTtib3JkZXItY29sbGFwc2U6
Y29sbGFwc2U7Zm9udC1zaXplOjEycHh9CnRhYmxlLnJzIHRoe2NvbG9yOnZhcigtLW11KTtmb250
LXdlaWdodDo1MDA7dGV4dC1hbGlnbjpyaWdodDtwYWRkaW5nOjRweCA2cHg7Ym9yZGVyLWJvdHRv
bToxcHggc29saWQgdmFyKC0tbG4pfQp0YWJsZS5ycyB0ZHtwYWRkaW5nOjRweCA2cHg7Ym9yZGVy
LWJvdHRvbToxcHggc29saWQgIzFiMjQzM30KdGFibGUucnMgdHI6aG92ZXIgdGR7YmFja2dyb3Vu
ZDojMTQxYzI4fQoubGd7ZGlzcGxheTpmbGV4O2dhcDoxMnB4O2ZsZXgtd3JhcDp3cmFwO2ZvbnQt
c2l6ZToxMXB4O21hcmdpbi10b3A6NHB4fQoubGcgaXtkaXNwbGF5OmlubGluZS1ibG9jazt3aWR0
aDoxMnB4O2hlaWdodDozcHg7dmVydGljYWwtYWxpZ246bWlkZGxlO21hcmdpbi1pbmxpbmUtZW5k
OjRweH0KI3RvYXN0e3Bvc2l0aW9uOmZpeGVkO2JvdHRvbToxMnB4O2xlZnQ6MTJweDtiYWNrZ3Jv
dW5kOiMxYjI0MzM7Ym9yZGVyOjFweCBzb2xpZCB2YXIoLS1sbik7cGFkZGluZzo2cHggMTJweDti
b3JkZXItcmFkaXVzOnZhcigtLXIpO2Rpc3BsYXk6bm9uZTttYXgtd2lkdGg6NDIwcHh9Cjwvc3R5
bGU+CjwvaGVhZD4KPGJvZHk+CjxkaXYgaWQ9InRvcCI+CiAgPHNwYW4gY2xhc3M9ImJyYW5kIj5Y
SUFPIEFVRElPIExBQjwvc3Bhbj4KICA8c3BhbiBjbGFzcz0iaXQiIGlkPSJzdFR4Ij48c3BhbiBj
bGFzcz0iZG90Ij48L3NwYW4+PHNwYW4+157XqdeT16g6IOKAlDwvc3Bhbj48L3NwYW4+CiAgPHNw
YW4gY2xhc3M9Iml0IiBpZD0ic3RSeCI+PHNwYW4gY2xhc3M9ImRvdCI+PC9zcGFuPjxzcGFuPteT
15XXoNeS15w6IOKAlDwvc3Bhbj48L3NwYW4+CiAgPHNwYW4gY2xhc3M9Iml0IG51bSIgaWQ9InN0
TGluayI+PC9zcGFuPgogIDxzcGFuIGNsYXNzPSJpdCIgaWQ9InN0RGVtbyI+PC9zcGFuPgo8L2Rp
dj4KPGRpdiBpZD0ibWFpbiI+CiAgPG5hdiBpZD0ic2lkZSI+CiAgICA8YSBkYXRhLXM9InRlc3Rz
IiBjbGFzcz0ib24iPteR15PXmden15XXqjwvYT4KICAgIDxhIGRhdGEtcz0iYm9hcmRzIj7XnNeV
15fXldeqINeV16bXqNeZ15HXlDwvYT4KICAgIDxhIGRhdGEtcz0ibGl2ZSI+15fXmTwvYT4KICAg
IDxhIGRhdGEtcz0icmVzdWx0cyI+16rXldem15DXldeqPC9hPgogICAgPGRpdiBjbGFzcz0iZm9v
dCIgaWQ9InZlciI+PC9kaXY+CiAgPC9uYXY+CiAgPGRpdiBpZD0idmlldyI+CiAgICA8c2VjdGlv
biBjbGFzcz0ic2NyIG9uIiBpZD0icy10ZXN0cyI+PGRpdiBpZD0idHJlZSI+PC9kaXY+PGRpdiBp
ZD0iZGV0Ij48L2Rpdj48L3NlY3Rpb24+CiAgICA8c2VjdGlvbiBjbGFzcz0ic2NyIiBpZD0icy1i
b2FyZHMiPjxkaXYgY2xhc3M9InBhZCI+PGRpdiBpZD0iZndCYW5uZXIiPjwvZGl2PjxkaXYgY2xh
c3M9ImNhcmRzIiBpZD0iY2FyZHMiPjwvZGl2PgogICAgICA8cCBjbGFzcz0ibXUgc20iPteb15wg
15zXldeXINeg15bXm9eoINec16TXmSBNQUM6INeU15vXmdeg15XXmSDXoNep157XqCwg15XXlNeq
15XXpteQ15XXqiDXnteh15XXnteg15XXqiDXnNek15kg15nXl9eZ15PXlC4g157XlteV15TXmded
INec15XXl9eV16ogRVNQMzIg16LXnSBWSUQgMzAzQSAvIDI4ODYuPC9wPjwvZGl2Pjwvc2VjdGlv
bj4KICAgIDxzZWN0aW9uIGNsYXNzPSJzY3IiIGlkPSJzLWxpdmUiPjxkaXYgY2xhc3M9InBhZCIg
aWQ9ImxpdmVQYWQiPgogICAgICA8ZGl2IGNsYXNzPSJjZmciIGlkPSJsaXZlQ2ZnIj48L2Rpdj4K
ICAgICAgPGRpdiBjbGFzcz0icm93IHNtIG11IiBzdHlsZT0ibWFyZ2luLXRvcDo2cHgiIGlkPSJs
aXZlVmlhIj48L2Rpdj4KICAgICAgPGRpdiBjbGFzcz0ic3RhdHMiIGlkPSJsaXZlU3RhdHMiPjwv
ZGl2PgogICAgICA8ZGl2IGNsYXNzPSJndCI+16bXldeo16og15LXnCDXldeo157XlCAoZEJGUyk8
L2Rpdj4KICAgICAgPGNhbnZhcyBpZD0iY3ZXYXZlIiBoZWlnaHQ9IjExMCI+PC9jYW52YXM+CiAg
ICAgIDxkaXYgY2xhc3M9ImczIiBzdHlsZT0ibWFyZ2luLXRvcDo4cHgiPgogICAgICAgIDxkaXY+
PGRpdiBjbGFzcz0iZ3QiPlJTU0kgwrcgZEJtIMK3IDYwINepJzwvZGl2PjxjYW52YXMgaWQ9ImN2
UnNzaSIgaGVpZ2h0PSIxMTAiPjwvY2FudmFzPjwvZGl2PgogICAgICAgIDxkaXY+PGRpdiBjbGFz
cz0iZ3QiPteQ15XXkdeT158gwrcgJSDCtyA2MCDXqSc8L2Rpdj48Y2FudmFzIGlkPSJjdkxvc3Mi
IGhlaWdodD0iMTEwIj48L2NhbnZhcz48L2Rpdj4KICAgICAgICA8ZGl2PjxkaXYgY2xhc3M9Imd0
Ij7Xp9em15Egwrcga2JwcyDCtyA2MCDXqSc8L2Rpdj48Y2FudmFzIGlkPSJjdkticHMiIGhlaWdo
dD0iMTEwIj48L2NhbnZhcz48L2Rpdj4KICAgICAgPC9kaXY+CiAgICAgIDxkaXYgY2xhc3M9InJv
dyIgc3R5bGU9Im1hcmdpbi10b3A6MTBweCI+CiAgICAgICAgPGJ1dHRvbiBpZD0iYnRuTGlzdGVu
Ij7wn5SKINep157XoiDXkdeo157Xp9eV15zXmdedPC9idXR0b24+CiAgICAgICAgPGJ1dHRvbiBp
ZD0iYnRuUmVjIj7ij7og15TXp9ec15ggV0FWPC9idXR0b24+CiAgICAgICAgPGlucHV0IGlkPSJz
bmFwTm90ZXMiIHBsYWNlaG9sZGVyPSLXlNei16jXldeqINec16bXmdec15XXnSDXlNee16bXkSIg
c3R5bGU9ImZsZXg6MTttaW4td2lkdGg6MjAwcHgiPgogICAgICAgIDxidXR0b24gaWQ9ImJ0blNu
YXAiPtep157XldeoINeb16rXldem15DXlCDXl9eV16TXqdeZ16o8L2J1dHRvbj4KICAgICAgPC9k
aXY+CiAgICAgIDxwIGNsYXNzPSJtdSBzbSI+15zXoNeZ16HXldeZ15nXnSDXnteX15XXpSDXnNeo
16nXmdee15QuINeb15wg16bXmdec15XXnSDXntem15Eg16DXqdee16gg16LXnSDXm9ecINeU15TX
kteT16jXldeqLiDXqdeZ16DXldeZINeU15LXk9eo15Qg16DXqdec15cg157XmdeTINec15zXldeX
ICjXk9eo15og15TXk9eV16DXktecINeb16nXlNen15nXqdeV16gg15DXmdeg15UgVVNCKS48L3A+
CiAgICA8L2Rpdj48L3NlY3Rpb24+CiAgICA8c2VjdGlvbiBjbGFzcz0ic2NyIiBpZD0icy1yZXN1
bHRzIj48ZGl2IGNsYXNzPSJwYWQiPgogICAgICA8ZGl2IGNsYXNzPSJyb3ciPgogICAgICAgIDxz
ZWxlY3QgaWQ9ImZTdGFnZSI+PC9zZWxlY3Q+PHNlbGVjdCBpZD0iZlRlc3QiPjwvc2VsZWN0Pjxz
ZWxlY3QgaWQ9ImZCb2FyZCI+PC9zZWxlY3Q+CiAgICAgICAgPHNwYW4gc3R5bGU9ImZsZXg6MSI+
PC9zcGFuPjxhIGlkPSJjc3ZMaW5rIiBocmVmPSIjIj48YnV0dG9uPuKshyBDU1Y8L2J1dHRvbj48
L2E+CiAgICAgIDwvZGl2PgogICAgICA8ZGl2IGNsYXNzPSJib3giIHN0eWxlPSJtYXJnaW4tdG9w
OjEwcHgiPgogICAgICAgIDxkaXYgY2xhc3M9InJvdyBzbSI+PHNwYW4gY2xhc3M9Im11Ij7XlNep
15XXldeQ15Q6PC9zcGFuPiDXnteT15MgPHNlbGVjdCBpZD0iY01ldHJpYyI+PC9zZWxlY3Q+CiAg
ICAgICAgICA8c3BhbiBjbGFzcz0ibXUiPtem15nXqCBYID0g16LXqNeaINeU16HXldeV15nXpCDX
qdecINeU16jXmdem15XXqiDXlNee16HXldee16DXldeqPC9zcGFuPjwvZGl2PgogICAgICAgIDxj
YW52YXMgaWQ9ImN2Q21wIiBoZWlnaHQ9IjIzMCIgc3R5bGU9Im1hcmdpbi10b3A6OHB4Ij48L2Nh
bnZhcz4KICAgICAgICA8ZGl2IGNsYXNzPSJsZyIgaWQ9ImNtcExlZ2VuZCI+PC9kaXY+CiAgICAg
IDwvZGl2PgogICAgICA8dGFibGUgY2xhc3M9InJzIiBzdHlsZT0ibWFyZ2luLXRvcDoxMHB4Ij48
dGhlYWQ+PHRyPjx0aD48L3RoPjx0aD7Xltee1588L3RoPjx0aD7XkdeT15nXp9eUPC90aD48dGg+
16nXnNeRPC90aD48dGg+15zXldeXPC90aD48dGg+16bXoteT15nXnTwvdGg+PHRoPteU15LXk9eo
15XXqjwvdGg+PHRoPjwvdGg+PC90cj48L3RoZWFkPjx0Ym9keSBpZD0icnVuc0JvZHkiPjwvdGJv
ZHk+PC90YWJsZT4KICAgIDwvZGl2Pjwvc2VjdGlvbj4KICA8L2Rpdj4KPC9kaXY+CjxhdWRpbyBp
ZD0icGxheWVyIiBwcmVsb2FkPSJub25lIj48L2F1ZGlvPgo8ZGl2IGlkPSJ0b2FzdCI+PC9kaXY+
CjxzY3JpcHQ+Cid1c2Ugc3RyaWN0JzsKLyogPT09PT0gQVBJOiBldmVyeSBob3N0IGNhbGwgbGl2
ZXMgaGVyZSAocmVjb25jaWxlIHdpdGggc3JjL2xhYi5jcykgPT09PT0gKi8KY29uc3QgYXBpID0g
ewogIGFzeW5jIGoobWV0aG9kLCB1cmwsIGJvZHkpIHsKICAgIGNvbnN0IG8gPSB7IG1ldGhvZCwg
aGVhZGVyczoge30gfTsKICAgIGlmIChib2R5ICE9PSB1bmRlZmluZWQpIHsgby5oZWFkZXJzWydD
b250ZW50LVR5cGUnXSA9ICdhcHBsaWNhdGlvbi9qc29uJzsgby5ib2R5ID0gSlNPTi5zdHJpbmdp
ZnkoYm9keSk7IH0KICAgIGNvbnN0IHIgPSBhd2FpdCBmZXRjaCh1cmwsIG8pOwogICAgY29uc3Qg
dCA9IGF3YWl0IHIudGV4dCgpOwogICAgaWYgKCFyLm9rKSB0aHJvdyBuZXcgRXJyb3IodXJsICsg
JyAnICsgci5zdGF0dXMgKyAnICcgKyB0LnNsaWNlKDAsIDIwMCkpOwogICAgdHJ5IHsgcmV0dXJu
IHQgPyBKU09OLnBhcnNlKHQpIDoge307IH0gY2F0Y2ggKGUpIHsgcmV0dXJuIHsgdGV4dDogdCB9
OyB9CiAgfSwKICBjYXRhbG9nOiAoKSA9PiBhcGkuaignR0VUJywgJy9hcGkvY2F0YWxvZycpLAog
IHN0YXRlOiAoKSA9PiBhcGkuaignR0VUJywgJy9hcGkvc3RhdGUnKSwKICByZXN1bHRzOiAoKSA9
PiBhcGkuaignR0VUJywgJy9hcGkvcmVzdWx0cycpLAogIGNtZDogKHBvcnQsIGxpbmUpID0+IGFw
aS5qKCdQT1NUJywgJy9hcGkvY21kJywgeyBwb3J0LCBsaW5lIH0pLAogIG5pY2s6IChtYWMsIG5p
Y2spID0+IGFwaS5qKCdQT1NUJywgJy9hcGkvbmljaycsIHsgbWFjLCBuaWNrIH0pLAogIGZsYXNo
OiAocG9ydCwgcm9sZSkgPT4gYXBpLmooJ1BPU1QnLCAnL2FwaS9mbGFzaCcsIHsgcG9ydCwgcm9s
ZSB9KSwKICBydW46ICh0ZXN0SWQpID0+IGFwaS5qKCdQT1NUJywgJy9hcGkvcnVuJywgeyB0ZXN0
SWQgfSksCiAgc3RvcDogKCkgPT4gYXBpLmooJ1BPU1QnLCAnL2FwaS9zdG9wJywge30pLAogIG5l
eHQ6ICgpID0+IGFwaS5qKCdQT1NUJywgJy9hcGkvbmV4dCcsIHt9KSwKICBzdGVwOiAocnVuSWQs
IHN0ZXAsIGZpZWxkcykgPT4gYXBpLmooJ1BPU1QnLCAnL2FwaS9zdGVwJywgeyBydW5JZCwgc3Rl
cCwgZmllbGRzIH0pLAogIGRvbmU6ICh0ZXN0SWQsIGRvbmUpID0+IGFwaS5qKCdQT1NUJywgJy9h
cGkvZG9uZScsIHsgdGVzdElkLCBkb25lIH0pLAogIGxpdmVSZWM6IChvbikgPT4gYXBpLmooJ1BP
U1QnLCAnL2FwaS9saXZlL3JlYycsIHsgb24gfSksCiAgbGl2ZVBjbTogKHNpbmNlKSA9PiBhcGku
aignR0VUJywgJy9hcGkvbGl2ZS9wY20/c2luY2U9JyArIGVuY29kZVVSSUNvbXBvbmVudChzaW5j
ZSkpLAogIHNuYXBzaG90OiAobm90ZXMpID0+IGFwaS5qKCdQT1NUJywgJy9hcGkvbGl2ZS9zbmFw
c2hvdCcsIHsgbm90ZXMgfSksCiAgd2F2VXJsOiAoZikgPT4gJy9hcGkvd2F2P2Y9JyArIGVuY29k
ZVVSSUNvbXBvbmVudChmKSwKICBjc3ZVcmw6ICgpID0+ICcvYXBpL2V4cG9ydC5jc3YnCn07Cgov
KiA9PT09PSBkaWN0aW9uYXJpZXMgPT09PT0gKi8KY29uc3QgTUVUUklDUyA9IHsKICBsZXZlbF9k
YmZzOiBbJ9eo157XlCcsICdkQkZTJ10sIHBlYWtfZGJmczogWyfXpNeZ16cnLCAnZEJGUyddLCBm
bG9vcl9kYmZzOiBbJ9eo16bXpNeqINeo16LXqScsICdkQkZTJ10sIHNucl9kYjogWydTTlInLCAn
ZEInXSwKICB0aGRfcGN0OiBbJ1RIRCcsICclJ10sIGZyOiBbJ9eq15LXldeR16og16rXk9eoJywg
J2RCINee15XXnCAxayddLCBkYzogWydEQycsICdMU0InXSwgY2xpcDogWyfXqNeV15XXmdeUJywg
J9eT15LXmdee15XXqiddLAogIGticHM6IFsn16fXpteRJywgJ2ticHMnXSwgbG9zc19wY3Q6IFsn
15DXldeR15PXnycsICclJ10sIGRyb3BvdXRzOiBbJ9eg16TXmdec15XXqicsICfXpNei157Xmded
J10sIGRyb3BvdXRfbWF4X21zOiBbJ9eg16TXmdec15Qg15DXqNeV15vXlCcsICdtcyddLAogIGpp
dHRlcl9tczogWyfXqNeZ16bXldeTJywgJ21zJ10sIHJzc2lfYXZnOiBbJ1JTU0kg157XnteV16bX
oicsICdkQm0nXSwgcnNzaV9taW46IFsnUlNTSSDXnteZ16BcJycsICdkQm0nXSwgcnR0X21zOiBb
J1JUVCcsICdtcyddLAogIHRlbXBfYzogWyfXmNee16RcJyDXntep15PXqCcsICfCsEMnXSwgaGVh
cDogWydoZWFwJywgJ0tCJ10sIGxhdGVuY3lfbXM6IFsn15TXqdeU15nXlCcsICdtcyddCn07CmNv
bnN0IE1BTlVBTCA9IHsKICBtQV9hdmc6IFsnbUEg157XnteV16bXoicsICdtQSddLCBtQV9wZWFr
OiBbJ21BINek15nXpycsICdtQSddLCB1QV9zbGVlcDogWyfXlteo150g16nXmdeg15QnLCAnwrVB
J10sIFY6IFsn157XqteXJywgJ1YnXSwgVl9zYWc6IFsn16nXp9eZ16LXqiDXnteq15cnLCAnVidd
LAogIGRpc3RhbmNlX206IFsn157XqNeX16cnLCAnbSddLCBvYnN0YWNsZTogWyfXnteb16nXldec
JywgJ9eY16fXodeYJ10sIHJhdGluZzogWyfwn46nINem15nXldefJywgJzEtNSddLCBub3Rlczog
WyfXlNei16jXldeqJywgJ9eY16fXodeYJ10KfTsKY29uc3QgQ0ZHID0gewogIGxpbms6IFsndXNi
JywgJ3VkcCcsICd0Y3AnLCAnZXNwbm93JywgJ2JsZSddLCByYXRlOiBbODAwMCwgMTYwMDAsIDIy
MDUwLCAzMjAwMCwgNDQxMDBdLCBjb2RlYzogWydwY20xNicsICdwY204JywgJ3VsYXcnLCAnYWRw
Y20nXSwKICBmcmFtZV9tczogWzEwLCAyMCwgNDAsIDYwXSwgdHhwd3I6IFsyLDMsNCw1LDYsNyw4
LDksMTAsMTEsMTIsMTMsMTQsMTUsMTYsMTcsMTgsMTksMjBdLCBjcHU6IFs4MCwgMTYwLCAyNDBd
LAogIGdhaW46IFswLCAzLCA2LCA5LCAxMiwgMTUsIDE4LCAyMSwgMjQsIDI3LCAzMF0sIHdpZmlf
cHM6IFsnbm9uZScsICdtaW4nLCAnbWF4J10sIGNoOiBbMSwyLDMsNCw1LDYsNyw4LDksMTAsMTEs
MTIsMTNdLAogIGJsZV9waHk6IFsnMW0nLCAnMm0nXSwgc3RyZWFtOiBbMCwgMV0sIHNyYzogWydt
aWMnLCAndG9uZScsICdzaWxlbmNlJ10sIHJhZGlvOiBbMCwgMV0sCiAgc2xlZXA6IFsnbm9uZScs
ICdsaWdodDo1JywgJ2xpZ2h0OjEwJywgJ2RlZXA6NScsICdkZWVwOjEwJywgJ2RlZXA6MzAnXSwg
bGVkOiBbMCwgMV0KfTsKY29uc3QgQ0ZHX1VOSVQgPSB7IHJhdGU6ICdIeicsIGZyYW1lX21zOiAn
bXMnLCB0eHB3cjogJ2RCbScsIGNwdTogJ01IeicsIGdhaW46ICdkQicsIGNoOiAnJyB9Owpjb25z
dCBMSU5LX05BTUUgPSB7IHVzYjogJ1VTQicsIHVkcDogJ1dpRmkgVURQJywgdGNwOiAnV2lGaSBU
Q1AnLCBlc3Bub3c6ICdFU1AtTk9XJywgYmxlOiAnQkxFJyB9Owpjb25zdCBTSUdOQUxfTkFNRSA9
IHsgdG9uZTFrOiAn15jXldefIDEga0h6INee15TXqNee16fXldecJywgc3dlZXA6ICfXodeV15XX
mdekIDEwMCBIei04IGtIeicsIHNpbGVuY2U6ICfXqden15gnLCBjbGlja3M6ICfXp9ec15nXp9eZ
150gMS/XqVwnJywgc3BlZWNoOiAn15PXmdeR15XXqCAo15DXqteUINee15PXkdeoKScsIG5vbmU6
ICfXkdec15kg15DXldeqINee15TXnteX16nXkScgfTsKY29uc3QgUEhBU0VfTkFNRSA9IHsgc3Rh
cnQ6ICfXnteq15fXmdecJywgY29uZmlnOiAn16nXldec15cg15TXkteT16jXldeqJywgc2V0dGxl
OiAn15TXqteZ15nXpteR15XXqicsIHJlY29yZDogJ9ee16fXnNeZ15gnLCBhbmFseXNlOiAn157X
oNeq15cnLCB3YWl0OiAn157Xnteq15nXnyDXnNeaJyB9Owpjb25zdCBTVEFUVVNfTkFNRSA9IHsg
ZG9uZTogJ9eU16HXqteZ15nXnScsIHN0b3BwZWQ6ICfXoNei16bXqCcsIHJ1bm5pbmc6ICfXqNel
Jywgc25hcHNob3Q6ICfXpteZ15zXldedINee16bXkScsIGVycm9yOiAn16nXkteZ15DXlCcgfTsK
Y29uc3QgUk9MRV9OQU1FID0geyB0eDogJ9ee16nXk9eoJywgcng6ICfXk9eV16DXktecJyB9Owpj
b25zdCBTRVJJRVMgPSBbJyM1YjhkZWYnLCAnIzNmYjZiMCcsICcjZDlhNDQxJywgJyNhMDdiZTAn
LCAnI2MwYzhkNCcsICcjZDA4NzcwJywgJyM3ZmIwZDgnLCAnI2I1YTQ2YSddOwoKLyogPT09PT0g
aGVscGVycyA9PT09PSAqLwpjb25zdCAkID0gKGlkKSA9PiBkb2N1bWVudC5nZXRFbGVtZW50QnlJ
ZChpZCk7CmNvbnN0IGVzYyA9IChzKSA9PiBTdHJpbmcocyA9PSBudWxsID8gJycgOiBzKS5yZXBs
YWNlKC9bJjw+IiddL2csIChjKSA9PiAoeyAnJic6ICcmYW1wOycsICc8JzogJyZsdDsnLCAnPic6
ICcmZ3Q7JywgJyInOiAnJnF1b3Q7JywgIiciOiAnJiMzOTsnIH1bY10pKTsKY29uc3QgQklESV9S
RSA9IC8oWygwLTlBLVphLXrCsMK1XVswLTlBLVphLXogLiw6Lys9JSgpwrDCteKGkuKIksOXJyIt
XSpbMC05QS1aYS16JSnCsCstXXxbMC05QS1aYS16XSkvOwpmdW5jdGlvbiBiaWRpKHMpIHsgcmV0
dXJuIFN0cmluZyhzID09IG51bGwgPyAnJyA6IHMpLnNwbGl0KEJJRElfUkUpLm1hcCgocCwgaSkg
PT4gaSAlIDIgPyAnPGJkaT4nICsgZXNjKHApICsgJzwvYmRpPicgOiBlc2MocCkpLmpvaW4oJycp
OyB9CmNvbnN0IGlzTnVtID0gKHYpID0+IHR5cGVvZiB2ID09PSAnbnVtYmVyJyAmJiBpc0Zpbml0
ZSh2KTsKY29uc3QgY2FtZWwgPSAoaykgPT4gay5yZXBsYWNlKC9fKFthLXpdKS9nLCAobSwgYykg
PT4gYy50b1VwcGVyQ2FzZSgpKTsKZnVuY3Rpb24gcGljayhvLCAuLi5rZXlzKSB7IGlmICghbykg
cmV0dXJuIHVuZGVmaW5lZDsgZm9yIChjb25zdCBrIG9mIGtleXMpIHsgaWYgKG9ba10gIT09IHVu
ZGVmaW5lZCAmJiBvW2tdICE9PSBudWxsKSByZXR1cm4gb1trXTsgfSByZXR1cm4gdW5kZWZpbmVk
OyB9CmZ1bmN0aW9uIHRvYXN0KG1zZykgeyBjb25zdCB0ID0gJCgndG9hc3QnKTsgdC50ZXh0Q29u
dGVudCA9IG1zZzsgdC5zdHlsZS5kaXNwbGF5ID0gJ2Jsb2NrJzsgY2xlYXJUaW1lb3V0KHRvYXN0
LmgpOyB0b2FzdC5oID0gc2V0VGltZW91dCgoKSA9PiB0LnN0eWxlLmRpc3BsYXkgPSAnbm9uZScs
IDM1MDApOyB9CmFzeW5jIGZ1bmN0aW9uIHNhZmUocCwgd2hhdCkgeyB0cnkgeyByZXR1cm4gYXdh
aXQgcDsgfSBjYXRjaCAoZSkgeyB0b2FzdCgod2hhdCB8fCAn16nXkteZ15DXlCcpICsgJzogJyAr
IGUubWVzc2FnZSk7IHJldHVybiBudWxsOyB9IH0KZnVuY3Rpb24gZm10TnVtKHYsIGtleSkgewog
IGlmICh2ID09PSB1bmRlZmluZWQgfHwgdiA9PT0gbnVsbCB8fCB2ID09PSAnJykgcmV0dXJuICfi
gJQnOwogIGlmICh0eXBlb2YgdiA9PT0gJ3N0cmluZycpIHsgY29uc3QgbiA9IE51bWJlcih2KTsg
aWYgKHYudHJpbSgpICE9PSAnJyAmJiBpc0Zpbml0ZShuKSkgdiA9IG47IGVsc2UgcmV0dXJuIGVz
Yyh2KTsgfQogIGlmICghaXNOdW0odikpIHJldHVybiBlc2MoSlNPTi5zdHJpbmdpZnkodikpOwog
IGlmIChrZXkgPT09ICdoZWFwJykgcmV0dXJuICh2IC8gMTAyNCkudG9GaXhlZCgwKTsKICBjb25z
dCBhID0gTWF0aC5hYnModik7CiAgY29uc3QgZCA9IGEgPj0gMTAwID8gMCA6IGEgPj0gMTAgPyAx
IDogYSA+PSAxID8gMiA6IDM7CiAgcmV0dXJuICgrdi50b0ZpeGVkKGQpKS50b1N0cmluZygpLnJl
cGxhY2UoJy0nLCAn4oiSJyk7Cn0KZnVuY3Rpb24gbWV0cmljVmFsKG1ldHJpY3MsIGtleSkgewog
IGlmICghbWV0cmljcykgcmV0dXJuIHVuZGVmaW5lZDsKICBsZXQgdiA9IHBpY2sobWV0cmljcywg
a2V5LCBjYW1lbChrZXkpKTsKICBpZiAodiA9PT0gdW5kZWZpbmVkKSB7CiAgICBjb25zdCBhbGlh
cyA9IHsgc25yX2RiOiAnc25yJywgdGhkX3BjdDogJ3RoZCcsIGxvc3NfcGN0OiAnbG9zcycsIGZs
b29yX2RiZnM6ICdmbG9vcicsIGxldmVsX2RiZnM6ICdsZXZlbCcsIHBlYWtfZGJmczogJ3BlYWsn
LCB0ZW1wX2M6ICd0ZW1wJyB9OwogICAgaWYgKGFsaWFzW2tleV0pIHYgPSBtZXRyaWNzW2FsaWFz
W2tleV1dOwogICAgaWYgKHYgPT09IHVuZGVmaW5lZCAmJiBrZXkuc3RhcnRzV2l0aCgncnNzaV8n
KSAmJiBtZXRyaWNzLnJzc2kgJiYgdHlwZW9mIG1ldHJpY3MucnNzaSA9PT0gJ29iamVjdCcpIHYg
PSBtZXRyaWNzLnJzc2lba2V5LnNsaWNlKDUpXTsKICB9CiAgcmV0dXJuIHY7Cn0KZnVuY3Rpb24g
Zm10RnIoZnIpIHsKICBpZiAoIWZyKSByZXR1cm4gJ+KAlCc7CiAgbGV0IHB0cyA9IFtdOwogIGlm
IChBcnJheS5pc0FycmF5KGZyKSkgcHRzID0gZnIubWFwKChwKSA9PiBBcnJheS5pc0FycmF5KHAp
ID8gcCA6IFtwaWNrKHAsICdoeicsICdmJywgJ2ZyZXEnKSwgcGljayhwLCAnZGInLCAnZEInLCAn
dicpXSk7CiAgZWxzZSBpZiAodHlwZW9mIGZyID09PSAnb2JqZWN0JykgcHRzID0gT2JqZWN0Lmtl
eXMoZnIpLm1hcCgoaykgPT4gW051bWJlcihrKSwgZnJba11dKTsKICBwdHMgPSBwdHMuZmlsdGVy
KChwKSA9PiBwWzBdICE9IG51bGwpLnNvcnQoKGEsIGIpID0+IGFbMF0gLSBiWzBdKTsKICBpZiAo
IXB0cy5sZW5ndGgpIHJldHVybiAn4oCUJzsKICByZXR1cm4gJzxkaXYgY2xhc3M9ImZyIj4nICsg
cHRzLm1hcCgocCkgPT4gKHBbMF0gPj0gMTAwMCA/IChwWzBdIC8gMTAwMCkgKyAnaycgOiBwWzBd
KSArICc6ICcgKyBmbXROdW0oTnVtYmVyKHBbMV0pKSApLmpvaW4oJyDCtyAnKSArICc8L2Rpdj4n
Owp9CmZ1bmN0aW9uIGNmZ0NoaXAoaywgdikgewogIGlmIChrID09PSAnbGluaycpIHJldHVybiAn
bGluazogJyArIChMSU5LX05BTUVbdl0gfHwgdik7CiAgaWYgKGsgPT09ICdyYXRlJykgcmV0dXJu
ICh2IC8gMTAwMCkgKyAnIGtIeic7CiAgaWYgKGsgPT09ICdjb2RlYycpIHJldHVybiBTdHJpbmco
dikudG9VcHBlckNhc2UoKTsKICBpZiAoayA9PT0gJ3R4cHdyJykgcmV0dXJuICdUWCAnICsgdiAr
ICcgZEJtJzsKICBpZiAoayA9PT0gJ2NwdScpIHJldHVybiAnQ1BVICcgKyB2ICsgJyBNSHonOwog
IGlmIChrID09PSAnZ2FpbicpIHJldHVybiAnZ2FpbiArJyArIHYgKyAnIGRCJzsKICBpZiAoayA9
PT0gJ2ZyYW1lX21zJykgcmV0dXJuICfXnteh15LXqNeqICcgKyB2ICsgJyBtcyc7CiAgaWYgKGsg
PT09ICdjaCcpIHJldHVybiAn16LXqNeV16UgJyArIHY7CiAgaWYgKGsgPT09ICdibGVfcGh5Jykg
cmV0dXJuICdCTEUgJyArIFN0cmluZyh2KS50b1VwcGVyQ2FzZSgpOwogIGlmIChrID09PSAnd2lm
aV9wcycpIHJldHVybiAncG93ZXItc2F2ZSAnICsgdjsKICByZXR1cm4gayArICc6ICcgKyB2ICsg
KENGR19VTklUW2tdID8gJyAnICsgQ0ZHX1VOSVRba10gOiAnJyk7Cn0KZnVuY3Rpb24gZm10VGlt
ZSh0KSB7CiAgaWYgKCF0KSByZXR1cm4gJ+KAlCc7CiAgY29uc3QgZCA9IG5ldyBEYXRlKHQpOyBp
ZiAoaXNOYU4oZCkpIHJldHVybiBlc2ModCk7CiAgY29uc3QgcCA9IChuKSA9PiBTdHJpbmcobiku
cGFkU3RhcnQoMiwgJzAnKTsKICByZXR1cm4gcChkLmdldERhdGUoKSkgKyAnLicgKyBwKGQuZ2V0
TW9udGgoKSArIDEpICsgJyAnICsgcChkLmdldEhvdXJzKCkpICsgJzonICsgcChkLmdldE1pbnV0
ZXMoKSk7Cn0KCi8qID09PT09IG1vZGVsID09PT09ICovCmNvbnN0IFMgPSB7IGNhdDogeyBzdGFn
ZXM6IFtdLCB0ZXN0czogW10gfSwgYnlJZDoge30sIHN0YXRlOiBudWxsLCBydW5zOiBbXSwgZG9u
ZToge30sIHNlbDogbnVsbCwgc2VsUnVuOiB7fSwgc2NyZWVuOiAndGVzdHMnLCBvcGVuOiB7fSwg
dW5pdHM6IHt9IH07CgpmdW5jdGlvbiBub3JtUnVucyhyKSB7CiAgbGV0IHJ1bnMgPSBBcnJheS5p
c0FycmF5KHIpID8gciA6IChyICYmIChyLnJ1bnMgfHwgci5yZXN1bHRzIHx8IHIuaXRlbXMpKSB8
fCBbXTsKICBpZiAociAmJiByLmRvbmUgJiYgdHlwZW9mIHIuZG9uZSA9PT0gJ29iamVjdCcpIE9i
amVjdC5hc3NpZ24oUy5kb25lLCByLmRvbmUpOwogIHJldHVybiBydW5zLm1hcCgoeCkgPT4gKHsK
ICAgIHJhdzogeCwKICAgIGlkOiBwaWNrKHgsICdydW5JZCcsICdpZCcsICdkaXInLCAncGF0aCcp
LAogICAgdGVzdElkOiBwaWNrKHgsICd0ZXN0SWQnLCAndGVzdCcpLAogICAgdGltZTogcGljayh4
LCAnc3RhcnRlZCcsICd0aW1lJywgJ3N0YXJ0JywgJ3RzJyksCiAgICBib2FyZDogcGljayh4LCAn
Ym9hcmROaWNrJywgJ3R4TmljaycpIHx8ICh4LmJvYXJkcyAmJiB4LmJvYXJkcy50eCAmJiAoeC5i
b2FyZHMudHgubmljayB8fCB4LmJvYXJkcy50eC5wb3J0KSkgfHwgKHgudHggJiYgeC50eC5uaWNr
KSB8fCAodHlwZW9mIHguYm9hcmQgPT09ICdzdHJpbmcnID8geC5ib2FyZCA6ICcnKSB8fCAnJywK
ICAgIHN0YXR1czogcGljayh4LCAnc3RhdGUnLCAnc3RhdHVzJykgfHwgJycsCiAgICBub3Rlczog
eC5ub3RlcyB8fCAnJywKICAgIHN3ZWVwS2V5OiBwaWNrKHgsICdzd2VlcEtleScpIHx8ICh4LnN3
ZWVwICYmIHguc3dlZXAua2V5KSB8fCAoQXJyYXkuaXNBcnJheSh4LnN0ZXBzKSAmJiB4LnN0ZXBz
WzBdICYmIHguc3RlcHNbMF0ua2V5KSB8fCBudWxsLAogICAgc3RlcHM6IChBcnJheS5pc0FycmF5
KHguc3RlcHMpID8geC5zdGVwcyA6IFtdKS5tYXAobm9ybVN0ZXApCiAgfSkpLnNvcnQoKGEsIGIp
ID0+IFN0cmluZyhiLnRpbWUgfHwgJycpLmxvY2FsZUNvbXBhcmUoU3RyaW5nKGEudGltZSB8fCAn
JykpKTsKfQpmdW5jdGlvbiBub3JtU3RlcChzLCBpKSB7CiAgcmV0dXJuIHsKICAgIHJhdzogcywK
ICAgIGk6IHBpY2socywgJ24nLCAnc3RlcCcsICdpbmRleCcpID8/IChpICsgMSksCiAgICBlcnI6
IHMuZXJyIHx8ICcnLAogICAgdmFsdWU6IHBpY2socywgJ3ZhbHVlJywgJ3N3ZWVwVmFsdWUnLCAn
eCcpLAogICAgY2ZnOiBzLmNmZyB8fCBzLmNvbmZpZyB8fCB7fSwKICAgIG1ldHJpY3M6IHMubWV0
cmljcyB8fCBzLmF1dG8gfHwge30sCiAgICBmaWVsZHM6IHMubWFudWFsIHx8IHMuZmllbGRzIHx8
IHt9LAogICAgd2F2OiBwaWNrKHMsICd3YXYnLCAnZmlsZScsICd3YXZGaWxlJykKICB9Owp9CmZ1
bmN0aW9uIGJvYXJkcygpIHsgcmV0dXJuIChTLnN0YXRlICYmIFMuc3RhdGUuYm9hcmRzKSB8fCBb
XTsgfQpmdW5jdGlvbiBib2FyZEJ5KHJvbGUpIHsgcmV0dXJuIGJvYXJkcygpLmZpbmQoKGIpID0+
IChiLnJvbGUgfHwgKGIuc3RhICYmIGIuc3RhLnJvbGUpKSA9PT0gcm9sZSk7IH0KZnVuY3Rpb24g
dHhJbmZvKCkgewogIGNvbnN0IHR4ID0gYm9hcmRCeSgndHgnKTsgaWYgKHR4KSByZXR1cm4geyBi
OiB0eCwgc3RhOiB0eC5zdGEgfHwge30sIHZpYTogJycgfTsKICBjb25zdCByeCA9IGJvYXJkQnko
J3J4Jyk7IGNvbnN0IHJzID0gcnggJiYgcnguc3RhOwogIGNvbnN0IHJlbGF5ZWQgPSAocnggJiYg
cngucmVtb3RlKSB8fCAocnMgJiYgKHJzLnR4IHx8IHJzLnR4U3RhIHx8IHJzLnBlZXJTdGEpKTsK
ICBpZiAocmVsYXllZCkgcmV0dXJuIHsgYjogbnVsbCwgc3RhOiByZWxheWVkLCB2aWE6ICfXk9eo
15og15TXk9eV16DXktecJyB9OwogIHJldHVybiB7IGI6IG51bGwsIHN0YTogbnVsbCwgdmlhOiAn
JyB9Owp9CmZ1bmN0aW9uIGFjdGl2ZVJ1bigpIHsgY29uc3QgciA9IFMuc3RhdGUgJiYgUy5zdGF0
ZS5ydW47IHJldHVybiByICYmIChyLmFjdGl2ZSAhPT0gZmFsc2UpICYmICghci5zdGF0ZSB8fCBy
LnN0YXRlID09PSAncnVubmluZycpICYmIHBpY2sociwgJ3Rlc3RJZCcsICd0ZXN0JykgPyByIDog
bnVsbDsgfQoKLyogPT09PT0gbmF2ID09PT09ICovCmRvY3VtZW50LnF1ZXJ5U2VsZWN0b3JBbGwo
JyNzaWRlIGEnKS5mb3JFYWNoKChhKSA9PiBhLm9uY2xpY2sgPSAoKSA9PiBzaG93KGEuZGF0YXNl
dC5zKSk7CmZ1bmN0aW9uIHNob3cocykgewogIFMuc2NyZWVuID0gczsKICBkb2N1bWVudC5xdWVy
eVNlbGVjdG9yQWxsKCcjc2lkZSBhJykuZm9yRWFjaCgoYSkgPT4gYS5jbGFzc0xpc3QudG9nZ2xl
KCdvbicsIGEuZGF0YXNldC5zID09PSBzKSk7CiAgZG9jdW1lbnQucXVlcnlTZWxlY3RvckFsbCgn
LnNjcicpLmZvckVhY2goKHgpID0+IHguY2xhc3NMaXN0LnRvZ2dsZSgnb24nLCB4LmlkID09PSAn
cy0nICsgcykpOwogIGlmIChzID09PSAncmVzdWx0cycpIGxvYWRSZXN1bHRzKCkudGhlbihyZW5k
ZXJSZXN1bHRzKTsKICBpZiAocyA9PT0gJ2JvYXJkcycpIHJlbmRlckJvYXJkcygpOwogIGlmIChz
ID09PSAnbGl2ZScpIHsgcmVuZGVyTGl2ZUNmZygpOyBkcmF3TGl2ZSgpOyB9CiAgbG9jYXRpb24u
aGFzaCA9IHM7Cn0KCi8qID09PT09IHRvcCBiYXIgPT09PT0gKi8KZnVuY3Rpb24gcmVuZGVyVG9w
KCkgewogIGNvbnN0IHN0ID0gUy5zdGF0ZSB8fCB7fTsKICBjb25zdCB0ID0gdHhJbmZvKCk7IGNv
bnN0IHJ4ID0gYm9hcmRCeSgncngnKTsKICBjb25zdCB0cyA9IHQuc3RhIHx8IHt9OwogIGNvbnN0
IHR4T2sgPSAhISh0LmIgPyB0LmIub2sgIT09IGZhbHNlIDogdC5zdGEpOwogIGNvbnN0IHR4UGFy
dHMgPSBbdC5iID8gdC5iLm5pY2sgfHwgdC5iLnBvcnQgOiAnJywgdC5iICYmIHQuYi5uaWNrID8g
dC5iLnBvcnQgOiAnJywgdHMuZncgPyAnZncgJyArIHRzLmZ3IDogKHQuYiAmJiB0LmIuZncgPyAn
ZncgJyArIHQuYi5mdyA6ICcnKSwKICAgIHRzLmxpbmsgfHwgKHRzLmNmZyAmJiB0cy5jZmcubGlu
aykgPyAoTElOS19OQU1FW3RzLmxpbmsgfHwgdHMuY2ZnLmxpbmtdIHx8IHRzLmxpbmsgfHwgdHMu
Y2ZnLmxpbmspIDogJycsIGlzTnVtKHRzLnRlbXBDKSA/IGZtdE51bSh0cy50ZW1wQykgKyAnIMKw
QycgOiAnJywgdC52aWFdLmZpbHRlcihCb29sZWFuKTsKICAkKCdzdFR4JykuaW5uZXJIVE1MID0g
JzxzcGFuIGNsYXNzPSJkb3QgJyArICh0eE9rID8gJ29uJyA6ICcnKSArICciPjwvc3Bhbj48c3Bh
bj7Xntep15PXqDogJyArICh0eFBhcnRzLmxlbmd0aCA/IGVzYyh0eFBhcnRzLmpvaW4oJyDCtyAn
KSkgOiAn15zXkCDXnteX15XXkdeoJykgKyAnPC9zcGFuPic7CiAgY29uc3QgcnMgPSAocnggJiYg
cnguc3RhKSB8fCB7fTsKICAkKCdzdFJ4JykuaW5uZXJIVE1MID0gJzxzcGFuIGNsYXNzPSJkb3Qg
JyArIChyeCAmJiByeC5vayAhPT0gZmFsc2UgPyAnb24nIDogJycpICsgJyI+PC9zcGFuPjxzcGFu
PteT15XXoNeS15w6ICcgKwogICAgKHJ4ID8gZXNjKFtyeC5uaWNrIHx8IHJ4LnBvcnQsIHJ4Lm5p
Y2sgPyByeC5wb3J0IDogJycsIHJ4LmZ3IHx8IHJzLmZ3ID8gJ2Z3ICcgKyAocnguZncgfHwgcnMu
ZncpIDogJycsIHJzLnBlZXIgPyAocnMucGVlciA9PT0gJ2Nvbm5lY3RlZCcgPyAn157Xl9eV15HX
qCDXnNee16nXk9eoJyA6IHJzLnBlZXIgPT09ICdzZWFyY2hpbmcnID8gJ9ee15fXpNepINee16nX
k9eoJyA6ICfXkNeZ158g157XqdeT16gnKSA6ICcnXS5maWx0ZXIoQm9vbGVhbikuam9pbignIMK3
ICcpKSA6ICfXnNeQINee15fXldeR16gnKSArICc8L3NwYW4+JzsKICBjb25zdCBsb3NzID0gbG9z
c1BjdChycyk7CiAgJCgnc3RMaW5rJykuaW5uZXJIVE1MID0gcnggPyAnUlNTSSAnICsgZm10TnVt
KHJzLnJzc2kpICsgJyBkQm0gwrcgbG9zcyAnICsgZm10TnVtKGxvc3MpICsgJyAlIMK3ICcgKyBm
bXROdW0ocnMua2JwcykgKyAnIGticHMgwrcgaml0dGVyICcgKyBmbXROdW0ocnMuaml0dGVyTXMp
ICsgJyBtcycgOiAnJzsKICAkKCdzdERlbW8nKS5pbm5lckhUTUwgPSBzdC5kZW1vID8gJzxzcGFu
IGNsYXNzPSJiYWRnZSI+157XpteRINeU15PXktee15Q8L3NwYW4+JyA6ICcnOwogICQoJ3Zlcicp
LnRleHRDb250ZW50ID0gc3QudmVyc2lvbiA/ICd2JyArIHN0LnZlcnNpb24gOiAnJzsKfQpjb25z
dCBsb3NzSGlzdCA9IHt9OwpmdW5jdGlvbiBsb3NzUGN0KHN0YSkgewogIGlmICghc3RhKSByZXR1
cm4gdW5kZWZpbmVkOwogIGlmIChpc051bShzdGEubG9zc1BjdCkpIHJldHVybiBzdGEubG9zc1Bj
dDsKICBjb25zdCByeCA9IHN0YS5yeFBrdHMsIGxvID0gc3RhLmxvc3RQa3RzOyBpZiAoIWlzTnVt
KHJ4KSB8fCAhaXNOdW0obG8pKSByZXR1cm4gdW5kZWZpbmVkOwogIGNvbnN0IHByZXYgPSBsb3Nz
SGlzdC5wOyBsb3NzSGlzdC5wID0geyByeCwgbG8gfTsKICBpZiAocHJldiAmJiByeCA+PSBwcmV2
LnJ4ICYmIGxvID49IHByZXYubG8pIHsgY29uc3QgZCA9IChyeCAtIHByZXYucngpICsgKGxvIC0g
cHJldi5sbyk7IGlmIChkID4gMCkgeyBsb3NzSGlzdC52ID0gMTAwICogKGxvIC0gcHJldi5sbykg
LyBkOyByZXR1cm4gbG9zc0hpc3QudjsgfSByZXR1cm4gbG9zc0hpc3QudjsgfQogIHJldHVybiBy
eCArIGxvID4gMCA/IDEwMCAqIGxvIC8gKHJ4ICsgbG8pIDogMDsKfQoKLyogPT09PT0gdGVzdHMg
c2NyZWVuID09PT09ICovCmZ1bmN0aW9uIHJlbmRlclRyZWUoKSB7CiAgY29uc3QgZWwgPSAkKCd0
cmVlJyk7IGxldCBoID0gJyc7CiAgY29uc3QgYXIgPSBhY3RpdmVSdW4oKTsgY29uc3QgYXJUZXN0
ID0gYXIgJiYgcGljayhhciwgJ3Rlc3RJZCcsICd0ZXN0Jyk7CiAgZm9yIChjb25zdCBzdCBvZiBT
LmNhdC5zdGFnZXMpIHsKICAgIGNvbnN0IHRzID0gUy5jYXQudGVzdHMuZmlsdGVyKCh0KSA9PiBT
dHJpbmcodC5zdGFnZSkgPT09IFN0cmluZyhzdC5pZCkpOwogICAgY29uc3QgZG4gPSB0cy5maWx0
ZXIoKHQpID0+IFMuZG9uZVt0LmlkXSkubGVuZ3RoOwogICAgY29uc3Qgb3BlbiA9IFMub3Blbltz
dC5pZF0gIT09IGZhbHNlOwogICAgaCArPSAnPGRpdiBjbGFzcz0ic3RnIj48ZGl2IGNsYXNzPSJo
IiBkYXRhLXN0PSInICsgZXNjKHN0LmlkKSArICciPicgKyAob3BlbiA/ICfilr4nIDogJ+KWuCcp
ICsgJyAnICsgZXNjKHN0LmlkKSArICcgwrcgPGI+JyArIGVzYyhzdC5uYW1lKSArICc8L2I+IDxz
cGFuIGNsYXNzPSJudW0iPignICsgZG4gKyAnLycgKyB0cy5sZW5ndGggKyAnKTwvc3Bhbj48L2Rp
dj4nOwogICAgaWYgKG9wZW4pIGZvciAoY29uc3QgdCBvZiB0cykgewogICAgICBoICs9ICc8ZGl2
IGNsYXNzPSJ0aScgKyAoUy5zZWwgPT09IHQuaWQgPyAnIG9uJyA6ICcnKSArICciIGRhdGEtdD0i
JyArIGVzYyh0LmlkKSArICciPjxzcGFuIGNsYXNzPSJjayI+JyArIChTLmRvbmVbdC5pZF0gPyAn
4piRJyA6ICfimJAnKSArICc8L3NwYW4+PHNwYW4+JyArIGJpZGkodC50aXRsZSkgKyAoYXJUZXN0
ID09PSB0LmlkID8gJyA8c3BhbiBjbGFzcz0ibXUiPsK3INeo16U8L3NwYW4+JyA6ICcnKSArICc8
L3NwYW4+PC9kaXY+JzsKICAgIH0KICAgIGggKz0gJzwvZGl2Pic7CiAgfQogIGVsLmlubmVySFRN
TCA9IGg7CiAgZWwucXVlcnlTZWxlY3RvckFsbCgnLmgnKS5mb3JFYWNoKCh4KSA9PiB4Lm9uY2xp
Y2sgPSAoKSA9PiB7IFMub3Blblt4LmRhdGFzZXQuc3RdID0gIShTLm9wZW5beC5kYXRhc2V0LnN0
XSAhPT0gZmFsc2UpOyByZW5kZXJUcmVlKCk7IH0pOwogIGVsLnF1ZXJ5U2VsZWN0b3JBbGwoJy50
aScpLmZvckVhY2goKHgpID0+IHgub25jbGljayA9ICgpID0+IHsgUy5zZWwgPSB4LmRhdGFzZXQu
dDsgcmVuZGVyVHJlZSgpOyByZW5kZXJEZXRhaWwoKTsgfSk7Cn0KZnVuY3Rpb24gcnVuc0Zvcih0
ZXN0SWQpIHsgcmV0dXJuIFMucnVucy5maWx0ZXIoKHIpID0+IHIudGVzdElkID09PSB0ZXN0SWQp
OyB9CmZ1bmN0aW9uIHN0ZXBDb2xLZXkodCwgcnVuKSB7IHJldHVybiAodC5zd2VlcCAmJiB0LnN3
ZWVwLmtleSkgfHwgKHJ1biAmJiBydW4uc3dlZXBLZXkpIHx8IG51bGw7IH0KCmZ1bmN0aW9uIHJl
bmRlckRldGFpbCgpIHsKICBjb25zdCB0ID0gUy5ieUlkW1Muc2VsXTsgY29uc3QgZWwgPSAkKCdk
ZXQnKTsKICBpZiAoIXQpIHsgZWwuaW5uZXJIVE1MID0gJzxkaXYgY2xhc3M9ImVtcHR5Ij7XkdeX
16gg15HXk9eZ16fXlCDXnteU16jXqdeZ157XlC48L2Rpdj4nOyByZXR1cm47IH0KICBjb25zdCBh
ciA9IGFjdGl2ZVJ1bigpOyBjb25zdCBydW5uaW5nID0gYXIgJiYgcGljayhhciwgJ3Rlc3RJZCcs
ICd0ZXN0JykgPT09IHQuaWQ7CiAgY29uc3QgYnVzeU90aGVyID0gYXIgJiYgIXJ1bm5pbmc7CiAg
Y29uc3QgcnVucyA9IHJ1bnNGb3IodC5pZCk7CiAgbGV0IHJ1biA9IG51bGw7CiAgaWYgKHJ1bm5p
bmcpIHJ1biA9IHJ1bnMuZmluZCgocikgPT4gU3RyaW5nKHIuaWQpID09PSBTdHJpbmcocGljayhh
ciwgJ2lkJywgJ3J1bklkJykpKSB8fCBudWxsOwogIGVsc2UgeyBjb25zdCB3YW50ID0gUy5zZWxS
dW5bdC5pZF07IHJ1biA9IHJ1bnMuZmluZCgocikgPT4gci5pZCA9PT0gd2FudCkgfHwgcnVuc1sw
XSB8fCBudWxsOyB9CiAgbGV0IGggPSAnPGgxPicgKyBiaWRpKHQudGl0bGUpICsgJzwvaDE+PGRp
diBjbGFzcz0ibXUgeHMgbHRyIiBzdHlsZT0idGV4dC1hbGlnbjpyaWdodCI+JyArIGVzYyh0Lmlk
KSArICc8L2Rpdj4nOwogIGggKz0gJzxkaXYgY2xhc3M9IndoeSI+JyArIGJpZGkodC53aHkpICsg
JzwvZGl2Pic7CiAgaCArPSAnPGgyPtee15Qg16LXldep15nXnTwvaDI+PG9sIGNsYXNzPSJzZXR1
cCI+JyArICh0LnNldHVwIHx8IFtdKS5tYXAoKHMpID0+ICc8bGk+JyArIGJpZGkocykgKyAnPC9s
aT4nKS5qb2luKCcnKSArICc8L29sPic7CiAgaCArPSAnPGRpdiBjbGFzcz0iY2hpcHMiPic7CiAg
Zm9yIChjb25zdCBrIG9mIE9iamVjdC5rZXlzKHQucGFyYW1zIHx8IHt9KSkgaCArPSAnPHNwYW4g
Y2xhc3M9ImNoaXAiPicgKyBlc2MoY2ZnQ2hpcChrLCB0LnBhcmFtc1trXSkpICsgJzwvc3Bhbj4n
OwogIGlmICh0LnN3ZWVwKSBoICs9ICc8c3BhbiBjbGFzcz0iY2hpcCBzdyI+JyArIGVzYyh0LnN3
ZWVwLmtleSkgKyAnOiAnICsgZXNjKHQuc3dlZXAudmFsdWVzLmpvaW4oJyDihpIgJykpICsgKENG
R19VTklUW3Quc3dlZXAua2V5XSA/ICcgJyArIENGR19VTklUW3Quc3dlZXAua2V5XSA6ICcnKSAr
ICc8L3NwYW4+JzsKICBpZiAodC5tYW51YWxfc3dlZXApIGggKz0gJzxzcGFuIGNsYXNzPSJjaGlw
IHN3Ij7Xptei15PXmdedINeZ15PXoNeZ15nXnSAoJyArIGVzYygoTUFOVUFMW3QubWFudWFsX3N3
ZWVwLmZpZWxkXSB8fCBbdC5tYW51YWxfc3dlZXAuZmllbGRdKVswXSkgKyAnKTogJyArIGVzYyh0
Lm1hbnVhbF9zd2VlcC52YWx1ZXMuam9pbignIMK3ICcpKSArICc8L3NwYW4+JzsKICBoICs9ICc8
c3BhbiBjbGFzcz0iY2hpcCI+JyArIGVzYyh0LnN0ZXBfcykgKyAnINepXCcg15zXm9ecINem16LX
kzwvc3Bhbj48c3BhbiBjbGFzcz0iY2hpcCI+15DXldeqOiAnICsgZXNjKFNJR05BTF9OQU1FW3Qu
c2lnbmFsXSB8fCB0LnNpZ25hbCkgKyAnPC9zcGFuPjwvZGl2Pic7CiAgLy8gcnVuIGNvbnRyb2xz
CiAgaCArPSAnPGRpdiBjbGFzcz0icm93IiBzdHlsZT0ibWFyZ2luOjZweCAwIj4nOwogIGlmIChy
dW5uaW5nKSBoICs9ICc8YnV0dG9uIGlkPSJiU3RvcCI+4o+5INei16bXldeoPC9idXR0b24+JzsK
ICBlbHNlIGggKz0gJzxidXR0b24gY2xhc3M9InByaSIgaWQ9ImJSdW4iJyArIChidXN5T3RoZXIg
PyAnIGRpc2FibGVkIHRpdGxlPSLXkdeT15nXp9eUINeQ15fXqNeqINeo16bXlCInIDogJycpICsg
Jz7ilrYg15TXqNelPC9idXR0b24+JzsKICBpZiAocnVubmluZykgewogICAgY29uc3QgdG90ID0g
KGlzTnVtKGFyLnN0ZXBzKSA/IGFyLnN0ZXBzIDogcGljayhhciwgJ3RvdGFsJywgJ29mJykpIHx8
ICh0LnN3ZWVwID8gdC5zd2VlcC52YWx1ZXMubGVuZ3RoIDogMSk7CiAgICBjb25zdCBjdXIgPSBN
YXRoLm1heCgxLCBwaWNrKGFyLCAnc3RlcCcpIHx8IDEpOyAvLyAxLWJhc2VkIChob3N0IFJ1blN0
ZXApCiAgICBjb25zdCBwY3QgPSBNYXRoLm1pbigxMDAsIDEwMCAqIChjdXIgLSAxKSAvIE1hdGgu
bWF4KDEsIHRvdCkpOwogICAgY29uc3QgcGggPSBwaWNrKGFyLCAncGhhc2UnKSB8fCAnJzsgY29u
c3QgbGVmdCA9IGlzTnVtKGFyLnNlY3NMZWZ0KSAmJiBhci5zZWNzTGVmdCA+IDAgPyAnIMK3ICcg
KyBmbXROdW0oYXIuc2Vjc0xlZnQpICsgJyBzJyA6ICcnOwogICAgaCArPSAnPHNwYW4gY2xhc3M9
Im51bSBzbSI+16bXoteTICcgKyBNYXRoLm1pbihjdXIsIHRvdCkgKyAnLycgKyB0b3QgKyAnPC9z
cGFuPjxkaXYgY2xhc3M9InByb2ciPjxpIHN0eWxlPSJ3aWR0aDonICsgcGN0LnRvRml4ZWQoMCkg
KyAnJSI+PC9pPjwvZGl2PjxzcGFuIGNsYXNzPSJtdSBzbSI+JyArIGJpZGkoKFBIQVNFX05BTUVb
cGhdIHx8IHBoKSArIGxlZnQpICsgKGFyLm1zZyA/ICcgwrcgJyArIGVzYyhhci5tc2cpIDogJycp
ICsgJzwvc3Bhbj4nOwogIH0gZWxzZSBpZiAocnVucy5sZW5ndGgpIHsKICAgIGggKz0gJzxzcGFu
IGNsYXNzPSJtdSBzbSI+16jXmdem15Q6PC9zcGFuPjxzZWxlY3QgaWQ9InJ1blNlbCI+JyArIHJ1
bnMubWFwKChyKSA9PiAnPG9wdGlvbiB2YWx1ZT0iJyArIGVzYyhyLmlkKSArICciJyArIChydW4g
JiYgci5pZCA9PT0gcnVuLmlkID8gJyBzZWxlY3RlZCcgOiAnJykgKyAnPicgKyBlc2MoZm10VGlt
ZShyLnRpbWUpKSArIChyLmJvYXJkID8gJyDCtyAnICsgZXNjKHIuYm9hcmQpIDogJycpICsgJyDC
tyAnICsgci5zdGVwcy5sZW5ndGggKyAnINem16LXk9eZ1508L29wdGlvbj4nKS5qb2luKCcnKSAr
ICc8L3NlbGVjdD4nOwogIH0KICBoICs9ICc8L2Rpdj4nOwogIGlmIChydW5uaW5nICYmIHQuc2ln
bmFsID09PSAnc3BlZWNoJykgaCArPSAnPGRpdiBjbGFzcz0icHJvbXB0Ij7Xk9eR16gg16LXm9ep
15nXlSwg15HXp9eV15wg16jXkteZ15wsINeQ16og15DXldeq15Ug157Xqdek15gg15HXm9ecINem
16LXky48L2Rpdj4nOwogIGlmIChydW5uaW5nICYmIHBpY2soYXIsICdwaGFzZScpID09PSAnd2Fp
dCcpIGggKz0gJzxkaXYgY2xhc3M9InByb21wdCI+15vXldeV158g16LXm9ep15nXlTogPGI+JyAr
IGVzYyhhci5tc2cgfHwgJycpICsgJzwvYj4gJm5ic3A7IDxidXR0b24gY2xhc3M9InByaSIgaWQ9
ImJOZXh0Ij7XlNee16nXmiDilrY8L2J1dHRvbj48L2Rpdj4nOwogIGVsc2UgaWYgKHJ1bm5pbmcg
JiYgdC5tYW51YWxfc3dlZXApIGggKz0gJzxkaXYgY2xhc3M9InByb21wdCI+16bXoteT15nXnSDX
mdeT16DXmdeZ1506INeU16jXmdem15Qg16rXotem15XXqCDXnNek16DXmSDXm9ecINei16jXmiDX
ldeq15fXm9eUINecIteU157XqdeaIi48L2Rpdj4nOwogIC8vIHN0ZXAgdGFibGUKICBpZiAocnVu
ICYmIHJ1bi5zdGVwcy5sZW5ndGgpIGggKz0gc3RlcFRhYmxlKHQsIHJ1bik7CiAgZWxzZSBoICs9
ICc8ZGl2IGNsYXNzPSJlbXB0eSI+JyArIChydW5uaW5nID8gJ9ee157XqteZ158g15zXptei15Mg
15TXqNeQ16nXldef4oCmJyA6ICfXoteV15Mg15zXkCDXlNeV16jXpS4nKSArICc8L2Rpdj4nOwog
IGlmIChydW4pIGggKz0gJzxkaXYgc3R5bGU9Im1hcmdpbi10b3A6MTBweCI+PGRpdiBjbGFzcz0i
bXUgc20iPteU16LXqNeV16og15zXqNeZ16bXlCDinI48L2Rpdj48dGV4dGFyZWEgaWQ9InJ1bk5v
dGVzIiByb3dzPSIyIiBzdHlsZT0id2lkdGg6MTAwJSI+JyArIGVzYyhydW4ubm90ZXMpICsgJzwv
dGV4dGFyZWE+PC9kaXY+JzsKICBoICs9ICc8ZGl2IGNsYXNzPSJyb3ciIHN0eWxlPSJtYXJnaW4t
dG9wOjEycHgiPjxsYWJlbCBjbGFzcz0icm93Ij48aW5wdXQgdHlwZT0iY2hlY2tib3giIGlkPSJj
RG9uZSInICsgKFMuZG9uZVt0LmlkXSA/ICcgY2hlY2tlZCcgOiAnJykgKyAnPiDXodee158g15vX
kdeV16bXojwvbGFiZWw+PC9kaXY+JzsKICBlbC5pbm5lckhUTUwgPSBoOwogIGNvbnN0IGJSID0g
JCgnYlJ1bicpOyBpZiAoYlIpIGJSLm9uY2xpY2sgPSBhc3luYyAoKSA9PiB7IGJSLmRpc2FibGVk
ID0gdHJ1ZTsgY29uc3QgciA9IGF3YWl0IHNhZmUoYXBpLnJ1bih0LmlkKSwgJ9eU16jXpteUJyk7
IGlmIChyICYmIHIub2sgPT09IGZhbHNlKSB7IHRvYXN0KCfXnNeQINeU15XXqNelOiAnICsgKHIu
ZXJyIHx8ICcnKSk7IGJSLmRpc2FibGVkID0gZmFsc2U7IH0gcG9sbCgpOyB9OwogIGNvbnN0IGJT
ID0gJCgnYlN0b3AnKTsgaWYgKGJTKSBiUy5vbmNsaWNrID0gYXN5bmMgKCkgPT4geyBhd2FpdCBz
YWZlKGFwaS5zdG9wKCksICfXotem15nXqNeUJyk7IHBvbGwoKTsgfTsKICBjb25zdCBiTiA9ICQo
J2JOZXh0Jyk7IGlmIChiTikgYk4ub25jbGljayA9IGFzeW5jICgpID0+IHsgYk4uZGlzYWJsZWQg
PSB0cnVlOyBhd2FpdCBzYWZlKGFwaS5uZXh0KCksICfXlNee16nXmicpOyBwb2xsKCk7IH07CiAg
Y29uc3QgcnMgPSAkKCdydW5TZWwnKTsgaWYgKHJzKSBycy5vbmNoYW5nZSA9ICgpID0+IHsgUy5z
ZWxSdW5bdC5pZF0gPSBycy52YWx1ZTsgcmVuZGVyRGV0YWlsKCk7IH07CiAgJCgnY0RvbmUnKS5v
bmNoYW5nZSA9IGFzeW5jIChlKSA9PiB7IFMuZG9uZVt0LmlkXSA9IGUudGFyZ2V0LmNoZWNrZWQ7
IHJlbmRlclRyZWUoKTsgYXdhaXQgc2FmZShhcGkuZG9uZSh0LmlkLCBlLnRhcmdldC5jaGVja2Vk
KSwgJ9eh15nXnteV158nKTsgfTsKICBjb25zdCBybiA9ICQoJ3J1bk5vdGVzJyk7IGlmIChybikg
cm4ub25jaGFuZ2UgPSBhc3luYyAoKSA9PiB7IHJ1bi5ub3RlcyA9IHJuLnZhbHVlOyBjb25zdCBy
ID0gYXdhaXQgc2FmZShhcGkuc3RlcChydW4uaWQsIDAsIHsgbm90ZXM6IHJuLnZhbHVlIH0pLCAn
15TXoteo15XXqicpOyBpZiAociAmJiByLm9rID09PSBmYWxzZSkgdG9hc3Qoci5lcnJvciB8fCBy
Lm1zZyB8fCAn15zXkCDXoNep157XqCcpOyB9OwogIHdpcmVTdGVwVGFibGUoZWwsIHQsIHJ1bik7
Cn0KZnVuY3Rpb24gc3RlcFRhYmxlKHQsIHJ1bikgewogIGNvbnN0IGFyID0gYWN0aXZlUnVuKCk7
IGNvbnN0IGN1clN0ZXAgPSBhciAmJiBwaWNrKGFyLCAnc3RlcCcsICdjdXInKTsKICBjb25zdCBz
ayA9IHN0ZXBDb2xLZXkodCwgcnVuKTsKICBjb25zdCBtcyA9IHQubWFudWFsX3N3ZWVwOwogIGNv
bnN0IG1hbnVhbCA9ICh0Lm1hbnVhbCB8fCBbXSkuZmlsdGVyKChtKSA9PiBtICE9PSAncmF0aW5n
JyAmJiBtICE9PSAnbm90ZXMnKTsKICBjb25zdCBoYXNSYXRpbmcgPSB0cnVlOyAvLyBsaXN0ZW5p
bmcgc2NvcmUgaXMgb2ZmZXJlZCBvbiBldmVyeSBzdGVwCiAgY29uc3QgaGFzTm90ZXMgPSAodC5t
YW51YWwgfHwgW10pLmluY2x1ZGVzKCdub3RlcycpIHx8ICEhbXM7CiAgbGV0IGggPSAnPHRhYmxl
IGNsYXNzPSJzdCI+PHRoZWFkPjx0cj48dGg+IzwvdGg+JzsKICBpZiAoc2spIGggKz0gJzx0aD4n
ICsgZXNjKHNrKSArIChDRkdfVU5JVFtza10gPyAnPHNwYW4gY2xhc3M9InUiPicgKyBDRkdfVU5J
VFtza10gKyAnPC9zcGFuPicgOiAnJykgKyAnPC90aD4nOwogIGZvciAoY29uc3QgbSBvZiB0Lm1l
dHJpY3MpIGggKz0gJzx0aD4nICsgZXNjKChNRVRSSUNTW21dIHx8IFttXSlbMF0pICsgJzxzcGFu
IGNsYXNzPSJ1Ij4nICsgZXNjKFMudW5pdHNbbV0gfHwgKE1FVFJJQ1NbbV0gfHwgWycnLCAnJ10p
WzFdKSArICc8L3NwYW4+PC90aD4nOwogIGZvciAoY29uc3QgbSBvZiBtYW51YWwpIGggKz0gJzx0
aD4nICsgZXNjKChNQU5VQUxbbV0gfHwgW21dKVswXSkgKyAnIOKcjjxzcGFuIGNsYXNzPSJ1Ij4n
ICsgZXNjKChNQU5VQUxbbV0gfHwgWycnLCAnJ10pWzFdKSArICc8L3NwYW4+PC90aD4nOwogIGlm
IChoYXNSYXRpbmcpIGggKz0gJzx0aD7wn46nIDEtNTwvdGg+JzsKICBpZiAoaGFzTm90ZXMpIGgg
Kz0gJzx0aD7XlNei16jXldeqIOKcjjwvdGg+JzsKICBoICs9ICc8L3RyPjwvdGhlYWQ+PHRib2R5
Pic7CiAgcnVuLnN0ZXBzLmZvckVhY2goKHMsIGlkeCkgPT4gewogICAgaCArPSAnPHRyJyArIChj
dXJTdGVwID09PSBzLmkgJiYgYXIgPyAnIGNsYXNzPSJjdXIiJyA6ICcnKSArICcgZGF0YS1zdGVw
PSInICsgZXNjKHMuaSkgKyAnIj48dGQgY2xhc3M9Im4gbXUiJyArIChzLmVyciA/ICcgdGl0bGU9
IicgKyBlc2Mocy5lcnIpICsgJyInIDogJycpICsgJz4nICsgKGlkeCArIDEpICsgKHMuZXJyID8g
JyA8c3BhbiBjbGFzcz0ieHMiPignICsgZXNjKHMuZXJyKSArICcpPC9zcGFuPicgOiAnJykgKyAn
PC90ZD4nOwogICAgaWYgKHNrKSBoICs9ICc8dGQgY2xhc3M9Im4iPicgKyBmbXROdW0ocy52YWx1
ZSAhPT0gdW5kZWZpbmVkID8gcy52YWx1ZSA6IHMuY2ZnW3NrXSkgKyAnPC90ZD4nOwogICAgZm9y
IChjb25zdCBtIG9mIHQubWV0cmljcykgaCArPSBtID09PSAnZnInID8gJzx0ZD4nICsgZm10RnIo
bWV0cmljVmFsKHMubWV0cmljcywgJ2ZyJykpICsgJzwvdGQ+JyA6ICc8dGQgY2xhc3M9Im4iPicg
KyBmbXROdW0obWV0cmljVmFsKHMubWV0cmljcywgbSksIG0pICsgJzwvdGQ+JzsKICAgIGZvciAo
Y29uc3QgbSBvZiBtYW51YWwpIHsKICAgICAgbGV0IHYgPSBzLmZpZWxkc1ttXTsgaWYgKHYgPT09
IHVuZGVmaW5lZCB8fCB2ID09PSBudWxsKSB2ID0gJyc7CiAgICAgIGNvbnN0IGRsID0gbXMgJiYg
bXMuZmllbGQgPT09IG0gPyAnIGxpc3Q9ImRsLScgKyBlc2MobSkgKyAnIiBwbGFjZWhvbGRlcj0i
JyArIGVzYyhtcy52YWx1ZXNbaWR4XSAhPT0gdW5kZWZpbmVkID8gbXMudmFsdWVzW2lkeF0gOiAn
JykgKyAnIicgOiAnJzsKICAgICAgY29uc3QgdHh0ID0gbSA9PT0gJ29ic3RhY2xlJzsKICAgICAg
aCArPSAnPHRkPjxpbnB1dCBkYXRhLWY9IicgKyBtICsgJyIgdmFsdWU9IicgKyBlc2ModikgKyAn
IicgKyAodHh0ID8gJyBjbGFzcz0idyInIDogJyBpbnB1dG1vZGU9ImRlY2ltYWwiIGNsYXNzPSJu
dW0iJykgKyBkbCArICc+PC90ZD4nOwogICAgfQogICAgaWYgKGhhc1JhdGluZykgewogICAgICBj
b25zdCByID0gcy5maWVsZHMucmF0aW5nOwogICAgICBoICs9ICc8dGQgc3R5bGU9IndoaXRlLXNw
YWNlOm5vd3JhcCI+JyArIChzLndhdiA/ICc8YnV0dG9uIGNsYXNzPSJ4cyIgZGF0YS1wbGF5PSIn
ICsgZXNjKHMud2F2KSArICciIHRpdGxlPSLXoNeS158g15DXqiDXlNeU16fXnNeY15Qg16nXnCDX
lNem16LXkyI+4pa2PC9idXR0b24+ICcgOiAnJykgKwogICAgICAgICc8c2VsZWN0IGRhdGEtZj0i
cmF0aW5nIj48b3B0aW9uIHZhbHVlPSIiPjwvb3B0aW9uPicgKyBbMSwgMiwgMywgNCwgNV0ubWFw
KChuKSA9PiAnPG9wdGlvbicgKyAoU3RyaW5nKHIpID09PSBTdHJpbmcobikgPyAnIHNlbGVjdGVk
JyA6ICcnKSArICc+JyArIG4gKyAnPC9vcHRpb24+Jykuam9pbignJykgKyAnPC9zZWxlY3Q+PC90
ZD4nOwogICAgfQogICAgaWYgKGhhc05vdGVzKSB7CiAgICAgIGxldCB2ID0gcy5maWVsZHMubm90
ZXM7IGlmICh2ID09IG51bGwpIHYgPSAnJzsKICAgICAgY29uc3QgZGwgPSBtcyAmJiBtcy5maWVs
ZCA9PT0gJ25vdGVzJyA/ICcgbGlzdD0iZGwtbm90ZXMiIHBsYWNlaG9sZGVyPSInICsgZXNjKG1z
LnZhbHVlc1tpZHhdICE9PSB1bmRlZmluZWQgPyBtcy52YWx1ZXNbaWR4XSA6ICcnKSArICciJyA6
ICcnOwogICAgICBoICs9ICc8dGQ+PGlucHV0IGNsYXNzPSJ3IiBkYXRhLWY9Im5vdGVzIiB2YWx1
ZT0iJyArIGVzYyh2KSArICciJyArIGRsICsgJz48L3RkPic7CiAgICB9CiAgICBoICs9ICc8L3Ry
Pic7CiAgfSk7CiAgaCArPSAnPC90Ym9keT48L3RhYmxlPic7CiAgaWYgKG1zKSBoICs9ICc8ZGF0
YWxpc3QgaWQ9ImRsLScgKyBlc2MobXMuZmllbGQpICsgJyI+JyArIG1zLnZhbHVlcy5tYXAoKHYp
ID0+ICc8b3B0aW9uIHZhbHVlPSInICsgZXNjKHYpICsgJyI+Jykuam9pbignJykgKyAnPC9kYXRh
bGlzdD4nOwogIHJldHVybiBoOwp9CmZ1bmN0aW9uIHdpcmVTdGVwVGFibGUoZWwsIHQsIHJ1bikg
ewogIGlmICghcnVuKSByZXR1cm47CiAgZWwucXVlcnlTZWxlY3RvckFsbCgndGFibGUuc3QgdHJb
ZGF0YS1zdGVwXScpLmZvckVhY2goKHRyKSA9PiB7CiAgICBjb25zdCBzdGVwID0gdHIuZGF0YXNl
dC5zdGVwOyBjb25zdCBzdGVwTiA9IGlzRmluaXRlKE51bWJlcihzdGVwKSkgPyBOdW1iZXIoc3Rl
cCkgOiBzdGVwOwogICAgdHIucXVlcnlTZWxlY3RvckFsbCgnW2RhdGEtZl0nKS5mb3JFYWNoKChp
bnApID0+IHsKICAgICAgY29uc3Qgc2F2ZSA9IGFzeW5jICgpID0+IHsKICAgICAgICBjb25zdCBm
ID0gaW5wLmRhdGFzZXQuZjsgbGV0IHYgPSBpbnAudmFsdWUudHJpbSgpOwogICAgICAgIGlmIChp
bnAucGxhY2Vob2xkZXIgJiYgdiA9PT0gJycgJiYgZG9jdW1lbnQuYWN0aXZlRWxlbWVudCAhPT0g
aW5wKSByZXR1cm47CiAgICAgICAgaWYgKHYgIT09ICcnICYmIGYgIT09ICdub3RlcycgJiYgZiAh
PT0gJ29ic3RhY2xlJyAmJiBpc0Zpbml0ZShOdW1iZXIodikpKSB2ID0gTnVtYmVyKHYpOwogICAg
ICAgIGNvbnN0IHMgPSBydW4uc3RlcHMuZmluZCgoeCkgPT4gU3RyaW5nKHguaSkgPT09IFN0cmlu
ZyhzdGVwKSk7IGlmIChzKSBzLmZpZWxkc1tmXSA9IHY7CiAgICAgICAgY29uc3Qgb2sgPSBhd2Fp
dCBzYWZlKGFwaS5zdGVwKHJ1bi5pZCwgc3RlcE4sIHsgW2ZdOiB2IH0pLCAn16nXnteZ16jXlCcp
OwogICAgICAgIGlmIChvayAmJiBvay5vayA9PT0gZmFsc2UpIHRvYXN0KCfXnNeQINeg16nXnteo
OiAnICsgKG9rLmVyciB8fCBvay5lcnJvciB8fCAnJykpOyBlbHNlIGlmIChvaykgeyBpbnAuc3R5
bGUuYm9yZGVyQ29sb3IgPSAnIzNkNWE4YSc7IHNldFRpbWVvdXQoKCkgPT4gaW5wLnN0eWxlLmJv
cmRlckNvbG9yID0gJycsIDYwMCk7IH0KICAgICAgfTsKICAgICAgaW5wLmFkZEV2ZW50TGlzdGVu
ZXIoJ2NoYW5nZScsIHNhdmUpOwogICAgICBpZiAoaW5wLnRhZ05hbWUgPT09ICdJTlBVVCcgJiYg
aW5wLnBsYWNlaG9sZGVyKSBpbnAuYWRkRXZlbnRMaXN0ZW5lcignZGJsY2xpY2snLCAoKSA9PiB7
IGlmICghaW5wLnZhbHVlKSB7IGlucC52YWx1ZSA9IGlucC5wbGFjZWhvbGRlcjsgc2F2ZSgpOyB9
IH0pOwogICAgfSk7CiAgICB0ci5xdWVyeVNlbGVjdG9yQWxsKCdbZGF0YS1wbGF5XScpLmZvckVh
Y2goKGIpID0+IGIub25jbGljayA9ICgpID0+IHsgY29uc3QgcCA9ICQoJ3BsYXllcicpOyBwLnNy
YyA9IGFwaS53YXZVcmwoYi5kYXRhc2V0LnBsYXkuaW5kZXhPZignLycpIDwgMCA/IHJ1bi5pZCAr
ICcvJyArIGIuZGF0YXNldC5wbGF5IDogYi5kYXRhc2V0LnBsYXkpOyBwLnBsYXkoKS5jYXRjaCgo
ZSkgPT4gdG9hc3QoJ9eg15LXmdeg15Q6ICcgKyBlLm1lc3NhZ2UpKTsgfSk7CiAgfSk7Cn0KCi8q
ID09PT09IGJvYXJkcyBzY3JlZW4gPT09PT0gKi8KbGV0IGZsYXNoTG9nT3BlbiA9IHt9OwpmdW5j
dGlvbiByZW5kZXJCb2FyZHMoKSB7CiAgY29uc3Qgc3QgPSBTLnN0YXRlIHx8IHt9OyBjb25zdCBi
cyA9IGJvYXJkcygpOwogIGNvbnN0IGV4cCA9IHN0LmZ3RXhwZWN0ZWQ7CiAgY29uc3QgbWlzbSA9
IGJzLmZpbHRlcigoYikgPT4gKGIuZncgfHwgKGIuc3RhICYmIGIuc3RhLmZ3KSkgJiYgZXhwICYm
IChiLmZ3IHx8IGIuc3RhLmZ3KSAhPT0gZXhwKTsKICAkKCdmd0Jhbm5lcicpLmlubmVySFRNTCA9
IG1pc20ubGVuZ3RoID8gJzxkaXYgY2xhc3M9ImJhbm5lciI+15LXqNeh16ogZmlybXdhcmUg16nX
ldeg15Qg157XlNeS16jXodeUINep15wg15TXqteV15vXoNeUICgnICsgZXNjKGV4cCkgKyAnKSDX
kdec15XXl9eV16o6ICcgKyBlc2MobWlzbS5tYXAoKGIpID0+IGIubmljayB8fCBiLnBvcnQpLmpv
aW4oJywgJykgKyAnLiDXpteo15XXkSDXnteX15PXqSDXkdeQ15XXqteVINeq16TXp9eZ15MuJykg
KyAnPC9kaXY+JyA6ICcnOwogIGNvbnN0IGZsID0gc3QuZmxhc2ggfHwgbnVsbDsKICBjb25zdCBm
bGFzaGVzID0gQXJyYXkuaXNBcnJheShmbCkgPyBmbCA6IGZsID8gW2ZsXSA6IFtdOwogIGlmICgh
YnMubGVuZ3RoKSB7ICQoJ2NhcmRzJykuaW5uZXJIVE1MID0gJzxkaXYgY2xhc3M9ImVtcHR5Ij7X
nNeQINeg157XpteQ15Ug15zXldeX15XXqi4g15fXkdeoIFhJQU8gRVNQMzItUzMg15HXm9eR15wg
VVNCINei150g16DXqteV16DXmdedLjwvZGl2Pic7IHJldHVybjsgfQogIC8vIGtlZXAgbmljayBp
bnB1dHMgYmVpbmcgZWRpdGVkCiAgY29uc3QgZWRpdGluZyA9IGRvY3VtZW50LmFjdGl2ZUVsZW1l
bnQgJiYgZG9jdW1lbnQuYWN0aXZlRWxlbWVudC5kYXRhc2V0ICYmIGRvY3VtZW50LmFjdGl2ZUVs
ZW1lbnQuZGF0YXNldC5uaWNrOwogIGlmIChlZGl0aW5nKSByZXR1cm47CiAgbGV0IGggPSAnJzsK
ICBmb3IgKGNvbnN0IGIgb2YgYnMpIHsKICAgIGNvbnN0IHN0YSA9IGIuc3RhIHx8IHt9OwogICAg
Y29uc3Qgcm9sZSA9IGIucm9sZSB8fCBzdGEucm9sZSB8fCAnJzsKICAgIGNvbnN0IGZ3ID0gYi5m
dyB8fCBzdGEuZncgfHwgJyc7CiAgICBjb25zdCBrbm93biA9ICEhKGZ3IHx8IHJvbGUpOwogICAg
Y29uc3QgbW9kZWwgPSBiLm1vZGVsID09PSAnUzMgU2Vuc2UnID8gJzxiZGk+WElBTyBFU1AzMi1T
MyA8Yj5TZW5zZTwvYj48L2JkaT4nIDogYi5tb2RlbCA9PT0gJ1MzJyA/ICc8YmRpPlhJQU8gRVNQ
MzItUzM8L2JkaT4nIDogJ0VTUDMyICcgKyAoa25vd24gPyAnJyA6ICfXnNeQINee15bXldeU15Qg
KNeR15zXmSBmaXJtd2FyZSDXqdec16DXlSknKTsKICAgIGNvbnN0IGYgPSBmbGFzaGVzLmZpbmQo
KHgpID0+IHggJiYgeC5wb3J0ID09PSBiLnBvcnQpOwogICAgaCArPSAnPGRpdiBjbGFzcz0iY2Fy
ZCcgKyAoa25vd24gPyAnJyA6ICcgdW5rJykgKyAnIj48ZGl2IGNsYXNzPSJ0Ij48c3BhbiBjbGFz
cz0iZG90ICcgKyAoYi5vayA9PT0gZmFsc2UgPyAnJyA6IGtub3duID8gJ29uJyA6ICd3YScpICsg
JyI+PC9zcGFuPjxzcGFuIGNsYXNzPSJsdHIiPicgKyBlc2MoYi5wb3J0KSArICc8L3NwYW4+IMK3
ICcgKyBtb2RlbCArICc8L2Rpdj4nOwogICAgaCArPSAnPGRpdiBjbGFzcz0ibWV0YSI+TUFDIDxz
cGFuIGNsYXNzPSJsdHIiPicgKyBlc2MoYi5tYWMgfHwgc3RhLm1hYyB8fCAn4oCUJykgKyAnPC9z
cGFuPiDCtyBmdyA8c3BhbiBjbGFzcz0ibHRyIj4nICsgZXNjKGZ3IHx8ICfigJQnKSArICc8L3Nw
YW4+IMK3INeq16TXp9eZ15M6IDxiPicgKyBlc2MoUk9MRV9OQU1FW3JvbGVdIHx8IHJvbGUgfHwg
J+KAlCcpICsgJzwvYj4nICsKICAgICAgKHN0YS5saW5rIHx8IChzdGEuY2ZnICYmIHN0YS5jZmcu
bGluaykgPyAnIMK3ICcgKyBlc2MoTElOS19OQU1FW3N0YS5saW5rIHx8IHN0YS5jZmcubGlua10g
fHwgJycpIDogJycpICsgKGlzTnVtKHN0YS50ZW1wQykgPyAnIMK3IDxzcGFuIGNsYXNzPSJudW0i
PicgKyBmbXROdW0oc3RhLnRlbXBDKSArICcgwrBDPC9zcGFuPicgOiAnJykgKyAoaXNOdW0oc3Rh
LmhlYXApID8gJyDCtyBoZWFwIDxzcGFuIGNsYXNzPSJudW0iPicgKyBmbXROdW0oc3RhLmhlYXAs
ICdoZWFwJykgKyAnIEtCPC9zcGFuPicgOiAnJykgKyAnPC9kaXY+JzsKICAgIGggKz0gJzxkaXYg
Y2xhc3M9InJvdyBzbSI+15vXmdeg15XXmSA8aW5wdXQgZGF0YS1uaWNrPSInICsgZXNjKGIubWFj
IHx8ICcnKSArICciIHZhbHVlPSInICsgZXNjKGIubmljayB8fCAnJykgKyAnIiBzdHlsZT0id2lk
dGg6MTQwcHgiJyArIChiLm1hYyA/ICcnIDogJyBkaXNhYmxlZCcpICsgJz48L2Rpdj4nOwogICAg
aCArPSAnPGRpdiBjbGFzcz0icm93IiBzdHlsZT0ibWFyZ2luLXRvcDo4cHgiPjxidXR0b24gZGF0
YS1mbD0idHgiIGRhdGEtcG9ydD0iJyArIGVzYyhiLnBvcnQpICsgJyInICsgKHJvbGUgPT09ICd0
eCcgPyAnIGNsYXNzPSJwcmkiJyA6ICcnKSArICc+16bXqNeV15Eg15vXntep15PXqDwvYnV0dG9u
PjxidXR0b24gZGF0YS1mbD0icngiIGRhdGEtcG9ydD0iJyArIGVzYyhiLnBvcnQpICsgJyInICsg
KHJvbGUgPT09ICdyeCcgPyAnIGNsYXNzPSJwcmkiJyA6ICcnKSArICc+16bXqNeV15Eg15vXk9eV
16DXktecPC9idXR0b24+JyArCiAgICAgIChrbm93biA/ICc8YnV0dG9uIGRhdGEtc3c9IicgKyAo
cm9sZSA9PT0gJ3R4JyA/ICdyeCcgOiAndHgnKSArICciIGRhdGEtcG9ydD0iJyArIGVzYyhiLnBv
cnQpICsgJyI+15TXl9ec16Mg16rXpNen15nXkzwvYnV0dG9uPicgOiAnJykgKyAnPC9kaXY+JzsK
ICAgIGlmIChmKSB7CiAgICAgIGNvbnN0IHBjdCA9IGlzTnVtKGYucGN0KSA/IGYucGN0IDogMDsg
Y29uc3QgbG9nID0gQXJyYXkuaXNBcnJheShmLmxvZykgPyBmLmxvZy5qb2luKCdcbicpIDogKGYu
bG9nIHx8ICcnKTsKICAgICAgaCArPSAnPGRpdiBjbGFzcz0icm93IHNtIiBzdHlsZT0ibWFyZ2lu
LXRvcDo4cHgiPjxzcGFuPtem16jXmdeR15TigKY8L3NwYW4+PHNwYW4gY2xhc3M9Im51bSI+JyAr
IHBjdC50b0ZpeGVkKDApICsgJyU8L3NwYW4+PGRpdiBjbGFzcz0icHJvZyI+PGkgc3R5bGU9Indp
ZHRoOicgKyBwY3QgKyAnJSI+PC9pPjwvZGl2PjxhIGRhdGEtbG9nPSInICsgZXNjKGIucG9ydCkg
KyAnIj7XnNeV15IgJyArIChmbGFzaExvZ09wZW5bYi5wb3J0XSA/ICfilr4nIDogJ+KXgicpICsg
JzwvYT48L2Rpdj4nOwogICAgICBpZiAoZmxhc2hMb2dPcGVuW2IucG9ydF0pIGggKz0gJzxwcmUg
Y2xhc3M9ImxvZyI+JyArIGVzYyhsb2cpICsgJzwvcHJlPic7CiAgICB9CiAgICBjb25zdCBsZyA9
IGIubG9nIHx8IFtdOwogICAgaWYgKGxnLmxlbmd0aCkgaCArPSAnPGRldGFpbHMgc3R5bGU9Im1h
cmdpbi10b3A6NnB4Ij48c3VtbWFyeSBjbGFzcz0ibXUgc20iPteU15XXk9ei15XXqiDXnteU15zX
ldeXICgnICsgbGcubGVuZ3RoICsgJyk8L3N1bW1hcnk+PHByZSBjbGFzcz0ibG9nIj4nICsgZXNj
KGxnLm1hcCgoeCkgPT4gdHlwZW9mIHggPT09ICdzdHJpbmcnID8geCA6IEpTT04uc3RyaW5naWZ5
KHgpKS5qb2luKCdcbicpKSArICc8L3ByZT48L2RldGFpbHM+JzsKICAgIGggKz0gJzwvZGl2Pic7
CiAgfQogIGNvbnN0IG9wZW5EZXQgPSBbLi4uZG9jdW1lbnQucXVlcnlTZWxlY3RvckFsbCgnI2Nh
cmRzIGRldGFpbHMnKV0ubWFwKChkLCBpKSA9PiBkLm9wZW4gPyBpIDogLTEpLmZpbHRlcigoaSkg
PT4gaSA+PSAwKTsKICAkKCdjYXJkcycpLmlubmVySFRNTCA9IGg7CiAgZG9jdW1lbnQucXVlcnlT
ZWxlY3RvckFsbCgnI2NhcmRzIGRldGFpbHMnKS5mb3JFYWNoKChkLCBpKSA9PiB7IGlmIChvcGVu
RGV0LmluY2x1ZGVzKGkpKSBkLm9wZW4gPSB0cnVlOyB9KTsKICBkb2N1bWVudC5xdWVyeVNlbGVj
dG9yQWxsKCdbZGF0YS1uaWNrXScpLmZvckVhY2goKGkpID0+IGkub25jaGFuZ2UgPSBhc3luYyAo
KSA9PiB7IGF3YWl0IHNhZmUoYXBpLm5pY2soaS5kYXRhc2V0Lm5pY2ssIGkudmFsdWUudHJpbSgp
KSwgJ9eb15nXoNeV15knKTsgcG9sbCgpOyB9KTsKICBkb2N1bWVudC5xdWVyeVNlbGVjdG9yQWxs
KCdbZGF0YS1mbF0nKS5mb3JFYWNoKCh4KSA9PiB4Lm9uY2xpY2sgPSBhc3luYyAoKSA9PiB7CiAg
ICBpZiAoIWNvbmZpcm0oJ9ec16bXqNeV15Eg15DXqiAnICsgeC5kYXRhc2V0LnBvcnQgKyAnINeb
JyArIFJPTEVfTkFNRVt4LmRhdGFzZXQuZmxdICsgJz8nKSkgcmV0dXJuOwogICAgZmxhc2hMb2dP
cGVuW3guZGF0YXNldC5wb3J0XSA9IHRydWU7IGF3YWl0IHNhZmUoYXBpLmZsYXNoKHguZGF0YXNl
dC5wb3J0LCB4LmRhdGFzZXQuZmwpLCAn16bXqNeZ15HXlCcpOyBwb2xsKCk7CiAgfSk7CiAgZG9j
dW1lbnQucXVlcnlTZWxlY3RvckFsbCgnW2RhdGEtc3ddJykuZm9yRWFjaCgoeCkgPT4geC5vbmNs
aWNrID0gYXN5bmMgKCkgPT4gewogICAgYXdhaXQgc2FmZShhcGkuY21kKHguZGF0YXNldC5wb3J0
LCAncm9sZSAnICsgeC5kYXRhc2V0LnN3KSwgJ9eq16TXp9eZ15MnKTsgYXdhaXQgc2FmZShhcGku
Y21kKHguZGF0YXNldC5wb3J0LCAnc2F2ZScpLCAn16nXnteZ16jXlCcpOwogICAgYXdhaXQgc2Fm
ZShhcGkuY21kKHguZGF0YXNldC5wb3J0LCAncmVib290JyksICfXkNeq15fXldecJyk7IHRvYXN0
KCfXlNeq16TXp9eZ15Mg15TXldeX15zXoywg15TXnNeV15cg157XkNeq15fXnCcpOyBwb2xsKCk7
CiAgfSk7CiAgZG9jdW1lbnQucXVlcnlTZWxlY3RvckFsbCgnW2RhdGEtbG9nXScpLmZvckVhY2go
KHgpID0+IHgub25jbGljayA9ICgpID0+IHsgZmxhc2hMb2dPcGVuW3guZGF0YXNldC5sb2ddID0g
IWZsYXNoTG9nT3Blblt4LmRhdGFzZXQubG9nXTsgcmVuZGVyQm9hcmRzKCk7IH0pOwp9CgovKiA9
PT09PSBsaXZlIHNjcmVlbiA9PT09PSAqLwpjb25zdCBoaXN0ID0geyByc3NpOiBbXSwgbG9zczog
W10sIGticHM6IFtdIH07IC8vIFt0TXMsIHZdCmZ1bmN0aW9uIHB1c2hIaXN0KCkgewogIGNvbnN0
IHJ4ID0gYm9hcmRCeSgncngnKTsgY29uc3QgcnMgPSByeCAmJiByeC5zdGE7IGlmICghcnMpIHJl
dHVybjsKICBjb25zdCBub3cgPSBEYXRlLm5vdygpOwogIGNvbnN0IGFkZCA9IChrLCB2KSA9PiB7
IGlmIChpc051bSh2KSkgeyBoaXN0W2tdLnB1c2goW25vdywgdl0pOyB3aGlsZSAoaGlzdFtrXS5s
ZW5ndGggJiYgbm93IC0gaGlzdFtrXVswXVswXSA+IDYwMDAwKSBoaXN0W2tdLnNoaWZ0KCk7IH0g
fTsKICBhZGQoJ3Jzc2knLCBycy5yc3NpKTsgYWRkKCdsb3NzJywgUy5sYXN0TG9zcyk7IGFkZCgn
a2JwcycsIHJzLmticHMpOwp9CmZ1bmN0aW9uIGxpdmVDZmdOb3coKSB7IGNvbnN0IHQgPSB0eElu
Zm8oKTsgcmV0dXJuICh0LnN0YSAmJiB0LnN0YS5jZmcpIHx8IHt9OyB9CmZ1bmN0aW9uIHJlbmRl
ckxpdmVDZmcoKSB7CiAgY29uc3QgY2ZnID0gbGl2ZUNmZ05vdygpOwogIGlmIChkb2N1bWVudC5h
Y3RpdmVFbGVtZW50ICYmIGRvY3VtZW50LmFjdGl2ZUVsZW1lbnQuZGF0YXNldCAmJiBkb2N1bWVu
dC5hY3RpdmVFbGVtZW50LmRhdGFzZXQuY2spIHJldHVybjsKICBsZXQgaCA9ICcnOwogIGZvciAo
Y29uc3QgayBvZiBPYmplY3Qua2V5cyhDRkcpKSB7CiAgICBjb25zdCBjdXIgPSBjZmdba107CiAg
ICBjb25zdCB2YWxzID0gQ0ZHW2tdLnNsaWNlKCk7IGlmIChjdXIgIT09IHVuZGVmaW5lZCAmJiAh
dmFscy5tYXAoU3RyaW5nKS5pbmNsdWRlcyhTdHJpbmcoY3VyKSkpIHZhbHMucHVzaChjdXIpOwog
ICAgaCArPSAnPGxhYmVsPicgKyBlc2MoaykgKyAoQ0ZHX1VOSVRba10gPyAnICgnICsgQ0ZHX1VO
SVRba10gKyAnKScgOiAnJykgKyAnPHNlbGVjdCBkYXRhLWNrPSInICsgayArICciPicgKyAoY3Vy
ID09PSB1bmRlZmluZWQgPyAnPG9wdGlvbiB2YWx1ZT0iIj7igJQ8L29wdGlvbj4nIDogJycpICsK
ICAgICAgdmFscy5tYXAoKHYpID0+ICc8b3B0aW9uIHZhbHVlPSInICsgZXNjKHYpICsgJyInICsg
KFN0cmluZyh2KSA9PT0gU3RyaW5nKGN1cikgPyAnIHNlbGVjdGVkJyA6ICcnKSArICc+JyArIGVz
YyhrID09PSAnbGluaycgPyAoTElOS19OQU1FW3ZdIHx8IHYpIDogdikgKyAnPC9vcHRpb24+Jyku
am9pbignJykgKyAnPC9zZWxlY3Q+PC9sYWJlbD4nOwogIH0KICAkKCdsaXZlQ2ZnJykuaW5uZXJI
VE1MID0gaDsKICBkb2N1bWVudC5xdWVyeVNlbGVjdG9yQWxsKCdbZGF0YS1ja10nKS5mb3JFYWNo
KChzKSA9PiBzLm9uY2hhbmdlID0gKCkgPT4gc2VuZENmZyhzLmRhdGFzZXQuY2ssIHMudmFsdWUp
KTsKICBjb25zdCB0ID0gdHhJbmZvKCk7IGNvbnN0IHJ4ID0gYm9hcmRCeSgncngnKTsKICBjb25z
dCBsaW5rID0gY2ZnLmxpbmsgfHwgKHQuc3RhICYmIHQuc3RhLmxpbmspOwogICQoJ2xpdmVWaWEn
KS50ZXh0Q29udGVudCA9IChsaW5rICYmIGxpbmsgIT09ICd1c2InICYmIHJ4KSA/ICfXlNeS15PX
qNeV16og16DXqdec15fXldeqINec157XqdeT16gg15PXqNeaINeU15PXldeg15LXnCAoJyArIHJ4
LnBvcnQgKyAnKS4nIDogdC5iID8gJ9eU15LXk9eo15XXqiDXoNep15zXl9eV16og15nXqdeZ16jX
ldeqINec157XqdeT16ggKCcgKyB0LmIucG9ydCArICcpLicgOiAn15DXmdefINee16nXk9eoINee
15fXldeR16guJzsKfQphc3luYyBmdW5jdGlvbiBzZW5kQ2ZnKGssIHYpIHsKICBjb25zdCB0ID0g
dHhJbmZvKCk7IGNvbnN0IHJ4ID0gYm9hcmRCeSgncngnKTsgY29uc3QgY2ZnID0gbGl2ZUNmZ05v
dygpOwogIGNvbnN0IGxpbmsgPSBjZmcubGluayB8fCAodC5zdGEgJiYgdC5zdGEubGluaykgfHwg
J3VzYic7CiAgY29uc3QgdmlhUnggPSByeCAmJiAobGluayAhPT0gJ3VzYicgfHwgIXQuYik7CiAg
aWYgKHZpYVJ4KSB7CiAgICBhd2FpdCBzYWZlKGFwaS5jbWQocngucG9ydCwgJ3R4IHNldCAnICsg
ayArICcgJyArIHYpLCAn16nXnNeZ15fXlCcpOyBhd2FpdCBzYWZlKGFwaS5jbWQocngucG9ydCwg
J3R4IGFwcGx5JyksICfXqdec15nXl9eUJyk7CiAgICBpZiAoayA9PT0gJ2xpbmsnIHx8IGsgPT09
ICdjaCcgfHwgayA9PT0gJ2JsZV9waHknKSB7IC8vIGNvb3JkaW5hdGVkIHN3aXRjaDogVFggZmly
c3QsIHRoZW4gdGhlIGRvbmdsZSBmb2xsb3dzCiAgICAgIGF3YWl0IG5ldyBQcm9taXNlKChyKSA9
PiBzZXRUaW1lb3V0KHIsIDgwMCkpOwogICAgICBhd2FpdCBzYWZlKGFwaS5jbWQocngucG9ydCwg
J3NldCAnICsgayArICcgJyArIHYpLCAn15PXldeg15LXnCcpOyBhd2FpdCBzYWZlKGFwaS5jbWQo
cngucG9ydCwgJ2FwcGx5JyksICfXk9eV16DXktecJyk7CiAgICB9CiAgfSBlbHNlIGlmICh0LmIp
IHsKICAgIGF3YWl0IHNhZmUoYXBpLmNtZCh0LmIucG9ydCwgJ3NldCAnICsgayArICcgJyArIHYp
LCAn16nXnNeZ15fXlCcpOyBhd2FpdCBzYWZlKGFwaS5jbWQodC5iLnBvcnQsICdhcHBseScpLCAn
16nXnNeZ15fXlCcpOwogICAgaWYgKHJ4ICYmIChrID09PSAnbGluaycgfHwgayA9PT0gJ2NoJyB8
fCBrID09PSAnYmxlX3BoeScpKSB7IGF3YWl0IHNhZmUoYXBpLmNtZChyeC5wb3J0LCAnc2V0ICcg
KyBrICsgJyAnICsgdiksICfXk9eV16DXktecJyk7IGF3YWl0IHNhZmUoYXBpLmNtZChyeC5wb3J0
LCAnYXBwbHknKSwgJ9eT15XXoNeS15wnKTsgfQogIH0gZWxzZSB7IHRvYXN0KCfXkNeZ158g15zX
ldeXINec16nXnNeV15cg15DXnNeZ15UnKTsgcmV0dXJuOyB9CiAgdG9hc3QoayArICcgPSAnICsg
diArICcg16DXqdec15cnKTsKfQpmdW5jdGlvbiBsaXZlU3QoKSB7IHJldHVybiAoUy5zdGF0ZSAm
JiBTLnN0YXRlLmxpdmUpIHx8IHt9OyB9CmZ1bmN0aW9uIHJlbmRlckxpdmVTdGF0cygpIHsKICBj
b25zdCByeCA9IGJvYXJkQnkoJ3J4Jyk7IGNvbnN0IHJzID0gKHJ4ICYmIHJ4LnN0YSkgfHwge307
IGNvbnN0IHRzID0gdHhJbmZvKCkuc3RhIHx8IHt9OwogIGNvbnN0IGl0ZW1zID0gW1snUlNTSScs
IHJzLnJzc2ksICdkQm0nXSwgWyfXkNeV15HXk9efJywgUy5sYXN0TG9zcywgJyUnXSwgWyfXp9em
15EnLCBycy5rYnBzLCAna2JwcyddLCBbJ9eo15nXpteV15MnLCBycy5qaXR0ZXJNcywgJ21zJ10s
IFsnUlRUJywgcnMucnR0TXMsICdtcyddLAogICAgWyfXqNee15QnLCBpc051bShMLnJtcykgPyBM
LnJtcyA6IGxpdmVTdCgpLmxldmVsRGIsICdkQkZTJ10sIFsn16TXmdenJywgaXNOdW0oTC5wZWFr
KSA/IEwucGVhayA6IGxpdmVTdCgpLnBlYWtEYiwgJ2RCRlMnXSwgWyfXmNee16RcJyDXntep15PX
qCcsIHRzLnRlbXBDLCAnwrBDJ10sIFsnQ1BVJywgdHMuY3B1TWh6LCAnTUh6J10sIFsnaGVhcCDX
ntep15PXqCcsIGlzTnVtKHRzLmhlYXApID8gdHMuaGVhcCAvIDEwMjQgOiB1bmRlZmluZWQsICdL
QiddXTsKICAkKCdsaXZlU3RhdHMnKS5pbm5lckhUTUwgPSBpdGVtcy5tYXAoKHgpID0+ICc8ZGl2
IGNsYXNzPSJzdGF0Ij48ZGl2IGNsYXNzPSJ2Ij4nICsgZm10TnVtKHhbMV0pICsgJyA8c3BhbiBj
bGFzcz0ieHMgbXUiPicgKyB4WzJdICsgJzwvc3Bhbj48L2Rpdj48ZGl2IGNsYXNzPSJrIj4nICsg
eFswXSArICc8L2Rpdj48L2Rpdj4nKS5qb2luKCcnKTsKICAkKCdidG5SZWMnKS50ZXh0Q29udGVu
dCA9IChTLnN0YXRlICYmIFMuc3RhdGUubGl2ZSAmJiBTLnN0YXRlLmxpdmUucmVjKSA/ICfij7kg
16LXpteV16gg15TXp9ec15jXlCcgOiAn4o+6INeU16fXnNeYIFdBVic7Cn0KZnVuY3Rpb24gc2l6
ZUNhbnZhcyhjKSB7CiAgY29uc3QgZHByID0gd2luZG93LmRldmljZVBpeGVsUmF0aW8gfHwgMTsg
Y29uc3QgdyA9IGMuY2xpZW50V2lkdGggfHwgMzAwOyBjb25zdCBoID0gcGFyc2VJbnQoYy5nZXRB
dHRyaWJ1dGUoJ2hlaWdodCcpLCAxMCk7CiAgaWYgKGMud2lkdGggIT09IE1hdGgucm91bmQodyAq
IGRwcikpIHsgYy53aWR0aCA9IE1hdGgucm91bmQodyAqIGRwcik7IGMuc3R5bGUuaGVpZ2h0ID0g
aCArICdweCc7IH0KICBjLl9oID0gaDsgY29uc3QgZyA9IGMuZ2V0Q29udGV4dCgnMmQnKTsgZy5z
ZXRUcmFuc2Zvcm0oYy53aWR0aCAvIHcsIDAsIDAsIGMud2lkdGggLyB3LCAwLCAwKTsgZy5kaXJl
Y3Rpb24gPSAnbHRyJzsgcmV0dXJuIFtnLCB3LCBoXTsKfQpmdW5jdGlvbiBkcmF3U2VyaWVzKGMs
IHB0cywgdW5pdCkgewogIGNvbnN0IFtnLCB3LCBoXSA9IHNpemVDYW52YXMoYyk7IGcuY2xlYXJS
ZWN0KDAsIDAsIHcsIGgpOwogIGNvbnN0IG5vdyA9IERhdGUubm93KCk7IGNvbnN0IEwwID0gMzQs
IFIwID0gNiwgVDAgPSA4LCBCMCA9IDE2OwogIGcuZm9udCA9ICcxMHB4IHN5c3RlbS11aSc7IGcu
ZmlsbFN0eWxlID0gJyM2YzdiOTAnOyBnLnN0cm9rZVN0eWxlID0gJyMxZTI5M2EnOyBnLmxpbmVX
aWR0aCA9IDE7CiAgaWYgKCFwdHMubGVuZ3RoKSB7IGcuZmlsbFRleHQoJ9eQ15nXnyDXoNeq15XX
oNeZ150nLCB3IC8gMiAtIDIwLCBoIC8gMik7IHJldHVybjsgfQogIGxldCBsbyA9IE1hdGgubWlu
KC4uLnB0cy5tYXAoKHApID0+IHBbMV0pKSwgaGkgPSBNYXRoLm1heCguLi5wdHMubWFwKChwKSA9
PiBwWzFdKSk7CiAgaWYgKGhpIC0gbG8gPCAxKSB7IGhpICs9IDAuNTsgbG8gLT0gMC41OyB9CiAg
Y29uc3Qgbm9ubmVnID0gbG8gPj0gMDsgY29uc3QgcGFkID0gKGhpIC0gbG8pICogMC4xOyBsbyAt
PSBwYWQ7IGhpICs9IHBhZDsgaWYgKG5vbm5lZyAmJiBsbyA8IDApIGxvID0gMDsKICBjb25zdCBY
ID0gKHQpID0+IEwwICsgKHcgLSBMMCAtIFIwKSAqICgxIC0gKG5vdyAtIHQpIC8gNjAwMDApLCBZ
ID0gKHYpID0+IFQwICsgKGggLSBUMCAtIEIwKSAqICgxIC0gKHYgLSBsbykgLyAoaGkgLSBsbykp
OwogIGcudGV4dEFsaWduID0gJ3JpZ2h0JzsKICBmb3IgKGxldCBpID0gMDsgaSA8PSAzOyBpKysp
IHsgY29uc3QgdiA9IGxvICsgKGhpIC0gbG8pICogaSAvIDM7IGNvbnN0IHkgPSBZKHYpOyBnLmJl
Z2luUGF0aCgpOyBnLm1vdmVUbyhMMCwgeSk7IGcubGluZVRvKHcgLSBSMCwgeSk7IGcuc3Ryb2tl
KCk7IGcuZmlsbFRleHQoZm10TnVtKHYpLnJlcGxhY2UoJ+KIkicsICctJyksIEwwIC0gNCwgeSAr
IDMpOyB9CiAgZy50ZXh0QWxpZ24gPSAnY2VudGVyJzsgZm9yIChjb25zdCBzIG9mIFs2MCwgMzAs
IDBdKSBnLmZpbGxUZXh0KHMgPyAnLScgKyBzICsgJ3MnIDogJzAnLCBYKG5vdyAtIHMgKiAxMDAw
KSwgaCAtIDMpOwogIGcuc3Ryb2tlU3R5bGUgPSBTRVJJRVNbMF07IGcubGluZVdpZHRoID0gMS41
OyBnLmJlZ2luUGF0aCgpOwogIHB0cy5mb3JFYWNoKChwLCBpKSA9PiBpID8gZy5saW5lVG8oWChw
WzBdKSwgWShwWzFdKSkgOiBnLm1vdmVUbyhYKHBbMF0pLCBZKHBbMV0pKSk7IGcuc3Ryb2tlKCk7
CiAgZy50ZXh0QWxpZ24gPSAnbGVmdCc7IGcuZmlsbFN0eWxlID0gJyNjZmQ4ZTMnOyBnLmZpbGxU
ZXh0KGZtdE51bShwdHNbcHRzLmxlbmd0aCAtIDFdWzFdKS5yZXBsYWNlKCfiiJInLCAnLScpICsg
JyAnICsgdW5pdCwgTDAgKyA0LCBUMCArIDgpOwp9CmNvbnN0IEwgPSB7IGJ1ZjogbmV3IEZsb2F0
MzJBcnJheSgwKSwgcmF0ZTogMTYwMDAsIHNpbmNlOiAwLCBybXM6IHVuZGVmaW5lZCwgcGVhazog
dW5kZWZpbmVkLCBsaXN0ZW46IGZhbHNlLCBhYzogbnVsbCwgdDogMCwgYnVzeTogZmFsc2UgfTsK
ZnVuY3Rpb24gcGNtRnJvbUFueSh4KSB7CiAgaWYgKCF4KSByZXR1cm4gbnVsbDsKICBpZiAoQXJy
YXkuaXNBcnJheSh4KSkgcmV0dXJuIEludDE2QXJyYXkuZnJvbSh4KTsKICBpZiAodHlwZW9mIHgg
PT09ICdzdHJpbmcnKSB7IGNvbnN0IGIgPSBhdG9iKHgpOyBjb25zdCBuID0gYi5sZW5ndGggPj4g
MTsgY29uc3QgYSA9IG5ldyBJbnQxNkFycmF5KG4pOyBmb3IgKGxldCBpID0gMDsgaSA8IG47IGkr
KykgeyBjb25zdCB2ID0gYi5jaGFyQ29kZUF0KDIgKiBpKSB8IChiLmNoYXJDb2RlQXQoMiAqIGkg
KyAxKSA8PCA4KTsgYVtpXSA9IHYgPiAzMjc2NyA/IHYgLSA2NTUzNiA6IHY7IH0gcmV0dXJuIGE7
IH0KICByZXR1cm4gbnVsbDsKfQphc3luYyBmdW5jdGlvbiBwdWxsUGNtKCkgewogIGlmIChMLmJ1
c3kpIHJldHVybjsgTC5idXN5ID0gdHJ1ZTsKICB0cnkgewogICAgY29uc3QgciA9IGF3YWl0IGFw
aS5saXZlUGNtKEwuc2luY2UpOwogICAgaWYgKCFyKSByZXR1cm47CiAgICBjb25zdCBueCA9IHBp
Y2sociwgJ25leHQnLCAnc2VxJywgJ3NpbmNlJywgJ24nKTsgaWYgKG54ICE9PSB1bmRlZmluZWQp
IEwuc2luY2UgPSBueDsKICAgIGlmIChpc051bShyLnJhdGUpKSBMLnJhdGUgPSByLnJhdGU7CiAg
ICBsZXQgY2h1bmtzID0gci5jaHVua3MgfHwgci5wY20gfHwgci5kYXRhIHx8IHIuc2FtcGxlcyB8
fCBbXTsKICAgIGlmICghQXJyYXkuaXNBcnJheShjaHVua3MpIHx8IChjaHVua3MubGVuZ3RoICYm
IHR5cGVvZiBjaHVua3NbMF0gPT09ICdudW1iZXInKSkgY2h1bmtzID0gW2NodW5rc107CiAgICBm
b3IgKGNvbnN0IGMgb2YgY2h1bmtzKSB7CiAgICAgIGNvbnN0IGEgPSBwY21Gcm9tQW55KGMgJiYg
dHlwZW9mIGMgPT09ICdvYmplY3QnICYmICFBcnJheS5pc0FycmF5KGMpID8gcGljayhjLCAncGNt
JywgJ2RhdGEnLCAnYjY0JywgJ3NhbXBsZXMnKSA6IGMpOwogICAgICBpZiAoYyAmJiBpc051bShj
LnJhdGUpKSBMLnJhdGUgPSBjLnJhdGU7CiAgICAgIGlmICghYSB8fCAhYS5sZW5ndGgpIGNvbnRp
bnVlOwogICAgICBjb25zdCBmID0gbmV3IEZsb2F0MzJBcnJheShhLmxlbmd0aCk7IGZvciAobGV0
IGkgPSAwOyBpIDwgYS5sZW5ndGg7IGkrKykgZltpXSA9IGFbaV0gLyAzMjc2ODsKICAgICAgY29u
c3Qga2VlcCA9IE1hdGgubWluKEwucmF0ZSAqIDIsIEwuYnVmLmxlbmd0aCArIGYubGVuZ3RoKTsg
Y29uc3QgbmIgPSBuZXcgRmxvYXQzMkFycmF5KGtlZXApOwogICAgICBjb25zdCBvbGQgPSBMLmJ1
Zi5zdWJhcnJheShNYXRoLm1heCgwLCBMLmJ1Zi5sZW5ndGggLSAoa2VlcCAtIGYubGVuZ3RoKSkp
OyBuYi5zZXQob2xkLCAwKTsgbmIuc2V0KGYuc3ViYXJyYXkoTWF0aC5tYXgoMCwgZi5sZW5ndGgg
LSBrZWVwKSksIG9sZC5sZW5ndGgpOyBMLmJ1ZiA9IG5iOwogICAgICBpZiAoTC5saXN0ZW4pIHBs
YXlDaHVuayhmKTsKICAgICAgbGV0IHMgPSAwLCBwID0gMDsgZm9yIChjb25zdCB2IG9mIGYpIHsg
cyArPSB2ICogdjsgY29uc3QgYXYgPSBNYXRoLmFicyh2KTsgaWYgKGF2ID4gcCkgcCA9IGF2OyB9
CiAgICAgIEwucm1zID0gMTAgKiBNYXRoLmxvZzEwKHMgLyBmLmxlbmd0aCArIDFlLTEyKTsgTC5w
ZWFrID0gMjAgKiBNYXRoLmxvZzEwKHAgKyAxZS05KTsKICAgIH0KICB9IGNhdGNoIChlKSB7IC8q
IGhvc3QgbWF5IG5vdCBzdHJlYW0geWV0ICovIH0gZmluYWxseSB7IEwuYnVzeSA9IGZhbHNlOyB9
Cn0KZnVuY3Rpb24gcGxheUNodW5rKGYpIHsKICBpZiAoIUwuYWMpIHJldHVybjsKICBjb25zdCBi
ID0gTC5hYy5jcmVhdGVCdWZmZXIoMSwgZi5sZW5ndGgsIEwucmF0ZSk7IGIuY29weVRvQ2hhbm5l
bChmLCAwKTsKICBjb25zdCBzID0gTC5hYy5jcmVhdGVCdWZmZXJTb3VyY2UoKTsgcy5idWZmZXIg
PSBiOyBzLmNvbm5lY3QoTC5hYy5kZXN0aW5hdGlvbik7CiAgY29uc3Qgbm93ID0gTC5hYy5jdXJy
ZW50VGltZTsgaWYgKEwudCA8IG5vdyArIDAuMDUgfHwgTC50ID4gbm93ICsgMS4wKSBMLnQgPSBu
b3cgKyAwLjE1OwogIHMuc3RhcnQoTC50KTsgTC50ICs9IGIuZHVyYXRpb247Cn0KZnVuY3Rpb24g
ZHJhd1dhdmUoKSB7CiAgY29uc3QgYyA9ICQoJ2N2V2F2ZScpOyBjb25zdCBbZywgdywgaF0gPSBz
aXplQ2FudmFzKGMpOyBnLmNsZWFyUmVjdCgwLCAwLCB3LCBoKTsKICBjb25zdCB2dSA9IDQ2OyBj
b25zdCBXID0gdyAtIHZ1IC0gODsKICBnLnN0cm9rZVN0eWxlID0gJyMxZTI5M2EnOyBnLmJlZ2lu
UGF0aCgpOyBnLm1vdmVUbygwLCBoIC8gMik7IGcubGluZVRvKFcsIGggLyAyKTsgZy5zdHJva2Uo
KTsKICBjb25zdCBuID0gTWF0aC5taW4oTC5idWYubGVuZ3RoLCBNYXRoLnJvdW5kKEwucmF0ZSAq
IDAuMDgpKTsgY29uc3QgYSA9IEwuYnVmLnN1YmFycmF5KEwuYnVmLmxlbmd0aCAtIG4pOwogIGlm
IChuKSB7CiAgICBnLnN0cm9rZVN0eWxlID0gU0VSSUVTWzBdOyBnLmxpbmVXaWR0aCA9IDE7IGcu
YmVnaW5QYXRoKCk7CiAgICBjb25zdCBzdGVwID0gbiAvIFc7CiAgICBmb3IgKGxldCB4ID0gMDsg
eCA8IFc7IHgrKykgeyBsZXQgbW4gPSAxLCBteCA9IC0xOyBjb25zdCBzMCA9IE1hdGguZmxvb3Io
eCAqIHN0ZXApLCBzMSA9IE1hdGgubWF4KHMwICsgMSwgTWF0aC5mbG9vcigoeCArIDEpICogc3Rl
cCkpOyBmb3IgKGxldCBpID0gczA7IGkgPCBzMSAmJiBpIDwgbjsgaSsrKSB7IGNvbnN0IHYgPSBh
W2ldOyBpZiAodiA8IG1uKSBtbiA9IHY7IGlmICh2ID4gbXgpIG14ID0gdjsgfSBpZiAobW4gPiBt
eCkgY29udGludWU7IGcubW92ZVRvKHggKyAuNSwgaCAvIDIgLSBteCAqIGggLyAyKTsgZy5saW5l
VG8oeCArIC41LCBoIC8gMiAtIG1uICogaCAvIDIgKyAuNSk7IH0KICAgIGcuc3Ryb2tlKCk7CiAg
fSBlbHNlIHsgZy5maWxsU3R5bGUgPSAnIzZjN2I5MCc7IGcuZm9udCA9ICcxMXB4IHN5c3RlbS11
aSc7IGcuZmlsbFRleHQoJ9eQ15nXnyDXkNeV15PXmdeVINeX15knLCBXIC8gMiAtIDMwLCBoIC8g
MiAtIDYpOyB9CiAgLy8gVlUgKHNjYWxlIC02MC4uMCBkQkZTKQogIGNvbnN0IHgwID0gdyAtIHZ1
OyBnLmZpbGxTdHlsZSA9ICcjMGYxNTFmJzsgZy5maWxsUmVjdCh4MCwgNCwgMTQsIGggLSA4KTsK
ICBjb25zdCBZZCA9IChkKSA9PiA0ICsgKGggLSA4KSAqIChNYXRoLm1pbigwLCBNYXRoLm1heCgt
NjAsIGQpKSAvIC02MCk7CiAgaWYgKGlzTnVtKEwucm1zKSkgeyBnLmZpbGxTdHlsZSA9ICcjNGE2
ZmE4JzsgZy5maWxsUmVjdCh4MCwgWWQoTC5ybXMpLCAxNCwgaCAtIDQgLSBZZChMLnJtcykpOyB9
CiAgaWYgKGlzTnVtKEwucGVhaykpIHsgZy5maWxsU3R5bGUgPSAnI2MwYzhkNCc7IGcuZmlsbFJl
Y3QoeDAsIFlkKEwucGVhayksIDE0LCAyKTsgfQogIGcuZmlsbFN0eWxlID0gJyM2YzdiOTAnOyBn
LmZvbnQgPSAnOXB4IHN5c3RlbS11aSc7IGcudGV4dEFsaWduID0gJ2xlZnQnOwogIGZvciAoY29u
c3QgZCBvZiBbMCwgLTIwLCAtNDAsIC02MF0pIGcuZmlsbFRleHQoU3RyaW5nKGQpLCB4MCArIDE3
LCBZZChkKSArIDMpOwp9CmZ1bmN0aW9uIGRyYXdMaXZlKCkgewogIGlmIChTLnNjcmVlbiAhPT0g
J2xpdmUnKSByZXR1cm47CiAgZHJhd1dhdmUoKTsgZHJhd1NlcmllcygkKCdjdlJzc2knKSwgaGlz
dC5yc3NpLCAnZEJtJyk7IGRyYXdTZXJpZXMoJCgnY3ZMb3NzJyksIGhpc3QubG9zcywgJyUnKTsg
ZHJhd1NlcmllcygkKCdjdkticHMnKSwgaGlzdC5rYnBzLCAna2JwcycpOyByZW5kZXJMaXZlU3Rh
dHMoKTsKfQokKCdidG5MaXN0ZW4nKS5vbmNsaWNrID0gKCkgPT4gewogIEwubGlzdGVuID0gIUwu
bGlzdGVuOwogIGlmIChMLmxpc3RlbiAmJiAhTC5hYykgeyB0cnkgeyBMLmFjID0gbmV3ICh3aW5k
b3cuQXVkaW9Db250ZXh0IHx8IHdpbmRvdy53ZWJraXRBdWRpb0NvbnRleHQpKCk7IH0gY2F0Y2gg
KGUpIHsgdG9hc3QoJ1dlYkF1ZGlvINec15Ag15bXnteZ158nKTsgTC5saXN0ZW4gPSBmYWxzZTsg
fSB9CiAgaWYgKEwuYWMgJiYgTC5hYy5zdGF0ZSA9PT0gJ3N1c3BlbmRlZCcpIEwuYWMucmVzdW1l
KCk7CiAgJCgnYnRuTGlzdGVuJykudGV4dENvbnRlbnQgPSBMLmxpc3RlbiA/ICfwn5SHINeU16TX
odenINep157Xmdei15QnIDogJ/CflIog16nXnteiINeR16jXnten15XXnNeZ150nOwp9OwokKCdi
dG5SZWMnKS5vbmNsaWNrID0gYXN5bmMgKCkgPT4geyBjb25zdCBvbiA9ICEoUy5zdGF0ZSAmJiBT
LnN0YXRlLmxpdmUgJiYgUy5zdGF0ZS5saXZlLnJlYyk7IGF3YWl0IHNhZmUoYXBpLmxpdmVSZWMo
b24pLCAn15TXp9ec15jXlCcpOyB0b2FzdChvbiA/ICfXnten15zXmdeYJyA6ICfXlNeU16fXnNeY
15Qg16DXqdee16jXlCcpOyBwb2xsKCk7IH07CiQoJ2J0blNuYXAnKS5vbmNsaWNrID0gYXN5bmMg
KCkgPT4geyBjb25zdCByID0gYXdhaXQgc2FmZShhcGkuc25hcHNob3QoJCgnc25hcE5vdGVzJyku
dmFsdWUpLCAn16bXmdec15XXnSDXntem15EnKTsgaWYgKHIpIHsgJCgnc25hcE5vdGVzJykudmFs
dWUgPSAnJzsgdG9hc3QoJ9eg16nXnteoINeb16rXldem15DXlCDXl9eV16TXqdeZ16onKTsgfSB9
OwoKLyogPT09PT0gcmVzdWx0cyBzY3JlZW4gPT09PT0gKi8KYXN5bmMgZnVuY3Rpb24gbG9hZFJl
c3VsdHMoKSB7IGNvbnN0IHIgPSBhd2FpdCBzYWZlKGFwaS5yZXN1bHRzKCksICfXqteV16bXkNeV
16onKTsgaWYgKHIpIFMucnVucyA9IG5vcm1SdW5zKHIpOyB9CmZ1bmN0aW9uIHJlbmRlclJlc3Vs
dHMoKSB7CiAgY29uc3QgZnMgPSAkKCdmU3RhZ2UnKSwgZnQgPSAkKCdmVGVzdCcpLCBmYiA9ICQo
J2ZCb2FyZCcpOwogIGNvbnN0IGtlZXAgPSBbZnMudmFsdWUsIGZ0LnZhbHVlLCBmYi52YWx1ZV07
CiAgZnMuaW5uZXJIVE1MID0gJzxvcHRpb24gdmFsdWU9IiI+15vXnCDXlNep15zXkdeZ1508L29w
dGlvbj4nICsgUy5jYXQuc3RhZ2VzLm1hcCgocykgPT4gJzxvcHRpb24gdmFsdWU9IicgKyBlc2Mo
cy5pZCkgKyAnIj4nICsgZXNjKHMuaWQgKyAnIMK3ICcgKyBzLm5hbWUpICsgJzwvb3B0aW9uPicp
LmpvaW4oJycpOwogIGNvbnN0IHRlc3RJZHMgPSBbLi4ubmV3IFNldChTLnJ1bnMubWFwKChyKSA9
PiByLnRlc3RJZCkpXTsKICBmdC5pbm5lckhUTUwgPSAnPG9wdGlvbiB2YWx1ZT0iIj7Xm9ecINeU
15HXk9eZ16fXldeqPC9vcHRpb24+JyArIHRlc3RJZHMubWFwKChpZCkgPT4gJzxvcHRpb24gdmFs
dWU9IicgKyBlc2MoaWQpICsgJyI+JyArIGVzYyhTLmJ5SWRbaWRdID8gUy5ieUlkW2lkXS50aXRs
ZSA6IGlkKSArICc8L29wdGlvbj4nKS5qb2luKCcnKTsKICBjb25zdCBiZHMgPSBbLi4ubmV3IFNl
dChTLnJ1bnMubWFwKChyKSA9PiByLmJvYXJkKS5maWx0ZXIoQm9vbGVhbikpXTsKICBmYi5pbm5l
ckhUTUwgPSAnPG9wdGlvbiB2YWx1ZT0iIj7Xm9ecINeU15zXldeX15XXqjwvb3B0aW9uPicgKyBi
ZHMubWFwKChiKSA9PiAnPG9wdGlvbj4nICsgZXNjKGIpICsgJzwvb3B0aW9uPicpLmpvaW4oJycp
OwogIGZzLnZhbHVlID0ga2VlcFswXTsgZnQudmFsdWUgPSB0ZXN0SWRzLmluY2x1ZGVzKGtlZXBb
MV0pID8ga2VlcFsxXSA6ICcnOyBmYi52YWx1ZSA9IGJkcy5pbmNsdWRlcyhrZWVwWzJdKSA/IGtl
ZXBbMl0gOiAnJzsKICBjb25zdCByb3dzID0gUy5ydW5zLmZpbHRlcigocikgPT4gewogICAgY29u
c3QgdCA9IFMuYnlJZFtyLnRlc3RJZF07CiAgICBpZiAoZnMudmFsdWUgJiYgKCF0IHx8IFN0cmlu
Zyh0LnN0YWdlKSAhPT0gZnMudmFsdWUpKSByZXR1cm4gZmFsc2U7CiAgICBpZiAoZnQudmFsdWUg
JiYgci50ZXN0SWQgIT09IGZ0LnZhbHVlKSByZXR1cm4gZmFsc2U7CiAgICBpZiAoZmIudmFsdWUg
JiYgci5ib2FyZCAhPT0gZmIudmFsdWUpIHJldHVybiBmYWxzZTsKICAgIHJldHVybiB0cnVlOwog
IH0pOwogIFMuY21wU2VsID0gUy5jbXBTZWwgfHwge307CiAgJCgncnVuc0JvZHknKS5pbm5lckhU
TUwgPSByb3dzLmxlbmd0aCA/IHJvd3MubWFwKChyKSA9PiB7CiAgICBjb25zdCB0ID0gUy5ieUlk
W3IudGVzdElkXTsKICAgIGNvbnN0IGNmZyA9IChyLnN0ZXBzWzBdICYmIHIuc3RlcHNbMF0uY2Zn
KSB8fCAodCAmJiB0LnBhcmFtcykgfHwge307CiAgICBjb25zdCBzd2sgPSBzdGVwQ29sS2V5KHQg
fHwge30sIHIpOyBjb25zdCBjcyA9IFsnbGluaycsICdjb2RlYycsICdyYXRlJywgJ3R4cHdyJ10u
ZmlsdGVyKChrKSA9PiBjZmdba10gIT09IHVuZGVmaW5lZCAmJiBrICE9PSBzd2spLm1hcCgoaykg
PT4gY2ZnQ2hpcChrLCBjZmdba10pKS5jb25jYXQoc3drID8gWyfXodeV15XXmdekICcgKyBzd2td
IDogW10pLmpvaW4oJyDCtyAnKTsKICAgIHJldHVybiAnPHRyPjx0ZD48aW5wdXQgdHlwZT0iY2hl
Y2tib3giIGRhdGEtY21wPSInICsgZXNjKHIuaWQpICsgJyInICsgKFMuY21wU2VsW3IuaWRdID8g
JyBjaGVja2VkJyA6ICcnKSArICc+PC90ZD48dGQgY2xhc3M9Im51bSI+JyArIGVzYyhmbXRUaW1l
KHIudGltZSkpICsgJzwvdGQ+PHRkPjxhIGRhdGEtb3Blbj0iJyArIGVzYyhyLmlkKSArICciPicg
KyBiaWRpKHQgPyB0LnRpdGxlIDogJ9eq15XXpteQ15Qg15fXldek16nXmdeqJykgKyAnPC9hPjwv
dGQ+PHRkPicgKyBlc2ModCA/IHQuc3RhZ2UgOiAn4oCUJykgKwogICAgICAnPC90ZD48dGQ+JyAr
IGVzYyhyLmJvYXJkIHx8ICfigJQnKSArICc8L3RkPjx0ZCBjbGFzcz0ibnVtIj4nICsgci5zdGVw
cy5sZW5ndGggKyAnPC90ZD48dGQgY2xhc3M9Im11Ij4nICsgZXNjKGNzKSArICc8L3RkPjx0ZCBj
bGFzcz0ibXUiPicgKyBlc2MoU1RBVFVTX05BTUVbci5zdGF0dXNdIHx8IHIuc3RhdHVzKSArICc8
L3RkPjwvdHI+JzsKICB9KS5qb2luKCcnKSA6ICc8dHI+PHRkIGNvbHNwYW49IjgiIGNsYXNzPSJl
bXB0eSI+15DXmdefINeq15XXpteQ15XXqi48L3RkPjwvdHI+JzsKICBkb2N1bWVudC5xdWVyeVNl
bGVjdG9yQWxsKCdbZGF0YS1jbXBdJykuZm9yRWFjaCgoYykgPT4gYy5vbmNoYW5nZSA9ICgpID0+
IHsgUy5jbXBTZWxbYy5kYXRhc2V0LmNtcF0gPSBjLmNoZWNrZWQ7IHJlbmRlckNtcE1ldHJpY3Mo
KTsgZHJhd0NvbXBhcmUoKTsgfSk7CiAgZG9jdW1lbnQucXVlcnlTZWxlY3RvckFsbCgnW2RhdGEt
b3Blbl0nKS5mb3JFYWNoKChhKSA9PiBhLm9uY2xpY2sgPSAoKSA9PiB7IGNvbnN0IHIgPSBTLnJ1
bnMuZmluZCgoeCkgPT4gU3RyaW5nKHguaWQpID09PSBhLmRhdGFzZXQub3Blbik7IGlmICghciB8
fCAhUy5ieUlkW3IudGVzdElkXSkgcmV0dXJuOyBTLnNlbCA9IHIudGVzdElkOyBTLnNlbFJ1blty
LnRlc3RJZF0gPSByLmlkOyBzaG93KCd0ZXN0cycpOyByZW5kZXJUcmVlKCk7IHJlbmRlckRldGFp
bCgpOyB9KTsKICBbZnMsIGZ0LCBmYl0uZm9yRWFjaCgoeCkgPT4geC5vbmNoYW5nZSA9IHJlbmRl
clJlc3VsdHMpOwogICQoJ2NzdkxpbmsnKS5ocmVmID0gYXBpLmNzdlVybCgpOwogIHJlbmRlckNt
cE1ldHJpY3MoKTsgZHJhd0NvbXBhcmUoKTsKfQpmdW5jdGlvbiBjbXBSdW5zKCkgeyByZXR1cm4g
Uy5ydW5zLmZpbHRlcigocikgPT4gUy5jbXBTZWwgJiYgUy5jbXBTZWxbci5pZF0pOyB9CmZ1bmN0
aW9uIHJlbmRlckNtcE1ldHJpY3MoKSB7CiAgY29uc3Qgc2VsID0gJCgnY01ldHJpYycpOyBjb25z
dCBrZWVwID0gc2VsLnZhbHVlOyBjb25zdCBrcyA9IG5ldyBTZXQoKTsKICBmb3IgKGNvbnN0IHIg
b2YgY21wUnVucygpKSBmb3IgKGNvbnN0IHMgb2Ygci5zdGVwcykgZm9yIChjb25zdCBrIG9mIE9i
amVjdC5rZXlzKHMubWV0cmljcyB8fCB7fSkpIGlmIChrICE9PSAnZnInICYmIGlzTnVtKE51bWJl
cihzLm1ldHJpY3Nba10pKSkga3MuYWRkKGspOwogIGZvciAoY29uc3QgciBvZiBjbXBSdW5zKCkp
IGZvciAoY29uc3QgcyBvZiByLnN0ZXBzKSBmb3IgKGNvbnN0IGsgb2YgT2JqZWN0LmtleXMocy5m
aWVsZHMgfHwge30pKSBpZiAoayAhPT0gJ25vdGVzJyAmJiBrICE9PSAnb2JzdGFjbGUnICYmIHMu
ZmllbGRzW2tdICE9PSAnJyAmJiBpc0Zpbml0ZShOdW1iZXIocy5maWVsZHNba10pKSkga3MuYWRk
KCdmOicgKyBrKTsKICBjb25zdCBsaXN0ID0gWy4uLmtzXTsKICBzZWwuaW5uZXJIVE1MID0gbGlz
dC5sZW5ndGggPyBsaXN0Lm1hcCgoaykgPT4geyBjb25zdCBtID0gay5zdGFydHNXaXRoKCdmOicp
ID8gTUFOVUFMW2suc2xpY2UoMildIDogTUVUUklDU1trXTsgcmV0dXJuICc8b3B0aW9uIHZhbHVl
PSInICsgZXNjKGspICsgJyI+JyArIGVzYygobSA/IG1bMF0gKyAnICgnICsgbVsxXSArICcpJyA6
IGspKSArICc8L29wdGlvbj4nOyB9KS5qb2luKCcnKSA6ICc8b3B0aW9uIHZhbHVlPSIiPteh157X
nyDXqNeZ16bXldeqINeR15jXkdec15Q8L29wdGlvbj4nOwogIGlmIChsaXN0LmluY2x1ZGVzKGtl
ZXApKSBzZWwudmFsdWUgPSBrZWVwOwogIHNlbC5vbmNoYW5nZSA9IGRyYXdDb21wYXJlOwp9CmZ1
bmN0aW9uIGRyYXdDb21wYXJlKCkgewogIGNvbnN0IGMgPSAkKCdjdkNtcCcpOyBjb25zdCBbZywg
dywgaF0gPSBzaXplQ2FudmFzKGMpOyBnLmNsZWFyUmVjdCgwLCAwLCB3LCBoKTsKICBjb25zdCBr
ZXkgPSAkKCdjTWV0cmljJykudmFsdWU7IGNvbnN0IHJ1bnMgPSBjbXBSdW5zKCk7CiAgZy5mb250
ID0gJzExcHggc3lzdGVtLXVpJzsgZy5maWxsU3R5bGUgPSAnIzZjN2I5MCc7CiAgaWYgKCFrZXkg
fHwgIXJ1bnMubGVuZ3RoKSB7IGcudGV4dEFsaWduID0gJ2NlbnRlcic7IGcuZmlsbFRleHQoJ9eh
157XnyDXqNeZ16bXldeqINeR15jXkdec15Qg15XXkdeX16gg157Xk9eTJywgdyAvIDIsIGggLyAy
KTsgJCgnY21wTGVnZW5kJykuaW5uZXJIVE1MID0gJyc7IHJldHVybjsgfQogIGNvbnN0IGdldCA9
IChzKSA9PiBrZXkuc3RhcnRzV2l0aCgnZjonKSA/IE51bWJlcihzLmZpZWxkc1trZXkuc2xpY2Uo
MildKSA6IE51bWJlcihtZXRyaWNWYWwocy5tZXRyaWNzLCBrZXkpKTsKICBjb25zdCBzZXJpZXMg
PSBydW5zLm1hcCgocikgPT4gewogICAgY29uc3QgdCA9IFMuYnlJZFtyLnRlc3RJZF07IGNvbnN0
IHNrID0gc3RlcENvbEtleSh0IHx8IHt9LCByKTsgY29uc3QgbXMgPSB0ICYmIHQubWFudWFsX3N3
ZWVwOwogICAgcmV0dXJuIHsgciwgcHRzOiByLnN0ZXBzLm1hcCgocywgaSkgPT4gewogICAgICBs
ZXQgeCA9IHMudmFsdWUgIT09IHVuZGVmaW5lZCA/IHMudmFsdWUgOiBzayA/IHMuY2ZnW3NrXSA6
IHVuZGVmaW5lZDsKICAgICAgaWYgKHggPT09IHVuZGVmaW5lZCAmJiBtcykgeCA9IHMuZmllbGRz
W21zLmZpZWxkXSAhPT0gdW5kZWZpbmVkICYmIHMuZmllbGRzW21zLmZpZWxkXSAhPT0gJycgPyBz
LmZpZWxkc1ttcy5maWVsZF0gOiB1bmRlZmluZWQ7CiAgICAgIGlmICh4ID09PSB1bmRlZmluZWQp
IHggPSBpICsgMTsKICAgICAgcmV0dXJuIFt4LCBnZXQocyldOwogICAgfSkuZmlsdGVyKChwKSA9
PiBpc051bShwWzFdKSkgfTsKICB9KTsKICBjb25zdCB4cyA9IFtdOyBmb3IgKGNvbnN0IHMgb2Yg
c2VyaWVzKSBmb3IgKGNvbnN0IHAgb2Ygcy5wdHMpIGlmICgheHMubWFwKFN0cmluZykuaW5jbHVk
ZXMoU3RyaW5nKHBbMF0pKSkgeHMucHVzaChwWzBdKTsKICBjb25zdCBudW1lcmljID0geHMuZXZl
cnkoKHgpID0+IGlzRmluaXRlKE51bWJlcih4KSkpOwogIGlmIChudW1lcmljKSB4cy5zb3J0KChh
LCBiKSA9PiBOdW1iZXIoYSkgLSBOdW1iZXIoYikpOwogIGNvbnN0IHlzID0gc2VyaWVzLmZsYXRN
YXAoKHMpID0+IHMucHRzLm1hcCgocCkgPT4gcFsxXSkpOwogIGlmICgheXMubGVuZ3RoKSB7IGcu
dGV4dEFsaWduID0gJ2NlbnRlcic7IGcuZmlsbFRleHQoJ9eQ15nXnyDXoteo15vXmdedINec157X
k9eTINeU15bXlCcsIHcgLyAyLCBoIC8gMik7IHJldHVybjsgfQogIGxldCBsbyA9IE1hdGgubWlu
KC4uLnlzKSwgaGkgPSBNYXRoLm1heCguLi55cyk7IGlmIChoaSAtIGxvIDwgMWUtOSkgeyBoaSAr
PSAxOyBsbyAtPSAxOyB9IGNvbnN0IG5uID0gbG8gPj0gMDsgY29uc3QgcGQgPSAoaGkgLSBsbykg
KiAwLjA4OyBsbyAtPSBwZDsgaGkgKz0gcGQ7IGlmIChubiAmJiBsbyA8IDApIGxvID0gMDsKICBj
b25zdCBMMCA9IDQ4LCBSMCA9IDE0LCBUMCA9IDIyLCBCMCA9IDI0OwogIGNvbnN0IHhNaW4gPSBu
dW1lcmljID8gTnVtYmVyKHhzWzBdKSA6IDAsIHhNYXggPSBudW1lcmljID8gTnVtYmVyKHhzW3hz
Lmxlbmd0aCAtIDFdKSA6IHhzLmxlbmd0aCAtIDE7CiAgY29uc3QgWCA9ICh4KSA9PiB7IGNvbnN0
IHYgPSBudW1lcmljID8gTnVtYmVyKHgpIDogeHMubWFwKFN0cmluZykuaW5kZXhPZihTdHJpbmco
eCkpOyByZXR1cm4gTDAgKyAodyAtIEwwIC0gUjApICogKHhNYXggPT09IHhNaW4gPyAwLjUgOiAo
diAtIHhNaW4pIC8gKHhNYXggLSB4TWluKSk7IH07CiAgY29uc3QgWSA9ICh2KSA9PiBUMCArICho
IC0gVDAgLSBCMCkgKiAoMSAtICh2IC0gbG8pIC8gKGhpIC0gbG8pKTsKICBnLnN0cm9rZVN0eWxl
ID0gJyMxZTI5M2EnOyBnLmxpbmVXaWR0aCA9IDE7IGcudGV4dEFsaWduID0gJ3JpZ2h0JzsKICBm
b3IgKGxldCBpID0gMDsgaSA8PSA0OyBpKyspIHsgY29uc3QgdiA9IGxvICsgKGhpIC0gbG8pICog
aSAvIDQ7IGcuYmVnaW5QYXRoKCk7IGcubW92ZVRvKEwwLCBZKHYpKTsgZy5saW5lVG8odyAtIFIw
LCBZKHYpKTsgZy5zdHJva2UoKTsgZy5maWxsVGV4dChmbXROdW0odikucmVwbGFjZSgn4oiSJywg
Jy0nKSwgTDAgLSA1LCBZKHYpICsgNCk7IH0KICBnLnRleHRBbGlnbiA9ICdjZW50ZXInOyBmb3Ig
KGNvbnN0IHggb2YgeHMpIGcuZmlsbFRleHQoU3RyaW5nKHgpLCBYKHgpLCBoIC0gNyk7CiAgY29u
c3QgbSA9IGtleS5zdGFydHNXaXRoKCdmOicpID8gTUFOVUFMW2tleS5zbGljZSgyKV0gOiBNRVRS
SUNTW2tleV07CiAgZy50ZXh0QWxpZ24gPSAnbGVmdCc7IGcuZmlsbFRleHQobSA/IG1bMV0gOiAn
JywgNCwgMTEpOwogIGNvbnN0IHhrID0gWy4uLm5ldyBTZXQoc2VyaWVzLm1hcCgocykgPT4gc3Rl
cENvbEtleShTLmJ5SWRbcy5yLnRlc3RJZF0gfHwge30sIHMucikgfHwgKFMuYnlJZFtzLnIudGVz
dElkXSAmJiBTLmJ5SWRbcy5yLnRlc3RJZF0ubWFudWFsX3N3ZWVwICYmIFMuYnlJZFtzLnIudGVz
dElkXS5tYW51YWxfc3dlZXAuZmllbGQpIHx8ICcjJykpXS5qb2luKCcgLyAnKTsKICBnLnRleHRB
bGlnbiA9ICdyaWdodCc7IGcuZmlsbFRleHQoJ1g6ICcgKyB4aywgdyAtIFIwLCAxMSk7CiAgc2Vy
aWVzLmZvckVhY2goKHMsIGkpID0+IHsKICAgIGNvbnN0IHB0cyA9IHMucHRzLnNsaWNlKCkuc29y
dCgoYSwgYikgPT4gWChhWzBdKSAtIFgoYlswXSkpOwogICAgZy5zdHJva2VTdHlsZSA9IGcuZmls
bFN0eWxlID0gU0VSSUVTW2kgJSBTRVJJRVMubGVuZ3RoXTsgZy5saW5lV2lkdGggPSAxLjY7IGcu
YmVnaW5QYXRoKCk7CiAgICBwdHMuZm9yRWFjaCgocCwgaikgPT4gaiA/IGcubGluZVRvKFgocFsw
XSksIFkocFsxXSkpIDogZy5tb3ZlVG8oWChwWzBdKSwgWShwWzFdKSkpOyBnLnN0cm9rZSgpOwog
ICAgZm9yIChjb25zdCBwIG9mIHB0cykgeyBnLmJlZ2luUGF0aCgpOyBnLmFyYyhYKHBbMF0pLCBZ
KHBbMV0pLCAyLjYsIDAsIDcpOyBnLmZpbGwoKTsgfQogIH0pOwogICQoJ2NtcExlZ2VuZCcpLmlu
bmVySFRNTCA9IHNlcmllcy5tYXAoKHMsIGkpID0+IHsgY29uc3QgdCA9IFMuYnlJZFtzLnIudGVz
dElkXTsgcmV0dXJuICc8c3Bhbj48aSBzdHlsZT0iYmFja2dyb3VuZDonICsgU0VSSUVTW2kgJSBT
RVJJRVMubGVuZ3RoXSArICciPjwvaT4nICsgZXNjKCh0ID8gdC5pZCA6IHMuci50ZXN0SWQgfHwg
JycpICsgJyDCtyAnICsgZm10VGltZShzLnIudGltZSkgKyAocy5yLmJvYXJkID8gJyDCtyAnICsg
cy5yLmJvYXJkIDogJycpKSArICc8L3NwYW4+JzsgfSkuam9pbignJyk7Cn0KCi8qID09PT09IHBv
bGxpbmcgPT09PT0gKi8KbGV0IGxhc3RSdW5LZXkgPSAnJzsKYXN5bmMgZnVuY3Rpb24gcG9sbCgp
IHsKICBsZXQgc3Q7CiAgdHJ5IHsgc3QgPSBhd2FpdCBhcGkuc3RhdGUoKTsgfSBjYXRjaCAoZSkg
eyAkKCdzdFR4JykuaW5uZXJIVE1MID0gJzxzcGFuIGNsYXNzPSJkb3QiPjwvc3Bhbj48c3Bhbj7X
kNeZ158g15fXmdeR15XXqCDXnNeq15XXm9eg15QgKDEyNy4wLjAuMSk8L3NwYW4+JzsgcmV0dXJu
OyB9CiAgUy5zdGF0ZSA9IHN0IHx8IHt9OwogIGlmIChTLnN0YXRlLmRvbmUgJiYgdHlwZW9mIFMu
c3RhdGUuZG9uZSA9PT0gJ29iamVjdCcpIE9iamVjdC5hc3NpZ24oUy5kb25lLCBTLnN0YXRlLmRv
bmUpOwogIGlmIChTLnN0YXRlLnVuaXRzICYmIHR5cGVvZiBTLnN0YXRlLnVuaXRzID09PSAnb2Jq
ZWN0JykgUy51bml0cyA9IFMuc3RhdGUudW5pdHM7CiAgY29uc3QgcnggPSBib2FyZEJ5KCdyeCcp
OyBTLmxhc3RMb3NzID0gbG9zc1BjdChyeCAmJiByeC5zdGEpOwogIHB1c2hIaXN0KCk7IHJlbmRl
clRvcCgpOwogIGNvbnN0IGFyID0gYWN0aXZlUnVuKCk7CiAgY29uc3Qga2V5ID0gYXIgPyBKU09O
LnN0cmluZ2lmeShbcGljayhhciwgJ2lkJywgJ3J1bklkJyksIHBpY2soYXIsICd0ZXN0SWQnLCAn
dGVzdCcpLCBwaWNrKGFyLCAnc3RlcCcpLCBwaWNrKGFyLCAncGhhc2UnLCAnc3RhdHVzJyksIGFy
Lm1zZyB8fCAnJ10pIDogJyc7CiAgaWYgKGtleSAhPT0gbGFzdFJ1bktleSkgewogICAgY29uc3Qg
ZW5kZWQgPSBsYXN0UnVuS2V5ICYmICFhcjsgbGFzdFJ1bktleSA9IGtleTsKICAgIGlmIChlbmRl
ZCB8fCBhcikgYXdhaXQgbG9hZFJlc3VsdHMoKTsKICAgIGlmIChTLnNjcmVlbiA9PT0gJ3Rlc3Rz
JykgeyByZW5kZXJUcmVlKCk7IGNvbnN0IGFlID0gZG9jdW1lbnQuYWN0aXZlRWxlbWVudDsgaWYg
KCEoYWUgJiYgYWUuY2xvc2VzdCAmJiBhZS5jbG9zZXN0KCd0YWJsZS5zdCcpKSkgcmVuZGVyRGV0
YWlsKCk7IH0KICB9CiAgaWYgKFMuc2NyZWVuID09PSAnYm9hcmRzJykgcmVuZGVyQm9hcmRzKCk7
CiAgaWYgKFMuc2NyZWVuID09PSAnbGl2ZScpIHJlbmRlckxpdmVDZmcoKTsKfQphc3luYyBmdW5j
dGlvbiBpbml0KCkgewogIGNvbnN0IGNhdCA9IGF3YWl0IHNhZmUoYXBpLmNhdGFsb2coKSwgJ9en
15jXnNeV15InKTsKICBpZiAoY2F0KSB7IFMuY2F0ID0geyBzdGFnZXM6IGNhdC5zdGFnZXMgfHwg
W10sIHRlc3RzOiBjYXQudGVzdHMgfHwgW10gfTsgZm9yIChjb25zdCB0IG9mIFMuY2F0LnRlc3Rz
KSBTLmJ5SWRbdC5pZF0gPSB0OyB9CiAgYXdhaXQgbG9hZFJlc3VsdHMoKTsKICBTLnNlbCA9IFMu
Y2F0LnRlc3RzLmxlbmd0aCA/IFMuY2F0LnRlc3RzWzBdLmlkIDogbnVsbDsKICByZW5kZXJUcmVl
KCk7IHJlbmRlckRldGFpbCgpOwogIGF3YWl0IHBvbGwoKTsKICBjb25zdCBoID0gbG9jYXRpb24u
aGFzaC5zbGljZSgxKTsgaWYgKFsndGVzdHMnLCAnYm9hcmRzJywgJ2xpdmUnLCAncmVzdWx0cydd
LmluY2x1ZGVzKGgpKSBzaG93KGgpOwogIHdpbmRvdy5hZGRFdmVudExpc3RlbmVyKCdoYXNoY2hh
bmdlJywgKCkgPT4geyBjb25zdCB4ID0gbG9jYXRpb24uaGFzaC5zbGljZSgxKTsgaWYgKHggIT09
IFMuc2NyZWVuICYmIFsndGVzdHMnLCAnYm9hcmRzJywgJ2xpdmUnLCAncmVzdWx0cyddLmluY2x1
ZGVzKHgpKSBzaG93KHgpOyB9KTsKICBzZXRJbnRlcnZhbChwb2xsLCAxMDAwKTsKICBzZXRJbnRl
cnZhbCgoKSA9PiB7IGlmIChTLnNjcmVlbiA9PT0gJ2xpdmUnIHx8IEwubGlzdGVuKSBwdWxsUGNt
KCk7IH0sIDIwMCk7CiAgc2V0SW50ZXJ2YWwoZHJhd0xpdmUsIDI1MCk7CiAgd2luZG93LmFkZEV2
ZW50TGlzdGVuZXIoJ3Jlc2l6ZScsICgpID0+IHsgZHJhd0xpdmUoKTsgaWYgKFMuc2NyZWVuID09
PSAncmVzdWx0cycpIGRyYXdDb21wYXJlKCk7IH0pOwp9CmluaXQoKTsKPC9zY3JpcHQ+CjwvYm9k
eT4KPC9odG1sPgo=
'@
$CatalogB64 = @'
ewogICJ2ZXJzaW9uIjogMSwKICAibm90ZXMiOiAiQ2F0YWxvZyBzY2hlbWEgcGVyIHNwZWMuIE9w
dGlvbmFsIGV4dGVuc2lvbnM6IG1hbnVhbF9zd2VlcCB7ZmllbGQsIHZhbHVlc30gPSBzdGVwcyB3
aGVyZSBvbmx5IGEgaGFuZC1zZXQgY29uZGl0aW9uIGNoYW5nZXMgKGRpc3RhbmNlLCBzdXBwbHkg
Viwgb2JzdGFjbGUpOyBhIGhvc3QgdGhhdCBpZ25vcmVzIGl0IHJ1bnMgb25lIHN0ZXAgYW5kIHRo
ZSBvd25lciByZS1ydW5zIHBlciB2YWx1ZS4gTWV0cmljIGxhdGVuY3lfbXMgPSBjbGljayBwbGF5
LT5hcnJpdmFsIGRlbGF5IChleHRlbnNpb24pLiIsCiAgInN0YWdlcyI6IFsKICAgIHsgImlkIjog
MSwgIm5hbWUiOiAi15fXqdee15wg15HXodeZ16HXmSIgfSwKICAgIHsgImlkIjogMiwgIm5hbWUi
OiAi157Xmden16jXldek15XXnyDXldeQ16fXldeh15jXmden15QiIH0sCiAgICB7ICJpZCI6IDMs
ICJuYW1lIjogIten15XXk9enINeV16fXpteRIiB9LAogICAgeyAiaWQiOiA0LCAibmFtZSI6ICLX
qNeT15nXlSDXldek16jXldeY15XXp9eV15wiIH0sCiAgICB7ICJpZCI6IDUsICJuYW1lIjogIteY
15XXldeXINeV15DXoNeY16DXlCIgfSwKICAgIHsgImlkIjogNiwgIm5hbWUiOiAi16HXldec15zX
lCDXldeZ16bXmdeR15XXqiIgfQogIF0sCiAgInRlc3RzIjogWwogICAgewogICAgICAiaWQiOiAi
cDAxLWJhc2VsaW5lLXJhZGlvLW9mZiIsCiAgICAgICJzdGFnZSI6IDEsCiAgICAgICJ0aXRsZSI6
ICLXlteo150g15HXodeZ16E6INeo15PXmdeVINeb15HXldeZLCDXkdec15kg16nXmdeT15XXqCIs
CiAgICAgICJ3aHkiOiAi16DXp9eV15PXqiDXkNek16E6INeb157XlCDXlNec15XXlyDXpteV16jX
miDXnNek16DXmSDXqdeU16jXk9eZ15Ug15XXlNeQ15XXk9eZ15Ug157Xldeh15nXpNeZ150g157X
qdeU15UuINeb15wg157Xodek16gg15DXl9eoINeg157Xk9eTINee15XXnNeULiIsCiAgICAgICJz
ZXR1cCI6IFsKICAgICAgICAi16HXpNenINee16LXkdeT15QgMy45MCBWINei15wgQkFUKy9CQVQt
INep15wg15TXntep15PXqCAo16TXk9eZ150g15HXkteRINeU15zXldeXKSwg15TXkteR15zXqiDX
lteo150gNTAwIG1BLiIsCiAgICAgICAgItee15Mg15bXqNedINeR15jXldeoINeRLUJBVCssINeY
15XXldeXIG1BLCDXntee15XXpteiINep15wgMTAg16knINec16TXl9eV16ouIiwKICAgICAgICAi
15HXlNeS15PXqNeUINeU15bXlSDXkNeZ158g16fXmdep15XXqCDXqNeT15nXlTog15fXkdeoINeQ
16og15TXntep15PXqCDXkS1VU0Ig16jXpyDXm9eT15kg15zXqdec15XXlyDXlNeS15PXqNeV16os
INeV15DXliDXoNeq16cg15DXqiDXlC1VU0Ig15XXnteT15XXky4iLAogICAgICAgICLXqNep15XX
nSBWINei15wg15TXpNeT15nXnSAo15zXkCDXotecINeq16bXldeS16og15TXodek16cpINeR16LX
nteV15PXqiBWLiIKICAgICAgXSwKICAgICAgInBhcmFtcyI6IHsgImxpbmsiOiAidXNiIiwgInJh
ZGlvIjogMCwgInN0cmVhbSI6IDAsICJjcHUiOiAyNDAsICJsZWQiOiAwLCAic3JjIjogInNpbGVu
Y2UiIH0sCiAgICAgICJzd2VlcCI6IG51bGwsCiAgICAgICJzdGVwX3MiOiAyMCwKICAgICAgInNp
Z25hbCI6ICJub25lIiwKICAgICAgIm1ldHJpY3MiOiBbInRlbXBfYyIsICJoZWFwIl0sCiAgICAg
ICJtYW51YWwiOiBbIm1BX2F2ZyIsICJWIiwgIm5vdGVzIl0KICAgIH0sCiAgICB7CiAgICAgICJp
ZCI6ICJwMDItY3B1LW1oei1pZGxlIiwKICAgICAgInN0YWdlIjogMSwKICAgICAgInRpdGxlIjog
IteW16jXnSDXnteV15wg16rXk9eoIENQVSAo16jXk9eZ15Ug15vXkdeV15kpIiwKICAgICAgIndo
eSI6ICLXm9ee15Qg15fXldeh15og15TXldeo15PXqiDXqdei15XXnyBDUFUg15vXqdeQ15nXnyDX
qNeT15nXlS4g16fXldeR16Ig15DXnSDXm9eT15DXmSA4MC8xNjAgTUh6INeR16TXqNeV16TXmdec
INeX16HXm9eV16DXmS4iLAogICAgICAic2V0dXAiOiBbCiAgICAgICAgIteb157XlSBwMDE6INeh
16TXpyAzLjkwIFYg16LXnCBCQVQrL0JBVC0sINee15Mg15bXqNedINeR15jXldeoINeRLUJBVCsu
IiwKICAgICAgICAi15HXm9ecINem16LXkyDXlNee16rXnyA1INepJyDXnNeU16rXmdeZ16bXkdeV
16og15XXkNeWINen16jXkCDXntee15XXpteiIDEwINepJy4iLAogICAgICAgICJVU0Ig157XoNeV
16rXpyDXkdeW157XnyDXlNee15PXmdeT15QgKNeQ15fXqNeqINeU157XmNei158g157XlteZ158g
15DXqiDXlNec15XXlykuIgogICAgICBdLAogICAgICAicGFyYW1zIjogeyAibGluayI6ICJ1c2Ii
LCAicmFkaW8iOiAwLCAic3RyZWFtIjogMCwgImxlZCI6IDAsICJzcmMiOiAic2lsZW5jZSIgfSwK
ICAgICAgInN3ZWVwIjogeyAia2V5IjogImNwdSIsICJ2YWx1ZXMiOiBbODAsIDE2MCwgMjQwXSB9
LAogICAgICAic3RlcF9zIjogMjAsCiAgICAgICJzaWduYWwiOiAibm9uZSIsCiAgICAgICJtZXRy
aWNzIjogWyJ0ZW1wX2MiXSwKICAgICAgIm1hbnVhbCI6IFsibUFfYXZnIiwgIlYiLCAibm90ZXMi
XQogICAgfSwKICAgIHsKICAgICAgImlkIjogInAwMy1ib290LWlucnVzaCIsCiAgICAgICJzdGFn
ZSI6IDEsCiAgICAgICJ0aXRsZSI6ICLXlteo150g15TXk9ec16fXlCAoYm9vdCkg15XXqden15nX
oteqINee16rXlyIsCiAgICAgICJ3aHkiOiAi15HXlNeT15zXp9eUINeULVJGINei15XXqdeUINeb
15nXldecINeV15nXqSDXp9ek15nXpteqINeW16jXnSDXp9em16jXlC4g16HXldec15zXlCDXp9eY
16DXlCDXkNeVINee15XXldeh16og15fXnNepINeZ15vXldec15nXnSDXnNeQ16rXl9ecINeQ16og
15TXnNeV15cg15HXnNeV15zXkNeULiIsCiAgICAgICJzZXR1cCI6IFsKICAgICAgICAi16HXpNen
IDMuOTAgViDXotecIEJBVCsvQkFULSwg157XkyDXlteo150g15HXntem15EgUGVhay9NYXgtaG9s
ZCAo15DXlSDXoden15XXpCDXotecINeg15LXkyBzaHVudCDXqdecIDAuMSDOqSkuIiwKICAgICAg
ICAi16HXp9eV16Qv157Xldec15jXmdee15jXqCDXkdee16bXkSBNaW4g16LXnCBCQVQrINee15XX
nCBCQVQtINec16fXqNeZ15DXqiDXqden15nXoteqINeU157XqteXLiIsCiAgICAgICAgIteb15HX
lCDXkNeqINeZ16bXmdeQ16og15TXodek16csINeQ16TXoSBQZWFrLCDXlNeT15zXpy4g15fXlteV
16ggMyDXpNei157XmdedINeV16jXqdeV150g15DXqiDXlNeS15HXldeULiIsCiAgICAgICAgIteU
15PXldeg15LXnCDXnteX15XXkdeoINeV16fXldec15gg15vXk9eZINep15TXntep15PXqCDXmdeq
15fXkdeoINee15nXkyDXkNeX16jXmSDXlC1ib290LiIKICAgICAgXSwKICAgICAgInBhcmFtcyI6
IHsgImxpbmsiOiAiZXNwbm93IiwgInJhZGlvIjogMSwgInN0cmVhbSI6IDEsICJ0eHB3ciI6IDIw
LCAiY3B1IjogMjQwIH0sCiAgICAgICJzd2VlcCI6IG51bGwsCiAgICAgICJzdGVwX3MiOiAxNSwK
ICAgICAgInNpZ25hbCI6ICJub25lIiwKICAgICAgIm1ldHJpY3MiOiBbInJzc2lfYXZnIiwgImxv
c3NfcGN0Il0sCiAgICAgICJtYW51YWwiOiBbIm1BX3BlYWsiLCAiVl9zYWciLCAiViIsICJub3Rl
cyJdCiAgICB9LAogICAgewogICAgICAiaWQiOiAicDA0LXN0cmVhbS1kdXR5IiwKICAgICAgInN0
YWdlIjogMSwKICAgICAgInRpdGxlIjogIteW16jXnSDXqdeZ15PXldeoOiBzdHJlYW0g15vXkdeV
15kg157XldecINeT15XXnNenLCBMRUQiLAogICAgICAid2h5IjogItee16TXqNeZ15Mg15HXmdef
INei15zXldeqINeU16jXk9eZ15Ug15HXntem15Eg15fXmdeR15XXqCDXkdec15HXkyDXnNeR15nX
nyDXotec15XXqiDXlNep15nXk9eV16gg15TXqNem15nXoywg15XXnteV15PXkyDXm9ee15Qg15Qt
TEVEINee15XXodeZ16MuIiwKICAgICAgInNldHVwIjogWwogICAgICAgICLXodek16cgMy45MCBW
INei15wgQkFUKy9CQVQtLCDXnteTINeW16jXnSDXkdeY15XXqCDXkS1CQVQrLCBVU0Ig16nXnCDX
lNee16nXk9eoINee16DXldeq16cuIiwKICAgICAgICAi15PXldeg15LXnCDXkS1VU0Ig15HXnteX
16nXkSwgMyDXnicg157XlNee16nXk9eoLCDXp9eVINeo15DXmdeZ15QsINep16DXmdeU150g15HX
kteV15HXlCB+MSDXnicuIiwKICAgICAgICAi16bXoteTIDAgPSDXnteX15XXkdeoINeR15zXmSDX
kNeV15PXmdeVLCDXptei15MgMSA9INep15nXk9eV16gg16jXpteZ16MuINeQ15fXqNeZINeU16jX
mdem15Qg15TXpNei15wgbGVkIDEg157XlNee16HXmiAn15fXmScg15XXqNep15XXnSDXkNeqINeU
15TXpNeo16kg15HXlNei16jXldeqLiIKICAgICAgXSwKICAgICAgInBhcmFtcyI6IHsgImxpbmsi
OiAiZXNwbm93IiwgInJhdGUiOiAxNjAwMCwgImNvZGVjIjogImFkcGNtIiwgImZyYW1lX21zIjog
MjAsICJ0eHB3ciI6IDE0LCAiY3B1IjogMjQwLCAibGVkIjogMCB9LAogICAgICAic3dlZXAiOiB7
ICJrZXkiOiAic3RyZWFtIiwgInZhbHVlcyI6IFswLCAxXSB9LAogICAgICAic3RlcF9zIjogMjAs
CiAgICAgICJzaWduYWwiOiAidG9uZTFrIiwKICAgICAgIm1ldHJpY3MiOiBbImticHMiLCAibG9z
c19wY3QiLCAicnNzaV9hdmciXSwKICAgICAgIm1hbnVhbCI6IFsibUFfYXZnIiwgIm1BX3BlYWsi
LCAiViIsICJub3RlcyJdCiAgICB9LAogICAgewogICAgICAiaWQiOiAicDA1LXNsZWVwLWN1cnJl
bnRzIiwKICAgICAgInN0YWdlIjogMSwKICAgICAgInRpdGxlIjogIteW16jXnteZINep15nXoNeU
OiBsaWdodCDXnteV15wgZGVlcCIsCiAgICAgICJ3aHkiOiAi157XlCDXlNec15XXlyDXpteV16jX
miDXkdeU157Xqteg15QuINen15XXkdeiINeW157XnyDXlNee16rXoNeUINei15wg16HXldec15zX
lCDXldeQ150g16nXmdeg15Qg15HXmdefINep15nXk9eV16jXmdedINeR15vXnNecINee16nXqtec
157Xqi4iLAogICAgICAic2V0dXAiOiBbCiAgICAgICAgIteh16TXpyAzLjkwIFYg16LXnCBCQVQr
L0JBVC0sINee15XXnNeY15nXnteY16gg15HXmNeV15XXlyDCtUEg15HXmNeV16gg15EtQkFUKy4i
LAogICAgICAgICLXkdeY15XXldeXIMK1QSDXmdepINee16TXnCDXnteq15cg16LXnCDXlNee15M6
INeX15HXqCDXnteq15Iv15LXqdeoINeR157Xp9eR15nXnCDXnNee15MsINeh15LXldeoINeQ15XX
qteVINeR15TXqtei15XXqNeo15XXqiDXldek16rXlyDXqNenINeR15bXntefINeU16nXmdeg15Qs
INeQ15fXqNeqINeU15zXldeXINei15zXldecINec15TXmdeq16fXoiDXkdeU16rXoteV16jXqNeV
16ouIiwKICAgICAgICAi15TXqdeZ16DXlCDXl9eTLdek16LXnteZ16o6INeU15zXldeXINeZ16nX
nyAxMCDXqScsINee16rXoteV16jXqCDXldeX15XXlteoINec16LXkdeV15MuINen16jXkCDXkNeq
INeU16LXqNeaINeU15nXpteZ15Eg15HXkNee16bXoiDXl9ec15XXnyDXlNep15nXoNeULiIsCiAg
ICAgICAgIlVTQiDXqdecINeU157XqdeT16gg157XoNeV16rXpyDXkdeW157XnyDXlNee15PXmdeT
15QuIgogICAgICBdLAogICAgICAicGFyYW1zIjogeyAibGluayI6ICJlc3Bub3ciLCAic3RyZWFt
IjogMSwgImxlZCI6IDAsICJjcHUiOiAyNDAgfSwKICAgICAgInN3ZWVwIjogeyAia2V5IjogInNs
ZWVwIiwgInZhbHVlcyI6IFsibGlnaHQ6MTAiLCAiZGVlcDoxMCJdIH0sCiAgICAgICJzdGVwX3Mi
OiAyNSwKICAgICAgInNpZ25hbCI6ICJub25lIiwKICAgICAgIm1ldHJpY3MiOiBbImRyb3BvdXRf
bWF4X21zIl0sCiAgICAgICJtYW51YWwiOiBbInVBX3NsZWVwIiwgIm1BX3BlYWsiLCAiViIsICJu
b3RlcyJdCiAgICB9LAogICAgewogICAgICAiaWQiOiAicDA2LWJhdC12cy11c2ItcGF0aCIsCiAg
ICAgICJzdGFnZSI6IDEsCiAgICAgICJ0aXRsZSI6ICLXnteh15zXldecINeU15bXoNeUOiBCQVQg
157XldecIFVTQiA1IFYiLAogICAgICAid2h5IjogIteU157XldeV16HXqiDXldeU157XmNei158g
157Xqteg15TXkteZ150g15DXl9eo16og15HXm9ecINee16HXnNeV15wuINee16jXkNeUINeb157X
lCDXlNeh16TXpyDXlNeV15zXmiDXnNeQ15nXkdeV15Mg15XXkNedINee16HXnNeV15wg15QtVVNC
INee15XXodeZ16Mg16jXotepINec15DXldeT15nXlS4iLAogICAgICAic2V0dXAiOiBbCiAgICAg
ICAgItem16LXkyBWPTMuOTog16HXpNenIDMuOTAgViDXotecIEJBVCsvQkFULSwg157XkyDXlteo
150g15HXmNeV16gg15EtQkFUKywgVVNCINee16DXldeq16cuIiwKICAgICAgICAi16bXoteTIFY9
NS4wOiDXoNeq16cg15DXqiBCQVQsINeU15bXnyDXk9eo15ogVVNCLUMg157XnteTIFVTQiAoVVNC
IG1ldGVyKSDXkNeVINee16HXpNenIDUuMDAgViDXotedINee15Mg15HXmNeV16guIiwKICAgICAg
ICAi16nXoNeZINeU16bXoteT15nXnSDXkdeQ15XXqteVINen15nXqdeV16gg15XXkNeV16rXlSDX
nteo15fXpyAo15PXldeg15LXnCAzINeeJyksINeQ15XXqteVINeo157Xp9eV15wgMzAg16FcItee
LiIsCiAgICAgICAgIteU16nXldeV15Qg15LXnSDXkNeqIGZsb29yX2RiZnM6INeo16LXqSDXnteU
157XnteZ16gv15TXnteY16LXnyDXnteV16TXmdeiINeR16jXptek16og15TXqNei16kuIgogICAg
ICBdLAogICAgICAicGFyYW1zIjogeyAibGluayI6ICJlc3Bub3ciLCAicmF0ZSI6IDE2MDAwLCAi
Y29kZWMiOiAicGNtMTYiLCAiZnJhbWVfbXMiOiAyMCwgInR4cHdyIjogMTQsICJzcmMiOiAibWlj
IiwgImdhaW4iOiAxMiB9LAogICAgICAic3dlZXAiOiBudWxsLAogICAgICAibWFudWFsX3N3ZWVw
IjogeyAiZmllbGQiOiAiViIsICJ2YWx1ZXMiOiBbMy45LCA1LjBdIH0sCiAgICAgICJzdGVwX3Mi
OiAyMCwKICAgICAgInNpZ25hbCI6ICJ0b25lMWsiLAogICAgICAibWV0cmljcyI6IFsiZmxvb3Jf
ZGJmcyIsICJzbnJfZGIiLCAibGV2ZWxfZGJmcyIsICJsb3NzX3BjdCJdLAogICAgICAibWFudWFs
IjogWyJtQV9hdmciLCAiViIsICJub3RlcyJdCiAgICB9LAogICAgewogICAgICAiaWQiOiAibTAx
LXNlbGYtbm9pc2UiLAogICAgICAic3RhZ2UiOiAyLAogICAgICAidGl0bGUiOiAi16jXotepINei
16bXnteZINep15wg15TXnteZ16fXqNeV16TXldefIiwKICAgICAgIndoeSI6ICLXqNem16TXqiDX
lNeo16LXqSDXqdecINeU157Xmden16jXldek15XXnyDXkdeX15PXqCDXqden15g6INeU15LXkdeV
15wg15TXqteX16rXldefINec15vXnCBTTlIg16nXoNee15PXldeTINeR15TXntep15ouIiwKICAg
ICAgInNldHVwIjogWwogICAgICAgICLXntep15PXqCDXkS1VU0IgKGxpbmsgdXNiKSDXm9eT15kg
15zXoNeY16jXnCDXkNeqINeU16jXk9eZ15UuINeX15PXqCDXqden15gsINee15bXktefINeV157X
kNeV15XXqNeoINeb15HXldeZ15nXnS4iLAogICAgICAgICLXlNec15XXlyDXqdeV15vXkSDXotec
INeh16TXldeSL9ee15LXkdeqICjXnNeQINei15wg15TXqdeV15zXl9efKSDXm9eT15kg15zXkCDX
nNen15zXldeYINeo16LXmdeT15XXqiwg15fXldeoINeU157Xmden16jXldek15XXnyDXnNee16LX
nNeULiIsCiAgICAgICAgIteo157Xp9eV15zXmSDXlNee15fXqdeRINee15XXqdeq16fXmdedLiDX
kNecINeq15PXkdeoINeR15bXntefINeU15TXp9ec15jXlC4iCiAgICAgIF0sCiAgICAgICJwYXJh
bXMiOiB7ICJsaW5rIjogInVzYiIsICJzcmMiOiAibWljIiwgInJhdGUiOiAxNjAwMCwgImNvZGVj
IjogInBjbTE2IiwgImZyYW1lX21zIjogMjAsICJnYWluIjogMTIsICJyYWRpbyI6IDAgfSwKICAg
ICAgInN3ZWVwIjogbnVsbCwKICAgICAgInN0ZXBfcyI6IDE1LAogICAgICAic2lnbmFsIjogInNp
bGVuY2UiLAogICAgICAibWV0cmljcyI6IFsiZmxvb3JfZGJmcyIsICJsZXZlbF9kYmZzIiwgInBl
YWtfZGJmcyIsICJkYyJdLAogICAgICAibWFudWFsIjogWyJub3RlcyJdCiAgICB9LAogICAgewog
ICAgICAiaWQiOiAibTAyLWdhaW4tY2xpcHBpbmciLAogICAgICAic3RhZ2UiOiAyLAogICAgICAi
dGl0bGUiOiAi15TXkteR16gg15PXmdeS15nXmNec15ksINeo15XXldeZ15Qg15UtREMiLAogICAg
ICAid2h5IjogItee15XXpteQINeQ16og15TXlNeS15HXqCDXqdeR15Ug15TXmNeV158g15HXqNeV
16gg15XXlNeo16LXqSDXnNeQINei15XXnNeUINeZ15fXkyDXkNeZ16rXlSwg15XXkNeZ16TXlCDX
nteq15fXmdec15Qg16jXldeV15nXlC4g157XqNeQ15Qg15LXnSDXkNedINeZ16kg15TXmdeh15gg
REMg16nXnteq16DXpNeXINei150g15TXlNeS15HXqC4iLAogICAgICAic2V0dXAiOiBbCiAgICAg
ICAgImxpbmsgdXNiLiDXqNee16fXldecINeU157Xl9ep15EgMzAg16FcIteeINee15XXnCDXl9eV
16gg15TXnteZ16fXqNeV16TXldefLCDXotecINeQ15XXqteVINem15nXqCwg15HXkNeV16rXlSDX
kteV15HXlC4iLAogICAgICAgICLXoteV16bXnteqINeU157Xoteo15vXqiDXp9eR15XXoteUINec
15DXldeo15og15vXnCDXlNem16LXk9eZ150gKNeo16nXldedINeQ15XXqteUINeR15TXoteo15XX
qiDXqdecINem16LXkyAwKS4iLAogICAgICAgICLXkNecINeq15bXmdeWINeQ16og15TXnNeV15cg
15DXlSDXkNeqINeU16jXnten15XXnCDXkdeZ158g15TXptei15PXmdedLiIKICAgICAgXSwKICAg
ICAgInBhcmFtcyI6IHsgImxpbmsiOiAidXNiIiwgInNyYyI6ICJtaWMiLCAicmF0ZSI6IDE2MDAw
LCAiY29kZWMiOiAicGNtMTYiLCAiZnJhbWVfbXMiOiAyMCwgInJhZGlvIjogMCB9LAogICAgICAi
c3dlZXAiOiB7ICJrZXkiOiAiZ2FpbiIsICJ2YWx1ZXMiOiBbMCwgNiwgMTIsIDE4LCAyNCwgMzBd
IH0sCiAgICAgICJzdGVwX3MiOiA4LAogICAgICAic2lnbmFsIjogInRvbmUxayIsCiAgICAgICJt
ZXRyaWNzIjogWyJsZXZlbF9kYmZzIiwgInBlYWtfZGJmcyIsICJjbGlwIiwgInNucl9kYiIsICJ0
aGRfcGN0IiwgImZsb29yX2RiZnMiLCAiZGMiXSwKICAgICAgIm1hbnVhbCI6IFsicmF0aW5nIiwg
Im5vdGVzIl0KICAgIH0sCiAgICB7CiAgICAgICJpZCI6ICJtMDMtbWF4LWxldmVsIiwKICAgICAg
InN0YWdlIjogMiwKICAgICAgInRpdGxlIjogIteo157XlCDXnten16HXmdee15zXmdeqINec16TX
oNeZINei15nXldeV16ogKG1heCBTUEwpIiwKICAgICAgIndoeSI6ICLXm9ee15Qg15fXltenINeQ
16TXqdeoINec15PXkdeoL9ec16DXktefINen16jXldeRINec157Xmden16jXldek15XXnyDXoteT
INep15TXldeQINee16rXoteV15XXqiwg15HXlNeS15HXqCAwLiIsCiAgICAgICJzZXR1cCI6IFsK
ICAgICAgICAibGluayB1c2IsIGdhaW4gMC4g16jXnten15XXnCDXlNee15fXqdeRINeR16LXldem
157XlCDXkteR15XXlNeUINen15HXldei15QuIiwKICAgICAgICAi15HXm9ecINem16LXkyDXp9eo
15Eg15DXqiDXlNeo157Xp9eV15wg15zXl9eV16gg15TXnteZ16fXqNeV16TXldefINec157XqNeX
16cg16nXkdeY15HXnNeUICjXnteY16jXmdedOiAwLjUsIDAuMiwgMC4xLCAwLjA1KS4iLAogICAg
ICAgICLXkNedINeZ16kg157XkyBTUEwgKNeQ15Ug15DXpNec15nXp9em15nXlCDXkdeY15zXpNeV
158pINec15nXkyDXlNee15nXp9eo15XXpNeV158sINeo16nXldedIGRCIFNQTCDXkdeU16LXqNeV
16ouIiwKICAgICAgICAi15TXp9ek15Mg16nXlNeo157Xp9eV15wg16LXptee15Ug15zXkCDXnteq
16LXldeV16o6INeQ150gVEhEINeS15HXldeUINeS150g15EtMC41INeeJywg15TXoNee15og15DX
qiDXlNee16LXqNeb16og15XXlNeq15fXnCDXnteX15PXqS4iCiAgICAgIF0sCiAgICAgICJwYXJh
bXMiOiB7ICJsaW5rIjogInVzYiIsICJzcmMiOiAibWljIiwgInJhdGUiOiAxNjAwMCwgImNvZGVj
IjogInBjbTE2IiwgImdhaW4iOiAwLCAicmFkaW8iOiAwIH0sCiAgICAgICJzd2VlcCI6IG51bGws
CiAgICAgICJtYW51YWxfc3dlZXAiOiB7ICJmaWVsZCI6ICJkaXN0YW5jZV9tIiwgInZhbHVlcyI6
IFswLjUsIDAuMiwgMC4xLCAwLjA1XSB9LAogICAgICAic3RlcF9zIjogNiwKICAgICAgInNpZ25h
bCI6ICJ0b25lMWsiLAogICAgICAibWV0cmljcyI6IFsibGV2ZWxfZGJmcyIsICJwZWFrX2RiZnMi
LCAiY2xpcCIsICJ0aGRfcGN0Il0sCiAgICAgICJtYW51YWwiOiBbImRpc3RhbmNlX20iLCAibm90
ZXMiXQogICAgfSwKICAgIHsKICAgICAgImlkIjogIm0wNC1mcmVxLXJlc3BvbnNlIiwKICAgICAg
InN0YWdlIjogMiwKICAgICAgInRpdGxlIjogIteq15LXldeR16og16rXk9eoICjXodeV15XXmdek
IDEwMCBIeiDXoteTIDgga0h6KSIsCiAgICAgICJ3aHkiOiAi15DXmdeaINeU157Xmden16jXldek
15XXnyDXldeU157Xodeg158g15TXk9eZ15LXmdeY15zXmSDXntei16bXkdeZ150g15DXqiDXlNem
15zXmdecLiDXoNee15PXkyDXnteV15wg15DXldeq15Ug16jXnten15XXnCwg15DXliDXlteUINeU
16nXldeV15DXqteZINeR15nXnyDXnNeV15fXldeqINeV15TXkteT16jXldeqLCDXnNeQINeQ15HX
odeV15zXldeY15kuIiwKICAgICAgInNldHVwIjogWwogICAgICAgICJsaW5rIHVzYiwgcmF0ZSA0
NDEwMCDXm9eT15kg16nXlNee16HXoNefINep15wg15TXp9em15Eg15zXkCDXmdeX16rXldeaLiIs
CiAgICAgICAgIteo157Xp9eV15wgMzAg16FcIteeINei15wg15TXpteZ16gg16nXnCDXl9eV16gg
15TXnteZ16fXqNeV16TXldefLCDXoteV16bXnteUINeR15nXoNeV16DXmdeqIChsZXZlbCDXkdeh
15HXmdeR15XXqiAtMjAgZEJGUyDXkdeY15XXnykuIiwKICAgICAgICAi15DXldeq15Ug16jXnten
15XXnCDXldeQ15XXqteVINee15nXp9eV150g15zXm9ecINec15XXlyDXqdee16nXldeV15nXnS4g
16jXqdeV150g15DXqiDXk9eS150g15TXqNee16fXldecINeR15TXoteo15XXqi4iCiAgICAgIF0s
CiAgICAgICJwYXJhbXMiOiB7ICJsaW5rIjogInVzYiIsICJzcmMiOiAibWljIiwgInJhdGUiOiA0
NDEwMCwgImNvZGVjIjogInBjbTE2IiwgImdhaW4iOiAxMiwgInJhZGlvIjogMCB9LAogICAgICAi
c3dlZXAiOiBudWxsLAogICAgICAic3RlcF9zIjogOCwKICAgICAgInNpZ25hbCI6ICJzd2VlcCIs
CiAgICAgICJtZXRyaWNzIjogWyJmciIsICJsZXZlbF9kYmZzIiwgImZsb29yX2RiZnMiXSwKICAg
ICAgIm1hbnVhbCI6IFsibm90ZXMiXQogICAgfSwKICAgIHsKICAgICAgImlkIjogIm0wNS1taWMt
b3JpZW50YXRpb24iLAogICAgICAic3RhZ2UiOiAyLAogICAgICAidGl0bGUiOiAi15vXmdeV15XX
nyDXlNee15nXp9eo15XXpNeV158g157XldecINeU157Xp9eV16giLAogICAgICAid2h5IjogIteU
157Xmden16jXldek15XXnyDXlNeV15Ag15fXldeoINen15jXnyDXkdem15Mg15DXl9eTINep15wg
15TXnNeV15cuINeb157XlCDXqNee15Qg15XXkteV15XXnyDXkNeV15HXk9eZ150g15vXqdeU15XX
kCDXpNeV16DXlCDXlNem15nXk9eUINeQ15Ug15DXl9eV16jXlCAo157XpteRINeQ157Xmdeq15kg
15HXm9eZ16Ev16LXnCDXlNeS15XXoykuIiwKICAgICAgInNldHVwIjogWwogICAgICAgICJsaW5r
IHVzYiwg16jXnten15XXnCA1MCDXoVwi154sINei15XXptee15Qg16fXkdeV16LXlC4iLAogICAg
ICAgICLXodeV15HXkSDXkNeqINeU15zXldeXINeR157Xp9eV150gKNec15Ag15DXqiDXlNeo157X
p9eV15wpINec16TXmSDXlNem16LXkzogMMKwID0g15fXldeoINeU157Xmden16jXldek15XXnyDX
nteV15wg15TXqNee16fXldecLCA5MMKwID0g16bXkywgMTgwwrAgPSDXkteRINeU15zXldeXINee
15XXnCDXlNeo157Xp9eV15wuIiwKICAgICAgICAi16jXqdeV150g15DXqiDXlNeW15XXldeZ16og
15HXotee15XXk9eqINeU16LXqNeV16ouIgogICAgICBdLAogICAgICAicGFyYW1zIjogeyAibGlu
ayI6ICJ1c2IiLCAic3JjIjogIm1pYyIsICJyYXRlIjogMTYwMDAsICJjb2RlYyI6ICJwY20xNiIs
ICJnYWluIjogMTIsICJyYWRpbyI6IDAgfSwKICAgICAgInN3ZWVwIjogbnVsbCwKICAgICAgIm1h
bnVhbF9zd2VlcCI6IHsgImZpZWxkIjogIm5vdGVzIiwgInZhbHVlcyI6IFsiMMKwIiwgIjkwwrAi
LCAiMTgwwrAiXSB9LAogICAgICAic3RlcF9zIjogOCwKICAgICAgInNpZ25hbCI6ICJzd2VlcCIs
CiAgICAgICJtZXRyaWNzIjogWyJsZXZlbF9kYmZzIiwgImZyIiwgInNucl9kYiJdLAogICAgICAi
bWFudWFsIjogWyJub3RlcyJdCiAgICB9LAogICAgewogICAgICAiaWQiOiAibTA2LXNwZWVjaC0x
bSIsCiAgICAgICJzdGFnZSI6IDIsCiAgICAgICJ0aXRsZSI6ICLXk9eZ15HXldeoINee157XmNeo
OiDXlNeQ15bXoNeUIiwKICAgICAgIndoeSI6ICLXlNee16HXpNeo15nXnSDXnNeQINee16HXpNeo
15nXnSDXlNeb15XXnDog16bXmdeV158g15TXkNeW16DXlCDXnNeT15nXkdeV16gg15DXnteZ16rX
mSDXkdee16jXl9enINep15nXnteV16kg16jXkteZ15wuIiwKICAgICAgInNldHVwIjogWwogICAg
ICAgICJsaW5rIHVzYi4g15PXkdeoINee157XqNeX16cgMSDXnicg157XlNee15nXp9eo15XXpNeV
158sINeR16fXldecINeo15LXmdecLCDXntep16TXmCDXp9eR15XXoiAo15zXntep15wg16fXqNeZ
15DXqiDXnteh16TXqNeZ150gMSDXoteTIDIwKS4iLAogICAgICAgICLXkNeX16jXmSDXlNeo15nX
pteUINeU15DXltefINeR15TXp9ec15jXlCDXkS3wn46nINeV16rXnyDXpteZ15XXnyAxLTUgKDUg
PSDXm9ee15Ug15zXqdee15XXoiDXkdeX15PXqCkuIiwKICAgICAgICAi15fXlteV16gg16LXnSBn
YWluINeQ15fXqCDXnteU157XodeaICfXl9eZJyDXkNedINem16jXmdeaLCDXm9ecINeo15nXpteU
INeg16nXnteo16og15HXoNek16jXky4iCiAgICAgIF0sCiAgICAgICJwYXJhbXMiOiB7ICJsaW5r
IjogInVzYiIsICJzcmMiOiAibWljIiwgInJhdGUiOiAxNjAwMCwgImNvZGVjIjogInBjbTE2Iiwg
ImdhaW4iOiAxMiwgInJhZGlvIjogMCB9LAogICAgICAic3dlZXAiOiBudWxsLAogICAgICAic3Rl
cF9zIjogMTUsCiAgICAgICJzaWduYWwiOiAic3BlZWNoIiwKICAgICAgIm1ldHJpY3MiOiBbImxl
dmVsX2RiZnMiLCAicGVha19kYmZzIiwgImZsb29yX2RiZnMiLCAiY2xpcCJdLAogICAgICAibWFu
dWFsIjogWyJkaXN0YW5jZV9tIiwgInJhdGluZyIsICJub3RlcyJdCiAgICB9LAogICAgewogICAg
ICAiaWQiOiAibTA3LXJhZGlvLW5vaXNlLXR4cHdyIiwKICAgICAgInN0YWdlIjogMiwKICAgICAg
InRpdGxlIjogIteo16LXqSDXqNeT15nXlSDXqdeg15vXoNehINec157Xmden16jXldek15XXnyAo
dHhwd3IpIiwKICAgICAgIndoeSI6ICLXpNeo16bXmSDXlNep15nXk9eV16gg15nXm9eV15zXmded
INec15TXmdeb16DXoSDXnNee15nXp9eo15XXpNeV158g15XXnNee16rXlyDXm9eW157XlteV150u
INeR15XXk9enINeQ150g16jXptek16og15TXqNei16kg16LXldec15Qg16LXnSDXlNeh16TXpyDX
lNep15nXk9eV16guIiwKICAgICAgInNldHVwIjogWwogICAgICAgICLXodek16cgMy45MCBWINei
15wgQkFUKy9CQVQtLCBVU0Ig16nXnCDXlNee16nXk9eoINee16DXldeq16cgKNeb15PXmSDXqdec
15Ag15nXlNeZ15Qg157Xodec15XXnCDXqNei16kg15PXqNeaINeULVVTQikuIiwKICAgICAgICAi
15PXldeg15LXnCAzINeeJywg16fXlSDXqNeQ15nXmdeULiDXl9eT16gg16nXp9eYLCDXqNee16fX
ldec15nXnSDXnteV16nXqten15nXnSwg15zXldeXINei15wg16HXpNeV15IuIiwKICAgICAgICAi
15TXkNeW158g15zXlNen15zXmNeV16o6INeW157XlteV150g15HXp9em15Eg15TXnteh15LXqNeV
16ogKDUwIEh6INeRLWZyYW1lIDIwIG1zKSDXntei15nXkyDXotecINem15nXnteV15Mg157XlNeo
15PXmdeVLiIKICAgICAgXSwKICAgICAgInBhcmFtcyI6IHsgImxpbmsiOiAiZXNwbm93IiwgInNy
YyI6ICJtaWMiLCAicmF0ZSI6IDE2MDAwLCAiY29kZWMiOiAicGNtMTYiLCAiZnJhbWVfbXMiOiAy
MCwgImdhaW4iOiAyNCB9LAogICAgICAic3dlZXAiOiB7ICJrZXkiOiAidHhwd3IiLCAidmFsdWVz
IjogWzIsIDgsIDE0LCAyMF0gfSwKICAgICAgInN0ZXBfcyI6IDEwLAogICAgICAic2lnbmFsIjog
InNpbGVuY2UiLAogICAgICAibWV0cmljcyI6IFsiZmxvb3JfZGJmcyIsICJsZXZlbF9kYmZzIiwg
InBlYWtfZGJmcyIsICJyc3NpX2F2ZyIsICJsb3NzX3BjdCJdLAogICAgICAibWFudWFsIjogWyJy
YXRpbmciLCAibm90ZXMiXQogICAgfSwKICAgIHsKICAgICAgImlkIjogIm0wOC1yYWRpby1vbm9m
Zi11c2IiLAogICAgICAic3RhZ2UiOiAyLAogICAgICAidGl0bGUiOiAi16jXotepINee15nXp9eo
15XXpNeV1586INeo15PXmdeVINeb15HXldeZINee15XXnCDXk9eV15zXpyAo15PXqNeaIFVTQiki
LAogICAgICAid2h5IjogIteQ15XXqteVINee16HXnNeV15wgVVNCLCDXqNenINeU16jXk9eZ15Ug
157Xqdeq16DXlC4g157XpNeo15nXkyDXqNei16kg16nXkdeQINee15TXqNeT15nXlSDXotem157X
lSDXnteo16LXqSDXqdecINeU15zXldeXLiIsCiAgICAgICJzZXR1cCI6IFsKICAgICAgICAibGlu
ayB1c2IsIGdhaW4gMjQsINeX15PXqCDXqden15gsINec15XXlyDXotecINeh16TXldeSLCDXqNee
16fXldec15nXnSDXnteV16nXqten15nXnS4iLAogICAgICAgICLXptei15MgcmFkaW89MCDXm9eZ
15HXldeZINee15zXkCDXqdecINeU16jXk9eZ15UsINem16LXkyByYWRpbz0xINeo15PXmdeVINeT
15XXnNenINeR157XpteRINeU157Xqteg15QuIiwKICAgICAgICAi15DXnSDXkNek16nXqCwg15TX
ltefINeQ16og15TXnNeV15cg154tVVNCINep15wg157Xl9ep15Eg16DXmdeZ15Mg16LXnCDXodeV
15zXnNeUINeb15PXmSDXnNeg15jXqNecINeo16LXqSDXnteY16LXny4iCiAgICAgIF0sCiAgICAg
ICJwYXJhbXMiOiB7ICJsaW5rIjogInVzYiIsICJzcmMiOiAibWljIiwgInJhdGUiOiAxNjAwMCwg
ImNvZGVjIjogInBjbTE2IiwgImdhaW4iOiAyNCB9LAogICAgICAic3dlZXAiOiB7ICJrZXkiOiAi
cmFkaW8iLCAidmFsdWVzIjogWzAsIDFdIH0sCiAgICAgICJzdGVwX3MiOiAxMCwKICAgICAgInNp
Z25hbCI6ICJzaWxlbmNlIiwKICAgICAgIm1ldHJpY3MiOiBbImZsb29yX2RiZnMiLCAibGV2ZWxf
ZGJmcyIsICJwZWFrX2RiZnMiLCAiZGMiXSwKICAgICAgIm1hbnVhbCI6IFsibm90ZXMiXQogICAg
fSwKICAgIHsKICAgICAgImlkIjogIm0wOS1kaWdpdGFsLWZsb29yIiwKICAgICAgInN0YWdlIjog
MiwKICAgICAgInRpdGxlIjogIteo16bXpNeUINeT15nXkteZ15jXnNeZ16o6IHNyYz1zaWxlbmNl
INeVLXNyYz10b25lINeT16jXmiDXlNeo15PXmdeVIiwKICAgICAgIndoeSI6ICLXnten15XXqCDX
pNeg15nXnteZINeR15zXmSDXkNen15XXodeY15nXp9eUOiDXnteo15DXlCDXnteUINeU16fXmdep
15XXqCDXldeU16fXldeT16cg16LXldep15nXnSDXnNeR15MuINeb15wg16jXotepINeb15DXnyDX
nNeQINeR15Ag157XlNee15nXp9eo15XXpNeV158uIiwKICAgICAgInNldHVwIjogWwogICAgICAg
ICLXodek16cgMy45MCBWINei15wgQkFUKy9CQVQtLCDXk9eV16DXktecIDMg154nLCDXp9eVINeo
15DXmdeZ15QuIiwKICAgICAgICAi16bXoteTIHNpbGVuY2U6INeU16jXnteUINeU157Xqten15HX
nNeqINem16jXmdeb15Qg15zXqden16Mg16jXpyDXkNeqINeU16fXldeT16cuINem16LXkyB0b25l
OiDXmNeV158g16TXoNeZ157XmSAxIGtIeiDXkS0xMi0gZEJGUy4iLAogICAgICAgICLXkNeZ158g
16bXldeo15og15HXqNee16fXldecLCDXlNeX15PXqCDXnNeQINee16nXoNeUINeb15DXny4iCiAg
ICAgIF0sCiAgICAgICJwYXJhbXMiOiB7ICJsaW5rIjogImVzcG5vdyIsICJyYXRlIjogMTYwMDAs
ICJjb2RlYyI6ICJwY20xNiIsICJmcmFtZV9tcyI6IDIwLCAidHhwd3IiOiAxNCwgImdhaW4iOiAw
IH0sCiAgICAgICJzd2VlcCI6IHsgImtleSI6ICJzcmMiLCAidmFsdWVzIjogWyJzaWxlbmNlIiwg
InRvbmUiXSB9LAogICAgICAic3RlcF9zIjogMTAsCiAgICAgICJzaWduYWwiOiAibm9uZSIsCiAg
ICAgICJtZXRyaWNzIjogWyJsZXZlbF9kYmZzIiwgImZsb29yX2RiZnMiLCAic25yX2RiIiwgInRo
ZF9wY3QiLCAibG9zc19wY3QiLCAiZHJvcG91dHMiXSwKICAgICAgIm1hbnVhbCI6IFsibm90ZXMi
XQogICAgfSwKICAgIHsKICAgICAgImlkIjogImMwMS1jb2RlYy04ayIsCiAgICAgICJzdGFnZSI6
IDMsCiAgICAgICJ0aXRsZSI6ICLXnteY16jXmdem16og16fXldeT16c6IDgwMDAgSHoiLAogICAg
ICAid2h5IjogIteR16fXpteRINeY15zXpNeV16DXmSwg15vXnteUINeQ15nXm9eV16og15XXp9em
15Eg16DXqteV16DXmdedINeb15wg16fXldeT16cg16DXldeq158uINeX15zXpyAxINep15wg157X
mNeo15nXpteqINen15XXk9enw5fXp9em15EuIiwKICAgICAgInNldHVwIjogWwogICAgICAgICLX
odek16cgMy45MCBWINei15wgQkFUKy9CQVQtLCDXk9eV16DXktecIDMg154nLCDXp9eVINeo15DX
mdeZ15QuIiwKICAgICAgICAic3JjIHRvbmUgKNeY15XXnyDXpNeg15nXnteZKSDXm9eT15kg15zX
nteT15XXkyDXqNenINeQ16og15TXp9eV15PXpyDXldeU16fXmdep15XXqCwg15HXnNeZINeQ16fX
ldeh15jXmden15QuIiwKICAgICAgICAi15DXl9eo15kg15TXqNeZ16bXlCDXlNeQ15bXnyDXnNeb
15wg16bXoteTINeV16rXnyDXpteZ15XXny4iCiAgICAgIF0sCiAgICAgICJwYXJhbXMiOiB7ICJs
aW5rIjogImVzcG5vdyIsICJzcmMiOiAidG9uZSIsICJyYXRlIjogODAwMCwgImZyYW1lX21zIjog
MjAsICJ0eHB3ciI6IDE0IH0sCiAgICAgICJzd2VlcCI6IHsgImtleSI6ICJjb2RlYyIsICJ2YWx1
ZXMiOiBbInBjbTE2IiwgInBjbTgiLCAidWxhdyIsICJhZHBjbSJdIH0sCiAgICAgICJzdGVwX3Mi
OiAxMCwKICAgICAgInNpZ25hbCI6ICJub25lIiwKICAgICAgIm1ldHJpY3MiOiBbInNucl9kYiIs
ICJ0aGRfcGN0IiwgImZsb29yX2RiZnMiLCAia2JwcyIsICJsb3NzX3BjdCIsICJqaXR0ZXJfbXMi
XSwKICAgICAgIm1hbnVhbCI6IFsicmF0aW5nIiwgIm5vdGVzIl0KICAgIH0sCiAgICB7CiAgICAg
ICJpZCI6ICJjMDItY29kZWMtMTZrIiwKICAgICAgInN0YWdlIjogMywKICAgICAgInRpdGxlIjog
Itee15jXqNeZ16bXqiDXp9eV15PXpzogMTYwMDAgSHoiLAogICAgICAid2h5IjogIteU16fXpteR
INeU157XqteV15vXoNefINec16nXmdee15XXqS4g15fXnNenIDIg16nXnCDXlNee15jXqNeZ16bX
lC4iLAogICAgICAic2V0dXAiOiBbCiAgICAgICAgIteh16TXpyAzLjkwIFYg16LXnCBCQVQrL0JB
VC0sINeT15XXoNeS15wgMyDXnicsINen15Ug16jXkNeZ15nXlC4iLAogICAgICAgICJzcmMgdG9u
ZS4g15DXl9eo15kg15TXqNeZ16bXlCDXlNeQ15bXnyDXnNeb15wg16bXoteTINeV16rXnyDXpteZ
15XXny4iCiAgICAgIF0sCiAgICAgICJwYXJhbXMiOiB7ICJsaW5rIjogImVzcG5vdyIsICJzcmMi
OiAidG9uZSIsICJyYXRlIjogMTYwMDAsICJmcmFtZV9tcyI6IDIwLCAidHhwd3IiOiAxNCB9LAog
ICAgICAic3dlZXAiOiB7ICJrZXkiOiAiY29kZWMiLCAidmFsdWVzIjogWyJwY20xNiIsICJwY204
IiwgInVsYXciLCAiYWRwY20iXSB9LAogICAgICAic3RlcF9zIjogMTAsCiAgICAgICJzaWduYWwi
OiAibm9uZSIsCiAgICAgICJtZXRyaWNzIjogWyJzbnJfZGIiLCAidGhkX3BjdCIsICJmbG9vcl9k
YmZzIiwgImticHMiLCAibG9zc19wY3QiLCAiaml0dGVyX21zIl0sCiAgICAgICJtYW51YWwiOiBb
InJhdGluZyIsICJtQV9hdmciLCAibm90ZXMiXQogICAgfSwKICAgIHsKICAgICAgImlkIjogImMw
My1jb2RlYy0zMmsiLAogICAgICAic3RhZ2UiOiAzLAogICAgICAidGl0bGUiOiAi157XmNeo15nX
pteqINen15XXk9enOiAzMjAwMCBIeiIsCiAgICAgICJ3aHkiOiAi16fXpteRINeS15HXldeUOiBw
Y20xNiDXm9eQ158gPSA1MTIga2Jwcywg157Xqten16jXkSDXnNeS15HXldecINep15wgRVNQLU5P
Vy4g15fXnNenIDMg16nXnCDXlNee15jXqNeZ16bXlC4iLAogICAgICAic2V0dXAiOiBbCiAgICAg
ICAgIteh16TXpyAzLjkwIFYg16LXnCBCQVQrL0JBVC0sINeT15XXoNeS15wgMyDXnicsINen15Ug
16jXkNeZ15nXlC4iLAogICAgICAgICJzcmMgdG9uZS4g16nXmdedINec15Eg15wtbG9zc19wY3Qg
15XXnC1rYnBzOiDXlteUINeU157Xp9eV150g16nXkdeVINeU16fXmdep15XXqCDXnteq15fXmdec
INec15TXmdeX16DXpy4iCiAgICAgIF0sCiAgICAgICJwYXJhbXMiOiB7ICJsaW5rIjogImVzcG5v
dyIsICJzcmMiOiAidG9uZSIsICJyYXRlIjogMzIwMDAsICJmcmFtZV9tcyI6IDIwLCAidHhwd3Ii
OiAxNCB9LAogICAgICAic3dlZXAiOiB7ICJrZXkiOiAiY29kZWMiLCAidmFsdWVzIjogWyJwY20x
NiIsICJwY204IiwgInVsYXciLCAiYWRwY20iXSB9LAogICAgICAic3RlcF9zIjogMTAsCiAgICAg
ICJzaWduYWwiOiAibm9uZSIsCiAgICAgICJtZXRyaWNzIjogWyJzbnJfZGIiLCAidGhkX3BjdCIs
ICJmbG9vcl9kYmZzIiwgImticHMiLCAibG9zc19wY3QiLCAiaml0dGVyX21zIiwgImRyb3BvdXRz
Il0sCiAgICAgICJtYW51YWwiOiBbInJhdGluZyIsICJub3RlcyJdCiAgICB9LAogICAgewogICAg
ICAiaWQiOiAiYzA0LWNvZGVjLXNwZWVjaCIsCiAgICAgICJzdGFnZSI6IDMsCiAgICAgICJ0aXRs
ZSI6ICLXp9eV15PXp9eZ150g16LXnCDXk9eZ15HXldeoINeQ157Xmdeq15kiLAogICAgICAid2h5
IjogIteY15XXnyDXpNeg15nXnteZINec15Ag15fXldep16Mg15DXqiDXm9ecINeU15DXqNeY15nX
pNen15jXmdedICjXnNee16nXnCBBRFBDTSDXotecINei15nXpteV16jXmdedKS4g15vXkNefINee
16nXldeV15nXnSDXkdeQ15XXltefLiIsCiAgICAgICJzZXR1cCI6IFsKICAgICAgICAi16HXpNen
IDMuOTAgViDXotecIEJBVCsvQkFULSwg15PXldeg15LXnCAzINeeJy4g15PXkdeoIDEg154nINee
15TXntep15PXqCwg15DXldeq15Ug157Xqdek15gg15HXm9ecINem16LXky4iLAogICAgICAgICLX
lNeQ15bXnyDXnNeb15wg16bXoteTINeRLfCfjqcg15XXqtefINem15nXldefIDEtNS4iCiAgICAg
IF0sCiAgICAgICJwYXJhbXMiOiB7ICJsaW5rIjogImVzcG5vdyIsICJzcmMiOiAibWljIiwgInJh
dGUiOiAxNjAwMCwgImZyYW1lX21zIjogMjAsICJ0eHB3ciI6IDE0LCAiZ2FpbiI6IDEyIH0sCiAg
ICAgICJzd2VlcCI6IHsgImtleSI6ICJjb2RlYyIsICJ2YWx1ZXMiOiBbInBjbTE2IiwgInBjbTgi
LCAidWxhdyIsICJhZHBjbSJdIH0sCiAgICAgICJzdGVwX3MiOiAxMiwKICAgICAgInNpZ25hbCI6
ICJzcGVlY2giLAogICAgICAibWV0cmljcyI6IFsibGV2ZWxfZGJmcyIsICJmbG9vcl9kYmZzIiwg
ImticHMiLCAibG9zc19wY3QiXSwKICAgICAgIm1hbnVhbCI6IFsicmF0aW5nIiwgIm5vdGVzIl0K
ICAgIH0sCiAgICB7CiAgICAgICJpZCI6ICJjMDUtcmF0ZS1wY20xNiIsCiAgICAgICJzdGFnZSI6
IDMsCiAgICAgICJ0aXRsZSI6ICLXp9em15Eg15PXkteZ157XlCDXotedIHBjbTE2OiDXqNeV15fX
kSDXpNehINee15XXnCDXoteV157XoSIsCiAgICAgICJ3aHkiOiAi15vXnteUINeo15XXl9eRINek
16Eg157XqNeV15XXmdeX15nXnSDXkdeb15wg16fXpteRLCDXldeb157XlCDXlteUINei15XXnNeU
INeR16fXpteRINeg16rXldeg15nXnSDXldeR15DXldeR15PXny4gNDQxMDAgcGNtMTYgPSA3MDYg
a2Jwcy4iLAogICAgICAic2V0dXAiOiBbCiAgICAgICAgIteh16TXpyAzLjkwIFYg16LXnCBCQVQr
L0JBVC0sINeT15XXoNeS15wgMyDXnicsINen15Ug16jXkNeZ15nXlC4iLAogICAgICAgICLXqNee
16fXldecIDMwINehXCLXniDXnteU157Xmden16jXldek15XXnyDXnNeh15XXldeZ16QsINei15XX
ptee15Qg16fXkdeV16LXlC4iCiAgICAgIF0sCiAgICAgICJwYXJhbXMiOiB7ICJsaW5rIjogImVz
cG5vdyIsICJzcmMiOiAibWljIiwgImNvZGVjIjogInBjbTE2IiwgImZyYW1lX21zIjogMjAsICJ0
eHB3ciI6IDE0LCAiZ2FpbiI6IDEyIH0sCiAgICAgICJzd2VlcCI6IHsgImtleSI6ICJyYXRlIiwg
InZhbHVlcyI6IFs4MDAwLCAxNjAwMCwgMjIwNTAsIDMyMDAwLCA0NDEwMF0gfSwKICAgICAgInN0
ZXBfcyI6IDEwLAogICAgICAic2lnbmFsIjogInN3ZWVwIiwKICAgICAgIm1ldHJpY3MiOiBbImZy
IiwgImticHMiLCAibG9zc19wY3QiLCAiZHJvcG91dHMiLCAiaml0dGVyX21zIl0sCiAgICAgICJt
YW51YWwiOiBbIm1BX2F2ZyIsICJyYXRpbmciLCAibm90ZXMiXQogICAgfSwKICAgIHsKICAgICAg
ImlkIjogImMwNi1mcmFtZS1tcyIsCiAgICAgICJzdGFnZSI6IDMsCiAgICAgICJ0aXRsZSI6ICLX
kteV15PXnCDXnteh15LXqNeqOiDXkNeV15HXk9efLCDXqNeZ16bXldeTINeV15TXqdeU15nXlCIs
CiAgICAgICJ3aHkiOiAi157XodeS16jXqiDXp9em16jXlCA9INeU16nXlNeZ15Qg16fXmNeg15Qg
15DXkdecINeZ15XXqteoINeX15HXmdec15XXqiDXldeq16fXldeo15QuINee16HXkteo16og15DX
qNeV15vXlCA9INeb15wg15DXldeR15PXnyDXnteV15fXpyDXmdeV16rXqCDXkNeV15PXmdeVLiIs
CiAgICAgICJzZXR1cCI6IFsKICAgICAgICAi16HXpNenIDMuOTAgViDXotecIEJBVCsvQkFULSwg
15PXldeg15LXnCA1INeeJywg16fXlSDXqNeQ15nXmdeULiIsCiAgICAgICAgIteo157Xp9eV15wg
15TXnteX16nXkSAzMCDXoVwi154g157XlNee15nXp9eo15XXpNeV158sINeQ15XXqiDXp9ec15nX
p9eZ150gKDEg15zXqdeg15nXmdeUKSDXnNee15PXmdeT16og15TXqdeU15nXlC4iLAogICAgICAg
ICLXlNee15fXqdeRINee16nXnteZ16Ig15XXnten15zXmdeYINeR16LXptee15U6INeQ15wg16rX
lteZ15Yg16nXldedINeT15HXqCDXkdeW157XnyDXlNeo15nXpteULiIKICAgICAgXSwKICAgICAg
InBhcmFtcyI6IHsgImxpbmsiOiAiZXNwbm93IiwgInNyYyI6ICJtaWMiLCAicmF0ZSI6IDE2MDAw
LCAiY29kZWMiOiAiYWRwY20iLCAidHhwd3IiOiAxNCwgImdhaW4iOiAxMiB9LAogICAgICAic3dl
ZXAiOiB7ICJrZXkiOiAiZnJhbWVfbXMiLCAidmFsdWVzIjogWzEwLCAyMCwgNDAsIDYwXSB9LAog
ICAgICAic3RlcF9zIjogMTUsCiAgICAgICJzaWduYWwiOiAiY2xpY2tzIiwKICAgICAgIm1ldHJp
Y3MiOiBbImxhdGVuY3lfbXMiLCAibG9zc19wY3QiLCAiZHJvcG91dHMiLCAiZHJvcG91dF9tYXhf
bXMiLCAiaml0dGVyX21zIiwgImticHMiXSwKICAgICAgIm1hbnVhbCI6IFsibUFfYXZnIiwgIm5v
dGVzIl0KICAgIH0sCiAgICB7CiAgICAgICJpZCI6ICJjMDctY3B1LW1oei1zdHJlYW0iLAogICAg
ICAic3RhZ2UiOiAzLAogICAgICAidGl0bGUiOiAi16rXk9eoIENQVSDXkdeW157XnyDXqdeZ15PX
ldeoIiwKICAgICAgIndoeSI6ICLXlNeQ150gODAgTUh6INee16HXpNeZ16cg15zXp9eZ15PXldeT
INeV15zXqNeT15nXlSDXkdec15kg15DXldeR15PXnywg15XXm9ee15Qg15bXlCDXl9eV16HXmiDX
kdeW16jXnSDXkdep15nXk9eV16gg15DXnteZ16rXmS4iLAogICAgICAic2V0dXAiOiBbCiAgICAg
ICAgIteh16TXpyAzLjkwIFYg16LXnCBCQVQrL0JBVC0sINee15Mg15bXqNedINeR15jXldeoINeR
LUJBVCssIFVTQiDXnteg15XXqtenLiIsCiAgICAgICAgIteT15XXoNeS15wgMyDXnicsINen15Ug
16jXkNeZ15nXlC4gQURQQ00g15TXldeQINeU16fXldeT16cg15TXm9eR15Mg15HXmdeV16rXqCDX
nNee16LXkdeTLCDXnNeb158g16DXkdeX16gg15vXkNefLiIKICAgICAgXSwKICAgICAgInBhcmFt
cyI6IHsgImxpbmsiOiAiZXNwbm93IiwgInNyYyI6ICJ0b25lIiwgInJhdGUiOiAxNjAwMCwgImNv
ZGVjIjogImFkcGNtIiwgImZyYW1lX21zIjogMjAsICJ0eHB3ciI6IDE0IH0sCiAgICAgICJzd2Vl
cCI6IHsgImtleSI6ICJjcHUiLCAidmFsdWVzIjogWzgwLCAxNjAsIDI0MF0gfSwKICAgICAgInN0
ZXBfcyI6IDE1LAogICAgICAic2lnbmFsIjogIm5vbmUiLAogICAgICAibWV0cmljcyI6IFsibG9z
c19wY3QiLCAiZHJvcG91dHMiLCAiaml0dGVyX21zIiwgInNucl9kYiIsICJ0ZW1wX2MiLCAiaGVh
cCJdLAogICAgICAibWFudWFsIjogWyJtQV9hdmciLCAibUFfcGVhayIsICJub3RlcyJdCiAgICB9
LAogICAgewogICAgICAiaWQiOiAicjAxLWxpbmstY29tcGFyZSIsCiAgICAgICJzdGFnZSI6IDQs
CiAgICAgICJ0aXRsZSI6ICLXlNep15XXldeQ16og16fXmdep15XXqDogRVNQLU5PVyAvIFVEUCAv
IFRDUCAvIEJMRSIsCiAgICAgICJ3aHkiOiAi15DXldeq15Ug15DXldeT15nXlSAoQURQQ00gMTZr
LCA2NCBrYnBzKSDXotecINeb15wg15DXqNeR16LXqiDXlNen15nXqdeV16jXmdedOiDXkNeV15HX
k9efLCDXqNeZ16bXldeTLCDXlNep15TXmdeUINeV15bXqNedINeW15Qg15zXpteTINeW15QuIiwK
ICAgICAgInNldHVwIjogWwogICAgICAgICLXodek16cgMy45MCBWINei15wgQkFUKy9CQVQtLCDX
nteTINeW16jXnSDXkdeY15XXqCDXkS1CQVQrLCBVU0Ig16nXnCDXlNee16nXk9eoINee16DXldeq
16cuIiwKICAgICAgICAi15PXldeg15LXnCAzINeeJywg16fXlSDXqNeQ15nXmdeULCDXkteV15HX
lCB+MSDXnicuINeQ15XXqteVINee16fXldedINec15vXnCDXlNem16LXk9eZ150uIiwKICAgICAg
ICAi157XoteR16gg16fXmdep15XXqCDXnNeV16fXlyDXoteTINeb157XlCDXqdeg15nXldeqOiDX
lC1zZXR0bGUg16nXnCAyINepJyDXnNek16DXmSDXlNeU16fXnNeY15Qg15DXnteV16gg15zXlNeh
16TXmdenLCDXldeQ150g15zXkCwg15TXptei15Mg15nXqNeQ15QgZHJvcG91dHMg15HXlNeq15fX
nNeULiIKICAgICAgXSwKICAgICAgInBhcmFtcyI6IHsgInNyYyI6ICJ0b25lIiwgInJhdGUiOiAx
NjAwMCwgImNvZGVjIjogImFkcGNtIiwgImZyYW1lX21zIjogMjAsICJ0eHB3ciI6IDE0LCAiY2gi
OiA2LCAiYmxlX3BoeSI6ICIybSIsICJ3aWZpX3BzIjogIm5vbmUiIH0sCiAgICAgICJzd2VlcCI6
IHsgImtleSI6ICJsaW5rIiwgInZhbHVlcyI6IFsiZXNwbm93IiwgInVkcCIsICJ0Y3AiLCAiYmxl
Il0gfSwKICAgICAgInN0ZXBfcyI6IDIwLAogICAgICAic2lnbmFsIjogIm5vbmUiLAogICAgICAi
bWV0cmljcyI6IFsibG9zc19wY3QiLCAiZHJvcG91dHMiLCAiZHJvcG91dF9tYXhfbXMiLCAiaml0
dGVyX21zIiwgImticHMiLCAicnR0X21zIiwgInJzc2lfYXZnIl0sCiAgICAgICJtYW51YWwiOiBb
Im1BX2F2ZyIsICJtQV9wZWFrIiwgIm5vdGVzIl0KICAgIH0sCiAgICB7CiAgICAgICJpZCI6ICJy
MDItbGluay1wY20xNi1sb2FkIiwKICAgICAgInN0YWdlIjogNCwKICAgICAgInRpdGxlIjogIten
15nXqdeV16jXmdedINeq15fXqiDXoteV157XoTogcGNtMTYgMTZrICgyNTYga2JwcykiLAogICAg
ICAid2h5IjogItek15kgNCDXoNeq15XXoNeZ150g154tcjAxLiDXnteo15DXlCDXkNeZ15bXlCDX
p9eZ16nXldeoINeg16nXkdeoINeo15DXqdeV158g15vXqdee15LXk9eZ15zXmdedINeQ16og16fX
pteRINeU16DXqteV16DXmdedLiIsCiAgICAgICJzZXR1cCI6IFsKICAgICAgICAi15vXnteVIHIw
MTog16HXpNenIDMuOTAgViwg157XkyDXlteo150g15EtQkFUKywg15PXldeg15LXnCAzINeeJyDX
p9eVINeo15DXmdeZ15QuIgogICAgICBdLAogICAgICAicGFyYW1zIjogeyAic3JjIjogInRvbmUi
LCAicmF0ZSI6IDE2MDAwLCAiY29kZWMiOiAicGNtMTYiLCAiZnJhbWVfbXMiOiAyMCwgInR4cHdy
IjogMTQsICJjaCI6IDYsICJibGVfcGh5IjogIjJtIiwgIndpZmlfcHMiOiAibm9uZSIgfSwKICAg
ICAgInN3ZWVwIjogeyAia2V5IjogImxpbmsiLCAidmFsdWVzIjogWyJlc3Bub3ciLCAidWRwIiwg
InRjcCIsICJibGUiXSB9LAogICAgICAic3RlcF9zIjogMjAsCiAgICAgICJzaWduYWwiOiAibm9u
ZSIsCiAgICAgICJtZXRyaWNzIjogWyJsb3NzX3BjdCIsICJkcm9wb3V0cyIsICJkcm9wb3V0X21h
eF9tcyIsICJqaXR0ZXJfbXMiLCAia2JwcyIsICJydHRfbXMiXSwKICAgICAgIm1hbnVhbCI6IFsi
bUFfYXZnIiwgIm5vdGVzIl0KICAgIH0sCiAgICB7CiAgICAgICJpZCI6ICJyMDMtYmxlLXBoeSIs
CiAgICAgICJzdGFnZSI6IDQsCiAgICAgICJ0aXRsZSI6ICJCTEU6IFBIWSAxTSDXnteV15wgMk0i
LAogICAgICAid2h5IjogIjJNINep15XXnNeXINee15TXqCDXmdeV16rXqCAo16TXl9eV16og15bX
ntefINeQ15XXldeZ16gsINek15fXldeqINeW16jXnSkg15DXkdecINeo15LXmdepINeZ15XXqteo
INec157XqNeX16cuIDFNINeX16HXmdefINeZ15XXqteoLiIsCiAgICAgICJzZXR1cCI6IFsKICAg
ICAgICAi16HXpNenIDMuOTAgViDXotecIEJBVCsvQkFULSwg157XkyDXlteo150g15EtQkFUKy4g
15PXldeg15LXnCA1INeeJywg16fXlSDXqNeQ15nXmdeULiIsCiAgICAgICAgIteX15bXldeoINei
15wg15TXkdeT15nXp9eUINeS150g15EtMTAg154nICjXqdeg15Qg157XqNeX16cg15XXlNeo16Ug
16nXldeRLCDXqNep15XXnSBkaXN0YW5jZV9tKS4iCiAgICAgIF0sCiAgICAgICJwYXJhbXMiOiB7
ICJsaW5rIjogImJsZSIsICJzcmMiOiAidG9uZSIsICJyYXRlIjogMTYwMDAsICJjb2RlYyI6ICJh
ZHBjbSIsICJmcmFtZV9tcyI6IDIwLCAidHhwd3IiOiAxNCB9LAogICAgICAic3dlZXAiOiB7ICJr
ZXkiOiAiYmxlX3BoeSIsICJ2YWx1ZXMiOiBbIjFtIiwgIjJtIl0gfSwKICAgICAgInN0ZXBfcyI6
IDIwLAogICAgICAic2lnbmFsIjogIm5vbmUiLAogICAgICAibWV0cmljcyI6IFsibG9zc19wY3Qi
LCAiZHJvcG91dHMiLCAiaml0dGVyX21zIiwgImticHMiLCAicnNzaV9hdmciLCAicnNzaV9taW4i
XSwKICAgICAgIm1hbnVhbCI6IFsibUFfYXZnIiwgImRpc3RhbmNlX20iLCAibm90ZXMiXQogICAg
fSwKICAgIHsKICAgICAgImlkIjogInIwNC13aWZpLXBvd2Vyc2F2ZSIsCiAgICAgICJzdGFnZSI6
IDQsCiAgICAgICJ0aXRsZSI6ICJXaUZpIHBvd2VyLXNhdmU6IG5vbmUgLyBtaW4gLyBtYXgiLAog
ICAgICAid2h5IjogIlBvd2VyLXNhdmUg15fXldeh15og15bXqNedINeQ15HXnCDXntei15vXkSDX
l9eR15nXnNeV16og16LXkyDXlC1iZWFjb24g15TXkdeQLiDXkdeV15PXpyDXm9ee15Qg15fXldeh
15vXmdedINeV157XlCDXlteUINei15XXqdeUINec16jXmdem15XXkyDXldec15DXldeR15PXnyDX
kdep15nXk9eV16gg16jXpteZ16MuIiwKICAgICAgInNldHVwIjogWwogICAgICAgICLXodek16cg
My45MCBWINei15wgQkFUKy9CQVQtLCDXnteTINeW16jXnSDXkdeY15XXqCDXkS1CQVQrICjXntee
15XXpteiIDEwINepJyDXnNek15fXldeqLCDXlNeW16jXnSDXp9eV16TXpteg15kpLiIsCiAgICAg
ICAgIteT15XXoNeS15wgMyDXnicsINen15Ug16jXkNeZ15nXlC4gVURQINeb15kgVENQINee16HX
qteZ16gg15DXldeR15PXnyDXkdep15zXmdeX15XXqiDXl9eV15bXqNeV16ouIgogICAgICBdLAog
ICAgICAicGFyYW1zIjogeyAibGluayI6ICJ1ZHAiLCAic3JjIjogInRvbmUiLCAicmF0ZSI6IDE2
MDAwLCAiY29kZWMiOiAiYWRwY20iLCAiZnJhbWVfbXMiOiAyMCwgInR4cHdyIjogMTQsICJjaCI6
IDYgfSwKICAgICAgInN3ZWVwIjogeyAia2V5IjogIndpZmlfcHMiLCAidmFsdWVzIjogWyJub25l
IiwgIm1pbiIsICJtYXgiXSB9LAogICAgICAic3RlcF9zIjogMjAsCiAgICAgICJzaWduYWwiOiAi
bm9uZSIsCiAgICAgICJtZXRyaWNzIjogWyJsb3NzX3BjdCIsICJqaXR0ZXJfbXMiLCAiZHJvcG91
dHMiLCAiZHJvcG91dF9tYXhfbXMiLCAicnR0X21zIiwgImticHMiXSwKICAgICAgIm1hbnVhbCI6
IFsibUFfYXZnIiwgIm1BX3BlYWsiLCAibm90ZXMiXQogICAgfSwKICAgIHsKICAgICAgImlkIjog
InIwNS1jaGFubmVsIiwKICAgICAgInN0YWdlIjogNCwKICAgICAgInRpdGxlIjogItei16jXldel
OiAxIC8gNiAvIDExIiwKICAgICAgIndoeSI6ICLXqNep16rXldeqIFdpRmkg16nXnCDXqdeb16DX
mdedINeZ15XXqdeR15XXqiDXkdei16jXldem15nXnSDXnteh15XXmdee15nXnS4g15TXlNeR15PX
nCDXkdeZ158g16LXqNeV16bXmdedINeR16HXkdeZ15HXlCDXlNeW15Ug157XqNeQ15Qg15vXnteU
INeU16LXldee16Eg16TXldeS16IuIiwKICAgICAgInNldHVwIjogWwogICAgICAgICLXnNek16DX
mSDXlNeo15nXpteUOiDXodeo15XXpyDXqNep16rXldeqINeR15jXnNek15XXnyAo15DXpNec15nX
p9em15nXmdeqIFdpRmkgYW5hbHl6ZXIpINeV16jXqdeV150g15HXlNei16jXldeqINeb157XlCDX
qNep16rXldeqINeZ16kg15HXm9ecINei16jXldelLiIsCiAgICAgICAgIteh16TXpyAzLjkwIFYg
16LXnCBCQVQrL0JBVC0sINeT15XXoNeS15wgNSDXnicsINen15Ug16jXkNeZ15nXlC4iCiAgICAg
IF0sCiAgICAgICJwYXJhbXMiOiB7ICJsaW5rIjogImVzcG5vdyIsICJzcmMiOiAidG9uZSIsICJy
YXRlIjogMTYwMDAsICJjb2RlYyI6ICJhZHBjbSIsICJmcmFtZV9tcyI6IDIwLCAidHhwd3IiOiAx
NCB9LAogICAgICAic3dlZXAiOiB7ICJrZXkiOiAiY2giLCAidmFsdWVzIjogWzEsIDYsIDExXSB9
LAogICAgICAic3RlcF9zIjogMjAsCiAgICAgICJzaWduYWwiOiAibm9uZSIsCiAgICAgICJtZXRy
aWNzIjogWyJsb3NzX3BjdCIsICJkcm9wb3V0cyIsICJqaXR0ZXJfbXMiLCAicnNzaV9hdmciLCAi
cnR0X21zIl0sCiAgICAgICJtYW51YWwiOiBbIm5vdGVzIl0KICAgIH0sCiAgICB7CiAgICAgICJp
ZCI6ICJyMDYtY29uZ2VzdGlvbiIsCiAgICAgICJzdGFnZSI6IDQsCiAgICAgICJ0aXRsZSI6ICLX
oteV157XoSDXkdei16jXldelOiDXqden15gg157XldecINeU15bXqNee16og15XXmdeT15DXlSIs
CiAgICAgICJ3aHkiOiAi157XlCDXp9eV16jXlCDXnNeQ15XXk9eZ15Ug15vXqdee15vXqdeZ16gg
15DXl9eoINeR15DXldeq15Ug16LXqNeV16Ug157Xotee15nXoSDXkNeqINeU15DXldeV15nXqCAo
157XpteRINeQ157Xmdeq15kg15HXkdeZ16ov157Xqdeo15MpLiIsCiAgICAgICJzZXR1cCI6IFsK
ICAgICAgICAiRVNQLU5PVyDXkdei16jXldelIDYuINeT15XXoNeS15wgNSDXnicsINen15Ug16jX
kNeZ15nXlCwg16HXpNenIDMuOTAgViDXotecIEJBVC4iLAogICAgICAgICLXptei15MgJ9ep16fX
mCc6INeR15zXmSDXoteV157XoSDXnteb15XXldefLiDXptei15MgJ9ei15XXntehJzog15jXnNek
15XXnyDXnteX15XXkdeoINec16jXkNeV15jXqCDXkdei16jXldelIDYgKNeQ15UgaG90c3BvdCDX
kdei16jXldelIDYpINee15bXqNeZ150g15XXmdeT15DXlSA0SywgMSDXnicg157XlNeT15XXoNeS
15wuIiwKICAgICAgICAi15DXnSDXlNeo15DXldeY16gg15zXkCDXkdei16jXldelIDYsINep16DX
lCDXkNeqIGNoINeR15HXk9eZ16fXlCDXnNei16jXldelINep15zXlSDXnteU157XodeaICfXl9eZ
JyDXldeU16jXpSDXqdeV15EuIgogICAgICBdLAogICAgICAicGFyYW1zIjogeyAibGluayI6ICJl
c3Bub3ciLCAic3JjIjogInRvbmUiLCAicmF0ZSI6IDE2MDAwLCAiY29kZWMiOiAiYWRwY20iLCAi
ZnJhbWVfbXMiOiAyMCwgInR4cHdyIjogMTQsICJjaCI6IDYgfSwKICAgICAgInN3ZWVwIjogbnVs
bCwKICAgICAgIm1hbnVhbF9zd2VlcCI6IHsgImZpZWxkIjogIm5vdGVzIiwgInZhbHVlcyI6IFsi
16nXp9eYIiwgItei15XXntehINeV15nXk9eQ15UiXSB9LAogICAgICAic3RlcF9zIjogMzAsCiAg
ICAgICJzaWduYWwiOiAibm9uZSIsCiAgICAgICJtZXRyaWNzIjogWyJsb3NzX3BjdCIsICJkcm9w
b3V0cyIsICJkcm9wb3V0X21heF9tcyIsICJqaXR0ZXJfbXMiLCAicnR0X21zIl0sCiAgICAgICJt
YW51YWwiOiBbIm5vdGVzIl0KICAgIH0sCiAgICB7CiAgICAgICJpZCI6ICJyMDctbGF0ZW5jeS1j
bGlja3MiLAogICAgICAic3RhZ2UiOiA0LAogICAgICAidGl0bGUiOiAi15TXqdeU15nXlCDXnten
16bXlCDXnNen16bXlCAo16fXnNeZ16fXmdedKSIsCiAgICAgICJ3aHkiOiAi15TXnteX16nXkSDX
ntep157XmdeiINen15zXmdenINeV157XldeT15Mg157XqteZINeU15XXkCDXl9eV15bXqCDXk9eo
15og157Xmden16jXldek15XXn+KGkteo15PXmdeV4oaS15PXldeg15LXnC4g15bXlCDXlNeW157X
nyDXqdeU157Xqdeq157XqSDXmdeo15LXmdepLiIsCiAgICAgICJzZXR1cCI6IFsKICAgICAgICAi
16jXnten15XXnCDXlNee15fXqdeRIDIwINehXCLXniDXnteU157Xmden16jXldek15XXnywg16LX
ldem157XlCDXm9eaINep15TXp9ec15nXpyDXkdeo15XXqCAocGVhayDXntei15wgLTIwIGRCRlMp
LiIsCiAgICAgICAgIteh16TXpyAzLjkwIFYg16LXnCBCQVQrL0JBVC0sINeT15XXoNeS15wgMyDX
nicsINen15Ug16jXkNeZ15nXlC4iLAogICAgICAgICLXlNeU16nXlNeZ15Qg15vXldec15zXqiDX
ktedINeQ16og15TXkdeQ16TXqCDXqdecINeb16jXmNeZ16Eg15TXp9eV15wg15HXnteX16nXkTog
15DXldeq15Ug157Xl9ep15Eg15zXm9ecINeU15TXqdeV15XXkNeV16ouINec15HXodeZ16Eg15HX
nNeZINeo15PXmdeVINeU16jXpSDXpNei150g15DXl9eqINei150gbGluayB1c2Ig157XlNee16HX
miAn15fXmScg15XXqdee15XXqCDXpteZ15zXldedINee16bXkS4iCiAgICAgIF0sCiAgICAgICJw
YXJhbXMiOiB7ICJzcmMiOiAibWljIiwgInJhdGUiOiAxNjAwMCwgImNvZGVjIjogImFkcGNtIiwg
ImZyYW1lX21zIjogMjAsICJ0eHB3ciI6IDE0LCAiZ2FpbiI6IDEyLCAiYmxlX3BoeSI6ICIybSIs
ICJ3aWZpX3BzIjogIm5vbmUiIH0sCiAgICAgICJzd2VlcCI6IHsgImtleSI6ICJsaW5rIiwgInZh
bHVlcyI6IFsiZXNwbm93IiwgInVkcCIsICJ0Y3AiLCAiYmxlIl0gfSwKICAgICAgInN0ZXBfcyI6
IDE1LAogICAgICAic2lnbmFsIjogImNsaWNrcyIsCiAgICAgICJtZXRyaWNzIjogWyJsYXRlbmN5
X21zIiwgInJ0dF9tcyIsICJqaXR0ZXJfbXMiLCAibG9zc19wY3QiXSwKICAgICAgIm1hbnVhbCI6
IFsibm90ZXMiXQogICAgfSwKICAgIHsKICAgICAgImlkIjogInIwOC1yZWNvbm5lY3QiLAogICAg
ICAic3RhZ2UiOiA0LAogICAgICAidGl0bGUiOiAi15bXntefINeX15nXkdeV16gg157Xl9eT16ki
LAogICAgICAid2h5IjogIteb157XlCDXltee158g15TXkNeV15PXmdeVINeg16LXnNedINeb16nX
lNee16nXk9eoINeg15vXkdeUINeV16DXk9ec16cgKNeh15XXnNec15Qg16jXldek16TXqiwg15DX
mdek15XXoSkuINeU16TXoden15Qg15TXkNeo15XXm9eUINeR16bXoteTID0g15bXntefINeU15fX
mdeR15XXqCDXnteX15PXqS4iLAogICAgICAic2V0dXAiOiBbCiAgICAgICAgIteh16TXpyAzLjkw
IFYg16LXnCBCQVQrL0JBVC0sINeT15XXoNeS15wgMyDXnicuIiwKICAgICAgICAiNSDXqScg15DX
l9eo15kg16rXl9eZ15zXqiDXlNeU16fXnNeY15Q6INeb15HXlCDXkNeqINeZ16bXmdeQ16og15TX
odek16cg15zXqdeg15nXmdeUINeQ15fXqiDXldeU15PXnNenLiDXkNecINeq15LXoiDXkdeT15XX
oNeS15wuIiwKICAgICAgICAiZHJvcG91dF9tYXhfbXMgPSDXntep15og15TXlNek16HXp9eULiDX
qNep15XXnSDXkdeU16LXqNeV16og15DXnSDXlNeZ15Qg16bXldeo15og15HXmdeV16rXqCDXnteg
15nXodeZ15XXnyDXkNeX15MuIgogICAgICBdLAogICAgICAicGFyYW1zIjogeyAic3JjIjogInRv
bmUiLCAicmF0ZSI6IDE2MDAwLCAiY29kZWMiOiAiYWRwY20iLCAiZnJhbWVfbXMiOiAyMCwgInR4
cHdyIjogMTQsICJibGVfcGh5IjogIjJtIiwgIndpZmlfcHMiOiAibm9uZSIgfSwKICAgICAgInN3
ZWVwIjogeyAia2V5IjogImxpbmsiLCAidmFsdWVzIjogWyJlc3Bub3ciLCAidWRwIiwgInRjcCIs
ICJibGUiXSB9LAogICAgICAic3RlcF9zIjogMzAsCiAgICAgICJzaWduYWwiOiAibm9uZSIsCiAg
ICAgICJtZXRyaWNzIjogWyJkcm9wb3V0X21heF9tcyIsICJkcm9wb3V0cyIsICJsb3NzX3BjdCJd
LAogICAgICAibWFudWFsIjogWyJub3RlcyJdCiAgICB9LAogICAgewogICAgICAiaWQiOiAicjA5
LXR4cHdyLWN1cnJlbnQiLAogICAgICAic3RhZ2UiOiA0LAogICAgICAidGl0bGUiOiAi15TXodek
16cg16nXmdeT15XXqCDXnteV15wg15bXqNedICgzINeeJykiLAogICAgICAid2h5IjogIteb157X
lCDXm9ecIGRCbSDXoteV15zXlCDXkdeW16jXnSwg15XXnteQ15nXlteUINeU16HXpNenINeQ15nX
nyDXmdeV16rXqCDXqNeV15XXlyDXkS1SU1NJINeV15HXkNeV15HXk9efINeR157XqNeX16cg16fX
pteoLiIsCiAgICAgICJzZXR1cCI6IFsKICAgICAgICAi16HXpNenIDMuOTAgViDXotecIEJBVCsv
QkFULSwg157XkyDXlteo150g15HXmNeV16gg15EtQkFUKyAo157XnteV16bXoiArIFBlYWspLCBV
U0Ig157XoNeV16rXpy4iLAogICAgICAgICLXk9eV16DXktecIDMg154nLCDXp9eVINeo15DXmdeZ
15QsINeQ16DXmNeg15Qg15fXmdem15XXoNeZ16og157Xl9eV15HXqNeqLiIKICAgICAgXSwKICAg
ICAgInBhcmFtcyI6IHsgImxpbmsiOiAiZXNwbm93IiwgInNyYyI6ICJ0b25lIiwgInJhdGUiOiAx
NjAwMCwgImNvZGVjIjogImFkcGNtIiwgImZyYW1lX21zIjogMjAsICJjaCI6IDYgfSwKICAgICAg
InN3ZWVwIjogeyAia2V5IjogInR4cHdyIiwgInZhbHVlcyI6IFsyLCA1LCA4LCAxMSwgMTQsIDE3
LCAyMF0gfSwKICAgICAgInN0ZXBfcyI6IDE1LAogICAgICAic2lnbmFsIjogIm5vbmUiLAogICAg
ICAibWV0cmljcyI6IFsicnNzaV9hdmciLCAicnNzaV9taW4iLCAibG9zc19wY3QiLCAiaml0dGVy
X21zIl0sCiAgICAgICJtYW51YWwiOiBbIm1BX2F2ZyIsICJtQV9wZWFrIiwgIm5vdGVzIl0KICAg
IH0sCiAgICB7CiAgICAgICJpZCI6ICJhMDEtcmFuZ2UtZXNwbm93IiwKICAgICAgInN0YWdlIjog
NSwKICAgICAgInRpdGxlIjogIteY15XXldeXINen15Ug16jXkNeZ15nXlDogRVNQLU5PVyIsCiAg
ICAgICJ3aHkiOiAi15TXnteY16jXlCDXqdecINeU157Xldem16g6IDEwLTE1INeeJy4g157XldeT
15MgUlNTSSDXldeQ15XXkdeT158g15HXm9ecINee16jXl9enINei15MgMjAg154nLiIsCiAgICAg
ICJzZXR1cCI6IFsKICAgICAgICAi157XodeT16jXldefINeQ15Ug15fXldelLCDXp9eVINeo15DX
mdeZ15QuINee16nXk9eoINei15wg16HXldec15zXlCDXkNeVINeh16TXpyDXoNeZ15nXkyAzLjkw
IFYg16LXnCBCQVQrL0JBVC0uIiwKICAgICAgICAi15PXldeg15LXnCDXldee16nXk9eoINeR15LX
ldeR15QgMSDXnicgKNeX16bXldeR15Qv15vXmdeh15ApLCDXkNeg15jXoNeV16og15HXkNeV16rX
lCDXkNeV16jXmdeZ16DXmNem15nXlCAo16nXqteZ15TXnyDXkNeg15vXmdeV16opLiIsCiAgICAg
ICAgItee15PXldeTINee16jXl9enINeR16HXqNeYINee15PXmdeT15QuINeR15vXnCDXptei15M6
INeU16LXkdeoINeQ16og15TXntep15PXqCwg15TXnteq158gNSDXqScsINeV15DXliDXlNeo16Ug
KNeQ15Ug15TXqNelINep15XXkSDXnNeb15wg157XqNeX16cpLiIsCiAgICAgICAgIteU15DXltef
INec15vXnCDXptei15Mg15XXqtefINem15nXldefLiIKICAgICAgXSwKICAgICAgInBhcmFtcyI6
IHsgImxpbmsiOiAiZXNwbm93IiwgInNyYyI6ICJtaWMiLCAicmF0ZSI6IDE2MDAwLCAiY29kZWMi
OiAiYWRwY20iLCAiZnJhbWVfbXMiOiAyMCwgInR4cHdyIjogMjAsICJjaCI6IDYsICJnYWluIjog
MTIgfSwKICAgICAgInN3ZWVwIjogbnVsbCwKICAgICAgIm1hbnVhbF9zd2VlcCI6IHsgImZpZWxk
IjogImRpc3RhbmNlX20iLCAidmFsdWVzIjogWzEsIDUsIDEwLCAxNSwgMjBdIH0sCiAgICAgICJz
dGVwX3MiOiAyMCwKICAgICAgInNpZ25hbCI6ICJzcGVlY2giLAogICAgICAibWV0cmljcyI6IFsi
cnNzaV9hdmciLCAicnNzaV9taW4iLCAibG9zc19wY3QiLCAiZHJvcG91dHMiLCAiZHJvcG91dF9t
YXhfbXMiLCAiaml0dGVyX21zIl0sCiAgICAgICJtYW51YWwiOiBbImRpc3RhbmNlX20iLCAicmF0
aW5nIiwgIm5vdGVzIl0KICAgIH0sCiAgICB7CiAgICAgICJpZCI6ICJhMDItcmFuZ2UtdWRwIiwK
ICAgICAgInN0YWdlIjogNSwKICAgICAgInRpdGxlIjogIteY15XXldeXINen15Ug16jXkNeZ15nX
lDogV2lGaSBVRFAiLAogICAgICAid2h5IjogIteQ15XXqteVINee16HXnNeV15wg15vXnteVIGEw
MSDXotedIFdpRmkgVURQLCDXnNeU16nXldeV15DXlCDXmdep15nXqNeULiIsCiAgICAgICJzZXR1
cCI6IFsKICAgICAgICAi15HXk9eZ15XXpyDXkNeV16rXlSDXnteh15zXldecLCDXkteV15HXlCDX
ldeQ15XXqNeZ15nXoNeY16bXmdeUINeb157XlSBhMDEuIiwKICAgICAgICAi157XqdeT16gg16LX
nCDXodeV15zXnNeUL9eh16TXpyDXoNeZ15nXkyAzLjkwIFYg16LXnCBCQVQuIgogICAgICBdLAog
ICAgICAicGFyYW1zIjogeyAibGluayI6ICJ1ZHAiLCAic3JjIjogIm1pYyIsICJyYXRlIjogMTYw
MDAsICJjb2RlYyI6ICJhZHBjbSIsICJmcmFtZV9tcyI6IDIwLCAidHhwd3IiOiAyMCwgImNoIjog
NiwgIndpZmlfcHMiOiAibm9uZSIsICJnYWluIjogMTIgfSwKICAgICAgInN3ZWVwIjogbnVsbCwK
ICAgICAgIm1hbnVhbF9zd2VlcCI6IHsgImZpZWxkIjogImRpc3RhbmNlX20iLCAidmFsdWVzIjog
WzEsIDUsIDEwLCAxNSwgMjBdIH0sCiAgICAgICJzdGVwX3MiOiAyMCwKICAgICAgInNpZ25hbCI6
ICJzcGVlY2giLAogICAgICAibWV0cmljcyI6IFsicnNzaV9hdmciLCAicnNzaV9taW4iLCAibG9z
c19wY3QiLCAiZHJvcG91dHMiLCAiZHJvcG91dF9tYXhfbXMiLCAiaml0dGVyX21zIiwgInJ0dF9t
cyJdLAogICAgICAibWFudWFsIjogWyJkaXN0YW5jZV9tIiwgInJhdGluZyIsICJub3RlcyJdCiAg
ICB9LAogICAgewogICAgICAiaWQiOiAiYTAzLXJhbmdlLWJsZSIsCiAgICAgICJzdGFnZSI6IDUs
CiAgICAgICJ0aXRsZSI6ICLXmNeV15XXlyDXp9eVINeo15DXmdeZ15Q6IEJMRSAyTSIsCiAgICAg
ICJ3aHkiOiAiQkxFINeX15XXodeaINeW16jXnSwg15TXqdeQ15zXlCDXkNedINeU15XXkCDXnteX
15bXmdenIDEwLTE1INeeJyDXkS02NCBrYnBzLiIsCiAgICAgICJzZXR1cCI6IFsKICAgICAgICAi
15DXldeq15Ug157Xodec15XXnCDXm9ee15UgYTAxLiDXkNedINeU15DXldeR15PXnyDXoteV15zX
lCDXkS0xNSDXnicsINeU16jXpSDXqdeV15Eg16LXnSBibGVfcGh5IDFtINee15TXnteh15ogJ9eX
15knINeV16nXnteV16gg16bXmdec15XXnSDXntem15EuIgogICAgICBdLAogICAgICAicGFyYW1z
IjogeyAibGluayI6ICJibGUiLCAic3JjIjogIm1pYyIsICJyYXRlIjogMTYwMDAsICJjb2RlYyI6
ICJhZHBjbSIsICJmcmFtZV9tcyI6IDIwLCAidHhwd3IiOiAyMCwgImJsZV9waHkiOiAiMm0iLCAi
Z2FpbiI6IDEyIH0sCiAgICAgICJzd2VlcCI6IG51bGwsCiAgICAgICJtYW51YWxfc3dlZXAiOiB7
ICJmaWVsZCI6ICJkaXN0YW5jZV9tIiwgInZhbHVlcyI6IFsxLCA1LCAxMCwgMTUsIDIwXSB9LAog
ICAgICAic3RlcF9zIjogMjAsCiAgICAgICJzaWduYWwiOiAic3BlZWNoIiwKICAgICAgIm1ldHJp
Y3MiOiBbInJzc2lfYXZnIiwgInJzc2lfbWluIiwgImxvc3NfcGN0IiwgImRyb3BvdXRzIiwgImRy
b3BvdXRfbWF4X21zIiwgImppdHRlcl9tcyJdLAogICAgICAibWFudWFsIjogWyJkaXN0YW5jZV9t
IiwgInJhdGluZyIsICJub3RlcyJdCiAgICB9LAogICAgewogICAgICAiaWQiOiAiYTA0LXR4cHdy
LTEwbSIsCiAgICAgICJzdGFnZSI6IDUsCiAgICAgICJ0aXRsZSI6ICLXlNeh16TXpyDXqdeZ15PX
ldeoINeRLTEwINeeJyIsCiAgICAgICJ3aHkiOiAi15TXnteZ16DXmdee15XXnSDXqdee15fXlteZ
16cg15DXqiDXlNen15nXqdeV16gg15EtMTAg154nID0g15fXmdeh15vXldefINeR15bXqNedINeR
15zXmSDXnNeQ15HXkyDXkNeV15PXmdeVLiIsCiAgICAgICJzZXR1cCI6IFsKICAgICAgICAi157X
qdeT16ggMTAg154nINee15TXk9eV16DXktecLCDXp9eVINeo15DXmdeZ15QsINeS15XXkdeUIDEg
154nLiIsCiAgICAgICAgIteh16TXpyAzLjkwIFYg16LXnCBCQVQrL0JBVC0g16LXnSDXnteTINeW
16jXnSDXkdeY15XXqCAo15vXkdecINeQ16jXldeaINec16HXpNenLCDXkNeVINeh15XXnNec15Qg
KyDXnteTINeW16jXnSDXoNeZ15nXkykuIgogICAgICBdLAogICAgICAicGFyYW1zIjogeyAibGlu
ayI6ICJlc3Bub3ciLCAic3JjIjogInRvbmUiLCAicmF0ZSI6IDE2MDAwLCAiY29kZWMiOiAiYWRw
Y20iLCAiZnJhbWVfbXMiOiAyMCwgImNoIjogNiB9LAogICAgICAic3dlZXAiOiB7ICJrZXkiOiAi
dHhwd3IiLCAidmFsdWVzIjogWzIwLCAxNywgMTQsIDExLCA4LCA1LCAyXSB9LAogICAgICAic3Rl
cF9zIjogMjAsCiAgICAgICJzaWduYWwiOiAibm9uZSIsCiAgICAgICJtZXRyaWNzIjogWyJyc3Np
X2F2ZyIsICJyc3NpX21pbiIsICJsb3NzX3BjdCIsICJkcm9wb3V0cyIsICJqaXR0ZXJfbXMiXSwK
ICAgICAgIm1hbnVhbCI6IFsibUFfYXZnIiwgImRpc3RhbmNlX20iLCAibm90ZXMiXQogICAgfSwK
ICAgIHsKICAgICAgImlkIjogImEwNS1hbnRlbm5hLW9ub2ZmIiwKICAgICAgInN0YWdlIjogNSwK
ICAgICAgInRpdGxlIjogIteQ16DXmNeg15Qg15fXmdem15XXoNeZ16o6INee15fXldeR16jXqiDX
nteV15wg157XoNeV16rXp9eqICjXlNeh16TXpyDXoNee15XXmiwg16fXpteoKSIsCiAgICAgICJ3
aHkiOiAi15vXnteUIGRCINeU15DXoNeY16DXlCDXlNeX15nXpteV16DXmdeqINeg15XXqteg16ou
INeo16cg15HXlNeh16TXpyAyIGRCbSDXldec15bXntefINen16bXqDog16nXmdeT15XXqCDXl9eW
16cg15HXnNeZINeQ16DXmNeg15Qg157Xl9eW15nXqCDXlNeh16TXpyDXnNep15HXkS4iLAogICAg
ICAic2V0dXAiOiBbCiAgICAgICAgInR4cHdyIDIg15HXnNeR15MuINeQ15wg16rXotec15Qg15TX
odek16cg15vXqdeU15DXoNeY16DXlCDXnteg15XXqten16ouIiwKICAgICAgICAi15PXldeg15LX
nCAxINeeJywg16fXlSDXqNeQ15nXmdeULiDXodek16cgMy45MCBWINei15wgQkFULiIsCiAgICAg
ICAgItem16LXkyAxINei150g15DXoNeY16DXlC4g15zXpNeg15kg16bXoteTIDI6INeg16rXpyDX
kNeqINeU157XqdeT16gg157XlNee16rXlywg16DXqtenINeQ16og157Xl9eR16gg15QtVS5GTCDX
kdei15PXmdeg15XXqiAo157XqdeZ15vXlCDXmdep16jXlCDXnNee16LXnNeUKSwg15fXkdeoINee
16rXlyDXldeU16jXpS4iLAogICAgICAgICLXkNeX16jXmSDXlNeR15PXmden15Qg15TXl9eW16gg
15DXqiDXlNeQ16DXmNeg15Qg15zXpNeg15kg15vXnCDXkdeT15nXp9eUINeQ15fXqNeqLiIKICAg
ICAgXSwKICAgICAgInBhcmFtcyI6IHsgImxpbmsiOiAiZXNwbm93IiwgInNyYyI6ICJ0b25lIiwg
InJhdGUiOiAxNjAwMCwgImNvZGVjIjogImFkcGNtIiwgImZyYW1lX21zIjogMjAsICJ0eHB3ciI6
IDIsICJjaCI6IDYgfSwKICAgICAgInN3ZWVwIjogbnVsbCwKICAgICAgIm1hbnVhbF9zd2VlcCI6
IHsgImZpZWxkIjogIm5vdGVzIiwgInZhbHVlcyI6IFsi16LXnSDXkNeg15jXoNeUIiwgIteR15zX
mSDXkNeg15jXoNeUIl0gfSwKICAgICAgInN0ZXBfcyI6IDgsCiAgICAgICJzaWduYWwiOiAibm9u
ZSIsCiAgICAgICJtZXRyaWNzIjogWyJyc3NpX2F2ZyIsICJyc3NpX21pbiIsICJsb3NzX3BjdCJd
LAogICAgICAibWFudWFsIjogWyJkaXN0YW5jZV9tIiwgIm5vdGVzIl0KICAgIH0sCiAgICB7CiAg
ICAgICJpZCI6ICJhMDYtYW50ZW5uYS1vcmllbnRhdGlvbiIsCiAgICAgICJzdGFnZSI6IDUsCiAg
ICAgICJ0aXRsZSI6ICLXm9eZ15XXldefINeU15DXoNeY16DXlCDXqdecINeU157XqdeT16giLAog
ICAgICAid2h5IjogIteQ16DXmNeg15Qg16nXmNeV15fXlCDXp9eV16jXoNeqINec15Ag16nXldeV
15Qg15zXm9ecINeU15vXmdeV15XXoNeZ150uINee15XXpteQINeQ16og15TXm9eZ15XXldefINeU
15LXqNeV16IsINeb15kg15bXlCDXnteUINep15nXp9eo15Qg15HXqdeZ157XldepLiIsCiAgICAg
ICJzZXR1cCI6IFsKICAgICAgICAi157XqdeT16ggMTAg154nINee15TXk9eV16DXktecLCDXp9eV
INeo15DXmdeZ15QsINeS15XXkdeUIDEg154nLiDXlNeT15XXoNeS15wg15zXkCDXlteWLiIsCiAg
ICAgICAgIteh15XXkdeRINeo16cg15DXqiDXlNee16nXk9eoINec16TXmSDXlNem16LXkzogMMKw
ID0g16TXoNeZINeU15DXoNeY16DXlCDXnNeT15XXoNeS15wsIDkwwrAsIDE4MMKwLCDXqdeV15vX
kSDXkNeV16TXp9eZLiIsCiAgICAgICAgIteo16nXldedINeQ16og15TXm9eZ15XXldefINeR16LX
nteV15PXqiDXlNei16jXldeqLiIKICAgICAgXSwKICAgICAgInBhcmFtcyI6IHsgImxpbmsiOiAi
ZXNwbm93IiwgInNyYyI6ICJ0b25lIiwgInJhdGUiOiAxNjAwMCwgImNvZGVjIjogImFkcGNtIiwg
ImZyYW1lX21zIjogMjAsICJ0eHB3ciI6IDgsICJjaCI6IDYgfSwKICAgICAgInN3ZWVwIjogbnVs
bCwKICAgICAgIm1hbnVhbF9zd2VlcCI6IHsgImZpZWxkIjogIm5vdGVzIiwgInZhbHVlcyI6IFsi
MMKwIiwgIjkwwrAiLCAiMTgwwrAiLCAi16nXldeb15EiXSB9LAogICAgICAic3RlcF9zIjogMTUs
CiAgICAgICJzaWduYWwiOiAibm9uZSIsCiAgICAgICJtZXRyaWNzIjogWyJyc3NpX2F2ZyIsICJy
c3NpX21pbiIsICJsb3NzX3BjdCIsICJkcm9wb3V0cyJdLAogICAgICAibWFudWFsIjogWyJkaXN0
YW5jZV9tIiwgIm5vdGVzIl0KICAgIH0sCiAgICB7CiAgICAgICJpZCI6ICJhMDctYm9keS1ibG9j
a2luZyIsCiAgICAgICJzdGFnZSI6IDUsCiAgICAgICJ0aXRsZSI6ICLXl9eh15nXnteqINeS15XX
oyIsCiAgICAgICJ3aHkiOiAi15LXldejINeQ15PXnSDXkdeV15zXoiAyLjQgR0h6LiDXlNee16nX
k9eoINeZ15TXmdeUINei15wg15DXk9edLCDXkNeWINeW15Qg15TXntem15Eg15TXkNee15nXqteZ
LiIsCiAgICAgICJzZXR1cCI6IFsKICAgICAgICAi157XqdeT16ggMTAg154nINee15TXk9eV16DX
ktecLCB0eHB3ciA4LiIsCiAgICAgICAgItem16LXk9eZ1506INeX15XXpNep15kg15HXmdeTINee
15XXqNee16ogLyDXmdeTINeh15XXkteo16og16LXnCDXlNec15XXlyAvINeR15vXmdehINeX15XX
nNem15Qg157XldecINeU15PXldeg15LXnCAvINeR15vXmdehINeX15XXnNem15Qg15XXkteRINec
15PXldeg15LXnC4iLAogICAgICAgICLXntep15PXqCDXotecINeh15XXnNec15Qg16fXmNeg15Qg
15DXlSDXodek16cg16DXmdeZ15MsINeR15zXmSDXm9eR15zXmdedINep16LXldeR16jXmdedINec
15nXkyDXlNeS15XXoy4iCiAgICAgIF0sCiAgICAgICJwYXJhbXMiOiB7ICJsaW5rIjogImVzcG5v
dyIsICJzcmMiOiAibWljIiwgInJhdGUiOiAxNjAwMCwgImNvZGVjIjogImFkcGNtIiwgImZyYW1l
X21zIjogMjAsICJ0eHB3ciI6IDgsICJjaCI6IDYsICJnYWluIjogMTIgfSwKICAgICAgInN3ZWVw
IjogbnVsbCwKICAgICAgIm1hbnVhbF9zd2VlcCI6IHsgImZpZWxkIjogIm9ic3RhY2xlIiwgInZh
bHVlcyI6IFsi15fXldek16nXmSIsICLXmdeTINeh15XXkteo16oiLCAi15vXmdehINee15XXnCIs
ICLXm9eZ16Eg15LXkSDXnNeT15XXoNeS15wiXSB9LAogICAgICAic3RlcF9zIjogMjAsCiAgICAg
ICJzaWduYWwiOiAic3BlZWNoIiwKICAgICAgIm1ldHJpY3MiOiBbInJzc2lfYXZnIiwgInJzc2lf
bWluIiwgImxvc3NfcGN0IiwgImRyb3BvdXRzIiwgImRyb3BvdXRfbWF4X21zIl0sCiAgICAgICJt
YW51YWwiOiBbIm9ic3RhY2xlIiwgImRpc3RhbmNlX20iLCAicmF0aW5nIiwgIm5vdGVzIl0KICAg
IH0sCiAgICB7CiAgICAgICJpZCI6ICJhMDgtd2FsbHMiLAogICAgICAic3RhZ2UiOiA1LAogICAg
ICAidGl0bGUiOiAi16fXmdeo15XXqiDXldee15vXqdeV15zXmdedIiwKICAgICAgIndoeSI6ICLX
m9ee15Qg15vXnCDXodeV15Ig16fXmdeoINee15XXqNeZ15MsINeb15PXmSDXnNeT16LXqiDXkNed
IDEwLTE1INeeJyDXnteX15bXmdenINeS150g15HXmdefINeX15PXqNeZ150uIiwKICAgICAgInNl
dHVwIjogWwogICAgICAgICLXntep15PXqCDXkdee16jXl9enINen15HXldeiICjXqNep15XXnSks
IHR4cHdyIDIwLCDXkNeV16rXlCDXkNeV16jXmdeZ16DXmNem15nXlCDXkdeb15wg15TXptei15PX
mdedLiIsCiAgICAgICAgItem16LXk9eZ1506INen15Ug16jXkNeZ15nXlCAvINeT15zXqiDXotel
INeh15LXldeo15QgLyDXp9eZ16gg15LXkdehIC8g16fXmdeoINeR15zXlden15nXnSAvIDIg16fX
mdeo15XXqi4g16jXqdeV150g15DXqiDXlNee16jXl9enINeR15vXnCDXptei15MuIiwKICAgICAg
ICAi15DXnSDXlNeQ15XXkdeT158g157XkteZ16Ig15wtMTAwJSwg16jXqdeV150g15XXoteR15XX
qCDXnNem16LXkyDXlNeR15AuIgogICAgICBdLAogICAgICAicGFyYW1zIjogeyAibGluayI6ICJl
c3Bub3ciLCAic3JjIjogInRvbmUiLCAicmF0ZSI6IDE2MDAwLCAiY29kZWMiOiAiYWRwY20iLCAi
ZnJhbWVfbXMiOiAyMCwgInR4cHdyIjogMjAsICJjaCI6IDYgfSwKICAgICAgInN3ZWVwIjogbnVs
bCwKICAgICAgIm1hbnVhbF9zd2VlcCI6IHsgImZpZWxkIjogIm9ic3RhY2xlIiwgInZhbHVlcyI6
IFsi16fXlSDXqNeQ15nXmdeUIiwgIteT15zXqiDXotelIiwgIten15nXqCDXkteR16EiLCAi16fX
mdeoINeR15zXlden15nXnSIsICIyINen15nXqNeV16oiXSB9LAogICAgICAic3RlcF9zIjogMjAs
CiAgICAgICJzaWduYWwiOiAibm9uZSIsCiAgICAgICJtZXRyaWNzIjogWyJyc3NpX2F2ZyIsICJy
c3NpX21pbiIsICJsb3NzX3BjdCIsICJkcm9wb3V0cyIsICJkcm9wb3V0X21heF9tcyJdLAogICAg
ICAibWFudWFsIjogWyJvYnN0YWNsZSIsICJkaXN0YW5jZV9tIiwgIm5vdGVzIl0KICAgIH0sCiAg
ICB7CiAgICAgICJpZCI6ICJhMDktZG9uZ2xlLXBsYWNlbWVudCIsCiAgICAgICJzdGFnZSI6IDUs
CiAgICAgICJ0aXRsZSI6ICLXnteZ16fXldedINeU15PXldeg15LXnDog15HXkteRINeU157Xl9ep
15Eg157XldecINeb15HXnCDXnteQ16jXmdeaIiwKICAgICAgIndoeSI6ICLXnteX16nXkSDXoNeZ
15nXkyDXldee15fXqdeRINep15XXnNeX16DXmSDXl9eV16HXnteZ150g15XXnteo16LXmdep15nX
nSAyLjQgR0h6LiDXm9eR15wgVVNCINee15DXqNeZ15og157Xldem15nXkCDXkNeqINeU15PXldeg
15LXnCDXnteU16bXnC4iLAogICAgICAic2V0dXAiOiBbCiAgICAgICAgItee16nXk9eoIDEwINee
JywgdHhwd3IgOCwg15zXkCDXlteWLiIsCiAgICAgICAgItem16LXkyAxOiDXk9eV16DXktecINeZ
16nXmdeo15XXqiDXkdeZ16bXmdeQ16ogVVNCINep15wg15TXnteX16nXkS4g16bXoteTIDI6INeT
15XXoNeS15wg16LXnCDXm9eR15wg157XkNeo15nXmiAxINeeJywg157XldeS15HXlCwg15DXoNeY
16DXlCDXkNeg15vXmdeqLiIKICAgICAgXSwKICAgICAgInBhcmFtcyI6IHsgImxpbmsiOiAiZXNw
bm93IiwgInNyYyI6ICJ0b25lIiwgInJhdGUiOiAxNjAwMCwgImNvZGVjIjogImFkcGNtIiwgImZy
YW1lX21zIjogMjAsICJ0eHB3ciI6IDgsICJjaCI6IDYgfSwKICAgICAgInN3ZWVwIjogbnVsbCwK
ICAgICAgIm1hbnVhbF9zd2VlcCI6IHsgImZpZWxkIjogIm5vdGVzIiwgInZhbHVlcyI6IFsiVVNC
INeZ16nXmdeoIiwgIteb15HXnCDXnteQ16jXmdeaIDEg154nIl0gfSwKICAgICAgInN0ZXBfcyI6
IDIwLAogICAgICAic2lnbmFsIjogIm5vbmUiLAogICAgICAibWV0cmljcyI6IFsicnNzaV9hdmci
LCAicnNzaV9taW4iLCAibG9zc19wY3QiLCAiZHJvcG91dHMiXSwKICAgICAgIm1hbnVhbCI6IFsi
bm90ZXMiXQogICAgfSwKICAgIHsKICAgICAgImlkIjogImIwMS1icm93bm91dC1zd2VlcCIsCiAg
ICAgICJzdGFnZSI6IDYsCiAgICAgICJ0aXRsZSI6ICLXnteq15cg16HXldec15zXlCDXmdeV16jX
kzogNC4yINei15MgMi44IFYiLAogICAgICAid2h5IjogIteQ15nXpNeUINeU15DXldeT15nXlSDX
ldeU16fXmdep15XXqCDXnteq15fXmdec15nXnSDXnNeU15nXpNeS16Ig15XXkNeZ16TXlCDXlNec
15XXlyDXnteq15DXpNehLiDXp9eV15HXoiDXnteq15cg16DXmdeq15XXpyDXldeg16TXlyDXodeV
15zXnNeUINep15nXnteV16nXmS4iLAogICAgICAic2V0dXAiOiBbCiAgICAgICAgIteh16TXpyDX
ntei15HXk9eUINei15wgQkFUKy9CQVQtLCDXnteTINeW16jXnSDXkdeY15XXqCwgVVNCINep15wg
15TXntep15PXqCDXnteg15XXqtenLiDXk9eV16DXktecIDMg154nLiIsCiAgICAgICAgIteR15vX
nCDXptei15Mg15vXldeV158g15DXqiDXlNeh16TXpyDXnNei16jXmiDXqdeR15jXkdec15QsINee
15PXldeTINei15wg15TXpNeT15nXnSwg15TXnteq158gNSDXqScg15XXlNeo16UuIiwKICAgICAg
ICAi15nXqNeZ15PXlCDXkdec15HXkywg15HXptei15PXmdedLiDXkNedINeU15zXldeXINeU16rX
kNek16EsINeo16nXldedINeQ16og15TXnteq15cg15XXlNei15zXlCDXnC0zLjkgViDXnNek16DX
mSDXm9ecINeT15HXqCDXkNeX16guIgogICAgICBdLAogICAgICAicGFyYW1zIjogeyAibGluayI6
ICJlc3Bub3ciLCAic3JjIjogInRvbmUiLCAicmF0ZSI6IDE2MDAwLCAiY29kZWMiOiAiYWRwY20i
LCAiZnJhbWVfbXMiOiAyMCwgInR4cHdyIjogMjAsICJjcHUiOiAyNDAgfSwKICAgICAgInN3ZWVw
IjogbnVsbCwKICAgICAgIm1hbnVhbF9zd2VlcCI6IHsgImZpZWxkIjogIlYiLCAidmFsdWVzIjog
WzQuMiwgMy45LCAzLjcsIDMuNSwgMy40LCAzLjMsIDMuMiwgMy4xLCAzLjAsIDIuOSwgMi44XSB9
LAogICAgICAic3RlcF9zIjogMTUsCiAgICAgICJzaWduYWwiOiAibm9uZSIsCiAgICAgICJtZXRy
aWNzIjogWyJsb3NzX3BjdCIsICJkcm9wb3V0cyIsICJzbnJfZGIiLCAidGhkX3BjdCIsICJ0ZW1w
X2MiLCAicnNzaV9hdmciXSwKICAgICAgIm1hbnVhbCI6IFsiViIsICJtQV9hdmciLCAibm90ZXMi
XQogICAgfSwKICAgIHsKICAgICAgImlkIjogImIwMi1saXBvLXNhZyIsCiAgICAgICJzdGFnZSI6
IDYsCiAgICAgICJ0aXRsZSI6ICLXodeV15zXnNeqIExpUG8g16fXmNeg15Q6INep16fXmdei16og
157XqteXINeR16TXqNem15kg16nXmdeT15XXqCIsCiAgICAgICJ3aHkiOiAi15zXodeV15zXnNeU
INen15jXoNeUINeZ16kg15TXqteg15LXk9eV16og16TXoNeZ157XmdeqLiDXpNeo16bXmSDXqdeZ
15PXldeoINee15XXqNeZ15PXmdedINeQ16og15TXnteq15cg15zXqNeS16IsINeV15bXlCDXmdeb
15XXnCDXnNeQ16rXl9ecINeQ16og15TXnNeV15cg15LXnSDXm9ep15TXodeV15zXnNeUINeX16bX
mSDXntec15DXlC4iLAogICAgICAic2V0dXAiOiBbCiAgICAgICAgIteh15XXnNec16ogTGlQbyDX
p9eY16DXlCAo16jXqdeV150gbUFoINeV15PXktedINeR15TXoteo15XXqikg157Xl9eV15HXqNeq
INecLUJBVCsvQkFULS4g157XqteXINee16DXldeX15Qg15HXotee15XXk9eqIFYuIiwKICAgICAg
ICAi16HXp9eV16Qg15DXlSDXnteV15zXmNeZ157XmNeoINeR157XpteRIE1pbiDXotecINeU16TX
k9eZ1506IFZfc2FnID0g15TXnteq15cg15TXoNee15XXmiDXkdeZ15XXqteoINeR15bXntefINeU
16bXoteTLiIsCiAgICAgICAgItee15Mg15bXqNedINeR15jXldeoINeR157XpteRIFBlYWsg15DX
nSDXltee15nXny4iCiAgICAgIF0sCiAgICAgICJwYXJhbXMiOiB7ICJsaW5rIjogImVzcG5vdyIs
ICJzcmMiOiAidG9uZSIsICJyYXRlIjogMTYwMDAsICJjb2RlYyI6ICJhZHBjbSIsICJmcmFtZV9t
cyI6IDIwLCAiY3B1IjogMjQwIH0sCiAgICAgICJzd2VlcCI6IHsgImtleSI6ICJ0eHB3ciIsICJ2
YWx1ZXMiOiBbOCwgMTQsIDIwXSB9LAogICAgICAic3RlcF9zIjogMjAsCiAgICAgICJzaWduYWwi
OiAibm9uZSIsCiAgICAgICJtZXRyaWNzIjogWyJsb3NzX3BjdCIsICJkcm9wb3V0cyIsICJkcm9w
b3V0X21heF9tcyJdLAogICAgICAibWFudWFsIjogWyJWIiwgIlZfc2FnIiwgIm1BX3BlYWsiLCAi
bm90ZXMiXQogICAgfSwKICAgIHsKICAgICAgImlkIjogImIwMy1jaGFyZ2UtY3VycmVudCIsCiAg
ICAgICJzdGFnZSI6IDYsCiAgICAgICJ0aXRsZSI6ICLXlteo150g15jXoteZ16DXlCDXk9eo15og
VVNCIiwKICAgICAgIndoeSI6ICLXm9ee15Qg157XlNeoINeU15zXldeXINeY15XXotefINeh15XX
nNec15QsINeV15DXnSDXlNeY16LXmdeg15Qg15HXltee158g16nXmdeT15XXqCDXnteb16DXmdeh
15Qg16jXotepINec15DXldeT15nXlS4iLAogICAgICAic2V0dXAiOiBbCiAgICAgICAgIteh15XX
nNec16ogTGlQbyDXl9ec16fXmdeqICgzLjYtMy44IFYpINei15wgQkFUKy9CQVQtLCDXnteTINeW
16jXnSDXkdeY15XXqCDXkdeX15XXmCDXlNeh15XXnNec15QuIFVTQiDXnteX15XXkdeoLiIsCiAg
ICAgICAgIteU15bXqNedINeZ15XXpteQINep15zXmdec15kv15TXpNeV15og15HXnteTOiDXqNep
15XXnSDXkNeqINeU16LXqNeaINeU157XldeX15zXmCDXkS1tQV9hdmcg15XXkNeqINee16rXlyDX
lNeh15XXnNec15Qg15EtVi4iLAogICAgICAgICJsaW5rIHVzYiDXm9eT15kg16nXlNeQ15XXk9eZ
15Ug15nXkteZ16Ig15PXqNeaINeQ15XXqteVINeb15HXnDog15TXqdeV15XXlCBmbG9vcl9kYmZz
INec15HXk9eZ16fXlCBtMDEuIgogICAgICBdLAogICAgICAicGFyYW1zIjogeyAibGluayI6ICJ1
c2IiLCAic3JjIjogIm1pYyIsICJyYXRlIjogMTYwMDAsICJjb2RlYyI6ICJwY20xNiIsICJnYWlu
IjogMTIsICJyYWRpbyI6IDAgfSwKICAgICAgInN3ZWVwIjogbnVsbCwKICAgICAgInN0ZXBfcyI6
IDIwLAogICAgICAic2lnbmFsIjogInNpbGVuY2UiLAogICAgICAibWV0cmljcyI6IFsiZmxvb3Jf
ZGJmcyIsICJsZXZlbF9kYmZzIiwgInRlbXBfYyJdLAogICAgICAibWFudWFsIjogWyJtQV9hdmci
LCAiViIsICJub3RlcyJdCiAgICB9LAogICAgewogICAgICAiaWQiOiAiYjA0LXNvYWstMzBtaW4i
LAogICAgICAic3RhZ2UiOiA2LAogICAgICAidGl0bGUiOiAi15nXpteZ15HXldeqINeQ16jXldeb
15Q6IDMwINeT16fXldeqINep15nXk9eV16giLAogICAgICAid2h5IjogIteT15zXmdek16og15bX
mdeb16jXldefLCDXlNeq15fXntee15XXqiDXldeg16TXmdec15XXqiDXqdee15XXpNeZ16LXldeq
INeo16cg15DXl9eo15kg15bXntefLiBoZWFwINeV15jXntek16jXmNeV16jXlCDXkdeh15XXoyDX
nteV15wg15TXlNeq15fXnNeULiIsCiAgICAgICJzZXR1cCI6IFsKICAgICAgICAi16HXpNenIDMu
OTAgViDXotecIEJBVCsvQkFULSAo15DXlSDXodeV15zXnNeUINee15zXkNeULCDXqNep15XXnSks
INeT15XXoNeS15wgNSDXnicsINen15Ug16jXkNeZ15nXlC4iLAogICAgICAgICLXqNep15XXnSDX
kNeqIGhlYXAg15UtdGVtcF9jINee15TXqdeV16jXlCDXlNei15zXmdeV16DXlCDXnNek16DXmSDX
lNeU16rXl9ec15Qg15HXlNei16jXldeqLiIsCiAgICAgICAgIteQ15wg16rXmdeS16Ig15HXqdeV
150g15PXkdeoIDMwINeT16fXldeqLiDXlNeU16fXnNeY15Qg15LXk9eV15zXlCAo15stNTggTUIg
15EtcGNtMTYsINeb15DXnyBBRFBDTSkuIgogICAgICBdLAogICAgICAicGFyYW1zIjogeyAibGlu
ayI6ICJlc3Bub3ciLCAic3JjIjogInRvbmUiLCAicmF0ZSI6IDE2MDAwLCAiY29kZWMiOiAiYWRw
Y20iLCAiZnJhbWVfbXMiOiAyMCwgInR4cHdyIjogMTQsICJjcHUiOiAyNDAgfSwKICAgICAgInN3
ZWVwIjogbnVsbCwKICAgICAgInN0ZXBfcyI6IDE4MDAsCiAgICAgICJzaWduYWwiOiAibm9uZSIs
CiAgICAgICJtZXRyaWNzIjogWyJsb3NzX3BjdCIsICJkcm9wb3V0cyIsICJkcm9wb3V0X21heF9t
cyIsICJqaXR0ZXJfbXMiLCAia2JwcyIsICJ0ZW1wX2MiLCAiaGVhcCIsICJyc3NpX21pbiJdLAog
ICAgICAibWFudWFsIjogWyJtQV9hdmciLCAiViIsICJub3RlcyJdCiAgICB9LAogICAgewogICAg
ICAiaWQiOiAiYjA1LXVuaXQtdG8tdW5pdCIsCiAgICAgICJzdGFnZSI6IDYsCiAgICAgICJ0aXRs
ZSI6ICLXmdeX15nXk9eUINee15XXnCDXmdeX15nXk9eUICjXqdeg15kg15zXldeX15XXqiBTZW5z
ZSkiLAogICAgICAid2h5IjogIteU15DXnSDXlNeq15XXpteQ15XXqiDXqdeZ15nXm9eV16og15zX
k9eS150g15DXlSDXnNec15XXlyDXlNeh16TXpteZ16TXmS4g15DXldeq15Qg15HXk9eZ16fXlCDX
kdeT15nXldenINei15wg15vXnCDXnNeV15cgU2Vuc2UuIiwKICAgICAgInNldHVwIjogWwogICAg
ICAgICLXlNeo16Ug15DXqiDXlNeR15PXmden15Qg16TXotedINeQ15fXqiDXnNeb15wg15zXldeX
IFNlbnNlICjXlNeb15nXoNeV15kg16nXnCDXlNec15XXlyDXoNep157XqCDXotedINeU16jXmdem
15QpLiDXlNeX15zXoyDXnNeV15cg15HXnteh15ogJ9ec15XXl9eV16og15XXpteo15nXkdeUJy4i
LAogICAgICAgICLXkNeV16rXlSDXqNee16fXldecLCAzMCDXoVwi154sINeQ15XXqteUINei15XX
ptee15QsINeQ15XXqteVINee16fXldedINei15wg15TXodek15XXki4g15PXldeg15LXnCAzINee
Jy4iLAogICAgICAgICLXkNedINeZ16kg15vXnteUINeT15XXoNeS15zXmdedOiDXqNeZ16bXlCDX
oNeV16HXpNeqINei150g15PXldeg15LXnCDXkNeX16gg15XXkNeV16rXlSDXntep15PXqCwg15XX
qNep15XXnSDXkdeU16LXqNeV16ouIgogICAgICBdLAogICAgICAicGFyYW1zIjogeyAibGluayI6
ICJlc3Bub3ciLCAic3JjIjogIm1pYyIsICJyYXRlIjogMTYwMDAsICJjb2RlYyI6ICJwY20xNiIs
ICJmcmFtZV9tcyI6IDIwLCAidHhwd3IiOiAxNCwgImdhaW4iOiAxMiwgImNoIjogNiB9LAogICAg
ICAic3dlZXAiOiBudWxsLAogICAgICAic3RlcF9zIjogMTAsCiAgICAgICJzaWduYWwiOiAic3dl
ZXAiLAogICAgICAibWV0cmljcyI6IFsiZnIiLCAibGV2ZWxfZGJmcyIsICJmbG9vcl9kYmZzIiwg
InNucl9kYiIsICJkYyIsICJyc3NpX2F2ZyIsICJ0ZW1wX2MiXSwKICAgICAgIm1hbnVhbCI6IFsi
bUFfYXZnIiwgIm5vdGVzIl0KICAgIH0sCiAgICB7CiAgICAgICJpZCI6ICJiMDYtbG93LXBvd2Vy
LXByb2ZpbGUiLAogICAgICAic3RhZ2UiOiA2LAogICAgICAidGl0bGUiOiAi16TXqNeV16TXmdec
INeX16HXm9eV16DXmSDXntec15Ag15EtMTAg154nIiwKICAgICAgIndoeSI6ICLXqdeZ15zXldeR
INeU15TXkteT16jXldeqINeU15fXodeb15XXoNeZ15XXqiDXmdeX15MgKDgwIE1IeiwgQURQQ00s
INee16HXkteo16ogNjAsIDggZEJtKSDXnteV15wg15HXqNeZ16jXqiDXlNee15fXk9ecOiDXlteo
150g157XldecINeQ15XXkdeT158g15XXkNeZ15vXldeqLiIsCiAgICAgICJzZXR1cCI6IFsKICAg
ICAgICAi16HXpNenIDMuOTAgViDXotecIEJBVCsvQkFULSwg157XkyDXlteo150g15HXmNeV16gs
IFVTQiDXnteg15XXqtenLiDXntep15PXqCAxMCDXnicsINen15Ug16jXkNeZ15nXlC4iLAogICAg
ICAgICLXptei15Mg15DXl9eTINeR16TXqNeV16TXmdecINeU15bXlDsg15zXlNep15XXldeQ15Qg
15TXqNelINeQ16ogcjA5INem16LXkyAyMCBkQm0g15DXlSBwMDQg16LXnSDXkNeV16rXlSDXnteo
15fXpy4iLAogICAgICAgICLXk9eR16ggMSDXnicg157XlNee16nXk9eoINeV15TXkNeW158g15zX
qteV16bXkNeULiIKICAgICAgXSwKICAgICAgInBhcmFtcyI6IHsgImxpbmsiOiAiZXNwbm93Iiwg
InNyYyI6ICJtaWMiLCAicmF0ZSI6IDE2MDAwLCAiY29kZWMiOiAiYWRwY20iLCAiZnJhbWVfbXMi
OiA2MCwgInR4cHdyIjogOCwgImNwdSI6IDgwLCAiZ2FpbiI6IDEyLCAibGVkIjogMCB9LAogICAg
ICAic3dlZXAiOiBudWxsLAogICAgICAic3RlcF9zIjogMjAsCiAgICAgICJzaWduYWwiOiAic3Bl
ZWNoIiwKICAgICAgIm1ldHJpY3MiOiBbImxvc3NfcGN0IiwgImRyb3BvdXRzIiwgImppdHRlcl9t
cyIsICJsYXRlbmN5X21zIiwgInJzc2lfYXZnIiwgImxldmVsX2RiZnMiXSwKICAgICAgIm1hbnVh
bCI6IFsibUFfYXZnIiwgIm1BX3BlYWsiLCAiZGlzdGFuY2VfbSIsICJyYXRpbmciLCAibm90ZXMi
XQogICAgfQogIF0KfQo=
'@

# ----------------------------------------------------------------------------
function Install-Tools {
  if ($ToolData -eq $CamData) { Ok "using arduino-cli + ESP32 core from XIAO-CAM ($CamData)" }
  if (-not (Test-Path $Cli)) {
    Say "Downloading arduino-cli (first time only)"
    New-Item -ItemType Directory -Force $CliDir | Out-Null
    $zip = Join-Path $Data 'arduino-cli.zip'
    Invoke-WebRequest 'https://downloads.arduino.cc/arduino-cli/arduino-cli_latest_Windows_64bit.zip' -OutFile $zip -UseBasicParsing
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    Remove-Item $CliDir -Recurse -Force -ErrorAction SilentlyContinue
    [IO.Compression.ZipFile]::ExtractToDirectory($zip, $CliDir)
    Remove-Item $zip
    Ok "arduino-cli ready"
  }
  $installed = (& $Cli core list 2>$null | Out-String) -match 'esp32:esp32'
  if (-not $installed) {
    Say "Installing the ESP32 board package (first time only, ~1 GB, can take 5-15 min)"
    Run-Arduino core update-index
    Run-Arduino core install esp32:esp32
    Ok "ESP32 package ready"
  }
}

function Build-Firmware {
  Say "Building the firmware ($FirmwareVersion)"
  New-Item -ItemType Directory -Force $SketchDir, $BuildDir | Out-Null
  [IO.File]::WriteAllText((Join-Path $SketchDir 'xal.ino'), $Sketch.Replace('@@FWVER@@', $FirmwareVersion))
  Run-Arduino compile --fqbn $Fqbn --output-dir $BuildDir $SketchDir
  Ok "build OK  ($BuildDir)"
}

# a lab that is still open keeps the COM ports busy: ask it to quit
function Stop-OtherLab {
  foreach ($p in $LabPort..($LabPort + 5)) {
    try {
      $r = Invoke-WebRequest "http://127.0.0.1:$p/api/state" -UseBasicParsing -TimeoutSec 2
      if ($r.Content -match '"fwExpected"') {
        Warn "Closing the lab that is still open on port $p"
        try { Invoke-WebRequest "http://127.0.0.1:$p/api/quit" -UseBasicParsing -TimeoutSec 3 | Out-Null } catch { }
        Start-Sleep -Seconds 3
      }
    } catch { }
  }
}

function Start-Lab([bool]$demo) {
  Say "Starting XIAO AUDIO LAB$(if ($demo) { ' (demo, no boards needed)' })"
  if (-not ('XLab' -as [type])) { Add-Type -TypeDefinition $LabCs -ReferencedAssemblies System.Management, System.Web.Extensions, System.Net, System.Windows.Forms }
  $lab = New-Object XLab
  $lab.Html = From-B64 $UiB64
  $lab.CatalogJson = From-B64 $CatalogB64
  $lab.Version = $LabVersion; $lab.FwExpected = $FirmwareVersion; $lab.Demo = $demo
  $lab.ResultsDir = $Results
  $lab.Cli = $Cli; $lab.Fqbn = $Fqbn; $lab.BuildDir = $BuildDir; $lab.SketchDir = $SketchDir
  if ($env:XAL_SETTLE_MS) { $lab.SettleMs = [int]$env:XAL_SETTLE_MS }
  [XLab]::HookConsole($lab)
  $lab.Start()
  $web = New-Object XWeb $lab
  $port = $web.Start($LabPort)
  $url = "http://127.0.0.1:$port/"
  Ok "Lab is running:  $url"
  Write-Host "   Results: $Results"
  Write-Host ""
  Write-Host "   Keep this window open.  B = open the browser again,  Q = quit." -ForegroundColor White
  if (-not $env:XAL_NOBROWSER) { Start-Process $url }
  $console = $true
  while (-not $lab.QuitRequested) {
    Start-Sleep -Milliseconds 250
    if (-not $console) { continue }
    try {
      if ([Console]::KeyAvailable) {
        $k = [Console]::ReadKey($true).Key
        if ($k -eq 'Q') { break }
        if ($k -eq 'B') { Start-Process $url }
      }
    } catch { $console = $false }
  }
  Say "Stopping"
  $web.Stop()
  $lab.Shutdown()
  Ok "bye"
}

# ----------------------------------------------------------------------------
try {
  $mode = $env:XAL_MODE
  if ($mode -eq 'menu') {
    Write-Host ""
    Write-Host "  XIAO AUDIO LAB  (Seeed XIAO ESP32-S3 / S3 Sense)" -ForegroundColor Cyan
    Write-Host ""
    Write-Host "  1 = Install + build the firmware, then open the lab   (first time / new version)"
    Write-Host "  2 = Open the lab"
    Write-Host "  3 = Demo  (try the lab without boards)"
    Write-Host ""
    $c = Read-Host "Choose 1, 2 or 3 [2]"
    $mode = if ($c -eq '1') { 'install' } elseif ($c -eq '3') { 'demo' } else { 'open' }
  }
  switch ($mode) {
    'build'   { Install-Tools; Build-Firmware }
    'install' { Install-Tools; Build-Firmware; Stop-OtherLab; Start-Lab $false }
    'open'    { Stop-OtherLab; Start-Lab $false }
    'demo'    { Start-Lab $true }
    default   { throw "unknown XAL_MODE '$mode' (menu, build, install, open, demo)" }
  }
} catch {
  Write-Host ""
  Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
}
