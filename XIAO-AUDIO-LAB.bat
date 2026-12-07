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

$LabVersion      = '0.2.0'      # bump on every release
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

  // simulated bench: the mic's USB cable and the bench supply. Powered by the supply, or by USB 5 V when the
  // cable is a regular one (the cut cable carries data only). Visible on USB = USB in and powered.
  public volatile bool UsbOn = true, SupplyOn = true, Deaf = false;
  public bool MicPowered { get { return SupplyOn || (UsbOn && lab.Cable == "regular"); } }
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
  public volatile string Cable = "cut";      // mic USB cable: cut (5 V wire cut, data only) | regular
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
    try { if (File.Exists(SettingsFile)) { var d = XJson.Obj(File.ReadAllText(SettingsFile, Encoding.UTF8)); string c = XJson.S(d, "cable"); if (c == "cut" || c == "regular") Cable = c; } } catch { }
  }
  public Dictionary<string, object> Settings() { var d = new Dictionary<string, object>(); d["cable"] = Cable; return d; }
  public string SetSettings(Dictionary<string, object> b) {
    if (b.ContainsKey("cable")) {
      string c = XJson.S(b, "cable"); if (c != "cut" && c != "regular") return "cable \u05d7\u05d9\u05d9\u05d1 \u05dc\u05d4\u05d9\u05d5\u05ea cut \u05d0\u05d5 regular";
      Cable = c;
    }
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
  volatile bool nextReq, retryReq, skipReq;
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
  bool CardOn(Dictionary<string, object> c) { string cb = XJson.S(c, "cable"); return cb == "" || cb == Cable; }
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
    if (mode == "power" && Cable == "cut" && !MicOnUsb()) return "\u05d4\u05de\u05d9\u05e7\u05e8\u05d5\u05e4\u05d5\u05df \u05dc\u05d0 \u05e0\u05de\u05e6\u05d0 \u05d1-USB. \u05d1\u05db\u05d1\u05dc \u05d4\u05d7\u05ea\u05d5\u05da: \u05d4\u05d3\u05dc\u05e7 \u05d0\u05ea \u05d4\u05e1\u05e4\u05e7, \u05d7\u05d1\u05e8 \u05d0\u05ea \u05d4-USB \u05d5\u05e0\u05e1\u05d4 \u05e9\u05d5\u05d1";
    if (mode == "radio" && !MicLinked() && !MicOnUsb()) return "\u05d4\u05de\u05d9\u05e7\u05e8\u05d5\u05e4\u05d5\u05df \u05dc\u05d0 \u05de\u05d7\u05d5\u05d1\u05e8 \u05d3\u05e8\u05da \u05d4\u05d3\u05d5\u05e0\u05d2\u05dc. \u05d4\u05d3\u05dc\u05e7 \u05d0\u05d5\u05ea\u05d5 \u05d5\u05d7\u05db\u05d4 \u05e9\u05d9\u05ea\u05d7\u05d1\u05e8";
    return "";
  }

  public string StartRun(string testId, double stepOverride) {
    if (Running) return "\u05d1\u05d3\u05d9\u05e7\u05d4 \u05db\u05d1\u05e8 \u05e8\u05e6\u05d4";
    if (!IdRx.IsMatch(testId ?? "")) return "\u05de\u05d6\u05d4\u05d4 \u05d1\u05d3\u05d9\u05e7\u05d4 \u05dc\u05d0 \u05ea\u05e7\u05d9\u05df";
    var test = FindTest(testId); if (test == null) return "\u05d1\u05d3\u05d9\u05e7\u05d4 \u05dc\u05d0 \u05e7\u05d9\u05d9\u05de\u05ea: " + testId;
    string pf = Preflight(test); if (pf != "") return pf;
    stopReq = false; nextReq = false; retryReq = false; skipReq = false;
    DateTime now = DateTime.Now;
    string rel = now.ToString("yyyy-MM-dd", IC) + "/" + testId + "-" + now.ToString("HHmmss", IC);
    string dir = Path.Combine(ResultsDir, rel.Replace('/', Path.DirectorySeparatorChar));
    for (int i = 2; Directory.Exists(dir); i++) { rel = now.ToString("yyyy-MM-dd", IC) + "/" + testId + "-" + now.ToString("HHmmss", IC) + "-" + i; dir = Path.Combine(ResultsDir, rel.Replace('/', Path.DirectorySeparatorChar)); }
    Directory.CreateDirectory(dir);
    var run = new Dictionary<string, object>();
    run["id"] = rel; run["testId"] = testId; run["title"] = XJson.S(test, "title"); run["stage"] = test.ContainsKey("stage") ? test["stage"] : null;
    run["started"] = now.ToString("yyyy-MM-ddTHH:mm:ss", IC); run["ended"] = null; run["state"] = "running";
    run["mode"] = TestMode(test); run["cable"] = Cable;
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
    try {
      string mode = TestMode(test);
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
      bool unplug = Flag(test, "needs_usb_unplug");
      double settleS = XJson.D(test, "settle_s"); double settleMs = SettleForce || double.IsNaN(settleS) ? SettleMs : settleS * 1000;
      string signal = XJson.S(run, "signal"); double stepS = Convert.ToDouble(run["step_s"], IC);
      int total = mvals.Count * values.Count, rounds = roundsN; stepsN = total;
      int on = 0; foreach (var c in prep) if (CardOn(c)) on++;
      int eachOn = 0; foreach (var c in each) if (CardOn(c)) eachOn++;
      int finOn = 0; foreach (var c in finish) if (CardOn(c)) finOn++;
      bool plugs = mode == "power" && (Cable == "regular" || unplug);
      cardOf = on + rounds * (total * (eachOn + (manual.Count > 0 ? 1 : 0) + (plugs ? 2 : 0)) + (mkey != null ? mvals.Count : 0)) + finOn + (plugs ? 1 : 0);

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
            Card("next", txt, "next", null, mvals[mi]);
            RunMsg = "";
          }
          foreach (var c in each) CatalogCard(c, val);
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
          if (mode == "power" && (Cable == "regular" || unplug)) Card("auto", "\u05e0\u05ea\u05e7 \u05d0\u05ea \u05d4-USB \u05de{mic}", "mic_usb_off", null, val);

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
            Countdown(stepS * 1000, record ? "\u05de\u05e7\u05dc\u05d9\u05d8 - \u05e9\u05e7\u05d8 \u05d1\u05d7\u05d3\u05e8" : !(manual.Contains("mA_avg") || manual.Contains("uA_sleep")) ? "\u05de\u05d5\u05d3\u05d3" : "\u05e7\u05e8\u05d0 \u05e2\u05db\u05e9\u05d9\u05d5 \u05d0\u05ea \u05de\u05d5\u05dc\u05d8\u05d9\u05de\u05d8\u05e8 A", val, samples);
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
      if (mode == "power" && (Cable == "regular" || unplug) && !MicOnUsb()) Card("auto", "\u05d7\u05d1\u05e8 \u05d1\u05d7\u05d6\u05e8\u05d4 \u05d0\u05ea \u05d4-USB \u05dc{mic}", "mic_usb_on", null, null);
      if (mode == "power") {                // restore defaults (radio 1, stream 1, ...) + save
        RunPhase = "restore"; phaseEndsMs = NowMs + ConfirmMs;
        SetGuide("countdown", "\u05de\u05d7\u05d6\u05d9\u05e8 \u05d0\u05ea {mic} \u05dc\u05d4\u05d2\u05d3\u05e8\u05d5\u05ea \u05d4\u05e8\u05d2\u05d9\u05dc\u05d5\u05ea", "countdown", null, null, "");
        string e = SendConfig(Defaults(), true); if (e != "") Note("\u05e9\u05d7\u05d6\u05d5\u05e8 \u05d1\u05e8\u05d9\u05e8\u05ea \u05de\u05d7\u05d3\u05dc: " + e);
      }
      int ok = 0; lock (run) foreach (object o in steps) if (XJson.S(o as Dictionary<string, object>, "err") == "") ok++;
      lock (run) run["state"] = steps.Count > 0 && ok == 0 ? "failed" : "done";
    } catch (XStop) {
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
      d["mode"] = run.ContainsKey("mode") ? run["mode"] : null; d["cable"] = Cable;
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
b3JkZXItcmFkaXVzOnZhcigtLXIpO2Rpc3BsYXk6bm9uZTttYXgtd2lkdGg6NDIwcHg7ei1pbmRl
eDozMH0KI3RvYXN0LmJhZHtib3JkZXItY29sb3I6I2E4NDgzZjtjb2xvcjojZjBjNGJkfQovKiBi
b2FyZCBuYW1lIGNoaXBzIChvd25lciBkZWNpc2lvbiAwNy4xMikgKi8KLmJke2Rpc3BsYXk6aW5s
aW5lLWJsb2NrO2JvcmRlci1yYWRpdXM6NHB4O3BhZGRpbmc6MCA3cHg7Zm9udC13ZWlnaHQ6NjAw
O2ZvbnQtc2l6ZTouOTJlbTtsaW5lLWhlaWdodDoxLjU7d2hpdGUtc3BhY2U6bm93cmFwO3ZlcnRp
Y2FsLWFsaWduOmJhc2VsaW5lfQouYmQubWlje2NvbG9yOiNmZjhmOGY7YmFja2dyb3VuZDpyZ2Jh
KDI1NSwxMDcsMTA3LC4xMyk7Ym9yZGVyOjFweCBzb2xpZCByZ2JhKDI1NSwxMDcsMTA3LC40NSl9
Ci5iZC5kbmd7Y29sb3I6IzhkYmRmZjtiYWNrZ3JvdW5kOnJnYmEoMTA2LDE2OSwyNTUsLjEyKTti
b3JkZXI6MXB4IHNvbGlkIHJnYmEoMTA2LDE2OSwyNTUsLjQ1KX0KLyogZ3VpZGVkIGNhcmQgKi8K
I2RldHtkaXNwbGF5OmZsZXg7ZmxleC1kaXJlY3Rpb246Y29sdW1uO2FsaWduLWl0ZW1zOnN0cmV0
Y2h9Ci5nY2FyZHtib3JkZXI6MXB4IHNvbGlkIHZhcigtLWxuKTtiYWNrZ3JvdW5kOnZhcigtLXBh
KTtib3JkZXItcmFkaXVzOjEwcHg7cGFkZGluZzoxOHB4IDIycHg7bWF4LXdpZHRoOjc2MHB4O3dp
ZHRoOjEwMCU7bWFyZ2luOjAgYXV0b30KLmdoZWFke2Rpc3BsYXk6ZmxleDthbGlnbi1pdGVtczpm
bGV4LXN0YXJ0O2dhcDoxMnB4fQouZ2hlYWQgaDF7ZmxleDoxfQouZ3Byb2d7Y29sb3I6dmFyKC0t
bXUpO2ZvbnQtc2l6ZToxMnB4O21hcmdpbjoycHggMCAxMHB4fQouZ3Byb2cgLnNlcHttYXJnaW46
MCA2cHg7Y29sb3I6IzQ2NTM2YX0KLmdiYXJ7aGVpZ2h0OjRweDtiYWNrZ3JvdW5kOiMxYjI0MzM7
Ym9yZGVyLXJhZGl1czoycHg7b3ZlcmZsb3c6aGlkZGVuO21hcmdpbi1ib3R0b206MTZweH0KLmdi
YXI+aXtkaXNwbGF5OmJsb2NrO2hlaWdodDoxMDAlO2JhY2tncm91bmQ6IzRhNmZhODt0cmFuc2l0
aW9uOndpZHRoIC4zc30KLmd0ZXh0e2ZvbnQtc2l6ZToyMnB4O2xpbmUtaGVpZ2h0OjEuNTtjb2xv
cjp2YXIoLS1oaSk7bWFyZ2luOjZweCAwIDE4cHg7bWluLWhlaWdodDo2NnB4fQouZ3RleHQuc217
Zm9udC1zaXplOjE3cHh9Ci5nYmlne2ZvbnQtc2l6ZToxOHB4O3BhZGRpbmc6MTBweCAzNHB4O2Jv
cmRlci1yYWRpdXM6OHB4fQouZ2FjdHtkaXNwbGF5OmZsZXg7Z2FwOjEwcHg7YWxpZ24taXRlbXM6
Y2VudGVyO2ZsZXgtd3JhcDp3cmFwfQouZ3dhaXR7ZGlzcGxheTpmbGV4O2FsaWduLWl0ZW1zOmNl
bnRlcjtnYXA6MTJweDtjb2xvcjojYWFiN2M4O2ZvbnQtc2l6ZToxNXB4fQouc3Bpbnt3aWR0aDox
OHB4O2hlaWdodDoxOHB4O2JvcmRlcjoycHggc29saWQgIzJiM2E1Mjtib3JkZXItdG9wLWNvbG9y
OiM3ZmE2ZWE7Ym9yZGVyLXJhZGl1czo1MCU7YW5pbWF0aW9uOnNwIDFzIGxpbmVhciBpbmZpbml0
ZTtmbGV4Om5vbmV9CkBrZXlmcmFtZXMgc3B7dG97dHJhbnNmb3JtOnJvdGF0ZSgzNjBkZWcpfX0K
Lm9rbWFya3t3aWR0aDozMHB4O2hlaWdodDozMHB4O2JvcmRlci1yYWRpdXM6NTAlO2JhY2tncm91
bmQ6dmFyKC0tb2spO2NvbG9yOiNmZmY7ZGlzcGxheTppbmxpbmUtZmxleDthbGlnbi1pdGVtczpj
ZW50ZXI7anVzdGlmeS1jb250ZW50OmNlbnRlcjtmb250LXNpemU6MThweDthbmltYXRpb246cG9w
IC4zNXMgZWFzZS1vdXQ7ZmxleDpub25lfQpAa2V5ZnJhbWVzIHBvcHtmcm9te3RyYW5zZm9ybTpz
Y2FsZSguNCk7b3BhY2l0eTowfXRve3RyYW5zZm9ybTpzY2FsZSgxKTtvcGFjaXR5OjF9fQouY2R7
Zm9udC1zaXplOjU2cHg7Y29sb3I6dmFyKC0taGkpO2ZvbnQtdmFyaWFudC1udW1lcmljOnRhYnVs
YXItbnVtcztkaXJlY3Rpb246bHRyO3VuaWNvZGUtYmlkaTppc29sYXRlO2xpbmUtaGVpZ2h0OjF9
Ci5jZCBzbWFsbHtmb250LXNpemU6MTZweDtjb2xvcjp2YXIoLS1tdSk7bWFyZ2luLWlubGluZS1z
dGFydDo2cHh9Ci5nZXJye2JvcmRlcjoxcHggc29saWQgI2E4NDgzZjtiYWNrZ3JvdW5kOiMyYTE2
MTQ7Y29sb3I6I2YwYzRiZDtwYWRkaW5nOjEwcHggMTJweDtib3JkZXItcmFkaXVzOnZhcigtLXIp
O21hcmdpbi1ib3R0b206MTRweDtmb250LXNpemU6MTVweH0KLmdmb3Jte2Rpc3BsYXk6ZmxleDtn
YXA6MTRweDtmbGV4LXdyYXA6d3JhcDttYXJnaW4tYm90dG9tOjE2cHh9Ci5nZm9ybSBsYWJlbHtk
aXNwbGF5OmZsZXg7ZmxleC1kaXJlY3Rpb246Y29sdW1uO2dhcDo0cHg7Y29sb3I6dmFyKC0tbXUp
O2ZvbnQtc2l6ZToxM3B4fQouZ2Zvcm0gaW5wdXR7Zm9udC1zaXplOjIwcHg7d2lkdGg6MTUwcHg7
cGFkZGluZzo2cHggMTBweDtkaXJlY3Rpb246bHRyO3RleHQtYWxpZ246cmlnaHR9Ci5nZm9ybSAu
dW57Y29sb3I6dmFyKC0tbXUpO2ZvbnQtc2l6ZToxMnB4fQouZ3NlY3tkaXNwbGF5OmdyaWQ7Z3Jp
ZC10ZW1wbGF0ZS1jb2x1bW5zOjExMHB4IDFmcjtnYXA6NnB4IDEycHg7bWFyZ2luOjRweCAwIDE4
cHg7Zm9udC1zaXplOjEzcHh9Ci5nc2VjPmR0e2NvbG9yOnZhcigtLW11KX0uZ3NlYz5kZHttYXJn
aW46MH0KLmdlYXJ7ZGlzcGxheTpmbGV4O2dhcDo2cHg7ZmxleC13cmFwOndyYXB9Ci5nZWFyIHNw
YW57Ym9yZGVyOjFweCBzb2xpZCB2YXIoLS1sbik7Ym9yZGVyLXJhZGl1czo0cHg7cGFkZGluZzox
cHggOHB4O2JhY2tncm91bmQ6IzExMTgyM30KLnJlYXNvbntjb2xvcjojZTZjOThmO2ZvbnQtc2l6
ZToxM3B4fQouc3RvcGJ0bntib3JkZXItY29sb3I6IzVhM2EzYTtjb2xvcjojZTBhYWEzO2ZvbnQt
c2l6ZToxMnB4O3BhZGRpbmc6M3B4IDEwcHh9Ci5zdG9wYnRuOmhvdmVye2JvcmRlci1jb2xvcjoj
YTg0ODNmO2JhY2tncm91bmQ6IzJhMTYxNH0KZGV0YWlscy5yZXN7bWF4LXdpZHRoOjc2MHB4O3dp
ZHRoOjEwMCU7bWFyZ2luOjE0cHggYXV0byAwfQpkZXRhaWxzLnJlcz5zdW1tYXJ5e2N1cnNvcjpw
b2ludGVyO2NvbG9yOnZhcigtLW11KTtwYWRkaW5nOjZweCAwfQouYmVsb3d7bWF4LXdpZHRoOjc2
MHB4O3dpZHRoOjEwMCU7bWFyZ2luOjEwcHggYXV0byAwfQoud2Fybntjb2xvcjojZTZjOThmfQov
KiBpbi1wYWdlIGRpYWxvZyAqLwojZGxne3Bvc2l0aW9uOmZpeGVkO2luc2V0OjA7YmFja2dyb3Vu
ZDpyZ2JhKDUsOCwxMiwuNik7ZGlzcGxheTpub25lO2FsaWduLWl0ZW1zOmNlbnRlcjtqdXN0aWZ5
LWNvbnRlbnQ6Y2VudGVyO3otaW5kZXg6MjB9CiNkbGcub257ZGlzcGxheTpmbGV4fQojZGxnIC5p
bntiYWNrZ3JvdW5kOnZhcigtLXBhKTtib3JkZXI6MXB4IHNvbGlkIHZhcigtLWxuKTtib3JkZXIt
cmFkaXVzOjEwcHg7cGFkZGluZzoxOHB4IDIwcHg7bWF4LXdpZHRoOjQ0MHB4O3dpZHRoOjkyJX0K
I2RsZyAubXNne2ZvbnQtc2l6ZToxNXB4O2NvbG9yOnZhcigtLWhpKTttYXJnaW4tYm90dG9tOjE2
cHg7bGluZS1oZWlnaHQ6MS41fQojZGxnIC5idG5ze2Rpc3BsYXk6ZmxleDtnYXA6OHB4O2p1c3Rp
ZnktY29udGVudDpmbGV4LXN0YXJ0fQoubW9kYWx7cG9zaXRpb246Zml4ZWQ7aW5zZXQ6MDtiYWNr
Z3JvdW5kOnJnYmEoNSw4LDEyLC42KTtkaXNwbGF5Om5vbmU7YWxpZ24taXRlbXM6Y2VudGVyO2p1
c3RpZnktY29udGVudDpjZW50ZXI7ei1pbmRleDoxNX0KLm1vZGFsLm9ue2Rpc3BsYXk6ZmxleH0K
Lm1vZGFsIC5pbntiYWNrZ3JvdW5kOnZhcigtLWJnKTtib3JkZXI6MXB4IHNvbGlkIHZhcigtLWxu
KTtib3JkZXItcmFkaXVzOjEwcHg7cGFkZGluZzoxNnB4IDE4cHg7bWF4LXdpZHRoOjkwMHB4O3dp
ZHRoOjk0JTttYXgtaGVpZ2h0Ojg2dmg7b3ZlcmZsb3c6YXV0b30KLyogc2V0dGluZ3MgKi8KLm9w
dHtkaXNwbGF5OmZsZXg7Z2FwOjEwcHg7YWxpZ24taXRlbXM6ZmxleC1zdGFydDtib3JkZXI6MXB4
IHNvbGlkIHZhcigtLWxuKTtib3JkZXItcmFkaXVzOnZhcigtLXIpO3BhZGRpbmc6MTBweCAxMnB4
O21hcmdpbjo2cHggMDtjdXJzb3I6cG9pbnRlcjttYXgtd2lkdGg6NjIwcHh9Ci5vcHQub257Ym9y
ZGVyLWNvbG9yOiMzZDVhOGE7YmFja2dyb3VuZDojMTMyMDM2fQoub3B0IGJ7Y29sb3I6dmFyKC0t
aGkpfQouc2lte2Rpc3BsYXk6ZmxleDtnYXA6NnB4O2FsaWduLWl0ZW1zOmNlbnRlcn0KLnNpbSBi
dXR0b257Zm9udC1zaXplOjExcHg7cGFkZGluZzoxcHggOHB4fQouc2ltIGJ1dHRvbi5vbntib3Jk
ZXItY29sb3I6dmFyKC0tb2spO2NvbG9yOiNiZmU2Y2Z9Ci5zdGVwczN7Y291bnRlci1yZXNldDpz
O2xpc3Qtc3R5bGU6bm9uZTtwYWRkaW5nOjA7bWFyZ2luOjEwcHggMCAxNnB4O21heC13aWR0aDo2
MjBweH0KLnN0ZXBzMyBsaXtjb3VudGVyLWluY3JlbWVudDpzO2Rpc3BsYXk6ZmxleDtnYXA6MTBw
eDthbGlnbi1pdGVtczpiYXNlbGluZTtwYWRkaW5nOjhweCAwO2ZvbnQtc2l6ZToxNXB4O2JvcmRl
ci1ib3R0b206MXB4IHNvbGlkICMxYjI0MzN9Ci5zdGVwczMgbGk6OmJlZm9yZXtjb250ZW50OmNv
dW50ZXIocyk7ZmxleDpub25lO3dpZHRoOjI0cHg7aGVpZ2h0OjI0cHg7Ym9yZGVyLXJhZGl1czo1
MCU7YmFja2dyb3VuZDp2YXIoLS1zZWwpO2NvbG9yOiNmZmY7ZGlzcGxheTppbmxpbmUtZmxleDth
bGlnbi1pdGVtczpjZW50ZXI7anVzdGlmeS1jb250ZW50OmNlbnRlcjtmb250LXNpemU6MTNweH0K
LmZsb2t7Y29sb3I6IzhmZDRhZH0uZmxiYWR7Y29sb3I6I2YwYTQ5Yn0KPC9zdHlsZT4KPC9oZWFk
Pgo8Ym9keT4KPGRpdiBpZD0idG9wIj4KICA8c3BhbiBjbGFzcz0iYnJhbmQiPlhJQU8gQVVESU8g
TEFCPC9zcGFuPgogIDxzcGFuIGNsYXNzPSJpdCIgaWQ9InN0VHgiPjxzcGFuIGNsYXNzPSJkb3Qi
Pjwvc3Bhbj48c3Bhbj7igJQ8L3NwYW4+PC9zcGFuPgogIDxzcGFuIGNsYXNzPSJpdCIgaWQ9InN0
UngiPjxzcGFuIGNsYXNzPSJkb3QiPjwvc3Bhbj48c3Bhbj7igJQ8L3NwYW4+PC9zcGFuPgogIDxz
cGFuIGNsYXNzPSJpdCIgaWQ9InN0TGluayI+PC9zcGFuPgogIDxzcGFuIHN0eWxlPSJmbGV4OjEi
Pjwvc3Bhbj4KICA8c3BhbiBjbGFzcz0iaXQiIGlkPSJzdERlbW8iPjwvc3Bhbj4KPC9kaXY+Cjxk
aXYgaWQ9Im1haW4iPgogIDxuYXYgaWQ9InNpZGUiPgogICAgPGEgZGF0YS1zPSJ0ZXN0cyIgY2xh
c3M9Im9uIj7XkdeT15nXp9eV16o8L2E+CiAgICA8YSBkYXRhLXM9ImJvYXJkcyI+15zXldeX15XX
qiDXldem16jXmdeR15Q8L2E+CiAgICA8YSBkYXRhLXM9ImxpdmUiPteX15k8L2E+CiAgICA8YSBk
YXRhLXM9InJlc3VsdHMiPteq15XXpteQ15XXqjwvYT4KICAgIDxhIGRhdGEtcz0ic2V0dGluZ3Mi
PteU15LXk9eo15XXqjwvYT4KICAgIDxkaXYgY2xhc3M9ImZvb3QiIGlkPSJ2ZXIiPjwvZGl2Pgog
IDwvbmF2PgogIDxkaXYgaWQ9InZpZXciPgogICAgPHNlY3Rpb24gY2xhc3M9InNjciBvbiIgaWQ9
InMtdGVzdHMiPjxkaXYgaWQ9InRyZWUiPjwvZGl2PjxkaXYgaWQ9ImRldCI+PC9kaXY+PC9zZWN0
aW9uPgogICAgPHNlY3Rpb24gY2xhc3M9InNjciIgaWQ9InMtYm9hcmRzIj48ZGl2IGNsYXNzPSJw
YWQiPjxkaXYgaWQ9ImZ3QmFubmVyIj48L2Rpdj48ZGl2IGlkPSJmaXJzdFJ1biI+PC9kaXY+PGRp
diBjbGFzcz0iY2FyZHMiIGlkPSJjYXJkcyI+PC9kaXY+CiAgICAgIDxwIGNsYXNzPSJtdSBzbSI+
15vXnCDXnNeV15cg16DXlteb16gg15zXpNeZIE1BQzog15TXm9eZ16DXldeZINeg16nXnteoLCDX
ldeU16rXldem15DXldeqINee16HXldee16DXldeqINec16TXmSDXmdeX15nXk9eULiDXnteW15XX
lNeZ150g15zXldeX15XXqiBFU1AzMiDXotedIFZJRCAzMDNBIC8gMjg4Ni48L3A+PC9kaXY+PC9z
ZWN0aW9uPgogICAgPHNlY3Rpb24gY2xhc3M9InNjciIgaWQ9InMtbGl2ZSI+PGRpdiBjbGFzcz0i
cGFkIiBpZD0ibGl2ZVBhZCI+CiAgICAgIDxkaXYgY2xhc3M9ImNmZyIgaWQ9ImxpdmVDZmciPjwv
ZGl2PgogICAgICA8ZGl2IGNsYXNzPSJyb3cgc20gbXUiIHN0eWxlPSJtYXJnaW4tdG9wOjZweCIg
aWQ9ImxpdmVWaWEiPjwvZGl2PgogICAgICA8ZGl2IGNsYXNzPSJzbSB3YXJuIiBzdHlsZT0ibWFy
Z2luLXRvcDo0cHgiIGlkPSJsaXZlV2FybiI+PC9kaXY+CiAgICAgIDxkaXYgY2xhc3M9InN0YXRz
IiBpZD0ibGl2ZVN0YXRzIj48L2Rpdj4KICAgICAgPGRpdiBjbGFzcz0iZ3QiPtem15XXqNeqINeS
15wg15XXqNee15QgKGRCRlMpPC9kaXY+CiAgICAgIDxjYW52YXMgaWQ9ImN2V2F2ZSIgaGVpZ2h0
PSIxMTAiPjwvY2FudmFzPgogICAgICA8ZGl2IGNsYXNzPSJnMyIgc3R5bGU9Im1hcmdpbi10b3A6
OHB4Ij4KICAgICAgICA8ZGl2PjxkaXYgY2xhc3M9Imd0Ij7XoteV16bXnteqINen15zXmdeY15Qg
KDxiZGk+UlNTSSwgZEJtPC9iZGk+KSDCtyA2MCDXqdeg15nXldeqPC9kaXY+PGNhbnZhcyBpZD0i
Y3ZSc3NpIiBoZWlnaHQ9IjExMCI+PC9jYW52YXM+PC9kaXY+CiAgICAgICAgPGRpdj48ZGl2IGNs
YXNzPSJndCI+15DXldeR15PXnyDXl9eR15nXnNeV16ogKDxiZGk+JTwvYmRpPikgwrcgNjAg16nX
oNeZ15XXqjwvZGl2PjxjYW52YXMgaWQ9ImN2TG9zcyIgaGVpZ2h0PSIxMTAiPjwvY2FudmFzPjwv
ZGl2PgogICAgICAgIDxkaXY+PGRpdiBjbGFzcz0iZ3QiPten16bXkSDXoNeq15XXoNeZ150gKDxi
ZGk+a2JwczwvYmRpPikgwrcgNjAg16nXoNeZ15XXqjwvZGl2PjxjYW52YXMgaWQ9ImN2S2JwcyIg
aGVpZ2h0PSIxMTAiPjwvY2FudmFzPjwvZGl2PgogICAgICA8L2Rpdj4KICAgICAgPGRpdiBjbGFz
cz0icm93IiBzdHlsZT0ibWFyZ2luLXRvcDoxMHB4Ij4KICAgICAgICA8YnV0dG9uIGlkPSJidG5M
aXN0ZW4iPvCflIog16nXnteiINeR16jXnten15XXnNeZ1508L2J1dHRvbj4KICAgICAgICA8YnV0
dG9uIGlkPSJidG5SZWMiPuKPuiDXlNen15zXmCBXQVY8L2J1dHRvbj4KICAgICAgICA8aW5wdXQg
aWQ9InNuYXBOb3RlcyIgcGxhY2Vob2xkZXI9IteU16LXqNeV16og15zXpteZ15zXldedINeU157X
pteRIiBzdHlsZT0iZmxleDoxO21pbi13aWR0aDoyMDBweCI+CiAgICAgICAgPGJ1dHRvbiBpZD0i
YnRuU25hcCI+16nXnteV16gg15vXqteV16bXkNeUINeX15XXpNep15nXqjwvYnV0dG9uPgogICAg
ICA8L2Rpdj4KICAgICAgPHAgY2xhc3M9Im11IHNtIj7XnNeg15nXodeV15nXmdedINee15fXldel
INec16jXqdeZ157XlC4g15vXnCDXpteZ15zXldedINee16bXkSDXoNep157XqCDXotedINeb15wg
15TXlNeS15PXqNeV16ouINep15nXoNeV15kg15TXkteT16jXlCDXoNep15zXlyDXnteZ15Mg15zX
nteZ16fXqNeV16TXldefICjXk9eo15og15TXk9eV16DXktecINeb16nXlNen15nXqdeV16gg15DX
mdeg15UgVVNCKS48L3A+CiAgICA8L2Rpdj48L3NlY3Rpb24+CiAgICA8c2VjdGlvbiBjbGFzcz0i
c2NyIiBpZD0icy1yZXN1bHRzIj48ZGl2IGNsYXNzPSJwYWQiPgogICAgICA8ZGl2IGNsYXNzPSJy
b3ciPgogICAgICAgIDxzZWxlY3QgaWQ9ImZTdGFnZSI+PC9zZWxlY3Q+PHNlbGVjdCBpZD0iZlRl
c3QiPjwvc2VsZWN0PjxzZWxlY3QgaWQ9ImZCb2FyZCI+PC9zZWxlY3Q+CiAgICAgICAgPHNwYW4g
c3R5bGU9ImZsZXg6MSI+PC9zcGFuPjxhIGlkPSJjc3ZMaW5rIiBocmVmPSIjIj48YnV0dG9uPuKs
hyBDU1Y8L2J1dHRvbj48L2E+CiAgICAgIDwvZGl2PgogICAgICA8ZGl2IGNsYXNzPSJib3giIHN0
eWxlPSJtYXJnaW4tdG9wOjEwcHgiPgogICAgICAgIDxkaXYgY2xhc3M9InJvdyBzbSI+PHNwYW4g
Y2xhc3M9Im11Ij7XlNep15XXldeQ15Q6PC9zcGFuPiDXnteT15MgPHNlbGVjdCBpZD0iY01ldHJp
YyI+PC9zZWxlY3Q+CiAgICAgICAgICA8c3BhbiBjbGFzcz0ibXUiPtee16HXnteg15nXnSDXqNeZ
16bXldeqINei150g15DXldeq15Ug16bXmdeoIFggKNeQ15XXqteVINei16jXmiDXqdee16nXqteg
15QpPC9zcGFuPjwvZGl2PgogICAgICAgIDxjYW52YXMgaWQ9ImN2Q21wIiBoZWlnaHQ9IjIzMCIg
c3R5bGU9Im1hcmdpbi10b3A6OHB4Ij48L2NhbnZhcz4KICAgICAgICA8ZGl2IGNsYXNzPSJsZyIg
aWQ9ImNtcExlZ2VuZCI+PC9kaXY+CiAgICAgIDwvZGl2PgogICAgICA8dGFibGUgY2xhc3M9InJz
IiBzdHlsZT0ibWFyZ2luLXRvcDoxMHB4Ij48dGhlYWQ+PHRyPjx0aCB0aXRsZT0i15TXqdeV15XX
kNeUIj48L3RoPjx0aD7Xltee1588L3RoPjx0aD7XkdeT15nXp9eUPC90aD48dGg+16nXnNeRPC90
aD48dGg+15zXldeXPC90aD48dGg+16bXoteT15nXnTwvdGg+PHRoPteU15LXk9eo15XXqjwvdGg+
PHRoPtem15nXldefPC90aD48dGg+15TXoteo15XXqjwvdGg+PHRoPtee16bXkTwvdGg+PC90cj48
L3RoZWFkPjx0Ym9keSBpZD0icnVuc0JvZHkiPjwvdGJvZHk+PC90YWJsZT4KICAgIDwvZGl2Pjwv
c2VjdGlvbj4KICAgIDxzZWN0aW9uIGNsYXNzPSJzY3IiIGlkPSJzLXNldHRpbmdzIj48ZGl2IGNs
YXNzPSJwYWQiIGlkPSJzZXRQYWQiPjwvZGl2Pjwvc2VjdGlvbj4KICA8L2Rpdj4KPC9kaXY+Cjxh
dWRpbyBpZD0icGxheWVyIiBwcmVsb2FkPSJub25lIj48L2F1ZGlvPgo8ZGl2IGlkPSJ0b2FzdCI+
PC9kaXY+CjxkaXYgaWQ9ImRsZyI+PGRpdiBjbGFzcz0iaW4iPjxkaXYgY2xhc3M9Im1zZyIgaWQ9
ImRsZ01zZyI+PC9kaXY+PGRpdiBjbGFzcz0iYnRucyIgaWQ9ImRsZ0J0bnMiPjwvZGl2PjwvZGl2
PjwvZGl2Pgo8ZGl2IGNsYXNzPSJtb2RhbCIgaWQ9InJ1bk1vZGFsIj48ZGl2IGNsYXNzPSJpbiIg
aWQ9InJ1bk1vZGFsSW4iPjwvZGl2PjwvZGl2Pgo8c2NyaXB0PgondXNlIHN0cmljdCc7Ci8qID09
PT09IEFQSTogZXZlcnkgaG9zdCBjYWxsIGxpdmVzIGhlcmUgKHJlY29uY2lsZSB3aXRoIHNyYy9s
YWIuY3MpID09PT09ICovCmNvbnN0IGFwaSA9IHsKICBhc3luYyBqKG1ldGhvZCwgdXJsLCBib2R5
KSB7CiAgICBjb25zdCBvID0geyBtZXRob2QsIGhlYWRlcnM6IHt9IH07CiAgICBpZiAoYm9keSAh
PT0gdW5kZWZpbmVkKSB7IG8uaGVhZGVyc1snQ29udGVudC1UeXBlJ10gPSAnYXBwbGljYXRpb24v
anNvbic7IG8uYm9keSA9IEpTT04uc3RyaW5naWZ5KGJvZHkpOyB9CiAgICBsZXQgcjsKICAgIHRy
eSB7IHIgPSBhd2FpdCBmZXRjaCh1cmwsIG8pOyB9IGNhdGNoIChlKSB7IHRocm93IG5ldyBFcnJv
cign15DXmdefINeX15nXkdeV16gg15zXqteV15vXoNeUINeR157Xl9ep15EnKTsgfQogICAgY29u
c3QgdCA9IGF3YWl0IHIudGV4dCgpOwogICAgbGV0IGQgPSBudWxsOyB0cnkgeyBkID0gdCA/IEpT
T04ucGFyc2UodCkgOiB7fTsgfSBjYXRjaCAoZSkgeyBkID0gbnVsbDsgfQogICAgLy8gVTE6IGEg
ZmFpbHVyZSBpcyBhIGZhaWx1cmUsIGFuZCB0aGUgbWVzc2FnZSBpcyB0aGUgc2VydmVyJ3Mgb3du
IHRleHQKICAgIGlmICghci5vayB8fCAoZCAmJiBkLm9rID09PSBmYWxzZSkpIHRocm93IG5ldyBF
cnJvcigoZCAmJiAoZC5lcnIgfHwgZC5lcnJvciB8fCBkLm1zZykpIHx8ICgn16nXkteZ15DXqiDX
qdeo16ogJyArIHIuc3RhdHVzKSk7CiAgICByZXR1cm4gZCB8fCB7IHRleHQ6IHQgfTsKICB9LAog
IGNhdGFsb2c6ICgpID0+IGFwaS5qKCdHRVQnLCAnL2FwaS9jYXRhbG9nJyksCiAgc3RhdGU6ICgp
ID0+IGFwaS5qKCdHRVQnLCAnL2FwaS9zdGF0ZScpLAogIHJlc3VsdHM6ICgpID0+IGFwaS5qKCdH
RVQnLCAnL2FwaS9yZXN1bHRzJyksCiAgY21kOiAocG9ydCwgbGluZSkgPT4gYXBpLmooJ1BPU1Qn
LCAnL2FwaS9jbWQnLCB7IHBvcnQsIGxpbmUgfSksCiAgbmljazogKG1hYywgbmljaykgPT4gYXBp
LmooJ1BPU1QnLCAnL2FwaS9uaWNrJywgeyBtYWMsIG5pY2sgfSksCiAgZmxhc2g6IChwb3J0LCBy
b2xlKSA9PiBhcGkuaignUE9TVCcsICcvYXBpL2ZsYXNoJywgeyBwb3J0LCByb2xlIH0pLAogIHJ1
bjogKHRlc3RJZCkgPT4gYXBpLmooJ1BPU1QnLCAnL2FwaS9ydW4nLCB7IHRlc3RJZCB9KSwKICBz
dG9wOiAoKSA9PiBhcGkuaignUE9TVCcsICcvYXBpL3N0b3AnLCB7fSksCiAgbmV4dDogKGZpZWxk
cykgPT4gYXBpLmooJ1BPU1QnLCAnL2FwaS9uZXh0JywgZmllbGRzID8geyBmaWVsZHMgfSA6IHt9
KSwKICByZXRyeTogKCkgPT4gYXBpLmooJ1BPU1QnLCAnL2FwaS9yZXRyeScsIHt9KSwKICBza2lw
OiAoKSA9PiBhcGkuaignUE9TVCcsICcvYXBpL3NraXAnLCB7fSksCiAgc2V0dGluZ3M6ICgpID0+
IGFwaS5qKCdHRVQnLCAnL2FwaS9zZXR0aW5ncycpLAogIHNldFNldHRpbmdzOiAocykgPT4gYXBp
LmooJ1BPU1QnLCAnL2FwaS9zZXR0aW5ncycsIHMpLAogIGRlbW9Vc2I6IChvbikgPT4gYXBpLmoo
J1BPU1QnLCAnL2FwaS9kZW1vL3VzYicsIHsgb24gfSksCiAgZGVtb1N1cHBseTogKG9uKSA9PiBh
cGkuaignUE9TVCcsICcvYXBpL2RlbW8vc3VwcGx5JywgeyBvbiB9KSwKICBzdGVwOiAocnVuSWQs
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
J1JUVCcsICdtcyddLAogIHRlbXBfYzogWyfXmNee16RcJyDXnteZ16fXqNeV16TXldefJywgJ8Kw
QyddLCBoZWFwOiBbJ9eW15nXm9eo15XXnyDXpNeg15XXmScsICdLQiddLCBsYXRlbmN5X21zOiBb
J9eU16nXlNeZ15QnLCAnbXMnXQp9Owpjb25zdCBNQU5VQUwgPSB7CiAgbUFfYXZnOiBbJ9eW16jX
nSDXntee15XXpteiJywgJ21BJ10sIG1BX3BlYWs6IFsn15bXqNedINep15nXkCcsICdtQSddLCB1
QV9zbGVlcDogWyfXlteo150g16nXmdeg15QnLCAnwrVBJ10sIFY6IFsn157XqteXINei15wg15TX
pNeT15nXnScsICdWJ10sIFZfc2FnOiBbJ9ee16rXlyDXnteZ16DXmdee15zXmScsICdWJ10sCiAg
ZGlzdGFuY2VfbTogWyfXnteo15fXpycsICfXnlwnJ10sIG9ic3RhY2xlOiBbJ9ee15vXqdeV15wn
LCAn15jXp9eh15gnXSwgcmF0aW5nOiBbJ9em15nXldefINep157Xmdei15QnLCAnMS01J10sIG5v
dGVzOiBbJ9eU16LXqNeV16onLCAn15jXp9eh15gnXQp9Owpjb25zdCBDRkdfTEFCRUwgPSB7IGxp
bms6ICfXp9eZ16nXldeoJywgcmF0ZTogJ9en16bXkSDXk9eS15nXnteUJywgY29kZWM6ICfXp9eZ
15PXldeTJywgZnJhbWVfbXM6ICfXkNeV16jXmiDXnteh15LXqNeqJywgdHhwd3I6ICfXlNeh16TX
pyDXqdeZ15PXldeoJywgY3B1OiAn16nXoteV158g157XoteR15MnLCBnYWluOiAn15TXkteR16gn
LAogIHdpZmlfcHM6ICfXl9eZ16HXm9eV158g15fXqdee15wgV2lGaScsIGNoOiAn16LXqNeV16Un
LCBibGVfcGh5OiAn16fXpteRIEJMRScsIHN0cmVhbTogJ9ep15nXk9eV16gg15DXldeT15nXlScs
IHNyYzogJ9ee16fXldeoINeQ15XXk9eZ15UnLCByYWRpbzogJ9eo15PXmdeVJywgc2xlZXA6ICfX
qdeZ16DXlCcsIGxlZDogJ9eg15XXqNeZ16onIH07CmNvbnN0IFZBTF9OQU1FID0gewogIHN0cmVh
bTogeyAwOiAn15vXkdeV15knLCAxOiAn16TXldei15wnIH0sIHJhZGlvOiB7IDA6ICfXm9eR15XX
mScsIDE6ICfXpNeV16LXnCcgfSwgbGVkOiB7IDA6ICfXm9eR15XXmdeUJywgMTogJ9eT15XXnNen
16onIH0sCiAgc3JjOiB7IG1pYzogJ9en15XXnCDXl9eZJywgdG9uZTogJ9eY15XXnyDXpNeg15nX
nteZIDEga0h6Jywgc2lsZW5jZTogJ9ep16fXmCcgfSwgd2lmaV9wczogeyBub25lOiAn15HXnNeZ
INeX15nXodeb15XXnycsIG1pbjogJ9eX15nXodeb15XXnyDXp9ecJywgbWF4OiAn15fXmdeh15vX
ldefINee15zXkCcgfSwKICBibGVfcGh5OiB7ICcxbSc6ICcxIE1icHMnLCAnMm0nOiAnMiBNYnBz
JyB9LCBjb2RlYzogeyBwY20xNjogJ1BDTSAxNiDXkdeZ15gnLCBwY204OiAnUENNIDgg15HXmdeY
JywgdWxhdzogJ8K1LWxhdycsIGFkcGNtOiAnQURQQ00nIH0KfTsKZnVuY3Rpb24gY2ZnVmFsKGss
IHYpIHsKICBpZiAoayA9PT0gJ2xpbmsnKSByZXR1cm4gTElOS19OQU1FW3ZdIHx8IFN0cmluZyh2
KTsKICBpZiAoVkFMX05BTUVba10gJiYgVkFMX05BTUVba11bdl0gIT09IHVuZGVmaW5lZCkgcmV0
dXJuIFZBTF9OQU1FW2tdW3ZdOwogIGlmIChrID09PSAnc2xlZXAnKSB7IGNvbnN0IG0gPSBTdHJp
bmcodikubWF0Y2goL14obGlnaHR8ZGVlcCk6KFxkKykkLyk7IHJldHVybiBtID8gKG1bMV0gPT09
ICdsaWdodCcgPyAn16nXmdeg15Qg16fXnNeUICcgOiAn16nXmdeg15Qg16LXnteV16fXlCAnKSAr
IG1bMl0gKyAnINepXCcnIDogdiA9PT0gJ25vbmUnID8gJ9eR15zXmSDXqdeZ16DXlCcgOiBTdHJp
bmcodik7IH0KICBpZiAoayA9PT0gJ3JhdGUnKSByZXR1cm4gKHYgLyAxMDAwKSArICcga0h6JzsK
ICByZXR1cm4gU3RyaW5nKHYpICsgKENGR19VTklUW2tdID8gJyAnICsgQ0ZHX1VOSVRba10gOiAn
Jyk7Cn0KY29uc3QgV0FJVF9OQU1FID0geyBtaWNfdXNiX29uOiAn157Xnteq15nXnyDXqdeU157X
mden16jXldek15XXnyDXmdeV16TXmdeiINeRLVVTQicsIG1pY191c2Jfb2ZmOiAn157Xnteq15nX
nyDXqdeq16DXqtenINeQ16og15QtVVNCJywgbWljX2xpbms6ICfXntee16rXmdefINep15TXnteZ
16fXqNeV16TXldefINeZ16rXl9eR16gg15zXk9eV16DXktecINeR16jXk9eZ15UnLCBtaWNfZ29u
ZTogJ9ee157XqteZ158g16nXlNee15nXp9eo15XXpNeV158g15nXmdei15zXnSDXnteULVVTQics
IGNvbmZpZzogJ9ee157XqteZ158g15zXkNeZ16nXldeoINeU15TXkteT16jXldeqINee15TXnteZ
16fXqNeV16TXldefJyB9Owpjb25zdCBXQUlUX0RPTkUgPSB7IG1pY191c2Jfb246ICfXlNee15nX
p9eo15XXpNeV158g15bXldeU15QnLCBtaWNfdXNiX29mZjogJ9eULVVTQiDXoNeV16rXpycsIG1p
Y19saW5rOiAn15TXnteZ16fXqNeV16TXldefINee15fXldeR16gnLCBtaWNfZ29uZTogJ9eU157X
mden16jXldek15XXnyDXoNei15zXnScsIGNvbmZpZzogJ9eU15TXkteT16jXldeqINeQ15XXqdeo
15UnIH07CmNvbnN0IE1PREVfTkFNRSA9IHsgcG93ZXI6ICfXotecINeh16TXpyDXlNee16LXkdeT
15QnLCB1c2I6ICfXnteX15XXkdeoINeRLVVTQiwg15DXldeT15nXlSDXk9eo15ogVVNCJywgcmFk
aW86ICfXqNeX15XXpyDXnteU157Xl9ep15EsINee15PXkdeoINei150g15TXk9eV16DXktecINeR
16jXk9eZ15UnIH07CmNvbnN0IENGRyA9IHsKICBsaW5rOiBbJ3VzYicsICd1ZHAnLCAndGNwJywg
J2VzcG5vdycsICdibGUnXSwgcmF0ZTogWzgwMDAsIDE2MDAwLCAyMjA1MCwgMzIwMDAsIDQ0MTAw
XSwgY29kZWM6IFsncGNtMTYnLCAncGNtOCcsICd1bGF3JywgJ2FkcGNtJ10sCiAgZnJhbWVfbXM6
IFsxMCwgMjAsIDQwLCA2MF0sIHR4cHdyOiBbMiwzLDQsNSw2LDcsOCw5LDEwLDExLDEyLDEzLDE0
LDE1LDE2LDE3LDE4LDE5LDIwXSwgY3B1OiBbODAsIDE2MCwgMjQwXSwKICBnYWluOiBbMCwgMywg
NiwgOSwgMTIsIDE1LCAxOCwgMjEsIDI0LCAyNywgMzBdLCB3aWZpX3BzOiBbJ25vbmUnLCAnbWlu
JywgJ21heCddLCBjaDogWzEsMiwzLDQsNSw2LDcsOCw5LDEwLDExLDEyLDEzXSwKICBibGVfcGh5
OiBbJzFtJywgJzJtJ10sIHN0cmVhbTogWzAsIDFdLCBzcmM6IFsnbWljJywgJ3RvbmUnLCAnc2ls
ZW5jZSddLCByYWRpbzogWzAsIDFdLAogIHNsZWVwOiBbJ25vbmUnLCAnbGlnaHQ6NScsICdsaWdo
dDoxMCcsICdkZWVwOjUnLCAnZGVlcDoxMCcsICdkZWVwOjMwJ10sIGxlZDogWzAsIDFdCn07CmNv
bnN0IENGR19VTklUID0geyByYXRlOiAnSHonLCBmcmFtZV9tczogJ21zJywgdHhwd3I6ICdkQm0n
LCBjcHU6ICdNSHonLCBnYWluOiAnZEInLCBjaDogJycgfTsKY29uc3QgTElOS19OQU1FID0geyB1
c2I6ICdVU0InLCB1ZHA6ICdXaUZpIFVEUCcsIHRjcDogJ1dpRmkgVENQJywgZXNwbm93OiAnRVNQ
LU5PVycsIGJsZTogJ0JMRScgfTsKY29uc3QgU0lHTkFMX05BTUUgPSB7IHRvbmUxazogJ9eY15XX
nyAxIGtIeiDXnteU16jXnten15XXnCcsIHN3ZWVwOiAn16HXldeV15nXpCAxMDAgSHotOCBrSHon
LCBzaWxlbmNlOiAn16nXp9eYJywgY2xpY2tzOiAn16fXnNeZ16fXmdedIDEv16lcJycsIHNwZWVj
aDogJ9eT15nXkdeV16ggKNeQ16rXlCDXnteT15HXqCknLCBub25lOiAn15HXnNeZINeQ15XXqiDX
nteU157Xl9ep15EnIH07CmNvbnN0IFBIQVNFX05BTUUgPSB7IHN0YXJ0OiAn157XqteX15nXnCcs
IGNvbmZpZzogJ9ep15XXnNeXINeU15LXk9eo15XXqicsIHNldHRsZTogJ9eU16rXmdeZ16bXkdeV
16onLCByZWNvcmQ6ICfXnten15zXmdeYJywgYW5hbHlzZTogJ9ee16DXqteXJywgd2FpdDogJ9ee
157XqteZ158g15zXmicgfTsKY29uc3QgU1RBVFVTX05BTUUgPSB7IGRvbmU6ICfXlNeh16rXmdeZ
150nLCBzdG9wcGVkOiAn16DXotem16gnLCBydW5uaW5nOiAn16jXpScsIHNuYXBzaG90OiAn16bX
mdec15XXnSDXntem15EnLCBlcnJvcjogJ9ep15LXmdeQ15QnLCBmYWlsZWQ6ICfXoNeb16nXnCcg
fTsKY29uc3QgUk9MRV9OQU1FID0geyB0eDogJ9ee15nXp9eo15XXpNeV158nLCByeDogJ9eT15XX
oNeS15wnIH07CmNvbnN0IGJkQ2hpcCA9IChyb2xlKSA9PiByb2xlID09PSAndHgnID8gJzxzcGFu
IGNsYXNzPSJiZCBtaWMiPtee15nXp9eo15XXpNeV1588L3NwYW4+JyA6IHJvbGUgPT09ICdyeCcg
PyAnPHNwYW4gY2xhc3M9ImJkIGRuZyI+15PXldeg15LXnDwvc3Bhbj4nIDogJyc7CmNvbnN0IFNF
UklFUyA9IFsnIzViOGRlZicsICcjM2ZiNmIwJywgJyNkOWE0NDEnLCAnI2EwN2JlMCcsICcjYzBj
OGQ0JywgJyNkMDg3NzAnLCAnIzdmYjBkOCcsICcjYjVhNDZhJ107CgovKiA9PT09PSBoZWxwZXJz
ID09PT09ICovCmNvbnN0ICQgPSAoaWQpID0+IGRvY3VtZW50LmdldEVsZW1lbnRCeUlkKGlkKTsK
Y29uc3QgZXNjID0gKHMpID0+IFN0cmluZyhzID09IG51bGwgPyAnJyA6IHMpLnJlcGxhY2UoL1sm
PD4iJ10vZywgKGMpID0+ICh7ICcmJzogJyZhbXA7JywgJzwnOiAnJmx0OycsICc+JzogJyZndDsn
LCAnIic6ICcmcXVvdDsnLCAiJyI6ICcmIzM5OycgfVtjXSkpOwpjb25zdCBCSURJX1JFID0gLyhb
KDAtOUEtWmEtesKwwrVdWzAtOUEtWmEteiAuLDovKz0lKCnCsMK14oaS4oiSw5cnIi1dKlswLTlB
LVphLXolKcKwK+KIki1dfFswLTlBLVphLXpdKS87Ci8vIGFuIHVuYmFsYW5jZWQgKCBvciApIHN0
YXlzIG91dHNpZGUgdGhlIGlzb2xhdGUsIHNvICLXotecIEJBVCsgKDMuOTAgViwg15TXkteR15zX
lCAwLjUwIEEpIiBwYWlycyBpdHMgYnJhY2tldHMgaW4gdGhlIEhlYnJldyBmbG93CmZ1bmN0aW9u
IGlzb1J1bihwKSB7CiAgY29uc3QgbSA9IC9eKFxzKikoW1xzXFNdKj8pKFxzKikkLy5leGVjKHAp
OyBjb25zdCBhID0gbVsyXTsgaWYgKCFhKSByZXR1cm4gZXNjKHApOwogIGNvbnN0IG8gPSAoYS5t
YXRjaCgvXCgvZykgfHwgW10pLmxlbmd0aCwgYyA9IChhLm1hdGNoKC9cKS9nKSB8fCBbXSkubGVu
Z3RoOwogIGlmIChvID09PSBjKSByZXR1cm4gbVsxXSArICc8YmRpPicgKyBlc2MoYSkgKyAnPC9i
ZGk+JyArIG1bM107CiAgY29uc3QgayA9IG8gPiBjID8gYS5sYXN0SW5kZXhPZignKCcpIDogYS5p
bmRleE9mKCcpJyk7CiAgcmV0dXJuIG1bMV0gKyBpc29SdW4oYS5zbGljZSgwLCBrKSkgKyBhW2td
ICsgaXNvUnVuKGEuc2xpY2UoayArIDEpKSArIG1bM107Cn0KZnVuY3Rpb24gYmlkaShzKSB7IHJl
dHVybiBTdHJpbmcocyA9PSBudWxsID8gJycgOiBzKS5zcGxpdChCSURJX1JFKS5tYXAoKHAsIGkp
ID0+IGkgJSAyID8gaXNvUnVuKHApIDogZXNjKHApKS5qb2luKCcnKTsgfQpjb25zdCBpc051bSA9
ICh2KSA9PiB0eXBlb2YgdiA9PT0gJ251bWJlcicgJiYgaXNGaW5pdGUodik7CmNvbnN0IGNhbWVs
ID0gKGspID0+IGsucmVwbGFjZSgvXyhbYS16XSkvZywgKG0sIGMpID0+IGMudG9VcHBlckNhc2Uo
KSk7CmZ1bmN0aW9uIHBpY2sobywgLi4ua2V5cykgeyBpZiAoIW8pIHJldHVybiB1bmRlZmluZWQ7
IGZvciAoY29uc3QgayBvZiBrZXlzKSB7IGlmIChvW2tdICE9PSB1bmRlZmluZWQgJiYgb1trXSAh
PT0gbnVsbCkgcmV0dXJuIG9ba107IH0gcmV0dXJuIHVuZGVmaW5lZDsgfQpmdW5jdGlvbiB0b2Fz
dChtc2csIGJhZCkgeyBjb25zdCB0ID0gJCgndG9hc3QnKTsgdC50ZXh0Q29udGVudCA9IG1zZzsg
dC5jbGFzc05hbWUgPSBiYWQgPyAnYmFkJyA6ICcnOyB0LnN0eWxlLmRpc3BsYXkgPSAnYmxvY2sn
OyBjbGVhclRpbWVvdXQodG9hc3QuaCk7IHRvYXN0LmggPSBzZXRUaW1lb3V0KCgpID0+IHQuc3R5
bGUuZGlzcGxheSA9ICdub25lJywgYmFkID8gNjAwMCA6IDM1MDApOyB9CmFzeW5jIGZ1bmN0aW9u
IHNhZmUocCwgd2hhdCkgeyB0cnkgeyByZXR1cm4gYXdhaXQgcDsgfSBjYXRjaCAoZSkgeyB0b2Fz
dCgod2hhdCA/IHdoYXQgKyAnINeg15vXqdecOiAnIDogJycpICsgZS5tZXNzYWdlLCB0cnVlKTsg
cmV0dXJuIG51bGw7IH0gfQovLyBjYXJkIHRleHQ6IHttaWN9L3tkb25nbGV9IC0+IGNvbG91cmVk
IGNoaXBzLCB7dmFsdWV9IC0+IHRoZSBzdGVwIHZhbHVlOyBMYXRpbi9udW1iZXIgcnVucyBpc29s
YXRlZCAoYmlkaSkKZnVuY3Rpb24gZ3RleHQocywgdmFsdWUpIHsKICByZXR1cm4gU3RyaW5nKHMg
PT0gbnVsbCA/ICcnIDogcykuc3BsaXQoLyhce21pY1x9fFx7ZG9uZ2xlXH18XHt2YWx1ZVx9KS8p
Lm1hcCgocCkgPT4KICAgIHAgPT09ICd7bWljfScgPyBiZENoaXAoJ3R4JykgOiBwID09PSAne2Rv
bmdsZX0nID8gYmRDaGlwKCdyeCcpIDogcCA9PT0gJ3t2YWx1ZX0nID8gJzxiZGkgY2xhc3M9Im51
bSI+JyArIGVzYyh2YWx1ZSA9PSBudWxsID8gJycgOiB2YWx1ZSkgKyAnPC9iZGk+JyA6IGJpZGko
cCkpLmpvaW4oJycpOwp9Ci8vIGluLXBhZ2UgZGlhbG9nIChubyBhbGVydC9jb25maXJtL3Byb21w
dCkKZnVuY3Rpb24gYXNrKG1zZywgb2tUZXh0LCBjYW5jZWxUZXh0LCBkYW5nZXIpIHsKICByZXR1
cm4gbmV3IFByb21pc2UoKHJlcykgPT4gewogICAgJCgnZGxnTXNnJykuaW5uZXJIVE1MID0gbXNn
OwogICAgJCgnZGxnQnRucycpLmlubmVySFRNTCA9ICc8YnV0dG9uIGNsYXNzPSInICsgKGRhbmdl
ciA/ICdzdG9wYnRuJyA6ICdwcmknKSArICciIGlkPSJkbGdPayIgc3R5bGU9ImZvbnQtc2l6ZTox
NHB4O3BhZGRpbmc6NnB4IDE2cHgiPicgKyBlc2Mob2tUZXh0IHx8ICfXkNeZ16nXldeoJykgKyAn
PC9idXR0b24+PGJ1dHRvbiBpZD0iZGxnTm8iIHN0eWxlPSJmb250LXNpemU6MTRweDtwYWRkaW5n
OjZweCAxNnB4Ij4nICsgZXNjKGNhbmNlbFRleHQgfHwgJ9eR15nXmNeV15wnKSArICc8L2J1dHRv
bj4nOwogICAgJCgnZGxnJykuY2xhc3NMaXN0LmFkZCgnb24nKTsKICAgIGNvbnN0IGRvbmUgPSAo
dikgPT4geyAkKCdkbGcnKS5jbGFzc0xpc3QucmVtb3ZlKCdvbicpOyBkb2N1bWVudC5yZW1vdmVF
dmVudExpc3RlbmVyKCdrZXlkb3duJywga2QpOyByZXModik7IH07CiAgICBjb25zdCBrZCA9IChl
KSA9PiB7IGlmIChlLmtleSA9PT0gJ0VzY2FwZScpIGRvbmUoZmFsc2UpOyB9OwogICAgZG9jdW1l
bnQuYWRkRXZlbnRMaXN0ZW5lcigna2V5ZG93bicsIGtkKTsKICAgICQoJ2RsZ09rJykub25jbGlj
ayA9ICgpID0+IGRvbmUodHJ1ZSk7ICQoJ2RsZ05vJykub25jbGljayA9ICgpID0+IGRvbmUoZmFs
c2UpOwogICAgJCgnZGxnTm8nKS5mb2N1cygpOwogIH0pOwp9CmZ1bmN0aW9uIGZtdE51bSh2LCBr
ZXkpIHsKICBpZiAodiA9PT0gdW5kZWZpbmVkIHx8IHYgPT09IG51bGwgfHwgdiA9PT0gJycpIHJl
dHVybiAn4oCUJzsKICBpZiAodHlwZW9mIHYgPT09ICdzdHJpbmcnKSB7IGNvbnN0IG4gPSBOdW1i
ZXIodik7IGlmICh2LnRyaW0oKSAhPT0gJycgJiYgaXNGaW5pdGUobikpIHYgPSBuOyBlbHNlIHJl
dHVybiBlc2Modik7IH0KICBpZiAoIWlzTnVtKHYpKSByZXR1cm4gZXNjKEpTT04uc3RyaW5naWZ5
KHYpKTsKICBpZiAoa2V5ID09PSAnaGVhcCcpIHJldHVybiAoTWF0aC5hYnModikgPiA0MDk2ID8g
diAvIDEwMjQgOiB2KS50b0ZpeGVkKDApOyAvLyBieXRlcyAoWFNUQSAvIHYwLjEgaG9zdCkgb3Ig
S0IgKEgxMykKICBjb25zdCBhID0gTWF0aC5hYnModik7CiAgY29uc3QgZCA9IGEgPj0gMTAwID8g
MCA6IGEgPj0gMTAgPyAxIDogYSA+PSAxID8gMiA6IDM7CiAgcmV0dXJuICgrdi50b0ZpeGVkKGQp
KS50b1N0cmluZygpLnJlcGxhY2UoJy0nLCAn4oiSJyk7Cn0KZnVuY3Rpb24gbWV0cmljVmFsKG1l
dHJpY3MsIGtleSkgewogIGlmICghbWV0cmljcykgcmV0dXJuIHVuZGVmaW5lZDsKICBsZXQgdiA9
IHBpY2sobWV0cmljcywga2V5LCBjYW1lbChrZXkpKTsKICBpZiAodiA9PT0gdW5kZWZpbmVkKSB7
CiAgICBjb25zdCBhbGlhcyA9IHsgc25yX2RiOiAnc25yJywgdGhkX3BjdDogJ3RoZCcsIGxvc3Nf
cGN0OiAnbG9zcycsIGZsb29yX2RiZnM6ICdmbG9vcicsIGxldmVsX2RiZnM6ICdsZXZlbCcsIHBl
YWtfZGJmczogJ3BlYWsnLCB0ZW1wX2M6ICd0ZW1wJyB9OwogICAgaWYgKGFsaWFzW2tleV0pIHYg
PSBtZXRyaWNzW2FsaWFzW2tleV1dOwogICAgaWYgKHYgPT09IHVuZGVmaW5lZCAmJiBrZXkuc3Rh
cnRzV2l0aCgncnNzaV8nKSAmJiBtZXRyaWNzLnJzc2kgJiYgdHlwZW9mIG1ldHJpY3MucnNzaSA9
PT0gJ29iamVjdCcpIHYgPSBtZXRyaWNzLnJzc2lba2V5LnNsaWNlKDUpXTsKICB9CiAgcmV0dXJu
IHY7Cn0KZnVuY3Rpb24gZm10RnIoZnIpIHsKICBpZiAoIWZyKSByZXR1cm4gJ+KAlCc7CiAgbGV0
IHB0cyA9IFtdOwogIGlmIChBcnJheS5pc0FycmF5KGZyKSkgcHRzID0gZnIubWFwKChwKSA9PiBB
cnJheS5pc0FycmF5KHApID8gcCA6IFtwaWNrKHAsICdoeicsICdmJywgJ2ZyZXEnKSwgcGljayhw
LCAnZGInLCAnZEInLCAndicpXSk7CiAgZWxzZSBpZiAodHlwZW9mIGZyID09PSAnb2JqZWN0Jykg
cHRzID0gT2JqZWN0LmtleXMoZnIpLm1hcCgoaykgPT4gW051bWJlcihrKSwgZnJba11dKTsKICBw
dHMgPSBwdHMuZmlsdGVyKChwKSA9PiBwWzBdICE9IG51bGwpLnNvcnQoKGEsIGIpID0+IGFbMF0g
LSBiWzBdKTsKICBpZiAoIXB0cy5sZW5ndGgpIHJldHVybiAn4oCUJzsKICByZXR1cm4gJzxkaXYg
Y2xhc3M9ImZyIj4nICsgcHRzLm1hcCgocCkgPT4gKHBbMF0gPj0gMTAwMCA/IChwWzBdIC8gMTAw
MCkgKyAnaycgOiBwWzBdKSArICc6ICcgKyBmbXROdW0oTnVtYmVyKHBbMV0pKSApLmpvaW4oJyDC
tyAnKSArICc8L2Rpdj4nOwp9Ci8vIHJldHVybnMgcGxhaW4gdGV4dCAoY2FsbGVycyBlc2NhcGUp
OyBsYWJlbCBIZWJyZXcsIHZhbHVlIGlzb2xhdGVkIGJ5IHRoZSBjaGlwIG1hcmt1cApmdW5jdGlv
biBjZmdDaGlwKGssIHYpIHsgcmV0dXJuIChDRkdfTEFCRUxba10gfHwgaykgKyAnOiAnICsgY2Zn
VmFsKGssIHYpOyB9CmZ1bmN0aW9uIGNmZ0NoaXBIdG1sKGssIHYsIGNscykgeyByZXR1cm4gJzxz
cGFuIGNsYXNzPSJjaGlwJyArIChjbHMgPyAnICcgKyBjbHMgOiAnJykgKyAnIj4nICsgZXNjKENG
R19MQUJFTFtrXSB8fCBrKSArICc6IDxiZGk+JyArIGVzYyhjZmdWYWwoaywgdikpICsgJzwvYmRp
Pjwvc3Bhbj4nOyB9CmZ1bmN0aW9uIGZtdFRpbWUodCkgewogIGlmICghdCkgcmV0dXJuICfigJQn
OwogIGNvbnN0IGQgPSBuZXcgRGF0ZSh0KTsgaWYgKGlzTmFOKGQpKSByZXR1cm4gZXNjKHQpOwog
IGNvbnN0IHAgPSAobikgPT4gU3RyaW5nKG4pLnBhZFN0YXJ0KDIsICcwJyk7CiAgcmV0dXJuIHAo
ZC5nZXREYXRlKCkpICsgJy4nICsgcChkLmdldE1vbnRoKCkgKyAxKSArICcgJyArIHAoZC5nZXRI
b3VycygpKSArICc6JyArIHAoZC5nZXRNaW51dGVzKCkpOwp9CgovKiA9PT09PSBtb2RlbCA9PT09
PSAqLwpjb25zdCBTID0geyBjYXQ6IHsgc3RhZ2VzOiBbXSwgdGVzdHM6IFtdIH0sIGJ5SWQ6IHt9
LCBzdGF0ZTogbnVsbCwgcnVuczogW10sIGRvbmU6IHt9LCBzZWw6IG51bGwsIHNlbFJ1bjoge30s
IHNjcmVlbjogJ3Rlc3RzJywgb3Blbjoge30sIHVuaXRzOiB7fSwgcmVzT3Blbjoge30sIHNldHRp
bmdzOiBudWxsIH07CgpmdW5jdGlvbiBub3JtUnVucyhyKSB7CiAgbGV0IHJ1bnMgPSBBcnJheS5p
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
ID09PSAnbGl2ZScpIHsgcmVuZGVyTGl2ZUNmZygpOyBkcmF3TGl2ZSgpOyB9CiAgaWYgKHMgPT09
ICdzZXR0aW5ncycpIHJlbmRlclNldHRpbmdzKCk7CiAgaWYgKHMgPT09ICd0ZXN0cycpIHsgcmVu
ZGVyVHJlZSgpOyByZW5kZXJEZXRhaWwoKTsgfQogIGxvY2F0aW9uLmhhc2ggPSBzOwp9CmNvbnN0
IFNDUkVFTlMgPSBbJ3Rlc3RzJywgJ2JvYXJkcycsICdsaXZlJywgJ3Jlc3VsdHMnLCAnc2V0dGlu
Z3MnXTsKCi8qID09PT09IHNldHRpbmdzIHNjcmVlbiAoVTcpID09PT09ICovCmFzeW5jIGZ1bmN0
aW9uIGxvYWRTZXR0aW5ncygpIHsgY29uc3QgciA9IGF3YWl0IHNhZmUoYXBpLnNldHRpbmdzKCks
ICfXmNei15nXoNeqINeU15TXkteT16jXldeqJyk7IGlmIChyKSBTLnNldHRpbmdzID0geyBjYWJs
ZTogci5jYWJsZSB8fCAnY3V0JyB9OyB9CmZ1bmN0aW9uIHJlbmRlclNldHRpbmdzKCkgewogIGNv
bnN0IGMgPSBjYWJsZSgpOyBjb25zdCBzdCA9IFMuc3RhdGUgfHwge307CiAgbGV0IGggPSAnPGgx
Pteb15HXnCDXlC1VU0Ig16nXnCAnICsgYmRDaGlwKCd0eCcpICsgJzwvaDE+PGRpdiBjbGFzcz0i
bXUgc20iIHN0eWxlPSJtYXJnaW4tYm90dG9tOjZweCI+15DXpNep16gg15zXlNeX15zXmdejINeR
15vXnCDXqNeS16IsINeS150g15HXkNee16bXoiDXkdeT15nXp9eULjwvZGl2Pic7CiAgaCArPSAn
PGRpdiBjbGFzcz0ib3B0JyArIChjID09PSAnY3V0JyA/ICcgb24nIDogJycpICsgJyIgZGF0YS1j
YWJsZT0iY3V0Ij48aW5wdXQgdHlwZT0icmFkaW8iIG5hbWU9ImNhYiInICsgKGMgPT09ICdjdXQn
ID8gJyBjaGVja2VkJyA6ICcnKSArICc+PGRpdj48Yj7Xl9eq15XXmjwvYj4gKNeR16jXmdeo16og
157Xl9eT15wpPGRpdiBjbGFzcz0ic20iPteb15HXnCDXqdeU15fXldeYINeU15DXk9eV150gKDUg
Vikg16nXnNeVINeX16rXldeaOiDXoNeq15XXoNeZ150g16LXldeR16jXmdedLCDXlNeX16nXntec
INee15LXmdeiINeo16cg157XlNeh16TXpy4g15TXm9eR15wg16DXqdeQ16gg157Xl9eV15HXqCDX
m9ecINeU15bXntefINeV15zXkCDXnteg16rXp9eZ150g15vXnNeV150uPC9kaXY+PC9kaXY+PC9k
aXY+JzsKICBoICs9ICc8ZGl2IGNsYXNzPSJvcHQnICsgKGMgPT09ICdyZWd1bGFyJyA/ICcgb24n
IDogJycpICsgJyIgZGF0YS1jYWJsZT0icmVndWxhciI+PGlucHV0IHR5cGU9InJhZGlvIiBuYW1l
PSJjYWIiJyArIChjID09PSAncmVndWxhcicgPyAnIGNoZWNrZWQnIDogJycpICsgJz48ZGl2Pjxi
Pteo15LXmdecPC9iPjxkaXYgY2xhc3M9InNtIj7Xm9eR15wgVVNCINeo15LXmdecLiDXlNeQ16TX
nNeZ16fXpteZ15Qg16rXkteZ15Mg157XqteZINec15fXkdeoINeV157XqteZINec16DXqtenLCDX
ldeq15bXlNeUINec15HXkyDXqdei16nXmdeqINeQ16og15bXlC48L2Rpdj48L2Rpdj48L2Rpdj4n
OwogIGggKz0gJzxkaXYgY2xhc3M9InJvdyIgc3R5bGU9Im1hcmdpbjoxMHB4IDAgMjJweCI+PGJ1
dHRvbiBpZD0iYkNhYmxlIj7XlNeo16Ug15HXk9eZ16fXqiDXm9eR15w8L2J1dHRvbj48c3BhbiBj
bGFzcz0ibXUgc20iPtee15XXldeT15Ag16nXlNeb15HXnCDXlNeX16rXldeaINeR15DXnteqINee
16LXkdeZ16gg16DXqteV16DXmdedINeR15zXmSA1IFYuPC9zcGFuPjwvZGl2Pic7CiAgaWYgKHN0
LmRlbW8pIHsKICAgIGNvbnN0IHNtID0gc2ltU3RhdGUoKTsKICAgIGggKz0gJzxoMT7XodeZ157X
ldec16bXmdeUICjXntem15Eg15TXk9eS157XlCk8L2gxPjxkaXYgY2xhc3M9Im11IHNtIiBzdHls
ZT0ibWFyZ2luLWJvdHRvbTo4cHgiPteQ15nXnyDXnNeV15fXldeqINeQ157Xmdeq15nXmdedLiDX
lNeb16TXqteV16jXmdedINee15PXnteZ150g15DXqiDXnteUINep15TXmdeT15nXmdedINep15zX
miDXoteV16nXldeqLjwvZGl2PjxkaXYgY2xhc3M9InNpbSI+JyArCiAgICAgICc8YnV0dG9uIGRh
dGEtc2ltPSJ1c2IiIGNsYXNzPSInICsgKHNtLnVzYiA/ICdvbicgOiAnJykgKyAnIiBzdHlsZT0i
Zm9udC1zaXplOjEzcHg7cGFkZGluZzo0cHggMTJweCI+VVNCINep15wg15TXnteZ16fXqNeV16TX
ldefOiAnICsgKHNtLnVzYiA/ICfXnteX15XXkdeoJyA6ICfXnteg15XXqtenJykgKyAnPC9idXR0
b24+JyArCiAgICAgICc8YnV0dG9uIGRhdGEtc2ltPSJzdXBwbHkiIGNsYXNzPSInICsgKHNtLnN1
cHBseSA/ICdvbicgOiAnJykgKyAnIiBzdHlsZT0iZm9udC1zaXplOjEzcHg7cGFkZGluZzo0cHgg
MTJweCI+16HXpNenOiAnICsgKHNtLnN1cHBseSA/ICfXk9eV15zXpycgOiAn15vXkdeV15knKSAr
ICc8L2J1dHRvbj48L2Rpdj4nOwogIH0KICAkKCdzZXRQYWQnKS5pbm5lckhUTUwgPSBoOwogIHdp
cmVTaW0oJCgnc2V0UGFkJykpOwogIGRvY3VtZW50LnF1ZXJ5U2VsZWN0b3JBbGwoJ1tkYXRhLWNh
YmxlXScpLmZvckVhY2goKG8pID0+IG8ub25jbGljayA9IGFzeW5jICgpID0+IHsKICAgIGNvbnN0
IHYgPSBvLmRhdGFzZXQuY2FibGU7IGlmICh2ID09PSBjYWJsZSgpKSByZXR1cm47CiAgICBjb25z
dCByID0gYXdhaXQgc2FmZShhcGkuc2V0U2V0dGluZ3MoeyBjYWJsZTogdiB9KSwgJ9ep157Xmdeo
16og15TXlNeS15PXqNeUJyk7CiAgICBpZiAocikgeyBTLnNldHRpbmdzID0geyAuLi4oUy5zZXR0
aW5ncyB8fCB7fSksIGNhYmxlOiByLmNhYmxlIHx8IHYgfTsgdG9hc3QodiA9PT0gJ2N1dCcgPyAn
15vXkdecINeX16rXldeaOiDXnNeQINem16jXmdeaINec15fXkdeoINeV15zXoNeq16cnIDogJ9eb
15HXnCDXqNeS15nXnDog15TXkNek15zXmden16bXmdeUINeq15LXmdeTINee16rXmSDXnNeX15HX
qCDXldec16DXqtenJyk7IH0KICAgIHJlbmRlclNldHRpbmdzKCk7CiAgfSk7CiAgJCgnYkNhYmxl
Jykub25jbGljayA9ICgpID0+IHsgaWYgKCFTLmJ5SWRbJ3gwMC1jYWJsZS1jaGVjayddKSB7IHRv
YXN0KCfXkdeT15nXp9eqINeU15vXkdecINec15Ag16DXntem15DXlCDXkdeo16nXmdee16og15TX
kdeT15nXp9eV16onLCB0cnVlKTsgcmV0dXJuOyB9IFMuc2VsID0gJ3gwMC1jYWJsZS1jaGVjayc7
IHNob3coJ3Rlc3RzJyk7IH07Cn0KCi8qID09PT09IHRvcCBiYXIgPT09PT0gKi8KZnVuY3Rpb24g
cmVuZGVyVG9wKCkgewogIGNvbnN0IHN0ID0gUy5zdGF0ZSB8fCB7fTsKICBjb25zdCB0ID0gdHhJ
bmZvKCk7IGNvbnN0IHJ4ID0gYm9hcmRCeSgncngnKTsKICBjb25zdCB0cyA9IHQuc3RhIHx8IHt9
OwogIGNvbnN0IHR4T2sgPSAhISh0LmIgPyB0LmIub2sgIT09IGZhbHNlIDogdC5zdGEpOwogIGNv
bnN0IGxrID0gdHMubGluayB8fCAodHMuY2ZnICYmIHRzLmNmZy5saW5rKTsKICBjb25zdCB0eFBh
cnRzID0gW3QuYiA/IHQuYi5uaWNrIHx8IHQuYi5wb3J0IDogJycsIHQuYiAmJiB0LmIubmljayA/
IHQuYi5wb3J0IDogJycsIGxrID8gKExJTktfTkFNRVtsa10gfHwgbGspIDogJycsIGlzTnVtKHRz
LnRlbXBDKSA/IGZtdE51bSh0cy50ZW1wQykgKyAnIMKwQycgOiAnJywgdC52aWFdLmZpbHRlcihC
b29sZWFuKTsKICAkKCdzdFR4JykuaW5uZXJIVE1MID0gJzxzcGFuIGNsYXNzPSJkb3QgJyArICh0
eE9rID8gJ29uJyA6ICcnKSArICciPjwvc3Bhbj4nICsgYmRDaGlwKCd0eCcpICsgJzxzcGFuPicg
KyAodHhQYXJ0cy5sZW5ndGggPyB0eFBhcnRzLm1hcCgoeCkgPT4gJzxiZGk+JyArIGVzYyh4KSAr
ICc8L2JkaT4nKS5qb2luKCcgwrcgJykgOiAn15zXkCDXoNeo15DXlCcpICsgJzwvc3Bhbj4nOwog
IGNvbnN0IHJzID0gKHJ4ICYmIHJ4LnN0YSkgfHwge307CiAgJCgnc3RSeCcpLmlubmVySFRNTCA9
ICc8c3BhbiBjbGFzcz0iZG90ICcgKyAocnggJiYgcngub2sgIT09IGZhbHNlID8gJ29uJyA6ICcn
KSArICciPjwvc3Bhbj4nICsgYmRDaGlwKCdyeCcpICsgJzxzcGFuPicgKwogICAgKHJ4ID8gW3J4
Lm5pY2sgfHwgcngucG9ydCwgcngubmljayA/IHJ4LnBvcnQgOiAnJywgcnMucGVlciA/IChycy5w
ZWVyID09PSAnY29ubmVjdGVkJyA/ICfXnteX15XXkdeoINec157Xmden16jXldek15XXnycgOiBy
cy5wZWVyID09PSAnc2VhcmNoaW5nJyA/ICfXnteX16TXqSDXnteZ16fXqNeV16TXldefJyA6ICfX
kdec15kg157Xmden16jXldek15XXnycpIDogJyddLmZpbHRlcihCb29sZWFuKS5tYXAoKHgpID0+
ICc8YmRpPicgKyBlc2MoeCkgKyAnPC9iZGk+Jykuam9pbignIMK3ICcpIDogJ9ec15Ag157Xl9eV
15HXqCcpICsgJzwvc3Bhbj4nOwogIGNvbnN0IGxvc3MgPSBsb3NzUGN0KHJzKTsKICAkKCdzdExp
bmsnKS5pbm5lckhUTUwgPSByeCAmJiBycy5wZWVyID09PSAnY29ubmVjdGVkJyA/ICfXp9ec15nX
mNeUIDxiZGkgY2xhc3M9Im51bSI+JyArIGZtdE51bShycy5yc3NpKSArICcgZEJtPC9iZGk+IMK3
INeQ15XXkdeT158gPGJkaSBjbGFzcz0ibnVtIj4nICsgZm10TnVtKGxvc3MpICsgJyAlPC9iZGk+
IMK3INen16bXkSA8YmRpIGNsYXNzPSJudW0iPicgKyBmbXROdW0ocnMua2JwcykgKyAnIGticHM8
L2JkaT4nIDogJyc7CiAgbGV0IGRoID0gJyc7CiAgaWYgKHN0LmRlbW8pIHsKICAgIGNvbnN0IHNt
ID0gc2ltU3RhdGUoKTsKICAgIGRoID0gJzxzcGFuIGNsYXNzPSJzaW0iPjxzcGFuIGNsYXNzPSJi
YWRnZSI+15TXk9eS157XlDwvc3Bhbj48c3BhbiBjbGFzcz0ibXUgeHMiPteh15nXnteV15zXpteZ
15Q6PC9zcGFuPjxidXR0b24gZGF0YS1zaW09InVzYiIgY2xhc3M9IicgKyAoc20udXNiID8gJ29u
JyA6ICcnKSArICciPlVTQiDXqdecINeU157Xmden16jXldek15XXnzogJyArIChzbS51c2IgPyAn
157Xl9eV15HXqCcgOiAn157XoNeV16rXpycpICsgJzwvYnV0dG9uPicgKwogICAgICAnPGJ1dHRv
biBkYXRhLXNpbT0ic3VwcGx5IiBjbGFzcz0iJyArIChzbS5zdXBwbHkgPyAnb24nIDogJycpICsg
JyI+16HXpNenOiAnICsgKHNtLnN1cHBseSA/ICfXk9eV15zXpycgOiAn15vXkdeV15knKSArICc8
L2J1dHRvbj48L3NwYW4+JzsKICB9CiAgaWYgKCQoJ3N0RGVtbycpLmlubmVySFRNTCAhPT0gZGgp
IHsgJCgnc3REZW1vJykuaW5uZXJIVE1MID0gZGg7IHdpcmVTaW0oJCgnc3REZW1vJykpOyB9CiAg
JCgndmVyJykudGV4dENvbnRlbnQgPSBzdC52ZXJzaW9uID8gJ3YnICsgc3QudmVyc2lvbiA6ICcn
Owp9Ci8vIGRlbW8gc2ltdWxhdGlvbiBzdGF0ZTogaG9zdCBtYXkgcmVwb3J0IGl0IGFzIHN0YXRl
LnNpbSB7dXNiLHN1cHBseX07IGVsc2UgcmVtZW1iZXIgd2hhdCB3ZSBzZW50CmNvbnN0IFNJTSA9
IHsgdXNiOiB0cnVlLCBzdXBwbHk6IHRydWUgfTsKZnVuY3Rpb24gc2ltU3RhdGUoKSB7IGNvbnN0
IHMgPSBTLnN0YXRlICYmIFMuc3RhdGUuc2ltOyByZXR1cm4gcyAmJiB0eXBlb2YgcyA9PT0gJ29i
amVjdCcgPyB7IHVzYjogISFzLnVzYiwgc3VwcGx5OiAhIXMuc3VwcGx5IH0gOiBTSU07IH0KZnVu
Y3Rpb24gd2lyZVNpbShyb290KSB7CiAgcm9vdC5xdWVyeVNlbGVjdG9yQWxsKCdbZGF0YS1zaW1d
JykuZm9yRWFjaCgoYikgPT4gYi5vbmNsaWNrID0gYXN5bmMgKCkgPT4gewogICAgY29uc3QgayA9
IGIuZGF0YXNldC5zaW07IGNvbnN0IG9uID0gIXNpbVN0YXRlKClba107CiAgICBjb25zdCByID0g
YXdhaXQgc2FmZShrID09PSAndXNiJyA/IGFwaS5kZW1vVXNiKG9uKSA6IGFwaS5kZW1vU3VwcGx5
KG9uKSwgJ9eh15nXnteV15zXpteZ15QnKTsKICAgIGlmIChyKSB7IFNJTVtrXSA9IG9uOyBpZiAo
Uy5zdGF0ZSAmJiBTLnN0YXRlLnNpbSkgUy5zdGF0ZS5zaW1ba10gPSBvbjsgdG9hc3QoayA9PT0g
J3VzYicgPyAob24gPyAnVVNCINep15wg15TXnteZ16fXqNeV16TXldefINeX15XXkdeoICjXodeZ
157Xldec16bXmdeUKScgOiAnVVNCINep15wg15TXnteZ16fXqNeV16TXldefINeg15XXqtenICjX
odeZ157Xldec16bXmdeUKScpIDogKG9uID8gJ9eU16HXpNenINeU15XXk9ec16cgKNeh15nXnteV
15zXpteZ15QpJyA6ICfXlNeh16TXpyDXm9eV15HXlCAo16HXmdee15XXnNem15nXlCknKSk7IH0K
ICAgIHBvbGwoKTsKICB9KTsKfQpjb25zdCBsb3NzSGlzdCA9IHt9OwpmdW5jdGlvbiBsb3NzUGN0
KHN0YSkgewogIGlmICghc3RhKSByZXR1cm4gdW5kZWZpbmVkOwogIGlmIChpc051bShzdGEubG9z
c1BjdCkpIHJldHVybiBzdGEubG9zc1BjdDsKICBjb25zdCByeCA9IHN0YS5yeFBrdHMsIGxvID0g
c3RhLmxvc3RQa3RzOyBpZiAoIWlzTnVtKHJ4KSB8fCAhaXNOdW0obG8pKSByZXR1cm4gdW5kZWZp
bmVkOwogIGNvbnN0IHByZXYgPSBsb3NzSGlzdC5wOyBsb3NzSGlzdC5wID0geyByeCwgbG8gfTsK
ICBpZiAocHJldiAmJiByeCA+PSBwcmV2LnJ4ICYmIGxvID49IHByZXYubG8pIHsgY29uc3QgZCA9
IChyeCAtIHByZXYucngpICsgKGxvIC0gcHJldi5sbyk7IGlmIChkID4gMCkgeyBsb3NzSGlzdC52
ID0gMTAwICogKGxvIC0gcHJldi5sbykgLyBkOyByZXR1cm4gbG9zc0hpc3QudjsgfSByZXR1cm4g
bG9zc0hpc3QudjsgfQogIHJldHVybiByeCArIGxvID4gMCA/IDEwMCAqIGxvIC8gKHJ4ICsgbG8p
IDogMDsKfQoKLyogPT09PT0gdGVzdHMgc2NyZWVuID09PT09ICovCmZ1bmN0aW9uIHJlbmRlclRy
ZWUoKSB7CiAgY29uc3QgZWwgPSAkKCd0cmVlJyk7IGxldCBoID0gJyc7CiAgY29uc3QgYXIgPSBh
Y3RpdmVSdW4oKTsgY29uc3QgYXJUZXN0ID0gYXIgJiYgcGljayhhciwgJ3Rlc3RJZCcsICd0ZXN0
Jyk7CiAgZm9yIChjb25zdCBzdCBvZiBTLmNhdC5zdGFnZXMpIHsKICAgIGNvbnN0IHRzID0gUy5j
YXQudGVzdHMuZmlsdGVyKCh0KSA9PiBTdHJpbmcodC5zdGFnZSkgPT09IFN0cmluZyhzdC5pZCkp
LnNvcnQoKGEsIGIpID0+IChhLm5lZWRzX2dlYXIgPyAxIDogMCkgLSAoYi5uZWVkc19nZWFyID8g
MSA6IDApKTsKICAgIGNvbnN0IGRuID0gdHMuZmlsdGVyKCh0KSA9PiBTLmRvbmVbdC5pZF0pLmxl
bmd0aDsKICAgIGNvbnN0IG9wZW4gPSBTLm9wZW5bc3QuaWRdICE9PSB1bmRlZmluZWQgPyBTLm9w
ZW5bc3QuaWRdIDogKHRzLnNvbWUoKHQpID0+IHQuaWQgPT09IFMuc2VsIHx8IHQuaWQgPT09IGFy
VGVzdCkpOwogICAgaCArPSAnPGRpdiBjbGFzcz0ic3RnIj48ZGl2IGNsYXNzPSJoIiBkYXRhLXN0
PSInICsgZXNjKHN0LmlkKSArICciPicgKyAob3BlbiA/ICfilr4nIDogJ+KWuCcpICsgJyA8Yj4n
ICsgZXNjKHN0Lm5hbWUpICsgJzwvYj4gPHNwYW4gY2xhc3M9Im51bSB4cyI+JyArIGRuICsgJy8n
ICsgdHMubGVuZ3RoICsgJzwvc3Bhbj48L2Rpdj4nOwogICAgaWYgKG9wZW4pIGZvciAoY29uc3Qg
dCBvZiB0cykgewogICAgICBoICs9ICc8ZGl2IGNsYXNzPSJ0aScgKyAoUy5zZWwgPT09IHQuaWQg
PyAnIG9uJyA6ICcnKSArICciIGRhdGEtdD0iJyArIGVzYyh0LmlkKSArICciPjxzcGFuIGNsYXNz
PSJjayI+JyArIChTLmRvbmVbdC5pZF0gPyAn4pyTJyA6ICcnKSArICc8L3NwYW4+PHNwYW4+JyAr
IGJpZGkodC50aXRsZSkgKyAoYXJUZXN0ID09PSB0LmlkID8gJyA8c3BhbiBjbGFzcz0ibXUiPsK3
INeo16U8L3NwYW4+JyA6ICcnKSArICh0Lm5lZWRzX2dlYXIgPyAnIDxzcGFuIGNsYXNzPSJtdSB4
cyIgdGl0bGU9IicgKyBlc2ModC5uZWVkc19nZWFyKSArICciPsK3INeT15XXqNepINem15nXldeT
PC9zcGFuPicgOiAnJykgKyAnPC9zcGFuPjwvZGl2Pic7CiAgICB9CiAgICBoICs9ICc8L2Rpdj4n
OwogIH0KICBlbC5pbm5lckhUTUwgPSBoOwogIGVsLnF1ZXJ5U2VsZWN0b3JBbGwoJy5oJykuZm9y
RWFjaCgoeCkgPT4geC5vbmNsaWNrID0gKCkgPT4geyBjb25zdCBpZCA9IHguZGF0YXNldC5zdDsg
Y29uc3QgdHMgPSBTLmNhdC50ZXN0cy5maWx0ZXIoKHQpID0+IFN0cmluZyh0LnN0YWdlKSA9PT0g
aWQpOyBjb25zdCBjdXIgPSBTLm9wZW5baWRdICE9PSB1bmRlZmluZWQgPyBTLm9wZW5baWRdIDog
dHMuc29tZSgodCkgPT4gdC5pZCA9PT0gUy5zZWwpOyBTLm9wZW5baWRdID0gIWN1cjsgcmVuZGVy
VHJlZSgpOyB9KTsKICBlbC5xdWVyeVNlbGVjdG9yQWxsKCcudGknKS5mb3JFYWNoKCh4KSA9PiB4
Lm9uY2xpY2sgPSAoKSA9PiB7IFMuc2VsID0geC5kYXRhc2V0LnQ7IHJlbmRlclRyZWUoKTsgcmVu
ZGVyRGV0YWlsKCk7IH0pOwp9CmZ1bmN0aW9uIHJ1bnNGb3IodGVzdElkKSB7IHJldHVybiBTLnJ1
bnMuZmlsdGVyKChyKSA9PiByLnRlc3RJZCA9PT0gdGVzdElkKTsgfQpmdW5jdGlvbiBzdGVwQ29s
S2V5KHQsIHJ1bikgeyByZXR1cm4gKHQuc3dlZXAgJiYgdC5zd2VlcC5rZXkpIHx8IChydW4gJiYg
cnVuLnN3ZWVwS2V5KSB8fCBudWxsOyB9CmZ1bmN0aW9uIGNhYmxlKCkgeyByZXR1cm4gKFMuc2V0
dGluZ3MgJiYgUy5zZXR0aW5ncy5jYWJsZSkgfHwgKFMuc3RhdGUgJiYgUy5zdGF0ZS5zZXR0aW5n
cyAmJiBTLnN0YXRlLnNldHRpbmdzLmNhYmxlKSB8fCAnY3V0JzsgfQovLyBVSS1zaWRlIHByZWZs
aWdodCwgbWlycm9ycyB0aGUgaG9zdCdzIChzcGVjICJCZWZvcmUgdGhlIHJ1biIpOyB0aGUgaG9z
dCBzdGlsbCBoYXMgdGhlIGZpbmFsIHdvcmQKZnVuY3Rpb24gcnVuQmxvY2sodCkgewogIGNvbnN0
IGFyID0gYWN0aXZlUnVuKCk7IGlmIChhcikgcmV0dXJuIHBpY2soYXIsICd0ZXN0SWQnLCAndGVz
dCcpID09PSB0LmlkID8gJycgOiAn15HXk9eZ16fXlCDXkNeX16jXqiDXqNem15Qg16LXm9ep15nX
lS4nOwogIGNvbnN0IHJ4ID0gYm9hcmRCeSgncngnKTsgY29uc3Qgc3QgPSBTLnN0YXRlIHx8IHt9
OwogIGlmICghUy5zdGF0ZSkgcmV0dXJuICfXkNeZ158g15fXmdeR15XXqCDXnNeq15XXm9eg15Qu
JzsKICBpZiAoIXJ4KSByZXR1cm4gJ9eU15PXldeg15LXnCDXnNeQINee15fXldeR16guINeX15HX
qCDXkNeV16rXlSDXkS1VU0IgKNec16nXldeg15nXqiAi15zXldeX15XXqiDXldem16jXmdeR15Qi
KS4nOwogIGNvbnN0IGZ3ID0gcnguZncgfHwgKHJ4LnN0YSAmJiByeC5zdGEuZncpOyBpZiAoc3Qu
ZndFeHBlY3RlZCAmJiBmdyAmJiBmdyAhPT0gc3QuZndFeHBlY3RlZCkgcmV0dXJuICfXkteo16HX
qiDXlNeq15XXm9eg15Qg15HXk9eV16DXktecINeZ16nXoNeULiDXpteo15XXkSDXkNeV16rXlSDX
nteX15PXqS4nOwogIGNvbnN0IG1vZGUgPSB0Lm1vZGUgfHwgJ3JhZGlvJzsgY29uc3QgdHggPSBi
b2FyZEJ5KCd0eCcpOwogIGlmICh0LmlkICE9PSAneDAwLWNhYmxlLWNoZWNrJyAmJiAobW9kZSA9
PT0gJ3VzYicgfHwgKG1vZGUgPT09ICdwb3dlcicgJiYgY2FibGUoKSA9PT0gJ2N1dCcpKSAmJiAh
dHgpIHJldHVybiAn15TXnteZ16fXqNeV16TXldefINec15Ag16DXqNeQ15Qg15EtVVNCLiDXlNeT
15zXpyDXkNeqINeU16HXpNenINeV15HXk9eV16cg16nXlNeb15HXnCDXnteX15XXkdeoLic7CiAg
aWYgKG1vZGUgPT09ICdyYWRpbycgJiYgISh0LnByZXAgfHwgW10pLnNvbWUoKGMpID0+IGMud2Fp
dCA9PT0gJ21pY19saW5rJykgJiYgIShyeC5zdGEgJiYgcnguc3RhLnBlZXIgPT09ICdjb25uZWN0
ZWQnKSkgcmV0dXJuICfXlNee15nXp9eo15XXpNeV158g15zXkCDXnteX15XXkdeoINec15PXldeg
15LXnCDXkdeo15PXmdeVLic7CiAgcmV0dXJuICcnOwp9CmZ1bmN0aW9uIHN0ZXBWYWx1ZVRleHQo
dCwgZykgewogIGlmIChnLnZhbHVlID09PSB1bmRlZmluZWQgfHwgZy52YWx1ZSA9PT0gbnVsbCB8
fCBnLnZhbHVlID09PSAnJykgcmV0dXJuICcnOwogIGNvbnN0IGsgPSB0LnN3ZWVwICYmIHQuc3dl
ZXAua2V5OyByZXR1cm4gayA/IGNmZ1ZhbChrLCBnLnZhbHVlKSA6IFN0cmluZyhnLnZhbHVlKSAr
ICh0Lm1hbnVhbF9zd2VlcCAmJiBNQU5VQUxbdC5tYW51YWxfc3dlZXAuZmllbGRdICYmIE1BTlVB
TFt0Lm1hbnVhbF9zd2VlcC5maWVsZF1bMV0gIT09ICfXmNen16HXmCcgPyAnICcgKyBNQU5VQUxb
dC5tYW51YWxfc3dlZXAuZmllbGRdWzFdIDogJycpOwp9CmZ1bmN0aW9uIGd1aWRlS2V5KGFyKSB7
IGNvbnN0IGcgPSBhciAmJiBhci5ndWlkZTsgcmV0dXJuIGcgPyBKU09OLnN0cmluZ2lmeShbcGlj
ayhhciwgJ2lkJywgJ3J1bklkJyksIGcuY2FyZCwgZy5raW5kLCBnLndhaXQsIGcudGV4dCwgZy5l
cnIsIGcuc3RlcCwgZy5yb3VuZF0pIDogJyc7IH0KY29uc3QgRyA9IHsga2V5OiAnJywgcHJldjog
bnVsbCwgb2tVbnRpbDogMCwgb2tUZXh0OiAnJyB9OwoKZnVuY3Rpb24gcmVuZGVyRGV0YWlsKCkg
ewogIGNvbnN0IHQgPSBTLmJ5SWRbUy5zZWxdOyBjb25zdCBlbCA9ICQoJ2RldCcpOwogIGlmICgh
dCkgeyBlbC5pbm5lckhUTUwgPSAnPGRpdiBjbGFzcz0iZW1wdHkiPteR15fXqCDXkdeT15nXp9eU
INee15TXqNep15nXnteULjwvZGl2Pic7IHJldHVybjsgfQogIGNvbnN0IGFyID0gYWN0aXZlUnVu
KCk7IGNvbnN0IHJ1bm5pbmcgPSBhciAmJiBwaWNrKGFyLCAndGVzdElkJywgJ3Rlc3QnKSA9PT0g
dC5pZDsKICBjb25zdCBydW5zID0gcnVuc0Zvcih0LmlkKTsKICBsZXQgcnVuID0gbnVsbDsKICBp
ZiAocnVubmluZykgcnVuID0gcnVucy5maW5kKChyKSA9PiBTdHJpbmcoci5pZCkgPT09IFN0cmlu
ZyhwaWNrKGFyLCAnaWQnLCAncnVuSWQnKSkpIHx8IG51bGw7CiAgZWxzZSB7IGNvbnN0IHdhbnQg
PSBTLnNlbFJ1blt0LmlkXTsgcnVuID0gcnVucy5maW5kKChyKSA9PiByLmlkID09PSB3YW50KSB8
fCBydW5zWzBdIHx8IG51bGw7IH0KICBsZXQgaCA9ICc8ZGl2IGNsYXNzPSJnY2FyZCIgaWQ9Imdj
YXJkIj4nICsgKHJ1bm5pbmcgPyBndWlkZUh0bWwodCwgYXIpIDogYmVmb3JlSHRtbCh0KSkgKyAn
PC9kaXY+JzsKICAvLyBiZWxvdyB0aGUgY2FyZDogcGFzdCBydW5zICsgY29sbGFwc2VkIHJlc3Vs
dHMgKyBkb25lIG1hcmsKICBoICs9ICc8ZGl2IGNsYXNzPSJiZWxvdyByb3cgc20iPic7CiAgaWYg
KCFydW5uaW5nICYmIHJ1bnMubGVuZ3RoKSBoICs9ICc8c3BhbiBjbGFzcz0ibXUiPteo15nXpteU
Ojwvc3Bhbj48c2VsZWN0IGlkPSJydW5TZWwiPicgKyBydW5zLm1hcCgocikgPT4gJzxvcHRpb24g
dmFsdWU9IicgKyBlc2Moci5pZCkgKyAnIicgKyAocnVuICYmIHIuaWQgPT09IHJ1bi5pZCA/ICcg
c2VsZWN0ZWQnIDogJycpICsgJz4nICsgZXNjKGZtdFRpbWUoci50aW1lKSkgKyAoci5ib2FyZCA/
ICcgwrcgJyArIGVzYyhyLmJvYXJkKSA6ICcnKSArICcgwrcgJyArIHIuc3RlcHMubGVuZ3RoICsg
JyDXptei15PXmdedJyArIChyLnN0YXR1cyAmJiByLnN0YXR1cyAhPT0gJ2RvbmUnID8gJyDCtyAn
ICsgZXNjKFNUQVRVU19OQU1FW3Iuc3RhdHVzXSB8fCByLnN0YXR1cykgOiAnJykgKyAnPC9vcHRp
b24+Jykuam9pbignJykgKyAnPC9zZWxlY3Q+JzsKICBoICs9ICc8c3BhbiBzdHlsZT0iZmxleDox
Ij48L3NwYW4+PGxhYmVsIGNsYXNzPSJyb3ciPjxpbnB1dCB0eXBlPSJjaGVja2JveCIgaWQ9ImNE
b25lIicgKyAoUy5kb25lW3QuaWRdID8gJyBjaGVja2VkJyA6ICcnKSArICc+INeh157XnyDXm9eR
15XXpteiPC9sYWJlbD48L2Rpdj4nOwogIGlmIChydW4pIHsKICAgIGNvbnN0IG9wZW4gPSBTLnJl
c09wZW5bdC5pZF0gPyAnIG9wZW4nIDogJyc7CiAgICBoICs9ICc8ZGV0YWlscyBjbGFzcz0icmVz
IiBpZD0icmVzRGV0IicgKyBvcGVuICsgJz48c3VtbWFyeT7XqteV16bXkNeV16og15TXkdeT15nX
p9eUIDxzcGFuIGNsYXNzPSJudW0iPignICsgcnVuLnN0ZXBzLmxlbmd0aCArICcpPC9zcGFuPjwv
c3VtbWFyeT4nOwogICAgaCArPSBydW4uc3RlcHMubGVuZ3RoID8gc3RlcFRhYmxlKHQsIHJ1bikg
OiAnPGRpdiBjbGFzcz0iZW1wdHkiPtei15XXkyDXkNeZ158g16bXoteT15nXnS48L2Rpdj4nOwog
ICAgaCArPSAnPGRpdiBzdHlsZT0ibWFyZ2luLXRvcDoxMHB4Ij48ZGl2IGNsYXNzPSJtdSBzbSI+
15TXoteo15XXqiDXnNeo15nXpteUPC9kaXY+PHRleHRhcmVhIGlkPSJydW5Ob3RlcyIgcm93cz0i
MiIgc3R5bGU9IndpZHRoOjEwMCUiPicgKyBlc2MocnVuLm5vdGVzKSArICc8L3RleHRhcmVhPjwv
ZGl2PjwvZGV0YWlscz4nOwogIH0KICBlbC5pbm5lckhUTUwgPSBoOwogIHdpcmVHdWlkZSh0LCBh
ciwgcnVubmluZyk7CiAgY29uc3QgcnMgPSAkKCdydW5TZWwnKTsgaWYgKHJzKSBycy5vbmNoYW5n
ZSA9ICgpID0+IHsgUy5zZWxSdW5bdC5pZF0gPSBycy52YWx1ZTsgcmVuZGVyRGV0YWlsKCk7IH07
CiAgY29uc3QgcmQgPSAkKCdyZXNEZXQnKTsgaWYgKHJkKSByZC5vbnRvZ2dsZSA9ICgpID0+IHsg
Uy5yZXNPcGVuW3QuaWRdID0gcmQub3BlbjsgfTsKICAkKCdjRG9uZScpLm9uY2hhbmdlID0gYXN5
bmMgKGUpID0+IHsgY29uc3QgdiA9IGUudGFyZ2V0LmNoZWNrZWQ7IGNvbnN0IHIgPSBhd2FpdCBz
YWZlKGFwaS5kb25lKHQuaWQsIHYpLCAn16HXmdee15XXnycpOyBpZiAocikgeyBTLmRvbmVbdC5p
ZF0gPSB2OyByZW5kZXJUcmVlKCk7IH0gZWxzZSBlLnRhcmdldC5jaGVja2VkID0gIXY7IH07CiAg
Y29uc3Qgcm4gPSAkKCdydW5Ob3RlcycpOyBpZiAocm4pIHJuLm9uY2hhbmdlID0gYXN5bmMgKCkg
PT4geyBjb25zdCByID0gYXdhaXQgc2FmZShhcGkuc3RlcChydW4uaWQsIDAsIHsgbm90ZXM6IHJu
LnZhbHVlIH0pLCAn16nXnteZ16jXqiDXlNei16jXldeqJyk7IGlmIChyKSB7IHJ1bi5ub3RlcyA9
IHJuLnZhbHVlOyB0b2FzdCgn15TXlNei16jXldeqINeg16nXnteo15UnKTsgfSB9OwogIHdpcmVT
dGVwVGFibGUoZWwsIHQsIHJ1bik7Cn0KZnVuY3Rpb24gYmVmb3JlSHRtbCh0KSB7CiAgbGV0IGgg
PSAnPGRpdiBjbGFzcz0iZ2hlYWQiPjxoMT4nICsgYmlkaSh0LnRpdGxlKSArICc8L2gxPjxzcGFu
IGNsYXNzPSJtdSB4cyBsdHIiPicgKyBlc2ModC5pZCkgKyAnPC9zcGFuPjwvZGl2Pic7CiAgaCAr
PSAnPGRpdiBjbGFzcz0id2h5IiBzdHlsZT0iZm9udC1zaXplOjE0cHgiPicgKyBndGV4dCh0Lndo
eSkgKyAnPC9kaXY+JzsKICBoICs9ICc8ZGwgY2xhc3M9ImdzZWMiPic7CiAgaWYgKHQubmVlZHNf
Z2VhcikgaCArPSAnPGR0PteT15XXqNepINem15nXldeTPC9kdD48ZGQgY2xhc3M9Indhcm4iPicg
KyBiaWRpKHQubmVlZHNfZ2VhcikgKyAnICjXoteV15Mg15DXmdefINec15ouINeQ16TXqdeoINec
15PXnNeSINei15wg15TXkdeT15nXp9eUINeU15bXlSk8L2RkPic7CiAgaWYgKHQuZ2VhciAmJiB0
LmdlYXIubGVuZ3RoKSBoICs9ICc8ZHQ+16LXnCDXlNep15XXnNeX1588L2R0PjxkZCBjbGFzcz0i
Z2VhciI+JyArIHQuZ2Vhci5tYXAoKGcpID0+ICc8c3Bhbj4nICsgYmlkaShnKSArICc8L3NwYW4+
Jykuam9pbignJykgKyAnPC9kZD4nOwogIGlmICh0Lm1vZGUpIGggKz0gJzxkdD7XkNeZ16TXlCAn
ICsgYmRDaGlwKCd0eCcpICsgJzwvZHQ+PGRkPicgKyBlc2MoTU9ERV9OQU1FW3QubW9kZV0gfHwg
dC5tb2RlKSArICh0Lm1vZGUgPT09ICdwb3dlcicgPyAnIMK3INeb15HXnCA8Yj4nICsgKGNhYmxl
KCkgPT09ICdjdXQnID8gJ9eX16rXldeaJyA6ICfXqNeS15nXnCcpICsgJzwvYj4nIDogJycpICsg
JzwvZGQ+JzsKICBjb25zdCBwcyA9IE9iamVjdC5rZXlzKHQucGFyYW1zIHx8IHt9KTsKICBpZiAo
cHMubGVuZ3RoKSBoICs9ICc8ZHQ+15TXnteX16nXkSDXnteS15PXmdeoPC9kdD48ZGQgY2xhc3M9
ImNoaXBzIiBzdHlsZT0ibWFyZ2luOjAiPicgKyBwcy5tYXAoKGspID0+IGNmZ0NoaXBIdG1sKGss
IHQucGFyYW1zW2tdKSkuam9pbignJykgKyAnPC9kZD4nOwogIGlmICh0LnN3ZWVwKSBoICs9ICc8
ZHQ+157Xqdeg15Qg15HXm9ecINem16LXkzwvZHQ+PGRkPjxzcGFuIGNsYXNzPSJjaGlwIHN3Ij4n
ICsgZXNjKENGR19MQUJFTFt0LnN3ZWVwLmtleV0gfHwgdC5zd2VlcC5rZXkpICsgJzogPGJkaT4n
ICsgZXNjKHQuc3dlZXAudmFsdWVzLm1hcCgodikgPT4gY2ZnVmFsKHQuc3dlZXAua2V5LCB2KSku
am9pbignIOKGkiAnKSkgKyAnPC9iZGk+PC9zcGFuPjwvZGQ+JzsKICBpZiAodC5tYW51YWxfc3dl
ZXApIGggKz0gJzxkdD7XkNeq15Qg157Xqdeg15Q8L2R0PjxkZD48c3BhbiBjbGFzcz0iY2hpcCBz
dyI+JyArIGVzYygoTUFOVUFMW3QubWFudWFsX3N3ZWVwLmZpZWxkXSB8fCBbdC5tYW51YWxfc3dl
ZXAuZmllbGRdKVswXSkgKyAnOiA8YmRpPicgKyBlc2ModC5tYW51YWxfc3dlZXAudmFsdWVzLmpv
aW4oJyDCtyAnKSkgKyAnPC9iZGk+PC9zcGFuPjwvZGQ+JzsKICBpZiAodC5yZXBlYXQgPiAxKSBo
ICs9ICc8ZHQ+15fXlteo15XXqjwvZHQ+PGRkPteb15wg15TXptei15PXmdedIDxiZGkgY2xhc3M9
Im51bSI+JyArIHQucmVwZWF0ICsgJzwvYmRpPiDXpNei157XmdedPC9kZD4nOwogIGNvbnN0IG91
dHMgPSAodC5tYW51YWwgfHwgW10pLmZpbHRlcigobSkgPT4gbSAhPT0gJ25vdGVzJykubWFwKCht
KSA9PiAoTUFOVUFMW21dIHx8IFttXSlbMF0gKyAnICjXkNeq15Qg16jXldep150pJykuY29uY2F0
KCh0Lm1ldHJpY3MgfHwgW10pLm1hcCgobSkgPT4gKE1FVFJJQ1NbbV0gfHwgW21dKVswXSkpOwog
IGlmIChvdXRzLmxlbmd0aCkgaCArPSAnPGR0Ptee15Qg15nXldem15A8L2R0PjxkZD4nICsgb3V0
cy5tYXAoKHgpID0+IGJpZGkoeCkpLmpvaW4oJyDCtyAnKSArICc8L2RkPic7CiAgaCArPSAnPC9k
bD4nOwogIGlmICh0LnNldHVwICYmIHQuc2V0dXAubGVuZ3RoKSBoICs9ICc8ZGV0YWlscyBzdHls
ZT0ibWFyZ2luOi04cHggMCAxNHB4Ij48c3VtbWFyeSBjbGFzcz0ibXUgc20iPteU16HXkdeoINee
15zXkDwvc3VtbWFyeT48b2wgY2xhc3M9InNldHVwIj4nICsgdC5zZXR1cC5tYXAoKHMpID0+ICc8
bGk+JyArIGd0ZXh0KHMpICsgJzwvbGk+Jykuam9pbignJykgKyAnPC9vbD48L2RldGFpbHM+JzsK
ICBjb25zdCB3aHkgPSBydW5CbG9jayh0KTsKICBoICs9ICc8ZGl2IGNsYXNzPSJnYWN0Ij48YnV0
dG9uIGNsYXNzPSJwcmkgZ2JpZyIgaWQ9ImJSdW4iJyArICh3aHkgPyAnIGRpc2FibGVkJyA6ICcn
KSArICc+15TXqteX15w8L2J1dHRvbj4nICsgKHdoeSA/ICc8c3BhbiBjbGFzcz0icmVhc29uIj4n
ICsgZ3RleHQod2h5KSArICc8L3NwYW4+JyA6ICc8c3BhbiBjbGFzcz0ibXUgc20iPicgKyAoKHQu
cHJlcCB8fCBbXSkubGVuZ3RoID8gJ9eU15DXpNec15nXp9em15nXlCDXqteS15nXkyDXnNeaINee
15Qg15zXotep15XXqiwg16bXoteTINeQ15fXqNeZINem16LXky4nIDogJycpICsgJzwvc3Bhbj4n
KSArICc8L2Rpdj4nOwogIHJldHVybiBoOwp9CmZ1bmN0aW9uIGd1aWRlSHRtbCh0LCBhcikgewog
IGNvbnN0IGcgPSBhci5ndWlkZSB8fCB7fTsKICBsZXQgaCA9ICc8ZGl2IGNsYXNzPSJnaGVhZCI+
PGgxPicgKyBiaWRpKHQudGl0bGUpICsgJzwvaDE+PGJ1dHRvbiBjbGFzcz0ic3RvcGJ0biIgaWQ9
ImJTdG9wIj7Xotem15XXqCDXkdeT15nXp9eUPC9idXR0b24+PC9kaXY+JzsKICBjb25zdCBwYXJ0
cyA9IFtdOwogIGlmIChpc051bShnLnN0ZXApICYmIGcuc3RlcCA+IDApIHBhcnRzLnB1c2goJ9em
16LXkyA8YmRpIGNsYXNzPSJudW0iPicgKyBnLnN0ZXAgKyAnPC9iZGk+INee16rXldeaIDxiZGkg
Y2xhc3M9Im51bSI+JyArIChnLnN0ZXBzIHx8ICc/JykgKyAnPC9iZGk+Jyk7CiAgZWxzZSBwYXJ0
cy5wdXNoKCfXlNeb16DXlCcpOwogIGlmIChpc051bShnLnJvdW5kcykgJiYgZy5yb3VuZHMgPiAx
KSBwYXJ0cy5wdXNoKCfXodeR15EgPGJkaSBjbGFzcz0ibnVtIj4nICsgKGcucm91bmQgfHwgMSkg
KyAnPC9iZGk+INee16rXldeaIDxiZGkgY2xhc3M9Im51bSI+JyArIGcucm91bmRzICsgJzwvYmRp
PicpOwogIGNvbnN0IHZ0ID0gc3RlcFZhbHVlVGV4dCh0LCBnKTsgaWYgKHZ0ICYmIGcuc3RlcCA+
IDApIHBhcnRzLnB1c2goJ9ei16jXmiA8YmRpIGNsYXNzPSJudW0iPicgKyBlc2ModnQpICsgJzwv
YmRpPicpOwogIGggKz0gJzxkaXYgY2xhc3M9Imdwcm9nIj4nICsgcGFydHMuam9pbignPHNwYW4g
Y2xhc3M9InNlcCI+wrc8L3NwYW4+JykgKyAnPC9kaXY+JzsKICBjb25zdCBwY3QgPSBpc051bShn
LmNhcmQpICYmIGlzTnVtKGcub2YpICYmIGcub2YgPiAwID8gTWF0aC5taW4oMTAwLCAxMDAgKiAo
Zy5jYXJkIC0gMSkgLyBnLm9mKSA6IDA7CiAgaCArPSAnPGRpdiBjbGFzcz0iZ2JhciI+PGkgc3R5
bGU9IndpZHRoOicgKyBwY3QudG9GaXhlZCgwKSArICclIj48L2k+PC9kaXY+JzsKICBpZiAoIWFy
Lmd1aWRlKSB7IC8vIGhvc3Qgd2l0aG91dCBndWlkZSAodjAuMSkgb3IgYmV0d2VlbiBjYXJkcwog
ICAgaCArPSAnPGRpdiBjbGFzcz0iZ3dhaXQiPjxzcGFuIGNsYXNzPSJzcGluIj48L3NwYW4+JyAr
IGVzYyhQSEFTRV9OQU1FW2FyLnBoYXNlXSB8fCAn16LXldeR15PigKYnKSArICc8L2Rpdj4nOwog
ICAgcmV0dXJuIGg7CiAgfQogIGlmIChHLm9rVW50aWwgPiBEYXRlLm5vdygpKSB7IC8vIOKckyBm
b3IgdGhlIGF1dG8gd2FpdCB0aGF0IGp1c3QgaGFwcGVuZWQKICAgIGggKz0gJzxkaXYgY2xhc3M9
Imd0ZXh0IHNtIiBzdHlsZT0ib3BhY2l0eTouNiI+JyArIGd0ZXh0KEcub2tQcmV2VGV4dCwgZy52
YWx1ZSkgKyAnPC9kaXY+PGRpdiBjbGFzcz0iZ3dhaXQiPjxzcGFuIGNsYXNzPSJva21hcmsiPuKc
kzwvc3Bhbj48c3Bhbj4nICsgZXNjKEcub2tUZXh0KSArICc8L3NwYW4+PC9kaXY+JzsKICAgIHJl
dHVybiBoOwogIH0KICBjb25zdCBiaWcgPSAoZy5raW5kID09PSAnaW5wdXQnIHx8IGcua2luZCA9
PT0gJ2Vycm9yJykgPyAnIHNtJyA6ICcnOwogIGlmIChnLmtpbmQgPT09ICdlcnJvcicpIGggKz0g
JzxkaXYgY2xhc3M9ImdlcnIiPicgKyBndGV4dChnLmVyciB8fCAn157XqdeU15Ug15TXqdeq15HX
qScpICsgJzwvZGl2Pic7CiAgaCArPSAnPGRpdiBjbGFzcz0iZ3RleHQnICsgYmlnICsgJyI+JyAr
IGd0ZXh0KGcudGV4dCwgZy52YWx1ZSkgKyAnPC9kaXY+JzsKICBpZiAoZy5raW5kID09PSAnbmV4
dCcpIGggKz0gJzxkaXYgY2xhc3M9ImdhY3QiPjxidXR0b24gY2xhc3M9InByaSBnYmlnIiBpZD0i
Z05leHQiPteU15HXkDwvYnV0dG9uPjwvZGl2Pic7CiAgZWxzZSBpZiAoZy5raW5kID09PSAnYXV0
bycpIHsKICAgIGlmIChnLm1ldCkgaCArPSAnPGRpdiBjbGFzcz0iZ3dhaXQiPjxzcGFuIGNsYXNz
PSJva21hcmsiPuKckzwvc3Bhbj48c3Bhbj4nICsgZXNjKFdBSVRfRE9ORVtnLndhaXRdIHx8ICfX
kdeV16bXoicpICsgJzwvc3Bhbj48L2Rpdj4nOwogICAgZWxzZSBoICs9ICc8ZGl2IGNsYXNzPSJn
d2FpdCI+PHNwYW4gY2xhc3M9InNwaW4iPjwvc3Bhbj48c3Bhbj4nICsgZXNjKFdBSVRfTkFNRVtn
LndhaXRdIHx8ICfXntee16rXmdef4oCmJykgKyAnPC9zcGFuPjwvZGl2PicgKyAoUy5zdGF0ZSAm
JiBTLnN0YXRlLmRlbW8gJiYgZy53YWl0ICE9PSAnY29uZmlnJyA/ICc8ZGl2IGNsYXNzPSJtdSBz
bSIgc3R5bGU9Im1hcmdpbi10b3A6MTBweCI+15HXlNeT15LXnteUOiDXlNep16rXntepINeR15vX
pNeq15XXqNeZINeU16HXmdee15XXnNem15nXlCDXkdek16Eg15TXotec15nXldefLjwvZGl2Picg
OiAnJyk7CiAgfSBlbHNlIGlmIChnLmtpbmQgPT09ICdjb3VudGRvd24nKSB7CiAgICBoICs9ICc8
ZGl2IGNsYXNzPSJjZCIgaWQ9ImdDZCI+JyArIChpc051bShnLnNlY3NMZWZ0KSA/IE1hdGguY2Vp
bChnLnNlY3NMZWZ0KSA6ICfigKYnKSArICc8c21hbGw+16nXoNeZ15XXqjwvc21hbGw+PC9kaXY+
JzsKICB9IGVsc2UgaWYgKGcua2luZCA9PT0gJ2lucHV0JykgewogICAgaCArPSAnPGRpdiBjbGFz
cz0iZ2Zvcm0iPicgKyAoZy5maWVsZHMgfHwgW10pLm1hcCgoZikgPT4geyBjb25zdCBtID0gTUFO
VUFMW2ZdIHx8IFtmLCAnJ107IGNvbnN0IHR4dCA9IG1bMV0gPT09ICfXmNen16HXmCc7CiAgICAg
IHJldHVybiAnPGxhYmVsPjxzcGFuPicgKyBlc2MobVswXSkgKyAodHh0ID8gJycgOiAnIDxzcGFu
IGNsYXNzPSJ1biI+KDxiZGk+JyArIGVzYyhtWzFdKSArICc8L2JkaT4pPC9zcGFuPicpICsgJzwv
c3Bhbj48aW5wdXQgZGF0YS1nZj0iJyArIGVzYyhmKSArICciJyArICh0eHQgPyAnIHN0eWxlPSJk
aXJlY3Rpb246cnRsO3RleHQtYWxpZ246cmlnaHQiJyA6ICcgaW5wdXRtb2RlPSJkZWNpbWFsIicp
ICsgJz48L2xhYmVsPic7IH0pLmpvaW4oJycpICsgJzwvZGl2Pic7CiAgICBoICs9ICc8ZGl2IGNs
YXNzPSJnYWN0Ij48YnV0dG9uIGNsYXNzPSJwcmkgZ2JpZyIgaWQ9ImdTYXZlIj7Xqdee15XXqCDX
ldeU157XqdeaPC9idXR0b24+PHNwYW4gY2xhc3M9Im11IHNtIiBpZD0iZ0Zvcm1FcnIiPjwvc3Bh
bj48L2Rpdj4nOwogIH0gZWxzZSBpZiAoZy5raW5kID09PSAnZXJyb3InKSB7CiAgICBoICs9ICc8
ZGl2IGNsYXNzPSJnYWN0Ij48YnV0dG9uIGNsYXNzPSJwcmkgZ2JpZyIgaWQ9ImdSZXRyeSI+16DX
odeUINep15XXkTwvYnV0dG9uPjxidXR0b24gaWQ9ImdTa2lwIiBzdHlsZT0icGFkZGluZzo5cHgg
MThweCI+15PXnNeSINei15wg15TXptei15M8L2J1dHRvbj4nICsKICAgICAgKHQuaWQgPT09ICd4
MDAtY2FibGUtY2hlY2snICYmIGNhYmxlKCkgPT09ICdjdXQnID8gJzxidXR0b24gaWQ9ImdSZWd1
bGFyIiBzdHlsZT0icGFkZGluZzo5cHggMThweCI+16LXkdeV16gg15zXm9eR15wg16jXkteZ15w8
L2J1dHRvbj4nIDogJycpICsgJzwvZGl2Pic7CiAgfSBlbHNlIGggKz0gJzxkaXYgY2xhc3M9Imd3
YWl0Ij48c3BhbiBjbGFzcz0ic3BpbiI+PC9zcGFuPtee157XqteZ15/igKY8L2Rpdj4nOwogIHJl
dHVybiBoOwp9CmZ1bmN0aW9uIHdpcmVHdWlkZSh0LCBhciwgcnVubmluZykgewogIGNvbnN0IGJS
ID0gJCgnYlJ1bicpOyBpZiAoYlIpIGJSLm9uY2xpY2sgPSBhc3luYyAoKSA9PiB7IGJSLmRpc2Fi
bGVkID0gdHJ1ZTsgY29uc3QgciA9IGF3YWl0IHNhZmUoYXBpLnJ1bih0LmlkKSwgJ9eU15TXqNem
15QnKTsgaWYgKCFyKSBiUi5kaXNhYmxlZCA9IGZhbHNlOyBwb2xsKCk7IH07CiAgY29uc3QgYlMg
PSAkKCdiU3RvcCcpOyBpZiAoYlMpIGJTLm9uY2xpY2sgPSBhc3luYyAoKSA9PiB7IGlmICghYXdh
aXQgYXNrKCfXnNei16bXldeoINeQ16og15TXkdeT15nXp9eUPyDXnteUINep15vXkdeoINeg157X
k9eTINeg16nXnteoLicsICfXotem15XXqCcsICfXlNee16nXmiDXkdeR15PXmden15QnLCB0cnVl
KSkgcmV0dXJuOyBjb25zdCByID0gYXdhaXQgc2FmZShhcGkuc3RvcCgpLCAn15TXotem15nXqNeU
Jyk7IGlmIChyKSB0b2FzdCgn15TXkdeT15nXp9eUINeg16LXpteo15QnKTsgcG9sbCgpOyB9Owog
IGNvbnN0IG9uZSA9IChpZCwgZm4sIHdoYXQpID0+IHsgY29uc3QgYiA9ICQoaWQpOyBpZiAoYikg
Yi5vbmNsaWNrID0gYXN5bmMgKCkgPT4geyBkb2N1bWVudC5xdWVyeVNlbGVjdG9yQWxsKCcjZ2Nh
cmQgYnV0dG9uJykuZm9yRWFjaCgoeCkgPT4geC5kaXNhYmxlZCA9IHRydWUpOyBjb25zdCByID0g
YXdhaXQgc2FmZShmbigpLCB3aGF0KTsgaWYgKCFyKSBkb2N1bWVudC5xdWVyeVNlbGVjdG9yQWxs
KCcjZ2NhcmQgYnV0dG9uJykuZm9yRWFjaCgoeCkgPT4geC5kaXNhYmxlZCA9IGZhbHNlKTsgcG9s
bCgpOyB9OyB9OwogIG9uZSgnZ05leHQnLCAoKSA9PiBhcGkubmV4dCgpLCAn15TXntei15HXqCcp
OwogIG9uZSgnZ1JldHJ5JywgKCkgPT4gYXBpLnJldHJ5KCksICfXoNeh15Qg16nXldeRJyk7CiAg
b25lKCdnU2tpcCcsICgpID0+IGFwaS5za2lwKCksICfXlNeT15nXnNeV15InKTsKICBjb25zdCBn
ciA9ICQoJ2dSZWd1bGFyJyk7IGlmIChncikgZ3Iub25jbGljayA9IGFzeW5jICgpID0+IHsgY29u
c3QgciA9IGF3YWl0IHNhZmUoYXBpLnNldFNldHRpbmdzKHsgY2FibGU6ICdyZWd1bGFyJyB9KSwg
J9ep15nXoNeV15kg15TXm9eR15wnKTsgaWYgKCFyKSByZXR1cm47IFMuc2V0dGluZ3MgPSB7IC4u
LihTLnNldHRpbmdzIHx8IHt9KSwgY2FibGU6ICdyZWd1bGFyJyB9OyBhd2FpdCBzYWZlKGFwaS5z
dG9wKCksICfXlNei16bXmdeo15QnKTsgdG9hc3QoJ9ei15HXqNeqINec15vXkdecINeo15LXmdec
LiDXlNeQ16TXnNeZ16fXpteZ15Qg16rXkteZ15Mg157XqteZINec15fXkdeoINeV15zXoNeq16cu
Jyk7IHBvbGwoKTsgfTsKICBjb25zdCBncyA9ICQoJ2dTYXZlJyk7IGlmIChncykgewogICAgY29u
c3QgaW5wdXRzID0gWy4uLmRvY3VtZW50LnF1ZXJ5U2VsZWN0b3JBbGwoJ1tkYXRhLWdmXScpXTsK
ICAgIGlmIChpbnB1dHNbMF0pIGlucHV0c1swXS5mb2N1cygpOwogICAgaW5wdXRzLmZvckVhY2go
KGksIGspID0+IGkub25rZXlkb3duID0gKGUpID0+IHsgaWYgKGUua2V5ID09PSAnRW50ZXInKSB7
IGlmIChpbnB1dHNbayArIDFdKSBpbnB1dHNbayArIDFdLmZvY3VzKCk7IGVsc2UgZ3MuY2xpY2so
KTsgfSB9KTsKICAgIGdzLm9uY2xpY2sgPSBhc3luYyAoKSA9PiB7CiAgICAgIGNvbnN0IGYgPSB7
fTsgbGV0IGJhZCA9ICcnOwogICAgICBmb3IgKGNvbnN0IGkgb2YgaW5wdXRzKSB7IGxldCB2ID0g
aS52YWx1ZS50cmltKCkucmVwbGFjZSgnLCcsICcuJyk7IGNvbnN0IHR4dCA9IChNQU5VQUxbaS5k
YXRhc2V0LmdmXSB8fCBbXSlbMV0gPT09ICfXmNen16HXmCc7CiAgICAgICAgaWYgKHYgPT09ICcn
KSB7IGJhZCA9ICfXntec15Ag15DXqiAnICsgKE1BTlVBTFtpLmRhdGFzZXQuZ2ZdIHx8IFtpLmRh
dGFzZXQuZ2ZdKVswXTsgaS5mb2N1cygpOyBicmVhazsgfQogICAgICAgIGlmICghdHh0KSB7IGlm
ICghaXNGaW5pdGUoTnVtYmVyKHYpKSkgeyBiYWQgPSAoTUFOVUFMW2kuZGF0YXNldC5nZl0gfHwg
W2kuZGF0YXNldC5nZl0pWzBdICsgJzog16bXqNeZ15og157Xodek16gnOyBpLmZvY3VzKCk7IGJy
ZWFrOyB9IHYgPSBOdW1iZXIodik7IH0KICAgICAgICBmW2kuZGF0YXNldC5nZl0gPSB2OyB9CiAg
ICAgIGlmIChiYWQpIHsgJCgnZ0Zvcm1FcnInKS50ZXh0Q29udGVudCA9IGJhZDsgJCgnZ0Zvcm1F
cnInKS5jbGFzc05hbWUgPSAncmVhc29uJzsgcmV0dXJuOyB9CiAgICAgIGdzLmRpc2FibGVkID0g
dHJ1ZTsgY29uc3QgciA9IGF3YWl0IHNhZmUoYXBpLm5leHQoZiksICfXlNep157Xmdeo15QnKTsg
aWYgKCFyKSBncy5kaXNhYmxlZCA9IGZhbHNlOyBlbHNlIHRvYXN0KCfXoNep157XqCcpOyBwb2xs
KCk7CiAgICB9OwogIH0KfQpmdW5jdGlvbiB1cGRhdGVDb3VudGRvd24oYXIpIHsKICBjb25zdCBl
bCA9ICQoJ2dDZCcpOyBjb25zdCBnID0gYXIgJiYgYXIuZ3VpZGU7IGlmICghZWwgfHwgIWcgfHwg
IWlzTnVtKGcuc2Vjc0xlZnQpKSByZXR1cm47CiAgZWwuaW5uZXJIVE1MID0gTWF0aC5jZWlsKGcu
c2Vjc0xlZnQpICsgJzxzbWFsbD7Xqdeg15nXldeqPC9zbWFsbD4nOwogIGNvbnN0IGJhciA9IGRv
Y3VtZW50LnF1ZXJ5U2VsZWN0b3IoJyNnY2FyZCAuZ2Jhcj5pJyk7IGlmIChiYXIgJiYgaXNOdW0o
Zy5jYXJkKSAmJiBnLm9mKSBiYXIuc3R5bGUud2lkdGggPSBNYXRoLm1pbigxMDAsIDEwMCAqIChn
LmNhcmQgLSAxKSAvIGcub2YpLnRvRml4ZWQoMCkgKyAnJSc7Cn0KZnVuY3Rpb24gc3RlcFRhYmxl
KHQsIHJ1bikgewogIGNvbnN0IGFyID0gYWN0aXZlUnVuKCk7IGNvbnN0IGN1clN0ZXAgPSBhciAm
JiBwaWNrKGFyLCAnc3RlcCcsICdjdXInKTsKICBjb25zdCBzayA9IHN0ZXBDb2xLZXkodCwgcnVu
KTsKICBjb25zdCBtcyA9IHQubWFudWFsX3N3ZWVwOwogIGNvbnN0IG1hbnVhbCA9ICh0Lm1hbnVh
bCB8fCBbXSkuZmlsdGVyKChtKSA9PiBtICE9PSAncmF0aW5nJyAmJiBtICE9PSAnbm90ZXMnKTsK
ICBjb25zdCBoYXNSYXRpbmcgPSAodC5tYW51YWwgfHwgW10pLmluY2x1ZGVzKCdyYXRpbmcnKSB8
fCBydW4uc3RlcHMuc29tZSgocykgPT4gcy53YXYpOyAvLyBsaXN0ZW5pbmcgc2NvcmUgb25seSB3
aGVyZSB0aGVyZSBpcyBzb21ldGhpbmcgdG8gaGVhcgogIGNvbnN0IGhhc05vdGVzID0gKHQubWFu
dWFsIHx8IFtdKS5pbmNsdWRlcygnbm90ZXMnKSB8fCAhIW1zOwogIGxldCBoID0gJzx0YWJsZSBj
bGFzcz0ic3QiPjx0aGVhZD48dHI+PHRoPiM8L3RoPic7CiAgY29uc3QgaGFzUm91bmQgPSBydW4u
c3RlcHMuc29tZSgocykgPT4gaXNOdW0ocy5yYXcucm91bmQpICYmIHMucmF3LnJvdW5kID4gMSk7
CiAgaWYgKGhhc1JvdW5kKSBoICs9ICc8dGg+16HXkdeRPC90aD4nOwogIGlmIChzaykgaCArPSAn
PHRoPicgKyBlc2MoQ0ZHX0xBQkVMW3NrXSB8fCBzaykgKyAoQ0ZHX1VOSVRbc2tdID8gJzxzcGFu
IGNsYXNzPSJ1Ij4nICsgQ0ZHX1VOSVRbc2tdICsgJzwvc3Bhbj4nIDogJycpICsgJzwvdGg+JzsK
ICAvLyBIZWJyZXcgdW5pdCBsYWJlbHMgd2luIG92ZXIgdGhlIGhvc3QgdW5pdHMgbWFwIChob3N0
IG1hcCBvbmx5IGZvciBtZXRyaWNzIHdlIGRvIG5vdCBrbm93KQogIGZvciAoY29uc3QgbSBvZiB0
Lm1ldHJpY3MpIGggKz0gJzx0aD4nICsgZXNjKChNRVRSSUNTW21dIHx8IFttXSlbMF0pICsgJzxz
cGFuIGNsYXNzPSJ1Ij48YmRpPicgKyBlc2MoKE1FVFJJQ1NbbV0gfHwgW10pWzFdIHx8IFMudW5p
dHNbbV0gfHwgJycpICsgJzwvYmRpPjwvc3Bhbj48L3RoPic7CiAgZm9yIChjb25zdCBtIG9mIG1h
bnVhbCkgaCArPSAnPHRoPicgKyBlc2MoKE1BTlVBTFttXSB8fCBbbV0pWzBdKSArICcg4pyOPHNw
YW4gY2xhc3M9InUiPjxiZGk+JyArIGVzYygoTUFOVUFMW21dIHx8IFsnJywgJyddKVsxXSkgKyAn
PC9iZGk+PC9zcGFuPjwvdGg+JzsKICBpZiAoaGFzUmF0aW5nKSBoICs9ICc8dGg+16nXnteZ16LX
lDxzcGFuIGNsYXNzPSJ1Ij4xLTU8L3NwYW4+PC90aD4nOwogIGlmIChoYXNOb3RlcykgaCArPSAn
PHRoPteU16LXqNeV16og4pyOPC90aD4nOwogIGggKz0gJzwvdHI+PC90aGVhZD48dGJvZHk+JzsK
ICBydW4uc3RlcHMuZm9yRWFjaCgocywgaWR4KSA9PiB7CiAgICBjb25zdCB3YXJuID0gcy5yYXcu
d2FybiB8fCAnJzsKICAgIGggKz0gJzx0cicgKyAoY3VyU3RlcCA9PT0gcy5pICYmIGFyID8gJyBj
bGFzcz0iY3VyIicgOiAnJykgKyAnIGRhdGEtc3RlcD0iJyArIGVzYyhzLmkpICsgJyI+PHRkIGNs
YXNzPSJtdSIgc3R5bGU9IndoaXRlLXNwYWNlOm5vd3JhcCI+JyArIChpZHggKyAxKSArCiAgICAg
IChzLmVyciA/ICc8ZGl2IGNsYXNzPSJ4cyBmbGJhZCIgc3R5bGU9IndoaXRlLXNwYWNlOm5vcm1h
bDttYXgtd2lkdGg6MTgwcHgiPicgKyBiaWRpKHMuZXJyKSArICc8L2Rpdj4nIDogJycpICsgKHdh
cm4gPyAnPGRpdiBjbGFzcz0ieHMgd2FybiIgc3R5bGU9IndoaXRlLXNwYWNlOm5vcm1hbDttYXgt
d2lkdGg6MTgwcHgiPicgKyBiaWRpKHdhcm4pICsgJzwvZGl2PicgOiAnJykgKyAnPC90ZD4nOwog
ICAgaWYgKGhhc1JvdW5kKSBoICs9ICc8dGQgY2xhc3M9Im4iPicgKyBlc2Mocy5yYXcucm91bmQg
fHwgMSkgKyAnPC90ZD4nOwogICAgaWYgKHNrKSBoICs9ICc8dGQgY2xhc3M9Im4iPicgKyBlc2Mo
Y2ZnVmFsKHNrLCBzLnZhbHVlICE9PSB1bmRlZmluZWQgJiYgcy52YWx1ZSAhPT0gbnVsbCA/IHMu
dmFsdWUgOiBzLmNmZ1tza10pKSArICc8L3RkPic7CiAgICBmb3IgKGNvbnN0IG0gb2YgdC5tZXRy
aWNzKSBoICs9IG0gPT09ICdmcicgPyAnPHRkPicgKyBmbXRGcihtZXRyaWNWYWwocy5tZXRyaWNz
LCAnZnInKSkgKyAnPC90ZD4nIDogJzx0ZCBjbGFzcz0ibiI+JyArIGZtdE51bShtZXRyaWNWYWwo
cy5tZXRyaWNzLCBtKSwgbSkgKyAnPC90ZD4nOwogICAgZm9yIChjb25zdCBtIG9mIG1hbnVhbCkg
ewogICAgICBsZXQgdiA9IHMuZmllbGRzW21dOyBpZiAodiA9PT0gdW5kZWZpbmVkIHx8IHYgPT09
IG51bGwpIHYgPSAnJzsKICAgICAgY29uc3QgZGwgPSBtcyAmJiBtcy5maWVsZCA9PT0gbSA/ICcg
bGlzdD0iZGwtJyArIGVzYyhtKSArICciIHBsYWNlaG9sZGVyPSInICsgZXNjKG1zLnZhbHVlc1tp
ZHhdICE9PSB1bmRlZmluZWQgPyBtcy52YWx1ZXNbaWR4XSA6ICcnKSArICciJyA6ICcnOwogICAg
ICBjb25zdCB0eHQgPSBtID09PSAnb2JzdGFjbGUnOwogICAgICBoICs9ICc8dGQ+PGlucHV0IGRh
dGEtZj0iJyArIG0gKyAnIiB2YWx1ZT0iJyArIGVzYyh2KSArICciJyArICh0eHQgPyAnIGNsYXNz
PSJ3IicgOiAnIGlucHV0bW9kZT0iZGVjaW1hbCIgY2xhc3M9Im51bSInKSArIGRsICsgJz48L3Rk
Pic7CiAgICB9CiAgICBpZiAoaGFzUmF0aW5nKSB7CiAgICAgIGNvbnN0IHIgPSBzLmZpZWxkcy5y
YXRpbmc7CiAgICAgIGggKz0gJzx0ZCBzdHlsZT0id2hpdGUtc3BhY2U6bm93cmFwIj4nICsgKHMu
d2F2ID8gJzxidXR0b24gY2xhc3M9InhzIiBkYXRhLXBsYXk9IicgKyBlc2Mocy53YXYpICsgJyIg
dGl0bGU9Iteg15LXnyDXkNeqINeU15TXp9ec15jXlCDXqdecINeU16bXoteTIj7ilrYg16DXktef
PC9idXR0b24+ICcgOiAnJykgKwogICAgICAgICc8c2VsZWN0IGRhdGEtZj0icmF0aW5nIj48b3B0
aW9uIHZhbHVlPSIiPjwvb3B0aW9uPicgKyBbMSwgMiwgMywgNCwgNV0ubWFwKChuKSA9PiAnPG9w
dGlvbicgKyAoU3RyaW5nKHIpID09PSBTdHJpbmcobikgPyAnIHNlbGVjdGVkJyA6ICcnKSArICc+
JyArIG4gKyAnPC9vcHRpb24+Jykuam9pbignJykgKyAnPC9zZWxlY3Q+PC90ZD4nOwogICAgfQog
ICAgaWYgKGhhc05vdGVzKSB7CiAgICAgIGxldCB2ID0gcy5maWVsZHMubm90ZXM7IGlmICh2ID09
IG51bGwpIHYgPSAnJzsKICAgICAgY29uc3QgZGwgPSBtcyAmJiBtcy5maWVsZCA9PT0gJ25vdGVz
JyA/ICcgbGlzdD0iZGwtbm90ZXMiIHBsYWNlaG9sZGVyPSInICsgZXNjKG1zLnZhbHVlc1tpZHhd
ICE9PSB1bmRlZmluZWQgPyBtcy52YWx1ZXNbaWR4XSA6ICcnKSArICciJyA6ICcnOwogICAgICBo
ICs9ICc8dGQ+PGlucHV0IGNsYXNzPSJ3IiBkYXRhLWY9Im5vdGVzIiB2YWx1ZT0iJyArIGVzYyh2
KSArICciJyArIGRsICsgJz48L3RkPic7CiAgICB9CiAgICBoICs9ICc8L3RyPic7CiAgfSk7CiAg
aCArPSAnPC90Ym9keT48L3RhYmxlPic7CiAgaWYgKG1zKSBoICs9ICc8ZGF0YWxpc3QgaWQ9ImRs
LScgKyBlc2MobXMuZmllbGQpICsgJyI+JyArIG1zLnZhbHVlcy5tYXAoKHYpID0+ICc8b3B0aW9u
IHZhbHVlPSInICsgZXNjKHYpICsgJyI+Jykuam9pbignJykgKyAnPC9kYXRhbGlzdD4nOwogIHJl
dHVybiBoOwp9CmZ1bmN0aW9uIHdpcmVTdGVwVGFibGUoZWwsIHQsIHJ1bikgewogIGlmICghcnVu
KSByZXR1cm47CiAgZWwucXVlcnlTZWxlY3RvckFsbCgndGFibGUuc3QgdHJbZGF0YS1zdGVwXScp
LmZvckVhY2goKHRyKSA9PiB7CiAgICBjb25zdCBzdGVwID0gdHIuZGF0YXNldC5zdGVwOyBjb25z
dCBzdGVwTiA9IGlzRmluaXRlKE51bWJlcihzdGVwKSkgPyBOdW1iZXIoc3RlcCkgOiBzdGVwOwog
ICAgdHIucXVlcnlTZWxlY3RvckFsbCgnW2RhdGEtZl0nKS5mb3JFYWNoKChpbnApID0+IHsKICAg
ICAgY29uc3Qgc2F2ZSA9IGFzeW5jICgpID0+IHsKICAgICAgICBjb25zdCBmID0gaW5wLmRhdGFz
ZXQuZjsgbGV0IHYgPSBpbnAudmFsdWUudHJpbSgpOwogICAgICAgIGlmIChpbnAucGxhY2Vob2xk
ZXIgJiYgdiA9PT0gJycgJiYgZG9jdW1lbnQuYWN0aXZlRWxlbWVudCAhPT0gaW5wKSByZXR1cm47
CiAgICAgICAgaWYgKHYgIT09ICcnICYmIGYgIT09ICdub3RlcycgJiYgZiAhPT0gJ29ic3RhY2xl
JyAmJiBpc0Zpbml0ZShOdW1iZXIodikpKSB2ID0gTnVtYmVyKHYpOwogICAgICAgIGNvbnN0IHMg
PSBydW4uc3RlcHMuZmluZCgoeCkgPT4gU3RyaW5nKHguaSkgPT09IFN0cmluZyhzdGVwKSk7IGlm
IChzKSBzLmZpZWxkc1tmXSA9IHY7CiAgICAgICAgY29uc3Qgb2sgPSBhd2FpdCBzYWZlKGFwaS5z
dGVwKHJ1bi5pZCwgc3RlcE4sIHsgW2ZdOiB2IH0pLCAn16nXnteZ16jXlCcpOwogICAgICAgIGlm
IChvaykgeyBpbnAuc3R5bGUuYm9yZGVyQ29sb3IgPSAndmFyKC0tb2spJzsgc2V0VGltZW91dCgo
KSA9PiBpbnAuc3R5bGUuYm9yZGVyQ29sb3IgPSAnJywgODAwKTsgfQogICAgICB9OwogICAgICBp
bnAuYWRkRXZlbnRMaXN0ZW5lcignY2hhbmdlJywgc2F2ZSk7CiAgICAgIGlmIChpbnAudGFnTmFt
ZSA9PT0gJ0lOUFVUJyAmJiBpbnAucGxhY2Vob2xkZXIpIGlucC5hZGRFdmVudExpc3RlbmVyKCdk
YmxjbGljaycsICgpID0+IHsgaWYgKCFpbnAudmFsdWUpIHsgaW5wLnZhbHVlID0gaW5wLnBsYWNl
aG9sZGVyOyBzYXZlKCk7IH0gfSk7CiAgICB9KTsKICAgIHRyLnF1ZXJ5U2VsZWN0b3JBbGwoJ1tk
YXRhLXBsYXldJykuZm9yRWFjaCgoYikgPT4gYi5vbmNsaWNrID0gKCkgPT4geyBjb25zdCBwID0g
JCgncGxheWVyJyk7IHAuc3JjID0gYXBpLndhdlVybChiLmRhdGFzZXQucGxheS5pbmRleE9mKCcv
JykgPCAwID8gcnVuLmlkICsgJy8nICsgYi5kYXRhc2V0LnBsYXkgOiBiLmRhdGFzZXQucGxheSk7
IHAucGxheSgpLmNhdGNoKChlKSA9PiB0b2FzdCgn15TXoNeS15nXoNeUINeg15vXqdec15Q6ICcg
KyBlLm1lc3NhZ2UsIHRydWUpKTsgfSk7CiAgfSk7Cn0KCi8qID09PT09IGJvYXJkcyBzY3JlZW4g
PT09PT0gKi8KbGV0IGZsYXNoTG9nT3BlbiA9IHt9OwpmdW5jdGlvbiBmbGFzaEJ1c3koKSB7IGNv
bnN0IGZsID0gUy5zdGF0ZSAmJiBTLnN0YXRlLmZsYXNoOyBjb25zdCBhID0gQXJyYXkuaXNBcnJh
eShmbCkgPyBmbCA6IGZsID8gW2ZsXSA6IFtdOyByZXR1cm4gYS5zb21lKChmKSA9PiBmICYmICFm
LmRvbmUpOyB9CmZ1bmN0aW9uIHJlbmRlckJvYXJkcygpIHsKICBjb25zdCBzdCA9IFMuc3RhdGUg
fHwge307IGNvbnN0IGJzID0gYm9hcmRzKCk7CiAgY29uc3QgZXhwID0gc3QuZndFeHBlY3RlZDsK
ICBjb25zdCBtaXNtID0gYnMuZmlsdGVyKChiKSA9PiAoYi5mdyB8fCAoYi5zdGEgJiYgYi5zdGEu
ZncpKSAmJiBleHAgJiYgKGIuZncgfHwgYi5zdGEuZncpICE9PSBleHApOwogICQoJ2Z3QmFubmVy
JykuaW5uZXJIVE1MID0gbWlzbS5sZW5ndGggPyAnPGRpdiBjbGFzcz0iYmFubmVyIj7Xkteo16HX
qiDXlNeq15XXm9eg15Qg15HXnNeV15cg16nXldeg15Qg157Xkteo16HXqiDXlNeQ16TXnNeZ16fX
pteZ15QgKDxiZGk+JyArIGVzYyhleHApICsgJzwvYmRpPik6ICcgKyBtaXNtLm1hcCgoYikgPT4g
KGJkQ2hpcChiLnJvbGUgfHwgKGIuc3RhICYmIGIuc3RhLnJvbGUpKSB8fCAnJykgKyAnIDxiZGk+
JyArIGVzYyhiLm5pY2sgfHwgYi5wb3J0KSArICc8L2JkaT4nKS5qb2luKCcsICcpICsgJy4g16bX
qNeV15Eg157Xl9eT16kg15HXkNeV16rXlSDXqtek16fXmdeTLjwvZGl2PicgOiAnJzsKICBjb25z
dCBmbCA9IHN0LmZsYXNoIHx8IG51bGw7CiAgY29uc3QgZmxhc2hlcyA9IEFycmF5LmlzQXJyYXko
ZmwpID8gZmwgOiBmbCA/IFtmbF0gOiBbXTsKICBjb25zdCBoYXNSeCA9ICEhYm9hcmRCeSgncngn
KSwgaGFzVHggPSAhIWJvYXJkQnkoJ3R4Jyk7CiAgLy8gVTU6IGZpcnN0IHJ1biAvIG1pc3Npbmcg
Ym9hcmRzOiB0aHJlZSBudW1iZXJlZCBzdGVwcwogICQoJ2ZpcnN0UnVuJykuaW5uZXJIVE1MID0g
IWhhc1J4ID8gJzxoMSBzdHlsZT0ibWFyZ2luLWJvdHRvbTo0cHgiPicgKyAn16nXnNeV16nXlCDX
ptei15PXmdedINeb15PXmSDXnNeU16rXl9eZ15wnICsgJzwvaDE+PG9sIGNsYXNzPSJzdGVwczMi
PicgKwogICAgJzxsaT48c3Bhbj7Xl9eR16gg15DXqiAnICsgYmRDaGlwKCdyeCcpICsgJyAoPGJk
aT5YSUFPIEVTUDMyLVMzPC9iZGk+INeU16jXkteZ15wsINee15PXkden15Qg15vXl9eV15zXlCkg
15EtVVNCLiDXlNeV15Ag15nXldek15nXoiDXm9eQ158g15vXnNeV15cuJyArIChoYXNSeCA/ICcg
PHNwYW4gY2xhc3M9ImZsb2siPuKckzwvc3Bhbj4nIDogJycpICsgJzwvc3Bhbj48L2xpPicgKwog
ICAgJzxsaT48c3Bhbj7XnNeX16Ug15DXptec15UgPGI+16bXqNeV15Eg15vXk9eV16DXktecPC9i
PiDXldeX15vXlCDXnC3inJMuJyArIChoYXNSeCA/ICcgPHNwYW4gY2xhc3M9ImZsb2siPuKckzwv
c3Bhbj4nIDogJycpICsgJzwvc3Bhbj48L2xpPicgKwogICAgJzxsaT48c3Bhbj7Xl9eR16gg15DX
qiAnICsgYmRDaGlwKCd0eCcpICsgJyAoPGJkaT5YSUFPIEVTUDMyLVMzIFNlbnNlPC9iZGk+LCDX
nteT15HXp9eUINeQ15PXldee15QpINeV15zXl9elIDxiPtem16jXldeRINeb157Xmden16jXldek
15XXnzwvYj4uJyArIChoYXNUeCA/ICcgPHNwYW4gY2xhc3M9ImZsb2siPuKckzwvc3Bhbj4nIDog
JycpICsgJzwvc3Bhbj48L2xpPjwvb2w+JyA6ICcnOwogIGlmICghYnMubGVuZ3RoKSB7ICQoJ2Nh
cmRzJykuaW5uZXJIVE1MID0gJzxkaXYgY2xhc3M9ImVtcHR5Ij7XoteV15Mg15zXkCDXoNee16bX
kCDXkNejINec15XXly4g15vXkdecIFVTQiDXotedINeg16rXldeg15nXnSAo15zXkCDXm9eR15wg
15jXoteZ16DXlCDXkdec15HXkykuPC9kaXY+JzsgcmV0dXJuOyB9CiAgY29uc3QgZWRpdGluZyA9
IGRvY3VtZW50LmFjdGl2ZUVsZW1lbnQgJiYgZG9jdW1lbnQuYWN0aXZlRWxlbWVudC5kYXRhc2V0
ICYmIGRvY3VtZW50LmFjdGl2ZUVsZW1lbnQuZGF0YXNldC5uaWNrOwogIGlmIChlZGl0aW5nKSBy
ZXR1cm47CiAgY29uc3QgYnVzeSA9IGZsYXNoQnVzeSgpOwogIGxldCBoID0gJyc7CiAgZm9yIChj
b25zdCBiIG9mIGJzKSB7CiAgICBjb25zdCBzdGEgPSBiLnN0YSB8fCB7fTsKICAgIGNvbnN0IHJv
bGUgPSBiLnJvbGUgfHwgc3RhLnJvbGUgfHwgJyc7CiAgICBjb25zdCBmdyA9IGIuZncgfHwgc3Rh
LmZ3IHx8ICcnOwogICAgY29uc3Qga25vd24gPSAhIShmdyB8fCByb2xlKTsKICAgIGNvbnN0IG1v
ZGVsID0gYi5tb2RlbCA9PT0gJ1MzIFNlbnNlJyA/ICc8YmRpPlhJQU8gRVNQMzItUzMgU2Vuc2U8
L2JkaT4nIDogYi5tb2RlbCA9PT0gJ1MzJyA/ICc8YmRpPlhJQU8gRVNQMzItUzM8L2JkaT4nIDog
JzxiZGk+RVNQMzI8L2JkaT4gJyArIChrbm93biA/ICcnIDogJzxzcGFuIGNsYXNzPSJtdSI+15HX
nNeZINeU16rXldeb16DXlCDXqdec16DXlTwvc3Bhbj4nKTsKICAgIGNvbnN0IGYgPSBmbGFzaGVz
LmZpbmQoKHgpID0+IHggJiYgeC5wb3J0ID09PSBiLnBvcnQpOwogICAgaCArPSAnPGRpdiBjbGFz
cz0iY2FyZCcgKyAoa25vd24gPyAnJyA6ICcgdW5rJykgKyAnIj48ZGl2IGNsYXNzPSJ0Ij48c3Bh
biBjbGFzcz0iZG90ICcgKyAoYi5vayA9PT0gZmFsc2UgPyAnJyA6IGtub3duID8gJ29uJyA6ICd3
YScpICsgJyI+PC9zcGFuPicgKyAoYmRDaGlwKHJvbGUpIHx8ICc8c3BhbiBjbGFzcz0ibXUiPtec
15XXlyDXl9eT16k8L3NwYW4+JykgKyAnPHNwYW4gY2xhc3M9Imx0ciBtdSI+JyArIGVzYyhiLnBv
cnQpICsgJzwvc3Bhbj4gwrcgJyArIG1vZGVsICsgJzwvZGl2Pic7CiAgICBoICs9ICc8ZGl2IGNs
YXNzPSJtZXRhIj5NQUMgPHNwYW4gY2xhc3M9Imx0ciI+JyArIGVzYyhiLm1hYyB8fCBzdGEubWFj
IHx8ICfigJQnKSArICc8L3NwYW4+IMK3INeS16jXodeUIDxzcGFuIGNsYXNzPSJsdHIiPicgKyBl
c2MoZncgfHwgJ+KAlCcpICsgJzwvc3Bhbj4nICsKICAgICAgKHN0YS5saW5rIHx8IChzdGEuY2Zn
ICYmIHN0YS5jZmcubGluaykgPyAnIMK3IDxiZGk+JyArIGVzYyhMSU5LX05BTUVbc3RhLmxpbmsg
fHwgc3RhLmNmZy5saW5rXSB8fCAnJykgKyAnPC9iZGk+JyA6ICcnKSArIChpc051bShzdGEudGVt
cEMpID8gJyDCtyA8c3BhbiBjbGFzcz0ibnVtIj4nICsgZm10TnVtKHN0YS50ZW1wQykgKyAnIMKw
Qzwvc3Bhbj4nIDogJycpICsgJzwvZGl2Pic7CiAgICBoICs9ICc8ZGl2IGNsYXNzPSJyb3cgc20i
Pteb15nXoNeV15kgPGlucHV0IGRhdGEtbmljaz0iJyArIGVzYyhiLm1hYyB8fCAnJykgKyAnIiB2
YWx1ZT0iJyArIGVzYyhiLm5pY2sgfHwgJycpICsgJyIgc3R5bGU9IndpZHRoOjE0MHB4IicgKyAo
Yi5tYWMgPyAnJyA6ICcgZGlzYWJsZWQnKSArICc+PC9kaXY+JzsKICAgIGNvbnN0IGRpcyA9IGJ1
c3kgPyAnIGRpc2FibGVkIHRpdGxlPSLXpteo15nXkdeUINeo16bXlCInIDogJyc7CiAgICBoICs9
ICc8ZGl2IGNsYXNzPSJyb3ciIHN0eWxlPSJtYXJnaW4tdG9wOjhweCI+PGJ1dHRvbiBkYXRhLWZs
PSJyeCIgZGF0YS1wb3J0PSInICsgZXNjKGIucG9ydCkgKyAnIicgKyAocm9sZSA9PT0gJ3J4JyA/
ICcgY2xhc3M9InByaSInIDogJycpICsgZGlzICsgJz7Xpteo15XXkSDXm9eT15XXoNeS15w8L2J1
dHRvbj48YnV0dG9uIGRhdGEtZmw9InR4IiBkYXRhLXBvcnQ9IicgKyBlc2MoYi5wb3J0KSArICci
JyArIChyb2xlID09PSAndHgnID8gJyBjbGFzcz0icHJpIicgOiAnJykgKyBkaXMgKyAnPtem16jX
ldeRINeb157Xmden16jXldek15XXnzwvYnV0dG9uPicgKwogICAgICAoa25vd24gPyAnPGJ1dHRv
biBkYXRhLXN3PSInICsgKHJvbGUgPT09ICd0eCcgPyAncngnIDogJ3R4JykgKyAnIiBkYXRhLXBv
cnQ9IicgKyBlc2MoYi5wb3J0KSArICciJyArIGRpcyArICc+15TXl9ec16Mg16rXpNen15nXkzwv
YnV0dG9uPicgOiAnJykgKyAnPC9kaXY+JzsKICAgIGlmIChmKSB7CiAgICAgIGNvbnN0IHBjdCA9
IGlzTnVtKGYucGN0KSA/IGYucGN0IDogMDsgY29uc3QgbG9nID0gQXJyYXkuaXNBcnJheShmLmxv
ZykgPyBmLmxvZy5qb2luKCdcbicpIDogKGYubG9nIHx8ICcnKTsKICAgICAgY29uc3QgcmVzID0g
Zi5kb25lID8gKGYub2sgPyAnPHNwYW4gY2xhc3M9ImZsb2siPuKckyDXlNem16jXmdeR15Qg15TX
ptec15nXl9eULiDXlNec15XXlyDXlNeV15Ag16LXm9ep15nXlSAnICsgYmRDaGlwKGYucm9sZSkg
KyAnPC9zcGFuPicgOiAnPHNwYW4gY2xhc3M9ImZsYmFkIj7inJcg15TXpteo15nXkdeUINeg15vX
qdec15Q6ICcgKyBiaWRpKGYuZXJyIHx8ICfXqdeS15nXkNeUINec15Ag15nXk9eV16LXlCcpICsg
Jzwvc3Bhbj4nKSA6ICc8c3Bhbj7XpteV16jXkeKApjwvc3Bhbj48c3BhbiBjbGFzcz0ibnVtIj4n
ICsgcGN0LnRvRml4ZWQoMCkgKyAnJTwvc3Bhbj48ZGl2IGNsYXNzPSJwcm9nIj48aSBzdHlsZT0i
d2lkdGg6JyArIHBjdCArICclIj48L2k+PC9kaXY+JzsKICAgICAgaCArPSAnPGRpdiBjbGFzcz0i
cm93IHNtIiBzdHlsZT0ibWFyZ2luLXRvcDo4cHgiPicgKyByZXMgKyAnPGEgZGF0YS1sb2c9Iicg
KyBlc2MoYi5wb3J0KSArICciPtec15XXkiAnICsgKGZsYXNoTG9nT3BlbltiLnBvcnRdID8gJ+KW
vicgOiAn4peCJykgKyAnPC9hPjwvZGl2Pic7CiAgICAgIGlmIChmbGFzaExvZ09wZW5bYi5wb3J0
XSkgaCArPSAnPHByZSBjbGFzcz0ibG9nIj4nICsgZXNjKGxvZykgKyAnPC9wcmU+JzsKICAgIH0K
ICAgIGNvbnN0IGxnID0gYi5sb2cgfHwgW107CiAgICBpZiAobGcubGVuZ3RoKSBoICs9ICc8ZGV0
YWlscyBzdHlsZT0ibWFyZ2luLXRvcDo2cHgiPjxzdW1tYXJ5IGNsYXNzPSJtdSBzbSI+15TXldeT
16LXldeqINee15TXnNeV15cgKCcgKyBsZy5sZW5ndGggKyAnKTwvc3VtbWFyeT48cHJlIGNsYXNz
PSJsb2ciPicgKyBlc2MobGcubWFwKCh4KSA9PiB0eXBlb2YgeCA9PT0gJ3N0cmluZycgPyB4IDog
SlNPTi5zdHJpbmdpZnkoeCkpLmpvaW4oJ1xuJykpICsgJzwvcHJlPjwvZGV0YWlscz4nOwogICAg
aCArPSAnPC9kaXY+JzsKICB9CiAgY29uc3Qgb3BlbkRldCA9IFsuLi5kb2N1bWVudC5xdWVyeVNl
bGVjdG9yQWxsKCcjY2FyZHMgZGV0YWlscycpXS5tYXAoKGQsIGkpID0+IGQub3BlbiA/IGkgOiAt
MSkuZmlsdGVyKChpKSA9PiBpID49IDApOwogICQoJ2NhcmRzJykuaW5uZXJIVE1MID0gaDsKICBk
b2N1bWVudC5xdWVyeVNlbGVjdG9yQWxsKCcjY2FyZHMgZGV0YWlscycpLmZvckVhY2goKGQsIGkp
ID0+IHsgaWYgKG9wZW5EZXQuaW5jbHVkZXMoaSkpIGQub3BlbiA9IHRydWU7IH0pOwogIGRvY3Vt
ZW50LnF1ZXJ5U2VsZWN0b3JBbGwoJ1tkYXRhLW5pY2tdJykuZm9yRWFjaCgoaSkgPT4gaS5vbmNo
YW5nZSA9IGFzeW5jICgpID0+IHsgY29uc3QgciA9IGF3YWl0IHNhZmUoYXBpLm5pY2soaS5kYXRh
c2V0Lm5pY2ssIGkudmFsdWUudHJpbSgpKSwgJ9ep157Xmdeo16og15TXm9eZ16DXldeZJyk7IGlm
IChyKSB0b2FzdCgn15TXm9eZ16DXldeZINeg16nXnteoJyk7IHBvbGwoKTsgfSk7CiAgZG9jdW1l
bnQucXVlcnlTZWxlY3RvckFsbCgnW2RhdGEtZmxdJykuZm9yRWFjaCgoeCkgPT4geC5vbmNsaWNr
ID0gYXN5bmMgKCkgPT4gewogICAgaWYgKCFhd2FpdCBhc2soJ9ec16bXqNeV15Eg15DXqiA8YmRp
PicgKyBlc2MoeC5kYXRhc2V0LnBvcnQpICsgJzwvYmRpPiDXmycgKyBiZENoaXAoeC5kYXRhc2V0
LmZsKSArICc/INeW15Qg15zXlden15cg15HXoteo15og15PXp9eULicsICfXpteo15XXkScsICfX
kdeZ15jXldecJykpIHJldHVybjsKICAgIGRvY3VtZW50LnF1ZXJ5U2VsZWN0b3JBbGwoJ1tkYXRh
LWZsXSxbZGF0YS1zd10nKS5mb3JFYWNoKChiKSA9PiBiLmRpc2FibGVkID0gdHJ1ZSk7CiAgICBm
bGFzaExvZ09wZW5beC5kYXRhc2V0LnBvcnRdID0gZmFsc2U7CiAgICBjb25zdCByID0gYXdhaXQg
c2FmZShhcGkuZmxhc2goeC5kYXRhc2V0LnBvcnQsIHguZGF0YXNldC5mbCksICfXlNem16jXmdeR
15QnKTsKICAgIGlmICghcikgZG9jdW1lbnQucXVlcnlTZWxlY3RvckFsbCgnW2RhdGEtZmxdLFtk
YXRhLXN3XScpLmZvckVhY2goKGIpID0+IGIuZGlzYWJsZWQgPSBmYWxzZSk7CiAgICBwb2xsKCk7
CiAgfSk7CiAgZG9jdW1lbnQucXVlcnlTZWxlY3RvckFsbCgnW2RhdGEtc3ddJykuZm9yRWFjaCgo
eCkgPT4geC5vbmNsaWNrID0gYXN5bmMgKCkgPT4gewogICAgaWYgKCFhd2FpdCBhc2soJ9ec15TX
l9ec15nXoyDXkNeqINeU16rXpNen15nXkyDXqdecIDxiZGk+JyArIGVzYyh4LmRhdGFzZXQucG9y
dCkgKyAnPC9iZGk+INecJyArIGJkQ2hpcCh4LmRhdGFzZXQuc3cpICsgJz8g15TXnNeV15cg15nX
kNeq15fXnC4nLCAn15TXl9ec16MnLCAn15HXmdeY15XXnCcpKSByZXR1cm47CiAgICBjb25zdCBv
ayA9IGF3YWl0IHNhZmUoYXBpLmNtZCh4LmRhdGFzZXQucG9ydCwgJ3JvbGUgJyArIHguZGF0YXNl
dC5zdyksICfXlNeX15zXpNeqINeU16rXpNen15nXkycpICYmIGF3YWl0IHNhZmUoYXBpLmNtZCh4
LmRhdGFzZXQucG9ydCwgJ3NhdmUnKSwgJ9eU16nXnteZ16jXlCcpICYmIGF3YWl0IHNhZmUoYXBp
LmNtZCh4LmRhdGFzZXQucG9ydCwgJ3JlYm9vdCcpLCAn15TXkNeq15fXldecJyk7CiAgICBpZiAo
b2spIHRvYXN0KCfXlNeq16TXp9eZ15Mg15TXldeX15zXoywg15TXnNeV15cg157XkNeq15fXnCcp
OyBwb2xsKCk7CiAgfSk7CiAgZG9jdW1lbnQucXVlcnlTZWxlY3RvckFsbCgnW2RhdGEtbG9nXScp
LmZvckVhY2goKHgpID0+IHgub25jbGljayA9ICgpID0+IHsgZmxhc2hMb2dPcGVuW3guZGF0YXNl
dC5sb2ddID0gIWZsYXNoTG9nT3Blblt4LmRhdGFzZXQubG9nXTsgcmVuZGVyQm9hcmRzKCk7IH0p
Owp9Ci8qID09PT09IGxpdmUgc2NyZWVuID09PT09ICovCmNvbnN0IGhpc3QgPSB7IHJzc2k6IFtd
LCBsb3NzOiBbXSwga2JwczogW10gfTsgLy8gW3RNcywgdl0KZnVuY3Rpb24gcHVzaEhpc3QoKSB7
CiAgY29uc3QgcnggPSBib2FyZEJ5KCdyeCcpOyBjb25zdCBycyA9IHJ4ICYmIHJ4LnN0YTsgaWYg
KCFycykgcmV0dXJuOwogIGNvbnN0IG5vdyA9IERhdGUubm93KCk7CiAgY29uc3QgYWRkID0gKGss
IHYpID0+IHsgaWYgKGlzTnVtKHYpKSB7IGhpc3Rba10ucHVzaChbbm93LCB2XSk7IHdoaWxlICho
aXN0W2tdLmxlbmd0aCAmJiBub3cgLSBoaXN0W2tdWzBdWzBdID4gNjAwMDApIGhpc3Rba10uc2hp
ZnQoKTsgfSB9OwogIGFkZCgncnNzaScsIHJzLnJzc2kpOyBhZGQoJ2xvc3MnLCBTLmxhc3RMb3Nz
KTsgYWRkKCdrYnBzJywgcnMua2Jwcyk7Cn0KZnVuY3Rpb24gbGl2ZUNmZ05vdygpIHsgY29uc3Qg
dCA9IHR4SW5mbygpOyByZXR1cm4gKHQuc3RhICYmIHQuc3RhLmNmZykgfHwge307IH0KZnVuY3Rp
b24gcmVuZGVyTGl2ZUNmZygpIHsKICBjb25zdCBjZmcgPSBsaXZlQ2ZnTm93KCk7CiAgaWYgKGRv
Y3VtZW50LmFjdGl2ZUVsZW1lbnQgJiYgZG9jdW1lbnQuYWN0aXZlRWxlbWVudC5kYXRhc2V0ICYm
IGRvY3VtZW50LmFjdGl2ZUVsZW1lbnQuZGF0YXNldC5jaykgcmV0dXJuOwogIGxldCBoID0gJyc7
CiAgZm9yIChjb25zdCBrIG9mIE9iamVjdC5rZXlzKENGRykpIHsKICAgIGNvbnN0IGN1ciA9IGNm
Z1trXTsKICAgIGNvbnN0IHZhbHMgPSBDRkdba10uc2xpY2UoKTsgaWYgKGN1ciAhPT0gdW5kZWZp
bmVkICYmICF2YWxzLm1hcChTdHJpbmcpLmluY2x1ZGVzKFN0cmluZyhjdXIpKSkgdmFscy5wdXNo
KGN1cik7CiAgICBoICs9ICc8bGFiZWw+JyArIGVzYyhDRkdfTEFCRUxba10gfHwgaykgKyAnPHNl
bGVjdCBkYXRhLWNrPSInICsgayArICciPicgKyAoY3VyID09PSB1bmRlZmluZWQgPyAnPG9wdGlv
biB2YWx1ZT0iIj7igJQ8L29wdGlvbj4nIDogJycpICsKICAgICAgdmFscy5tYXAoKHYpID0+ICc8
b3B0aW9uIHZhbHVlPSInICsgZXNjKHYpICsgJyInICsgKFN0cmluZyh2KSA9PT0gU3RyaW5nKGN1
cikgPyAnIHNlbGVjdGVkJyA6ICcnKSArICc+JyArIGVzYyhjZmdWYWwoaywgdikpICsgJzwvb3B0
aW9uPicpLmpvaW4oJycpICsgJzwvc2VsZWN0PjwvbGFiZWw+JzsKICB9CiAgJCgnbGl2ZUNmZycp
LmlubmVySFRNTCA9IGg7CiAgZG9jdW1lbnQucXVlcnlTZWxlY3RvckFsbCgnW2RhdGEtY2tdJyku
Zm9yRWFjaCgocykgPT4gcy5vbmNoYW5nZSA9IGFzeW5jICgpID0+IHsKICAgIGNvbnN0IGsgPSBz
LmRhdGFzZXQuY2ssIHYgPSBzLnZhbHVlOwogICAgY29uc3Qgd2FybiA9IExJVkVfV0FSTltrXSAm
JiBMSVZFX1dBUk5ba10odik7CiAgICBpZiAod2FybiAmJiAhYXdhaXQgYXNrKHdhcm4sICfXqdec
15cnLCAn15HXmdeY15XXnCcpKSB7IHJlbmRlckxpdmVDZmcoKTsgcmV0dXJuOyB9CiAgICBzZW5k
Q2ZnKGssIHYpOwogIH0pOwogIGNvbnN0IHQgPSB0eEluZm8oKTsgY29uc3QgcnggPSBib2FyZEJ5
KCdyeCcpOwogIGNvbnN0IGxpbmsgPSBjZmcubGluayB8fCAodC5zdGEgJiYgdC5zdGEubGluayk7
CiAgJCgnbGl2ZVZpYScpLmlubmVySFRNTCA9IChsaW5rICYmIGxpbmsgIT09ICd1c2InICYmIHJ4
KSA/ICfXlNeS15PXqNeV16og16DXqdec15fXldeqINecJyArIGJkQ2hpcCgndHgnKSArICcg15PX
qNeaICcgKyBiZENoaXAoJ3J4JykgKyAnLicgOiB0LmIgPyAn15TXkteT16jXldeqINeg16nXnNeX
15XXqiDXmdep15nXqNeV16og15wnICsgYmRDaGlwKCd0eCcpICsgJyDXkS1VU0IuJyA6IGJkQ2hp
cCgndHgnKSArICcg15zXkCDXoNeo15DXlC4g15DXmdefINec15DXnyDXnNep15zXldeXLic7CiAg
JCgnbGl2ZVdhcm4nKS5pbm5lckhUTUwgPSBjZmcuc2xlZXAgJiYgY2ZnLnNsZWVwICE9PSAnbm9u
ZScgPyAn16nXmdedINec15E6ICcgKyBiZENoaXAoJ3R4JykgKyAnINeR157XpteRICcgKyBlc2Mo
Y2ZnVmFsKCdzbGVlcCcsIGNmZy5zbGVlcCkpICsgJy4g15HXltee158g15TXqdeZ16DXlCDXkNeZ
158g15DXldeT15nXlSDXldeQ15nXnyDXp9ep16guJyA6IGNmZy5yYWRpbyA9PT0gMCB8fCBjZmcu
cmFkaW8gPT09ICcwJyA/ICfXqdeZ150g15zXkTog15TXqNeT15nXlSDXqdecICcgKyBiZENoaXAo
J3R4JykgKyAnINeb15HXldeZLicgOiAnJzsKfQpjb25zdCBMSVZFX1dBUk4gPSB7CiAgc2xlZXA6
ICh2KSA9PiB2ICE9PSAnbm9uZScgPyAn15TXnteZ16fXqNeV16TXldefINeZ15nXm9eg16Eg15wn
ICsgZXNjKGNmZ1ZhbCgnc2xlZXAnLCB2KSkgKyAnLiDXkdeW157XnyDXlNeW15Qg15DXmdefINeQ
15XXk9eZ15Ug15XXkNeZ158g16fXqdeoLCDXldeU15XXkCDXmdeq16LXldeo16gg15zXkdeTLicg
OiAnJywKICBsaW5rOiAodikgPT4gJ9eU15fXnNek16og15TXp9eZ16nXldeoINecLTxiZGk+JyAr
IGVzYyhMSU5LX05BTUVbdl0gfHwgdikgKyAnPC9iZGk+INee16DXqten16og15DXqiDXlNen16nX
qCDXnNeb157XlCDXqdeg15nXldeqLiDXkNedINeU157Xmden16jXldek15XXnyDXnNeQINeX15XX
lteoINeq15XXmiAyMCDXqdeg15nXldeqINeU15XXkCDXl9eV15bXqCDXnNeR15Mg15zXlNeS15PX
qNeUINeU16fXldeT157Xqi4nLAogIHJhZGlvOiAodikgPT4gU3RyaW5nKHYpID09PSAnMCcgPyAn
15vXmdeR15XXmSDXlNeo15PXmdeVINee16DXqtenINeQ16og15TXnteZ16fXqNeV16TXldefINee
15TXk9eV16DXktecLiDXkNedINeU15XXkCDXnNeQINee15fXldeR16gg15EtVVNCLCDXqtem15jX
qNeaINec15fXkdeoINeQ15XXqteVINeb15PXmSDXnNeU15PXnNeZ16cg16nXldeRLicgOiAnJywK
ICBjaDogKCkgPT4gJ9ep15nXoNeV15kg16LXqNeV16Ug157XoNeq16cg15DXqiDXlNen16nXqCDX
nNeb157XlCDXqdeg15nXldeqLicsIGJsZV9waHk6ICgpID0+ICfXqdeZ16DXldeZINen16bXkSBC
TEUg157XoNeq16cg15DXqiDXlNen16nXqCDXnNeb157XlCDXqdeg15nXldeqLicKfTsKYXN5bmMg
ZnVuY3Rpb24gc2VuZENmZyhrLCB2KSB7CiAgY29uc3QgdCA9IHR4SW5mbygpOyBjb25zdCByeCA9
IGJvYXJkQnkoJ3J4Jyk7IGNvbnN0IGNmZyA9IGxpdmVDZmdOb3coKTsKICBjb25zdCBsaW5rID0g
Y2ZnLmxpbmsgfHwgKHQuc3RhICYmIHQuc3RhLmxpbmspIHx8ICd1c2InOwogIGNvbnN0IHZpYVJ4
ID0gcnggJiYgKGxpbmsgIT09ICd1c2InIHx8ICF0LmIpOwogIGNvbnN0IHdoYXQgPSAn16nXnNeZ
15fXqiAnICsgKENGR19MQUJFTFtrXSB8fCBrKTsKICB0cnkgewogICAgaWYgKHZpYVJ4KSB7CiAg
ICAgIGF3YWl0IGFwaS5jbWQocngucG9ydCwgJ3R4IHNldCAnICsgayArICcgJyArIHYpOyBhd2Fp
dCBhcGkuY21kKHJ4LnBvcnQsICd0eCBhcHBseScpOwogICAgICBpZiAoayA9PT0gJ2xpbmsnIHx8
IGsgPT09ICdjaCcgfHwgayA9PT0gJ2JsZV9waHknKSB7IC8vIGNvb3JkaW5hdGVkIHN3aXRjaDog
bWljIGZpcnN0LCB0aGVuIHRoZSBkb25nbGUgZm9sbG93cwogICAgICAgIGF3YWl0IG5ldyBQcm9t
aXNlKChyKSA9PiBzZXRUaW1lb3V0KHIsIDgwMCkpOwogICAgICAgIGF3YWl0IGFwaS5jbWQocngu
cG9ydCwgJ3NldCAnICsgayArICcgJyArIHYpOyBhd2FpdCBhcGkuY21kKHJ4LnBvcnQsICdhcHBs
eScpOwogICAgICB9CiAgICB9IGVsc2UgaWYgKHQuYikgewogICAgICBhd2FpdCBhcGkuY21kKHQu
Yi5wb3J0LCAnc2V0ICcgKyBrICsgJyAnICsgdik7IGF3YWl0IGFwaS5jbWQodC5iLnBvcnQsICdh
cHBseScpOwogICAgICBpZiAocnggJiYgKGsgPT09ICdsaW5rJyB8fCBrID09PSAnY2gnIHx8IGsg
PT09ICdibGVfcGh5JykpIHsgYXdhaXQgYXBpLmNtZChyeC5wb3J0LCAnc2V0ICcgKyBrICsgJyAn
ICsgdik7IGF3YWl0IGFwaS5jbWQocngucG9ydCwgJ2FwcGx5Jyk7IH0KICAgIH0gZWxzZSB7IHRv
YXN0KCfXlNee15nXp9eo15XXpNeV158g15zXkCDXoNeo15DXlC4g15DXmdefINec15DXnyDXnNep
15zXldeXLicsIHRydWUpOyByZXR1cm47IH0KICB9IGNhdGNoIChlKSB7IHRvYXN0KHdoYXQgKyAn
INeg15vXqdec15Q6ICcgKyBlLm1lc3NhZ2UsIHRydWUpOyByZXR1cm47IH0KICB0b2FzdCgoQ0ZH
X0xBQkVMW2tdIHx8IGspICsgJzogJyArIGNmZ1ZhbChrLCB2KSArICcg16DXqdec15cuINeU16LX
qNeaINec157Xotec15Qg15nXqtei15PXm9efINeb16nXlNee15nXp9eo15XXpNeV158g15nXkNep
16guJyk7Cn0KZnVuY3Rpb24gbGl2ZVN0KCkgeyByZXR1cm4gKFMuc3RhdGUgJiYgUy5zdGF0ZS5s
aXZlKSB8fCB7fTsgfQpmdW5jdGlvbiByZW5kZXJMaXZlU3RhdHMoKSB7CiAgY29uc3QgcnggPSBi
b2FyZEJ5KCdyeCcpOyBjb25zdCBycyA9IChyeCAmJiByeC5zdGEpIHx8IHt9OyBjb25zdCB0cyA9
IHR4SW5mbygpLnN0YSB8fCB7fTsKICBjb25zdCBpdGVtcyA9IFtbJ9ei15XXptee16og16fXnNeZ
15jXlCcsIHJzLnJzc2ksICdkQm0nXSwgWyfXkNeV15HXk9efJywgUy5sYXN0TG9zcywgJyUnXSwg
WyfXp9em15EnLCBycy5rYnBzLCAna2JwcyddLCBbJ9eo15nXpteV15MnLCBycy5qaXR0ZXJNcywg
J21zJ10sIFsn15bXntefINeU15zXldeaLdeX15bXldeoJywgcnMucnR0TXMsICdtcyddLAogICAg
WyfXqNee15QnLCBpc051bShMLnJtcykgPyBMLnJtcyA6IGxpdmVTdCgpLmxldmVsRGIsICdkQkZT
J10sIFsn16nXmdeQJywgaXNOdW0oTC5wZWFrKSA/IEwucGVhayA6IGxpdmVTdCgpLnBlYWtEYiwg
J2RCRlMnXSwgWyfXmNee16RcJyDXnteZ16fXqNeV16TXldefJywgdHMudGVtcEMsICfCsEMnXSwg
WyfXqdei15XXnyDXntei15HXkycsIHRzLmNwdU1oeiwgJ01IeiddLCBbJ9eW15nXm9eo15XXnyDX
pNeg15XXmScsIGlzTnVtKHRzLmhlYXApID8gKHRzLmhlYXAgPiA0MDk2ID8gdHMuaGVhcCAvIDEw
MjQgOiB0cy5oZWFwKSA6IHVuZGVmaW5lZCwgJ0tCJ11dOwogICQoJ2xpdmVTdGF0cycpLmlubmVy
SFRNTCA9IGl0ZW1zLm1hcCgoeCkgPT4gJzxkaXYgY2xhc3M9InN0YXQiPjxkaXYgY2xhc3M9InYi
PicgKyBmbXROdW0oeFsxXSkgKyAnIDxzcGFuIGNsYXNzPSJ4cyBtdSI+JyArIHhbMl0gKyAnPC9z
cGFuPjwvZGl2PjxkaXYgY2xhc3M9ImsiPicgKyB4WzBdICsgJzwvZGl2PjwvZGl2PicpLmpvaW4o
JycpOwogICQoJ2J0blJlYycpLnRleHRDb250ZW50ID0gKFMuc3RhdGUgJiYgUy5zdGF0ZS5saXZl
ICYmIFMuc3RhdGUubGl2ZS5yZWMpID8gJ+KPuSDXotem15XXqCDXlNen15zXmNeUJyA6ICfij7og
15TXp9ec15ggV0FWJzsKfQpmdW5jdGlvbiBzaXplQ2FudmFzKGMpIHsKICBjb25zdCBkcHIgPSB3
aW5kb3cuZGV2aWNlUGl4ZWxSYXRpbyB8fCAxOyBjb25zdCB3ID0gYy5jbGllbnRXaWR0aCB8fCAz
MDA7IGNvbnN0IGggPSBwYXJzZUludChjLmdldEF0dHJpYnV0ZSgnaGVpZ2h0JyksIDEwKTsKICBp
ZiAoYy53aWR0aCAhPT0gTWF0aC5yb3VuZCh3ICogZHByKSkgeyBjLndpZHRoID0gTWF0aC5yb3Vu
ZCh3ICogZHByKTsgYy5zdHlsZS5oZWlnaHQgPSBoICsgJ3B4JzsgfQogIGMuX2ggPSBoOyBjb25z
dCBnID0gYy5nZXRDb250ZXh0KCcyZCcpOyBnLnNldFRyYW5zZm9ybShjLndpZHRoIC8gdywgMCwg
MCwgYy53aWR0aCAvIHcsIDAsIDApOyBnLmRpcmVjdGlvbiA9ICdsdHInOyByZXR1cm4gW2csIHcs
IGhdOwp9CmZ1bmN0aW9uIGRyYXdTZXJpZXMoYywgcHRzLCB1bml0KSB7CiAgY29uc3QgW2csIHcs
IGhdID0gc2l6ZUNhbnZhcyhjKTsgZy5jbGVhclJlY3QoMCwgMCwgdywgaCk7CiAgY29uc3Qgbm93
ID0gRGF0ZS5ub3coKTsgY29uc3QgTDAgPSAzNCwgUjAgPSA2LCBUMCA9IDgsIEIwID0gMTY7CiAg
Zy5mb250ID0gJzEwcHggc3lzdGVtLXVpJzsgZy5maWxsU3R5bGUgPSAnIzZjN2I5MCc7IGcuc3Ry
b2tlU3R5bGUgPSAnIzFlMjkzYSc7IGcubGluZVdpZHRoID0gMTsKICBpZiAoIXB0cy5sZW5ndGgp
IHsgZy5maWxsVGV4dCgn15DXmdefINeg16rXldeg15nXnScsIHcgLyAyIC0gMjAsIGggLyAyKTsg
cmV0dXJuOyB9CiAgbGV0IGxvID0gTWF0aC5taW4oLi4ucHRzLm1hcCgocCkgPT4gcFsxXSkpLCBo
aSA9IE1hdGgubWF4KC4uLnB0cy5tYXAoKHApID0+IHBbMV0pKTsKICBpZiAoaGkgLSBsbyA8IDEp
IHsgaGkgKz0gMC41OyBsbyAtPSAwLjU7IH0KICBjb25zdCBub25uZWcgPSBsbyA+PSAwOyBjb25z
dCBwYWQgPSAoaGkgLSBsbykgKiAwLjE7IGxvIC09IHBhZDsgaGkgKz0gcGFkOyBpZiAobm9ubmVn
ICYmIGxvIDwgMCkgbG8gPSAwOwogIGNvbnN0IFggPSAodCkgPT4gTDAgKyAodyAtIEwwIC0gUjAp
ICogKDEgLSAobm93IC0gdCkgLyA2MDAwMCksIFkgPSAodikgPT4gVDAgKyAoaCAtIFQwIC0gQjAp
ICogKDEgLSAodiAtIGxvKSAvIChoaSAtIGxvKSk7CiAgZy50ZXh0QWxpZ24gPSAncmlnaHQnOwog
IGZvciAobGV0IGkgPSAwOyBpIDw9IDM7IGkrKykgeyBjb25zdCB2ID0gbG8gKyAoaGkgLSBsbykg
KiBpIC8gMzsgY29uc3QgeSA9IFkodik7IGcuYmVnaW5QYXRoKCk7IGcubW92ZVRvKEwwLCB5KTsg
Zy5saW5lVG8odyAtIFIwLCB5KTsgZy5zdHJva2UoKTsgZy5maWxsVGV4dChmbXROdW0odikucmVw
bGFjZSgn4oiSJywgJy0nKSwgTDAgLSA0LCB5ICsgMyk7IH0KICBnLnRleHRBbGlnbiA9ICdjZW50
ZXInOyBmb3IgKGNvbnN0IHMgb2YgWzYwLCAzMCwgMF0pIGcuZmlsbFRleHQocyA/ICctJyArIHMg
KyAncycgOiAnMCcsIFgobm93IC0gcyAqIDEwMDApLCBoIC0gMyk7CiAgZy5zdHJva2VTdHlsZSA9
IFNFUklFU1swXTsgZy5saW5lV2lkdGggPSAxLjU7IGcuYmVnaW5QYXRoKCk7CiAgcHRzLmZvckVh
Y2goKHAsIGkpID0+IGkgPyBnLmxpbmVUbyhYKHBbMF0pLCBZKHBbMV0pKSA6IGcubW92ZVRvKFgo
cFswXSksIFkocFsxXSkpKTsgZy5zdHJva2UoKTsKICBnLnRleHRBbGlnbiA9ICdsZWZ0JzsgZy5m
aWxsU3R5bGUgPSAnI2NmZDhlMyc7IGcuZmlsbFRleHQoZm10TnVtKHB0c1twdHMubGVuZ3RoIC0g
MV1bMV0pLnJlcGxhY2UoJ+KIkicsICctJykgKyAnICcgKyB1bml0LCBMMCArIDQsIFQwICsgOCk7
Cn0KY29uc3QgTCA9IHsgYnVmOiBuZXcgRmxvYXQzMkFycmF5KDApLCByYXRlOiAxNjAwMCwgc2lu
Y2U6IDAsIHJtczogdW5kZWZpbmVkLCBwZWFrOiB1bmRlZmluZWQsIGxpc3RlbjogZmFsc2UsIGFj
OiBudWxsLCB0OiAwLCBidXN5OiBmYWxzZSB9OwpmdW5jdGlvbiBwY21Gcm9tQW55KHgpIHsKICBp
ZiAoIXgpIHJldHVybiBudWxsOwogIGlmIChBcnJheS5pc0FycmF5KHgpKSByZXR1cm4gSW50MTZB
cnJheS5mcm9tKHgpOwogIGlmICh0eXBlb2YgeCA9PT0gJ3N0cmluZycpIHsgY29uc3QgYiA9IGF0
b2IoeCk7IGNvbnN0IG4gPSBiLmxlbmd0aCA+PiAxOyBjb25zdCBhID0gbmV3IEludDE2QXJyYXko
bik7IGZvciAobGV0IGkgPSAwOyBpIDwgbjsgaSsrKSB7IGNvbnN0IHYgPSBiLmNoYXJDb2RlQXQo
MiAqIGkpIHwgKGIuY2hhckNvZGVBdCgyICogaSArIDEpIDw8IDgpOyBhW2ldID0gdiA+IDMyNzY3
ID8gdiAtIDY1NTM2IDogdjsgfSByZXR1cm4gYTsgfQogIHJldHVybiBudWxsOwp9CmFzeW5jIGZ1
bmN0aW9uIHB1bGxQY20oKSB7CiAgaWYgKEwuYnVzeSkgcmV0dXJuOyBMLmJ1c3kgPSB0cnVlOwog
IHRyeSB7CiAgICBjb25zdCByID0gYXdhaXQgYXBpLmxpdmVQY20oTC5zaW5jZSk7CiAgICBpZiAo
IXIpIHJldHVybjsKICAgIGNvbnN0IG54ID0gcGljayhyLCAnbmV4dCcsICdzZXEnLCAnc2luY2Un
LCAnbicpOyBpZiAobnggIT09IHVuZGVmaW5lZCkgTC5zaW5jZSA9IG54OwogICAgaWYgKGlzTnVt
KHIucmF0ZSkpIEwucmF0ZSA9IHIucmF0ZTsKICAgIGxldCBjaHVua3MgPSByLmNodW5rcyB8fCBy
LnBjbSB8fCByLmRhdGEgfHwgci5zYW1wbGVzIHx8IFtdOwogICAgaWYgKCFBcnJheS5pc0FycmF5
KGNodW5rcykgfHwgKGNodW5rcy5sZW5ndGggJiYgdHlwZW9mIGNodW5rc1swXSA9PT0gJ251bWJl
cicpKSBjaHVua3MgPSBbY2h1bmtzXTsKICAgIGZvciAoY29uc3QgYyBvZiBjaHVua3MpIHsKICAg
ICAgY29uc3QgYSA9IHBjbUZyb21BbnkoYyAmJiB0eXBlb2YgYyA9PT0gJ29iamVjdCcgJiYgIUFy
cmF5LmlzQXJyYXkoYykgPyBwaWNrKGMsICdwY20nLCAnZGF0YScsICdiNjQnLCAnc2FtcGxlcycp
IDogYyk7CiAgICAgIGlmIChjICYmIGlzTnVtKGMucmF0ZSkpIEwucmF0ZSA9IGMucmF0ZTsKICAg
ICAgaWYgKCFhIHx8ICFhLmxlbmd0aCkgY29udGludWU7CiAgICAgIGNvbnN0IGYgPSBuZXcgRmxv
YXQzMkFycmF5KGEubGVuZ3RoKTsgZm9yIChsZXQgaSA9IDA7IGkgPCBhLmxlbmd0aDsgaSsrKSBm
W2ldID0gYVtpXSAvIDMyNzY4OwogICAgICBjb25zdCBrZWVwID0gTWF0aC5taW4oTC5yYXRlICog
MiwgTC5idWYubGVuZ3RoICsgZi5sZW5ndGgpOyBjb25zdCBuYiA9IG5ldyBGbG9hdDMyQXJyYXko
a2VlcCk7CiAgICAgIGNvbnN0IG9sZCA9IEwuYnVmLnN1YmFycmF5KE1hdGgubWF4KDAsIEwuYnVm
Lmxlbmd0aCAtIChrZWVwIC0gZi5sZW5ndGgpKSk7IG5iLnNldChvbGQsIDApOyBuYi5zZXQoZi5z
dWJhcnJheShNYXRoLm1heCgwLCBmLmxlbmd0aCAtIGtlZXApKSwgb2xkLmxlbmd0aCk7IEwuYnVm
ID0gbmI7CiAgICAgIGlmIChMLmxpc3RlbikgcGxheUNodW5rKGYpOwogICAgICBsZXQgcyA9IDAs
IHAgPSAwOyBmb3IgKGNvbnN0IHYgb2YgZikgeyBzICs9IHYgKiB2OyBjb25zdCBhdiA9IE1hdGgu
YWJzKHYpOyBpZiAoYXYgPiBwKSBwID0gYXY7IH0KICAgICAgTC5ybXMgPSAxMCAqIE1hdGgubG9n
MTAocyAvIGYubGVuZ3RoICsgMWUtMTIpOyBMLnBlYWsgPSAyMCAqIE1hdGgubG9nMTAocCArIDFl
LTkpOwogICAgfQogIH0gY2F0Y2ggKGUpIHsgLyogaG9zdCBtYXkgbm90IHN0cmVhbSB5ZXQgKi8g
fSBmaW5hbGx5IHsgTC5idXN5ID0gZmFsc2U7IH0KfQpmdW5jdGlvbiBwbGF5Q2h1bmsoZikgewog
IGlmICghTC5hYykgcmV0dXJuOwogIGNvbnN0IGIgPSBMLmFjLmNyZWF0ZUJ1ZmZlcigxLCBmLmxl
bmd0aCwgTC5yYXRlKTsgYi5jb3B5VG9DaGFubmVsKGYsIDApOwogIGNvbnN0IHMgPSBMLmFjLmNy
ZWF0ZUJ1ZmZlclNvdXJjZSgpOyBzLmJ1ZmZlciA9IGI7IHMuY29ubmVjdChMLmFjLmRlc3RpbmF0
aW9uKTsKICBjb25zdCBub3cgPSBMLmFjLmN1cnJlbnRUaW1lOyBpZiAoTC50IDwgbm93ICsgMC4w
NSB8fCBMLnQgPiBub3cgKyAxLjApIEwudCA9IG5vdyArIDAuMTU7CiAgcy5zdGFydChMLnQpOyBM
LnQgKz0gYi5kdXJhdGlvbjsKfQpmdW5jdGlvbiBkcmF3V2F2ZSgpIHsKICBjb25zdCBjID0gJCgn
Y3ZXYXZlJyk7IGNvbnN0IFtnLCB3LCBoXSA9IHNpemVDYW52YXMoYyk7IGcuY2xlYXJSZWN0KDAs
IDAsIHcsIGgpOwogIGNvbnN0IHZ1ID0gNDY7IGNvbnN0IFcgPSB3IC0gdnUgLSA4OwogIGcuc3Ry
b2tlU3R5bGUgPSAnIzFlMjkzYSc7IGcuYmVnaW5QYXRoKCk7IGcubW92ZVRvKDAsIGggLyAyKTsg
Zy5saW5lVG8oVywgaCAvIDIpOyBnLnN0cm9rZSgpOwogIGNvbnN0IG4gPSBNYXRoLm1pbihMLmJ1
Zi5sZW5ndGgsIE1hdGgucm91bmQoTC5yYXRlICogMC4wOCkpOyBjb25zdCBhID0gTC5idWYuc3Vi
YXJyYXkoTC5idWYubGVuZ3RoIC0gbik7CiAgaWYgKG4pIHsKICAgIGcuc3Ryb2tlU3R5bGUgPSBT
RVJJRVNbMF07IGcubGluZVdpZHRoID0gMTsgZy5iZWdpblBhdGgoKTsKICAgIGNvbnN0IHN0ZXAg
PSBuIC8gVzsKICAgIGZvciAobGV0IHggPSAwOyB4IDwgVzsgeCsrKSB7IGxldCBtbiA9IDEsIG14
ID0gLTE7IGNvbnN0IHMwID0gTWF0aC5mbG9vcih4ICogc3RlcCksIHMxID0gTWF0aC5tYXgoczAg
KyAxLCBNYXRoLmZsb29yKCh4ICsgMSkgKiBzdGVwKSk7IGZvciAobGV0IGkgPSBzMDsgaSA8IHMx
ICYmIGkgPCBuOyBpKyspIHsgY29uc3QgdiA9IGFbaV07IGlmICh2IDwgbW4pIG1uID0gdjsgaWYg
KHYgPiBteCkgbXggPSB2OyB9IGlmIChtbiA+IG14KSBjb250aW51ZTsgZy5tb3ZlVG8oeCArIC41
LCBoIC8gMiAtIG14ICogaCAvIDIpOyBnLmxpbmVUbyh4ICsgLjUsIGggLyAyIC0gbW4gKiBoIC8g
MiArIC41KTsgfQogICAgZy5zdHJva2UoKTsKICB9IGVsc2UgeyBnLmZpbGxTdHlsZSA9ICcjNmM3
YjkwJzsgZy5mb250ID0gJzExcHggc3lzdGVtLXVpJzsgZy5maWxsVGV4dCgn15DXmdefINeQ15XX
k9eZ15Ug15fXmScsIFcgLyAyIC0gMzAsIGggLyAyIC0gNik7IH0KICAvLyBWVSAoc2NhbGUgLTYw
Li4wIGRCRlMpCiAgY29uc3QgeDAgPSB3IC0gdnU7IGcuZmlsbFN0eWxlID0gJyMwZjE1MWYnOyBn
LmZpbGxSZWN0KHgwLCA0LCAxNCwgaCAtIDgpOwogIGNvbnN0IFlkID0gKGQpID0+IDQgKyAoaCAt
IDgpICogKE1hdGgubWluKDAsIE1hdGgubWF4KC02MCwgZCkpIC8gLTYwKTsKICBpZiAoaXNOdW0o
TC5ybXMpKSB7IGcuZmlsbFN0eWxlID0gJyM0YTZmYTgnOyBnLmZpbGxSZWN0KHgwLCBZZChMLnJt
cyksIDE0LCBoIC0gNCAtIFlkKEwucm1zKSk7IH0KICBpZiAoaXNOdW0oTC5wZWFrKSkgeyBnLmZp
bGxTdHlsZSA9ICcjYzBjOGQ0JzsgZy5maWxsUmVjdCh4MCwgWWQoTC5wZWFrKSwgMTQsIDIpOyB9
CiAgZy5maWxsU3R5bGUgPSAnIzZjN2I5MCc7IGcuZm9udCA9ICc5cHggc3lzdGVtLXVpJzsgZy50
ZXh0QWxpZ24gPSAnbGVmdCc7CiAgZm9yIChjb25zdCBkIG9mIFswLCAtMjAsIC00MCwgLTYwXSkg
Zy5maWxsVGV4dChTdHJpbmcoZCksIHgwICsgMTcsIFlkKGQpICsgMyk7Cn0KZnVuY3Rpb24gZHJh
d0xpdmUoKSB7CiAgaWYgKFMuc2NyZWVuICE9PSAnbGl2ZScpIHJldHVybjsKICBkcmF3V2F2ZSgp
OyBkcmF3U2VyaWVzKCQoJ2N2UnNzaScpLCBoaXN0LnJzc2ksICdkQm0nKTsgZHJhd1Nlcmllcygk
KCdjdkxvc3MnKSwgaGlzdC5sb3NzLCAnJScpOyBkcmF3U2VyaWVzKCQoJ2N2S2JwcycpLCBoaXN0
LmticHMsICdrYnBzJyk7IHJlbmRlckxpdmVTdGF0cygpOwp9CiQoJ2J0bkxpc3RlbicpLm9uY2xp
Y2sgPSAoKSA9PiB7CiAgTC5saXN0ZW4gPSAhTC5saXN0ZW47CiAgaWYgKEwubGlzdGVuICYmICFM
LmFjKSB7IHRyeSB7IEwuYWMgPSBuZXcgKHdpbmRvdy5BdWRpb0NvbnRleHQgfHwgd2luZG93Lndl
YmtpdEF1ZGlvQ29udGV4dCkoKTsgfSBjYXRjaCAoZSkgeyB0b2FzdCgnV2ViQXVkaW8g15zXkCDX
ltee15nXnycpOyBMLmxpc3RlbiA9IGZhbHNlOyB9IH0KICBpZiAoTC5hYyAmJiBMLmFjLnN0YXRl
ID09PSAnc3VzcGVuZGVkJykgTC5hYy5yZXN1bWUoKTsKICAkKCdidG5MaXN0ZW4nKS50ZXh0Q29u
dGVudCA9IEwubGlzdGVuID8gJ/CflIcg15TXpNeh16cg16nXnteZ16LXlCcgOiAn8J+UiiDXqdee
16Ig15HXqNee16fXldec15nXnSc7Cn07CiQoJ2J0blJlYycpLm9uY2xpY2sgPSBhc3luYyAoKSA9
PiB7IGNvbnN0IG9uID0gIShTLnN0YXRlICYmIFMuc3RhdGUubGl2ZSAmJiBTLnN0YXRlLmxpdmUu
cmVjKTsgY29uc3QgciA9IGF3YWl0IHNhZmUoYXBpLmxpdmVSZWMob24pLCAn15TXlNen15zXmNeU
Jyk7IGlmIChyKSB0b2FzdChvbiA/ICfXnten15zXmdeYJyA6ICfXlNeU16fXnNeY15Qg16DXqdee
16jXlCcpOyBwb2xsKCk7IH07CiQoJ2J0blNuYXAnKS5vbmNsaWNrID0gYXN5bmMgKCkgPT4geyBj
b25zdCByID0gYXdhaXQgc2FmZShhcGkuc25hcHNob3QoJCgnc25hcE5vdGVzJykudmFsdWUpLCAn
16nXnteZ16jXqiDXpteZ15zXldedINeU157XpteRJyk7IGlmIChyKSB7ICQoJ3NuYXBOb3Rlcycp
LnZhbHVlID0gJyc7IHRvYXN0KCfXoNep157XqC4g15DXpNep16gg15zXpNeq15XXlyDXkNeV16rX
lSDXkdec16nXldeg15nXqiDXqteV16bXkNeV16ouJyk7IH0gfTsKCi8qID09PT09IHJlc3VsdHMg
c2NyZWVuID09PT09ICovCmFzeW5jIGZ1bmN0aW9uIGxvYWRSZXN1bHRzKCkgeyBjb25zdCByID0g
YXdhaXQgc2FmZShhcGkucmVzdWx0cygpLCAn16rXldem15DXldeqJyk7IGlmIChyKSBTLnJ1bnMg
PSBub3JtUnVucyhyKTsgfQpmdW5jdGlvbiByZW5kZXJSZXN1bHRzKCkgewogIGNvbnN0IGZzID0g
JCgnZlN0YWdlJyksIGZ0ID0gJCgnZlRlc3QnKSwgZmIgPSAkKCdmQm9hcmQnKTsKICBjb25zdCBr
ZWVwID0gW2ZzLnZhbHVlLCBmdC52YWx1ZSwgZmIudmFsdWVdOwogIGZzLmlubmVySFRNTCA9ICc8
b3B0aW9uIHZhbHVlPSIiPteb15wg15TXqdec15HXmdedPC9vcHRpb24+JyArIFMuY2F0LnN0YWdl
cy5tYXAoKHMpID0+ICc8b3B0aW9uIHZhbHVlPSInICsgZXNjKHMuaWQpICsgJyI+JyArIGVzYyhz
LmlkICsgJyDCtyAnICsgcy5uYW1lKSArICc8L29wdGlvbj4nKS5qb2luKCcnKTsKICBjb25zdCB0
ZXN0SWRzID0gWy4uLm5ldyBTZXQoUy5ydW5zLm1hcCgocikgPT4gci50ZXN0SWQpKV07CiAgZnQu
aW5uZXJIVE1MID0gJzxvcHRpb24gdmFsdWU9IiI+15vXnCDXlNeR15PXmden15XXqjwvb3B0aW9u
PicgKyB0ZXN0SWRzLm1hcCgoaWQpID0+ICc8b3B0aW9uIHZhbHVlPSInICsgZXNjKGlkKSArICci
PicgKyBlc2MoUy5ieUlkW2lkXSA/IFMuYnlJZFtpZF0udGl0bGUgOiBpZCkgKyAnPC9vcHRpb24+
Jykuam9pbignJyk7CiAgY29uc3QgYmRzID0gWy4uLm5ldyBTZXQoUy5ydW5zLm1hcCgocikgPT4g
ci5ib2FyZCkuZmlsdGVyKEJvb2xlYW4pKV07CiAgZmIuaW5uZXJIVE1MID0gJzxvcHRpb24gdmFs
dWU9IiI+15vXnCDXlNec15XXl9eV16o8L29wdGlvbj4nICsgYmRzLm1hcCgoYikgPT4gJzxvcHRp
b24+JyArIGVzYyhiKSArICc8L29wdGlvbj4nKS5qb2luKCcnKTsKICBmcy52YWx1ZSA9IGtlZXBb
MF07IGZ0LnZhbHVlID0gdGVzdElkcy5pbmNsdWRlcyhrZWVwWzFdKSA/IGtlZXBbMV0gOiAnJzsg
ZmIudmFsdWUgPSBiZHMuaW5jbHVkZXMoa2VlcFsyXSkgPyBrZWVwWzJdIDogJyc7CiAgY29uc3Qg
cm93cyA9IFMucnVucy5maWx0ZXIoKHIpID0+IHsKICAgIGNvbnN0IHQgPSBTLmJ5SWRbci50ZXN0
SWRdOwogICAgaWYgKGZzLnZhbHVlICYmICghdCB8fCBTdHJpbmcodC5zdGFnZSkgIT09IGZzLnZh
bHVlKSkgcmV0dXJuIGZhbHNlOwogICAgaWYgKGZ0LnZhbHVlICYmIHIudGVzdElkICE9PSBmdC52
YWx1ZSkgcmV0dXJuIGZhbHNlOwogICAgaWYgKGZiLnZhbHVlICYmIHIuYm9hcmQgIT09IGZiLnZh
bHVlKSByZXR1cm4gZmFsc2U7CiAgICByZXR1cm4gdHJ1ZTsKICB9KTsKICBTLmNtcFNlbCA9IFMu
Y21wU2VsIHx8IHt9OwogIGNvbnN0IGNrID0gY21wS2V5KCk7CiAgJCgncnVuc0JvZHknKS5pbm5l
ckhUTUwgPSByb3dzLmxlbmd0aCA/IHJvd3MubWFwKChyKSA9PiB7CiAgICBjb25zdCB0ID0gUy5i
eUlkW3IudGVzdElkXTsKICAgIGNvbnN0IGNmZyA9IChyLnN0ZXBzWzBdICYmIHIuc3RlcHNbMF0u
Y2ZnKSB8fCAodCAmJiB0LnBhcmFtcykgfHwge307CiAgICBjb25zdCBzd2sgPSBzdGVwQ29sS2V5
KHQgfHwge30sIHIpOyBjb25zdCBjcyA9IFsnbGluaycsICdjb2RlYycsICdyYXRlJywgJ3R4cHdy
J10uZmlsdGVyKChrKSA9PiBjZmdba10gIT09IHVuZGVmaW5lZCAmJiBrICE9PSBzd2spLm1hcCgo
aykgPT4gY2ZnQ2hpcChrLCBjZmdba10pKS5jb25jYXQoc3drID8gWyfXntep16rXoNeUOiAnICsg
KENGR19MQUJFTFtzd2tdIHx8IHN3ayldIDogW10pLmpvaW4oJyDCtyAnKTsKICAgIGNvbnN0IHJ0
ID0gci5zdGVwcy5tYXAoKHMpID0+IHMuZmllbGRzLnJhdGluZykuZmlsdGVyKCh2KSA9PiB2ICE9
PSB1bmRlZmluZWQgJiYgdiAhPT0gbnVsbCAmJiB2ICE9PSAnJyk7CiAgICBjb25zdCBvdGhlciA9
IGNrICE9PSBudWxsICYmICFTLmNtcFNlbFtyLmlkXSAmJiB4S2V5T2YocikgIT09IGNrOwogICAg
Y29uc3Qgc3RhZ2UgPSB0ID8gKFMuY2F0LnN0YWdlcy5maW5kKCh4KSA9PiBTdHJpbmcoeC5pZCkg
PT09IFN0cmluZyh0LnN0YWdlKSkgfHwge30pLm5hbWUgfHwgdC5zdGFnZSA6ICfigJQnOwogICAg
cmV0dXJuICc8dHI+PHRkPjxpbnB1dCB0eXBlPSJjaGVja2JveCIgZGF0YS1jbXA9IicgKyBlc2Mo
ci5pZCkgKyAnIicgKyAoUy5jbXBTZWxbci5pZF0gPyAnIGNoZWNrZWQnIDogJycpICsgKG90aGVy
ID8gJyBkaXNhYmxlZCB0aXRsZT0i16bXmdeoIFgg16nXldeg15Qg157XlNeo15nXpteV16og16nX
odeZ157XoNeqIicgOiAnJykgKyAnPjwvdGQ+PHRkIGNsYXNzPSJudW0iPicgKyBlc2MoZm10VGlt
ZShyLnRpbWUpKSArICc8L3RkPjx0ZD48YSBkYXRhLW9wZW49IicgKyBlc2Moci5pZCkgKyAnIj4n
ICsgYmlkaSh0ID8gdC50aXRsZSA6ICfXpteZ15zXldedINee16bXkSAo15fXmSknKSArICc8L2E+
PC90ZD48dGQ+JyArIGVzYyhzdGFnZSkgKwogICAgICAnPC90ZD48dGQgc3R5bGU9IndoaXRlLXNw
YWNlOm5vd3JhcCI+JyArIGJkQ2hpcCgndHgnKSArIChyLmJvYXJkID8gJyA8YmRpPicgKyBlc2Mo
ci5ib2FyZCkgKyAnPC9iZGk+JyA6ICcnKSArICc8L3RkPjx0ZCBjbGFzcz0ibnVtIj4nICsgci5z
dGVwcy5sZW5ndGggKyAnPC90ZD48dGQgY2xhc3M9Im11Ij4nICsgYmlkaShjcykgKyAnPC90ZD48
dGQgY2xhc3M9Im51bSI+JyArIGVzYyhydC5qb2luKCcgwrcgJykgfHwgJ+KAlCcpICsgJzwvdGQ+
PHRkIGNsYXNzPSJtdSIgc3R5bGU9Im1heC13aWR0aDoyMDBweDtvdmVyZmxvdzpoaWRkZW47dGV4
dC1vdmVyZmxvdzplbGxpcHNpczt3aGl0ZS1zcGFjZTpub3dyYXAiIHRpdGxlPSInICsgZXNjKHIu
bm90ZXMpICsgJyI+JyArIGJpZGkoci5ub3RlcyB8fCAnJykgKyAnPC90ZD48dGQgY2xhc3M9Im11
Ij4nICsgZXNjKFNUQVRVU19OQU1FW3Iuc3RhdHVzXSB8fCByLnN0YXR1cykgKyAnPC90ZD48L3Ry
Pic7CiAgfSkuam9pbignJykgOiAnPHRyPjx0ZCBjb2xzcGFuPSIxMCIgY2xhc3M9ImVtcHR5Ij7X
kNeZ158g16rXldem15DXldeqLjwvdGQ+PC90cj4nOwogIGRvY3VtZW50LnF1ZXJ5U2VsZWN0b3JB
bGwoJ1tkYXRhLWNtcF0nKS5mb3JFYWNoKChjKSA9PiBjLm9uY2hhbmdlID0gKCkgPT4gewogICAg
Y29uc3QgciA9IFMucnVucy5maW5kKCh4KSA9PiBTdHJpbmcoeC5pZCkgPT09IGMuZGF0YXNldC5j
bXApOyBjb25zdCBrID0gY21wS2V5KCk7CiAgICBpZiAoYy5jaGVja2VkICYmIGsgIT09IG51bGwg
JiYgciAmJiB4S2V5T2YocikgIT09IGspIHsgYy5jaGVja2VkID0gZmFsc2U7IHRvYXN0KCfXkNek
16nXqCDXnNeU16nXldeV16og16jXpyDXqNeZ16bXldeqINei150g15DXldeq15Ug16bXmdeoIFgn
LCB0cnVlKTsgcmV0dXJuOyB9CiAgICBTLmNtcFNlbFtjLmRhdGFzZXQuY21wXSA9IGMuY2hlY2tl
ZDsgcmVuZGVyUmVzdWx0cygpOwogIH0pOwogIGRvY3VtZW50LnF1ZXJ5U2VsZWN0b3JBbGwoJ1tk
YXRhLW9wZW5dJykuZm9yRWFjaCgoYSkgPT4gYS5vbmNsaWNrID0gKCkgPT4geyBjb25zdCByID0g
Uy5ydW5zLmZpbmQoKHgpID0+IFN0cmluZyh4LmlkKSA9PT0gYS5kYXRhc2V0Lm9wZW4pOyBpZiAo
IXIpIHJldHVybjsgaWYgKCFTLmJ5SWRbci50ZXN0SWRdKSB7IG9wZW5SdW5Nb2RhbChyKTsgcmV0
dXJuOyB9IFMuc2VsID0gci50ZXN0SWQ7IFMuc2VsUnVuW3IudGVzdElkXSA9IHIuaWQ7IFMucmVz
T3BlbltyLnRlc3RJZF0gPSB0cnVlOyBzaG93KCd0ZXN0cycpOyByZW5kZXJUcmVlKCk7IHJlbmRl
ckRldGFpbCgpOyB9KTsKICBbZnMsIGZ0LCBmYl0uZm9yRWFjaCgoeCkgPT4geC5vbmNoYW5nZSA9
IHJlbmRlclJlc3VsdHMpOwogICQoJ2NzdkxpbmsnKS5ocmVmID0gYXBpLmNzdlVybCgpOwogIHJl
bmRlckNtcE1ldHJpY3MoKTsgZHJhd0NvbXBhcmUoKTsKfQpmdW5jdGlvbiBjbXBSdW5zKCkgeyBy
ZXR1cm4gUy5ydW5zLmZpbHRlcigocikgPT4gUy5jbXBTZWwgJiYgUy5jbXBTZWxbci5pZF0pOyB9
Ci8vIHgga2V5IG9mIGEgcnVuIGZvciBjb21wYXJlOiBzd2VlcCBrZXksIGVsc2UgbWFudWFsLXN3
ZWVwIGZpZWxkLCBlbHNlIHN0ZXAgbnVtYmVyCmZ1bmN0aW9uIHhLZXlPZihyKSB7IGNvbnN0IHQg
PSBTLmJ5SWRbci50ZXN0SWRdIHx8IHt9OyByZXR1cm4gc3RlcENvbEtleSh0LCByKSB8fCAodC5t
YW51YWxfc3dlZXAgJiYgJ206JyArIHQubWFudWFsX3N3ZWVwLmZpZWxkKSB8fCAnIyc7IH0KZnVu
Y3Rpb24gY21wS2V5KCkgeyBjb25zdCBjID0gY21wUnVucygpOyByZXR1cm4gYy5sZW5ndGggPyB4
S2V5T2YoY1swXSkgOiBudWxsOyB9Ci8vIHNuYXBzaG90IC8gdW5rbm93bi10ZXN0IHJ1bjogZ2Vu
ZXJpYyByZWFkLW9ubHkgdmlldwpmdW5jdGlvbiBvcGVuUnVuTW9kYWwocikgewogIGNvbnN0IG1r
ID0gWy4uLm5ldyBTZXQoci5zdGVwcy5mbGF0TWFwKChzKSA9PiBPYmplY3Qua2V5cyhzLm1ldHJp
Y3MgfHwge30pKSldOwogIGxldCBoID0gJzxkaXYgY2xhc3M9InJvdyI+PGgxIHN0eWxlPSJmbGV4
OjEiPtem15nXnNeV150g157XpteRIMK3IDxiZGkgY2xhc3M9Im51bSI+JyArIGVzYyhmbXRUaW1l
KHIudGltZSkpICsgJzwvYmRpPjwvaDE+PGJ1dHRvbiBpZD0icm1DbG9zZSI+16HXkteV16g8L2J1
dHRvbj48L2Rpdj4nOwogIGlmIChyLm5vdGVzKSBoICs9ICc8ZGl2IGNsYXNzPSJ3aHkiPicgKyBi
aWRpKHIubm90ZXMpICsgJzwvZGl2Pic7CiAgY29uc3QgY2ZnID0gKHIuc3RlcHNbMF0gJiYgci5z
dGVwc1swXS5jZmcpIHx8IHt9OwogIGggKz0gJzxkaXYgY2xhc3M9ImNoaXBzIj4nICsgT2JqZWN0
LmtleXMoY2ZnKS5maWx0ZXIoKGspID0+IENGR19MQUJFTFtrXSkubWFwKChrKSA9PiBjZmdDaGlw
SHRtbChrLCBjZmdba10pKS5qb2luKCcnKSArICc8L2Rpdj4nOwogIGggKz0gJzx0YWJsZSBjbGFz
cz0ic3QiPjx0aGVhZD48dHI+PHRoPiM8L3RoPicgKyBtay5tYXAoKG0pID0+ICc8dGg+JyArIGVz
YygoTUVUUklDU1ttXSB8fCBbbV0pWzBdKSArICc8c3BhbiBjbGFzcz0idSI+PGJkaT4nICsgZXNj
KChNRVRSSUNTW21dIHx8IFtdKVsxXSB8fCBTLnVuaXRzW21dIHx8ICcnKSArICc8L2JkaT48L3Nw
YW4+PC90aD4nKS5qb2luKCcnKSArICc8dGg+PC90aD48L3RyPjwvdGhlYWQ+PHRib2R5PicgKwog
ICAgci5zdGVwcy5tYXAoKHMsIGkpID0+ICc8dHI+PHRkIGNsYXNzPSJtdSI+JyArIChpICsgMSkg
KyAnPC90ZD4nICsgbWsubWFwKChtKSA9PiBtID09PSAnZnInID8gJzx0ZD4nICsgZm10RnIocy5t
ZXRyaWNzLmZyKSArICc8L3RkPicgOiAnPHRkIGNsYXNzPSJuIj4nICsgZm10TnVtKHMubWV0cmlj
c1ttXSwgbSkgKyAnPC90ZD4nKS5qb2luKCcnKSArICc8dGQ+JyArIChzLndhdiA/ICc8YnV0dG9u
IGNsYXNzPSJ4cyIgZGF0YS1tcGxheT0iJyArIGVzYyhzLndhdikgKyAnIj7ilrYg16DXktefPC9i
dXR0b24+JyA6ICcnKSArICc8L3RkPjwvdHI+Jykuam9pbignJykgKyAnPC90Ym9keT48L3RhYmxl
Pic7CiAgJCgncnVuTW9kYWxJbicpLmlubmVySFRNTCA9IGg7ICQoJ3J1bk1vZGFsJykuY2xhc3NM
aXN0LmFkZCgnb24nKTsKICBjb25zdCBjbG9zZSA9ICgpID0+ICQoJ3J1bk1vZGFsJykuY2xhc3NM
aXN0LnJlbW92ZSgnb24nKTsKICAkKCdybUNsb3NlJykub25jbGljayA9IGNsb3NlOyAkKCdydW5N
b2RhbCcpLm9uY2xpY2sgPSAoZSkgPT4geyBpZiAoZS50YXJnZXQgPT09ICQoJ3J1bk1vZGFsJykp
IGNsb3NlKCk7IH07CiAgJCgncnVuTW9kYWxJbicpLnF1ZXJ5U2VsZWN0b3JBbGwoJ1tkYXRhLW1w
bGF5XScpLmZvckVhY2goKGIpID0+IGIub25jbGljayA9ICgpID0+IHsgY29uc3QgcCA9ICQoJ3Bs
YXllcicpOyBwLnNyYyA9IGFwaS53YXZVcmwoYi5kYXRhc2V0Lm1wbGF5LmluZGV4T2YoJy8nKSA8
IDAgPyByLmlkICsgJy8nICsgYi5kYXRhc2V0Lm1wbGF5IDogYi5kYXRhc2V0Lm1wbGF5KTsgcC5w
bGF5KCkuY2F0Y2goKGUpID0+IHRvYXN0KCfXlNeg15LXmdeg15Qg16DXm9ep15zXlDogJyArIGUu
bWVzc2FnZSwgdHJ1ZSkpOyB9KTsKfQpmdW5jdGlvbiByZW5kZXJDbXBNZXRyaWNzKCkgewogIGNv
bnN0IHNlbCA9ICQoJ2NNZXRyaWMnKTsgY29uc3Qga2VlcCA9IHNlbC52YWx1ZTsgY29uc3Qga3Mg
PSBuZXcgU2V0KCk7CiAgZm9yIChjb25zdCByIG9mIGNtcFJ1bnMoKSkgZm9yIChjb25zdCBzIG9m
IHIuc3RlcHMpIGZvciAoY29uc3QgayBvZiBPYmplY3Qua2V5cyhzLm1ldHJpY3MgfHwge30pKSBp
ZiAoayAhPT0gJ2ZyJyAmJiBpc051bShOdW1iZXIocy5tZXRyaWNzW2tdKSkpIGtzLmFkZChrKTsK
ICBmb3IgKGNvbnN0IHIgb2YgY21wUnVucygpKSBmb3IgKGNvbnN0IHMgb2Ygci5zdGVwcykgZm9y
IChjb25zdCBrIG9mIE9iamVjdC5rZXlzKHMuZmllbGRzIHx8IHt9KSkgaWYgKGsgIT09ICdub3Rl
cycgJiYgayAhPT0gJ29ic3RhY2xlJyAmJiBzLmZpZWxkc1trXSAhPT0gJycgJiYgaXNGaW5pdGUo
TnVtYmVyKHMuZmllbGRzW2tdKSkpIGtzLmFkZCgnZjonICsgayk7CiAgY29uc3QgbGlzdCA9IFsu
Li5rc107CiAgc2VsLmlubmVySFRNTCA9IGxpc3QubGVuZ3RoID8gbGlzdC5tYXAoKGspID0+IHsg
Y29uc3QgbSA9IGsuc3RhcnRzV2l0aCgnZjonKSA/IE1BTlVBTFtrLnNsaWNlKDIpXSA6IE1FVFJJ
Q1Nba107IHJldHVybiAnPG9wdGlvbiB2YWx1ZT0iJyArIGVzYyhrKSArICciPicgKyBlc2MoKG0g
PyBtWzBdICsgJyAoJyArIG1bMV0gKyAnKScgOiBrKSkgKyAnPC9vcHRpb24+JzsgfSkuam9pbign
JykgOiAnPG9wdGlvbiB2YWx1ZT0iIj7Xodee158g16jXmdem15XXqiDXkdeY15HXnNeUPC9vcHRp
b24+JzsKICBpZiAobGlzdC5pbmNsdWRlcyhrZWVwKSkgc2VsLnZhbHVlID0ga2VlcDsKICBzZWwu
b25jaGFuZ2UgPSBkcmF3Q29tcGFyZTsKfQpmdW5jdGlvbiBkcmF3Q29tcGFyZSgpIHsKICBjb25z
dCBjID0gJCgnY3ZDbXAnKTsgY29uc3QgW2csIHcsIGhdID0gc2l6ZUNhbnZhcyhjKTsgZy5jbGVh
clJlY3QoMCwgMCwgdywgaCk7CiAgY29uc3Qga2V5ID0gJCgnY01ldHJpYycpLnZhbHVlOyBjb25z
dCBydW5zID0gY21wUnVucygpOwogIGcuZm9udCA9ICcxMXB4IHN5c3RlbS11aSc7IGcuZmlsbFN0
eWxlID0gJyM2YzdiOTAnOwogIGlmICgha2V5IHx8ICFydW5zLmxlbmd0aCkgeyBnLnRleHRBbGln
biA9ICdjZW50ZXInOyBnLmZpbGxUZXh0KCfXodee158g16jXmdem15XXqiDXkdeY15HXnNeUINeV
15HXl9eoINee15PXkycsIHcgLyAyLCBoIC8gMik7ICQoJ2NtcExlZ2VuZCcpLmlubmVySFRNTCA9
ICcnOyByZXR1cm47IH0KICBjb25zdCBnZXQgPSAocykgPT4ga2V5LnN0YXJ0c1dpdGgoJ2Y6Jykg
PyBOdW1iZXIocy5maWVsZHNba2V5LnNsaWNlKDIpXSkgOiBOdW1iZXIobWV0cmljVmFsKHMubWV0
cmljcywga2V5KSk7CiAgY29uc3Qgc2VyaWVzID0gcnVucy5tYXAoKHIpID0+IHsKICAgIGNvbnN0
IHQgPSBTLmJ5SWRbci50ZXN0SWRdOyBjb25zdCBzayA9IHN0ZXBDb2xLZXkodCB8fCB7fSwgcik7
IGNvbnN0IG1zID0gdCAmJiB0Lm1hbnVhbF9zd2VlcDsKICAgIHJldHVybiB7IHIsIHB0czogci5z
dGVwcy5tYXAoKHMsIGkpID0+IHsKICAgICAgbGV0IHggPSBzLnZhbHVlICE9PSB1bmRlZmluZWQg
PyBzLnZhbHVlIDogc2sgPyBzLmNmZ1tza10gOiB1bmRlZmluZWQ7CiAgICAgIGlmICh4ID09PSB1
bmRlZmluZWQgJiYgbXMpIHggPSBzLmZpZWxkc1ttcy5maWVsZF0gIT09IHVuZGVmaW5lZCAmJiBz
LmZpZWxkc1ttcy5maWVsZF0gIT09ICcnID8gcy5maWVsZHNbbXMuZmllbGRdIDogdW5kZWZpbmVk
OwogICAgICBpZiAoeCA9PT0gdW5kZWZpbmVkKSB4ID0gaSArIDE7CiAgICAgIHJldHVybiBbeCwg
Z2V0KHMpXTsKICAgIH0pLmZpbHRlcigocCkgPT4gaXNOdW0ocFsxXSkpIH07CiAgfSk7CiAgY29u
c3QgeHMgPSBbXTsgZm9yIChjb25zdCBzIG9mIHNlcmllcykgZm9yIChjb25zdCBwIG9mIHMucHRz
KSBpZiAoIXhzLm1hcChTdHJpbmcpLmluY2x1ZGVzKFN0cmluZyhwWzBdKSkpIHhzLnB1c2gocFsw
XSk7CiAgY29uc3QgbnVtZXJpYyA9IHhzLmV2ZXJ5KCh4KSA9PiBpc0Zpbml0ZShOdW1iZXIoeCkp
KTsKICBpZiAobnVtZXJpYykgeHMuc29ydCgoYSwgYikgPT4gTnVtYmVyKGEpIC0gTnVtYmVyKGIp
KTsKICBjb25zdCB5cyA9IHNlcmllcy5mbGF0TWFwKChzKSA9PiBzLnB0cy5tYXAoKHApID0+IHBb
MV0pKTsKICBpZiAoIXlzLmxlbmd0aCkgeyBnLnRleHRBbGlnbiA9ICdjZW50ZXInOyBnLmZpbGxU
ZXh0KCfXkNeZ158g16LXqNeb15nXnSDXnNee15PXkyDXlNeW15QnLCB3IC8gMiwgaCAvIDIpOyBy
ZXR1cm47IH0KICBsZXQgbG8gPSBNYXRoLm1pbiguLi55cyksIGhpID0gTWF0aC5tYXgoLi4ueXMp
OyBpZiAoaGkgLSBsbyA8IDFlLTkpIHsgaGkgKz0gMTsgbG8gLT0gMTsgfSBjb25zdCBubiA9IGxv
ID49IDA7IGNvbnN0IHBkID0gKGhpIC0gbG8pICogMC4wODsgbG8gLT0gcGQ7IGhpICs9IHBkOyBp
ZiAobm4gJiYgbG8gPCAwKSBsbyA9IDA7CiAgY29uc3QgTDAgPSA0OCwgUjAgPSAxNCwgVDAgPSAy
MiwgQjAgPSAyNDsKICBjb25zdCB4TWluID0gbnVtZXJpYyA/IE51bWJlcih4c1swXSkgOiAwLCB4
TWF4ID0gbnVtZXJpYyA/IE51bWJlcih4c1t4cy5sZW5ndGggLSAxXSkgOiB4cy5sZW5ndGggLSAx
OwogIGNvbnN0IFggPSAoeCkgPT4geyBjb25zdCB2ID0gbnVtZXJpYyA/IE51bWJlcih4KSA6IHhz
Lm1hcChTdHJpbmcpLmluZGV4T2YoU3RyaW5nKHgpKTsgcmV0dXJuIEwwICsgKHcgLSBMMCAtIFIw
KSAqICh4TWF4ID09PSB4TWluID8gMC41IDogKHYgLSB4TWluKSAvICh4TWF4IC0geE1pbikpOyB9
OwogIGNvbnN0IFkgPSAodikgPT4gVDAgKyAoaCAtIFQwIC0gQjApICogKDEgLSAodiAtIGxvKSAv
IChoaSAtIGxvKSk7CiAgZy5zdHJva2VTdHlsZSA9ICcjMWUyOTNhJzsgZy5saW5lV2lkdGggPSAx
OyBnLnRleHRBbGlnbiA9ICdyaWdodCc7CiAgZm9yIChsZXQgaSA9IDA7IGkgPD0gNDsgaSsrKSB7
IGNvbnN0IHYgPSBsbyArIChoaSAtIGxvKSAqIGkgLyA0OyBnLmJlZ2luUGF0aCgpOyBnLm1vdmVU
byhMMCwgWSh2KSk7IGcubGluZVRvKHcgLSBSMCwgWSh2KSk7IGcuc3Ryb2tlKCk7IGcuZmlsbFRl
eHQoZm10TnVtKHYpLnJlcGxhY2UoJ+KIkicsICctJyksIEwwIC0gNSwgWSh2KSArIDQpOyB9CiAg
Zy50ZXh0QWxpZ24gPSAnY2VudGVyJzsgZm9yIChjb25zdCB4IG9mIHhzKSBnLmZpbGxUZXh0KFN0
cmluZyh4KSwgWCh4KSwgaCAtIDcpOwogIGNvbnN0IG0gPSBrZXkuc3RhcnRzV2l0aCgnZjonKSA/
IE1BTlVBTFtrZXkuc2xpY2UoMildIDogTUVUUklDU1trZXldOwogIGcudGV4dEFsaWduID0gJ2xl
ZnQnOyBnLmZpbGxUZXh0KG0gPyBtWzFdIDogJycsIDQsIDExKTsKICBjb25zdCB4azAgPSB4S2V5
T2Yoc2VyaWVzWzBdLnIpOyBjb25zdCB4ayA9IHhrMCA9PT0gJyMnID8gJ9ee16HXpNeoINem16LX
kycgOiB4azAuc3RhcnRzV2l0aCgnbTonKSA/IChNQU5VQUxbeGswLnNsaWNlKDIpXSB8fCBbeGsw
LnNsaWNlKDIpXSlbMF0gOiAoQ0ZHX0xBQkVMW3hrMF0gfHwgeGswKTsKICBnLnRleHRBbGlnbiA9
ICdyaWdodCc7IGcuZmlsbFRleHQoJ9em15nXqCBYOiAnICsgeGssIHcgLSBSMCwgMTEpOwogIHNl
cmllcy5mb3JFYWNoKChzLCBpKSA9PiB7CiAgICBjb25zdCBwdHMgPSBzLnB0cy5zbGljZSgpLnNv
cnQoKGEsIGIpID0+IFgoYVswXSkgLSBYKGJbMF0pKTsKICAgIGcuc3Ryb2tlU3R5bGUgPSBnLmZp
bGxTdHlsZSA9IFNFUklFU1tpICUgU0VSSUVTLmxlbmd0aF07IGcubGluZVdpZHRoID0gMS42OyBn
LmJlZ2luUGF0aCgpOwogICAgcHRzLmZvckVhY2goKHAsIGopID0+IGogPyBnLmxpbmVUbyhYKHBb
MF0pLCBZKHBbMV0pKSA6IGcubW92ZVRvKFgocFswXSksIFkocFsxXSkpKTsgZy5zdHJva2UoKTsK
ICAgIGZvciAoY29uc3QgcCBvZiBwdHMpIHsgZy5iZWdpblBhdGgoKTsgZy5hcmMoWChwWzBdKSwg
WShwWzFdKSwgMi42LCAwLCA3KTsgZy5maWxsKCk7IH0KICB9KTsKICAkKCdjbXBMZWdlbmQnKS5p
bm5lckhUTUwgPSBzZXJpZXMubWFwKChzLCBpKSA9PiB7IGNvbnN0IHQgPSBTLmJ5SWRbcy5yLnRl
c3RJZF07IHJldHVybiAnPHNwYW4+PGkgc3R5bGU9ImJhY2tncm91bmQ6JyArIFNFUklFU1tpICUg
U0VSSUVTLmxlbmd0aF0gKyAnIj48L2k+PGJkaT4nICsgZXNjKCh0ID8gdC5pZCA6IHMuci50ZXN0
SWQgfHwgJycpICsgJyDCtyAnICsgZm10VGltZShzLnIudGltZSkgKyAocy5yLmJvYXJkID8gJyDC
tyAnICsgcy5yLmJvYXJkIDogJycpKSArICc8L2JkaT48L3NwYW4+JzsgfSkuam9pbignJyk7Cn0K
Ci8qID09PT09IHBvbGxpbmcgPT09PT0gKi8KbGV0IGxhc3RSdW5LZXkgPSAnJzsKYXN5bmMgZnVu
Y3Rpb24gcG9sbCgpIHsKICBsZXQgc3Q7CiAgdHJ5IHsgc3QgPSBhd2FpdCBhcGkuc3RhdGUoKTsg
fSBjYXRjaCAoZSkgeyAkKCdzdFR4JykuaW5uZXJIVE1MID0gJzxzcGFuIGNsYXNzPSJkb3QiPjwv
c3Bhbj48c3Bhbj7XkNeZ158g15fXmdeR15XXqCDXnNeq15XXm9eg15QgKDEyNy4wLjAuMSk8L3Nw
YW4+JzsgcmV0dXJuOyB9CiAgUy5zdGF0ZSA9IHN0IHx8IHt9OwogIGlmIChTLnN0YXRlLmRvbmUg
JiYgdHlwZW9mIFMuc3RhdGUuZG9uZSA9PT0gJ29iamVjdCcpIE9iamVjdC5hc3NpZ24oUy5kb25l
LCBTLnN0YXRlLmRvbmUpOwogIGlmIChTLnN0YXRlLnVuaXRzICYmIHR5cGVvZiBTLnN0YXRlLnVu
aXRzID09PSAnb2JqZWN0JykgUy51bml0cyA9IFMuc3RhdGUudW5pdHM7CiAgY29uc3QgcnggPSBi
b2FyZEJ5KCdyeCcpOyBTLmxhc3RMb3NzID0gbG9zc1BjdChyeCAmJiByeC5zdGEpOwogIHB1c2hI
aXN0KCk7IHJlbmRlclRvcCgpOwogIGlmIChTLnN0YXRlLnNldHRpbmdzICYmIFMuc3RhdGUuc2V0
dGluZ3MuY2FibGUgJiYgIVMuc2V0dGluZ3MpIFMuc2V0dGluZ3MgPSB7IGNhYmxlOiBTLnN0YXRl
LnNldHRpbmdzLmNhYmxlIH07CiAgY29uc3QgYXIgPSBhY3RpdmVSdW4oKTsKICBjb25zdCBnayA9
IGd1aWRlS2V5KGFyKTsKICBjb25zdCBrZXkgPSBhciA/IEpTT04uc3RyaW5naWZ5KFtwaWNrKGFy
LCAnaWQnLCAncnVuSWQnKSwgcGljayhhciwgJ3Rlc3RJZCcsICd0ZXN0JyksIHBpY2soYXIsICdz
dGVwJyksIGFyLmd1aWRlID8gJycgOiBwaWNrKGFyLCAncGhhc2UnLCAnc3RhdHVzJyksIGFyLm1z
ZyB8fCAnJywgZ2tdKSA6ICcnOwogIGNvbnN0IGJsb2NrS2V5ID0gUy5zZWwgJiYgUy5ieUlkW1Mu
c2VsXSAmJiAhYXIgPyBydW5CbG9jayhTLmJ5SWRbUy5zZWxdKSA6ICcnOwogIGlmIChrZXkgIT09
IGxhc3RSdW5LZXkgfHwgYmxvY2tLZXkgIT09IGxhc3RCbG9jayB8fCAoYXIgJiYgYXIuZ3VpZGUg
JiYgYXIuZ3VpZGUubWV0ICYmICFHLm1ldFNob3duKSkgewogICAgY29uc3QgZW5kZWQgPSBsYXN0
UnVuS2V5ICYmICFhcjsKICAgIC8vIGF1dG8gd2FpdCBqdXN0IGhhcHBlbmVkIChjYXJkIG1vdmVk
IG9uIGZyb20ga2luZCBhdXRvKTogc2hvdyBhIHNob3J0IOKckyBmaXJzdAogICAgaWYgKEcucHJl
diAmJiBHLnByZXYua2luZCA9PT0gJ2F1dG8nICYmIEcucHJldi5ydW5JZCA9PT0gcGljayhhciB8
fCB7fSwgJ2lkJywgJ3J1bklkJykgJiYgZ2sgJiYgZ2sgIT09IEcua2V5ICYmICFHLnByZXYubWV0
KSB7CiAgICAgIEcub2tVbnRpbCA9IERhdGUubm93KCkgKyA5MDA7IEcub2tUZXh0ID0gV0FJVF9E
T05FW0cucHJldi53YWl0XSB8fCAn15HXldem16InOyBHLm9rUHJldlRleHQgPSBHLnByZXYudGV4
dDsKICAgICAgc2V0VGltZW91dCgoKSA9PiB7IGlmIChTLnNjcmVlbiA9PT0gJ3Rlc3RzJykgcmVu
ZGVyRGV0YWlsKCk7IH0sIDk1MCk7CiAgICB9CiAgICBHLmtleSA9IGdrOyBHLnByZXYgPSBhciAm
JiBhci5ndWlkZSA/IHsgLi4uYXIuZ3VpZGUsIHJ1bklkOiBwaWNrKGFyLCAnaWQnLCAncnVuSWQn
KSB9IDogbnVsbDsgRy5tZXRTaG93biA9ICEhKGFyICYmIGFyLmd1aWRlICYmIGFyLmd1aWRlLm1l
dCk7CiAgICBjb25zdCBzdGVwc0NoYW5nZWQgPSBhciAmJiBhci5ndWlkZSAmJiAoYXIuZ3VpZGUu
a2luZCA9PT0gJ2lucHV0JyB8fCBhci5ndWlkZS5raW5kID09PSAnbmV4dCcgfHwgYXIuZ3VpZGUu
a2luZCA9PT0gJ2F1dG8nKTsKICAgIGxhc3RSdW5LZXkgPSBrZXk7IGxhc3RCbG9jayA9IGJsb2Nr
S2V5OwogICAgaWYgKGVuZGVkIHx8IHN0ZXBzQ2hhbmdlZCkgYXdhaXQgbG9hZFJlc3VsdHMoKTsK
ICAgIGlmIChlbmRlZCAmJiBTLnNlbCkgeyBjb25zdCByID0gcnVuc0ZvcihTLnNlbClbMF07IGlm
IChyKSB7IGNvbnN0IHR0ID0gUy5ieUlkW1Muc2VsXTsgdG9hc3Qoci5zdGF0dXMgPT09ICdkb25l
JyA/ICfXlNeR15PXmden15Qg15TXodeq15nXmdee15Q6ICcgKyAodHQgPyB0dC50aXRsZSA6ICcn
KSA6IHIuc3RhdHVzID09PSAnZmFpbGVkJyA/ICfXlNeR15PXmden15Qg16DXm9ep15zXlCDXkdeb
15wg15TXptei15PXmdedJyA6ICfXlNeR15PXmden15Qg16DXotem16jXlCcsIHIuc3RhdHVzID09
PSAnZmFpbGVkJyk7IH0gfQogICAgaWYgKFMuc2NyZWVuID09PSAndGVzdHMnKSB7IHJlbmRlclRy
ZWUoKTsgY29uc3QgYWUgPSBkb2N1bWVudC5hY3RpdmVFbGVtZW50OyBpZiAoIShhZSAmJiBhZS5j
bG9zZXN0ICYmIChhZS5jbG9zZXN0KCd0YWJsZS5zdCcpIHx8IGFlLmNsb3Nlc3QoJyNydW5Ob3Rl
cycpKSkpIHJlbmRlckRldGFpbCgpOyB9CiAgfSBlbHNlIGlmIChTLnNjcmVlbiA9PT0gJ3Rlc3Rz
JykgdXBkYXRlQ291bnRkb3duKGFyKTsKICBpZiAoUy5zY3JlZW4gPT09ICdib2FyZHMnKSByZW5k
ZXJCb2FyZHMoKTsKICBpZiAoUy5zY3JlZW4gPT09ICdsaXZlJykgcmVuZGVyTGl2ZUNmZygpOwog
IGlmIChTLnNjcmVlbiA9PT0gJ3NldHRpbmdzJyAmJiBzdC5kZW1vKSB7IGNvbnN0IHNtID0gc2lt
U3RhdGUoKTsgY29uc3QgayA9IHNtLnVzYiArICcsJyArIHNtLnN1cHBseSArICcsJyArIGNhYmxl
KCk7IGlmIChrICE9PSBwb2xsLnNldEtleSkgeyBwb2xsLnNldEtleSA9IGs7IHJlbmRlclNldHRp
bmdzKCk7IH0gfQp9CmxldCBsYXN0QmxvY2sgPSAnJzsKYXN5bmMgZnVuY3Rpb24gaW5pdCgpIHsK
ICBjb25zdCBjYXQgPSBhd2FpdCBzYWZlKGFwaS5jYXRhbG9nKCksICfXp9eY15zXldeSJyk7CiAg
aWYgKGNhdCkgeyBTLmNhdCA9IHsgc3RhZ2VzOiBjYXQuc3RhZ2VzIHx8IFtdLCB0ZXN0czogY2F0
LnRlc3RzIHx8IFtdIH07IGZvciAoY29uc3QgdCBvZiBTLmNhdC50ZXN0cykgUy5ieUlkW3QuaWRd
ID0gdDsgfQogIGF3YWl0IFByb21pc2UuYWxsKFtsb2FkUmVzdWx0cygpLCBsb2FkU2V0dGluZ3Mo
KV0pOwogIFMuc2VsID0gUy5jYXQudGVzdHMubGVuZ3RoID8gKFMuY2F0LnRlc3RzLmZpbmQoKHQp
ID0+ICFTLmRvbmVbdC5pZF0pIHx8IFMuY2F0LnRlc3RzWzBdKS5pZCA6IG51bGw7CiAgcmVuZGVy
VHJlZSgpOyByZW5kZXJEZXRhaWwoKTsKICBhd2FpdCBwb2xsKCk7IHJlbmRlckRldGFpbCgpOyAv
LyBzdGF0ZSBhcnJpdmVkOiBkcm9wIHRoZSAibm8gY29ubmVjdGlvbiIgYmxvY2sKICBjb25zdCBh
ciA9IGFjdGl2ZVJ1bigpOyBpZiAoYXIpIHsgUy5zZWwgPSBwaWNrKGFyLCAndGVzdElkJywgJ3Rl
c3QnKTsgcmVuZGVyVHJlZSgpOyByZW5kZXJEZXRhaWwoKTsgfQogIGNvbnN0IGggPSBsb2NhdGlv
bi5oYXNoLnNsaWNlKDEpOwogIGlmIChTQ1JFRU5TLmluY2x1ZGVzKGgpKSBzaG93KGgpOwogIGVs
c2UgaWYgKFMuc3RhdGUgJiYgIWJvYXJkQnkoJ3J4JykpIHNob3coJ2JvYXJkcycpOyAvLyBVNTog
Zmlyc3QgcnVuIHdpdGggbm8gYm9hcmRzCiAgd2luZG93LmFkZEV2ZW50TGlzdGVuZXIoJ2hhc2hj
aGFuZ2UnLCAoKSA9PiB7IGNvbnN0IHggPSBsb2NhdGlvbi5oYXNoLnNsaWNlKDEpOyBpZiAoeCAh
PT0gUy5zY3JlZW4gJiYgU0NSRUVOUy5pbmNsdWRlcyh4KSkgc2hvdyh4KTsgfSk7CiAgc2V0SW50
ZXJ2YWwocG9sbCwgMTAwMCk7CiAgc2V0SW50ZXJ2YWwoKCkgPT4geyBpZiAoUy5zY3JlZW4gPT09
ICdsaXZlJyB8fCBMLmxpc3RlbikgcHVsbFBjbSgpOyB9LCAyMDApOwogIHNldEludGVydmFsKGRy
YXdMaXZlLCAyNTApOwogIHdpbmRvdy5hZGRFdmVudExpc3RlbmVyKCdyZXNpemUnLCAoKSA9PiB7
IGRyYXdMaXZlKCk7IGlmIChTLnNjcmVlbiA9PT0gJ3Jlc3VsdHMnKSBkcmF3Q29tcGFyZSgpOyB9
KTsKfQppbml0KCk7Cjwvc2NyaXB0Pgo8L2JvZHk+CjwvaHRtbD4K
'@
$CatalogB64 = @'
ewogICJ2ZXJzaW9uIjogMiwKICAibm90ZXMiOiAiQ2F0YWxvZyAwLjIgKGd1aWRlZCBtb2RlLCBz
cGVjIDIwMjYtMTItMDcpLiBtb2RlOiBwb3dlciA9IG1pYyBvbiBiZW5jaCBzdXBwbHkvTGlQbywg
Y29uZmlndXJlZCBvdmVyIHRoZSBVU0IgZGF0YSBsaW5lIChjdXQgY2FibGUpIG9yIGJ5IHBsdWcv
Y29uZmlnL3VucGx1ZyBwZXIgc3RlcCAocmVndWxhciBjYWJsZSwgZW5naW5lIGluc2VydHMgdGhv
c2UgY2FyZHMpOyB1c2IgPSBtaWMgc3RheXMgb24gVVNCIGFuZCBpcyBjb25maWd1cmVkIGRpcmVj
dGx5LCBhdWRpbyBjb21lcyBvdmVyIHBhcmFtcy5saW5rICh1c2IgPSBkaXJlY3QsIGFueXRoaW5n
IGVsc2UgPSB0aHJvdWdoIHRoZSBkb25nbGUpOyByYWRpbyA9IG1pYyBhd2F5IGZyb20gQkIsIGNv
bmZpZ3VyZWQgb25seSB0aHJvdWdoIHRoZSBkb25nbGUgcmVsYXkuIEVuZ2luZSBub3RlczogKDEp
IHNsZWVwIGlzIG9uZS1zaG90IGluIGZ3IChjZmcuc2xlZXAgcmVzZXRzIHRvIG5vbmUgYW5kIHRo
ZSBib2FyZCBpcyBhc2xlZXApLCBzbyBjb25maWcgY29uZmlybSBtdXN0IGlnbm9yZSB0aGUgc2xl
ZXAga2V5IGZvciBwMDUuICgyKSByMDgvYTA1IHBvd2VyLWN5Y2xlIHRoZSBtaWMgYW5kIHJlbHkg
b24gdGhlIHBlci1zdGVwIHNhdmUgaW4gcG93ZXIgbW9kZS4gKDMpIHgwMCBtdXN0IGJlIHN0YXJ0
YWJsZSB3aXRoIHRoZSBtaWMgb2ZmIFVTQiAocHJlZmxpZ2h0IHNob3VsZCBvbmx5IHJlcXVpcmUg
dGhlIGRvbmdsZSBmb3IgeDAwKS4gKDQpIGEwOSB1bnBsdWdzIHRoZSBkb25nbGUgbWlkLXJ1bjsg
dGhlIGVuZ2luZSBtdXN0IHJlLWZpbmQgaXQgYnkgTUFDLiAoNSkgcjA4IGFuZCBwMDMgY3V0IHBv
d2VyIGR1cmluZyBhIHN0ZXA6IHRoZSBtaWMgdmFuaXNoaW5nIGZyb20gVVNCIG1pZC1zdGVwIGlz
IGV4cGVjdGVkLCBub3QgYW4gZXJyb3IuIG1hbnVhbF9zd2VlcCB7ZmllbGQsIHZhbHVlc30gPSBz
dGVwcyB3aGVyZSBvbmx5IGEgaGFuZC1zZXQgY29uZGl0aW9uIGNoYW5nZXMuIE1ldHJpYyBsYXRl
bmN5X21zID0gY2xpY2sgcGxheS0+YXJyaXZhbCBkZWxheS4iLAogICJzdGFnZXMiOiBbCiAgICB7
CiAgICAgICJpZCI6IDAsCiAgICAgICJuYW1lIjogIlx1MDVkNFx1MDVkYlx1MDVlMFx1MDVkNCIK
ICAgIH0sCiAgICB7CiAgICAgICJpZCI6IDEsCiAgICAgICJuYW1lIjogIlx1MDVkN1x1MDVlOVx1
MDVkZVx1MDVkYyBcdTA1ZDFcdTA1ZTFcdTA1ZDlcdTA1ZTFcdTA1ZDkiCiAgICB9LAogICAgewog
ICAgICAiaWQiOiAyLAogICAgICAibmFtZSI6ICJcdTA1ZGVcdTA1ZDlcdTA1ZTdcdTA1ZThcdTA1
ZDVcdTA1ZTRcdTA1ZDVcdTA1ZGYgXHUwNWQ1XHUwNWQwXHUwNWU3XHUwNWQ1XHUwNWUxXHUwNWQ4
XHUwNWQ5XHUwNWU3XHUwNWQ0IgogICAgfSwKICAgIHsKICAgICAgImlkIjogMywKICAgICAgIm5h
bWUiOiAiXHUwNWU3XHUwNWQ1XHUwNWQzXHUwNWU3IFx1MDVkNVx1MDVlN1x1MDVlNlx1MDVkMSIK
ICAgIH0sCiAgICB7CiAgICAgICJpZCI6IDQsCiAgICAgICJuYW1lIjogIlx1MDVlOFx1MDVkM1x1
MDVkOVx1MDVkNSBcdTA1ZDVcdTA1ZTRcdTA1ZThcdTA1ZDVcdTA1ZDhcdTA1ZDVcdTA1ZTdcdTA1
ZDVcdTA1ZGMiCiAgICB9LAogICAgewogICAgICAiaWQiOiA1LAogICAgICAibmFtZSI6ICJcdTA1
ZDhcdTA1ZDVcdTA1ZDVcdTA1ZDcgXHUwNWQ1XHUwNWQwXHUwNWUwXHUwNWQ4XHUwNWUwXHUwNWQ0
IgogICAgfSwKICAgIHsKICAgICAgImlkIjogNiwKICAgICAgIm5hbWUiOiAiXHUwNWUxXHUwNWQ1
XHUwNWRjXHUwNWRjXHUwNWQ0IFx1MDVkNVx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMVx1MDVkNVx1
MDVlYSIKICAgIH0KICBdLAogICJ0ZXN0cyI6IFsKICAgIHsKICAgICAgImlkIjogIngwMC1jYWJs
ZS1jaGVjayIsCiAgICAgICJzdGFnZSI6IDAsCiAgICAgICJ0aXRsZSI6ICJcdTA1ZDFcdTA1ZDNc
dTA1ZDlcdTA1ZTdcdTA1ZWEgXHUwNWQ0XHUwNWRiXHUwNWQxXHUwNWRjIFx1MDVkNFx1MDVkN1x1
MDVlYVx1MDVkNVx1MDVkYSIsCiAgICAgICJ3aHkiOiAiXHUwNWRlXHUwNWQ1XHUwNWQ1XHUwNWQz
XHUwNWQwIFx1MDVlOVx1MDVkNFx1MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZDRcdTA1ZDdcdTA1ZWFc
dTA1ZDVcdTA1ZGEgXHUwNWRlXHUwNWUyXHUwNWQxXHUwNWQ5XHUwNWU4IFx1MDVlMFx1MDVlYVx1
MDVkNVx1MDVlMFx1MDVkOVx1MDVkZCBcdTA1ZDVcdTA1ZGNcdTA1ZDAgXHUwNWRlXHUwNWUyXHUw
NWQxXHUwNWQ5XHUwNWU4IDUgVi4gXHUwNWU4XHUwNWU3IFx1MDVkMFx1MDVkZCBcdTA1ZTlcdTA1
ZTBcdTA1ZDkgXHUwNWQ0XHUwNWQzXHUwNWQxXHUwNWU4XHUwNWQ5XHUwNWRkIFx1MDVlMFx1MDVk
Ylx1MDVkNVx1MDVlMFx1MDVkOVx1MDVkZCBcdTA1ZDBcdTA1ZTRcdTA1ZTlcdTA1ZTggXHUwNWRj
XHUwNWUyXHUwNWQxXHUwNWQ1XHUwNWQzIFx1MDVkMVx1MDVkZVx1MDVlNlx1MDVkMSBcIlx1MDVk
Ylx1MDVkMVx1MDVkYyBcdTA1ZDdcdTA1ZWFcdTA1ZDVcdTA1ZGFcIi4iLAogICAgICAibW9kZSI6
ICJwb3dlciIsCiAgICAgICJyZWNvcmQiOiBmYWxzZSwKICAgICAgInNldHRsZV9zIjogMiwKICAg
ICAgImdlYXIiOiBbCiAgICAgICAgIlx1MDVlMVx1MDVlNFx1MDVlNyIsCiAgICAgICAgIlx1MDVk
Ylx1MDVkMVx1MDVkYyBVU0IgXHUwNWQ3XHUwNWVhXHUwNWQ1XHUwNWRhIgogICAgICBdLAogICAg
ICAic2V0dXAiOiBbCiAgICAgICAgIlx1MDVkY1x1MDVlNFx1MDVlMFx1MDVkOSBcdTA1ZDRcdTA1
ZDRcdTA1ZThcdTA1ZTZcdTA1ZDQ6IFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZGVcdTA1
ZDZcdTA1ZDlcdTA1ZGYgXHUwNWQwXHUwNWVhIHttaWN9ICgzLjkwIFYsIFx1MDVkOVx1MDVlNlx1
MDVkOVx1MDVkMFx1MDVkNCBcdTA1ZDNcdTA1ZDVcdTA1ZGNcdTA1ZTdcdTA1ZWEpIFx1MDVkNVx1
MDVkNFx1MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZDRcdTA1ZDdcdTA1ZWFcdTA1ZDVcdTA1ZGEgXHUw
NWRlXHUwNWQ3XHUwNWQ1XHUwNWQxXHUwNWU4IFx1MDVkYy1CQi4iCiAgICAgIF0sCiAgICAgICJw
YXJhbXMiOiB7CiAgICAgICAgInN0cmVhbSI6IDAKICAgICAgfSwKICAgICAgInN3ZWVwIjogbnVs
bCwKICAgICAgInN0ZXBfcyI6IDMsCiAgICAgICJzaWduYWwiOiAibm9uZSIsCiAgICAgICJtZXRy
aWNzIjogWwogICAgICAgICJ0ZW1wX2MiCiAgICAgIF0sCiAgICAgICJtYW51YWwiOiBbCiAgICAg
ICAgIm5vdGVzIgogICAgICBdLAogICAgICAicHJlcCI6IFsKICAgICAgICB7CiAgICAgICAgICAi
dGV4dCI6ICJcdTA1ZDdcdTA1ZDFcdTA1ZTggXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVkYlx1MDVk
MVx1MDVkYyBcdTA1ZDRcdTA1ZDdcdTA1ZWFcdTA1ZDVcdTA1ZGEgXHUwNWQxXHUwNWQ5XHUwNWRm
IHttaWN9IFx1MDVkYy1CQiwgXHUwNWQ1XHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVlMlx1
MDVkYyBCQVQrL0JBVFx1MjIxMiAoMy45MCBWLCBcdTA1ZDRcdTA1ZDJcdTA1ZDFcdTA1ZGNcdTA1
ZDQgMC41MCBBKS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAg
IHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVkM1x1MDVkY1x1MDVlNyBcdTA1ZDBcdTA1
ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVl
Ny4gXHUwNWQ0XHUwNWRlXHUwNWQ3XHUwNWU5XHUwNWQxIFx1MDVkZVx1MDVkN1x1MDVkYlx1MDVk
NCBcdTA1ZGNcdTA1ZThcdTA1ZDBcdTA1ZDVcdTA1ZWEgXHUwNWQwXHUwNWVhIHttaWN9IFx1MDVk
MS1VU0IgKFx1MDVkNFx1MDVlMFx1MDVlYVx1MDVkNVx1MDVlMFx1MDVkOVx1MDVkZCBcdTA1ZTJc
dTA1ZDVcdTA1ZDFcdTA1ZThcdTA1ZDlcdTA1ZGQpLiIsCiAgICAgICAgICAid2FpdCI6ICJtaWNf
dXNiX29uIgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRiXHUw
NWQxXHUwNWQ0IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUw
NWQ0XHUwNWUxXHUwNWU0XHUwNWU3LiB7bWljfSBcdTA1ZTZcdTA1ZThcdTA1ZDlcdTA1ZGEgXHUw
NWRjXHUwNWQ0XHUwNWQ5XHUwNWUyXHUwNWRjXHUwNWRkIFx1MDVlYVx1MDVkNVx1MDVkYSAxMCBc
dTA1ZTlcdTA1ZTBcdTA1ZDlcdTA1ZDVcdTA1ZWEgKFx1MDVkMFx1MDVkOVx1MDVkZiA1IFYgXHUw
NWQxXHUwNWRiXHUwNWQxXHUwNWRjKS4gXHUwNWQwXHUwNWRkIFx1MDVkY1x1MDVkMCBcdTA1ZTBc
dTA1ZTJcdTA1ZGNcdTA1ZGQsIFx1MDVlMlx1MDVkMVx1MDVkNVx1MDVlOCBcdTA1ZDFcdTA1ZDRc
dTA1ZDJcdTA1ZDNcdTA1ZThcdTA1ZDVcdTA1ZWEgXHUwNWRjXCJcdTA1ZGJcdTA1ZDFcdTA1ZGMg
XHUwNWU4XHUwNWQyXHUwNWQ5XHUwNWRjXCIuIiwKICAgICAgICAgICJ3YWl0IjogIm1pY19nb25l
IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWQzXHUw
NWRjXHUwNWU3IFx1MDVlOVx1MDVkNVx1MDVkMSBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUw
NWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNy4iLAogICAgICAgICAgIndh
aXQiOiAibWljX3VzYl9vbiIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJlYWNoIjogWwogICAg
ICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZTJc
dTA1ZDFcdTA1ZTg6IFx1MDVkNFx1MDVlMFx1MDVlYVx1MDVkNVx1MDVlMFx1MDVkOVx1MDVkZCBc
dTA1ZTJcdTA1ZDVcdTA1ZDFcdTA1ZThcdTA1ZDlcdTA1ZGQgXHUwNWQ1XHUwNWQwXHUwNWQ5XHUw
NWRmIDUgVi4gXHUwNWRjXHUwNWQ3XHUwNWU1IFwiXHUwNWQ0XHUwNWQxXHUwNWQwXCIuIiwKICAg
ICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfQogICAgICBdLAogICAgICAiZmluaXNoIjog
W10KICAgIH0sCiAgICB7CiAgICAgICJpZCI6ICJ4MDEtdXNiLWJpYXMiLAogICAgICAic3RhZ2Ui
OiAwLAogICAgICAidGl0bGUiOiAiXHUwNWQ2XHUwNWU4XHUwNWRkIFx1MDVlOVx1MDVkNFx1MDVk
Ylx1MDVkMVx1MDVkYyBcdTA1ZDRcdTA1ZDdcdTA1ZWFcdTA1ZDVcdTA1ZGEgXHUwNWUyXHUwNWU2
XHUwNWRlXHUwNWQ1IFx1MDVkZVx1MDVkNVx1MDVlMVx1MDVkOVx1MDVlMyIsCiAgICAgICJ3aHki
OiAiXHUwNWU3XHUwNWQ1XHUwNWQ1XHUwNWQ5IFx1MDVkNFx1MDVlMFx1MDVlYVx1MDVkNVx1MDVl
MFx1MDVkOVx1MDVkZCBcdTA1ZTlcdTA1ZGMgVVNCIFx1MDVkOVx1MDVkYlx1MDVkNVx1MDVkY1x1
MDVkOVx1MDVkZCBcdTA1ZGNcdTA1ZDRcdTA1ZDZcdTA1ZDlcdTA1ZGYgXHUwNWU3XHUwNWU2XHUw
NWVhIFx1MDVkNlx1MDVlOFx1MDVkZCBcdTA1ZGNcdTA1ZGNcdTA1ZDVcdTA1ZDcuIFx1MDVkZVx1
MDVkNVx1MDVkM1x1MDVkM1x1MDVkOVx1MDVkZCBcdTA1ZTJcdTA1ZGQgXHUwNWQ0XHUwNWRiXHUw
NWQxXHUwNWRjIFx1MDVkNVx1MDVkMVx1MDVkY1x1MDVlMlx1MDVkM1x1MDVkOVx1MDVkNSBcdTA1
ZGJcdTA1ZDNcdTA1ZDkgXHUwNWRjXHUwNWQzXHUwNWUyXHUwNWVhIFx1MDVkYlx1MDVkZVx1MDVk
NCBcdTA1ZGNcdTA1ZDRcdTA1ZTRcdTA1ZDdcdTA1ZDlcdTA1ZWEgXHUwNWRlXHUwNWRiXHUwNWRj
IFx1MDVkZVx1MDVkM1x1MDVkOVx1MDVkM1x1MDVlYSBcdTA1ZDZcdTA1ZThcdTA1ZGQgXHUwNWQx
XHUwNWQxXHUwNWQzXHUwNWQ5XHUwNWU3XHUwNWQ1XHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1
MDVlNy4iLAogICAgICAibW9kZSI6ICJwb3dlciIsCiAgICAgICJyZWNvcmQiOiBmYWxzZSwKICAg
ICAgInNldHRsZV9zIjogMTUsCiAgICAgICJnZWFyIjogWwogICAgICAgICJcdTA1ZTFcdTA1ZTRc
dTA1ZTciLAogICAgICAgICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1
ZDhcdTA1ZTggQSAoXHUwNWQ2XHUwNWU4XHUwNWRkKSIsCiAgICAgICAgIlx1MDVkZVx1MDVkNVx1
MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIChcdTA1ZGVcdTA1ZWFcdTA1ZDcp
IgogICAgICBdLAogICAgICAic2V0dXAiOiBbCiAgICAgICAgIlx1MDVlMVx1MDVlNFx1MDVlNyBc
dTA1ZDVcdTA1ZTlcdTA1ZTBcdTA1ZDkgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUw
NWRlXHUwNWQ4XHUwNWU4XHUwNWQ5XHUwNWRkIFx1MDVkYlx1MDVkZVx1MDVkNSBcdTA1ZDFcdTA1
ZGJcdTA1ZGMgXHUwNWQxXHUwNWQzXHUwNWQ5XHUwNWU3XHUwNWQ1XHUwNWVhIFx1MDVkNFx1MDVk
N1x1MDVlOVx1MDVkZVx1MDVkYy4gXHUwNWRiXHUwNWQxXHUwNWRjIFx1MDVkN1x1MDVlYVx1MDVk
NVx1MDVkYSBcdTA1ZGVcdTA1ZDdcdTA1ZDVcdTA1ZDFcdTA1ZTguIgogICAgICBdLAogICAgICAi
cGFyYW1zIjogewogICAgICAgICJsaW5rIjogInVzYiIsCiAgICAgICAgInJhZGlvIjogMCwKICAg
ICAgICAic3RyZWFtIjogMCwKICAgICAgICAiY3B1IjogMjQwLAogICAgICAgICJsZWQiOiAwLAog
ICAgICAgICJzcmMiOiAic2lsZW5jZSIKICAgICAgfSwKICAgICAgInN3ZWVwIjogbnVsbCwKICAg
ICAgInN0ZXBfcyI6IDEwLAogICAgICAic2lnbmFsIjogIm5vbmUiLAogICAgICAibWV0cmljcyI6
IFsKICAgICAgICAidGVtcF9jIgogICAgICBdLAogICAgICAibWFudWFsIjogWwogICAgICAgICJt
QV9hdmciLAogICAgICAgICJWIiwKICAgICAgICAibm90ZXMiCiAgICAgIF0sCiAgICAgICJwcmVw
IjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkYlx1MDVkMVx1MDVkNCBcdTA1
ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVl
NFx1MDVlNyAoT1VUUFVUIE9GRikuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAg
fSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGJcdTA1ZDVcdTA1ZDVcdTA1ZGYg
XHUwNWQxXHUwNWUxXHUwNWU0XHUwNWU3IDMuOTAgViBcdTA1ZDVcdTA1ZDRcdTA1ZDJcdTA1ZDFc
dTA1ZGNcdTA1ZWEgXHUwNWQ2XHUwNWU4XHUwNWRkIDAuNTAgQS4iLAogICAgICAgICAgIndhaXQi
OiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkZVx1
MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBOiBcdTA1ZDdcdTA1ZDVc
dTA1ZDggXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVkY1x1MDVlOVx1MDVlN1x1MDVlMiBt
QSwgXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVlOVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZGNcdTA1
ZTlcdTA1ZTdcdTA1ZTIgQ09NLiBcdTA1ZDdcdTA1ZDVcdTA1ZDJcdTA1ZDQgXHUwNWUyXHUwNWRj
IG1BIERDLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewog
ICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkMFx1MDVkM1x1MDVkNVx1
MDVkZCBcdTA1ZTlcdTA1ZGMgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3ICgrKSBcdTA1ZDBcdTA1
ZGMgXHUwNWU5XHUwNWU3XHUwNWUyIG1BIFx1MDVlOVx1MDVkYyBcdTA1ZGVcdTA1ZDVcdTA1ZGNc
dTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQS4iLAogICAgICAgICAgIndhaXQiOiAibmV4
dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkNVx1
MDVkOCBcdTA1ZGUtQ09NIFx1MDVlOVx1MDVkYyBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1
ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZDBcdTA1ZGMgXHUwNWU0XHUwNWQzIEJBVCsgXHUw
NWQxXHUwNWQyXHUwNWQxIHttaWN9LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAg
IH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVl
OVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZTlcdTA1ZGMgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3
IChcdTIyMTIpIFx1MDVkMFx1MDVkYyBcdTA1ZTRcdTA1ZDMgQkFUXHUyMjEyIFx1MDVkMVx1MDVk
Mlx1MDVkMSB7bWljfS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAg
ICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1
MDVkZVx1MDVkOFx1MDVlOCBCOiBcdTA1ZDdcdTA1ZDVcdTA1ZDJcdTA1ZDQgXHUwNWUyXHUwNWRj
IFYgREMuIFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWUy
XHUwNWRjIEJBVCssIFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTgg
XHUwNWUyXHUwNWRjIEJBVFx1MjIxMiBcdTA1ZTlcdTA1ZGMge21pY30uIiwKICAgICAgICAgICJ3
YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1
ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWRiXHUwNWQxXHUwNWRjIFx1MDVkNFx1MDVk
N1x1MDVlYVx1MDVkNVx1MDVkYSBcdTA1ZGVcdTA1ZDdcdTA1ZDFcdTA1ZTggXHUwNWQwXHUwNWVh
IHttaWN9IFx1MDVkYy1CQi4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIsCiAgICAgICAgICAi
Y2FibGUiOiAiY3V0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUw
NWQwXHUwNWRkIFx1MDVkYlx1MDVkMVx1MDVkYyBVU0IgXHUwNWRlXHUwNWQ3XHUwNWQ1XHUwNWQx
XHUwNWU4IFx1MDVkYy17bWljfSwgXHUwNWUwXHUwNWVhXHUwNWU3IFx1MDVkMFx1MDVkNVx1MDVl
YVx1MDVkNS4iLAogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vZmYiLAogICAgICAgICAgImNh
YmxlIjogInJlZ3VsYXIiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJc
dTA1ZDRcdTA1ZDNcdTA1ZGNcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1
MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBPTikuIFx1MDVkZVx1
MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIFx1MDVlNlx1MDVlOFx1
MDVkOVx1MDVkYSBcdTA1ZGNcdTA1ZDRcdTA1ZThcdTA1ZDBcdTA1ZDVcdTA1ZWEgMy44NSBcdTA1
ZTJcdTA1ZDMgMy45NSBWLiIsCiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29uIiwKICAgICAg
ICAgICJjYWJsZSI6ICJjdXQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6
ICJcdTA1ZDRcdTA1ZDNcdTA1ZGNcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVk
OVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBPTikuIFx1MDVk
ZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIFx1MDVlNlx1MDVl
OFx1MDVkOVx1MDVkYSBcdTA1ZGNcdTA1ZDRcdTA1ZThcdTA1ZDBcdTA1ZDVcdTA1ZWEgMy44NSBc
dTA1ZTJcdTA1ZDMgMy45NSBWLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IiwKICAgICAgICAg
ICJjYWJsZSI6ICJyZWd1bGFyIgogICAgICAgIH0KICAgICAgXSwKICAgICAgImVhY2giOiBbCiAg
ICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQxXHUwNWQ2XHUwNWRlXHUwNWRmIFx1MDVk
NFx1MDVlMVx1MDVlNFx1MDVkOVx1MDVlOFx1MDVkNCAoMTAgXHUwNWU5XHUwNWUwXHUwNWQ5XHUw
NWQ1XHUwNWVhKSBcdTA1ZDRcdTA1ZTFcdTA1ZWFcdTA1ZGJcdTA1ZGMgXHUwNWUyXHUwNWRjIFx1
MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIFx1MDVkNVx1
MDVkNlx1MDVkYlx1MDVkNVx1MDVlOCBcdTA1ZTJcdTA1ZThcdTA1ZGEgXHUwNWRlXHUwNWRlXHUw
NWQ1XHUwNWU2XHUwNWUyLiBcdTA1ZDFcdTA1ZTFcdTA1ZDVcdTA1ZTMgXHUwNWQ0XHUwNWU3XHUw
NWRjXHUwNWQzIFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNSAobUEpIFx1MDVkNVx1MDVkMFx1MDVl
YSBcdTA1ZDRcdTA1ZGVcdTA1ZWFcdTA1ZDcgXHUwNWRlXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4
XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIgKFYpLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0
IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImZpbmlzaCI6IFsKICAgICAgICB7CiAgICAgICAg
ICAidGV4dCI6ICJcdTA1ZTBcdTA1ZWFcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVkYlx1
MDVkMVx1MDVkYyBcdTA1ZDRcdTA1ZDdcdTA1ZWFcdTA1ZDVcdTA1ZGEgXHUwNWRlLXttaWN9LiIs
CiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29mZiIKICAgICAgICB9LAogICAgICAgIHsKICAg
ICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVlMVx1MDVlYVx1MDVkYlx1MDVkYyBcdTA1ZTJcdTA1
ZGMgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgMTAg
XHUwNWU5XHUwNWUwXHUwNWQ5XHUwNWQ1XHUwNWVhLiBcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDMg
XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVkZVx1MDVkZVx1MDVkNVx1MDVlNlx1MDVlMiBcdTA1ZDFc
dTA1ZDRcdTA1ZTJcdTA1ZThcdTA1ZDVcdTA1ZWEgXHUwNWU5XHUwNWRjIFx1MDVkNFx1MDVlNlx1
MDVlMlx1MDVkMyBcdTA1ZDFcdTA1ZDhcdTA1ZDFcdTA1ZGNcdTA1ZWEgXHUwNWQ0XHUwNWVhXHUw
NWQ1XHUwNWU2XHUwNWQwXHUwNWQ1XHUwNWVhIChcIlx1MDVkMVx1MDVkY1x1MDVkOSBcdTA1ZGJc
dTA1ZDFcdTA1ZGM6IC4uLiBtQVwiKS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAg
ICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1
ZTlcdTA1ZDVcdTA1ZDEgXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVkYlx1MDVkMVx1MDVkYyBcdTA1
ZDRcdTA1ZDdcdTA1ZWFcdTA1ZDVcdTA1ZGEgXHUwNWRjLXttaWN9LiIsCiAgICAgICAgICAid2Fp
dCI6ICJtaWNfdXNiX29uIgogICAgICAgIH0KICAgICAgXQogICAgfSwKICAgIHsKICAgICAgImlk
IjogInAwMS1iYXNlbGluZS1yYWRpby1vZmYiLAogICAgICAic3RhZ2UiOiAxLAogICAgICAidGl0
bGUiOiAiXHUwNWQ2XHUwNWU4XHUwNWRkIFx1MDVkMVx1MDVlMVx1MDVkOVx1MDVlMTogXHUwNWU4
XHUwNWQzXHUwNWQ5XHUwNWQ1IFx1MDVkYlx1MDVkMVx1MDVkNVx1MDVkOSwgXHUwNWQxXHUwNWRj
XHUwNWQ5IFx1MDVlOVx1MDVkOVx1MDVkM1x1MDVkNVx1MDVlOCIsCiAgICAgICJ3aHkiOiAiXHUw
NWRiXHUwNWRlXHUwNWQ0IHttaWN9IFx1MDVlNlx1MDVkNVx1MDVlOFx1MDVkYSBcdTA1ZGJcdTA1
ZTlcdTA1ZDRcdTA1ZThcdTA1ZDNcdTA1ZDlcdTA1ZDUgXHUwNWQ1XHUwNWQ0XHUwNWQwXHUwNWQ1
XHUwNWQzXHUwNWQ5XHUwNWQ1IFx1MDVkYlx1MDVkMVx1MDVkNVx1MDVkOVx1MDVkOVx1MDVkZC4g
XHUwNWQ2XHUwNWQ1IFx1MDVlMFx1MDVlN1x1MDVkNVx1MDVkM1x1MDVlYSBcdTA1ZDRcdTA1ZDBc
dTA1ZTRcdTA1ZTEgXHUwNWU5XHUwNWRiXHUwNWRjIFx1MDVkZVx1MDVkM1x1MDVkOVx1MDVkM1x1
MDVlYSBcdTA1ZDZcdTA1ZThcdTA1ZGQgXHUwNWQwXHUwNWQ3XHUwNWU4XHUwNWVhIFx1MDVlMFx1
MDVkZVx1MDVkM1x1MDVkM1x1MDVlYSBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDQuIiwKICAgICAg
Im1vZGUiOiAicG93ZXIiLAogICAgICAicmVjb3JkIjogZmFsc2UsCiAgICAgICJzZXR0bGVfcyI6
IDE1LAogICAgICAiZ2VhciI6IFsKICAgICAgICAiXHUwNWUxXHUwNWU0XHUwNWU3IiwKICAgICAg
ICAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgKFx1
MDVkNlx1MDVlOFx1MDVkZCkiLAogICAgICAgICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1
ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiAoXHUwNWRlXHUwNWVhXHUwNWQ3KSIKICAgICAgXSwKICAg
ICAgInNldHVwIjogWwogICAgICAgICJcdTA1ZTFcdTA1ZTRcdTA1ZTcgMy45MCBWIFx1MDVkM1x1
MDVlOFx1MDVkYSBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1
ZTggQSBcdTA1ZDBcdTA1ZGMgQkFUKy9CQVRcdTIyMTIsIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVk
OFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIFx1MDVlMlx1MDVkYyBcdTA1ZDRcdTA1ZTRcdTA1
ZDNcdTA1ZDlcdTA1ZGQuIgogICAgICBdLAogICAgICAicGFyYW1zIjogewogICAgICAgICJsaW5r
IjogInVzYiIsCiAgICAgICAgInJhZGlvIjogMCwKICAgICAgICAic3RyZWFtIjogMCwKICAgICAg
ICAiY3B1IjogMjQwLAogICAgICAgICJsZWQiOiAwLAogICAgICAgICJzcmMiOiAic2lsZW5jZSIK
ICAgICAgfSwKICAgICAgInN3ZWVwIjogbnVsbCwKICAgICAgInN0ZXBfcyI6IDEwLAogICAgICAi
c2lnbmFsIjogIm5vbmUiLAogICAgICAibWV0cmljcyI6IFsKICAgICAgICAidGVtcF9jIiwKICAg
ICAgICAiaGVhcCIKICAgICAgXSwKICAgICAgIm1hbnVhbCI6IFsKICAgICAgICAibUFfYXZnIiwK
ICAgICAgICAiViIsCiAgICAgICAgIm5vdGVzIgogICAgICBdLAogICAgICAicHJlcCI6IFsKICAg
ICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGJcdTA1ZDFcdTA1ZDQgXHUwNWQwXHUwNWVh
IFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcg
KE9VVFBVVCBPRkYpLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAg
ICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRiXHUwNWQ1XHUwNWQ1XHUwNWRmIFx1MDVkMVx1
MDVlMVx1MDVlNFx1MDVlNyAzLjkwIFYgXHUwNWQ1XHUwNWQ0XHUwNWQyXHUwNWQxXHUwNWRjXHUw
NWVhIFx1MDVkNlx1MDVlOFx1MDVkZCAwLjUwIEEuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQi
CiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGVcdTA1ZDVcdTA1
ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQTogXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1
MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZGNcdTA1ZTlcdTA1ZTdcdTA1ZTIgbUEsIFx1MDVk
N1x1MDVkNVx1MDVkOCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWRjXHUwNWU5XHUwNWU3
XHUwNWUyIENPTS4gXHUwNWQ3XHUwNWQ1XHUwNWQyXHUwNWQ0IFx1MDVlMlx1MDVkYyBtQSBEQy4i
LAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAg
ICJ0ZXh0IjogIlx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUw
NWU5XHUwNWRjIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoKykgXHUwNWQwXHUwNWRjIFx1MDVl
OVx1MDVlN1x1MDVlMiBtQSBcdTA1ZTlcdTA1ZGMgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUw
NWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAg
ICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUw
NWRlLUNPTSBcdTA1ZTlcdTA1ZGMgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRl
XHUwNWQ4XHUwNWU4IEEgXHUwNWQwXHUwNWRjIFx1MDVlNFx1MDVkMyBCQVQrIFx1MDVkMVx1MDVk
Mlx1MDVkMSB7bWljfS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAg
ICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZTlcdTA1ZDdc
dTA1ZDVcdTA1ZTggXHUwNWU5XHUwNWRjIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoXHUyMjEy
KSBcdTA1ZDBcdTA1ZGMgXHUwNWU0XHUwNWQzIEJBVFx1MjIxMiBcdTA1ZDFcdTA1ZDJcdTA1ZDEg
e21pY30uIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAg
ICAgICAgICAidGV4dCI6ICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1
ZDhcdTA1ZTggQjogXHUwNWQ3XHUwNWQ1XHUwNWQyXHUwNWQ0IFx1MDVlMlx1MDVkYyBWIERDLiBc
dTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVlMlx1MDVkYyBC
QVQrLCBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVlMlx1
MDVkYyBCQVRcdTIyMTIgXHUwNWU5XHUwNWRjIHttaWN9LiIsCiAgICAgICAgICAid2FpdCI6ICJu
ZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ1XHUwNWQz
XHUwNWQwIFx1MDVlOVx1MDVkNFx1MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZDRcdTA1ZDdcdTA1ZWFc
dTA1ZDVcdTA1ZGEgXHUwNWRlXHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVkMFx1MDVlYSB7bWljfSBc
dTA1ZGMtQkIuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiLAogICAgICAgICAgImNhYmxlIjog
ImN1dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkMFx1MDVk
ZCBcdTA1ZGJcdTA1ZDFcdTA1ZGMgVVNCIFx1MDVkZVx1MDVkN1x1MDVkNVx1MDVkMVx1MDVlOCBc
dTA1ZGMte21pY30sIFx1MDVlMFx1MDVlYVx1MDVlNyBcdTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDUu
IiwKICAgICAgICAgICJ3YWl0IjogIm1pY191c2Jfb2ZmIiwKICAgICAgICAgICJjYWJsZSI6ICJy
ZWd1bGFyIgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUw
NWQzXHUwNWRjXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1
ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChPVVRQVVQgT04pLiBcdTA1ZGVcdTA1ZDVcdTA1
ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiBcdTA1ZTZcdTA1ZThcdTA1ZDlcdTA1
ZGEgXHUwNWRjXHUwNWQ0XHUwNWU4XHUwNWQwXHUwNWQ1XHUwNWVhIDMuODUgXHUwNWUyXHUwNWQz
IDMuOTUgVi4iLAogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vbiIsCiAgICAgICAgICAiY2Fi
bGUiOiAiY3V0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0
XHUwNWQzXHUwNWRjXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBc
dTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChPVVRQVVQgT04pLiBcdTA1ZGVcdTA1ZDVc
dTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiBcdTA1ZTZcdTA1ZThcdTA1ZDlc
dTA1ZGEgXHUwNWRjXHUwNWQ0XHUwNWU4XHUwNWQwXHUwNWQ1XHUwNWVhIDMuODUgXHUwNWUyXHUw
NWQzIDMuOTUgVi4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIsCiAgICAgICAgICAiY2FibGUi
OiAicmVndWxhciIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJlYWNoIjogWwogICAgICAgIHsK
ICAgICAgICAgICJ0ZXh0IjogIlx1MDVkMVx1MDVkNlx1MDVkZVx1MDVkZiBcdTA1ZDRcdTA1ZTFc
dTA1ZTRcdTA1ZDlcdTA1ZThcdTA1ZDQgKDEwIFx1MDVlOVx1MDVlMFx1MDVkOVx1MDVkNVx1MDVl
YSkgXHUwNWQ0XHUwNWUxXHUwNWVhXHUwNWRiXHUwNWRjIFx1MDVlMlx1MDVkYyBcdTA1ZGVcdTA1
ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZDVcdTA1ZDZcdTA1
ZGJcdTA1ZDVcdTA1ZTggXHUwNWUyXHUwNWU4XHUwNWRhIFx1MDVkZVx1MDVkZVx1MDVkNVx1MDVl
Nlx1MDVlMi4gXHUwNWQxXHUwNWUxXHUwNWQ1XHUwNWUzIFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVk
MyBcdTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDUgKG1BKSBcdTA1ZDVcdTA1ZDBcdTA1ZWEgXHUwNWQ0
XHUwNWRlXHUwNWVhXHUwNWQ3IFx1MDVkZVx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1
MDVkZVx1MDVkOFx1MDVlOCBCIChWKS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAg
ICB9CiAgICAgIF0sCiAgICAgICJmaW5pc2giOiBbXQogICAgfSwKICAgIHsKICAgICAgImlkIjog
InAwMi1jcHUtbWh6LWlkbGUiLAogICAgICAic3RhZ2UiOiAxLAogICAgICAidGl0bGUiOiAiXHUw
NWQ2XHUwNWU4XHUwNWRkIFx1MDVkZVx1MDVkNVx1MDVkYyBcdTA1ZWFcdTA1ZDNcdTA1ZTggQ1BV
IChcdTA1ZThcdTA1ZDNcdTA1ZDlcdTA1ZDUgXHUwNWRiXHUwNWQxXHUwNWQ1XHUwNWQ5KSIsCiAg
ICAgICJ3aHkiOiAiXHUwNWRiXHUwNWRlXHUwNWQ0IFx1MDVkN1x1MDVkNVx1MDVlMVx1MDVkYlx1
MDVlYSBcdTA1ZDRcdTA1ZDVcdTA1ZThcdTA1ZDNcdTA1ZWEgXHUwNWU5XHUwNWUyXHUwNWQ1XHUw
NWRmIFx1MDVkNC1DUFUgXHUwNWRiXHUwNWU5XHUwNWQwXHUwNWQ5XHUwNWRmIFx1MDVlOFx1MDVk
M1x1MDVkOVx1MDVkNS4gXHUwNWU3XHUwNWQ1XHUwNWQxXHUwNWUyIFx1MDVkMFx1MDVkZCBcdTA1
ZGNcdTA1ZDRcdTA1ZTlcdTA1ZWFcdTA1ZGVcdTA1ZTkgXHUwNWQxLTgwIFx1MDVkMFx1MDVkNSAx
NjAgTUh6IFx1MDVkMVx1MDVlNFx1MDVlOFx1MDVkNVx1MDVlNFx1MDVkOVx1MDVkYyBcdTA1ZDdc
dTA1ZTFcdTA1ZGJcdTA1ZDVcdTA1ZTBcdTA1ZDkuIiwKICAgICAgIm1vZGUiOiAicG93ZXIiLAog
ICAgICAicmVjb3JkIjogZmFsc2UsCiAgICAgICJzZXR0bGVfcyI6IDE1LAogICAgICAiZ2VhciI6
IFsKICAgICAgICAiXHUwNWUxXHUwNWU0XHUwNWU3IiwKICAgICAgICAiXHUwNWRlXHUwNWQ1XHUw
NWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgKFx1MDVkNlx1MDVlOFx1MDVkZCki
LAogICAgICAgICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1
ZTggQiAoXHUwNWRlXHUwNWVhXHUwNWQ3KSIKICAgICAgXSwKICAgICAgInNldHVwIjogWwogICAg
ICAgICJcdTA1ZGJcdTA1ZGVcdTA1ZDUgcDAxOiBcdTA1ZTFcdTA1ZTRcdTA1ZTcgMy45MCBWIFx1
MDVkM1x1MDVlOFx1MDVkYSBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1
ZDhcdTA1ZTggQSwgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUw
NWU4IEIgXHUwNWUyXHUwNWRjIFx1MDVkNFx1MDVlNFx1MDVkM1x1MDVkOVx1MDVkZC4iCiAgICAg
IF0sCiAgICAgICJwYXJhbXMiOiB7CiAgICAgICAgImxpbmsiOiAidXNiIiwKICAgICAgICAicmFk
aW8iOiAwLAogICAgICAgICJzdHJlYW0iOiAwLAogICAgICAgICJsZWQiOiAwLAogICAgICAgICJz
cmMiOiAic2lsZW5jZSIKICAgICAgfSwKICAgICAgInN3ZWVwIjogewogICAgICAgICJrZXkiOiAi
Y3B1IiwKICAgICAgICAidmFsdWVzIjogWwogICAgICAgICAgODAsCiAgICAgICAgICAxNjAsCiAg
ICAgICAgICAyNDAKICAgICAgICBdCiAgICAgIH0sCiAgICAgICJzdGVwX3MiOiAxMCwKICAgICAg
InNpZ25hbCI6ICJub25lIiwKICAgICAgIm1ldHJpY3MiOiBbCiAgICAgICAgInRlbXBfYyIKICAg
ICAgXSwKICAgICAgIm1hbnVhbCI6IFsKICAgICAgICAibUFfYXZnIiwKICAgICAgICAiViIsCiAg
ICAgICAgIm5vdGVzIgogICAgICBdLAogICAgICAicHJlcCI6IFsKICAgICAgICB7CiAgICAgICAg
ICAidGV4dCI6ICJcdTA1ZGJcdTA1ZDFcdTA1ZDQgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1
MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBPRkYpLiIs
CiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAg
InRleHQiOiAiXHUwNWRiXHUwNWQ1XHUwNWQ1XHUwNWRmIFx1MDVkMVx1MDVlMVx1MDVlNFx1MDVl
NyAzLjkwIFYgXHUwNWQ1XHUwNWQ0XHUwNWQyXHUwNWQxXHUwNWRjXHUwNWVhIFx1MDVkNlx1MDVl
OFx1MDVkZCAwLjUwIEEuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAg
ICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlc
dTA1ZGVcdTA1ZDhcdTA1ZTggQTogXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkMFx1MDVkM1x1MDVk
NVx1MDVkZCBcdTA1ZGNcdTA1ZTlcdTA1ZTdcdTA1ZTIgbUEsIFx1MDVkN1x1MDVkNVx1MDVkOCBc
dTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWRjXHUwNWU5XHUwNWU3XHUwNWUyIENPTS4gXHUw
NWQ3XHUwNWQ1XHUwNWQyXHUwNWQ0IFx1MDVlMlx1MDVkYyBtQSBEQy4iLAogICAgICAgICAgIndh
aXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVk
N1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWU5XHUwNWRjIFx1MDVk
NFx1MDVlMVx1MDVlNFx1MDVlNyAoKykgXHUwNWQwXHUwNWRjIFx1MDVlOVx1MDVlN1x1MDVlMiBt
QSBcdTA1ZTlcdTA1ZGMgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4
XHUwNWU4IEEuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7
CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWRlLUNPTSBcdTA1ZTlc
dTA1ZGMgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEg
XHUwNWQwXHUwNWRjIFx1MDVlNFx1MDVkMyBCQVQrIFx1MDVkMVx1MDVkMlx1MDVkMSB7bWljfS4i
LAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAg
ICJ0ZXh0IjogIlx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUw
NWU5XHUwNWRjIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoXHUyMjEyKSBcdTA1ZDBcdTA1ZGMg
XHUwNWU0XHUwNWQzIEJBVFx1MjIxMiBcdTA1ZDFcdTA1ZDJcdTA1ZDEge21pY30uIiwKICAgICAg
ICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6
ICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQjogXHUw
NWQ3XHUwNWQ1XHUwNWQyXHUwNWQ0IFx1MDVlMlx1MDVkYyBWIERDLiBcdTA1ZDdcdTA1ZDVcdTA1
ZDggXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVlMlx1MDVkYyBCQVQrLCBcdTA1ZDdcdTA1
ZDVcdTA1ZDggXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVlMlx1MDVkYyBCQVRcdTIyMTIg
XHUwNWU5XHUwNWRjIHttaWN9LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0s
CiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ1XHUwNWQzXHUwNWQwIFx1MDVlOVx1
MDVkNFx1MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZDRcdTA1ZDdcdTA1ZWFcdTA1ZDVcdTA1ZGEgXHUw
NWRlXHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVkMFx1MDVlYSB7bWljfSBcdTA1ZGMtQkIuIiwKICAg
ICAgICAgICJ3YWl0IjogIm5leHQiLAogICAgICAgICAgImNhYmxlIjogImN1dCIKICAgICAgICB9
LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkMFx1MDVkZCBcdTA1ZGJcdTA1ZDFc
dTA1ZGMgVVNCIFx1MDVkZVx1MDVkN1x1MDVkNVx1MDVkMVx1MDVlOCBcdTA1ZGMte21pY30sIFx1
MDVlMFx1MDVlYVx1MDVlNyBcdTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDUuIiwKICAgICAgICAgICJ3
YWl0IjogIm1pY191c2Jfb2ZmIiwKICAgICAgICAgICJjYWJsZSI6ICJyZWd1bGFyIgogICAgICAg
IH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWQzXHUwNWRjXHUwNWU3
IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUx
XHUwNWU0XHUwNWU3IChPVVRQVVQgT04pLiBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlc
dTA1ZGVcdTA1ZDhcdTA1ZTggQiBcdTA1ZTZcdTA1ZThcdTA1ZDlcdTA1ZGEgXHUwNWRjXHUwNWQ0
XHUwNWU4XHUwNWQwXHUwNWQ1XHUwNWVhIDMuODUgXHUwNWUyXHUwNWQzIDMuOTUgVi4iLAogICAg
ICAgICAgIndhaXQiOiAibWljX3VzYl9vbiIsCiAgICAgICAgICAiY2FibGUiOiAiY3V0IgogICAg
ICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWQzXHUwNWRjXHUw
NWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUw
NWUxXHUwNWU0XHUwNWU3IChPVVRQVVQgT04pLiBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1
ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiBcdTA1ZTZcdTA1ZThcdTA1ZDlcdTA1ZGEgXHUwNWRjXHUw
NWQ0XHUwNWU4XHUwNWQwXHUwNWQ1XHUwNWVhIDMuODUgXHUwNWUyXHUwNWQzIDMuOTUgVi4iLAog
ICAgICAgICAgIndhaXQiOiAibmV4dCIsCiAgICAgICAgICAiY2FibGUiOiAicmVndWxhciIKICAg
ICAgICB9CiAgICAgIF0sCiAgICAgICJlYWNoIjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0
IjogIlx1MDVkMVx1MDVkNlx1MDVkZVx1MDVkZiBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZDlcdTA1
ZThcdTA1ZDQgKDEwIFx1MDVlOVx1MDVlMFx1MDVkOVx1MDVkNVx1MDVlYSkgXHUwNWQ0XHUwNWUx
XHUwNWVhXHUwNWRiXHUwNWRjIFx1MDVlMlx1MDVkYyBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhc
dTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZDVcdTA1ZDZcdTA1ZGJcdTA1ZDVcdTA1ZTgg
XHUwNWUyXHUwNWU4XHUwNWRhIFx1MDVkZVx1MDVkZVx1MDVkNVx1MDVlNlx1MDVlMi4gXHUwNWQx
XHUwNWUxXHUwNWQ1XHUwNWUzIFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkMyBcdTA1ZDBcdTA1ZDVc
dTA1ZWFcdTA1ZDUgKG1BKSBcdTA1ZDVcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWRlXHUwNWVhXHUw
NWQ3IFx1MDVkZVx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVl
OCBCIChWKS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAg
ICAgICJmaW5pc2giOiBbXQogICAgfSwKICAgIHsKICAgICAgImlkIjogInAwMy1ib290LWlucnVz
aCIsCiAgICAgICJzdGFnZSI6IDEsCiAgICAgICJ0aXRsZSI6ICJcdTA1ZDRcdTA1ZDNcdTA1ZGNc
dTA1ZTdcdTA1ZDQ6IFx1MDVlOVx1MDVlN1x1MDVkOVx1MDVlMlx1MDVlYSBcdTA1ZGVcdTA1ZWFc
dTA1ZDcgXHUwNWQ1XHUwNWQ2XHUwNWRlXHUwNWRmIFx1MDVlMlx1MDVkMyBcdTA1ZDdcdTA1ZDlc
dTA1ZDFcdTA1ZDVcdTA1ZTgiLAogICAgICAid2h5IjogIlx1MDVkMVx1MDVkNFx1MDVkM1x1MDVk
Y1x1MDVlN1x1MDVkNCBcdTA1ZDRcdTA1ZThcdTA1ZDNcdTA1ZDlcdTA1ZDUgXHUwNWUyXHUwNWQ1
XHUwNWU5XHUwNWQ0IFx1MDVkYlx1MDVkOVx1MDVkNVx1MDVkYyBcdTA1ZDVcdTA1ZGVcdTA1ZDVc
dTA1ZTlcdTA1ZGEgXHUwNWU0XHUwNWU4XHUwNWU1IFx1MDVkNlx1MDVlOFx1MDVkZCBcdTA1ZTlc
dTA1ZGVcdTA1ZDVcdTA1ZThcdTA1ZDlcdTA1ZDMgXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVkZVx1
MDVlYVx1MDVkNyBcdTA1ZGNcdTA1ZThcdTA1ZDJcdTA1ZTIuIFx1MDVkMFx1MDVkZCBcdTA1ZDRc
dTA1ZTlcdTA1ZTdcdTA1ZDlcdTA1ZTJcdTA1ZDQgXHUwNWUyXHUwNWRlXHUwNWQ1XHUwNWU3XHUw
NWQ0LCBcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZDQgXHUwNWU3XHUwNWQ4XHUwNWUwXHUw
NWQ0IFx1MDVlYVx1MDVkMFx1MDVlYVx1MDVkN1x1MDVkYyBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUw
NWRjXHUwNWQ1XHUwNWQ3IFx1MDVkMVx1MDVkY1x1MDVkNVx1MDVkY1x1MDVkMFx1MDVkNDsgXHUw
NWQ2XHUwNWQ0IFx1MDVlN1x1MDVkNVx1MDVkMVx1MDVlMiBcdTA1ZDBcdTA1ZDlcdTA1ZDZcdTA1
ZDUgXHUwNWUxXHUwNWQ1XHUwNWRjXHUwNWRjXHUwNWQ0IFx1MDVkZVx1MDVlMVx1MDVlNFx1MDVk
OVx1MDVlN1x1MDVkNC4iLAogICAgICAibW9kZSI6ICJwb3dlciIsCiAgICAgICJyZWNvcmQiOiB0
cnVlLAogICAgICAic2V0dGxlX3MiOiAyLAogICAgICAicmVwZWF0IjogMywKICAgICAgImdlYXIi
OiBbCiAgICAgICAgIlx1MDVlMVx1MDVlNFx1MDVlNyIsCiAgICAgICAgIlx1MDVlMVx1MDVlN1x1
MDVkNVx1MDVlNCArIFx1MDVlNFx1MDVlOFx1MDVkNVx1MDVkMSIsCiAgICAgICAgIlx1MDVkZVx1
MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIChcdTA1ZGVcdTA1ZWFc
dTA1ZDcpIgogICAgICBdLAogICAgICAic2V0dXAiOiBbCiAgICAgICAgIlx1MDVlMVx1MDVlNFx1
MDVlNyAzLjkwIFYgXHUwNWUyXHUwNWRjIEJBVCsvQkFUXHUyMjEyLCBcdTA1ZTFcdTA1ZTdcdTA1
ZDVcdTA1ZTQgXHUwNWUyXHUwNWRjIFx1MDVkNFx1MDVlNFx1MDVkM1x1MDVkOVx1MDVkZCwge2Rv
bmdsZX0gXHUwNWQxLUJCLiIKICAgICAgXSwKICAgICAgInBhcmFtcyI6IHsKICAgICAgICAibGlu
ayI6ICJlc3Bub3ciLAogICAgICAgICJyYWRpbyI6IDEsCiAgICAgICAgInN0cmVhbSI6IDEsCiAg
ICAgICAgInR4cHdyIjogMjAsCiAgICAgICAgImNwdSI6IDI0MAogICAgICB9LAogICAgICAic3dl
ZXAiOiBudWxsLAogICAgICAic3RlcF9zIjogMTAsCiAgICAgICJzaWduYWwiOiAibm9uZSIsCiAg
ICAgICJtZXRyaWNzIjogWwogICAgICAgICJyc3NpX2F2ZyIsCiAgICAgICAgImxvc3NfcGN0Igog
ICAgICBdLAogICAgICAibWFudWFsIjogWwogICAgICAgICJWX3NhZyIsCiAgICAgICAgIm5vdGVz
IgogICAgICBdLAogICAgICAicHJlcCI6IFsKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJc
dTA1ZGJcdTA1ZDFcdTA1ZDQgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1
MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBPRkYpLiIsCiAgICAgICAgICAi
d2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUw
NWRiXHUwNWQ1XHUwNWQ1XHUwNWRmIFx1MDVkMVx1MDVlMVx1MDVlNFx1MDVlNyAzLjkwIFYgXHUw
NWQ1XHUwNWQ0XHUwNWQyXHUwNWQxXHUwNWRjXHUwNWVhIFx1MDVkNlx1MDVlOFx1MDVkZCAwLjUw
IEEuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAg
ICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRk
IFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKCspIFx1MDVkMFx1MDVkYyBC
QVQrIFx1MDVkMVx1MDVkMlx1MDVkMSB7bWljfS4gXHUwNWQwXHUwNWRkIFx1MDVkZVx1MDVkNVx1
MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIFx1MDVlMlx1MDVkM1x1MDVkOVx1
MDVkOVx1MDVkZiBcdTA1ZDFcdTA1ZDhcdTA1ZDVcdTA1ZTggXHUwNWRlXHUwNWQxXHUwNWQzXHUw
NWQ5XHUwNWU3XHUwNWQ0IFx1MDVlN1x1MDVkNVx1MDVkM1x1MDVkZVx1MDVlYSwgXHUwNWQ0XHUw
NWU5XHUwNWQwXHUwNWU4IFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNS4iLAogICAgICAgICAgIndh
aXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVk
N1x1MDVkNVx1MDVkOCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWU5XHUwNWRjIFx1MDVk
NFx1MDVlMVx1MDVlNFx1MDVlNyAoXHUyMjEyKSBcdTA1ZDBcdTA1ZGMgXHUwNWU0XHUwNWQzIEJB
VFx1MjIxMiBcdTA1ZDFcdTA1ZDJcdTA1ZDEge21pY30uIiwKICAgICAgICAgICJ3YWl0IjogIm5l
eHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNc
dTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWRiXHUwNWQxXHUwNWRjIFx1MDVkNFx1MDVkN1x1MDVlYVx1
MDVkNVx1MDVkYSBcdTA1ZGVcdTA1ZDdcdTA1ZDFcdTA1ZTggXHUwNWQwXHUwNWVhIHttaWN9IFx1
MDVkYy1CQi4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIsCiAgICAgICAgICAiY2FibGUiOiAi
Y3V0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQwXHUwNWRk
IFx1MDVkYlx1MDVkMVx1MDVkYyBVU0IgXHUwNWRlXHUwNWQ3XHUwNWQ1XHUwNWQxXHUwNWU4IFx1
MDVkYy17bWljfSwgXHUwNWUwXHUwNWVhXHUwNWU3IFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNS4i
LAogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vZmYiLAogICAgICAgICAgImNhYmxlIjogInJl
Z3VsYXIiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGVcdTA1
ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQjogXHUwNWQ3XHUwNWQ1XHUw
NWQyXHUwNWQ0IFx1MDVlMlx1MDVkYyBWIERDLiBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQwXHUw
NWQzXHUwNWQ1XHUwNWRkIFx1MDVlMlx1MDVkYyBCQVQrLCBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUw
NWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVlMlx1MDVkYyBCQVRcdTIyMTIgXHUwNWU5XHUwNWRj
IHttaWN9LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewog
ICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWQzXHUwNWRjXHUwNWU3IFx1MDVkMFx1MDVlYSBc
dTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChP
VVRQVVQgT04pLiBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1
ZTggQiBcdTA1ZTZcdTA1ZThcdTA1ZDlcdTA1ZGEgXHUwNWRjXHUwNWQ0XHUwNWU4XHUwNWQwXHUw
NWQ1XHUwNWVhIDMuODUgXHUwNWUyXHUwNWQzIDMuOTUgVi4iLAogICAgICAgICAgIndhaXQiOiAi
bWljX3VzYl9vbiIsCiAgICAgICAgICAiY2FibGUiOiAiY3V0IgogICAgICAgIH0sCiAgICAgICAg
ewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWQzXHUwNWRjXHUwNWU3IFx1MDVkMFx1MDVl
YSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3
IChPVVRQVVQgT04pLiBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhc
dTA1ZTggQiBcdTA1ZTZcdTA1ZThcdTA1ZDlcdTA1ZGEgXHUwNWRjXHUwNWQ0XHUwNWU4XHUwNWQw
XHUwNWQ1XHUwNWVhIDMuODUgXHUwNWUyXHUwNWQzIDMuOTUgVi4iLAogICAgICAgICAgIndhaXQi
OiAibmV4dCIsCiAgICAgICAgICAiY2FibGUiOiAicmVndWxhciIKICAgICAgICB9LAogICAgICAg
IHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVlMFx1MDVkNyBcdTA1ZDBcdTA1ZWEge21p
Y30gMSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWRlLXtkb25nbGV9LCBcdTA1ZTlcdTA1ZTBcdTA1
ZDlcdTA1ZDRcdTA1ZGQgXHUwNWUyXHUwNWRjIFx1MDVkNFx1MDVlOVx1MDVkNVx1MDVkY1x1MDVk
N1x1MDVkZiwgXHUwNWQxXHUwNWRjXHUwNWQ5IFx1MDVkN1x1MDVlNFx1MDVlNlx1MDVkOVx1MDVk
ZCBcdTA1ZDFcdTA1ZDlcdTA1ZTBcdTA1ZDlcdTA1ZDRcdTA1ZGQuIiwKICAgICAgICAgICJ3YWl0
IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZTRc
dTA1ZThcdTA1ZDVcdTA1ZDEgXHUwNWQ0XHUwNWUxXHUwNWU3XHUwNWQ1XHUwNWU0IFx1MDVkMVx1
MDVlMlx1MDVlOFx1MDVkNVx1MDVlNSAxOiBcdTA1ZDRcdTA1ZTdcdTA1ZTZcdTA1ZDQgXHUwNWUy
XHUwNWRjIEJBVCssIFx1MDVlYVx1MDVlNFx1MDVlMVx1MDVlMFx1MDVkOVx1MDVlYSBcdTA1ZDRc
dTA1ZDBcdTA1ZDNcdTA1ZGVcdTA1ZDQgXHUwNWUyXHUwNWRjIEJBVFx1MjIxMi4gXHUwNWQ0XHUw
NWU0XHUwNWU4XHUwNWQ1XHUwNWQxIFx1MDVlMlx1MDVkYyB4MSAoXHUwNWQwXHUwNWQ1IFx1MDVk
NFx1MDVkMlx1MDVkM1x1MDVlOCBcdTA1ZDFcdTA1ZTFcdTA1ZTdcdTA1ZDVcdTA1ZTQgeDEwIFx1
MDVkMFx1MDVkZCBcdTA1ZDRcdTA1ZTRcdTA1ZThcdTA1ZDVcdTA1ZDEgXHUwNWUyXHUwNWRjIHgx
MCkuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAg
ICAgICAidGV4dCI6ICJcdTA1ZTJcdTA1ZThcdTA1ZDVcdTA1ZTUgMTogREMgY291cGxpbmcsIDEg
Vi9kaXYuIFx1MDVlNlx1MDVkOVx1MDVlOCBcdTA1ZDRcdTA1ZDZcdTA1ZGVcdTA1ZGY6IDIgbXMv
ZGl2LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAg
ICAgICAgInRleHQiOiAiXHUwNWQ4XHUwNWU4XHUwNWQ5XHUwNWQyXHUwNWU4OiBcdTA1ZTJcdTA1
ZThcdTA1ZDVcdTA1ZTUgMSwgRmFsbGluZyAoXHUwNWQ5XHUwNWU4XHUwNWQ5XHUwNWQzXHUwNWQ0
KSwgXHUwNWU4XHUwNWRlXHUwNWQ0IDMuNzAgVi4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIK
ICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVkZVx1MDVk
N1x1MDVlOVx1MDVkMSBcdTA1ZTlcdTA1ZDVcdTA1ZGVcdTA1ZTggXHUwNWQwXHUwNWVhIFx1MDVk
NFx1MDVkNFx1MDVkMlx1MDVkM1x1MDVlOFx1MDVkNCBcdTA1ZDEte21pY30sIFx1MDVkYlx1MDVk
YSBcdTA1ZTlcdTA1ZDBcdTA1ZDdcdTA1ZThcdTA1ZDkgXHUwNWRiXHUwNWQ5XHUwNWQxXHUwNWQ1
XHUwNWQ5IFx1MDVkNFx1MDVkNVx1MDVkMCBcdTA1ZTJcdTA1ZDVcdTA1ZGNcdTA1ZDQgXHUwNWQ5
XHUwNWU5XHUwNWU4IFx1MDVkY1x1MDVlOVx1MDVkOVx1MDVkM1x1MDVkNVx1MDVlOC4iLAogICAg
ICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJlYWNoIjogWwog
ICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkYlx1MDVkMVx1MDVkNCBcdTA1ZDBcdTA1
ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVl
Ny4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAg
ICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVkZVx1MDVlYVx1MDVkZiAzIFx1MDVlOVx1MDVlMFx1MDVk
OVx1MDVkNVx1MDVlYSBcdTA1ZDVcdTA1ZGNcdTA1ZDdcdTA1ZTUgU2luZ2xlIFx1MDVkMVx1MDVl
MVx1MDVlN1x1MDVkNVx1MDVlNC4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9
LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVkM1x1MDVkY1x1MDVlNyBc
dTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1
MDVlNFx1MDVlNy4gXHUwNWQ0XHUwNWRlXHUwNWQ3XHUwNWU5XHUwNWQxIFx1MDVkZVx1MDVkNVx1
MDVkM1x1MDVkMyBcdTA1ZGJcdTA1ZGVcdTA1ZDQgXHUwNWQ2XHUwNWRlXHUwNWRmIFx1MDVlMlx1
MDVkMyBcdTA1ZTkte2RvbmdsZX0gXHUwNWU5XHUwNWQ1XHUwNWRlXHUwNWUyIFx1MDVkMFx1MDVl
YSB7bWljfS4iLAogICAgICAgICAgIndhaXQiOiAibWljX2xpbmsiCiAgICAgICAgfSwKICAgICAg
ICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZTdcdTA1ZThcdTA1ZDAgXHUwNWQxXHUwNWUxXHUw
NWU3XHUwNWQ1XHUwNWU0IFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTBcdTA1ZTdcdTA1ZDVcdTA1
ZDNcdTA1ZDQgXHUwNWQ0XHUwNWUwXHUwNWRlXHUwNWQ1XHUwNWRiXHUwNWQ0IFx1MDVkMVx1MDVk
OVx1MDVkNVx1MDVlYVx1MDVlOCBcdTA1ZDBcdTA1ZDdcdTA1ZThcdTA1ZDkgXHUwNWQ0XHUwNWUy
XHUwNWRjXHUwNWQ5XHUwNWQ5XHUwNWQ0IFx1MDVkYy0zLjkgVi4gXHUwNWQ0XHUwNWU3XHUwNWRj
XHUwNWQzIFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNCBcdTA1ZDEtVl9zYWcuIFx1MDVkMFx1MDVk
ZCBcdTA1ZDRcdTA1ZTFcdTA1ZTdcdTA1ZDVcdTA1ZTQgXHUwNWRjXHUwNWQwIFx1MDVlMFx1MDVl
YVx1MDVlNFx1MDVlMSwgXHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQzIDMuNzAgXHUwNWQ1XHUwNWQx
XHUwNWQ0XHUwNWUyXHUwNWU4XHUwNWQ1XHUwNWVhIFwiXHUwNWRjXHUwNWQwIFx1MDVlMFx1MDVl
YVx1MDVlNFx1MDVlMVwiLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAg
ICAgXSwKICAgICAgImZpbmlzaCI6IFtdCiAgICB9LAogICAgewogICAgICAiaWQiOiAicDA0LXN0
cmVhbS1kdXR5IiwKICAgICAgInN0YWdlIjogMSwKICAgICAgInRpdGxlIjogIlx1MDVkNlx1MDVl
OFx1MDVkZDogXHUwNWRlXHUwNWQ3XHUwNWQ1XHUwNWQxXHUwNWU4IFx1MDVkMVx1MDVkY1x1MDVk
OSBcdTA1ZDBcdTA1ZDVcdTA1ZDNcdTA1ZDlcdTA1ZDUgXHUwNWRlXHUwNWQ1XHUwNWRjIFx1MDVl
OVx1MDVkOVx1MDVkM1x1MDVkNVx1MDVlOCBcdTA1ZThcdTA1ZTZcdTA1ZDlcdTA1ZTMiLAogICAg
ICAid2h5IjogIlx1MDVkZVx1MDVlNFx1MDVlOFx1MDVkOVx1MDVkMyBcdTA1ZDFcdTA1ZDlcdTA1
ZGYgXHUwNWRlXHUwNWQ0IFx1MDVlOVx1MDVlMlx1MDVkNVx1MDVkY1x1MDVkNCBcdTA1ZGNcdTA1
ZDRcdTA1ZDdcdTA1ZDZcdTA1ZDlcdTA1ZTcgXHUwNWU3XHUwNWQ5XHUwNWU5XHUwNWQ1XHUwNWU4
IFx1MDVlOFx1MDVkM1x1MDVkOVx1MDVkNSBcdTA1ZTRcdTA1ZWFcdTA1ZDVcdTA1ZDcgXHUwNWRj
XHUwNWQxXHUwNWQ5XHUwNWRmIFx1MDVkZVx1MDVkNCBcdTA1ZTlcdTA1ZTJcdTA1ZDVcdTA1ZGNc
dTA1ZDQgXHUwNWRjXHUwNWU5XHUwNWQzXHUwNWU4IFx1MDVkMFx1MDVkNVx1MDVkM1x1MDVkOVx1
MDVkNSBcdTA1ZGJcdTA1ZGMgXHUwNWQ0XHUwNWQ2XHUwNWRlXHUwNWRmLiBcdTA1ZTdcdTA1ZDVc
dTA1ZDFcdTA1ZTIgXHUwNWRiXHUwNWRlXHUwNWQ0IFx1MDVlOVx1MDVkNVx1MDVkNVx1MDVkNCBc
dTA1ZGNcdTA1ZTJcdTA1ZTZcdTA1ZDVcdTA1ZTggXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlOVx1
MDVkOVx1MDVkM1x1MDVkNVx1MDVlOCBcdTA1ZDFcdTA1ZTlcdTA1ZTdcdTA1ZDguIiwKICAgICAg
Im1vZGUiOiAicG93ZXIiLAogICAgICAicmVjb3JkIjogdHJ1ZSwKICAgICAgInNldHRsZV9zIjog
MTUsCiAgICAgICJnZWFyIjogWwogICAgICAgICJcdTA1ZTFcdTA1ZTRcdTA1ZTciLAogICAgICAg
ICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSAoXHUw
NWQ2XHUwNWU4XHUwNWRkKSIsCiAgICAgICAgIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVk
OVx1MDVkZVx1MDVkOFx1MDVlOCBCIChcdTA1ZGVcdTA1ZWFcdTA1ZDcpIgogICAgICBdLAogICAg
ICAic2V0dXAiOiBbCiAgICAgICAgIlx1MDVlMVx1MDVlNFx1MDVlNyAzLjkwIFYgXHUwNWQzXHUw
NWU4XHUwNWRhIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVl
OCBBLCBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiBc
dTA1ZTJcdTA1ZGMgXHUwNWQ0XHUwNWU0XHUwNWQzXHUwNWQ5XHUwNWRkLCB7ZG9uZ2xlfSBcdTA1
ZGVcdTA1ZDhcdTA1ZTggXHUwNWQwXHUwNWQ3XHUwNWQzLiIKICAgICAgXSwKICAgICAgInBhcmFt
cyI6IHsKICAgICAgICAibGluayI6ICJlc3Bub3ciLAogICAgICAgICJyYXRlIjogMTYwMDAsCiAg
ICAgICAgImNvZGVjIjogImFkcGNtIiwKICAgICAgICAiZnJhbWVfbXMiOiAyMCwKICAgICAgICAi
dHhwd3IiOiAxNCwKICAgICAgICAiY3B1IjogMjQwLAogICAgICAgICJsZWQiOiAwLAogICAgICAg
ICJzcmMiOiAidG9uZSIKICAgICAgfSwKICAgICAgInN3ZWVwIjogewogICAgICAgICJrZXkiOiAi
c3RyZWFtIiwKICAgICAgICAidmFsdWVzIjogWwogICAgICAgICAgMCwKICAgICAgICAgIDEKICAg
ICAgICBdCiAgICAgIH0sCiAgICAgICJzdGVwX3MiOiAyMCwKICAgICAgInNpZ25hbCI6ICJub25l
IiwKICAgICAgIm1ldHJpY3MiOiBbCiAgICAgICAgImticHMiLAogICAgICAgICJsb3NzX3BjdCIs
CiAgICAgICAgInJzc2lfYXZnIgogICAgICBdLAogICAgICAibWFudWFsIjogWwogICAgICAgICJt
QV9hdmciLAogICAgICAgICJWIiwKICAgICAgICAibm90ZXMiCiAgICAgIF0sCiAgICAgICJwcmVw
IjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkYlx1MDVkMVx1MDVkNCBcdTA1
ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVl
NFx1MDVlNyAoT1VUUFVUIE9GRikuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAg
fSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGJcdTA1ZDVcdTA1ZDVcdTA1ZGYg
XHUwNWQxXHUwNWUxXHUwNWU0XHUwNWU3IDMuOTAgViBcdTA1ZDVcdTA1ZDRcdTA1ZDJcdTA1ZDFc
dTA1ZGNcdTA1ZWEgXHUwNWQ2XHUwNWU4XHUwNWRkIDAuNTAgQS4iLAogICAgICAgICAgIndhaXQi
OiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkZVx1
MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBOiBcdTA1ZDdcdTA1ZDVc
dTA1ZDggXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVkY1x1MDVlOVx1MDVlN1x1MDVlMiBt
QSwgXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVlOVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZGNcdTA1
ZTlcdTA1ZTdcdTA1ZTIgQ09NLiBcdTA1ZDdcdTA1ZDVcdTA1ZDJcdTA1ZDQgXHUwNWUyXHUwNWRj
IG1BIERDLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewog
ICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkMFx1MDVkM1x1MDVkNVx1
MDVkZCBcdTA1ZTlcdTA1ZGMgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3ICgrKSBcdTA1ZDBcdTA1
ZGMgXHUwNWU5XHUwNWU3XHUwNWUyIG1BIFx1MDVlOVx1MDVkYyBcdTA1ZGVcdTA1ZDVcdTA1ZGNc
dTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQS4iLAogICAgICAgICAgIndhaXQiOiAibmV4
dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkNVx1
MDVkOCBcdTA1ZGUtQ09NIFx1MDVlOVx1MDVkYyBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1
ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZDBcdTA1ZGMgXHUwNWU0XHUwNWQzIEJBVCsgXHUw
NWQxXHUwNWQyXHUwNWQxIHttaWN9LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAg
IH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVl
OVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZTlcdTA1ZGMgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3
IChcdTIyMTIpIFx1MDVkMFx1MDVkYyBcdTA1ZTRcdTA1ZDMgQkFUXHUyMjEyIFx1MDVkMVx1MDVk
Mlx1MDVkMSB7bWljfS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAg
ICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1
MDVkZVx1MDVkOFx1MDVlOCBCOiBcdTA1ZDdcdTA1ZDVcdTA1ZDJcdTA1ZDQgXHUwNWUyXHUwNWRj
IFYgREMuIFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWUy
XHUwNWRjIEJBVCssIFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTgg
XHUwNWUyXHUwNWRjIEJBVFx1MjIxMiBcdTA1ZTlcdTA1ZGMge21pY30uIiwKICAgICAgICAgICJ3
YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1
ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWRiXHUwNWQxXHUwNWRjIFx1MDVkNFx1MDVk
N1x1MDVlYVx1MDVkNVx1MDVkYSBcdTA1ZGVcdTA1ZDdcdTA1ZDFcdTA1ZTggXHUwNWQwXHUwNWVh
IHttaWN9IFx1MDVkYy1CQi4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIsCiAgICAgICAgICAi
Y2FibGUiOiAiY3V0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUw
NWQwXHUwNWRkIFx1MDVkYlx1MDVkMVx1MDVkYyBVU0IgXHUwNWRlXHUwNWQ3XHUwNWQ1XHUwNWQx
XHUwNWU4IFx1MDVkYy17bWljfSwgXHUwNWUwXHUwNWVhXHUwNWU3IFx1MDVkMFx1MDVkNVx1MDVl
YVx1MDVkNS4iLAogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vZmYiLAogICAgICAgICAgImNh
YmxlIjogInJlZ3VsYXIiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJc
dTA1ZDRcdTA1ZDNcdTA1ZGNcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1
MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBPTikuIFx1MDVkZVx1
MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIFx1MDVlNlx1MDVlOFx1
MDVkOVx1MDVkYSBcdTA1ZGNcdTA1ZDRcdTA1ZThcdTA1ZDBcdTA1ZDVcdTA1ZWEgMy44NSBcdTA1
ZTJcdTA1ZDMgMy45NSBWLiIsCiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29uIiwKICAgICAg
ICAgICJjYWJsZSI6ICJjdXQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6
ICJcdTA1ZDRcdTA1ZDNcdTA1ZGNcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVk
OVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBPTikuIFx1MDVk
ZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIFx1MDVlNlx1MDVl
OFx1MDVkOVx1MDVkYSBcdTA1ZGNcdTA1ZDRcdTA1ZThcdTA1ZDBcdTA1ZDVcdTA1ZWEgMy44NSBc
dTA1ZTJcdTA1ZDMgMy45NSBWLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IiwKICAgICAgICAg
ICJjYWJsZSI6ICJyZWd1bGFyIgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQi
OiAiXHUwNWQ0XHUwNWUwXHUwNWQ3IFx1MDVkMFx1MDVlYSB7bWljfSAxIFx1MDVkZVx1MDVkOFx1
MDVlOCBcdTA1ZGUte2RvbmdsZX0sIFx1MDVlOVx1MDVlMFx1MDVkOVx1MDVkNFx1MDVkZCBcdTA1
ZTJcdTA1ZGMgXHUwNWQ0XHUwNWU5XHUwNWQ1XHUwNWRjXHUwNWQ3XHUwNWRmLCBcdTA1ZDFcdTA1
ZGNcdTA1ZDkgXHUwNWQ3XHUwNWU0XHUwNWU2XHUwNWQ5XHUwNWRkIFx1MDVkMVx1MDVkOVx1MDVl
MFx1MDVkOVx1MDVkNFx1MDVkZC4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9
CiAgICAgIF0sCiAgICAgICJlYWNoIjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1
MDVkMVx1MDVkNlx1MDVkZVx1MDVkZiBcdTA1ZDRcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDhcdTA1
ZDQgXHUwNWQ0XHUwNWUxXHUwNWVhXHUwNWRiXHUwNWRjIFx1MDVlMlx1MDVkYyBcdTA1ZGVcdTA1
ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZDVcdTA1ZDZcdTA1
ZGJcdTA1ZDVcdTA1ZTggXHUwNWUyXHUwNWU4XHUwNWRhIFx1MDVkZVx1MDVkZVx1MDVkNVx1MDVl
Nlx1MDVlMi4gXHUwNWQxXHUwNWUxXHUwNWQ1XHUwNWUzIFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVk
MyBcdTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDUgKG1BKSBcdTA1ZDVcdTA1ZDBcdTA1ZWEgXHUwNWQ0
XHUwNWRlXHUwNWVhXHUwNWQ3IFx1MDVkZVx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1
MDVkZVx1MDVkOFx1MDVlOCBCIChWKS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAg
ICB9CiAgICAgIF0sCiAgICAgICJmaW5pc2giOiBbXQogICAgfSwKICAgIHsKICAgICAgImlkIjog
InAwNS1zbGVlcC1jdXJyZW50cyIsCiAgICAgICJzdGFnZSI6IDEsCiAgICAgICJ0aXRsZSI6ICJc
dTA1ZDZcdTA1ZThcdTA1ZGVcdTA1ZDkgXHUwNWU5XHUwNWQ5XHUwNWUwXHUwNWQ0OiBsaWdodCBc
dTA1ZGVcdTA1ZDVcdTA1ZGMgZGVlcCIsCiAgICAgICJ3aHkiOiAiXHUwNWRiXHUwNWRlXHUwNWQ0
IHttaWN9IFx1MDVlNlx1MDVkNVx1MDVlOFx1MDVkYSBcdTA1ZGJcdTA1ZTlcdTA1ZDRcdTA1ZDVc
dTA1ZDAgXHUwNWQ5XHUwNWU5XHUwNWRmLiBcdTA1ZTdcdTA1ZDVcdTA1ZDFcdTA1ZTIgXHUwNWRi
XHUwNWRlXHUwNWQ0IFx1MDVkNlx1MDVkZVx1MDVkZiBcdTA1ZDRcdTA1ZGVcdTA1ZWFcdTA1ZTBc
dTA1ZDQgXHUwNWUxXHUwNWQ1XHUwNWRjXHUwNWRjXHUwNWQ0IFx1MDVlMFx1MDVkNVx1MDVlYVx1
MDVlMFx1MDVlYSBcdTA1ZDVcdTA1ZDBcdTA1ZGQgXHUwNWU5XHUwNWQ1XHUwNWQ1XHUwNWQ0IFx1
MDVkY1x1MDVkOVx1MDVlOVx1MDVkNVx1MDVkZiBcdTA1ZDFcdTA1ZDlcdTA1ZGYgXHUwNWU5XHUw
NWQ5XHUwNWQzXHUwNWQ1XHUwNWU4XHUwNWQ5XHUwNWRkLiIsCiAgICAgICJtb2RlIjogInBvd2Vy
IiwKICAgICAgInJlY29yZCI6IGZhbHNlLAogICAgICAic2V0dGxlX3MiOiA1LAogICAgICAibmVl
ZHNfdXNiX3VucGx1ZyI6IHRydWUsCiAgICAgICJnZWFyIjogWwogICAgICAgICJcdTA1ZTFcdTA1
ZTRcdTA1ZTciLAogICAgICAgICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVc
dTA1ZDhcdTA1ZTggQSAoXHUwNWQ2XHUwNWU4XHUwNWRkKSIsCiAgICAgICAgIlx1MDVkZVx1MDVk
NVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIChcdTA1ZGVcdTA1ZWFcdTA1
ZDcpIiwKICAgICAgICAiXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkMlx1MDVlOVx1MDVlOCBcdTA1
ZTJcdTA1ZGQgXHUwNWVhXHUwNWU0XHUwNWUxXHUwNWUwXHUwNWQ5XHUwNWQ1XHUwNWVhIFx1MDVl
YVx1MDVlMFx1MDVkOVx1MDVkZiIKICAgICAgXSwKICAgICAgInNldHVwIjogWwogICAgICAgICJc
dTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZTJc
dTA1ZGMgXHUwMGI1QSBcdTA1ZDFcdTA1ZDhcdTA1ZDVcdTA1ZTgsIFx1MDVkN1x1MDVkNVx1MDVk
OCBcdTA1ZDJcdTA1ZTlcdTA1ZTggXHUwNWQxXHUwNWRlXHUwNWU3XHUwNWQxXHUwNWQ5XHUwNWRj
IFx1MDVkMFx1MDVkY1x1MDVkOVx1MDVkNS4gVVNCIFx1MDVkZVx1MDVlMFx1MDVkNVx1MDVlYVx1
MDVlNyBcdTA1ZDFcdTA1ZDZcdTA1ZGVcdTA1ZGYgXHUwNWQ0XHUwNWRlXHUwNWQzXHUwNWQ5XHUw
NWQzXHUwNWQ0LiIKICAgICAgXSwKICAgICAgInBhcmFtcyI6IHsKICAgICAgICAibGluayI6ICJl
c3Bub3ciLAogICAgICAgICJzdHJlYW0iOiAxLAogICAgICAgICJsZWQiOiAwLAogICAgICAgICJj
cHUiOiAyNDAKICAgICAgfSwKICAgICAgInN3ZWVwIjogewogICAgICAgICJrZXkiOiAic2xlZXAi
LAogICAgICAgICJ2YWx1ZXMiOiBbCiAgICAgICAgICAibGlnaHQ6OTAiLAogICAgICAgICAgImRl
ZXA6OTAiCiAgICAgICAgXQogICAgICB9LAogICAgICAic3RlcF9zIjogNDAsCiAgICAgICJzaWdu
YWwiOiAibm9uZSIsCiAgICAgICJtZXRyaWNzIjogWwogICAgICAgICJ0ZW1wX2MiCiAgICAgIF0s
CiAgICAgICJtYW51YWwiOiBbCiAgICAgICAgInVBX3NsZWVwIiwKICAgICAgICAiViIsCiAgICAg
ICAgIm5vdGVzIgogICAgICBdLAogICAgICAicHJlcCI6IFsKICAgICAgICB7CiAgICAgICAgICAi
dGV4dCI6ICJcdTA1ZGJcdTA1ZDFcdTA1ZDQgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVk
OVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBPRkYpLiIsCiAg
ICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRl
eHQiOiAiXHUwNWRiXHUwNWQ1XHUwNWQ1XHUwNWRmIFx1MDVkMVx1MDVlMVx1MDVlNFx1MDVlNyAz
LjkwIFYgXHUwNWQ1XHUwNWQ0XHUwNWQyXHUwNWQxXHUwNWRjXHUwNWVhIFx1MDVkNlx1MDVlOFx1
MDVkZCAwLjUwIEEuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAg
ICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1
ZGVcdTA1ZDhcdTA1ZTggQTogXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkMFx1MDVkM1x1MDVkNVx1
MDVkZCBcdTA1ZGNcdTA1ZTlcdTA1ZTdcdTA1ZTIgbUEsIFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1
ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWRjXHUwNWU5XHUwNWU3XHUwNWUyIENPTS4gXHUwNWQ3
XHUwNWQ1XHUwNWQyXHUwNWQ0IFx1MDVlMlx1MDVkYyBtQSBEQy4iLAogICAgICAgICAgIndhaXQi
OiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1
MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWU5XHUwNWRjIFx1MDVkNFx1
MDVlMVx1MDVlNFx1MDVlNyAoKykgXHUwNWQwXHUwNWRjIFx1MDVlOVx1MDVlN1x1MDVlMiBtQSBc
dTA1ZTlcdTA1ZGMgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUw
NWU4IEEuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAg
ICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWRlLUNPTSBcdTA1ZTlcdTA1
ZGMgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgXHUw
NWQwXHUwNWRjIFx1MDVlNFx1MDVkMyBCQVQrIFx1MDVkMVx1MDVkMlx1MDVkMSB7bWljfS4iLAog
ICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0
ZXh0IjogIlx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWU5
XHUwNWRjIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoXHUyMjEyKSBcdTA1ZDBcdTA1ZGMgXHUw
NWU0XHUwNWQzIEJBVFx1MjIxMiBcdTA1ZDFcdTA1ZDJcdTA1ZDEge21pY30uIiwKICAgICAgICAg
ICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJc
dTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQjogXHUwNWQ3
XHUwNWQ1XHUwNWQyXHUwNWQ0IFx1MDVlMlx1MDVkYyBWIERDLiBcdTA1ZDdcdTA1ZDVcdTA1ZDgg
XHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVlMlx1MDVkYyBCQVQrLCBcdTA1ZDdcdTA1ZDVc
dTA1ZDggXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVlMlx1MDVkYyBCQVRcdTIyMTIgXHUw
NWU5XHUwNWRjIHttaWN9LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAg
ICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ1XHUwNWQzXHUwNWQwIFx1MDVlOVx1MDVk
NFx1MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZDRcdTA1ZDdcdTA1ZWFcdTA1ZDVcdTA1ZGEgXHUwNWRl
XHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVkMFx1MDVlYSB7bWljfSBcdTA1ZGMtQkIuIiwKICAgICAg
ICAgICJ3YWl0IjogIm5leHQiLAogICAgICAgICAgImNhYmxlIjogImN1dCIKICAgICAgICB9LAog
ICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkMFx1MDVkZCBcdTA1ZGJcdTA1ZDFcdTA1
ZGMgVVNCIFx1MDVkZVx1MDVkN1x1MDVkNVx1MDVkMVx1MDVlOCBcdTA1ZGMte21pY30sIFx1MDVl
MFx1MDVlYVx1MDVlNyBcdTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDUuIiwKICAgICAgICAgICJ3YWl0
IjogIm1pY191c2Jfb2ZmIiwKICAgICAgICAgICJjYWJsZSI6ICJyZWd1bGFyIgogICAgICAgIH0s
CiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWQzXHUwNWRjXHUwNWU3IFx1
MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUw
NWU0XHUwNWU3IChPVVRQVVQgT04pLiBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1
ZGVcdTA1ZDhcdTA1ZTggQiBcdTA1ZTZcdTA1ZThcdTA1ZDlcdTA1ZGEgXHUwNWRjXHUwNWQ0XHUw
NWU4XHUwNWQwXHUwNWQ1XHUwNWVhIDMuODUgXHUwNWUyXHUwNWQzIDMuOTUgVi4iLAogICAgICAg
ICAgIndhaXQiOiAibWljX3VzYl9vbiIsCiAgICAgICAgICAiY2FibGUiOiAiY3V0IgogICAgICAg
IH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWQzXHUwNWRjXHUwNWU3
IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUx
XHUwNWU0XHUwNWU3IChPVVRQVVQgT04pLiBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlc
dTA1ZGVcdTA1ZDhcdTA1ZTggQiBcdTA1ZTZcdTA1ZThcdTA1ZDlcdTA1ZGEgXHUwNWRjXHUwNWQ0
XHUwNWU4XHUwNWQwXHUwNWQ1XHUwNWVhIDMuODUgXHUwNWUyXHUwNWQzIDMuOTUgVi4iLAogICAg
ICAgICAgIndhaXQiOiAibmV4dCIsCiAgICAgICAgICAiY2FibGUiOiAicmVndWxhciIKICAgICAg
ICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1
ZDdcdTA1ZDVcdTA1ZDggXHUwNWQyXHUwNWU5XHUwNWU4OiBcdTA1ZWFcdTA1ZTRcdTA1ZTFcdTA1
ZTBcdTA1ZDlcdTA1ZWEgXHUwNWQwXHUwNWQ3XHUwNWVhIFx1MDVlMlx1MDVkYyBcdTA1ZDdcdTA1
ZDVcdTA1ZDggXHUwNWQ0XHUwNWU0XHUwNWRjXHUwNWQ1XHUwNWUxIFx1MDVlOVx1MDVkYyBcdTA1
ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcsIFx1MDVkNFx1MDVlOVx1MDVlMFx1MDVkOVx1MDVkOVx1MDVk
NCBcdTA1ZTJcdTA1ZGMgQkFUKy4gXHUwNWUyXHUwNWRiXHUwNWU5XHUwNWQ5XHUwNWQ1IFx1MDVk
NFx1MDVkNlx1MDVlOFx1MDVkZCBcdTA1ZTJcdTA1ZDVcdTA1ZDFcdTA1ZTggXHUwNWQxXHUwNWQy
XHUwNWU5XHUwNWU4IFx1MDVkNVx1MDVkY1x1MDVkMCBcdTA1ZDFcdTA1ZGVcdTA1ZDMuIiwKICAg
ICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4
dCI6ICJcdTA1ZGJcdTA1ZDFcdTA1ZDQgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1
MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUwNWRjXHUwNWU0XHUwNWUwXHUw
NWQ5IFx1MDVkNFx1MDVkN1x1MDVkY1x1MDVlNFx1MDVlYSBcdTA1ZDhcdTA1ZDVcdTA1ZDVcdTA1
ZDcgKFx1MDVkZVx1MDVlMlx1MDVkMVx1MDVlOCBcdTA1ZDhcdTA1ZDVcdTA1ZDVcdTA1ZDcgXHUw
NWRlXHUwNWUwXHUwNWVhXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZGVcdTA1ZDMgXHUw
NWRjXHUwNWU4XHUwNWQyXHUwNWUyKS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAg
ICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVk
OFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBOiBcdTA1ZDRcdTA1ZTJcdTA1ZDFcdTA1ZTggXHUw
NWQwXHUwNWVhIFx1MDVkNFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDRcdTA1ZDBcdTA1ZDNcdTA1
ZDVcdTA1ZGQgXHUwNWRjXHUwNWU5XHUwNWU3XHUwNWUyIFx1MDBiNUEgKFx1MDVkMFx1MDVkZCBc
dTA1ZDlcdTA1ZTkgXHUwNWU5XHUwNWU3XHUwNWUyIFx1MDVlMFx1MDVlNFx1MDVlOFx1MDVkMykg
XHUwNWQ1XHUwNWUxXHUwNWQ1XHUwNWQxXHUwNWQxIFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZDdc
dTA1ZDVcdTA1ZDJcdTA1ZDQgXHUwNWRjLVx1MDBiNUEgREMuIiwKICAgICAgICAgICJ3YWl0Ijog
Im5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1
ZDNcdTA1ZGNcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVl
YSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAg
ICAgICAgfQogICAgICBdLAogICAgICAiZWFjaCI6IFsKICAgICAgICB7CiAgICAgICAgICAidGV4
dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWQyXHUwNWU5XHUwNWU4IFx1
MDVkZVx1MDVkN1x1MDVkNVx1MDVkMVx1MDVlOC4gXHUwNWQ0XHUwNWQ1XHUwNWQwIFx1MDVkN1x1
MDVkOVx1MDVkOVx1MDVkMSBcdTA1ZGNcdTA1ZDRcdTA1ZDlcdTA1ZDVcdTA1ZWEgXHUwNWRlXHUw
NWQ3XHUwNWQ1XHUwNWQxXHUwNWU4IFx1MDVkYlx1MDVlOS17bWljfSBcdTA1ZTJcdTA1ZTguIiwK
ICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAi
dGV4dCI6ICJcdTA1ZDFcdTA1ZTZcdTA1ZTJcdTA1ZDMgXHUwNWQ0XHUwNWQ2XHUwNWQ0IHttaWN9
IFx1MDVkOVx1MDVkOVx1MDVlOFx1MDVkM1x1MDVkZCBcdTA1ZGMtOTAgXHUwNWU5XHUwNWUwXHUw
NWQ5XHUwNWQ1XHUwNWVhLiBcdTA1ZGJcdTA1ZTlcdTA1ZWFcdTA1ZDVcdTA1ZTRcdTA1ZDlcdTA1
ZTIgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWQ5XHUwNWU4XHUwNWQ0IFx1MDVkY1x1MDVkMFx1MDVk
N1x1MDVkNVx1MDVlOCwgXHUwNWQ0XHUwNWUxXHUwNWU4IFx1MDVkMFx1MDVlYSBcdTA1ZWFcdTA1
ZTRcdTA1ZTFcdTA1ZTBcdTA1ZDlcdTA1ZWEgXHUwNWQ0XHUwNWQyXHUwNWU5XHUwNWU4IFx1MDVk
ZS1CQVQrLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewog
ICAgICAgICAgInRleHQiOiAiXHUwNWQxXHUwNWQ2XHUwNWRlXHUwNWRmIFx1MDVkNFx1MDVlMVx1
MDVlNFx1MDVkOVx1MDVlOFx1MDVkNCAoNDAgXHUwNWU5XHUwNWUwXHUwNWQ5XHUwNWQ1XHUwNWVh
KSBcdTA1ZTdcdTA1ZThcdTA1ZDAgXHUwNWQwXHUwNWVhIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVk
OFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIFx1MDVkNVx1MDVkNlx1MDVkYlx1MDVkNVx1MDVl
OCBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUyXHUwNWU4XHUwNWRhIFx1MDVkNFx1MDVkOVx1MDVl
Nlx1MDVkOVx1MDVkMSAoXHUwMGI1QSkuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAg
ICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDFcdTA1ZTFcdTA1ZDVcdTA1
ZTMgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWQ5XHUwNWU4XHUwNWQ0IFx1MDVkN1x1MDVkMVx1MDVl
OCBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWQyXHUwNWU5XHUwNWU4IFx1MDVkMVx1MDVkN1x1MDVk
Nlx1MDVlOFx1MDVkNCwgXHUwNWQ1XHUwNWU4XHUwNWU3IFx1MDVkMFx1MDVkNiBcdTA1ZDRcdTA1
ZTdcdTA1ZGNcdTA1ZDMgXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMlx1MDVlOFx1MDVkYS4gXHUw
NWRiXHUwNWRhIHttaWN9IFx1MDVkOVx1MDVlYVx1MDVlMlx1MDVkNVx1MDVlOFx1MDVlOCBcdTA1
ZDFcdTA1ZGNcdTA1ZDkgXHUwNWRjXHUwNWQ0XHUwNWQ5XHUwNWVhXHUwNWU3XHUwNWUyLiIsCiAg
ICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImZpbmlzaCI6
IFsKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5
XHUwNWQ0XHUwNWQyXHUwNWU5XHUwNWU4IFx1MDVkZVx1MDVkN1x1MDVkNVx1MDVkMVx1MDVlOCBc
dTA1ZDVcdTA1ZGJcdTA1ZDFcdTA1ZDQgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1
MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcuIiwKICAgICAgICAgICJ3YWl0Ijog
Im5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGVcdTA1
ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQTogXHUwNWQ0XHUwNWQ3XHUw
NWQ2XHUwNWU4IFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQ0XHUw
NWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVkY1x1MDVlOVx1MDVlN1x1MDVlMiBtQSBcdTA1ZDVc
dTA1ZDRcdTA1ZDdcdTA1ZDVcdTA1ZDJcdTA1ZDQgXHUwNWRjLW1BIERDLiIsCiAgICAgICAgICAi
d2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUw
NWQ0XHUwNWUxXHUwNWU4IFx1MDVkMFx1MDVlYSBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQ0XHUw
NWQyXHUwNWU5XHUwNWU4IFx1MDVkNVx1MDVkNFx1MDVkM1x1MDVkY1x1MDVlNyBcdTA1ZDBcdTA1
ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVl
Ny4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0KICAgIH0sCiAg
ICB7CiAgICAgICJpZCI6ICJwMDYtYmF0LXZzLXVzYi1wYXRoIiwKICAgICAgInN0YWdlIjogMSwK
ICAgICAgInRpdGxlIjogIlx1MDVkZVx1MDVlMVx1MDVkY1x1MDVkNVx1MDVkYyBcdTA1ZDRcdTA1
ZDZcdTA1ZTBcdTA1ZDQ6IEJBVCBcdTA1ZGVcdTA1ZDVcdTA1ZGMgVVNCIDUgViIsCiAgICAgICJ3
aHkiOiAiXHUwNWQ0XHUwNWRlXHUwNWQ4XHUwNWUyXHUwNWRmIFx1MDVkNVx1MDVkNFx1MDVkZVx1
MDVkNVx1MDVkNVx1MDVlMVx1MDVlYSBcdTA1ZGVcdTA1ZWFcdTA1ZTBcdTA1ZDRcdTA1ZDJcdTA1
ZDlcdTA1ZGQgXHUwNWQwXHUwNWQ3XHUwNWU4XHUwNWVhIFx1MDVkYlx1MDVlOVx1MDVkZVx1MDVk
Nlx1MDVkOVx1MDVlMFx1MDVkOVx1MDVkZCBcdTA1ZGUtVVNCLiBcdTA1ZGVcdTA1ZTlcdTA1ZDVc
dTA1ZDVcdTA1ZDQgXHUwNWU2XHUwNWU4XHUwNWQ5XHUwNWRiXHUwNWQ0IFx1MDVkNVx1MDVlOFx1
MDVlNlx1MDVlNFx1MDVlYSBcdTA1ZThcdTA1ZTJcdTA1ZTkgXHUwNWQxXHUwNWU5XHUwNWUwXHUw
NWQ5IFx1MDVkNFx1MDVkZVx1MDVlMVx1MDVkY1x1MDVkNVx1MDVkY1x1MDVkOVx1MDVkZCwgXHUw
NWQ1XHUwNWU3XHUwNWQ1XHUwNWQxXHUwNWUyIFx1MDVkMFx1MDVkZCBcdTA1ZDRcdTA1ZDZcdTA1
ZTBcdTA1ZWEgVVNCIFx1MDVkZVx1MDVkYlx1MDVlMFx1MDVkOVx1MDVlMVx1MDVkNCBcdTA1ZThc
dTA1ZTJcdTA1ZTkgXHUwNWRjXHUwNWQwXHUwNWQ1XHUwNWQzXHUwNWQ5XHUwNWQ1LiIsCiAgICAg
ICJtb2RlIjogInJhZGlvIiwKICAgICAgInJlY29yZCI6IHRydWUsCiAgICAgICJzZXR0bGVfcyI6
IDUsCiAgICAgICJnZWFyIjogWwogICAgICAgICJcdTA1ZTFcdTA1ZTRcdTA1ZTciLAogICAgICAg
ICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSAoXHUw
NWQ2XHUwNWU4XHUwNWRkKSIsCiAgICAgICAgIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVk
OVx1MDVkZVx1MDVkOFx1MDVlOCBCIChcdTA1ZGVcdTA1ZWFcdTA1ZDcpIiwKICAgICAgICAiXHUw
NWRlXHUwNWQzIFx1MDVkNlx1MDVlOFx1MDVkZCBVU0IgKFVTQiB0ZXN0ZXIpIiwKICAgICAgICAi
XHUwNWRiXHUwNWQxXHUwNWRjIFVTQiBcdTA1ZThcdTA1ZDJcdTA1ZDlcdTA1ZGMiCiAgICAgIF0s
CiAgICAgICJzZXR1cCI6IFsKICAgICAgICAiXHUwNWU2XHUwNWUyXHUwNWQzIFx1MDVlOFx1MDVk
MFx1MDVlOVx1MDVkNVx1MDVkZjogXHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVlMlx1MDVkYyBCQVQu
IFx1MDVlNlx1MDVlMlx1MDVkMyBcdTA1ZTlcdTA1ZTBcdTA1ZDk6IFx1MDVkYlx1MDVkMVx1MDVk
YyBVU0IgXHUwNWU4XHUwNWQyXHUwNWQ5XHUwNWRjIFx1MDVkM1x1MDVlOFx1MDVkYSBcdTA1ZGVc
dTA1ZDMgVVNCLiB7ZG9uZ2xlfSAzIFx1MDVkZVx1MDVkOFx1MDVlOC4iCiAgICAgIF0sCiAgICAg
ICJwYXJhbXMiOiB7CiAgICAgICAgImxpbmsiOiAiZXNwbm93IiwKICAgICAgICAicmF0ZSI6IDE2
MDAwLAogICAgICAgICJjb2RlYyI6ICJwY20xNiIsCiAgICAgICAgImZyYW1lX21zIjogMjAsCiAg
ICAgICAgInR4cHdyIjogMTQsCiAgICAgICAgInNyYyI6ICJtaWMiLAogICAgICAgICJnYWluIjog
MTIKICAgICAgfSwKICAgICAgInN3ZWVwIjogbnVsbCwKICAgICAgIm1hbnVhbF9zd2VlcCI6IHsK
ICAgICAgICAiZmllbGQiOiAibm90ZXMiLAogICAgICAgICJ2YWx1ZXMiOiBbCiAgICAgICAgICAi
XHUwNWUxXHUwNWQ1XHUwNWRjXHUwNWRjXHUwNWQ0OiBcdTA1ZTFcdTA1ZTRcdTA1ZTcgMy45MCBW
IFx1MDVlMlx1MDVkYyBCQVQiLAogICAgICAgICAgIlVTQjogXHUwNWRiXHUwNWQxXHUwNWRjIFx1
MDVlOFx1MDVkMlx1MDVkOVx1MDVkYyA1IFYiCiAgICAgICAgXQogICAgICB9LAogICAgICAic3Rl
cF9zIjogMjAsCiAgICAgICJzaWduYWwiOiAic2lsZW5jZSIsCiAgICAgICJtZXRyaWNzIjogWwog
ICAgICAgICJmbG9vcl9kYmZzIiwKICAgICAgICAibGV2ZWxfZGJmcyIsCiAgICAgICAgInBlYWtf
ZGJmcyIsCiAgICAgICAgImxvc3NfcGN0IgogICAgICBdLAogICAgICAibWFudWFsIjogWwogICAg
ICAgICJtQV9hdmciLAogICAgICAgICJWIiwKICAgICAgICAibm90ZXMiCiAgICAgIF0sCiAgICAg
ICJwcmVwIjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVlMFx1MDVlYVx1MDVl
NyBcdTA1ZDBcdTA1ZWEgXHUwNWRiXHUwNWQxXHUwNWRjIFx1MDVkNC1VU0IgXHUwNWRlLXttaWN9
LiIsCiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29mZiIKICAgICAgICB9LAogICAgICAgIHsK
ICAgICAgICAgICJ0ZXh0IjogIlx1MDVkYlx1MDVkMVx1MDVkNCBcdTA1ZDBcdTA1ZWEgXHUwNWQ5
XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoT1VUUFVU
IE9GRikuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAg
ICAgICAgICAidGV4dCI6ICJcdTA1ZGJcdTA1ZDVcdTA1ZDVcdTA1ZGYgXHUwNWQxXHUwNWUxXHUw
NWU0XHUwNWU3IDMuOTAgViBcdTA1ZDVcdTA1ZDRcdTA1ZDJcdTA1ZDFcdTA1ZGNcdTA1ZWEgXHUw
NWQ2XHUwNWU4XHUwNWRkIDAuNTAgQS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAg
ICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVk
OFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBOiBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQwXHUw
NWQzXHUwNWQ1XHUwNWRkIFx1MDVkY1x1MDVlOVx1MDVlN1x1MDVlMiBtQSwgXHUwNWQ3XHUwNWQ1
XHUwNWQ4IFx1MDVlOVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZGNcdTA1ZTlcdTA1ZTdcdTA1ZTIg
Q09NLiBcdTA1ZDdcdTA1ZDVcdTA1ZDJcdTA1ZDQgXHUwNWUyXHUwNWRjIG1BIERDLiIsCiAgICAg
ICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQi
OiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZTlcdTA1
ZGMgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3ICgrKSBcdTA1ZDBcdTA1ZGMgXHUwNWU5XHUwNWU3
XHUwNWUyIG1BIFx1MDVlOVx1MDVkYyBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1
ZGVcdTA1ZDhcdTA1ZTggQS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAog
ICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZGUtQ09N
IFx1MDVlOVx1MDVkYyBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhc
dTA1ZTggQSBcdTA1ZDBcdTA1ZGMgXHUwNWU0XHUwNWQzIEJBVCsgXHUwNWQxXHUwNWQyXHUwNWQx
IHttaWN9LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewog
ICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVlOVx1MDVkN1x1MDVkNVx1
MDVlOCBcdTA1ZTlcdTA1ZGMgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChcdTIyMTIpIFx1MDVk
MFx1MDVkYyBcdTA1ZTRcdTA1ZDMgQkFUXHUyMjEyIFx1MDVkMVx1MDVkMlx1MDVkMSB7bWljfS4i
LAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAg
ICJ0ZXh0IjogIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVl
OCBCOiBcdTA1ZDdcdTA1ZDVcdTA1ZDJcdTA1ZDQgXHUwNWUyXHUwNWRjIFYgREMuIFx1MDVkN1x1
MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWUyXHUwNWRjIEJBVCssIFx1
MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWUyXHUwNWRjIEJB
VFx1MjIxMiBcdTA1ZTlcdTA1ZGMge21pY30uIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAg
ICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZTBcdTA1ZDcg
XHUwNWQwXHUwNWVhIHttaWN9IDMgXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkZS17ZG9uZ2xlfSBc
dTA1ZTJcdTA1ZGMgXHUwNWUxXHUwNWU0XHUwNWQ1XHUwNWQyLCBcdTA1ZTdcdTA1ZDUgXHUwNWU4
XHUwNWQwXHUwNWQ5XHUwNWQ5XHUwNWQ0IFx1MDVkMVx1MDVkOVx1MDVlMFx1MDVkOVx1MDVkNFx1
MDVkZC4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAg
ICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVkM1x1MDVkY1x1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUw
NWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNy4iLAog
ICAgICAgICAgIndhaXQiOiAibWljX2xpbmsiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAg
ICAidGV4dCI6ICJcdTA1ZGJcdTA1ZDFcdTA1ZDQgXHUwNWRlXHUwNWQ2XHUwNWQyXHUwNWRmIFx1
MDVkNVx1MDVkZVx1MDVkMFx1MDVkNVx1MDVkNVx1MDVlOFx1MDVlOCwgXHUwNWQ0XHUwNWU5XHUw
NWVhXHUwNWU3IFx1MDVkNFx1MDVlYVx1MDVlOFx1MDVkMFx1MDVkNVx1MDVlYSBcdTA1ZDEtQkIs
IFx1MDVkNVx1MDVkMFx1MDVkYyBcdTA1ZWFcdTA1ZDNcdTA1ZDFcdTA1ZTggXHUwNWQxXHUwNWQ2
XHUwNWRlXHUwNWRmIFx1MDVkNFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkOFx1MDVkNC4iLAogICAg
ICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJlYWNoIjogWwog
ICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVkNlx1MDVlMFx1MDVkNCBcdTA1
ZDFcdTA1ZTZcdTA1ZTJcdTA1ZDMgXHUwNWQ0XHUwNWQ2XHUwNWQ0OiB7dmFsdWV9LiIsCiAgICAg
ICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQi
OiAiXHUwNWQxXHUwNWU2XHUwNWUyXHUwNWQzIFwiVVNCXCIgXHUwNWQxXHUwNWRjXHUwNWQxXHUw
NWQzOiBcdTA1ZGJcdTA1ZDFcdTA1ZDQgXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1
MDVlNyBcdTA1ZDVcdTA1ZTBcdTA1ZWFcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVkN1x1
MDVkNVx1MDVkOFx1MDVkOVx1MDVkZCBcdTA1ZGUtQkFUKyBcdTA1ZDUtQkFUXHUyMjEyLiBcdTA1
ZDFcdTA1ZTZcdTA1ZTJcdTA1ZDMgXCJcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZDRcIiBc
dTA1ZDNcdTA1ZGNcdTA1ZDIuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwK
ICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDFcdTA1ZTZcdTA1ZTJcdTA1ZDMgXCJV
U0JcIiBcdTA1ZDFcdTA1ZGNcdTA1ZDFcdTA1ZDM6IFx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZDBc
dTA1ZWEge21pY30gXHUwNWQxXHUwNWRiXHUwNWQxXHUwNWRjIFVTQiBcdTA1ZThcdTA1ZDJcdTA1
ZDlcdTA1ZGMgXHUwNWQzXHUwNWU4XHUwNWRhIFx1MDVkZVx1MDVkMyBcdTA1ZDQtVVNCIFx1MDVk
Y1x1MDVkZVx1MDVkOFx1MDVlMlx1MDVkZiBcdTA1ZDBcdTA1ZDUgXHUwNWRjLUJCLiBcdTA1ZDFc
dTA1ZTZcdTA1ZTJcdTA1ZDMgXCJcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZDRcIiBcdTA1
ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQwXHUwNWQ5XHUwNWRmIFx1MDVkYlx1MDVkMVx1MDVk
YyBVU0IuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAg
ICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZGVcdTA1ZWFcdTA1ZGYgXHUwNWU5LXtkb25nbGV9
IFx1MDVkOVx1MDVlOVx1MDVkZVx1MDVlMiBcdTA1ZDBcdTA1ZWEge21pY30uIiwKICAgICAgICAg
ICJ3YWl0IjogIm1pY19saW5rIgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQi
OiAiXHUwNWQxXHUwNWQ2XHUwNWRlXHUwNWRmIFx1MDVkNFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVk
OFx1MDVkNCBcdTA1ZTdcdTA1ZThcdTA1ZDAgXHUwNWQ2XHUwNWU4XHUwNWRkOiBcdTA1ZGVcdTA1
ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZDFcdTA1
ZTZcdTA1ZTJcdTA1ZDMgXCJcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZDRcIiwgXHUwNWRl
XHUwNWRlXHUwNWQzIFx1MDVkNC1VU0IgXHUwNWQxXHUwNWU2XHUwNWUyXHUwNWQzIFwiVVNCXCIu
IFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkMyBtQSBcdTA1ZDVcdTA1ZGVcdTA1ZWFcdTA1ZDcuIiwK
ICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfQogICAgICBdLAogICAgICAiZmluaXNo
IjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVlMFx1MDVlYVx1MDVlNyBcdTA1
ZDBcdTA1ZWEgXHUwNWRiXHUwNWQxXHUwNWRjIFx1MDVkNC1VU0IgXHUwNWQ0XHUwNWU4XHUwNWQy
XHUwNWQ5XHUwNWRjIFx1MDVkZS17bWljfS4iLAogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9v
ZmYiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZDdc
dTA1ZDZcdTA1ZTggXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZDNc
dTA1ZThcdTA1ZGEgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUw
NWU4IEEgXHUwNWQwXHUwNWRjIEJBVCsvQkFUXHUyMjEyIFx1MDVkNVx1MDVkNFx1MDVkM1x1MDVk
Y1x1MDVlNyBcdTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDUuIiwKICAgICAgICAgICJ3YWl0IjogIm5l
eHQiCiAgICAgICAgfQogICAgICBdLAogICAgICAibmVlZHNfZ2VhciI6ICJcdTA1ZGVcdTA1ZDMg
VVNCIChVU0IgdGVzdGVyKSIKICAgIH0sCiAgICB7CiAgICAgICJpZCI6ICJtMDEtc2VsZi1ub2lz
ZSIsCiAgICAgICJzdGFnZSI6IDIsCiAgICAgICJ0aXRsZSI6ICJcdTA1ZThcdTA1ZTJcdTA1ZTkg
XHUwNWUyXHUwNWU2XHUwNWRlXHUwNWQ5IFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZGVcdTA1ZDlc
dTA1ZTdcdTA1ZThcdTA1ZDVcdTA1ZTRcdTA1ZDVcdTA1ZGYiLAogICAgICAid2h5IjogIlx1MDVl
OFx1MDVlNlx1MDVlNFx1MDVlYSBcdTA1ZDRcdTA1ZThcdTA1ZTJcdTA1ZTkgXHUwNWU5XHUwNWRj
IFx1MDVkNFx1MDVkZVx1MDVkOVx1MDVlN1x1MDVlOFx1MDVkNVx1MDVlNFx1MDVkNVx1MDVkZiBc
dTA1ZDFcdTA1ZDdcdTA1ZDNcdTA1ZTggXHUwNWU5XHUwNWU3XHUwNWQ4LiBcdTA1ZDZcdTA1ZDQg
XHUwNWQ0XHUwNWQyXHUwNWQxXHUwNWQ1XHUwNWRjIFx1MDVkNFx1MDVlYVx1MDVkN1x1MDVlYVx1
MDVkNVx1MDVkZiBcdTA1ZGNcdTA1ZGJcdTA1ZGMgU05SIFx1MDVlOVx1MDVlMFx1MDVkZVx1MDVk
M1x1MDVkNVx1MDVkMyBcdTA1ZDBcdTA1ZDdcdTA1ZTggXHUwNWRiXHUwNWRhLiIsCiAgICAgICJt
b2RlIjogInVzYiIsCiAgICAgICJyZWNvcmQiOiB0cnVlLAogICAgICAic2V0dGxlX3MiOiAyLAog
ICAgICAiZ2VhciI6IFsKICAgICAgICAiXHUwNWUxXHUwNWU0XHUwNWQ1XHUwNWQyIFx1MDVkMFx1
MDVkNSBcdTA1ZGVcdTA1ZDJcdTA1ZDFcdTA1ZWEiCiAgICAgIF0sCiAgICAgICJzZXR1cCI6IFsK
ICAgICAgICAie21pY30gXHUwNWQxLVVTQiwgXHUwNWU4XHUwNWQzXHUwNWQ5XHUwNWQ1IFx1MDVk
Ylx1MDVkMVx1MDVkNVx1MDVkOSwgXHUwNWQ3XHUwNWQzXHUwNWU4IFx1MDVlOVx1MDVlN1x1MDVk
OC4iCiAgICAgIF0sCiAgICAgICJwYXJhbXMiOiB7CiAgICAgICAgImxpbmsiOiAidXNiIiwKICAg
ICAgICAic3JjIjogIm1pYyIsCiAgICAgICAgInJhdGUiOiAxNjAwMCwKICAgICAgICAiY29kZWMi
OiAicGNtMTYiLAogICAgICAgICJmcmFtZV9tcyI6IDIwLAogICAgICAgICJnYWluIjogMTIsCiAg
ICAgICAgInJhZGlvIjogMAogICAgICB9LAogICAgICAic3dlZXAiOiBudWxsLAogICAgICAic3Rl
cF9zIjogMTUsCiAgICAgICJzaWduYWwiOiAic2lsZW5jZSIsCiAgICAgICJtZXRyaWNzIjogWwog
ICAgICAgICJmbG9vcl9kYmZzIiwKICAgICAgICAibGV2ZWxfZGJmcyIsCiAgICAgICAgInBlYWtf
ZGJmcyIsCiAgICAgICAgImRjIgogICAgICBdLAogICAgICAibWFudWFsIjogWwogICAgICAgICJu
b3RlcyIKICAgICAgXSwKICAgICAgInByZXAiOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQi
OiAiXHUwNWQ1XHUwNWQzXHUwNWQwIFx1MDVlOVx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1
ZGVcdTA1ZDZcdTA1ZDlcdTA1ZGYgXHUwNWQwXHUwNWVhIHttaWN9OiAzLjkwIFYsIFx1MDVkNFx1
MDVkMlx1MDVkMVx1MDVkY1x1MDVkNCAwLjUwIEEsIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1
MDVkNCBcdTA1ZDNcdTA1ZDVcdTA1ZGNcdTA1ZTdcdTA1ZWEsIFx1MDVkN1x1MDVkNVx1MDVkOFx1
MDVkOVx1MDVkZCBcdTA1ZTJcdTA1ZGMgQkFUKy9CQVRcdTIyMTIuIiwKICAgICAgICAgICJ3YWl0
IjogIm5leHQiLAogICAgICAgICAgImNhYmxlIjogImN1dCIKICAgICAgICB9LAogICAgICAgIHsK
ICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVkM1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZGJc
dTA1ZDFcdTA1ZGMgXHUwNWQ0XHUwNWQ3XHUwNWVhXHUwNWQ1XHUwNWRhIFx1MDVkZVx1MDVkN1x1
MDVkMVx1MDVlOCBcdTA1ZDBcdTA1ZWEge21pY30gXHUwNWRjLUJCLiIsCiAgICAgICAgICAid2Fp
dCI6ICJtaWNfdXNiX29uIiwKICAgICAgICAgICJjYWJsZSI6ICJjdXQiCiAgICAgICAgfSwKICAg
ICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDFcdTA1ZTggXHUwNWQwXHUwNWVh
IHttaWN9IFx1MDVkMVx1MDVkYlx1MDVkMVx1MDVkYyBVU0IgXHUwNWRjLUJCLiIsCiAgICAgICAg
ICAid2FpdCI6ICJtaWNfdXNiX29uIiwKICAgICAgICAgICJjYWJsZSI6ICJyZWd1bGFyIgogICAg
ICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWUwXHUwNWQ3IFx1
MDVkMFx1MDVlYSB7bWljfSBcdTA1ZTJcdTA1ZGMgXHUwNWUxXHUwNWU0XHUwNWQ1XHUwNWQyIFx1
MDVkMFx1MDVkNSBcdTA1ZGVcdTA1ZDJcdTA1ZDFcdTA1ZWEgXHUwNWRlXHUwNWU3XHUwNWQ1XHUw
NWU0XHUwNWRjXHUwNWVhLCBcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWQ0XHUwNWRlXHUwNWQ5XHUw
NWU3XHUwNWU4XHUwNWQ1XHUwNWU0XHUwNWQ1XHUwNWRmIFx1MDVkYlx1MDVkY1x1MDVlNFx1MDVk
OSBcdTA1ZGVcdTA1ZTJcdTA1ZGNcdTA1ZDQuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAg
ICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGJcdTA1ZDFcdTA1ZDQg
XHUwNWRlXHUwNWQ2XHUwNWQyXHUwNWRmIFx1MDVkNVx1MDVkZVx1MDVkMFx1MDVkNVx1MDVkNVx1
MDVlOFx1MDVlOCwgXHUwNWQ0XHUwNWU5XHUwNWVhXHUwNWU3IFx1MDVkNFx1MDVlYVx1MDVlOFx1
MDVkMFx1MDVkNVx1MDVlYSBcdTA1ZDEtQkIsIFx1MDVkNVx1MDVkMFx1MDVkYyBcdTA1ZWFcdTA1
ZDNcdTA1ZDFcdTA1ZTggXHUwNWQxXHUwNWQ2XHUwNWRlXHUwNWRmIFx1MDVkNFx1MDVkNFx1MDVl
N1x1MDVkY1x1MDVkOFx1MDVkNC4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9
CiAgICAgIF0sCiAgICAgICJlYWNoIjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1
MDVkY1x1MDVkN1x1MDVlNSBcIlx1MDVkNFx1MDVkMVx1MDVkMFwiIFx1MDVkNVx1MDVlOVx1MDVk
ZVx1MDVkNVx1MDVlOCBcdTA1ZTJcdTA1ZGMgXHUwNWU5XHUwNWU3XHUwNWQ4IDE1IFx1MDVlOVx1
MDVlMFx1MDVkOVx1MDVkNVx1MDVlYS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAg
ICB9CiAgICAgIF0sCiAgICAgICJmaW5pc2giOiBbXQogICAgfSwKICAgIHsKICAgICAgImlkIjog
Im0wMi1nYWluLWNsaXBwaW5nIiwKICAgICAgInN0YWdlIjogMiwKICAgICAgInRpdGxlIjogIlx1
MDVkNFx1MDVkMlx1MDVkMVx1MDVlOCBcdTA1ZDNcdTA1ZDlcdTA1ZDJcdTA1ZDlcdTA1ZDhcdTA1
ZGNcdTA1ZDksIFx1MDVlOFx1MDVkNVx1MDVkNVx1MDVkOVx1MDVkNCBcdTA1ZDUtREMiLAogICAg
ICAid2h5IjogIlx1MDVkZVx1MDVkNVx1MDVlNlx1MDVkMCBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUw
NWQ0XHUwNWQyXHUwNWQxXHUwNWU4IFx1MDVlOVx1MDVkMVx1MDVkNSBcdTA1ZDRcdTA1ZDhcdTA1
ZDVcdTA1ZGYgXHUwNWQ3XHUwNWQ2XHUwNWU3IFx1MDVkNVx1MDVkMVx1MDVlOFx1MDVkNVx1MDVl
OCBcdTA1ZDFcdTA1ZGNcdTA1ZDkgXHUwNWU4XHUwNWQ1XHUwNWQ1XHUwNWQ5XHUwNWQ0LiBcdTA1
ZTdcdTA1ZDVcdTA1ZDFcdTA1ZTIgXHUwNWQwXHUwNWVhIFx1MDVlMlx1MDVlOFx1MDVkYSBcdTA1
ZDQtZ2FpbiBcdTA1ZGNcdTA1ZGJcdTA1ZGMgXHUwNWU5XHUwNWQwXHUwNWU4IFx1MDVkNFx1MDVk
MVx1MDVkM1x1MDVkOVx1MDVlN1x1MDVkNVx1MDVlYS4iLAogICAgICAibW9kZSI6ICJ1c2IiLAog
ICAgICAicmVjb3JkIjogdHJ1ZSwKICAgICAgInNldHRsZV9zIjogMiwKICAgICAgImdlYXIiOiBb
CiAgICAgICAgIlx1MDVlOFx1MDVkZVx1MDVlN1x1MDVkNVx1MDVkYyBcdTA1ZTlcdTA1ZGMgQkIi
LAogICAgICAgICJcdTA1ZTFcdTA1ZThcdTA1ZDJcdTA1ZGMiCiAgICAgIF0sCiAgICAgICJzZXR1
cCI6IFsKICAgICAgICAie21pY30gXHUwNWQxLVVTQiwgMzAgXHUwNWUxXCJcdTA1ZGUgXHUwNWRl
XHUwNWQ1XHUwNWRjIFx1MDVkNFx1MDVlOFx1MDVkZVx1MDVlN1x1MDVkNVx1MDVkYyBcdTA1ZTlc
dTA1ZGMgQkIuIgogICAgICBdLAogICAgICAicGFyYW1zIjogewogICAgICAgICJsaW5rIjogInVz
YiIsCiAgICAgICAgInNyYyI6ICJtaWMiLAogICAgICAgICJyYXRlIjogMTYwMDAsCiAgICAgICAg
ImNvZGVjIjogInBjbTE2IiwKICAgICAgICAiZnJhbWVfbXMiOiAyMCwKICAgICAgICAicmFkaW8i
OiAwCiAgICAgIH0sCiAgICAgICJzd2VlcCI6IHsKICAgICAgICAia2V5IjogImdhaW4iLAogICAg
ICAgICJ2YWx1ZXMiOiBbCiAgICAgICAgICAwLAogICAgICAgICAgNiwKICAgICAgICAgIDEyLAog
ICAgICAgICAgMTgsCiAgICAgICAgICAyNCwKICAgICAgICAgIDMwCiAgICAgICAgXQogICAgICB9
LAogICAgICAic3RlcF9zIjogOCwKICAgICAgInNpZ25hbCI6ICJ0b25lMWsiLAogICAgICAibWV0
cmljcyI6IFsKICAgICAgICAibGV2ZWxfZGJmcyIsCiAgICAgICAgInBlYWtfZGJmcyIsCiAgICAg
ICAgImNsaXAiLAogICAgICAgICJzbnJfZGIiLAogICAgICAgICJ0aGRfcGN0IiwKICAgICAgICAi
ZGMiCiAgICAgIF0sCiAgICAgICJtYW51YWwiOiBbCiAgICAgICAgInJhdGluZyIsCiAgICAgICAg
Im5vdGVzIgogICAgICBdLAogICAgICAicHJlcCI6IFsKICAgICAgICB7CiAgICAgICAgICAidGV4
dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IFx1
MDVkZVx1MDVkNlx1MDVkOVx1MDVkZiBcdTA1ZDBcdTA1ZWEge21pY306IDMuOTAgViwgXHUwNWQ0
XHUwNWQyXHUwNWQxXHUwNWRjXHUwNWQ0IDAuNTAgQSwgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQw
XHUwNWQ0IFx1MDVkM1x1MDVkNVx1MDVkY1x1MDVlN1x1MDVlYSwgXHUwNWQ3XHUwNWQ1XHUwNWQ4
XHUwNWQ5XHUwNWRkIFx1MDVlMlx1MDVkYyBCQVQrL0JBVFx1MjIxMi4iLAogICAgICAgICAgIndh
aXQiOiAibmV4dCIsCiAgICAgICAgICAiY2FibGUiOiAiY3V0IgogICAgICAgIH0sCiAgICAgICAg
ewogICAgICAgICAgInRleHQiOiAiXHUwNWQ1XHUwNWQzXHUwNWQwIFx1MDVlOVx1MDVkNFx1MDVk
Ylx1MDVkMVx1MDVkYyBcdTA1ZDRcdTA1ZDdcdTA1ZWFcdTA1ZDVcdTA1ZGEgXHUwNWRlXHUwNWQ3
XHUwNWQxXHUwNWU4IFx1MDVkMFx1MDVlYSB7bWljfSBcdTA1ZGMtQkIuIiwKICAgICAgICAgICJ3
YWl0IjogIm1pY191c2Jfb24iLAogICAgICAgICAgImNhYmxlIjogImN1dCIKICAgICAgICB9LAog
ICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZDBcdTA1
ZWEge21pY30gXHUwNWQxXHUwNWRiXHUwNWQxXHUwNWRjIFVTQiBcdTA1ZGMtQkIuIiwKICAgICAg
ICAgICJ3YWl0IjogIm1pY191c2Jfb24iLAogICAgICAgICAgImNhYmxlIjogInJlZ3VsYXIiCiAg
ICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZTBcdTA1ZDcg
XHUwNWQwXHUwNWVhIHttaWN9IDMwIFx1MDVlMVwiXHUwNWRlIFx1MDVkZVx1MDVkNVx1MDVkYyBc
dTA1ZDRcdTA1ZThcdTA1ZGVcdTA1ZTdcdTA1ZDVcdTA1ZGMgXHUwNWU5XHUwNWRjIEJCLCBcdTA1
ZDdcdTA1ZDVcdTA1ZTggXHUwNWQ0XHUwNWRlXHUwNWQ5XHUwNWU3XHUwNWU4XHUwNWQ1XHUwNWU0
XHUwNWQ1XHUwNWRmIFx1MDVlNFx1MDVkNVx1MDVlMFx1MDVkNCBcdTA1ZGNcdTA1ZThcdTA1ZGVc
dTA1ZTdcdTA1ZDVcdTA1ZGMuIFx1MDVlMlx1MDVkNVx1MDVlNlx1MDVkZVx1MDVlYSBCQiBcdTA1
ZTJcdTA1ZGMgNTAlLCBcdTA1ZDVcdTA1ZDBcdTA1ZGMgXHUwNWVhXHUwNWU5XHUwNWUwXHUwNWQ0
IFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNCBcdTA1ZTJcdTA1ZDMgXHUwNWUxXHUwNWQ1XHUwNWUz
IFx1MDVkNFx1MDVkMVx1MDVkM1x1MDVkOVx1MDVlN1x1MDVkNC4iLAogICAgICAgICAgIndhaXQi
OiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJlYWNoIjogWwogICAgICAgIHsKICAg
ICAgICAgICJ0ZXh0IjogIlx1MDVkMFx1MDVkYyBcdTA1ZWFcdTA1ZDZcdTA1ZDlcdTA1ZDYgXHUw
NWQwXHUwNWVhIHttaWN9IFx1MDVkNVx1MDVkMFx1MDVlYSBCQi4gXHUwNWRjXHUwNWQ3XHUwNWU1
IFwiXHUwNWQ0XHUwNWQxXHUwNWQwXCIuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAg
ICAgfQogICAgICBdLAogICAgICAiZmluaXNoIjogW10KICAgIH0sCiAgICB7CiAgICAgICJpZCI6
ICJtMDMtbWF4LWxldmVsIiwKICAgICAgInN0YWdlIjogMiwKICAgICAgInRpdGxlIjogIlx1MDVl
OFx1MDVkZVx1MDVkNCBcdTA1ZGVcdTA1ZTdcdTA1ZTFcdTA1ZDlcdTA1ZGVcdTA1ZGNcdTA1ZDlc
dTA1ZWEgXHUwNWRjXHUwNWU0XHUwNWUwXHUwNWQ5IFx1MDVlMlx1MDVkOVx1MDVkNVx1MDVkNVx1
MDVlYSIsCiAgICAgICJ3aHkiOiAiXHUwNWRiXHUwNWRlXHUwNWQ0IFx1MDVlN1x1MDVlOFx1MDVk
NVx1MDVkMSBcdTA1ZDVcdTA1ZDdcdTA1ZDZcdTA1ZTcgXHUwNWQwXHUwNWU0XHUwNWU5XHUwNWU4
IFx1MDVkY1x1MDVkNFx1MDVlOVx1MDVkZVx1MDVkOVx1MDVlMiBcdTA1ZGNcdTA1ZGVcdTA1ZDlc
dTA1ZTdcdTA1ZThcdTA1ZDVcdTA1ZTRcdTA1ZDVcdTA1ZGYgXHUwNWQxXHUwNWQ0XHUwNWQyXHUw
NWQxXHUwNWU4IDAgXHUwNWRjXHUwNWU0XHUwNWUwXHUwNWQ5IFx1MDVlOVx1MDVkNFx1MDVkNVx1
MDVkMCBcdTA1ZGVcdTA1ZWFcdTA1ZTJcdTA1ZDVcdTA1ZDVcdTA1ZWEuIFx1MDVlN1x1MDVkNVx1
MDVkMVx1MDVlMiBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWRlXHUwNWU4XHUwNWQ3XHUwNWU3IFx1
MDVkNFx1MDVkZVx1MDVkOVx1MDVlMFx1MDVkOVx1MDVkZVx1MDVkY1x1MDVkOSBcdTA1ZGVcdTA1
ZDRcdTA1ZTRcdTA1ZDQuIiwKICAgICAgIm1vZGUiOiAidXNiIiwKICAgICAgInJlY29yZCI6IHRy
dWUsCiAgICAgICJzZXR0bGVfcyI6IDIsCiAgICAgICJnZWFyIjogWwogICAgICAgICJcdTA1ZThc
dTA1ZGVcdTA1ZTdcdTA1ZDVcdTA1ZGMgXHUwNWU5XHUwNWRjIEJCIiwKICAgICAgICAiXHUwNWUx
XHUwNWU4XHUwNWQyXHUwNWRjIgogICAgICBdLAogICAgICAic2V0dXAiOiBbCiAgICAgICAgIntt
aWN9IFx1MDVkMS1VU0IsIGdhaW4gMCwgXHUwNWQ0XHUwNWU4XHUwNWRlXHUwNWU3XHUwNWQ1XHUw
NWRjIFx1MDVlOVx1MDVkYyBCQiBcdTA1ZDFcdTA1ZTJcdTA1ZDVcdTA1ZTZcdTA1ZGVcdTA1ZDQg
XHUwNWU3XHUwNWQxXHUwNWQ1XHUwNWUyXHUwNWQ0LiIKICAgICAgXSwKICAgICAgInBhcmFtcyI6
IHsKICAgICAgICAibGluayI6ICJ1c2IiLAogICAgICAgICJzcmMiOiAibWljIiwKICAgICAgICAi
cmF0ZSI6IDE2MDAwLAogICAgICAgICJjb2RlYyI6ICJwY20xNiIsCiAgICAgICAgImdhaW4iOiAw
LAogICAgICAgICJyYWRpbyI6IDAKICAgICAgfSwKICAgICAgInN3ZWVwIjogbnVsbCwKICAgICAg
Im1hbnVhbF9zd2VlcCI6IHsKICAgICAgICAiZmllbGQiOiAiZGlzdGFuY2VfbSIsCiAgICAgICAg
InZhbHVlcyI6IFsKICAgICAgICAgIDAuNSwKICAgICAgICAgIDAuMiwKICAgICAgICAgIDAuMSwK
ICAgICAgICAgIDAuMDUKICAgICAgICBdCiAgICAgIH0sCiAgICAgICJzdGVwX3MiOiA2LAogICAg
ICAic2lnbmFsIjogInRvbmUxayIsCiAgICAgICJtZXRyaWNzIjogWwogICAgICAgICJsZXZlbF9k
YmZzIiwKICAgICAgICAicGVha19kYmZzIiwKICAgICAgICAiY2xpcCIsCiAgICAgICAgInRoZF9w
Y3QiCiAgICAgIF0sCiAgICAgICJtYW51YWwiOiBbCiAgICAgICAgImRpc3RhbmNlX20iLAogICAg
ICAgICJub3RlcyIKICAgICAgXSwKICAgICAgInByZXAiOiBbCiAgICAgICAgewogICAgICAgICAg
InRleHQiOiAiXHUwNWQ1XHUwNWQzXHUwNWQwIFx1MDVlOVx1MDVkNFx1MDVlMVx1MDVlNFx1MDVl
NyBcdTA1ZGVcdTA1ZDZcdTA1ZDlcdTA1ZGYgXHUwNWQwXHUwNWVhIHttaWN9OiAzLjkwIFYsIFx1
MDVkNFx1MDVkMlx1MDVkMVx1MDVkY1x1MDVkNCAwLjUwIEEsIFx1MDVkOVx1MDVlNlx1MDVkOVx1
MDVkMFx1MDVkNCBcdTA1ZDNcdTA1ZDVcdTA1ZGNcdTA1ZTdcdTA1ZWEsIFx1MDVkN1x1MDVkNVx1
MDVkOFx1MDVkOVx1MDVkZCBcdTA1ZTJcdTA1ZGMgQkFUKy9CQVRcdTIyMTIuIiwKICAgICAgICAg
ICJ3YWl0IjogIm5leHQiLAogICAgICAgICAgImNhYmxlIjogImN1dCIKICAgICAgICB9LAogICAg
ICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVkM1x1MDVkMCBcdTA1ZTlcdTA1ZDRc
dTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWQ0XHUwNWQ3XHUwNWVhXHUwNWQ1XHUwNWRhIFx1MDVkZVx1
MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZDBcdTA1ZWEge21pY30gXHUwNWRjLUJCLiIsCiAgICAgICAg
ICAid2FpdCI6ICJtaWNfdXNiX29uIiwKICAgICAgICAgICJjYWJsZSI6ICJjdXQiCiAgICAgICAg
fSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDFcdTA1ZTggXHUwNWQw
XHUwNWVhIHttaWN9IFx1MDVkMVx1MDVkYlx1MDVkMVx1MDVkYyBVU0IgXHUwNWRjLUJCLiIsCiAg
ICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29uIiwKICAgICAgICAgICJjYWJsZSI6ICJyZWd1bGFy
IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWUyXHUwNWQ1XHUw
NWU2XHUwNWRlXHUwNWVhIEJCIFx1MDVlMlx1MDVkYyA4MCUsIFx1MDVkNVx1MDVkMFx1MDVkYyBc
dTA1ZWFcdTA1ZTlcdTA1ZTBcdTA1ZDQgXHUwNWQwXHUwNWQ1XHUwNWVhXHUwNWQ0IFx1MDVlMlx1
MDVkMyBcdTA1ZTFcdTA1ZDVcdTA1ZTMgXHUwNWQ0XHUwNWQxXHUwNWQzXHUwNWQ5XHUwNWU3XHUw
NWQ0LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAg
ImVhY2giOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWUwXHUwNWQ3
IFx1MDVkMFx1MDVlYSBcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWQ0XHUwNWRlXHUwNWQ5XHUwNWU3
XHUwNWU4XHUwNWQ1XHUwNWU0XHUwNWQ1XHUwNWRmIFx1MDVlOVx1MDVkYyB7bWljfSB7dmFsdWV9
IFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZGVcdTA1ZDRcdTA1ZThcdTA1ZGVcdTA1ZTdcdTA1ZDVc
dTA1ZGMgXHUwNWU5XHUwNWRjIEJCLCBcdTA1ZTRcdTA1ZDVcdTA1ZTBcdTA1ZDQgXHUwNWQwXHUw
NWRjXHUwNWQ5XHUwNWQ1LiBcdTA1ZGVcdTA1ZDNcdTA1ZDVcdTA1ZDMgXHUwNWQxXHUwNWUxXHUw
NWU4XHUwNWQyXHUwNWRjLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAg
ICAgXSwKICAgICAgImZpbmlzaCI6IFtdCiAgICB9LAogICAgewogICAgICAiaWQiOiAibTA0LWZy
ZXEtcmVzcG9uc2UiLAogICAgICAic3RhZ2UiOiAyLAogICAgICAidGl0bGUiOiAiXHUwNWVhXHUw
NWQyXHUwNWQ1XHUwNWQxXHUwNWVhIFx1MDVlYVx1MDVkM1x1MDVlOCAoMTAwIEh6IFx1MDVlMlx1
MDVkMyA4IGtIeikiLAogICAgICAid2h5IjogIlx1MDVkMFx1MDVkOVx1MDVkYSBcdTA1ZDRcdTA1
ZGVcdTA1ZDlcdTA1ZTdcdTA1ZThcdTA1ZDVcdTA1ZTRcdTA1ZDVcdTA1ZGYgXHUwNWQ1XHUwNWQ0
XHUwNWRlXHUwNWUxXHUwNWUwXHUwNWRmIFx1MDVkZVx1MDVlMlx1MDVlNlx1MDVkMVx1MDVkOVx1
MDVkZCBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWU2XHUwNWRjXHUwNWQ5XHUwNWRjLiBcdTA1ZDRc
dTA1ZTlcdTA1ZDVcdTA1ZDVcdTA1ZDBcdTA1ZWFcdTA1ZDkgXHUwNWQxXHUwNWQ5XHUwNWRmIFx1
MDVkY1x1MDVkNVx1MDVkN1x1MDVkNVx1MDVlYSBcdTA1ZDVcdTA1ZDRcdTA1ZDJcdTA1ZDNcdTA1
ZThcdTA1ZDVcdTA1ZWEgKFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNSBcdTA1ZThcdTA1ZGVcdTA1
ZTdcdTA1ZDVcdTA1ZGMpLCBcdTA1ZGNcdTA1ZDAgXHUwNWRlXHUwNWQzXHUwNWQ5XHUwNWQzXHUw
NWQ0IFx1MDVkZVx1MDVkNVx1MDVkN1x1MDVkY1x1MDVkOFx1MDVlYS4iLAogICAgICAibW9kZSI6
ICJ1c2IiLAogICAgICAicmVjb3JkIjogdHJ1ZSwKICAgICAgInNldHRsZV9zIjogMiwKICAgICAg
ImdlYXIiOiBbCiAgICAgICAgIlx1MDVlOFx1MDVkZVx1MDVlN1x1MDVkNVx1MDVkYyBcdTA1ZTlc
dTA1ZGMgQkIiLAogICAgICAgICJcdTA1ZTFcdTA1ZThcdTA1ZDJcdTA1ZGMiCiAgICAgIF0sCiAg
ICAgICJzZXR1cCI6IFsKICAgICAgICAie21pY30gXHUwNWQxLVVTQiwgXHUwNWU3XHUwNWU2XHUw
NWQxIDQ0MTAwLCAzMCBcdTA1ZTFcIlx1MDVkZSBcdTA1ZGVcdTA1ZDRcdTA1ZThcdTA1ZGVcdTA1
ZTdcdTA1ZDVcdTA1ZGMgXHUwNWU5XHUwNWRjIEJCLiIKICAgICAgXSwKICAgICAgInBhcmFtcyI6
IHsKICAgICAgICAibGluayI6ICJ1c2IiLAogICAgICAgICJzcmMiOiAibWljIiwKICAgICAgICAi
cmF0ZSI6IDQ0MTAwLAogICAgICAgICJjb2RlYyI6ICJwY20xNiIsCiAgICAgICAgImdhaW4iOiAx
MiwKICAgICAgICAicmFkaW8iOiAwCiAgICAgIH0sCiAgICAgICJzd2VlcCI6IG51bGwsCiAgICAg
ICJzdGVwX3MiOiA4LAogICAgICAic2lnbmFsIjogInN3ZWVwIiwKICAgICAgIm1ldHJpY3MiOiBb
CiAgICAgICAgImZyIiwKICAgICAgICAibGV2ZWxfZGJmcyIKICAgICAgXSwKICAgICAgIm1hbnVh
bCI6IFsKICAgICAgICAibm90ZXMiCiAgICAgIF0sCiAgICAgICJwcmVwIjogWwogICAgICAgIHsK
ICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVkM1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZTFc
dTA1ZTRcdTA1ZTcgXHUwNWRlXHUwNWQ2XHUwNWQ5XHUwNWRmIFx1MDVkMFx1MDVlYSB7bWljfTog
My45MCBWLCBcdTA1ZDRcdTA1ZDJcdTA1ZDFcdTA1ZGNcdTA1ZDQgMC41MCBBLCBcdTA1ZDlcdTA1
ZTZcdTA1ZDlcdTA1ZDBcdTA1ZDQgXHUwNWQzXHUwNWQ1XHUwNWRjXHUwNWU3XHUwNWVhLCBcdTA1
ZDdcdTA1ZDVcdTA1ZDhcdTA1ZDlcdTA1ZGQgXHUwNWUyXHUwNWRjIEJBVCsvQkFUXHUyMjEyLiIs
CiAgICAgICAgICAid2FpdCI6ICJuZXh0IiwKICAgICAgICAgICJjYWJsZSI6ICJjdXQiCiAgICAg
ICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUw
NWU5XHUwNWQ0XHUwNWRiXHUwNWQxXHUwNWRjIFx1MDVkNFx1MDVkN1x1MDVlYVx1MDVkNVx1MDVk
YSBcdTA1ZGVcdTA1ZDdcdTA1ZDFcdTA1ZTggXHUwNWQwXHUwNWVhIHttaWN9IFx1MDVkYy1CQi4i
LAogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vbiIsCiAgICAgICAgICAiY2FibGUiOiAiY3V0
IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQxXHUw
NWU4IFx1MDVkMFx1MDVlYSB7bWljfSBcdTA1ZDFcdTA1ZGJcdTA1ZDFcdTA1ZGMgVVNCIFx1MDVk
Yy1CQi4iLAogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vbiIsCiAgICAgICAgICAiY2FibGUi
OiAicmVndWxhciIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVk
NFx1MDVlMFx1MDVkNyBcdTA1ZDBcdTA1ZWEge21pY30gMzAgXHUwNWUxXCJcdTA1ZGUgXHUwNWRl
XHUwNWQ1XHUwNWRjIFx1MDVkNFx1MDVlOFx1MDVkZVx1MDVlN1x1MDVkNVx1MDVkYyBcdTA1ZTlc
dTA1ZGMgQkIsIFx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZDRcdTA1ZGVcdTA1ZDlcdTA1ZTdcdTA1
ZThcdTA1ZDVcdTA1ZTRcdTA1ZDVcdTA1ZGYgXHUwNWU0XHUwNWQ1XHUwNWUwXHUwNWQ0IFx1MDVk
Y1x1MDVlOFx1MDVkZVx1MDVlN1x1MDVkNVx1MDVkYy4gXHUwNWUyXHUwNWQ1XHUwNWU2XHUwNWRl
XHUwNWVhIEJCIFx1MDVlMlx1MDVkYyA1MCUsIFx1MDVkNVx1MDVkMFx1MDVkYyBcdTA1ZWFcdTA1
ZTlcdTA1ZTBcdTA1ZDQgXHUwNWQwXHUwNWQ1XHUwNWVhXHUwNWQ0IFx1MDVlMlx1MDVkMyBcdTA1
ZTFcdTA1ZDVcdTA1ZTMgXHUwNWQ0XHUwNWQxXHUwNWQzXHUwNWQ5XHUwNWU3XHUwNWQ0LiIsCiAg
ICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImVhY2giOiBb
CiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQwXHUwNWRjIFx1MDVlYVx1MDVkNlx1
MDVkOVx1MDVkNiBcdTA1ZDNcdTA1ZDFcdTA1ZTguIFx1MDVkY1x1MDVkN1x1MDVlNSBcIlx1MDVk
NFx1MDVkMVx1MDVkMFwiLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAg
ICAgXSwKICAgICAgImZpbmlzaCI6IFtdCiAgICB9LAogICAgewogICAgICAiaWQiOiAibTA1LW1p
Yy1vcmllbnRhdGlvbiIsCiAgICAgICJzdGFnZSI6IDIsCiAgICAgICJ0aXRsZSI6ICJcdTA1ZGJc
dTA1ZDlcdTA1ZDVcdTA1ZDVcdTA1ZGYgXHUwNWQ0XHUwNWRlXHUwNWQ5XHUwNWU3XHUwNWU4XHUw
NWQ1XHUwNWU0XHUwNWQ1XHUwNWRmIFx1MDVkZVx1MDVkNVx1MDVkYyBcdTA1ZDRcdTA1ZGVcdTA1
ZTdcdTA1ZDVcdTA1ZTgiLAogICAgICAid2h5IjogIlx1MDVkNFx1MDVkZVx1MDVkOVx1MDVlN1x1
MDVlOFx1MDVkNVx1MDVlNFx1MDVkNVx1MDVkZiBcdTA1ZDRcdTA1ZDVcdTA1ZDAgXHUwNWQ3XHUw
NWQ1XHUwNWU4IFx1MDVkMVx1MDVlNlx1MDVkMyBcdTA1ZDBcdTA1ZDdcdTA1ZDMgXHUwNWU5XHUw
NWRjIFx1MDVkNFx1MDVkY1x1MDVkNVx1MDVkNy4gXHUwNWRlXHUwNWQ1XHUwNWQzXHUwNWQzIFx1
MDVkYlx1MDVkZVx1MDVkNCBcdTA1ZThcdTA1ZGVcdTA1ZDQgXHUwNWQ1XHUwNWQyXHUwNWQ1XHUw
NWQ1XHUwNWRmIFx1MDVkMFx1MDVkNVx1MDVkMVx1MDVkM1x1MDVkOVx1MDVkZCBcdTA1ZGJcdTA1
ZTlcdTA1ZDRcdTA1ZDVcdTA1ZDAgXHUwNWU0XHUwNWQ1XHUwNWUwXHUwNWQ0IFx1MDVkNFx1MDVl
Nlx1MDVkOVx1MDVkM1x1MDVkNCBcdTA1ZDBcdTA1ZDUgXHUwNWQwXHUwNWQ3XHUwNWQ1XHUwNWU4
XHUwNWQ0LCBcdTA1ZGJcdTA1ZGVcdTA1ZDUgXHUwNWQxXHUwNWRiXHUwNWQ5XHUwNWUxLiIsCiAg
ICAgICJtb2RlIjogInVzYiIsCiAgICAgICJyZWNvcmQiOiB0cnVlLAogICAgICAic2V0dGxlX3Mi
OiAyLAogICAgICAiZ2VhciI6IFsKICAgICAgICAiXHUwNWU4XHUwNWRlXHUwNWU3XHUwNWQ1XHUw
NWRjIFx1MDVlOVx1MDVkYyBCQiIsCiAgICAgICAgIlx1MDVlMVx1MDVlOFx1MDVkMlx1MDVkYyIK
ICAgICAgXSwKICAgICAgInNldHVwIjogWwogICAgICAgICJ7bWljfSBcdTA1ZDEtVVNCLCA1MCBc
dTA1ZTFcIlx1MDVkZSBcdTA1ZGVcdTA1ZDRcdTA1ZThcdTA1ZGVcdTA1ZTdcdTA1ZDVcdTA1ZGMg
XHUwNWU5XHUwNWRjIEJCLiIKICAgICAgXSwKICAgICAgInBhcmFtcyI6IHsKICAgICAgICAibGlu
ayI6ICJ1c2IiLAogICAgICAgICJzcmMiOiAibWljIiwKICAgICAgICAicmF0ZSI6IDE2MDAwLAog
ICAgICAgICJjb2RlYyI6ICJwY20xNiIsCiAgICAgICAgImdhaW4iOiAxMiwKICAgICAgICAicmFk
aW8iOiAwCiAgICAgIH0sCiAgICAgICJzd2VlcCI6IG51bGwsCiAgICAgICJtYW51YWxfc3dlZXAi
OiB7CiAgICAgICAgImZpZWxkIjogIm5vdGVzIiwKICAgICAgICAidmFsdWVzIjogWwogICAgICAg
ICAgIjBcdTAwYjAiLAogICAgICAgICAgIjkwXHUwMGIwIiwKICAgICAgICAgICIxODBcdTAwYjAi
CiAgICAgICAgXQogICAgICB9LAogICAgICAic3RlcF9zIjogOCwKICAgICAgInNpZ25hbCI6ICJz
d2VlcCIsCiAgICAgICJtZXRyaWNzIjogWwogICAgICAgICJsZXZlbF9kYmZzIiwKICAgICAgICAi
ZnIiLAogICAgICAgICJzbnJfZGIiCiAgICAgIF0sCiAgICAgICJtYW51YWwiOiBbCiAgICAgICAg
Im5vdGVzIgogICAgICBdLAogICAgICAicHJlcCI6IFsKICAgICAgICB7CiAgICAgICAgICAidGV4
dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IFx1
MDVkZVx1MDVkNlx1MDVkOVx1MDVkZiBcdTA1ZDBcdTA1ZWEge21pY306IDMuOTAgViwgXHUwNWQ0
XHUwNWQyXHUwNWQxXHUwNWRjXHUwNWQ0IDAuNTAgQSwgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQw
XHUwNWQ0IFx1MDVkM1x1MDVkNVx1MDVkY1x1MDVlN1x1MDVlYSwgXHUwNWQ3XHUwNWQ1XHUwNWQ4
XHUwNWQ5XHUwNWRkIFx1MDVlMlx1MDVkYyBCQVQrL0JBVFx1MjIxMi4iLAogICAgICAgICAgIndh
aXQiOiAibmV4dCIsCiAgICAgICAgICAiY2FibGUiOiAiY3V0IgogICAgICAgIH0sCiAgICAgICAg
ewogICAgICAgICAgInRleHQiOiAiXHUwNWQ1XHUwNWQzXHUwNWQwIFx1MDVlOVx1MDVkNFx1MDVk
Ylx1MDVkMVx1MDVkYyBcdTA1ZDRcdTA1ZDdcdTA1ZWFcdTA1ZDVcdTA1ZGEgXHUwNWRlXHUwNWQ3
XHUwNWQxXHUwNWU4IFx1MDVkMFx1MDVlYSB7bWljfSBcdTA1ZGMtQkIuIiwKICAgICAgICAgICJ3
YWl0IjogIm1pY191c2Jfb24iLAogICAgICAgICAgImNhYmxlIjogImN1dCIKICAgICAgICB9LAog
ICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZDBcdTA1
ZWEge21pY30gXHUwNWQxXHUwNWRiXHUwNWQxXHUwNWRjIFVTQiBcdTA1ZGMtQkIuIiwKICAgICAg
ICAgICJ3YWl0IjogIm1pY191c2Jfb24iLAogICAgICAgICAgImNhYmxlIjogInJlZ3VsYXIiCiAg
ICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZTBcdTA1ZDcg
XHUwNWQwXHUwNWVhIHttaWN9IDUwIFx1MDVlMVwiXHUwNWRlIFx1MDVkZVx1MDVkNVx1MDVkYyBc
dTA1ZDRcdTA1ZThcdTA1ZGVcdTA1ZTdcdTA1ZDVcdTA1ZGMgXHUwNWU5XHUwNWRjIEJCLCBcdTA1
ZDdcdTA1ZDVcdTA1ZTggXHUwNWQ0XHUwNWRlXHUwNWQ5XHUwNWU3XHUwNWU4XHUwNWQ1XHUwNWU0
XHUwNWQ1XHUwNWRmIFx1MDVlNFx1MDVkNVx1MDVlMFx1MDVkNCBcdTA1ZGNcdTA1ZThcdTA1ZGVc
dTA1ZTdcdTA1ZDVcdTA1ZGMuIFx1MDVlMlx1MDVkNVx1MDVlNlx1MDVkZVx1MDVlYSBCQiBcdTA1
ZTJcdTA1ZGMgNTAlLCBcdTA1ZDVcdTA1ZDBcdTA1ZGMgXHUwNWVhXHUwNWU5XHUwNWUwXHUwNWQ0
IFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNCBcdTA1ZTJcdTA1ZDMgXHUwNWUxXHUwNWQ1XHUwNWUz
IFx1MDVkNFx1MDVkMVx1MDVkM1x1MDVkOVx1MDVlN1x1MDVkNC4iLAogICAgICAgICAgIndhaXQi
OiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJlYWNoIjogWwogICAgICAgIHsKICAg
ICAgICAgICJ0ZXh0IjogIlx1MDVlMVx1MDVkNVx1MDVkMVx1MDVkMSBcdTA1ZDBcdTA1ZWEge21p
Y30gXHUwNWQxXHUwNWRlXHUwNWU3XHUwNWQ1XHUwNWRkIFx1MDVkYy17dmFsdWV9OiAwXHUwMGIw
ID0gXHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVkNFx1MDVkZVx1MDVkOVx1MDVlN1x1MDVlOFx1MDVk
NVx1MDVlNFx1MDVkNVx1MDVkZiBcdTA1ZGVcdTA1ZDVcdTA1ZGMgXHUwNWQ0XHUwNWU4XHUwNWRl
XHUwNWU3XHUwNWQ1XHUwNWRjLCA5MFx1MDBiMCA9IFx1MDVkNFx1MDVlNlx1MDVkMywgMTgwXHUw
MGIwID0gXHUwNWQ0XHUwNWQyXHUwNWQxIFx1MDVkY1x1MDVlOFx1MDVkZVx1MDVlN1x1MDVkNVx1
MDVkYy4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAg
ICJmaW5pc2giOiBbXQogICAgfSwKICAgIHsKICAgICAgImlkIjogIm0wNi1zcGVlY2gtMW0iLAog
ICAgICAic3RhZ2UiOiAyLAogICAgICAidGl0bGUiOiAiXHUwNWQzXHUwNWQ5XHUwNWQxXHUwNWQ1
XHUwNWU4IFx1MDVkZVx1MDVkZVx1MDVkOFx1MDVlODogXHUwNWQ0XHUwNWQwXHUwNWQ2XHUwNWUw
XHUwNWQ0IiwKICAgICAgIndoeSI6ICJcdTA1ZTZcdTA1ZDlcdTA1ZDVcdTA1ZGYgXHUwNWQwXHUw
NWQ1XHUwNWQ2XHUwNWRmIFx1MDVkY1x1MDVkM1x1MDVkOVx1MDVkMVx1MDVkNVx1MDVlOCBcdTA1
ZDBcdTA1ZGVcdTA1ZDlcdTA1ZWFcdTA1ZDkgXHUwNWQxXHUwNWRlXHUwNWU4XHUwNWQ3XHUwNWU3
IFx1MDVlOVx1MDVkOVx1MDVkZVx1MDVkNVx1MDVlOSBcdTA1ZThcdTA1ZDJcdTA1ZDlcdTA1ZGMu
IFx1MDVkNFx1MDVkZVx1MDVlMVx1MDVlNFx1MDVlOFx1MDVkOVx1MDVkZCBcdTA1ZGNcdTA1ZDAg
XHUwNWVhXHUwNWQ1XHUwNWU0XHUwNWUxXHUwNWQ5XHUwNWRkIFx1MDVkNFx1MDVkYlx1MDVkNVx1
MDVkYy4iLAogICAgICAibW9kZSI6ICJ1c2IiLAogICAgICAicmVjb3JkIjogdHJ1ZSwKICAgICAg
InNldHRsZV9zIjogMiwKICAgICAgImdlYXIiOiBbCiAgICAgICAgIlx1MDVlMVx1MDVlOFx1MDVk
Mlx1MDVkYyBcdTA1ZDBcdTA1ZDUgXHUwNWUxXHUwNWU4XHUwNWQ4IFx1MDVkZVx1MDVkM1x1MDVk
OVx1MDVkM1x1MDVkNCIKICAgICAgXSwKICAgICAgInNldHVwIjogWwogICAgICAgICJ7bWljfSBc
dTA1ZDEtVVNCLCBcdTA1ZDBcdTA1ZWFcdTA1ZDQgXHUwNWRlXHUwNWQzXHUwNWQxXHUwNWU4IFx1
MDVkZVx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZDBcdTA1ZDdcdTA1ZDMuIgogICAgICBdLAogICAg
ICAicGFyYW1zIjogewogICAgICAgICJsaW5rIjogInVzYiIsCiAgICAgICAgInNyYyI6ICJtaWMi
LAogICAgICAgICJyYXRlIjogMTYwMDAsCiAgICAgICAgImNvZGVjIjogInBjbTE2IiwKICAgICAg
ICAiZ2FpbiI6IDEyLAogICAgICAgICJyYWRpbyI6IDAKICAgICAgfSwKICAgICAgInN3ZWVwIjog
bnVsbCwKICAgICAgInN0ZXBfcyI6IDE1LAogICAgICAic2lnbmFsIjogInNwZWVjaCIsCiAgICAg
ICJtZXRyaWNzIjogWwogICAgICAgICJsZXZlbF9kYmZzIiwKICAgICAgICAicGVha19kYmZzIiwK
ICAgICAgICAiZmxvb3JfZGJmcyIsCiAgICAgICAgImNsaXAiCiAgICAgIF0sCiAgICAgICJtYW51
YWwiOiBbCiAgICAgICAgImRpc3RhbmNlX20iLAogICAgICAgICJyYXRpbmciLAogICAgICAgICJu
b3RlcyIKICAgICAgXSwKICAgICAgInByZXAiOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQi
OiAiXHUwNWQ1XHUwNWQzXHUwNWQwIFx1MDVlOVx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1
ZGVcdTA1ZDZcdTA1ZDlcdTA1ZGYgXHUwNWQwXHUwNWVhIHttaWN9OiAzLjkwIFYsIFx1MDVkNFx1
MDVkMlx1MDVkMVx1MDVkY1x1MDVkNCAwLjUwIEEsIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1
MDVkNCBcdTA1ZDNcdTA1ZDVcdTA1ZGNcdTA1ZTdcdTA1ZWEsIFx1MDVkN1x1MDVkNVx1MDVkOFx1
MDVkOVx1MDVkZCBcdTA1ZTJcdTA1ZGMgQkFUKy9CQVRcdTIyMTIuIiwKICAgICAgICAgICJ3YWl0
IjogIm5leHQiLAogICAgICAgICAgImNhYmxlIjogImN1dCIKICAgICAgICB9LAogICAgICAgIHsK
ICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVkM1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZGJc
dTA1ZDFcdTA1ZGMgXHUwNWQ0XHUwNWQ3XHUwNWVhXHUwNWQ1XHUwNWRhIFx1MDVkZVx1MDVkN1x1
MDVkMVx1MDVlOCBcdTA1ZDBcdTA1ZWEge21pY30gXHUwNWRjLUJCLiIsCiAgICAgICAgICAid2Fp
dCI6ICJtaWNfdXNiX29uIiwKICAgICAgICAgICJjYWJsZSI6ICJjdXQiCiAgICAgICAgfSwKICAg
ICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDFcdTA1ZTggXHUwNWQwXHUwNWVh
IHttaWN9IFx1MDVkMVx1MDVkYlx1MDVkMVx1MDVkYyBVU0IgXHUwNWRjLUJCLiIsCiAgICAgICAg
ICAid2FpdCI6ICJtaWNfdXNiX29uIiwKICAgICAgICAgICJjYWJsZSI6ICJyZWd1bGFyIgogICAg
ICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWUwXHUwNWQ3IFx1
MDVkMFx1MDVlYSB7bWljfSBcdTA1ZTJcdTA1ZGMgXHUwNWUxXHUwNWU0XHUwNWQ1XHUwNWQyIFx1
MDVkMFx1MDVkNSBcdTA1ZGVcdTA1ZDJcdTA1ZDFcdTA1ZWEgXHUwNWRlXHUwNWU3XHUwNWQ1XHUw
NWU0XHUwNWRjXHUwNWVhLCBcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWQ0XHUwNWRlXHUwNWQ5XHUw
NWU3XHUwNWU4XHUwNWQ1XHUwNWU0XHUwNWQ1XHUwNWRmIFx1MDVkYlx1MDVkY1x1MDVlNFx1MDVk
OSBcdTA1ZGVcdTA1ZTJcdTA1ZGNcdTA1ZDQuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAg
ICAgICAgfQogICAgICBdLAogICAgICAiZWFjaCI6IFsKICAgICAgICB7CiAgICAgICAgICAidGV4
dCI6ICJcdTA1ZTlcdTA1ZDEgMSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWRlLXttaWN9LCBcdTA1
ZTRcdTA1ZTBcdTA1ZDlcdTA1ZGQgXHUwNWQwXHUwNWRjXHUwNWQ5XHUwNWQ1LiIsCiAgICAgICAg
ICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAi
XHUwNWRiXHUwNWU5XHUwNWQ0XHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQ4XHUwNWQ0IFx1MDVkZVx1
MDVlYVx1MDVkN1x1MDVkOVx1MDVkY1x1MDVkNCwgXHUwNWU3XHUwNWU4XHUwNWQwIFx1MDVkMVx1
MDVlN1x1MDVkNVx1MDVkYyBcdTA1ZThcdTA1ZDJcdTA1ZDlcdTA1ZGMgXHUwNWQwXHUwNWVhIFx1
MDVkNFx1MDVkZVx1MDVlMVx1MDVlNFx1MDVlOFx1MDVkOVx1MDVkZCAxIFx1MDVlMlx1MDVkMyAy
MC4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAg
ICAgICJ0ZXh0IjogIlx1MDVkMFx1MDVkN1x1MDVlOFx1MDVkOSBcdTA1ZDRcdTA1ZDRcdTA1ZTdc
dTA1ZGNcdTA1ZDhcdTA1ZDQgXHUwNWQ0XHUwNWQwXHUwNWQ2XHUwNWRmIFx1MDVkY1x1MDVkNCBc
dTA1ZDVcdTA1ZWFcdTA1ZGYgXHUwNWU2XHUwNWQ5XHUwNWQ1XHUwNWRmIDEgXHUwNWUyXHUwNWQz
IDUgKDUgPSBcdTA1ZGJcdTA1ZGVcdTA1ZDUgXHUwNWRjXHUwNWU5XHUwNWRlXHUwNWQ1XHUwNWUy
IFx1MDVkMVx1MDVkN1x1MDVkM1x1MDVlOCkuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAg
ICAgICAgfQogICAgICBdLAogICAgICAiZmluaXNoIjogW10KICAgIH0sCiAgICB7CiAgICAgICJp
ZCI6ICJtMDctcmFkaW8tbm9pc2UtdHhwd3IiLAogICAgICAic3RhZ2UiOiAyLAogICAgICAidGl0
bGUiOiAiXHUwNWU4XHUwNWUyXHUwNWU5IFx1MDVlOFx1MDVkM1x1MDVkOVx1MDVkNSBcdTA1ZTlc
dTA1ZTBcdTA1ZGJcdTA1ZTBcdTA1ZTEgXHUwNWRjXHUwNWRlXHUwNWQ5XHUwNWU3XHUwNWU4XHUw
NWQ1XHUwNWU0XHUwNWQ1XHUwNWRmICh0eHB3cikiLAogICAgICAid2h5IjogIlx1MDVlNFx1MDVl
OFx1MDVlNlx1MDVkOSBcdTA1ZDRcdTA1ZTlcdTA1ZDlcdTA1ZDNcdTA1ZDVcdTA1ZTggXHUwNWQ5
XHUwNWRiXHUwNWQ1XHUwNWRjXHUwNWQ5XHUwNWRkIFx1MDVkY1x1MDVkNFx1MDVkOVx1MDVkYlx1
MDVlMFx1MDVlMSBcdTA1ZGNcdTA1ZDBcdTA1ZDVcdTA1ZDNcdTA1ZDlcdTA1ZDUgXHUwNWRiXHUw
NWQ2XHUwNWRlXHUwNWQ2XHUwNWQ1XHUwNWRkLiBcdTA1ZDFcdTA1ZDVcdTA1ZDNcdTA1ZTcgXHUw
NWQwXHUwNWRkIFx1MDVlOFx1MDVlNlx1MDVlNFx1MDVlYSBcdTA1ZDRcdTA1ZThcdTA1ZTJcdTA1
ZTkgXHUwNWUyXHUwNWQ1XHUwNWRjXHUwNWQ0IFx1MDVlMlx1MDVkZCBcdTA1ZDRcdTA1ZTFcdTA1
ZTRcdTA1ZTcgXHUwNWQ0XHUwNWU5XHUwNWQ5XHUwNWQzXHUwNWQ1XHUwNWU4LCBcdTA1ZDVcdTA1
ZTdcdTA1ZDVcdTA1ZDFcdTA1ZTIgXHUwNWQwXHUwNWRkIFx1MDVlNlx1MDVlOFx1MDVkOVx1MDVk
YSBcdTA1ZTFcdTA1ZDlcdTA1ZTBcdTA1ZDVcdTA1ZGYgXHUwNWQwXHUwNWQ1IFx1MDVkNFx1MDVl
MVx1MDVlNFx1MDVlNyBcdTA1ZTBcdTA1ZGVcdTA1ZDVcdTA1ZGEuIiwKICAgICAgIm1vZGUiOiAi
cG93ZXIiLAogICAgICAicmVjb3JkIjogdHJ1ZSwKICAgICAgInNldHRsZV9zIjogNSwKICAgICAg
ImdlYXIiOiBbCiAgICAgICAgIlx1MDVlMVx1MDVlNFx1MDVlNyIsCiAgICAgICAgIlx1MDVlMVx1
MDVlNFx1MDVkNVx1MDVkMiBcdTA1ZDBcdTA1ZDUgXHUwNWRlXHUwNWQyXHUwNWQxXHUwNWVhIgog
ICAgICBdLAogICAgICAic2V0dXAiOiBbCiAgICAgICAgInttaWN9IFx1MDVlMlx1MDVkYyBcdTA1
ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcsIHtkb25nbGV9IFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZDBc
dTA1ZDdcdTA1ZDMsIFx1MDVkN1x1MDVkM1x1MDVlOCBcdTA1ZTlcdTA1ZTdcdTA1ZDguIgogICAg
ICBdLAogICAgICAicGFyYW1zIjogewogICAgICAgICJsaW5rIjogImVzcG5vdyIsCiAgICAgICAg
InNyYyI6ICJtaWMiLAogICAgICAgICJyYXRlIjogMTYwMDAsCiAgICAgICAgImNvZGVjIjogInBj
bTE2IiwKICAgICAgICAiZnJhbWVfbXMiOiAyMCwKICAgICAgICAiZ2FpbiI6IDI0CiAgICAgIH0s
CiAgICAgICJzd2VlcCI6IHsKICAgICAgICAia2V5IjogInR4cHdyIiwKICAgICAgICAidmFsdWVz
IjogWwogICAgICAgICAgMiwKICAgICAgICAgIDgsCiAgICAgICAgICAxNCwKICAgICAgICAgIDIw
CiAgICAgICAgXQogICAgICB9LAogICAgICAic3RlcF9zIjogMTAsCiAgICAgICJzaWduYWwiOiAi
c2lsZW5jZSIsCiAgICAgICJtZXRyaWNzIjogWwogICAgICAgICJmbG9vcl9kYmZzIiwKICAgICAg
ICAibGV2ZWxfZGJmcyIsCiAgICAgICAgInBlYWtfZGJmcyIsCiAgICAgICAgInJzc2lfYXZnIiwK
ICAgICAgICAibG9zc19wY3QiCiAgICAgIF0sCiAgICAgICJtYW51YWwiOiBbCiAgICAgICAgInJh
dGluZyIsCiAgICAgICAgIm5vdGVzIgogICAgICBdLAogICAgICAicHJlcCI6IFsKICAgICAgICB7
CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGJcdTA1ZDFcdTA1ZDQgXHUwNWQwXHUwNWVhIFx1MDVk
OVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBV
VCBPRkYpLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewog
ICAgICAgICAgInRleHQiOiAiXHUwNWRiXHUwNWQ1XHUwNWQ1XHUwNWRmIFx1MDVkMVx1MDVlMVx1
MDVlNFx1MDVlNyAzLjkwIFYgXHUwNWQ1XHUwNWQ0XHUwNWQyXHUwNWQxXHUwNWRjXHUwNWVhIFx1
MDVkNlx1MDVlOFx1MDVkZCAwLjUwIEEuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAg
ICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUw
NWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1
ZTcgKCspIFx1MDVkMFx1MDVkYyBCQVQrIFx1MDVkMVx1MDVkMlx1MDVkMSB7bWljfS4gXHUwNWQw
XHUwNWRkIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBB
IFx1MDVlMlx1MDVkM1x1MDVkOVx1MDVkOVx1MDVkZiBcdTA1ZDFcdTA1ZDhcdTA1ZDVcdTA1ZTgg
XHUwNWRlXHUwNWQxXHUwNWQzXHUwNWQ5XHUwNWU3XHUwNWQ0IFx1MDVlN1x1MDVkNVx1MDVkM1x1
MDVkZVx1MDVlYSwgXHUwNWQ0XHUwNWU5XHUwNWQwXHUwNWU4IFx1MDVkMFx1MDVkNVx1MDVlYVx1
MDVkNS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAg
ICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1
ZTggXHUwNWU5XHUwNWRjIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoXHUyMjEyKSBcdTA1ZDBc
dTA1ZGMgXHUwNWU0XHUwNWQzIEJBVFx1MjIxMiBcdTA1ZDFcdTA1ZDJcdTA1ZDEge21pY30uIiwK
ICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAi
dGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWRiXHUwNWQxXHUwNWRj
IFx1MDVkNFx1MDVkN1x1MDVlYVx1MDVkNVx1MDVkYSBcdTA1ZGVcdTA1ZDdcdTA1ZDFcdTA1ZTgg
XHUwNWQwXHUwNWVhIHttaWN9IFx1MDVkYy1CQi4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIs
CiAgICAgICAgICAiY2FibGUiOiAiY3V0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAg
InRleHQiOiAiXHUwNWQwXHUwNWRkIFx1MDVkYlx1MDVkMVx1MDVkYyBVU0IgXHUwNWRlXHUwNWQ3
XHUwNWQ1XHUwNWQxXHUwNWU4IFx1MDVkYy17bWljfSwgXHUwNWUwXHUwNWVhXHUwNWU3IFx1MDVk
MFx1MDVkNVx1MDVlYVx1MDVkNS4iLAogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vZmYiLAog
ICAgICAgICAgImNhYmxlIjogInJlZ3VsYXIiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAg
ICAidGV4dCI6ICJcdTA1ZDRcdTA1ZDNcdTA1ZGNcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkOVx1
MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBP
TikuIiwKICAgICAgICAgICJ3YWl0IjogIm1pY191c2Jfb24iLAogICAgICAgICAgImNhYmxlIjog
ImN1dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVk
M1x1MDVkY1x1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVh
IFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoT1VUUFVUIE9OKS4iLAogICAgICAgICAgIndhaXQi
OiAibmV4dCIsCiAgICAgICAgICAiY2FibGUiOiAicmVndWxhciIKICAgICAgICB9LAogICAgICAg
IHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVlMFx1MDVkNyBcdTA1ZDBcdTA1ZWEge21p
Y30gMSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWRlLXtkb25nbGV9LCBcdTA1ZTlcdTA1ZTBcdTA1
ZDlcdTA1ZDRcdTA1ZGQgXHUwNWUyXHUwNWRjIFx1MDVkNFx1MDVlOVx1MDVkNVx1MDVkY1x1MDVk
N1x1MDVkZiwgXHUwNWQxXHUwNWRjXHUwNWQ5IFx1MDVkN1x1MDVlNFx1MDVlNlx1MDVkOVx1MDVk
ZCBcdTA1ZDFcdTA1ZDlcdTA1ZTBcdTA1ZDlcdTA1ZDRcdTA1ZGQuIiwKICAgICAgICAgICJ3YWl0
IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRc
dTA1ZTBcdTA1ZDcgXHUwNWQwXHUwNWVhIHttaWN9IFx1MDVlMlx1MDVkYyBcdTA1ZTFcdTA1ZTRc
dTA1ZDVcdTA1ZDIgXHUwNWQwXHUwNWQ1IFx1MDVkZVx1MDVkMlx1MDVkMVx1MDVlYSBcdTA1ZGVc
dTA1ZTdcdTA1ZDVcdTA1ZTRcdTA1ZGNcdTA1ZWEsIFx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZDRc
dTA1ZGVcdTA1ZDlcdTA1ZTdcdTA1ZThcdTA1ZDVcdTA1ZTRcdTA1ZDVcdTA1ZGYgXHUwNWRiXHUw
NWRjXHUwNWU0XHUwNWQ5IFx1MDVkZVx1MDVlMlx1MDVkY1x1MDVkNC4iLAogICAgICAgICAgIndh
aXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVk
Ylx1MDVkMVx1MDVkNCBcdTA1ZGVcdTA1ZDZcdTA1ZDJcdTA1ZGYgXHUwNWQ1XHUwNWRlXHUwNWQw
XHUwNWQ1XHUwNWQ1XHUwNWU4XHUwNWU4LCBcdTA1ZDRcdTA1ZTlcdTA1ZWFcdTA1ZTcgXHUwNWQ0
XHUwNWVhXHUwNWU4XHUwNWQwXHUwNWQ1XHUwNWVhIFx1MDVkMS1CQiwgXHUwNWQ1XHUwNWQwXHUw
NWRjIFx1MDVlYVx1MDVkM1x1MDVkMVx1MDVlOCBcdTA1ZDFcdTA1ZDZcdTA1ZGVcdTA1ZGYgXHUw
NWQ0XHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQ4XHUwNWQ0LiIsCiAgICAgICAgICAid2FpdCI6ICJu
ZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImVhY2giOiBbCiAgICAgICAgewogICAgICAg
ICAgInRleHQiOiAiXHUwNWU5XHUwNWRlXHUwNWQ1XHUwNWU4IFx1MDVlMlx1MDVkYyBcdTA1ZTlc
dTA1ZTdcdTA1ZDggXHUwNWQxXHUwNWQ2XHUwNWRlXHUwNWRmIFx1MDVkNFx1MDVkNFx1MDVlN1x1
MDVkY1x1MDVkOFx1MDVkNC4gXHUwNWQwXHUwNWQ3XHUwNWU4XHUwNWQ5XHUwNWQ0IFx1MDVkNFx1
MDVkMFx1MDVkNlx1MDVkZjogXHUwNWQ2XHUwNWRlXHUwNWQ2XHUwNWQ1XHUwNWRkIFx1MDVlOVx1
MDVkYyA1MCBIeiAoXHUwNWU3XHUwNWU2XHUwNWQxIFx1MDVkNFx1MDVkZVx1MDVlMVx1MDVkMlx1
MDVlOFx1MDVkNVx1MDVlYSkgPSBcdTA1ZThcdTA1ZTJcdTA1ZTkgXHUwNWRlXHUwNWQ0XHUwNWU4
XHUwNWQzXHUwNWQ5XHUwNWQ1LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0K
ICAgICAgXSwKICAgICAgImZpbmlzaCI6IFtdCiAgICB9LAogICAgewogICAgICAiaWQiOiAibTA4
LXJhZGlvLW9ub2ZmLXVzYiIsCiAgICAgICJzdGFnZSI6IDIsCiAgICAgICJ0aXRsZSI6ICJcdTA1
ZThcdTA1ZTJcdTA1ZTkgXHUwNWRlXHUwNWQ5XHUwNWU3XHUwNWU4XHUwNWQ1XHUwNWU0XHUwNWQ1
XHUwNWRmOiBcdTA1ZThcdTA1ZDNcdTA1ZDlcdTA1ZDUgXHUwNWRiXHUwNWQxXHUwNWQ1XHUwNWQ5
IFx1MDVkZVx1MDVkNVx1MDVkYyBcdTA1ZDNcdTA1ZDVcdTA1ZGNcdTA1ZTcgKFx1MDVkM1x1MDVl
OFx1MDVkYSBVU0IpIiwKICAgICAgIndoeSI6ICJcdTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDUgXHUw
NWRlXHUwNWUxXHUwNWRjXHUwNWQ1XHUwNWRjIFVTQiwgXHUwNWU4XHUwNWU3IFx1MDVkNFx1MDVl
OFx1MDVkM1x1MDVkOVx1MDVkNSBcdTA1ZGVcdTA1ZTlcdTA1ZWFcdTA1ZTBcdTA1ZDQgKFx1MDVk
M1x1MDVkNVx1MDVkY1x1MDVlNyBcdTA1ZDFcdTA1ZDRcdTA1ZGVcdTA1ZWFcdTA1ZTBcdTA1ZDQp
LiBcdTA1ZGVcdTA1ZTRcdTA1ZThcdTA1ZDlcdTA1ZDMgXHUwNWU4XHUwNWUyXHUwNWU5IFx1MDVl
OVx1MDVkMVx1MDVkMCBcdTA1ZGVcdTA1ZDRcdTA1ZThcdTA1ZDNcdTA1ZDlcdTA1ZDUgXHUwNWRl
XHUwNWU4XHUwNWUyXHUwNWU5IFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZGNcdTA1ZDVcdTA1ZDcg
XHUwNWUyXHUwNWU2XHUwNWRlXHUwNWQ1LiIsCiAgICAgICJtb2RlIjogInVzYiIsCiAgICAgICJy
ZWNvcmQiOiB0cnVlLAogICAgICAic2V0dGxlX3MiOiA1LAogICAgICAiZ2VhciI6IFsKICAgICAg
ICAiXHUwNWUxXHUwNWU0XHUwNWQ1XHUwNWQyIFx1MDVkMFx1MDVkNSBcdTA1ZGVcdTA1ZDJcdTA1
ZDFcdTA1ZWEiCiAgICAgIF0sCiAgICAgICJzZXR1cCI6IFsKICAgICAgICAie21pY30gXHUwNWQx
LVVTQiwgZ2FpbiAyNCwgXHUwNWQ3XHUwNWQzXHUwNWU4IFx1MDVlOVx1MDVlN1x1MDVkOC4iCiAg
ICAgIF0sCiAgICAgICJwYXJhbXMiOiB7CiAgICAgICAgImxpbmsiOiAidXNiIiwKICAgICAgICAi
c3JjIjogIm1pYyIsCiAgICAgICAgInJhdGUiOiAxNjAwMCwKICAgICAgICAiY29kZWMiOiAicGNt
MTYiLAogICAgICAgICJnYWluIjogMjQKICAgICAgfSwKICAgICAgInN3ZWVwIjogewogICAgICAg
ICJrZXkiOiAicmFkaW8iLAogICAgICAgICJ2YWx1ZXMiOiBbCiAgICAgICAgICAwLAogICAgICAg
ICAgMQogICAgICAgIF0KICAgICAgfSwKICAgICAgInN0ZXBfcyI6IDEwLAogICAgICAic2lnbmFs
IjogInNpbGVuY2UiLAogICAgICAibWV0cmljcyI6IFsKICAgICAgICAiZmxvb3JfZGJmcyIsCiAg
ICAgICAgImxldmVsX2RiZnMiLAogICAgICAgICJwZWFrX2RiZnMiLAogICAgICAgICJkYyIKICAg
ICAgXSwKICAgICAgIm1hbnVhbCI6IFsKICAgICAgICAibm90ZXMiCiAgICAgIF0sCiAgICAgICJw
cmVwIjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVkM1x1MDVkMCBc
dTA1ZTlcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUwNWRlXHUwNWQ2XHUwNWQ5XHUwNWRmIFx1
MDVkMFx1MDVlYSB7bWljfTogMy45MCBWLCBcdTA1ZDRcdTA1ZDJcdTA1ZDFcdTA1ZGNcdTA1ZDQg
MC41MCBBLCBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZDQgXHUwNWQzXHUwNWQ1XHUwNWRj
XHUwNWU3XHUwNWVhLCBcdTA1ZDdcdTA1ZDVcdTA1ZDhcdTA1ZDlcdTA1ZGQgXHUwNWUyXHUwNWRj
IEJBVCsvQkFUXHUyMjEyLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IiwKICAgICAgICAgICJj
YWJsZSI6ICJjdXQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1
ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWRiXHUwNWQxXHUwNWRjIFx1MDVkNFx1MDVk
N1x1MDVlYVx1MDVkNVx1MDVkYSBcdTA1ZGVcdTA1ZDdcdTA1ZDFcdTA1ZTggXHUwNWQwXHUwNWVh
IHttaWN9IFx1MDVkYy1CQi4iLAogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vbiIsCiAgICAg
ICAgICAiY2FibGUiOiAiY3V0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQi
OiAiXHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVkMFx1MDVlYSB7bWljfSBcdTA1ZDFcdTA1ZGJcdTA1
ZDFcdTA1ZGMgVVNCIFx1MDVkYy1CQi4iLAogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vbiIs
CiAgICAgICAgICAiY2FibGUiOiAicmVndWxhciIKICAgICAgICB9LAogICAgICAgIHsKICAgICAg
ICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVlMFx1MDVkNyBcdTA1ZDBcdTA1ZWEge21pY30gXHUwNWUy
XHUwNWRjIFx1MDVlMVx1MDVlNFx1MDVkNVx1MDVkMiBcdTA1ZDBcdTA1ZDUgXHUwNWRlXHUwNWQy
XHUwNWQxXHUwNWVhIFx1MDVkZVx1MDVlN1x1MDVkNVx1MDVlNFx1MDVkY1x1MDVlYSwgXHUwNWQ3
XHUwNWQ1XHUwNWU4IFx1MDVkNFx1MDVkZVx1MDVkOVx1MDVlN1x1MDVlOFx1MDVkNVx1MDVlNFx1
MDVkNVx1MDVkZiBcdTA1ZGJcdTA1ZGNcdTA1ZTRcdTA1ZDkgXHUwNWRlXHUwNWUyXHUwNWRjXHUw
NWQ0LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAg
ICAgICAgInRleHQiOiAiXHUwNWRiXHUwNWQxXHUwNWQ0IFx1MDVkZVx1MDVkNlx1MDVkMlx1MDVk
ZiBcdTA1ZDVcdTA1ZGVcdTA1ZDBcdTA1ZDVcdTA1ZDVcdTA1ZThcdTA1ZTgsIFx1MDVkNFx1MDVl
OVx1MDVlYVx1MDVlNyBcdTA1ZDRcdTA1ZWFcdTA1ZThcdTA1ZDBcdTA1ZDVcdTA1ZWEgXHUwNWQx
LUJCLCBcdTA1ZDVcdTA1ZDBcdTA1ZGMgXHUwNWVhXHUwNWQzXHUwNWQxXHUwNWU4IFx1MDVkMVx1
MDVkNlx1MDVkZVx1MDVkZiBcdTA1ZDRcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDhcdTA1ZDQuIiwK
ICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfQogICAgICBdLAogICAgICAiZWFjaCI6
IFsKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZTlcdTA1ZGVcdTA1ZDVcdTA1ZTgg
XHUwNWUyXHUwNWRjIFx1MDVlOVx1MDVlN1x1MDVkOCBcdTA1ZDFcdTA1ZDZcdTA1ZGVcdTA1ZGYg
XHUwNWQ0XHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQ4XHUwNWQ0LiBcdTA1ZGNcdTA1ZDdcdTA1ZTUg
XCJcdTA1ZDRcdTA1ZDFcdTA1ZDBcIi4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAg
ICB9CiAgICAgIF0sCiAgICAgICJmaW5pc2giOiBbXQogICAgfSwKICAgIHsKICAgICAgImlkIjog
Im0wOS1kaWdpdGFsLWZsb29yIiwKICAgICAgInN0YWdlIjogMiwKICAgICAgInRpdGxlIjogIlx1
MDVlOFx1MDVlNlx1MDVlNFx1MDVkNCBcdTA1ZDNcdTA1ZDlcdTA1ZDJcdTA1ZDlcdTA1ZDhcdTA1
ZGNcdTA1ZDlcdTA1ZWE6IFx1MDVlOVx1MDVlN1x1MDVkOCBcdTA1ZDVcdTA1ZDhcdTA1ZDVcdTA1
ZGYgXHUwNWU0XHUwNWUwXHUwNWQ5XHUwNWRlXHUwNWQ5IFx1MDVkM1x1MDVlOFx1MDVkYSBcdTA1
ZDRcdTA1ZThcdTA1ZDNcdTA1ZDlcdTA1ZDUiLAogICAgICAid2h5IjogIlx1MDVkZVx1MDVlN1x1
MDVkNVx1MDVlOCBcdTA1ZTRcdTA1ZTBcdTA1ZDlcdTA1ZGVcdTA1ZDkgXHUwNWQxXHUwNWRjXHUw
NWQ5IFx1MDVkMFx1MDVlN1x1MDVkNVx1MDVlMVx1MDVkOFx1MDVkOVx1MDVlN1x1MDVkNCBcdTA1
ZGVcdTA1ZThcdTA1ZDBcdTA1ZDQgXHUwNWRlXHUwNWQ0IFx1MDVkNFx1MDVlN1x1MDVkOVx1MDVl
OVx1MDVkNVx1MDVlOCBcdTA1ZDVcdTA1ZDRcdTA1ZTdcdTA1ZDVcdTA1ZDNcdTA1ZTcgXHUwNWUy
XHUwNWQ1XHUwNWU5XHUwNWQ5XHUwNWRkIFx1MDVkY1x1MDVkMVx1MDVkMy4gXHUwNWRiXHUwNWRj
IFx1MDVlOFx1MDVlMlx1MDVlOSBcdTA1ZGJcdTA1ZDBcdTA1ZGYgXHUwNWRjXHUwNWQwIFx1MDVk
MVx1MDVkMCBcdTA1ZGVcdTA1ZDRcdTA1ZGVcdTA1ZDlcdTA1ZTdcdTA1ZThcdTA1ZDVcdTA1ZTRc
dTA1ZDVcdTA1ZGYuIiwKICAgICAgIm1vZGUiOiAidXNiIiwKICAgICAgInJlY29yZCI6IHRydWUs
CiAgICAgICJzZXR0bGVfcyI6IDUsCiAgICAgICJnZWFyIjogW10sCiAgICAgICJzZXR1cCI6IFsK
ICAgICAgICAie21pY30gXHUwNWQxLVVTQiBcdTA1ZGNcdTA1ZTlcdTA1ZGNcdTA1ZDlcdTA1ZDhc
dTA1ZDQsIFx1MDVkMFx1MDVkNVx1MDVkM1x1MDVkOVx1MDVkNSBcdTA1ZDFcdTA1ZThcdTA1ZDNc
dTA1ZDlcdTA1ZDUgXHUwNWRjLXtkb25nbGV9IFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZDBcdTA1
ZDdcdTA1ZDMuIgogICAgICBdLAogICAgICAicGFyYW1zIjogewogICAgICAgICJsaW5rIjogImVz
cG5vdyIsCiAgICAgICAgInJhdGUiOiAxNjAwMCwKICAgICAgICAiY29kZWMiOiAicGNtMTYiLAog
ICAgICAgICJmcmFtZV9tcyI6IDIwLAogICAgICAgICJ0eHB3ciI6IDE0LAogICAgICAgICJnYWlu
IjogMAogICAgICB9LAogICAgICAic3dlZXAiOiB7CiAgICAgICAgImtleSI6ICJzcmMiLAogICAg
ICAgICJ2YWx1ZXMiOiBbCiAgICAgICAgICAic2lsZW5jZSIsCiAgICAgICAgICAidG9uZSIKICAg
ICAgICBdCiAgICAgIH0sCiAgICAgICJzdGVwX3MiOiAxMCwKICAgICAgInNpZ25hbCI6ICJub25l
IiwKICAgICAgIm1ldHJpY3MiOiBbCiAgICAgICAgImxldmVsX2RiZnMiLAogICAgICAgICJmbG9v
cl9kYmZzIiwKICAgICAgICAic25yX2RiIiwKICAgICAgICAidGhkX3BjdCIsCiAgICAgICAgImxv
c3NfcGN0IiwKICAgICAgICAiZHJvcG91dHMiCiAgICAgIF0sCiAgICAgICJtYW51YWwiOiBbCiAg
ICAgICAgIm5vdGVzIgogICAgICBdLAogICAgICAicHJlcCI6IFsKICAgICAgICB7CiAgICAgICAg
ICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWUxXHUwNWU0XHUw
NWU3IFx1MDVkZVx1MDVkNlx1MDVkOVx1MDVkZiBcdTA1ZDBcdTA1ZWEge21pY306IDMuOTAgViwg
XHUwNWQ0XHUwNWQyXHUwNWQxXHUwNWRjXHUwNWQ0IDAuNTAgQSwgXHUwNWQ5XHUwNWU2XHUwNWQ5
XHUwNWQwXHUwNWQ0IFx1MDVkM1x1MDVkNVx1MDVkY1x1MDVlN1x1MDVlYSwgXHUwNWQ3XHUwNWQ1
XHUwNWQ4XHUwNWQ5XHUwNWRkIFx1MDVlMlx1MDVkYyBCQVQrL0JBVFx1MjIxMi4iLAogICAgICAg
ICAgIndhaXQiOiAibmV4dCIsCiAgICAgICAgICAiY2FibGUiOiAiY3V0IgogICAgICAgIH0sCiAg
ICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ1XHUwNWQzXHUwNWQwIFx1MDVlOVx1MDVk
NFx1MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZDRcdTA1ZDdcdTA1ZWFcdTA1ZDVcdTA1ZGEgXHUwNWRl
XHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVkMFx1MDVlYSB7bWljfSBcdTA1ZGMtQkIuIiwKICAgICAg
ICAgICJ3YWl0IjogIm1pY191c2Jfb24iLAogICAgICAgICAgImNhYmxlIjogImN1dCIKICAgICAg
ICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1
ZDBcdTA1ZWEge21pY30gXHUwNWQxXHUwNWRiXHUwNWQxXHUwNWRjIFVTQiBcdTA1ZGMtQkIuIiwK
ICAgICAgICAgICJ3YWl0IjogIm1pY191c2Jfb24iLAogICAgICAgICAgImNhYmxlIjogInJlZ3Vs
YXIiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZTBc
dTA1ZDcgXHUwNWQwXHUwNWVhIHttaWN9IDEgXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkZS17ZG9u
Z2xlfSwgXHUwNWU5XHUwNWUwXHUwNWQ5XHUwNWQ0XHUwNWRkIFx1MDVlMlx1MDVkYyBcdTA1ZDRc
dTA1ZTlcdTA1ZDVcdTA1ZGNcdTA1ZDdcdTA1ZGYsIFx1MDVkMVx1MDVkY1x1MDVkOSBcdTA1ZDdc
dTA1ZTRcdTA1ZTZcdTA1ZDlcdTA1ZGQgXHUwNWQxXHUwNWQ5XHUwNWUwXHUwNWQ5XHUwNWQ0XHUw
NWRkLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAg
ImVhY2giOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQwXHUwNWQ5XHUwNWRm
IFx1MDVlNlx1MDVkNVx1MDVlOFx1MDVkYSBcdTA1ZDFcdTA1ZThcdTA1ZGVcdTA1ZTdcdTA1ZDVc
dTA1ZGMgXHUwNWQwXHUwNWQ1IFx1MDVkMVx1MDVlOVx1MDVlN1x1MDVkOC4gXHUwNWRjXHUwNWQ3
XHUwNWU1IFwiXHUwNWQ0XHUwNWQxXHUwNWQwXCIuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQi
CiAgICAgICAgfQogICAgICBdLAogICAgICAiZmluaXNoIjogW10KICAgIH0sCiAgICB7CiAgICAg
ICJpZCI6ICJjMDEtY29kZWMtOGsiLAogICAgICAic3RhZ2UiOiAzLAogICAgICAidGl0bGUiOiAi
XHUwNWRlXHUwNWQ4XHUwNWU4XHUwNWQ5XHUwNWU2XHUwNWVhIFx1MDVlN1x1MDVkNVx1MDVkM1x1
MDVlNzogODAwMCBIeiIsCiAgICAgICJ3aHkiOiAiXHUwNWRiXHUwNWRlXHUwNWQ0IFx1MDVkMFx1
MDVkOVx1MDVkYlx1MDVkNVx1MDVlYSBcdTA1ZDVcdTA1ZGJcdTA1ZGVcdTA1ZDQgXHUwNWU3XHUw
NWU2XHUwNWQxIFx1MDVlMFx1MDVlYVx1MDVkNVx1MDVlMFx1MDVkOVx1MDVkZCBcdTA1ZGJcdTA1
ZGMgXHUwNWU3XHUwNWQ1XHUwNWQzXHUwNWU3IFx1MDVlMFx1MDVkNVx1MDVlYVx1MDVkZiBcdTA1
ZDFcdTA1ZTdcdTA1ZTZcdTA1ZDEgXHUwNWQ4XHUwNWRjXHUwNWU0XHUwNWQ1XHUwNWUwXHUwNWQ5
LiBcdTA1ZDdcdTA1ZGNcdTA1ZTcgMSBcdTA1ZTlcdTA1ZGMgXHUwNWQ4XHUwNWQxXHUwNWRjXHUw
NWVhIFx1MDVlN1x1MDVkNVx1MDVkM1x1MDVlNyBcdTA1ZGVcdTA1ZDVcdTA1ZGMgXHUwNWU3XHUw
NWU2XHUwNWQxLiIsCiAgICAgICJtb2RlIjogInVzYiIsCiAgICAgICJyZWNvcmQiOiB0cnVlLAog
ICAgICAic2V0dGxlX3MiOiA1LAogICAgICAiZ2VhciI6IFtdLAogICAgICAic2V0dXAiOiBbCiAg
ICAgICAgInttaWN9IFx1MDVkMS1VU0IgXHUwNWRjXHUwNWU5XHUwNWRjXHUwNWQ5XHUwNWQ4XHUw
NWQ0LCBcdTA1ZDhcdTA1ZDVcdTA1ZGYgXHUwNWU0XHUwNWUwXHUwNWQ5XHUwNWRlXHUwNWQ5LCBc
dTA1ZDBcdTA1ZDVcdTA1ZDNcdTA1ZDlcdTA1ZDUgXHUwNWQxXHUwNWU4XHUwNWQzXHUwNWQ5XHUw
NWQ1IFx1MDVkYy17ZG9uZ2xlfSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWQwXHUwNWQ3XHUwNWQz
LiIKICAgICAgXSwKICAgICAgInBhcmFtcyI6IHsKICAgICAgICAibGluayI6ICJlc3Bub3ciLAog
ICAgICAgICJzcmMiOiAidG9uZSIsCiAgICAgICAgInJhdGUiOiA4MDAwLAogICAgICAgICJmcmFt
ZV9tcyI6IDIwLAogICAgICAgICJ0eHB3ciI6IDE0CiAgICAgIH0sCiAgICAgICJzd2VlcCI6IHsK
ICAgICAgICAia2V5IjogImNvZGVjIiwKICAgICAgICAidmFsdWVzIjogWwogICAgICAgICAgInBj
bTE2IiwKICAgICAgICAgICJwY204IiwKICAgICAgICAgICJ1bGF3IiwKICAgICAgICAgICJhZHBj
bSIKICAgICAgICBdCiAgICAgIH0sCiAgICAgICJzdGVwX3MiOiAxMCwKICAgICAgInNpZ25hbCI6
ICJub25lIiwKICAgICAgIm1ldHJpY3MiOiBbCiAgICAgICAgInNucl9kYiIsCiAgICAgICAgInRo
ZF9wY3QiLAogICAgICAgICJrYnBzIiwKICAgICAgICAibG9zc19wY3QiLAogICAgICAgICJqaXR0
ZXJfbXMiCiAgICAgIF0sCiAgICAgICJtYW51YWwiOiBbCiAgICAgICAgInJhdGluZyIsCiAgICAg
ICAgIm5vdGVzIgogICAgICBdLAogICAgICAicHJlcCI6IFsKICAgICAgICB7CiAgICAgICAgICAi
dGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3
IFx1MDVkZVx1MDVkNlx1MDVkOVx1MDVkZiBcdTA1ZDBcdTA1ZWEge21pY306IDMuOTAgViwgXHUw
NWQ0XHUwNWQyXHUwNWQxXHUwNWRjXHUwNWQ0IDAuNTAgQSwgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUw
NWQwXHUwNWQ0IFx1MDVkM1x1MDVkNVx1MDVkY1x1MDVlN1x1MDVlYSwgXHUwNWQ3XHUwNWQ1XHUw
NWQ4XHUwNWQ5XHUwNWRkIFx1MDVlMlx1MDVkYyBCQVQrL0JBVFx1MjIxMi4iLAogICAgICAgICAg
IndhaXQiOiAibmV4dCIsCiAgICAgICAgICAiY2FibGUiOiAiY3V0IgogICAgICAgIH0sCiAgICAg
ICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ1XHUwNWQzXHUwNWQwIFx1MDVlOVx1MDVkNFx1
MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZDRcdTA1ZDdcdTA1ZWFcdTA1ZDVcdTA1ZGEgXHUwNWRlXHUw
NWQ3XHUwNWQxXHUwNWU4IFx1MDVkMFx1MDVlYSB7bWljfSBcdTA1ZGMtQkIuIiwKICAgICAgICAg
ICJ3YWl0IjogIm1pY191c2Jfb24iLAogICAgICAgICAgImNhYmxlIjogImN1dCIKICAgICAgICB9
LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZDBc
dTA1ZWEge21pY30gXHUwNWQxXHUwNWRiXHUwNWQxXHUwNWRjIFVTQiBcdTA1ZGMtQkIuIiwKICAg
ICAgICAgICJ3YWl0IjogIm1pY191c2Jfb24iLAogICAgICAgICAgImNhYmxlIjogInJlZ3VsYXIi
CiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZTBcdTA1
ZDcgXHUwNWQwXHUwNWVhIHttaWN9IDEgXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkZS17ZG9uZ2xl
fSwgXHUwNWU5XHUwNWUwXHUwNWQ5XHUwNWQ0XHUwNWRkIFx1MDVlMlx1MDVkYyBcdTA1ZDRcdTA1
ZTlcdTA1ZDVcdTA1ZGNcdTA1ZDdcdTA1ZGYsIFx1MDVkMVx1MDVkY1x1MDVkOSBcdTA1ZDdcdTA1
ZTRcdTA1ZTZcdTA1ZDlcdTA1ZGQgXHUwNWQxXHUwNWQ5XHUwNWUwXHUwNWQ5XHUwNWQ0XHUwNWRk
LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImVh
Y2giOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRjXHUwNWQ3XHUwNWU1IFwi
XHUwNWQ0XHUwNWQxXHUwNWQwXCIuIFx1MDVkMFx1MDVkN1x1MDVlOFx1MDVkOSBcdTA1ZDRcdTA1
ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDhcdTA1ZDQgXHUwNWQ0XHUwNWQwXHUwNWQ2XHUwNWRmIFx1MDVk
Y1x1MDVkNCBcdTA1ZDVcdTA1ZWFcdTA1ZGYgXHUwNWU2XHUwNWQ5XHUwNWQ1XHUwNWRmIDEgXHUw
NWUyXHUwNWQzIDUuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfQogICAgICBd
LAogICAgICAiZmluaXNoIjogW10KICAgIH0sCiAgICB7CiAgICAgICJpZCI6ICJjMDItY29kZWMt
MTZrIiwKICAgICAgInN0YWdlIjogMywKICAgICAgInRpdGxlIjogIlx1MDVkZVx1MDVkOFx1MDVl
OFx1MDVkOVx1MDVlNlx1MDVlYSBcdTA1ZTdcdTA1ZDVcdTA1ZDNcdTA1ZTc6IDE2MDAwIEh6IiwK
ICAgICAgIndoeSI6ICJcdTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDQgXHUwNWQ0XHUwNWU5XHUwNWQ1
XHUwNWQ1XHUwNWQwXHUwNWQ0IFx1MDVkMVx1MDVlN1x1MDVlNlx1MDVkMSBcdTA1ZTlcdTA1ZGVc
dTA1ZWFcdTA1ZDVcdTA1ZGJcdTA1ZTBcdTA1ZGYgXHUwNWRjXHUwNWRlXHUwNWQ1XHUwNWU2XHUw
NWU4LCBcdTA1ZGJcdTA1ZDVcdTA1ZGNcdTA1ZGMgXHUwNWQ2XHUwNWU4XHUwNWRkIFx1MDVkY1x1
MDVkYlx1MDVkYyBcdTA1ZTdcdTA1ZDVcdTA1ZDNcdTA1ZTcuIFx1MDVkN1x1MDVkY1x1MDVlNyAy
IFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZDhcdTA1ZDFcdTA1ZGNcdTA1ZDQuIiwKICAgICAgIm1v
ZGUiOiAicG93ZXIiLAogICAgICAicmVjb3JkIjogdHJ1ZSwKICAgICAgInNldHRsZV9zIjogMTUs
CiAgICAgICJnZWFyIjogWwogICAgICAgICJcdTA1ZTFcdTA1ZTRcdTA1ZTciLAogICAgICAgICJc
dTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSAoXHUwNWQ2
XHUwNWU4XHUwNWRkKSIsCiAgICAgICAgIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1
MDVkZVx1MDVkOFx1MDVlOCBCIChcdTA1ZGVcdTA1ZWFcdTA1ZDcpIgogICAgICBdLAogICAgICAi
c2V0dXAiOiBbCiAgICAgICAgIlx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZDNcdTA1ZThcdTA1ZGEg
XHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEsIFx1MDVk
ZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIFx1MDVlMlx1MDVk
YyBcdTA1ZDRcdTA1ZTRcdTA1ZDNcdTA1ZDlcdTA1ZGQsIHtkb25nbGV9IFx1MDVkZVx1MDVkOFx1
MDVlOCBcdTA1ZDBcdTA1ZDdcdTA1ZDMuIgogICAgICBdLAogICAgICAicGFyYW1zIjogewogICAg
ICAgICJsaW5rIjogImVzcG5vdyIsCiAgICAgICAgInNyYyI6ICJ0b25lIiwKICAgICAgICAicmF0
ZSI6IDE2MDAwLAogICAgICAgICJmcmFtZV9tcyI6IDIwLAogICAgICAgICJ0eHB3ciI6IDE0CiAg
ICAgIH0sCiAgICAgICJzd2VlcCI6IHsKICAgICAgICAia2V5IjogImNvZGVjIiwKICAgICAgICAi
dmFsdWVzIjogWwogICAgICAgICAgInBjbTE2IiwKICAgICAgICAgICJwY204IiwKICAgICAgICAg
ICJ1bGF3IiwKICAgICAgICAgICJhZHBjbSIKICAgICAgICBdCiAgICAgIH0sCiAgICAgICJzdGVw
X3MiOiAxMCwKICAgICAgInNpZ25hbCI6ICJub25lIiwKICAgICAgIm1ldHJpY3MiOiBbCiAgICAg
ICAgInNucl9kYiIsCiAgICAgICAgInRoZF9wY3QiLAogICAgICAgICJrYnBzIiwKICAgICAgICAi
bG9zc19wY3QiLAogICAgICAgICJqaXR0ZXJfbXMiCiAgICAgIF0sCiAgICAgICJtYW51YWwiOiBb
CiAgICAgICAgInJhdGluZyIsCiAgICAgICAgIm1BX2F2ZyIsCiAgICAgICAgIlYiLAogICAgICAg
ICJub3RlcyIKICAgICAgXSwKICAgICAgInByZXAiOiBbCiAgICAgICAgewogICAgICAgICAgInRl
eHQiOiAiXHUwNWRiXHUwNWQxXHUwNWQ0IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlc
dTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChPVVRQVVQgT0ZGKS4iLAogICAg
ICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0
IjogIlx1MDVkYlx1MDVkNVx1MDVkNVx1MDVkZiBcdTA1ZDFcdTA1ZTFcdTA1ZTRcdTA1ZTcgMy45
MCBWIFx1MDVkNVx1MDVkNFx1MDVkMlx1MDVkMVx1MDVkY1x1MDVlYSBcdTA1ZDZcdTA1ZThcdTA1
ZGQgMC41MCBBLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAg
ewogICAgICAgICAgInRleHQiOiAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRl
XHUwNWQ4XHUwNWU4IEE6IFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1
ZGQgXHUwNWRjXHUwNWU5XHUwNWU3XHUwNWUyIG1BLCBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWU5
XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVkY1x1MDVlOVx1MDVlN1x1MDVlMiBDT00uIFx1MDVkN1x1
MDVkNVx1MDVkMlx1MDVkNCBcdTA1ZTJcdTA1ZGMgbUEgREMuIiwKICAgICAgICAgICJ3YWl0Ijog
Im5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1
ZDVcdTA1ZDggXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1
ZTFcdTA1ZTRcdTA1ZTcgKCspIFx1MDVkMFx1MDVkYyBcdTA1ZTlcdTA1ZTdcdTA1ZTIgbUEgXHUw
NWU5XHUwNWRjIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVl
OCBBLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAg
ICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkZS1DT00gXHUwNWU5XHUwNWRj
IFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIFx1MDVk
MFx1MDVkYyBcdTA1ZTRcdTA1ZDMgQkFUKyBcdTA1ZDFcdTA1ZDJcdTA1ZDEge21pY30uIiwKICAg
ICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4
dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVlOVx1
MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKFx1MjIxMikgXHUwNWQwXHUwNWRjIFx1MDVl
NFx1MDVkMyBCQVRcdTIyMTIgXHUwNWQxXHUwNWQyXHUwNWQxIHttaWN9LiIsCiAgICAgICAgICAi
d2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUw
NWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEI6IFx1MDVkN1x1
MDVkNVx1MDVkMlx1MDVkNCBcdTA1ZTJcdTA1ZGMgViBEQy4gXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1
MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZTJcdTA1ZGMgQkFUKywgXHUwNWQ3XHUwNWQ1XHUw
NWQ4IFx1MDVlOVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZTJcdTA1ZGMgQkFUXHUyMjEyIFx1MDVl
OVx1MDVkYyB7bWljfS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAg
ICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVkM1x1MDVkMCBcdTA1ZTlcdTA1ZDRc
dTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWQ0XHUwNWQ3XHUwNWVhXHUwNWQ1XHUwNWRhIFx1MDVkZVx1
MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZDBcdTA1ZWEge21pY30gXHUwNWRjLUJCLiIsCiAgICAgICAg
ICAid2FpdCI6ICJuZXh0IiwKICAgICAgICAgICJjYWJsZSI6ICJjdXQiCiAgICAgICAgfSwKICAg
ICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDBcdTA1ZGQgXHUwNWRiXHUwNWQxXHUwNWRj
IFVTQiBcdTA1ZGVcdTA1ZDdcdTA1ZDVcdTA1ZDFcdTA1ZTggXHUwNWRjLXttaWN9LCBcdTA1ZTBc
dTA1ZWFcdTA1ZTcgXHUwNWQwXHUwNWQ1XHUwNWVhXHUwNWQ1LiIsCiAgICAgICAgICAid2FpdCI6
ICJtaWNfdXNiX29mZiIsCiAgICAgICAgICAiY2FibGUiOiAicmVndWxhciIKICAgICAgICB9LAog
ICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVkM1x1MDVkY1x1MDVlNyBcdTA1
ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVl
NFx1MDVlNyAoT1VUUFVUIE9OKS4gXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRl
XHUwNWQ4XHUwNWU4IEIgXHUwNWU2XHUwNWU4XHUwNWQ5XHUwNWRhIFx1MDVkY1x1MDVkNFx1MDVl
OFx1MDVkMFx1MDVkNVx1MDVlYSAzLjg1IFx1MDVlMlx1MDVkMyAzLjk1IFYuIiwKICAgICAgICAg
ICJ3YWl0IjogIm1pY191c2Jfb24iLAogICAgICAgICAgImNhYmxlIjogImN1dCIKICAgICAgICB9
LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVkM1x1MDVkY1x1MDVlNyBc
dTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1
MDVlNFx1MDVlNyAoT1VUUFVUIE9OKS4gXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUw
NWRlXHUwNWQ4XHUwNWU4IEIgXHUwNWU2XHUwNWU4XHUwNWQ5XHUwNWRhIFx1MDVkY1x1MDVkNFx1
MDVlOFx1MDVkMFx1MDVkNVx1MDVlYSAzLjg1IFx1MDVlMlx1MDVkMyAzLjk1IFYuIiwKICAgICAg
ICAgICJ3YWl0IjogIm5leHQiLAogICAgICAgICAgImNhYmxlIjogInJlZ3VsYXIiCiAgICAgICAg
fSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZTBcdTA1ZDcgXHUwNWQw
XHUwNWVhIHttaWN9IDEgXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkZS17ZG9uZ2xlfSwgXHUwNWU5
XHUwNWUwXHUwNWQ5XHUwNWQ0XHUwNWRkIFx1MDVlMlx1MDVkYyBcdTA1ZDRcdTA1ZTlcdTA1ZDVc
dTA1ZGNcdTA1ZDdcdTA1ZGYsIFx1MDVkMVx1MDVkY1x1MDVkOSBcdTA1ZDdcdTA1ZTRcdTA1ZTZc
dTA1ZDlcdTA1ZGQgXHUwNWQxXHUwNWQ5XHUwNWUwXHUwNWQ5XHUwNWQ0XHUwNWRkLiIsCiAgICAg
ICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImVhY2giOiBbCiAg
ICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQxXHUwNWQ2XHUwNWRlXHUwNWRmIFx1MDVk
NFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkOFx1MDVkNCBcdTA1ZDRcdTA1ZTFcdTA1ZWFcdTA1ZGJc
dTA1ZGMgXHUwNWUyXHUwNWRjIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1
MDVkOFx1MDVlOCBBIFx1MDVkNVx1MDVkNlx1MDVkYlx1MDVkNVx1MDVlOCBcdTA1ZTJcdTA1ZThc
dTA1ZGEgXHUwNWRlXHUwNWRlXHUwNWQ1XHUwNWU2XHUwNWUyLiBcdTA1ZDFcdTA1ZTFcdTA1ZDVc
dTA1ZTMgXHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQzIFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNSAo
bUEpIFx1MDVkNVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZGVcdTA1ZWFcdTA1ZDcgXHUwNWRlXHUw
NWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIgKFYpLiIsCiAg
ICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRl
eHQiOiAiXHUwNWQwXHUwNWQ3XHUwNWU4XHUwNWQ5IFx1MDVkNFx1MDVkNFx1MDVlN1x1MDVkY1x1
MDVkOFx1MDVkNCBcdTA1ZDRcdTA1ZDBcdTA1ZDZcdTA1ZGYgXHUwNWRjXHUwNWQ0IFx1MDVkNVx1
MDVlYVx1MDVkZiBcdTA1ZTZcdTA1ZDlcdTA1ZDVcdTA1ZGYgMSBcdTA1ZTJcdTA1ZDMgNS4iLAog
ICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJmaW5pc2gi
OiBbXQogICAgfSwKICAgIHsKICAgICAgImlkIjogImMwMy1jb2RlYy0zMmsiLAogICAgICAic3Rh
Z2UiOiAzLAogICAgICAidGl0bGUiOiAiXHUwNWRlXHUwNWQ4XHUwNWU4XHUwNWQ5XHUwNWU2XHUw
NWVhIFx1MDVlN1x1MDVkNVx1MDVkM1x1MDVlNzogMzIwMDAgSHoiLAogICAgICAid2h5IjogIlx1
MDVkMVx1MDVlN1x1MDVlNlx1MDVkMSBcdTA1ZDJcdTA1ZDFcdTA1ZDVcdTA1ZDQgcGNtMTYgXHUw
NWQ0XHUwNWQ1XHUwNWQwIDUxMiBrYnBzLCBcdTA1ZTdcdTA1ZThcdTA1ZDVcdTA1ZDEgXHUwNWRj
XHUwNWQyXHUwNWQxXHUwNWQ1XHUwNWRjIFx1MDVlOVx1MDVkYyBFU1AtTk9XLiBcdTA1ZGVcdTA1
ZThcdTA1ZDBcdTA1ZDQgXHUwNWQwXHUwNWQ5XHUwNWU0XHUwNWQ0IFx1MDVkNFx1MDVlN1x1MDVk
OVx1MDVlOVx1MDVkNVx1MDVlOCBcdTA1ZGVcdTA1ZWFcdTA1ZDdcdTA1ZDlcdTA1ZGMgXHUwNWRj
XHUwNWQ0XHUwNWQ5XHUwNWQ3XHUwNWUwXHUwNWU3LiBcdTA1ZDdcdTA1ZGNcdTA1ZTcgMyBcdTA1
ZTlcdTA1ZGMgXHUwNWQ0XHUwNWQ4XHUwNWQxXHUwNWRjXHUwNWQ0LiIsCiAgICAgICJtb2RlIjog
InVzYiIsCiAgICAgICJyZWNvcmQiOiB0cnVlLAogICAgICAic2V0dGxlX3MiOiA1LAogICAgICAi
Z2VhciI6IFtdLAogICAgICAic2V0dXAiOiBbCiAgICAgICAgInttaWN9IFx1MDVkMS1VU0IgXHUw
NWRjXHUwNWU5XHUwNWRjXHUwNWQ5XHUwNWQ4XHUwNWQ0LCBcdTA1ZDhcdTA1ZDVcdTA1ZGYgXHUw
NWU0XHUwNWUwXHUwNWQ5XHUwNWRlXHUwNWQ5LCBcdTA1ZDBcdTA1ZDVcdTA1ZDNcdTA1ZDlcdTA1
ZDUgXHUwNWQxXHUwNWU4XHUwNWQzXHUwNWQ5XHUwNWQ1IFx1MDVkYy17ZG9uZ2xlfSBcdTA1ZGVc
dTA1ZDhcdTA1ZTggXHUwNWQwXHUwNWQ3XHUwNWQzLiIKICAgICAgXSwKICAgICAgInBhcmFtcyI6
IHsKICAgICAgICAibGluayI6ICJlc3Bub3ciLAogICAgICAgICJzcmMiOiAidG9uZSIsCiAgICAg
ICAgInJhdGUiOiAzMjAwMCwKICAgICAgICAiZnJhbWVfbXMiOiAyMCwKICAgICAgICAidHhwd3Ii
OiAxNAogICAgICB9LAogICAgICAic3dlZXAiOiB7CiAgICAgICAgImtleSI6ICJjb2RlYyIsCiAg
ICAgICAgInZhbHVlcyI6IFsKICAgICAgICAgICJwY20xNiIsCiAgICAgICAgICAicGNtOCIsCiAg
ICAgICAgICAidWxhdyIsCiAgICAgICAgICAiYWRwY20iCiAgICAgICAgXQogICAgICB9LAogICAg
ICAic3RlcF9zIjogMTAsCiAgICAgICJzaWduYWwiOiAibm9uZSIsCiAgICAgICJtZXRyaWNzIjog
WwogICAgICAgICJzbnJfZGIiLAogICAgICAgICJ0aGRfcGN0IiwKICAgICAgICAia2JwcyIsCiAg
ICAgICAgImxvc3NfcGN0IiwKICAgICAgICAiaml0dGVyX21zIiwKICAgICAgICAiZHJvcG91dHMi
CiAgICAgIF0sCiAgICAgICJtYW51YWwiOiBbCiAgICAgICAgInJhdGluZyIsCiAgICAgICAgIm5v
dGVzIgogICAgICBdLAogICAgICAicHJlcCI6IFsKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6
ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVk
ZVx1MDVkNlx1MDVkOVx1MDVkZiBcdTA1ZDBcdTA1ZWEge21pY306IDMuOTAgViwgXHUwNWQ0XHUw
NWQyXHUwNWQxXHUwNWRjXHUwNWQ0IDAuNTAgQSwgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUw
NWQ0IFx1MDVkM1x1MDVkNVx1MDVkY1x1MDVlN1x1MDVlYSwgXHUwNWQ3XHUwNWQ1XHUwNWQ4XHUw
NWQ5XHUwNWRkIFx1MDVlMlx1MDVkYyBCQVQrL0JBVFx1MjIxMi4iLAogICAgICAgICAgIndhaXQi
OiAibmV4dCIsCiAgICAgICAgICAiY2FibGUiOiAiY3V0IgogICAgICAgIH0sCiAgICAgICAgewog
ICAgICAgICAgInRleHQiOiAiXHUwNWQ1XHUwNWQzXHUwNWQwIFx1MDVlOVx1MDVkNFx1MDVkYlx1
MDVkMVx1MDVkYyBcdTA1ZDRcdTA1ZDdcdTA1ZWFcdTA1ZDVcdTA1ZGEgXHUwNWRlXHUwNWQ3XHUw
NWQxXHUwNWU4IFx1MDVkMFx1MDVlYSB7bWljfSBcdTA1ZGMtQkIuIiwKICAgICAgICAgICJ3YWl0
IjogIm1pY191c2Jfb24iLAogICAgICAgICAgImNhYmxlIjogImN1dCIKICAgICAgICB9LAogICAg
ICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZDBcdTA1ZWEg
e21pY30gXHUwNWQxXHUwNWRiXHUwNWQxXHUwNWRjIFVTQiBcdTA1ZGMtQkIuIiwKICAgICAgICAg
ICJ3YWl0IjogIm1pY191c2Jfb24iLAogICAgICAgICAgImNhYmxlIjogInJlZ3VsYXIiCiAgICAg
ICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZTBcdTA1ZDcgXHUw
NWQwXHUwNWVhIHttaWN9IDEgXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkZS17ZG9uZ2xlfSwgXHUw
NWU5XHUwNWUwXHUwNWQ5XHUwNWQ0XHUwNWRkIFx1MDVlMlx1MDVkYyBcdTA1ZDRcdTA1ZTlcdTA1
ZDVcdTA1ZGNcdTA1ZDdcdTA1ZGYsIFx1MDVkMVx1MDVkY1x1MDVkOSBcdTA1ZDdcdTA1ZTRcdTA1
ZTZcdTA1ZDlcdTA1ZGQgXHUwNWQxXHUwNWQ5XHUwNWUwXHUwNWQ5XHUwNWQ0XHUwNWRkLiIsCiAg
ICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImVhY2giOiBb
CiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRjXHUwNWQ3XHUwNWU1IFwiXHUwNWQ0
XHUwNWQxXHUwNWQwXCIuIFx1MDVkMFx1MDVkN1x1MDVlOFx1MDVkOSBcdTA1ZDRcdTA1ZDRcdTA1
ZTdcdTA1ZGNcdTA1ZDhcdTA1ZDQgXHUwNWQ0XHUwNWQwXHUwNWQ2XHUwNWRmIFx1MDVkY1x1MDVk
NCBcdTA1ZDVcdTA1ZWFcdTA1ZGYgXHUwNWU2XHUwNWQ5XHUwNWQ1XHUwNWRmIDEgXHUwNWUyXHUw
NWQzIDUuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfQogICAgICBdLAogICAg
ICAiZmluaXNoIjogW10KICAgIH0sCiAgICB7CiAgICAgICJpZCI6ICJjMDQtY29kZWMtc3BlZWNo
IiwKICAgICAgInN0YWdlIjogMywKICAgICAgInRpdGxlIjogIlx1MDVlN1x1MDVkNVx1MDVkM1x1
MDVlN1x1MDVkOVx1MDVkZCBcdTA1ZTJcdTA1ZGMgXHUwNWQzXHUwNWQ5XHUwNWQxXHUwNWQ1XHUw
NWU4IFx1MDVkMFx1MDVkZVx1MDVkOVx1MDVlYVx1MDVkOSIsCiAgICAgICJ3aHkiOiAiXHUwNWQ4
XHUwNWQ1XHUwNWRmIFx1MDVkY1x1MDVkMCBcdTA1ZDdcdTA1ZDVcdTA1ZTlcdTA1ZTMgXHUwNWQw
XHUwNWVhIFx1MDVkYlx1MDVkYyBcdTA1ZDRcdTA1ZDBcdTA1ZThcdTA1ZDhcdTA1ZDlcdTA1ZTRc
dTA1ZTdcdTA1ZDhcdTA1ZDlcdTA1ZGQgKFx1MDVkY1x1MDVkZVx1MDVlOVx1MDVkYyBBRFBDTSBc
dTA1ZTJcdTA1ZGMgXHUwNWUyXHUwNWQ5XHUwNWU2XHUwNWQ1XHUwNWU4XHUwNWQ5XHUwNWRkKS4g
XHUwNWRiXHUwNWQwXHUwNWRmIFx1MDVkZVx1MDVlOVx1MDVkNVx1MDVkNVx1MDVkOVx1MDVkZCBc
dTA1ZTdcdTA1ZDVcdTA1ZDNcdTA1ZTdcdTA1ZDlcdTA1ZGQgXHUwNWQxXHUwNWQwXHUwNWQ1XHUw
NWQ2XHUwNWRmLiIsCiAgICAgICJtb2RlIjogInVzYiIsCiAgICAgICJyZWNvcmQiOiB0cnVlLAog
ICAgICAic2V0dGxlX3MiOiA1LAogICAgICAiZ2VhciI6IFtdLAogICAgICAic2V0dXAiOiBbCiAg
ICAgICAgInttaWN9IFx1MDVkMS1VU0IgXHUwNWRjXHUwNWU5XHUwNWRjXHUwNWQ5XHUwNWQ4XHUw
NWQ0LCBcdTA1ZDBcdTA1ZDVcdTA1ZDNcdTA1ZDlcdTA1ZDUgXHUwNWQxXHUwNWU4XHUwNWQzXHUw
NWQ5XHUwNWQ1IFx1MDVkYy17ZG9uZ2xlfSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWQwXHUwNWQ3
XHUwNWQzLCBcdTA1ZDBcdTA1ZWFcdTA1ZDQgXHUwNWRlXHUwNWQzXHUwNWQxXHUwNWU4IFx1MDVk
ZVx1MDVkZVx1MDVkOFx1MDVlOC4iCiAgICAgIF0sCiAgICAgICJwYXJhbXMiOiB7CiAgICAgICAg
ImxpbmsiOiAiZXNwbm93IiwKICAgICAgICAic3JjIjogIm1pYyIsCiAgICAgICAgInJhdGUiOiAx
NjAwMCwKICAgICAgICAiZnJhbWVfbXMiOiAyMCwKICAgICAgICAidHhwd3IiOiAxNCwKICAgICAg
ICAiZ2FpbiI6IDEyCiAgICAgIH0sCiAgICAgICJzd2VlcCI6IHsKICAgICAgICAia2V5IjogImNv
ZGVjIiwKICAgICAgICAidmFsdWVzIjogWwogICAgICAgICAgInBjbTE2IiwKICAgICAgICAgICJw
Y204IiwKICAgICAgICAgICJ1bGF3IiwKICAgICAgICAgICJhZHBjbSIKICAgICAgICBdCiAgICAg
IH0sCiAgICAgICJzdGVwX3MiOiAxMiwKICAgICAgInNpZ25hbCI6ICJzcGVlY2giLAogICAgICAi
bWV0cmljcyI6IFsKICAgICAgICAibGV2ZWxfZGJmcyIsCiAgICAgICAgImZsb29yX2RiZnMiLAog
ICAgICAgICJrYnBzIiwKICAgICAgICAibG9zc19wY3QiCiAgICAgIF0sCiAgICAgICJtYW51YWwi
OiBbCiAgICAgICAgInJhdGluZyIsCiAgICAgICAgIm5vdGVzIgogICAgICBdLAogICAgICAicHJl
cCI6IFsKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUw
NWU5XHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVkZVx1MDVkNlx1MDVkOVx1MDVkZiBcdTA1
ZDBcdTA1ZWEge21pY306IDMuOTAgViwgXHUwNWQ0XHUwNWQyXHUwNWQxXHUwNWRjXHUwNWQ0IDAu
NTAgQSwgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWQ0IFx1MDVkM1x1MDVkNVx1MDVkY1x1
MDVlN1x1MDVlYSwgXHUwNWQ3XHUwNWQ1XHUwNWQ4XHUwNWQ5XHUwNWRkIFx1MDVlMlx1MDVkYyBC
QVQrL0JBVFx1MjIxMi4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIsCiAgICAgICAgICAiY2Fi
bGUiOiAiY3V0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ1
XHUwNWQzXHUwNWQwIFx1MDVlOVx1MDVkNFx1MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZDRcdTA1ZDdc
dTA1ZWFcdTA1ZDVcdTA1ZGEgXHUwNWRlXHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVkMFx1MDVlYSB7
bWljfSBcdTA1ZGMtQkIuIiwKICAgICAgICAgICJ3YWl0IjogIm1pY191c2Jfb24iLAogICAgICAg
ICAgImNhYmxlIjogImN1dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0Ijog
Ilx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZDBcdTA1ZWEge21pY30gXHUwNWQxXHUwNWRiXHUwNWQx
XHUwNWRjIFVTQiBcdTA1ZGMtQkIuIiwKICAgICAgICAgICJ3YWl0IjogIm1pY191c2Jfb24iLAog
ICAgICAgICAgImNhYmxlIjogInJlZ3VsYXIiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAg
ICAidGV4dCI6ICJcdTA1ZDRcdTA1ZTBcdTA1ZDcgXHUwNWQwXHUwNWVhIHttaWN9IDEgXHUwNWRl
XHUwNWQ4XHUwNWU4IFx1MDVkZS17ZG9uZ2xlfSwgXHUwNWU5XHUwNWUwXHUwNWQ5XHUwNWQ0XHUw
NWRkIFx1MDVlMlx1MDVkYyBcdTA1ZDRcdTA1ZTlcdTA1ZDVcdTA1ZGNcdTA1ZDdcdTA1ZGYsIFx1
MDVkMVx1MDVkY1x1MDVkOSBcdTA1ZDdcdTA1ZTRcdTA1ZTZcdTA1ZDlcdTA1ZGQgXHUwNWQxXHUw
NWQ5XHUwNWUwXHUwNWQ5XHUwNWQ0XHUwNWRkLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0Igog
ICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWU5XHUwNWQxIDEgXHUw
NWRlXHUwNWQ4XHUwNWU4IFx1MDVkZS17bWljfSwgXHUwNWU0XHUwNWUwXHUwNWQ5XHUwNWRkIFx1
MDVkMFx1MDVkY1x1MDVkOVx1MDVkNS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAg
ICB9CiAgICAgIF0sCiAgICAgICJlYWNoIjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0Ijog
Ilx1MDVkYlx1MDVlOVx1MDVkNFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkOFx1MDVkNCBcdTA1ZGVc
dTA1ZWFcdTA1ZDdcdTA1ZDlcdTA1ZGNcdTA1ZDQsIFx1MDVlN1x1MDVlOFx1MDVkMCBcdTA1ZDFc
dTA1ZTdcdTA1ZDVcdTA1ZGMgXHUwNWU4XHUwNWQyXHUwNWQ5XHUwNWRjIFx1MDVkMFx1MDVlYSBc
dTA1ZDRcdTA1ZGVcdTA1ZTFcdTA1ZTRcdTA1ZThcdTA1ZDlcdTA1ZGQgMSBcdTA1ZTJcdTA1ZDMg
MjAuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAg
ICAgICAidGV4dCI6ICJcdTA1ZDBcdTA1ZDdcdTA1ZThcdTA1ZDkgXHUwNWQ0XHUwNWQ0XHUwNWU3
XHUwNWRjXHUwNWQ4XHUwNWQ0IFx1MDVkNFx1MDVkMFx1MDVkNlx1MDVkZiBcdTA1ZDVcdTA1ZWFc
dTA1ZGYgXHUwNWU2XHUwNWQ5XHUwNWQ1XHUwNWRmIDEgXHUwNWUyXHUwNWQzIDUuIiwKICAgICAg
ICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfQogICAgICBdLAogICAgICAiZmluaXNoIjogW10K
ICAgIH0sCiAgICB7CiAgICAgICJpZCI6ICJjMDUtcmF0ZS1wY20xNiIsCiAgICAgICJzdGFnZSI6
IDMsCiAgICAgICJ0aXRsZSI6ICJcdTA1ZTdcdTA1ZTZcdTA1ZDEgXHUwNWQzXHUwNWQyXHUwNWQ5
XHUwNWRlXHUwNWQ0IFx1MDVlMlx1MDVkZCBwY20xNjogXHUwNWU4XHUwNWQ1XHUwNWQ3XHUwNWQx
IFx1MDVlNFx1MDVlMSBcdTA1ZGVcdTA1ZDVcdTA1ZGMgXHUwNWUyXHUwNWQ1XHUwNWRlXHUwNWUx
IiwKICAgICAgIndoeSI6ICJcdTA1ZGJcdTA1ZGVcdTA1ZDQgXHUwNWU4XHUwNWQ1XHUwNWQ3XHUw
NWQxIFx1MDVlNFx1MDVlMSBcdTA1ZGVcdTA1ZThcdTA1ZDVcdTA1ZDVcdTA1ZDlcdTA1ZDdcdTA1
ZDlcdTA1ZGQgXHUwNWQxXHUwNWRiXHUwNWRjIFx1MDVlN1x1MDVlNlx1MDVkMSwgXHUwNWQ1XHUw
NWRlXHUwNWQ0IFx1MDVkNlx1MDVkNCBcdTA1ZTJcdTA1ZDVcdTA1ZGNcdTA1ZDQgXHUwNWQxXHUw
NWU3XHUwNWU2XHUwNWQxIFx1MDVlMFx1MDVlYVx1MDVkNVx1MDVlMFx1MDVkOVx1MDVkZCwgXHUw
NWQwXHUwNWQ1XHUwNWQxXHUwNWQzXHUwNWRmIFx1MDVkNVx1MDVkNlx1MDVlOFx1MDVkZC4gNDQx
MDAgXHUwNWUyXHUwNWRkIHBjbTE2IFx1MDVkNFx1MDVkNVx1MDVkMCA3MDYga2Jwcy4iLAogICAg
ICAibW9kZSI6ICJwb3dlciIsCiAgICAgICJyZWNvcmQiOiB0cnVlLAogICAgICAic2V0dGxlX3Mi
OiAxNSwKICAgICAgImdlYXIiOiBbCiAgICAgICAgIlx1MDVlMVx1MDVlNFx1MDVlNyIsCiAgICAg
ICAgIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIChc
dTA1ZDZcdTA1ZThcdTA1ZGQpIiwKICAgICAgICAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUw
NWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIgKFx1MDVkZVx1MDVlYVx1MDVkNykiLAogICAgICAgICJc
dTA1ZThcdTA1ZGVcdTA1ZTdcdTA1ZDVcdTA1ZGMgXHUwNWU5XHUwNWRjIEJCIgogICAgICBdLAog
ICAgICAic2V0dXAiOiBbCiAgICAgICAgIlx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZDNcdTA1ZThc
dTA1ZGEgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEs
IHttaWN9IDMwIFx1MDVlMVwiXHUwNWRlIFx1MDVkZVx1MDVkNFx1MDVlOFx1MDVkZVx1MDVlN1x1
MDVkNVx1MDVkYyBcdTA1ZTlcdTA1ZGMgQkIsIHtkb25nbGV9IFx1MDVkZVx1MDVkOFx1MDVlOCBc
dTA1ZDBcdTA1ZDdcdTA1ZDMuIgogICAgICBdLAogICAgICAicGFyYW1zIjogewogICAgICAgICJs
aW5rIjogImVzcG5vdyIsCiAgICAgICAgInNyYyI6ICJtaWMiLAogICAgICAgICJjb2RlYyI6ICJw
Y20xNiIsCiAgICAgICAgImZyYW1lX21zIjogMjAsCiAgICAgICAgInR4cHdyIjogMTQsCiAgICAg
ICAgImdhaW4iOiAxMgogICAgICB9LAogICAgICAic3dlZXAiOiB7CiAgICAgICAgImtleSI6ICJy
YXRlIiwKICAgICAgICAidmFsdWVzIjogWwogICAgICAgICAgODAwMCwKICAgICAgICAgIDE2MDAw
LAogICAgICAgICAgMjIwNTAsCiAgICAgICAgICAzMjAwMCwKICAgICAgICAgIDQ0MTAwCiAgICAg
ICAgXQogICAgICB9LAogICAgICAic3RlcF9zIjogMTAsCiAgICAgICJzaWduYWwiOiAic3dlZXAi
LAogICAgICAibWV0cmljcyI6IFsKICAgICAgICAiZnIiLAogICAgICAgICJrYnBzIiwKICAgICAg
ICAibG9zc19wY3QiLAogICAgICAgICJkcm9wb3V0cyIsCiAgICAgICAgImppdHRlcl9tcyIKICAg
ICAgXSwKICAgICAgIm1hbnVhbCI6IFsKICAgICAgICAibUFfYXZnIiwKICAgICAgICAiViIsCiAg
ICAgICAgInJhdGluZyIsCiAgICAgICAgIm5vdGVzIgogICAgICBdLAogICAgICAicHJlcCI6IFsK
ICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGJcdTA1ZDFcdTA1ZDQgXHUwNWQwXHUw
NWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1
ZTcgKE9VVFBVVCBPRkYpLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAg
ICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRiXHUwNWQ1XHUwNWQ1XHUwNWRmIFx1MDVk
MVx1MDVlMVx1MDVlNFx1MDVlNyAzLjkwIFYgXHUwNWQ1XHUwNWQ0XHUwNWQyXHUwNWQxXHUwNWRj
XHUwNWVhIFx1MDVkNlx1MDVlOFx1MDVkZCAwLjUwIEEuIiwKICAgICAgICAgICJ3YWl0IjogIm5l
eHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGVcdTA1ZDVc
dTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQTogXHUwNWQ3XHUwNWQ1XHUwNWQ4
IFx1MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZGNcdTA1ZTlcdTA1ZTdcdTA1ZTIgbUEsIFx1
MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWRjXHUwNWU5XHUw
NWU3XHUwNWUyIENPTS4gXHUwNWQ3XHUwNWQ1XHUwNWQyXHUwNWQ0IFx1MDVlMlx1MDVkYyBtQSBE
Qy4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAg
ICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQg
XHUwNWU5XHUwNWRjIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoKykgXHUwNWQwXHUwNWRjIFx1
MDVlOVx1MDVlN1x1MDVlMiBtQSBcdTA1ZTlcdTA1ZGMgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4
XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAg
ICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1ZDgg
XHUwNWRlLUNPTSBcdTA1ZTlcdTA1ZGMgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUw
NWRlXHUwNWQ4XHUwNWU4IEEgXHUwNWQwXHUwNWRjIFx1MDVlNFx1MDVkMyBCQVQrIFx1MDVkMVx1
MDVkMlx1MDVkMSB7bWljfS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAog
ICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZTlcdTA1
ZDdcdTA1ZDVcdTA1ZTggXHUwNWU5XHUwNWRjIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoXHUy
MjEyKSBcdTA1ZDBcdTA1ZGMgXHUwNWU0XHUwNWQzIEJBVFx1MjIxMiBcdTA1ZDFcdTA1ZDJcdTA1
ZDEge21pY30uIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7
CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVc
dTA1ZDhcdTA1ZTggQjogXHUwNWQ3XHUwNWQ1XHUwNWQyXHUwNWQ0IFx1MDVlMlx1MDVkYyBWIERD
LiBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVlMlx1MDVk
YyBCQVQrLCBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVl
Mlx1MDVkYyBCQVRcdTIyMTIgXHUwNWU5XHUwNWRjIHttaWN9LiIsCiAgICAgICAgICAid2FpdCI6
ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ1XHUw
NWQzXHUwNWQwIFx1MDVlOVx1MDVkNFx1MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZDRcdTA1ZDdcdTA1
ZWFcdTA1ZDVcdTA1ZGEgXHUwNWRlXHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVkMFx1MDVlYSB7bWlj
fSBcdTA1ZGMtQkIuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiLAogICAgICAgICAgImNhYmxl
IjogImN1dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkMFx1
MDVkZCBcdTA1ZGJcdTA1ZDFcdTA1ZGMgVVNCIFx1MDVkZVx1MDVkN1x1MDVkNVx1MDVkMVx1MDVl
OCBcdTA1ZGMte21pY30sIFx1MDVlMFx1MDVlYVx1MDVlNyBcdTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1
ZDUuIiwKICAgICAgICAgICJ3YWl0IjogIm1pY191c2Jfb2ZmIiwKICAgICAgICAgICJjYWJsZSI6
ICJyZWd1bGFyIgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0
XHUwNWQzXHUwNWRjXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBc
dTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChPVVRQVVQgT04pLiBcdTA1ZGVcdTA1ZDVc
dTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiBcdTA1ZTZcdTA1ZThcdTA1ZDlc
dTA1ZGEgXHUwNWRjXHUwNWQ0XHUwNWU4XHUwNWQwXHUwNWQ1XHUwNWVhIDMuODUgXHUwNWUyXHUw
NWQzIDMuOTUgVi4iLAogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vbiIsCiAgICAgICAgICAi
Y2FibGUiOiAiY3V0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUw
NWQ0XHUwNWQzXHUwNWRjXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1
ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChPVVRQVVQgT04pLiBcdTA1ZGVcdTA1
ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiBcdTA1ZTZcdTA1ZThcdTA1
ZDlcdTA1ZGEgXHUwNWRjXHUwNWQ0XHUwNWU4XHUwNWQwXHUwNWQ1XHUwNWVhIDMuODUgXHUwNWUy
XHUwNWQzIDMuOTUgVi4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIsCiAgICAgICAgICAiY2Fi
bGUiOiAicmVndWxhciIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1
MDVkNFx1MDVlMFx1MDVkNyBcdTA1ZDBcdTA1ZWEge21pY30gMzAgXHUwNWUxXCJcdTA1ZGUgXHUw
NWRlXHUwNWQ1XHUwNWRjIFx1MDVkNFx1MDVlOFx1MDVkZVx1MDVlN1x1MDVkNVx1MDVkYyBcdTA1
ZTlcdTA1ZGMgQkIsIFx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZDRcdTA1ZGVcdTA1ZDlcdTA1ZTdc
dTA1ZThcdTA1ZDVcdTA1ZTRcdTA1ZDVcdTA1ZGYgXHUwNWU0XHUwNWQ1XHUwNWUwXHUwNWQ0IFx1
MDVkY1x1MDVlOFx1MDVkZVx1MDVlN1x1MDVkNVx1MDVkYy4gXHUwNWUyXHUwNWQ1XHUwNWU2XHUw
NWRlXHUwNWVhIEJCIFx1MDVlMlx1MDVkYyA1MCUsIFx1MDVkNVx1MDVkMFx1MDVkYyBcdTA1ZWFc
dTA1ZTlcdTA1ZTBcdTA1ZDQgXHUwNWQwXHUwNWQ1XHUwNWVhXHUwNWQ0IFx1MDVlMlx1MDVkMyBc
dTA1ZTFcdTA1ZDVcdTA1ZTMgXHUwNWQ0XHUwNWQxXHUwNWQzXHUwNWQ5XHUwNWU3XHUwNWQ0LiIs
CiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImVhY2gi
OiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQxXHUwNWQ2XHUwNWRlXHUwNWRm
IFx1MDVkNFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkOFx1MDVkNCBcdTA1ZDRcdTA1ZTFcdTA1ZWFc
dTA1ZGJcdTA1ZGMgXHUwNWUyXHUwNWRjIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1
MDVkZVx1MDVkOFx1MDVlOCBBIFx1MDVkNVx1MDVkNlx1MDVkYlx1MDVkNVx1MDVlOCBcdTA1ZTJc
dTA1ZThcdTA1ZGEgXHUwNWRlXHUwNWRlXHUwNWQ1XHUwNWU2XHUwNWUyLiBcdTA1ZDFcdTA1ZTFc
dTA1ZDVcdTA1ZTMgXHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQzIFx1MDVkMFx1MDVkNVx1MDVlYVx1
MDVkNSAobUEpIFx1MDVkNVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZGVcdTA1ZWFcdTA1ZDcgXHUw
NWRlXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIgKFYp
LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImZp
bmlzaCI6IFtdCiAgICB9LAogICAgewogICAgICAiaWQiOiAiYzA2LWZyYW1lLW1zIiwKICAgICAg
InN0YWdlIjogMywKICAgICAgInRpdGxlIjogIlx1MDVkMlx1MDVkNVx1MDVkM1x1MDVkYyBcdTA1
ZGVcdTA1ZTFcdTA1ZDJcdTA1ZThcdTA1ZWE6IFx1MDVkMFx1MDVkNVx1MDVkMVx1MDVkM1x1MDVk
ZiwgXHUwNWU4XHUwNWQ5XHUwNWU2XHUwNWQ1XHUwNWQzIFx1MDVkNVx1MDVkNFx1MDVlOVx1MDVk
NFx1MDVkOVx1MDVkNCIsCiAgICAgICJ3aHkiOiAiXHUwNWRlXHUwNWUxXHUwNWQyXHUwNWU4XHUw
NWVhIFx1MDVlN1x1MDVlNlx1MDVlOFx1MDVkNCBcdTA1ZTBcdTA1ZDVcdTA1ZWFcdTA1ZTBcdTA1
ZWEgXHUwNWQ0XHUwNWU5XHUwNWQ0XHUwNWQ5XHUwNWQ0IFx1MDVlN1x1MDVkOFx1MDVlMFx1MDVk
NCBcdTA1ZDBcdTA1ZDFcdTA1ZGMgXHUwNWQ5XHUwNWQ1XHUwNWVhXHUwNWU4IFx1MDVkN1x1MDVk
MVx1MDVkOVx1MDVkY1x1MDVkNVx1MDVlYS4gXHUwNWRlXHUwNWUxXHUwNWQyXHUwNWU4XHUwNWVh
IFx1MDVkMFx1MDVlOFx1MDVkNVx1MDVkYlx1MDVkNCBcdTA1ZDdcdTA1ZDVcdTA1ZTFcdTA1ZGJc
dTA1ZWEgXHUwNWQwXHUwNWQxXHUwNWRjIFx1MDVkYlx1MDVkYyBcdTA1ZDBcdTA1ZDVcdTA1ZDFc
dTA1ZDNcdTA1ZGYgXHUwNWRlXHUwNWQ1XHUwNWQ3XHUwNWU3IFx1MDVkOVx1MDVkNVx1MDVlYVx1
MDVlOCBcdTA1ZDBcdTA1ZDVcdTA1ZDNcdTA1ZDlcdTA1ZDUuIFx1MDVlN1x1MDVkNVx1MDVkMVx1
MDVlMiBcdTA1ZDBcdTA1ZWEgZnJhbWVfbXMuIiwKICAgICAgIm1vZGUiOiAicG93ZXIiLAogICAg
ICAicmVjb3JkIjogdHJ1ZSwKICAgICAgInNldHRsZV9zIjogMTUsCiAgICAgICJnZWFyIjogWwog
ICAgICAgICJcdTA1ZTFcdTA1ZTRcdTA1ZTciLAogICAgICAgICJcdTA1ZGVcdTA1ZDVcdTA1ZGNc
dTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSAoXHUwNWQ2XHUwNWU4XHUwNWRkKSIsCiAg
ICAgICAgIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBC
IChcdTA1ZGVcdTA1ZWFcdTA1ZDcpIiwKICAgICAgICAiXHUwNWU4XHUwNWRlXHUwNWU3XHUwNWQ1
XHUwNWRjIFx1MDVlOVx1MDVkYyBCQiIKICAgICAgXSwKICAgICAgInNldHVwIjogWwogICAgICAg
ICJcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUwNWQzXHUwNWU4XHUwNWRhIFx1MDVkZVx1MDVkNVx1MDVk
Y1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBLCB7bWljfSAzMCBcdTA1ZTFcIlx1MDVk
ZSBcdTA1ZGVcdTA1ZDRcdTA1ZThcdTA1ZGVcdTA1ZTdcdTA1ZDVcdTA1ZGMgXHUwNWU5XHUwNWRj
IEJCLCBcdTA1ZTdcdTA1ZGNcdTA1ZDlcdTA1ZTdcdTA1ZDlcdTA1ZGQuIgogICAgICBdLAogICAg
ICAicGFyYW1zIjogewogICAgICAgICJsaW5rIjogImVzcG5vdyIsCiAgICAgICAgInNyYyI6ICJt
aWMiLAogICAgICAgICJyYXRlIjogMTYwMDAsCiAgICAgICAgImNvZGVjIjogImFkcGNtIiwKICAg
ICAgICAidHhwd3IiOiAxNCwKICAgICAgICAiZ2FpbiI6IDEyCiAgICAgIH0sCiAgICAgICJzd2Vl
cCI6IHsKICAgICAgICAia2V5IjogImZyYW1lX21zIiwKICAgICAgICAidmFsdWVzIjogWwogICAg
ICAgICAgMTAsCiAgICAgICAgICAyMCwKICAgICAgICAgIDQwLAogICAgICAgICAgNjAKICAgICAg
ICBdCiAgICAgIH0sCiAgICAgICJzdGVwX3MiOiAxNSwKICAgICAgInNpZ25hbCI6ICJjbGlja3Mi
LAogICAgICAibWV0cmljcyI6IFsKICAgICAgICAibGF0ZW5jeV9tcyIsCiAgICAgICAgImxvc3Nf
cGN0IiwKICAgICAgICAiZHJvcG91dHMiLAogICAgICAgICJkcm9wb3V0X21heF9tcyIsCiAgICAg
ICAgImppdHRlcl9tcyIsCiAgICAgICAgImticHMiCiAgICAgIF0sCiAgICAgICJtYW51YWwiOiBb
CiAgICAgICAgIm1BX2F2ZyIsCiAgICAgICAgIlYiLAogICAgICAgICJub3RlcyIKICAgICAgXSwK
ICAgICAgInByZXAiOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRiXHUwNWQx
XHUwNWQ0IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0
XHUwNWUxXHUwNWU0XHUwNWU3IChPVVRQVVQgT0ZGKS4iLAogICAgICAgICAgIndhaXQiOiAibmV4
dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkYlx1MDVkNVx1
MDVkNVx1MDVkZiBcdTA1ZDFcdTA1ZTFcdTA1ZTRcdTA1ZTcgMy45MCBWIFx1MDVkNVx1MDVkNFx1
MDVkMlx1MDVkMVx1MDVkY1x1MDVlYSBcdTA1ZDZcdTA1ZThcdTA1ZGQgMC41MCBBLiIsCiAgICAg
ICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQi
OiAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEE6IFx1
MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWRjXHUwNWU5XHUw
NWU3XHUwNWUyIG1BLCBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4
IFx1MDVkY1x1MDVlOVx1MDVlN1x1MDVlMiBDT00uIFx1MDVkN1x1MDVkNVx1MDVkMlx1MDVkNCBc
dTA1ZTJcdTA1ZGMgbUEgREMuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwK
ICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQwXHUw
NWQzXHUwNWQ1XHUwNWRkIFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKCsp
IFx1MDVkMFx1MDVkYyBcdTA1ZTlcdTA1ZTdcdTA1ZTIgbUEgXHUwNWU5XHUwNWRjIFx1MDVkZVx1
MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBLiIsCiAgICAgICAgICAi
d2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUw
NWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkZS1DT00gXHUwNWU5XHUwNWRjIFx1MDVkZVx1MDVkNVx1MDVk
Y1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIFx1MDVkMFx1MDVkYyBcdTA1ZTRcdTA1
ZDMgQkFUKyBcdTA1ZDFcdTA1ZDJcdTA1ZDEge21pY30uIiwKICAgICAgICAgICJ3YWl0IjogIm5l
eHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDVc
dTA1ZDggXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZTFc
dTA1ZTRcdTA1ZTcgKFx1MjIxMikgXHUwNWQwXHUwNWRjIFx1MDVlNFx1MDVkMyBCQVRcdTIyMTIg
XHUwNWQxXHUwNWQyXHUwNWQxIHttaWN9LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAg
ICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUw
NWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEI6IFx1MDVkN1x1MDVkNVx1MDVkMlx1MDVkNCBc
dTA1ZTJcdTA1ZGMgViBEQy4gXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkMFx1MDVkM1x1MDVkNVx1
MDVkZCBcdTA1ZTJcdTA1ZGMgQkFUKywgXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVlOVx1MDVkN1x1
MDVkNVx1MDVlOCBcdTA1ZTJcdTA1ZGMgQkFUXHUyMjEyIFx1MDVlOVx1MDVkYyB7bWljfS4iLAog
ICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0
ZXh0IjogIlx1MDVkNVx1MDVkM1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZGJcdTA1ZDFcdTA1ZGMg
XHUwNWQ0XHUwNWQ3XHUwNWVhXHUwNWQ1XHUwNWRhIFx1MDVkZVx1MDVkN1x1MDVkMVx1MDVlOCBc
dTA1ZDBcdTA1ZWEge21pY30gXHUwNWRjLUJCLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IiwK
ICAgICAgICAgICJjYWJsZSI6ICJjdXQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAi
dGV4dCI6ICJcdTA1ZDBcdTA1ZGQgXHUwNWRiXHUwNWQxXHUwNWRjIFVTQiBcdTA1ZGVcdTA1ZDdc
dTA1ZDVcdTA1ZDFcdTA1ZTggXHUwNWRjLXttaWN9LCBcdTA1ZTBcdTA1ZWFcdTA1ZTcgXHUwNWQw
XHUwNWQ1XHUwNWVhXHUwNWQ1LiIsCiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29mZiIsCiAg
ICAgICAgICAiY2FibGUiOiAicmVndWxhciIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAg
ICJ0ZXh0IjogIlx1MDVkNFx1MDVkM1x1MDVkY1x1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUw
NWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoT1VUUFVUIE9O
KS4gXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIgXHUw
NWU2XHUwNWU4XHUwNWQ5XHUwNWRhIFx1MDVkY1x1MDVkNFx1MDVlOFx1MDVkMFx1MDVkNVx1MDVl
YSAzLjg1IFx1MDVlMlx1MDVkMyAzLjk1IFYuIiwKICAgICAgICAgICJ3YWl0IjogIm1pY191c2Jf
b24iLAogICAgICAgICAgImNhYmxlIjogImN1dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAg
ICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVkM1x1MDVkY1x1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ5
XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoT1VUUFVU
IE9OKS4gXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIg
XHUwNWU2XHUwNWU4XHUwNWQ5XHUwNWRhIFx1MDVkY1x1MDVkNFx1MDVlOFx1MDVkMFx1MDVkNVx1
MDVlYSAzLjg1IFx1MDVlMlx1MDVkMyAzLjk1IFYuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQi
LAogICAgICAgICAgImNhYmxlIjogInJlZ3VsYXIiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAg
ICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZTBcdTA1ZDcgXHUwNWQwXHUwNWVhIHttaWN9IDMwIFx1
MDVlMVwiXHUwNWRlIFx1MDVkZVx1MDVkNVx1MDVkYyBcdTA1ZDRcdTA1ZThcdTA1ZGVcdTA1ZTdc
dTA1ZDVcdTA1ZGMgXHUwNWU5XHUwNWRjIEJCLCBcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWQ0XHUw
NWRlXHUwNWQ5XHUwNWU3XHUwNWU4XHUwNWQ1XHUwNWU0XHUwNWQ1XHUwNWRmIFx1MDVlNFx1MDVk
NVx1MDVlMFx1MDVkNCBcdTA1ZGNcdTA1ZThcdTA1ZGVcdTA1ZTdcdTA1ZDVcdTA1ZGMuIFx1MDVl
Mlx1MDVkNVx1MDVlNlx1MDVkZVx1MDVlYSBCQiBcdTA1ZTJcdTA1ZGMgNTAlLCBcdTA1ZDVcdTA1
ZDBcdTA1ZGMgXHUwNWVhXHUwNWU5XHUwNWUwXHUwNWQ0IFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVk
NCBcdTA1ZTJcdTA1ZDMgXHUwNWUxXHUwNWQ1XHUwNWUzIFx1MDVkNFx1MDVkMVx1MDVkM1x1MDVk
OVx1MDVlN1x1MDVkNC4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAg
IF0sCiAgICAgICJlYWNoIjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkMFx1
MDVkYyBcdTA1ZWFcdTA1ZDZcdTA1ZDlcdTA1ZDYgXHUwNWQzXHUwNWQxXHUwNWU4IFx1MDVkMVx1
MDVkNlx1MDVkZVx1MDVkZiBcdTA1ZDRcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDhcdTA1ZDQuIiwK
ICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAi
dGV4dCI6ICJcdTA1ZDFcdTA1ZDZcdTA1ZGVcdTA1ZGYgXHUwNWQ0XHUwNWQ0XHUwNWU3XHUwNWRj
XHUwNWQ4XHUwNWQ0IFx1MDVkNFx1MDVlMVx1MDVlYVx1MDVkYlx1MDVkYyBcdTA1ZTJcdTA1ZGMg
XHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgXHUwNWQ1
XHUwNWQ2XHUwNWRiXHUwNWQ1XHUwNWU4IFx1MDVlMlx1MDVlOFx1MDVkYSBcdTA1ZGVcdTA1ZGVc
dTA1ZDVcdTA1ZTZcdTA1ZTIuIFx1MDVkMVx1MDVlMVx1MDVkNVx1MDVlMyBcdTA1ZDRcdTA1ZTdc
dTA1ZGNcdTA1ZDMgXHUwNWQwXHUwNWQ1XHUwNWVhXHUwNWQ1IChtQSkgXHUwNWQ1XHUwNWQwXHUw
NWVhIFx1MDVkNFx1MDVkZVx1MDVlYVx1MDVkNyBcdTA1ZGVcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1
ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiAoVikuIiwKICAgICAgICAgICJ3YWl0IjogIm5l
eHQiCiAgICAgICAgfQogICAgICBdLAogICAgICAiZmluaXNoIjogW10KICAgIH0sCiAgICB7CiAg
ICAgICJpZCI6ICJjMDctY3B1LW1oei1zdHJlYW0iLAogICAgICAic3RhZ2UiOiAzLAogICAgICAi
dGl0bGUiOiAiXHUwNWVhXHUwNWQzXHUwNWU4IENQVSBcdTA1ZDFcdTA1ZDZcdTA1ZGVcdTA1ZGYg
XHUwNWU5XHUwNWQ5XHUwNWQzXHUwNWQ1XHUwNWU4IiwKICAgICAgIndoeSI6ICJcdTA1ZDRcdTA1
ZDBcdTA1ZGQgODAgTUh6IFx1MDVkZVx1MDVlMVx1MDVlNFx1MDVkOVx1MDVlNyBcdTA1ZGNcdTA1
ZTdcdTA1ZDlcdTA1ZDNcdTA1ZDVcdTA1ZDMgXHUwNWQ1XHUwNWRjXHUwNWU4XHUwNWQzXHUwNWQ5
XHUwNWQ1IFx1MDVkMVx1MDVkY1x1MDVkOSBcdTA1ZDBcdTA1ZDVcdTA1ZDFcdTA1ZDNcdTA1ZGYs
IFx1MDVkNVx1MDVkYlx1MDVkZVx1MDVkNCBcdTA1ZDZcdTA1ZDQgXHUwNWQ3XHUwNWQ1XHUwNWUx
XHUwNWRhIFx1MDVkMVx1MDVkNlx1MDVlOFx1MDVkZCBcdTA1ZDFcdTA1ZTlcdTA1ZDlcdTA1ZDNc
dTA1ZDVcdTA1ZTggXHUwNWQwXHUwNWRlXHUwNWQ5XHUwNWVhXHUwNWQ5LiIsCiAgICAgICJtb2Rl
IjogInBvd2VyIiwKICAgICAgInJlY29yZCI6IHRydWUsCiAgICAgICJzZXR0bGVfcyI6IDE1LAog
ICAgICAiZ2VhciI6IFsKICAgICAgICAiXHUwNWUxXHUwNWU0XHUwNWU3IiwKICAgICAgICAiXHUw
NWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgKFx1MDVkNlx1
MDVlOFx1MDVkZCkiLAogICAgICAgICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1
ZGVcdTA1ZDhcdTA1ZTggQiAoXHUwNWRlXHUwNWVhXHUwNWQ3KSIKICAgICAgXSwKICAgICAgInNl
dHVwIjogWwogICAgICAgICJcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUwNWQzXHUwNWU4XHUwNWRhIFx1
MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBLCB7ZG9uZ2xl
fSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWQwXHUwNWQ3XHUwNWQzLCBcdTA1ZDhcdTA1ZDVcdTA1
ZGYgXHUwNWU0XHUwNWUwXHUwNWQ5XHUwNWRlXHUwNWQ5IFx1MDVkMS1BRFBDTS4iCiAgICAgIF0s
CiAgICAgICJwYXJhbXMiOiB7CiAgICAgICAgImxpbmsiOiAiZXNwbm93IiwKICAgICAgICAic3Jj
IjogInRvbmUiLAogICAgICAgICJyYXRlIjogMTYwMDAsCiAgICAgICAgImNvZGVjIjogImFkcGNt
IiwKICAgICAgICAiZnJhbWVfbXMiOiAyMCwKICAgICAgICAidHhwd3IiOiAxNAogICAgICB9LAog
ICAgICAic3dlZXAiOiB7CiAgICAgICAgImtleSI6ICJjcHUiLAogICAgICAgICJ2YWx1ZXMiOiBb
CiAgICAgICAgICA4MCwKICAgICAgICAgIDE2MCwKICAgICAgICAgIDI0MAogICAgICAgIF0KICAg
ICAgfSwKICAgICAgInN0ZXBfcyI6IDE1LAogICAgICAic2lnbmFsIjogIm5vbmUiLAogICAgICAi
bWV0cmljcyI6IFsKICAgICAgICAibG9zc19wY3QiLAogICAgICAgICJkcm9wb3V0cyIsCiAgICAg
ICAgImppdHRlcl9tcyIsCiAgICAgICAgInNucl9kYiIsCiAgICAgICAgInRlbXBfYyIsCiAgICAg
ICAgImhlYXAiCiAgICAgIF0sCiAgICAgICJtYW51YWwiOiBbCiAgICAgICAgIm1BX2F2ZyIsCiAg
ICAgICAgIlYiLAogICAgICAgICJub3RlcyIKICAgICAgXSwKICAgICAgInByZXAiOiBbCiAgICAg
ICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRiXHUwNWQxXHUwNWQ0IFx1MDVkMFx1MDVlYSBc
dTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChP
VVRQVVQgT0ZGKS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAg
IHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkYlx1MDVkNVx1MDVkNVx1MDVkZiBcdTA1ZDFcdTA1
ZTFcdTA1ZTRcdTA1ZTcgMy45MCBWIFx1MDVkNVx1MDVkNFx1MDVkMlx1MDVkMVx1MDVkY1x1MDVl
YSBcdTA1ZDZcdTA1ZThcdTA1ZGQgMC41MCBBLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0Igog
ICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRlXHUwNWQ1XHUwNWRj
XHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEE6IFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1
ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWRjXHUwNWU5XHUwNWU3XHUwNWUyIG1BLCBcdTA1ZDdc
dTA1ZDVcdTA1ZDggXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVkY1x1MDVlOVx1MDVlN1x1
MDVlMiBDT00uIFx1MDVkN1x1MDVkNVx1MDVkMlx1MDVkNCBcdTA1ZTJcdTA1ZGMgbUEgREMuIiwK
ICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAi
dGV4dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVl
OVx1MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKCspIFx1MDVkMFx1MDVkYyBcdTA1ZTlc
dTA1ZTdcdTA1ZTIgbUEgXHUwNWU5XHUwNWRjIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVk
OVx1MDVkZVx1MDVkOFx1MDVlOCBBLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAg
IH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVk
ZS1DT00gXHUwNWU5XHUwNWRjIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1
MDVkOFx1MDVlOCBBIFx1MDVkMFx1MDVkYyBcdTA1ZTRcdTA1ZDMgQkFUKyBcdTA1ZDFcdTA1ZDJc
dTA1ZDEge21pY30uIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAg
ICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWU5XHUwNWQ3XHUw
NWQ1XHUwNWU4IFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKFx1MjIxMikg
XHUwNWQwXHUwNWRjIFx1MDVlNFx1MDVkMyBCQVRcdTIyMTIgXHUwNWQxXHUwNWQyXHUwNWQxIHtt
aWN9LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAg
ICAgICAgInRleHQiOiAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4
XHUwNWU4IEI6IFx1MDVkN1x1MDVkNVx1MDVkMlx1MDVkNCBcdTA1ZTJcdTA1ZGMgViBEQy4gXHUw
NWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZTJcdTA1ZGMgQkFU
KywgXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVlOVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZTJcdTA1
ZGMgQkFUXHUyMjEyIFx1MDVlOVx1MDVkYyB7bWljfS4iLAogICAgICAgICAgIndhaXQiOiAibmV4
dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVkM1x1
MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWQ0XHUwNWQ3XHUwNWVhXHUw
NWQ1XHUwNWRhIFx1MDVkZVx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZDBcdTA1ZWEge21pY30gXHUw
NWRjLUJCLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IiwKICAgICAgICAgICJjYWJsZSI6ICJj
dXQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDBcdTA1ZGQg
XHUwNWRiXHUwNWQxXHUwNWRjIFVTQiBcdTA1ZGVcdTA1ZDdcdTA1ZDVcdTA1ZDFcdTA1ZTggXHUw
NWRjLXttaWN9LCBcdTA1ZTBcdTA1ZWFcdTA1ZTcgXHUwNWQwXHUwNWQ1XHUwNWVhXHUwNWQ1LiIs
CiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29mZiIsCiAgICAgICAgICAiY2FibGUiOiAicmVn
dWxhciIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVk
M1x1MDVkY1x1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVh
IFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoT1VUUFVUIE9OKS4gXHUwNWRlXHUwNWQ1XHUwNWRj
XHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIgXHUwNWU2XHUwNWU4XHUwNWQ5XHUwNWRh
IFx1MDVkY1x1MDVkNFx1MDVlOFx1MDVkMFx1MDVkNVx1MDVlYSAzLjg1IFx1MDVlMlx1MDVkMyAz
Ljk1IFYuIiwKICAgICAgICAgICJ3YWl0IjogIm1pY191c2Jfb24iLAogICAgICAgICAgImNhYmxl
IjogImN1dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1
MDVkM1x1MDVkY1x1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUw
NWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoT1VUUFVUIE9OKS4gXHUwNWRlXHUwNWQ1XHUw
NWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIgXHUwNWU2XHUwNWU4XHUwNWQ5XHUw
NWRhIFx1MDVkY1x1MDVkNFx1MDVlOFx1MDVkMFx1MDVkNVx1MDVlYSAzLjg1IFx1MDVlMlx1MDVk
MyAzLjk1IFYuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiLAogICAgICAgICAgImNhYmxlIjog
InJlZ3VsYXIiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRc
dTA1ZTBcdTA1ZDcgXHUwNWQwXHUwNWVhIHttaWN9IDEgXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVk
ZS17ZG9uZ2xlfSwgXHUwNWU5XHUwNWUwXHUwNWQ5XHUwNWQ0XHUwNWRkIFx1MDVlMlx1MDVkYyBc
dTA1ZDRcdTA1ZTlcdTA1ZDVcdTA1ZGNcdTA1ZDdcdTA1ZGYsIFx1MDVkMVx1MDVkY1x1MDVkOSBc
dTA1ZDdcdTA1ZTRcdTA1ZTZcdTA1ZDlcdTA1ZGQgXHUwNWQxXHUwNWQ5XHUwNWUwXHUwNWQ5XHUw
NWQ0XHUwNWRkLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwK
ICAgICAgImVhY2giOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQxXHUwNWQ2
XHUwNWRlXHUwNWRmIFx1MDVkNFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkOFx1MDVkNCBcdTA1ZDRc
dTA1ZTFcdTA1ZWFcdTA1ZGJcdTA1ZGMgXHUwNWUyXHUwNWRjIFx1MDVkZVx1MDVkNVx1MDVkY1x1
MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIFx1MDVkNVx1MDVkNlx1MDVkYlx1MDVkNVx1
MDVlOCBcdTA1ZTJcdTA1ZThcdTA1ZGEgXHUwNWRlXHUwNWRlXHUwNWQ1XHUwNWU2XHUwNWUyLiBc
dTA1ZDFcdTA1ZTFcdTA1ZDVcdTA1ZTMgXHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQzIFx1MDVkMFx1
MDVkNVx1MDVlYVx1MDVkNSAobUEpIFx1MDVkNVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZGVcdTA1
ZWFcdTA1ZDcgXHUwNWRlXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4
XHUwNWU4IEIgKFYpLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAg
XSwKICAgICAgImZpbmlzaCI6IFtdCiAgICB9LAogICAgewogICAgICAiaWQiOiAicjAxLWxpbmst
Y29tcGFyZSIsCiAgICAgICJzdGFnZSI6IDQsCiAgICAgICJ0aXRsZSI6ICJcdTA1ZDRcdTA1ZTlc
dTA1ZDVcdTA1ZDVcdTA1ZDBcdTA1ZWEgXHUwNWU3XHUwNWQ5XHUwNWU5XHUwNWQ1XHUwNWU4OiBF
U1AtTk9XIC8gVURQIC8gVENQIC8gQkxFIiwKICAgICAgIndoeSI6ICJcdTA1ZDBcdTA1ZDVcdTA1
ZWFcdTA1ZDUgXHUwNWQwXHUwNWQ1XHUwNWQzXHUwNWQ5XHUwNWQ1IChBRFBDTSAxNmssIDY0IGti
cHMpIFx1MDVlMlx1MDVkYyBcdTA1ZDBcdTA1ZThcdTA1ZDFcdTA1ZTJcdTA1ZWEgXHUwNWQ0XHUw
NWU3XHUwNWQ5XHUwNWU5XHUwNWQ1XHUwNWU4XHUwNWQ5XHUwNWRkOiBcdTA1ZDBcdTA1ZDVcdTA1
ZDFcdTA1ZDNcdTA1ZGYsIFx1MDVlOFx1MDVkOVx1MDVlNlx1MDVkNVx1MDVkMywgXHUwNWQ0XHUw
NWU5XHUwNWQ0XHUwNWQ5XHUwNWQ0IFx1MDVkNVx1MDVkNlx1MDVlOFx1MDVkZCBcdTA1ZDZcdTA1
ZDQgXHUwNWRjXHUwNWU2XHUwNWQzIFx1MDVkNlx1MDVkNC4gXHUwNWQ2XHUwNWQ1IFx1MDVkNFx1
MDVkNFx1MDVkN1x1MDVkY1x1MDVkOFx1MDVkNCBcdTA1ZDRcdTA1ZGVcdTA1ZThcdTA1ZGJcdTA1
ZDZcdTA1ZDlcdTA1ZWEgXHUwNWQwXHUwNWQ5XHUwNWQ2XHUwNWQ0IFx1MDVlN1x1MDVkOVx1MDVl
OVx1MDVkNVx1MDVlOCBcdTA1ZGNcdTA1ZDFcdTA1ZDdcdTA1ZDVcdTA1ZTguIiwKICAgICAgIm1v
ZGUiOiAicG93ZXIiLAogICAgICAicmVjb3JkIjogdHJ1ZSwKICAgICAgInNldHRsZV9zIjogMTUs
CiAgICAgICJnZWFyIjogWwogICAgICAgICJcdTA1ZTFcdTA1ZTRcdTA1ZTciLAogICAgICAgICJc
dTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSAoXHUwNWQ2
XHUwNWU4XHUwNWRkKSIsCiAgICAgICAgIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1
MDVkZVx1MDVkOFx1MDVlOCBCIChcdTA1ZGVcdTA1ZWFcdTA1ZDcpIgogICAgICBdLAogICAgICAi
c2V0dXAiOiBbCiAgICAgICAgIlx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZDNcdTA1ZThcdTA1ZGEg
XHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEsIHtkb25n
bGV9IFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZDBcdTA1ZDdcdTA1ZDMsIFx1MDVkOFx1MDVkNVx1
MDVkZiBcdTA1ZTRcdTA1ZTBcdTA1ZDlcdTA1ZGVcdTA1ZDkuIgogICAgICBdLAogICAgICAicGFy
YW1zIjogewogICAgICAgICJzcmMiOiAidG9uZSIsCiAgICAgICAgInJhdGUiOiAxNjAwMCwKICAg
ICAgICAiY29kZWMiOiAiYWRwY20iLAogICAgICAgICJmcmFtZV9tcyI6IDIwLAogICAgICAgICJ0
eHB3ciI6IDE0LAogICAgICAgICJjaCI6IDYsCiAgICAgICAgImJsZV9waHkiOiAiMm0iLAogICAg
ICAgICJ3aWZpX3BzIjogIm5vbmUiCiAgICAgIH0sCiAgICAgICJzd2VlcCI6IHsKICAgICAgICAi
a2V5IjogImxpbmsiLAogICAgICAgICJ2YWx1ZXMiOiBbCiAgICAgICAgICAiZXNwbm93IiwKICAg
ICAgICAgICJ1ZHAiLAogICAgICAgICAgInRjcCIsCiAgICAgICAgICAiYmxlIgogICAgICAgIF0K
ICAgICAgfSwKICAgICAgInN0ZXBfcyI6IDIwLAogICAgICAic2lnbmFsIjogIm5vbmUiLAogICAg
ICAibWV0cmljcyI6IFsKICAgICAgICAibG9zc19wY3QiLAogICAgICAgICJkcm9wb3V0cyIsCiAg
ICAgICAgImRyb3BvdXRfbWF4X21zIiwKICAgICAgICAiaml0dGVyX21zIiwKICAgICAgICAia2Jw
cyIsCiAgICAgICAgInJ0dF9tcyIsCiAgICAgICAgInJzc2lfYXZnIgogICAgICBdLAogICAgICAi
bWFudWFsIjogWwogICAgICAgICJtQV9hdmciLAogICAgICAgICJWIiwKICAgICAgICAibm90ZXMi
CiAgICAgIF0sCiAgICAgICJwcmVwIjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1
MDVkYlx1MDVkMVx1MDVkNCBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUw
NWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoT1VUUFVUIE9GRikuIiwKICAgICAgICAgICJ3
YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1
ZGJcdTA1ZDVcdTA1ZDVcdTA1ZGYgXHUwNWQxXHUwNWUxXHUwNWU0XHUwNWU3IDMuOTAgViBcdTA1
ZDVcdTA1ZDRcdTA1ZDJcdTA1ZDFcdTA1ZGNcdTA1ZWEgXHUwNWQ2XHUwNWU4XHUwNWRkIDAuNTAg
QS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAg
ICAgICJ0ZXh0IjogIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1
MDVlOCBBOiBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVk
Y1x1MDVlOVx1MDVlN1x1MDVlMiBtQSwgXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVlOVx1MDVkN1x1
MDVkNVx1MDVlOCBcdTA1ZGNcdTA1ZTlcdTA1ZTdcdTA1ZTIgQ09NLiBcdTA1ZDdcdTA1ZDVcdTA1
ZDJcdTA1ZDQgXHUwNWUyXHUwNWRjIG1BIERDLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0Igog
ICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4
IFx1MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZTlcdTA1ZGMgXHUwNWQ0XHUwNWUxXHUwNWU0
XHUwNWU3ICgrKSBcdTA1ZDBcdTA1ZGMgXHUwNWU5XHUwNWU3XHUwNWUyIG1BIFx1MDVlOVx1MDVk
YyBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQS4iLAog
ICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0
ZXh0IjogIlx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZGUtQ09NIFx1MDVlOVx1MDVkYyBcdTA1ZGVc
dTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZDBcdTA1ZGMg
XHUwNWU0XHUwNWQzIEJBVCsgXHUwNWQxXHUwNWQyXHUwNWQxIHttaWN9LiIsCiAgICAgICAgICAi
d2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUw
NWQ3XHUwNWQ1XHUwNWQ4IFx1MDVlOVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZTlcdTA1ZGMgXHUw
NWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChcdTIyMTIpIFx1MDVkMFx1MDVkYyBcdTA1ZTRcdTA1ZDMg
QkFUXHUyMjEyIFx1MDVkMVx1MDVkMlx1MDVkMSB7bWljfS4iLAogICAgICAgICAgIndhaXQiOiAi
bmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkZVx1MDVk
NVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCOiBcdTA1ZDdcdTA1ZDVcdTA1
ZDJcdTA1ZDQgXHUwNWUyXHUwNWRjIFYgREMuIFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1
ZDNcdTA1ZDVcdTA1ZGQgXHUwNWUyXHUwNWRjIEJBVCssIFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1
ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWUyXHUwNWRjIEJBVFx1MjIxMiBcdTA1ZTlcdTA1ZGMg
e21pY30uIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAg
ICAgICAgICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWRiXHUw
NWQxXHUwNWRjIFx1MDVkNFx1MDVkN1x1MDVlYVx1MDVkNVx1MDVkYSBcdTA1ZGVcdTA1ZDdcdTA1
ZDFcdTA1ZTggXHUwNWQwXHUwNWVhIHttaWN9IFx1MDVkYy1CQi4iLAogICAgICAgICAgIndhaXQi
OiAibmV4dCIsCiAgICAgICAgICAiY2FibGUiOiAiY3V0IgogICAgICAgIH0sCiAgICAgICAgewog
ICAgICAgICAgInRleHQiOiAiXHUwNWQwXHUwNWRkIFx1MDVkYlx1MDVkMVx1MDVkYyBVU0IgXHUw
NWRlXHUwNWQ3XHUwNWQ1XHUwNWQxXHUwNWU4IFx1MDVkYy17bWljfSwgXHUwNWUwXHUwNWVhXHUw
NWU3IFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNS4iLAogICAgICAgICAgIndhaXQiOiAibWljX3Vz
Yl9vZmYiLAogICAgICAgICAgImNhYmxlIjogInJlZ3VsYXIiCiAgICAgICAgfSwKICAgICAgICB7
CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZDNcdTA1ZGNcdTA1ZTcgXHUwNWQwXHUwNWVh
IFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcg
KE9VVFBVVCBPTikuIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1
MDVlOCBCIFx1MDVlNlx1MDVlOFx1MDVkOVx1MDVkYSBcdTA1ZGNcdTA1ZDRcdTA1ZThcdTA1ZDBc
dTA1ZDVcdTA1ZWEgMy44NSBcdTA1ZTJcdTA1ZDMgMy45NSBWLiIsCiAgICAgICAgICAid2FpdCI6
ICJtaWNfdXNiX29uIiwKICAgICAgICAgICJjYWJsZSI6ICJjdXQiCiAgICAgICAgfSwKICAgICAg
ICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZDNcdTA1ZGNcdTA1ZTcgXHUwNWQwXHUw
NWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1
ZTcgKE9VVFBVVCBPTikuIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVk
OFx1MDVlOCBCIFx1MDVlNlx1MDVlOFx1MDVkOVx1MDVkYSBcdTA1ZGNcdTA1ZDRcdTA1ZThcdTA1
ZDBcdTA1ZDVcdTA1ZWEgMy44NSBcdTA1ZTJcdTA1ZDMgMy45NSBWLiIsCiAgICAgICAgICAid2Fp
dCI6ICJuZXh0IiwKICAgICAgICAgICJjYWJsZSI6ICJyZWd1bGFyIgogICAgICAgIH0sCiAgICAg
ICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWUwXHUwNWQ3IFx1MDVkMFx1MDVlYSB7
bWljfSAxIFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZGUte2RvbmdsZX0sIFx1MDVlOVx1MDVlMFx1
MDVkOVx1MDVkNFx1MDVkZCBcdTA1ZTJcdTA1ZGMgXHUwNWQ0XHUwNWU5XHUwNWQ1XHUwNWRjXHUw
NWQ3XHUwNWRmLCBcdTA1ZDFcdTA1ZGNcdTA1ZDkgXHUwNWQ3XHUwNWU0XHUwNWU2XHUwNWQ5XHUw
NWRkIFx1MDVkMVx1MDVkOVx1MDVlMFx1MDVkOVx1MDVkNFx1MDVkZC4iLAogICAgICAgICAgIndh
aXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJlYWNoIjogWwogICAgICAgIHsK
ICAgICAgICAgICJ0ZXh0IjogIlx1MDVkMVx1MDVkNlx1MDVkZVx1MDVkZiBcdTA1ZDRcdTA1ZDRc
dTA1ZTdcdTA1ZGNcdTA1ZDhcdTA1ZDQgXHUwNWQ0XHUwNWUxXHUwNWVhXHUwNWRiXHUwNWRjIFx1
MDVlMlx1MDVkYyBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1
ZTggQSBcdTA1ZDVcdTA1ZDZcdTA1ZGJcdTA1ZDVcdTA1ZTggXHUwNWUyXHUwNWU4XHUwNWRhIFx1
MDVkZVx1MDVkZVx1MDVkNVx1MDVlNlx1MDVlMi4gXHUwNWQxXHUwNWUxXHUwNWQ1XHUwNWUzIFx1
MDVkNFx1MDVlN1x1MDVkY1x1MDVkMyBcdTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDUgKG1BKSBcdTA1
ZDVcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWRlXHUwNWVhXHUwNWQ3IFx1MDVkZVx1MDVkZVx1MDVk
NVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIChWKS4iLAogICAgICAgICAg
IndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJmaW5pc2giOiBbXQogICAg
fSwKICAgIHsKICAgICAgImlkIjogInIwMi1saW5rLXBjbTE2LWxvYWQiLAogICAgICAic3RhZ2Ui
OiA0LAogICAgICAidGl0bGUiOiAiXHUwNWU3XHUwNWQ5XHUwNWU5XHUwNWQ1XHUwNWU4XHUwNWQ5
XHUwNWRkIFx1MDVlYVx1MDVkN1x1MDVlYSBcdTA1ZTJcdTA1ZDVcdTA1ZGVcdTA1ZTE6IHBjbTE2
IDE2ayAoMjU2IGticHMpIiwKICAgICAgIndoeSI6ICJcdTA1ZTRcdTA1ZDkgNCBcdTA1ZTBcdTA1
ZWFcdTA1ZDVcdTA1ZTBcdTA1ZDlcdTA1ZGQgXHUwNWRlLXIwMS4gXHUwNWRlXHUwNWU4XHUwNWQw
XHUwNWQ0IFx1MDVkMFx1MDVkOVx1MDVkNlx1MDVkNCBcdTA1ZTdcdTA1ZDlcdTA1ZTlcdTA1ZDVc
dTA1ZTggXHUwNWUwXHUwNWU5XHUwNWQxXHUwNWU4IFx1MDVlOFx1MDVkMFx1MDVlOVx1MDVkNVx1
MDVkZiBcdTA1ZGJcdTA1ZTlcdTA1ZTdcdTA1ZTZcdTA1ZDEgXHUwNWQ0XHUwNWUwXHUwNWVhXHUw
NWQ1XHUwNWUwXHUwNWQ5XHUwNWRkIFx1MDVlMlx1MDVkNVx1MDVkY1x1MDVkNC4iLAogICAgICAi
bW9kZSI6ICJwb3dlciIsCiAgICAgICJyZWNvcmQiOiB0cnVlLAogICAgICAic2V0dGxlX3MiOiAx
NSwKICAgICAgImdlYXIiOiBbCiAgICAgICAgIlx1MDVlMVx1MDVlNFx1MDVlNyIsCiAgICAgICAg
Ilx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIChcdTA1
ZDZcdTA1ZThcdTA1ZGQpIiwKICAgICAgICAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5
XHUwNWRlXHUwNWQ4XHUwNWU4IEIgKFx1MDVkZVx1MDVlYVx1MDVkNykiCiAgICAgIF0sCiAgICAg
ICJzZXR1cCI6IFsKICAgICAgICAiXHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVkM1x1MDVlOFx1MDVk
YSBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSwge2Rv
bmdsZX0gXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkMFx1MDVkN1x1MDVkMywgXHUwNWQ4XHUwNWQ1
XHUwNWRmIFx1MDVlNFx1MDVlMFx1MDVkOVx1MDVkZVx1MDVkOS4iCiAgICAgIF0sCiAgICAgICJw
YXJhbXMiOiB7CiAgICAgICAgInNyYyI6ICJ0b25lIiwKICAgICAgICAicmF0ZSI6IDE2MDAwLAog
ICAgICAgICJjb2RlYyI6ICJwY20xNiIsCiAgICAgICAgImZyYW1lX21zIjogMjAsCiAgICAgICAg
InR4cHdyIjogMTQsCiAgICAgICAgImNoIjogNiwKICAgICAgICAiYmxlX3BoeSI6ICIybSIsCiAg
ICAgICAgIndpZmlfcHMiOiAibm9uZSIKICAgICAgfSwKICAgICAgInN3ZWVwIjogewogICAgICAg
ICJrZXkiOiAibGluayIsCiAgICAgICAgInZhbHVlcyI6IFsKICAgICAgICAgICJlc3Bub3ciLAog
ICAgICAgICAgInVkcCIsCiAgICAgICAgICAidGNwIiwKICAgICAgICAgICJibGUiCiAgICAgICAg
XQogICAgICB9LAogICAgICAic3RlcF9zIjogMjAsCiAgICAgICJzaWduYWwiOiAibm9uZSIsCiAg
ICAgICJtZXRyaWNzIjogWwogICAgICAgICJsb3NzX3BjdCIsCiAgICAgICAgImRyb3BvdXRzIiwK
ICAgICAgICAiZHJvcG91dF9tYXhfbXMiLAogICAgICAgICJqaXR0ZXJfbXMiLAogICAgICAgICJr
YnBzIiwKICAgICAgICAicnR0X21zIgogICAgICBdLAogICAgICAibWFudWFsIjogWwogICAgICAg
ICJtQV9hdmciLAogICAgICAgICJWIiwKICAgICAgICAibm90ZXMiCiAgICAgIF0sCiAgICAgICJw
cmVwIjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkYlx1MDVkMVx1MDVkNCBc
dTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1
MDVlNFx1MDVlNyAoT1VUUFVUIE9GRikuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAg
ICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGJcdTA1ZDVcdTA1ZDVcdTA1
ZGYgXHUwNWQxXHUwNWUxXHUwNWU0XHUwNWU3IDMuOTAgViBcdTA1ZDVcdTA1ZDRcdTA1ZDJcdTA1
ZDFcdTA1ZGNcdTA1ZWEgXHUwNWQ2XHUwNWU4XHUwNWRkIDAuNTAgQS4iLAogICAgICAgICAgIndh
aXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVk
ZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBOiBcdTA1ZDdcdTA1
ZDVcdTA1ZDggXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVkY1x1MDVlOVx1MDVlN1x1MDVl
MiBtQSwgXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVlOVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZGNc
dTA1ZTlcdTA1ZTdcdTA1ZTIgQ09NLiBcdTA1ZDdcdTA1ZDVcdTA1ZDJcdTA1ZDQgXHUwNWUyXHUw
NWRjIG1BIERDLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAg
ewogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkMFx1MDVkM1x1MDVk
NVx1MDVkZCBcdTA1ZTlcdTA1ZGMgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3ICgrKSBcdTA1ZDBc
dTA1ZGMgXHUwNWU5XHUwNWU3XHUwNWUyIG1BIFx1MDVlOVx1MDVkYyBcdTA1ZGVcdTA1ZDVcdTA1
ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQS4iLAogICAgICAgICAgIndhaXQiOiAi
bmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVk
NVx1MDVkOCBcdTA1ZGUtQ09NIFx1MDVlOVx1MDVkYyBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhc
dTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZDBcdTA1ZGMgXHUwNWU0XHUwNWQzIEJBVCsg
XHUwNWQxXHUwNWQyXHUwNWQxIHttaWN9LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAg
ICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1
MDVlOVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZTlcdTA1ZGMgXHUwNWQ0XHUwNWUxXHUwNWU0XHUw
NWU3IChcdTIyMTIpIFx1MDVkMFx1MDVkYyBcdTA1ZTRcdTA1ZDMgQkFUXHUyMjEyIFx1MDVkMVx1
MDVkMlx1MDVkMSB7bWljfS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAog
ICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVk
OVx1MDVkZVx1MDVkOFx1MDVlOCBCOiBcdTA1ZDdcdTA1ZDVcdTA1ZDJcdTA1ZDQgXHUwNWUyXHUw
NWRjIFYgREMuIFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUw
NWUyXHUwNWRjIEJBVCssIFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1
ZTggXHUwNWUyXHUwNWRjIEJBVFx1MjIxMiBcdTA1ZTlcdTA1ZGMge21pY30uIiwKICAgICAgICAg
ICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJc
dTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWRiXHUwNWQxXHUwNWRjIFx1MDVkNFx1
MDVkN1x1MDVlYVx1MDVkNVx1MDVkYSBcdTA1ZGVcdTA1ZDdcdTA1ZDFcdTA1ZTggXHUwNWQwXHUw
NWVhIHttaWN9IFx1MDVkYy1CQi4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIsCiAgICAgICAg
ICAiY2FibGUiOiAiY3V0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAi
XHUwNWQwXHUwNWRkIFx1MDVkYlx1MDVkMVx1MDVkYyBVU0IgXHUwNWRlXHUwNWQ3XHUwNWQ1XHUw
NWQxXHUwNWU4IFx1MDVkYy17bWljfSwgXHUwNWUwXHUwNWVhXHUwNWU3IFx1MDVkMFx1MDVkNVx1
MDVlYVx1MDVkNS4iLAogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vZmYiLAogICAgICAgICAg
ImNhYmxlIjogInJlZ3VsYXIiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6
ICJcdTA1ZDRcdTA1ZDNcdTA1ZGNcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVk
OVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBPTikuIFx1MDVk
ZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIFx1MDVlNlx1MDVl
OFx1MDVkOVx1MDVkYSBcdTA1ZGNcdTA1ZDRcdTA1ZThcdTA1ZDBcdTA1ZDVcdTA1ZWEgMy44NSBc
dTA1ZTJcdTA1ZDMgMy45NSBWLiIsCiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29uIiwKICAg
ICAgICAgICJjYWJsZSI6ICJjdXQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4
dCI6ICJcdTA1ZDRcdTA1ZDNcdTA1ZGNcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1
MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBPTikuIFx1
MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIFx1MDVlNlx1
MDVlOFx1MDVkOVx1MDVkYSBcdTA1ZGNcdTA1ZDRcdTA1ZThcdTA1ZDBcdTA1ZDVcdTA1ZWEgMy44
NSBcdTA1ZTJcdTA1ZDMgMy45NSBWLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IiwKICAgICAg
ICAgICJjYWJsZSI6ICJyZWd1bGFyIgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRl
eHQiOiAiXHUwNWQ0XHUwNWUwXHUwNWQ3IFx1MDVkMFx1MDVlYSB7bWljfSAxIFx1MDVkZVx1MDVk
OFx1MDVlOCBcdTA1ZGUte2RvbmdsZX0sIFx1MDVlOVx1MDVlMFx1MDVkOVx1MDVkNFx1MDVkZCBc
dTA1ZTJcdTA1ZGMgXHUwNWQ0XHUwNWU5XHUwNWQ1XHUwNWRjXHUwNWQ3XHUwNWRmLCBcdTA1ZDFc
dTA1ZGNcdTA1ZDkgXHUwNWQ3XHUwNWU0XHUwNWU2XHUwNWQ5XHUwNWRkIFx1MDVkMVx1MDVkOVx1
MDVlMFx1MDVkOVx1MDVkNFx1MDVkZC4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAg
ICB9CiAgICAgIF0sCiAgICAgICJlYWNoIjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0Ijog
Ilx1MDVkMVx1MDVkNlx1MDVkZVx1MDVkZiBcdTA1ZDRcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDhc
dTA1ZDQgXHUwNWQ0XHUwNWUxXHUwNWVhXHUwNWRiXHUwNWRjIFx1MDVlMlx1MDVkYyBcdTA1ZGVc
dTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZDVcdTA1ZDZc
dTA1ZGJcdTA1ZDVcdTA1ZTggXHUwNWUyXHUwNWU4XHUwNWRhIFx1MDVkZVx1MDVkZVx1MDVkNVx1
MDVlNlx1MDVlMi4gXHUwNWQxXHUwNWUxXHUwNWQ1XHUwNWUzIFx1MDVkNFx1MDVlN1x1MDVkY1x1
MDVkMyBcdTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDUgKG1BKSBcdTA1ZDVcdTA1ZDBcdTA1ZWEgXHUw
NWQ0XHUwNWRlXHUwNWVhXHUwNWQ3IFx1MDVkZVx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVk
OVx1MDVkZVx1MDVkOFx1MDVlOCBCIChWKS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAg
ICAgICB9CiAgICAgIF0sCiAgICAgICJmaW5pc2giOiBbXQogICAgfSwKICAgIHsKICAgICAgImlk
IjogInIwMy1ibGUtcGh5IiwKICAgICAgInN0YWdlIjogNCwKICAgICAgInRpdGxlIjogIkJMRTog
UEhZIDFNIFx1MDVkZVx1MDVkNVx1MDVkYyAyTSAoNSBcdTA1ZGVcdTA1ZDhcdTA1ZTgpIiwKICAg
ICAgIndoeSI6ICIyTSBcdTA1ZTlcdTA1ZDVcdTA1ZGNcdTA1ZDcgXHUwNWRlXHUwNWQ0XHUwNWU4
IFx1MDVkOVx1MDVkNVx1MDVlYVx1MDVlOCBcdTA1ZDVcdTA1ZDdcdTA1ZDVcdTA1ZTFcdTA1ZGEg
XHUwNWQ2XHUwNWU4XHUwNWRkLCAxTSBcdTA1ZDdcdTA1ZTFcdTA1ZDlcdTA1ZGYgXHUwNWQ5XHUw
NWQ1XHUwNWVhXHUwNWU4IFx1MDVkMVx1MDVkZVx1MDVlOFx1MDVkN1x1MDVlNy4gXHUwNWU3XHUw
NWQ1XHUwNWQxXHUwNWUyIFx1MDVkMFx1MDVkOVx1MDVkNlx1MDVkNCBQSFkgXHUwNWRjXHUwNWQx
XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVkMFx1MDVkZCBcdTA1ZDRcdTA1ZDVcdTA1ZGNcdTA1ZGJc
dTA1ZDlcdTA1ZGQgXHUwNWUyXHUwNWRjIEJMRS4iLAogICAgICAibW9kZSI6ICJyYWRpbyIsCiAg
ICAgICJyZWNvcmQiOiB0cnVlLAogICAgICAic2V0dGxlX3MiOiAxMCwKICAgICAgImdlYXIiOiBb
CiAgICAgICAgIlx1MDVlMVx1MDVlNFx1MDVlNyIsCiAgICAgICAgIlx1MDVkZVx1MDVkNVx1MDVk
Y1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIChcdTA1ZDZcdTA1ZThcdTA1ZGQpIiwK
ICAgICAgICAiXHUwNWUxXHUwNWU4XHUwNWQ4IFx1MDVkZVx1MDVkM1x1MDVkOVx1MDVkM1x1MDVk
NCIKICAgICAgXSwKICAgICAgInNldHVwIjogWwogICAgICAgICJ7bWljfSBcdTA1ZTJcdTA1ZGMg
XHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVlMlx1MDVkZCBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhc
dTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSwgNSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWRlLXtk
b25nbGV9LCBcdTA1ZDFcdTA1ZGNcdTA1ZDkgVVNCLiIKICAgICAgXSwKICAgICAgInBhcmFtcyI6
IHsKICAgICAgICAibGluayI6ICJibGUiLAogICAgICAgICJzcmMiOiAidG9uZSIsCiAgICAgICAg
InJhdGUiOiAxNjAwMCwKICAgICAgICAiY29kZWMiOiAiYWRwY20iLAogICAgICAgICJmcmFtZV9t
cyI6IDIwLAogICAgICAgICJ0eHB3ciI6IDE0CiAgICAgIH0sCiAgICAgICJzd2VlcCI6IHsKICAg
ICAgICAia2V5IjogImJsZV9waHkiLAogICAgICAgICJ2YWx1ZXMiOiBbCiAgICAgICAgICAiMW0i
LAogICAgICAgICAgIjJtIgogICAgICAgIF0KICAgICAgfSwKICAgICAgInN0ZXBfcyI6IDIwLAog
ICAgICAic2lnbmFsIjogIm5vbmUiLAogICAgICAibWV0cmljcyI6IFsKICAgICAgICAibG9zc19w
Y3QiLAogICAgICAgICJkcm9wb3V0cyIsCiAgICAgICAgImppdHRlcl9tcyIsCiAgICAgICAgImti
cHMiLAogICAgICAgICJyc3NpX2F2ZyIsCiAgICAgICAgInJzc2lfbWluIgogICAgICBdLAogICAg
ICAibWFudWFsIjogWwogICAgICAgICJtQV9hdmciLAogICAgICAgICJkaXN0YW5jZV9tIiwKICAg
ICAgICAibm90ZXMiCiAgICAgIF0sCiAgICAgICJwcmVwIjogWwogICAgICAgIHsKICAgICAgICAg
ICJ0ZXh0IjogIlx1MDVlMFx1MDVlYVx1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWRiXHUwNWQxXHUw
NWRjIFx1MDVkNC1VU0IgXHUwNWRlLXttaWN9LiIsCiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNi
X29mZiIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkYlx1MDVk
MVx1MDVkNCBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVk
NFx1MDVlMVx1MDVlNFx1MDVlNyAoT1VUUFVUIE9GRikuIiwKICAgICAgICAgICJ3YWl0IjogIm5l
eHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGJcdTA1ZDVc
dTA1ZDVcdTA1ZGYgXHUwNWQxXHUwNWUxXHUwNWU0XHUwNWU3IDMuOTAgViBcdTA1ZDVcdTA1ZDRc
dTA1ZDJcdTA1ZDFcdTA1ZGNcdTA1ZWEgXHUwNWQ2XHUwNWU4XHUwNWRkIDAuNTAgQS4iLAogICAg
ICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0
IjogIlx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWU5XHUw
NWRjIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoKykgXHUwNWQwXHUwNWRjIEJBVCsgXHUwNWQx
XHUwNWQyXHUwNWQxIHttaWN9LiBcdTA1ZDBcdTA1ZGQgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4
XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgXHUwNWUyXHUwNWQzXHUwNWQ5XHUwNWQ5XHUwNWRm
IFx1MDVkMVx1MDVkOFx1MDVkNVx1MDVlOCwgXHUwNWQ0XHUwNWU5XHUwNWQwXHUwNWU4IFx1MDVk
MFx1MDVkNVx1MDVlYVx1MDVkNS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9
LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZTlc
dTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWU5XHUwNWRjIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAo
XHUyMjEyKSBcdTA1ZDBcdTA1ZGMgXHUwNWU0XHUwNWQzIEJBVFx1MjIxMiBcdTA1ZDFcdTA1ZDJc
dTA1ZDEge21pY30uIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAg
ICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZTBcdTA1ZDcgXHUwNWQwXHUwNWVhIHtt
aWN9IDUgXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkZS17ZG9uZ2xlfSwgXHUwNWU5XHUwNWUwXHUw
NWQ5XHUwNWQ0XHUwNWRkIFx1MDVkMVx1MDVkMlx1MDVkNVx1MDVkMVx1MDVkNCBcdTA1ZTlcdTA1
ZDVcdTA1ZGNcdTA1ZDdcdTA1ZGYsIFx1MDVlN1x1MDVkNSBcdTA1ZThcdTA1ZDBcdTA1ZDlcdTA1
ZDlcdTA1ZDQgXHUwNWQxXHUwNWQ5XHUwNWUwXHUwNWQ5XHUwNWQ0XHUwNWRkLiIsCiAgICAgICAg
ICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAi
XHUwNWQ0XHUwNWQzXHUwNWRjXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlc
dTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3LiBcdTA1ZDRcdTA1ZGVcdTA1ZDdc
dTA1ZTlcdTA1ZDEgXHUwNWRlXHUwNWQ3XHUwNWRiXHUwNWQ0IFx1MDVlOS17ZG9uZ2xlfSBcdTA1
ZDlcdTA1ZTlcdTA1ZGVcdTA1ZTIgXHUwNWQwXHUwNWVhIHttaWN9LiIsCiAgICAgICAgICAid2Fp
dCI6ICJtaWNfbGluayIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJlYWNoIjogWwogICAgICAg
IHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkMVx1MDVkNlx1MDVkZVx1MDVkZiBcdTA1ZDRcdTA1
ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDhcdTA1ZDQgXHUwNWU3XHUwNWU4XHUwNWQwIFx1MDVkMFx1MDVl
YSBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1
ZDVcdTA1ZDZcdTA1ZGJcdTA1ZDVcdTA1ZTggXHUwNWRlXHUwNWRlXHUwNWQ1XHUwNWU2XHUwNWUy
LiBcdTA1ZDFcdTA1ZTFcdTA1ZDVcdTA1ZTMgXHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQzIG1BIFx1
MDVkNS01IFx1MDVkMVx1MDVkZVx1MDVlOFx1MDVkN1x1MDVlNy4iLAogICAgICAgICAgIndhaXQi
OiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJmaW5pc2giOiBbXQogICAgfSwKICAg
IHsKICAgICAgImlkIjogInIwNC13aWZpLXBvd2Vyc2F2ZSIsCiAgICAgICJzdGFnZSI6IDQsCiAg
ICAgICJ0aXRsZSI6ICJcdTA1ZDdcdTA1ZDlcdTA1ZTFcdTA1ZGJcdTA1ZDVcdTA1ZGYgXHUwNWQ3
XHUwNWU5XHUwNWRlXHUwNWRjIFx1MDVlOVx1MDVkYyBXaUZpOiBub25lIC8gbWluIC8gbWF4IiwK
ICAgICAgIndoeSI6ICJQb3dlci1zYXZlIFx1MDVkN1x1MDVkNVx1MDVlMVx1MDVkYSBcdTA1ZDZc
dTA1ZThcdTA1ZGQgXHUwNWQwXHUwNWQxXHUwNWRjIFx1MDVkZVx1MDVlMlx1MDVkYlx1MDVkMSBc
dTA1ZDdcdTA1ZDFcdTA1ZDlcdTA1ZGNcdTA1ZDVcdTA1ZWEuIFx1MDVkZVx1MDVkNVx1MDVkM1x1
MDVkMyBcdTA1ZGJcdTA1ZGVcdTA1ZDQgXHUwNWQ3XHUwNWQ1XHUwNWUxXHUwNWRiXHUwNWQ5XHUw
NWRkIFx1MDVkNVx1MDVkZVx1MDVkNCBcdTA1ZDZcdTA1ZDQgXHUwNWUyXHUwNWQ1XHUwNWU5XHUw
NWQ0IFx1MDVkY1x1MDVlOFx1MDVkOVx1MDVlNlx1MDVkNVx1MDVkMyBcdTA1ZDVcdTA1ZGNcdTA1
ZDBcdTA1ZDVcdTA1ZDFcdTA1ZDNcdTA1ZGYgXHUwNWQxXHUwNWU5XHUwNWQ5XHUwNWQzXHUwNWQ1
XHUwNWU4IFx1MDVlOFx1MDVlNlx1MDVkOVx1MDVlMyBcdTA1ZDEtVURQLiIsCiAgICAgICJtb2Rl
IjogInBvd2VyIiwKICAgICAgInJlY29yZCI6IHRydWUsCiAgICAgICJzZXR0bGVfcyI6IDE1LAog
ICAgICAiZ2VhciI6IFsKICAgICAgICAiXHUwNWUxXHUwNWU0XHUwNWU3IiwKICAgICAgICAiXHUw
NWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgKFx1MDVkNlx1
MDVlOFx1MDVkZCkiLAogICAgICAgICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1
ZGVcdTA1ZDhcdTA1ZTggQiAoXHUwNWRlXHUwNWVhXHUwNWQ3KSIKICAgICAgXSwKICAgICAgInNl
dHVwIjogWwogICAgICAgICJcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUwNWQzXHUwNWU4XHUwNWRhIFx1
MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBLCB7ZG9uZ2xl
fSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWQwXHUwNWQ3XHUwNWQzLCBVRFAuIgogICAgICBdLAog
ICAgICAicGFyYW1zIjogewogICAgICAgICJsaW5rIjogInVkcCIsCiAgICAgICAgInNyYyI6ICJ0
b25lIiwKICAgICAgICAicmF0ZSI6IDE2MDAwLAogICAgICAgICJjb2RlYyI6ICJhZHBjbSIsCiAg
ICAgICAgImZyYW1lX21zIjogMjAsCiAgICAgICAgInR4cHdyIjogMTQsCiAgICAgICAgImNoIjog
NgogICAgICB9LAogICAgICAic3dlZXAiOiB7CiAgICAgICAgImtleSI6ICJ3aWZpX3BzIiwKICAg
ICAgICAidmFsdWVzIjogWwogICAgICAgICAgIm5vbmUiLAogICAgICAgICAgIm1pbiIsCiAgICAg
ICAgICAibWF4IgogICAgICAgIF0KICAgICAgfSwKICAgICAgInN0ZXBfcyI6IDIwLAogICAgICAi
c2lnbmFsIjogIm5vbmUiLAogICAgICAibWV0cmljcyI6IFsKICAgICAgICAibG9zc19wY3QiLAog
ICAgICAgICJqaXR0ZXJfbXMiLAogICAgICAgICJkcm9wb3V0cyIsCiAgICAgICAgImRyb3BvdXRf
bWF4X21zIiwKICAgICAgICAicnR0X21zIiwKICAgICAgICAia2JwcyIKICAgICAgXSwKICAgICAg
Im1hbnVhbCI6IFsKICAgICAgICAibUFfYXZnIiwKICAgICAgICAiViIsCiAgICAgICAgIm5vdGVz
IgogICAgICBdLAogICAgICAicHJlcCI6IFsKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJc
dTA1ZGJcdTA1ZDFcdTA1ZDQgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1
MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBPRkYpLiIsCiAgICAgICAgICAi
d2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUw
NWRiXHUwNWQ1XHUwNWQ1XHUwNWRmIFx1MDVkMVx1MDVlMVx1MDVlNFx1MDVlNyAzLjkwIFYgXHUw
NWQ1XHUwNWQ0XHUwNWQyXHUwNWQxXHUwNWRjXHUwNWVhIFx1MDVkNlx1MDVlOFx1MDVkZCAwLjUw
IEEuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAg
ICAgICAidGV4dCI6ICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhc
dTA1ZTggQTogXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1
ZGNcdTA1ZTlcdTA1ZTdcdTA1ZTIgbUEsIFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZTlcdTA1ZDdc
dTA1ZDVcdTA1ZTggXHUwNWRjXHUwNWU5XHUwNWU3XHUwNWUyIENPTS4gXHUwNWQ3XHUwNWQ1XHUw
NWQyXHUwNWQ0IFx1MDVlMlx1MDVkYyBtQSBEQy4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIK
ICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkNVx1MDVk
OCBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWU5XHUwNWRjIFx1MDVkNFx1MDVlMVx1MDVl
NFx1MDVlNyAoKykgXHUwNWQwXHUwNWRjIFx1MDVlOVx1MDVlN1x1MDVlMiBtQSBcdTA1ZTlcdTA1
ZGMgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEuIiwK
ICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAi
dGV4dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWRlLUNPTSBcdTA1ZTlcdTA1ZGMgXHUwNWRl
XHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgXHUwNWQwXHUwNWRj
IFx1MDVlNFx1MDVkMyBCQVQrIFx1MDVkMVx1MDVkMlx1MDVkMSB7bWljfS4iLAogICAgICAgICAg
IndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1
MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWU5XHUwNWRjIFx1
MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoXHUyMjEyKSBcdTA1ZDBcdTA1ZGMgXHUwNWU0XHUwNWQz
IEJBVFx1MjIxMiBcdTA1ZDFcdTA1ZDJcdTA1ZDEge21pY30uIiwKICAgICAgICAgICJ3YWl0Ijog
Im5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGVcdTA1
ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQjogXHUwNWQ3XHUwNWQ1XHUw
NWQyXHUwNWQ0IFx1MDVlMlx1MDVkYyBWIERDLiBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQwXHUw
NWQzXHUwNWQ1XHUwNWRkIFx1MDVlMlx1MDVkYyBCQVQrLCBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUw
NWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVlMlx1MDVkYyBCQVRcdTIyMTIgXHUwNWU5XHUwNWRj
IHttaWN9LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewog
ICAgICAgICAgInRleHQiOiAiXHUwNWQ1XHUwNWQzXHUwNWQwIFx1MDVlOVx1MDVkNFx1MDVkYlx1
MDVkMVx1MDVkYyBcdTA1ZDRcdTA1ZDdcdTA1ZWFcdTA1ZDVcdTA1ZGEgXHUwNWRlXHUwNWQ3XHUw
NWQxXHUwNWU4IFx1MDVkMFx1MDVlYSB7bWljfSBcdTA1ZGMtQkIuIiwKICAgICAgICAgICJ3YWl0
IjogIm5leHQiLAogICAgICAgICAgImNhYmxlIjogImN1dCIKICAgICAgICB9LAogICAgICAgIHsK
ICAgICAgICAgICJ0ZXh0IjogIlx1MDVkMFx1MDVkZCBcdTA1ZGJcdTA1ZDFcdTA1ZGMgVVNCIFx1
MDVkZVx1MDVkN1x1MDVkNVx1MDVkMVx1MDVlOCBcdTA1ZGMte21pY30sIFx1MDVlMFx1MDVlYVx1
MDVlNyBcdTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDUuIiwKICAgICAgICAgICJ3YWl0IjogIm1pY191
c2Jfb2ZmIiwKICAgICAgICAgICJjYWJsZSI6ICJyZWd1bGFyIgogICAgICAgIH0sCiAgICAgICAg
ewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWQzXHUwNWRjXHUwNWU3IFx1MDVkMFx1MDVl
YSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3
IChPVVRQVVQgT04pLiBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhc
dTA1ZTggQiBcdTA1ZTZcdTA1ZThcdTA1ZDlcdTA1ZGEgXHUwNWRjXHUwNWQ0XHUwNWU4XHUwNWQw
XHUwNWQ1XHUwNWVhIDMuODUgXHUwNWUyXHUwNWQzIDMuOTUgVi4iLAogICAgICAgICAgIndhaXQi
OiAibWljX3VzYl9vbiIsCiAgICAgICAgICAiY2FibGUiOiAiY3V0IgogICAgICAgIH0sCiAgICAg
ICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWQzXHUwNWRjXHUwNWU3IFx1MDVkMFx1
MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUw
NWU3IChPVVRQVVQgT04pLiBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1
ZDhcdTA1ZTggQiBcdTA1ZTZcdTA1ZThcdTA1ZDlcdTA1ZGEgXHUwNWRjXHUwNWQ0XHUwNWU4XHUw
NWQwXHUwNWQ1XHUwNWVhIDMuODUgXHUwNWUyXHUwNWQzIDMuOTUgVi4iLAogICAgICAgICAgIndh
aXQiOiAibmV4dCIsCiAgICAgICAgICAiY2FibGUiOiAicmVndWxhciIKICAgICAgICB9LAogICAg
ICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVlMFx1MDVkNyBcdTA1ZDBcdTA1ZWEg
e21pY30gMSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWRlLXtkb25nbGV9LCBcdTA1ZTlcdTA1ZTBc
dTA1ZDlcdTA1ZDRcdTA1ZGQgXHUwNWUyXHUwNWRjIFx1MDVkNFx1MDVlOVx1MDVkNVx1MDVkY1x1
MDVkN1x1MDVkZiwgXHUwNWQxXHUwNWRjXHUwNWQ5IFx1MDVkN1x1MDVlNFx1MDVlNlx1MDVkOVx1
MDVkZCBcdTA1ZDFcdTA1ZDlcdTA1ZTBcdTA1ZDlcdTA1ZDRcdTA1ZGQuIiwKICAgICAgICAgICJ3
YWl0IjogIm5leHQiCiAgICAgICAgfQogICAgICBdLAogICAgICAiZWFjaCI6IFsKICAgICAgICB7
CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZDZcdTA1ZThcdTA1ZGQgXHUwNWRiXHUwNWQw
XHUwNWRmIFx1MDVlN1x1MDVkNVx1MDVlNFx1MDVlNlx1MDVlMFx1MDVkOS4gXHUwNWQxXHUwNWQ2
XHUwNWRlXHUwNWRmIFx1MDVkNFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkOFx1MDVkNCBcdTA1ZDRc
dTA1ZTFcdTA1ZWFcdTA1ZGJcdTA1ZGMgXHUwNWUyXHUwNWRjIFx1MDVkZVx1MDVkNVx1MDVkY1x1
MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIDE1IFx1MDVlOVx1MDVlMFx1MDVkOVx1MDVk
NVx1MDVlYSBcdTA1ZDVcdTA1ZDRcdTA1ZTJcdTA1ZThcdTA1ZGEgXHUwNWRlXHUwNWRlXHUwNWQ1
XHUwNWU2XHUwNWUyLiBcdTA1ZDFcdTA1ZTFcdTA1ZDVcdTA1ZTMgXHUwNWQ0XHUwNWU3XHUwNWRj
XHUwNWQzIG1BIFx1MDVkNS1WLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0K
ICAgICAgXSwKICAgICAgImZpbmlzaCI6IFtdCiAgICB9LAogICAgewogICAgICAiaWQiOiAicjA1
LWNoYW5uZWwiLAogICAgICAic3RhZ2UiOiA0LAogICAgICAidGl0bGUiOiAiXHUwNWUyXHUwNWU4
XHUwNWQ1XHUwNWU1OiAxIC8gNiAvIDExIiwKICAgICAgIndoeSI6ICJcdTA1ZThcdTA1ZTlcdTA1
ZWFcdTA1ZDVcdTA1ZWEgV2lGaSBcdTA1ZTlcdTA1ZGMgXHUwNWU5XHUwNWRiXHUwNWUwXHUwNWQ5
XHUwNWRkIFx1MDVkOVx1MDVkNVx1MDVlOVx1MDVkMVx1MDVkNVx1MDVlYSBcdTA1ZDFcdTA1ZTJc
dTA1ZThcdTA1ZDVcdTA1ZTZcdTA1ZDlcdTA1ZGQgXHUwNWRlXHUwNWUxXHUwNWQ1XHUwNWQ5XHUw
NWRlXHUwNWQ5XHUwNWRkLiBcdTA1ZGVcdTA1ZThcdTA1ZDBcdTA1ZDQgXHUwNWRiXHUwNWRlXHUw
NWQ0IFx1MDVkNFx1MDVlMlx1MDVkNVx1MDVkZVx1MDVlMSBcdTA1ZDFcdTA1ZGJcdTA1ZGMgXHUw
NWUyXHUwNWU4XHUwNWQ1XHUwNWU1IFx1MDVlNFx1MDVkNVx1MDVkMlx1MDVlMiwgXHUwNWQ1XHUw
NWU3XHUwNWQ1XHUwNWQxXHUwNWUyIFx1MDVlMlx1MDVlOFx1MDVkNVx1MDVlNSBcdTA1ZDFcdTA1
ZThcdTA1ZDlcdTA1ZThcdTA1ZWEgXHUwNWRlXHUwNWQ3XHUwNWQzXHUwNWRjLiIsCiAgICAgICJt
b2RlIjogInJhZGlvIiwKICAgICAgInJlY29yZCI6IHRydWUsCiAgICAgICJzZXR0bGVfcyI6IDEw
LAogICAgICAiZ2VhciI6IFsKICAgICAgICAiXHUwNWUxXHUwNWU0XHUwNWU3IiwKICAgICAgICAi
XHUwNWQ4XHUwNWRjXHUwNWU0XHUwNWQ1XHUwNWRmIFx1MDVlMlx1MDVkZCBcdTA1ZDBcdTA1ZTRc
dTA1ZGNcdTA1ZDlcdTA1ZTdcdTA1ZTZcdTA1ZDlcdTA1ZDlcdTA1ZWEgV2lGaSBBbmFseXplciIK
ICAgICAgXSwKICAgICAgInNldHVwIjogWwogICAgICAgICJ7bWljfSBcdTA1ZTJcdTA1ZGMgXHUw
NWUxXHUwNWU0XHUwNWU3LCA1IFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZGUte2RvbmdsZX0sIFx1
MDVkMVx1MDVkY1x1MDVkOSBVU0IuIgogICAgICBdLAogICAgICAicGFyYW1zIjogewogICAgICAg
ICJsaW5rIjogImVzcG5vdyIsCiAgICAgICAgInNyYyI6ICJ0b25lIiwKICAgICAgICAicmF0ZSI6
IDE2MDAwLAogICAgICAgICJjb2RlYyI6ICJhZHBjbSIsCiAgICAgICAgImZyYW1lX21zIjogMjAs
CiAgICAgICAgInR4cHdyIjogMTQKICAgICAgfSwKICAgICAgInN3ZWVwIjogewogICAgICAgICJr
ZXkiOiAiY2giLAogICAgICAgICJ2YWx1ZXMiOiBbCiAgICAgICAgICAxLAogICAgICAgICAgNiwK
ICAgICAgICAgIDExCiAgICAgICAgXQogICAgICB9LAogICAgICAic3RlcF9zIjogMjAsCiAgICAg
ICJzaWduYWwiOiAibm9uZSIsCiAgICAgICJtZXRyaWNzIjogWwogICAgICAgICJsb3NzX3BjdCIs
CiAgICAgICAgImRyb3BvdXRzIiwKICAgICAgICAiaml0dGVyX21zIiwKICAgICAgICAicnNzaV9h
dmciLAogICAgICAgICJydHRfbXMiCiAgICAgIF0sCiAgICAgICJtYW51YWwiOiBbCiAgICAgICAg
Im5vdGVzIgogICAgICBdLAogICAgICAicHJlcCI6IFsKICAgICAgICB7CiAgICAgICAgICAidGV4
dCI6ICJcdTA1ZTRcdTA1ZWFcdTA1ZDcgXHUwNWQxXHUwNWQ4XHUwNWRjXHUwNWU0XHUwNWQ1XHUw
NWRmIFx1MDVkMFx1MDVlNFx1MDVkY1x1MDVkOVx1MDVlN1x1MDVlNlx1MDVkOVx1MDVkOVx1MDVl
YSBXaUZpIEFuYWx5emVyIFx1MDVkNVx1MDVlMVx1MDVlNFx1MDVkNVx1MDVlOCBcdTA1ZGJcdTA1
ZGVcdTA1ZDQgXHUwNWU4XHUwNWU5XHUwNWVhXHUwNWQ1XHUwNWVhIFx1MDVkOVx1MDVlOSBcdTA1
ZDFcdTA1ZTJcdTA1ZThcdTA1ZDVcdTA1ZTZcdTA1ZDlcdTA1ZGQgMSwgNiBcdTA1ZDUtMTEuIFx1
MDVlYVx1MDVlOFx1MDVlOVx1MDVkNVx1MDVkZCBcdTA1ZDFcdTA1ZDRcdTA1ZTJcdTA1ZThcdTA1
ZDVcdTA1ZWEgXHUwNWU5XHUwNWRjIFx1MDVkYlx1MDVkYyBcdTA1ZTZcdTA1ZTJcdTA1ZDMuIiwK
ICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAi
dGV4dCI6ICJcdTA1ZTBcdTA1ZWFcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkYlx1MDVkMVx1MDVk
YyBcdTA1ZDQtVVNCIFx1MDVkZS17bWljfS4iLAogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9v
ZmYiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGJcdTA1ZDFc
dTA1ZDQgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRc
dTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBPRkYpLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0
IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRiXHUwNWQ1XHUw
NWQ1XHUwNWRmIFx1MDVkMVx1MDVlMVx1MDVlNFx1MDVlNyAzLjkwIFYgXHUwNWQ1XHUwNWQ0XHUw
NWQyXHUwNWQxXHUwNWRjXHUwNWVhIFx1MDVkNlx1MDVlOFx1MDVkZCAwLjUwIEEuIiwKICAgICAg
ICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6
ICJcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVlOVx1MDVk
YyBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKCspIFx1MDVkMFx1MDVkYyBCQVQrIFx1MDVkMVx1
MDVkMlx1MDVkMSB7bWljfS4gXHUwNWQwXHUwNWRkIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1
MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIFx1MDVlMlx1MDVkM1x1MDVkOVx1MDVkOVx1MDVkZiBc
dTA1ZDFcdTA1ZDhcdTA1ZDVcdTA1ZTgsIFx1MDVkNFx1MDVlOVx1MDVkMFx1MDVlOCBcdTA1ZDBc
dTA1ZDVcdTA1ZWFcdTA1ZDUuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwK
ICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWU5XHUw
NWQ3XHUwNWQ1XHUwNWU4IFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKFx1
MjIxMikgXHUwNWQwXHUwNWRjIFx1MDVlNFx1MDVkMyBCQVRcdTIyMTIgXHUwNWQxXHUwNWQyXHUw
NWQxIHttaWN9LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAg
ewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWUwXHUwNWQ3IFx1MDVkMFx1MDVlYSB7bWlj
fSA1IFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZGUte2RvbmdsZX0sIFx1MDVlOVx1MDVlMFx1MDVk
OVx1MDVkNFx1MDVkZCBcdTA1ZDFcdTA1ZDJcdTA1ZDVcdTA1ZDFcdTA1ZDQgXHUwNWU5XHUwNWQ1
XHUwNWRjXHUwNWQ3XHUwNWRmLCBcdTA1ZTdcdTA1ZDUgXHUwNWU4XHUwNWQwXHUwNWQ5XHUwNWQ5
XHUwNWQ0IFx1MDVkMVx1MDVkOVx1MDVlMFx1MDVkOVx1MDVkNFx1MDVkZC4iLAogICAgICAgICAg
IndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1
MDVkNFx1MDVkM1x1MDVkY1x1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUw
NWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNy4gXHUwNWQ0XHUwNWRlXHUwNWQ3XHUw
NWU5XHUwNWQxIFx1MDVkZVx1MDVkN1x1MDVkYlx1MDVkNCBcdTA1ZTkte2RvbmdsZX0gXHUwNWQ5
XHUwNWU5XHUwNWRlXHUwNWUyIFx1MDVkMFx1MDVlYSB7bWljfS4iLAogICAgICAgICAgIndhaXQi
OiAibWljX2xpbmsiCiAgICAgICAgfQogICAgICBdLAogICAgICAiZWFjaCI6IFsKICAgICAgICB7
CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZTJcdTA1ZThcdTA1ZDVcdTA1ZTUgXHUwNWQxXHUwNWU2
XHUwNWUyXHUwNWQzIFx1MDVkNFx1MDVkNlx1MDVkNDoge3ZhbHVlfS4gXHUwNWQ0XHUwNWU3XHUw
NWRjXHUwNWQzIFx1MDVkMVx1MDVkNFx1MDVlMlx1MDVlOFx1MDVkNVx1MDVlYSBcdTA1ZGJcdTA1
ZGVcdTA1ZDQgXHUwNWU4XHUwNWU5XHUwNWVhXHUwNWQ1XHUwNWVhIFx1MDVlOFx1MDVkMFx1MDVk
OVx1MDVlYSBcdTA1ZDFcdTA1ZTJcdTA1ZThcdTA1ZDVcdTA1ZTUgXHUwNWQ0XHUwNWQ2XHUwNWQ0
LiBcdTA1ZGNcdTA1ZDdcdTA1ZTUgXCJcdTA1ZDRcdTA1ZDFcdTA1ZDBcIi4iLAogICAgICAgICAg
IndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJmaW5pc2giOiBbXSwKICAg
ICAgIm5lZWRzX2dlYXIiOiAiXHUwNWQ4XHUwNWRjXHUwNWU0XHUwNWQ1XHUwNWRmIFx1MDVlMlx1
MDVkZCBXaUZpIEFuYWx5emVyIgogICAgfSwKICAgIHsKICAgICAgImlkIjogInIwNi1jb25nZXN0
aW9uIiwKICAgICAgInN0YWdlIjogNCwKICAgICAgInRpdGxlIjogIlx1MDVlMlx1MDVkNVx1MDVk
ZVx1MDVlMSBcdTA1ZDFcdTA1ZTJcdTA1ZThcdTA1ZDVcdTA1ZTU6IFx1MDVlOVx1MDVlN1x1MDVk
OCBcdTA1ZGVcdTA1ZDVcdTA1ZGMgXHUwNWQ0XHUwNWQ2XHUwNWU4XHUwNWRlXHUwNWVhIFx1MDVk
NVx1MDVkOVx1MDVkM1x1MDVkMFx1MDVkNSIsCiAgICAgICJ3aHkiOiAiXHUwNWRlXHUwNWQ0IFx1
MDVlN1x1MDVkNVx1MDVlOFx1MDVkNCBcdTA1ZGNcdTA1ZDBcdTA1ZDVcdTA1ZDNcdTA1ZDlcdTA1
ZDUgXHUwNWRiXHUwNWU5XHUwNWRlXHUwNWRiXHUwNWU5XHUwNWQ5XHUwNWU4IFx1MDVkMFx1MDVk
N1x1MDVlOCBcdTA1ZDFcdTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDUgXHUwNWUyXHUwNWU4XHUwNWQ1
XHUwNWU1IFx1MDVkZVx1MDVlMlx1MDVkZVx1MDVkOVx1MDVlMSBcdTA1ZDBcdTA1ZWEgXHUwNWQ0
XHUwNWQwXHUwNWQ1XHUwNWQ1XHUwNWQ5XHUwNWU4LCBcdTA1ZGJcdTA1ZGVcdTA1ZDUgXHUwNWQx
XHUwNWQxXHUwNWQ5XHUwNWVhIFx1MDVkMFx1MDVkNSBcdTA1ZDFcdTA1ZGVcdTA1ZTlcdTA1ZThc
dTA1ZDMuIiwKICAgICAgIm1vZGUiOiAicmFkaW8iLAogICAgICAicmVjb3JkIjogdHJ1ZSwKICAg
ICAgInNldHRsZV9zIjogMTAsCiAgICAgICJnZWFyIjogWwogICAgICAgICJcdTA1ZTFcdTA1ZTRc
dTA1ZTciLAogICAgICAgICJcdTA1ZDhcdTA1ZGNcdTA1ZTRcdTA1ZDVcdTA1ZGYiLAogICAgICAg
ICJcdTA1ZThcdTA1ZDBcdTA1ZDVcdTA1ZDhcdTA1ZTggXHUwNWQwXHUwNWQ1IGhvdHNwb3QgXHUw
NWQxXHUwNWUyXHUwNWU4XHUwNWQ1XHUwNWU1IDYiCiAgICAgIF0sCiAgICAgICJzZXR1cCI6IFsK
ICAgICAgICAie21pY30gXHUwNWUyXHUwNWRjIFx1MDVlMVx1MDVlNFx1MDVlNywgNSBcdTA1ZGVc
dTA1ZDhcdTA1ZTggXHUwNWRlLXtkb25nbGV9LCBcdTA1ZTJcdTA1ZThcdTA1ZDVcdTA1ZTUgNiwg
XHUwNWQ4XHUwNWRjXHUwNWU0XHUwNWQ1XHUwNWRmIFx1MDVkZVx1MDVkNlx1MDVlOFx1MDVkOVx1
MDVkZCBcdTA1ZDVcdTA1ZDlcdTA1ZDNcdTA1ZDBcdTA1ZDUuIgogICAgICBdLAogICAgICAicGFy
YW1zIjogewogICAgICAgICJsaW5rIjogImVzcG5vdyIsCiAgICAgICAgInNyYyI6ICJ0b25lIiwK
ICAgICAgICAicmF0ZSI6IDE2MDAwLAogICAgICAgICJjb2RlYyI6ICJhZHBjbSIsCiAgICAgICAg
ImZyYW1lX21zIjogMjAsCiAgICAgICAgInR4cHdyIjogMTQsCiAgICAgICAgImNoIjogNgogICAg
ICB9LAogICAgICAic3dlZXAiOiBudWxsLAogICAgICAibWFudWFsX3N3ZWVwIjogewogICAgICAg
ICJmaWVsZCI6ICJub3RlcyIsCiAgICAgICAgInZhbHVlcyI6IFsKICAgICAgICAgICJcdTA1ZTlc
dTA1ZTdcdTA1ZDgiLAogICAgICAgICAgIlx1MDVlMlx1MDVkNVx1MDVkZVx1MDVlMSBcdTA1ZDVc
dTA1ZDlcdTA1ZDNcdTA1ZDBcdTA1ZDUiCiAgICAgICAgXQogICAgICB9LAogICAgICAic3RlcF9z
IjogMzAsCiAgICAgICJzaWduYWwiOiAibm9uZSIsCiAgICAgICJtZXRyaWNzIjogWwogICAgICAg
ICJsb3NzX3BjdCIsCiAgICAgICAgImRyb3BvdXRzIiwKICAgICAgICAiZHJvcG91dF9tYXhfbXMi
LAogICAgICAgICJqaXR0ZXJfbXMiLAogICAgICAgICJydHRfbXMiCiAgICAgIF0sCiAgICAgICJt
YW51YWwiOiBbCiAgICAgICAgIm5vdGVzIgogICAgICBdLAogICAgICAicHJlcCI6IFsKICAgICAg
ICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUw
NWU4XHUwNWQwXHUwNWQ1XHUwNWQ4XHUwNWU4IFx1MDVkMFx1MDVkNSBcdTA1ZDQtaG90c3BvdCBc
dTA1ZTJcdTA1ZDVcdTA1ZDFcdTA1ZDMgXHUwNWQxXHUwNWUyXHUwNWU4XHUwNWQ1XHUwNWU1IDYg
KFx1MDVkMVx1MDVkM1x1MDVkNVx1MDVlNyBcdTA1ZDEtV2lGaSBBbmFseXplcikuIFx1MDVkMFx1
MDVkZCBcdTA1ZGNcdTA1ZDAsIFx1MDVkNFx1MDVkMVx1MDVkM1x1MDVkOVx1MDVlN1x1MDVkNCBc
dTA1ZTRcdTA1ZDdcdTA1ZDVcdTA1ZWEgXHUwNWRlXHUwNWQ5XHUwNWQ5XHUwNWU2XHUwNWQyXHUw
NWVhOiBcdTA1ZThcdTA1ZTlcdTA1ZDVcdTA1ZGQgXHUwNWQxXHUwNWQ0XHUwNWUyXHUwNWU4XHUw
NWQ1XHUwNWVhLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAg
ewogICAgICAgICAgInRleHQiOiAiXHUwNWUwXHUwNWVhXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1
ZGJcdTA1ZDFcdTA1ZGMgXHUwNWQ0LVVTQiBcdTA1ZGUte21pY30uIiwKICAgICAgICAgICJ3YWl0
IjogIm1pY191c2Jfb2ZmIgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAi
XHUwNWRiXHUwNWQxXHUwNWQ0IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBc
dTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChPVVRQVVQgT0ZGKS4iLAogICAgICAgICAg
IndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1
MDVkYlx1MDVkNVx1MDVkNVx1MDVkZiBcdTA1ZDFcdTA1ZTFcdTA1ZTRcdTA1ZTcgMy45MCBWIFx1
MDVkNVx1MDVkNFx1MDVkMlx1MDVkMVx1MDVkY1x1MDVlYSBcdTA1ZDZcdTA1ZThcdTA1ZGQgMC41
MCBBLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAg
ICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkMFx1MDVkM1x1MDVkNVx1MDVk
ZCBcdTA1ZTlcdTA1ZGMgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3ICgrKSBcdTA1ZDBcdTA1ZGMg
QkFUKyBcdTA1ZDFcdTA1ZDJcdTA1ZDEge21pY30uIFx1MDVkMFx1MDVkZCBcdTA1ZGVcdTA1ZDVc
dTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZTJcdTA1ZDNcdTA1ZDlc
dTA1ZDlcdTA1ZGYgXHUwNWQxXHUwNWQ4XHUwNWQ1XHUwNWU4LCBcdTA1ZDRcdTA1ZTlcdTA1ZDBc
dTA1ZTggXHUwNWQwXHUwNWQ1XHUwNWVhXHUwNWQ1LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0
IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQ1XHUw
NWQ4IFx1MDVlOVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZTlcdTA1ZGMgXHUwNWQ0XHUwNWUxXHUw
NWU0XHUwNWU3IChcdTIyMTIpIFx1MDVkMFx1MDVkYyBcdTA1ZTRcdTA1ZDMgQkFUXHUyMjEyIFx1
MDVkMVx1MDVkMlx1MDVkMSB7bWljfS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAg
ICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVlMFx1MDVkNyBcdTA1
ZDBcdTA1ZWEge21pY30gNSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWRlLXtkb25nbGV9LCBcdTA1
ZTlcdTA1ZTBcdTA1ZDlcdTA1ZDRcdTA1ZGQgXHUwNWQxXHUwNWQyXHUwNWQ1XHUwNWQxXHUwNWQ0
IFx1MDVlOVx1MDVkNVx1MDVkY1x1MDVkN1x1MDVkZiwgXHUwNWU3XHUwNWQ1IFx1MDVlOFx1MDVk
MFx1MDVkOVx1MDVkOVx1MDVkNCBcdTA1ZDFcdTA1ZDlcdTA1ZTBcdTA1ZDlcdTA1ZDRcdTA1ZGQu
IiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAg
ICAidGV4dCI6ICJcdTA1ZDRcdTA1ZDNcdTA1ZGNcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkOVx1
MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcuIFx1MDVkNFx1
MDVkZVx1MDVkN1x1MDVlOVx1MDVkMSBcdTA1ZGVcdTA1ZDdcdTA1ZGJcdTA1ZDQgXHUwNWU5LXtk
b25nbGV9IFx1MDVkOVx1MDVlOVx1MDVkZVx1MDVlMiBcdTA1ZDBcdTA1ZWEge21pY30uIiwKICAg
ICAgICAgICJ3YWl0IjogIm1pY19saW5rIgogICAgICAgIH0KICAgICAgXSwKICAgICAgImVhY2gi
OiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRlXHUwNWU2XHUwNWQxIFx1MDVk
MVx1MDVlNlx1MDVlMlx1MDVkMyBcdTA1ZDRcdTA1ZDZcdTA1ZDQ6IHt2YWx1ZX0uIiwKICAgICAg
ICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6
ICJcdTA1ZDFcdTA1ZTZcdTA1ZTJcdTA1ZDMgXCJcdTA1ZTJcdTA1ZDVcdTA1ZGVcdTA1ZTEgXHUw
NWQ1XHUwNWQ5XHUwNWQzXHUwNWQwXHUwNWQ1XCI6IFx1MDVkNFx1MDVlMFx1MDVkNyBcdTA1ZDBc
dTA1ZWEgXHUwNWQ0XHUwNWQ4XHUwNWRjXHUwNWU0XHUwNWQ1XHUwNWRmIDEgXHUwNWRlXHUwNWQ4
XHUwNWU4IFx1MDVkZS17ZG9uZ2xlfSBcdTA1ZDVcdTA1ZDRcdTA1ZTRcdTA1ZTJcdTA1ZGMgXHUw
NWQxXHUwNWQ1IFx1MDVkNVx1MDVkOVx1MDVkM1x1MDVkMFx1MDVkNSA0SyBcdTA1ZDFcdTA1ZDlc
dTA1ZDVcdTA1ZDhcdTA1ZDlcdTA1ZDVcdTA1ZDEuIFx1MDVkMVx1MDVlNlx1MDVlMlx1MDVkMyBc
Ilx1MDVlOVx1MDVlN1x1MDVkOFwiOiBcdTA1ZTJcdTA1ZTZcdTA1ZDVcdTA1ZTggXHUwNWQwXHUw
NWVhIFx1MDVkNFx1MDVkNVx1MDVkNVx1MDVkOVx1MDVkM1x1MDVkMFx1MDVkNS4iLAogICAgICAg
ICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJmaW5pc2giOiBbCiAg
ICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWUyXHUwNWU2XHUwNWQ1XHUwNWU4IFx1MDVk
MFx1MDVlYSBcdTA1ZDRcdTA1ZDVcdTA1ZDVcdTA1ZDlcdTA1ZDNcdTA1ZDBcdTA1ZDUgXHUwNWQx
XHUwNWQ4XHUwNWRjXHUwNWU0XHUwNWQ1XHUwNWRmLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0
IgogICAgICAgIH0KICAgICAgXSwKICAgICAgIm5lZWRzX2dlYXIiOiAiXHUwNWU4XHUwNWQwXHUw
NWQ1XHUwNWQ4XHUwNWU4IFx1MDVkMFx1MDVkNSBob3RzcG90IFx1MDVkMVx1MDVlMlx1MDVlOFx1
MDVkNVx1MDVlNSA2IgogICAgfSwKICAgIHsKICAgICAgImlkIjogInIwNy1sYXRlbmN5LWNsaWNr
cyIsCiAgICAgICJzdGFnZSI6IDQsCiAgICAgICJ0aXRsZSI6ICJcdTA1ZDRcdTA1ZTlcdTA1ZDRc
dTA1ZDlcdTA1ZDQgXHUwNWRlXHUwNWU3XHUwNWU2XHUwNWQ0IFx1MDVkY1x1MDVlN1x1MDVlNlx1
MDVkNCAoXHUwNWU3XHUwNWRjXHUwNWQ5XHUwNWU3XHUwNWQ5XHUwNWRkKSIsCiAgICAgICJ3aHki
OiAiQkIgXHUwNWRlXHUwNWU5XHUwNWRlXHUwNWQ5XHUwNWUyIFx1MDVlN1x1MDVkY1x1MDVkOVx1
MDVlNyBcdTA1ZDVcdTA1ZGVcdTA1ZDVcdTA1ZDNcdTA1ZDMgXHUwNWRlXHUwNWVhXHUwNWQ5IFx1
MDVkNFx1MDVkNVx1MDVkMCBcdTA1ZDdcdTA1ZDVcdTA1ZDZcdTA1ZTggXHUwNWQzXHUwNWU4XHUw
NWRhIFx1MDVkNFx1MDVkZVx1MDVkOVx1MDVlN1x1MDVlOFx1MDVkNVx1MDVlNFx1MDVkNVx1MDVk
ZiBcdTA1ZDVcdTA1ZDRcdTA1ZThcdTA1ZDNcdTA1ZDlcdTA1ZDUuIFx1MDVkNFx1MDVlNlx1MDVl
Mlx1MDVkMyBcdTA1ZDRcdTA1ZThcdTA1ZDBcdTA1ZTlcdTA1ZDVcdTA1ZGYgKFVTQiwgXHUwNWQx
XHUwNWRjXHUwNWQ5IFx1MDVlOFx1MDVkM1x1MDVkOVx1MDVkNSkgXHUwNWQ0XHUwNWQ1XHUwNWQw
IFx1MDVkNFx1MDVkMVx1MDVlMVx1MDVkOVx1MDVlMSBcdTA1ZTlcdTA1ZGVcdTA1ZTRcdTA1ZDdc
dTA1ZDlcdTA1ZWFcdTA1ZDlcdTA1ZGQgXHUwNWRlXHUwNWRiXHUwNWRjIFx1MDVlN1x1MDVkOVx1
MDVlOVx1MDVkNVx1MDVlOC4iLAogICAgICAibW9kZSI6ICJ1c2IiLAogICAgICAicmVjb3JkIjog
dHJ1ZSwKICAgICAgInNldHRsZV9zIjogMTAsCiAgICAgICJnZWFyIjogWwogICAgICAgICJcdTA1
ZThcdTA1ZGVcdTA1ZTdcdTA1ZDVcdTA1ZGMgXHUwNWU5XHUwNWRjIEJCIiwKICAgICAgICAiXHUw
NWUxXHUwNWU4XHUwNWQyXHUwNWRjIgogICAgICBdLAogICAgICAic2V0dXAiOiBbCiAgICAgICAg
InttaWN9IFx1MDVkMS1VU0IsIDIwIFx1MDVlMVwiXHUwNWRlIFx1MDVkZVx1MDVkNFx1MDVlOFx1
MDVkZVx1MDVlN1x1MDVkNVx1MDVkYyBcdTA1ZTlcdTA1ZGMgQkIsIHtkb25nbGV9IFx1MDVkZVx1
MDVkOFx1MDVlOCBcdTA1ZDBcdTA1ZDdcdTA1ZDMuIgogICAgICBdLAogICAgICAicGFyYW1zIjog
ewogICAgICAgICJzcmMiOiAibWljIiwKICAgICAgICAicmF0ZSI6IDE2MDAwLAogICAgICAgICJj
b2RlYyI6ICJhZHBjbSIsCiAgICAgICAgImZyYW1lX21zIjogMjAsCiAgICAgICAgInR4cHdyIjog
MTQsCiAgICAgICAgImdhaW4iOiAxMiwKICAgICAgICAiYmxlX3BoeSI6ICIybSIsCiAgICAgICAg
IndpZmlfcHMiOiAibm9uZSIKICAgICAgfSwKICAgICAgInN3ZWVwIjogewogICAgICAgICJrZXki
OiAibGluayIsCiAgICAgICAgInZhbHVlcyI6IFsKICAgICAgICAgICJ1c2IiLAogICAgICAgICAg
ImVzcG5vdyIsCiAgICAgICAgICAidWRwIiwKICAgICAgICAgICJ0Y3AiLAogICAgICAgICAgImJs
ZSIKICAgICAgICBdCiAgICAgIH0sCiAgICAgICJzdGVwX3MiOiAxNSwKICAgICAgInNpZ25hbCI6
ICJjbGlja3MiLAogICAgICAibWV0cmljcyI6IFsKICAgICAgICAibGF0ZW5jeV9tcyIsCiAgICAg
ICAgInJ0dF9tcyIsCiAgICAgICAgImppdHRlcl9tcyIsCiAgICAgICAgImxvc3NfcGN0IgogICAg
ICBdLAogICAgICAibWFudWFsIjogWwogICAgICAgICJub3RlcyIKICAgICAgXSwKICAgICAgInBy
ZXAiOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ1XHUwNWQzXHUwNWQwIFx1
MDVlOVx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZGVcdTA1ZDZcdTA1ZDlcdTA1ZGYgXHUw
NWQwXHUwNWVhIHttaWN9OiAzLjkwIFYsIFx1MDVkNFx1MDVkMlx1MDVkMVx1MDVkY1x1MDVkNCAw
LjUwIEEsIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVkNCBcdTA1ZDNcdTA1ZDVcdTA1ZGNc
dTA1ZTdcdTA1ZWEsIFx1MDVkN1x1MDVkNVx1MDVkOFx1MDVkOVx1MDVkZCBcdTA1ZTJcdTA1ZGMg
QkFUKy9CQVRcdTIyMTIuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiLAogICAgICAgICAgImNh
YmxlIjogImN1dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVk
NVx1MDVkM1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWQ0XHUwNWQ3
XHUwNWVhXHUwNWQ1XHUwNWRhIFx1MDVkZVx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZDBcdTA1ZWEg
e21pY30gXHUwNWRjLUJCLiIsCiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29uIiwKICAgICAg
ICAgICJjYWJsZSI6ICJjdXQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6
ICJcdTA1ZDdcdTA1ZDFcdTA1ZTggXHUwNWQwXHUwNWVhIHttaWN9IFx1MDVkMVx1MDVkYlx1MDVk
MVx1MDVkYyBVU0IgXHUwNWRjLUJCLiIsCiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29uIiwK
ICAgICAgICAgICJjYWJsZSI6ICJyZWd1bGFyIgogICAgICAgIH0sCiAgICAgICAgewogICAgICAg
ICAgInRleHQiOiAiXHUwNWQ0XHUwNWUwXHUwNWQ3IFx1MDVkMFx1MDVlYSB7bWljfSAxIFx1MDVk
ZVx1MDVkOFx1MDVlOCBcdTA1ZGUte2RvbmdsZX0sIFx1MDVlOVx1MDVlMFx1MDVkOVx1MDVkNFx1
MDVkZCBcdTA1ZTJcdTA1ZGMgXHUwNWQ0XHUwNWU5XHUwNWQ1XHUwNWRjXHUwNWQ3XHUwNWRmLCBc
dTA1ZDFcdTA1ZGNcdTA1ZDkgXHUwNWQ3XHUwNWU0XHUwNWU2XHUwNWQ5XHUwNWRkIFx1MDVkMVx1
MDVkOVx1MDVlMFx1MDVkOVx1MDVkNFx1MDVkZC4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIK
ICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVlMFx1MDVk
NyBcdTA1ZDBcdTA1ZWEge21pY30gMjAgXHUwNWUxXCJcdTA1ZGUgXHUwNWRlXHUwNWQ1XHUwNWRj
IFx1MDVkNFx1MDVlOFx1MDVkZVx1MDVlN1x1MDVkNVx1MDVkYyBcdTA1ZTlcdTA1ZGMgQkIsIFx1
MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZDRcdTA1ZGVcdTA1ZDlcdTA1ZTdcdTA1ZThcdTA1ZDVcdTA1
ZTRcdTA1ZDVcdTA1ZGYgXHUwNWU0XHUwNWQ1XHUwNWUwXHUwNWQ0IFx1MDVkY1x1MDVlOFx1MDVk
ZVx1MDVlN1x1MDVkNVx1MDVkYy4gXHUwNWUyXHUwNWQ1XHUwNWU2XHUwNWRlXHUwNWVhIEJCIFx1
MDVlMlx1MDVkYyA1MCUsIFx1MDVkNVx1MDVkMFx1MDVkYyBcdTA1ZWFcdTA1ZTlcdTA1ZTBcdTA1
ZDQgXHUwNWQwXHUwNWQ1XHUwNWVhXHUwNWQ0IFx1MDVlMlx1MDVkMyBcdTA1ZTFcdTA1ZDVcdTA1
ZTMgXHUwNWQ0XHUwNWQxXHUwNWQzXHUwNWQ5XHUwNWU3XHUwNWQ0LiIsCiAgICAgICAgICAid2Fp
dCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImVhY2giOiBbCiAgICAgICAgewog
ICAgICAgICAgInRleHQiOiAiXHUwNWQwXHUwNWRjIFx1MDVlYVx1MDVkNlx1MDVkOVx1MDVkNiBc
dTA1ZDNcdTA1ZDFcdTA1ZTguIFx1MDVkY1x1MDVkN1x1MDVlNSBcIlx1MDVkNFx1MDVkMVx1MDVk
MFwiLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAg
ImZpbmlzaCI6IFtdCiAgICB9LAogICAgewogICAgICAiaWQiOiAicjA4LXJlY29ubmVjdCIsCiAg
ICAgICJzdGFnZSI6IDQsCiAgICAgICJ0aXRsZSI6ICJcdTA1ZDZcdTA1ZGVcdTA1ZGYgXHUwNWQ3
XHUwNWQ5XHUwNWQxXHUwNWQ1XHUwNWU4IFx1MDVkZVx1MDVkN1x1MDVkM1x1MDVlOSBcdTA1ZDBc
dTA1ZDdcdTA1ZThcdTA1ZDkgXHUwNWRiXHUwNWQ5XHUwNWQxXHUwNWQ1XHUwNWQ5IiwKICAgICAg
IndoeSI6ICJcdTA1ZGJcdTA1ZGVcdTA1ZDQgXHUwNWQ2XHUwNWRlXHUwNWRmIFx1MDVkNFx1MDVk
MFx1MDVkNVx1MDVkM1x1MDVkOVx1MDVkNSBcdTA1ZTBcdTA1ZTJcdTA1ZGNcdTA1ZGQgXHUwNWRi
XHUwNWU5LXttaWN9IFx1MDVlMFx1MDVkYlx1MDVkMVx1MDVkNCBcdTA1ZDVcdTA1ZTBcdTA1ZDNc
dTA1ZGNcdTA1ZTcgKFx1MDVlMVx1MDVkNVx1MDVkY1x1MDVkY1x1MDVkNCBcdTA1ZThcdTA1ZDVc
dTA1ZTRcdTA1ZTRcdTA1ZWEsIFx1MDVkMFx1MDVkOVx1MDVlNFx1MDVkNVx1MDVlMSkuIFx1MDVk
NFx1MDVkNFx1MDVlNFx1MDVlMVx1MDVlN1x1MDVkNCBcdTA1ZDRcdTA1ZDBcdTA1ZThcdTA1ZDVc
dTA1ZGJcdTA1ZDQgXHUwNWQxXHUwNWU2XHUwNWUyXHUwNWQzIFx1MDVkNFx1MDVkOVx1MDVkMCBc
dTA1ZDZcdTA1ZGVcdTA1ZGYgXHUwNWQ0XHUwNWQ3XHUwNWQ5XHUwNWQxXHUwNWQ1XHUwNWU4IFx1
MDVkZVx1MDVkN1x1MDVkM1x1MDVlOSBcdTA1ZGNcdTA1ZGJcdTA1ZGMgXHUwNWU3XHUwNWQ5XHUw
NWU5XHUwNWQ1XHUwNWU4LiIsCiAgICAgICJtb2RlIjogInBvd2VyIiwKICAgICAgInJlY29yZCI6
IHRydWUsCiAgICAgICJzZXR0bGVfcyI6IDEwLAogICAgICAiZ2VhciI6IFsKICAgICAgICAiXHUw
NWUxXHUwNWU0XHUwNWU3IgogICAgICBdLAogICAgICAic2V0dXAiOiBbCiAgICAgICAgInttaWN9
IFx1MDVlMlx1MDVkYyBcdTA1ZTFcdTA1ZTRcdTA1ZTcsIHtkb25nbGV9IFx1MDVkZVx1MDVkOFx1
MDVlOCBcdTA1ZDBcdTA1ZDdcdTA1ZDMuIFx1MDVkNFx1MDVkNFx1MDVkMlx1MDVkM1x1MDVlOFx1
MDVkNCBcdTA1ZTBcdTA1ZTlcdTA1ZGVcdTA1ZThcdTA1ZWEgXHUwNWQxLXttaWN9IFx1MDVkYlx1
MDVkYSBcdTA1ZTlcdTA1ZDRcdTA1ZDVcdTA1ZDAgXHUwNWQ3XHUwNWQ1XHUwNWQ2XHUwNWU4IFx1
MDVkY1x1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNSBcdTA1ZTdcdTA1ZDlcdTA1ZTlcdTA1ZDVcdTA1
ZTguIgogICAgICBdLAogICAgICAicGFyYW1zIjogewogICAgICAgICJzcmMiOiAidG9uZSIsCiAg
ICAgICAgInJhdGUiOiAxNjAwMCwKICAgICAgICAiY29kZWMiOiAiYWRwY20iLAogICAgICAgICJm
cmFtZV9tcyI6IDIwLAogICAgICAgICJ0eHB3ciI6IDE0LAogICAgICAgICJibGVfcGh5IjogIjJt
IiwKICAgICAgICAid2lmaV9wcyI6ICJub25lIgogICAgICB9LAogICAgICAic3dlZXAiOiB7CiAg
ICAgICAgImtleSI6ICJsaW5rIiwKICAgICAgICAidmFsdWVzIjogWwogICAgICAgICAgImVzcG5v
dyIsCiAgICAgICAgICAidWRwIiwKICAgICAgICAgICJ0Y3AiLAogICAgICAgICAgImJsZSIKICAg
ICAgICBdCiAgICAgIH0sCiAgICAgICJzdGVwX3MiOiAzMCwKICAgICAgInNpZ25hbCI6ICJub25l
IiwKICAgICAgIm1ldHJpY3MiOiBbCiAgICAgICAgImRyb3BvdXRfbWF4X21zIiwKICAgICAgICAi
ZHJvcG91dHMiLAogICAgICAgICJsb3NzX3BjdCIKICAgICAgXSwKICAgICAgIm1hbnVhbCI6IFsK
ICAgICAgICAibm90ZXMiCiAgICAgIF0sCiAgICAgICJwcmVwIjogWwogICAgICAgIHsKICAgICAg
ICAgICJ0ZXh0IjogIlx1MDVkYlx1MDVkMVx1MDVkNCBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2
XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoT1VUUFVUIE9GRiku
IiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAg
ICAidGV4dCI6ICJcdTA1ZGJcdTA1ZDVcdTA1ZDVcdTA1ZGYgXHUwNWQxXHUwNWUxXHUwNWU0XHUw
NWU3IDMuOTAgViBcdTA1ZDVcdTA1ZDRcdTA1ZDJcdTA1ZDFcdTA1ZGNcdTA1ZWEgXHUwNWQ2XHUw
NWU4XHUwNWRkIDAuNTAgQS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAog
ICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1
ZDNcdTA1ZDVcdTA1ZGQgXHUwNWU5XHUwNWRjIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoKykg
XHUwNWQwXHUwNWRjIEJBVCsgXHUwNWQxXHUwNWQyXHUwNWQxIHttaWN9LiBcdTA1ZDBcdTA1ZGQg
XHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgXHUwNWUy
XHUwNWQzXHUwNWQ5XHUwNWQ5XHUwNWRmIFx1MDVkMVx1MDVkOFx1MDVkNVx1MDVlOCBcdTA1ZGVc
dTA1ZDFcdTA1ZDNcdTA1ZDlcdTA1ZTdcdTA1ZDQgXHUwNWU3XHUwNWQ1XHUwNWQzXHUwNWRlXHUw
NWVhLCBcdTA1ZDRcdTA1ZTlcdTA1ZDBcdTA1ZTggXHUwNWQwXHUwNWQ1XHUwNWVhXHUwNWQ1LiIs
CiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAg
InRleHQiOiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVlOVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1
ZTlcdTA1ZGMgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChcdTIyMTIpIFx1MDVkMFx1MDVkYyBc
dTA1ZTRcdTA1ZDMgQkFUXHUyMjEyIFx1MDVkMVx1MDVkMlx1MDVkMSB7bWljfS4iLAogICAgICAg
ICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0Ijog
Ilx1MDVkNVx1MDVkM1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWQ0
XHUwNWQ3XHUwNWVhXHUwNWQ1XHUwNWRhIFx1MDVkZVx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZDBc
dTA1ZWEge21pY30gXHUwNWRjLUJCLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IiwKICAgICAg
ICAgICJjYWJsZSI6ICJjdXQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6
ICJcdTA1ZDBcdTA1ZGQgXHUwNWRiXHUwNWQxXHUwNWRjIFVTQiBcdTA1ZGVcdTA1ZDdcdTA1ZDVc
dTA1ZDFcdTA1ZTggXHUwNWRjLXttaWN9LCBcdTA1ZTBcdTA1ZWFcdTA1ZTcgXHUwNWQwXHUwNWQ1
XHUwNWVhXHUwNWQ1LiIsCiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29mZiIsCiAgICAgICAg
ICAiY2FibGUiOiAicmVndWxhciIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0
IjogIlx1MDVkNFx1MDVkM1x1MDVkY1x1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUw
NWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoT1VUUFVUIE9OKS4iLAog
ICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vbiIsCiAgICAgICAgICAiY2FibGUiOiAiY3V0Igog
ICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWQzXHUwNWRj
XHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0
XHUwNWUxXHUwNWU0XHUwNWU3IChPVVRQVVQgT04pLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0
IiwKICAgICAgICAgICJjYWJsZSI6ICJyZWd1bGFyIgogICAgICAgIH0sCiAgICAgICAgewogICAg
ICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWUwXHUwNWQ3IFx1MDVkMFx1MDVlYSB7bWljfSAxIFx1
MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZGUte2RvbmdsZX0sIFx1MDVlOVx1MDVlMFx1MDVkOVx1MDVk
NFx1MDVkZCBcdTA1ZTJcdTA1ZGMgXHUwNWQ0XHUwNWU5XHUwNWQ1XHUwNWRjXHUwNWQ3XHUwNWRm
LCBcdTA1ZDFcdTA1ZGNcdTA1ZDkgXHUwNWQ3XHUwNWU0XHUwNWU2XHUwNWQ5XHUwNWRkIFx1MDVk
MVx1MDVkOVx1MDVlMFx1MDVkOVx1MDVkNFx1MDVkZC4iLAogICAgICAgICAgIndhaXQiOiAibmV4
dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVkZVx1
MDVkN1x1MDVlOVx1MDVkMSBcdTA1ZTlcdTA1ZDVcdTA1ZGVcdTA1ZTggXHUwNWQwXHUwNWVhIFx1
MDVkNFx1MDVkNFx1MDVkMlx1MDVkM1x1MDVlOFx1MDVkNCBcdTA1ZDEte21pY30gXHUwNWQxXHUw
NWRiXHUwNWRjIFx1MDVlNlx1MDVlMlx1MDVkMywgXHUwNWRiXHUwNWRhIFx1MDVlOVx1MDVkMFx1
MDVkN1x1MDVlOFx1MDVkOSBcdTA1ZGJcdTA1ZDlcdTA1ZDFcdTA1ZDVcdTA1ZDkgXHUwNWQ0XHUw
NWQ1XHUwNWQwIFx1MDVkN1x1MDVkNVx1MDVkNlx1MDVlOCBcdTA1ZGNcdTA1ZDBcdTA1ZDVcdTA1
ZWFcdTA1ZDUgXHUwNWU3XHUwNWQ5XHUwNWU5XHUwNWQ1XHUwNWU4LiIsCiAgICAgICAgICAid2Fp
dCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImVhY2giOiBbCiAgICAgICAgewog
ICAgICAgICAgInRleHQiOiAiXHUwNWQxXHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQ4XHUwNWQ0IFx1
MDVkNFx1MDVkMVx1MDVkMFx1MDVkNCAoMzAgXHUwNWU5XHUwNWUwXHUwNWQ5XHUwNWQ1XHUwNWVh
KTogXHUwNWUxXHUwNWU0XHUwNWQ1XHUwNWU4IDUgXHUwNWU5XHUwNWUwXHUwNWQ5XHUwNWQ1XHUw
NWVhIFx1MDVkZVx1MDVlYVx1MDVkN1x1MDVkOVx1MDVkY1x1MDVlYVx1MDVkNCwgXHUwNWRiXHUw
NWQxXHUwNWQ0IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUw
NWQ0XHUwNWUxXHUwNWU0XHUwNWU3LCBcdTA1ZTFcdTA1ZTRcdTA1ZDVcdTA1ZTggXHUwNWU5XHUw
NWUwXHUwNWQ5XHUwNWQ5XHUwNWQ0IFx1MDVkMFx1MDVkN1x1MDVlYSBcdTA1ZDVcdTA1ZDRcdTA1
ZDNcdTA1ZGNcdTA1ZTcgXHUwNWU5XHUwNWQ1XHUwNWQxLiBcdTA1ZDBcdTA1ZGMgXHUwNWVhXHUw
NWQ5XHUwNWQyXHUwNWUyIFx1MDVkMS17ZG9uZ2xlfS4iLAogICAgICAgICAgIndhaXQiOiAibmV4
dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkMFx1MDVkZCBc
dTA1ZDRcdTA1ZDBcdTA1ZDVcdTA1ZDNcdTA1ZDlcdTA1ZDUgXHUwNWRjXHUwNWQwIFx1MDVkN1x1
MDVkNlx1MDVlOCBcdTA1ZTJcdTA1ZDMgXHUwNWUxXHUwNWQ1XHUwNWUzIFx1MDVkNFx1MDVkNFx1
MDVlN1x1MDVkY1x1MDVkOFx1MDVkNCwgXHUwNWU4XHUwNWU5XHUwNWQ1XHUwNWRkIFx1MDVkMVx1
MDVkNFx1MDVlMlx1MDVlOFx1MDVkNVx1MDVlYSBcIlx1MDVkY1x1MDVkMCBcdTA1ZDdcdTA1ZDZc
dTA1ZThcIi4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAg
ICAgICJmaW5pc2giOiBbXQogICAgfSwKICAgIHsKICAgICAgImlkIjogInIwOS10eHB3ci1jdXJy
ZW50IiwKICAgICAgInN0YWdlIjogNCwKICAgICAgInRpdGxlIjogIlx1MDVkNFx1MDVlMVx1MDVl
NFx1MDVlNyBcdTA1ZTlcdTA1ZDlcdTA1ZDNcdTA1ZDVcdTA1ZTggXHUwNWRlXHUwNWQ1XHUwNWRj
IFx1MDVkNlx1MDVlOFx1MDVkZCAoXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkMFx1MDVkN1x1MDVk
MykiLAogICAgICAid2h5IjogIlx1MDVkYlx1MDVkZVx1MDVkNCBcdTA1ZGJcdTA1ZGMgZEJtIFx1
MDVlMlx1MDVkNVx1MDVkY1x1MDVkNCBcdTA1ZDFcdTA1ZDZcdTA1ZThcdTA1ZGQuIFx1MDVkMVx1
MDVkOVx1MDVkN1x1MDVkMyBcdTA1ZTJcdTA1ZGQgYTA0IFx1MDVlN1x1MDVkNVx1MDVkMVx1MDVl
MiBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVkNFx1MDVl
MFx1MDVkZVx1MDVkNVx1MDVkYSBcdTA1ZDFcdTA1ZDlcdTA1ZDVcdTA1ZWFcdTA1ZTggXHUwNWU5
XHUwNWU5XHUwNWQ1XHUwNWQ1XHUwNWQ0IFx1MDVkY1x1MDVlOVx1MDVkM1x1MDVlOCBcdTA1ZDFc
dTA1ZDUuIiwKICAgICAgIm1vZGUiOiAicG93ZXIiLAogICAgICAicmVjb3JkIjogdHJ1ZSwKICAg
ICAgInNldHRsZV9zIjogMTUsCiAgICAgICJnZWFyIjogWwogICAgICAgICJcdTA1ZTFcdTA1ZTRc
dTA1ZTciLAogICAgICAgICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1
ZDhcdTA1ZTggQSAoXHUwNWQ2XHUwNWU4XHUwNWRkKSIsCiAgICAgICAgIlx1MDVkZVx1MDVkNVx1
MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIChcdTA1ZGVcdTA1ZWFcdTA1ZDcp
IgogICAgICBdLAogICAgICAic2V0dXAiOiBbCiAgICAgICAgIlx1MDVlMVx1MDVlNFx1MDVlNyBc
dTA1ZDNcdTA1ZThcdTA1ZGEgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUw
NWQ4XHUwNWU4IEEsIHtkb25nbGV9IFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZDBcdTA1ZDdcdTA1
ZDMsIFx1MDVkMFx1MDVlMFx1MDVkOFx1MDVlMFx1MDVkNCBcdTA1ZGVcdTA1ZDdcdTA1ZDVcdTA1
ZDFcdTA1ZThcdTA1ZWEuIgogICAgICBdLAogICAgICAicGFyYW1zIjogewogICAgICAgICJsaW5r
IjogImVzcG5vdyIsCiAgICAgICAgInNyYyI6ICJ0b25lIiwKICAgICAgICAicmF0ZSI6IDE2MDAw
LAogICAgICAgICJjb2RlYyI6ICJhZHBjbSIsCiAgICAgICAgImZyYW1lX21zIjogMjAsCiAgICAg
ICAgImNoIjogNgogICAgICB9LAogICAgICAic3dlZXAiOiB7CiAgICAgICAgImtleSI6ICJ0eHB3
ciIsCiAgICAgICAgInZhbHVlcyI6IFsKICAgICAgICAgIDIsCiAgICAgICAgICA1LAogICAgICAg
ICAgOCwKICAgICAgICAgIDExLAogICAgICAgICAgMTQsCiAgICAgICAgICAxNywKICAgICAgICAg
IDIwCiAgICAgICAgXQogICAgICB9LAogICAgICAic3RlcF9zIjogMTUsCiAgICAgICJzaWduYWwi
OiAibm9uZSIsCiAgICAgICJtZXRyaWNzIjogWwogICAgICAgICJyc3NpX2F2ZyIsCiAgICAgICAg
InJzc2lfbWluIiwKICAgICAgICAibG9zc19wY3QiLAogICAgICAgICJqaXR0ZXJfbXMiCiAgICAg
IF0sCiAgICAgICJtYW51YWwiOiBbCiAgICAgICAgIm1BX2F2ZyIsCiAgICAgICAgIlYiLAogICAg
ICAgICJub3RlcyIKICAgICAgXSwKICAgICAgInByZXAiOiBbCiAgICAgICAgewogICAgICAgICAg
InRleHQiOiAiXHUwNWRiXHUwNWQxXHUwNWQ0IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1
ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChPVVRQVVQgT0ZGKS4iLAog
ICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0
ZXh0IjogIlx1MDVkYlx1MDVkNVx1MDVkNVx1MDVkZiBcdTA1ZDFcdTA1ZTFcdTA1ZTRcdTA1ZTcg
My45MCBWIFx1MDVkNVx1MDVkNFx1MDVkMlx1MDVkMVx1MDVkY1x1MDVlYSBcdTA1ZDZcdTA1ZThc
dTA1ZGQgMC41MCBBLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAg
ICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUw
NWRlXHUwNWQ4XHUwNWU4IEE6IFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNcdTA1ZDVc
dTA1ZGQgXHUwNWRjXHUwNWU5XHUwNWU3XHUwNWUyIG1BLCBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUw
NWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVkY1x1MDVlOVx1MDVlN1x1MDVlMiBDT00uIFx1MDVk
N1x1MDVkNVx1MDVkMlx1MDVkNCBcdTA1ZTJcdTA1ZGMgbUEgREMuIiwKICAgICAgICAgICJ3YWl0
IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdc
dTA1ZDVcdTA1ZDggXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVlOVx1MDVkYyBcdTA1ZDRc
dTA1ZTFcdTA1ZTRcdTA1ZTcgKCspIFx1MDVkMFx1MDVkYyBcdTA1ZTlcdTA1ZTdcdTA1ZTIgbUEg
XHUwNWU5XHUwNWRjIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1
MDVlOCBBLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewog
ICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkZS1DT00gXHUwNWU5XHUw
NWRjIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIFx1
MDVkMFx1MDVkYyBcdTA1ZTRcdTA1ZDMgQkFUKyBcdTA1ZDFcdTA1ZDJcdTA1ZDEge21pY30uIiwK
ICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAi
dGV4dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVl
OVx1MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKFx1MjIxMikgXHUwNWQwXHUwNWRjIFx1
MDVlNFx1MDVkMyBCQVRcdTIyMTIgXHUwNWQxXHUwNWQyXHUwNWQxIHttaWN9LiIsCiAgICAgICAg
ICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAi
XHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEI6IFx1MDVk
N1x1MDVkNVx1MDVkMlx1MDVkNCBcdTA1ZTJcdTA1ZGMgViBEQy4gXHUwNWQ3XHUwNWQ1XHUwNWQ4
IFx1MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZTJcdTA1ZGMgQkFUKywgXHUwNWQ3XHUwNWQ1
XHUwNWQ4IFx1MDVlOVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZTJcdTA1ZGMgQkFUXHUyMjEyIFx1
MDVlOVx1MDVkYyB7bWljfS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAog
ICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVkM1x1MDVkMCBcdTA1ZTlcdTA1
ZDRcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWQ0XHUwNWQ3XHUwNWVhXHUwNWQ1XHUwNWRhIFx1MDVk
ZVx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZDBcdTA1ZWEge21pY30gXHUwNWRjLUJCLiIsCiAgICAg
ICAgICAid2FpdCI6ICJuZXh0IiwKICAgICAgICAgICJjYWJsZSI6ICJjdXQiCiAgICAgICAgfSwK
ICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDBcdTA1ZGQgXHUwNWRiXHUwNWQxXHUw
NWRjIFVTQiBcdTA1ZGVcdTA1ZDdcdTA1ZDVcdTA1ZDFcdTA1ZTggXHUwNWRjLXttaWN9LCBcdTA1
ZTBcdTA1ZWFcdTA1ZTcgXHUwNWQwXHUwNWQ1XHUwNWVhXHUwNWQ1LiIsCiAgICAgICAgICAid2Fp
dCI6ICJtaWNfdXNiX29mZiIsCiAgICAgICAgICAiY2FibGUiOiAicmVndWxhciIKICAgICAgICB9
LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVkM1x1MDVkY1x1MDVlNyBc
dTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1
MDVlNFx1MDVlNyAoT1VUUFVUIE9OKS4gXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUw
NWRlXHUwNWQ4XHUwNWU4IEIgXHUwNWU2XHUwNWU4XHUwNWQ5XHUwNWRhIFx1MDVkY1x1MDVkNFx1
MDVlOFx1MDVkMFx1MDVkNVx1MDVlYSAzLjg1IFx1MDVlMlx1MDVkMyAzLjk1IFYuIiwKICAgICAg
ICAgICJ3YWl0IjogIm1pY191c2Jfb24iLAogICAgICAgICAgImNhYmxlIjogImN1dCIKICAgICAg
ICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVkM1x1MDVkY1x1MDVl
NyBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVl
MVx1MDVlNFx1MDVlNyAoT1VUUFVUIE9OKS4gXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5
XHUwNWRlXHUwNWQ4XHUwNWU4IEIgXHUwNWU2XHUwNWU4XHUwNWQ5XHUwNWRhIFx1MDVkY1x1MDVk
NFx1MDVlOFx1MDVkMFx1MDVkNVx1MDVlYSAzLjg1IFx1MDVlMlx1MDVkMyAzLjk1IFYuIiwKICAg
ICAgICAgICJ3YWl0IjogIm5leHQiLAogICAgICAgICAgImNhYmxlIjogInJlZ3VsYXIiCiAgICAg
ICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUw
NWU5XHUwNWQ0XHUwNWQwXHUwNWUwXHUwNWQ4XHUwNWUwXHUwNWQ0IFx1MDVkNFx1MDVkN1x1MDVk
OVx1MDVlNlx1MDVkNVx1MDVlMFx1MDVkOVx1MDVlYSBcdTA1ZGVcdTA1ZDdcdTA1ZDVcdTA1ZDFc
dTA1ZThcdTA1ZWEgXHUwNWRjLXttaWN9IChcdTA1ZGVcdTA1ZDdcdTA1ZDFcdTA1ZTggVS5GTCBc
dTA1ZGNcdTA1ZDdcdTA1ZDVcdTA1ZTUgXHUwNWUyXHUwNWQzIFx1MDVkNFx1MDVlMVx1MDVkNVx1
MDVlMykuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAg
ICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZTBcdTA1ZDcgXHUwNWQwXHUwNWVhIHttaWN9IDEg
XHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkZS17ZG9uZ2xlfSwgXHUwNWU5XHUwNWUwXHUwNWQ5XHUw
NWQ0XHUwNWRkIFx1MDVlMlx1MDVkYyBcdTA1ZDRcdTA1ZTlcdTA1ZDVcdTA1ZGNcdTA1ZDdcdTA1
ZGYsIFx1MDVkMVx1MDVkY1x1MDVkOSBcdTA1ZDdcdTA1ZTRcdTA1ZTZcdTA1ZDlcdTA1ZGQgXHUw
NWQxXHUwNWQ5XHUwNWUwXHUwNWQ5XHUwNWQ0XHUwNWRkLiIsCiAgICAgICAgICAid2FpdCI6ICJu
ZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImVhY2giOiBbCiAgICAgICAgewogICAgICAg
ICAgInRleHQiOiAiXHUwNWQxXHUwNWQ2XHUwNWRlXHUwNWRmIFx1MDVkNFx1MDVkNFx1MDVlN1x1
MDVkY1x1MDVkOFx1MDVkNCBcdTA1ZDRcdTA1ZTFcdTA1ZWFcdTA1ZGJcdTA1ZGMgXHUwNWUyXHUw
NWRjIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIFx1
MDVkNVx1MDVkNlx1MDVkYlx1MDVkNVx1MDVlOCBcdTA1ZTJcdTA1ZThcdTA1ZGEgXHUwNWRlXHUw
NWRlXHUwNWQ1XHUwNWU2XHUwNWUyLiBcdTA1ZDFcdTA1ZTFcdTA1ZDVcdTA1ZTMgXHUwNWQ0XHUw
NWU3XHUwNWRjXHUwNWQzIFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNSAobUEpIFx1MDVkNVx1MDVk
MFx1MDVlYSBcdTA1ZDRcdTA1ZGVcdTA1ZWFcdTA1ZDcgXHUwNWRlXHUwNWRlXHUwNWQ1XHUwNWRj
XHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIgKFYpLiIsCiAgICAgICAgICAid2FpdCI6
ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImZpbmlzaCI6IFtdCiAgICB9LAogICAg
ewogICAgICAiaWQiOiAiYTAxLXJhbmdlLWVzcG5vdyIsCiAgICAgICJzdGFnZSI6IDUsCiAgICAg
ICJ0aXRsZSI6ICJcdTA1ZDhcdTA1ZDVcdTA1ZDVcdTA1ZDcgXHUwNWU3XHUwNWQ1IFx1MDVlOFx1
MDVkMFx1MDVkOVx1MDVkOVx1MDVkNDogRVNQLU5PVyIsCiAgICAgICJ3aHkiOiAiXHUwNWQ5XHUw
NWUyXHUwNWQzIFx1MDVkNFx1MDVkZVx1MDVkNVx1MDVlNlx1MDVlOCBcdTA1ZDRcdTA1ZDVcdTA1
ZDAgMTAgXHUwNWUyXHUwNWQzIDE1IFx1MDVkZVx1MDVkOFx1MDVlOC4gXHUwNWRlXHUwNWQ1XHUw
NWQzXHUwNWQzIFJTU0kgXHUwNWQ1XHUwNWQwXHUwNWQ1XHUwNWQxXHUwNWQzXHUwNWRmIFx1MDVk
MVx1MDVkYlx1MDVkYyBcdTA1ZGVcdTA1ZThcdTA1ZDdcdTA1ZTcgXHUwNWUyXHUwNWQzIDIwIFx1
MDVkZVx1MDVkOFx1MDVlOC4iLAogICAgICAibW9kZSI6ICJyYWRpbyIsCiAgICAgICJyZWNvcmQi
OiB0cnVlLAogICAgICAic2V0dGxlX3MiOiA1LAogICAgICAiZ2VhciI6IFsKICAgICAgICAiXHUw
NWUxXHUwNWQ1XHUwNWRjXHUwNWRjXHUwNWVhIExpUG8gXHUwNWU3XHUwNWQ4XHUwNWUwXHUwNWQ0
IiwKICAgICAgICAiXHUwNWUxXHUwNWU4XHUwNWQ4IFx1MDVkZVx1MDVkM1x1MDVkOVx1MDVkM1x1
MDVkNCIsCiAgICAgICAgIlx1MDVkN1x1MDVlNlx1MDVkNVx1MDVkMVx1MDVkNCBcdTA1ZDBcdTA1
ZDUgXHUwNWRiXHUwNWQ5XHUwNWUxXHUwNWQwIgogICAgICBdLAogICAgICAic2V0dXAiOiBbCiAg
ICAgICAgInttaWN9IFx1MDVlMlx1MDVkYyBcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZWEg
TGlQbywgXHUwNWUwXHUwNWUyIFx1MDVkMVx1MDVkZVx1MDVlMVx1MDVkM1x1MDVlOFx1MDVkNVx1
MDVkZiBcdTA1ZDBcdTA1ZDUgXHUwNWQxXHUwNWQ3XHUwNWQ1XHUwNWU1LiB7ZG9uZ2xlfSBcdTA1
ZDEtQkIgXHUwNWRjXHUwNWQwIFx1MDVkNlx1MDVkNi4iCiAgICAgIF0sCiAgICAgICJwYXJhbXMi
OiB7CiAgICAgICAgImxpbmsiOiAiZXNwbm93IiwKICAgICAgICAic3JjIjogInRvbmUiLAogICAg
ICAgICJyYXRlIjogMTYwMDAsCiAgICAgICAgImNvZGVjIjogImFkcGNtIiwKICAgICAgICAiZnJh
bWVfbXMiOiAyMCwKICAgICAgICAidHhwd3IiOiAyMCwKICAgICAgICAiY2giOiA2CiAgICAgIH0s
CiAgICAgICJzd2VlcCI6IG51bGwsCiAgICAgICJtYW51YWxfc3dlZXAiOiB7CiAgICAgICAgImZp
ZWxkIjogImRpc3RhbmNlX20iLAogICAgICAgICJ2YWx1ZXMiOiBbCiAgICAgICAgICAxLAogICAg
ICAgICAgNSwKICAgICAgICAgIDEwLAogICAgICAgICAgMTUsCiAgICAgICAgICAyMAogICAgICAg
IF0KICAgICAgfSwKICAgICAgInN0ZXBfcyI6IDIwLAogICAgICAic2lnbmFsIjogIm5vbmUiLAog
ICAgICAibWV0cmljcyI6IFsKICAgICAgICAicnNzaV9hdmciLAogICAgICAgICJyc3NpX21pbiIs
CiAgICAgICAgImxvc3NfcGN0IiwKICAgICAgICAiZHJvcG91dHMiLAogICAgICAgICJkcm9wb3V0
X21heF9tcyIsCiAgICAgICAgImppdHRlcl9tcyIKICAgICAgXSwKICAgICAgIm1hbnVhbCI6IFsK
ICAgICAgICAiZGlzdGFuY2VfbSIsCiAgICAgICAgInJhdGluZyIsCiAgICAgICAgIm5vdGVzIgog
ICAgICBdLAogICAgICAicHJlcCI6IFsKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1
ZTBcdTA1ZWFcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZDQtVVNC
IFx1MDVkZS17bWljfS4iLAogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vZmYiCiAgICAgICAg
fSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZTBcdTA1ZWFcdTA1ZTcgXHUwNWQw
XHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZGUte21pY30gKFx1MDVkMFx1MDVk
ZCBcdTA1ZGVcdTA1ZDdcdTA1ZDVcdTA1ZDFcdTA1ZTgpLiIsCiAgICAgICAgICAid2FpdCI6ICJu
ZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQx
XHUwNWU4IFx1MDVlMVx1MDVkNVx1MDVkY1x1MDVkY1x1MDVlYSBMaVBvIFx1MDVkOFx1MDVlMlx1
MDVkNVx1MDVlMFx1MDVkNCAoXHUwNWRlXHUwNWUyXHUwNWRjIDMuOCBWKSBcdTA1ZGMte21pY306
IFx1MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZGMtQkFUKywgXHUwNWU5XHUwNWQ3XHUwNWQ1
XHUwNWU4IFx1MDVkYy1CQVRcdTIyMTIuIiwKICAgICAgICAgICJ3YWl0IjogIm1pY19saW5rIgog
ICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ1XHUwNWQzXHUwNWQw
IFx1MDVlOVx1MDVkNFx1MDVkMFx1MDVlMFx1MDVkOFx1MDVlMFx1MDVkNCBcdTA1ZDRcdTA1ZDdc
dTA1ZDlcdTA1ZTZcdTA1ZDVcdTA1ZTBcdTA1ZDlcdTA1ZWEgXHUwNWRlXHUwNWQ3XHUwNWQ1XHUw
NWQxXHUwNWU4XHUwNWVhIFx1MDVkYy17bWljfSAoXHUwNWRlXHUwNWQ3XHUwNWQxXHUwNWU4IFUu
RkwgXHUwNWRjXHUwNWQ3XHUwNWQ1XHUwNWU1IFx1MDVlMlx1MDVkMyBcdTA1ZDRcdTA1ZTFcdTA1
ZDVcdTA1ZTMpLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAg
ewogICAgICAgICAgInRleHQiOiAiXHUwNWU5XHUwNWQ5XHUwNWRkIFx1MDVkMFx1MDVlYSBCQiBc
dTA1ZDFcdTA1ZGVcdTA1ZTdcdTA1ZDVcdTA1ZGQgXHUwNWU3XHUwNWQxXHUwNWQ1XHUwNWUyIFx1
MDVkMVx1MDVlN1x1MDVlNlx1MDVkNCBcdTA1ZDRcdTA1ZGVcdTA1ZTFcdTA1ZDNcdTA1ZThcdTA1
ZDVcdTA1ZGYsIHtkb25nbGV9IFx1MDVkZVx1MDVkN1x1MDVkNVx1MDVkMVx1MDVlOCBcdTA1ZDFc
dTA1ZDUgXHUwNWQ1XHUwNWRlXHUwNWQ1XHUwNWQyXHUwNWQxXHUwNWQ0IDEgXHUwNWRlXHUwNWQ4
XHUwNWU4LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAg
ICAgImVhY2giOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWUwXHUw
NWQ3IFx1MDVkMFx1MDVlYSB7bWljfSB7dmFsdWV9IFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZGUt
e2RvbmdsZX0sIFx1MDVkMVx1MDVkMlx1MDVkNVx1MDVkMVx1MDVkNCAxIFx1MDVkZVx1MDVkOFx1
MDVlOCAoXHUwNWRiXHUwNWQ5XHUwNWUxXHUwNWQwIFx1MDVkMFx1MDVkNSBcdTA1ZDdcdTA1ZTZc
dTA1ZDVcdTA1ZDFcdTA1ZDQpLCBcdTA1ZDBcdTA1ZTBcdTA1ZDhcdTA1ZTBcdTA1ZDQgXHUwNWQw
XHUwNWUwXHUwNWRiXHUwNWQ5XHUwNWVhLiBcdTA1ZGVcdTA1ZDNcdTA1ZDVcdTA1ZDMgXHUwNWQx
XHUwNWUxXHUwNWU4XHUwNWQ4LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0s
CiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQ2XHUwNWQ1XHUwNWU4IFx1
MDVkYy1CQiBcdTA1ZDVcdTA1ZGNcdTA1ZDdcdTA1ZTUgXCJcdTA1ZDRcdTA1ZDFcdTA1ZDBcIi4g
XHUwNWQwXHUwNWQ3XHUwNWU4XHUwNWQ5IFx1MDVkNFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkOFx1
MDVkNCBcdTA1ZDRcdTA1ZDBcdTA1ZDZcdTA1ZGYgXHUwNWQ1XHUwNWVhXHUwNWRmIFx1MDVlNlx1
MDVkOVx1MDVkNVx1MDVkZiAxIFx1MDVlMlx1MDVkMyA1IFx1MDVkY1x1MDVlNFx1MDVkOSBcdTA1
ZDRcdTA1ZTdcdTA1ZDhcdTA1ZDlcdTA1ZTJcdTA1ZDVcdTA1ZWEuIiwKICAgICAgICAgICJ3YWl0
IjogIm5leHQiCiAgICAgICAgfQogICAgICBdLAogICAgICAiZmluaXNoIjogWwogICAgICAgIHsK
ICAgICAgICAgICJ0ZXh0IjogIlx1MDVlMFx1MDVlYVx1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ0
XHUwNWUxXHUwNWQ1XHUwNWRjXHUwNWRjXHUwNWQ0IFx1MDVkZS17bWljfSBcdTA1ZDVcdTA1ZDRc
dTA1ZDdcdTA1ZDZcdTA1ZTggXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyBc
dTA1ZGNcdTA1ZTRcdTA1ZDNcdTA1ZDlcdTA1ZGQgXHUwNWRjXHUwNWU0XHUwNWUwXHUwNWQ5IFx1
MDVkNFx1MDVkMVx1MDVkM1x1MDVkOVx1MDVlN1x1MDVkNCBcdTA1ZDRcdTA1ZDFcdTA1ZDBcdTA1
ZDQuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfQogICAgICBdCiAgICB9LAog
ICAgewogICAgICAiaWQiOiAiYTAyLXJhbmdlLXVkcCIsCiAgICAgICJzdGFnZSI6IDUsCiAgICAg
ICJ0aXRsZSI6ICJcdTA1ZDhcdTA1ZDVcdTA1ZDVcdTA1ZDcgXHUwNWU3XHUwNWQ1IFx1MDVlOFx1
MDVkMFx1MDVkOVx1MDVkOVx1MDVkNDogV2lGaSBVRFAiLAogICAgICAid2h5IjogIlx1MDVkMFx1
MDVkNVx1MDVlYVx1MDVkNSBcdTA1ZGVcdTA1ZTFcdTA1ZGNcdTA1ZDVcdTA1ZGMgXHUwNWRiXHUw
NWRlXHUwNWQ1IGEwMSBcdTA1ZTJcdTA1ZGQgV2lGaSBVRFAsIFx1MDVkY1x1MDVkNFx1MDVlOVx1
MDVkNVx1MDVkNVx1MDVkMFx1MDVkNCBcdTA1ZDlcdTA1ZTlcdTA1ZDlcdTA1ZThcdTA1ZDQgXHUw
NWQxXHUwNWQ5XHUwNWRmIFx1MDVkNFx1MDVlN1x1MDVkOVx1MDVlOVx1MDVkNVx1MDVlOFx1MDVk
OVx1MDVkZCBcdTA1ZDFcdTA1ZDhcdTA1ZDVcdTA1ZDVcdTA1ZDcuIiwKICAgICAgIm1vZGUiOiAi
cmFkaW8iLAogICAgICAicmVjb3JkIjogdHJ1ZSwKICAgICAgInNldHRsZV9zIjogNSwKICAgICAg
ImdlYXIiOiBbCiAgICAgICAgIlx1MDVlMVx1MDVkNVx1MDVkY1x1MDVkY1x1MDVlYSBMaVBvIFx1
MDVlN1x1MDVkOFx1MDVlMFx1MDVkNCIsCiAgICAgICAgIlx1MDVlMVx1MDVlOFx1MDVkOCBcdTA1
ZGVcdTA1ZDNcdTA1ZDlcdTA1ZDNcdTA1ZDQiLAogICAgICAgICJcdTA1ZDdcdTA1ZTZcdTA1ZDVc
dTA1ZDFcdTA1ZDQgXHUwNWQwXHUwNWQ1IFx1MDVkYlx1MDVkOVx1MDVlMVx1MDVkMCIKICAgICAg
XSwKICAgICAgInNldHVwIjogWwogICAgICAgICJ7bWljfSBcdTA1ZTJcdTA1ZGMgXHUwNWUxXHUw
NWQ1XHUwNWRjXHUwNWRjXHUwNWVhIExpUG8sIFx1MDVlMFx1MDVlMiBcdTA1ZDFcdTA1ZGVcdTA1
ZTFcdTA1ZDNcdTA1ZThcdTA1ZDVcdTA1ZGYgXHUwNWQwXHUwNWQ1IFx1MDVkMVx1MDVkN1x1MDVk
NVx1MDVlNS4ge2RvbmdsZX0gXHUwNWQxLUJCIFx1MDVkY1x1MDVkMCBcdTA1ZDZcdTA1ZDYuIgog
ICAgICBdLAogICAgICAicGFyYW1zIjogewogICAgICAgICJsaW5rIjogInVkcCIsCiAgICAgICAg
InNyYyI6ICJ0b25lIiwKICAgICAgICAicmF0ZSI6IDE2MDAwLAogICAgICAgICJjb2RlYyI6ICJh
ZHBjbSIsCiAgICAgICAgImZyYW1lX21zIjogMjAsCiAgICAgICAgInR4cHdyIjogMjAsCiAgICAg
ICAgImNoIjogNiwKICAgICAgICAid2lmaV9wcyI6ICJub25lIgogICAgICB9LAogICAgICAic3dl
ZXAiOiBudWxsLAogICAgICAibWFudWFsX3N3ZWVwIjogewogICAgICAgICJmaWVsZCI6ICJkaXN0
YW5jZV9tIiwKICAgICAgICAidmFsdWVzIjogWwogICAgICAgICAgMSwKICAgICAgICAgIDUsCiAg
ICAgICAgICAxMCwKICAgICAgICAgIDE1LAogICAgICAgICAgMjAKICAgICAgICBdCiAgICAgIH0s
CiAgICAgICJzdGVwX3MiOiAyMCwKICAgICAgInNpZ25hbCI6ICJub25lIiwKICAgICAgIm1ldHJp
Y3MiOiBbCiAgICAgICAgInJzc2lfYXZnIiwKICAgICAgICAicnNzaV9taW4iLAogICAgICAgICJs
b3NzX3BjdCIsCiAgICAgICAgImRyb3BvdXRzIiwKICAgICAgICAiZHJvcG91dF9tYXhfbXMiLAog
ICAgICAgICJqaXR0ZXJfbXMiLAogICAgICAgICJydHRfbXMiCiAgICAgIF0sCiAgICAgICJtYW51
YWwiOiBbCiAgICAgICAgImRpc3RhbmNlX20iLAogICAgICAgICJyYXRpbmciLAogICAgICAgICJu
b3RlcyIKICAgICAgXSwKICAgICAgInByZXAiOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQi
OiAiXHUwNWUwXHUwNWVhXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUw
NWQ0LVVTQiBcdTA1ZGUte21pY30uIiwKICAgICAgICAgICJ3YWl0IjogIm1pY191c2Jfb2ZmIgog
ICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWUwXHUwNWVhXHUwNWU3
IFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUwNWRlLXttaWN9IChcdTA1
ZDBcdTA1ZGQgXHUwNWRlXHUwNWQ3XHUwNWQ1XHUwNWQxXHUwNWU4KS4iLAogICAgICAgICAgIndh
aXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVk
N1x1MDVkMVx1MDVlOCBcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZWEgTGlQbyBcdTA1ZDhc
dTA1ZTJcdTA1ZDVcdTA1ZTBcdTA1ZDQgKFx1MDVkZVx1MDVlMlx1MDVkYyAzLjggVikgXHUwNWRj
LXttaWN9OiBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWRjLUJBVCssIFx1MDVlOVx1MDVk
N1x1MDVkNVx1MDVlOCBcdTA1ZGMtQkFUXHUyMjEyLiIsCiAgICAgICAgICAid2FpdCI6ICJtaWNf
bGluayIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVk
M1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZDBcdTA1ZTBcdTA1ZDhcdTA1ZTBcdTA1ZDQgXHUwNWQ0
XHUwNWQ3XHUwNWQ5XHUwNWU2XHUwNWQ1XHUwNWUwXHUwNWQ5XHUwNWVhIFx1MDVkZVx1MDVkN1x1
MDVkNVx1MDVkMVx1MDVlOFx1MDVlYSBcdTA1ZGMte21pY30gKFx1MDVkZVx1MDVkN1x1MDVkMVx1
MDVlOCBVLkZMIFx1MDVkY1x1MDVkN1x1MDVkNVx1MDVlNSBcdTA1ZTJcdTA1ZDMgXHUwNWQ0XHUw
NWUxXHUwNWQ1XHUwNWUzKS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAog
ICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVlOVx1MDVkOVx1MDVkZCBcdTA1ZDBcdTA1
ZWEgQkIgXHUwNWQxXHUwNWRlXHUwNWU3XHUwNWQ1XHUwNWRkIFx1MDVlN1x1MDVkMVx1MDVkNVx1
MDVlMiBcdTA1ZDFcdTA1ZTdcdTA1ZTZcdTA1ZDQgXHUwNWQ0XHUwNWRlXHUwNWUxXHUwNWQzXHUw
NWU4XHUwNWQ1XHUwNWRmLCB7ZG9uZ2xlfSBcdTA1ZGVcdTA1ZDdcdTA1ZDVcdTA1ZDFcdTA1ZTgg
XHUwNWQxXHUwNWQ1IFx1MDVkNVx1MDVkZVx1MDVkNVx1MDVkMlx1MDVkMVx1MDVkNCAxIFx1MDVk
ZVx1MDVkOFx1MDVlOC4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAg
IF0sCiAgICAgICJlYWNoIjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1
MDVlMFx1MDVkNyBcdTA1ZDBcdTA1ZWEge21pY30ge3ZhbHVlfSBcdTA1ZGVcdTA1ZDhcdTA1ZTgg
XHUwNWRlLXtkb25nbGV9LCBcdTA1ZDFcdTA1ZDJcdTA1ZDVcdTA1ZDFcdTA1ZDQgMSBcdTA1ZGVc
dTA1ZDhcdTA1ZTggKFx1MDVkYlx1MDVkOVx1MDVlMVx1MDVkMCBcdTA1ZDBcdTA1ZDUgXHUwNWQ3
XHUwNWU2XHUwNWQ1XHUwNWQxXHUwNWQ0KSwgXHUwNWQwXHUwNWUwXHUwNWQ4XHUwNWUwXHUwNWQ0
IFx1MDVkMFx1MDVlMFx1MDVkYlx1MDVkOVx1MDVlYS4gXHUwNWRlXHUwNWQzXHUwNWQ1XHUwNWQz
IFx1MDVkMVx1MDVlMVx1MDVlOFx1MDVkOC4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAg
ICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkNlx1MDVkNVx1
MDVlOCBcdTA1ZGMtQkIgXHUwNWQ1XHUwNWRjXHUwNWQ3XHUwNWU1IFwiXHUwNWQ0XHUwNWQxXHUw
NWQwXCIuIFx1MDVkMFx1MDVkN1x1MDVlOFx1MDVkOSBcdTA1ZDRcdTA1ZDRcdTA1ZTdcdTA1ZGNc
dTA1ZDhcdTA1ZDQgXHUwNWQ0XHUwNWQwXHUwNWQ2XHUwNWRmIFx1MDVkNVx1MDVlYVx1MDVkZiBc
dTA1ZTZcdTA1ZDlcdTA1ZDVcdTA1ZGYgMSBcdTA1ZTJcdTA1ZDMgNSBcdTA1ZGNcdTA1ZTRcdTA1
ZDkgXHUwNWQ0XHUwNWU3XHUwNWQ4XHUwNWQ5XHUwNWUyXHUwNWQ1XHUwNWVhLiIsCiAgICAgICAg
ICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImZpbmlzaCI6IFsKICAg
ICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZTBcdTA1ZWFcdTA1ZTcgXHUwNWQwXHUwNWVh
IFx1MDVkNFx1MDVlMVx1MDVkNVx1MDVkY1x1MDVkY1x1MDVkNCBcdTA1ZGUte21pY30gXHUwNWQ1
XHUwNWQ0XHUwNWQ3XHUwNWQ2XHUwNWU4IFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRc
dTA1ZTcgXHUwNWRjXHUwNWU0XHUwNWQzXHUwNWQ5XHUwNWRkIFx1MDVkY1x1MDVlNFx1MDVlMFx1
MDVkOSBcdTA1ZDRcdTA1ZDFcdTA1ZDNcdTA1ZDlcdTA1ZTdcdTA1ZDQgXHUwNWQ0XHUwNWQxXHUw
NWQwXHUwNWQ0LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXQog
ICAgfSwKICAgIHsKICAgICAgImlkIjogImEwMy1yYW5nZS1ibGUiLAogICAgICAic3RhZ2UiOiA1
LAogICAgICAidGl0bGUiOiAiXHUwNWQ4XHUwNWQ1XHUwNWQ1XHUwNWQ3IFx1MDVlN1x1MDVkNSBc
dTA1ZThcdTA1ZDBcdTA1ZDlcdTA1ZDlcdTA1ZDQ6IEJMRSAyTSIsCiAgICAgICJ3aHkiOiAiQkxF
IFx1MDVkN1x1MDVkNVx1MDVlMVx1MDVkYSBcdTA1ZDZcdTA1ZThcdTA1ZGQ7IFx1MDVkNFx1MDVl
OVx1MDVkMFx1MDVkY1x1MDVkNCBcdTA1ZDBcdTA1ZGQgXHUwNWQ0XHUwNWQ1XHUwNWQwIFx1MDVk
ZVx1MDVkN1x1MDVkNlx1MDVkOVx1MDVlNyAxMCBcdTA1ZTJcdTA1ZDMgMTUgXHUwNWRlXHUwNWQ4
XHUwNWU4IFx1MDVkMS02NCBrYnBzLiIsCiAgICAgICJtb2RlIjogInJhZGlvIiwKICAgICAgInJl
Y29yZCI6IHRydWUsCiAgICAgICJzZXR0bGVfcyI6IDUsCiAgICAgICJnZWFyIjogWwogICAgICAg
ICJcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZWEgTGlQbyBcdTA1ZTdcdTA1ZDhcdTA1ZTBc
dTA1ZDQiLAogICAgICAgICJcdTA1ZTFcdTA1ZThcdTA1ZDggXHUwNWRlXHUwNWQzXHUwNWQ5XHUw
NWQzXHUwNWQ0IiwKICAgICAgICAiXHUwNWQ3XHUwNWU2XHUwNWQ1XHUwNWQxXHUwNWQ0IFx1MDVk
MFx1MDVkNSBcdTA1ZGJcdTA1ZDlcdTA1ZTFcdTA1ZDAiCiAgICAgIF0sCiAgICAgICJzZXR1cCI6
IFsKICAgICAgICAie21pY30gXHUwNWUyXHUwNWRjIFx1MDVlMVx1MDVkNVx1MDVkY1x1MDVkY1x1
MDVlYSBMaVBvLCBcdTA1ZTBcdTA1ZTIgXHUwNWQxXHUwNWRlXHUwNWUxXHUwNWQzXHUwNWU4XHUw
NWQ1XHUwNWRmIFx1MDVkMFx1MDVkNSBcdTA1ZDFcdTA1ZDdcdTA1ZDVcdTA1ZTUuIHtkb25nbGV9
IFx1MDVkMS1CQiBcdTA1ZGNcdTA1ZDAgXHUwNWQ2XHUwNWQ2LiIKICAgICAgXSwKICAgICAgInBh
cmFtcyI6IHsKICAgICAgICAibGluayI6ICJibGUiLAogICAgICAgICJzcmMiOiAidG9uZSIsCiAg
ICAgICAgInJhdGUiOiAxNjAwMCwKICAgICAgICAiY29kZWMiOiAiYWRwY20iLAogICAgICAgICJm
cmFtZV9tcyI6IDIwLAogICAgICAgICJ0eHB3ciI6IDIwLAogICAgICAgICJibGVfcGh5IjogIjJt
IgogICAgICB9LAogICAgICAic3dlZXAiOiBudWxsLAogICAgICAibWFudWFsX3N3ZWVwIjogewog
ICAgICAgICJmaWVsZCI6ICJkaXN0YW5jZV9tIiwKICAgICAgICAidmFsdWVzIjogWwogICAgICAg
ICAgMSwKICAgICAgICAgIDUsCiAgICAgICAgICAxMCwKICAgICAgICAgIDE1LAogICAgICAgICAg
MjAKICAgICAgICBdCiAgICAgIH0sCiAgICAgICJzdGVwX3MiOiAyMCwKICAgICAgInNpZ25hbCI6
ICJub25lIiwKICAgICAgIm1ldHJpY3MiOiBbCiAgICAgICAgInJzc2lfYXZnIiwKICAgICAgICAi
cnNzaV9taW4iLAogICAgICAgICJsb3NzX3BjdCIsCiAgICAgICAgImRyb3BvdXRzIiwKICAgICAg
ICAiZHJvcG91dF9tYXhfbXMiLAogICAgICAgICJqaXR0ZXJfbXMiCiAgICAgIF0sCiAgICAgICJt
YW51YWwiOiBbCiAgICAgICAgImRpc3RhbmNlX20iLAogICAgICAgICJyYXRpbmciLAogICAgICAg
ICJub3RlcyIKICAgICAgXSwKICAgICAgInByZXAiOiBbCiAgICAgICAgewogICAgICAgICAgInRl
eHQiOiAiXHUwNWUwXHUwNWVhXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZGJcdTA1ZDFcdTA1ZGMg
XHUwNWQ0LVVTQiBcdTA1ZGUte21pY30uIiwKICAgICAgICAgICJ3YWl0IjogIm1pY191c2Jfb2Zm
IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWUwXHUwNWVhXHUw
NWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUwNWRlLXttaWN9IChc
dTA1ZDBcdTA1ZGQgXHUwNWRlXHUwNWQ3XHUwNWQ1XHUwNWQxXHUwNWU4KS4iLAogICAgICAgICAg
IndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1
MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZWEgTGlQbyBcdTA1
ZDhcdTA1ZTJcdTA1ZDVcdTA1ZTBcdTA1ZDQgKFx1MDVkZVx1MDVlMlx1MDVkYyAzLjggVikgXHUw
NWRjLXttaWN9OiBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWRjLUJBVCssIFx1MDVlOVx1
MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZGMtQkFUXHUyMjEyLiIsCiAgICAgICAgICAid2FpdCI6ICJt
aWNfbGluayIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1
MDVkM1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZDBcdTA1ZTBcdTA1ZDhcdTA1ZTBcdTA1ZDQgXHUw
NWQ0XHUwNWQ3XHUwNWQ5XHUwNWU2XHUwNWQ1XHUwNWUwXHUwNWQ5XHUwNWVhIFx1MDVkZVx1MDVk
N1x1MDVkNVx1MDVkMVx1MDVlOFx1MDVlYSBcdTA1ZGMte21pY30gKFx1MDVkZVx1MDVkN1x1MDVk
MVx1MDVlOCBVLkZMIFx1MDVkY1x1MDVkN1x1MDVkNVx1MDVlNSBcdTA1ZTJcdTA1ZDMgXHUwNWQ0
XHUwNWUxXHUwNWQ1XHUwNWUzKS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9
LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVlOVx1MDVkOVx1MDVkZCBcdTA1ZDBc
dTA1ZWEgQkIgXHUwNWQxXHUwNWRlXHUwNWU3XHUwNWQ1XHUwNWRkIFx1MDVlN1x1MDVkMVx1MDVk
NVx1MDVlMiBcdTA1ZDFcdTA1ZTdcdTA1ZTZcdTA1ZDQgXHUwNWQ0XHUwNWRlXHUwNWUxXHUwNWQz
XHUwNWU4XHUwNWQ1XHUwNWRmLCB7ZG9uZ2xlfSBcdTA1ZGVcdTA1ZDdcdTA1ZDVcdTA1ZDFcdTA1
ZTggXHUwNWQxXHUwNWQ1IFx1MDVkNVx1MDVkZVx1MDVkNVx1MDVkMlx1MDVkMVx1MDVkNCAxIFx1
MDVkZVx1MDVkOFx1MDVlOC4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAg
ICAgIF0sCiAgICAgICJlYWNoIjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVk
NFx1MDVlMFx1MDVkNyBcdTA1ZDBcdTA1ZWEge21pY30ge3ZhbHVlfSBcdTA1ZGVcdTA1ZDhcdTA1
ZTggXHUwNWRlLXtkb25nbGV9LCBcdTA1ZDFcdTA1ZDJcdTA1ZDVcdTA1ZDFcdTA1ZDQgMSBcdTA1
ZGVcdTA1ZDhcdTA1ZTggKFx1MDVkYlx1MDVkOVx1MDVlMVx1MDVkMCBcdTA1ZDBcdTA1ZDUgXHUw
NWQ3XHUwNWU2XHUwNWQ1XHUwNWQxXHUwNWQ0KSwgXHUwNWQwXHUwNWUwXHUwNWQ4XHUwNWUwXHUw
NWQ0IFx1MDVkMFx1MDVlMFx1MDVkYlx1MDVkOVx1MDVlYS4gXHUwNWRlXHUwNWQzXHUwNWQ1XHUw
NWQzIFx1MDVkMVx1MDVlMVx1MDVlOFx1MDVkOC4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIK
ICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkNlx1MDVk
NVx1MDVlOCBcdTA1ZGMtQkIgXHUwNWQ1XHUwNWRjXHUwNWQ3XHUwNWU1IFwiXHUwNWQ0XHUwNWQx
XHUwNWQwXCIuIFx1MDVkMFx1MDVkN1x1MDVlOFx1MDVkOSBcdTA1ZDRcdTA1ZDRcdTA1ZTdcdTA1
ZGNcdTA1ZDhcdTA1ZDQgXHUwNWQ0XHUwNWQwXHUwNWQ2XHUwNWRmIFx1MDVkNVx1MDVlYVx1MDVk
ZiBcdTA1ZTZcdTA1ZDlcdTA1ZDVcdTA1ZGYgMSBcdTA1ZTJcdTA1ZDMgNSBcdTA1ZGNcdTA1ZTRc
dTA1ZDkgXHUwNWQ0XHUwNWU3XHUwNWQ4XHUwNWQ5XHUwNWUyXHUwNWQ1XHUwNWVhLiIsCiAgICAg
ICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImZpbmlzaCI6IFsK
ICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZTBcdTA1ZWFcdTA1ZTcgXHUwNWQwXHUw
NWVhIFx1MDVkNFx1MDVlMVx1MDVkNVx1MDVkY1x1MDVkY1x1MDVkNCBcdTA1ZGUte21pY30gXHUw
NWQ1XHUwNWQ0XHUwNWQ3XHUwNWQ2XHUwNWU4IFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1
ZTRcdTA1ZTcgXHUwNWRjXHUwNWU0XHUwNWQzXHUwNWQ5XHUwNWRkIFx1MDVkY1x1MDVlNFx1MDVl
MFx1MDVkOSBcdTA1ZDRcdTA1ZDFcdTA1ZDNcdTA1ZDlcdTA1ZTdcdTA1ZDQgXHUwNWQ0XHUwNWQx
XHUwNWQwXHUwNWQ0LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAg
XQogICAgfSwKICAgIHsKICAgICAgImlkIjogImEwNC10eHB3ci0xMG0iLAogICAgICAic3RhZ2Ui
OiA1LAogICAgICAidGl0bGUiOiAiXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVlOVx1MDVk
OVx1MDVkM1x1MDVkNVx1MDVlOCBcdTA1ZDEtMTAgXHUwNWRlXHUwNWQ4XHUwNWU4IiwKICAgICAg
IndoeSI6ICJcdTA1ZDRcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUwNWQ0XHUwNWUwXHUwNWRl
XHUwNWQ1XHUwNWRhIFx1MDVkMVx1MDVkOVx1MDVkNVx1MDVlYVx1MDVlOCBcdTA1ZTlcdTA1ZTJc
dTA1ZDVcdTA1ZDMgXHUwNWRlXHUwNWQ3XHUwNWQ2XHUwNWQ5XHUwNWU3IFx1MDVkMFx1MDVlYSBc
dTA1ZDRcdTA1ZTdcdTA1ZDlcdTA1ZTlcdTA1ZDVcdTA1ZTggXHUwNWQxLTEwIFx1MDVkZVx1MDVk
OFx1MDVlOC4gXHUwNWQ2XHUwNWQ0IFx1MDVkNFx1MDVkN1x1MDVkOVx1MDVlMVx1MDVkYlx1MDVk
NVx1MDVkZiBcdTA1ZDFcdTA1ZDZcdTA1ZThcdTA1ZGQgXHUwNWQxXHUwNWRjXHUwNWQ5IFx1MDVk
Y1x1MDVkMFx1MDVkMVx1MDVkMyBcdTA1ZDBcdTA1ZDVcdTA1ZDNcdTA1ZDlcdTA1ZDUuIiwKICAg
ICAgIm1vZGUiOiAicmFkaW8iLAogICAgICAicmVjb3JkIjogdHJ1ZSwKICAgICAgInNldHRsZV9z
IjogMTUsCiAgICAgICJnZWFyIjogWwogICAgICAgICJcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNc
dTA1ZWEgTGlQbyBcdTA1ZTdcdTA1ZDhcdTA1ZTBcdTA1ZDQiLAogICAgICAgICJcdTA1ZGVcdTA1
ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSAoXHUwNWQ2XHUwNWU4XHUw
NWRkKSIsCiAgICAgICAgIlx1MDVlMVx1MDVlOFx1MDVkOCBcdTA1ZGVcdTA1ZDNcdTA1ZDlcdTA1
ZDNcdTA1ZDQiCiAgICAgIF0sCiAgICAgICJzZXR1cCI6IFsKICAgICAgICAie21pY30gXHUwNWUy
XHUwNWRjIExpUG8gXHUwNWQzXHUwNWU4XHUwNWRhIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1
MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBLCAxMCBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWRlLXtk
b25nbGV9LiIKICAgICAgXSwKICAgICAgInBhcmFtcyI6IHsKICAgICAgICAibGluayI6ICJlc3Bu
b3ciLAogICAgICAgICJzcmMiOiAidG9uZSIsCiAgICAgICAgInJhdGUiOiAxNjAwMCwKICAgICAg
ICAiY29kZWMiOiAiYWRwY20iLAogICAgICAgICJmcmFtZV9tcyI6IDIwLAogICAgICAgICJjaCI6
IDYKICAgICAgfSwKICAgICAgInN3ZWVwIjogewogICAgICAgICJrZXkiOiAidHhwd3IiLAogICAg
ICAgICJ2YWx1ZXMiOiBbCiAgICAgICAgICAyMCwKICAgICAgICAgIDE3LAogICAgICAgICAgMTQs
CiAgICAgICAgICAxMSwKICAgICAgICAgIDgsCiAgICAgICAgICA1LAogICAgICAgICAgMgogICAg
ICAgIF0KICAgICAgfSwKICAgICAgInN0ZXBfcyI6IDIwLAogICAgICAic2lnbmFsIjogIm5vbmUi
LAogICAgICAibWV0cmljcyI6IFsKICAgICAgICAicnNzaV9hdmciLAogICAgICAgICJyc3NpX21p
biIsCiAgICAgICAgImxvc3NfcGN0IiwKICAgICAgICAiZHJvcG91dHMiLAogICAgICAgICJqaXR0
ZXJfbXMiCiAgICAgIF0sCiAgICAgICJtYW51YWwiOiBbCiAgICAgICAgIm1BX2F2ZyIsCiAgICAg
ICAgImRpc3RhbmNlX20iLAogICAgICAgICJub3RlcyIKICAgICAgXSwKICAgICAgInByZXAiOiBb
CiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWUwXHUwNWVhXHUwNWU3IFx1MDVkMFx1
MDVlYSBcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWQ0LVVTQiBcdTA1ZDVcdTA1ZDBcdTA1ZWEgXHUw
NWQ0XHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVkZS17bWljfS4iLAogICAgICAgICAgIndhaXQiOiAi
bWljX3VzYl9vZmYiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1
ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQTogXHUwNWQ3XHUw
NWQ1XHUwNWQ4IFx1MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZGNcdTA1ZTlcdTA1ZTdcdTA1
ZTIgbUEsIFx1MDVlOVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZGMtQ09NLCBcdTA1ZDdcdTA1ZDVc
dTA1ZDJcdTA1ZDQgXHUwNWUyXHUwNWRjIG1BIERDLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0
IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQwXHUwNWQzXHUw
NWQ1XHUwNWRkIFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1
ZDQgXHUwNWQwXHUwNWRjIFx1MDVlOVx1MDVlN1x1MDVlMiBtQSBcdTA1ZTlcdTA1ZGMgXHUwNWRl
XHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEuIENPTSBcdTA1ZTlc
dTA1ZGMgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEg
XHUwNWQwXHUwNWRjIEJBVCsgXHUwNWU5XHUwNWRjIHttaWN9LiIsCiAgICAgICAgICAid2FpdCI6
ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWU5XHUw
NWQ3XHUwNWQ1XHUwNWU4IFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1
ZGNcdTA1ZDQgXHUwNWQwXHUwNWRjIEJBVFx1MjIxMiBcdTA1ZTlcdTA1ZGMge21pY30uIiwKICAg
ICAgICAgICJ3YWl0IjogIm1pY19saW5rIgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAg
InRleHQiOiAiXHUwNWQ1XHUwNWQzXHUwNWQwIFx1MDVlOVx1MDVkNFx1MDVkMFx1MDVlMFx1MDVk
OFx1MDVlMFx1MDVkNCBcdTA1ZDRcdTA1ZDdcdTA1ZDlcdTA1ZTZcdTA1ZDVcdTA1ZTBcdTA1ZDlc
dTA1ZWEgXHUwNWRlXHUwNWQ3XHUwNWQ1XHUwNWQxXHUwNWU4XHUwNWVhIFx1MDVkYy17bWljfSAo
XHUwNWRlXHUwNWQ3XHUwNWQxXHUwNWU4IFUuRkwgXHUwNWRjXHUwNWQ3XHUwNWQ1XHUwNWU1IFx1
MDVlMlx1MDVkMyBcdTA1ZDRcdTA1ZTFcdTA1ZDVcdTA1ZTMpLiIsCiAgICAgICAgICAid2FpdCI6
ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUw
NWUwXHUwNWQ3IFx1MDVkMFx1MDVlYSB7bWljfSBcdTA1ZDVcdTA1ZDBcdTA1ZWEgXHUwNWRlXHUw
NWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgMTAgXHUwNWRlXHUwNWQ4
XHUwNWU4IFx1MDVkZS17ZG9uZ2xlfSwgXHUwNWQxXHUwNWQyXHUwNWQ1XHUwNWQxXHUwNWQ0IDEg
XHUwNWRlXHUwNWQ4XHUwNWU4LCBcdTA1ZTdcdTA1ZDUgXHUwNWU4XHUwNWQwXHUwNWQ5XHUwNWQ5
XHUwNWQ0LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAg
ICAgImVhY2giOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRjXHUwNWQ3XHUw
NWU1IFwiXHUwNWQ0XHUwNWQxXHUwNWQwXCIgXHUwNWQ1XHUwNWRjXHUwNWRhIFx1MDVkYy17bWlj
fSAoXHUwNWQ5XHUwNWU5IDE1IFx1MDVlOVx1MDVlMFx1MDVkOVx1MDVkNVx1MDVlYSkuIFx1MDVk
MVx1MDVkNlx1MDVkZVx1MDVkZiBcdTA1ZDRcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDhcdTA1ZDQg
KDIwIFx1MDVlOVx1MDVlMFx1MDVkOVx1MDVkNVx1MDVlYSkgXHUwNWU3XHUwNWU4XHUwNWQwIFx1
MDVkMFx1MDVlYSBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1
ZTggQSBcdTA1ZDVcdTA1ZDZcdTA1ZGJcdTA1ZDVcdTA1ZTggXHUwNWRlXHUwNWRlXHUwNWQ1XHUw
NWU2XHUwNWUyLiBcdTA1ZDdcdTA1ZDZcdTA1ZDVcdTA1ZTggXHUwNWQ1XHUwNWQ0XHUwNWU3XHUw
NWRjXHUwNWQzIG1BIFx1MDVkNS0xMCBcdTA1ZDFcdTA1ZGVcdTA1ZThcdTA1ZDdcdTA1ZTcuIiwK
ICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfQogICAgICBdLAogICAgICAiZmluaXNo
IjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVlMFx1MDVlYVx1MDVlNyBcdTA1
ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWQ1XHUwNWRjXHUwNWRjXHUwNWQ0IFx1MDVkZS17bWlj
fSBcdTA1ZDVcdTA1ZDRcdTA1ZDdcdTA1ZDZcdTA1ZTggXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVl
MVx1MDVlNFx1MDVlNyBcdTA1ZGNcdTA1ZTRcdTA1ZDNcdTA1ZDlcdTA1ZGQgXHUwNWRjXHUwNWU0
XHUwNWUwXHUwNWQ5IFx1MDVkNFx1MDVkMVx1MDVkM1x1MDVkOVx1MDVlN1x1MDVkNCBcdTA1ZDRc
dTA1ZDFcdTA1ZDBcdTA1ZDQuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfQog
ICAgICBdCiAgICB9LAogICAgewogICAgICAiaWQiOiAiYTA1LWFudGVubmEtb25vZmYiLAogICAg
ICAic3RhZ2UiOiA1LAogICAgICAidGl0bGUiOiAiXHUwNWQwXHUwNWUwXHUwNWQ4XHUwNWUwXHUw
NWQ0IFx1MDVkN1x1MDVkOVx1MDVlNlx1MDVkNVx1MDVlMFx1MDVkOVx1MDVlYTogXHUwNWRlXHUw
NWQ3XHUwNWQ1XHUwNWQxXHUwNWU4XHUwNWVhIFx1MDVkZVx1MDVkNVx1MDVkYyBcdTA1ZGVcdTA1
ZTBcdTA1ZDVcdTA1ZWFcdTA1ZTdcdTA1ZWEgKDIgZEJtKSIsCiAgICAgICJ3aHkiOiAiXHUwNWRi
XHUwNWRlXHUwNWQ0IGRCIFx1MDVkNFx1MDVkMFx1MDVlMFx1MDVkOFx1MDVlMFx1MDVkNCBcdTA1
ZDRcdTA1ZDdcdTA1ZDlcdTA1ZTZcdTA1ZDVcdTA1ZTBcdTA1ZDlcdTA1ZWEgXHUwNWUwXHUwNWQ1
XHUwNWVhXHUwNWUwXHUwNWVhLiBcdTA1ZThcdTA1ZTcgXHUwNWQxLTIgZEJtIFx1MDVkNVx1MDVk
Y1x1MDVkNlx1MDVkZVx1MDVkZiBcdTA1ZTdcdTA1ZTZcdTA1ZTgsIFx1MDVkYlx1MDVkOSBcdTA1
ZTlcdTA1ZDlcdTA1ZDNcdTA1ZDVcdTA1ZTggXHUwNWQ3XHUwNWQ2XHUwNWU3IFx1MDVkMVx1MDVk
Y1x1MDVkOSBcdTA1ZDBcdTA1ZTBcdTA1ZDhcdTA1ZTBcdTA1ZDQgXHUwNWRlXHUwNWQ3XHUwNWQ2
XHUwNWQ5XHUwNWU4IFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZGNcdTA1ZTlcdTA1ZDFc
dTA1ZDEuIiwKICAgICAgIm1vZGUiOiAicG93ZXIiLAogICAgICAicmVjb3JkIjogdHJ1ZSwKICAg
ICAgInNldHRsZV9zIjogNSwKICAgICAgImdlYXIiOiBbCiAgICAgICAgIlx1MDVlMVx1MDVlNFx1
MDVlNyIKICAgICAgXSwKICAgICAgInNldHVwIjogWwogICAgICAgICJ7bWljfSBcdTA1ZTJcdTA1
ZGMgXHUwNWUxXHUwNWU0XHUwNWU3LCB7ZG9uZ2xlfSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWQw
XHUwNWQ3XHUwNWQzLCB0eHB3ciAyIFx1MDVkMVx1MDVkY1x1MDVkMVx1MDVkMy4gXHUwNWQ0XHUw
NWQ0XHUwNWQyXHUwNWQzXHUwNWU4XHUwNWQ0IFx1MDVlMFx1MDVlOVx1MDVkZVx1MDVlOFx1MDVl
YSBcdTA1ZDEte21pY30gXHUwNWRjXHUwNWU0XHUwNWUwXHUwNWQ5IFx1MDVkYlx1MDVkYyBcdTA1
ZGJcdTA1ZDlcdTA1ZDFcdTA1ZDVcdTA1ZDkuIgogICAgICBdLAogICAgICAicGFyYW1zIjogewog
ICAgICAgICJsaW5rIjogImVzcG5vdyIsCiAgICAgICAgInNyYyI6ICJ0b25lIiwKICAgICAgICAi
cmF0ZSI6IDE2MDAwLAogICAgICAgICJjb2RlYyI6ICJhZHBjbSIsCiAgICAgICAgImZyYW1lX21z
IjogMjAsCiAgICAgICAgInR4cHdyIjogMiwKICAgICAgICAiY2giOiA2CiAgICAgIH0sCiAgICAg
ICJzd2VlcCI6IG51bGwsCiAgICAgICJtYW51YWxfc3dlZXAiOiB7CiAgICAgICAgImZpZWxkIjog
Im5vdGVzIiwKICAgICAgICAidmFsdWVzIjogWwogICAgICAgICAgIlx1MDVlMlx1MDVkZCBcdTA1
ZDBcdTA1ZTBcdTA1ZDhcdTA1ZTBcdTA1ZDQiLAogICAgICAgICAgIlx1MDVkMVx1MDVkY1x1MDVk
OSBcdTA1ZDBcdTA1ZTBcdTA1ZDhcdTA1ZTBcdTA1ZDQiCiAgICAgICAgXQogICAgICB9LAogICAg
ICAic3RlcF9zIjogOCwKICAgICAgInNpZ25hbCI6ICJub25lIiwKICAgICAgIm1ldHJpY3MiOiBb
CiAgICAgICAgInJzc2lfYXZnIiwKICAgICAgICAicnNzaV9taW4iLAogICAgICAgICJsb3NzX3Bj
dCIKICAgICAgXSwKICAgICAgIm1hbnVhbCI6IFsKICAgICAgICAiZGlzdGFuY2VfbSIsCiAgICAg
ICAgIm5vdGVzIgogICAgICBdLAogICAgICAicHJlcCI6IFsKICAgICAgICB7CiAgICAgICAgICAi
dGV4dCI6ICJcdTA1ZGJcdTA1ZDFcdTA1ZDQgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVk
OVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBPRkYpLiIsCiAg
ICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRl
eHQiOiAiXHUwNWRiXHUwNWQ1XHUwNWQ1XHUwNWRmIFx1MDVkMVx1MDVlMVx1MDVlNFx1MDVlNyAz
LjkwIFYgXHUwNWQ1XHUwNWQ0XHUwNWQyXHUwNWQxXHUwNWRjXHUwNWVhIFx1MDVkNlx1MDVlOFx1
MDVkZCAwLjUwIEEuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAg
ICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQwXHUwNWQzXHUw
NWQ1XHUwNWRkIFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKCspIFx1MDVk
MFx1MDVkYyBCQVQrIFx1MDVkMVx1MDVkMlx1MDVkMSB7bWljfS4gXHUwNWQwXHUwNWRkIFx1MDVk
ZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIFx1MDVlMlx1MDVk
M1x1MDVkOVx1MDVkOVx1MDVkZiBcdTA1ZDFcdTA1ZDhcdTA1ZDVcdTA1ZTggXHUwNWRlXHUwNWQx
XHUwNWQzXHUwNWQ5XHUwNWU3XHUwNWQ0IFx1MDVlN1x1MDVkNVx1MDVkM1x1MDVkZVx1MDVlYSwg
XHUwNWQ0XHUwNWU5XHUwNWQwXHUwNWU4IFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNS4iLAogICAg
ICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0
IjogIlx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWU5XHUw
NWRjIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoXHUyMjEyKSBcdTA1ZDBcdTA1ZGMgXHUwNWU0
XHUwNWQzIEJBVFx1MjIxMiBcdTA1ZDFcdTA1ZDJcdTA1ZDEge21pY30uIiwKICAgICAgICAgICJ3
YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1
ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWRiXHUwNWQxXHUwNWRjIFx1MDVkNFx1MDVk
N1x1MDVlYVx1MDVkNVx1MDVkYSBcdTA1ZGVcdTA1ZDdcdTA1ZDFcdTA1ZTggXHUwNWQwXHUwNWVh
IHttaWN9IFx1MDVkYy1CQi4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIsCiAgICAgICAgICAi
Y2FibGUiOiAiY3V0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUw
NWQwXHUwNWRkIFx1MDVkYlx1MDVkMVx1MDVkYyBVU0IgXHUwNWRlXHUwNWQ3XHUwNWQ1XHUwNWQx
XHUwNWU4IFx1MDVkYy17bWljfSwgXHUwNWUwXHUwNWVhXHUwNWU3IFx1MDVkMFx1MDVkNVx1MDVl
YVx1MDVkNS4iLAogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vZmYiLAogICAgICAgICAgImNh
YmxlIjogInJlZ3VsYXIiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJc
dTA1ZDRcdTA1ZDNcdTA1ZGNcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1
MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBPTikuIiwKICAgICAg
ICAgICJ3YWl0IjogIm1pY191c2Jfb24iLAogICAgICAgICAgImNhYmxlIjogImN1dCIKICAgICAg
ICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVkM1x1MDVkY1x1MDVl
NyBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVl
MVx1MDVlNFx1MDVlNyAoT1VUUFVUIE9OKS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIsCiAg
ICAgICAgICAiY2FibGUiOiAicmVndWxhciIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAg
ICJ0ZXh0IjogIlx1MDVkNVx1MDVkM1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZDBcdTA1ZTBcdTA1
ZDhcdTA1ZTBcdTA1ZDQgXHUwNWQ0XHUwNWQ3XHUwNWQ5XHUwNWU2XHUwNWQ1XHUwNWUwXHUwNWQ5
XHUwNWVhIFx1MDVkZVx1MDVkN1x1MDVkNVx1MDVkMVx1MDVlOFx1MDVlYSBcdTA1ZGMte21pY30g
KFx1MDVkZVx1MDVkN1x1MDVkMVx1MDVlOCBVLkZMIFx1MDVkY1x1MDVkN1x1MDVkNVx1MDVlNSBc
dTA1ZTJcdTA1ZDMgXHUwNWQ0XHUwNWUxXHUwNWQ1XHUwNWUzKS4iLAogICAgICAgICAgIndhaXQi
OiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1
MDVlMFx1MDVkNyBcdTA1ZDBcdTA1ZWEge21pY30gMSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWRl
LXtkb25nbGV9LCBcdTA1ZTlcdTA1ZTBcdTA1ZDlcdTA1ZDRcdTA1ZGQgXHUwNWUyXHUwNWRjIFx1
MDVkNFx1MDVlOVx1MDVkNVx1MDVkY1x1MDVkN1x1MDVkZiwgXHUwNWQxXHUwNWRjXHUwNWQ5IFx1
MDVkN1x1MDVlNFx1MDVlNlx1MDVkOVx1MDVkZCBcdTA1ZDFcdTA1ZDlcdTA1ZTBcdTA1ZDlcdTA1
ZDRcdTA1ZGQuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7
CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZGVcdTA1ZDdcdTA1ZTlcdTA1ZDEgXHUwNWU5
XHUwNWQ1XHUwNWRlXHUwNWU4IHR4cHdyIDIgXHUwNWQxLXttaWN9LCBcdTA1ZGJcdTA1ZGEgXHUw
NWU5XHUwNWQyXHUwNWRkIFx1MDVkMFx1MDVkN1x1MDVlOFx1MDVkOSBcdTA1ZGJcdTA1ZDlcdTA1
ZDFcdTA1ZDVcdTA1ZDkgXHUwNWQ0XHUwNWQ1XHUwNWQwIFx1MDVlMlx1MDVkNVx1MDVkY1x1MDVk
NCBcdTA1ZDFcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUwNWUwXHUwNWRlXHUwNWQ1XHUwNWRh
LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImVh
Y2giOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRlXHUwNWU2XHUwNWQxIFx1
MDVkNFx1MDVkMFx1MDVlMFx1MDVkOFx1MDVlMFx1MDVkNCBcdTA1ZDFcdTA1ZTZcdTA1ZTJcdTA1
ZDMgXHUwNWQ0XHUwNWQ2XHUwNWQ0OiB7dmFsdWV9LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0
IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRiXHUwNWQxXHUw
NWQ0IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUw
NWUxXHUwNWU0XHUwNWU3LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAg
ICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQxXHUwNWU2XHUwNWUyXHUwNWQzIFwiXHUw
NWQxXHUwNWRjXHUwNWQ5IFx1MDVkMFx1MDVlMFx1MDVkOFx1MDVlMFx1MDVkNFwiOiBcdTA1ZTBc
dTA1ZWFcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkZVx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZDQt
VS5GTCBcdTA1ZDFcdTA1ZGVcdTA1ZTlcdTA1ZDlcdTA1ZGJcdTA1ZDQgXHUwNWQ5XHUwNWU5XHUw
NWU4XHUwNWQ0IFx1MDVkY1x1MDVkZVx1MDVlMlx1MDVkY1x1MDVkNCwgXHUwNWQxXHUwNWUyXHUw
NWQzXHUwNWQ5XHUwNWUwXHUwNWQ1XHUwNWVhLiBcdTA1ZDFcdTA1ZTZcdTA1ZTJcdTA1ZDMgXCJc
dTA1ZTJcdTA1ZGQgXHUwNWQwXHUwNWUwXHUwNWQ4XHUwNWUwXHUwNWQ0XCI6IFx1MDVkNVx1MDVk
M1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZDlcdTA1ZDAgXHUwNWRlXHUwNWQ3XHUwNWQ1XHUwNWQx
XHUwNWU4XHUwNWVhLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAg
ICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWQzXHUwNWRjXHUwNWU3IFx1MDVkMFx1
MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUw
NWU3LiIsCiAgICAgICAgICAid2FpdCI6ICJtaWNfbGluayIKICAgICAgICB9CiAgICAgIF0sCiAg
ICAgICJmaW5pc2giOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRiXHUwNWQx
XHUwNWQ0IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0
XHUwNWUxXHUwNWU0XHUwNWU3LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0s
CiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVkMFx1
MDVlYSBcdTA1ZDRcdTA1ZDBcdTA1ZTBcdTA1ZDhcdTA1ZTBcdTA1ZDQgXHUwNWQxXHUwNWQ3XHUw
NWQ2XHUwNWU4XHUwNWQ0IFx1MDVkYy17bWljfTogXHUwNWQ0XHUwNWUwXHUwNWQ3IFx1MDVkMFx1
MDVlYSBcdTA1ZDRcdTA1ZGVcdTA1ZDdcdTA1ZDFcdTA1ZTggXHUwNWQ5XHUwNWU5XHUwNWU4IFx1
MDVkNVx1MDVkY1x1MDVkN1x1MDVlNSBcdTA1ZTJcdTA1ZDMgXHUwNWU3XHUwNWRjXHUwNWQ5XHUw
NWU3LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAg
ICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWQzXHUwNWRjXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1
ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3LiIsCiAg
ICAgICAgICAid2FpdCI6ICJtaWNfbGluayIKICAgICAgICB9CiAgICAgIF0KICAgIH0sCiAgICB7
CiAgICAgICJpZCI6ICJhMDYtYW50ZW5uYS1vcmllbnRhdGlvbiIsCiAgICAgICJzdGFnZSI6IDUs
CiAgICAgICJ0aXRsZSI6ICJcdTA1ZGJcdTA1ZDlcdTA1ZDVcdTA1ZDVcdTA1ZGYgXHUwNWQ0XHUw
NWQwXHUwNWUwXHUwNWQ4XHUwNWUwXHUwNWQ0IFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZGVcdTA1
ZDlcdTA1ZTdcdTA1ZThcdTA1ZDVcdTA1ZTRcdTA1ZDVcdTA1ZGYiLAogICAgICAid2h5IjogIlx1
MDVkMFx1MDVlMFx1MDVkOFx1MDVlMFx1MDVkNCBcdTA1ZTlcdTA1ZDhcdTA1ZDVcdTA1ZDdcdTA1
ZDQgXHUwNWRjXHUwNWQwIFx1MDVlN1x1MDVkNVx1MDVlOFx1MDVlMFx1MDVlYSBcdTA1ZTlcdTA1
ZDVcdTA1ZDVcdTA1ZDQgXHUwNWRjXHUwNWRiXHUwNWRjIFx1MDVkNFx1MDVkYlx1MDVkOVx1MDVk
NVx1MDVkNVx1MDVlMFx1MDVkOVx1MDVkZC4gXHUwNWRlXHUwNWQ1XHUwNWU2XHUwNWQwIFx1MDVk
MFx1MDVlYSBcdTA1ZDRcdTA1ZGJcdTA1ZDlcdTA1ZDVcdTA1ZDVcdTA1ZGYgXHUwNWQ0XHUwNWQy
XHUwNWU4XHUwNWQ1XHUwNWUyLCBcdTA1ZGJcdTA1ZDkgXHUwNWQ2XHUwNWQ0IFx1MDVkZVx1MDVk
NCBcdTA1ZTlcdTA1ZDlcdTA1ZTdcdTA1ZThcdTA1ZDQgXHUwNWQxXHUwNWU5XHUwNWQ5XHUwNWRl
XHUwNWQ1XHUwNWU5LiIsCiAgICAgICJtb2RlIjogInJhZGlvIiwKICAgICAgInJlY29yZCI6IHRy
dWUsCiAgICAgICJzZXR0bGVfcyI6IDUsCiAgICAgICJnZWFyIjogWwogICAgICAgICJcdTA1ZTFc
dTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZWEgTGlQbyBcdTA1ZTdcdTA1ZDhcdTA1ZTBcdTA1ZDQiLAog
ICAgICAgICJcdTA1ZTFcdTA1ZThcdTA1ZDggXHUwNWRlXHUwNWQzXHUwNWQ5XHUwNWQzXHUwNWQ0
IgogICAgICBdLAogICAgICAic2V0dXAiOiBbCiAgICAgICAgInttaWN9IFx1MDVlMlx1MDVkYyBc
dTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZWEgTGlQbywgMTAgXHUwNWRlXHUwNWQ4XHUwNWU4
IFx1MDVkZS17ZG9uZ2xlfSwgXHUwNWU3XHUwNWQ1IFx1MDVlOFx1MDVkMFx1MDVkOVx1MDVkOVx1
MDVkNC4iCiAgICAgIF0sCiAgICAgICJwYXJhbXMiOiB7CiAgICAgICAgImxpbmsiOiAiZXNwbm93
IiwKICAgICAgICAic3JjIjogInRvbmUiLAogICAgICAgICJyYXRlIjogMTYwMDAsCiAgICAgICAg
ImNvZGVjIjogImFkcGNtIiwKICAgICAgICAiZnJhbWVfbXMiOiAyMCwKICAgICAgICAidHhwd3Ii
OiA4LAogICAgICAgICJjaCI6IDYKICAgICAgfSwKICAgICAgInN3ZWVwIjogbnVsbCwKICAgICAg
Im1hbnVhbF9zd2VlcCI6IHsKICAgICAgICAiZmllbGQiOiAibm90ZXMiLAogICAgICAgICJ2YWx1
ZXMiOiBbCiAgICAgICAgICAiMFx1MDBiMCIsCiAgICAgICAgICAiOTBcdTAwYjAiLAogICAgICAg
ICAgIjE4MFx1MDBiMCIsCiAgICAgICAgICAiXHUwNWU5XHUwNWQ1XHUwNWRiXHUwNWQxIgogICAg
ICAgIF0KICAgICAgfSwKICAgICAgInN0ZXBfcyI6IDE1LAogICAgICAic2lnbmFsIjogIm5vbmUi
LAogICAgICAibWV0cmljcyI6IFsKICAgICAgICAicnNzaV9hdmciLAogICAgICAgICJyc3NpX21p
biIsCiAgICAgICAgImxvc3NfcGN0IiwKICAgICAgICAiZHJvcG91dHMiCiAgICAgIF0sCiAgICAg
ICJtYW51YWwiOiBbCiAgICAgICAgImRpc3RhbmNlX20iLAogICAgICAgICJub3RlcyIKICAgICAg
XSwKICAgICAgInByZXAiOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWUwXHUw
NWVhXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWQ0LVVTQiBcdTA1
ZGUte21pY30uIiwKICAgICAgICAgICJ3YWl0IjogIm1pY191c2Jfb2ZmIgogICAgICAgIH0sCiAg
ICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWUwXHUwNWVhXHUwNWU3IFx1MDVkMFx1MDVl
YSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUwNWRlLXttaWN9IChcdTA1ZDBcdTA1ZGQgXHUw
NWRlXHUwNWQ3XHUwNWQ1XHUwNWQxXHUwNWU4KS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIK
ICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkMVx1MDVl
OCBcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZWEgTGlQbyBcdTA1ZDhcdTA1ZTJcdTA1ZDVc
dTA1ZTBcdTA1ZDQgKFx1MDVkZVx1MDVlMlx1MDVkYyAzLjggVikgXHUwNWRjLXttaWN9OiBcdTA1
ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWRjLUJBVCssIFx1MDVlOVx1MDVkN1x1MDVkNVx1MDVl
OCBcdTA1ZGMtQkFUXHUyMjEyLiIsCiAgICAgICAgICAid2FpdCI6ICJtaWNfbGluayIKICAgICAg
ICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVkM1x1MDVkMCBcdTA1
ZTlcdTA1ZDRcdTA1ZDBcdTA1ZTBcdTA1ZDhcdTA1ZTBcdTA1ZDQgXHUwNWQ0XHUwNWQ3XHUwNWQ5
XHUwNWU2XHUwNWQ1XHUwNWUwXHUwNWQ5XHUwNWVhIFx1MDVkZVx1MDVkN1x1MDVkNVx1MDVkMVx1
MDVlOFx1MDVlYSBcdTA1ZGMte21pY30gKFx1MDVkZVx1MDVkN1x1MDVkMVx1MDVlOCBVLkZMIFx1
MDVkY1x1MDVkN1x1MDVkNVx1MDVlNSBcdTA1ZTJcdTA1ZDMgXHUwNWQ0XHUwNWUxXHUwNWQ1XHUw
NWUzKS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAg
ICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVlMFx1MDVkNyBcdTA1ZDBcdTA1ZWEge21pY30gMTAg
XHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkZS17ZG9uZ2xlfSwgXHUwNWQxXHUwNWQyXHUwNWQ1XHUw
NWQxXHUwNWQ0IDEgXHUwNWRlXHUwNWQ4XHUwNWU4LCBcdTA1ZTdcdTA1ZDUgXHUwNWU4XHUwNWQw
XHUwNWQ5XHUwNWQ5XHUwNWQ0LiB7ZG9uZ2xlfSBcdTA1ZGNcdTA1ZDAgXHUwNWQ2XHUwNWQ2LiIs
CiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImVhY2gi
OiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWUxXHUwNWQ1XHUwNWQxXHUwNWQx
IFx1MDVkMFx1MDVlYSB7bWljfSBcdTA1ZDFcdTA1ZGVcdTA1ZTdcdTA1ZDVcdTA1ZGQgXHUwNWRj
LXt2YWx1ZX06IDBcdTAwYjAgPSBcdTA1ZTRcdTA1ZTBcdTA1ZDkgXHUwNWQ0XHUwNWQwXHUwNWUw
XHUwNWQ4XHUwNWUwXHUwNWQ0IFx1MDVkYy17ZG9uZ2xlfSwgOTBcdTAwYjAgPSBcdTA1ZTZcdTA1
ZDMsIDE4MFx1MDBiMCA9IFx1MDVkMlx1MDVkMSwgXCJcdTA1ZTlcdTA1ZDVcdTA1ZGJcdTA1ZDFc
IiA9IFx1MDVkMFx1MDVkNVx1MDVlNFx1MDVlN1x1MDVkOSBcdTA1ZTJcdTA1ZGMgXHUwNWQ0XHUw
NWRiXHUwNWQ5XHUwNWUxXHUwNWQwLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAg
IH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQ2XHUwNWQ1XHUwNWU4
IFx1MDVkYy1CQiBcdTA1ZDVcdTA1ZGNcdTA1ZDdcdTA1ZTUgXCJcdTA1ZDRcdTA1ZDFcdTA1ZDBc
Ii4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJm
aW5pc2giOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWUwXHUwNWVhXHUwNWU3
IFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZDQgXHUwNWRl
LXttaWN9IFx1MDVkNVx1MDVkNFx1MDVkN1x1MDVkNlx1MDVlOCBcdTA1ZDBcdTA1ZWEgXHUwNWQ0
XHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVkY1x1MDVlNFx1MDVkM1x1MDVkOVx1MDVkZCBcdTA1ZGNc
dTA1ZTRcdTA1ZTBcdTA1ZDkgXHUwNWQ0XHUwNWQxXHUwNWQzXHUwNWQ5XHUwNWU3XHUwNWQ0IFx1
MDVkNFx1MDVkMVx1MDVkMFx1MDVkNC4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAg
ICB9CiAgICAgIF0KICAgIH0sCiAgICB7CiAgICAgICJpZCI6ICJhMDctYm9keS1ibG9ja2luZyIs
CiAgICAgICJzdGFnZSI6IDUsCiAgICAgICJ0aXRsZSI6ICJcdTA1ZDdcdTA1ZTFcdTA1ZDlcdTA1
ZGVcdTA1ZWEgXHUwNWQyXHUwNWQ1XHUwNWUzIiwKICAgICAgIndoeSI6ICJcdTA1ZDJcdTA1ZDVc
dTA1ZTMgXHUwNWQwXHUwNWQzXHUwNWRkIFx1MDVkMVx1MDVkNVx1MDVkY1x1MDVlMiAyLjQgR0h6
LCBcdTA1ZDUte21pY30gXHUwNWQ5XHUwNWQ0XHUwNWQ5XHUwNWQ0IFx1MDVlMlx1MDVkYyBcdTA1
ZDBcdTA1ZDNcdTA1ZGQuIFx1MDVkZVx1MDVkNVx1MDVkM1x1MDVkMyBcdTA1ZGJcdTA1ZGVcdTA1
ZDQgXHUwNWQ5XHUwNWQzIFx1MDVkMFx1MDVkNSBcdTA1ZDJcdTA1ZDVcdTA1ZTMgXHUwNWRlXHUw
NWQ1XHUwNWU4XHUwNWQ5XHUwNWQzXHUwNWQ5XHUwNWRkLCBcdTA1ZDVcdTA1ZTdcdTA1ZDVcdTA1
ZDFcdTA1ZTIgXHUwNWRlXHUwNWU4XHUwNWQ1XHUwNWQ1XHUwNWQ3IFx1MDVkNFx1MDVlMVx1MDVl
NFx1MDVlNyBcdTA1ZTBcdTA1ZDNcdTA1ZThcdTA1ZTkuIiwKICAgICAgIm1vZGUiOiAicmFkaW8i
LAogICAgICAicmVjb3JkIjogdHJ1ZSwKICAgICAgInNldHRsZV9zIjogMjAsCiAgICAgICJnZWFy
IjogWwogICAgICAgICJcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZWEgTGlQbyBcdTA1ZTdc
dTA1ZDhcdTA1ZTBcdTA1ZDQiLAogICAgICAgICJcdTA1ZTFcdTA1ZThcdTA1ZDggXHUwNWRlXHUw
NWQzXHUwNWQ5XHUwNWQzXHUwNWQ0IgogICAgICBdLAogICAgICAic2V0dXAiOiBbCiAgICAgICAg
InttaWN9IFx1MDVlMlx1MDVkYyBcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZWEgTGlQbywg
MTAgXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkZS17ZG9uZ2xlfSwgXHUwNWU3XHUwNWQ1IFx1MDVl
OFx1MDVkMFx1MDVkOVx1MDVkOVx1MDVkNC4iCiAgICAgIF0sCiAgICAgICJwYXJhbXMiOiB7CiAg
ICAgICAgImxpbmsiOiAiZXNwbm93IiwKICAgICAgICAic3JjIjogInRvbmUiLAogICAgICAgICJy
YXRlIjogMTYwMDAsCiAgICAgICAgImNvZGVjIjogImFkcGNtIiwKICAgICAgICAiZnJhbWVfbXMi
OiAyMCwKICAgICAgICAidHhwd3IiOiA4LAogICAgICAgICJjaCI6IDYKICAgICAgfSwKICAgICAg
InN3ZWVwIjogbnVsbCwKICAgICAgIm1hbnVhbF9zd2VlcCI6IHsKICAgICAgICAiZmllbGQiOiAi
b2JzdGFjbGUiLAogICAgICAgICJ2YWx1ZXMiOiBbCiAgICAgICAgICAiXHUwNWQ3XHUwNWQ1XHUw
NWU0XHUwNWU5XHUwNWQ5IiwKICAgICAgICAgICJcdTA1ZDlcdTA1ZDMgXHUwNWUxXHUwNWQ1XHUw
NWQyXHUwNWU4XHUwNWVhIiwKICAgICAgICAgICJcdTA1ZGJcdTA1ZDlcdTA1ZTEgXHUwNWRlXHUw
NWQ1XHUwNWRjIiwKICAgICAgICAgICJcdTA1ZGJcdTA1ZDlcdTA1ZTEgXHUwNWQyXHUwNWQxIFx1
MDVkY1x1MDVkM1x1MDVkNVx1MDVlMFx1MDVkMlx1MDVkYyIKICAgICAgICBdCiAgICAgIH0sCiAg
ICAgICJzdGVwX3MiOiAyMCwKICAgICAgInNpZ25hbCI6ICJub25lIiwKICAgICAgIm1ldHJpY3Mi
OiBbCiAgICAgICAgInJzc2lfYXZnIiwKICAgICAgICAicnNzaV9taW4iLAogICAgICAgICJsb3Nz
X3BjdCIsCiAgICAgICAgImRyb3BvdXRzIiwKICAgICAgICAiZHJvcG91dF9tYXhfbXMiCiAgICAg
IF0sCiAgICAgICJtYW51YWwiOiBbCiAgICAgICAgIm9ic3RhY2xlIiwKICAgICAgICAiZGlzdGFu
Y2VfbSIsCiAgICAgICAgInJhdGluZyIsCiAgICAgICAgIm5vdGVzIgogICAgICBdLAogICAgICAi
cHJlcCI6IFsKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZTBcdTA1ZWFcdTA1ZTcg
XHUwNWQwXHUwNWVhIFx1MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZDQtVVNCIFx1MDVkZS17bWljfS4i
LAogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vZmYiCiAgICAgICAgfSwKICAgICAgICB7CiAg
ICAgICAgICAidGV4dCI6ICJcdTA1ZTBcdTA1ZWFcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkNFx1
MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZGUte21pY30gKFx1MDVkMFx1MDVkZCBcdTA1ZGVcdTA1ZDdc
dTA1ZDVcdTA1ZDFcdTA1ZTgpLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0s
CiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVlMVx1
MDVkNVx1MDVkY1x1MDVkY1x1MDVlYSBMaVBvIFx1MDVkOFx1MDVlMlx1MDVkNVx1MDVlMFx1MDVk
NCAoXHUwNWRlXHUwNWUyXHUwNWRjIDMuOCBWKSBcdTA1ZGMte21pY306IFx1MDVkMFx1MDVkM1x1
MDVkNVx1MDVkZCBcdTA1ZGMtQkFUKywgXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVkYy1C
QVRcdTIyMTIuIiwKICAgICAgICAgICJ3YWl0IjogIm1pY19saW5rIgogICAgICAgIH0sCiAgICAg
ICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ1XHUwNWQzXHUwNWQwIFx1MDVlOVx1MDVkNFx1
MDVkMFx1MDVlMFx1MDVkOFx1MDVlMFx1MDVkNCBcdTA1ZDRcdTA1ZDdcdTA1ZDlcdTA1ZTZcdTA1
ZDVcdTA1ZTBcdTA1ZDlcdTA1ZWEgXHUwNWRlXHUwNWQ3XHUwNWQ1XHUwNWQxXHUwNWU4XHUwNWVh
IFx1MDVkYy17bWljfSAoXHUwNWRlXHUwNWQ3XHUwNWQxXHUwNWU4IFUuRkwgXHUwNWRjXHUwNWQ3
XHUwNWQ1XHUwNWU1IFx1MDVlMlx1MDVkMyBcdTA1ZDRcdTA1ZTFcdTA1ZDVcdTA1ZTMpLiIsCiAg
ICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRl
eHQiOiAiXHUwNWUxXHUwNWRlXHUwNWRmIFx1MDVlMlx1MDVkYyBcdTA1ZDRcdTA1ZThcdTA1ZTZc
dTA1ZTRcdTA1ZDQgXHUwNWUwXHUwNWU3XHUwNWQ1XHUwNWQzXHUwNWQ0IDEwIFx1MDVkZVx1MDVk
OFx1MDVlOCBcdTA1ZGUte2RvbmdsZX0sIFx1MDVlN1x1MDVkNSBcdTA1ZThcdTA1ZDBcdTA1ZDlc
dTA1ZDlcdTA1ZDQuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfQogICAgICBd
LAogICAgICAiZWFjaCI6IFsKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGVcdTA1
ZTZcdTA1ZDEgXHUwNWQxXHUwNWU2XHUwNWUyXHUwNWQzIFx1MDVkNFx1MDVkNlx1MDVkNDoge3Zh
bHVlfS4gXHUwNWRjXHUwNWQ3XHUwNWU1IFwiXHUwNWQ0XHUwNWQxXHUwNWQwXCIgXHUwNWQ1XHUw
NWQ5XHUwNWU5IFx1MDVkY1x1MDVkYSAyMCBcdTA1ZTlcdTA1ZTBcdTA1ZDlcdTA1ZDVcdTA1ZWEg
XHUwNWRjXHUwNWQ0XHUwNWQyXHUwNWQ5XHUwNWUyOiBcdTA1ZTJcdTA1ZGVcdTA1ZDVcdTA1ZDMg
MTAgXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkZS17ZG9uZ2xlfSBcdTA1ZTJcdTA1ZGQge21pY30g
XHUwNWQxXHUwNWRlXHUwNWU2XHUwNWQxIFx1MDVkNFx1MDVkNlx1MDVkNC4iLAogICAgICAgICAg
IndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1
MDVlMlx1MDVkZVx1MDVkNVx1MDVkMyBcdTA1ZDFcdTA1ZGNcdTA1ZDkgXHUwNWRjXHUwNWQ2XHUw
NWQ1XHUwNWQ2IFx1MDVlMlx1MDVkMyBcdTA1ZTlcdTA1ZDRcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1
ZDhcdTA1ZDQgXHUwNWUwXHUwNWQyXHUwNWRlXHUwNWU4XHUwNWVhICgyMCBcdTA1ZTlcdTA1ZTBc
dTA1ZDlcdTA1ZDVcdTA1ZWEpLCBcdTA1ZDVcdTA1ZDBcdTA1ZDYgXHUwNWQ3XHUwNWQ2XHUwNWQ1
XHUwNWU4IFx1MDVkYy1CQi4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAg
ICAgIF0sCiAgICAgICJmaW5pc2giOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUw
NWUwXHUwNWVhXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1
ZGNcdTA1ZDQgXHUwNWRlLXttaWN9IFx1MDVkNVx1MDVkNFx1MDVkN1x1MDVkNlx1MDVlOCBcdTA1
ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVkY1x1MDVlNFx1MDVkM1x1MDVk
OVx1MDVkZCBcdTA1ZGNcdTA1ZTRcdTA1ZTBcdTA1ZDkgXHUwNWQ0XHUwNWQxXHUwNWQzXHUwNWQ5
XHUwNWU3XHUwNWQ0IFx1MDVkNFx1MDVkMVx1MDVkMFx1MDVkNC4iLAogICAgICAgICAgIndhaXQi
OiAibmV4dCIKICAgICAgICB9CiAgICAgIF0KICAgIH0sCiAgICB7CiAgICAgICJpZCI6ICJhMDgt
d2FsbHMiLAogICAgICAic3RhZ2UiOiA1LAogICAgICAidGl0bGUiOiAiXHUwNWU3XHUwNWQ5XHUw
NWU4XHUwNWQ1XHUwNWVhIFx1MDVkNVx1MDVkZVx1MDVkYlx1MDVlOVx1MDVkNVx1MDVkY1x1MDVk
OVx1MDVkZCIsCiAgICAgICJ3aHkiOiAiXHUwNWRiXHUwNWRlXHUwNWQ0IFx1MDVkYlx1MDVkYyBc
dTA1ZTFcdTA1ZDVcdTA1ZDIgXHUwNWU3XHUwNWQ5XHUwNWU4IFx1MDVkZVx1MDVkNVx1MDVlOFx1
MDVkOVx1MDVkMywgXHUwNWRiXHUwNWQzXHUwNWQ5IFx1MDVkY1x1MDVkM1x1MDVlMlx1MDVlYSBc
dTA1ZDBcdTA1ZGQgMTAgXHUwNWUyXHUwNWQzIDE1IFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZGVc
dTA1ZDdcdTA1ZDZcdTA1ZDlcdTA1ZTdcdTA1ZDlcdTA1ZGQgXHUwNWQyXHUwNWRkIFx1MDVkMVx1
MDVkOVx1MDVkZiBcdTA1ZDdcdTA1ZDNcdTA1ZThcdTA1ZDlcdTA1ZGQuIiwKICAgICAgIm1vZGUi
OiAicmFkaW8iLAogICAgICAicmVjb3JkIjogdHJ1ZSwKICAgICAgInNldHRsZV9zIjogNSwKICAg
ICAgImdlYXIiOiBbCiAgICAgICAgIlx1MDVlMVx1MDVkNVx1MDVkY1x1MDVkY1x1MDVlYSBMaVBv
IFx1MDVlN1x1MDVkOFx1MDVlMFx1MDVkNCIsCiAgICAgICAgIlx1MDVlMVx1MDVlOFx1MDVkOCBc
dTA1ZGVcdTA1ZDNcdTA1ZDlcdTA1ZDNcdTA1ZDQiCiAgICAgIF0sCiAgICAgICJzZXR1cCI6IFsK
ICAgICAgICAie21pY30gXHUwNWUyXHUwNWRjIFx1MDVlMVx1MDVkNVx1MDVkY1x1MDVkY1x1MDVl
YSBMaVBvLCBcdTA1ZGVcdTA1ZDVcdTA1ZDZcdTA1ZDYgXHUwNWQxXHUwNWQ5XHUwNWRmIFx1MDVk
N1x1MDVkM1x1MDVlOFx1MDVkOVx1MDVkZC4ge2RvbmdsZX0gXHUwNWQxLUJCIFx1MDVkY1x1MDVk
MCBcdTA1ZDZcdTA1ZDYuIgogICAgICBdLAogICAgICAicGFyYW1zIjogewogICAgICAgICJsaW5r
IjogImVzcG5vdyIsCiAgICAgICAgInNyYyI6ICJ0b25lIiwKICAgICAgICAicmF0ZSI6IDE2MDAw
LAogICAgICAgICJjb2RlYyI6ICJhZHBjbSIsCiAgICAgICAgImZyYW1lX21zIjogMjAsCiAgICAg
ICAgInR4cHdyIjogMjAsCiAgICAgICAgImNoIjogNgogICAgICB9LAogICAgICAic3dlZXAiOiBu
dWxsLAogICAgICAibWFudWFsX3N3ZWVwIjogewogICAgICAgICJmaWVsZCI6ICJvYnN0YWNsZSIs
CiAgICAgICAgInZhbHVlcyI6IFsKICAgICAgICAgICJcdTA1ZTdcdTA1ZDUgXHUwNWU4XHUwNWQw
XHUwNWQ5XHUwNWQ5XHUwNWQ0IiwKICAgICAgICAgICJcdTA1ZDNcdTA1ZGNcdTA1ZWEgXHUwNWUy
XHUwNWU1IiwKICAgICAgICAgICJcdTA1ZTdcdTA1ZDlcdTA1ZTggXHUwNWQyXHUwNWQxXHUwNWUx
IiwKICAgICAgICAgICJcdTA1ZTdcdTA1ZDlcdTA1ZTggXHUwNWQxXHUwNWRjXHUwNWQ1XHUwNWU3
XHUwNWQ5XHUwNWRkIiwKICAgICAgICAgICIyIFx1MDVlN1x1MDVkOVx1MDVlOFx1MDVkNVx1MDVl
YSIKICAgICAgICBdCiAgICAgIH0sCiAgICAgICJzdGVwX3MiOiAyMCwKICAgICAgInNpZ25hbCI6
ICJub25lIiwKICAgICAgIm1ldHJpY3MiOiBbCiAgICAgICAgInJzc2lfYXZnIiwKICAgICAgICAi
cnNzaV9taW4iLAogICAgICAgICJsb3NzX3BjdCIsCiAgICAgICAgImRyb3BvdXRzIiwKICAgICAg
ICAiZHJvcG91dF9tYXhfbXMiCiAgICAgIF0sCiAgICAgICJtYW51YWwiOiBbCiAgICAgICAgIm9i
c3RhY2xlIiwKICAgICAgICAiZGlzdGFuY2VfbSIsCiAgICAgICAgIm5vdGVzIgogICAgICBdLAog
ICAgICAicHJlcCI6IFsKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZTBcdTA1ZWFc
dTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZDQtVVNCIFx1MDVkZS17
bWljfS4iLAogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vZmYiCiAgICAgICAgfSwKICAgICAg
ICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZTBcdTA1ZWFcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1
MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZGUte21pY30gKFx1MDVkMFx1MDVkZCBcdTA1ZGVc
dTA1ZDdcdTA1ZDVcdTA1ZDFcdTA1ZTgpLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAg
ICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQxXHUwNWU4IFx1
MDVlMVx1MDVkNVx1MDVkY1x1MDVkY1x1MDVlYSBMaVBvIFx1MDVkOFx1MDVlMlx1MDVkNVx1MDVl
MFx1MDVkNCAoXHUwNWRlXHUwNWUyXHUwNWRjIDMuOCBWKSBcdTA1ZGMte21pY306IFx1MDVkMFx1
MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZGMtQkFUKywgXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1
MDVkYy1CQVRcdTIyMTIuIiwKICAgICAgICAgICJ3YWl0IjogIm1pY19saW5rIgogICAgICAgIH0s
CiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ1XHUwNWQzXHUwNWQwIFx1MDVlOVx1
MDVkNFx1MDVkMFx1MDVlMFx1MDVkOFx1MDVlMFx1MDVkNCBcdTA1ZDRcdTA1ZDdcdTA1ZDlcdTA1
ZTZcdTA1ZDVcdTA1ZTBcdTA1ZDlcdTA1ZWEgXHUwNWRlXHUwNWQ3XHUwNWQ1XHUwNWQxXHUwNWU4
XHUwNWVhIFx1MDVkYy17bWljfSAoXHUwNWRlXHUwNWQ3XHUwNWQxXHUwNWU4IFUuRkwgXHUwNWRj
XHUwNWQ3XHUwNWQ1XHUwNWU1IFx1MDVlMlx1MDVkMyBcdTA1ZDRcdTA1ZTFcdTA1ZDVcdTA1ZTMp
LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImVh
Y2giOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWUwXHUwNWQ3IFx1
MDVkMFx1MDVlYSB7bWljfSBcdTA1ZGJcdTA1ZGEgXHUwNWU5XHUwNWQxXHUwNWQ5XHUwNWUwXHUw
NWQ1IFx1MDVkY1x1MDVkMVx1MDVkOVx1MDVkZiB7ZG9uZ2xlfSBcdTA1ZDlcdTA1ZTk6IHt2YWx1
ZX0uIFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNSBcdTA1ZDJcdTA1ZDVcdTA1ZDFcdTA1ZDQgXHUw
NWQ1XHUwNWQwXHUwNWQ1XHUwNWVhXHUwNWQ0IFx1MDVkMFx1MDVkNVx1MDVlOFx1MDVkOVx1MDVk
OVx1MDVlMFx1MDVkOFx1MDVlNlx1MDVkOVx1MDVkNCBcdTA1ZDFcdTA1ZGJcdTA1ZGMgXHUwNWQ0
XHUwNWU2XHUwNWUyXHUwNWQzXHUwNWQ5XHUwNWRkLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0
IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRlXHUwNWQzXHUw
NWQ1XHUwNWQzIFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZGVcdTA1ZThcdTA1ZDdcdTA1ZTcgXHUw
NWQxXHUwNWUxXHUwNWU4XHUwNWQ4LCBcdTA1ZDdcdTA1ZDZcdTA1ZDVcdTA1ZTggXHUwNWRjLUJC
IFx1MDVkNVx1MDVkY1x1MDVkN1x1MDVlNSBcIlx1MDVkNFx1MDVkMVx1MDVkMFwiLiBcdTA1ZDBc
dTA1ZDdcdTA1ZThcdTA1ZDkgXHUwNWQ0XHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQ4XHUwNWQ0IFx1
MDVkNFx1MDVlN1x1MDVkY1x1MDVkMyBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWRlXHUwNWU4XHUw
NWQ3XHUwNWU3LiBcdTA1ZDBcdTA1ZGQgXHUwNWQ0XHUwNWQwXHUwNWQ1XHUwNWQxXHUwNWQzXHUw
NWRmIDEwMCUsIFx1MDVlOFx1MDVlOVx1MDVkNVx1MDVkZCBcdTA1ZDVcdTA1ZDRcdTA1ZGVcdTA1
ZTlcdTA1ZGEuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfQogICAgICBdLAog
ICAgICAiZmluaXNoIjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVlMFx1MDVl
YVx1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWQ1XHUwNWRjXHUwNWRjXHUwNWQ0
IFx1MDVkZS17bWljfSBcdTA1ZDVcdTA1ZDRcdTA1ZDdcdTA1ZDZcdTA1ZTggXHUwNWQwXHUwNWVh
IFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZGNcdTA1ZTRcdTA1ZDNcdTA1ZDlcdTA1ZGQg
XHUwNWRjXHUwNWU0XHUwNWUwXHUwNWQ5IFx1MDVkNFx1MDVkMVx1MDVkM1x1MDVkOVx1MDVlN1x1
MDVkNCBcdTA1ZDRcdTA1ZDFcdTA1ZDBcdTA1ZDQuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQi
CiAgICAgICAgfQogICAgICBdCiAgICB9LAogICAgewogICAgICAiaWQiOiAiYTA5LWRvbmdsZS1w
bGFjZW1lbnQiLAogICAgICAic3RhZ2UiOiA1LAogICAgICAidGl0bGUiOiAiXHUwNWRlXHUwNWQ5
XHUwNWU3XHUwNWQ1XHUwNWRkIFx1MDVkNFx1MDVkM1x1MDVkNVx1MDVlMFx1MDVkMlx1MDVkYzog
XHUwNWQ5XHUwNWU5XHUwNWQ5XHUwNWU4XHUwNWQ1XHUwNWVhIFx1MDVkMS1CQiBcdTA1ZGVcdTA1
ZDVcdTA1ZGMgXHUwNWRiXHUwNWQxXHUwNWRjIFx1MDVkZVx1MDVkMFx1MDVlOFx1MDVkOVx1MDVk
YSIsCiAgICAgICJ3aHkiOiAiXHUwNWQ0XHUwNWRlXHUwNWQ3XHUwNWU5XHUwNWQxIFx1MDVkN1x1
MDVkNVx1MDVlMVx1MDVkZCBcdTA1ZDVcdTA1ZGVcdTA1ZThcdTA1ZTJcdTA1ZDlcdTA1ZTkgMi40
IEdIei4gXHUwNWRlXHUwNWQ1XHUwNWQzXHUwNWQzIFx1MDVkYlx1MDVkZVx1MDVkNCBcdTA1ZGJc
dTA1ZDFcdTA1ZGMgVVNCIFx1MDVkZVx1MDVkMFx1MDVlOFx1MDVkOVx1MDVkYSBcdTA1ZTlcdTA1
ZGVcdTA1ZDVcdTA1ZTZcdTA1ZDlcdTA1ZDAgXHUwNWQwXHUwNWVhIHtkb25nbGV9IFx1MDVkZVx1
MDVkNFx1MDVlNlx1MDVkYyBcdTA1ZGVcdTA1ZDVcdTA1ZTFcdTA1ZDlcdTA1ZTMuIiwKICAgICAg
Im1vZGUiOiAicmFkaW8iLAogICAgICAicmVjb3JkIjogdHJ1ZSwKICAgICAgInNldHRsZV9zIjog
NSwKICAgICAgImdlYXIiOiBbCiAgICAgICAgIlx1MDVlMVx1MDVkNVx1MDVkY1x1MDVkY1x1MDVl
YSBMaVBvIFx1MDVlN1x1MDVkOFx1MDVlMFx1MDVkNCIsCiAgICAgICAgIlx1MDVlMVx1MDVlOFx1
MDVkOCBcdTA1ZGVcdTA1ZDNcdTA1ZDlcdTA1ZDNcdTA1ZDQiLAogICAgICAgICJcdTA1ZGJcdTA1
ZDFcdTA1ZGMgVVNCIFx1MDVkZVx1MDVkMFx1MDVlOFx1MDVkOVx1MDVkYSAxIFx1MDVkZVx1MDVk
OFx1MDVlOCIKICAgICAgXSwKICAgICAgInNldHVwIjogWwogICAgICAgICJ7bWljfSBcdTA1ZTJc
dTA1ZGMgXHUwNWUxXHUwNWQ1XHUwNWRjXHUwNWRjXHUwNWVhIExpUG8sIDEwIFx1MDVkZVx1MDVk
OFx1MDVlOCBcdTA1ZGUte2RvbmdsZX0sIFx1MDVlN1x1MDVkNSBcdTA1ZThcdTA1ZDBcdTA1ZDlc
dTA1ZDlcdTA1ZDQuIgogICAgICBdLAogICAgICAicGFyYW1zIjogewogICAgICAgICJsaW5rIjog
ImVzcG5vdyIsCiAgICAgICAgInNyYyI6ICJ0b25lIiwKICAgICAgICAicmF0ZSI6IDE2MDAwLAog
ICAgICAgICJjb2RlYyI6ICJhZHBjbSIsCiAgICAgICAgImZyYW1lX21zIjogMjAsCiAgICAgICAg
InR4cHdyIjogOCwKICAgICAgICAiY2giOiA2CiAgICAgIH0sCiAgICAgICJzd2VlcCI6IG51bGws
CiAgICAgICJtYW51YWxfc3dlZXAiOiB7CiAgICAgICAgImZpZWxkIjogIm5vdGVzIiwKICAgICAg
ICAidmFsdWVzIjogWwogICAgICAgICAgIlVTQiBcdTA1ZDlcdTA1ZTlcdTA1ZDlcdTA1ZTgiLAog
ICAgICAgICAgIlx1MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZGVcdTA1ZDBcdTA1ZThcdTA1ZDlcdTA1
ZGEgMSBcdTA1ZGVcdTA1ZDhcdTA1ZTgiCiAgICAgICAgXQogICAgICB9LAogICAgICAic3RlcF9z
IjogMjAsCiAgICAgICJzaWduYWwiOiAibm9uZSIsCiAgICAgICJtZXRyaWNzIjogWwogICAgICAg
ICJyc3NpX2F2ZyIsCiAgICAgICAgInJzc2lfbWluIiwKICAgICAgICAibG9zc19wY3QiLAogICAg
ICAgICJkcm9wb3V0cyIKICAgICAgXSwKICAgICAgIm1hbnVhbCI6IFsKICAgICAgICAibm90ZXMi
CiAgICAgIF0sCiAgICAgICJwcmVwIjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1
MDVlMFx1MDVlYVx1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWRiXHUwNWQxXHUwNWRjIFx1MDVkNC1V
U0IgXHUwNWRlLXttaWN9LiIsCiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29mZiIKICAgICAg
ICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVlMFx1MDVlYVx1MDVlNyBcdTA1
ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVkZS17bWljfSAoXHUwNWQwXHUw
NWRkIFx1MDVkZVx1MDVkN1x1MDVkNVx1MDVkMVx1MDVlOCkuIiwKICAgICAgICAgICJ3YWl0Ijog
Im5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1
ZDFcdTA1ZTggXHUwNWUxXHUwNWQ1XHUwNWRjXHUwNWRjXHUwNWVhIExpUG8gXHUwNWQ4XHUwNWUy
XHUwNWQ1XHUwNWUwXHUwNWQ0IChcdTA1ZGVcdTA1ZTJcdTA1ZGMgMy44IFYpIFx1MDVkYy17bWlj
fTogXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVkYy1CQVQrLCBcdTA1ZTlcdTA1ZDdcdTA1
ZDVcdTA1ZTggXHUwNWRjLUJBVFx1MjIxMi4iLAogICAgICAgICAgIndhaXQiOiAibWljX2xpbmsi
CiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1
ZDAgXHUwNWU5XHUwNWQ0XHUwNWQwXHUwNWUwXHUwNWQ4XHUwNWUwXHUwNWQ0IFx1MDVkNFx1MDVk
N1x1MDVkOVx1MDVlNlx1MDVkNVx1MDVlMFx1MDVkOVx1MDVlYSBcdTA1ZGVcdTA1ZDdcdTA1ZDVc
dTA1ZDFcdTA1ZThcdTA1ZWEgXHUwNWRjLXttaWN9IChcdTA1ZGVcdTA1ZDdcdTA1ZDFcdTA1ZTgg
VS5GTCBcdTA1ZGNcdTA1ZDdcdTA1ZDVcdTA1ZTUgXHUwNWUyXHUwNWQzIFx1MDVkNFx1MDVlMVx1
MDVkNVx1MDVlMykuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAg
ICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZTBcdTA1ZDcgXHUwNWQwXHUwNWVhIHtt
aWN9IDEwIFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZGUte2RvbmdsZX0sIFx1MDVkMVx1MDVkMlx1
MDVkNVx1MDVkMVx1MDVkNCAxIFx1MDVkZVx1MDVkOFx1MDVlOCwgXHUwNWU3XHUwNWQ1IFx1MDVl
OFx1MDVkMFx1MDVkOVx1MDVkOVx1MDVkNC4ge2RvbmdsZX0gXHUwNWRjXHUwNWQwIFx1MDVkNlx1
MDVkNi4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAg
ICJlYWNoIjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkZVx1MDVkOVx1MDVl
N1x1MDVkNVx1MDVkZCB7ZG9uZ2xlfSBcdTA1ZDFcdTA1ZTZcdTA1ZTJcdTA1ZDMgXHUwNWQ0XHUw
NWQ2XHUwNWQ0OiB7dmFsdWV9LiBcdTA1ZDFcdTA1ZTZcdTA1ZTJcdTA1ZDMgXCJcdTA1ZGJcdTA1
ZDFcdTA1ZGMgXHUwNWRlXHUwNWQwXHUwNWU4XHUwNWQ5XHUwNWRhXCI6IFx1MDVlMFx1MDVlYVx1
MDVlNyBcdTA1ZDBcdTA1ZWEge2RvbmdsZX0sIFx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZDBcdTA1
ZDVcdTA1ZWFcdTA1ZDUgXHUwNWRjXHUwNWRiXHUwNWQxXHUwNWRjIFx1MDVkZVx1MDVkMFx1MDVl
OFx1MDVkOVx1MDVkYSAxIFx1MDVkZVx1MDVkOFx1MDVlOCwgXHUwNWQ0XHUwNWUwXHUwNWQ3IFx1
MDVkMFx1MDVkNVx1MDVlYVx1MDVkNSBcdTA1ZGVcdTA1ZDVcdTA1ZDJcdTA1ZDFcdTA1ZDQsIFx1
MDVkNVx1MDVkN1x1MDVkYlx1MDVkNCAxMCBcdTA1ZTlcdTA1ZTBcdTA1ZDlcdTA1ZDVcdTA1ZWEu
IiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAg
ICAidGV4dCI6ICJcdTA1ZDRcdTA1ZGVcdTA1ZWFcdTA1ZGYgXHUwNWU5LXtkb25nbGV9IFx1MDVk
OVx1MDVlOVx1MDVkZVx1MDVlMiBcdTA1ZDBcdTA1ZWEge21pY30uIiwKICAgICAgICAgICJ3YWl0
IjogIm1pY19saW5rIgogICAgICAgIH0KICAgICAgXSwKICAgICAgImZpbmlzaCI6IFsKICAgICAg
ICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZDdcdTA1ZDZcdTA1ZTggXHUwNWQwXHUw
NWVhIHtkb25nbGV9IFx1MDVkOVx1MDVlOVx1MDVkOVx1MDVlOFx1MDVkNVx1MDVlYSBcdTA1ZGMt
QkIgXHUwNWQwXHUwNWRkIFx1MDVlYVx1MDVlOFx1MDVlNlx1MDVkNCwgXHUwNWQ1XHUwNWQ0XHUw
NWRlXHUwNWVhXHUwNWRmIFx1MDVlOVx1MDVkOVx1MDVkNVx1MDVlNFx1MDVkOVx1MDVlMi4iLAog
ICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0
ZXh0IjogIlx1MDVlMFx1MDVlYVx1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWQ1
XHUwNWRjXHUwNWRjXHUwNWQ0IFx1MDVkZS17bWljfSBcdTA1ZDVcdTA1ZDRcdTA1ZDdcdTA1ZDZc
dTA1ZTggXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZGNcdTA1ZTRc
dTA1ZDNcdTA1ZDlcdTA1ZGQgXHUwNWRjXHUwNWU0XHUwNWUwXHUwNWQ5IFx1MDVkNFx1MDVkMVx1
MDVkM1x1MDVkOVx1MDVlN1x1MDVkNCBcdTA1ZDRcdTA1ZDFcdTA1ZDBcdTA1ZDQuIiwKICAgICAg
ICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfQogICAgICBdLAogICAgICAibmVlZHNfZ2VhciI6
ICJcdTA1ZGJcdTA1ZDFcdTA1ZGMgVVNCIFx1MDVkZVx1MDVkMFx1MDVlOFx1MDVkOVx1MDVkYSAx
IFx1MDVkZSciCiAgICB9LAogICAgewogICAgICAiaWQiOiAiYjAxLWJyb3dub3V0LXN3ZWVwIiwK
ICAgICAgInN0YWdlIjogNiwKICAgICAgInRpdGxlIjogIlx1MDVkZVx1MDVlYVx1MDVkNyBcdTA1
ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZDQgXHUwNWQ5XHUwNWQ1XHUwNWU4XHUwNWQzOiA0LjIg
XHUwNWUyXHUwNWQzIDIuOCBWIiwKICAgICAgIndoeSI6ICJcdTA1ZDBcdTA1ZDlcdTA1ZTRcdTA1
ZDQgXHUwNWQ0XHUwNWQwXHUwNWQ1XHUwNWQzXHUwNWQ5XHUwNWQ1IFx1MDVkNVx1MDVkNFx1MDVl
N1x1MDVkOVx1MDVlOVx1MDVkNVx1MDVlOCBcdTA1ZGVcdTA1ZWFcdTA1ZDdcdTA1ZDlcdTA1ZGNc
dTA1ZDlcdTA1ZGQgXHUwNWRjXHUwNWQ0XHUwNWQ5XHUwNWU0XHUwNWQyXHUwNWUyIFx1MDVkNVx1
MDVkMFx1MDVkOVx1MDVlNFx1MDVkNCBcdTA1ZDRcdTA1ZGNcdTA1ZDVcdTA1ZDcgXHUwNWRlXHUw
NWVhXHUwNWQwXHUwNWU0XHUwNWUxLiBcdTA1ZTdcdTA1ZDVcdTA1ZDFcdTA1ZTIgXHUwNWRlXHUw
NWVhXHUwNWQ3IFx1MDVlMFx1MDVkOVx1MDVlYVx1MDVkNVx1MDVlNyBcdTA1ZDVcdTA1ZTBcdTA1
ZTRcdTA1ZDcgXHUwNWUxXHUwNWQ1XHUwNWRjXHUwNWRjXHUwNWQ0IFx1MDVlOVx1MDVkOVx1MDVk
ZVx1MDVkNVx1MDVlOVx1MDVkOS4iLAogICAgICAibW9kZSI6ICJwb3dlciIsCiAgICAgICJyZWNv
cmQiOiB0cnVlLAogICAgICAic2V0dGxlX3MiOiAxNSwKICAgICAgImdlYXIiOiBbCiAgICAgICAg
Ilx1MDVlMVx1MDVlNFx1MDVlNyIsCiAgICAgICAgIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1
MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIChcdTA1ZDZcdTA1ZThcdTA1ZGQpIiwKICAgICAgICAi
XHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIgKFx1MDVk
ZVx1MDVlYVx1MDVkNykiCiAgICAgIF0sCiAgICAgICJzZXR1cCI6IFsKICAgICAgICAiXHUwNWUx
XHUwNWU0XHUwNWU3IFx1MDVkM1x1MDVlOFx1MDVkYSBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhc
dTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSwgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5
XHUwNWRlXHUwNWQ4XHUwNWU4IEIgXHUwNWUyXHUwNWRjIFx1MDVkNFx1MDVlNFx1MDVkM1x1MDVk
OVx1MDVkZCwge2RvbmdsZX0gXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkMFx1MDVkN1x1MDVkMy4i
CiAgICAgIF0sCiAgICAgICJwYXJhbXMiOiB7CiAgICAgICAgImxpbmsiOiAiZXNwbm93IiwKICAg
ICAgICAic3JjIjogInRvbmUiLAogICAgICAgICJyYXRlIjogMTYwMDAsCiAgICAgICAgImNvZGVj
IjogImFkcGNtIiwKICAgICAgICAiZnJhbWVfbXMiOiAyMCwKICAgICAgICAidHhwd3IiOiAyMCwK
ICAgICAgICAiY3B1IjogMjQwCiAgICAgIH0sCiAgICAgICJzd2VlcCI6IG51bGwsCiAgICAgICJt
YW51YWxfc3dlZXAiOiB7CiAgICAgICAgImZpZWxkIjogIlYiLAogICAgICAgICJ2YWx1ZXMiOiBb
CiAgICAgICAgICA0LjIsCiAgICAgICAgICAzLjksCiAgICAgICAgICAzLjcsCiAgICAgICAgICAz
LjUsCiAgICAgICAgICAzLjQsCiAgICAgICAgICAzLjMsCiAgICAgICAgICAzLjIsCiAgICAgICAg
ICAzLjEsCiAgICAgICAgICAzLAogICAgICAgICAgMi45LAogICAgICAgICAgMi44CiAgICAgICAg
XQogICAgICB9LAogICAgICAic3RlcF9zIjogMTUsCiAgICAgICJzaWduYWwiOiAibm9uZSIsCiAg
ICAgICJtZXRyaWNzIjogWwogICAgICAgICJsb3NzX3BjdCIsCiAgICAgICAgImRyb3BvdXRzIiwK
ICAgICAgICAic25yX2RiIiwKICAgICAgICAidGhkX3BjdCIsCiAgICAgICAgInRlbXBfYyIsCiAg
ICAgICAgInJzc2lfYXZnIgogICAgICBdLAogICAgICAibWFudWFsIjogWwogICAgICAgICJWIiwK
ICAgICAgICAibUFfYXZnIiwKICAgICAgICAibm90ZXMiCiAgICAgIF0sCiAgICAgICJwcmVwIjog
WwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkYlx1MDVkMVx1MDVkNCBcdTA1ZDBc
dTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1
MDVlNyAoT1VUUFVUIE9GRikuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwK
ICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGJcdTA1ZDVcdTA1ZDVcdTA1ZGYgXHUw
NWQxXHUwNWUxXHUwNWU0XHUwNWU3IDMuOTAgViBcdTA1ZDVcdTA1ZDRcdTA1ZDJcdTA1ZDFcdTA1
ZGNcdTA1ZWEgXHUwNWQ2XHUwNWU4XHUwNWRkIDAuNTAgQS4iLAogICAgICAgICAgIndhaXQiOiAi
bmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkZVx1MDVk
NVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBOiBcdTA1ZDdcdTA1ZDVcdTA1
ZDggXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVkY1x1MDVlOVx1MDVlN1x1MDVlMiBtQSwg
XHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVlOVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZGNcdTA1ZTlc
dTA1ZTdcdTA1ZTIgQ09NLiBcdTA1ZDdcdTA1ZDVcdTA1ZDJcdTA1ZDQgXHUwNWUyXHUwNWRjIG1B
IERDLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAg
ICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkMFx1MDVkM1x1MDVkNVx1MDVk
ZCBcdTA1ZTlcdTA1ZGMgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3ICgrKSBcdTA1ZDBcdTA1ZGMg
XHUwNWU5XHUwNWU3XHUwNWUyIG1BIFx1MDVlOVx1MDVkYyBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1
ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIK
ICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkNVx1MDVk
OCBcdTA1ZGUtQ09NIFx1MDVlOVx1MDVkYyBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlc
dTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZDBcdTA1ZGMgXHUwNWU0XHUwNWQzIEJBVCsgXHUwNWQx
XHUwNWQyXHUwNWQxIHttaWN9LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0s
CiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVlOVx1
MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZTlcdTA1ZGMgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChc
dTIyMTIpIFx1MDVkMFx1MDVkYyBcdTA1ZTRcdTA1ZDMgQkFUXHUyMjEyIFx1MDVkMVx1MDVkMlx1
MDVkMSB7bWljfS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAg
IHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVk
ZVx1MDVkOFx1MDVlOCBCOiBcdTA1ZDdcdTA1ZDVcdTA1ZDJcdTA1ZDQgXHUwNWUyXHUwNWRjIFYg
REMuIFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWUyXHUw
NWRjIEJBVCssIFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUw
NWUyXHUwNWRjIEJBVFx1MjIxMiBcdTA1ZTlcdTA1ZGMge21pY30uIiwKICAgICAgICAgICJ3YWl0
IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDVc
dTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWRiXHUwNWQxXHUwNWRjIFx1MDVkNFx1MDVkN1x1
MDVlYVx1MDVkNVx1MDVkYSBcdTA1ZGVcdTA1ZDdcdTA1ZDFcdTA1ZTggXHUwNWQwXHUwNWVhIHtt
aWN9IFx1MDVkYy1CQi4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIsCiAgICAgICAgICAiY2Fi
bGUiOiAiY3V0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQw
XHUwNWRkIFx1MDVkYlx1MDVkMVx1MDVkYyBVU0IgXHUwNWRlXHUwNWQ3XHUwNWQ1XHUwNWQxXHUw
NWU4IFx1MDVkYy17bWljfSwgXHUwNWUwXHUwNWVhXHUwNWU3IFx1MDVkMFx1MDVkNVx1MDVlYVx1
MDVkNS4iLAogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vZmYiLAogICAgICAgICAgImNhYmxl
IjogInJlZ3VsYXIiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1
ZDRcdTA1ZDNcdTA1ZGNcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVk
MFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBPTikuIFx1MDVkZVx1MDVk
NVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIFx1MDVlNlx1MDVlOFx1MDVk
OVx1MDVkYSBcdTA1ZGNcdTA1ZDRcdTA1ZThcdTA1ZDBcdTA1ZDVcdTA1ZWEgMy44NSBcdTA1ZTJc
dTA1ZDMgMy45NSBWLiIsCiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29uIiwKICAgICAgICAg
ICJjYWJsZSI6ICJjdXQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJc
dTA1ZDRcdTA1ZDNcdTA1ZGNcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1
MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBPTikuIFx1MDVkZVx1
MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIFx1MDVlNlx1MDVlOFx1
MDVkOVx1MDVkYSBcdTA1ZGNcdTA1ZDRcdTA1ZThcdTA1ZDBcdTA1ZDVcdTA1ZWEgMy44NSBcdTA1
ZTJcdTA1ZDMgMy45NSBWLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IiwKICAgICAgICAgICJj
YWJsZSI6ICJyZWd1bGFyIgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAi
XHUwNWQ0XHUwNWUwXHUwNWQ3IFx1MDVkMFx1MDVlYSB7bWljfSAxIFx1MDVkZVx1MDVkOFx1MDVl
OCBcdTA1ZGUte2RvbmdsZX0sIFx1MDVlOVx1MDVlMFx1MDVkOVx1MDVkNFx1MDVkZCBcdTA1ZTJc
dTA1ZGMgXHUwNWQ0XHUwNWU5XHUwNWQ1XHUwNWRjXHUwNWQ3XHUwNWRmLCBcdTA1ZDFcdTA1ZGNc
dTA1ZDkgXHUwNWQ3XHUwNWU0XHUwNWU2XHUwNWQ5XHUwNWRkIFx1MDVkMVx1MDVkOVx1MDVlMFx1
MDVkOVx1MDVkNFx1MDVkZC4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAog
ICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVlOFx1MDVlNyBcdTA1ZDlcdTA1ZThcdTA1
ZDlcdTA1ZDNcdTA1ZDQsIFx1MDVlNlx1MDVlMlx1MDVkMyBcdTA1ZDBcdTA1ZDdcdTA1ZThcdTA1
ZDkgXHUwNWU2XHUwNWUyXHUwNWQzLiBcdTA1ZDBcdTA1ZGQge21pY30gXHUwNWQ0XHUwNWVhXHUw
NWQwXHUwNWU0XHUwNWUxLCBcdTA1ZThcdTA1ZTlcdTA1ZDVcdTA1ZGQgXHUwNWQxXHUwNWQ0XHUw
NWUyXHUwNWU4XHUwNWQ1XHUwNWVhIFx1MDVkNVx1MDVkNFx1MDVlMlx1MDVkY1x1MDVkNCBcdTA1
ZGMtMy45MCBWIFx1MDVkY1x1MDVlNFx1MDVlMFx1MDVkOSBcdTA1ZGJcdTA1ZGMgXHUwNWQzXHUw
NWQxXHUwNWU4IFx1MDVkMFx1MDVkN1x1MDVlOC4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIK
ICAgICAgICB9CiAgICAgIF0sCiAgICAgICJlYWNoIjogWwogICAgICAgIHsKICAgICAgICAgICJ0
ZXh0IjogIlx1MDVkYlx1MDVkNVx1MDVkNVx1MDVkZiBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUx
XHUwNWU0XHUwNWU3IFx1MDVkYlx1MDVkYSBcdTA1ZTlcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhc
dTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiBcdTA1ZGVcdTA1ZThcdTA1ZDBcdTA1ZDQge3ZhbHVl
fSBWIChcdTAwYjEwLjAyKS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAog
ICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkMVx1MDVkNlx1MDVkZVx1MDVkZiBcdTA1
ZDRcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDhcdTA1ZDQgXHUwNWQ0XHUwNWUxXHUwNWVhXHUwNWRi
XHUwNWRjIFx1MDVlMlx1MDVkYyBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVc
dTA1ZDhcdTA1ZTggQSBcdTA1ZDVcdTA1ZDZcdTA1ZGJcdTA1ZDVcdTA1ZTggXHUwNWUyXHUwNWU4
XHUwNWRhIFx1MDVkZVx1MDVkZVx1MDVkNVx1MDVlNlx1MDVlMi4gXHUwNWQxXHUwNWUxXHUwNWQ1
XHUwNWUzIFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkMyBcdTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDUg
KG1BKSBcdTA1ZDVcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWRlXHUwNWVhXHUwNWQ3IFx1MDVkZVx1
MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIChWKS4iLAog
ICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJmaW5pc2gi
OiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWQ3XHUwNWQ2XHUwNWU4
IFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUwNWRjLTMuOTAgVi4iLAog
ICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0KICAgIH0sCiAgICB7CiAg
ICAgICJpZCI6ICJiMDItbGlwby1zYWciLAogICAgICAic3RhZ2UiOiA2LAogICAgICAidGl0bGUi
OiAiXHUwNWUxXHUwNWQ1XHUwNWRjXHUwNWRjXHUwNWVhIExpUG8gXHUwNWU3XHUwNWQ4XHUwNWUw
XHUwNWQ0OiBcdTA1ZTlcdTA1ZTdcdTA1ZDlcdTA1ZTJcdTA1ZWEgXHUwNWRlXHUwNWVhXHUwNWQ3
IFx1MDVkMVx1MDVlNFx1MDVlOFx1MDVlNlx1MDVkOSBcdTA1ZTlcdTA1ZDlcdTA1ZDNcdTA1ZDVc
dTA1ZTgiLAogICAgICAid2h5IjogIlx1MDVkY1x1MDVlMVx1MDVkNVx1MDVkY1x1MDVkY1x1MDVk
NCBcdTA1ZTdcdTA1ZDhcdTA1ZTBcdTA1ZDQgXHUwNWQ5XHUwNWU5IFx1MDVkNFx1MDVlYVx1MDVl
MFx1MDVkMlx1MDVkM1x1MDVkNVx1MDVlYSBcdTA1ZTRcdTA1ZTBcdTA1ZDlcdTA1ZGVcdTA1ZDlc
dTA1ZWEsIFx1MDVkNVx1MDVlNFx1MDVlOFx1MDVlNlx1MDVkOSBcdTA1ZTlcdTA1ZDlcdTA1ZDNc
dTA1ZDVcdTA1ZTggXHUwNWRlXHUwNWQ1XHUwNWU4XHUwNWQ5XHUwNWQzXHUwNWQ5XHUwNWRkIFx1
MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZGVcdTA1ZWFcdTA1ZDcgXHUwNWRjXHUwNWU4XHUwNWQyXHUw
NWUyLiBcdTA1ZGVcdTA1ZThcdTA1ZDBcdTA1ZDQgXHUwNWQwXHUwNWRkIFx1MDVkNFx1MDVlMVx1
MDVkNVx1MDVkY1x1MDVkY1x1MDVkNCBcdTA1ZTlcdTA1ZDFcdTA1ZDdcdTA1ZThcdTA1ZTBcdTA1
ZDUgXHUwNWVhXHUwNWQwXHUwNWVhXHUwNWQ3XHUwNWRjIFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1
ZGNcdTA1ZDVcdTA1ZDcgXHUwNWQxXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVkMlx1MDVk
MVx1MDVkNVx1MDVkNC4iLAogICAgICAibW9kZSI6ICJwb3dlciIsCiAgICAgICJyZWNvcmQiOiB0
cnVlLAogICAgICAic2V0dGxlX3MiOiA1LAogICAgICAiZ2VhciI6IFsKICAgICAgICAiXHUwNWUx
XHUwNWQ1XHUwNWRjXHUwNWRjXHUwNWVhIExpUG8gXHUwNWU3XHUwNWQ4XHUwNWUwXHUwNWQ0IiwK
ICAgICAgICAiXHUwNWUxXHUwNWU3XHUwNWQ1XHUwNWU0ICsgXHUwNWU0XHUwNWU4XHUwNWQ1XHUw
NWQxIiwKICAgICAgICAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4
XHUwNWU4IEIgKFx1MDVkZVx1MDVlYVx1MDVkNykiCiAgICAgIF0sCiAgICAgICJzZXR1cCI6IFsK
ICAgICAgICAie21pY30gXHUwNWUyXHUwNWRjIFx1MDVlMVx1MDVkNVx1MDVkY1x1MDVkY1x1MDVl
YSBMaVBvLCBcdTA1ZTFcdTA1ZTdcdTA1ZDVcdTA1ZTQgXHUwNWQ1XHUwNWRlXHUwNWQ1XHUwNWRj
XHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIgXHUwNWUyXHUwNWRjIFx1MDVkNFx1MDVl
NFx1MDVkM1x1MDVkOVx1MDVkZCwge2RvbmdsZX0gXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkMFx1
MDVkN1x1MDVkMy4iCiAgICAgIF0sCiAgICAgICJwYXJhbXMiOiB7CiAgICAgICAgImxpbmsiOiAi
ZXNwbm93IiwKICAgICAgICAic3JjIjogInRvbmUiLAogICAgICAgICJyYXRlIjogMTYwMDAsCiAg
ICAgICAgImNvZGVjIjogImFkcGNtIiwKICAgICAgICAiZnJhbWVfbXMiOiAyMCwKICAgICAgICAi
Y3B1IjogMjQwCiAgICAgIH0sCiAgICAgICJzd2VlcCI6IHsKICAgICAgICAia2V5IjogInR4cHdy
IiwKICAgICAgICAidmFsdWVzIjogWwogICAgICAgICAgOCwKICAgICAgICAgIDE0LAogICAgICAg
ICAgMjAKICAgICAgICBdCiAgICAgIH0sCiAgICAgICJzdGVwX3MiOiAyMCwKICAgICAgInNpZ25h
bCI6ICJub25lIiwKICAgICAgIm1ldHJpY3MiOiBbCiAgICAgICAgImxvc3NfcGN0IiwKICAgICAg
ICAiZHJvcG91dHMiLAogICAgICAgICJkcm9wb3V0X21heF9tcyIKICAgICAgXSwKICAgICAgIm1h
bnVhbCI6IFsKICAgICAgICAiViIsCiAgICAgICAgIlZfc2FnIiwKICAgICAgICAibm90ZXMiCiAg
ICAgIF0sCiAgICAgICJwcmVwIjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVk
Ylx1MDVkMVx1MDVkNCBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVh
IFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZDVcdTA1ZTBcdTA1ZWFcdTA1ZTcgXHUwNWQw
XHUwNWVhIFx1MDVkN1x1MDVkNVx1MDVkOFx1MDVkOSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcg
XHUwNWQ1XHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEg
XHUwNWRlLXttaWN9LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAg
ICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVlMVx1MDVkNVx1
MDVkY1x1MDVkY1x1MDVlYSBMaVBvIChcdTA1ZThcdTA1ZTlcdTA1ZDVcdTA1ZGQgXHUwNWQxXHUw
NWQ0XHUwNWUyXHUwNWU4XHUwNWQ1XHUwNWVhIFx1MDVkM1x1MDVkMlx1MDVkZCBcdTA1ZDUtbUFo
KTogXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVkYy1CQVQrLCBcdTA1ZTlcdTA1ZDdcdTA1
ZDVcdTA1ZTggXHUwNWRjLUJBVFx1MjIxMiBcdTA1ZTlcdTA1ZGMge21pY30uIiwKICAgICAgICAg
ICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJc
dTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWRiXHUwNWQxXHUwNWRjIFx1MDVkNFx1
MDVkN1x1MDVlYVx1MDVkNVx1MDVkYSBcdTA1ZGVcdTA1ZDdcdTA1ZDFcdTA1ZTggXHUwNWQwXHUw
NWVhIHttaWN9IFx1MDVkYy1CQi4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIsCiAgICAgICAg
ICAiY2FibGUiOiAiY3V0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAi
XHUwNWQwXHUwNWRkIFx1MDVkYlx1MDVkMVx1MDVkYyBVU0IgXHUwNWRlXHUwNWQ3XHUwNWQ1XHUw
NWQxXHUwNWU4IFx1MDVkYy17bWljfSwgXHUwNWUwXHUwNWVhXHUwNWU3IFx1MDVkMFx1MDVkNVx1
MDVlYVx1MDVkNS4iLAogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vZmYiLAogICAgICAgICAg
ImNhYmxlIjogInJlZ3VsYXIiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6
ICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQjogXHUw
NWQ3XHUwNWQ1XHUwNWQyXHUwNWQ0IFx1MDVlMlx1MDVkYyBWIERDLiBcdTA1ZDdcdTA1ZDVcdTA1
ZDggXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVlMlx1MDVkYyBCQVQrLCBcdTA1ZDdcdTA1
ZDVcdTA1ZDggXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVlMlx1MDVkYyBCQVRcdTIyMTIg
XHUwNWU5XHUwNWRjIHttaWN9LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0s
CiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWUwXHUwNWQ3IFx1MDVkMFx1
MDVlYSB7bWljfSAxIFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZGUte2RvbmdsZX0sIFx1MDVlOVx1
MDVlMFx1MDVkOVx1MDVkNFx1MDVkZCBcdTA1ZTJcdTA1ZGMgXHUwNWQ0XHUwNWU5XHUwNWQ1XHUw
NWRjXHUwNWQ3XHUwNWRmLCBcdTA1ZDFcdTA1ZGNcdTA1ZDkgXHUwNWQ3XHUwNWU0XHUwNWU2XHUw
NWQ5XHUwNWRkIFx1MDVkMVx1MDVkOVx1MDVlMFx1MDVkOVx1MDVkNFx1MDVkZC4iLAogICAgICAg
ICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0Ijog
Ilx1MDVlNFx1MDVlOFx1MDVkNVx1MDVkMSBcdTA1ZDRcdTA1ZTFcdTA1ZTdcdTA1ZDVcdTA1ZTQg
XHUwNWQxXHUwNWUyXHUwNWU4XHUwNWQ1XHUwNWU1IDE6IFx1MDVkNFx1MDVlN1x1MDVlNlx1MDVk
NCBcdTA1ZTJcdTA1ZGMgQkFUKywgXHUwNWVhXHUwNWU0XHUwNWUxXHUwNWUwXHUwNWQ5XHUwNWVh
IFx1MDVkNFx1MDVkMFx1MDVkM1x1MDVkZVx1MDVkNCBcdTA1ZTJcdTA1ZGMgQkFUXHUyMjEyLiIs
CiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAg
InRleHQiOiAiXHUwNWUyXHUwNWU4XHUwNWQ1XHUwNWU1IDE6IERDIGNvdXBsaW5nLCAxIFYvZGl2
LiBcdTA1ZTZcdTA1ZDlcdTA1ZTggXHUwNWQ0XHUwNWQ2XHUwNWRlXHUwNWRmOiAyIG1zL2Rpdi4g
XHUwNWQ4XHUwNWU4XHUwNWQ5XHUwNWQyXHUwNWU4OiBGYWxsaW5nLiIsCiAgICAgICAgICAid2Fp
dCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImVhY2giOiBbCiAgICAgICAgewog
ICAgICAgICAgInRleHQiOiAiXHUwNWU3XHUwNWU4XHUwNWQwIFx1MDVkMFx1MDVlYSBcdTA1ZGVc
dTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiBcdTA1ZDVcdTA1ZDZc
dTA1ZGJcdTA1ZDVcdTA1ZTggXHUwNWQwXHUwNWQ1XHUwNWVhXHUwNWQ1IChcdTA1ZGVcdTA1ZWFc
dTA1ZDcgXHUwNWRlXHUwNWUwXHUwNWQ1XHUwNWQ3XHUwNWQ0LCBWKS4iLAogICAgICAgICAgIndh
aXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVk
Ylx1MDVkNVx1MDVkNVx1MDVkZiBcdTA1ZDBcdTA1ZWEgXHUwNWU4XHUwNWRlXHUwNWVhIFx1MDVk
NFx1MDVkOFx1MDVlOFx1MDVkOVx1MDVkMlx1MDVlOCBcdTA1ZGMtMC4wNSBWIFx1MDVkZVx1MDVl
YVx1MDVkN1x1MDVlYSBcdTA1ZGNcdTA1ZGVcdTA1ZWFcdTA1ZDcgXHUwNWQ0XHUwNWQ2XHUwNWQ0
IFx1MDVkNVx1MDVkY1x1MDVkN1x1MDVlNSBTaW5nbGUuIiwKICAgICAgICAgICJ3YWl0IjogIm5l
eHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDBcdTA1ZDdc
dTA1ZThcdTA1ZDkgXHUwNWQ0XHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQ4XHUwNWQ0IFx1MDVlN1x1
MDVlOFx1MDVkMCBcdTA1ZDFcdTA1ZTFcdTA1ZTdcdTA1ZDVcdTA1ZTQgXHUwNWQwXHUwNWVhIFx1
MDVkNFx1MDVlMFx1MDVlN1x1MDVkNVx1MDVkM1x1MDVkNCBcdTA1ZDRcdTA1ZTBcdTA1ZGVcdTA1
ZDVcdTA1ZGJcdTA1ZDQgXHUwNWQxXHUwNWQ5XHUwNWQ1XHUwNWVhXHUwNWU4IFx1MDVkNVx1MDVk
NFx1MDVlN1x1MDVkY1x1MDVkMyBcdTA1ZDEtVl9zYWcuIFx1MDVkMFx1MDVkZCBcdTA1ZGNcdTA1
ZDAgXHUwNWUwXHUwNWVhXHUwNWU0XHUwNWUxLCBcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDMgXHUw
NWQwXHUwNWVhIFx1MDVkZVx1MDVlYVx1MDVkNyBcdTA1ZDRcdTA1ZGVcdTA1ZTBcdTA1ZDVcdTA1
ZDdcdTA1ZDQgXHUwNWQ1XHUwNWQxXHUwNWQ0XHUwNWUyXHUwNWU4XHUwNWQ1XHUwNWVhIFwiXHUw
NWRjXHUwNWQwIFx1MDVlMFx1MDVlYVx1MDVlNFx1MDVlMVwiLiIsCiAgICAgICAgICAid2FpdCI6
ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImZpbmlzaCI6IFsKICAgICAgICB7CiAg
ICAgICAgICAidGV4dCI6ICJcdTA1ZTBcdTA1ZWFcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkNFx1
MDVlMVx1MDVkNVx1MDVkY1x1MDVkY1x1MDVkNCBcdTA1ZGUte21pY30gXHUwNWQ1XHUwNWQ0XHUw
NWQ3XHUwNWQ2XHUwNWU4IFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUw
NWQzXHUwNWU4XHUwNWRhIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVk
OFx1MDVlOCBBIFx1MDVkY1x1MDVlNFx1MDVlMFx1MDVkOSBcdTA1ZDRcdTA1ZDFcdTA1ZDNcdTA1
ZDlcdTA1ZTdcdTA1ZDQgXHUwNWQ0XHUwNWQxXHUwNWQwXHUwNWQ0LiIsCiAgICAgICAgICAid2Fp
dCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXQogICAgfSwKICAgIHsKICAgICAgImlkIjogImIw
My1jaGFyZ2UtY3VycmVudCIsCiAgICAgICJzdGFnZSI6IDYsCiAgICAgICJ0aXRsZSI6ICJcdTA1
ZDZcdTA1ZThcdTA1ZGQgXHUwNWQ4XHUwNWUyXHUwNWQ5XHUwNWUwXHUwNWQ0IFx1MDVkM1x1MDVl
OFx1MDVkYSBVU0IiLAogICAgICAid2h5IjogIlx1MDVkYlx1MDVkZVx1MDVkNCBcdTA1ZGVcdTA1
ZDRcdTA1ZTgge21pY30gXHUwNWQ4XHUwNWQ1XHUwNWUyXHUwNWRmIFx1MDVlMVx1MDVkNVx1MDVk
Y1x1MDVkY1x1MDVkNCwgXHUwNWQ1XHUwNWQwXHUwNWRkIFx1MDVkNFx1MDVkOFx1MDVlMlx1MDVk
OVx1MDVlMFx1MDVkNCBcdTA1ZGVcdTA1ZGJcdTA1ZTBcdTA1ZDlcdTA1ZTFcdTA1ZDQgXHUwNWU4
XHUwNWUyXHUwNWU5IFx1MDVkY1x1MDVkMFx1MDVkNVx1MDVkM1x1MDVkOVx1MDVkNSAoXHUwNWRl
XHUwNWU5XHUwNWQ1XHUwNWQ1XHUwNWQ5XHUwNWRkIFx1MDVkMFx1MDVlYSBcdTA1ZThcdTA1ZTZc
dTA1ZTRcdTA1ZWEgXHUwNWQ0XHUwNWU4XHUwNWUyXHUwNWU5IFx1MDVkYy1tMDEpLiIsCiAgICAg
ICJtb2RlIjogInVzYiIsCiAgICAgICJyZWNvcmQiOiB0cnVlLAogICAgICAic2V0dGxlX3MiOiAx
NSwKICAgICAgImdlYXIiOiBbCiAgICAgICAgIlx1MDVlMVx1MDVkNVx1MDVkY1x1MDVkY1x1MDVl
YSBMaVBvIFx1MDVkN1x1MDVkY1x1MDVlN1x1MDVkOVx1MDVlYSAoMy42IFx1MDVlMlx1MDVkMyAz
LjggVikiLAogICAgICAgICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1
ZDhcdTA1ZTggQSAoXHUwNWQ2XHUwNWU4XHUwNWRkKSIsCiAgICAgICAgIlx1MDVkZVx1MDVkNVx1
MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIChcdTA1ZGVcdTA1ZWFcdTA1ZDcp
IiwKICAgICAgICAiXHUwNWRiXHUwNWQxXHUwNWRjIFVTQiBcdTA1ZThcdTA1ZDJcdTA1ZDlcdTA1
ZGMiCiAgICAgIF0sCiAgICAgICJzZXR1cCI6IFsKICAgICAgICAiTGlQbyBcdTA1ZDdcdTA1ZGNc
dTA1ZTdcdTA1ZDlcdTA1ZWEgXHUwNWQzXHUwNWU4XHUwNWRhIFx1MDVkZVx1MDVkNVx1MDVkY1x1
MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIFx1MDVlMlx1MDVkYyBCQVQsIHttaWN9IFx1
MDVkMVx1MDVkYlx1MDVkMVx1MDVkYyBVU0IgXHUwNWU4XHUwNWQyXHUwNWQ5XHUwNWRjIChcdTA1
ZGNcdTA1ZDAgXHUwNWQ0XHUwNWQ3XHUwNWVhXHUwNWQ1XHUwNWRhKS4iCiAgICAgIF0sCiAgICAg
ICJwYXJhbXMiOiB7CiAgICAgICAgImxpbmsiOiAidXNiIiwKICAgICAgICAic3JjIjogIm1pYyIs
CiAgICAgICAgInJhdGUiOiAxNjAwMCwKICAgICAgICAiY29kZWMiOiAicGNtMTYiLAogICAgICAg
ICJnYWluIjogMTIsCiAgICAgICAgInJhZGlvIjogMAogICAgICB9LAogICAgICAic3dlZXAiOiBu
dWxsLAogICAgICAic3RlcF9zIjogMjAsCiAgICAgICJzaWduYWwiOiAic2lsZW5jZSIsCiAgICAg
ICJtZXRyaWNzIjogWwogICAgICAgICJmbG9vcl9kYmZzIiwKICAgICAgICAibGV2ZWxfZGJmcyIs
CiAgICAgICAgInRlbXBfYyIKICAgICAgXSwKICAgICAgIm1hbnVhbCI6IFsKICAgICAgICAibUFf
YXZnIiwKICAgICAgICAiViIsCiAgICAgICAgIm5vdGVzIgogICAgICBdLAogICAgICAicHJlcCI6
IFsKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZTBcdTA1ZWFcdTA1ZTcgXHUwNWQw
XHUwNWVhIFx1MDVkNFx1MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZDRcdTA1ZDdcdTA1ZWFcdTA1ZDVc
dTA1ZGEgXHUwNWRlLXttaWN9LiBcdTA1ZDRcdTA1ZDFcdTA1ZDNcdTA1ZDlcdTA1ZTdcdTA1ZDQg
XHUwNWQ0XHUwNWQ2XHUwNWQ1IFx1MDVlNlx1MDVlOFx1MDVkOVx1MDVkYlx1MDVkNCA1IFYgXHUw
NWRlXHUwNWRiXHUwNWQxXHUwNWRjIFx1MDVlOFx1MDVkMlx1MDVkOVx1MDVkYy4iLAogICAgICAg
ICAgIndhaXQiOiAibWljX3VzYl9vZmYiLAogICAgICAgICAgImNhYmxlIjogImN1dCIKICAgICAg
ICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkYlx1MDVkMVx1MDVkNCBcdTA1
ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVl
NFx1MDVlNyBcdTA1ZDVcdTA1ZTBcdTA1ZWFcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkN1x1MDVk
NVx1MDVkOFx1MDVkOSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUwNWRlLXttaWN9LiIsCiAg
ICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRl
eHQiOiAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEE6
IFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWRjXHUwNWU5
XHUwNWU3XHUwNWUyIG1BLCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWRjLUNPTSwgXHUw
NWQ3XHUwNWQ1XHUwNWQyXHUwNWQ0IFx1MDVlMlx1MDVkYyBtQSBEQy4iLAogICAgICAgICAgIndh
aXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVk
MFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZTlcdTA1ZGMgXHUwNWQ0XHUwNWUxXHUwNWQ1XHUwNWRj
XHUwNWRjXHUwNWQ0IFx1MDVkMFx1MDVkYyBcdTA1ZTlcdTA1ZTdcdTA1ZTIgbUEgXHUwNWU5XHUw
NWRjIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBLiBD
T00gXHUwNWU5XHUwNWRjIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVk
OFx1MDVlOCBBIFx1MDVkMFx1MDVkYyBCQVQrIFx1MDVlOVx1MDVkYyB7bWljfS4gXHUwNWU5XHUw
NWQ3XHUwNWQ1XHUwNWU4IFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1
ZGNcdTA1ZDQgXHUwNWQwXHUwNWRjIEJBVFx1MjIxMi4iLAogICAgICAgICAgIndhaXQiOiAibmV4
dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkZVx1MDVkNVx1
MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCOiBcdTA1ZDdcdTA1ZDVcdTA1ZDJc
dTA1ZDQgXHUwNWUyXHUwNWRjIFYgREMuIFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNc
dTA1ZDVcdTA1ZGQgXHUwNWUyXHUwNWRjIEJBVCssIFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZTlc
dTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWUyXHUwNWRjIEJBVFx1MjIxMiBcdTA1ZTlcdTA1ZGMge21p
Y30uIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAg
ICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDFcdTA1ZTggXHUwNWQwXHUwNWVhIHttaWN9IFx1MDVk
MVx1MDVkYlx1MDVkMVx1MDVkYyBVU0IgXHUwNWU4XHUwNWQyXHUwNWQ5XHUwNWRjIFx1MDVkYy1C
Qi4iLAogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vbiIKICAgICAgICB9LAogICAgICAgIHsK
ICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVlMFx1MDVkNyBcdTA1ZDBcdTA1ZWEge21pY30g
XHUwNWUyXHUwNWRjIFx1MDVlMVx1MDVlNFx1MDVkNVx1MDVkMiBcdTA1ZDBcdTA1ZDUgXHUwNWRl
XHUwNWQyXHUwNWQxXHUwNWVhIFx1MDVkZVx1MDVlN1x1MDVkNVx1MDVlNFx1MDVkY1x1MDVlYSwg
XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVkNFx1MDVkZVx1MDVkOVx1MDVlN1x1MDVlOFx1MDVkNVx1
MDVlNFx1MDVkNVx1MDVkZiBcdTA1ZGJcdTA1ZGNcdTA1ZTRcdTA1ZDkgXHUwNWRlXHUwNWUyXHUw
NWRjXHUwNWQ0LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAg
ewogICAgICAgICAgInRleHQiOiAiXHUwNWRiXHUwNWQxXHUwNWQ0IFx1MDVkZVx1MDVkNlx1MDVk
Mlx1MDVkZiBcdTA1ZDVcdTA1ZGVcdTA1ZDBcdTA1ZDVcdTA1ZDVcdTA1ZThcdTA1ZTgsIFx1MDVk
NFx1MDVlOVx1MDVlYVx1MDVlNyBcdTA1ZDRcdTA1ZWFcdTA1ZThcdTA1ZDBcdTA1ZDVcdTA1ZWEg
XHUwNWQxLUJCLCBcdTA1ZDVcdTA1ZDBcdTA1ZGMgXHUwNWVhXHUwNWQzXHUwNWQxXHUwNWU4IFx1
MDVkMVx1MDVkNlx1MDVkZVx1MDVkZiBcdTA1ZDRcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDhcdTA1
ZDQuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfQogICAgICBdLAogICAgICAi
ZWFjaCI6IFsKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDFcdTA1ZDZcdTA1ZGVc
dTA1ZGYgXHUwNWQ0XHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQ4XHUwNWQ0IFx1MDVlN1x1MDVlOFx1
MDVkMCBcdTA1ZDBcdTA1ZWEgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUw
NWQ4XHUwNWU4IEEgKFx1MDVkOVx1MDVkYlx1MDVkNVx1MDVkYyBcdTA1ZGNcdTA1ZDRcdTA1ZDVc
dTA1ZTRcdTA1ZDlcdTA1ZTIgXHUwNWUyXHUwNWRkIFx1MDVkZVx1MDVkOVx1MDVlMFx1MDVkNVx1
MDVlMSwgXHUwNWQ2XHUwNWQ0IFx1MDVlYVx1MDVlN1x1MDVkOVx1MDVkZikgXHUwNWQ1XHUwNWQ2
XHUwNWRiXHUwNWQ1XHUwNWU4IFx1MDVkZVx1MDVkZVx1MDVkNVx1MDVlNlx1MDVlMi4gXHUwNWQ0
XHUwNWU3XHUwNWRjXHUwNWQzIFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTJcdTA1ZThcdTA1ZGEg
XHUwNWQxXHUwNWRjXHUwNWQ5IFx1MDVkZVx1MDVkOVx1MDVlMFx1MDVkNVx1MDVlMSBcdTA1ZDVc
dTA1ZDBcdTA1ZWEgViBcdTA1ZGVcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVc
dTA1ZDhcdTA1ZTggQi4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAg
IF0sCiAgICAgICJmaW5pc2giOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWUw
XHUwNWVhXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWQ0
XHUwNWU4XHUwNWQyXHUwNWQ5XHUwNWRjIFx1MDVkNVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFc
dTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZDQgXHUwNWRlLXttaWN9LiIsCiAgICAgICAgICAid2FpdCI6
ICJtaWNfdXNiX29mZiIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1
MDVkNFx1MDVkN1x1MDVkNlx1MDVlOCBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUw
NWU3IFx1MDVkM1x1MDVlOFx1MDVkYSBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1
ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZDBcdTA1ZGMgQkFUKy9CQVRcdTIyMTIgXHUwNWQ1XHUwNWQ0
XHUwNWQzXHUwNWRjXHUwNWU3IFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNS4iLAogICAgICAgICAg
IndhaXQiOiAibmV4dCIsCiAgICAgICAgICAiY2FibGUiOiAiY3V0IgogICAgICAgIH0sCiAgICAg
ICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVlOVx1MDVkNVx1
MDVkMSBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWRiXHUwNWQxXHUwNWRjIFx1MDVkNFx1MDVkN1x1
MDVlYVx1MDVkNVx1MDVkYSBcdTA1ZGMte21pY30uIiwKICAgICAgICAgICJ3YWl0IjogIm1pY191
c2Jfb24iLAogICAgICAgICAgImNhYmxlIjogImN1dCIKICAgICAgICB9CiAgICAgIF0KICAgIH0s
CiAgICB7CiAgICAgICJpZCI6ICJiMDQtc29hay0zMG1pbiIsCiAgICAgICJzdGFnZSI6IDYsCiAg
ICAgICJ0aXRsZSI6ICJcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDFcdTA1ZDVcdTA1ZWEgXHUwNWQw
XHUwNWU4XHUwNWQ1XHUwNWRiXHUwNWQ0OiAzMCBcdTA1ZDNcdTA1ZTdcdTA1ZDVcdTA1ZWEgXHUw
NWU5XHUwNWQ5XHUwNWQzXHUwNWQ1XHUwNWU4IiwKICAgICAgIndoeSI6ICJcdTA1ZDNcdTA1ZGNc
dTA1ZDlcdTA1ZTRcdTA1ZWEgXHUwNWQ2XHUwNWQ5XHUwNWRiXHUwNWU4XHUwNWQ1XHUwNWRmLCBc
dTA1ZDRcdTA1ZWFcdTA1ZDdcdTA1ZGVcdTA1ZGVcdTA1ZDVcdTA1ZWEgXHUwNWQ1XHUwNWUwXHUw
NWU0XHUwNWQ5XHUwNWRjXHUwNWQ1XHUwNWVhIFx1MDVlOVx1MDVkZVx1MDVkNVx1MDVlNFx1MDVk
OVx1MDVlMlx1MDVkNVx1MDVlYSBcdTA1ZThcdTA1ZTcgXHUwNWQwXHUwNWQ3XHUwNWU4XHUwNWQ5
IFx1MDVkNlx1MDVkZVx1MDVkZi4gaGVhcCBcdTA1ZDVcdTA1ZDhcdTA1ZGVcdTA1ZTRcdTA1ZThc
dTA1ZDhcdTA1ZDVcdTA1ZThcdTA1ZDQgXHUwNWQxXHUwNWUxXHUwNWQ1XHUwNWUzIFx1MDVkZVx1
MDVkNVx1MDVkYyBcdTA1ZDRcdTA1ZDRcdTA1ZWFcdTA1ZDdcdTA1ZGNcdTA1ZDQuIiwKICAgICAg
Im1vZGUiOiAicG93ZXIiLAogICAgICAicmVjb3JkIjogdHJ1ZSwKICAgICAgInNldHRsZV9zIjog
MTUsCiAgICAgICJnZWFyIjogWwogICAgICAgICJcdTA1ZTFcdTA1ZTRcdTA1ZTciLAogICAgICAg
ICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSAoXHUw
NWQ2XHUwNWU4XHUwNWRkKSIsCiAgICAgICAgIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVk
OVx1MDVkZVx1MDVkOFx1MDVlOCBCIChcdTA1ZGVcdTA1ZWFcdTA1ZDcpIgogICAgICBdLAogICAg
ICAic2V0dXAiOiBbCiAgICAgICAgIlx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZDNcdTA1ZThcdTA1
ZGEgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEsIHtk
b25nbGV9IFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZDBcdTA1ZDdcdTA1ZDMsIDMwIFx1MDVkM1x1
MDVlN1x1MDVkNVx1MDVlYSBcdTA1ZDFcdTA1ZGNcdTA1ZDkgXHUwNWRjXHUwNWQyXHUwNWUyXHUw
NWVhLiIKICAgICAgXSwKICAgICAgInBhcmFtcyI6IHsKICAgICAgICAibGluayI6ICJlc3Bub3ci
LAogICAgICAgICJzcmMiOiAidG9uZSIsCiAgICAgICAgInJhdGUiOiAxNjAwMCwKICAgICAgICAi
Y29kZWMiOiAiYWRwY20iLAogICAgICAgICJmcmFtZV9tcyI6IDIwLAogICAgICAgICJ0eHB3ciI6
IDE0LAogICAgICAgICJjcHUiOiAyNDAKICAgICAgfSwKICAgICAgInN3ZWVwIjogbnVsbCwKICAg
ICAgInN0ZXBfcyI6IDE4MDAsCiAgICAgICJzaWduYWwiOiAibm9uZSIsCiAgICAgICJtZXRyaWNz
IjogWwogICAgICAgICJsb3NzX3BjdCIsCiAgICAgICAgImRyb3BvdXRzIiwKICAgICAgICAiZHJv
cG91dF9tYXhfbXMiLAogICAgICAgICJqaXR0ZXJfbXMiLAogICAgICAgICJrYnBzIiwKICAgICAg
ICAidGVtcF9jIiwKICAgICAgICAiaGVhcCIsCiAgICAgICAgInJzc2lfbWluIgogICAgICBdLAog
ICAgICAibWFudWFsIjogWwogICAgICAgICJtQV9hdmciLAogICAgICAgICJWIiwKICAgICAgICAi
bm90ZXMiCiAgICAgIF0sCiAgICAgICJwcmVwIjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0
IjogIlx1MDVkYlx1MDVkMVx1MDVkNCBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUw
NWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoT1VUUFVUIE9GRikuIiwKICAgICAg
ICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6
ICJcdTA1ZGJcdTA1ZDVcdTA1ZDVcdTA1ZGYgXHUwNWQxXHUwNWUxXHUwNWU0XHUwNWU3IDMuOTAg
ViBcdTA1ZDVcdTA1ZDRcdTA1ZDJcdTA1ZDFcdTA1ZGNcdTA1ZWEgXHUwNWQ2XHUwNWU4XHUwNWRk
IDAuNTAgQS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsK
ICAgICAgICAgICJ0ZXh0IjogIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1
MDVkOFx1MDVlOCBBOiBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRk
IFx1MDVkY1x1MDVlOVx1MDVlN1x1MDVlMiBtQSwgXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVlOVx1
MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZGNcdTA1ZTlcdTA1ZTdcdTA1ZTIgQ09NLiBcdTA1ZDdcdTA1
ZDVcdTA1ZDJcdTA1ZDQgXHUwNWUyXHUwNWRjIG1BIERDLiIsCiAgICAgICAgICAid2FpdCI6ICJu
ZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQ1
XHUwNWQ4IFx1MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZTlcdTA1ZGMgXHUwNWQ0XHUwNWUx
XHUwNWU0XHUwNWU3ICgrKSBcdTA1ZDBcdTA1ZGMgXHUwNWU5XHUwNWU3XHUwNWUyIG1BIFx1MDVl
OVx1MDVkYyBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTgg
QS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAg
ICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZGUtQ09NIFx1MDVlOVx1MDVkYyBc
dTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZDBc
dTA1ZGMgXHUwNWU0XHUwNWQzIEJBVCsgXHUwNWQxXHUwNWQyXHUwNWQxIHttaWN9LiIsCiAgICAg
ICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQi
OiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVlOVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZTlcdTA1
ZGMgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChcdTIyMTIpIFx1MDVkMFx1MDVkYyBcdTA1ZTRc
dTA1ZDMgQkFUXHUyMjEyIFx1MDVkMVx1MDVkMlx1MDVkMSB7bWljfS4iLAogICAgICAgICAgIndh
aXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVk
ZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCOiBcdTA1ZDdcdTA1
ZDVcdTA1ZDJcdTA1ZDQgXHUwNWUyXHUwNWRjIFYgREMuIFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1
ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWUyXHUwNWRjIEJBVCssIFx1MDVkN1x1MDVkNVx1MDVk
OCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWUyXHUwNWRjIEJBVFx1MjIxMiBcdTA1ZTlc
dTA1ZGMge21pY30uIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAg
ICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUw
NWRiXHUwNWQxXHUwNWRjIFx1MDVkNFx1MDVkN1x1MDVlYVx1MDVkNVx1MDVkYSBcdTA1ZGVcdTA1
ZDdcdTA1ZDFcdTA1ZTggXHUwNWQwXHUwNWVhIHttaWN9IFx1MDVkYy1CQi4iLAogICAgICAgICAg
IndhaXQiOiAibmV4dCIsCiAgICAgICAgICAiY2FibGUiOiAiY3V0IgogICAgICAgIH0sCiAgICAg
ICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQwXHUwNWRkIFx1MDVkYlx1MDVkMVx1MDVkYyBV
U0IgXHUwNWRlXHUwNWQ3XHUwNWQ1XHUwNWQxXHUwNWU4IFx1MDVkYy17bWljfSwgXHUwNWUwXHUw
NWVhXHUwNWU3IFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNS4iLAogICAgICAgICAgIndhaXQiOiAi
bWljX3VzYl9vZmYiLAogICAgICAgICAgImNhYmxlIjogInJlZ3VsYXIiCiAgICAgICAgfSwKICAg
ICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZDNcdTA1ZGNcdTA1ZTcgXHUwNWQw
XHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRc
dTA1ZTcgKE9VVFBVVCBPTikuIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1
MDVkOFx1MDVlOCBCIFx1MDVlNlx1MDVlOFx1MDVkOVx1MDVkYSBcdTA1ZGNcdTA1ZDRcdTA1ZThc
dTA1ZDBcdTA1ZDVcdTA1ZWEgMy44NSBcdTA1ZTJcdTA1ZDMgMy45NSBWLiIsCiAgICAgICAgICAi
d2FpdCI6ICJtaWNfdXNiX29uIiwKICAgICAgICAgICJjYWJsZSI6ICJjdXQiCiAgICAgICAgfSwK
ICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZDNcdTA1ZGNcdTA1ZTcgXHUw
NWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1
ZTRcdTA1ZTcgKE9VVFBVVCBPTikuIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVk
ZVx1MDVkOFx1MDVlOCBCIFx1MDVlNlx1MDVlOFx1MDVkOVx1MDVkYSBcdTA1ZGNcdTA1ZDRcdTA1
ZThcdTA1ZDBcdTA1ZDVcdTA1ZWEgMy44NSBcdTA1ZTJcdTA1ZDMgMy45NSBWLiIsCiAgICAgICAg
ICAid2FpdCI6ICJuZXh0IiwKICAgICAgICAgICJjYWJsZSI6ICJyZWd1bGFyIgogICAgICAgIH0s
CiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWUwXHUwNWQ3IFx1MDVkMFx1
MDVlYSB7bWljfSAxIFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZGUte2RvbmdsZX0sIFx1MDVlOVx1
MDVlMFx1MDVkOVx1MDVkNFx1MDVkZCBcdTA1ZTJcdTA1ZGMgXHUwNWQ0XHUwNWU5XHUwNWQ1XHUw
NWRjXHUwNWQ3XHUwNWRmLCBcdTA1ZDFcdTA1ZGNcdTA1ZDkgXHUwNWQ3XHUwNWU0XHUwNWU2XHUw
NWQ5XHUwNWRkIFx1MDVkMVx1MDVkOVx1MDVlMFx1MDVkOVx1MDVkNFx1MDVkZC4iLAogICAgICAg
ICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJlYWNoIjogWwogICAg
ICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkOFx1
MDVkNCBcdTA1ZTBcdTA1ZGVcdTA1ZTlcdTA1ZGJcdTA1ZWEgMzAgXHUwNWQzXHUwNWU3XHUwNWQ1
XHUwNWVhLiBcdTA1ZDBcdTA1ZGMgXHUwNWVhXHUwNWQ5XHUwNWQyXHUwNWUyIFx1MDVkMVx1MDVk
Ylx1MDVkY1x1MDVkNVx1MDVkZCBcdTA1ZDVcdTA1ZDBcdTA1ZGMgXHUwNWVhXHUwNWRiXHUwNWQx
XHUwNWQ0IFx1MDVkMFx1MDVlYSBCQiBcdTA1ZDBcdTA1ZDUgXHUwNWVhXHUwNWRiXHUwNWUwXHUw
NWQ5XHUwNWUxIFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNSBcdTA1ZGNcdTA1ZTlcdTA1ZDlcdTA1
ZTBcdTA1ZDQuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7
CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDFcdTA1ZDNcdTA1ZTdcdTA1ZDQgXHUwNWQ0XHUwNWQw
XHUwNWQ3XHUwNWU4XHUwNWQ1XHUwNWUwXHUwNWQ0IFx1MDVlN1x1MDVlOFx1MDVkMCBcdTA1ZDBc
dTA1ZWEgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEg
XHUwNWQ1LUIgXHUwNWQ1XHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQzIFx1MDVkMVx1MDVlMVx1MDVk
NVx1MDVlMyBtQSBcdTA1ZDUtVi4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9
CiAgICAgIF0sCiAgICAgICJmaW5pc2giOiBbXQogICAgfSwKICAgIHsKICAgICAgImlkIjogImIw
NS11bml0LXRvLXVuaXQiLAogICAgICAic3RhZ2UiOiA2LAogICAgICAidGl0bGUiOiAiXHUwNWQ5
XHUwNWQ3XHUwNWQ5XHUwNWQzXHUwNWQ0IFx1MDVkZVx1MDVkNVx1MDVkYyBcdTA1ZDlcdTA1ZDdc
dTA1ZDlcdTA1ZDNcdTA1ZDQgKFx1MDVkYlx1MDVkYyBcdTA1ZGNcdTA1ZDVcdTA1ZDcgU2Vuc2Up
IiwKICAgICAgIndoeSI6ICJcdTA1ZDRcdTA1ZDBcdTA1ZGQgXHUwNWQ0XHUwNWVhXHUwNWQ1XHUw
NWU2XHUwNWQwXHUwNWQ1XHUwNWVhIFx1MDVlOVx1MDVkOVx1MDVkOVx1MDVkYlx1MDVkNVx1MDVl
YSBcdTA1ZGNcdTA1ZDNcdTA1ZDJcdTA1ZGQgXHUwNWQwXHUwNWQ1IFx1MDVkY1x1MDVkY1x1MDVk
NVx1MDVkNyBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTZcdTA1ZDlcdTA1ZTRcdTA1ZDkuIFx1MDVk
ZVx1MDVlOFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkZCBcdTA1ZDFcdTA1ZDNcdTA1ZDlcdTA1ZDVc
dTA1ZTcgXHUwNWQwXHUwNWQ1XHUwNWVhXHUwNWQ0IFx1MDVkMVx1MDVkM1x1MDVkOVx1MDVlN1x1
MDVkNCBcdTA1ZTJcdTA1ZGMgXHUwNWRiXHUwNWRjIFx1MDVkY1x1MDVkNVx1MDVkNyBTZW5zZS4i
LAogICAgICAibW9kZSI6ICJwb3dlciIsCiAgICAgICJyZWNvcmQiOiB0cnVlLAogICAgICAic2V0
dGxlX3MiOiAxNSwKICAgICAgImdlYXIiOiBbCiAgICAgICAgIlx1MDVlMVx1MDVlNFx1MDVlNyIs
CiAgICAgICAgIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVl
OCBBIChcdTA1ZDZcdTA1ZThcdTA1ZGQpIiwKICAgICAgICAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUw
NWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIgKFx1MDVkZVx1MDVlYVx1MDVkNykiLAogICAg
ICAgICJcdTA1ZThcdTA1ZGVcdTA1ZTdcdTA1ZDVcdTA1ZGMgXHUwNWU5XHUwNWRjIEJCIgogICAg
ICBdLAogICAgICAic2V0dXAiOiBbCiAgICAgICAgIlx1MDVlOFx1MDVkOVx1MDVlNlx1MDVkNCBc
dTA1ZDBcdTA1ZDdcdTA1ZWEgXHUwNWRjXHUwNWRiXHUwNWRjIFx1MDVkY1x1MDVkNVx1MDVkNyBT
ZW5zZS4gXHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVkM1x1MDVlOFx1MDVkYSBcdTA1ZGVcdTA1ZDVc
dTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSwgMzAgXHUwNWUxXCJcdTA1ZGUg
XHUwNWRlXHUwNWQ0XHUwNWU4XHUwNWRlXHUwNWU3XHUwNWQ1XHUwNWRjIFx1MDVlOVx1MDVkYyBC
Qi4iCiAgICAgIF0sCiAgICAgICJwYXJhbXMiOiB7CiAgICAgICAgImxpbmsiOiAiZXNwbm93IiwK
ICAgICAgICAic3JjIjogIm1pYyIsCiAgICAgICAgInJhdGUiOiAxNjAwMCwKICAgICAgICAiY29k
ZWMiOiAicGNtMTYiLAogICAgICAgICJmcmFtZV9tcyI6IDIwLAogICAgICAgICJ0eHB3ciI6IDE0
LAogICAgICAgICJnYWluIjogMTIsCiAgICAgICAgImNoIjogNgogICAgICB9LAogICAgICAic3dl
ZXAiOiBudWxsLAogICAgICAic3RlcF9zIjogMTAsCiAgICAgICJzaWduYWwiOiAic3dlZXAiLAog
ICAgICAibWV0cmljcyI6IFsKICAgICAgICAiZnIiLAogICAgICAgICJsZXZlbF9kYmZzIiwKICAg
ICAgICAiZmxvb3JfZGJmcyIsCiAgICAgICAgInNucl9kYiIsCiAgICAgICAgImRjIiwKICAgICAg
ICAicnNzaV9hdmciLAogICAgICAgICJ0ZW1wX2MiCiAgICAgIF0sCiAgICAgICJtYW51YWwiOiBb
CiAgICAgICAgIm1BX2F2ZyIsCiAgICAgICAgIlYiLAogICAgICAgICJub3RlcyIKICAgICAgXSwK
ICAgICAgInByZXAiOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWU4
XHUwNWQ5XHUwNWU2XHUwNWQ0IFx1MDVkNFx1MDVkNlx1MDVkNSBcdTA1ZDRcdTA1ZDlcdTA1ZDAg
XHUwNWRjXHUwNWRjXHUwNWQ1XHUwNWQ3IFx1MDVkMFx1MDVkN1x1MDVkMy4gXHUwNWRjXHUwNWRj
XHUwNWQ1XHUwNWQ3IFx1MDVkNFx1MDVkMVx1MDVkMDogXHUwNWQ0XHUwNWQ3XHUwNWRjXHUwNWUz
IFx1MDVkY1x1MDVkNVx1MDVkNywgXHUwNWU2XHUwNWU4XHUwNWQ1XHUwNWQxIFx1MDVkMFx1MDVk
NVx1MDVlYVx1MDVkNSBcdTA1ZDFcdTA1ZGVcdTA1ZTFcdTA1ZGEgXCJcdTA1ZGNcdTA1ZDVcdTA1
ZDdcdTA1ZDVcdTA1ZWEgXHUwNWQ1XHUwNWU2XHUwNWU4XHUwNWQ5XHUwNWQxXHUwNWQ0XCIgXHUw
NWQ1XHUwNWQ0XHUwNWU4XHUwNWU1IFx1MDVlOVx1MDVkNVx1MDVkMS4iLAogICAgICAgICAgIndh
aXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVk
Ylx1MDVkMVx1MDVkNCBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVh
IFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoT1VUUFVUIE9GRikuIiwKICAgICAgICAgICJ3YWl0
IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGJc
dTA1ZDVcdTA1ZDVcdTA1ZGYgXHUwNWQxXHUwNWUxXHUwNWU0XHUwNWU3IDMuOTAgViBcdTA1ZDVc
dTA1ZDRcdTA1ZDJcdTA1ZDFcdTA1ZGNcdTA1ZWEgXHUwNWQ2XHUwNWU4XHUwNWRkIDAuNTAgQS4i
LAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAg
ICJ0ZXh0IjogIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVl
OCBBOiBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVkY1x1
MDVlOVx1MDVlN1x1MDVlMiBtQSwgXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVlOVx1MDVkN1x1MDVk
NVx1MDVlOCBcdTA1ZGNcdTA1ZTlcdTA1ZTdcdTA1ZTIgQ09NLiBcdTA1ZDdcdTA1ZDVcdTA1ZDJc
dTA1ZDQgXHUwNWUyXHUwNWRjIG1BIERDLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAg
ICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1
MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZTlcdTA1ZGMgXHUwNWQ0XHUwNWUxXHUwNWU0XHUw
NWU3ICgrKSBcdTA1ZDBcdTA1ZGMgXHUwNWU5XHUwNWU3XHUwNWUyIG1BIFx1MDVlOVx1MDVkYyBc
dTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQS4iLAogICAg
ICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0
IjogIlx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZGUtQ09NIFx1MDVlOVx1MDVkYyBcdTA1ZGVcdTA1
ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZDBcdTA1ZGMgXHUw
NWU0XHUwNWQzIEJBVCsgXHUwNWQxXHUwNWQyXHUwNWQxIHttaWN9LiIsCiAgICAgICAgICAid2Fp
dCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ3
XHUwNWQ1XHUwNWQ4IFx1MDVlOVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZTlcdTA1ZGMgXHUwNWQ0
XHUwNWUxXHUwNWU0XHUwNWU3IChcdTIyMTIpIFx1MDVkMFx1MDVkYyBcdTA1ZTRcdTA1ZDMgQkFU
XHUyMjEyIFx1MDVkMVx1MDVkMlx1MDVkMSB7bWljfS4iLAogICAgICAgICAgIndhaXQiOiAibmV4
dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkZVx1MDVkNVx1
MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCOiBcdTA1ZDdcdTA1ZDVcdTA1ZDJc
dTA1ZDQgXHUwNWUyXHUwNWRjIFYgREMuIFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNc
dTA1ZDVcdTA1ZGQgXHUwNWUyXHUwNWRjIEJBVCssIFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZTlc
dTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWUyXHUwNWRjIEJBVFx1MjIxMiBcdTA1ZTlcdTA1ZGMge21p
Y30uIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAg
ICAgICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWRiXHUwNWQx
XHUwNWRjIFx1MDVkNFx1MDVkN1x1MDVlYVx1MDVkNVx1MDVkYSBcdTA1ZGVcdTA1ZDdcdTA1ZDFc
dTA1ZTggXHUwNWQwXHUwNWVhIHttaWN9IFx1MDVkYy1CQi4iLAogICAgICAgICAgIndhaXQiOiAi
bmV4dCIsCiAgICAgICAgICAiY2FibGUiOiAiY3V0IgogICAgICAgIH0sCiAgICAgICAgewogICAg
ICAgICAgInRleHQiOiAiXHUwNWQwXHUwNWRkIFx1MDVkYlx1MDVkMVx1MDVkYyBVU0IgXHUwNWRl
XHUwNWQ3XHUwNWQ1XHUwNWQxXHUwNWU4IFx1MDVkYy17bWljfSwgXHUwNWUwXHUwNWVhXHUwNWU3
IFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNS4iLAogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9v
ZmYiLAogICAgICAgICAgImNhYmxlIjogInJlZ3VsYXIiCiAgICAgICAgfSwKICAgICAgICB7CiAg
ICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZDNcdTA1ZGNcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1
MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKE9V
VFBVVCBPTikuIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVl
OCBCIFx1MDVlNlx1MDVlOFx1MDVkOVx1MDVkYSBcdTA1ZGNcdTA1ZDRcdTA1ZThcdTA1ZDBcdTA1
ZDVcdTA1ZWEgMy44NSBcdTA1ZTJcdTA1ZDMgMy45NSBWLiIsCiAgICAgICAgICAid2FpdCI6ICJt
aWNfdXNiX29uIiwKICAgICAgICAgICJjYWJsZSI6ICJjdXQiCiAgICAgICAgfSwKICAgICAgICB7
CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZDNcdTA1ZGNcdTA1ZTcgXHUwNWQwXHUwNWVh
IFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcg
KE9VVFBVVCBPTikuIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1
MDVlOCBCIFx1MDVlNlx1MDVlOFx1MDVkOVx1MDVkYSBcdTA1ZGNcdTA1ZDRcdTA1ZThcdTA1ZDBc
dTA1ZDVcdTA1ZWEgMy44NSBcdTA1ZTJcdTA1ZDMgMy45NSBWLiIsCiAgICAgICAgICAid2FpdCI6
ICJuZXh0IiwKICAgICAgICAgICJjYWJsZSI6ICJyZWd1bGFyIgogICAgICAgIH0sCiAgICAgICAg
ewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWUwXHUwNWQ3IFx1MDVkMFx1MDVlYSB7bWlj
fSAzMCBcdTA1ZTFcIlx1MDVkZSBcdTA1ZGVcdTA1ZDVcdTA1ZGMgXHUwNWQ0XHUwNWU4XHUwNWRl
XHUwNWU3XHUwNWQ1XHUwNWRjIFx1MDVlOVx1MDVkYyBCQiwgXHUwNWQ3XHUwNWQ1XHUwNWU4IFx1
MDVkNFx1MDVkZVx1MDVkOVx1MDVlN1x1MDVlOFx1MDVkNVx1MDVlNFx1MDVkNVx1MDVkZiBcdTA1
ZTRcdTA1ZDVcdTA1ZTBcdTA1ZDQgXHUwNWRjXHUwNWU4XHUwNWRlXHUwNWU3XHUwNWQ1XHUwNWRj
LiBcdTA1ZTJcdTA1ZDVcdTA1ZTZcdTA1ZGVcdTA1ZWEgQkIgXHUwNWUyXHUwNWRjIDUwJSwgXHUw
NWQ1XHUwNWQwXHUwNWRjIFx1MDVlYVx1MDVlOVx1MDVlMFx1MDVkNCBcdTA1ZDBcdTA1ZDVcdTA1
ZWFcdTA1ZDQgXHUwNWUyXHUwNWQzIFx1MDVlMVx1MDVkNVx1MDVlMyBcdTA1ZDRcdTA1ZDFcdTA1
ZDNcdTA1ZDlcdTA1ZTdcdTA1ZDQuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAg
fSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZTBcdTA1ZDcgXHUwNWQw
XHUwNWVhIHttaWN9IDEgXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkZS17ZG9uZ2xlfSwgXHUwNWU5
XHUwNWUwXHUwNWQ5XHUwNWQ0XHUwNWRkIFx1MDVlMlx1MDVkYyBcdTA1ZDRcdTA1ZTlcdTA1ZDVc
dTA1ZGNcdTA1ZDdcdTA1ZGYsIFx1MDVkMVx1MDVkY1x1MDVkOSBcdTA1ZDdcdTA1ZTRcdTA1ZTZc
dTA1ZDlcdTA1ZGQgXHUwNWQxXHUwNWQ5XHUwNWUwXHUwNWQ5XHUwNWQ0XHUwNWRkLiIsCiAgICAg
ICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImVhY2giOiBbCiAg
ICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQxXHUwNWQ2XHUwNWRlXHUwNWRmIFx1MDVk
NFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkOFx1MDVkNCBcdTA1ZDRcdTA1ZTFcdTA1ZWFcdTA1ZGJc
dTA1ZGMgXHUwNWUyXHUwNWRjIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1
MDVkOFx1MDVlOCBBIFx1MDVkNVx1MDVkNlx1MDVkYlx1MDVkNVx1MDVlOCBcdTA1ZTJcdTA1ZThc
dTA1ZGEgXHUwNWRlXHUwNWRlXHUwNWQ1XHUwNWU2XHUwNWUyLiBcdTA1ZDFcdTA1ZTFcdTA1ZDVc
dTA1ZTMgXHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQzIFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNSAo
bUEpIFx1MDVkNVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZGVcdTA1ZWFcdTA1ZDcgXHUwNWRlXHUw
NWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIgKFYpLiIsCiAg
ICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImZpbmlzaCI6
IFtdCiAgICB9LAogICAgewogICAgICAiaWQiOiAiYjA2LWxvdy1wb3dlci1wcm9maWxlIiwKICAg
ICAgInN0YWdlIjogNiwKICAgICAgInRpdGxlIjogIlx1MDVlNFx1MDVlOFx1MDVkNVx1MDVlNFx1
MDVkOVx1MDVkYyBcdTA1ZDdcdTA1ZTFcdTA1ZGJcdTA1ZDVcdTA1ZTBcdTA1ZDkgXHUwNWRlXHUw
NWRjXHUwNWQwIFx1MDVkMS0xMCBcdTA1ZGVcdTA1ZDhcdTA1ZTgiLAogICAgICAid2h5IjogIlx1
MDVkYlx1MDVkYyBcdTA1ZDRcdTA1ZDRcdTA1ZDJcdTA1ZDNcdTA1ZThcdTA1ZDVcdTA1ZWEgXHUw
NWQ0XHUwNWQ3XHUwNWUxXHUwNWRiXHUwNWQ1XHUwNWUwXHUwNWQ5XHUwNWQ1XHUwNWVhIFx1MDVk
OVx1MDVkN1x1MDVkMyAoODAgTUh6LCBBRFBDTSwgXHUwNWRlXHUwNWUxXHUwNWQyXHUwNWU4XHUw
NWVhIDYwLCA4IGRCbSk6IFx1MDVkNlx1MDVlOFx1MDVkZCBcdTA1ZGVcdTA1ZDVcdTA1ZGMgXHUw
NWQwXHUwNWQ1XHUwNWQxXHUwNWQzXHUwNWRmIFx1MDVkNVx1MDVkMFx1MDVkOVx1MDVkYlx1MDVk
NVx1MDVlYS4gXHUwNWRlXHUwNWU5XHUwNWQ1XHUwNWQ1XHUwNWQ5XHUwNWRkIFx1MDVkYy1yMDkg
XHUwNWQxXHUwNWU2XHUwNWUyXHUwNWQzIDIwIGRCbS4iLAogICAgICAibW9kZSI6ICJyYWRpbyIs
CiAgICAgICJyZWNvcmQiOiB0cnVlLAogICAgICAic2V0dGxlX3MiOiAxNSwKICAgICAgImdlYXIi
OiBbCiAgICAgICAgIlx1MDVlMVx1MDVkNVx1MDVkY1x1MDVkY1x1MDVlYSBMaVBvIFx1MDVlN1x1
MDVkOFx1MDVlMFx1MDVkNCIsCiAgICAgICAgIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVk
OVx1MDVkZVx1MDVkOFx1MDVlOCBBIChcdTA1ZDZcdTA1ZThcdTA1ZGQpIiwKICAgICAgICAiXHUw
NWUxXHUwNWU4XHUwNWQ4IFx1MDVkZVx1MDVkM1x1MDVkOVx1MDVkM1x1MDVkNCIKICAgICAgXSwK
ICAgICAgInNldHVwIjogWwogICAgICAgICJ7bWljfSBcdTA1ZTJcdTA1ZGMgTGlQbyBcdTA1ZDNc
dTA1ZThcdTA1ZGEgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUw
NWU4IEEsIDEwIFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZGUte2RvbmdsZX0sIFx1MDVkMFx1MDVl
YVx1MDVkNCBcdTA1ZGVcdTA1ZDNcdTA1ZDFcdTA1ZTggXHUwNWRlXHUwNWRlXHUwNWQ4XHUwNWU4
LiIKICAgICAgXSwKICAgICAgInBhcmFtcyI6IHsKICAgICAgICAibGluayI6ICJlc3Bub3ciLAog
ICAgICAgICJzcmMiOiAibWljIiwKICAgICAgICAicmF0ZSI6IDE2MDAwLAogICAgICAgICJjb2Rl
YyI6ICJhZHBjbSIsCiAgICAgICAgImZyYW1lX21zIjogNjAsCiAgICAgICAgInR4cHdyIjogOCwK
ICAgICAgICAiY3B1IjogODAsCiAgICAgICAgImdhaW4iOiAxMiwKICAgICAgICAibGVkIjogMAog
ICAgICB9LAogICAgICAic3dlZXAiOiBudWxsLAogICAgICAic3RlcF9zIjogMjAsCiAgICAgICJz
aWduYWwiOiAic3BlZWNoIiwKICAgICAgIm1ldHJpY3MiOiBbCiAgICAgICAgImxvc3NfcGN0IiwK
ICAgICAgICAiZHJvcG91dHMiLAogICAgICAgICJqaXR0ZXJfbXMiLAogICAgICAgICJyc3NpX2F2
ZyIsCiAgICAgICAgImxldmVsX2RiZnMiCiAgICAgIF0sCiAgICAgICJtYW51YWwiOiBbCiAgICAg
ICAgIm1BX2F2ZyIsCiAgICAgICAgImRpc3RhbmNlX20iLAogICAgICAgICJyYXRpbmciLAogICAg
ICAgICJub3RlcyIKICAgICAgXSwKICAgICAgInByZXAiOiBbCiAgICAgICAgewogICAgICAgICAg
InRleHQiOiAiXHUwNWUwXHUwNWVhXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZGJcdTA1ZDFcdTA1
ZGMgXHUwNWQ0LVVTQiBcdTA1ZDVcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3
IFx1MDVkZS17bWljfS4iLAogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vZmYiCiAgICAgICAg
fSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhc
dTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQTogXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkMFx1MDVk
M1x1MDVkNVx1MDVkZCBcdTA1ZGNcdTA1ZTlcdTA1ZTdcdTA1ZTIgbUEsIFx1MDVlOVx1MDVkN1x1
MDVkNVx1MDVlOCBcdTA1ZGMtQ09NLCBcdTA1ZDdcdTA1ZDVcdTA1ZDJcdTA1ZDQgXHUwNWUyXHUw
NWRjIG1BIERDLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAg
ewogICAgICAgICAgInRleHQiOiAiXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVlOVx1MDVk
YyBcdTA1ZDRcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZDQgXHUwNWQwXHUwNWRjIFx1MDVl
OVx1MDVlN1x1MDVlMiBtQSBcdTA1ZTlcdTA1ZGMgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUw
NWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEuIENPTSBcdTA1ZTlcdTA1ZGMgXHUwNWRlXHUwNWQ1XHUw
NWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgXHUwNWQwXHUwNWRjIEJBVCsgXHUw
NWU5XHUwNWRjIHttaWN9LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAg
ICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVl
OVx1MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZDQgXHUwNWQwXHUwNWRj
IEJBVFx1MjIxMiBcdTA1ZTlcdTA1ZGMge21pY30uIiwKICAgICAgICAgICJ3YWl0IjogIm1pY19s
aW5rIgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ1XHUwNWQz
XHUwNWQwIFx1MDVlOVx1MDVkNFx1MDVkMFx1MDVlMFx1MDVkOFx1MDVlMFx1MDVkNCBcdTA1ZDRc
dTA1ZDdcdTA1ZDlcdTA1ZTZcdTA1ZDVcdTA1ZTBcdTA1ZDlcdTA1ZWEgXHUwNWRlXHUwNWQ3XHUw
NWQ1XHUwNWQxXHUwNWU4XHUwNWVhIFx1MDVkYy17bWljfSAoXHUwNWRlXHUwNWQ3XHUwNWQxXHUw
NWU4IFUuRkwgXHUwNWRjXHUwNWQ3XHUwNWQ1XHUwNWU1IFx1MDVlMlx1MDVkMyBcdTA1ZDRcdTA1
ZTFcdTA1ZDVcdTA1ZTMpLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAg
ICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWUwXHUwNWQ3IFx1MDVkMFx1MDVl
YSB7bWljfSBcdTA1ZDVcdTA1ZDBcdTA1ZWEgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5
XHUwNWRlXHUwNWQ4XHUwNWU4IEEgMTAgXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkZS17ZG9uZ2xl
fSwgXHUwNWQxXHUwNWQyXHUwNWQ1XHUwNWQxXHUwNWQ0IDEgXHUwNWRlXHUwNWQ4XHUwNWU4LCBc
dTA1ZTdcdTA1ZDUgXHUwNWU4XHUwNWQwXHUwNWQ5XHUwNWQ5XHUwNWQ0LiIsCiAgICAgICAgICAi
d2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImVhY2giOiBbCiAgICAgICAg
ewogICAgICAgICAgInRleHQiOiAiXHUwNWRjXHUwNWQ3XHUwNWU1IFwiXHUwNWQ0XHUwNWQxXHUw
NWQwXCIgXHUwNWQ1XHUwNWRjXHUwNWRhIFx1MDVkYy17bWljfSAoXHUwNWQ5XHUwNWU5IDE1IFx1
MDVlOVx1MDVlMFx1MDVkOVx1MDVkNVx1MDVlYSkuIFx1MDVlMlx1MDVkZVx1MDVkNVx1MDVkMyAx
IFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZGVcdTA1ZGVcdTA1ZTBcdTA1ZDUsIFx1MDVlNFx1MDVl
MFx1MDVkOVx1MDVkZCBcdTA1ZDBcdTA1ZGNcdTA1ZDlcdTA1ZDUuIiwKICAgICAgICAgICJ3YWl0
IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDFc
dTA1ZDZcdTA1ZGVcdTA1ZGYgXHUwNWQ0XHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQ4XHUwNWQ0IFx1
MDVlN1x1MDVlOFx1MDVkMCBcdTA1ZDFcdTA1ZTdcdTA1ZDVcdTA1ZGMgXHUwNWQwXHUwNWVhIFx1
MDVkNFx1MDVkZVx1MDVlMVx1MDVlNFx1MDVlOFx1MDVkOVx1MDVkZCAxIFx1MDVlMlx1MDVkMyAy
MCBcdTA1ZDVcdTA1ZDRcdTA1ZTFcdTA1ZWFcdTA1ZGJcdTA1ZGMgXHUwNWUyXHUwNWRjIFx1MDVk
ZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBLiBcdTA1ZDdcdTA1
ZDZcdTA1ZDVcdTA1ZTgsIFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkMyBtQSBcdTA1ZDUtMTAgXHUw
NWQxXHUwNWRlXHUwNWU4XHUwNWQ3XHUwNWU3LCBcdTA1ZDRcdTA1ZDBcdTA1ZDZcdTA1ZGYgXHUw
NWQ1XHUwNWVhXHUwNWRmIFx1MDVlNlx1MDVkOVx1MDVkNVx1MDVkZi4iLAogICAgICAgICAgIndh
aXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJmaW5pc2giOiBbCiAgICAgICAg
ewogICAgICAgICAgInRleHQiOiAiXHUwNWUwXHUwNWVhXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1
ZDRcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZDQgXHUwNWRlLXttaWN9IFx1MDVkNVx1MDVk
NFx1MDVkN1x1MDVkNlx1MDVlOCBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3
IFx1MDVkY1x1MDVlNFx1MDVkM1x1MDVkOVx1MDVkZCBcdTA1ZGNcdTA1ZTRcdTA1ZTBcdTA1ZDkg
XHUwNWQ0XHUwNWQxXHUwNWQzXHUwNWQ5XHUwNWU3XHUwNWQ0IFx1MDVkNFx1MDVkMVx1MDVkMFx1
MDVkNC4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0KICAgIH0K
ICBdCn0K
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
