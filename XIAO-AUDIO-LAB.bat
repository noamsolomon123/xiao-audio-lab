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
#  Test hooks: XAL_CATALOG = catalog json file instead of the built-in one, XAL_SETTLE_MS, XAL_CONFIRM_MS
# ============================================================================

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$LabVersion      = '0.3.0'      # bump on every release
$FirmwareVersion = '0.2'        # bump when the firmware changes (the lab then shows a flash banner)
$LabPort = 8790
if ($env:XAL_PORT) { $LabPort = [int]$env:XAL_PORT }

$Root      = Split-Path -Parent $env:XAL_SELF
$Data      = Join-Path $env:LOCALAPPDATA 'XiaoAudioLab'
$SketchDir = Join-Path $Data 'xal'
$BuildDir  = Join-Path $Data 'build'
$Fqbn      = 'esp32:esp32:XIAO_ESP32S3:PSRAM=opi,USBMode=hwcdc,CDCOnBoot=default'
$CoreVer   = '3.3.12'       # pinned ESP32 core (H8): the firmware is built and tested against this one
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
static uint8_t dongleMac[6]; static bool dongleKnown = false;   // TX: dongle STA MAC learned from ESP-NOW beacons
static const char* espnowRate = "1M";            // ESP-NOW PHY rate actually configured (XSTA espnowRate)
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
static uint8_t curLink = L_USB;                  // link that is actually running (ESP-NOW when link usb + radio 1)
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
  int32_t decPrev = 0;                            // last 16 kHz sample of the previous frame (8 kHz decimator)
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
      // PDM clock at 8 kHz is below the mic's range: capture at 16 kHz and decimate by 2
      bool dec2 = c.rate == 8000;
      uint32_t capRate = dec2 ? 16000 : c.rate;
      if (!micStart(capRate)) {
        if (!micFailLogged) { logMsg("mic start failed (rate %u)", capRate); micFailLogged = true; }
        vTaskDelay(pdMS_TO_TICKS(200)); continue;
      }
      micFailLogged = false;
      size_t got = 0, want = n * 2 * (dec2 ? 2 : 1);
      while (got < want) {
        size_t r = i2s.readBytes((char*)pcm + got, want - got);
        if (!r) break;
        got += r;
      }
      if (got < want) continue;
      if (dec2) {                                 // [1 2 1]/4 low-pass (null at 8 kHz) then keep every 2nd sample
        for (int i = 0; i < n; i++) {
          int32_t a = decPrev, b = pcm[2 * i], d = pcm[2 * i + 1];
          pcm[i] = (int16_t)((a + 2 * b + d) / 4);
          decPrev = d;
        }
      }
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
  char b[480];
  const char* peer = "none";
  bool connected = peerKnown && millis() - lastContact < 3000;
  if (a.radio && (a.link != L_USB || radioUp)) peer = connected ? "connected" : "searching";   // link usb + radio 1: idle ESP-NOW
  char pm[18] = "";
  if (peerKnown) snprintf(pm, sizeof pm, "%02X:%02X:%02X:%02X:%02X:%02X", peerMac[0], peerMac[1], peerMac[2], peerMac[3], peerMac[4], peerMac[5]);
  snprintf(b, sizeof b, "{\"role\":\"%s\",\"fw\":\"%s\",\"mac\":\"%s\",\"link\":\"%s\",\"cfg\":",
           role == R_TX ? "tx" : "rx", FW_VERSION, macStr, LINKS[a.link]);
  j += b;
  cfgJson(j, c);
  snprintf(b, sizeof b, ",\"rssi\":%d,\"rxPkts\":%lu,\"lostPkts\":%lu,\"kbps\":%.1f,\"jitterMs\":%.2f,\"rttMs\":%.1f,"
           "\"peer\":\"%s\",\"peerMac\":\"%s\",\"cpuMhz\":%lu,\"heap\":%lu,\"tempC\":%.1f,\"upMs\":%lu,\"txFw\":\"%s\","
           "\"clips\":%lu,\"sendFails\":%lu,\"applied\":%d,\"espnowRate\":\"%s\"%s}",
           lastRssi, (unsigned long)rxPkts, (unsigned long)lostPkts, kbps, jitterMs, rttMs, peer, pm,
           (unsigned long)getCpuFrequencyMhz(), (unsigned long)ESP.getFreeHeap(), temperatureRead(), (unsigned long)millis(),
           role == R_TX ? FW_VERSION : txFw, (unsigned long)clipCount, (unsigned long)sendFails,
           memcmp(&c, &a, sizeof c) == 0 ? 1 : 0, radioUp && curLink == L_ESPNOW ? espnowRate : "",
           relay ? ",\"relay\":1" : "");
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
static void radioTune();
static void applyNow(bool fromRadio);

static void applyHw(const Cfg& old) {
  if (act.cpu != getCpuFrequencyMhz()) setCpuFrequencyMhz(act.cpu);
  digitalWrite(LED_PIN, act.led ? LOW : HIGH);    // XIAO user LED is active low
  bool radioChange = old.link != act.link || old.ch != act.ch || old.radio != act.radio || old.blePhy != act.blePhy;
  if (radioChange || (!radioUp && act.radio)) { linkStop(); linkStart(); return; }
  if (!radioUp) return;
  // txpwr / wifi_ps change in place: no link restart, the peer never notices
  if (old.txpwr != act.txpwr || old.wifiPs != act.wifiPs) radioTune();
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
static uint32_t armedAt = 0, pendingApplyAt = 0, steadySince = 0;
static uint32_t revertWin = 10000;                // TX: 20 s when the change switches the link (WiFi join takes long)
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
      linkStop(); role = r; peerKnown = false; dongleKnown = false; txFw[0] = 0; rxPkts = lostPkts = 0; rttMs = -1;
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
  if (fromRadio && role == R_TX) {
    prevCfg = old; revertArmed = true; armedAt = millis();
    revertWin = old.link != act.link ? 20000 : 10000;
  }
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
      prevCfg = a; rxFollow = true; steadySince = 0;
      revertWin = (c.link != a.link ? 20000 : 10000) + 2000;   // the TX's window + margin, so the TX reverts first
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
      if (!memcmp(peerMac, p.mac, 6)) {
        lastContact = millis(); lastRssi = p.rssi;
        memcpy(dongleMac, p.mac, 6); dongleKnown = true;   // its SoftAP SSID on WiFi links = XAL-<last 4 hex>
      }
      return;
    }
    lastContact = millis(); if (p.rssi) lastRssi = p.rssi;
    if (k == 'Q' && n >= 5) { uint8_t r[5]; memcpy(r, d, 5); r[0] = 'R'; radioRaw(r, 5, false); }
    else if (k == 'C') {
      char* t; size_t tl;
      if (textIn(d, n, &t, &tl)) { CmdLine c; c.radio = 1; strlcpy(c.s, t, sizeof c.s); xQueueSend(cmdQ, &c, pdMS_TO_TICKS(20)); }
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
  if (millis() - lastContact > 3000) { haveSeq = false; aActive = false; }   // TX may have rebooted: resync, no fake loss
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


// ESP-NOW
static void espnowRecv(const esp_now_recv_info_t* info, const uint8_t* d, int n) {
  pushPkt(d, n, info->rx_ctrl ? info->rx_ctrl->rssi : 0, info->src_addr);
}
static void espnowAddPeer(const uint8_t* mac) {
  if (curLink != L_ESPNOW || esp_now_is_peer_exist(mac)) return;
  esp_now_peer_info_t pi = {};
  memcpy(pi.peer_addr, mac, 6); pi.channel = 0; pi.ifidx = WIFI_IF_STA; pi.encrypt = false;
  if (esp_now_add_peer(&pi) != ESP_OK) return;
  // PHY rate per peer (default would be 1 Mbps): 802.11b 11 Mbps, robust CCK, ~6x less airtime per frame
  esp_now_rate_config_t rc = {};
  rc.phymode = WIFI_PHY_MODE_11B; rc.rate = WIFI_PHY_RATE_11M_L; rc.ersu = false; rc.dcm = false;
  espnowRate = esp_now_set_peer_rate_config(mac, &rc) == ESP_OK ? "11M" : "1M";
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
  espnowRate = "1M";
  curLink = L_ESPNOW;
  espnowAddPeer(BCAST);
  peerKnown = false;   // a MAC learned on WiFi/BLE (AP BSSID / BLE addr) is not the peer's ESP-NOW (STA) MAC: re-learn
}

// WiFi UDP/TCP: RX = SoftAP + listeners, TX = STA
static int udpS = -1, tcpL = -1, tcpS = -1, udpA = -1;
static struct sockaddr_in peerAddr; static bool peerAddrOk = false;
static uint32_t wifiNextScan = 0, wifiTries = 0; static bool wifiWasUp = false;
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
    wifiNextScan = millis() + 1000; wifiTries = 0; wifiWasUp = false;   // the dongle switches ~0.5 s after us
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
    wifiWasUp = false;
    if ((int32_t)(millis() - wifiNextScan) < 0) { vTaskDelay(pdMS_TO_TICKS(50)); return; }
    wifiTries++;
    // Known dongle (from ESP-NOW): join its SoftAP by name on our channel, no scan. Every 4th try
    // (or when the dongle is unknown) scan instead, preferring the known dongle's SSID.
    char want[16] = "";
    if (dongleKnown) snprintf(want, sizeof want, "XAL-%02X%02X", dongleMac[4], dongleMac[5]);
    if (dongleKnown && wifiTries % 4) {
      WiFi.begin(want, WIFI_PASS, act.ch);
    } else {
      int n = WiFi.scanNetworks(false, false, false, 120);
      int best = -1;
      for (int i = 0; i < n; i++) {
        if (!WiFi.SSID(i).startsWith("XAL-")) continue;
        if (want[0] && WiFi.SSID(i) == want) { best = i; break; }
        if (best < 0 || WiFi.RSSI(i) > WiFi.RSSI(best)) best = i;
      }
      if (best >= 0) WiFi.begin(WiFi.SSID(best).c_str(), WIFI_PASS, WiFi.channel(best), WiFi.BSSID(best));
      WiFi.scanDelete();
    }
    wifiNextScan = millis() + 1500;
    return;
  }
  if (role == R_TX && !wifiWasUp) {               // just joined: the AP BSSID is the peer on this link
    wifiWasUp = true; wifiTries = 0;
    memcpy(peerMac, WiFi.BSSID(), 6); peerKnown = true;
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
static volatile bool bConnected = false, bPhyPending = false, bStopping = false;
static volatile uint16_t bConn = 0xFFFF, bMtu = 23;
static esp_timer_handle_t bConnTimer = nullptr;   // cancels a central connect attempt after 3 s

class SrvCb : public BLEServerCallbacks {
  void onConnect(BLEServer*, ble_gap_conn_desc* d) override {
    bConn = d->conn_handle; bConnected = true; bPhyPending = true; bMtu = 23;
    for (int i = 0; i < 6; i++) peerMac[i] = d->peer_id_addr.val[5 - i];
    peerKnown = true; lastContact = millis();
  }
  void onDisconnect(BLEServer*, ble_gap_conn_desc*) override {
    bConnected = false; bConn = 0xFFFF;
    if (!bStopping) BLEDevice::startAdvertising();   // never re-advertise while the stack is being torn down
  }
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
// Teardown order: flag (no re-advertise from onDisconnect), stop advertising, disconnect, wait for
// the disconnect event (<= 400 ms), then deinit. radioUp is already false: nobody sends meanwhile.
static void bleStop() {
  bStopping = true;
  xSemaphoreTake(sendLock, portMAX_DELAY); bConnected = false; bRCtl = nullptr; xSemaphoreGive(sendLock);
  if (role == R_TX) {
    BLEDevice::stopAdvertising();
    uint16_t h = bConn;
    if (bSrv && h != 0xFFFF) bSrv->disconnect(h);
    for (int i = 0; i < 40 && bConn != 0xFFFF; i++) vTaskDelay(pdMS_TO_TICKS(10));
  } else if (bCli && bCli->isConnected()) {
    bCli->disconnect();
    for (int i = 0; i < 40 && bCli->isConnected(); i++) vTaskDelay(pdMS_TO_TICKS(10));
  }
  vTaskDelay(pdMS_TO_TICKS(20));
  BLEDevice::deinit(false);                       // deletes server/client objects
  bSrv = nullptr; bAud = bCtl = nullptr; bCli = nullptr; bRCtl = nullptr;
  bConnected = false; bConn = 0xFFFF; bMtu = 23;
  bStopping = false;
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
    static uint32_t lastR = 0;                    // TX RSSI from the live connection
    if (bConnected && millis() - lastR > 1000) {
      lastR = millis(); int8_t r = 0;
      if (ble_gap_conn_rssi(bConn, &r) == 0 && r && r != 127) lastRssi = r;
    }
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
  BLEScanResults* r = sc->start(1, false);        // 1 s: linkMx is held, keep link switches snappy
  int best = -1, bestRssi = -999;
  BLEAdvertisedDevice dev;
  for (int i = 0; r && i < r->getCount(); i++) {
    BLEAdvertisedDevice d = r->getDevice(i);
    if (d.haveName() && d.getName() == "XAL-TX" && d.getRSSI() > bestRssi) { best = i; bestRssi = d.getRSSI(); dev = d; }
  }
  sc->clearResults();
  if (best < 0) return;
  if (!bCli) bCli = BLEDevice::createClient();
  // The NimBLE BLEClient ignores its timeout argument (fixed 30 s): cancel the attempt after 3 s
  // ourselves; the stack then reports a failed connect and connect() returns false.
  if (!bConnTimer) {
    esp_timer_create_args_t ta = {};
    ta.callback = [](void*) { ble_gap_conn_cancel(); }; ta.name = "bleconn";
    esp_timer_create(&ta, &bConnTimer);
  }
  if (bConnTimer) esp_timer_start_once(bConnTimer, 3000000);
  bool ok = bCli->connect(dev.getAddress(), dev.getAddressType(), 3000);
  if (bConnTimer) esp_timer_stop(bConnTimer);
  if (!ok) return;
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
        if (!c) break;
        // notify straight through NimBLE so a full mbuf pool / dead link shows up as a failure
        struct os_mbuf* om = ble_hs_mbuf_from_flat(p, n);
        ok = om && ble_gatts_notify_custom(bConn, c->getHandle(), om) == 0;   // om is consumed either way
      } else if (bRCtl && bConnected) ok = bRCtl->writeValue((uint8_t*)p, n, false);
      if (!ok && !audio) sendFails = sendFails + 1;              // audio failures are counted by radioSendAudio
      break;
  }
  xSemaphoreGive(sendLock);
  return ok;
}

static void linkStart() {
  xSemaphoreTake(linkMx, portMAX_DELAY);
  if (act.radio) {
    // link usb + radio 1: audio goes over USB, but the radio stays up idle on ESP-NOW (RF active,
    // beacon/heartbeat/relay to the dongle keep working). radio 0: radio fully off.
    if (act.link == L_ESPNOW || act.link == L_USB) espnowStart();
    else if (act.link == L_BLE) bleStart();
    else wifiStart();
    if (act.link != L_BLE) esp_wifi_set_max_tx_power(act.txpwr * 4);   // units of 0.25 dBm
    radioUp = true;
  } else WiFi.mode(WIFI_OFF);
  xSemaphoreGive(linkMx);
}

// txpwr / wifi_ps on the running link (F10)
static void radioTune() {
  xSemaphoreTake(linkMx, portMAX_DELAY);
  if (radioUp) {
    if (curLink == L_BLE) {
      esp_power_level_t p = blePower(act.txpwr);
      BLEDevice::setPower(p); BLEDevice::setPower(p, ESP_BLE_PWR_TYPE_ADV); BLEDevice::setPower(p, ESP_BLE_PWR_TYPE_SCAN);
      for (int h = 0; h < 3; h++) BLEDevice::setPower(p, (esp_ble_power_type_t)(ESP_BLE_PWR_TYPE_CONN_HDL0 + h));   // live connections
    } else {
      setPs();
      esp_wifi_set_max_tx_power(act.txpwr * 4);
    }
    logMsg("txpwr %d dBm, wifi_ps %s applied in place", act.txpwr, PSS[act.wifiPs]);
  }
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
  Serial.setRxBufferSize(4096);                  // host sends ~300 B command bursts: default 256 B drops bytes
  Serial.setTxBufferSize(16384);
  Serial.begin(921600);
  usbLock = xSemaphoreCreateMutex(); cfgLock = xSemaphoreCreateMutex();
  sendLock = xSemaphoreCreateMutex(); linkMx = xSemaphoreCreateMutex();
  rxQ = xQueueCreate(48, sizeof(RPkt)); cmdQ = xQueueCreate(32, sizeof(CmdLine));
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

  // Safety: a radio-delivered change must be confirmed by dongle contact on the new settings
  // within 10 s (20 s when the link itself changed).
  if (revertArmed && role == R_TX) {
    if ((int32_t)(lastContact - armedAt) > 200) revertArmed = false;
    else if (now - armedAt > revertWin) {
      revertArmed = false;
      xSemaphoreTake(cfgLock, portMAX_DELAY); cfg = prevCfg; xSemaphoreGive(cfgLock);
      applyReal(false);
      logMsg("no dongle contact %lu s after a radio config change: reverted to previous config", (unsigned long)(revertWin / 1000));
    }
  }
  // The dongle follows the same rule after a coordinated switch, so both ends meet again. It only
  // trusts the new link after >= 2 s of steady contact (no gap > 1.5 s), so a stray early packet
  // cannot strand it on a link the TX later reverts from.
  if (rxFollow && role == R_RX && !pendingApplyAt) {
    if ((int32_t)(lastContact - armedAt) > 200 && now - lastContact < 1500) {
      if (!steadySince) steadySince = now;
      else if (now - steadySince >= 2000) rxFollow = false;
    } else steadySince = 0;
    if (rxFollow && now - armedAt > revertWin) {
      rxFollow = false;
      xSemaphoreTake(cfgLock, portMAX_DELAY); cfg = prevCfg; xSemaphoreGive(cfgLock);
      applyReal(false);
      logMsg("TX not heard steadily %lu s after link change: dongle reverted too", (unsigned long)(revertWin / 1000));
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

  // sample indices where a click starts: local threshold = half the peak of its own 1 s window (H12),
  // so one loud click does not hide quieter ones; at least 0.5 s apart
  public static List<int> ClickOnsets(short[] x, int rate) {
    var r = new List<int>(); if (rate <= 0) return r;
    int last = -rate;
    for (int w = 0; w < x.Length; w += rate) {
      int end = Math.Min(x.Length, w + rate), pk = 0;
      for (int i = w; i < end; i++) pk = Math.Max(pk, Math.Abs((int)x[i]));
      if (pk < 1000) continue;
      int th = pk / 2;
      for (int i = w; i < end; i++) if (Math.Abs((int)x[i]) >= th && i - last > rate / 2) { r.Add(i); last = i; }
    }
    return r;
  }

  // frame loss / dropouts of one recording (H3). Leading (start -> first frame) and trailing (last frame -> end)
  // gaps count as dropouts too. No frames at all = 100 % loss, 1 dropout as long as the recording.
  public static Dictionary<string, object> LossStats(IList<long> seq, IList<double> pcMs, double startMs, double endMs, double frameMs) {
    var m = new Dictionary<string, object>();
    int n = Math.Min(seq.Count, pcMs.Count);
    double stall = Math.Max(100, 4 * frameMs);
    if (n == 0) { m["loss_pct"] = 100.0; m["lost"] = 0L; m["dropouts"] = 1; m["dropout_max_ms"] = Num(Math.Max(0, endMs - startMs)); return m; }
    long lost = 0; int drops = 0; double dropMax = 0;
    double lead = pcMs[0] - startMs; if (lead > stall) { drops++; dropMax = Math.Max(dropMax, lead); }
    for (int i = 1; i < n; i++) {
      long gap = seq[i] - seq[i - 1] - 1;
      double dt = pcMs[i] - pcMs[i - 1];
      bool st = dt > stall;
      if (gap > 0 && gap < 100000) lost += gap;
      if ((gap > 0 && gap < 100000) || st) { drops++; dropMax = Math.Max(dropMax, Math.Max(gap > 0 && gap < 100000 ? (gap + 1) * frameMs : 0, dt)); }
    }
    double trail = endMs - pcMs[n - 1]; if (trail > stall) { drops++; dropMax = Math.Max(dropMax, trail); }
    m["loss_pct"] = Num(100.0 * lost / (lost + n)); m["lost"] = lost; m["dropouts"] = drops; m["dropout_max_ms"] = Num(dropMax);
    return m;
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
  public Dictionary<string, string> Cfg, Act, Saved; public string MacNow; public double UpAt = XLab.NowMs, OffUntil = 0;
  public bool Mic; public int Applied;   // Mic = the S3 Sense (its power / USB are simulated)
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
    Boards[0].Mic = true;
  }
  XDemoBoard Make(string port, string model, string role, string mac) {
    var b = new XDemoBoard(); b.Lab = lab; b.World = this; b.Port = port; b.Model = model; b.RoleNow = role; b.MacNow = mac; b.FwNow = lab.FwExpected;
    b.Cfg = Parse(Defaults); b.Act = Parse(Defaults); b.Saved = Parse(Defaults);
    return b;
  }
  static Dictionary<string, string> Parse(string s) { var d = new Dictionary<string, string>(); foreach (string kv in s.Split(',')) { string[] p = kv.Split('='); d[p[0]] = p[1]; } return d; }
  public void Start() { running = true; th = new Thread(Loop); th.IsBackground = true; th.Start(); }
  public void Stop() { running = false; }
  XDemoBoard Tx { get { foreach (var b in Boards) if (b.RoleNow == "tx" && !Off(b)) return b; return null; } }
  XDemoBoard Rx { get { foreach (var b in Boards) if (b.RoleNow == "rx" && !Off(b)) return b; return null; } }
  bool Off(XDemoBoard b) { return XLab.NowMs < b.OffUntil || (b.Mic && !MicPowered); }

  // simulated bench: the mic's (regular) USB cable and the bench supply. Powered by the supply or by USB 5 V.
  // Visible on USB = USB in and powered.
  public volatile bool UsbOn = true, SupplyOn = true, Deaf = false;
  public bool MicPowered { get { return SupplyOn || UsbOn; } }
  public bool MicVisible { get { return UsbOn && MicPowered; } }
  bool wasPowered = true, wasVisible = true;
  void SimTick() {
    XDemoBoard m = Boards[0]; bool p = MicPowered, v = MicVisible;
    if (p && !wasPowered) { lock (l) { m.UpAt = XLab.NowMs; m.Cfg = new Dictionary<string, string>(m.Saved); m.Act = new Dictionary<string, string>(m.Saved); } }
    if (v != wasVisible) lab.DemoSetVisible(m, v);
    wasPowered = p; wasVisible = v;
  }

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
    if (b.Mic && Deaf && (p[0] == "set" || p[0] == "apply")) return;   // demo: a mic that drops config lines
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
        case "save": b.Saved = new Dictionary<string, string>(b.Cfg); b.Saved["sleep"] = "none"; Msg(b, "saved", relayed); break;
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
        SimTick();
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
  public bool Demo; public int HttpPort; public int SettleMs = 2000; public bool SettleForce; public int ConfirmMs = 8000;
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
    LoadNicks(); LoadSettings();
    AppDomain.CurrentDomain.UnhandledException += delegate(object s, UnhandledExceptionEventArgs e) {
      try { string m = Convert.ToString(e.ExceptionObject); Note("\u05e9\u05d2\u05d9\u05d0\u05d4 \u05e4\u05e0\u05d9\u05de\u05d9\u05ea: " + m.Split('\n')[0]); HostLog(m); } catch { }
    };
    if (Demo) {
      World = new XDemoWorld(this);
      lock (boards) foreach (var b in World.Boards) boards[b.Port] = b;
      World.Start();
    } else { scan = new Thread(ScanLoop); scan.IsBackground = true; scan.Start(); }
  }
  public void HostLog(string s) {
    try { lock (fileLock) File.AppendAllText(Path.Combine(ResultsDir, "host.log"), DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss", IC) + " " + s + "\r\n", new UTF8Encoding(false)); } catch { }
  }
  // demo: the simulated mic appears on / disappears from USB exactly like a real port would
  public void DemoSetVisible(XBoard b, bool visible) {
    lock (boards) { if (visible) boards[b.Port] = b; else boards.Remove(b.Port); }
    if (!visible) b.Sta = null;
  }
  // SerialPort.Close can hang on a yanked USB device: never inside lock(boards), on a throwaway thread (H7)
  static void CloseAsync(List<XBoard> l) {
    if (l.Count == 0) return;
    var t = new Thread(delegate() { foreach (var b in l) { try { b.Close(); } catch { } } }); t.IsBackground = true; t.Start();
  }
  void ScanLoop() {
    while (!shutdown) {
      try {
        List<string> ports = XSerialBoard.FindPorts(); var gone = new List<XBoard>();
        lock (boards) {
          foreach (string p in ports) if (!boards.ContainsKey(p) && !flashing.Contains(p)) { var b = new XSerialBoard(this, p); boards[p] = b; b.Start(); }
          foreach (string p in new List<string>(boards.Keys)) if (!ports.Contains(p) && !flashing.Contains(p)) { boards[p].Gone = true; gone.Add(boards[p]); boards.Remove(p); }
        }
        CloseAsync(gone);
      } catch (Exception e) { Note("scan: " + e.Message); }
      for (int i = 0; i < 20 && !shutdown; i++) Thread.Sleep(100);
    }
  }

  // ---- settings (results/settings.json) ----
  string SettingsFile { get { return Path.Combine(ResultsDir, "settings.json"); } }
  void LoadSettings() {
    // v0.3: no settings left (the cut-cable switch is gone). An old settings.json (cable: cut) is read and ignored.
  }
  public Dictionary<string, object> Settings() { return new Dictionary<string, object>(); }
  public string SetSettings(Dictionary<string, object> b) {
    try { lock (fileLock) File.WriteAllText(SettingsFile, XJson.Ser(Settings()), new UTF8Encoding(false)); } catch (Exception e) { return "\u05e9\u05de\u05d9\u05e8\u05ea \u05d4\u05d4\u05d2\u05d3\u05e8\u05d5\u05ea \u05e0\u05db\u05e9\u05dc\u05d4: " + e.Message; }
    return "";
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
    string lk = CurrentLink(); return lk == "usb" ? TxBoard() : RxBoard();   // no fallback to an arbitrary board (H4)
  }
  // where the mic is: on USB (a fresh tx-role board), linked through the dongle (peer connected / dongle gets audio), gone
  public bool MicOnUsb() { return TxBoard() != null; }
  public bool MicLinked() {
    XBoard r = RxBoard(); if (r == null) return false;
    return XJson.S(r.Sta, "peer") == "connected" || (DateTime.Now - r.LastAudioAt).TotalSeconds < 1.5;
  }
  public bool MicGone() { return !MicOnUsb() && !MicLinked(); }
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
    d["settings"] = Settings();
    if (Demo && World != null) { var sim = new Dictionary<string, object>(); sim["usb"] = World.UsbOn; sim["supply"] = World.SupplyOn; sim["deaf"] = World.Deaf; sim["micPowered"] = World.MicPowered; sim["micVisible"] = World.MicVisible; d["sim"] = sim; }
    else d["sim"] = null;
    return XJson.Ser(d);
  }

  public static readonly Dictionary<string, string> Units = new Dictionary<string, string> {
    { "level_dbfs", "dBFS" }, { "peak_dbfs", "dBFS" }, { "floor_dbfs", "dBFS" }, { "snr_db", "dB" }, { "thd_pct", "%" },
    { "dc", "LSB" }, { "clip", "samples" }, { "kbps", "kbps" }, { "loss_pct", "%" }, { "lost", "frames" }, { "frames", "frames" },
    { "dropouts", "count" }, { "dropout_max_ms", "ms" }, { "jitter_ms", "ms" }, { "rssi_avg", "dBm" }, { "rssi_min", "dBm" },
    { "rtt_ms", "ms" }, { "temp_c", "C" }, { "heap", "KB" }, { "latency_ms", "ms" }, { "fr", "dB re 1 kHz" }, { "seconds", "s" } };

  // ---- flash ----
  public string StartFlash(string port, string role) {
    if (role != "tx" && role != "rx") return "\u05ea\u05e4\u05e7\u05d9\u05d3 \u05dc\u05d0 \u05ea\u05e7\u05d9\u05df (tx \u05d0\u05d5 rx)";
    if (Flash != null && !Flash.Done) return "\u05e6\u05e8\u05d9\u05d1\u05d4 \u05d0\u05d7\u05e8\u05ea \u05db\u05d1\u05e8 \u05e8\u05e6\u05d4";
    XBoard b = ByPort(port); if (b == null) return "\u05d0\u05d9\u05df \u05dc\u05d5\u05d7 \u05d1-" + port;
    var fl = new XFlash(); fl.Port = port; fl.Role = role; Flash = fl;
    var th = new Thread(delegate() {
      try {
        if (Demo) { World.Flash((XDemoBoard)b, role, fl); fl.Ok = true; fl.Add("done"); return; }
        if (!Directory.Exists(BuildDir) || Directory.GetFiles(BuildDir, "*.bin").Length == 0) throw new Exception("\u05d4\u05e7\u05d5\u05e9\u05d7\u05d4 \u05e2\u05d5\u05d3 \u05dc\u05d0 \u05e0\u05d1\u05e0\u05ea\u05d4 - \u05d4\u05e8\u05e5 \u05d0\u05ea \u05d4\u05e7\u05d5\u05d1\u05e5 \u05e2\u05dd \u05d0\u05e4\u05e9\u05e8\u05d5\u05ea 1");
        lock (boards) { flashing.Add(port); b.Gone = true; boards.Remove(port); }
        b.Close();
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
        if (!pr.WaitForExit(240000)) { try { pr.Kill(); } catch { } throw new Exception("\u05d4\u05e6\u05e8\u05d9\u05d1\u05d4 \u05e0\u05ea\u05e7\u05e2\u05d4 (\u05e2\u05d1\u05e8 \u05d4\u05d6\u05de\u05df)"); }
        pr.WaitForExit();
        if (pr.ExitCode != 0) throw new Exception("\u05d4\u05e6\u05e8\u05d9\u05d1\u05d4 \u05e0\u05db\u05e9\u05dc\u05d4 (\u05e7\u05d5\u05d3 " + pr.ExitCode + ") - \u05d4\u05d7\u05d6\u05e7 BOOT, \u05e0\u05ea\u05e7 \u05d5\u05d7\u05d1\u05e8, \u05d5\u05e0\u05e1\u05d4 \u05e9\u05d5\u05d1");
        fl.Pct = 100; fl.Add("uploaded, waiting for the board to restart");
        lock (boards) flashing.Remove(port);
        XBoard nb = null;
        for (int i = 0; i < 100 && nb == null; i++) { Thread.Sleep(200); XBoard c = ByPort(port); if (c != null && c.Fresh) nb = c; }
        if (nb == null) throw new Exception("\u05d4\u05dc\u05d5\u05d7 \u05dc\u05d0 \u05d7\u05d6\u05e8 \u05d0\u05d7\u05e8\u05d9 \u05d4\u05e6\u05e8\u05d9\u05d1\u05d4 \u05d1-" + port + " - \u05dc\u05d7\u05e5 RESET");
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

  // ---- run engine: guided flow (spec 2026-12-07) ----
  //  per step: manual_sweep card -> each cards -> config (+ plug / confirm / unplug) -> settle -> measure -> input form
  //  the owner answers cards with /api/next, /api/retry, /api/skip; USB plug / unplug / radio link are detected
  public class XStop : Exception { }
  volatile bool stopReq; Thread runTh;
  public Dictionary<string, object> Run;     // the run.json object being written (lock(run) for every touch)
  public volatile string RunPhase = "", RunMsg = ""; public volatile int RunStep; double phaseEndsMs;
  static readonly Regex IdRx = new Regex(@"^[A-Za-z0-9_.\-]{1,80}$");
  public bool Running { get { Thread t = runTh; return t != null && t.IsAlive; } }
  Dictionary<string, object> guide; Dictionary<string, object> curSt;
  volatile int cardNo, cardOf, roundNo = 1, roundsN = 1, stepsN = 1, curStepIdx = -1;
  volatile bool nextReq, retryReq, skipReq, skipTestReq;
  static readonly string[] Waits = { "next", "mic_usb_on", "mic_usb_off", "mic_link", "mic_gone" };

  public static string TestMode(Dictionary<string, object> test) {
    string m = XJson.S(test, "mode"); if (m == "power" || m == "usb" || m == "radio") return m;
    return XJson.S(XJson.Sub(test, "params"), "link") == "usb" ? "usb" : "radio";   // old catalogs without mode
  }
  static bool Flag(Dictionary<string, object> d, string k) { object v; return d != null && d.TryGetValue(k, out v) && v is bool && (bool)v; }
  static List<Dictionary<string, object>> Cards(Dictionary<string, object> test, string key) {
    var l = new List<Dictionary<string, object>>(); object v;
    if (test != null && test.TryGetValue(key, out v) && v is object[]) foreach (object o in (object[])v) { var c = o as Dictionary<string, object>; if (c != null) l.Add(c); }
    return l;
  }
  static bool CardOn(Dictionary<string, object> c) { string cb = XJson.S(c, "cable"); return cb == "" || cb == "regular"; }   // v0.3: always a regular USB cable
  static string CfgVal(Dictionary<string, object> cfg, string k, string def) { return cfg != null && cfg.ContainsKey(k) && cfg[k] != null ? XJson.Val(cfg[k]) : def; }

  // before the run: refuse with a Hebrew reason (H5)
  public string Preflight(Dictionary<string, object> test) {
    string mode = TestMode(test);
    XBoard r = RxBoard();
    if (r == null) return "\u05d4\u05d3\u05d5\u05e0\u05d2\u05dc \u05dc\u05d0 \u05e0\u05de\u05e6\u05d0 \u05d1-USB. \u05d7\u05d1\u05e8 \u05d0\u05d5\u05ea\u05d5 (\u05d0\u05d5 \u05e6\u05e8\u05d5\u05d1 \u05d0\u05d5\u05ea\u05d5 \u05d1\u05dc\u05e9\u05d5\u05e0\u05d9\u05ea \u05dc\u05d5\u05d7\u05d5\u05ea \u05d5\u05e6\u05e8\u05d9\u05d1\u05d4) \u05d5\u05e0\u05e1\u05d4 \u05e9\u05d5\u05d1";
    if (r.Fw != FwExpected) return "\u05e7\u05d5\u05e9\u05d7\u05ea \u05d4\u05d3\u05d5\u05e0\u05d2\u05dc (" + r.Fw + ") \u05dc\u05d0 \u05de\u05e2\u05d5\u05d3\u05db\u05e0\u05ea (" + FwExpected + "). \u05e6\u05e8\u05d5\u05d1 \u05d0\u05d5\u05ea\u05d5 \u05de\u05d7\u05d3\u05e9";
    // a test whose prep cards ask to plug in / power the mic waits for it itself
    foreach (var c in Cards(test, "prep")) { string w = XJson.S(c, "wait"); if (CardOn(c) && (w == "mic_usb_on" || w == "mic_link")) return ""; }
    if (mode == "usb" && !MicOnUsb()) return "\u05d4\u05de\u05d9\u05e7\u05e8\u05d5\u05e4\u05d5\u05df \u05dc\u05d0 \u05e0\u05de\u05e6\u05d0 \u05d1-USB. \u05d7\u05d1\u05e8 \u05d0\u05d5\u05ea\u05d5 \u05d5\u05e0\u05e1\u05d4 \u05e9\u05d5\u05d1";
    if (mode == "radio" && !MicLinked() && !MicOnUsb()) return "\u05d4\u05de\u05d9\u05e7\u05e8\u05d5\u05e4\u05d5\u05df \u05dc\u05d0 \u05de\u05d7\u05d5\u05d1\u05e8 \u05d3\u05e8\u05da \u05d4\u05d3\u05d5\u05e0\u05d2\u05dc. \u05d4\u05d3\u05dc\u05e7 \u05d0\u05d5\u05ea\u05d5 \u05d5\u05d7\u05db\u05d4 \u05e9\u05d9\u05ea\u05d7\u05d1\u05e8";
    return "";
  }

  public string StartRun(string testId, double stepOverride) {
    if (Running) return "\u05d1\u05d3\u05d9\u05e7\u05d4 \u05db\u05d1\u05e8 \u05e8\u05e6\u05d4";
    if (!IdRx.IsMatch(testId ?? "")) return "\u05de\u05d6\u05d4\u05d4 \u05d1\u05d3\u05d9\u05e7\u05d4 \u05dc\u05d0 \u05ea\u05e7\u05d9\u05df";
    var test = FindTest(testId); if (test == null) return "\u05d1\u05d3\u05d9\u05e7\u05d4 \u05dc\u05d0 \u05e7\u05d9\u05d9\u05de\u05ea: " + testId;
    string pf = Preflight(test); if (pf != "") return pf;
    stopReq = false; nextReq = false; retryReq = false; skipReq = false; skipTestReq = false;
    DateTime now = DateTime.Now;
    string rel = now.ToString("yyyy-MM-dd", IC) + "/" + testId + "-" + now.ToString("HHmmss", IC);
    string dir = Path.Combine(ResultsDir, rel.Replace('/', Path.DirectorySeparatorChar));
    for (int i = 2; Directory.Exists(dir); i++) { rel = now.ToString("yyyy-MM-dd", IC) + "/" + testId + "-" + now.ToString("HHmmss", IC) + "-" + i; dir = Path.Combine(ResultsDir, rel.Replace('/', Path.DirectorySeparatorChar)); }
    Directory.CreateDirectory(dir);
    var run = new Dictionary<string, object>();
    run["id"] = rel; run["testId"] = testId; run["title"] = XJson.S(test, "title"); run["stage"] = test.ContainsKey("stage") ? test["stage"] : null;
    run["started"] = now.ToString("yyyy-MM-ddTHH:mm:ss", IC); run["ended"] = null; run["state"] = "running";
    run["mode"] = TestMode(test);
    run["params"] = test.ContainsKey("params") ? test["params"] : new Dictionary<string, object>();
    run["sweep"] = test.ContainsKey("sweep") ? test["sweep"] : null;
    run["manual_sweep"] = test.ContainsKey("manual_sweep") ? test["manual_sweep"] : null;
    run["signal"] = XJson.S(test, "signal");
    double stepS = XJson.D(test, "step_s"); if (double.IsNaN(stepS) || stepS <= 0) stepS = 10; if (stepOverride > 0) stepS = stepOverride;
    double rp = XJson.D(test, "repeat"); int rounds = double.IsNaN(rp) ? 1 : (int)Math.Max(1, Math.Min(20, rp));
    run["step_s"] = stepS; run["repeat"] = rounds; run["notes"] = ""; run["boards"] = BoardsInfo(); run["steps"] = new List<object>();
    guide = null; curSt = null; cardNo = 0; cardOf = 0; roundNo = 1; roundsN = rounds; curStepIdx = -1;
    Run = run; RunStep = 0; RunPhase = "start"; RunMsg = "";
    runTh = new Thread(delegate() { RunLoop(run, dir, test); }); runTh.IsBackground = true; runTh.Start();
    return "";
  }

  // POST /api/next {fields?}: advances a next / input / auto card (auto = manual override of a detection)
  public string Next(Dictionary<string, object> fields) {
    var run = Run; var g = guide;
    if (!Running || run == null || g == null) return "\u05d4\u05d1\u05d3\u05d9\u05e7\u05d4 \u05dc\u05d0 \u05de\u05de\u05ea\u05d9\u05e0\u05d4 \u05dc\u05dc\u05d7\u05d9\u05e6\u05d4";
    string kind = XJson.S(g, "kind");
    if (kind != "next" && kind != "input" && kind != "auto") return "\u05d4\u05d1\u05d3\u05d9\u05e7\u05d4 \u05dc\u05d0 \u05de\u05de\u05ea\u05d9\u05e0\u05d4 \u05dc\u05dc\u05d7\u05d9\u05e6\u05d4";
    if (kind == "input" && fields != null && fields.Count > 0 && curStepIdx >= 0) {
      string e = SaveStep(Convert.ToString(run["id"]), curStepIdx + 1, fields); if (e != "") return e;
    }
    nextReq = true; return "";
  }
  public bool Next() { return Next(null) == ""; }
  public string Retry() { var g = guide; if (!Running || g == null || XJson.S(g, "kind") != "error") return "\u05d0\u05d9\u05df \u05e9\u05d2\u05d9\u05d0\u05d4 \u05e9\u05de\u05de\u05ea\u05d9\u05e0\u05d4 \u05dc\u05ea\u05e9\u05d5\u05d1\u05d4"; retryReq = true; return ""; }
  public string Skip() { var g = guide; if (!Running || g == null || XJson.S(g, "kind") != "error") return "\u05d0\u05d9\u05df \u05e9\u05d2\u05d9\u05d0\u05d4 \u05e9\u05de\u05de\u05ea\u05d9\u05e0\u05d4 \u05dc\u05ea\u05e9\u05d5\u05d1\u05d4"; skipReq = true; return ""; }
  public void StopRun() { stopReq = true; Thread t = runTh; if (t != null) t.Join(5000); }
  // POST /api/skip-test {testId}: the running test ends as "skipped" (the board is put back like the normal finish:
  // plug back + defaults for power tests); a test that is not running gets a "skipped" run record of its own.
  // A second skip while the skipped test is still putting the board back cuts that short.
  public string SkipTest(string testId) {
    var cur = Run;
    if (Running && cur != null) {
      if (!string.IsNullOrEmpty(testId) && XJson.S(cur, "testId") != testId) return "\u05d1\u05d3\u05d9\u05e7\u05d4 \u05d0\u05d7\u05e8\u05ea \u05e8\u05e6\u05d4 \u05e2\u05db\u05e9\u05d9\u05d5";
      skipTestReq = true; stopReq = true; return "";
    }
    if (!IdRx.IsMatch(testId ?? "")) return "\u05de\u05d6\u05d4\u05d4 \u05d1\u05d3\u05d9\u05e7\u05d4 \u05dc\u05d0 \u05ea\u05e7\u05d9\u05df";
    var test = FindTest(testId); if (test == null) return "\u05d1\u05d3\u05d9\u05e7\u05d4 \u05dc\u05d0 \u05e7\u05d9\u05d9\u05de\u05ea: " + testId;
    DateTime now = DateTime.Now;
    string rel = now.ToString("yyyy-MM-dd", IC) + "/" + testId + "-" + now.ToString("HHmmss", IC);
    string dir = Path.Combine(ResultsDir, rel.Replace('/', Path.DirectorySeparatorChar));
    for (int i = 2; Directory.Exists(dir); i++) { rel = now.ToString("yyyy-MM-dd", IC) + "/" + testId + "-" + now.ToString("HHmmss", IC) + "-" + i; dir = Path.Combine(ResultsDir, rel.Replace('/', Path.DirectorySeparatorChar)); }
    Directory.CreateDirectory(dir);
    var run = new Dictionary<string, object>();
    run["id"] = rel; run["testId"] = testId; run["title"] = XJson.S(test, "title"); run["stage"] = test.ContainsKey("stage") ? test["stage"] : null;
    run["started"] = now.ToString("yyyy-MM-ddTHH:mm:ss", IC); run["ended"] = run["started"]; run["state"] = "skipped";
    run["mode"] = TestMode(test); run["params"] = test.ContainsKey("params") ? test["params"] : new Dictionary<string, object>();
    run["notes"] = ""; run["boards"] = BoardsInfo(); run["steps"] = new List<object>();
    SaveRun(run);
    return "";
  }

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
  bool Sleep(double ms) { double end = NowMs + ms; while (NowMs < end) { if (stopReq || shutdown) return false; Thread.Sleep(50); } return true; }
  public void SaveRun(Dictionary<string, object> run) {
    string dir = Path.Combine(ResultsDir, Convert.ToString(run["id"]).Replace('/', Path.DirectorySeparatorChar));
    string j; lock (run) j = XJson.Ser(run);
    lock (fileLock) File.WriteAllText(Path.Combine(dir, "run.json"), j, new UTF8Encoding(false));
  }

  // every step sends the full config (spec defaults + test params + sweep value): tests never inherit state
  public static readonly string DefaultCfg = "link=espnow,rate=16000,codec=pcm16,frame_ms=20,txpwr=20,cpu=240,gain=12,wifi_ps=none,ch=6,ble_phy=2m,stream=1,src=mic,radio=1,sleep=none,led=0";
  public static Dictionary<string, object> Defaults() {
    var d = new Dictionary<string, object>();
    foreach (string kv in DefaultCfg.Split(',')) { string[] p = kv.Split('='); int n; d[p[0]] = int.TryParse(p[1], out n) ? (object)n : p[1]; }
    return d;
  }

  // ---- guide cards ----
  void SetGuide(string kind, string text, string wait, List<string> fields, object val, string err) {
    var g = new Dictionary<string, object>();
    g["card"] = cardNo; g["of"] = Math.Max(cardOf, cardNo); g["kind"] = kind; g["text"] = (text ?? "").Replace("{value}", val == null ? "" : XJson.Val(val));
    g["wait"] = wait; g["fields"] = fields == null ? new List<string>() : fields; g["secsLeft"] = 0;
    g["step"] = RunStep; g["steps"] = stepsN; g["round"] = roundNo; g["rounds"] = roundsN; g["value"] = val; g["err"] = err ?? "";
    var run = Run; if (run != null) { lock (run) guide = g; } else guide = g;
  }
  bool AutoDone(string w) {
    switch (w) {
      case "mic_usb_on": return MicOnUsb();
      case "mic_usb_off": return !MicOnUsb();
      case "mic_link": return MicLinked();
      case "mic_gone": return MicGone();
    }
    return false;
  }
  // one instruction card; returns when the owner pressed next / saved the form, or the awaited event happened
  void Card(string kind, string text, string wait, List<string> fields, object val) {
    cardNo++; if (cardNo > cardOf) cardOf = cardNo;
    nextReq = false; SetGuide(kind, text, wait, fields, val, ""); RunPhase = "wait";
    while (true) {
      if (stopReq || shutdown) throw new XStop();
      if (nextReq) break;
      if (kind == "auto" && AutoDone(wait)) break;
      Thread.Sleep(80);
    }
    nextReq = false;
  }
  void CatalogCard(Dictionary<string, object> c, object val) {
    if (!CardOn(c)) return;
    string w = XJson.S(c, "wait"); if (Array.IndexOf(Waits, w) < 0) w = "next";
    Card(w == "next" ? "next" : "auto", XJson.S(c, "text"), w, null, val);
  }
  // what the owner hears / does while a step records (the old text always said "quiet room")
  static string RecText(string signal, string src) {
    switch (signal) {
      case "tone1k": return "\u05de\u05e7\u05dc\u05d9\u05d8. BB \u05de\u05e9\u05de\u05d9\u05e2 \u05d8\u05d5\u05df 1 kHz";
      case "sweep": return "\u05de\u05e7\u05dc\u05d9\u05d8. BB \u05de\u05e9\u05de\u05d9\u05e2 \u05e1\u05d5\u05d5\u05d9\u05e4 \u05ea\u05d3\u05e8\u05d9\u05dd";
      case "clicks": return "\u05de\u05e7\u05dc\u05d9\u05d8. BB \u05de\u05e9\u05de\u05d9\u05e2 \u05e7\u05dc\u05d9\u05e7\u05d9\u05dd";
      case "speech": return "\u05de\u05e7\u05dc\u05d9\u05d8. \u05d3\u05d1\u05e8 \u05e2\u05db\u05e9\u05d9\u05d5 \u05d0\u05dc {mic}";
    }
    return src == "tone" ? "\u05de\u05e7\u05dc\u05d9\u05d8 \u05d0\u05ea \u05d4\u05d8\u05d5\u05df \u05d4\u05e4\u05e0\u05d9\u05de\u05d9 \u05e9\u05dc {mic}" : "\u05de\u05e7\u05dc\u05d9\u05d8 - \u05e9\u05e7\u05d8 \u05d1\u05d7\u05d3\u05e8";
  }
  // a countdown card; samples (tx / rx status every 0.5 s) collected when a list is given
  void Countdown(double ms, string text, object val, List<Dictionary<string, object>> samples) {
    double end = NowMs + ms, nextS = 0; phaseEndsMs = end;
    SetGuide("countdown", text, "countdown", null, val, "");
    while (NowMs < end) {
      if (stopReq || shutdown) throw new XStop();
      if (samples != null && NowMs >= nextS) { nextS = NowMs + 500; var s = new Dictionary<string, object>(); XBoard rb = RxBoard(); s["rx"] = rb != null ? rb.Sta : null; s["tx"] = TxSta(); samples.Add(s); }
      Thread.Sleep(50);
    }
  }
  // error card: true = retry, false = skip (stop throws)
  bool ErrorCard(string err, object val) {
    retryReq = false; skipReq = false; RunPhase = "error";
    SetGuide("error", "\u05d1\u05d3\u05d5\u05e7 \u05e9{mic} \u05d3\u05d5\u05dc\u05e7 \u05d5\u05de\u05d7\u05d5\u05d1\u05e8, \u05d5\u05d0\u05d6 \u05e0\u05e1\u05d4 \u05e9\u05d5\u05d1, \u05d3\u05dc\u05d2 \u05e2\u05dc \u05d4\u05e6\u05e2\u05d3 \u05d0\u05d5 \u05e2\u05e6\u05d5\u05e8", "retry", null, val, err);
    while (!retryReq && !skipReq) { if (stopReq || shutdown) throw new XStop(); Thread.Sleep(50); }
    bool r = retryReq; retryReq = false; skipReq = false; return r;
  }

  // ---- config: send (H1 order), then confirm on the mic's own status (H2) ----
  string ConfigPhase(Dictionary<string, object> cfg, string mode, object val) {
    RunPhase = "config";
    if ((mode == "power" || mode == "usb") && !MicOnUsb()) Card("auto", "\u05d7\u05d1\u05e8 \u05d0\u05ea \u05d4-USB \u05dc-{mic}", "mic_usb_on", null, val);
    else if (mode == "radio" && !MicOnUsb() && !MicLinked()) Card("auto", "\u05d4\u05d3\u05dc\u05e7 \u05d0\u05ea {mic} \u05d5\u05d7\u05db\u05d4 \u05e9\u05d9\u05ea\u05d7\u05d1\u05e8 \u05dc{dongle}", "mic_link", null, val);
    RunPhase = "config"; phaseEndsMs = NowMs + ConfirmMs;
    SetGuide("countdown", "\u05e9\u05d5\u05dc\u05d7 \u05d4\u05d2\u05d3\u05e8\u05d5\u05ea \u05dc{mic} \u05d5\u05de\u05d7\u05db\u05d4 \u05dc\u05d0\u05d9\u05e9\u05d5\u05e8", "countdown", null, val, "");
    return SendConfig(cfg, mode == "power");
  }
  public string SendConfig(Dictionary<string, object> cfg, bool save) {
    string cur = CurrentLink(); string want = CfgVal(cfg, "link", cur);
    XBoard t = TxBoard(), r = RxBoard();
    if (t == null && r == null) return "\u05d0\u05d9\u05df \u05d7\u05d9\u05d1\u05d5\u05e8 \u05dc\u05de\u05d9\u05e7\u05e8\u05d5\u05e4\u05d5\u05df";
    if (t == null && !(r.RemoteFresh || MicLinked())) return "\u05d4\u05de\u05d9\u05e7\u05e8\u05d5\u05e4\u05d5\u05df \u05dc\u05d0 \u05de\u05d7\u05d5\u05d1\u05e8 (\u05dc\u05d0 \u05d1-USB \u05d5\u05dc\u05d0 \u05d3\u05e8\u05da \u05d4\u05d3\u05d5\u05e0\u05d2\u05dc)";
    Dictionary<string, object> before = t != null ? t.Sta : r.Remote;
    double appliedBefore = XJson.D(before, "applied");
    DateTime sentAt = DateTime.Now;
    if (t != null) {                       // mic on USB: everything direct, link last, one apply (+ save for power tests)
      foreach (var kv in cfg) if (kv.Key != "link") t.Send("set " + kv.Key + " " + XJson.Val(kv.Value));
      t.Send("set link " + want); t.Send("apply");
      if (save) t.Send("save");
    } else {                               // relayed (H1): all non-link lines, then link, then one apply; 5 ms apart
      foreach (var kv in cfg) if (kv.Key != "link") { r.Send("tx set " + kv.Key + " " + XJson.Val(kv.Value)); Thread.Sleep(5); }
      r.Send("tx set link " + want); Thread.Sleep(5);
      r.Send("tx apply");
    }
    if (r != null && want != "usb") {      // then the dongle follows: link / channel / BLE PHY
      r.Send("set link " + want);
      foreach (string k in new[] { "ch", "ble_phy" }) if (cfg.ContainsKey(k)) r.Send("set " + k + " " + XJson.Val(cfg[k]));
      r.Send("apply");
    }
    if (want != cur && !Sleep(1500)) throw new XStop();   // let the radio link come up
    return Confirm(cfg, sentAt, appliedBefore, want);
  }
  static bool CfgMatches(Dictionary<string, object> sta, Dictionary<string, object> cfg) {
    var c = XJson.Sub(sta, "cfg"); if (c == null) return false;
    foreach (var kv in cfg) {
      if (kv.Key == "sleep" || !c.ContainsKey(kv.Key)) continue;
      if (XJson.Val(c[kv.Key]) != XJson.Val(kv.Value)) return false;
    }
    return true;
  }
  string Confirm(Dictionary<string, object> cfg, DateTime sentAt, double appliedBefore, string want) {
    if (CfgVal(cfg, "sleep", "none") != "none") return "";            // the mic goes to sleep: nothing to read back
    if (TxBoard() == null && (CfgVal(cfg, "radio", "1") == "0" || want == "usb")) return "";   // relayed, and the radio / audio leaves the radio: cannot read back
    double end = NowMs + ConfirmMs;
    while (NowMs < end) {
      if (stopReq || shutdown) throw new XStop();
      XBoard t = TxBoard(), r = RxBoard(); Dictionary<string, object> sta = null; DateTime at = DateTime.MinValue;
      if (t != null) { sta = t.Sta; at = t.StaAt; } else if (r != null && r.Remote != null) { sta = r.Remote; at = r.RemoteAt; }
      if (sta != null && at > sentAt && CfgMatches(sta, cfg)) {
        double ap = XJson.D(sta, "applied");
        if (double.IsNaN(ap) || ap == 1 || (!double.IsNaN(appliedBefore) && ap > appliedBefore)) return "";
      }
      Thread.Sleep(100);
    }
    return "\u05d4\u05d4\u05d2\u05d3\u05e8\u05d4 \u05dc\u05d0 \u05d0\u05d5\u05e9\u05e8\u05d4 \u05e2\u05dc \u05d9\u05d3\u05d9 \u05d4\u05de\u05d9\u05e7\u05e8\u05d5\u05e4\u05d5\u05df";
  }

  void RunLoop(Dictionary<string, object> run, string dir, Dictionary<string, object> test) {
    var steps = (List<object>)run["steps"];
    string mode = TestMode(test);
    try {
      var pars = run["params"] as Dictionary<string, object> ?? new Dictionary<string, object>();
      var sweep = run["sweep"] as Dictionary<string, object>;
      var values = new List<object>(); string skey = null;
      if (sweep != null && sweep.ContainsKey("values") && sweep["values"] is object[]) { skey = XJson.S(sweep, "key"); values.AddRange((object[])sweep["values"]); }
      if (values.Count == 0) { skey = null; values.Add(null); }
      var ms = run["manual_sweep"] as Dictionary<string, object>; string mkey = null; var mvals = new List<object>();
      if (ms != null && ms.ContainsKey("values") && ms["values"] is object[] && Array.IndexOf(ManualKeys, XJson.S(ms, "field")) >= 0) { mkey = XJson.S(ms, "field"); mvals.AddRange((object[])ms["values"]); }
      if (mvals.Count == 0) { mkey = null; mvals.Add(null); }
      var prep = Cards(test, "prep"); var each = Cards(test, "each"); var finish = Cards(test, "finish");
      var manual = new List<string>(); object mo;
      if (test.TryGetValue("manual", out mo) && mo is object[]) foreach (object o in (object[])mo) { string f = Convert.ToString(o, IC); if (Array.IndexOf(ManualKeys, f) >= 0) manual.Add(f); }
      bool record = !(test.ContainsKey("record") && test["record"] is bool && !(bool)test["record"]);
      double settleS = XJson.D(test, "settle_s"); double settleMs = SettleForce || double.IsNaN(settleS) ? SettleMs : settleS * 1000;
      string signal = XJson.S(run, "signal"); double stepS = Convert.ToDouble(run["step_s"], IC);
      int total = mvals.Count * values.Count, rounds = roundsN; stepsN = total;
      int on = 0; foreach (var c in prep) if (CardOn(c)) on++;
      int eachOn = 0; foreach (var c in each) if (CardOn(c)) eachOn++;
      int finOn = 0; foreach (var c in finish) if (CardOn(c)) finOn++;
      bool plugs = mode == "power";
      cardOf = on + rounds * (total * (eachOn + (manual.Count > 0 ? 1 : 0) + (plugs ? 2 : 0)) + (mkey != null && eachOn == 0 ? mvals.Count : 0)) + finOn + (plugs ? 1 : 0);

      // radio test with the mic still on USB: put it on the test's radio link (and save) before the prep cards
      // ask to unplug it, otherwise it would wake up on its old link (e.g. usb) and never join the dongle
      if (mode == "radio" && MicOnUsb()) {
        var c0 = Defaults(); foreach (var kv in pars) c0[kv.Key] = kv.Value; if (skey != null) c0[skey] = values[0];
        RunPhase = "config"; phaseEndsMs = NowMs + ConfirmMs;
        SetGuide("countdown", "\u05e9\u05d5\u05dc\u05d7 \u05d4\u05d2\u05d3\u05e8\u05d5\u05ea \u05dc{mic} \u05d5\u05de\u05d7\u05db\u05d4 \u05dc\u05d0\u05d9\u05e9\u05d5\u05e8", "countdown", null, null, "");
        string e0 = SendConfig(c0, true); if (e0 != "") Note(e0);
      }
      foreach (var c in prep) CatalogCard(c, null);
      for (int rd = 1; rd <= rounds; rd++) {
        roundNo = rd;
        for (int i = 0; i < total; i++) {
          int mi = i / values.Count, si = i % values.Count;
          RunStep = i + 1;
          object val = skey != null ? values[si] : mvals[mi];
          if (mkey != null && si == 0) {     // hand-set condition: the owner sets it, then presses next
            if (Demo && mkey == "distance_m") { double dm; if (double.TryParse(XJson.Val(mvals[mi]), NumberStyles.Float, IC, out dm)) World.DistanceM = dm; }
            string txt = XJson.S(ms, "text"); if (txt == "") txt = "\u05db\u05d5\u05d5\u05df " + mkey + " \u05dc-{value} \u05d5\u05dc\u05d7\u05e5 \u05d4\u05de\u05e9\u05da";
            RunMsg = mkey + " = " + XJson.Val(mvals[mi]);
            if (eachOn == 0 || XJson.S(ms, "text") != "") Card("next", txt, "next", null, mvals[mi]);   // the each cards already say what to set ({value})
          }
          foreach (var c in each) CatalogCard(c, val);
          RunMsg = "";   // the hand-set value stays in msg while its each cards show
          var cfg = Defaults();
          foreach (var kv in pars) cfg[kv.Key] = kv.Value;
          if (skey != null) cfg[skey] = values[si];
          var st = new Dictionary<string, object>();
          st["key"] = skey; st["value"] = values[si]; st["round"] = rd;
          st["manualKey"] = mkey; st["manualValue"] = mvals[mi]; st["cfg"] = cfg; st["wav"] = null; st["rate"] = null;
          st["metrics"] = null; st["manual"] = new Dictionary<string, object>(); if (mkey != null) ((Dictionary<string, object>)st["manual"])[mkey] = mvals[mi];
          st["time"] = DateTime.Now.ToString("yyyy-MM-ddTHH:mm:ss", IC); st["err"] = ""; st["warn"] = "";
          st["link"] = CfgVal(cfg, "link", CurrentLink());
          if (CfgVal(cfg, "radio", "1") == "0" && mode == "radio" && !MicOnUsb())
            st["warn"] = "radio 0 \u05e0\u05e9\u05dc\u05d7 \u05d3\u05e8\u05da \u05d4\u05e8\u05d3\u05d9\u05d5: \u05d4\u05de\u05d9\u05e7\u05e8\u05d5\u05e4\u05d5\u05df \u05de\u05d7\u05d6\u05d9\u05e8 \u05d0\u05ea \u05d4\u05e8\u05d3\u05d9\u05d5 \u05d0\u05d7\u05e8\u05d9 10 \u05e9\u05e0\u05d9\u05d5\u05ea. \u05d7\u05d1\u05e8 \u05d0\u05ea \u05d4\u05de\u05d9\u05e7\u05e8\u05d5\u05e4\u05d5\u05df \u05d1-USB \u05dc\u05e6\u05e2\u05d3 \u05d4\u05d6\u05d4";
          lock (run) { st["n"] = steps.Count + 1; steps.Add(st); curStepIdx = steps.Count - 1; curSt = st; }

          // config, confirmed; error card -> retry / skip / stop
          string err;
          while (true) {
            err = ConfigPhase(cfg, mode, val);
            if (err == "") break;
            if (!ErrorCard(err, val)) break;
          }
          if (err != "") { lock (run) st["err"] = err; SaveRun(run); continue; }
          if (mode == "power") Card("auto", "\u05e0\u05ea\u05e7 \u05d0\u05ea \u05d4-USB \u05de{mic}", "mic_usb_off", null, val);

          RunPhase = "settle"; Countdown(settleMs, "\u05de\u05de\u05ea\u05d9\u05df \u05e9\u05d4\u05de\u05d3\u05d9\u05d3\u05d4 \u05ea\u05ea\u05d9\u05d9\u05e6\u05d1", val, null);

          // measure
          bool audioExp = record && CfgVal(cfg, "stream", "1") != "0" && !(CfgVal(cfg, "radio", "1") == "0" && CfgVal(cfg, "link", "") != "usb");
          XBoard ab = record ? AudioBoard() : null;
          if (audioExp && ab == null) { lock (run) st["err"] = "\u05d0\u05d9\u05df \u05dc\u05d5\u05d7 \u05e9\u05de\u05e7\u05d1\u05dc \u05d0\u05d5\u05d3\u05d9\u05d5"; SaveRun(run); continue; }
          string src = CfgVal(cfg, "src", XJson.S(XJson.Sub(TxSta(), "cfg"), "src"));
          var samples = new List<Dictionary<string, object>>();
          XRec rec = ab != null ? ab.StartRec() : new XRec();
          SoundPlayer sp = null; double playAt = NowMs;
          RunPhase = record ? "record" : "measure";
          try {
            if (ab != null) { playAt = NowMs; sp = Play(signal, stepS); }
            Countdown(stepS * 1000, record ? RecText(signal, src) : !(manual.Contains("mA_avg") || manual.Contains("uA_sleep")) ? "\u05de\u05d5\u05d3\u05d3" : "\u05e7\u05e8\u05d0 \u05e2\u05db\u05e9\u05d9\u05d5 \u05d0\u05ea \u05de\u05d5\u05dc\u05d8\u05d9\u05de\u05d8\u05e8 A", val, samples);
          } finally {
            if (ab != null) ab.StopRec(rec); else rec.EndMs = NowMs;
            if (sp != null) { try { sp.Stop(); sp.Dispose(); } catch { } }
            if (Demo) World.PcSignal = "none";
          }
          RunPhase = "analyse";
          short[] pcm; lock (rec) pcm = rec.Pcm.ToArray();
          int rate = rec.Rate > 0 ? rec.Rate : (ab != null ? ab.Rate : 16000);
          var met = Metrics(rec, pcm, rate, src == "tone" ? "tone" : src == "silence" ? "silence" : signal, samples, playAt, cfg);
          if (!audioExp) foreach (string k in new[] { "loss_pct", "lost", "dropouts", "dropout_max_ms", "kbps", "jitter_ms", "latency_ms" }) met[k] = null;
          string wav = null;
          if (ab != null) { wav = "step-" + st["n"] + ".wav"; XWav.Write(Path.Combine(dir, wav), pcm, rate); }
          lock (run) {
            st["wav"] = wav; st["rate"] = ab != null ? (object)rate : null; st["board"] = ab != null ? ab.Port : null; st["metrics"] = met;
            if (audioExp && pcm.Length == 0) st["err"] = "\u05dc\u05d0 \u05d4\u05d2\u05d9\u05e2 \u05d0\u05d5\u05d3\u05d9\u05d5";      // H10: only when audio was expected
          }
          SaveRun(run);
          if (manual.Count > 0) Card("input", manual.Count == 1 && manual[0] == "notes" ? "\u05d4\u05e2\u05e8\u05d4 \u05e2\u05dc \u05d4\u05e6\u05e2\u05d3, \u05d0\u05dd \u05d9\u05e9 (\u05dc\u05d0 \u05d7\u05d5\u05d1\u05d4)" : "\u05e8\u05e9\u05d5\u05dd \u05d0\u05ea \u05d4\u05e7\u05e8\u05d9\u05d0\u05d5\u05ea \u05e9\u05dc \u05d4\u05e6\u05e2\u05d3 \u05d5\u05e9\u05de\u05d5\u05e8", "input", manual, val);
          SaveRun(run);
        }
      }
      foreach (var c in finish) CatalogCard(c, null);
      if (mode == "power" && !MicOnUsb()) Card("auto", "\u05d7\u05d1\u05e8 \u05d1\u05d7\u05d6\u05e8\u05d4 \u05d0\u05ea \u05d4-USB \u05dc{mic}", "mic_usb_on", null, null);
      if (mode == "power") {                // restore defaults (radio 1, stream 1, ...) + save
        RunPhase = "restore"; phaseEndsMs = NowMs + ConfirmMs;
        SetGuide("countdown", "\u05de\u05d7\u05d6\u05d9\u05e8 \u05d0\u05ea {mic} \u05dc\u05d4\u05d2\u05d3\u05e8\u05d5\u05ea \u05d4\u05e8\u05d2\u05d9\u05dc\u05d5\u05ea", "countdown", null, null, "");
        string e = SendConfig(Defaults(), true); if (e != "") Note("\u05e9\u05d7\u05d6\u05d5\u05e8 \u05d1\u05e8\u05d9\u05e8\u05ea \u05de\u05d7\u05d3\u05dc: " + e);
      }
      int ok = 0; lock (run) foreach (object o in steps) if (XJson.S(o as Dictionary<string, object>, "err") == "") ok++;
      lock (run) run["state"] = steps.Count > 0 && ok == 0 ? "failed" : "done";
    } catch (XStop) {
      if (skipTestReq && !shutdown) {
        // skipped: a step that measured nothing is dropped, finished steps stay; then the board goes back to normal
        lock (run) { var s = curSt; if (s != null && s["metrics"] == null && steps.Contains(s)) steps.Remove(s); curSt = null; curStepIdx = -1; }
        SaveRun(run);
        stopReq = false; skipTestReq = false;
        try {
          if (mode == "power") {
            RunStep = 0;
            if (!MicOnUsb()) Card("auto", "\u05d7\u05d1\u05e8 \u05d1\u05d7\u05d6\u05e8\u05d4 \u05d0\u05ea \u05d4-USB \u05dc{mic}", "mic_usb_on", null, null);
            RunPhase = "restore"; phaseEndsMs = NowMs + ConfirmMs;
            SetGuide("countdown", "\u05de\u05d7\u05d6\u05d9\u05e8 \u05d0\u05ea {mic} \u05dc\u05d4\u05d2\u05d3\u05e8\u05d5\u05ea \u05d4\u05e8\u05d2\u05d9\u05dc\u05d5\u05ea", "countdown", null, null, "");
            string e = SendConfig(Defaults(), true); if (e != "") Note("\u05e9\u05d7\u05d6\u05d5\u05e8 \u05d1\u05e8\u05d9\u05e8\u05ea \u05de\u05d7\u05d3\u05dc: " + e);
          }
        } catch (Exception) { }   // a second skip / stop cuts the restore short
        lock (run) run["state"] = "skipped";
      } else
      lock (run) { run["state"] = "stopped"; var s = curSt; if (s != null && XJson.S(s, "err") == "") s["err"] = "\u05e0\u05e2\u05e6\u05e8"; }
    } catch (Exception e) { lock (run) { run["state"] = "error"; run["err"] = e.Message; } RunMsg = e.Message; HostLog("run: " + e); }
    finally {
      if (Demo && World != null) World.PcSignal = "none";
      lock (run) { run["ended"] = DateTime.Now.ToString("yyyy-MM-ddTHH:mm:ss", IC); guide = null; }
      RunPhase = "";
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
    double frameMs = XJson.D(cfg, "frame_ms");
    if (double.IsNaN(frameMs) || frameMs <= 0) frameMs = fr.Count > 0 && fr[0].Rate > 0 && offs.Count > 1 ? (offs[1] - offs[0]) * 1000.0 / fr[0].Rate : 20;
    var iat = new List<double>(); var rs = new List<double>(); var seqs = new List<long>(); var times = new List<double>();
    for (int i = 0; i < fr.Count; i++) {
      if (fr[i].Rssi != 0) rs.Add(fr[i].Rssi);
      seqs.Add(fr[i].Seq); times.Add(fr[i].PcMs);
      if (i > 0) iat.Add(fr[i].PcMs - fr[i - 1].PcMs);
    }
    foreach (var kv in XAnalysis.LossStats(seqs, times, rec.StartMs, double.IsNaN(rec.EndMs) ? NowMs : rec.EndMs, frameMs)) m[kv.Key] = kv.Value;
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
    m["temp_c"] = XAnalysis.Num(Avg(temp)); m["heap"] = XAnalysis.Num(Min(heap) / 1024.0);   // KB (H13)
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
    double left = Math.Max(0, Math.Round((phaseEndsMs - NowMs) / 1000, 1));
    lock (run) {
      d["id"] = run["id"]; d["testId"] = run["testId"]; d["title"] = run["title"]; d["state"] = run["state"];
      d["mode"] = run.ContainsKey("mode") ? run["mode"] : null;
      d["step"] = RunStep; d["steps"] = stepsN; d["round"] = roundNo; d["rounds"] = roundsN;
      d["phase"] = RunPhase; d["secsLeft"] = RunPhase == "settle" || RunPhase == "record" || RunPhase == "measure" || RunPhase == "config" ? left : 0;
      d["msg"] = RunMsg;
      Dictionary<string, object> g = null;
      if (guide != null) { g = new Dictionary<string, object>(guide); if (XJson.S(g, "kind") == "countdown") g["secsLeft"] = left; }
      d["guide"] = g;
    }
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
    var run = LoadRun(id); if (run == null) return "\u05e8\u05d9\u05e6\u05d4 \u05dc\u05d0 \u05e7\u05d9\u05d9\u05de\u05ea";
    if (fields == null) return "\u05d0\u05d9\u05df \u05e9\u05d3\u05d5\u05ea \u05dc\u05e9\u05de\u05d9\u05e8\u05d4";
    lock (run) {
      if (step == 0) { if (fields.ContainsKey("notes")) run["notes"] = Convert.ToString(fields["notes"]); }
      else {
        var steps = run["steps"] as IList; if (steps == null || step < 1 || step > steps.Count) return "\u05e6\u05e2\u05d3 \u05dc\u05d0 \u05ea\u05e7\u05d9\u05df";
        var st = (Dictionary<string, object>)steps[step - 1];
        var man = st["manual"] as Dictionary<string, object>; if (man == null) { man = new Dictionary<string, object>(); st["manual"] = man; }
        foreach (var kv in fields) {
          if (Array.IndexOf(ManualKeys, kv.Key) < 0) return "\u05e9\u05d3\u05d4 \u05dc\u05d0 \u05de\u05d5\u05db\u05e8: " + kv.Key;
          object v = kv.Value; string sv = Convert.ToString(v, IC);
          if (sv != null && sv.Length > 2000) return "\u05e2\u05e8\u05da \u05d0\u05e8\u05d5\u05da \u05de\u05d3\u05d9";
          if (kv.Key == "rating") { double r; if (sv != "" && (!double.TryParse(sv, NumberStyles.Float, IC, out r) || r < 1 || r > 5)) return "\u05d3\u05d9\u05e8\u05d5\u05d2 \u05d7\u05d9\u05d9\u05d1 \u05dc\u05d4\u05d9\u05d5\u05ea 1 \u05e2\u05d3 5"; }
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
    var cols = new List<string> { "run", "test", "stage", "title", "status", "time", "tx_board", "rx_board", "step", "round", "sweep_key", "sweep_value", "link", "config" };
    cols.AddRange(MetricCols); foreach (int f in XAnalysis.FrPoints) cols.Add("fr_" + f);
    cols.AddRange(ManualKeys); cols.Add("run_notes"); cols.Add("wav"); cols.Add("error");
    sb.Append(string.Join(",", cols)).Append("\r\n");
    foreach (object o in AllRuns()) {
      var r = (Dictionary<string, object>)o; var bi = XJson.Sub(r, "boards");
      var tx = XJson.Sub(bi, "tx"); var rx = XJson.Sub(bi, "rx");
      string txn = tx == null ? "" : (XJson.S(tx, "nick").Length > 0 ? XJson.S(tx, "nick") : XJson.S(tx, "mac"));
      string rxn = rx == null ? "" : (XJson.S(rx, "nick").Length > 0 ? XJson.S(rx, "nick") : XJson.S(rx, "mac"));
      var steps = r.ContainsKey("steps") ? r["steps"] as IList : null; if (steps == null) continue;
      string rstate = XJson.S(r, "state");
      if (steps.Count == 0) {                // a test skipped before it measured anything: one row, status skipped
        if (rstate != "skipped") continue;
        var row0 = new List<string> { Csv(r["id"]), Csv(r["testId"]), Csv(r.ContainsKey("stage") ? r["stage"] : null), Csv(r["title"]), "skipped", Csv(r["started"]), Csv(txn), Csv(rxn) };
        while (row0.Count < cols.Count) row0.Add("");
        sb.Append(string.Join(",", row0)).Append("\r\n"); continue;
      }
      foreach (object so in steps) {
        var st = (Dictionary<string, object>)so;
        string serr = XJson.S(st, "err");
        string status = rstate == "skipped" ? "skipped" : serr == "" ? "ok" : rstate == "stopped" && serr == "\u05e0\u05e2\u05e6\u05e8" ? "stopped" : "failed"; var m = XJson.Sub(st, "metrics"); var man = XJson.Sub(st, "manual"); var cfg = XJson.Sub(st, "cfg");
        var row = new List<string>();
        row.Add(Csv(r["id"])); row.Add(Csv(r["testId"])); row.Add(Csv(r.ContainsKey("stage") ? r["stage"] : null)); row.Add(Csv(r["title"])); row.Add(status);
        row.Add(Csv(st.ContainsKey("time") ? st["time"] : r["started"])); row.Add(Csv(txn)); row.Add(Csv(rxn));
        row.Add(Csv(st["n"])); row.Add(Csv(st.ContainsKey("round") ? st["round"] : 1)); row.Add(Csv(st.ContainsKey("key") ? st["key"] : null)); row.Add(Csv(st.ContainsKey("value") ? st["value"] : null));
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
    XBoard b = AudioBoard(); if (b == null) return "\u05d0\u05d9\u05df \u05dc\u05d5\u05d7 \u05e9\u05de\u05e7\u05d1\u05dc \u05d0\u05d5\u05d3\u05d9\u05d5";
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
    var txs = TxSta(); string src = XJson.S(XJson.Sub(txs, "cfg"), "src");
    double fms = XJson.D(XJson.Sub(txs, "cfg"), "frame_ms"); if (double.IsNaN(fms) || fms <= 0) fms = 20;   // real frame length (H11)
    int off = 0; foreach (var f in b.RecentFrames(10000)) { rec.Frames.Add(f); rec.Offsets.Add(off); off += (int)(b.Rate * fms / 1000); }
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
      if (blen > 1 << 20) { Err(ns, "413 Too Large", "\u05d2\u05d5\u05e3 \u05d4\u05d1\u05e7\u05e9\u05d4 \u05d2\u05d3\u05d5\u05dc \u05de\u05d3\u05d9"); return; }
      byte[] body = new byte[blen]; int got = 0;
      while (got < blen) { int n = ns.Read(body, got, blen - got); if (n <= 0) break; got += n; }
      // H14: only this machine's own pages (Host 127.0.0.1 / localhost), POST only as JSON (no cross-site form posts)
      Match hm = Regex.Match(head, @"(?im)^host:[ \t]*([^\r\n]*)");
      string host = hm.Success ? hm.Groups[1].Value.Trim().ToLowerInvariant() : "";
      int hc = host.LastIndexOf(':'); if (hc > 0 && !host.EndsWith("]")) host = host.Substring(0, hc);
      if (host != "127.0.0.1" && host != "localhost") { Err(ns, "403 Forbidden", "\u05db\u05ea\u05d5\u05d1\u05ea Host \u05dc\u05d0 \u05de\u05d5\u05e8\u05e9\u05d9\u05ea"); return; }
      if (method == "POST" && !Regex.IsMatch(head, @"(?im)^content-type:[ \t]*application/json")) { Err(ns, "415 Unsupported Media Type", "\u05e0\u05d3\u05e8\u05e9 Content-Type: application/json"); return; }
      var js = blen > 0 ? XJson.Obj(Encoding.UTF8.GetString(body, 0, got)) : null;
      if (method == "POST" && blen > 0 && js == null) { Err(ns, "400 Bad Request", "\u05d2\u05d5\u05e3 \u05d4\u05d1\u05e7\u05e9\u05d4 \u05d7\u05d9\u05d9\u05d1 \u05dc\u05d4\u05d9\u05d5\u05ea \u05d0\u05d5\u05d1\u05d9\u05d9\u05e7\u05d8 JSON"); return; }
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
        if (p == null) { Err(ns, "404 Not Found", "\u05e7\u05d5\u05d1\u05e5 \u05d4\u05e9\u05de\u05e2 \u05dc\u05d0 \u05e0\u05de\u05e6\u05d0"); return; }
        Send(ns, "200 OK", "audio/wav", File.ReadAllBytes(p), null); return;
      }
      case "/api/export.csv":
        Send(ns, "200 OK", "text/csv; charset=utf-8", lab.ExportCsv(), "Content-Disposition: attachment; filename=\"xiao-audio-lab-" + DateTime.Now.ToString("yyyy-MM-dd") + ".csv\"\r\n"); return;
      case "/api/live/pcm": {
        string s; long since = 0; if (q.TryGetValue("since", out s)) long.TryParse(s, out since);
        Json(ns, lab.LivePcm(since)); return;
      }
      case "/api/quit": lab.QuitRequested = true; Json(ns, Ok(null)); return;
      case "/api/settings":
        if (post) { string se = lab.SetSettings(b); if (se != "") { Json(ns, Ok(se)); return; } }
        { var sd = lab.Settings(); sd["ok"] = true; Json(ns, XJson.Ser(sd)); } return;
    }
    if (!post) { Err(ns, "404 Not Found", "\u05e0\u05ea\u05d9\u05d1 \u05dc\u05d0 \u05de\u05d5\u05db\u05e8: " + path); return; }
    switch (path) {
      case "/api/cmd": {
        string port = XJson.S(b, "port"), line = XJson.S(b, "line").Trim();
        XBoard bd = lab.ByPort(port);
        if (bd == null) { Json(ns, Ok("\u05d0\u05d9\u05df \u05dc\u05d5\u05d7 \u05d1-" + port)); return; }
        if (!CmdRx.IsMatch(line)) { Json(ns, Ok("\u05e4\u05e7\u05d5\u05d3\u05d4 \u05dc\u05d0 \u05ea\u05e7\u05d9\u05e0\u05d4")); return; }
        bd.Log("> " + line);
        Json(ns, Ok(bd.Send(line) ? null : "\u05d4\u05e9\u05dc\u05d9\u05d7\u05d4 \u05dc\u05dc\u05d5\u05d7 \u05e0\u05db\u05e9\u05dc\u05d4")); return;
      }
      case "/api/nick": Json(ns, Ok(lab.SetNick(XJson.S(b, "mac"), XJson.S(b, "nick")) ? null : "\u05db\u05ea\u05d5\u05d1\u05ea MAC \u05dc\u05d0 \u05ea\u05e7\u05d9\u05e0\u05d4")); return;
      case "/api/flash": Json(ns, Ok(lab.StartFlash(XJson.S(b, "port"), XJson.S(b, "role")))); return;
      case "/api/run": {
        double so = XJson.D(b, "stepS");
        string e = lab.StartRun(XJson.S(b, "testId"), double.IsNaN(so) ? 0 : Math.Min(600, so));
        Json(ns, e == "" ? "{\"ok\":true,\"runId\":\"" + Esc(Convert.ToString(lab.Run["id"])) + "\"}" : Ok(e)); return;
      }
      case "/api/stop": lab.StopRun(); Json(ns, Ok(null)); return;
      case "/api/next": Json(ns, Ok(lab.Next(XJson.Sub(b, "fields")))); return;
      case "/api/retry": Json(ns, Ok(lab.Retry())); return;
      case "/api/skip": Json(ns, Ok(lab.Skip())); return;
      case "/api/skip-test": Json(ns, Ok(lab.SkipTest(XJson.S(b, "testId")))); return;
      case "/api/demo/usb": case "/api/demo/supply": case "/api/demo/deaf": {
        if (!lab.Demo || lab.World == null) { Json(ns, Ok("\u05e8\u05e7 \u05d1\u05de\u05e6\u05d1 \u05d4\u05d3\u05d2\u05de\u05d4")); return; }
        object ov2; bool on2 = b.TryGetValue("on", out ov2) && ov2 is bool && (bool)ov2;
        if (path == "/api/demo/usb") lab.World.UsbOn = on2; else if (path == "/api/demo/supply") lab.World.SupplyOn = on2; else lab.World.Deaf = on2;
        Json(ns, Ok(null)); return;
      }
      case "/api/step": {
        double st = XJson.D(b, "step");
        Json(ns, Ok(lab.SaveStep(XJson.S(b, "runId"), double.IsNaN(st) ? -1 : (int)st, XJson.Sub(b, "fields")))); return;
      }
      case "/api/done": {
        object dv; bool done = b.TryGetValue("done", out dv) && dv is bool && (bool)dv;
        Json(ns, Ok(lab.SetDone(XJson.S(b, "testId"), done) ? null : "\u05de\u05d6\u05d4\u05d4 \u05d1\u05d3\u05d9\u05e7\u05d4 \u05dc\u05d0 \u05ea\u05e7\u05d9\u05df")); return;
      }
      case "/api/live/rec": {
        object ov; bool on = b.TryGetValue("on", out ov) && ov is bool && (bool)ov;
        if (on) Json(ns, Ok(lab.StartLiveRec()));
        else { string f = lab.StopLiveRec(); Json(ns, "{\"ok\":true,\"file\":" + XJson.Ser(f) + "}"); }
        return;
      }
      case "/api/live/snapshot": {
        string id = lab.Snapshot(XJson.S(b, "notes"));
        Json(ns, id == null ? Ok("\u05d0\u05d9\u05df \u05dc\u05d5\u05d7 \u05e9\u05de\u05e7\u05d1\u05dc \u05d0\u05d5\u05d3\u05d9\u05d5") : "{\"ok\":true,\"runId\":" + XJson.Ser(id) + "}"); return;
      }
    }
    Err(ns, "404 Not Found", "\u05e0\u05ea\u05d9\u05d1 \u05dc\u05d0 \u05de\u05d5\u05db\u05e8: " + path);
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
CjxsaW5rIHJlbD0iaWNvbiIgaHJlZj0iZGF0YTosIj4KPHN0eWxlPgovKiB2MC4zIGxvb2s6IGdy
YXBoaXRlIG5ldXRyYWxzLCBvbmUgYW1iZXIgYWNjZW50ICh0aGUgYmVuY2ggc3VwcGx5IGRpc3Bs
YXkpLCBib2FyZCBzdGlja2VycyByZWQgLyBibHVlICovCjpyb290ey0tYmc6IzE0MTQxNTstLXNp
ZGU6IzBmMGYxMDstLXBhOiMxOTE5MWI7LS1wYTI6IzIwMjAyMjstLXJzOiMyMzIzMjU7LS1sbjpy
Z2JhKDIzNywyMzcsMjM3LC4wOCk7LS1sbjI6cmdiYSgyMzcsMjM3LDIzNywuMTUpOwogIC0tdHg6
I2VkZWRlZDstLXR4MjojYTFhMWE2Oy0tbXU6Izg1ODU4YjstLWhpOiNlZGVkZWQ7LS1hYzojZTNh
MjNiOy0tYWNkOiMyYTIyMTc7LS1vazojNGNjMzhhOy0tYmFkOiNlNTQ4NGQ7LS13YTojZDliNDVh
OwogIC0tbWljOiNmZjdiN2I7LS1kbmc6Izc5YjFmZjstLXI6OHB4Oy0tZWFzZTpjdWJpYy1iZXpp
ZXIoLjIsLjcsLjIsMSl9Cip7Ym94LXNpemluZzpib3JkZXItYm94O3Njcm9sbGJhci13aWR0aDpu
b25lOy1tcy1vdmVyZmxvdy1zdHlsZTpub25lfQoqOjotd2Via2l0LXNjcm9sbGJhcntkaXNwbGF5
Om5vbmU7d2lkdGg6MDtoZWlnaHQ6MH0KaHRtbCxib2R5e21hcmdpbjowO2hlaWdodDoxMDAlO2Jh
Y2tncm91bmQ6dmFyKC0tYmcpO2NvbG9yOnZhcigtLXR4KTtmb250OjE0cHgvMS41NSAiU2Vnb2Ug
VUkiLHN5c3RlbS11aSxBcmlhbCxzYW5zLXNlcmlmfQpib2R5e2Rpc3BsYXk6ZmxleDtmbGV4LWRp
cmVjdGlvbjpjb2x1bW47b3ZlcmZsb3c6aGlkZGVufQpidXR0b24sc2VsZWN0LGlucHV0LHRleHRh
cmVhe2ZvbnQ6aW5oZXJpdDtjb2xvcjp2YXIoLS10eCk7YmFja2dyb3VuZDp2YXIoLS1ycyk7Ym9y
ZGVyOjFweCBzb2xpZCB2YXIoLS1sbjIpO2JvcmRlci1yYWRpdXM6dmFyKC0tcik7cGFkZGluZzo2
cHggMTJweH0KYnV0dG9ue2N1cnNvcjpwb2ludGVyO2Rpc3BsYXk6aW5saW5lLWZsZXg7YWxpZ24t
aXRlbXM6Y2VudGVyO2dhcDo4cHg7dHJhbnNpdGlvbjpiYWNrZ3JvdW5kLWNvbG9yIC4xNXMgdmFy
KC0tZWFzZSksYm9yZGVyLWNvbG9yIC4xNXMgdmFyKC0tZWFzZSksdHJhbnNmb3JtIC4xcyB2YXIo
LS1lYXNlKX0KYnV0dG9uOmhvdmVye2JhY2tncm91bmQ6IzJhMmEyZDtib3JkZXItY29sb3I6cmdi
YSgyMzcsMjM3LDIzNywuMjIpfQpidXR0b246YWN0aXZle3RyYW5zZm9ybTpzY2FsZSguOTgpfQpi
dXR0b24ucHJpe2JhY2tncm91bmQ6I2VkZWRlZDtib3JkZXItY29sb3I6I2VkZWRlZDtjb2xvcjoj
MTQxNDE1O2ZvbnQtd2VpZ2h0OjUwMH1idXR0b24ucHJpOmhvdmVye2JhY2tncm91bmQ6I2ZmZn0K
YnV0dG9uLmdob3N0e2JhY2tncm91bmQ6dHJhbnNwYXJlbnQ7Ym9yZGVyLWNvbG9yOnRyYW5zcGFy
ZW50O2NvbG9yOnZhcigtLXR4Mil9YnV0dG9uLmdob3N0OmhvdmVye2JhY2tncm91bmQ6dmFyKC0t
cnMpO2NvbG9yOnZhcigtLXR4KX0KYnV0dG9uOmRpc2FibGVke29wYWNpdHk6LjQ7Y3Vyc29yOmRl
ZmF1bHQ7dHJhbnNmb3JtOm5vbmV9Cjpmb2N1cy12aXNpYmxle291dGxpbmU6MnB4IHNvbGlkIHZh
cigtLWFjKTtvdXRsaW5lLW9mZnNldDoycHh9CmlucHV0OmZvY3VzLHNlbGVjdDpmb2N1cyx0ZXh0
YXJlYTpmb2N1c3tvdXRsaW5lOm5vbmU7Ym9yZGVyLWNvbG9yOnZhcigtLWFjKX0KYXtjb2xvcjp2
YXIoLS10eDIpO2N1cnNvcjpwb2ludGVyfWE6aG92ZXJ7Y29sb3I6dmFyKC0tdHgpfQpzdmcuaXt3
aWR0aDoxNnB4O2hlaWdodDoxNnB4O2ZsZXg6bm9uZTtzdHJva2U6Y3VycmVudENvbG9yO2ZpbGw6
bm9uZTtzdHJva2Utd2lkdGg6MS41O3N0cm9rZS1saW5lY2FwOnJvdW5kO3N0cm9rZS1saW5lam9p
bjpyb3VuZH0KLm51bSwubHRye2RpcmVjdGlvbjpsdHI7dW5pY29kZS1iaWRpOmlzb2xhdGU7Zm9u
dC12YXJpYW50LW51bWVyaWM6dGFidWxhci1udW1zfQoubXV7Y29sb3I6dmFyKC0tbXUpfS5zbXtm
b250LXNpemU6MTNweH0ueHN7Zm9udC1zaXplOjEycHh9Ci8qIHRvcCBzdGF0dXMgYmFyICovCiN0
b3B7ZGlzcGxheTpmbGV4O2dhcDoyMHB4O2FsaWduLWl0ZW1zOmNlbnRlcjtiYWNrZ3JvdW5kOnZh
cigtLXNpZGUpO2hlaWdodDo0OHB4O3BhZGRpbmc6MCAyMHB4O2JvcmRlci1ib3R0b206MXB4IHNv
bGlkIHZhcigtLWxuKTtmb250LXNpemU6MTNweDt3aGl0ZS1zcGFjZTpub3dyYXA7b3ZlcmZsb3c6
aGlkZGVuO2NvbG9yOnZhcigtLXR4Mil9CiN0b3AgLmJyYW5ke2ZvbnQtd2VpZ2h0OjYwMDtjb2xv
cjp2YXIoLS1oaSk7ZGlyZWN0aW9uOmx0cjtkaXNwbGF5OmZsZXg7YWxpZ24taXRlbXM6Y2VudGVy
O2dhcDo4cHh9CiN0b3AgLmJyYW5kIGl7d2lkdGg6OHB4O2hlaWdodDo4cHg7Ym9yZGVyLXJhZGl1
czoycHg7YmFja2dyb3VuZDp2YXIoLS1hYyl9CiN0b3AgLml0e2Rpc3BsYXk6ZmxleDtnYXA6OHB4
O2FsaWduLWl0ZW1zOmNlbnRlcn0KLmRvdHt3aWR0aDo4cHg7aGVpZ2h0OjhweDtib3JkZXItcmFk
aXVzOjUwJTtiYWNrZ3JvdW5kOiM0NjQ2NGI7ZGlzcGxheTppbmxpbmUtYmxvY2s7ZmxleDpub25l
fQouZG90Lm9ue2JhY2tncm91bmQ6dmFyKC0tb2spfS5kb3Qud2F7YmFja2dyb3VuZDp2YXIoLS13
YSl9Ci5iYWRnZXtib3JkZXI6MXB4IHNvbGlkIHZhcigtLWxuMik7Ym9yZGVyLXJhZGl1czo2cHg7
cGFkZGluZzowIDhweDtmb250LXNpemU6MTJweDtjb2xvcjp2YXIoLS10eDIpfQojbWFpbntmbGV4
OjE7ZGlzcGxheTpmbGV4O21pbi1oZWlnaHQ6MH0KLyogc2lkZWJhciAoZmlyc3QgY2hpbGQgPSBy
aWdodCBzaWRlIGluIFJUTCkgKi8KI3NpZGV7d2lkdGg6MTc2cHg7YmFja2dyb3VuZDp2YXIoLS1z
aWRlKTtib3JkZXItaW5saW5lLXN0YXJ0OjFweCBzb2xpZCB2YXIoLS1sbik7cGFkZGluZzoxNnB4
IDEycHg7ZGlzcGxheTpmbGV4O2ZsZXgtZGlyZWN0aW9uOmNvbHVtbjtnYXA6NHB4fQojc2lkZSBh
e2Rpc3BsYXk6ZmxleDthbGlnbi1pdGVtczpjZW50ZXI7Z2FwOjEwcHg7aGVpZ2h0OjM2cHg7cGFk
ZGluZzowIDEycHg7Ym9yZGVyLXJhZGl1czp2YXIoLS1yKTtjb2xvcjp2YXIoLS10eDIpO3RleHQt
ZGVjb3JhdGlvbjpub25lO3RyYW5zaXRpb246YmFja2dyb3VuZC1jb2xvciAuMTVzIHZhcigtLWVh
c2UpLGNvbG9yIC4xNXMgdmFyKC0tZWFzZSl9CiNzaWRlIGE6aG92ZXJ7Y29sb3I6dmFyKC0tdHgp
O2JhY2tncm91bmQ6dmFyKC0tcGEpfQojc2lkZSBhLm9ue2JhY2tncm91bmQ6dmFyKC0tcnMpO2Nv
bG9yOnZhcigtLWhpKTtib3gtc2hhZG93Omluc2V0IC0ycHggMCAwIHZhcigtLWFjKX0KI3NpZGUg
LmZvb3R7bWFyZ2luLXRvcDphdXRvO2ZvbnQtc2l6ZToxMnB4O2NvbG9yOnZhcigtLW11KTtkaXJl
Y3Rpb246bHRyO3RleHQtYWxpZ246cmlnaHQ7cGFkZGluZzowIDEycHh9CiN2aWV3e2ZsZXg6MTtt
aW4td2lkdGg6MDtvdmVyZmxvdzphdXRvfQouc2Nye2Rpc3BsYXk6bm9uZTtoZWlnaHQ6MTAwJX0u
c2NyLm9ue2Rpc3BsYXk6ZmxleH0KLyogdGVzdHMgc2NyZWVuICovCiN0cmVle3dpZHRoOjMwMHB4
O2ZsZXg6bm9uZTtib3JkZXItaW5saW5lLXN0YXJ0OjFweCBzb2xpZCB2YXIoLS1sbik7b3ZlcmZs
b3c6YXV0bztwYWRkaW5nOjEycHggOHB4O2JhY2tncm91bmQ6dmFyKC0tc2lkZSl9Ci5zdGd7bWFy
Z2luLWJvdHRvbTo4cHh9Ci5zdGc+Lmh7Y3Vyc29yOnBvaW50ZXI7Y29sb3I6dmFyKC0tbXUpO3Bh
ZGRpbmc6OHB4IDEycHggNHB4O3VzZXItc2VsZWN0Om5vbmU7ZGlzcGxheTpmbGV4O2FsaWduLWl0
ZW1zOmNlbnRlcjtnYXA6OHB4O2ZvbnQtc2l6ZToxM3B4fQouc3RnPi5oIGJ7Y29sb3I6dmFyKC0t
dHgyKTtmb250LXdlaWdodDo1MDA7ZmxleDoxfQouc3RnPi5oIHN2Z3t0cmFuc2l0aW9uOnRyYW5z
Zm9ybSAuMTVzIHZhcigtLWVhc2UpfS5zdGc+Lmgub3Agc3Zne3RyYW5zZm9ybTpyb3RhdGUoLTkw
ZGVnKX0KW2Rpcj1ydGxdIHN2Zy5mbGlwe3RyYW5zZm9ybTpzY2FsZVgoLTEpfQoudGl7ZGlzcGxh
eTpmbGV4O2dhcDo4cHg7cGFkZGluZzo2cHggMTJweDtib3JkZXItcmFkaXVzOjZweDtjdXJzb3I6
cG9pbnRlcjthbGlnbi1pdGVtczpjZW50ZXI7bWluLWhlaWdodDozNHB4O2NvbG9yOnZhcigtLXR4
Mik7dHJhbnNpdGlvbjpiYWNrZ3JvdW5kLWNvbG9yIC4xMnMgdmFyKC0tZWFzZSl9Ci50aTpob3Zl
cntiYWNrZ3JvdW5kOnZhcigtLXBhKTtjb2xvcjp2YXIoLS10eCl9LnRpLm9ue2JhY2tncm91bmQ6
dmFyKC0tcnMpO2NvbG9yOnZhcigtLWhpKX0KLnRpIC5ja3t3aWR0aDoxNnB4O2ZsZXg6bm9uZTtj
b2xvcjp2YXIoLS1vayk7ZGlzcGxheTppbmxpbmUtZmxleH0KLnRpIC50dHtmbGV4OjE7bWluLXdp
ZHRoOjB9Ci50aSAudGFne2ZvbnQtc2l6ZToxMnB4O2NvbG9yOnZhcigtLW11KTtmbGV4Om5vbmV9
Ci50aSAudGFnLnJ1bntjb2xvcjp2YXIoLS1hYyl9Ci50aSAuc2t7dmlzaWJpbGl0eTpoaWRkZW47
cGFkZGluZzoycHggNnB4O2ZvbnQtc2l6ZToxMnB4O2JvcmRlcjowO2JhY2tncm91bmQ6dHJhbnNw
YXJlbnQ7Y29sb3I6dmFyKC0tbXUpfQoudGk6aG92ZXIgLnNre3Zpc2liaWxpdHk6dmlzaWJsZX0u
dGkgLnNrOmhvdmVye2NvbG9yOnZhcigtLXR4KTtiYWNrZ3JvdW5kOnZhcigtLXBhMil9CiNkZXR7
ZmxleDoxO21pbi13aWR0aDowO292ZXJmbG93OmF1dG87cGFkZGluZzozMnB4fQpoMXtmb250LXNp
emU6MjBweDtmb250LXdlaWdodDo2MDA7bWFyZ2luOjA7Y29sb3I6dmFyKC0taGkpO2xpbmUtaGVp
Z2h0OjEuMzV9Cmgye2ZvbnQtc2l6ZToxNHB4O2ZvbnQtd2VpZ2h0OjUwMDttYXJnaW46MTZweCAw
IDhweDtjb2xvcjp2YXIoLS10eDIpfQoud2h5e2NvbG9yOnZhcigtLXR4Mik7bWFyZ2luOjhweCAw
IDE2cHh9Cm9sLnNldHVwe21hcmdpbjo0cHggMDtwYWRkaW5nLWlubGluZS1zdGFydDoyMHB4fW9s
LnNldHVwIGxpe21hcmdpbjo0cHggMH0KLmNoaXBze2Rpc3BsYXk6ZmxleDtnYXA6OHB4O2ZsZXgt
d3JhcDp3cmFwO21hcmdpbjo4cHggMH0KLmNoaXB7dW5pY29kZS1iaWRpOnBsYWludGV4dDtib3Jk
ZXI6MXB4IHNvbGlkIHZhcigtLWxuMik7cGFkZGluZzoycHggOHB4O2JvcmRlci1yYWRpdXM6NnB4
O2ZvbnQtc2l6ZToxM3B4O2JhY2tncm91bmQ6dmFyKC0tcGEyKX0KLmNoaXAuc3d7Ym9yZGVyLWNv
bG9yOnJnYmEoMjI3LDE2Miw1OSwuNDUpfQoucm93e2Rpc3BsYXk6ZmxleDtnYXA6OHB4O2FsaWdu
LWl0ZW1zOmNlbnRlcjtmbGV4LXdyYXA6d3JhcH0KLnByb2d7ZmxleDoxO21pbi13aWR0aDoxNjBw
eDtoZWlnaHQ6NHB4O2JhY2tncm91bmQ6dmFyKC0tcnMpO2JvcmRlci1yYWRpdXM6MnB4O292ZXJm
bG93OmhpZGRlbn0KLnByb2c+aXtkaXNwbGF5OmJsb2NrO2hlaWdodDoxMDAlO2JhY2tncm91bmQ6
dmFyKC0tYWMpO3dpZHRoOjB9Ci5wcm9tcHR7Ym9yZGVyOjFweCBzb2xpZCB2YXIoLS1sbjIpO2Jh
Y2tncm91bmQ6dmFyKC0tcGEyKTtwYWRkaW5nOjhweCAxMnB4O2JvcmRlci1yYWRpdXM6dmFyKC0t
cik7bWFyZ2luOjhweCAwfQp0YWJsZS5zdHt3aWR0aDoxMDAlO2JvcmRlci1jb2xsYXBzZTpjb2xs
YXBzZTttYXJnaW4tdG9wOjhweDtmb250LXNpemU6MTNweH0KdGFibGUuc3QgdGh7Zm9udC13ZWln
aHQ6NTAwO2NvbG9yOnZhcigtLW11KTt0ZXh0LWFsaWduOnJpZ2h0O3BhZGRpbmc6OHB4O2JvcmRl
ci1ib3R0b206MXB4IHNvbGlkIHZhcigtLWxuMik7d2hpdGUtc3BhY2U6bm93cmFwO3ZlcnRpY2Fs
LWFsaWduOmJvdHRvbX0KdGFibGUuc3QgdGggLnV7ZGlzcGxheTpibG9jaztmb250LXNpemU6MTFw
eDtjb2xvcjp2YXIoLS1tdSk7Zm9udC13ZWlnaHQ6NDAwfQp0YWJsZS5zdCB0ZHtwYWRkaW5nOjZw
eCA4cHg7Ym9yZGVyLWJvdHRvbToxcHggc29saWQgdmFyKC0tbG4pO3ZlcnRpY2FsLWFsaWduOm1p
ZGRsZX0KdGFibGUuc3QgdGQubntkaXJlY3Rpb246bHRyO3RleHQtYWxpZ246cmlnaHQ7Zm9udC12
YXJpYW50LW51bWVyaWM6dGFidWxhci1udW1zO3doaXRlLXNwYWNlOm5vd3JhcH0KdGFibGUuc3Qg
dHIuY3VyIHRke2JhY2tncm91bmQ6dmFyKC0tYWNkKX0KdGFibGUuc3QgaW5wdXR7d2lkdGg6NzZw
eDtwYWRkaW5nOjJweCA2cHg7YmFja2dyb3VuZDp2YXIoLS1wYTIpO2ZvbnQtdmFyaWFudC1udW1l
cmljOnRhYnVsYXItbnVtc30KdGFibGUuc3QgaW5wdXQud3t3aWR0aDoxNjBweH0KdGFibGUuc3Qg
c2VsZWN0e3BhZGRpbmc6MnB4IDRweDtiYWNrZ3JvdW5kOnZhcigtLXBhMil9Ci5mcntmb250LXNp
emU6MTFweDtsaW5lLWhlaWdodDoxLjM7Y29sb3I6dmFyKC0tdHgyKTtkaXJlY3Rpb246bHRyO3do
aXRlLXNwYWNlOm5vd3JhcH0KLmVtcHR5e2NvbG9yOnZhcigtLW11KTtwYWRkaW5nOjE2cHggMH0K
LmJveHtib3JkZXI6MXB4IHNvbGlkIHZhcigtLWxuKTtib3JkZXItcmFkaXVzOjEycHg7cGFkZGlu
ZzoxNnB4O2JhY2tncm91bmQ6dmFyKC0tcGEpfQovKiBib2FyZHMgKi8KLnBhZHtwYWRkaW5nOjMy
cHg7ZmxleDoxO21pbi13aWR0aDowO292ZXJmbG93OmF1dG99Ci5jYXJkc3tkaXNwbGF5OmdyaWQ7
Z3JpZC10ZW1wbGF0ZS1jb2x1bW5zOnJlcGVhdChhdXRvLWZpbGwsbWlubWF4KDM4MHB4LDFmcikp
O2dhcDoxNnB4fQouY2FyZHtib3JkZXI6MXB4IHNvbGlkIHZhcigtLWxuKTtib3JkZXItcmFkaXVz
OjEycHg7cGFkZGluZzoyMHB4O2JhY2tncm91bmQ6dmFyKC0tcGEpfQouY2FyZC51bmt7Ym9yZGVy
LXN0eWxlOmRhc2hlZDtib3JkZXItY29sb3I6dmFyKC0tbG4yKX0KLmNhcmQgLnR7Zm9udC1zaXpl
OjE1cHg7ZGlzcGxheTpmbGV4O2dhcDo4cHg7YWxpZ24taXRlbXM6Y2VudGVyfQouY2FyZCAubWV0
YXtjb2xvcjp2YXIoLS1tdSk7bWFyZ2luOjhweCAwIDEycHg7Zm9udC1zaXplOjEzcHh9Ci5iYW5u
ZXJ7Ym9yZGVyOjFweCBzb2xpZCByZ2JhKDIxNywxODAsOTAsLjQpO2NvbG9yOiNlOWQzOWM7YmFj
a2dyb3VuZDojMjExZDEzO3BhZGRpbmc6MTJweCAxNnB4O2JvcmRlci1yYWRpdXM6dmFyKC0tcik7
bWFyZ2luLWJvdHRvbToxNnB4fQpwcmUubG9ne2JhY2tncm91bmQ6IzBkMGQwZTtib3JkZXI6MXB4
IHNvbGlkIHZhcigtLWxuKTtib3JkZXItcmFkaXVzOjZweDtwYWRkaW5nOjhweDtmb250OjEycHgv
MS40NSAiQ2FzY2FkaWEgTW9ubyIsQ29uc29sYXMsbW9ub3NwYWNlO21heC1oZWlnaHQ6MTYwcHg7
b3ZlcmZsb3c6YXV0bztkaXJlY3Rpb246bHRyO3RleHQtYWxpZ246bGVmdDttYXJnaW46OHB4IDAg
MDt3aGl0ZS1zcGFjZTpwcmUtd3JhcDtjb2xvcjp2YXIoLS10eDIpfQovKiBsaXZlICovCi5jZmd7
ZGlzcGxheTpmbGV4O2dhcDoxMnB4O2ZsZXgtd3JhcDp3cmFwfQouY2ZnIGxhYmVse2Rpc3BsYXk6
ZmxleDtmbGV4LWRpcmVjdGlvbjpjb2x1bW47Zm9udC1zaXplOjEycHg7Y29sb3I6dmFyKC0tbXUp
O2dhcDo0cHh9Ci5jZmcgc2VsZWN0e21pbi13aWR0aDo5NnB4fQpjYW52YXN7ZGlzcGxheTpibG9j
azt3aWR0aDoxMDAlO2JhY2tncm91bmQ6dmFyKC0tcGEpO2JvcmRlcjoxcHggc29saWQgdmFyKC0t
bG4pO2JvcmRlci1yYWRpdXM6dmFyKC0tcil9Ci5zdGF0c3tkaXNwbGF5OmZsZXg7Z2FwOjI0cHg7
ZmxleC13cmFwOndyYXA7bWFyZ2luOjE2cHggMH0KLnN0YXR7bWluLXdpZHRoOjk2cHh9LnN0YXQg
LnZ7Zm9udC1zaXplOjIwcHg7Y29sb3I6dmFyKC0taGkpO2RpcmVjdGlvbjpsdHI7dGV4dC1hbGln
bjpyaWdodDtmb250LXZhcmlhbnQtbnVtZXJpYzp0YWJ1bGFyLW51bXN9Ci5zdGF0IC5re2ZvbnQt
c2l6ZToxMnB4O2NvbG9yOnZhcigtLW11KX0KLmcze2Rpc3BsYXk6Z3JpZDtncmlkLXRlbXBsYXRl
LWNvbHVtbnM6cmVwZWF0KDMsMWZyKTtnYXA6MTJweH0KLmd0e2ZvbnQtc2l6ZToxMnB4O2NvbG9y
OnZhcigtLW11KTttYXJnaW46NHB4IDJweH0KLyogcmVzdWx0cyAqLwp0YWJsZS5yc3t3aWR0aDox
MDAlO2JvcmRlci1jb2xsYXBzZTpjb2xsYXBzZTtmb250LXNpemU6MTNweH0KdGFibGUucnMgdGh7
Y29sb3I6dmFyKC0tbXUpO2ZvbnQtd2VpZ2h0OjUwMDt0ZXh0LWFsaWduOnJpZ2h0O3BhZGRpbmc6
OHB4O2JvcmRlci1ib3R0b206MXB4IHNvbGlkIHZhcigtLWxuMil9CnRhYmxlLnJzIHRke3BhZGRp
bmc6OHB4O2JvcmRlci1ib3R0b206MXB4IHNvbGlkIHZhcigtLWxuKX0KdGFibGUucnMgdHI6aG92
ZXIgdGR7YmFja2dyb3VuZDp2YXIoLS1wYSl9Ci5zdC1za2lwe2NvbG9yOnZhcigtLW11KX0uc3Qt
YmFke2NvbG9yOiNmMDlhOWN9LnN0LW9re2NvbG9yOnZhcigtLXR4Mil9Ci5sZ3tkaXNwbGF5OmZs
ZXg7Z2FwOjEycHg7ZmxleC13cmFwOndyYXA7Zm9udC1zaXplOjEycHg7bWFyZ2luLXRvcDo4cHh9
Ci5sZyBpe2Rpc3BsYXk6aW5saW5lLWJsb2NrO3dpZHRoOjEycHg7aGVpZ2h0OjNweDt2ZXJ0aWNh
bC1hbGlnbjptaWRkbGU7bWFyZ2luLWlubGluZS1lbmQ6NHB4fQojdG9hc3R7cG9zaXRpb246Zml4
ZWQ7Ym90dG9tOjE2cHg7bGVmdDoxNnB4O2JhY2tncm91bmQ6dmFyKC0tcnMpO2JvcmRlcjoxcHgg
c29saWQgdmFyKC0tbG4yKTtwYWRkaW5nOjhweCAxNnB4O2JvcmRlci1yYWRpdXM6dmFyKC0tcik7
ZGlzcGxheTpub25lO21heC13aWR0aDo0NDBweDt6LWluZGV4OjMwO2JveC1zaGFkb3c6MCA4cHgg
MjRweCByZ2JhKDAsMCwwLC4zNSl9CiN0b2FzdC5iYWR7Ym9yZGVyLWNvbG9yOnJnYmEoMjI5LDcy
LDc3LC42KTtjb2xvcjojZjZjMWMyfQovKiBib2FyZCBuYW1lIGNoaXBzIChvd25lciBkZWNpc2lv
biAwNy4xMik6IHRoZSBzdGlja2VyIGNvbG91cnMgKi8KLmJke2Rpc3BsYXk6aW5saW5lLWJsb2Nr
O2JvcmRlci1yYWRpdXM6NnB4O3BhZGRpbmc6MCA4cHg7Zm9udC13ZWlnaHQ6NjAwO2ZvbnQtc2l6
ZTouOTJlbTtsaW5lLWhlaWdodDoxLjY7d2hpdGUtc3BhY2U6bm93cmFwO3ZlcnRpY2FsLWFsaWdu
OmJhc2VsaW5lfQouYmQubWlje2NvbG9yOnZhcigtLW1pYyk7YmFja2dyb3VuZDpyZ2JhKDI1NSwx
MDcsMTA3LC4xMik7Ym9yZGVyOjFweCBzb2xpZCByZ2JhKDI1NSwxMDcsMTA3LC40KX0KLmJkLmRu
Z3tjb2xvcjp2YXIoLS1kbmcpO2JhY2tncm91bmQ6cmdiYSgxMDYsMTY5LDI1NSwuMTEpO2JvcmRl
cjoxcHggc29saWQgcmdiYSgxMDYsMTY5LDI1NSwuNCl9Ci8qIGd1aWRlZCBjYXJkICovCiNkZXR7
ZGlzcGxheTpmbGV4O2ZsZXgtZGlyZWN0aW9uOmNvbHVtbjthbGlnbi1pdGVtczpzdHJldGNofQou
Z2NhcmR7Ym9yZGVyOjFweCBzb2xpZCB2YXIoLS1sbik7YmFja2dyb3VuZDp2YXIoLS1wYSk7Ym9y
ZGVyLXJhZGl1czoxNnB4O3BhZGRpbmc6MjhweCAzMnB4O21heC13aWR0aDo5MjBweDt3aWR0aDox
MDAlO21hcmdpbjowIGF1dG87YW5pbWF0aW9uOnJpc2UgLjI1cyB2YXIoLS1lYXNlKX0KQGtleWZy
YW1lcyByaXNle2Zyb217b3BhY2l0eTowO3RyYW5zZm9ybTp0cmFuc2xhdGVZKDRweCl9dG97b3Bh
Y2l0eToxO3RyYW5zZm9ybTpub25lfX0KLmd0b3B7ZGlzcGxheTpmbGV4O2FsaWduLWl0ZW1zOmNl
bnRlcjtnYXA6OHB4O2NvbG9yOnZhcigtLW11KTtmb250LXNpemU6MTNweDttYXJnaW4tYm90dG9t
OjhweH0KLmd0b3AgLnNwe2ZsZXg6MX0KLmd0b3AgYntjb2xvcjp2YXIoLS10eDIpO2ZvbnQtd2Vp
Z2h0OjUwMH0KLmdoZWFke2Rpc3BsYXk6ZmxleDthbGlnbi1pdGVtczpmbGV4LXN0YXJ0O2dhcDox
MnB4fQouZ2hlYWQgaDF7ZmxleDoxfQouZ3Rvb2xze2Rpc3BsYXk6ZmxleDtnYXA6NHB4O2ZsZXg6
bm9uZX0KLmd0b29scyBidXR0b257cGFkZGluZzo0cHggMTBweDtmb250LXNpemU6MTNweH0KLmdw
cm9ne2NvbG9yOnZhcigtLXR4Mik7Zm9udC1zaXplOjEzcHg7bWFyZ2luOjhweCAwIDEycHh9Ci5n
cHJvZyAuc2Vwe21hcmdpbjowIDhweDtjb2xvcjojNGE0YTUwfQouZ2JhcntoZWlnaHQ6NHB4O2Jh
Y2tncm91bmQ6dmFyKC0tcnMpO2JvcmRlci1yYWRpdXM6MnB4O292ZXJmbG93OmhpZGRlbjttYXJn
aW4tYm90dG9tOjI0cHh9Ci5nYmFyPml7ZGlzcGxheTpibG9jaztoZWlnaHQ6MTAwJTtiYWNrZ3Jv
dW5kOnZhcigtLWFjKTt0cmFuc2l0aW9uOndpZHRoIC4zcyB2YXIoLS1lYXNlKX0KLmd0ZXh0e2Zv
bnQtc2l6ZToyNHB4O2xpbmUtaGVpZ2h0OjEuNTU7Y29sb3I6dmFyKC0taGkpO21hcmdpbjo4cHgg
MCAyNHB4O21pbi1oZWlnaHQ6NzJweH0KLmd0ZXh0LnNte2ZvbnQtc2l6ZToxOHB4fQouZ2JpZ3tm
b250LXNpemU6MTZweDtoZWlnaHQ6NDhweDtwYWRkaW5nOjAgMjhweDtib3JkZXItcmFkaXVzOjEw
cHh9Ci5nc2VjMntoZWlnaHQ6NDhweDtwYWRkaW5nOjAgMjBweDtib3JkZXItcmFkaXVzOjEwcHg7
Zm9udC1zaXplOjE1cHh9Ci5nYWN0e2Rpc3BsYXk6ZmxleDtnYXA6MTJweDthbGlnbi1pdGVtczpj
ZW50ZXI7ZmxleC13cmFwOndyYXB9Ci5nYWN0IC5zcHtmbGV4OjF9Ci5nd2FpdHtkaXNwbGF5OmZs
ZXg7YWxpZ24taXRlbXM6Y2VudGVyO2dhcDoxMnB4O2NvbG9yOnZhcigtLXR4Mik7Zm9udC1zaXpl
OjE2cHh9Ci5zcGlue3dpZHRoOjE4cHg7aGVpZ2h0OjE4cHg7Ym9yZGVyOjJweCBzb2xpZCB2YXIo
LS1ycyk7Ym9yZGVyLXRvcC1jb2xvcjp2YXIoLS1hYyk7Ym9yZGVyLXJhZGl1czo1MCU7YW5pbWF0
aW9uOnNwIDFzIGxpbmVhciBpbmZpbml0ZTtmbGV4Om5vbmV9CkBrZXlmcmFtZXMgc3B7dG97dHJh
bnNmb3JtOnJvdGF0ZSgzNjBkZWcpfX0KLm9rbWFya3t3aWR0aDozMnB4O2hlaWdodDozMnB4O2Jv
cmRlci1yYWRpdXM6NTAlO2JhY2tncm91bmQ6dmFyKC0tb2spO2NvbG9yOiMwZjFhMTQ7ZGlzcGxh
eTppbmxpbmUtZmxleDthbGlnbi1pdGVtczpjZW50ZXI7anVzdGlmeS1jb250ZW50OmNlbnRlcjth
bmltYXRpb246cG9wIC4zcyB2YXIoLS1lYXNlKTtmbGV4Om5vbmV9Ci5va21hcmsgc3ZnLml7d2lk
dGg6MThweDtoZWlnaHQ6MThweDtzdHJva2Utd2lkdGg6Mi4yfQpAa2V5ZnJhbWVzIHBvcHtmcm9t
e3RyYW5zZm9ybTpzY2FsZSguNik7b3BhY2l0eTowfXRve3RyYW5zZm9ybTpzY2FsZSgxKTtvcGFj
aXR5OjF9fQouY2R7Zm9udC1zaXplOjY0cHg7Y29sb3I6dmFyKC0taGkpO2ZvbnQtdmFyaWFudC1u
dW1lcmljOnRhYnVsYXItbnVtcztkaXJlY3Rpb246bHRyO3VuaWNvZGUtYmlkaTppc29sYXRlO2xp
bmUtaGVpZ2h0OjE7Zm9udC13ZWlnaHQ6MzAwfQouY2Qgc21hbGx7Zm9udC1zaXplOjE2cHg7Y29s
b3I6dmFyKC0tbXUpO21hcmdpbi1pbmxpbmUtc3RhcnQ6OHB4O2ZvbnQtd2VpZ2h0OjQwMH0KLmdl
cnJ7Ym9yZGVyOjFweCBzb2xpZCByZ2JhKDIyOSw3Miw3NywuNDUpO2JhY2tncm91bmQ6IzIzMTYx
Nztjb2xvcjojZjZjMWMyO3BhZGRpbmc6MTJweCAxNnB4O2JvcmRlci1yYWRpdXM6dmFyKC0tcik7
bWFyZ2luLWJvdHRvbToxNnB4O2ZvbnQtc2l6ZToxNXB4fQouZ2Zvcm17ZGlzcGxheTpmbGV4O2dh
cDoxNnB4O2ZsZXgtd3JhcDp3cmFwO21hcmdpbi1ib3R0b206MjRweH0KLmdmb3JtIGxhYmVse2Rp
c3BsYXk6ZmxleDtmbGV4LWRpcmVjdGlvbjpjb2x1bW47Z2FwOjRweDtjb2xvcjp2YXIoLS10eDIp
O2ZvbnQtc2l6ZToxNHB4fQouZ2Zvcm0gaW5wdXR7Zm9udC1zaXplOjIycHg7d2lkdGg6MTYwcHg7
cGFkZGluZzo4cHggMTJweDtkaXJlY3Rpb246bHRyO3RleHQtYWxpZ246cmlnaHQ7Zm9udC12YXJp
YW50LW51bWVyaWM6dGFidWxhci1udW1zfQouZ2Zvcm0gLnVue2NvbG9yOnZhcigtLW11KTtmb250
LXNpemU6MTJweH0KLmdzZWN7ZGlzcGxheTpncmlkO2dyaWQtdGVtcGxhdGUtY29sdW1uczoxMjBw
eCAxZnI7Z2FwOjhweCAxNnB4O21hcmdpbjo0cHggMCAyNHB4O2ZvbnQtc2l6ZToxNHB4fQouZ3Nl
Yz5kdHtjb2xvcjp2YXIoLS1tdSl9LmdzZWM+ZGR7bWFyZ2luOjB9Ci5nZWFye2Rpc3BsYXk6Zmxl
eDtnYXA6OHB4O2ZsZXgtd3JhcDp3cmFwfQouZ2VhciBzcGFue2JvcmRlcjoxcHggc29saWQgdmFy
KC0tbG4yKTtib3JkZXItcmFkaXVzOjZweDtwYWRkaW5nOjAgOHB4O2JhY2tncm91bmQ6dmFyKC0t
cGEyKX0KLnJlYXNvbntjb2xvcjp2YXIoLS13YSk7Zm9udC1zaXplOjE0cHh9Ci5zdG9wYnRue2Nv
bG9yOiNmMDlhOWN9Ci5zdG9wYnRuOmhvdmVye2JvcmRlci1jb2xvcjpyZ2JhKDIyOSw3Miw3Nywu
NSk7YmFja2dyb3VuZDojMjMxNjE3O2NvbG9yOiNmNmMxYzJ9CmRldGFpbHMucmVze21heC13aWR0
aDo5MjBweDt3aWR0aDoxMDAlO21hcmdpbjoxNnB4IGF1dG8gMH0KZGV0YWlscy5yZXM+c3VtbWFy
eXtjdXJzb3I6cG9pbnRlcjtjb2xvcjp2YXIoLS10eDIpO3BhZGRpbmc6OHB4IDB9Ci5iZWxvd3tt
YXgtd2lkdGg6OTIwcHg7d2lkdGg6MTAwJTttYXJnaW46MTZweCBhdXRvIDA7Y29sb3I6dmFyKC0t
dHgyKX0KLndhcm57Y29sb3I6dmFyKC0td2EpfQovKiB3aXJpbmcgKi8KLndpcmV7ZGlzcGxheTpn
cmlkO2dyaWQtdGVtcGxhdGUtY29sdW1uczoxZnI7Z2FwOjE2cHg7YWxpZ24taXRlbXM6c3RhcnQ7
Ym9yZGVyOjFweCBzb2xpZCB2YXIoLS1sbik7YmFja2dyb3VuZDojMTYxNjE4O2JvcmRlci1yYWRp
dXM6MTJweDtwYWRkaW5nOjE2cHg7bWFyZ2luOjAgMCAyNHB4fQoud2lyZSBzdmcuZGd7d2lkdGg6
MTAwJTttYXgtd2lkdGg6NjgwcHg7aGVpZ2h0OmF1dG87ZGlzcGxheTpibG9jazttYXJnaW46MCBh
dXRvfQoud2lyZS5zaWRle2dyaWQtdGVtcGxhdGUtY29sdW1uczptaW5tYXgoMCwxLjNmcikgbWlu
bWF4KDI2MHB4LDFmcik7Z2FwOjI0cHh9Ci53aXJlOm5vdCguc2lkZSkgb2x7Y29sdW1uczoyO2Nv
bHVtbi1nYXA6MzJweH0ud2lyZSBsaXticmVhay1pbnNpZGU6YXZvaWR9Ci53aXJlIG9se21hcmdp
bjowO3BhZGRpbmc6MDtsaXN0LXN0eWxlOm5vbmU7Y291bnRlci1yZXNldDp3fQoud2lyZSBsaXtj
b3VudGVyLWluY3JlbWVudDp3O2Rpc3BsYXk6ZmxleDtnYXA6MTJweDthbGlnbi1pdGVtczpiYXNl
bGluZTtwYWRkaW5nOjhweCAwO2JvcmRlci1ib3R0b206MXB4IHNvbGlkIHZhcigtLWxuKTtmb250
LXNpemU6MTVweDtsaW5lLWhlaWdodDoxLjV9Ci53aXJlIGxpOmxhc3QtY2hpbGR7Ym9yZGVyLWJv
dHRvbTowfQoud2lyZSBsaTo6YmVmb3Jle2NvbnRlbnQ6Y291bnRlcih3KTtmbGV4Om5vbmU7d2lk
dGg6MjJweDtoZWlnaHQ6MjJweDtib3JkZXItcmFkaXVzOjUwJTtib3JkZXI6MXB4IHNvbGlkIHZh
cigtLWxuMik7Y29sb3I6dmFyKC0tdHgyKTtkaXNwbGF5OmlubGluZS1mbGV4O2FsaWduLWl0ZW1z
OmNlbnRlcjtqdXN0aWZ5LWNvbnRlbnQ6Y2VudGVyO2ZvbnQtc2l6ZToxMnB4O2ZvbnQtdmFyaWFu
dC1udW1lcmljOnRhYnVsYXItbnVtc30KLndpcmUgLnd0e2ZvbnQtc2l6ZToxM3B4O2NvbG9yOnZh
cigtLW11KTttYXJnaW4tYm90dG9tOjRweH0KLmpre2Rpc3BsYXk6aW5saW5lLWJsb2NrO2RpcmVj
dGlvbjpsdHI7dW5pY29kZS1iaWRpOmlzb2xhdGU7Zm9udDo1MDAgMTJweC8xLjUgIkNhc2NhZGlh
IE1vbm8iLENvbnNvbGFzLG1vbm9zcGFjZTtib3JkZXI6MXB4IHNvbGlkIHZhcigtLWxuMik7Ym9y
ZGVyLWJvdHRvbS13aWR0aDoycHg7Ym9yZGVyLXJhZGl1czo0cHg7cGFkZGluZzowIDZweDtiYWNr
Z3JvdW5kOnZhcigtLXBhMik7Y29sb3I6dmFyKC0tdHgpfQovKiBpbi1wYWdlIGRpYWxvZyAqLwoj
ZGxne3Bvc2l0aW9uOmZpeGVkO2luc2V0OjA7YmFja2dyb3VuZDpyZ2JhKDgsOCw5LC42Nik7ZGlz
cGxheTpub25lO2FsaWduLWl0ZW1zOmNlbnRlcjtqdXN0aWZ5LWNvbnRlbnQ6Y2VudGVyO3otaW5k
ZXg6MjB9CiNkbGcub257ZGlzcGxheTpmbGV4fQojZGxnIC5pbntiYWNrZ3JvdW5kOnZhcigtLXBh
KTtib3JkZXI6MXB4IHNvbGlkIHZhcigtLWxuMik7Ym9yZGVyLXJhZGl1czoxNHB4O3BhZGRpbmc6
MjRweDttYXgtd2lkdGg6NDYwcHg7d2lkdGg6OTIlfQojZGxnIC5tc2d7Zm9udC1zaXplOjE2cHg7
Y29sb3I6dmFyKC0taGkpO21hcmdpbi1ib3R0b206MjBweDtsaW5lLWhlaWdodDoxLjU1fQojZGxn
IC5idG5ze2Rpc3BsYXk6ZmxleDtnYXA6OHB4O2p1c3RpZnktY29udGVudDpmbGV4LXN0YXJ0fQou
bW9kYWx7cG9zaXRpb246Zml4ZWQ7aW5zZXQ6MDtiYWNrZ3JvdW5kOnJnYmEoOCw4LDksLjY2KTtk
aXNwbGF5Om5vbmU7YWxpZ24taXRlbXM6Y2VudGVyO2p1c3RpZnktY29udGVudDpjZW50ZXI7ei1p
bmRleDoxNX0KLm1vZGFsLm9ue2Rpc3BsYXk6ZmxleH0KLm1vZGFsIC5pbntiYWNrZ3JvdW5kOnZh
cigtLWJnKTtib3JkZXI6MXB4IHNvbGlkIHZhcigtLWxuMik7Ym9yZGVyLXJhZGl1czoxNnB4O3Bh
ZGRpbmc6MjRweDttYXgtd2lkdGg6MTA0MHB4O3dpZHRoOjk0JTttYXgtaGVpZ2h0Ojg4dmg7b3Zl
cmZsb3c6YXV0b30KLyogc2V0dGluZ3MgKi8KLm9wdHtkaXNwbGF5OmZsZXg7Z2FwOjEycHg7YWxp
Z24taXRlbXM6ZmxleC1zdGFydDtib3JkZXI6MXB4IHNvbGlkIHZhcigtLWxuKTtib3JkZXItcmFk
aXVzOnZhcigtLXIpO3BhZGRpbmc6MTJweCAxNnB4O21hcmdpbjo4cHggMDttYXgtd2lkdGg6NjQw
cHg7YmFja2dyb3VuZDp2YXIoLS1wYSl9Ci5vcHQgYntjb2xvcjp2YXIoLS1oaSk7Zm9udC13ZWln
aHQ6NTAwfQouc2lte2Rpc3BsYXk6ZmxleDtnYXA6OHB4O2FsaWduLWl0ZW1zOmNlbnRlcn0KLnNp
bSBidXR0b257Zm9udC1zaXplOjEycHg7cGFkZGluZzoycHggMTBweH0KLnNpbSBidXR0b24ub257
Ym9yZGVyLWNvbG9yOnJnYmEoNzYsMTk1LDEzOCwuNTUpO2NvbG9yOiNiOWVhZDB9Ci5zdGVwczN7
Y291bnRlci1yZXNldDpzO2xpc3Qtc3R5bGU6bm9uZTtwYWRkaW5nOjA7bWFyZ2luOjEycHggMCAy
NHB4O21heC13aWR0aDo2NDBweH0KLnN0ZXBzMyBsaXtjb3VudGVyLWluY3JlbWVudDpzO2Rpc3Bs
YXk6ZmxleDtnYXA6MTJweDthbGlnbi1pdGVtczpiYXNlbGluZTtwYWRkaW5nOjEycHggMDtmb250
LXNpemU6MTVweDtib3JkZXItYm90dG9tOjFweCBzb2xpZCB2YXIoLS1sbil9Ci5zdGVwczMgbGk6
OmJlZm9yZXtjb250ZW50OmNvdW50ZXIocyk7ZmxleDpub25lO3dpZHRoOjI0cHg7aGVpZ2h0OjI0
cHg7Ym9yZGVyLXJhZGl1czo1MCU7Ym9yZGVyOjFweCBzb2xpZCB2YXIoLS1sbjIpO2NvbG9yOnZh
cigtLXR4Mik7ZGlzcGxheTppbmxpbmUtZmxleDthbGlnbi1pdGVtczpjZW50ZXI7anVzdGlmeS1j
b250ZW50OmNlbnRlcjtmb250LXNpemU6MTNweH0KLmZsb2t7Y29sb3I6dmFyKC0tb2spfS5mbGJh
ZHtjb2xvcjojZjA5YTljfQpAbWVkaWEgKG1heC13aWR0aDoxMTAwcHgpey53aXJle2dyaWQtdGVt
cGxhdGUtY29sdW1uczoxZnJ9I3RyZWV7d2lkdGg6MjYwcHh9fQo8L3N0eWxlPgo8L2hlYWQ+Cjxi
b2R5Pgo8ZGl2IGlkPSJ0b3AiPgogIDxzcGFuIGNsYXNzPSJicmFuZCI+PGk+PC9pPlhJQU8gQVVE
SU8gTEFCPC9zcGFuPgogIDxzcGFuIGNsYXNzPSJpdCIgaWQ9InN0VHgiPjxzcGFuIGNsYXNzPSJk
b3QiPjwvc3Bhbj48c3Bhbj7igJQ8L3NwYW4+PC9zcGFuPgogIDxzcGFuIGNsYXNzPSJpdCIgaWQ9
InN0UngiPjxzcGFuIGNsYXNzPSJkb3QiPjwvc3Bhbj48c3Bhbj7igJQ8L3NwYW4+PC9zcGFuPgog
IDxzcGFuIGNsYXNzPSJpdCIgaWQ9InN0TGluayI+PC9zcGFuPgogIDxzcGFuIHN0eWxlPSJmbGV4
OjEiPjwvc3Bhbj4KICA8c3BhbiBjbGFzcz0iaXQiIGlkPSJzdERlbW8iPjwvc3Bhbj4KPC9kaXY+
CjxkaXYgaWQ9Im1haW4iPgogIDxuYXYgaWQ9InNpZGUiPgogICAgPGEgZGF0YS1zPSJ0ZXN0cyIg
Y2xhc3M9Im9uIj7XkdeT15nXp9eV16o8L2E+CiAgICA8YSBkYXRhLXM9ImJvYXJkcyI+15zXldeX
15XXqiDXldem16jXmdeR15Q8L2E+CiAgICA8YSBkYXRhLXM9ImxpdmUiPteX15k8L2E+CiAgICA8
YSBkYXRhLXM9InJlc3VsdHMiPteq15XXpteQ15XXqjwvYT4KICAgIDxhIGRhdGEtcz0ic2V0dGlu
Z3MiPteU15LXk9eo15XXqjwvYT4KICAgIDxkaXYgY2xhc3M9ImZvb3QiIGlkPSJ2ZXIiPjwvZGl2
PgogIDwvbmF2PgogIDxkaXYgaWQ9InZpZXciPgogICAgPHNlY3Rpb24gY2xhc3M9InNjciBvbiIg
aWQ9InMtdGVzdHMiPjxkaXYgaWQ9InRyZWUiPjwvZGl2PjxkaXYgaWQ9ImRldCI+PC9kaXY+PC9z
ZWN0aW9uPgogICAgPHNlY3Rpb24gY2xhc3M9InNjciIgaWQ9InMtYm9hcmRzIj48ZGl2IGNsYXNz
PSJwYWQiPjxkaXYgaWQ9ImZ3QmFubmVyIj48L2Rpdj48ZGl2IGlkPSJmaXJzdFJ1biI+PC9kaXY+
PGRpdiBjbGFzcz0iY2FyZHMiIGlkPSJjYXJkcyI+PC9kaXY+CiAgICAgIDxwIGNsYXNzPSJtdSBz
bSI+15vXnCDXnNeV15cg16DXlteb16gg15zXpNeZIE1BQzog15TXm9eZ16DXldeZINeg16nXnteo
LCDXldeU16rXldem15DXldeqINee16HXldee16DXldeqINec16TXmSDXmdeX15nXk9eULiDXnteW
15XXlNeZ150g15zXldeX15XXqiBFU1AzMiDXotedIFZJRCAzMDNBIC8gMjg4Ni48L3A+PC9kaXY+
PC9zZWN0aW9uPgogICAgPHNlY3Rpb24gY2xhc3M9InNjciIgaWQ9InMtbGl2ZSI+PGRpdiBjbGFz
cz0icGFkIiBpZD0ibGl2ZVBhZCI+CiAgICAgIDxkaXYgY2xhc3M9ImNmZyIgaWQ9ImxpdmVDZmci
PjwvZGl2PgogICAgICA8ZGl2IGNsYXNzPSJyb3cgc20gbXUiIHN0eWxlPSJtYXJnaW4tdG9wOjZw
eCIgaWQ9ImxpdmVWaWEiPjwvZGl2PgogICAgICA8ZGl2IGNsYXNzPSJzbSB3YXJuIiBzdHlsZT0i
bWFyZ2luLXRvcDo0cHgiIGlkPSJsaXZlV2FybiI+PC9kaXY+CiAgICAgIDxkaXYgY2xhc3M9InN0
YXRzIiBpZD0ibGl2ZVN0YXRzIj48L2Rpdj4KICAgICAgPGRpdiBjbGFzcz0iZ3QiPtem15XXqNeq
INeS15wg15XXqNee15QgKGRCRlMpPC9kaXY+CiAgICAgIDxjYW52YXMgaWQ9ImN2V2F2ZSIgaGVp
Z2h0PSIxMTAiPjwvY2FudmFzPgogICAgICA8ZGl2IGNsYXNzPSJnMyIgc3R5bGU9Im1hcmdpbi10
b3A6OHB4Ij4KICAgICAgICA8ZGl2PjxkaXYgY2xhc3M9Imd0Ij7XoteV16bXnteqINen15zXmdeY
15QgKDxiZGk+UlNTSSwgZEJtPC9iZGk+KSDCtyA2MCDXqdeg15nXldeqPC9kaXY+PGNhbnZhcyBp
ZD0iY3ZSc3NpIiBoZWlnaHQ9IjExMCI+PC9jYW52YXM+PC9kaXY+CiAgICAgICAgPGRpdj48ZGl2
IGNsYXNzPSJndCI+15DXldeR15PXnyDXl9eR15nXnNeV16ogKDxiZGk+JTwvYmRpPikgwrcgNjAg
16nXoNeZ15XXqjwvZGl2PjxjYW52YXMgaWQ9ImN2TG9zcyIgaGVpZ2h0PSIxMTAiPjwvY2FudmFz
PjwvZGl2PgogICAgICAgIDxkaXY+PGRpdiBjbGFzcz0iZ3QiPten16bXkSDXoNeq15XXoNeZ150g
KDxiZGk+a2JwczwvYmRpPikgwrcgNjAg16nXoNeZ15XXqjwvZGl2PjxjYW52YXMgaWQ9ImN2S2Jw
cyIgaGVpZ2h0PSIxMTAiPjwvY2FudmFzPjwvZGl2PgogICAgICA8L2Rpdj4KICAgICAgPGRpdiBj
bGFzcz0icm93IiBzdHlsZT0ibWFyZ2luLXRvcDoxMHB4Ij4KICAgICAgICA8YnV0dG9uIGlkPSJi
dG5MaXN0ZW4iPjwvYnV0dG9uPgogICAgICAgIDxidXR0b24gaWQ9ImJ0blJlYyI+PC9idXR0b24+
CiAgICAgICAgPGlucHV0IGlkPSJzbmFwTm90ZXMiIHBsYWNlaG9sZGVyPSLXlNei16jXldeqINec
16bXmdec15XXnSDXlNee16bXkSIgc3R5bGU9ImZsZXg6MTttaW4td2lkdGg6MjAwcHgiPgogICAg
ICAgIDxidXR0b24gaWQ9ImJ0blNuYXAiPtep157XldeoINeb16rXldem15DXlCDXl9eV16TXqdeZ
16o8L2J1dHRvbj4KICAgICAgPC9kaXY+CiAgICAgIDxwIGNsYXNzPSJtdSBzbSI+15zXoNeZ16HX
ldeZ15nXnSDXnteX15XXpSDXnNeo16nXmdee15QuINeb15wg16bXmdec15XXnSDXntem15Eg16DX
qdee16gg16LXnSDXm9ecINeU15TXkteT16jXldeqLiDXqdeZ16DXldeZINeU15LXk9eo15Qg16DX
qdec15cg157XmdeTINec157Xmden16jXldek15XXnyAo15PXqNeaINeU15PXldeg15LXnCDXm9ep
15TXp9eZ16nXldeoINeQ15nXoNeVIFVTQikuPC9wPgogICAgPC9kaXY+PC9zZWN0aW9uPgogICAg
PHNlY3Rpb24gY2xhc3M9InNjciIgaWQ9InMtcmVzdWx0cyI+PGRpdiBjbGFzcz0icGFkIj4KICAg
ICAgPGRpdiBjbGFzcz0icm93Ij4KICAgICAgICA8c2VsZWN0IGlkPSJmU3RhZ2UiPjwvc2VsZWN0
PjxzZWxlY3QgaWQ9ImZUZXN0Ij48L3NlbGVjdD48c2VsZWN0IGlkPSJmQm9hcmQiPjwvc2VsZWN0
PgogICAgICAgIDxzcGFuIHN0eWxlPSJmbGV4OjEiPjwvc3Bhbj48YSBpZD0iY3N2TGluayIgaHJl
Zj0iIyI+PGJ1dHRvbiBpZD0iY3N2QnRuIj5DU1Y8L2J1dHRvbj48L2E+CiAgICAgIDwvZGl2Pgog
ICAgICA8ZGl2IGNsYXNzPSJib3giIHN0eWxlPSJtYXJnaW4tdG9wOjEwcHgiPgogICAgICAgIDxk
aXYgY2xhc3M9InJvdyBzbSI+PHNwYW4gY2xhc3M9Im11Ij7XlNep15XXldeQ15Q6PC9zcGFuPiDX
nteT15MgPHNlbGVjdCBpZD0iY01ldHJpYyI+PC9zZWxlY3Q+CiAgICAgICAgICA8c3BhbiBjbGFz
cz0ibXUiPtee16HXnteg15nXnSDXqNeZ16bXldeqINei150g15DXldeq15Ug16bXmdeoIFggKNeQ
15XXqteVINei16jXmiDXqdee16nXqteg15QpPC9zcGFuPjwvZGl2PgogICAgICAgIDxjYW52YXMg
aWQ9ImN2Q21wIiBoZWlnaHQ9IjIzMCIgc3R5bGU9Im1hcmdpbi10b3A6OHB4Ij48L2NhbnZhcz4K
ICAgICAgICA8ZGl2IGNsYXNzPSJsZyIgaWQ9ImNtcExlZ2VuZCI+PC9kaXY+CiAgICAgIDwvZGl2
PgogICAgICA8dGFibGUgY2xhc3M9InJzIiBzdHlsZT0ibWFyZ2luLXRvcDoxMHB4Ij48dGhlYWQ+
PHRyPjx0aCB0aXRsZT0i15TXqdeV15XXkNeUIj48L3RoPjx0aD7Xltee1588L3RoPjx0aD7XkdeT
15nXp9eUPC90aD48dGg+16nXnNeRPC90aD48dGg+15zXldeXPC90aD48dGg+16bXoteT15nXnTwv
dGg+PHRoPteU15LXk9eo15XXqjwvdGg+PHRoPtem15nXldefPC90aD48dGg+15TXoteo15XXqjwv
dGg+PHRoPtee16bXkTwvdGg+PC90cj48L3RoZWFkPjx0Ym9keSBpZD0icnVuc0JvZHkiPjwvdGJv
ZHk+PC90YWJsZT4KICAgIDwvZGl2Pjwvc2VjdGlvbj4KICAgIDxzZWN0aW9uIGNsYXNzPSJzY3Ii
IGlkPSJzLXNldHRpbmdzIj48ZGl2IGNsYXNzPSJwYWQiIGlkPSJzZXRQYWQiPjwvZGl2Pjwvc2Vj
dGlvbj4KICA8L2Rpdj4KPC9kaXY+CjxhdWRpbyBpZD0icGxheWVyIiBwcmVsb2FkPSJub25lIj48
L2F1ZGlvPgo8ZGl2IGlkPSJ0b2FzdCI+PC9kaXY+CjxkaXYgaWQ9ImRsZyI+PGRpdiBjbGFzcz0i
aW4iPjxkaXYgY2xhc3M9Im1zZyIgaWQ9ImRsZ01zZyI+PC9kaXY+PGRpdiBjbGFzcz0iYnRucyIg
aWQ9ImRsZ0J0bnMiPjwvZGl2PjwvZGl2PjwvZGl2Pgo8ZGl2IGNsYXNzPSJtb2RhbCIgaWQ9InJ1
bk1vZGFsIj48ZGl2IGNsYXNzPSJpbiIgaWQ9InJ1bk1vZGFsSW4iPjwvZGl2PjwvZGl2Pgo8c2Ny
aXB0PgondXNlIHN0cmljdCc7Ci8qID09PT09IEFQSTogZXZlcnkgaG9zdCBjYWxsIGxpdmVzIGhl
cmUgKHJlY29uY2lsZSB3aXRoIHNyYy9sYWIuY3MpID09PT09ICovCmNvbnN0IGFwaSA9IHsKICBh
c3luYyBqKG1ldGhvZCwgdXJsLCBib2R5KSB7CiAgICBjb25zdCBvID0geyBtZXRob2QsIGhlYWRl
cnM6IHt9IH07CiAgICBpZiAoYm9keSAhPT0gdW5kZWZpbmVkKSB7IG8uaGVhZGVyc1snQ29udGVu
dC1UeXBlJ10gPSAnYXBwbGljYXRpb24vanNvbic7IG8uYm9keSA9IEpTT04uc3RyaW5naWZ5KGJv
ZHkpOyB9CiAgICBsZXQgcjsKICAgIHRyeSB7IHIgPSBhd2FpdCBmZXRjaCh1cmwsIG8pOyB9IGNh
dGNoIChlKSB7IHRocm93IG5ldyBFcnJvcign15DXmdefINeX15nXkdeV16gg15zXqteV15vXoNeU
INeR157Xl9ep15EnKTsgfQogICAgY29uc3QgdCA9IGF3YWl0IHIudGV4dCgpOwogICAgbGV0IGQg
PSBudWxsOyB0cnkgeyBkID0gdCA/IEpTT04ucGFyc2UodCkgOiB7fTsgfSBjYXRjaCAoZSkgeyBk
ID0gbnVsbDsgfQogICAgLy8gVTE6IGEgZmFpbHVyZSBpcyBhIGZhaWx1cmUsIGFuZCB0aGUgbWVz
c2FnZSBpcyB0aGUgc2VydmVyJ3Mgb3duIHRleHQKICAgIGlmICghci5vayB8fCAoZCAmJiBkLm9r
ID09PSBmYWxzZSkpIHRocm93IG5ldyBFcnJvcigoZCAmJiAoZC5lcnIgfHwgZC5lcnJvciB8fCBk
Lm1zZykpIHx8ICgn16nXkteZ15DXqiDXqdeo16ogJyArIHIuc3RhdHVzKSk7CiAgICByZXR1cm4g
ZCB8fCB7IHRleHQ6IHQgfTsKICB9LAogIGNhdGFsb2c6ICgpID0+IGFwaS5qKCdHRVQnLCAnL2Fw
aS9jYXRhbG9nJyksCiAgc3RhdGU6ICgpID0+IGFwaS5qKCdHRVQnLCAnL2FwaS9zdGF0ZScpLAog
IHJlc3VsdHM6ICgpID0+IGFwaS5qKCdHRVQnLCAnL2FwaS9yZXN1bHRzJyksCiAgY21kOiAocG9y
dCwgbGluZSkgPT4gYXBpLmooJ1BPU1QnLCAnL2FwaS9jbWQnLCB7IHBvcnQsIGxpbmUgfSksCiAg
bmljazogKG1hYywgbmljaykgPT4gYXBpLmooJ1BPU1QnLCAnL2FwaS9uaWNrJywgeyBtYWMsIG5p
Y2sgfSksCiAgZmxhc2g6IChwb3J0LCByb2xlKSA9PiBhcGkuaignUE9TVCcsICcvYXBpL2ZsYXNo
JywgeyBwb3J0LCByb2xlIH0pLAogIHJ1bjogKHRlc3RJZCkgPT4gYXBpLmooJ1BPU1QnLCAnL2Fw
aS9ydW4nLCB7IHRlc3RJZCB9KSwKICBzdG9wOiAoKSA9PiBhcGkuaignUE9TVCcsICcvYXBpL3N0
b3AnLCB7fSksCiAgbmV4dDogKGZpZWxkcykgPT4gYXBpLmooJ1BPU1QnLCAnL2FwaS9uZXh0Jywg
ZmllbGRzID8geyBmaWVsZHMgfSA6IHt9KSwKICByZXRyeTogKCkgPT4gYXBpLmooJ1BPU1QnLCAn
L2FwaS9yZXRyeScsIHt9KSwKICBza2lwOiAoKSA9PiBhcGkuaignUE9TVCcsICcvYXBpL3NraXAn
LCB7fSksCiAgc2tpcFRlc3Q6ICh0ZXN0SWQpID0+IGFwaS5qKCdQT1NUJywgJy9hcGkvc2tpcC10
ZXN0JywgeyB0ZXN0SWQgfSksCiAgc2V0dGluZ3M6ICgpID0+IGFwaS5qKCdHRVQnLCAnL2FwaS9z
ZXR0aW5ncycpLAogIHNldFNldHRpbmdzOiAocykgPT4gYXBpLmooJ1BPU1QnLCAnL2FwaS9zZXR0
aW5ncycsIHMpLAogIGRlbW9Vc2I6IChvbikgPT4gYXBpLmooJ1BPU1QnLCAnL2FwaS9kZW1vL3Vz
YicsIHsgb24gfSksCiAgZGVtb1N1cHBseTogKG9uKSA9PiBhcGkuaignUE9TVCcsICcvYXBpL2Rl
bW8vc3VwcGx5JywgeyBvbiB9KSwKICBzdGVwOiAocnVuSWQsIHN0ZXAsIGZpZWxkcykgPT4gYXBp
LmooJ1BPU1QnLCAnL2FwaS9zdGVwJywgeyBydW5JZCwgc3RlcCwgZmllbGRzIH0pLAogIGRvbmU6
ICh0ZXN0SWQsIGRvbmUpID0+IGFwaS5qKCdQT1NUJywgJy9hcGkvZG9uZScsIHsgdGVzdElkLCBk
b25lIH0pLAogIGxpdmVSZWM6IChvbikgPT4gYXBpLmooJ1BPU1QnLCAnL2FwaS9saXZlL3JlYycs
IHsgb24gfSksCiAgbGl2ZVBjbTogKHNpbmNlKSA9PiBhcGkuaignR0VUJywgJy9hcGkvbGl2ZS9w
Y20/c2luY2U9JyArIGVuY29kZVVSSUNvbXBvbmVudChzaW5jZSkpLAogIHNuYXBzaG90OiAobm90
ZXMpID0+IGFwaS5qKCdQT1NUJywgJy9hcGkvbGl2ZS9zbmFwc2hvdCcsIHsgbm90ZXMgfSksCiAg
d2F2VXJsOiAoZikgPT4gJy9hcGkvd2F2P2Y9JyArIGVuY29kZVVSSUNvbXBvbmVudChmKSwKICBj
c3ZVcmw6ICgpID0+ICcvYXBpL2V4cG9ydC5jc3YnCn07CgovKiA9PT09PSBkaWN0aW9uYXJpZXMg
PT09PT0gKi8KY29uc3QgTUVUUklDUyA9IHsKICBsZXZlbF9kYmZzOiBbJ9eo157XlCcsICdkQkZT
J10sIHBlYWtfZGJmczogWyfXpNeZ16cnLCAnZEJGUyddLCBmbG9vcl9kYmZzOiBbJ9eo16bXpNeq
INeo16LXqScsICdkQkZTJ10sIHNucl9kYjogWydTTlInLCAnZEInXSwKICB0aGRfcGN0OiBbJ1RI
RCcsICclJ10sIGZyOiBbJ9eq15LXldeR16og16rXk9eoJywgJ2RCINee15XXnCAxayddLCBkYzog
WydEQycsICdMU0InXSwgY2xpcDogWyfXqNeV15XXmdeUJywgJ9eT15LXmdee15XXqiddLAogIGti
cHM6IFsn16fXpteRJywgJ2ticHMnXSwgbG9zc19wY3Q6IFsn15DXldeR15PXnycsICclJ10sIGRy
b3BvdXRzOiBbJ9eg16TXmdec15XXqicsICfXpNei157XmdedJ10sIGRyb3BvdXRfbWF4X21zOiBb
J9eg16TXmdec15Qg15DXqNeV15vXlCcsICdtcyddLAogIGppdHRlcl9tczogWyfXqNeZ16bXldeT
JywgJ21zJ10sIHJzc2lfYXZnOiBbJ1JTU0kg157XnteV16bXoicsICdkQm0nXSwgcnNzaV9taW46
IFsnUlNTSSDXnteZ16BcJycsICdkQm0nXSwgcnR0X21zOiBbJ1JUVCcsICdtcyddLAogIHRlbXBf
YzogWyfXmNee16RcJyDXnteZ16fXqNeV16TXldefJywgJ8KwQyddLCBoZWFwOiBbJ9eW15nXm9eo
15XXnyDXpNeg15XXmScsICdLQiddLCBsYXRlbmN5X21zOiBbJ9eU16nXlNeZ15QnLCAnbXMnXQp9
Owpjb25zdCBNQU5VQUwgPSB7CiAgbUFfYXZnOiBbJ9eW16jXnSDXntee15XXpteiJywgJ21BJ10s
IG1BX3BlYWs6IFsn15bXqNedINep15nXkCcsICdtQSddLCB1QV9zbGVlcDogWyfXlteo150g16nX
mdeg15QnLCAnwrVBJ10sIFY6IFsn157XqteXINei15wg15TXpNeT15nXnScsICdWJ10sIFZfc2Fn
OiBbJ9ee16rXlyDXnteZ16DXmdee15zXmScsICdWJ10sCiAgZGlzdGFuY2VfbTogWyfXnteo15fX
pycsICfXnlwnJ10sIG9ic3RhY2xlOiBbJ9ee15vXqdeV15wnLCAn15jXp9eh15gnXSwgcmF0aW5n
OiBbJ9em15nXldefINep157Xmdei15QnLCAnMS01J10sIG5vdGVzOiBbJ9eU16LXqNeV16onLCAn
15jXp9eh15gnXQp9Owpjb25zdCBDRkdfTEFCRUwgPSB7IGxpbms6ICfXp9eZ16nXldeoJywgcmF0
ZTogJ9en16bXkSDXk9eS15nXnteUJywgY29kZWM6ICfXp9eZ15PXldeTJywgZnJhbWVfbXM6ICfX
kNeV16jXmiDXnteh15LXqNeqJywgdHhwd3I6ICfXlNeh16TXpyDXqdeZ15PXldeoJywgY3B1OiAn
16nXoteV158g157XoteR15MnLCBnYWluOiAn15TXkteR16gnLAogIHdpZmlfcHM6ICfXl9eZ16HX
m9eV158g15fXqdee15wgV2lGaScsIGNoOiAn16LXqNeV16UnLCBibGVfcGh5OiAn16fXpteRIEJM
RScsIHN0cmVhbTogJ9ep15nXk9eV16gg15DXldeT15nXlScsIHNyYzogJ9ee16fXldeoINeQ15XX
k9eZ15UnLCByYWRpbzogJ9eo15PXmdeVJywgc2xlZXA6ICfXqdeZ16DXlCcsIGxlZDogJ9eg15XX
qNeZ16onIH07CmNvbnN0IFZBTF9OQU1FID0gewogIHN0cmVhbTogeyAwOiAn15vXkdeV15knLCAx
OiAn16TXldei15wnIH0sIHJhZGlvOiB7IDA6ICfXm9eR15XXmScsIDE6ICfXpNeV16LXnCcgfSwg
bGVkOiB7IDA6ICfXm9eR15XXmdeUJywgMTogJ9eT15XXnNen16onIH0sCiAgc3JjOiB7IG1pYzog
J9en15XXnCDXl9eZJywgdG9uZTogJ9eY15XXnyDXpNeg15nXnteZIDEga0h6Jywgc2lsZW5jZTog
J9ep16fXmCcgfSwgd2lmaV9wczogeyBub25lOiAn15HXnNeZINeX15nXodeb15XXnycsIG1pbjog
J9eX15nXodeb15XXnyDXp9ecJywgbWF4OiAn15fXmdeh15vXldefINee15zXkCcgfSwKICBibGVf
cGh5OiB7ICcxbSc6ICcxIE1icHMnLCAnMm0nOiAnMiBNYnBzJyB9LCBjb2RlYzogeyBwY20xNjog
J1BDTSAxNiDXkdeZ15gnLCBwY204OiAnUENNIDgg15HXmdeYJywgdWxhdzogJ8K1LWxhdycsIGFk
cGNtOiAnQURQQ00nIH0KfTsKZnVuY3Rpb24gY2ZnVmFsKGssIHYpIHsKICBpZiAoayA9PT0gJ2xp
bmsnKSByZXR1cm4gTElOS19OQU1FW3ZdIHx8IFN0cmluZyh2KTsKICBpZiAoVkFMX05BTUVba10g
JiYgVkFMX05BTUVba11bdl0gIT09IHVuZGVmaW5lZCkgcmV0dXJuIFZBTF9OQU1FW2tdW3ZdOwog
IGlmIChrID09PSAnc2xlZXAnKSB7IGNvbnN0IG0gPSBTdHJpbmcodikubWF0Y2goL14obGlnaHR8
ZGVlcCk6KFxkKykkLyk7IHJldHVybiBtID8gKG1bMV0gPT09ICdsaWdodCcgPyAn16nXmdeg15Qg
16fXnNeUICcgOiAn16nXmdeg15Qg16LXnteV16fXlCAnKSArIG1bMl0gKyAnINepXCcnIDogdiA9
PT0gJ25vbmUnID8gJ9eR15zXmSDXqdeZ16DXlCcgOiBTdHJpbmcodik7IH0KICBpZiAoayA9PT0g
J3JhdGUnKSByZXR1cm4gKHYgLyAxMDAwKSArICcga0h6JzsKICByZXR1cm4gU3RyaW5nKHYpICsg
KENGR19VTklUW2tdID8gJyAnICsgQ0ZHX1VOSVRba10gOiAnJyk7Cn0KY29uc3QgV0FJVF9OQU1F
ID0geyBtaWNfdXNiX29uOiAn157Xnteq15nXnyDXqdeU157Xmden16jXldek15XXnyDXmdeV16TX
mdeiINeRLVVTQicsIG1pY191c2Jfb2ZmOiAn157Xnteq15nXnyDXqdeq16DXqtenINeQ16og15Qt
VVNCJywgbWljX2xpbms6ICfXntee16rXmdefINep15TXnteZ16fXqNeV16TXldefINeZ16rXl9eR
16gg15zXk9eV16DXktecINeR16jXk9eZ15UnLCBtaWNfZ29uZTogJ9ee157XqteZ158g16nXlNee
15nXp9eo15XXpNeV158g15nXmdei15zXnSDXnteULVVTQicsIGNvbmZpZzogJ9ee157XqteZ158g
15zXkNeZ16nXldeoINeU15TXkteT16jXldeqINee15TXnteZ16fXqNeV16TXldefJyB9Owpjb25z
dCBXQUlUX0RPTkUgPSB7IG1pY191c2Jfb246ICfXlNee15nXp9eo15XXpNeV158g15bXldeU15Qn
LCBtaWNfdXNiX29mZjogJ9eULVVTQiDXoNeV16rXpycsIG1pY19saW5rOiAn15TXnteZ16fXqNeV
16TXldefINee15fXldeR16gnLCBtaWNfZ29uZTogJ9eU157Xmden16jXldek15XXnyDXoNei15zX
nScsIGNvbmZpZzogJ9eU15TXkteT16jXldeqINeQ15XXqdeo15UnIH07CmNvbnN0IE1PREVfTkFN
RSA9IHsgcG93ZXI6ICfXotecINeh16TXpyDXlNee16LXkdeT15QnLCB1c2I6ICfXnteX15XXkdeo
INeRLVVTQiwg15DXldeT15nXlSDXk9eo15ogVVNCJywgcmFkaW86ICfXqNeX15XXpyDXnteU157X
l9ep15EsINee15PXkdeoINei150g15TXk9eV16DXktecINeR16jXk9eZ15UnIH07CmNvbnN0IENG
RyA9IHsKICBsaW5rOiBbJ3VzYicsICd1ZHAnLCAndGNwJywgJ2VzcG5vdycsICdibGUnXSwgcmF0
ZTogWzgwMDAsIDE2MDAwLCAyMjA1MCwgMzIwMDAsIDQ0MTAwXSwgY29kZWM6IFsncGNtMTYnLCAn
cGNtOCcsICd1bGF3JywgJ2FkcGNtJ10sCiAgZnJhbWVfbXM6IFsxMCwgMjAsIDQwLCA2MF0sIHR4
cHdyOiBbMiwzLDQsNSw2LDcsOCw5LDEwLDExLDEyLDEzLDE0LDE1LDE2LDE3LDE4LDE5LDIwXSwg
Y3B1OiBbODAsIDE2MCwgMjQwXSwKICBnYWluOiBbMCwgMywgNiwgOSwgMTIsIDE1LCAxOCwgMjEs
IDI0LCAyNywgMzBdLCB3aWZpX3BzOiBbJ25vbmUnLCAnbWluJywgJ21heCddLCBjaDogWzEsMiwz
LDQsNSw2LDcsOCw5LDEwLDExLDEyLDEzXSwKICBibGVfcGh5OiBbJzFtJywgJzJtJ10sIHN0cmVh
bTogWzAsIDFdLCBzcmM6IFsnbWljJywgJ3RvbmUnLCAnc2lsZW5jZSddLCByYWRpbzogWzAsIDFd
LAogIHNsZWVwOiBbJ25vbmUnLCAnbGlnaHQ6NScsICdsaWdodDoxMCcsICdkZWVwOjUnLCAnZGVl
cDoxMCcsICdkZWVwOjMwJ10sIGxlZDogWzAsIDFdCn07CmNvbnN0IENGR19VTklUID0geyByYXRl
OiAnSHonLCBmcmFtZV9tczogJ21zJywgdHhwd3I6ICdkQm0nLCBjcHU6ICdNSHonLCBnYWluOiAn
ZEInLCBjaDogJycgfTsKY29uc3QgTElOS19OQU1FID0geyB1c2I6ICdVU0InLCB1ZHA6ICdXaUZp
IFVEUCcsIHRjcDogJ1dpRmkgVENQJywgZXNwbm93OiAnRVNQLU5PVycsIGJsZTogJ0JMRScgfTsK
Y29uc3QgU0lHTkFMX05BTUUgPSB7IHRvbmUxazogJ9eY15XXnyAxIGtIeiDXnteU16jXnten15XX
nCcsIHN3ZWVwOiAn16HXldeV15nXpCAxMDAgSHotOCBrSHonLCBzaWxlbmNlOiAn16nXp9eYJywg
Y2xpY2tzOiAn16fXnNeZ16fXmdedIDEv16lcJycsIHNwZWVjaDogJ9eT15nXkdeV16ggKNeQ16rX
lCDXnteT15HXqCknLCBub25lOiAn15HXnNeZINeQ15XXqiDXnteU157Xl9ep15EnIH07CmNvbnN0
IFBIQVNFX05BTUUgPSB7IHN0YXJ0OiAn157XqteX15nXnCcsIGNvbmZpZzogJ9ep15XXnNeXINeU
15LXk9eo15XXqicsIHNldHRsZTogJ9eU16rXmdeZ16bXkdeV16onLCByZWNvcmQ6ICfXnten15zX
mdeYJywgYW5hbHlzZTogJ9ee16DXqteXJywgd2FpdDogJ9ee157XqteZ158g15zXmicgfTsKY29u
c3QgU1RBVFVTX05BTUUgPSB7IGRvbmU6ICfXlNeh16rXmdeZ150nLCBzdG9wcGVkOiAn16DXotem
16gnLCBydW5uaW5nOiAn16jXpScsIHNuYXBzaG90OiAn16bXmdec15XXnSDXntem15EnLCBlcnJv
cjogJ9ep15LXmdeQ15QnLCBmYWlsZWQ6ICfXoNeb16nXnCcsIHNraXBwZWQ6ICfXk9eV15zXkicg
fTsKLyogPT09PT0gaWNvbnM6IG9uZSBsaW5lIHNldCAobHVjaWRlIHNoYXBlcyksIDE2IHB4LCBz
dHJva2UgMS41ID09PT09ICovCmNvbnN0IElDT05TID0gewogIGNoZWNrOiAnPHBhdGggZD0iTTIw
IDYgOSAxN2wtNS01Ii8+JywgeDogJzxwYXRoIGQ9Ik0xOCA2IDYgMThNNiA2bDEyIDEyIi8+Jywg
cGxheTogJzxwYXRoIGQ9Ik03IDQuNXYxNWwxMi03LjV6Ii8+JywKICB2b2w6ICc8cGF0aCBkPSJN
MTEgNSA2IDlIMnY2aDRsNSA0eiIvPjxwYXRoIGQ9Ik0xNS41IDguNWE1IDUgMCAwIDEgMCA3TTE5
IDVhMTAgMTAgMCAwIDEgMCAxNCIvPicsIHZvbHg6ICc8cGF0aCBkPSJNMTEgNSA2IDlIMnY2aDRs
NSA0eiIvPjxwYXRoIGQ9Im0yMiA5LTYgNk0xNiA5bDYgNiIvPicsCiAgcmVjOiAnPGNpcmNsZSBj
eD0iMTIiIGN5PSIxMiIgcj0iNiIvPicsIHN0b3A6ICc8cmVjdCB4PSI2IiB5PSI2IiB3aWR0aD0i
MTIiIGhlaWdodD0iMTIiIHJ4PSIxLjUiLz4nLCBkb3duOiAnPHBhdGggZD0iTTEyIDN2MTJNNyAx
MGw1IDUgNS01TTUgMjFoMTQiLz4nLAogIHBlbjogJzxwYXRoIGQ9Ik0xNiAzLjVsNC41IDQuNUw4
IDIwLjVIMy41VjE2eiIvPicsIGNoZXY6ICc8cGF0aCBkPSJtMTUgMTgtNi02IDYtNiIvPicsCiAg
c2tpcDogJzxwYXRoIGQ9Ik01IDQuNXYxNWwxMC03LjV6Ii8+PHBhdGggZD0iTTE5IDV2MTQiLz4n
LCBwbHVnOiAnPHBhdGggZD0iTTEyIDIydi01TTkgOFYyTTE1IDhWMk0xOCA4djVhNCA0IDAgMCAx
LTQgNGgtNGE0IDQgMCAwIDEtNC00Vjh6Ii8+JywKICB0ZXN0czogJzxwYXRoIGQ9Ik05IDNoNk0x
MCAzdjZsLTUuNSA5LjVBMiAyIDAgMCAwIDYuMiAyMWgxMS42YTIgMiAwIDAgMCAxLjctMi41TDE0
IDlWM003LjUgMTVoOSIvPicsCiAgYm9hcmRzOiAnPHJlY3QgeD0iNSIgeT0iNSIgd2lkdGg9IjE0
IiBoZWlnaHQ9IjE0IiByeD0iMiIvPjxwYXRoIGQ9Ik05IDEuNVY1TTE1IDEuNVY1TTkgMTl2My41
TTE1IDE5djMuNU0xLjUgOUg1TTEuNSAxNUg1TTE5IDloMy41TTE5IDE1aDMuNSIvPicsCiAgbGl2
ZTogJzxwYXRoIGQ9Ik0yMiAxMmgtNGwtMyA5TDkgM2wtMyA5SDIiLz4nLCByZXN1bHRzOiAnPHJl
Y3QgeD0iMyIgeT0iMyIgd2lkdGg9IjE4IiBoZWlnaHQ9IjE4IiByeD0iMiIvPjxwYXRoIGQ9Ik0z
IDloMThNMyAxNWgxOE05IDN2MTgiLz4nLAogIHNldHRpbmdzOiAnPHBhdGggZD0iTTQgMjF2LTdN
NCAxMFYzTTEyIDIxdi05TTEyIDhWM00yMCAyMXYtNU0yMCAxMlYzTTEgMTRoNk05IDhoNk0xNyAx
Nmg2Ii8+Jwp9Owpjb25zdCBESVJFQ1RJT05BTCA9IHsgc2tpcDogMSwgY2hldjogMSB9Owpjb25z
dCBpY29uID0gKG4sIGNscykgPT4gJzxzdmcgY2xhc3M9ImknICsgKERJUkVDVElPTkFMW25dID8g
JyBmbGlwJyA6ICcnKSArIChjbHMgPyAnICcgKyBjbHMgOiAnJykgKyAnIiB2aWV3Qm94PSIwIDAg
MjQgMjQiIGFyaWEtaGlkZGVuPSJ0cnVlIj4nICsgKElDT05TW25dIHx8ICcnKSArICc8L3N2Zz4n
Owpjb25zdCBST0xFX05BTUUgPSB7IHR4OiAn157Xmden16jXldek15XXnycsIHJ4OiAn15PXldeg
15LXnCcgfTsKY29uc3QgYmRDaGlwID0gKHJvbGUpID0+IHJvbGUgPT09ICd0eCcgPyAnPHNwYW4g
Y2xhc3M9ImJkIG1pYyI+157Xmden16jXldek15XXnzwvc3Bhbj4nIDogcm9sZSA9PT0gJ3J4JyA/
ICc8c3BhbiBjbGFzcz0iYmQgZG5nIj7Xk9eV16DXktecPC9zcGFuPicgOiAnJzsKY29uc3QgU0VS
SUVTID0gWycjNWI4ZGVmJywgJyMzZmI2YjAnLCAnI2Q5YTQ0MScsICcjYTA3YmUwJywgJyNjMGM4
ZDQnLCAnI2QwODc3MCcsICcjN2ZiMGQ4JywgJyNiNWE0NmEnXTsKCi8qID09PT09IGhlbHBlcnMg
PT09PT0gKi8KY29uc3QgJCA9IChpZCkgPT4gZG9jdW1lbnQuZ2V0RWxlbWVudEJ5SWQoaWQpOwpj
b25zdCBlc2MgPSAocykgPT4gU3RyaW5nKHMgPT0gbnVsbCA/ICcnIDogcykucmVwbGFjZSgvWyY8
PiInXS9nLCAoYykgPT4gKHsgJyYnOiAnJmFtcDsnLCAnPCc6ICcmbHQ7JywgJz4nOiAnJmd0Oycs
ICciJzogJyZxdW90OycsICInIjogJyYjMzk7JyB9W2NdKSk7CmNvbnN0IEJJRElfUkUgPSAvKFso
MC05QS1aYS16wrDCtV1bMC05QS1aYS16IC4sOi8rPSUoKcKwwrXihpLiiJLDlyciLV0qWzAtOUEt
WmEteiUpwrAr4oiSLV18WzAtOUEtWmEtel0pLzsKLy8gYW4gdW5iYWxhbmNlZCAoIG9yICkgc3Rh
eXMgb3V0c2lkZSB0aGUgaXNvbGF0ZSwgc28gItei15wgQkFUKyAoMy45MCBWLCDXlNeS15HXnNeU
IDAuNTAgQSkiIHBhaXJzIGl0cyBicmFja2V0cyBpbiB0aGUgSGVicmV3IGZsb3cKZnVuY3Rpb24g
aXNvUnVuKHApIHsKICBjb25zdCBtID0gL14oXHMqKShbXHNcU10qPykoXHMqKSQvLmV4ZWMocCk7
IGNvbnN0IGEgPSBtWzJdOyBpZiAoIWEpIHJldHVybiBlc2MocCk7CiAgY29uc3QgbyA9IChhLm1h
dGNoKC9cKC9nKSB8fCBbXSkubGVuZ3RoLCBjID0gKGEubWF0Y2goL1wpL2cpIHx8IFtdKS5sZW5n
dGg7CiAgaWYgKG8gPT09IGMpIHJldHVybiBtWzFdICsgJzxiZGk+JyArIGVzYyhhKSArICc8L2Jk
aT4nICsgbVszXTsKICBjb25zdCBrID0gbyA+IGMgPyBhLmxhc3RJbmRleE9mKCcoJykgOiBhLmlu
ZGV4T2YoJyknKTsKICByZXR1cm4gbVsxXSArIGlzb1J1bihhLnNsaWNlKDAsIGspKSArIGFba10g
KyBpc29SdW4oYS5zbGljZShrICsgMSkpICsgbVszXTsKfQpmdW5jdGlvbiBiaWRpKHMpIHsgcmV0
dXJuIFN0cmluZyhzID09IG51bGwgPyAnJyA6IHMpLnNwbGl0KEJJRElfUkUpLm1hcCgocCwgaSkg
PT4gaSAlIDIgPyBpc29SdW4ocCkgOiBlc2MocCkpLmpvaW4oJycpOyB9CmNvbnN0IGlzTnVtID0g
KHYpID0+IHR5cGVvZiB2ID09PSAnbnVtYmVyJyAmJiBpc0Zpbml0ZSh2KTsKY29uc3QgY2FtZWwg
PSAoaykgPT4gay5yZXBsYWNlKC9fKFthLXpdKS9nLCAobSwgYykgPT4gYy50b1VwcGVyQ2FzZSgp
KTsKZnVuY3Rpb24gcGljayhvLCAuLi5rZXlzKSB7IGlmICghbykgcmV0dXJuIHVuZGVmaW5lZDsg
Zm9yIChjb25zdCBrIG9mIGtleXMpIHsgaWYgKG9ba10gIT09IHVuZGVmaW5lZCAmJiBvW2tdICE9
PSBudWxsKSByZXR1cm4gb1trXTsgfSByZXR1cm4gdW5kZWZpbmVkOyB9CmZ1bmN0aW9uIHRvYXN0
KG1zZywgYmFkKSB7IGNvbnN0IHQgPSAkKCd0b2FzdCcpOyB0LnRleHRDb250ZW50ID0gbXNnOyB0
LmNsYXNzTmFtZSA9IGJhZCA/ICdiYWQnIDogJyc7IHQuc3R5bGUuZGlzcGxheSA9ICdibG9jayc7
IGNsZWFyVGltZW91dCh0b2FzdC5oKTsgdG9hc3QuaCA9IHNldFRpbWVvdXQoKCkgPT4gdC5zdHls
ZS5kaXNwbGF5ID0gJ25vbmUnLCBiYWQgPyA2MDAwIDogMzUwMCk7IH0KYXN5bmMgZnVuY3Rpb24g
c2FmZShwLCB3aGF0KSB7IHRyeSB7IHJldHVybiBhd2FpdCBwOyB9IGNhdGNoIChlKSB7IHRvYXN0
KCh3aGF0ID8gJ9ep15LXmdeQ15QgKCcgKyB3aGF0ICsgJyk6ICcgOiAnJykgKyBlLm1lc3NhZ2Us
IHRydWUpOyByZXR1cm4gbnVsbDsgfSB9Ci8vIGNhcmQgdGV4dDoge21pY30ve2RvbmdsZX0gLT4g
Y29sb3VyZWQgY2hpcHMsIHt2YWx1ZX0gLT4gdGhlIHN0ZXAgdmFsdWU7IExhdGluL251bWJlciBy
dW5zIGlzb2xhdGVkIChiaWRpKQpmdW5jdGlvbiBndGV4dChzLCB2YWx1ZSkgewogIHJldHVybiBT
dHJpbmcocyA9PSBudWxsID8gJycgOiBzKS5zcGxpdCgvKFx7bWljXH18XHtkb25nbGVcfXxce3Zh
bHVlXH0pLykubWFwKChwKSA9PgogICAgcCA9PT0gJ3ttaWN9JyA/IGJkQ2hpcCgndHgnKSA6IHAg
PT09ICd7ZG9uZ2xlfScgPyBiZENoaXAoJ3J4JykgOiBwID09PSAne3ZhbHVlfScgPyAnPGJkaSBj
bGFzcz0ibnVtIj4nICsgZXNjKHZhbHVlID09IG51bGwgPyAnJyA6IHZhbHVlKSArICc8L2JkaT4n
IDogYmlkaShwKSkuam9pbignJyk7Cn0KLy8gaW4tcGFnZSBkaWFsb2cgKG5vIGFsZXJ0L2NvbmZp
cm0vcHJvbXB0KQpmdW5jdGlvbiBhc2sobXNnLCBva1RleHQsIGNhbmNlbFRleHQsIGRhbmdlcikg
ewogIHJldHVybiBuZXcgUHJvbWlzZSgocmVzKSA9PiB7CiAgICAkKCdkbGdNc2cnKS5pbm5lckhU
TUwgPSBtc2c7CiAgICAkKCdkbGdCdG5zJykuaW5uZXJIVE1MID0gJzxidXR0b24gY2xhc3M9Iicg
KyAoZGFuZ2VyID8gJ3N0b3BidG4nIDogJ3ByaScpICsgJyIgaWQ9ImRsZ09rIiBzdHlsZT0iZm9u
dC1zaXplOjE0cHg7cGFkZGluZzo2cHggMTZweCI+JyArIGVzYyhva1RleHQgfHwgJ9eQ15nXqdeV
16gnKSArICc8L2J1dHRvbj48YnV0dG9uIGlkPSJkbGdObyIgc3R5bGU9ImZvbnQtc2l6ZToxNHB4
O3BhZGRpbmc6NnB4IDE2cHgiPicgKyBlc2MoY2FuY2VsVGV4dCB8fCAn15HXmdeY15XXnCcpICsg
JzwvYnV0dG9uPic7CiAgICAkKCdkbGcnKS5jbGFzc0xpc3QuYWRkKCdvbicpOwogICAgY29uc3Qg
ZG9uZSA9ICh2KSA9PiB7ICQoJ2RsZycpLmNsYXNzTGlzdC5yZW1vdmUoJ29uJyk7IGRvY3VtZW50
LnJlbW92ZUV2ZW50TGlzdGVuZXIoJ2tleWRvd24nLCBrZCk7IHJlcyh2KTsgfTsKICAgIGNvbnN0
IGtkID0gKGUpID0+IHsgaWYgKGUua2V5ID09PSAnRXNjYXBlJykgZG9uZShmYWxzZSk7IH07CiAg
ICBkb2N1bWVudC5hZGRFdmVudExpc3RlbmVyKCdrZXlkb3duJywga2QpOwogICAgJCgnZGxnT2sn
KS5vbmNsaWNrID0gKCkgPT4gZG9uZSh0cnVlKTsgJCgnZGxnTm8nKS5vbmNsaWNrID0gKCkgPT4g
ZG9uZShmYWxzZSk7CiAgICAkKCdkbGdObycpLmZvY3VzKCk7CiAgfSk7Cn0KZnVuY3Rpb24gZm10
TnVtKHYsIGtleSkgewogIGlmICh2ID09PSB1bmRlZmluZWQgfHwgdiA9PT0gbnVsbCB8fCB2ID09
PSAnJykgcmV0dXJuICfigJQnOwogIGlmICh0eXBlb2YgdiA9PT0gJ3N0cmluZycpIHsgY29uc3Qg
biA9IE51bWJlcih2KTsgaWYgKHYudHJpbSgpICE9PSAnJyAmJiBpc0Zpbml0ZShuKSkgdiA9IG47
IGVsc2UgcmV0dXJuIGVzYyh2KTsgfQogIGlmICghaXNOdW0odikpIHJldHVybiBlc2MoSlNPTi5z
dHJpbmdpZnkodikpOwogIGlmIChrZXkgPT09ICdoZWFwJykgcmV0dXJuIChNYXRoLmFicyh2KSA+
IDQwOTYgPyB2IC8gMTAyNCA6IHYpLnRvRml4ZWQoMCk7IC8vIGJ5dGVzIChYU1RBIC8gdjAuMSBo
b3N0KSBvciBLQiAoSDEzKQogIGNvbnN0IGEgPSBNYXRoLmFicyh2KTsKICBjb25zdCBkID0gYSA+
PSAxMDAgPyAwIDogYSA+PSAxMCA/IDEgOiBhID49IDEgPyAyIDogMzsKICByZXR1cm4gKCt2LnRv
Rml4ZWQoZCkpLnRvU3RyaW5nKCkucmVwbGFjZSgnLScsICfiiJInKTsKfQpmdW5jdGlvbiBtZXRy
aWNWYWwobWV0cmljcywga2V5KSB7CiAgaWYgKCFtZXRyaWNzKSByZXR1cm4gdW5kZWZpbmVkOwog
IGxldCB2ID0gcGljayhtZXRyaWNzLCBrZXksIGNhbWVsKGtleSkpOwogIGlmICh2ID09PSB1bmRl
ZmluZWQpIHsKICAgIGNvbnN0IGFsaWFzID0geyBzbnJfZGI6ICdzbnInLCB0aGRfcGN0OiAndGhk
JywgbG9zc19wY3Q6ICdsb3NzJywgZmxvb3JfZGJmczogJ2Zsb29yJywgbGV2ZWxfZGJmczogJ2xl
dmVsJywgcGVha19kYmZzOiAncGVhaycsIHRlbXBfYzogJ3RlbXAnIH07CiAgICBpZiAoYWxpYXNb
a2V5XSkgdiA9IG1ldHJpY3NbYWxpYXNba2V5XV07CiAgICBpZiAodiA9PT0gdW5kZWZpbmVkICYm
IGtleS5zdGFydHNXaXRoKCdyc3NpXycpICYmIG1ldHJpY3MucnNzaSAmJiB0eXBlb2YgbWV0cmlj
cy5yc3NpID09PSAnb2JqZWN0JykgdiA9IG1ldHJpY3MucnNzaVtrZXkuc2xpY2UoNSldOwogIH0K
ICByZXR1cm4gdjsKfQpmdW5jdGlvbiBmbXRGcihmcikgewogIGlmICghZnIpIHJldHVybiAn4oCU
JzsKICBsZXQgcHRzID0gW107CiAgaWYgKEFycmF5LmlzQXJyYXkoZnIpKSBwdHMgPSBmci5tYXAo
KHApID0+IEFycmF5LmlzQXJyYXkocCkgPyBwIDogW3BpY2socCwgJ2h6JywgJ2YnLCAnZnJlcScp
LCBwaWNrKHAsICdkYicsICdkQicsICd2JyldKTsKICBlbHNlIGlmICh0eXBlb2YgZnIgPT09ICdv
YmplY3QnKSBwdHMgPSBPYmplY3Qua2V5cyhmcikubWFwKChrKSA9PiBbTnVtYmVyKGspLCBmcltr
XV0pOwogIHB0cyA9IHB0cy5maWx0ZXIoKHApID0+IHBbMF0gIT0gbnVsbCkuc29ydCgoYSwgYikg
PT4gYVswXSAtIGJbMF0pOwogIGlmICghcHRzLmxlbmd0aCkgcmV0dXJuICfigJQnOwogIHJldHVy
biAnPGRpdiBjbGFzcz0iZnIiPicgKyBwdHMubWFwKChwKSA9PiAocFswXSA+PSAxMDAwID8gKHBb
MF0gLyAxMDAwKSArICdrJyA6IHBbMF0pICsgJzogJyArIGZtdE51bShOdW1iZXIocFsxXSkpICku
am9pbignIMK3ICcpICsgJzwvZGl2Pic7Cn0KLy8gcmV0dXJucyBwbGFpbiB0ZXh0IChjYWxsZXJz
IGVzY2FwZSk7IGxhYmVsIEhlYnJldywgdmFsdWUgaXNvbGF0ZWQgYnkgdGhlIGNoaXAgbWFya3Vw
CmZ1bmN0aW9uIGNmZ0NoaXAoaywgdikgeyByZXR1cm4gKENGR19MQUJFTFtrXSB8fCBrKSArICc6
ICcgKyBjZmdWYWwoaywgdik7IH0KZnVuY3Rpb24gY2ZnQ2hpcEh0bWwoaywgdiwgY2xzKSB7IHJl
dHVybiAnPHNwYW4gY2xhc3M9ImNoaXAnICsgKGNscyA/ICcgJyArIGNscyA6ICcnKSArICciPicg
KyBlc2MoQ0ZHX0xBQkVMW2tdIHx8IGspICsgJzogPGJkaT4nICsgZXNjKGNmZ1ZhbChrLCB2KSkg
KyAnPC9iZGk+PC9zcGFuPic7IH0KZnVuY3Rpb24gZm10VGltZSh0KSB7CiAgaWYgKCF0KSByZXR1
cm4gJ+KAlCc7CiAgY29uc3QgZCA9IG5ldyBEYXRlKHQpOyBpZiAoaXNOYU4oZCkpIHJldHVybiBl
c2ModCk7CiAgY29uc3QgcCA9IChuKSA9PiBTdHJpbmcobikucGFkU3RhcnQoMiwgJzAnKTsKICBy
ZXR1cm4gcChkLmdldERhdGUoKSkgKyAnLicgKyBwKGQuZ2V0TW9udGgoKSArIDEpICsgJyAnICsg
cChkLmdldEhvdXJzKCkpICsgJzonICsgcChkLmdldE1pbnV0ZXMoKSk7Cn0KCi8qID09PT09IG1v
ZGVsID09PT09ICovCmNvbnN0IFMgPSB7IGNhdDogeyBzdGFnZXM6IFtdLCB0ZXN0czogW10gfSwg
YnlJZDoge30sIHN0YXRlOiBudWxsLCBydW5zOiBbXSwgZG9uZToge30sIHNlbDogbnVsbCwgc2Vs
UnVuOiB7fSwgc2NyZWVuOiAndGVzdHMnLCBvcGVuOiB7fSwgdW5pdHM6IHt9LCByZXNPcGVuOiB7
fSwgc2V0dGluZ3M6IG51bGwgfTsKCmZ1bmN0aW9uIG5vcm1SdW5zKHIpIHsKICBsZXQgcnVucyA9
IEFycmF5LmlzQXJyYXkocikgPyByIDogKHIgJiYgKHIucnVucyB8fCByLnJlc3VsdHMgfHwgci5p
dGVtcykpIHx8IFtdOwogIGlmIChyICYmIHIuZG9uZSAmJiB0eXBlb2Ygci5kb25lID09PSAnb2Jq
ZWN0JykgT2JqZWN0LmFzc2lnbihTLmRvbmUsIHIuZG9uZSk7CiAgcmV0dXJuIHJ1bnMubWFwKCh4
KSA9PiAoewogICAgcmF3OiB4LAogICAgaWQ6IHBpY2soeCwgJ3J1bklkJywgJ2lkJywgJ2Rpcics
ICdwYXRoJyksCiAgICB0ZXN0SWQ6IHBpY2soeCwgJ3Rlc3RJZCcsICd0ZXN0JyksCiAgICB0aW1l
OiBwaWNrKHgsICdzdGFydGVkJywgJ3RpbWUnLCAnc3RhcnQnLCAndHMnKSwKICAgIGJvYXJkOiBw
aWNrKHgsICdib2FyZE5pY2snLCAndHhOaWNrJykgfHwgKHguYm9hcmRzICYmIHguYm9hcmRzLnR4
ICYmICh4LmJvYXJkcy50eC5uaWNrIHx8ICh4LmJvYXJkcy50eC5wb3J0ID09PSAncmFkaW8nID8g
J9eT16jXmiDXlNeT15XXoNeS15wnIDogeC5ib2FyZHMudHgucG9ydCkpKSB8fCAoeC50eCAmJiB4
LnR4Lm5pY2spIHx8ICh0eXBlb2YgeC5ib2FyZCA9PT0gJ3N0cmluZycgPyB4LmJvYXJkIDogJycp
IHx8ICcnLAogICAgc3RhdHVzOiBwaWNrKHgsICdzdGF0ZScsICdzdGF0dXMnKSB8fCAnJywKICAg
IG5vdGVzOiB4Lm5vdGVzIHx8ICcnLAogICAgc3dlZXBLZXk6IHBpY2soeCwgJ3N3ZWVwS2V5Jykg
fHwgKHguc3dlZXAgJiYgeC5zd2VlcC5rZXkpIHx8IChBcnJheS5pc0FycmF5KHguc3RlcHMpICYm
IHguc3RlcHNbMF0gJiYgeC5zdGVwc1swXS5rZXkpIHx8IG51bGwsCiAgICBzdGVwczogKEFycmF5
LmlzQXJyYXkoeC5zdGVwcykgPyB4LnN0ZXBzIDogW10pLm1hcChub3JtU3RlcCkKICB9KSkuc29y
dCgoYSwgYikgPT4gU3RyaW5nKGIudGltZSB8fCAnJykubG9jYWxlQ29tcGFyZShTdHJpbmcoYS50
aW1lIHx8ICcnKSkpOwp9CmZ1bmN0aW9uIG5vcm1TdGVwKHMsIGkpIHsKICByZXR1cm4gewogICAg
cmF3OiBzLAogICAgaTogcGljayhzLCAnbicsICdzdGVwJywgJ2luZGV4JykgPz8gKGkgKyAxKSwK
ICAgIGVycjogcy5lcnIgfHwgJycsCiAgICB2YWx1ZTogcGljayhzLCAndmFsdWUnLCAnc3dlZXBW
YWx1ZScsICd4JyksCiAgICBjZmc6IHMuY2ZnIHx8IHMuY29uZmlnIHx8IHt9LAogICAgbWV0cmlj
czogcy5tZXRyaWNzIHx8IHMuYXV0byB8fCB7fSwKICAgIGZpZWxkczogcy5tYW51YWwgfHwgcy5m
aWVsZHMgfHwge30sCiAgICB3YXY6IHBpY2socywgJ3dhdicsICdmaWxlJywgJ3dhdkZpbGUnKQog
IH07Cn0KZnVuY3Rpb24gYm9hcmRzKCkgeyByZXR1cm4gKFMuc3RhdGUgJiYgUy5zdGF0ZS5ib2Fy
ZHMpIHx8IFtdOyB9CmZ1bmN0aW9uIGJvYXJkQnkocm9sZSkgeyByZXR1cm4gYm9hcmRzKCkuZmlu
ZCgoYikgPT4gKGIucm9sZSB8fCAoYi5zdGEgJiYgYi5zdGEucm9sZSkpID09PSByb2xlKTsgfQpm
dW5jdGlvbiB0eEluZm8oKSB7CiAgY29uc3QgdHggPSBib2FyZEJ5KCd0eCcpOyBpZiAodHgpIHJl
dHVybiB7IGI6IHR4LCBzdGE6IHR4LnN0YSB8fCB7fSwgdmlhOiAnJyB9OwogIGNvbnN0IHJ4ID0g
Ym9hcmRCeSgncngnKTsgY29uc3QgcnMgPSByeCAmJiByeC5zdGE7CiAgY29uc3QgcmVsYXllZCA9
IChyeCAmJiByeC5yZW1vdGUpIHx8IChycyAmJiAocnMudHggfHwgcnMudHhTdGEgfHwgcnMucGVl
clN0YSkpOwogIGlmIChyZWxheWVkKSByZXR1cm4geyBiOiBudWxsLCBzdGE6IHJlbGF5ZWQsIHZp
YTogJ9eT16jXmiDXlNeT15XXoNeS15wnIH07CiAgcmV0dXJuIHsgYjogbnVsbCwgc3RhOiBudWxs
LCB2aWE6ICcnIH07Cn0KZnVuY3Rpb24gYWN0aXZlUnVuKCkgeyBjb25zdCByID0gUy5zdGF0ZSAm
JiBTLnN0YXRlLnJ1bjsgcmV0dXJuIHIgJiYgKHIuYWN0aXZlICE9PSBmYWxzZSkgJiYgKCFyLnN0
YXRlIHx8IHIuc3RhdGUgPT09ICdydW5uaW5nJykgJiYgcGljayhyLCAndGVzdElkJywgJ3Rlc3Qn
KSA/IHIgOiBudWxsOyB9CgovKiA9PT09PSBuYXYgPT09PT0gKi8KZG9jdW1lbnQucXVlcnlTZWxl
Y3RvckFsbCgnI3NpZGUgYScpLmZvckVhY2goKGEpID0+IGEub25jbGljayA9ICgpID0+IHNob3co
YS5kYXRhc2V0LnMpKTsKZnVuY3Rpb24gc2hvdyhzKSB7CiAgUy5zY3JlZW4gPSBzOwogIGRvY3Vt
ZW50LnF1ZXJ5U2VsZWN0b3JBbGwoJyNzaWRlIGEnKS5mb3JFYWNoKChhKSA9PiBhLmNsYXNzTGlz
dC50b2dnbGUoJ29uJywgYS5kYXRhc2V0LnMgPT09IHMpKTsKICBkb2N1bWVudC5xdWVyeVNlbGVj
dG9yQWxsKCcuc2NyJykuZm9yRWFjaCgoeCkgPT4geC5jbGFzc0xpc3QudG9nZ2xlKCdvbicsIHgu
aWQgPT09ICdzLScgKyBzKSk7CiAgaWYgKHMgPT09ICdyZXN1bHRzJykgbG9hZFJlc3VsdHMoKS50
aGVuKHJlbmRlclJlc3VsdHMpOwogIGlmIChzID09PSAnYm9hcmRzJykgcmVuZGVyQm9hcmRzKCk7
CiAgaWYgKHMgPT09ICdsaXZlJykgeyByZW5kZXJMaXZlQ2ZnKCk7IGRyYXdMaXZlKCk7IH0KICBp
ZiAocyA9PT0gJ3NldHRpbmdzJykgcmVuZGVyU2V0dGluZ3MoKTsKICBpZiAocyA9PT0gJ3Rlc3Rz
JykgeyByZW5kZXJUcmVlKCk7IHJlbmRlckRldGFpbCgpOyB9CiAgbG9jYXRpb24uaGFzaCA9IHM7
Cn0KY29uc3QgU0NSRUVOUyA9IFsndGVzdHMnLCAnYm9hcmRzJywgJ2xpdmUnLCAncmVzdWx0cycs
ICdzZXR0aW5ncyddOwoKLyogPT09PT0gc2V0dGluZ3Mgc2NyZWVuIChVNykgPT09PT0gKi8KLy8g
djAuMzogdGhlIGN1dC1jYWJsZSBzd2l0Y2ggaXMgZ29uZS4gVGhlIG1pYyBpcyBvbiBhIHJlZ3Vs
YXIgVVNCIGNhYmxlOyB0aGUgYXBwIHNheXMgd2hlbiB0byBwbHVnIGFuZCB1bnBsdWcgaXQuCmZ1
bmN0aW9uIHJlbmRlclNldHRpbmdzKCkgewogIGNvbnN0IHN0ID0gUy5zdGF0ZSB8fCB7fTsKICBs
ZXQgaCA9ICc8aDEgc3R5bGU9Im1hcmdpbi1ib3R0b206OHB4Ij7XlNeS15PXqNeV16o8L2gxPic7
CiAgaCArPSAnPGRpdiBjbGFzcz0ib3B0Ij4nICsgaWNvbigncGx1ZycpICsgJzxkaXY+PGI+15vX
kdecIFVTQiDXqNeS15nXnCDXnCcgKyBiZENoaXAoJ3R4JykgKyAnPC9iPjxkaXYgY2xhc3M9InNt
IG11Ij7XnNek16DXmSDXnteT15nXk9eqINeW16jXnSDXlNeQ16TXnNeZ16fXpteZ15Qg16rXkteZ
15Mg15zXoNeq16cg15DXqiDXlC1VU0IsINeV15DXl9eo15kg15TXnteT15nXk9eUINec15fXkdeo
INeR15fXlteo15QuINeU15nXkCDXnteW15TXlCDXnNeR15Mg16nXotep15nXqiDXkNeqINeW15Qu
PC9kaXY+PC9kaXY+PC9kaXY+JzsKICBoICs9ICc8ZGl2IGNsYXNzPSJvcHQiPjxkaXY+PGI+16rX
mden15nXmdeqINeU16rXldem15DXldeqPC9iPjxkaXYgY2xhc3M9InNtIG11Ij48YmRpIGNsYXNz
PSJsdHIiPicgKyBlc2Moc3QucmVzdWx0c0RpciB8fCAnJykgKyAnPC9iZGk+PC9kaXY+PC9kaXY+
PC9kaXY+JzsKICBpZiAoc3QuZGVtbykgewogICAgY29uc3Qgc20gPSBzaW1TdGF0ZSgpOwogICAg
aCArPSAnPGgxIHN0eWxlPSJtYXJnaW46MzJweCAwIDhweCI+16HXmdee15XXnNem15nXlCAo157X
pteRINeU15PXktee15QpPC9oMT48ZGl2IGNsYXNzPSJtdSBzbSIgc3R5bGU9Im1hcmdpbi1ib3R0
b206MTJweCI+15DXmdefINec15XXl9eV16og15DXnteZ16rXmdeZ150uINeU15vXpNeq15XXqNeZ
150g157Xk9ee15nXnSDXkNeqINee15Qg16nXlNeZ15PXmdeZ150g16nXnNeaINei15XXqdeV16ou
PC9kaXY+PGRpdiBjbGFzcz0ic2ltIj4nICsKICAgICAgJzxidXR0b24gZGF0YS1zaW09InVzYiIg
Y2xhc3M9IicgKyAoc20udXNiID8gJ29uJyA6ICcnKSArICciIHN0eWxlPSJmb250LXNpemU6MTNw
eDtwYWRkaW5nOjRweCAxMnB4Ij5VU0Ig16nXnCDXlNee15nXp9eo15XXpNeV1586ICcgKyAoc20u
dXNiID8gJ9ee15fXldeR16gnIDogJ9ee16DXldeq16cnKSArICc8L2J1dHRvbj4nICsKICAgICAg
JzxidXR0b24gZGF0YS1zaW09InN1cHBseSIgY2xhc3M9IicgKyAoc20uc3VwcGx5ID8gJ29uJyA6
ICcnKSArICciIHN0eWxlPSJmb250LXNpemU6MTNweDtwYWRkaW5nOjRweCAxMnB4Ij7Xodek16c6
ICcgKyAoc20uc3VwcGx5ID8gJ9eT15XXnNenJyA6ICfXm9eR15XXmScpICsgJzwvYnV0dG9uPjwv
ZGl2Pic7CiAgfQogICQoJ3NldFBhZCcpLmlubmVySFRNTCA9IGg7CiAgd2lyZVNpbSgkKCdzZXRQ
YWQnKSk7Cn0KCi8qID09PT09IHRvcCBiYXIgPT09PT0gKi8KZnVuY3Rpb24gcmVuZGVyVG9wKCkg
ewogIGNvbnN0IHN0ID0gUy5zdGF0ZSB8fCB7fTsKICBjb25zdCB0ID0gdHhJbmZvKCk7IGNvbnN0
IHJ4ID0gYm9hcmRCeSgncngnKTsKICBjb25zdCB0cyA9IHQuc3RhIHx8IHt9OwogIGNvbnN0IHR4
T2sgPSAhISh0LmIgPyB0LmIub2sgIT09IGZhbHNlIDogdC5zdGEpOwogIGNvbnN0IGxrID0gdHMu
bGluayB8fCAodHMuY2ZnICYmIHRzLmNmZy5saW5rKTsKICBjb25zdCB0eFBhcnRzID0gW3QuYiA/
IHQuYi5uaWNrIHx8IHQuYi5wb3J0IDogJycsIHQuYiAmJiB0LmIubmljayA/IHQuYi5wb3J0IDog
JycsIGxrID8gKExJTktfTkFNRVtsa10gfHwgbGspIDogJycsIGlzTnVtKHRzLnRlbXBDKSA/IGZt
dE51bSh0cy50ZW1wQykgKyAnIMKwQycgOiAnJywgdC52aWFdLmZpbHRlcihCb29sZWFuKTsKICAk
KCdzdFR4JykuaW5uZXJIVE1MID0gJzxzcGFuIGNsYXNzPSJkb3QgJyArICh0eE9rID8gJ29uJyA6
ICcnKSArICciPjwvc3Bhbj4nICsgYmRDaGlwKCd0eCcpICsgJzxzcGFuPicgKyAodHhQYXJ0cy5s
ZW5ndGggPyB0eFBhcnRzLm1hcCgoeCkgPT4gJzxiZGk+JyArIGVzYyh4KSArICc8L2JkaT4nKS5q
b2luKCcgwrcgJykgOiAn15zXkCDXoNeo15DXlCcpICsgJzwvc3Bhbj4nOwogIGNvbnN0IHJzID0g
KHJ4ICYmIHJ4LnN0YSkgfHwge307CiAgJCgnc3RSeCcpLmlubmVySFRNTCA9ICc8c3BhbiBjbGFz
cz0iZG90ICcgKyAocnggJiYgcngub2sgIT09IGZhbHNlID8gJ29uJyA6ICcnKSArICciPjwvc3Bh
bj4nICsgYmRDaGlwKCdyeCcpICsgJzxzcGFuPicgKwogICAgKHJ4ID8gW3J4Lm5pY2sgfHwgcngu
cG9ydCwgcngubmljayA/IHJ4LnBvcnQgOiAnJywgcnMucGVlciA/IChycy5wZWVyID09PSAnY29u
bmVjdGVkJyA/ICfXnteX15XXkdeoINec157Xmden16jXldek15XXnycgOiBycy5wZWVyID09PSAn
c2VhcmNoaW5nJyA/ICfXnteX16TXqSDXnteZ16fXqNeV16TXldefJyA6ICfXkdec15kg157Xmden
16jXldek15XXnycpIDogJyddLmZpbHRlcihCb29sZWFuKS5tYXAoKHgpID0+ICc8YmRpPicgKyBl
c2MoeCkgKyAnPC9iZGk+Jykuam9pbignIMK3ICcpIDogJ9ec15Ag157Xl9eV15HXqCcpICsgJzwv
c3Bhbj4nOwogIGNvbnN0IGxvc3MgPSBsb3NzUGN0KHJzKTsKICAkKCdzdExpbmsnKS5pbm5lckhU
TUwgPSByeCAmJiBycy5wZWVyID09PSAnY29ubmVjdGVkJyA/ICfXp9ec15nXmNeUIDxiZGkgY2xh
c3M9Im51bSI+JyArIGZtdE51bShycy5yc3NpKSArICcgZEJtPC9iZGk+IMK3INeQ15XXkdeT158g
PGJkaSBjbGFzcz0ibnVtIj4nICsgZm10TnVtKGxvc3MpICsgJyAlPC9iZGk+IMK3INen16bXkSA8
YmRpIGNsYXNzPSJudW0iPicgKyBmbXROdW0ocnMua2JwcykgKyAnIGticHM8L2JkaT4nIDogJyc7
CiAgbGV0IGRoID0gJyc7CiAgaWYgKHN0LmRlbW8pIHsKICAgIGNvbnN0IHNtID0gc2ltU3RhdGUo
KTsKICAgIGRoID0gJzxzcGFuIGNsYXNzPSJzaW0iPjxzcGFuIGNsYXNzPSJiYWRnZSI+15TXk9eS
157XlDwvc3Bhbj48c3BhbiBjbGFzcz0ibXUgeHMiPteh15nXnteV15zXpteZ15Q6PC9zcGFuPjxi
dXR0b24gZGF0YS1zaW09InVzYiIgY2xhc3M9IicgKyAoc20udXNiID8gJ29uJyA6ICcnKSArICci
PlVTQiDXqdecINeU157Xmden16jXldek15XXnzogJyArIChzbS51c2IgPyAn157Xl9eV15HXqCcg
OiAn157XoNeV16rXpycpICsgJzwvYnV0dG9uPicgKwogICAgICAnPGJ1dHRvbiBkYXRhLXNpbT0i
c3VwcGx5IiBjbGFzcz0iJyArIChzbS5zdXBwbHkgPyAnb24nIDogJycpICsgJyI+16HXpNenOiAn
ICsgKHNtLnN1cHBseSA/ICfXk9eV15zXpycgOiAn15vXkdeV15knKSArICc8L2J1dHRvbj48L3Nw
YW4+JzsKICB9CiAgaWYgKCQoJ3N0RGVtbycpLmlubmVySFRNTCAhPT0gZGgpIHsgJCgnc3REZW1v
JykuaW5uZXJIVE1MID0gZGg7IHdpcmVTaW0oJCgnc3REZW1vJykpOyB9CiAgJCgndmVyJykudGV4
dENvbnRlbnQgPSBzdC52ZXJzaW9uID8gJ3YnICsgc3QudmVyc2lvbiA6ICcnOwp9Ci8vIGRlbW8g
c2ltdWxhdGlvbiBzdGF0ZTogaG9zdCBtYXkgcmVwb3J0IGl0IGFzIHN0YXRlLnNpbSB7dXNiLHN1
cHBseX07IGVsc2UgcmVtZW1iZXIgd2hhdCB3ZSBzZW50CmNvbnN0IFNJTSA9IHsgdXNiOiB0cnVl
LCBzdXBwbHk6IHRydWUgfTsKZnVuY3Rpb24gc2ltU3RhdGUoKSB7IGNvbnN0IHMgPSBTLnN0YXRl
ICYmIFMuc3RhdGUuc2ltOyByZXR1cm4gcyAmJiB0eXBlb2YgcyA9PT0gJ29iamVjdCcgPyB7IHVz
YjogISFzLnVzYiwgc3VwcGx5OiAhIXMuc3VwcGx5IH0gOiBTSU07IH0KZnVuY3Rpb24gd2lyZVNp
bShyb290KSB7CiAgcm9vdC5xdWVyeVNlbGVjdG9yQWxsKCdbZGF0YS1zaW1dJykuZm9yRWFjaCgo
YikgPT4gYi5vbmNsaWNrID0gYXN5bmMgKCkgPT4gewogICAgY29uc3QgayA9IGIuZGF0YXNldC5z
aW07IGNvbnN0IG9uID0gIXNpbVN0YXRlKClba107CiAgICBjb25zdCByID0gYXdhaXQgc2FmZShr
ID09PSAndXNiJyA/IGFwaS5kZW1vVXNiKG9uKSA6IGFwaS5kZW1vU3VwcGx5KG9uKSwgJ9eh15nX
nteV15zXpteZ15QnKTsKICAgIGlmIChyKSB7IFNJTVtrXSA9IG9uOyBpZiAoUy5zdGF0ZSAmJiBT
LnN0YXRlLnNpbSkgUy5zdGF0ZS5zaW1ba10gPSBvbjsgdG9hc3QoayA9PT0gJ3VzYicgPyAob24g
PyAnVVNCINep15wg15TXnteZ16fXqNeV16TXldefINeX15XXkdeoICjXodeZ157Xldec16bXmdeU
KScgOiAnVVNCINep15wg15TXnteZ16fXqNeV16TXldefINeg15XXqtenICjXodeZ157Xldec16bX
mdeUKScpIDogKG9uID8gJ9eU16HXpNenINeU15XXk9ec16cgKNeh15nXnteV15zXpteZ15QpJyA6
ICfXlNeh16TXpyDXm9eV15HXlCAo16HXmdee15XXnNem15nXlCknKSk7IH0KICAgIHBvbGwoKTsK
ICB9KTsKfQpjb25zdCBsb3NzSGlzdCA9IHt9OwpmdW5jdGlvbiBsb3NzUGN0KHN0YSkgewogIGlm
ICghc3RhKSByZXR1cm4gdW5kZWZpbmVkOwogIGlmIChpc051bShzdGEubG9zc1BjdCkpIHJldHVy
biBzdGEubG9zc1BjdDsKICBjb25zdCByeCA9IHN0YS5yeFBrdHMsIGxvID0gc3RhLmxvc3RQa3Rz
OyBpZiAoIWlzTnVtKHJ4KSB8fCAhaXNOdW0obG8pKSByZXR1cm4gdW5kZWZpbmVkOwogIGNvbnN0
IHByZXYgPSBsb3NzSGlzdC5wOyBsb3NzSGlzdC5wID0geyByeCwgbG8gfTsKICBpZiAocHJldiAm
JiByeCA+PSBwcmV2LnJ4ICYmIGxvID49IHByZXYubG8pIHsgY29uc3QgZCA9IChyeCAtIHByZXYu
cngpICsgKGxvIC0gcHJldi5sbyk7IGlmIChkID4gMCkgeyBsb3NzSGlzdC52ID0gMTAwICogKGxv
IC0gcHJldi5sbykgLyBkOyByZXR1cm4gbG9zc0hpc3QudjsgfSByZXR1cm4gbG9zc0hpc3Qudjsg
fQogIHJldHVybiByeCArIGxvID4gMCA/IDEwMCAqIGxvIC8gKHJ4ICsgbG8pIDogMDsKfQoKLyog
PT09PT0gdGVzdHMgc2NyZWVuID09PT09ICovCmZ1bmN0aW9uIHJlbmRlclRyZWUoKSB7CiAgY29u
c3QgZWwgPSAkKCd0cmVlJyk7IGxldCBoID0gJyc7CiAgY29uc3QgYXIgPSBhY3RpdmVSdW4oKTsg
Y29uc3QgYXJUZXN0ID0gYXIgJiYgcGljayhhciwgJ3Rlc3RJZCcsICd0ZXN0Jyk7CiAgZm9yIChj
b25zdCBzdCBvZiBTLmNhdC5zdGFnZXMpIHsKICAgIGNvbnN0IHRzID0gUy5jYXQudGVzdHMuZmls
dGVyKCh0KSA9PiBTdHJpbmcodC5zdGFnZSkgPT09IFN0cmluZyhzdC5pZCkpLnNvcnQoKGEsIGIp
ID0+IChhLm5lZWRzX2dlYXIgPyAxIDogMCkgLSAoYi5uZWVkc19nZWFyID8gMSA6IDApKTsKICAg
IGNvbnN0IGRuID0gdHMuZmlsdGVyKCh0KSA9PiBTLmRvbmVbdC5pZF0pLmxlbmd0aDsKICAgIGNv
bnN0IG9wZW4gPSBTLm9wZW5bc3QuaWRdICE9PSB1bmRlZmluZWQgPyBTLm9wZW5bc3QuaWRdIDog
KHRzLnNvbWUoKHQpID0+IHQuaWQgPT09IFMuc2VsIHx8IHQuaWQgPT09IGFyVGVzdCkpOwogICAg
aCArPSAnPGRpdiBjbGFzcz0ic3RnIj48ZGl2IGNsYXNzPSJoJyArIChvcGVuID8gJyBvcCcgOiAn
JykgKyAnIiBkYXRhLXN0PSInICsgZXNjKHN0LmlkKSArICciPicgKyBpY29uKCdjaGV2JykgKyAn
PGI+JyArIGVzYyhzdC5uYW1lKSArICc8L2I+PHNwYW4gY2xhc3M9Im51bSB4cyI+JyArIGRuICsg
Jy8nICsgdHMubGVuZ3RoICsgJzwvc3Bhbj48L2Rpdj4nOwogICAgaWYgKG9wZW4pIGZvciAoY29u
c3QgdCBvZiB0cykgewogICAgICBjb25zdCBsYXN0ID0gcnVuc0Zvcih0LmlkKVswXTsgY29uc3Qg
c2tpcHBlZCA9IGxhc3QgJiYgbGFzdC5zdGF0dXMgPT09ICdza2lwcGVkJyAmJiAhUy5kb25lW3Qu
aWRdOwogICAgICBjb25zdCB0YWcgPSBhclRlc3QgPT09IHQuaWQgPyAnPHNwYW4gY2xhc3M9InRh
ZyBydW4iPteo16U8L3NwYW4+JyA6IHNraXBwZWQgPyAnPHNwYW4gY2xhc3M9InRhZyI+15PXldec
15I8L3NwYW4+JyA6IHQubmVlZHNfZ2VhciA/ICc8c3BhbiBjbGFzcz0idGFnIiB0aXRsZT0iJyAr
IGVzYyh0Lm5lZWRzX2dlYXIpICsgJyI+15PXldeo16kg16bXmdeV15M8L3NwYW4+JyA6ICcnOwog
ICAgICBoICs9ICc8ZGl2IGNsYXNzPSJ0aScgKyAoUy5zZWwgPT09IHQuaWQgPyAnIG9uJyA6ICcn
KSArICciIGRhdGEtdD0iJyArIGVzYyh0LmlkKSArICciPjxzcGFuIGNsYXNzPSJjayI+JyArIChT
LmRvbmVbdC5pZF0gPyBpY29uKCdjaGVjaycpIDogJycpICsgJzwvc3Bhbj48c3BhbiBjbGFzcz0i
dHQiPicgKyBiaWRpKHQudGl0bGUpICsgJzwvc3Bhbj4nICsgdGFnICsKICAgICAgICAoYXJUZXN0
ICE9PSB0LmlkID8gJzxidXR0b24gY2xhc3M9InNrIiBkYXRhLXNraXA9IicgKyBlc2ModC5pZCkg
KyAnIiB0aXRsZT0i15PXnNeSINei15wg15TXkdeT15nXp9eUIj4nICsgaWNvbignc2tpcCcpICsg
JzwvYnV0dG9uPicgOiAnJykgKyAnPC9kaXY+JzsKICAgIH0KICAgIGggKz0gJzwvZGl2Pic7CiAg
fQogIGVsLmlubmVySFRNTCA9IGg7CiAgZWwucXVlcnlTZWxlY3RvckFsbCgnW2RhdGEtc2tpcF0n
KS5mb3JFYWNoKChiKSA9PiBiLm9uY2xpY2sgPSAoZSkgPT4geyBlLnN0b3BQcm9wYWdhdGlvbigp
OyBza2lwVGVzdChiLmRhdGFzZXQuc2tpcCk7IH0pOwogIGVsLnF1ZXJ5U2VsZWN0b3JBbGwoJy5o
JykuZm9yRWFjaCgoeCkgPT4geC5vbmNsaWNrID0gKCkgPT4geyBjb25zdCBpZCA9IHguZGF0YXNl
dC5zdDsgY29uc3QgdHMgPSBTLmNhdC50ZXN0cy5maWx0ZXIoKHQpID0+IFN0cmluZyh0LnN0YWdl
KSA9PT0gaWQpOyBjb25zdCBjdXIgPSBTLm9wZW5baWRdICE9PSB1bmRlZmluZWQgPyBTLm9wZW5b
aWRdIDogdHMuc29tZSgodCkgPT4gdC5pZCA9PT0gUy5zZWwpOyBTLm9wZW5baWRdID0gIWN1cjsg
cmVuZGVyVHJlZSgpOyB9KTsKICBlbC5xdWVyeVNlbGVjdG9yQWxsKCcudGknKS5mb3JFYWNoKCh4
KSA9PiB4Lm9uY2xpY2sgPSAoKSA9PiB7IFMuc2VsID0geC5kYXRhc2V0LnQ7IHJlbmRlclRyZWUo
KTsgcmVuZGVyRGV0YWlsKCk7IH0pOwp9CmZ1bmN0aW9uIHJ1bnNGb3IodGVzdElkKSB7IHJldHVy
biBTLnJ1bnMuZmlsdGVyKChyKSA9PiByLnRlc3RJZCA9PT0gdGVzdElkKTsgfQpmdW5jdGlvbiBz
dGVwQ29sS2V5KHQsIHJ1bikgeyByZXR1cm4gKHQuc3dlZXAgJiYgdC5zd2VlcC5rZXkpIHx8IChy
dW4gJiYgcnVuLnN3ZWVwS2V5KSB8fCBudWxsOyB9Ci8vIFVJLXNpZGUgcHJlZmxpZ2h0LCBtaXJy
b3JzIHRoZSBob3N0J3MgKHNwZWMgIkJlZm9yZSB0aGUgcnVuIik7IHRoZSBob3N0IHN0aWxsIGhh
cyB0aGUgZmluYWwgd29yZApmdW5jdGlvbiBydW5CbG9jayh0KSB7CiAgY29uc3QgYXIgPSBhY3Rp
dmVSdW4oKTsgaWYgKGFyKSByZXR1cm4gcGljayhhciwgJ3Rlc3RJZCcsICd0ZXN0JykgPT09IHQu
aWQgPyAnJyA6ICfXkdeT15nXp9eUINeQ15fXqNeqINeo16bXlCDXoteb16nXmdeVLic7CiAgY29u
c3QgcnggPSBib2FyZEJ5KCdyeCcpOyBjb25zdCBzdCA9IFMuc3RhdGUgfHwge307CiAgaWYgKCFT
LnN0YXRlKSByZXR1cm4gJ9eQ15nXnyDXl9eZ15HXldeoINec16rXldeb16DXlC4nOwogIGlmICgh
cngpIHJldHVybiAn15TXk9eV16DXktecINec15Ag157Xl9eV15HXqC4g15fXkdeoINeQ15XXqteV
INeRLVVTQiAo15zXqdeV16DXmdeqICLXnNeV15fXldeqINeV16bXqNeZ15HXlCIpLic7CiAgY29u
c3QgZncgPSByeC5mdyB8fCAocnguc3RhICYmIHJ4LnN0YS5mdyk7IGlmIChzdC5md0V4cGVjdGVk
ICYmIGZ3ICYmIGZ3ICE9PSBzdC5md0V4cGVjdGVkKSByZXR1cm4gJ9eS16jXodeqINeU16rXldeb
16DXlCDXkdeT15XXoNeS15wg15nXqdeg15QuINem16jXldeRINeQ15XXqteVINee15fXk9epLic7
CiAgY29uc3QgbW9kZSA9IHQubW9kZSB8fCAncmFkaW8nOyBjb25zdCB0eCA9IGJvYXJkQnkoJ3R4
Jyk7CiAgaWYgKG1vZGUgPT09ICd1c2InICYmICF0eCAmJiAhKHQucHJlcCB8fCBbXSkuc29tZSgo
YykgPT4gYy53YWl0ID09PSAnbWljX3VzYl9vbicpKSByZXR1cm4gJ9eU157Xmden16jXldek15XX
nyDXnNeQINeg16jXkNeUINeRLVVTQi4g15fXkdeoINeQ15XXqteVINeR15vXkdecIFVTQi4nOwog
IGlmIChtb2RlID09PSAncmFkaW8nICYmICEodC5wcmVwIHx8IFtdKS5zb21lKChjKSA9PiBjLndh
aXQgPT09ICdtaWNfbGluaycpICYmICEocnguc3RhICYmIHJ4LnN0YS5wZWVyID09PSAnY29ubmVj
dGVkJykpIHJldHVybiAn15TXnteZ16fXqNeV16TXldefINec15Ag157Xl9eV15HXqCDXnNeT15XX
oNeS15wg15HXqNeT15nXlS4nOwogIHJldHVybiAnJzsKfQpmdW5jdGlvbiBzdGVwVmFsdWVUZXh0
KHQsIGcpIHsKICBpZiAoZy52YWx1ZSA9PT0gdW5kZWZpbmVkIHx8IGcudmFsdWUgPT09IG51bGwg
fHwgZy52YWx1ZSA9PT0gJycpIHJldHVybiAnJzsKICBjb25zdCBrID0gdC5zd2VlcCAmJiB0LnN3
ZWVwLmtleTsgcmV0dXJuIGsgPyBjZmdWYWwoaywgZy52YWx1ZSkgOiBTdHJpbmcoZy52YWx1ZSkg
KyAodC5tYW51YWxfc3dlZXAgJiYgTUFOVUFMW3QubWFudWFsX3N3ZWVwLmZpZWxkXSAmJiBNQU5V
QUxbdC5tYW51YWxfc3dlZXAuZmllbGRdWzFdICE9PSAn15jXp9eh15gnID8gJyAnICsgTUFOVUFM
W3QubWFudWFsX3N3ZWVwLmZpZWxkXVsxXSA6ICcnKTsKfQpmdW5jdGlvbiBndWlkZUtleShhcikg
eyBjb25zdCBnID0gYXIgJiYgYXIuZ3VpZGU7IHJldHVybiBnID8gSlNPTi5zdHJpbmdpZnkoW3Bp
Y2soYXIsICdpZCcsICdydW5JZCcpLCBnLmNhcmQsIGcua2luZCwgZy53YWl0LCBnLnRleHQsIGcu
ZXJyLCBnLnN0ZXAsIGcucm91bmRdKSA6ICcnOyB9CmNvbnN0IEcgPSB7IGtleTogJycsIHByZXY6
IG51bGwsIG9rVW50aWw6IDAsIG9rVGV4dDogJycgfTsKCmZ1bmN0aW9uIHJlbmRlckRldGFpbCgp
IHsKICBjb25zdCB0ID0gUy5ieUlkW1Muc2VsXTsgY29uc3QgZWwgPSAkKCdkZXQnKTsKICBpZiAo
IXQpIHsgZWwuaW5uZXJIVE1MID0gJzxkaXYgY2xhc3M9ImVtcHR5Ij7XkdeX16gg15HXk9eZ16fX
lCDXnteU16jXqdeZ157XlC48L2Rpdj4nOyByZXR1cm47IH0KICBjb25zdCBhciA9IGFjdGl2ZVJ1
bigpOyBjb25zdCBydW5uaW5nID0gYXIgJiYgcGljayhhciwgJ3Rlc3RJZCcsICd0ZXN0JykgPT09
IHQuaWQ7CiAgY29uc3QgcnVucyA9IHJ1bnNGb3IodC5pZCk7CiAgbGV0IHJ1biA9IG51bGw7CiAg
aWYgKHJ1bm5pbmcpIHJ1biA9IHJ1bnMuZmluZCgocikgPT4gU3RyaW5nKHIuaWQpID09PSBTdHJp
bmcocGljayhhciwgJ2lkJywgJ3J1bklkJykpKSB8fCBudWxsOwogIGVsc2UgeyBjb25zdCB3YW50
ID0gUy5zZWxSdW5bdC5pZF07IHJ1biA9IHJ1bnMuZmluZCgocikgPT4gci5pZCA9PT0gd2FudCkg
fHwgcnVuc1swXSB8fCBudWxsOyB9CiAgbGV0IGggPSAnPGRpdiBjbGFzcz0iZ2NhcmQiIGlkPSJn
Y2FyZCI+JyArIChydW5uaW5nID8gZ3VpZGVIdG1sKHQsIGFyKSA6IGJlZm9yZUh0bWwodCkpICsg
JzwvZGl2Pic7CiAgLy8gYmVsb3cgdGhlIGNhcmQ6IHBhc3QgcnVucyArIGNvbGxhcHNlZCByZXN1
bHRzICsgZG9uZSBtYXJrCiAgaCArPSAnPGRpdiBjbGFzcz0iYmVsb3cgcm93IHNtIj4nOwogIGlm
ICghcnVubmluZyAmJiBydW5zLmxlbmd0aCkgaCArPSAnPHNwYW4gY2xhc3M9Im11Ij7XqNeZ16bX
lDo8L3NwYW4+PHNlbGVjdCBpZD0icnVuU2VsIj4nICsgcnVucy5tYXAoKHIpID0+ICc8b3B0aW9u
IHZhbHVlPSInICsgZXNjKHIuaWQpICsgJyInICsgKHJ1biAmJiByLmlkID09PSBydW4uaWQgPyAn
IHNlbGVjdGVkJyA6ICcnKSArICc+JyArIGVzYyhmbXRUaW1lKHIudGltZSkpICsgKHIuYm9hcmQg
PyAnIMK3ICcgKyBlc2Moci5ib2FyZCkgOiAnJykgKyAnIMK3ICcgKyByLnN0ZXBzLmxlbmd0aCAr
ICcg16bXoteT15nXnScgKyAoci5zdGF0dXMgJiYgci5zdGF0dXMgIT09ICdkb25lJyA/ICcgwrcg
JyArIGVzYyhTVEFUVVNfTkFNRVtyLnN0YXR1c10gfHwgci5zdGF0dXMpIDogJycpICsgJzwvb3B0
aW9uPicpLmpvaW4oJycpICsgJzwvc2VsZWN0Pic7CiAgaCArPSAnPHNwYW4gc3R5bGU9ImZsZXg6
MSI+PC9zcGFuPjxsYWJlbCBjbGFzcz0icm93Ij48aW5wdXQgdHlwZT0iY2hlY2tib3giIGlkPSJj
RG9uZSInICsgKFMuZG9uZVt0LmlkXSA/ICcgY2hlY2tlZCcgOiAnJykgKyAnPiDXodee158g15vX
kdeV16bXojwvbGFiZWw+PC9kaXY+JzsKICBpZiAocnVuKSB7CiAgICBjb25zdCBvcGVuID0gUy5y
ZXNPcGVuW3QuaWRdID8gJyBvcGVuJyA6ICcnOwogICAgaCArPSAnPGRldGFpbHMgY2xhc3M9InJl
cyIgaWQ9InJlc0RldCInICsgb3BlbiArICc+PHN1bW1hcnk+16rXldem15DXldeqINeU15HXk9eZ
16fXlCA8c3BhbiBjbGFzcz0ibnVtIj4oJyArIHJ1bi5zdGVwcy5sZW5ndGggKyAnKTwvc3Bhbj48
L3N1bW1hcnk+JzsKICAgIGggKz0gcnVuLnN0ZXBzLmxlbmd0aCA/IHN0ZXBUYWJsZSh0LCBydW4p
IDogJzxkaXYgY2xhc3M9ImVtcHR5Ij7XoteV15Mg15DXmdefINem16LXk9eZ150uPC9kaXY+JzsK
ICAgIGggKz0gJzxkaXYgc3R5bGU9Im1hcmdpbi10b3A6MTBweCI+PGRpdiBjbGFzcz0ibXUgc20i
PteU16LXqNeV16og15zXqNeZ16bXlDwvZGl2Pjx0ZXh0YXJlYSBpZD0icnVuTm90ZXMiIHJvd3M9
IjIiIHN0eWxlPSJ3aWR0aDoxMDAlIj4nICsgZXNjKHJ1bi5ub3RlcykgKyAnPC90ZXh0YXJlYT48
L2Rpdj48L2RldGFpbHM+JzsKICB9CiAgZWwuaW5uZXJIVE1MID0gaDsKICB3aXJlR3VpZGUodCwg
YXIsIHJ1bm5pbmcpOwogIGNvbnN0IHJzID0gJCgncnVuU2VsJyk7IGlmIChycykgcnMub25jaGFu
Z2UgPSAoKSA9PiB7IFMuc2VsUnVuW3QuaWRdID0gcnMudmFsdWU7IHJlbmRlckRldGFpbCgpOyB9
OwogIGNvbnN0IHJkID0gJCgncmVzRGV0Jyk7IGlmIChyZCkgcmQub250b2dnbGUgPSAoKSA9PiB7
IFMucmVzT3Blblt0LmlkXSA9IHJkLm9wZW47IH07CiAgJCgnY0RvbmUnKS5vbmNoYW5nZSA9IGFz
eW5jIChlKSA9PiB7IGNvbnN0IHYgPSBlLnRhcmdldC5jaGVja2VkOyBjb25zdCByID0gYXdhaXQg
c2FmZShhcGkuZG9uZSh0LmlkLCB2KSwgJ9eh15nXnteV158nKTsgaWYgKHIpIHsgUy5kb25lW3Qu
aWRdID0gdjsgcmVuZGVyVHJlZSgpOyB9IGVsc2UgZS50YXJnZXQuY2hlY2tlZCA9ICF2OyB9Owog
IGNvbnN0IHJuID0gJCgncnVuTm90ZXMnKTsgaWYgKHJuKSBybi5vbmNoYW5nZSA9IGFzeW5jICgp
ID0+IHsgY29uc3QgciA9IGF3YWl0IHNhZmUoYXBpLnN0ZXAocnVuLmlkLCAwLCB7IG5vdGVzOiBy
bi52YWx1ZSB9KSwgJ9ep157Xmdeo16og15TXoteo15XXqicpOyBpZiAocikgeyBydW4ubm90ZXMg
PSBybi52YWx1ZTsgdG9hc3QoJ9eU15TXoteo15XXqiDXoNep157XqNeVJyk7IH0gfTsKICB3aXJl
U3RlcFRhYmxlKGVsLCB0LCBydW4pOwp9Ci8vIHRlc3Qgb3JkZXIgPSB0aGUgbGlzdCBvcmRlciAo
c3RhZ2UsIHRoZW4gY2F0YWxvZyBvcmRlciwgZ2Vhci1uZWVkaW5nIHRlc3RzIGxhc3QpCmZ1bmN0
aW9uIG9yZGVyZWRUZXN0cygpIHsKICBjb25zdCBvdXQgPSBbXTsKICBmb3IgKGNvbnN0IHN0IG9m
IFMuY2F0LnN0YWdlcykgb3V0LnB1c2goLi4uUy5jYXQudGVzdHMuZmlsdGVyKCh0KSA9PiBTdHJp
bmcodC5zdGFnZSkgPT09IFN0cmluZyhzdC5pZCkpLnNvcnQoKGEsIGIpID0+IChhLm5lZWRzX2dl
YXIgPyAxIDogMCkgLSAoYi5uZWVkc19nZWFyID8gMSA6IDApKSk7CiAgZm9yIChjb25zdCB0IG9m
IFMuY2F0LnRlc3RzKSBpZiAoIW91dC5pbmNsdWRlcyh0KSkgb3V0LnB1c2godCk7CiAgcmV0dXJu
IG91dDsKfQpmdW5jdGlvbiBuZXh0VGVzdElkKGlkKSB7IGNvbnN0IG8gPSBvcmRlcmVkVGVzdHMo
KTsgY29uc3QgaSA9IG8uZmluZEluZGV4KCh0KSA9PiB0LmlkID09PSBpZCk7IGZvciAobGV0IGsg
PSBpICsgMTsgayA8IG8ubGVuZ3RoOyBrKyspIGlmICghUy5kb25lW29ba10uaWRdKSByZXR1cm4g
b1trXS5pZDsgcmV0dXJuIG9baSArIDFdID8gb1tpICsgMV0uaWQgOiBpZDsgfQpmdW5jdGlvbiBn
dG9wSHRtbCh0KSB7CiAgY29uc3QgbyA9IG9yZGVyZWRUZXN0cygpOyBjb25zdCBpID0gby5pbmRl
eE9mKHQpOyBjb25zdCBzdCA9IFMuY2F0LnN0YWdlcy5maW5kKChzKSA9PiBTdHJpbmcocy5pZCkg
PT09IFN0cmluZyh0LnN0YWdlKSk7CiAgcmV0dXJuICc8ZGl2IGNsYXNzPSJndG9wIj48c3Bhbj7X
kdeT15nXp9eUIDxiZGkgY2xhc3M9Im51bSI+JyArIChpICsgMSkgKyAnPC9iZGk+INee16rXldea
IDxiZGkgY2xhc3M9Im51bSI+JyArIG8ubGVuZ3RoICsgJzwvYmRpPjwvc3Bhbj4nICsgKHN0ID8g
JzxzcGFuIGNsYXNzPSJzZXAiPsK3PC9zcGFuPjxiPicgKyBiaWRpKHN0Lm5hbWUpICsgJzwvYj4n
IDogJycpICsgJzxzcGFuIGNsYXNzPSJzcCI+PC9zcGFuPjxzcGFuIGNsYXNzPSJsdHIgeHMiPicg
KyBlc2ModC5pZCkgKyAnPC9zcGFuPjwvZGl2Pic7Cn0KLy8gc2tpcCBhIHdob2xlIHRlc3Q6IHJ1
bm5pbmcgLT4gaXQgZW5kcyBhcyBza2lwcGVkIChob3N0IHB1dHMgdGhlIGJvYXJkIGJhY2spLCBl
bHNlIGEgInNraXBwZWQiIHJlY29yZDsgdGhlbiB0aGUgbmV4dCB0ZXN0CmFzeW5jIGZ1bmN0aW9u
IHNraXBUZXN0KGlkKSB7CiAgY29uc3QgYXIgPSBhY3RpdmVSdW4oKTsgY29uc3QgcnVubmluZyA9
IGFyICYmIHBpY2soYXIsICd0ZXN0SWQnLCAndGVzdCcpID09PSBpZDsKICBpZiAocnVubmluZyAm
JiAhYXdhaXQgYXNrKCfXnNeT15zXkiDXotecINeU15HXk9eZ16fXlCDXlNeW15U/INee15Qg16nX
m9eR16gg16DXnteT15Mg16DXqdee16gsINeV15TXkdeT15nXp9eUINeq16HXldee158gIteT15XX
nNeSIi4g15DXpNep16gg15zXlNeo15nXpSDXkNeV16rXlCDXkNeX16gg15vXmi4nLCAn15PXnNeS
JywgJ9eU157XqdeaINeR15HXk9eZ16fXlCcpKSByZXR1cm47CiAgY29uc3QgciA9IGF3YWl0IHNh
ZmUoYXBpLnNraXBUZXN0KGlkKSwgJ9eU15PXmdec15XXkicpOyBpZiAoIXIpIHJldHVybjsKICBp
ZiAocnVubmluZykgeyBTLmFmdGVyU2tpcCA9IGlkOyB0b2FzdCgn157Xk9ec15IuICcgKyAn15DX
nSDXpteo15nXmiwg15TXkNek15zXmden16bXmdeUINeq15HXp9epINec15TXl9eW15nXqCDXkNeq
INeU157Xmden16jXldek15XXnyDXnNee16bXkSDXqNeS15nXnC4nKTsgcG9sbCgpOyByZXR1cm47
IH0KICB0b2FzdCgn15TXkdeT15nXp9eUINeh15XXnteg15QgIteT15XXnNeSIicpOwogIGF3YWl0
IGxvYWRSZXN1bHRzKCk7IFMuc2VsID0gbmV4dFRlc3RJZChpZCk7IHJlbmRlclRyZWUoKTsgcmVu
ZGVyRGV0YWlsKCk7Cn0KLyogPT09PT0gd2lyaW5nIGRpYWdyYW1zIChjYXRhbG9nOiB3aXJpbmcg
e2RpYWdyYW0sIHN0ZXBzfSkgPT09PT0gKi8KZnVuY3Rpb24gd2lyaW5nT2YodCkgeyBjb25zdCB3
ID0gdCAmJiB0LndpcmluZzsgcmV0dXJuIHcgJiYgKHcuZGlhZ3JhbSB8fCAody5zdGVwcyAmJiB3
LnN0ZXBzLmxlbmd0aCkpID8gdyA6IG51bGw7IH0KZnVuY3Rpb24gd2lyZUh0bWwodywgc2lkZSkg
ewogIGNvbnN0IHN2ZyA9IHdpcmluZ1N2Zyh3LmRpYWdyYW0pOwogIGNvbnN0IHN0ZXBzID0gKHcu
c3RlcHMgfHwgW10pLm1hcCgocykgPT4gJzxsaT48c3Bhbj4nICsgd3RleHQocykgKyAnPC9zcGFu
PjwvbGk+Jykuam9pbignJyk7CiAgcmV0dXJuICc8ZGl2IGNsYXNzPSJ3aXJlJyArIChzaWRlID8g
JyBzaWRlJyA6ICcnKSArICciPjxkaXY+JyArIChzdmcgfHwgJzxkaXYgY2xhc3M9ImVtcHR5Ij7X
kNeZ158g16nXqNeY15XXmCDXnNeX15nXkdeV16gg15TXlteULjwvZGl2PicpICsgJzwvZGl2Pjxk
aXY+PGRpdiBjbGFzcz0id3QiPteQ15nXmiDXnteX15HXqNeZ1508L2Rpdj4nICsgKHN0ZXBzID8g
JzxvbD4nICsgc3RlcHMgKyAnPC9vbD4nIDogJzxkaXYgY2xhc3M9Im11IHNtIj7XkNeZ158g16bX
oteT15nXnS48L2Rpdj4nKSArICc8L2Rpdj48L2Rpdj4nOwp9Ci8vIHN0ZXAgdGV4dDogbGlrZSBj
YXJkIHRleHQsIHBsdXMgamFjayBuYW1lcyAoQ09NIC8gbUEgLyBWzqkgLyBCQVQrIC8gQkFU4oiS
KSBhcyBzbWFsbCBMVFIga2V5Y2FwcwpmdW5jdGlvbiB3dGV4dChzKSB7IHJldHVybiBTdHJpbmco
cyA9PSBudWxsID8gJycgOiBzKS5zcGxpdCgvKFxiQ09NXGJ8XGJtQVxifFbOqXxWXC/OqXxcYkJB
VFwrfFxiQkFUW+KIki1dKS8pLm1hcCgocCwgaSkgPT4gaSAlIDIgPyAnPHNwYW4gY2xhc3M9Impr
Ij4nICsgZXNjKHApICsgJzwvc3Bhbj4nIDogZ3RleHQocCkpLmpvaW4oJycpOyB9CmZ1bmN0aW9u
IG9wZW5XaXJpbmcodCkgewogIGNvbnN0IHcgPSB3aXJpbmdPZih0KTsgaWYgKCF3KSByZXR1cm47
CiAgJCgncnVuTW9kYWxJbicpLmlubmVySFRNTCA9ICc8ZGl2IGNsYXNzPSJyb3ciIHN0eWxlPSJt
YXJnaW4tYm90dG9tOjE2cHgiPjxoMSBzdHlsZT0iZmxleDoxIj7XkNeZ15og157Xl9eR16jXmded
IMK3ICcgKyBiaWRpKHQudGl0bGUpICsgJzwvaDE+PGJ1dHRvbiBpZD0icm1DbG9zZSI+JyArIGlj
b24oJ3gnKSArICfXodeS15XXqDwvYnV0dG9uPjwvZGl2PicgKyB3aXJlSHRtbCh3LCB0cnVlKTsK
ICAkKCdydW5Nb2RhbCcpLmNsYXNzTGlzdC5hZGQoJ29uJyk7CiAgY29uc3QgY2xvc2UgPSAoKSA9
PiAkKCdydW5Nb2RhbCcpLmNsYXNzTGlzdC5yZW1vdmUoJ29uJyk7CiAgJCgncm1DbG9zZScpLm9u
Y2xpY2sgPSBjbG9zZTsgJCgncnVuTW9kYWwnKS5vbmNsaWNrID0gKGUpID0+IHsgaWYgKGUudGFy
Z2V0ID09PSAkKCdydW5Nb2RhbCcpKSBjbG9zZSgpOyB9Owp9Ci8vIGNsZWFuIHNjaGVtYXRpYyBk
cmF3aW5nczsgTFRSIGNvb3JkaW5hdGVzLCBIZWJyZXcgbGFiZWxzOyByZWQgLyBibGFjayB3aXJl
czsgYm9hcmRzIG1hcmtlZCB3aXRoIHRoZWlyIHN0aWNrZXIgY29sb3VyCmZ1bmN0aW9uIHdpcmlu
Z1N2ZyhpZCkgewogIGNvbnN0IEQgPSB7IHVzYjogMSwgZG9uZ2xlX3VzYjogMSwgc3VwcGx5OiAx
LCBzdXBwbHlfbWV0ZXJzOiAxLCBzY29wZTogMSwgcmFkaW86IDEsIGJhdHRlcnk6IDEgfTsgaWYg
KCFEW2lkXSkgcmV0dXJuICcnOwogIGNvbnN0IFJFRCA9ICcjZTU0ODRkJywgQkxLID0gJyMwYTBh
MGEnLCBVU0IgPSAnIzhiOGI5MycsIExCTCA9ICcjYTFhMWE2JywgVFhUID0gJyNlZGVkZWQnLCBC
T1ggPSAnIzIzMjMyNScsIExOID0gJ3JnYmEoMjM3LDIzNywyMzcsLjE4KSc7CiAgY29uc3QgSCA9
IGlkID09PSAnc2NvcGUnID8gNDAwIDogMzMwOyBsZXQgcyA9ICcnOwogIGNvbnN0IHQgPSAoeCwg
eSwgc3RyLCBvKSA9PiAnPHRleHQgeD0iJyArIHggKyAnIiB5PSInICsgeSArICciIGZpbGw9Iicg
KyAoKG8gJiYgby5jKSB8fCBMQkwpICsgJyIgZm9udC1zaXplPSInICsgKChvICYmIG8uZnMpIHx8
IDEyKSArICciIHRleHQtYW5jaG9yPSInICsgKChvICYmIG8uYSkgfHwgJ21pZGRsZScpICsgJyIn
ICsgKG8gJiYgby53ID8gJyBmb250LXdlaWdodD0iJyArIG8udyArICciJyA6ICcnKSArIChvICYm
IG8ubHRyID8gJyBkaXJlY3Rpb249Imx0ciIgZm9udC1mYW1pbHk9IkNhc2NhZGlhIE1vbm8sQ29u
c29sYXMsbW9ub3NwYWNlIicgOiAnJykgKyAnPicgKyBlc2Moc3RyKSArICc8L3RleHQ+JzsKICBj
b25zdCBib3ggPSAoeCwgeSwgdywgaCwgdGl0bGUsIHN1YikgPT4gJzxyZWN0IHg9IicgKyB4ICsg
JyIgeT0iJyArIHkgKyAnIiB3aWR0aD0iJyArIHcgKyAnIiBoZWlnaHQ9IicgKyBoICsgJyIgcng9
IjgiIGZpbGw9IicgKyBCT1ggKyAnIiBzdHJva2U9IicgKyBMTiArICciLz4nICsgdCh4ICsgdyAv
IDIsIHkgKyAyMiwgdGl0bGUsIHsgYzogVFhULCBmczogMTMsIHc6IDUwMCB9KSArIChzdWIgPyB0
KHggKyB3IC8gMiwgeSArIDQwLCBzdWIsIHsgZnM6IDExIH0pIDogJycpOwogIGNvbnN0IHdpcmUg
PSAoZCwgYywgZGFzaCkgPT4gKGMgPT09IEJMSyA/ICc8cGF0aCBkPSInICsgZCArICciIGZpbGw9
Im5vbmUiIHN0cm9rZT0iIzZiNmI3MiIgc3Ryb2tlLXdpZHRoPSI1LjUiIHN0cm9rZS1saW5lY2Fw
PSJyb3VuZCIgc3Ryb2tlLWxpbmVqb2luPSJyb3VuZCIvPicgOiAnJykgKwogICAgJzxwYXRoIGQ9
IicgKyBkICsgJyIgZmlsbD0ibm9uZSIgc3Ryb2tlPSInICsgYyArICciIHN0cm9rZS13aWR0aD0i
JyArIChjID09PSBVU0IgPyA0IDogMykgKyAnIiBzdHJva2UtbGluZWNhcD0icm91bmQiIHN0cm9r
ZS1saW5lam9pbj0icm91bmQiJyArIChkYXNoID8gJyBzdHJva2UtZGFzaGFycmF5PSI3IDYiJyA6
ICcnKSArICcvPic7CiAgY29uc3QgamFjayA9ICh4LCB5LCBuYW1lLCBjKSA9PiAnPGNpcmNsZSBj
eD0iJyArIHggKyAnIiBjeT0iJyArIHkgKyAnIiByPSI2IiBmaWxsPSIjMTQxNDE1IiBzdHJva2U9
IicgKyAoYyB8fCBMTikgKyAnIiBzdHJva2Utd2lkdGg9IjIiLz4nICsgdCh4LCB5IC0gMTEsIG5h
bWUsIHsgZnM6IDEwLCBsdHI6IDEsIGM6IFRYVCB9KTsKICBjb25zdCBwYWQgPSAoeCwgeSwgbmFt
ZSkgPT4gJzxyZWN0IHg9IicgKyAoeCAtIDkpICsgJyIgeT0iJyArICh5IC0gNSkgKyAnIiB3aWR0
aD0iMTgiIGhlaWdodD0iMTAiIHJ4PSIyIiBmaWxsPSIjYzlhMjRhIi8+JyArICc8cmVjdCB4PSIn
ICsgKHggLSAxOSkgKyAnIiB5PSInICsgKHkgKyAxMCkgKyAnIiB3aWR0aD0iMzgiIGhlaWdodD0i
MTYiIHJ4PSIzIiBmaWxsPSIjMTQxNDE1Ii8+JyArIHQoeCwgeSArIDIyLCBuYW1lLCB7IGZzOiAx
MCwgbHRyOiAxLCBjOiBUWFQgfSk7CiAgY29uc3QgYm9hcmQgPSAoeCwgeSwgbWljKSA9PiAnPHJl
Y3QgeD0iJyArIHggKyAnIiB5PSInICsgeSArICciIHdpZHRoPSIxMTIiIGhlaWdodD0iNjYiIHJ4
PSI2IiBmaWxsPSIjMWQyYTIyIiBzdHJva2U9IicgKyBMTiArICciLz4nICsKICAgICc8cmVjdCB4
PSInICsgKHggKyA4KSArICciIHk9IicgKyAoeSArIDgpICsgJyIgd2lkdGg9IjI4IiBoZWlnaHQ9
IjE0IiByeD0iMyIgZmlsbD0iJyArIChtaWMgPyAnI2ZmNmI2YicgOiAnIzZhYTlmZicpICsgJyIv
PicgKwogICAgJzxyZWN0IHg9IicgKyAoeCArIDQ0KSArICciIHk9IicgKyAoeSAtIDgpICsgJyIg
d2lkdGg9IjI0IiBoZWlnaHQ9IjEyIiByeD0iMiIgZmlsbD0iIzlhOWFhMiIvPicgKwogICAgdCh4
ICsgNzAsIHkgKyAyMCwgbWljID8gJ9ee15nXp9eo15XXpNeV158nIDogJ9eT15XXoNeS15wnLCB7
IGM6IG1pYyA/ICcjZmY4ZjhmJyA6ICcjOGRiZGZmJywgZnM6IDEzLCB3OiA2MDAgfSkgKyB0KHgg
KyA1NiwgeSArIDQwLCBtaWMgPyAnWElBTyBTMyBTZW5zZScgOiAnWElBTyBTMycsIHsgZnM6IDEw
LCBsdHI6IDEgfSkgKyB0KHggKyA1NiwgeSArIDU2LCBtaWMgPyAn157Xk9eR16fXlCDXkNeT15XX
nteUJyA6ICfXnteT15HXp9eUINeb15fXldec15QnLCB7IGZzOiAxMCB9KTsKICBjb25zdCBhbnQg
PSAoeCwgeSkgPT4gJzxwYXRoIGQ9Ik0nICsgeCArICcgJyArIHkgKyAndi0zMCIgc3Ryb2tlPSIn
ICsgVFhUICsgJyIgc3Ryb2tlLXdpZHRoPSIyIi8+PGNpcmNsZSBjeD0iJyArIHggKyAnIiBjeT0i
JyArICh5IC0gMzIpICsgJyIgcj0iMyIgZmlsbD0iJyArIFRYVCArICciLz4nICsgdCh4ICsgNiwg
eSAtIDQwLCAn15DXoNeY16DXlCBVLkZMJywgeyBmczogMTAsIGE6ICdzdGFydCcgfSk7CiAgLy8g
Zml4ZWQgc2xvdHM6IEJCIHRvcC1sZWZ0LCBtZXRlciBBIHRvcC1jZW50cmUsIHN1cHBseSAvIExp
UG8gdG9wLXJpZ2h0OyBkb25nbGUgYm90dG9tLWxlZnQsIG1pYyBib3R0b20tY2VudHJlLCBtZXRl
ciBCIGJvdHRvbS1yaWdodAogIGNvbnN0IEJCID0gKCkgPT4gJzxyZWN0IHg9IjE2IiB5PSIyMCIg
d2lkdGg9IjEzMiIgaGVpZ2h0PSI4NCIgcng9IjYiIGZpbGw9IicgKyBCT1ggKyAnIiBzdHJva2U9
IicgKyBMTiArICciLz48cmVjdCB4PSIyNiIgeT0iMzAiIHdpZHRoPSIxMTIiIGhlaWdodD0iNjIi
IHJ4PSIzIiBmaWxsPSIjMTQxNDE1Ii8+JyArIHQoODIsIDY2LCAnQkInLCB7IGM6IFRYVCwgZnM6
IDE1LCB3OiA2MDAsIGx0cjogMSB9KSArCiAgICAnPHBhdGggZD0iTTYgMTA0aDE1MmwtMTAgMTJI
MTZ6IiBmaWxsPSIjMmMyYzJmIiBzdHJva2U9IicgKyBMTiArICciLz4nICsgdCgxMTAsIDEzMiwg
J9ee15fXqdeRINeg15nXmdeTJywgeyBmczogMTEgfSk7CiAgY29uc3QgbWljID0gKHBvd2VyT25s
eSkgPT4gYm9hcmQoMjM2LCAyMDYsIHRydWUpICsgKHBvd2VyT25seSA/ICcnIDogJycpICsgcGFk
KDI2MiwgMjg2LCAnQkFUKycpICsgcGFkKDMyMiwgMjg2LCAnQkFU4oiSJykgKyAnPHBhdGggZD0i
TTI0NiAyODZoOTYiIHN0cm9rZT0iJyArIExOICsgJyIgc3Ryb2tlLWRhc2hhcnJheT0iMiAzIi8+
JyArIHQoMTcwLCAzMDAsICfXlNek15PXmdedINeR15LXkSDXlNec15XXlycsIHsgZnM6IDEwIH0p
OwogIGNvbnN0IGRvbmdsZSA9ICgpID0+IGJvYXJkKDMwLCAyMDYsIGZhbHNlKTsKICBjb25zdCBz
dXBwbHkgPSAobGlwbykgPT4gbGlwbyA/ICc8cmVjdCB4PSI0MjAiIHk9IjI2IiB3aWR0aD0iMTI0
IiBoZWlnaHQ9IjcwIiByeD0iMTAiIGZpbGw9IiMyYTI2MjAiIHN0cm9rZT0iJyArIExOICsgJyIv
PicgKyB0KDQ4MiwgNTQsICfXodeV15zXnNeqIExpUG8nLCB7IGM6IFRYVCwgZnM6IDEzLCB3OiA1
MDAgfSkgKyB0KDQ4MiwgNzQsICczLjcgVicsIHsgZnM6IDExLCBsdHI6IDEgfSkgKyBqYWNrKDQ1
MiwgOTYsICcrJywgUkVEKSArIGphY2soNTEyLCA5NiwgJ+KIkicsICcjOWE5YWEyJykKICAgIDog
Ym94KDQyMCwgMjAsIDEyNCwgODIsICfXodek16cg157XoteR15PXlCcsICcnKSArICc8cmVjdCB4
PSI0MzYiIHk9IjQ2IiB3aWR0aD0iOTIiIGhlaWdodD0iMjIiIHJ4PSIzIiBmaWxsPSIjMWMxNzEw
Ii8+JyArIHQoNDgyLCA2MiwgJzMuOTAgVicsIHsgYzogJyNlM2EyM2InLCBmczogMTMsIGx0cjog
MSwgdzogNTAwIH0pICsgamFjayg0NTIsIDEwMiwgJysnLCBSRUQpICsgamFjayg1MTIsIDEwMiwg
J+KIkicsICcjOWE5YWEyJyk7CiAgY29uc3QgbWV0ZXJBID0gKCkgPT4gYm94KDIxNiwgMTQsIDE1
MiwgOTYsICfXnteV15PXkyBBJywgJ9eW16jXnSwg15HXmNeV16gnKSArIGphY2soMjUwLCA5Niwg
J0NPTScsICcjOWE5YWEyJykgKyBqYWNrKDI5MiwgOTYsICdtQScsIFJFRCkgKyBqYWNrKDMzNCwg
OTYsICdWzqknKTsKICBjb25zdCBtZXRlckIgPSAoKSA9PiBib3goNDIwLCAxOTYsIDEyNCwgOTYs
ICfXnteV15PXkyBCJywgJ9ee16rXlywg15HXnten15HXmdecJykgKyBqYWNrKDQ1MiwgMjc4LCAn
Q09NJywgJyM5YTlhYTInKSArIGphY2soNTEyLCAyNzgsICdWzqknLCBSRUQpOwogIGNvbnN0IHVz
Yk1pYyA9IChkYXNoKSA9PiB3aXJlKCdNMTUwIDcwIEMyMDAgNzAgMjAwIDE2MCAyOTAgMTYwIEwy
OTAgMTk4JywgVVNCLCBkYXNoKSArIHQoMTkwLCAxNTAsIGRhc2ggPyAnVVNCINec16TXmSDXlNeQ
16TXnNeZ16fXpteZ15QnIDogJ1VTQi1DJywgeyBmczogMTAgfSk7CiAgY29uc3QgdXNiRG9uZ2xl
ID0gKCkgPT4gd2lyZSgnTTYwIDExNiBMNjAgMTk4JywgVVNCKSArIHQoNzAsIDE2NiwgJ1VTQi1D
JywgeyBmczogMTAsIGE6ICdzdGFydCcgfSk7CiAgY29uc3Qgc3JjWCA9IDQ1Miwgc3JjWSA9IChs
aXBvKSA9PiBsaXBvID8gOTYgOiAxMDI7CiAgY29uc3QgZGlyZWN0ID0gKGxpcG8pID0+IHdpcmUo
J00nICsgc3JjWCArICcgJyArIHNyY1kobGlwbykgKyAnIEM0NTIgMTgwIDI2MiAyMDAgMjYyIDI4
MCcsIFJFRCkgKyB3aXJlKCdNNTEyICcgKyBzcmNZKGxpcG8pICsgJyBDNTEyIDE1MCA0MDAgMTUw
IDM5OCAyMDAgTDM5OCAyNzAgQzM5OCAyOTYgMzUwIDI5NiAzMjIgMjkyJywgQkxLKTsKICBjb25z
dCBzZXJpZXMgPSAobGlwbykgPT4gd2lyZSgnTScgKyBzcmNYICsgJyAnICsgc3JjWShsaXBvKSAr
ICcgQzQ1MiAxNTAgMjkyIDE1MCAyOTIgMTAyJywgUkVEKSArIHdpcmUoJ00yNTAgMTAyIEMyNTAg
MTcwIDI0MCAyNTAgMjYyIDI4MCcsIFJFRCkgKyB3aXJlKCdNNTEyICcgKyBzcmNZKGxpcG8pICsg
JyBDNTEyIDE1MCA0MDAgMTUwIDM5OCAyMDAgTDM5OCAyNzAgQzM5OCAyOTYgMzUwIDI5NiAzMjIg
MjkyJywgQkxLKTsKICBjb25zdCBwYXJhbGxlbEIgPSAoKSA9PiB3aXJlKCdNNTEyIDI4NCBDNTEy
IDMyMCAzMDAgMzMwIDI2NiAyOTInLCBSRUQpICsgd2lyZSgnTTQ1MiAyODQgQzQ1MiAzMTAgMzYw
IDMxMiAzMjYgMjkyJywgQkxLKTsKICBpZiAoaWQgPT09ICd1c2InKSBzID0gQkIoKSArIGRvbmds
ZSgpICsgdXNiRG9uZ2xlKCkgKyBib2FyZCgyMzYsIDIwNiwgdHJ1ZSkgKyB1c2JNaWMoZmFsc2Up
OwogIGVsc2UgaWYgKGlkID09PSAnZG9uZ2xlX3VzYicpIHMgPSBCQigpICsgZG9uZ2xlKCkgKyB1
c2JEb25nbGUoKSArIGJvYXJkKDIzNiwgMjA2LCB0cnVlKSArIHVzYk1pYyhmYWxzZSk7CiAgZWxz
ZSBpZiAoaWQgPT09ICdzdXBwbHknKSBzID0gQkIoKSArIGRvbmdsZSgpICsgdXNiRG9uZ2xlKCkg
KyBzdXBwbHkoZmFsc2UpICsgbWljKCkgKyB1c2JNaWModHJ1ZSkgKyBkaXJlY3QoZmFsc2UpOwog
IGVsc2UgaWYgKGlkID09PSAnc3VwcGx5X21ldGVycycgfHwgaWQgPT09ICdzY29wZScpIHMgPSBC
QigpICsgZG9uZ2xlKCkgKyB1c2JEb25nbGUoKSArIHN1cHBseShmYWxzZSkgKyBtZXRlckEoKSAr
IG1pYygpICsgbWV0ZXJCKCkgKyB1c2JNaWModHJ1ZSkgKyBzZXJpZXMoZmFsc2UpICsgcGFyYWxs
ZWxCKCk7CiAgZWxzZSBpZiAoaWQgPT09ICdiYXR0ZXJ5JykgcyA9IEJCKCkgKyBkb25nbGUoKSAr
IHVzYkRvbmdsZSgpICsgc3VwcGx5KHRydWUpICsgbWV0ZXJBKCkgKyBtaWMoKSArIHNlcmllcyh0
cnVlKTsKICBlbHNlIGlmIChpZCA9PT0gJ3JhZGlvJykgewogICAgcyA9IEJCKCkgKyBkb25nbGUo
KSArIHVzYkRvbmdsZSgpICsgYW50KDEzMCwgMjE0KSArIHN1cHBseShmYWxzZSkgKyBtaWMoKSAr
IGRpcmVjdChmYWxzZSkgKyBhbnQoMzQwLCAyMTQpICsKICAgICAgJzxwYXRoIGQ9Ik0xNTAgMTcw
cS04IDEyIDAgMjRNMTYyIDE2MnEtMTQgMjAgMCA0ME0zMjAgMTcwcTggMTIgMCAyNE0zMDggMTYy
cTE0IDIwIDAgNDAiIGZpbGw9Im5vbmUiIHN0cm9rZT0iI2UzYTIzYiIgc3Ryb2tlLXdpZHRoPSIx
LjUiIHN0cm9rZS1kYXNoYXJyYXk9IjMgNCIvPicgKwogICAgICB0KDIzNSwgMTg2LCAn16jXk9eZ
15UnLCB7IGZzOiAxMiwgYzogVFhUIH0pICsgdCgyOTIsIDE2MCwgJ9eo15fXldenINeeLUJCJywg
eyBmczogMTAgfSkgKyB0KDQ4MiwgMTMwLCAn15DXlSBMaVBvJywgeyBmczogMTAgfSk7CiAgfQog
IGlmIChpZCA9PT0gJ3Njb3BlJykgewogICAgcyArPSBib3goMjQsIDMzMCwgMTYwLCA2MiwgJ9eh
16fXldekLCDXoteo15XXpSAxJywgJ9ek16jXldeRINei15wg16TXk9eZINeU16HXldec15zXlCcp
ICsKICAgICAgd2lyZSgnTTE4NCAzNTIgQzIzMCAzNTIgMjUwIDMzMCAyNjIgMjkyJywgJyNlM2Ey
M2InKSArICc8Y2lyY2xlIGN4PSIyNjIiIGN5PSIyOTAiIHI9IjQiIGZpbGw9IiNlM2EyM2IiLz4n
ICsgdCgyMTQsIDMzMCwgJ9en16bXlCDXlNek16jXldeRJywgeyBmczogMTAgfSkgKwogICAgICB3
aXJlKCdNMTg0IDM3MiBDMjYwIDM4NCAzMzAgMzcyIDMyNiAyOTQnLCBCTEspICsgdCgzMDAsIDM5
MiwgJ9eq16TXodeg15nXqiDXkNeT157XlCcsIHsgZnM6IDEwIH0pICsgdCg0ODIsIDEzMCwgJ9eQ
15UgTGlQbycsIHsgZnM6IDEwIH0pOwogIH0KICBpZiAocy5pbmNsdWRlcygnI2M5YTI0YScpKSBz
ICs9IHBhZCgyNjIsIDI4NiwgJ0JBVCsnKSArIHBhZCgzMjIsIDI4NiwgJ0JBVOKIkicpOyAgIC8v
IHBhZCBuYW1lcyBvbiB0b3Agb2YgdGhlIHdpcmVzCiAgcmV0dXJuICc8c3ZnIGNsYXNzPSJkZyIg
dmlld0JveD0iMCAwIDU2MCAnICsgSCArICciIHJvbGU9ImltZyIgYXJpYS1sYWJlbD0i16nXqNeY
15XXmCDXl9eZ15HXldeoIj4nICsgcyArICc8L3N2Zz4nOwp9CmZ1bmN0aW9uIGJlZm9yZUh0bWwo
dCkgewogIGxldCBoID0gZ3RvcEh0bWwodCkgKyAnPGRpdiBjbGFzcz0iZ2hlYWQiPjxoMT4nICsg
YmlkaSh0LnRpdGxlKSArICc8L2gxPjwvZGl2Pic7CiAgaCArPSAnPGRpdiBjbGFzcz0id2h5IiBz
dHlsZT0iZm9udC1zaXplOjE1cHgiPicgKyBndGV4dCh0LndoeSkgKyAnPC9kaXY+JzsKICBoICs9
ICc8ZGwgY2xhc3M9ImdzZWMiPic7CiAgaWYgKHQubmVlZHNfZ2VhcikgaCArPSAnPGR0PteT15XX
qNepINem15nXldeTPC9kdD48ZGQgY2xhc3M9Indhcm4iPicgKyBiaWRpKHQubmVlZHNfZ2Vhcikg
KyAnICjXoteV15Mg15DXmdefINec15ouINeQ16TXqdeoINec15PXnNeSINei15wg15TXkdeT15nX
p9eUINeU15bXlSk8L2RkPic7CiAgaWYgKHQuZ2VhciAmJiB0LmdlYXIubGVuZ3RoKSBoICs9ICc8
ZHQ+16LXnCDXlNep15XXnNeX1588L2R0PjxkZCBjbGFzcz0iZ2VhciI+JyArIHQuZ2Vhci5tYXAo
KGcpID0+ICc8c3Bhbj4nICsgYmlkaShnKSArICc8L3NwYW4+Jykuam9pbignJykgKyAnPC9kZD4n
OwogIGlmICh0Lm1vZGUpIGggKz0gJzxkdD7XkNeZ16TXlCAnICsgYmRDaGlwKCd0eCcpICsgJzwv
ZHQ+PGRkPicgKyBlc2MoTU9ERV9OQU1FW3QubW9kZV0gfHwgdC5tb2RlKSArICh0Lm1vZGUgPT09
ICdwb3dlcicgPyAnIMK3IFVTQiDXqNenINeb16nXlNeQ16TXnNeZ16fXpteZ15Qg157Xkden16nX
qicgOiAnJykgKyAnPC9kZD4nOwogIGNvbnN0IHBzID0gT2JqZWN0LmtleXModC5wYXJhbXMgfHwg
e30pOwogIGlmIChwcy5sZW5ndGgpIGggKz0gJzxkdD7XlNee15fXqdeRINee15LXk9eZ16g8L2R0
PjxkZCBjbGFzcz0iY2hpcHMiIHN0eWxlPSJtYXJnaW46MCI+JyArIHBzLm1hcCgoaykgPT4gY2Zn
Q2hpcEh0bWwoaywgdC5wYXJhbXNba10pKS5qb2luKCcnKSArICc8L2RkPic7CiAgaWYgKHQuc3dl
ZXApIGggKz0gJzxkdD7Xntep16DXlCDXkdeb15wg16bXoteTPC9kdD48ZGQ+PHNwYW4gY2xhc3M9
ImNoaXAgc3ciPicgKyBlc2MoQ0ZHX0xBQkVMW3Quc3dlZXAua2V5XSB8fCB0LnN3ZWVwLmtleSkg
KyAnOiA8YmRpPicgKyBlc2ModC5zd2VlcC52YWx1ZXMubWFwKCh2KSA9PiBjZmdWYWwodC5zd2Vl
cC5rZXksIHYpKS5qb2luKCcg4oaSICcpKSArICc8L2JkaT48L3NwYW4+PC9kZD4nOwogIGlmICh0
Lm1hbnVhbF9zd2VlcCkgaCArPSAnPGR0PteQ16rXlCDXntep16DXlDwvZHQ+PGRkPjxzcGFuIGNs
YXNzPSJjaGlwIHN3Ij4nICsgZXNjKChNQU5VQUxbdC5tYW51YWxfc3dlZXAuZmllbGRdIHx8IFt0
Lm1hbnVhbF9zd2VlcC5maWVsZF0pWzBdKSArICc6IDxiZGk+JyArIGVzYyh0Lm1hbnVhbF9zd2Vl
cC52YWx1ZXMuam9pbignIMK3ICcpKSArICc8L2JkaT48L3NwYW4+PC9kZD4nOwogIGlmICh0LnJl
cGVhdCA+IDEpIGggKz0gJzxkdD7Xl9eW16jXldeqPC9kdD48ZGQ+15vXnCDXlNem16LXk9eZ150g
PGJkaSBjbGFzcz0ibnVtIj4nICsgdC5yZXBlYXQgKyAnPC9iZGk+INek16LXnteZ1508L2RkPic7
CiAgY29uc3Qgb3V0cyA9ICh0Lm1hbnVhbCB8fCBbXSkuZmlsdGVyKChtKSA9PiBtICE9PSAnbm90
ZXMnKS5tYXAoKG0pID0+IChNQU5VQUxbbV0gfHwgW21dKVswXSArICcgKNeQ16rXlCDXqNeV16nX
nSknKS5jb25jYXQoKHQubWV0cmljcyB8fCBbXSkubWFwKChtKSA9PiAoTUVUUklDU1ttXSB8fCBb
bV0pWzBdKSk7CiAgaWYgKG91dHMubGVuZ3RoKSBoICs9ICc8ZHQ+157XlCDXmdeV16bXkDwvZHQ+
PGRkPicgKyBvdXRzLm1hcCgoeCkgPT4gYmlkaSh4KSkuam9pbignIMK3ICcpICsgJzwvZGQ+JzsK
ICBoICs9ICc8L2RsPic7CiAgaWYgKHQuc2V0dXAgJiYgdC5zZXR1cC5sZW5ndGgpIGggKz0gJzxk
ZXRhaWxzIHN0eWxlPSJtYXJnaW46LThweCAwIDE0cHgiPjxzdW1tYXJ5IGNsYXNzPSJtdSBzbSI+
15TXodeR16gg157XnNeQPC9zdW1tYXJ5PjxvbCBjbGFzcz0ic2V0dXAiPicgKyB0LnNldHVwLm1h
cCgocykgPT4gJzxsaT4nICsgZ3RleHQocykgKyAnPC9saT4nKS5qb2luKCcnKSArICc8L29sPjwv
ZGV0YWlscz4nOwogIGNvbnN0IHdoeSA9IHJ1bkJsb2NrKHQpOwogIGggKz0gJzxkaXYgY2xhc3M9
ImdhY3QiPjxidXR0b24gY2xhc3M9InByaSBnYmlnIiBpZD0iYlJ1biInICsgKHdoeSA/ICcgZGlz
YWJsZWQnIDogJycpICsgJz4nICsgaWNvbigncGxheScpICsgJ9eU16rXl9ecPC9idXR0b24+JyAr
ICh3aHkgPyAnPHNwYW4gY2xhc3M9InJlYXNvbiI+JyArIGd0ZXh0KHdoeSkgKyAnPC9zcGFuPicg
OiAnPHNwYW4gY2xhc3M9Im11IHNtIj4nICsgKCh0LnByZXAgfHwgW10pLmxlbmd0aCA/ICfXlNeQ
16TXnNeZ16fXpteZ15Qg16rXkteZ15Mg15zXmiDXnteUINec16LXqdeV16osINem16LXkyDXkNeX
16jXmSDXptei15MuJyA6ICcnKSArICc8L3NwYW4+JykgKwogICAgJzxzcGFuIGNsYXNzPSJzcCI+
PC9zcGFuPjxidXR0b24gY2xhc3M9ImdzZWMyIiBpZD0iYlNraXBUIj4nICsgaWNvbignc2tpcCcp
ICsgJ9eT15zXkiDXotecINeU15HXk9eZ16fXlDwvYnV0dG9uPjwvZGl2Pic7CiAgY29uc3QgdyA9
IHdpcmluZ09mKHQpOyBpZiAodykgaCArPSAnPGRpdiBzdHlsZT0ibWFyZ2luLXRvcDozMnB4Ij4n
ICsgd2lyZUh0bWwodykgKyAnPC9kaXY+JzsKICByZXR1cm4gaDsKfQpmdW5jdGlvbiBndWlkZUh0
bWwodCwgYXIpIHsKICBjb25zdCBnID0gYXIuZ3VpZGUgfHwge307CiAgbGV0IGggPSBndG9wSHRt
bCh0KSArICc8ZGl2IGNsYXNzPSJnaGVhZCI+PGgxPicgKyBiaWRpKHQudGl0bGUpICsgJzwvaDE+
PGRpdiBjbGFzcz0iZ3Rvb2xzIj4nICsgKHdpcmluZ09mKHQpID8gJzxidXR0b24gY2xhc3M9Imdo
b3N0IiBpZD0iYldpcmUiPicgKyBpY29uKCdwbHVnJykgKyAn15DXmdeaINee15fXkdeo15nXnTwv
YnV0dG9uPicgOiAnJykgKwogICAgJzxidXR0b24gaWQ9ImJTa2lwVCI+JyArIGljb24oJ3NraXAn
KSArICfXk9ec15Ig16LXnCDXlNeR15PXmden15Q8L2J1dHRvbj48YnV0dG9uIGNsYXNzPSJnaG9z
dCBzdG9wYnRuIiBpZD0iYlN0b3AiPicgKyBpY29uKCdzdG9wJykgKyAn16LXpteV16g8L2J1dHRv
bj48L2Rpdj48L2Rpdj4nOwogIGNvbnN0IHBhcnRzID0gW107CiAgaWYgKGlzTnVtKGcuc3RlcCkg
JiYgZy5zdGVwID4gMCkgcGFydHMucHVzaCgn16bXoteTIDxiZGkgY2xhc3M9Im51bSI+JyArIGcu
c3RlcCArICc8L2JkaT4g157XqteV15ogPGJkaSBjbGFzcz0ibnVtIj4nICsgKGcuc3RlcHMgfHwg
Jz8nKSArICc8L2JkaT4nKTsKICBlbHNlIHBhcnRzLnB1c2goJ9eU15vXoNeUJyk7CiAgaWYgKGlz
TnVtKGcucm91bmRzKSAmJiBnLnJvdW5kcyA+IDEpIHBhcnRzLnB1c2goJ9eh15HXkSA8YmRpIGNs
YXNzPSJudW0iPicgKyAoZy5yb3VuZCB8fCAxKSArICc8L2JkaT4g157XqteV15ogPGJkaSBjbGFz
cz0ibnVtIj4nICsgZy5yb3VuZHMgKyAnPC9iZGk+Jyk7CiAgY29uc3QgdnQgPSBzdGVwVmFsdWVU
ZXh0KHQsIGcpOyBpZiAodnQgJiYgZy5zdGVwID4gMCkgcGFydHMucHVzaCgn16LXqNeaIDxiZGkg
Y2xhc3M9Im51bSI+JyArIGVzYyh2dCkgKyAnPC9iZGk+Jyk7CiAgaCArPSAnPGRpdiBjbGFzcz0i
Z3Byb2ciPicgKyBwYXJ0cy5qb2luKCc8c3BhbiBjbGFzcz0ic2VwIj7Ctzwvc3Bhbj4nKSArICc8
L2Rpdj4nOwogIGNvbnN0IHBjdCA9IGlzTnVtKGcuY2FyZCkgJiYgaXNOdW0oZy5vZikgJiYgZy5v
ZiA+IDAgPyBNYXRoLm1pbigxMDAsIDEwMCAqIChnLmNhcmQgLSAxKSAvIGcub2YpIDogMDsKICBo
ICs9ICc8ZGl2IGNsYXNzPSJnYmFyIj48aSBzdHlsZT0id2lkdGg6JyArIHBjdC50b0ZpeGVkKDAp
ICsgJyUiPjwvaT48L2Rpdj4nOwogIGlmICghYXIuZ3VpZGUpIHsgLy8gaG9zdCB3aXRob3V0IGd1
aWRlICh2MC4xKSBvciBiZXR3ZWVuIGNhcmRzCiAgICBoICs9ICc8ZGl2IGNsYXNzPSJnd2FpdCI+
PHNwYW4gY2xhc3M9InNwaW4iPjwvc3Bhbj4nICsgZXNjKFBIQVNFX05BTUVbYXIucGhhc2VdIHx8
ICfXoteV15HXk+KApicpICsgJzwvZGl2Pic7CiAgICByZXR1cm4gaDsKICB9CiAgaWYgKEcub2tV
bnRpbCA+IERhdGUubm93KCkpIHsgLy8g4pyTIGZvciB0aGUgYXV0byB3YWl0IHRoYXQganVzdCBo
YXBwZW5lZAogICAgaCArPSAnPGRpdiBjbGFzcz0iZ3RleHQgc20iIHN0eWxlPSJvcGFjaXR5Oi42
Ij4nICsgZ3RleHQoRy5va1ByZXZUZXh0LCBnLnZhbHVlKSArICc8L2Rpdj48ZGl2IGNsYXNzPSJn
d2FpdCI+PHNwYW4gY2xhc3M9Im9rbWFyayI+JyArIGljb24oJ2NoZWNrJykgKyAnPC9zcGFuPjxz
cGFuPicgKyBlc2MoRy5va1RleHQpICsgJzwvc3Bhbj48L2Rpdj4nOwogICAgcmV0dXJuIGg7CiAg
fQogIGNvbnN0IGJpZyA9IChnLmtpbmQgPT09ICdpbnB1dCcgfHwgZy5raW5kID09PSAnZXJyb3In
KSA/ICcgc20nIDogJyc7CiAgaWYgKGcua2luZCA9PT0gJ2Vycm9yJykgaCArPSAnPGRpdiBjbGFz
cz0iZ2VyciI+JyArIGd0ZXh0KGcuZXJyIHx8ICfXntep15TXlSDXlNep16rXkdepJykgKyAnPC9k
aXY+JzsKICBjb25zdCBvbmx5UmF0aW5nID0gZy5raW5kID09PSAnaW5wdXQnICYmIChnLmZpZWxk
cyB8fCBbXSkuaW5jbHVkZXMoJ3JhdGluZycpICYmIChnLmZpZWxkcyB8fCBbXSkuZXZlcnkoKHgp
ID0+IHggPT09ICdyYXRpbmcnIHx8IHggPT09ICdub3RlcycpOwogIGggKz0gJzxkaXYgY2xhc3M9
Imd0ZXh0JyArIGJpZyArICciPicgKyAob25seVJhdGluZyA/ICfXlNeQ15bXnyDXnNeU16fXnNeY
15Qg15XXqtefINem15nXldefINep157Xmdei15Qg154tMSAo15LXqNeV16IpINei15MgNSAo157X
pteV15nXnykuJyA6IGd0ZXh0KGcudGV4dCwgZy52YWx1ZSkpICsgJzwvZGl2Pic7CiAgaWYgKGcu
a2luZCA9PT0gJ25leHQnKSBoICs9ICc8ZGl2IGNsYXNzPSJnYWN0Ij48YnV0dG9uIGNsYXNzPSJw
cmkgZ2JpZyIgaWQ9ImdOZXh0Ij7XlNeR15A8L2J1dHRvbj48L2Rpdj4nOwogIGVsc2UgaWYgKGcu
a2luZCA9PT0gJ2F1dG8nKSB7CiAgICBpZiAoZy5tZXQpIGggKz0gJzxkaXYgY2xhc3M9Imd3YWl0
Ij48c3BhbiBjbGFzcz0ib2ttYXJrIj4nICsgaWNvbignY2hlY2snKSArICc8L3NwYW4+PHNwYW4+
JyArIGVzYyhXQUlUX0RPTkVbZy53YWl0XSB8fCAn15HXldem16InKSArICc8L3NwYW4+PC9kaXY+
JzsKICAgIGVsc2UgaCArPSAnPGRpdiBjbGFzcz0iZ3dhaXQiPjxzcGFuIGNsYXNzPSJzcGluIj48
L3NwYW4+PHNwYW4+JyArIGVzYyhXQUlUX05BTUVbZy53YWl0XSB8fCAn157Xnteq15nXn+KApicp
ICsgJzwvc3Bhbj48L2Rpdj4nICsgKFMuc3RhdGUgJiYgUy5zdGF0ZS5kZW1vICYmIGcud2FpdCAh
PT0gJ2NvbmZpZycgPyAnPGRpdiBjbGFzcz0ibXUgc20iIHN0eWxlPSJtYXJnaW4tdG9wOjEwcHgi
PteR15TXk9eS157XlDog15TXqdeq157XqSDXkdeb16TXqteV16jXmSDXlNeh15nXnteV15zXpteZ
15Qg15HXpNehINeU16LXnNeZ15XXny48L2Rpdj4nIDogJycpOwogIH0gZWxzZSBpZiAoZy5raW5k
ID09PSAnY291bnRkb3duJykgewogICAgaCArPSAnPGRpdiBjbGFzcz0iY2QiIGlkPSJnQ2QiPicg
KyAoaXNOdW0oZy5zZWNzTGVmdCkgPyBNYXRoLmNlaWwoZy5zZWNzTGVmdCkgOiAn4oCmJykgKyAn
PHNtYWxsPtep16DXmdeV16o8L3NtYWxsPjwvZGl2Pic7CiAgfSBlbHNlIGlmIChnLmtpbmQgPT09
ICdpbnB1dCcpIHsKICAgIC8vIHdoYXQgdGhpcyBzdGVwIGp1c3QgbWVhc3VyZWQgKyBpdHMgcmVj
b3JkaW5nLCBzbyB0aGUgb3duZXIgY2FuIGxpc3RlbiBiZWZvcmUgZ2l2aW5nIHRoZSAxLTUgc2Nv
cmUKICAgIGNvbnN0IHJ1biA9IFMucnVucy5maW5kKChyKSA9PiBTdHJpbmcoci5pZCkgPT09IFN0
cmluZyhwaWNrKGFyLCAnaWQnLCAncnVuSWQnKSkpOwogICAgY29uc3QgbHMgPSBydW4gJiYgcnVu
LnN0ZXBzLmxlbmd0aCA/IHJ1bi5zdGVwc1tydW4uc3RlcHMubGVuZ3RoIC0gMV0gOiBudWxsOwog
ICAgaWYgKGxzKSB7CiAgICAgIGNvbnN0IG12ID0gKHQubWV0cmljcyB8fCBbXSkuZmlsdGVyKCht
KSA9PiBtICE9PSAnZnInICYmIG1ldHJpY1ZhbChscy5tZXRyaWNzLCBtKSAhPT0gdW5kZWZpbmVk
ICYmIG1ldHJpY1ZhbChscy5tZXRyaWNzLCBtKSAhPT0gbnVsbCkuc2xpY2UoMCwgNSkKICAgICAg
ICAubWFwKChtKSA9PiBlc2MoKE1FVFJJQ1NbbV0gfHwgW21dKVswXSkgKyAnIDxiZGkgY2xhc3M9
Im51bSI+JyArIGZtdE51bShtZXRyaWNWYWwobHMubWV0cmljcywgbSksIG0pICsgJyAnICsgZXNj
KChNRVRSSUNTW21dIHx8IFtdKVsxXSB8fCAnJykgKyAnPC9iZGk+Jyk7CiAgICAgIGlmIChtdi5s
ZW5ndGggfHwgbHMud2F2KSBoICs9ICc8ZGl2IGNsYXNzPSJyb3cgc20iIHN0eWxlPSJnYXA6MTRw
eDttYXJnaW46NnB4IDAgMTBweDtmbGV4LXdyYXA6d3JhcCI+JyArIChscy53YXYgPyAnPGJ1dHRv
biBpZD0iZ1BsYXkiIGRhdGEtd2F2PSInICsgZXNjKGxzLndhdikgKyAnIiBzdHlsZT0icGFkZGlu
Zzo2cHggMTRweCI+JyArIGljb24oJ3BsYXknKSArICfXoNeS158g15DXqiDXlNeU16fXnNeY15Q8
L2J1dHRvbj4nIDogJycpICsgbXYubWFwKCh4KSA9PiAnPHNwYW4gY2xhc3M9Im11Ij4nICsgeCAr
ICc8L3NwYW4+Jykuam9pbignJykgKyAnPC9kaXY+JzsKICAgIH0KICAgIGggKz0gJzxkaXYgY2xh
c3M9Imdmb3JtIj4nICsgKGcuZmllbGRzIHx8IFtdKS5tYXAoKGYpID0+IHsgY29uc3QgbSA9IE1B
TlVBTFtmXSB8fCBbZiwgJyddOyBjb25zdCB0eHQgPSBtWzFdID09PSAn15jXp9eh15gnOwogICAg
ICByZXR1cm4gJzxsYWJlbD48c3Bhbj4nICsgZXNjKG1bMF0pICsgKHR4dCA/ICcnIDogJyA8c3Bh
biBjbGFzcz0idW4iPig8YmRpPicgKyBlc2MobVsxXSkgKyAnPC9iZGk+KTwvc3Bhbj4nKSArICc8
L3NwYW4+PGlucHV0IGRhdGEtZ2Y9IicgKyBlc2MoZikgKyAnIicgKyAobHMgJiYgbHMuZmllbGRz
W2ZdICE9PSB1bmRlZmluZWQgJiYgbHMuZmllbGRzW2ZdICE9PSBudWxsICYmIGxzLmZpZWxkc1tm
XSAhPT0gJycgPyAnIHZhbHVlPSInICsgZXNjKGxzLmZpZWxkc1tmXSkgKyAnIicgOiAnJykgKyAo
dHh0ID8gJyBzdHlsZT0iZGlyZWN0aW9uOnJ0bDt0ZXh0LWFsaWduOnJpZ2h0IicgOiAnIGlucHV0
bW9kZT0iZGVjaW1hbCInKSArICc+PC9sYWJlbD4nOyB9KS5qb2luKCcnKSArICc8L2Rpdj4nOwog
ICAgaCArPSAnPGRpdiBjbGFzcz0iZ2FjdCI+PGJ1dHRvbiBjbGFzcz0icHJpIGdiaWciIGlkPSJn
U2F2ZSI+16nXnteV16gg15XXlNee16nXmjwvYnV0dG9uPjxzcGFuIGNsYXNzPSJtdSBzbSIgaWQ9
ImdGb3JtRXJyIj48L3NwYW4+PC9kaXY+JzsKICB9IGVsc2UgaWYgKGcua2luZCA9PT0gJ2Vycm9y
JykgewogICAgaCArPSAnPGRpdiBjbGFzcz0iZ2FjdCI+PGJ1dHRvbiBjbGFzcz0icHJpIGdiaWci
IGlkPSJnUmV0cnkiPteg16HXlCDXqdeV15E8L2J1dHRvbj48YnV0dG9uIGNsYXNzPSJnc2VjMiIg
aWQ9ImdTa2lwIj7Xk9ec15Ig16LXnCDXlNem16LXkzwvYnV0dG9uPjwvZGl2Pic7CiAgfSBlbHNl
IGggKz0gJzxkaXYgY2xhc3M9Imd3YWl0Ij48c3BhbiBjbGFzcz0ic3BpbiI+PC9zcGFuPtee157X
qteZ15/igKY8L2Rpdj4nOwogIHJldHVybiBoOwp9CmZ1bmN0aW9uIHdpcmVHdWlkZSh0LCBhciwg
cnVubmluZykgewogIGNvbnN0IGJSID0gJCgnYlJ1bicpOyBpZiAoYlIpIGJSLm9uY2xpY2sgPSBh
c3luYyAoKSA9PiB7IGJSLmRpc2FibGVkID0gdHJ1ZTsgY29uc3QgciA9IGF3YWl0IHNhZmUoYXBp
LnJ1bih0LmlkKSwgJ9eU15TXqNem15QnKTsgaWYgKCFyKSBiUi5kaXNhYmxlZCA9IGZhbHNlOyBw
b2xsKCk7IH07CiAgY29uc3QgYlMgPSAkKCdiU3RvcCcpOyBpZiAoYlMpIGJTLm9uY2xpY2sgPSBh
c3luYyAoKSA9PiB7IGlmICghYXdhaXQgYXNrKCfXnNei16bXldeoINeQ16og15TXkdeT15nXp9eU
PyDXnteUINep15vXkdeoINeg157Xk9eTINeg16nXnteoLicsICfXotem15XXqCcsICfXlNee16nX
miDXkdeR15PXmden15QnLCB0cnVlKSkgcmV0dXJuOyBjb25zdCByID0gYXdhaXQgc2FmZShhcGku
c3RvcCgpLCAn15TXotem15nXqNeUJyk7IGlmIChyKSB0b2FzdCgn15TXkdeT15nXp9eUINeg16LX
pteo15QnKTsgcG9sbCgpOyB9OwogIGNvbnN0IG9uZSA9IChpZCwgZm4sIHdoYXQpID0+IHsgY29u
c3QgYiA9ICQoaWQpOyBpZiAoYikgYi5vbmNsaWNrID0gYXN5bmMgKCkgPT4geyBkb2N1bWVudC5x
dWVyeVNlbGVjdG9yQWxsKCcjZ2NhcmQgYnV0dG9uJykuZm9yRWFjaCgoeCkgPT4geC5kaXNhYmxl
ZCA9IHRydWUpOyBjb25zdCByID0gYXdhaXQgc2FmZShmbigpLCB3aGF0KTsgaWYgKCFyKSBkb2N1
bWVudC5xdWVyeVNlbGVjdG9yQWxsKCcjZ2NhcmQgYnV0dG9uJykuZm9yRWFjaCgoeCkgPT4geC5k
aXNhYmxlZCA9IGZhbHNlKTsgcG9sbCgpOyB9OyB9OwogIG9uZSgnZ05leHQnLCAoKSA9PiBhcGku
bmV4dCgpLCAn15TXntei15HXqCcpOwogIG9uZSgnZ1JldHJ5JywgKCkgPT4gYXBpLnJldHJ5KCks
ICfXoNeh15Qg16nXldeRJyk7CiAgb25lKCdnU2tpcCcsICgpID0+IGFwaS5za2lwKCksICfXlNeT
15nXnNeV15InKTsKICBjb25zdCBiayA9ICQoJ2JTa2lwVCcpOyBpZiAoYmspIGJrLm9uY2xpY2sg
PSAoKSA9PiBza2lwVGVzdCh0LmlkKTsKICBjb25zdCBidyA9ICQoJ2JXaXJlJyk7IGlmIChidykg
Yncub25jbGljayA9ICgpID0+IG9wZW5XaXJpbmcodCk7CiAgY29uc3QgZ3AgPSAkKCdnUGxheScp
OyBpZiAoZ3ApIGdwLm9uY2xpY2sgPSAoKSA9PiB7IGNvbnN0IHcgPSBncC5kYXRhc2V0Lndhdjsg
Y29uc3QgcCA9ICQoJ3BsYXllcicpOyBwLnNyYyA9IGFwaS53YXZVcmwody5pbmRleE9mKCcvJykg
PCAwID8gcGljayhhciwgJ2lkJywgJ3J1bklkJykgKyAnLycgKyB3IDogdyk7IHAucGxheSgpLmNh
dGNoKChlKSA9PiB0b2FzdCgn15TXoNeS15nXoNeUINeg15vXqdec15Q6ICcgKyBlLm1lc3NhZ2Us
IHRydWUpKTsgfTsKICBjb25zdCBncyA9ICQoJ2dTYXZlJyk7IGlmIChncykgewogICAgY29uc3Qg
aW5wdXRzID0gWy4uLmRvY3VtZW50LnF1ZXJ5U2VsZWN0b3JBbGwoJ1tkYXRhLWdmXScpXTsKICAg
IGlmIChpbnB1dHNbMF0pIGlucHV0c1swXS5mb2N1cygpOwogICAgaW5wdXRzLmZvckVhY2goKGks
IGspID0+IGkub25rZXlkb3duID0gKGUpID0+IHsgaWYgKGUua2V5ID09PSAnRW50ZXInKSB7IGlm
IChpbnB1dHNbayArIDFdKSBpbnB1dHNbayArIDFdLmZvY3VzKCk7IGVsc2UgZ3MuY2xpY2soKTsg
fSB9KTsKICAgIGdzLm9uY2xpY2sgPSBhc3luYyAoKSA9PiB7CiAgICAgIGNvbnN0IGYgPSB7fTsg
bGV0IGJhZCA9ICcnOwogICAgICBmb3IgKGNvbnN0IGkgb2YgaW5wdXRzKSB7IGxldCB2ID0gaS52
YWx1ZS50cmltKCkucmVwbGFjZSgnLCcsICcuJyk7IGNvbnN0IHR4dCA9IChNQU5VQUxbaS5kYXRh
c2V0LmdmXSB8fCBbXSlbMV0gPT09ICfXmNen16HXmCc7CiAgICAgICAgaWYgKHYgPT09ICcnKSB7
IGJhZCA9ICfXntec15Ag15DXqiAnICsgKE1BTlVBTFtpLmRhdGFzZXQuZ2ZdIHx8IFtpLmRhdGFz
ZXQuZ2ZdKVswXTsgaS5mb2N1cygpOyBicmVhazsgfQogICAgICAgIGlmICghdHh0KSB7IGlmICgh
aXNGaW5pdGUoTnVtYmVyKHYpKSkgeyBiYWQgPSAoTUFOVUFMW2kuZGF0YXNldC5nZl0gfHwgW2ku
ZGF0YXNldC5nZl0pWzBdICsgJzog16bXqNeZ15og157Xodek16gnOyBpLmZvY3VzKCk7IGJyZWFr
OyB9IHYgPSBOdW1iZXIodik7IH0KICAgICAgICBpZiAoaS5kYXRhc2V0LmdmID09PSAncmF0aW5n
JyAmJiAhKHYgPj0gMSAmJiB2IDw9IDUpKSB7IGJhZCA9ICfXpteZ15XXnyDXqdee15nXoteUOiDX
nteh16TXqCDXni0xINei15MgNSc7IGkuZm9jdXMoKTsgYnJlYWs7IH0KICAgICAgICBmW2kuZGF0
YXNldC5nZl0gPSB2OyB9CiAgICAgIGlmIChiYWQpIHsgJCgnZ0Zvcm1FcnInKS50ZXh0Q29udGVu
dCA9IGJhZDsgJCgnZ0Zvcm1FcnInKS5jbGFzc05hbWUgPSAncmVhc29uJzsgcmV0dXJuOyB9CiAg
ICAgIGdzLmRpc2FibGVkID0gdHJ1ZTsgY29uc3QgciA9IGF3YWl0IHNhZmUoYXBpLm5leHQoZiks
ICfXlNep157Xmdeo15QnKTsgaWYgKCFyKSBncy5kaXNhYmxlZCA9IGZhbHNlOyBlbHNlIHRvYXN0
KCfXoNep157XqCcpOyBwb2xsKCk7CiAgICB9OwogIH0KfQpmdW5jdGlvbiB1cGRhdGVDb3VudGRv
d24oYXIpIHsKICBjb25zdCBlbCA9ICQoJ2dDZCcpOyBjb25zdCBnID0gYXIgJiYgYXIuZ3VpZGU7
IGlmICghZWwgfHwgIWcgfHwgIWlzTnVtKGcuc2Vjc0xlZnQpKSByZXR1cm47CiAgZWwuaW5uZXJI
VE1MID0gTWF0aC5jZWlsKGcuc2Vjc0xlZnQpICsgJzxzbWFsbD7Xqdeg15nXldeqPC9zbWFsbD4n
OwogIGNvbnN0IGJhciA9IGRvY3VtZW50LnF1ZXJ5U2VsZWN0b3IoJyNnY2FyZCAuZ2Jhcj5pJyk7
IGlmIChiYXIgJiYgaXNOdW0oZy5jYXJkKSAmJiBnLm9mKSBiYXIuc3R5bGUud2lkdGggPSBNYXRo
Lm1pbigxMDAsIDEwMCAqIChnLmNhcmQgLSAxKSAvIGcub2YpLnRvRml4ZWQoMCkgKyAnJSc7Cn0K
ZnVuY3Rpb24gc3RlcFRhYmxlKHQsIHJ1bikgewogIGNvbnN0IGFyID0gYWN0aXZlUnVuKCk7IGNv
bnN0IGN1clN0ZXAgPSBhciAmJiBwaWNrKGFyLCAnc3RlcCcsICdjdXInKTsKICBjb25zdCBzayA9
IHN0ZXBDb2xLZXkodCwgcnVuKTsKICBjb25zdCBtcyA9IHQubWFudWFsX3N3ZWVwOwogIGNvbnN0
IG1hbnVhbCA9ICh0Lm1hbnVhbCB8fCBbXSkuZmlsdGVyKChtKSA9PiBtICE9PSAncmF0aW5nJyAm
JiBtICE9PSAnbm90ZXMnKTsKICBjb25zdCBoYXNSYXRpbmcgPSAodC5tYW51YWwgfHwgW10pLmlu
Y2x1ZGVzKCdyYXRpbmcnKSB8fCBydW4uc3RlcHMuc29tZSgocykgPT4gcy53YXYpOyAvLyBsaXN0
ZW5pbmcgc2NvcmUgb25seSB3aGVyZSB0aGVyZSBpcyBzb21ldGhpbmcgdG8gaGVhcgogIGNvbnN0
IGhhc05vdGVzID0gKHQubWFudWFsIHx8IFtdKS5pbmNsdWRlcygnbm90ZXMnKSB8fCAhIW1zOwog
IGxldCBoID0gJzx0YWJsZSBjbGFzcz0ic3QiPjx0aGVhZD48dHI+PHRoPiM8L3RoPic7CiAgY29u
c3QgaGFzUm91bmQgPSBydW4uc3RlcHMuc29tZSgocykgPT4gaXNOdW0ocy5yYXcucm91bmQpICYm
IHMucmF3LnJvdW5kID4gMSk7CiAgaWYgKGhhc1JvdW5kKSBoICs9ICc8dGg+16HXkdeRPC90aD4n
OwogIGlmIChzaykgaCArPSAnPHRoPicgKyBlc2MoQ0ZHX0xBQkVMW3NrXSB8fCBzaykgKyAoQ0ZH
X1VOSVRbc2tdID8gJzxzcGFuIGNsYXNzPSJ1Ij4nICsgQ0ZHX1VOSVRbc2tdICsgJzwvc3Bhbj4n
IDogJycpICsgJzwvdGg+JzsKICAvLyBIZWJyZXcgdW5pdCBsYWJlbHMgd2luIG92ZXIgdGhlIGhv
c3QgdW5pdHMgbWFwIChob3N0IG1hcCBvbmx5IGZvciBtZXRyaWNzIHdlIGRvIG5vdCBrbm93KQog
IGZvciAoY29uc3QgbSBvZiB0Lm1ldHJpY3MpIGggKz0gJzx0aD4nICsgZXNjKChNRVRSSUNTW21d
IHx8IFttXSlbMF0pICsgJzxzcGFuIGNsYXNzPSJ1Ij48YmRpPicgKyBlc2MoKE1FVFJJQ1NbbV0g
fHwgW10pWzFdIHx8IFMudW5pdHNbbV0gfHwgJycpICsgJzwvYmRpPjwvc3Bhbj48L3RoPic7CiAg
Zm9yIChjb25zdCBtIG9mIG1hbnVhbCkgaCArPSAnPHRoPicgKyBlc2MoKE1BTlVBTFttXSB8fCBb
bV0pWzBdKSArICcgJyArIGljb24oJ3BlbicsICd4cycpICsgJzxzcGFuIGNsYXNzPSJ1Ij48YmRp
PicgKyBlc2MoKE1BTlVBTFttXSB8fCBbJycsICcnXSlbMV0pICsgJzwvYmRpPjwvc3Bhbj48L3Ro
Pic7CiAgaWYgKGhhc1JhdGluZykgaCArPSAnPHRoPtep157Xmdei15Q8c3BhbiBjbGFzcz0idSI+
MS01PC9zcGFuPjwvdGg+JzsKICBpZiAoaGFzTm90ZXMpIGggKz0gJzx0aD7XlNei16jXldeqICcg
KyBpY29uKCdwZW4nKSArICc8L3RoPic7CiAgaCArPSAnPC90cj48L3RoZWFkPjx0Ym9keT4nOwog
IHJ1bi5zdGVwcy5mb3JFYWNoKChzLCBpZHgpID0+IHsKICAgIGNvbnN0IHdhcm4gPSBzLnJhdy53
YXJuIHx8ICcnOwogICAgaCArPSAnPHRyJyArIChjdXJTdGVwID09PSBzLmkgJiYgYXIgPyAnIGNs
YXNzPSJjdXIiJyA6ICcnKSArICcgZGF0YS1zdGVwPSInICsgZXNjKHMuaSkgKyAnIj48dGQgY2xh
c3M9Im11IiBzdHlsZT0id2hpdGUtc3BhY2U6bm93cmFwIj4nICsgKGlkeCArIDEpICsKICAgICAg
KHMuZXJyID8gJzxkaXYgY2xhc3M9InhzIGZsYmFkIiBzdHlsZT0id2hpdGUtc3BhY2U6bm9ybWFs
O21heC13aWR0aDoxODBweCI+JyArIGJpZGkocy5lcnIpICsgJzwvZGl2PicgOiAnJykgKyAod2Fy
biA/ICc8ZGl2IGNsYXNzPSJ4cyB3YXJuIiBzdHlsZT0id2hpdGUtc3BhY2U6bm9ybWFsO21heC13
aWR0aDoxODBweCI+JyArIGJpZGkod2FybikgKyAnPC9kaXY+JyA6ICcnKSArICc8L3RkPic7CiAg
ICBpZiAoaGFzUm91bmQpIGggKz0gJzx0ZCBjbGFzcz0ibiI+JyArIGVzYyhzLnJhdy5yb3VuZCB8
fCAxKSArICc8L3RkPic7CiAgICBpZiAoc2spIGggKz0gJzx0ZCBjbGFzcz0ibiI+JyArIGVzYyhj
ZmdWYWwoc2ssIHMudmFsdWUgIT09IHVuZGVmaW5lZCAmJiBzLnZhbHVlICE9PSBudWxsID8gcy52
YWx1ZSA6IHMuY2ZnW3NrXSkpICsgJzwvdGQ+JzsKICAgIGZvciAoY29uc3QgbSBvZiB0Lm1ldHJp
Y3MpIGggKz0gbSA9PT0gJ2ZyJyA/ICc8dGQ+JyArIGZtdEZyKG1ldHJpY1ZhbChzLm1ldHJpY3Ms
ICdmcicpKSArICc8L3RkPicgOiAnPHRkIGNsYXNzPSJuIj4nICsgZm10TnVtKG1ldHJpY1ZhbChz
Lm1ldHJpY3MsIG0pLCBtKSArICc8L3RkPic7CiAgICBmb3IgKGNvbnN0IG0gb2YgbWFudWFsKSB7
CiAgICAgIGxldCB2ID0gcy5maWVsZHNbbV07IGlmICh2ID09PSB1bmRlZmluZWQgfHwgdiA9PT0g
bnVsbCkgdiA9ICcnOwogICAgICBjb25zdCBkbCA9IG1zICYmIG1zLmZpZWxkID09PSBtID8gJyBs
aXN0PSJkbC0nICsgZXNjKG0pICsgJyIgcGxhY2Vob2xkZXI9IicgKyBlc2MobXMudmFsdWVzW2lk
eF0gIT09IHVuZGVmaW5lZCA/IG1zLnZhbHVlc1tpZHhdIDogJycpICsgJyInIDogJyc7CiAgICAg
IGNvbnN0IHR4dCA9IG0gPT09ICdvYnN0YWNsZSc7CiAgICAgIGggKz0gJzx0ZD48aW5wdXQgZGF0
YS1mPSInICsgbSArICciIHZhbHVlPSInICsgZXNjKHYpICsgJyInICsgKHR4dCA/ICcgY2xhc3M9
InciJyA6ICcgaW5wdXRtb2RlPSJkZWNpbWFsIiBjbGFzcz0ibnVtIicpICsgZGwgKyAnPjwvdGQ+
JzsKICAgIH0KICAgIGlmIChoYXNSYXRpbmcpIHsKICAgICAgY29uc3QgciA9IHMuZmllbGRzLnJh
dGluZzsKICAgICAgaCArPSAnPHRkIHN0eWxlPSJ3aGl0ZS1zcGFjZTpub3dyYXAiPicgKyAocy53
YXYgPyAnPGJ1dHRvbiBjbGFzcz0ieHMiIGRhdGEtcGxheT0iJyArIGVzYyhzLndhdikgKyAnIiB0
aXRsZT0i16DXktefINeQ16og15TXlNen15zXmNeUINep15wg15TXptei15MiPicgKyBpY29uKCdw
bGF5JykgKyAn16DXktefPC9idXR0b24+ICcgOiAnJykgKwogICAgICAgICc8c2VsZWN0IGRhdGEt
Zj0icmF0aW5nIj48b3B0aW9uIHZhbHVlPSIiPjwvb3B0aW9uPicgKyBbMSwgMiwgMywgNCwgNV0u
bWFwKChuKSA9PiAnPG9wdGlvbicgKyAoU3RyaW5nKHIpID09PSBTdHJpbmcobikgPyAnIHNlbGVj
dGVkJyA6ICcnKSArICc+JyArIG4gKyAnPC9vcHRpb24+Jykuam9pbignJykgKyAnPC9zZWxlY3Q+
PC90ZD4nOwogICAgfQogICAgaWYgKGhhc05vdGVzKSB7CiAgICAgIGxldCB2ID0gcy5maWVsZHMu
bm90ZXM7IGlmICh2ID09IG51bGwpIHYgPSAnJzsKICAgICAgY29uc3QgZGwgPSBtcyAmJiBtcy5m
aWVsZCA9PT0gJ25vdGVzJyA/ICcgbGlzdD0iZGwtbm90ZXMiIHBsYWNlaG9sZGVyPSInICsgZXNj
KG1zLnZhbHVlc1tpZHhdICE9PSB1bmRlZmluZWQgPyBtcy52YWx1ZXNbaWR4XSA6ICcnKSArICci
JyA6ICcnOwogICAgICBoICs9ICc8dGQ+PGlucHV0IGNsYXNzPSJ3IiBkYXRhLWY9Im5vdGVzIiB2
YWx1ZT0iJyArIGVzYyh2KSArICciJyArIGRsICsgJz48L3RkPic7CiAgICB9CiAgICBoICs9ICc8
L3RyPic7CiAgfSk7CiAgaCArPSAnPC90Ym9keT48L3RhYmxlPic7CiAgaWYgKG1zKSBoICs9ICc8
ZGF0YWxpc3QgaWQ9ImRsLScgKyBlc2MobXMuZmllbGQpICsgJyI+JyArIG1zLnZhbHVlcy5tYXAo
KHYpID0+ICc8b3B0aW9uIHZhbHVlPSInICsgZXNjKHYpICsgJyI+Jykuam9pbignJykgKyAnPC9k
YXRhbGlzdD4nOwogIHJldHVybiBoOwp9CmZ1bmN0aW9uIHdpcmVTdGVwVGFibGUoZWwsIHQsIHJ1
bikgewogIGlmICghcnVuKSByZXR1cm47CiAgZWwucXVlcnlTZWxlY3RvckFsbCgndGFibGUuc3Qg
dHJbZGF0YS1zdGVwXScpLmZvckVhY2goKHRyKSA9PiB7CiAgICBjb25zdCBzdGVwID0gdHIuZGF0
YXNldC5zdGVwOyBjb25zdCBzdGVwTiA9IGlzRmluaXRlKE51bWJlcihzdGVwKSkgPyBOdW1iZXIo
c3RlcCkgOiBzdGVwOwogICAgdHIucXVlcnlTZWxlY3RvckFsbCgnW2RhdGEtZl0nKS5mb3JFYWNo
KChpbnApID0+IHsKICAgICAgY29uc3Qgc2F2ZSA9IGFzeW5jICgpID0+IHsKICAgICAgICBjb25z
dCBmID0gaW5wLmRhdGFzZXQuZjsgbGV0IHYgPSBpbnAudmFsdWUudHJpbSgpOwogICAgICAgIGlm
IChpbnAucGxhY2Vob2xkZXIgJiYgdiA9PT0gJycgJiYgZG9jdW1lbnQuYWN0aXZlRWxlbWVudCAh
PT0gaW5wKSByZXR1cm47CiAgICAgICAgaWYgKHYgIT09ICcnICYmIGYgIT09ICdub3RlcycgJiYg
ZiAhPT0gJ29ic3RhY2xlJyAmJiBpc0Zpbml0ZShOdW1iZXIodikpKSB2ID0gTnVtYmVyKHYpOwog
ICAgICAgIGNvbnN0IHMgPSBydW4uc3RlcHMuZmluZCgoeCkgPT4gU3RyaW5nKHguaSkgPT09IFN0
cmluZyhzdGVwKSk7IGlmIChzKSBzLmZpZWxkc1tmXSA9IHY7CiAgICAgICAgY29uc3Qgb2sgPSBh
d2FpdCBzYWZlKGFwaS5zdGVwKHJ1bi5pZCwgc3RlcE4sIHsgW2ZdOiB2IH0pLCAn16nXnteZ16jX
lCcpOwogICAgICAgIGlmIChvaykgeyBpbnAuc3R5bGUuYm9yZGVyQ29sb3IgPSAndmFyKC0tb2sp
Jzsgc2V0VGltZW91dCgoKSA9PiBpbnAuc3R5bGUuYm9yZGVyQ29sb3IgPSAnJywgODAwKTsgfQog
ICAgICB9OwogICAgICBpbnAuYWRkRXZlbnRMaXN0ZW5lcignY2hhbmdlJywgc2F2ZSk7CiAgICAg
IGlmIChpbnAudGFnTmFtZSA9PT0gJ0lOUFVUJyAmJiBpbnAucGxhY2Vob2xkZXIpIGlucC5hZGRF
dmVudExpc3RlbmVyKCdkYmxjbGljaycsICgpID0+IHsgaWYgKCFpbnAudmFsdWUpIHsgaW5wLnZh
bHVlID0gaW5wLnBsYWNlaG9sZGVyOyBzYXZlKCk7IH0gfSk7CiAgICB9KTsKICAgIHRyLnF1ZXJ5
U2VsZWN0b3JBbGwoJ1tkYXRhLXBsYXldJykuZm9yRWFjaCgoYikgPT4gYi5vbmNsaWNrID0gKCkg
PT4geyBjb25zdCBwID0gJCgncGxheWVyJyk7IHAuc3JjID0gYXBpLndhdlVybChiLmRhdGFzZXQu
cGxheS5pbmRleE9mKCcvJykgPCAwID8gcnVuLmlkICsgJy8nICsgYi5kYXRhc2V0LnBsYXkgOiBi
LmRhdGFzZXQucGxheSk7IHAucGxheSgpLmNhdGNoKChlKSA9PiB0b2FzdCgn15TXoNeS15nXoNeU
INeg15vXqdec15Q6ICcgKyBlLm1lc3NhZ2UsIHRydWUpKTsgfSk7CiAgfSk7Cn0KCi8qID09PT09
IGJvYXJkcyBzY3JlZW4gPT09PT0gKi8KbGV0IGZsYXNoTG9nT3BlbiA9IHt9OwpmdW5jdGlvbiBm
bGFzaEJ1c3koKSB7IGNvbnN0IGZsID0gUy5zdGF0ZSAmJiBTLnN0YXRlLmZsYXNoOyBjb25zdCBh
ID0gQXJyYXkuaXNBcnJheShmbCkgPyBmbCA6IGZsID8gW2ZsXSA6IFtdOyByZXR1cm4gYS5zb21l
KChmKSA9PiBmICYmICFmLmRvbmUpOyB9CmZ1bmN0aW9uIHJlbmRlckJvYXJkcygpIHsKICBjb25z
dCBzdCA9IFMuc3RhdGUgfHwge307IGNvbnN0IGJzID0gYm9hcmRzKCk7CiAgY29uc3QgZXhwID0g
c3QuZndFeHBlY3RlZDsKICBjb25zdCBtaXNtID0gYnMuZmlsdGVyKChiKSA9PiAoYi5mdyB8fCAo
Yi5zdGEgJiYgYi5zdGEuZncpKSAmJiBleHAgJiYgKGIuZncgfHwgYi5zdGEuZncpICE9PSBleHAp
OwogICQoJ2Z3QmFubmVyJykuaW5uZXJIVE1MID0gbWlzbS5sZW5ndGggPyAnPGRpdiBjbGFzcz0i
YmFubmVyIj7Xkteo16HXqiDXlNeq15XXm9eg15Qg15HXnNeV15cg16nXldeg15Qg157Xkteo16HX
qiDXlNeQ16TXnNeZ16fXpteZ15QgKDxiZGk+JyArIGVzYyhleHApICsgJzwvYmRpPik6ICcgKyBt
aXNtLm1hcCgoYikgPT4gKGJkQ2hpcChiLnJvbGUgfHwgKGIuc3RhICYmIGIuc3RhLnJvbGUpKSB8
fCAnJykgKyAnIDxiZGk+JyArIGVzYyhiLm5pY2sgfHwgYi5wb3J0KSArICc8L2JkaT4nKS5qb2lu
KCcsICcpICsgJy4g16bXqNeV15Eg157Xl9eT16kg15HXkNeV16rXlSDXqtek16fXmdeTLjwvZGl2
PicgOiAnJzsKICBjb25zdCBmbCA9IHN0LmZsYXNoIHx8IG51bGw7CiAgY29uc3QgZmxhc2hlcyA9
IEFycmF5LmlzQXJyYXkoZmwpID8gZmwgOiBmbCA/IFtmbF0gOiBbXTsKICBjb25zdCBoYXNSeCA9
ICEhYm9hcmRCeSgncngnKSwgaGFzVHggPSAhIWJvYXJkQnkoJ3R4Jyk7CiAgLy8gVTU6IGZpcnN0
IHJ1biAvIG1pc3NpbmcgYm9hcmRzOiB0aHJlZSBudW1iZXJlZCBzdGVwcwogICQoJ2ZpcnN0UnVu
JykuaW5uZXJIVE1MID0gIWhhc1J4ID8gJzxoMSBzdHlsZT0ibWFyZ2luLWJvdHRvbTo0cHgiPicg
KyAn16nXnNeV16nXlCDXptei15PXmdedINeb15PXmSDXnNeU16rXl9eZ15wnICsgJzwvaDE+PG9s
IGNsYXNzPSJzdGVwczMiPicgKwogICAgJzxsaT48c3Bhbj7Xl9eR16gg15DXqiAnICsgYmRDaGlw
KCdyeCcpICsgJyAoPGJkaT5YSUFPIEVTUDMyLVMzPC9iZGk+INeU16jXkteZ15wsINee15PXkden
15Qg15vXl9eV15zXlCkg15EtVVNCLiDXlNeV15Ag15nXldek15nXoiDXm9eQ158g15vXnNeV15cu
JyArIChoYXNSeCA/ICcgPHNwYW4gY2xhc3M9ImZsb2siPicgKyBpY29uKCdjaGVjaycpICsgJzwv
c3Bhbj4nIDogJycpICsgJzwvc3Bhbj48L2xpPicgKwogICAgJzxsaT48c3Bhbj7XnNeX16Ug15DX
ptec15UgPGI+16bXqNeV15Eg15vXk9eV16DXktecPC9iPiDXldeX15vXlCDXnNeh15nXntefINep
15TXptec15nXly4nICsgKGhhc1J4ID8gJyA8c3BhbiBjbGFzcz0iZmxvayI+JyArIGljb24oJ2No
ZWNrJykgKyAnPC9zcGFuPicgOiAnJykgKyAnPC9zcGFuPjwvbGk+JyArCiAgICAnPGxpPjxzcGFu
PteX15HXqCDXkNeqICcgKyBiZENoaXAoJ3R4JykgKyAnICg8YmRpPlhJQU8gRVNQMzItUzMgU2Vu
c2U8L2JkaT4sINee15PXkden15Qg15DXk9eV157XlCkg15XXnNeX16UgPGI+16bXqNeV15Eg15vX
nteZ16fXqNeV16TXldefPC9iPi4nICsgKGhhc1R4ID8gJyA8c3BhbiBjbGFzcz0iZmxvayI+JyAr
IGljb24oJ2NoZWNrJykgKyAnPC9zcGFuPicgOiAnJykgKyAnPC9zcGFuPjwvbGk+PC9vbD4nIDog
Jyc7CiAgaWYgKCFicy5sZW5ndGgpIHsgJCgnY2FyZHMnKS5pbm5lckhUTUwgPSAnPGRpdiBjbGFz
cz0iZW1wdHkiPtei15XXkyDXnNeQINeg157XpteQINeQ16Mg15zXldeXLiDXm9eR15wgVVNCINei
150g16DXqteV16DXmdedICjXnNeQINeb15HXnCDXmNei15nXoNeUINeR15zXkdeTKS48L2Rpdj4n
OyByZXR1cm47IH0KICBjb25zdCBlZGl0aW5nID0gZG9jdW1lbnQuYWN0aXZlRWxlbWVudCAmJiBk
b2N1bWVudC5hY3RpdmVFbGVtZW50LmRhdGFzZXQgJiYgZG9jdW1lbnQuYWN0aXZlRWxlbWVudC5k
YXRhc2V0Lm5pY2s7CiAgaWYgKGVkaXRpbmcpIHJldHVybjsKICBjb25zdCBidXN5ID0gZmxhc2hC
dXN5KCk7CiAgbGV0IGggPSAnJzsKICBmb3IgKGNvbnN0IGIgb2YgYnMpIHsKICAgIGNvbnN0IHN0
YSA9IGIuc3RhIHx8IHt9OwogICAgY29uc3Qgcm9sZSA9IGIucm9sZSB8fCBzdGEucm9sZSB8fCAn
JzsKICAgIGNvbnN0IGZ3ID0gYi5mdyB8fCBzdGEuZncgfHwgJyc7CiAgICBjb25zdCBrbm93biA9
ICEhKGZ3IHx8IHJvbGUpOwogICAgY29uc3QgbW9kZWwgPSBiLm1vZGVsID09PSAnUzMgU2Vuc2Un
ID8gJzxiZGk+WElBTyBFU1AzMi1TMyBTZW5zZTwvYmRpPicgOiBiLm1vZGVsID09PSAnUzMnID8g
JzxiZGk+WElBTyBFU1AzMi1TMzwvYmRpPicgOiAnPGJkaT5FU1AzMjwvYmRpPiAnICsgKGtub3du
ID8gJycgOiAnPHNwYW4gY2xhc3M9Im11Ij7Xkdec15kg15TXqteV15vXoNeUINep15zXoNeVPC9z
cGFuPicpOwogICAgY29uc3QgZiA9IGZsYXNoZXMuZmluZCgoeCkgPT4geCAmJiB4LnBvcnQgPT09
IGIucG9ydCk7CiAgICBoICs9ICc8ZGl2IGNsYXNzPSJjYXJkJyArIChrbm93biA/ICcnIDogJyB1
bmsnKSArICciPjxkaXYgY2xhc3M9InQiPjxzcGFuIGNsYXNzPSJkb3QgJyArIChiLm9rID09PSBm
YWxzZSA/ICcnIDoga25vd24gPyAnb24nIDogJ3dhJykgKyAnIj48L3NwYW4+JyArIChiZENoaXAo
cm9sZSkgfHwgJzxzcGFuIGNsYXNzPSJtdSI+15zXldeXINeX15PXqTwvc3Bhbj4nKSArICc8c3Bh
biBjbGFzcz0ibHRyIG11Ij4nICsgZXNjKGIucG9ydCkgKyAnPC9zcGFuPiDCtyAnICsgbW9kZWwg
KyAnPC9kaXY+JzsKICAgIGggKz0gJzxkaXYgY2xhc3M9Im1ldGEiPk1BQyA8c3BhbiBjbGFzcz0i
bHRyIj4nICsgZXNjKGIubWFjIHx8IHN0YS5tYWMgfHwgJ+KAlCcpICsgJzwvc3Bhbj4gwrcg15LX
qNeh15QgPHNwYW4gY2xhc3M9Imx0ciI+JyArIGVzYyhmdyB8fCAn4oCUJykgKyAnPC9zcGFuPicg
KwogICAgICAoc3RhLmxpbmsgfHwgKHN0YS5jZmcgJiYgc3RhLmNmZy5saW5rKSA/ICcgwrcgPGJk
aT4nICsgZXNjKExJTktfTkFNRVtzdGEubGluayB8fCBzdGEuY2ZnLmxpbmtdIHx8ICcnKSArICc8
L2JkaT4nIDogJycpICsgKGlzTnVtKHN0YS50ZW1wQykgPyAnIMK3IDxzcGFuIGNsYXNzPSJudW0i
PicgKyBmbXROdW0oc3RhLnRlbXBDKSArICcgwrBDPC9zcGFuPicgOiAnJykgKyAnPC9kaXY+JzsK
ICAgIGggKz0gJzxkaXYgY2xhc3M9InJvdyBzbSI+15vXmdeg15XXmSA8aW5wdXQgZGF0YS1uaWNr
PSInICsgZXNjKGIubWFjIHx8ICcnKSArICciIHZhbHVlPSInICsgZXNjKGIubmljayB8fCAnJykg
KyAnIiBzdHlsZT0id2lkdGg6MTQwcHgiJyArIChiLm1hYyA/ICcnIDogJyBkaXNhYmxlZCcpICsg
Jz48L2Rpdj4nOwogICAgY29uc3QgZGlzID0gYnVzeSA/ICcgZGlzYWJsZWQgdGl0bGU9Item16jX
mdeR15Qg16jXpteUIicgOiAnJzsKICAgIGggKz0gJzxkaXYgY2xhc3M9InJvdyIgc3R5bGU9Im1h
cmdpbi10b3A6OHB4Ij48YnV0dG9uIGRhdGEtZmw9InJ4IiBkYXRhLXBvcnQ9IicgKyBlc2MoYi5w
b3J0KSArICciJyArIChyb2xlID09PSAncngnID8gJyBjbGFzcz0icHJpIicgOiAnJykgKyBkaXMg
KyAnPtem16jXldeRINeb15PXldeg15LXnDwvYnV0dG9uPjxidXR0b24gZGF0YS1mbD0idHgiIGRh
dGEtcG9ydD0iJyArIGVzYyhiLnBvcnQpICsgJyInICsgKHJvbGUgPT09ICd0eCcgPyAnIGNsYXNz
PSJwcmkiJyA6ICcnKSArIGRpcyArICc+16bXqNeV15Eg15vXnteZ16fXqNeV16TXldefPC9idXR0
b24+JyArCiAgICAgIChrbm93biA/ICc8YnV0dG9uIGRhdGEtc3c9IicgKyAocm9sZSA9PT0gJ3R4
JyA/ICdyeCcgOiAndHgnKSArICciIGRhdGEtcG9ydD0iJyArIGVzYyhiLnBvcnQpICsgJyInICsg
ZGlzICsgJz7XlNeX15zXoyDXqtek16fXmdeTPC9idXR0b24+JyA6ICcnKSArICc8L2Rpdj4nOwog
ICAgaWYgKGYpIHsKICAgICAgY29uc3QgcGN0ID0gaXNOdW0oZi5wY3QpID8gZi5wY3QgOiAwOyBj
b25zdCBsb2cgPSBBcnJheS5pc0FycmF5KGYubG9nKSA/IGYubG9nLmpvaW4oJ1xuJykgOiAoZi5s
b2cgfHwgJycpOwogICAgICBjb25zdCByZXMgPSBmLmRvbmUgPyAoZi5vayA/ICc8c3BhbiBjbGFz
cz0iZmxvayI+JyArIGljb24oJ2NoZWNrJykgKyAnINeU16bXqNeZ15HXlCDXlNem15zXmdeX15Qu
INeU15zXldeXINeU15XXkCDXoteb16nXmdeVICcgKyBiZENoaXAoZi5yb2xlKSArICc8L3NwYW4+
JyA6ICc8c3BhbiBjbGFzcz0iZmxiYWQiPicgKyBpY29uKCd4JykgKyAnINeU16bXqNeZ15HXlCDX
oNeb16nXnNeUOiAnICsgYmlkaShmLmVyciB8fCAn16nXkteZ15DXlCDXnNeQINeZ15PXldei15Qn
KSArICc8L3NwYW4+JykgOiAnPHNwYW4+16bXldeo15HigKY8L3NwYW4+PHNwYW4gY2xhc3M9Im51
bSI+JyArIHBjdC50b0ZpeGVkKDApICsgJyU8L3NwYW4+PGRpdiBjbGFzcz0icHJvZyI+PGkgc3R5
bGU9IndpZHRoOicgKyBwY3QgKyAnJSI+PC9pPjwvZGl2Pic7CiAgICAgIGggKz0gJzxkaXYgY2xh
c3M9InJvdyBzbSIgc3R5bGU9Im1hcmdpbi10b3A6OHB4Ij4nICsgcmVzICsgJzxhIGRhdGEtbG9n
PSInICsgZXNjKGIucG9ydCkgKyAnIj4nICsgKGZsYXNoTG9nT3BlbltiLnBvcnRdID8gJ9eU16HX
qteoINec15XXkicgOiAn15zXldeSJykgKyAnPC9hPjwvZGl2Pic7CiAgICAgIGlmIChmbGFzaExv
Z09wZW5bYi5wb3J0XSkgaCArPSAnPHByZSBjbGFzcz0ibG9nIj4nICsgZXNjKGxvZykgKyAnPC9w
cmU+JzsKICAgIH0KICAgIGNvbnN0IGxnID0gYi5sb2cgfHwgW107CiAgICBpZiAobGcubGVuZ3Ro
KSBoICs9ICc8ZGV0YWlscyBzdHlsZT0ibWFyZ2luLXRvcDo2cHgiPjxzdW1tYXJ5IGNsYXNzPSJt
dSBzbSI+15TXldeT16LXldeqINee15TXnNeV15cgKCcgKyBsZy5sZW5ndGggKyAnKTwvc3VtbWFy
eT48cHJlIGNsYXNzPSJsb2ciPicgKyBlc2MobGcubWFwKCh4KSA9PiB0eXBlb2YgeCA9PT0gJ3N0
cmluZycgPyB4IDogSlNPTi5zdHJpbmdpZnkoeCkpLmpvaW4oJ1xuJykpICsgJzwvcHJlPjwvZGV0
YWlscz4nOwogICAgaCArPSAnPC9kaXY+JzsKICB9CiAgY29uc3Qgb3BlbkRldCA9IFsuLi5kb2N1
bWVudC5xdWVyeVNlbGVjdG9yQWxsKCcjY2FyZHMgZGV0YWlscycpXS5tYXAoKGQsIGkpID0+IGQu
b3BlbiA/IGkgOiAtMSkuZmlsdGVyKChpKSA9PiBpID49IDApOwogICQoJ2NhcmRzJykuaW5uZXJI
VE1MID0gaDsKICBkb2N1bWVudC5xdWVyeVNlbGVjdG9yQWxsKCcjY2FyZHMgZGV0YWlscycpLmZv
ckVhY2goKGQsIGkpID0+IHsgaWYgKG9wZW5EZXQuaW5jbHVkZXMoaSkpIGQub3BlbiA9IHRydWU7
IH0pOwogIGRvY3VtZW50LnF1ZXJ5U2VsZWN0b3JBbGwoJ1tkYXRhLW5pY2tdJykuZm9yRWFjaCgo
aSkgPT4gaS5vbmNoYW5nZSA9IGFzeW5jICgpID0+IHsgY29uc3QgciA9IGF3YWl0IHNhZmUoYXBp
Lm5pY2soaS5kYXRhc2V0Lm5pY2ssIGkudmFsdWUudHJpbSgpKSwgJ9ep157Xmdeo16og15TXm9eZ
16DXldeZJyk7IGlmIChyKSB0b2FzdCgn15TXm9eZ16DXldeZINeg16nXnteoJyk7IHBvbGwoKTsg
fSk7CiAgZG9jdW1lbnQucXVlcnlTZWxlY3RvckFsbCgnW2RhdGEtZmxdJykuZm9yRWFjaCgoeCkg
PT4geC5vbmNsaWNrID0gYXN5bmMgKCkgPT4gewogICAgaWYgKCFhd2FpdCBhc2soJ9ec16bXqNeV
15Eg15DXqiA8YmRpPicgKyBlc2MoeC5kYXRhc2V0LnBvcnQpICsgJzwvYmRpPiDXmycgKyBiZENo
aXAoeC5kYXRhc2V0LmZsKSArICc/INeW15Qg15zXlden15cg15HXoteo15og15PXp9eULicsICfX
pteo15XXkScsICfXkdeZ15jXldecJykpIHJldHVybjsKICAgIGRvY3VtZW50LnF1ZXJ5U2VsZWN0
b3JBbGwoJ1tkYXRhLWZsXSxbZGF0YS1zd10nKS5mb3JFYWNoKChiKSA9PiBiLmRpc2FibGVkID0g
dHJ1ZSk7CiAgICBmbGFzaExvZ09wZW5beC5kYXRhc2V0LnBvcnRdID0gZmFsc2U7CiAgICBjb25z
dCByID0gYXdhaXQgc2FmZShhcGkuZmxhc2goeC5kYXRhc2V0LnBvcnQsIHguZGF0YXNldC5mbCks
ICfXlNem16jXmdeR15QnKTsKICAgIGlmICghcikgZG9jdW1lbnQucXVlcnlTZWxlY3RvckFsbCgn
W2RhdGEtZmxdLFtkYXRhLXN3XScpLmZvckVhY2goKGIpID0+IGIuZGlzYWJsZWQgPSBmYWxzZSk7
CiAgICBwb2xsKCk7CiAgfSk7CiAgZG9jdW1lbnQucXVlcnlTZWxlY3RvckFsbCgnW2RhdGEtc3dd
JykuZm9yRWFjaCgoeCkgPT4geC5vbmNsaWNrID0gYXN5bmMgKCkgPT4gewogICAgaWYgKCFhd2Fp
dCBhc2soJ9ec15TXl9ec15nXoyDXkNeqINeU16rXpNen15nXkyDXqdecIDxiZGk+JyArIGVzYyh4
LmRhdGFzZXQucG9ydCkgKyAnPC9iZGk+INecJyArIGJkQ2hpcCh4LmRhdGFzZXQuc3cpICsgJz8g
15TXnNeV15cg15nXkNeq15fXnC4nLCAn15TXl9ec16MnLCAn15HXmdeY15XXnCcpKSByZXR1cm47
CiAgICBjb25zdCBvayA9IGF3YWl0IHNhZmUoYXBpLmNtZCh4LmRhdGFzZXQucG9ydCwgJ3JvbGUg
JyArIHguZGF0YXNldC5zdyksICfXlNeX15zXpNeqINeU16rXpNen15nXkycpICYmIGF3YWl0IHNh
ZmUoYXBpLmNtZCh4LmRhdGFzZXQucG9ydCwgJ3NhdmUnKSwgJ9eU16nXnteZ16jXlCcpICYmIGF3
YWl0IHNhZmUoYXBpLmNtZCh4LmRhdGFzZXQucG9ydCwgJ3JlYm9vdCcpLCAn15TXkNeq15fXldec
Jyk7CiAgICBpZiAob2spIHRvYXN0KCfXlNeq16TXp9eZ15Mg15TXldeX15zXoywg15TXnNeV15cg
157XkNeq15fXnCcpOyBwb2xsKCk7CiAgfSk7CiAgZG9jdW1lbnQucXVlcnlTZWxlY3RvckFsbCgn
W2RhdGEtbG9nXScpLmZvckVhY2goKHgpID0+IHgub25jbGljayA9ICgpID0+IHsgZmxhc2hMb2dP
cGVuW3guZGF0YXNldC5sb2ddID0gIWZsYXNoTG9nT3Blblt4LmRhdGFzZXQubG9nXTsgcmVuZGVy
Qm9hcmRzKCk7IH0pOwp9Ci8qID09PT09IGxpdmUgc2NyZWVuID09PT09ICovCmNvbnN0IGhpc3Qg
PSB7IHJzc2k6IFtdLCBsb3NzOiBbXSwga2JwczogW10gfTsgLy8gW3RNcywgdl0KZnVuY3Rpb24g
cHVzaEhpc3QoKSB7CiAgY29uc3QgcnggPSBib2FyZEJ5KCdyeCcpOyBjb25zdCBycyA9IHJ4ICYm
IHJ4LnN0YTsgaWYgKCFycykgcmV0dXJuOwogIGNvbnN0IG5vdyA9IERhdGUubm93KCk7CiAgY29u
c3QgYWRkID0gKGssIHYpID0+IHsgaWYgKGlzTnVtKHYpKSB7IGhpc3Rba10ucHVzaChbbm93LCB2
XSk7IHdoaWxlIChoaXN0W2tdLmxlbmd0aCAmJiBub3cgLSBoaXN0W2tdWzBdWzBdID4gNjAwMDAp
IGhpc3Rba10uc2hpZnQoKTsgfSB9OwogIGFkZCgncnNzaScsIHJzLnJzc2kpOyBhZGQoJ2xvc3Mn
LCBTLmxhc3RMb3NzKTsgYWRkKCdrYnBzJywgcnMua2Jwcyk7Cn0KZnVuY3Rpb24gbGl2ZUNmZ05v
dygpIHsgY29uc3QgdCA9IHR4SW5mbygpOyByZXR1cm4gKHQuc3RhICYmIHQuc3RhLmNmZykgfHwg
e307IH0KZnVuY3Rpb24gcmVuZGVyTGl2ZUNmZygpIHsKICBjb25zdCBjZmcgPSBsaXZlQ2ZnTm93
KCk7CiAgaWYgKGRvY3VtZW50LmFjdGl2ZUVsZW1lbnQgJiYgZG9jdW1lbnQuYWN0aXZlRWxlbWVu
dC5kYXRhc2V0ICYmIGRvY3VtZW50LmFjdGl2ZUVsZW1lbnQuZGF0YXNldC5jaykgcmV0dXJuOwog
IGxldCBoID0gJyc7CiAgZm9yIChjb25zdCBrIG9mIE9iamVjdC5rZXlzKENGRykpIHsKICAgIGNv
bnN0IGN1ciA9IGNmZ1trXTsKICAgIGNvbnN0IHZhbHMgPSBDRkdba10uc2xpY2UoKTsgaWYgKGN1
ciAhPT0gdW5kZWZpbmVkICYmICF2YWxzLm1hcChTdHJpbmcpLmluY2x1ZGVzKFN0cmluZyhjdXIp
KSkgdmFscy5wdXNoKGN1cik7CiAgICBoICs9ICc8bGFiZWw+JyArIGVzYyhDRkdfTEFCRUxba10g
fHwgaykgKyAnPHNlbGVjdCBkYXRhLWNrPSInICsgayArICciPicgKyAoY3VyID09PSB1bmRlZmlu
ZWQgPyAnPG9wdGlvbiB2YWx1ZT0iIj7igJQ8L29wdGlvbj4nIDogJycpICsKICAgICAgdmFscy5t
YXAoKHYpID0+ICc8b3B0aW9uIHZhbHVlPSInICsgZXNjKHYpICsgJyInICsgKFN0cmluZyh2KSA9
PT0gU3RyaW5nKGN1cikgPyAnIHNlbGVjdGVkJyA6ICcnKSArICc+JyArIGVzYyhjZmdWYWwoaywg
dikpICsgJzwvb3B0aW9uPicpLmpvaW4oJycpICsgJzwvc2VsZWN0PjwvbGFiZWw+JzsKICB9CiAg
JCgnbGl2ZUNmZycpLmlubmVySFRNTCA9IGg7CiAgZG9jdW1lbnQucXVlcnlTZWxlY3RvckFsbCgn
W2RhdGEtY2tdJykuZm9yRWFjaCgocykgPT4gcy5vbmNoYW5nZSA9IGFzeW5jICgpID0+IHsKICAg
IGNvbnN0IGsgPSBzLmRhdGFzZXQuY2ssIHYgPSBzLnZhbHVlOwogICAgY29uc3Qgd2FybiA9IExJ
VkVfV0FSTltrXSAmJiBMSVZFX1dBUk5ba10odik7CiAgICBpZiAod2FybiAmJiAhYXdhaXQgYXNr
KHdhcm4sICfXqdec15cnLCAn15HXmdeY15XXnCcpKSB7IHJlbmRlckxpdmVDZmcoKTsgcmV0dXJu
OyB9CiAgICBzZW5kQ2ZnKGssIHYpOwogIH0pOwogIGNvbnN0IHQgPSB0eEluZm8oKTsgY29uc3Qg
cnggPSBib2FyZEJ5KCdyeCcpOwogIGNvbnN0IGxpbmsgPSBjZmcubGluayB8fCAodC5zdGEgJiYg
dC5zdGEubGluayk7CiAgJCgnbGl2ZVZpYScpLmlubmVySFRNTCA9IChsaW5rICYmIGxpbmsgIT09
ICd1c2InICYmIHJ4KSA/ICfXlNeS15PXqNeV16og16DXqdec15fXldeqINecJyArIGJkQ2hpcCgn
dHgnKSArICcg15PXqNeaICcgKyBiZENoaXAoJ3J4JykgKyAnLicgOiB0LmIgPyAn15TXkteT16jX
ldeqINeg16nXnNeX15XXqiDXmdep15nXqNeV16og15wnICsgYmRDaGlwKCd0eCcpICsgJyDXkS1V
U0IuJyA6IGJkQ2hpcCgndHgnKSArICcg15zXkCDXoNeo15DXlC4g15DXmdefINec15DXnyDXnNep
15zXldeXLic7CiAgJCgnbGl2ZVdhcm4nKS5pbm5lckhUTUwgPSBjZmcuc2xlZXAgJiYgY2ZnLnNs
ZWVwICE9PSAnbm9uZScgPyAn16nXmdedINec15E6ICcgKyBiZENoaXAoJ3R4JykgKyAnINeR157X
pteRICcgKyBlc2MoY2ZnVmFsKCdzbGVlcCcsIGNmZy5zbGVlcCkpICsgJy4g15HXltee158g15TX
qdeZ16DXlCDXkNeZ158g15DXldeT15nXlSDXldeQ15nXnyDXp9ep16guJyA6IGNmZy5yYWRpbyA9
PT0gMCB8fCBjZmcucmFkaW8gPT09ICcwJyA/ICfXqdeZ150g15zXkTog15TXqNeT15nXlSDXqdec
ICcgKyBiZENoaXAoJ3R4JykgKyAnINeb15HXldeZLicgOiAnJzsKfQpjb25zdCBMSVZFX1dBUk4g
PSB7CiAgc2xlZXA6ICh2KSA9PiB2ICE9PSAnbm9uZScgPyAn15TXnteZ16fXqNeV16TXldefINeZ
15nXm9eg16Eg15wnICsgZXNjKGNmZ1ZhbCgnc2xlZXAnLCB2KSkgKyAnLiDXkdeW157XnyDXlNeW
15Qg15DXmdefINeQ15XXk9eZ15Ug15XXkNeZ158g16fXqdeoLCDXldeU15XXkCDXmdeq16LXldeo
16gg15zXkdeTLicgOiAnJywKICBsaW5rOiAodikgPT4gJ9eU15fXnNek16og15TXp9eZ16nXldeo
INecLTxiZGk+JyArIGVzYyhMSU5LX05BTUVbdl0gfHwgdikgKyAnPC9iZGk+INee16DXqten16og
15DXqiDXlNen16nXqCDXnNeb157XlCDXqdeg15nXldeqLiDXkNedINeU157Xmden16jXldek15XX
nyDXnNeQINeX15XXlteoINeq15XXmiAyMCDXqdeg15nXldeqINeU15XXkCDXl9eV15bXqCDXnNeR
15Mg15zXlNeS15PXqNeUINeU16fXldeT157Xqi4nLAogIHJhZGlvOiAodikgPT4gU3RyaW5nKHYp
ID09PSAnMCcgPyAn15vXmdeR15XXmSDXlNeo15PXmdeVINee16DXqtenINeQ16og15TXnteZ16fX
qNeV16TXldefINee15TXk9eV16DXktecLiDXkNedINeU15XXkCDXnNeQINee15fXldeR16gg15Et
VVNCLCDXqtem15jXqNeaINec15fXkdeoINeQ15XXqteVINeb15PXmSDXnNeU15PXnNeZ16cg16nX
ldeRLicgOiAnJywKICBjaDogKCkgPT4gJ9ep15nXoNeV15kg16LXqNeV16Ug157XoNeq16cg15DX
qiDXlNen16nXqCDXnNeb157XlCDXqdeg15nXldeqLicsIGJsZV9waHk6ICgpID0+ICfXqdeZ16DX
ldeZINen16bXkSBCTEUg157XoNeq16cg15DXqiDXlNen16nXqCDXnNeb157XlCDXqdeg15nXldeq
LicKfTsKYXN5bmMgZnVuY3Rpb24gc2VuZENmZyhrLCB2KSB7CiAgY29uc3QgdCA9IHR4SW5mbygp
OyBjb25zdCByeCA9IGJvYXJkQnkoJ3J4Jyk7IGNvbnN0IGNmZyA9IGxpdmVDZmdOb3coKTsKICBj
b25zdCBsaW5rID0gY2ZnLmxpbmsgfHwgKHQuc3RhICYmIHQuc3RhLmxpbmspIHx8ICd1c2InOwog
IGNvbnN0IHZpYVJ4ID0gcnggJiYgKGxpbmsgIT09ICd1c2InIHx8ICF0LmIpOwogIGNvbnN0IHdo
YXQgPSAn16nXnNeZ15fXqiAnICsgKENGR19MQUJFTFtrXSB8fCBrKTsKICB0cnkgewogICAgaWYg
KHZpYVJ4KSB7CiAgICAgIGF3YWl0IGFwaS5jbWQocngucG9ydCwgJ3R4IHNldCAnICsgayArICcg
JyArIHYpOyBhd2FpdCBhcGkuY21kKHJ4LnBvcnQsICd0eCBhcHBseScpOwogICAgICBpZiAoayA9
PT0gJ2xpbmsnIHx8IGsgPT09ICdjaCcgfHwgayA9PT0gJ2JsZV9waHknKSB7IC8vIGNvb3JkaW5h
dGVkIHN3aXRjaDogbWljIGZpcnN0LCB0aGVuIHRoZSBkb25nbGUgZm9sbG93cwogICAgICAgIGF3
YWl0IG5ldyBQcm9taXNlKChyKSA9PiBzZXRUaW1lb3V0KHIsIDgwMCkpOwogICAgICAgIGF3YWl0
IGFwaS5jbWQocngucG9ydCwgJ3NldCAnICsgayArICcgJyArIHYpOyBhd2FpdCBhcGkuY21kKHJ4
LnBvcnQsICdhcHBseScpOwogICAgICB9CiAgICB9IGVsc2UgaWYgKHQuYikgewogICAgICBhd2Fp
dCBhcGkuY21kKHQuYi5wb3J0LCAnc2V0ICcgKyBrICsgJyAnICsgdik7IGF3YWl0IGFwaS5jbWQo
dC5iLnBvcnQsICdhcHBseScpOwogICAgICBpZiAocnggJiYgKGsgPT09ICdsaW5rJyB8fCBrID09
PSAnY2gnIHx8IGsgPT09ICdibGVfcGh5JykpIHsgYXdhaXQgYXBpLmNtZChyeC5wb3J0LCAnc2V0
ICcgKyBrICsgJyAnICsgdik7IGF3YWl0IGFwaS5jbWQocngucG9ydCwgJ2FwcGx5Jyk7IH0KICAg
IH0gZWxzZSB7IHRvYXN0KCfXlNee15nXp9eo15XXpNeV158g15zXkCDXoNeo15DXlC4g15DXmdef
INec15DXnyDXnNep15zXldeXLicsIHRydWUpOyByZXR1cm47IH0KICB9IGNhdGNoIChlKSB7IHRv
YXN0KHdoYXQgKyAnINeg15vXqdec15Q6ICcgKyBlLm1lc3NhZ2UsIHRydWUpOyByZXR1cm47IH0K
ICB0b2FzdCgoQ0ZHX0xBQkVMW2tdIHx8IGspICsgJzogJyArIGNmZ1ZhbChrLCB2KSArICcg16DX
qdec15cuINeU16LXqNeaINec157Xotec15Qg15nXqtei15PXm9efINeb16nXlNee15nXp9eo15XX
pNeV158g15nXkNep16guJyk7Cn0KZnVuY3Rpb24gbGl2ZVN0KCkgeyByZXR1cm4gKFMuc3RhdGUg
JiYgUy5zdGF0ZS5saXZlKSB8fCB7fTsgfQpmdW5jdGlvbiByZW5kZXJMaXZlU3RhdHMoKSB7CiAg
Y29uc3QgcnggPSBib2FyZEJ5KCdyeCcpOyBjb25zdCBycyA9IChyeCAmJiByeC5zdGEpIHx8IHt9
OyBjb25zdCB0cyA9IHR4SW5mbygpLnN0YSB8fCB7fTsKICBjb25zdCBpdGVtcyA9IFtbJ9ei15XX
ptee16og16fXnNeZ15jXlCcsIHJzLnJzc2ksICdkQm0nXSwgWyfXkNeV15HXk9efJywgUy5sYXN0
TG9zcywgJyUnXSwgWyfXp9em15EnLCBycy5rYnBzLCAna2JwcyddLCBbJ9eo15nXpteV15MnLCBy
cy5qaXR0ZXJNcywgJ21zJ10sIFsn15bXntefINeU15zXldeaLdeX15bXldeoJywgcnMucnR0TXMs
ICdtcyddLAogICAgWyfXqNee15QnLCBpc051bShMLnJtcykgPyBMLnJtcyA6IGxpdmVTdCgpLmxl
dmVsRGIsICdkQkZTJ10sIFsn16nXmdeQJywgaXNOdW0oTC5wZWFrKSA/IEwucGVhayA6IGxpdmVT
dCgpLnBlYWtEYiwgJ2RCRlMnXSwgWyfXmNee16RcJyDXnteZ16fXqNeV16TXldefJywgdHMudGVt
cEMsICfCsEMnXSwgWyfXqdei15XXnyDXntei15HXkycsIHRzLmNwdU1oeiwgJ01IeiddLCBbJ9eW
15nXm9eo15XXnyDXpNeg15XXmScsIGlzTnVtKHRzLmhlYXApID8gKHRzLmhlYXAgPiA0MDk2ID8g
dHMuaGVhcCAvIDEwMjQgOiB0cy5oZWFwKSA6IHVuZGVmaW5lZCwgJ0tCJ11dOwogICQoJ2xpdmVT
dGF0cycpLmlubmVySFRNTCA9IGl0ZW1zLm1hcCgoeCkgPT4gJzxkaXYgY2xhc3M9InN0YXQiPjxk
aXYgY2xhc3M9InYiPicgKyBmbXROdW0oeFsxXSkgKyAnIDxzcGFuIGNsYXNzPSJ4cyBtdSI+JyAr
IHhbMl0gKyAnPC9zcGFuPjwvZGl2PjxkaXYgY2xhc3M9ImsiPicgKyB4WzBdICsgJzwvZGl2Pjwv
ZGl2PicpLmpvaW4oJycpOwogICQoJ2J0blJlYycpLmlubmVySFRNTCA9IChTLnN0YXRlICYmIFMu
c3RhdGUubGl2ZSAmJiBTLnN0YXRlLmxpdmUucmVjKSA/IGljb24oJ3N0b3AnKSArICfXotem15XX
qCDXlNen15zXmNeUJyA6IGljb24oJ3JlYycpICsgJ9eU16fXnNeYIFdBVic7Cn0KZnVuY3Rpb24g
c2l6ZUNhbnZhcyhjKSB7CiAgY29uc3QgZHByID0gd2luZG93LmRldmljZVBpeGVsUmF0aW8gfHwg
MTsgY29uc3QgdyA9IGMuY2xpZW50V2lkdGggfHwgMzAwOyBjb25zdCBoID0gcGFyc2VJbnQoYy5n
ZXRBdHRyaWJ1dGUoJ2hlaWdodCcpLCAxMCk7CiAgaWYgKGMud2lkdGggIT09IE1hdGgucm91bmQo
dyAqIGRwcikpIHsgYy53aWR0aCA9IE1hdGgucm91bmQodyAqIGRwcik7IGMuc3R5bGUuaGVpZ2h0
ID0gaCArICdweCc7IH0KICBjLl9oID0gaDsgY29uc3QgZyA9IGMuZ2V0Q29udGV4dCgnMmQnKTsg
Zy5zZXRUcmFuc2Zvcm0oYy53aWR0aCAvIHcsIDAsIDAsIGMud2lkdGggLyB3LCAwLCAwKTsgZy5k
aXJlY3Rpb24gPSAnbHRyJzsgcmV0dXJuIFtnLCB3LCBoXTsKfQpmdW5jdGlvbiBkcmF3U2VyaWVz
KGMsIHB0cywgdW5pdCkgewogIGNvbnN0IFtnLCB3LCBoXSA9IHNpemVDYW52YXMoYyk7IGcuY2xl
YXJSZWN0KDAsIDAsIHcsIGgpOwogIGNvbnN0IG5vdyA9IERhdGUubm93KCk7IGNvbnN0IEwwID0g
MzQsIFIwID0gNiwgVDAgPSA4LCBCMCA9IDE2OwogIGcuZm9udCA9ICcxMHB4IHN5c3RlbS11aSc7
IGcuZmlsbFN0eWxlID0gJyM2YzdiOTAnOyBnLnN0cm9rZVN0eWxlID0gJyMxZTI5M2EnOyBnLmxp
bmVXaWR0aCA9IDE7CiAgaWYgKCFwdHMubGVuZ3RoKSB7IGcuZmlsbFRleHQoJ9eQ15nXnyDXoNeq
15XXoNeZ150nLCB3IC8gMiAtIDIwLCBoIC8gMik7IHJldHVybjsgfQogIGxldCBsbyA9IE1hdGgu
bWluKC4uLnB0cy5tYXAoKHApID0+IHBbMV0pKSwgaGkgPSBNYXRoLm1heCguLi5wdHMubWFwKChw
KSA9PiBwWzFdKSk7CiAgaWYgKGhpIC0gbG8gPCAxKSB7IGhpICs9IDAuNTsgbG8gLT0gMC41OyB9
CiAgY29uc3Qgbm9ubmVnID0gbG8gPj0gMDsgY29uc3QgcGFkID0gKGhpIC0gbG8pICogMC4xOyBs
byAtPSBwYWQ7IGhpICs9IHBhZDsgaWYgKG5vbm5lZyAmJiBsbyA8IDApIGxvID0gMDsKICBjb25z
dCBYID0gKHQpID0+IEwwICsgKHcgLSBMMCAtIFIwKSAqICgxIC0gKG5vdyAtIHQpIC8gNjAwMDAp
LCBZID0gKHYpID0+IFQwICsgKGggLSBUMCAtIEIwKSAqICgxIC0gKHYgLSBsbykgLyAoaGkgLSBs
bykpOwogIGcudGV4dEFsaWduID0gJ3JpZ2h0JzsKICBmb3IgKGxldCBpID0gMDsgaSA8PSAzOyBp
KyspIHsgY29uc3QgdiA9IGxvICsgKGhpIC0gbG8pICogaSAvIDM7IGNvbnN0IHkgPSBZKHYpOyBn
LmJlZ2luUGF0aCgpOyBnLm1vdmVUbyhMMCwgeSk7IGcubGluZVRvKHcgLSBSMCwgeSk7IGcuc3Ry
b2tlKCk7IGcuZmlsbFRleHQoZm10TnVtKHYpLnJlcGxhY2UoJ+KIkicsICctJyksIEwwIC0gNCwg
eSArIDMpOyB9CiAgZy50ZXh0QWxpZ24gPSAnY2VudGVyJzsgZm9yIChjb25zdCBzIG9mIFs2MCwg
MzAsIDBdKSBnLmZpbGxUZXh0KHMgPyAnLScgKyBzICsgJ3MnIDogJzAnLCBYKG5vdyAtIHMgKiAx
MDAwKSwgaCAtIDMpOwogIGcuc3Ryb2tlU3R5bGUgPSBTRVJJRVNbMF07IGcubGluZVdpZHRoID0g
MS41OyBnLmJlZ2luUGF0aCgpOwogIHB0cy5mb3JFYWNoKChwLCBpKSA9PiBpID8gZy5saW5lVG8o
WChwWzBdKSwgWShwWzFdKSkgOiBnLm1vdmVUbyhYKHBbMF0pLCBZKHBbMV0pKSk7IGcuc3Ryb2tl
KCk7CiAgZy50ZXh0QWxpZ24gPSAnbGVmdCc7IGcuZmlsbFN0eWxlID0gJyNjZmQ4ZTMnOyBnLmZp
bGxUZXh0KGZtdE51bShwdHNbcHRzLmxlbmd0aCAtIDFdWzFdKS5yZXBsYWNlKCfiiJInLCAnLScp
ICsgJyAnICsgdW5pdCwgTDAgKyA0LCBUMCArIDgpOwp9CmNvbnN0IEwgPSB7IGJ1ZjogbmV3IEZs
b2F0MzJBcnJheSgwKSwgcmF0ZTogMTYwMDAsIHNpbmNlOiAwLCBybXM6IHVuZGVmaW5lZCwgcGVh
azogdW5kZWZpbmVkLCBsaXN0ZW46IGZhbHNlLCBhYzogbnVsbCwgdDogMCwgYnVzeTogZmFsc2Ug
fTsKZnVuY3Rpb24gcGNtRnJvbUFueSh4KSB7CiAgaWYgKCF4KSByZXR1cm4gbnVsbDsKICBpZiAo
QXJyYXkuaXNBcnJheSh4KSkgcmV0dXJuIEludDE2QXJyYXkuZnJvbSh4KTsKICBpZiAodHlwZW9m
IHggPT09ICdzdHJpbmcnKSB7IGNvbnN0IGIgPSBhdG9iKHgpOyBjb25zdCBuID0gYi5sZW5ndGgg
Pj4gMTsgY29uc3QgYSA9IG5ldyBJbnQxNkFycmF5KG4pOyBmb3IgKGxldCBpID0gMDsgaSA8IG47
IGkrKykgeyBjb25zdCB2ID0gYi5jaGFyQ29kZUF0KDIgKiBpKSB8IChiLmNoYXJDb2RlQXQoMiAq
IGkgKyAxKSA8PCA4KTsgYVtpXSA9IHYgPiAzMjc2NyA/IHYgLSA2NTUzNiA6IHY7IH0gcmV0dXJu
IGE7IH0KICByZXR1cm4gbnVsbDsKfQphc3luYyBmdW5jdGlvbiBwdWxsUGNtKCkgewogIGlmIChM
LmJ1c3kpIHJldHVybjsgTC5idXN5ID0gdHJ1ZTsKICB0cnkgewogICAgY29uc3QgciA9IGF3YWl0
IGFwaS5saXZlUGNtKEwuc2luY2UpOwogICAgaWYgKCFyKSByZXR1cm47CiAgICBjb25zdCBueCA9
IHBpY2sociwgJ25leHQnLCAnc2VxJywgJ3NpbmNlJywgJ24nKTsgaWYgKG54ICE9PSB1bmRlZmlu
ZWQpIEwuc2luY2UgPSBueDsKICAgIGlmIChpc051bShyLnJhdGUpKSBMLnJhdGUgPSByLnJhdGU7
CiAgICBsZXQgY2h1bmtzID0gci5jaHVua3MgfHwgci5wY20gfHwgci5kYXRhIHx8IHIuc2FtcGxl
cyB8fCBbXTsKICAgIGlmICghQXJyYXkuaXNBcnJheShjaHVua3MpIHx8IChjaHVua3MubGVuZ3Ro
ICYmIHR5cGVvZiBjaHVua3NbMF0gPT09ICdudW1iZXInKSkgY2h1bmtzID0gW2NodW5rc107CiAg
ICBmb3IgKGNvbnN0IGMgb2YgY2h1bmtzKSB7CiAgICAgIGNvbnN0IGEgPSBwY21Gcm9tQW55KGMg
JiYgdHlwZW9mIGMgPT09ICdvYmplY3QnICYmICFBcnJheS5pc0FycmF5KGMpID8gcGljayhjLCAn
cGNtJywgJ2RhdGEnLCAnYjY0JywgJ3NhbXBsZXMnKSA6IGMpOwogICAgICBpZiAoYyAmJiBpc051
bShjLnJhdGUpKSBMLnJhdGUgPSBjLnJhdGU7CiAgICAgIGlmICghYSB8fCAhYS5sZW5ndGgpIGNv
bnRpbnVlOwogICAgICBjb25zdCBmID0gbmV3IEZsb2F0MzJBcnJheShhLmxlbmd0aCk7IGZvciAo
bGV0IGkgPSAwOyBpIDwgYS5sZW5ndGg7IGkrKykgZltpXSA9IGFbaV0gLyAzMjc2ODsKICAgICAg
Y29uc3Qga2VlcCA9IE1hdGgubWluKEwucmF0ZSAqIDIsIEwuYnVmLmxlbmd0aCArIGYubGVuZ3Ro
KTsgY29uc3QgbmIgPSBuZXcgRmxvYXQzMkFycmF5KGtlZXApOwogICAgICBjb25zdCBvbGQgPSBM
LmJ1Zi5zdWJhcnJheShNYXRoLm1heCgwLCBMLmJ1Zi5sZW5ndGggLSAoa2VlcCAtIGYubGVuZ3Ro
KSkpOyBuYi5zZXQob2xkLCAwKTsgbmIuc2V0KGYuc3ViYXJyYXkoTWF0aC5tYXgoMCwgZi5sZW5n
dGggLSBrZWVwKSksIG9sZC5sZW5ndGgpOyBMLmJ1ZiA9IG5iOwogICAgICBpZiAoTC5saXN0ZW4p
IHBsYXlDaHVuayhmKTsKICAgICAgbGV0IHMgPSAwLCBwID0gMDsgZm9yIChjb25zdCB2IG9mIGYp
IHsgcyArPSB2ICogdjsgY29uc3QgYXYgPSBNYXRoLmFicyh2KTsgaWYgKGF2ID4gcCkgcCA9IGF2
OyB9CiAgICAgIEwucm1zID0gMTAgKiBNYXRoLmxvZzEwKHMgLyBmLmxlbmd0aCArIDFlLTEyKTsg
TC5wZWFrID0gMjAgKiBNYXRoLmxvZzEwKHAgKyAxZS05KTsKICAgIH0KICB9IGNhdGNoIChlKSB7
IC8qIGhvc3QgbWF5IG5vdCBzdHJlYW0geWV0ICovIH0gZmluYWxseSB7IEwuYnVzeSA9IGZhbHNl
OyB9Cn0KZnVuY3Rpb24gcGxheUNodW5rKGYpIHsKICBpZiAoIUwuYWMpIHJldHVybjsKICBjb25z
dCBiID0gTC5hYy5jcmVhdGVCdWZmZXIoMSwgZi5sZW5ndGgsIEwucmF0ZSk7IGIuY29weVRvQ2hh
bm5lbChmLCAwKTsKICBjb25zdCBzID0gTC5hYy5jcmVhdGVCdWZmZXJTb3VyY2UoKTsgcy5idWZm
ZXIgPSBiOyBzLmNvbm5lY3QoTC5hYy5kZXN0aW5hdGlvbik7CiAgY29uc3Qgbm93ID0gTC5hYy5j
dXJyZW50VGltZTsgaWYgKEwudCA8IG5vdyArIDAuMDUgfHwgTC50ID4gbm93ICsgMS4wKSBMLnQg
PSBub3cgKyAwLjE1OwogIHMuc3RhcnQoTC50KTsgTC50ICs9IGIuZHVyYXRpb247Cn0KZnVuY3Rp
b24gZHJhd1dhdmUoKSB7CiAgY29uc3QgYyA9ICQoJ2N2V2F2ZScpOyBjb25zdCBbZywgdywgaF0g
PSBzaXplQ2FudmFzKGMpOyBnLmNsZWFyUmVjdCgwLCAwLCB3LCBoKTsKICBjb25zdCB2dSA9IDQ2
OyBjb25zdCBXID0gdyAtIHZ1IC0gODsKICBnLnN0cm9rZVN0eWxlID0gJyMxZTI5M2EnOyBnLmJl
Z2luUGF0aCgpOyBnLm1vdmVUbygwLCBoIC8gMik7IGcubGluZVRvKFcsIGggLyAyKTsgZy5zdHJv
a2UoKTsKICBjb25zdCBuID0gTWF0aC5taW4oTC5idWYubGVuZ3RoLCBNYXRoLnJvdW5kKEwucmF0
ZSAqIDAuMDgpKTsgY29uc3QgYSA9IEwuYnVmLnN1YmFycmF5KEwuYnVmLmxlbmd0aCAtIG4pOwog
IGlmIChuKSB7CiAgICBnLnN0cm9rZVN0eWxlID0gU0VSSUVTWzBdOyBnLmxpbmVXaWR0aCA9IDE7
IGcuYmVnaW5QYXRoKCk7CiAgICBjb25zdCBzdGVwID0gbiAvIFc7CiAgICBmb3IgKGxldCB4ID0g
MDsgeCA8IFc7IHgrKykgeyBsZXQgbW4gPSAxLCBteCA9IC0xOyBjb25zdCBzMCA9IE1hdGguZmxv
b3IoeCAqIHN0ZXApLCBzMSA9IE1hdGgubWF4KHMwICsgMSwgTWF0aC5mbG9vcigoeCArIDEpICog
c3RlcCkpOyBmb3IgKGxldCBpID0gczA7IGkgPCBzMSAmJiBpIDwgbjsgaSsrKSB7IGNvbnN0IHYg
PSBhW2ldOyBpZiAodiA8IG1uKSBtbiA9IHY7IGlmICh2ID4gbXgpIG14ID0gdjsgfSBpZiAobW4g
PiBteCkgY29udGludWU7IGcubW92ZVRvKHggKyAuNSwgaCAvIDIgLSBteCAqIGggLyAyKTsgZy5s
aW5lVG8oeCArIC41LCBoIC8gMiAtIG1uICogaCAvIDIgKyAuNSk7IH0KICAgIGcuc3Ryb2tlKCk7
CiAgfSBlbHNlIHsgZy5maWxsU3R5bGUgPSAnIzZjN2I5MCc7IGcuZm9udCA9ICcxMXB4IHN5c3Rl
bS11aSc7IGcuZmlsbFRleHQoJ9eQ15nXnyDXkNeV15PXmdeVINeX15knLCBXIC8gMiAtIDMwLCBo
IC8gMiAtIDYpOyB9CiAgLy8gVlUgKHNjYWxlIC02MC4uMCBkQkZTKQogIGNvbnN0IHgwID0gdyAt
IHZ1OyBnLmZpbGxTdHlsZSA9ICcjMGYxNTFmJzsgZy5maWxsUmVjdCh4MCwgNCwgMTQsIGggLSA4
KTsKICBjb25zdCBZZCA9IChkKSA9PiA0ICsgKGggLSA4KSAqIChNYXRoLm1pbigwLCBNYXRoLm1h
eCgtNjAsIGQpKSAvIC02MCk7CiAgaWYgKGlzTnVtKEwucm1zKSkgeyBnLmZpbGxTdHlsZSA9ICcj
NGE2ZmE4JzsgZy5maWxsUmVjdCh4MCwgWWQoTC5ybXMpLCAxNCwgaCAtIDQgLSBZZChMLnJtcykp
OyB9CiAgaWYgKGlzTnVtKEwucGVhaykpIHsgZy5maWxsU3R5bGUgPSAnI2MwYzhkNCc7IGcuZmls
bFJlY3QoeDAsIFlkKEwucGVhayksIDE0LCAyKTsgfQogIGcuZmlsbFN0eWxlID0gJyM2YzdiOTAn
OyBnLmZvbnQgPSAnOXB4IHN5c3RlbS11aSc7IGcudGV4dEFsaWduID0gJ2xlZnQnOwogIGZvciAo
Y29uc3QgZCBvZiBbMCwgLTIwLCAtNDAsIC02MF0pIGcuZmlsbFRleHQoU3RyaW5nKGQpLCB4MCAr
IDE3LCBZZChkKSArIDMpOwp9CmZ1bmN0aW9uIGRyYXdMaXZlKCkgewogIGlmIChTLnNjcmVlbiAh
PT0gJ2xpdmUnKSByZXR1cm47CiAgZHJhd1dhdmUoKTsgZHJhd1NlcmllcygkKCdjdlJzc2knKSwg
aGlzdC5yc3NpLCAnZEJtJyk7IGRyYXdTZXJpZXMoJCgnY3ZMb3NzJyksIGhpc3QubG9zcywgJyUn
KTsgZHJhd1NlcmllcygkKCdjdkticHMnKSwgaGlzdC5rYnBzLCAna2JwcycpOyByZW5kZXJMaXZl
U3RhdHMoKTsKfQokKCdidG5MaXN0ZW4nKS5vbmNsaWNrID0gKCkgPT4gewogIEwubGlzdGVuID0g
IUwubGlzdGVuOwogIGlmIChMLmxpc3RlbiAmJiAhTC5hYykgeyB0cnkgeyBMLmFjID0gbmV3ICh3
aW5kb3cuQXVkaW9Db250ZXh0IHx8IHdpbmRvdy53ZWJraXRBdWRpb0NvbnRleHQpKCk7IH0gY2F0
Y2ggKGUpIHsgdG9hc3QoJ1dlYkF1ZGlvINec15Ag15bXnteZ158nKTsgTC5saXN0ZW4gPSBmYWxz
ZTsgfSB9CiAgaWYgKEwuYWMgJiYgTC5hYy5zdGF0ZSA9PT0gJ3N1c3BlbmRlZCcpIEwuYWMucmVz
dW1lKCk7CiAgJCgnYnRuTGlzdGVuJykuaW5uZXJIVE1MID0gTC5saXN0ZW4gPyBpY29uKCd2b2x4
JykgKyAn15TXpNeh16cg16nXnteZ16LXlCcgOiBpY29uKCd2b2wnKSArICfXqdee16Ig15HXqNee
16fXldec15nXnSc7Cn07CiQoJ2J0blJlYycpLm9uY2xpY2sgPSBhc3luYyAoKSA9PiB7IGNvbnN0
IG9uID0gIShTLnN0YXRlICYmIFMuc3RhdGUubGl2ZSAmJiBTLnN0YXRlLmxpdmUucmVjKTsgY29u
c3QgciA9IGF3YWl0IHNhZmUoYXBpLmxpdmVSZWMob24pLCAn15TXlNen15zXmNeUJyk7IGlmIChy
KSB0b2FzdChvbiA/ICfXnten15zXmdeYJyA6ICfXlNeU16fXnNeY15Qg16DXqdee16jXlCcpOyBw
b2xsKCk7IH07CiQoJ2J0blNuYXAnKS5vbmNsaWNrID0gYXN5bmMgKCkgPT4geyBjb25zdCByID0g
YXdhaXQgc2FmZShhcGkuc25hcHNob3QoJCgnc25hcE5vdGVzJykudmFsdWUpLCAn16nXnteZ16jX
qiDXpteZ15zXldedINeU157XpteRJyk7IGlmIChyKSB7ICQoJ3NuYXBOb3RlcycpLnZhbHVlID0g
Jyc7IHRvYXN0KCfXoNep157XqC4g15DXpNep16gg15zXpNeq15XXlyDXkNeV16rXlSDXkdec16nX
ldeg15nXqiDXqteV16bXkNeV16ouJyk7IH0gfTsKCi8qID09PT09IHJlc3VsdHMgc2NyZWVuID09
PT09ICovCmFzeW5jIGZ1bmN0aW9uIGxvYWRSZXN1bHRzKCkgeyBjb25zdCByID0gYXdhaXQgc2Fm
ZShhcGkucmVzdWx0cygpLCAn16rXldem15DXldeqJyk7IGlmIChyKSBTLnJ1bnMgPSBub3JtUnVu
cyhyKTsgfQpmdW5jdGlvbiByZW5kZXJSZXN1bHRzKCkgewogIGNvbnN0IGZzID0gJCgnZlN0YWdl
JyksIGZ0ID0gJCgnZlRlc3QnKSwgZmIgPSAkKCdmQm9hcmQnKTsKICBjb25zdCBrZWVwID0gW2Zz
LnZhbHVlLCBmdC52YWx1ZSwgZmIudmFsdWVdOwogIGZzLmlubmVySFRNTCA9ICc8b3B0aW9uIHZh
bHVlPSIiPteb15wg15TXqdec15HXmdedPC9vcHRpb24+JyArIFMuY2F0LnN0YWdlcy5tYXAoKHMp
ID0+ICc8b3B0aW9uIHZhbHVlPSInICsgZXNjKHMuaWQpICsgJyI+JyArIGVzYyhzLmlkICsgJyDC
tyAnICsgcy5uYW1lKSArICc8L29wdGlvbj4nKS5qb2luKCcnKTsKICBjb25zdCB0ZXN0SWRzID0g
Wy4uLm5ldyBTZXQoUy5ydW5zLm1hcCgocikgPT4gci50ZXN0SWQpKV07CiAgZnQuaW5uZXJIVE1M
ID0gJzxvcHRpb24gdmFsdWU9IiI+15vXnCDXlNeR15PXmden15XXqjwvb3B0aW9uPicgKyB0ZXN0
SWRzLm1hcCgoaWQpID0+ICc8b3B0aW9uIHZhbHVlPSInICsgZXNjKGlkKSArICciPicgKyBlc2Mo
Uy5ieUlkW2lkXSA/IFMuYnlJZFtpZF0udGl0bGUgOiBpZCkgKyAnPC9vcHRpb24+Jykuam9pbign
Jyk7CiAgY29uc3QgYmRzID0gWy4uLm5ldyBTZXQoUy5ydW5zLm1hcCgocikgPT4gci5ib2FyZCku
ZmlsdGVyKEJvb2xlYW4pKV07CiAgZmIuaW5uZXJIVE1MID0gJzxvcHRpb24gdmFsdWU9IiI+15vX
nCDXlNec15XXl9eV16o8L29wdGlvbj4nICsgYmRzLm1hcCgoYikgPT4gJzxvcHRpb24+JyArIGVz
YyhiKSArICc8L29wdGlvbj4nKS5qb2luKCcnKTsKICBmcy52YWx1ZSA9IGtlZXBbMF07IGZ0LnZh
bHVlID0gdGVzdElkcy5pbmNsdWRlcyhrZWVwWzFdKSA/IGtlZXBbMV0gOiAnJzsgZmIudmFsdWUg
PSBiZHMuaW5jbHVkZXMoa2VlcFsyXSkgPyBrZWVwWzJdIDogJyc7CiAgY29uc3Qgcm93cyA9IFMu
cnVucy5maWx0ZXIoKHIpID0+IHsKICAgIGNvbnN0IHQgPSBTLmJ5SWRbci50ZXN0SWRdOwogICAg
aWYgKGZzLnZhbHVlICYmICghdCB8fCBTdHJpbmcodC5zdGFnZSkgIT09IGZzLnZhbHVlKSkgcmV0
dXJuIGZhbHNlOwogICAgaWYgKGZ0LnZhbHVlICYmIHIudGVzdElkICE9PSBmdC52YWx1ZSkgcmV0
dXJuIGZhbHNlOwogICAgaWYgKGZiLnZhbHVlICYmIHIuYm9hcmQgIT09IGZiLnZhbHVlKSByZXR1
cm4gZmFsc2U7CiAgICByZXR1cm4gdHJ1ZTsKICB9KTsKICBTLmNtcFNlbCA9IFMuY21wU2VsIHx8
IHt9OwogIGNvbnN0IGNrID0gY21wS2V5KCk7CiAgJCgncnVuc0JvZHknKS5pbm5lckhUTUwgPSBy
b3dzLmxlbmd0aCA/IHJvd3MubWFwKChyKSA9PiB7CiAgICBjb25zdCB0ID0gUy5ieUlkW3IudGVz
dElkXTsKICAgIGNvbnN0IGNmZyA9IChyLnN0ZXBzWzBdICYmIHIuc3RlcHNbMF0uY2ZnKSB8fCAo
dCAmJiB0LnBhcmFtcykgfHwge307CiAgICBjb25zdCBzd2sgPSBzdGVwQ29sS2V5KHQgfHwge30s
IHIpOyBjb25zdCByYWRpb09mZiA9IFN0cmluZyhjZmcucmFkaW8pID09PSAnMCcgJiYgc3drICE9
PSAncmFkaW8nOyAvLyByYWRpbyBvZmY6IHR4IHBvd2VyIC8gcmFkaW8gbGluayBtZWFuIG5vdGhp
bmcKICAgIGNvbnN0IGNzID0gWydsaW5rJywgJ2NvZGVjJywgJ3JhdGUnLCAndHhwd3InXS5maWx0
ZXIoKGspID0+IGNmZ1trXSAhPT0gdW5kZWZpbmVkICYmIGsgIT09IHN3ayAmJiAhKHJhZGlvT2Zm
ICYmIChrID09PSAndHhwd3InIHx8IChrID09PSAnbGluaycgJiYgY2ZnLmxpbmsgIT09ICd1c2In
KSkpKS5tYXAoKGspID0+IGNmZ0NoaXAoaywgY2ZnW2tdKSkuY29uY2F0KHJhZGlvT2ZmID8gWyfX
qNeT15nXlSDXm9eR15XXmSddIDogW10pLmNvbmNhdChzd2sgPyBbJ9ee16nXqteg15Q6ICcgKyAo
Q0ZHX0xBQkVMW3N3a10gfHwgc3drKV0gOiBbXSkuam9pbignIMK3ICcpOwogICAgY29uc3QgcnQg
PSByLnN0ZXBzLm1hcCgocykgPT4gcy5maWVsZHMucmF0aW5nKS5maWx0ZXIoKHYpID0+IHYgIT09
IHVuZGVmaW5lZCAmJiB2ICE9PSBudWxsICYmIHYgIT09ICcnKTsKICAgIGNvbnN0IG90aGVyID0g
Y2sgIT09IG51bGwgJiYgIVMuY21wU2VsW3IuaWRdICYmIHhLZXlPZihyKSAhPT0gY2s7CiAgICBj
b25zdCBzdGFnZSA9IHQgPyAoUy5jYXQuc3RhZ2VzLmZpbmQoKHgpID0+IFN0cmluZyh4LmlkKSA9
PT0gU3RyaW5nKHQuc3RhZ2UpKSB8fCB7fSkubmFtZSB8fCB0LnN0YWdlIDogJ+KAlCc7CiAgICBy
ZXR1cm4gJzx0cj48dGQ+PGlucHV0IHR5cGU9ImNoZWNrYm94IiBkYXRhLWNtcD0iJyArIGVzYyhy
LmlkKSArICciJyArIChTLmNtcFNlbFtyLmlkXSA/ICcgY2hlY2tlZCcgOiAnJykgKyAob3RoZXIg
PyAnIGRpc2FibGVkIHRpdGxlPSLXpteZ16ggWCDXqdeV16DXlCDXnteU16jXmdem15XXqiDXqdeh
15nXnteg16oiJyA6ICcnKSArICc+PC90ZD48dGQgY2xhc3M9Im51bSI+JyArIGVzYyhmbXRUaW1l
KHIudGltZSkpICsgJzwvdGQ+PHRkPjxhIGRhdGEtb3Blbj0iJyArIGVzYyhyLmlkKSArICciPicg
KyBiaWRpKHQgPyB0LnRpdGxlIDogJ9em15nXnNeV150g157XpteRICjXl9eZKScpICsgJzwvYT48
L3RkPjx0ZD4nICsgZXNjKHN0YWdlKSArCiAgICAgICc8L3RkPjx0ZCBzdHlsZT0id2hpdGUtc3Bh
Y2U6bm93cmFwIj4nICsgYmRDaGlwKCd0eCcpICsgKHIuYm9hcmQgPyAnIDxiZGk+JyArIGVzYyhy
LmJvYXJkKSArICc8L2JkaT4nIDogJycpICsgJzwvdGQ+PHRkIGNsYXNzPSJudW0iPicgKyByLnN0
ZXBzLmxlbmd0aCArICc8L3RkPjx0ZCBjbGFzcz0ibXUiPicgKyBiaWRpKGNzKSArICc8L3RkPjx0
ZCBjbGFzcz0ibnVtIj4nICsgZXNjKHJ0LmpvaW4oJyDCtyAnKSB8fCAn4oCUJykgKyAnPC90ZD48
dGQgY2xhc3M9Im11IiBzdHlsZT0ibWF4LXdpZHRoOjIwMHB4O292ZXJmbG93OmhpZGRlbjt0ZXh0
LW92ZXJmbG93OmVsbGlwc2lzO3doaXRlLXNwYWNlOm5vd3JhcCIgdGl0bGU9IicgKyBlc2Moci5u
b3RlcykgKyAnIj4nICsgYmlkaShyLm5vdGVzIHx8ICcnKSArICc8L3RkPjx0ZCBjbGFzcz0iJyAr
IChyLnN0YXR1cyA9PT0gJ3NraXBwZWQnID8gJ3N0LXNraXAnIDogci5zdGF0dXMgPT09ICdmYWls
ZWQnIHx8IHIuc3RhdHVzID09PSAnZXJyb3InID8gJ3N0LWJhZCcgOiAnc3Qtb2snKSArICciPicg
KyBlc2MoU1RBVFVTX05BTUVbci5zdGF0dXNdIHx8IHIuc3RhdHVzKSArICc8L3RkPjwvdHI+JzsK
ICB9KS5qb2luKCcnKSA6ICc8dHI+PHRkIGNvbHNwYW49IjEwIiBjbGFzcz0iZW1wdHkiPteQ15nX
nyDXqteV16bXkNeV16ouPC90ZD48L3RyPic7CiAgZG9jdW1lbnQucXVlcnlTZWxlY3RvckFsbCgn
W2RhdGEtY21wXScpLmZvckVhY2goKGMpID0+IGMub25jaGFuZ2UgPSAoKSA9PiB7CiAgICBjb25z
dCByID0gUy5ydW5zLmZpbmQoKHgpID0+IFN0cmluZyh4LmlkKSA9PT0gYy5kYXRhc2V0LmNtcCk7
IGNvbnN0IGsgPSBjbXBLZXkoKTsKICAgIGlmIChjLmNoZWNrZWQgJiYgayAhPT0gbnVsbCAmJiBy
ICYmIHhLZXlPZihyKSAhPT0gaykgeyBjLmNoZWNrZWQgPSBmYWxzZTsgdG9hc3QoJ9eQ16TXqdeo
INec15TXqdeV15XXqiDXqNenINeo15nXpteV16og16LXnSDXkNeV16rXlSDXpteZ16ggWCcsIHRy
dWUpOyByZXR1cm47IH0KICAgIFMuY21wU2VsW2MuZGF0YXNldC5jbXBdID0gYy5jaGVja2VkOyBy
ZW5kZXJSZXN1bHRzKCk7CiAgfSk7CiAgZG9jdW1lbnQucXVlcnlTZWxlY3RvckFsbCgnW2RhdGEt
b3Blbl0nKS5mb3JFYWNoKChhKSA9PiBhLm9uY2xpY2sgPSAoKSA9PiB7IGNvbnN0IHIgPSBTLnJ1
bnMuZmluZCgoeCkgPT4gU3RyaW5nKHguaWQpID09PSBhLmRhdGFzZXQub3Blbik7IGlmICghcikg
cmV0dXJuOyBpZiAoIVMuYnlJZFtyLnRlc3RJZF0pIHsgb3BlblJ1bk1vZGFsKHIpOyByZXR1cm47
IH0gUy5zZWwgPSByLnRlc3RJZDsgUy5zZWxSdW5bci50ZXN0SWRdID0gci5pZDsgUy5yZXNPcGVu
W3IudGVzdElkXSA9IHRydWU7IHNob3coJ3Rlc3RzJyk7IHJlbmRlclRyZWUoKTsgcmVuZGVyRGV0
YWlsKCk7IH0pOwogIFtmcywgZnQsIGZiXS5mb3JFYWNoKCh4KSA9PiB4Lm9uY2hhbmdlID0gcmVu
ZGVyUmVzdWx0cyk7CiAgJCgnY3N2TGluaycpLmhyZWYgPSBhcGkuY3N2VXJsKCk7CiAgcmVuZGVy
Q21wTWV0cmljcygpOyBkcmF3Q29tcGFyZSgpOwp9CmZ1bmN0aW9uIGNtcFJ1bnMoKSB7IHJldHVy
biBTLnJ1bnMuZmlsdGVyKChyKSA9PiBTLmNtcFNlbCAmJiBTLmNtcFNlbFtyLmlkXSk7IH0KLy8g
eCBrZXkgb2YgYSBydW4gZm9yIGNvbXBhcmU6IHN3ZWVwIGtleSwgZWxzZSBtYW51YWwtc3dlZXAg
ZmllbGQsIGVsc2Ugc3RlcCBudW1iZXIKZnVuY3Rpb24geEtleU9mKHIpIHsgY29uc3QgdCA9IFMu
YnlJZFtyLnRlc3RJZF0gfHwge307IHJldHVybiBzdGVwQ29sS2V5KHQsIHIpIHx8ICh0Lm1hbnVh
bF9zd2VlcCAmJiAnbTonICsgdC5tYW51YWxfc3dlZXAuZmllbGQpIHx8ICcjJzsgfQpmdW5jdGlv
biBjbXBLZXkoKSB7IGNvbnN0IGMgPSBjbXBSdW5zKCk7IHJldHVybiBjLmxlbmd0aCA/IHhLZXlP
ZihjWzBdKSA6IG51bGw7IH0KLy8gc25hcHNob3QgLyB1bmtub3duLXRlc3QgcnVuOiBnZW5lcmlj
IHJlYWQtb25seSB2aWV3CmZ1bmN0aW9uIG9wZW5SdW5Nb2RhbChyKSB7CiAgY29uc3QgbWsgPSBb
Li4ubmV3IFNldChyLnN0ZXBzLmZsYXRNYXAoKHMpID0+IE9iamVjdC5rZXlzKHMubWV0cmljcyB8
fCB7fSkpKV0uZmlsdGVyKChtKSA9PiBNRVRSSUNTW21dICYmIHIuc3RlcHMuc29tZSgocykgPT4g
cy5tZXRyaWNzICYmIHMubWV0cmljc1ttXSAhPT0gbnVsbCAmJiBzLm1ldHJpY3NbbV0gIT09IHVu
ZGVmaW5lZCkpOyAvLyBIZWJyZXctbmFtZWQgbWV0cmljcyB3aXRoIGEgdmFsdWUgb25seQogIGxl
dCBoID0gJzxkaXYgY2xhc3M9InJvdyI+PGgxIHN0eWxlPSJmbGV4OjEiPtem15nXnNeV150g157X
pteRIMK3IDxiZGkgY2xhc3M9Im51bSI+JyArIGVzYyhmbXRUaW1lKHIudGltZSkpICsgJzwvYmRp
PjwvaDE+PGJ1dHRvbiBpZD0icm1DbG9zZSI+16HXkteV16g8L2J1dHRvbj48L2Rpdj4nOwogIGlm
IChyLm5vdGVzKSBoICs9ICc8ZGl2IGNsYXNzPSJ3aHkiPicgKyBiaWRpKHIubm90ZXMpICsgJzwv
ZGl2Pic7CiAgY29uc3QgY2ZnID0gKHIuc3RlcHNbMF0gJiYgci5zdGVwc1swXS5jZmcpIHx8IHt9
OwogIGggKz0gJzxkaXYgY2xhc3M9ImNoaXBzIj4nICsgT2JqZWN0LmtleXMoY2ZnKS5maWx0ZXIo
KGspID0+IENGR19MQUJFTFtrXSkubWFwKChrKSA9PiBjZmdDaGlwSHRtbChrLCBjZmdba10pKS5q
b2luKCcnKSArICc8L2Rpdj4nOwogIGggKz0gJzx0YWJsZSBjbGFzcz0ic3QiPjx0aGVhZD48dHI+
PHRoPiM8L3RoPicgKyBtay5tYXAoKG0pID0+ICc8dGg+JyArIGVzYygoTUVUUklDU1ttXSB8fCBb
bV0pWzBdKSArICc8c3BhbiBjbGFzcz0idSI+PGJkaT4nICsgZXNjKChNRVRSSUNTW21dIHx8IFtd
KVsxXSB8fCBTLnVuaXRzW21dIHx8ICcnKSArICc8L2JkaT48L3NwYW4+PC90aD4nKS5qb2luKCcn
KSArICc8dGg+PC90aD48L3RyPjwvdGhlYWQ+PHRib2R5PicgKwogICAgci5zdGVwcy5tYXAoKHMs
IGkpID0+ICc8dHI+PHRkIGNsYXNzPSJtdSI+JyArIChpICsgMSkgKyAnPC90ZD4nICsgbWsubWFw
KChtKSA9PiBtID09PSAnZnInID8gJzx0ZD4nICsgZm10RnIocy5tZXRyaWNzLmZyKSArICc8L3Rk
PicgOiAnPHRkIGNsYXNzPSJuIj4nICsgZm10TnVtKHMubWV0cmljc1ttXSwgbSkgKyAnPC90ZD4n
KS5qb2luKCcnKSArICc8dGQ+JyArIChzLndhdiA/ICc8YnV0dG9uIGNsYXNzPSJ4cyIgZGF0YS1t
cGxheT0iJyArIGVzYyhzLndhdikgKyAnIj4nICsgaWNvbigncGxheScpICsgJ9eg15LXnzwvYnV0
dG9uPicgOiAnJykgKyAnPC90ZD48L3RyPicpLmpvaW4oJycpICsgJzwvdGJvZHk+PC90YWJsZT4n
OwogICQoJ3J1bk1vZGFsSW4nKS5pbm5lckhUTUwgPSBoOyAkKCdydW5Nb2RhbCcpLmNsYXNzTGlz
dC5hZGQoJ29uJyk7CiAgY29uc3QgY2xvc2UgPSAoKSA9PiAkKCdydW5Nb2RhbCcpLmNsYXNzTGlz
dC5yZW1vdmUoJ29uJyk7CiAgJCgncm1DbG9zZScpLm9uY2xpY2sgPSBjbG9zZTsgJCgncnVuTW9k
YWwnKS5vbmNsaWNrID0gKGUpID0+IHsgaWYgKGUudGFyZ2V0ID09PSAkKCdydW5Nb2RhbCcpKSBj
bG9zZSgpOyB9OwogICQoJ3J1bk1vZGFsSW4nKS5xdWVyeVNlbGVjdG9yQWxsKCdbZGF0YS1tcGxh
eV0nKS5mb3JFYWNoKChiKSA9PiBiLm9uY2xpY2sgPSAoKSA9PiB7IGNvbnN0IHAgPSAkKCdwbGF5
ZXInKTsgcC5zcmMgPSBhcGkud2F2VXJsKGIuZGF0YXNldC5tcGxheS5pbmRleE9mKCcvJykgPCAw
ID8gci5pZCArICcvJyArIGIuZGF0YXNldC5tcGxheSA6IGIuZGF0YXNldC5tcGxheSk7IHAucGxh
eSgpLmNhdGNoKChlKSA9PiB0b2FzdCgn15TXoNeS15nXoNeUINeg15vXqdec15Q6ICcgKyBlLm1l
c3NhZ2UsIHRydWUpKTsgfSk7Cn0KZnVuY3Rpb24gcmVuZGVyQ21wTWV0cmljcygpIHsKICBjb25z
dCBzZWwgPSAkKCdjTWV0cmljJyk7IGNvbnN0IGtlZXAgPSBzZWwudmFsdWU7IGNvbnN0IGtzID0g
bmV3IFNldCgpOwogIGZvciAoY29uc3QgciBvZiBjbXBSdW5zKCkpIGZvciAoY29uc3QgcyBvZiBy
LnN0ZXBzKSBmb3IgKGNvbnN0IGsgb2YgT2JqZWN0LmtleXMocy5tZXRyaWNzIHx8IHt9KSkgaWYg
KGsgIT09ICdmcicgJiYgaXNOdW0oTnVtYmVyKHMubWV0cmljc1trXSkpKSBrcy5hZGQoayk7CiAg
Zm9yIChjb25zdCByIG9mIGNtcFJ1bnMoKSkgZm9yIChjb25zdCBzIG9mIHIuc3RlcHMpIGZvciAo
Y29uc3QgayBvZiBPYmplY3Qua2V5cyhzLmZpZWxkcyB8fCB7fSkpIGlmIChrICE9PSAnbm90ZXMn
ICYmIGsgIT09ICdvYnN0YWNsZScgJiYgcy5maWVsZHNba10gIT09ICcnICYmIGlzRmluaXRlKE51
bWJlcihzLmZpZWxkc1trXSkpKSBrcy5hZGQoJ2Y6JyArIGspOwogIC8vIG9ubHkgbWV0cmljcyB3
aXRoIGEgSGVicmV3IG5hbWUgKG5vIHJhdyBrZXlzIGxpa2UgInNlY29uZHMiKSwgdGhlIHRlc3Qn
cyBvd24gbWV0cmljcyBmaXJzdCAoc28gdGhlIGRlZmF1bHQgaXMgbWVhbmluZ2Z1bCkKICBjb25z
dCBvd24gPSBbXTsgZm9yIChjb25zdCByIG9mIGNtcFJ1bnMoKSkgeyBjb25zdCB0ID0gUy5ieUlk
W3IudGVzdElkXSB8fCB7fTsgZm9yIChjb25zdCBtIG9mICh0Lm1ldHJpY3MgfHwgW10pKSBvd24u
cHVzaChtKTsgZm9yIChjb25zdCBtIG9mICh0Lm1hbnVhbCB8fCBbXSkpIG93bi5wdXNoKCdmOicg
KyBtKTsgfQogIGNvbnN0IGxpc3QgPSBbLi4ubmV3IFNldChvd24uY29uY2F0KFsuLi5rc10pKV0u
ZmlsdGVyKChrKSA9PiBrcy5oYXMoaykgJiYgKGsuc3RhcnRzV2l0aCgnZjonKSA/IE1BTlVBTFtr
LnNsaWNlKDIpXSA6IE1FVFJJQ1Nba10pKTsKICBzZWwuaW5uZXJIVE1MID0gbGlzdC5sZW5ndGgg
PyBsaXN0Lm1hcCgoaykgPT4geyBjb25zdCBtID0gay5zdGFydHNXaXRoKCdmOicpID8gTUFOVUFM
W2suc2xpY2UoMildIDogTUVUUklDU1trXTsgcmV0dXJuICc8b3B0aW9uIHZhbHVlPSInICsgZXNj
KGspICsgJyI+JyArIGVzYygobSA/IG1bMF0gKyAnICgnICsgbVsxXSArICcpJyA6IGspKSArICc8
L29wdGlvbj4nOyB9KS5qb2luKCcnKSA6ICc8b3B0aW9uIHZhbHVlPSIiPteh157XnyDXqNeZ16bX
ldeqINeR15jXkdec15Q8L29wdGlvbj4nOwogIGlmIChsaXN0LmluY2x1ZGVzKGtlZXApKSBzZWwu
dmFsdWUgPSBrZWVwOwogIHNlbC5vbmNoYW5nZSA9IGRyYXdDb21wYXJlOwp9CmZ1bmN0aW9uIGRy
YXdDb21wYXJlKCkgewogIGNvbnN0IGMgPSAkKCdjdkNtcCcpOyBjb25zdCBbZywgdywgaF0gPSBz
aXplQ2FudmFzKGMpOyBnLmNsZWFyUmVjdCgwLCAwLCB3LCBoKTsKICBjb25zdCBrZXkgPSAkKCdj
TWV0cmljJykudmFsdWU7IGNvbnN0IHJ1bnMgPSBjbXBSdW5zKCk7CiAgZy5mb250ID0gJzExcHgg
c3lzdGVtLXVpJzsgZy5maWxsU3R5bGUgPSAnIzZjN2I5MCc7CiAgaWYgKCFrZXkgfHwgIXJ1bnMu
bGVuZ3RoKSB7IGcudGV4dEFsaWduID0gJ2NlbnRlcic7IGcuZmlsbFRleHQoJ9eh157XnyDXqNeZ
16bXldeqINeR15jXkdec15Qg15XXkdeX16gg157Xk9eTJywgdyAvIDIsIGggLyAyKTsgJCgnY21w
TGVnZW5kJykuaW5uZXJIVE1MID0gJyc7IHJldHVybjsgfQogIGNvbnN0IGdldCA9IChzKSA9PiBr
ZXkuc3RhcnRzV2l0aCgnZjonKSA/IE51bWJlcihzLmZpZWxkc1trZXkuc2xpY2UoMildKSA6IE51
bWJlcihtZXRyaWNWYWwocy5tZXRyaWNzLCBrZXkpKTsKICBjb25zdCBzZXJpZXMgPSBydW5zLm1h
cCgocikgPT4gewogICAgY29uc3QgdCA9IFMuYnlJZFtyLnRlc3RJZF07IGNvbnN0IHNrID0gc3Rl
cENvbEtleSh0IHx8IHt9LCByKTsgY29uc3QgbXMgPSB0ICYmIHQubWFudWFsX3N3ZWVwOwogICAg
cmV0dXJuIHsgciwgcHRzOiByLnN0ZXBzLm1hcCgocywgaSkgPT4gewogICAgICBsZXQgeCA9IHMu
dmFsdWUgIT09IHVuZGVmaW5lZCA/IHMudmFsdWUgOiBzayA/IHMuY2ZnW3NrXSA6IHVuZGVmaW5l
ZDsKICAgICAgaWYgKHggPT09IHVuZGVmaW5lZCAmJiBtcykgeCA9IHMuZmllbGRzW21zLmZpZWxk
XSAhPT0gdW5kZWZpbmVkICYmIHMuZmllbGRzW21zLmZpZWxkXSAhPT0gJycgPyBzLmZpZWxkc1tt
cy5maWVsZF0gOiB1bmRlZmluZWQ7CiAgICAgIGlmICh4ID09PSB1bmRlZmluZWQpIHggPSBpICsg
MTsKICAgICAgcmV0dXJuIFt4LCBnZXQocyldOwogICAgfSkuZmlsdGVyKChwKSA9PiBpc051bShw
WzFdKSkgfTsKICB9KTsKICBjb25zdCB4cyA9IFtdOyBmb3IgKGNvbnN0IHMgb2Ygc2VyaWVzKSBm
b3IgKGNvbnN0IHAgb2Ygcy5wdHMpIGlmICgheHMubWFwKFN0cmluZykuaW5jbHVkZXMoU3RyaW5n
KHBbMF0pKSkgeHMucHVzaChwWzBdKTsKICBjb25zdCBudW1lcmljID0geHMuZXZlcnkoKHgpID0+
IGlzRmluaXRlKE51bWJlcih4KSkpOwogIGlmIChudW1lcmljKSB4cy5zb3J0KChhLCBiKSA9PiBO
dW1iZXIoYSkgLSBOdW1iZXIoYikpOwogIGNvbnN0IHlzID0gc2VyaWVzLmZsYXRNYXAoKHMpID0+
IHMucHRzLm1hcCgocCkgPT4gcFsxXSkpOwogIGlmICgheXMubGVuZ3RoKSB7IGcudGV4dEFsaWdu
ID0gJ2NlbnRlcic7IGcuZmlsbFRleHQoJ9eQ15nXnyDXoteo15vXmdedINec157Xk9eTINeU15bX
lCcsIHcgLyAyLCBoIC8gMik7IHJldHVybjsgfQogIGxldCBsbyA9IE1hdGgubWluKC4uLnlzKSwg
aGkgPSBNYXRoLm1heCguLi55cyk7IGlmIChoaSAtIGxvIDwgMWUtOSkgeyBoaSArPSAxOyBsbyAt
PSAxOyB9IGNvbnN0IG5uID0gbG8gPj0gMDsgY29uc3QgcGQgPSAoaGkgLSBsbykgKiAwLjA4OyBs
byAtPSBwZDsgaGkgKz0gcGQ7IGlmIChubiAmJiBsbyA8IDApIGxvID0gMDsKICBjb25zdCBMMCA9
IDQ4LCBSMCA9IDE0LCBUMCA9IDIyLCBCMCA9IDI0OwogIGNvbnN0IHhNaW4gPSBudW1lcmljID8g
TnVtYmVyKHhzWzBdKSA6IDAsIHhNYXggPSBudW1lcmljID8gTnVtYmVyKHhzW3hzLmxlbmd0aCAt
IDFdKSA6IHhzLmxlbmd0aCAtIDE7CiAgY29uc3QgWCA9ICh4KSA9PiB7IGNvbnN0IHYgPSBudW1l
cmljID8gTnVtYmVyKHgpIDogeHMubWFwKFN0cmluZykuaW5kZXhPZihTdHJpbmcoeCkpOyByZXR1
cm4gTDAgKyAodyAtIEwwIC0gUjApICogKHhNYXggPT09IHhNaW4gPyAwLjUgOiAodiAtIHhNaW4p
IC8gKHhNYXggLSB4TWluKSk7IH07CiAgY29uc3QgWSA9ICh2KSA9PiBUMCArIChoIC0gVDAgLSBC
MCkgKiAoMSAtICh2IC0gbG8pIC8gKGhpIC0gbG8pKTsKICBnLnN0cm9rZVN0eWxlID0gJyMxZTI5
M2EnOyBnLmxpbmVXaWR0aCA9IDE7IGcudGV4dEFsaWduID0gJ3JpZ2h0JzsKICBmb3IgKGxldCBp
ID0gMDsgaSA8PSA0OyBpKyspIHsgY29uc3QgdiA9IGxvICsgKGhpIC0gbG8pICogaSAvIDQ7IGcu
YmVnaW5QYXRoKCk7IGcubW92ZVRvKEwwLCBZKHYpKTsgZy5saW5lVG8odyAtIFIwLCBZKHYpKTsg
Zy5zdHJva2UoKTsgZy5maWxsVGV4dChmbXROdW0odikucmVwbGFjZSgn4oiSJywgJy0nKSwgTDAg
LSA1LCBZKHYpICsgNCk7IH0KICBnLnRleHRBbGlnbiA9ICdjZW50ZXInOyBmb3IgKGNvbnN0IHgg
b2YgeHMpIGcuZmlsbFRleHQoU3RyaW5nKHgpLCBYKHgpLCBoIC0gNyk7CiAgY29uc3QgbSA9IGtl
eS5zdGFydHNXaXRoKCdmOicpID8gTUFOVUFMW2tleS5zbGljZSgyKV0gOiBNRVRSSUNTW2tleV07
CiAgZy50ZXh0QWxpZ24gPSAnbGVmdCc7IGcuZmlsbFRleHQobSA/IG1bMV0gOiAnJywgNCwgMTEp
OwogIGNvbnN0IHhrMCA9IHhLZXlPZihzZXJpZXNbMF0ucik7IGNvbnN0IHhrID0geGswID09PSAn
IycgPyAn157Xodek16gg16bXoteTJyA6IHhrMC5zdGFydHNXaXRoKCdtOicpID8gKE1BTlVBTFt4
azAuc2xpY2UoMildIHx8IFt4azAuc2xpY2UoMildKVswXSA6IChDRkdfTEFCRUxbeGswXSB8fCB4
azApOwogIGcudGV4dEFsaWduID0gJ3JpZ2h0JzsgZy5maWxsVGV4dCgn16bXmdeoIFg6ICcgKyB4
aywgdyAtIFIwLCAxMSk7CiAgc2VyaWVzLmZvckVhY2goKHMsIGkpID0+IHsKICAgIGNvbnN0IHB0
cyA9IHMucHRzLnNsaWNlKCkuc29ydCgoYSwgYikgPT4gWChhWzBdKSAtIFgoYlswXSkpOwogICAg
Zy5zdHJva2VTdHlsZSA9IGcuZmlsbFN0eWxlID0gU0VSSUVTW2kgJSBTRVJJRVMubGVuZ3RoXTsg
Zy5saW5lV2lkdGggPSAxLjY7IGcuYmVnaW5QYXRoKCk7CiAgICBwdHMuZm9yRWFjaCgocCwgaikg
PT4gaiA/IGcubGluZVRvKFgocFswXSksIFkocFsxXSkpIDogZy5tb3ZlVG8oWChwWzBdKSwgWShw
WzFdKSkpOyBnLnN0cm9rZSgpOwogICAgZm9yIChjb25zdCBwIG9mIHB0cykgeyBnLmJlZ2luUGF0
aCgpOyBnLmFyYyhYKHBbMF0pLCBZKHBbMV0pLCAyLjYsIDAsIDcpOyBnLmZpbGwoKTsgfQogIH0p
OwogICQoJ2NtcExlZ2VuZCcpLmlubmVySFRNTCA9IHNlcmllcy5tYXAoKHMsIGkpID0+IHsgY29u
c3QgdCA9IFMuYnlJZFtzLnIudGVzdElkXTsgcmV0dXJuICc8c3Bhbj48aSBzdHlsZT0iYmFja2dy
b3VuZDonICsgU0VSSUVTW2kgJSBTRVJJRVMubGVuZ3RoXSArICciPjwvaT48YmRpPicgKyBlc2Mo
KHQgPyB0LmlkIDogcy5yLnRlc3RJZCB8fCAnJykgKyAnIMK3ICcgKyBmbXRUaW1lKHMuci50aW1l
KSArIChzLnIuYm9hcmQgPyAnIMK3ICcgKyBzLnIuYm9hcmQgOiAnJykpICsgJzwvYmRpPjwvc3Bh
bj4nOyB9KS5qb2luKCcnKTsKfQoKLyogPT09PT0gcG9sbGluZyA9PT09PSAqLwpsZXQgbGFzdFJ1
bktleSA9ICcnOwphc3luYyBmdW5jdGlvbiBwb2xsKCkgewogIGxldCBzdDsKICB0cnkgeyBzdCA9
IGF3YWl0IGFwaS5zdGF0ZSgpOyB9IGNhdGNoIChlKSB7ICQoJ3N0VHgnKS5pbm5lckhUTUwgPSAn
PHNwYW4gY2xhc3M9ImRvdCI+PC9zcGFuPjxzcGFuPteQ15nXnyDXl9eZ15HXldeoINec16rXldeb
16DXlCAoMTI3LjAuMC4xKTwvc3Bhbj4nOyByZXR1cm47IH0KICBTLnN0YXRlID0gc3QgfHwge307
CiAgaWYgKFMuc3RhdGUuZG9uZSAmJiB0eXBlb2YgUy5zdGF0ZS5kb25lID09PSAnb2JqZWN0Jykg
T2JqZWN0LmFzc2lnbihTLmRvbmUsIFMuc3RhdGUuZG9uZSk7CiAgaWYgKFMuc3RhdGUudW5pdHMg
JiYgdHlwZW9mIFMuc3RhdGUudW5pdHMgPT09ICdvYmplY3QnKSBTLnVuaXRzID0gUy5zdGF0ZS51
bml0czsKICBjb25zdCByeCA9IGJvYXJkQnkoJ3J4Jyk7IFMubGFzdExvc3MgPSBsb3NzUGN0KHJ4
ICYmIHJ4LnN0YSk7CiAgcHVzaEhpc3QoKTsgcmVuZGVyVG9wKCk7CiAgY29uc3QgYXIgPSBhY3Rp
dmVSdW4oKTsKICBjb25zdCBnayA9IGd1aWRlS2V5KGFyKTsKICBjb25zdCBrZXkgPSBhciA/IEpT
T04uc3RyaW5naWZ5KFtwaWNrKGFyLCAnaWQnLCAncnVuSWQnKSwgcGljayhhciwgJ3Rlc3RJZCcs
ICd0ZXN0JyksIHBpY2soYXIsICdzdGVwJyksIGFyLmd1aWRlID8gJycgOiBwaWNrKGFyLCAncGhh
c2UnLCAnc3RhdHVzJyksIGFyLm1zZyB8fCAnJywgZ2tdKSA6ICcnOwogIGNvbnN0IGJsb2NrS2V5
ID0gUy5zZWwgJiYgUy5ieUlkW1Muc2VsXSAmJiAhYXIgPyBydW5CbG9jayhTLmJ5SWRbUy5zZWxd
KSA6ICcnOwogIGlmIChrZXkgIT09IGxhc3RSdW5LZXkgfHwgYmxvY2tLZXkgIT09IGxhc3RCbG9j
ayB8fCAoYXIgJiYgYXIuZ3VpZGUgJiYgYXIuZ3VpZGUubWV0ICYmICFHLm1ldFNob3duKSkgewog
ICAgY29uc3QgZW5kZWQgPSBsYXN0UnVuS2V5ICYmICFhcjsKICAgIC8vIGF1dG8gd2FpdCBqdXN0
IGhhcHBlbmVkIChjYXJkIG1vdmVkIG9uIGZyb20ga2luZCBhdXRvKTogc2hvdyBhIHNob3J0IOKc
kyBmaXJzdAogICAgaWYgKEcucHJldiAmJiBHLnByZXYua2luZCA9PT0gJ2F1dG8nICYmIEcucHJl
di5ydW5JZCA9PT0gcGljayhhciB8fCB7fSwgJ2lkJywgJ3J1bklkJykgJiYgZ2sgJiYgZ2sgIT09
IEcua2V5ICYmICFHLnByZXYubWV0KSB7CiAgICAgIEcub2tVbnRpbCA9IERhdGUubm93KCkgKyA5
MDA7IEcub2tUZXh0ID0gV0FJVF9ET05FW0cucHJldi53YWl0XSB8fCAn15HXldem16InOyBHLm9r
UHJldlRleHQgPSBHLnByZXYudGV4dDsKICAgICAgc2V0VGltZW91dCgoKSA9PiB7IGlmIChTLnNj
cmVlbiA9PT0gJ3Rlc3RzJykgcmVuZGVyRGV0YWlsKCk7IH0sIDk1MCk7CiAgICB9CiAgICBHLmtl
eSA9IGdrOyBHLnByZXYgPSBhciAmJiBhci5ndWlkZSA/IHsgLi4uYXIuZ3VpZGUsIHJ1bklkOiBw
aWNrKGFyLCAnaWQnLCAncnVuSWQnKSB9IDogbnVsbDsgRy5tZXRTaG93biA9ICEhKGFyICYmIGFy
Lmd1aWRlICYmIGFyLmd1aWRlLm1ldCk7CiAgICBjb25zdCBzdGVwc0NoYW5nZWQgPSBhciAmJiBh
ci5ndWlkZSAmJiAoYXIuZ3VpZGUua2luZCA9PT0gJ2lucHV0JyB8fCBhci5ndWlkZS5raW5kID09
PSAnbmV4dCcgfHwgYXIuZ3VpZGUua2luZCA9PT0gJ2F1dG8nKTsKICAgIGxhc3RSdW5LZXkgPSBr
ZXk7IGxhc3RCbG9jayA9IGJsb2NrS2V5OwogICAgaWYgKGVuZGVkIHx8IHN0ZXBzQ2hhbmdlZCkg
YXdhaXQgbG9hZFJlc3VsdHMoKTsKICAgIGlmIChlbmRlZCAmJiBTLmFmdGVyU2tpcCkgeyBjb25z
dCBzayA9IFMuYWZ0ZXJTa2lwOyBTLmFmdGVyU2tpcCA9IG51bGw7IFMuc2VsID0gbmV4dFRlc3RJ
ZChzayk7IHRvYXN0KCfXlNeR15PXmden15Qg16HXldee16DXlCAi15PXldec15IiLiDXoteR16jX
qiDXnNeR15PXmden15Qg15TXkdeQ15QuJyk7IH0KICAgIGVsc2UgaWYgKGVuZGVkICYmIFMuc2Vs
KSB7IGNvbnN0IHIgPSBydW5zRm9yKFMuc2VsKVswXTsgaWYgKHIpIHsgY29uc3QgdHQgPSBTLmJ5
SWRbUy5zZWxdOyB0b2FzdChyLnN0YXR1cyA9PT0gJ2RvbmUnID8gJ9eU15HXk9eZ16fXlCDXlNeh
16rXmdeZ157XlDogJyArICh0dCA/IHR0LnRpdGxlIDogJycpIDogci5zdGF0dXMgPT09ICdmYWls
ZWQnID8gJ9eU15HXk9eZ16fXlCDXoNeb16nXnNeUINeR15vXnCDXlNem16LXk9eZ150nIDogJ9eU
15HXk9eZ16fXlCDXoNei16bXqNeUJywgci5zdGF0dXMgPT09ICdmYWlsZWQnKTsgfSB9CiAgICBp
ZiAoUy5zY3JlZW4gPT09ICd0ZXN0cycpIHsgcmVuZGVyVHJlZSgpOyBjb25zdCBhZSA9IGRvY3Vt
ZW50LmFjdGl2ZUVsZW1lbnQ7IGlmICghKGFlICYmIGFlLmNsb3Nlc3QgJiYgKGFlLmNsb3Nlc3Qo
J3RhYmxlLnN0JykgfHwgYWUuY2xvc2VzdCgnI3J1bk5vdGVzJykpKSkgcmVuZGVyRGV0YWlsKCk7
IH0KICB9IGVsc2UgaWYgKFMuc2NyZWVuID09PSAndGVzdHMnKSB1cGRhdGVDb3VudGRvd24oYXIp
OwogIGlmIChTLnNjcmVlbiA9PT0gJ2JvYXJkcycpIHJlbmRlckJvYXJkcygpOwogIGlmIChTLnNj
cmVlbiA9PT0gJ2xpdmUnKSByZW5kZXJMaXZlQ2ZnKCk7CiAgaWYgKFMuc2NyZWVuID09PSAnc2V0
dGluZ3MnICYmIHN0LmRlbW8pIHsgY29uc3Qgc20gPSBzaW1TdGF0ZSgpOyBjb25zdCBrID0gc20u
dXNiICsgJywnICsgc20uc3VwcGx5OyBpZiAoayAhPT0gcG9sbC5zZXRLZXkpIHsgcG9sbC5zZXRL
ZXkgPSBrOyByZW5kZXJTZXR0aW5ncygpOyB9IH0KfQpsZXQgbGFzdEJsb2NrID0gJyc7CmFzeW5j
IGZ1bmN0aW9uIGluaXQoKSB7CiAgZG9jdW1lbnQucXVlcnlTZWxlY3RvckFsbCgnI3NpZGUgYScp
LmZvckVhY2goKGEpID0+IGEuaW5zZXJ0QWRqYWNlbnRIVE1MKCdhZnRlcmJlZ2luJywgaWNvbihh
LmRhdGFzZXQucykpKTsKICAkKCdidG5MaXN0ZW4nKS5pbm5lckhUTUwgPSBpY29uKCd2b2wnKSAr
ICfXqdee16Ig15HXqNee16fXldec15nXnSc7ICQoJ2J0blJlYycpLmlubmVySFRNTCA9IGljb24o
J3JlYycpICsgJ9eU16fXnNeYIFdBVic7ICQoJ2NzdkJ0bicpLmluc2VydEFkamFjZW50SFRNTCgn
YWZ0ZXJiZWdpbicsIGljb24oJ2Rvd24nKSk7CiAgY29uc3QgY2F0ID0gYXdhaXQgc2FmZShhcGku
Y2F0YWxvZygpLCAn16fXmNec15XXkicpOwogIGlmIChjYXQpIHsgUy5jYXQgPSB7IHN0YWdlczog
Y2F0LnN0YWdlcyB8fCBbXSwgdGVzdHM6IGNhdC50ZXN0cyB8fCBbXSB9OyBmb3IgKGNvbnN0IHQg
b2YgUy5jYXQudGVzdHMpIFMuYnlJZFt0LmlkXSA9IHQ7IH0KICBhd2FpdCBsb2FkUmVzdWx0cygp
OwogIFMuc2VsID0gUy5jYXQudGVzdHMubGVuZ3RoID8gKFMuY2F0LnRlc3RzLmZpbmQoKHQpID0+
ICFTLmRvbmVbdC5pZF0pIHx8IFMuY2F0LnRlc3RzWzBdKS5pZCA6IG51bGw7CiAgcmVuZGVyVHJl
ZSgpOyByZW5kZXJEZXRhaWwoKTsKICBhd2FpdCBwb2xsKCk7IHJlbmRlckRldGFpbCgpOyAvLyBz
dGF0ZSBhcnJpdmVkOiBkcm9wIHRoZSAibm8gY29ubmVjdGlvbiIgYmxvY2sKICBjb25zdCBhciA9
IGFjdGl2ZVJ1bigpOyBpZiAoYXIpIHsgUy5zZWwgPSBwaWNrKGFyLCAndGVzdElkJywgJ3Rlc3Qn
KTsgcmVuZGVyVHJlZSgpOyByZW5kZXJEZXRhaWwoKTsgfQogIGNvbnN0IGggPSBsb2NhdGlvbi5o
YXNoLnNsaWNlKDEpOwogIGlmIChTQ1JFRU5TLmluY2x1ZGVzKGgpKSBzaG93KGgpOwogIGVsc2Ug
aWYgKFMuc3RhdGUgJiYgIWJvYXJkQnkoJ3J4JykpIHNob3coJ2JvYXJkcycpOyAvLyBVNTogZmly
c3QgcnVuIHdpdGggbm8gYm9hcmRzCiAgd2luZG93LmFkZEV2ZW50TGlzdGVuZXIoJ2hhc2hjaGFu
Z2UnLCAoKSA9PiB7IGNvbnN0IHggPSBsb2NhdGlvbi5oYXNoLnNsaWNlKDEpOyBpZiAoeCAhPT0g
Uy5zY3JlZW4gJiYgU0NSRUVOUy5pbmNsdWRlcyh4KSkgc2hvdyh4KTsgfSk7CiAgc2V0SW50ZXJ2
YWwocG9sbCwgMTAwMCk7CiAgc2V0SW50ZXJ2YWwoKCkgPT4geyBpZiAoUy5zY3JlZW4gPT09ICds
aXZlJyB8fCBMLmxpc3RlbikgcHVsbFBjbSgpOyB9LCAyMDApOwogIHNldEludGVydmFsKGRyYXdM
aXZlLCAyNTApOwogIHdpbmRvdy5hZGRFdmVudExpc3RlbmVyKCdyZXNpemUnLCAoKSA9PiB7IGRy
YXdMaXZlKCk7IGlmIChTLnNjcmVlbiA9PT0gJ3Jlc3VsdHMnKSBkcmF3Q29tcGFyZSgpOyB9KTsK
fQppbml0KCk7Cjwvc2NyaXB0Pgo8L2JvZHk+CjwvaHRtbD4K
'@
$CatalogB64 = @'
ew0KICAidmVyc2lvbiI6IDIsDQogICJub3RlcyI6ICJDYXRhbG9nIDAuMiAoZ3VpZGVkIG1vZGUs
IHNwZWMgMjAyNi0xMi0wNykuIG1vZGU6IHBvd2VyID0gbWljIG9uIGJlbmNoIHN1cHBseS9MaVBv
LCBjb25maWd1cmVkIG92ZXIgdGhlIFVTQiBkYXRhIGxpbmUgKGN1dCBjYWJsZSkgb3IgYnkgcGx1
Zy9jb25maWcvdW5wbHVnIHBlciBzdGVwIChyZWd1bGFyIGNhYmxlLCBlbmdpbmUgaW5zZXJ0cyB0
aG9zZSBjYXJkcyk7IHVzYiA9IG1pYyBzdGF5cyBvbiBVU0IgYW5kIGlzIGNvbmZpZ3VyZWQgZGly
ZWN0bHksIGF1ZGlvIGNvbWVzIG92ZXIgcGFyYW1zLmxpbmsgKHVzYiA9IGRpcmVjdCwgYW55dGhp
bmcgZWxzZSA9IHRocm91Z2ggdGhlIGRvbmdsZSk7IHJhZGlvID0gbWljIGF3YXkgZnJvbSBCQiwg
Y29uZmlndXJlZCBvbmx5IHRocm91Z2ggdGhlIGRvbmdsZSByZWxheS4gRW5naW5lIG5vdGVzOiAo
MSkgc2xlZXAgaXMgb25lLXNob3QgaW4gZncgKGNmZy5zbGVlcCByZXNldHMgdG8gbm9uZSBhbmQg
dGhlIGJvYXJkIGlzIGFzbGVlcCksIHNvIGNvbmZpZyBjb25maXJtIG11c3QgaWdub3JlIHRoZSBz
bGVlcCBrZXkgZm9yIHAwNS4gKDIpIHIwOC9hMDUgcG93ZXItY3ljbGUgdGhlIG1pYyBhbmQgcmVs
eSBvbiB0aGUgcGVyLXN0ZXAgc2F2ZSBpbiBwb3dlciBtb2RlLiAoMykgeDAwIG11c3QgYmUgc3Rh
cnRhYmxlIHdpdGggdGhlIG1pYyBvZmYgVVNCIChwcmVmbGlnaHQgc2hvdWxkIG9ubHkgcmVxdWly
ZSB0aGUgZG9uZ2xlIGZvciB4MDApLiAoNCkgYTA5IHVucGx1Z3MgdGhlIGRvbmdsZSBtaWQtcnVu
OyB0aGUgZW5naW5lIG11c3QgcmUtZmluZCBpdCBieSBNQUMuICg1KSByMDggYW5kIHAwMyBjdXQg
cG93ZXIgZHVyaW5nIGEgc3RlcDogdGhlIG1pYyB2YW5pc2hpbmcgZnJvbSBVU0IgbWlkLXN0ZXAg
aXMgZXhwZWN0ZWQsIG5vdCBhbiBlcnJvci4gbWFudWFsX3N3ZWVwIHtmaWVsZCwgdmFsdWVzfSA9
IHN0ZXBzIHdoZXJlIG9ubHkgYSBoYW5kLXNldCBjb25kaXRpb24gY2hhbmdlcy4gTWV0cmljIGxh
dGVuY3lfbXMgPSBjbGljayBwbGF5LT5hcnJpdmFsIGRlbGF5LiIsDQogICJzdGFnZXMiOiBbDQog
ICAgew0KICAgICAgImlkIjogMCwNCiAgICAgICJuYW1lIjogIlx1MDVkNFx1MDVkYlx1MDVlMFx1
MDVkNCINCiAgICB9LA0KICAgIHsNCiAgICAgICJpZCI6IDEsDQogICAgICAibmFtZSI6ICJcdTA1
ZDdcdTA1ZTlcdTA1ZGVcdTA1ZGMgXHUwNWQxXHUwNWUxXHUwNWQ5XHUwNWUxXHUwNWQ5Ig0KICAg
IH0sDQogICAgew0KICAgICAgImlkIjogMiwNCiAgICAgICJuYW1lIjogIlx1MDVkZVx1MDVkOVx1
MDVlN1x1MDVlOFx1MDVkNVx1MDVlNFx1MDVkNVx1MDVkZiBcdTA1ZDVcdTA1ZDBcdTA1ZTdcdTA1
ZDVcdTA1ZTFcdTA1ZDhcdTA1ZDlcdTA1ZTdcdTA1ZDQiDQogICAgfSwNCiAgICB7DQogICAgICAi
aWQiOiAzLA0KICAgICAgIm5hbWUiOiAiXHUwNWU3XHUwNWQ1XHUwNWQzXHUwNWU3IFx1MDVkNVx1
MDVlN1x1MDVlNlx1MDVkMSINCiAgICB9LA0KICAgIHsNCiAgICAgICJpZCI6IDQsDQogICAgICAi
bmFtZSI6ICJcdTA1ZThcdTA1ZDNcdTA1ZDlcdTA1ZDUgXHUwNWQ1XHUwNWU0XHUwNWU4XHUwNWQ1
XHUwNWQ4XHUwNWQ1XHUwNWU3XHUwNWQ1XHUwNWRjIg0KICAgIH0sDQogICAgew0KICAgICAgImlk
IjogNSwNCiAgICAgICJuYW1lIjogIlx1MDVkOFx1MDVkNVx1MDVkNVx1MDVkNyBcdTA1ZDVcdTA1
ZDBcdTA1ZTBcdTA1ZDhcdTA1ZTBcdTA1ZDQiDQogICAgfSwNCiAgICB7DQogICAgICAiaWQiOiA2
LA0KICAgICAgIm5hbWUiOiAiXHUwNWUxXHUwNWQ1XHUwNWRjXHUwNWRjXHUwNWQ0IFx1MDVkNVx1
MDVkOVx1MDVlNlx1MDVkOVx1MDVkMVx1MDVkNVx1MDVlYSINCiAgICB9DQogIF0sDQogICJ0ZXN0
cyI6IFsNCiAgICB7DQogICAgICAiaWQiOiAieDAwLWNhYmxlLWNoZWNrIiwNCiAgICAgICJzdGFn
ZSI6IDAsDQogICAgICAidGl0bGUiOiAiXHUwNWQxXHUwNWQzXHUwNWQ5XHUwNWU3XHUwNWVhIFx1
MDVkNFx1MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZDRcdTA1ZDdcdTA1ZWFcdTA1ZDVcdTA1ZGEiLA0K
ICAgICAgIndoeSI6ICJcdTA1ZGVcdTA1ZDVcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0
XHUwNWRiXHUwNWQxXHUwNWRjIFx1MDVkNFx1MDVkN1x1MDVlYVx1MDVkNVx1MDVkYSBcdTA1ZGVc
dTA1ZTJcdTA1ZDFcdTA1ZDlcdTA1ZTggXHUwNWUwXHUwNWVhXHUwNWQ1XHUwNWUwXHUwNWQ5XHUw
NWRkIFx1MDVkNVx1MDVkY1x1MDVkMCBcdTA1ZGVcdTA1ZTJcdTA1ZDFcdTA1ZDlcdTA1ZTggNSBW
LiBcdTA1ZThcdTA1ZTcgXHUwNWQwXHUwNWRkIFx1MDVlOVx1MDVlMFx1MDVkOSBcdTA1ZDRcdTA1
ZDNcdTA1ZDFcdTA1ZThcdTA1ZDlcdTA1ZGQgXHUwNWUwXHUwNWRiXHUwNWQ1XHUwNWUwXHUwNWQ5
XHUwNWRkIFx1MDVkMFx1MDVlNFx1MDVlOVx1MDVlOCBcdTA1ZGNcdTA1ZTJcdTA1ZDFcdTA1ZDVc
dTA1ZDMgXHUwNWQxXHUwNWRlXHUwNWU2XHUwNWQxIFwiXHUwNWRiXHUwNWQxXHUwNWRjIFx1MDVk
N1x1MDVlYVx1MDVkNVx1MDVkYVwiLiIsDQogICAgICAibW9kZSI6ICJwb3dlciIsDQogICAgICAi
cmVjb3JkIjogZmFsc2UsDQogICAgICAic2V0dGxlX3MiOiAyLA0KICAgICAgImdlYXIiOiBbDQog
ICAgICAgICJcdTA1ZTFcdTA1ZTRcdTA1ZTciLA0KICAgICAgICAiXHUwNWRiXHUwNWQxXHUwNWRj
IFVTQiBcdTA1ZDdcdTA1ZWFcdTA1ZDVcdTA1ZGEiDQogICAgICBdLA0KICAgICAgInNldHVwIjog
Ww0KICAgICAgICAiXHUwNWRjXHUwNWU0XHUwNWUwXHUwNWQ5IFx1MDVkNFx1MDVkNFx1MDVlOFx1
MDVlNlx1MDVkNDogXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVkZVx1MDVkNlx1MDVkOVx1
MDVkZiBcdTA1ZDBcdTA1ZWEge21pY30gKDMuOTAgViwgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQw
XHUwNWQ0IFx1MDVkM1x1MDVkNVx1MDVkY1x1MDVlN1x1MDVlYSkgXHUwNWQ1XHUwNWQ0XHUwNWRi
XHUwNWQxXHUwNWRjIFx1MDVkNFx1MDVkN1x1MDVlYVx1MDVkNVx1MDVkYSBcdTA1ZGVcdTA1ZDdc
dTA1ZDVcdTA1ZDFcdTA1ZTggXHUwNWRjLUJCLiINCiAgICAgIF0sDQogICAgICAicGFyYW1zIjog
ew0KICAgICAgICAic3RyZWFtIjogMA0KICAgICAgfSwNCiAgICAgICJzd2VlcCI6IG51bGwsDQog
ICAgICAic3RlcF9zIjogMywNCiAgICAgICJzaWduYWwiOiAibm9uZSIsDQogICAgICAibWV0cmlj
cyI6IFsNCiAgICAgICAgInRlbXBfYyINCiAgICAgIF0sDQogICAgICAibWFudWFsIjogWw0KICAg
ICAgICAibm90ZXMiDQogICAgICBdLA0KICAgICAgInByZXAiOiBbDQogICAgICAgIHsNCiAgICAg
ICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDFcdTA1ZTggXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVk
Ylx1MDVkMVx1MDVkYyBcdTA1ZDRcdTA1ZDdcdTA1ZWFcdTA1ZDVcdTA1ZGEgXHUwNWQxXHUwNWQ5
XHUwNWRmIHttaWN9IFx1MDVkYy1CQiwgXHUwNWQ1XHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IFx1
MDVlMlx1MDVkYyBCQVQrL0JBVFx1MjIxMiAoMy45MCBWLCBcdTA1ZDRcdTA1ZDJcdTA1ZDFcdTA1
ZGNcdTA1ZDQgMC41MCBBKS4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0s
DQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZDNcdTA1ZGNcdTA1ZTcg
XHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFc
dTA1ZTRcdTA1ZTcuIFx1MDVkNFx1MDVkZVx1MDVkN1x1MDVlOVx1MDVkMSBcdTA1ZGVcdTA1ZDdc
dTA1ZGJcdTA1ZDQgXHUwNWRjXHUwNWU4XHUwNWQwXHUwNWQ1XHUwNWVhIFx1MDVkMFx1MDVlYSB7
bWljfSBcdTA1ZDEtVVNCIChcdTA1ZDRcdTA1ZTBcdTA1ZWFcdTA1ZDVcdTA1ZTBcdTA1ZDlcdTA1
ZGQgXHUwNWUyXHUwNWQ1XHUwNWQxXHUwNWU4XHUwNWQ5XHUwNWRkKS4iLA0KICAgICAgICAgICJ3
YWl0IjogIm1pY191c2Jfb24iDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4
dCI6ICJcdTA1ZGJcdTA1ZDFcdTA1ZDQgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1
MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcuIHttaWN9IFx1MDVlNlx1MDVlOFx1
MDVkOVx1MDVkYSBcdTA1ZGNcdTA1ZDRcdTA1ZDlcdTA1ZTJcdTA1ZGNcdTA1ZGQgXHUwNWVhXHUw
NWQ1XHUwNWRhIDEwIFx1MDVlOVx1MDVlMFx1MDVkOVx1MDVkNVx1MDVlYSAoXHUwNWQwXHUwNWQ5
XHUwNWRmIDUgViBcdTA1ZDFcdTA1ZGJcdTA1ZDFcdTA1ZGMpLiBcdTA1ZDBcdTA1ZGQgXHUwNWRj
XHUwNWQwIFx1MDVlMFx1MDVlMlx1MDVkY1x1MDVkZCwgXHUwNWUyXHUwNWQxXHUwNWQ1XHUwNWU4
IFx1MDVkMVx1MDVkNFx1MDVkMlx1MDVkM1x1MDVlOFx1MDVkNVx1MDVlYSBcdTA1ZGNcIlx1MDVk
Ylx1MDVkMVx1MDVkYyBcdTA1ZThcdTA1ZDJcdTA1ZDlcdTA1ZGNcIi4iLA0KICAgICAgICAgICJ3
YWl0IjogIm1pY19nb25lIg0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQi
OiAiXHUwNWQ0XHUwNWQzXHUwNWRjXHUwNWU3IFx1MDVlOVx1MDVkNVx1MDVkMSBcdTA1ZDBcdTA1
ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVl
Ny4iLA0KICAgICAgICAgICJ3YWl0IjogIm1pY191c2Jfb24iDQogICAgICAgIH0NCiAgICAgIF0s
DQogICAgICAiZWFjaCI6IFsNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1
MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZTJcdTA1ZDFcdTA1ZTg6IFx1MDVkNFx1MDVlMFx1MDVlYVx1
MDVkNVx1MDVlMFx1MDVkOVx1MDVkZCBcdTA1ZTJcdTA1ZDVcdTA1ZDFcdTA1ZThcdTA1ZDlcdTA1
ZGQgXHUwNWQ1XHUwNWQwXHUwNWQ5XHUwNWRmIDUgVi4gXHUwNWRjXHUwNWQ3XHUwNWU1IFwiXHUw
NWQ0XHUwNWQxXHUwNWQwXCIuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9
DQogICAgICBdLA0KICAgICAgImZpbmlzaCI6IFtdDQogICAgfSwNCiAgICB7DQogICAgICAiaWQi
OiAieDAxLXVzYi1iaWFzIiwNCiAgICAgICJzdGFnZSI6IDAsDQogICAgICAidGl0bGUiOiAiXHUw
NWQ2XHUwNWU4XHUwNWRkIFx1MDVlOVx1MDVkNFx1MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZDRcdTA1
ZDdcdTA1ZWFcdTA1ZDVcdTA1ZGEgXHUwNWUyXHUwNWU2XHUwNWRlXHUwNWQ1IFx1MDVkZVx1MDVk
NVx1MDVlMVx1MDVkOVx1MDVlMyIsDQogICAgICAid2h5IjogIlx1MDVlN1x1MDVkNVx1MDVkNVx1
MDVkOSBcdTA1ZDRcdTA1ZTBcdTA1ZWFcdTA1ZDVcdTA1ZTBcdTA1ZDlcdTA1ZGQgXHUwNWU5XHUw
NWRjIFVTQiBcdTA1ZDlcdTA1ZGJcdTA1ZDVcdTA1ZGNcdTA1ZDlcdTA1ZGQgXHUwNWRjXHUwNWQ0
XHUwNWQ2XHUwNWQ5XHUwNWRmIFx1MDVlN1x1MDVlNlx1MDVlYSBcdTA1ZDZcdTA1ZThcdTA1ZGQg
XHUwNWRjXHUwNWRjXHUwNWQ1XHUwNWQ3LiBcdTA1ZGVcdTA1ZDVcdTA1ZDNcdTA1ZDNcdTA1ZDlc
dTA1ZGQgXHUwNWUyXHUwNWRkIFx1MDVkNFx1MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZDVcdTA1ZDFc
dTA1ZGNcdTA1ZTJcdTA1ZDNcdTA1ZDlcdTA1ZDUgXHUwNWRiXHUwNWQzXHUwNWQ5IFx1MDVkY1x1
MDVkM1x1MDVlMlx1MDVlYSBcdTA1ZGJcdTA1ZGVcdTA1ZDQgXHUwNWRjXHUwNWQ0XHUwNWU0XHUw
NWQ3XHUwNWQ5XHUwNWVhIFx1MDVkZVx1MDVkYlx1MDVkYyBcdTA1ZGVcdTA1ZDNcdTA1ZDlcdTA1
ZDNcdTA1ZWEgXHUwNWQ2XHUwNWU4XHUwNWRkIFx1MDVkMVx1MDVkMVx1MDVkM1x1MDVkOVx1MDVl
N1x1MDVkNVx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcuIiwNCiAgICAgICJtb2RlIjog
InBvd2VyIiwNCiAgICAgICJyZWNvcmQiOiBmYWxzZSwNCiAgICAgICJzZXR0bGVfcyI6IDE1LA0K
ICAgICAgImdlYXIiOiBbDQogICAgICAgICJcdTA1ZTFcdTA1ZTRcdTA1ZTciLA0KICAgICAgICAi
XHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgKFx1MDVk
Nlx1MDVlOFx1MDVkZCkiLA0KICAgICAgICAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5
XHUwNWRlXHUwNWQ4XHUwNWU4IEIgKFx1MDVkZVx1MDVlYVx1MDVkNykiDQogICAgICBdLA0KICAg
ICAgInNldHVwIjogWw0KICAgICAgICAiXHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVkNVx1MDVlOVx1
MDVlMFx1MDVkOSBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1
ZThcdTA1ZDlcdTA1ZGQgXHUwNWRiXHUwNWRlXHUwNWQ1IFx1MDVkMVx1MDVkYlx1MDVkYyBcdTA1
ZDFcdTA1ZDNcdTA1ZDlcdTA1ZTdcdTA1ZDVcdTA1ZWEgXHUwNWQ0XHUwNWQ3XHUwNWU5XHUwNWRl
XHUwNWRjLiBcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWQ3XHUwNWVhXHUwNWQ1XHUwNWRhIFx1MDVk
ZVx1MDVkN1x1MDVkNVx1MDVkMVx1MDVlOC4iDQogICAgICBdLA0KICAgICAgInBhcmFtcyI6IHsN
CiAgICAgICAgImxpbmsiOiAidXNiIiwNCiAgICAgICAgInJhZGlvIjogMCwNCiAgICAgICAgInN0
cmVhbSI6IDAsDQogICAgICAgICJjcHUiOiAyNDAsDQogICAgICAgICJsZWQiOiAwLA0KICAgICAg
ICAic3JjIjogInNpbGVuY2UiDQogICAgICB9LA0KICAgICAgInN3ZWVwIjogbnVsbCwNCiAgICAg
ICJzdGVwX3MiOiAxMCwNCiAgICAgICJzaWduYWwiOiAibm9uZSIsDQogICAgICAibWV0cmljcyI6
IFsNCiAgICAgICAgInRlbXBfYyINCiAgICAgIF0sDQogICAgICAibWFudWFsIjogWw0KICAgICAg
ICAibUFfYXZnIiwNCiAgICAgICAgIlYiLA0KICAgICAgICAibm90ZXMiDQogICAgICBdLA0KICAg
ICAgInByZXAiOiBbDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGJcdTA1ZDFc
dTA1ZDQgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRc
dTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBPRkYpLiIsDQogICAgICAgICAgIndhaXQiOiAibmV4
dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkYlx1MDVk
NVx1MDVkNVx1MDVkZiBcdTA1ZDFcdTA1ZTFcdTA1ZTRcdTA1ZTcgMy45MCBWIFx1MDVkNVx1MDVk
NFx1MDVkMlx1MDVkMVx1MDVkY1x1MDVlYSBcdTA1ZDZcdTA1ZThcdTA1ZGQgMC41MCBBLiIsDQog
ICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAg
ICJ0ZXh0IjogIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVl
OCBBOiBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVkY1x1
MDVlOVx1MDVlN1x1MDVlMiBtQSwgXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVlOVx1MDVkN1x1MDVk
NVx1MDVlOCBcdTA1ZGNcdTA1ZTlcdTA1ZTdcdTA1ZTIgQ09NLiBcdTA1ZDdcdTA1ZDVcdTA1ZDJc
dTA1ZDQgXHUwNWUyXHUwNWRjIG1BIERDLiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAg
ICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkNVx1MDVk
OCBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWU5XHUwNWRjIFx1MDVkNFx1MDVlMVx1MDVl
NFx1MDVlNyAoKykgXHUwNWQwXHUwNWRjIFx1MDVlOVx1MDVlN1x1MDVlMiBtQSBcdTA1ZTlcdTA1
ZGMgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEuIiwN
CiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAg
ICAgInRleHQiOiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkZS1DT00gXHUwNWU5XHUwNWRjIFx1
MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIFx1MDVkMFx1
MDVkYyBcdTA1ZTRcdTA1ZDMgQkFUKyBcdTA1ZDFcdTA1ZDJcdTA1ZDEge21pY30uIiwNCiAgICAg
ICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRl
eHQiOiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVlOVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZTlc
dTA1ZGMgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChcdTIyMTIpIFx1MDVkMFx1MDVkYyBcdTA1
ZTRcdTA1ZDMgQkFUXHUyMjEyIFx1MDVkMVx1MDVkMlx1MDVkMSB7bWljfS4iLA0KICAgICAgICAg
ICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6
ICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQjogXHUw
NWQ3XHUwNWQ1XHUwNWQyXHUwNWQ0IFx1MDVlMlx1MDVkYyBWIERDLiBcdTA1ZDdcdTA1ZDVcdTA1
ZDggXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVlMlx1MDVkYyBCQVQrLCBcdTA1ZDdcdTA1
ZDVcdTA1ZDggXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVlMlx1MDVkYyBCQVRcdTIyMTIg
XHUwNWU5XHUwNWRjIHttaWN9LiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAg
fSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVkM1x1MDVkMCBcdTA1
ZTlcdTA1ZDRcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWQ0XHUwNWQ3XHUwNWVhXHUwNWQ1XHUwNWRh
IFx1MDVkZVx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZDBcdTA1ZWEge21pY30gXHUwNWRjLUJCLiIs
DQogICAgICAgICAgIndhaXQiOiAibmV4dCIsDQogICAgICAgICAgImNhYmxlIjogImN1dCINCiAg
ICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVkM1x1MDVk
Y1x1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVk
NFx1MDVlMVx1MDVlNFx1MDVlNyAoT1VUUFVUIE9OKS4gXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4
XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIgXHUwNWU2XHUwNWU4XHUwNWQ5XHUwNWRhIFx1MDVk
Y1x1MDVkNFx1MDVlOFx1MDVkMFx1MDVkNVx1MDVlYSAzLjg1IFx1MDVlMlx1MDVkMyAzLjk1IFYu
IiwNCiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29uIiwNCiAgICAgICAgICAiY2FibGUiOiAi
Y3V0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUw
NWQzXHUwNWRjXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1
ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChPVVRQVVQgT04pLiBcdTA1ZGVcdTA1ZDVcdTA1
ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiBcdTA1ZTZcdTA1ZThcdTA1ZDlcdTA1
ZGEgXHUwNWRjXHUwNWQ0XHUwNWU4XHUwNWQwXHUwNWQ1XHUwNWVhIDMuODUgXHUwNWUyXHUwNWQz
IDMuOTUgVi4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiLA0KICAgICAgICAgICJjYWJsZSI6
ICJyZWd1bGFyIg0KICAgICAgICB9DQogICAgICBdLA0KICAgICAgImVhY2giOiBbDQogICAgICAg
IHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDFcdTA1ZDZcdTA1ZGVcdTA1ZGYgXHUwNWQ0XHUw
NWUxXHUwNWU0XHUwNWQ5XHUwNWU4XHUwNWQ0ICgxMCBcdTA1ZTlcdTA1ZTBcdTA1ZDlcdTA1ZDVc
dTA1ZWEpIFx1MDVkNFx1MDVlMVx1MDVlYVx1MDVkYlx1MDVkYyBcdTA1ZTJcdTA1ZGMgXHUwNWRl
XHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgXHUwNWQ1XHUwNWQ2
XHUwNWRiXHUwNWQ1XHUwNWU4IFx1MDVlMlx1MDVlOFx1MDVkYSBcdTA1ZGVcdTA1ZGVcdTA1ZDVc
dTA1ZTZcdTA1ZTIuIFx1MDVkMVx1MDVlMVx1MDVkNVx1MDVlMyBcdTA1ZDRcdTA1ZTdcdTA1ZGNc
dTA1ZDMgXHUwNWQwXHUwNWQ1XHUwNWVhXHUwNWQ1IChtQSkgXHUwNWQ1XHUwNWQwXHUwNWVhIFx1
MDVkNFx1MDVkZVx1MDVlYVx1MDVkNyBcdTA1ZGVcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1
ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiAoVikuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0K
ICAgICAgICB9DQogICAgICBdLA0KICAgICAgImZpbmlzaCI6IFsNCiAgICAgICAgew0KICAgICAg
ICAgICJ0ZXh0IjogIlx1MDVlMFx1MDVlYVx1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWRi
XHUwNWQxXHUwNWRjIFx1MDVkNFx1MDVkN1x1MDVlYVx1MDVkNVx1MDVkYSBcdTA1ZGUte21pY30u
IiwNCiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29mZiINCiAgICAgICAgfSwNCiAgICAgICAg
ew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVlMVx1MDVlYVx1MDVkYlx1MDVkYyBcdTA1
ZTJcdTA1ZGMgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4
IEEgMTAgXHUwNWU5XHUwNWUwXHUwNWQ5XHUwNWQ1XHUwNWVhLiBcdTA1ZDRcdTA1ZTdcdTA1ZGNc
dTA1ZDMgXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVkZVx1MDVkZVx1MDVkNVx1MDVlNlx1MDVlMiBc
dTA1ZDFcdTA1ZDRcdTA1ZTJcdTA1ZThcdTA1ZDVcdTA1ZWEgXHUwNWU5XHUwNWRjIFx1MDVkNFx1
MDVlNlx1MDVlMlx1MDVkMyBcdTA1ZDFcdTA1ZDhcdTA1ZDFcdTA1ZGNcdTA1ZWEgXHUwNWQ0XHUw
NWVhXHUwNWQ1XHUwNWU2XHUwNWQwXHUwNWQ1XHUwNWVhIChcIlx1MDVkMVx1MDVkY1x1MDVkOSBc
dTA1ZGJcdTA1ZDFcdTA1ZGM6IC4uLiBtQVwiKS4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQi
DQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDFc
dTA1ZTggXHUwNWU5XHUwNWQ1XHUwNWQxIFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZGJcdTA1ZDFc
dTA1ZGMgXHUwNWQ0XHUwNWQ3XHUwNWVhXHUwNWQ1XHUwNWRhIFx1MDVkYy17bWljfS4iLA0KICAg
ICAgICAgICJ3YWl0IjogIm1pY191c2Jfb24iDQogICAgICAgIH0NCiAgICAgIF0NCiAgICB9LA0K
ICAgIHsNCiAgICAgICJpZCI6ICJwMDEtYmFzZWxpbmUtcmFkaW8tb2ZmIiwNCiAgICAgICJzdGFn
ZSI6IDEsDQogICAgICAidGl0bGUiOiAiXHUwNWQ2XHUwNWU4XHUwNWRkIFx1MDVkMVx1MDVlMVx1
MDVkOVx1MDVlMTogXHUwNWU4XHUwNWQzXHUwNWQ5XHUwNWQ1IFx1MDVkYlx1MDVkMVx1MDVkNVx1
MDVkOSwgXHUwNWQxXHUwNWRjXHUwNWQ5IFx1MDVlOVx1MDVkOVx1MDVkM1x1MDVkNVx1MDVlOCIs
DQogICAgICAid2h5IjogIlx1MDVkYlx1MDVkZVx1MDVkNCB7bWljfSBcdTA1ZTZcdTA1ZDVcdTA1
ZThcdTA1ZGEgXHUwNWRiXHUwNWU5XHUwNWQ0XHUwNWU4XHUwNWQzXHUwNWQ5XHUwNWQ1IFx1MDVk
NVx1MDVkNFx1MDVkMFx1MDVkNVx1MDVkM1x1MDVkOVx1MDVkNSBcdTA1ZGJcdTA1ZDFcdTA1ZDVc
dTA1ZDlcdTA1ZDlcdTA1ZGQuIFx1MDVkNlx1MDVkNSBcdTA1ZTBcdTA1ZTdcdTA1ZDVcdTA1ZDNc
dTA1ZWEgXHUwNWQ0XHUwNWQwXHUwNWU0XHUwNWUxIFx1MDVlOVx1MDVkYlx1MDVkYyBcdTA1ZGVc
dTA1ZDNcdTA1ZDlcdTA1ZDNcdTA1ZWEgXHUwNWQ2XHUwNWU4XHUwNWRkIFx1MDVkMFx1MDVkN1x1
MDVlOFx1MDVlYSBcdTA1ZTBcdTA1ZGVcdTA1ZDNcdTA1ZDNcdTA1ZWEgXHUwNWRlXHUwNWQ1XHUw
NWRjXHUwNWQ0LiIsDQogICAgICAibW9kZSI6ICJwb3dlciIsDQogICAgICAicmVjb3JkIjogZmFs
c2UsDQogICAgICAic2V0dGxlX3MiOiAxNSwNCiAgICAgICJnZWFyIjogWw0KICAgICAgICAiXHUw
NWUxXHUwNWU0XHUwNWU3IiwNCiAgICAgICAgIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVk
OVx1MDVkZVx1MDVkOFx1MDVlOCBBIChcdTA1ZDZcdTA1ZThcdTA1ZGQpIiwNCiAgICAgICAgIlx1
MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIChcdTA1ZGVc
dTA1ZWFcdTA1ZDcpIg0KICAgICAgXSwNCiAgICAgICJzZXR1cCI6IFsNCiAgICAgICAgIlx1MDVl
MVx1MDVlNFx1MDVlNyAzLjkwIFYgXHUwNWQzXHUwNWU4XHUwNWRhIFx1MDVkZVx1MDVkNVx1MDVk
Y1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIFx1MDVkMFx1MDVkYyBCQVQrL0JBVFx1
MjIxMiwgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIg
XHUwNWUyXHUwNWRjIFx1MDVkNFx1MDVlNFx1MDVkM1x1MDVkOVx1MDVkZC4iDQogICAgICBdLA0K
ICAgICAgInBhcmFtcyI6IHsNCiAgICAgICAgImxpbmsiOiAidXNiIiwNCiAgICAgICAgInJhZGlv
IjogMCwNCiAgICAgICAgInN0cmVhbSI6IDAsDQogICAgICAgICJjcHUiOiAyNDAsDQogICAgICAg
ICJsZWQiOiAwLA0KICAgICAgICAic3JjIjogInNpbGVuY2UiDQogICAgICB9LA0KICAgICAgInN3
ZWVwIjogbnVsbCwNCiAgICAgICJzdGVwX3MiOiAxMCwNCiAgICAgICJzaWduYWwiOiAibm9uZSIs
DQogICAgICAibWV0cmljcyI6IFsNCiAgICAgICAgInRlbXBfYyIsDQogICAgICAgICJoZWFwIg0K
ICAgICAgXSwNCiAgICAgICJtYW51YWwiOiBbDQogICAgICAgICJtQV9hdmciLA0KICAgICAgICAi
ViIsDQogICAgICAgICJub3RlcyINCiAgICAgIF0sDQogICAgICAicHJlcCI6IFsNCiAgICAgICAg
ew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkYlx1MDVkMVx1MDVkNCBcdTA1ZDBcdTA1ZWEgXHUw
NWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoT1VU
UFVUIE9GRikuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAgICAg
ICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWRiXHUwNWQ1XHUwNWQ1XHUwNWRmIFx1MDVkMVx1
MDVlMVx1MDVlNFx1MDVlNyAzLjkwIFYgXHUwNWQ1XHUwNWQ0XHUwNWQyXHUwNWQxXHUwNWRjXHUw
NWVhIFx1MDVkNlx1MDVlOFx1MDVkZCAwLjUwIEEuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0
Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWRlXHUwNWQ1
XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEE6IFx1MDVkN1x1MDVkNVx1MDVk
OCBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWRjXHUwNWU5XHUwNWU3XHUwNWUyIG1BLCBc
dTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVkY1x1MDVlOVx1
MDVlN1x1MDVlMiBDT00uIFx1MDVkN1x1MDVkNVx1MDVkMlx1MDVkNCBcdTA1ZTJcdTA1ZGMgbUEg
REMuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQog
ICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkMFx1MDVkM1x1MDVkNVx1
MDVkZCBcdTA1ZTlcdTA1ZGMgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3ICgrKSBcdTA1ZDBcdTA1
ZGMgXHUwNWU5XHUwNWU3XHUwNWUyIG1BIFx1MDVlOVx1MDVkYyBcdTA1ZGVcdTA1ZDVcdTA1ZGNc
dTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQS4iLA0KICAgICAgICAgICJ3YWl0IjogIm5l
eHQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1
ZDVcdTA1ZDggXHUwNWRlLUNPTSBcdTA1ZTlcdTA1ZGMgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4
XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgXHUwNWQwXHUwNWRjIFx1MDVlNFx1MDVkMyBCQVQr
IFx1MDVkMVx1MDVkMlx1MDVkMSB7bWljfS4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQog
ICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1
ZDggXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1
ZTRcdTA1ZTcgKFx1MjIxMikgXHUwNWQwXHUwNWRjIFx1MDVlNFx1MDVkMyBCQVRcdTIyMTIgXHUw
NWQxXHUwNWQyXHUwNWQxIHttaWN9LiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAg
ICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkZVx1MDVkNVx1MDVkY1x1
MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCOiBcdTA1ZDdcdTA1ZDVcdTA1ZDJcdTA1ZDQg
XHUwNWUyXHUwNWRjIFYgREMuIFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNcdTA1ZDVc
dTA1ZGQgXHUwNWUyXHUwNWRjIEJBVCssIFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZTlcdTA1ZDdc
dTA1ZDVcdTA1ZTggXHUwNWUyXHUwNWRjIEJBVFx1MjIxMiBcdTA1ZTlcdTA1ZGMge21pY30uIiwN
CiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAg
ICAgInRleHQiOiAiXHUwNWQ1XHUwNWQzXHUwNWQwIFx1MDVlOVx1MDVkNFx1MDVkYlx1MDVkMVx1
MDVkYyBcdTA1ZDRcdTA1ZDdcdTA1ZWFcdTA1ZDVcdTA1ZGEgXHUwNWRlXHUwNWQ3XHUwNWQxXHUw
NWU4IFx1MDVkMFx1MDVlYSB7bWljfSBcdTA1ZGMtQkIuIiwNCiAgICAgICAgICAid2FpdCI6ICJu
ZXh0IiwNCiAgICAgICAgICAiY2FibGUiOiAiY3V0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQog
ICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWQzXHUwNWRjXHUwNWU3IFx1MDVkMFx1MDVlYSBc
dTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChP
VVRQVVQgT04pLiBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1
ZTggQiBcdTA1ZTZcdTA1ZThcdTA1ZDlcdTA1ZGEgXHUwNWRjXHUwNWQ0XHUwNWU4XHUwNWQwXHUw
NWQ1XHUwNWVhIDMuODUgXHUwNWUyXHUwNWQzIDMuOTUgVi4iLA0KICAgICAgICAgICJ3YWl0Ijog
Im1pY191c2Jfb24iLA0KICAgICAgICAgICJjYWJsZSI6ICJjdXQiDQogICAgICAgIH0sDQogICAg
ICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZDNcdTA1ZGNcdTA1ZTcgXHUwNWQw
XHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRc
dTA1ZTcgKE9VVFBVVCBPTikuIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1
MDVkOFx1MDVlOCBCIFx1MDVlNlx1MDVlOFx1MDVkOVx1MDVkYSBcdTA1ZGNcdTA1ZDRcdTA1ZThc
dTA1ZDBcdTA1ZDVcdTA1ZWEgMy44NSBcdTA1ZTJcdTA1ZDMgMy45NSBWLiIsDQogICAgICAgICAg
IndhaXQiOiAibmV4dCIsDQogICAgICAgICAgImNhYmxlIjogInJlZ3VsYXIiDQogICAgICAgIH0N
CiAgICAgIF0sDQogICAgICAiZWFjaCI6IFsNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0Ijog
Ilx1MDVkMVx1MDVkNlx1MDVkZVx1MDVkZiBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZDlcdTA1ZThc
dTA1ZDQgKDEwIFx1MDVlOVx1MDVlMFx1MDVkOVx1MDVkNVx1MDVlYSkgXHUwNWQ0XHUwNWUxXHUw
NWVhXHUwNWRiXHUwNWRjIFx1MDVlMlx1MDVkYyBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1
ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZDVcdTA1ZDZcdTA1ZGJcdTA1ZDVcdTA1ZTggXHUw
NWUyXHUwNWU4XHUwNWRhIFx1MDVkZVx1MDVkZVx1MDVkNVx1MDVlNlx1MDVlMi4gXHUwNWQxXHUw
NWUxXHUwNWQ1XHUwNWUzIFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkMyBcdTA1ZDBcdTA1ZDVcdTA1
ZWFcdTA1ZDUgKG1BKSBcdTA1ZDVcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWRlXHUwNWVhXHUwNWQ3
IFx1MDVkZVx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBC
IChWKS4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0NCiAgICAgIF0sDQog
ICAgICAiZmluaXNoIjogW10NCiAgICB9LA0KICAgIHsNCiAgICAgICJpZCI6ICJwMDItY3B1LW1o
ei1pZGxlIiwNCiAgICAgICJzdGFnZSI6IDEsDQogICAgICAidGl0bGUiOiAiXHUwNWQ2XHUwNWU4
XHUwNWRkIFx1MDVkZVx1MDVkNVx1MDVkYyBcdTA1ZWFcdTA1ZDNcdTA1ZTggQ1BVIChcdTA1ZThc
dTA1ZDNcdTA1ZDlcdTA1ZDUgXHUwNWRiXHUwNWQxXHUwNWQ1XHUwNWQ5KSIsDQogICAgICAid2h5
IjogIlx1MDVkYlx1MDVkZVx1MDVkNCBcdTA1ZDdcdTA1ZDVcdTA1ZTFcdTA1ZGJcdTA1ZWEgXHUw
NWQ0XHUwNWQ1XHUwNWU4XHUwNWQzXHUwNWVhIFx1MDVlOVx1MDVlMlx1MDVkNVx1MDVkZiBcdTA1
ZDQtQ1BVIFx1MDVkYlx1MDVlOVx1MDVkMFx1MDVkOVx1MDVkZiBcdTA1ZThcdTA1ZDNcdTA1ZDlc
dTA1ZDUuIFx1MDVlN1x1MDVkNVx1MDVkMVx1MDVlMiBcdTA1ZDBcdTA1ZGQgXHUwNWRjXHUwNWQ0
XHUwNWU5XHUwNWVhXHUwNWRlXHUwNWU5IFx1MDVkMS04MCBcdTA1ZDBcdTA1ZDUgMTYwIE1IeiBc
dTA1ZDFcdTA1ZTRcdTA1ZThcdTA1ZDVcdTA1ZTRcdTA1ZDlcdTA1ZGMgXHUwNWQ3XHUwNWUxXHUw
NWRiXHUwNWQ1XHUwNWUwXHUwNWQ5LiIsDQogICAgICAibW9kZSI6ICJwb3dlciIsDQogICAgICAi
cmVjb3JkIjogZmFsc2UsDQogICAgICAic2V0dGxlX3MiOiAxNSwNCiAgICAgICJnZWFyIjogWw0K
ICAgICAgICAiXHUwNWUxXHUwNWU0XHUwNWU3IiwNCiAgICAgICAgIlx1MDVkZVx1MDVkNVx1MDVk
Y1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIChcdTA1ZDZcdTA1ZThcdTA1ZGQpIiwN
CiAgICAgICAgIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVl
OCBCIChcdTA1ZGVcdTA1ZWFcdTA1ZDcpIg0KICAgICAgXSwNCiAgICAgICJzZXR1cCI6IFsNCiAg
ICAgICAgIlx1MDVkYlx1MDVkZVx1MDVkNSBwMDE6IFx1MDVlMVx1MDVlNFx1MDVlNyAzLjkwIFYg
XHUwNWQzXHUwNWU4XHUwNWRhIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1
MDVkOFx1MDVlOCBBLCBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhc
dTA1ZTggQiBcdTA1ZTJcdTA1ZGMgXHUwNWQ0XHUwNWU0XHUwNWQzXHUwNWQ5XHUwNWRkLiINCiAg
ICAgIF0sDQogICAgICAicGFyYW1zIjogew0KICAgICAgICAibGluayI6ICJ1c2IiLA0KICAgICAg
ICAicmFkaW8iOiAwLA0KICAgICAgICAic3RyZWFtIjogMCwNCiAgICAgICAgImxlZCI6IDAsDQog
ICAgICAgICJzcmMiOiAic2lsZW5jZSINCiAgICAgIH0sDQogICAgICAic3dlZXAiOiB7DQogICAg
ICAgICJrZXkiOiAiY3B1IiwNCiAgICAgICAgInZhbHVlcyI6IFsNCiAgICAgICAgICA4MCwNCiAg
ICAgICAgICAxNjAsDQogICAgICAgICAgMjQwDQogICAgICAgIF0NCiAgICAgIH0sDQogICAgICAi
c3RlcF9zIjogMTAsDQogICAgICAic2lnbmFsIjogIm5vbmUiLA0KICAgICAgIm1ldHJpY3MiOiBb
DQogICAgICAgICJ0ZW1wX2MiDQogICAgICBdLA0KICAgICAgIm1hbnVhbCI6IFsNCiAgICAgICAg
Im1BX2F2ZyIsDQogICAgICAgICJWIiwNCiAgICAgICAgIm5vdGVzIg0KICAgICAgXSwNCiAgICAg
ICJwcmVwIjogWw0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWRiXHUwNWQxXHUw
NWQ0IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUw
NWUxXHUwNWU0XHUwNWU3IChPVVRQVVQgT0ZGKS4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQi
DQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGJcdTA1ZDVc
dTA1ZDVcdTA1ZGYgXHUwNWQxXHUwNWUxXHUwNWU0XHUwNWU3IDMuOTAgViBcdTA1ZDVcdTA1ZDRc
dTA1ZDJcdTA1ZDFcdTA1ZGNcdTA1ZWEgXHUwNWQ2XHUwNWU4XHUwNWRkIDAuNTAgQS4iLA0KICAg
ICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAi
dGV4dCI6ICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTgg
QTogXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZGNcdTA1
ZTlcdTA1ZTdcdTA1ZTIgbUEsIFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZTlcdTA1ZDdcdTA1ZDVc
dTA1ZTggXHUwNWRjXHUwNWU5XHUwNWU3XHUwNWUyIENPTS4gXHUwNWQ3XHUwNWQ1XHUwNWQyXHUw
NWQ0IFx1MDVlMlx1MDVkYyBtQSBEQy4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAg
ICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1ZDgg
XHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1ZTRc
dTA1ZTcgKCspIFx1MDVkMFx1MDVkYyBcdTA1ZTlcdTA1ZTdcdTA1ZTIgbUEgXHUwNWU5XHUwNWRj
IFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBLiIsDQog
ICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAg
ICJ0ZXh0IjogIlx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZGUtQ09NIFx1MDVlOVx1MDVkYyBcdTA1
ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZDBcdTA1
ZGMgXHUwNWU0XHUwNWQzIEJBVCsgXHUwNWQxXHUwNWQyXHUwNWQxIHttaWN9LiIsDQogICAgICAg
ICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0
IjogIlx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWU5XHUw
NWRjIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoXHUyMjEyKSBcdTA1ZDBcdTA1ZGMgXHUwNWU0
XHUwNWQzIEJBVFx1MjIxMiBcdTA1ZDFcdTA1ZDJcdTA1ZDEge21pY30uIiwNCiAgICAgICAgICAi
d2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAi
XHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEI6IFx1MDVk
N1x1MDVkNVx1MDVkMlx1MDVkNCBcdTA1ZTJcdTA1ZGMgViBEQy4gXHUwNWQ3XHUwNWQ1XHUwNWQ4
IFx1MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZTJcdTA1ZGMgQkFUKywgXHUwNWQ3XHUwNWQ1
XHUwNWQ4IFx1MDVlOVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZTJcdTA1ZGMgQkFUXHUyMjEyIFx1
MDVlOVx1MDVkYyB7bWljfS4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0s
DQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5
XHUwNWQ0XHUwNWRiXHUwNWQxXHUwNWRjIFx1MDVkNFx1MDVkN1x1MDVlYVx1MDVkNVx1MDVkYSBc
dTA1ZGVcdTA1ZDdcdTA1ZDFcdTA1ZTggXHUwNWQwXHUwNWVhIHttaWN9IFx1MDVkYy1CQi4iLA0K
ICAgICAgICAgICJ3YWl0IjogIm5leHQiLA0KICAgICAgICAgICJjYWJsZSI6ICJjdXQiDQogICAg
ICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZDNcdTA1ZGNc
dTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRc
dTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBPTikuIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1
MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIFx1MDVlNlx1MDVlOFx1MDVkOVx1MDVkYSBcdTA1ZGNc
dTA1ZDRcdTA1ZThcdTA1ZDBcdTA1ZDVcdTA1ZWEgMy44NSBcdTA1ZTJcdTA1ZDMgMy45NSBWLiIs
DQogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vbiIsDQogICAgICAgICAgImNhYmxlIjogImN1
dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVk
M1x1MDVkY1x1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVh
IFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoT1VUUFVUIE9OKS4gXHUwNWRlXHUwNWQ1XHUwNWRj
XHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIgXHUwNWU2XHUwNWU4XHUwNWQ5XHUwNWRh
IFx1MDVkY1x1MDVkNFx1MDVlOFx1MDVkMFx1MDVkNVx1MDVlYSAzLjg1IFx1MDVlMlx1MDVkMyAz
Ljk1IFYuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0IiwNCiAgICAgICAgICAiY2FibGUiOiAi
cmVndWxhciINCiAgICAgICAgfQ0KICAgICAgXSwNCiAgICAgICJlYWNoIjogWw0KICAgICAgICB7
DQogICAgICAgICAgInRleHQiOiAiXHUwNWQxXHUwNWQ2XHUwNWRlXHUwNWRmIFx1MDVkNFx1MDVl
MVx1MDVlNFx1MDVkOVx1MDVlOFx1MDVkNCAoMTAgXHUwNWU5XHUwNWUwXHUwNWQ5XHUwNWQ1XHUw
NWVhKSBcdTA1ZDRcdTA1ZTFcdTA1ZWFcdTA1ZGJcdTA1ZGMgXHUwNWUyXHUwNWRjIFx1MDVkZVx1
MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIFx1MDVkNVx1MDVkNlx1
MDVkYlx1MDVkNVx1MDVlOCBcdTA1ZTJcdTA1ZThcdTA1ZGEgXHUwNWRlXHUwNWRlXHUwNWQ1XHUw
NWU2XHUwNWUyLiBcdTA1ZDFcdTA1ZTFcdTA1ZDVcdTA1ZTMgXHUwNWQ0XHUwNWU3XHUwNWRjXHUw
NWQzIFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNSAobUEpIFx1MDVkNVx1MDVkMFx1MDVlYSBcdTA1
ZDRcdTA1ZGVcdTA1ZWFcdTA1ZDcgXHUwNWRlXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5
XHUwNWRlXHUwNWQ4XHUwNWU4IEIgKFYpLiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAg
ICAgICAgfQ0KICAgICAgXSwNCiAgICAgICJmaW5pc2giOiBbXQ0KICAgIH0sDQogICAgew0KICAg
ICAgImlkIjogInAwMy1ib290LWlucnVzaCIsDQogICAgICAic3RhZ2UiOiAxLA0KICAgICAgInRp
dGxlIjogIlx1MDVkNFx1MDVkM1x1MDVkY1x1MDVlN1x1MDVkNDogXHUwNWU5XHUwNWU3XHUwNWQ5
XHUwNWUyXHUwNWVhIFx1MDVkZVx1MDVlYVx1MDVkNyBcdTA1ZDVcdTA1ZDZcdTA1ZGVcdTA1ZGYg
XHUwNWUyXHUwNWQzIFx1MDVkN1x1MDVkOVx1MDVkMVx1MDVkNVx1MDVlOCIsDQogICAgICAid2h5
IjogIlx1MDVkMVx1MDVkNFx1MDVkM1x1MDVkY1x1MDVlN1x1MDVkNCBcdTA1ZDRcdTA1ZThcdTA1
ZDNcdTA1ZDlcdTA1ZDUgXHUwNWUyXHUwNWQ1XHUwNWU5XHUwNWQ0IFx1MDVkYlx1MDVkOVx1MDVk
NVx1MDVkYyBcdTA1ZDVcdTA1ZGVcdTA1ZDVcdTA1ZTlcdTA1ZGEgXHUwNWU0XHUwNWU4XHUwNWU1
IFx1MDVkNlx1MDVlOFx1MDVkZCBcdTA1ZTlcdTA1ZGVcdTA1ZDVcdTA1ZThcdTA1ZDlcdTA1ZDMg
XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVkZVx1MDVlYVx1MDVkNyBcdTA1ZGNcdTA1ZThcdTA1ZDJc
dTA1ZTIuIFx1MDVkMFx1MDVkZCBcdTA1ZDRcdTA1ZTlcdTA1ZTdcdTA1ZDlcdTA1ZTJcdTA1ZDQg
XHUwNWUyXHUwNWRlXHUwNWQ1XHUwNWU3XHUwNWQ0LCBcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNc
dTA1ZDQgXHUwNWU3XHUwNWQ4XHUwNWUwXHUwNWQ0IFx1MDVlYVx1MDVkMFx1MDVlYVx1MDVkN1x1
MDVkYyBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWRjXHUwNWQ1XHUwNWQ3IFx1MDVkMVx1MDVkY1x1
MDVkNVx1MDVkY1x1MDVkMFx1MDVkNDsgXHUwNWQ2XHUwNWQ0IFx1MDVlN1x1MDVkNVx1MDVkMVx1
MDVlMiBcdTA1ZDBcdTA1ZDlcdTA1ZDZcdTA1ZDUgXHUwNWUxXHUwNWQ1XHUwNWRjXHUwNWRjXHUw
NWQ0IFx1MDVkZVx1MDVlMVx1MDVlNFx1MDVkOVx1MDVlN1x1MDVkNC4iLA0KICAgICAgIm1vZGUi
OiAicG93ZXIiLA0KICAgICAgInJlY29yZCI6IHRydWUsDQogICAgICAic2V0dGxlX3MiOiAyLA0K
ICAgICAgInJlcGVhdCI6IDMsDQogICAgICAiZ2VhciI6IFsNCiAgICAgICAgIlx1MDVlMVx1MDVl
NFx1MDVlNyIsDQogICAgICAgICJcdTA1ZTFcdTA1ZTdcdTA1ZDVcdTA1ZTQgKyBcdTA1ZTRcdTA1
ZThcdTA1ZDVcdTA1ZDEiLA0KICAgICAgICAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5
XHUwNWRlXHUwNWQ4XHUwNWU4IEIgKFx1MDVkZVx1MDVlYVx1MDVkNykiDQogICAgICBdLA0KICAg
ICAgInNldHVwIjogWw0KICAgICAgICAiXHUwNWUxXHUwNWU0XHUwNWU3IDMuOTAgViBcdTA1ZTJc
dTA1ZGMgQkFUKy9CQVRcdTIyMTIsIFx1MDVlMVx1MDVlN1x1MDVkNVx1MDVlNCBcdTA1ZTJcdTA1
ZGMgXHUwNWQ0XHUwNWU0XHUwNWQzXHUwNWQ5XHUwNWRkLCB7ZG9uZ2xlfSBcdTA1ZDEtQkIuIg0K
ICAgICAgXSwNCiAgICAgICJwYXJhbXMiOiB7DQogICAgICAgICJsaW5rIjogImVzcG5vdyIsDQog
ICAgICAgICJyYWRpbyI6IDEsDQogICAgICAgICJzdHJlYW0iOiAxLA0KICAgICAgICAidHhwd3Ii
OiAyMCwNCiAgICAgICAgImNwdSI6IDI0MA0KICAgICAgfSwNCiAgICAgICJzd2VlcCI6IG51bGws
DQogICAgICAic3RlcF9zIjogMTAsDQogICAgICAic2lnbmFsIjogIm5vbmUiLA0KICAgICAgIm1l
dHJpY3MiOiBbDQogICAgICAgICJyc3NpX2F2ZyIsDQogICAgICAgICJsb3NzX3BjdCINCiAgICAg
IF0sDQogICAgICAibWFudWFsIjogWw0KICAgICAgICAiVl9zYWciLA0KICAgICAgICAibm90ZXMi
DQogICAgICBdLA0KICAgICAgInByZXAiOiBbDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6
ICJcdTA1ZGJcdTA1ZDFcdTA1ZDQgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVk
MFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBPRkYpLiIsDQogICAgICAg
ICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0
IjogIlx1MDVkYlx1MDVkNVx1MDVkNVx1MDVkZiBcdTA1ZDFcdTA1ZTFcdTA1ZTRcdTA1ZTcgMy45
MCBWIFx1MDVkNVx1MDVkNFx1MDVkMlx1MDVkMVx1MDVkY1x1MDVlYSBcdTA1ZDZcdTA1ZThcdTA1
ZGQgMC41MCBBLiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAgICAg
ICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNc
dTA1ZDVcdTA1ZGQgXHUwNWU5XHUwNWRjIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoKykgXHUw
NWQwXHUwNWRjIEJBVCsgXHUwNWQxXHUwNWQyXHUwNWQxIHttaWN9LiBcdTA1ZDBcdTA1ZGQgXHUw
NWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgXHUwNWUyXHUw
NWQzXHUwNWQ5XHUwNWQ5XHUwNWRmIFx1MDVkMVx1MDVkOFx1MDVkNVx1MDVlOCBcdTA1ZGVcdTA1
ZDFcdTA1ZDNcdTA1ZDlcdTA1ZTdcdTA1ZDQgXHUwNWU3XHUwNWQ1XHUwNWQzXHUwNWRlXHUwNWVh
LCBcdTA1ZDRcdTA1ZTlcdTA1ZDBcdTA1ZTggXHUwNWQwXHUwNWQ1XHUwNWVhXHUwNWQ1LiIsDQog
ICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAg
ICJ0ZXh0IjogIlx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUw
NWU5XHUwNWRjIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoXHUyMjEyKSBcdTA1ZDBcdTA1ZGMg
XHUwNWU0XHUwNWQzIEJBVFx1MjIxMiBcdTA1ZDFcdTA1ZDJcdTA1ZDEge21pY30uIiwNCiAgICAg
ICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRl
eHQiOiAiXHUwNWQ1XHUwNWQzXHUwNWQwIFx1MDVlOVx1MDVkNFx1MDVkYlx1MDVkMVx1MDVkYyBc
dTA1ZDRcdTA1ZDdcdTA1ZWFcdTA1ZDVcdTA1ZGEgXHUwNWRlXHUwNWQ3XHUwNWQxXHUwNWU4IFx1
MDVkMFx1MDVlYSB7bWljfSBcdTA1ZGMtQkIuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0IiwN
CiAgICAgICAgICAiY2FibGUiOiAiY3V0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAg
ICAgInRleHQiOiAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUw
NWU4IEI6IFx1MDVkN1x1MDVkNVx1MDVkMlx1MDVkNCBcdTA1ZTJcdTA1ZGMgViBEQy4gXHUwNWQ3
XHUwNWQ1XHUwNWQ4IFx1MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZTJcdTA1ZGMgQkFUKywg
XHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVlOVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZTJcdTA1ZGMg
QkFUXHUyMjEyIFx1MDVlOVx1MDVkYyB7bWljfS4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQi
DQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZDNc
dTA1ZGNcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBc
dTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBPTikuIFx1MDVkZVx1MDVkNVx1MDVkY1x1
MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIFx1MDVlNlx1MDVlOFx1MDVkOVx1MDVkYSBc
dTA1ZGNcdTA1ZDRcdTA1ZThcdTA1ZDBcdTA1ZDVcdTA1ZWEgMy44NSBcdTA1ZTJcdTA1ZDMgMy45
NSBWLiIsDQogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vbiIsDQogICAgICAgICAgImNhYmxl
IjogImN1dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVk
NFx1MDVkM1x1MDVkY1x1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQw
XHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoT1VUUFVUIE9OKS4gXHUwNWRlXHUwNWQ1
XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIgXHUwNWU2XHUwNWU4XHUwNWQ5
XHUwNWRhIFx1MDVkY1x1MDVkNFx1MDVlOFx1MDVkMFx1MDVkNVx1MDVlYSAzLjg1IFx1MDVlMlx1
MDVkMyAzLjk1IFYuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0IiwNCiAgICAgICAgICAiY2Fi
bGUiOiAicmVndWxhciINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0Ijog
Ilx1MDVkNFx1MDVlMFx1MDVkNyBcdTA1ZDBcdTA1ZWEge21pY30gMSBcdTA1ZGVcdTA1ZDhcdTA1
ZTggXHUwNWRlLXtkb25nbGV9LCBcdTA1ZTlcdTA1ZTBcdTA1ZDlcdTA1ZDRcdTA1ZGQgXHUwNWUy
XHUwNWRjIFx1MDVkNFx1MDVlOVx1MDVkNVx1MDVkY1x1MDVkN1x1MDVkZiwgXHUwNWQxXHUwNWRj
XHUwNWQ5IFx1MDVkN1x1MDVlNFx1MDVlNlx1MDVkOVx1MDVkZCBcdTA1ZDFcdTA1ZDlcdTA1ZTBc
dTA1ZDlcdTA1ZDRcdTA1ZGQuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9
LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWU0XHUwNWU4XHUwNWQ1XHUwNWQx
IFx1MDVkNFx1MDVlMVx1MDVlN1x1MDVkNVx1MDVlNCBcdTA1ZDFcdTA1ZTJcdTA1ZThcdTA1ZDVc
dTA1ZTUgMTogXHUwNWQ0XHUwNWU3XHUwNWU2XHUwNWQ0IFx1MDVlMlx1MDVkYyBCQVQrLCBcdTA1
ZWFcdTA1ZTRcdTA1ZTFcdTA1ZTBcdTA1ZDlcdTA1ZWEgXHUwNWQ0XHUwNWQwXHUwNWQzXHUwNWRl
XHUwNWQ0IFx1MDVlMlx1MDVkYyBCQVRcdTIyMTIuIFx1MDVkNFx1MDVlNFx1MDVlOFx1MDVkNVx1
MDVkMSBcdTA1ZTJcdTA1ZGMgeDEgKFx1MDVkMFx1MDVkNSBcdTA1ZDRcdTA1ZDJcdTA1ZDNcdTA1
ZTggXHUwNWQxXHUwNWUxXHUwNWU3XHUwNWQ1XHUwNWU0IHgxMCBcdTA1ZDBcdTA1ZGQgXHUwNWQ0
XHUwNWU0XHUwNWU4XHUwNWQ1XHUwNWQxIFx1MDVlMlx1MDVkYyB4MTApLiIsDQogICAgICAgICAg
IndhaXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0Ijog
Ilx1MDVlMlx1MDVlOFx1MDVkNVx1MDVlNSAxOiBEQyBjb3VwbGluZywgMSBWL2Rpdi4gXHUwNWU2
XHUwNWQ5XHUwNWU4IFx1MDVkNFx1MDVkNlx1MDVkZVx1MDVkZjogMiBtcy9kaXYuIiwNCiAgICAg
ICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRl
eHQiOiAiXHUwNWQ4XHUwNWU4XHUwNWQ5XHUwNWQyXHUwNWU4OiBcdTA1ZTJcdTA1ZThcdTA1ZDVc
dTA1ZTUgMSwgRmFsbGluZyAoXHUwNWQ5XHUwNWU4XHUwNWQ5XHUwNWQzXHUwNWQ0KSwgXHUwNWU4
XHUwNWRlXHUwNWQ0IDMuNzAgVi4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAg
IH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZGVcdTA1ZDdcdTA1
ZTlcdTA1ZDEgXHUwNWU5XHUwNWQ1XHUwNWRlXHUwNWU4IFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1
ZDRcdTA1ZDJcdTA1ZDNcdTA1ZThcdTA1ZDQgXHUwNWQxLXttaWN9LCBcdTA1ZGJcdTA1ZGEgXHUw
NWU5XHUwNWQwXHUwNWQ3XHUwNWU4XHUwNWQ5IFx1MDVkYlx1MDVkOVx1MDVkMVx1MDVkNVx1MDVk
OSBcdTA1ZDRcdTA1ZDVcdTA1ZDAgXHUwNWUyXHUwNWQ1XHUwNWRjXHUwNWQ0IFx1MDVkOVx1MDVl
OVx1MDVlOCBcdTA1ZGNcdTA1ZTlcdTA1ZDlcdTA1ZDNcdTA1ZDVcdTA1ZTguIiwNCiAgICAgICAg
ICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9DQogICAgICBdLA0KICAgICAgImVhY2giOiBbDQog
ICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGJcdTA1ZDFcdTA1ZDQgXHUwNWQwXHUw
NWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1
ZTcuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQog
ICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWRlXHUwNWVhXHUwNWRmIDMgXHUwNWU5XHUwNWUw
XHUwNWQ5XHUwNWQ1XHUwNWVhIFx1MDVkNVx1MDVkY1x1MDVkN1x1MDVlNSBTaW5nbGUgXHUwNWQx
XHUwNWUxXHUwNWU3XHUwNWQ1XHUwNWU0LiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAg
ICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVkM1x1MDVk
Y1x1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVk
NFx1MDVlMVx1MDVlNFx1MDVlNy4gXHUwNWQ0XHUwNWRlXHUwNWQ3XHUwNWU5XHUwNWQxIFx1MDVk
ZVx1MDVkNVx1MDVkM1x1MDVkMyBcdTA1ZGJcdTA1ZGVcdTA1ZDQgXHUwNWQ2XHUwNWRlXHUwNWRm
IFx1MDVlMlx1MDVkMyBcdTA1ZTkte2RvbmdsZX0gXHUwNWU5XHUwNWQ1XHUwNWRlXHUwNWUyIFx1
MDVkMFx1MDVlYSB7bWljfS4iLA0KICAgICAgICAgICJ3YWl0IjogIm1pY19saW5rIg0KICAgICAg
ICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWU3XHUwNWU4XHUwNWQwIFx1
MDVkMVx1MDVlMVx1MDVlN1x1MDVkNVx1MDVlNCBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUwXHUw
NWU3XHUwNWQ1XHUwNWQzXHUwNWQ0IFx1MDVkNFx1MDVlMFx1MDVkZVx1MDVkNVx1MDVkYlx1MDVk
NCBcdTA1ZDFcdTA1ZDlcdTA1ZDVcdTA1ZWFcdTA1ZTggXHUwNWQwXHUwNWQ3XHUwNWU4XHUwNWQ5
IFx1MDVkNFx1MDVlMlx1MDVkY1x1MDVkOVx1MDVkOVx1MDVkNCBcdTA1ZGMtMy45IFYuIFx1MDVk
NFx1MDVlN1x1MDVkY1x1MDVkMyBcdTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDQgXHUwNWQxLVZfc2Fn
LiBcdTA1ZDBcdTA1ZGQgXHUwNWQ0XHUwNWUxXHUwNWU3XHUwNWQ1XHUwNWU0IFx1MDVkY1x1MDVk
MCBcdTA1ZTBcdTA1ZWFcdTA1ZTRcdTA1ZTEsIFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkMyAzLjcw
IFx1MDVkNVx1MDVkMVx1MDVkNFx1MDVlMlx1MDVlOFx1MDVkNVx1MDVlYSBcIlx1MDVkY1x1MDVk
MCBcdTA1ZTBcdTA1ZWFcdTA1ZTRcdTA1ZTFcIi4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQi
DQogICAgICAgIH0NCiAgICAgIF0sDQogICAgICAiZmluaXNoIjogW10NCiAgICB9LA0KICAgIHsN
CiAgICAgICJpZCI6ICJwMDQtc3RyZWFtLWR1dHkiLA0KICAgICAgInN0YWdlIjogMSwNCiAgICAg
ICJ0aXRsZSI6ICJcdTA1ZDZcdTA1ZThcdTA1ZGQ6IFx1MDVkZVx1MDVkN1x1MDVkNVx1MDVkMVx1
MDVlOCBcdTA1ZDFcdTA1ZGNcdTA1ZDkgXHUwNWQwXHUwNWQ1XHUwNWQzXHUwNWQ5XHUwNWQ1IFx1
MDVkZVx1MDVkNVx1MDVkYyBcdTA1ZTlcdTA1ZDlcdTA1ZDNcdTA1ZDVcdTA1ZTggXHUwNWU4XHUw
NWU2XHUwNWQ5XHUwNWUzIiwNCiAgICAgICJ3aHkiOiAiXHUwNWRlXHUwNWU0XHUwNWU4XHUwNWQ5
XHUwNWQzIFx1MDVkMVx1MDVkOVx1MDVkZiBcdTA1ZGVcdTA1ZDQgXHUwNWU5XHUwNWUyXHUwNWQ1
XHUwNWRjXHUwNWQ0IFx1MDVkY1x1MDVkNFx1MDVkN1x1MDVkNlx1MDVkOVx1MDVlNyBcdTA1ZTdc
dTA1ZDlcdTA1ZTlcdTA1ZDVcdTA1ZTggXHUwNWU4XHUwNWQzXHUwNWQ5XHUwNWQ1IFx1MDVlNFx1
MDVlYVx1MDVkNVx1MDVkNyBcdTA1ZGNcdTA1ZDFcdTA1ZDlcdTA1ZGYgXHUwNWRlXHUwNWQ0IFx1
MDVlOVx1MDVlMlx1MDVkNVx1MDVkY1x1MDVkNCBcdTA1ZGNcdTA1ZTlcdTA1ZDNcdTA1ZTggXHUw
NWQwXHUwNWQ1XHUwNWQzXHUwNWQ5XHUwNWQ1IFx1MDVkYlx1MDVkYyBcdTA1ZDRcdTA1ZDZcdTA1
ZGVcdTA1ZGYuIFx1MDVlN1x1MDVkNVx1MDVkMVx1MDVlMiBcdTA1ZGJcdTA1ZGVcdTA1ZDQgXHUw
NWU5XHUwNWQ1XHUwNWQ1XHUwNWQ0IFx1MDVkY1x1MDVlMlx1MDVlNlx1MDVkNVx1MDVlOCBcdTA1
ZDBcdTA1ZWEgXHUwNWQ0XHUwNWU5XHUwNWQ5XHUwNWQzXHUwNWQ1XHUwNWU4IFx1MDVkMVx1MDVl
OVx1MDVlN1x1MDVkOC4iLA0KICAgICAgIm1vZGUiOiAicG93ZXIiLA0KICAgICAgInJlY29yZCI6
IHRydWUsDQogICAgICAic2V0dGxlX3MiOiAxNSwNCiAgICAgICJnZWFyIjogWw0KICAgICAgICAi
XHUwNWUxXHUwNWU0XHUwNWU3IiwNCiAgICAgICAgIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1
MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIChcdTA1ZDZcdTA1ZThcdTA1ZGQpIiwNCiAgICAgICAg
Ilx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIChcdTA1
ZGVcdTA1ZWFcdTA1ZDcpIg0KICAgICAgXSwNCiAgICAgICJzZXR1cCI6IFsNCiAgICAgICAgIlx1
MDVlMVx1MDVlNFx1MDVlNyAzLjkwIFYgXHUwNWQzXHUwNWU4XHUwNWRhIFx1MDVkZVx1MDVkNVx1
MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBLCBcdTA1ZGVcdTA1ZDVcdTA1ZGNc
dTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiBcdTA1ZTJcdTA1ZGMgXHUwNWQ0XHUwNWU0
XHUwNWQzXHUwNWQ5XHUwNWRkLCB7ZG9uZ2xlfSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWQwXHUw
NWQ3XHUwNWQzLiINCiAgICAgIF0sDQogICAgICAicGFyYW1zIjogew0KICAgICAgICAibGluayI6
ICJlc3Bub3ciLA0KICAgICAgICAicmF0ZSI6IDE2MDAwLA0KICAgICAgICAiY29kZWMiOiAiYWRw
Y20iLA0KICAgICAgICAiZnJhbWVfbXMiOiAyMCwNCiAgICAgICAgInR4cHdyIjogMTQsDQogICAg
ICAgICJjcHUiOiAyNDAsDQogICAgICAgICJsZWQiOiAwLA0KICAgICAgICAic3JjIjogInRvbmUi
DQogICAgICB9LA0KICAgICAgInN3ZWVwIjogew0KICAgICAgICAia2V5IjogInN0cmVhbSIsDQog
ICAgICAgICJ2YWx1ZXMiOiBbDQogICAgICAgICAgMCwNCiAgICAgICAgICAxDQogICAgICAgIF0N
CiAgICAgIH0sDQogICAgICAic3RlcF9zIjogMjAsDQogICAgICAic2lnbmFsIjogIm5vbmUiLA0K
ICAgICAgIm1ldHJpY3MiOiBbDQogICAgICAgICJrYnBzIiwNCiAgICAgICAgImxvc3NfcGN0IiwN
CiAgICAgICAgInJzc2lfYXZnIg0KICAgICAgXSwNCiAgICAgICJtYW51YWwiOiBbDQogICAgICAg
ICJtQV9hdmciLA0KICAgICAgICAiViIsDQogICAgICAgICJub3RlcyINCiAgICAgIF0sDQogICAg
ICAicHJlcCI6IFsNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkYlx1MDVkMVx1
MDVkNCBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1
MDVlMVx1MDVlNFx1MDVlNyAoT1VUUFVUIE9GRikuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0
Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWRiXHUwNWQ1
XHUwNWQ1XHUwNWRmIFx1MDVkMVx1MDVlMVx1MDVlNFx1MDVlNyAzLjkwIFYgXHUwNWQ1XHUwNWQ0
XHUwNWQyXHUwNWQxXHUwNWRjXHUwNWVhIFx1MDVkNlx1MDVlOFx1MDVkZCAwLjUwIEEuIiwNCiAg
ICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAg
InRleHQiOiAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4
IEE6IFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWRjXHUw
NWU5XHUwNWU3XHUwNWUyIG1BLCBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWU5XHUwNWQ3XHUwNWQ1
XHUwNWU4IFx1MDVkY1x1MDVlOVx1MDVlN1x1MDVlMiBDT00uIFx1MDVkN1x1MDVkNVx1MDVkMlx1
MDVkNCBcdTA1ZTJcdTA1ZGMgbUEgREMuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAg
ICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4
IFx1MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZTlcdTA1ZGMgXHUwNWQ0XHUwNWUxXHUwNWU0
XHUwNWU3ICgrKSBcdTA1ZDBcdTA1ZGMgXHUwNWU5XHUwNWU3XHUwNWUyIG1BIFx1MDVlOVx1MDVk
YyBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQS4iLA0K
ICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAg
ICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWRlLUNPTSBcdTA1ZTlcdTA1ZGMgXHUw
NWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgXHUwNWQwXHUw
NWRjIFx1MDVlNFx1MDVkMyBCQVQrIFx1MDVkMVx1MDVkMlx1MDVkMSB7bWljfS4iLA0KICAgICAg
ICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4
dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVlOVx1
MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKFx1MjIxMikgXHUwNWQwXHUwNWRjIFx1MDVl
NFx1MDVkMyBCQVRcdTIyMTIgXHUwNWQxXHUwNWQyXHUwNWQxIHttaWN9LiIsDQogICAgICAgICAg
IndhaXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0Ijog
Ilx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCOiBcdTA1
ZDdcdTA1ZDVcdTA1ZDJcdTA1ZDQgXHUwNWUyXHUwNWRjIFYgREMuIFx1MDVkN1x1MDVkNVx1MDVk
OCBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWUyXHUwNWRjIEJBVCssIFx1MDVkN1x1MDVk
NVx1MDVkOCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWUyXHUwNWRjIEJBVFx1MjIxMiBc
dTA1ZTlcdTA1ZGMge21pY30uIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9
LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWQ1XHUwNWQzXHUwNWQwIFx1MDVl
OVx1MDVkNFx1MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZDRcdTA1ZDdcdTA1ZWFcdTA1ZDVcdTA1ZGEg
XHUwNWRlXHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVkMFx1MDVlYSB7bWljfSBcdTA1ZGMtQkIuIiwN
CiAgICAgICAgICAid2FpdCI6ICJuZXh0IiwNCiAgICAgICAgICAiY2FibGUiOiAiY3V0Ig0KICAg
ICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWQzXHUwNWRj
XHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0
XHUwNWUxXHUwNWU0XHUwNWU3IChPVVRQVVQgT04pLiBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhc
dTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiBcdTA1ZTZcdTA1ZThcdTA1ZDlcdTA1ZGEgXHUwNWRj
XHUwNWQ0XHUwNWU4XHUwNWQwXHUwNWQ1XHUwNWVhIDMuODUgXHUwNWUyXHUwNWQzIDMuOTUgVi4i
LA0KICAgICAgICAgICJ3YWl0IjogIm1pY191c2Jfb24iLA0KICAgICAgICAgICJjYWJsZSI6ICJj
dXQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1
ZDNcdTA1ZGNcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVl
YSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBPTikuIFx1MDVkZVx1MDVkNVx1MDVk
Y1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIFx1MDVlNlx1MDVlOFx1MDVkOVx1MDVk
YSBcdTA1ZGNcdTA1ZDRcdTA1ZThcdTA1ZDBcdTA1ZDVcdTA1ZWEgMy44NSBcdTA1ZTJcdTA1ZDMg
My45NSBWLiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCIsDQogICAgICAgICAgImNhYmxlIjog
InJlZ3VsYXIiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1
ZDRcdTA1ZTBcdTA1ZDcgXHUwNWQwXHUwNWVhIHttaWN9IDEgXHUwNWRlXHUwNWQ4XHUwNWU4IFx1
MDVkZS17ZG9uZ2xlfSwgXHUwNWU5XHUwNWUwXHUwNWQ5XHUwNWQ0XHUwNWRkIFx1MDVlMlx1MDVk
YyBcdTA1ZDRcdTA1ZTlcdTA1ZDVcdTA1ZGNcdTA1ZDdcdTA1ZGYsIFx1MDVkMVx1MDVkY1x1MDVk
OSBcdTA1ZDdcdTA1ZTRcdTA1ZTZcdTA1ZDlcdTA1ZGQgXHUwNWQxXHUwNWQ5XHUwNWUwXHUwNWQ5
XHUwNWQ0XHUwNWRkLiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfQ0KICAg
ICAgXSwNCiAgICAgICJlYWNoIjogWw0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUw
NWQxXHUwNWQ2XHUwNWRlXHUwNWRmIFx1MDVkNFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkOFx1MDVk
NCBcdTA1ZDRcdTA1ZTFcdTA1ZWFcdTA1ZGJcdTA1ZGMgXHUwNWUyXHUwNWRjIFx1MDVkZVx1MDVk
NVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIFx1MDVkNVx1MDVkNlx1MDVk
Ylx1MDVkNVx1MDVlOCBcdTA1ZTJcdTA1ZThcdTA1ZGEgXHUwNWRlXHUwNWRlXHUwNWQ1XHUwNWU2
XHUwNWUyLiBcdTA1ZDFcdTA1ZTFcdTA1ZDVcdTA1ZTMgXHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQz
IFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNSAobUEpIFx1MDVkNVx1MDVkMFx1MDVlYSBcdTA1ZDRc
dTA1ZGVcdTA1ZWFcdTA1ZDcgXHUwNWRlXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUw
NWRlXHUwNWQ4XHUwNWU4IEIgKFYpLiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAg
ICAgfQ0KICAgICAgXSwNCiAgICAgICJmaW5pc2giOiBbXQ0KICAgIH0sDQogICAgew0KICAgICAg
ImlkIjogInAwNS1zbGVlcC1jdXJyZW50cyIsDQogICAgICAic3RhZ2UiOiAxLA0KICAgICAgInRp
dGxlIjogIlx1MDVkNlx1MDVlOFx1MDVkZVx1MDVkOSBcdTA1ZTlcdTA1ZDlcdTA1ZTBcdTA1ZDQ6
IGxpZ2h0IFx1MDVkZVx1MDVkNVx1MDVkYyBkZWVwIiwNCiAgICAgICJ3aHkiOiAiXHUwNWRiXHUw
NWRlXHUwNWQ0IHttaWN9IFx1MDVlNlx1MDVkNVx1MDVlOFx1MDVkYSBcdTA1ZGJcdTA1ZTlcdTA1
ZDRcdTA1ZDVcdTA1ZDAgXHUwNWQ5XHUwNWU5XHUwNWRmLiBcdTA1ZTdcdTA1ZDVcdTA1ZDFcdTA1
ZTIgXHUwNWRiXHUwNWRlXHUwNWQ0IFx1MDVkNlx1MDVkZVx1MDVkZiBcdTA1ZDRcdTA1ZGVcdTA1
ZWFcdTA1ZTBcdTA1ZDQgXHUwNWUxXHUwNWQ1XHUwNWRjXHUwNWRjXHUwNWQ0IFx1MDVlMFx1MDVk
NVx1MDVlYVx1MDVlMFx1MDVlYSBcdTA1ZDVcdTA1ZDBcdTA1ZGQgXHUwNWU5XHUwNWQ1XHUwNWQ1
XHUwNWQ0IFx1MDVkY1x1MDVkOVx1MDVlOVx1MDVkNVx1MDVkZiBcdTA1ZDFcdTA1ZDlcdTA1ZGYg
XHUwNWU5XHUwNWQ5XHUwNWQzXHUwNWQ1XHUwNWU4XHUwNWQ5XHUwNWRkLiIsDQogICAgICAibW9k
ZSI6ICJwb3dlciIsDQogICAgICAicmVjb3JkIjogZmFsc2UsDQogICAgICAic2V0dGxlX3MiOiA1
LA0KICAgICAgIm5lZWRzX3VzYl91bnBsdWciOiB0cnVlLA0KICAgICAgImdlYXIiOiBbDQogICAg
ICAgICJcdTA1ZTFcdTA1ZTRcdTA1ZTciLA0KICAgICAgICAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUw
NWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgKFx1MDVkNlx1MDVlOFx1MDVkZCkiLA0KICAg
ICAgICAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIg
KFx1MDVkZVx1MDVlYVx1MDVkNykiLA0KICAgICAgICAiXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVk
Mlx1MDVlOVx1MDVlOCBcdTA1ZTJcdTA1ZGQgXHUwNWVhXHUwNWU0XHUwNWUxXHUwNWUwXHUwNWQ5
XHUwNWQ1XHUwNWVhIFx1MDVlYVx1MDVlMFx1MDVkOVx1MDVkZiINCiAgICAgIF0sDQogICAgICAi
c2V0dXAiOiBbDQogICAgICAgICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVc
dTA1ZDhcdTA1ZTggQSBcdTA1ZTJcdTA1ZGMgXHUwMGI1QSBcdTA1ZDFcdTA1ZDhcdTA1ZDVcdTA1
ZTgsIFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDJcdTA1ZTlcdTA1ZTggXHUwNWQxXHUwNWRlXHUw
NWU3XHUwNWQxXHUwNWQ5XHUwNWRjIFx1MDVkMFx1MDVkY1x1MDVkOVx1MDVkNS4gVVNCIFx1MDVk
ZVx1MDVlMFx1MDVkNVx1MDVlYVx1MDVlNyBcdTA1ZDFcdTA1ZDZcdTA1ZGVcdTA1ZGYgXHUwNWQ0
XHUwNWRlXHUwNWQzXHUwNWQ5XHUwNWQzXHUwNWQ0LiINCiAgICAgIF0sDQogICAgICAicGFyYW1z
Ijogew0KICAgICAgICAibGluayI6ICJlc3Bub3ciLA0KICAgICAgICAic3RyZWFtIjogMSwNCiAg
ICAgICAgImxlZCI6IDAsDQogICAgICAgICJjcHUiOiAyNDANCiAgICAgIH0sDQogICAgICAic3dl
ZXAiOiB7DQogICAgICAgICJrZXkiOiAic2xlZXAiLA0KICAgICAgICAidmFsdWVzIjogWw0KICAg
ICAgICAgICJsaWdodDo5MCIsDQogICAgICAgICAgImRlZXA6OTAiDQogICAgICAgIF0NCiAgICAg
IH0sDQogICAgICAic3RlcF9zIjogNDAsDQogICAgICAic2lnbmFsIjogIm5vbmUiLA0KICAgICAg
Im1ldHJpY3MiOiBbDQogICAgICAgICJ0ZW1wX2MiDQogICAgICBdLA0KICAgICAgIm1hbnVhbCI6
IFsNCiAgICAgICAgInVBX3NsZWVwIiwNCiAgICAgICAgIlYiLA0KICAgICAgICAibm90ZXMiDQog
ICAgICBdLA0KICAgICAgInByZXAiOiBbDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJc
dTA1ZGJcdTA1ZDFcdTA1ZDQgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1
MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBPRkYpLiIsDQogICAgICAgICAg
IndhaXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0Ijog
Ilx1MDVkYlx1MDVkNVx1MDVkNVx1MDVkZiBcdTA1ZDFcdTA1ZTFcdTA1ZTRcdTA1ZTcgMy45MCBW
IFx1MDVkNVx1MDVkNFx1MDVkMlx1MDVkMVx1MDVkY1x1MDVlYSBcdTA1ZDZcdTA1ZThcdTA1ZGQg
MC41MCBBLiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAg
ew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVk
ZVx1MDVkOFx1MDVlOCBBOiBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQwXHUwNWQzXHUwNWQ1XHUw
NWRkIFx1MDVkY1x1MDVlOVx1MDVlN1x1MDVlMiBtQSwgXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVl
OVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZGNcdTA1ZTlcdTA1ZTdcdTA1ZTIgQ09NLiBcdTA1ZDdc
dTA1ZDVcdTA1ZDJcdTA1ZDQgXHUwNWUyXHUwNWRjIG1BIERDLiIsDQogICAgICAgICAgIndhaXQi
OiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVk
N1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWU5XHUwNWRjIFx1MDVk
NFx1MDVlMVx1MDVlNFx1MDVlNyAoKykgXHUwNWQwXHUwNWRjIFx1MDVlOVx1MDVlN1x1MDVlMiBt
QSBcdTA1ZTlcdTA1ZGMgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4
XHUwNWU4IEEuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAgICAg
ICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkZS1DT00gXHUw
NWU5XHUwNWRjIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVl
OCBBIFx1MDVkMFx1MDVkYyBcdTA1ZTRcdTA1ZDMgQkFUKyBcdTA1ZDFcdTA1ZDJcdTA1ZDEge21p
Y30uIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQog
ICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVlOVx1MDVkN1x1MDVkNVx1
MDVlOCBcdTA1ZTlcdTA1ZGMgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChcdTIyMTIpIFx1MDVk
MFx1MDVkYyBcdTA1ZTRcdTA1ZDMgQkFUXHUyMjEyIFx1MDVkMVx1MDVkMlx1MDVkMSB7bWljfS4i
LA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAg
ICAgICAidGV4dCI6ICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhc
dTA1ZTggQjogXHUwNWQ3XHUwNWQ1XHUwNWQyXHUwNWQ0IFx1MDVlMlx1MDVkYyBWIERDLiBcdTA1
ZDdcdTA1ZDVcdTA1ZDggXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVlMlx1MDVkYyBCQVQr
LCBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVlMlx1MDVk
YyBCQVRcdTIyMTIgXHUwNWU5XHUwNWRjIHttaWN9LiIsDQogICAgICAgICAgIndhaXQiOiAibmV4
dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVk
M1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWQ0XHUwNWQ3XHUwNWVh
XHUwNWQ1XHUwNWRhIFx1MDVkZVx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZDBcdTA1ZWEge21pY30g
XHUwNWRjLUJCLiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCIsDQogICAgICAgICAgImNhYmxl
IjogImN1dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVk
NFx1MDVkM1x1MDVkY1x1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQw
XHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoT1VUUFVUIE9OKS4gXHUwNWRlXHUwNWQ1
XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIgXHUwNWU2XHUwNWU4XHUwNWQ5
XHUwNWRhIFx1MDVkY1x1MDVkNFx1MDVlOFx1MDVkMFx1MDVkNVx1MDVlYSAzLjg1IFx1MDVlMlx1
MDVkMyAzLjk1IFYuIiwNCiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29uIiwNCiAgICAgICAg
ICAiY2FibGUiOiAiY3V0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQi
OiAiXHUwNWQ0XHUwNWQzXHUwNWRjXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1
ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChPVVRQVVQgT04pLiBcdTA1
ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiBcdTA1ZTZcdTA1
ZThcdTA1ZDlcdTA1ZGEgXHUwNWRjXHUwNWQ0XHUwNWU4XHUwNWQwXHUwNWQ1XHUwNWVhIDMuODUg
XHUwNWUyXHUwNWQzIDMuOTUgVi4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiLA0KICAgICAg
ICAgICJjYWJsZSI6ICJyZWd1bGFyIg0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAg
InRleHQiOiAiXHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDJcdTA1
ZTlcdTA1ZTg6IFx1MDVlYVx1MDVlNFx1MDVlMVx1MDVlMFx1MDVkOVx1MDVlYSBcdTA1ZDBcdTA1
ZDdcdTA1ZWEgXHUwNWUyXHUwNWRjIFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDRcdTA1ZTRcdTA1
ZGNcdTA1ZDVcdTA1ZTEgXHUwNWU5XHUwNWRjIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNywgXHUw
NWQ0XHUwNWU5XHUwNWUwXHUwNWQ5XHUwNWQ5XHUwNWQ0IFx1MDVlMlx1MDVkYyBCQVQrLiBcdTA1
ZTJcdTA1ZGJcdTA1ZTlcdTA1ZDlcdTA1ZDUgXHUwNWQ0XHUwNWQ2XHUwNWU4XHUwNWRkIFx1MDVl
Mlx1MDVkNVx1MDVkMVx1MDVlOCBcdTA1ZDFcdTA1ZDJcdTA1ZTlcdTA1ZTggXHUwNWQ1XHUwNWRj
XHUwNWQwIFx1MDVkMVx1MDVkZVx1MDVkMy4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQog
ICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGJcdTA1ZDFcdTA1
ZDQgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1
ZTFcdTA1ZTRcdTA1ZTcgXHUwNWRjXHUwNWU0XHUwNWUwXHUwNWQ5IFx1MDVkNFx1MDVkN1x1MDVk
Y1x1MDVlNFx1MDVlYSBcdTA1ZDhcdTA1ZDVcdTA1ZDVcdTA1ZDcgKFx1MDVkZVx1MDVlMlx1MDVk
MVx1MDVlOCBcdTA1ZDhcdTA1ZDVcdTA1ZDVcdTA1ZDcgXHUwNWRlXHUwNWUwXHUwNWVhXHUwNWU3
IFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZGVcdTA1ZDMgXHUwNWRjXHUwNWU4XHUwNWQyXHUwNWUy
KS4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAg
ICAgICAgICAidGV4dCI6ICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1
ZDhcdTA1ZTggQTogXHUwNWQ0XHUwNWUyXHUwNWQxXHUwNWU4IFx1MDVkMFx1MDVlYSBcdTA1ZDRc
dTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQ0XHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVkY1x1
MDVlOVx1MDVlN1x1MDVlMiBcdTAwYjVBIChcdTA1ZDBcdTA1ZGQgXHUwNWQ5XHUwNWU5IFx1MDVl
OVx1MDVlN1x1MDVlMiBcdTA1ZTBcdTA1ZTRcdTA1ZThcdTA1ZDMpIFx1MDVkNVx1MDVlMVx1MDVk
NVx1MDVkMVx1MDVkMSBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWQ3XHUwNWQ1XHUwNWQyXHUwNWQ0
IFx1MDVkYy1cdTAwYjVBIERDLiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAg
fSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVkM1x1MDVkY1x1MDVl
NyBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVl
MVx1MDVlNFx1MDVlNy4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0NCiAg
ICAgIF0sDQogICAgICAiZWFjaCI6IFsNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1
MDVkNVx1MDVkM1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZDJcdTA1ZTlcdTA1ZTggXHUwNWRlXHUw
NWQ3XHUwNWQ1XHUwNWQxXHUwNWU4LiBcdTA1ZDRcdTA1ZDVcdTA1ZDAgXHUwNWQ3XHUwNWQ5XHUw
NWQ5XHUwNWQxIFx1MDVkY1x1MDVkNFx1MDVkOVx1MDVkNVx1MDVlYSBcdTA1ZGVcdTA1ZDdcdTA1
ZDVcdTA1ZDFcdTA1ZTggXHUwNWRiXHUwNWU5LXttaWN9IFx1MDVlMlx1MDVlOC4iLA0KICAgICAg
ICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4
dCI6ICJcdTA1ZDFcdTA1ZTZcdTA1ZTJcdTA1ZDMgXHUwNWQ0XHUwNWQ2XHUwNWQ0IHttaWN9IFx1
MDVkOVx1MDVkOVx1MDVlOFx1MDVkM1x1MDVkZCBcdTA1ZGMtOTAgXHUwNWU5XHUwNWUwXHUwNWQ5
XHUwNWQ1XHUwNWVhLiBcdTA1ZGJcdTA1ZTlcdTA1ZWFcdTA1ZDVcdTA1ZTRcdTA1ZDlcdTA1ZTIg
XHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWQ5XHUwNWU4XHUwNWQ0IFx1MDVkY1x1MDVkMFx1MDVkN1x1
MDVkNVx1MDVlOCwgXHUwNWQ0XHUwNWUxXHUwNWU4IFx1MDVkMFx1MDVlYSBcdTA1ZWFcdTA1ZTRc
dTA1ZTFcdTA1ZTBcdTA1ZDlcdTA1ZWEgXHUwNWQ0XHUwNWQyXHUwNWU5XHUwNWU4IFx1MDVkZS1C
QVQrLiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0K
ICAgICAgICAgICJ0ZXh0IjogIlx1MDVkMVx1MDVkNlx1MDVkZVx1MDVkZiBcdTA1ZDRcdTA1ZTFc
dTA1ZTRcdTA1ZDlcdTA1ZThcdTA1ZDQgKDQwIFx1MDVlOVx1MDVlMFx1MDVkOVx1MDVkNVx1MDVl
YSkgXHUwNWU3XHUwNWU4XHUwNWQwIFx1MDVkMFx1MDVlYSBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1
ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZDVcdTA1ZDZcdTA1ZGJcdTA1ZDVcdTA1
ZTggXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMlx1MDVlOFx1MDVkYSBcdTA1ZDRcdTA1ZDlcdTA1
ZTZcdTA1ZDlcdTA1ZDEgKFx1MDBiNUEpLiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAg
ICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkMVx1MDVlMVx1MDVk
NVx1MDVlMyBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZDlcdTA1ZThcdTA1ZDQgXHUwNWQ3XHUwNWQx
XHUwNWU4IFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZDJcdTA1ZTlcdTA1ZTggXHUwNWQxXHUwNWQ3
XHUwNWQ2XHUwNWU4XHUwNWQ0LCBcdTA1ZDVcdTA1ZThcdTA1ZTcgXHUwNWQwXHUwNWQ2IFx1MDVk
NFx1MDVlN1x1MDVkY1x1MDVkMyBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUyXHUwNWU4XHUwNWRh
LiBcdTA1ZGJcdTA1ZGEge21pY30gXHUwNWQ5XHUwNWVhXHUwNWUyXHUwNWQ1XHUwNWU4XHUwNWU4
IFx1MDVkMVx1MDVkY1x1MDVkOSBcdTA1ZGNcdTA1ZDRcdTA1ZDlcdTA1ZWFcdTA1ZTdcdTA1ZTIu
IiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9DQogICAgICBdLA0KICAgICAg
ImZpbmlzaCI6IFsNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVkM1x1
MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZDJcdTA1ZTlcdTA1ZTggXHUwNWRlXHUwNWQ3XHUwNWQ1XHUw
NWQxXHUwNWU4IFx1MDVkNVx1MDVkYlx1MDVkMVx1MDVkNCBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUw
NWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNy4iLA0KICAgICAg
ICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4
dCI6ICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQTog
XHUwNWQ0XHUwNWQ3XHUwNWQ2XHUwNWU4IFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZDdcdTA1ZDVc
dTA1ZDggXHUwNWQ0XHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVkY1x1MDVlOVx1MDVlN1x1
MDVlMiBtQSBcdTA1ZDVcdTA1ZDRcdTA1ZDdcdTA1ZDVcdTA1ZDJcdTA1ZDQgXHUwNWRjLW1BIERD
LiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAg
ICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVlMVx1MDVlOCBcdTA1ZDBcdTA1ZWEgXHUwNWQ3XHUw
NWQ1XHUwNWQ4IFx1MDVkNFx1MDVkMlx1MDVlOVx1MDVlOCBcdTA1ZDVcdTA1ZDRcdTA1ZDNcdTA1
ZGNcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1
ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAg
ICB9DQogICAgICBdDQogICAgfSwNCiAgICB7DQogICAgICAiaWQiOiAicDA2LWJhdC12cy11c2It
cGF0aCIsDQogICAgICAic3RhZ2UiOiAxLA0KICAgICAgInRpdGxlIjogIlx1MDVkZVx1MDVlMVx1
MDVkY1x1MDVkNVx1MDVkYyBcdTA1ZDRcdTA1ZDZcdTA1ZTBcdTA1ZDQ6IEJBVCBcdTA1ZGVcdTA1
ZDVcdTA1ZGMgVVNCIDUgViIsDQogICAgICAid2h5IjogIlx1MDVkNFx1MDVkZVx1MDVkOFx1MDVl
Mlx1MDVkZiBcdTA1ZDVcdTA1ZDRcdTA1ZGVcdTA1ZDVcdTA1ZDVcdTA1ZTFcdTA1ZWEgXHUwNWRl
XHUwNWVhXHUwNWUwXHUwNWQ0XHUwNWQyXHUwNWQ5XHUwNWRkIFx1MDVkMFx1MDVkN1x1MDVlOFx1
MDVlYSBcdTA1ZGJcdTA1ZTlcdTA1ZGVcdTA1ZDZcdTA1ZDlcdTA1ZTBcdTA1ZDlcdTA1ZGQgXHUw
NWRlLVVTQi4gXHUwNWRlXHUwNWU5XHUwNWQ1XHUwNWQ1XHUwNWQ0IFx1MDVlNlx1MDVlOFx1MDVk
OVx1MDVkYlx1MDVkNCBcdTA1ZDVcdTA1ZThcdTA1ZTZcdTA1ZTRcdTA1ZWEgXHUwNWU4XHUwNWUy
XHUwNWU5IFx1MDVkMVx1MDVlOVx1MDVlMFx1MDVkOSBcdTA1ZDRcdTA1ZGVcdTA1ZTFcdTA1ZGNc
dTA1ZDVcdTA1ZGNcdTA1ZDlcdTA1ZGQsIFx1MDVkNVx1MDVlN1x1MDVkNVx1MDVkMVx1MDVlMiBc
dTA1ZDBcdTA1ZGQgXHUwNWQ0XHUwNWQ2XHUwNWUwXHUwNWVhIFVTQiBcdTA1ZGVcdTA1ZGJcdTA1
ZTBcdTA1ZDlcdTA1ZTFcdTA1ZDQgXHUwNWU4XHUwNWUyXHUwNWU5IFx1MDVkY1x1MDVkMFx1MDVk
NVx1MDVkM1x1MDVkOVx1MDVkNS4iLA0KICAgICAgIm1vZGUiOiAicmFkaW8iLA0KICAgICAgInJl
Y29yZCI6IHRydWUsDQogICAgICAic2V0dGxlX3MiOiA1LA0KICAgICAgImdlYXIiOiBbDQogICAg
ICAgICJcdTA1ZTFcdTA1ZTRcdTA1ZTciLA0KICAgICAgICAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUw
NWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgKFx1MDVkNlx1MDVlOFx1MDVkZCkiLA0KICAg
ICAgICAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIg
KFx1MDVkZVx1MDVlYVx1MDVkNykiLA0KICAgICAgICAiXHUwNWRlXHUwNWQzIFx1MDVkNlx1MDVl
OFx1MDVkZCBVU0IgKFVTQiB0ZXN0ZXIpIiwNCiAgICAgICAgIlx1MDVkYlx1MDVkMVx1MDVkYyBV
U0IgXHUwNWU4XHUwNWQyXHUwNWQ5XHUwNWRjIg0KICAgICAgXSwNCiAgICAgICJzZXR1cCI6IFsN
CiAgICAgICAgIlx1MDVlNlx1MDVlMlx1MDVkMyBcdTA1ZThcdTA1ZDBcdTA1ZTlcdTA1ZDVcdTA1
ZGY6IFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZTJcdTA1ZGMgQkFULiBcdTA1ZTZcdTA1ZTJcdTA1
ZDMgXHUwNWU5XHUwNWUwXHUwNWQ5OiBcdTA1ZGJcdTA1ZDFcdTA1ZGMgVVNCIFx1MDVlOFx1MDVk
Mlx1MDVkOVx1MDVkYyBcdTA1ZDNcdTA1ZThcdTA1ZGEgXHUwNWRlXHUwNWQzIFVTQi4ge2Rvbmds
ZX0gMyBcdTA1ZGVcdTA1ZDhcdTA1ZTguIg0KICAgICAgXSwNCiAgICAgICJwYXJhbXMiOiB7DQog
ICAgICAgICJsaW5rIjogImVzcG5vdyIsDQogICAgICAgICJyYXRlIjogMTYwMDAsDQogICAgICAg
ICJjb2RlYyI6ICJwY20xNiIsDQogICAgICAgICJmcmFtZV9tcyI6IDIwLA0KICAgICAgICAidHhw
d3IiOiAxNCwNCiAgICAgICAgInNyYyI6ICJtaWMiLA0KICAgICAgICAiZ2FpbiI6IDEyDQogICAg
ICB9LA0KICAgICAgInN3ZWVwIjogbnVsbCwNCiAgICAgICJtYW51YWxfc3dlZXAiOiB7DQogICAg
ICAgICJmaWVsZCI6ICJub3RlcyIsDQogICAgICAgICJ2YWx1ZXMiOiBbDQogICAgICAgICAgIlx1
MDVlMVx1MDVkNVx1MDVkY1x1MDVkY1x1MDVkNDogXHUwNWUxXHUwNWU0XHUwNWU3IDMuOTAgViBc
dTA1ZTJcdTA1ZGMgQkFUIiwNCiAgICAgICAgICAiVVNCOiBcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUw
NWU4XHUwNWQyXHUwNWQ5XHUwNWRjIDUgViINCiAgICAgICAgXQ0KICAgICAgfSwNCiAgICAgICJz
dGVwX3MiOiAyMCwNCiAgICAgICJzaWduYWwiOiAic2lsZW5jZSIsDQogICAgICAibWV0cmljcyI6
IFsNCiAgICAgICAgImZsb29yX2RiZnMiLA0KICAgICAgICAibGV2ZWxfZGJmcyIsDQogICAgICAg
ICJwZWFrX2RiZnMiLA0KICAgICAgICAibG9zc19wY3QiDQogICAgICBdLA0KICAgICAgIm1hbnVh
bCI6IFsNCiAgICAgICAgIm1BX2F2ZyIsDQogICAgICAgICJWIiwNCiAgICAgICAgIm5vdGVzIg0K
ICAgICAgXSwNCiAgICAgICJwcmVwIjogWw0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAi
XHUwNWUwXHUwNWVhXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWQ0
LVVTQiBcdTA1ZGUte21pY30uIiwNCiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29mZiINCiAg
ICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkYlx1MDVkMVx1MDVk
NCBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVl
MVx1MDVlNFx1MDVlNyAoT1VUUFVUIE9GRikuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0K
ICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWRiXHUwNWQ1XHUw
NWQ1XHUwNWRmIFx1MDVkMVx1MDVlMVx1MDVlNFx1MDVlNyAzLjkwIFYgXHUwNWQ1XHUwNWQ0XHUw
NWQyXHUwNWQxXHUwNWRjXHUwNWVhIFx1MDVkNlx1MDVlOFx1MDVkZCAwLjUwIEEuIiwNCiAgICAg
ICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRl
eHQiOiAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEE6
IFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWRjXHUwNWU5
XHUwNWU3XHUwNWUyIG1BLCBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWU5XHUwNWQ3XHUwNWQ1XHUw
NWU4IFx1MDVkY1x1MDVlOVx1MDVlN1x1MDVlMiBDT00uIFx1MDVkN1x1MDVkNVx1MDVkMlx1MDVk
NCBcdTA1ZTJcdTA1ZGMgbUEgREMuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAg
ICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1
MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZTlcdTA1ZGMgXHUwNWQ0XHUwNWUxXHUwNWU0XHUw
NWU3ICgrKSBcdTA1ZDBcdTA1ZGMgXHUwNWU5XHUwNWU3XHUwNWUyIG1BIFx1MDVlOVx1MDVkYyBc
dTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQS4iLA0KICAg
ICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAi
dGV4dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWRlLUNPTSBcdTA1ZTlcdTA1ZGMgXHUwNWRl
XHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgXHUwNWQwXHUwNWRj
IFx1MDVlNFx1MDVkMyBCQVQrIFx1MDVkMVx1MDVkMlx1MDVkMSB7bWljfS4iLA0KICAgICAgICAg
ICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6
ICJcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVlOVx1MDVk
YyBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKFx1MjIxMikgXHUwNWQwXHUwNWRjIFx1MDVlNFx1
MDVkMyBCQVRcdTIyMTIgXHUwNWQxXHUwNWQyXHUwNWQxIHttaWN9LiIsDQogICAgICAgICAgIndh
aXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1
MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCOiBcdTA1ZDdc
dTA1ZDVcdTA1ZDJcdTA1ZDQgXHUwNWUyXHUwNWRjIFYgREMuIFx1MDVkN1x1MDVkNVx1MDVkOCBc
dTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWUyXHUwNWRjIEJBVCssIFx1MDVkN1x1MDVkNVx1
MDVkOCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWUyXHUwNWRjIEJBVFx1MjIxMiBcdTA1
ZTlcdTA1ZGMge21pY30uIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0K
ICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWUwXHUwNWQ3IFx1MDVkMFx1
MDVlYSB7bWljfSAzIFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZGUte2RvbmdsZX0gXHUwNWUyXHUw
NWRjIFx1MDVlMVx1MDVlNFx1MDVkNVx1MDVkMiwgXHUwNWU3XHUwNWQ1IFx1MDVlOFx1MDVkMFx1
MDVkOVx1MDVkOVx1MDVkNCBcdTA1ZDFcdTA1ZDlcdTA1ZTBcdTA1ZDlcdTA1ZDRcdTA1ZGQuIiwN
CiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAg
ICAgInRleHQiOiAiXHUwNWQ0XHUwNWQzXHUwNWRjXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDlc
dTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3LiIsDQogICAg
ICAgICAgIndhaXQiOiAibWljX2xpbmsiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAg
ICAidGV4dCI6ICJcdTA1ZGJcdTA1ZDFcdTA1ZDQgXHUwNWRlXHUwNWQ2XHUwNWQyXHUwNWRmIFx1
MDVkNVx1MDVkZVx1MDVkMFx1MDVkNVx1MDVkNVx1MDVlOFx1MDVlOCwgXHUwNWQ0XHUwNWU5XHUw
NWVhXHUwNWU3IFx1MDVkNFx1MDVlYVx1MDVlOFx1MDVkMFx1MDVkNVx1MDVlYSBcdTA1ZDEtQkIs
IFx1MDVkNVx1MDVkMFx1MDVkYyBcdTA1ZWFcdTA1ZDNcdTA1ZDFcdTA1ZTggXHUwNWQxXHUwNWQ2
XHUwNWRlXHUwNWRmIFx1MDVkNFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkOFx1MDVkNC4iLA0KICAg
ICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0NCiAgICAgIF0sDQogICAgICAiZWFjaCI6
IFsNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVkNlx1MDVlMFx1MDVk
NCBcdTA1ZDFcdTA1ZTZcdTA1ZTJcdTA1ZDMgXHUwNWQ0XHUwNWQ2XHUwNWQ0OiB7dmFsdWV9LiIs
DQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAg
ICAgICJ0ZXh0IjogIlx1MDVkMVx1MDVlNlx1MDVlMlx1MDVkMyBcIlVTQlwiIFx1MDVkMVx1MDVk
Y1x1MDVkMVx1MDVkMzogXHUwNWRiXHUwNWQxXHUwNWQ0IFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1
ZTFcdTA1ZTRcdTA1ZTcgXHUwNWQ1XHUwNWUwXHUwNWVhXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1
ZDRcdTA1ZDdcdTA1ZDVcdTA1ZDhcdTA1ZDlcdTA1ZGQgXHUwNWRlLUJBVCsgXHUwNWQ1LUJBVFx1
MjIxMi4gXHUwNWQxXHUwNWU2XHUwNWUyXHUwNWQzIFwiXHUwNWUxXHUwNWQ1XHUwNWRjXHUwNWRj
XHUwNWQ0XCIgXHUwNWQzXHUwNWRjXHUwNWQyLiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCIN
CiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkMVx1MDVlNlx1
MDVlMlx1MDVkMyBcIlVTQlwiIFx1MDVkMVx1MDVkY1x1MDVkMVx1MDVkMzogXHUwNWQ3XHUwNWQx
XHUwNWU4IFx1MDVkMFx1MDVlYSB7bWljfSBcdTA1ZDFcdTA1ZGJcdTA1ZDFcdTA1ZGMgVVNCIFx1
MDVlOFx1MDVkMlx1MDVkOVx1MDVkYyBcdTA1ZDNcdTA1ZThcdTA1ZGEgXHUwNWRlXHUwNWQzIFx1
MDVkNC1VU0IgXHUwNWRjXHUwNWRlXHUwNWQ4XHUwNWUyXHUwNWRmIFx1MDVkMFx1MDVkNSBcdTA1
ZGMtQkIuIFx1MDVkMVx1MDVlNlx1MDVlMlx1MDVkMyBcIlx1MDVlMVx1MDVkNVx1MDVkY1x1MDVk
Y1x1MDVkNFwiIFx1MDVkNVx1MDVkM1x1MDVkMCBcdTA1ZTlcdTA1ZDBcdTA1ZDlcdTA1ZGYgXHUw
NWRiXHUwNWQxXHUwNWRjIFVTQi4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAg
IH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZGVcdTA1ZWFcdTA1
ZGYgXHUwNWU5LXtkb25nbGV9IFx1MDVkOVx1MDVlOVx1MDVkZVx1MDVlMiBcdTA1ZDBcdTA1ZWEg
e21pY30uIiwNCiAgICAgICAgICAid2FpdCI6ICJtaWNfbGluayINCiAgICAgICAgfSwNCiAgICAg
ICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkMVx1MDVkNlx1MDVkZVx1MDVkZiBcdTA1ZDRc
dTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDhcdTA1ZDQgXHUwNWU3XHUwNWU4XHUwNWQwIFx1MDVkNlx1
MDVlOFx1MDVkZDogXHUwNWRlXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUw
NWQ4XHUwNWU4IEEgXHUwNWQxXHUwNWU2XHUwNWUyXHUwNWQzIFwiXHUwNWUxXHUwNWQ1XHUwNWRj
XHUwNWRjXHUwNWQ0XCIsIFx1MDVkZVx1MDVkZVx1MDVkMyBcdTA1ZDQtVVNCIFx1MDVkMVx1MDVl
Nlx1MDVlMlx1MDVkMyBcIlVTQlwiLiBcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDMgbUEgXHUwNWQ1
XHUwNWRlXHUwNWVhXHUwNWQ3LiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAg
fQ0KICAgICAgXSwNCiAgICAgICJmaW5pc2giOiBbDQogICAgICAgIHsNCiAgICAgICAgICAidGV4
dCI6ICJcdTA1ZTBcdTA1ZWFcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkYlx1MDVkMVx1MDVkYyBc
dTA1ZDQtVVNCIFx1MDVkNFx1MDVlOFx1MDVkMlx1MDVkOVx1MDVkYyBcdTA1ZGUte21pY30uIiwN
CiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29mZiINCiAgICAgICAgfSwNCiAgICAgICAgew0K
ICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVkN1x1MDVkNlx1MDVlOCBcdTA1ZDBcdTA1ZWEg
XHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVkM1x1MDVlOFx1MDVkYSBcdTA1ZGVcdTA1ZDVc
dTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZDBcdTA1ZGMgQkFUKy9C
QVRcdTIyMTIgXHUwNWQ1XHUwNWQ0XHUwNWQzXHUwNWRjXHUwNWU3IFx1MDVkMFx1MDVkNVx1MDVl
YVx1MDVkNS4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0NCiAgICAgIF0s
DQogICAgICAibmVlZHNfZ2VhciI6ICJcdTA1ZGVcdTA1ZDMgVVNCIChVU0IgdGVzdGVyKSINCiAg
ICB9LA0KICAgIHsNCiAgICAgICJpZCI6ICJtMDEtc2VsZi1ub2lzZSIsDQogICAgICAic3RhZ2Ui
OiAyLA0KICAgICAgInRpdGxlIjogIlx1MDVlOFx1MDVlMlx1MDVlOSBcdTA1ZTJcdTA1ZTZcdTA1
ZGVcdTA1ZDkgXHUwNWU5XHUwNWRjIFx1MDVkNFx1MDVkZVx1MDVkOVx1MDVlN1x1MDVlOFx1MDVk
NVx1MDVlNFx1MDVkNVx1MDVkZiIsDQogICAgICAid2h5IjogIlx1MDVlOFx1MDVlNlx1MDVlNFx1
MDVlYSBcdTA1ZDRcdTA1ZThcdTA1ZTJcdTA1ZTkgXHUwNWU5XHUwNWRjIFx1MDVkNFx1MDVkZVx1
MDVkOVx1MDVlN1x1MDVlOFx1MDVkNVx1MDVlNFx1MDVkNVx1MDVkZiBcdTA1ZDFcdTA1ZDdcdTA1
ZDNcdTA1ZTggXHUwNWU5XHUwNWU3XHUwNWQ4LiBcdTA1ZDZcdTA1ZDQgXHUwNWQ0XHUwNWQyXHUw
NWQxXHUwNWQ1XHUwNWRjIFx1MDVkNFx1MDVlYVx1MDVkN1x1MDVlYVx1MDVkNVx1MDVkZiBcdTA1
ZGNcdTA1ZGJcdTA1ZGMgU05SIFx1MDVlOVx1MDVlMFx1MDVkZVx1MDVkM1x1MDVkNVx1MDVkMyBc
dTA1ZDBcdTA1ZDdcdTA1ZTggXHUwNWRiXHUwNWRhLiIsDQogICAgICAibW9kZSI6ICJ1c2IiLA0K
ICAgICAgInJlY29yZCI6IHRydWUsDQogICAgICAic2V0dGxlX3MiOiAyLA0KICAgICAgImdlYXIi
OiBbDQogICAgICAgICJcdTA1ZTFcdTA1ZTRcdTA1ZDVcdTA1ZDIgXHUwNWQwXHUwNWQ1IFx1MDVk
ZVx1MDVkMlx1MDVkMVx1MDVlYSINCiAgICAgIF0sDQogICAgICAic2V0dXAiOiBbDQogICAgICAg
ICJ7bWljfSBcdTA1ZDEtVVNCLCBcdTA1ZThcdTA1ZDNcdTA1ZDlcdTA1ZDUgXHUwNWRiXHUwNWQx
XHUwNWQ1XHUwNWQ5LCBcdTA1ZDdcdTA1ZDNcdTA1ZTggXHUwNWU5XHUwNWU3XHUwNWQ4LiINCiAg
ICAgIF0sDQogICAgICAicGFyYW1zIjogew0KICAgICAgICAibGluayI6ICJ1c2IiLA0KICAgICAg
ICAic3JjIjogIm1pYyIsDQogICAgICAgICJyYXRlIjogMTYwMDAsDQogICAgICAgICJjb2RlYyI6
ICJwY20xNiIsDQogICAgICAgICJmcmFtZV9tcyI6IDIwLA0KICAgICAgICAiZ2FpbiI6IDEyLA0K
ICAgICAgICAicmFkaW8iOiAwDQogICAgICB9LA0KICAgICAgInN3ZWVwIjogbnVsbCwNCiAgICAg
ICJzdGVwX3MiOiAxNSwNCiAgICAgICJzaWduYWwiOiAic2lsZW5jZSIsDQogICAgICAibWV0cmlj
cyI6IFsNCiAgICAgICAgImZsb29yX2RiZnMiLA0KICAgICAgICAibGV2ZWxfZGJmcyIsDQogICAg
ICAgICJwZWFrX2RiZnMiLA0KICAgICAgICAiZGMiDQogICAgICBdLA0KICAgICAgIm1hbnVhbCI6
IFsNCiAgICAgICAgIm5vdGVzIg0KICAgICAgXSwNCiAgICAgICJwcmVwIjogWw0KICAgICAgICB7
DQogICAgICAgICAgInRleHQiOiAiXHUwNWQ1XHUwNWQzXHUwNWQwIFx1MDVlOVx1MDVkNFx1MDVl
MVx1MDVlNFx1MDVlNyBcdTA1ZGVcdTA1ZDZcdTA1ZDlcdTA1ZGYgXHUwNWQwXHUwNWVhIHttaWN9
OiAzLjkwIFYsIFx1MDVkNFx1MDVkMlx1MDVkMVx1MDVkY1x1MDVkNCAwLjUwIEEsIFx1MDVkOVx1
MDVlNlx1MDVkOVx1MDVkMFx1MDVkNCBcdTA1ZDNcdTA1ZDVcdTA1ZGNcdTA1ZTdcdTA1ZWEsIFx1
MDVkN1x1MDVkNVx1MDVkOFx1MDVkOVx1MDVkZCBcdTA1ZTJcdTA1ZGMgQkFUKy9CQVRcdTIyMTIu
IiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0IiwNCiAgICAgICAgICAiY2FibGUiOiAiY3V0Ig0K
ICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWQ1XHUwNWQzXHUw
NWQwIFx1MDVlOVx1MDVkNFx1MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZDRcdTA1ZDdcdTA1ZWFcdTA1
ZDVcdTA1ZGEgXHUwNWRlXHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVkMFx1MDVlYSB7bWljfSBcdTA1
ZGMtQkIuIiwNCiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29uIiwNCiAgICAgICAgICAiY2Fi
bGUiOiAiY3V0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUw
NWQ3XHUwNWQxXHUwNWU4IFx1MDVkMFx1MDVlYSB7bWljfSBcdTA1ZDFcdTA1ZGJcdTA1ZDFcdTA1
ZGMgVVNCIFx1MDVkYy1CQi4iLA0KICAgICAgICAgICJ3YWl0IjogIm1pY191c2Jfb24iLA0KICAg
ICAgICAgICJjYWJsZSI6ICJyZWd1bGFyIg0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAg
ICAgInRleHQiOiAiXHUwNWQ0XHUwNWUwXHUwNWQ3IFx1MDVkMFx1MDVlYSB7bWljfSBcdTA1ZTJc
dTA1ZGMgXHUwNWUxXHUwNWU0XHUwNWQ1XHUwNWQyIFx1MDVkMFx1MDVkNSBcdTA1ZGVcdTA1ZDJc
dTA1ZDFcdTA1ZWEgXHUwNWRlXHUwNWU3XHUwNWQ1XHUwNWU0XHUwNWRjXHUwNWVhLCBcdTA1ZDdc
dTA1ZDVcdTA1ZTggXHUwNWQ0XHUwNWRlXHUwNWQ5XHUwNWU3XHUwNWU4XHUwNWQ1XHUwNWU0XHUw
NWQ1XHUwNWRmIFx1MDVkYlx1MDVkY1x1MDVlNFx1MDVkOSBcdTA1ZGVcdTA1ZTJcdTA1ZGNcdTA1
ZDQuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQog
ICAgICAgICAgInRleHQiOiAiXHUwNWRiXHUwNWQxXHUwNWQ0IFx1MDVkZVx1MDVkNlx1MDVkMlx1
MDVkZiBcdTA1ZDVcdTA1ZGVcdTA1ZDBcdTA1ZDVcdTA1ZDVcdTA1ZThcdTA1ZTgsIFx1MDVkNFx1
MDVlOVx1MDVlYVx1MDVlNyBcdTA1ZDRcdTA1ZWFcdTA1ZThcdTA1ZDBcdTA1ZDVcdTA1ZWEgXHUw
NWQxLUJCLCBcdTA1ZDVcdTA1ZDBcdTA1ZGMgXHUwNWVhXHUwNWQzXHUwNWQxXHUwNWU4IFx1MDVk
MVx1MDVkNlx1MDVkZVx1MDVkZiBcdTA1ZDRcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDhcdTA1ZDQu
IiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9DQogICAgICBdLA0KICAgICAg
ImVhY2giOiBbDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGNcdTA1ZDdcdTA1
ZTUgXCJcdTA1ZDRcdTA1ZDFcdTA1ZDBcIiBcdTA1ZDVcdTA1ZTlcdTA1ZGVcdTA1ZDVcdTA1ZTgg
XHUwNWUyXHUwNWRjIFx1MDVlOVx1MDVlN1x1MDVkOCAxNSBcdTA1ZTlcdTA1ZTBcdTA1ZDlcdTA1
ZDVcdTA1ZWEuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9DQogICAgICBd
LA0KICAgICAgImZpbmlzaCI6IFtdDQogICAgfSwNCiAgICB7DQogICAgICAiaWQiOiAibTAyLWdh
aW4tY2xpcHBpbmciLA0KICAgICAgInN0YWdlIjogMiwNCiAgICAgICJ0aXRsZSI6ICJcdTA1ZDRc
dTA1ZDJcdTA1ZDFcdTA1ZTggXHUwNWQzXHUwNWQ5XHUwNWQyXHUwNWQ5XHUwNWQ4XHUwNWRjXHUw
NWQ5LCBcdTA1ZThcdTA1ZDVcdTA1ZDVcdTA1ZDlcdTA1ZDQgXHUwNWQ1LURDIiwNCiAgICAgICJ3
aHkiOiAiXHUwNWRlXHUwNWQ1XHUwNWU2XHUwNWQwIFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZDRc
dTA1ZDJcdTA1ZDFcdTA1ZTggXHUwNWU5XHUwNWQxXHUwNWQ1IFx1MDVkNFx1MDVkOFx1MDVkNVx1
MDVkZiBcdTA1ZDdcdTA1ZDZcdTA1ZTcgXHUwNWQ1XHUwNWQxXHUwNWU4XHUwNWQ1XHUwNWU4IFx1
MDVkMVx1MDVkY1x1MDVkOSBcdTA1ZThcdTA1ZDVcdTA1ZDVcdTA1ZDlcdTA1ZDQuIFx1MDVlN1x1
MDVkNVx1MDVkMVx1MDVlMiBcdTA1ZDBcdTA1ZWEgXHUwNWUyXHUwNWU4XHUwNWRhIFx1MDVkNC1n
YWluIFx1MDVkY1x1MDVkYlx1MDVkYyBcdTA1ZTlcdTA1ZDBcdTA1ZTggXHUwNWQ0XHUwNWQxXHUw
NWQzXHUwNWQ5XHUwNWU3XHUwNWQ1XHUwNWVhLiIsDQogICAgICAibW9kZSI6ICJ1c2IiLA0KICAg
ICAgInJlY29yZCI6IHRydWUsDQogICAgICAic2V0dGxlX3MiOiAyLA0KICAgICAgImdlYXIiOiBb
DQogICAgICAgICJcdTA1ZThcdTA1ZGVcdTA1ZTdcdTA1ZDVcdTA1ZGMgXHUwNWU5XHUwNWRjIEJC
IiwNCiAgICAgICAgIlx1MDVlMVx1MDVlOFx1MDVkMlx1MDVkYyINCiAgICAgIF0sDQogICAgICAi
c2V0dXAiOiBbDQogICAgICAgICJ7bWljfSBcdTA1ZDEtVVNCLCAzMCBcdTA1ZTFcIlx1MDVkZSBc
dTA1ZGVcdTA1ZDVcdTA1ZGMgXHUwNWQ0XHUwNWU4XHUwNWRlXHUwNWU3XHUwNWQ1XHUwNWRjIFx1
MDVlOVx1MDVkYyBCQi4iDQogICAgICBdLA0KICAgICAgInBhcmFtcyI6IHsNCiAgICAgICAgImxp
bmsiOiAidXNiIiwNCiAgICAgICAgInNyYyI6ICJtaWMiLA0KICAgICAgICAicmF0ZSI6IDE2MDAw
LA0KICAgICAgICAiY29kZWMiOiAicGNtMTYiLA0KICAgICAgICAiZnJhbWVfbXMiOiAyMCwNCiAg
ICAgICAgInJhZGlvIjogMA0KICAgICAgfSwNCiAgICAgICJzd2VlcCI6IHsNCiAgICAgICAgImtl
eSI6ICJnYWluIiwNCiAgICAgICAgInZhbHVlcyI6IFsNCiAgICAgICAgICAwLA0KICAgICAgICAg
IDYsDQogICAgICAgICAgMTIsDQogICAgICAgICAgMTgsDQogICAgICAgICAgMjQsDQogICAgICAg
ICAgMzANCiAgICAgICAgXQ0KICAgICAgfSwNCiAgICAgICJzdGVwX3MiOiA4LA0KICAgICAgInNp
Z25hbCI6ICJ0b25lMWsiLA0KICAgICAgIm1ldHJpY3MiOiBbDQogICAgICAgICJsZXZlbF9kYmZz
IiwNCiAgICAgICAgInBlYWtfZGJmcyIsDQogICAgICAgICJjbGlwIiwNCiAgICAgICAgInNucl9k
YiIsDQogICAgICAgICJ0aGRfcGN0IiwNCiAgICAgICAgImRjIg0KICAgICAgXSwNCiAgICAgICJt
YW51YWwiOiBbDQogICAgICAgICJyYXRpbmciLA0KICAgICAgICAibm90ZXMiDQogICAgICBdLA0K
ICAgICAgInByZXAiOiBbDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDVcdTA1
ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVkZVx1MDVkNlx1MDVk
OVx1MDVkZiBcdTA1ZDBcdTA1ZWEge21pY306IDMuOTAgViwgXHUwNWQ0XHUwNWQyXHUwNWQxXHUw
NWRjXHUwNWQ0IDAuNTAgQSwgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWQ0IFx1MDVkM1x1
MDVkNVx1MDVkY1x1MDVlN1x1MDVlYSwgXHUwNWQ3XHUwNWQ1XHUwNWQ4XHUwNWQ5XHUwNWRkIFx1
MDVlMlx1MDVkYyBCQVQrL0JBVFx1MjIxMi4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiLA0K
ICAgICAgICAgICJjYWJsZSI6ICJjdXQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAg
ICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWRiXHUwNWQxXHUw
NWRjIFx1MDVkNFx1MDVkN1x1MDVlYVx1MDVkNVx1MDVkYSBcdTA1ZGVcdTA1ZDdcdTA1ZDFcdTA1
ZTggXHUwNWQwXHUwNWVhIHttaWN9IFx1MDVkYy1CQi4iLA0KICAgICAgICAgICJ3YWl0IjogIm1p
Y191c2Jfb24iLA0KICAgICAgICAgICJjYWJsZSI6ICJjdXQiDQogICAgICAgIH0sDQogICAgICAg
IHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDFcdTA1ZTggXHUwNWQwXHUwNWVhIHtt
aWN9IFx1MDVkMVx1MDVkYlx1MDVkMVx1MDVkYyBVU0IgXHUwNWRjLUJCLiIsDQogICAgICAgICAg
IndhaXQiOiAibWljX3VzYl9vbiIsDQogICAgICAgICAgImNhYmxlIjogInJlZ3VsYXIiDQogICAg
ICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZTBcdTA1ZDcg
XHUwNWQwXHUwNWVhIHttaWN9IDMwIFx1MDVlMVwiXHUwNWRlIFx1MDVkZVx1MDVkNVx1MDVkYyBc
dTA1ZDRcdTA1ZThcdTA1ZGVcdTA1ZTdcdTA1ZDVcdTA1ZGMgXHUwNWU5XHUwNWRjIEJCLCBcdTA1
ZDdcdTA1ZDVcdTA1ZTggXHUwNWQ0XHUwNWRlXHUwNWQ5XHUwNWU3XHUwNWU4XHUwNWQ1XHUwNWU0
XHUwNWQ1XHUwNWRmIFx1MDVlNFx1MDVkNVx1MDVlMFx1MDVkNCBcdTA1ZGNcdTA1ZThcdTA1ZGVc
dTA1ZTdcdTA1ZDVcdTA1ZGMuIFx1MDVlMlx1MDVkNVx1MDVlNlx1MDVkZVx1MDVlYSBCQiBcdTA1
ZTJcdTA1ZGMgNTAlLCBcdTA1ZDVcdTA1ZDBcdTA1ZGMgXHUwNWVhXHUwNWU5XHUwNWUwXHUwNWQ0
IFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNCBcdTA1ZTJcdTA1ZDMgXHUwNWUxXHUwNWQ1XHUwNWUz
IFx1MDVkNFx1MDVkMVx1MDVkM1x1MDVkOVx1MDVlN1x1MDVkNC4iLA0KICAgICAgICAgICJ3YWl0
IjogIm5leHQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1
ZGVcdTA1ZTJcdTA1ZGJcdTA1ZTlcdTA1ZDlcdTA1ZDUgXHUwNWQwXHUwNWRjIFx1MDVlYVx1MDVk
Nlx1MDVkOVx1MDVkNiBcdTA1ZDNcdTA1ZDFcdTA1ZTggXHUwNWUyXHUwNWQzIFx1MDVlMVx1MDVk
NVx1MDVlMyBcdTA1ZDRcdTA1ZDFcdTA1ZDNcdTA1ZDlcdTA1ZTdcdTA1ZDQuIFx1MDVkY1x1MDVk
N1x1MDVlNSBcIlx1MDVkNFx1MDVkMVx1MDVkMFwiLiIsDQogICAgICAgICAgIndhaXQiOiAibmV4
dCINCiAgICAgICAgfQ0KICAgICAgXSwNCiAgICAgICJmaW5pc2giOiBbXQ0KICAgIH0sDQogICAg
ew0KICAgICAgImlkIjogIm0wMy1tYXgtbGV2ZWwiLA0KICAgICAgInN0YWdlIjogMiwNCiAgICAg
ICJ0aXRsZSI6ICJcdTA1ZThcdTA1ZGVcdTA1ZDQgXHUwNWRlXHUwNWU3XHUwNWUxXHUwNWQ5XHUw
NWRlXHUwNWRjXHUwNWQ5XHUwNWVhIFx1MDVkY1x1MDVlNFx1MDVlMFx1MDVkOSBcdTA1ZTJcdTA1
ZDlcdTA1ZDVcdTA1ZDVcdTA1ZWEiLA0KICAgICAgIndoeSI6ICJcdTA1ZGJcdTA1ZGVcdTA1ZDQg
XHUwNWU3XHUwNWU4XHUwNWQ1XHUwNWQxIFx1MDVkNVx1MDVkN1x1MDVkNlx1MDVlNyBcdTA1ZDBc
dTA1ZTRcdTA1ZTlcdTA1ZTggXHUwNWRjXHUwNWQ0XHUwNWU5XHUwNWRlXHUwNWQ5XHUwNWUyIFx1
MDVkY1x1MDVkZVx1MDVkOVx1MDVlN1x1MDVlOFx1MDVkNVx1MDVlNFx1MDVkNVx1MDVkZiBcdTA1
ZDFcdTA1ZDRcdTA1ZDJcdTA1ZDFcdTA1ZTggMCBcdTA1ZGNcdTA1ZTRcdTA1ZTBcdTA1ZDkgXHUw
NWU5XHUwNWQ0XHUwNWQ1XHUwNWQwIFx1MDVkZVx1MDVlYVx1MDVlMlx1MDVkNVx1MDVkNVx1MDVl
YS4gXHUwNWU3XHUwNWQ1XHUwNWQxXHUwNWUyIFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZGVcdTA1
ZThcdTA1ZDdcdTA1ZTcgXHUwNWQ0XHUwNWRlXHUwNWQ5XHUwNWUwXHUwNWQ5XHUwNWRlXHUwNWRj
XHUwNWQ5IFx1MDVkZVx1MDVkNFx1MDVlNFx1MDVkNC4iLA0KICAgICAgIm1vZGUiOiAidXNiIiwN
CiAgICAgICJyZWNvcmQiOiB0cnVlLA0KICAgICAgInNldHRsZV9zIjogMiwNCiAgICAgICJnZWFy
IjogWw0KICAgICAgICAiXHUwNWU4XHUwNWRlXHUwNWU3XHUwNWQ1XHUwNWRjIFx1MDVlOVx1MDVk
YyBCQiIsDQogICAgICAgICJcdTA1ZTFcdTA1ZThcdTA1ZDJcdTA1ZGMiDQogICAgICBdLA0KICAg
ICAgInNldHVwIjogWw0KICAgICAgICAie21pY30gXHUwNWQxLVVTQiwgZ2FpbiAwLCBcdTA1ZDRc
dTA1ZThcdTA1ZGVcdTA1ZTdcdTA1ZDVcdTA1ZGMgXHUwNWU5XHUwNWRjIEJCIFx1MDVkMVx1MDVl
Mlx1MDVkNVx1MDVlNlx1MDVkZVx1MDVkNCBcdTA1ZTdcdTA1ZDFcdTA1ZDVcdTA1ZTJcdTA1ZDQu
Ig0KICAgICAgXSwNCiAgICAgICJwYXJhbXMiOiB7DQogICAgICAgICJsaW5rIjogInVzYiIsDQog
ICAgICAgICJzcmMiOiAibWljIiwNCiAgICAgICAgInJhdGUiOiAxNjAwMCwNCiAgICAgICAgImNv
ZGVjIjogInBjbTE2IiwNCiAgICAgICAgImdhaW4iOiAwLA0KICAgICAgICAicmFkaW8iOiAwDQog
ICAgICB9LA0KICAgICAgInN3ZWVwIjogbnVsbCwNCiAgICAgICJtYW51YWxfc3dlZXAiOiB7DQog
ICAgICAgICJmaWVsZCI6ICJkaXN0YW5jZV9tIiwNCiAgICAgICAgInZhbHVlcyI6IFsNCiAgICAg
ICAgICAwLjUsDQogICAgICAgICAgMC4yLA0KICAgICAgICAgIDAuMSwNCiAgICAgICAgICAwLjA1
DQogICAgICAgIF0NCiAgICAgIH0sDQogICAgICAic3RlcF9zIjogNiwNCiAgICAgICJzaWduYWwi
OiAidG9uZTFrIiwNCiAgICAgICJtZXRyaWNzIjogWw0KICAgICAgICAibGV2ZWxfZGJmcyIsDQog
ICAgICAgICJwZWFrX2RiZnMiLA0KICAgICAgICAiY2xpcCIsDQogICAgICAgICJ0aGRfcGN0Ig0K
ICAgICAgXSwNCiAgICAgICJtYW51YWwiOiBbDQogICAgICAgICJkaXN0YW5jZV9tIiwNCiAgICAg
ICAgIm5vdGVzIg0KICAgICAgXSwNCiAgICAgICJwcmVwIjogWw0KICAgICAgICB7DQogICAgICAg
ICAgInRleHQiOiAiXHUwNWQ1XHUwNWQzXHUwNWQwIFx1MDVlOVx1MDVkNFx1MDVlMVx1MDVlNFx1
MDVlNyBcdTA1ZGVcdTA1ZDZcdTA1ZDlcdTA1ZGYgXHUwNWQwXHUwNWVhIHttaWN9OiAzLjkwIFYs
IFx1MDVkNFx1MDVkMlx1MDVkMVx1MDVkY1x1MDVkNCAwLjUwIEEsIFx1MDVkOVx1MDVlNlx1MDVk
OVx1MDVkMFx1MDVkNCBcdTA1ZDNcdTA1ZDVcdTA1ZGNcdTA1ZTdcdTA1ZWEsIFx1MDVkN1x1MDVk
NVx1MDVkOFx1MDVkOVx1MDVkZCBcdTA1ZTJcdTA1ZGMgQkFUKy9CQVRcdTIyMTIuIiwNCiAgICAg
ICAgICAid2FpdCI6ICJuZXh0IiwNCiAgICAgICAgICAiY2FibGUiOiAiY3V0Ig0KICAgICAgICB9
LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWQ1XHUwNWQzXHUwNWQwIFx1MDVl
OVx1MDVkNFx1MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZDRcdTA1ZDdcdTA1ZWFcdTA1ZDVcdTA1ZGEg
XHUwNWRlXHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVkMFx1MDVlYSB7bWljfSBcdTA1ZGMtQkIuIiwN
CiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29uIiwNCiAgICAgICAgICAiY2FibGUiOiAiY3V0
Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQx
XHUwNWU4IFx1MDVkMFx1MDVlYSB7bWljfSBcdTA1ZDFcdTA1ZGJcdTA1ZDFcdTA1ZGMgVVNCIFx1
MDVkYy1CQi4iLA0KICAgICAgICAgICJ3YWl0IjogIm1pY191c2Jfb24iLA0KICAgICAgICAgICJj
YWJsZSI6ICJyZWd1bGFyIg0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQi
OiAiXHUwNWUyXHUwNWQ1XHUwNWU2XHUwNWRlXHUwNWVhIEJCIFx1MDVlMlx1MDVkYyA4MCUsIFx1
MDVkNVx1MDVkMFx1MDVkYyBcdTA1ZWFcdTA1ZTlcdTA1ZTBcdTA1ZDQgXHUwNWQwXHUwNWQ1XHUw
NWVhXHUwNWQ0IFx1MDVlMlx1MDVkMyBcdTA1ZTFcdTA1ZDVcdTA1ZTMgXHUwNWQ0XHUwNWQxXHUw
NWQzXHUwNWQ5XHUwNWU3XHUwNWQ0LiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAg
ICAgfQ0KICAgICAgXSwNCiAgICAgICJlYWNoIjogWw0KICAgICAgICB7DQogICAgICAgICAgInRl
eHQiOiAiXHUwNWQ0XHUwNWUwXHUwNWQ3IFx1MDVkMFx1MDVlYSBcdTA1ZDdcdTA1ZDVcdTA1ZTgg
XHUwNWQ0XHUwNWRlXHUwNWQ5XHUwNWU3XHUwNWU4XHUwNWQ1XHUwNWU0XHUwNWQ1XHUwNWRmIFx1
MDVlOVx1MDVkYyB7bWljfSB7dmFsdWV9IFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZGVcdTA1ZDRc
dTA1ZThcdTA1ZGVcdTA1ZTdcdTA1ZDVcdTA1ZGMgXHUwNWU5XHUwNWRjIEJCLCBcdTA1ZTRcdTA1
ZDVcdTA1ZTBcdTA1ZDQgXHUwNWQwXHUwNWRjXHUwNWQ5XHUwNWQ1LiBcdTA1ZGVcdTA1ZDNcdTA1
ZDVcdTA1ZDMgXHUwNWQxXHUwNWUxXHUwNWU4XHUwNWQyXHUwNWRjLiIsDQogICAgICAgICAgIndh
aXQiOiAibmV4dCINCiAgICAgICAgfQ0KICAgICAgXSwNCiAgICAgICJmaW5pc2giOiBbXQ0KICAg
IH0sDQogICAgew0KICAgICAgImlkIjogIm0wNC1mcmVxLXJlc3BvbnNlIiwNCiAgICAgICJzdGFn
ZSI6IDIsDQogICAgICAidGl0bGUiOiAiXHUwNWVhXHUwNWQyXHUwNWQ1XHUwNWQxXHUwNWVhIFx1
MDVlYVx1MDVkM1x1MDVlOCAoMTAwIEh6IFx1MDVlMlx1MDVkMyA4IGtIeikiLA0KICAgICAgIndo
eSI6ICJcdTA1ZDBcdTA1ZDlcdTA1ZGEgXHUwNWQ0XHUwNWRlXHUwNWQ5XHUwNWU3XHUwNWU4XHUw
NWQ1XHUwNWU0XHUwNWQ1XHUwNWRmIFx1MDVkNVx1MDVkNFx1MDVkZVx1MDVlMVx1MDVlMFx1MDVk
ZiBcdTA1ZGVcdTA1ZTJcdTA1ZTZcdTA1ZDFcdTA1ZDlcdTA1ZGQgXHUwNWQwXHUwNWVhIFx1MDVk
NFx1MDVlNlx1MDVkY1x1MDVkOVx1MDVkYy4gXHUwNWQ0XHUwNWU5XHUwNWQ1XHUwNWQ1XHUwNWQw
XHUwNWVhXHUwNWQ5IFx1MDVkMVx1MDVkOVx1MDVkZiBcdTA1ZGNcdTA1ZDVcdTA1ZDdcdTA1ZDVc
dTA1ZWEgXHUwNWQ1XHUwNWQ0XHUwNWQyXHUwNWQzXHUwNWU4XHUwNWQ1XHUwNWVhIChcdTA1ZDBc
dTA1ZDVcdTA1ZWFcdTA1ZDUgXHUwNWU4XHUwNWRlXHUwNWU3XHUwNWQ1XHUwNWRjKSwgXHUwNWRj
XHUwNWQwIFx1MDVkZVx1MDVkM1x1MDVkOVx1MDVkM1x1MDVkNCBcdTA1ZGVcdTA1ZDVcdTA1ZDdc
dTA1ZGNcdTA1ZDhcdTA1ZWEuIiwNCiAgICAgICJtb2RlIjogInVzYiIsDQogICAgICAicmVjb3Jk
IjogdHJ1ZSwNCiAgICAgICJzZXR0bGVfcyI6IDIsDQogICAgICAiZ2VhciI6IFsNCiAgICAgICAg
Ilx1MDVlOFx1MDVkZVx1MDVlN1x1MDVkNVx1MDVkYyBcdTA1ZTlcdTA1ZGMgQkIiLA0KICAgICAg
ICAiXHUwNWUxXHUwNWU4XHUwNWQyXHUwNWRjIg0KICAgICAgXSwNCiAgICAgICJzZXR1cCI6IFsN
CiAgICAgICAgInttaWN9IFx1MDVkMS1VU0IsIFx1MDVlN1x1MDVlNlx1MDVkMSA0NDEwMCwgMzAg
XHUwNWUxXCJcdTA1ZGUgXHUwNWRlXHUwNWQ0XHUwNWU4XHUwNWRlXHUwNWU3XHUwNWQ1XHUwNWRj
IFx1MDVlOVx1MDVkYyBCQi4iDQogICAgICBdLA0KICAgICAgInBhcmFtcyI6IHsNCiAgICAgICAg
ImxpbmsiOiAidXNiIiwNCiAgICAgICAgInNyYyI6ICJtaWMiLA0KICAgICAgICAicmF0ZSI6IDQ0
MTAwLA0KICAgICAgICAiY29kZWMiOiAicGNtMTYiLA0KICAgICAgICAiZ2FpbiI6IDEyLA0KICAg
ICAgICAicmFkaW8iOiAwDQogICAgICB9LA0KICAgICAgInN3ZWVwIjogbnVsbCwNCiAgICAgICJz
dGVwX3MiOiA4LA0KICAgICAgInNpZ25hbCI6ICJzd2VlcCIsDQogICAgICAibWV0cmljcyI6IFsN
CiAgICAgICAgImZyIiwNCiAgICAgICAgImxldmVsX2RiZnMiDQogICAgICBdLA0KICAgICAgIm1h
bnVhbCI6IFsNCiAgICAgICAgIm5vdGVzIg0KICAgICAgXSwNCiAgICAgICJwcmVwIjogWw0KICAg
ICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWQ1XHUwNWQzXHUwNWQwIFx1MDVlOVx1MDVk
NFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZGVcdTA1ZDZcdTA1ZDlcdTA1ZGYgXHUwNWQwXHUwNWVh
IHttaWN9OiAzLjkwIFYsIFx1MDVkNFx1MDVkMlx1MDVkMVx1MDVkY1x1MDVkNCAwLjUwIEEsIFx1
MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVkNCBcdTA1ZDNcdTA1ZDVcdTA1ZGNcdTA1ZTdcdTA1
ZWEsIFx1MDVkN1x1MDVkNVx1MDVkOFx1MDVkOVx1MDVkZCBcdTA1ZTJcdTA1ZGMgQkFUKy9CQVRc
dTIyMTIuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0IiwNCiAgICAgICAgICAiY2FibGUiOiAi
Y3V0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWQ1XHUw
NWQzXHUwNWQwIFx1MDVlOVx1MDVkNFx1MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZDRcdTA1ZDdcdTA1
ZWFcdTA1ZDVcdTA1ZGEgXHUwNWRlXHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVkMFx1MDVlYSB7bWlj
fSBcdTA1ZGMtQkIuIiwNCiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29uIiwNCiAgICAgICAg
ICAiY2FibGUiOiAiY3V0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQi
OiAiXHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVkMFx1MDVlYSB7bWljfSBcdTA1ZDFcdTA1ZGJcdTA1
ZDFcdTA1ZGMgVVNCIFx1MDVkYy1CQi4iLA0KICAgICAgICAgICJ3YWl0IjogIm1pY191c2Jfb24i
LA0KICAgICAgICAgICJjYWJsZSI6ICJyZWd1bGFyIg0KICAgICAgICB9LA0KICAgICAgICB7DQog
ICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWUwXHUwNWQ3IFx1MDVkMFx1MDVlYSB7bWljfSAz
MCBcdTA1ZTFcIlx1MDVkZSBcdTA1ZGVcdTA1ZDVcdTA1ZGMgXHUwNWQ0XHUwNWU4XHUwNWRlXHUw
NWU3XHUwNWQ1XHUwNWRjIFx1MDVlOVx1MDVkYyBCQiwgXHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVk
NFx1MDVkZVx1MDVkOVx1MDVlN1x1MDVlOFx1MDVkNVx1MDVlNFx1MDVkNVx1MDVkZiBcdTA1ZTRc
dTA1ZDVcdTA1ZTBcdTA1ZDQgXHUwNWRjXHUwNWU4XHUwNWRlXHUwNWU3XHUwNWQ1XHUwNWRjLiBc
dTA1ZTJcdTA1ZDVcdTA1ZTZcdTA1ZGVcdTA1ZWEgQkIgXHUwNWUyXHUwNWRjIDUwJSwgXHUwNWQ1
XHUwNWQwXHUwNWRjIFx1MDVlYVx1MDVlOVx1MDVlMFx1MDVkNCBcdTA1ZDBcdTA1ZDVcdTA1ZWFc
dTA1ZDQgXHUwNWUyXHUwNWQzIFx1MDVlMVx1MDVkNVx1MDVlMyBcdTA1ZDRcdTA1ZDFcdTA1ZDNc
dTA1ZDlcdTA1ZTdcdTA1ZDQuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9
LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWRlXHUwNWUyXHUwNWRiXHUwNWU5
XHUwNWQ5XHUwNWQ1IFx1MDVkMFx1MDVkYyBcdTA1ZWFcdTA1ZDZcdTA1ZDlcdTA1ZDYgXHUwNWQz
XHUwNWQxXHUwNWU4IFx1MDVlMlx1MDVkMyBcdTA1ZTFcdTA1ZDVcdTA1ZTMgXHUwNWQ0XHUwNWQx
XHUwNWQzXHUwNWQ5XHUwNWU3XHUwNWQ0LiBcdTA1ZGNcdTA1ZDdcdTA1ZTUgXCJcdTA1ZDRcdTA1
ZDFcdTA1ZDBcIi4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0NCiAgICAg
IF0sDQogICAgICAiZmluaXNoIjogW10NCiAgICB9LA0KICAgIHsNCiAgICAgICJpZCI6ICJtMDUt
bWljLW9yaWVudGF0aW9uIiwNCiAgICAgICJzdGFnZSI6IDIsDQogICAgICAidGl0bGUiOiAiXHUw
NWRiXHUwNWQ5XHUwNWQ1XHUwNWQ1XHUwNWRmIFx1MDVkNFx1MDVkZVx1MDVkOVx1MDVlN1x1MDVl
OFx1MDVkNVx1MDVlNFx1MDVkNVx1MDVkZiBcdTA1ZGVcdTA1ZDVcdTA1ZGMgXHUwNWQ0XHUwNWRl
XHUwNWU3XHUwNWQ1XHUwNWU4IiwNCiAgICAgICJ3aHkiOiAiXHUwNWQ0XHUwNWRlXHUwNWQ5XHUw
NWU3XHUwNWU4XHUwNWQ1XHUwNWU0XHUwNWQ1XHUwNWRmIFx1MDVkNFx1MDVkNVx1MDVkMCBcdTA1
ZDdcdTA1ZDVcdTA1ZTggXHUwNWQxXHUwNWU2XHUwNWQzIFx1MDVkMFx1MDVkN1x1MDVkMyBcdTA1
ZTlcdTA1ZGMgXHUwNWQ0XHUwNWRjXHUwNWQ1XHUwNWQ3LiBcdTA1ZGVcdTA1ZDVcdTA1ZDNcdTA1
ZDMgXHUwNWRiXHUwNWRlXHUwNWQ0IFx1MDVlOFx1MDVkZVx1MDVkNCBcdTA1ZDVcdTA1ZDJcdTA1
ZDVcdTA1ZDVcdTA1ZGYgXHUwNWQwXHUwNWQ1XHUwNWQxXHUwNWQzXHUwNWQ5XHUwNWRkIFx1MDVk
Ylx1MDVlOVx1MDVkNFx1MDVkNVx1MDVkMCBcdTA1ZTRcdTA1ZDVcdTA1ZTBcdTA1ZDQgXHUwNWQ0
XHUwNWU2XHUwNWQ5XHUwNWQzXHUwNWQ0IFx1MDVkMFx1MDVkNSBcdTA1ZDBcdTA1ZDdcdTA1ZDVc
dTA1ZThcdTA1ZDQsIFx1MDVkYlx1MDVkZVx1MDVkNSBcdTA1ZDFcdTA1ZGJcdTA1ZDlcdTA1ZTEu
IiwNCiAgICAgICJtb2RlIjogInVzYiIsDQogICAgICAicmVjb3JkIjogdHJ1ZSwNCiAgICAgICJz
ZXR0bGVfcyI6IDIsDQogICAgICAiZ2VhciI6IFsNCiAgICAgICAgIlx1MDVlOFx1MDVkZVx1MDVl
N1x1MDVkNVx1MDVkYyBcdTA1ZTlcdTA1ZGMgQkIiLA0KICAgICAgICAiXHUwNWUxXHUwNWU4XHUw
NWQyXHUwNWRjIg0KICAgICAgXSwNCiAgICAgICJzZXR1cCI6IFsNCiAgICAgICAgInttaWN9IFx1
MDVkMS1VU0IsIDUwIFx1MDVlMVwiXHUwNWRlIFx1MDVkZVx1MDVkNFx1MDVlOFx1MDVkZVx1MDVl
N1x1MDVkNVx1MDVkYyBcdTA1ZTlcdTA1ZGMgQkIuIg0KICAgICAgXSwNCiAgICAgICJwYXJhbXMi
OiB7DQogICAgICAgICJsaW5rIjogInVzYiIsDQogICAgICAgICJzcmMiOiAibWljIiwNCiAgICAg
ICAgInJhdGUiOiAxNjAwMCwNCiAgICAgICAgImNvZGVjIjogInBjbTE2IiwNCiAgICAgICAgImdh
aW4iOiAxMiwNCiAgICAgICAgInJhZGlvIjogMA0KICAgICAgfSwNCiAgICAgICJzd2VlcCI6IG51
bGwsDQogICAgICAibWFudWFsX3N3ZWVwIjogew0KICAgICAgICAiZmllbGQiOiAibm90ZXMiLA0K
ICAgICAgICAidmFsdWVzIjogWw0KICAgICAgICAgICIwXHUwMGIwIiwNCiAgICAgICAgICAiOTBc
dTAwYjAiLA0KICAgICAgICAgICIxODBcdTAwYjAiDQogICAgICAgIF0NCiAgICAgIH0sDQogICAg
ICAic3RlcF9zIjogOCwNCiAgICAgICJzaWduYWwiOiAic3dlZXAiLA0KICAgICAgIm1ldHJpY3Mi
OiBbDQogICAgICAgICJsZXZlbF9kYmZzIiwNCiAgICAgICAgImZyIiwNCiAgICAgICAgInNucl9k
YiINCiAgICAgIF0sDQogICAgICAibWFudWFsIjogWw0KICAgICAgICAibm90ZXMiDQogICAgICBd
LA0KICAgICAgInByZXAiOiBbDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDVc
dTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVkZVx1MDVkNlx1
MDVkOVx1MDVkZiBcdTA1ZDBcdTA1ZWEge21pY306IDMuOTAgViwgXHUwNWQ0XHUwNWQyXHUwNWQx
XHUwNWRjXHUwNWQ0IDAuNTAgQSwgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWQ0IFx1MDVk
M1x1MDVkNVx1MDVkY1x1MDVlN1x1MDVlYSwgXHUwNWQ3XHUwNWQ1XHUwNWQ4XHUwNWQ5XHUwNWRk
IFx1MDVlMlx1MDVkYyBCQVQrL0JBVFx1MjIxMi4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQi
LA0KICAgICAgICAgICJjYWJsZSI6ICJjdXQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAg
ICAgICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWRiXHUwNWQx
XHUwNWRjIFx1MDVkNFx1MDVkN1x1MDVlYVx1MDVkNVx1MDVkYSBcdTA1ZGVcdTA1ZDdcdTA1ZDFc
dTA1ZTggXHUwNWQwXHUwNWVhIHttaWN9IFx1MDVkYy1CQi4iLA0KICAgICAgICAgICJ3YWl0Ijog
Im1pY191c2Jfb24iLA0KICAgICAgICAgICJjYWJsZSI6ICJjdXQiDQogICAgICAgIH0sDQogICAg
ICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDFcdTA1ZTggXHUwNWQwXHUwNWVh
IHttaWN9IFx1MDVkMVx1MDVkYlx1MDVkMVx1MDVkYyBVU0IgXHUwNWRjLUJCLiIsDQogICAgICAg
ICAgIndhaXQiOiAibWljX3VzYl9vbiIsDQogICAgICAgICAgImNhYmxlIjogInJlZ3VsYXIiDQog
ICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZTBcdTA1
ZDcgXHUwNWQwXHUwNWVhIHttaWN9IDUwIFx1MDVlMVwiXHUwNWRlIFx1MDVkZVx1MDVkNVx1MDVk
YyBcdTA1ZDRcdTA1ZThcdTA1ZGVcdTA1ZTdcdTA1ZDVcdTA1ZGMgXHUwNWU5XHUwNWRjIEJCLCBc
dTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWQ0XHUwNWRlXHUwNWQ5XHUwNWU3XHUwNWU4XHUwNWQ1XHUw
NWU0XHUwNWQ1XHUwNWRmIFx1MDVlNFx1MDVkNVx1MDVlMFx1MDVkNCBcdTA1ZGNcdTA1ZThcdTA1
ZGVcdTA1ZTdcdTA1ZDVcdTA1ZGMuIFx1MDVlMlx1MDVkNVx1MDVlNlx1MDVkZVx1MDVlYSBCQiBc
dTA1ZTJcdTA1ZGMgNTAlLCBcdTA1ZDVcdTA1ZDBcdTA1ZGMgXHUwNWVhXHUwNWU5XHUwNWUwXHUw
NWQ0IFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNCBcdTA1ZTJcdTA1ZDMgXHUwNWUxXHUwNWQ1XHUw
NWUzIFx1MDVkNFx1MDVkMVx1MDVkM1x1MDVkOVx1MDVlN1x1MDVkNC4iLA0KICAgICAgICAgICJ3
YWl0IjogIm5leHQiDQogICAgICAgIH0NCiAgICAgIF0sDQogICAgICAiZWFjaCI6IFsNCiAgICAg
ICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVlMVx1MDVkNVx1MDVkMVx1MDVkMSBcdTA1ZDBc
dTA1ZWEge21pY30gXHUwNWQxXHUwNWRlXHUwNWU3XHUwNWQ1XHUwNWRkIFx1MDVkYy17dmFsdWV9
OiAwXHUwMGIwID0gXHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVkNFx1MDVkZVx1MDVkOVx1MDVlN1x1
MDVlOFx1MDVkNVx1MDVlNFx1MDVkNVx1MDVkZiBcdTA1ZGVcdTA1ZDVcdTA1ZGMgXHUwNWQ0XHUw
NWU4XHUwNWRlXHUwNWU3XHUwNWQ1XHUwNWRjLCA5MFx1MDBiMCA9IFx1MDVkNFx1MDVlNlx1MDVk
MywgMTgwXHUwMGIwID0gXHUwNWQ0XHUwNWQyXHUwNWQxIFx1MDVkY1x1MDVlOFx1MDVkZVx1MDVl
N1x1MDVkNVx1MDVkYy4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0NCiAg
ICAgIF0sDQogICAgICAiZmluaXNoIjogW10NCiAgICB9LA0KICAgIHsNCiAgICAgICJpZCI6ICJt
MDYtc3BlZWNoLTFtIiwNCiAgICAgICJzdGFnZSI6IDIsDQogICAgICAidGl0bGUiOiAiXHUwNWQz
XHUwNWQ5XHUwNWQxXHUwNWQ1XHUwNWU4IFx1MDVkZVx1MDVkZVx1MDVkOFx1MDVlODogXHUwNWQ0
XHUwNWQwXHUwNWQ2XHUwNWUwXHUwNWQ0IiwNCiAgICAgICJ3aHkiOiAiXHUwNWU2XHUwNWQ5XHUw
NWQ1XHUwNWRmIFx1MDVkMFx1MDVkNVx1MDVkNlx1MDVkZiBcdTA1ZGNcdTA1ZDNcdTA1ZDlcdTA1
ZDFcdTA1ZDVcdTA1ZTggXHUwNWQwXHUwNWRlXHUwNWQ5XHUwNWVhXHUwNWQ5IFx1MDVkMVx1MDVk
ZVx1MDVlOFx1MDVkN1x1MDVlNyBcdTA1ZTlcdTA1ZDlcdTA1ZGVcdTA1ZDVcdTA1ZTkgXHUwNWU4
XHUwNWQyXHUwNWQ5XHUwNWRjLiBcdTA1ZDRcdTA1ZGVcdTA1ZTFcdTA1ZTRcdTA1ZThcdTA1ZDlc
dTA1ZGQgXHUwNWRjXHUwNWQwIFx1MDVlYVx1MDVkNVx1MDVlNFx1MDVlMVx1MDVkOVx1MDVkZCBc
dTA1ZDRcdTA1ZGJcdTA1ZDVcdTA1ZGMuIiwNCiAgICAgICJtb2RlIjogInVzYiIsDQogICAgICAi
cmVjb3JkIjogdHJ1ZSwNCiAgICAgICJzZXR0bGVfcyI6IDIsDQogICAgICAiZ2VhciI6IFsNCiAg
ICAgICAgIlx1MDVlMVx1MDVlOFx1MDVkMlx1MDVkYyBcdTA1ZDBcdTA1ZDUgXHUwNWUxXHUwNWU4
XHUwNWQ4IFx1MDVkZVx1MDVkM1x1MDVkOVx1MDVkM1x1MDVkNCINCiAgICAgIF0sDQogICAgICAi
c2V0dXAiOiBbDQogICAgICAgICJ7bWljfSBcdTA1ZDEtVVNCLCBcdTA1ZDBcdTA1ZWFcdTA1ZDQg
XHUwNWRlXHUwNWQzXHUwNWQxXHUwNWU4IFx1MDVkZVx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZDBc
dTA1ZDdcdTA1ZDMuIg0KICAgICAgXSwNCiAgICAgICJwYXJhbXMiOiB7DQogICAgICAgICJsaW5r
IjogInVzYiIsDQogICAgICAgICJzcmMiOiAibWljIiwNCiAgICAgICAgInJhdGUiOiAxNjAwMCwN
CiAgICAgICAgImNvZGVjIjogInBjbTE2IiwNCiAgICAgICAgImdhaW4iOiAxMiwNCiAgICAgICAg
InJhZGlvIjogMA0KICAgICAgfSwNCiAgICAgICJzd2VlcCI6IG51bGwsDQogICAgICAic3RlcF9z
IjogMTUsDQogICAgICAic2lnbmFsIjogInNwZWVjaCIsDQogICAgICAibWV0cmljcyI6IFsNCiAg
ICAgICAgImxldmVsX2RiZnMiLA0KICAgICAgICAicGVha19kYmZzIiwNCiAgICAgICAgImZsb29y
X2RiZnMiLA0KICAgICAgICAiY2xpcCINCiAgICAgIF0sDQogICAgICAibWFudWFsIjogWw0KICAg
ICAgICAiZGlzdGFuY2VfbSIsDQogICAgICAgICJyYXRpbmciLA0KICAgICAgICAibm90ZXMiDQog
ICAgICBdLA0KICAgICAgInByZXAiOiBbDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJc
dTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVkZVx1
MDVkNlx1MDVkOVx1MDVkZiBcdTA1ZDBcdTA1ZWEge21pY306IDMuOTAgViwgXHUwNWQ0XHUwNWQy
XHUwNWQxXHUwNWRjXHUwNWQ0IDAuNTAgQSwgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWQ0
IFx1MDVkM1x1MDVkNVx1MDVkY1x1MDVlN1x1MDVlYSwgXHUwNWQ3XHUwNWQ1XHUwNWQ4XHUwNWQ5
XHUwNWRkIFx1MDVlMlx1MDVkYyBCQVQrL0JBVFx1MjIxMi4iLA0KICAgICAgICAgICJ3YWl0Ijog
Im5leHQiLA0KICAgICAgICAgICJjYWJsZSI6ICJjdXQiDQogICAgICAgIH0sDQogICAgICAgIHsN
CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWRi
XHUwNWQxXHUwNWRjIFx1MDVkNFx1MDVkN1x1MDVlYVx1MDVkNVx1MDVkYSBcdTA1ZGVcdTA1ZDdc
dTA1ZDFcdTA1ZTggXHUwNWQwXHUwNWVhIHttaWN9IFx1MDVkYy1CQi4iLA0KICAgICAgICAgICJ3
YWl0IjogIm1pY191c2Jfb24iLA0KICAgICAgICAgICJjYWJsZSI6ICJjdXQiDQogICAgICAgIH0s
DQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDFcdTA1ZTggXHUwNWQw
XHUwNWVhIHttaWN9IFx1MDVkMVx1MDVkYlx1MDVkMVx1MDVkYyBVU0IgXHUwNWRjLUJCLiIsDQog
ICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vbiIsDQogICAgICAgICAgImNhYmxlIjogInJlZ3Vs
YXIiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1
ZTBcdTA1ZDcgXHUwNWQwXHUwNWVhIHttaWN9IFx1MDVlMlx1MDVkYyBcdTA1ZTFcdTA1ZTRcdTA1
ZDVcdTA1ZDIgXHUwNWQwXHUwNWQ1IFx1MDVkZVx1MDVkMlx1MDVkMVx1MDVlYSBcdTA1ZGVcdTA1
ZTdcdTA1ZDVcdTA1ZTRcdTA1ZGNcdTA1ZWEsIFx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZDRcdTA1
ZGVcdTA1ZDlcdTA1ZTdcdTA1ZThcdTA1ZDVcdTA1ZTRcdTA1ZDVcdTA1ZGYgXHUwNWRiXHUwNWRj
XHUwNWU0XHUwNWQ5IFx1MDVkZVx1MDVlMlx1MDVkY1x1MDVkNC4iLA0KICAgICAgICAgICJ3YWl0
IjogIm5leHQiDQogICAgICAgIH0NCiAgICAgIF0sDQogICAgICAiZWFjaCI6IFsNCiAgICAgICAg
ew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVlOVx1MDVkMSAxIFx1MDVkZVx1MDVkOFx1MDVlOCBc
dTA1ZGUte21pY30sIFx1MDVlNFx1MDVlMFx1MDVkOVx1MDVkZCBcdTA1ZDBcdTA1ZGNcdTA1ZDlc
dTA1ZDUuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAgICAgICB7
DQogICAgICAgICAgInRleHQiOiAiXHUwNWRiXHUwNWU5XHUwNWQ0XHUwNWQ0XHUwNWU3XHUwNWRj
XHUwNWQ4XHUwNWQ0IFx1MDVkZVx1MDVlYVx1MDVkN1x1MDVkOVx1MDVkY1x1MDVkNCwgXHUwNWU3
XHUwNWU4XHUwNWQwIFx1MDVkMVx1MDVlN1x1MDVkNVx1MDVkYyBcdTA1ZThcdTA1ZDJcdTA1ZDlc
dTA1ZGMgXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVkZVx1MDVlMVx1MDVlNFx1MDVlOFx1MDVkOVx1
MDVkZCAxIFx1MDVlMlx1MDVkMyAyMC4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAg
ICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDBcdTA1ZDdcdTA1ZThc
dTA1ZDkgXHUwNWQ0XHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQ4XHUwNWQ0IFx1MDVkNFx1MDVkMFx1
MDVkNlx1MDVkZiBcdTA1ZGNcdTA1ZDQgXHUwNWQ1XHUwNWVhXHUwNWRmIFx1MDVlNlx1MDVkOVx1
MDVkNVx1MDVkZiAxIFx1MDVlMlx1MDVkMyA1ICg1ID0gXHUwNWRiXHUwNWRlXHUwNWQ1IFx1MDVk
Y1x1MDVlOVx1MDVkZVx1MDVkNVx1MDVlMiBcdTA1ZDFcdTA1ZDdcdTA1ZDNcdTA1ZTgpLiIsDQog
ICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfQ0KICAgICAgXSwNCiAgICAgICJmaW5p
c2giOiBbXQ0KICAgIH0sDQogICAgew0KICAgICAgImlkIjogIm0wNy1yYWRpby1ub2lzZS10eHB3
ciIsDQogICAgICAic3RhZ2UiOiAyLA0KICAgICAgInRpdGxlIjogIlx1MDVlOFx1MDVlMlx1MDVl
OSBcdTA1ZThcdTA1ZDNcdTA1ZDlcdTA1ZDUgXHUwNWU5XHUwNWUwXHUwNWRiXHUwNWUwXHUwNWUx
IFx1MDVkY1x1MDVkZVx1MDVkOVx1MDVlN1x1MDVlOFx1MDVkNVx1MDVlNFx1MDVkNVx1MDVkZiAo
dHhwd3IpIiwNCiAgICAgICJ3aHkiOiAiXHUwNWU0XHUwNWU4XHUwNWU2XHUwNWQ5IFx1MDVkNFx1
MDVlOVx1MDVkOVx1MDVkM1x1MDVkNVx1MDVlOCBcdTA1ZDlcdTA1ZGJcdTA1ZDVcdTA1ZGNcdTA1
ZDlcdTA1ZGQgXHUwNWRjXHUwNWQ0XHUwNWQ5XHUwNWRiXHUwNWUwXHUwNWUxIFx1MDVkY1x1MDVk
MFx1MDVkNVx1MDVkM1x1MDVkOVx1MDVkNSBcdTA1ZGJcdTA1ZDZcdTA1ZGVcdTA1ZDZcdTA1ZDVc
dTA1ZGQuIFx1MDVkMVx1MDVkNVx1MDVkM1x1MDVlNyBcdTA1ZDBcdTA1ZGQgXHUwNWU4XHUwNWU2
XHUwNWU0XHUwNWVhIFx1MDVkNFx1MDVlOFx1MDVlMlx1MDVlOSBcdTA1ZTJcdTA1ZDVcdTA1ZGNc
dTA1ZDQgXHUwNWUyXHUwNWRkIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZDRcdTA1ZTlc
dTA1ZDlcdTA1ZDNcdTA1ZDVcdTA1ZTgsIFx1MDVkNVx1MDVlN1x1MDVkNVx1MDVkMVx1MDVlMiBc
dTA1ZDBcdTA1ZGQgXHUwNWU2XHUwNWU4XHUwNWQ5XHUwNWRhIFx1MDVlMVx1MDVkOVx1MDVlMFx1
MDVkNVx1MDVkZiBcdTA1ZDBcdTA1ZDUgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVlMFx1
MDVkZVx1MDVkNVx1MDVkYS4iLA0KICAgICAgIm1vZGUiOiAicG93ZXIiLA0KICAgICAgInJlY29y
ZCI6IHRydWUsDQogICAgICAic2V0dGxlX3MiOiA1LA0KICAgICAgImdlYXIiOiBbDQogICAgICAg
ICJcdTA1ZTFcdTA1ZTRcdTA1ZTciLA0KICAgICAgICAiXHUwNWUxXHUwNWU0XHUwNWQ1XHUwNWQy
IFx1MDVkMFx1MDVkNSBcdTA1ZGVcdTA1ZDJcdTA1ZDFcdTA1ZWEiDQogICAgICBdLA0KICAgICAg
InNldHVwIjogWw0KICAgICAgICAie21pY30gXHUwNWUyXHUwNWRjIFx1MDVkNFx1MDVlMVx1MDVl
NFx1MDVlNywge2RvbmdsZX0gXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkMFx1MDVkN1x1MDVkMywg
XHUwNWQ3XHUwNWQzXHUwNWU4IFx1MDVlOVx1MDVlN1x1MDVkOC4iDQogICAgICBdLA0KICAgICAg
InBhcmFtcyI6IHsNCiAgICAgICAgImxpbmsiOiAiZXNwbm93IiwNCiAgICAgICAgInNyYyI6ICJt
aWMiLA0KICAgICAgICAicmF0ZSI6IDE2MDAwLA0KICAgICAgICAiY29kZWMiOiAicGNtMTYiLA0K
ICAgICAgICAiZnJhbWVfbXMiOiAyMCwNCiAgICAgICAgImdhaW4iOiAyNA0KICAgICAgfSwNCiAg
ICAgICJzd2VlcCI6IHsNCiAgICAgICAgImtleSI6ICJ0eHB3ciIsDQogICAgICAgICJ2YWx1ZXMi
OiBbDQogICAgICAgICAgMiwNCiAgICAgICAgICA4LA0KICAgICAgICAgIDE0LA0KICAgICAgICAg
IDIwDQogICAgICAgIF0NCiAgICAgIH0sDQogICAgICAic3RlcF9zIjogMTAsDQogICAgICAic2ln
bmFsIjogInNpbGVuY2UiLA0KICAgICAgIm1ldHJpY3MiOiBbDQogICAgICAgICJmbG9vcl9kYmZz
IiwNCiAgICAgICAgImxldmVsX2RiZnMiLA0KICAgICAgICAicGVha19kYmZzIiwNCiAgICAgICAg
InJzc2lfYXZnIiwNCiAgICAgICAgImxvc3NfcGN0Ig0KICAgICAgXSwNCiAgICAgICJtYW51YWwi
OiBbDQogICAgICAgICJyYXRpbmciLA0KICAgICAgICAibm90ZXMiDQogICAgICBdLA0KICAgICAg
InByZXAiOiBbDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGJcdTA1ZDFcdTA1
ZDQgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1
ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBPRkYpLiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCIN
CiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkYlx1MDVkNVx1
MDVkNVx1MDVkZiBcdTA1ZDFcdTA1ZTFcdTA1ZTRcdTA1ZTcgMy45MCBWIFx1MDVkNVx1MDVkNFx1
MDVkMlx1MDVkMVx1MDVkY1x1MDVlYSBcdTA1ZDZcdTA1ZThcdTA1ZGQgMC41MCBBLiIsDQogICAg
ICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0
ZXh0IjogIlx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWU5
XHUwNWRjIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoKykgXHUwNWQwXHUwNWRjIEJBVCsgXHUw
NWQxXHUwNWQyXHUwNWQxIHttaWN9LiBcdTA1ZDBcdTA1ZGQgXHUwNWRlXHUwNWQ1XHUwNWRjXHUw
NWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgXHUwNWUyXHUwNWQzXHUwNWQ5XHUwNWQ5XHUw
NWRmIFx1MDVkMVx1MDVkOFx1MDVkNVx1MDVlOCBcdTA1ZGVcdTA1ZDFcdTA1ZDNcdTA1ZDlcdTA1
ZTdcdTA1ZDQgXHUwNWU3XHUwNWQ1XHUwNWQzXHUwNWRlXHUwNWVhLCBcdTA1ZDRcdTA1ZTlcdTA1
ZDBcdTA1ZTggXHUwNWQwXHUwNWQ1XHUwNWVhXHUwNWQ1LiIsDQogICAgICAgICAgIndhaXQiOiAi
bmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1
MDVkNVx1MDVkOCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWU5XHUwNWRjIFx1MDVkNFx1
MDVlMVx1MDVlNFx1MDVlNyAoXHUyMjEyKSBcdTA1ZDBcdTA1ZGMgXHUwNWU0XHUwNWQzIEJBVFx1
MjIxMiBcdTA1ZDFcdTA1ZDJcdTA1ZDEge21pY30uIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0
Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWQ1XHUwNWQz
XHUwNWQwIFx1MDVlOVx1MDVkNFx1MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZDRcdTA1ZDdcdTA1ZWFc
dTA1ZDVcdTA1ZGEgXHUwNWRlXHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVkMFx1MDVlYSB7bWljfSBc
dTA1ZGMtQkIuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0IiwNCiAgICAgICAgICAiY2FibGUi
OiAiY3V0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWQ0
XHUwNWQzXHUwNWRjXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBc
dTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChPVVRQVVQgT04pLiIsDQogICAgICAgICAg
IndhaXQiOiAibWljX3VzYl9vbiIsDQogICAgICAgICAgImNhYmxlIjogImN1dCINCiAgICAgICAg
fSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVkM1x1MDVkY1x1MDVl
NyBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVl
MVx1MDVlNFx1MDVlNyAoT1VUUFVUIE9OKS4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiLA0K
ICAgICAgICAgICJjYWJsZSI6ICJyZWd1bGFyIg0KICAgICAgICB9LA0KICAgICAgICB7DQogICAg
ICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWUwXHUwNWQ3IFx1MDVkMFx1MDVlYSB7bWljfSAxIFx1
MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZGUte2RvbmdsZX0sIFx1MDVlOVx1MDVlMFx1MDVkOVx1MDVk
NFx1MDVkZCBcdTA1ZTJcdTA1ZGMgXHUwNWQ0XHUwNWU5XHUwNWQ1XHUwNWRjXHUwNWQ3XHUwNWRm
LCBcdTA1ZDFcdTA1ZGNcdTA1ZDkgXHUwNWQ3XHUwNWU0XHUwNWU2XHUwNWQ5XHUwNWRkIFx1MDVk
MVx1MDVkOVx1MDVlMFx1MDVkOVx1MDVkNFx1MDVkZC4iLA0KICAgICAgICAgICJ3YWl0IjogIm5l
eHQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1
ZTBcdTA1ZDcgXHUwNWQwXHUwNWVhIHttaWN9IFx1MDVlMlx1MDVkYyBcdTA1ZTFcdTA1ZTRcdTA1
ZDVcdTA1ZDIgXHUwNWQwXHUwNWQ1IFx1MDVkZVx1MDVkMlx1MDVkMVx1MDVlYSBcdTA1ZGVcdTA1
ZTdcdTA1ZDVcdTA1ZTRcdTA1ZGNcdTA1ZWEsIFx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZDRcdTA1
ZGVcdTA1ZDlcdTA1ZTdcdTA1ZThcdTA1ZDVcdTA1ZTRcdTA1ZDVcdTA1ZGYgXHUwNWRiXHUwNWRj
XHUwNWU0XHUwNWQ5IFx1MDVkZVx1MDVlMlx1MDVkY1x1MDVkNC4iLA0KICAgICAgICAgICJ3YWl0
IjogIm5leHQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1
ZGJcdTA1ZDFcdTA1ZDQgXHUwNWRlXHUwNWQ2XHUwNWQyXHUwNWRmIFx1MDVkNVx1MDVkZVx1MDVk
MFx1MDVkNVx1MDVkNVx1MDVlOFx1MDVlOCwgXHUwNWQ0XHUwNWU5XHUwNWVhXHUwNWU3IFx1MDVk
NFx1MDVlYVx1MDVlOFx1MDVkMFx1MDVkNVx1MDVlYSBcdTA1ZDEtQkIsIFx1MDVkNVx1MDVkMFx1
MDVkYyBcdTA1ZWFcdTA1ZDNcdTA1ZDFcdTA1ZTggXHUwNWQxXHUwNWQ2XHUwNWRlXHUwNWRmIFx1
MDVkNFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkOFx1MDVkNC4iLA0KICAgICAgICAgICJ3YWl0Ijog
Im5leHQiDQogICAgICAgIH0NCiAgICAgIF0sDQogICAgICAiZWFjaCI6IFsNCiAgICAgICAgew0K
ICAgICAgICAgICJ0ZXh0IjogIlx1MDVlOVx1MDVkZVx1MDVkNVx1MDVlOCBcdTA1ZTJcdTA1ZGMg
XHUwNWU5XHUwNWU3XHUwNWQ4IFx1MDVkMVx1MDVkNlx1MDVkZVx1MDVkZiBcdTA1ZDRcdTA1ZDRc
dTA1ZTdcdTA1ZGNcdTA1ZDhcdTA1ZDQuIFx1MDVkMFx1MDVkN1x1MDVlOFx1MDVkOVx1MDVkNCBc
dTA1ZDRcdTA1ZDBcdTA1ZDZcdTA1ZGY6IFx1MDVkNlx1MDVkZVx1MDVkNlx1MDVkNVx1MDVkZCBc
dTA1ZTlcdTA1ZGMgNTAgSHogKFx1MDVlN1x1MDVlNlx1MDVkMSBcdTA1ZDRcdTA1ZGVcdTA1ZTFc
dTA1ZDJcdTA1ZThcdTA1ZDVcdTA1ZWEpID0gXHUwNWU4XHUwNWUyXHUwNWU5IFx1MDVkZVx1MDVk
NFx1MDVlOFx1MDVkM1x1MDVkOVx1MDVkNS4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQog
ICAgICAgIH0NCiAgICAgIF0sDQogICAgICAiZmluaXNoIjogW10NCiAgICB9LA0KICAgIHsNCiAg
ICAgICJpZCI6ICJtMDgtcmFkaW8tb25vZmYtdXNiIiwNCiAgICAgICJzdGFnZSI6IDIsDQogICAg
ICAidGl0bGUiOiAiXHUwNWU4XHUwNWUyXHUwNWU5IFx1MDVkZVx1MDVkOVx1MDVlN1x1MDVlOFx1
MDVkNVx1MDVlNFx1MDVkNVx1MDVkZjogXHUwNWU4XHUwNWQzXHUwNWQ5XHUwNWQ1IFx1MDVkYlx1
MDVkMVx1MDVkNVx1MDVkOSBcdTA1ZGVcdTA1ZDVcdTA1ZGMgXHUwNWQzXHUwNWQ1XHUwNWRjXHUw
NWU3IChcdTA1ZDNcdTA1ZThcdTA1ZGEgVVNCKSIsDQogICAgICAid2h5IjogIlx1MDVkMFx1MDVk
NVx1MDVlYVx1MDVkNSBcdTA1ZGVcdTA1ZTFcdTA1ZGNcdTA1ZDVcdTA1ZGMgVVNCLCBcdTA1ZThc
dTA1ZTcgXHUwNWQ0XHUwNWU4XHUwNWQzXHUwNWQ5XHUwNWQ1IFx1MDVkZVx1MDVlOVx1MDVlYVx1
MDVlMFx1MDVkNCAoXHUwNWQzXHUwNWQ1XHUwNWRjXHUwNWU3IFx1MDVkMVx1MDVkNFx1MDVkZVx1
MDVlYVx1MDVlMFx1MDVkNCkuIFx1MDVkZVx1MDVlNFx1MDVlOFx1MDVkOVx1MDVkMyBcdTA1ZThc
dTA1ZTJcdTA1ZTkgXHUwNWU5XHUwNWQxXHUwNWQwIFx1MDVkZVx1MDVkNFx1MDVlOFx1MDVkM1x1
MDVkOVx1MDVkNSBcdTA1ZGVcdTA1ZThcdTA1ZTJcdTA1ZTkgXHUwNWU5XHUwNWRjIFx1MDVkNFx1
MDVkY1x1MDVkNVx1MDVkNyBcdTA1ZTJcdTA1ZTZcdTA1ZGVcdTA1ZDUuIiwNCiAgICAgICJtb2Rl
IjogInVzYiIsDQogICAgICAicmVjb3JkIjogdHJ1ZSwNCiAgICAgICJzZXR0bGVfcyI6IDUsDQog
ICAgICAiZ2VhciI6IFsNCiAgICAgICAgIlx1MDVlMVx1MDVlNFx1MDVkNVx1MDVkMiBcdTA1ZDBc
dTA1ZDUgXHUwNWRlXHUwNWQyXHUwNWQxXHUwNWVhIg0KICAgICAgXSwNCiAgICAgICJzZXR1cCI6
IFsNCiAgICAgICAgInttaWN9IFx1MDVkMS1VU0IsIGdhaW4gMjQsIFx1MDVkN1x1MDVkM1x1MDVl
OCBcdTA1ZTlcdTA1ZTdcdTA1ZDguIg0KICAgICAgXSwNCiAgICAgICJwYXJhbXMiOiB7DQogICAg
ICAgICJsaW5rIjogInVzYiIsDQogICAgICAgICJzcmMiOiAibWljIiwNCiAgICAgICAgInJhdGUi
OiAxNjAwMCwNCiAgICAgICAgImNvZGVjIjogInBjbTE2IiwNCiAgICAgICAgImdhaW4iOiAyNA0K
ICAgICAgfSwNCiAgICAgICJzd2VlcCI6IHsNCiAgICAgICAgImtleSI6ICJyYWRpbyIsDQogICAg
ICAgICJ2YWx1ZXMiOiBbDQogICAgICAgICAgMCwNCiAgICAgICAgICAxDQogICAgICAgIF0NCiAg
ICAgIH0sDQogICAgICAic3RlcF9zIjogMTAsDQogICAgICAic2lnbmFsIjogInNpbGVuY2UiLA0K
ICAgICAgIm1ldHJpY3MiOiBbDQogICAgICAgICJmbG9vcl9kYmZzIiwNCiAgICAgICAgImxldmVs
X2RiZnMiLA0KICAgICAgICAicGVha19kYmZzIiwNCiAgICAgICAgImRjIg0KICAgICAgXSwNCiAg
ICAgICJtYW51YWwiOiBbDQogICAgICAgICJub3RlcyINCiAgICAgIF0sDQogICAgICAicHJlcCI6
IFsNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVkM1x1MDVkMCBcdTA1
ZTlcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUwNWRlXHUwNWQ2XHUwNWQ5XHUwNWRmIFx1MDVk
MFx1MDVlYSB7bWljfTogMy45MCBWLCBcdTA1ZDRcdTA1ZDJcdTA1ZDFcdTA1ZGNcdTA1ZDQgMC41
MCBBLCBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZDQgXHUwNWQzXHUwNWQ1XHUwNWRjXHUw
NWU3XHUwNWVhLCBcdTA1ZDdcdTA1ZDVcdTA1ZDhcdTA1ZDlcdTA1ZGQgXHUwNWUyXHUwNWRjIEJB
VCsvQkFUXHUyMjEyLiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCIsDQogICAgICAgICAgImNh
YmxlIjogImN1dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1
MDVkNVx1MDVkM1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWQ0XHUw
NWQ3XHUwNWVhXHUwNWQ1XHUwNWRhIFx1MDVkZVx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZDBcdTA1
ZWEge21pY30gXHUwNWRjLUJCLiIsDQogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vbiIsDQog
ICAgICAgICAgImNhYmxlIjogImN1dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAg
ICJ0ZXh0IjogIlx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZDBcdTA1ZWEge21pY30gXHUwNWQxXHUw
NWRiXHUwNWQxXHUwNWRjIFVTQiBcdTA1ZGMtQkIuIiwNCiAgICAgICAgICAid2FpdCI6ICJtaWNf
dXNiX29uIiwNCiAgICAgICAgICAiY2FibGUiOiAicmVndWxhciINCiAgICAgICAgfSwNCiAgICAg
ICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVlMFx1MDVkNyBcdTA1ZDBcdTA1ZWEg
e21pY30gXHUwNWUyXHUwNWRjIFx1MDVlMVx1MDVlNFx1MDVkNVx1MDVkMiBcdTA1ZDBcdTA1ZDUg
XHUwNWRlXHUwNWQyXHUwNWQxXHUwNWVhIFx1MDVkZVx1MDVlN1x1MDVkNVx1MDVlNFx1MDVkY1x1
MDVlYSwgXHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVkNFx1MDVkZVx1MDVkOVx1MDVlN1x1MDVlOFx1
MDVkNVx1MDVlNFx1MDVkNVx1MDVkZiBcdTA1ZGJcdTA1ZGNcdTA1ZTRcdTA1ZDkgXHUwNWRlXHUw
NWUyXHUwNWRjXHUwNWQ0LiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfSwN
CiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkYlx1MDVkMVx1MDVkNCBcdTA1ZGVc
dTA1ZDZcdTA1ZDJcdTA1ZGYgXHUwNWQ1XHUwNWRlXHUwNWQwXHUwNWQ1XHUwNWQ1XHUwNWU4XHUw
NWU4LCBcdTA1ZDRcdTA1ZTlcdTA1ZWFcdTA1ZTcgXHUwNWQ0XHUwNWVhXHUwNWU4XHUwNWQwXHUw
NWQ1XHUwNWVhIFx1MDVkMS1CQiwgXHUwNWQ1XHUwNWQwXHUwNWRjIFx1MDVlYVx1MDVkM1x1MDVk
MVx1MDVlOCBcdTA1ZDFcdTA1ZDZcdTA1ZGVcdTA1ZGYgXHUwNWQ0XHUwNWQ0XHUwNWU3XHUwNWRj
XHUwNWQ4XHUwNWQ0LiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfQ0KICAg
ICAgXSwNCiAgICAgICJlYWNoIjogWw0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUw
NWU5XHUwNWRlXHUwNWQ1XHUwNWU4IFx1MDVlMlx1MDVkYyBcdTA1ZTlcdTA1ZTdcdTA1ZDggXHUw
NWQxXHUwNWQ2XHUwNWRlXHUwNWRmIFx1MDVkNFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkOFx1MDVk
NC4gXHUwNWRjXHUwNWQ3XHUwNWU1IFwiXHUwNWQ0XHUwNWQxXHUwNWQwXCIuIiwNCiAgICAgICAg
ICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9DQogICAgICBdLA0KICAgICAgImZpbmlzaCI6IFtd
DQogICAgfSwNCiAgICB7DQogICAgICAiaWQiOiAibTA5LWRpZ2l0YWwtZmxvb3IiLA0KICAgICAg
InN0YWdlIjogMiwNCiAgICAgICJ0aXRsZSI6ICJcdTA1ZThcdTA1ZTZcdTA1ZTRcdTA1ZDQgXHUw
NWQzXHUwNWQ5XHUwNWQyXHUwNWQ5XHUwNWQ4XHUwNWRjXHUwNWQ5XHUwNWVhOiBcdTA1ZTlcdTA1
ZTdcdTA1ZDggXHUwNWQ1XHUwNWQ4XHUwNWQ1XHUwNWRmIFx1MDVlNFx1MDVlMFx1MDVkOVx1MDVk
ZVx1MDVkOSBcdTA1ZDNcdTA1ZThcdTA1ZGEgXHUwNWQ0XHUwNWU4XHUwNWQzXHUwNWQ5XHUwNWQ1
IiwNCiAgICAgICJ3aHkiOiAiXHUwNWRlXHUwNWU3XHUwNWQ1XHUwNWU4IFx1MDVlNFx1MDVlMFx1
MDVkOVx1MDVkZVx1MDVkOSBcdTA1ZDFcdTA1ZGNcdTA1ZDkgXHUwNWQwXHUwNWU3XHUwNWQ1XHUw
NWUxXHUwNWQ4XHUwNWQ5XHUwNWU3XHUwNWQ0IFx1MDVkZVx1MDVlOFx1MDVkMFx1MDVkNCBcdTA1
ZGVcdTA1ZDQgXHUwNWQ0XHUwNWU3XHUwNWQ5XHUwNWU5XHUwNWQ1XHUwNWU4IFx1MDVkNVx1MDVk
NFx1MDVlN1x1MDVkNVx1MDVkM1x1MDVlNyBcdTA1ZTJcdTA1ZDVcdTA1ZTlcdTA1ZDlcdTA1ZGQg
XHUwNWRjXHUwNWQxXHUwNWQzLiBcdTA1ZGJcdTA1ZGMgXHUwNWU4XHUwNWUyXHUwNWU5IFx1MDVk
Ylx1MDVkMFx1MDVkZiBcdTA1ZGNcdTA1ZDAgXHUwNWQxXHUwNWQwIFx1MDVkZVx1MDVkNFx1MDVk
ZVx1MDVkOVx1MDVlN1x1MDVlOFx1MDVkNVx1MDVlNFx1MDVkNVx1MDVkZi4iLA0KICAgICAgIm1v
ZGUiOiAidXNiIiwNCiAgICAgICJyZWNvcmQiOiB0cnVlLA0KICAgICAgInNldHRsZV9zIjogNSwN
CiAgICAgICJnZWFyIjogW10sDQogICAgICAic2V0dXAiOiBbDQogICAgICAgICJ7bWljfSBcdTA1
ZDEtVVNCIFx1MDVkY1x1MDVlOVx1MDVkY1x1MDVkOVx1MDVkOFx1MDVkNCwgXHUwNWQwXHUwNWQ1
XHUwNWQzXHUwNWQ5XHUwNWQ1IFx1MDVkMVx1MDVlOFx1MDVkM1x1MDVkOVx1MDVkNSBcdTA1ZGMt
e2RvbmdsZX0gXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkMFx1MDVkN1x1MDVkMy4iDQogICAgICBd
LA0KICAgICAgInBhcmFtcyI6IHsNCiAgICAgICAgImxpbmsiOiAiZXNwbm93IiwNCiAgICAgICAg
InJhdGUiOiAxNjAwMCwNCiAgICAgICAgImNvZGVjIjogInBjbTE2IiwNCiAgICAgICAgImZyYW1l
X21zIjogMjAsDQogICAgICAgICJ0eHB3ciI6IDE0LA0KICAgICAgICAiZ2FpbiI6IDANCiAgICAg
IH0sDQogICAgICAic3dlZXAiOiB7DQogICAgICAgICJrZXkiOiAic3JjIiwNCiAgICAgICAgInZh
bHVlcyI6IFsNCiAgICAgICAgICAic2lsZW5jZSIsDQogICAgICAgICAgInRvbmUiDQogICAgICAg
IF0NCiAgICAgIH0sDQogICAgICAic3RlcF9zIjogMTAsDQogICAgICAic2lnbmFsIjogIm5vbmUi
LA0KICAgICAgIm1ldHJpY3MiOiBbDQogICAgICAgICJsZXZlbF9kYmZzIiwNCiAgICAgICAgImZs
b29yX2RiZnMiLA0KICAgICAgICAic25yX2RiIiwNCiAgICAgICAgInRoZF9wY3QiLA0KICAgICAg
ICAibG9zc19wY3QiLA0KICAgICAgICAiZHJvcG91dHMiDQogICAgICBdLA0KICAgICAgIm1hbnVh
bCI6IFsNCiAgICAgICAgIm5vdGVzIg0KICAgICAgXSwNCiAgICAgICJwcmVwIjogWw0KICAgICAg
ICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWQ1XHUwNWQzXHUwNWQwIFx1MDVlOVx1MDVkNFx1
MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZGVcdTA1ZDZcdTA1ZDlcdTA1ZGYgXHUwNWQwXHUwNWVhIHtt
aWN9OiAzLjkwIFYsIFx1MDVkNFx1MDVkMlx1MDVkMVx1MDVkY1x1MDVkNCAwLjUwIEEsIFx1MDVk
OVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVkNCBcdTA1ZDNcdTA1ZDVcdTA1ZGNcdTA1ZTdcdTA1ZWEs
IFx1MDVkN1x1MDVkNVx1MDVkOFx1MDVkOVx1MDVkZCBcdTA1ZTJcdTA1ZGMgQkFUKy9CQVRcdTIy
MTIuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0IiwNCiAgICAgICAgICAiY2FibGUiOiAiY3V0
Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWQ1XHUwNWQz
XHUwNWQwIFx1MDVlOVx1MDVkNFx1MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZDRcdTA1ZDdcdTA1ZWFc
dTA1ZDVcdTA1ZGEgXHUwNWRlXHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVkMFx1MDVlYSB7bWljfSBc
dTA1ZGMtQkIuIiwNCiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29uIiwNCiAgICAgICAgICAi
Y2FibGUiOiAiY3V0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAi
XHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVkMFx1MDVlYSB7bWljfSBcdTA1ZDFcdTA1ZGJcdTA1ZDFc
dTA1ZGMgVVNCIFx1MDVkYy1CQi4iLA0KICAgICAgICAgICJ3YWl0IjogIm1pY191c2Jfb24iLA0K
ICAgICAgICAgICJjYWJsZSI6ICJyZWd1bGFyIg0KICAgICAgICB9LA0KICAgICAgICB7DQogICAg
ICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWUwXHUwNWQ3IFx1MDVkMFx1MDVlYSB7bWljfSAxIFx1
MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZGUte2RvbmdsZX0sIFx1MDVlOVx1MDVlMFx1MDVkOVx1MDVk
NFx1MDVkZCBcdTA1ZTJcdTA1ZGMgXHUwNWQ0XHUwNWU5XHUwNWQ1XHUwNWRjXHUwNWQ3XHUwNWRm
LCBcdTA1ZDFcdTA1ZGNcdTA1ZDkgXHUwNWQ3XHUwNWU0XHUwNWU2XHUwNWQ5XHUwNWRkIFx1MDVk
MVx1MDVkOVx1MDVlMFx1MDVkOVx1MDVkNFx1MDVkZC4iLA0KICAgICAgICAgICJ3YWl0IjogIm5l
eHQiDQogICAgICAgIH0NCiAgICAgIF0sDQogICAgICAiZWFjaCI6IFsNCiAgICAgICAgew0KICAg
ICAgICAgICJ0ZXh0IjogIlx1MDVkMFx1MDVkOVx1MDVkZiBcdTA1ZTZcdTA1ZDVcdTA1ZThcdTA1
ZGEgXHUwNWQxXHUwNWU4XHUwNWRlXHUwNWU3XHUwNWQ1XHUwNWRjIFx1MDVkMFx1MDVkNSBcdTA1
ZDFcdTA1ZTlcdTA1ZTdcdTA1ZDguIFx1MDVkY1x1MDVkN1x1MDVlNSBcIlx1MDVkNFx1MDVkMVx1
MDVkMFwiLiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfQ0KICAgICAgXSwN
CiAgICAgICJmaW5pc2giOiBbXQ0KICAgIH0sDQogICAgew0KICAgICAgImlkIjogImMwMS1jb2Rl
Yy04ayIsDQogICAgICAic3RhZ2UiOiAzLA0KICAgICAgInRpdGxlIjogIlx1MDVkZVx1MDVkOFx1
MDVlOFx1MDVkOVx1MDVlNlx1MDVlYSBcdTA1ZTdcdTA1ZDVcdTA1ZDNcdTA1ZTc6IDgwMDAgSHoi
LA0KICAgICAgIndoeSI6ICJcdTA1ZGJcdTA1ZGVcdTA1ZDQgXHUwNWQwXHUwNWQ5XHUwNWRiXHUw
NWQ1XHUwNWVhIFx1MDVkNVx1MDVkYlx1MDVkZVx1MDVkNCBcdTA1ZTdcdTA1ZTZcdTA1ZDEgXHUw
NWUwXHUwNWVhXHUwNWQ1XHUwNWUwXHUwNWQ5XHUwNWRkIFx1MDVkYlx1MDVkYyBcdTA1ZTdcdTA1
ZDVcdTA1ZDNcdTA1ZTcgXHUwNWUwXHUwNWQ1XHUwNWVhXHUwNWRmIFx1MDVkMVx1MDVlN1x1MDVl
Nlx1MDVkMSBcdTA1ZDhcdTA1ZGNcdTA1ZTRcdTA1ZDVcdTA1ZTBcdTA1ZDkuIFx1MDVkN1x1MDVk
Y1x1MDVlNyAxIFx1MDVlOVx1MDVkYyBcdTA1ZDhcdTA1ZDFcdTA1ZGNcdTA1ZWEgXHUwNWU3XHUw
NWQ1XHUwNWQzXHUwNWU3IFx1MDVkZVx1MDVkNVx1MDVkYyBcdTA1ZTdcdTA1ZTZcdTA1ZDEuIiwN
CiAgICAgICJtb2RlIjogInVzYiIsDQogICAgICAicmVjb3JkIjogdHJ1ZSwNCiAgICAgICJzZXR0
bGVfcyI6IDUsDQogICAgICAiZ2VhciI6IFtdLA0KICAgICAgInNldHVwIjogWw0KICAgICAgICAi
e21pY30gXHUwNWQxLVVTQiBcdTA1ZGNcdTA1ZTlcdTA1ZGNcdTA1ZDlcdTA1ZDhcdTA1ZDQsIFx1
MDVkOFx1MDVkNVx1MDVkZiBcdTA1ZTRcdTA1ZTBcdTA1ZDlcdTA1ZGVcdTA1ZDksIFx1MDVkMFx1
MDVkNVx1MDVkM1x1MDVkOVx1MDVkNSBcdTA1ZDFcdTA1ZThcdTA1ZDNcdTA1ZDlcdTA1ZDUgXHUw
NWRjLXtkb25nbGV9IFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZDBcdTA1ZDdcdTA1ZDMuIg0KICAg
ICAgXSwNCiAgICAgICJwYXJhbXMiOiB7DQogICAgICAgICJsaW5rIjogImVzcG5vdyIsDQogICAg
ICAgICJzcmMiOiAidG9uZSIsDQogICAgICAgICJyYXRlIjogODAwMCwNCiAgICAgICAgImZyYW1l
X21zIjogMjAsDQogICAgICAgICJ0eHB3ciI6IDE0DQogICAgICB9LA0KICAgICAgInN3ZWVwIjog
ew0KICAgICAgICAia2V5IjogImNvZGVjIiwNCiAgICAgICAgInZhbHVlcyI6IFsNCiAgICAgICAg
ICAicGNtMTYiLA0KICAgICAgICAgICJwY204IiwNCiAgICAgICAgICAidWxhdyIsDQogICAgICAg
ICAgImFkcGNtIg0KICAgICAgICBdDQogICAgICB9LA0KICAgICAgInN0ZXBfcyI6IDEwLA0KICAg
ICAgInNpZ25hbCI6ICJub25lIiwNCiAgICAgICJtZXRyaWNzIjogWw0KICAgICAgICAic25yX2Ri
IiwNCiAgICAgICAgInRoZF9wY3QiLA0KICAgICAgICAia2JwcyIsDQogICAgICAgICJsb3NzX3Bj
dCIsDQogICAgICAgICJqaXR0ZXJfbXMiDQogICAgICBdLA0KICAgICAgIm1hbnVhbCI6IFsNCiAg
ICAgICAgInJhdGluZyIsDQogICAgICAgICJub3RlcyINCiAgICAgIF0sDQogICAgICAicHJlcCI6
IFsNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVkM1x1MDVkMCBcdTA1
ZTlcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUwNWRlXHUwNWQ2XHUwNWQ5XHUwNWRmIFx1MDVk
MFx1MDVlYSB7bWljfTogMy45MCBWLCBcdTA1ZDRcdTA1ZDJcdTA1ZDFcdTA1ZGNcdTA1ZDQgMC41
MCBBLCBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZDQgXHUwNWQzXHUwNWQ1XHUwNWRjXHUw
NWU3XHUwNWVhLCBcdTA1ZDdcdTA1ZDVcdTA1ZDhcdTA1ZDlcdTA1ZGQgXHUwNWUyXHUwNWRjIEJB
VCsvQkFUXHUyMjEyLiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCIsDQogICAgICAgICAgImNh
YmxlIjogImN1dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1
MDVkNVx1MDVkM1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWQ0XHUw
NWQ3XHUwNWVhXHUwNWQ1XHUwNWRhIFx1MDVkZVx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZDBcdTA1
ZWEge21pY30gXHUwNWRjLUJCLiIsDQogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vbiIsDQog
ICAgICAgICAgImNhYmxlIjogImN1dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAg
ICJ0ZXh0IjogIlx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZDBcdTA1ZWEge21pY30gXHUwNWQxXHUw
NWRiXHUwNWQxXHUwNWRjIFVTQiBcdTA1ZGMtQkIuIiwNCiAgICAgICAgICAid2FpdCI6ICJtaWNf
dXNiX29uIiwNCiAgICAgICAgICAiY2FibGUiOiAicmVndWxhciINCiAgICAgICAgfSwNCiAgICAg
ICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVlMFx1MDVkNyBcdTA1ZDBcdTA1ZWEg
e21pY30gMSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWRlLXtkb25nbGV9LCBcdTA1ZTlcdTA1ZTBc
dTA1ZDlcdTA1ZDRcdTA1ZGQgXHUwNWUyXHUwNWRjIFx1MDVkNFx1MDVlOVx1MDVkNVx1MDVkY1x1
MDVkN1x1MDVkZiwgXHUwNWQxXHUwNWRjXHUwNWQ5IFx1MDVkN1x1MDVlNFx1MDVlNlx1MDVkOVx1
MDVkZCBcdTA1ZDFcdTA1ZDlcdTA1ZTBcdTA1ZDlcdTA1ZDRcdTA1ZGQuIiwNCiAgICAgICAgICAi
d2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAi
XHUwNWRlXHUwNWUyXHUwNWRiXHUwNWU5XHUwNWQ5XHUwNWQ1IFx1MDVkMFx1MDVkYyBcdTA1ZWFc
dTA1ZDZcdTA1ZDlcdTA1ZDYgXHUwNWQzXHUwNWQxXHUwNWU4IFx1MDVlMlx1MDVkMyBcdTA1ZTFc
dTA1ZDVcdTA1ZTMgXHUwNWQ0XHUwNWQxXHUwNWQzXHUwNWQ5XHUwNWU3XHUwNWQ0LiBcdTA1ZGNc
dTA1ZDdcdTA1ZTUgXCJcdTA1ZDRcdTA1ZDFcdTA1ZDBcIi4iLA0KICAgICAgICAgICJ3YWl0Ijog
Im5leHQiDQogICAgICAgIH0NCiAgICAgIF0sDQogICAgICAiZmluaXNoIjogW10NCiAgICB9LA0K
ICAgIHsNCiAgICAgICJpZCI6ICJjMDItY29kZWMtMTZrIiwNCiAgICAgICJzdGFnZSI6IDMsDQog
ICAgICAidGl0bGUiOiAiXHUwNWRlXHUwNWQ4XHUwNWU4XHUwNWQ5XHUwNWU2XHUwNWVhIFx1MDVl
N1x1MDVkNVx1MDVkM1x1MDVlNzogMTYwMDAgSHoiLA0KICAgICAgIndoeSI6ICJcdTA1ZDBcdTA1
ZDVcdTA1ZWFcdTA1ZDQgXHUwNWQ0XHUwNWU5XHUwNWQ1XHUwNWQ1XHUwNWQwXHUwNWQ0IFx1MDVk
MVx1MDVlN1x1MDVlNlx1MDVkMSBcdTA1ZTlcdTA1ZGVcdTA1ZWFcdTA1ZDVcdTA1ZGJcdTA1ZTBc
dTA1ZGYgXHUwNWRjXHUwNWRlXHUwNWQ1XHUwNWU2XHUwNWU4LCBcdTA1ZGJcdTA1ZDVcdTA1ZGNc
dTA1ZGMgXHUwNWQ2XHUwNWU4XHUwNWRkIFx1MDVkY1x1MDVkYlx1MDVkYyBcdTA1ZTdcdTA1ZDVc
dTA1ZDNcdTA1ZTcuIFx1MDVkN1x1MDVkY1x1MDVlNyAyIFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1
ZDhcdTA1ZDFcdTA1ZGNcdTA1ZDQuIiwNCiAgICAgICJtb2RlIjogInBvd2VyIiwNCiAgICAgICJy
ZWNvcmQiOiB0cnVlLA0KICAgICAgInNldHRsZV9zIjogMTUsDQogICAgICAiZ2VhciI6IFsNCiAg
ICAgICAgIlx1MDVlMVx1MDVlNFx1MDVlNyIsDQogICAgICAgICJcdTA1ZGVcdTA1ZDVcdTA1ZGNc
dTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSAoXHUwNWQ2XHUwNWU4XHUwNWRkKSIsDQog
ICAgICAgICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTgg
QiAoXHUwNWRlXHUwNWVhXHUwNWQ3KSINCiAgICAgIF0sDQogICAgICAic2V0dXAiOiBbDQogICAg
ICAgICJcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUwNWQzXHUwNWU4XHUwNWRhIFx1MDVkZVx1MDVkNVx1
MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBLCBcdTA1ZGVcdTA1ZDVcdTA1ZGNc
dTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiBcdTA1ZTJcdTA1ZGMgXHUwNWQ0XHUwNWU0
XHUwNWQzXHUwNWQ5XHUwNWRkLCB7ZG9uZ2xlfSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWQwXHUw
NWQ3XHUwNWQzLiINCiAgICAgIF0sDQogICAgICAicGFyYW1zIjogew0KICAgICAgICAibGluayI6
ICJlc3Bub3ciLA0KICAgICAgICAic3JjIjogInRvbmUiLA0KICAgICAgICAicmF0ZSI6IDE2MDAw
LA0KICAgICAgICAiZnJhbWVfbXMiOiAyMCwNCiAgICAgICAgInR4cHdyIjogMTQNCiAgICAgIH0s
DQogICAgICAic3dlZXAiOiB7DQogICAgICAgICJrZXkiOiAiY29kZWMiLA0KICAgICAgICAidmFs
dWVzIjogWw0KICAgICAgICAgICJwY20xNiIsDQogICAgICAgICAgInBjbTgiLA0KICAgICAgICAg
ICJ1bGF3IiwNCiAgICAgICAgICAiYWRwY20iDQogICAgICAgIF0NCiAgICAgIH0sDQogICAgICAi
c3RlcF9zIjogMTAsDQogICAgICAic2lnbmFsIjogIm5vbmUiLA0KICAgICAgIm1ldHJpY3MiOiBb
DQogICAgICAgICJzbnJfZGIiLA0KICAgICAgICAidGhkX3BjdCIsDQogICAgICAgICJrYnBzIiwN
CiAgICAgICAgImxvc3NfcGN0IiwNCiAgICAgICAgImppdHRlcl9tcyINCiAgICAgIF0sDQogICAg
ICAibWFudWFsIjogWw0KICAgICAgICAicmF0aW5nIiwNCiAgICAgICAgIm1BX2F2ZyIsDQogICAg
ICAgICJWIiwNCiAgICAgICAgIm5vdGVzIg0KICAgICAgXSwNCiAgICAgICJwcmVwIjogWw0KICAg
ICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWRiXHUwNWQxXHUwNWQ0IFx1MDVkMFx1MDVl
YSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3
IChPVVRQVVQgT0ZGKS4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0sDQog
ICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGJcdTA1ZDVcdTA1ZDVcdTA1ZGYgXHUw
NWQxXHUwNWUxXHUwNWU0XHUwNWU3IDMuOTAgViBcdTA1ZDVcdTA1ZDRcdTA1ZDJcdTA1ZDFcdTA1
ZGNcdTA1ZWEgXHUwNWQ2XHUwNWU4XHUwNWRkIDAuNTAgQS4iLA0KICAgICAgICAgICJ3YWl0Ijog
Im5leHQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGVc
dTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQTogXHUwNWQ3XHUwNWQ1
XHUwNWQ4IFx1MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZGNcdTA1ZTlcdTA1ZTdcdTA1ZTIg
bUEsIFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWRjXHUw
NWU5XHUwNWU3XHUwNWUyIENPTS4gXHUwNWQ3XHUwNWQ1XHUwNWQyXHUwNWQ0IFx1MDVlMlx1MDVk
YyBtQSBEQy4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0sDQogICAgICAg
IHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQwXHUwNWQzXHUw
NWQ1XHUwNWRkIFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKCspIFx1MDVk
MFx1MDVkYyBcdTA1ZTlcdTA1ZTdcdTA1ZTIgbUEgXHUwNWU5XHUwNWRjIFx1MDVkZVx1MDVkNVx1
MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBLiIsDQogICAgICAgICAgIndhaXQi
OiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVk
N1x1MDVkNVx1MDVkOCBcdTA1ZGUtQ09NIFx1MDVlOVx1MDVkYyBcdTA1ZGVcdTA1ZDVcdTA1ZGNc
dTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZDBcdTA1ZGMgXHUwNWU0XHUwNWQz
IEJBVCsgXHUwNWQxXHUwNWQyXHUwNWQxIHttaWN9LiIsDQogICAgICAgICAgIndhaXQiOiAibmV4
dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVk
NVx1MDVkOCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWU5XHUwNWRjIFx1MDVkNFx1MDVl
MVx1MDVlNFx1MDVlNyAoXHUyMjEyKSBcdTA1ZDBcdTA1ZGMgXHUwNWU0XHUwNWQzIEJBVFx1MjIx
MiBcdTA1ZDFcdTA1ZDJcdTA1ZDEge21pY30uIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0K
ICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWRlXHUwNWQ1XHUw
NWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEI6IFx1MDVkN1x1MDVkNVx1MDVkMlx1
MDVkNCBcdTA1ZTJcdTA1ZGMgViBEQy4gXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkMFx1MDVkM1x1
MDVkNVx1MDVkZCBcdTA1ZTJcdTA1ZGMgQkFUKywgXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVlOVx1
MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZTJcdTA1ZGMgQkFUXHUyMjEyIFx1MDVlOVx1MDVkYyB7bWlj
fS4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAg
ICAgICAgICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWRiXHUw
NWQxXHUwNWRjIFx1MDVkNFx1MDVkN1x1MDVlYVx1MDVkNVx1MDVkYSBcdTA1ZGVcdTA1ZDdcdTA1
ZDFcdTA1ZTggXHUwNWQwXHUwNWVhIHttaWN9IFx1MDVkYy1CQi4iLA0KICAgICAgICAgICJ3YWl0
IjogIm5leHQiLA0KICAgICAgICAgICJjYWJsZSI6ICJjdXQiDQogICAgICAgIH0sDQogICAgICAg
IHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZDNcdTA1ZGNcdTA1ZTcgXHUwNWQwXHUw
NWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1
ZTcgKE9VVFBVVCBPTikuIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVk
OFx1MDVlOCBCIFx1MDVlNlx1MDVlOFx1MDVkOVx1MDVkYSBcdTA1ZGNcdTA1ZDRcdTA1ZThcdTA1
ZDBcdTA1ZDVcdTA1ZWEgMy44NSBcdTA1ZTJcdTA1ZDMgMy45NSBWLiIsDQogICAgICAgICAgIndh
aXQiOiAibWljX3VzYl9vbiIsDQogICAgICAgICAgImNhYmxlIjogImN1dCINCiAgICAgICAgfSwN
CiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVkM1x1MDVkY1x1MDVlNyBc
dTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1
MDVlNFx1MDVlNyAoT1VUUFVUIE9OKS4gXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUw
NWRlXHUwNWQ4XHUwNWU4IEIgXHUwNWU2XHUwNWU4XHUwNWQ5XHUwNWRhIFx1MDVkY1x1MDVkNFx1
MDVlOFx1MDVkMFx1MDVkNVx1MDVlYSAzLjg1IFx1MDVlMlx1MDVkMyAzLjk1IFYuIiwNCiAgICAg
ICAgICAid2FpdCI6ICJuZXh0IiwNCiAgICAgICAgICAiY2FibGUiOiAicmVndWxhciINCiAgICAg
ICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVlMFx1MDVkNyBc
dTA1ZDBcdTA1ZWEge21pY30gMSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWRlLXtkb25nbGV9LCBc
dTA1ZTlcdTA1ZTBcdTA1ZDlcdTA1ZDRcdTA1ZGQgXHUwNWUyXHUwNWRjIFx1MDVkNFx1MDVlOVx1
MDVkNVx1MDVkY1x1MDVkN1x1MDVkZiwgXHUwNWQxXHUwNWRjXHUwNWQ5IFx1MDVkN1x1MDVlNFx1
MDVlNlx1MDVkOVx1MDVkZCBcdTA1ZDFcdTA1ZDlcdTA1ZTBcdTA1ZDlcdTA1ZDRcdTA1ZGQuIiwN
CiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9DQogICAgICBdLA0KICAgICAgImVh
Y2giOiBbDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDFcdTA1ZDZcdTA1ZGVc
dTA1ZGYgXHUwNWQ0XHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQ4XHUwNWQ0IFx1MDVkNFx1MDVlMVx1
MDVlYVx1MDVkYlx1MDVkYyBcdTA1ZTJcdTA1ZGMgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUw
NWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgXHUwNWQ1XHUwNWQ2XHUwNWRiXHUwNWQ1XHUwNWU4IFx1
MDVlMlx1MDVlOFx1MDVkYSBcdTA1ZGVcdTA1ZGVcdTA1ZDVcdTA1ZTZcdTA1ZTIuIFx1MDVkMVx1
MDVlMVx1MDVkNVx1MDVlMyBcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDMgXHUwNWQwXHUwNWQ1XHUw
NWVhXHUwNWQ1IChtQSkgXHUwNWQ1XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVkZVx1MDVlYVx1MDVk
NyBcdTA1ZGVcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTgg
QiAoVikuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAgICAgICB7
DQogICAgICAgICAgInRleHQiOiAiXHUwNWQwXHUwNWQ3XHUwNWU4XHUwNWQ5IFx1MDVkNFx1MDVk
NFx1MDVlN1x1MDVkY1x1MDVkOFx1MDVkNCBcdTA1ZDRcdTA1ZDBcdTA1ZDZcdTA1ZGYgXHUwNWRj
XHUwNWQ0IFx1MDVkNVx1MDVlYVx1MDVkZiBcdTA1ZTZcdTA1ZDlcdTA1ZDVcdTA1ZGYgMSBcdTA1
ZTJcdTA1ZDMgNS4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0NCiAgICAg
IF0sDQogICAgICAiZmluaXNoIjogW10NCiAgICB9LA0KICAgIHsNCiAgICAgICJpZCI6ICJjMDMt
Y29kZWMtMzJrIiwNCiAgICAgICJzdGFnZSI6IDMsDQogICAgICAidGl0bGUiOiAiXHUwNWRlXHUw
NWQ4XHUwNWU4XHUwNWQ5XHUwNWU2XHUwNWVhIFx1MDVlN1x1MDVkNVx1MDVkM1x1MDVlNzogMzIw
MDAgSHoiLA0KICAgICAgIndoeSI6ICJcdTA1ZDFcdTA1ZTdcdTA1ZTZcdTA1ZDEgXHUwNWQyXHUw
NWQxXHUwNWQ1XHUwNWQ0IHBjbTE2IFx1MDVkNFx1MDVkNVx1MDVkMCA1MTIga2JwcywgXHUwNWU3
XHUwNWU4XHUwNWQ1XHUwNWQxIFx1MDVkY1x1MDVkMlx1MDVkMVx1MDVkNVx1MDVkYyBcdTA1ZTlc
dTA1ZGMgRVNQLU5PVy4gXHUwNWRlXHUwNWU4XHUwNWQwXHUwNWQ0IFx1MDVkMFx1MDVkOVx1MDVl
NFx1MDVkNCBcdTA1ZDRcdTA1ZTdcdTA1ZDlcdTA1ZTlcdTA1ZDVcdTA1ZTggXHUwNWRlXHUwNWVh
XHUwNWQ3XHUwNWQ5XHUwNWRjIFx1MDVkY1x1MDVkNFx1MDVkOVx1MDVkN1x1MDVlMFx1MDVlNy4g
XHUwNWQ3XHUwNWRjXHUwNWU3IDMgXHUwNWU5XHUwNWRjIFx1MDVkNFx1MDVkOFx1MDVkMVx1MDVk
Y1x1MDVkNC4iLA0KICAgICAgIm1vZGUiOiAidXNiIiwNCiAgICAgICJyZWNvcmQiOiB0cnVlLA0K
ICAgICAgInNldHRsZV9zIjogNSwNCiAgICAgICJnZWFyIjogW10sDQogICAgICAic2V0dXAiOiBb
DQogICAgICAgICJ7bWljfSBcdTA1ZDEtVVNCIFx1MDVkY1x1MDVlOVx1MDVkY1x1MDVkOVx1MDVk
OFx1MDVkNCwgXHUwNWQ4XHUwNWQ1XHUwNWRmIFx1MDVlNFx1MDVlMFx1MDVkOVx1MDVkZVx1MDVk
OSwgXHUwNWQwXHUwNWQ1XHUwNWQzXHUwNWQ5XHUwNWQ1IFx1MDVkMVx1MDVlOFx1MDVkM1x1MDVk
OVx1MDVkNSBcdTA1ZGMte2RvbmdsZX0gXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkMFx1MDVkN1x1
MDVkMy4iDQogICAgICBdLA0KICAgICAgInBhcmFtcyI6IHsNCiAgICAgICAgImxpbmsiOiAiZXNw
bm93IiwNCiAgICAgICAgInNyYyI6ICJ0b25lIiwNCiAgICAgICAgInJhdGUiOiAzMjAwMCwNCiAg
ICAgICAgImZyYW1lX21zIjogMjAsDQogICAgICAgICJ0eHB3ciI6IDE0DQogICAgICB9LA0KICAg
ICAgInN3ZWVwIjogew0KICAgICAgICAia2V5IjogImNvZGVjIiwNCiAgICAgICAgInZhbHVlcyI6
IFsNCiAgICAgICAgICAicGNtMTYiLA0KICAgICAgICAgICJwY204IiwNCiAgICAgICAgICAidWxh
dyIsDQogICAgICAgICAgImFkcGNtIg0KICAgICAgICBdDQogICAgICB9LA0KICAgICAgInN0ZXBf
cyI6IDEwLA0KICAgICAgInNpZ25hbCI6ICJub25lIiwNCiAgICAgICJtZXRyaWNzIjogWw0KICAg
ICAgICAic25yX2RiIiwNCiAgICAgICAgInRoZF9wY3QiLA0KICAgICAgICAia2JwcyIsDQogICAg
ICAgICJsb3NzX3BjdCIsDQogICAgICAgICJqaXR0ZXJfbXMiLA0KICAgICAgICAiZHJvcG91dHMi
DQogICAgICBdLA0KICAgICAgIm1hbnVhbCI6IFsNCiAgICAgICAgInJhdGluZyIsDQogICAgICAg
ICJub3RlcyINCiAgICAgIF0sDQogICAgICAicHJlcCI6IFsNCiAgICAgICAgew0KICAgICAgICAg
ICJ0ZXh0IjogIlx1MDVkNVx1MDVkM1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1
ZTcgXHUwNWRlXHUwNWQ2XHUwNWQ5XHUwNWRmIFx1MDVkMFx1MDVlYSB7bWljfTogMy45MCBWLCBc
dTA1ZDRcdTA1ZDJcdTA1ZDFcdTA1ZGNcdTA1ZDQgMC41MCBBLCBcdTA1ZDlcdTA1ZTZcdTA1ZDlc
dTA1ZDBcdTA1ZDQgXHUwNWQzXHUwNWQ1XHUwNWRjXHUwNWU3XHUwNWVhLCBcdTA1ZDdcdTA1ZDVc
dTA1ZDhcdTA1ZDlcdTA1ZGQgXHUwNWUyXHUwNWRjIEJBVCsvQkFUXHUyMjEyLiIsDQogICAgICAg
ICAgIndhaXQiOiAibmV4dCIsDQogICAgICAgICAgImNhYmxlIjogImN1dCINCiAgICAgICAgfSwN
CiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVkM1x1MDVkMCBcdTA1ZTlc
dTA1ZDRcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWQ0XHUwNWQ3XHUwNWVhXHUwNWQ1XHUwNWRhIFx1
MDVkZVx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZDBcdTA1ZWEge21pY30gXHUwNWRjLUJCLiIsDQog
ICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vbiIsDQogICAgICAgICAgImNhYmxlIjogImN1dCIN
CiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkMVx1
MDVlOCBcdTA1ZDBcdTA1ZWEge21pY30gXHUwNWQxXHUwNWRiXHUwNWQxXHUwNWRjIFVTQiBcdTA1
ZGMtQkIuIiwNCiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29uIiwNCiAgICAgICAgICAiY2Fi
bGUiOiAicmVndWxhciINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0Ijog
Ilx1MDVkNFx1MDVlMFx1MDVkNyBcdTA1ZDBcdTA1ZWEge21pY30gMSBcdTA1ZGVcdTA1ZDhcdTA1
ZTggXHUwNWRlLXtkb25nbGV9LCBcdTA1ZTlcdTA1ZTBcdTA1ZDlcdTA1ZDRcdTA1ZGQgXHUwNWUy
XHUwNWRjIFx1MDVkNFx1MDVlOVx1MDVkNVx1MDVkY1x1MDVkN1x1MDVkZiwgXHUwNWQxXHUwNWRj
XHUwNWQ5IFx1MDVkN1x1MDVlNFx1MDVlNlx1MDVkOVx1MDVkZCBcdTA1ZDFcdTA1ZDlcdTA1ZTBc
dTA1ZDlcdTA1ZDRcdTA1ZGQuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9
LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWRlXHUwNWUyXHUwNWRiXHUwNWU5
XHUwNWQ5XHUwNWQ1IFx1MDVkMFx1MDVkYyBcdTA1ZWFcdTA1ZDZcdTA1ZDlcdTA1ZDYgXHUwNWQz
XHUwNWQxXHUwNWU4IFx1MDVlMlx1MDVkMyBcdTA1ZTFcdTA1ZDVcdTA1ZTMgXHUwNWQ0XHUwNWQx
XHUwNWQzXHUwNWQ5XHUwNWU3XHUwNWQ0LiBcdTA1ZGNcdTA1ZDdcdTA1ZTUgXCJcdTA1ZDRcdTA1
ZDFcdTA1ZDBcIi4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0NCiAgICAg
IF0sDQogICAgICAiZmluaXNoIjogW10NCiAgICB9LA0KICAgIHsNCiAgICAgICJpZCI6ICJjMDQt
Y29kZWMtc3BlZWNoIiwNCiAgICAgICJzdGFnZSI6IDMsDQogICAgICAidGl0bGUiOiAiXHUwNWU3
XHUwNWQ1XHUwNWQzXHUwNWU3XHUwNWQ5XHUwNWRkIFx1MDVlMlx1MDVkYyBcdTA1ZDNcdTA1ZDlc
dTA1ZDFcdTA1ZDVcdTA1ZTggXHUwNWQwXHUwNWRlXHUwNWQ5XHUwNWVhXHUwNWQ5IiwNCiAgICAg
ICJ3aHkiOiAiXHUwNWQ4XHUwNWQ1XHUwNWRmIFx1MDVkY1x1MDVkMCBcdTA1ZDdcdTA1ZDVcdTA1
ZTlcdTA1ZTMgXHUwNWQwXHUwNWVhIFx1MDVkYlx1MDVkYyBcdTA1ZDRcdTA1ZDBcdTA1ZThcdTA1
ZDhcdTA1ZDlcdTA1ZTRcdTA1ZTdcdTA1ZDhcdTA1ZDlcdTA1ZGQgKFx1MDVkY1x1MDVkZVx1MDVl
OVx1MDVkYyBBRFBDTSBcdTA1ZTJcdTA1ZGMgXHUwNWUyXHUwNWQ5XHUwNWU2XHUwNWQ1XHUwNWU4
XHUwNWQ5XHUwNWRkKS4gXHUwNWRiXHUwNWQwXHUwNWRmIFx1MDVkZVx1MDVlOVx1MDVkNVx1MDVk
NVx1MDVkOVx1MDVkZCBcdTA1ZTdcdTA1ZDVcdTA1ZDNcdTA1ZTdcdTA1ZDlcdTA1ZGQgXHUwNWQx
XHUwNWQwXHUwNWQ1XHUwNWQ2XHUwNWRmLiIsDQogICAgICAibW9kZSI6ICJ1c2IiLA0KICAgICAg
InJlY29yZCI6IHRydWUsDQogICAgICAic2V0dGxlX3MiOiA1LA0KICAgICAgImdlYXIiOiBbXSwN
CiAgICAgICJzZXR1cCI6IFsNCiAgICAgICAgInttaWN9IFx1MDVkMS1VU0IgXHUwNWRjXHUwNWU5
XHUwNWRjXHUwNWQ5XHUwNWQ4XHUwNWQ0LCBcdTA1ZDBcdTA1ZDVcdTA1ZDNcdTA1ZDlcdTA1ZDUg
XHUwNWQxXHUwNWU4XHUwNWQzXHUwNWQ5XHUwNWQ1IFx1MDVkYy17ZG9uZ2xlfSBcdTA1ZGVcdTA1
ZDhcdTA1ZTggXHUwNWQwXHUwNWQ3XHUwNWQzLCBcdTA1ZDBcdTA1ZWFcdTA1ZDQgXHUwNWRlXHUw
NWQzXHUwNWQxXHUwNWU4IFx1MDVkZVx1MDVkZVx1MDVkOFx1MDVlOC4iDQogICAgICBdLA0KICAg
ICAgInBhcmFtcyI6IHsNCiAgICAgICAgImxpbmsiOiAiZXNwbm93IiwNCiAgICAgICAgInNyYyI6
ICJtaWMiLA0KICAgICAgICAicmF0ZSI6IDE2MDAwLA0KICAgICAgICAiZnJhbWVfbXMiOiAyMCwN
CiAgICAgICAgInR4cHdyIjogMTQsDQogICAgICAgICJnYWluIjogMTINCiAgICAgIH0sDQogICAg
ICAic3dlZXAiOiB7DQogICAgICAgICJrZXkiOiAiY29kZWMiLA0KICAgICAgICAidmFsdWVzIjog
Ww0KICAgICAgICAgICJwY20xNiIsDQogICAgICAgICAgInBjbTgiLA0KICAgICAgICAgICJ1bGF3
IiwNCiAgICAgICAgICAiYWRwY20iDQogICAgICAgIF0NCiAgICAgIH0sDQogICAgICAic3RlcF9z
IjogMTIsDQogICAgICAic2lnbmFsIjogInNwZWVjaCIsDQogICAgICAibWV0cmljcyI6IFsNCiAg
ICAgICAgImxldmVsX2RiZnMiLA0KICAgICAgICAiZmxvb3JfZGJmcyIsDQogICAgICAgICJrYnBz
IiwNCiAgICAgICAgImxvc3NfcGN0Ig0KICAgICAgXSwNCiAgICAgICJtYW51YWwiOiBbDQogICAg
ICAgICJyYXRpbmciLA0KICAgICAgICAibm90ZXMiDQogICAgICBdLA0KICAgICAgInByZXAiOiBb
DQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5
XHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVkZVx1MDVkNlx1MDVkOVx1MDVkZiBcdTA1ZDBc
dTA1ZWEge21pY306IDMuOTAgViwgXHUwNWQ0XHUwNWQyXHUwNWQxXHUwNWRjXHUwNWQ0IDAuNTAg
QSwgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWQ0IFx1MDVkM1x1MDVkNVx1MDVkY1x1MDVl
N1x1MDVlYSwgXHUwNWQ3XHUwNWQ1XHUwNWQ4XHUwNWQ5XHUwNWRkIFx1MDVlMlx1MDVkYyBCQVQr
L0JBVFx1MjIxMi4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiLA0KICAgICAgICAgICJjYWJs
ZSI6ICJjdXQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1
ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWRiXHUwNWQxXHUwNWRjIFx1MDVkNFx1MDVk
N1x1MDVlYVx1MDVkNVx1MDVkYSBcdTA1ZGVcdTA1ZDdcdTA1ZDFcdTA1ZTggXHUwNWQwXHUwNWVh
IHttaWN9IFx1MDVkYy1CQi4iLA0KICAgICAgICAgICJ3YWl0IjogIm1pY191c2Jfb24iLA0KICAg
ICAgICAgICJjYWJsZSI6ICJjdXQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAi
dGV4dCI6ICJcdTA1ZDdcdTA1ZDFcdTA1ZTggXHUwNWQwXHUwNWVhIHttaWN9IFx1MDVkMVx1MDVk
Ylx1MDVkMVx1MDVkYyBVU0IgXHUwNWRjLUJCLiIsDQogICAgICAgICAgIndhaXQiOiAibWljX3Vz
Yl9vbiIsDQogICAgICAgICAgImNhYmxlIjogInJlZ3VsYXIiDQogICAgICAgIH0sDQogICAgICAg
IHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZTBcdTA1ZDcgXHUwNWQwXHUwNWVhIHtt
aWN9IDEgXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkZS17ZG9uZ2xlfSwgXHUwNWU5XHUwNWUwXHUw
NWQ5XHUwNWQ0XHUwNWRkIFx1MDVlMlx1MDVkYyBcdTA1ZDRcdTA1ZTlcdTA1ZDVcdTA1ZGNcdTA1
ZDdcdTA1ZGYsIFx1MDVkMVx1MDVkY1x1MDVkOSBcdTA1ZDdcdTA1ZTRcdTA1ZTZcdTA1ZDlcdTA1
ZGQgXHUwNWQxXHUwNWQ5XHUwNWUwXHUwNWQ5XHUwNWQ0XHUwNWRkLiIsDQogICAgICAgICAgIndh
aXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1
MDVlOVx1MDVkMSAxIFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZGUte21pY30sIFx1MDVlNFx1MDVl
MFx1MDVkOVx1MDVkZCBcdTA1ZDBcdTA1ZGNcdTA1ZDlcdTA1ZDUuIiwNCiAgICAgICAgICAid2Fp
dCI6ICJuZXh0Ig0KICAgICAgICB9DQogICAgICBdLA0KICAgICAgImVhY2giOiBbDQogICAgICAg
IHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGJcdTA1ZTlcdTA1ZDRcdTA1ZDRcdTA1ZTdcdTA1
ZGNcdTA1ZDhcdTA1ZDQgXHUwNWRlXHUwNWVhXHUwNWQ3XHUwNWQ5XHUwNWRjXHUwNWQ0LCBcdTA1
ZTdcdTA1ZThcdTA1ZDAgXHUwNWQxXHUwNWU3XHUwNWQ1XHUwNWRjIFx1MDVlOFx1MDVkMlx1MDVk
OVx1MDVkYyBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWRlXHUwNWUxXHUwNWU0XHUwNWU4XHUwNWQ5
XHUwNWRkIDEgXHUwNWUyXHUwNWQzIDIwLiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAg
ICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkMFx1MDVkN1x1MDVl
OFx1MDVkOSBcdTA1ZDRcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDhcdTA1ZDQgXHUwNWQ0XHUwNWQw
XHUwNWQ2XHUwNWRmIFx1MDVkNVx1MDVlYVx1MDVkZiBcdTA1ZTZcdTA1ZDlcdTA1ZDVcdTA1ZGYg
MSBcdTA1ZTJcdTA1ZDMgNS4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0N
CiAgICAgIF0sDQogICAgICAiZmluaXNoIjogW10NCiAgICB9LA0KICAgIHsNCiAgICAgICJpZCI6
ICJjMDUtcmF0ZS1wY20xNiIsDQogICAgICAic3RhZ2UiOiAzLA0KICAgICAgInRpdGxlIjogIlx1
MDVlN1x1MDVlNlx1MDVkMSBcdTA1ZDNcdTA1ZDJcdTA1ZDlcdTA1ZGVcdTA1ZDQgXHUwNWUyXHUw
NWRkIHBjbTE2OiBcdTA1ZThcdTA1ZDVcdTA1ZDdcdTA1ZDEgXHUwNWU0XHUwNWUxIFx1MDVkZVx1
MDVkNVx1MDVkYyBcdTA1ZTJcdTA1ZDVcdTA1ZGVcdTA1ZTEiLA0KICAgICAgIndoeSI6ICJcdTA1
ZGJcdTA1ZGVcdTA1ZDQgXHUwNWU4XHUwNWQ1XHUwNWQ3XHUwNWQxIFx1MDVlNFx1MDVlMSBcdTA1
ZGVcdTA1ZThcdTA1ZDVcdTA1ZDVcdTA1ZDlcdTA1ZDdcdTA1ZDlcdTA1ZGQgXHUwNWQxXHUwNWRi
XHUwNWRjIFx1MDVlN1x1MDVlNlx1MDVkMSwgXHUwNWQ1XHUwNWRlXHUwNWQ0IFx1MDVkNlx1MDVk
NCBcdTA1ZTJcdTA1ZDVcdTA1ZGNcdTA1ZDQgXHUwNWQxXHUwNWU3XHUwNWU2XHUwNWQxIFx1MDVl
MFx1MDVlYVx1MDVkNVx1MDVlMFx1MDVkOVx1MDVkZCwgXHUwNWQwXHUwNWQ1XHUwNWQxXHUwNWQz
XHUwNWRmIFx1MDVkNVx1MDVkNlx1MDVlOFx1MDVkZC4gNDQxMDAgXHUwNWUyXHUwNWRkIHBjbTE2
IFx1MDVkNFx1MDVkNVx1MDVkMCA3MDYga2Jwcy4iLA0KICAgICAgIm1vZGUiOiAicG93ZXIiLA0K
ICAgICAgInJlY29yZCI6IHRydWUsDQogICAgICAic2V0dGxlX3MiOiAxNSwNCiAgICAgICJnZWFy
IjogWw0KICAgICAgICAiXHUwNWUxXHUwNWU0XHUwNWU3IiwNCiAgICAgICAgIlx1MDVkZVx1MDVk
NVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIChcdTA1ZDZcdTA1ZThcdTA1
ZGQpIiwNCiAgICAgICAgIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVk
OFx1MDVlOCBCIChcdTA1ZGVcdTA1ZWFcdTA1ZDcpIiwNCiAgICAgICAgIlx1MDVlOFx1MDVkZVx1
MDVlN1x1MDVkNVx1MDVkYyBcdTA1ZTlcdTA1ZGMgQkIiDQogICAgICBdLA0KICAgICAgInNldHVw
IjogWw0KICAgICAgICAiXHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVkM1x1MDVlOFx1MDVkYSBcdTA1
ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSwge21pY30gMzAg
XHUwNWUxXCJcdTA1ZGUgXHUwNWRlXHUwNWQ0XHUwNWU4XHUwNWRlXHUwNWU3XHUwNWQ1XHUwNWRj
IFx1MDVlOVx1MDVkYyBCQiwge2RvbmdsZX0gXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkMFx1MDVk
N1x1MDVkMy4iDQogICAgICBdLA0KICAgICAgInBhcmFtcyI6IHsNCiAgICAgICAgImxpbmsiOiAi
ZXNwbm93IiwNCiAgICAgICAgInNyYyI6ICJtaWMiLA0KICAgICAgICAiY29kZWMiOiAicGNtMTYi
LA0KICAgICAgICAiZnJhbWVfbXMiOiAyMCwNCiAgICAgICAgInR4cHdyIjogMTQsDQogICAgICAg
ICJnYWluIjogMTINCiAgICAgIH0sDQogICAgICAic3dlZXAiOiB7DQogICAgICAgICJrZXkiOiAi
cmF0ZSIsDQogICAgICAgICJ2YWx1ZXMiOiBbDQogICAgICAgICAgODAwMCwNCiAgICAgICAgICAx
NjAwMCwNCiAgICAgICAgICAyMjA1MCwNCiAgICAgICAgICAzMjAwMCwNCiAgICAgICAgICA0NDEw
MA0KICAgICAgICBdDQogICAgICB9LA0KICAgICAgInN0ZXBfcyI6IDEwLA0KICAgICAgInNpZ25h
bCI6ICJzd2VlcCIsDQogICAgICAibWV0cmljcyI6IFsNCiAgICAgICAgImZyIiwNCiAgICAgICAg
ImticHMiLA0KICAgICAgICAibG9zc19wY3QiLA0KICAgICAgICAiZHJvcG91dHMiLA0KICAgICAg
ICAiaml0dGVyX21zIg0KICAgICAgXSwNCiAgICAgICJtYW51YWwiOiBbDQogICAgICAgICJtQV9h
dmciLA0KICAgICAgICAiViIsDQogICAgICAgICJyYXRpbmciLA0KICAgICAgICAibm90ZXMiDQog
ICAgICBdLA0KICAgICAgInByZXAiOiBbDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJc
dTA1ZGJcdTA1ZDFcdTA1ZDQgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1
MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBPRkYpLiIsDQogICAgICAgICAg
IndhaXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0Ijog
Ilx1MDVkYlx1MDVkNVx1MDVkNVx1MDVkZiBcdTA1ZDFcdTA1ZTFcdTA1ZTRcdTA1ZTcgMy45MCBW
IFx1MDVkNVx1MDVkNFx1MDVkMlx1MDVkMVx1MDVkY1x1MDVlYSBcdTA1ZDZcdTA1ZThcdTA1ZGQg
MC41MCBBLiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAg
ew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVk
ZVx1MDVkOFx1MDVlOCBBOiBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQwXHUwNWQzXHUwNWQ1XHUw
NWRkIFx1MDVkY1x1MDVlOVx1MDVlN1x1MDVlMiBtQSwgXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVl
OVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZGNcdTA1ZTlcdTA1ZTdcdTA1ZTIgQ09NLiBcdTA1ZDdc
dTA1ZDVcdTA1ZDJcdTA1ZDQgXHUwNWUyXHUwNWRjIG1BIERDLiIsDQogICAgICAgICAgIndhaXQi
OiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVk
N1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWU5XHUwNWRjIFx1MDVk
NFx1MDVlMVx1MDVlNFx1MDVlNyAoKykgXHUwNWQwXHUwNWRjIFx1MDVlOVx1MDVlN1x1MDVlMiBt
QSBcdTA1ZTlcdTA1ZGMgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4
XHUwNWU4IEEuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAgICAg
ICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkZS1DT00gXHUw
NWU5XHUwNWRjIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVl
OCBBIFx1MDVkMFx1MDVkYyBcdTA1ZTRcdTA1ZDMgQkFUKyBcdTA1ZDFcdTA1ZDJcdTA1ZDEge21p
Y30uIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQog
ICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVlOVx1MDVkN1x1MDVkNVx1
MDVlOCBcdTA1ZTlcdTA1ZGMgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChcdTIyMTIpIFx1MDVk
MFx1MDVkYyBcdTA1ZTRcdTA1ZDMgQkFUXHUyMjEyIFx1MDVkMVx1MDVkMlx1MDVkMSB7bWljfS4i
LA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAg
ICAgICAidGV4dCI6ICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhc
dTA1ZTggQjogXHUwNWQ3XHUwNWQ1XHUwNWQyXHUwNWQ0IFx1MDVlMlx1MDVkYyBWIERDLiBcdTA1
ZDdcdTA1ZDVcdTA1ZDggXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVlMlx1MDVkYyBCQVQr
LCBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVlMlx1MDVk
YyBCQVRcdTIyMTIgXHUwNWU5XHUwNWRjIHttaWN9LiIsDQogICAgICAgICAgIndhaXQiOiAibmV4
dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVk
M1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWQ0XHUwNWQ3XHUwNWVh
XHUwNWQ1XHUwNWRhIFx1MDVkZVx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZDBcdTA1ZWEge21pY30g
XHUwNWRjLUJCLiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCIsDQogICAgICAgICAgImNhYmxl
IjogImN1dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVk
NFx1MDVkM1x1MDVkY1x1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQw
XHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoT1VUUFVUIE9OKS4gXHUwNWRlXHUwNWQ1
XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIgXHUwNWU2XHUwNWU4XHUwNWQ5
XHUwNWRhIFx1MDVkY1x1MDVkNFx1MDVlOFx1MDVkMFx1MDVkNVx1MDVlYSAzLjg1IFx1MDVlMlx1
MDVkMyAzLjk1IFYuIiwNCiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29uIiwNCiAgICAgICAg
ICAiY2FibGUiOiAiY3V0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQi
OiAiXHUwNWQ0XHUwNWQzXHUwNWRjXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1
ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChPVVRQVVQgT04pLiBcdTA1
ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiBcdTA1ZTZcdTA1
ZThcdTA1ZDlcdTA1ZGEgXHUwNWRjXHUwNWQ0XHUwNWU4XHUwNWQwXHUwNWQ1XHUwNWVhIDMuODUg
XHUwNWUyXHUwNWQzIDMuOTUgVi4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiLA0KICAgICAg
ICAgICJjYWJsZSI6ICJyZWd1bGFyIg0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAg
InRleHQiOiAiXHUwNWQ0XHUwNWUwXHUwNWQ3IFx1MDVkMFx1MDVlYSB7bWljfSAzMCBcdTA1ZTFc
Ilx1MDVkZSBcdTA1ZGVcdTA1ZDVcdTA1ZGMgXHUwNWQ0XHUwNWU4XHUwNWRlXHUwNWU3XHUwNWQ1
XHUwNWRjIFx1MDVlOVx1MDVkYyBCQiwgXHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVkNFx1MDVkZVx1
MDVkOVx1MDVlN1x1MDVlOFx1MDVkNVx1MDVlNFx1MDVkNVx1MDVkZiBcdTA1ZTRcdTA1ZDVcdTA1
ZTBcdTA1ZDQgXHUwNWRjXHUwNWU4XHUwNWRlXHUwNWU3XHUwNWQ1XHUwNWRjLiBcdTA1ZTJcdTA1
ZDVcdTA1ZTZcdTA1ZGVcdTA1ZWEgQkIgXHUwNWUyXHUwNWRjIDUwJSwgXHUwNWQ1XHUwNWQwXHUw
NWRjIFx1MDVlYVx1MDVlOVx1MDVlMFx1MDVkNCBcdTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDQgXHUw
NWUyXHUwNWQzIFx1MDVlMVx1MDVkNVx1MDVlMyBcdTA1ZDRcdTA1ZDFcdTA1ZDNcdTA1ZDlcdTA1
ZTdcdTA1ZDQuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9DQogICAgICBd
LA0KICAgICAgImVhY2giOiBbDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDFc
dTA1ZDZcdTA1ZGVcdTA1ZGYgXHUwNWQ0XHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQ4XHUwNWQ0IFx1
MDVkNFx1MDVlMVx1MDVlYVx1MDVkYlx1MDVkYyBcdTA1ZTJcdTA1ZGMgXHUwNWRlXHUwNWQ1XHUw
NWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgXHUwNWQ1XHUwNWQ2XHUwNWRiXHUw
NWQ1XHUwNWU4IFx1MDVlMlx1MDVlOFx1MDVkYSBcdTA1ZGVcdTA1ZGVcdTA1ZDVcdTA1ZTZcdTA1
ZTIuIFx1MDVkMVx1MDVlMVx1MDVkNVx1MDVlMyBcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDMgXHUw
NWQwXHUwNWQ1XHUwNWVhXHUwNWQ1IChtQSkgXHUwNWQ1XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVk
ZVx1MDVlYVx1MDVkNyBcdTA1ZGVcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVc
dTA1ZDhcdTA1ZTggQiAoVikuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9
DQogICAgICBdLA0KICAgICAgImZpbmlzaCI6IFtdDQogICAgfSwNCiAgICB7DQogICAgICAiaWQi
OiAiYzA2LWZyYW1lLW1zIiwNCiAgICAgICJzdGFnZSI6IDMsDQogICAgICAidGl0bGUiOiAiXHUw
NWQyXHUwNWQ1XHUwNWQzXHUwNWRjIFx1MDVkZVx1MDVlMVx1MDVkMlx1MDVlOFx1MDVlYTogXHUw
NWQwXHUwNWQ1XHUwNWQxXHUwNWQzXHUwNWRmLCBcdTA1ZThcdTA1ZDlcdTA1ZTZcdTA1ZDVcdTA1
ZDMgXHUwNWQ1XHUwNWQ0XHUwNWU5XHUwNWQ0XHUwNWQ5XHUwNWQ0IiwNCiAgICAgICJ3aHkiOiAi
XHUwNWRlXHUwNWUxXHUwNWQyXHUwNWU4XHUwNWVhIFx1MDVlN1x1MDVlNlx1MDVlOFx1MDVkNCBc
dTA1ZTBcdTA1ZDVcdTA1ZWFcdTA1ZTBcdTA1ZWEgXHUwNWQ0XHUwNWU5XHUwNWQ0XHUwNWQ5XHUw
NWQ0IFx1MDVlN1x1MDVkOFx1MDVlMFx1MDVkNCBcdTA1ZDBcdTA1ZDFcdTA1ZGMgXHUwNWQ5XHUw
NWQ1XHUwNWVhXHUwNWU4IFx1MDVkN1x1MDVkMVx1MDVkOVx1MDVkY1x1MDVkNVx1MDVlYS4gXHUw
NWRlXHUwNWUxXHUwNWQyXHUwNWU4XHUwNWVhIFx1MDVkMFx1MDVlOFx1MDVkNVx1MDVkYlx1MDVk
NCBcdTA1ZDdcdTA1ZDVcdTA1ZTFcdTA1ZGJcdTA1ZWEgXHUwNWQwXHUwNWQxXHUwNWRjIFx1MDVk
Ylx1MDVkYyBcdTA1ZDBcdTA1ZDVcdTA1ZDFcdTA1ZDNcdTA1ZGYgXHUwNWRlXHUwNWQ1XHUwNWQ3
XHUwNWU3IFx1MDVkOVx1MDVkNVx1MDVlYVx1MDVlOCBcdTA1ZDBcdTA1ZDVcdTA1ZDNcdTA1ZDlc
dTA1ZDUuIFx1MDVlN1x1MDVkNVx1MDVkMVx1MDVlMiBcdTA1ZDBcdTA1ZWEgZnJhbWVfbXMuIiwN
CiAgICAgICJtb2RlIjogInBvd2VyIiwNCiAgICAgICJyZWNvcmQiOiB0cnVlLA0KICAgICAgInNl
dHRsZV9zIjogMTUsDQogICAgICAiZ2VhciI6IFsNCiAgICAgICAgIlx1MDVlMVx1MDVlNFx1MDVl
NyIsDQogICAgICAgICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhc
dTA1ZTggQSAoXHUwNWQ2XHUwNWU4XHUwNWRkKSIsDQogICAgICAgICJcdTA1ZGVcdTA1ZDVcdTA1
ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiAoXHUwNWRlXHUwNWVhXHUwNWQ3KSIs
DQogICAgICAgICJcdTA1ZThcdTA1ZGVcdTA1ZTdcdTA1ZDVcdTA1ZGMgXHUwNWU5XHUwNWRjIEJC
Ig0KICAgICAgXSwNCiAgICAgICJzZXR1cCI6IFsNCiAgICAgICAgIlx1MDVlMVx1MDVlNFx1MDVl
NyBcdTA1ZDNcdTA1ZThcdTA1ZGEgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRl
XHUwNWQ4XHUwNWU4IEEsIHttaWN9IDMwIFx1MDVlMVwiXHUwNWRlIFx1MDVkZVx1MDVkNFx1MDVl
OFx1MDVkZVx1MDVlN1x1MDVkNVx1MDVkYyBcdTA1ZTlcdTA1ZGMgQkIsIFx1MDVlN1x1MDVkY1x1
MDVkOVx1MDVlN1x1MDVkOVx1MDVkZC4iDQogICAgICBdLA0KICAgICAgInBhcmFtcyI6IHsNCiAg
ICAgICAgImxpbmsiOiAiZXNwbm93IiwNCiAgICAgICAgInNyYyI6ICJtaWMiLA0KICAgICAgICAi
cmF0ZSI6IDE2MDAwLA0KICAgICAgICAiY29kZWMiOiAiYWRwY20iLA0KICAgICAgICAidHhwd3Ii
OiAxNCwNCiAgICAgICAgImdhaW4iOiAxMg0KICAgICAgfSwNCiAgICAgICJzd2VlcCI6IHsNCiAg
ICAgICAgImtleSI6ICJmcmFtZV9tcyIsDQogICAgICAgICJ2YWx1ZXMiOiBbDQogICAgICAgICAg
MTAsDQogICAgICAgICAgMjAsDQogICAgICAgICAgNDAsDQogICAgICAgICAgNjANCiAgICAgICAg
XQ0KICAgICAgfSwNCiAgICAgICJzdGVwX3MiOiAxNSwNCiAgICAgICJzaWduYWwiOiAiY2xpY2tz
IiwNCiAgICAgICJtZXRyaWNzIjogWw0KICAgICAgICAibGF0ZW5jeV9tcyIsDQogICAgICAgICJs
b3NzX3BjdCIsDQogICAgICAgICJkcm9wb3V0cyIsDQogICAgICAgICJkcm9wb3V0X21heF9tcyIs
DQogICAgICAgICJqaXR0ZXJfbXMiLA0KICAgICAgICAia2JwcyINCiAgICAgIF0sDQogICAgICAi
bWFudWFsIjogWw0KICAgICAgICAibUFfYXZnIiwNCiAgICAgICAgIlYiLA0KICAgICAgICAibm90
ZXMiDQogICAgICBdLA0KICAgICAgInByZXAiOiBbDQogICAgICAgIHsNCiAgICAgICAgICAidGV4
dCI6ICJcdTA1ZGJcdTA1ZDFcdTA1ZDQgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1
MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBPRkYpLiIsDQogICAg
ICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0
ZXh0IjogIlx1MDVkYlx1MDVkNVx1MDVkNVx1MDVkZiBcdTA1ZDFcdTA1ZTFcdTA1ZTRcdTA1ZTcg
My45MCBWIFx1MDVkNVx1MDVkNFx1MDVkMlx1MDVkMVx1MDVkY1x1MDVlYSBcdTA1ZDZcdTA1ZThc
dTA1ZGQgMC41MCBBLiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAg
ICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVk
OVx1MDVkZVx1MDVkOFx1MDVlOCBBOiBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQwXHUwNWQzXHUw
NWQ1XHUwNWRkIFx1MDVkY1x1MDVlOVx1MDVlN1x1MDVlMiBtQSwgXHUwNWQ3XHUwNWQ1XHUwNWQ4
IFx1MDVlOVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZGNcdTA1ZTlcdTA1ZTdcdTA1ZTIgQ09NLiBc
dTA1ZDdcdTA1ZDVcdTA1ZDJcdTA1ZDQgXHUwNWUyXHUwNWRjIG1BIERDLiIsDQogICAgICAgICAg
IndhaXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0Ijog
Ilx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWU5XHUwNWRj
IFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoKykgXHUwNWQwXHUwNWRjIFx1MDVlOVx1MDVlN1x1
MDVlMiBtQSBcdTA1ZTlcdTA1ZGMgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRl
XHUwNWQ4XHUwNWU4IEEuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0K
ICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkZS1D
T00gXHUwNWU5XHUwNWRjIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVk
OFx1MDVlOCBBIFx1MDVkMFx1MDVkYyBcdTA1ZTRcdTA1ZDMgQkFUKyBcdTA1ZDFcdTA1ZDJcdTA1
ZDEge21pY30uIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAgICAg
ICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVlOVx1MDVkN1x1
MDVkNVx1MDVlOCBcdTA1ZTlcdTA1ZGMgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChcdTIyMTIp
IFx1MDVkMFx1MDVkYyBcdTA1ZTRcdTA1ZDMgQkFUXHUyMjEyIFx1MDVkMVx1MDVkMlx1MDVkMSB7
bWljfS4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0sDQogICAgICAgIHsN
CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVc
dTA1ZDhcdTA1ZTggQjogXHUwNWQ3XHUwNWQ1XHUwNWQyXHUwNWQ0IFx1MDVlMlx1MDVkYyBWIERD
LiBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVlMlx1MDVk
YyBCQVQrLCBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVl
Mlx1MDVkYyBCQVRcdTIyMTIgXHUwNWU5XHUwNWRjIHttaWN9LiIsDQogICAgICAgICAgIndhaXQi
OiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVk
NVx1MDVkM1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWQ0XHUwNWQ3
XHUwNWVhXHUwNWQ1XHUwNWRhIFx1MDVkZVx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZDBcdTA1ZWEg
e21pY30gXHUwNWRjLUJCLiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCIsDQogICAgICAgICAg
ImNhYmxlIjogImN1dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0Ijog
Ilx1MDVkNFx1MDVkM1x1MDVkY1x1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5
XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoT1VUUFVUIE9OKS4gXHUwNWRl
XHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIgXHUwNWU2XHUwNWU4
XHUwNWQ5XHUwNWRhIFx1MDVkY1x1MDVkNFx1MDVlOFx1MDVkMFx1MDVkNVx1MDVlYSAzLjg1IFx1
MDVlMlx1MDVkMyAzLjk1IFYuIiwNCiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29uIiwNCiAg
ICAgICAgICAiY2FibGUiOiAiY3V0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAg
InRleHQiOiAiXHUwNWQ0XHUwNWQzXHUwNWRjXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1
ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChPVVRQVVQgT04p
LiBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiBcdTA1
ZTZcdTA1ZThcdTA1ZDlcdTA1ZGEgXHUwNWRjXHUwNWQ0XHUwNWU4XHUwNWQwXHUwNWQ1XHUwNWVh
IDMuODUgXHUwNWUyXHUwNWQzIDMuOTUgVi4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiLA0K
ICAgICAgICAgICJjYWJsZSI6ICJyZWd1bGFyIg0KICAgICAgICB9LA0KICAgICAgICB7DQogICAg
ICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWUwXHUwNWQ3IFx1MDVkMFx1MDVlYSB7bWljfSAzMCBc
dTA1ZTFcIlx1MDVkZSBcdTA1ZGVcdTA1ZDVcdTA1ZGMgXHUwNWQ0XHUwNWU4XHUwNWRlXHUwNWU3
XHUwNWQ1XHUwNWRjIFx1MDVlOVx1MDVkYyBCQiwgXHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVkNFx1
MDVkZVx1MDVkOVx1MDVlN1x1MDVlOFx1MDVkNVx1MDVlNFx1MDVkNVx1MDVkZiBcdTA1ZTRcdTA1
ZDVcdTA1ZTBcdTA1ZDQgXHUwNWRjXHUwNWU4XHUwNWRlXHUwNWU3XHUwNWQ1XHUwNWRjLiBcdTA1
ZTJcdTA1ZDVcdTA1ZTZcdTA1ZGVcdTA1ZWEgQkIgXHUwNWUyXHUwNWRjIDUwJSwgXHUwNWQ1XHUw
NWQwXHUwNWRjIFx1MDVlYVx1MDVlOVx1MDVlMFx1MDVkNCBcdTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1
ZDQgXHUwNWUyXHUwNWQzIFx1MDVlMVx1MDVkNVx1MDVlMyBcdTA1ZDRcdTA1ZDFcdTA1ZDNcdTA1
ZDlcdTA1ZTdcdTA1ZDQuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9DQog
ICAgICBdLA0KICAgICAgImVhY2giOiBbDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJc
dTA1ZDBcdTA1ZGMgXHUwNWVhXHUwNWQ2XHUwNWQ5XHUwNWQ2IFx1MDVkM1x1MDVkMVx1MDVlOCBc
dTA1ZDFcdTA1ZDZcdTA1ZGVcdTA1ZGYgXHUwNWQ0XHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQ4XHUw
NWQ0LiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0K
ICAgICAgICAgICJ0ZXh0IjogIlx1MDVkMVx1MDVkNlx1MDVkZVx1MDVkZiBcdTA1ZDRcdTA1ZDRc
dTA1ZTdcdTA1ZGNcdTA1ZDhcdTA1ZDQgXHUwNWQ0XHUwNWUxXHUwNWVhXHUwNWRiXHUwNWRjIFx1
MDVlMlx1MDVkYyBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1
ZTggQSBcdTA1ZDVcdTA1ZDZcdTA1ZGJcdTA1ZDVcdTA1ZTggXHUwNWUyXHUwNWU4XHUwNWRhIFx1
MDVkZVx1MDVkZVx1MDVkNVx1MDVlNlx1MDVlMi4gXHUwNWQxXHUwNWUxXHUwNWQ1XHUwNWUzIFx1
MDVkNFx1MDVlN1x1MDVkY1x1MDVkMyBcdTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDUgKG1BKSBcdTA1
ZDVcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWRlXHUwNWVhXHUwNWQ3IFx1MDVkZVx1MDVkZVx1MDVk
NVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIChWKS4iLA0KICAgICAgICAg
ICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0NCiAgICAgIF0sDQogICAgICAiZmluaXNoIjogW10N
CiAgICB9LA0KICAgIHsNCiAgICAgICJpZCI6ICJjMDctY3B1LW1oei1zdHJlYW0iLA0KICAgICAg
InN0YWdlIjogMywNCiAgICAgICJ0aXRsZSI6ICJcdTA1ZWFcdTA1ZDNcdTA1ZTggQ1BVIFx1MDVk
MVx1MDVkNlx1MDVkZVx1MDVkZiBcdTA1ZTlcdTA1ZDlcdTA1ZDNcdTA1ZDVcdTA1ZTgiLA0KICAg
ICAgIndoeSI6ICJcdTA1ZDRcdTA1ZDBcdTA1ZGQgODAgTUh6IFx1MDVkZVx1MDVlMVx1MDVlNFx1
MDVkOVx1MDVlNyBcdTA1ZGNcdTA1ZTdcdTA1ZDlcdTA1ZDNcdTA1ZDVcdTA1ZDMgXHUwNWQ1XHUw
NWRjXHUwNWU4XHUwNWQzXHUwNWQ5XHUwNWQ1IFx1MDVkMVx1MDVkY1x1MDVkOSBcdTA1ZDBcdTA1
ZDVcdTA1ZDFcdTA1ZDNcdTA1ZGYsIFx1MDVkNVx1MDVkYlx1MDVkZVx1MDVkNCBcdTA1ZDZcdTA1
ZDQgXHUwNWQ3XHUwNWQ1XHUwNWUxXHUwNWRhIFx1MDVkMVx1MDVkNlx1MDVlOFx1MDVkZCBcdTA1
ZDFcdTA1ZTlcdTA1ZDlcdTA1ZDNcdTA1ZDVcdTA1ZTggXHUwNWQwXHUwNWRlXHUwNWQ5XHUwNWVh
XHUwNWQ5LiIsDQogICAgICAibW9kZSI6ICJwb3dlciIsDQogICAgICAicmVjb3JkIjogdHJ1ZSwN
CiAgICAgICJzZXR0bGVfcyI6IDE1LA0KICAgICAgImdlYXIiOiBbDQogICAgICAgICJcdTA1ZTFc
dTA1ZTRcdTA1ZTciLA0KICAgICAgICAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUw
NWRlXHUwNWQ4XHUwNWU4IEEgKFx1MDVkNlx1MDVlOFx1MDVkZCkiLA0KICAgICAgICAiXHUwNWRl
XHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIgKFx1MDVkZVx1MDVl
YVx1MDVkNykiDQogICAgICBdLA0KICAgICAgInNldHVwIjogWw0KICAgICAgICAiXHUwNWUxXHUw
NWU0XHUwNWU3IFx1MDVkM1x1MDVlOFx1MDVkYSBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1
ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSwge2RvbmdsZX0gXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVk
MFx1MDVkN1x1MDVkMywgXHUwNWQ4XHUwNWQ1XHUwNWRmIFx1MDVlNFx1MDVlMFx1MDVkOVx1MDVk
ZVx1MDVkOSBcdTA1ZDEtQURQQ00uIg0KICAgICAgXSwNCiAgICAgICJwYXJhbXMiOiB7DQogICAg
ICAgICJsaW5rIjogImVzcG5vdyIsDQogICAgICAgICJzcmMiOiAidG9uZSIsDQogICAgICAgICJy
YXRlIjogMTYwMDAsDQogICAgICAgICJjb2RlYyI6ICJhZHBjbSIsDQogICAgICAgICJmcmFtZV9t
cyI6IDIwLA0KICAgICAgICAidHhwd3IiOiAxNA0KICAgICAgfSwNCiAgICAgICJzd2VlcCI6IHsN
CiAgICAgICAgImtleSI6ICJjcHUiLA0KICAgICAgICAidmFsdWVzIjogWw0KICAgICAgICAgIDgw
LA0KICAgICAgICAgIDE2MCwNCiAgICAgICAgICAyNDANCiAgICAgICAgXQ0KICAgICAgfSwNCiAg
ICAgICJzdGVwX3MiOiAxNSwNCiAgICAgICJzaWduYWwiOiAibm9uZSIsDQogICAgICAibWV0cmlj
cyI6IFsNCiAgICAgICAgImxvc3NfcGN0IiwNCiAgICAgICAgImRyb3BvdXRzIiwNCiAgICAgICAg
ImppdHRlcl9tcyIsDQogICAgICAgICJzbnJfZGIiLA0KICAgICAgICAidGVtcF9jIiwNCiAgICAg
ICAgImhlYXAiDQogICAgICBdLA0KICAgICAgIm1hbnVhbCI6IFsNCiAgICAgICAgIm1BX2F2ZyIs
DQogICAgICAgICJWIiwNCiAgICAgICAgIm5vdGVzIg0KICAgICAgXSwNCiAgICAgICJwcmVwIjog
Ww0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWRiXHUwNWQxXHUwNWQ0IFx1MDVk
MFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0
XHUwNWU3IChPVVRQVVQgT0ZGKS4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAg
IH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGJcdTA1ZDVcdTA1ZDVcdTA1
ZGYgXHUwNWQxXHUwNWUxXHUwNWU0XHUwNWU3IDMuOTAgViBcdTA1ZDVcdTA1ZDRcdTA1ZDJcdTA1
ZDFcdTA1ZGNcdTA1ZWEgXHUwNWQ2XHUwNWU4XHUwNWRkIDAuNTAgQS4iLA0KICAgICAgICAgICJ3
YWl0IjogIm5leHQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJc
dTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQTogXHUwNWQ3
XHUwNWQ1XHUwNWQ4IFx1MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZGNcdTA1ZTlcdTA1ZTdc
dTA1ZTIgbUEsIFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUw
NWRjXHUwNWU5XHUwNWU3XHUwNWUyIENPTS4gXHUwNWQ3XHUwNWQ1XHUwNWQyXHUwNWQ0IFx1MDVl
Mlx1MDVkYyBtQSBEQy4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0sDQog
ICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQwXHUw
NWQzXHUwNWQ1XHUwNWRkIFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKCsp
IFx1MDVkMFx1MDVkYyBcdTA1ZTlcdTA1ZTdcdTA1ZTIgbUEgXHUwNWU5XHUwNWRjIFx1MDVkZVx1
MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBLiIsDQogICAgICAgICAg
IndhaXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0Ijog
Ilx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZGUtQ09NIFx1MDVlOVx1MDVkYyBcdTA1ZGVcdTA1ZDVc
dTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZDBcdTA1ZGMgXHUwNWU0
XHUwNWQzIEJBVCsgXHUwNWQxXHUwNWQyXHUwNWQxIHttaWN9LiIsDQogICAgICAgICAgIndhaXQi
OiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVk
N1x1MDVkNVx1MDVkOCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWU5XHUwNWRjIFx1MDVk
NFx1MDVlMVx1MDVlNFx1MDVlNyAoXHUyMjEyKSBcdTA1ZDBcdTA1ZGMgXHUwNWU0XHUwNWQzIEJB
VFx1MjIxMiBcdTA1ZDFcdTA1ZDJcdTA1ZDEge21pY30uIiwNCiAgICAgICAgICAid2FpdCI6ICJu
ZXh0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWRlXHUw
NWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEI6IFx1MDVkN1x1MDVkNVx1
MDVkMlx1MDVkNCBcdTA1ZTJcdTA1ZGMgViBEQy4gXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkMFx1
MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZTJcdTA1ZGMgQkFUKywgXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1
MDVlOVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZTJcdTA1ZGMgQkFUXHUyMjEyIFx1MDVlOVx1MDVk
YyB7bWljfS4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0sDQogICAgICAg
IHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUw
NWRiXHUwNWQxXHUwNWRjIFx1MDVkNFx1MDVkN1x1MDVlYVx1MDVkNVx1MDVkYSBcdTA1ZGVcdTA1
ZDdcdTA1ZDFcdTA1ZTggXHUwNWQwXHUwNWVhIHttaWN9IFx1MDVkYy1CQi4iLA0KICAgICAgICAg
ICJ3YWl0IjogIm5leHQiLA0KICAgICAgICAgICJjYWJsZSI6ICJjdXQiDQogICAgICAgIH0sDQog
ICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZDNcdTA1ZGNcdTA1ZTcgXHUw
NWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1
ZTRcdTA1ZTcgKE9VVFBVVCBPTikuIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVk
ZVx1MDVkOFx1MDVlOCBCIFx1MDVlNlx1MDVlOFx1MDVkOVx1MDVkYSBcdTA1ZGNcdTA1ZDRcdTA1
ZThcdTA1ZDBcdTA1ZDVcdTA1ZWEgMy44NSBcdTA1ZTJcdTA1ZDMgMy45NSBWLiIsDQogICAgICAg
ICAgIndhaXQiOiAibWljX3VzYl9vbiIsDQogICAgICAgICAgImNhYmxlIjogImN1dCINCiAgICAg
ICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVkM1x1MDVkY1x1
MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1
MDVlMVx1MDVlNFx1MDVlNyAoT1VUUFVUIE9OKS4gXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUw
NWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIgXHUwNWU2XHUwNWU4XHUwNWQ5XHUwNWRhIFx1MDVkY1x1
MDVkNFx1MDVlOFx1MDVkMFx1MDVkNVx1MDVlYSAzLjg1IFx1MDVlMlx1MDVkMyAzLjk1IFYuIiwN
CiAgICAgICAgICAid2FpdCI6ICJuZXh0IiwNCiAgICAgICAgICAiY2FibGUiOiAicmVndWxhciIN
CiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVlMFx1
MDVkNyBcdTA1ZDBcdTA1ZWEge21pY30gMSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWRlLXtkb25n
bGV9LCBcdTA1ZTlcdTA1ZTBcdTA1ZDlcdTA1ZDRcdTA1ZGQgXHUwNWUyXHUwNWRjIFx1MDVkNFx1
MDVlOVx1MDVkNVx1MDVkY1x1MDVkN1x1MDVkZiwgXHUwNWQxXHUwNWRjXHUwNWQ5IFx1MDVkN1x1
MDVlNFx1MDVlNlx1MDVkOVx1MDVkZCBcdTA1ZDFcdTA1ZDlcdTA1ZTBcdTA1ZDlcdTA1ZDRcdTA1
ZGQuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9DQogICAgICBdLA0KICAg
ICAgImVhY2giOiBbDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDFcdTA1ZDZc
dTA1ZGVcdTA1ZGYgXHUwNWQ0XHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQ4XHUwNWQ0IFx1MDVkNFx1
MDVlMVx1MDVlYVx1MDVkYlx1MDVkYyBcdTA1ZTJcdTA1ZGMgXHUwNWRlXHUwNWQ1XHUwNWRjXHUw
NWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgXHUwNWQ1XHUwNWQ2XHUwNWRiXHUwNWQ1XHUw
NWU4IFx1MDVlMlx1MDVlOFx1MDVkYSBcdTA1ZGVcdTA1ZGVcdTA1ZDVcdTA1ZTZcdTA1ZTIuIFx1
MDVkMVx1MDVlMVx1MDVkNVx1MDVlMyBcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDMgXHUwNWQwXHUw
NWQ1XHUwNWVhXHUwNWQ1IChtQSkgXHUwNWQ1XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVkZVx1MDVl
YVx1MDVkNyBcdTA1ZGVcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhc
dTA1ZTggQiAoVikuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9DQogICAg
ICBdLA0KICAgICAgImZpbmlzaCI6IFtdDQogICAgfSwNCiAgICB7DQogICAgICAiaWQiOiAicjAx
LWxpbmstY29tcGFyZSIsDQogICAgICAic3RhZ2UiOiA0LA0KICAgICAgInRpdGxlIjogIlx1MDVk
NFx1MDVlOVx1MDVkNVx1MDVkNVx1MDVkMFx1MDVlYSBcdTA1ZTdcdTA1ZDlcdTA1ZTlcdTA1ZDVc
dTA1ZTg6IEVTUC1OT1cgLyBVRFAgLyBUQ1AgLyBCTEUiLA0KICAgICAgIndoeSI6ICJcdTA1ZDBc
dTA1ZDVcdTA1ZWFcdTA1ZDUgXHUwNWQwXHUwNWQ1XHUwNWQzXHUwNWQ5XHUwNWQ1IChBRFBDTSAx
NmssIDY0IGticHMpIFx1MDVlMlx1MDVkYyBcdTA1ZDBcdTA1ZThcdTA1ZDFcdTA1ZTJcdTA1ZWEg
XHUwNWQ0XHUwNWU3XHUwNWQ5XHUwNWU5XHUwNWQ1XHUwNWU4XHUwNWQ5XHUwNWRkOiBcdTA1ZDBc
dTA1ZDVcdTA1ZDFcdTA1ZDNcdTA1ZGYsIFx1MDVlOFx1MDVkOVx1MDVlNlx1MDVkNVx1MDVkMywg
XHUwNWQ0XHUwNWU5XHUwNWQ0XHUwNWQ5XHUwNWQ0IFx1MDVkNVx1MDVkNlx1MDVlOFx1MDVkZCBc
dTA1ZDZcdTA1ZDQgXHUwNWRjXHUwNWU2XHUwNWQzIFx1MDVkNlx1MDVkNC4gXHUwNWQ2XHUwNWQ1
IFx1MDVkNFx1MDVkNFx1MDVkN1x1MDVkY1x1MDVkOFx1MDVkNCBcdTA1ZDRcdTA1ZGVcdTA1ZThc
dTA1ZGJcdTA1ZDZcdTA1ZDlcdTA1ZWEgXHUwNWQwXHUwNWQ5XHUwNWQ2XHUwNWQ0IFx1MDVlN1x1
MDVkOVx1MDVlOVx1MDVkNVx1MDVlOCBcdTA1ZGNcdTA1ZDFcdTA1ZDdcdTA1ZDVcdTA1ZTguIiwN
CiAgICAgICJtb2RlIjogInBvd2VyIiwNCiAgICAgICJyZWNvcmQiOiB0cnVlLA0KICAgICAgInNl
dHRsZV9zIjogMTUsDQogICAgICAiZ2VhciI6IFsNCiAgICAgICAgIlx1MDVlMVx1MDVlNFx1MDVl
NyIsDQogICAgICAgICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhc
dTA1ZTggQSAoXHUwNWQ2XHUwNWU4XHUwNWRkKSIsDQogICAgICAgICJcdTA1ZGVcdTA1ZDVcdTA1
ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiAoXHUwNWRlXHUwNWVhXHUwNWQ3KSIN
CiAgICAgIF0sDQogICAgICAic2V0dXAiOiBbDQogICAgICAgICJcdTA1ZTFcdTA1ZTRcdTA1ZTcg
XHUwNWQzXHUwNWU4XHUwNWRhIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1
MDVkOFx1MDVlOCBBLCB7ZG9uZ2xlfSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWQwXHUwNWQ3XHUw
NWQzLCBcdTA1ZDhcdTA1ZDVcdTA1ZGYgXHUwNWU0XHUwNWUwXHUwNWQ5XHUwNWRlXHUwNWQ5LiIN
CiAgICAgIF0sDQogICAgICAicGFyYW1zIjogew0KICAgICAgICAic3JjIjogInRvbmUiLA0KICAg
ICAgICAicmF0ZSI6IDE2MDAwLA0KICAgICAgICAiY29kZWMiOiAiYWRwY20iLA0KICAgICAgICAi
ZnJhbWVfbXMiOiAyMCwNCiAgICAgICAgInR4cHdyIjogMTQsDQogICAgICAgICJjaCI6IDYsDQog
ICAgICAgICJibGVfcGh5IjogIjJtIiwNCiAgICAgICAgIndpZmlfcHMiOiAibm9uZSINCiAgICAg
IH0sDQogICAgICAic3dlZXAiOiB7DQogICAgICAgICJrZXkiOiAibGluayIsDQogICAgICAgICJ2
YWx1ZXMiOiBbDQogICAgICAgICAgImVzcG5vdyIsDQogICAgICAgICAgInVkcCIsDQogICAgICAg
ICAgInRjcCIsDQogICAgICAgICAgImJsZSINCiAgICAgICAgXQ0KICAgICAgfSwNCiAgICAgICJz
dGVwX3MiOiAyMCwNCiAgICAgICJzaWduYWwiOiAibm9uZSIsDQogICAgICAibWV0cmljcyI6IFsN
CiAgICAgICAgImxvc3NfcGN0IiwNCiAgICAgICAgImRyb3BvdXRzIiwNCiAgICAgICAgImRyb3Bv
dXRfbWF4X21zIiwNCiAgICAgICAgImppdHRlcl9tcyIsDQogICAgICAgICJrYnBzIiwNCiAgICAg
ICAgInJ0dF9tcyIsDQogICAgICAgICJyc3NpX2F2ZyINCiAgICAgIF0sDQogICAgICAibWFudWFs
IjogWw0KICAgICAgICAibUFfYXZnIiwNCiAgICAgICAgIlYiLA0KICAgICAgICAibm90ZXMiDQog
ICAgICBdLA0KICAgICAgInByZXAiOiBbDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJc
dTA1ZGJcdTA1ZDFcdTA1ZDQgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1
MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBPRkYpLiIsDQogICAgICAgICAg
IndhaXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0Ijog
Ilx1MDVkYlx1MDVkNVx1MDVkNVx1MDVkZiBcdTA1ZDFcdTA1ZTFcdTA1ZTRcdTA1ZTcgMy45MCBW
IFx1MDVkNVx1MDVkNFx1MDVkMlx1MDVkMVx1MDVkY1x1MDVlYSBcdTA1ZDZcdTA1ZThcdTA1ZGQg
MC41MCBBLiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAg
ew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVk
ZVx1MDVkOFx1MDVlOCBBOiBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQwXHUwNWQzXHUwNWQ1XHUw
NWRkIFx1MDVkY1x1MDVlOVx1MDVlN1x1MDVlMiBtQSwgXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVl
OVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZGNcdTA1ZTlcdTA1ZTdcdTA1ZTIgQ09NLiBcdTA1ZDdc
dTA1ZDVcdTA1ZDJcdTA1ZDQgXHUwNWUyXHUwNWRjIG1BIERDLiIsDQogICAgICAgICAgIndhaXQi
OiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVk
N1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWU5XHUwNWRjIFx1MDVk
NFx1MDVlMVx1MDVlNFx1MDVlNyAoKykgXHUwNWQwXHUwNWRjIFx1MDVlOVx1MDVlN1x1MDVlMiBt
QSBcdTA1ZTlcdTA1ZGMgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4
XHUwNWU4IEEuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAgICAg
ICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkZS1DT00gXHUw
NWU5XHUwNWRjIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVl
OCBBIFx1MDVkMFx1MDVkYyBcdTA1ZTRcdTA1ZDMgQkFUKyBcdTA1ZDFcdTA1ZDJcdTA1ZDEge21p
Y30uIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQog
ICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVlOVx1MDVkN1x1MDVkNVx1
MDVlOCBcdTA1ZTlcdTA1ZGMgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChcdTIyMTIpIFx1MDVk
MFx1MDVkYyBcdTA1ZTRcdTA1ZDMgQkFUXHUyMjEyIFx1MDVkMVx1MDVkMlx1MDVkMSB7bWljfS4i
LA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAg
ICAgICAidGV4dCI6ICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhc
dTA1ZTggQjogXHUwNWQ3XHUwNWQ1XHUwNWQyXHUwNWQ0IFx1MDVlMlx1MDVkYyBWIERDLiBcdTA1
ZDdcdTA1ZDVcdTA1ZDggXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVlMlx1MDVkYyBCQVQr
LCBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVlMlx1MDVk
YyBCQVRcdTIyMTIgXHUwNWU5XHUwNWRjIHttaWN9LiIsDQogICAgICAgICAgIndhaXQiOiAibmV4
dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVk
M1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWQ0XHUwNWQ3XHUwNWVh
XHUwNWQ1XHUwNWRhIFx1MDVkZVx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZDBcdTA1ZWEge21pY30g
XHUwNWRjLUJCLiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCIsDQogICAgICAgICAgImNhYmxl
IjogImN1dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVk
NFx1MDVkM1x1MDVkY1x1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQw
XHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoT1VUUFVUIE9OKS4gXHUwNWRlXHUwNWQ1
XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIgXHUwNWU2XHUwNWU4XHUwNWQ5
XHUwNWRhIFx1MDVkY1x1MDVkNFx1MDVlOFx1MDVkMFx1MDVkNVx1MDVlYSAzLjg1IFx1MDVlMlx1
MDVkMyAzLjk1IFYuIiwNCiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29uIiwNCiAgICAgICAg
ICAiY2FibGUiOiAiY3V0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQi
OiAiXHUwNWQ0XHUwNWQzXHUwNWRjXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1
ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChPVVRQVVQgT04pLiBcdTA1
ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiBcdTA1ZTZcdTA1
ZThcdTA1ZDlcdTA1ZGEgXHUwNWRjXHUwNWQ0XHUwNWU4XHUwNWQwXHUwNWQ1XHUwNWVhIDMuODUg
XHUwNWUyXHUwNWQzIDMuOTUgVi4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiLA0KICAgICAg
ICAgICJjYWJsZSI6ICJyZWd1bGFyIg0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAg
InRleHQiOiAiXHUwNWQ0XHUwNWUwXHUwNWQ3IFx1MDVkMFx1MDVlYSB7bWljfSAxIFx1MDVkZVx1
MDVkOFx1MDVlOCBcdTA1ZGUte2RvbmdsZX0sIFx1MDVlOVx1MDVlMFx1MDVkOVx1MDVkNFx1MDVk
ZCBcdTA1ZTJcdTA1ZGMgXHUwNWQ0XHUwNWU5XHUwNWQ1XHUwNWRjXHUwNWQ3XHUwNWRmLCBcdTA1
ZDFcdTA1ZGNcdTA1ZDkgXHUwNWQ3XHUwNWU0XHUwNWU2XHUwNWQ5XHUwNWRkIFx1MDVkMVx1MDVk
OVx1MDVlMFx1MDVkOVx1MDVkNFx1MDVkZC4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQog
ICAgICAgIH0NCiAgICAgIF0sDQogICAgICAiZWFjaCI6IFsNCiAgICAgICAgew0KICAgICAgICAg
ICJ0ZXh0IjogIlx1MDVkMVx1MDVkNlx1MDVkZVx1MDVkZiBcdTA1ZDRcdTA1ZDRcdTA1ZTdcdTA1
ZGNcdTA1ZDhcdTA1ZDQgXHUwNWQ0XHUwNWUxXHUwNWVhXHUwNWRiXHUwNWRjIFx1MDVlMlx1MDVk
YyBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1
ZDVcdTA1ZDZcdTA1ZGJcdTA1ZDVcdTA1ZTggXHUwNWUyXHUwNWU4XHUwNWRhIFx1MDVkZVx1MDVk
ZVx1MDVkNVx1MDVlNlx1MDVlMi4gXHUwNWQxXHUwNWUxXHUwNWQ1XHUwNWUzIFx1MDVkNFx1MDVl
N1x1MDVkY1x1MDVkMyBcdTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDUgKG1BKSBcdTA1ZDVcdTA1ZDBc
dTA1ZWEgXHUwNWQ0XHUwNWRlXHUwNWVhXHUwNWQ3IFx1MDVkZVx1MDVkZVx1MDVkNVx1MDVkY1x1
MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIChWKS4iLA0KICAgICAgICAgICJ3YWl0Ijog
Im5leHQiDQogICAgICAgIH0NCiAgICAgIF0sDQogICAgICAiZmluaXNoIjogW10NCiAgICB9LA0K
ICAgIHsNCiAgICAgICJpZCI6ICJyMDItbGluay1wY20xNi1sb2FkIiwNCiAgICAgICJzdGFnZSI6
IDQsDQogICAgICAidGl0bGUiOiAiXHUwNWU3XHUwNWQ5XHUwNWU5XHUwNWQ1XHUwNWU4XHUwNWQ5
XHUwNWRkIFx1MDVlYVx1MDVkN1x1MDVlYSBcdTA1ZTJcdTA1ZDVcdTA1ZGVcdTA1ZTE6IHBjbTE2
IDE2ayAoMjU2IGticHMpIiwNCiAgICAgICJ3aHkiOiAiXHUwNWU0XHUwNWQ5IDQgXHUwNWUwXHUw
NWVhXHUwNWQ1XHUwNWUwXHUwNWQ5XHUwNWRkIFx1MDVkZS1yMDEuIFx1MDVkZVx1MDVlOFx1MDVk
MFx1MDVkNCBcdTA1ZDBcdTA1ZDlcdTA1ZDZcdTA1ZDQgXHUwNWU3XHUwNWQ5XHUwNWU5XHUwNWQ1
XHUwNWU4IFx1MDVlMFx1MDVlOVx1MDVkMVx1MDVlOCBcdTA1ZThcdTA1ZDBcdTA1ZTlcdTA1ZDVc
dTA1ZGYgXHUwNWRiXHUwNWU5XHUwNWU3XHUwNWU2XHUwNWQxIFx1MDVkNFx1MDVlMFx1MDVlYVx1
MDVkNVx1MDVlMFx1MDVkOVx1MDVkZCBcdTA1ZTJcdTA1ZDVcdTA1ZGNcdTA1ZDQuIiwNCiAgICAg
ICJtb2RlIjogInBvd2VyIiwNCiAgICAgICJyZWNvcmQiOiB0cnVlLA0KICAgICAgInNldHRsZV9z
IjogMTUsDQogICAgICAiZ2VhciI6IFsNCiAgICAgICAgIlx1MDVlMVx1MDVlNFx1MDVlNyIsDQog
ICAgICAgICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTgg
QSAoXHUwNWQ2XHUwNWU4XHUwNWRkKSIsDQogICAgICAgICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1
ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiAoXHUwNWRlXHUwNWVhXHUwNWQ3KSINCiAgICAg
IF0sDQogICAgICAic2V0dXAiOiBbDQogICAgICAgICJcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUwNWQz
XHUwNWU4XHUwNWRhIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1
MDVlOCBBLCB7ZG9uZ2xlfSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWQwXHUwNWQ3XHUwNWQzLCBc
dTA1ZDhcdTA1ZDVcdTA1ZGYgXHUwNWU0XHUwNWUwXHUwNWQ5XHUwNWRlXHUwNWQ5LiINCiAgICAg
IF0sDQogICAgICAicGFyYW1zIjogew0KICAgICAgICAic3JjIjogInRvbmUiLA0KICAgICAgICAi
cmF0ZSI6IDE2MDAwLA0KICAgICAgICAiY29kZWMiOiAicGNtMTYiLA0KICAgICAgICAiZnJhbWVf
bXMiOiAyMCwNCiAgICAgICAgInR4cHdyIjogMTQsDQogICAgICAgICJjaCI6IDYsDQogICAgICAg
ICJibGVfcGh5IjogIjJtIiwNCiAgICAgICAgIndpZmlfcHMiOiAibm9uZSINCiAgICAgIH0sDQog
ICAgICAic3dlZXAiOiB7DQogICAgICAgICJrZXkiOiAibGluayIsDQogICAgICAgICJ2YWx1ZXMi
OiBbDQogICAgICAgICAgImVzcG5vdyIsDQogICAgICAgICAgInVkcCIsDQogICAgICAgICAgInRj
cCIsDQogICAgICAgICAgImJsZSINCiAgICAgICAgXQ0KICAgICAgfSwNCiAgICAgICJzdGVwX3Mi
OiAyMCwNCiAgICAgICJzaWduYWwiOiAibm9uZSIsDQogICAgICAibWV0cmljcyI6IFsNCiAgICAg
ICAgImxvc3NfcGN0IiwNCiAgICAgICAgImRyb3BvdXRzIiwNCiAgICAgICAgImRyb3BvdXRfbWF4
X21zIiwNCiAgICAgICAgImppdHRlcl9tcyIsDQogICAgICAgICJrYnBzIiwNCiAgICAgICAgInJ0
dF9tcyINCiAgICAgIF0sDQogICAgICAibWFudWFsIjogWw0KICAgICAgICAibUFfYXZnIiwNCiAg
ICAgICAgIlYiLA0KICAgICAgICAibm90ZXMiDQogICAgICBdLA0KICAgICAgInByZXAiOiBbDQog
ICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGJcdTA1ZDFcdTA1ZDQgXHUwNWQwXHUw
NWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1
ZTcgKE9VVFBVVCBPRkYpLiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfSwN
CiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkYlx1MDVkNVx1MDVkNVx1MDVkZiBc
dTA1ZDFcdTA1ZTFcdTA1ZTRcdTA1ZTcgMy45MCBWIFx1MDVkNVx1MDVkNFx1MDVkMlx1MDVkMVx1
MDVkY1x1MDVlYSBcdTA1ZDZcdTA1ZThcdTA1ZGQgMC41MCBBLiIsDQogICAgICAgICAgIndhaXQi
OiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVk
ZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBOiBcdTA1ZDdcdTA1
ZDVcdTA1ZDggXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVkY1x1MDVlOVx1MDVlN1x1MDVl
MiBtQSwgXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVlOVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZGNc
dTA1ZTlcdTA1ZTdcdTA1ZTIgQ09NLiBcdTA1ZDdcdTA1ZDVcdTA1ZDJcdTA1ZDQgXHUwNWUyXHUw
NWRjIG1BIERDLiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAgICAg
ICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNc
dTA1ZDVcdTA1ZGQgXHUwNWU5XHUwNWRjIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoKykgXHUw
NWQwXHUwNWRjIFx1MDVlOVx1MDVlN1x1MDVlMiBtQSBcdTA1ZTlcdTA1ZGMgXHUwNWRlXHUwNWQ1
XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEuIiwNCiAgICAgICAgICAid2Fp
dCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUw
NWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkZS1DT00gXHUwNWU5XHUwNWRjIFx1MDVkZVx1MDVkNVx1MDVk
Y1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIFx1MDVkMFx1MDVkYyBcdTA1ZTRcdTA1
ZDMgQkFUKyBcdTA1ZDFcdTA1ZDJcdTA1ZDEge21pY30uIiwNCiAgICAgICAgICAid2FpdCI6ICJu
ZXh0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUw
NWQ1XHUwNWQ4IFx1MDVlOVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZTlcdTA1ZGMgXHUwNWQ0XHUw
NWUxXHUwNWU0XHUwNWU3IChcdTIyMTIpIFx1MDVkMFx1MDVkYyBcdTA1ZTRcdTA1ZDMgQkFUXHUy
MjEyIFx1MDVkMVx1MDVkMlx1MDVkMSB7bWljfS4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQi
DQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGVcdTA1ZDVc
dTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQjogXHUwNWQ3XHUwNWQ1XHUwNWQy
XHUwNWQ0IFx1MDVlMlx1MDVkYyBWIERDLiBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQwXHUwNWQz
XHUwNWQ1XHUwNWRkIFx1MDVlMlx1MDVkYyBCQVQrLCBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWU5
XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVlMlx1MDVkYyBCQVRcdTIyMTIgXHUwNWU5XHUwNWRjIHtt
aWN9LiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0K
ICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVkM1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZGJc
dTA1ZDFcdTA1ZGMgXHUwNWQ0XHUwNWQ3XHUwNWVhXHUwNWQ1XHUwNWRhIFx1MDVkZVx1MDVkN1x1
MDVkMVx1MDVlOCBcdTA1ZDBcdTA1ZWEge21pY30gXHUwNWRjLUJCLiIsDQogICAgICAgICAgIndh
aXQiOiAibmV4dCIsDQogICAgICAgICAgImNhYmxlIjogImN1dCINCiAgICAgICAgfSwNCiAgICAg
ICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVkM1x1MDVkY1x1MDVlNyBcdTA1ZDBc
dTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1
MDVlNyAoT1VUUFVUIE9OKS4gXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUw
NWQ4XHUwNWU4IEIgXHUwNWU2XHUwNWU4XHUwNWQ5XHUwNWRhIFx1MDVkY1x1MDVkNFx1MDVlOFx1
MDVkMFx1MDVkNVx1MDVlYSAzLjg1IFx1MDVlMlx1MDVkMyAzLjk1IFYuIiwNCiAgICAgICAgICAi
d2FpdCI6ICJtaWNfdXNiX29uIiwNCiAgICAgICAgICAiY2FibGUiOiAiY3V0Ig0KICAgICAgICB9
LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWQzXHUwNWRjXHUwNWU3
IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUx
XHUwNWU0XHUwNWU3IChPVVRQVVQgT04pLiBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlc
dTA1ZGVcdTA1ZDhcdTA1ZTggQiBcdTA1ZTZcdTA1ZThcdTA1ZDlcdTA1ZGEgXHUwNWRjXHUwNWQ0
XHUwNWU4XHUwNWQwXHUwNWQ1XHUwNWVhIDMuODUgXHUwNWUyXHUwNWQzIDMuOTUgVi4iLA0KICAg
ICAgICAgICJ3YWl0IjogIm5leHQiLA0KICAgICAgICAgICJjYWJsZSI6ICJyZWd1bGFyIg0KICAg
ICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWUwXHUwNWQ3
IFx1MDVkMFx1MDVlYSB7bWljfSAxIFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZGUte2RvbmdsZX0s
IFx1MDVlOVx1MDVlMFx1MDVkOVx1MDVkNFx1MDVkZCBcdTA1ZTJcdTA1ZGMgXHUwNWQ0XHUwNWU5
XHUwNWQ1XHUwNWRjXHUwNWQ3XHUwNWRmLCBcdTA1ZDFcdTA1ZGNcdTA1ZDkgXHUwNWQ3XHUwNWU0
XHUwNWU2XHUwNWQ5XHUwNWRkIFx1MDVkMVx1MDVkOVx1MDVlMFx1MDVkOVx1MDVkNFx1MDVkZC4i
LA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0NCiAgICAgIF0sDQogICAgICAi
ZWFjaCI6IFsNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkMVx1MDVkNlx1MDVk
ZVx1MDVkZiBcdTA1ZDRcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDhcdTA1ZDQgXHUwNWQ0XHUwNWUx
XHUwNWVhXHUwNWRiXHUwNWRjIFx1MDVlMlx1MDVkYyBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhc
dTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZDVcdTA1ZDZcdTA1ZGJcdTA1ZDVcdTA1ZTgg
XHUwNWUyXHUwNWU4XHUwNWRhIFx1MDVkZVx1MDVkZVx1MDVkNVx1MDVlNlx1MDVlMi4gXHUwNWQx
XHUwNWUxXHUwNWQ1XHUwNWUzIFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkMyBcdTA1ZDBcdTA1ZDVc
dTA1ZWFcdTA1ZDUgKG1BKSBcdTA1ZDVcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWRlXHUwNWVhXHUw
NWQ3IFx1MDVkZVx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVl
OCBCIChWKS4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0NCiAgICAgIF0s
DQogICAgICAiZmluaXNoIjogW10NCiAgICB9LA0KICAgIHsNCiAgICAgICJpZCI6ICJyMDMtYmxl
LXBoeSIsDQogICAgICAic3RhZ2UiOiA0LA0KICAgICAgInRpdGxlIjogIkJMRTogUEhZIDFNIFx1
MDVkZVx1MDVkNVx1MDVkYyAyTSAoNSBcdTA1ZGVcdTA1ZDhcdTA1ZTgpIiwNCiAgICAgICJ3aHki
OiAiMk0gXHUwNWU5XHUwNWQ1XHUwNWRjXHUwNWQ3IFx1MDVkZVx1MDVkNFx1MDVlOCBcdTA1ZDlc
dTA1ZDVcdTA1ZWFcdTA1ZTggXHUwNWQ1XHUwNWQ3XHUwNWQ1XHUwNWUxXHUwNWRhIFx1MDVkNlx1
MDVlOFx1MDVkZCwgMU0gXHUwNWQ3XHUwNWUxXHUwNWQ5XHUwNWRmIFx1MDVkOVx1MDVkNVx1MDVl
YVx1MDVlOCBcdTA1ZDFcdTA1ZGVcdTA1ZThcdTA1ZDdcdTA1ZTcuIFx1MDVlN1x1MDVkNVx1MDVk
MVx1MDVlMiBcdTA1ZDBcdTA1ZDlcdTA1ZDZcdTA1ZDQgUEhZIFx1MDVkY1x1MDVkMVx1MDVkN1x1
MDVkNVx1MDVlOCBcdTA1ZDBcdTA1ZGQgXHUwNWQ0XHUwNWQ1XHUwNWRjXHUwNWRiXHUwNWQ5XHUw
NWRkIFx1MDVlMlx1MDVkYyBCTEUuIiwNCiAgICAgICJtb2RlIjogInJhZGlvIiwNCiAgICAgICJy
ZWNvcmQiOiB0cnVlLA0KICAgICAgInNldHRsZV9zIjogMTAsDQogICAgICAiZ2VhciI6IFsNCiAg
ICAgICAgIlx1MDVlMVx1MDVlNFx1MDVlNyIsDQogICAgICAgICJcdTA1ZGVcdTA1ZDVcdTA1ZGNc
dTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSAoXHUwNWQ2XHUwNWU4XHUwNWRkKSIsDQog
ICAgICAgICJcdTA1ZTFcdTA1ZThcdTA1ZDggXHUwNWRlXHUwNWQzXHUwNWQ5XHUwNWQzXHUwNWQ0
Ig0KICAgICAgXSwNCiAgICAgICJzZXR1cCI6IFsNCiAgICAgICAgInttaWN9IFx1MDVlMlx1MDVk
YyBcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUwNWUyXHUwNWRkIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVk
OFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBLCA1IFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZGUt
e2RvbmdsZX0sIFx1MDVkMVx1MDVkY1x1MDVkOSBVU0IuIg0KICAgICAgXSwNCiAgICAgICJwYXJh
bXMiOiB7DQogICAgICAgICJsaW5rIjogImJsZSIsDQogICAgICAgICJzcmMiOiAidG9uZSIsDQog
ICAgICAgICJyYXRlIjogMTYwMDAsDQogICAgICAgICJjb2RlYyI6ICJhZHBjbSIsDQogICAgICAg
ICJmcmFtZV9tcyI6IDIwLA0KICAgICAgICAidHhwd3IiOiAxNA0KICAgICAgfSwNCiAgICAgICJz
d2VlcCI6IHsNCiAgICAgICAgImtleSI6ICJibGVfcGh5IiwNCiAgICAgICAgInZhbHVlcyI6IFsN
CiAgICAgICAgICAiMW0iLA0KICAgICAgICAgICIybSINCiAgICAgICAgXQ0KICAgICAgfSwNCiAg
ICAgICJzdGVwX3MiOiAyMCwNCiAgICAgICJzaWduYWwiOiAibm9uZSIsDQogICAgICAibWV0cmlj
cyI6IFsNCiAgICAgICAgImxvc3NfcGN0IiwNCiAgICAgICAgImRyb3BvdXRzIiwNCiAgICAgICAg
ImppdHRlcl9tcyIsDQogICAgICAgICJrYnBzIiwNCiAgICAgICAgInJzc2lfYXZnIiwNCiAgICAg
ICAgInJzc2lfbWluIg0KICAgICAgXSwNCiAgICAgICJtYW51YWwiOiBbDQogICAgICAgICJtQV9h
dmciLA0KICAgICAgICAiZGlzdGFuY2VfbSIsDQogICAgICAgICJub3RlcyINCiAgICAgIF0sDQog
ICAgICAicHJlcCI6IFsNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVlMFx1MDVl
YVx1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWRiXHUwNWQxXHUwNWRjIFx1MDVkNC1VU0IgXHUwNWRl
LXttaWN9LiIsDQogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vZmYiDQogICAgICAgIH0sDQog
ICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGJcdTA1ZDFcdTA1ZDQgXHUwNWQwXHUw
NWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1
ZTcgKE9VVFBVVCBPRkYpLiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfSwN
CiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkYlx1MDVkNVx1MDVkNVx1MDVkZiBc
dTA1ZDFcdTA1ZTFcdTA1ZTRcdTA1ZTcgMy45MCBWIFx1MDVkNVx1MDVkNFx1MDVkMlx1MDVkMVx1
MDVkY1x1MDVlYSBcdTA1ZDZcdTA1ZThcdTA1ZGQgMC41MCBBLiIsDQogICAgICAgICAgIndhaXQi
OiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVk
N1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWU5XHUwNWRjIFx1MDVk
NFx1MDVlMVx1MDVlNFx1MDVlNyAoKykgXHUwNWQwXHUwNWRjIEJBVCsgXHUwNWQxXHUwNWQyXHUw
NWQxIHttaWN9LiBcdTA1ZDBcdTA1ZGQgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUw
NWRlXHUwNWQ4XHUwNWU4IEEgXHUwNWUyXHUwNWQzXHUwNWQ5XHUwNWQ5XHUwNWRmIFx1MDVkMVx1
MDVkOFx1MDVkNVx1MDVlOCwgXHUwNWQ0XHUwNWU5XHUwNWQwXHUwNWU4IFx1MDVkMFx1MDVkNVx1
MDVlYVx1MDVkNS4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0sDQogICAg
ICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWU5XHUwNWQ3
XHUwNWQ1XHUwNWU4IFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKFx1MjIx
MikgXHUwNWQwXHUwNWRjIFx1MDVlNFx1MDVkMyBCQVRcdTIyMTIgXHUwNWQxXHUwNWQyXHUwNWQx
IHttaWN9LiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAg
ew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVlMFx1MDVkNyBcdTA1ZDBcdTA1ZWEge21p
Y30gNSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWRlLXtkb25nbGV9LCBcdTA1ZTlcdTA1ZTBcdTA1
ZDlcdTA1ZDRcdTA1ZGQgXHUwNWQxXHUwNWQyXHUwNWQ1XHUwNWQxXHUwNWQ0IFx1MDVlOVx1MDVk
NVx1MDVkY1x1MDVkN1x1MDVkZiwgXHUwNWU3XHUwNWQ1IFx1MDVlOFx1MDVkMFx1MDVkOVx1MDVk
OVx1MDVkNCBcdTA1ZDFcdTA1ZDlcdTA1ZTBcdTA1ZDlcdTA1ZDRcdTA1ZGQuIiwNCiAgICAgICAg
ICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQi
OiAiXHUwNWQ0XHUwNWQzXHUwNWRjXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1
ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3LiBcdTA1ZDRcdTA1ZGVcdTA1
ZDdcdTA1ZTlcdTA1ZDEgXHUwNWRlXHUwNWQ3XHUwNWRiXHUwNWQ0IFx1MDVlOS17ZG9uZ2xlfSBc
dTA1ZDlcdTA1ZTlcdTA1ZGVcdTA1ZTIgXHUwNWQwXHUwNWVhIHttaWN9LiIsDQogICAgICAgICAg
IndhaXQiOiAibWljX2xpbmsiDQogICAgICAgIH0NCiAgICAgIF0sDQogICAgICAiZWFjaCI6IFsN
CiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkMVx1MDVkNlx1MDVkZVx1MDVkZiBc
dTA1ZDRcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDhcdTA1ZDQgXHUwNWU3XHUwNWU4XHUwNWQwIFx1
MDVkMFx1MDVlYSBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1
ZTggQSBcdTA1ZDVcdTA1ZDZcdTA1ZGJcdTA1ZDVcdTA1ZTggXHUwNWRlXHUwNWRlXHUwNWQ1XHUw
NWU2XHUwNWUyLiBcdTA1ZDFcdTA1ZTFcdTA1ZDVcdTA1ZTMgXHUwNWQ0XHUwNWU3XHUwNWRjXHUw
NWQzIG1BIFx1MDVkNS01IFx1MDVkMVx1MDVkZVx1MDVlOFx1MDVkN1x1MDVlNy4iLA0KICAgICAg
ICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0NCiAgICAgIF0sDQogICAgICAiZmluaXNoIjog
W10NCiAgICB9LA0KICAgIHsNCiAgICAgICJpZCI6ICJyMDQtd2lmaS1wb3dlcnNhdmUiLA0KICAg
ICAgInN0YWdlIjogNCwNCiAgICAgICJ0aXRsZSI6ICJcdTA1ZDdcdTA1ZDlcdTA1ZTFcdTA1ZGJc
dTA1ZDVcdTA1ZGYgXHUwNWQ3XHUwNWU5XHUwNWRlXHUwNWRjIFx1MDVlOVx1MDVkYyBXaUZpOiBu
b25lIC8gbWluIC8gbWF4IiwNCiAgICAgICJ3aHkiOiAiUG93ZXItc2F2ZSBcdTA1ZDdcdTA1ZDVc
dTA1ZTFcdTA1ZGEgXHUwNWQ2XHUwNWU4XHUwNWRkIFx1MDVkMFx1MDVkMVx1MDVkYyBcdTA1ZGVc
dTA1ZTJcdTA1ZGJcdTA1ZDEgXHUwNWQ3XHUwNWQxXHUwNWQ5XHUwNWRjXHUwNWQ1XHUwNWVhLiBc
dTA1ZGVcdTA1ZDVcdTA1ZDNcdTA1ZDMgXHUwNWRiXHUwNWRlXHUwNWQ0IFx1MDVkN1x1MDVkNVx1
MDVlMVx1MDVkYlx1MDVkOVx1MDVkZCBcdTA1ZDVcdTA1ZGVcdTA1ZDQgXHUwNWQ2XHUwNWQ0IFx1
MDVlMlx1MDVkNVx1MDVlOVx1MDVkNCBcdTA1ZGNcdTA1ZThcdTA1ZDlcdTA1ZTZcdTA1ZDVcdTA1
ZDMgXHUwNWQ1XHUwNWRjXHUwNWQwXHUwNWQ1XHUwNWQxXHUwNWQzXHUwNWRmIFx1MDVkMVx1MDVl
OVx1MDVkOVx1MDVkM1x1MDVkNVx1MDVlOCBcdTA1ZThcdTA1ZTZcdTA1ZDlcdTA1ZTMgXHUwNWQx
LVVEUC4iLA0KICAgICAgIm1vZGUiOiAicG93ZXIiLA0KICAgICAgInJlY29yZCI6IHRydWUsDQog
ICAgICAic2V0dGxlX3MiOiAxNSwNCiAgICAgICJnZWFyIjogWw0KICAgICAgICAiXHUwNWUxXHUw
NWU0XHUwNWU3IiwNCiAgICAgICAgIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVk
ZVx1MDVkOFx1MDVlOCBBIChcdTA1ZDZcdTA1ZThcdTA1ZGQpIiwNCiAgICAgICAgIlx1MDVkZVx1
MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIChcdTA1ZGVcdTA1ZWFc
dTA1ZDcpIg0KICAgICAgXSwNCiAgICAgICJzZXR1cCI6IFsNCiAgICAgICAgIlx1MDVlMVx1MDVl
NFx1MDVlNyBcdTA1ZDNcdTA1ZThcdTA1ZGEgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5
XHUwNWRlXHUwNWQ4XHUwNWU4IEEsIHtkb25nbGV9IFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZDBc
dTA1ZDdcdTA1ZDMsIFVEUC4iDQogICAgICBdLA0KICAgICAgInBhcmFtcyI6IHsNCiAgICAgICAg
ImxpbmsiOiAidWRwIiwNCiAgICAgICAgInNyYyI6ICJ0b25lIiwNCiAgICAgICAgInJhdGUiOiAx
NjAwMCwNCiAgICAgICAgImNvZGVjIjogImFkcGNtIiwNCiAgICAgICAgImZyYW1lX21zIjogMjAs
DQogICAgICAgICJ0eHB3ciI6IDE0LA0KICAgICAgICAiY2giOiA2DQogICAgICB9LA0KICAgICAg
InN3ZWVwIjogew0KICAgICAgICAia2V5IjogIndpZmlfcHMiLA0KICAgICAgICAidmFsdWVzIjog
Ww0KICAgICAgICAgICJub25lIiwNCiAgICAgICAgICAibWluIiwNCiAgICAgICAgICAibWF4Ig0K
ICAgICAgICBdDQogICAgICB9LA0KICAgICAgInN0ZXBfcyI6IDIwLA0KICAgICAgInNpZ25hbCI6
ICJub25lIiwNCiAgICAgICJtZXRyaWNzIjogWw0KICAgICAgICAibG9zc19wY3QiLA0KICAgICAg
ICAiaml0dGVyX21zIiwNCiAgICAgICAgImRyb3BvdXRzIiwNCiAgICAgICAgImRyb3BvdXRfbWF4
X21zIiwNCiAgICAgICAgInJ0dF9tcyIsDQogICAgICAgICJrYnBzIg0KICAgICAgXSwNCiAgICAg
ICJtYW51YWwiOiBbDQogICAgICAgICJtQV9hdmciLA0KICAgICAgICAiViIsDQogICAgICAgICJu
b3RlcyINCiAgICAgIF0sDQogICAgICAicHJlcCI6IFsNCiAgICAgICAgew0KICAgICAgICAgICJ0
ZXh0IjogIlx1MDVkYlx1MDVkMVx1MDVkNCBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5
XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoT1VUUFVUIE9GRikuIiwNCiAg
ICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAg
InRleHQiOiAiXHUwNWRiXHUwNWQ1XHUwNWQ1XHUwNWRmIFx1MDVkMVx1MDVlMVx1MDVlNFx1MDVl
NyAzLjkwIFYgXHUwNWQ1XHUwNWQ0XHUwNWQyXHUwNWQxXHUwNWRjXHUwNWVhIFx1MDVkNlx1MDVl
OFx1MDVkZCAwLjUwIEEuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0K
ICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUw
NWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEE6IFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNc
dTA1ZDVcdTA1ZGQgXHUwNWRjXHUwNWU5XHUwNWU3XHUwNWUyIG1BLCBcdTA1ZDdcdTA1ZDVcdTA1
ZDggXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVkY1x1MDVlOVx1MDVlN1x1MDVlMiBDT00u
IFx1MDVkN1x1MDVkNVx1MDVkMlx1MDVkNCBcdTA1ZTJcdTA1ZGMgbUEgREMuIiwNCiAgICAgICAg
ICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQi
OiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZTlcdTA1
ZGMgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3ICgrKSBcdTA1ZDBcdTA1ZGMgXHUwNWU5XHUwNWU3
XHUwNWUyIG1BIFx1MDVlOVx1MDVkYyBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1
ZGVcdTA1ZDhcdTA1ZTggQS4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0s
DQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWRl
LUNPTSBcdTA1ZTlcdTA1ZGMgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUw
NWQ4XHUwNWU4IEEgXHUwNWQwXHUwNWRjIFx1MDVlNFx1MDVkMyBCQVQrIFx1MDVkMVx1MDVkMlx1
MDVkMSB7bWljfS4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0sDQogICAg
ICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWU5XHUwNWQ3
XHUwNWQ1XHUwNWU4IFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKFx1MjIx
MikgXHUwNWQwXHUwNWRjIFx1MDVlNFx1MDVkMyBCQVRcdTIyMTIgXHUwNWQxXHUwNWQyXHUwNWQx
IHttaWN9LiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAg
ew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVk
ZVx1MDVkOFx1MDVlOCBCOiBcdTA1ZDdcdTA1ZDVcdTA1ZDJcdTA1ZDQgXHUwNWUyXHUwNWRjIFYg
REMuIFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWUyXHUw
NWRjIEJBVCssIFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUw
NWUyXHUwNWRjIEJBVFx1MjIxMiBcdTA1ZTlcdTA1ZGMge21pY30uIiwNCiAgICAgICAgICAid2Fp
dCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUw
NWQ1XHUwNWQzXHUwNWQwIFx1MDVlOVx1MDVkNFx1MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZDRcdTA1
ZDdcdTA1ZWFcdTA1ZDVcdTA1ZGEgXHUwNWRlXHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVkMFx1MDVl
YSB7bWljfSBcdTA1ZGMtQkIuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0IiwNCiAgICAgICAg
ICAiY2FibGUiOiAiY3V0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQi
OiAiXHUwNWQ0XHUwNWQzXHUwNWRjXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1
ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChPVVRQVVQgT04pLiBcdTA1
ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiBcdTA1ZTZcdTA1
ZThcdTA1ZDlcdTA1ZGEgXHUwNWRjXHUwNWQ0XHUwNWU4XHUwNWQwXHUwNWQ1XHUwNWVhIDMuODUg
XHUwNWUyXHUwNWQzIDMuOTUgVi4iLA0KICAgICAgICAgICJ3YWl0IjogIm1pY191c2Jfb24iLA0K
ICAgICAgICAgICJjYWJsZSI6ICJjdXQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAg
ICAidGV4dCI6ICJcdTA1ZDRcdTA1ZDNcdTA1ZGNcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkOVx1
MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBP
TikuIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIFx1
MDVlNlx1MDVlOFx1MDVkOVx1MDVkYSBcdTA1ZGNcdTA1ZDRcdTA1ZThcdTA1ZDBcdTA1ZDVcdTA1
ZWEgMy44NSBcdTA1ZTJcdTA1ZDMgMy45NSBWLiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCIs
DQogICAgICAgICAgImNhYmxlIjogInJlZ3VsYXIiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAg
ICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZTBcdTA1ZDcgXHUwNWQwXHUwNWVhIHttaWN9IDEg
XHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkZS17ZG9uZ2xlfSwgXHUwNWU5XHUwNWUwXHUwNWQ5XHUw
NWQ0XHUwNWRkIFx1MDVlMlx1MDVkYyBcdTA1ZDRcdTA1ZTlcdTA1ZDVcdTA1ZGNcdTA1ZDdcdTA1
ZGYsIFx1MDVkMVx1MDVkY1x1MDVkOSBcdTA1ZDdcdTA1ZTRcdTA1ZTZcdTA1ZDlcdTA1ZGQgXHUw
NWQxXHUwNWQ5XHUwNWUwXHUwNWQ5XHUwNWQ0XHUwNWRkLiIsDQogICAgICAgICAgIndhaXQiOiAi
bmV4dCINCiAgICAgICAgfQ0KICAgICAgXSwNCiAgICAgICJlYWNoIjogWw0KICAgICAgICB7DQog
ICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWQ2XHUwNWU4XHUwNWRkIFx1MDVkYlx1MDVkMFx1
MDVkZiBcdTA1ZTdcdTA1ZDVcdTA1ZTRcdTA1ZTZcdTA1ZTBcdTA1ZDkuIFx1MDVkMVx1MDVkNlx1
MDVkZVx1MDVkZiBcdTA1ZDRcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDhcdTA1ZDQgXHUwNWQ0XHUw
NWUxXHUwNWVhXHUwNWRiXHUwNWRjIFx1MDVlMlx1MDVkYyBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1
ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSAxNSBcdTA1ZTlcdTA1ZTBcdTA1ZDlcdTA1ZDVc
dTA1ZWEgXHUwNWQ1XHUwNWQ0XHUwNWUyXHUwNWU4XHUwNWRhIFx1MDVkZVx1MDVkZVx1MDVkNVx1
MDVlNlx1MDVlMi4gXHUwNWQxXHUwNWUxXHUwNWQ1XHUwNWUzIFx1MDVkNFx1MDVlN1x1MDVkY1x1
MDVkMyBtQSBcdTA1ZDUtVi4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0N
CiAgICAgIF0sDQogICAgICAiZmluaXNoIjogW10NCiAgICB9LA0KICAgIHsNCiAgICAgICJpZCI6
ICJyMDUtY2hhbm5lbCIsDQogICAgICAic3RhZ2UiOiA0LA0KICAgICAgInRpdGxlIjogIlx1MDVl
Mlx1MDVlOFx1MDVkNVx1MDVlNTogMSAvIDYgLyAxMSIsDQogICAgICAid2h5IjogIlx1MDVlOFx1
MDVlOVx1MDVlYVx1MDVkNVx1MDVlYSBXaUZpIFx1MDVlOVx1MDVkYyBcdTA1ZTlcdTA1ZGJcdTA1
ZTBcdTA1ZDlcdTA1ZGQgXHUwNWQ5XHUwNWQ1XHUwNWU5XHUwNWQxXHUwNWQ1XHUwNWVhIFx1MDVk
MVx1MDVlMlx1MDVlOFx1MDVkNVx1MDVlNlx1MDVkOVx1MDVkZCBcdTA1ZGVcdTA1ZTFcdTA1ZDVc
dTA1ZDlcdTA1ZGVcdTA1ZDlcdTA1ZGQuIFx1MDVkZVx1MDVlOFx1MDVkMFx1MDVkNCBcdTA1ZGJc
dTA1ZGVcdTA1ZDQgXHUwNWQ0XHUwNWUyXHUwNWQ1XHUwNWRlXHUwNWUxIFx1MDVkMVx1MDVkYlx1
MDVkYyBcdTA1ZTJcdTA1ZThcdTA1ZDVcdTA1ZTUgXHUwNWU0XHUwNWQ1XHUwNWQyXHUwNWUyLCBc
dTA1ZDVcdTA1ZTdcdTA1ZDVcdTA1ZDFcdTA1ZTIgXHUwNWUyXHUwNWU4XHUwNWQ1XHUwNWU1IFx1
MDVkMVx1MDVlOFx1MDVkOVx1MDVlOFx1MDVlYSBcdTA1ZGVcdTA1ZDdcdTA1ZDNcdTA1ZGMuIiwN
CiAgICAgICJtb2RlIjogInJhZGlvIiwNCiAgICAgICJyZWNvcmQiOiB0cnVlLA0KICAgICAgInNl
dHRsZV9zIjogMTAsDQogICAgICAiZ2VhciI6IFsNCiAgICAgICAgIlx1MDVlMVx1MDVlNFx1MDVl
NyIsDQogICAgICAgICJcdTA1ZDhcdTA1ZGNcdTA1ZTRcdTA1ZDVcdTA1ZGYgXHUwNWUyXHUwNWRk
IFx1MDVkMFx1MDVlNFx1MDVkY1x1MDVkOVx1MDVlN1x1MDVlNlx1MDVkOVx1MDVkOVx1MDVlYSBX
aUZpIEFuYWx5emVyIg0KICAgICAgXSwNCiAgICAgICJzZXR1cCI6IFsNCiAgICAgICAgInttaWN9
IFx1MDVlMlx1MDVkYyBcdTA1ZTFcdTA1ZTRcdTA1ZTcsIDUgXHUwNWRlXHUwNWQ4XHUwNWU4IFx1
MDVkZS17ZG9uZ2xlfSwgXHUwNWQxXHUwNWRjXHUwNWQ5IFVTQi4iDQogICAgICBdLA0KICAgICAg
InBhcmFtcyI6IHsNCiAgICAgICAgImxpbmsiOiAiZXNwbm93IiwNCiAgICAgICAgInNyYyI6ICJ0
b25lIiwNCiAgICAgICAgInJhdGUiOiAxNjAwMCwNCiAgICAgICAgImNvZGVjIjogImFkcGNtIiwN
CiAgICAgICAgImZyYW1lX21zIjogMjAsDQogICAgICAgICJ0eHB3ciI6IDE0DQogICAgICB9LA0K
ICAgICAgInN3ZWVwIjogew0KICAgICAgICAia2V5IjogImNoIiwNCiAgICAgICAgInZhbHVlcyI6
IFsNCiAgICAgICAgICAxLA0KICAgICAgICAgIDYsDQogICAgICAgICAgMTENCiAgICAgICAgXQ0K
ICAgICAgfSwNCiAgICAgICJzdGVwX3MiOiAyMCwNCiAgICAgICJzaWduYWwiOiAibm9uZSIsDQog
ICAgICAibWV0cmljcyI6IFsNCiAgICAgICAgImxvc3NfcGN0IiwNCiAgICAgICAgImRyb3BvdXRz
IiwNCiAgICAgICAgImppdHRlcl9tcyIsDQogICAgICAgICJyc3NpX2F2ZyIsDQogICAgICAgICJy
dHRfbXMiDQogICAgICBdLA0KICAgICAgIm1hbnVhbCI6IFsNCiAgICAgICAgIm5vdGVzIg0KICAg
ICAgXSwNCiAgICAgICJwcmVwIjogWw0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUw
NWU0XHUwNWVhXHUwNWQ3IFx1MDVkMVx1MDVkOFx1MDVkY1x1MDVlNFx1MDVkNVx1MDVkZiBcdTA1
ZDBcdTA1ZTRcdTA1ZGNcdTA1ZDlcdTA1ZTdcdTA1ZTZcdTA1ZDlcdTA1ZDlcdTA1ZWEgV2lGaSBB
bmFseXplciBcdTA1ZDVcdTA1ZTFcdTA1ZTRcdTA1ZDVcdTA1ZTggXHUwNWRiXHUwNWRlXHUwNWQ0
IFx1MDVlOFx1MDVlOVx1MDVlYVx1MDVkNVx1MDVlYSBcdTA1ZDlcdTA1ZTkgXHUwNWQxXHUwNWUy
XHUwNWU4XHUwNWQ1XHUwNWU2XHUwNWQ5XHUwNWRkIDEsIDYgXHUwNWQ1LTExLiBcdTA1ZWFcdTA1
ZThcdTA1ZTlcdTA1ZDVcdTA1ZGQgXHUwNWQxXHUwNWQ0XHUwNWUyXHUwNWU4XHUwNWQ1XHUwNWVh
IFx1MDVlOVx1MDVkYyBcdTA1ZGJcdTA1ZGMgXHUwNWU2XHUwNWUyXHUwNWQzLiIsDQogICAgICAg
ICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0
IjogIlx1MDVlMFx1MDVlYVx1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWRiXHUwNWQxXHUwNWRjIFx1
MDVkNC1VU0IgXHUwNWRlLXttaWN9LiIsDQogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vZmYi
DQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGJcdTA1ZDFc
dTA1ZDQgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRc
dTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBPRkYpLiIsDQogICAgICAgICAgIndhaXQiOiAibmV4
dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkYlx1MDVk
NVx1MDVkNVx1MDVkZiBcdTA1ZDFcdTA1ZTFcdTA1ZTRcdTA1ZTcgMy45MCBWIFx1MDVkNVx1MDVk
NFx1MDVkMlx1MDVkMVx1MDVkY1x1MDVlYSBcdTA1ZDZcdTA1ZThcdTA1ZGQgMC41MCBBLiIsDQog
ICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAg
ICJ0ZXh0IjogIlx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUw
NWU5XHUwNWRjIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoKykgXHUwNWQwXHUwNWRjIEJBVCsg
XHUwNWQxXHUwNWQyXHUwNWQxIHttaWN9LiBcdTA1ZDBcdTA1ZGQgXHUwNWRlXHUwNWQ1XHUwNWRj
XHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgXHUwNWUyXHUwNWQzXHUwNWQ5XHUwNWQ5
XHUwNWRmIFx1MDVkMVx1MDVkOFx1MDVkNVx1MDVlOCwgXHUwNWQ0XHUwNWU5XHUwNWQwXHUwNWU4
IFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNS4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQog
ICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1
ZDggXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1
ZTRcdTA1ZTcgKFx1MjIxMikgXHUwNWQwXHUwNWRjIFx1MDVlNFx1MDVkMyBCQVRcdTIyMTIgXHUw
NWQxXHUwNWQyXHUwNWQxIHttaWN9LiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAg
ICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVlMFx1MDVkNyBc
dTA1ZDBcdTA1ZWEge21pY30gNSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWRlLXtkb25nbGV9LCBc
dTA1ZTlcdTA1ZTBcdTA1ZDlcdTA1ZDRcdTA1ZGQgXHUwNWQxXHUwNWQyXHUwNWQ1XHUwNWQxXHUw
NWQ0IFx1MDVlOVx1MDVkNVx1MDVkY1x1MDVkN1x1MDVkZiwgXHUwNWU3XHUwNWQ1IFx1MDVlOFx1
MDVkMFx1MDVkOVx1MDVkOVx1MDVkNCBcdTA1ZDFcdTA1ZDlcdTA1ZTBcdTA1ZDlcdTA1ZDRcdTA1
ZGQuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQog
ICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWQzXHUwNWRjXHUwNWU3IFx1MDVkMFx1MDVlYSBc
dTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3LiBc
dTA1ZDRcdTA1ZGVcdTA1ZDdcdTA1ZTlcdTA1ZDEgXHUwNWRlXHUwNWQ3XHUwNWRiXHUwNWQ0IFx1
MDVlOS17ZG9uZ2xlfSBcdTA1ZDlcdTA1ZTlcdTA1ZGVcdTA1ZTIgXHUwNWQwXHUwNWVhIHttaWN9
LiIsDQogICAgICAgICAgIndhaXQiOiAibWljX2xpbmsiDQogICAgICAgIH0NCiAgICAgIF0sDQog
ICAgICAiZWFjaCI6IFsNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVlMlx1MDVl
OFx1MDVkNVx1MDVlNSBcdTA1ZDFcdTA1ZTZcdTA1ZTJcdTA1ZDMgXHUwNWQ0XHUwNWQ2XHUwNWQ0
OiB7dmFsdWV9LiBcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDMgXHUwNWQxXHUwNWQ0XHUwNWUyXHUw
NWU4XHUwNWQ1XHUwNWVhIFx1MDVkYlx1MDVkZVx1MDVkNCBcdTA1ZThcdTA1ZTlcdTA1ZWFcdTA1
ZDVcdTA1ZWEgXHUwNWU4XHUwNWQwXHUwNWQ5XHUwNWVhIFx1MDVkMVx1MDVlMlx1MDVlOFx1MDVk
NVx1MDVlNSBcdTA1ZDRcdTA1ZDZcdTA1ZDQuIFx1MDVkY1x1MDVkN1x1MDVlNSBcIlx1MDVkNFx1
MDVkMVx1MDVkMFwiLiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfQ0KICAg
ICAgXSwNCiAgICAgICJmaW5pc2giOiBbXSwNCiAgICAgICJuZWVkc19nZWFyIjogIlx1MDVkOFx1
MDVkY1x1MDVlNFx1MDVkNVx1MDVkZiBcdTA1ZTJcdTA1ZGQgV2lGaSBBbmFseXplciINCiAgICB9
LA0KICAgIHsNCiAgICAgICJpZCI6ICJyMDYtY29uZ2VzdGlvbiIsDQogICAgICAic3RhZ2UiOiA0
LA0KICAgICAgInRpdGxlIjogIlx1MDVlMlx1MDVkNVx1MDVkZVx1MDVlMSBcdTA1ZDFcdTA1ZTJc
dTA1ZThcdTA1ZDVcdTA1ZTU6IFx1MDVlOVx1MDVlN1x1MDVkOCBcdTA1ZGVcdTA1ZDVcdTA1ZGMg
XHUwNWQ0XHUwNWQ2XHUwNWU4XHUwNWRlXHUwNWVhIFx1MDVkNVx1MDVkOVx1MDVkM1x1MDVkMFx1
MDVkNSIsDQogICAgICAid2h5IjogIlx1MDVkZVx1MDVkNCBcdTA1ZTdcdTA1ZDVcdTA1ZThcdTA1
ZDQgXHUwNWRjXHUwNWQwXHUwNWQ1XHUwNWQzXHUwNWQ5XHUwNWQ1IFx1MDVkYlx1MDVlOVx1MDVk
ZVx1MDVkYlx1MDVlOVx1MDVkOVx1MDVlOCBcdTA1ZDBcdTA1ZDdcdTA1ZTggXHUwNWQxXHUwNWQw
XHUwNWQ1XHUwNWVhXHUwNWQ1IFx1MDVlMlx1MDVlOFx1MDVkNVx1MDVlNSBcdTA1ZGVcdTA1ZTJc
dTA1ZGVcdTA1ZDlcdTA1ZTEgXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVkMFx1MDVkNVx1MDVkNVx1
MDVkOVx1MDVlOCwgXHUwNWRiXHUwNWRlXHUwNWQ1IFx1MDVkMVx1MDVkMVx1MDVkOVx1MDVlYSBc
dTA1ZDBcdTA1ZDUgXHUwNWQxXHUwNWRlXHUwNWU5XHUwNWU4XHUwNWQzLiIsDQogICAgICAibW9k
ZSI6ICJyYWRpbyIsDQogICAgICAicmVjb3JkIjogdHJ1ZSwNCiAgICAgICJzZXR0bGVfcyI6IDEw
LA0KICAgICAgImdlYXIiOiBbDQogICAgICAgICJcdTA1ZTFcdTA1ZTRcdTA1ZTciLA0KICAgICAg
ICAiXHUwNWQ4XHUwNWRjXHUwNWU0XHUwNWQ1XHUwNWRmIiwNCiAgICAgICAgIlx1MDVlOFx1MDVk
MFx1MDVkNVx1MDVkOFx1MDVlOCBcdTA1ZDBcdTA1ZDUgaG90c3BvdCBcdTA1ZDFcdTA1ZTJcdTA1
ZThcdTA1ZDVcdTA1ZTUgNiINCiAgICAgIF0sDQogICAgICAic2V0dXAiOiBbDQogICAgICAgICJ7
bWljfSBcdTA1ZTJcdTA1ZGMgXHUwNWUxXHUwNWU0XHUwNWU3LCA1IFx1MDVkZVx1MDVkOFx1MDVl
OCBcdTA1ZGUte2RvbmdsZX0sIFx1MDVlMlx1MDVlOFx1MDVkNVx1MDVlNSA2LCBcdTA1ZDhcdTA1
ZGNcdTA1ZTRcdTA1ZDVcdTA1ZGYgXHUwNWRlXHUwNWQ2XHUwNWU4XHUwNWQ5XHUwNWRkIFx1MDVk
NVx1MDVkOVx1MDVkM1x1MDVkMFx1MDVkNS4iDQogICAgICBdLA0KICAgICAgInBhcmFtcyI6IHsN
CiAgICAgICAgImxpbmsiOiAiZXNwbm93IiwNCiAgICAgICAgInNyYyI6ICJ0b25lIiwNCiAgICAg
ICAgInJhdGUiOiAxNjAwMCwNCiAgICAgICAgImNvZGVjIjogImFkcGNtIiwNCiAgICAgICAgImZy
YW1lX21zIjogMjAsDQogICAgICAgICJ0eHB3ciI6IDE0LA0KICAgICAgICAiY2giOiA2DQogICAg
ICB9LA0KICAgICAgInN3ZWVwIjogbnVsbCwNCiAgICAgICJtYW51YWxfc3dlZXAiOiB7DQogICAg
ICAgICJmaWVsZCI6ICJub3RlcyIsDQogICAgICAgICJ2YWx1ZXMiOiBbDQogICAgICAgICAgIlx1
MDVlOVx1MDVlN1x1MDVkOCIsDQogICAgICAgICAgIlx1MDVlMlx1MDVkNVx1MDVkZVx1MDVlMSBc
dTA1ZDVcdTA1ZDlcdTA1ZDNcdTA1ZDBcdTA1ZDUiDQogICAgICAgIF0NCiAgICAgIH0sDQogICAg
ICAic3RlcF9zIjogMzAsDQogICAgICAic2lnbmFsIjogIm5vbmUiLA0KICAgICAgIm1ldHJpY3Mi
OiBbDQogICAgICAgICJsb3NzX3BjdCIsDQogICAgICAgICJkcm9wb3V0cyIsDQogICAgICAgICJk
cm9wb3V0X21heF9tcyIsDQogICAgICAgICJqaXR0ZXJfbXMiLA0KICAgICAgICAicnR0X21zIg0K
ICAgICAgXSwNCiAgICAgICJtYW51YWwiOiBbDQogICAgICAgICJub3RlcyINCiAgICAgIF0sDQog
ICAgICAicHJlcCI6IFsNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVk
M1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZThcdTA1ZDBcdTA1ZDVcdTA1ZDhcdTA1ZTggXHUwNWQw
XHUwNWQ1IFx1MDVkNC1ob3RzcG90IFx1MDVlMlx1MDVkNVx1MDVkMVx1MDVkMyBcdTA1ZDFcdTA1
ZTJcdTA1ZThcdTA1ZDVcdTA1ZTUgNiAoXHUwNWQxXHUwNWQzXHUwNWQ1XHUwNWU3IFx1MDVkMS1X
aUZpIEFuYWx5emVyKS4gXHUwNWQwXHUwNWRkIFx1MDVkY1x1MDVkMCwgXHUwNWQ0XHUwNWQxXHUw
NWQzXHUwNWQ5XHUwNWU3XHUwNWQ0IFx1MDVlNFx1MDVkN1x1MDVkNVx1MDVlYSBcdTA1ZGVcdTA1
ZDlcdTA1ZDlcdTA1ZTZcdTA1ZDJcdTA1ZWE6IFx1MDVlOFx1MDVlOVx1MDVkNVx1MDVkZCBcdTA1
ZDFcdTA1ZDRcdTA1ZTJcdTA1ZThcdTA1ZDVcdTA1ZWEuIiwNCiAgICAgICAgICAid2FpdCI6ICJu
ZXh0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWUwXHUw
NWVhXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWQ0LVVTQiBcdTA1
ZGUte21pY30uIiwNCiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29mZiINCiAgICAgICAgfSwN
CiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkYlx1MDVkMVx1MDVkNCBcdTA1ZDBc
dTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1
MDVlNyAoT1VUUFVUIE9GRikuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9
LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWRiXHUwNWQ1XHUwNWQ1XHUwNWRm
IFx1MDVkMVx1MDVlMVx1MDVlNFx1MDVlNyAzLjkwIFYgXHUwNWQ1XHUwNWQ0XHUwNWQyXHUwNWQx
XHUwNWRjXHUwNWVhIFx1MDVkNlx1MDVlOFx1MDVkZCAwLjUwIEEuIiwNCiAgICAgICAgICAid2Fp
dCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUw
NWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZTlcdTA1ZGMgXHUw
NWQ0XHUwNWUxXHUwNWU0XHUwNWU3ICgrKSBcdTA1ZDBcdTA1ZGMgQkFUKyBcdTA1ZDFcdTA1ZDJc
dTA1ZDEge21pY30uIFx1MDVkMFx1MDVkZCBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlc
dTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZTJcdTA1ZDNcdTA1ZDlcdTA1ZDlcdTA1ZGYgXHUwNWQx
XHUwNWQ4XHUwNWQ1XHUwNWU4LCBcdTA1ZDRcdTA1ZTlcdTA1ZDBcdTA1ZTggXHUwNWQwXHUwNWQ1
XHUwNWVhXHUwNWQ1LiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAg
ICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZTlcdTA1
ZDdcdTA1ZDVcdTA1ZTggXHUwNWU5XHUwNWRjIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoXHUy
MjEyKSBcdTA1ZDBcdTA1ZGMgXHUwNWU0XHUwNWQzIEJBVFx1MjIxMiBcdTA1ZDFcdTA1ZDJcdTA1
ZDEge21pY30uIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAgICAg
ICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWUwXHUwNWQ3IFx1MDVkMFx1MDVlYSB7
bWljfSA1IFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZGUte2RvbmdsZX0sIFx1MDVlOVx1MDVlMFx1
MDVkOVx1MDVkNFx1MDVkZCBcdTA1ZDFcdTA1ZDJcdTA1ZDVcdTA1ZDFcdTA1ZDQgXHUwNWU5XHUw
NWQ1XHUwNWRjXHUwNWQ3XHUwNWRmLCBcdTA1ZTdcdTA1ZDUgXHUwNWU4XHUwNWQwXHUwNWQ5XHUw
NWQ5XHUwNWQ0IFx1MDVkMVx1MDVkOVx1MDVlMFx1MDVkOVx1MDVkNFx1MDVkZC4iLA0KICAgICAg
ICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4
dCI6ICJcdTA1ZDRcdTA1ZDNcdTA1ZGNcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1
MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcuIFx1MDVkNFx1MDVkZVx1
MDVkN1x1MDVlOVx1MDVkMSBcdTA1ZGVcdTA1ZDdcdTA1ZGJcdTA1ZDQgXHUwNWU5LXtkb25nbGV9
IFx1MDVkOVx1MDVlOVx1MDVkZVx1MDVlMiBcdTA1ZDBcdTA1ZWEge21pY30uIiwNCiAgICAgICAg
ICAid2FpdCI6ICJtaWNfbGluayINCiAgICAgICAgfQ0KICAgICAgXSwNCiAgICAgICJlYWNoIjog
Ww0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWRlXHUwNWU2XHUwNWQxIFx1MDVk
MVx1MDVlNlx1MDVlMlx1MDVkMyBcdTA1ZDRcdTA1ZDZcdTA1ZDQ6IHt2YWx1ZX0uIiwNCiAgICAg
ICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRl
eHQiOiAiXHUwNWQxXHUwNWU2XHUwNWUyXHUwNWQzIFwiXHUwNWUyXHUwNWQ1XHUwNWRlXHUwNWUx
IFx1MDVkNVx1MDVkOVx1MDVkM1x1MDVkMFx1MDVkNVwiOiBcdTA1ZDRcdTA1ZTBcdTA1ZDcgXHUw
NWQwXHUwNWVhIFx1MDVkNFx1MDVkOFx1MDVkY1x1MDVlNFx1MDVkNVx1MDVkZiAxIFx1MDVkZVx1
MDVkOFx1MDVlOCBcdTA1ZGUte2RvbmdsZX0gXHUwNWQ1XHUwNWQ0XHUwNWU0XHUwNWUyXHUwNWRj
IFx1MDVkMVx1MDVkNSBcdTA1ZDVcdTA1ZDlcdTA1ZDNcdTA1ZDBcdTA1ZDUgNEsgXHUwNWQxXHUw
NWQ5XHUwNWQ1XHUwNWQ4XHUwNWQ5XHUwNWQ1XHUwNWQxLiBcdTA1ZDFcdTA1ZTZcdTA1ZTJcdTA1
ZDMgXCJcdTA1ZTlcdTA1ZTdcdTA1ZDhcIjogXHUwNWUyXHUwNWU2XHUwNWQ1XHUwNWU4IFx1MDVk
MFx1MDVlYSBcdTA1ZDRcdTA1ZDVcdTA1ZDVcdTA1ZDlcdTA1ZDNcdTA1ZDBcdTA1ZDUuIiwNCiAg
ICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9DQogICAgICBdLA0KICAgICAgImZpbmlz
aCI6IFsNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVlMlx1MDVlNlx1MDVkNVx1
MDVlOCBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWQ1XHUwNWQ1XHUwNWQ5XHUwNWQzXHUwNWQwXHUw
NWQ1IFx1MDVkMVx1MDVkOFx1MDVkY1x1MDVlNFx1MDVkNVx1MDVkZi4iLA0KICAgICAgICAgICJ3
YWl0IjogIm5leHQiDQogICAgICAgIH0NCiAgICAgIF0sDQogICAgICAibmVlZHNfZ2VhciI6ICJc
dTA1ZThcdTA1ZDBcdTA1ZDVcdTA1ZDhcdTA1ZTggXHUwNWQwXHUwNWQ1IGhvdHNwb3QgXHUwNWQx
XHUwNWUyXHUwNWU4XHUwNWQ1XHUwNWU1IDYiDQogICAgfSwNCiAgICB7DQogICAgICAiaWQiOiAi
cjA3LWxhdGVuY3ktY2xpY2tzIiwNCiAgICAgICJzdGFnZSI6IDQsDQogICAgICAidGl0bGUiOiAi
XHUwNWQ0XHUwNWU5XHUwNWQ0XHUwNWQ5XHUwNWQ0IFx1MDVkZVx1MDVlN1x1MDVlNlx1MDVkNCBc
dTA1ZGNcdTA1ZTdcdTA1ZTZcdTA1ZDQgKFx1MDVlN1x1MDVkY1x1MDVkOVx1MDVlN1x1MDVkOVx1
MDVkZCkiLA0KICAgICAgIndoeSI6ICJCQiBcdTA1ZGVcdTA1ZTlcdTA1ZGVcdTA1ZDlcdTA1ZTIg
XHUwNWU3XHUwNWRjXHUwNWQ5XHUwNWU3IFx1MDVkNVx1MDVkZVx1MDVkNVx1MDVkM1x1MDVkMyBc
dTA1ZGVcdTA1ZWFcdTA1ZDkgXHUwNWQ0XHUwNWQ1XHUwNWQwIFx1MDVkN1x1MDVkNVx1MDVkNlx1
MDVlOCBcdTA1ZDNcdTA1ZThcdTA1ZGEgXHUwNWQ0XHUwNWRlXHUwNWQ5XHUwNWU3XHUwNWU4XHUw
NWQ1XHUwNWU0XHUwNWQ1XHUwNWRmIFx1MDVkNVx1MDVkNFx1MDVlOFx1MDVkM1x1MDVkOVx1MDVk
NS4gXHUwNWQ0XHUwNWU2XHUwNWUyXHUwNWQzIFx1MDVkNFx1MDVlOFx1MDVkMFx1MDVlOVx1MDVk
NVx1MDVkZiAoVVNCLCBcdTA1ZDFcdTA1ZGNcdTA1ZDkgXHUwNWU4XHUwNWQzXHUwNWQ5XHUwNWQ1
KSBcdTA1ZDRcdTA1ZDVcdTA1ZDAgXHUwNWQ0XHUwNWQxXHUwNWUxXHUwNWQ5XHUwNWUxIFx1MDVl
OVx1MDVkZVx1MDVlNFx1MDVkN1x1MDVkOVx1MDVlYVx1MDVkOVx1MDVkZCBcdTA1ZGVcdTA1ZGJc
dTA1ZGMgXHUwNWU3XHUwNWQ5XHUwNWU5XHUwNWQ1XHUwNWU4LiIsDQogICAgICAibW9kZSI6ICJ1
c2IiLA0KICAgICAgInJlY29yZCI6IHRydWUsDQogICAgICAic2V0dGxlX3MiOiAxMCwNCiAgICAg
ICJnZWFyIjogWw0KICAgICAgICAiXHUwNWU4XHUwNWRlXHUwNWU3XHUwNWQ1XHUwNWRjIFx1MDVl
OVx1MDVkYyBCQiIsDQogICAgICAgICJcdTA1ZTFcdTA1ZThcdTA1ZDJcdTA1ZGMiDQogICAgICBd
LA0KICAgICAgInNldHVwIjogWw0KICAgICAgICAie21pY30gXHUwNWQxLVVTQiwgMjAgXHUwNWUx
XCJcdTA1ZGUgXHUwNWRlXHUwNWQ0XHUwNWU4XHUwNWRlXHUwNWU3XHUwNWQ1XHUwNWRjIFx1MDVl
OVx1MDVkYyBCQiwge2RvbmdsZX0gXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkMFx1MDVkN1x1MDVk
My4iDQogICAgICBdLA0KICAgICAgInBhcmFtcyI6IHsNCiAgICAgICAgInNyYyI6ICJtaWMiLA0K
ICAgICAgICAicmF0ZSI6IDE2MDAwLA0KICAgICAgICAiY29kZWMiOiAiYWRwY20iLA0KICAgICAg
ICAiZnJhbWVfbXMiOiAyMCwNCiAgICAgICAgInR4cHdyIjogMTQsDQogICAgICAgICJnYWluIjog
MTIsDQogICAgICAgICJibGVfcGh5IjogIjJtIiwNCiAgICAgICAgIndpZmlfcHMiOiAibm9uZSIN
CiAgICAgIH0sDQogICAgICAic3dlZXAiOiB7DQogICAgICAgICJrZXkiOiAibGluayIsDQogICAg
ICAgICJ2YWx1ZXMiOiBbDQogICAgICAgICAgInVzYiIsDQogICAgICAgICAgImVzcG5vdyIsDQog
ICAgICAgICAgInVkcCIsDQogICAgICAgICAgInRjcCIsDQogICAgICAgICAgImJsZSINCiAgICAg
ICAgXQ0KICAgICAgfSwNCiAgICAgICJzdGVwX3MiOiAxNSwNCiAgICAgICJzaWduYWwiOiAiY2xp
Y2tzIiwNCiAgICAgICJtZXRyaWNzIjogWw0KICAgICAgICAibGF0ZW5jeV9tcyIsDQogICAgICAg
ICJydHRfbXMiLA0KICAgICAgICAiaml0dGVyX21zIiwNCiAgICAgICAgImxvc3NfcGN0Ig0KICAg
ICAgXSwNCiAgICAgICJtYW51YWwiOiBbDQogICAgICAgICJub3RlcyINCiAgICAgIF0sDQogICAg
ICAicHJlcCI6IFsNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVkM1x1
MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUwNWRlXHUwNWQ2XHUwNWQ5XHUw
NWRmIFx1MDVkMFx1MDVlYSB7bWljfTogMy45MCBWLCBcdTA1ZDRcdTA1ZDJcdTA1ZDFcdTA1ZGNc
dTA1ZDQgMC41MCBBLCBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZDQgXHUwNWQzXHUwNWQ1
XHUwNWRjXHUwNWU3XHUwNWVhLCBcdTA1ZDdcdTA1ZDVcdTA1ZDhcdTA1ZDlcdTA1ZGQgXHUwNWUy
XHUwNWRjIEJBVCsvQkFUXHUyMjEyLiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCIsDQogICAg
ICAgICAgImNhYmxlIjogImN1dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0
ZXh0IjogIlx1MDVkNVx1MDVkM1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZGJcdTA1ZDFcdTA1ZGMg
XHUwNWQ0XHUwNWQ3XHUwNWVhXHUwNWQ1XHUwNWRhIFx1MDVkZVx1MDVkN1x1MDVkMVx1MDVlOCBc
dTA1ZDBcdTA1ZWEge21pY30gXHUwNWRjLUJCLiIsDQogICAgICAgICAgIndhaXQiOiAibWljX3Vz
Yl9vbiIsDQogICAgICAgICAgImNhYmxlIjogImN1dCINCiAgICAgICAgfSwNCiAgICAgICAgew0K
ICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZDBcdTA1ZWEge21pY30g
XHUwNWQxXHUwNWRiXHUwNWQxXHUwNWRjIFVTQiBcdTA1ZGMtQkIuIiwNCiAgICAgICAgICAid2Fp
dCI6ICJtaWNfdXNiX29uIiwNCiAgICAgICAgICAiY2FibGUiOiAicmVndWxhciINCiAgICAgICAg
fSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVlMFx1MDVkNyBcdTA1
ZDBcdTA1ZWEge21pY30gMSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWRlLXtkb25nbGV9LCBcdTA1
ZTlcdTA1ZTBcdTA1ZDlcdTA1ZDRcdTA1ZGQgXHUwNWUyXHUwNWRjIFx1MDVkNFx1MDVlOVx1MDVk
NVx1MDVkY1x1MDVkN1x1MDVkZiwgXHUwNWQxXHUwNWRjXHUwNWQ5IFx1MDVkN1x1MDVlNFx1MDVl
Nlx1MDVkOVx1MDVkZCBcdTA1ZDFcdTA1ZDlcdTA1ZTBcdTA1ZDlcdTA1ZDRcdTA1ZGQuIiwNCiAg
ICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAg
InRleHQiOiAiXHUwNWQ0XHUwNWUwXHUwNWQ3IFx1MDVkMFx1MDVlYSB7bWljfSAyMCBcdTA1ZTFc
Ilx1MDVkZSBcdTA1ZGVcdTA1ZDVcdTA1ZGMgXHUwNWQ0XHUwNWU4XHUwNWRlXHUwNWU3XHUwNWQ1
XHUwNWRjIFx1MDVlOVx1MDVkYyBCQiwgXHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVkNFx1MDVkZVx1
MDVkOVx1MDVlN1x1MDVlOFx1MDVkNVx1MDVlNFx1MDVkNVx1MDVkZiBcdTA1ZTRcdTA1ZDVcdTA1
ZTBcdTA1ZDQgXHUwNWRjXHUwNWU4XHUwNWRlXHUwNWU3XHUwNWQ1XHUwNWRjLiBcdTA1ZTJcdTA1
ZDVcdTA1ZTZcdTA1ZGVcdTA1ZWEgQkIgXHUwNWUyXHUwNWRjIDUwJSwgXHUwNWQ1XHUwNWQwXHUw
NWRjIFx1MDVlYVx1MDVlOVx1MDVlMFx1MDVkNCBcdTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDQgXHUw
NWUyXHUwNWQzIFx1MDVlMVx1MDVkNVx1MDVlMyBcdTA1ZDRcdTA1ZDFcdTA1ZDNcdTA1ZDlcdTA1
ZTdcdTA1ZDQuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAgICAg
ICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWRlXHUwNWUyXHUwNWRiXHUwNWU5XHUwNWQ5XHUw
NWQ1IFx1MDVkMFx1MDVkYyBcdTA1ZWFcdTA1ZDZcdTA1ZDlcdTA1ZDYgXHUwNWQzXHUwNWQxXHUw
NWU4IFx1MDVlMlx1MDVkMyBcdTA1ZTFcdTA1ZDVcdTA1ZTMgXHUwNWQ0XHUwNWQxXHUwNWQzXHUw
NWQ5XHUwNWU3XHUwNWQ0LiBcdTA1ZGNcdTA1ZDdcdTA1ZTUgXCJcdTA1ZDRcdTA1ZDFcdTA1ZDBc
Ii4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0NCiAgICAgIF0sDQogICAg
ICAiZmluaXNoIjogW10NCiAgICB9LA0KICAgIHsNCiAgICAgICJpZCI6ICJyMDgtcmVjb25uZWN0
IiwNCiAgICAgICJzdGFnZSI6IDQsDQogICAgICAidGl0bGUiOiAiXHUwNWQ2XHUwNWRlXHUwNWRm
IFx1MDVkN1x1MDVkOVx1MDVkMVx1MDVkNVx1MDVlOCBcdTA1ZGVcdTA1ZDdcdTA1ZDNcdTA1ZTkg
XHUwNWQwXHUwNWQ3XHUwNWU4XHUwNWQ5IFx1MDVkYlx1MDVkOVx1MDVkMVx1MDVkNVx1MDVkOSIs
DQogICAgICAid2h5IjogIlx1MDVkYlx1MDVkZVx1MDVkNCBcdTA1ZDZcdTA1ZGVcdTA1ZGYgXHUw
NWQ0XHUwNWQwXHUwNWQ1XHUwNWQzXHUwNWQ5XHUwNWQ1IFx1MDVlMFx1MDVlMlx1MDVkY1x1MDVk
ZCBcdTA1ZGJcdTA1ZTkte21pY30gXHUwNWUwXHUwNWRiXHUwNWQxXHUwNWQ0IFx1MDVkNVx1MDVl
MFx1MDVkM1x1MDVkY1x1MDVlNyAoXHUwNWUxXHUwNWQ1XHUwNWRjXHUwNWRjXHUwNWQ0IFx1MDVl
OFx1MDVkNVx1MDVlNFx1MDVlNFx1MDVlYSwgXHUwNWQwXHUwNWQ5XHUwNWU0XHUwNWQ1XHUwNWUx
KS4gXHUwNWQ0XHUwNWQ0XHUwNWU0XHUwNWUxXHUwNWU3XHUwNWQ0IFx1MDVkNFx1MDVkMFx1MDVl
OFx1MDVkNVx1MDVkYlx1MDVkNCBcdTA1ZDFcdTA1ZTZcdTA1ZTJcdTA1ZDMgXHUwNWQ0XHUwNWQ5
XHUwNWQwIFx1MDVkNlx1MDVkZVx1MDVkZiBcdTA1ZDRcdTA1ZDdcdTA1ZDlcdTA1ZDFcdTA1ZDVc
dTA1ZTggXHUwNWRlXHUwNWQ3XHUwNWQzXHUwNWU5IFx1MDVkY1x1MDVkYlx1MDVkYyBcdTA1ZTdc
dTA1ZDlcdTA1ZTlcdTA1ZDVcdTA1ZTguIiwNCiAgICAgICJtb2RlIjogInBvd2VyIiwNCiAgICAg
ICJyZWNvcmQiOiB0cnVlLA0KICAgICAgInNldHRsZV9zIjogMTAsDQogICAgICAiZ2VhciI6IFsN
CiAgICAgICAgIlx1MDVlMVx1MDVlNFx1MDVlNyINCiAgICAgIF0sDQogICAgICAic2V0dXAiOiBb
DQogICAgICAgICJ7bWljfSBcdTA1ZTJcdTA1ZGMgXHUwNWUxXHUwNWU0XHUwNWU3LCB7ZG9uZ2xl
fSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWQwXHUwNWQ3XHUwNWQzLiBcdTA1ZDRcdTA1ZDRcdTA1
ZDJcdTA1ZDNcdTA1ZThcdTA1ZDQgXHUwNWUwXHUwNWU5XHUwNWRlXHUwNWU4XHUwNWVhIFx1MDVk
MS17bWljfSBcdTA1ZGJcdTA1ZGEgXHUwNWU5XHUwNWQ0XHUwNWQ1XHUwNWQwIFx1MDVkN1x1MDVk
NVx1MDVkNlx1MDVlOCBcdTA1ZGNcdTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDUgXHUwNWU3XHUwNWQ5
XHUwNWU5XHUwNWQ1XHUwNWU4LiINCiAgICAgIF0sDQogICAgICAicGFyYW1zIjogew0KICAgICAg
ICAic3JjIjogInRvbmUiLA0KICAgICAgICAicmF0ZSI6IDE2MDAwLA0KICAgICAgICAiY29kZWMi
OiAiYWRwY20iLA0KICAgICAgICAiZnJhbWVfbXMiOiAyMCwNCiAgICAgICAgInR4cHdyIjogMTQs
DQogICAgICAgICJibGVfcGh5IjogIjJtIiwNCiAgICAgICAgIndpZmlfcHMiOiAibm9uZSINCiAg
ICAgIH0sDQogICAgICAic3dlZXAiOiB7DQogICAgICAgICJrZXkiOiAibGluayIsDQogICAgICAg
ICJ2YWx1ZXMiOiBbDQogICAgICAgICAgImVzcG5vdyIsDQogICAgICAgICAgInVkcCIsDQogICAg
ICAgICAgInRjcCIsDQogICAgICAgICAgImJsZSINCiAgICAgICAgXQ0KICAgICAgfSwNCiAgICAg
ICJzdGVwX3MiOiAzMCwNCiAgICAgICJzaWduYWwiOiAibm9uZSIsDQogICAgICAibWV0cmljcyI6
IFsNCiAgICAgICAgImRyb3BvdXRfbWF4X21zIiwNCiAgICAgICAgImRyb3BvdXRzIiwNCiAgICAg
ICAgImxvc3NfcGN0Ig0KICAgICAgXSwNCiAgICAgICJtYW51YWwiOiBbDQogICAgICAgICJub3Rl
cyINCiAgICAgIF0sDQogICAgICAicHJlcCI6IFsNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0
IjogIlx1MDVkYlx1MDVkMVx1MDVkNCBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUw
NWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoT1VUUFVUIE9GRikuIiwNCiAgICAg
ICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRl
eHQiOiAiXHUwNWRiXHUwNWQ1XHUwNWQ1XHUwNWRmIFx1MDVkMVx1MDVlMVx1MDVlNFx1MDVlNyAz
LjkwIFYgXHUwNWQ1XHUwNWQ0XHUwNWQyXHUwNWQxXHUwNWRjXHUwNWVhIFx1MDVkNlx1MDVlOFx1
MDVkZCAwLjUwIEEuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAg
ICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkMFx1MDVk
M1x1MDVkNVx1MDVkZCBcdTA1ZTlcdTA1ZGMgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3ICgrKSBc
dTA1ZDBcdTA1ZGMgQkFUKyBcdTA1ZDFcdTA1ZDJcdTA1ZDEge21pY30uIFx1MDVkMFx1MDVkZCBc
dTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZTJc
dTA1ZDNcdTA1ZDlcdTA1ZDlcdTA1ZGYgXHUwNWQxXHUwNWQ4XHUwNWQ1XHUwNWU4IFx1MDVkZVx1
MDVkMVx1MDVkM1x1MDVkOVx1MDVlN1x1MDVkNCBcdTA1ZTdcdTA1ZDVcdTA1ZDNcdTA1ZGVcdTA1
ZWEsIFx1MDVkNFx1MDVlOVx1MDVkMFx1MDVlOCBcdTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDUuIiwN
CiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAg
ICAgInRleHQiOiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVlOVx1MDVkN1x1MDVkNVx1MDVlOCBc
dTA1ZTlcdTA1ZGMgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChcdTIyMTIpIFx1MDVkMFx1MDVk
YyBcdTA1ZTRcdTA1ZDMgQkFUXHUyMjEyIFx1MDVkMVx1MDVkMlx1MDVkMSB7bWljfS4iLA0KICAg
ICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAi
dGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWRiXHUwNWQxXHUwNWRj
IFx1MDVkNFx1MDVkN1x1MDVlYVx1MDVkNVx1MDVkYSBcdTA1ZGVcdTA1ZDdcdTA1ZDFcdTA1ZTgg
XHUwNWQwXHUwNWVhIHttaWN9IFx1MDVkYy1CQi4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQi
LA0KICAgICAgICAgICJjYWJsZSI6ICJjdXQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAg
ICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZDNcdTA1ZGNcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVk
OVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBV
VCBPTikuIiwNCiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29uIiwNCiAgICAgICAgICAiY2Fi
bGUiOiAiY3V0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUw
NWQ0XHUwNWQzXHUwNWRjXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1
ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChPVVRQVVQgT04pLiIsDQogICAgICAg
ICAgIndhaXQiOiAibmV4dCIsDQogICAgICAgICAgImNhYmxlIjogInJlZ3VsYXIiDQogICAgICAg
IH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZTBcdTA1ZDcgXHUw
NWQwXHUwNWVhIHttaWN9IDEgXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkZS17ZG9uZ2xlfSwgXHUw
NWU5XHUwNWUwXHUwNWQ5XHUwNWQ0XHUwNWRkIFx1MDVlMlx1MDVkYyBcdTA1ZDRcdTA1ZTlcdTA1
ZDVcdTA1ZGNcdTA1ZDdcdTA1ZGYsIFx1MDVkMVx1MDVkY1x1MDVkOSBcdTA1ZDdcdTA1ZTRcdTA1
ZTZcdTA1ZDlcdTA1ZGQgXHUwNWQxXHUwNWQ5XHUwNWUwXHUwNWQ5XHUwNWQ0XHUwNWRkLiIsDQog
ICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAg
ICJ0ZXh0IjogIlx1MDVkNFx1MDVkZVx1MDVkN1x1MDVlOVx1MDVkMSBcdTA1ZTlcdTA1ZDVcdTA1
ZGVcdTA1ZTggXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVkNFx1MDVkMlx1MDVkM1x1MDVlOFx1MDVk
NCBcdTA1ZDEte21pY30gXHUwNWQxXHUwNWRiXHUwNWRjIFx1MDVlNlx1MDVlMlx1MDVkMywgXHUw
NWRiXHUwNWRhIFx1MDVlOVx1MDVkMFx1MDVkN1x1MDVlOFx1MDVkOSBcdTA1ZGJcdTA1ZDlcdTA1
ZDFcdTA1ZDVcdTA1ZDkgXHUwNWQ0XHUwNWQ1XHUwNWQwIFx1MDVkN1x1MDVkNVx1MDVkNlx1MDVl
OCBcdTA1ZGNcdTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDUgXHUwNWU3XHUwNWQ5XHUwNWU5XHUwNWQ1
XHUwNWU4LiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfQ0KICAgICAgXSwN
CiAgICAgICJlYWNoIjogWw0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWQxXHUw
NWQ0XHUwNWU3XHUwNWRjXHUwNWQ4XHUwNWQ0IFx1MDVkNFx1MDVkMVx1MDVkMFx1MDVkNCAoMzAg
XHUwNWU5XHUwNWUwXHUwNWQ5XHUwNWQ1XHUwNWVhKTogXHUwNWUxXHUwNWU0XHUwNWQ1XHUwNWU4
IDUgXHUwNWU5XHUwNWUwXHUwNWQ5XHUwNWQ1XHUwNWVhIFx1MDVkZVx1MDVlYVx1MDVkN1x1MDVk
OVx1MDVkY1x1MDVlYVx1MDVkNCwgXHUwNWRiXHUwNWQxXHUwNWQ0IFx1MDVkMFx1MDVlYSBcdTA1
ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3LCBcdTA1
ZTFcdTA1ZTRcdTA1ZDVcdTA1ZTggXHUwNWU5XHUwNWUwXHUwNWQ5XHUwNWQ5XHUwNWQ0IFx1MDVk
MFx1MDVkN1x1MDVlYSBcdTA1ZDVcdTA1ZDRcdTA1ZDNcdTA1ZGNcdTA1ZTcgXHUwNWU5XHUwNWQ1
XHUwNWQxLiBcdTA1ZDBcdTA1ZGMgXHUwNWVhXHUwNWQ5XHUwNWQyXHUwNWUyIFx1MDVkMS17ZG9u
Z2xlfS4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0sDQogICAgICAgIHsN
CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDBcdTA1ZGQgXHUwNWQ0XHUwNWQwXHUwNWQ1XHUwNWQz
XHUwNWQ5XHUwNWQ1IFx1MDVkY1x1MDVkMCBcdTA1ZDdcdTA1ZDZcdTA1ZTggXHUwNWUyXHUwNWQz
IFx1MDVlMVx1MDVkNVx1MDVlMyBcdTA1ZDRcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDhcdTA1ZDQs
IFx1MDVlOFx1MDVlOVx1MDVkNVx1MDVkZCBcdTA1ZDFcdTA1ZDRcdTA1ZTJcdTA1ZThcdTA1ZDVc
dTA1ZWEgXCJcdTA1ZGNcdTA1ZDAgXHUwNWQ3XHUwNWQ2XHUwNWU4XCIuIiwNCiAgICAgICAgICAi
d2FpdCI6ICJuZXh0Ig0KICAgICAgICB9DQogICAgICBdLA0KICAgICAgImZpbmlzaCI6IFtdDQog
ICAgfSwNCiAgICB7DQogICAgICAiaWQiOiAicjA5LXR4cHdyLWN1cnJlbnQiLA0KICAgICAgInN0
YWdlIjogNCwNCiAgICAgICJ0aXRsZSI6ICJcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUwNWU5
XHUwNWQ5XHUwNWQzXHUwNWQ1XHUwNWU4IFx1MDVkZVx1MDVkNVx1MDVkYyBcdTA1ZDZcdTA1ZThc
dTA1ZGQgKFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZDBcdTA1ZDdcdTA1ZDMpIiwNCiAgICAgICJ3
aHkiOiAiXHUwNWRiXHUwNWRlXHUwNWQ0IFx1MDVkYlx1MDVkYyBkQm0gXHUwNWUyXHUwNWQ1XHUw
NWRjXHUwNWQ0IFx1MDVkMVx1MDVkNlx1MDVlOFx1MDVkZC4gXHUwNWQxXHUwNWQ5XHUwNWQ3XHUw
NWQzIFx1MDVlMlx1MDVkZCBhMDQgXHUwNWU3XHUwNWQ1XHUwNWQxXHUwNWUyIFx1MDVkMFx1MDVl
YSBcdTA1ZDRcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUwNWQ0XHUwNWUwXHUwNWRlXHUwNWQ1
XHUwNWRhIFx1MDVkMVx1MDVkOVx1MDVkNVx1MDVlYVx1MDVlOCBcdTA1ZTlcdTA1ZTlcdTA1ZDVc
dTA1ZDVcdTA1ZDQgXHUwNWRjXHUwNWU5XHUwNWQzXHUwNWU4IFx1MDVkMVx1MDVkNS4iLA0KICAg
ICAgIm1vZGUiOiAicG93ZXIiLA0KICAgICAgInJlY29yZCI6IHRydWUsDQogICAgICAic2V0dGxl
X3MiOiAxNSwNCiAgICAgICJnZWFyIjogWw0KICAgICAgICAiXHUwNWUxXHUwNWU0XHUwNWU3IiwN
CiAgICAgICAgIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVl
OCBBIChcdTA1ZDZcdTA1ZThcdTA1ZGQpIiwNCiAgICAgICAgIlx1MDVkZVx1MDVkNVx1MDVkY1x1
MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIChcdTA1ZGVcdTA1ZWFcdTA1ZDcpIg0KICAg
ICAgXSwNCiAgICAgICJzZXR1cCI6IFsNCiAgICAgICAgIlx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1
ZDNcdTA1ZThcdTA1ZGEgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4
XHUwNWU4IEEsIHtkb25nbGV9IFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZDBcdTA1ZDdcdTA1ZDMs
IFx1MDVkMFx1MDVlMFx1MDVkOFx1MDVlMFx1MDVkNCBcdTA1ZGVcdTA1ZDdcdTA1ZDVcdTA1ZDFc
dTA1ZThcdTA1ZWEuIg0KICAgICAgXSwNCiAgICAgICJwYXJhbXMiOiB7DQogICAgICAgICJsaW5r
IjogImVzcG5vdyIsDQogICAgICAgICJzcmMiOiAidG9uZSIsDQogICAgICAgICJyYXRlIjogMTYw
MDAsDQogICAgICAgICJjb2RlYyI6ICJhZHBjbSIsDQogICAgICAgICJmcmFtZV9tcyI6IDIwLA0K
ICAgICAgICAiY2giOiA2DQogICAgICB9LA0KICAgICAgInN3ZWVwIjogew0KICAgICAgICAia2V5
IjogInR4cHdyIiwNCiAgICAgICAgInZhbHVlcyI6IFsNCiAgICAgICAgICAyLA0KICAgICAgICAg
IDUsDQogICAgICAgICAgOCwNCiAgICAgICAgICAxMSwNCiAgICAgICAgICAxNCwNCiAgICAgICAg
ICAxNywNCiAgICAgICAgICAyMA0KICAgICAgICBdDQogICAgICB9LA0KICAgICAgInN0ZXBfcyI6
IDE1LA0KICAgICAgInNpZ25hbCI6ICJub25lIiwNCiAgICAgICJtZXRyaWNzIjogWw0KICAgICAg
ICAicnNzaV9hdmciLA0KICAgICAgICAicnNzaV9taW4iLA0KICAgICAgICAibG9zc19wY3QiLA0K
ICAgICAgICAiaml0dGVyX21zIg0KICAgICAgXSwNCiAgICAgICJtYW51YWwiOiBbDQogICAgICAg
ICJtQV9hdmciLA0KICAgICAgICAiViIsDQogICAgICAgICJub3RlcyINCiAgICAgIF0sDQogICAg
ICAicHJlcCI6IFsNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkYlx1MDVkMVx1
MDVkNCBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1
MDVlMVx1MDVlNFx1MDVlNyAoT1VUUFVUIE9GRikuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0
Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWRiXHUwNWQ1
XHUwNWQ1XHUwNWRmIFx1MDVkMVx1MDVlMVx1MDVlNFx1MDVlNyAzLjkwIFYgXHUwNWQ1XHUwNWQ0
XHUwNWQyXHUwNWQxXHUwNWRjXHUwNWVhIFx1MDVkNlx1MDVlOFx1MDVkZCAwLjUwIEEuIiwNCiAg
ICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAg
InRleHQiOiAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4
IEE6IFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWRjXHUw
NWU5XHUwNWU3XHUwNWUyIG1BLCBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWU5XHUwNWQ3XHUwNWQ1
XHUwNWU4IFx1MDVkY1x1MDVlOVx1MDVlN1x1MDVlMiBDT00uIFx1MDVkN1x1MDVkNVx1MDVkMlx1
MDVkNCBcdTA1ZTJcdTA1ZGMgbUEgREMuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAg
ICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4
IFx1MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZTlcdTA1ZGMgXHUwNWQ0XHUwNWUxXHUwNWU0
XHUwNWU3ICgrKSBcdTA1ZDBcdTA1ZGMgXHUwNWU5XHUwNWU3XHUwNWUyIG1BIFx1MDVlOVx1MDVk
YyBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQS4iLA0K
ICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAg
ICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWRlLUNPTSBcdTA1ZTlcdTA1ZGMgXHUw
NWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgXHUwNWQwXHUw
NWRjIFx1MDVlNFx1MDVkMyBCQVQrIFx1MDVkMVx1MDVkMlx1MDVkMSB7bWljfS4iLA0KICAgICAg
ICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4
dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVlOVx1
MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKFx1MjIxMikgXHUwNWQwXHUwNWRjIFx1MDVl
NFx1MDVkMyBCQVRcdTIyMTIgXHUwNWQxXHUwNWQyXHUwNWQxIHttaWN9LiIsDQogICAgICAgICAg
IndhaXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0Ijog
Ilx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCOiBcdTA1
ZDdcdTA1ZDVcdTA1ZDJcdTA1ZDQgXHUwNWUyXHUwNWRjIFYgREMuIFx1MDVkN1x1MDVkNVx1MDVk
OCBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWUyXHUwNWRjIEJBVCssIFx1MDVkN1x1MDVk
NVx1MDVkOCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWUyXHUwNWRjIEJBVFx1MjIxMiBc
dTA1ZTlcdTA1ZGMge21pY30uIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9
LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWQ1XHUwNWQzXHUwNWQwIFx1MDVl
OVx1MDVkNFx1MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZDRcdTA1ZDdcdTA1ZWFcdTA1ZDVcdTA1ZGEg
XHUwNWRlXHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVkMFx1MDVlYSB7bWljfSBcdTA1ZGMtQkIuIiwN
CiAgICAgICAgICAid2FpdCI6ICJuZXh0IiwNCiAgICAgICAgICAiY2FibGUiOiAiY3V0Ig0KICAg
ICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWQzXHUwNWRj
XHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0
XHUwNWUxXHUwNWU0XHUwNWU3IChPVVRQVVQgT04pLiBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhc
dTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiBcdTA1ZTZcdTA1ZThcdTA1ZDlcdTA1ZGEgXHUwNWRj
XHUwNWQ0XHUwNWU4XHUwNWQwXHUwNWQ1XHUwNWVhIDMuODUgXHUwNWUyXHUwNWQzIDMuOTUgVi4i
LA0KICAgICAgICAgICJ3YWl0IjogIm1pY191c2Jfb24iLA0KICAgICAgICAgICJjYWJsZSI6ICJj
dXQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1
ZDNcdTA1ZGNcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVl
YSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBPTikuIFx1MDVkZVx1MDVkNVx1MDVk
Y1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIFx1MDVlNlx1MDVlOFx1MDVkOVx1MDVk
YSBcdTA1ZGNcdTA1ZDRcdTA1ZThcdTA1ZDBcdTA1ZDVcdTA1ZWEgMy44NSBcdTA1ZTJcdTA1ZDMg
My45NSBWLiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCIsDQogICAgICAgICAgImNhYmxlIjog
InJlZ3VsYXIiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1
ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWQwXHUwNWUwXHUwNWQ4XHUwNWUwXHUwNWQ0
IFx1MDVkNFx1MDVkN1x1MDVkOVx1MDVlNlx1MDVkNVx1MDVlMFx1MDVkOVx1MDVlYSBcdTA1ZGVc
dTA1ZDdcdTA1ZDVcdTA1ZDFcdTA1ZThcdTA1ZWEgXHUwNWRjLXttaWN9IChcdTA1ZGVcdTA1ZDdc
dTA1ZDFcdTA1ZTggVS5GTCBcdTA1ZGNcdTA1ZDdcdTA1ZDVcdTA1ZTUgXHUwNWUyXHUwNWQzIFx1
MDVkNFx1MDVlMVx1MDVkNVx1MDVlMykuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAg
ICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWQ1XHUwNWQzXHUwNWQw
IFx1MDVlOVx1MDVkMlx1MDVkZCBcdTA1ZGMte2RvbmdsZX0gXHUwNWRlXHUwNWQ3XHUwNWQ1XHUw
NWQxXHUwNWU4XHUwNWVhIFx1MDVkMFx1MDVlMFx1MDVkOFx1MDVlMFx1MDVkNCBcdTA1ZDdcdTA1
ZDlcdTA1ZTZcdTA1ZDVcdTA1ZTBcdTA1ZDlcdTA1ZWEsIFx1MDVlMlx1MDVkNVx1MDVkZVx1MDVk
M1x1MDVlYSBcdTA1ZDBcdTA1ZTBcdTA1ZGJcdTA1ZDlcdTA1ZWEuIFx1MDVkNFx1MDVkOVx1MDVk
MCBcdTA1ZTBcdTA1ZTlcdTA1ZDBcdTA1ZThcdTA1ZWEgXHUwNWRlXHUwNWQ3XHUwNWQ1XHUwNWQx
XHUwNWU4XHUwNWVhIFx1MDVkMVx1MDVkYlx1MDVkYyBcdTA1ZDRcdTA1ZDFcdTA1ZDNcdTA1ZDlc
dTA1ZTdcdTA1ZDVcdTA1ZWEuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9
LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWUwXHUwNWQ3IFx1MDVk
MFx1MDVlYSB7bWljfSAxIFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZGUte2RvbmdsZX0sIFx1MDVl
OVx1MDVlMFx1MDVkOVx1MDVkNFx1MDVkZCBcdTA1ZTJcdTA1ZGMgXHUwNWQ0XHUwNWU5XHUwNWQ1
XHUwNWRjXHUwNWQ3XHUwNWRmLCBcdTA1ZDFcdTA1ZGNcdTA1ZDkgXHUwNWQ3XHUwNWU0XHUwNWU2
XHUwNWQ5XHUwNWRkIFx1MDVkMVx1MDVkOVx1MDVlMFx1MDVkOVx1MDVkNFx1MDVkZC4iLA0KICAg
ICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0NCiAgICAgIF0sDQogICAgICAiZWFjaCI6
IFsNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkMVx1MDVkNlx1MDVkZVx1MDVk
ZiBcdTA1ZDRcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDhcdTA1ZDQgXHUwNWQ0XHUwNWUxXHUwNWVh
XHUwNWRiXHUwNWRjIFx1MDVlMlx1MDVkYyBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlc
dTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZDVcdTA1ZDZcdTA1ZGJcdTA1ZDVcdTA1ZTggXHUwNWUy
XHUwNWU4XHUwNWRhIFx1MDVkZVx1MDVkZVx1MDVkNVx1MDVlNlx1MDVlMi4gXHUwNWQxXHUwNWUx
XHUwNWQ1XHUwNWUzIFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkMyBcdTA1ZDBcdTA1ZDVcdTA1ZWFc
dTA1ZDUgKG1BKSBcdTA1ZDVcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWRlXHUwNWVhXHUwNWQ3IFx1
MDVkZVx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIChW
KS4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0NCiAgICAgIF0sDQogICAg
ICAiZmluaXNoIjogW10NCiAgICB9LA0KICAgIHsNCiAgICAgICJpZCI6ICJhMDEtcmFuZ2UtZXNw
bm93IiwNCiAgICAgICJzdGFnZSI6IDUsDQogICAgICAidGl0bGUiOiAiXHUwNWQ4XHUwNWQ1XHUw
NWQ1XHUwNWQ3IFx1MDVlN1x1MDVkNSBcdTA1ZThcdTA1ZDBcdTA1ZDlcdTA1ZDlcdTA1ZDQ6IEVT
UC1OT1ciLA0KICAgICAgIndoeSI6ICJcdTA1ZDlcdTA1ZTJcdTA1ZDMgXHUwNWQ0XHUwNWRlXHUw
NWQ1XHUwNWU2XHUwNWU4IDEwIFx1MDVlMlx1MDVkMyAxNSBcdTA1ZGVcdTA1ZDhcdTA1ZTgsIFx1
MDVkMFx1MDVkMVx1MDVkYyBcdTA1ZTJcdTA1ZGQgXHUwNWQwXHUwNWUwXHUwNWQ4XHUwNWUwXHUw
NWQ0IFx1MDVkN1x1MDVkOVx1MDVlNlx1MDVkNVx1MDVlMFx1MDVkOVx1MDVlYSBcdTA1ZDRcdTA1
ZDhcdTA1ZDVcdTA1ZDVcdTA1ZDcgXHUwNWQwXHUwNWU4XHUwNWQ1XHUwNWRhIFx1MDVkMVx1MDVk
NFx1MDVlOFx1MDVkMVx1MDVkNC4gXHUwNWRlXHUwNWQ1XHUwNWQzXHUwNWQzIFJTU0kgXHUwNWQ1
XHUwNWQwXHUwNWQ1XHUwNWQxXHUwNWQzXHUwNWRmIFx1MDVlMlx1MDVkMyAxMDAgXHUwNWRlXHUw
NWQ4XHUwNWU4IFx1MDVkYlx1MDVkM1x1MDVkOSBcdTA1ZGNcdTA1ZGVcdTA1ZTZcdTA1ZDVcdTA1
ZDAgXHUwNWQwXHUwNWQ5XHUwNWU0XHUwNWQ0IFx1MDVkNlx1MDVkNCBcdTA1ZTBcdTA1ZTlcdTA1
ZDFcdTA1ZTggXHUwNWQ1XHUwNWRlXHUwNWQ0IFx1MDVkNFx1MDVkZVx1MDVlOFx1MDVkNVx1MDVk
NVx1MDVkNy4iLA0KICAgICAgIm1vZGUiOiAicmFkaW8iLA0KICAgICAgInJlY29yZCI6IHRydWUs
DQogICAgICAic2V0dGxlX3MiOiA1LA0KICAgICAgImdlYXIiOiBbDQogICAgICAgICJcdTA1ZTFc
dTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZWEgTGlQbyBcdTA1ZTdcdTA1ZDhcdTA1ZTBcdTA1ZDQiLA0K
ICAgICAgICAiXHUwNWUxXHUwNWU4XHUwNWQ4IFx1MDVkZVx1MDVkM1x1MDVkOVx1MDVkM1x1MDVk
NCBcdTA1ZDBcdTA1ZDUgXHUwNWU2XHUwNWUyXHUwNWQzXHUwNWQ5XHUwNWRkIChcdTA1ZTZcdTA1
ZTJcdTA1ZDMgXHUyMjQ4IDAuNzUgXHUwNWRlXHUwNWQ4XHUwNWU4KSIsDQogICAgICAgICJcdTA1
ZDdcdTA1ZTZcdTA1ZDVcdTA1ZDFcdTA1ZDQgXHUwNWQwXHUwNWQ1IFx1MDVkYlx1MDVkOVx1MDVl
MVx1MDVkMCINCiAgICAgIF0sDQogICAgICAic2V0dXAiOiBbDQogICAgICAgICJ7bWljfSBcdTA1
ZTJcdTA1ZGMgXHUwNWUxXHUwNWQ1XHUwNWRjXHUwNWRjXHUwNWVhIExpUG8sIFx1MDVkMVx1MDVk
N1x1MDVkNVx1MDVlNSBcdTA1ZDFcdTA1ZTdcdTA1ZDUgXHUwNWU4XHUwNWQwXHUwNWQ5XHUwNWQ5
XHUwNWQ0LiBcdTA1ZTJcdTA1ZGQgXHUwNWQwXHUwNWUwXHUwNWQ4XHUwNWUwXHUwNWQ0IFx1MDVk
NFx1MDVkOFx1MDVkNVx1MDVkNVx1MDVkNyBcdTA1ZDBcdTA1ZThcdTA1ZDVcdTA1ZGEsIFx1MDVk
ZVx1MDVlMVx1MDVkM1x1MDVlOFx1MDVkNVx1MDVkZiBcdTA1ZGNcdTA1ZDAgXHUwNWQ5XHUwNWUx
XHUwNWU0XHUwNWQ5XHUwNWU3LiB7ZG9uZ2xlfSBcdTA1ZDEtQkIgXHUwNWRjXHUwNWQwIFx1MDVk
Nlx1MDVkNi4iDQogICAgICBdLA0KICAgICAgInBhcmFtcyI6IHsNCiAgICAgICAgImxpbmsiOiAi
ZXNwbm93IiwNCiAgICAgICAgInNyYyI6ICJ0b25lIiwNCiAgICAgICAgInJhdGUiOiAxNjAwMCwN
CiAgICAgICAgImNvZGVjIjogImFkcGNtIiwNCiAgICAgICAgImZyYW1lX21zIjogMjAsDQogICAg
ICAgICJ0eHB3ciI6IDIwLA0KICAgICAgICAiY2giOiA2DQogICAgICB9LA0KICAgICAgInN3ZWVw
IjogbnVsbCwNCiAgICAgICJtYW51YWxfc3dlZXAiOiB7DQogICAgICAgICJmaWVsZCI6ICJkaXN0
YW5jZV9tIiwNCiAgICAgICAgInZhbHVlcyI6IFsNCiAgICAgICAgICA1LA0KICAgICAgICAgIDEw
LA0KICAgICAgICAgIDIwLA0KICAgICAgICAgIDQwLA0KICAgICAgICAgIDcwLA0KICAgICAgICAg
IDEwMA0KICAgICAgICBdDQogICAgICB9LA0KICAgICAgInN0ZXBfcyI6IDIwLA0KICAgICAgInNp
Z25hbCI6ICJub25lIiwNCiAgICAgICJtZXRyaWNzIjogWw0KICAgICAgICAicnNzaV9hdmciLA0K
ICAgICAgICAicnNzaV9taW4iLA0KICAgICAgICAibG9zc19wY3QiLA0KICAgICAgICAiZHJvcG91
dHMiLA0KICAgICAgICAiZHJvcG91dF9tYXhfbXMiLA0KICAgICAgICAiaml0dGVyX21zIg0KICAg
ICAgXSwNCiAgICAgICJtYW51YWwiOiBbDQogICAgICAgICJkaXN0YW5jZV9tIiwNCiAgICAgICAg
InJhdGluZyIsDQogICAgICAgICJub3RlcyINCiAgICAgIF0sDQogICAgICAicHJlcCI6IFsNCiAg
ICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVlMFx1MDVlYVx1MDVlNyBcdTA1ZDBcdTA1
ZWEgXHUwNWRiXHUwNWQxXHUwNWRjIFx1MDVkNC1VU0IgXHUwNWRlLXttaWN9LiIsDQogICAgICAg
ICAgIndhaXQiOiAibWljX3VzYl9vZmYiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAg
ICAidGV4dCI6ICJcdTA1ZTBcdTA1ZWFcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1
MDVlNFx1MDVlNyBcdTA1ZGUte21pY30gKFx1MDVkMFx1MDVkZCBcdTA1ZGVcdTA1ZDdcdTA1ZDVc
dTA1ZDFcdTA1ZTgpLiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAg
ICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZTFcdTA1
ZDVcdTA1ZGNcdTA1ZGNcdTA1ZWEgTGlQbyBcdTA1ZDhcdTA1ZTJcdTA1ZDVcdTA1ZTBcdTA1ZDQg
KFx1MDVkZVx1MDVlMlx1MDVkYyAzLjggVikgXHUwNWRjLXttaWN9OiBcdTA1ZDBcdTA1ZDNcdTA1
ZDVcdTA1ZGQgXHUwNWRjLUJBVCssIFx1MDVlOVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZGMtQkFU
XHUyMjEyLiIsDQogICAgICAgICAgIndhaXQiOiAibWljX2xpbmsiDQogICAgICAgIH0sDQogICAg
ICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0
XHUwNWQwXHUwNWUwXHUwNWQ4XHUwNWUwXHUwNWQ0IFx1MDVkNFx1MDVkN1x1MDVkOVx1MDVlNlx1
MDVkNVx1MDVlMFx1MDVkOVx1MDVlYSBcdTA1ZGVcdTA1ZDdcdTA1ZDVcdTA1ZDFcdTA1ZThcdTA1
ZWEgXHUwNWRjLXttaWN9IChcdTA1ZGVcdTA1ZDdcdTA1ZDFcdTA1ZTggVS5GTCBcdTA1ZGNcdTA1
ZDdcdTA1ZDVcdTA1ZTUgXHUwNWUyXHUwNWQzIFx1MDVkNFx1MDVlMVx1MDVkNVx1MDVlMykuIiwN
CiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAg
ICAgInRleHQiOiAiXHUwNWQ1XHUwNWQzXHUwNWQwIFx1MDVlOVx1MDVkMlx1MDVkZCBcdTA1ZGMt
e2RvbmdsZX0gXHUwNWRlXHUwNWQ3XHUwNWQ1XHUwNWQxXHUwNWU4XHUwNWVhIFx1MDVkMFx1MDVl
MFx1MDVkOFx1MDVlMFx1MDVkNCBcdTA1ZDdcdTA1ZDlcdTA1ZTZcdTA1ZDVcdTA1ZTBcdTA1ZDlc
dTA1ZWEsIFx1MDVlMlx1MDVkNVx1MDVkZVx1MDVkM1x1MDVlYSBcdTA1ZDBcdTA1ZTBcdTA1ZGJc
dTA1ZDlcdTA1ZWEuIFx1MDVkNFx1MDVkOVx1MDVkMCBcdTA1ZTBcdTA1ZTlcdTA1ZDBcdTA1ZThc
dTA1ZWEgXHUwNWRlXHUwNWQ3XHUwNWQ1XHUwNWQxXHUwNWU4XHUwNWVhIFx1MDVkMVx1MDVkYlx1
MDVkYyBcdTA1ZDRcdTA1ZDFcdTA1ZDNcdTA1ZDlcdTA1ZTdcdTA1ZDVcdTA1ZWEuIiwNCiAgICAg
ICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRl
eHQiOiAiXHUwNWU5XHUwNWQ5XHUwNWRkIFx1MDVkMFx1MDVlYSBCQiBcdTA1ZDFcdTA1ZGVcdTA1
ZTdcdTA1ZDVcdTA1ZGQgXHUwNWU3XHUwNWQxXHUwNWQ1XHUwNWUyIFx1MDVkMVx1MDVkN1x1MDVk
NVx1MDVlNSAoXHUwNWQ3XHUwNWU2XHUwNWU4LCBcdTA1ZDdcdTA1ZTBcdTA1ZDlcdTA1ZDQgXHUw
NWQwXHUwNWQ1IFx1MDVlOVx1MDVkMVx1MDVkOVx1MDVkYyBcdTA1ZDBcdTA1ZThcdTA1ZDVcdTA1
ZGEpLCB7ZG9uZ2xlfSBcdTA1ZGVcdTA1ZDdcdTA1ZDVcdTA1ZDFcdTA1ZTggXHUwNWQxXHUwNWQ1
IFx1MDVkNVx1MDVkZVx1MDVkNVx1MDVkMlx1MDVkMVx1MDVkNCAxIFx1MDVkZVx1MDVkOFx1MDVl
OC4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0NCiAgICAgIF0sDQogICAg
ICAiZWFjaCI6IFsNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVlMFx1
MDVkNyBcdTA1ZDBcdTA1ZWEge21pY30ge3ZhbHVlfSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWRl
LXtkb25nbGV9LCBcdTA1ZDFcdTA1ZDJcdTA1ZDVcdTA1ZDFcdTA1ZDQgMSBcdTA1ZGVcdTA1ZDhc
dTA1ZTggKFx1MDVkYlx1MDVkOVx1MDVlMVx1MDVkMCBcdTA1ZDBcdTA1ZDUgXHUwNWQ3XHUwNWU2
XHUwNWQ1XHUwNWQxXHUwNWQ0KSwgXHUwNWQwXHUwNWUwXHUwNWQ4XHUwNWUwXHUwNWQ0IFx1MDVk
MFx1MDVlMFx1MDVkYlx1MDVkOVx1MDVlYS4gXHUwNWRlXHUwNWUyXHUwNWRjIDIwIFx1MDVkZVx1
MDVkOFx1MDVlOCBcdTA1ZGVcdTA1ZDVcdTA1ZWFcdTA1ZTggXHUwNWRjXHUwNWRlXHUwNWQzXHUw
NWQ1XHUwNWQzIFx1MDVkMVx1MDVlNlx1MDVlMlx1MDVkM1x1MDVkOVx1MDVkZC4iLA0KICAgICAg
ICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4
dCI6ICJcdTA1ZDdcdTA1ZDZcdTA1ZDVcdTA1ZTggXHUwNWRjLUJCIFx1MDVkNVx1MDVkY1x1MDVk
N1x1MDVlNSBcIlx1MDVkNFx1MDVkMVx1MDVkMFwiLiBcdTA1ZDBcdTA1ZDdcdTA1ZThcdTA1ZDkg
XHUwNWQ0XHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQ4XHUwNWQ0IFx1MDVkNFx1MDVkMFx1MDVkNlx1
MDVkZiBcdTA1ZDVcdTA1ZWFcdTA1ZGYgXHUwNWU2XHUwNWQ5XHUwNWQ1XHUwNWRmIDEgXHUwNWUy
XHUwNWQzIDUgXHUwNWRjXHUwNWU0XHUwNWQ5IFx1MDVkNFx1MDVlN1x1MDVkOFx1MDVkOVx1MDVl
Mlx1MDVkNVx1MDVlYS4gXHUwNWQwXHUwNWRkIFx1MDVkMFx1MDVkOVx1MDVkZiBcdTA1ZTdcdTA1
ZTlcdTA1ZTggXHUwNWQxXHUwNWRiXHUwNWRjXHUwNWRjIChcdTA1ZDBcdTA1ZDVcdTA1ZDFcdTA1
ZDNcdTA1ZGYgMTAwJSksIFx1MDVkY1x1MDVkN1x1MDVlNSBcIlx1MDVlMlx1MDVlNlx1MDVkNVx1
MDVlOCBcdTA1ZDFcdTA1ZDNcdTA1ZDlcdTA1ZTdcdTA1ZDRcIjogXHUwNWQ0XHUwNWQ4XHUwNWQ1
XHUwNWQ1XHUwNWQ3IFx1MDVkNFx1MDVkNVx1MDVkMCBcdTA1ZDRcdTA1ZTZcdTA1ZTJcdTA1ZDMg
XHUwNWQ0XHUwNWU3XHUwNWQ1XHUwNWQzXHUwNWRkLiIsDQogICAgICAgICAgIndhaXQiOiAibmV4
dCINCiAgICAgICAgfQ0KICAgICAgXSwNCiAgICAgICJmaW5pc2giOiBbDQogICAgICAgIHsNCiAg
ICAgICAgICAidGV4dCI6ICJcdTA1ZTBcdTA1ZWFcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkNFx1
MDVlMVx1MDVkNVx1MDVkY1x1MDVkY1x1MDVkNCBcdTA1ZGUte21pY30gXHUwNWQ1XHUwNWQ0XHUw
NWQ3XHUwNWQ2XHUwNWU4IFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUw
NWRjXHUwNWU0XHUwNWQzXHUwNWQ5XHUwNWRkIFx1MDVkY1x1MDVlNFx1MDVlMFx1MDVkOSBcdTA1
ZDRcdTA1ZDFcdTA1ZDNcdTA1ZDlcdTA1ZTdcdTA1ZDQgXHUwNWQ0XHUwNWQxXHUwNWQwXHUwNWQ0
LiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfQ0KICAgICAgXQ0KICAgIH0s
DQogICAgew0KICAgICAgImlkIjogImEwMi1yYW5nZS11ZHAiLA0KICAgICAgInN0YWdlIjogNSwN
CiAgICAgICJ0aXRsZSI6ICJcdTA1ZDhcdTA1ZDVcdTA1ZDVcdTA1ZDcgXHUwNWU3XHUwNWQ1IFx1
MDVlOFx1MDVkMFx1MDVkOVx1MDVkOVx1MDVkNDogV2lGaSBVRFAiLA0KICAgICAgIndoeSI6ICJc
dTA1ZDlcdTA1ZTJcdTA1ZDMgXHUwNWQ0XHUwNWRlXHUwNWQ1XHUwNWU2XHUwNWU4IDEwIFx1MDVl
Mlx1MDVkMyAxNSBcdTA1ZGVcdTA1ZDhcdTA1ZTgsIFx1MDVkMFx1MDVkMVx1MDVkYyBcdTA1ZTJc
dTA1ZGQgXHUwNWQwXHUwNWUwXHUwNWQ4XHUwNWUwXHUwNWQ0IFx1MDVkN1x1MDVkOVx1MDVlNlx1
MDVkNVx1MDVlMFx1MDVkOVx1MDVlYSBcdTA1ZDRcdTA1ZDhcdTA1ZDVcdTA1ZDVcdTA1ZDcgXHUw
NWQwXHUwNWU4XHUwNWQ1XHUwNWRhIFx1MDVkMVx1MDVkNFx1MDVlOFx1MDVkMVx1MDVkNC4gXHUw
NWRlXHUwNWQ1XHUwNWQzXHUwNWQzIFJTU0kgXHUwNWQ1XHUwNWQwXHUwNWQ1XHUwNWQxXHUwNWQz
XHUwNWRmIFx1MDVlMlx1MDVkMyAxMDAgXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkYlx1MDVkM1x1
MDVkOSBcdTA1ZGNcdTA1ZGVcdTA1ZTZcdTA1ZDVcdTA1ZDAgXHUwNWQwXHUwNWQ5XHUwNWU0XHUw
NWQ0IFx1MDVkNlx1MDVkNCBcdTA1ZTBcdTA1ZTlcdTA1ZDFcdTA1ZTggXHUwNWQ1XHUwNWRlXHUw
NWQ0IFx1MDVkNFx1MDVkZVx1MDVlOFx1MDVkNVx1MDVkNVx1MDVkNy4iLA0KICAgICAgIm1vZGUi
OiAicmFkaW8iLA0KICAgICAgInJlY29yZCI6IHRydWUsDQogICAgICAic2V0dGxlX3MiOiA1LA0K
ICAgICAgImdlYXIiOiBbDQogICAgICAgICJcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZWEg
TGlQbyBcdTA1ZTdcdTA1ZDhcdTA1ZTBcdTA1ZDQiLA0KICAgICAgICAiXHUwNWUxXHUwNWU4XHUw
NWQ4IFx1MDVkZVx1MDVkM1x1MDVkOVx1MDVkM1x1MDVkNCBcdTA1ZDBcdTA1ZDUgXHUwNWU2XHUw
NWUyXHUwNWQzXHUwNWQ5XHUwNWRkIChcdTA1ZTZcdTA1ZTJcdTA1ZDMgXHUyMjQ4IDAuNzUgXHUw
NWRlXHUwNWQ4XHUwNWU4KSIsDQogICAgICAgICJcdTA1ZDdcdTA1ZTZcdTA1ZDVcdTA1ZDFcdTA1
ZDQgXHUwNWQwXHUwNWQ1IFx1MDVkYlx1MDVkOVx1MDVlMVx1MDVkMCINCiAgICAgIF0sDQogICAg
ICAic2V0dXAiOiBbDQogICAgICAgICJ7bWljfSBcdTA1ZTJcdTA1ZGMgXHUwNWUxXHUwNWQ1XHUw
NWRjXHUwNWRjXHUwNWVhIExpUG8sIFx1MDVkMVx1MDVkN1x1MDVkNVx1MDVlNSBcdTA1ZDFcdTA1
ZTdcdTA1ZDUgXHUwNWU4XHUwNWQwXHUwNWQ5XHUwNWQ5XHUwNWQ0LiBcdTA1ZTJcdTA1ZGQgXHUw
NWQwXHUwNWUwXHUwNWQ4XHUwNWUwXHUwNWQ0IFx1MDVkNFx1MDVkOFx1MDVkNVx1MDVkNVx1MDVk
NyBcdTA1ZDBcdTA1ZThcdTA1ZDVcdTA1ZGEsIFx1MDVkZVx1MDVlMVx1MDVkM1x1MDVlOFx1MDVk
NVx1MDVkZiBcdTA1ZGNcdTA1ZDAgXHUwNWQ5XHUwNWUxXHUwNWU0XHUwNWQ5XHUwNWU3LiB7ZG9u
Z2xlfSBcdTA1ZDEtQkIgXHUwNWRjXHUwNWQwIFx1MDVkNlx1MDVkNi4iDQogICAgICBdLA0KICAg
ICAgInBhcmFtcyI6IHsNCiAgICAgICAgImxpbmsiOiAidWRwIiwNCiAgICAgICAgInNyYyI6ICJ0
b25lIiwNCiAgICAgICAgInJhdGUiOiAxNjAwMCwNCiAgICAgICAgImNvZGVjIjogImFkcGNtIiwN
CiAgICAgICAgImZyYW1lX21zIjogMjAsDQogICAgICAgICJ0eHB3ciI6IDIwLA0KICAgICAgICAi
Y2giOiA2LA0KICAgICAgICAid2lmaV9wcyI6ICJub25lIg0KICAgICAgfSwNCiAgICAgICJzd2Vl
cCI6IG51bGwsDQogICAgICAibWFudWFsX3N3ZWVwIjogew0KICAgICAgICAiZmllbGQiOiAiZGlz
dGFuY2VfbSIsDQogICAgICAgICJ2YWx1ZXMiOiBbDQogICAgICAgICAgNSwNCiAgICAgICAgICAx
MCwNCiAgICAgICAgICAyMCwNCiAgICAgICAgICA0MCwNCiAgICAgICAgICA3MCwNCiAgICAgICAg
ICAxMDANCiAgICAgICAgXQ0KICAgICAgfSwNCiAgICAgICJzdGVwX3MiOiAyMCwNCiAgICAgICJz
aWduYWwiOiAibm9uZSIsDQogICAgICAibWV0cmljcyI6IFsNCiAgICAgICAgInJzc2lfYXZnIiwN
CiAgICAgICAgInJzc2lfbWluIiwNCiAgICAgICAgImxvc3NfcGN0IiwNCiAgICAgICAgImRyb3Bv
dXRzIiwNCiAgICAgICAgImRyb3BvdXRfbWF4X21zIiwNCiAgICAgICAgImppdHRlcl9tcyIsDQog
ICAgICAgICJydHRfbXMiDQogICAgICBdLA0KICAgICAgIm1hbnVhbCI6IFsNCiAgICAgICAgImRp
c3RhbmNlX20iLA0KICAgICAgICAicmF0aW5nIiwNCiAgICAgICAgIm5vdGVzIg0KICAgICAgXSwN
CiAgICAgICJwcmVwIjogWw0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWUwXHUw
NWVhXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWQ0LVVTQiBcdTA1
ZGUte21pY30uIiwNCiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29mZiINCiAgICAgICAgfSwN
CiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVlMFx1MDVlYVx1MDVlNyBcdTA1ZDBc
dTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVkZS17bWljfSAoXHUwNWQwXHUwNWRk
IFx1MDVkZVx1MDVkN1x1MDVkNVx1MDVkMVx1MDVlOCkuIiwNCiAgICAgICAgICAid2FpdCI6ICJu
ZXh0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUw
NWQxXHUwNWU4IFx1MDVlMVx1MDVkNVx1MDVkY1x1MDVkY1x1MDVlYSBMaVBvIFx1MDVkOFx1MDVl
Mlx1MDVkNVx1MDVlMFx1MDVkNCAoXHUwNWRlXHUwNWUyXHUwNWRjIDMuOCBWKSBcdTA1ZGMte21p
Y306IFx1MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZGMtQkFUKywgXHUwNWU5XHUwNWQ3XHUw
NWQ1XHUwNWU4IFx1MDVkYy1CQVRcdTIyMTIuIiwNCiAgICAgICAgICAid2FpdCI6ICJtaWNfbGlu
ayINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVk
M1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZDBcdTA1ZTBcdTA1ZDhcdTA1ZTBcdTA1ZDQgXHUwNWQ0
XHUwNWQ3XHUwNWQ5XHUwNWU2XHUwNWQ1XHUwNWUwXHUwNWQ5XHUwNWVhIFx1MDVkZVx1MDVkN1x1
MDVkNVx1MDVkMVx1MDVlOFx1MDVlYSBcdTA1ZGMte21pY30gKFx1MDVkZVx1MDVkN1x1MDVkMVx1
MDVlOCBVLkZMIFx1MDVkY1x1MDVkN1x1MDVkNVx1MDVlNSBcdTA1ZTJcdTA1ZDMgXHUwNWQ0XHUw
NWUxXHUwNWQ1XHUwNWUzKS4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0s
DQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5
XHUwNWQyXHUwNWRkIFx1MDVkYy17ZG9uZ2xlfSBcdTA1ZGVcdTA1ZDdcdTA1ZDVcdTA1ZDFcdTA1
ZThcdTA1ZWEgXHUwNWQwXHUwNWUwXHUwNWQ4XHUwNWUwXHUwNWQ0IFx1MDVkN1x1MDVkOVx1MDVl
Nlx1MDVkNVx1MDVlMFx1MDVkOVx1MDVlYSwgXHUwNWUyXHUwNWQ1XHUwNWRlXHUwNWQzXHUwNWVh
IFx1MDVkMFx1MDVlMFx1MDVkYlx1MDVkOVx1MDVlYS4gXHUwNWQ0XHUwNWQ5XHUwNWQwIFx1MDVl
MFx1MDVlOVx1MDVkMFx1MDVlOFx1MDVlYSBcdTA1ZGVcdTA1ZDdcdTA1ZDVcdTA1ZDFcdTA1ZThc
dTA1ZWEgXHUwNWQxXHUwNWRiXHUwNWRjIFx1MDVkNFx1MDVkMVx1MDVkM1x1MDVkOVx1MDVlN1x1
MDVkNVx1MDVlYS4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0sDQogICAg
ICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZTlcdTA1ZDlcdTA1ZGQgXHUwNWQwXHUwNWVh
IEJCIFx1MDVkMVx1MDVkZVx1MDVlN1x1MDVkNVx1MDVkZCBcdTA1ZTdcdTA1ZDFcdTA1ZDVcdTA1
ZTIgXHUwNWQxXHUwNWQ3XHUwNWQ1XHUwNWU1IChcdTA1ZDdcdTA1ZTZcdTA1ZTgsIFx1MDVkN1x1
MDVlMFx1MDVkOVx1MDVkNCBcdTA1ZDBcdTA1ZDUgXHUwNWU5XHUwNWQxXHUwNWQ5XHUwNWRjIFx1
MDVkMFx1MDVlOFx1MDVkNVx1MDVkYSksIHtkb25nbGV9IFx1MDVkZVx1MDVkN1x1MDVkNVx1MDVk
MVx1MDVlOCBcdTA1ZDFcdTA1ZDUgXHUwNWQ1XHUwNWRlXHUwNWQ1XHUwNWQyXHUwNWQxXHUwNWQ0
IDEgXHUwNWRlXHUwNWQ4XHUwNWU4LiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAg
ICAgfQ0KICAgICAgXSwNCiAgICAgICJlYWNoIjogWw0KICAgICAgICB7DQogICAgICAgICAgInRl
eHQiOiAiXHUwNWQ0XHUwNWUwXHUwNWQ3IFx1MDVkMFx1MDVlYSB7bWljfSB7dmFsdWV9IFx1MDVk
ZVx1MDVkOFx1MDVlOCBcdTA1ZGUte2RvbmdsZX0sIFx1MDVkMVx1MDVkMlx1MDVkNVx1MDVkMVx1
MDVkNCAxIFx1MDVkZVx1MDVkOFx1MDVlOCAoXHUwNWRiXHUwNWQ5XHUwNWUxXHUwNWQwIFx1MDVk
MFx1MDVkNSBcdTA1ZDdcdTA1ZTZcdTA1ZDVcdTA1ZDFcdTA1ZDQpLCBcdTA1ZDBcdTA1ZTBcdTA1
ZDhcdTA1ZTBcdTA1ZDQgXHUwNWQwXHUwNWUwXHUwNWRiXHUwNWQ5XHUwNWVhLiBcdTA1ZGVcdTA1
ZTJcdTA1ZGMgMjAgXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkZVx1MDVkNVx1MDVlYVx1MDVlOCBc
dTA1ZGNcdTA1ZGVcdTA1ZDNcdTA1ZDVcdTA1ZDMgXHUwNWQxXHUwNWU2XHUwNWUyXHUwNWQzXHUw
NWQ5XHUwNWRkLiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAgICAg
ICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkNlx1MDVkNVx1MDVlOCBcdTA1ZGMt
QkIgXHUwNWQ1XHUwNWRjXHUwNWQ3XHUwNWU1IFwiXHUwNWQ0XHUwNWQxXHUwNWQwXCIuIFx1MDVk
MFx1MDVkN1x1MDVlOFx1MDVkOSBcdTA1ZDRcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDhcdTA1ZDQg
XHUwNWQ0XHUwNWQwXHUwNWQ2XHUwNWRmIFx1MDVkNVx1MDVlYVx1MDVkZiBcdTA1ZTZcdTA1ZDlc
dTA1ZDVcdTA1ZGYgMSBcdTA1ZTJcdTA1ZDMgNSBcdTA1ZGNcdTA1ZTRcdTA1ZDkgXHUwNWQ0XHUw
NWU3XHUwNWQ4XHUwNWQ5XHUwNWUyXHUwNWQ1XHUwNWVhLiBcdTA1ZDBcdTA1ZGQgXHUwNWQwXHUw
NWQ5XHUwNWRmIFx1MDVlN1x1MDVlOVx1MDVlOCBcdTA1ZDFcdTA1ZGJcdTA1ZGNcdTA1ZGMgKFx1
MDVkMFx1MDVkNVx1MDVkMVx1MDVkM1x1MDVkZiAxMDAlKSwgXHUwNWRjXHUwNWQ3XHUwNWU1IFwi
XHUwNWUyXHUwNWU2XHUwNWQ1XHUwNWU4IFx1MDVkMVx1MDVkM1x1MDVkOVx1MDVlN1x1MDVkNFwi
OiBcdTA1ZDRcdTA1ZDhcdTA1ZDVcdTA1ZDVcdTA1ZDcgXHUwNWQ0XHUwNWQ1XHUwNWQwIFx1MDVk
NFx1MDVlNlx1MDVlMlx1MDVkMyBcdTA1ZDRcdTA1ZTdcdTA1ZDVcdTA1ZDNcdTA1ZGQuIiwNCiAg
ICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9DQogICAgICBdLA0KICAgICAgImZpbmlz
aCI6IFsNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVlMFx1MDVlYVx1MDVlNyBc
dTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWQ1XHUwNWRjXHUwNWRjXHUwNWQ0IFx1MDVkZS17
bWljfSBcdTA1ZDVcdTA1ZDRcdTA1ZDdcdTA1ZDZcdTA1ZTggXHUwNWQwXHUwNWVhIFx1MDVkNFx1
MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZGNcdTA1ZTRcdTA1ZDNcdTA1ZDlcdTA1ZGQgXHUwNWRjXHUw
NWU0XHUwNWUwXHUwNWQ5IFx1MDVkNFx1MDVkMVx1MDVkM1x1MDVkOVx1MDVlN1x1MDVkNCBcdTA1
ZDRcdTA1ZDFcdTA1ZDBcdTA1ZDQuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAg
ICB9DQogICAgICBdDQogICAgfSwNCiAgICB7DQogICAgICAiaWQiOiAiYTAzLXJhbmdlLWJsZSIs
DQogICAgICAic3RhZ2UiOiA1LA0KICAgICAgInRpdGxlIjogIlx1MDVkOFx1MDVkNVx1MDVkNVx1
MDVkNyBcdTA1ZTdcdTA1ZDUgXHUwNWU4XHUwNWQwXHUwNWQ5XHUwNWQ5XHUwNWQ0OiBCTEUgMk0i
LA0KICAgICAgIndoeSI6ICJcdTA1ZDlcdTA1ZTJcdTA1ZDMgXHUwNWQ0XHUwNWRlXHUwNWQ1XHUw
NWU2XHUwNWU4IDEwIFx1MDVlMlx1MDVkMyAxNSBcdTA1ZGVcdTA1ZDhcdTA1ZTgsIFx1MDVkMFx1
MDVkMVx1MDVkYyBcdTA1ZTJcdTA1ZGQgXHUwNWQwXHUwNWUwXHUwNWQ4XHUwNWUwXHUwNWQ0IFx1
MDVkN1x1MDVkOVx1MDVlNlx1MDVkNVx1MDVlMFx1MDVkOVx1MDVlYSBcdTA1ZDRcdTA1ZDhcdTA1
ZDVcdTA1ZDVcdTA1ZDcgXHUwNWQwXHUwNWU4XHUwNWQ1XHUwNWRhIFx1MDVkMVx1MDVkNFx1MDVl
OFx1MDVkMVx1MDVkNC4gXHUwNWRlXHUwNWQ1XHUwNWQzXHUwNWQzIFJTU0kgXHUwNWQ1XHUwNWQw
XHUwNWQ1XHUwNWQxXHUwNWQzXHUwNWRmIFx1MDVlMlx1MDVkMyAxMDAgXHUwNWRlXHUwNWQ4XHUw
NWU4IFx1MDVkYlx1MDVkM1x1MDVkOSBcdTA1ZGNcdTA1ZGVcdTA1ZTZcdTA1ZDVcdTA1ZDAgXHUw
NWQwXHUwNWQ5XHUwNWU0XHUwNWQ0IFx1MDVkNlx1MDVkNCBcdTA1ZTBcdTA1ZTlcdTA1ZDFcdTA1
ZTggXHUwNWQ1XHUwNWRlXHUwNWQ0IFx1MDVkNFx1MDVkZVx1MDVlOFx1MDVkNVx1MDVkNVx1MDVk
Ny4iLA0KICAgICAgIm1vZGUiOiAicmFkaW8iLA0KICAgICAgInJlY29yZCI6IHRydWUsDQogICAg
ICAic2V0dGxlX3MiOiA1LA0KICAgICAgImdlYXIiOiBbDQogICAgICAgICJcdTA1ZTFcdTA1ZDVc
dTA1ZGNcdTA1ZGNcdTA1ZWEgTGlQbyBcdTA1ZTdcdTA1ZDhcdTA1ZTBcdTA1ZDQiLA0KICAgICAg
ICAiXHUwNWUxXHUwNWU4XHUwNWQ4IFx1MDVkZVx1MDVkM1x1MDVkOVx1MDVkM1x1MDVkNCBcdTA1
ZDBcdTA1ZDUgXHUwNWU2XHUwNWUyXHUwNWQzXHUwNWQ5XHUwNWRkIChcdTA1ZTZcdTA1ZTJcdTA1
ZDMgXHUyMjQ4IDAuNzUgXHUwNWRlXHUwNWQ4XHUwNWU4KSIsDQogICAgICAgICJcdTA1ZDdcdTA1
ZTZcdTA1ZDVcdTA1ZDFcdTA1ZDQgXHUwNWQwXHUwNWQ1IFx1MDVkYlx1MDVkOVx1MDVlMVx1MDVk
MCINCiAgICAgIF0sDQogICAgICAic2V0dXAiOiBbDQogICAgICAgICJ7bWljfSBcdTA1ZTJcdTA1
ZGMgXHUwNWUxXHUwNWQ1XHUwNWRjXHUwNWRjXHUwNWVhIExpUG8sIFx1MDVkMVx1MDVkN1x1MDVk
NVx1MDVlNSBcdTA1ZDFcdTA1ZTdcdTA1ZDUgXHUwNWU4XHUwNWQwXHUwNWQ5XHUwNWQ5XHUwNWQ0
LiBcdTA1ZTJcdTA1ZGQgXHUwNWQwXHUwNWUwXHUwNWQ4XHUwNWUwXHUwNWQ0IFx1MDVkNFx1MDVk
OFx1MDVkNVx1MDVkNVx1MDVkNyBcdTA1ZDBcdTA1ZThcdTA1ZDVcdTA1ZGEsIFx1MDVkZVx1MDVl
MVx1MDVkM1x1MDVlOFx1MDVkNVx1MDVkZiBcdTA1ZGNcdTA1ZDAgXHUwNWQ5XHUwNWUxXHUwNWU0
XHUwNWQ5XHUwNWU3LiB7ZG9uZ2xlfSBcdTA1ZDEtQkIgXHUwNWRjXHUwNWQwIFx1MDVkNlx1MDVk
Ni4iDQogICAgICBdLA0KICAgICAgInBhcmFtcyI6IHsNCiAgICAgICAgImxpbmsiOiAiYmxlIiwN
CiAgICAgICAgInNyYyI6ICJ0b25lIiwNCiAgICAgICAgInJhdGUiOiAxNjAwMCwNCiAgICAgICAg
ImNvZGVjIjogImFkcGNtIiwNCiAgICAgICAgImZyYW1lX21zIjogMjAsDQogICAgICAgICJ0eHB3
ciI6IDIwLA0KICAgICAgICAiYmxlX3BoeSI6ICIybSINCiAgICAgIH0sDQogICAgICAic3dlZXAi
OiBudWxsLA0KICAgICAgIm1hbnVhbF9zd2VlcCI6IHsNCiAgICAgICAgImZpZWxkIjogImRpc3Rh
bmNlX20iLA0KICAgICAgICAidmFsdWVzIjogWw0KICAgICAgICAgIDUsDQogICAgICAgICAgMTAs
DQogICAgICAgICAgMjAsDQogICAgICAgICAgNDAsDQogICAgICAgICAgNzAsDQogICAgICAgICAg
MTAwDQogICAgICAgIF0NCiAgICAgIH0sDQogICAgICAic3RlcF9zIjogMjAsDQogICAgICAic2ln
bmFsIjogIm5vbmUiLA0KICAgICAgIm1ldHJpY3MiOiBbDQogICAgICAgICJyc3NpX2F2ZyIsDQog
ICAgICAgICJyc3NpX21pbiIsDQogICAgICAgICJsb3NzX3BjdCIsDQogICAgICAgICJkcm9wb3V0
cyIsDQogICAgICAgICJkcm9wb3V0X21heF9tcyIsDQogICAgICAgICJqaXR0ZXJfbXMiDQogICAg
ICBdLA0KICAgICAgIm1hbnVhbCI6IFsNCiAgICAgICAgImRpc3RhbmNlX20iLA0KICAgICAgICAi
cmF0aW5nIiwNCiAgICAgICAgIm5vdGVzIg0KICAgICAgXSwNCiAgICAgICJwcmVwIjogWw0KICAg
ICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWUwXHUwNWVhXHUwNWU3IFx1MDVkMFx1MDVl
YSBcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWQ0LVVTQiBcdTA1ZGUte21pY30uIiwNCiAgICAgICAg
ICAid2FpdCI6ICJtaWNfdXNiX29mZiINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAg
ICJ0ZXh0IjogIlx1MDVlMFx1MDVlYVx1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUw
NWU0XHUwNWU3IFx1MDVkZS17bWljfSAoXHUwNWQwXHUwNWRkIFx1MDVkZVx1MDVkN1x1MDVkNVx1
MDVkMVx1MDVlOCkuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAg
ICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVlMVx1MDVk
NVx1MDVkY1x1MDVkY1x1MDVlYSBMaVBvIFx1MDVkOFx1MDVlMlx1MDVkNVx1MDVlMFx1MDVkNCAo
XHUwNWRlXHUwNWUyXHUwNWRjIDMuOCBWKSBcdTA1ZGMte21pY306IFx1MDVkMFx1MDVkM1x1MDVk
NVx1MDVkZCBcdTA1ZGMtQkFUKywgXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVkYy1CQVRc
dTIyMTIuIiwNCiAgICAgICAgICAid2FpdCI6ICJtaWNfbGluayINCiAgICAgICAgfSwNCiAgICAg
ICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVkM1x1MDVkMCBcdTA1ZTlcdTA1ZDRc
dTA1ZDBcdTA1ZTBcdTA1ZDhcdTA1ZTBcdTA1ZDQgXHUwNWQ0XHUwNWQ3XHUwNWQ5XHUwNWU2XHUw
NWQ1XHUwNWUwXHUwNWQ5XHUwNWVhIFx1MDVkZVx1MDVkN1x1MDVkNVx1MDVkMVx1MDVlOFx1MDVl
YSBcdTA1ZGMte21pY30gKFx1MDVkZVx1MDVkN1x1MDVkMVx1MDVlOCBVLkZMIFx1MDVkY1x1MDVk
N1x1MDVkNVx1MDVlNSBcdTA1ZTJcdTA1ZDMgXHUwNWQ0XHUwNWUxXHUwNWQ1XHUwNWUzKS4iLA0K
ICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAg
ICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQyXHUwNWRkIFx1MDVkYy17
ZG9uZ2xlfSBcdTA1ZGVcdTA1ZDdcdTA1ZDVcdTA1ZDFcdTA1ZThcdTA1ZWEgXHUwNWQwXHUwNWUw
XHUwNWQ4XHUwNWUwXHUwNWQ0IFx1MDVkN1x1MDVkOVx1MDVlNlx1MDVkNVx1MDVlMFx1MDVkOVx1
MDVlYSwgXHUwNWUyXHUwNWQ1XHUwNWRlXHUwNWQzXHUwNWVhIFx1MDVkMFx1MDVlMFx1MDVkYlx1
MDVkOVx1MDVlYS4gXHUwNWQ0XHUwNWQ5XHUwNWQwIFx1MDVlMFx1MDVlOVx1MDVkMFx1MDVlOFx1
MDVlYSBcdTA1ZGVcdTA1ZDdcdTA1ZDVcdTA1ZDFcdTA1ZThcdTA1ZWEgXHUwNWQxXHUwNWRiXHUw
NWRjIFx1MDVkNFx1MDVkMVx1MDVkM1x1MDVkOVx1MDVlN1x1MDVkNVx1MDVlYS4iLA0KICAgICAg
ICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4
dCI6ICJcdTA1ZTlcdTA1ZDlcdTA1ZGQgXHUwNWQwXHUwNWVhIEJCIFx1MDVkMVx1MDVkZVx1MDVl
N1x1MDVkNVx1MDVkZCBcdTA1ZTdcdTA1ZDFcdTA1ZDVcdTA1ZTIgXHUwNWQxXHUwNWQ3XHUwNWQ1
XHUwNWU1IChcdTA1ZDdcdTA1ZTZcdTA1ZTgsIFx1MDVkN1x1MDVlMFx1MDVkOVx1MDVkNCBcdTA1
ZDBcdTA1ZDUgXHUwNWU5XHUwNWQxXHUwNWQ5XHUwNWRjIFx1MDVkMFx1MDVlOFx1MDVkNVx1MDVk
YSksIHtkb25nbGV9IFx1MDVkZVx1MDVkN1x1MDVkNVx1MDVkMVx1MDVlOCBcdTA1ZDFcdTA1ZDUg
XHUwNWQ1XHUwNWRlXHUwNWQ1XHUwNWQyXHUwNWQxXHUwNWQ0IDEgXHUwNWRlXHUwNWQ4XHUwNWU4
LiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfQ0KICAgICAgXSwNCiAgICAg
ICJlYWNoIjogWw0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWUwXHUw
NWQ3IFx1MDVkMFx1MDVlYSB7bWljfSB7dmFsdWV9IFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZGUt
e2RvbmdsZX0sIFx1MDVkMVx1MDVkMlx1MDVkNVx1MDVkMVx1MDVkNCAxIFx1MDVkZVx1MDVkOFx1
MDVlOCAoXHUwNWRiXHUwNWQ5XHUwNWUxXHUwNWQwIFx1MDVkMFx1MDVkNSBcdTA1ZDdcdTA1ZTZc
dTA1ZDVcdTA1ZDFcdTA1ZDQpLCBcdTA1ZDBcdTA1ZTBcdTA1ZDhcdTA1ZTBcdTA1ZDQgXHUwNWQw
XHUwNWUwXHUwNWRiXHUwNWQ5XHUwNWVhLiBcdTA1ZGVcdTA1ZTJcdTA1ZGMgMjAgXHUwNWRlXHUw
NWQ4XHUwNWU4IFx1MDVkZVx1MDVkNVx1MDVlYVx1MDVlOCBcdTA1ZGNcdTA1ZGVcdTA1ZDNcdTA1
ZDVcdTA1ZDMgXHUwNWQxXHUwNWU2XHUwNWUyXHUwNWQzXHUwNWQ5XHUwNWRkLiIsDQogICAgICAg
ICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0
IjogIlx1MDVkN1x1MDVkNlx1MDVkNVx1MDVlOCBcdTA1ZGMtQkIgXHUwNWQ1XHUwNWRjXHUwNWQ3
XHUwNWU1IFwiXHUwNWQ0XHUwNWQxXHUwNWQwXCIuIFx1MDVkMFx1MDVkN1x1MDVlOFx1MDVkOSBc
dTA1ZDRcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDhcdTA1ZDQgXHUwNWQ0XHUwNWQwXHUwNWQ2XHUw
NWRmIFx1MDVkNVx1MDVlYVx1MDVkZiBcdTA1ZTZcdTA1ZDlcdTA1ZDVcdTA1ZGYgMSBcdTA1ZTJc
dTA1ZDMgNSBcdTA1ZGNcdTA1ZTRcdTA1ZDkgXHUwNWQ0XHUwNWU3XHUwNWQ4XHUwNWQ5XHUwNWUy
XHUwNWQ1XHUwNWVhLiBcdTA1ZDBcdTA1ZGQgXHUwNWQwXHUwNWQ5XHUwNWRmIFx1MDVlN1x1MDVl
OVx1MDVlOCBcdTA1ZDFcdTA1ZGJcdTA1ZGNcdTA1ZGMgKFx1MDVkMFx1MDVkNVx1MDVkMVx1MDVk
M1x1MDVkZiAxMDAlKSwgXHUwNWRjXHUwNWQ3XHUwNWU1IFwiXHUwNWUyXHUwNWU2XHUwNWQ1XHUw
NWU4IFx1MDVkMVx1MDVkM1x1MDVkOVx1MDVlN1x1MDVkNFwiOiBcdTA1ZDRcdTA1ZDhcdTA1ZDVc
dTA1ZDVcdTA1ZDcgXHUwNWQ0XHUwNWQ1XHUwNWQwIFx1MDVkNFx1MDVlNlx1MDVlMlx1MDVkMyBc
dTA1ZDRcdTA1ZTdcdTA1ZDVcdTA1ZDNcdTA1ZGQuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0
Ig0KICAgICAgICB9DQogICAgICBdLA0KICAgICAgImZpbmlzaCI6IFsNCiAgICAgICAgew0KICAg
ICAgICAgICJ0ZXh0IjogIlx1MDVlMFx1MDVlYVx1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUw
NWUxXHUwNWQ1XHUwNWRjXHUwNWRjXHUwNWQ0IFx1MDVkZS17bWljfSBcdTA1ZDVcdTA1ZDRcdTA1
ZDdcdTA1ZDZcdTA1ZTggXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1
ZGNcdTA1ZTRcdTA1ZDNcdTA1ZDlcdTA1ZGQgXHUwNWRjXHUwNWU0XHUwNWUwXHUwNWQ5IFx1MDVk
NFx1MDVkMVx1MDVkM1x1MDVkOVx1MDVlN1x1MDVkNCBcdTA1ZDRcdTA1ZDFcdTA1ZDBcdTA1ZDQu
IiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9DQogICAgICBdDQogICAgfSwN
CiAgICB7DQogICAgICAiaWQiOiAiYTA0LXR4cHdyLTEwbSIsDQogICAgICAic3RhZ2UiOiA1LA0K
ICAgICAgInRpdGxlIjogIlx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZTlcdTA1ZDlcdTA1
ZDNcdTA1ZDVcdTA1ZTggXHUwNWQxLTEwIFx1MDVkZVx1MDVkOFx1MDVlOCIsDQogICAgICAid2h5
IjogIlx1MDVkNFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZDRcdTA1ZTBcdTA1ZGVcdTA1
ZDVcdTA1ZGEgXHUwNWQxXHUwNWQ5XHUwNWQ1XHUwNWVhXHUwNWU4IFx1MDVlOVx1MDVlMlx1MDVk
NVx1MDVkMyBcdTA1ZGVcdTA1ZDdcdTA1ZDZcdTA1ZDlcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVk
NFx1MDVlN1x1MDVkOVx1MDVlOVx1MDVkNVx1MDVlOCBcdTA1ZDEtMTAgXHUwNWRlXHUwNWQ4XHUw
NWU4LiBcdTA1ZDZcdTA1ZDQgXHUwNWQ0XHUwNWQ3XHUwNWQ5XHUwNWUxXHUwNWRiXHUwNWQ1XHUw
NWRmIFx1MDVkMVx1MDVkNlx1MDVlOFx1MDVkZCBcdTA1ZDFcdTA1ZGNcdTA1ZDkgXHUwNWRjXHUw
NWQwXHUwNWQxXHUwNWQzIFx1MDVkMFx1MDVkNVx1MDVkM1x1MDVkOVx1MDVkNS4iLA0KICAgICAg
Im1vZGUiOiAicmFkaW8iLA0KICAgICAgInJlY29yZCI6IHRydWUsDQogICAgICAic2V0dGxlX3Mi
OiAxNSwNCiAgICAgICJnZWFyIjogWw0KICAgICAgICAiXHUwNWUxXHUwNWQ1XHUwNWRjXHUwNWRj
XHUwNWVhIExpUG8gXHUwNWU3XHUwNWQ4XHUwNWUwXHUwNWQ0IiwNCiAgICAgICAgIlx1MDVkZVx1
MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIChcdTA1ZDZcdTA1ZThc
dTA1ZGQpIiwNCiAgICAgICAgIlx1MDVlMVx1MDVlOFx1MDVkOCBcdTA1ZGVcdTA1ZDNcdTA1ZDlc
dTA1ZDNcdTA1ZDQiDQogICAgICBdLA0KICAgICAgInNldHVwIjogWw0KICAgICAgICAie21pY30g
XHUwNWUyXHUwNWRjIExpUG8gXHUwNWQzXHUwNWU4XHUwNWRhIFx1MDVkZVx1MDVkNVx1MDVkY1x1
MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBLCAxMCBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUw
NWRlLXtkb25nbGV9LiINCiAgICAgIF0sDQogICAgICAicGFyYW1zIjogew0KICAgICAgICAibGlu
ayI6ICJlc3Bub3ciLA0KICAgICAgICAic3JjIjogInRvbmUiLA0KICAgICAgICAicmF0ZSI6IDE2
MDAwLA0KICAgICAgICAiY29kZWMiOiAiYWRwY20iLA0KICAgICAgICAiZnJhbWVfbXMiOiAyMCwN
CiAgICAgICAgImNoIjogNg0KICAgICAgfSwNCiAgICAgICJzd2VlcCI6IHsNCiAgICAgICAgImtl
eSI6ICJ0eHB3ciIsDQogICAgICAgICJ2YWx1ZXMiOiBbDQogICAgICAgICAgMjAsDQogICAgICAg
ICAgMTcsDQogICAgICAgICAgMTQsDQogICAgICAgICAgMTEsDQogICAgICAgICAgOCwNCiAgICAg
ICAgICA1LA0KICAgICAgICAgIDINCiAgICAgICAgXQ0KICAgICAgfSwNCiAgICAgICJzdGVwX3Mi
OiAyMCwNCiAgICAgICJzaWduYWwiOiAibm9uZSIsDQogICAgICAibWV0cmljcyI6IFsNCiAgICAg
ICAgInJzc2lfYXZnIiwNCiAgICAgICAgInJzc2lfbWluIiwNCiAgICAgICAgImxvc3NfcGN0IiwN
CiAgICAgICAgImRyb3BvdXRzIiwNCiAgICAgICAgImppdHRlcl9tcyINCiAgICAgIF0sDQogICAg
ICAibWFudWFsIjogWw0KICAgICAgICAibUFfYXZnIiwNCiAgICAgICAgIm5vdGVzIg0KICAgICAg
XSwNCiAgICAgICJwcmVwIjogWw0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWUw
XHUwNWVhXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWQ0LVVTQiBc
dTA1ZDVcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVkZS17bWljfS4i
LA0KICAgICAgICAgICJ3YWl0IjogIm1pY191c2Jfb2ZmIg0KICAgICAgICB9LA0KICAgICAgICB7
DQogICAgICAgICAgInRleHQiOiAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRl
XHUwNWQ4XHUwNWU4IEE6IFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1
ZGQgXHUwNWRjXHUwNWU5XHUwNWU3XHUwNWUyIG1BLCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTgg
XHUwNWRjLUNPTSwgXHUwNWQ3XHUwNWQ1XHUwNWQyXHUwNWQ0IFx1MDVlMlx1MDVkYyBtQSBEQy4i
LA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAg
ICAgICAidGV4dCI6ICJcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWU5XHUwNWRjIFx1MDVk
NFx1MDVlMVx1MDVkNVx1MDVkY1x1MDVkY1x1MDVkNCBcdTA1ZDBcdTA1ZGMgXHUwNWU5XHUwNWU3
XHUwNWUyIG1BIFx1MDVlOVx1MDVkYyBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1
ZGVcdTA1ZDhcdTA1ZTggQS4gQ09NIFx1MDVlOVx1MDVkYyBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1
ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZDBcdTA1ZGMgQkFUKyBcdTA1ZTlcdTA1
ZGMge21pY30uIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAgICAg
ICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVlOVx1
MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZDQgXHUwNWQwXHUwNWRjIEJB
VFx1MjIxMiBcdTA1ZTlcdTA1ZGMge21pY30uIiwNCiAgICAgICAgICAid2FpdCI6ICJtaWNfbGlu
ayINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVk
M1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZDBcdTA1ZTBcdTA1ZDhcdTA1ZTBcdTA1ZDQgXHUwNWQ0
XHUwNWQ3XHUwNWQ5XHUwNWU2XHUwNWQ1XHUwNWUwXHUwNWQ5XHUwNWVhIFx1MDVkZVx1MDVkN1x1
MDVkNVx1MDVkMVx1MDVlOFx1MDVlYSBcdTA1ZGMte21pY30gKFx1MDVkZVx1MDVkN1x1MDVkMVx1
MDVlOCBVLkZMIFx1MDVkY1x1MDVkN1x1MDVkNVx1MDVlNSBcdTA1ZTJcdTA1ZDMgXHUwNWQ0XHUw
NWUxXHUwNWQ1XHUwNWUzKS4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0s
DQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5
XHUwNWQyXHUwNWRkIFx1MDVkYy17ZG9uZ2xlfSBcdTA1ZGVcdTA1ZDdcdTA1ZDVcdTA1ZDFcdTA1
ZThcdTA1ZWEgXHUwNWQwXHUwNWUwXHUwNWQ4XHUwNWUwXHUwNWQ0IFx1MDVkN1x1MDVkOVx1MDVl
Nlx1MDVkNVx1MDVlMFx1MDVkOVx1MDVlYSwgXHUwNWUyXHUwNWQ1XHUwNWRlXHUwNWQzXHUwNWVh
IFx1MDVkMFx1MDVlMFx1MDVkYlx1MDVkOVx1MDVlYS4gXHUwNWQ0XHUwNWQ5XHUwNWQwIFx1MDVl
MFx1MDVlOVx1MDVkMFx1MDVlOFx1MDVlYSBcdTA1ZGVcdTA1ZDdcdTA1ZDVcdTA1ZDFcdTA1ZThc
dTA1ZWEgXHUwNWQxXHUwNWRiXHUwNWRjIFx1MDVkNFx1MDVkMVx1MDVkM1x1MDVkOVx1MDVlN1x1
MDVkNVx1MDVlYS4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0sDQogICAg
ICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZTBcdTA1ZDcgXHUwNWQwXHUwNWVh
IHttaWN9IFx1MDVkNVx1MDVkMFx1MDVlYSBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlc
dTA1ZGVcdTA1ZDhcdTA1ZTggQSAxMCBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWRlLXtkb25nbGV9
LCBcdTA1ZDFcdTA1ZDJcdTA1ZDVcdTA1ZDFcdTA1ZDQgMSBcdTA1ZGVcdTA1ZDhcdTA1ZTgsIFx1
MDVlN1x1MDVkNSBcdTA1ZThcdTA1ZDBcdTA1ZDlcdTA1ZDlcdTA1ZDQuIiwNCiAgICAgICAgICAi
d2FpdCI6ICJuZXh0Ig0KICAgICAgICB9DQogICAgICBdLA0KICAgICAgImVhY2giOiBbDQogICAg
ICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGNcdTA1ZDdcdTA1ZTUgXCJcdTA1ZDRcdTA1
ZDFcdTA1ZDBcIiBcdTA1ZDVcdTA1ZGNcdTA1ZGEgXHUwNWQwXHUwNWRjIHttaWN9IChcdTA1ZDlc
dTA1ZTkgXHUwNWRjXHUwNWRhIDE1IFx1MDVlOVx1MDVlMFx1MDVkOVx1MDVkNVx1MDVlYSkuIFx1
MDVkMVx1MDVkNlx1MDVkZVx1MDVkZiBcdTA1ZDRcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDhcdTA1
ZDQgKDIwIFx1MDVlOVx1MDVlMFx1MDVkOVx1MDVkNVx1MDVlYSkgXHUwNWQ0XHUwNWUxXHUwNWVh
XHUwNWRiXHUwNWRjIFx1MDVlMlx1MDVkYyBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlc
dTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZDVcdTA1ZDZcdTA1ZGJcdTA1ZDVcdTA1ZTggXHUwNWRl
XHUwNWRlXHUwNWQ1XHUwNWU2XHUwNWUyLiBcdTA1ZDBcdTA1ZDdcdTA1ZTggXHUwNWRiXHUwNWRh
IFx1MDVkN1x1MDVkNlx1MDVkNVx1MDVlOCBcdTA1ZGMtQkIgXHUwNWQ1XHUwNWQ0XHUwNWU3XHUw
NWRjXHUwNWQzIFx1MDVkMFx1MDVlYSBcdTA1ZDQtbUEuIiwNCiAgICAgICAgICAid2FpdCI6ICJu
ZXh0Ig0KICAgICAgICB9DQogICAgICBdLA0KICAgICAgImZpbmlzaCI6IFsNCiAgICAgICAgew0K
ICAgICAgICAgICJ0ZXh0IjogIlx1MDVlMFx1MDVlYVx1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ0
XHUwNWUxXHUwNWQ1XHUwNWRjXHUwNWRjXHUwNWQ0IFx1MDVkZS17bWljfSBcdTA1ZDVcdTA1ZDRc
dTA1ZDdcdTA1ZDZcdTA1ZTggXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyBc
dTA1ZGNcdTA1ZTRcdTA1ZDNcdTA1ZDlcdTA1ZGQgXHUwNWRjXHUwNWU0XHUwNWUwXHUwNWQ5IFx1
MDVkNFx1MDVkMVx1MDVkM1x1MDVkOVx1MDVlN1x1MDVkNCBcdTA1ZDRcdTA1ZDFcdTA1ZDBcdTA1
ZDQuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9DQogICAgICBdDQogICAg
fSwNCiAgICB7DQogICAgICAiaWQiOiAiYTA1LWFudGVubmEtb25vZmYiLA0KICAgICAgInN0YWdl
IjogNSwNCiAgICAgICJ0aXRsZSI6ICJcdTA1ZDBcdTA1ZTBcdTA1ZDhcdTA1ZTBcdTA1ZDQgXHUw
NWQ3XHUwNWQ5XHUwNWU2XHUwNWQ1XHUwNWUwXHUwNWQ5XHUwNWVhOiBcdTA1ZGVcdTA1ZDdcdTA1
ZDVcdTA1ZDFcdTA1ZThcdTA1ZWEgXHUwNWRlXHUwNWQ1XHUwNWRjIFx1MDVkZVx1MDVlMFx1MDVk
NVx1MDVlYVx1MDVlN1x1MDVlYSAoMiBkQm0pIiwNCiAgICAgICJ3aHkiOiAiXHUwNWRiXHUwNWRl
XHUwNWQ0IGRCIFx1MDVkNFx1MDVkMFx1MDVlMFx1MDVkOFx1MDVlMFx1MDVkNCBcdTA1ZDRcdTA1
ZDdcdTA1ZDlcdTA1ZTZcdTA1ZDVcdTA1ZTBcdTA1ZDlcdTA1ZWEgXHUwNWUwXHUwNWQ1XHUwNWVh
XHUwNWUwXHUwNWVhLiBcdTA1ZThcdTA1ZTcgXHUwNWQxLTIgZEJtIFx1MDVkNVx1MDVkY1x1MDVk
Nlx1MDVkZVx1MDVkZiBcdTA1ZTdcdTA1ZTZcdTA1ZTgsIFx1MDVkYlx1MDVkOSBcdTA1ZTlcdTA1
ZDlcdTA1ZDNcdTA1ZDVcdTA1ZTggXHUwNWQ3XHUwNWQ2XHUwNWU3IFx1MDVkMVx1MDVkY1x1MDVk
OSBcdTA1ZDBcdTA1ZTBcdTA1ZDhcdTA1ZTBcdTA1ZDQgXHUwNWRlXHUwNWQ3XHUwNWQ2XHUwNWQ5
XHUwNWU4IFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZGNcdTA1ZTlcdTA1ZDFcdTA1ZDEu
IiwNCiAgICAgICJtb2RlIjogInBvd2VyIiwNCiAgICAgICJyZWNvcmQiOiB0cnVlLA0KICAgICAg
InNldHRsZV9zIjogNSwNCiAgICAgICJnZWFyIjogWw0KICAgICAgICAiXHUwNWUxXHUwNWU0XHUw
NWU3Ig0KICAgICAgXSwNCiAgICAgICJzZXR1cCI6IFsNCiAgICAgICAgInttaWN9IFx1MDVlMlx1
MDVkYyBcdTA1ZTFcdTA1ZTRcdTA1ZTcsIHtkb25nbGV9IFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1
ZDBcdTA1ZDdcdTA1ZDMsIHR4cHdyIDIgXHUwNWQxXHUwNWRjXHUwNWQxXHUwNWQzLiBcdTA1ZDRc
dTA1ZDRcdTA1ZDJcdTA1ZDNcdTA1ZThcdTA1ZDQgXHUwNWUwXHUwNWU5XHUwNWRlXHUwNWU4XHUw
NWVhIFx1MDVkMS17bWljfSBcdTA1ZGNcdTA1ZTRcdTA1ZTBcdTA1ZDkgXHUwNWRiXHUwNWRjIFx1
MDVkYlx1MDVkOVx1MDVkMVx1MDVkNVx1MDVkOS4iDQogICAgICBdLA0KICAgICAgInBhcmFtcyI6
IHsNCiAgICAgICAgImxpbmsiOiAiZXNwbm93IiwNCiAgICAgICAgInNyYyI6ICJ0b25lIiwNCiAg
ICAgICAgInJhdGUiOiAxNjAwMCwNCiAgICAgICAgImNvZGVjIjogImFkcGNtIiwNCiAgICAgICAg
ImZyYW1lX21zIjogMjAsDQogICAgICAgICJ0eHB3ciI6IDIsDQogICAgICAgICJjaCI6IDYNCiAg
ICAgIH0sDQogICAgICAic3dlZXAiOiBudWxsLA0KICAgICAgIm1hbnVhbF9zd2VlcCI6IHsNCiAg
ICAgICAgImZpZWxkIjogIm5vdGVzIiwNCiAgICAgICAgInZhbHVlcyI6IFsNCiAgICAgICAgICAi
XHUwNWUyXHUwNWRkIFx1MDVkMFx1MDVlMFx1MDVkOFx1MDVlMFx1MDVkNCIsDQogICAgICAgICAg
Ilx1MDVkMVx1MDVkY1x1MDVkOSBcdTA1ZDBcdTA1ZTBcdTA1ZDhcdTA1ZTBcdTA1ZDQiDQogICAg
ICAgIF0NCiAgICAgIH0sDQogICAgICAic3RlcF9zIjogOCwNCiAgICAgICJzaWduYWwiOiAibm9u
ZSIsDQogICAgICAibWV0cmljcyI6IFsNCiAgICAgICAgInJzc2lfYXZnIiwNCiAgICAgICAgInJz
c2lfbWluIiwNCiAgICAgICAgImxvc3NfcGN0Ig0KICAgICAgXSwNCiAgICAgICJtYW51YWwiOiBb
DQogICAgICAgICJkaXN0YW5jZV9tIiwNCiAgICAgICAgIm5vdGVzIg0KICAgICAgXSwNCiAgICAg
ICJwcmVwIjogWw0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWRiXHUwNWQxXHUw
NWQ0IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUw
NWUxXHUwNWU0XHUwNWU3IChPVVRQVVQgT0ZGKS4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQi
DQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGJcdTA1ZDVc
dTA1ZDVcdTA1ZGYgXHUwNWQxXHUwNWUxXHUwNWU0XHUwNWU3IDMuOTAgViBcdTA1ZDVcdTA1ZDRc
dTA1ZDJcdTA1ZDFcdTA1ZGNcdTA1ZWEgXHUwNWQ2XHUwNWU4XHUwNWRkIDAuNTAgQS4iLA0KICAg
ICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAi
dGV4dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVl
OVx1MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKCspIFx1MDVkMFx1MDVkYyBCQVQrIFx1
MDVkMVx1MDVkMlx1MDVkMSB7bWljfS4gXHUwNWQwXHUwNWRkIFx1MDVkZVx1MDVkNVx1MDVkY1x1
MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIFx1MDVlMlx1MDVkM1x1MDVkOVx1MDVkOVx1
MDVkZiBcdTA1ZDFcdTA1ZDhcdTA1ZDVcdTA1ZTggXHUwNWRlXHUwNWQxXHUwNWQzXHUwNWQ5XHUw
NWU3XHUwNWQ0IFx1MDVlN1x1MDVkNVx1MDVkM1x1MDVkZVx1MDVlYSwgXHUwNWQ0XHUwNWU5XHUw
NWQwXHUwNWU4IFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNS4iLA0KICAgICAgICAgICJ3YWl0Ijog
Im5leHQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdc
dTA1ZDVcdTA1ZDggXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVlOVx1MDVkYyBcdTA1ZDRc
dTA1ZTFcdTA1ZTRcdTA1ZTcgKFx1MjIxMikgXHUwNWQwXHUwNWRjIFx1MDVlNFx1MDVkMyBCQVRc
dTIyMTIgXHUwNWQxXHUwNWQyXHUwNWQxIHttaWN9LiIsDQogICAgICAgICAgIndhaXQiOiAibmV4
dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVk
M1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWQ0XHUwNWQ3XHUwNWVh
XHUwNWQ1XHUwNWRhIFx1MDVkZVx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZDBcdTA1ZWEge21pY30g
XHUwNWRjLUJCLiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCIsDQogICAgICAgICAgImNhYmxl
IjogImN1dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVk
NFx1MDVkM1x1MDVkY1x1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQw
XHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoT1VUUFVUIE9OKS4iLA0KICAgICAgICAg
ICJ3YWl0IjogIm1pY191c2Jfb24iLA0KICAgICAgICAgICJjYWJsZSI6ICJjdXQiDQogICAgICAg
IH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZDNcdTA1ZGNcdTA1
ZTcgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1
ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBPTikuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0IiwN
CiAgICAgICAgICAiY2FibGUiOiAicmVndWxhciINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAg
ICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVkM1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZDBcdTA1
ZTBcdTA1ZDhcdTA1ZTBcdTA1ZDQgXHUwNWQ0XHUwNWQ3XHUwNWQ5XHUwNWU2XHUwNWQ1XHUwNWUw
XHUwNWQ5XHUwNWVhIFx1MDVkZVx1MDVkN1x1MDVkNVx1MDVkMVx1MDVlOFx1MDVlYSBcdTA1ZGMt
e21pY30gKFx1MDVkZVx1MDVkN1x1MDVkMVx1MDVlOCBVLkZMIFx1MDVkY1x1MDVkN1x1MDVkNVx1
MDVlNSBcdTA1ZTJcdTA1ZDMgXHUwNWQ0XHUwNWUxXHUwNWQ1XHUwNWUzKS4iLA0KICAgICAgICAg
ICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6
ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQyXHUwNWRkIFx1MDVkYy17ZG9uZ2xlfSBc
dTA1ZGVcdTA1ZDdcdTA1ZDVcdTA1ZDFcdTA1ZThcdTA1ZWEgXHUwNWQwXHUwNWUwXHUwNWQ4XHUw
NWUwXHUwNWQ0IFx1MDVkN1x1MDVkOVx1MDVlNlx1MDVkNVx1MDVlMFx1MDVkOVx1MDVlYSwgXHUw
NWUyXHUwNWQ1XHUwNWRlXHUwNWQzXHUwNWVhIFx1MDVkMFx1MDVlMFx1MDVkYlx1MDVkOVx1MDVl
YS4gXHUwNWQ0XHUwNWQ5XHUwNWQwIFx1MDVlMFx1MDVlOVx1MDVkMFx1MDVlOFx1MDVlYSBcdTA1
ZGVcdTA1ZDdcdTA1ZDVcdTA1ZDFcdTA1ZThcdTA1ZWEgXHUwNWQxXHUwNWRiXHUwNWRjIFx1MDVk
NFx1MDVkMVx1MDVkM1x1MDVkOVx1MDVlN1x1MDVkNVx1MDVlYS4iLA0KICAgICAgICAgICJ3YWl0
IjogIm5leHQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1
ZDRcdTA1ZTBcdTA1ZDcgXHUwNWQwXHUwNWVhIHttaWN9IDEgXHUwNWRlXHUwNWQ4XHUwNWU4IFx1
MDVkZS17ZG9uZ2xlfSwgXHUwNWU5XHUwNWUwXHUwNWQ5XHUwNWQ0XHUwNWRkIFx1MDVlMlx1MDVk
YyBcdTA1ZDRcdTA1ZTlcdTA1ZDVcdTA1ZGNcdTA1ZDdcdTA1ZGYsIFx1MDVkMVx1MDVkY1x1MDVk
OSBcdTA1ZDdcdTA1ZTRcdTA1ZTZcdTA1ZDlcdTA1ZGQgXHUwNWQxXHUwNWQ5XHUwNWUwXHUwNWQ5
XHUwNWQ0XHUwNWRkLiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAg
ICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVkZVx1MDVkN1x1MDVlOVx1MDVk
MSBcdTA1ZTlcdTA1ZDVcdTA1ZGVcdTA1ZTggdHhwd3IgMiBcdTA1ZDEte21pY30sIFx1MDVkYlx1
MDVkYSBcdTA1ZTlcdTA1ZDJcdTA1ZGQgXHUwNWQwXHUwNWQ3XHUwNWU4XHUwNWQ5IFx1MDVkYlx1
MDVkOVx1MDVkMVx1MDVkNVx1MDVkOSBcdTA1ZDRcdTA1ZDVcdTA1ZDAgXHUwNWUyXHUwNWQ1XHUw
NWRjXHUwNWQ0IFx1MDVkMVx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZTBcdTA1ZGVcdTA1
ZDVcdTA1ZGEuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9DQogICAgICBd
LA0KICAgICAgImVhY2giOiBbDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGVc
dTA1ZTZcdTA1ZDEgXHUwNWQ0XHUwNWQwXHUwNWUwXHUwNWQ4XHUwNWUwXHUwNWQ0IFx1MDVkMVx1
MDVlNlx1MDVlMlx1MDVkMyBcdTA1ZDRcdTA1ZDZcdTA1ZDQ6IHt2YWx1ZX0uIiwNCiAgICAgICAg
ICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQi
OiAiXHUwNWRiXHUwNWQxXHUwNWQ0IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1
ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3LiIsDQogICAgICAgICAgIndhaXQiOiAi
bmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkMVx1
MDVlNlx1MDVlMlx1MDVkMyBcIlx1MDVkMVx1MDVkY1x1MDVkOSBcdTA1ZDBcdTA1ZTBcdTA1ZDhc
dTA1ZTBcdTA1ZDRcIjogXHUwNWUwXHUwNWVhXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZGVcdTA1
ZDdcdTA1ZDFcdTA1ZTggXHUwNWQ0LVUuRkwgXHUwNWQxXHUwNWRlXHUwNWU5XHUwNWQ5XHUwNWRi
XHUwNWQ0IFx1MDVkOVx1MDVlOVx1MDVlOFx1MDVkNCBcdTA1ZGNcdTA1ZGVcdTA1ZTJcdTA1ZGNc
dTA1ZDQsIFx1MDVkMVx1MDVlMlx1MDVkM1x1MDVkOVx1MDVlMFx1MDVkNVx1MDVlYS4gXHUwNWQx
XHUwNWU2XHUwNWUyXHUwNWQzIFwiXHUwNWUyXHUwNWRkIFx1MDVkMFx1MDVlMFx1MDVkOFx1MDVl
MFx1MDVkNFwiOiBcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWQ5XHUwNWQwIFx1
MDVkZVx1MDVkN1x1MDVkNVx1MDVkMVx1MDVlOFx1MDVlYS4iLA0KICAgICAgICAgICJ3YWl0Ijog
Im5leHQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRc
dTA1ZDNcdTA1ZGNcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1
MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcuIiwNCiAgICAgICAgICAid2FpdCI6ICJtaWNf
bGluayINCiAgICAgICAgfQ0KICAgICAgXSwNCiAgICAgICJmaW5pc2giOiBbDQogICAgICAgIHsN
CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGJcdTA1ZDFcdTA1ZDQgXHUwNWQwXHUwNWVhIFx1MDVk
OVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcuIiwNCiAg
ICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAg
InRleHQiOiAiXHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZDBcdTA1
ZTBcdTA1ZDhcdTA1ZTBcdTA1ZDQgXHUwNWQxXHUwNWQ3XHUwNWQ2XHUwNWU4XHUwNWQ0IFx1MDVk
Yy17bWljfTogXHUwNWQ0XHUwNWUwXHUwNWQ3IFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZGVcdTA1
ZDdcdTA1ZDFcdTA1ZTggXHUwNWQ5XHUwNWU5XHUwNWU4IFx1MDVkNVx1MDVkY1x1MDVkN1x1MDVl
NSBcdTA1ZTJcdTA1ZDMgXHUwNWU3XHUwNWRjXHUwNWQ5XHUwNWU3LiIsDQogICAgICAgICAgIndh
aXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1
MDVkNFx1MDVkM1x1MDVkY1x1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUw
NWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNy4iLA0KICAgICAgICAgICJ3YWl0Ijog
Im1pY19saW5rIg0KICAgICAgICB9DQogICAgICBdDQogICAgfSwNCiAgICB7DQogICAgICAiaWQi
OiAiYTA2LWFudGVubmEtb3JpZW50YXRpb24iLA0KICAgICAgInN0YWdlIjogNSwNCiAgICAgICJ0
aXRsZSI6ICJcdTA1ZGJcdTA1ZDlcdTA1ZDVcdTA1ZDVcdTA1ZGYgXHUwNWQ0XHUwNWQwXHUwNWUw
XHUwNWQ4XHUwNWUwXHUwNWQ0IFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZGVcdTA1ZDlcdTA1ZTdc
dTA1ZThcdTA1ZDVcdTA1ZTRcdTA1ZDVcdTA1ZGYiLA0KICAgICAgIndoeSI6ICJcdTA1ZDBcdTA1
ZTBcdTA1ZDhcdTA1ZTBcdTA1ZDQgXHUwNWU5XHUwNWQ4XHUwNWQ1XHUwNWQ3XHUwNWQ0IFx1MDVk
Y1x1MDVkMCBcdTA1ZTdcdTA1ZDVcdTA1ZThcdTA1ZTBcdTA1ZWEgXHUwNWU5XHUwNWQ1XHUwNWQ1
XHUwNWQ0IFx1MDVkY1x1MDVkYlx1MDVkYyBcdTA1ZDRcdTA1ZGJcdTA1ZDlcdTA1ZDVcdTA1ZDVc
dTA1ZTBcdTA1ZDlcdTA1ZGQuIFx1MDVkZVx1MDVkNVx1MDVlNlx1MDVkMCBcdTA1ZDBcdTA1ZWEg
XHUwNWQ0XHUwNWRiXHUwNWQ5XHUwNWQ1XHUwNWQ1XHUwNWRmIFx1MDVkNFx1MDVkMlx1MDVlOFx1
MDVkNVx1MDVlMiwgXHUwNWRiXHUwNWQ5IFx1MDVkNlx1MDVkNCBcdTA1ZGVcdTA1ZDQgXHUwNWU5
XHUwNWQ5XHUwNWU3XHUwNWU4XHUwNWQ0IFx1MDVkMVx1MDVlOVx1MDVkOVx1MDVkZVx1MDVkNVx1
MDVlOS4iLA0KICAgICAgIm1vZGUiOiAicmFkaW8iLA0KICAgICAgInJlY29yZCI6IHRydWUsDQog
ICAgICAic2V0dGxlX3MiOiA1LA0KICAgICAgImdlYXIiOiBbDQogICAgICAgICJcdTA1ZTFcdTA1
ZDVcdTA1ZGNcdTA1ZGNcdTA1ZWEgTGlQbyBcdTA1ZTdcdTA1ZDhcdTA1ZTBcdTA1ZDQiLA0KICAg
ICAgICAiXHUwNWUxXHUwNWU4XHUwNWQ4IFx1MDVkZVx1MDVkM1x1MDVkOVx1MDVkM1x1MDVkNCIN
CiAgICAgIF0sDQogICAgICAic2V0dXAiOiBbDQogICAgICAgICJ7bWljfSBcdTA1ZTJcdTA1ZGMg
XHUwNWUxXHUwNWQ1XHUwNWRjXHUwNWRjXHUwNWVhIExpUG8sIDEwIFx1MDVkZVx1MDVkOFx1MDVl
OCBcdTA1ZGUte2RvbmdsZX0sIFx1MDVlN1x1MDVkNSBcdTA1ZThcdTA1ZDBcdTA1ZDlcdTA1ZDlc
dTA1ZDQuIg0KICAgICAgXSwNCiAgICAgICJwYXJhbXMiOiB7DQogICAgICAgICJsaW5rIjogImVz
cG5vdyIsDQogICAgICAgICJzcmMiOiAidG9uZSIsDQogICAgICAgICJyYXRlIjogMTYwMDAsDQog
ICAgICAgICJjb2RlYyI6ICJhZHBjbSIsDQogICAgICAgICJmcmFtZV9tcyI6IDIwLA0KICAgICAg
ICAidHhwd3IiOiA4LA0KICAgICAgICAiY2giOiA2DQogICAgICB9LA0KICAgICAgInN3ZWVwIjog
bnVsbCwNCiAgICAgICJtYW51YWxfc3dlZXAiOiB7DQogICAgICAgICJmaWVsZCI6ICJub3RlcyIs
DQogICAgICAgICJ2YWx1ZXMiOiBbDQogICAgICAgICAgIjBcdTAwYjAiLA0KICAgICAgICAgICI5
MFx1MDBiMCIsDQogICAgICAgICAgIjE4MFx1MDBiMCIsDQogICAgICAgICAgIlx1MDVlOVx1MDVk
NVx1MDVkYlx1MDVkMSINCiAgICAgICAgXQ0KICAgICAgfSwNCiAgICAgICJzdGVwX3MiOiAxNSwN
CiAgICAgICJzaWduYWwiOiAibm9uZSIsDQogICAgICAibWV0cmljcyI6IFsNCiAgICAgICAgInJz
c2lfYXZnIiwNCiAgICAgICAgInJzc2lfbWluIiwNCiAgICAgICAgImxvc3NfcGN0IiwNCiAgICAg
ICAgImRyb3BvdXRzIg0KICAgICAgXSwNCiAgICAgICJtYW51YWwiOiBbDQogICAgICAgICJkaXN0
YW5jZV9tIiwNCiAgICAgICAgIm5vdGVzIg0KICAgICAgXSwNCiAgICAgICJwcmVwIjogWw0KICAg
ICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWUwXHUwNWVhXHUwNWU3IFx1MDVkMFx1MDVl
YSBcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWQ0LVVTQiBcdTA1ZGUte21pY30uIiwNCiAgICAgICAg
ICAid2FpdCI6ICJtaWNfdXNiX29mZiINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAg
ICJ0ZXh0IjogIlx1MDVlMFx1MDVlYVx1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUw
NWU0XHUwNWU3IFx1MDVkZS17bWljfSAoXHUwNWQwXHUwNWRkIFx1MDVkZVx1MDVkN1x1MDVkNVx1
MDVkMVx1MDVlOCkuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAg
ICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVlMVx1MDVk
NVx1MDVkY1x1MDVkY1x1MDVlYSBMaVBvIFx1MDVkOFx1MDVlMlx1MDVkNVx1MDVlMFx1MDVkNCAo
XHUwNWRlXHUwNWUyXHUwNWRjIDMuOCBWKSBcdTA1ZGMte21pY306IFx1MDVkMFx1MDVkM1x1MDVk
NVx1MDVkZCBcdTA1ZGMtQkFUKywgXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVkYy1CQVRc
dTIyMTIuIiwNCiAgICAgICAgICAid2FpdCI6ICJtaWNfbGluayINCiAgICAgICAgfSwNCiAgICAg
ICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVkM1x1MDVkMCBcdTA1ZTlcdTA1ZDRc
dTA1ZDBcdTA1ZTBcdTA1ZDhcdTA1ZTBcdTA1ZDQgXHUwNWQ0XHUwNWQ3XHUwNWQ5XHUwNWU2XHUw
NWQ1XHUwNWUwXHUwNWQ5XHUwNWVhIFx1MDVkZVx1MDVkN1x1MDVkNVx1MDVkMVx1MDVlOFx1MDVl
YSBcdTA1ZGMte21pY30gKFx1MDVkZVx1MDVkN1x1MDVkMVx1MDVlOCBVLkZMIFx1MDVkY1x1MDVk
N1x1MDVkNVx1MDVlNSBcdTA1ZTJcdTA1ZDMgXHUwNWQ0XHUwNWUxXHUwNWQ1XHUwNWUzKS4iLA0K
ICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAg
ICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQyXHUwNWRkIFx1MDVkYy17
ZG9uZ2xlfSBcdTA1ZGVcdTA1ZDdcdTA1ZDVcdTA1ZDFcdTA1ZThcdTA1ZWEgXHUwNWQwXHUwNWUw
XHUwNWQ4XHUwNWUwXHUwNWQ0IFx1MDVkN1x1MDVkOVx1MDVlNlx1MDVkNVx1MDVlMFx1MDVkOVx1
MDVlYSwgXHUwNWUyXHUwNWQ1XHUwNWRlXHUwNWQzXHUwNWVhIFx1MDVkMFx1MDVlMFx1MDVkYlx1
MDVkOVx1MDVlYS4gXHUwNWQ0XHUwNWQ5XHUwNWQwIFx1MDVlMFx1MDVlOVx1MDVkMFx1MDVlOFx1
MDVlYSBcdTA1ZGVcdTA1ZDdcdTA1ZDVcdTA1ZDFcdTA1ZThcdTA1ZWEgXHUwNWQxXHUwNWRiXHUw
NWRjIFx1MDVkNFx1MDVkMVx1MDVkM1x1MDVkOVx1MDVlN1x1MDVkNVx1MDVlYS4iLA0KICAgICAg
ICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4
dCI6ICJcdTA1ZDRcdTA1ZTBcdTA1ZDcgXHUwNWQwXHUwNWVhIHttaWN9IDEwIFx1MDVkZVx1MDVk
OFx1MDVlOCBcdTA1ZGUte2RvbmdsZX0sIFx1MDVkMVx1MDVkMlx1MDVkNVx1MDVkMVx1MDVkNCAx
IFx1MDVkZVx1MDVkOFx1MDVlOCwgXHUwNWU3XHUwNWQ1IFx1MDVlOFx1MDVkMFx1MDVkOVx1MDVk
OVx1MDVkNC4ge2RvbmdsZX0gXHUwNWRjXHUwNWQwIFx1MDVkNlx1MDVkNi4iLA0KICAgICAgICAg
ICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0NCiAgICAgIF0sDQogICAgICAiZWFjaCI6IFsNCiAg
ICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVlMVx1MDVkNVx1MDVkMVx1MDVkMSBcdTA1
ZDBcdTA1ZWEge21pY30gXHUwNWQxXHUwNWRlXHUwNWU3XHUwNWQ1XHUwNWRkIFx1MDVkYy17dmFs
dWV9OiAwXHUwMGIwID0gXHUwNWU0XHUwNWUwXHUwNWQ5IFx1MDVkNFx1MDVkMFx1MDVlMFx1MDVk
OFx1MDVlMFx1MDVkNCBcdTA1ZGMte2RvbmdsZX0sIDkwXHUwMGIwID0gXHUwNWU2XHUwNWQzLCAx
ODBcdTAwYjAgPSBcdTA1ZDJcdTA1ZDEsIFwiXHUwNWU5XHUwNWQ1XHUwNWRiXHUwNWQxXCIgPSBc
dTA1ZDBcdTA1ZDVcdTA1ZTRcdTA1ZTdcdTA1ZDkgXHUwNWUyXHUwNWRjIFx1MDVkNFx1MDVkYlx1
MDVkOVx1MDVlMVx1MDVkMC4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0s
DQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDZcdTA1ZDVcdTA1ZTgg
XHUwNWRjLUJCIFx1MDVkNVx1MDVkY1x1MDVkN1x1MDVlNSBcIlx1MDVkNFx1MDVkMVx1MDVkMFwi
LiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfQ0KICAgICAgXSwNCiAgICAg
ICJmaW5pc2giOiBbDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZTBcdTA1ZWFc
dTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVkNVx1MDVkY1x1MDVkY1x1MDVkNCBc
dTA1ZGUte21pY30gXHUwNWQ1XHUwNWQ0XHUwNWQ3XHUwNWQ2XHUwNWU4IFx1MDVkMFx1MDVlYSBc
dTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUwNWRjXHUwNWU0XHUwNWQzXHUwNWQ5XHUwNWRkIFx1
MDVkY1x1MDVlNFx1MDVlMFx1MDVkOSBcdTA1ZDRcdTA1ZDFcdTA1ZDNcdTA1ZDlcdTA1ZTdcdTA1
ZDQgXHUwNWQ0XHUwNWQxXHUwNWQwXHUwNWQ0LiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCIN
CiAgICAgICAgfQ0KICAgICAgXQ0KICAgIH0sDQogICAgew0KICAgICAgImlkIjogImEwNy1ib2R5
LWJsb2NraW5nIiwNCiAgICAgICJzdGFnZSI6IDUsDQogICAgICAidGl0bGUiOiAiXHUwNWQ3XHUw
NWUxXHUwNWQ5XHUwNWRlXHUwNWVhIFx1MDVkMlx1MDVkNVx1MDVlMyIsDQogICAgICAid2h5Ijog
Ilx1MDVkMlx1MDVkNVx1MDVlMyBcdTA1ZDBcdTA1ZDNcdTA1ZGQgXHUwNWQxXHUwNWQ1XHUwNWRj
XHUwNWUyIDIuNCBHSHosIFx1MDVkNS17bWljfSBcdTA1ZDlcdTA1ZDRcdTA1ZDlcdTA1ZDQgXHUw
NWUyXHUwNWRjIFx1MDVkMFx1MDVkM1x1MDVkZC4gXHUwNWRlXHUwNWQ1XHUwNWQzXHUwNWQzIFx1
MDVkYlx1MDVkZVx1MDVkNCBcdTA1ZDlcdTA1ZDMgXHUwNWQwXHUwNWQ1IFx1MDVkMlx1MDVkNVx1
MDVlMyBcdTA1ZGVcdTA1ZDVcdTA1ZThcdTA1ZDlcdTA1ZDNcdTA1ZDlcdTA1ZGQsIFx1MDVkNVx1
MDVlN1x1MDVkNVx1MDVkMVx1MDVlMiBcdTA1ZGVcdTA1ZThcdTA1ZDVcdTA1ZDVcdTA1ZDcgXHUw
NWQ0XHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVlMFx1MDVkM1x1MDVlOFx1MDVlOS4iLA0KICAgICAg
Im1vZGUiOiAicmFkaW8iLA0KICAgICAgInJlY29yZCI6IHRydWUsDQogICAgICAic2V0dGxlX3Mi
OiAyMCwNCiAgICAgICJnZWFyIjogWw0KICAgICAgICAiXHUwNWUxXHUwNWQ1XHUwNWRjXHUwNWRj
XHUwNWVhIExpUG8gXHUwNWU3XHUwNWQ4XHUwNWUwXHUwNWQ0IiwNCiAgICAgICAgIlx1MDVlMVx1
MDVlOFx1MDVkOCBcdTA1ZGVcdTA1ZDNcdTA1ZDlcdTA1ZDNcdTA1ZDQiDQogICAgICBdLA0KICAg
ICAgInNldHVwIjogWw0KICAgICAgICAie21pY30gXHUwNWUyXHUwNWRjIFx1MDVlMVx1MDVkNVx1
MDVkY1x1MDVkY1x1MDVlYSBMaVBvLCAxMCBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWRlLXtkb25n
bGV9LCBcdTA1ZTdcdTA1ZDUgXHUwNWU4XHUwNWQwXHUwNWQ5XHUwNWQ5XHUwNWQ0LiINCiAgICAg
IF0sDQogICAgICAicGFyYW1zIjogew0KICAgICAgICAibGluayI6ICJlc3Bub3ciLA0KICAgICAg
ICAic3JjIjogInRvbmUiLA0KICAgICAgICAicmF0ZSI6IDE2MDAwLA0KICAgICAgICAiY29kZWMi
OiAiYWRwY20iLA0KICAgICAgICAiZnJhbWVfbXMiOiAyMCwNCiAgICAgICAgInR4cHdyIjogOCwN
CiAgICAgICAgImNoIjogNg0KICAgICAgfSwNCiAgICAgICJzd2VlcCI6IG51bGwsDQogICAgICAi
bWFudWFsX3N3ZWVwIjogew0KICAgICAgICAiZmllbGQiOiAib2JzdGFjbGUiLA0KICAgICAgICAi
dmFsdWVzIjogWw0KICAgICAgICAgICJcdTA1ZDdcdTA1ZDVcdTA1ZTRcdTA1ZTlcdTA1ZDkiLA0K
ICAgICAgICAgICJcdTA1ZDlcdTA1ZDMgXHUwNWUxXHUwNWQ1XHUwNWQyXHUwNWU4XHUwNWVhIiwN
CiAgICAgICAgICAiXHUwNWRiXHUwNWQ5XHUwNWUxIFx1MDVkZVx1MDVkNVx1MDVkYyIsDQogICAg
ICAgICAgIlx1MDVkYlx1MDVkOVx1MDVlMSBcdTA1ZDJcdTA1ZDEgXHUwNWRjXHUwNWQzXHUwNWQ1
XHUwNWUwXHUwNWQyXHUwNWRjIg0KICAgICAgICBdDQogICAgICB9LA0KICAgICAgInN0ZXBfcyI6
IDIwLA0KICAgICAgInNpZ25hbCI6ICJub25lIiwNCiAgICAgICJtZXRyaWNzIjogWw0KICAgICAg
ICAicnNzaV9hdmciLA0KICAgICAgICAicnNzaV9taW4iLA0KICAgICAgICAibG9zc19wY3QiLA0K
ICAgICAgICAiZHJvcG91dHMiLA0KICAgICAgICAiZHJvcG91dF9tYXhfbXMiDQogICAgICBdLA0K
ICAgICAgIm1hbnVhbCI6IFsNCiAgICAgICAgIm9ic3RhY2xlIiwNCiAgICAgICAgImRpc3RhbmNl
X20iLA0KICAgICAgICAicmF0aW5nIiwNCiAgICAgICAgIm5vdGVzIg0KICAgICAgXSwNCiAgICAg
ICJwcmVwIjogWw0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWUwXHUwNWVhXHUw
NWU3IFx1MDVkMFx1MDVlYSBcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWQ0LVVTQiBcdTA1ZGUte21p
Y30uIiwNCiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29mZiINCiAgICAgICAgfSwNCiAgICAg
ICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVlMFx1MDVlYVx1MDVlNyBcdTA1ZDBcdTA1ZWEg
XHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVkZS17bWljfSAoXHUwNWQwXHUwNWRkIFx1MDVk
ZVx1MDVkN1x1MDVkNVx1MDVkMVx1MDVlOCkuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0K
ICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQxXHUw
NWU4IFx1MDVlMVx1MDVkNVx1MDVkY1x1MDVkY1x1MDVlYSBMaVBvIFx1MDVkOFx1MDVlMlx1MDVk
NVx1MDVlMFx1MDVkNCAoXHUwNWRlXHUwNWUyXHUwNWRjIDMuOCBWKSBcdTA1ZGMte21pY306IFx1
MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZGMtQkFUKywgXHUwNWU5XHUwNWQ3XHUwNWQ1XHUw
NWU4IFx1MDVkYy1CQVRcdTIyMTIuIiwNCiAgICAgICAgICAid2FpdCI6ICJtaWNfbGluayINCiAg
ICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVkM1x1MDVk
MCBcdTA1ZTlcdTA1ZDRcdTA1ZDBcdTA1ZTBcdTA1ZDhcdTA1ZTBcdTA1ZDQgXHUwNWQ0XHUwNWQ3
XHUwNWQ5XHUwNWU2XHUwNWQ1XHUwNWUwXHUwNWQ5XHUwNWVhIFx1MDVkZVx1MDVkN1x1MDVkNVx1
MDVkMVx1MDVlOFx1MDVlYSBcdTA1ZGMte21pY30gKFx1MDVkZVx1MDVkN1x1MDVkMVx1MDVlOCBV
LkZMIFx1MDVkY1x1MDVkN1x1MDVkNVx1MDVlNSBcdTA1ZTJcdTA1ZDMgXHUwNWQ0XHUwNWUxXHUw
NWQ1XHUwNWUzKS4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0sDQogICAg
ICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQy
XHUwNWRkIFx1MDVkYy17ZG9uZ2xlfSBcdTA1ZGVcdTA1ZDdcdTA1ZDVcdTA1ZDFcdTA1ZThcdTA1
ZWEgXHUwNWQwXHUwNWUwXHUwNWQ4XHUwNWUwXHUwNWQ0IFx1MDVkN1x1MDVkOVx1MDVlNlx1MDVk
NVx1MDVlMFx1MDVkOVx1MDVlYSwgXHUwNWUyXHUwNWQ1XHUwNWRlXHUwNWQzXHUwNWVhIFx1MDVk
MFx1MDVlMFx1MDVkYlx1MDVkOVx1MDVlYS4gXHUwNWQ0XHUwNWQ5XHUwNWQwIFx1MDVlMFx1MDVl
OVx1MDVkMFx1MDVlOFx1MDVlYSBcdTA1ZGVcdTA1ZDdcdTA1ZDVcdTA1ZDFcdTA1ZThcdTA1ZWEg
XHUwNWQxXHUwNWRiXHUwNWRjIFx1MDVkNFx1MDVkMVx1MDVkM1x1MDVkOVx1MDVlN1x1MDVkNVx1
MDVlYS4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0sDQogICAgICAgIHsN
CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZTFcdTA1ZGVcdTA1ZGYgXHUwNWUyXHUwNWRjIFx1MDVk
NFx1MDVlOFx1MDVlNlx1MDVlNFx1MDVkNCBcdTA1ZTBcdTA1ZTdcdTA1ZDVcdTA1ZDNcdTA1ZDQg
MTAgXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkZS17ZG9uZ2xlfSwgXHUwNWU3XHUwNWQ1IFx1MDVl
OFx1MDVkMFx1MDVkOVx1MDVkOVx1MDVkNC4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQog
ICAgICAgIH0NCiAgICAgIF0sDQogICAgICAiZWFjaCI6IFsNCiAgICAgICAgew0KICAgICAgICAg
ICJ0ZXh0IjogIlx1MDVkZVx1MDVlNlx1MDVkMSBcdTA1ZDFcdTA1ZTZcdTA1ZTJcdTA1ZDMgXHUw
NWQ0XHUwNWQ2XHUwNWQ0OiB7dmFsdWV9LiBcdTA1ZGNcdTA1ZDdcdTA1ZTUgXCJcdTA1ZDRcdTA1
ZDFcdTA1ZDBcIiBcdTA1ZDVcdTA1ZDlcdTA1ZTkgXHUwNWRjXHUwNWRhIDIwIFx1MDVlOVx1MDVl
MFx1MDVkOVx1MDVkNVx1MDVlYSBcdTA1ZGNcdTA1ZDRcdTA1ZDJcdTA1ZDlcdTA1ZTI6IFx1MDVl
Mlx1MDVkZVx1MDVkNVx1MDVkMyAxMCBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWRlLXtkb25nbGV9
IFx1MDVlMlx1MDVkZCB7bWljfSBcdTA1ZDFcdTA1ZGVcdTA1ZTZcdTA1ZDEgXHUwNWQ0XHUwNWQ2
XHUwNWQ0LiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAg
ew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVlMlx1MDVkZVx1MDVkNVx1MDVkMyBcdTA1ZDFcdTA1
ZGNcdTA1ZDkgXHUwNWRjXHUwNWQ2XHUwNWQ1XHUwNWQ2IFx1MDVlMlx1MDVkMyBcdTA1ZTlcdTA1
ZDRcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDhcdTA1ZDQgXHUwNWUwXHUwNWQyXHUwNWRlXHUwNWU4
XHUwNWVhICgyMCBcdTA1ZTlcdTA1ZTBcdTA1ZDlcdTA1ZDVcdTA1ZWEpLCBcdTA1ZDVcdTA1ZDBc
dTA1ZDYgXHUwNWQ3XHUwNWQ2XHUwNWQ1XHUwNWU4IFx1MDVkYy1CQi4iLA0KICAgICAgICAgICJ3
YWl0IjogIm5leHQiDQogICAgICAgIH0NCiAgICAgIF0sDQogICAgICAiZmluaXNoIjogWw0KICAg
ICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWUwXHUwNWVhXHUwNWU3IFx1MDVkMFx1MDVl
YSBcdTA1ZDRcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZDQgXHUwNWRlLXttaWN9IFx1MDVk
NVx1MDVkNFx1MDVkN1x1MDVkNlx1MDVlOCBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0
XHUwNWU3IFx1MDVkY1x1MDVlNFx1MDVkM1x1MDVkOVx1MDVkZCBcdTA1ZGNcdTA1ZTRcdTA1ZTBc
dTA1ZDkgXHUwNWQ0XHUwNWQxXHUwNWQzXHUwNWQ5XHUwNWU3XHUwNWQ0IFx1MDVkNFx1MDVkMVx1
MDVkMFx1MDVkNC4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0NCiAgICAg
IF0NCiAgICB9LA0KICAgIHsNCiAgICAgICJpZCI6ICJhMDgtd2FsbHMiLA0KICAgICAgInN0YWdl
IjogNSwNCiAgICAgICJ0aXRsZSI6ICJcdTA1ZTdcdTA1ZDlcdTA1ZThcdTA1ZDVcdTA1ZWEgXHUw
NWQ1XHUwNWRlXHUwNWRiXHUwNWU5XHUwNWQ1XHUwNWRjXHUwNWQ5XHUwNWRkIiwNCiAgICAgICJ3
aHkiOiAiXHUwNWRiXHUwNWRlXHUwNWQ0IFx1MDVkYlx1MDVkYyBcdTA1ZTFcdTA1ZDVcdTA1ZDIg
XHUwNWU3XHUwNWQ5XHUwNWU4IFx1MDVkZVx1MDVkNVx1MDVlOFx1MDVkOVx1MDVkMywgXHUwNWRi
XHUwNWQzXHUwNWQ5IFx1MDVkY1x1MDVkM1x1MDVlMlx1MDVlYSBcdTA1ZDBcdTA1ZGQgMTAgXHUw
NWUyXHUwNWQzIDE1IFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZGVcdTA1ZDdcdTA1ZDZcdTA1ZDlc
dTA1ZTdcdTA1ZDlcdTA1ZGQgXHUwNWQyXHUwNWRkIFx1MDVkMVx1MDVkOVx1MDVkZiBcdTA1ZDdc
dTA1ZDNcdTA1ZThcdTA1ZDlcdTA1ZGQuIiwNCiAgICAgICJtb2RlIjogInJhZGlvIiwNCiAgICAg
ICJyZWNvcmQiOiB0cnVlLA0KICAgICAgInNldHRsZV9zIjogNSwNCiAgICAgICJnZWFyIjogWw0K
ICAgICAgICAiXHUwNWUxXHUwNWQ1XHUwNWRjXHUwNWRjXHUwNWVhIExpUG8gXHUwNWU3XHUwNWQ4
XHUwNWUwXHUwNWQ0IiwNCiAgICAgICAgIlx1MDVlMVx1MDVlOFx1MDVkOCBcdTA1ZGVcdTA1ZDNc
dTA1ZDlcdTA1ZDNcdTA1ZDQiDQogICAgICBdLA0KICAgICAgInNldHVwIjogWw0KICAgICAgICAi
e21pY30gXHUwNWUyXHUwNWRjIFx1MDVlMVx1MDVkNVx1MDVkY1x1MDVkY1x1MDVlYSBMaVBvLCBc
dTA1ZGVcdTA1ZDVcdTA1ZDZcdTA1ZDYgXHUwNWQxXHUwNWQ5XHUwNWRmIFx1MDVkN1x1MDVkM1x1
MDVlOFx1MDVkOVx1MDVkZC4ge2RvbmdsZX0gXHUwNWQxLUJCIFx1MDVkY1x1MDVkMCBcdTA1ZDZc
dTA1ZDYuIg0KICAgICAgXSwNCiAgICAgICJwYXJhbXMiOiB7DQogICAgICAgICJsaW5rIjogImVz
cG5vdyIsDQogICAgICAgICJzcmMiOiAidG9uZSIsDQogICAgICAgICJyYXRlIjogMTYwMDAsDQog
ICAgICAgICJjb2RlYyI6ICJhZHBjbSIsDQogICAgICAgICJmcmFtZV9tcyI6IDIwLA0KICAgICAg
ICAidHhwd3IiOiAyMCwNCiAgICAgICAgImNoIjogNg0KICAgICAgfSwNCiAgICAgICJzd2VlcCI6
IG51bGwsDQogICAgICAibWFudWFsX3N3ZWVwIjogew0KICAgICAgICAiZmllbGQiOiAib2JzdGFj
bGUiLA0KICAgICAgICAidmFsdWVzIjogWw0KICAgICAgICAgICJcdTA1ZTdcdTA1ZDUgXHUwNWU4
XHUwNWQwXHUwNWQ5XHUwNWQ5XHUwNWQ0IiwNCiAgICAgICAgICAiXHUwNWQzXHUwNWRjXHUwNWVh
IFx1MDVlMlx1MDVlNSIsDQogICAgICAgICAgIlx1MDVlN1x1MDVkOVx1MDVlOCBcdTA1ZDJcdTA1
ZDFcdTA1ZTEiLA0KICAgICAgICAgICJcdTA1ZTdcdTA1ZDlcdTA1ZTggXHUwNWQxXHUwNWRjXHUw
NWQ1XHUwNWU3XHUwNWQ5XHUwNWRkIiwNCiAgICAgICAgICAiMiBcdTA1ZTdcdTA1ZDlcdTA1ZThc
dTA1ZDVcdTA1ZWEiDQogICAgICAgIF0NCiAgICAgIH0sDQogICAgICAic3RlcF9zIjogMjAsDQog
ICAgICAic2lnbmFsIjogIm5vbmUiLA0KICAgICAgIm1ldHJpY3MiOiBbDQogICAgICAgICJyc3Np
X2F2ZyIsDQogICAgICAgICJyc3NpX21pbiIsDQogICAgICAgICJsb3NzX3BjdCIsDQogICAgICAg
ICJkcm9wb3V0cyIsDQogICAgICAgICJkcm9wb3V0X21heF9tcyINCiAgICAgIF0sDQogICAgICAi
bWFudWFsIjogWw0KICAgICAgICAib2JzdGFjbGUiLA0KICAgICAgICAiZGlzdGFuY2VfbSIsDQog
ICAgICAgICJub3RlcyINCiAgICAgIF0sDQogICAgICAicHJlcCI6IFsNCiAgICAgICAgew0KICAg
ICAgICAgICJ0ZXh0IjogIlx1MDVlMFx1MDVlYVx1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWRiXHUw
NWQxXHUwNWRjIFx1MDVkNC1VU0IgXHUwNWRlLXttaWN9LiIsDQogICAgICAgICAgIndhaXQiOiAi
bWljX3VzYl9vZmYiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJc
dTA1ZTBcdTA1ZWFcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyBc
dTA1ZGUte21pY30gKFx1MDVkMFx1MDVkZCBcdTA1ZGVcdTA1ZDdcdTA1ZDVcdTA1ZDFcdTA1ZTgp
LiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAg
ICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1
ZGNcdTA1ZWEgTGlQbyBcdTA1ZDhcdTA1ZTJcdTA1ZDVcdTA1ZTBcdTA1ZDQgKFx1MDVkZVx1MDVl
Mlx1MDVkYyAzLjggVikgXHUwNWRjLXttaWN9OiBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUw
NWRjLUJBVCssIFx1MDVlOVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZGMtQkFUXHUyMjEyLiIsDQog
ICAgICAgICAgIndhaXQiOiAibWljX2xpbmsiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAg
ICAgICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWQwXHUwNWUw
XHUwNWQ4XHUwNWUwXHUwNWQ0IFx1MDVkNFx1MDVkN1x1MDVkOVx1MDVlNlx1MDVkNVx1MDVlMFx1
MDVkOVx1MDVlYSBcdTA1ZGVcdTA1ZDdcdTA1ZDVcdTA1ZDFcdTA1ZThcdTA1ZWEgXHUwNWRjLXtt
aWN9IChcdTA1ZGVcdTA1ZDdcdTA1ZDFcdTA1ZTggVS5GTCBcdTA1ZGNcdTA1ZDdcdTA1ZDVcdTA1
ZTUgXHUwNWUyXHUwNWQzIFx1MDVkNFx1MDVlMVx1MDVkNVx1MDVlMykuIiwNCiAgICAgICAgICAi
d2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAi
XHUwNWQ1XHUwNWQzXHUwNWQwIFx1MDVlOVx1MDVkMlx1MDVkZCBcdTA1ZGMte2RvbmdsZX0gXHUw
NWRlXHUwNWQ3XHUwNWQ1XHUwNWQxXHUwNWU4XHUwNWVhIFx1MDVkMFx1MDVlMFx1MDVkOFx1MDVl
MFx1MDVkNCBcdTA1ZDdcdTA1ZDlcdTA1ZTZcdTA1ZDVcdTA1ZTBcdTA1ZDlcdTA1ZWEsIFx1MDVl
Mlx1MDVkNVx1MDVkZVx1MDVkM1x1MDVlYSBcdTA1ZDBcdTA1ZTBcdTA1ZGJcdTA1ZDlcdTA1ZWEu
IFx1MDVkNFx1MDVkOVx1MDVkMCBcdTA1ZTBcdTA1ZTlcdTA1ZDBcdTA1ZThcdTA1ZWEgXHUwNWRl
XHUwNWQ3XHUwNWQ1XHUwNWQxXHUwNWU4XHUwNWVhIFx1MDVkMVx1MDVkYlx1MDVkYyBcdTA1ZDRc
dTA1ZDFcdTA1ZDNcdTA1ZDlcdTA1ZTdcdTA1ZDVcdTA1ZWEuIiwNCiAgICAgICAgICAid2FpdCI6
ICJuZXh0Ig0KICAgICAgICB9DQogICAgICBdLA0KICAgICAgImVhY2giOiBbDQogICAgICAgIHsN
CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZTBcdTA1ZDcgXHUwNWQwXHUwNWVhIHttaWN9
IFx1MDVkYlx1MDVkYSBcdTA1ZTlcdTA1ZDFcdTA1ZDlcdTA1ZTBcdTA1ZDUgXHUwNWRjXHUwNWQx
XHUwNWQ5XHUwNWRmIHtkb25nbGV9IFx1MDVkOVx1MDVlOToge3ZhbHVlfS4gXHUwNWQwXHUwNWQ1
XHUwNWVhXHUwNWQ1IFx1MDVkMlx1MDVkNVx1MDVkMVx1MDVkNCBcdTA1ZDVcdTA1ZDBcdTA1ZDVc
dTA1ZWFcdTA1ZDQgXHUwNWQwXHUwNWQ1XHUwNWU4XHUwNWQ5XHUwNWQ5XHUwNWUwXHUwNWQ4XHUw
NWU2XHUwNWQ5XHUwNWQ0IFx1MDVkMVx1MDVkYlx1MDVkYyBcdTA1ZDRcdTA1ZTZcdTA1ZTJcdTA1
ZDNcdTA1ZDlcdTA1ZGQuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0K
ICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWRlXHUwNWQzXHUwNWQ1XHUwNWQzIFx1
MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZGVcdTA1ZThcdTA1ZDdcdTA1ZTcgXHUwNWQxXHUwNWUxXHUw
NWU4XHUwNWQ4LCBcdTA1ZDdcdTA1ZDZcdTA1ZDVcdTA1ZTggXHUwNWRjLUJCIFx1MDVkNVx1MDVk
Y1x1MDVkN1x1MDVlNSBcIlx1MDVkNFx1MDVkMVx1MDVkMFwiLiBcdTA1ZDBcdTA1ZDdcdTA1ZThc
dTA1ZDkgXHUwNWQ0XHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQ4XHUwNWQ0IFx1MDVkNFx1MDVlN1x1
MDVkY1x1MDVkMyBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWRlXHUwNWU4XHUwNWQ3XHUwNWU3LiBc
dTA1ZDBcdTA1ZGQgXHUwNWQ0XHUwNWQwXHUwNWQ1XHUwNWQxXHUwNWQzXHUwNWRmIDEwMCUsIFx1
MDVlOFx1MDVlOVx1MDVkNVx1MDVkZCBcdTA1ZDVcdTA1ZDRcdTA1ZGVcdTA1ZTlcdTA1ZGEuIiwN
CiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9DQogICAgICBdLA0KICAgICAgImZp
bmlzaCI6IFsNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVlMFx1MDVlYVx1MDVl
NyBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWQ1XHUwNWRjXHUwNWRjXHUwNWQ0IFx1MDVk
ZS17bWljfSBcdTA1ZDVcdTA1ZDRcdTA1ZDdcdTA1ZDZcdTA1ZTggXHUwNWQwXHUwNWVhIFx1MDVk
NFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZGNcdTA1ZTRcdTA1ZDNcdTA1ZDlcdTA1ZGQgXHUwNWRj
XHUwNWU0XHUwNWUwXHUwNWQ5IFx1MDVkNFx1MDVkMVx1MDVkM1x1MDVkOVx1MDVlN1x1MDVkNCBc
dTA1ZDRcdTA1ZDFcdTA1ZDBcdTA1ZDQuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAg
ICAgICB9DQogICAgICBdDQogICAgfSwNCiAgICB7DQogICAgICAiaWQiOiAiYTA5LWRvbmdsZS1w
bGFjZW1lbnQiLA0KICAgICAgInN0YWdlIjogNSwNCiAgICAgICJ0aXRsZSI6ICJcdTA1ZGVcdTA1
ZDlcdTA1ZTdcdTA1ZDVcdTA1ZGQgXHUwNWQ0XHUwNWQzXHUwNWQ1XHUwNWUwXHUwNWQyXHUwNWRj
OiBcdTA1ZDlcdTA1ZTlcdTA1ZDlcdTA1ZThcdTA1ZDVcdTA1ZWEgXHUwNWQxLUJCIFx1MDVkZVx1
MDVkNVx1MDVkYyBcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWRlXHUwNWQwXHUwNWU4XHUwNWQ5XHUw
NWRhIiwNCiAgICAgICJ3aHkiOiAiXHUwNWQ0XHUwNWRlXHUwNWQ3XHUwNWU5XHUwNWQxIFx1MDVk
N1x1MDVkNVx1MDVlMVx1MDVkZCBcdTA1ZDVcdTA1ZGVcdTA1ZThcdTA1ZTJcdTA1ZDlcdTA1ZTkg
Mi40IEdIei4gXHUwNWRlXHUwNWQ1XHUwNWQzXHUwNWQzIFx1MDVkYlx1MDVkZVx1MDVkNCBcdTA1
ZGJcdTA1ZDFcdTA1ZGMgVVNCIFx1MDVkZVx1MDVkMFx1MDVlOFx1MDVkOVx1MDVkYSBcdTA1ZTlc
dTA1ZGVcdTA1ZDVcdTA1ZTZcdTA1ZDlcdTA1ZDAgXHUwNWQwXHUwNWVhIHtkb25nbGV9IFx1MDVk
ZVx1MDVkNFx1MDVlNlx1MDVkYyBcdTA1ZGVcdTA1ZDVcdTA1ZTFcdTA1ZDlcdTA1ZTMuIiwNCiAg
ICAgICJtb2RlIjogInJhZGlvIiwNCiAgICAgICJyZWNvcmQiOiB0cnVlLA0KICAgICAgInNldHRs
ZV9zIjogNSwNCiAgICAgICJnZWFyIjogWw0KICAgICAgICAiXHUwNWUxXHUwNWQ1XHUwNWRjXHUw
NWRjXHUwNWVhIExpUG8gXHUwNWU3XHUwNWQ4XHUwNWUwXHUwNWQ0IiwNCiAgICAgICAgIlx1MDVl
MVx1MDVlOFx1MDVkOCBcdTA1ZGVcdTA1ZDNcdTA1ZDlcdTA1ZDNcdTA1ZDQiLA0KICAgICAgICAi
XHUwNWRiXHUwNWQxXHUwNWRjIFVTQiBcdTA1ZGVcdTA1ZDBcdTA1ZThcdTA1ZDlcdTA1ZGEgMSBc
dTA1ZGVcdTA1ZDhcdTA1ZTgiDQogICAgICBdLA0KICAgICAgInNldHVwIjogWw0KICAgICAgICAi
e21pY30gXHUwNWUyXHUwNWRjIFx1MDVlMVx1MDVkNVx1MDVkY1x1MDVkY1x1MDVlYSBMaVBvLCAx
MCBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWRlLXtkb25nbGV9LCBcdTA1ZTdcdTA1ZDUgXHUwNWU4
XHUwNWQwXHUwNWQ5XHUwNWQ5XHUwNWQ0LiINCiAgICAgIF0sDQogICAgICAicGFyYW1zIjogew0K
ICAgICAgICAibGluayI6ICJlc3Bub3ciLA0KICAgICAgICAic3JjIjogInRvbmUiLA0KICAgICAg
ICAicmF0ZSI6IDE2MDAwLA0KICAgICAgICAiY29kZWMiOiAiYWRwY20iLA0KICAgICAgICAiZnJh
bWVfbXMiOiAyMCwNCiAgICAgICAgInR4cHdyIjogOCwNCiAgICAgICAgImNoIjogNg0KICAgICAg
fSwNCiAgICAgICJzd2VlcCI6IG51bGwsDQogICAgICAibWFudWFsX3N3ZWVwIjogew0KICAgICAg
ICAiZmllbGQiOiAibm90ZXMiLA0KICAgICAgICAidmFsdWVzIjogWw0KICAgICAgICAgICJVU0Ig
XHUwNWQ5XHUwNWU5XHUwNWQ5XHUwNWU4IiwNCiAgICAgICAgICAiXHUwNWRiXHUwNWQxXHUwNWRj
IFx1MDVkZVx1MDVkMFx1MDVlOFx1MDVkOVx1MDVkYSAxIFx1MDVkZVx1MDVkOFx1MDVlOCINCiAg
ICAgICAgXQ0KICAgICAgfSwNCiAgICAgICJzdGVwX3MiOiAyMCwNCiAgICAgICJzaWduYWwiOiAi
bm9uZSIsDQogICAgICAibWV0cmljcyI6IFsNCiAgICAgICAgInJzc2lfYXZnIiwNCiAgICAgICAg
InJzc2lfbWluIiwNCiAgICAgICAgImxvc3NfcGN0IiwNCiAgICAgICAgImRyb3BvdXRzIg0KICAg
ICAgXSwNCiAgICAgICJtYW51YWwiOiBbDQogICAgICAgICJub3RlcyINCiAgICAgIF0sDQogICAg
ICAicHJlcCI6IFsNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVlMFx1MDVlYVx1
MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWRiXHUwNWQxXHUwNWRjIFx1MDVkNC1VU0IgXHUwNWRlLXtt
aWN9LiIsDQogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vZmYiDQogICAgICAgIH0sDQogICAg
ICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZTBcdTA1ZWFcdTA1ZTcgXHUwNWQwXHUwNWVh
IFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZGUte21pY30gKFx1MDVkMFx1MDVkZCBcdTA1
ZGVcdTA1ZDdcdTA1ZDVcdTA1ZDFcdTA1ZTgpLiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCIN
CiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkMVx1
MDVlOCBcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZWEgTGlQbyBcdTA1ZDhcdTA1ZTJcdTA1
ZDVcdTA1ZTBcdTA1ZDQgKFx1MDVkZVx1MDVlMlx1MDVkYyAzLjggVikgXHUwNWRjLXttaWN9OiBc
dTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWRjLUJBVCssIFx1MDVlOVx1MDVkN1x1MDVkNVx1
MDVlOCBcdTA1ZGMtQkFUXHUyMjEyLiIsDQogICAgICAgICAgIndhaXQiOiAibWljX2xpbmsiDQog
ICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1
ZDAgXHUwNWU5XHUwNWQ0XHUwNWQwXHUwNWUwXHUwNWQ4XHUwNWUwXHUwNWQ0IFx1MDVkNFx1MDVk
N1x1MDVkOVx1MDVlNlx1MDVkNVx1MDVlMFx1MDVkOVx1MDVlYSBcdTA1ZGVcdTA1ZDdcdTA1ZDVc
dTA1ZDFcdTA1ZThcdTA1ZWEgXHUwNWRjLXttaWN9IChcdTA1ZGVcdTA1ZDdcdTA1ZDFcdTA1ZTgg
VS5GTCBcdTA1ZGNcdTA1ZDdcdTA1ZDVcdTA1ZTUgXHUwNWUyXHUwNWQzIFx1MDVkNFx1MDVlMVx1
MDVkNVx1MDVlMykuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAg
ICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWQ1XHUwNWQzXHUwNWQwIFx1MDVlOVx1MDVk
Mlx1MDVkZCBcdTA1ZGMte2RvbmdsZX0gXHUwNWRlXHUwNWQ3XHUwNWQ1XHUwNWQxXHUwNWU4XHUw
NWVhIFx1MDVkMFx1MDVlMFx1MDVkOFx1MDVlMFx1MDVkNCBcdTA1ZDdcdTA1ZDlcdTA1ZTZcdTA1
ZDVcdTA1ZTBcdTA1ZDlcdTA1ZWEsIFx1MDVlMlx1MDVkNVx1MDVkZVx1MDVkM1x1MDVlYSBcdTA1
ZDBcdTA1ZTBcdTA1ZGJcdTA1ZDlcdTA1ZWEuIFx1MDVkNFx1MDVkOVx1MDVkMCBcdTA1ZTBcdTA1
ZTlcdTA1ZDBcdTA1ZThcdTA1ZWEgXHUwNWRlXHUwNWQ3XHUwNWQ1XHUwNWQxXHUwNWU4XHUwNWVh
IFx1MDVkMVx1MDVkYlx1MDVkYyBcdTA1ZDRcdTA1ZDFcdTA1ZDNcdTA1ZDlcdTA1ZTdcdTA1ZDVc
dTA1ZWEuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAgICAgICB7
DQogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWUwXHUwNWQ3IFx1MDVkMFx1MDVlYSB7bWlj
fSAxMCBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWRlLXtkb25nbGV9LCBcdTA1ZDFcdTA1ZDJcdTA1
ZDVcdTA1ZDFcdTA1ZDQgMSBcdTA1ZGVcdTA1ZDhcdTA1ZTgsIFx1MDVlN1x1MDVkNSBcdTA1ZThc
dTA1ZDBcdTA1ZDlcdTA1ZDlcdTA1ZDQuIHtkb25nbGV9IFx1MDVkY1x1MDVkMCBcdTA1ZDZcdTA1
ZDYuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9DQogICAgICBdLA0KICAg
ICAgImVhY2giOiBbDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGVcdTA1ZDlc
dTA1ZTdcdTA1ZDVcdTA1ZGQge2RvbmdsZX0gXHUwNWQxXHUwNWU2XHUwNWUyXHUwNWQzIFx1MDVk
NFx1MDVkNlx1MDVkNDoge3ZhbHVlfS4gXHUwNWQxXHUwNWU2XHUwNWUyXHUwNWQzIFwiXHUwNWRi
XHUwNWQxXHUwNWRjIFx1MDVkZVx1MDVkMFx1MDVlOFx1MDVkOVx1MDVkYVwiOiBcdTA1ZTBcdTA1
ZWFcdTA1ZTcgXHUwNWQwXHUwNWVhIHtkb25nbGV9LCBcdTA1ZDdcdTA1ZDFcdTA1ZTggXHUwNWQw
XHUwNWQ1XHUwNWVhXHUwNWQ1IFx1MDVkY1x1MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZGVcdTA1ZDBc
dTA1ZThcdTA1ZDlcdTA1ZGEgMSBcdTA1ZGVcdTA1ZDhcdTA1ZTgsIFx1MDVkNFx1MDVlMFx1MDVk
NyBcdTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDUgXHUwNWRlXHUwNWQ1XHUwNWQyXHUwNWQxXHUwNWQ0
LCBcdTA1ZDVcdTA1ZDdcdTA1ZGJcdTA1ZDQgMTAgXHUwNWU5XHUwNWUwXHUwNWQ5XHUwNWQ1XHUw
NWVhLiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0K
ICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVkZVx1MDVlYVx1MDVkZiBcdTA1ZTkte2Rvbmds
ZX0gXHUwNWQ5XHUwNWU5XHUwNWRlXHUwNWUyIFx1MDVkMFx1MDVlYSB7bWljfS4iLA0KICAgICAg
ICAgICJ3YWl0IjogIm1pY19saW5rIg0KICAgICAgICB9DQogICAgICBdLA0KICAgICAgImZpbmlz
aCI6IFsNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVkN1x1MDVkNlx1
MDVlOCBcdTA1ZDBcdTA1ZWEge2RvbmdsZX0gXHUwNWQ5XHUwNWU5XHUwNWQ5XHUwNWU4XHUwNWQ1
XHUwNWVhIFx1MDVkYy1CQiBcdTA1ZDBcdTA1ZGQgXHUwNWVhXHUwNWU4XHUwNWU2XHUwNWQ0LCBc
dTA1ZDVcdTA1ZDRcdTA1ZGVcdTA1ZWFcdTA1ZGYgXHUwNWU5XHUwNWQ5XHUwNWQ1XHUwNWU0XHUw
NWQ5XHUwNWUyLiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAgICAg
ICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVlMFx1MDVlYVx1MDVlNyBcdTA1ZDBcdTA1ZWEg
XHUwNWQ0XHUwNWUxXHUwNWQ1XHUwNWRjXHUwNWRjXHUwNWQ0IFx1MDVkZS17bWljfSBcdTA1ZDVc
dTA1ZDRcdTA1ZDdcdTA1ZDZcdTA1ZTggXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1
MDVlNyBcdTA1ZGNcdTA1ZTRcdTA1ZDNcdTA1ZDlcdTA1ZGQgXHUwNWRjXHUwNWU0XHUwNWUwXHUw
NWQ5IFx1MDVkNFx1MDVkMVx1MDVkM1x1MDVkOVx1MDVlN1x1MDVkNCBcdTA1ZDRcdTA1ZDFcdTA1
ZDBcdTA1ZDQuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9DQogICAgICBd
LA0KICAgICAgIm5lZWRzX2dlYXIiOiAiXHUwNWRiXHUwNWQxXHUwNWRjIFVTQiBcdTA1ZGVcdTA1
ZDBcdTA1ZThcdTA1ZDlcdTA1ZGEgMSBcdTA1ZGUnIg0KICAgIH0sDQogICAgew0KICAgICAgImlk
IjogImIwMS1icm93bm91dC1zd2VlcCIsDQogICAgICAic3RhZ2UiOiA2LA0KICAgICAgInRpdGxl
IjogIlx1MDVkZVx1MDVlYVx1MDVkNyBcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZDQgXHUw
NWQ5XHUwNWQ1XHUwNWU4XHUwNWQzOiA0LjIgXHUwNWUyXHUwNWQzIDIuOCBWIiwNCiAgICAgICJ3
aHkiOiAiXHUwNWQwXHUwNWQ5XHUwNWU0XHUwNWQ0IFx1MDVkNFx1MDVkMFx1MDVkNVx1MDVkM1x1
MDVkOVx1MDVkNSBcdTA1ZDVcdTA1ZDRcdTA1ZTdcdTA1ZDlcdTA1ZTlcdTA1ZDVcdTA1ZTggXHUw
NWRlXHUwNWVhXHUwNWQ3XHUwNWQ5XHUwNWRjXHUwNWQ5XHUwNWRkIFx1MDVkY1x1MDVkNFx1MDVk
OVx1MDVlNFx1MDVkMlx1MDVlMiBcdTA1ZDVcdTA1ZDBcdTA1ZDlcdTA1ZTRcdTA1ZDQgXHUwNWQ0
XHUwNWRjXHUwNWQ1XHUwNWQ3IFx1MDVkZVx1MDVlYVx1MDVkMFx1MDVlNFx1MDVlMS4gXHUwNWU3
XHUwNWQ1XHUwNWQxXHUwNWUyIFx1MDVkZVx1MDVlYVx1MDVkNyBcdTA1ZTBcdTA1ZDlcdTA1ZWFc
dTA1ZDVcdTA1ZTcgXHUwNWQ1XHUwNWUwXHUwNWU0XHUwNWQ3IFx1MDVlMVx1MDVkNVx1MDVkY1x1
MDVkY1x1MDVkNCBcdTA1ZTlcdTA1ZDlcdTA1ZGVcdTA1ZDVcdTA1ZTlcdTA1ZDkuIiwNCiAgICAg
ICJtb2RlIjogInBvd2VyIiwNCiAgICAgICJyZWNvcmQiOiB0cnVlLA0KICAgICAgInNldHRsZV9z
IjogMTUsDQogICAgICAiZ2VhciI6IFsNCiAgICAgICAgIlx1MDVlMVx1MDVlNFx1MDVlNyIsDQog
ICAgICAgICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTgg
QSAoXHUwNWQ2XHUwNWU4XHUwNWRkKSIsDQogICAgICAgICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1
ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiAoXHUwNWRlXHUwNWVhXHUwNWQ3KSINCiAgICAg
IF0sDQogICAgICAic2V0dXAiOiBbDQogICAgICAgICJcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUwNWQz
XHUwNWU4XHUwNWRhIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1
MDVlOCBBLCBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTgg
QiBcdTA1ZTJcdTA1ZGMgXHUwNWQ0XHUwNWU0XHUwNWQzXHUwNWQ5XHUwNWRkLCB7ZG9uZ2xlfSBc
dTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWQwXHUwNWQ3XHUwNWQzLiINCiAgICAgIF0sDQogICAgICAi
cGFyYW1zIjogew0KICAgICAgICAibGluayI6ICJlc3Bub3ciLA0KICAgICAgICAic3JjIjogInRv
bmUiLA0KICAgICAgICAicmF0ZSI6IDE2MDAwLA0KICAgICAgICAiY29kZWMiOiAiYWRwY20iLA0K
ICAgICAgICAiZnJhbWVfbXMiOiAyMCwNCiAgICAgICAgInR4cHdyIjogMjAsDQogICAgICAgICJj
cHUiOiAyNDANCiAgICAgIH0sDQogICAgICAic3dlZXAiOiBudWxsLA0KICAgICAgIm1hbnVhbF9z
d2VlcCI6IHsNCiAgICAgICAgImZpZWxkIjogIlYiLA0KICAgICAgICAidmFsdWVzIjogWw0KICAg
ICAgICAgIDQuMiwNCiAgICAgICAgICAzLjksDQogICAgICAgICAgMy43LA0KICAgICAgICAgIDMu
NSwNCiAgICAgICAgICAzLjQsDQogICAgICAgICAgMy4zLA0KICAgICAgICAgIDMuMiwNCiAgICAg
ICAgICAzLjEsDQogICAgICAgICAgMywNCiAgICAgICAgICAyLjksDQogICAgICAgICAgMi44DQog
ICAgICAgIF0NCiAgICAgIH0sDQogICAgICAic3RlcF9zIjogMTUsDQogICAgICAic2lnbmFsIjog
Im5vbmUiLA0KICAgICAgIm1ldHJpY3MiOiBbDQogICAgICAgICJsb3NzX3BjdCIsDQogICAgICAg
ICJkcm9wb3V0cyIsDQogICAgICAgICJzbnJfZGIiLA0KICAgICAgICAidGhkX3BjdCIsDQogICAg
ICAgICJ0ZW1wX2MiLA0KICAgICAgICAicnNzaV9hdmciDQogICAgICBdLA0KICAgICAgIm1hbnVh
bCI6IFsNCiAgICAgICAgIlYiLA0KICAgICAgICAibUFfYXZnIiwNCiAgICAgICAgIm5vdGVzIg0K
ICAgICAgXSwNCiAgICAgICJwcmVwIjogWw0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAi
XHUwNWRiXHUwNWQxXHUwNWQ0IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBc
dTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChPVVRQVVQgT0ZGKS4iLA0KICAgICAgICAg
ICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6
ICJcdTA1ZGJcdTA1ZDVcdTA1ZDVcdTA1ZGYgXHUwNWQxXHUwNWUxXHUwNWU0XHUwNWU3IDMuOTAg
ViBcdTA1ZDVcdTA1ZDRcdTA1ZDJcdTA1ZDFcdTA1ZGNcdTA1ZWEgXHUwNWQ2XHUwNWU4XHUwNWRk
IDAuNTAgQS4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0sDQogICAgICAg
IHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1
ZGVcdTA1ZDhcdTA1ZTggQTogXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkMFx1MDVkM1x1MDVkNVx1
MDVkZCBcdTA1ZGNcdTA1ZTlcdTA1ZTdcdTA1ZTIgbUEsIFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1
ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWRjXHUwNWU5XHUwNWU3XHUwNWUyIENPTS4gXHUwNWQ3
XHUwNWQ1XHUwNWQyXHUwNWQ0IFx1MDVlMlx1MDVkYyBtQSBEQy4iLA0KICAgICAgICAgICJ3YWl0
IjogIm5leHQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1
ZDdcdTA1ZDVcdTA1ZDggXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVlOVx1MDVkYyBcdTA1
ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKCspIFx1MDVkMFx1MDVkYyBcdTA1ZTlcdTA1ZTdcdTA1ZTIg
bUEgXHUwNWU5XHUwNWRjIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVk
OFx1MDVlOCBBLiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAgICAg
ICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZGUtQ09NIFx1
MDVlOVx1MDVkYyBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1
ZTggQSBcdTA1ZDBcdTA1ZGMgXHUwNWU0XHUwNWQzIEJBVCsgXHUwNWQxXHUwNWQyXHUwNWQxIHtt
aWN9LiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0K
ICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZTlcdTA1ZDdcdTA1ZDVc
dTA1ZTggXHUwNWU5XHUwNWRjIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoXHUyMjEyKSBcdTA1
ZDBcdTA1ZGMgXHUwNWU0XHUwNWQzIEJBVFx1MjIxMiBcdTA1ZDFcdTA1ZDJcdTA1ZDEge21pY30u
IiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAg
ICAgICAgInRleHQiOiAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4
XHUwNWU4IEI6IFx1MDVkN1x1MDVkNVx1MDVkMlx1MDVkNCBcdTA1ZTJcdTA1ZGMgViBEQy4gXHUw
NWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZTJcdTA1ZGMgQkFU
KywgXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVlOVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZTJcdTA1
ZGMgQkFUXHUyMjEyIFx1MDVlOVx1MDVkYyB7bWljfS4iLA0KICAgICAgICAgICJ3YWl0IjogIm5l
eHQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDVcdTA1
ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWRiXHUwNWQxXHUwNWRjIFx1MDVkNFx1MDVkN1x1MDVl
YVx1MDVkNVx1MDVkYSBcdTA1ZGVcdTA1ZDdcdTA1ZDFcdTA1ZTggXHUwNWQwXHUwNWVhIHttaWN9
IFx1MDVkYy1CQi4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiLA0KICAgICAgICAgICJjYWJs
ZSI6ICJjdXQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1
ZDRcdTA1ZDNcdTA1ZGNcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVk
MFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBPTikuIFx1MDVkZVx1MDVk
NVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIFx1MDVlNlx1MDVlOFx1MDVk
OVx1MDVkYSBcdTA1ZGNcdTA1ZDRcdTA1ZThcdTA1ZDBcdTA1ZDVcdTA1ZWEgMy44NSBcdTA1ZTJc
dTA1ZDMgMy45NSBWLiIsDQogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vbiIsDQogICAgICAg
ICAgImNhYmxlIjogImN1dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0
IjogIlx1MDVkNFx1MDVkM1x1MDVkY1x1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUw
NWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoT1VUUFVUIE9OKS4gXHUw
NWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIgXHUwNWU2XHUw
NWU4XHUwNWQ5XHUwNWRhIFx1MDVkY1x1MDVkNFx1MDVlOFx1MDVkMFx1MDVkNVx1MDVlYSAzLjg1
IFx1MDVlMlx1MDVkMyAzLjk1IFYuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0IiwNCiAgICAg
ICAgICAiY2FibGUiOiAicmVndWxhciINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAg
ICJ0ZXh0IjogIlx1MDVkNFx1MDVlMFx1MDVkNyBcdTA1ZDBcdTA1ZWEge21pY30gMSBcdTA1ZGVc
dTA1ZDhcdTA1ZTggXHUwNWRlLXtkb25nbGV9LCBcdTA1ZTlcdTA1ZTBcdTA1ZDlcdTA1ZDRcdTA1
ZGQgXHUwNWUyXHUwNWRjIFx1MDVkNFx1MDVlOVx1MDVkNVx1MDVkY1x1MDVkN1x1MDVkZiwgXHUw
NWQxXHUwNWRjXHUwNWQ5IFx1MDVkN1x1MDVlNFx1MDVlNlx1MDVkOVx1MDVkZCBcdTA1ZDFcdTA1
ZDlcdTA1ZTBcdTA1ZDlcdTA1ZDRcdTA1ZGQuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0K
ICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWU4XHUwNWU3IFx1
MDVkOVx1MDVlOFx1MDVkOVx1MDVkM1x1MDVkNCwgXHUwNWU2XHUwNWUyXHUwNWQzIFx1MDVkMFx1
MDVkN1x1MDVlOFx1MDVkOSBcdTA1ZTZcdTA1ZTJcdTA1ZDMuIFx1MDVkMFx1MDVkZCB7bWljfSBc
dTA1ZDRcdTA1ZWFcdTA1ZDBcdTA1ZTRcdTA1ZTEsIFx1MDVlOFx1MDVlOVx1MDVkNVx1MDVkZCBc
dTA1ZDFcdTA1ZDRcdTA1ZTJcdTA1ZThcdTA1ZDVcdTA1ZWEgXHUwNWQ1XHUwNWQ0XHUwNWUyXHUw
NWRjXHUwNWQ0IFx1MDVkYy0zLjkwIFYgXHUwNWRjXHUwNWU0XHUwNWUwXHUwNWQ5IFx1MDVkYlx1
MDVkYyBcdTA1ZDNcdTA1ZDFcdTA1ZTggXHUwNWQwXHUwNWQ3XHUwNWU4LiIsDQogICAgICAgICAg
IndhaXQiOiAibmV4dCINCiAgICAgICAgfQ0KICAgICAgXSwNCiAgICAgICJlYWNoIjogWw0KICAg
ICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWRiXHUwNWQ1XHUwNWQ1XHUwNWRmIFx1MDVk
MFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUwNWRiXHUwNWRhIFx1MDVlOVx1MDVk
ZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIFx1MDVkZVx1MDVl
OFx1MDVkMFx1MDVkNCB7dmFsdWV9IFYgKFx1MDBiMTAuMDIpLiIsDQogICAgICAgICAgIndhaXQi
OiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVk
MVx1MDVkNlx1MDVkZVx1MDVkZiBcdTA1ZDRcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDhcdTA1ZDQg
XHUwNWQ0XHUwNWUxXHUwNWVhXHUwNWRiXHUwNWRjIFx1MDVlMlx1MDVkYyBcdTA1ZGVcdTA1ZDVc
dTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZDVcdTA1ZDZcdTA1ZGJc
dTA1ZDVcdTA1ZTggXHUwNWUyXHUwNWU4XHUwNWRhIFx1MDVkZVx1MDVkZVx1MDVkNVx1MDVlNlx1
MDVlMi4gXHUwNWQxXHUwNWUxXHUwNWQ1XHUwNWUzIFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkMyBc
dTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDUgKG1BKSBcdTA1ZDVcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUw
NWRlXHUwNWVhXHUwNWQ3IFx1MDVkZVx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVk
ZVx1MDVkOFx1MDVlOCBCIChWKS4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAg
IH0NCiAgICAgIF0sDQogICAgICAiZmluaXNoIjogWw0KICAgICAgICB7DQogICAgICAgICAgInRl
eHQiOiAiXHUwNWQ0XHUwNWQ3XHUwNWQ2XHUwNWU4IFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFc
dTA1ZTRcdTA1ZTcgXHUwNWRjLTMuOTAgVi4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQog
ICAgICAgIH0NCiAgICAgIF0NCiAgICB9LA0KICAgIHsNCiAgICAgICJpZCI6ICJiMDItbGlwby1z
YWciLA0KICAgICAgInN0YWdlIjogNiwNCiAgICAgICJ0aXRsZSI6ICJcdTA1ZTFcdTA1ZDVcdTA1
ZGNcdTA1ZGNcdTA1ZWEgTGlQbyBcdTA1ZTdcdTA1ZDhcdTA1ZTBcdTA1ZDQ6IFx1MDVlOVx1MDVl
N1x1MDVkOVx1MDVlMlx1MDVlYSBcdTA1ZGVcdTA1ZWFcdTA1ZDcgXHUwNWQxXHUwNWU0XHUwNWU4
XHUwNWU2XHUwNWQ5IFx1MDVlOVx1MDVkOVx1MDVkM1x1MDVkNVx1MDVlOCIsDQogICAgICAid2h5
IjogIlx1MDVkY1x1MDVlMVx1MDVkNVx1MDVkY1x1MDVkY1x1MDVkNCBcdTA1ZTdcdTA1ZDhcdTA1
ZTBcdTA1ZDQgXHUwNWQ5XHUwNWU5IFx1MDVkNFx1MDVlYVx1MDVlMFx1MDVkMlx1MDVkM1x1MDVk
NVx1MDVlYSBcdTA1ZTRcdTA1ZTBcdTA1ZDlcdTA1ZGVcdTA1ZDlcdTA1ZWEsIFx1MDVkNVx1MDVl
NFx1MDVlOFx1MDVlNlx1MDVkOSBcdTA1ZTlcdTA1ZDlcdTA1ZDNcdTA1ZDVcdTA1ZTggXHUwNWRl
XHUwNWQ1XHUwNWU4XHUwNWQ5XHUwNWQzXHUwNWQ5XHUwNWRkIFx1MDVkMFx1MDVlYSBcdTA1ZDRc
dTA1ZGVcdTA1ZWFcdTA1ZDcgXHUwNWRjXHUwNWU4XHUwNWQyXHUwNWUyLiBcdTA1ZGVcdTA1ZThc
dTA1ZDBcdTA1ZDQgXHUwNWQwXHUwNWRkIFx1MDVkNFx1MDVlMVx1MDVkNVx1MDVkY1x1MDVkY1x1
MDVkNCBcdTA1ZTlcdTA1ZDFcdTA1ZDdcdTA1ZThcdTA1ZTBcdTA1ZDUgXHUwNWVhXHUwNWQwXHUw
NWVhXHUwNWQ3XHUwNWRjIFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZGNcdTA1ZDVcdTA1ZDcgXHUw
NWQxXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVkMlx1MDVkMVx1MDVkNVx1MDVkNC4iLA0K
ICAgICAgIm1vZGUiOiAicG93ZXIiLA0KICAgICAgInJlY29yZCI6IHRydWUsDQogICAgICAic2V0
dGxlX3MiOiA1LA0KICAgICAgImdlYXIiOiBbDQogICAgICAgICJcdTA1ZTFcdTA1ZDVcdTA1ZGNc
dTA1ZGNcdTA1ZWEgTGlQbyBcdTA1ZTdcdTA1ZDhcdTA1ZTBcdTA1ZDQiLA0KICAgICAgICAiXHUw
NWUxXHUwNWU3XHUwNWQ1XHUwNWU0ICsgXHUwNWU0XHUwNWU4XHUwNWQ1XHUwNWQxIiwNCiAgICAg
ICAgIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIChc
dTA1ZGVcdTA1ZWFcdTA1ZDcpIg0KICAgICAgXSwNCiAgICAgICJzZXR1cCI6IFsNCiAgICAgICAg
InttaWN9IFx1MDVlMlx1MDVkYyBcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZWEgTGlQbywg
XHUwNWUxXHUwNWU3XHUwNWQ1XHUwNWU0IFx1MDVkNVx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1
MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIFx1MDVlMlx1MDVkYyBcdTA1ZDRcdTA1ZTRcdTA1ZDNc
dTA1ZDlcdTA1ZGQsIHtkb25nbGV9IFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZDBcdTA1ZDdcdTA1
ZDMuIg0KICAgICAgXSwNCiAgICAgICJwYXJhbXMiOiB7DQogICAgICAgICJsaW5rIjogImVzcG5v
dyIsDQogICAgICAgICJzcmMiOiAidG9uZSIsDQogICAgICAgICJyYXRlIjogMTYwMDAsDQogICAg
ICAgICJjb2RlYyI6ICJhZHBjbSIsDQogICAgICAgICJmcmFtZV9tcyI6IDIwLA0KICAgICAgICAi
Y3B1IjogMjQwDQogICAgICB9LA0KICAgICAgInN3ZWVwIjogew0KICAgICAgICAia2V5IjogInR4
cHdyIiwNCiAgICAgICAgInZhbHVlcyI6IFsNCiAgICAgICAgICA4LA0KICAgICAgICAgIDE0LA0K
ICAgICAgICAgIDIwDQogICAgICAgIF0NCiAgICAgIH0sDQogICAgICAic3RlcF9zIjogMjAsDQog
ICAgICAic2lnbmFsIjogIm5vbmUiLA0KICAgICAgIm1ldHJpY3MiOiBbDQogICAgICAgICJsb3Nz
X3BjdCIsDQogICAgICAgICJkcm9wb3V0cyIsDQogICAgICAgICJkcm9wb3V0X21heF9tcyINCiAg
ICAgIF0sDQogICAgICAibWFudWFsIjogWw0KICAgICAgICAiViIsDQogICAgICAgICJWX3NhZyIs
DQogICAgICAgICJub3RlcyINCiAgICAgIF0sDQogICAgICAicHJlcCI6IFsNCiAgICAgICAgew0K
ICAgICAgICAgICJ0ZXh0IjogIlx1MDVkYlx1MDVkMVx1MDVkNCBcdTA1ZDBcdTA1ZWEgXHUwNWQ5
XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZDVc
dTA1ZTBcdTA1ZWFcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkN1x1MDVkNVx1MDVkOFx1MDVkOSBc
dTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUwNWQ1XHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUw
NWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgXHUwNWRlLXttaWN9LiIsDQogICAgICAgICAgIndhaXQi
OiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVk
N1x1MDVkMVx1MDVlOCBcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZWEgTGlQbyAoXHUwNWU4
XHUwNWU5XHUwNWQ1XHUwNWRkIFx1MDVkMVx1MDVkNFx1MDVlMlx1MDVlOFx1MDVkNVx1MDVlYSBc
dTA1ZDNcdTA1ZDJcdTA1ZGQgXHUwNWQ1LW1BaCk6IFx1MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBc
dTA1ZGMtQkFUKywgXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVkYy1CQVRcdTIyMTIgXHUw
NWU5XHUwNWRjIHttaWN9LiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfSwN
CiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVkM1x1MDVkMCBcdTA1ZTlc
dTA1ZDRcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWQ0XHUwNWQ3XHUwNWVhXHUwNWQ1XHUwNWRhIFx1
MDVkZVx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZDBcdTA1ZWEge21pY30gXHUwNWRjLUJCLiIsDQog
ICAgICAgICAgIndhaXQiOiAibmV4dCIsDQogICAgICAgICAgImNhYmxlIjogImN1dCINCiAgICAg
ICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkZVx1MDVkNVx1MDVkY1x1
MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCOiBcdTA1ZDdcdTA1ZDVcdTA1ZDJcdTA1ZDQg
XHUwNWUyXHUwNWRjIFYgREMuIFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNcdTA1ZDVc
dTA1ZGQgXHUwNWUyXHUwNWRjIEJBVCssIFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZTlcdTA1ZDdc
dTA1ZDVcdTA1ZTggXHUwNWUyXHUwNWRjIEJBVFx1MjIxMiBcdTA1ZTlcdTA1ZGMge21pY30uIiwN
CiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAg
ICAgInRleHQiOiAiXHUwNWQ0XHUwNWUwXHUwNWQ3IFx1MDVkMFx1MDVlYSB7bWljfSAxIFx1MDVk
ZVx1MDVkOFx1MDVlOCBcdTA1ZGUte2RvbmdsZX0sIFx1MDVlOVx1MDVlMFx1MDVkOVx1MDVkNFx1
MDVkZCBcdTA1ZTJcdTA1ZGMgXHUwNWQ0XHUwNWU5XHUwNWQ1XHUwNWRjXHUwNWQ3XHUwNWRmLCBc
dTA1ZDFcdTA1ZGNcdTA1ZDkgXHUwNWQ3XHUwNWU0XHUwNWU2XHUwNWQ5XHUwNWRkIFx1MDVkMVx1
MDVkOVx1MDVlMFx1MDVkOVx1MDVkNFx1MDVkZC4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQi
DQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZTRcdTA1ZThc
dTA1ZDVcdTA1ZDEgXHUwNWQ0XHUwNWUxXHUwNWU3XHUwNWQ1XHUwNWU0IFx1MDVkMVx1MDVlMlx1
MDVlOFx1MDVkNVx1MDVlNSAxOiBcdTA1ZDRcdTA1ZTdcdTA1ZTZcdTA1ZDQgXHUwNWUyXHUwNWRj
IEJBVCssIFx1MDVlYVx1MDVlNFx1MDVlMVx1MDVlMFx1MDVkOVx1MDVlYSBcdTA1ZDRcdTA1ZDBc
dTA1ZDNcdTA1ZGVcdTA1ZDQgXHUwNWUyXHUwNWRjIEJBVFx1MjIxMi4iLA0KICAgICAgICAgICJ3
YWl0IjogIm5leHQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJc
dTA1ZTJcdTA1ZThcdTA1ZDVcdTA1ZTUgMTogREMgY291cGxpbmcsIDEgVi9kaXYuIFx1MDVlNlx1
MDVkOVx1MDVlOCBcdTA1ZDRcdTA1ZDZcdTA1ZGVcdTA1ZGY6IDIgbXMvZGl2LiBcdTA1ZDhcdTA1
ZThcdTA1ZDlcdTA1ZDJcdTA1ZTg6IEZhbGxpbmcuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0
Ig0KICAgICAgICB9DQogICAgICBdLA0KICAgICAgImVhY2giOiBbDQogICAgICAgIHsNCiAgICAg
ICAgICAidGV4dCI6ICJcdTA1ZTdcdTA1ZThcdTA1ZDAgXHUwNWQwXHUwNWVhIFx1MDVkZVx1MDVk
NVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIFx1MDVkNVx1MDVkNlx1MDVk
Ylx1MDVkNVx1MDVlOCBcdTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDUgKFx1MDVkZVx1MDVlYVx1MDVk
NyBcdTA1ZGVcdTA1ZTBcdTA1ZDVcdTA1ZDdcdTA1ZDQsIFYpLiIsDQogICAgICAgICAgIndhaXQi
OiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVk
Ylx1MDVkNVx1MDVkNVx1MDVkZiBcdTA1ZDBcdTA1ZWEgXHUwNWU4XHUwNWRlXHUwNWVhIFx1MDVk
NFx1MDVkOFx1MDVlOFx1MDVkOVx1MDVkMlx1MDVlOCBcdTA1ZGMtMC4wNSBWIFx1MDVkZVx1MDVl
YVx1MDVkN1x1MDVlYSBcdTA1ZGNcdTA1ZGVcdTA1ZWFcdTA1ZDcgXHUwNWQ0XHUwNWQ2XHUwNWQ0
IFx1MDVkNVx1MDVkY1x1MDVkN1x1MDVlNSBTaW5nbGUuIiwNCiAgICAgICAgICAid2FpdCI6ICJu
ZXh0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWQwXHUw
NWQ3XHUwNWU4XHUwNWQ5IFx1MDVkNFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkOFx1MDVkNCBcdTA1
ZTdcdTA1ZThcdTA1ZDAgXHUwNWQxXHUwNWUxXHUwNWU3XHUwNWQ1XHUwNWU0IFx1MDVkMFx1MDVl
YSBcdTA1ZDRcdTA1ZTBcdTA1ZTdcdTA1ZDVcdTA1ZDNcdTA1ZDQgXHUwNWQ0XHUwNWUwXHUwNWRl
XHUwNWQ1XHUwNWRiXHUwNWQ0IFx1MDVkMVx1MDVkOVx1MDVkNVx1MDVlYVx1MDVlOCBcdTA1ZDVc
dTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDMgXHUwNWQxLVZfc2FnLiBcdTA1ZDBcdTA1ZGQgXHUwNWRj
XHUwNWQwIFx1MDVlMFx1MDVlYVx1MDVlNFx1MDVlMSwgXHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQz
IFx1MDVkMFx1MDVlYSBcdTA1ZGVcdTA1ZWFcdTA1ZDcgXHUwNWQ0XHUwNWRlXHUwNWUwXHUwNWQ1
XHUwNWQ3XHUwNWQ0IFx1MDVkNVx1MDVkMVx1MDVkNFx1MDVlMlx1MDVlOFx1MDVkNVx1MDVlYSBc
Ilx1MDVkY1x1MDVkMCBcdTA1ZTBcdTA1ZWFcdTA1ZTRcdTA1ZTFcIi4iLA0KICAgICAgICAgICJ3
YWl0IjogIm5leHQiDQogICAgICAgIH0NCiAgICAgIF0sDQogICAgICAiZmluaXNoIjogWw0KICAg
ICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWUwXHUwNWVhXHUwNWU3IFx1MDVkMFx1MDVl
YSBcdTA1ZDRcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZDQgXHUwNWRlLXttaWN9IFx1MDVk
NVx1MDVkNFx1MDVkN1x1MDVkNlx1MDVlOCBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0
XHUwNWU3IFx1MDVkM1x1MDVlOFx1MDVkYSBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlc
dTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZGNcdTA1ZTRcdTA1ZTBcdTA1ZDkgXHUwNWQ0XHUwNWQx
XHUwNWQzXHUwNWQ5XHUwNWU3XHUwNWQ0IFx1MDVkNFx1MDVkMVx1MDVkMFx1MDVkNC4iLA0KICAg
ICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0NCiAgICAgIF0NCiAgICB9LA0KICAgIHsN
CiAgICAgICJpZCI6ICJiMDMtY2hhcmdlLWN1cnJlbnQiLA0KICAgICAgInN0YWdlIjogNiwNCiAg
ICAgICJ0aXRsZSI6ICJcdTA1ZDZcdTA1ZThcdTA1ZGQgXHUwNWQ4XHUwNWUyXHUwNWQ5XHUwNWUw
XHUwNWQ0IFx1MDVkM1x1MDVlOFx1MDVkYSBVU0IiLA0KICAgICAgIndoeSI6ICJcdTA1ZGJcdTA1
ZGVcdTA1ZDQgXHUwNWRlXHUwNWQ0XHUwNWU4IHttaWN9IFx1MDVkOFx1MDVkNVx1MDVlMlx1MDVk
ZiBcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZDQsIFx1MDVkNVx1MDVkMFx1MDVkZCBcdTA1
ZDRcdTA1ZDhcdTA1ZTJcdTA1ZDlcdTA1ZTBcdTA1ZDQgXHUwNWRlXHUwNWRiXHUwNWUwXHUwNWQ5
XHUwNWUxXHUwNWQ0IFx1MDVlOFx1MDVlMlx1MDVlOSBcdTA1ZGNcdTA1ZDBcdTA1ZDVcdTA1ZDNc
dTA1ZDlcdTA1ZDUgKFx1MDVkZVx1MDVlOVx1MDVkNVx1MDVkNVx1MDVkOVx1MDVkZCBcdTA1ZDBc
dTA1ZWEgXHUwNWU4XHUwNWU2XHUwNWU0XHUwNWVhIFx1MDVkNFx1MDVlOFx1MDVlMlx1MDVlOSBc
dTA1ZGMtbTAxKS4iLA0KICAgICAgIm1vZGUiOiAidXNiIiwNCiAgICAgICJyZWNvcmQiOiB0cnVl
LA0KICAgICAgInNldHRsZV9zIjogMTUsDQogICAgICAiZ2VhciI6IFsNCiAgICAgICAgIlx1MDVl
MVx1MDVkNVx1MDVkY1x1MDVkY1x1MDVlYSBMaVBvIFx1MDVkN1x1MDVkY1x1MDVlN1x1MDVkOVx1
MDVlYSAoMy42IFx1MDVlMlx1MDVkMyAzLjggVikiLA0KICAgICAgICAiXHUwNWRlXHUwNWQ1XHUw
NWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgKFx1MDVkNlx1MDVlOFx1MDVkZCki
LA0KICAgICAgICAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUw
NWU4IEIgKFx1MDVkZVx1MDVlYVx1MDVkNykiLA0KICAgICAgICAiXHUwNWRiXHUwNWQxXHUwNWRj
IFVTQiBcdTA1ZThcdTA1ZDJcdTA1ZDlcdTA1ZGMiDQogICAgICBdLA0KICAgICAgInNldHVwIjog
Ww0KICAgICAgICAiTGlQbyBcdTA1ZDdcdTA1ZGNcdTA1ZTdcdTA1ZDlcdTA1ZWEgXHUwNWQzXHUw
NWU4XHUwNWRhIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVl
OCBBIFx1MDVlMlx1MDVkYyBCQVQsIHttaWN9IFx1MDVkMVx1MDVkYlx1MDVkMVx1MDVkYyBVU0Ig
XHUwNWU4XHUwNWQyXHUwNWQ5XHUwNWRjIChcdTA1ZGNcdTA1ZDAgXHUwNWQ0XHUwNWQ3XHUwNWVh
XHUwNWQ1XHUwNWRhKS4iDQogICAgICBdLA0KICAgICAgInBhcmFtcyI6IHsNCiAgICAgICAgImxp
bmsiOiAidXNiIiwNCiAgICAgICAgInNyYyI6ICJtaWMiLA0KICAgICAgICAicmF0ZSI6IDE2MDAw
LA0KICAgICAgICAiY29kZWMiOiAicGNtMTYiLA0KICAgICAgICAiZ2FpbiI6IDEyLA0KICAgICAg
ICAicmFkaW8iOiAwDQogICAgICB9LA0KICAgICAgInN3ZWVwIjogbnVsbCwNCiAgICAgICJzdGVw
X3MiOiAyMCwNCiAgICAgICJzaWduYWwiOiAic2lsZW5jZSIsDQogICAgICAibWV0cmljcyI6IFsN
CiAgICAgICAgImZsb29yX2RiZnMiLA0KICAgICAgICAibGV2ZWxfZGJmcyIsDQogICAgICAgICJ0
ZW1wX2MiDQogICAgICBdLA0KICAgICAgIm1hbnVhbCI6IFsNCiAgICAgICAgIm1BX2F2ZyIsDQog
ICAgICAgICJWIiwNCiAgICAgICAgIm5vdGVzIg0KICAgICAgXSwNCiAgICAgICJwcmVwIjogWw0K
ICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWUwXHUwNWVhXHUwNWU3IFx1MDVkMFx1
MDVlYSBcdTA1ZDRcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWQ0XHUwNWQ3XHUwNWVhXHUwNWQ1XHUw
NWRhIFx1MDVkZS17bWljfS4gXHUwNWQ0XHUwNWQxXHUwNWQzXHUwNWQ5XHUwNWU3XHUwNWQ0IFx1
MDVkNFx1MDVkNlx1MDVkNSBcdTA1ZTZcdTA1ZThcdTA1ZDlcdTA1ZGJcdTA1ZDQgNSBWIFx1MDVk
ZVx1MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZThcdTA1ZDJcdTA1ZDlcdTA1ZGMuIiwNCiAgICAgICAg
ICAid2FpdCI6ICJtaWNfdXNiX29mZiIsDQogICAgICAgICAgImNhYmxlIjogImN1dCINCiAgICAg
ICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkYlx1MDVkMVx1MDVkNCBc
dTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1
MDVlNFx1MDVlNyBcdTA1ZDVcdTA1ZTBcdTA1ZWFcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkN1x1
MDVkNVx1MDVkOFx1MDVkOSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUwNWRlLXttaWN9LiIs
DQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAg
ICAgICJ0ZXh0IjogIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1
MDVlOCBBOiBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVk
Y1x1MDVlOVx1MDVlN1x1MDVlMiBtQSwgXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVkYy1D
T00sIFx1MDVkN1x1MDVkNVx1MDVkMlx1MDVkNCBcdTA1ZTJcdTA1ZGMgbUEgREMuIiwNCiAgICAg
ICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRl
eHQiOiAiXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZTFc
dTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZDQgXHUwNWQwXHUwNWRjIFx1MDVlOVx1MDVlN1x1MDVlMiBt
QSBcdTA1ZTlcdTA1ZGMgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4
XHUwNWU4IEEuIENPTSBcdTA1ZTlcdTA1ZGMgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5
XHUwNWRlXHUwNWQ4XHUwNWU4IEEgXHUwNWQwXHUwNWRjIEJBVCsgXHUwNWU5XHUwNWRjIHttaWN9
LiBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWU5XHUwNWRjIFx1MDVkNFx1MDVlMVx1MDVk
NVx1MDVkY1x1MDVkY1x1MDVkNCBcdTA1ZDBcdTA1ZGMgQkFUXHUyMjEyLiIsDQogICAgICAgICAg
IndhaXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0Ijog
Ilx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCOiBcdTA1
ZDdcdTA1ZDVcdTA1ZDJcdTA1ZDQgXHUwNWUyXHUwNWRjIFYgREMuIFx1MDVkN1x1MDVkNVx1MDVk
OCBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWUyXHUwNWRjIEJBVCssIFx1MDVkN1x1MDVk
NVx1MDVkOCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWUyXHUwNWRjIEJBVFx1MjIxMiBc
dTA1ZTlcdTA1ZGMge21pY30uIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9
LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVk
MFx1MDVlYSB7bWljfSBcdTA1ZDFcdTA1ZGJcdTA1ZDFcdTA1ZGMgVVNCIFx1MDVlOFx1MDVkMlx1
MDVkOVx1MDVkYyBcdTA1ZGMtQkIuIiwNCiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29uIg0K
ICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWUwXHUw
NWQ3IFx1MDVkMFx1MDVlYSB7bWljfSBcdTA1ZTJcdTA1ZGMgXHUwNWUxXHUwNWU0XHUwNWQ1XHUw
NWQyIFx1MDVkMFx1MDVkNSBcdTA1ZGVcdTA1ZDJcdTA1ZDFcdTA1ZWEgXHUwNWRlXHUwNWU3XHUw
NWQ1XHUwNWU0XHUwNWRjXHUwNWVhLCBcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWQ0XHUwNWRlXHUw
NWQ5XHUwNWU3XHUwNWU4XHUwNWQ1XHUwNWU0XHUwNWQ1XHUwNWRmIFx1MDVkYlx1MDVkY1x1MDVl
NFx1MDVkOSBcdTA1ZGVcdTA1ZTJcdTA1ZGNcdTA1ZDQuIiwNCiAgICAgICAgICAid2FpdCI6ICJu
ZXh0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWRiXHUw
NWQxXHUwNWQ0IFx1MDVkZVx1MDVkNlx1MDVkMlx1MDVkZiBcdTA1ZDVcdTA1ZGVcdTA1ZDBcdTA1
ZDVcdTA1ZDVcdTA1ZThcdTA1ZTgsIFx1MDVkNFx1MDVlOVx1MDVlYVx1MDVlNyBcdTA1ZDRcdTA1
ZWFcdTA1ZThcdTA1ZDBcdTA1ZDVcdTA1ZWEgXHUwNWQxLUJCLCBcdTA1ZDVcdTA1ZDBcdTA1ZGMg
XHUwNWVhXHUwNWQzXHUwNWQxXHUwNWU4IFx1MDVkMVx1MDVkNlx1MDVkZVx1MDVkZiBcdTA1ZDRc
dTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDhcdTA1ZDQuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0
Ig0KICAgICAgICB9DQogICAgICBdLA0KICAgICAgImVhY2giOiBbDQogICAgICAgIHsNCiAgICAg
ICAgICAidGV4dCI6ICJcdTA1ZDFcdTA1ZDZcdTA1ZGVcdTA1ZGYgXHUwNWQ0XHUwNWQ0XHUwNWU3
XHUwNWRjXHUwNWQ4XHUwNWQ0IFx1MDVlN1x1MDVlOFx1MDVkMCBcdTA1ZDBcdTA1ZWEgXHUwNWRl
XHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgKFx1MDVkOVx1MDVk
Ylx1MDVkNVx1MDVkYyBcdTA1ZGNcdTA1ZDRcdTA1ZDVcdTA1ZTRcdTA1ZDlcdTA1ZTIgXHUwNWUy
XHUwNWRkIFx1MDVkZVx1MDVkOVx1MDVlMFx1MDVkNVx1MDVlMSwgXHUwNWQ2XHUwNWQ0IFx1MDVl
YVx1MDVlN1x1MDVkOVx1MDVkZikgXHUwNWQ1XHUwNWQ2XHUwNWRiXHUwNWQ1XHUwNWU4IFx1MDVk
ZVx1MDVkZVx1MDVkNVx1MDVlNlx1MDVlMi4gXHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQzIFx1MDVk
MFx1MDVlYSBcdTA1ZDRcdTA1ZTJcdTA1ZThcdTA1ZGEgXHUwNWQxXHUwNWRjXHUwNWQ5IFx1MDVk
ZVx1MDVkOVx1MDVlMFx1MDVkNVx1MDVlMSBcdTA1ZDVcdTA1ZDBcdTA1ZWEgViBcdTA1ZGVcdTA1
ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQi4iLA0KICAgICAg
ICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0NCiAgICAgIF0sDQogICAgICAiZmluaXNoIjog
Ww0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWUwXHUwNWVhXHUwNWU3IFx1MDVk
MFx1MDVlYSBcdTA1ZDRcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWQ0XHUwNWU4XHUwNWQyXHUwNWQ5
XHUwNWRjIFx1MDVkNVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNc
dTA1ZDQgXHUwNWRlLXttaWN9LiIsDQogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vZmYiDQog
ICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZDdcdTA1
ZDZcdTA1ZTggXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZDNcdTA1
ZThcdTA1ZGEgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4
IEEgXHUwNWQwXHUwNWRjIEJBVCsvQkFUXHUyMjEyIFx1MDVkNVx1MDVkNFx1MDVkM1x1MDVkY1x1
MDVlNyBcdTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDUuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0
IiwNCiAgICAgICAgICAiY2FibGUiOiAiY3V0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAg
ICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVlOVx1MDVkNVx1MDVkMSBcdTA1
ZDBcdTA1ZWEgXHUwNWQ0XHUwNWRiXHUwNWQxXHUwNWRjIFx1MDVkNFx1MDVkN1x1MDVlYVx1MDVk
NVx1MDVkYSBcdTA1ZGMte21pY30uIiwNCiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29uIiwN
CiAgICAgICAgICAiY2FibGUiOiAiY3V0Ig0KICAgICAgICB9DQogICAgICBdDQogICAgfSwNCiAg
ICB7DQogICAgICAiaWQiOiAiYjA0LXNvYWstMzBtaW4iLA0KICAgICAgInN0YWdlIjogNiwNCiAg
ICAgICJ0aXRsZSI6ICJcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDFcdTA1ZDVcdTA1ZWEgXHUwNWQw
XHUwNWU4XHUwNWQ1XHUwNWRiXHUwNWQ0OiAzMCBcdTA1ZDNcdTA1ZTdcdTA1ZDVcdTA1ZWEgXHUw
NWU5XHUwNWQ5XHUwNWQzXHUwNWQ1XHUwNWU4IiwNCiAgICAgICJ3aHkiOiAiXHUwNWQzXHUwNWRj
XHUwNWQ5XHUwNWU0XHUwNWVhIFx1MDVkNlx1MDVkOVx1MDVkYlx1MDVlOFx1MDVkNVx1MDVkZiwg
XHUwNWQ0XHUwNWVhXHUwNWQ3XHUwNWRlXHUwNWRlXHUwNWQ1XHUwNWVhIFx1MDVkNVx1MDVlMFx1
MDVlNFx1MDVkOVx1MDVkY1x1MDVkNVx1MDVlYSBcdTA1ZTlcdTA1ZGVcdTA1ZDVcdTA1ZTRcdTA1
ZDlcdTA1ZTJcdTA1ZDVcdTA1ZWEgXHUwNWU4XHUwNWU3IFx1MDVkMFx1MDVkN1x1MDVlOFx1MDVk
OSBcdTA1ZDZcdTA1ZGVcdTA1ZGYuIGhlYXAgXHUwNWQ1XHUwNWQ4XHUwNWRlXHUwNWU0XHUwNWU4
XHUwNWQ4XHUwNWQ1XHUwNWU4XHUwNWQ0IFx1MDVkMVx1MDVlMVx1MDVkNVx1MDVlMyBcdTA1ZGVc
dTA1ZDVcdTA1ZGMgXHUwNWQ0XHUwNWQ0XHUwNWVhXHUwNWQ3XHUwNWRjXHUwNWQ0LiIsDQogICAg
ICAibW9kZSI6ICJwb3dlciIsDQogICAgICAicmVjb3JkIjogdHJ1ZSwNCiAgICAgICJzZXR0bGVf
cyI6IDE1LA0KICAgICAgImdlYXIiOiBbDQogICAgICAgICJcdTA1ZTFcdTA1ZTRcdTA1ZTciLA0K
ICAgICAgICAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4
IEEgKFx1MDVkNlx1MDVlOFx1MDVkZCkiLA0KICAgICAgICAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUw
NWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIgKFx1MDVkZVx1MDVlYVx1MDVkNykiDQogICAg
ICBdLA0KICAgICAgInNldHVwIjogWw0KICAgICAgICAiXHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVk
M1x1MDVlOFx1MDVkYSBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhc
dTA1ZTggQSwge2RvbmdsZX0gXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkMFx1MDVkN1x1MDVkMywg
MzAgXHUwNWQzXHUwNWU3XHUwNWQ1XHUwNWVhIFx1MDVkMVx1MDVkY1x1MDVkOSBcdTA1ZGNcdTA1
ZDJcdTA1ZTJcdTA1ZWEuIg0KICAgICAgXSwNCiAgICAgICJwYXJhbXMiOiB7DQogICAgICAgICJs
aW5rIjogImVzcG5vdyIsDQogICAgICAgICJzcmMiOiAidG9uZSIsDQogICAgICAgICJyYXRlIjog
MTYwMDAsDQogICAgICAgICJjb2RlYyI6ICJhZHBjbSIsDQogICAgICAgICJmcmFtZV9tcyI6IDIw
LA0KICAgICAgICAidHhwd3IiOiAxNCwNCiAgICAgICAgImNwdSI6IDI0MA0KICAgICAgfSwNCiAg
ICAgICJzd2VlcCI6IG51bGwsDQogICAgICAic3RlcF9zIjogMTgwMCwNCiAgICAgICJzaWduYWwi
OiAibm9uZSIsDQogICAgICAibWV0cmljcyI6IFsNCiAgICAgICAgImxvc3NfcGN0IiwNCiAgICAg
ICAgImRyb3BvdXRzIiwNCiAgICAgICAgImRyb3BvdXRfbWF4X21zIiwNCiAgICAgICAgImppdHRl
cl9tcyIsDQogICAgICAgICJrYnBzIiwNCiAgICAgICAgInRlbXBfYyIsDQogICAgICAgICJoZWFw
IiwNCiAgICAgICAgInJzc2lfbWluIg0KICAgICAgXSwNCiAgICAgICJtYW51YWwiOiBbDQogICAg
ICAgICJtQV9hdmciLA0KICAgICAgICAiViIsDQogICAgICAgICJub3RlcyINCiAgICAgIF0sDQog
ICAgICAicHJlcCI6IFsNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkYlx1MDVk
MVx1MDVkNCBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVk
NFx1MDVlMVx1MDVlNFx1MDVlNyAoT1VUUFVUIE9GRikuIiwNCiAgICAgICAgICAid2FpdCI6ICJu
ZXh0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWRiXHUw
NWQ1XHUwNWQ1XHUwNWRmIFx1MDVkMVx1MDVlMVx1MDVlNFx1MDVlNyAzLjkwIFYgXHUwNWQ1XHUw
NWQ0XHUwNWQyXHUwNWQxXHUwNWRjXHUwNWVhIFx1MDVkNlx1MDVlOFx1MDVkZCAwLjUwIEEuIiwN
CiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAg
ICAgInRleHQiOiAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUw
NWU4IEE6IFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWRj
XHUwNWU5XHUwNWU3XHUwNWUyIG1BLCBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWU5XHUwNWQ3XHUw
NWQ1XHUwNWU4IFx1MDVkY1x1MDVlOVx1MDVlN1x1MDVlMiBDT00uIFx1MDVkN1x1MDVkNVx1MDVk
Mlx1MDVkNCBcdTA1ZTJcdTA1ZGMgbUEgREMuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0K
ICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQ1XHUw
NWQ4IFx1MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZTlcdTA1ZGMgXHUwNWQ0XHUwNWUxXHUw
NWU0XHUwNWU3ICgrKSBcdTA1ZDBcdTA1ZGMgXHUwNWU5XHUwNWU3XHUwNWUyIG1BIFx1MDVlOVx1
MDVkYyBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQS4i
LA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAg
ICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWRlLUNPTSBcdTA1ZTlcdTA1ZGMg
XHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgXHUwNWQw
XHUwNWRjIFx1MDVlNFx1MDVkMyBCQVQrIFx1MDVkMVx1MDVkMlx1MDVkMSB7bWljfS4iLA0KICAg
ICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAi
dGV4dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVl
OVx1MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKFx1MjIxMikgXHUwNWQwXHUwNWRjIFx1
MDVlNFx1MDVkMyBCQVRcdTIyMTIgXHUwNWQxXHUwNWQyXHUwNWQxIHttaWN9LiIsDQogICAgICAg
ICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0
IjogIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCOiBc
dTA1ZDdcdTA1ZDVcdTA1ZDJcdTA1ZDQgXHUwNWUyXHUwNWRjIFYgREMuIFx1MDVkN1x1MDVkNVx1
MDVkOCBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWUyXHUwNWRjIEJBVCssIFx1MDVkN1x1
MDVkNVx1MDVkOCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWUyXHUwNWRjIEJBVFx1MjIx
MiBcdTA1ZTlcdTA1ZGMge21pY30uIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAg
ICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWQ1XHUwNWQzXHUwNWQwIFx1
MDVlOVx1MDVkNFx1MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZDRcdTA1ZDdcdTA1ZWFcdTA1ZDVcdTA1
ZGEgXHUwNWRlXHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVkMFx1MDVlYSB7bWljfSBcdTA1ZGMtQkIu
IiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0IiwNCiAgICAgICAgICAiY2FibGUiOiAiY3V0Ig0K
ICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWQzXHUw
NWRjXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUw
NWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChPVVRQVVQgT04pLiBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1
ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiBcdTA1ZTZcdTA1ZThcdTA1ZDlcdTA1ZGEgXHUw
NWRjXHUwNWQ0XHUwNWU4XHUwNWQwXHUwNWQ1XHUwNWVhIDMuODUgXHUwNWUyXHUwNWQzIDMuOTUg
Vi4iLA0KICAgICAgICAgICJ3YWl0IjogIm1pY191c2Jfb24iLA0KICAgICAgICAgICJjYWJsZSI6
ICJjdXQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRc
dTA1ZDNcdTA1ZGNcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1
MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBPTikuIFx1MDVkZVx1MDVkNVx1
MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIFx1MDVlNlx1MDVlOFx1MDVkOVx1
MDVkYSBcdTA1ZGNcdTA1ZDRcdTA1ZThcdTA1ZDBcdTA1ZDVcdTA1ZWEgMy44NSBcdTA1ZTJcdTA1
ZDMgMy45NSBWLiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCIsDQogICAgICAgICAgImNhYmxl
IjogInJlZ3VsYXIiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJc
dTA1ZDRcdTA1ZTBcdTA1ZDcgXHUwNWQwXHUwNWVhIHttaWN9IDEgXHUwNWRlXHUwNWQ4XHUwNWU4
IFx1MDVkZS17ZG9uZ2xlfSwgXHUwNWU5XHUwNWUwXHUwNWQ5XHUwNWQ0XHUwNWRkIFx1MDVlMlx1
MDVkYyBcdTA1ZDRcdTA1ZTlcdTA1ZDVcdTA1ZGNcdTA1ZDdcdTA1ZGYsIFx1MDVkMVx1MDVkY1x1
MDVkOSBcdTA1ZDdcdTA1ZTRcdTA1ZTZcdTA1ZDlcdTA1ZGQgXHUwNWQxXHUwNWQ5XHUwNWUwXHUw
NWQ5XHUwNWQ0XHUwNWRkLiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfQ0K
ICAgICAgXSwNCiAgICAgICJlYWNoIjogWw0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAi
XHUwNWQ0XHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQ4XHUwNWQ0IFx1MDVlMFx1MDVkZVx1MDVlOVx1
MDVkYlx1MDVlYSAzMCBcdTA1ZDNcdTA1ZTdcdTA1ZDVcdTA1ZWEuIFx1MDVkMFx1MDVkYyBcdTA1
ZWFcdTA1ZDlcdTA1ZDJcdTA1ZTIgXHUwNWQxXHUwNWRiXHUwNWRjXHUwNWQ1XHUwNWRkIFx1MDVk
NVx1MDVkMFx1MDVkYyBcdTA1ZWFcdTA1ZGJcdTA1ZDFcdTA1ZDQgXHUwNWQwXHUwNWVhIEJCIFx1
MDVkMFx1MDVkNSBcdTA1ZWFcdTA1ZGJcdTA1ZTBcdTA1ZDlcdTA1ZTEgXHUwNWQwXHUwNWQ1XHUw
NWVhXHUwNWQ1IFx1MDVkY1x1MDVlOVx1MDVkOVx1MDVlMFx1MDVkNC4iLA0KICAgICAgICAgICJ3
YWl0IjogIm5leHQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJc
dTA1ZDFcdTA1ZDNcdTA1ZTdcdTA1ZDQgXHUwNWQ0XHUwNWQwXHUwNWQ3XHUwNWU4XHUwNWQ1XHUw
NWUwXHUwNWQ0IFx1MDVlN1x1MDVlOFx1MDVkMCBcdTA1ZDBcdTA1ZWEgXHUwNWRlXHUwNWQ1XHUw
NWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgXHUwNWQ1LUIgXHUwNWQ1XHUwNWQ0
XHUwNWU3XHUwNWRjXHUwNWQzIFx1MDVkMVx1MDVlMVx1MDVkNVx1MDVlMyBtQSBcdTA1ZDUtVi4i
LA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0NCiAgICAgIF0sDQogICAgICAi
ZmluaXNoIjogW10NCiAgICB9LA0KICAgIHsNCiAgICAgICJpZCI6ICJiMDUtdW5pdC10by11bml0
IiwNCiAgICAgICJzdGFnZSI6IDYsDQogICAgICAidGl0bGUiOiAiXHUwNWQ5XHUwNWQ3XHUwNWQ5
XHUwNWQzXHUwNWQ0IFx1MDVkZVx1MDVkNVx1MDVkYyBcdTA1ZDlcdTA1ZDdcdTA1ZDlcdTA1ZDNc
dTA1ZDQgKFx1MDVkYlx1MDVkYyBcdTA1ZGNcdTA1ZDVcdTA1ZDcgU2Vuc2UpIiwNCiAgICAgICJ3
aHkiOiAiXHUwNWQ0XHUwNWQwXHUwNWRkIFx1MDVkNFx1MDVlYVx1MDVkNVx1MDVlNlx1MDVkMFx1
MDVkNVx1MDVlYSBcdTA1ZTlcdTA1ZDlcdTA1ZDlcdTA1ZGJcdTA1ZDVcdTA1ZWEgXHUwNWRjXHUw
NWQzXHUwNWQyXHUwNWRkIFx1MDVkMFx1MDVkNSBcdTA1ZGNcdTA1ZGNcdTA1ZDVcdTA1ZDcgXHUw
NWQ0XHUwNWUxXHUwNWU0XHUwNWU2XHUwNWQ5XHUwNWU0XHUwNWQ5LiBcdTA1ZGVcdTA1ZThcdTA1
ZDlcdTA1ZTZcdTA1ZDlcdTA1ZGQgXHUwNWQxXHUwNWQzXHUwNWQ5XHUwNWQ1XHUwNWU3IFx1MDVk
MFx1MDVkNVx1MDVlYVx1MDVkNCBcdTA1ZDFcdTA1ZDNcdTA1ZDlcdTA1ZTdcdTA1ZDQgXHUwNWUy
XHUwNWRjIFx1MDVkYlx1MDVkYyBcdTA1ZGNcdTA1ZDVcdTA1ZDcgU2Vuc2UuIiwNCiAgICAgICJt
b2RlIjogInBvd2VyIiwNCiAgICAgICJyZWNvcmQiOiB0cnVlLA0KICAgICAgInNldHRsZV9zIjog
MTUsDQogICAgICAiZ2VhciI6IFsNCiAgICAgICAgIlx1MDVlMVx1MDVlNFx1MDVlNyIsDQogICAg
ICAgICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSAo
XHUwNWQ2XHUwNWU4XHUwNWRkKSIsDQogICAgICAgICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhc
dTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiAoXHUwNWRlXHUwNWVhXHUwNWQ3KSIsDQogICAgICAg
ICJcdTA1ZThcdTA1ZGVcdTA1ZTdcdTA1ZDVcdTA1ZGMgXHUwNWU5XHUwNWRjIEJCIg0KICAgICAg
XSwNCiAgICAgICJzZXR1cCI6IFsNCiAgICAgICAgIlx1MDVlOFx1MDVkOVx1MDVlNlx1MDVkNCBc
dTA1ZDBcdTA1ZDdcdTA1ZWEgXHUwNWRjXHUwNWRiXHUwNWRjIFx1MDVkY1x1MDVkNVx1MDVkNyBT
ZW5zZS4gXHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVkM1x1MDVlOFx1MDVkYSBcdTA1ZGVcdTA1ZDVc
dTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSwgMzAgXHUwNWUxXCJcdTA1ZGUg
XHUwNWRlXHUwNWQ0XHUwNWU4XHUwNWRlXHUwNWU3XHUwNWQ1XHUwNWRjIFx1MDVlOVx1MDVkYyBC
Qi4iDQogICAgICBdLA0KICAgICAgInBhcmFtcyI6IHsNCiAgICAgICAgImxpbmsiOiAiZXNwbm93
IiwNCiAgICAgICAgInNyYyI6ICJtaWMiLA0KICAgICAgICAicmF0ZSI6IDE2MDAwLA0KICAgICAg
ICAiY29kZWMiOiAicGNtMTYiLA0KICAgICAgICAiZnJhbWVfbXMiOiAyMCwNCiAgICAgICAgInR4
cHdyIjogMTQsDQogICAgICAgICJnYWluIjogMTIsDQogICAgICAgICJjaCI6IDYNCiAgICAgIH0s
DQogICAgICAic3dlZXAiOiBudWxsLA0KICAgICAgInN0ZXBfcyI6IDEwLA0KICAgICAgInNpZ25h
bCI6ICJzd2VlcCIsDQogICAgICAibWV0cmljcyI6IFsNCiAgICAgICAgImZyIiwNCiAgICAgICAg
ImxldmVsX2RiZnMiLA0KICAgICAgICAiZmxvb3JfZGJmcyIsDQogICAgICAgICJzbnJfZGIiLA0K
ICAgICAgICAiZGMiLA0KICAgICAgICAicnNzaV9hdmciLA0KICAgICAgICAidGVtcF9jIg0KICAg
ICAgXSwNCiAgICAgICJtYW51YWwiOiBbDQogICAgICAgICJtQV9hdmciLA0KICAgICAgICAiViIs
DQogICAgICAgICJub3RlcyINCiAgICAgIF0sDQogICAgICAicHJlcCI6IFsNCiAgICAgICAgew0K
ICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVlOFx1MDVkOVx1MDVlNlx1MDVkNCBcdTA1ZDRc
dTA1ZDZcdTA1ZDUgXHUwNWQ0XHUwNWQ5XHUwNWQwIFx1MDVkY1x1MDVkY1x1MDVkNVx1MDVkNyBc
dTA1ZDBcdTA1ZDdcdTA1ZDMuIFx1MDVkY1x1MDVkY1x1MDVkNVx1MDVkNyBcdTA1ZDRcdTA1ZDFc
dTA1ZDA6IFx1MDVkNFx1MDVkN1x1MDVkY1x1MDVlMyBcdTA1ZGNcdTA1ZDVcdTA1ZDcsIFx1MDVl
Nlx1MDVlOFx1MDVkNVx1MDVkMSBcdTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDUgXHUwNWQxXHUwNWRl
XHUwNWUxXHUwNWRhIFwiXHUwNWRjXHUwNWQ1XHUwNWQ3XHUwNWQ1XHUwNWVhIFx1MDVkNVx1MDVl
Nlx1MDVlOFx1MDVkOVx1MDVkMVx1MDVkNFwiIFx1MDVkNVx1MDVkNFx1MDVlOFx1MDVlNSBcdTA1
ZTlcdTA1ZDVcdTA1ZDEuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9LA0K
ICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWRiXHUwNWQxXHUwNWQ0IFx1MDVkMFx1
MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUw
NWU3IChPVVRQVVQgT0ZGKS4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0s
DQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGJcdTA1ZDVcdTA1ZDVcdTA1ZGYg
XHUwNWQxXHUwNWUxXHUwNWU0XHUwNWU3IDMuOTAgViBcdTA1ZDVcdTA1ZDRcdTA1ZDJcdTA1ZDFc
dTA1ZGNcdTA1ZWEgXHUwNWQ2XHUwNWU4XHUwNWRkIDAuNTAgQS4iLA0KICAgICAgICAgICJ3YWl0
IjogIm5leHQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1
ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQTogXHUwNWQ3XHUw
NWQ1XHUwNWQ4IFx1MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZGNcdTA1ZTlcdTA1ZTdcdTA1
ZTIgbUEsIFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWRj
XHUwNWU5XHUwNWU3XHUwNWUyIENPTS4gXHUwNWQ3XHUwNWQ1XHUwNWQyXHUwNWQ0IFx1MDVlMlx1
MDVkYyBtQSBEQy4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0sDQogICAg
ICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQwXHUwNWQz
XHUwNWQ1XHUwNWRkIFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKCspIFx1
MDVkMFx1MDVkYyBcdTA1ZTlcdTA1ZTdcdTA1ZTIgbUEgXHUwNWU5XHUwNWRjIFx1MDVkZVx1MDVk
NVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBLiIsDQogICAgICAgICAgIndh
aXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1
MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZGUtQ09NIFx1MDVlOVx1MDVkYyBcdTA1ZGVcdTA1ZDVcdTA1
ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZDBcdTA1ZGMgXHUwNWU0XHUw
NWQzIEJBVCsgXHUwNWQxXHUwNWQyXHUwNWQxIHttaWN9LiIsDQogICAgICAgICAgIndhaXQiOiAi
bmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1
MDVkNVx1MDVkOCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWU5XHUwNWRjIFx1MDVkNFx1
MDVlMVx1MDVlNFx1MDVlNyAoXHUyMjEyKSBcdTA1ZDBcdTA1ZGMgXHUwNWU0XHUwNWQzIEJBVFx1
MjIxMiBcdTA1ZDFcdTA1ZDJcdTA1ZDEge21pY30uIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0
Ig0KICAgICAgICB9LA0KICAgICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWRlXHUwNWQ1
XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEI6IFx1MDVkN1x1MDVkNVx1MDVk
Mlx1MDVkNCBcdTA1ZTJcdTA1ZGMgViBEQy4gXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkMFx1MDVk
M1x1MDVkNVx1MDVkZCBcdTA1ZTJcdTA1ZGMgQkFUKywgXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVl
OVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZTJcdTA1ZGMgQkFUXHUyMjEyIFx1MDVlOVx1MDVkYyB7
bWljfS4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0sDQogICAgICAgIHsN
CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWRi
XHUwNWQxXHUwNWRjIFx1MDVkNFx1MDVkN1x1MDVlYVx1MDVkNVx1MDVkYSBcdTA1ZGVcdTA1ZDdc
dTA1ZDFcdTA1ZTggXHUwNWQwXHUwNWVhIHttaWN9IFx1MDVkYy1CQi4iLA0KICAgICAgICAgICJ3
YWl0IjogIm5leHQiLA0KICAgICAgICAgICJjYWJsZSI6ICJjdXQiDQogICAgICAgIH0sDQogICAg
ICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZDNcdTA1ZGNcdTA1ZTcgXHUwNWQw
XHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRc
dTA1ZTcgKE9VVFBVVCBPTikuIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1
MDVkOFx1MDVlOCBCIFx1MDVlNlx1MDVlOFx1MDVkOVx1MDVkYSBcdTA1ZGNcdTA1ZDRcdTA1ZThc
dTA1ZDBcdTA1ZDVcdTA1ZWEgMy44NSBcdTA1ZTJcdTA1ZDMgMy45NSBWLiIsDQogICAgICAgICAg
IndhaXQiOiAibWljX3VzYl9vbiIsDQogICAgICAgICAgImNhYmxlIjogImN1dCINCiAgICAgICAg
fSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVkM1x1MDVkY1x1MDVl
NyBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVl
MVx1MDVlNFx1MDVlNyAoT1VUUFVUIE9OKS4gXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5
XHUwNWRlXHUwNWQ4XHUwNWU4IEIgXHUwNWU2XHUwNWU4XHUwNWQ5XHUwNWRhIFx1MDVkY1x1MDVk
NFx1MDVlOFx1MDVkMFx1MDVkNVx1MDVlYSAzLjg1IFx1MDVlMlx1MDVkMyAzLjk1IFYuIiwNCiAg
ICAgICAgICAid2FpdCI6ICJuZXh0IiwNCiAgICAgICAgICAiY2FibGUiOiAicmVndWxhciINCiAg
ICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVlMFx1MDVk
NyBcdTA1ZDBcdTA1ZWEge21pY30gMzAgXHUwNWUxXCJcdTA1ZGUgXHUwNWRlXHUwNWQ1XHUwNWRj
IFx1MDVkNFx1MDVlOFx1MDVkZVx1MDVlN1x1MDVkNVx1MDVkYyBcdTA1ZTlcdTA1ZGMgQkIsIFx1
MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZDRcdTA1ZGVcdTA1ZDlcdTA1ZTdcdTA1ZThcdTA1ZDVcdTA1
ZTRcdTA1ZDVcdTA1ZGYgXHUwNWU0XHUwNWQ1XHUwNWUwXHUwNWQ0IFx1MDVkY1x1MDVlOFx1MDVk
ZVx1MDVlN1x1MDVkNVx1MDVkYy4gXHUwNWUyXHUwNWQ1XHUwNWU2XHUwNWRlXHUwNWVhIEJCIFx1
MDVlMlx1MDVkYyA1MCUsIFx1MDVkNVx1MDVkMFx1MDVkYyBcdTA1ZWFcdTA1ZTlcdTA1ZTBcdTA1
ZDQgXHUwNWQwXHUwNWQ1XHUwNWVhXHUwNWQ0IFx1MDVlMlx1MDVkMyBcdTA1ZTFcdTA1ZDVcdTA1
ZTMgXHUwNWQ0XHUwNWQxXHUwNWQzXHUwNWQ5XHUwNWU3XHUwNWQ0LiIsDQogICAgICAgICAgIndh
aXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1
MDVkNFx1MDVlMFx1MDVkNyBcdTA1ZDBcdTA1ZWEge21pY30gMSBcdTA1ZGVcdTA1ZDhcdTA1ZTgg
XHUwNWRlLXtkb25nbGV9LCBcdTA1ZTlcdTA1ZTBcdTA1ZDlcdTA1ZDRcdTA1ZGQgXHUwNWUyXHUw
NWRjIFx1MDVkNFx1MDVlOVx1MDVkNVx1MDVkY1x1MDVkN1x1MDVkZiwgXHUwNWQxXHUwNWRjXHUw
NWQ5IFx1MDVkN1x1MDVlNFx1MDVlNlx1MDVkOVx1MDVkZCBcdTA1ZDFcdTA1ZDlcdTA1ZTBcdTA1
ZDlcdTA1ZDRcdTA1ZGQuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAgICAgICB9DQog
ICAgICBdLA0KICAgICAgImVhY2giOiBbDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJc
dTA1ZDFcdTA1ZDZcdTA1ZGVcdTA1ZGYgXHUwNWQ0XHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQ4XHUw
NWQ0IFx1MDVkNFx1MDVlMVx1MDVlYVx1MDVkYlx1MDVkYyBcdTA1ZTJcdTA1ZGMgXHUwNWRlXHUw
NWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgXHUwNWQ1XHUwNWQ2XHUw
NWRiXHUwNWQ1XHUwNWU4IFx1MDVlMlx1MDVlOFx1MDVkYSBcdTA1ZGVcdTA1ZGVcdTA1ZDVcdTA1
ZTZcdTA1ZTIuIFx1MDVkMVx1MDVlMVx1MDVkNVx1MDVlMyBcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1
ZDMgXHUwNWQwXHUwNWQ1XHUwNWVhXHUwNWQ1IChtQSkgXHUwNWQ1XHUwNWQwXHUwNWVhIFx1MDVk
NFx1MDVkZVx1MDVlYVx1MDVkNyBcdTA1ZGVcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlc
dTA1ZGVcdTA1ZDhcdTA1ZTggQiAoVikuIiwNCiAgICAgICAgICAid2FpdCI6ICJuZXh0Ig0KICAg
ICAgICB9DQogICAgICBdLA0KICAgICAgImZpbmlzaCI6IFtdDQogICAgfSwNCiAgICB7DQogICAg
ICAiaWQiOiAiYjA2LWxvdy1wb3dlci1wcm9maWxlIiwNCiAgICAgICJzdGFnZSI6IDYsDQogICAg
ICAidGl0bGUiOiAiXHUwNWU0XHUwNWU4XHUwNWQ1XHUwNWU0XHUwNWQ5XHUwNWRjIFx1MDVkN1x1
MDVlMVx1MDVkYlx1MDVkNVx1MDVlMFx1MDVkOSBcdTA1ZGVcdTA1ZGNcdTA1ZDAgXHUwNWQxLTEw
IFx1MDVkZVx1MDVkOFx1MDVlOCIsDQogICAgICAid2h5IjogIlx1MDVkYlx1MDVkYyBcdTA1ZDRc
dTA1ZDRcdTA1ZDJcdTA1ZDNcdTA1ZThcdTA1ZDVcdTA1ZWEgXHUwNWQ0XHUwNWQ3XHUwNWUxXHUw
NWRiXHUwNWQ1XHUwNWUwXHUwNWQ5XHUwNWQ1XHUwNWVhIFx1MDVkOVx1MDVkN1x1MDVkMyAoODAg
TUh6LCBBRFBDTSwgXHUwNWRlXHUwNWUxXHUwNWQyXHUwNWU4XHUwNWVhIDYwLCA4IGRCbSk6IFx1
MDVkNlx1MDVlOFx1MDVkZCBcdTA1ZGVcdTA1ZDVcdTA1ZGMgXHUwNWQwXHUwNWQ1XHUwNWQxXHUw
NWQzXHUwNWRmIFx1MDVkNVx1MDVkMFx1MDVkOVx1MDVkYlx1MDVkNVx1MDVlYS4gXHUwNWRlXHUw
NWU5XHUwNWQ1XHUwNWQ1XHUwNWQ5XHUwNWRkIFx1MDVkYy1yMDkgXHUwNWQxXHUwNWU2XHUwNWUy
XHUwNWQzIDIwIGRCbS4iLA0KICAgICAgIm1vZGUiOiAicmFkaW8iLA0KICAgICAgInJlY29yZCI6
IHRydWUsDQogICAgICAic2V0dGxlX3MiOiAxNSwNCiAgICAgICJnZWFyIjogWw0KICAgICAgICAi
XHUwNWUxXHUwNWQ1XHUwNWRjXHUwNWRjXHUwNWVhIExpUG8gXHUwNWU3XHUwNWQ4XHUwNWUwXHUw
NWQ0IiwNCiAgICAgICAgIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVk
OFx1MDVlOCBBIChcdTA1ZDZcdTA1ZThcdTA1ZGQpIiwNCiAgICAgICAgIlx1MDVlMVx1MDVlOFx1
MDVkOCBcdTA1ZGVcdTA1ZDNcdTA1ZDlcdTA1ZDNcdTA1ZDQiDQogICAgICBdLA0KICAgICAgInNl
dHVwIjogWw0KICAgICAgICAie21pY30gXHUwNWUyXHUwNWRjIExpUG8gXHUwNWQzXHUwNWU4XHUw
NWRhIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBLCAx
MCBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWRlLXtkb25nbGV9LCBcdTA1ZDBcdTA1ZWFcdTA1ZDQg
XHUwNWRlXHUwNWQzXHUwNWQxXHUwNWU4IFx1MDVkZVx1MDVkZVx1MDVkOFx1MDVlOC4iDQogICAg
ICBdLA0KICAgICAgInBhcmFtcyI6IHsNCiAgICAgICAgImxpbmsiOiAiZXNwbm93IiwNCiAgICAg
ICAgInNyYyI6ICJtaWMiLA0KICAgICAgICAicmF0ZSI6IDE2MDAwLA0KICAgICAgICAiY29kZWMi
OiAiYWRwY20iLA0KICAgICAgICAiZnJhbWVfbXMiOiA2MCwNCiAgICAgICAgInR4cHdyIjogOCwN
CiAgICAgICAgImNwdSI6IDgwLA0KICAgICAgICAiZ2FpbiI6IDEyLA0KICAgICAgICAibGVkIjog
MA0KICAgICAgfSwNCiAgICAgICJzd2VlcCI6IG51bGwsDQogICAgICAic3RlcF9zIjogMjAsDQog
ICAgICAic2lnbmFsIjogInNwZWVjaCIsDQogICAgICAibWV0cmljcyI6IFsNCiAgICAgICAgImxv
c3NfcGN0IiwNCiAgICAgICAgImRyb3BvdXRzIiwNCiAgICAgICAgImppdHRlcl9tcyIsDQogICAg
ICAgICJyc3NpX2F2ZyIsDQogICAgICAgICJsZXZlbF9kYmZzIg0KICAgICAgXSwNCiAgICAgICJt
YW51YWwiOiBbDQogICAgICAgICJtQV9hdmciLA0KICAgICAgICAiZGlzdGFuY2VfbSIsDQogICAg
ICAgICJyYXRpbmciLA0KICAgICAgICAibm90ZXMiDQogICAgICBdLA0KICAgICAgInByZXAiOiBb
DQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6ICJcdTA1ZTBcdTA1ZWFcdTA1ZTcgXHUwNWQw
XHUwNWVhIFx1MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZDQtVVNCIFx1MDVkNVx1MDVkMFx1MDVlYSBc
dTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUwNWRlLXttaWN9LiIsDQogICAgICAgICAgIndhaXQi
OiAibWljX3VzYl9vZmYiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4dCI6
ICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQTogXHUw
NWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZGNcdTA1ZTlcdTA1
ZTdcdTA1ZTIgbUEsIFx1MDVlOVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZGMtQ09NLCBcdTA1ZDdc
dTA1ZDVcdTA1ZDJcdTA1ZDQgXHUwNWUyXHUwNWRjIG1BIERDLiIsDQogICAgICAgICAgIndhaXQi
OiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVk
MFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZTlcdTA1ZGMgXHUwNWQ0XHUwNWUxXHUwNWQ1XHUwNWRj
XHUwNWRjXHUwNWQ0IFx1MDVkMFx1MDVkYyBcdTA1ZTlcdTA1ZTdcdTA1ZTIgbUEgXHUwNWU5XHUw
NWRjIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBLiBD
T00gXHUwNWU5XHUwNWRjIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVk
OFx1MDVlOCBBIFx1MDVkMFx1MDVkYyBCQVQrIFx1MDVlOVx1MDVkYyB7bWljfS4iLA0KICAgICAg
ICAgICJ3YWl0IjogIm5leHQiDQogICAgICAgIH0sDQogICAgICAgIHsNCiAgICAgICAgICAidGV4
dCI6ICJcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWU5XHUwNWRjIFx1MDVkNFx1MDVlMVx1
MDVkNVx1MDVkY1x1MDVkY1x1MDVkNCBcdTA1ZDBcdTA1ZGMgQkFUXHUyMjEyIFx1MDVlOVx1MDVk
YyB7bWljfS4iLA0KICAgICAgICAgICJ3YWl0IjogIm1pY19saW5rIg0KICAgICAgICB9LA0KICAg
ICAgICB7DQogICAgICAgICAgInRleHQiOiAiXHUwNWQ1XHUwNWQzXHUwNWQwIFx1MDVlOVx1MDVk
NFx1MDVkMFx1MDVlMFx1MDVkOFx1MDVlMFx1MDVkNCBcdTA1ZDRcdTA1ZDdcdTA1ZDlcdTA1ZTZc
dTA1ZDVcdTA1ZTBcdTA1ZDlcdTA1ZWEgXHUwNWRlXHUwNWQ3XHUwNWQ1XHUwNWQxXHUwNWU4XHUw
NWVhIFx1MDVkYy17bWljfSAoXHUwNWRlXHUwNWQ3XHUwNWQxXHUwNWU4IFUuRkwgXHUwNWRjXHUw
NWQ3XHUwNWQ1XHUwNWU1IFx1MDVlMlx1MDVkMyBcdTA1ZDRcdTA1ZTFcdTA1ZDVcdTA1ZTMpLiIs
DQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAg
ICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVkM1x1MDVkMCBcdTA1ZTlcdTA1ZDJcdTA1ZGQgXHUwNWRj
LXtkb25nbGV9IFx1MDVkZVx1MDVkN1x1MDVkNVx1MDVkMVx1MDVlOFx1MDVlYSBcdTA1ZDBcdTA1
ZTBcdTA1ZDhcdTA1ZTBcdTA1ZDQgXHUwNWQ3XHUwNWQ5XHUwNWU2XHUwNWQ1XHUwNWUwXHUwNWQ5
XHUwNWVhLCBcdTA1ZTJcdTA1ZDVcdTA1ZGVcdTA1ZDNcdTA1ZWEgXHUwNWQwXHUwNWUwXHUwNWRi
XHUwNWQ5XHUwNWVhLiBcdTA1ZDRcdTA1ZDlcdTA1ZDAgXHUwNWUwXHUwNWU5XHUwNWQwXHUwNWU4
XHUwNWVhIFx1MDVkZVx1MDVkN1x1MDVkNVx1MDVkMVx1MDVlOFx1MDVlYSBcdTA1ZDFcdTA1ZGJc
dTA1ZGMgXHUwNWQ0XHUwNWQxXHUwNWQzXHUwNWQ5XHUwNWU3XHUwNWQ1XHUwNWVhLiIsDQogICAg
ICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0
ZXh0IjogIlx1MDVkNFx1MDVlMFx1MDVkNyBcdTA1ZDBcdTA1ZWEge21pY30gXHUwNWQ1XHUwNWQw
XHUwNWVhIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBB
IDEwIFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZGUte2RvbmdsZX0sIFx1MDVkMVx1MDVkMlx1MDVk
NVx1MDVkMVx1MDVkNCAxIFx1MDVkZVx1MDVkOFx1MDVlOCwgXHUwNWU3XHUwNWQ1IFx1MDVlOFx1
MDVkMFx1MDVkOVx1MDVkOVx1MDVkNC4iLA0KICAgICAgICAgICJ3YWl0IjogIm5leHQiDQogICAg
ICAgIH0NCiAgICAgIF0sDQogICAgICAiZWFjaCI6IFsNCiAgICAgICAgew0KICAgICAgICAgICJ0
ZXh0IjogIlx1MDVkY1x1MDVkN1x1MDVlNSBcIlx1MDVkNFx1MDVkMVx1MDVkMFwiIFx1MDVkNVx1
MDVkY1x1MDVkYSBcdTA1ZGMte21pY30gKFx1MDVkOVx1MDVlOSAxNSBcdTA1ZTlcdTA1ZTBcdTA1
ZDlcdTA1ZDVcdTA1ZWEpLiBcdTA1ZTJcdTA1ZGVcdTA1ZDVcdTA1ZDMgMSBcdTA1ZGVcdTA1ZDhc
dTA1ZTggXHUwNWRlXHUwNWRlXHUwNWUwXHUwNWQ1LCBcdTA1ZTRcdTA1ZTBcdTA1ZDlcdTA1ZGQg
XHUwNWQwXHUwNWRjXHUwNWQ5XHUwNWQ1LiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAg
ICAgICAgfSwNCiAgICAgICAgew0KICAgICAgICAgICJ0ZXh0IjogIlx1MDVkMVx1MDVkNlx1MDVk
ZVx1MDVkZiBcdTA1ZDRcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDhcdTA1ZDQgXHUwNWU3XHUwNWU4
XHUwNWQwIFx1MDVkMVx1MDVlN1x1MDVkNVx1MDVkYyBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWRl
XHUwNWUxXHUwNWU0XHUwNWU4XHUwNWQ5XHUwNWRkIDEgXHUwNWUyXHUwNWQzIDIwIFx1MDVkNVx1
MDVkNFx1MDVlMVx1MDVlYVx1MDVkYlx1MDVkYyBcdTA1ZTJcdTA1ZGMgXHUwNWRlXHUwNWQ1XHUw
NWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEuIFx1MDVkN1x1MDVkNlx1MDVkNVx1
MDVlOCwgXHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQzIG1BIFx1MDVkNS0xMCBcdTA1ZDFcdTA1ZGVc
dTA1ZThcdTA1ZDdcdTA1ZTcsIFx1MDVkNFx1MDVkMFx1MDVkNlx1MDVkZiBcdTA1ZDVcdTA1ZWFc
dTA1ZGYgXHUwNWU2XHUwNWQ5XHUwNWQ1XHUwNWRmLiIsDQogICAgICAgICAgIndhaXQiOiAibmV4
dCINCiAgICAgICAgfQ0KICAgICAgXSwNCiAgICAgICJmaW5pc2giOiBbDQogICAgICAgIHsNCiAg
ICAgICAgICAidGV4dCI6ICJcdTA1ZTBcdTA1ZWFcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkNFx1
MDVlMVx1MDVkNVx1MDVkY1x1MDVkY1x1MDVkNCBcdTA1ZGUte21pY30gXHUwNWQ1XHUwNWQ0XHUw
NWQ3XHUwNWQ2XHUwNWU4IFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUw
NWRjXHUwNWU0XHUwNWQzXHUwNWQ5XHUwNWRkIFx1MDVkY1x1MDVlNFx1MDVlMFx1MDVkOSBcdTA1
ZDRcdTA1ZDFcdTA1ZDNcdTA1ZDlcdTA1ZTdcdTA1ZDQgXHUwNWQ0XHUwNWQxXHUwNWQwXHUwNWQ0
LiIsDQogICAgICAgICAgIndhaXQiOiAibmV4dCINCiAgICAgICAgfQ0KICAgICAgXQ0KICAgIH0N
CiAgXQ0KfQ0K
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
  $installed = (& $Cli core list 2>$null | Out-String) -match ('esp32:esp32\s+' + [regex]::Escape($CoreVer))
  if (-not $installed) {
    Say "Installing the ESP32 board package $CoreVer (first time only, ~1 GB, can take 5-15 min)"
    Run-Arduino core update-index
    Run-Arduino core install "esp32:esp32@$CoreVer"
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
  $lab.CatalogJson = if ($env:XAL_CATALOG) { [IO.File]::ReadAllText($env:XAL_CATALOG, [Text.Encoding]::UTF8) } else { From-B64 $CatalogB64 }
  $lab.Version = $LabVersion; $lab.FwExpected = $FirmwareVersion; $lab.Demo = $demo
  $lab.ResultsDir = $Results
  $lab.Cli = $Cli; $lab.Fqbn = $Fqbn; $lab.BuildDir = $BuildDir; $lab.SketchDir = $SketchDir
  if ($env:XAL_SETTLE_MS) { $lab.SettleMs = [int]$env:XAL_SETTLE_MS; $lab.SettleForce = $true }
  if ($env:XAL_CONFIRM_MS) { $lab.ConfirmMs = [int]$env:XAL_CONFIRM_MS }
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
