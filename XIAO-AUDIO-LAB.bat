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
            Countdown(stepS * 1000, record ? "\u05de\u05e7\u05dc\u05d9\u05d8 - \u05e9\u05e7\u05d8 \u05d1\u05d7\u05d3\u05e8" : "\u05e7\u05e8\u05d0 \u05e2\u05db\u05e9\u05d9\u05d5 \u05d0\u05ea \u05de\u05d5\u05dc\u05d8\u05d9\u05de\u05d8\u05e8 A", val, samples);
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
          if (manual.Count > 0) Card("input", "\u05e8\u05e9\u05d5\u05dd \u05d0\u05ea \u05d4\u05e7\u05e8\u05d9\u05d0\u05d5\u05ea \u05e9\u05dc \u05d4\u05e6\u05e2\u05d3 \u05d5\u05e9\u05de\u05d5\u05e8", "input", manual, val);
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
PCFET0NUWVBFIGh0bWw+DQo8aHRtbCBsYW5nPSJoZSIgZGlyPSJydGwiPg0KPGhlYWQ+DQo8bWV0
YSBjaGFyc2V0PSJ1dGYtOCI+DQo8bWV0YSBuYW1lPSJ2aWV3cG9ydCIgY29udGVudD0id2lkdGg9
ZGV2aWNlLXdpZHRoLCBpbml0aWFsLXNjYWxlPTEiPg0KPHRpdGxlPlhJQU8gQVVESU8gTEFCPC90
aXRsZT4NCjxsaW5rIHJlbD0iaWNvbiIgaHJlZj0iZGF0YTosIj4NCjxzdHlsZT4NCjpyb290ey0t
Ymc6IzBkMTIxOTstLXBhOiMxMjE4MjM7LS1wYTI6IzE2MWUyYjstLWxuOiMyYjNhNTI7LS1zZWw6
IzI0MzI0YTstLXR4OiNjZmQ4ZTM7LS1tdTojODY5NmFiOy0taGk6I2U4ZWVmNTstLWFjOiMyZDZj
ZGY7LS1vazojM2Q5YTZhOy0td2E6I2M4OTYzYTstLXI6NnB4fQ0KKntib3gtc2l6aW5nOmJvcmRl
ci1ib3h9DQpodG1sLGJvZHl7bWFyZ2luOjA7aGVpZ2h0OjEwMCU7YmFja2dyb3VuZDp2YXIoLS1i
Zyk7Y29sb3I6dmFyKC0tdHgpO2ZvbnQ6MTNweC8xLjQ1IHN5c3RlbS11aSwiU2Vnb2UgVUkiLEFy
aWFsLHNhbnMtc2VyaWZ9DQpib2R5e2Rpc3BsYXk6ZmxleDtmbGV4LWRpcmVjdGlvbjpjb2x1bW47
b3ZlcmZsb3c6aGlkZGVufQ0KYnV0dG9uLHNlbGVjdCxpbnB1dCx0ZXh0YXJlYXtmb250OmluaGVy
aXQ7Y29sb3I6dmFyKC0tdHgpO2JhY2tncm91bmQ6dmFyKC0tcGEyKTtib3JkZXI6MXB4IHNvbGlk
IHZhcigtLWxuKTtib3JkZXItcmFkaXVzOnZhcigtLXIpO3BhZGRpbmc6NHB4IDlweH0NCmJ1dHRv
bntjdXJzb3I6cG9pbnRlcn1idXR0b246aG92ZXJ7Ym9yZGVyLWNvbG9yOiMzZDUyNzM7YmFja2dy
b3VuZDojMWIyNDMzfQ0KYnV0dG9uLnByaXtiYWNrZ3JvdW5kOnZhcigtLWFjKTtib3JkZXItY29s
b3I6dmFyKC0tYWMpO2NvbG9yOiNmZmZ9YnV0dG9uLnByaTpob3ZlcntiYWNrZ3JvdW5kOiMzYTc4
ZTZ9DQpidXR0b246ZGlzYWJsZWR7b3BhY2l0eTouNDU7Y3Vyc29yOmRlZmF1bHR9DQppbnB1dDpm
b2N1cyxzZWxlY3Q6Zm9jdXMsdGV4dGFyZWE6Zm9jdXN7b3V0bGluZToxcHggc29saWQgIzNkNWE4
YTtvdXRsaW5lLW9mZnNldDowfQ0KYXtjb2xvcjojN2ZhNmVhfQ0KLm51bSwubHRye2RpcmVjdGlv
bjpsdHI7dW5pY29kZS1iaWRpOmlzb2xhdGU7Zm9udC12YXJpYW50LW51bWVyaWM6dGFidWxhci1u
dW1zfQ0KLm11e2NvbG9yOnZhcigtLW11KX0uc217Zm9udC1zaXplOjEycHh9Lnhze2ZvbnQtc2l6
ZToxMXB4fQ0KOjotd2Via2l0LXNjcm9sbGJhcnt3aWR0aDo4cHg7aGVpZ2h0OjhweH06Oi13ZWJr
aXQtc2Nyb2xsYmFyLXRodW1ie2JhY2tncm91bmQ6IzI0MzA0Njtib3JkZXItcmFkaXVzOjRweH06
Oi13ZWJraXQtc2Nyb2xsYmFyLXRyYWNre2JhY2tncm91bmQ6dHJhbnNwYXJlbnR9DQovKiB0b3Ag
c3RhdHVzIGJhciAqLw0KI3RvcHtkaXNwbGF5OmZsZXg7Z2FwOjE4cHg7YWxpZ24taXRlbXM6Y2Vu
dGVyO2JhY2tncm91bmQ6IzFiMjIzMDtwYWRkaW5nOjZweCAxMnB4O2JvcmRlci1ib3R0b206MXB4
IHNvbGlkIHZhcigtLWxuKTtmb250LXNpemU6MTJweDt3aGl0ZS1zcGFjZTpub3dyYXA7b3ZlcmZs
b3c6aGlkZGVufQ0KI3RvcCAuYnJhbmR7Zm9udC13ZWlnaHQ6NjAwO2xldHRlci1zcGFjaW5nOi4w
NmVtO2NvbG9yOnZhcigtLWhpKTtkaXJlY3Rpb246bHRyfQ0KI3RvcCAuaXR7ZGlzcGxheTpmbGV4
O2dhcDo2cHg7YWxpZ24taXRlbXM6Y2VudGVyfQ0KLmRvdHt3aWR0aDo4cHg7aGVpZ2h0OjhweDti
b3JkZXItcmFkaXVzOjUwJTtiYWNrZ3JvdW5kOiM0NjUzNmE7ZGlzcGxheTppbmxpbmUtYmxvY2s7
ZmxleDpub25lfQ0KLmRvdC5vbntiYWNrZ3JvdW5kOnZhcigtLW9rKX0uZG90Lndhe2JhY2tncm91
bmQ6dmFyKC0td2EpfQ0KLmJhZGdle2JvcmRlcjoxcHggc29saWQgdmFyKC0tbG4pO2JvcmRlci1y
YWRpdXM6NHB4O3BhZGRpbmc6MCA2cHg7Zm9udC1zaXplOjExcHg7Y29sb3I6dmFyKC0tbXUpfQ0K
I21haW57ZmxleDoxO2Rpc3BsYXk6ZmxleDttaW4taGVpZ2h0OjB9DQovKiBzaWRlYmFyIChmaXJz
dCBjaGlsZCA9IHJpZ2h0IHNpZGUgaW4gUlRMKSAqLw0KI3NpZGV7d2lkdGg6MTUwcHg7YmFja2dy
b3VuZDp2YXIoLS1wYSk7Ym9yZGVyLWxlZnQ6MXB4IHNvbGlkIHZhcigtLWxuKTtwYWRkaW5nOjEw
cHggOHB4O2Rpc3BsYXk6ZmxleDtmbGV4LWRpcmVjdGlvbjpjb2x1bW47Z2FwOjJweH0NCiNzaWRl
IGF7ZGlzcGxheTpibG9jaztwYWRkaW5nOjZweCAxMHB4O2JvcmRlci1yYWRpdXM6dmFyKC0tcik7
Y29sb3I6IzlmYjBjMzt0ZXh0LWRlY29yYXRpb246bm9uZTtjdXJzb3I6cG9pbnRlcn0NCiNzaWRl
IGEub257YmFja2dyb3VuZDp2YXIoLS1zZWwpO2NvbG9yOiNmZmZ9DQojc2lkZSBhOmhvdmVye2Nv
bG9yOiNmZmZ9DQojc2lkZSAuZm9vdHttYXJnaW4tdG9wOmF1dG87Zm9udC1zaXplOjExcHg7Y29s
b3I6dmFyKC0tbXUpO2RpcmVjdGlvbjpsdHI7dGV4dC1hbGlnbjpyaWdodH0NCiN2aWV3e2ZsZXg6
MTttaW4td2lkdGg6MDtvdmVyZmxvdzphdXRvfQ0KLnNjcntkaXNwbGF5Om5vbmU7aGVpZ2h0OjEw
MCV9LnNjci5vbntkaXNwbGF5OmZsZXh9DQovKiB0ZXN0cyBzY3JlZW4gKi8NCiN0cmVle3dpZHRo
OjI3MHB4O2ZsZXg6bm9uZTtib3JkZXItbGVmdDoxcHggc29saWQgdmFyKC0tbG4pO292ZXJmbG93
OmF1dG87cGFkZGluZzo4cHggNnB4fQ0KLnN0Z3ttYXJnaW4tYm90dG9tOjRweH0NCi5zdGc+Lmh7
Y3Vyc29yOnBvaW50ZXI7Y29sb3I6dmFyKC0tbXUpO3BhZGRpbmc6NHB4IDZweDt1c2VyLXNlbGVj
dDpub25lfQ0KLnN0Zz4uaCBie2NvbG9yOnZhcigtLXR4KTtmb250LXdlaWdodDo1MDB9DQoudGl7
ZGlzcGxheTpmbGV4O2dhcDo2cHg7cGFkZGluZzozcHggOHB4O2JvcmRlci1yYWRpdXM6NHB4O2N1
cnNvcjpwb2ludGVyO2FsaWduLWl0ZW1zOmJhc2VsaW5lfQ0KLnRpOmhvdmVye2JhY2tncm91bmQ6
IzE4MjAyZH0udGkub257YmFja2dyb3VuZDp2YXIoLS1zZWwpfQ0KLnRpIC5ja3t3aWR0aDoxNHB4
O2ZsZXg6bm9uZTtjb2xvcjp2YXIoLS1tdSl9DQoudGkgLmlke2NvbG9yOnZhcigtLW11KTtmb250
LXNpemU6MTFweDtkaXJlY3Rpb246bHRyO2ZsZXg6bm9uZTttaW4td2lkdGg6MjJweH0NCiNkZXR7
ZmxleDoxO21pbi13aWR0aDowO292ZXJmbG93OmF1dG87cGFkZGluZzoxNHB4IDE4cHh9DQpoMXtm
b250LXNpemU6MTdweDtmb250LXdlaWdodDo2MDA7bWFyZ2luOjAgMCAycHg7Y29sb3I6dmFyKC0t
aGkpfQ0KaDJ7Zm9udC1zaXplOjEzcHg7Zm9udC13ZWlnaHQ6NjAwO21hcmdpbjoxNHB4IDAgNnB4
O2NvbG9yOnZhcigtLW11KX0NCi53aHl7Y29sb3I6I2FhYjdjODttYXJnaW46NHB4IDAgOHB4fQ0K
b2wuc2V0dXB7bWFyZ2luOjRweCAwO3BhZGRpbmctaW5saW5lLXN0YXJ0OjIwcHh9b2wuc2V0dXAg
bGl7bWFyZ2luOjJweCAwfQ0KLmNoaXBze2Rpc3BsYXk6ZmxleDtnYXA6NnB4O2ZsZXgtd3JhcDp3
cmFwO21hcmdpbjo4cHggMH0NCi5jaGlwe3VuaWNvZGUtYmlkaTpwbGFpbnRleHQ7Ym9yZGVyOjFw
eCBzb2xpZCB2YXIoLS1sbik7cGFkZGluZzoycHggOHB4O2JvcmRlci1yYWRpdXM6NHB4O2ZvbnQt
c2l6ZToxMnB4O2JhY2tncm91bmQ6IzExMTgyM30NCi5jaGlwLnN3e2JvcmRlci1jb2xvcjojM2Q1
YThhfQ0KLnJvd3tkaXNwbGF5OmZsZXg7Z2FwOjhweDthbGlnbi1pdGVtczpjZW50ZXI7ZmxleC13
cmFwOndyYXB9DQoucHJvZ3tmbGV4OjE7bWluLXdpZHRoOjE2MHB4O2hlaWdodDo2cHg7YmFja2dy
b3VuZDojMWIyNDMzO2JvcmRlci1yYWRpdXM6M3B4O292ZXJmbG93OmhpZGRlbn0NCi5wcm9nPml7
ZGlzcGxheTpibG9jaztoZWlnaHQ6MTAwJTtiYWNrZ3JvdW5kOiM0YTZmYTg7d2lkdGg6MH0NCi5w
cm9tcHR7Ym9yZGVyOjFweCBzb2xpZCAjM2Q1YThhO2JhY2tncm91bmQ6IzEzMjAzNjtwYWRkaW5n
OjhweCAxMHB4O2JvcmRlci1yYWRpdXM6dmFyKC0tcik7bWFyZ2luOjhweCAwfQ0KdGFibGUuc3R7
d2lkdGg6MTAwJTtib3JkZXItY29sbGFwc2U6Y29sbGFwc2U7bWFyZ2luLXRvcDo4cHg7Zm9udC1z
aXplOjEycHh9DQp0YWJsZS5zdCB0aHtmb250LXdlaWdodDo1MDA7Y29sb3I6dmFyKC0tbXUpO3Rl
eHQtYWxpZ246cmlnaHQ7cGFkZGluZzo0cHggNnB4O2JvcmRlci1ib3R0b206MXB4IHNvbGlkIHZh
cigtLWxuKTt3aGl0ZS1zcGFjZTpub3dyYXA7dmVydGljYWwtYWxpZ246Ym90dG9tfQ0KdGFibGUu
c3QgdGggLnV7ZGlzcGxheTpibG9jaztmb250LXNpemU6MTBweDtjb2xvcjojNmM3YjkwfQ0KdGFi
bGUuc3QgdGR7cGFkZGluZzozcHggNnB4O2JvcmRlci1ib3R0b206MXB4IHNvbGlkICMxYjI0MzM7
dmVydGljYWwtYWxpZ246bWlkZGxlfQ0KdGFibGUuc3QgdGQubntkaXJlY3Rpb246bHRyO3RleHQt
YWxpZ246cmlnaHQ7Zm9udC12YXJpYW50LW51bWVyaWM6dGFidWxhci1udW1zO3doaXRlLXNwYWNl
Om5vd3JhcH0NCnRhYmxlLnN0IHRyLmN1ciB0ZHtiYWNrZ3JvdW5kOiMxMzFjMmF9DQp0YWJsZS5z
dCBpbnB1dHt3aWR0aDo3MHB4O3BhZGRpbmc6MnB4IDVweDtiYWNrZ3JvdW5kOiMxYjIyMzA7Zm9u
dC12YXJpYW50LW51bWVyaWM6dGFidWxhci1udW1zfQ0KdGFibGUuc3QgaW5wdXQud3t3aWR0aDox
NTBweH0NCnRhYmxlLnN0IHNlbGVjdHtwYWRkaW5nOjFweCAzcHg7YmFja2dyb3VuZDojMWIyMjMw
fQ0KLmZye2ZvbnQtc2l6ZToxMHB4O2xpbmUtaGVpZ2h0OjEuMjU7Y29sb3I6I2FhYjdjODtkaXJl
Y3Rpb246bHRyO3doaXRlLXNwYWNlOm5vd3JhcH0NCi5lbXB0eXtjb2xvcjp2YXIoLS1tdSk7cGFk
ZGluZzoxNnB4IDB9DQouYm94e2JvcmRlcjoxcHggc29saWQgdmFyKC0tbG4pO2JvcmRlci1yYWRp
dXM6dmFyKC0tcik7cGFkZGluZzoxMHB4O2JhY2tncm91bmQ6dmFyKC0tcGEpfQ0KLyogYm9hcmRz
ICovDQoucGFke3BhZGRpbmc6MTRweCAxOHB4O2ZsZXg6MTttaW4td2lkdGg6MDtvdmVyZmxvdzph
dXRvfQ0KLmNhcmRze2Rpc3BsYXk6Z3JpZDtncmlkLXRlbXBsYXRlLWNvbHVtbnM6cmVwZWF0KGF1
dG8tZmlsbCxtaW5tYXgoMzYwcHgsMWZyKSk7Z2FwOjEwcHh9DQouY2FyZHtib3JkZXI6MXB4IHNv
bGlkIHZhcigtLWxuKTtib3JkZXItcmFkaXVzOnZhcigtLXIpO3BhZGRpbmc6MTBweDtiYWNrZ3Jv
dW5kOnZhcigtLXBhKX0NCi5jYXJkLnVua3tib3JkZXItc3R5bGU6ZGFzaGVkfQ0KLmNhcmQgLnR7
Zm9udC1zaXplOjE0cHg7ZGlzcGxheTpmbGV4O2dhcDo4cHg7YWxpZ24taXRlbXM6Y2VudGVyfQ0K
LmNhcmQgLm1ldGF7Y29sb3I6dmFyKC0tbXUpO21hcmdpbjo0cHggMCA4cHh9DQouYmFubmVye2Jv
cmRlcjoxcHggc29saWQgdmFyKC0td2EpO2NvbG9yOiNlNmM5OGY7YmFja2dyb3VuZDojMmEyMzEy
O3BhZGRpbmc6OHB4IDEwcHg7Ym9yZGVyLXJhZGl1czp2YXIoLS1yKTttYXJnaW4tYm90dG9tOjEw
cHh9DQpwcmUubG9ne2JhY2tncm91bmQ6IzBhMGUxNDtib3JkZXI6MXB4IHNvbGlkICMxYjI0MzM7
Ym9yZGVyLXJhZGl1czo0cHg7cGFkZGluZzo2cHg7Zm9udDoxMXB4LzEuNCBDb25zb2xhcyxtb25v
c3BhY2U7bWF4LWhlaWdodDoxNTBweDtvdmVyZmxvdzphdXRvO2RpcmVjdGlvbjpsdHI7dGV4dC1h
bGlnbjpsZWZ0O21hcmdpbjo2cHggMCAwO3doaXRlLXNwYWNlOnByZS13cmFwfQ0KLyogbGl2ZSAq
Lw0KLmNmZ3tkaXNwbGF5OmZsZXg7Z2FwOjhweDtmbGV4LXdyYXA6d3JhcH0NCi5jZmcgbGFiZWx7
ZGlzcGxheTpmbGV4O2ZsZXgtZGlyZWN0aW9uOmNvbHVtbjtmb250LXNpemU6MTFweDtjb2xvcjp2
YXIoLS1tdSk7Z2FwOjJweH0NCi5jZmcgc2VsZWN0e21pbi13aWR0aDo4NHB4fQ0KY2FudmFze2Rp
c3BsYXk6YmxvY2s7d2lkdGg6MTAwJTtiYWNrZ3JvdW5kOnZhcigtLXBhKTtib3JkZXI6MXB4IHNv
bGlkICMxYjI0MzM7Ym9yZGVyLXJhZGl1czp2YXIoLS1yKX0NCi5zdGF0c3tkaXNwbGF5OmZsZXg7
Z2FwOjE2cHg7ZmxleC13cmFwOndyYXA7bWFyZ2luOjhweCAwfQ0KLnN0YXR7bWluLXdpZHRoOjkw
cHh9LnN0YXQgLnZ7Zm9udC1zaXplOjE3cHg7Y29sb3I6dmFyKC0taGkpO2RpcmVjdGlvbjpsdHI7
dGV4dC1hbGlnbjpyaWdodDtmb250LXZhcmlhbnQtbnVtZXJpYzp0YWJ1bGFyLW51bXN9DQouc3Rh
dCAua3tmb250LXNpemU6MTFweDtjb2xvcjp2YXIoLS1tdSl9DQouZzN7ZGlzcGxheTpncmlkO2dy
aWQtdGVtcGxhdGUtY29sdW1uczpyZXBlYXQoMywxZnIpO2dhcDo4cHh9DQouZ3R7Zm9udC1zaXpl
OjExcHg7Y29sb3I6dmFyKC0tbXUpO21hcmdpbjoycHggMnB4fQ0KLyogcmVzdWx0cyAqLw0KdGFi
bGUucnN7d2lkdGg6MTAwJTtib3JkZXItY29sbGFwc2U6Y29sbGFwc2U7Zm9udC1zaXplOjEycHh9
DQp0YWJsZS5ycyB0aHtjb2xvcjp2YXIoLS1tdSk7Zm9udC13ZWlnaHQ6NTAwO3RleHQtYWxpZ246
cmlnaHQ7cGFkZGluZzo0cHggNnB4O2JvcmRlci1ib3R0b206MXB4IHNvbGlkIHZhcigtLWxuKX0N
CnRhYmxlLnJzIHRke3BhZGRpbmc6NHB4IDZweDtib3JkZXItYm90dG9tOjFweCBzb2xpZCAjMWIy
NDMzfQ0KdGFibGUucnMgdHI6aG92ZXIgdGR7YmFja2dyb3VuZDojMTQxYzI4fQ0KLmxne2Rpc3Bs
YXk6ZmxleDtnYXA6MTJweDtmbGV4LXdyYXA6d3JhcDtmb250LXNpemU6MTFweDttYXJnaW4tdG9w
OjRweH0NCi5sZyBpe2Rpc3BsYXk6aW5saW5lLWJsb2NrO3dpZHRoOjEycHg7aGVpZ2h0OjNweDt2
ZXJ0aWNhbC1hbGlnbjptaWRkbGU7bWFyZ2luLWlubGluZS1lbmQ6NHB4fQ0KI3RvYXN0e3Bvc2l0
aW9uOmZpeGVkO2JvdHRvbToxMnB4O2xlZnQ6MTJweDtiYWNrZ3JvdW5kOiMxYjI0MzM7Ym9yZGVy
OjFweCBzb2xpZCB2YXIoLS1sbik7cGFkZGluZzo2cHggMTJweDtib3JkZXItcmFkaXVzOnZhcigt
LXIpO2Rpc3BsYXk6bm9uZTttYXgtd2lkdGg6NDIwcHg7ei1pbmRleDozMH0NCiN0b2FzdC5iYWR7
Ym9yZGVyLWNvbG9yOiNhODQ4M2Y7Y29sb3I6I2YwYzRiZH0NCi8qIGJvYXJkIG5hbWUgY2hpcHMg
KG93bmVyIGRlY2lzaW9uIDA3LjEyKSAqLw0KLmJke2Rpc3BsYXk6aW5saW5lLWJsb2NrO2JvcmRl
ci1yYWRpdXM6NHB4O3BhZGRpbmc6MCA3cHg7Zm9udC13ZWlnaHQ6NjAwO2ZvbnQtc2l6ZTouOTJl
bTtsaW5lLWhlaWdodDoxLjU7d2hpdGUtc3BhY2U6bm93cmFwO3ZlcnRpY2FsLWFsaWduOmJhc2Vs
aW5lfQ0KLmJkLm1pY3tjb2xvcjojZmY4ZjhmO2JhY2tncm91bmQ6cmdiYSgyNTUsMTA3LDEwNywu
MTMpO2JvcmRlcjoxcHggc29saWQgcmdiYSgyNTUsMTA3LDEwNywuNDUpfQ0KLmJkLmRuZ3tjb2xv
cjojOGRiZGZmO2JhY2tncm91bmQ6cmdiYSgxMDYsMTY5LDI1NSwuMTIpO2JvcmRlcjoxcHggc29s
aWQgcmdiYSgxMDYsMTY5LDI1NSwuNDUpfQ0KLyogZ3VpZGVkIGNhcmQgKi8NCiNkZXR7ZGlzcGxh
eTpmbGV4O2ZsZXgtZGlyZWN0aW9uOmNvbHVtbjthbGlnbi1pdGVtczpzdHJldGNofQ0KLmdjYXJk
e2JvcmRlcjoxcHggc29saWQgdmFyKC0tbG4pO2JhY2tncm91bmQ6dmFyKC0tcGEpO2JvcmRlci1y
YWRpdXM6MTBweDtwYWRkaW5nOjE4cHggMjJweDttYXgtd2lkdGg6NzYwcHg7d2lkdGg6MTAwJTtt
YXJnaW46MCBhdXRvfQ0KLmdoZWFke2Rpc3BsYXk6ZmxleDthbGlnbi1pdGVtczpmbGV4LXN0YXJ0
O2dhcDoxMnB4fQ0KLmdoZWFkIGgxe2ZsZXg6MX0NCi5ncHJvZ3tjb2xvcjp2YXIoLS1tdSk7Zm9u
dC1zaXplOjEycHg7bWFyZ2luOjJweCAwIDEwcHh9DQouZ3Byb2cgLnNlcHttYXJnaW46MCA2cHg7
Y29sb3I6IzQ2NTM2YX0NCi5nYmFye2hlaWdodDo0cHg7YmFja2dyb3VuZDojMWIyNDMzO2JvcmRl
ci1yYWRpdXM6MnB4O292ZXJmbG93OmhpZGRlbjttYXJnaW4tYm90dG9tOjE2cHh9DQouZ2Jhcj5p
e2Rpc3BsYXk6YmxvY2s7aGVpZ2h0OjEwMCU7YmFja2dyb3VuZDojNGE2ZmE4O3RyYW5zaXRpb246
d2lkdGggLjNzfQ0KLmd0ZXh0e2ZvbnQtc2l6ZToyMnB4O2xpbmUtaGVpZ2h0OjEuNTtjb2xvcjp2
YXIoLS1oaSk7bWFyZ2luOjZweCAwIDE4cHg7bWluLWhlaWdodDo2NnB4fQ0KLmd0ZXh0LnNte2Zv
bnQtc2l6ZToxN3B4fQ0KLmdiaWd7Zm9udC1zaXplOjE4cHg7cGFkZGluZzoxMHB4IDM0cHg7Ym9y
ZGVyLXJhZGl1czo4cHh9DQouZ2FjdHtkaXNwbGF5OmZsZXg7Z2FwOjEwcHg7YWxpZ24taXRlbXM6
Y2VudGVyO2ZsZXgtd3JhcDp3cmFwfQ0KLmd3YWl0e2Rpc3BsYXk6ZmxleDthbGlnbi1pdGVtczpj
ZW50ZXI7Z2FwOjEycHg7Y29sb3I6I2FhYjdjODtmb250LXNpemU6MTVweH0NCi5zcGlue3dpZHRo
OjE4cHg7aGVpZ2h0OjE4cHg7Ym9yZGVyOjJweCBzb2xpZCAjMmIzYTUyO2JvcmRlci10b3AtY29s
b3I6IzdmYTZlYTtib3JkZXItcmFkaXVzOjUwJTthbmltYXRpb246c3AgMXMgbGluZWFyIGluZmlu
aXRlO2ZsZXg6bm9uZX0NCkBrZXlmcmFtZXMgc3B7dG97dHJhbnNmb3JtOnJvdGF0ZSgzNjBkZWcp
fX0NCi5va21hcmt7d2lkdGg6MzBweDtoZWlnaHQ6MzBweDtib3JkZXItcmFkaXVzOjUwJTtiYWNr
Z3JvdW5kOnZhcigtLW9rKTtjb2xvcjojZmZmO2Rpc3BsYXk6aW5saW5lLWZsZXg7YWxpZ24taXRl
bXM6Y2VudGVyO2p1c3RpZnktY29udGVudDpjZW50ZXI7Zm9udC1zaXplOjE4cHg7YW5pbWF0aW9u
OnBvcCAuMzVzIGVhc2Utb3V0O2ZsZXg6bm9uZX0NCkBrZXlmcmFtZXMgcG9we2Zyb217dHJhbnNm
b3JtOnNjYWxlKC40KTtvcGFjaXR5OjB9dG97dHJhbnNmb3JtOnNjYWxlKDEpO29wYWNpdHk6MX19
DQouY2R7Zm9udC1zaXplOjU2cHg7Y29sb3I6dmFyKC0taGkpO2ZvbnQtdmFyaWFudC1udW1lcmlj
OnRhYnVsYXItbnVtcztkaXJlY3Rpb246bHRyO3VuaWNvZGUtYmlkaTppc29sYXRlO2xpbmUtaGVp
Z2h0OjF9DQouY2Qgc21hbGx7Zm9udC1zaXplOjE2cHg7Y29sb3I6dmFyKC0tbXUpO21hcmdpbi1p
bmxpbmUtc3RhcnQ6NnB4fQ0KLmdlcnJ7Ym9yZGVyOjFweCBzb2xpZCAjYTg0ODNmO2JhY2tncm91
bmQ6IzJhMTYxNDtjb2xvcjojZjBjNGJkO3BhZGRpbmc6MTBweCAxMnB4O2JvcmRlci1yYWRpdXM6
dmFyKC0tcik7bWFyZ2luLWJvdHRvbToxNHB4O2ZvbnQtc2l6ZToxNXB4fQ0KLmdmb3Jte2Rpc3Bs
YXk6ZmxleDtnYXA6MTRweDtmbGV4LXdyYXA6d3JhcDttYXJnaW4tYm90dG9tOjE2cHh9DQouZ2Zv
cm0gbGFiZWx7ZGlzcGxheTpmbGV4O2ZsZXgtZGlyZWN0aW9uOmNvbHVtbjtnYXA6NHB4O2NvbG9y
OnZhcigtLW11KTtmb250LXNpemU6MTNweH0NCi5nZm9ybSBpbnB1dHtmb250LXNpemU6MjBweDt3
aWR0aDoxNTBweDtwYWRkaW5nOjZweCAxMHB4O2RpcmVjdGlvbjpsdHI7dGV4dC1hbGlnbjpyaWdo
dH0NCi5nZm9ybSAudW57Y29sb3I6dmFyKC0tbXUpO2ZvbnQtc2l6ZToxMnB4fQ0KLmdzZWN7ZGlz
cGxheTpncmlkO2dyaWQtdGVtcGxhdGUtY29sdW1uczoxMTBweCAxZnI7Z2FwOjZweCAxMnB4O21h
cmdpbjo0cHggMCAxOHB4O2ZvbnQtc2l6ZToxM3B4fQ0KLmdzZWM+ZHR7Y29sb3I6dmFyKC0tbXUp
fS5nc2VjPmRke21hcmdpbjowfQ0KLmdlYXJ7ZGlzcGxheTpmbGV4O2dhcDo2cHg7ZmxleC13cmFw
OndyYXB9DQouZ2VhciBzcGFue2JvcmRlcjoxcHggc29saWQgdmFyKC0tbG4pO2JvcmRlci1yYWRp
dXM6NHB4O3BhZGRpbmc6MXB4IDhweDtiYWNrZ3JvdW5kOiMxMTE4MjN9DQoucmVhc29ue2NvbG9y
OiNlNmM5OGY7Zm9udC1zaXplOjEzcHh9DQouc3RvcGJ0bntib3JkZXItY29sb3I6IzVhM2EzYTtj
b2xvcjojZTBhYWEzO2ZvbnQtc2l6ZToxMnB4O3BhZGRpbmc6M3B4IDEwcHh9DQouc3RvcGJ0bjpo
b3Zlcntib3JkZXItY29sb3I6I2E4NDgzZjtiYWNrZ3JvdW5kOiMyYTE2MTR9DQpkZXRhaWxzLnJl
c3ttYXgtd2lkdGg6NzYwcHg7d2lkdGg6MTAwJTttYXJnaW46MTRweCBhdXRvIDB9DQpkZXRhaWxz
LnJlcz5zdW1tYXJ5e2N1cnNvcjpwb2ludGVyO2NvbG9yOnZhcigtLW11KTtwYWRkaW5nOjZweCAw
fQ0KLmJlbG93e21heC13aWR0aDo3NjBweDt3aWR0aDoxMDAlO21hcmdpbjoxMHB4IGF1dG8gMH0N
Ci53YXJue2NvbG9yOiNlNmM5OGZ9DQovKiBpbi1wYWdlIGRpYWxvZyAqLw0KI2RsZ3twb3NpdGlv
bjpmaXhlZDtpbnNldDowO2JhY2tncm91bmQ6cmdiYSg1LDgsMTIsLjYpO2Rpc3BsYXk6bm9uZTth
bGlnbi1pdGVtczpjZW50ZXI7anVzdGlmeS1jb250ZW50OmNlbnRlcjt6LWluZGV4OjIwfQ0KI2Rs
Zy5vbntkaXNwbGF5OmZsZXh9DQojZGxnIC5pbntiYWNrZ3JvdW5kOnZhcigtLXBhKTtib3JkZXI6
MXB4IHNvbGlkIHZhcigtLWxuKTtib3JkZXItcmFkaXVzOjEwcHg7cGFkZGluZzoxOHB4IDIwcHg7
bWF4LXdpZHRoOjQ0MHB4O3dpZHRoOjkyJX0NCiNkbGcgLm1zZ3tmb250LXNpemU6MTVweDtjb2xv
cjp2YXIoLS1oaSk7bWFyZ2luLWJvdHRvbToxNnB4O2xpbmUtaGVpZ2h0OjEuNX0NCiNkbGcgLmJ0
bnN7ZGlzcGxheTpmbGV4O2dhcDo4cHg7anVzdGlmeS1jb250ZW50OmZsZXgtc3RhcnR9DQoubW9k
YWx7cG9zaXRpb246Zml4ZWQ7aW5zZXQ6MDtiYWNrZ3JvdW5kOnJnYmEoNSw4LDEyLC42KTtkaXNw
bGF5Om5vbmU7YWxpZ24taXRlbXM6Y2VudGVyO2p1c3RpZnktY29udGVudDpjZW50ZXI7ei1pbmRl
eDoxNX0NCi5tb2RhbC5vbntkaXNwbGF5OmZsZXh9DQoubW9kYWwgLmlue2JhY2tncm91bmQ6dmFy
KC0tYmcpO2JvcmRlcjoxcHggc29saWQgdmFyKC0tbG4pO2JvcmRlci1yYWRpdXM6MTBweDtwYWRk
aW5nOjE2cHggMThweDttYXgtd2lkdGg6OTAwcHg7d2lkdGg6OTQlO21heC1oZWlnaHQ6ODZ2aDtv
dmVyZmxvdzphdXRvfQ0KLyogc2V0dGluZ3MgKi8NCi5vcHR7ZGlzcGxheTpmbGV4O2dhcDoxMHB4
O2FsaWduLWl0ZW1zOmZsZXgtc3RhcnQ7Ym9yZGVyOjFweCBzb2xpZCB2YXIoLS1sbik7Ym9yZGVy
LXJhZGl1czp2YXIoLS1yKTtwYWRkaW5nOjEwcHggMTJweDttYXJnaW46NnB4IDA7Y3Vyc29yOnBv
aW50ZXI7bWF4LXdpZHRoOjYyMHB4fQ0KLm9wdC5vbntib3JkZXItY29sb3I6IzNkNWE4YTtiYWNr
Z3JvdW5kOiMxMzIwMzZ9DQoub3B0IGJ7Y29sb3I6dmFyKC0taGkpfQ0KLnNpbXtkaXNwbGF5OmZs
ZXg7Z2FwOjZweDthbGlnbi1pdGVtczpjZW50ZXJ9DQouc2ltIGJ1dHRvbntmb250LXNpemU6MTFw
eDtwYWRkaW5nOjFweCA4cHh9DQouc2ltIGJ1dHRvbi5vbntib3JkZXItY29sb3I6dmFyKC0tb2sp
O2NvbG9yOiNiZmU2Y2Z9DQouc3RlcHMze2NvdW50ZXItcmVzZXQ6cztsaXN0LXN0eWxlOm5vbmU7
cGFkZGluZzowO21hcmdpbjoxMHB4IDAgMTZweDttYXgtd2lkdGg6NjIwcHh9DQouc3RlcHMzIGxp
e2NvdW50ZXItaW5jcmVtZW50OnM7ZGlzcGxheTpmbGV4O2dhcDoxMHB4O2FsaWduLWl0ZW1zOmJh
c2VsaW5lO3BhZGRpbmc6OHB4IDA7Zm9udC1zaXplOjE1cHg7Ym9yZGVyLWJvdHRvbToxcHggc29s
aWQgIzFiMjQzM30NCi5zdGVwczMgbGk6OmJlZm9yZXtjb250ZW50OmNvdW50ZXIocyk7ZmxleDpu
b25lO3dpZHRoOjI0cHg7aGVpZ2h0OjI0cHg7Ym9yZGVyLXJhZGl1czo1MCU7YmFja2dyb3VuZDp2
YXIoLS1zZWwpO2NvbG9yOiNmZmY7ZGlzcGxheTppbmxpbmUtZmxleDthbGlnbi1pdGVtczpjZW50
ZXI7anVzdGlmeS1jb250ZW50OmNlbnRlcjtmb250LXNpemU6MTNweH0NCi5mbG9re2NvbG9yOiM4
ZmQ0YWR9LmZsYmFke2NvbG9yOiNmMGE0OWJ9DQo8L3N0eWxlPg0KPC9oZWFkPg0KPGJvZHk+DQo8
ZGl2IGlkPSJ0b3AiPg0KICA8c3BhbiBjbGFzcz0iYnJhbmQiPlhJQU8gQVVESU8gTEFCPC9zcGFu
Pg0KICA8c3BhbiBjbGFzcz0iaXQiIGlkPSJzdFR4Ij48c3BhbiBjbGFzcz0iZG90Ij48L3NwYW4+
PHNwYW4+4oCUPC9zcGFuPjwvc3Bhbj4NCiAgPHNwYW4gY2xhc3M9Iml0IiBpZD0ic3RSeCI+PHNw
YW4gY2xhc3M9ImRvdCI+PC9zcGFuPjxzcGFuPuKAlDwvc3Bhbj48L3NwYW4+DQogIDxzcGFuIGNs
YXNzPSJpdCIgaWQ9InN0TGluayI+PC9zcGFuPg0KICA8c3BhbiBzdHlsZT0iZmxleDoxIj48L3Nw
YW4+DQogIDxzcGFuIGNsYXNzPSJpdCIgaWQ9InN0RGVtbyI+PC9zcGFuPg0KPC9kaXY+DQo8ZGl2
IGlkPSJtYWluIj4NCiAgPG5hdiBpZD0ic2lkZSI+DQogICAgPGEgZGF0YS1zPSJ0ZXN0cyIgY2xh
c3M9Im9uIj7XkdeT15nXp9eV16o8L2E+DQogICAgPGEgZGF0YS1zPSJib2FyZHMiPtec15XXl9eV
16og15XXpteo15nXkdeUPC9hPg0KICAgIDxhIGRhdGEtcz0ibGl2ZSI+15fXmTwvYT4NCiAgICA8
YSBkYXRhLXM9InJlc3VsdHMiPteq15XXpteQ15XXqjwvYT4NCiAgICA8YSBkYXRhLXM9InNldHRp
bmdzIj7XlNeS15PXqNeV16o8L2E+DQogICAgPGRpdiBjbGFzcz0iZm9vdCIgaWQ9InZlciI+PC9k
aXY+DQogIDwvbmF2Pg0KICA8ZGl2IGlkPSJ2aWV3Ij4NCiAgICA8c2VjdGlvbiBjbGFzcz0ic2Ny
IG9uIiBpZD0icy10ZXN0cyI+PGRpdiBpZD0idHJlZSI+PC9kaXY+PGRpdiBpZD0iZGV0Ij48L2Rp
dj48L3NlY3Rpb24+DQogICAgPHNlY3Rpb24gY2xhc3M9InNjciIgaWQ9InMtYm9hcmRzIj48ZGl2
IGNsYXNzPSJwYWQiPjxkaXYgaWQ9ImZ3QmFubmVyIj48L2Rpdj48ZGl2IGlkPSJmaXJzdFJ1biI+
PC9kaXY+PGRpdiBjbGFzcz0iY2FyZHMiIGlkPSJjYXJkcyI+PC9kaXY+DQogICAgICA8cCBjbGFz
cz0ibXUgc20iPteb15wg15zXldeXINeg15bXm9eoINec16TXmSBNQUM6INeU15vXmdeg15XXmSDX
oNep157XqCwg15XXlNeq15XXpteQ15XXqiDXnteh15XXnteg15XXqiDXnNek15kg15nXl9eZ15PX
lC4g157XlteV15TXmdedINec15XXl9eV16ogRVNQMzIg16LXnSBWSUQgMzAzQSAvIDI4ODYuPC9w
PjwvZGl2Pjwvc2VjdGlvbj4NCiAgICA8c2VjdGlvbiBjbGFzcz0ic2NyIiBpZD0icy1saXZlIj48
ZGl2IGNsYXNzPSJwYWQiIGlkPSJsaXZlUGFkIj4NCiAgICAgIDxkaXYgY2xhc3M9ImNmZyIgaWQ9
ImxpdmVDZmciPjwvZGl2Pg0KICAgICAgPGRpdiBjbGFzcz0icm93IHNtIG11IiBzdHlsZT0ibWFy
Z2luLXRvcDo2cHgiIGlkPSJsaXZlVmlhIj48L2Rpdj4NCiAgICAgIDxkaXYgY2xhc3M9InNtIHdh
cm4iIHN0eWxlPSJtYXJnaW4tdG9wOjRweCIgaWQ9ImxpdmVXYXJuIj48L2Rpdj4NCiAgICAgIDxk
aXYgY2xhc3M9InN0YXRzIiBpZD0ibGl2ZVN0YXRzIj48L2Rpdj4NCiAgICAgIDxkaXYgY2xhc3M9
Imd0Ij7XpteV16jXqiDXktecINeV16jXnteUIChkQkZTKTwvZGl2Pg0KICAgICAgPGNhbnZhcyBp
ZD0iY3ZXYXZlIiBoZWlnaHQ9IjExMCI+PC9jYW52YXM+DQogICAgICA8ZGl2IGNsYXNzPSJnMyIg
c3R5bGU9Im1hcmdpbi10b3A6OHB4Ij4NCiAgICAgICAgPGRpdj48ZGl2IGNsYXNzPSJndCI+16LX
ldem157XqiDXp9ec15nXmNeUICg8YmRpPlJTU0ksIGRCbTwvYmRpPikgwrcgNjAg16nXoNeZ15XX
qjwvZGl2PjxjYW52YXMgaWQ9ImN2UnNzaSIgaGVpZ2h0PSIxMTAiPjwvY2FudmFzPjwvZGl2Pg0K
ICAgICAgICA8ZGl2PjxkaXYgY2xhc3M9Imd0Ij7XkNeV15HXk9efINeX15HXmdec15XXqiAoPGJk
aT4lPC9iZGk+KSDCtyA2MCDXqdeg15nXldeqPC9kaXY+PGNhbnZhcyBpZD0iY3ZMb3NzIiBoZWln
aHQ9IjExMCI+PC9jYW52YXM+PC9kaXY+DQogICAgICAgIDxkaXY+PGRpdiBjbGFzcz0iZ3QiPten
16bXkSDXoNeq15XXoNeZ150gKDxiZGk+a2JwczwvYmRpPikgwrcgNjAg16nXoNeZ15XXqjwvZGl2
PjxjYW52YXMgaWQ9ImN2S2JwcyIgaGVpZ2h0PSIxMTAiPjwvY2FudmFzPjwvZGl2Pg0KICAgICAg
PC9kaXY+DQogICAgICA8ZGl2IGNsYXNzPSJyb3ciIHN0eWxlPSJtYXJnaW4tdG9wOjEwcHgiPg0K
ICAgICAgICA8YnV0dG9uIGlkPSJidG5MaXN0ZW4iPvCflIog16nXnteiINeR16jXnten15XXnNeZ
1508L2J1dHRvbj4NCiAgICAgICAgPGJ1dHRvbiBpZD0iYnRuUmVjIj7ij7og15TXp9ec15ggV0FW
PC9idXR0b24+DQogICAgICAgIDxpbnB1dCBpZD0ic25hcE5vdGVzIiBwbGFjZWhvbGRlcj0i15TX
oteo15XXqiDXnNem15nXnNeV150g15TXntem15EiIHN0eWxlPSJmbGV4OjE7bWluLXdpZHRoOjIw
MHB4Ij4NCiAgICAgICAgPGJ1dHRvbiBpZD0iYnRuU25hcCI+16nXnteV16gg15vXqteV16bXkNeU
INeX15XXpNep15nXqjwvYnV0dG9uPg0KICAgICAgPC9kaXY+DQogICAgICA8cCBjbGFzcz0ibXUg
c20iPtec16DXmdeh15XXmdeZ150g157Xl9eV16Ug15zXqNep15nXnteULiDXm9ecINem15nXnNeV
150g157XpteRINeg16nXnteoINei150g15vXnCDXlNeU15LXk9eo15XXqi4g16nXmdeg15XXmSDX
lNeS15PXqNeUINeg16nXnNeXINee15nXkyDXnNee15nXp9eo15XXpNeV158gKNeT16jXmiDXlNeT
15XXoNeS15wg15vXqdeU16fXmdep15XXqCDXkNeZ16DXlSBVU0IpLjwvcD4NCiAgICA8L2Rpdj48
L3NlY3Rpb24+DQogICAgPHNlY3Rpb24gY2xhc3M9InNjciIgaWQ9InMtcmVzdWx0cyI+PGRpdiBj
bGFzcz0icGFkIj4NCiAgICAgIDxkaXYgY2xhc3M9InJvdyI+DQogICAgICAgIDxzZWxlY3QgaWQ9
ImZTdGFnZSI+PC9zZWxlY3Q+PHNlbGVjdCBpZD0iZlRlc3QiPjwvc2VsZWN0PjxzZWxlY3QgaWQ9
ImZCb2FyZCI+PC9zZWxlY3Q+DQogICAgICAgIDxzcGFuIHN0eWxlPSJmbGV4OjEiPjwvc3Bhbj48
YSBpZD0iY3N2TGluayIgaHJlZj0iIyI+PGJ1dHRvbj7irIcgQ1NWPC9idXR0b24+PC9hPg0KICAg
ICAgPC9kaXY+DQogICAgICA8ZGl2IGNsYXNzPSJib3giIHN0eWxlPSJtYXJnaW4tdG9wOjEwcHgi
Pg0KICAgICAgICA8ZGl2IGNsYXNzPSJyb3cgc20iPjxzcGFuIGNsYXNzPSJtdSI+15TXqdeV15XX
kNeUOjwvc3Bhbj4g157Xk9eTIDxzZWxlY3QgaWQ9ImNNZXRyaWMiPjwvc2VsZWN0Pg0KICAgICAg
ICAgIDxzcGFuIGNsYXNzPSJtdSI+157Xodee16DXmdedINeo15nXpteV16og16LXnSDXkNeV16rX
lSDXpteZ16ggWCAo15DXldeq15Ug16LXqNeaINep157Xqdeq16DXlCk8L3NwYW4+PC9kaXY+DQog
ICAgICAgIDxjYW52YXMgaWQ9ImN2Q21wIiBoZWlnaHQ9IjIzMCIgc3R5bGU9Im1hcmdpbi10b3A6
OHB4Ij48L2NhbnZhcz4NCiAgICAgICAgPGRpdiBjbGFzcz0ibGciIGlkPSJjbXBMZWdlbmQiPjwv
ZGl2Pg0KICAgICAgPC9kaXY+DQogICAgICA8dGFibGUgY2xhc3M9InJzIiBzdHlsZT0ibWFyZ2lu
LXRvcDoxMHB4Ij48dGhlYWQ+PHRyPjx0aCB0aXRsZT0i15TXqdeV15XXkNeUIj48L3RoPjx0aD7X
ltee1588L3RoPjx0aD7XkdeT15nXp9eUPC90aD48dGg+16nXnNeRPC90aD48dGg+15zXldeXPC90
aD48dGg+16bXoteT15nXnTwvdGg+PHRoPteU15LXk9eo15XXqjwvdGg+PHRoPtem15nXldefPC90
aD48dGg+15TXoteo15XXqjwvdGg+PHRoPtee16bXkTwvdGg+PC90cj48L3RoZWFkPjx0Ym9keSBp
ZD0icnVuc0JvZHkiPjwvdGJvZHk+PC90YWJsZT4NCiAgICA8L2Rpdj48L3NlY3Rpb24+DQogICAg
PHNlY3Rpb24gY2xhc3M9InNjciIgaWQ9InMtc2V0dGluZ3MiPjxkaXYgY2xhc3M9InBhZCIgaWQ9
InNldFBhZCI+PC9kaXY+PC9zZWN0aW9uPg0KICA8L2Rpdj4NCjwvZGl2Pg0KPGF1ZGlvIGlkPSJw
bGF5ZXIiIHByZWxvYWQ9Im5vbmUiPjwvYXVkaW8+DQo8ZGl2IGlkPSJ0b2FzdCI+PC9kaXY+DQo8
ZGl2IGlkPSJkbGciPjxkaXYgY2xhc3M9ImluIj48ZGl2IGNsYXNzPSJtc2ciIGlkPSJkbGdNc2ci
PjwvZGl2PjxkaXYgY2xhc3M9ImJ0bnMiIGlkPSJkbGdCdG5zIj48L2Rpdj48L2Rpdj48L2Rpdj4N
CjxkaXYgY2xhc3M9Im1vZGFsIiBpZD0icnVuTW9kYWwiPjxkaXYgY2xhc3M9ImluIiBpZD0icnVu
TW9kYWxJbiI+PC9kaXY+PC9kaXY+DQo8c2NyaXB0Pg0KJ3VzZSBzdHJpY3QnOw0KLyogPT09PT0g
QVBJOiBldmVyeSBob3N0IGNhbGwgbGl2ZXMgaGVyZSAocmVjb25jaWxlIHdpdGggc3JjL2xhYi5j
cykgPT09PT0gKi8NCmNvbnN0IGFwaSA9IHsNCiAgYXN5bmMgaihtZXRob2QsIHVybCwgYm9keSkg
ew0KICAgIGNvbnN0IG8gPSB7IG1ldGhvZCwgaGVhZGVyczoge30gfTsNCiAgICBpZiAoYm9keSAh
PT0gdW5kZWZpbmVkKSB7IG8uaGVhZGVyc1snQ29udGVudC1UeXBlJ10gPSAnYXBwbGljYXRpb24v
anNvbic7IG8uYm9keSA9IEpTT04uc3RyaW5naWZ5KGJvZHkpOyB9DQogICAgbGV0IHI7DQogICAg
dHJ5IHsgciA9IGF3YWl0IGZldGNoKHVybCwgbyk7IH0gY2F0Y2ggKGUpIHsgdGhyb3cgbmV3IEVy
cm9yKCfXkNeZ158g15fXmdeR15XXqCDXnNeq15XXm9eg15Qg15HXnteX16nXkScpOyB9DQogICAg
Y29uc3QgdCA9IGF3YWl0IHIudGV4dCgpOw0KICAgIGxldCBkID0gbnVsbDsgdHJ5IHsgZCA9IHQg
PyBKU09OLnBhcnNlKHQpIDoge307IH0gY2F0Y2ggKGUpIHsgZCA9IG51bGw7IH0NCiAgICAvLyBV
MTogYSBmYWlsdXJlIGlzIGEgZmFpbHVyZSwgYW5kIHRoZSBtZXNzYWdlIGlzIHRoZSBzZXJ2ZXIn
cyBvd24gdGV4dA0KICAgIGlmICghci5vayB8fCAoZCAmJiBkLm9rID09PSBmYWxzZSkpIHRocm93
IG5ldyBFcnJvcigoZCAmJiAoZC5lcnIgfHwgZC5lcnJvciB8fCBkLm1zZykpIHx8ICgn16nXkteZ
15DXqiDXqdeo16ogJyArIHIuc3RhdHVzKSk7DQogICAgcmV0dXJuIGQgfHwgeyB0ZXh0OiB0IH07
DQogIH0sDQogIGNhdGFsb2c6ICgpID0+IGFwaS5qKCdHRVQnLCAnL2FwaS9jYXRhbG9nJyksDQog
IHN0YXRlOiAoKSA9PiBhcGkuaignR0VUJywgJy9hcGkvc3RhdGUnKSwNCiAgcmVzdWx0czogKCkg
PT4gYXBpLmooJ0dFVCcsICcvYXBpL3Jlc3VsdHMnKSwNCiAgY21kOiAocG9ydCwgbGluZSkgPT4g
YXBpLmooJ1BPU1QnLCAnL2FwaS9jbWQnLCB7IHBvcnQsIGxpbmUgfSksDQogIG5pY2s6IChtYWMs
IG5pY2spID0+IGFwaS5qKCdQT1NUJywgJy9hcGkvbmljaycsIHsgbWFjLCBuaWNrIH0pLA0KICBm
bGFzaDogKHBvcnQsIHJvbGUpID0+IGFwaS5qKCdQT1NUJywgJy9hcGkvZmxhc2gnLCB7IHBvcnQs
IHJvbGUgfSksDQogIHJ1bjogKHRlc3RJZCkgPT4gYXBpLmooJ1BPU1QnLCAnL2FwaS9ydW4nLCB7
IHRlc3RJZCB9KSwNCiAgc3RvcDogKCkgPT4gYXBpLmooJ1BPU1QnLCAnL2FwaS9zdG9wJywge30p
LA0KICBuZXh0OiAoZmllbGRzKSA9PiBhcGkuaignUE9TVCcsICcvYXBpL25leHQnLCBmaWVsZHMg
PyB7IGZpZWxkcyB9IDoge30pLA0KICByZXRyeTogKCkgPT4gYXBpLmooJ1BPU1QnLCAnL2FwaS9y
ZXRyeScsIHt9KSwNCiAgc2tpcDogKCkgPT4gYXBpLmooJ1BPU1QnLCAnL2FwaS9za2lwJywge30p
LA0KICBzZXR0aW5nczogKCkgPT4gYXBpLmooJ0dFVCcsICcvYXBpL3NldHRpbmdzJyksDQogIHNl
dFNldHRpbmdzOiAocykgPT4gYXBpLmooJ1BPU1QnLCAnL2FwaS9zZXR0aW5ncycsIHMpLA0KICBk
ZW1vVXNiOiAob24pID0+IGFwaS5qKCdQT1NUJywgJy9hcGkvZGVtby91c2InLCB7IG9uIH0pLA0K
ICBkZW1vU3VwcGx5OiAob24pID0+IGFwaS5qKCdQT1NUJywgJy9hcGkvZGVtby9zdXBwbHknLCB7
IG9uIH0pLA0KICBzdGVwOiAocnVuSWQsIHN0ZXAsIGZpZWxkcykgPT4gYXBpLmooJ1BPU1QnLCAn
L2FwaS9zdGVwJywgeyBydW5JZCwgc3RlcCwgZmllbGRzIH0pLA0KICBkb25lOiAodGVzdElkLCBk
b25lKSA9PiBhcGkuaignUE9TVCcsICcvYXBpL2RvbmUnLCB7IHRlc3RJZCwgZG9uZSB9KSwNCiAg
bGl2ZVJlYzogKG9uKSA9PiBhcGkuaignUE9TVCcsICcvYXBpL2xpdmUvcmVjJywgeyBvbiB9KSwN
CiAgbGl2ZVBjbTogKHNpbmNlKSA9PiBhcGkuaignR0VUJywgJy9hcGkvbGl2ZS9wY20/c2luY2U9
JyArIGVuY29kZVVSSUNvbXBvbmVudChzaW5jZSkpLA0KICBzbmFwc2hvdDogKG5vdGVzKSA9PiBh
cGkuaignUE9TVCcsICcvYXBpL2xpdmUvc25hcHNob3QnLCB7IG5vdGVzIH0pLA0KICB3YXZVcmw6
IChmKSA9PiAnL2FwaS93YXY/Zj0nICsgZW5jb2RlVVJJQ29tcG9uZW50KGYpLA0KICBjc3ZVcmw6
ICgpID0+ICcvYXBpL2V4cG9ydC5jc3YnDQp9Ow0KDQovKiA9PT09PSBkaWN0aW9uYXJpZXMgPT09
PT0gKi8NCmNvbnN0IE1FVFJJQ1MgPSB7DQogIGxldmVsX2RiZnM6IFsn16jXnteUJywgJ2RCRlMn
XSwgcGVha19kYmZzOiBbJ9ek15nXpycsICdkQkZTJ10sIGZsb29yX2RiZnM6IFsn16jXptek16og
16jXotepJywgJ2RCRlMnXSwgc25yX2RiOiBbJ1NOUicsICdkQiddLA0KICB0aGRfcGN0OiBbJ1RI
RCcsICclJ10sIGZyOiBbJ9eq15LXldeR16og16rXk9eoJywgJ2RCINee15XXnCAxayddLCBkYzog
WydEQycsICdMU0InXSwgY2xpcDogWyfXqNeV15XXmdeUJywgJ9eT15LXmdee15XXqiddLA0KICBr
YnBzOiBbJ9en16bXkScsICdrYnBzJ10sIGxvc3NfcGN0OiBbJ9eQ15XXkdeT158nLCAnJSddLCBk
cm9wb3V0czogWyfXoNek15nXnNeV16onLCAn16TXotee15nXnSddLCBkcm9wb3V0X21heF9tczog
WyfXoNek15nXnNeUINeQ16jXldeb15QnLCAnbXMnXSwNCiAgaml0dGVyX21zOiBbJ9eo15nXpteV
15MnLCAnbXMnXSwgcnNzaV9hdmc6IFsnUlNTSSDXntee15XXpteiJywgJ2RCbSddLCByc3NpX21p
bjogWydSU1NJINee15nXoFwnJywgJ2RCbSddLCBydHRfbXM6IFsnUlRUJywgJ21zJ10sDQogIHRl
bXBfYzogWyfXmNee16RcJyDXnteZ16fXqNeV16TXldefJywgJ8KwQyddLCBoZWFwOiBbJ9eW15nX
m9eo15XXnyDXpNeg15XXmScsICdLQiddLCBsYXRlbmN5X21zOiBbJ9eU16nXlNeZ15QnLCAnbXMn
XQ0KfTsNCmNvbnN0IE1BTlVBTCA9IHsNCiAgbUFfYXZnOiBbJ9eW16jXnSDXntee15XXpteiJywg
J21BJ10sIG1BX3BlYWs6IFsn15bXqNedINep15nXkCcsICdtQSddLCB1QV9zbGVlcDogWyfXlteo
150g16nXmdeg15QnLCAnwrVBJ10sIFY6IFsn157XqteXINei15wg15TXpNeT15nXnScsICdWJ10s
IFZfc2FnOiBbJ9ee16rXlyDXnteZ16DXmdee15zXmScsICdWJ10sDQogIGRpc3RhbmNlX206IFsn
157XqNeX16cnLCAn155cJyddLCBvYnN0YWNsZTogWyfXnteb16nXldecJywgJ9eY16fXodeYJ10s
IHJhdGluZzogWyfXpteZ15XXnyDXqdee15nXoteUJywgJzEtNSddLCBub3RlczogWyfXlNei16jX
ldeqJywgJ9eY16fXodeYJ10NCn07DQpjb25zdCBDRkdfTEFCRUwgPSB7IGxpbms6ICfXp9eZ16nX
ldeoJywgcmF0ZTogJ9en16bXkSDXk9eS15nXnteUJywgY29kZWM6ICfXp9eZ15PXldeTJywgZnJh
bWVfbXM6ICfXkNeV16jXmiDXnteh15LXqNeqJywgdHhwd3I6ICfXlNeh16TXpyDXqdeZ15PXldeo
JywgY3B1OiAn16nXoteV158g157XoteR15MnLCBnYWluOiAn15TXkteR16gnLA0KICB3aWZpX3Bz
OiAn15fXmdeh15vXldefINeX16nXntecIFdpRmknLCBjaDogJ9ei16jXldelJywgYmxlX3BoeTog
J9en16bXkSBCTEUnLCBzdHJlYW06ICfXqdeZ15PXldeoINeQ15XXk9eZ15UnLCBzcmM6ICfXnten
15XXqCDXkNeV15PXmdeVJywgcmFkaW86ICfXqNeT15nXlScsIHNsZWVwOiAn16nXmdeg15QnLCBs
ZWQ6ICfXoNeV16jXmdeqJyB9Ow0KY29uc3QgVkFMX05BTUUgPSB7DQogIHN0cmVhbTogeyAwOiAn
15vXkdeV15knLCAxOiAn16TXldei15wnIH0sIHJhZGlvOiB7IDA6ICfXm9eR15XXmScsIDE6ICfX
pNeV16LXnCcgfSwgbGVkOiB7IDA6ICfXm9eR15XXmdeUJywgMTogJ9eT15XXnNen16onIH0sDQog
IHNyYzogeyBtaWM6ICfXp9eV15wg15fXmScsIHRvbmU6ICfXmNeV158g16TXoNeZ157XmSAxIGtI
eicsIHNpbGVuY2U6ICfXqden15gnIH0sIHdpZmlfcHM6IHsgbm9uZTogJ9eR15zXmSDXl9eZ16HX
m9eV158nLCBtaW46ICfXl9eZ16HXm9eV158g16fXnCcsIG1heDogJ9eX15nXodeb15XXnyDXntec
15AnIH0sDQogIGJsZV9waHk6IHsgJzFtJzogJzEgTWJwcycsICcybSc6ICcyIE1icHMnIH0sIGNv
ZGVjOiB7IHBjbTE2OiAnUENNIDE2INeR15nXmCcsIHBjbTg6ICdQQ00gOCDXkdeZ15gnLCB1bGF3
OiAnwrUtbGF3JywgYWRwY206ICdBRFBDTScgfQ0KfTsNCmZ1bmN0aW9uIGNmZ1ZhbChrLCB2KSB7
DQogIGlmIChrID09PSAnbGluaycpIHJldHVybiBMSU5LX05BTUVbdl0gfHwgU3RyaW5nKHYpOw0K
ICBpZiAoVkFMX05BTUVba10gJiYgVkFMX05BTUVba11bdl0gIT09IHVuZGVmaW5lZCkgcmV0dXJu
IFZBTF9OQU1FW2tdW3ZdOw0KICBpZiAoayA9PT0gJ3NsZWVwJykgeyBjb25zdCBtID0gU3RyaW5n
KHYpLm1hdGNoKC9eKGxpZ2h0fGRlZXApOihcZCspJC8pOyByZXR1cm4gbSA/IChtWzFdID09PSAn
bGlnaHQnID8gJ9ep15nXoNeUINen15zXlCAnIDogJ9ep15nXoNeUINei157Xlden15QgJykgKyBt
WzJdICsgJyDXqVwnJyA6IHYgPT09ICdub25lJyA/ICfXkdec15kg16nXmdeg15QnIDogU3RyaW5n
KHYpOyB9DQogIGlmIChrID09PSAncmF0ZScpIHJldHVybiAodiAvIDEwMDApICsgJyBrSHonOw0K
ICByZXR1cm4gU3RyaW5nKHYpICsgKENGR19VTklUW2tdID8gJyAnICsgQ0ZHX1VOSVRba10gOiAn
Jyk7DQp9DQpjb25zdCBXQUlUX05BTUUgPSB7IG1pY191c2Jfb246ICfXntee16rXmdefINep15TX
nteZ16fXqNeV16TXldefINeZ15XXpNeZ16Ig15EtVVNCJywgbWljX3VzYl9vZmY6ICfXntee16rX
mdefINep16rXoNeq16cg15DXqiDXlC1VU0InLCBtaWNfbGluazogJ9ee157XqteZ158g16nXlNee
15nXp9eo15XXpNeV158g15nXqteX15HXqCDXnNeT15XXoNeS15wg15HXqNeT15nXlScsIG1pY19n
b25lOiAn157Xnteq15nXnyDXqdeU157Xmden16jXldek15XXnyDXmdeZ16LXnNedINee15QtVVNC
JywgY29uZmlnOiAn157Xnteq15nXnyDXnNeQ15nXqdeV16gg15TXlNeS15PXqNeV16og157XlNee
15nXp9eo15XXpNeV158nIH07DQpjb25zdCBXQUlUX0RPTkUgPSB7IG1pY191c2Jfb246ICfXlNee
15nXp9eo15XXpNeV158g15bXldeU15QnLCBtaWNfdXNiX29mZjogJ9eULVVTQiDXoNeV16rXpycs
IG1pY19saW5rOiAn15TXnteZ16fXqNeV16TXldefINee15fXldeR16gnLCBtaWNfZ29uZTogJ9eU
157Xmden16jXldek15XXnyDXoNei15zXnScsIGNvbmZpZzogJ9eU15TXkteT16jXldeqINeQ15XX
qdeo15UnIH07DQpjb25zdCBNT0RFX05BTUUgPSB7IHBvd2VyOiAn16LXnCDXodek16cg15TXntei
15HXk9eULCDXotedINee15XXk9eT15nXnScsIHVzYjogJ9ee15fXldeR16gg15EtVVNCLCDXkNeV
15PXmdeVINeT16jXmiBVU0InLCByYWRpbzogJ9eo15fXldenINee15TXnteX16nXkSwg157Xk9eR
16gg16LXnSDXlNeT15XXoNeS15wg15HXqNeT15nXlScgfTsNCmNvbnN0IENGRyA9IHsNCiAgbGlu
azogWyd1c2InLCAndWRwJywgJ3RjcCcsICdlc3Bub3cnLCAnYmxlJ10sIHJhdGU6IFs4MDAwLCAx
NjAwMCwgMjIwNTAsIDMyMDAwLCA0NDEwMF0sIGNvZGVjOiBbJ3BjbTE2JywgJ3BjbTgnLCAndWxh
dycsICdhZHBjbSddLA0KICBmcmFtZV9tczogWzEwLCAyMCwgNDAsIDYwXSwgdHhwd3I6IFsyLDMs
NCw1LDYsNyw4LDksMTAsMTEsMTIsMTMsMTQsMTUsMTYsMTcsMTgsMTksMjBdLCBjcHU6IFs4MCwg
MTYwLCAyNDBdLA0KICBnYWluOiBbMCwgMywgNiwgOSwgMTIsIDE1LCAxOCwgMjEsIDI0LCAyNywg
MzBdLCB3aWZpX3BzOiBbJ25vbmUnLCAnbWluJywgJ21heCddLCBjaDogWzEsMiwzLDQsNSw2LDcs
OCw5LDEwLDExLDEyLDEzXSwNCiAgYmxlX3BoeTogWycxbScsICcybSddLCBzdHJlYW06IFswLCAx
XSwgc3JjOiBbJ21pYycsICd0b25lJywgJ3NpbGVuY2UnXSwgcmFkaW86IFswLCAxXSwNCiAgc2xl
ZXA6IFsnbm9uZScsICdsaWdodDo1JywgJ2xpZ2h0OjEwJywgJ2RlZXA6NScsICdkZWVwOjEwJywg
J2RlZXA6MzAnXSwgbGVkOiBbMCwgMV0NCn07DQpjb25zdCBDRkdfVU5JVCA9IHsgcmF0ZTogJ0h6
JywgZnJhbWVfbXM6ICdtcycsIHR4cHdyOiAnZEJtJywgY3B1OiAnTUh6JywgZ2FpbjogJ2RCJywg
Y2g6ICcnIH07DQpjb25zdCBMSU5LX05BTUUgPSB7IHVzYjogJ1VTQicsIHVkcDogJ1dpRmkgVURQ
JywgdGNwOiAnV2lGaSBUQ1AnLCBlc3Bub3c6ICdFU1AtTk9XJywgYmxlOiAnQkxFJyB9Ow0KY29u
c3QgU0lHTkFMX05BTUUgPSB7IHRvbmUxazogJ9eY15XXnyAxIGtIeiDXnteU16jXnten15XXnCcs
IHN3ZWVwOiAn16HXldeV15nXpCAxMDAgSHotOCBrSHonLCBzaWxlbmNlOiAn16nXp9eYJywgY2xp
Y2tzOiAn16fXnNeZ16fXmdedIDEv16lcJycsIHNwZWVjaDogJ9eT15nXkdeV16ggKNeQ16rXlCDX
nteT15HXqCknLCBub25lOiAn15HXnNeZINeQ15XXqiDXnteU157Xl9ep15EnIH07DQpjb25zdCBQ
SEFTRV9OQU1FID0geyBzdGFydDogJ9ee16rXl9eZ15wnLCBjb25maWc6ICfXqdeV15zXlyDXlNeS
15PXqNeV16onLCBzZXR0bGU6ICfXlNeq15nXmdem15HXldeqJywgcmVjb3JkOiAn157Xp9ec15nX
mCcsIGFuYWx5c2U6ICfXnteg16rXlycsIHdhaXQ6ICfXntee16rXmdefINec15onIH07DQpjb25z
dCBTVEFUVVNfTkFNRSA9IHsgZG9uZTogJ9eU16HXqteZ15nXnScsIHN0b3BwZWQ6ICfXoNei16bX
qCcsIHJ1bm5pbmc6ICfXqNelJywgc25hcHNob3Q6ICfXpteZ15zXldedINee16bXkScsIGVycm9y
OiAn16nXkteZ15DXlCcsIGZhaWxlZDogJ9eg15vXqdecJyB9Ow0KY29uc3QgUk9MRV9OQU1FID0g
eyB0eDogJ9ee15nXp9eo15XXpNeV158nLCByeDogJ9eT15XXoNeS15wnIH07DQpjb25zdCBiZENo
aXAgPSAocm9sZSkgPT4gcm9sZSA9PT0gJ3R4JyA/ICc8c3BhbiBjbGFzcz0iYmQgbWljIj7XnteZ
16fXqNeV16TXldefPC9zcGFuPicgOiByb2xlID09PSAncngnID8gJzxzcGFuIGNsYXNzPSJiZCBk
bmciPteT15XXoNeS15w8L3NwYW4+JyA6ICcnOw0KY29uc3QgU0VSSUVTID0gWycjNWI4ZGVmJywg
JyMzZmI2YjAnLCAnI2Q5YTQ0MScsICcjYTA3YmUwJywgJyNjMGM4ZDQnLCAnI2QwODc3MCcsICcj
N2ZiMGQ4JywgJyNiNWE0NmEnXTsNCg0KLyogPT09PT0gaGVscGVycyA9PT09PSAqLw0KY29uc3Qg
JCA9IChpZCkgPT4gZG9jdW1lbnQuZ2V0RWxlbWVudEJ5SWQoaWQpOw0KY29uc3QgZXNjID0gKHMp
ID0+IFN0cmluZyhzID09IG51bGwgPyAnJyA6IHMpLnJlcGxhY2UoL1smPD4iJ10vZywgKGMpID0+
ICh7ICcmJzogJyZhbXA7JywgJzwnOiAnJmx0OycsICc+JzogJyZndDsnLCAnIic6ICcmcXVvdDsn
LCAiJyI6ICcmIzM5OycgfVtjXSkpOw0KY29uc3QgQklESV9SRSA9IC8oWygwLTlBLVphLXrCsMK1
XVswLTlBLVphLXogLiw6Lys9JSgpwrDCteKGkuKIksOXJyItXSpbMC05QS1aYS16JSnCsCstXXxb
MC05QS1aYS16XSkvOw0KZnVuY3Rpb24gYmlkaShzKSB7IHJldHVybiBTdHJpbmcocyA9PSBudWxs
ID8gJycgOiBzKS5zcGxpdChCSURJX1JFKS5tYXAoKHAsIGkpID0+IGkgJSAyID8gJzxiZGk+JyAr
IGVzYyhwKSArICc8L2JkaT4nIDogZXNjKHApKS5qb2luKCcnKTsgfQ0KY29uc3QgaXNOdW0gPSAo
dikgPT4gdHlwZW9mIHYgPT09ICdudW1iZXInICYmIGlzRmluaXRlKHYpOw0KY29uc3QgY2FtZWwg
PSAoaykgPT4gay5yZXBsYWNlKC9fKFthLXpdKS9nLCAobSwgYykgPT4gYy50b1VwcGVyQ2FzZSgp
KTsNCmZ1bmN0aW9uIHBpY2sobywgLi4ua2V5cykgeyBpZiAoIW8pIHJldHVybiB1bmRlZmluZWQ7
IGZvciAoY29uc3QgayBvZiBrZXlzKSB7IGlmIChvW2tdICE9PSB1bmRlZmluZWQgJiYgb1trXSAh
PT0gbnVsbCkgcmV0dXJuIG9ba107IH0gcmV0dXJuIHVuZGVmaW5lZDsgfQ0KZnVuY3Rpb24gdG9h
c3QobXNnLCBiYWQpIHsgY29uc3QgdCA9ICQoJ3RvYXN0Jyk7IHQudGV4dENvbnRlbnQgPSBtc2c7
IHQuY2xhc3NOYW1lID0gYmFkID8gJ2JhZCcgOiAnJzsgdC5zdHlsZS5kaXNwbGF5ID0gJ2Jsb2Nr
JzsgY2xlYXJUaW1lb3V0KHRvYXN0LmgpOyB0b2FzdC5oID0gc2V0VGltZW91dCgoKSA9PiB0LnN0
eWxlLmRpc3BsYXkgPSAnbm9uZScsIGJhZCA/IDYwMDAgOiAzNTAwKTsgfQ0KYXN5bmMgZnVuY3Rp
b24gc2FmZShwLCB3aGF0KSB7IHRyeSB7IHJldHVybiBhd2FpdCBwOyB9IGNhdGNoIChlKSB7IHRv
YXN0KCh3aGF0ID8gd2hhdCArICcg16DXm9ep15w6ICcgOiAnJykgKyBlLm1lc3NhZ2UsIHRydWUp
OyByZXR1cm4gbnVsbDsgfSB9DQovLyBjYXJkIHRleHQ6IHttaWN9L3tkb25nbGV9IC0+IGNvbG91
cmVkIGNoaXBzLCB7dmFsdWV9IC0+IHRoZSBzdGVwIHZhbHVlOyBMYXRpbi9udW1iZXIgcnVucyBp
c29sYXRlZCAoYmlkaSkNCmZ1bmN0aW9uIGd0ZXh0KHMsIHZhbHVlKSB7DQogIHJldHVybiBTdHJp
bmcocyA9PSBudWxsID8gJycgOiBzKS5zcGxpdCgvKFx7bWljXH18XHtkb25nbGVcfXxce3ZhbHVl
XH0pLykubWFwKChwKSA9Pg0KICAgIHAgPT09ICd7bWljfScgPyBiZENoaXAoJ3R4JykgOiBwID09
PSAne2RvbmdsZX0nID8gYmRDaGlwKCdyeCcpIDogcCA9PT0gJ3t2YWx1ZX0nID8gJzxiZGkgY2xh
c3M9Im51bSI+JyArIGVzYyh2YWx1ZSA9PSBudWxsID8gJycgOiB2YWx1ZSkgKyAnPC9iZGk+JyA6
IGJpZGkocCkpLmpvaW4oJycpOw0KfQ0KLy8gaW4tcGFnZSBkaWFsb2cgKG5vIGFsZXJ0L2NvbmZp
cm0vcHJvbXB0KQ0KZnVuY3Rpb24gYXNrKG1zZywgb2tUZXh0LCBjYW5jZWxUZXh0LCBkYW5nZXIp
IHsNCiAgcmV0dXJuIG5ldyBQcm9taXNlKChyZXMpID0+IHsNCiAgICAkKCdkbGdNc2cnKS5pbm5l
ckhUTUwgPSBtc2c7DQogICAgJCgnZGxnQnRucycpLmlubmVySFRNTCA9ICc8YnV0dG9uIGNsYXNz
PSInICsgKGRhbmdlciA/ICdzdG9wYnRuJyA6ICdwcmknKSArICciIGlkPSJkbGdPayIgc3R5bGU9
ImZvbnQtc2l6ZToxNHB4O3BhZGRpbmc6NnB4IDE2cHgiPicgKyBlc2Mob2tUZXh0IHx8ICfXkNeZ
16nXldeoJykgKyAnPC9idXR0b24+PGJ1dHRvbiBpZD0iZGxnTm8iIHN0eWxlPSJmb250LXNpemU6
MTRweDtwYWRkaW5nOjZweCAxNnB4Ij4nICsgZXNjKGNhbmNlbFRleHQgfHwgJ9eR15nXmNeV15wn
KSArICc8L2J1dHRvbj4nOw0KICAgICQoJ2RsZycpLmNsYXNzTGlzdC5hZGQoJ29uJyk7DQogICAg
Y29uc3QgZG9uZSA9ICh2KSA9PiB7ICQoJ2RsZycpLmNsYXNzTGlzdC5yZW1vdmUoJ29uJyk7IGRv
Y3VtZW50LnJlbW92ZUV2ZW50TGlzdGVuZXIoJ2tleWRvd24nLCBrZCk7IHJlcyh2KTsgfTsNCiAg
ICBjb25zdCBrZCA9IChlKSA9PiB7IGlmIChlLmtleSA9PT0gJ0VzY2FwZScpIGRvbmUoZmFsc2Up
OyB9Ow0KICAgIGRvY3VtZW50LmFkZEV2ZW50TGlzdGVuZXIoJ2tleWRvd24nLCBrZCk7DQogICAg
JCgnZGxnT2snKS5vbmNsaWNrID0gKCkgPT4gZG9uZSh0cnVlKTsgJCgnZGxnTm8nKS5vbmNsaWNr
ID0gKCkgPT4gZG9uZShmYWxzZSk7DQogICAgJCgnZGxnTm8nKS5mb2N1cygpOw0KICB9KTsNCn0N
CmZ1bmN0aW9uIGZtdE51bSh2LCBrZXkpIHsNCiAgaWYgKHYgPT09IHVuZGVmaW5lZCB8fCB2ID09
PSBudWxsIHx8IHYgPT09ICcnKSByZXR1cm4gJ+KAlCc7DQogIGlmICh0eXBlb2YgdiA9PT0gJ3N0
cmluZycpIHsgY29uc3QgbiA9IE51bWJlcih2KTsgaWYgKHYudHJpbSgpICE9PSAnJyAmJiBpc0Zp
bml0ZShuKSkgdiA9IG47IGVsc2UgcmV0dXJuIGVzYyh2KTsgfQ0KICBpZiAoIWlzTnVtKHYpKSBy
ZXR1cm4gZXNjKEpTT04uc3RyaW5naWZ5KHYpKTsNCiAgaWYgKGtleSA9PT0gJ2hlYXAnKSByZXR1
cm4gKE1hdGguYWJzKHYpID4gNDA5NiA/IHYgLyAxMDI0IDogdikudG9GaXhlZCgwKTsgLy8gYnl0
ZXMgKFhTVEEgLyB2MC4xIGhvc3QpIG9yIEtCIChIMTMpDQogIGNvbnN0IGEgPSBNYXRoLmFicyh2
KTsNCiAgY29uc3QgZCA9IGEgPj0gMTAwID8gMCA6IGEgPj0gMTAgPyAxIDogYSA+PSAxID8gMiA6
IDM7DQogIHJldHVybiAoK3YudG9GaXhlZChkKSkudG9TdHJpbmcoKS5yZXBsYWNlKCctJywgJ+KI
kicpOw0KfQ0KZnVuY3Rpb24gbWV0cmljVmFsKG1ldHJpY3MsIGtleSkgew0KICBpZiAoIW1ldHJp
Y3MpIHJldHVybiB1bmRlZmluZWQ7DQogIGxldCB2ID0gcGljayhtZXRyaWNzLCBrZXksIGNhbWVs
KGtleSkpOw0KICBpZiAodiA9PT0gdW5kZWZpbmVkKSB7DQogICAgY29uc3QgYWxpYXMgPSB7IHNu
cl9kYjogJ3NucicsIHRoZF9wY3Q6ICd0aGQnLCBsb3NzX3BjdDogJ2xvc3MnLCBmbG9vcl9kYmZz
OiAnZmxvb3InLCBsZXZlbF9kYmZzOiAnbGV2ZWwnLCBwZWFrX2RiZnM6ICdwZWFrJywgdGVtcF9j
OiAndGVtcCcgfTsNCiAgICBpZiAoYWxpYXNba2V5XSkgdiA9IG1ldHJpY3NbYWxpYXNba2V5XV07
DQogICAgaWYgKHYgPT09IHVuZGVmaW5lZCAmJiBrZXkuc3RhcnRzV2l0aCgncnNzaV8nKSAmJiBt
ZXRyaWNzLnJzc2kgJiYgdHlwZW9mIG1ldHJpY3MucnNzaSA9PT0gJ29iamVjdCcpIHYgPSBtZXRy
aWNzLnJzc2lba2V5LnNsaWNlKDUpXTsNCiAgfQ0KICByZXR1cm4gdjsNCn0NCmZ1bmN0aW9uIGZt
dEZyKGZyKSB7DQogIGlmICghZnIpIHJldHVybiAn4oCUJzsNCiAgbGV0IHB0cyA9IFtdOw0KICBp
ZiAoQXJyYXkuaXNBcnJheShmcikpIHB0cyA9IGZyLm1hcCgocCkgPT4gQXJyYXkuaXNBcnJheShw
KSA/IHAgOiBbcGljayhwLCAnaHonLCAnZicsICdmcmVxJyksIHBpY2socCwgJ2RiJywgJ2RCJywg
J3YnKV0pOw0KICBlbHNlIGlmICh0eXBlb2YgZnIgPT09ICdvYmplY3QnKSBwdHMgPSBPYmplY3Qu
a2V5cyhmcikubWFwKChrKSA9PiBbTnVtYmVyKGspLCBmcltrXV0pOw0KICBwdHMgPSBwdHMuZmls
dGVyKChwKSA9PiBwWzBdICE9IG51bGwpLnNvcnQoKGEsIGIpID0+IGFbMF0gLSBiWzBdKTsNCiAg
aWYgKCFwdHMubGVuZ3RoKSByZXR1cm4gJ+KAlCc7DQogIHJldHVybiAnPGRpdiBjbGFzcz0iZnIi
PicgKyBwdHMubWFwKChwKSA9PiAocFswXSA+PSAxMDAwID8gKHBbMF0gLyAxMDAwKSArICdrJyA6
IHBbMF0pICsgJzogJyArIGZtdE51bShOdW1iZXIocFsxXSkpICkuam9pbignIMK3ICcpICsgJzwv
ZGl2Pic7DQp9DQovLyByZXR1cm5zIHBsYWluIHRleHQgKGNhbGxlcnMgZXNjYXBlKTsgbGFiZWwg
SGVicmV3LCB2YWx1ZSBpc29sYXRlZCBieSB0aGUgY2hpcCBtYXJrdXANCmZ1bmN0aW9uIGNmZ0No
aXAoaywgdikgeyByZXR1cm4gKENGR19MQUJFTFtrXSB8fCBrKSArICc6ICcgKyBjZmdWYWwoaywg
dik7IH0NCmZ1bmN0aW9uIGNmZ0NoaXBIdG1sKGssIHYsIGNscykgeyByZXR1cm4gJzxzcGFuIGNs
YXNzPSJjaGlwJyArIChjbHMgPyAnICcgKyBjbHMgOiAnJykgKyAnIj4nICsgZXNjKENGR19MQUJF
TFtrXSB8fCBrKSArICc6IDxiZGk+JyArIGVzYyhjZmdWYWwoaywgdikpICsgJzwvYmRpPjwvc3Bh
bj4nOyB9DQpmdW5jdGlvbiBmbXRUaW1lKHQpIHsNCiAgaWYgKCF0KSByZXR1cm4gJ+KAlCc7DQog
IGNvbnN0IGQgPSBuZXcgRGF0ZSh0KTsgaWYgKGlzTmFOKGQpKSByZXR1cm4gZXNjKHQpOw0KICBj
b25zdCBwID0gKG4pID0+IFN0cmluZyhuKS5wYWRTdGFydCgyLCAnMCcpOw0KICByZXR1cm4gcChk
LmdldERhdGUoKSkgKyAnLicgKyBwKGQuZ2V0TW9udGgoKSArIDEpICsgJyAnICsgcChkLmdldEhv
dXJzKCkpICsgJzonICsgcChkLmdldE1pbnV0ZXMoKSk7DQp9DQoNCi8qID09PT09IG1vZGVsID09
PT09ICovDQpjb25zdCBTID0geyBjYXQ6IHsgc3RhZ2VzOiBbXSwgdGVzdHM6IFtdIH0sIGJ5SWQ6
IHt9LCBzdGF0ZTogbnVsbCwgcnVuczogW10sIGRvbmU6IHt9LCBzZWw6IG51bGwsIHNlbFJ1bjog
e30sIHNjcmVlbjogJ3Rlc3RzJywgb3Blbjoge30sIHVuaXRzOiB7fSwgcmVzT3Blbjoge30sIHNl
dHRpbmdzOiBudWxsIH07DQoNCmZ1bmN0aW9uIG5vcm1SdW5zKHIpIHsNCiAgbGV0IHJ1bnMgPSBB
cnJheS5pc0FycmF5KHIpID8gciA6IChyICYmIChyLnJ1bnMgfHwgci5yZXN1bHRzIHx8IHIuaXRl
bXMpKSB8fCBbXTsNCiAgaWYgKHIgJiYgci5kb25lICYmIHR5cGVvZiByLmRvbmUgPT09ICdvYmpl
Y3QnKSBPYmplY3QuYXNzaWduKFMuZG9uZSwgci5kb25lKTsNCiAgcmV0dXJuIHJ1bnMubWFwKCh4
KSA9PiAoew0KICAgIHJhdzogeCwNCiAgICBpZDogcGljayh4LCAncnVuSWQnLCAnaWQnLCAnZGly
JywgJ3BhdGgnKSwNCiAgICB0ZXN0SWQ6IHBpY2soeCwgJ3Rlc3RJZCcsICd0ZXN0JyksDQogICAg
dGltZTogcGljayh4LCAnc3RhcnRlZCcsICd0aW1lJywgJ3N0YXJ0JywgJ3RzJyksDQogICAgYm9h
cmQ6IHBpY2soeCwgJ2JvYXJkTmljaycsICd0eE5pY2snKSB8fCAoeC5ib2FyZHMgJiYgeC5ib2Fy
ZHMudHggJiYgKHguYm9hcmRzLnR4Lm5pY2sgfHwgeC5ib2FyZHMudHgucG9ydCkpIHx8ICh4LnR4
ICYmIHgudHgubmljaykgfHwgKHR5cGVvZiB4LmJvYXJkID09PSAnc3RyaW5nJyA/IHguYm9hcmQg
OiAnJykgfHwgJycsDQogICAgc3RhdHVzOiBwaWNrKHgsICdzdGF0ZScsICdzdGF0dXMnKSB8fCAn
JywNCiAgICBub3RlczogeC5ub3RlcyB8fCAnJywNCiAgICBzd2VlcEtleTogcGljayh4LCAnc3dl
ZXBLZXknKSB8fCAoeC5zd2VlcCAmJiB4LnN3ZWVwLmtleSkgfHwgKEFycmF5LmlzQXJyYXkoeC5z
dGVwcykgJiYgeC5zdGVwc1swXSAmJiB4LnN0ZXBzWzBdLmtleSkgfHwgbnVsbCwNCiAgICBzdGVw
czogKEFycmF5LmlzQXJyYXkoeC5zdGVwcykgPyB4LnN0ZXBzIDogW10pLm1hcChub3JtU3RlcCkN
CiAgfSkpLnNvcnQoKGEsIGIpID0+IFN0cmluZyhiLnRpbWUgfHwgJycpLmxvY2FsZUNvbXBhcmUo
U3RyaW5nKGEudGltZSB8fCAnJykpKTsNCn0NCmZ1bmN0aW9uIG5vcm1TdGVwKHMsIGkpIHsNCiAg
cmV0dXJuIHsNCiAgICByYXc6IHMsDQogICAgaTogcGljayhzLCAnbicsICdzdGVwJywgJ2luZGV4
JykgPz8gKGkgKyAxKSwNCiAgICBlcnI6IHMuZXJyIHx8ICcnLA0KICAgIHZhbHVlOiBwaWNrKHMs
ICd2YWx1ZScsICdzd2VlcFZhbHVlJywgJ3gnKSwNCiAgICBjZmc6IHMuY2ZnIHx8IHMuY29uZmln
IHx8IHt9LA0KICAgIG1ldHJpY3M6IHMubWV0cmljcyB8fCBzLmF1dG8gfHwge30sDQogICAgZmll
bGRzOiBzLm1hbnVhbCB8fCBzLmZpZWxkcyB8fCB7fSwNCiAgICB3YXY6IHBpY2socywgJ3dhdics
ICdmaWxlJywgJ3dhdkZpbGUnKQ0KICB9Ow0KfQ0KZnVuY3Rpb24gYm9hcmRzKCkgeyByZXR1cm4g
KFMuc3RhdGUgJiYgUy5zdGF0ZS5ib2FyZHMpIHx8IFtdOyB9DQpmdW5jdGlvbiBib2FyZEJ5KHJv
bGUpIHsgcmV0dXJuIGJvYXJkcygpLmZpbmQoKGIpID0+IChiLnJvbGUgfHwgKGIuc3RhICYmIGIu
c3RhLnJvbGUpKSA9PT0gcm9sZSk7IH0NCmZ1bmN0aW9uIHR4SW5mbygpIHsNCiAgY29uc3QgdHgg
PSBib2FyZEJ5KCd0eCcpOyBpZiAodHgpIHJldHVybiB7IGI6IHR4LCBzdGE6IHR4LnN0YSB8fCB7
fSwgdmlhOiAnJyB9Ow0KICBjb25zdCByeCA9IGJvYXJkQnkoJ3J4Jyk7IGNvbnN0IHJzID0gcngg
JiYgcnguc3RhOw0KICBjb25zdCByZWxheWVkID0gKHJ4ICYmIHJ4LnJlbW90ZSkgfHwgKHJzICYm
IChycy50eCB8fCBycy50eFN0YSB8fCBycy5wZWVyU3RhKSk7DQogIGlmIChyZWxheWVkKSByZXR1
cm4geyBiOiBudWxsLCBzdGE6IHJlbGF5ZWQsIHZpYTogJ9eT16jXmiDXlNeT15XXoNeS15wnIH07
DQogIHJldHVybiB7IGI6IG51bGwsIHN0YTogbnVsbCwgdmlhOiAnJyB9Ow0KfQ0KZnVuY3Rpb24g
YWN0aXZlUnVuKCkgeyBjb25zdCByID0gUy5zdGF0ZSAmJiBTLnN0YXRlLnJ1bjsgcmV0dXJuIHIg
JiYgKHIuYWN0aXZlICE9PSBmYWxzZSkgJiYgKCFyLnN0YXRlIHx8IHIuc3RhdGUgPT09ICdydW5u
aW5nJykgJiYgcGljayhyLCAndGVzdElkJywgJ3Rlc3QnKSA/IHIgOiBudWxsOyB9DQoNCi8qID09
PT09IG5hdiA9PT09PSAqLw0KZG9jdW1lbnQucXVlcnlTZWxlY3RvckFsbCgnI3NpZGUgYScpLmZv
ckVhY2goKGEpID0+IGEub25jbGljayA9ICgpID0+IHNob3coYS5kYXRhc2V0LnMpKTsNCmZ1bmN0
aW9uIHNob3cocykgew0KICBTLnNjcmVlbiA9IHM7DQogIGRvY3VtZW50LnF1ZXJ5U2VsZWN0b3JB
bGwoJyNzaWRlIGEnKS5mb3JFYWNoKChhKSA9PiBhLmNsYXNzTGlzdC50b2dnbGUoJ29uJywgYS5k
YXRhc2V0LnMgPT09IHMpKTsNCiAgZG9jdW1lbnQucXVlcnlTZWxlY3RvckFsbCgnLnNjcicpLmZv
ckVhY2goKHgpID0+IHguY2xhc3NMaXN0LnRvZ2dsZSgnb24nLCB4LmlkID09PSAncy0nICsgcykp
Ow0KICBpZiAocyA9PT0gJ3Jlc3VsdHMnKSBsb2FkUmVzdWx0cygpLnRoZW4ocmVuZGVyUmVzdWx0
cyk7DQogIGlmIChzID09PSAnYm9hcmRzJykgcmVuZGVyQm9hcmRzKCk7DQogIGlmIChzID09PSAn
bGl2ZScpIHsgcmVuZGVyTGl2ZUNmZygpOyBkcmF3TGl2ZSgpOyB9DQogIGlmIChzID09PSAnc2V0
dGluZ3MnKSByZW5kZXJTZXR0aW5ncygpOw0KICBpZiAocyA9PT0gJ3Rlc3RzJykgeyByZW5kZXJU
cmVlKCk7IHJlbmRlckRldGFpbCgpOyB9DQogIGxvY2F0aW9uLmhhc2ggPSBzOw0KfQ0KY29uc3Qg
U0NSRUVOUyA9IFsndGVzdHMnLCAnYm9hcmRzJywgJ2xpdmUnLCAncmVzdWx0cycsICdzZXR0aW5n
cyddOw0KDQovKiA9PT09PSBzZXR0aW5ncyBzY3JlZW4gKFU3KSA9PT09PSAqLw0KYXN5bmMgZnVu
Y3Rpb24gbG9hZFNldHRpbmdzKCkgeyBjb25zdCByID0gYXdhaXQgc2FmZShhcGkuc2V0dGluZ3Mo
KSwgJ9eY16LXmdeg16og15TXlNeS15PXqNeV16onKTsgaWYgKHIpIFMuc2V0dGluZ3MgPSB7IGNh
YmxlOiByLmNhYmxlIHx8ICdjdXQnIH07IH0NCmZ1bmN0aW9uIHJlbmRlclNldHRpbmdzKCkgew0K
ICBjb25zdCBjID0gY2FibGUoKTsgY29uc3Qgc3QgPSBTLnN0YXRlIHx8IHt9Ow0KICBsZXQgaCA9
ICc8aDE+15vXkdecINeULVVTQiDXqdecICcgKyBiZENoaXAoJ3R4JykgKyAnPC9oMT48ZGl2IGNs
YXNzPSJtdSBzbSIgc3R5bGU9Im1hcmdpbi1ib3R0b206NnB4Ij7XkNek16nXqCDXnNeU15fXnNeZ
16Mg15HXm9ecINeo15LXoiwg15LXnSDXkdeQ157XpteiINeR15PXmden15QuPC9kaXY+JzsNCiAg
aCArPSAnPGRpdiBjbGFzcz0ib3B0JyArIChjID09PSAnY3V0JyA/ICcgb24nIDogJycpICsgJyIg
ZGF0YS1jYWJsZT0iY3V0Ij48aW5wdXQgdHlwZT0icmFkaW8iIG5hbWU9ImNhYiInICsgKGMgPT09
ICdjdXQnID8gJyBjaGVja2VkJyA6ICcnKSArICc+PGRpdj48Yj7Xl9eq15XXmjwvYj4gKNeR16jX
mdeo16og157Xl9eT15wpPGRpdiBjbGFzcz0ic20iPteb15HXnCDXqdeU15fXldeYINeU15DXk9eV
150gKDUgVikg16nXnNeVINeX16rXldeaOiDXoNeq15XXoNeZ150g16LXldeR16jXmdedLCDXlNeX
16nXntecINee15LXmdeiINeo16cg157XlNeh16TXpy4g15TXm9eR15wg16DXqdeQ16gg157Xl9eV
15HXqCDXm9ecINeU15bXntefINeV15zXkCDXnteg16rXp9eZ150g15vXnNeV150uPC9kaXY+PC9k
aXY+PC9kaXY+JzsNCiAgaCArPSAnPGRpdiBjbGFzcz0ib3B0JyArIChjID09PSAncmVndWxhcicg
PyAnIG9uJyA6ICcnKSArICciIGRhdGEtY2FibGU9InJlZ3VsYXIiPjxpbnB1dCB0eXBlPSJyYWRp
byIgbmFtZT0iY2FiIicgKyAoYyA9PT0gJ3JlZ3VsYXInID8gJyBjaGVja2VkJyA6ICcnKSArICc+
PGRpdj48Yj7XqNeS15nXnDwvYj48ZGl2IGNsYXNzPSJzbSI+15vXkdecIFVTQiDXqNeS15nXnC4g
15TXkNek15zXmden16bXmdeUINeq15LXmdeTINee16rXmSDXnNeX15HXqCDXldee16rXmSDXnNeg
16rXpywg15XXqteW15TXlCDXnNeR15Mg16nXotep15nXqiDXkNeqINeW15QuPC9kaXY+PC9kaXY+
PC9kaXY+JzsNCiAgaCArPSAnPGRpdiBjbGFzcz0icm93IiBzdHlsZT0ibWFyZ2luOjEwcHggMCAy
MnB4Ij48YnV0dG9uIGlkPSJiQ2FibGUiPteU16jXpSDXkdeT15nXp9eqINeb15HXnDwvYnV0dG9u
PjxzcGFuIGNsYXNzPSJtdSBzbSI+157XldeV15PXkCDXqdeU15vXkdecINeU15fXqteV15og15HX
kNee16og157XoteR15nXqCDXoNeq15XXoNeZ150g15HXnNeZIDUgVi48L3NwYW4+PC9kaXY+JzsN
CiAgaWYgKHN0LmRlbW8pIHsNCiAgICBjb25zdCBzbSA9IHNpbVN0YXRlKCk7DQogICAgaCArPSAn
PGgxPteh15nXnteV15zXpteZ15QgKNee16bXkSDXlNeT15LXnteUKTwvaDE+PGRpdiBjbGFzcz0i
bXUgc20iIHN0eWxlPSJtYXJnaW4tYm90dG9tOjhweCI+15DXmdefINec15XXl9eV16og15DXnteZ
16rXmdeZ150uINeU15vXpNeq15XXqNeZ150g157Xk9ee15nXnSDXkNeqINee15Qg16nXlNeZ15PX
mdeZ150g16nXnNeaINei15XXqdeV16ouPC9kaXY+PGRpdiBjbGFzcz0ic2ltIj4nICsNCiAgICAg
ICc8YnV0dG9uIGRhdGEtc2ltPSJ1c2IiIGNsYXNzPSInICsgKHNtLnVzYiA/ICdvbicgOiAnJykg
KyAnIiBzdHlsZT0iZm9udC1zaXplOjEzcHg7cGFkZGluZzo0cHggMTJweCI+VVNCINep15wg15TX
nteZ16fXqNeV16TXldefOiAnICsgKHNtLnVzYiA/ICfXnteX15XXkdeoJyA6ICfXnteg15XXqten
JykgKyAnPC9idXR0b24+JyArDQogICAgICAnPGJ1dHRvbiBkYXRhLXNpbT0ic3VwcGx5IiBjbGFz
cz0iJyArIChzbS5zdXBwbHkgPyAnb24nIDogJycpICsgJyIgc3R5bGU9ImZvbnQtc2l6ZToxM3B4
O3BhZGRpbmc6NHB4IDEycHgiPteh16TXpzogJyArIChzbS5zdXBwbHkgPyAn15PXldec16cnIDog
J9eb15HXldeZJykgKyAnPC9idXR0b24+PC9kaXY+JzsNCiAgfQ0KICAkKCdzZXRQYWQnKS5pbm5l
ckhUTUwgPSBoOw0KICB3aXJlU2ltKCQoJ3NldFBhZCcpKTsNCiAgZG9jdW1lbnQucXVlcnlTZWxl
Y3RvckFsbCgnW2RhdGEtY2FibGVdJykuZm9yRWFjaCgobykgPT4gby5vbmNsaWNrID0gYXN5bmMg
KCkgPT4gew0KICAgIGNvbnN0IHYgPSBvLmRhdGFzZXQuY2FibGU7IGlmICh2ID09PSBjYWJsZSgp
KSByZXR1cm47DQogICAgY29uc3QgciA9IGF3YWl0IHNhZmUoYXBpLnNldFNldHRpbmdzKHsgY2Fi
bGU6IHYgfSksICfXqdee15nXqNeqINeU15TXkteT16jXlCcpOw0KICAgIGlmIChyKSB7IFMuc2V0
dGluZ3MgPSB7IC4uLihTLnNldHRpbmdzIHx8IHt9KSwgY2FibGU6IHIuY2FibGUgfHwgdiB9OyB0
b2FzdCh2ID09PSAnY3V0JyA/ICfXm9eR15wg15fXqteV15o6INec15Ag16bXqNeZ15og15zXl9eR
16gg15XXnNeg16rXpycgOiAn15vXkdecINeo15LXmdecOiDXlNeQ16TXnNeZ16fXpteZ15Qg16rX
kteZ15Mg157XqteZINec15fXkdeoINeV15zXoNeq16cnKTsgfQ0KICAgIHJlbmRlclNldHRpbmdz
KCk7DQogIH0pOw0KICAkKCdiQ2FibGUnKS5vbmNsaWNrID0gKCkgPT4geyBpZiAoIVMuYnlJZFsn
eDAwLWNhYmxlLWNoZWNrJ10pIHsgdG9hc3QoJ9eR15PXmden16og15TXm9eR15wg15zXkCDXoNee
16bXkNeUINeR16jXqdeZ157XqiDXlNeR15PXmden15XXqicsIHRydWUpOyByZXR1cm47IH0gUy5z
ZWwgPSAneDAwLWNhYmxlLWNoZWNrJzsgc2hvdygndGVzdHMnKTsgfTsNCn0NCg0KLyogPT09PT0g
dG9wIGJhciA9PT09PSAqLw0KZnVuY3Rpb24gcmVuZGVyVG9wKCkgew0KICBjb25zdCBzdCA9IFMu
c3RhdGUgfHwge307DQogIGNvbnN0IHQgPSB0eEluZm8oKTsgY29uc3QgcnggPSBib2FyZEJ5KCdy
eCcpOw0KICBjb25zdCB0cyA9IHQuc3RhIHx8IHt9Ow0KICBjb25zdCB0eE9rID0gISEodC5iID8g
dC5iLm9rICE9PSBmYWxzZSA6IHQuc3RhKTsNCiAgY29uc3QgbGsgPSB0cy5saW5rIHx8ICh0cy5j
ZmcgJiYgdHMuY2ZnLmxpbmspOw0KICBjb25zdCB0eFBhcnRzID0gW3QuYiA/IHQuYi5uaWNrIHx8
IHQuYi5wb3J0IDogJycsIHQuYiAmJiB0LmIubmljayA/IHQuYi5wb3J0IDogJycsIGxrID8gKExJ
TktfTkFNRVtsa10gfHwgbGspIDogJycsIGlzTnVtKHRzLnRlbXBDKSA/IGZtdE51bSh0cy50ZW1w
QykgKyAnIMKwQycgOiAnJywgdC52aWFdLmZpbHRlcihCb29sZWFuKTsNCiAgJCgnc3RUeCcpLmlu
bmVySFRNTCA9ICc8c3BhbiBjbGFzcz0iZG90ICcgKyAodHhPayA/ICdvbicgOiAnJykgKyAnIj48
L3NwYW4+JyArIGJkQ2hpcCgndHgnKSArICc8c3Bhbj4nICsgKHR4UGFydHMubGVuZ3RoID8gdHhQ
YXJ0cy5tYXAoKHgpID0+ICc8YmRpPicgKyBlc2MoeCkgKyAnPC9iZGk+Jykuam9pbignIMK3ICcp
IDogJ9ec15Ag16DXqNeQ15QnKSArICc8L3NwYW4+JzsNCiAgY29uc3QgcnMgPSAocnggJiYgcngu
c3RhKSB8fCB7fTsNCiAgJCgnc3RSeCcpLmlubmVySFRNTCA9ICc8c3BhbiBjbGFzcz0iZG90ICcg
KyAocnggJiYgcngub2sgIT09IGZhbHNlID8gJ29uJyA6ICcnKSArICciPjwvc3Bhbj4nICsgYmRD
aGlwKCdyeCcpICsgJzxzcGFuPicgKw0KICAgIChyeCA/IFtyeC5uaWNrIHx8IHJ4LnBvcnQsIHJ4
Lm5pY2sgPyByeC5wb3J0IDogJycsIHJzLnBlZXIgPyAocnMucGVlciA9PT0gJ2Nvbm5lY3RlZCcg
PyAn157Xl9eV15HXqCDXnNee15nXp9eo15XXpNeV158nIDogcnMucGVlciA9PT0gJ3NlYXJjaGlu
ZycgPyAn157Xl9ek16kg157Xmden16jXldek15XXnycgOiAn15HXnNeZINee15nXp9eo15XXpNeV
158nKSA6ICcnXS5maWx0ZXIoQm9vbGVhbikubWFwKCh4KSA9PiAnPGJkaT4nICsgZXNjKHgpICsg
JzwvYmRpPicpLmpvaW4oJyDCtyAnKSA6ICfXnNeQINee15fXldeR16gnKSArICc8L3NwYW4+JzsN
CiAgY29uc3QgbG9zcyA9IGxvc3NQY3QocnMpOw0KICAkKCdzdExpbmsnKS5pbm5lckhUTUwgPSBy
eCAmJiBycy5wZWVyID09PSAnY29ubmVjdGVkJyA/ICfXp9ec15nXmNeUIDxiZGkgY2xhc3M9Im51
bSI+JyArIGZtdE51bShycy5yc3NpKSArICcgZEJtPC9iZGk+IMK3INeQ15XXkdeT158gPGJkaSBj
bGFzcz0ibnVtIj4nICsgZm10TnVtKGxvc3MpICsgJyAlPC9iZGk+IMK3INen16bXkSA8YmRpIGNs
YXNzPSJudW0iPicgKyBmbXROdW0ocnMua2JwcykgKyAnIGticHM8L2JkaT4nIDogJyc7DQogIGxl
dCBkaCA9ICcnOw0KICBpZiAoc3QuZGVtbykgew0KICAgIGNvbnN0IHNtID0gc2ltU3RhdGUoKTsN
CiAgICBkaCA9ICc8c3BhbiBjbGFzcz0ic2ltIj48c3BhbiBjbGFzcz0iYmFkZ2UiPteU15PXktee
15Q8L3NwYW4+PHNwYW4gY2xhc3M9Im11IHhzIj7XodeZ157Xldec16bXmdeUOjwvc3Bhbj48YnV0
dG9uIGRhdGEtc2ltPSJ1c2IiIGNsYXNzPSInICsgKHNtLnVzYiA/ICdvbicgOiAnJykgKyAnIj5V
U0Ig16nXnCDXlNee15nXp9eo15XXpNeV1586ICcgKyAoc20udXNiID8gJ9ee15fXldeR16gnIDog
J9ee16DXldeq16cnKSArICc8L2J1dHRvbj4nICsNCiAgICAgICc8YnV0dG9uIGRhdGEtc2ltPSJz
dXBwbHkiIGNsYXNzPSInICsgKHNtLnN1cHBseSA/ICdvbicgOiAnJykgKyAnIj7Xodek16c6ICcg
KyAoc20uc3VwcGx5ID8gJ9eT15XXnNenJyA6ICfXm9eR15XXmScpICsgJzwvYnV0dG9uPjwvc3Bh
bj4nOw0KICB9DQogIGlmICgkKCdzdERlbW8nKS5pbm5lckhUTUwgIT09IGRoKSB7ICQoJ3N0RGVt
bycpLmlubmVySFRNTCA9IGRoOyB3aXJlU2ltKCQoJ3N0RGVtbycpKTsgfQ0KICAkKCd2ZXInKS50
ZXh0Q29udGVudCA9IHN0LnZlcnNpb24gPyAndicgKyBzdC52ZXJzaW9uIDogJyc7DQp9DQovLyBk
ZW1vIHNpbXVsYXRpb24gc3RhdGU6IGhvc3QgbWF5IHJlcG9ydCBpdCBhcyBzdGF0ZS5zaW0ge3Vz
YixzdXBwbHl9OyBlbHNlIHJlbWVtYmVyIHdoYXQgd2Ugc2VudA0KY29uc3QgU0lNID0geyB1c2I6
IHRydWUsIHN1cHBseTogdHJ1ZSB9Ow0KZnVuY3Rpb24gc2ltU3RhdGUoKSB7IGNvbnN0IHMgPSBT
LnN0YXRlICYmIFMuc3RhdGUuc2ltOyByZXR1cm4gcyAmJiB0eXBlb2YgcyA9PT0gJ29iamVjdCcg
PyB7IHVzYjogISFzLnVzYiwgc3VwcGx5OiAhIXMuc3VwcGx5IH0gOiBTSU07IH0NCmZ1bmN0aW9u
IHdpcmVTaW0ocm9vdCkgew0KICByb290LnF1ZXJ5U2VsZWN0b3JBbGwoJ1tkYXRhLXNpbV0nKS5m
b3JFYWNoKChiKSA9PiBiLm9uY2xpY2sgPSBhc3luYyAoKSA9PiB7DQogICAgY29uc3QgayA9IGIu
ZGF0YXNldC5zaW07IGNvbnN0IG9uID0gIXNpbVN0YXRlKClba107DQogICAgY29uc3QgciA9IGF3
YWl0IHNhZmUoayA9PT0gJ3VzYicgPyBhcGkuZGVtb1VzYihvbikgOiBhcGkuZGVtb1N1cHBseShv
biksICfXodeZ157Xldec16bXmdeUJyk7DQogICAgaWYgKHIpIHsgU0lNW2tdID0gb247IGlmIChT
LnN0YXRlICYmIFMuc3RhdGUuc2ltKSBTLnN0YXRlLnNpbVtrXSA9IG9uOyB0b2FzdChrID09PSAn
dXNiJyA/IChvbiA/ICdVU0Ig16nXnCDXlNee15nXp9eo15XXpNeV158g15fXldeR16ggKNeh15nX
nteV15zXpteZ15QpJyA6ICdVU0Ig16nXnCDXlNee15nXp9eo15XXpNeV158g16DXldeq16cgKNeh
15nXnteV15zXpteZ15QpJykgOiAob24gPyAn15TXodek16cg15TXldeT15zXpyAo16HXmdee15XX
nNem15nXlCknIDogJ9eU16HXpNenINeb15XXkdeUICjXodeZ157Xldec16bXmdeUKScpKTsgfQ0K
ICAgIHBvbGwoKTsNCiAgfSk7DQp9DQpjb25zdCBsb3NzSGlzdCA9IHt9Ow0KZnVuY3Rpb24gbG9z
c1BjdChzdGEpIHsNCiAgaWYgKCFzdGEpIHJldHVybiB1bmRlZmluZWQ7DQogIGlmIChpc051bShz
dGEubG9zc1BjdCkpIHJldHVybiBzdGEubG9zc1BjdDsNCiAgY29uc3QgcnggPSBzdGEucnhQa3Rz
LCBsbyA9IHN0YS5sb3N0UGt0czsgaWYgKCFpc051bShyeCkgfHwgIWlzTnVtKGxvKSkgcmV0dXJu
IHVuZGVmaW5lZDsNCiAgY29uc3QgcHJldiA9IGxvc3NIaXN0LnA7IGxvc3NIaXN0LnAgPSB7IHJ4
LCBsbyB9Ow0KICBpZiAocHJldiAmJiByeCA+PSBwcmV2LnJ4ICYmIGxvID49IHByZXYubG8pIHsg
Y29uc3QgZCA9IChyeCAtIHByZXYucngpICsgKGxvIC0gcHJldi5sbyk7IGlmIChkID4gMCkgeyBs
b3NzSGlzdC52ID0gMTAwICogKGxvIC0gcHJldi5sbykgLyBkOyByZXR1cm4gbG9zc0hpc3Qudjsg
fSByZXR1cm4gbG9zc0hpc3QudjsgfQ0KICByZXR1cm4gcnggKyBsbyA+IDAgPyAxMDAgKiBsbyAv
IChyeCArIGxvKSA6IDA7DQp9DQoNCi8qID09PT09IHRlc3RzIHNjcmVlbiA9PT09PSAqLw0KZnVu
Y3Rpb24gcmVuZGVyVHJlZSgpIHsNCiAgY29uc3QgZWwgPSAkKCd0cmVlJyk7IGxldCBoID0gJyc7
DQogIGNvbnN0IGFyID0gYWN0aXZlUnVuKCk7IGNvbnN0IGFyVGVzdCA9IGFyICYmIHBpY2soYXIs
ICd0ZXN0SWQnLCAndGVzdCcpOw0KICBmb3IgKGNvbnN0IHN0IG9mIFMuY2F0LnN0YWdlcykgew0K
ICAgIGNvbnN0IHRzID0gUy5jYXQudGVzdHMuZmlsdGVyKCh0KSA9PiBTdHJpbmcodC5zdGFnZSkg
PT09IFN0cmluZyhzdC5pZCkpLnNvcnQoKGEsIGIpID0+IChhLm5lZWRzX2dlYXIgPyAxIDogMCkg
LSAoYi5uZWVkc19nZWFyID8gMSA6IDApKTsNCiAgICBjb25zdCBkbiA9IHRzLmZpbHRlcigodCkg
PT4gUy5kb25lW3QuaWRdKS5sZW5ndGg7DQogICAgY29uc3Qgb3BlbiA9IFMub3BlbltzdC5pZF0g
IT09IHVuZGVmaW5lZCA/IFMub3BlbltzdC5pZF0gOiAodHMuc29tZSgodCkgPT4gdC5pZCA9PT0g
Uy5zZWwgfHwgdC5pZCA9PT0gYXJUZXN0KSk7DQogICAgaCArPSAnPGRpdiBjbGFzcz0ic3RnIj48
ZGl2IGNsYXNzPSJoIiBkYXRhLXN0PSInICsgZXNjKHN0LmlkKSArICciPicgKyAob3BlbiA/ICfi
lr4nIDogJ+KWuCcpICsgJyA8Yj4nICsgZXNjKHN0Lm5hbWUpICsgJzwvYj4gPHNwYW4gY2xhc3M9
Im51bSB4cyI+JyArIGRuICsgJy8nICsgdHMubGVuZ3RoICsgJzwvc3Bhbj48L2Rpdj4nOw0KICAg
IGlmIChvcGVuKSBmb3IgKGNvbnN0IHQgb2YgdHMpIHsNCiAgICAgIGggKz0gJzxkaXYgY2xhc3M9
InRpJyArIChTLnNlbCA9PT0gdC5pZCA/ICcgb24nIDogJycpICsgJyIgZGF0YS10PSInICsgZXNj
KHQuaWQpICsgJyI+PHNwYW4gY2xhc3M9ImNrIj4nICsgKFMuZG9uZVt0LmlkXSA/ICfinJMnIDog
JycpICsgJzwvc3Bhbj48c3Bhbj4nICsgYmlkaSh0LnRpdGxlKSArIChhclRlc3QgPT09IHQuaWQg
PyAnIDxzcGFuIGNsYXNzPSJtdSI+wrcg16jXpTwvc3Bhbj4nIDogJycpICsgKHQubmVlZHNfZ2Vh
ciA/ICcgPHNwYW4gY2xhc3M9Im11IHhzIiB0aXRsZT0iJyArIGVzYyh0Lm5lZWRzX2dlYXIpICsg
JyI+wrcg15PXldeo16kg16bXmdeV15M8L3NwYW4+JyA6ICcnKSArICc8L3NwYW4+PC9kaXY+JzsN
CiAgICB9DQogICAgaCArPSAnPC9kaXY+JzsNCiAgfQ0KICBlbC5pbm5lckhUTUwgPSBoOw0KICBl
bC5xdWVyeVNlbGVjdG9yQWxsKCcuaCcpLmZvckVhY2goKHgpID0+IHgub25jbGljayA9ICgpID0+
IHsgY29uc3QgaWQgPSB4LmRhdGFzZXQuc3Q7IGNvbnN0IHRzID0gUy5jYXQudGVzdHMuZmlsdGVy
KCh0KSA9PiBTdHJpbmcodC5zdGFnZSkgPT09IGlkKTsgY29uc3QgY3VyID0gUy5vcGVuW2lkXSAh
PT0gdW5kZWZpbmVkID8gUy5vcGVuW2lkXSA6IHRzLnNvbWUoKHQpID0+IHQuaWQgPT09IFMuc2Vs
KTsgUy5vcGVuW2lkXSA9ICFjdXI7IHJlbmRlclRyZWUoKTsgfSk7DQogIGVsLnF1ZXJ5U2VsZWN0
b3JBbGwoJy50aScpLmZvckVhY2goKHgpID0+IHgub25jbGljayA9ICgpID0+IHsgUy5zZWwgPSB4
LmRhdGFzZXQudDsgcmVuZGVyVHJlZSgpOyByZW5kZXJEZXRhaWwoKTsgfSk7DQp9DQpmdW5jdGlv
biBydW5zRm9yKHRlc3RJZCkgeyByZXR1cm4gUy5ydW5zLmZpbHRlcigocikgPT4gci50ZXN0SWQg
PT09IHRlc3RJZCk7IH0NCmZ1bmN0aW9uIHN0ZXBDb2xLZXkodCwgcnVuKSB7IHJldHVybiAodC5z
d2VlcCAmJiB0LnN3ZWVwLmtleSkgfHwgKHJ1biAmJiBydW4uc3dlZXBLZXkpIHx8IG51bGw7IH0N
CmZ1bmN0aW9uIGNhYmxlKCkgeyByZXR1cm4gKFMuc2V0dGluZ3MgJiYgUy5zZXR0aW5ncy5jYWJs
ZSkgfHwgKFMuc3RhdGUgJiYgUy5zdGF0ZS5zZXR0aW5ncyAmJiBTLnN0YXRlLnNldHRpbmdzLmNh
YmxlKSB8fCAnY3V0JzsgfQ0KLy8gVUktc2lkZSBwcmVmbGlnaHQsIG1pcnJvcnMgdGhlIGhvc3Qn
cyAoc3BlYyAiQmVmb3JlIHRoZSBydW4iKTsgdGhlIGhvc3Qgc3RpbGwgaGFzIHRoZSBmaW5hbCB3
b3JkDQpmdW5jdGlvbiBydW5CbG9jayh0KSB7DQogIGNvbnN0IGFyID0gYWN0aXZlUnVuKCk7IGlm
IChhcikgcmV0dXJuIHBpY2soYXIsICd0ZXN0SWQnLCAndGVzdCcpID09PSB0LmlkID8gJycgOiAn
15HXk9eZ16fXlCDXkNeX16jXqiDXqNem15Qg16LXm9ep15nXlS4nOw0KICBjb25zdCByeCA9IGJv
YXJkQnkoJ3J4Jyk7IGNvbnN0IHN0ID0gUy5zdGF0ZSB8fCB7fTsNCiAgaWYgKCFTLnN0YXRlKSBy
ZXR1cm4gJ9eQ15nXnyDXl9eZ15HXldeoINec16rXldeb16DXlC4nOw0KICBpZiAoIXJ4KSByZXR1
cm4gJ9eU15PXldeg15LXnCDXnNeQINee15fXldeR16guINeX15HXqCDXkNeV16rXlSDXkS1VU0Ig
KNec16nXldeg15nXqiAi15zXldeX15XXqiDXldem16jXmdeR15QiKS4nOw0KICBjb25zdCBmdyA9
IHJ4LmZ3IHx8IChyeC5zdGEgJiYgcnguc3RhLmZ3KTsgaWYgKHN0LmZ3RXhwZWN0ZWQgJiYgZncg
JiYgZncgIT09IHN0LmZ3RXhwZWN0ZWQpIHJldHVybiAn15LXqNeh16og15TXqteV15vXoNeUINeR
15PXldeg15LXnCDXmdep16DXlC4g16bXqNeV15Eg15DXldeq15Ug157Xl9eT16kuJzsNCiAgY29u
c3QgbW9kZSA9IHQubW9kZSB8fCAncmFkaW8nOyBjb25zdCB0eCA9IGJvYXJkQnkoJ3R4Jyk7DQog
IGlmICh0LmlkICE9PSAneDAwLWNhYmxlLWNoZWNrJyAmJiAobW9kZSA9PT0gJ3VzYicgfHwgKG1v
ZGUgPT09ICdwb3dlcicgJiYgY2FibGUoKSA9PT0gJ2N1dCcpKSAmJiAhdHgpIHJldHVybiAn15TX
nteZ16fXqNeV16TXldefINec15Ag16DXqNeQ15Qg15EtVVNCLiDXlNeT15zXpyDXkNeqINeU16HX
pNenINeV15HXk9eV16cg16nXlNeb15HXnCDXnteX15XXkdeoLic7DQogIGlmIChtb2RlID09PSAn
cmFkaW8nICYmICEodC5wcmVwIHx8IFtdKS5zb21lKChjKSA9PiBjLndhaXQgPT09ICdtaWNfbGlu
aycpICYmICEocnguc3RhICYmIHJ4LnN0YS5wZWVyID09PSAnY29ubmVjdGVkJykpIHJldHVybiAn
15TXnteZ16fXqNeV16TXldefINec15Ag157Xl9eV15HXqCDXnNeT15XXoNeS15wg15HXqNeT15nX
lS4nOw0KICByZXR1cm4gJyc7DQp9DQpmdW5jdGlvbiBzdGVwVmFsdWVUZXh0KHQsIGcpIHsNCiAg
aWYgKGcudmFsdWUgPT09IHVuZGVmaW5lZCB8fCBnLnZhbHVlID09PSBudWxsIHx8IGcudmFsdWUg
PT09ICcnKSByZXR1cm4gJyc7DQogIGNvbnN0IGsgPSB0LnN3ZWVwICYmIHQuc3dlZXAua2V5OyBy
ZXR1cm4gayA/IGNmZ1ZhbChrLCBnLnZhbHVlKSA6IFN0cmluZyhnLnZhbHVlKSArICh0Lm1hbnVh
bF9zd2VlcCAmJiBNQU5VQUxbdC5tYW51YWxfc3dlZXAuZmllbGRdICYmIE1BTlVBTFt0Lm1hbnVh
bF9zd2VlcC5maWVsZF1bMV0gIT09ICfXmNen16HXmCcgPyAnICcgKyBNQU5VQUxbdC5tYW51YWxf
c3dlZXAuZmllbGRdWzFdIDogJycpOw0KfQ0KZnVuY3Rpb24gZ3VpZGVLZXkoYXIpIHsgY29uc3Qg
ZyA9IGFyICYmIGFyLmd1aWRlOyByZXR1cm4gZyA/IEpTT04uc3RyaW5naWZ5KFtwaWNrKGFyLCAn
aWQnLCAncnVuSWQnKSwgZy5jYXJkLCBnLmtpbmQsIGcud2FpdCwgZy50ZXh0LCBnLmVyciwgZy5z
dGVwLCBnLnJvdW5kXSkgOiAnJzsgfQ0KY29uc3QgRyA9IHsga2V5OiAnJywgcHJldjogbnVsbCwg
b2tVbnRpbDogMCwgb2tUZXh0OiAnJyB9Ow0KDQpmdW5jdGlvbiByZW5kZXJEZXRhaWwoKSB7DQog
IGNvbnN0IHQgPSBTLmJ5SWRbUy5zZWxdOyBjb25zdCBlbCA9ICQoJ2RldCcpOw0KICBpZiAoIXQp
IHsgZWwuaW5uZXJIVE1MID0gJzxkaXYgY2xhc3M9ImVtcHR5Ij7XkdeX16gg15HXk9eZ16fXlCDX
nteU16jXqdeZ157XlC48L2Rpdj4nOyByZXR1cm47IH0NCiAgY29uc3QgYXIgPSBhY3RpdmVSdW4o
KTsgY29uc3QgcnVubmluZyA9IGFyICYmIHBpY2soYXIsICd0ZXN0SWQnLCAndGVzdCcpID09PSB0
LmlkOw0KICBjb25zdCBydW5zID0gcnVuc0Zvcih0LmlkKTsNCiAgbGV0IHJ1biA9IG51bGw7DQog
IGlmIChydW5uaW5nKSBydW4gPSBydW5zLmZpbmQoKHIpID0+IFN0cmluZyhyLmlkKSA9PT0gU3Ry
aW5nKHBpY2soYXIsICdpZCcsICdydW5JZCcpKSkgfHwgbnVsbDsNCiAgZWxzZSB7IGNvbnN0IHdh
bnQgPSBTLnNlbFJ1blt0LmlkXTsgcnVuID0gcnVucy5maW5kKChyKSA9PiByLmlkID09PSB3YW50
KSB8fCBydW5zWzBdIHx8IG51bGw7IH0NCiAgbGV0IGggPSAnPGRpdiBjbGFzcz0iZ2NhcmQiIGlk
PSJnY2FyZCI+JyArIChydW5uaW5nID8gZ3VpZGVIdG1sKHQsIGFyKSA6IGJlZm9yZUh0bWwodCkp
ICsgJzwvZGl2Pic7DQogIC8vIGJlbG93IHRoZSBjYXJkOiBwYXN0IHJ1bnMgKyBjb2xsYXBzZWQg
cmVzdWx0cyArIGRvbmUgbWFyaw0KICBoICs9ICc8ZGl2IGNsYXNzPSJiZWxvdyByb3cgc20iPic7
DQogIGlmICghcnVubmluZyAmJiBydW5zLmxlbmd0aCkgaCArPSAnPHNwYW4gY2xhc3M9Im11Ij7X
qNeZ16bXlDo8L3NwYW4+PHNlbGVjdCBpZD0icnVuU2VsIj4nICsgcnVucy5tYXAoKHIpID0+ICc8
b3B0aW9uIHZhbHVlPSInICsgZXNjKHIuaWQpICsgJyInICsgKHJ1biAmJiByLmlkID09PSBydW4u
aWQgPyAnIHNlbGVjdGVkJyA6ICcnKSArICc+JyArIGVzYyhmbXRUaW1lKHIudGltZSkpICsgKHIu
Ym9hcmQgPyAnIMK3ICcgKyBlc2Moci5ib2FyZCkgOiAnJykgKyAnIMK3ICcgKyByLnN0ZXBzLmxl
bmd0aCArICcg16bXoteT15nXnScgKyAoci5zdGF0dXMgJiYgci5zdGF0dXMgIT09ICdkb25lJyA/
ICcgwrcgJyArIGVzYyhTVEFUVVNfTkFNRVtyLnN0YXR1c10gfHwgci5zdGF0dXMpIDogJycpICsg
Jzwvb3B0aW9uPicpLmpvaW4oJycpICsgJzwvc2VsZWN0Pic7DQogIGggKz0gJzxzcGFuIHN0eWxl
PSJmbGV4OjEiPjwvc3Bhbj48bGFiZWwgY2xhc3M9InJvdyI+PGlucHV0IHR5cGU9ImNoZWNrYm94
IiBpZD0iY0RvbmUiJyArIChTLmRvbmVbdC5pZF0gPyAnIGNoZWNrZWQnIDogJycpICsgJz4g16HX
ntefINeb15HXldem16I8L2xhYmVsPjwvZGl2Pic7DQogIGlmIChydW4pIHsNCiAgICBjb25zdCBv
cGVuID0gUy5yZXNPcGVuW3QuaWRdID8gJyBvcGVuJyA6ICcnOw0KICAgIGggKz0gJzxkZXRhaWxz
IGNsYXNzPSJyZXMiIGlkPSJyZXNEZXQiJyArIG9wZW4gKyAnPjxzdW1tYXJ5Pteq15XXpteQ15XX
qiDXlNeR15PXmden15QgPHNwYW4gY2xhc3M9Im51bSI+KCcgKyBydW4uc3RlcHMubGVuZ3RoICsg
Jyk8L3NwYW4+PC9zdW1tYXJ5Pic7DQogICAgaCArPSBydW4uc3RlcHMubGVuZ3RoID8gc3RlcFRh
YmxlKHQsIHJ1bikgOiAnPGRpdiBjbGFzcz0iZW1wdHkiPtei15XXkyDXkNeZ158g16bXoteT15nX
nS48L2Rpdj4nOw0KICAgIGggKz0gJzxkaXYgc3R5bGU9Im1hcmdpbi10b3A6MTBweCI+PGRpdiBj
bGFzcz0ibXUgc20iPteU16LXqNeV16og15zXqNeZ16bXlDwvZGl2Pjx0ZXh0YXJlYSBpZD0icnVu
Tm90ZXMiIHJvd3M9IjIiIHN0eWxlPSJ3aWR0aDoxMDAlIj4nICsgZXNjKHJ1bi5ub3RlcykgKyAn
PC90ZXh0YXJlYT48L2Rpdj48L2RldGFpbHM+JzsNCiAgfQ0KICBlbC5pbm5lckhUTUwgPSBoOw0K
ICB3aXJlR3VpZGUodCwgYXIsIHJ1bm5pbmcpOw0KICBjb25zdCBycyA9ICQoJ3J1blNlbCcpOyBp
ZiAocnMpIHJzLm9uY2hhbmdlID0gKCkgPT4geyBTLnNlbFJ1blt0LmlkXSA9IHJzLnZhbHVlOyBy
ZW5kZXJEZXRhaWwoKTsgfTsNCiAgY29uc3QgcmQgPSAkKCdyZXNEZXQnKTsgaWYgKHJkKSByZC5v
bnRvZ2dsZSA9ICgpID0+IHsgUy5yZXNPcGVuW3QuaWRdID0gcmQub3BlbjsgfTsNCiAgJCgnY0Rv
bmUnKS5vbmNoYW5nZSA9IGFzeW5jIChlKSA9PiB7IGNvbnN0IHYgPSBlLnRhcmdldC5jaGVja2Vk
OyBjb25zdCByID0gYXdhaXQgc2FmZShhcGkuZG9uZSh0LmlkLCB2KSwgJ9eh15nXnteV158nKTsg
aWYgKHIpIHsgUy5kb25lW3QuaWRdID0gdjsgcmVuZGVyVHJlZSgpOyB9IGVsc2UgZS50YXJnZXQu
Y2hlY2tlZCA9ICF2OyB9Ow0KICBjb25zdCBybiA9ICQoJ3J1bk5vdGVzJyk7IGlmIChybikgcm4u
b25jaGFuZ2UgPSBhc3luYyAoKSA9PiB7IGNvbnN0IHIgPSBhd2FpdCBzYWZlKGFwaS5zdGVwKHJ1
bi5pZCwgMCwgeyBub3Rlczogcm4udmFsdWUgfSksICfXqdee15nXqNeqINeU16LXqNeV16onKTsg
aWYgKHIpIHsgcnVuLm5vdGVzID0gcm4udmFsdWU7IHRvYXN0KCfXlNeU16LXqNeV16og16DXqdee
16jXlScpOyB9IH07DQogIHdpcmVTdGVwVGFibGUoZWwsIHQsIHJ1bik7DQp9DQpmdW5jdGlvbiBi
ZWZvcmVIdG1sKHQpIHsNCiAgbGV0IGggPSAnPGRpdiBjbGFzcz0iZ2hlYWQiPjxoMT4nICsgYmlk
aSh0LnRpdGxlKSArICc8L2gxPjxzcGFuIGNsYXNzPSJtdSB4cyBsdHIiPicgKyBlc2ModC5pZCkg
KyAnPC9zcGFuPjwvZGl2Pic7DQogIGggKz0gJzxkaXYgY2xhc3M9IndoeSIgc3R5bGU9ImZvbnQt
c2l6ZToxNHB4Ij4nICsgZ3RleHQodC53aHkpICsgJzwvZGl2Pic7DQogIGggKz0gJzxkbCBjbGFz
cz0iZ3NlYyI+JzsNCiAgaWYgKHQubmVlZHNfZ2VhcikgaCArPSAnPGR0PteT15XXqNepINem15nX
ldeTPC9kdD48ZGQgY2xhc3M9Indhcm4iPicgKyBiaWRpKHQubmVlZHNfZ2VhcikgKyAnICjXoteV
15Mg15DXmdefINec15ouINeQ16TXqdeoINec15PXnNeSINei15wg15TXkdeT15nXp9eUINeU15bX
lSk8L2RkPic7DQogIGlmICh0LmdlYXIgJiYgdC5nZWFyLmxlbmd0aCkgaCArPSAnPGR0Ptei15wg
15TXqdeV15zXl9efPC9kdD48ZGQgY2xhc3M9ImdlYXIiPicgKyB0LmdlYXIubWFwKChnKSA9PiAn
PHNwYW4+JyArIGJpZGkoZykgKyAnPC9zcGFuPicpLmpvaW4oJycpICsgJzwvZGQ+JzsNCiAgaWYg
KHQubW9kZSkgaCArPSAnPGR0PteQ15nXpNeUICcgKyBiZENoaXAoJ3R4JykgKyAnPC9kdD48ZGQ+
JyArIGVzYyhNT0RFX05BTUVbdC5tb2RlXSB8fCB0Lm1vZGUpICsgKHQubW9kZSA9PT0gJ3Bvd2Vy
JyA/ICcgwrcg15vXkdecIDxiPicgKyAoY2FibGUoKSA9PT0gJ2N1dCcgPyAn15fXqteV15onIDog
J9eo15LXmdecJykgKyAnPC9iPicgOiAnJykgKyAnPC9kZD4nOw0KICBjb25zdCBwcyA9IE9iamVj
dC5rZXlzKHQucGFyYW1zIHx8IHt9KTsNCiAgaWYgKHBzLmxlbmd0aCkgaCArPSAnPGR0PteU157X
l9ep15Eg157XkteT15nXqDwvZHQ+PGRkIGNsYXNzPSJjaGlwcyIgc3R5bGU9Im1hcmdpbjowIj4n
ICsgcHMubWFwKChrKSA9PiBjZmdDaGlwSHRtbChrLCB0LnBhcmFtc1trXSkpLmpvaW4oJycpICsg
JzwvZGQ+JzsNCiAgaWYgKHQuc3dlZXApIGggKz0gJzxkdD7Xntep16DXlCDXkdeb15wg16bXoteT
PC9kdD48ZGQ+PHNwYW4gY2xhc3M9ImNoaXAgc3ciPicgKyBlc2MoQ0ZHX0xBQkVMW3Quc3dlZXAu
a2V5XSB8fCB0LnN3ZWVwLmtleSkgKyAnOiA8YmRpPicgKyBlc2ModC5zd2VlcC52YWx1ZXMubWFw
KCh2KSA9PiBjZmdWYWwodC5zd2VlcC5rZXksIHYpKS5qb2luKCcg4oaSICcpKSArICc8L2JkaT48
L3NwYW4+PC9kZD4nOw0KICBpZiAodC5tYW51YWxfc3dlZXApIGggKz0gJzxkdD7XkNeq15Qg157X
qdeg15Q8L2R0PjxkZD48c3BhbiBjbGFzcz0iY2hpcCBzdyI+JyArIGVzYygoTUFOVUFMW3QubWFu
dWFsX3N3ZWVwLmZpZWxkXSB8fCBbdC5tYW51YWxfc3dlZXAuZmllbGRdKVswXSkgKyAnOiA8YmRp
PicgKyBlc2ModC5tYW51YWxfc3dlZXAudmFsdWVzLmpvaW4oJyDCtyAnKSkgKyAnPC9iZGk+PC9z
cGFuPjwvZGQ+JzsNCiAgaWYgKHQucmVwZWF0ID4gMSkgaCArPSAnPGR0PteX15bXqNeV16o8L2R0
PjxkZD7Xm9ecINeU16bXoteT15nXnSA8YmRpIGNsYXNzPSJudW0iPicgKyB0LnJlcGVhdCArICc8
L2JkaT4g16TXotee15nXnTwvZGQ+JzsNCiAgY29uc3Qgb3V0cyA9ICh0Lm1hbnVhbCB8fCBbXSku
ZmlsdGVyKChtKSA9PiBtICE9PSAnbm90ZXMnKS5tYXAoKG0pID0+IChNQU5VQUxbbV0gfHwgW21d
KVswXSArICcgKNeQ16rXlCDXqNeV16nXnSknKS5jb25jYXQoKHQubWV0cmljcyB8fCBbXSkubWFw
KChtKSA9PiAoTUVUUklDU1ttXSB8fCBbbV0pWzBdKSk7DQogIGlmIChvdXRzLmxlbmd0aCkgaCAr
PSAnPGR0Ptee15Qg15nXldem15A8L2R0PjxkZD4nICsgb3V0cy5tYXAoKHgpID0+IGJpZGkoeCkp
LmpvaW4oJyDCtyAnKSArICc8L2RkPic7DQogIGggKz0gJzwvZGw+JzsNCiAgaWYgKHQuc2V0dXAg
JiYgdC5zZXR1cC5sZW5ndGgpIGggKz0gJzxkZXRhaWxzIHN0eWxlPSJtYXJnaW46LThweCAwIDE0
cHgiPjxzdW1tYXJ5IGNsYXNzPSJtdSBzbSI+15TXodeR16gg157XnNeQPC9zdW1tYXJ5PjxvbCBj
bGFzcz0ic2V0dXAiPicgKyB0LnNldHVwLm1hcCgocykgPT4gJzxsaT4nICsgZ3RleHQocykgKyAn
PC9saT4nKS5qb2luKCcnKSArICc8L29sPjwvZGV0YWlscz4nOw0KICBjb25zdCB3aHkgPSBydW5C
bG9jayh0KTsNCiAgaCArPSAnPGRpdiBjbGFzcz0iZ2FjdCI+PGJ1dHRvbiBjbGFzcz0icHJpIGdi
aWciIGlkPSJiUnVuIicgKyAod2h5ID8gJyBkaXNhYmxlZCcgOiAnJykgKyAnPteU16rXl9ecPC9i
dXR0b24+JyArICh3aHkgPyAnPHNwYW4gY2xhc3M9InJlYXNvbiI+JyArIGd0ZXh0KHdoeSkgKyAn
PC9zcGFuPicgOiAnPHNwYW4gY2xhc3M9Im11IHNtIj4nICsgKCh0LnByZXAgfHwgW10pLmxlbmd0
aCA/ICfXlNeQ16TXnNeZ16fXpteZ15Qg16rXkteZ15Mg15zXmiDXnteUINec16LXqdeV16osINem
16LXkyDXkNeX16jXmSDXptei15MuJyA6ICcnKSArICc8L3NwYW4+JykgKyAnPC9kaXY+JzsNCiAg
cmV0dXJuIGg7DQp9DQpmdW5jdGlvbiBndWlkZUh0bWwodCwgYXIpIHsNCiAgY29uc3QgZyA9IGFy
Lmd1aWRlIHx8IHt9Ow0KICBsZXQgaCA9ICc8ZGl2IGNsYXNzPSJnaGVhZCI+PGgxPicgKyBiaWRp
KHQudGl0bGUpICsgJzwvaDE+PGJ1dHRvbiBjbGFzcz0ic3RvcGJ0biIgaWQ9ImJTdG9wIj7Xotem
15XXqCDXkdeT15nXp9eUPC9idXR0b24+PC9kaXY+JzsNCiAgY29uc3QgcGFydHMgPSBbXTsNCiAg
aWYgKGlzTnVtKGcuc3RlcCkgJiYgZy5zdGVwID4gMCkgcGFydHMucHVzaCgn16bXoteTIDxiZGkg
Y2xhc3M9Im51bSI+JyArIGcuc3RlcCArICc8L2JkaT4g157XqteV15ogPGJkaSBjbGFzcz0ibnVt
Ij4nICsgKGcuc3RlcHMgfHwgJz8nKSArICc8L2JkaT4nKTsNCiAgZWxzZSBwYXJ0cy5wdXNoKCfX
lNeb16DXlCcpOw0KICBpZiAoaXNOdW0oZy5yb3VuZHMpICYmIGcucm91bmRzID4gMSkgcGFydHMu
cHVzaCgn16HXkdeRIDxiZGkgY2xhc3M9Im51bSI+JyArIChnLnJvdW5kIHx8IDEpICsgJzwvYmRp
PiDXnteq15XXmiA8YmRpIGNsYXNzPSJudW0iPicgKyBnLnJvdW5kcyArICc8L2JkaT4nKTsNCiAg
Y29uc3QgdnQgPSBzdGVwVmFsdWVUZXh0KHQsIGcpOyBpZiAodnQgJiYgZy5zdGVwID4gMCkgcGFy
dHMucHVzaCgn16LXqNeaIDxiZGkgY2xhc3M9Im51bSI+JyArIGVzYyh2dCkgKyAnPC9iZGk+Jyk7
DQogIGggKz0gJzxkaXYgY2xhc3M9Imdwcm9nIj4nICsgcGFydHMuam9pbignPHNwYW4gY2xhc3M9
InNlcCI+wrc8L3NwYW4+JykgKyAnPC9kaXY+JzsNCiAgY29uc3QgcGN0ID0gaXNOdW0oZy5jYXJk
KSAmJiBpc051bShnLm9mKSAmJiBnLm9mID4gMCA/IE1hdGgubWluKDEwMCwgMTAwICogKGcuY2Fy
ZCAtIDEpIC8gZy5vZikgOiAwOw0KICBoICs9ICc8ZGl2IGNsYXNzPSJnYmFyIj48aSBzdHlsZT0i
d2lkdGg6JyArIHBjdC50b0ZpeGVkKDApICsgJyUiPjwvaT48L2Rpdj4nOw0KICBpZiAoIWFyLmd1
aWRlKSB7IC8vIGhvc3Qgd2l0aG91dCBndWlkZSAodjAuMSkgb3IgYmV0d2VlbiBjYXJkcw0KICAg
IGggKz0gJzxkaXYgY2xhc3M9Imd3YWl0Ij48c3BhbiBjbGFzcz0ic3BpbiI+PC9zcGFuPicgKyBl
c2MoUEhBU0VfTkFNRVthci5waGFzZV0gfHwgJ9ei15XXkdeT4oCmJykgKyAnPC9kaXY+JzsNCiAg
ICByZXR1cm4gaDsNCiAgfQ0KICBpZiAoRy5va1VudGlsID4gRGF0ZS5ub3coKSkgeyAvLyDinJMg
Zm9yIHRoZSBhdXRvIHdhaXQgdGhhdCBqdXN0IGhhcHBlbmVkDQogICAgaCArPSAnPGRpdiBjbGFz
cz0iZ3RleHQgc20iIHN0eWxlPSJvcGFjaXR5Oi42Ij4nICsgZ3RleHQoRy5va1ByZXZUZXh0LCBn
LnZhbHVlKSArICc8L2Rpdj48ZGl2IGNsYXNzPSJnd2FpdCI+PHNwYW4gY2xhc3M9Im9rbWFyayI+
4pyTPC9zcGFuPjxzcGFuPicgKyBlc2MoRy5va1RleHQpICsgJzwvc3Bhbj48L2Rpdj4nOw0KICAg
IHJldHVybiBoOw0KICB9DQogIGNvbnN0IGJpZyA9IChnLmtpbmQgPT09ICdpbnB1dCcgfHwgZy5r
aW5kID09PSAnZXJyb3InKSA/ICcgc20nIDogJyc7DQogIGlmIChnLmtpbmQgPT09ICdlcnJvcicp
IGggKz0gJzxkaXYgY2xhc3M9ImdlcnIiPicgKyBndGV4dChnLmVyciB8fCAn157XqdeU15Ug15TX
qdeq15HXqScpICsgJzwvZGl2Pic7DQogIGggKz0gJzxkaXYgY2xhc3M9Imd0ZXh0JyArIGJpZyAr
ICciPicgKyBndGV4dChnLnRleHQsIGcudmFsdWUpICsgJzwvZGl2Pic7DQogIGlmIChnLmtpbmQg
PT09ICduZXh0JykgaCArPSAnPGRpdiBjbGFzcz0iZ2FjdCI+PGJ1dHRvbiBjbGFzcz0icHJpIGdi
aWciIGlkPSJnTmV4dCI+15TXkdeQPC9idXR0b24+PC9kaXY+JzsNCiAgZWxzZSBpZiAoZy5raW5k
ID09PSAnYXV0bycpIHsNCiAgICBpZiAoZy5tZXQpIGggKz0gJzxkaXYgY2xhc3M9Imd3YWl0Ij48
c3BhbiBjbGFzcz0ib2ttYXJrIj7inJM8L3NwYW4+PHNwYW4+JyArIGVzYyhXQUlUX0RPTkVbZy53
YWl0XSB8fCAn15HXldem16InKSArICc8L3NwYW4+PC9kaXY+JzsNCiAgICBlbHNlIGggKz0gJzxk
aXYgY2xhc3M9Imd3YWl0Ij48c3BhbiBjbGFzcz0ic3BpbiI+PC9zcGFuPjxzcGFuPicgKyBlc2Mo
V0FJVF9OQU1FW2cud2FpdF0gfHwgJ9ee157XqteZ15/igKYnKSArICc8L3NwYW4+PC9kaXY+JyAr
IChTLnN0YXRlICYmIFMuc3RhdGUuZGVtbyAmJiBnLndhaXQgIT09ICdjb25maWcnID8gJzxkaXYg
Y2xhc3M9Im11IHNtIiBzdHlsZT0ibWFyZ2luLXRvcDoxMHB4Ij7XkdeU15PXktee15Q6INeU16nX
qtee16kg15HXm9ek16rXldeo15kg15TXodeZ157Xldec16bXmdeUINeR16TXoSDXlNei15zXmdeV
158uPC9kaXY+JyA6ICcnKTsNCiAgfSBlbHNlIGlmIChnLmtpbmQgPT09ICdjb3VudGRvd24nKSB7
DQogICAgaCArPSAnPGRpdiBjbGFzcz0iY2QiIGlkPSJnQ2QiPicgKyAoaXNOdW0oZy5zZWNzTGVm
dCkgPyBNYXRoLmNlaWwoZy5zZWNzTGVmdCkgOiAn4oCmJykgKyAnPHNtYWxsPtep16DXmdeV16o8
L3NtYWxsPjwvZGl2Pic7DQogIH0gZWxzZSBpZiAoZy5raW5kID09PSAnaW5wdXQnKSB7DQogICAg
aCArPSAnPGRpdiBjbGFzcz0iZ2Zvcm0iPicgKyAoZy5maWVsZHMgfHwgW10pLm1hcCgoZikgPT4g
eyBjb25zdCBtID0gTUFOVUFMW2ZdIHx8IFtmLCAnJ107IGNvbnN0IHR4dCA9IG1bMV0gPT09ICfX
mNen16HXmCc7DQogICAgICByZXR1cm4gJzxsYWJlbD48c3Bhbj4nICsgZXNjKG1bMF0pICsgKHR4
dCA/ICcnIDogJyA8c3BhbiBjbGFzcz0idW4iPig8YmRpPicgKyBlc2MobVsxXSkgKyAnPC9iZGk+
KTwvc3Bhbj4nKSArICc8L3NwYW4+PGlucHV0IGRhdGEtZ2Y9IicgKyBlc2MoZikgKyAnIicgKyAo
dHh0ID8gJyBzdHlsZT0iZGlyZWN0aW9uOnJ0bDt0ZXh0LWFsaWduOnJpZ2h0IicgOiAnIGlucHV0
bW9kZT0iZGVjaW1hbCInKSArICc+PC9sYWJlbD4nOyB9KS5qb2luKCcnKSArICc8L2Rpdj4nOw0K
ICAgIGggKz0gJzxkaXYgY2xhc3M9ImdhY3QiPjxidXR0b24gY2xhc3M9InByaSBnYmlnIiBpZD0i
Z1NhdmUiPtep157XldeoINeV15TXntep15o8L2J1dHRvbj48c3BhbiBjbGFzcz0ibXUgc20iIGlk
PSJnRm9ybUVyciI+PC9zcGFuPjwvZGl2Pic7DQogIH0gZWxzZSBpZiAoZy5raW5kID09PSAnZXJy
b3InKSB7DQogICAgaCArPSAnPGRpdiBjbGFzcz0iZ2FjdCI+PGJ1dHRvbiBjbGFzcz0icHJpIGdi
aWciIGlkPSJnUmV0cnkiPteg16HXlCDXqdeV15E8L2J1dHRvbj48YnV0dG9uIGlkPSJnU2tpcCIg
c3R5bGU9InBhZGRpbmc6OXB4IDE4cHgiPteT15zXkiDXotecINeU16bXoteTPC9idXR0b24+JyAr
DQogICAgICAodC5pZCA9PT0gJ3gwMC1jYWJsZS1jaGVjaycgJiYgY2FibGUoKSA9PT0gJ2N1dCcg
PyAnPGJ1dHRvbiBpZD0iZ1JlZ3VsYXIiIHN0eWxlPSJwYWRkaW5nOjlweCAxOHB4Ij7XoteR15XX
qCDXnNeb15HXnCDXqNeS15nXnDwvYnV0dG9uPicgOiAnJykgKyAnPC9kaXY+JzsNCiAgfSBlbHNl
IGggKz0gJzxkaXYgY2xhc3M9Imd3YWl0Ij48c3BhbiBjbGFzcz0ic3BpbiI+PC9zcGFuPtee157X
qteZ15/igKY8L2Rpdj4nOw0KICByZXR1cm4gaDsNCn0NCmZ1bmN0aW9uIHdpcmVHdWlkZSh0LCBh
ciwgcnVubmluZykgew0KICBjb25zdCBiUiA9ICQoJ2JSdW4nKTsgaWYgKGJSKSBiUi5vbmNsaWNr
ID0gYXN5bmMgKCkgPT4geyBiUi5kaXNhYmxlZCA9IHRydWU7IGNvbnN0IHIgPSBhd2FpdCBzYWZl
KGFwaS5ydW4odC5pZCksICfXlNeU16jXpteUJyk7IGlmICghcikgYlIuZGlzYWJsZWQgPSBmYWxz
ZTsgcG9sbCgpOyB9Ow0KICBjb25zdCBiUyA9ICQoJ2JTdG9wJyk7IGlmIChiUykgYlMub25jbGlj
ayA9IGFzeW5jICgpID0+IHsgaWYgKCFhd2FpdCBhc2soJ9ec16LXpteV16gg15DXqiDXlNeR15PX
mden15Q/INee15Qg16nXm9eR16gg16DXnteT15Mg16DXqdee16guJywgJ9ei16bXldeoJywgJ9eU
157XqdeaINeR15HXk9eZ16fXlCcsIHRydWUpKSByZXR1cm47IGNvbnN0IHIgPSBhd2FpdCBzYWZl
KGFwaS5zdG9wKCksICfXlNei16bXmdeo15QnKTsgaWYgKHIpIHRvYXN0KCfXlNeR15PXmden15Qg
16DXotem16jXlCcpOyBwb2xsKCk7IH07DQogIGNvbnN0IG9uZSA9IChpZCwgZm4sIHdoYXQpID0+
IHsgY29uc3QgYiA9ICQoaWQpOyBpZiAoYikgYi5vbmNsaWNrID0gYXN5bmMgKCkgPT4geyBkb2N1
bWVudC5xdWVyeVNlbGVjdG9yQWxsKCcjZ2NhcmQgYnV0dG9uJykuZm9yRWFjaCgoeCkgPT4geC5k
aXNhYmxlZCA9IHRydWUpOyBjb25zdCByID0gYXdhaXQgc2FmZShmbigpLCB3aGF0KTsgaWYgKCFy
KSBkb2N1bWVudC5xdWVyeVNlbGVjdG9yQWxsKCcjZ2NhcmQgYnV0dG9uJykuZm9yRWFjaCgoeCkg
PT4geC5kaXNhYmxlZCA9IGZhbHNlKTsgcG9sbCgpOyB9OyB9Ow0KICBvbmUoJ2dOZXh0JywgKCkg
PT4gYXBpLm5leHQoKSwgJ9eU157XoteR16gnKTsNCiAgb25lKCdnUmV0cnknLCAoKSA9PiBhcGku
cmV0cnkoKSwgJ9eg16HXlCDXqdeV15EnKTsNCiAgb25lKCdnU2tpcCcsICgpID0+IGFwaS5za2lw
KCksICfXlNeT15nXnNeV15InKTsNCiAgY29uc3QgZ3IgPSAkKCdnUmVndWxhcicpOyBpZiAoZ3Ip
IGdyLm9uY2xpY2sgPSBhc3luYyAoKSA9PiB7IGNvbnN0IHIgPSBhd2FpdCBzYWZlKGFwaS5zZXRT
ZXR0aW5ncyh7IGNhYmxlOiAncmVndWxhcicgfSksICfXqdeZ16DXldeZINeU15vXkdecJyk7IGlm
ICghcikgcmV0dXJuOyBTLnNldHRpbmdzID0geyAuLi4oUy5zZXR0aW5ncyB8fCB7fSksIGNhYmxl
OiAncmVndWxhcicgfTsgYXdhaXQgc2FmZShhcGkuc3RvcCgpLCAn15TXotem15nXqNeUJyk7IHRv
YXN0KCfXoteR16jXqiDXnNeb15HXnCDXqNeS15nXnC4g15TXkNek15zXmden16bXmdeUINeq15LX
mdeTINee16rXmSDXnNeX15HXqCDXldec16DXqtenLicpOyBwb2xsKCk7IH07DQogIGNvbnN0IGdz
ID0gJCgnZ1NhdmUnKTsgaWYgKGdzKSB7DQogICAgY29uc3QgaW5wdXRzID0gWy4uLmRvY3VtZW50
LnF1ZXJ5U2VsZWN0b3JBbGwoJ1tkYXRhLWdmXScpXTsNCiAgICBpZiAoaW5wdXRzWzBdKSBpbnB1
dHNbMF0uZm9jdXMoKTsNCiAgICBpbnB1dHMuZm9yRWFjaCgoaSwgaykgPT4gaS5vbmtleWRvd24g
PSAoZSkgPT4geyBpZiAoZS5rZXkgPT09ICdFbnRlcicpIHsgaWYgKGlucHV0c1trICsgMV0pIGlu
cHV0c1trICsgMV0uZm9jdXMoKTsgZWxzZSBncy5jbGljaygpOyB9IH0pOw0KICAgIGdzLm9uY2xp
Y2sgPSBhc3luYyAoKSA9PiB7DQogICAgICBjb25zdCBmID0ge307IGxldCBiYWQgPSAnJzsNCiAg
ICAgIGZvciAoY29uc3QgaSBvZiBpbnB1dHMpIHsgbGV0IHYgPSBpLnZhbHVlLnRyaW0oKS5yZXBs
YWNlKCcsJywgJy4nKTsgY29uc3QgdHh0ID0gKE1BTlVBTFtpLmRhdGFzZXQuZ2ZdIHx8IFtdKVsx
XSA9PT0gJ9eY16fXodeYJzsNCiAgICAgICAgaWYgKHYgPT09ICcnKSB7IGJhZCA9ICfXntec15Ag
15DXqiAnICsgKE1BTlVBTFtpLmRhdGFzZXQuZ2ZdIHx8IFtpLmRhdGFzZXQuZ2ZdKVswXTsgaS5m
b2N1cygpOyBicmVhazsgfQ0KICAgICAgICBpZiAoIXR4dCkgeyBpZiAoIWlzRmluaXRlKE51bWJl
cih2KSkpIHsgYmFkID0gKE1BTlVBTFtpLmRhdGFzZXQuZ2ZdIHx8IFtpLmRhdGFzZXQuZ2ZdKVsw
XSArICc6INem16jXmdeaINee16HXpNeoJzsgaS5mb2N1cygpOyBicmVhazsgfSB2ID0gTnVtYmVy
KHYpOyB9DQogICAgICAgIGZbaS5kYXRhc2V0LmdmXSA9IHY7IH0NCiAgICAgIGlmIChiYWQpIHsg
JCgnZ0Zvcm1FcnInKS50ZXh0Q29udGVudCA9IGJhZDsgJCgnZ0Zvcm1FcnInKS5jbGFzc05hbWUg
PSAncmVhc29uJzsgcmV0dXJuOyB9DQogICAgICBncy5kaXNhYmxlZCA9IHRydWU7IGNvbnN0IHIg
PSBhd2FpdCBzYWZlKGFwaS5uZXh0KGYpLCAn15TXqdee15nXqNeUJyk7IGlmICghcikgZ3MuZGlz
YWJsZWQgPSBmYWxzZTsgZWxzZSB0b2FzdCgn16DXqdee16gnKTsgcG9sbCgpOw0KICAgIH07DQog
IH0NCn0NCmZ1bmN0aW9uIHVwZGF0ZUNvdW50ZG93bihhcikgew0KICBjb25zdCBlbCA9ICQoJ2dD
ZCcpOyBjb25zdCBnID0gYXIgJiYgYXIuZ3VpZGU7IGlmICghZWwgfHwgIWcgfHwgIWlzTnVtKGcu
c2Vjc0xlZnQpKSByZXR1cm47DQogIGVsLmlubmVySFRNTCA9IE1hdGguY2VpbChnLnNlY3NMZWZ0
KSArICc8c21hbGw+16nXoNeZ15XXqjwvc21hbGw+JzsNCiAgY29uc3QgYmFyID0gZG9jdW1lbnQu
cXVlcnlTZWxlY3RvcignI2djYXJkIC5nYmFyPmknKTsgaWYgKGJhciAmJiBpc051bShnLmNhcmQp
ICYmIGcub2YpIGJhci5zdHlsZS53aWR0aCA9IE1hdGgubWluKDEwMCwgMTAwICogKGcuY2FyZCAt
IDEpIC8gZy5vZikudG9GaXhlZCgwKSArICclJzsNCn0NCmZ1bmN0aW9uIHN0ZXBUYWJsZSh0LCBy
dW4pIHsNCiAgY29uc3QgYXIgPSBhY3RpdmVSdW4oKTsgY29uc3QgY3VyU3RlcCA9IGFyICYmIHBp
Y2soYXIsICdzdGVwJywgJ2N1cicpOw0KICBjb25zdCBzayA9IHN0ZXBDb2xLZXkodCwgcnVuKTsN
CiAgY29uc3QgbXMgPSB0Lm1hbnVhbF9zd2VlcDsNCiAgY29uc3QgbWFudWFsID0gKHQubWFudWFs
IHx8IFtdKS5maWx0ZXIoKG0pID0+IG0gIT09ICdyYXRpbmcnICYmIG0gIT09ICdub3RlcycpOw0K
ICBjb25zdCBoYXNSYXRpbmcgPSB0cnVlOyAvLyBsaXN0ZW5pbmcgc2NvcmUgaXMgb2ZmZXJlZCBv
biBldmVyeSBzdGVwDQogIGNvbnN0IGhhc05vdGVzID0gKHQubWFudWFsIHx8IFtdKS5pbmNsdWRl
cygnbm90ZXMnKSB8fCAhIW1zOw0KICBsZXQgaCA9ICc8dGFibGUgY2xhc3M9InN0Ij48dGhlYWQ+
PHRyPjx0aD4jPC90aD4nOw0KICBjb25zdCBoYXNSb3VuZCA9IHJ1bi5zdGVwcy5zb21lKChzKSA9
PiBpc051bShzLnJhdy5yb3VuZCkgJiYgcy5yYXcucm91bmQgPiAxKTsNCiAgaWYgKGhhc1JvdW5k
KSBoICs9ICc8dGg+16HXkdeRPC90aD4nOw0KICBpZiAoc2spIGggKz0gJzx0aD4nICsgZXNjKENG
R19MQUJFTFtza10gfHwgc2spICsgKENGR19VTklUW3NrXSA/ICc8c3BhbiBjbGFzcz0idSI+JyAr
IENGR19VTklUW3NrXSArICc8L3NwYW4+JyA6ICcnKSArICc8L3RoPic7DQogIC8vIEhlYnJldyB1
bml0IGxhYmVscyB3aW4gb3ZlciB0aGUgaG9zdCB1bml0cyBtYXAgKGhvc3QgbWFwIG9ubHkgZm9y
IG1ldHJpY3Mgd2UgZG8gbm90IGtub3cpDQogIGZvciAoY29uc3QgbSBvZiB0Lm1ldHJpY3MpIGgg
Kz0gJzx0aD4nICsgZXNjKChNRVRSSUNTW21dIHx8IFttXSlbMF0pICsgJzxzcGFuIGNsYXNzPSJ1
Ij48YmRpPicgKyBlc2MoKE1FVFJJQ1NbbV0gfHwgW10pWzFdIHx8IFMudW5pdHNbbV0gfHwgJycp
ICsgJzwvYmRpPjwvc3Bhbj48L3RoPic7DQogIGZvciAoY29uc3QgbSBvZiBtYW51YWwpIGggKz0g
Jzx0aD4nICsgZXNjKChNQU5VQUxbbV0gfHwgW21dKVswXSkgKyAnIOKcjjxzcGFuIGNsYXNzPSJ1
Ij48YmRpPicgKyBlc2MoKE1BTlVBTFttXSB8fCBbJycsICcnXSlbMV0pICsgJzwvYmRpPjwvc3Bh
bj48L3RoPic7DQogIGlmIChoYXNSYXRpbmcpIGggKz0gJzx0aD7Xqdee15nXoteUPHNwYW4gY2xh
c3M9InUiPjEtNTwvc3Bhbj48L3RoPic7DQogIGlmIChoYXNOb3RlcykgaCArPSAnPHRoPteU16LX
qNeV16og4pyOPC90aD4nOw0KICBoICs9ICc8L3RyPjwvdGhlYWQ+PHRib2R5Pic7DQogIHJ1bi5z
dGVwcy5mb3JFYWNoKChzLCBpZHgpID0+IHsNCiAgICBjb25zdCB3YXJuID0gcy5yYXcud2FybiB8
fCAnJzsNCiAgICBoICs9ICc8dHInICsgKGN1clN0ZXAgPT09IHMuaSAmJiBhciA/ICcgY2xhc3M9
ImN1ciInIDogJycpICsgJyBkYXRhLXN0ZXA9IicgKyBlc2Mocy5pKSArICciPjx0ZCBjbGFzcz0i
bXUiIHN0eWxlPSJ3aGl0ZS1zcGFjZTpub3dyYXAiPicgKyAoaWR4ICsgMSkgKw0KICAgICAgKHMu
ZXJyID8gJzxkaXYgY2xhc3M9InhzIGZsYmFkIiBzdHlsZT0id2hpdGUtc3BhY2U6bm9ybWFsO21h
eC13aWR0aDoxODBweCI+JyArIGJpZGkocy5lcnIpICsgJzwvZGl2PicgOiAnJykgKyAod2FybiA/
ICc8ZGl2IGNsYXNzPSJ4cyB3YXJuIiBzdHlsZT0id2hpdGUtc3BhY2U6bm9ybWFsO21heC13aWR0
aDoxODBweCI+JyArIGJpZGkod2FybikgKyAnPC9kaXY+JyA6ICcnKSArICc8L3RkPic7DQogICAg
aWYgKGhhc1JvdW5kKSBoICs9ICc8dGQgY2xhc3M9Im4iPicgKyBlc2Mocy5yYXcucm91bmQgfHwg
MSkgKyAnPC90ZD4nOw0KICAgIGlmIChzaykgaCArPSAnPHRkIGNsYXNzPSJuIj4nICsgZXNjKGNm
Z1ZhbChzaywgcy52YWx1ZSAhPT0gdW5kZWZpbmVkICYmIHMudmFsdWUgIT09IG51bGwgPyBzLnZh
bHVlIDogcy5jZmdbc2tdKSkgKyAnPC90ZD4nOw0KICAgIGZvciAoY29uc3QgbSBvZiB0Lm1ldHJp
Y3MpIGggKz0gbSA9PT0gJ2ZyJyA/ICc8dGQ+JyArIGZtdEZyKG1ldHJpY1ZhbChzLm1ldHJpY3Ms
ICdmcicpKSArICc8L3RkPicgOiAnPHRkIGNsYXNzPSJuIj4nICsgZm10TnVtKG1ldHJpY1ZhbChz
Lm1ldHJpY3MsIG0pLCBtKSArICc8L3RkPic7DQogICAgZm9yIChjb25zdCBtIG9mIG1hbnVhbCkg
ew0KICAgICAgbGV0IHYgPSBzLmZpZWxkc1ttXTsgaWYgKHYgPT09IHVuZGVmaW5lZCB8fCB2ID09
PSBudWxsKSB2ID0gJyc7DQogICAgICBjb25zdCBkbCA9IG1zICYmIG1zLmZpZWxkID09PSBtID8g
JyBsaXN0PSJkbC0nICsgZXNjKG0pICsgJyIgcGxhY2Vob2xkZXI9IicgKyBlc2MobXMudmFsdWVz
W2lkeF0gIT09IHVuZGVmaW5lZCA/IG1zLnZhbHVlc1tpZHhdIDogJycpICsgJyInIDogJyc7DQog
ICAgICBjb25zdCB0eHQgPSBtID09PSAnb2JzdGFjbGUnOw0KICAgICAgaCArPSAnPHRkPjxpbnB1
dCBkYXRhLWY9IicgKyBtICsgJyIgdmFsdWU9IicgKyBlc2ModikgKyAnIicgKyAodHh0ID8gJyBj
bGFzcz0idyInIDogJyBpbnB1dG1vZGU9ImRlY2ltYWwiIGNsYXNzPSJudW0iJykgKyBkbCArICc+
PC90ZD4nOw0KICAgIH0NCiAgICBpZiAoaGFzUmF0aW5nKSB7DQogICAgICBjb25zdCByID0gcy5m
aWVsZHMucmF0aW5nOw0KICAgICAgaCArPSAnPHRkIHN0eWxlPSJ3aGl0ZS1zcGFjZTpub3dyYXAi
PicgKyAocy53YXYgPyAnPGJ1dHRvbiBjbGFzcz0ieHMiIGRhdGEtcGxheT0iJyArIGVzYyhzLndh
dikgKyAnIiB0aXRsZT0i16DXktefINeQ16og15TXlNen15zXmNeUINep15wg15TXptei15MiPuKW
tiDXoNeS1588L2J1dHRvbj4gJyA6ICcnKSArDQogICAgICAgICc8c2VsZWN0IGRhdGEtZj0icmF0
aW5nIj48b3B0aW9uIHZhbHVlPSIiPjwvb3B0aW9uPicgKyBbMSwgMiwgMywgNCwgNV0ubWFwKChu
KSA9PiAnPG9wdGlvbicgKyAoU3RyaW5nKHIpID09PSBTdHJpbmcobikgPyAnIHNlbGVjdGVkJyA6
ICcnKSArICc+JyArIG4gKyAnPC9vcHRpb24+Jykuam9pbignJykgKyAnPC9zZWxlY3Q+PC90ZD4n
Ow0KICAgIH0NCiAgICBpZiAoaGFzTm90ZXMpIHsNCiAgICAgIGxldCB2ID0gcy5maWVsZHMubm90
ZXM7IGlmICh2ID09IG51bGwpIHYgPSAnJzsNCiAgICAgIGNvbnN0IGRsID0gbXMgJiYgbXMuZmll
bGQgPT09ICdub3RlcycgPyAnIGxpc3Q9ImRsLW5vdGVzIiBwbGFjZWhvbGRlcj0iJyArIGVzYyht
cy52YWx1ZXNbaWR4XSAhPT0gdW5kZWZpbmVkID8gbXMudmFsdWVzW2lkeF0gOiAnJykgKyAnIicg
OiAnJzsNCiAgICAgIGggKz0gJzx0ZD48aW5wdXQgY2xhc3M9InciIGRhdGEtZj0ibm90ZXMiIHZh
bHVlPSInICsgZXNjKHYpICsgJyInICsgZGwgKyAnPjwvdGQ+JzsNCiAgICB9DQogICAgaCArPSAn
PC90cj4nOw0KICB9KTsNCiAgaCArPSAnPC90Ym9keT48L3RhYmxlPic7DQogIGlmIChtcykgaCAr
PSAnPGRhdGFsaXN0IGlkPSJkbC0nICsgZXNjKG1zLmZpZWxkKSArICciPicgKyBtcy52YWx1ZXMu
bWFwKCh2KSA9PiAnPG9wdGlvbiB2YWx1ZT0iJyArIGVzYyh2KSArICciPicpLmpvaW4oJycpICsg
JzwvZGF0YWxpc3Q+JzsNCiAgcmV0dXJuIGg7DQp9DQpmdW5jdGlvbiB3aXJlU3RlcFRhYmxlKGVs
LCB0LCBydW4pIHsNCiAgaWYgKCFydW4pIHJldHVybjsNCiAgZWwucXVlcnlTZWxlY3RvckFsbCgn
dGFibGUuc3QgdHJbZGF0YS1zdGVwXScpLmZvckVhY2goKHRyKSA9PiB7DQogICAgY29uc3Qgc3Rl
cCA9IHRyLmRhdGFzZXQuc3RlcDsgY29uc3Qgc3RlcE4gPSBpc0Zpbml0ZShOdW1iZXIoc3RlcCkp
ID8gTnVtYmVyKHN0ZXApIDogc3RlcDsNCiAgICB0ci5xdWVyeVNlbGVjdG9yQWxsKCdbZGF0YS1m
XScpLmZvckVhY2goKGlucCkgPT4gew0KICAgICAgY29uc3Qgc2F2ZSA9IGFzeW5jICgpID0+IHsN
CiAgICAgICAgY29uc3QgZiA9IGlucC5kYXRhc2V0LmY7IGxldCB2ID0gaW5wLnZhbHVlLnRyaW0o
KTsNCiAgICAgICAgaWYgKGlucC5wbGFjZWhvbGRlciAmJiB2ID09PSAnJyAmJiBkb2N1bWVudC5h
Y3RpdmVFbGVtZW50ICE9PSBpbnApIHJldHVybjsNCiAgICAgICAgaWYgKHYgIT09ICcnICYmIGYg
IT09ICdub3RlcycgJiYgZiAhPT0gJ29ic3RhY2xlJyAmJiBpc0Zpbml0ZShOdW1iZXIodikpKSB2
ID0gTnVtYmVyKHYpOw0KICAgICAgICBjb25zdCBzID0gcnVuLnN0ZXBzLmZpbmQoKHgpID0+IFN0
cmluZyh4LmkpID09PSBTdHJpbmcoc3RlcCkpOyBpZiAocykgcy5maWVsZHNbZl0gPSB2Ow0KICAg
ICAgICBjb25zdCBvayA9IGF3YWl0IHNhZmUoYXBpLnN0ZXAocnVuLmlkLCBzdGVwTiwgeyBbZl06
IHYgfSksICfXqdee15nXqNeUJyk7DQogICAgICAgIGlmIChvaykgeyBpbnAuc3R5bGUuYm9yZGVy
Q29sb3IgPSAndmFyKC0tb2spJzsgc2V0VGltZW91dCgoKSA9PiBpbnAuc3R5bGUuYm9yZGVyQ29s
b3IgPSAnJywgODAwKTsgfQ0KICAgICAgfTsNCiAgICAgIGlucC5hZGRFdmVudExpc3RlbmVyKCdj
aGFuZ2UnLCBzYXZlKTsNCiAgICAgIGlmIChpbnAudGFnTmFtZSA9PT0gJ0lOUFVUJyAmJiBpbnAu
cGxhY2Vob2xkZXIpIGlucC5hZGRFdmVudExpc3RlbmVyKCdkYmxjbGljaycsICgpID0+IHsgaWYg
KCFpbnAudmFsdWUpIHsgaW5wLnZhbHVlID0gaW5wLnBsYWNlaG9sZGVyOyBzYXZlKCk7IH0gfSk7
DQogICAgfSk7DQogICAgdHIucXVlcnlTZWxlY3RvckFsbCgnW2RhdGEtcGxheV0nKS5mb3JFYWNo
KChiKSA9PiBiLm9uY2xpY2sgPSAoKSA9PiB7IGNvbnN0IHAgPSAkKCdwbGF5ZXInKTsgcC5zcmMg
PSBhcGkud2F2VXJsKGIuZGF0YXNldC5wbGF5LmluZGV4T2YoJy8nKSA8IDAgPyBydW4uaWQgKyAn
LycgKyBiLmRhdGFzZXQucGxheSA6IGIuZGF0YXNldC5wbGF5KTsgcC5wbGF5KCkuY2F0Y2goKGUp
ID0+IHRvYXN0KCfXlNeg15LXmdeg15Qg16DXm9ep15zXlDogJyArIGUubWVzc2FnZSwgdHJ1ZSkp
OyB9KTsNCiAgfSk7DQp9DQoNCi8qID09PT09IGJvYXJkcyBzY3JlZW4gPT09PT0gKi8NCmxldCBm
bGFzaExvZ09wZW4gPSB7fTsNCmZ1bmN0aW9uIGZsYXNoQnVzeSgpIHsgY29uc3QgZmwgPSBTLnN0
YXRlICYmIFMuc3RhdGUuZmxhc2g7IGNvbnN0IGEgPSBBcnJheS5pc0FycmF5KGZsKSA/IGZsIDog
ZmwgPyBbZmxdIDogW107IHJldHVybiBhLnNvbWUoKGYpID0+IGYgJiYgIWYuZG9uZSk7IH0NCmZ1
bmN0aW9uIHJlbmRlckJvYXJkcygpIHsNCiAgY29uc3Qgc3QgPSBTLnN0YXRlIHx8IHt9OyBjb25z
dCBicyA9IGJvYXJkcygpOw0KICBjb25zdCBleHAgPSBzdC5md0V4cGVjdGVkOw0KICBjb25zdCBt
aXNtID0gYnMuZmlsdGVyKChiKSA9PiAoYi5mdyB8fCAoYi5zdGEgJiYgYi5zdGEuZncpKSAmJiBl
eHAgJiYgKGIuZncgfHwgYi5zdGEuZncpICE9PSBleHApOw0KICAkKCdmd0Jhbm5lcicpLmlubmVy
SFRNTCA9IG1pc20ubGVuZ3RoID8gJzxkaXYgY2xhc3M9ImJhbm5lciI+15LXqNeh16og15TXqteV
15vXoNeUINeR15zXldeXINep15XXoNeUINee15LXqNeh16og15TXkNek15zXmden16bXmdeUICg8
YmRpPicgKyBlc2MoZXhwKSArICc8L2JkaT4pOiAnICsgbWlzbS5tYXAoKGIpID0+IChiZENoaXAo
Yi5yb2xlIHx8IChiLnN0YSAmJiBiLnN0YS5yb2xlKSkgfHwgJycpICsgJyA8YmRpPicgKyBlc2Mo
Yi5uaWNrIHx8IGIucG9ydCkgKyAnPC9iZGk+Jykuam9pbignLCAnKSArICcuINem16jXldeRINee
15fXk9epINeR15DXldeq15Ug16rXpNen15nXky48L2Rpdj4nIDogJyc7DQogIGNvbnN0IGZsID0g
c3QuZmxhc2ggfHwgbnVsbDsNCiAgY29uc3QgZmxhc2hlcyA9IEFycmF5LmlzQXJyYXkoZmwpID8g
ZmwgOiBmbCA/IFtmbF0gOiBbXTsNCiAgY29uc3QgaGFzUnggPSAhIWJvYXJkQnkoJ3J4JyksIGhh
c1R4ID0gISFib2FyZEJ5KCd0eCcpOw0KICAvLyBVNTogZmlyc3QgcnVuIC8gbWlzc2luZyBib2Fy
ZHM6IHRocmVlIG51bWJlcmVkIHN0ZXBzDQogICQoJ2ZpcnN0UnVuJykuaW5uZXJIVE1MID0gIWhh
c1J4ID8gJzxoMSBzdHlsZT0ibWFyZ2luLWJvdHRvbTo0cHgiPicgKyAn16nXnNeV16nXlCDXptei
15PXmdedINeb15PXmSDXnNeU16rXl9eZ15wnICsgJzwvaDE+PG9sIGNsYXNzPSJzdGVwczMiPicg
Kw0KICAgICc8bGk+PHNwYW4+15fXkdeoINeQ16ogJyArIGJkQ2hpcCgncngnKSArICcgKDxiZGk+
WElBTyBFU1AzMi1TMzwvYmRpPiDXlNeo15LXmdecLCDXnteT15HXp9eUINeb15fXldec15QpINeR
LVVTQi4g15TXldeQINeZ15XXpNeZ16Ig15vXkNefINeb15zXldeXLicgKyAoaGFzUnggPyAnIDxz
cGFuIGNsYXNzPSJmbG9rIj7inJM8L3NwYW4+JyA6ICcnKSArICc8L3NwYW4+PC9saT4nICsNCiAg
ICAnPGxpPjxzcGFuPtec15fXpSDXkNem15zXlSA8Yj7Xpteo15XXkSDXm9eT15XXoNeS15w8L2I+
INeV15fXm9eUINecLeKcky4nICsgKGhhc1J4ID8gJyA8c3BhbiBjbGFzcz0iZmxvayI+4pyTPC9z
cGFuPicgOiAnJykgKyAnPC9zcGFuPjwvbGk+JyArDQogICAgJzxsaT48c3Bhbj7Xl9eR16gg15DX
qiAnICsgYmRDaGlwKCd0eCcpICsgJyAoPGJkaT5YSUFPIEVTUDMyLVMzIFNlbnNlPC9iZGk+LCDX
nteT15HXp9eUINeQ15PXldee15QpINeV15zXl9elIDxiPtem16jXldeRINeb157Xmden16jXldek
15XXnzwvYj4uJyArIChoYXNUeCA/ICcgPHNwYW4gY2xhc3M9ImZsb2siPuKckzwvc3Bhbj4nIDog
JycpICsgJzwvc3Bhbj48L2xpPjwvb2w+JyA6ICcnOw0KICBpZiAoIWJzLmxlbmd0aCkgeyAkKCdj
YXJkcycpLmlubmVySFRNTCA9ICc8ZGl2IGNsYXNzPSJlbXB0eSI+16LXldeTINec15Ag16DXntem
15Ag15DXoyDXnNeV15cuINeb15HXnCBVU0Ig16LXnSDXoNeq15XXoNeZ150gKNec15Ag15vXkdec
INeY16LXmdeg15Qg15HXnNeR15MpLjwvZGl2Pic7IHJldHVybjsgfQ0KICBjb25zdCBlZGl0aW5n
ID0gZG9jdW1lbnQuYWN0aXZlRWxlbWVudCAmJiBkb2N1bWVudC5hY3RpdmVFbGVtZW50LmRhdGFz
ZXQgJiYgZG9jdW1lbnQuYWN0aXZlRWxlbWVudC5kYXRhc2V0Lm5pY2s7DQogIGlmIChlZGl0aW5n
KSByZXR1cm47DQogIGNvbnN0IGJ1c3kgPSBmbGFzaEJ1c3koKTsNCiAgbGV0IGggPSAnJzsNCiAg
Zm9yIChjb25zdCBiIG9mIGJzKSB7DQogICAgY29uc3Qgc3RhID0gYi5zdGEgfHwge307DQogICAg
Y29uc3Qgcm9sZSA9IGIucm9sZSB8fCBzdGEucm9sZSB8fCAnJzsNCiAgICBjb25zdCBmdyA9IGIu
ZncgfHwgc3RhLmZ3IHx8ICcnOw0KICAgIGNvbnN0IGtub3duID0gISEoZncgfHwgcm9sZSk7DQog
ICAgY29uc3QgbW9kZWwgPSBiLm1vZGVsID09PSAnUzMgU2Vuc2UnID8gJzxiZGk+WElBTyBFU1Az
Mi1TMyBTZW5zZTwvYmRpPicgOiBiLm1vZGVsID09PSAnUzMnID8gJzxiZGk+WElBTyBFU1AzMi1T
MzwvYmRpPicgOiAnPGJkaT5FU1AzMjwvYmRpPiAnICsgKGtub3duID8gJycgOiAnPHNwYW4gY2xh
c3M9Im11Ij7Xkdec15kg15TXqteV15vXoNeUINep15zXoNeVPC9zcGFuPicpOw0KICAgIGNvbnN0
IGYgPSBmbGFzaGVzLmZpbmQoKHgpID0+IHggJiYgeC5wb3J0ID09PSBiLnBvcnQpOw0KICAgIGgg
Kz0gJzxkaXYgY2xhc3M9ImNhcmQnICsgKGtub3duID8gJycgOiAnIHVuaycpICsgJyI+PGRpdiBj
bGFzcz0idCI+PHNwYW4gY2xhc3M9ImRvdCAnICsgKGIub2sgPT09IGZhbHNlID8gJycgOiBrbm93
biA/ICdvbicgOiAnd2EnKSArICciPjwvc3Bhbj4nICsgKGJkQ2hpcChyb2xlKSB8fCAnPHNwYW4g
Y2xhc3M9Im11Ij7XnNeV15cg15fXk9epPC9zcGFuPicpICsgJzxzcGFuIGNsYXNzPSJsdHIgbXUi
PicgKyBlc2MoYi5wb3J0KSArICc8L3NwYW4+IMK3ICcgKyBtb2RlbCArICc8L2Rpdj4nOw0KICAg
IGggKz0gJzxkaXYgY2xhc3M9Im1ldGEiPk1BQyA8c3BhbiBjbGFzcz0ibHRyIj4nICsgZXNjKGIu
bWFjIHx8IHN0YS5tYWMgfHwgJ+KAlCcpICsgJzwvc3Bhbj4gwrcg15LXqNeh15QgPHNwYW4gY2xh
c3M9Imx0ciI+JyArIGVzYyhmdyB8fCAn4oCUJykgKyAnPC9zcGFuPicgKw0KICAgICAgKHN0YS5s
aW5rIHx8IChzdGEuY2ZnICYmIHN0YS5jZmcubGluaykgPyAnIMK3IDxiZGk+JyArIGVzYyhMSU5L
X05BTUVbc3RhLmxpbmsgfHwgc3RhLmNmZy5saW5rXSB8fCAnJykgKyAnPC9iZGk+JyA6ICcnKSAr
IChpc051bShzdGEudGVtcEMpID8gJyDCtyA8c3BhbiBjbGFzcz0ibnVtIj4nICsgZm10TnVtKHN0
YS50ZW1wQykgKyAnIMKwQzwvc3Bhbj4nIDogJycpICsgJzwvZGl2Pic7DQogICAgaCArPSAnPGRp
diBjbGFzcz0icm93IHNtIj7Xm9eZ16DXldeZIDxpbnB1dCBkYXRhLW5pY2s9IicgKyBlc2MoYi5t
YWMgfHwgJycpICsgJyIgdmFsdWU9IicgKyBlc2MoYi5uaWNrIHx8ICcnKSArICciIHN0eWxlPSJ3
aWR0aDoxNDBweCInICsgKGIubWFjID8gJycgOiAnIGRpc2FibGVkJykgKyAnPjwvZGl2Pic7DQog
ICAgY29uc3QgZGlzID0gYnVzeSA/ICcgZGlzYWJsZWQgdGl0bGU9Item16jXmdeR15Qg16jXpteU
IicgOiAnJzsNCiAgICBoICs9ICc8ZGl2IGNsYXNzPSJyb3ciIHN0eWxlPSJtYXJnaW4tdG9wOjhw
eCI+PGJ1dHRvbiBkYXRhLWZsPSJyeCIgZGF0YS1wb3J0PSInICsgZXNjKGIucG9ydCkgKyAnIicg
KyAocm9sZSA9PT0gJ3J4JyA/ICcgY2xhc3M9InByaSInIDogJycpICsgZGlzICsgJz7Xpteo15XX
kSDXm9eT15XXoNeS15w8L2J1dHRvbj48YnV0dG9uIGRhdGEtZmw9InR4IiBkYXRhLXBvcnQ9Iicg
KyBlc2MoYi5wb3J0KSArICciJyArIChyb2xlID09PSAndHgnID8gJyBjbGFzcz0icHJpIicgOiAn
JykgKyBkaXMgKyAnPtem16jXldeRINeb157Xmden16jXldek15XXnzwvYnV0dG9uPicgKw0KICAg
ICAgKGtub3duID8gJzxidXR0b24gZGF0YS1zdz0iJyArIChyb2xlID09PSAndHgnID8gJ3J4JyA6
ICd0eCcpICsgJyIgZGF0YS1wb3J0PSInICsgZXNjKGIucG9ydCkgKyAnIicgKyBkaXMgKyAnPteU
15fXnNejINeq16TXp9eZ15M8L2J1dHRvbj4nIDogJycpICsgJzwvZGl2Pic7DQogICAgaWYgKGYp
IHsNCiAgICAgIGNvbnN0IHBjdCA9IGlzTnVtKGYucGN0KSA/IGYucGN0IDogMDsgY29uc3QgbG9n
ID0gQXJyYXkuaXNBcnJheShmLmxvZykgPyBmLmxvZy5qb2luKCdcbicpIDogKGYubG9nIHx8ICcn
KTsNCiAgICAgIGNvbnN0IHJlcyA9IGYuZG9uZSA/IChmLm9rID8gJzxzcGFuIGNsYXNzPSJmbG9r
Ij7inJMg15TXpteo15nXkdeUINeU16bXnNeZ15fXlC4g15TXnNeV15cg15TXldeQINei15vXqdeZ
15UgJyArIGJkQ2hpcChmLnJvbGUpICsgJzwvc3Bhbj4nIDogJzxzcGFuIGNsYXNzPSJmbGJhZCI+
4pyXINeU16bXqNeZ15HXlCDXoNeb16nXnNeUOiAnICsgYmlkaShmLmVyciB8fCAn16nXkteZ15DX
lCDXnNeQINeZ15PXldei15QnKSArICc8L3NwYW4+JykgOiAnPHNwYW4+16bXldeo15HigKY8L3Nw
YW4+PHNwYW4gY2xhc3M9Im51bSI+JyArIHBjdC50b0ZpeGVkKDApICsgJyU8L3NwYW4+PGRpdiBj
bGFzcz0icHJvZyI+PGkgc3R5bGU9IndpZHRoOicgKyBwY3QgKyAnJSI+PC9pPjwvZGl2Pic7DQog
ICAgICBoICs9ICc8ZGl2IGNsYXNzPSJyb3cgc20iIHN0eWxlPSJtYXJnaW4tdG9wOjhweCI+JyAr
IHJlcyArICc8YSBkYXRhLWxvZz0iJyArIGVzYyhiLnBvcnQpICsgJyI+15zXldeSICcgKyAoZmxh
c2hMb2dPcGVuW2IucG9ydF0gPyAn4pa+JyA6ICfil4InKSArICc8L2E+PC9kaXY+JzsNCiAgICAg
IGlmIChmbGFzaExvZ09wZW5bYi5wb3J0XSkgaCArPSAnPHByZSBjbGFzcz0ibG9nIj4nICsgZXNj
KGxvZykgKyAnPC9wcmU+JzsNCiAgICB9DQogICAgY29uc3QgbGcgPSBiLmxvZyB8fCBbXTsNCiAg
ICBpZiAobGcubGVuZ3RoKSBoICs9ICc8ZGV0YWlscyBzdHlsZT0ibWFyZ2luLXRvcDo2cHgiPjxz
dW1tYXJ5IGNsYXNzPSJtdSBzbSI+15TXldeT16LXldeqINee15TXnNeV15cgKCcgKyBsZy5sZW5n
dGggKyAnKTwvc3VtbWFyeT48cHJlIGNsYXNzPSJsb2ciPicgKyBlc2MobGcubWFwKCh4KSA9PiB0
eXBlb2YgeCA9PT0gJ3N0cmluZycgPyB4IDogSlNPTi5zdHJpbmdpZnkoeCkpLmpvaW4oJ1xuJykp
ICsgJzwvcHJlPjwvZGV0YWlscz4nOw0KICAgIGggKz0gJzwvZGl2Pic7DQogIH0NCiAgY29uc3Qg
b3BlbkRldCA9IFsuLi5kb2N1bWVudC5xdWVyeVNlbGVjdG9yQWxsKCcjY2FyZHMgZGV0YWlscycp
XS5tYXAoKGQsIGkpID0+IGQub3BlbiA/IGkgOiAtMSkuZmlsdGVyKChpKSA9PiBpID49IDApOw0K
ICAkKCdjYXJkcycpLmlubmVySFRNTCA9IGg7DQogIGRvY3VtZW50LnF1ZXJ5U2VsZWN0b3JBbGwo
JyNjYXJkcyBkZXRhaWxzJykuZm9yRWFjaCgoZCwgaSkgPT4geyBpZiAob3BlbkRldC5pbmNsdWRl
cyhpKSkgZC5vcGVuID0gdHJ1ZTsgfSk7DQogIGRvY3VtZW50LnF1ZXJ5U2VsZWN0b3JBbGwoJ1tk
YXRhLW5pY2tdJykuZm9yRWFjaCgoaSkgPT4gaS5vbmNoYW5nZSA9IGFzeW5jICgpID0+IHsgY29u
c3QgciA9IGF3YWl0IHNhZmUoYXBpLm5pY2soaS5kYXRhc2V0Lm5pY2ssIGkudmFsdWUudHJpbSgp
KSwgJ9ep157Xmdeo16og15TXm9eZ16DXldeZJyk7IGlmIChyKSB0b2FzdCgn15TXm9eZ16DXldeZ
INeg16nXnteoJyk7IHBvbGwoKTsgfSk7DQogIGRvY3VtZW50LnF1ZXJ5U2VsZWN0b3JBbGwoJ1tk
YXRhLWZsXScpLmZvckVhY2goKHgpID0+IHgub25jbGljayA9IGFzeW5jICgpID0+IHsNCiAgICBp
ZiAoIWF3YWl0IGFzaygn15zXpteo15XXkSDXkNeqIDxiZGk+JyArIGVzYyh4LmRhdGFzZXQucG9y
dCkgKyAnPC9iZGk+INebJyArIGJkQ2hpcCh4LmRhdGFzZXQuZmwpICsgJz8g15bXlCDXnNeV16fX
lyDXkdei16jXmiDXk9en15QuJywgJ9em16jXldeRJywgJ9eR15nXmNeV15wnKSkgcmV0dXJuOw0K
ICAgIGRvY3VtZW50LnF1ZXJ5U2VsZWN0b3JBbGwoJ1tkYXRhLWZsXSxbZGF0YS1zd10nKS5mb3JF
YWNoKChiKSA9PiBiLmRpc2FibGVkID0gdHJ1ZSk7DQogICAgZmxhc2hMb2dPcGVuW3guZGF0YXNl
dC5wb3J0XSA9IGZhbHNlOw0KICAgIGNvbnN0IHIgPSBhd2FpdCBzYWZlKGFwaS5mbGFzaCh4LmRh
dGFzZXQucG9ydCwgeC5kYXRhc2V0LmZsKSwgJ9eU16bXqNeZ15HXlCcpOw0KICAgIGlmICghcikg
ZG9jdW1lbnQucXVlcnlTZWxlY3RvckFsbCgnW2RhdGEtZmxdLFtkYXRhLXN3XScpLmZvckVhY2go
KGIpID0+IGIuZGlzYWJsZWQgPSBmYWxzZSk7DQogICAgcG9sbCgpOw0KICB9KTsNCiAgZG9jdW1l
bnQucXVlcnlTZWxlY3RvckFsbCgnW2RhdGEtc3ddJykuZm9yRWFjaCgoeCkgPT4geC5vbmNsaWNr
ID0gYXN5bmMgKCkgPT4gew0KICAgIGlmICghYXdhaXQgYXNrKCfXnNeU15fXnNeZ16Mg15DXqiDX
lNeq16TXp9eZ15Mg16nXnCA8YmRpPicgKyBlc2MoeC5kYXRhc2V0LnBvcnQpICsgJzwvYmRpPiDX
nCcgKyBiZENoaXAoeC5kYXRhc2V0LnN3KSArICc/INeU15zXldeXINeZ15DXqteX15wuJywgJ9eU
15fXnNejJywgJ9eR15nXmNeV15wnKSkgcmV0dXJuOw0KICAgIGNvbnN0IG9rID0gYXdhaXQgc2Fm
ZShhcGkuY21kKHguZGF0YXNldC5wb3J0LCAncm9sZSAnICsgeC5kYXRhc2V0LnN3KSwgJ9eU15fX
nNek16og15TXqtek16fXmdeTJykgJiYgYXdhaXQgc2FmZShhcGkuY21kKHguZGF0YXNldC5wb3J0
LCAnc2F2ZScpLCAn15TXqdee15nXqNeUJykgJiYgYXdhaXQgc2FmZShhcGkuY21kKHguZGF0YXNl
dC5wb3J0LCAncmVib290JyksICfXlNeQ16rXl9eV15wnKTsNCiAgICBpZiAob2spIHRvYXN0KCfX
lNeq16TXp9eZ15Mg15TXldeX15zXoywg15TXnNeV15cg157XkNeq15fXnCcpOyBwb2xsKCk7DQog
IH0pOw0KICBkb2N1bWVudC5xdWVyeVNlbGVjdG9yQWxsKCdbZGF0YS1sb2ddJykuZm9yRWFjaCgo
eCkgPT4geC5vbmNsaWNrID0gKCkgPT4geyBmbGFzaExvZ09wZW5beC5kYXRhc2V0LmxvZ10gPSAh
Zmxhc2hMb2dPcGVuW3guZGF0YXNldC5sb2ddOyByZW5kZXJCb2FyZHMoKTsgfSk7DQp9DQovKiA9
PT09PSBsaXZlIHNjcmVlbiA9PT09PSAqLw0KY29uc3QgaGlzdCA9IHsgcnNzaTogW10sIGxvc3M6
IFtdLCBrYnBzOiBbXSB9OyAvLyBbdE1zLCB2XQ0KZnVuY3Rpb24gcHVzaEhpc3QoKSB7DQogIGNv
bnN0IHJ4ID0gYm9hcmRCeSgncngnKTsgY29uc3QgcnMgPSByeCAmJiByeC5zdGE7IGlmICghcnMp
IHJldHVybjsNCiAgY29uc3Qgbm93ID0gRGF0ZS5ub3coKTsNCiAgY29uc3QgYWRkID0gKGssIHYp
ID0+IHsgaWYgKGlzTnVtKHYpKSB7IGhpc3Rba10ucHVzaChbbm93LCB2XSk7IHdoaWxlIChoaXN0
W2tdLmxlbmd0aCAmJiBub3cgLSBoaXN0W2tdWzBdWzBdID4gNjAwMDApIGhpc3Rba10uc2hpZnQo
KTsgfSB9Ow0KICBhZGQoJ3Jzc2knLCBycy5yc3NpKTsgYWRkKCdsb3NzJywgUy5sYXN0TG9zcyk7
IGFkZCgna2JwcycsIHJzLmticHMpOw0KfQ0KZnVuY3Rpb24gbGl2ZUNmZ05vdygpIHsgY29uc3Qg
dCA9IHR4SW5mbygpOyByZXR1cm4gKHQuc3RhICYmIHQuc3RhLmNmZykgfHwge307IH0NCmZ1bmN0
aW9uIHJlbmRlckxpdmVDZmcoKSB7DQogIGNvbnN0IGNmZyA9IGxpdmVDZmdOb3coKTsNCiAgaWYg
KGRvY3VtZW50LmFjdGl2ZUVsZW1lbnQgJiYgZG9jdW1lbnQuYWN0aXZlRWxlbWVudC5kYXRhc2V0
ICYmIGRvY3VtZW50LmFjdGl2ZUVsZW1lbnQuZGF0YXNldC5jaykgcmV0dXJuOw0KICBsZXQgaCA9
ICcnOw0KICBmb3IgKGNvbnN0IGsgb2YgT2JqZWN0LmtleXMoQ0ZHKSkgew0KICAgIGNvbnN0IGN1
ciA9IGNmZ1trXTsNCiAgICBjb25zdCB2YWxzID0gQ0ZHW2tdLnNsaWNlKCk7IGlmIChjdXIgIT09
IHVuZGVmaW5lZCAmJiAhdmFscy5tYXAoU3RyaW5nKS5pbmNsdWRlcyhTdHJpbmcoY3VyKSkpIHZh
bHMucHVzaChjdXIpOw0KICAgIGggKz0gJzxsYWJlbD4nICsgZXNjKENGR19MQUJFTFtrXSB8fCBr
KSArICc8c2VsZWN0IGRhdGEtY2s9IicgKyBrICsgJyI+JyArIChjdXIgPT09IHVuZGVmaW5lZCA/
ICc8b3B0aW9uIHZhbHVlPSIiPuKAlDwvb3B0aW9uPicgOiAnJykgKw0KICAgICAgdmFscy5tYXAo
KHYpID0+ICc8b3B0aW9uIHZhbHVlPSInICsgZXNjKHYpICsgJyInICsgKFN0cmluZyh2KSA9PT0g
U3RyaW5nKGN1cikgPyAnIHNlbGVjdGVkJyA6ICcnKSArICc+JyArIGVzYyhjZmdWYWwoaywgdikp
ICsgJzwvb3B0aW9uPicpLmpvaW4oJycpICsgJzwvc2VsZWN0PjwvbGFiZWw+JzsNCiAgfQ0KICAk
KCdsaXZlQ2ZnJykuaW5uZXJIVE1MID0gaDsNCiAgZG9jdW1lbnQucXVlcnlTZWxlY3RvckFsbCgn
W2RhdGEtY2tdJykuZm9yRWFjaCgocykgPT4gcy5vbmNoYW5nZSA9IGFzeW5jICgpID0+IHsNCiAg
ICBjb25zdCBrID0gcy5kYXRhc2V0LmNrLCB2ID0gcy52YWx1ZTsNCiAgICBjb25zdCB3YXJuID0g
TElWRV9XQVJOW2tdICYmIExJVkVfV0FSTltrXSh2KTsNCiAgICBpZiAod2FybiAmJiAhYXdhaXQg
YXNrKHdhcm4sICfXqdec15cnLCAn15HXmdeY15XXnCcpKSB7IHJlbmRlckxpdmVDZmcoKTsgcmV0
dXJuOyB9DQogICAgc2VuZENmZyhrLCB2KTsNCiAgfSk7DQogIGNvbnN0IHQgPSB0eEluZm8oKTsg
Y29uc3QgcnggPSBib2FyZEJ5KCdyeCcpOw0KICBjb25zdCBsaW5rID0gY2ZnLmxpbmsgfHwgKHQu
c3RhICYmIHQuc3RhLmxpbmspOw0KICAkKCdsaXZlVmlhJykuaW5uZXJIVE1MID0gKGxpbmsgJiYg
bGluayAhPT0gJ3VzYicgJiYgcngpID8gJ9eU15LXk9eo15XXqiDXoNep15zXl9eV16og15wnICsg
YmRDaGlwKCd0eCcpICsgJyDXk9eo15ogJyArIGJkQ2hpcCgncngnKSArICcuJyA6IHQuYiA/ICfX
lNeS15PXqNeV16og16DXqdec15fXldeqINeZ16nXmdeo15XXqiDXnCcgKyBiZENoaXAoJ3R4Jykg
KyAnINeRLVVTQi4nIDogYmRDaGlwKCd0eCcpICsgJyDXnNeQINeg16jXkNeULiDXkNeZ158g15zX
kNefINec16nXnNeV15cuJzsNCiAgJCgnbGl2ZVdhcm4nKS5pbm5lckhUTUwgPSBjZmcuc2xlZXAg
JiYgY2ZnLnNsZWVwICE9PSAnbm9uZScgPyAn16nXmdedINec15E6ICcgKyBiZENoaXAoJ3R4Jykg
KyAnINeR157XpteRICcgKyBlc2MoY2ZnVmFsKCdzbGVlcCcsIGNmZy5zbGVlcCkpICsgJy4g15HX
ltee158g15TXqdeZ16DXlCDXkNeZ158g15DXldeT15nXlSDXldeQ15nXnyDXp9ep16guJyA6IGNm
Zy5yYWRpbyA9PT0gMCB8fCBjZmcucmFkaW8gPT09ICcwJyA/ICfXqdeZ150g15zXkTog15TXqNeT
15nXlSDXqdecICcgKyBiZENoaXAoJ3R4JykgKyAnINeb15HXldeZLicgOiAnJzsNCn0NCmNvbnN0
IExJVkVfV0FSTiA9IHsNCiAgc2xlZXA6ICh2KSA9PiB2ICE9PSAnbm9uZScgPyAn15TXnteZ16fX
qNeV16TXldefINeZ15nXm9eg16Eg15wnICsgZXNjKGNmZ1ZhbCgnc2xlZXAnLCB2KSkgKyAnLiDX
kdeW157XnyDXlNeW15Qg15DXmdefINeQ15XXk9eZ15Ug15XXkNeZ158g16fXqdeoLCDXldeU15XX
kCDXmdeq16LXldeo16gg15zXkdeTLicgOiAnJywNCiAgbGluazogKHYpID0+ICfXlNeX15zXpNeq
INeU16fXmdep15XXqCDXnC08YmRpPicgKyBlc2MoTElOS19OQU1FW3ZdIHx8IHYpICsgJzwvYmRp
PiDXnteg16rXp9eqINeQ16og15TXp9ep16gg15zXm9ee15Qg16nXoNeZ15XXqi4g15DXnSDXlNee
15nXp9eo15XXpNeV158g15zXkCDXl9eV15bXqCDXqteV15ogMjAg16nXoNeZ15XXqiDXlNeV15Ag
15fXldeW16gg15zXkdeTINec15TXkteT16jXlCDXlNen15XXk9ee16ouJywNCiAgcmFkaW86ICh2
KSA9PiBTdHJpbmcodikgPT09ICcwJyA/ICfXm9eZ15HXldeZINeU16jXk9eZ15Ug157XoNeq16cg
15DXqiDXlNee15nXp9eo15XXpNeV158g157XlNeT15XXoNeS15wuINeQ150g15TXldeQINec15Ag
157Xl9eV15HXqCDXkS1VU0IsINeq16bXmNeo15og15zXl9eR16gg15DXldeq15Ug15vXk9eZINec
15TXk9ec15nXpyDXqdeV15EuJyA6ICcnLA0KICBjaDogKCkgPT4gJ9ep15nXoNeV15kg16LXqNeV
16Ug157XoNeq16cg15DXqiDXlNen16nXqCDXnNeb157XlCDXqdeg15nXldeqLicsIGJsZV9waHk6
ICgpID0+ICfXqdeZ16DXldeZINen16bXkSBCTEUg157XoNeq16cg15DXqiDXlNen16nXqCDXnNeb
157XlCDXqdeg15nXldeqLicNCn07DQphc3luYyBmdW5jdGlvbiBzZW5kQ2ZnKGssIHYpIHsNCiAg
Y29uc3QgdCA9IHR4SW5mbygpOyBjb25zdCByeCA9IGJvYXJkQnkoJ3J4Jyk7IGNvbnN0IGNmZyA9
IGxpdmVDZmdOb3coKTsNCiAgY29uc3QgbGluayA9IGNmZy5saW5rIHx8ICh0LnN0YSAmJiB0LnN0
YS5saW5rKSB8fCAndXNiJzsNCiAgY29uc3QgdmlhUnggPSByeCAmJiAobGluayAhPT0gJ3VzYicg
fHwgIXQuYik7DQogIGNvbnN0IHdoYXQgPSAn16nXnNeZ15fXqiAnICsgKENGR19MQUJFTFtrXSB8
fCBrKTsNCiAgdHJ5IHsNCiAgICBpZiAodmlhUngpIHsNCiAgICAgIGF3YWl0IGFwaS5jbWQocngu
cG9ydCwgJ3R4IHNldCAnICsgayArICcgJyArIHYpOyBhd2FpdCBhcGkuY21kKHJ4LnBvcnQsICd0
eCBhcHBseScpOw0KICAgICAgaWYgKGsgPT09ICdsaW5rJyB8fCBrID09PSAnY2gnIHx8IGsgPT09
ICdibGVfcGh5JykgeyAvLyBjb29yZGluYXRlZCBzd2l0Y2g6IG1pYyBmaXJzdCwgdGhlbiB0aGUg
ZG9uZ2xlIGZvbGxvd3MNCiAgICAgICAgYXdhaXQgbmV3IFByb21pc2UoKHIpID0+IHNldFRpbWVv
dXQociwgODAwKSk7DQogICAgICAgIGF3YWl0IGFwaS5jbWQocngucG9ydCwgJ3NldCAnICsgayAr
ICcgJyArIHYpOyBhd2FpdCBhcGkuY21kKHJ4LnBvcnQsICdhcHBseScpOw0KICAgICAgfQ0KICAg
IH0gZWxzZSBpZiAodC5iKSB7DQogICAgICBhd2FpdCBhcGkuY21kKHQuYi5wb3J0LCAnc2V0ICcg
KyBrICsgJyAnICsgdik7IGF3YWl0IGFwaS5jbWQodC5iLnBvcnQsICdhcHBseScpOw0KICAgICAg
aWYgKHJ4ICYmIChrID09PSAnbGluaycgfHwgayA9PT0gJ2NoJyB8fCBrID09PSAnYmxlX3BoeScp
KSB7IGF3YWl0IGFwaS5jbWQocngucG9ydCwgJ3NldCAnICsgayArICcgJyArIHYpOyBhd2FpdCBh
cGkuY21kKHJ4LnBvcnQsICdhcHBseScpOyB9DQogICAgfSBlbHNlIHsgdG9hc3QoJ9eU157Xmden
16jXldek15XXnyDXnNeQINeg16jXkNeULiDXkNeZ158g15zXkNefINec16nXnNeV15cuJywgdHJ1
ZSk7IHJldHVybjsgfQ0KICB9IGNhdGNoIChlKSB7IHRvYXN0KHdoYXQgKyAnINeg15vXqdec15Q6
ICcgKyBlLm1lc3NhZ2UsIHRydWUpOyByZXR1cm47IH0NCiAgdG9hc3QoKENGR19MQUJFTFtrXSB8
fCBrKSArICc6ICcgKyBjZmdWYWwoaywgdikgKyAnINeg16nXnNeXLiDXlNei16jXmiDXnNee16LX
nNeUINeZ16rXoteT15vXnyDXm9ep15TXnteZ16fXqNeV16TXldefINeZ15DXqdeoLicpOw0KfQ0K
ZnVuY3Rpb24gbGl2ZVN0KCkgeyByZXR1cm4gKFMuc3RhdGUgJiYgUy5zdGF0ZS5saXZlKSB8fCB7
fTsgfQ0KZnVuY3Rpb24gcmVuZGVyTGl2ZVN0YXRzKCkgew0KICBjb25zdCByeCA9IGJvYXJkQnko
J3J4Jyk7IGNvbnN0IHJzID0gKHJ4ICYmIHJ4LnN0YSkgfHwge307IGNvbnN0IHRzID0gdHhJbmZv
KCkuc3RhIHx8IHt9Ow0KICBjb25zdCBpdGVtcyA9IFtbJ9ei15XXptee16og16fXnNeZ15jXlCcs
IHJzLnJzc2ksICdkQm0nXSwgWyfXkNeV15HXk9efJywgUy5sYXN0TG9zcywgJyUnXSwgWyfXp9em
15EnLCBycy5rYnBzLCAna2JwcyddLCBbJ9eo15nXpteV15MnLCBycy5qaXR0ZXJNcywgJ21zJ10s
IFsn15bXntefINeU15zXldeaLdeX15bXldeoJywgcnMucnR0TXMsICdtcyddLA0KICAgIFsn16jX
nteUJywgaXNOdW0oTC5ybXMpID8gTC5ybXMgOiBsaXZlU3QoKS5sZXZlbERiLCAnZEJGUyddLCBb
J9ep15nXkCcsIGlzTnVtKEwucGVhaykgPyBMLnBlYWsgOiBsaXZlU3QoKS5wZWFrRGIsICdkQkZT
J10sIFsn15jXntekXCcg157Xmden16jXldek15XXnycsIHRzLnRlbXBDLCAnwrBDJ10sIFsn16nX
oteV158g157XoteR15MnLCB0cy5jcHVNaHosICdNSHonXSwgWyfXlteZ15vXqNeV158g16TXoNeV
15knLCBpc051bSh0cy5oZWFwKSA/ICh0cy5oZWFwID4gNDA5NiA/IHRzLmhlYXAgLyAxMDI0IDog
dHMuaGVhcCkgOiB1bmRlZmluZWQsICdLQiddXTsNCiAgJCgnbGl2ZVN0YXRzJykuaW5uZXJIVE1M
ID0gaXRlbXMubWFwKCh4KSA9PiAnPGRpdiBjbGFzcz0ic3RhdCI+PGRpdiBjbGFzcz0idiI+JyAr
IGZtdE51bSh4WzFdKSArICcgPHNwYW4gY2xhc3M9InhzIG11Ij4nICsgeFsyXSArICc8L3NwYW4+
PC9kaXY+PGRpdiBjbGFzcz0iayI+JyArIHhbMF0gKyAnPC9kaXY+PC9kaXY+Jykuam9pbignJyk7
DQogICQoJ2J0blJlYycpLnRleHRDb250ZW50ID0gKFMuc3RhdGUgJiYgUy5zdGF0ZS5saXZlICYm
IFMuc3RhdGUubGl2ZS5yZWMpID8gJ+KPuSDXotem15XXqCDXlNen15zXmNeUJyA6ICfij7og15TX
p9ec15ggV0FWJzsNCn0NCmZ1bmN0aW9uIHNpemVDYW52YXMoYykgew0KICBjb25zdCBkcHIgPSB3
aW5kb3cuZGV2aWNlUGl4ZWxSYXRpbyB8fCAxOyBjb25zdCB3ID0gYy5jbGllbnRXaWR0aCB8fCAz
MDA7IGNvbnN0IGggPSBwYXJzZUludChjLmdldEF0dHJpYnV0ZSgnaGVpZ2h0JyksIDEwKTsNCiAg
aWYgKGMud2lkdGggIT09IE1hdGgucm91bmQodyAqIGRwcikpIHsgYy53aWR0aCA9IE1hdGgucm91
bmQodyAqIGRwcik7IGMuc3R5bGUuaGVpZ2h0ID0gaCArICdweCc7IH0NCiAgYy5faCA9IGg7IGNv
bnN0IGcgPSBjLmdldENvbnRleHQoJzJkJyk7IGcuc2V0VHJhbnNmb3JtKGMud2lkdGggLyB3LCAw
LCAwLCBjLndpZHRoIC8gdywgMCwgMCk7IGcuZGlyZWN0aW9uID0gJ2x0cic7IHJldHVybiBbZywg
dywgaF07DQp9DQpmdW5jdGlvbiBkcmF3U2VyaWVzKGMsIHB0cywgdW5pdCkgew0KICBjb25zdCBb
ZywgdywgaF0gPSBzaXplQ2FudmFzKGMpOyBnLmNsZWFyUmVjdCgwLCAwLCB3LCBoKTsNCiAgY29u
c3Qgbm93ID0gRGF0ZS5ub3coKTsgY29uc3QgTDAgPSAzNCwgUjAgPSA2LCBUMCA9IDgsIEIwID0g
MTY7DQogIGcuZm9udCA9ICcxMHB4IHN5c3RlbS11aSc7IGcuZmlsbFN0eWxlID0gJyM2YzdiOTAn
OyBnLnN0cm9rZVN0eWxlID0gJyMxZTI5M2EnOyBnLmxpbmVXaWR0aCA9IDE7DQogIGlmICghcHRz
Lmxlbmd0aCkgeyBnLmZpbGxUZXh0KCfXkNeZ158g16DXqteV16DXmdedJywgdyAvIDIgLSAyMCwg
aCAvIDIpOyByZXR1cm47IH0NCiAgbGV0IGxvID0gTWF0aC5taW4oLi4ucHRzLm1hcCgocCkgPT4g
cFsxXSkpLCBoaSA9IE1hdGgubWF4KC4uLnB0cy5tYXAoKHApID0+IHBbMV0pKTsNCiAgaWYgKGhp
IC0gbG8gPCAxKSB7IGhpICs9IDAuNTsgbG8gLT0gMC41OyB9DQogIGNvbnN0IG5vbm5lZyA9IGxv
ID49IDA7IGNvbnN0IHBhZCA9IChoaSAtIGxvKSAqIDAuMTsgbG8gLT0gcGFkOyBoaSArPSBwYWQ7
IGlmIChub25uZWcgJiYgbG8gPCAwKSBsbyA9IDA7DQogIGNvbnN0IFggPSAodCkgPT4gTDAgKyAo
dyAtIEwwIC0gUjApICogKDEgLSAobm93IC0gdCkgLyA2MDAwMCksIFkgPSAodikgPT4gVDAgKyAo
aCAtIFQwIC0gQjApICogKDEgLSAodiAtIGxvKSAvIChoaSAtIGxvKSk7DQogIGcudGV4dEFsaWdu
ID0gJ3JpZ2h0JzsNCiAgZm9yIChsZXQgaSA9IDA7IGkgPD0gMzsgaSsrKSB7IGNvbnN0IHYgPSBs
byArIChoaSAtIGxvKSAqIGkgLyAzOyBjb25zdCB5ID0gWSh2KTsgZy5iZWdpblBhdGgoKTsgZy5t
b3ZlVG8oTDAsIHkpOyBnLmxpbmVUbyh3IC0gUjAsIHkpOyBnLnN0cm9rZSgpOyBnLmZpbGxUZXh0
KGZtdE51bSh2KS5yZXBsYWNlKCfiiJInLCAnLScpLCBMMCAtIDQsIHkgKyAzKTsgfQ0KICBnLnRl
eHRBbGlnbiA9ICdjZW50ZXInOyBmb3IgKGNvbnN0IHMgb2YgWzYwLCAzMCwgMF0pIGcuZmlsbFRl
eHQocyA/ICctJyArIHMgKyAncycgOiAnMCcsIFgobm93IC0gcyAqIDEwMDApLCBoIC0gMyk7DQog
IGcuc3Ryb2tlU3R5bGUgPSBTRVJJRVNbMF07IGcubGluZVdpZHRoID0gMS41OyBnLmJlZ2luUGF0
aCgpOw0KICBwdHMuZm9yRWFjaCgocCwgaSkgPT4gaSA/IGcubGluZVRvKFgocFswXSksIFkocFsx
XSkpIDogZy5tb3ZlVG8oWChwWzBdKSwgWShwWzFdKSkpOyBnLnN0cm9rZSgpOw0KICBnLnRleHRB
bGlnbiA9ICdsZWZ0JzsgZy5maWxsU3R5bGUgPSAnI2NmZDhlMyc7IGcuZmlsbFRleHQoZm10TnVt
KHB0c1twdHMubGVuZ3RoIC0gMV1bMV0pLnJlcGxhY2UoJ+KIkicsICctJykgKyAnICcgKyB1bml0
LCBMMCArIDQsIFQwICsgOCk7DQp9DQpjb25zdCBMID0geyBidWY6IG5ldyBGbG9hdDMyQXJyYXko
MCksIHJhdGU6IDE2MDAwLCBzaW5jZTogMCwgcm1zOiB1bmRlZmluZWQsIHBlYWs6IHVuZGVmaW5l
ZCwgbGlzdGVuOiBmYWxzZSwgYWM6IG51bGwsIHQ6IDAsIGJ1c3k6IGZhbHNlIH07DQpmdW5jdGlv
biBwY21Gcm9tQW55KHgpIHsNCiAgaWYgKCF4KSByZXR1cm4gbnVsbDsNCiAgaWYgKEFycmF5Lmlz
QXJyYXkoeCkpIHJldHVybiBJbnQxNkFycmF5LmZyb20oeCk7DQogIGlmICh0eXBlb2YgeCA9PT0g
J3N0cmluZycpIHsgY29uc3QgYiA9IGF0b2IoeCk7IGNvbnN0IG4gPSBiLmxlbmd0aCA+PiAxOyBj
b25zdCBhID0gbmV3IEludDE2QXJyYXkobik7IGZvciAobGV0IGkgPSAwOyBpIDwgbjsgaSsrKSB7
IGNvbnN0IHYgPSBiLmNoYXJDb2RlQXQoMiAqIGkpIHwgKGIuY2hhckNvZGVBdCgyICogaSArIDEp
IDw8IDgpOyBhW2ldID0gdiA+IDMyNzY3ID8gdiAtIDY1NTM2IDogdjsgfSByZXR1cm4gYTsgfQ0K
ICByZXR1cm4gbnVsbDsNCn0NCmFzeW5jIGZ1bmN0aW9uIHB1bGxQY20oKSB7DQogIGlmIChMLmJ1
c3kpIHJldHVybjsgTC5idXN5ID0gdHJ1ZTsNCiAgdHJ5IHsNCiAgICBjb25zdCByID0gYXdhaXQg
YXBpLmxpdmVQY20oTC5zaW5jZSk7DQogICAgaWYgKCFyKSByZXR1cm47DQogICAgY29uc3Qgbngg
PSBwaWNrKHIsICduZXh0JywgJ3NlcScsICdzaW5jZScsICduJyk7IGlmIChueCAhPT0gdW5kZWZp
bmVkKSBMLnNpbmNlID0gbng7DQogICAgaWYgKGlzTnVtKHIucmF0ZSkpIEwucmF0ZSA9IHIucmF0
ZTsNCiAgICBsZXQgY2h1bmtzID0gci5jaHVua3MgfHwgci5wY20gfHwgci5kYXRhIHx8IHIuc2Ft
cGxlcyB8fCBbXTsNCiAgICBpZiAoIUFycmF5LmlzQXJyYXkoY2h1bmtzKSB8fCAoY2h1bmtzLmxl
bmd0aCAmJiB0eXBlb2YgY2h1bmtzWzBdID09PSAnbnVtYmVyJykpIGNodW5rcyA9IFtjaHVua3Nd
Ow0KICAgIGZvciAoY29uc3QgYyBvZiBjaHVua3MpIHsNCiAgICAgIGNvbnN0IGEgPSBwY21Gcm9t
QW55KGMgJiYgdHlwZW9mIGMgPT09ICdvYmplY3QnICYmICFBcnJheS5pc0FycmF5KGMpID8gcGlj
ayhjLCAncGNtJywgJ2RhdGEnLCAnYjY0JywgJ3NhbXBsZXMnKSA6IGMpOw0KICAgICAgaWYgKGMg
JiYgaXNOdW0oYy5yYXRlKSkgTC5yYXRlID0gYy5yYXRlOw0KICAgICAgaWYgKCFhIHx8ICFhLmxl
bmd0aCkgY29udGludWU7DQogICAgICBjb25zdCBmID0gbmV3IEZsb2F0MzJBcnJheShhLmxlbmd0
aCk7IGZvciAobGV0IGkgPSAwOyBpIDwgYS5sZW5ndGg7IGkrKykgZltpXSA9IGFbaV0gLyAzMjc2
ODsNCiAgICAgIGNvbnN0IGtlZXAgPSBNYXRoLm1pbihMLnJhdGUgKiAyLCBMLmJ1Zi5sZW5ndGgg
KyBmLmxlbmd0aCk7IGNvbnN0IG5iID0gbmV3IEZsb2F0MzJBcnJheShrZWVwKTsNCiAgICAgIGNv
bnN0IG9sZCA9IEwuYnVmLnN1YmFycmF5KE1hdGgubWF4KDAsIEwuYnVmLmxlbmd0aCAtIChrZWVw
IC0gZi5sZW5ndGgpKSk7IG5iLnNldChvbGQsIDApOyBuYi5zZXQoZi5zdWJhcnJheShNYXRoLm1h
eCgwLCBmLmxlbmd0aCAtIGtlZXApKSwgb2xkLmxlbmd0aCk7IEwuYnVmID0gbmI7DQogICAgICBp
ZiAoTC5saXN0ZW4pIHBsYXlDaHVuayhmKTsNCiAgICAgIGxldCBzID0gMCwgcCA9IDA7IGZvciAo
Y29uc3QgdiBvZiBmKSB7IHMgKz0gdiAqIHY7IGNvbnN0IGF2ID0gTWF0aC5hYnModik7IGlmIChh
diA+IHApIHAgPSBhdjsgfQ0KICAgICAgTC5ybXMgPSAxMCAqIE1hdGgubG9nMTAocyAvIGYubGVu
Z3RoICsgMWUtMTIpOyBMLnBlYWsgPSAyMCAqIE1hdGgubG9nMTAocCArIDFlLTkpOw0KICAgIH0N
CiAgfSBjYXRjaCAoZSkgeyAvKiBob3N0IG1heSBub3Qgc3RyZWFtIHlldCAqLyB9IGZpbmFsbHkg
eyBMLmJ1c3kgPSBmYWxzZTsgfQ0KfQ0KZnVuY3Rpb24gcGxheUNodW5rKGYpIHsNCiAgaWYgKCFM
LmFjKSByZXR1cm47DQogIGNvbnN0IGIgPSBMLmFjLmNyZWF0ZUJ1ZmZlcigxLCBmLmxlbmd0aCwg
TC5yYXRlKTsgYi5jb3B5VG9DaGFubmVsKGYsIDApOw0KICBjb25zdCBzID0gTC5hYy5jcmVhdGVC
dWZmZXJTb3VyY2UoKTsgcy5idWZmZXIgPSBiOyBzLmNvbm5lY3QoTC5hYy5kZXN0aW5hdGlvbik7
DQogIGNvbnN0IG5vdyA9IEwuYWMuY3VycmVudFRpbWU7IGlmIChMLnQgPCBub3cgKyAwLjA1IHx8
IEwudCA+IG5vdyArIDEuMCkgTC50ID0gbm93ICsgMC4xNTsNCiAgcy5zdGFydChMLnQpOyBMLnQg
Kz0gYi5kdXJhdGlvbjsNCn0NCmZ1bmN0aW9uIGRyYXdXYXZlKCkgew0KICBjb25zdCBjID0gJCgn
Y3ZXYXZlJyk7IGNvbnN0IFtnLCB3LCBoXSA9IHNpemVDYW52YXMoYyk7IGcuY2xlYXJSZWN0KDAs
IDAsIHcsIGgpOw0KICBjb25zdCB2dSA9IDQ2OyBjb25zdCBXID0gdyAtIHZ1IC0gODsNCiAgZy5z
dHJva2VTdHlsZSA9ICcjMWUyOTNhJzsgZy5iZWdpblBhdGgoKTsgZy5tb3ZlVG8oMCwgaCAvIDIp
OyBnLmxpbmVUbyhXLCBoIC8gMik7IGcuc3Ryb2tlKCk7DQogIGNvbnN0IG4gPSBNYXRoLm1pbihM
LmJ1Zi5sZW5ndGgsIE1hdGgucm91bmQoTC5yYXRlICogMC4wOCkpOyBjb25zdCBhID0gTC5idWYu
c3ViYXJyYXkoTC5idWYubGVuZ3RoIC0gbik7DQogIGlmIChuKSB7DQogICAgZy5zdHJva2VTdHls
ZSA9IFNFUklFU1swXTsgZy5saW5lV2lkdGggPSAxOyBnLmJlZ2luUGF0aCgpOw0KICAgIGNvbnN0
IHN0ZXAgPSBuIC8gVzsNCiAgICBmb3IgKGxldCB4ID0gMDsgeCA8IFc7IHgrKykgeyBsZXQgbW4g
PSAxLCBteCA9IC0xOyBjb25zdCBzMCA9IE1hdGguZmxvb3IoeCAqIHN0ZXApLCBzMSA9IE1hdGgu
bWF4KHMwICsgMSwgTWF0aC5mbG9vcigoeCArIDEpICogc3RlcCkpOyBmb3IgKGxldCBpID0gczA7
IGkgPCBzMSAmJiBpIDwgbjsgaSsrKSB7IGNvbnN0IHYgPSBhW2ldOyBpZiAodiA8IG1uKSBtbiA9
IHY7IGlmICh2ID4gbXgpIG14ID0gdjsgfSBpZiAobW4gPiBteCkgY29udGludWU7IGcubW92ZVRv
KHggKyAuNSwgaCAvIDIgLSBteCAqIGggLyAyKTsgZy5saW5lVG8oeCArIC41LCBoIC8gMiAtIG1u
ICogaCAvIDIgKyAuNSk7IH0NCiAgICBnLnN0cm9rZSgpOw0KICB9IGVsc2UgeyBnLmZpbGxTdHls
ZSA9ICcjNmM3YjkwJzsgZy5mb250ID0gJzExcHggc3lzdGVtLXVpJzsgZy5maWxsVGV4dCgn15DX
mdefINeQ15XXk9eZ15Ug15fXmScsIFcgLyAyIC0gMzAsIGggLyAyIC0gNik7IH0NCiAgLy8gVlUg
KHNjYWxlIC02MC4uMCBkQkZTKQ0KICBjb25zdCB4MCA9IHcgLSB2dTsgZy5maWxsU3R5bGUgPSAn
IzBmMTUxZic7IGcuZmlsbFJlY3QoeDAsIDQsIDE0LCBoIC0gOCk7DQogIGNvbnN0IFlkID0gKGQp
ID0+IDQgKyAoaCAtIDgpICogKE1hdGgubWluKDAsIE1hdGgubWF4KC02MCwgZCkpIC8gLTYwKTsN
CiAgaWYgKGlzTnVtKEwucm1zKSkgeyBnLmZpbGxTdHlsZSA9ICcjNGE2ZmE4JzsgZy5maWxsUmVj
dCh4MCwgWWQoTC5ybXMpLCAxNCwgaCAtIDQgLSBZZChMLnJtcykpOyB9DQogIGlmIChpc051bShM
LnBlYWspKSB7IGcuZmlsbFN0eWxlID0gJyNjMGM4ZDQnOyBnLmZpbGxSZWN0KHgwLCBZZChMLnBl
YWspLCAxNCwgMik7IH0NCiAgZy5maWxsU3R5bGUgPSAnIzZjN2I5MCc7IGcuZm9udCA9ICc5cHgg
c3lzdGVtLXVpJzsgZy50ZXh0QWxpZ24gPSAnbGVmdCc7DQogIGZvciAoY29uc3QgZCBvZiBbMCwg
LTIwLCAtNDAsIC02MF0pIGcuZmlsbFRleHQoU3RyaW5nKGQpLCB4MCArIDE3LCBZZChkKSArIDMp
Ow0KfQ0KZnVuY3Rpb24gZHJhd0xpdmUoKSB7DQogIGlmIChTLnNjcmVlbiAhPT0gJ2xpdmUnKSBy
ZXR1cm47DQogIGRyYXdXYXZlKCk7IGRyYXdTZXJpZXMoJCgnY3ZSc3NpJyksIGhpc3QucnNzaSwg
J2RCbScpOyBkcmF3U2VyaWVzKCQoJ2N2TG9zcycpLCBoaXN0Lmxvc3MsICclJyk7IGRyYXdTZXJp
ZXMoJCgnY3ZLYnBzJyksIGhpc3Qua2JwcywgJ2ticHMnKTsgcmVuZGVyTGl2ZVN0YXRzKCk7DQp9
DQokKCdidG5MaXN0ZW4nKS5vbmNsaWNrID0gKCkgPT4gew0KICBMLmxpc3RlbiA9ICFMLmxpc3Rl
bjsNCiAgaWYgKEwubGlzdGVuICYmICFMLmFjKSB7IHRyeSB7IEwuYWMgPSBuZXcgKHdpbmRvdy5B
dWRpb0NvbnRleHQgfHwgd2luZG93LndlYmtpdEF1ZGlvQ29udGV4dCkoKTsgfSBjYXRjaCAoZSkg
eyB0b2FzdCgnV2ViQXVkaW8g15zXkCDXltee15nXnycpOyBMLmxpc3RlbiA9IGZhbHNlOyB9IH0N
CiAgaWYgKEwuYWMgJiYgTC5hYy5zdGF0ZSA9PT0gJ3N1c3BlbmRlZCcpIEwuYWMucmVzdW1lKCk7
DQogICQoJ2J0bkxpc3RlbicpLnRleHRDb250ZW50ID0gTC5saXN0ZW4gPyAn8J+UhyDXlNek16HX
pyDXqdee15nXoteUJyA6ICfwn5SKINep157XoiDXkdeo157Xp9eV15zXmdedJzsNCn07DQokKCdi
dG5SZWMnKS5vbmNsaWNrID0gYXN5bmMgKCkgPT4geyBjb25zdCBvbiA9ICEoUy5zdGF0ZSAmJiBT
LnN0YXRlLmxpdmUgJiYgUy5zdGF0ZS5saXZlLnJlYyk7IGNvbnN0IHIgPSBhd2FpdCBzYWZlKGFw
aS5saXZlUmVjKG9uKSwgJ9eU15TXp9ec15jXlCcpOyBpZiAocikgdG9hc3Qob24gPyAn157Xp9ec
15nXmCcgOiAn15TXlNen15zXmNeUINeg16nXnteo15QnKTsgcG9sbCgpOyB9Ow0KJCgnYnRuU25h
cCcpLm9uY2xpY2sgPSBhc3luYyAoKSA9PiB7IGNvbnN0IHIgPSBhd2FpdCBzYWZlKGFwaS5zbmFw
c2hvdCgkKCdzbmFwTm90ZXMnKS52YWx1ZSksICfXqdee15nXqNeqINem15nXnNeV150g15TXntem
15EnKTsgaWYgKHIpIHsgJCgnc25hcE5vdGVzJykudmFsdWUgPSAnJzsgdG9hc3QoJ9eg16nXnteo
LiDXkNek16nXqCDXnNek16rXldeXINeQ15XXqteVINeR15zXqdeV16DXmdeqINeq15XXpteQ15XX
qi4nKTsgfSB9Ow0KDQovKiA9PT09PSByZXN1bHRzIHNjcmVlbiA9PT09PSAqLw0KYXN5bmMgZnVu
Y3Rpb24gbG9hZFJlc3VsdHMoKSB7IGNvbnN0IHIgPSBhd2FpdCBzYWZlKGFwaS5yZXN1bHRzKCks
ICfXqteV16bXkNeV16onKTsgaWYgKHIpIFMucnVucyA9IG5vcm1SdW5zKHIpOyB9DQpmdW5jdGlv
biByZW5kZXJSZXN1bHRzKCkgew0KICBjb25zdCBmcyA9ICQoJ2ZTdGFnZScpLCBmdCA9ICQoJ2ZU
ZXN0JyksIGZiID0gJCgnZkJvYXJkJyk7DQogIGNvbnN0IGtlZXAgPSBbZnMudmFsdWUsIGZ0LnZh
bHVlLCBmYi52YWx1ZV07DQogIGZzLmlubmVySFRNTCA9ICc8b3B0aW9uIHZhbHVlPSIiPteb15wg
15TXqdec15HXmdedPC9vcHRpb24+JyArIFMuY2F0LnN0YWdlcy5tYXAoKHMpID0+ICc8b3B0aW9u
IHZhbHVlPSInICsgZXNjKHMuaWQpICsgJyI+JyArIGVzYyhzLmlkICsgJyDCtyAnICsgcy5uYW1l
KSArICc8L29wdGlvbj4nKS5qb2luKCcnKTsNCiAgY29uc3QgdGVzdElkcyA9IFsuLi5uZXcgU2V0
KFMucnVucy5tYXAoKHIpID0+IHIudGVzdElkKSldOw0KICBmdC5pbm5lckhUTUwgPSAnPG9wdGlv
biB2YWx1ZT0iIj7Xm9ecINeU15HXk9eZ16fXldeqPC9vcHRpb24+JyArIHRlc3RJZHMubWFwKChp
ZCkgPT4gJzxvcHRpb24gdmFsdWU9IicgKyBlc2MoaWQpICsgJyI+JyArIGVzYyhTLmJ5SWRbaWRd
ID8gUy5ieUlkW2lkXS50aXRsZSA6IGlkKSArICc8L29wdGlvbj4nKS5qb2luKCcnKTsNCiAgY29u
c3QgYmRzID0gWy4uLm5ldyBTZXQoUy5ydW5zLm1hcCgocikgPT4gci5ib2FyZCkuZmlsdGVyKEJv
b2xlYW4pKV07DQogIGZiLmlubmVySFRNTCA9ICc8b3B0aW9uIHZhbHVlPSIiPteb15wg15TXnNeV
15fXldeqPC9vcHRpb24+JyArIGJkcy5tYXAoKGIpID0+ICc8b3B0aW9uPicgKyBlc2MoYikgKyAn
PC9vcHRpb24+Jykuam9pbignJyk7DQogIGZzLnZhbHVlID0ga2VlcFswXTsgZnQudmFsdWUgPSB0
ZXN0SWRzLmluY2x1ZGVzKGtlZXBbMV0pID8ga2VlcFsxXSA6ICcnOyBmYi52YWx1ZSA9IGJkcy5p
bmNsdWRlcyhrZWVwWzJdKSA/IGtlZXBbMl0gOiAnJzsNCiAgY29uc3Qgcm93cyA9IFMucnVucy5m
aWx0ZXIoKHIpID0+IHsNCiAgICBjb25zdCB0ID0gUy5ieUlkW3IudGVzdElkXTsNCiAgICBpZiAo
ZnMudmFsdWUgJiYgKCF0IHx8IFN0cmluZyh0LnN0YWdlKSAhPT0gZnMudmFsdWUpKSByZXR1cm4g
ZmFsc2U7DQogICAgaWYgKGZ0LnZhbHVlICYmIHIudGVzdElkICE9PSBmdC52YWx1ZSkgcmV0dXJu
IGZhbHNlOw0KICAgIGlmIChmYi52YWx1ZSAmJiByLmJvYXJkICE9PSBmYi52YWx1ZSkgcmV0dXJu
IGZhbHNlOw0KICAgIHJldHVybiB0cnVlOw0KICB9KTsNCiAgUy5jbXBTZWwgPSBTLmNtcFNlbCB8
fCB7fTsNCiAgY29uc3QgY2sgPSBjbXBLZXkoKTsNCiAgJCgncnVuc0JvZHknKS5pbm5lckhUTUwg
PSByb3dzLmxlbmd0aCA/IHJvd3MubWFwKChyKSA9PiB7DQogICAgY29uc3QgdCA9IFMuYnlJZFty
LnRlc3RJZF07DQogICAgY29uc3QgY2ZnID0gKHIuc3RlcHNbMF0gJiYgci5zdGVwc1swXS5jZmcp
IHx8ICh0ICYmIHQucGFyYW1zKSB8fCB7fTsNCiAgICBjb25zdCBzd2sgPSBzdGVwQ29sS2V5KHQg
fHwge30sIHIpOyBjb25zdCBjcyA9IFsnbGluaycsICdjb2RlYycsICdyYXRlJywgJ3R4cHdyJ10u
ZmlsdGVyKChrKSA9PiBjZmdba10gIT09IHVuZGVmaW5lZCAmJiBrICE9PSBzd2spLm1hcCgoaykg
PT4gY2ZnQ2hpcChrLCBjZmdba10pKS5jb25jYXQoc3drID8gWyfXntep16rXoNeUOiAnICsgKENG
R19MQUJFTFtzd2tdIHx8IHN3ayldIDogW10pLmpvaW4oJyDCtyAnKTsNCiAgICBjb25zdCBydCA9
IHIuc3RlcHMubWFwKChzKSA9PiBzLmZpZWxkcy5yYXRpbmcpLmZpbHRlcigodikgPT4gdiAhPT0g
dW5kZWZpbmVkICYmIHYgIT09IG51bGwgJiYgdiAhPT0gJycpOw0KICAgIGNvbnN0IG90aGVyID0g
Y2sgIT09IG51bGwgJiYgIVMuY21wU2VsW3IuaWRdICYmIHhLZXlPZihyKSAhPT0gY2s7DQogICAg
Y29uc3Qgc3RhZ2UgPSB0ID8gKFMuY2F0LnN0YWdlcy5maW5kKCh4KSA9PiBTdHJpbmcoeC5pZCkg
PT09IFN0cmluZyh0LnN0YWdlKSkgfHwge30pLm5hbWUgfHwgdC5zdGFnZSA6ICfigJQnOw0KICAg
IHJldHVybiAnPHRyPjx0ZD48aW5wdXQgdHlwZT0iY2hlY2tib3giIGRhdGEtY21wPSInICsgZXNj
KHIuaWQpICsgJyInICsgKFMuY21wU2VsW3IuaWRdID8gJyBjaGVja2VkJyA6ICcnKSArIChvdGhl
ciA/ICcgZGlzYWJsZWQgdGl0bGU9Item15nXqCBYINep15XXoNeUINee15TXqNeZ16bXldeqINep
16HXmdee16DXqiInIDogJycpICsgJz48L3RkPjx0ZCBjbGFzcz0ibnVtIj4nICsgZXNjKGZtdFRp
bWUoci50aW1lKSkgKyAnPC90ZD48dGQ+PGEgZGF0YS1vcGVuPSInICsgZXNjKHIuaWQpICsgJyI+
JyArIGJpZGkodCA/IHQudGl0bGUgOiAn16bXmdec15XXnSDXntem15EgKNeX15kpJykgKyAnPC9h
PjwvdGQ+PHRkPicgKyBlc2Moc3RhZ2UpICsNCiAgICAgICc8L3RkPjx0ZCBzdHlsZT0id2hpdGUt
c3BhY2U6bm93cmFwIj4nICsgYmRDaGlwKCd0eCcpICsgKHIuYm9hcmQgPyAnIDxiZGk+JyArIGVz
YyhyLmJvYXJkKSArICc8L2JkaT4nIDogJycpICsgJzwvdGQ+PHRkIGNsYXNzPSJudW0iPicgKyBy
LnN0ZXBzLmxlbmd0aCArICc8L3RkPjx0ZCBjbGFzcz0ibXUiPicgKyBiaWRpKGNzKSArICc8L3Rk
Pjx0ZCBjbGFzcz0ibnVtIj4nICsgZXNjKHJ0LmpvaW4oJyDCtyAnKSB8fCAn4oCUJykgKyAnPC90
ZD48dGQgY2xhc3M9Im11IiBzdHlsZT0ibWF4LXdpZHRoOjIwMHB4O292ZXJmbG93OmhpZGRlbjt0
ZXh0LW92ZXJmbG93OmVsbGlwc2lzO3doaXRlLXNwYWNlOm5vd3JhcCIgdGl0bGU9IicgKyBlc2Mo
ci5ub3RlcykgKyAnIj4nICsgYmlkaShyLm5vdGVzIHx8ICcnKSArICc8L3RkPjx0ZCBjbGFzcz0i
bXUiPicgKyBlc2MoU1RBVFVTX05BTUVbci5zdGF0dXNdIHx8IHIuc3RhdHVzKSArICc8L3RkPjwv
dHI+JzsNCiAgfSkuam9pbignJykgOiAnPHRyPjx0ZCBjb2xzcGFuPSIxMCIgY2xhc3M9ImVtcHR5
Ij7XkNeZ158g16rXldem15DXldeqLjwvdGQ+PC90cj4nOw0KICBkb2N1bWVudC5xdWVyeVNlbGVj
dG9yQWxsKCdbZGF0YS1jbXBdJykuZm9yRWFjaCgoYykgPT4gYy5vbmNoYW5nZSA9ICgpID0+IHsN
CiAgICBjb25zdCByID0gUy5ydW5zLmZpbmQoKHgpID0+IFN0cmluZyh4LmlkKSA9PT0gYy5kYXRh
c2V0LmNtcCk7IGNvbnN0IGsgPSBjbXBLZXkoKTsNCiAgICBpZiAoYy5jaGVja2VkICYmIGsgIT09
IG51bGwgJiYgciAmJiB4S2V5T2YocikgIT09IGspIHsgYy5jaGVja2VkID0gZmFsc2U7IHRvYXN0
KCfXkNek16nXqCDXnNeU16nXldeV16og16jXpyDXqNeZ16bXldeqINei150g15DXldeq15Ug16bX
mdeoIFgnLCB0cnVlKTsgcmV0dXJuOyB9DQogICAgUy5jbXBTZWxbYy5kYXRhc2V0LmNtcF0gPSBj
LmNoZWNrZWQ7IHJlbmRlclJlc3VsdHMoKTsNCiAgfSk7DQogIGRvY3VtZW50LnF1ZXJ5U2VsZWN0
b3JBbGwoJ1tkYXRhLW9wZW5dJykuZm9yRWFjaCgoYSkgPT4gYS5vbmNsaWNrID0gKCkgPT4geyBj
b25zdCByID0gUy5ydW5zLmZpbmQoKHgpID0+IFN0cmluZyh4LmlkKSA9PT0gYS5kYXRhc2V0Lm9w
ZW4pOyBpZiAoIXIpIHJldHVybjsgaWYgKCFTLmJ5SWRbci50ZXN0SWRdKSB7IG9wZW5SdW5Nb2Rh
bChyKTsgcmV0dXJuOyB9IFMuc2VsID0gci50ZXN0SWQ7IFMuc2VsUnVuW3IudGVzdElkXSA9IHIu
aWQ7IFMucmVzT3BlbltyLnRlc3RJZF0gPSB0cnVlOyBzaG93KCd0ZXN0cycpOyByZW5kZXJUcmVl
KCk7IHJlbmRlckRldGFpbCgpOyB9KTsNCiAgW2ZzLCBmdCwgZmJdLmZvckVhY2goKHgpID0+IHgu
b25jaGFuZ2UgPSByZW5kZXJSZXN1bHRzKTsNCiAgJCgnY3N2TGluaycpLmhyZWYgPSBhcGkuY3N2
VXJsKCk7DQogIHJlbmRlckNtcE1ldHJpY3MoKTsgZHJhd0NvbXBhcmUoKTsNCn0NCmZ1bmN0aW9u
IGNtcFJ1bnMoKSB7IHJldHVybiBTLnJ1bnMuZmlsdGVyKChyKSA9PiBTLmNtcFNlbCAmJiBTLmNt
cFNlbFtyLmlkXSk7IH0NCi8vIHgga2V5IG9mIGEgcnVuIGZvciBjb21wYXJlOiBzd2VlcCBrZXks
IGVsc2UgbWFudWFsLXN3ZWVwIGZpZWxkLCBlbHNlIHN0ZXAgbnVtYmVyDQpmdW5jdGlvbiB4S2V5
T2YocikgeyBjb25zdCB0ID0gUy5ieUlkW3IudGVzdElkXSB8fCB7fTsgcmV0dXJuIHN0ZXBDb2xL
ZXkodCwgcikgfHwgKHQubWFudWFsX3N3ZWVwICYmICdtOicgKyB0Lm1hbnVhbF9zd2VlcC5maWVs
ZCkgfHwgJyMnOyB9DQpmdW5jdGlvbiBjbXBLZXkoKSB7IGNvbnN0IGMgPSBjbXBSdW5zKCk7IHJl
dHVybiBjLmxlbmd0aCA/IHhLZXlPZihjWzBdKSA6IG51bGw7IH0NCi8vIHNuYXBzaG90IC8gdW5r
bm93bi10ZXN0IHJ1bjogZ2VuZXJpYyByZWFkLW9ubHkgdmlldw0KZnVuY3Rpb24gb3BlblJ1bk1v
ZGFsKHIpIHsNCiAgY29uc3QgbWsgPSBbLi4ubmV3IFNldChyLnN0ZXBzLmZsYXRNYXAoKHMpID0+
IE9iamVjdC5rZXlzKHMubWV0cmljcyB8fCB7fSkpKV07DQogIGxldCBoID0gJzxkaXYgY2xhc3M9
InJvdyI+PGgxIHN0eWxlPSJmbGV4OjEiPtem15nXnNeV150g157XpteRIMK3IDxiZGkgY2xhc3M9
Im51bSI+JyArIGVzYyhmbXRUaW1lKHIudGltZSkpICsgJzwvYmRpPjwvaDE+PGJ1dHRvbiBpZD0i
cm1DbG9zZSI+16HXkteV16g8L2J1dHRvbj48L2Rpdj4nOw0KICBpZiAoci5ub3RlcykgaCArPSAn
PGRpdiBjbGFzcz0id2h5Ij4nICsgYmlkaShyLm5vdGVzKSArICc8L2Rpdj4nOw0KICBjb25zdCBj
ZmcgPSAoci5zdGVwc1swXSAmJiByLnN0ZXBzWzBdLmNmZykgfHwge307DQogIGggKz0gJzxkaXYg
Y2xhc3M9ImNoaXBzIj4nICsgT2JqZWN0LmtleXMoY2ZnKS5maWx0ZXIoKGspID0+IENGR19MQUJF
TFtrXSkubWFwKChrKSA9PiBjZmdDaGlwSHRtbChrLCBjZmdba10pKS5qb2luKCcnKSArICc8L2Rp
dj4nOw0KICBoICs9ICc8dGFibGUgY2xhc3M9InN0Ij48dGhlYWQ+PHRyPjx0aD4jPC90aD4nICsg
bWsubWFwKChtKSA9PiAnPHRoPicgKyBlc2MoKE1FVFJJQ1NbbV0gfHwgW21dKVswXSkgKyAnPHNw
YW4gY2xhc3M9InUiPjxiZGk+JyArIGVzYygoTUVUUklDU1ttXSB8fCBbXSlbMV0gfHwgUy51bml0
c1ttXSB8fCAnJykgKyAnPC9iZGk+PC9zcGFuPjwvdGg+Jykuam9pbignJykgKyAnPHRoPjwvdGg+
PC90cj48L3RoZWFkPjx0Ym9keT4nICsNCiAgICByLnN0ZXBzLm1hcCgocywgaSkgPT4gJzx0cj48
dGQgY2xhc3M9Im11Ij4nICsgKGkgKyAxKSArICc8L3RkPicgKyBtay5tYXAoKG0pID0+IG0gPT09
ICdmcicgPyAnPHRkPicgKyBmbXRGcihzLm1ldHJpY3MuZnIpICsgJzwvdGQ+JyA6ICc8dGQgY2xh
c3M9Im4iPicgKyBmbXROdW0ocy5tZXRyaWNzW21dLCBtKSArICc8L3RkPicpLmpvaW4oJycpICsg
Jzx0ZD4nICsgKHMud2F2ID8gJzxidXR0b24gY2xhc3M9InhzIiBkYXRhLW1wbGF5PSInICsgZXNj
KHMud2F2KSArICciPuKWtiDXoNeS1588L2J1dHRvbj4nIDogJycpICsgJzwvdGQ+PC90cj4nKS5q
b2luKCcnKSArICc8L3Rib2R5PjwvdGFibGU+JzsNCiAgJCgncnVuTW9kYWxJbicpLmlubmVySFRN
TCA9IGg7ICQoJ3J1bk1vZGFsJykuY2xhc3NMaXN0LmFkZCgnb24nKTsNCiAgY29uc3QgY2xvc2Ug
PSAoKSA9PiAkKCdydW5Nb2RhbCcpLmNsYXNzTGlzdC5yZW1vdmUoJ29uJyk7DQogICQoJ3JtQ2xv
c2UnKS5vbmNsaWNrID0gY2xvc2U7ICQoJ3J1bk1vZGFsJykub25jbGljayA9IChlKSA9PiB7IGlm
IChlLnRhcmdldCA9PT0gJCgncnVuTW9kYWwnKSkgY2xvc2UoKTsgfTsNCiAgJCgncnVuTW9kYWxJ
bicpLnF1ZXJ5U2VsZWN0b3JBbGwoJ1tkYXRhLW1wbGF5XScpLmZvckVhY2goKGIpID0+IGIub25j
bGljayA9ICgpID0+IHsgY29uc3QgcCA9ICQoJ3BsYXllcicpOyBwLnNyYyA9IGFwaS53YXZVcmwo
Yi5kYXRhc2V0Lm1wbGF5LmluZGV4T2YoJy8nKSA8IDAgPyByLmlkICsgJy8nICsgYi5kYXRhc2V0
Lm1wbGF5IDogYi5kYXRhc2V0Lm1wbGF5KTsgcC5wbGF5KCkuY2F0Y2goKGUpID0+IHRvYXN0KCfX
lNeg15LXmdeg15Qg16DXm9ep15zXlDogJyArIGUubWVzc2FnZSwgdHJ1ZSkpOyB9KTsNCn0NCmZ1
bmN0aW9uIHJlbmRlckNtcE1ldHJpY3MoKSB7DQogIGNvbnN0IHNlbCA9ICQoJ2NNZXRyaWMnKTsg
Y29uc3Qga2VlcCA9IHNlbC52YWx1ZTsgY29uc3Qga3MgPSBuZXcgU2V0KCk7DQogIGZvciAoY29u
c3QgciBvZiBjbXBSdW5zKCkpIGZvciAoY29uc3QgcyBvZiByLnN0ZXBzKSBmb3IgKGNvbnN0IGsg
b2YgT2JqZWN0LmtleXMocy5tZXRyaWNzIHx8IHt9KSkgaWYgKGsgIT09ICdmcicgJiYgaXNOdW0o
TnVtYmVyKHMubWV0cmljc1trXSkpKSBrcy5hZGQoayk7DQogIGZvciAoY29uc3QgciBvZiBjbXBS
dW5zKCkpIGZvciAoY29uc3QgcyBvZiByLnN0ZXBzKSBmb3IgKGNvbnN0IGsgb2YgT2JqZWN0Lmtl
eXMocy5maWVsZHMgfHwge30pKSBpZiAoayAhPT0gJ25vdGVzJyAmJiBrICE9PSAnb2JzdGFjbGUn
ICYmIHMuZmllbGRzW2tdICE9PSAnJyAmJiBpc0Zpbml0ZShOdW1iZXIocy5maWVsZHNba10pKSkg
a3MuYWRkKCdmOicgKyBrKTsNCiAgY29uc3QgbGlzdCA9IFsuLi5rc107DQogIHNlbC5pbm5lckhU
TUwgPSBsaXN0Lmxlbmd0aCA/IGxpc3QubWFwKChrKSA9PiB7IGNvbnN0IG0gPSBrLnN0YXJ0c1dp
dGgoJ2Y6JykgPyBNQU5VQUxbay5zbGljZSgyKV0gOiBNRVRSSUNTW2tdOyByZXR1cm4gJzxvcHRp
b24gdmFsdWU9IicgKyBlc2MoaykgKyAnIj4nICsgZXNjKChtID8gbVswXSArICcgKCcgKyBtWzFd
ICsgJyknIDogaykpICsgJzwvb3B0aW9uPic7IH0pLmpvaW4oJycpIDogJzxvcHRpb24gdmFsdWU9
IiI+16HXntefINeo15nXpteV16og15HXmNeR15zXlDwvb3B0aW9uPic7DQogIGlmIChsaXN0Lmlu
Y2x1ZGVzKGtlZXApKSBzZWwudmFsdWUgPSBrZWVwOw0KICBzZWwub25jaGFuZ2UgPSBkcmF3Q29t
cGFyZTsNCn0NCmZ1bmN0aW9uIGRyYXdDb21wYXJlKCkgew0KICBjb25zdCBjID0gJCgnY3ZDbXAn
KTsgY29uc3QgW2csIHcsIGhdID0gc2l6ZUNhbnZhcyhjKTsgZy5jbGVhclJlY3QoMCwgMCwgdywg
aCk7DQogIGNvbnN0IGtleSA9ICQoJ2NNZXRyaWMnKS52YWx1ZTsgY29uc3QgcnVucyA9IGNtcFJ1
bnMoKTsNCiAgZy5mb250ID0gJzExcHggc3lzdGVtLXVpJzsgZy5maWxsU3R5bGUgPSAnIzZjN2I5
MCc7DQogIGlmICgha2V5IHx8ICFydW5zLmxlbmd0aCkgeyBnLnRleHRBbGlnbiA9ICdjZW50ZXIn
OyBnLmZpbGxUZXh0KCfXodee158g16jXmdem15XXqiDXkdeY15HXnNeUINeV15HXl9eoINee15PX
kycsIHcgLyAyLCBoIC8gMik7ICQoJ2NtcExlZ2VuZCcpLmlubmVySFRNTCA9ICcnOyByZXR1cm47
IH0NCiAgY29uc3QgZ2V0ID0gKHMpID0+IGtleS5zdGFydHNXaXRoKCdmOicpID8gTnVtYmVyKHMu
ZmllbGRzW2tleS5zbGljZSgyKV0pIDogTnVtYmVyKG1ldHJpY1ZhbChzLm1ldHJpY3MsIGtleSkp
Ow0KICBjb25zdCBzZXJpZXMgPSBydW5zLm1hcCgocikgPT4gew0KICAgIGNvbnN0IHQgPSBTLmJ5
SWRbci50ZXN0SWRdOyBjb25zdCBzayA9IHN0ZXBDb2xLZXkodCB8fCB7fSwgcik7IGNvbnN0IG1z
ID0gdCAmJiB0Lm1hbnVhbF9zd2VlcDsNCiAgICByZXR1cm4geyByLCBwdHM6IHIuc3RlcHMubWFw
KChzLCBpKSA9PiB7DQogICAgICBsZXQgeCA9IHMudmFsdWUgIT09IHVuZGVmaW5lZCA/IHMudmFs
dWUgOiBzayA/IHMuY2ZnW3NrXSA6IHVuZGVmaW5lZDsNCiAgICAgIGlmICh4ID09PSB1bmRlZmlu
ZWQgJiYgbXMpIHggPSBzLmZpZWxkc1ttcy5maWVsZF0gIT09IHVuZGVmaW5lZCAmJiBzLmZpZWxk
c1ttcy5maWVsZF0gIT09ICcnID8gcy5maWVsZHNbbXMuZmllbGRdIDogdW5kZWZpbmVkOw0KICAg
ICAgaWYgKHggPT09IHVuZGVmaW5lZCkgeCA9IGkgKyAxOw0KICAgICAgcmV0dXJuIFt4LCBnZXQo
cyldOw0KICAgIH0pLmZpbHRlcigocCkgPT4gaXNOdW0ocFsxXSkpIH07DQogIH0pOw0KICBjb25z
dCB4cyA9IFtdOyBmb3IgKGNvbnN0IHMgb2Ygc2VyaWVzKSBmb3IgKGNvbnN0IHAgb2Ygcy5wdHMp
IGlmICgheHMubWFwKFN0cmluZykuaW5jbHVkZXMoU3RyaW5nKHBbMF0pKSkgeHMucHVzaChwWzBd
KTsNCiAgY29uc3QgbnVtZXJpYyA9IHhzLmV2ZXJ5KCh4KSA9PiBpc0Zpbml0ZShOdW1iZXIoeCkp
KTsNCiAgaWYgKG51bWVyaWMpIHhzLnNvcnQoKGEsIGIpID0+IE51bWJlcihhKSAtIE51bWJlcihi
KSk7DQogIGNvbnN0IHlzID0gc2VyaWVzLmZsYXRNYXAoKHMpID0+IHMucHRzLm1hcCgocCkgPT4g
cFsxXSkpOw0KICBpZiAoIXlzLmxlbmd0aCkgeyBnLnRleHRBbGlnbiA9ICdjZW50ZXInOyBnLmZp
bGxUZXh0KCfXkNeZ158g16LXqNeb15nXnSDXnNee15PXkyDXlNeW15QnLCB3IC8gMiwgaCAvIDIp
OyByZXR1cm47IH0NCiAgbGV0IGxvID0gTWF0aC5taW4oLi4ueXMpLCBoaSA9IE1hdGgubWF4KC4u
LnlzKTsgaWYgKGhpIC0gbG8gPCAxZS05KSB7IGhpICs9IDE7IGxvIC09IDE7IH0gY29uc3Qgbm4g
PSBsbyA+PSAwOyBjb25zdCBwZCA9IChoaSAtIGxvKSAqIDAuMDg7IGxvIC09IHBkOyBoaSArPSBw
ZDsgaWYgKG5uICYmIGxvIDwgMCkgbG8gPSAwOw0KICBjb25zdCBMMCA9IDQ4LCBSMCA9IDE0LCBU
MCA9IDIyLCBCMCA9IDI0Ow0KICBjb25zdCB4TWluID0gbnVtZXJpYyA/IE51bWJlcih4c1swXSkg
OiAwLCB4TWF4ID0gbnVtZXJpYyA/IE51bWJlcih4c1t4cy5sZW5ndGggLSAxXSkgOiB4cy5sZW5n
dGggLSAxOw0KICBjb25zdCBYID0gKHgpID0+IHsgY29uc3QgdiA9IG51bWVyaWMgPyBOdW1iZXIo
eCkgOiB4cy5tYXAoU3RyaW5nKS5pbmRleE9mKFN0cmluZyh4KSk7IHJldHVybiBMMCArICh3IC0g
TDAgLSBSMCkgKiAoeE1heCA9PT0geE1pbiA/IDAuNSA6ICh2IC0geE1pbikgLyAoeE1heCAtIHhN
aW4pKTsgfTsNCiAgY29uc3QgWSA9ICh2KSA9PiBUMCArIChoIC0gVDAgLSBCMCkgKiAoMSAtICh2
IC0gbG8pIC8gKGhpIC0gbG8pKTsNCiAgZy5zdHJva2VTdHlsZSA9ICcjMWUyOTNhJzsgZy5saW5l
V2lkdGggPSAxOyBnLnRleHRBbGlnbiA9ICdyaWdodCc7DQogIGZvciAobGV0IGkgPSAwOyBpIDw9
IDQ7IGkrKykgeyBjb25zdCB2ID0gbG8gKyAoaGkgLSBsbykgKiBpIC8gNDsgZy5iZWdpblBhdGgo
KTsgZy5tb3ZlVG8oTDAsIFkodikpOyBnLmxpbmVUbyh3IC0gUjAsIFkodikpOyBnLnN0cm9rZSgp
OyBnLmZpbGxUZXh0KGZtdE51bSh2KS5yZXBsYWNlKCfiiJInLCAnLScpLCBMMCAtIDUsIFkodikg
KyA0KTsgfQ0KICBnLnRleHRBbGlnbiA9ICdjZW50ZXInOyBmb3IgKGNvbnN0IHggb2YgeHMpIGcu
ZmlsbFRleHQoU3RyaW5nKHgpLCBYKHgpLCBoIC0gNyk7DQogIGNvbnN0IG0gPSBrZXkuc3RhcnRz
V2l0aCgnZjonKSA/IE1BTlVBTFtrZXkuc2xpY2UoMildIDogTUVUUklDU1trZXldOw0KICBnLnRl
eHRBbGlnbiA9ICdsZWZ0JzsgZy5maWxsVGV4dChtID8gbVsxXSA6ICcnLCA0LCAxMSk7DQogIGNv
bnN0IHhrMCA9IHhLZXlPZihzZXJpZXNbMF0ucik7IGNvbnN0IHhrID0geGswID09PSAnIycgPyAn
157Xodek16gg16bXoteTJyA6IHhrMC5zdGFydHNXaXRoKCdtOicpID8gKE1BTlVBTFt4azAuc2xp
Y2UoMildIHx8IFt4azAuc2xpY2UoMildKVswXSA6IChDRkdfTEFCRUxbeGswXSB8fCB4azApOw0K
ICBnLnRleHRBbGlnbiA9ICdyaWdodCc7IGcuZmlsbFRleHQoJ9em15nXqCBYOiAnICsgeGssIHcg
LSBSMCwgMTEpOw0KICBzZXJpZXMuZm9yRWFjaCgocywgaSkgPT4gew0KICAgIGNvbnN0IHB0cyA9
IHMucHRzLnNsaWNlKCkuc29ydCgoYSwgYikgPT4gWChhWzBdKSAtIFgoYlswXSkpOw0KICAgIGcu
c3Ryb2tlU3R5bGUgPSBnLmZpbGxTdHlsZSA9IFNFUklFU1tpICUgU0VSSUVTLmxlbmd0aF07IGcu
bGluZVdpZHRoID0gMS42OyBnLmJlZ2luUGF0aCgpOw0KICAgIHB0cy5mb3JFYWNoKChwLCBqKSA9
PiBqID8gZy5saW5lVG8oWChwWzBdKSwgWShwWzFdKSkgOiBnLm1vdmVUbyhYKHBbMF0pLCBZKHBb
MV0pKSk7IGcuc3Ryb2tlKCk7DQogICAgZm9yIChjb25zdCBwIG9mIHB0cykgeyBnLmJlZ2luUGF0
aCgpOyBnLmFyYyhYKHBbMF0pLCBZKHBbMV0pLCAyLjYsIDAsIDcpOyBnLmZpbGwoKTsgfQ0KICB9
KTsNCiAgJCgnY21wTGVnZW5kJykuaW5uZXJIVE1MID0gc2VyaWVzLm1hcCgocywgaSkgPT4geyBj
b25zdCB0ID0gUy5ieUlkW3Muci50ZXN0SWRdOyByZXR1cm4gJzxzcGFuPjxpIHN0eWxlPSJiYWNr
Z3JvdW5kOicgKyBTRVJJRVNbaSAlIFNFUklFUy5sZW5ndGhdICsgJyI+PC9pPjxiZGk+JyArIGVz
YygodCA/IHQuaWQgOiBzLnIudGVzdElkIHx8ICcnKSArICcgwrcgJyArIGZtdFRpbWUocy5yLnRp
bWUpICsgKHMuci5ib2FyZCA/ICcgwrcgJyArIHMuci5ib2FyZCA6ICcnKSkgKyAnPC9iZGk+PC9z
cGFuPic7IH0pLmpvaW4oJycpOw0KfQ0KDQovKiA9PT09PSBwb2xsaW5nID09PT09ICovDQpsZXQg
bGFzdFJ1bktleSA9ICcnOw0KYXN5bmMgZnVuY3Rpb24gcG9sbCgpIHsNCiAgbGV0IHN0Ow0KICB0
cnkgeyBzdCA9IGF3YWl0IGFwaS5zdGF0ZSgpOyB9IGNhdGNoIChlKSB7ICQoJ3N0VHgnKS5pbm5l
ckhUTUwgPSAnPHNwYW4gY2xhc3M9ImRvdCI+PC9zcGFuPjxzcGFuPteQ15nXnyDXl9eZ15HXldeo
INec16rXldeb16DXlCAoMTI3LjAuMC4xKTwvc3Bhbj4nOyByZXR1cm47IH0NCiAgUy5zdGF0ZSA9
IHN0IHx8IHt9Ow0KICBpZiAoUy5zdGF0ZS5kb25lICYmIHR5cGVvZiBTLnN0YXRlLmRvbmUgPT09
ICdvYmplY3QnKSBPYmplY3QuYXNzaWduKFMuZG9uZSwgUy5zdGF0ZS5kb25lKTsNCiAgaWYgKFMu
c3RhdGUudW5pdHMgJiYgdHlwZW9mIFMuc3RhdGUudW5pdHMgPT09ICdvYmplY3QnKSBTLnVuaXRz
ID0gUy5zdGF0ZS51bml0czsNCiAgY29uc3QgcnggPSBib2FyZEJ5KCdyeCcpOyBTLmxhc3RMb3Nz
ID0gbG9zc1BjdChyeCAmJiByeC5zdGEpOw0KICBwdXNoSGlzdCgpOyByZW5kZXJUb3AoKTsNCiAg
aWYgKFMuc3RhdGUuc2V0dGluZ3MgJiYgUy5zdGF0ZS5zZXR0aW5ncy5jYWJsZSAmJiAhUy5zZXR0
aW5ncykgUy5zZXR0aW5ncyA9IHsgY2FibGU6IFMuc3RhdGUuc2V0dGluZ3MuY2FibGUgfTsNCiAg
Y29uc3QgYXIgPSBhY3RpdmVSdW4oKTsNCiAgY29uc3QgZ2sgPSBndWlkZUtleShhcik7DQogIGNv
bnN0IGtleSA9IGFyID8gSlNPTi5zdHJpbmdpZnkoW3BpY2soYXIsICdpZCcsICdydW5JZCcpLCBw
aWNrKGFyLCAndGVzdElkJywgJ3Rlc3QnKSwgcGljayhhciwgJ3N0ZXAnKSwgYXIuZ3VpZGUgPyAn
JyA6IHBpY2soYXIsICdwaGFzZScsICdzdGF0dXMnKSwgYXIubXNnIHx8ICcnLCBna10pIDogJyc7
DQogIGNvbnN0IGJsb2NrS2V5ID0gUy5zZWwgJiYgUy5ieUlkW1Muc2VsXSAmJiAhYXIgPyBydW5C
bG9jayhTLmJ5SWRbUy5zZWxdKSA6ICcnOw0KICBpZiAoa2V5ICE9PSBsYXN0UnVuS2V5IHx8IGJs
b2NrS2V5ICE9PSBsYXN0QmxvY2sgfHwgKGFyICYmIGFyLmd1aWRlICYmIGFyLmd1aWRlLm1ldCAm
JiAhRy5tZXRTaG93bikpIHsNCiAgICBjb25zdCBlbmRlZCA9IGxhc3RSdW5LZXkgJiYgIWFyOw0K
ICAgIC8vIGF1dG8gd2FpdCBqdXN0IGhhcHBlbmVkIChjYXJkIG1vdmVkIG9uIGZyb20ga2luZCBh
dXRvKTogc2hvdyBhIHNob3J0IOKckyBmaXJzdA0KICAgIGlmIChHLnByZXYgJiYgRy5wcmV2Lmtp
bmQgPT09ICdhdXRvJyAmJiBHLnByZXYucnVuSWQgPT09IHBpY2soYXIgfHwge30sICdpZCcsICdy
dW5JZCcpICYmIGdrICYmIGdrICE9PSBHLmtleSAmJiAhRy5wcmV2Lm1ldCkgew0KICAgICAgRy5v
a1VudGlsID0gRGF0ZS5ub3coKSArIDkwMDsgRy5va1RleHQgPSBXQUlUX0RPTkVbRy5wcmV2Lndh
aXRdIHx8ICfXkdeV16bXoic7IEcub2tQcmV2VGV4dCA9IEcucHJldi50ZXh0Ow0KICAgICAgc2V0
VGltZW91dCgoKSA9PiB7IGlmIChTLnNjcmVlbiA9PT0gJ3Rlc3RzJykgcmVuZGVyRGV0YWlsKCk7
IH0sIDk1MCk7DQogICAgfQ0KICAgIEcua2V5ID0gZ2s7IEcucHJldiA9IGFyICYmIGFyLmd1aWRl
ID8geyAuLi5hci5ndWlkZSwgcnVuSWQ6IHBpY2soYXIsICdpZCcsICdydW5JZCcpIH0gOiBudWxs
OyBHLm1ldFNob3duID0gISEoYXIgJiYgYXIuZ3VpZGUgJiYgYXIuZ3VpZGUubWV0KTsNCiAgICBj
b25zdCBzdGVwc0NoYW5nZWQgPSBhciAmJiBhci5ndWlkZSAmJiAoYXIuZ3VpZGUua2luZCA9PT0g
J2lucHV0JyB8fCBhci5ndWlkZS5raW5kID09PSAnbmV4dCcgfHwgYXIuZ3VpZGUua2luZCA9PT0g
J2F1dG8nKTsNCiAgICBsYXN0UnVuS2V5ID0ga2V5OyBsYXN0QmxvY2sgPSBibG9ja0tleTsNCiAg
ICBpZiAoZW5kZWQgfHwgc3RlcHNDaGFuZ2VkKSBhd2FpdCBsb2FkUmVzdWx0cygpOw0KICAgIGlm
IChlbmRlZCAmJiBTLnNlbCkgeyBjb25zdCByID0gcnVuc0ZvcihTLnNlbClbMF07IGlmIChyKSB7
IGNvbnN0IHR0ID0gUy5ieUlkW1Muc2VsXTsgdG9hc3Qoci5zdGF0dXMgPT09ICdkb25lJyA/ICfX
lNeR15PXmden15Qg15TXodeq15nXmdee15Q6ICcgKyAodHQgPyB0dC50aXRsZSA6ICcnKSA6IHIu
c3RhdHVzID09PSAnZmFpbGVkJyA/ICfXlNeR15PXmden15Qg16DXm9ep15zXlCDXkdeb15wg15TX
ptei15PXmdedJyA6ICfXlNeR15PXmden15Qg16DXotem16jXlCcsIHIuc3RhdHVzID09PSAnZmFp
bGVkJyk7IH0gfQ0KICAgIGlmIChTLnNjcmVlbiA9PT0gJ3Rlc3RzJykgeyByZW5kZXJUcmVlKCk7
IGNvbnN0IGFlID0gZG9jdW1lbnQuYWN0aXZlRWxlbWVudDsgaWYgKCEoYWUgJiYgYWUuY2xvc2Vz
dCAmJiAoYWUuY2xvc2VzdCgndGFibGUuc3QnKSB8fCBhZS5jbG9zZXN0KCcjcnVuTm90ZXMnKSkp
KSByZW5kZXJEZXRhaWwoKTsgfQ0KICB9IGVsc2UgaWYgKFMuc2NyZWVuID09PSAndGVzdHMnKSB1
cGRhdGVDb3VudGRvd24oYXIpOw0KICBpZiAoUy5zY3JlZW4gPT09ICdib2FyZHMnKSByZW5kZXJC
b2FyZHMoKTsNCiAgaWYgKFMuc2NyZWVuID09PSAnbGl2ZScpIHJlbmRlckxpdmVDZmcoKTsNCiAg
aWYgKFMuc2NyZWVuID09PSAnc2V0dGluZ3MnICYmIHN0LmRlbW8pIHsgY29uc3Qgc20gPSBzaW1T
dGF0ZSgpOyBjb25zdCBrID0gc20udXNiICsgJywnICsgc20uc3VwcGx5ICsgJywnICsgY2FibGUo
KTsgaWYgKGsgIT09IHBvbGwuc2V0S2V5KSB7IHBvbGwuc2V0S2V5ID0gazsgcmVuZGVyU2V0dGlu
Z3MoKTsgfSB9DQp9DQpsZXQgbGFzdEJsb2NrID0gJyc7DQphc3luYyBmdW5jdGlvbiBpbml0KCkg
ew0KICBjb25zdCBjYXQgPSBhd2FpdCBzYWZlKGFwaS5jYXRhbG9nKCksICfXp9eY15zXldeSJyk7
DQogIGlmIChjYXQpIHsgUy5jYXQgPSB7IHN0YWdlczogY2F0LnN0YWdlcyB8fCBbXSwgdGVzdHM6
IGNhdC50ZXN0cyB8fCBbXSB9OyBmb3IgKGNvbnN0IHQgb2YgUy5jYXQudGVzdHMpIFMuYnlJZFt0
LmlkXSA9IHQ7IH0NCiAgYXdhaXQgUHJvbWlzZS5hbGwoW2xvYWRSZXN1bHRzKCksIGxvYWRTZXR0
aW5ncygpXSk7DQogIFMuc2VsID0gUy5jYXQudGVzdHMubGVuZ3RoID8gKFMuY2F0LnRlc3RzLmZp
bmQoKHQpID0+ICFTLmRvbmVbdC5pZF0pIHx8IFMuY2F0LnRlc3RzWzBdKS5pZCA6IG51bGw7DQog
IHJlbmRlclRyZWUoKTsgcmVuZGVyRGV0YWlsKCk7DQogIGF3YWl0IHBvbGwoKTsNCiAgY29uc3Qg
YXIgPSBhY3RpdmVSdW4oKTsgaWYgKGFyKSB7IFMuc2VsID0gcGljayhhciwgJ3Rlc3RJZCcsICd0
ZXN0Jyk7IHJlbmRlclRyZWUoKTsgcmVuZGVyRGV0YWlsKCk7IH0NCiAgY29uc3QgaCA9IGxvY2F0
aW9uLmhhc2guc2xpY2UoMSk7DQogIGlmIChTQ1JFRU5TLmluY2x1ZGVzKGgpKSBzaG93KGgpOw0K
ICBlbHNlIGlmIChTLnN0YXRlICYmICFib2FyZEJ5KCdyeCcpKSBzaG93KCdib2FyZHMnKTsgLy8g
VTU6IGZpcnN0IHJ1biB3aXRoIG5vIGJvYXJkcw0KICB3aW5kb3cuYWRkRXZlbnRMaXN0ZW5lcign
aGFzaGNoYW5nZScsICgpID0+IHsgY29uc3QgeCA9IGxvY2F0aW9uLmhhc2guc2xpY2UoMSk7IGlm
ICh4ICE9PSBTLnNjcmVlbiAmJiBTQ1JFRU5TLmluY2x1ZGVzKHgpKSBzaG93KHgpOyB9KTsNCiAg
c2V0SW50ZXJ2YWwocG9sbCwgMTAwMCk7DQogIHNldEludGVydmFsKCgpID0+IHsgaWYgKFMuc2Ny
ZWVuID09PSAnbGl2ZScgfHwgTC5saXN0ZW4pIHB1bGxQY20oKTsgfSwgMjAwKTsNCiAgc2V0SW50
ZXJ2YWwoZHJhd0xpdmUsIDI1MCk7DQogIHdpbmRvdy5hZGRFdmVudExpc3RlbmVyKCdyZXNpemUn
LCAoKSA9PiB7IGRyYXdMaXZlKCk7IGlmIChTLnNjcmVlbiA9PT0gJ3Jlc3VsdHMnKSBkcmF3Q29t
cGFyZSgpOyB9KTsNCn0NCmluaXQoKTsNCjwvc2NyaXB0Pg0KPC9ib2R5Pg0KPC9odG1sPg0K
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
ICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkY1x1MDVkN1x1MDVlNSBcIlx1MDVkNFx1MDVk
MVx1MDVkMFwiIFx1MDVkY1x1MDVlMVx1MDVkOVx1MDVkNVx1MDVkZCBcdTA1ZDRcdTA1ZDFcdTA1
ZDNcdTA1ZDlcdTA1ZTdcdTA1ZDQuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAg
fQogICAgICBdLAogICAgICAiZmluaXNoIjogW10KICAgIH0sCiAgICB7CiAgICAgICJpZCI6ICJ4
MDEtdXNiLWJpYXMiLAogICAgICAic3RhZ2UiOiAwLAogICAgICAidGl0bGUiOiAiXHUwNWQ2XHUw
NWU4XHUwNWRkIFx1MDVlOVx1MDVkNFx1MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZDRcdTA1ZDdcdTA1
ZWFcdTA1ZDVcdTA1ZGEgXHUwNWUyXHUwNWU2XHUwNWRlXHUwNWQ1IFx1MDVkZVx1MDVkNVx1MDVl
MVx1MDVkOVx1MDVlMyIsCiAgICAgICJ3aHkiOiAiXHUwNWU3XHUwNWQ1XHUwNWQ1XHUwNWQ5IFx1
MDVkNFx1MDVlMFx1MDVlYVx1MDVkNVx1MDVlMFx1MDVkOVx1MDVkZCBcdTA1ZTlcdTA1ZGMgVVNC
IFx1MDVkOVx1MDVkYlx1MDVkNVx1MDVkY1x1MDVkOVx1MDVkZCBcdTA1ZGNcdTA1ZDRcdTA1ZDZc
dTA1ZDlcdTA1ZGYgXHUwNWU3XHUwNWU2XHUwNWVhIFx1MDVkNlx1MDVlOFx1MDVkZCBcdTA1ZGNc
dTA1ZGNcdTA1ZDVcdTA1ZDcuIFx1MDVkZVx1MDVkNVx1MDVkM1x1MDVkM1x1MDVkOVx1MDVkZCBc
dTA1ZTJcdTA1ZGQgXHUwNWQ0XHUwNWRiXHUwNWQxXHUwNWRjIFx1MDVkNVx1MDVkMVx1MDVkY1x1
MDVlMlx1MDVkM1x1MDVkOVx1MDVkNSBcdTA1ZGJcdTA1ZDNcdTA1ZDkgXHUwNWRjXHUwNWQzXHUw
NWUyXHUwNWVhIFx1MDVkYlx1MDVkZVx1MDVkNCBcdTA1ZGNcdTA1ZDRcdTA1ZTRcdTA1ZDdcdTA1
ZDlcdTA1ZWEgXHUwNWRlXHUwNWRiXHUwNWRjIFx1MDVkZVx1MDVkM1x1MDVkOVx1MDVkM1x1MDVl
YSBcdTA1ZDZcdTA1ZThcdTA1ZGQgXHUwNWQxXHUwNWQxXHUwNWQzXHUwNWQ5XHUwNWU3XHUwNWQ1
XHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNy4iLAogICAgICAibW9kZSI6ICJwb3dlciIs
CiAgICAgICJyZWNvcmQiOiBmYWxzZSwKICAgICAgInNldHRsZV9zIjogMTUsCiAgICAgICJnZWFy
IjogWwogICAgICAgICJcdTA1ZTFcdTA1ZTRcdTA1ZTciLAogICAgICAgICJcdTA1ZGVcdTA1ZDVc
dTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSAoXHUwNWQ2XHUwNWU4XHUwNWRk
KSIsCiAgICAgICAgIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1
MDVlOCBCIChcdTA1ZGVcdTA1ZWFcdTA1ZDcpIgogICAgICBdLAogICAgICAic2V0dXAiOiBbCiAg
ICAgICAgIlx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZDVcdTA1ZTlcdTA1ZTBcdTA1ZDkgXHUwNWRl
XHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4XHUwNWQ5XHUwNWRkIFx1
MDVkYlx1MDVkZVx1MDVkNSBcdTA1ZDFcdTA1ZGJcdTA1ZGMgXHUwNWQxXHUwNWQzXHUwNWQ5XHUw
NWU3XHUwNWQ1XHUwNWVhIFx1MDVkNFx1MDVkN1x1MDVlOVx1MDVkZVx1MDVkYy4gXHUwNWRiXHUw
NWQxXHUwNWRjIFx1MDVkN1x1MDVlYVx1MDVkNVx1MDVkYSBcdTA1ZGVcdTA1ZDdcdTA1ZDVcdTA1
ZDFcdTA1ZTguIgogICAgICBdLAogICAgICAicGFyYW1zIjogewogICAgICAgICJsaW5rIjogInVz
YiIsCiAgICAgICAgInJhZGlvIjogMCwKICAgICAgICAic3RyZWFtIjogMCwKICAgICAgICAiY3B1
IjogMjQwLAogICAgICAgICJsZWQiOiAwLAogICAgICAgICJzcmMiOiAic2lsZW5jZSIKICAgICAg
fSwKICAgICAgInN3ZWVwIjogbnVsbCwKICAgICAgInN0ZXBfcyI6IDEwLAogICAgICAic2lnbmFs
IjogIm5vbmUiLAogICAgICAibWV0cmljcyI6IFsKICAgICAgICAidGVtcF9jIgogICAgICBdLAog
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
ICAid2FpdCI6ICJuZXh0IiwKICAgICAgICAgICJjYWJsZSI6ICJyZWd1bGFyIgogICAgICAgIH0K
ICAgICAgXSwKICAgICAgImVhY2giOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUw
NWQxXHUwNWQ2XHUwNWRlXHUwNWRmIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVkOVx1MDVlOFx1MDVk
NCAoMTAgXHUwNWU5XHUwNWUwXHUwNWQ5XHUwNWQ1XHUwNWVhKSBcdTA1ZDRcdTA1ZTFcdTA1ZWFc
dTA1ZGJcdTA1ZGMgXHUwNWUyXHUwNWRjIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1
MDVkZVx1MDVkOFx1MDVlOCBBIFx1MDVkNVx1MDVkNlx1MDVkYlx1MDVkNVx1MDVlOCBcdTA1ZTJc
dTA1ZThcdTA1ZGEgXHUwNWRlXHUwNWRlXHUwNWQ1XHUwNWU2XHUwNWUyLiBcdTA1ZDFcdTA1ZTFc
dTA1ZDVcdTA1ZTMgXHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQzIFx1MDVkMFx1MDVkNVx1MDVlYVx1
MDVkNSAobUEpIFx1MDVkNVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZGVcdTA1ZWFcdTA1ZDcgXHUw
NWRlXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIgKFYp
LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImZp
bmlzaCI6IFsKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZTBcdTA1ZWFcdTA1ZTcg
XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZDRcdTA1ZDdcdTA1ZWFc
dTA1ZDVcdTA1ZGEgXHUwNWRlLXttaWN9LiIsCiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29m
ZiIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVlMVx1
MDVlYVx1MDVkYlx1MDVkYyBcdTA1ZTJcdTA1ZGMgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUw
NWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgMTAgXHUwNWU5XHUwNWUwXHUwNWQ5XHUwNWQ1XHUwNWVh
LiBcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDMgXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVkZVx1MDVk
ZVx1MDVkNVx1MDVlNlx1MDVlMiBcdTA1ZDFcdTA1ZDRcdTA1ZTJcdTA1ZThcdTA1ZDVcdTA1ZWEg
XHUwNWU5XHUwNWRjIFx1MDVkNFx1MDVlNlx1MDVlMlx1MDVkMyBcdTA1ZDFcdTA1ZDhcdTA1ZDFc
dTA1ZGNcdTA1ZWEgXHUwNWQ0XHUwNWVhXHUwNWQ1XHUwNWU2XHUwNWQwXHUwNWQ1XHUwNWVhIChc
Ilx1MDVkMVx1MDVkY1x1MDVkOSBcdTA1ZGJcdTA1ZDFcdTA1ZGM6IC4uLiBtQVwiKS4iLAogICAg
ICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0
IjogIlx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZTlcdTA1ZDVcdTA1ZDEgXHUwNWQwXHUwNWVhIFx1
MDVkNFx1MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZDRcdTA1ZDdcdTA1ZWFcdTA1ZDVcdTA1ZGEgXHUw
NWRjLXttaWN9LiIsCiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29uIgogICAgICAgIH0KICAg
ICAgXQogICAgfSwKICAgIHsKICAgICAgImlkIjogInAwMS1iYXNlbGluZS1yYWRpby1vZmYiLAog
ICAgICAic3RhZ2UiOiAxLAogICAgICAidGl0bGUiOiAiXHUwNWQ2XHUwNWU4XHUwNWRkIFx1MDVk
MVx1MDVlMVx1MDVkOVx1MDVlMTogXHUwNWU4XHUwNWQzXHUwNWQ5XHUwNWQ1IFx1MDVkYlx1MDVk
MVx1MDVkNVx1MDVkOSwgXHUwNWQxXHUwNWRjXHUwNWQ5IFx1MDVlOVx1MDVkOVx1MDVkM1x1MDVk
NVx1MDVlOCIsCiAgICAgICJ3aHkiOiAiXHUwNWRiXHUwNWRlXHUwNWQ0IHttaWN9IFx1MDVlNlx1
MDVkNVx1MDVlOFx1MDVkYSBcdTA1ZGJcdTA1ZTlcdTA1ZDRcdTA1ZThcdTA1ZDNcdTA1ZDlcdTA1
ZDUgXHUwNWQ1XHUwNWQ0XHUwNWQwXHUwNWQ1XHUwNWQzXHUwNWQ5XHUwNWQ1IFx1MDVkYlx1MDVk
MVx1MDVkNVx1MDVkOVx1MDVkOVx1MDVkZC4gXHUwNWQ2XHUwNWQ1IFx1MDVlMFx1MDVlN1x1MDVk
NVx1MDVkM1x1MDVlYSBcdTA1ZDRcdTA1ZDBcdTA1ZTRcdTA1ZTEgXHUwNWU5XHUwNWRiXHUwNWRj
IFx1MDVkZVx1MDVkM1x1MDVkOVx1MDVkM1x1MDVlYSBcdTA1ZDZcdTA1ZThcdTA1ZGQgXHUwNWQw
XHUwNWQ3XHUwNWU4XHUwNWVhIFx1MDVlMFx1MDVkZVx1MDVkM1x1MDVkM1x1MDVlYSBcdTA1ZGVc
dTA1ZDVcdTA1ZGNcdTA1ZDQuIiwKICAgICAgIm1vZGUiOiAicG93ZXIiLAogICAgICAicmVjb3Jk
IjogZmFsc2UsCiAgICAgICJzZXR0bGVfcyI6IDE1LAogICAgICAiZ2VhciI6IFsKICAgICAgICAi
XHUwNWUxXHUwNWU0XHUwNWU3IiwKICAgICAgICAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUw
NWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgKFx1MDVkNlx1MDVlOFx1MDVkZCkiLAogICAgICAgICJc
dTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiAoXHUwNWRl
XHUwNWVhXHUwNWQ3KSIKICAgICAgXSwKICAgICAgInNldHVwIjogWwogICAgICAgICJcdTA1ZTFc
dTA1ZTRcdTA1ZTcgMy45MCBWIFx1MDVkM1x1MDVlOFx1MDVkYSBcdTA1ZGVcdTA1ZDVcdTA1ZGNc
dTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZDBcdTA1ZGMgQkFUKy9CQVRcdTIy
MTIsIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIFx1
MDVlMlx1MDVkYyBcdTA1ZDRcdTA1ZTRcdTA1ZDNcdTA1ZDlcdTA1ZGQuIgogICAgICBdLAogICAg
ICAicGFyYW1zIjogewogICAgICAgICJsaW5rIjogInVzYiIsCiAgICAgICAgInJhZGlvIjogMCwK
ICAgICAgICAic3RyZWFtIjogMCwKICAgICAgICAiY3B1IjogMjQwLAogICAgICAgICJsZWQiOiAw
LAogICAgICAgICJzcmMiOiAic2lsZW5jZSIKICAgICAgfSwKICAgICAgInN3ZWVwIjogbnVsbCwK
ICAgICAgInN0ZXBfcyI6IDEwLAogICAgICAic2lnbmFsIjogIm5vbmUiLAogICAgICAibWV0cmlj
cyI6IFsKICAgICAgICAidGVtcF9jIiwKICAgICAgICAiaGVhcCIKICAgICAgXSwKICAgICAgIm1h
bnVhbCI6IFsKICAgICAgICAibUFfYXZnIiwKICAgICAgICAiViIsCiAgICAgICAgIm5vdGVzIgog
ICAgICBdLAogICAgICAicHJlcCI6IFsKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1
ZGJcdTA1ZDFcdTA1ZDQgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVl
YSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBPRkYpLiIsCiAgICAgICAgICAid2Fp
dCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRi
XHUwNWQ1XHUwNWQ1XHUwNWRmIFx1MDVkMVx1MDVlMVx1MDVlNFx1MDVlNyAzLjkwIFYgXHUwNWQ1
XHUwNWQ0XHUwNWQyXHUwNWQxXHUwNWRjXHUwNWVhIFx1MDVkNlx1MDVlOFx1MDVkZCAwLjUwIEEu
IiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAg
ICAidGV4dCI6ICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1
ZTggQTogXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZGNc
dTA1ZTlcdTA1ZTdcdTA1ZTIgbUEsIFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZTlcdTA1ZDdcdTA1
ZDVcdTA1ZTggXHUwNWRjXHUwNWU5XHUwNWU3XHUwNWUyIENPTS4gXHUwNWQ3XHUwNWQ1XHUwNWQy
XHUwNWQ0IFx1MDVlMlx1MDVkYyBtQSBEQy4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAg
ICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkNVx1MDVkOCBc
dTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWU5XHUwNWRjIFx1MDVkNFx1MDVlMVx1MDVlNFx1
MDVlNyAoKykgXHUwNWQwXHUwNWRjIFx1MDVlOVx1MDVlN1x1MDVlMiBtQSBcdTA1ZTlcdTA1ZGMg
XHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEuIiwKICAg
ICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4
dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWRlLUNPTSBcdTA1ZTlcdTA1ZGMgXHUwNWRlXHUw
NWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgXHUwNWQwXHUwNWRjIFx1
MDVlNFx1MDVkMyBCQVQrIFx1MDVkMVx1MDVkMlx1MDVkMSB7bWljfS4iLAogICAgICAgICAgIndh
aXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVk
N1x1MDVkNVx1MDVkOCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWU5XHUwNWRjIFx1MDVk
NFx1MDVlMVx1MDVlNFx1MDVlNyAoXHUyMjEyKSBcdTA1ZDBcdTA1ZGMgXHUwNWU0XHUwNWQzIEJB
VFx1MjIxMiBcdTA1ZDFcdTA1ZDJcdTA1ZDEge21pY30uIiwKICAgICAgICAgICJ3YWl0IjogIm5l
eHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGVcdTA1ZDVc
dTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQjogXHUwNWQ3XHUwNWQ1XHUwNWQy
XHUwNWQ0IFx1MDVlMlx1MDVkYyBWIERDLiBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQwXHUwNWQz
XHUwNWQ1XHUwNWRkIFx1MDVlMlx1MDVkYyBCQVQrLCBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWU5
XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVlMlx1MDVkYyBCQVRcdTIyMTIgXHUwNWU5XHUwNWRjIHtt
aWN9LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAg
ICAgICAgInRleHQiOiAiXHUwNWQ1XHUwNWQzXHUwNWQwIFx1MDVlOVx1MDVkNFx1MDVkYlx1MDVk
MVx1MDVkYyBcdTA1ZDRcdTA1ZDdcdTA1ZWFcdTA1ZDVcdTA1ZGEgXHUwNWRlXHUwNWQ3XHUwNWQx
XHUwNWU4IFx1MDVkMFx1MDVlYSB7bWljfSBcdTA1ZGMtQkIuIiwKICAgICAgICAgICJ3YWl0Ijog
Im5leHQiLAogICAgICAgICAgImNhYmxlIjogImN1dCIKICAgICAgICB9LAogICAgICAgIHsKICAg
ICAgICAgICJ0ZXh0IjogIlx1MDVkMFx1MDVkZCBcdTA1ZGJcdTA1ZDFcdTA1ZGMgVVNCIFx1MDVk
ZVx1MDVkN1x1MDVkNVx1MDVkMVx1MDVlOCBcdTA1ZGMte21pY30sIFx1MDVlMFx1MDVlYVx1MDVl
NyBcdTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDUuIiwKICAgICAgICAgICJ3YWl0IjogIm1pY191c2Jf
b2ZmIiwKICAgICAgICAgICJjYWJsZSI6ICJyZWd1bGFyIgogICAgICAgIH0sCiAgICAgICAgewog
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
OiAibmV4dCIsCiAgICAgICAgICAiY2FibGUiOiAicmVndWxhciIKICAgICAgICB9CiAgICAgIF0s
CiAgICAgICJlYWNoIjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkMVx1MDVk
Nlx1MDVkZVx1MDVkZiBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZDlcdTA1ZThcdTA1ZDQgKDEwIFx1
MDVlOVx1MDVlMFx1MDVkOVx1MDVkNVx1MDVlYSkgXHUwNWQ0XHUwNWUxXHUwNWVhXHUwNWRiXHUw
NWRjIFx1MDVlMlx1MDVkYyBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1
ZDhcdTA1ZTggQSBcdTA1ZDVcdTA1ZDZcdTA1ZGJcdTA1ZDVcdTA1ZTggXHUwNWUyXHUwNWU4XHUw
NWRhIFx1MDVkZVx1MDVkZVx1MDVkNVx1MDVlNlx1MDVlMi4gXHUwNWQxXHUwNWUxXHUwNWQ1XHUw
NWUzIFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkMyBcdTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDUgKG1B
KSBcdTA1ZDVcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWRlXHUwNWVhXHUwNWQ3IFx1MDVkZVx1MDVk
ZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIChWKS4iLAogICAg
ICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJmaW5pc2giOiBb
XQogICAgfSwKICAgIHsKICAgICAgImlkIjogInAwMi1jcHUtbWh6LWlkbGUiLAogICAgICAic3Rh
Z2UiOiAxLAogICAgICAidGl0bGUiOiAiXHUwNWQ2XHUwNWU4XHUwNWRkIFx1MDVkZVx1MDVkNVx1
MDVkYyBcdTA1ZWFcdTA1ZDNcdTA1ZTggQ1BVIChcdTA1ZThcdTA1ZDNcdTA1ZDlcdTA1ZDUgXHUw
NWRiXHUwNWQxXHUwNWQ1XHUwNWQ5KSIsCiAgICAgICJ3aHkiOiAiXHUwNWRiXHUwNWRlXHUwNWQ0
IFx1MDVkN1x1MDVkNVx1MDVlMVx1MDVkYlx1MDVlYSBcdTA1ZDRcdTA1ZDVcdTA1ZThcdTA1ZDNc
dTA1ZWEgXHUwNWU5XHUwNWUyXHUwNWQ1XHUwNWRmIFx1MDVkNC1DUFUgXHUwNWRiXHUwNWU5XHUw
NWQwXHUwNWQ5XHUwNWRmIFx1MDVlOFx1MDVkM1x1MDVkOVx1MDVkNS4gXHUwNWU3XHUwNWQ1XHUw
NWQxXHUwNWUyIFx1MDVkMFx1MDVkZCBcdTA1ZGNcdTA1ZDRcdTA1ZTlcdTA1ZWFcdTA1ZGVcdTA1
ZTkgXHUwNWQxLTgwIFx1MDVkMFx1MDVkNSAxNjAgTUh6IFx1MDVkMVx1MDVlNFx1MDVlOFx1MDVk
NVx1MDVlNFx1MDVkOVx1MDVkYyBcdTA1ZDdcdTA1ZTFcdTA1ZGJcdTA1ZDVcdTA1ZTBcdTA1ZDku
IiwKICAgICAgIm1vZGUiOiAicG93ZXIiLAogICAgICAicmVjb3JkIjogZmFsc2UsCiAgICAgICJz
ZXR0bGVfcyI6IDE1LAogICAgICAiZ2VhciI6IFsKICAgICAgICAiXHUwNWUxXHUwNWU0XHUwNWU3
IiwKICAgICAgICAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUw
NWU4IEEgKFx1MDVkNlx1MDVlOFx1MDVkZCkiLAogICAgICAgICJcdTA1ZGVcdTA1ZDVcdTA1ZGNc
dTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiAoXHUwNWRlXHUwNWVhXHUwNWQ3KSIKICAg
ICAgXSwKICAgICAgInNldHVwIjogWwogICAgICAgICJcdTA1ZGJcdTA1ZGVcdTA1ZDUgcDAxOiBc
dTA1ZTFcdTA1ZTRcdTA1ZTcgMy45MCBWIFx1MDVkM1x1MDVlOFx1MDVkYSBcdTA1ZGVcdTA1ZDVc
dTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSwgXHUwNWRlXHUwNWQ1XHUwNWRj
XHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIgXHUwNWUyXHUwNWRjIFx1MDVkNFx1MDVl
NFx1MDVkM1x1MDVkOVx1MDVkZC4iCiAgICAgIF0sCiAgICAgICJwYXJhbXMiOiB7CiAgICAgICAg
ImxpbmsiOiAidXNiIiwKICAgICAgICAicmFkaW8iOiAwLAogICAgICAgICJzdHJlYW0iOiAwLAog
ICAgICAgICJsZWQiOiAwLAogICAgICAgICJzcmMiOiAic2lsZW5jZSIKICAgICAgfSwKICAgICAg
InN3ZWVwIjogewogICAgICAgICJrZXkiOiAiY3B1IiwKICAgICAgICAidmFsdWVzIjogWwogICAg
ICAgICAgODAsCiAgICAgICAgICAxNjAsCiAgICAgICAgICAyNDAKICAgICAgICBdCiAgICAgIH0s
CiAgICAgICJzdGVwX3MiOiAxMCwKICAgICAgInNpZ25hbCI6ICJub25lIiwKICAgICAgIm1ldHJp
Y3MiOiBbCiAgICAgICAgInRlbXBfYyIKICAgICAgXSwKICAgICAgIm1hbnVhbCI6IFsKICAgICAg
ICAibUFfYXZnIiwKICAgICAgICAiViIsCiAgICAgICAgIm5vdGVzIgogICAgICBdLAogICAgICAi
cHJlcCI6IFsKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGJcdTA1ZDFcdTA1ZDQg
XHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFc
dTA1ZTRcdTA1ZTcgKE9VVFBVVCBPRkYpLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAg
ICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRiXHUwNWQ1XHUwNWQ1XHUw
NWRmIFx1MDVkMVx1MDVlMVx1MDVlNFx1MDVlNyAzLjkwIFYgXHUwNWQ1XHUwNWQ0XHUwNWQyXHUw
NWQxXHUwNWRjXHUwNWVhIFx1MDVkNlx1MDVlOFx1MDVkZCAwLjUwIEEuIiwKICAgICAgICAgICJ3
YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1
ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQTogXHUwNWQ3XHUw
NWQ1XHUwNWQ4IFx1MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZGNcdTA1ZTlcdTA1ZTdcdTA1
ZTIgbUEsIFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWRj
XHUwNWU5XHUwNWU3XHUwNWUyIENPTS4gXHUwNWQ3XHUwNWQ1XHUwNWQyXHUwNWQ0IFx1MDVlMlx1
MDVkYyBtQSBEQy4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAg
IHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNcdTA1
ZDVcdTA1ZGQgXHUwNWU5XHUwNWRjIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoKykgXHUwNWQw
XHUwNWRjIFx1MDVlOVx1MDVlN1x1MDVlMiBtQSBcdTA1ZTlcdTA1ZGMgXHUwNWRlXHUwNWQ1XHUw
NWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEuIiwKICAgICAgICAgICJ3YWl0Ijog
Im5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1
ZDVcdTA1ZDggXHUwNWRlLUNPTSBcdTA1ZTlcdTA1ZGMgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4
XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgXHUwNWQwXHUwNWRjIFx1MDVlNFx1MDVkMyBCQVQr
IFx1MDVkMVx1MDVkMlx1MDVkMSB7bWljfS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAg
ICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkNVx1MDVkOCBc
dTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWU5XHUwNWRjIFx1MDVkNFx1MDVlMVx1MDVlNFx1
MDVlNyAoXHUyMjEyKSBcdTA1ZDBcdTA1ZGMgXHUwNWU0XHUwNWQzIEJBVFx1MjIxMiBcdTA1ZDFc
dTA1ZDJcdTA1ZDEge21pY30uIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwK
ICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1
ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQjogXHUwNWQ3XHUwNWQ1XHUwNWQyXHUwNWQ0IFx1MDVlMlx1
MDVkYyBWIERDLiBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1
MDVlMlx1MDVkYyBCQVQrLCBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWU5XHUwNWQ3XHUwNWQ1XHUw
NWU4IFx1MDVlMlx1MDVkYyBCQVRcdTIyMTIgXHUwNWU5XHUwNWRjIHttaWN9LiIsCiAgICAgICAg
ICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAi
XHUwNWQ1XHUwNWQzXHUwNWQwIFx1MDVlOVx1MDVkNFx1MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZDRc
dTA1ZDdcdTA1ZWFcdTA1ZDVcdTA1ZGEgXHUwNWRlXHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVkMFx1
MDVlYSB7bWljfSBcdTA1ZGMtQkIuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiLAogICAgICAg
ICAgImNhYmxlIjogImN1dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0Ijog
Ilx1MDVkMFx1MDVkZCBcdTA1ZGJcdTA1ZDFcdTA1ZGMgVVNCIFx1MDVkZVx1MDVkN1x1MDVkNVx1
MDVkMVx1MDVlOCBcdTA1ZGMte21pY30sIFx1MDVlMFx1MDVlYVx1MDVlNyBcdTA1ZDBcdTA1ZDVc
dTA1ZWFcdTA1ZDUuIiwKICAgICAgICAgICJ3YWl0IjogIm1pY191c2Jfb2ZmIiwKICAgICAgICAg
ICJjYWJsZSI6ICJyZWd1bGFyIgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQi
OiAiXHUwNWQ0XHUwNWQzXHUwNWRjXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1
ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChPVVRQVVQgT04pLiBcdTA1
ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiBcdTA1ZTZcdTA1
ZThcdTA1ZDlcdTA1ZGEgXHUwNWRjXHUwNWQ0XHUwNWU4XHUwNWQwXHUwNWQ1XHUwNWVhIDMuODUg
XHUwNWUyXHUwNWQzIDMuOTUgVi4iLAogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vbiIsCiAg
ICAgICAgICAiY2FibGUiOiAiY3V0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRl
eHQiOiAiXHUwNWQ0XHUwNWQzXHUwNWRjXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZc
dTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChPVVRQVVQgT04pLiBc
dTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiBcdTA1ZTZc
dTA1ZThcdTA1ZDlcdTA1ZGEgXHUwNWRjXHUwNWQ0XHUwNWU4XHUwNWQwXHUwNWQ1XHUwNWVhIDMu
ODUgXHUwNWUyXHUwNWQzIDMuOTUgVi4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIsCiAgICAg
ICAgICAiY2FibGUiOiAicmVndWxhciIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJlYWNoIjog
WwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkMVx1MDVkNlx1MDVkZVx1MDVkZiBc
dTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZDlcdTA1ZThcdTA1ZDQgKDEwIFx1MDVlOVx1MDVlMFx1MDVk
OVx1MDVkNVx1MDVlYSkgXHUwNWQ0XHUwNWUxXHUwNWVhXHUwNWRiXHUwNWRjIFx1MDVlMlx1MDVk
YyBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1
ZDVcdTA1ZDZcdTA1ZGJcdTA1ZDVcdTA1ZTggXHUwNWUyXHUwNWU4XHUwNWRhIFx1MDVkZVx1MDVk
ZVx1MDVkNVx1MDVlNlx1MDVlMi4gXHUwNWQxXHUwNWUxXHUwNWQ1XHUwNWUzIFx1MDVkNFx1MDVl
N1x1MDVkY1x1MDVkMyBcdTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDUgKG1BKSBcdTA1ZDVcdTA1ZDBc
dTA1ZWEgXHUwNWQ0XHUwNWRlXHUwNWVhXHUwNWQ3IFx1MDVkZVx1MDVkZVx1MDVkNVx1MDVkY1x1
MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIChWKS4iLAogICAgICAgICAgIndhaXQiOiAi
bmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJmaW5pc2giOiBbXQogICAgfSwKICAgIHsK
ICAgICAgImlkIjogInAwMy1ib290LWlucnVzaCIsCiAgICAgICJzdGFnZSI6IDEsCiAgICAgICJ0
aXRsZSI6ICJcdTA1ZDRcdTA1ZDNcdTA1ZGNcdTA1ZTdcdTA1ZDQ6IFx1MDVlOVx1MDVlN1x1MDVk
OVx1MDVlMlx1MDVlYSBcdTA1ZGVcdTA1ZWFcdTA1ZDcgXHUwNWQ1XHUwNWQ2XHUwNWRlXHUwNWRm
IFx1MDVlMlx1MDVkMyBcdTA1ZDdcdTA1ZDlcdTA1ZDFcdTA1ZDVcdTA1ZTgiLAogICAgICAid2h5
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
NWQ0IFx1MDVkZVx1MDVlMVx1MDVlNFx1MDVkOVx1MDVlN1x1MDVkNC4iLAogICAgICAibW9kZSI6
ICJwb3dlciIsCiAgICAgICJyZWNvcmQiOiB0cnVlLAogICAgICAic2V0dGxlX3MiOiAyLAogICAg
ICAicmVwZWF0IjogMywKICAgICAgImdlYXIiOiBbCiAgICAgICAgIlx1MDVlMVx1MDVlNFx1MDVl
NyIsCiAgICAgICAgIlx1MDVlMVx1MDVlN1x1MDVkNVx1MDVlNCArIFx1MDVlNFx1MDVlOFx1MDVk
NVx1MDVkMSIsCiAgICAgICAgIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1
MDVkOFx1MDVlOCBCIChcdTA1ZGVcdTA1ZWFcdTA1ZDcpIgogICAgICBdLAogICAgICAic2V0dXAi
OiBbCiAgICAgICAgIlx1MDVlMVx1MDVlNFx1MDVlNyAzLjkwIFYgXHUwNWUyXHUwNWRjIEJBVCsv
QkFUXHUyMjEyLCBcdTA1ZTFcdTA1ZTdcdTA1ZDVcdTA1ZTQgXHUwNWUyXHUwNWRjIFx1MDVkNFx1
MDVlNFx1MDVkM1x1MDVkOVx1MDVkZCwge2RvbmdsZX0gXHUwNWQxLUJCLiIKICAgICAgXSwKICAg
ICAgInBhcmFtcyI6IHsKICAgICAgICAibGluayI6ICJlc3Bub3ciLAogICAgICAgICJyYWRpbyI6
IDEsCiAgICAgICAgInN0cmVhbSI6IDEsCiAgICAgICAgInR4cHdyIjogMjAsCiAgICAgICAgImNw
dSI6IDI0MAogICAgICB9LAogICAgICAic3dlZXAiOiBudWxsLAogICAgICAic3RlcF9zIjogMTAs
CiAgICAgICJzaWduYWwiOiAibm9uZSIsCiAgICAgICJtZXRyaWNzIjogWwogICAgICAgICJyc3Np
X2F2ZyIsCiAgICAgICAgImxvc3NfcGN0IgogICAgICBdLAogICAgICAibWFudWFsIjogWwogICAg
ICAgICJWX3NhZyIsCiAgICAgICAgIm5vdGVzIgogICAgICBdLAogICAgICAicHJlcCI6IFsKICAg
ICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGJcdTA1ZDFcdTA1ZDQgXHUwNWQwXHUwNWVh
IFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcg
KE9VVFBVVCBPRkYpLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAg
ICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRiXHUwNWQ1XHUwNWQ1XHUwNWRmIFx1MDVkMVx1
MDVlMVx1MDVlNFx1MDVlNyAzLjkwIFYgXHUwNWQ1XHUwNWQ0XHUwNWQyXHUwNWQxXHUwNWRjXHUw
NWVhIFx1MDVkNlx1MDVlOFx1MDVkZCAwLjUwIEEuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQi
CiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1
ZDggXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1
ZTRcdTA1ZTcgKCspIFx1MDVkMFx1MDVkYyBCQVQrIFx1MDVkMVx1MDVkMlx1MDVkMSB7bWljfS4g
XHUwNWQwXHUwNWRkIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1
MDVlOCBBIFx1MDVlMlx1MDVkM1x1MDVkOVx1MDVkOVx1MDVkZiBcdTA1ZDFcdTA1ZDhcdTA1ZDVc
dTA1ZTggXHUwNWRlXHUwNWQxXHUwNWQzXHUwNWQ5XHUwNWU3XHUwNWQ0IFx1MDVlN1x1MDVkNVx1
MDVkM1x1MDVkZVx1MDVlYSwgXHUwNWQ0XHUwNWU5XHUwNWQwXHUwNWU4IFx1MDVkMFx1MDVkNVx1
MDVlYVx1MDVkNS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAg
IHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZTlcdTA1ZDdcdTA1
ZDVcdTA1ZTggXHUwNWU5XHUwNWRjIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoXHUyMjEyKSBc
dTA1ZDBcdTA1ZGMgXHUwNWU0XHUwNWQzIEJBVFx1MjIxMiBcdTA1ZDFcdTA1ZDJcdTA1ZDEge21p
Y30uIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAg
ICAgICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWRiXHUwNWQx
XHUwNWRjIFx1MDVkNFx1MDVkN1x1MDVlYVx1MDVkNVx1MDVkYSBcdTA1ZGVcdTA1ZDdcdTA1ZDFc
dTA1ZTggXHUwNWQwXHUwNWVhIHttaWN9IFx1MDVkYy1CQi4iLAogICAgICAgICAgIndhaXQiOiAi
bmV4dCIsCiAgICAgICAgICAiY2FibGUiOiAiY3V0IgogICAgICAgIH0sCiAgICAgICAgewogICAg
ICAgICAgInRleHQiOiAiXHUwNWQwXHUwNWRkIFx1MDVkYlx1MDVkMVx1MDVkYyBVU0IgXHUwNWRl
XHUwNWQ3XHUwNWQ1XHUwNWQxXHUwNWU4IFx1MDVkYy17bWljfSwgXHUwNWUwXHUwNWVhXHUwNWU3
IFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNS4iLAogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9v
ZmYiLAogICAgICAgICAgImNhYmxlIjogInJlZ3VsYXIiCiAgICAgICAgfSwKICAgICAgICB7CiAg
ICAgICAgICAidGV4dCI6ICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1
ZDhcdTA1ZTggQjogXHUwNWQ3XHUwNWQ1XHUwNWQyXHUwNWQ0IFx1MDVlMlx1MDVkYyBWIERDLiBc
dTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVlMlx1MDVkYyBC
QVQrLCBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVlMlx1
MDVkYyBCQVRcdTIyMTIgXHUwNWU5XHUwNWRjIHttaWN9LiIsCiAgICAgICAgICAid2FpdCI6ICJu
ZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWQz
XHUwNWRjXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEg
XHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChPVVRQVVQgT04pLiBcdTA1ZGVcdTA1ZDVcdTA1ZGNc
dTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiBcdTA1ZTZcdTA1ZThcdTA1ZDlcdTA1ZGEg
XHUwNWRjXHUwNWQ0XHUwNWU4XHUwNWQwXHUwNWQ1XHUwNWVhIDMuODUgXHUwNWUyXHUwNWQzIDMu
OTUgVi4iLAogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vbiIsCiAgICAgICAgICAiY2FibGUi
OiAiY3V0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUw
NWQzXHUwNWRjXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1
ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChPVVRQVVQgT04pLiBcdTA1ZGVcdTA1ZDVcdTA1
ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiBcdTA1ZTZcdTA1ZThcdTA1ZDlcdTA1
ZGEgXHUwNWRjXHUwNWQ0XHUwNWU4XHUwNWQwXHUwNWQ1XHUwNWVhIDMuODUgXHUwNWUyXHUwNWQz
IDMuOTUgVi4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIsCiAgICAgICAgICAiY2FibGUiOiAi
cmVndWxhciIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1
MDVlMFx1MDVkNyBcdTA1ZDBcdTA1ZWEge21pY30gMSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWRl
LXtkb25nbGV9LCBcdTA1ZTlcdTA1ZTBcdTA1ZDlcdTA1ZDRcdTA1ZGQgXHUwNWUyXHUwNWRjIFx1
MDVkNFx1MDVlOVx1MDVkNVx1MDVkY1x1MDVkN1x1MDVkZiwgXHUwNWQxXHUwNWRjXHUwNWQ5IFx1
MDVkN1x1MDVlNFx1MDVlNlx1MDVkOVx1MDVkZCBcdTA1ZDFcdTA1ZDlcdTA1ZTBcdTA1ZDlcdTA1
ZDRcdTA1ZGQuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7
CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZTRcdTA1ZThcdTA1ZDVcdTA1ZDEgXHUwNWQ0XHUwNWUx
XHUwNWU3XHUwNWQ1XHUwNWU0IFx1MDVkMVx1MDVlMlx1MDVlOFx1MDVkNVx1MDVlNSAxOiBcdTA1
ZDRcdTA1ZTdcdTA1ZTZcdTA1ZDQgXHUwNWUyXHUwNWRjIEJBVCssIFx1MDVlYVx1MDVlNFx1MDVl
MVx1MDVlMFx1MDVkOVx1MDVlYSBcdTA1ZDRcdTA1ZDBcdTA1ZDNcdTA1ZGVcdTA1ZDQgXHUwNWUy
XHUwNWRjIEJBVFx1MjIxMi4gXHUwNWQ0XHUwNWU0XHUwNWU4XHUwNWQ1XHUwNWQxIFx1MDVlMlx1
MDVkYyB4MSAoXHUwNWQwXHUwNWQ1IFx1MDVkNFx1MDVkMlx1MDVkM1x1MDVlOCBcdTA1ZDFcdTA1
ZTFcdTA1ZTdcdTA1ZDVcdTA1ZTQgeDEwIFx1MDVkMFx1MDVkZCBcdTA1ZDRcdTA1ZTRcdTA1ZThc
dTA1ZDVcdTA1ZDEgXHUwNWUyXHUwNWRjIHgxMCkuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQi
CiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZTJcdTA1ZThcdTA1
ZDVcdTA1ZTUgMTogREMgY291cGxpbmcsIDEgVi9kaXYuIFx1MDVlNlx1MDVkOVx1MDVlOCBcdTA1
ZDRcdTA1ZDZcdTA1ZGVcdTA1ZGY6IDIgbXMvZGl2LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0
IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ4XHUwNWU4XHUw
NWQ5XHUwNWQyXHUwNWU4OiBcdTA1ZTJcdTA1ZThcdTA1ZDVcdTA1ZTUgMSwgRmFsbGluZyAoXHUw
NWQ5XHUwNWU4XHUwNWQ5XHUwNWQzXHUwNWQ0KSwgXHUwNWU4XHUwNWRlXHUwNWQ0IDMuNzAgVi4i
LAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAg
ICJ0ZXh0IjogIlx1MDVkNFx1MDVkZVx1MDVkN1x1MDVlOVx1MDVkMSBcdTA1ZTlcdTA1ZDVcdTA1
ZGVcdTA1ZTggXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVkNFx1MDVkMlx1MDVkM1x1MDVlOFx1MDVk
NCBcdTA1ZDEte21pY30sIFx1MDVkYlx1MDVkYSBcdTA1ZTlcdTA1ZDBcdTA1ZDdcdTA1ZThcdTA1
ZDkgXHUwNWRiXHUwNWQ5XHUwNWQxXHUwNWQ1XHUwNWQ5IFx1MDVkNFx1MDVkNVx1MDVkMCBcdTA1
ZTJcdTA1ZDVcdTA1ZGNcdTA1ZDQgXHUwNWQ5XHUwNWU5XHUwNWU4IFx1MDVkY1x1MDVlOVx1MDVk
OVx1MDVkM1x1MDVkNVx1MDVlOC4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9
CiAgICAgIF0sCiAgICAgICJlYWNoIjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1
MDVkYlx1MDVkMVx1MDVkNCBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUw
NWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNy4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIK
ICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVkZVx1MDVl
YVx1MDVkZiAzIFx1MDVlOVx1MDVlMFx1MDVkOVx1MDVkNVx1MDVlYSBcdTA1ZDVcdTA1ZGNcdTA1
ZDdcdTA1ZTUgU2luZ2xlIFx1MDVkMVx1MDVlMVx1MDVlN1x1MDVkNVx1MDVlNC4iLAogICAgICAg
ICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0Ijog
Ilx1MDVkNFx1MDVkM1x1MDVkY1x1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5
XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNy4gXHUwNWQ0XHUwNWRlXHUwNWQ3
XHUwNWU5XHUwNWQxIFx1MDVkZVx1MDVkNVx1MDVkM1x1MDVkMyBcdTA1ZGJcdTA1ZGVcdTA1ZDQg
XHUwNWQ2XHUwNWRlXHUwNWRmIFx1MDVlMlx1MDVkMyBcdTA1ZTkte2RvbmdsZX0gXHUwNWU5XHUw
NWQ1XHUwNWRlXHUwNWUyIFx1MDVkMFx1MDVlYSB7bWljfS4iLAogICAgICAgICAgIndhaXQiOiAi
bWljX2xpbmsiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZTdc
dTA1ZThcdTA1ZDAgXHUwNWQxXHUwNWUxXHUwNWU3XHUwNWQ1XHUwNWU0IFx1MDVkMFx1MDVlYSBc
dTA1ZDRcdTA1ZTBcdTA1ZTdcdTA1ZDVcdTA1ZDNcdTA1ZDQgXHUwNWQ0XHUwNWUwXHUwNWRlXHUw
NWQ1XHUwNWRiXHUwNWQ0IFx1MDVkMVx1MDVkOVx1MDVkNVx1MDVlYVx1MDVlOCBcdTA1ZDBcdTA1
ZDdcdTA1ZThcdTA1ZDkgXHUwNWQ0XHUwNWUyXHUwNWRjXHUwNWQ5XHUwNWQ5XHUwNWQ0IFx1MDVk
Yy0zLjkgVi4gXHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQzIFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVk
NCBcdTA1ZDEtVl9zYWcuIFx1MDVkMFx1MDVkZCBcdTA1ZDRcdTA1ZTFcdTA1ZTdcdTA1ZDVcdTA1
ZTQgXHUwNWRjXHUwNWQwIFx1MDVlMFx1MDVlYVx1MDVlNFx1MDVlMSwgXHUwNWQ0XHUwNWU3XHUw
NWRjXHUwNWQzIDMuNzAgXHUwNWQ1XHUwNWQxXHUwNWQ0XHUwNWUyXHUwNWU4XHUwNWQ1XHUwNWVh
IFwiXHUwNWRjXHUwNWQwIFx1MDVlMFx1MDVlYVx1MDVlNFx1MDVlMVwiLiIsCiAgICAgICAgICAi
d2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImZpbmlzaCI6IFtdCiAgICB9
LAogICAgewogICAgICAiaWQiOiAicDA0LXN0cmVhbS1kdXR5IiwKICAgICAgInN0YWdlIjogMSwK
ICAgICAgInRpdGxlIjogIlx1MDVkNlx1MDVlOFx1MDVkZDogXHUwNWRlXHUwNWQ3XHUwNWQ1XHUw
NWQxXHUwNWU4IFx1MDVkMVx1MDVkY1x1MDVkOSBcdTA1ZDBcdTA1ZDVcdTA1ZDNcdTA1ZDlcdTA1
ZDUgXHUwNWRlXHUwNWQ1XHUwNWRjIFx1MDVlOVx1MDVkOVx1MDVkM1x1MDVkNVx1MDVlOCBcdTA1
ZThcdTA1ZTZcdTA1ZDlcdTA1ZTMiLAogICAgICAid2h5IjogIlx1MDVkZVx1MDVlNFx1MDVlOFx1
MDVkOVx1MDVkMyBcdTA1ZDFcdTA1ZDlcdTA1ZGYgXHUwNWRlXHUwNWQ0IFx1MDVlOVx1MDVlMlx1
MDVkNVx1MDVkY1x1MDVkNCBcdTA1ZGNcdTA1ZDRcdTA1ZDdcdTA1ZDZcdTA1ZDlcdTA1ZTcgXHUw
NWU3XHUwNWQ5XHUwNWU5XHUwNWQ1XHUwNWU4IFx1MDVlOFx1MDVkM1x1MDVkOVx1MDVkNSBcdTA1
ZTRcdTA1ZWFcdTA1ZDVcdTA1ZDcgXHUwNWRjXHUwNWQxXHUwNWQ5XHUwNWRmIFx1MDVkZVx1MDVk
NCBcdTA1ZTlcdTA1ZTJcdTA1ZDVcdTA1ZGNcdTA1ZDQgXHUwNWRjXHUwNWU5XHUwNWQzXHUwNWU4
IFx1MDVkMFx1MDVkNVx1MDVkM1x1MDVkOVx1MDVkNSBcdTA1ZGJcdTA1ZGMgXHUwNWQ0XHUwNWQ2
XHUwNWRlXHUwNWRmLiBcdTA1ZTdcdTA1ZDVcdTA1ZDFcdTA1ZTIgXHUwNWRiXHUwNWRlXHUwNWQ0
IFx1MDVlOVx1MDVkNVx1MDVkNVx1MDVkNCBcdTA1ZGNcdTA1ZTJcdTA1ZTZcdTA1ZDVcdTA1ZTgg
XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlOVx1MDVkOVx1MDVkM1x1MDVkNVx1MDVlOCBcdTA1ZDFc
dTA1ZTlcdTA1ZTdcdTA1ZDguIiwKICAgICAgIm1vZGUiOiAicG93ZXIiLAogICAgICAicmVjb3Jk
IjogdHJ1ZSwKICAgICAgInNldHRsZV9zIjogMTUsCiAgICAgICJnZWFyIjogWwogICAgICAgICJc
dTA1ZTFcdTA1ZTRcdTA1ZTciLAogICAgICAgICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1
ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSAoXHUwNWQ2XHUwNWU4XHUwNWRkKSIsCiAgICAgICAgIlx1
MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIChcdTA1ZGVc
dTA1ZWFcdTA1ZDcpIgogICAgICBdLAogICAgICAic2V0dXAiOiBbCiAgICAgICAgIlx1MDVlMVx1
MDVlNFx1MDVlNyAzLjkwIFYgXHUwNWQzXHUwNWU4XHUwNWRhIFx1MDVkZVx1MDVkNVx1MDVkY1x1
MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBLCBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhc
dTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiBcdTA1ZTJcdTA1ZGMgXHUwNWQ0XHUwNWU0XHUwNWQz
XHUwNWQ5XHUwNWRkLCB7ZG9uZ2xlfSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWQwXHUwNWQ3XHUw
NWQzLiIKICAgICAgXSwKICAgICAgInBhcmFtcyI6IHsKICAgICAgICAibGluayI6ICJlc3Bub3ci
LAogICAgICAgICJyYXRlIjogMTYwMDAsCiAgICAgICAgImNvZGVjIjogImFkcGNtIiwKICAgICAg
ICAiZnJhbWVfbXMiOiAyMCwKICAgICAgICAidHhwd3IiOiAxNCwKICAgICAgICAiY3B1IjogMjQw
LAogICAgICAgICJsZWQiOiAwLAogICAgICAgICJzcmMiOiAidG9uZSIKICAgICAgfSwKICAgICAg
InN3ZWVwIjogewogICAgICAgICJrZXkiOiAic3RyZWFtIiwKICAgICAgICAidmFsdWVzIjogWwog
ICAgICAgICAgMCwKICAgICAgICAgIDEKICAgICAgICBdCiAgICAgIH0sCiAgICAgICJzdGVwX3Mi
OiAyMCwKICAgICAgInNpZ25hbCI6ICJub25lIiwKICAgICAgIm1ldHJpY3MiOiBbCiAgICAgICAg
ImticHMiLAogICAgICAgICJsb3NzX3BjdCIsCiAgICAgICAgInJzc2lfYXZnIgogICAgICBdLAog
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
ICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkMVx1MDVkNlx1MDVkZVx1MDVkZiBcdTA1ZDRc
dTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDhcdTA1ZDQgXHUwNWQ0XHUwNWUxXHUwNWVhXHUwNWRiXHUw
NWRjIFx1MDVlMlx1MDVkYyBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1
ZDhcdTA1ZTggQSBcdTA1ZDVcdTA1ZDZcdTA1ZGJcdTA1ZDVcdTA1ZTggXHUwNWUyXHUwNWU4XHUw
NWRhIFx1MDVkZVx1MDVkZVx1MDVkNVx1MDVlNlx1MDVlMi4gXHUwNWQxXHUwNWUxXHUwNWQ1XHUw
NWUzIFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkMyBcdTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDUgKG1B
KSBcdTA1ZDVcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWRlXHUwNWVhXHUwNWQ3IFx1MDVkZVx1MDVk
ZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIChWKS4iLAogICAg
ICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJmaW5pc2giOiBb
XQogICAgfSwKICAgIHsKICAgICAgImlkIjogInAwNS1zbGVlcC1jdXJyZW50cyIsCiAgICAgICJz
dGFnZSI6IDEsCiAgICAgICJ0aXRsZSI6ICJcdTA1ZDZcdTA1ZThcdTA1ZGVcdTA1ZDkgXHUwNWU5
XHUwNWQ5XHUwNWUwXHUwNWQ0OiBsaWdodCBcdTA1ZGVcdTA1ZDVcdTA1ZGMgZGVlcCIsCiAgICAg
ICJ3aHkiOiAiXHUwNWRiXHUwNWRlXHUwNWQ0IHttaWN9IFx1MDVlNlx1MDVkNVx1MDVlOFx1MDVk
YSBcdTA1ZGJcdTA1ZTlcdTA1ZDRcdTA1ZDVcdTA1ZDAgXHUwNWQ5XHUwNWU5XHUwNWRmLiBcdTA1
ZTdcdTA1ZDVcdTA1ZDFcdTA1ZTIgXHUwNWRiXHUwNWRlXHUwNWQ0IFx1MDVkNlx1MDVkZVx1MDVk
ZiBcdTA1ZDRcdTA1ZGVcdTA1ZWFcdTA1ZTBcdTA1ZDQgXHUwNWUxXHUwNWQ1XHUwNWRjXHUwNWRj
XHUwNWQ0IFx1MDVlMFx1MDVkNVx1MDVlYVx1MDVlMFx1MDVlYSBcdTA1ZDVcdTA1ZDBcdTA1ZGQg
XHUwNWU5XHUwNWQ1XHUwNWQ1XHUwNWQ0IFx1MDVkY1x1MDVkOVx1MDVlOVx1MDVkNVx1MDVkZiBc
dTA1ZDFcdTA1ZDlcdTA1ZGYgXHUwNWU5XHUwNWQ5XHUwNWQzXHUwNWQ1XHUwNWU4XHUwNWQ5XHUw
NWRkLiIsCiAgICAgICJtb2RlIjogInBvd2VyIiwKICAgICAgInJlY29yZCI6IGZhbHNlLAogICAg
ICAic2V0dGxlX3MiOiA1LAogICAgICAibmVlZHNfdXNiX3VucGx1ZyI6IHRydWUsCiAgICAgICJn
ZWFyIjogWwogICAgICAgICJcdTA1ZTFcdTA1ZTRcdTA1ZTciLAogICAgICAgICJcdTA1ZGVcdTA1
ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSAoXHUwNWQ2XHUwNWU4XHUw
NWRkKSIsCiAgICAgICAgIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVk
OFx1MDVlOCBCIChcdTA1ZGVcdTA1ZWFcdTA1ZDcpIiwKICAgICAgICAiXHUwNWQ3XHUwNWQ1XHUw
NWQ4IFx1MDVkMlx1MDVlOVx1MDVlOCBcdTA1ZTJcdTA1ZGQgXHUwNWVhXHUwNWU0XHUwNWUxXHUw
NWUwXHUwNWQ5XHUwNWQ1XHUwNWVhIFx1MDVlYVx1MDVlMFx1MDVkOVx1MDVkZiIKICAgICAgXSwK
ICAgICAgInNldHVwIjogWwogICAgICAgICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlc
dTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZTJcdTA1ZGMgXHUwMGI1QSBcdTA1ZDFcdTA1ZDhcdTA1
ZDVcdTA1ZTgsIFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDJcdTA1ZTlcdTA1ZTggXHUwNWQxXHUw
NWRlXHUwNWU3XHUwNWQxXHUwNWQ5XHUwNWRjIFx1MDVkMFx1MDVkY1x1MDVkOVx1MDVkNS4gVVNC
IFx1MDVkZVx1MDVlMFx1MDVkNVx1MDVlYVx1MDVlNyBcdTA1ZDFcdTA1ZDZcdTA1ZGVcdTA1ZGYg
XHUwNWQ0XHUwNWRlXHUwNWQzXHUwNWQ5XHUwNWQzXHUwNWQ0LiIKICAgICAgXSwKICAgICAgInBh
cmFtcyI6IHsKICAgICAgICAibGluayI6ICJlc3Bub3ciLAogICAgICAgICJzdHJlYW0iOiAxLAog
ICAgICAgICJsZWQiOiAwLAogICAgICAgICJjcHUiOiAyNDAKICAgICAgfSwKICAgICAgInN3ZWVw
IjogewogICAgICAgICJrZXkiOiAic2xlZXAiLAogICAgICAgICJ2YWx1ZXMiOiBbCiAgICAgICAg
ICAibGlnaHQ6OTAiLAogICAgICAgICAgImRlZXA6OTAiCiAgICAgICAgXQogICAgICB9LAogICAg
ICAic3RlcF9zIjogNDAsCiAgICAgICJzaWduYWwiOiAibm9uZSIsCiAgICAgICJtZXRyaWNzIjog
WwogICAgICAgICJ0ZW1wX2MiCiAgICAgIF0sCiAgICAgICJtYW51YWwiOiBbCiAgICAgICAgInVB
X3NsZWVwIiwKICAgICAgICAiViIsCiAgICAgICAgIm5vdGVzIgogICAgICBdLAogICAgICAicHJl
cCI6IFsKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGJcdTA1ZDFcdTA1ZDQgXHUw
NWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1
ZTRcdTA1ZTcgKE9VVFBVVCBPRkYpLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAg
IH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRiXHUwNWQ1XHUwNWQ1XHUwNWRm
IFx1MDVkMVx1MDVlMVx1MDVlNFx1MDVlNyAzLjkwIFYgXHUwNWQ1XHUwNWQ0XHUwNWQyXHUwNWQx
XHUwNWRjXHUwNWVhIFx1MDVkNlx1MDVlOFx1MDVkZCAwLjUwIEEuIiwKICAgICAgICAgICJ3YWl0
IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGVc
dTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQTogXHUwNWQ3XHUwNWQ1
XHUwNWQ4IFx1MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZGNcdTA1ZTlcdTA1ZTdcdTA1ZTIg
bUEsIFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWRjXHUw
NWU5XHUwNWU3XHUwNWUyIENPTS4gXHUwNWQ3XHUwNWQ1XHUwNWQyXHUwNWQ0IFx1MDVlMlx1MDVk
YyBtQSBEQy4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsK
ICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNcdTA1ZDVc
dTA1ZGQgXHUwNWU5XHUwNWRjIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoKykgXHUwNWQwXHUw
NWRjIFx1MDVlOVx1MDVlN1x1MDVlMiBtQSBcdTA1ZTlcdTA1ZGMgXHUwNWRlXHUwNWQ1XHUwNWRj
XHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEuIiwKICAgICAgICAgICJ3YWl0IjogIm5l
eHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDVc
dTA1ZDggXHUwNWRlLUNPTSBcdTA1ZTlcdTA1ZGMgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUw
NWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgXHUwNWQwXHUwNWRjIFx1MDVlNFx1MDVkMyBCQVQrIFx1
MDVkMVx1MDVkMlx1MDVkMSB7bWljfS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAg
ICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1
ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWU5XHUwNWRjIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVl
NyAoXHUyMjEyKSBcdTA1ZDBcdTA1ZGMgXHUwNWU0XHUwNWQzIEJBVFx1MjIxMiBcdTA1ZDFcdTA1
ZDJcdTA1ZDEge21pY30uIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAg
ICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlc
dTA1ZGVcdTA1ZDhcdTA1ZTggQjogXHUwNWQ3XHUwNWQ1XHUwNWQyXHUwNWQ0IFx1MDVlMlx1MDVk
YyBWIERDLiBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVl
Mlx1MDVkYyBCQVQrLCBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4
IFx1MDVlMlx1MDVkYyBCQVRcdTIyMTIgXHUwNWU5XHUwNWRjIHttaWN9LiIsCiAgICAgICAgICAi
d2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUw
NWQ1XHUwNWQzXHUwNWQwIFx1MDVlOVx1MDVkNFx1MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZDRcdTA1
ZDdcdTA1ZWFcdTA1ZDVcdTA1ZGEgXHUwNWRlXHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVkMFx1MDVl
YSB7bWljfSBcdTA1ZGMtQkIuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiLAogICAgICAgICAg
ImNhYmxlIjogImN1dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1
MDVkMFx1MDVkZCBcdTA1ZGJcdTA1ZDFcdTA1ZGMgVVNCIFx1MDVkZVx1MDVkN1x1MDVkNVx1MDVk
MVx1MDVlOCBcdTA1ZGMte21pY30sIFx1MDVlMFx1MDVlYVx1MDVlNyBcdTA1ZDBcdTA1ZDVcdTA1
ZWFcdTA1ZDUuIiwKICAgICAgICAgICJ3YWl0IjogIm1pY191c2Jfb2ZmIiwKICAgICAgICAgICJj
YWJsZSI6ICJyZWd1bGFyIgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAi
XHUwNWQ0XHUwNWQzXHUwNWRjXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlc
dTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChPVVRQVVQgT04pLiBcdTA1ZGVc
dTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiBcdTA1ZTZcdTA1ZThc
dTA1ZDlcdTA1ZGEgXHUwNWRjXHUwNWQ0XHUwNWU4XHUwNWQwXHUwNWQ1XHUwNWVhIDMuODUgXHUw
NWUyXHUwNWQzIDMuOTUgVi4iLAogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vbiIsCiAgICAg
ICAgICAiY2FibGUiOiAiY3V0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQi
OiAiXHUwNWQ0XHUwNWQzXHUwNWRjXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1
ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChPVVRQVVQgT04pLiBcdTA1
ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiBcdTA1ZTZcdTA1
ZThcdTA1ZDlcdTA1ZGEgXHUwNWRjXHUwNWQ0XHUwNWU4XHUwNWQwXHUwNWQ1XHUwNWVhIDMuODUg
XHUwNWUyXHUwNWQzIDMuOTUgVi4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIsCiAgICAgICAg
ICAiY2FibGUiOiAicmVndWxhciIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0
IjogIlx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQyXHUwNWU5XHUw
NWU4OiBcdTA1ZWFcdTA1ZTRcdTA1ZTFcdTA1ZTBcdTA1ZDlcdTA1ZWEgXHUwNWQwXHUwNWQ3XHUw
NWVhIFx1MDVlMlx1MDVkYyBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQ0XHUwNWU0XHUwNWRjXHUw
NWQ1XHUwNWUxIFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcsIFx1MDVkNFx1
MDVlOVx1MDVlMFx1MDVkOVx1MDVkOVx1MDVkNCBcdTA1ZTJcdTA1ZGMgQkFUKy4gXHUwNWUyXHUw
NWRiXHUwNWU5XHUwNWQ5XHUwNWQ1IFx1MDVkNFx1MDVkNlx1MDVlOFx1MDVkZCBcdTA1ZTJcdTA1
ZDVcdTA1ZDFcdTA1ZTggXHUwNWQxXHUwNWQyXHUwNWU5XHUwNWU4IFx1MDVkNVx1MDVkY1x1MDVk
MCBcdTA1ZDFcdTA1ZGVcdTA1ZDMuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAg
fSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGJcdTA1ZDFcdTA1ZDQgXHUwNWQw
XHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRc
dTA1ZTcgXHUwNWRjXHUwNWU0XHUwNWUwXHUwNWQ5IFx1MDVkNFx1MDVkN1x1MDVkY1x1MDVlNFx1
MDVlYSBcdTA1ZDhcdTA1ZDVcdTA1ZDVcdTA1ZDcgKFx1MDVkZVx1MDVlMlx1MDVkMVx1MDVlOCBc
dTA1ZDhcdTA1ZDVcdTA1ZDVcdTA1ZDcgXHUwNWRlXHUwNWUwXHUwNWVhXHUwNWU3IFx1MDVkMFx1
MDVlYSBcdTA1ZDRcdTA1ZGVcdTA1ZDMgXHUwNWRjXHUwNWU4XHUwNWQyXHUwNWUyKS4iLAogICAg
ICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0
IjogIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBOiBc
dTA1ZDRcdTA1ZTJcdTA1ZDFcdTA1ZTggXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVkN1x1MDVkNVx1
MDVkOCBcdTA1ZDRcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWRjXHUwNWU5XHUwNWU3XHUw
NWUyIFx1MDBiNUEgKFx1MDVkMFx1MDVkZCBcdTA1ZDlcdTA1ZTkgXHUwNWU5XHUwNWU3XHUwNWUy
IFx1MDVlMFx1MDVlNFx1MDVlOFx1MDVkMykgXHUwNWQ1XHUwNWUxXHUwNWQ1XHUwNWQxXHUwNWQx
IFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZDdcdTA1ZDVcdTA1ZDJcdTA1ZDQgXHUwNWRjLVx1MDBi
NUEgREMuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAg
ICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZDNcdTA1ZGNcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1
MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcuIiwK
ICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfQogICAgICBdLAogICAgICAiZWFjaCI6
IFsKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5
XHUwNWQ0XHUwNWQyXHUwNWU5XHUwNWU4IFx1MDVkZVx1MDVkN1x1MDVkNVx1MDVkMVx1MDVlOC4g
XHUwNWQ0XHUwNWQ1XHUwNWQwIFx1MDVkN1x1MDVkOVx1MDVkOVx1MDVkMSBcdTA1ZGNcdTA1ZDRc
dTA1ZDlcdTA1ZDVcdTA1ZWEgXHUwNWRlXHUwNWQ3XHUwNWQ1XHUwNWQxXHUwNWU4IFx1MDVkYlx1
MDVlOS17bWljfSBcdTA1ZTJcdTA1ZTguIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAg
ICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDFcdTA1ZTZcdTA1ZTJcdTA1
ZDMgXHUwNWQ0XHUwNWQ2XHUwNWQ0IHttaWN9IFx1MDVkOVx1MDVkOVx1MDVlOFx1MDVkM1x1MDVk
ZCBcdTA1ZGMtOTAgXHUwNWU5XHUwNWUwXHUwNWQ5XHUwNWQ1XHUwNWVhLiBcdTA1ZGJcdTA1ZTlc
dTA1ZWFcdTA1ZDVcdTA1ZTRcdTA1ZDlcdTA1ZTIgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWQ5XHUw
NWU4XHUwNWQ0IFx1MDVkY1x1MDVkMFx1MDVkN1x1MDVkNVx1MDVlOCwgXHUwNWQ0XHUwNWUxXHUw
NWU4IFx1MDVkMFx1MDVlYSBcdTA1ZWFcdTA1ZTRcdTA1ZTFcdTA1ZTBcdTA1ZDlcdTA1ZWEgXHUw
NWQ0XHUwNWQyXHUwNWU5XHUwNWU4IFx1MDVkZS1CQVQrLiIsCiAgICAgICAgICAid2FpdCI6ICJu
ZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQxXHUwNWQ2
XHUwNWRlXHUwNWRmIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVkOVx1MDVlOFx1MDVkNCAoNDAgXHUw
NWU5XHUwNWUwXHUwNWQ5XHUwNWQ1XHUwNWVhKSBcdTA1ZTdcdTA1ZThcdTA1ZDAgXHUwNWQwXHUw
NWVhIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIFx1
MDVkNVx1MDVkNlx1MDVkYlx1MDVkNVx1MDVlOCBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUyXHUw
NWU4XHUwNWRhIFx1MDVkNFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMSAoXHUwMGI1QSkuIiwKICAg
ICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4
dCI6ICJcdTA1ZDFcdTA1ZTFcdTA1ZDVcdTA1ZTMgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWQ5XHUw
NWU4XHUwNWQ0IFx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWQyXHUw
NWU5XHUwNWU4IFx1MDVkMVx1MDVkN1x1MDVkNlx1MDVlOFx1MDVkNCwgXHUwNWQ1XHUwNWU4XHUw
NWU3IFx1MDVkMFx1MDVkNiBcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDMgXHUwNWQwXHUwNWVhIFx1
MDVkNFx1MDVlMlx1MDVlOFx1MDVkYS4gXHUwNWRiXHUwNWRhIHttaWN9IFx1MDVkOVx1MDVlYVx1
MDVlMlx1MDVkNVx1MDVlOFx1MDVlOCBcdTA1ZDFcdTA1ZGNcdTA1ZDkgXHUwNWRjXHUwNWQ0XHUw
NWQ5XHUwNWVhXHUwNWU3XHUwNWUyLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAg
IH0KICAgICAgXSwKICAgICAgImZpbmlzaCI6IFsKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6
ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWQyXHUwNWU5XHUwNWU4IFx1MDVk
ZVx1MDVkN1x1MDVkNVx1MDVkMVx1MDVlOCBcdTA1ZDVcdTA1ZGJcdTA1ZDFcdTA1ZDQgXHUwNWQw
XHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRc
dTA1ZTcuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAg
ICAgICAgICAidGV4dCI6ICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1
ZDhcdTA1ZTggQTogXHUwNWQ0XHUwNWQ3XHUwNWQ2XHUwNWU4IFx1MDVkMFx1MDVlYSBcdTA1ZDRc
dTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQ0XHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVkY1x1
MDVlOVx1MDVlN1x1MDVlMiBtQSBcdTA1ZDVcdTA1ZDRcdTA1ZDdcdTA1ZDVcdTA1ZDJcdTA1ZDQg
XHUwNWRjLW1BIERDLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAg
ICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWUxXHUwNWU4IFx1MDVkMFx1MDVlYSBc
dTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQ0XHUwNWQyXHUwNWU5XHUwNWU4IFx1MDVkNVx1MDVkNFx1
MDVkM1x1MDVkY1x1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUw
NWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNy4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIK
ICAgICAgICB9CiAgICAgIF0KICAgIH0sCiAgICB7CiAgICAgICJpZCI6ICJwMDYtYmF0LXZzLXVz
Yi1wYXRoIiwKICAgICAgInN0YWdlIjogMSwKICAgICAgInRpdGxlIjogIlx1MDVkZVx1MDVlMVx1
MDVkY1x1MDVkNVx1MDVkYyBcdTA1ZDRcdTA1ZDZcdTA1ZTBcdTA1ZDQ6IEJBVCBcdTA1ZGVcdTA1
ZDVcdTA1ZGMgVVNCIDUgViIsCiAgICAgICJ3aHkiOiAiXHUwNWQ0XHUwNWRlXHUwNWQ4XHUwNWUy
XHUwNWRmIFx1MDVkNVx1MDVkNFx1MDVkZVx1MDVkNVx1MDVkNVx1MDVlMVx1MDVlYSBcdTA1ZGVc
dTA1ZWFcdTA1ZTBcdTA1ZDRcdTA1ZDJcdTA1ZDlcdTA1ZGQgXHUwNWQwXHUwNWQ3XHUwNWU4XHUw
NWVhIFx1MDVkYlx1MDVlOVx1MDVkZVx1MDVkNlx1MDVkOVx1MDVlMFx1MDVkOVx1MDVkZCBcdTA1
ZGUtVVNCLiBcdTA1ZGVcdTA1ZTlcdTA1ZDVcdTA1ZDVcdTA1ZDQgXHUwNWU2XHUwNWU4XHUwNWQ5
XHUwNWRiXHUwNWQ0IFx1MDVkNVx1MDVlOFx1MDVlNlx1MDVlNFx1MDVlYSBcdTA1ZThcdTA1ZTJc
dTA1ZTkgXHUwNWQxXHUwNWU5XHUwNWUwXHUwNWQ5IFx1MDVkNFx1MDVkZVx1MDVlMVx1MDVkY1x1
MDVkNVx1MDVkY1x1MDVkOVx1MDVkZCwgXHUwNWQ1XHUwNWU3XHUwNWQ1XHUwNWQxXHUwNWUyIFx1
MDVkMFx1MDVkZCBcdTA1ZDRcdTA1ZDZcdTA1ZTBcdTA1ZWEgVVNCIFx1MDVkZVx1MDVkYlx1MDVl
MFx1MDVkOVx1MDVlMVx1MDVkNCBcdTA1ZThcdTA1ZTJcdTA1ZTkgXHUwNWRjXHUwNWQwXHUwNWQ1
XHUwNWQzXHUwNWQ5XHUwNWQ1LiIsCiAgICAgICJtb2RlIjogInJhZGlvIiwKICAgICAgInJlY29y
ZCI6IHRydWUsCiAgICAgICJzZXR0bGVfcyI6IDUsCiAgICAgICJnZWFyIjogWwogICAgICAgICJc
dTA1ZTFcdTA1ZTRcdTA1ZTciLAogICAgICAgICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1
ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSAoXHUwNWQ2XHUwNWU4XHUwNWRkKSIsCiAgICAgICAgIlx1
MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIChcdTA1ZGVc
dTA1ZWFcdTA1ZDcpIiwKICAgICAgICAiXHUwNWRlXHUwNWQzIFx1MDVkNlx1MDVlOFx1MDVkZCBV
U0IgKFVTQiB0ZXN0ZXIpIiwKICAgICAgICAiXHUwNWRiXHUwNWQxXHUwNWRjIFVTQiBcdTA1ZThc
dTA1ZDJcdTA1ZDlcdTA1ZGMiCiAgICAgIF0sCiAgICAgICJzZXR1cCI6IFsKICAgICAgICAiXHUw
NWU2XHUwNWUyXHUwNWQzIFx1MDVlOFx1MDVkMFx1MDVlOVx1MDVkNVx1MDVkZjogXHUwNWUxXHUw
NWU0XHUwNWU3IFx1MDVlMlx1MDVkYyBCQVQuIFx1MDVlNlx1MDVlMlx1MDVkMyBcdTA1ZTlcdTA1
ZTBcdTA1ZDk6IFx1MDVkYlx1MDVkMVx1MDVkYyBVU0IgXHUwNWU4XHUwNWQyXHUwNWQ5XHUwNWRj
IFx1MDVkM1x1MDVlOFx1MDVkYSBcdTA1ZGVcdTA1ZDMgVVNCLiB7ZG9uZ2xlfSAzIFx1MDVkZVx1
MDVkOFx1MDVlOC4iCiAgICAgIF0sCiAgICAgICJwYXJhbXMiOiB7CiAgICAgICAgImxpbmsiOiAi
ZXNwbm93IiwKICAgICAgICAicmF0ZSI6IDE2MDAwLAogICAgICAgICJjb2RlYyI6ICJwY20xNiIs
CiAgICAgICAgImZyYW1lX21zIjogMjAsCiAgICAgICAgInR4cHdyIjogMTQsCiAgICAgICAgInNy
YyI6ICJtaWMiLAogICAgICAgICJnYWluIjogMTIKICAgICAgfSwKICAgICAgInN3ZWVwIjogbnVs
bCwKICAgICAgIm1hbnVhbF9zd2VlcCI6IHsKICAgICAgICAiZmllbGQiOiAibm90ZXMiLAogICAg
ICAgICJ2YWx1ZXMiOiBbCiAgICAgICAgICAiXHUwNWUxXHUwNWQ1XHUwNWRjXHUwNWRjXHUwNWQ0
OiBcdTA1ZTFcdTA1ZTRcdTA1ZTcgMy45MCBWIFx1MDVlMlx1MDVkYyBCQVQiLAogICAgICAgICAg
IlVTQjogXHUwNWRiXHUwNWQxXHUwNWRjIFx1MDVlOFx1MDVkMlx1MDVkOVx1MDVkYyA1IFYiCiAg
ICAgICAgXQogICAgICB9LAogICAgICAic3RlcF9zIjogMjAsCiAgICAgICJzaWduYWwiOiAic2ls
ZW5jZSIsCiAgICAgICJtZXRyaWNzIjogWwogICAgICAgICJmbG9vcl9kYmZzIiwKICAgICAgICAi
bGV2ZWxfZGJmcyIsCiAgICAgICAgInBlYWtfZGJmcyIsCiAgICAgICAgImxvc3NfcGN0IgogICAg
ICBdLAogICAgICAibWFudWFsIjogWwogICAgICAgICJtQV9hdmciLAogICAgICAgICJWIiwKICAg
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
IjogIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBOiBc
dTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVkY1x1MDVlOVx1
MDVlN1x1MDVlMiBtQSwgXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVlOVx1MDVkN1x1MDVkNVx1MDVl
OCBcdTA1ZGNcdTA1ZTlcdTA1ZTdcdTA1ZTIgQ09NLiBcdTA1ZDdcdTA1ZDVcdTA1ZDJcdTA1ZDQg
XHUwNWUyXHUwNWRjIG1BIERDLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0s
CiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkMFx1
MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZTlcdTA1ZGMgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3ICgr
KSBcdTA1ZDBcdTA1ZGMgXHUwNWU5XHUwNWU3XHUwNWUyIG1BIFx1MDVlOVx1MDVkYyBcdTA1ZGVc
dTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQS4iLAogICAgICAgICAg
IndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1
MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZGUtQ09NIFx1MDVlOVx1MDVkYyBcdTA1ZGVcdTA1ZDVcdTA1
ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZDBcdTA1ZGMgXHUwNWU0XHUw
NWQzIEJBVCsgXHUwNWQxXHUwNWQyXHUwNWQxIHttaWN9LiIsCiAgICAgICAgICAid2FpdCI6ICJu
ZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQ1
XHUwNWQ4IFx1MDVlOVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZTlcdTA1ZGMgXHUwNWQ0XHUwNWUx
XHUwNWU0XHUwNWU3IChcdTIyMTIpIFx1MDVkMFx1MDVkYyBcdTA1ZTRcdTA1ZDMgQkFUXHUyMjEy
IFx1MDVkMVx1MDVkMlx1MDVkMSB7bWljfS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAg
ICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkZVx1MDVkNVx1MDVkY1x1
MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCOiBcdTA1ZDdcdTA1ZDVcdTA1ZDJcdTA1ZDQg
XHUwNWUyXHUwNWRjIFYgREMuIFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNcdTA1ZDVc
dTA1ZGQgXHUwNWUyXHUwNWRjIEJBVCssIFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZTlcdTA1ZDdc
dTA1ZDVcdTA1ZTggXHUwNWUyXHUwNWRjIEJBVFx1MjIxMiBcdTA1ZTlcdTA1ZGMge21pY30uIiwK
ICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAi
dGV4dCI6ICJcdTA1ZDRcdTA1ZTBcdTA1ZDcgXHUwNWQwXHUwNWVhIHttaWN9IDMgXHUwNWRlXHUw
NWQ4XHUwNWU4IFx1MDVkZS17ZG9uZ2xlfSBcdTA1ZTJcdTA1ZGMgXHUwNWUxXHUwNWU0XHUwNWQ1
XHUwNWQyLCBcdTA1ZTdcdTA1ZDUgXHUwNWU4XHUwNWQwXHUwNWQ5XHUwNWQ5XHUwNWQ0IFx1MDVk
MVx1MDVkOVx1MDVlMFx1MDVkOVx1MDVkNFx1MDVkZC4iLAogICAgICAgICAgIndhaXQiOiAibmV4
dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVkM1x1
MDVkY1x1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1
MDVkNFx1MDVlMVx1MDVlNFx1MDVlNy4iLAogICAgICAgICAgIndhaXQiOiAibWljX2xpbmsiCiAg
ICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGJcdTA1ZDFcdTA1ZDQg
XHUwNWRlXHUwNWQ2XHUwNWQyXHUwNWRmIFx1MDVkNVx1MDVkZVx1MDVkMFx1MDVkNVx1MDVkNVx1
MDVlOFx1MDVlOCwgXHUwNWQ0XHUwNWU5XHUwNWVhXHUwNWU3IFx1MDVkNFx1MDVlYVx1MDVlOFx1
MDVkMFx1MDVkNVx1MDVlYSBcdTA1ZDEtQkIsIFx1MDVkNVx1MDVkMFx1MDVkYyBcdTA1ZWFcdTA1
ZDNcdTA1ZDFcdTA1ZTggXHUwNWQxXHUwNWQ2XHUwNWRlXHUwNWRmIFx1MDVkNFx1MDVkNFx1MDVl
N1x1MDVkY1x1MDVkOFx1MDVkNC4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9
CiAgICAgIF0sCiAgICAgICJlYWNoIjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1
MDVkNFx1MDVkNlx1MDVlMFx1MDVkNCBcdTA1ZDFcdTA1ZTZcdTA1ZTJcdTA1ZDMgXHUwNWQ0XHUw
NWQ2XHUwNWQ0OiB7dmFsdWV9LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0s
CiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQxXHUwNWU2XHUwNWUyXHUwNWQzIFwi
VVNCXCIgXHUwNWQxXHUwNWRjXHUwNWQxXHUwNWQzOiBcdTA1ZGJcdTA1ZDFcdTA1ZDQgXHUwNWQw
XHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZDVcdTA1ZTBcdTA1ZWFcdTA1ZTcg
XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVkN1x1MDVkNVx1MDVkOFx1MDVkOVx1MDVkZCBcdTA1ZGUt
QkFUKyBcdTA1ZDUtQkFUXHUyMjEyLiBcdTA1ZDFcdTA1ZTZcdTA1ZTJcdTA1ZDMgXCJcdTA1ZTFc
dTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZDRcIiBcdTA1ZDNcdTA1ZGNcdTA1ZDIuIiwKICAgICAgICAg
ICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJc
dTA1ZDFcdTA1ZTZcdTA1ZTJcdTA1ZDMgXCJVU0JcIiBcdTA1ZDFcdTA1ZGNcdTA1ZDFcdTA1ZDM6
IFx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZDBcdTA1ZWEge21pY30gXHUwNWQxXHUwNWRiXHUwNWQx
XHUwNWRjIFVTQiBcdTA1ZThcdTA1ZDJcdTA1ZDlcdTA1ZGMgXHUwNWQzXHUwNWU4XHUwNWRhIFx1
MDVkZVx1MDVkMyBcdTA1ZDQtVVNCIFx1MDVkY1x1MDVkZVx1MDVkOFx1MDVlMlx1MDVkZiBcdTA1
ZDBcdTA1ZDUgXHUwNWRjLUJCLiBcdTA1ZDFcdTA1ZTZcdTA1ZTJcdTA1ZDMgXCJcdTA1ZTFcdTA1
ZDVcdTA1ZGNcdTA1ZGNcdTA1ZDRcIiBcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQwXHUw
NWQ5XHUwNWRmIFx1MDVkYlx1MDVkMVx1MDVkYyBVU0IuIiwKICAgICAgICAgICJ3YWl0IjogIm5l
eHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZGVc
dTA1ZWFcdTA1ZGYgXHUwNWU5LXtkb25nbGV9IFx1MDVkOVx1MDVlOVx1MDVkZVx1MDVlMiBcdTA1
ZDBcdTA1ZWEge21pY30uIiwKICAgICAgICAgICJ3YWl0IjogIm1pY19saW5rIgogICAgICAgIH0s
CiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQxXHUwNWQ2XHUwNWRlXHUwNWRmIFx1
MDVkNFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkOFx1MDVkNCBcdTA1ZTdcdTA1ZThcdTA1ZDAgXHUw
NWQ2XHUwNWU4XHUwNWRkOiBcdTA1ZGVcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1
ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZDFcdTA1ZTZcdTA1ZTJcdTA1ZDMgXCJcdTA1ZTFcdTA1ZDVc
dTA1ZGNcdTA1ZGNcdTA1ZDRcIiwgXHUwNWRlXHUwNWRlXHUwNWQzIFx1MDVkNC1VU0IgXHUwNWQx
XHUwNWU2XHUwNWUyXHUwNWQzIFwiVVNCXCIuIFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkMyBtQSBc
dTA1ZDVcdTA1ZGVcdTA1ZWFcdTA1ZDcuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAg
ICAgfQogICAgICBdLAogICAgICAiZmluaXNoIjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0
IjogIlx1MDVlMFx1MDVlYVx1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWRiXHUwNWQxXHUwNWRjIFx1
MDVkNC1VU0IgXHUwNWQ0XHUwNWU4XHUwNWQyXHUwNWQ5XHUwNWRjIFx1MDVkZS17bWljfS4iLAog
ICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vZmYiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAg
ICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZDdcdTA1ZDZcdTA1ZTggXHUwNWQwXHUwNWVhIFx1MDVk
NFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZDNcdTA1ZThcdTA1ZGEgXHUwNWRlXHUwNWQ1XHUwNWRj
XHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgXHUwNWQwXHUwNWRjIEJBVCsvQkFUXHUy
MjEyIFx1MDVkNVx1MDVkNFx1MDVkM1x1MDVkY1x1MDVlNyBcdTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1
ZDUuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfQogICAgICBdLAogICAgICAi
bmVlZHNfZ2VhciI6ICJcdTA1ZGVcdTA1ZDMgVVNCIChVU0IgdGVzdGVyKSIKICAgIH0sCiAgICB7
CiAgICAgICJpZCI6ICJtMDEtc2VsZi1ub2lzZSIsCiAgICAgICJzdGFnZSI6IDIsCiAgICAgICJ0
aXRsZSI6ICJcdTA1ZThcdTA1ZTJcdTA1ZTkgXHUwNWUyXHUwNWU2XHUwNWRlXHUwNWQ5IFx1MDVl
OVx1MDVkYyBcdTA1ZDRcdTA1ZGVcdTA1ZDlcdTA1ZTdcdTA1ZThcdTA1ZDVcdTA1ZTRcdTA1ZDVc
dTA1ZGYiLAogICAgICAid2h5IjogIlx1MDVlOFx1MDVlNlx1MDVlNFx1MDVlYSBcdTA1ZDRcdTA1
ZThcdTA1ZTJcdTA1ZTkgXHUwNWU5XHUwNWRjIFx1MDVkNFx1MDVkZVx1MDVkOVx1MDVlN1x1MDVl
OFx1MDVkNVx1MDVlNFx1MDVkNVx1MDVkZiBcdTA1ZDFcdTA1ZDdcdTA1ZDNcdTA1ZTggXHUwNWU5
XHUwNWU3XHUwNWQ4LiBcdTA1ZDZcdTA1ZDQgXHUwNWQ0XHUwNWQyXHUwNWQxXHUwNWQ1XHUwNWRj
IFx1MDVkNFx1MDVlYVx1MDVkN1x1MDVlYVx1MDVkNVx1MDVkZiBcdTA1ZGNcdTA1ZGJcdTA1ZGMg
U05SIFx1MDVlOVx1MDVlMFx1MDVkZVx1MDVkM1x1MDVkNVx1MDVkMyBcdTA1ZDBcdTA1ZDdcdTA1
ZTggXHUwNWRiXHUwNWRhLiIsCiAgICAgICJtb2RlIjogInVzYiIsCiAgICAgICJyZWNvcmQiOiB0
cnVlLAogICAgICAic2V0dGxlX3MiOiAyLAogICAgICAiZ2VhciI6IFsKICAgICAgICAiXHUwNWUx
XHUwNWU0XHUwNWQ1XHUwNWQyIFx1MDVkMFx1MDVkNSBcdTA1ZGVcdTA1ZDJcdTA1ZDFcdTA1ZWEi
CiAgICAgIF0sCiAgICAgICJzZXR1cCI6IFsKICAgICAgICAie21pY30gXHUwNWQxLVVTQiwgXHUw
NWU4XHUwNWQzXHUwNWQ5XHUwNWQ1IFx1MDVkYlx1MDVkMVx1MDVkNVx1MDVkOSwgXHUwNWQ3XHUw
NWQzXHUwNWU4IFx1MDVlOVx1MDVlN1x1MDVkOC4iCiAgICAgIF0sCiAgICAgICJwYXJhbXMiOiB7
CiAgICAgICAgImxpbmsiOiAidXNiIiwKICAgICAgICAic3JjIjogIm1pYyIsCiAgICAgICAgInJh
dGUiOiAxNjAwMCwKICAgICAgICAiY29kZWMiOiAicGNtMTYiLAogICAgICAgICJmcmFtZV9tcyI6
IDIwLAogICAgICAgICJnYWluIjogMTIsCiAgICAgICAgInJhZGlvIjogMAogICAgICB9LAogICAg
ICAic3dlZXAiOiBudWxsLAogICAgICAic3RlcF9zIjogMTUsCiAgICAgICJzaWduYWwiOiAic2ls
ZW5jZSIsCiAgICAgICJtZXRyaWNzIjogWwogICAgICAgICJmbG9vcl9kYmZzIiwKICAgICAgICAi
bGV2ZWxfZGJmcyIsCiAgICAgICAgInBlYWtfZGJmcyIsCiAgICAgICAgImRjIgogICAgICBdLAog
ICAgICAibWFudWFsIjogWwogICAgICAgICJub3RlcyIKICAgICAgXSwKICAgICAgInByZXAiOiBb
CiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ1XHUwNWQzXHUwNWQwIFx1MDVlOVx1
MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZGVcdTA1ZDZcdTA1ZDlcdTA1ZGYgXHUwNWQwXHUw
NWVhIHttaWN9OiAzLjkwIFYsIFx1MDVkNFx1MDVkMlx1MDVkMVx1MDVkY1x1MDVkNCAwLjUwIEEs
IFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVkNCBcdTA1ZDNcdTA1ZDVcdTA1ZGNcdTA1ZTdc
dTA1ZWEsIFx1MDVkN1x1MDVkNVx1MDVkOFx1MDVkOVx1MDVkZCBcdTA1ZTJcdTA1ZGMgQkFUKy9C
QVRcdTIyMTIuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiLAogICAgICAgICAgImNhYmxlIjog
ImN1dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVk
M1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWQ0XHUwNWQ3XHUwNWVh
XHUwNWQ1XHUwNWRhIFx1MDVkZVx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZDBcdTA1ZWEge21pY30g
XHUwNWRjLUJCLiIsCiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29uIiwKICAgICAgICAgICJj
YWJsZSI6ICJjdXQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1
ZDdcdTA1ZDFcdTA1ZTggXHUwNWQwXHUwNWVhIHttaWN9IFx1MDVkMVx1MDVkYlx1MDVkMVx1MDVk
YyBVU0IgXHUwNWRjLUJCLiIsCiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29uIiwKICAgICAg
ICAgICJjYWJsZSI6ICJyZWd1bGFyIgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRl
eHQiOiAiXHUwNWQ0XHUwNWUwXHUwNWQ3IFx1MDVkMFx1MDVlYSB7bWljfSBcdTA1ZTJcdTA1ZGMg
XHUwNWUxXHUwNWU0XHUwNWQ1XHUwNWQyIFx1MDVkMFx1MDVkNSBcdTA1ZGVcdTA1ZDJcdTA1ZDFc
dTA1ZWEgXHUwNWRlXHUwNWU3XHUwNWQ1XHUwNWU0XHUwNWRjXHUwNWVhLCBcdTA1ZDdcdTA1ZDVc
dTA1ZTggXHUwNWQ0XHUwNWRlXHUwNWQ5XHUwNWU3XHUwNWU4XHUwNWQ1XHUwNWU0XHUwNWQ1XHUw
NWRmIFx1MDVkYlx1MDVkY1x1MDVlNFx1MDVkOSBcdTA1ZGVcdTA1ZTJcdTA1ZGNcdTA1ZDQuIiwK
ICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAi
dGV4dCI6ICJcdTA1ZGJcdTA1ZDFcdTA1ZDQgXHUwNWRlXHUwNWQ2XHUwNWQyXHUwNWRmIFx1MDVk
NVx1MDVkZVx1MDVkMFx1MDVkNVx1MDVkNVx1MDVlOFx1MDVlOCwgXHUwNWQ0XHUwNWU5XHUwNWVh
XHUwNWU3IFx1MDVkNFx1MDVlYVx1MDVlOFx1MDVkMFx1MDVkNVx1MDVlYSBcdTA1ZDEtQkIsIFx1
MDVkNVx1MDVkMFx1MDVkYyBcdTA1ZWFcdTA1ZDNcdTA1ZDFcdTA1ZTggXHUwNWQxXHUwNWQ2XHUw
NWRlXHUwNWRmIFx1MDVkNFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkOFx1MDVkNC4iLAogICAgICAg
ICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJlYWNoIjogWwogICAg
ICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkY1x1MDVkN1x1MDVlNSBcIlx1MDVkNFx1MDVk
MVx1MDVkMFwiIFx1MDVkNVx1MDVlOVx1MDVkZVx1MDVkNVx1MDVlOCBcdTA1ZTJcdTA1ZGMgXHUw
NWU5XHUwNWU3XHUwNWQ4IDE1IFx1MDVlOVx1MDVlMFx1MDVkOVx1MDVkNVx1MDVlYS4iLAogICAg
ICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJmaW5pc2giOiBb
XQogICAgfSwKICAgIHsKICAgICAgImlkIjogIm0wMi1nYWluLWNsaXBwaW5nIiwKICAgICAgInN0
YWdlIjogMiwKICAgICAgInRpdGxlIjogIlx1MDVkNFx1MDVkMlx1MDVkMVx1MDVlOCBcdTA1ZDNc
dTA1ZDlcdTA1ZDJcdTA1ZDlcdTA1ZDhcdTA1ZGNcdTA1ZDksIFx1MDVlOFx1MDVkNVx1MDVkNVx1
MDVkOVx1MDVkNCBcdTA1ZDUtREMiLAogICAgICAid2h5IjogIlx1MDVkZVx1MDVkNVx1MDVlNlx1
MDVkMCBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWQ0XHUwNWQyXHUwNWQxXHUwNWU4IFx1MDVlOVx1
MDVkMVx1MDVkNSBcdTA1ZDRcdTA1ZDhcdTA1ZDVcdTA1ZGYgXHUwNWQ3XHUwNWQ2XHUwNWU3IFx1
MDVkNVx1MDVkMVx1MDVlOFx1MDVkNVx1MDVlOCBcdTA1ZDFcdTA1ZGNcdTA1ZDkgXHUwNWU4XHUw
NWQ1XHUwNWQ1XHUwNWQ5XHUwNWQ0LiBcdTA1ZTdcdTA1ZDVcdTA1ZDFcdTA1ZTIgXHUwNWQwXHUw
NWVhIFx1MDVlMlx1MDVlOFx1MDVkYSBcdTA1ZDQtZ2FpbiBcdTA1ZGNcdTA1ZGJcdTA1ZGMgXHUw
NWU5XHUwNWQwXHUwNWU4IFx1MDVkNFx1MDVkMVx1MDVkM1x1MDVkOVx1MDVlN1x1MDVkNVx1MDVl
YS4iLAogICAgICAibW9kZSI6ICJ1c2IiLAogICAgICAicmVjb3JkIjogdHJ1ZSwKICAgICAgInNl
dHRsZV9zIjogMiwKICAgICAgImdlYXIiOiBbCiAgICAgICAgIlx1MDVlOFx1MDVkZVx1MDVlN1x1
MDVkNVx1MDVkYyBcdTA1ZTlcdTA1ZGMgQkIiLAogICAgICAgICJcdTA1ZTFcdTA1ZThcdTA1ZDJc
dTA1ZGMiCiAgICAgIF0sCiAgICAgICJzZXR1cCI6IFsKICAgICAgICAie21pY30gXHUwNWQxLVVT
QiwgMzAgXHUwNWUxXCJcdTA1ZGUgXHUwNWRlXHUwNWQ1XHUwNWRjIFx1MDVkNFx1MDVlOFx1MDVk
ZVx1MDVlN1x1MDVkNVx1MDVkYyBcdTA1ZTlcdTA1ZGMgQkIuIgogICAgICBdLAogICAgICAicGFy
YW1zIjogewogICAgICAgICJsaW5rIjogInVzYiIsCiAgICAgICAgInNyYyI6ICJtaWMiLAogICAg
ICAgICJyYXRlIjogMTYwMDAsCiAgICAgICAgImNvZGVjIjogInBjbTE2IiwKICAgICAgICAiZnJh
bWVfbXMiOiAyMCwKICAgICAgICAicmFkaW8iOiAwCiAgICAgIH0sCiAgICAgICJzd2VlcCI6IHsK
ICAgICAgICAia2V5IjogImdhaW4iLAogICAgICAgICJ2YWx1ZXMiOiBbCiAgICAgICAgICAwLAog
ICAgICAgICAgNiwKICAgICAgICAgIDEyLAogICAgICAgICAgMTgsCiAgICAgICAgICAyNCwKICAg
ICAgICAgIDMwCiAgICAgICAgXQogICAgICB9LAogICAgICAic3RlcF9zIjogOCwKICAgICAgInNp
Z25hbCI6ICJ0b25lMWsiLAogICAgICAibWV0cmljcyI6IFsKICAgICAgICAibGV2ZWxfZGJmcyIs
CiAgICAgICAgInBlYWtfZGJmcyIsCiAgICAgICAgImNsaXAiLAogICAgICAgICJzbnJfZGIiLAog
ICAgICAgICJ0aGRfcGN0IiwKICAgICAgICAiZGMiCiAgICAgIF0sCiAgICAgICJtYW51YWwiOiBb
CiAgICAgICAgInJhdGluZyIsCiAgICAgICAgIm5vdGVzIgogICAgICBdLAogICAgICAicHJlcCI6
IFsKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5
XHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVkZVx1MDVkNlx1MDVkOVx1MDVkZiBcdTA1ZDBc
dTA1ZWEge21pY306IDMuOTAgViwgXHUwNWQ0XHUwNWQyXHUwNWQxXHUwNWRjXHUwNWQ0IDAuNTAg
QSwgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWQ0IFx1MDVkM1x1MDVkNVx1MDVkY1x1MDVl
N1x1MDVlYSwgXHUwNWQ3XHUwNWQ1XHUwNWQ4XHUwNWQ5XHUwNWRkIFx1MDVlMlx1MDVkYyBCQVQr
L0JBVFx1MjIxMi4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIsCiAgICAgICAgICAiY2FibGUi
OiAiY3V0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ1XHUw
NWQzXHUwNWQwIFx1MDVlOVx1MDVkNFx1MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZDRcdTA1ZDdcdTA1
ZWFcdTA1ZDVcdTA1ZGEgXHUwNWRlXHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVkMFx1MDVlYSB7bWlj
fSBcdTA1ZGMtQkIuIiwKICAgICAgICAgICJ3YWl0IjogIm1pY191c2Jfb24iLAogICAgICAgICAg
ImNhYmxlIjogImN1dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1
MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZDBcdTA1ZWEge21pY30gXHUwNWQxXHUwNWRiXHUwNWQxXHUw
NWRjIFVTQiBcdTA1ZGMtQkIuIiwKICAgICAgICAgICJ3YWl0IjogIm1pY191c2Jfb24iLAogICAg
ICAgICAgImNhYmxlIjogInJlZ3VsYXIiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAi
dGV4dCI6ICJcdTA1ZDRcdTA1ZTBcdTA1ZDcgXHUwNWQwXHUwNWVhIHttaWN9IDMwIFx1MDVlMVwi
XHUwNWRlIFx1MDVkZVx1MDVkNVx1MDVkYyBcdTA1ZDRcdTA1ZThcdTA1ZGVcdTA1ZTdcdTA1ZDVc
dTA1ZGMgXHUwNWU5XHUwNWRjIEJCLCBcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWQ0XHUwNWRlXHUw
NWQ5XHUwNWU3XHUwNWU4XHUwNWQ1XHUwNWU0XHUwNWQ1XHUwNWRmIFx1MDVlNFx1MDVkNVx1MDVl
MFx1MDVkNCBcdTA1ZGNcdTA1ZThcdTA1ZGVcdTA1ZTdcdTA1ZDVcdTA1ZGMuIFx1MDVlMlx1MDVk
NVx1MDVlNlx1MDVkZVx1MDVlYSBCQiBcdTA1ZTJcdTA1ZGMgNTAlLCBcdTA1ZDVcdTA1ZDBcdTA1
ZGMgXHUwNWVhXHUwNWU5XHUwNWUwXHUwNWQ0IFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNCBcdTA1
ZTJcdTA1ZDMgXHUwNWUxXHUwNWQ1XHUwNWUzIFx1MDVkNFx1MDVkMVx1MDVkM1x1MDVkOVx1MDVl
N1x1MDVkNC4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAg
ICAgICJlYWNoIjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkMFx1MDVkYyBc
dTA1ZWFcdTA1ZDZcdTA1ZDlcdTA1ZDYgXHUwNWQwXHUwNWVhIHttaWN9IFx1MDVkNVx1MDVkMFx1
MDVlYSBCQi4gXHUwNWRjXHUwNWQ3XHUwNWU1IFwiXHUwNWQ0XHUwNWQxXHUwNWQwXCIuIiwKICAg
ICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfQogICAgICBdLAogICAgICAiZmluaXNoIjog
W10KICAgIH0sCiAgICB7CiAgICAgICJpZCI6ICJtMDMtbWF4LWxldmVsIiwKICAgICAgInN0YWdl
IjogMiwKICAgICAgInRpdGxlIjogIlx1MDVlOFx1MDVkZVx1MDVkNCBcdTA1ZGVcdTA1ZTdcdTA1
ZTFcdTA1ZDlcdTA1ZGVcdTA1ZGNcdTA1ZDlcdTA1ZWEgXHUwNWRjXHUwNWU0XHUwNWUwXHUwNWQ5
IFx1MDVlMlx1MDVkOVx1MDVkNVx1MDVkNVx1MDVlYSIsCiAgICAgICJ3aHkiOiAiXHUwNWRiXHUw
NWRlXHUwNWQ0IFx1MDVlN1x1MDVlOFx1MDVkNVx1MDVkMSBcdTA1ZDVcdTA1ZDdcdTA1ZDZcdTA1
ZTcgXHUwNWQwXHUwNWU0XHUwNWU5XHUwNWU4IFx1MDVkY1x1MDVkNFx1MDVlOVx1MDVkZVx1MDVk
OVx1MDVlMiBcdTA1ZGNcdTA1ZGVcdTA1ZDlcdTA1ZTdcdTA1ZThcdTA1ZDVcdTA1ZTRcdTA1ZDVc
dTA1ZGYgXHUwNWQxXHUwNWQ0XHUwNWQyXHUwNWQxXHUwNWU4IDAgXHUwNWRjXHUwNWU0XHUwNWUw
XHUwNWQ5IFx1MDVlOVx1MDVkNFx1MDVkNVx1MDVkMCBcdTA1ZGVcdTA1ZWFcdTA1ZTJcdTA1ZDVc
dTA1ZDVcdTA1ZWEuIFx1MDVlN1x1MDVkNVx1MDVkMVx1MDVlMiBcdTA1ZDBcdTA1ZWEgXHUwNWQ0
XHUwNWRlXHUwNWU4XHUwNWQ3XHUwNWU3IFx1MDVkNFx1MDVkZVx1MDVkOVx1MDVlMFx1MDVkOVx1
MDVkZVx1MDVkY1x1MDVkOSBcdTA1ZGVcdTA1ZDRcdTA1ZTRcdTA1ZDQuIiwKICAgICAgIm1vZGUi
OiAidXNiIiwKICAgICAgInJlY29yZCI6IHRydWUsCiAgICAgICJzZXR0bGVfcyI6IDIsCiAgICAg
ICJnZWFyIjogWwogICAgICAgICJcdTA1ZThcdTA1ZGVcdTA1ZTdcdTA1ZDVcdTA1ZGMgXHUwNWU5
XHUwNWRjIEJCIiwKICAgICAgICAiXHUwNWUxXHUwNWU4XHUwNWQyXHUwNWRjIgogICAgICBdLAog
ICAgICAic2V0dXAiOiBbCiAgICAgICAgInttaWN9IFx1MDVkMS1VU0IsIGdhaW4gMCwgXHUwNWQ0
XHUwNWU4XHUwNWRlXHUwNWU3XHUwNWQ1XHUwNWRjIFx1MDVlOVx1MDVkYyBCQiBcdTA1ZDFcdTA1
ZTJcdTA1ZDVcdTA1ZTZcdTA1ZGVcdTA1ZDQgXHUwNWU3XHUwNWQxXHUwNWQ1XHUwNWUyXHUwNWQ0
LiIKICAgICAgXSwKICAgICAgInBhcmFtcyI6IHsKICAgICAgICAibGluayI6ICJ1c2IiLAogICAg
ICAgICJzcmMiOiAibWljIiwKICAgICAgICAicmF0ZSI6IDE2MDAwLAogICAgICAgICJjb2RlYyI6
ICJwY20xNiIsCiAgICAgICAgImdhaW4iOiAwLAogICAgICAgICJyYWRpbyI6IDAKICAgICAgfSwK
ICAgICAgInN3ZWVwIjogbnVsbCwKICAgICAgIm1hbnVhbF9zd2VlcCI6IHsKICAgICAgICAiZmll
bGQiOiAiZGlzdGFuY2VfbSIsCiAgICAgICAgInZhbHVlcyI6IFsKICAgICAgICAgIDAuNSwKICAg
ICAgICAgIDAuMiwKICAgICAgICAgIDAuMSwKICAgICAgICAgIDAuMDUKICAgICAgICBdCiAgICAg
IH0sCiAgICAgICJzdGVwX3MiOiA2LAogICAgICAic2lnbmFsIjogInRvbmUxayIsCiAgICAgICJt
ZXRyaWNzIjogWwogICAgICAgICJsZXZlbF9kYmZzIiwKICAgICAgICAicGVha19kYmZzIiwKICAg
ICAgICAiY2xpcCIsCiAgICAgICAgInRoZF9wY3QiCiAgICAgIF0sCiAgICAgICJtYW51YWwiOiBb
CiAgICAgICAgImRpc3RhbmNlX20iLAogICAgICAgICJub3RlcyIKICAgICAgXSwKICAgICAgInBy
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
ICAgInRleHQiOiAiXHUwNWUyXHUwNWQ1XHUwNWU2XHUwNWRlXHUwNWVhIEJCIFx1MDVlMlx1MDVk
YyA4MCUsIFx1MDVkNVx1MDVkMFx1MDVkYyBcdTA1ZWFcdTA1ZTlcdTA1ZTBcdTA1ZDQgXHUwNWQw
XHUwNWQ1XHUwNWVhXHUwNWQ0IFx1MDVlMlx1MDVkMyBcdTA1ZTFcdTA1ZDVcdTA1ZTMgXHUwNWQ0
XHUwNWQxXHUwNWQzXHUwNWQ5XHUwNWU3XHUwNWQ0LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0
IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImVhY2giOiBbCiAgICAgICAgewogICAgICAgICAg
InRleHQiOiAiXHUwNWQ0XHUwNWUwXHUwNWQ3IFx1MDVkMFx1MDVlYSBcdTA1ZDdcdTA1ZDVcdTA1
ZTggXHUwNWQ0XHUwNWRlXHUwNWQ5XHUwNWU3XHUwNWU4XHUwNWQ1XHUwNWU0XHUwNWQ1XHUwNWRm
IFx1MDVlOVx1MDVkYyB7bWljfSB7dmFsdWV9IFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZGVcdTA1
ZDRcdTA1ZThcdTA1ZGVcdTA1ZTdcdTA1ZDVcdTA1ZGMgXHUwNWU5XHUwNWRjIEJCLCBcdTA1ZTRc
dTA1ZDVcdTA1ZTBcdTA1ZDQgXHUwNWQwXHUwNWRjXHUwNWQ5XHUwNWQ1LiBcdTA1ZGVcdTA1ZDNc
dTA1ZDVcdTA1ZDMgXHUwNWQxXHUwNWUxXHUwNWU4XHUwNWQyXHUwNWRjLiIsCiAgICAgICAgICAi
d2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImZpbmlzaCI6IFtdCiAgICB9
LAogICAgewogICAgICAiaWQiOiAibTA0LWZyZXEtcmVzcG9uc2UiLAogICAgICAic3RhZ2UiOiAy
LAogICAgICAidGl0bGUiOiAiXHUwNWVhXHUwNWQyXHUwNWQ1XHUwNWQxXHUwNWVhIFx1MDVlYVx1
MDVkM1x1MDVlOCAoMTAwIEh6IFx1MDVlMlx1MDVkMyA4IGtIeikiLAogICAgICAid2h5IjogIlx1
MDVkMFx1MDVkOVx1MDVkYSBcdTA1ZDRcdTA1ZGVcdTA1ZDlcdTA1ZTdcdTA1ZThcdTA1ZDVcdTA1
ZTRcdTA1ZDVcdTA1ZGYgXHUwNWQ1XHUwNWQ0XHUwNWRlXHUwNWUxXHUwNWUwXHUwNWRmIFx1MDVk
ZVx1MDVlMlx1MDVlNlx1MDVkMVx1MDVkOVx1MDVkZCBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWU2
XHUwNWRjXHUwNWQ5XHUwNWRjLiBcdTA1ZDRcdTA1ZTlcdTA1ZDVcdTA1ZDVcdTA1ZDBcdTA1ZWFc
dTA1ZDkgXHUwNWQxXHUwNWQ5XHUwNWRmIFx1MDVkY1x1MDVkNVx1MDVkN1x1MDVkNVx1MDVlYSBc
dTA1ZDVcdTA1ZDRcdTA1ZDJcdTA1ZDNcdTA1ZThcdTA1ZDVcdTA1ZWEgKFx1MDVkMFx1MDVkNVx1
MDVlYVx1MDVkNSBcdTA1ZThcdTA1ZGVcdTA1ZTdcdTA1ZDVcdTA1ZGMpLCBcdTA1ZGNcdTA1ZDAg
XHUwNWRlXHUwNWQzXHUwNWQ5XHUwNWQzXHUwNWQ0IFx1MDVkZVx1MDVkNVx1MDVkN1x1MDVkY1x1
MDVkOFx1MDVlYS4iLAogICAgICAibW9kZSI6ICJ1c2IiLAogICAgICAicmVjb3JkIjogdHJ1ZSwK
ICAgICAgInNldHRsZV9zIjogMiwKICAgICAgImdlYXIiOiBbCiAgICAgICAgIlx1MDVlOFx1MDVk
ZVx1MDVlN1x1MDVkNVx1MDVkYyBcdTA1ZTlcdTA1ZGMgQkIiLAogICAgICAgICJcdTA1ZTFcdTA1
ZThcdTA1ZDJcdTA1ZGMiCiAgICAgIF0sCiAgICAgICJzZXR1cCI6IFsKICAgICAgICAie21pY30g
XHUwNWQxLVVTQiwgXHUwNWU3XHUwNWU2XHUwNWQxIDQ0MTAwLCAzMCBcdTA1ZTFcIlx1MDVkZSBc
dTA1ZGVcdTA1ZDRcdTA1ZThcdTA1ZGVcdTA1ZTdcdTA1ZDVcdTA1ZGMgXHUwNWU5XHUwNWRjIEJC
LiIKICAgICAgXSwKICAgICAgInBhcmFtcyI6IHsKICAgICAgICAibGluayI6ICJ1c2IiLAogICAg
ICAgICJzcmMiOiAibWljIiwKICAgICAgICAicmF0ZSI6IDQ0MTAwLAogICAgICAgICJjb2RlYyI6
ICJwY20xNiIsCiAgICAgICAgImdhaW4iOiAxMiwKICAgICAgICAicmFkaW8iOiAwCiAgICAgIH0s
CiAgICAgICJzd2VlcCI6IG51bGwsCiAgICAgICJzdGVwX3MiOiA4LAogICAgICAic2lnbmFsIjog
InN3ZWVwIiwKICAgICAgIm1ldHJpY3MiOiBbCiAgICAgICAgImZyIiwKICAgICAgICAibGV2ZWxf
ZGJmcyIKICAgICAgXSwKICAgICAgIm1hbnVhbCI6IFsKICAgICAgICAibm90ZXMiCiAgICAgIF0s
CiAgICAgICJwcmVwIjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVk
M1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUwNWRlXHUwNWQ2XHUwNWQ5
XHUwNWRmIFx1MDVkMFx1MDVlYSB7bWljfTogMy45MCBWLCBcdTA1ZDRcdTA1ZDJcdTA1ZDFcdTA1
ZGNcdTA1ZDQgMC41MCBBLCBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZDQgXHUwNWQzXHUw
NWQ1XHUwNWRjXHUwNWU3XHUwNWVhLCBcdTA1ZDdcdTA1ZDVcdTA1ZDhcdTA1ZDlcdTA1ZGQgXHUw
NWUyXHUwNWRjIEJBVCsvQkFUXHUyMjEyLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IiwKICAg
ICAgICAgICJjYWJsZSI6ICJjdXQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4
dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWRiXHUwNWQxXHUwNWRjIFx1
MDVkNFx1MDVkN1x1MDVlYVx1MDVkNVx1MDVkYSBcdTA1ZGVcdTA1ZDdcdTA1ZDFcdTA1ZTggXHUw
NWQwXHUwNWVhIHttaWN9IFx1MDVkYy1CQi4iLAogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9v
biIsCiAgICAgICAgICAiY2FibGUiOiAiY3V0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAg
ICAgInRleHQiOiAiXHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVkMFx1MDVlYSB7bWljfSBcdTA1ZDFc
dTA1ZGJcdTA1ZDFcdTA1ZGMgVVNCIFx1MDVkYy1CQi4iLAogICAgICAgICAgIndhaXQiOiAibWlj
X3VzYl9vbiIsCiAgICAgICAgICAiY2FibGUiOiAicmVndWxhciIKICAgICAgICB9LAogICAgICAg
IHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVlMFx1MDVkNyBcdTA1ZDBcdTA1ZWEge21p
Y30gMzAgXHUwNWUxXCJcdTA1ZGUgXHUwNWRlXHUwNWQ1XHUwNWRjIFx1MDVkNFx1MDVlOFx1MDVk
ZVx1MDVlN1x1MDVkNVx1MDVkYyBcdTA1ZTlcdTA1ZGMgQkIsIFx1MDVkN1x1MDVkNVx1MDVlOCBc
dTA1ZDRcdTA1ZGVcdTA1ZDlcdTA1ZTdcdTA1ZThcdTA1ZDVcdTA1ZTRcdTA1ZDVcdTA1ZGYgXHUw
NWU0XHUwNWQ1XHUwNWUwXHUwNWQ0IFx1MDVkY1x1MDVlOFx1MDVkZVx1MDVlN1x1MDVkNVx1MDVk
Yy4gXHUwNWUyXHUwNWQ1XHUwNWU2XHUwNWRlXHUwNWVhIEJCIFx1MDVlMlx1MDVkYyA1MCUsIFx1
MDVkNVx1MDVkMFx1MDVkYyBcdTA1ZWFcdTA1ZTlcdTA1ZTBcdTA1ZDQgXHUwNWQwXHUwNWQ1XHUw
NWVhXHUwNWQ0IFx1MDVlMlx1MDVkMyBcdTA1ZTFcdTA1ZDVcdTA1ZTMgXHUwNWQ0XHUwNWQxXHUw
NWQzXHUwNWQ5XHUwNWU3XHUwNWQ0LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAg
IH0KICAgICAgXSwKICAgICAgImVhY2giOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAi
XHUwNWQwXHUwNWRjIFx1MDVlYVx1MDVkNlx1MDVkOVx1MDVkNiBcdTA1ZDNcdTA1ZDFcdTA1ZTgu
IFx1MDVkY1x1MDVkN1x1MDVlNSBcIlx1MDVkNFx1MDVkMVx1MDVkMFwiLiIsCiAgICAgICAgICAi
d2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImZpbmlzaCI6IFtdCiAgICB9
LAogICAgewogICAgICAiaWQiOiAibTA1LW1pYy1vcmllbnRhdGlvbiIsCiAgICAgICJzdGFnZSI6
IDIsCiAgICAgICJ0aXRsZSI6ICJcdTA1ZGJcdTA1ZDlcdTA1ZDVcdTA1ZDVcdTA1ZGYgXHUwNWQ0
XHUwNWRlXHUwNWQ5XHUwNWU3XHUwNWU4XHUwNWQ1XHUwNWU0XHUwNWQ1XHUwNWRmIFx1MDVkZVx1
MDVkNVx1MDVkYyBcdTA1ZDRcdTA1ZGVcdTA1ZTdcdTA1ZDVcdTA1ZTgiLAogICAgICAid2h5Ijog
Ilx1MDVkNFx1MDVkZVx1MDVkOVx1MDVlN1x1MDVlOFx1MDVkNVx1MDVlNFx1MDVkNVx1MDVkZiBc
dTA1ZDRcdTA1ZDVcdTA1ZDAgXHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVkMVx1MDVlNlx1MDVkMyBc
dTA1ZDBcdTA1ZDdcdTA1ZDMgXHUwNWU5XHUwNWRjIFx1MDVkNFx1MDVkY1x1MDVkNVx1MDVkNy4g
XHUwNWRlXHUwNWQ1XHUwNWQzXHUwNWQzIFx1MDVkYlx1MDVkZVx1MDVkNCBcdTA1ZThcdTA1ZGVc
dTA1ZDQgXHUwNWQ1XHUwNWQyXHUwNWQ1XHUwNWQ1XHUwNWRmIFx1MDVkMFx1MDVkNVx1MDVkMVx1
MDVkM1x1MDVkOVx1MDVkZCBcdTA1ZGJcdTA1ZTlcdTA1ZDRcdTA1ZDVcdTA1ZDAgXHUwNWU0XHUw
NWQ1XHUwNWUwXHUwNWQ0IFx1MDVkNFx1MDVlNlx1MDVkOVx1MDVkM1x1MDVkNCBcdTA1ZDBcdTA1
ZDUgXHUwNWQwXHUwNWQ3XHUwNWQ1XHUwNWU4XHUwNWQ0LCBcdTA1ZGJcdTA1ZGVcdTA1ZDUgXHUw
NWQxXHUwNWRiXHUwNWQ5XHUwNWUxLiIsCiAgICAgICJtb2RlIjogInVzYiIsCiAgICAgICJyZWNv
cmQiOiB0cnVlLAogICAgICAic2V0dGxlX3MiOiAyLAogICAgICAiZ2VhciI6IFsKICAgICAgICAi
XHUwNWU4XHUwNWRlXHUwNWU3XHUwNWQ1XHUwNWRjIFx1MDVlOVx1MDVkYyBCQiIsCiAgICAgICAg
Ilx1MDVlMVx1MDVlOFx1MDVkMlx1MDVkYyIKICAgICAgXSwKICAgICAgInNldHVwIjogWwogICAg
ICAgICJ7bWljfSBcdTA1ZDEtVVNCLCA1MCBcdTA1ZTFcIlx1MDVkZSBcdTA1ZGVcdTA1ZDRcdTA1
ZThcdTA1ZGVcdTA1ZTdcdTA1ZDVcdTA1ZGMgXHUwNWU5XHUwNWRjIEJCLiIKICAgICAgXSwKICAg
ICAgInBhcmFtcyI6IHsKICAgICAgICAibGluayI6ICJ1c2IiLAogICAgICAgICJzcmMiOiAibWlj
IiwKICAgICAgICAicmF0ZSI6IDE2MDAwLAogICAgICAgICJjb2RlYyI6ICJwY20xNiIsCiAgICAg
ICAgImdhaW4iOiAxMiwKICAgICAgICAicmFkaW8iOiAwCiAgICAgIH0sCiAgICAgICJzd2VlcCI6
IG51bGwsCiAgICAgICJtYW51YWxfc3dlZXAiOiB7CiAgICAgICAgImZpZWxkIjogIm5vdGVzIiwK
ICAgICAgICAidmFsdWVzIjogWwogICAgICAgICAgIjBcdTAwYjAiLAogICAgICAgICAgIjkwXHUw
MGIwIiwKICAgICAgICAgICIxODBcdTAwYjAiCiAgICAgICAgXQogICAgICB9LAogICAgICAic3Rl
cF9zIjogOCwKICAgICAgInNpZ25hbCI6ICJzd2VlcCIsCiAgICAgICJtZXRyaWNzIjogWwogICAg
ICAgICJsZXZlbF9kYmZzIiwKICAgICAgICAiZnIiLAogICAgICAgICJzbnJfZGIiCiAgICAgIF0s
CiAgICAgICJtYW51YWwiOiBbCiAgICAgICAgIm5vdGVzIgogICAgICBdLAogICAgICAicHJlcCI6
IFsKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5
XHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVkZVx1MDVkNlx1MDVkOVx1MDVkZiBcdTA1ZDBc
dTA1ZWEge21pY306IDMuOTAgViwgXHUwNWQ0XHUwNWQyXHUwNWQxXHUwNWRjXHUwNWQ0IDAuNTAg
QSwgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWQ0IFx1MDVkM1x1MDVkNVx1MDVkY1x1MDVl
N1x1MDVlYSwgXHUwNWQ3XHUwNWQ1XHUwNWQ4XHUwNWQ5XHUwNWRkIFx1MDVlMlx1MDVkYyBCQVQr
L0JBVFx1MjIxMi4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIsCiAgICAgICAgICAiY2FibGUi
OiAiY3V0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ1XHUw
NWQzXHUwNWQwIFx1MDVlOVx1MDVkNFx1MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZDRcdTA1ZDdcdTA1
ZWFcdTA1ZDVcdTA1ZGEgXHUwNWRlXHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVkMFx1MDVlYSB7bWlj
fSBcdTA1ZGMtQkIuIiwKICAgICAgICAgICJ3YWl0IjogIm1pY191c2Jfb24iLAogICAgICAgICAg
ImNhYmxlIjogImN1dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1
MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZDBcdTA1ZWEge21pY30gXHUwNWQxXHUwNWRiXHUwNWQxXHUw
NWRjIFVTQiBcdTA1ZGMtQkIuIiwKICAgICAgICAgICJ3YWl0IjogIm1pY191c2Jfb24iLAogICAg
ICAgICAgImNhYmxlIjogInJlZ3VsYXIiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAi
dGV4dCI6ICJcdTA1ZDRcdTA1ZTBcdTA1ZDcgXHUwNWQwXHUwNWVhIHttaWN9IDUwIFx1MDVlMVwi
XHUwNWRlIFx1MDVkZVx1MDVkNVx1MDVkYyBcdTA1ZDRcdTA1ZThcdTA1ZGVcdTA1ZTdcdTA1ZDVc
dTA1ZGMgXHUwNWU5XHUwNWRjIEJCLCBcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWQ0XHUwNWRlXHUw
NWQ5XHUwNWU3XHUwNWU4XHUwNWQ1XHUwNWU0XHUwNWQ1XHUwNWRmIFx1MDVlNFx1MDVkNVx1MDVl
MFx1MDVkNCBcdTA1ZGNcdTA1ZThcdTA1ZGVcdTA1ZTdcdTA1ZDVcdTA1ZGMuIFx1MDVlMlx1MDVk
NVx1MDVlNlx1MDVkZVx1MDVlYSBCQiBcdTA1ZTJcdTA1ZGMgNTAlLCBcdTA1ZDVcdTA1ZDBcdTA1
ZGMgXHUwNWVhXHUwNWU5XHUwNWUwXHUwNWQ0IFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNCBcdTA1
ZTJcdTA1ZDMgXHUwNWUxXHUwNWQ1XHUwNWUzIFx1MDVkNFx1MDVkMVx1MDVkM1x1MDVkOVx1MDVl
N1x1MDVkNC4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAg
ICAgICJlYWNoIjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVlMVx1MDVkNVx1
MDVkMVx1MDVkMSBcdTA1ZDBcdTA1ZWEge21pY30gXHUwNWQxXHUwNWRlXHUwNWU3XHUwNWQ1XHUw
NWRkIFx1MDVkYy17dmFsdWV9OiAwXHUwMGIwID0gXHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVkNFx1
MDVkZVx1MDVkOVx1MDVlN1x1MDVlOFx1MDVkNVx1MDVlNFx1MDVkNVx1MDVkZiBcdTA1ZGVcdTA1
ZDVcdTA1ZGMgXHUwNWQ0XHUwNWU4XHUwNWRlXHUwNWU3XHUwNWQ1XHUwNWRjLCA5MFx1MDBiMCA9
IFx1MDVkNFx1MDVlNlx1MDVkMywgMTgwXHUwMGIwID0gXHUwNWQ0XHUwNWQyXHUwNWQxIFx1MDVk
Y1x1MDVlOFx1MDVkZVx1MDVlN1x1MDVkNVx1MDVkYy4iLAogICAgICAgICAgIndhaXQiOiAibmV4
dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJmaW5pc2giOiBbXQogICAgfSwKICAgIHsKICAg
ICAgImlkIjogIm0wNi1zcGVlY2gtMW0iLAogICAgICAic3RhZ2UiOiAyLAogICAgICAidGl0bGUi
OiAiXHUwNWQzXHUwNWQ5XHUwNWQxXHUwNWQ1XHUwNWU4IFx1MDVkZVx1MDVkZVx1MDVkOFx1MDVl
ODogXHUwNWQ0XHUwNWQwXHUwNWQ2XHUwNWUwXHUwNWQ0IiwKICAgICAgIndoeSI6ICJcdTA1ZTZc
dTA1ZDlcdTA1ZDVcdTA1ZGYgXHUwNWQwXHUwNWQ1XHUwNWQ2XHUwNWRmIFx1MDVkY1x1MDVkM1x1
MDVkOVx1MDVkMVx1MDVkNVx1MDVlOCBcdTA1ZDBcdTA1ZGVcdTA1ZDlcdTA1ZWFcdTA1ZDkgXHUw
NWQxXHUwNWRlXHUwNWU4XHUwNWQ3XHUwNWU3IFx1MDVlOVx1MDVkOVx1MDVkZVx1MDVkNVx1MDVl
OSBcdTA1ZThcdTA1ZDJcdTA1ZDlcdTA1ZGMuIFx1MDVkNFx1MDVkZVx1MDVlMVx1MDVlNFx1MDVl
OFx1MDVkOVx1MDVkZCBcdTA1ZGNcdTA1ZDAgXHUwNWVhXHUwNWQ1XHUwNWU0XHUwNWUxXHUwNWQ5
XHUwNWRkIFx1MDVkNFx1MDVkYlx1MDVkNVx1MDVkYy4iLAogICAgICAibW9kZSI6ICJ1c2IiLAog
ICAgICAicmVjb3JkIjogdHJ1ZSwKICAgICAgInNldHRsZV9zIjogMiwKICAgICAgImdlYXIiOiBb
CiAgICAgICAgIlx1MDVlMVx1MDVlOFx1MDVkMlx1MDVkYyBcdTA1ZDBcdTA1ZDUgXHUwNWUxXHUw
NWU4XHUwNWQ4IFx1MDVkZVx1MDVkM1x1MDVkOVx1MDVkM1x1MDVkNCIKICAgICAgXSwKICAgICAg
InNldHVwIjogWwogICAgICAgICJ7bWljfSBcdTA1ZDEtVVNCLCBcdTA1ZDBcdTA1ZWFcdTA1ZDQg
XHUwNWRlXHUwNWQzXHUwNWQxXHUwNWU4IFx1MDVkZVx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZDBc
dTA1ZDdcdTA1ZDMuIgogICAgICBdLAogICAgICAicGFyYW1zIjogewogICAgICAgICJsaW5rIjog
InVzYiIsCiAgICAgICAgInNyYyI6ICJtaWMiLAogICAgICAgICJyYXRlIjogMTYwMDAsCiAgICAg
ICAgImNvZGVjIjogInBjbTE2IiwKICAgICAgICAiZ2FpbiI6IDEyLAogICAgICAgICJyYWRpbyI6
IDAKICAgICAgfSwKICAgICAgInN3ZWVwIjogbnVsbCwKICAgICAgInN0ZXBfcyI6IDE1LAogICAg
ICAic2lnbmFsIjogInNwZWVjaCIsCiAgICAgICJtZXRyaWNzIjogWwogICAgICAgICJsZXZlbF9k
YmZzIiwKICAgICAgICAicGVha19kYmZzIiwKICAgICAgICAiZmxvb3JfZGJmcyIsCiAgICAgICAg
ImNsaXAiCiAgICAgIF0sCiAgICAgICJtYW51YWwiOiBbCiAgICAgICAgImRpc3RhbmNlX20iLAog
ICAgICAgICJyYXRpbmciLAogICAgICAgICJub3RlcyIKICAgICAgXSwKICAgICAgInByZXAiOiBb
CiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ1XHUwNWQzXHUwNWQwIFx1MDVlOVx1
MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZGVcdTA1ZDZcdTA1ZDlcdTA1ZGYgXHUwNWQwXHUw
NWVhIHttaWN9OiAzLjkwIFYsIFx1MDVkNFx1MDVkMlx1MDVkMVx1MDVkY1x1MDVkNCAwLjUwIEEs
IFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVkNCBcdTA1ZDNcdTA1ZDVcdTA1ZGNcdTA1ZTdc
dTA1ZWEsIFx1MDVkN1x1MDVkNVx1MDVkOFx1MDVkOVx1MDVkZCBcdTA1ZTJcdTA1ZGMgQkFUKy9C
QVRcdTIyMTIuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiLAogICAgICAgICAgImNhYmxlIjog
ImN1dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVk
M1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWQ0XHUwNWQ3XHUwNWVh
XHUwNWQ1XHUwNWRhIFx1MDVkZVx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZDBcdTA1ZWEge21pY30g
XHUwNWRjLUJCLiIsCiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29uIiwKICAgICAgICAgICJj
YWJsZSI6ICJjdXQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1
ZDdcdTA1ZDFcdTA1ZTggXHUwNWQwXHUwNWVhIHttaWN9IFx1MDVkMVx1MDVkYlx1MDVkMVx1MDVk
YyBVU0IgXHUwNWRjLUJCLiIsCiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29uIiwKICAgICAg
ICAgICJjYWJsZSI6ICJyZWd1bGFyIgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRl
eHQiOiAiXHUwNWQ0XHUwNWUwXHUwNWQ3IFx1MDVkMFx1MDVlYSB7bWljfSBcdTA1ZTJcdTA1ZGMg
XHUwNWUxXHUwNWU0XHUwNWQ1XHUwNWQyIFx1MDVkMFx1MDVkNSBcdTA1ZGVcdTA1ZDJcdTA1ZDFc
dTA1ZWEgXHUwNWRlXHUwNWU3XHUwNWQ1XHUwNWU0XHUwNWRjXHUwNWVhLCBcdTA1ZDdcdTA1ZDVc
dTA1ZTggXHUwNWQ0XHUwNWRlXHUwNWQ5XHUwNWU3XHUwNWU4XHUwNWQ1XHUwNWU0XHUwNWQ1XHUw
NWRmIFx1MDVkYlx1MDVkY1x1MDVlNFx1MDVkOSBcdTA1ZGVcdTA1ZTJcdTA1ZGNcdTA1ZDQuIiwK
ICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfQogICAgICBdLAogICAgICAiZWFjaCI6
IFsKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZTlcdTA1ZDEgMSBcdTA1ZGVcdTA1
ZDhcdTA1ZTggXHUwNWRlLXttaWN9LCBcdTA1ZTRcdTA1ZTBcdTA1ZDlcdTA1ZGQgXHUwNWQwXHUw
NWRjXHUwNWQ5XHUwNWQ1LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAg
ICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRiXHUwNWU5XHUwNWQ0XHUwNWQ0XHUwNWU3
XHUwNWRjXHUwNWQ4XHUwNWQ0IFx1MDVkZVx1MDVlYVx1MDVkN1x1MDVkOVx1MDVkY1x1MDVkNCwg
XHUwNWU3XHUwNWU4XHUwNWQwIFx1MDVkMVx1MDVlN1x1MDVkNVx1MDVkYyBcdTA1ZThcdTA1ZDJc
dTA1ZDlcdTA1ZGMgXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVkZVx1MDVlMVx1MDVlNFx1MDVlOFx1
MDVkOVx1MDVkZCAxIFx1MDVlMlx1MDVkMyAyMC4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIK
ICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkMFx1MDVkN1x1MDVl
OFx1MDVkOSBcdTA1ZDRcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDhcdTA1ZDQgXHUwNWQ0XHUwNWQw
XHUwNWQ2XHUwNWRmIFx1MDVkY1x1MDVkNCBcdTA1ZDVcdTA1ZWFcdTA1ZGYgXHUwNWU2XHUwNWQ5
XHUwNWQ1XHUwNWRmIDEgXHUwNWUyXHUwNWQzIDUgKDUgPSBcdTA1ZGJcdTA1ZGVcdTA1ZDUgXHUw
NWRjXHUwNWU5XHUwNWRlXHUwNWQ1XHUwNWUyIFx1MDVkMVx1MDVkN1x1MDVkM1x1MDVlOCkuIiwK
ICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfQogICAgICBdLAogICAgICAiZmluaXNo
IjogW10KICAgIH0sCiAgICB7CiAgICAgICJpZCI6ICJtMDctcmFkaW8tbm9pc2UtdHhwd3IiLAog
ICAgICAic3RhZ2UiOiAyLAogICAgICAidGl0bGUiOiAiXHUwNWU4XHUwNWUyXHUwNWU5IFx1MDVl
OFx1MDVkM1x1MDVkOVx1MDVkNSBcdTA1ZTlcdTA1ZTBcdTA1ZGJcdTA1ZTBcdTA1ZTEgXHUwNWRj
XHUwNWRlXHUwNWQ5XHUwNWU3XHUwNWU4XHUwNWQ1XHUwNWU0XHUwNWQ1XHUwNWRmICh0eHB3ciki
LAogICAgICAid2h5IjogIlx1MDVlNFx1MDVlOFx1MDVlNlx1MDVkOSBcdTA1ZDRcdTA1ZTlcdTA1
ZDlcdTA1ZDNcdTA1ZDVcdTA1ZTggXHUwNWQ5XHUwNWRiXHUwNWQ1XHUwNWRjXHUwNWQ5XHUwNWRk
IFx1MDVkY1x1MDVkNFx1MDVkOVx1MDVkYlx1MDVlMFx1MDVlMSBcdTA1ZGNcdTA1ZDBcdTA1ZDVc
dTA1ZDNcdTA1ZDlcdTA1ZDUgXHUwNWRiXHUwNWQ2XHUwNWRlXHUwNWQ2XHUwNWQ1XHUwNWRkLiBc
dTA1ZDFcdTA1ZDVcdTA1ZDNcdTA1ZTcgXHUwNWQwXHUwNWRkIFx1MDVlOFx1MDVlNlx1MDVlNFx1
MDVlYSBcdTA1ZDRcdTA1ZThcdTA1ZTJcdTA1ZTkgXHUwNWUyXHUwNWQ1XHUwNWRjXHUwNWQ0IFx1
MDVlMlx1MDVkZCBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUwNWQ0XHUwNWU5XHUwNWQ5XHUw
NWQzXHUwNWQ1XHUwNWU4LCBcdTA1ZDVcdTA1ZTdcdTA1ZDVcdTA1ZDFcdTA1ZTIgXHUwNWQwXHUw
NWRkIFx1MDVlNlx1MDVlOFx1MDVkOVx1MDVkYSBcdTA1ZTFcdTA1ZDlcdTA1ZTBcdTA1ZDVcdTA1
ZGYgXHUwNWQwXHUwNWQ1IFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZTBcdTA1ZGVcdTA1
ZDVcdTA1ZGEuIiwKICAgICAgIm1vZGUiOiAicG93ZXIiLAogICAgICAicmVjb3JkIjogdHJ1ZSwK
ICAgICAgInNldHRsZV9zIjogNSwKICAgICAgImdlYXIiOiBbCiAgICAgICAgIlx1MDVlMVx1MDVl
NFx1MDVlNyIsCiAgICAgICAgIlx1MDVlMVx1MDVlNFx1MDVkNVx1MDVkMiBcdTA1ZDBcdTA1ZDUg
XHUwNWRlXHUwNWQyXHUwNWQxXHUwNWVhIgogICAgICBdLAogICAgICAic2V0dXAiOiBbCiAgICAg
ICAgInttaWN9IFx1MDVlMlx1MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcsIHtkb25nbGV9
IFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZDBcdTA1ZDdcdTA1ZDMsIFx1MDVkN1x1MDVkM1x1MDVl
OCBcdTA1ZTlcdTA1ZTdcdTA1ZDguIgogICAgICBdLAogICAgICAicGFyYW1zIjogewogICAgICAg
ICJsaW5rIjogImVzcG5vdyIsCiAgICAgICAgInNyYyI6ICJtaWMiLAogICAgICAgICJyYXRlIjog
MTYwMDAsCiAgICAgICAgImNvZGVjIjogInBjbTE2IiwKICAgICAgICAiZnJhbWVfbXMiOiAyMCwK
ICAgICAgICAiZ2FpbiI6IDI0CiAgICAgIH0sCiAgICAgICJzd2VlcCI6IHsKICAgICAgICAia2V5
IjogInR4cHdyIiwKICAgICAgICAidmFsdWVzIjogWwogICAgICAgICAgMiwKICAgICAgICAgIDgs
CiAgICAgICAgICAxNCwKICAgICAgICAgIDIwCiAgICAgICAgXQogICAgICB9LAogICAgICAic3Rl
cF9zIjogMTAsCiAgICAgICJzaWduYWwiOiAic2lsZW5jZSIsCiAgICAgICJtZXRyaWNzIjogWwog
ICAgICAgICJmbG9vcl9kYmZzIiwKICAgICAgICAibGV2ZWxfZGJmcyIsCiAgICAgICAgInBlYWtf
ZGJmcyIsCiAgICAgICAgInJzc2lfYXZnIiwKICAgICAgICAibG9zc19wY3QiCiAgICAgIF0sCiAg
ICAgICJtYW51YWwiOiBbCiAgICAgICAgInJhdGluZyIsCiAgICAgICAgIm5vdGVzIgogICAgICBd
LAogICAgICAicHJlcCI6IFsKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGJcdTA1
ZDFcdTA1ZDQgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1
ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBPRkYpLiIsCiAgICAgICAgICAid2FpdCI6ICJu
ZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRiXHUwNWQ1
XHUwNWQ1XHUwNWRmIFx1MDVkMVx1MDVlMVx1MDVlNFx1MDVlNyAzLjkwIFYgXHUwNWQ1XHUwNWQ0
XHUwNWQyXHUwNWQxXHUwNWRjXHUwNWVhIFx1MDVkNlx1MDVlOFx1MDVkZCAwLjUwIEEuIiwKICAg
ICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4
dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVlOVx1
MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKCspIFx1MDVkMFx1MDVkYyBCQVQrIFx1MDVk
MVx1MDVkMlx1MDVkMSB7bWljfS4gXHUwNWQwXHUwNWRkIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVk
OFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIFx1MDVlMlx1MDVkM1x1MDVkOVx1MDVkOVx1MDVk
ZiBcdTA1ZDFcdTA1ZDhcdTA1ZDVcdTA1ZTggXHUwNWRlXHUwNWQxXHUwNWQzXHUwNWQ5XHUwNWU3
XHUwNWQ0IFx1MDVlN1x1MDVkNVx1MDVkM1x1MDVkZVx1MDVlYSwgXHUwNWQ0XHUwNWU5XHUwNWQw
XHUwNWU4IFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNS4iLAogICAgICAgICAgIndhaXQiOiAibmV4
dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkNVx1
MDVkOCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWU5XHUwNWRjIFx1MDVkNFx1MDVlMVx1
MDVlNFx1MDVlNyAoXHUyMjEyKSBcdTA1ZDBcdTA1ZGMgXHUwNWU0XHUwNWQzIEJBVFx1MjIxMiBc
dTA1ZDFcdTA1ZDJcdTA1ZDEge21pY30uIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAg
ICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUw
NWU5XHUwNWQ0XHUwNWRiXHUwNWQxXHUwNWRjIFx1MDVkNFx1MDVkN1x1MDVlYVx1MDVkNVx1MDVk
YSBcdTA1ZGVcdTA1ZDdcdTA1ZDFcdTA1ZTggXHUwNWQwXHUwNWVhIHttaWN9IFx1MDVkYy1CQi4i
LAogICAgICAgICAgIndhaXQiOiAibmV4dCIsCiAgICAgICAgICAiY2FibGUiOiAiY3V0IgogICAg
ICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQwXHUwNWRkIFx1MDVkYlx1
MDVkMVx1MDVkYyBVU0IgXHUwNWRlXHUwNWQ3XHUwNWQ1XHUwNWQxXHUwNWU4IFx1MDVkYy17bWlj
fSwgXHUwNWUwXHUwNWVhXHUwNWU3IFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNS4iLAogICAgICAg
ICAgIndhaXQiOiAibWljX3VzYl9vZmYiLAogICAgICAgICAgImNhYmxlIjogInJlZ3VsYXIiCiAg
ICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZDNcdTA1ZGNc
dTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRc
dTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBPTikuIiwKICAgICAgICAgICJ3YWl0IjogIm1pY191
c2Jfb24iLAogICAgICAgICAgImNhYmxlIjogImN1dCIKICAgICAgICB9LAogICAgICAgIHsKICAg
ICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVkM1x1MDVkY1x1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUw
NWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoT1VU
UFVUIE9OKS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIsCiAgICAgICAgICAiY2FibGUiOiAi
cmVndWxhciIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1
MDVlMFx1MDVkNyBcdTA1ZDBcdTA1ZWEge21pY30gMSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWRl
LXtkb25nbGV9LCBcdTA1ZTlcdTA1ZTBcdTA1ZDlcdTA1ZDRcdTA1ZGQgXHUwNWUyXHUwNWRjIFx1
MDVkNFx1MDVlOVx1MDVkNVx1MDVkY1x1MDVkN1x1MDVkZiwgXHUwNWQxXHUwNWRjXHUwNWQ5IFx1
MDVkN1x1MDVlNFx1MDVlNlx1MDVkOVx1MDVkZCBcdTA1ZDFcdTA1ZDlcdTA1ZTBcdTA1ZDlcdTA1
ZDRcdTA1ZGQuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7
CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZTBcdTA1ZDcgXHUwNWQwXHUwNWVhIHttaWN9
IFx1MDVlMlx1MDVkYyBcdTA1ZTFcdTA1ZTRcdTA1ZDVcdTA1ZDIgXHUwNWQwXHUwNWQ1IFx1MDVk
ZVx1MDVkMlx1MDVkMVx1MDVlYSBcdTA1ZGVcdTA1ZTdcdTA1ZDVcdTA1ZTRcdTA1ZGNcdTA1ZWEs
IFx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZDRcdTA1ZGVcdTA1ZDlcdTA1ZTdcdTA1ZThcdTA1ZDVc
dTA1ZTRcdTA1ZDVcdTA1ZGYgXHUwNWRiXHUwNWRjXHUwNWU0XHUwNWQ5IFx1MDVkZVx1MDVlMlx1
MDVkY1x1MDVkNC4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAg
IHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkYlx1MDVkMVx1MDVkNCBcdTA1ZGVcdTA1ZDZcdTA1
ZDJcdTA1ZGYgXHUwNWQ1XHUwNWRlXHUwNWQwXHUwNWQ1XHUwNWQ1XHUwNWU4XHUwNWU4LCBcdTA1
ZDRcdTA1ZTlcdTA1ZWFcdTA1ZTcgXHUwNWQ0XHUwNWVhXHUwNWU4XHUwNWQwXHUwNWQ1XHUwNWVh
IFx1MDVkMS1CQiwgXHUwNWQ1XHUwNWQwXHUwNWRjIFx1MDVlYVx1MDVkM1x1MDVkMVx1MDVlOCBc
dTA1ZDFcdTA1ZDZcdTA1ZGVcdTA1ZGYgXHUwNWQ0XHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQ4XHUw
NWQ0LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAg
ImVhY2giOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWU5XHUwNWRlXHUwNWQ1
XHUwNWU4IFx1MDVlMlx1MDVkYyBcdTA1ZTlcdTA1ZTdcdTA1ZDggXHUwNWQxXHUwNWQ2XHUwNWRl
XHUwNWRmIFx1MDVkNFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkOFx1MDVkNC4gXHUwNWQwXHUwNWQ3
XHUwNWU4XHUwNWQ5XHUwNWQ0IFx1MDVkNFx1MDVkMFx1MDVkNlx1MDVkZjogXHUwNWQ2XHUwNWRl
XHUwNWQ2XHUwNWQ1XHUwNWRkIFx1MDVlOVx1MDVkYyA1MCBIeiAoXHUwNWU3XHUwNWU2XHUwNWQx
IFx1MDVkNFx1MDVkZVx1MDVlMVx1MDVkMlx1MDVlOFx1MDVkNVx1MDVlYSkgPSBcdTA1ZThcdTA1
ZTJcdTA1ZTkgXHUwNWRlXHUwNWQ0XHUwNWU4XHUwNWQzXHUwNWQ5XHUwNWQ1LiIsCiAgICAgICAg
ICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImZpbmlzaCI6IFtdCiAg
ICB9LAogICAgewogICAgICAiaWQiOiAibTA4LXJhZGlvLW9ub2ZmLXVzYiIsCiAgICAgICJzdGFn
ZSI6IDIsCiAgICAgICJ0aXRsZSI6ICJcdTA1ZThcdTA1ZTJcdTA1ZTkgXHUwNWRlXHUwNWQ5XHUw
NWU3XHUwNWU4XHUwNWQ1XHUwNWU0XHUwNWQ1XHUwNWRmOiBcdTA1ZThcdTA1ZDNcdTA1ZDlcdTA1
ZDUgXHUwNWRiXHUwNWQxXHUwNWQ1XHUwNWQ5IFx1MDVkZVx1MDVkNVx1MDVkYyBcdTA1ZDNcdTA1
ZDVcdTA1ZGNcdTA1ZTcgKFx1MDVkM1x1MDVlOFx1MDVkYSBVU0IpIiwKICAgICAgIndoeSI6ICJc
dTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDUgXHUwNWRlXHUwNWUxXHUwNWRjXHUwNWQ1XHUwNWRjIFVT
QiwgXHUwNWU4XHUwNWU3IFx1MDVkNFx1MDVlOFx1MDVkM1x1MDVkOVx1MDVkNSBcdTA1ZGVcdTA1
ZTlcdTA1ZWFcdTA1ZTBcdTA1ZDQgKFx1MDVkM1x1MDVkNVx1MDVkY1x1MDVlNyBcdTA1ZDFcdTA1
ZDRcdTA1ZGVcdTA1ZWFcdTA1ZTBcdTA1ZDQpLiBcdTA1ZGVcdTA1ZTRcdTA1ZThcdTA1ZDlcdTA1
ZDMgXHUwNWU4XHUwNWUyXHUwNWU5IFx1MDVlOVx1MDVkMVx1MDVkMCBcdTA1ZGVcdTA1ZDRcdTA1
ZThcdTA1ZDNcdTA1ZDlcdTA1ZDUgXHUwNWRlXHUwNWU4XHUwNWUyXHUwNWU5IFx1MDVlOVx1MDVk
YyBcdTA1ZDRcdTA1ZGNcdTA1ZDVcdTA1ZDcgXHUwNWUyXHUwNWU2XHUwNWRlXHUwNWQ1LiIsCiAg
ICAgICJtb2RlIjogInVzYiIsCiAgICAgICJyZWNvcmQiOiB0cnVlLAogICAgICAic2V0dGxlX3Mi
OiA1LAogICAgICAiZ2VhciI6IFsKICAgICAgICAiXHUwNWUxXHUwNWU0XHUwNWQ1XHUwNWQyIFx1
MDVkMFx1MDVkNSBcdTA1ZGVcdTA1ZDJcdTA1ZDFcdTA1ZWEiCiAgICAgIF0sCiAgICAgICJzZXR1
cCI6IFsKICAgICAgICAie21pY30gXHUwNWQxLVVTQiwgZ2FpbiAyNCwgXHUwNWQ3XHUwNWQzXHUw
NWU4IFx1MDVlOVx1MDVlN1x1MDVkOC4iCiAgICAgIF0sCiAgICAgICJwYXJhbXMiOiB7CiAgICAg
ICAgImxpbmsiOiAidXNiIiwKICAgICAgICAic3JjIjogIm1pYyIsCiAgICAgICAgInJhdGUiOiAx
NjAwMCwKICAgICAgICAiY29kZWMiOiAicGNtMTYiLAogICAgICAgICJnYWluIjogMjQKICAgICAg
fSwKICAgICAgInN3ZWVwIjogewogICAgICAgICJrZXkiOiAicmFkaW8iLAogICAgICAgICJ2YWx1
ZXMiOiBbCiAgICAgICAgICAwLAogICAgICAgICAgMQogICAgICAgIF0KICAgICAgfSwKICAgICAg
InN0ZXBfcyI6IDEwLAogICAgICAic2lnbmFsIjogInNpbGVuY2UiLAogICAgICAibWV0cmljcyI6
IFsKICAgICAgICAiZmxvb3JfZGJmcyIsCiAgICAgICAgImxldmVsX2RiZnMiLAogICAgICAgICJw
ZWFrX2RiZnMiLAogICAgICAgICJkYyIKICAgICAgXSwKICAgICAgIm1hbnVhbCI6IFsKICAgICAg
ICAibm90ZXMiCiAgICAgIF0sCiAgICAgICJwcmVwIjogWwogICAgICAgIHsKICAgICAgICAgICJ0
ZXh0IjogIlx1MDVkNVx1MDVkM1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcg
XHUwNWRlXHUwNWQ2XHUwNWQ5XHUwNWRmIFx1MDVkMFx1MDVlYSB7bWljfTogMy45MCBWLCBcdTA1
ZDRcdTA1ZDJcdTA1ZDFcdTA1ZGNcdTA1ZDQgMC41MCBBLCBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1
ZDBcdTA1ZDQgXHUwNWQzXHUwNWQ1XHUwNWRjXHUwNWU3XHUwNWVhLCBcdTA1ZDdcdTA1ZDVcdTA1
ZDhcdTA1ZDlcdTA1ZGQgXHUwNWUyXHUwNWRjIEJBVCsvQkFUXHUyMjEyLiIsCiAgICAgICAgICAi
d2FpdCI6ICJuZXh0IiwKICAgICAgICAgICJjYWJsZSI6ICJjdXQiCiAgICAgICAgfSwKICAgICAg
ICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUw
NWRiXHUwNWQxXHUwNWRjIFx1MDVkNFx1MDVkN1x1MDVlYVx1MDVkNVx1MDVkYSBcdTA1ZGVcdTA1
ZDdcdTA1ZDFcdTA1ZTggXHUwNWQwXHUwNWVhIHttaWN9IFx1MDVkYy1CQi4iLAogICAgICAgICAg
IndhaXQiOiAibWljX3VzYl9vbiIsCiAgICAgICAgICAiY2FibGUiOiAiY3V0IgogICAgICAgIH0s
CiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVkMFx1
MDVlYSB7bWljfSBcdTA1ZDFcdTA1ZGJcdTA1ZDFcdTA1ZGMgVVNCIFx1MDVkYy1CQi4iLAogICAg
ICAgICAgIndhaXQiOiAibWljX3VzYl9vbiIsCiAgICAgICAgICAiY2FibGUiOiAicmVndWxhciIK
ICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVlMFx1MDVk
NyBcdTA1ZDBcdTA1ZWEge21pY30gXHUwNWUyXHUwNWRjIFx1MDVlMVx1MDVlNFx1MDVkNVx1MDVk
MiBcdTA1ZDBcdTA1ZDUgXHUwNWRlXHUwNWQyXHUwNWQxXHUwNWVhIFx1MDVkZVx1MDVlN1x1MDVk
NVx1MDVlNFx1MDVkY1x1MDVlYSwgXHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVkNFx1MDVkZVx1MDVk
OVx1MDVlN1x1MDVlOFx1MDVkNVx1MDVlNFx1MDVkNVx1MDVkZiBcdTA1ZGJcdTA1ZGNcdTA1ZTRc
dTA1ZDkgXHUwNWRlXHUwNWUyXHUwNWRjXHUwNWQ0LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0
IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRiXHUwNWQxXHUw
NWQ0IFx1MDVkZVx1MDVkNlx1MDVkMlx1MDVkZiBcdTA1ZDVcdTA1ZGVcdTA1ZDBcdTA1ZDVcdTA1
ZDVcdTA1ZThcdTA1ZTgsIFx1MDVkNFx1MDVlOVx1MDVlYVx1MDVlNyBcdTA1ZDRcdTA1ZWFcdTA1
ZThcdTA1ZDBcdTA1ZDVcdTA1ZWEgXHUwNWQxLUJCLCBcdTA1ZDVcdTA1ZDBcdTA1ZGMgXHUwNWVh
XHUwNWQzXHUwNWQxXHUwNWU4IFx1MDVkMVx1MDVkNlx1MDVkZVx1MDVkZiBcdTA1ZDRcdTA1ZDRc
dTA1ZTdcdTA1ZGNcdTA1ZDhcdTA1ZDQuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAg
ICAgfQogICAgICBdLAogICAgICAiZWFjaCI6IFsKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6
ICJcdTA1ZTlcdTA1ZGVcdTA1ZDVcdTA1ZTggXHUwNWUyXHUwNWRjIFx1MDVlOVx1MDVlN1x1MDVk
OCBcdTA1ZDFcdTA1ZDZcdTA1ZGVcdTA1ZGYgXHUwNWQ0XHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQ4
XHUwNWQ0LiBcdTA1ZGNcdTA1ZDdcdTA1ZTUgXCJcdTA1ZDRcdTA1ZDFcdTA1ZDBcIi4iLAogICAg
ICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJmaW5pc2giOiBb
XQogICAgfSwKICAgIHsKICAgICAgImlkIjogIm0wOS1kaWdpdGFsLWZsb29yIiwKICAgICAgInN0
YWdlIjogMiwKICAgICAgInRpdGxlIjogIlx1MDVlOFx1MDVlNlx1MDVlNFx1MDVkNCBcdTA1ZDNc
dTA1ZDlcdTA1ZDJcdTA1ZDlcdTA1ZDhcdTA1ZGNcdTA1ZDlcdTA1ZWE6IFx1MDVlOVx1MDVlN1x1
MDVkOCBcdTA1ZDVcdTA1ZDhcdTA1ZDVcdTA1ZGYgXHUwNWU0XHUwNWUwXHUwNWQ5XHUwNWRlXHUw
NWQ5IFx1MDVkM1x1MDVlOFx1MDVkYSBcdTA1ZDRcdTA1ZThcdTA1ZDNcdTA1ZDlcdTA1ZDUiLAog
ICAgICAid2h5IjogIlx1MDVkZVx1MDVlN1x1MDVkNVx1MDVlOCBcdTA1ZTRcdTA1ZTBcdTA1ZDlc
dTA1ZGVcdTA1ZDkgXHUwNWQxXHUwNWRjXHUwNWQ5IFx1MDVkMFx1MDVlN1x1MDVkNVx1MDVlMVx1
MDVkOFx1MDVkOVx1MDVlN1x1MDVkNCBcdTA1ZGVcdTA1ZThcdTA1ZDBcdTA1ZDQgXHUwNWRlXHUw
NWQ0IFx1MDVkNFx1MDVlN1x1MDVkOVx1MDVlOVx1MDVkNVx1MDVlOCBcdTA1ZDVcdTA1ZDRcdTA1
ZTdcdTA1ZDVcdTA1ZDNcdTA1ZTcgXHUwNWUyXHUwNWQ1XHUwNWU5XHUwNWQ5XHUwNWRkIFx1MDVk
Y1x1MDVkMVx1MDVkMy4gXHUwNWRiXHUwNWRjIFx1MDVlOFx1MDVlMlx1MDVlOSBcdTA1ZGJcdTA1
ZDBcdTA1ZGYgXHUwNWRjXHUwNWQwIFx1MDVkMVx1MDVkMCBcdTA1ZGVcdTA1ZDRcdTA1ZGVcdTA1
ZDlcdTA1ZTdcdTA1ZThcdTA1ZDVcdTA1ZTRcdTA1ZDVcdTA1ZGYuIiwKICAgICAgIm1vZGUiOiAi
dXNiIiwKICAgICAgInJlY29yZCI6IHRydWUsCiAgICAgICJzZXR0bGVfcyI6IDUsCiAgICAgICJn
ZWFyIjogW10sCiAgICAgICJzZXR1cCI6IFsKICAgICAgICAie21pY30gXHUwNWQxLVVTQiBcdTA1
ZGNcdTA1ZTlcdTA1ZGNcdTA1ZDlcdTA1ZDhcdTA1ZDQsIFx1MDVkMFx1MDVkNVx1MDVkM1x1MDVk
OVx1MDVkNSBcdTA1ZDFcdTA1ZThcdTA1ZDNcdTA1ZDlcdTA1ZDUgXHUwNWRjLXtkb25nbGV9IFx1
MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZDBcdTA1ZDdcdTA1ZDMuIgogICAgICBdLAogICAgICAicGFy
YW1zIjogewogICAgICAgICJsaW5rIjogImVzcG5vdyIsCiAgICAgICAgInJhdGUiOiAxNjAwMCwK
ICAgICAgICAiY29kZWMiOiAicGNtMTYiLAogICAgICAgICJmcmFtZV9tcyI6IDIwLAogICAgICAg
ICJ0eHB3ciI6IDE0LAogICAgICAgICJnYWluIjogMAogICAgICB9LAogICAgICAic3dlZXAiOiB7
CiAgICAgICAgImtleSI6ICJzcmMiLAogICAgICAgICJ2YWx1ZXMiOiBbCiAgICAgICAgICAic2ls
ZW5jZSIsCiAgICAgICAgICAidG9uZSIKICAgICAgICBdCiAgICAgIH0sCiAgICAgICJzdGVwX3Mi
OiAxMCwKICAgICAgInNpZ25hbCI6ICJub25lIiwKICAgICAgIm1ldHJpY3MiOiBbCiAgICAgICAg
ImxldmVsX2RiZnMiLAogICAgICAgICJmbG9vcl9kYmZzIiwKICAgICAgICAic25yX2RiIiwKICAg
ICAgICAidGhkX3BjdCIsCiAgICAgICAgImxvc3NfcGN0IiwKICAgICAgICAiZHJvcG91dHMiCiAg
ICAgIF0sCiAgICAgICJtYW51YWwiOiBbCiAgICAgICAgIm5vdGVzIgogICAgICBdLAogICAgICAi
cHJlcCI6IFsKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAg
XHUwNWU5XHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVkZVx1MDVkNlx1MDVkOVx1MDVkZiBc
dTA1ZDBcdTA1ZWEge21pY306IDMuOTAgViwgXHUwNWQ0XHUwNWQyXHUwNWQxXHUwNWRjXHUwNWQ0
IDAuNTAgQSwgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWQ0IFx1MDVkM1x1MDVkNVx1MDVk
Y1x1MDVlN1x1MDVlYSwgXHUwNWQ3XHUwNWQ1XHUwNWQ4XHUwNWQ5XHUwNWRkIFx1MDVlMlx1MDVk
YyBCQVQrL0JBVFx1MjIxMi4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIsCiAgICAgICAgICAi
Y2FibGUiOiAiY3V0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUw
NWQ1XHUwNWQzXHUwNWQwIFx1MDVlOVx1MDVkNFx1MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZDRcdTA1
ZDdcdTA1ZWFcdTA1ZDVcdTA1ZGEgXHUwNWRlXHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVkMFx1MDVl
YSB7bWljfSBcdTA1ZGMtQkIuIiwKICAgICAgICAgICJ3YWl0IjogIm1pY191c2Jfb24iLAogICAg
ICAgICAgImNhYmxlIjogImN1dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0
IjogIlx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZDBcdTA1ZWEge21pY30gXHUwNWQxXHUwNWRiXHUw
NWQxXHUwNWRjIFVTQiBcdTA1ZGMtQkIuIiwKICAgICAgICAgICJ3YWl0IjogIm1pY191c2Jfb24i
LAogICAgICAgICAgImNhYmxlIjogInJlZ3VsYXIiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAg
ICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZTBcdTA1ZDcgXHUwNWQwXHUwNWVhIHttaWN9IDEgXHUw
NWRlXHUwNWQ4XHUwNWU4IFx1MDVkZS17ZG9uZ2xlfSwgXHUwNWU5XHUwNWUwXHUwNWQ5XHUwNWQ0
XHUwNWRkIFx1MDVlMlx1MDVkYyBcdTA1ZDRcdTA1ZTlcdTA1ZDVcdTA1ZGNcdTA1ZDdcdTA1ZGYs
IFx1MDVkMVx1MDVkY1x1MDVkOSBcdTA1ZDdcdTA1ZTRcdTA1ZTZcdTA1ZDlcdTA1ZGQgXHUwNWQx
XHUwNWQ5XHUwNWUwXHUwNWQ5XHUwNWQ0XHUwNWRkLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0
IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImVhY2giOiBbCiAgICAgICAgewogICAgICAgICAg
InRleHQiOiAiXHUwNWQwXHUwNWQ5XHUwNWRmIFx1MDVlNlx1MDVkNVx1MDVlOFx1MDVkYSBcdTA1
ZDFcdTA1ZThcdTA1ZGVcdTA1ZTdcdTA1ZDVcdTA1ZGMgXHUwNWQwXHUwNWQ1IFx1MDVkMVx1MDVl
OVx1MDVlN1x1MDVkOC4gXHUwNWRjXHUwNWQ3XHUwNWU1IFwiXHUwNWQ0XHUwNWQxXHUwNWQwXCIu
IiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfQogICAgICBdLAogICAgICAiZmlu
aXNoIjogW10KICAgIH0sCiAgICB7CiAgICAgICJpZCI6ICJjMDEtY29kZWMtOGsiLAogICAgICAi
c3RhZ2UiOiAzLAogICAgICAidGl0bGUiOiAiXHUwNWRlXHUwNWQ4XHUwNWU4XHUwNWQ5XHUwNWU2
XHUwNWVhIFx1MDVlN1x1MDVkNVx1MDVkM1x1MDVlNzogODAwMCBIeiIsCiAgICAgICJ3aHkiOiAi
XHUwNWRiXHUwNWRlXHUwNWQ0IFx1MDVkMFx1MDVkOVx1MDVkYlx1MDVkNVx1MDVlYSBcdTA1ZDVc
dTA1ZGJcdTA1ZGVcdTA1ZDQgXHUwNWU3XHUwNWU2XHUwNWQxIFx1MDVlMFx1MDVlYVx1MDVkNVx1
MDVlMFx1MDVkOVx1MDVkZCBcdTA1ZGJcdTA1ZGMgXHUwNWU3XHUwNWQ1XHUwNWQzXHUwNWU3IFx1
MDVlMFx1MDVkNVx1MDVlYVx1MDVkZiBcdTA1ZDFcdTA1ZTdcdTA1ZTZcdTA1ZDEgXHUwNWQ4XHUw
NWRjXHUwNWU0XHUwNWQ1XHUwNWUwXHUwNWQ5LiBcdTA1ZDdcdTA1ZGNcdTA1ZTcgMSBcdTA1ZTlc
dTA1ZGMgXHUwNWQ4XHUwNWQxXHUwNWRjXHUwNWVhIFx1MDVlN1x1MDVkNVx1MDVkM1x1MDVlNyBc
dTA1ZGVcdTA1ZDVcdTA1ZGMgXHUwNWU3XHUwNWU2XHUwNWQxLiIsCiAgICAgICJtb2RlIjogInVz
YiIsCiAgICAgICJyZWNvcmQiOiB0cnVlLAogICAgICAic2V0dGxlX3MiOiA1LAogICAgICAiZ2Vh
ciI6IFtdLAogICAgICAic2V0dXAiOiBbCiAgICAgICAgInttaWN9IFx1MDVkMS1VU0IgXHUwNWRj
XHUwNWU5XHUwNWRjXHUwNWQ5XHUwNWQ4XHUwNWQ0LCBcdTA1ZDhcdTA1ZDVcdTA1ZGYgXHUwNWU0
XHUwNWUwXHUwNWQ5XHUwNWRlXHUwNWQ5LCBcdTA1ZDBcdTA1ZDVcdTA1ZDNcdTA1ZDlcdTA1ZDUg
XHUwNWQxXHUwNWU4XHUwNWQzXHUwNWQ5XHUwNWQ1IFx1MDVkYy17ZG9uZ2xlfSBcdTA1ZGVcdTA1
ZDhcdTA1ZTggXHUwNWQwXHUwNWQ3XHUwNWQzLiIKICAgICAgXSwKICAgICAgInBhcmFtcyI6IHsK
ICAgICAgICAibGluayI6ICJlc3Bub3ciLAogICAgICAgICJzcmMiOiAidG9uZSIsCiAgICAgICAg
InJhdGUiOiA4MDAwLAogICAgICAgICJmcmFtZV9tcyI6IDIwLAogICAgICAgICJ0eHB3ciI6IDE0
CiAgICAgIH0sCiAgICAgICJzd2VlcCI6IHsKICAgICAgICAia2V5IjogImNvZGVjIiwKICAgICAg
ICAidmFsdWVzIjogWwogICAgICAgICAgInBjbTE2IiwKICAgICAgICAgICJwY204IiwKICAgICAg
ICAgICJ1bGF3IiwKICAgICAgICAgICJhZHBjbSIKICAgICAgICBdCiAgICAgIH0sCiAgICAgICJz
dGVwX3MiOiAxMCwKICAgICAgInNpZ25hbCI6ICJub25lIiwKICAgICAgIm1ldHJpY3MiOiBbCiAg
ICAgICAgInNucl9kYiIsCiAgICAgICAgInRoZF9wY3QiLAogICAgICAgICJrYnBzIiwKICAgICAg
ICAibG9zc19wY3QiLAogICAgICAgICJqaXR0ZXJfbXMiCiAgICAgIF0sCiAgICAgICJtYW51YWwi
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
ICAgICAgIH0KICAgICAgXSwKICAgICAgImVhY2giOiBbCiAgICAgICAgewogICAgICAgICAgInRl
eHQiOiAiXHUwNWRjXHUwNWQ3XHUwNWU1IFwiXHUwNWQ0XHUwNWQxXHUwNWQwXCIuIFx1MDVkMFx1
MDVkN1x1MDVlOFx1MDVkOSBcdTA1ZDRcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDhcdTA1ZDQgXHUw
NWQ0XHUwNWQwXHUwNWQ2XHUwNWRmIFx1MDVkY1x1MDVkNCBcdTA1ZDVcdTA1ZWFcdTA1ZGYgXHUw
NWU2XHUwNWQ5XHUwNWQ1XHUwNWRmIDEgXHUwNWUyXHUwNWQzIDUuIiwKICAgICAgICAgICJ3YWl0
IjogIm5leHQiCiAgICAgICAgfQogICAgICBdLAogICAgICAiZmluaXNoIjogW10KICAgIH0sCiAg
ICB7CiAgICAgICJpZCI6ICJjMDItY29kZWMtMTZrIiwKICAgICAgInN0YWdlIjogMywKICAgICAg
InRpdGxlIjogIlx1MDVkZVx1MDVkOFx1MDVlOFx1MDVkOVx1MDVlNlx1MDVlYSBcdTA1ZTdcdTA1
ZDVcdTA1ZDNcdTA1ZTc6IDE2MDAwIEh6IiwKICAgICAgIndoeSI6ICJcdTA1ZDBcdTA1ZDVcdTA1
ZWFcdTA1ZDQgXHUwNWQ0XHUwNWU5XHUwNWQ1XHUwNWQ1XHUwNWQwXHUwNWQ0IFx1MDVkMVx1MDVl
N1x1MDVlNlx1MDVkMSBcdTA1ZTlcdTA1ZGVcdTA1ZWFcdTA1ZDVcdTA1ZGJcdTA1ZTBcdTA1ZGYg
XHUwNWRjXHUwNWRlXHUwNWQ1XHUwNWU2XHUwNWU4LCBcdTA1ZGJcdTA1ZDVcdTA1ZGNcdTA1ZGMg
XHUwNWQ2XHUwNWU4XHUwNWRkIFx1MDVkY1x1MDVkYlx1MDVkYyBcdTA1ZTdcdTA1ZDVcdTA1ZDNc
dTA1ZTcuIFx1MDVkN1x1MDVkY1x1MDVlNyAyIFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZDhcdTA1
ZDFcdTA1ZGNcdTA1ZDQuIiwKICAgICAgIm1vZGUiOiAicG93ZXIiLAogICAgICAicmVjb3JkIjog
dHJ1ZSwKICAgICAgInNldHRsZV9zIjogMTUsCiAgICAgICJnZWFyIjogWwogICAgICAgICJcdTA1
ZTFcdTA1ZTRcdTA1ZTciLAogICAgICAgICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlc
dTA1ZGVcdTA1ZDhcdTA1ZTggQSAoXHUwNWQ2XHUwNWU4XHUwNWRkKSIsCiAgICAgICAgIlx1MDVk
ZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIChcdTA1ZGVcdTA1
ZWFcdTA1ZDcpIgogICAgICBdLAogICAgICAic2V0dXAiOiBbCiAgICAgICAgIlx1MDVlMVx1MDVl
NFx1MDVlNyBcdTA1ZDNcdTA1ZThcdTA1ZGEgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5
XHUwNWRlXHUwNWQ4XHUwNWU4IEEsIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVk
ZVx1MDVkOFx1MDVlOCBCIFx1MDVlMlx1MDVkYyBcdTA1ZDRcdTA1ZTRcdTA1ZDNcdTA1ZDlcdTA1
ZGQsIHtkb25nbGV9IFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZDBcdTA1ZDdcdTA1ZDMuIgogICAg
ICBdLAogICAgICAicGFyYW1zIjogewogICAgICAgICJsaW5rIjogImVzcG5vdyIsCiAgICAgICAg
InNyYyI6ICJ0b25lIiwKICAgICAgICAicmF0ZSI6IDE2MDAwLAogICAgICAgICJmcmFtZV9tcyI6
IDIwLAogICAgICAgICJ0eHB3ciI6IDE0CiAgICAgIH0sCiAgICAgICJzd2VlcCI6IHsKICAgICAg
ICAia2V5IjogImNvZGVjIiwKICAgICAgICAidmFsdWVzIjogWwogICAgICAgICAgInBjbTE2IiwK
ICAgICAgICAgICJwY204IiwKICAgICAgICAgICJ1bGF3IiwKICAgICAgICAgICJhZHBjbSIKICAg
ICAgICBdCiAgICAgIH0sCiAgICAgICJzdGVwX3MiOiAxMCwKICAgICAgInNpZ25hbCI6ICJub25l
IiwKICAgICAgIm1ldHJpY3MiOiBbCiAgICAgICAgInNucl9kYiIsCiAgICAgICAgInRoZF9wY3Qi
LAogICAgICAgICJrYnBzIiwKICAgICAgICAibG9zc19wY3QiLAogICAgICAgICJqaXR0ZXJfbXMi
CiAgICAgIF0sCiAgICAgICJtYW51YWwiOiBbCiAgICAgICAgInJhdGluZyIsCiAgICAgICAgIm1B
X2F2ZyIsCiAgICAgICAgIlYiLAogICAgICAgICJub3RlcyIKICAgICAgXSwKICAgICAgInByZXAi
OiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRiXHUwNWQxXHUwNWQ0IFx1MDVk
MFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0
XHUwNWU3IChPVVRQVVQgT0ZGKS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9
LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkYlx1MDVkNVx1MDVkNVx1MDVkZiBc
dTA1ZDFcdTA1ZTFcdTA1ZTRcdTA1ZTcgMy45MCBWIFx1MDVkNVx1MDVkNFx1MDVkMlx1MDVkMVx1
MDVkY1x1MDVlYSBcdTA1ZDZcdTA1ZThcdTA1ZGQgMC41MCBBLiIsCiAgICAgICAgICAid2FpdCI6
ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRlXHUw
NWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEE6IFx1MDVkN1x1MDVkNVx1
MDVkOCBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWRjXHUwNWU5XHUwNWU3XHUwNWUyIG1B
LCBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVkY1x1MDVl
OVx1MDVlN1x1MDVlMiBDT00uIFx1MDVkN1x1MDVkNVx1MDVkMlx1MDVkNCBcdTA1ZTJcdTA1ZGMg
bUEgREMuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAg
ICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQwXHUwNWQzXHUwNWQ1XHUw
NWRkIFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKCspIFx1MDVkMFx1MDVk
YyBcdTA1ZTlcdTA1ZTdcdTA1ZTIgbUEgXHUwNWU5XHUwNWRjIFx1MDVkZVx1MDVkNVx1MDVkY1x1
MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0
IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQ1XHUw
NWQ4IFx1MDVkZS1DT00gXHUwNWU5XHUwNWRjIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVk
OVx1MDVkZVx1MDVkOFx1MDVlOCBBIFx1MDVkMFx1MDVkYyBcdTA1ZTRcdTA1ZDMgQkFUKyBcdTA1
ZDFcdTA1ZDJcdTA1ZDEge21pY30uIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAg
fSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWU5
XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcg
KFx1MjIxMikgXHUwNWQwXHUwNWRjIFx1MDVlNFx1MDVkMyBCQVRcdTIyMTIgXHUwNWQxXHUwNWQy
XHUwNWQxIHttaWN9LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAg
ICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUw
NWRlXHUwNWQ4XHUwNWU4IEI6IFx1MDVkN1x1MDVkNVx1MDVkMlx1MDVkNCBcdTA1ZTJcdTA1ZGMg
ViBEQy4gXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZTJc
dTA1ZGMgQkFUKywgXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVlOVx1MDVkN1x1MDVkNVx1MDVlOCBc
dTA1ZTJcdTA1ZGMgQkFUXHUyMjEyIFx1MDVlOVx1MDVkYyB7bWljfS4iLAogICAgICAgICAgIndh
aXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVk
NVx1MDVkM1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWQ0XHUwNWQ3
XHUwNWVhXHUwNWQ1XHUwNWRhIFx1MDVkZVx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZDBcdTA1ZWEg
e21pY30gXHUwNWRjLUJCLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IiwKICAgICAgICAgICJj
YWJsZSI6ICJjdXQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1
ZDBcdTA1ZGQgXHUwNWRiXHUwNWQxXHUwNWRjIFVTQiBcdTA1ZGVcdTA1ZDdcdTA1ZDVcdTA1ZDFc
dTA1ZTggXHUwNWRjLXttaWN9LCBcdTA1ZTBcdTA1ZWFcdTA1ZTcgXHUwNWQwXHUwNWQ1XHUwNWVh
XHUwNWQ1LiIsCiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29mZiIsCiAgICAgICAgICAiY2Fi
bGUiOiAicmVndWxhciIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1
MDVkNFx1MDVkM1x1MDVkY1x1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUw
NWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoT1VUUFVUIE9OKS4gXHUwNWRlXHUw
NWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIgXHUwNWU2XHUwNWU4XHUw
NWQ5XHUwNWRhIFx1MDVkY1x1MDVkNFx1MDVlOFx1MDVkMFx1MDVkNVx1MDVlYSAzLjg1IFx1MDVl
Mlx1MDVkMyAzLjk1IFYuIiwKICAgICAgICAgICJ3YWl0IjogIm1pY191c2Jfb24iLAogICAgICAg
ICAgImNhYmxlIjogImN1dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0Ijog
Ilx1MDVkNFx1MDVkM1x1MDVkY1x1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5
XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoT1VUUFVUIE9OKS4gXHUwNWRl
XHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIgXHUwNWU2XHUwNWU4
XHUwNWQ5XHUwNWRhIFx1MDVkY1x1MDVkNFx1MDVlOFx1MDVkMFx1MDVkNVx1MDVlYSAzLjg1IFx1
MDVlMlx1MDVkMyAzLjk1IFYuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiLAogICAgICAgICAg
ImNhYmxlIjogInJlZ3VsYXIiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6
ICJcdTA1ZDRcdTA1ZTBcdTA1ZDcgXHUwNWQwXHUwNWVhIHttaWN9IDEgXHUwNWRlXHUwNWQ4XHUw
NWU4IFx1MDVkZS17ZG9uZ2xlfSwgXHUwNWU5XHUwNWUwXHUwNWQ5XHUwNWQ0XHUwNWRkIFx1MDVl
Mlx1MDVkYyBcdTA1ZDRcdTA1ZTlcdTA1ZDVcdTA1ZGNcdTA1ZDdcdTA1ZGYsIFx1MDVkMVx1MDVk
Y1x1MDVkOSBcdTA1ZDdcdTA1ZTRcdTA1ZTZcdTA1ZDlcdTA1ZGQgXHUwNWQxXHUwNWQ5XHUwNWUw
XHUwNWQ5XHUwNWQ0XHUwNWRkLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0K
ICAgICAgXSwKICAgICAgImVhY2giOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUw
NWQxXHUwNWQ2XHUwNWRlXHUwNWRmIFx1MDVkNFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkOFx1MDVk
NCBcdTA1ZDRcdTA1ZTFcdTA1ZWFcdTA1ZGJcdTA1ZGMgXHUwNWUyXHUwNWRjIFx1MDVkZVx1MDVk
NVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIFx1MDVkNVx1MDVkNlx1MDVk
Ylx1MDVkNVx1MDVlOCBcdTA1ZTJcdTA1ZThcdTA1ZGEgXHUwNWRlXHUwNWRlXHUwNWQ1XHUwNWU2
XHUwNWUyLiBcdTA1ZDFcdTA1ZTFcdTA1ZDVcdTA1ZTMgXHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQz
IFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNSAobUEpIFx1MDVkNVx1MDVkMFx1MDVlYSBcdTA1ZDRc
dTA1ZGVcdTA1ZWFcdTA1ZDcgXHUwNWRlXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUw
NWRlXHUwNWQ4XHUwNWU4IEIgKFYpLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAg
IH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQwXHUwNWQ3XHUwNWU4XHUwNWQ5
IFx1MDVkNFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkOFx1MDVkNCBcdTA1ZDRcdTA1ZDBcdTA1ZDZc
dTA1ZGYgXHUwNWRjXHUwNWQ0IFx1MDVkNVx1MDVlYVx1MDVkZiBcdTA1ZTZcdTA1ZDlcdTA1ZDVc
dTA1ZGYgMSBcdTA1ZTJcdTA1ZDMgNS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAg
ICB9CiAgICAgIF0sCiAgICAgICJmaW5pc2giOiBbXQogICAgfSwKICAgIHsKICAgICAgImlkIjog
ImMwMy1jb2RlYy0zMmsiLAogICAgICAic3RhZ2UiOiAzLAogICAgICAidGl0bGUiOiAiXHUwNWRl
XHUwNWQ4XHUwNWU4XHUwNWQ5XHUwNWU2XHUwNWVhIFx1MDVlN1x1MDVkNVx1MDVkM1x1MDVlNzog
MzIwMDAgSHoiLAogICAgICAid2h5IjogIlx1MDVkMVx1MDVlN1x1MDVlNlx1MDVkMSBcdTA1ZDJc
dTA1ZDFcdTA1ZDVcdTA1ZDQgcGNtMTYgXHUwNWQ0XHUwNWQ1XHUwNWQwIDUxMiBrYnBzLCBcdTA1
ZTdcdTA1ZThcdTA1ZDVcdTA1ZDEgXHUwNWRjXHUwNWQyXHUwNWQxXHUwNWQ1XHUwNWRjIFx1MDVl
OVx1MDVkYyBFU1AtTk9XLiBcdTA1ZGVcdTA1ZThcdTA1ZDBcdTA1ZDQgXHUwNWQwXHUwNWQ5XHUw
NWU0XHUwNWQ0IFx1MDVkNFx1MDVlN1x1MDVkOVx1MDVlOVx1MDVkNVx1MDVlOCBcdTA1ZGVcdTA1
ZWFcdTA1ZDdcdTA1ZDlcdTA1ZGMgXHUwNWRjXHUwNWQ0XHUwNWQ5XHUwNWQ3XHUwNWUwXHUwNWU3
LiBcdTA1ZDdcdTA1ZGNcdTA1ZTcgMyBcdTA1ZTlcdTA1ZGMgXHUwNWQ0XHUwNWQ4XHUwNWQxXHUw
NWRjXHUwNWQ0LiIsCiAgICAgICJtb2RlIjogInVzYiIsCiAgICAgICJyZWNvcmQiOiB0cnVlLAog
ICAgICAic2V0dGxlX3MiOiA1LAogICAgICAiZ2VhciI6IFtdLAogICAgICAic2V0dXAiOiBbCiAg
ICAgICAgInttaWN9IFx1MDVkMS1VU0IgXHUwNWRjXHUwNWU5XHUwNWRjXHUwNWQ5XHUwNWQ4XHUw
NWQ0LCBcdTA1ZDhcdTA1ZDVcdTA1ZGYgXHUwNWU0XHUwNWUwXHUwNWQ5XHUwNWRlXHUwNWQ5LCBc
dTA1ZDBcdTA1ZDVcdTA1ZDNcdTA1ZDlcdTA1ZDUgXHUwNWQxXHUwNWU4XHUwNWQzXHUwNWQ5XHUw
NWQ1IFx1MDVkYy17ZG9uZ2xlfSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWQwXHUwNWQ3XHUwNWQz
LiIKICAgICAgXSwKICAgICAgInBhcmFtcyI6IHsKICAgICAgICAibGluayI6ICJlc3Bub3ciLAog
ICAgICAgICJzcmMiOiAidG9uZSIsCiAgICAgICAgInJhdGUiOiAzMjAwMCwKICAgICAgICAiZnJh
bWVfbXMiOiAyMCwKICAgICAgICAidHhwd3IiOiAxNAogICAgICB9LAogICAgICAic3dlZXAiOiB7
CiAgICAgICAgImtleSI6ICJjb2RlYyIsCiAgICAgICAgInZhbHVlcyI6IFsKICAgICAgICAgICJw
Y20xNiIsCiAgICAgICAgICAicGNtOCIsCiAgICAgICAgICAidWxhdyIsCiAgICAgICAgICAiYWRw
Y20iCiAgICAgICAgXQogICAgICB9LAogICAgICAic3RlcF9zIjogMTAsCiAgICAgICJzaWduYWwi
OiAibm9uZSIsCiAgICAgICJtZXRyaWNzIjogWwogICAgICAgICJzbnJfZGIiLAogICAgICAgICJ0
aGRfcGN0IiwKICAgICAgICAia2JwcyIsCiAgICAgICAgImxvc3NfcGN0IiwKICAgICAgICAiaml0
dGVyX21zIiwKICAgICAgICAiZHJvcG91dHMiCiAgICAgIF0sCiAgICAgICJtYW51YWwiOiBbCiAg
ICAgICAgInJhdGluZyIsCiAgICAgICAgIm5vdGVzIgogICAgICBdLAogICAgICAicHJlcCI6IFsK
ICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUw
NWQ0XHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVkZVx1MDVkNlx1MDVkOVx1MDVkZiBcdTA1ZDBcdTA1
ZWEge21pY306IDMuOTAgViwgXHUwNWQ0XHUwNWQyXHUwNWQxXHUwNWRjXHUwNWQ0IDAuNTAgQSwg
XHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWQ0IFx1MDVkM1x1MDVkNVx1MDVkY1x1MDVlN1x1
MDVlYSwgXHUwNWQ3XHUwNWQ1XHUwNWQ4XHUwNWQ5XHUwNWRkIFx1MDVlMlx1MDVkYyBCQVQrL0JB
VFx1MjIxMi4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIsCiAgICAgICAgICAiY2FibGUiOiAi
Y3V0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ1XHUwNWQz
XHUwNWQwIFx1MDVlOVx1MDVkNFx1MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZDRcdTA1ZDdcdTA1ZWFc
dTA1ZDVcdTA1ZGEgXHUwNWRlXHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVkMFx1MDVlYSB7bWljfSBc
dTA1ZGMtQkIuIiwKICAgICAgICAgICJ3YWl0IjogIm1pY191c2Jfb24iLAogICAgICAgICAgImNh
YmxlIjogImN1dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVk
N1x1MDVkMVx1MDVlOCBcdTA1ZDBcdTA1ZWEge21pY30gXHUwNWQxXHUwNWRiXHUwNWQxXHUwNWRj
IFVTQiBcdTA1ZGMtQkIuIiwKICAgICAgICAgICJ3YWl0IjogIm1pY191c2Jfb24iLAogICAgICAg
ICAgImNhYmxlIjogInJlZ3VsYXIiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4
dCI6ICJcdTA1ZDRcdTA1ZTBcdTA1ZDcgXHUwNWQwXHUwNWVhIHttaWN9IDEgXHUwNWRlXHUwNWQ4
XHUwNWU4IFx1MDVkZS17ZG9uZ2xlfSwgXHUwNWU5XHUwNWUwXHUwNWQ5XHUwNWQ0XHUwNWRkIFx1
MDVlMlx1MDVkYyBcdTA1ZDRcdTA1ZTlcdTA1ZDVcdTA1ZGNcdTA1ZDdcdTA1ZGYsIFx1MDVkMVx1
MDVkY1x1MDVkOSBcdTA1ZDdcdTA1ZTRcdTA1ZTZcdTA1ZDlcdTA1ZGQgXHUwNWQxXHUwNWQ5XHUw
NWUwXHUwNWQ5XHUwNWQ0XHUwNWRkLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAg
IH0KICAgICAgXSwKICAgICAgImVhY2giOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAi
XHUwNWRjXHUwNWQ3XHUwNWU1IFwiXHUwNWQ0XHUwNWQxXHUwNWQwXCIuIFx1MDVkMFx1MDVkN1x1
MDVlOFx1MDVkOSBcdTA1ZDRcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDhcdTA1ZDQgXHUwNWQ0XHUw
NWQwXHUwNWQ2XHUwNWRmIFx1MDVkY1x1MDVkNCBcdTA1ZDVcdTA1ZWFcdTA1ZGYgXHUwNWU2XHUw
NWQ5XHUwNWQ1XHUwNWRmIDEgXHUwNWUyXHUwNWQzIDUuIiwKICAgICAgICAgICJ3YWl0IjogIm5l
eHQiCiAgICAgICAgfQogICAgICBdLAogICAgICAiZmluaXNoIjogW10KICAgIH0sCiAgICB7CiAg
ICAgICJpZCI6ICJjMDQtY29kZWMtc3BlZWNoIiwKICAgICAgInN0YWdlIjogMywKICAgICAgInRp
dGxlIjogIlx1MDVlN1x1MDVkNVx1MDVkM1x1MDVlN1x1MDVkOVx1MDVkZCBcdTA1ZTJcdTA1ZGMg
XHUwNWQzXHUwNWQ5XHUwNWQxXHUwNWQ1XHUwNWU4IFx1MDVkMFx1MDVkZVx1MDVkOVx1MDVlYVx1
MDVkOSIsCiAgICAgICJ3aHkiOiAiXHUwNWQ4XHUwNWQ1XHUwNWRmIFx1MDVkY1x1MDVkMCBcdTA1
ZDdcdTA1ZDVcdTA1ZTlcdTA1ZTMgXHUwNWQwXHUwNWVhIFx1MDVkYlx1MDVkYyBcdTA1ZDRcdTA1
ZDBcdTA1ZThcdTA1ZDhcdTA1ZDlcdTA1ZTRcdTA1ZTdcdTA1ZDhcdTA1ZDlcdTA1ZGQgKFx1MDVk
Y1x1MDVkZVx1MDVlOVx1MDVkYyBBRFBDTSBcdTA1ZTJcdTA1ZGMgXHUwNWUyXHUwNWQ5XHUwNWU2
XHUwNWQ1XHUwNWU4XHUwNWQ5XHUwNWRkKS4gXHUwNWRiXHUwNWQwXHUwNWRmIFx1MDVkZVx1MDVl
OVx1MDVkNVx1MDVkNVx1MDVkOVx1MDVkZCBcdTA1ZTdcdTA1ZDVcdTA1ZDNcdTA1ZTdcdTA1ZDlc
dTA1ZGQgXHUwNWQxXHUwNWQwXHUwNWQ1XHUwNWQ2XHUwNWRmLiIsCiAgICAgICJtb2RlIjogInVz
YiIsCiAgICAgICJyZWNvcmQiOiB0cnVlLAogICAgICAic2V0dGxlX3MiOiA1LAogICAgICAiZ2Vh
ciI6IFtdLAogICAgICAic2V0dXAiOiBbCiAgICAgICAgInttaWN9IFx1MDVkMS1VU0IgXHUwNWRj
XHUwNWU5XHUwNWRjXHUwNWQ5XHUwNWQ4XHUwNWQ0LCBcdTA1ZDBcdTA1ZDVcdTA1ZDNcdTA1ZDlc
dTA1ZDUgXHUwNWQxXHUwNWU4XHUwNWQzXHUwNWQ5XHUwNWQ1IFx1MDVkYy17ZG9uZ2xlfSBcdTA1
ZGVcdTA1ZDhcdTA1ZTggXHUwNWQwXHUwNWQ3XHUwNWQzLCBcdTA1ZDBcdTA1ZWFcdTA1ZDQgXHUw
NWRlXHUwNWQzXHUwNWQxXHUwNWU4IFx1MDVkZVx1MDVkZVx1MDVkOFx1MDVlOC4iCiAgICAgIF0s
CiAgICAgICJwYXJhbXMiOiB7CiAgICAgICAgImxpbmsiOiAiZXNwbm93IiwKICAgICAgICAic3Jj
IjogIm1pYyIsCiAgICAgICAgInJhdGUiOiAxNjAwMCwKICAgICAgICAiZnJhbWVfbXMiOiAyMCwK
ICAgICAgICAidHhwd3IiOiAxNCwKICAgICAgICAiZ2FpbiI6IDEyCiAgICAgIH0sCiAgICAgICJz
d2VlcCI6IHsKICAgICAgICAia2V5IjogImNvZGVjIiwKICAgICAgICAidmFsdWVzIjogWwogICAg
ICAgICAgInBjbTE2IiwKICAgICAgICAgICJwY204IiwKICAgICAgICAgICJ1bGF3IiwKICAgICAg
ICAgICJhZHBjbSIKICAgICAgICBdCiAgICAgIH0sCiAgICAgICJzdGVwX3MiOiAxMiwKICAgICAg
InNpZ25hbCI6ICJzcGVlY2giLAogICAgICAibWV0cmljcyI6IFsKICAgICAgICAibGV2ZWxfZGJm
cyIsCiAgICAgICAgImZsb29yX2RiZnMiLAogICAgICAgICJrYnBzIiwKICAgICAgICAibG9zc19w
Y3QiCiAgICAgIF0sCiAgICAgICJtYW51YWwiOiBbCiAgICAgICAgInJhdGluZyIsCiAgICAgICAg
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
XHUwNWQwXHUwNWVhIHttaWN9IDEgXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkZS17ZG9uZ2xlfSwg
XHUwNWU5XHUwNWUwXHUwNWQ5XHUwNWQ0XHUwNWRkIFx1MDVlMlx1MDVkYyBcdTA1ZDRcdTA1ZTlc
dTA1ZDVcdTA1ZGNcdTA1ZDdcdTA1ZGYsIFx1MDVkMVx1MDVkY1x1MDVkOSBcdTA1ZDdcdTA1ZTRc
dTA1ZTZcdTA1ZDlcdTA1ZGQgXHUwNWQxXHUwNWQ5XHUwNWUwXHUwNWQ5XHUwNWQ0XHUwNWRkLiIs
CiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAg
InRleHQiOiAiXHUwNWU5XHUwNWQxIDEgXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkZS17bWljfSwg
XHUwNWU0XHUwNWUwXHUwNWQ5XHUwNWRkIFx1MDVkMFx1MDVkY1x1MDVkOVx1MDVkNS4iLAogICAg
ICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJlYWNoIjogWwog
ICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkYlx1MDVlOVx1MDVkNFx1MDVkNFx1MDVl
N1x1MDVkY1x1MDVkOFx1MDVkNCBcdTA1ZGVcdTA1ZWFcdTA1ZDdcdTA1ZDlcdTA1ZGNcdTA1ZDQs
IFx1MDVlN1x1MDVlOFx1MDVkMCBcdTA1ZDFcdTA1ZTdcdTA1ZDVcdTA1ZGMgXHUwNWU4XHUwNWQy
XHUwNWQ5XHUwNWRjIFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZGVcdTA1ZTFcdTA1ZTRcdTA1ZThc
dTA1ZDlcdTA1ZGQgMSBcdTA1ZTJcdTA1ZDMgMjAuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQi
CiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDBcdTA1ZDdcdTA1
ZThcdTA1ZDkgXHUwNWQ0XHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQ4XHUwNWQ0IFx1MDVkNFx1MDVk
MFx1MDVkNlx1MDVkZiBcdTA1ZDVcdTA1ZWFcdTA1ZGYgXHUwNWU2XHUwNWQ5XHUwNWQ1XHUwNWRm
IDEgXHUwNWUyXHUwNWQzIDUuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfQog
ICAgICBdLAogICAgICAiZmluaXNoIjogW10KICAgIH0sCiAgICB7CiAgICAgICJpZCI6ICJjMDUt
cmF0ZS1wY20xNiIsCiAgICAgICJzdGFnZSI6IDMsCiAgICAgICJ0aXRsZSI6ICJcdTA1ZTdcdTA1
ZTZcdTA1ZDEgXHUwNWQzXHUwNWQyXHUwNWQ5XHUwNWRlXHUwNWQ0IFx1MDVlMlx1MDVkZCBwY20x
NjogXHUwNWU4XHUwNWQ1XHUwNWQ3XHUwNWQxIFx1MDVlNFx1MDVlMSBcdTA1ZGVcdTA1ZDVcdTA1
ZGMgXHUwNWUyXHUwNWQ1XHUwNWRlXHUwNWUxIiwKICAgICAgIndoeSI6ICJcdTA1ZGJcdTA1ZGVc
dTA1ZDQgXHUwNWU4XHUwNWQ1XHUwNWQ3XHUwNWQxIFx1MDVlNFx1MDVlMSBcdTA1ZGVcdTA1ZThc
dTA1ZDVcdTA1ZDVcdTA1ZDlcdTA1ZDdcdTA1ZDlcdTA1ZGQgXHUwNWQxXHUwNWRiXHUwNWRjIFx1
MDVlN1x1MDVlNlx1MDVkMSwgXHUwNWQ1XHUwNWRlXHUwNWQ0IFx1MDVkNlx1MDVkNCBcdTA1ZTJc
dTA1ZDVcdTA1ZGNcdTA1ZDQgXHUwNWQxXHUwNWU3XHUwNWU2XHUwNWQxIFx1MDVlMFx1MDVlYVx1
MDVkNVx1MDVlMFx1MDVkOVx1MDVkZCwgXHUwNWQwXHUwNWQ1XHUwNWQxXHUwNWQzXHUwNWRmIFx1
MDVkNVx1MDVkNlx1MDVlOFx1MDVkZC4gNDQxMDAgXHUwNWUyXHUwNWRkIHBjbTE2IFx1MDVkNFx1
MDVkNVx1MDVkMCA3MDYga2Jwcy4iLAogICAgICAibW9kZSI6ICJwb3dlciIsCiAgICAgICJyZWNv
cmQiOiB0cnVlLAogICAgICAic2V0dGxlX3MiOiAxNSwKICAgICAgImdlYXIiOiBbCiAgICAgICAg
Ilx1MDVlMVx1MDVlNFx1MDVlNyIsCiAgICAgICAgIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1
MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIChcdTA1ZDZcdTA1ZThcdTA1ZGQpIiwKICAgICAgICAi
XHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIgKFx1MDVk
ZVx1MDVlYVx1MDVkNykiLAogICAgICAgICJcdTA1ZThcdTA1ZGVcdTA1ZTdcdTA1ZDVcdTA1ZGMg
XHUwNWU5XHUwNWRjIEJCIgogICAgICBdLAogICAgICAic2V0dXAiOiBbCiAgICAgICAgIlx1MDVl
MVx1MDVlNFx1MDVlNyBcdTA1ZDNcdTA1ZThcdTA1ZGEgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4
XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEsIHttaWN9IDMwIFx1MDVlMVwiXHUwNWRlIFx1MDVk
ZVx1MDVkNFx1MDVlOFx1MDVkZVx1MDVlN1x1MDVkNVx1MDVkYyBcdTA1ZTlcdTA1ZGMgQkIsIHtk
b25nbGV9IFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZDBcdTA1ZDdcdTA1ZDMuIgogICAgICBdLAog
ICAgICAicGFyYW1zIjogewogICAgICAgICJsaW5rIjogImVzcG5vdyIsCiAgICAgICAgInNyYyI6
ICJtaWMiLAogICAgICAgICJjb2RlYyI6ICJwY20xNiIsCiAgICAgICAgImZyYW1lX21zIjogMjAs
CiAgICAgICAgInR4cHdyIjogMTQsCiAgICAgICAgImdhaW4iOiAxMgogICAgICB9LAogICAgICAi
c3dlZXAiOiB7CiAgICAgICAgImtleSI6ICJyYXRlIiwKICAgICAgICAidmFsdWVzIjogWwogICAg
ICAgICAgODAwMCwKICAgICAgICAgIDE2MDAwLAogICAgICAgICAgMjIwNTAsCiAgICAgICAgICAz
MjAwMCwKICAgICAgICAgIDQ0MTAwCiAgICAgICAgXQogICAgICB9LAogICAgICAic3RlcF9zIjog
MTAsCiAgICAgICJzaWduYWwiOiAic3dlZXAiLAogICAgICAibWV0cmljcyI6IFsKICAgICAgICAi
ZnIiLAogICAgICAgICJrYnBzIiwKICAgICAgICAibG9zc19wY3QiLAogICAgICAgICJkcm9wb3V0
cyIsCiAgICAgICAgImppdHRlcl9tcyIKICAgICAgXSwKICAgICAgIm1hbnVhbCI6IFsKICAgICAg
ICAibUFfYXZnIiwKICAgICAgICAiViIsCiAgICAgICAgInJhdGluZyIsCiAgICAgICAgIm5vdGVz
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
e21pY30gMzAgXHUwNWUxXCJcdTA1ZGUgXHUwNWRlXHUwNWQ1XHUwNWRjIFx1MDVkNFx1MDVlOFx1
MDVkZVx1MDVlN1x1MDVkNVx1MDVkYyBcdTA1ZTlcdTA1ZGMgQkIsIFx1MDVkN1x1MDVkNVx1MDVl
OCBcdTA1ZDRcdTA1ZGVcdTA1ZDlcdTA1ZTdcdTA1ZThcdTA1ZDVcdTA1ZTRcdTA1ZDVcdTA1ZGYg
XHUwNWU0XHUwNWQ1XHUwNWUwXHUwNWQ0IFx1MDVkY1x1MDVlOFx1MDVkZVx1MDVlN1x1MDVkNVx1
MDVkYy4gXHUwNWUyXHUwNWQ1XHUwNWU2XHUwNWRlXHUwNWVhIEJCIFx1MDVlMlx1MDVkYyA1MCUs
IFx1MDVkNVx1MDVkMFx1MDVkYyBcdTA1ZWFcdTA1ZTlcdTA1ZTBcdTA1ZDQgXHUwNWQwXHUwNWQ1
XHUwNWVhXHUwNWQ0IFx1MDVlMlx1MDVkMyBcdTA1ZTFcdTA1ZDVcdTA1ZTMgXHUwNWQ0XHUwNWQx
XHUwNWQzXHUwNWQ5XHUwNWU3XHUwNWQ0LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAg
ICAgIH0KICAgICAgXSwKICAgICAgImVhY2giOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQi
OiAiXHUwNWQxXHUwNWQ2XHUwNWRlXHUwNWRmIFx1MDVkNFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVk
OFx1MDVkNCBcdTA1ZDRcdTA1ZTFcdTA1ZWFcdTA1ZGJcdTA1ZGMgXHUwNWUyXHUwNWRjIFx1MDVk
ZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIFx1MDVkNVx1MDVk
Nlx1MDVkYlx1MDVkNVx1MDVlOCBcdTA1ZTJcdTA1ZThcdTA1ZGEgXHUwNWRlXHUwNWRlXHUwNWQ1
XHUwNWU2XHUwNWUyLiBcdTA1ZDFcdTA1ZTFcdTA1ZDVcdTA1ZTMgXHUwNWQ0XHUwNWU3XHUwNWRj
XHUwNWQzIFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNSAobUEpIFx1MDVkNVx1MDVkMFx1MDVlYSBc
dTA1ZDRcdTA1ZGVcdTA1ZWFcdTA1ZDcgXHUwNWRlXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUw
NWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIgKFYpLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0Igog
ICAgICAgIH0KICAgICAgXSwKICAgICAgImZpbmlzaCI6IFtdCiAgICB9LAogICAgewogICAgICAi
aWQiOiAiYzA2LWZyYW1lLW1zIiwKICAgICAgInN0YWdlIjogMywKICAgICAgInRpdGxlIjogIlx1
MDVkMlx1MDVkNVx1MDVkM1x1MDVkYyBcdTA1ZGVcdTA1ZTFcdTA1ZDJcdTA1ZThcdTA1ZWE6IFx1
MDVkMFx1MDVkNVx1MDVkMVx1MDVkM1x1MDVkZiwgXHUwNWU4XHUwNWQ5XHUwNWU2XHUwNWQ1XHUw
NWQzIFx1MDVkNVx1MDVkNFx1MDVlOVx1MDVkNFx1MDVkOVx1MDVkNCIsCiAgICAgICJ3aHkiOiAi
XHUwNWRlXHUwNWUxXHUwNWQyXHUwNWU4XHUwNWVhIFx1MDVlN1x1MDVlNlx1MDVlOFx1MDVkNCBc
dTA1ZTBcdTA1ZDVcdTA1ZWFcdTA1ZTBcdTA1ZWEgXHUwNWQ0XHUwNWU5XHUwNWQ0XHUwNWQ5XHUw
NWQ0IFx1MDVlN1x1MDVkOFx1MDVlMFx1MDVkNCBcdTA1ZDBcdTA1ZDFcdTA1ZGMgXHUwNWQ5XHUw
NWQ1XHUwNWVhXHUwNWU4IFx1MDVkN1x1MDVkMVx1MDVkOVx1MDVkY1x1MDVkNVx1MDVlYS4gXHUw
NWRlXHUwNWUxXHUwNWQyXHUwNWU4XHUwNWVhIFx1MDVkMFx1MDVlOFx1MDVkNVx1MDVkYlx1MDVk
NCBcdTA1ZDdcdTA1ZDVcdTA1ZTFcdTA1ZGJcdTA1ZWEgXHUwNWQwXHUwNWQxXHUwNWRjIFx1MDVk
Ylx1MDVkYyBcdTA1ZDBcdTA1ZDVcdTA1ZDFcdTA1ZDNcdTA1ZGYgXHUwNWRlXHUwNWQ1XHUwNWQ3
XHUwNWU3IFx1MDVkOVx1MDVkNVx1MDVlYVx1MDVlOCBcdTA1ZDBcdTA1ZDVcdTA1ZDNcdTA1ZDlc
dTA1ZDUuIFx1MDVlN1x1MDVkNVx1MDVkMVx1MDVlMiBcdTA1ZDBcdTA1ZWEgZnJhbWVfbXMuIiwK
ICAgICAgIm1vZGUiOiAicG93ZXIiLAogICAgICAicmVjb3JkIjogdHJ1ZSwKICAgICAgInNldHRs
ZV9zIjogMTUsCiAgICAgICJnZWFyIjogWwogICAgICAgICJcdTA1ZTFcdTA1ZTRcdTA1ZTciLAog
ICAgICAgICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTgg
QSAoXHUwNWQ2XHUwNWU4XHUwNWRkKSIsCiAgICAgICAgIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVk
OFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIChcdTA1ZGVcdTA1ZWFcdTA1ZDcpIiwKICAgICAg
ICAiXHUwNWU4XHUwNWRlXHUwNWU3XHUwNWQ1XHUwNWRjIFx1MDVlOVx1MDVkYyBCQiIKICAgICAg
XSwKICAgICAgInNldHVwIjogWwogICAgICAgICJcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUwNWQzXHUw
NWU4XHUwNWRhIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVl
OCBBLCB7bWljfSAzMCBcdTA1ZTFcIlx1MDVkZSBcdTA1ZGVcdTA1ZDRcdTA1ZThcdTA1ZGVcdTA1
ZTdcdTA1ZDVcdTA1ZGMgXHUwNWU5XHUwNWRjIEJCLCBcdTA1ZTdcdTA1ZGNcdTA1ZDlcdTA1ZTdc
dTA1ZDlcdTA1ZGQuIgogICAgICBdLAogICAgICAicGFyYW1zIjogewogICAgICAgICJsaW5rIjog
ImVzcG5vdyIsCiAgICAgICAgInNyYyI6ICJtaWMiLAogICAgICAgICJyYXRlIjogMTYwMDAsCiAg
ICAgICAgImNvZGVjIjogImFkcGNtIiwKICAgICAgICAidHhwd3IiOiAxNCwKICAgICAgICAiZ2Fp
biI6IDEyCiAgICAgIH0sCiAgICAgICJzd2VlcCI6IHsKICAgICAgICAia2V5IjogImZyYW1lX21z
IiwKICAgICAgICAidmFsdWVzIjogWwogICAgICAgICAgMTAsCiAgICAgICAgICAyMCwKICAgICAg
ICAgIDQwLAogICAgICAgICAgNjAKICAgICAgICBdCiAgICAgIH0sCiAgICAgICJzdGVwX3MiOiAx
NSwKICAgICAgInNpZ25hbCI6ICJjbGlja3MiLAogICAgICAibWV0cmljcyI6IFsKICAgICAgICAi
bGF0ZW5jeV9tcyIsCiAgICAgICAgImxvc3NfcGN0IiwKICAgICAgICAiZHJvcG91dHMiLAogICAg
ICAgICJkcm9wb3V0X21heF9tcyIsCiAgICAgICAgImppdHRlcl9tcyIsCiAgICAgICAgImticHMi
CiAgICAgIF0sCiAgICAgICJtYW51YWwiOiBbCiAgICAgICAgIm1BX2F2ZyIsCiAgICAgICAgIlYi
LAogICAgICAgICJub3RlcyIKICAgICAgXSwKICAgICAgInByZXAiOiBbCiAgICAgICAgewogICAg
ICAgICAgInRleHQiOiAiXHUwNWRiXHUwNWQxXHUwNWQ0IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1
ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChPVVRQVVQgT0ZG
KS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAg
ICAgICJ0ZXh0IjogIlx1MDVkYlx1MDVkNVx1MDVkNVx1MDVkZiBcdTA1ZDFcdTA1ZTFcdTA1ZTRc
dTA1ZTcgMy45MCBWIFx1MDVkNVx1MDVkNFx1MDVkMlx1MDVkMVx1MDVkY1x1MDVlYSBcdTA1ZDZc
dTA1ZThcdTA1ZGQgMC41MCBBLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0s
CiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUw
NWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEE6IFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNc
dTA1ZDVcdTA1ZGQgXHUwNWRjXHUwNWU5XHUwNWU3XHUwNWUyIG1BLCBcdTA1ZDdcdTA1ZDVcdTA1
ZDggXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVkY1x1MDVlOVx1MDVlN1x1MDVlMiBDT00u
IFx1MDVkN1x1MDVkNVx1MDVkMlx1MDVkNCBcdTA1ZTJcdTA1ZGMgbUEgREMuIiwKICAgICAgICAg
ICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJc
dTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVlOVx1MDVkYyBc
dTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKCspIFx1MDVkMFx1MDVkYyBcdTA1ZTlcdTA1ZTdcdTA1
ZTIgbUEgXHUwNWU5XHUwNWRjIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1
MDVkOFx1MDVlOCBBLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAg
ICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkZS1DT00gXHUw
NWU5XHUwNWRjIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVl
OCBBIFx1MDVkMFx1MDVkYyBcdTA1ZTRcdTA1ZDMgQkFUKyBcdTA1ZDFcdTA1ZDJcdTA1ZDEge21p
Y30uIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAg
ICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4
IFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKFx1MjIxMikgXHUwNWQwXHUw
NWRjIFx1MDVlNFx1MDVkMyBCQVRcdTIyMTIgXHUwNWQxXHUwNWQyXHUwNWQxIHttaWN9LiIsCiAg
ICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRl
eHQiOiAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEI6
IFx1MDVkN1x1MDVkNVx1MDVkMlx1MDVkNCBcdTA1ZTJcdTA1ZGMgViBEQy4gXHUwNWQ3XHUwNWQ1
XHUwNWQ4IFx1MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZTJcdTA1ZGMgQkFUKywgXHUwNWQ3
XHUwNWQ1XHUwNWQ4IFx1MDVlOVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZTJcdTA1ZGMgQkFUXHUy
MjEyIFx1MDVlOVx1MDVkYyB7bWljfS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAg
ICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVkM1x1MDVkMCBcdTA1
ZTlcdTA1ZDRcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWQ0XHUwNWQ3XHUwNWVhXHUwNWQ1XHUwNWRh
IFx1MDVkZVx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZDBcdTA1ZWEge21pY30gXHUwNWRjLUJCLiIs
CiAgICAgICAgICAid2FpdCI6ICJuZXh0IiwKICAgICAgICAgICJjYWJsZSI6ICJjdXQiCiAgICAg
ICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDBcdTA1ZGQgXHUwNWRiXHUw
NWQxXHUwNWRjIFVTQiBcdTA1ZGVcdTA1ZDdcdTA1ZDVcdTA1ZDFcdTA1ZTggXHUwNWRjLXttaWN9
LCBcdTA1ZTBcdTA1ZWFcdTA1ZTcgXHUwNWQwXHUwNWQ1XHUwNWVhXHUwNWQ1LiIsCiAgICAgICAg
ICAid2FpdCI6ICJtaWNfdXNiX29mZiIsCiAgICAgICAgICAiY2FibGUiOiAicmVndWxhciIKICAg
ICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVkM1x1MDVkY1x1
MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1
MDVlMVx1MDVlNFx1MDVlNyAoT1VUUFVUIE9OKS4gXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUw
NWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIgXHUwNWU2XHUwNWU4XHUwNWQ5XHUwNWRhIFx1MDVkY1x1
MDVkNFx1MDVlOFx1MDVkMFx1MDVkNVx1MDVlYSAzLjg1IFx1MDVlMlx1MDVkMyAzLjk1IFYuIiwK
ICAgICAgICAgICJ3YWl0IjogIm1pY191c2Jfb24iLAogICAgICAgICAgImNhYmxlIjogImN1dCIK
ICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVkM1x1MDVk
Y1x1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVk
NFx1MDVlMVx1MDVlNFx1MDVlNyAoT1VUUFVUIE9OKS4gXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4
XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIgXHUwNWU2XHUwNWU4XHUwNWQ5XHUwNWRhIFx1MDVk
Y1x1MDVkNFx1MDVlOFx1MDVkMFx1MDVkNVx1MDVlYSAzLjg1IFx1MDVlMlx1MDVkMyAzLjk1IFYu
IiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiLAogICAgICAgICAgImNhYmxlIjogInJlZ3VsYXIi
CiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZTBcdTA1
ZDcgXHUwNWQwXHUwNWVhIHttaWN9IDMwIFx1MDVlMVwiXHUwNWRlIFx1MDVkZVx1MDVkNVx1MDVk
YyBcdTA1ZDRcdTA1ZThcdTA1ZGVcdTA1ZTdcdTA1ZDVcdTA1ZGMgXHUwNWU5XHUwNWRjIEJCLCBc
dTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWQ0XHUwNWRlXHUwNWQ5XHUwNWU3XHUwNWU4XHUwNWQ1XHUw
NWU0XHUwNWQ1XHUwNWRmIFx1MDVlNFx1MDVkNVx1MDVlMFx1MDVkNCBcdTA1ZGNcdTA1ZThcdTA1
ZGVcdTA1ZTdcdTA1ZDVcdTA1ZGMuIFx1MDVlMlx1MDVkNVx1MDVlNlx1MDVkZVx1MDVlYSBCQiBc
dTA1ZTJcdTA1ZGMgNTAlLCBcdTA1ZDVcdTA1ZDBcdTA1ZGMgXHUwNWVhXHUwNWU5XHUwNWUwXHUw
NWQ0IFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNCBcdTA1ZTJcdTA1ZDMgXHUwNWUxXHUwNWQ1XHUw
NWUzIFx1MDVkNFx1MDVkMVx1MDVkM1x1MDVkOVx1MDVlN1x1MDVkNC4iLAogICAgICAgICAgIndh
aXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJlYWNoIjogWwogICAgICAgIHsK
ICAgICAgICAgICJ0ZXh0IjogIlx1MDVkMFx1MDVkYyBcdTA1ZWFcdTA1ZDZcdTA1ZDlcdTA1ZDYg
XHUwNWQzXHUwNWQxXHUwNWU4IFx1MDVkMVx1MDVkNlx1MDVkZVx1MDVkZiBcdTA1ZDRcdTA1ZDRc
dTA1ZTdcdTA1ZGNcdTA1ZDhcdTA1ZDQuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAg
ICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDFcdTA1ZDZcdTA1ZGVcdTA1
ZGYgXHUwNWQ0XHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQ4XHUwNWQ0IFx1MDVkNFx1MDVlMVx1MDVl
YVx1MDVkYlx1MDVkYyBcdTA1ZTJcdTA1ZGMgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5
XHUwNWRlXHUwNWQ4XHUwNWU4IEEgXHUwNWQ1XHUwNWQ2XHUwNWRiXHUwNWQ1XHUwNWU4IFx1MDVl
Mlx1MDVlOFx1MDVkYSBcdTA1ZGVcdTA1ZGVcdTA1ZDVcdTA1ZTZcdTA1ZTIuIFx1MDVkMVx1MDVl
MVx1MDVkNVx1MDVlMyBcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDMgXHUwNWQwXHUwNWQ1XHUwNWVh
XHUwNWQ1IChtQSkgXHUwNWQ1XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVkZVx1MDVlYVx1MDVkNyBc
dTA1ZGVcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiAo
VikuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfQogICAgICBdLAogICAgICAi
ZmluaXNoIjogW10KICAgIH0sCiAgICB7CiAgICAgICJpZCI6ICJjMDctY3B1LW1oei1zdHJlYW0i
LAogICAgICAic3RhZ2UiOiAzLAogICAgICAidGl0bGUiOiAiXHUwNWVhXHUwNWQzXHUwNWU4IENQ
VSBcdTA1ZDFcdTA1ZDZcdTA1ZGVcdTA1ZGYgXHUwNWU5XHUwNWQ5XHUwNWQzXHUwNWQ1XHUwNWU4
IiwKICAgICAgIndoeSI6ICJcdTA1ZDRcdTA1ZDBcdTA1ZGQgODAgTUh6IFx1MDVkZVx1MDVlMVx1
MDVlNFx1MDVkOVx1MDVlNyBcdTA1ZGNcdTA1ZTdcdTA1ZDlcdTA1ZDNcdTA1ZDVcdTA1ZDMgXHUw
NWQ1XHUwNWRjXHUwNWU4XHUwNWQzXHUwNWQ5XHUwNWQ1IFx1MDVkMVx1MDVkY1x1MDVkOSBcdTA1
ZDBcdTA1ZDVcdTA1ZDFcdTA1ZDNcdTA1ZGYsIFx1MDVkNVx1MDVkYlx1MDVkZVx1MDVkNCBcdTA1
ZDZcdTA1ZDQgXHUwNWQ3XHUwNWQ1XHUwNWUxXHUwNWRhIFx1MDVkMVx1MDVkNlx1MDVlOFx1MDVk
ZCBcdTA1ZDFcdTA1ZTlcdTA1ZDlcdTA1ZDNcdTA1ZDVcdTA1ZTggXHUwNWQwXHUwNWRlXHUwNWQ5
XHUwNWVhXHUwNWQ5LiIsCiAgICAgICJtb2RlIjogInBvd2VyIiwKICAgICAgInJlY29yZCI6IHRy
dWUsCiAgICAgICJzZXR0bGVfcyI6IDE1LAogICAgICAiZ2VhciI6IFsKICAgICAgICAiXHUwNWUx
XHUwNWU0XHUwNWU3IiwKICAgICAgICAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUw
NWRlXHUwNWQ4XHUwNWU4IEEgKFx1MDVkNlx1MDVlOFx1MDVkZCkiLAogICAgICAgICJcdTA1ZGVc
dTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiAoXHUwNWRlXHUwNWVh
XHUwNWQ3KSIKICAgICAgXSwKICAgICAgInNldHVwIjogWwogICAgICAgICJcdTA1ZTFcdTA1ZTRc
dTA1ZTcgXHUwNWQzXHUwNWU4XHUwNWRhIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1
MDVkZVx1MDVkOFx1MDVlOCBBLCB7ZG9uZ2xlfSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWQwXHUw
NWQ3XHUwNWQzLCBcdTA1ZDhcdTA1ZDVcdTA1ZGYgXHUwNWU0XHUwNWUwXHUwNWQ5XHUwNWRlXHUw
NWQ5IFx1MDVkMS1BRFBDTS4iCiAgICAgIF0sCiAgICAgICJwYXJhbXMiOiB7CiAgICAgICAgImxp
bmsiOiAiZXNwbm93IiwKICAgICAgICAic3JjIjogInRvbmUiLAogICAgICAgICJyYXRlIjogMTYw
MDAsCiAgICAgICAgImNvZGVjIjogImFkcGNtIiwKICAgICAgICAiZnJhbWVfbXMiOiAyMCwKICAg
ICAgICAidHhwd3IiOiAxNAogICAgICB9LAogICAgICAic3dlZXAiOiB7CiAgICAgICAgImtleSI6
ICJjcHUiLAogICAgICAgICJ2YWx1ZXMiOiBbCiAgICAgICAgICA4MCwKICAgICAgICAgIDE2MCwK
ICAgICAgICAgIDI0MAogICAgICAgIF0KICAgICAgfSwKICAgICAgInN0ZXBfcyI6IDE1LAogICAg
ICAic2lnbmFsIjogIm5vbmUiLAogICAgICAibWV0cmljcyI6IFsKICAgICAgICAibG9zc19wY3Qi
LAogICAgICAgICJkcm9wb3V0cyIsCiAgICAgICAgImppdHRlcl9tcyIsCiAgICAgICAgInNucl9k
YiIsCiAgICAgICAgInRlbXBfYyIsCiAgICAgICAgImhlYXAiCiAgICAgIF0sCiAgICAgICJtYW51
YWwiOiBbCiAgICAgICAgIm1BX2F2ZyIsCiAgICAgICAgIlYiLAogICAgICAgICJub3RlcyIKICAg
ICAgXSwKICAgICAgInByZXAiOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRi
XHUwNWQxXHUwNWQ0IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEg
XHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChPVVRQVVQgT0ZGKS4iLAogICAgICAgICAgIndhaXQi
OiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkYlx1
MDVkNVx1MDVkNVx1MDVkZiBcdTA1ZDFcdTA1ZTFcdTA1ZTRcdTA1ZTcgMy45MCBWIFx1MDVkNVx1
MDVkNFx1MDVkMlx1MDVkMVx1MDVkY1x1MDVlYSBcdTA1ZDZcdTA1ZThcdTA1ZGQgMC41MCBBLiIs
CiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAg
InRleHQiOiAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4
IEE6IFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWRjXHUw
NWU5XHUwNWU3XHUwNWUyIG1BLCBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWU5XHUwNWQ3XHUwNWQ1
XHUwNWU4IFx1MDVkY1x1MDVlOVx1MDVlN1x1MDVlMiBDT00uIFx1MDVkN1x1MDVkNVx1MDVkMlx1
MDVkNCBcdTA1ZTJcdTA1ZGMgbUEgREMuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAg
ICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUw
NWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1
ZTcgKCspIFx1MDVkMFx1MDVkYyBcdTA1ZTlcdTA1ZTdcdTA1ZTIgbUEgXHUwNWU5XHUwNWRjIFx1
MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBLiIsCiAgICAg
ICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQi
OiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkZS1DT00gXHUwNWU5XHUwNWRjIFx1MDVkZVx1MDVk
NVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIFx1MDVkMFx1MDVkYyBcdTA1
ZTRcdTA1ZDMgQkFUKyBcdTA1ZDFcdTA1ZDJcdTA1ZDEge21pY30uIiwKICAgICAgICAgICJ3YWl0
IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdc
dTA1ZDVcdTA1ZDggXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVlOVx1MDVkYyBcdTA1ZDRc
dTA1ZTFcdTA1ZTRcdTA1ZTcgKFx1MjIxMikgXHUwNWQwXHUwNWRjIFx1MDVlNFx1MDVkMyBCQVRc
dTIyMTIgXHUwNWQxXHUwNWQyXHUwNWQxIHttaWN9LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0
IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRlXHUwNWQ1XHUw
NWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEI6IFx1MDVkN1x1MDVkNVx1MDVkMlx1
MDVkNCBcdTA1ZTJcdTA1ZGMgViBEQy4gXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkMFx1MDVkM1x1
MDVkNVx1MDVkZCBcdTA1ZTJcdTA1ZGMgQkFUKywgXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVlOVx1
MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZTJcdTA1ZGMgQkFUXHUyMjEyIFx1MDVlOVx1MDVkYyB7bWlj
fS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAg
ICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVkM1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZGJcdTA1ZDFc
dTA1ZGMgXHUwNWQ0XHUwNWQ3XHUwNWVhXHUwNWQ1XHUwNWRhIFx1MDVkZVx1MDVkN1x1MDVkMVx1
MDVlOCBcdTA1ZDBcdTA1ZWEge21pY30gXHUwNWRjLUJCLiIsCiAgICAgICAgICAid2FpdCI6ICJu
ZXh0IiwKICAgICAgICAgICJjYWJsZSI6ICJjdXQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAg
ICAgICAidGV4dCI6ICJcdTA1ZDBcdTA1ZGQgXHUwNWRiXHUwNWQxXHUwNWRjIFVTQiBcdTA1ZGVc
dTA1ZDdcdTA1ZDVcdTA1ZDFcdTA1ZTggXHUwNWRjLXttaWN9LCBcdTA1ZTBcdTA1ZWFcdTA1ZTcg
XHUwNWQwXHUwNWQ1XHUwNWVhXHUwNWQ1LiIsCiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29m
ZiIsCiAgICAgICAgICAiY2FibGUiOiAicmVndWxhciIKICAgICAgICB9LAogICAgICAgIHsKICAg
ICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVkM1x1MDVkY1x1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUw
NWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoT1VU
UFVUIE9OKS4gXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4
IEIgXHUwNWU2XHUwNWU4XHUwNWQ5XHUwNWRhIFx1MDVkY1x1MDVkNFx1MDVlOFx1MDVkMFx1MDVk
NVx1MDVlYSAzLjg1IFx1MDVlMlx1MDVkMyAzLjk1IFYuIiwKICAgICAgICAgICJ3YWl0IjogIm1p
Y191c2Jfb24iLAogICAgICAgICAgImNhYmxlIjogImN1dCIKICAgICAgICB9LAogICAgICAgIHsK
ICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVkM1x1MDVkY1x1MDVlNyBcdTA1ZDBcdTA1ZWEg
XHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAo
T1VUUFVUIE9OKS4gXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUw
NWU4IEIgXHUwNWU2XHUwNWU4XHUwNWQ5XHUwNWRhIFx1MDVkY1x1MDVkNFx1MDVlOFx1MDVkMFx1
MDVkNVx1MDVlYSAzLjg1IFx1MDVlMlx1MDVkMyAzLjk1IFYuIiwKICAgICAgICAgICJ3YWl0Ijog
Im5leHQiLAogICAgICAgICAgImNhYmxlIjogInJlZ3VsYXIiCiAgICAgICAgfSwKICAgICAgICB7
CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZTBcdTA1ZDcgXHUwNWQwXHUwNWVhIHttaWN9
IDEgXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkZS17ZG9uZ2xlfSwgXHUwNWU5XHUwNWUwXHUwNWQ5
XHUwNWQ0XHUwNWRkIFx1MDVlMlx1MDVkYyBcdTA1ZDRcdTA1ZTlcdTA1ZDVcdTA1ZGNcdTA1ZDdc
dTA1ZGYsIFx1MDVkMVx1MDVkY1x1MDVkOSBcdTA1ZDdcdTA1ZTRcdTA1ZTZcdTA1ZDlcdTA1ZGQg
XHUwNWQxXHUwNWQ5XHUwNWUwXHUwNWQ5XHUwNWQ0XHUwNWRkLiIsCiAgICAgICAgICAid2FpdCI6
ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImVhY2giOiBbCiAgICAgICAgewogICAg
ICAgICAgInRleHQiOiAiXHUwNWQxXHUwNWQ2XHUwNWRlXHUwNWRmIFx1MDVkNFx1MDVkNFx1MDVl
N1x1MDVkY1x1MDVkOFx1MDVkNCBcdTA1ZDRcdTA1ZTFcdTA1ZWFcdTA1ZGJcdTA1ZGMgXHUwNWUy
XHUwNWRjIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBB
IFx1MDVkNVx1MDVkNlx1MDVkYlx1MDVkNVx1MDVlOCBcdTA1ZTJcdTA1ZThcdTA1ZGEgXHUwNWRl
XHUwNWRlXHUwNWQ1XHUwNWU2XHUwNWUyLiBcdTA1ZDFcdTA1ZTFcdTA1ZDVcdTA1ZTMgXHUwNWQ0
XHUwNWU3XHUwNWRjXHUwNWQzIFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNSAobUEpIFx1MDVkNVx1
MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZGVcdTA1ZWFcdTA1ZDcgXHUwNWRlXHUwNWRlXHUwNWQ1XHUw
NWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIgKFYpLiIsCiAgICAgICAgICAid2Fp
dCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImZpbmlzaCI6IFtdCiAgICB9LAog
ICAgewogICAgICAiaWQiOiAicjAxLWxpbmstY29tcGFyZSIsCiAgICAgICJzdGFnZSI6IDQsCiAg
ICAgICJ0aXRsZSI6ICJcdTA1ZDRcdTA1ZTlcdTA1ZDVcdTA1ZDVcdTA1ZDBcdTA1ZWEgXHUwNWU3
XHUwNWQ5XHUwNWU5XHUwNWQ1XHUwNWU4OiBFU1AtTk9XIC8gVURQIC8gVENQIC8gQkxFIiwKICAg
ICAgIndoeSI6ICJcdTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDUgXHUwNWQwXHUwNWQ1XHUwNWQzXHUw
NWQ5XHUwNWQ1IChBRFBDTSAxNmssIDY0IGticHMpIFx1MDVlMlx1MDVkYyBcdTA1ZDBcdTA1ZThc
dTA1ZDFcdTA1ZTJcdTA1ZWEgXHUwNWQ0XHUwNWU3XHUwNWQ5XHUwNWU5XHUwNWQ1XHUwNWU4XHUw
NWQ5XHUwNWRkOiBcdTA1ZDBcdTA1ZDVcdTA1ZDFcdTA1ZDNcdTA1ZGYsIFx1MDVlOFx1MDVkOVx1
MDVlNlx1MDVkNVx1MDVkMywgXHUwNWQ0XHUwNWU5XHUwNWQ0XHUwNWQ5XHUwNWQ0IFx1MDVkNVx1
MDVkNlx1MDVlOFx1MDVkZCBcdTA1ZDZcdTA1ZDQgXHUwNWRjXHUwNWU2XHUwNWQzIFx1MDVkNlx1
MDVkNC4gXHUwNWQ2XHUwNWQ1IFx1MDVkNFx1MDVkNFx1MDVkN1x1MDVkY1x1MDVkOFx1MDVkNCBc
dTA1ZDRcdTA1ZGVcdTA1ZThcdTA1ZGJcdTA1ZDZcdTA1ZDlcdTA1ZWEgXHUwNWQwXHUwNWQ5XHUw
NWQ2XHUwNWQ0IFx1MDVlN1x1MDVkOVx1MDVlOVx1MDVkNVx1MDVlOCBcdTA1ZGNcdTA1ZDFcdTA1
ZDdcdTA1ZDVcdTA1ZTguIiwKICAgICAgIm1vZGUiOiAicG93ZXIiLAogICAgICAicmVjb3JkIjog
dHJ1ZSwKICAgICAgInNldHRsZV9zIjogMTUsCiAgICAgICJnZWFyIjogWwogICAgICAgICJcdTA1
ZTFcdTA1ZTRcdTA1ZTciLAogICAgICAgICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlc
dTA1ZGVcdTA1ZDhcdTA1ZTggQSAoXHUwNWQ2XHUwNWU4XHUwNWRkKSIsCiAgICAgICAgIlx1MDVk
ZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIChcdTA1ZGVcdTA1
ZWFcdTA1ZDcpIgogICAgICBdLAogICAgICAic2V0dXAiOiBbCiAgICAgICAgIlx1MDVlMVx1MDVl
NFx1MDVlNyBcdTA1ZDNcdTA1ZThcdTA1ZGEgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5
XHUwNWRlXHUwNWQ4XHUwNWU4IEEsIHtkb25nbGV9IFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZDBc
dTA1ZDdcdTA1ZDMsIFx1MDVkOFx1MDVkNVx1MDVkZiBcdTA1ZTRcdTA1ZTBcdTA1ZDlcdTA1ZGVc
dTA1ZDkuIgogICAgICBdLAogICAgICAicGFyYW1zIjogewogICAgICAgICJzcmMiOiAidG9uZSIs
CiAgICAgICAgInJhdGUiOiAxNjAwMCwKICAgICAgICAiY29kZWMiOiAiYWRwY20iLAogICAgICAg
ICJmcmFtZV9tcyI6IDIwLAogICAgICAgICJ0eHB3ciI6IDE0LAogICAgICAgICJjaCI6IDYsCiAg
ICAgICAgImJsZV9waHkiOiAiMm0iLAogICAgICAgICJ3aWZpX3BzIjogIm5vbmUiCiAgICAgIH0s
CiAgICAgICJzd2VlcCI6IHsKICAgICAgICAia2V5IjogImxpbmsiLAogICAgICAgICJ2YWx1ZXMi
OiBbCiAgICAgICAgICAiZXNwbm93IiwKICAgICAgICAgICJ1ZHAiLAogICAgICAgICAgInRjcCIs
CiAgICAgICAgICAiYmxlIgogICAgICAgIF0KICAgICAgfSwKICAgICAgInN0ZXBfcyI6IDIwLAog
ICAgICAic2lnbmFsIjogIm5vbmUiLAogICAgICAibWV0cmljcyI6IFsKICAgICAgICAibG9zc19w
Y3QiLAogICAgICAgICJkcm9wb3V0cyIsCiAgICAgICAgImRyb3BvdXRfbWF4X21zIiwKICAgICAg
ICAiaml0dGVyX21zIiwKICAgICAgICAia2JwcyIsCiAgICAgICAgInJ0dF9tcyIsCiAgICAgICAg
InJzc2lfYXZnIgogICAgICBdLAogICAgICAibWFudWFsIjogWwogICAgICAgICJtQV9hdmciLAog
ICAgICAgICJWIiwKICAgICAgICAibm90ZXMiCiAgICAgIF0sCiAgICAgICJwcmVwIjogWwogICAg
ICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkYlx1MDVkMVx1MDVkNCBcdTA1ZDBcdTA1ZWEg
XHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAo
T1VUUFVUIE9GRikuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAg
ICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGJcdTA1ZDVcdTA1ZDVcdTA1ZGYgXHUwNWQxXHUw
NWUxXHUwNWU0XHUwNWU3IDMuOTAgViBcdTA1ZDVcdTA1ZDRcdTA1ZDJcdTA1ZDFcdTA1ZGNcdTA1
ZWEgXHUwNWQ2XHUwNWU4XHUwNWRkIDAuNTAgQS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIK
ICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkZVx1MDVkNVx1MDVk
Y1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBOiBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUw
NWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVkY1x1MDVlOVx1MDVlN1x1MDVlMiBtQSwgXHUwNWQ3
XHUwNWQ1XHUwNWQ4IFx1MDVlOVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZGNcdTA1ZTlcdTA1ZTdc
dTA1ZTIgQ09NLiBcdTA1ZDdcdTA1ZDVcdTA1ZDJcdTA1ZDQgXHUwNWUyXHUwNWRjIG1BIERDLiIs
CiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAg
InRleHQiOiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1
ZTlcdTA1ZGMgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3ICgrKSBcdTA1ZDBcdTA1ZGMgXHUwNWU5
XHUwNWU3XHUwNWUyIG1BIFx1MDVlOVx1MDVkYyBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1
ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAg
ICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1
ZGUtQ09NIFx1MDVlOVx1MDVkYyBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVc
dTA1ZDhcdTA1ZTggQSBcdTA1ZDBcdTA1ZGMgXHUwNWU0XHUwNWQzIEJBVCsgXHUwNWQxXHUwNWQy
XHUwNWQxIHttaWN9LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAg
ICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVlOVx1MDVkN1x1
MDVkNVx1MDVlOCBcdTA1ZTlcdTA1ZGMgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChcdTIyMTIp
IFx1MDVkMFx1MDVkYyBcdTA1ZTRcdTA1ZDMgQkFUXHUyMjEyIFx1MDVkMVx1MDVkMlx1MDVkMSB7
bWljfS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAg
ICAgICAgICJ0ZXh0IjogIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVk
OFx1MDVlOCBCOiBcdTA1ZDdcdTA1ZDVcdTA1ZDJcdTA1ZDQgXHUwNWUyXHUwNWRjIFYgREMuIFx1
MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWUyXHUwNWRjIEJB
VCssIFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWUyXHUw
NWRjIEJBVFx1MjIxMiBcdTA1ZTlcdTA1ZGMge21pY30uIiwKICAgICAgICAgICJ3YWl0IjogIm5l
eHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNc
dTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWRiXHUwNWQxXHUwNWRjIFx1MDVkNFx1MDVkN1x1MDVlYVx1
MDVkNVx1MDVkYSBcdTA1ZGVcdTA1ZDdcdTA1ZDFcdTA1ZTggXHUwNWQwXHUwNWVhIHttaWN9IFx1
MDVkYy1CQi4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIsCiAgICAgICAgICAiY2FibGUiOiAi
Y3V0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQwXHUwNWRk
IFx1MDVkYlx1MDVkMVx1MDVkYyBVU0IgXHUwNWRlXHUwNWQ3XHUwNWQ1XHUwNWQxXHUwNWU4IFx1
MDVkYy17bWljfSwgXHUwNWUwXHUwNWVhXHUwNWU3IFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNS4i
LAogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vZmYiLAogICAgICAgICAgImNhYmxlIjogInJl
Z3VsYXIiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1
ZDNcdTA1ZGNcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVl
YSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBPTikuIFx1MDVkZVx1MDVkNVx1MDVk
Y1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIFx1MDVlNlx1MDVlOFx1MDVkOVx1MDVk
YSBcdTA1ZGNcdTA1ZDRcdTA1ZThcdTA1ZDBcdTA1ZDVcdTA1ZWEgMy44NSBcdTA1ZTJcdTA1ZDMg
My45NSBWLiIsCiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29uIiwKICAgICAgICAgICJjYWJs
ZSI6ICJjdXQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRc
dTA1ZDNcdTA1ZGNcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1
MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBPTikuIFx1MDVkZVx1MDVkNVx1
MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIFx1MDVlNlx1MDVlOFx1MDVkOVx1
MDVkYSBcdTA1ZGNcdTA1ZDRcdTA1ZThcdTA1ZDBcdTA1ZDVcdTA1ZWEgMy44NSBcdTA1ZTJcdTA1
ZDMgMy45NSBWLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IiwKICAgICAgICAgICJjYWJsZSI6
ICJyZWd1bGFyIgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0
XHUwNWUwXHUwNWQ3IFx1MDVkMFx1MDVlYSB7bWljfSAxIFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1
ZGUte2RvbmdsZX0sIFx1MDVlOVx1MDVlMFx1MDVkOVx1MDVkNFx1MDVkZCBcdTA1ZTJcdTA1ZGMg
XHUwNWQ0XHUwNWU5XHUwNWQ1XHUwNWRjXHUwNWQ3XHUwNWRmLCBcdTA1ZDFcdTA1ZGNcdTA1ZDkg
XHUwNWQ3XHUwNWU0XHUwNWU2XHUwNWQ5XHUwNWRkIFx1MDVkMVx1MDVkOVx1MDVlMFx1MDVkOVx1
MDVkNFx1MDVkZC4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0s
CiAgICAgICJlYWNoIjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkMVx1MDVk
Nlx1MDVkZVx1MDVkZiBcdTA1ZDRcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDhcdTA1ZDQgXHUwNWQ0
XHUwNWUxXHUwNWVhXHUwNWRiXHUwNWRjIFx1MDVlMlx1MDVkYyBcdTA1ZGVcdTA1ZDVcdTA1ZGNc
dTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZDVcdTA1ZDZcdTA1ZGJcdTA1ZDVc
dTA1ZTggXHUwNWUyXHUwNWU4XHUwNWRhIFx1MDVkZVx1MDVkZVx1MDVkNVx1MDVlNlx1MDVlMi4g
XHUwNWQxXHUwNWUxXHUwNWQ1XHUwNWUzIFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkMyBcdTA1ZDBc
dTA1ZDVcdTA1ZWFcdTA1ZDUgKG1BKSBcdTA1ZDVcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWRlXHUw
NWVhXHUwNWQ3IFx1MDVkZVx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVk
OFx1MDVlOCBCIChWKS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAg
IF0sCiAgICAgICJmaW5pc2giOiBbXQogICAgfSwKICAgIHsKICAgICAgImlkIjogInIwMi1saW5r
LXBjbTE2LWxvYWQiLAogICAgICAic3RhZ2UiOiA0LAogICAgICAidGl0bGUiOiAiXHUwNWU3XHUw
NWQ5XHUwNWU5XHUwNWQ1XHUwNWU4XHUwNWQ5XHUwNWRkIFx1MDVlYVx1MDVkN1x1MDVlYSBcdTA1
ZTJcdTA1ZDVcdTA1ZGVcdTA1ZTE6IHBjbTE2IDE2ayAoMjU2IGticHMpIiwKICAgICAgIndoeSI6
ICJcdTA1ZTRcdTA1ZDkgNCBcdTA1ZTBcdTA1ZWFcdTA1ZDVcdTA1ZTBcdTA1ZDlcdTA1ZGQgXHUw
NWRlLXIwMS4gXHUwNWRlXHUwNWU4XHUwNWQwXHUwNWQ0IFx1MDVkMFx1MDVkOVx1MDVkNlx1MDVk
NCBcdTA1ZTdcdTA1ZDlcdTA1ZTlcdTA1ZDVcdTA1ZTggXHUwNWUwXHUwNWU5XHUwNWQxXHUwNWU4
IFx1MDVlOFx1MDVkMFx1MDVlOVx1MDVkNVx1MDVkZiBcdTA1ZGJcdTA1ZTlcdTA1ZTdcdTA1ZTZc
dTA1ZDEgXHUwNWQ0XHUwNWUwXHUwNWVhXHUwNWQ1XHUwNWUwXHUwNWQ5XHUwNWRkIFx1MDVlMlx1
MDVkNVx1MDVkY1x1MDVkNC4iLAogICAgICAibW9kZSI6ICJwb3dlciIsCiAgICAgICJyZWNvcmQi
OiB0cnVlLAogICAgICAic2V0dGxlX3MiOiAxNSwKICAgICAgImdlYXIiOiBbCiAgICAgICAgIlx1
MDVlMVx1MDVlNFx1MDVlNyIsCiAgICAgICAgIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVk
OVx1MDVkZVx1MDVkOFx1MDVlOCBBIChcdTA1ZDZcdTA1ZThcdTA1ZGQpIiwKICAgICAgICAiXHUw
NWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIgKFx1MDVkZVx1
MDVlYVx1MDVkNykiCiAgICAgIF0sCiAgICAgICJzZXR1cCI6IFsKICAgICAgICAiXHUwNWUxXHUw
NWU0XHUwNWU3IFx1MDVkM1x1MDVlOFx1MDVkYSBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1
ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSwge2RvbmdsZX0gXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVk
MFx1MDVkN1x1MDVkMywgXHUwNWQ4XHUwNWQ1XHUwNWRmIFx1MDVlNFx1MDVlMFx1MDVkOVx1MDVk
ZVx1MDVkOS4iCiAgICAgIF0sCiAgICAgICJwYXJhbXMiOiB7CiAgICAgICAgInNyYyI6ICJ0b25l
IiwKICAgICAgICAicmF0ZSI6IDE2MDAwLAogICAgICAgICJjb2RlYyI6ICJwY20xNiIsCiAgICAg
ICAgImZyYW1lX21zIjogMjAsCiAgICAgICAgInR4cHdyIjogMTQsCiAgICAgICAgImNoIjogNiwK
ICAgICAgICAiYmxlX3BoeSI6ICIybSIsCiAgICAgICAgIndpZmlfcHMiOiAibm9uZSIKICAgICAg
fSwKICAgICAgInN3ZWVwIjogewogICAgICAgICJrZXkiOiAibGluayIsCiAgICAgICAgInZhbHVl
cyI6IFsKICAgICAgICAgICJlc3Bub3ciLAogICAgICAgICAgInVkcCIsCiAgICAgICAgICAidGNw
IiwKICAgICAgICAgICJibGUiCiAgICAgICAgXQogICAgICB9LAogICAgICAic3RlcF9zIjogMjAs
CiAgICAgICJzaWduYWwiOiAibm9uZSIsCiAgICAgICJtZXRyaWNzIjogWwogICAgICAgICJsb3Nz
X3BjdCIsCiAgICAgICAgImRyb3BvdXRzIiwKICAgICAgICAiZHJvcG91dF9tYXhfbXMiLAogICAg
ICAgICJqaXR0ZXJfbXMiLAogICAgICAgICJrYnBzIiwKICAgICAgICAicnR0X21zIgogICAgICBd
LAogICAgICAibWFudWFsIjogWwogICAgICAgICJtQV9hdmciLAogICAgICAgICJWIiwKICAgICAg
ICAibm90ZXMiCiAgICAgIF0sCiAgICAgICJwcmVwIjogWwogICAgICAgIHsKICAgICAgICAgICJ0
ZXh0IjogIlx1MDVkYlx1MDVkMVx1MDVkNCBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5
XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoT1VUUFVUIE9GRikuIiwKICAg
ICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4
dCI6ICJcdTA1ZGJcdTA1ZDVcdTA1ZDVcdTA1ZGYgXHUwNWQxXHUwNWUxXHUwNWU0XHUwNWU3IDMu
OTAgViBcdTA1ZDVcdTA1ZDRcdTA1ZDJcdTA1ZDFcdTA1ZGNcdTA1ZWEgXHUwNWQ2XHUwNWU4XHUw
NWRkIDAuNTAgQS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAg
IHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVk
ZVx1MDVkOFx1MDVlOCBBOiBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQwXHUwNWQzXHUwNWQ1XHUw
NWRkIFx1MDVkY1x1MDVlOVx1MDVlN1x1MDVlMiBtQSwgXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVl
OVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZGNcdTA1ZTlcdTA1ZTdcdTA1ZTIgQ09NLiBcdTA1ZDdc
dTA1ZDVcdTA1ZDJcdTA1ZDQgXHUwNWUyXHUwNWRjIG1BIERDLiIsCiAgICAgICAgICAid2FpdCI6
ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUw
NWQ1XHUwNWQ4IFx1MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZTlcdTA1ZGMgXHUwNWQ0XHUw
NWUxXHUwNWU0XHUwNWU3ICgrKSBcdTA1ZDBcdTA1ZGMgXHUwNWU5XHUwNWU3XHUwNWUyIG1BIFx1
MDVlOVx1MDVkYyBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1
ZTggQS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAg
ICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZGUtQ09NIFx1MDVlOVx1MDVk
YyBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1
ZDBcdTA1ZGMgXHUwNWU0XHUwNWQzIEJBVCsgXHUwNWQxXHUwNWQyXHUwNWQxIHttaWN9LiIsCiAg
ICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRl
eHQiOiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVlOVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZTlc
dTA1ZGMgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChcdTIyMTIpIFx1MDVkMFx1MDVkYyBcdTA1
ZTRcdTA1ZDMgQkFUXHUyMjEyIFx1MDVkMVx1MDVkMlx1MDVkMSB7bWljfS4iLAogICAgICAgICAg
IndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1
MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCOiBcdTA1ZDdc
dTA1ZDVcdTA1ZDJcdTA1ZDQgXHUwNWUyXHUwNWRjIFYgREMuIFx1MDVkN1x1MDVkNVx1MDVkOCBc
dTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWUyXHUwNWRjIEJBVCssIFx1MDVkN1x1MDVkNVx1
MDVkOCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWUyXHUwNWRjIEJBVFx1MjIxMiBcdTA1
ZTlcdTA1ZGMge21pY30uIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAg
ICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0
XHUwNWRiXHUwNWQxXHUwNWRjIFx1MDVkNFx1MDVkN1x1MDVlYVx1MDVkNVx1MDVkYSBcdTA1ZGVc
dTA1ZDdcdTA1ZDFcdTA1ZTggXHUwNWQwXHUwNWVhIHttaWN9IFx1MDVkYy1CQi4iLAogICAgICAg
ICAgIndhaXQiOiAibmV4dCIsCiAgICAgICAgICAiY2FibGUiOiAiY3V0IgogICAgICAgIH0sCiAg
ICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQwXHUwNWRkIFx1MDVkYlx1MDVkMVx1MDVk
YyBVU0IgXHUwNWRlXHUwNWQ3XHUwNWQ1XHUwNWQxXHUwNWU4IFx1MDVkYy17bWljfSwgXHUwNWUw
XHUwNWVhXHUwNWU3IFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNS4iLAogICAgICAgICAgIndhaXQi
OiAibWljX3VzYl9vZmYiLAogICAgICAgICAgImNhYmxlIjogInJlZ3VsYXIiCiAgICAgICAgfSwK
ICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZDNcdTA1ZGNcdTA1ZTcgXHUw
NWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1
ZTRcdTA1ZTcgKE9VVFBVVCBPTikuIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVk
ZVx1MDVkOFx1MDVlOCBCIFx1MDVlNlx1MDVlOFx1MDVkOVx1MDVkYSBcdTA1ZGNcdTA1ZDRcdTA1
ZThcdTA1ZDBcdTA1ZDVcdTA1ZWEgMy44NSBcdTA1ZTJcdTA1ZDMgMy45NSBWLiIsCiAgICAgICAg
ICAid2FpdCI6ICJtaWNfdXNiX29uIiwKICAgICAgICAgICJjYWJsZSI6ICJjdXQiCiAgICAgICAg
fSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZDNcdTA1ZGNcdTA1ZTcg
XHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFc
dTA1ZTRcdTA1ZTcgKE9VVFBVVCBPTikuIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1
MDVkZVx1MDVkOFx1MDVlOCBCIFx1MDVlNlx1MDVlOFx1MDVkOVx1MDVkYSBcdTA1ZGNcdTA1ZDRc
dTA1ZThcdTA1ZDBcdTA1ZDVcdTA1ZWEgMy44NSBcdTA1ZTJcdTA1ZDMgMy45NSBWLiIsCiAgICAg
ICAgICAid2FpdCI6ICJuZXh0IiwKICAgICAgICAgICJjYWJsZSI6ICJyZWd1bGFyIgogICAgICAg
IH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWUwXHUwNWQ3IFx1MDVk
MFx1MDVlYSB7bWljfSAxIFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZGUte2RvbmdsZX0sIFx1MDVl
OVx1MDVlMFx1MDVkOVx1MDVkNFx1MDVkZCBcdTA1ZTJcdTA1ZGMgXHUwNWQ0XHUwNWU5XHUwNWQ1
XHUwNWRjXHUwNWQ3XHUwNWRmLCBcdTA1ZDFcdTA1ZGNcdTA1ZDkgXHUwNWQ3XHUwNWU0XHUwNWU2
XHUwNWQ5XHUwNWRkIFx1MDVkMVx1MDVkOVx1MDVlMFx1MDVkOVx1MDVkNFx1MDVkZC4iLAogICAg
ICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJlYWNoIjogWwog
ICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkMVx1MDVkNlx1MDVkZVx1MDVkZiBcdTA1
ZDRcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDhcdTA1ZDQgXHUwNWQ0XHUwNWUxXHUwNWVhXHUwNWRi
XHUwNWRjIFx1MDVlMlx1MDVkYyBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVc
dTA1ZDhcdTA1ZTggQSBcdTA1ZDVcdTA1ZDZcdTA1ZGJcdTA1ZDVcdTA1ZTggXHUwNWUyXHUwNWU4
XHUwNWRhIFx1MDVkZVx1MDVkZVx1MDVkNVx1MDVlNlx1MDVlMi4gXHUwNWQxXHUwNWUxXHUwNWQ1
XHUwNWUzIFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkMyBcdTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDUg
KG1BKSBcdTA1ZDVcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWRlXHUwNWVhXHUwNWQ3IFx1MDVkZVx1
MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIChWKS4iLAog
ICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJmaW5pc2gi
OiBbXQogICAgfSwKICAgIHsKICAgICAgImlkIjogInIwMy1ibGUtcGh5IiwKICAgICAgInN0YWdl
IjogNCwKICAgICAgInRpdGxlIjogIkJMRTogUEhZIDFNIFx1MDVkZVx1MDVkNVx1MDVkYyAyTSAo
NSBcdTA1ZGVcdTA1ZDhcdTA1ZTgpIiwKICAgICAgIndoeSI6ICIyTSBcdTA1ZTlcdTA1ZDVcdTA1
ZGNcdTA1ZDcgXHUwNWRlXHUwNWQ0XHUwNWU4IFx1MDVkOVx1MDVkNVx1MDVlYVx1MDVlOCBcdTA1
ZDVcdTA1ZDdcdTA1ZDVcdTA1ZTFcdTA1ZGEgXHUwNWQ2XHUwNWU4XHUwNWRkLCAxTSBcdTA1ZDdc
dTA1ZTFcdTA1ZDlcdTA1ZGYgXHUwNWQ5XHUwNWQ1XHUwNWVhXHUwNWU4IFx1MDVkMVx1MDVkZVx1
MDVlOFx1MDVkN1x1MDVlNy4gXHUwNWU3XHUwNWQ1XHUwNWQxXHUwNWUyIFx1MDVkMFx1MDVkOVx1
MDVkNlx1MDVkNCBQSFkgXHUwNWRjXHUwNWQxXHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVkMFx1MDVk
ZCBcdTA1ZDRcdTA1ZDVcdTA1ZGNcdTA1ZGJcdTA1ZDlcdTA1ZGQgXHUwNWUyXHUwNWRjIEJMRS4i
LAogICAgICAibW9kZSI6ICJyYWRpbyIsCiAgICAgICJyZWNvcmQiOiB0cnVlLAogICAgICAic2V0
dGxlX3MiOiAxMCwKICAgICAgImdlYXIiOiBbCiAgICAgICAgIlx1MDVlMVx1MDVlNFx1MDVlNyIs
CiAgICAgICAgIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVl
OCBBIChcdTA1ZDZcdTA1ZThcdTA1ZGQpIiwKICAgICAgICAiXHUwNWUxXHUwNWU4XHUwNWQ4IFx1
MDVkZVx1MDVkM1x1MDVkOVx1MDVkM1x1MDVkNCIKICAgICAgXSwKICAgICAgInNldHVwIjogWwog
ICAgICAgICJ7bWljfSBcdTA1ZTJcdTA1ZGMgXHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVlMlx1MDVk
ZCBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSwgNSBc
dTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWRlLXtkb25nbGV9LCBcdTA1ZDFcdTA1ZGNcdTA1ZDkgVVNC
LiIKICAgICAgXSwKICAgICAgInBhcmFtcyI6IHsKICAgICAgICAibGluayI6ICJibGUiLAogICAg
ICAgICJzcmMiOiAidG9uZSIsCiAgICAgICAgInJhdGUiOiAxNjAwMCwKICAgICAgICAiY29kZWMi
OiAiYWRwY20iLAogICAgICAgICJmcmFtZV9tcyI6IDIwLAogICAgICAgICJ0eHB3ciI6IDE0CiAg
ICAgIH0sCiAgICAgICJzd2VlcCI6IHsKICAgICAgICAia2V5IjogImJsZV9waHkiLAogICAgICAg
ICJ2YWx1ZXMiOiBbCiAgICAgICAgICAiMW0iLAogICAgICAgICAgIjJtIgogICAgICAgIF0KICAg
ICAgfSwKICAgICAgInN0ZXBfcyI6IDIwLAogICAgICAic2lnbmFsIjogIm5vbmUiLAogICAgICAi
bWV0cmljcyI6IFsKICAgICAgICAibG9zc19wY3QiLAogICAgICAgICJkcm9wb3V0cyIsCiAgICAg
ICAgImppdHRlcl9tcyIsCiAgICAgICAgImticHMiLAogICAgICAgICJyc3NpX2F2ZyIsCiAgICAg
ICAgInJzc2lfbWluIgogICAgICBdLAogICAgICAibWFudWFsIjogWwogICAgICAgICJtQV9hdmci
LAogICAgICAgICJkaXN0YW5jZV9tIiwKICAgICAgICAibm90ZXMiCiAgICAgIF0sCiAgICAgICJw
cmVwIjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVlMFx1MDVlYVx1MDVlNyBc
dTA1ZDBcdTA1ZWEgXHUwNWRiXHUwNWQxXHUwNWRjIFx1MDVkNC1VU0IgXHUwNWRlLXttaWN9LiIs
CiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29mZiIKICAgICAgICB9LAogICAgICAgIHsKICAg
ICAgICAgICJ0ZXh0IjogIlx1MDVkYlx1MDVkMVx1MDVkNCBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUw
NWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoT1VUUFVUIE9G
RikuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAg
ICAgICAidGV4dCI6ICJcdTA1ZGJcdTA1ZDVcdTA1ZDVcdTA1ZGYgXHUwNWQxXHUwNWUxXHUwNWU0
XHUwNWU3IDMuOTAgViBcdTA1ZDVcdTA1ZDRcdTA1ZDJcdTA1ZDFcdTA1ZGNcdTA1ZWEgXHUwNWQ2
XHUwNWU4XHUwNWRkIDAuNTAgQS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9
LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDBc
dTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWU5XHUwNWRjIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAo
KykgXHUwNWQwXHUwNWRjIEJBVCsgXHUwNWQxXHUwNWQyXHUwNWQxIHttaWN9LiBcdTA1ZDBcdTA1
ZGQgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgXHUw
NWUyXHUwNWQzXHUwNWQ5XHUwNWQ5XHUwNWRmIFx1MDVkMVx1MDVkOFx1MDVkNVx1MDVlOCwgXHUw
NWQ0XHUwNWU5XHUwNWQwXHUwNWU4IFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNS4iLAogICAgICAg
ICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0Ijog
Ilx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWU5XHUwNWRj
IFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoXHUyMjEyKSBcdTA1ZDBcdTA1ZGMgXHUwNWU0XHUw
NWQzIEJBVFx1MjIxMiBcdTA1ZDFcdTA1ZDJcdTA1ZDEge21pY30uIiwKICAgICAgICAgICJ3YWl0
IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRc
dTA1ZTBcdTA1ZDcgXHUwNWQwXHUwNWVhIHttaWN9IDUgXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVk
ZS17ZG9uZ2xlfSwgXHUwNWU5XHUwNWUwXHUwNWQ5XHUwNWQ0XHUwNWRkIFx1MDVkMVx1MDVkMlx1
MDVkNVx1MDVkMVx1MDVkNCBcdTA1ZTlcdTA1ZDVcdTA1ZGNcdTA1ZDdcdTA1ZGYsIFx1MDVlN1x1
MDVkNSBcdTA1ZThcdTA1ZDBcdTA1ZDlcdTA1ZDlcdTA1ZDQgXHUwNWQxXHUwNWQ5XHUwNWUwXHUw
NWQ5XHUwNWQ0XHUwNWRkLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAg
ICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWQzXHUwNWRjXHUwNWU3IFx1MDVk
MFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0
XHUwNWU3LiBcdTA1ZDRcdTA1ZGVcdTA1ZDdcdTA1ZTlcdTA1ZDEgXHUwNWRlXHUwNWQ3XHUwNWRi
XHUwNWQ0IFx1MDVlOS17ZG9uZ2xlfSBcdTA1ZDlcdTA1ZTlcdTA1ZGVcdTA1ZTIgXHUwNWQwXHUw
NWVhIHttaWN9LiIsCiAgICAgICAgICAid2FpdCI6ICJtaWNfbGluayIKICAgICAgICB9CiAgICAg
IF0sCiAgICAgICJlYWNoIjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkMVx1
MDVkNlx1MDVkZVx1MDVkZiBcdTA1ZDRcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDhcdTA1ZDQgXHUw
NWU3XHUwNWU4XHUwNWQwIFx1MDVkMFx1MDVlYSBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1
ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZDVcdTA1ZDZcdTA1ZGJcdTA1ZDVcdTA1ZTggXHUw
NWRlXHUwNWRlXHUwNWQ1XHUwNWU2XHUwNWUyLiBcdTA1ZDFcdTA1ZTFcdTA1ZDVcdTA1ZTMgXHUw
NWQ0XHUwNWU3XHUwNWRjXHUwNWQzIG1BIFx1MDVkNS01IFx1MDVkMVx1MDVkZVx1MDVlOFx1MDVk
N1x1MDVlNy4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAg
ICAgICJmaW5pc2giOiBbXQogICAgfSwKICAgIHsKICAgICAgImlkIjogInIwNC13aWZpLXBvd2Vy
c2F2ZSIsCiAgICAgICJzdGFnZSI6IDQsCiAgICAgICJ0aXRsZSI6ICJcdTA1ZDdcdTA1ZDlcdTA1
ZTFcdTA1ZGJcdTA1ZDVcdTA1ZGYgXHUwNWQ3XHUwNWU5XHUwNWRlXHUwNWRjIFx1MDVlOVx1MDVk
YyBXaUZpOiBub25lIC8gbWluIC8gbWF4IiwKICAgICAgIndoeSI6ICJQb3dlci1zYXZlIFx1MDVk
N1x1MDVkNVx1MDVlMVx1MDVkYSBcdTA1ZDZcdTA1ZThcdTA1ZGQgXHUwNWQwXHUwNWQxXHUwNWRj
IFx1MDVkZVx1MDVlMlx1MDVkYlx1MDVkMSBcdTA1ZDdcdTA1ZDFcdTA1ZDlcdTA1ZGNcdTA1ZDVc
dTA1ZWEuIFx1MDVkZVx1MDVkNVx1MDVkM1x1MDVkMyBcdTA1ZGJcdTA1ZGVcdTA1ZDQgXHUwNWQ3
XHUwNWQ1XHUwNWUxXHUwNWRiXHUwNWQ5XHUwNWRkIFx1MDVkNVx1MDVkZVx1MDVkNCBcdTA1ZDZc
dTA1ZDQgXHUwNWUyXHUwNWQ1XHUwNWU5XHUwNWQ0IFx1MDVkY1x1MDVlOFx1MDVkOVx1MDVlNlx1
MDVkNVx1MDVkMyBcdTA1ZDVcdTA1ZGNcdTA1ZDBcdTA1ZDVcdTA1ZDFcdTA1ZDNcdTA1ZGYgXHUw
NWQxXHUwNWU5XHUwNWQ5XHUwNWQzXHUwNWQ1XHUwNWU4IFx1MDVlOFx1MDVlNlx1MDVkOVx1MDVl
MyBcdTA1ZDEtVURQLiIsCiAgICAgICJtb2RlIjogInBvd2VyIiwKICAgICAgInJlY29yZCI6IHRy
dWUsCiAgICAgICJzZXR0bGVfcyI6IDE1LAogICAgICAiZ2VhciI6IFsKICAgICAgICAiXHUwNWUx
XHUwNWU0XHUwNWU3IiwKICAgICAgICAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUw
NWRlXHUwNWQ4XHUwNWU4IEEgKFx1MDVkNlx1MDVlOFx1MDVkZCkiLAogICAgICAgICJcdTA1ZGVc
dTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiAoXHUwNWRlXHUwNWVh
XHUwNWQ3KSIKICAgICAgXSwKICAgICAgInNldHVwIjogWwogICAgICAgICJcdTA1ZTFcdTA1ZTRc
dTA1ZTcgXHUwNWQzXHUwNWU4XHUwNWRhIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1
MDVkZVx1MDVkOFx1MDVlOCBBLCB7ZG9uZ2xlfSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWQwXHUw
NWQ3XHUwNWQzLCBVRFAuIgogICAgICBdLAogICAgICAicGFyYW1zIjogewogICAgICAgICJsaW5r
IjogInVkcCIsCiAgICAgICAgInNyYyI6ICJ0b25lIiwKICAgICAgICAicmF0ZSI6IDE2MDAwLAog
ICAgICAgICJjb2RlYyI6ICJhZHBjbSIsCiAgICAgICAgImZyYW1lX21zIjogMjAsCiAgICAgICAg
InR4cHdyIjogMTQsCiAgICAgICAgImNoIjogNgogICAgICB9LAogICAgICAic3dlZXAiOiB7CiAg
ICAgICAgImtleSI6ICJ3aWZpX3BzIiwKICAgICAgICAidmFsdWVzIjogWwogICAgICAgICAgIm5v
bmUiLAogICAgICAgICAgIm1pbiIsCiAgICAgICAgICAibWF4IgogICAgICAgIF0KICAgICAgfSwK
ICAgICAgInN0ZXBfcyI6IDIwLAogICAgICAic2lnbmFsIjogIm5vbmUiLAogICAgICAibWV0cmlj
cyI6IFsKICAgICAgICAibG9zc19wY3QiLAogICAgICAgICJqaXR0ZXJfbXMiLAogICAgICAgICJk
cm9wb3V0cyIsCiAgICAgICAgImRyb3BvdXRfbWF4X21zIiwKICAgICAgICAicnR0X21zIiwKICAg
ICAgICAia2JwcyIKICAgICAgXSwKICAgICAgIm1hbnVhbCI6IFsKICAgICAgICAibUFfYXZnIiwK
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
OiAicmVndWxhciIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVk
NFx1MDVlMFx1MDVkNyBcdTA1ZDBcdTA1ZWEge21pY30gMSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUw
NWRlLXtkb25nbGV9LCBcdTA1ZTlcdTA1ZTBcdTA1ZDlcdTA1ZDRcdTA1ZGQgXHUwNWUyXHUwNWRj
IFx1MDVkNFx1MDVlOVx1MDVkNVx1MDVkY1x1MDVkN1x1MDVkZiwgXHUwNWQxXHUwNWRjXHUwNWQ5
IFx1MDVkN1x1MDVlNFx1MDVlNlx1MDVkOVx1MDVkZCBcdTA1ZDFcdTA1ZDlcdTA1ZTBcdTA1ZDlc
dTA1ZDRcdTA1ZGQuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfQogICAgICBd
LAogICAgICAiZWFjaCI6IFsKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1
ZDZcdTA1ZThcdTA1ZGQgXHUwNWRiXHUwNWQwXHUwNWRmIFx1MDVlN1x1MDVkNVx1MDVlNFx1MDVl
Nlx1MDVlMFx1MDVkOS4gXHUwNWQxXHUwNWQ2XHUwNWRlXHUwNWRmIFx1MDVkNFx1MDVkNFx1MDVl
N1x1MDVkY1x1MDVkOFx1MDVkNCBcdTA1ZDRcdTA1ZTFcdTA1ZWFcdTA1ZGJcdTA1ZGMgXHUwNWUy
XHUwNWRjIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBB
IDE1IFx1MDVlOVx1MDVlMFx1MDVkOVx1MDVkNVx1MDVlYSBcdTA1ZDVcdTA1ZDRcdTA1ZTJcdTA1
ZThcdTA1ZGEgXHUwNWRlXHUwNWRlXHUwNWQ1XHUwNWU2XHUwNWUyLiBcdTA1ZDFcdTA1ZTFcdTA1
ZDVcdTA1ZTMgXHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQzIG1BIFx1MDVkNS1WLiIsCiAgICAgICAg
ICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImZpbmlzaCI6IFtdCiAg
ICB9LAogICAgewogICAgICAiaWQiOiAicjA1LWNoYW5uZWwiLAogICAgICAic3RhZ2UiOiA0LAog
ICAgICAidGl0bGUiOiAiXHUwNWUyXHUwNWU4XHUwNWQ1XHUwNWU1OiAxIC8gNiAvIDExIiwKICAg
ICAgIndoeSI6ICJcdTA1ZThcdTA1ZTlcdTA1ZWFcdTA1ZDVcdTA1ZWEgV2lGaSBcdTA1ZTlcdTA1
ZGMgXHUwNWU5XHUwNWRiXHUwNWUwXHUwNWQ5XHUwNWRkIFx1MDVkOVx1MDVkNVx1MDVlOVx1MDVk
MVx1MDVkNVx1MDVlYSBcdTA1ZDFcdTA1ZTJcdTA1ZThcdTA1ZDVcdTA1ZTZcdTA1ZDlcdTA1ZGQg
XHUwNWRlXHUwNWUxXHUwNWQ1XHUwNWQ5XHUwNWRlXHUwNWQ5XHUwNWRkLiBcdTA1ZGVcdTA1ZThc
dTA1ZDBcdTA1ZDQgXHUwNWRiXHUwNWRlXHUwNWQ0IFx1MDVkNFx1MDVlMlx1MDVkNVx1MDVkZVx1
MDVlMSBcdTA1ZDFcdTA1ZGJcdTA1ZGMgXHUwNWUyXHUwNWU4XHUwNWQ1XHUwNWU1IFx1MDVlNFx1
MDVkNVx1MDVkMlx1MDVlMiwgXHUwNWQ1XHUwNWU3XHUwNWQ1XHUwNWQxXHUwNWUyIFx1MDVlMlx1
MDVlOFx1MDVkNVx1MDVlNSBcdTA1ZDFcdTA1ZThcdTA1ZDlcdTA1ZThcdTA1ZWEgXHUwNWRlXHUw
NWQ3XHUwNWQzXHUwNWRjLiIsCiAgICAgICJtb2RlIjogInJhZGlvIiwKICAgICAgInJlY29yZCI6
IHRydWUsCiAgICAgICJzZXR0bGVfcyI6IDEwLAogICAgICAiZ2VhciI6IFsKICAgICAgICAiXHUw
NWUxXHUwNWU0XHUwNWU3IiwKICAgICAgICAiXHUwNWQ4XHUwNWRjXHUwNWU0XHUwNWQ1XHUwNWRm
IFx1MDVlMlx1MDVkZCBcdTA1ZDBcdTA1ZTRcdTA1ZGNcdTA1ZDlcdTA1ZTdcdTA1ZTZcdTA1ZDlc
dTA1ZDlcdTA1ZWEgV2lGaSBBbmFseXplciIKICAgICAgXSwKICAgICAgInNldHVwIjogWwogICAg
ICAgICJ7bWljfSBcdTA1ZTJcdTA1ZGMgXHUwNWUxXHUwNWU0XHUwNWU3LCA1IFx1MDVkZVx1MDVk
OFx1MDVlOCBcdTA1ZGUte2RvbmdsZX0sIFx1MDVkMVx1MDVkY1x1MDVkOSBVU0IuIgogICAgICBd
LAogICAgICAicGFyYW1zIjogewogICAgICAgICJsaW5rIjogImVzcG5vdyIsCiAgICAgICAgInNy
YyI6ICJ0b25lIiwKICAgICAgICAicmF0ZSI6IDE2MDAwLAogICAgICAgICJjb2RlYyI6ICJhZHBj
bSIsCiAgICAgICAgImZyYW1lX21zIjogMjAsCiAgICAgICAgInR4cHdyIjogMTQKICAgICAgfSwK
ICAgICAgInN3ZWVwIjogewogICAgICAgICJrZXkiOiAiY2giLAogICAgICAgICJ2YWx1ZXMiOiBb
CiAgICAgICAgICAxLAogICAgICAgICAgNiwKICAgICAgICAgIDExCiAgICAgICAgXQogICAgICB9
LAogICAgICAic3RlcF9zIjogMjAsCiAgICAgICJzaWduYWwiOiAibm9uZSIsCiAgICAgICJtZXRy
aWNzIjogWwogICAgICAgICJsb3NzX3BjdCIsCiAgICAgICAgImRyb3BvdXRzIiwKICAgICAgICAi
aml0dGVyX21zIiwKICAgICAgICAicnNzaV9hdmciLAogICAgICAgICJydHRfbXMiCiAgICAgIF0s
CiAgICAgICJtYW51YWwiOiBbCiAgICAgICAgIm5vdGVzIgogICAgICBdLAogICAgICAicHJlcCI6
IFsKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZTRcdTA1ZWFcdTA1ZDcgXHUwNWQx
XHUwNWQ4XHUwNWRjXHUwNWU0XHUwNWQ1XHUwNWRmIFx1MDVkMFx1MDVlNFx1MDVkY1x1MDVkOVx1
MDVlN1x1MDVlNlx1MDVkOVx1MDVkOVx1MDVlYSBXaUZpIEFuYWx5emVyIFx1MDVkNVx1MDVlMVx1
MDVlNFx1MDVkNVx1MDVlOCBcdTA1ZGJcdTA1ZGVcdTA1ZDQgXHUwNWU4XHUwNWU5XHUwNWVhXHUw
NWQ1XHUwNWVhIFx1MDVkOVx1MDVlOSBcdTA1ZDFcdTA1ZTJcdTA1ZThcdTA1ZDVcdTA1ZTZcdTA1
ZDlcdTA1ZGQgMSwgNiBcdTA1ZDUtMTEuIFx1MDVlYVx1MDVlOFx1MDVlOVx1MDVkNVx1MDVkZCBc
dTA1ZDFcdTA1ZDRcdTA1ZTJcdTA1ZThcdTA1ZDVcdTA1ZWEgXHUwNWU5XHUwNWRjIFx1MDVkYlx1
MDVkYyBcdTA1ZTZcdTA1ZTJcdTA1ZDMuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAg
ICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZTBcdTA1ZWFcdTA1ZTcgXHUw
NWQwXHUwNWVhIFx1MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZDQtVVNCIFx1MDVkZS17bWljfS4iLAog
ICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vZmYiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAg
ICAgICAidGV4dCI6ICJcdTA1ZGJcdTA1ZDFcdTA1ZDQgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVl
Nlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBPRkYp
LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAg
ICAgInRleHQiOiAiXHUwNWRiXHUwNWQ1XHUwNWQ1XHUwNWRmIFx1MDVkMVx1MDVlMVx1MDVlNFx1
MDVlNyAzLjkwIFYgXHUwNWQ1XHUwNWQ0XHUwNWQyXHUwNWQxXHUwNWRjXHUwNWVhIFx1MDVkNlx1
MDVlOFx1MDVkZCAwLjUwIEEuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwK
ICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQwXHUw
NWQzXHUwNWQ1XHUwNWRkIFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKCsp
IFx1MDVkMFx1MDVkYyBCQVQrIFx1MDVkMVx1MDVkMlx1MDVkMSB7bWljfS4gXHUwNWQwXHUwNWRk
IFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIFx1MDVl
Mlx1MDVkM1x1MDVkOVx1MDVkOVx1MDVkZiBcdTA1ZDFcdTA1ZDhcdTA1ZDVcdTA1ZTgsIFx1MDVk
NFx1MDVlOVx1MDVkMFx1MDVlOCBcdTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDUuIiwKICAgICAgICAg
ICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJc
dTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVlOVx1MDVkYyBc
dTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKFx1MjIxMikgXHUwNWQwXHUwNWRjIFx1MDVlNFx1MDVk
MyBCQVRcdTIyMTIgXHUwNWQxXHUwNWQyXHUwNWQxIHttaWN9LiIsCiAgICAgICAgICAid2FpdCI6
ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUw
NWUwXHUwNWQ3IFx1MDVkMFx1MDVlYSB7bWljfSA1IFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZGUt
e2RvbmdsZX0sIFx1MDVlOVx1MDVlMFx1MDVkOVx1MDVkNFx1MDVkZCBcdTA1ZDFcdTA1ZDJcdTA1
ZDVcdTA1ZDFcdTA1ZDQgXHUwNWU5XHUwNWQ1XHUwNWRjXHUwNWQ3XHUwNWRmLCBcdTA1ZTdcdTA1
ZDUgXHUwNWU4XHUwNWQwXHUwNWQ5XHUwNWQ5XHUwNWQ0IFx1MDVkMVx1MDVkOVx1MDVlMFx1MDVk
OVx1MDVkNFx1MDVkZC4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAg
ICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVkM1x1MDVkY1x1MDVlNyBcdTA1ZDBc
dTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1
MDVlNy4gXHUwNWQ0XHUwNWRlXHUwNWQ3XHUwNWU5XHUwNWQxIFx1MDVkZVx1MDVkN1x1MDVkYlx1
MDVkNCBcdTA1ZTkte2RvbmdsZX0gXHUwNWQ5XHUwNWU5XHUwNWRlXHUwNWUyIFx1MDVkMFx1MDVl
YSB7bWljfS4iLAogICAgICAgICAgIndhaXQiOiAibWljX2xpbmsiCiAgICAgICAgfQogICAgICBd
LAogICAgICAiZWFjaCI6IFsKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZTJcdTA1
ZThcdTA1ZDVcdTA1ZTUgXHUwNWQxXHUwNWU2XHUwNWUyXHUwNWQzIFx1MDVkNFx1MDVkNlx1MDVk
NDoge3ZhbHVlfS4gXHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQzIFx1MDVkMVx1MDVkNFx1MDVlMlx1
MDVlOFx1MDVkNVx1MDVlYSBcdTA1ZGJcdTA1ZGVcdTA1ZDQgXHUwNWU4XHUwNWU5XHUwNWVhXHUw
NWQ1XHUwNWVhIFx1MDVlOFx1MDVkMFx1MDVkOVx1MDVlYSBcdTA1ZDFcdTA1ZTJcdTA1ZThcdTA1
ZDVcdTA1ZTUgXHUwNWQ0XHUwNWQ2XHUwNWQ0LiBcdTA1ZGNcdTA1ZDdcdTA1ZTUgXCJcdTA1ZDRc
dTA1ZDFcdTA1ZDBcIi4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAg
IF0sCiAgICAgICJmaW5pc2giOiBbXSwKICAgICAgIm5lZWRzX2dlYXIiOiAiXHUwNWQ4XHUwNWRj
XHUwNWU0XHUwNWQ1XHUwNWRmIFx1MDVlMlx1MDVkZCBXaUZpIEFuYWx5emVyIgogICAgfSwKICAg
IHsKICAgICAgImlkIjogInIwNi1jb25nZXN0aW9uIiwKICAgICAgInN0YWdlIjogNCwKICAgICAg
InRpdGxlIjogIlx1MDVlMlx1MDVkNVx1MDVkZVx1MDVlMSBcdTA1ZDFcdTA1ZTJcdTA1ZThcdTA1
ZDVcdTA1ZTU6IFx1MDVlOVx1MDVlN1x1MDVkOCBcdTA1ZGVcdTA1ZDVcdTA1ZGMgXHUwNWQ0XHUw
NWQ2XHUwNWU4XHUwNWRlXHUwNWVhIFx1MDVkNVx1MDVkOVx1MDVkM1x1MDVkMFx1MDVkNSIsCiAg
ICAgICJ3aHkiOiAiXHUwNWRlXHUwNWQ0IFx1MDVlN1x1MDVkNVx1MDVlOFx1MDVkNCBcdTA1ZGNc
dTA1ZDBcdTA1ZDVcdTA1ZDNcdTA1ZDlcdTA1ZDUgXHUwNWRiXHUwNWU5XHUwNWRlXHUwNWRiXHUw
NWU5XHUwNWQ5XHUwNWU4IFx1MDVkMFx1MDVkN1x1MDVlOCBcdTA1ZDFcdTA1ZDBcdTA1ZDVcdTA1
ZWFcdTA1ZDUgXHUwNWUyXHUwNWU4XHUwNWQ1XHUwNWU1IFx1MDVkZVx1MDVlMlx1MDVkZVx1MDVk
OVx1MDVlMSBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWQwXHUwNWQ1XHUwNWQ1XHUwNWQ5XHUwNWU4
LCBcdTA1ZGJcdTA1ZGVcdTA1ZDUgXHUwNWQxXHUwNWQxXHUwNWQ5XHUwNWVhIFx1MDVkMFx1MDVk
NSBcdTA1ZDFcdTA1ZGVcdTA1ZTlcdTA1ZThcdTA1ZDMuIiwKICAgICAgIm1vZGUiOiAicmFkaW8i
LAogICAgICAicmVjb3JkIjogdHJ1ZSwKICAgICAgInNldHRsZV9zIjogMTAsCiAgICAgICJnZWFy
IjogWwogICAgICAgICJcdTA1ZTFcdTA1ZTRcdTA1ZTciLAogICAgICAgICJcdTA1ZDhcdTA1ZGNc
dTA1ZTRcdTA1ZDVcdTA1ZGYiLAogICAgICAgICJcdTA1ZThcdTA1ZDBcdTA1ZDVcdTA1ZDhcdTA1
ZTggXHUwNWQwXHUwNWQ1IGhvdHNwb3QgXHUwNWQxXHUwNWUyXHUwNWU4XHUwNWQ1XHUwNWU1IDYi
CiAgICAgIF0sCiAgICAgICJzZXR1cCI6IFsKICAgICAgICAie21pY30gXHUwNWUyXHUwNWRjIFx1
MDVlMVx1MDVlNFx1MDVlNywgNSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWRlLXtkb25nbGV9LCBc
dTA1ZTJcdTA1ZThcdTA1ZDVcdTA1ZTUgNiwgXHUwNWQ4XHUwNWRjXHUwNWU0XHUwNWQ1XHUwNWRm
IFx1MDVkZVx1MDVkNlx1MDVlOFx1MDVkOVx1MDVkZCBcdTA1ZDVcdTA1ZDlcdTA1ZDNcdTA1ZDBc
dTA1ZDUuIgogICAgICBdLAogICAgICAicGFyYW1zIjogewogICAgICAgICJsaW5rIjogImVzcG5v
dyIsCiAgICAgICAgInNyYyI6ICJ0b25lIiwKICAgICAgICAicmF0ZSI6IDE2MDAwLAogICAgICAg
ICJjb2RlYyI6ICJhZHBjbSIsCiAgICAgICAgImZyYW1lX21zIjogMjAsCiAgICAgICAgInR4cHdy
IjogMTQsCiAgICAgICAgImNoIjogNgogICAgICB9LAogICAgICAic3dlZXAiOiBudWxsLAogICAg
ICAibWFudWFsX3N3ZWVwIjogewogICAgICAgICJmaWVsZCI6ICJub3RlcyIsCiAgICAgICAgInZh
bHVlcyI6IFsKICAgICAgICAgICJcdTA1ZTlcdTA1ZTdcdTA1ZDgiLAogICAgICAgICAgIlx1MDVl
Mlx1MDVkNVx1MDVkZVx1MDVlMSBcdTA1ZDVcdTA1ZDlcdTA1ZDNcdTA1ZDBcdTA1ZDUiCiAgICAg
ICAgXQogICAgICB9LAogICAgICAic3RlcF9zIjogMzAsCiAgICAgICJzaWduYWwiOiAibm9uZSIs
CiAgICAgICJtZXRyaWNzIjogWwogICAgICAgICJsb3NzX3BjdCIsCiAgICAgICAgImRyb3BvdXRz
IiwKICAgICAgICAiZHJvcG91dF9tYXhfbXMiLAogICAgICAgICJqaXR0ZXJfbXMiLAogICAgICAg
ICJydHRfbXMiCiAgICAgIF0sCiAgICAgICJtYW51YWwiOiBbCiAgICAgICAgIm5vdGVzIgogICAg
ICBdLAogICAgICAicHJlcCI6IFsKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDVc
dTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWU4XHUwNWQwXHUwNWQ1XHUwNWQ4XHUwNWU4IFx1
MDVkMFx1MDVkNSBcdTA1ZDQtaG90c3BvdCBcdTA1ZTJcdTA1ZDVcdTA1ZDFcdTA1ZDMgXHUwNWQx
XHUwNWUyXHUwNWU4XHUwNWQ1XHUwNWU1IDYgKFx1MDVkMVx1MDVkM1x1MDVkNVx1MDVlNyBcdTA1
ZDEtV2lGaSBBbmFseXplcikuIFx1MDVkMFx1MDVkZCBcdTA1ZGNcdTA1ZDAsIFx1MDVkNFx1MDVk
MVx1MDVkM1x1MDVkOVx1MDVlN1x1MDVkNCBcdTA1ZTRcdTA1ZDdcdTA1ZDVcdTA1ZWEgXHUwNWRl
XHUwNWQ5XHUwNWQ5XHUwNWU2XHUwNWQyXHUwNWVhOiBcdTA1ZThcdTA1ZTlcdTA1ZDVcdTA1ZGQg
XHUwNWQxXHUwNWQ0XHUwNWUyXHUwNWU4XHUwNWQ1XHUwNWVhLiIsCiAgICAgICAgICAid2FpdCI6
ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWUwXHUw
NWVhXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWQ0LVVTQiBcdTA1
ZGUte21pY30uIiwKICAgICAgICAgICJ3YWl0IjogIm1pY191c2Jfb2ZmIgogICAgICAgIH0sCiAg
ICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRiXHUwNWQxXHUwNWQ0IFx1MDVkMFx1MDVl
YSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3
IChPVVRQVVQgT0ZGKS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAg
ICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkYlx1MDVkNVx1MDVkNVx1MDVkZiBcdTA1ZDFc
dTA1ZTFcdTA1ZTRcdTA1ZTcgMy45MCBWIFx1MDVkNVx1MDVkNFx1MDVkMlx1MDVkMVx1MDVkY1x1
MDVlYSBcdTA1ZDZcdTA1ZThcdTA1ZGQgMC41MCBBLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0
IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQ1XHUw
NWQ4IFx1MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZTlcdTA1ZGMgXHUwNWQ0XHUwNWUxXHUw
NWU0XHUwNWU3ICgrKSBcdTA1ZDBcdTA1ZGMgQkFUKyBcdTA1ZDFcdTA1ZDJcdTA1ZDEge21pY30u
IFx1MDVkMFx1MDVkZCBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhc
dTA1ZTggQSBcdTA1ZTJcdTA1ZDNcdTA1ZDlcdTA1ZDlcdTA1ZGYgXHUwNWQxXHUwNWQ4XHUwNWQ1
XHUwNWU4LCBcdTA1ZDRcdTA1ZTlcdTA1ZDBcdTA1ZTggXHUwNWQwXHUwNWQ1XHUwNWVhXHUwNWQ1
LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAg
ICAgInRleHQiOiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVlOVx1MDVkN1x1MDVkNVx1MDVlOCBc
dTA1ZTlcdTA1ZGMgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChcdTIyMTIpIFx1MDVkMFx1MDVk
YyBcdTA1ZTRcdTA1ZDMgQkFUXHUyMjEyIFx1MDVkMVx1MDVkMlx1MDVkMSB7bWljfS4iLAogICAg
ICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0
IjogIlx1MDVkNFx1MDVlMFx1MDVkNyBcdTA1ZDBcdTA1ZWEge21pY30gNSBcdTA1ZGVcdTA1ZDhc
dTA1ZTggXHUwNWRlLXtkb25nbGV9LCBcdTA1ZTlcdTA1ZTBcdTA1ZDlcdTA1ZDRcdTA1ZGQgXHUw
NWQxXHUwNWQyXHUwNWQ1XHUwNWQxXHUwNWQ0IFx1MDVlOVx1MDVkNVx1MDVkY1x1MDVkN1x1MDVk
ZiwgXHUwNWU3XHUwNWQ1IFx1MDVlOFx1MDVkMFx1MDVkOVx1MDVkOVx1MDVkNCBcdTA1ZDFcdTA1
ZDlcdTA1ZTBcdTA1ZDlcdTA1ZDRcdTA1ZGQuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAg
ICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZDNcdTA1ZGNc
dTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRc
dTA1ZTFcdTA1ZTRcdTA1ZTcuIFx1MDVkNFx1MDVkZVx1MDVkN1x1MDVlOVx1MDVkMSBcdTA1ZGVc
dTA1ZDdcdTA1ZGJcdTA1ZDQgXHUwNWU5LXtkb25nbGV9IFx1MDVkOVx1MDVlOVx1MDVkZVx1MDVl
MiBcdTA1ZDBcdTA1ZWEge21pY30uIiwKICAgICAgICAgICJ3YWl0IjogIm1pY19saW5rIgogICAg
ICAgIH0KICAgICAgXSwKICAgICAgImVhY2giOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQi
OiAiXHUwNWRlXHUwNWU2XHUwNWQxIFx1MDVkMVx1MDVlNlx1MDVlMlx1MDVkMyBcdTA1ZDRcdTA1
ZDZcdTA1ZDQ6IHt2YWx1ZX0uIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwK
ICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDFcdTA1ZTZcdTA1ZTJcdTA1ZDMgXCJc
dTA1ZTJcdTA1ZDVcdTA1ZGVcdTA1ZTEgXHUwNWQ1XHUwNWQ5XHUwNWQzXHUwNWQwXHUwNWQ1XCI6
IFx1MDVkNFx1MDVlMFx1MDVkNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWQ4XHUwNWRjXHUwNWU0
XHUwNWQ1XHUwNWRmIDEgXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkZS17ZG9uZ2xlfSBcdTA1ZDVc
dTA1ZDRcdTA1ZTRcdTA1ZTJcdTA1ZGMgXHUwNWQxXHUwNWQ1IFx1MDVkNVx1MDVkOVx1MDVkM1x1
MDVkMFx1MDVkNSA0SyBcdTA1ZDFcdTA1ZDlcdTA1ZDVcdTA1ZDhcdTA1ZDlcdTA1ZDVcdTA1ZDEu
IFx1MDVkMVx1MDVlNlx1MDVlMlx1MDVkMyBcIlx1MDVlOVx1MDVlN1x1MDVkOFwiOiBcdTA1ZTJc
dTA1ZTZcdTA1ZDVcdTA1ZTggXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVkNVx1MDVkNVx1MDVkOVx1
MDVkM1x1MDVkMFx1MDVkNS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAg
ICAgIF0sCiAgICAgICJmaW5pc2giOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUw
NWUyXHUwNWU2XHUwNWQ1XHUwNWU4IFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZDVcdTA1ZDVcdTA1
ZDlcdTA1ZDNcdTA1ZDBcdTA1ZDUgXHUwNWQxXHUwNWQ4XHUwNWRjXHUwNWU0XHUwNWQ1XHUwNWRm
LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgIm5l
ZWRzX2dlYXIiOiAiXHUwNWU4XHUwNWQwXHUwNWQ1XHUwNWQ4XHUwNWU4IFx1MDVkMFx1MDVkNSBo
b3RzcG90IFx1MDVkMVx1MDVlMlx1MDVlOFx1MDVkNVx1MDVlNSA2IgogICAgfSwKICAgIHsKICAg
ICAgImlkIjogInIwNy1sYXRlbmN5LWNsaWNrcyIsCiAgICAgICJzdGFnZSI6IDQsCiAgICAgICJ0
aXRsZSI6ICJcdTA1ZDRcdTA1ZTlcdTA1ZDRcdTA1ZDlcdTA1ZDQgXHUwNWRlXHUwNWU3XHUwNWU2
XHUwNWQ0IFx1MDVkY1x1MDVlN1x1MDVlNlx1MDVkNCAoXHUwNWU3XHUwNWRjXHUwNWQ5XHUwNWU3
XHUwNWQ5XHUwNWRkKSIsCiAgICAgICJ3aHkiOiAiQkIgXHUwNWRlXHUwNWU5XHUwNWRlXHUwNWQ5
XHUwNWUyIFx1MDVlN1x1MDVkY1x1MDVkOVx1MDVlNyBcdTA1ZDVcdTA1ZGVcdTA1ZDVcdTA1ZDNc
dTA1ZDMgXHUwNWRlXHUwNWVhXHUwNWQ5IFx1MDVkNFx1MDVkNVx1MDVkMCBcdTA1ZDdcdTA1ZDVc
dTA1ZDZcdTA1ZTggXHUwNWQzXHUwNWU4XHUwNWRhIFx1MDVkNFx1MDVkZVx1MDVkOVx1MDVlN1x1
MDVlOFx1MDVkNVx1MDVlNFx1MDVkNVx1MDVkZiBcdTA1ZDVcdTA1ZDRcdTA1ZThcdTA1ZDNcdTA1
ZDlcdTA1ZDUuIFx1MDVkNFx1MDVlNlx1MDVlMlx1MDVkMyBcdTA1ZDRcdTA1ZThcdTA1ZDBcdTA1
ZTlcdTA1ZDVcdTA1ZGYgKFVTQiwgXHUwNWQxXHUwNWRjXHUwNWQ5IFx1MDVlOFx1MDVkM1x1MDVk
OVx1MDVkNSkgXHUwNWQ0XHUwNWQ1XHUwNWQwIFx1MDVkNFx1MDVkMVx1MDVlMVx1MDVkOVx1MDVl
MSBcdTA1ZTlcdTA1ZGVcdTA1ZTRcdTA1ZDdcdTA1ZDlcdTA1ZWFcdTA1ZDlcdTA1ZGQgXHUwNWRl
XHUwNWRiXHUwNWRjIFx1MDVlN1x1MDVkOVx1MDVlOVx1MDVkNVx1MDVlOC4iLAogICAgICAibW9k
ZSI6ICJ1c2IiLAogICAgICAicmVjb3JkIjogdHJ1ZSwKICAgICAgInNldHRsZV9zIjogMTAsCiAg
ICAgICJnZWFyIjogWwogICAgICAgICJcdTA1ZThcdTA1ZGVcdTA1ZTdcdTA1ZDVcdTA1ZGMgXHUw
NWU5XHUwNWRjIEJCIiwKICAgICAgICAiXHUwNWUxXHUwNWU4XHUwNWQyXHUwNWRjIgogICAgICBd
LAogICAgICAic2V0dXAiOiBbCiAgICAgICAgInttaWN9IFx1MDVkMS1VU0IsIDIwIFx1MDVlMVwi
XHUwNWRlIFx1MDVkZVx1MDVkNFx1MDVlOFx1MDVkZVx1MDVlN1x1MDVkNVx1MDVkYyBcdTA1ZTlc
dTA1ZGMgQkIsIHtkb25nbGV9IFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZDBcdTA1ZDdcdTA1ZDMu
IgogICAgICBdLAogICAgICAicGFyYW1zIjogewogICAgICAgICJzcmMiOiAibWljIiwKICAgICAg
ICAicmF0ZSI6IDE2MDAwLAogICAgICAgICJjb2RlYyI6ICJhZHBjbSIsCiAgICAgICAgImZyYW1l
X21zIjogMjAsCiAgICAgICAgInR4cHdyIjogMTQsCiAgICAgICAgImdhaW4iOiAxMiwKICAgICAg
ICAiYmxlX3BoeSI6ICIybSIsCiAgICAgICAgIndpZmlfcHMiOiAibm9uZSIKICAgICAgfSwKICAg
ICAgInN3ZWVwIjogewogICAgICAgICJrZXkiOiAibGluayIsCiAgICAgICAgInZhbHVlcyI6IFsK
ICAgICAgICAgICJ1c2IiLAogICAgICAgICAgImVzcG5vdyIsCiAgICAgICAgICAidWRwIiwKICAg
ICAgICAgICJ0Y3AiLAogICAgICAgICAgImJsZSIKICAgICAgICBdCiAgICAgIH0sCiAgICAgICJz
dGVwX3MiOiAxNSwKICAgICAgInNpZ25hbCI6ICJjbGlja3MiLAogICAgICAibWV0cmljcyI6IFsK
ICAgICAgICAibGF0ZW5jeV9tcyIsCiAgICAgICAgInJ0dF9tcyIsCiAgICAgICAgImppdHRlcl9t
cyIsCiAgICAgICAgImxvc3NfcGN0IgogICAgICBdLAogICAgICAibWFudWFsIjogWwogICAgICAg
ICJub3RlcyIKICAgICAgXSwKICAgICAgInByZXAiOiBbCiAgICAgICAgewogICAgICAgICAgInRl
eHQiOiAiXHUwNWQ1XHUwNWQzXHUwNWQwIFx1MDVlOVx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyBc
dTA1ZGVcdTA1ZDZcdTA1ZDlcdTA1ZGYgXHUwNWQwXHUwNWVhIHttaWN9OiAzLjkwIFYsIFx1MDVk
NFx1MDVkMlx1MDVkMVx1MDVkY1x1MDVkNCAwLjUwIEEsIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVk
MFx1MDVkNCBcdTA1ZDNcdTA1ZDVcdTA1ZGNcdTA1ZTdcdTA1ZWEsIFx1MDVkN1x1MDVkNVx1MDVk
OFx1MDVkOVx1MDVkZCBcdTA1ZTJcdTA1ZGMgQkFUKy9CQVRcdTIyMTIuIiwKICAgICAgICAgICJ3
YWl0IjogIm5leHQiLAogICAgICAgICAgImNhYmxlIjogImN1dCIKICAgICAgICB9LAogICAgICAg
IHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVkM1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1
ZGJcdTA1ZDFcdTA1ZGMgXHUwNWQ0XHUwNWQ3XHUwNWVhXHUwNWQ1XHUwNWRhIFx1MDVkZVx1MDVk
N1x1MDVkMVx1MDVlOCBcdTA1ZDBcdTA1ZWEge21pY30gXHUwNWRjLUJCLiIsCiAgICAgICAgICAi
d2FpdCI6ICJtaWNfdXNiX29uIiwKICAgICAgICAgICJjYWJsZSI6ICJjdXQiCiAgICAgICAgfSwK
ICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDFcdTA1ZTggXHUwNWQwXHUw
NWVhIHttaWN9IFx1MDVkMVx1MDVkYlx1MDVkMVx1MDVkYyBVU0IgXHUwNWRjLUJCLiIsCiAgICAg
ICAgICAid2FpdCI6ICJtaWNfdXNiX29uIiwKICAgICAgICAgICJjYWJsZSI6ICJyZWd1bGFyIgog
ICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWUwXHUwNWQ3
IFx1MDVkMFx1MDVlYSB7bWljfSAxIFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZGUte2RvbmdsZX0s
IFx1MDVlOVx1MDVlMFx1MDVkOVx1MDVkNFx1MDVkZCBcdTA1ZTJcdTA1ZGMgXHUwNWQ0XHUwNWU5
XHUwNWQ1XHUwNWRjXHUwNWQ3XHUwNWRmLCBcdTA1ZDFcdTA1ZGNcdTA1ZDkgXHUwNWQ3XHUwNWU0
XHUwNWU2XHUwNWQ5XHUwNWRkIFx1MDVkMVx1MDVkOVx1MDVlMFx1MDVkOVx1MDVkNFx1MDVkZC4i
LAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAg
ICJ0ZXh0IjogIlx1MDVkNFx1MDVlMFx1MDVkNyBcdTA1ZDBcdTA1ZWEge21pY30gMjAgXHUwNWUx
XCJcdTA1ZGUgXHUwNWRlXHUwNWQ1XHUwNWRjIFx1MDVkNFx1MDVlOFx1MDVkZVx1MDVlN1x1MDVk
NVx1MDVkYyBcdTA1ZTlcdTA1ZGMgQkIsIFx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZDRcdTA1ZGVc
dTA1ZDlcdTA1ZTdcdTA1ZThcdTA1ZDVcdTA1ZTRcdTA1ZDVcdTA1ZGYgXHUwNWU0XHUwNWQ1XHUw
NWUwXHUwNWQ0IFx1MDVkY1x1MDVlOFx1MDVkZVx1MDVlN1x1MDVkNVx1MDVkYy4gXHUwNWUyXHUw
NWQ1XHUwNWU2XHUwNWRlXHUwNWVhIEJCIFx1MDVlMlx1MDVkYyA1MCUsIFx1MDVkNVx1MDVkMFx1
MDVkYyBcdTA1ZWFcdTA1ZTlcdTA1ZTBcdTA1ZDQgXHUwNWQwXHUwNWQ1XHUwNWVhXHUwNWQ0IFx1
MDVlMlx1MDVkMyBcdTA1ZTFcdTA1ZDVcdTA1ZTMgXHUwNWQ0XHUwNWQxXHUwNWQzXHUwNWQ5XHUw
NWU3XHUwNWQ0LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwK
ICAgICAgImVhY2giOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQwXHUwNWRj
IFx1MDVlYVx1MDVkNlx1MDVkOVx1MDVkNiBcdTA1ZDNcdTA1ZDFcdTA1ZTguIFx1MDVkY1x1MDVk
N1x1MDVlNSBcIlx1MDVkNFx1MDVkMVx1MDVkMFwiLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0
IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImZpbmlzaCI6IFtdCiAgICB9LAogICAgewogICAg
ICAiaWQiOiAicjA4LXJlY29ubmVjdCIsCiAgICAgICJzdGFnZSI6IDQsCiAgICAgICJ0aXRsZSI6
ICJcdTA1ZDZcdTA1ZGVcdTA1ZGYgXHUwNWQ3XHUwNWQ5XHUwNWQxXHUwNWQ1XHUwNWU4IFx1MDVk
ZVx1MDVkN1x1MDVkM1x1MDVlOSBcdTA1ZDBcdTA1ZDdcdTA1ZThcdTA1ZDkgXHUwNWRiXHUwNWQ5
XHUwNWQxXHUwNWQ1XHUwNWQ5IiwKICAgICAgIndoeSI6ICJcdTA1ZGJcdTA1ZGVcdTA1ZDQgXHUw
NWQ2XHUwNWRlXHUwNWRmIFx1MDVkNFx1MDVkMFx1MDVkNVx1MDVkM1x1MDVkOVx1MDVkNSBcdTA1
ZTBcdTA1ZTJcdTA1ZGNcdTA1ZGQgXHUwNWRiXHUwNWU5LXttaWN9IFx1MDVlMFx1MDVkYlx1MDVk
MVx1MDVkNCBcdTA1ZDVcdTA1ZTBcdTA1ZDNcdTA1ZGNcdTA1ZTcgKFx1MDVlMVx1MDVkNVx1MDVk
Y1x1MDVkY1x1MDVkNCBcdTA1ZThcdTA1ZDVcdTA1ZTRcdTA1ZTRcdTA1ZWEsIFx1MDVkMFx1MDVk
OVx1MDVlNFx1MDVkNVx1MDVlMSkuIFx1MDVkNFx1MDVkNFx1MDVlNFx1MDVlMVx1MDVlN1x1MDVk
NCBcdTA1ZDRcdTA1ZDBcdTA1ZThcdTA1ZDVcdTA1ZGJcdTA1ZDQgXHUwNWQxXHUwNWU2XHUwNWUy
XHUwNWQzIFx1MDVkNFx1MDVkOVx1MDVkMCBcdTA1ZDZcdTA1ZGVcdTA1ZGYgXHUwNWQ0XHUwNWQ3
XHUwNWQ5XHUwNWQxXHUwNWQ1XHUwNWU4IFx1MDVkZVx1MDVkN1x1MDVkM1x1MDVlOSBcdTA1ZGNc
dTA1ZGJcdTA1ZGMgXHUwNWU3XHUwNWQ5XHUwNWU5XHUwNWQ1XHUwNWU4LiIsCiAgICAgICJtb2Rl
IjogInBvd2VyIiwKICAgICAgInJlY29yZCI6IHRydWUsCiAgICAgICJzZXR0bGVfcyI6IDEwLAog
ICAgICAiZ2VhciI6IFsKICAgICAgICAiXHUwNWUxXHUwNWU0XHUwNWU3IgogICAgICBdLAogICAg
ICAic2V0dXAiOiBbCiAgICAgICAgInttaWN9IFx1MDVlMlx1MDVkYyBcdTA1ZTFcdTA1ZTRcdTA1
ZTcsIHtkb25nbGV9IFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZDBcdTA1ZDdcdTA1ZDMuIFx1MDVk
NFx1MDVkNFx1MDVkMlx1MDVkM1x1MDVlOFx1MDVkNCBcdTA1ZTBcdTA1ZTlcdTA1ZGVcdTA1ZThc
dTA1ZWEgXHUwNWQxLXttaWN9IFx1MDVkYlx1MDVkYSBcdTA1ZTlcdTA1ZDRcdTA1ZDVcdTA1ZDAg
XHUwNWQ3XHUwNWQ1XHUwNWQ2XHUwNWU4IFx1MDVkY1x1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNSBc
dTA1ZTdcdTA1ZDlcdTA1ZTlcdTA1ZDVcdTA1ZTguIgogICAgICBdLAogICAgICAicGFyYW1zIjog
ewogICAgICAgICJzcmMiOiAidG9uZSIsCiAgICAgICAgInJhdGUiOiAxNjAwMCwKICAgICAgICAi
Y29kZWMiOiAiYWRwY20iLAogICAgICAgICJmcmFtZV9tcyI6IDIwLAogICAgICAgICJ0eHB3ciI6
IDE0LAogICAgICAgICJibGVfcGh5IjogIjJtIiwKICAgICAgICAid2lmaV9wcyI6ICJub25lIgog
ICAgICB9LAogICAgICAic3dlZXAiOiB7CiAgICAgICAgImtleSI6ICJsaW5rIiwKICAgICAgICAi
dmFsdWVzIjogWwogICAgICAgICAgImVzcG5vdyIsCiAgICAgICAgICAidWRwIiwKICAgICAgICAg
ICJ0Y3AiLAogICAgICAgICAgImJsZSIKICAgICAgICBdCiAgICAgIH0sCiAgICAgICJzdGVwX3Mi
OiAzMCwKICAgICAgInNpZ25hbCI6ICJub25lIiwKICAgICAgIm1ldHJpY3MiOiBbCiAgICAgICAg
ImRyb3BvdXRfbWF4X21zIiwKICAgICAgICAiZHJvcG91dHMiLAogICAgICAgICJsb3NzX3BjdCIK
ICAgICAgXSwKICAgICAgIm1hbnVhbCI6IFsKICAgICAgICAibm90ZXMiCiAgICAgIF0sCiAgICAg
ICJwcmVwIjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkYlx1MDVkMVx1MDVk
NCBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVl
MVx1MDVlNFx1MDVlNyAoT1VUUFVUIE9GRikuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAg
ICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGJcdTA1ZDVcdTA1ZDVc
dTA1ZGYgXHUwNWQxXHUwNWUxXHUwNWU0XHUwNWU3IDMuOTAgViBcdTA1ZDVcdTA1ZDRcdTA1ZDJc
dTA1ZDFcdTA1ZGNcdTA1ZWEgXHUwNWQ2XHUwNWU4XHUwNWRkIDAuNTAgQS4iLAogICAgICAgICAg
IndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1
MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWU5XHUwNWRjIFx1
MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoKykgXHUwNWQwXHUwNWRjIEJBVCsgXHUwNWQxXHUwNWQy
XHUwNWQxIHttaWN9LiBcdTA1ZDBcdTA1ZGQgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5
XHUwNWRlXHUwNWQ4XHUwNWU4IEEgXHUwNWUyXHUwNWQzXHUwNWQ5XHUwNWQ5XHUwNWRmIFx1MDVk
MVx1MDVkOFx1MDVkNVx1MDVlOCBcdTA1ZGVcdTA1ZDFcdTA1ZDNcdTA1ZDlcdTA1ZTdcdTA1ZDQg
XHUwNWU3XHUwNWQ1XHUwNWQzXHUwNWRlXHUwNWVhLCBcdTA1ZDRcdTA1ZTlcdTA1ZDBcdTA1ZTgg
XHUwNWQwXHUwNWQ1XHUwNWVhXHUwNWQ1LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAg
ICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1
MDVlOVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZTlcdTA1ZGMgXHUwNWQ0XHUwNWUxXHUwNWU0XHUw
NWU3IChcdTIyMTIpIFx1MDVkMFx1MDVkYyBcdTA1ZTRcdTA1ZDMgQkFUXHUyMjEyIFx1MDVkMVx1
MDVkMlx1MDVkMSB7bWljfS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAog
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
MDVlNFx1MDVlNyAoT1VUUFVUIE9OKS4iLAogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vbiIs
CiAgICAgICAgICAiY2FibGUiOiAiY3V0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAg
InRleHQiOiAiXHUwNWQ0XHUwNWQzXHUwNWRjXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1
ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChPVVRQVVQgT04p
LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IiwKICAgICAgICAgICJjYWJsZSI6ICJyZWd1bGFy
IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWUwXHUw
NWQ3IFx1MDVkMFx1MDVlYSB7bWljfSAxIFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZGUte2Rvbmds
ZX0sIFx1MDVlOVx1MDVlMFx1MDVkOVx1MDVkNFx1MDVkZCBcdTA1ZTJcdTA1ZGMgXHUwNWQ0XHUw
NWU5XHUwNWQ1XHUwNWRjXHUwNWQ3XHUwNWRmLCBcdTA1ZDFcdTA1ZGNcdTA1ZDkgXHUwNWQ3XHUw
NWU0XHUwNWU2XHUwNWQ5XHUwNWRkIFx1MDVkMVx1MDVkOVx1MDVlMFx1MDVkOVx1MDVkNFx1MDVk
ZC4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAg
ICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVkZVx1MDVkN1x1MDVlOVx1MDVkMSBcdTA1ZTlcdTA1ZDVc
dTA1ZGVcdTA1ZTggXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVkNFx1MDVkMlx1MDVkM1x1MDVlOFx1
MDVkNCBcdTA1ZDEte21pY30gXHUwNWQxXHUwNWRiXHUwNWRjIFx1MDVlNlx1MDVlMlx1MDVkMywg
XHUwNWRiXHUwNWRhIFx1MDVlOVx1MDVkMFx1MDVkN1x1MDVlOFx1MDVkOSBcdTA1ZGJcdTA1ZDlc
dTA1ZDFcdTA1ZDVcdTA1ZDkgXHUwNWQ0XHUwNWQ1XHUwNWQwIFx1MDVkN1x1MDVkNVx1MDVkNlx1
MDVlOCBcdTA1ZGNcdTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDUgXHUwNWU3XHUwNWQ5XHUwNWU5XHUw
NWQ1XHUwNWU4LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwK
ICAgICAgImVhY2giOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQxXHUwNWQ0
XHUwNWU3XHUwNWRjXHUwNWQ4XHUwNWQ0IFx1MDVkNFx1MDVkMVx1MDVkMFx1MDVkNCAoMzAgXHUw
NWU5XHUwNWUwXHUwNWQ5XHUwNWQ1XHUwNWVhKTogXHUwNWUxXHUwNWU0XHUwNWQ1XHUwNWU4IDUg
XHUwNWU5XHUwNWUwXHUwNWQ5XHUwNWQ1XHUwNWVhIFx1MDVkZVx1MDVlYVx1MDVkN1x1MDVkOVx1
MDVkY1x1MDVlYVx1MDVkNCwgXHUwNWRiXHUwNWQxXHUwNWQ0IFx1MDVkMFx1MDVlYSBcdTA1ZDlc
dTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3LCBcdTA1ZTFc
dTA1ZTRcdTA1ZDVcdTA1ZTggXHUwNWU5XHUwNWUwXHUwNWQ5XHUwNWQ5XHUwNWQ0IFx1MDVkMFx1
MDVkN1x1MDVlYSBcdTA1ZDVcdTA1ZDRcdTA1ZDNcdTA1ZGNcdTA1ZTcgXHUwNWU5XHUwNWQ1XHUw
NWQxLiBcdTA1ZDBcdTA1ZGMgXHUwNWVhXHUwNWQ5XHUwNWQyXHUwNWUyIFx1MDVkMS17ZG9uZ2xl
fS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAg
ICAgICJ0ZXh0IjogIlx1MDVkMFx1MDVkZCBcdTA1ZDRcdTA1ZDBcdTA1ZDVcdTA1ZDNcdTA1ZDlc
dTA1ZDUgXHUwNWRjXHUwNWQwIFx1MDVkN1x1MDVkNlx1MDVlOCBcdTA1ZTJcdTA1ZDMgXHUwNWUx
XHUwNWQ1XHUwNWUzIFx1MDVkNFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkOFx1MDVkNCwgXHUwNWU4
XHUwNWU5XHUwNWQ1XHUwNWRkIFx1MDVkMVx1MDVkNFx1MDVlMlx1MDVlOFx1MDVkNVx1MDVlYSBc
Ilx1MDVkY1x1MDVkMCBcdTA1ZDdcdTA1ZDZcdTA1ZThcIi4iLAogICAgICAgICAgIndhaXQiOiAi
bmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJmaW5pc2giOiBbXQogICAgfSwKICAgIHsK
ICAgICAgImlkIjogInIwOS10eHB3ci1jdXJyZW50IiwKICAgICAgInN0YWdlIjogNCwKICAgICAg
InRpdGxlIjogIlx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZTlcdTA1ZDlcdTA1ZDNcdTA1
ZDVcdTA1ZTggXHUwNWRlXHUwNWQ1XHUwNWRjIFx1MDVkNlx1MDVlOFx1MDVkZCAoXHUwNWRlXHUw
NWQ4XHUwNWU4IFx1MDVkMFx1MDVkN1x1MDVkMykiLAogICAgICAid2h5IjogIlx1MDVkYlx1MDVk
ZVx1MDVkNCBcdTA1ZGJcdTA1ZGMgZEJtIFx1MDVlMlx1MDVkNVx1MDVkY1x1MDVkNCBcdTA1ZDFc
dTA1ZDZcdTA1ZThcdTA1ZGQuIFx1MDVkMVx1MDVkOVx1MDVkN1x1MDVkMyBcdTA1ZTJcdTA1ZGQg
YTA0IFx1MDVlN1x1MDVkNVx1MDVkMVx1MDVlMiBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWQ0XHUw
NWUxXHUwNWU0XHUwNWU3IFx1MDVkNFx1MDVlMFx1MDVkZVx1MDVkNVx1MDVkYSBcdTA1ZDFcdTA1
ZDlcdTA1ZDVcdTA1ZWFcdTA1ZTggXHUwNWU5XHUwNWU5XHUwNWQ1XHUwNWQ1XHUwNWQ0IFx1MDVk
Y1x1MDVlOVx1MDVkM1x1MDVlOCBcdTA1ZDFcdTA1ZDUuIiwKICAgICAgIm1vZGUiOiAicG93ZXIi
LAogICAgICAicmVjb3JkIjogdHJ1ZSwKICAgICAgInNldHRsZV9zIjogMTUsCiAgICAgICJnZWFy
IjogWwogICAgICAgICJcdTA1ZTFcdTA1ZTRcdTA1ZTciLAogICAgICAgICJcdTA1ZGVcdTA1ZDVc
dTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSAoXHUwNWQ2XHUwNWU4XHUwNWRk
KSIsCiAgICAgICAgIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1
MDVlOCBCIChcdTA1ZGVcdTA1ZWFcdTA1ZDcpIgogICAgICBdLAogICAgICAic2V0dXAiOiBbCiAg
ICAgICAgIlx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZDNcdTA1ZThcdTA1ZGEgXHUwNWRlXHUwNWQ1
XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEsIHtkb25nbGV9IFx1MDVkZVx1
MDVkOFx1MDVlOCBcdTA1ZDBcdTA1ZDdcdTA1ZDMsIFx1MDVkMFx1MDVlMFx1MDVkOFx1MDVlMFx1
MDVkNCBcdTA1ZGVcdTA1ZDdcdTA1ZDVcdTA1ZDFcdTA1ZThcdTA1ZWEuIgogICAgICBdLAogICAg
ICAicGFyYW1zIjogewogICAgICAgICJsaW5rIjogImVzcG5vdyIsCiAgICAgICAgInNyYyI6ICJ0
b25lIiwKICAgICAgICAicmF0ZSI6IDE2MDAwLAogICAgICAgICJjb2RlYyI6ICJhZHBjbSIsCiAg
ICAgICAgImZyYW1lX21zIjogMjAsCiAgICAgICAgImNoIjogNgogICAgICB9LAogICAgICAic3dl
ZXAiOiB7CiAgICAgICAgImtleSI6ICJ0eHB3ciIsCiAgICAgICAgInZhbHVlcyI6IFsKICAgICAg
ICAgIDIsCiAgICAgICAgICA1LAogICAgICAgICAgOCwKICAgICAgICAgIDExLAogICAgICAgICAg
MTQsCiAgICAgICAgICAxNywKICAgICAgICAgIDIwCiAgICAgICAgXQogICAgICB9LAogICAgICAi
c3RlcF9zIjogMTUsCiAgICAgICJzaWduYWwiOiAibm9uZSIsCiAgICAgICJtZXRyaWNzIjogWwog
ICAgICAgICJyc3NpX2F2ZyIsCiAgICAgICAgInJzc2lfbWluIiwKICAgICAgICAibG9zc19wY3Qi
LAogICAgICAgICJqaXR0ZXJfbXMiCiAgICAgIF0sCiAgICAgICJtYW51YWwiOiBbCiAgICAgICAg
Im1BX2F2ZyIsCiAgICAgICAgIlYiLAogICAgICAgICJub3RlcyIKICAgICAgXSwKICAgICAgInBy
ZXAiOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRiXHUwNWQxXHUwNWQ0IFx1
MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUw
NWU0XHUwNWU3IChPVVRQVVQgT0ZGKS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAg
ICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkYlx1MDVkNVx1MDVkNVx1MDVk
ZiBcdTA1ZDFcdTA1ZTFcdTA1ZTRcdTA1ZTcgMy45MCBWIFx1MDVkNVx1MDVkNFx1MDVkMlx1MDVk
MVx1MDVkY1x1MDVlYSBcdTA1ZDZcdTA1ZThcdTA1ZGQgMC41MCBBLiIsCiAgICAgICAgICAid2Fp
dCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRl
XHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEE6IFx1MDVkN1x1MDVk
NVx1MDVkOCBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWRjXHUwNWU5XHUwNWU3XHUwNWUy
IG1BLCBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVkY1x1
MDVlOVx1MDVlN1x1MDVlMiBDT00uIFx1MDVkN1x1MDVkNVx1MDVkMlx1MDVkNCBcdTA1ZTJcdTA1
ZGMgbUEgREMuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7
CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQwXHUwNWQzXHUwNWQ1
XHUwNWRkIFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKCspIFx1MDVkMFx1
MDVkYyBcdTA1ZTlcdTA1ZTdcdTA1ZTIgbUEgXHUwNWU5XHUwNWRjIFx1MDVkZVx1MDVkNVx1MDVk
Y1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBLiIsCiAgICAgICAgICAid2FpdCI6ICJu
ZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQ1
XHUwNWQ4IFx1MDVkZS1DT00gXHUwNWU5XHUwNWRjIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1
MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIFx1MDVkMFx1MDVkYyBcdTA1ZTRcdTA1ZDMgQkFUKyBc
dTA1ZDFcdTA1ZDJcdTA1ZDEge21pY30uIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAg
ICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUw
NWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1
ZTcgKFx1MjIxMikgXHUwNWQwXHUwNWRjIFx1MDVlNFx1MDVkMyBCQVRcdTIyMTIgXHUwNWQxXHUw
NWQyXHUwNWQxIHttaWN9LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAg
ICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5
XHUwNWRlXHUwNWQ4XHUwNWU4IEI6IFx1MDVkN1x1MDVkNVx1MDVkMlx1MDVkNCBcdTA1ZTJcdTA1
ZGMgViBEQy4gXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1
ZTJcdTA1ZGMgQkFUKywgXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVlOVx1MDVkN1x1MDVkNVx1MDVl
OCBcdTA1ZTJcdTA1ZGMgQkFUXHUyMjEyIFx1MDVlOVx1MDVkYyB7bWljfS4iLAogICAgICAgICAg
IndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1
MDVkNVx1MDVkM1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWQ0XHUw
NWQ3XHUwNWVhXHUwNWQ1XHUwNWRhIFx1MDVkZVx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZDBcdTA1
ZWEge21pY30gXHUwNWRjLUJCLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IiwKICAgICAgICAg
ICJjYWJsZSI6ICJjdXQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJc
dTA1ZDBcdTA1ZGQgXHUwNWRiXHUwNWQxXHUwNWRjIFVTQiBcdTA1ZGVcdTA1ZDdcdTA1ZDVcdTA1
ZDFcdTA1ZTggXHUwNWRjLXttaWN9LCBcdTA1ZTBcdTA1ZWFcdTA1ZTcgXHUwNWQwXHUwNWQ1XHUw
NWVhXHUwNWQ1LiIsCiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29mZiIsCiAgICAgICAgICAi
Y2FibGUiOiAicmVndWxhciIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0Ijog
Ilx1MDVkNFx1MDVkM1x1MDVkY1x1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5
XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoT1VUUFVUIE9OKS4gXHUwNWRl
XHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIgXHUwNWU2XHUwNWU4
XHUwNWQ5XHUwNWRhIFx1MDVkY1x1MDVkNFx1MDVlOFx1MDVkMFx1MDVkNVx1MDVlYSAzLjg1IFx1
MDVlMlx1MDVkMyAzLjk1IFYuIiwKICAgICAgICAgICJ3YWl0IjogIm1pY191c2Jfb24iLAogICAg
ICAgICAgImNhYmxlIjogImN1dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0
IjogIlx1MDVkNFx1MDVkM1x1MDVkY1x1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUw
NWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoT1VUUFVUIE9OKS4gXHUw
NWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIgXHUwNWU2XHUw
NWU4XHUwNWQ5XHUwNWRhIFx1MDVkY1x1MDVkNFx1MDVlOFx1MDVkMFx1MDVkNVx1MDVlYSAzLjg1
IFx1MDVlMlx1MDVkMyAzLjk1IFYuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiLAogICAgICAg
ICAgImNhYmxlIjogInJlZ3VsYXIiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4
dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWQwXHUwNWUwXHUwNWQ4XHUw
NWUwXHUwNWQ0IFx1MDVkNFx1MDVkN1x1MDVkOVx1MDVlNlx1MDVkNVx1MDVlMFx1MDVkOVx1MDVl
YSBcdTA1ZGVcdTA1ZDdcdTA1ZDVcdTA1ZDFcdTA1ZThcdTA1ZWEgXHUwNWRjLXttaWN9IChcdTA1
ZGVcdTA1ZDdcdTA1ZDFcdTA1ZTggVS5GTCBcdTA1ZGNcdTA1ZDdcdTA1ZDVcdTA1ZTUgXHUwNWUy
XHUwNWQzIFx1MDVkNFx1MDVlMVx1MDVkNVx1MDVlMykuIiwKICAgICAgICAgICJ3YWl0IjogIm5l
eHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZTBc
dTA1ZDcgXHUwNWQwXHUwNWVhIHttaWN9IDEgXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkZS17ZG9u
Z2xlfSwgXHUwNWU5XHUwNWUwXHUwNWQ5XHUwNWQ0XHUwNWRkIFx1MDVlMlx1MDVkYyBcdTA1ZDRc
dTA1ZTlcdTA1ZDVcdTA1ZGNcdTA1ZDdcdTA1ZGYsIFx1MDVkMVx1MDVkY1x1MDVkOSBcdTA1ZDdc
dTA1ZTRcdTA1ZTZcdTA1ZDlcdTA1ZGQgXHUwNWQxXHUwNWQ5XHUwNWUwXHUwNWQ5XHUwNWQ0XHUw
NWRkLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAg
ImVhY2giOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQxXHUwNWQ2XHUwNWRl
XHUwNWRmIFx1MDVkNFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkOFx1MDVkNCBcdTA1ZDRcdTA1ZTFc
dTA1ZWFcdTA1ZGJcdTA1ZGMgXHUwNWUyXHUwNWRjIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1
MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIFx1MDVkNVx1MDVkNlx1MDVkYlx1MDVkNVx1MDVlOCBc
dTA1ZTJcdTA1ZThcdTA1ZGEgXHUwNWRlXHUwNWRlXHUwNWQ1XHUwNWU2XHUwNWUyLiBcdTA1ZDFc
dTA1ZTFcdTA1ZDVcdTA1ZTMgXHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQzIFx1MDVkMFx1MDVkNVx1
MDVlYVx1MDVkNSAobUEpIFx1MDVkNVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZGVcdTA1ZWFcdTA1
ZDcgXHUwNWRlXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4
IEIgKFYpLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAg
ICAgImZpbmlzaCI6IFtdCiAgICB9LAogICAgewogICAgICAiaWQiOiAiYTAxLXJhbmdlLWVzcG5v
dyIsCiAgICAgICJzdGFnZSI6IDUsCiAgICAgICJ0aXRsZSI6ICJcdTA1ZDhcdTA1ZDVcdTA1ZDVc
dTA1ZDcgXHUwNWU3XHUwNWQ1IFx1MDVlOFx1MDVkMFx1MDVkOVx1MDVkOVx1MDVkNDogRVNQLU5P
VyIsCiAgICAgICJ3aHkiOiAiXHUwNWQ5XHUwNWUyXHUwNWQzIFx1MDVkNFx1MDVkZVx1MDVkNVx1
MDVlNlx1MDVlOCBcdTA1ZDRcdTA1ZDVcdTA1ZDAgMTAgXHUwNWUyXHUwNWQzIDE1IFx1MDVkZVx1
MDVkOFx1MDVlOC4gXHUwNWRlXHUwNWQ1XHUwNWQzXHUwNWQzIFJTU0kgXHUwNWQ1XHUwNWQwXHUw
NWQ1XHUwNWQxXHUwNWQzXHUwNWRmIFx1MDVkMVx1MDVkYlx1MDVkYyBcdTA1ZGVcdTA1ZThcdTA1
ZDdcdTA1ZTcgXHUwNWUyXHUwNWQzIDIwIFx1MDVkZVx1MDVkOFx1MDVlOC4iLAogICAgICAibW9k
ZSI6ICJyYWRpbyIsCiAgICAgICJyZWNvcmQiOiB0cnVlLAogICAgICAic2V0dGxlX3MiOiA1LAog
ICAgICAiZ2VhciI6IFsKICAgICAgICAiXHUwNWUxXHUwNWQ1XHUwNWRjXHUwNWRjXHUwNWVhIExp
UG8gXHUwNWU3XHUwNWQ4XHUwNWUwXHUwNWQ0IiwKICAgICAgICAiXHUwNWUxXHUwNWU4XHUwNWQ4
IFx1MDVkZVx1MDVkM1x1MDVkOVx1MDVkM1x1MDVkNCIsCiAgICAgICAgIlx1MDVkN1x1MDVlNlx1
MDVkNVx1MDVkMVx1MDVkNCBcdTA1ZDBcdTA1ZDUgXHUwNWRiXHUwNWQ5XHUwNWUxXHUwNWQwIgog
ICAgICBdLAogICAgICAic2V0dXAiOiBbCiAgICAgICAgInttaWN9IFx1MDVlMlx1MDVkYyBcdTA1
ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZWEgTGlQbywgXHUwNWUwXHUwNWUyIFx1MDVkMVx1MDVk
ZVx1MDVlMVx1MDVkM1x1MDVlOFx1MDVkNVx1MDVkZiBcdTA1ZDBcdTA1ZDUgXHUwNWQxXHUwNWQ3
XHUwNWQ1XHUwNWU1LiB7ZG9uZ2xlfSBcdTA1ZDEtQkIgXHUwNWRjXHUwNWQwIFx1MDVkNlx1MDVk
Ni4iCiAgICAgIF0sCiAgICAgICJwYXJhbXMiOiB7CiAgICAgICAgImxpbmsiOiAiZXNwbm93IiwK
ICAgICAgICAic3JjIjogInRvbmUiLAogICAgICAgICJyYXRlIjogMTYwMDAsCiAgICAgICAgImNv
ZGVjIjogImFkcGNtIiwKICAgICAgICAiZnJhbWVfbXMiOiAyMCwKICAgICAgICAidHhwd3IiOiAy
MCwKICAgICAgICAiY2giOiA2CiAgICAgIH0sCiAgICAgICJzd2VlcCI6IG51bGwsCiAgICAgICJt
YW51YWxfc3dlZXAiOiB7CiAgICAgICAgImZpZWxkIjogImRpc3RhbmNlX20iLAogICAgICAgICJ2
YWx1ZXMiOiBbCiAgICAgICAgICAxLAogICAgICAgICAgNSwKICAgICAgICAgIDEwLAogICAgICAg
ICAgMTUsCiAgICAgICAgICAyMAogICAgICAgIF0KICAgICAgfSwKICAgICAgInN0ZXBfcyI6IDIw
LAogICAgICAic2lnbmFsIjogIm5vbmUiLAogICAgICAibWV0cmljcyI6IFsKICAgICAgICAicnNz
aV9hdmciLAogICAgICAgICJyc3NpX21pbiIsCiAgICAgICAgImxvc3NfcGN0IiwKICAgICAgICAi
ZHJvcG91dHMiLAogICAgICAgICJkcm9wb3V0X21heF9tcyIsCiAgICAgICAgImppdHRlcl9tcyIK
ICAgICAgXSwKICAgICAgIm1hbnVhbCI6IFsKICAgICAgICAiZGlzdGFuY2VfbSIsCiAgICAgICAg
InJhdGluZyIsCiAgICAgICAgIm5vdGVzIgogICAgICBdLAogICAgICAicHJlcCI6IFsKICAgICAg
ICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZTBcdTA1ZWFcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1
MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZDQtVVNCIFx1MDVkZS17bWljfS4iLAogICAgICAgICAgIndh
aXQiOiAibWljX3VzYl9vZmYiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6
ICJcdTA1ZTBcdTA1ZWFcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVl
NyBcdTA1ZGUte21pY30gKFx1MDVkMFx1MDVkZCBcdTA1ZGVcdTA1ZDdcdTA1ZDVcdTA1ZDFcdTA1
ZTgpLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAg
ICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVlMVx1MDVkNVx1MDVkY1x1MDVk
Y1x1MDVlYSBMaVBvIFx1MDVkOFx1MDVlMlx1MDVkNVx1MDVlMFx1MDVkNCAoXHUwNWRlXHUwNWUy
XHUwNWRjIDMuOCBWKSBcdTA1ZGMte21pY306IFx1MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1
ZGMtQkFUKywgXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVkYy1CQVRcdTIyMTIuIiwKICAg
ICAgICAgICJ3YWl0IjogIm1pY19saW5rIgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAg
InRleHQiOiAiXHUwNWQ1XHUwNWQzXHUwNWQwIFx1MDVlOVx1MDVkNFx1MDVkMFx1MDVlMFx1MDVk
OFx1MDVlMFx1MDVkNCBcdTA1ZDRcdTA1ZDdcdTA1ZDlcdTA1ZTZcdTA1ZDVcdTA1ZTBcdTA1ZDlc
dTA1ZWEgXHUwNWRlXHUwNWQ3XHUwNWQ1XHUwNWQxXHUwNWU4XHUwNWVhIFx1MDVkYy17bWljfSAo
XHUwNWRlXHUwNWQ3XHUwNWQxXHUwNWU4IFUuRkwgXHUwNWRjXHUwNWQ3XHUwNWQ1XHUwNWU1IFx1
MDVlMlx1MDVkMyBcdTA1ZDRcdTA1ZTFcdTA1ZDVcdTA1ZTMpLiIsCiAgICAgICAgICAid2FpdCI6
ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWU5XHUw
NWQ5XHUwNWRkIFx1MDVkMFx1MDVlYSBCQiBcdTA1ZDFcdTA1ZGVcdTA1ZTdcdTA1ZDVcdTA1ZGQg
XHUwNWU3XHUwNWQxXHUwNWQ1XHUwNWUyIFx1MDVkMVx1MDVlN1x1MDVlNlx1MDVkNCBcdTA1ZDRc
dTA1ZGVcdTA1ZTFcdTA1ZDNcdTA1ZThcdTA1ZDVcdTA1ZGYsIHtkb25nbGV9IFx1MDVkZVx1MDVk
N1x1MDVkNVx1MDVkMVx1MDVlOCBcdTA1ZDFcdTA1ZDUgXHUwNWQ1XHUwNWRlXHUwNWQ1XHUwNWQy
XHUwNWQxXHUwNWQ0IDEgXHUwNWRlXHUwNWQ4XHUwNWU4LiIsCiAgICAgICAgICAid2FpdCI6ICJu
ZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImVhY2giOiBbCiAgICAgICAgewogICAgICAg
ICAgInRleHQiOiAiXHUwNWQ0XHUwNWUwXHUwNWQ3IFx1MDVkMFx1MDVlYSB7bWljfSB7dmFsdWV9
IFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZGUte2RvbmdsZX0sIFx1MDVkMVx1MDVkMlx1MDVkNVx1
MDVkMVx1MDVkNCAxIFx1MDVkZVx1MDVkOFx1MDVlOCAoXHUwNWRiXHUwNWQ5XHUwNWUxXHUwNWQw
IFx1MDVkMFx1MDVkNSBcdTA1ZDdcdTA1ZTZcdTA1ZDVcdTA1ZDFcdTA1ZDQpLCBcdTA1ZDBcdTA1
ZTBcdTA1ZDhcdTA1ZTBcdTA1ZDQgXHUwNWQwXHUwNWUwXHUwNWRiXHUwNWQ5XHUwNWVhLiBcdTA1
ZGVcdTA1ZDNcdTA1ZDVcdTA1ZDMgXHUwNWQxXHUwNWUxXHUwNWU4XHUwNWQ4LiIsCiAgICAgICAg
ICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAi
XHUwNWQ3XHUwNWQ2XHUwNWQ1XHUwNWU4IFx1MDVkYy1CQiBcdTA1ZDVcdTA1ZGNcdTA1ZDdcdTA1
ZTUgXCJcdTA1ZDRcdTA1ZDFcdTA1ZDBcIi4gXHUwNWQwXHUwNWQ3XHUwNWU4XHUwNWQ5IFx1MDVk
NFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkOFx1MDVkNCBcdTA1ZDRcdTA1ZDBcdTA1ZDZcdTA1ZGYg
XHUwNWQ1XHUwNWVhXHUwNWRmIFx1MDVlNlx1MDVkOVx1MDVkNVx1MDVkZiAxIFx1MDVlMlx1MDVk
MyA1IFx1MDVkY1x1MDVlNFx1MDVkOSBcdTA1ZDRcdTA1ZTdcdTA1ZDhcdTA1ZDlcdTA1ZTJcdTA1
ZDVcdTA1ZWEuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfQogICAgICBdLAog
ICAgICAiZmluaXNoIjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVlMFx1MDVl
YVx1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWQ1XHUwNWRjXHUwNWRjXHUwNWQ0
IFx1MDVkZS17bWljfSBcdTA1ZDVcdTA1ZDRcdTA1ZDdcdTA1ZDZcdTA1ZTggXHUwNWQwXHUwNWVh
IFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZGNcdTA1ZTRcdTA1ZDNcdTA1ZDlcdTA1ZGQg
XHUwNWRjXHUwNWU0XHUwNWUwXHUwNWQ5IFx1MDVkNFx1MDVkMVx1MDVkM1x1MDVkOVx1MDVlN1x1
MDVkNCBcdTA1ZDRcdTA1ZDFcdTA1ZDBcdTA1ZDQuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQi
CiAgICAgICAgfQogICAgICBdCiAgICB9LAogICAgewogICAgICAiaWQiOiAiYTAyLXJhbmdlLXVk
cCIsCiAgICAgICJzdGFnZSI6IDUsCiAgICAgICJ0aXRsZSI6ICJcdTA1ZDhcdTA1ZDVcdTA1ZDVc
dTA1ZDcgXHUwNWU3XHUwNWQ1IFx1MDVlOFx1MDVkMFx1MDVkOVx1MDVkOVx1MDVkNDogV2lGaSBV
RFAiLAogICAgICAid2h5IjogIlx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNSBcdTA1ZGVcdTA1ZTFc
dTA1ZGNcdTA1ZDVcdTA1ZGMgXHUwNWRiXHUwNWRlXHUwNWQ1IGEwMSBcdTA1ZTJcdTA1ZGQgV2lG
aSBVRFAsIFx1MDVkY1x1MDVkNFx1MDVlOVx1MDVkNVx1MDVkNVx1MDVkMFx1MDVkNCBcdTA1ZDlc
dTA1ZTlcdTA1ZDlcdTA1ZThcdTA1ZDQgXHUwNWQxXHUwNWQ5XHUwNWRmIFx1MDVkNFx1MDVlN1x1
MDVkOVx1MDVlOVx1MDVkNVx1MDVlOFx1MDVkOVx1MDVkZCBcdTA1ZDFcdTA1ZDhcdTA1ZDVcdTA1
ZDVcdTA1ZDcuIiwKICAgICAgIm1vZGUiOiAicmFkaW8iLAogICAgICAicmVjb3JkIjogdHJ1ZSwK
ICAgICAgInNldHRsZV9zIjogNSwKICAgICAgImdlYXIiOiBbCiAgICAgICAgIlx1MDVlMVx1MDVk
NVx1MDVkY1x1MDVkY1x1MDVlYSBMaVBvIFx1MDVlN1x1MDVkOFx1MDVlMFx1MDVkNCIsCiAgICAg
ICAgIlx1MDVlMVx1MDVlOFx1MDVkOCBcdTA1ZGVcdTA1ZDNcdTA1ZDlcdTA1ZDNcdTA1ZDQiLAog
ICAgICAgICJcdTA1ZDdcdTA1ZTZcdTA1ZDVcdTA1ZDFcdTA1ZDQgXHUwNWQwXHUwNWQ1IFx1MDVk
Ylx1MDVkOVx1MDVlMVx1MDVkMCIKICAgICAgXSwKICAgICAgInNldHVwIjogWwogICAgICAgICJ7
bWljfSBcdTA1ZTJcdTA1ZGMgXHUwNWUxXHUwNWQ1XHUwNWRjXHUwNWRjXHUwNWVhIExpUG8sIFx1
MDVlMFx1MDVlMiBcdTA1ZDFcdTA1ZGVcdTA1ZTFcdTA1ZDNcdTA1ZThcdTA1ZDVcdTA1ZGYgXHUw
NWQwXHUwNWQ1IFx1MDVkMVx1MDVkN1x1MDVkNVx1MDVlNS4ge2RvbmdsZX0gXHUwNWQxLUJCIFx1
MDVkY1x1MDVkMCBcdTA1ZDZcdTA1ZDYuIgogICAgICBdLAogICAgICAicGFyYW1zIjogewogICAg
ICAgICJsaW5rIjogInVkcCIsCiAgICAgICAgInNyYyI6ICJ0b25lIiwKICAgICAgICAicmF0ZSI6
IDE2MDAwLAogICAgICAgICJjb2RlYyI6ICJhZHBjbSIsCiAgICAgICAgImZyYW1lX21zIjogMjAs
CiAgICAgICAgInR4cHdyIjogMjAsCiAgICAgICAgImNoIjogNiwKICAgICAgICAid2lmaV9wcyI6
ICJub25lIgogICAgICB9LAogICAgICAic3dlZXAiOiBudWxsLAogICAgICAibWFudWFsX3N3ZWVw
IjogewogICAgICAgICJmaWVsZCI6ICJkaXN0YW5jZV9tIiwKICAgICAgICAidmFsdWVzIjogWwog
ICAgICAgICAgMSwKICAgICAgICAgIDUsCiAgICAgICAgICAxMCwKICAgICAgICAgIDE1LAogICAg
ICAgICAgMjAKICAgICAgICBdCiAgICAgIH0sCiAgICAgICJzdGVwX3MiOiAyMCwKICAgICAgInNp
Z25hbCI6ICJub25lIiwKICAgICAgIm1ldHJpY3MiOiBbCiAgICAgICAgInJzc2lfYXZnIiwKICAg
ICAgICAicnNzaV9taW4iLAogICAgICAgICJsb3NzX3BjdCIsCiAgICAgICAgImRyb3BvdXRzIiwK
ICAgICAgICAiZHJvcG91dF9tYXhfbXMiLAogICAgICAgICJqaXR0ZXJfbXMiLAogICAgICAgICJy
dHRfbXMiCiAgICAgIF0sCiAgICAgICJtYW51YWwiOiBbCiAgICAgICAgImRpc3RhbmNlX20iLAog
ICAgICAgICJyYXRpbmciLAogICAgICAgICJub3RlcyIKICAgICAgXSwKICAgICAgInByZXAiOiBb
CiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWUwXHUwNWVhXHUwNWU3IFx1MDVkMFx1
MDVlYSBcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWQ0LVVTQiBcdTA1ZGUte21pY30uIiwKICAgICAg
ICAgICJ3YWl0IjogIm1pY191c2Jfb2ZmIgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAg
InRleHQiOiAiXHUwNWUwXHUwNWVhXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1
ZTRcdTA1ZTcgXHUwNWRlLXttaWN9IChcdTA1ZDBcdTA1ZGQgXHUwNWRlXHUwNWQ3XHUwNWQ1XHUw
NWQxXHUwNWU4KS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAg
IHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZTFcdTA1ZDVcdTA1
ZGNcdTA1ZGNcdTA1ZWEgTGlQbyBcdTA1ZDhcdTA1ZTJcdTA1ZDVcdTA1ZTBcdTA1ZDQgKFx1MDVk
ZVx1MDVlMlx1MDVkYyAzLjggVikgXHUwNWRjLXttaWN9OiBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1
ZGQgXHUwNWRjLUJBVCssIFx1MDVlOVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZGMtQkFUXHUyMjEy
LiIsCiAgICAgICAgICAid2FpdCI6ICJtaWNfbGluayIKICAgICAgICB9LAogICAgICAgIHsKICAg
ICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVkM1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZDBcdTA1
ZTBcdTA1ZDhcdTA1ZTBcdTA1ZDQgXHUwNWQ0XHUwNWQ3XHUwNWQ5XHUwNWU2XHUwNWQ1XHUwNWUw
XHUwNWQ5XHUwNWVhIFx1MDVkZVx1MDVkN1x1MDVkNVx1MDVkMVx1MDVlOFx1MDVlYSBcdTA1ZGMt
e21pY30gKFx1MDVkZVx1MDVkN1x1MDVkMVx1MDVlOCBVLkZMIFx1MDVkY1x1MDVkN1x1MDVkNVx1
MDVlNSBcdTA1ZTJcdTA1ZDMgXHUwNWQ0XHUwNWUxXHUwNWQ1XHUwNWUzKS4iLAogICAgICAgICAg
IndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1
MDVlOVx1MDVkOVx1MDVkZCBcdTA1ZDBcdTA1ZWEgQkIgXHUwNWQxXHUwNWRlXHUwNWU3XHUwNWQ1
XHUwNWRkIFx1MDVlN1x1MDVkMVx1MDVkNVx1MDVlMiBcdTA1ZDFcdTA1ZTdcdTA1ZTZcdTA1ZDQg
XHUwNWQ0XHUwNWRlXHUwNWUxXHUwNWQzXHUwNWU4XHUwNWQ1XHUwNWRmLCB7ZG9uZ2xlfSBcdTA1
ZGVcdTA1ZDdcdTA1ZDVcdTA1ZDFcdTA1ZTggXHUwNWQxXHUwNWQ1IFx1MDVkNVx1MDVkZVx1MDVk
NVx1MDVkMlx1MDVkMVx1MDVkNCAxIFx1MDVkZVx1MDVkOFx1MDVlOC4iLAogICAgICAgICAgIndh
aXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJlYWNoIjogWwogICAgICAgIHsK
ICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVlMFx1MDVkNyBcdTA1ZDBcdTA1ZWEge21pY30g
e3ZhbHVlfSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWRlLXtkb25nbGV9LCBcdTA1ZDFcdTA1ZDJc
dTA1ZDVcdTA1ZDFcdTA1ZDQgMSBcdTA1ZGVcdTA1ZDhcdTA1ZTggKFx1MDVkYlx1MDVkOVx1MDVl
MVx1MDVkMCBcdTA1ZDBcdTA1ZDUgXHUwNWQ3XHUwNWU2XHUwNWQ1XHUwNWQxXHUwNWQ0KSwgXHUw
NWQwXHUwNWUwXHUwNWQ4XHUwNWUwXHUwNWQ0IFx1MDVkMFx1MDVlMFx1MDVkYlx1MDVkOVx1MDVl
YS4gXHUwNWRlXHUwNWQzXHUwNWQ1XHUwNWQzIFx1MDVkMVx1MDVlMVx1MDVlOFx1MDVkOC4iLAog
ICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0
ZXh0IjogIlx1MDVkN1x1MDVkNlx1MDVkNVx1MDVlOCBcdTA1ZGMtQkIgXHUwNWQ1XHUwNWRjXHUw
NWQ3XHUwNWU1IFwiXHUwNWQ0XHUwNWQxXHUwNWQwXCIuIFx1MDVkMFx1MDVkN1x1MDVlOFx1MDVk
OSBcdTA1ZDRcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDhcdTA1ZDQgXHUwNWQ0XHUwNWQwXHUwNWQ2
XHUwNWRmIFx1MDVkNVx1MDVlYVx1MDVkZiBcdTA1ZTZcdTA1ZDlcdTA1ZDVcdTA1ZGYgMSBcdTA1
ZTJcdTA1ZDMgNSBcdTA1ZGNcdTA1ZTRcdTA1ZDkgXHUwNWQ0XHUwNWU3XHUwNWQ4XHUwNWQ5XHUw
NWUyXHUwNWQ1XHUwNWVhLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAg
ICAgXSwKICAgICAgImZpbmlzaCI6IFsKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1
ZTBcdTA1ZWFcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVkNVx1MDVkY1x1MDVk
Y1x1MDVkNCBcdTA1ZGUte21pY30gXHUwNWQ1XHUwNWQ0XHUwNWQ3XHUwNWQ2XHUwNWU4IFx1MDVk
MFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUwNWRjXHUwNWU0XHUwNWQzXHUwNWQ5
XHUwNWRkIFx1MDVkY1x1MDVlNFx1MDVlMFx1MDVkOSBcdTA1ZDRcdTA1ZDFcdTA1ZDNcdTA1ZDlc
dTA1ZTdcdTA1ZDQgXHUwNWQ0XHUwNWQxXHUwNWQwXHUwNWQ0LiIsCiAgICAgICAgICAid2FpdCI6
ICJuZXh0IgogICAgICAgIH0KICAgICAgXQogICAgfSwKICAgIHsKICAgICAgImlkIjogImEwMy1y
YW5nZS1ibGUiLAogICAgICAic3RhZ2UiOiA1LAogICAgICAidGl0bGUiOiAiXHUwNWQ4XHUwNWQ1
XHUwNWQ1XHUwNWQ3IFx1MDVlN1x1MDVkNSBcdTA1ZThcdTA1ZDBcdTA1ZDlcdTA1ZDlcdTA1ZDQ6
IEJMRSAyTSIsCiAgICAgICJ3aHkiOiAiQkxFIFx1MDVkN1x1MDVkNVx1MDVlMVx1MDVkYSBcdTA1
ZDZcdTA1ZThcdTA1ZGQ7IFx1MDVkNFx1MDVlOVx1MDVkMFx1MDVkY1x1MDVkNCBcdTA1ZDBcdTA1
ZGQgXHUwNWQ0XHUwNWQ1XHUwNWQwIFx1MDVkZVx1MDVkN1x1MDVkNlx1MDVkOVx1MDVlNyAxMCBc
dTA1ZTJcdTA1ZDMgMTUgXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkMS02NCBrYnBzLiIsCiAgICAg
ICJtb2RlIjogInJhZGlvIiwKICAgICAgInJlY29yZCI6IHRydWUsCiAgICAgICJzZXR0bGVfcyI6
IDUsCiAgICAgICJnZWFyIjogWwogICAgICAgICJcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1
ZWEgTGlQbyBcdTA1ZTdcdTA1ZDhcdTA1ZTBcdTA1ZDQiLAogICAgICAgICJcdTA1ZTFcdTA1ZThc
dTA1ZDggXHUwNWRlXHUwNWQzXHUwNWQ5XHUwNWQzXHUwNWQ0IiwKICAgICAgICAiXHUwNWQ3XHUw
NWU2XHUwNWQ1XHUwNWQxXHUwNWQ0IFx1MDVkMFx1MDVkNSBcdTA1ZGJcdTA1ZDlcdTA1ZTFcdTA1
ZDAiCiAgICAgIF0sCiAgICAgICJzZXR1cCI6IFsKICAgICAgICAie21pY30gXHUwNWUyXHUwNWRj
IFx1MDVlMVx1MDVkNVx1MDVkY1x1MDVkY1x1MDVlYSBMaVBvLCBcdTA1ZTBcdTA1ZTIgXHUwNWQx
XHUwNWRlXHUwNWUxXHUwNWQzXHUwNWU4XHUwNWQ1XHUwNWRmIFx1MDVkMFx1MDVkNSBcdTA1ZDFc
dTA1ZDdcdTA1ZDVcdTA1ZTUuIHtkb25nbGV9IFx1MDVkMS1CQiBcdTA1ZGNcdTA1ZDAgXHUwNWQ2
XHUwNWQ2LiIKICAgICAgXSwKICAgICAgInBhcmFtcyI6IHsKICAgICAgICAibGluayI6ICJibGUi
LAogICAgICAgICJzcmMiOiAidG9uZSIsCiAgICAgICAgInJhdGUiOiAxNjAwMCwKICAgICAgICAi
Y29kZWMiOiAiYWRwY20iLAogICAgICAgICJmcmFtZV9tcyI6IDIwLAogICAgICAgICJ0eHB3ciI6
IDIwLAogICAgICAgICJibGVfcGh5IjogIjJtIgogICAgICB9LAogICAgICAic3dlZXAiOiBudWxs
LAogICAgICAibWFudWFsX3N3ZWVwIjogewogICAgICAgICJmaWVsZCI6ICJkaXN0YW5jZV9tIiwK
ICAgICAgICAidmFsdWVzIjogWwogICAgICAgICAgMSwKICAgICAgICAgIDUsCiAgICAgICAgICAx
MCwKICAgICAgICAgIDE1LAogICAgICAgICAgMjAKICAgICAgICBdCiAgICAgIH0sCiAgICAgICJz
dGVwX3MiOiAyMCwKICAgICAgInNpZ25hbCI6ICJub25lIiwKICAgICAgIm1ldHJpY3MiOiBbCiAg
ICAgICAgInJzc2lfYXZnIiwKICAgICAgICAicnNzaV9taW4iLAogICAgICAgICJsb3NzX3BjdCIs
CiAgICAgICAgImRyb3BvdXRzIiwKICAgICAgICAiZHJvcG91dF9tYXhfbXMiLAogICAgICAgICJq
aXR0ZXJfbXMiCiAgICAgIF0sCiAgICAgICJtYW51YWwiOiBbCiAgICAgICAgImRpc3RhbmNlX20i
LAogICAgICAgICJyYXRpbmciLAogICAgICAgICJub3RlcyIKICAgICAgXSwKICAgICAgInByZXAi
OiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWUwXHUwNWVhXHUwNWU3IFx1MDVk
MFx1MDVlYSBcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWQ0LVVTQiBcdTA1ZGUte21pY30uIiwKICAg
ICAgICAgICJ3YWl0IjogIm1pY191c2Jfb2ZmIgogICAgICAgIH0sCiAgICAgICAgewogICAgICAg
ICAgInRleHQiOiAiXHUwNWUwXHUwNWVhXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFc
dTA1ZTRcdTA1ZTcgXHUwNWRlLXttaWN9IChcdTA1ZDBcdTA1ZGQgXHUwNWRlXHUwNWQ3XHUwNWQ1
XHUwNWQxXHUwNWU4KS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAg
ICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZTFcdTA1ZDVc
dTA1ZGNcdTA1ZGNcdTA1ZWEgTGlQbyBcdTA1ZDhcdTA1ZTJcdTA1ZDVcdTA1ZTBcdTA1ZDQgKFx1
MDVkZVx1MDVlMlx1MDVkYyAzLjggVikgXHUwNWRjLXttaWN9OiBcdTA1ZDBcdTA1ZDNcdTA1ZDVc
dTA1ZGQgXHUwNWRjLUJBVCssIFx1MDVlOVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZGMtQkFUXHUy
MjEyLiIsCiAgICAgICAgICAid2FpdCI6ICJtaWNfbGluayIKICAgICAgICB9LAogICAgICAgIHsK
ICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVkM1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZDBc
dTA1ZTBcdTA1ZDhcdTA1ZTBcdTA1ZDQgXHUwNWQ0XHUwNWQ3XHUwNWQ5XHUwNWU2XHUwNWQ1XHUw
NWUwXHUwNWQ5XHUwNWVhIFx1MDVkZVx1MDVkN1x1MDVkNVx1MDVkMVx1MDVlOFx1MDVlYSBcdTA1
ZGMte21pY30gKFx1MDVkZVx1MDVkN1x1MDVkMVx1MDVlOCBVLkZMIFx1MDVkY1x1MDVkN1x1MDVk
NVx1MDVlNSBcdTA1ZTJcdTA1ZDMgXHUwNWQ0XHUwNWUxXHUwNWQ1XHUwNWUzKS4iLAogICAgICAg
ICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0Ijog
Ilx1MDVlOVx1MDVkOVx1MDVkZCBcdTA1ZDBcdTA1ZWEgQkIgXHUwNWQxXHUwNWRlXHUwNWU3XHUw
NWQ1XHUwNWRkIFx1MDVlN1x1MDVkMVx1MDVkNVx1MDVlMiBcdTA1ZDFcdTA1ZTdcdTA1ZTZcdTA1
ZDQgXHUwNWQ0XHUwNWRlXHUwNWUxXHUwNWQzXHUwNWU4XHUwNWQ1XHUwNWRmLCB7ZG9uZ2xlfSBc
dTA1ZGVcdTA1ZDdcdTA1ZDVcdTA1ZDFcdTA1ZTggXHUwNWQxXHUwNWQ1IFx1MDVkNVx1MDVkZVx1
MDVkNVx1MDVkMlx1MDVkMVx1MDVkNCAxIFx1MDVkZVx1MDVkOFx1MDVlOC4iLAogICAgICAgICAg
IndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJlYWNoIjogWwogICAgICAg
IHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVlMFx1MDVkNyBcdTA1ZDBcdTA1ZWEge21p
Y30ge3ZhbHVlfSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWRlLXtkb25nbGV9LCBcdTA1ZDFcdTA1
ZDJcdTA1ZDVcdTA1ZDFcdTA1ZDQgMSBcdTA1ZGVcdTA1ZDhcdTA1ZTggKFx1MDVkYlx1MDVkOVx1
MDVlMVx1MDVkMCBcdTA1ZDBcdTA1ZDUgXHUwNWQ3XHUwNWU2XHUwNWQ1XHUwNWQxXHUwNWQ0KSwg
XHUwNWQwXHUwNWUwXHUwNWQ4XHUwNWUwXHUwNWQ0IFx1MDVkMFx1MDVlMFx1MDVkYlx1MDVkOVx1
MDVlYS4gXHUwNWRlXHUwNWQzXHUwNWQ1XHUwNWQzIFx1MDVkMVx1MDVlMVx1MDVlOFx1MDVkOC4i
LAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAg
ICJ0ZXh0IjogIlx1MDVkN1x1MDVkNlx1MDVkNVx1MDVlOCBcdTA1ZGMtQkIgXHUwNWQ1XHUwNWRj
XHUwNWQ3XHUwNWU1IFwiXHUwNWQ0XHUwNWQxXHUwNWQwXCIuIFx1MDVkMFx1MDVkN1x1MDVlOFx1
MDVkOSBcdTA1ZDRcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDhcdTA1ZDQgXHUwNWQ0XHUwNWQwXHUw
NWQ2XHUwNWRmIFx1MDVkNVx1MDVlYVx1MDVkZiBcdTA1ZTZcdTA1ZDlcdTA1ZDVcdTA1ZGYgMSBc
dTA1ZTJcdTA1ZDMgNSBcdTA1ZGNcdTA1ZTRcdTA1ZDkgXHUwNWQ0XHUwNWU3XHUwNWQ4XHUwNWQ5
XHUwNWUyXHUwNWQ1XHUwNWVhLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0K
ICAgICAgXSwKICAgICAgImZpbmlzaCI6IFsKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJc
dTA1ZTBcdTA1ZWFcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVkNVx1MDVkY1x1
MDVkY1x1MDVkNCBcdTA1ZGUte21pY30gXHUwNWQ1XHUwNWQ0XHUwNWQ3XHUwNWQ2XHUwNWU4IFx1
MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUwNWRjXHUwNWU0XHUwNWQzXHUw
NWQ5XHUwNWRkIFx1MDVkY1x1MDVlNFx1MDVlMFx1MDVkOSBcdTA1ZDRcdTA1ZDFcdTA1ZDNcdTA1
ZDlcdTA1ZTdcdTA1ZDQgXHUwNWQ0XHUwNWQxXHUwNWQwXHUwNWQ0LiIsCiAgICAgICAgICAid2Fp
dCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXQogICAgfSwKICAgIHsKICAgICAgImlkIjogImEw
NC10eHB3ci0xMG0iLAogICAgICAic3RhZ2UiOiA1LAogICAgICAidGl0bGUiOiAiXHUwNWQ0XHUw
NWUxXHUwNWU0XHUwNWU3IFx1MDVlOVx1MDVkOVx1MDVkM1x1MDVkNVx1MDVlOCBcdTA1ZDEtMTAg
XHUwNWRlXHUwNWQ4XHUwNWU4IiwKICAgICAgIndoeSI6ICJcdTA1ZDRcdTA1ZDRcdTA1ZTFcdTA1
ZTRcdTA1ZTcgXHUwNWQ0XHUwNWUwXHUwNWRlXHUwNWQ1XHUwNWRhIFx1MDVkMVx1MDVkOVx1MDVk
NVx1MDVlYVx1MDVlOCBcdTA1ZTlcdTA1ZTJcdTA1ZDVcdTA1ZDMgXHUwNWRlXHUwNWQ3XHUwNWQ2
XHUwNWQ5XHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTdcdTA1ZDlcdTA1ZTlcdTA1ZDVc
dTA1ZTggXHUwNWQxLTEwIFx1MDVkZVx1MDVkOFx1MDVlOC4gXHUwNWQ2XHUwNWQ0IFx1MDVkNFx1
MDVkN1x1MDVkOVx1MDVlMVx1MDVkYlx1MDVkNVx1MDVkZiBcdTA1ZDFcdTA1ZDZcdTA1ZThcdTA1
ZGQgXHUwNWQxXHUwNWRjXHUwNWQ5IFx1MDVkY1x1MDVkMFx1MDVkMVx1MDVkMyBcdTA1ZDBcdTA1
ZDVcdTA1ZDNcdTA1ZDlcdTA1ZDUuIiwKICAgICAgIm1vZGUiOiAicmFkaW8iLAogICAgICAicmVj
b3JkIjogdHJ1ZSwKICAgICAgInNldHRsZV9zIjogMTUsCiAgICAgICJnZWFyIjogWwogICAgICAg
ICJcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZWEgTGlQbyBcdTA1ZTdcdTA1ZDhcdTA1ZTBc
dTA1ZDQiLAogICAgICAgICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1
ZDhcdTA1ZTggQSAoXHUwNWQ2XHUwNWU4XHUwNWRkKSIsCiAgICAgICAgIlx1MDVlMVx1MDVlOFx1
MDVkOCBcdTA1ZGVcdTA1ZDNcdTA1ZDlcdTA1ZDNcdTA1ZDQiCiAgICAgIF0sCiAgICAgICJzZXR1
cCI6IFsKICAgICAgICAie21pY30gXHUwNWUyXHUwNWRjIExpUG8gXHUwNWQzXHUwNWU4XHUwNWRh
IFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBLCAxMCBc
dTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWRlLXtkb25nbGV9LiIKICAgICAgXSwKICAgICAgInBhcmFt
cyI6IHsKICAgICAgICAibGluayI6ICJlc3Bub3ciLAogICAgICAgICJzcmMiOiAidG9uZSIsCiAg
ICAgICAgInJhdGUiOiAxNjAwMCwKICAgICAgICAiY29kZWMiOiAiYWRwY20iLAogICAgICAgICJm
cmFtZV9tcyI6IDIwLAogICAgICAgICJjaCI6IDYKICAgICAgfSwKICAgICAgInN3ZWVwIjogewog
ICAgICAgICJrZXkiOiAidHhwd3IiLAogICAgICAgICJ2YWx1ZXMiOiBbCiAgICAgICAgICAyMCwK
ICAgICAgICAgIDE3LAogICAgICAgICAgMTQsCiAgICAgICAgICAxMSwKICAgICAgICAgIDgsCiAg
ICAgICAgICA1LAogICAgICAgICAgMgogICAgICAgIF0KICAgICAgfSwKICAgICAgInN0ZXBfcyI6
IDIwLAogICAgICAic2lnbmFsIjogIm5vbmUiLAogICAgICAibWV0cmljcyI6IFsKICAgICAgICAi
cnNzaV9hdmciLAogICAgICAgICJyc3NpX21pbiIsCiAgICAgICAgImxvc3NfcGN0IiwKICAgICAg
ICAiZHJvcG91dHMiLAogICAgICAgICJqaXR0ZXJfbXMiCiAgICAgIF0sCiAgICAgICJtYW51YWwi
OiBbCiAgICAgICAgIm1BX2F2ZyIsCiAgICAgICAgImRpc3RhbmNlX20iLAogICAgICAgICJub3Rl
cyIKICAgICAgXSwKICAgICAgInByZXAiOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAi
XHUwNWUwXHUwNWVhXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWQ0
LVVTQiBcdTA1ZDVcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVkZS17
bWljfS4iLAogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vZmYiCiAgICAgICAgfSwKICAgICAg
ICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1
ZGVcdTA1ZDhcdTA1ZTggQTogXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkMFx1MDVkM1x1MDVkNVx1
MDVkZCBcdTA1ZGNcdTA1ZTlcdTA1ZTdcdTA1ZTIgbUEsIFx1MDVlOVx1MDVkN1x1MDVkNVx1MDVl
OCBcdTA1ZGMtQ09NLCBcdTA1ZDdcdTA1ZDVcdTA1ZDJcdTA1ZDQgXHUwNWUyXHUwNWRjIG1BIERD
LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAg
ICAgInRleHQiOiAiXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVlOVx1MDVkYyBcdTA1ZDRc
dTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZDQgXHUwNWQwXHUwNWRjIFx1MDVlOVx1MDVlN1x1
MDVlMiBtQSBcdTA1ZTlcdTA1ZGMgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRl
XHUwNWQ4XHUwNWU4IEEuIENPTSBcdTA1ZTlcdTA1ZGMgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4
XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgXHUwNWQwXHUwNWRjIEJBVCsgXHUwNWU5XHUwNWRj
IHttaWN9LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewog
ICAgICAgICAgInRleHQiOiAiXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVlOVx1MDVkYyBc
dTA1ZDRcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZDQgXHUwNWQwXHUwNWRjIEJBVFx1MjIx
MiBcdTA1ZTlcdTA1ZGMge21pY30uIiwKICAgICAgICAgICJ3YWl0IjogIm1pY19saW5rIgogICAg
ICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ1XHUwNWQzXHUwNWQwIFx1
MDVlOVx1MDVkNFx1MDVkMFx1MDVlMFx1MDVkOFx1MDVlMFx1MDVkNCBcdTA1ZDRcdTA1ZDdcdTA1
ZDlcdTA1ZTZcdTA1ZDVcdTA1ZTBcdTA1ZDlcdTA1ZWEgXHUwNWRlXHUwNWQ3XHUwNWQ1XHUwNWQx
XHUwNWU4XHUwNWVhIFx1MDVkYy17bWljfSAoXHUwNWRlXHUwNWQ3XHUwNWQxXHUwNWU4IFUuRkwg
XHUwNWRjXHUwNWQ3XHUwNWQ1XHUwNWU1IFx1MDVlMlx1MDVkMyBcdTA1ZDRcdTA1ZTFcdTA1ZDVc
dTA1ZTMpLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewog
ICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWUwXHUwNWQ3IFx1MDVkMFx1MDVlYSB7bWljfSBc
dTA1ZDVcdTA1ZDBcdTA1ZWEgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUw
NWQ4XHUwNWU4IEEgMTAgXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkZS17ZG9uZ2xlfSwgXHUwNWQx
XHUwNWQyXHUwNWQ1XHUwNWQxXHUwNWQ0IDEgXHUwNWRlXHUwNWQ4XHUwNWU4LCBcdTA1ZTdcdTA1
ZDUgXHUwNWU4XHUwNWQwXHUwNWQ5XHUwNWQ5XHUwNWQ0LiIsCiAgICAgICAgICAid2FpdCI6ICJu
ZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImVhY2giOiBbCiAgICAgICAgewogICAgICAg
ICAgInRleHQiOiAiXHUwNWRjXHUwNWQ3XHUwNWU1IFwiXHUwNWQ0XHUwNWQxXHUwNWQwXCIgXHUw
NWQ1XHUwNWRjXHUwNWRhIFx1MDVkYy17bWljfSAoXHUwNWQ5XHUwNWU5IDE1IFx1MDVlOVx1MDVl
MFx1MDVkOVx1MDVkNVx1MDVlYSkuIFx1MDVkMVx1MDVkNlx1MDVkZVx1MDVkZiBcdTA1ZDRcdTA1
ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDhcdTA1ZDQgKDIwIFx1MDVlOVx1MDVlMFx1MDVkOVx1MDVkNVx1
MDVlYSkgXHUwNWU3XHUwNWU4XHUwNWQwIFx1MDVkMFx1MDVlYSBcdTA1ZGVcdTA1ZDVcdTA1ZGNc
dTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZDVcdTA1ZDZcdTA1ZGJcdTA1ZDVc
dTA1ZTggXHUwNWRlXHUwNWRlXHUwNWQ1XHUwNWU2XHUwNWUyLiBcdTA1ZDdcdTA1ZDZcdTA1ZDVc
dTA1ZTggXHUwNWQ1XHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQzIG1BIFx1MDVkNS0xMCBcdTA1ZDFc
dTA1ZGVcdTA1ZThcdTA1ZDdcdTA1ZTcuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAg
ICAgfQogICAgICBdLAogICAgICAiZmluaXNoIjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0
IjogIlx1MDVlMFx1MDVlYVx1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWQ1XHUw
NWRjXHUwNWRjXHUwNWQ0IFx1MDVkZS17bWljfSBcdTA1ZDVcdTA1ZDRcdTA1ZDdcdTA1ZDZcdTA1
ZTggXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZGNcdTA1ZTRcdTA1
ZDNcdTA1ZDlcdTA1ZGQgXHUwNWRjXHUwNWU0XHUwNWUwXHUwNWQ5IFx1MDVkNFx1MDVkMVx1MDVk
M1x1MDVkOVx1MDVlN1x1MDVkNCBcdTA1ZDRcdTA1ZDFcdTA1ZDBcdTA1ZDQuIiwKICAgICAgICAg
ICJ3YWl0IjogIm5leHQiCiAgICAgICAgfQogICAgICBdCiAgICB9LAogICAgewogICAgICAiaWQi
OiAiYTA1LWFudGVubmEtb25vZmYiLAogICAgICAic3RhZ2UiOiA1LAogICAgICAidGl0bGUiOiAi
XHUwNWQwXHUwNWUwXHUwNWQ4XHUwNWUwXHUwNWQ0IFx1MDVkN1x1MDVkOVx1MDVlNlx1MDVkNVx1
MDVlMFx1MDVkOVx1MDVlYTogXHUwNWRlXHUwNWQ3XHUwNWQ1XHUwNWQxXHUwNWU4XHUwNWVhIFx1
MDVkZVx1MDVkNVx1MDVkYyBcdTA1ZGVcdTA1ZTBcdTA1ZDVcdTA1ZWFcdTA1ZTdcdTA1ZWEgKDIg
ZEJtKSIsCiAgICAgICJ3aHkiOiAiXHUwNWRiXHUwNWRlXHUwNWQ0IGRCIFx1MDVkNFx1MDVkMFx1
MDVlMFx1MDVkOFx1MDVlMFx1MDVkNCBcdTA1ZDRcdTA1ZDdcdTA1ZDlcdTA1ZTZcdTA1ZDVcdTA1
ZTBcdTA1ZDlcdTA1ZWEgXHUwNWUwXHUwNWQ1XHUwNWVhXHUwNWUwXHUwNWVhLiBcdTA1ZThcdTA1
ZTcgXHUwNWQxLTIgZEJtIFx1MDVkNVx1MDVkY1x1MDVkNlx1MDVkZVx1MDVkZiBcdTA1ZTdcdTA1
ZTZcdTA1ZTgsIFx1MDVkYlx1MDVkOSBcdTA1ZTlcdTA1ZDlcdTA1ZDNcdTA1ZDVcdTA1ZTggXHUw
NWQ3XHUwNWQ2XHUwNWU3IFx1MDVkMVx1MDVkY1x1MDVkOSBcdTA1ZDBcdTA1ZTBcdTA1ZDhcdTA1
ZTBcdTA1ZDQgXHUwNWRlXHUwNWQ3XHUwNWQ2XHUwNWQ5XHUwNWU4IFx1MDVkNFx1MDVlMVx1MDVl
NFx1MDVlNyBcdTA1ZGNcdTA1ZTlcdTA1ZDFcdTA1ZDEuIiwKICAgICAgIm1vZGUiOiAicG93ZXIi
LAogICAgICAicmVjb3JkIjogdHJ1ZSwKICAgICAgInNldHRsZV9zIjogNSwKICAgICAgImdlYXIi
OiBbCiAgICAgICAgIlx1MDVlMVx1MDVlNFx1MDVlNyIKICAgICAgXSwKICAgICAgInNldHVwIjog
WwogICAgICAgICJ7bWljfSBcdTA1ZTJcdTA1ZGMgXHUwNWUxXHUwNWU0XHUwNWU3LCB7ZG9uZ2xl
fSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWQwXHUwNWQ3XHUwNWQzLCB0eHB3ciAyIFx1MDVkMVx1
MDVkY1x1MDVkMVx1MDVkMy4gXHUwNWQ0XHUwNWQ0XHUwNWQyXHUwNWQzXHUwNWU4XHUwNWQ0IFx1
MDVlMFx1MDVlOVx1MDVkZVx1MDVlOFx1MDVlYSBcdTA1ZDEte21pY30gXHUwNWRjXHUwNWU0XHUw
NWUwXHUwNWQ5IFx1MDVkYlx1MDVkYyBcdTA1ZGJcdTA1ZDlcdTA1ZDFcdTA1ZDVcdTA1ZDkuIgog
ICAgICBdLAogICAgICAicGFyYW1zIjogewogICAgICAgICJsaW5rIjogImVzcG5vdyIsCiAgICAg
ICAgInNyYyI6ICJ0b25lIiwKICAgICAgICAicmF0ZSI6IDE2MDAwLAogICAgICAgICJjb2RlYyI6
ICJhZHBjbSIsCiAgICAgICAgImZyYW1lX21zIjogMjAsCiAgICAgICAgInR4cHdyIjogMiwKICAg
ICAgICAiY2giOiA2CiAgICAgIH0sCiAgICAgICJzd2VlcCI6IG51bGwsCiAgICAgICJtYW51YWxf
c3dlZXAiOiB7CiAgICAgICAgImZpZWxkIjogIm5vdGVzIiwKICAgICAgICAidmFsdWVzIjogWwog
ICAgICAgICAgIlx1MDVlMlx1MDVkZCBcdTA1ZDBcdTA1ZTBcdTA1ZDhcdTA1ZTBcdTA1ZDQiLAog
ICAgICAgICAgIlx1MDVkMVx1MDVkY1x1MDVkOSBcdTA1ZDBcdTA1ZTBcdTA1ZDhcdTA1ZTBcdTA1
ZDQiCiAgICAgICAgXQogICAgICB9LAogICAgICAic3RlcF9zIjogOCwKICAgICAgInNpZ25hbCI6
ICJub25lIiwKICAgICAgIm1ldHJpY3MiOiBbCiAgICAgICAgInJzc2lfYXZnIiwKICAgICAgICAi
cnNzaV9taW4iLAogICAgICAgICJsb3NzX3BjdCIKICAgICAgXSwKICAgICAgIm1hbnVhbCI6IFsK
ICAgICAgICAiZGlzdGFuY2VfbSIsCiAgICAgICAgIm5vdGVzIgogICAgICBdLAogICAgICAicHJl
cCI6IFsKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGJcdTA1ZDFcdTA1ZDQgXHUw
NWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1
ZTRcdTA1ZTcgKE9VVFBVVCBPRkYpLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAg
IH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRiXHUwNWQ1XHUwNWQ1XHUwNWRm
IFx1MDVkMVx1MDVlMVx1MDVlNFx1MDVlNyAzLjkwIFYgXHUwNWQ1XHUwNWQ0XHUwNWQyXHUwNWQx
XHUwNWRjXHUwNWVhIFx1MDVkNlx1MDVlOFx1MDVkZCAwLjUwIEEuIiwKICAgICAgICAgICJ3YWl0
IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdc
dTA1ZDVcdTA1ZDggXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVlOVx1MDVkYyBcdTA1ZDRc
dTA1ZTFcdTA1ZTRcdTA1ZTcgKCspIFx1MDVkMFx1MDVkYyBCQVQrIFx1MDVkMVx1MDVkMlx1MDVk
MSB7bWljfS4gXHUwNWQwXHUwNWRkIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVk
ZVx1MDVkOFx1MDVlOCBBIFx1MDVlMlx1MDVkM1x1MDVkOVx1MDVkOVx1MDVkZiBcdTA1ZDFcdTA1
ZDhcdTA1ZDVcdTA1ZTggXHUwNWRlXHUwNWQxXHUwNWQzXHUwNWQ5XHUwNWU3XHUwNWQ0IFx1MDVl
N1x1MDVkNVx1MDVkM1x1MDVkZVx1MDVlYSwgXHUwNWQ0XHUwNWU5XHUwNWQwXHUwNWU4IFx1MDVk
MFx1MDVkNVx1MDVlYVx1MDVkNS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9
LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZTlc
dTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWU5XHUwNWRjIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAo
XHUyMjEyKSBcdTA1ZDBcdTA1ZGMgXHUwNWU0XHUwNWQzIEJBVFx1MjIxMiBcdTA1ZDFcdTA1ZDJc
dTA1ZDEge21pY30uIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAg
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
dTA1ZTcgKE9VVFBVVCBPTikuIiwKICAgICAgICAgICJ3YWl0IjogIm1pY191c2Jfb24iLAogICAg
ICAgICAgImNhYmxlIjogImN1dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0
IjogIlx1MDVkNFx1MDVkM1x1MDVkY1x1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUw
NWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoT1VUUFVUIE9OKS4iLAog
ICAgICAgICAgIndhaXQiOiAibmV4dCIsCiAgICAgICAgICAiY2FibGUiOiAicmVndWxhciIKICAg
ICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVkM1x1MDVkMCBc
dTA1ZTlcdTA1ZDRcdTA1ZDBcdTA1ZTBcdTA1ZDhcdTA1ZTBcdTA1ZDQgXHUwNWQ0XHUwNWQ3XHUw
NWQ5XHUwNWU2XHUwNWQ1XHUwNWUwXHUwNWQ5XHUwNWVhIFx1MDVkZVx1MDVkN1x1MDVkNVx1MDVk
MVx1MDVlOFx1MDVlYSBcdTA1ZGMte21pY30gKFx1MDVkZVx1MDVkN1x1MDVkMVx1MDVlOCBVLkZM
IFx1MDVkY1x1MDVkN1x1MDVkNVx1MDVlNSBcdTA1ZTJcdTA1ZDMgXHUwNWQ0XHUwNWUxXHUwNWQ1
XHUwNWUzKS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsK
ICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVlMFx1MDVkNyBcdTA1ZDBcdTA1ZWEge21pY30g
MSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWRlLXtkb25nbGV9LCBcdTA1ZTlcdTA1ZTBcdTA1ZDlc
dTA1ZDRcdTA1ZGQgXHUwNWUyXHUwNWRjIFx1MDVkNFx1MDVlOVx1MDVkNVx1MDVkY1x1MDVkN1x1
MDVkZiwgXHUwNWQxXHUwNWRjXHUwNWQ5IFx1MDVkN1x1MDVlNFx1MDVlNlx1MDVkOVx1MDVkZCBc
dTA1ZDFcdTA1ZDlcdTA1ZTBcdTA1ZDlcdTA1ZDRcdTA1ZGQuIiwKICAgICAgICAgICJ3YWl0Ijog
Im5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1
ZGVcdTA1ZDdcdTA1ZTlcdTA1ZDEgXHUwNWU5XHUwNWQ1XHUwNWRlXHUwNWU4IHR4cHdyIDIgXHUw
NWQxLXttaWN9LCBcdTA1ZGJcdTA1ZGEgXHUwNWU5XHUwNWQyXHUwNWRkIFx1MDVkMFx1MDVkN1x1
MDVlOFx1MDVkOSBcdTA1ZGJcdTA1ZDlcdTA1ZDFcdTA1ZDVcdTA1ZDkgXHUwNWQ0XHUwNWQ1XHUw
NWQwIFx1MDVlMlx1MDVkNVx1MDVkY1x1MDVkNCBcdTA1ZDFcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1
ZTcgXHUwNWUwXHUwNWRlXHUwNWQ1XHUwNWRhLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0Igog
ICAgICAgIH0KICAgICAgXSwKICAgICAgImVhY2giOiBbCiAgICAgICAgewogICAgICAgICAgInRl
eHQiOiAiXHUwNWRlXHUwNWU2XHUwNWQxIFx1MDVkNFx1MDVkMFx1MDVlMFx1MDVkOFx1MDVlMFx1
MDVkNCBcdTA1ZDFcdTA1ZTZcdTA1ZTJcdTA1ZDMgXHUwNWQ0XHUwNWQ2XHUwNWQ0OiB7dmFsdWV9
LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAg
ICAgInRleHQiOiAiXHUwNWRiXHUwNWQxXHUwNWQ0IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZc
dTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3LiIsCiAgICAgICAgICAi
d2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUw
NWQxXHUwNWU2XHUwNWUyXHUwNWQzIFwiXHUwNWQxXHUwNWRjXHUwNWQ5IFx1MDVkMFx1MDVlMFx1
MDVkOFx1MDVlMFx1MDVkNFwiOiBcdTA1ZTBcdTA1ZWFcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVk
ZVx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZDQtVS5GTCBcdTA1ZDFcdTA1ZGVcdTA1ZTlcdTA1ZDlc
dTA1ZGJcdTA1ZDQgXHUwNWQ5XHUwNWU5XHUwNWU4XHUwNWQ0IFx1MDVkY1x1MDVkZVx1MDVlMlx1
MDVkY1x1MDVkNCwgXHUwNWQxXHUwNWUyXHUwNWQzXHUwNWQ5XHUwNWUwXHUwNWQ1XHUwNWVhLiBc
dTA1ZDFcdTA1ZTZcdTA1ZTJcdTA1ZDMgXCJcdTA1ZTJcdTA1ZGQgXHUwNWQwXHUwNWUwXHUwNWQ4
XHUwNWUwXHUwNWQ0XCI6IFx1MDVkNVx1MDVkM1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZDlcdTA1
ZDAgXHUwNWRlXHUwNWQ3XHUwNWQ1XHUwNWQxXHUwNWU4XHUwNWVhLiIsCiAgICAgICAgICAid2Fp
dCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0
XHUwNWQzXHUwNWRjXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBc
dTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3LiIsCiAgICAgICAgICAid2FpdCI6ICJtaWNf
bGluayIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJmaW5pc2giOiBbCiAgICAgICAgewogICAg
ICAgICAgInRleHQiOiAiXHUwNWRiXHUwNWQxXHUwNWQ0IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1
ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3LiIsCiAgICAgICAg
ICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAi
XHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZDBcdTA1ZTBcdTA1ZDhc
dTA1ZTBcdTA1ZDQgXHUwNWQxXHUwNWQ3XHUwNWQ2XHUwNWU4XHUwNWQ0IFx1MDVkYy17bWljfTog
XHUwNWQ0XHUwNWUwXHUwNWQ3IFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZGVcdTA1ZDdcdTA1ZDFc
dTA1ZTggXHUwNWQ5XHUwNWU5XHUwNWU4IFx1MDVkNVx1MDVkY1x1MDVkN1x1MDVlNSBcdTA1ZTJc
dTA1ZDMgXHUwNWU3XHUwNWRjXHUwNWQ5XHUwNWU3LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0
IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWQzXHUw
NWRjXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUw
NWQ0XHUwNWUxXHUwNWU0XHUwNWU3LiIsCiAgICAgICAgICAid2FpdCI6ICJtaWNfbGluayIKICAg
ICAgICB9CiAgICAgIF0KICAgIH0sCiAgICB7CiAgICAgICJpZCI6ICJhMDYtYW50ZW5uYS1vcmll
bnRhdGlvbiIsCiAgICAgICJzdGFnZSI6IDUsCiAgICAgICJ0aXRsZSI6ICJcdTA1ZGJcdTA1ZDlc
dTA1ZDVcdTA1ZDVcdTA1ZGYgXHUwNWQ0XHUwNWQwXHUwNWUwXHUwNWQ4XHUwNWUwXHUwNWQ0IFx1
MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZGVcdTA1ZDlcdTA1ZTdcdTA1ZThcdTA1ZDVcdTA1ZTRcdTA1
ZDVcdTA1ZGYiLAogICAgICAid2h5IjogIlx1MDVkMFx1MDVlMFx1MDVkOFx1MDVlMFx1MDVkNCBc
dTA1ZTlcdTA1ZDhcdTA1ZDVcdTA1ZDdcdTA1ZDQgXHUwNWRjXHUwNWQwIFx1MDVlN1x1MDVkNVx1
MDVlOFx1MDVlMFx1MDVlYSBcdTA1ZTlcdTA1ZDVcdTA1ZDVcdTA1ZDQgXHUwNWRjXHUwNWRiXHUw
NWRjIFx1MDVkNFx1MDVkYlx1MDVkOVx1MDVkNVx1MDVkNVx1MDVlMFx1MDVkOVx1MDVkZC4gXHUw
NWRlXHUwNWQ1XHUwNWU2XHUwNWQwIFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZGJcdTA1ZDlcdTA1
ZDVcdTA1ZDVcdTA1ZGYgXHUwNWQ0XHUwNWQyXHUwNWU4XHUwNWQ1XHUwNWUyLCBcdTA1ZGJcdTA1
ZDkgXHUwNWQ2XHUwNWQ0IFx1MDVkZVx1MDVkNCBcdTA1ZTlcdTA1ZDlcdTA1ZTdcdTA1ZThcdTA1
ZDQgXHUwNWQxXHUwNWU5XHUwNWQ5XHUwNWRlXHUwNWQ1XHUwNWU5LiIsCiAgICAgICJtb2RlIjog
InJhZGlvIiwKICAgICAgInJlY29yZCI6IHRydWUsCiAgICAgICJzZXR0bGVfcyI6IDUsCiAgICAg
ICJnZWFyIjogWwogICAgICAgICJcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZWEgTGlQbyBc
dTA1ZTdcdTA1ZDhcdTA1ZTBcdTA1ZDQiLAogICAgICAgICJcdTA1ZTFcdTA1ZThcdTA1ZDggXHUw
NWRlXHUwNWQzXHUwNWQ5XHUwNWQzXHUwNWQ0IgogICAgICBdLAogICAgICAic2V0dXAiOiBbCiAg
ICAgICAgInttaWN9IFx1MDVlMlx1MDVkYyBcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZWEg
TGlQbywgMTAgXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkZS17ZG9uZ2xlfSwgXHUwNWU3XHUwNWQ1
IFx1MDVlOFx1MDVkMFx1MDVkOVx1MDVkOVx1MDVkNC4iCiAgICAgIF0sCiAgICAgICJwYXJhbXMi
OiB7CiAgICAgICAgImxpbmsiOiAiZXNwbm93IiwKICAgICAgICAic3JjIjogInRvbmUiLAogICAg
ICAgICJyYXRlIjogMTYwMDAsCiAgICAgICAgImNvZGVjIjogImFkcGNtIiwKICAgICAgICAiZnJh
bWVfbXMiOiAyMCwKICAgICAgICAidHhwd3IiOiA4LAogICAgICAgICJjaCI6IDYKICAgICAgfSwK
ICAgICAgInN3ZWVwIjogbnVsbCwKICAgICAgIm1hbnVhbF9zd2VlcCI6IHsKICAgICAgICAiZmll
bGQiOiAibm90ZXMiLAogICAgICAgICJ2YWx1ZXMiOiBbCiAgICAgICAgICAiMFx1MDBiMCIsCiAg
ICAgICAgICAiOTBcdTAwYjAiLAogICAgICAgICAgIjE4MFx1MDBiMCIsCiAgICAgICAgICAiXHUw
NWU5XHUwNWQ1XHUwNWRiXHUwNWQxIgogICAgICAgIF0KICAgICAgfSwKICAgICAgInN0ZXBfcyI6
IDE1LAogICAgICAic2lnbmFsIjogIm5vbmUiLAogICAgICAibWV0cmljcyI6IFsKICAgICAgICAi
cnNzaV9hdmciLAogICAgICAgICJyc3NpX21pbiIsCiAgICAgICAgImxvc3NfcGN0IiwKICAgICAg
ICAiZHJvcG91dHMiCiAgICAgIF0sCiAgICAgICJtYW51YWwiOiBbCiAgICAgICAgImRpc3RhbmNl
X20iLAogICAgICAgICJub3RlcyIKICAgICAgXSwKICAgICAgInByZXAiOiBbCiAgICAgICAgewog
ICAgICAgICAgInRleHQiOiAiXHUwNWUwXHUwNWVhXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZGJc
dTA1ZDFcdTA1ZGMgXHUwNWQ0LVVTQiBcdTA1ZGUte21pY30uIiwKICAgICAgICAgICJ3YWl0Ijog
Im1pY191c2Jfb2ZmIgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUw
NWUwXHUwNWVhXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUw
NWRlLXttaWN9IChcdTA1ZDBcdTA1ZGQgXHUwNWRlXHUwNWQ3XHUwNWQ1XHUwNWQxXHUwNWU4KS4i
LAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAg
ICJ0ZXh0IjogIlx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1
ZWEgTGlQbyBcdTA1ZDhcdTA1ZTJcdTA1ZDVcdTA1ZTBcdTA1ZDQgKFx1MDVkZVx1MDVlMlx1MDVk
YyAzLjggVikgXHUwNWRjLXttaWN9OiBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWRjLUJB
VCssIFx1MDVlOVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZGMtQkFUXHUyMjEyLiIsCiAgICAgICAg
ICAid2FpdCI6ICJtaWNfbGluayIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0
IjogIlx1MDVkNVx1MDVkM1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZDBcdTA1ZTBcdTA1ZDhcdTA1
ZTBcdTA1ZDQgXHUwNWQ0XHUwNWQ3XHUwNWQ5XHUwNWU2XHUwNWQ1XHUwNWUwXHUwNWQ5XHUwNWVh
IFx1MDVkZVx1MDVkN1x1MDVkNVx1MDVkMVx1MDVlOFx1MDVlYSBcdTA1ZGMte21pY30gKFx1MDVk
ZVx1MDVkN1x1MDVkMVx1MDVlOCBVLkZMIFx1MDVkY1x1MDVkN1x1MDVkNVx1MDVlNSBcdTA1ZTJc
dTA1ZDMgXHUwNWQ0XHUwNWUxXHUwNWQ1XHUwNWUzKS4iLAogICAgICAgICAgIndhaXQiOiAibmV4
dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVlMFx1
MDVkNyBcdTA1ZDBcdTA1ZWEge21pY30gMTAgXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkZS17ZG9u
Z2xlfSwgXHUwNWQxXHUwNWQyXHUwNWQ1XHUwNWQxXHUwNWQ0IDEgXHUwNWRlXHUwNWQ4XHUwNWU4
LCBcdTA1ZTdcdTA1ZDUgXHUwNWU4XHUwNWQwXHUwNWQ5XHUwNWQ5XHUwNWQ0LiB7ZG9uZ2xlfSBc
dTA1ZGNcdTA1ZDAgXHUwNWQ2XHUwNWQ2LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAg
ICAgIH0KICAgICAgXSwKICAgICAgImVhY2giOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQi
OiAiXHUwNWUxXHUwNWQ1XHUwNWQxXHUwNWQxIFx1MDVkMFx1MDVlYSB7bWljfSBcdTA1ZDFcdTA1
ZGVcdTA1ZTdcdTA1ZDVcdTA1ZGQgXHUwNWRjLXt2YWx1ZX06IDBcdTAwYjAgPSBcdTA1ZTRcdTA1
ZTBcdTA1ZDkgXHUwNWQ0XHUwNWQwXHUwNWUwXHUwNWQ4XHUwNWUwXHUwNWQ0IFx1MDVkYy17ZG9u
Z2xlfSwgOTBcdTAwYjAgPSBcdTA1ZTZcdTA1ZDMsIDE4MFx1MDBiMCA9IFx1MDVkMlx1MDVkMSwg
XCJcdTA1ZTlcdTA1ZDVcdTA1ZGJcdTA1ZDFcIiA9IFx1MDVkMFx1MDVkNVx1MDVlNFx1MDVlN1x1
MDVkOSBcdTA1ZTJcdTA1ZGMgXHUwNWQ0XHUwNWRiXHUwNWQ5XHUwNWUxXHUwNWQwLiIsCiAgICAg
ICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQi
OiAiXHUwNWQ3XHUwNWQ2XHUwNWQ1XHUwNWU4IFx1MDVkYy1CQiBcdTA1ZDVcdTA1ZGNcdTA1ZDdc
dTA1ZTUgXCJcdTA1ZDRcdTA1ZDFcdTA1ZDBcIi4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIK
ICAgICAgICB9CiAgICAgIF0sCiAgICAgICJmaW5pc2giOiBbCiAgICAgICAgewogICAgICAgICAg
InRleHQiOiAiXHUwNWUwXHUwNWVhXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1
ZDVcdTA1ZGNcdTA1ZGNcdTA1ZDQgXHUwNWRlLXttaWN9IFx1MDVkNVx1MDVkNFx1MDVkN1x1MDVk
Nlx1MDVlOCBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVkY1x1MDVl
NFx1MDVkM1x1MDVkOVx1MDVkZCBcdTA1ZGNcdTA1ZTRcdTA1ZTBcdTA1ZDkgXHUwNWQ0XHUwNWQx
XHUwNWQzXHUwNWQ5XHUwNWU3XHUwNWQ0IFx1MDVkNFx1MDVkMVx1MDVkMFx1MDVkNC4iLAogICAg
ICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0KICAgIH0sCiAgICB7CiAgICAg
ICJpZCI6ICJhMDctYm9keS1ibG9ja2luZyIsCiAgICAgICJzdGFnZSI6IDUsCiAgICAgICJ0aXRs
ZSI6ICJcdTA1ZDdcdTA1ZTFcdTA1ZDlcdTA1ZGVcdTA1ZWEgXHUwNWQyXHUwNWQ1XHUwNWUzIiwK
ICAgICAgIndoeSI6ICJcdTA1ZDJcdTA1ZDVcdTA1ZTMgXHUwNWQwXHUwNWQzXHUwNWRkIFx1MDVk
MVx1MDVkNVx1MDVkY1x1MDVlMiAyLjQgR0h6LCBcdTA1ZDUte21pY30gXHUwNWQ5XHUwNWQ0XHUw
NWQ5XHUwNWQ0IFx1MDVlMlx1MDVkYyBcdTA1ZDBcdTA1ZDNcdTA1ZGQuIFx1MDVkZVx1MDVkNVx1
MDVkM1x1MDVkMyBcdTA1ZGJcdTA1ZGVcdTA1ZDQgXHUwNWQ5XHUwNWQzIFx1MDVkMFx1MDVkNSBc
dTA1ZDJcdTA1ZDVcdTA1ZTMgXHUwNWRlXHUwNWQ1XHUwNWU4XHUwNWQ5XHUwNWQzXHUwNWQ5XHUw
NWRkLCBcdTA1ZDVcdTA1ZTdcdTA1ZDVcdTA1ZDFcdTA1ZTIgXHUwNWRlXHUwNWU4XHUwNWQ1XHUw
NWQ1XHUwNWQ3IFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZTBcdTA1ZDNcdTA1ZThcdTA1
ZTkuIiwKICAgICAgIm1vZGUiOiAicmFkaW8iLAogICAgICAicmVjb3JkIjogdHJ1ZSwKICAgICAg
InNldHRsZV9zIjogMjAsCiAgICAgICJnZWFyIjogWwogICAgICAgICJcdTA1ZTFcdTA1ZDVcdTA1
ZGNcdTA1ZGNcdTA1ZWEgTGlQbyBcdTA1ZTdcdTA1ZDhcdTA1ZTBcdTA1ZDQiLAogICAgICAgICJc
dTA1ZTFcdTA1ZThcdTA1ZDggXHUwNWRlXHUwNWQzXHUwNWQ5XHUwNWQzXHUwNWQ0IgogICAgICBd
LAogICAgICAic2V0dXAiOiBbCiAgICAgICAgInttaWN9IFx1MDVlMlx1MDVkYyBcdTA1ZTFcdTA1
ZDVcdTA1ZGNcdTA1ZGNcdTA1ZWEgTGlQbywgMTAgXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkZS17
ZG9uZ2xlfSwgXHUwNWU3XHUwNWQ1IFx1MDVlOFx1MDVkMFx1MDVkOVx1MDVkOVx1MDVkNC4iCiAg
ICAgIF0sCiAgICAgICJwYXJhbXMiOiB7CiAgICAgICAgImxpbmsiOiAiZXNwbm93IiwKICAgICAg
ICAic3JjIjogInRvbmUiLAogICAgICAgICJyYXRlIjogMTYwMDAsCiAgICAgICAgImNvZGVjIjog
ImFkcGNtIiwKICAgICAgICAiZnJhbWVfbXMiOiAyMCwKICAgICAgICAidHhwd3IiOiA4LAogICAg
ICAgICJjaCI6IDYKICAgICAgfSwKICAgICAgInN3ZWVwIjogbnVsbCwKICAgICAgIm1hbnVhbF9z
d2VlcCI6IHsKICAgICAgICAiZmllbGQiOiAib2JzdGFjbGUiLAogICAgICAgICJ2YWx1ZXMiOiBb
CiAgICAgICAgICAiXHUwNWQ3XHUwNWQ1XHUwNWU0XHUwNWU5XHUwNWQ5IiwKICAgICAgICAgICJc
dTA1ZDlcdTA1ZDMgXHUwNWUxXHUwNWQ1XHUwNWQyXHUwNWU4XHUwNWVhIiwKICAgICAgICAgICJc
dTA1ZGJcdTA1ZDlcdTA1ZTEgXHUwNWRlXHUwNWQ1XHUwNWRjIiwKICAgICAgICAgICJcdTA1ZGJc
dTA1ZDlcdTA1ZTEgXHUwNWQyXHUwNWQxIFx1MDVkY1x1MDVkM1x1MDVkNVx1MDVlMFx1MDVkMlx1
MDVkYyIKICAgICAgICBdCiAgICAgIH0sCiAgICAgICJzdGVwX3MiOiAyMCwKICAgICAgInNpZ25h
bCI6ICJub25lIiwKICAgICAgIm1ldHJpY3MiOiBbCiAgICAgICAgInJzc2lfYXZnIiwKICAgICAg
ICAicnNzaV9taW4iLAogICAgICAgICJsb3NzX3BjdCIsCiAgICAgICAgImRyb3BvdXRzIiwKICAg
ICAgICAiZHJvcG91dF9tYXhfbXMiCiAgICAgIF0sCiAgICAgICJtYW51YWwiOiBbCiAgICAgICAg
Im9ic3RhY2xlIiwKICAgICAgICAiZGlzdGFuY2VfbSIsCiAgICAgICAgInJhdGluZyIsCiAgICAg
ICAgIm5vdGVzIgogICAgICBdLAogICAgICAicHJlcCI6IFsKICAgICAgICB7CiAgICAgICAgICAi
dGV4dCI6ICJcdTA1ZTBcdTA1ZWFcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkYlx1MDVkMVx1MDVk
YyBcdTA1ZDQtVVNCIFx1MDVkZS17bWljfS4iLAogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9v
ZmYiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZTBcdTA1ZWFc
dTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZGUte21pY30g
KFx1MDVkMFx1MDVkZCBcdTA1ZGVcdTA1ZDdcdTA1ZDVcdTA1ZDFcdTA1ZTgpLiIsCiAgICAgICAg
ICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAi
XHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVlMVx1MDVkNVx1MDVkY1x1MDVkY1x1MDVlYSBMaVBvIFx1
MDVkOFx1MDVlMlx1MDVkNVx1MDVlMFx1MDVkNCAoXHUwNWRlXHUwNWUyXHUwNWRjIDMuOCBWKSBc
dTA1ZGMte21pY306IFx1MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZGMtQkFUKywgXHUwNWU5
XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVkYy1CQVRcdTIyMTIuIiwKICAgICAgICAgICJ3YWl0Ijog
Im1pY19saW5rIgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ1
XHUwNWQzXHUwNWQwIFx1MDVlOVx1MDVkNFx1MDVkMFx1MDVlMFx1MDVkOFx1MDVlMFx1MDVkNCBc
dTA1ZDRcdTA1ZDdcdTA1ZDlcdTA1ZTZcdTA1ZDVcdTA1ZTBcdTA1ZDlcdTA1ZWEgXHUwNWRlXHUw
NWQ3XHUwNWQ1XHUwNWQxXHUwNWU4XHUwNWVhIFx1MDVkYy17bWljfSAoXHUwNWRlXHUwNWQ3XHUw
NWQxXHUwNWU4IFUuRkwgXHUwNWRjXHUwNWQ3XHUwNWQ1XHUwNWU1IFx1MDVlMlx1MDVkMyBcdTA1
ZDRcdTA1ZTFcdTA1ZDVcdTA1ZTMpLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAg
IH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWUxXHUwNWRlXHUwNWRmIFx1MDVl
Mlx1MDVkYyBcdTA1ZDRcdTA1ZThcdTA1ZTZcdTA1ZTRcdTA1ZDQgXHUwNWUwXHUwNWU3XHUwNWQ1
XHUwNWQzXHUwNWQ0IDEwIFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZGUte2RvbmdsZX0sIFx1MDVl
N1x1MDVkNSBcdTA1ZThcdTA1ZDBcdTA1ZDlcdTA1ZDlcdTA1ZDQuIiwKICAgICAgICAgICJ3YWl0
IjogIm5leHQiCiAgICAgICAgfQogICAgICBdLAogICAgICAiZWFjaCI6IFsKICAgICAgICB7CiAg
ICAgICAgICAidGV4dCI6ICJcdTA1ZGVcdTA1ZTZcdTA1ZDEgXHUwNWQxXHUwNWU2XHUwNWUyXHUw
NWQzIFx1MDVkNFx1MDVkNlx1MDVkNDoge3ZhbHVlfS4gXHUwNWRjXHUwNWQ3XHUwNWU1IFwiXHUw
NWQ0XHUwNWQxXHUwNWQwXCIgXHUwNWQ1XHUwNWQ5XHUwNWU5IFx1MDVkY1x1MDVkYSAyMCBcdTA1
ZTlcdTA1ZTBcdTA1ZDlcdTA1ZDVcdTA1ZWEgXHUwNWRjXHUwNWQ0XHUwNWQyXHUwNWQ5XHUwNWUy
OiBcdTA1ZTJcdTA1ZGVcdTA1ZDVcdTA1ZDMgMTAgXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkZS17
ZG9uZ2xlfSBcdTA1ZTJcdTA1ZGQge21pY30gXHUwNWQxXHUwNWRlXHUwNWU2XHUwNWQxIFx1MDVk
NFx1MDVkNlx1MDVkNC4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAg
ICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVlMlx1MDVkZVx1MDVkNVx1MDVkMyBcdTA1ZDFc
dTA1ZGNcdTA1ZDkgXHUwNWRjXHUwNWQ2XHUwNWQ1XHUwNWQ2IFx1MDVlMlx1MDVkMyBcdTA1ZTlc
dTA1ZDRcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDhcdTA1ZDQgXHUwNWUwXHUwNWQyXHUwNWRlXHUw
NWU4XHUwNWVhICgyMCBcdTA1ZTlcdTA1ZTBcdTA1ZDlcdTA1ZDVcdTA1ZWEpLCBcdTA1ZDVcdTA1
ZDBcdTA1ZDYgXHUwNWQ3XHUwNWQ2XHUwNWQ1XHUwNWU4IFx1MDVkYy1CQi4iLAogICAgICAgICAg
IndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJmaW5pc2giOiBbCiAgICAg
ICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWUwXHUwNWVhXHUwNWU3IFx1MDVkMFx1MDVlYSBc
dTA1ZDRcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZDQgXHUwNWRlLXttaWN9IFx1MDVkNVx1
MDVkNFx1MDVkN1x1MDVkNlx1MDVlOCBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUw
NWU3IFx1MDVkY1x1MDVlNFx1MDVkM1x1MDVkOVx1MDVkZCBcdTA1ZGNcdTA1ZTRcdTA1ZTBcdTA1
ZDkgXHUwNWQ0XHUwNWQxXHUwNWQzXHUwNWQ5XHUwNWU3XHUwNWQ0IFx1MDVkNFx1MDVkMVx1MDVk
MFx1MDVkNC4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0KICAg
IH0sCiAgICB7CiAgICAgICJpZCI6ICJhMDgtd2FsbHMiLAogICAgICAic3RhZ2UiOiA1LAogICAg
ICAidGl0bGUiOiAiXHUwNWU3XHUwNWQ5XHUwNWU4XHUwNWQ1XHUwNWVhIFx1MDVkNVx1MDVkZVx1
MDVkYlx1MDVlOVx1MDVkNVx1MDVkY1x1MDVkOVx1MDVkZCIsCiAgICAgICJ3aHkiOiAiXHUwNWRi
XHUwNWRlXHUwNWQ0IFx1MDVkYlx1MDVkYyBcdTA1ZTFcdTA1ZDVcdTA1ZDIgXHUwNWU3XHUwNWQ5
XHUwNWU4IFx1MDVkZVx1MDVkNVx1MDVlOFx1MDVkOVx1MDVkMywgXHUwNWRiXHUwNWQzXHUwNWQ5
IFx1MDVkY1x1MDVkM1x1MDVlMlx1MDVlYSBcdTA1ZDBcdTA1ZGQgMTAgXHUwNWUyXHUwNWQzIDE1
IFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZGVcdTA1ZDdcdTA1ZDZcdTA1ZDlcdTA1ZTdcdTA1ZDlc
dTA1ZGQgXHUwNWQyXHUwNWRkIFx1MDVkMVx1MDVkOVx1MDVkZiBcdTA1ZDdcdTA1ZDNcdTA1ZThc
dTA1ZDlcdTA1ZGQuIiwKICAgICAgIm1vZGUiOiAicmFkaW8iLAogICAgICAicmVjb3JkIjogdHJ1
ZSwKICAgICAgInNldHRsZV9zIjogNSwKICAgICAgImdlYXIiOiBbCiAgICAgICAgIlx1MDVlMVx1
MDVkNVx1MDVkY1x1MDVkY1x1MDVlYSBMaVBvIFx1MDVlN1x1MDVkOFx1MDVlMFx1MDVkNCIsCiAg
ICAgICAgIlx1MDVlMVx1MDVlOFx1MDVkOCBcdTA1ZGVcdTA1ZDNcdTA1ZDlcdTA1ZDNcdTA1ZDQi
CiAgICAgIF0sCiAgICAgICJzZXR1cCI6IFsKICAgICAgICAie21pY30gXHUwNWUyXHUwNWRjIFx1
MDVlMVx1MDVkNVx1MDVkY1x1MDVkY1x1MDVlYSBMaVBvLCBcdTA1ZGVcdTA1ZDVcdTA1ZDZcdTA1
ZDYgXHUwNWQxXHUwNWQ5XHUwNWRmIFx1MDVkN1x1MDVkM1x1MDVlOFx1MDVkOVx1MDVkZC4ge2Rv
bmdsZX0gXHUwNWQxLUJCIFx1MDVkY1x1MDVkMCBcdTA1ZDZcdTA1ZDYuIgogICAgICBdLAogICAg
ICAicGFyYW1zIjogewogICAgICAgICJsaW5rIjogImVzcG5vdyIsCiAgICAgICAgInNyYyI6ICJ0
b25lIiwKICAgICAgICAicmF0ZSI6IDE2MDAwLAogICAgICAgICJjb2RlYyI6ICJhZHBjbSIsCiAg
ICAgICAgImZyYW1lX21zIjogMjAsCiAgICAgICAgInR4cHdyIjogMjAsCiAgICAgICAgImNoIjog
NgogICAgICB9LAogICAgICAic3dlZXAiOiBudWxsLAogICAgICAibWFudWFsX3N3ZWVwIjogewog
ICAgICAgICJmaWVsZCI6ICJvYnN0YWNsZSIsCiAgICAgICAgInZhbHVlcyI6IFsKICAgICAgICAg
ICJcdTA1ZTdcdTA1ZDUgXHUwNWU4XHUwNWQwXHUwNWQ5XHUwNWQ5XHUwNWQ0IiwKICAgICAgICAg
ICJcdTA1ZDNcdTA1ZGNcdTA1ZWEgXHUwNWUyXHUwNWU1IiwKICAgICAgICAgICJcdTA1ZTdcdTA1
ZDlcdTA1ZTggXHUwNWQyXHUwNWQxXHUwNWUxIiwKICAgICAgICAgICJcdTA1ZTdcdTA1ZDlcdTA1
ZTggXHUwNWQxXHUwNWRjXHUwNWQ1XHUwNWU3XHUwNWQ5XHUwNWRkIiwKICAgICAgICAgICIyIFx1
MDVlN1x1MDVkOVx1MDVlOFx1MDVkNVx1MDVlYSIKICAgICAgICBdCiAgICAgIH0sCiAgICAgICJz
dGVwX3MiOiAyMCwKICAgICAgInNpZ25hbCI6ICJub25lIiwKICAgICAgIm1ldHJpY3MiOiBbCiAg
ICAgICAgInJzc2lfYXZnIiwKICAgICAgICAicnNzaV9taW4iLAogICAgICAgICJsb3NzX3BjdCIs
CiAgICAgICAgImRyb3BvdXRzIiwKICAgICAgICAiZHJvcG91dF9tYXhfbXMiCiAgICAgIF0sCiAg
ICAgICJtYW51YWwiOiBbCiAgICAgICAgIm9ic3RhY2xlIiwKICAgICAgICAiZGlzdGFuY2VfbSIs
CiAgICAgICAgIm5vdGVzIgogICAgICBdLAogICAgICAicHJlcCI6IFsKICAgICAgICB7CiAgICAg
ICAgICAidGV4dCI6ICJcdTA1ZTBcdTA1ZWFcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkYlx1MDVk
MVx1MDVkYyBcdTA1ZDQtVVNCIFx1MDVkZS17bWljfS4iLAogICAgICAgICAgIndhaXQiOiAibWlj
X3VzYl9vZmYiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZTBc
dTA1ZWFcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZGUt
e21pY30gKFx1MDVkMFx1MDVkZCBcdTA1ZGVcdTA1ZDdcdTA1ZDVcdTA1ZDFcdTA1ZTgpLiIsCiAg
ICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRl
eHQiOiAiXHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVlMVx1MDVkNVx1MDVkY1x1MDVkY1x1MDVlYSBM
aVBvIFx1MDVkOFx1MDVlMlx1MDVkNVx1MDVlMFx1MDVkNCAoXHUwNWRlXHUwNWUyXHUwNWRjIDMu
OCBWKSBcdTA1ZGMte21pY306IFx1MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZGMtQkFUKywg
XHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVkYy1CQVRcdTIyMTIuIiwKICAgICAgICAgICJ3
YWl0IjogIm1pY19saW5rIgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAi
XHUwNWQ1XHUwNWQzXHUwNWQwIFx1MDVlOVx1MDVkNFx1MDVkMFx1MDVlMFx1MDVkOFx1MDVlMFx1
MDVkNCBcdTA1ZDRcdTA1ZDdcdTA1ZDlcdTA1ZTZcdTA1ZDVcdTA1ZTBcdTA1ZDlcdTA1ZWEgXHUw
NWRlXHUwNWQ3XHUwNWQ1XHUwNWQxXHUwNWU4XHUwNWVhIFx1MDVkYy17bWljfSAoXHUwNWRlXHUw
NWQ3XHUwNWQxXHUwNWU4IFUuRkwgXHUwNWRjXHUwNWQ3XHUwNWQ1XHUwNWU1IFx1MDVlMlx1MDVk
MyBcdTA1ZDRcdTA1ZTFcdTA1ZDVcdTA1ZTMpLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0Igog
ICAgICAgIH0KICAgICAgXSwKICAgICAgImVhY2giOiBbCiAgICAgICAgewogICAgICAgICAgInRl
eHQiOiAiXHUwNWQ0XHUwNWUwXHUwNWQ3IFx1MDVkMFx1MDVlYSB7bWljfSBcdTA1ZGJcdTA1ZGEg
XHUwNWU5XHUwNWQxXHUwNWQ5XHUwNWUwXHUwNWQ1IFx1MDVkY1x1MDVkMVx1MDVkOVx1MDVkZiB7
ZG9uZ2xlfSBcdTA1ZDlcdTA1ZTk6IHt2YWx1ZX0uIFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNSBc
dTA1ZDJcdTA1ZDVcdTA1ZDFcdTA1ZDQgXHUwNWQ1XHUwNWQwXHUwNWQ1XHUwNWVhXHUwNWQ0IFx1
MDVkMFx1MDVkNVx1MDVlOFx1MDVkOVx1MDVkOVx1MDVlMFx1MDVkOFx1MDVlNlx1MDVkOVx1MDVk
NCBcdTA1ZDFcdTA1ZGJcdTA1ZGMgXHUwNWQ0XHUwNWU2XHUwNWUyXHUwNWQzXHUwNWQ5XHUwNWRk
LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAg
ICAgInRleHQiOiAiXHUwNWRlXHUwNWQzXHUwNWQ1XHUwNWQzIFx1MDVkMFx1MDVlYSBcdTA1ZDRc
dTA1ZGVcdTA1ZThcdTA1ZDdcdTA1ZTcgXHUwNWQxXHUwNWUxXHUwNWU4XHUwNWQ4LCBcdTA1ZDdc
dTA1ZDZcdTA1ZDVcdTA1ZTggXHUwNWRjLUJCIFx1MDVkNVx1MDVkY1x1MDVkN1x1MDVlNSBcIlx1
MDVkNFx1MDVkMVx1MDVkMFwiLiBcdTA1ZDBcdTA1ZDdcdTA1ZThcdTA1ZDkgXHUwNWQ0XHUwNWQ0
XHUwNWU3XHUwNWRjXHUwNWQ4XHUwNWQ0IFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkMyBcdTA1ZDBc
dTA1ZWEgXHUwNWQ0XHUwNWRlXHUwNWU4XHUwNWQ3XHUwNWU3LiBcdTA1ZDBcdTA1ZGQgXHUwNWQ0
XHUwNWQwXHUwNWQ1XHUwNWQxXHUwNWQzXHUwNWRmIDEwMCUsIFx1MDVlOFx1MDVlOVx1MDVkNVx1
MDVkZCBcdTA1ZDVcdTA1ZDRcdTA1ZGVcdTA1ZTlcdTA1ZGEuIiwKICAgICAgICAgICJ3YWl0Ijog
Im5leHQiCiAgICAgICAgfQogICAgICBdLAogICAgICAiZmluaXNoIjogWwogICAgICAgIHsKICAg
ICAgICAgICJ0ZXh0IjogIlx1MDVlMFx1MDVlYVx1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUw
NWUxXHUwNWQ1XHUwNWRjXHUwNWRjXHUwNWQ0IFx1MDVkZS17bWljfSBcdTA1ZDVcdTA1ZDRcdTA1
ZDdcdTA1ZDZcdTA1ZTggXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1
ZGNcdTA1ZTRcdTA1ZDNcdTA1ZDlcdTA1ZGQgXHUwNWRjXHUwNWU0XHUwNWUwXHUwNWQ5IFx1MDVk
NFx1MDVkMVx1MDVkM1x1MDVkOVx1MDVlN1x1MDVkNCBcdTA1ZDRcdTA1ZDFcdTA1ZDBcdTA1ZDQu
IiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfQogICAgICBdCiAgICB9LAogICAg
ewogICAgICAiaWQiOiAiYTA5LWRvbmdsZS1wbGFjZW1lbnQiLAogICAgICAic3RhZ2UiOiA1LAog
ICAgICAidGl0bGUiOiAiXHUwNWRlXHUwNWQ5XHUwNWU3XHUwNWQ1XHUwNWRkIFx1MDVkNFx1MDVk
M1x1MDVkNVx1MDVlMFx1MDVkMlx1MDVkYzogXHUwNWQ5XHUwNWU5XHUwNWQ5XHUwNWU4XHUwNWQ1
XHUwNWVhIFx1MDVkMS1CQiBcdTA1ZGVcdTA1ZDVcdTA1ZGMgXHUwNWRiXHUwNWQxXHUwNWRjIFx1
MDVkZVx1MDVkMFx1MDVlOFx1MDVkOVx1MDVkYSIsCiAgICAgICJ3aHkiOiAiXHUwNWQ0XHUwNWRl
XHUwNWQ3XHUwNWU5XHUwNWQxIFx1MDVkN1x1MDVkNVx1MDVlMVx1MDVkZCBcdTA1ZDVcdTA1ZGVc
dTA1ZThcdTA1ZTJcdTA1ZDlcdTA1ZTkgMi40IEdIei4gXHUwNWRlXHUwNWQ1XHUwNWQzXHUwNWQz
IFx1MDVkYlx1MDVkZVx1MDVkNCBcdTA1ZGJcdTA1ZDFcdTA1ZGMgVVNCIFx1MDVkZVx1MDVkMFx1
MDVlOFx1MDVkOVx1MDVkYSBcdTA1ZTlcdTA1ZGVcdTA1ZDVcdTA1ZTZcdTA1ZDlcdTA1ZDAgXHUw
NWQwXHUwNWVhIHtkb25nbGV9IFx1MDVkZVx1MDVkNFx1MDVlNlx1MDVkYyBcdTA1ZGVcdTA1ZDVc
dTA1ZTFcdTA1ZDlcdTA1ZTMuIiwKICAgICAgIm1vZGUiOiAicmFkaW8iLAogICAgICAicmVjb3Jk
IjogdHJ1ZSwKICAgICAgInNldHRsZV9zIjogNSwKICAgICAgImdlYXIiOiBbCiAgICAgICAgIlx1
MDVlMVx1MDVkNVx1MDVkY1x1MDVkY1x1MDVlYSBMaVBvIFx1MDVlN1x1MDVkOFx1MDVlMFx1MDVk
NCIsCiAgICAgICAgIlx1MDVlMVx1MDVlOFx1MDVkOCBcdTA1ZGVcdTA1ZDNcdTA1ZDlcdTA1ZDNc
dTA1ZDQiLAogICAgICAgICJcdTA1ZGJcdTA1ZDFcdTA1ZGMgVVNCIFx1MDVkZVx1MDVkMFx1MDVl
OFx1MDVkOVx1MDVkYSAxIFx1MDVkZVx1MDVkOFx1MDVlOCIKICAgICAgXSwKICAgICAgInNldHVw
IjogWwogICAgICAgICJ7bWljfSBcdTA1ZTJcdTA1ZGMgXHUwNWUxXHUwNWQ1XHUwNWRjXHUwNWRj
XHUwNWVhIExpUG8sIDEwIFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZGUte2RvbmdsZX0sIFx1MDVl
N1x1MDVkNSBcdTA1ZThcdTA1ZDBcdTA1ZDlcdTA1ZDlcdTA1ZDQuIgogICAgICBdLAogICAgICAi
cGFyYW1zIjogewogICAgICAgICJsaW5rIjogImVzcG5vdyIsCiAgICAgICAgInNyYyI6ICJ0b25l
IiwKICAgICAgICAicmF0ZSI6IDE2MDAwLAogICAgICAgICJjb2RlYyI6ICJhZHBjbSIsCiAgICAg
ICAgImZyYW1lX21zIjogMjAsCiAgICAgICAgInR4cHdyIjogOCwKICAgICAgICAiY2giOiA2CiAg
ICAgIH0sCiAgICAgICJzd2VlcCI6IG51bGwsCiAgICAgICJtYW51YWxfc3dlZXAiOiB7CiAgICAg
ICAgImZpZWxkIjogIm5vdGVzIiwKICAgICAgICAidmFsdWVzIjogWwogICAgICAgICAgIlVTQiBc
dTA1ZDlcdTA1ZTlcdTA1ZDlcdTA1ZTgiLAogICAgICAgICAgIlx1MDVkYlx1MDVkMVx1MDVkYyBc
dTA1ZGVcdTA1ZDBcdTA1ZThcdTA1ZDlcdTA1ZGEgMSBcdTA1ZGVcdTA1ZDhcdTA1ZTgiCiAgICAg
ICAgXQogICAgICB9LAogICAgICAic3RlcF9zIjogMjAsCiAgICAgICJzaWduYWwiOiAibm9uZSIs
CiAgICAgICJtZXRyaWNzIjogWwogICAgICAgICJyc3NpX2F2ZyIsCiAgICAgICAgInJzc2lfbWlu
IiwKICAgICAgICAibG9zc19wY3QiLAogICAgICAgICJkcm9wb3V0cyIKICAgICAgXSwKICAgICAg
Im1hbnVhbCI6IFsKICAgICAgICAibm90ZXMiCiAgICAgIF0sCiAgICAgICJwcmVwIjogWwogICAg
ICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVlMFx1MDVlYVx1MDVlNyBcdTA1ZDBcdTA1ZWEg
XHUwNWRiXHUwNWQxXHUwNWRjIFx1MDVkNC1VU0IgXHUwNWRlLXttaWN9LiIsCiAgICAgICAgICAi
d2FpdCI6ICJtaWNfdXNiX29mZiIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0
IjogIlx1MDVlMFx1MDVlYVx1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUw
NWU3IFx1MDVkZS17bWljfSAoXHUwNWQwXHUwNWRkIFx1MDVkZVx1MDVkN1x1MDVkNVx1MDVkMVx1
MDVlOCkuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAg
ICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDFcdTA1ZTggXHUwNWUxXHUwNWQ1XHUwNWRjXHUw
NWRjXHUwNWVhIExpUG8gXHUwNWQ4XHUwNWUyXHUwNWQ1XHUwNWUwXHUwNWQ0IChcdTA1ZGVcdTA1
ZTJcdTA1ZGMgMy44IFYpIFx1MDVkYy17bWljfTogXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1
MDVkYy1CQVQrLCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWRjLUJBVFx1MjIxMi4iLAog
ICAgICAgICAgIndhaXQiOiAibWljX2xpbmsiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAg
ICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWQwXHUwNWUwXHUw
NWQ4XHUwNWUwXHUwNWQ0IFx1MDVkNFx1MDVkN1x1MDVkOVx1MDVlNlx1MDVkNVx1MDVlMFx1MDVk
OVx1MDVlYSBcdTA1ZGVcdTA1ZDdcdTA1ZDVcdTA1ZDFcdTA1ZThcdTA1ZWEgXHUwNWRjLXttaWN9
IChcdTA1ZGVcdTA1ZDdcdTA1ZDFcdTA1ZTggVS5GTCBcdTA1ZGNcdTA1ZDdcdTA1ZDVcdTA1ZTUg
XHUwNWUyXHUwNWQzIFx1MDVkNFx1MDVlMVx1MDVkNVx1MDVlMykuIiwKICAgICAgICAgICJ3YWl0
IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRc
dTA1ZTBcdTA1ZDcgXHUwNWQwXHUwNWVhIHttaWN9IDEwIFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1
ZGUte2RvbmdsZX0sIFx1MDVkMVx1MDVkMlx1MDVkNVx1MDVkMVx1MDVkNCAxIFx1MDVkZVx1MDVk
OFx1MDVlOCwgXHUwNWU3XHUwNWQ1IFx1MDVlOFx1MDVkMFx1MDVkOVx1MDVkOVx1MDVkNC4ge2Rv
bmdsZX0gXHUwNWRjXHUwNWQwIFx1MDVkNlx1MDVkNi4iLAogICAgICAgICAgIndhaXQiOiAibmV4
dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJlYWNoIjogWwogICAgICAgIHsKICAgICAgICAg
ICJ0ZXh0IjogIlx1MDVkZVx1MDVkOVx1MDVlN1x1MDVkNVx1MDVkZCB7ZG9uZ2xlfSBcdTA1ZDFc
dTA1ZTZcdTA1ZTJcdTA1ZDMgXHUwNWQ0XHUwNWQ2XHUwNWQ0OiB7dmFsdWV9LiBcdTA1ZDFcdTA1
ZTZcdTA1ZTJcdTA1ZDMgXCJcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWRlXHUwNWQwXHUwNWU4XHUw
NWQ5XHUwNWRhXCI6IFx1MDVlMFx1MDVlYVx1MDVlNyBcdTA1ZDBcdTA1ZWEge2RvbmdsZX0sIFx1
MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDUgXHUwNWRjXHUwNWRiXHUw
NWQxXHUwNWRjIFx1MDVkZVx1MDVkMFx1MDVlOFx1MDVkOVx1MDVkYSAxIFx1MDVkZVx1MDVkOFx1
MDVlOCwgXHUwNWQ0XHUwNWUwXHUwNWQ3IFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNSBcdTA1ZGVc
dTA1ZDVcdTA1ZDJcdTA1ZDFcdTA1ZDQsIFx1MDVkNVx1MDVkN1x1MDVkYlx1MDVkNCAxMCBcdTA1
ZTlcdTA1ZTBcdTA1ZDlcdTA1ZDVcdTA1ZWEuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAg
ICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZGVcdTA1ZWFc
dTA1ZGYgXHUwNWU5LXtkb25nbGV9IFx1MDVkOVx1MDVlOVx1MDVkZVx1MDVlMiBcdTA1ZDBcdTA1
ZWEge21pY30uIiwKICAgICAgICAgICJ3YWl0IjogIm1pY19saW5rIgogICAgICAgIH0KICAgICAg
XSwKICAgICAgImZpbmlzaCI6IFsKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRc
dTA1ZDdcdTA1ZDZcdTA1ZTggXHUwNWQwXHUwNWVhIHtkb25nbGV9IFx1MDVkOVx1MDVlOVx1MDVk
OVx1MDVlOFx1MDVkNVx1MDVlYSBcdTA1ZGMtQkIgXHUwNWQwXHUwNWRkIFx1MDVlYVx1MDVlOFx1
MDVlNlx1MDVkNCwgXHUwNWQ1XHUwNWQ0XHUwNWRlXHUwNWVhXHUwNWRmIFx1MDVlOVx1MDVkOVx1
MDVkNVx1MDVlNFx1MDVkOVx1MDVlMi4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAg
ICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVlMFx1MDVlYVx1MDVlNyBcdTA1
ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWQ1XHUwNWRjXHUwNWRjXHUwNWQ0IFx1MDVkZS17bWlj
fSBcdTA1ZDVcdTA1ZDRcdTA1ZDdcdTA1ZDZcdTA1ZTggXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVl
MVx1MDVlNFx1MDVlNyBcdTA1ZGNcdTA1ZTRcdTA1ZDNcdTA1ZDlcdTA1ZGQgXHUwNWRjXHUwNWU0
XHUwNWUwXHUwNWQ5IFx1MDVkNFx1MDVkMVx1MDVkM1x1MDVkOVx1MDVlN1x1MDVkNCBcdTA1ZDRc
dTA1ZDFcdTA1ZDBcdTA1ZDQuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfQog
ICAgICBdLAogICAgICAibmVlZHNfZ2VhciI6ICJcdTA1ZGJcdTA1ZDFcdTA1ZGMgVVNCIFx1MDVk
ZVx1MDVkMFx1MDVlOFx1MDVkOVx1MDVkYSAxIFx1MDVkZSciCiAgICB9LAogICAgewogICAgICAi
aWQiOiAiYjAxLWJyb3dub3V0LXN3ZWVwIiwKICAgICAgInN0YWdlIjogNiwKICAgICAgInRpdGxl
IjogIlx1MDVkZVx1MDVlYVx1MDVkNyBcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZDQgXHUw
NWQ5XHUwNWQ1XHUwNWU4XHUwNWQzOiA0LjIgXHUwNWUyXHUwNWQzIDIuOCBWIiwKICAgICAgIndo
eSI6ICJcdTA1ZDBcdTA1ZDlcdTA1ZTRcdTA1ZDQgXHUwNWQ0XHUwNWQwXHUwNWQ1XHUwNWQzXHUw
NWQ5XHUwNWQ1IFx1MDVkNVx1MDVkNFx1MDVlN1x1MDVkOVx1MDVlOVx1MDVkNVx1MDVlOCBcdTA1
ZGVcdTA1ZWFcdTA1ZDdcdTA1ZDlcdTA1ZGNcdTA1ZDlcdTA1ZGQgXHUwNWRjXHUwNWQ0XHUwNWQ5
XHUwNWU0XHUwNWQyXHUwNWUyIFx1MDVkNVx1MDVkMFx1MDVkOVx1MDVlNFx1MDVkNCBcdTA1ZDRc
dTA1ZGNcdTA1ZDVcdTA1ZDcgXHUwNWRlXHUwNWVhXHUwNWQwXHUwNWU0XHUwNWUxLiBcdTA1ZTdc
dTA1ZDVcdTA1ZDFcdTA1ZTIgXHUwNWRlXHUwNWVhXHUwNWQ3IFx1MDVlMFx1MDVkOVx1MDVlYVx1
MDVkNVx1MDVlNyBcdTA1ZDVcdTA1ZTBcdTA1ZTRcdTA1ZDcgXHUwNWUxXHUwNWQ1XHUwNWRjXHUw
NWRjXHUwNWQ0IFx1MDVlOVx1MDVkOVx1MDVkZVx1MDVkNVx1MDVlOVx1MDVkOS4iLAogICAgICAi
bW9kZSI6ICJwb3dlciIsCiAgICAgICJyZWNvcmQiOiB0cnVlLAogICAgICAic2V0dGxlX3MiOiAx
NSwKICAgICAgImdlYXIiOiBbCiAgICAgICAgIlx1MDVlMVx1MDVlNFx1MDVlNyIsCiAgICAgICAg
Ilx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIChcdTA1
ZDZcdTA1ZThcdTA1ZGQpIiwKICAgICAgICAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5
XHUwNWRlXHUwNWQ4XHUwNWU4IEIgKFx1MDVkZVx1MDVlYVx1MDVkNykiCiAgICAgIF0sCiAgICAg
ICJzZXR1cCI6IFsKICAgICAgICAiXHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVkM1x1MDVlOFx1MDVk
YSBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSwgXHUw
NWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIgXHUwNWUyXHUw
NWRjIFx1MDVkNFx1MDVlNFx1MDVkM1x1MDVkOVx1MDVkZCwge2RvbmdsZX0gXHUwNWRlXHUwNWQ4
XHUwNWU4IFx1MDVkMFx1MDVkN1x1MDVkMy4iCiAgICAgIF0sCiAgICAgICJwYXJhbXMiOiB7CiAg
ICAgICAgImxpbmsiOiAiZXNwbm93IiwKICAgICAgICAic3JjIjogInRvbmUiLAogICAgICAgICJy
YXRlIjogMTYwMDAsCiAgICAgICAgImNvZGVjIjogImFkcGNtIiwKICAgICAgICAiZnJhbWVfbXMi
OiAyMCwKICAgICAgICAidHhwd3IiOiAyMCwKICAgICAgICAiY3B1IjogMjQwCiAgICAgIH0sCiAg
ICAgICJzd2VlcCI6IG51bGwsCiAgICAgICJtYW51YWxfc3dlZXAiOiB7CiAgICAgICAgImZpZWxk
IjogIlYiLAogICAgICAgICJ2YWx1ZXMiOiBbCiAgICAgICAgICA0LjIsCiAgICAgICAgICAzLjks
CiAgICAgICAgICAzLjcsCiAgICAgICAgICAzLjUsCiAgICAgICAgICAzLjQsCiAgICAgICAgICAz
LjMsCiAgICAgICAgICAzLjIsCiAgICAgICAgICAzLjEsCiAgICAgICAgICAzLAogICAgICAgICAg
Mi45LAogICAgICAgICAgMi44CiAgICAgICAgXQogICAgICB9LAogICAgICAic3RlcF9zIjogMTUs
CiAgICAgICJzaWduYWwiOiAibm9uZSIsCiAgICAgICJtZXRyaWNzIjogWwogICAgICAgICJsb3Nz
X3BjdCIsCiAgICAgICAgImRyb3BvdXRzIiwKICAgICAgICAic25yX2RiIiwKICAgICAgICAidGhk
X3BjdCIsCiAgICAgICAgInRlbXBfYyIsCiAgICAgICAgInJzc2lfYXZnIgogICAgICBdLAogICAg
ICAibWFudWFsIjogWwogICAgICAgICJWIiwKICAgICAgICAibUFfYXZnIiwKICAgICAgICAibm90
ZXMiCiAgICAgIF0sCiAgICAgICJwcmVwIjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0Ijog
Ilx1MDVkYlx1MDVkMVx1MDVkNCBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQw
XHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoT1VUUFVUIE9GRikuIiwKICAgICAgICAg
ICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJc
dTA1ZGJcdTA1ZDVcdTA1ZDVcdTA1ZGYgXHUwNWQxXHUwNWUxXHUwNWU0XHUwNWU3IDMuOTAgViBc
dTA1ZDVcdTA1ZDRcdTA1ZDJcdTA1ZDFcdTA1ZGNcdTA1ZWEgXHUwNWQ2XHUwNWU4XHUwNWRkIDAu
NTAgQS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAg
ICAgICAgICJ0ZXh0IjogIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVk
OFx1MDVlOCBBOiBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1
MDVkY1x1MDVlOVx1MDVlN1x1MDVlMiBtQSwgXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVlOVx1MDVk
N1x1MDVkNVx1MDVlOCBcdTA1ZGNcdTA1ZTlcdTA1ZTdcdTA1ZTIgQ09NLiBcdTA1ZDdcdTA1ZDVc
dTA1ZDJcdTA1ZDQgXHUwNWUyXHUwNWRjIG1BIERDLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0
IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQ1XHUw
NWQ4IFx1MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZTlcdTA1ZGMgXHUwNWQ0XHUwNWUxXHUw
NWU0XHUwNWU3ICgrKSBcdTA1ZDBcdTA1ZGMgXHUwNWU5XHUwNWU3XHUwNWUyIG1BIFx1MDVlOVx1
MDVkYyBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQS4i
LAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAg
ICJ0ZXh0IjogIlx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZGUtQ09NIFx1MDVlOVx1MDVkYyBcdTA1
ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZDBcdTA1
ZGMgXHUwNWU0XHUwNWQzIEJBVCsgXHUwNWQxXHUwNWQyXHUwNWQxIHttaWN9LiIsCiAgICAgICAg
ICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAi
XHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVlOVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZTlcdTA1ZGMg
XHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChcdTIyMTIpIFx1MDVkMFx1MDVkYyBcdTA1ZTRcdTA1
ZDMgQkFUXHUyMjEyIFx1MDVkMVx1MDVkMlx1MDVkMSB7bWljfS4iLAogICAgICAgICAgIndhaXQi
OiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkZVx1
MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCOiBcdTA1ZDdcdTA1ZDVc
dTA1ZDJcdTA1ZDQgXHUwNWUyXHUwNWRjIFYgREMuIFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDBc
dTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWUyXHUwNWRjIEJBVCssIFx1MDVkN1x1MDVkNVx1MDVkOCBc
dTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWUyXHUwNWRjIEJBVFx1MjIxMiBcdTA1ZTlcdTA1
ZGMge21pY30uIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7
CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWRi
XHUwNWQxXHUwNWRjIFx1MDVkNFx1MDVkN1x1MDVlYVx1MDVkNVx1MDVkYSBcdTA1ZGVcdTA1ZDdc
dTA1ZDFcdTA1ZTggXHUwNWQwXHUwNWVhIHttaWN9IFx1MDVkYy1CQi4iLAogICAgICAgICAgIndh
aXQiOiAibmV4dCIsCiAgICAgICAgICAiY2FibGUiOiAiY3V0IgogICAgICAgIH0sCiAgICAgICAg
ewogICAgICAgICAgInRleHQiOiAiXHUwNWQwXHUwNWRkIFx1MDVkYlx1MDVkMVx1MDVkYyBVU0Ig
XHUwNWRlXHUwNWQ3XHUwNWQ1XHUwNWQxXHUwNWU4IFx1MDVkYy17bWljfSwgXHUwNWUwXHUwNWVh
XHUwNWU3IFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNS4iLAogICAgICAgICAgIndhaXQiOiAibWlj
X3VzYl9vZmYiLAogICAgICAgICAgImNhYmxlIjogInJlZ3VsYXIiCiAgICAgICAgfSwKICAgICAg
ICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZDNcdTA1ZGNcdTA1ZTcgXHUwNWQwXHUw
NWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1
ZTcgKE9VVFBVVCBPTikuIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVk
OFx1MDVlOCBCIFx1MDVlNlx1MDVlOFx1MDVkOVx1MDVkYSBcdTA1ZGNcdTA1ZDRcdTA1ZThcdTA1
ZDBcdTA1ZDVcdTA1ZWEgMy44NSBcdTA1ZTJcdTA1ZDMgMy45NSBWLiIsCiAgICAgICAgICAid2Fp
dCI6ICJtaWNfdXNiX29uIiwKICAgICAgICAgICJjYWJsZSI6ICJjdXQiCiAgICAgICAgfSwKICAg
ICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZDNcdTA1ZGNcdTA1ZTcgXHUwNWQw
XHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRc
dTA1ZTcgKE9VVFBVVCBPTikuIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1
MDVkOFx1MDVlOCBCIFx1MDVlNlx1MDVlOFx1MDVkOVx1MDVkYSBcdTA1ZGNcdTA1ZDRcdTA1ZThc
dTA1ZDBcdTA1ZDVcdTA1ZWEgMy44NSBcdTA1ZTJcdTA1ZDMgMy45NSBWLiIsCiAgICAgICAgICAi
d2FpdCI6ICJuZXh0IiwKICAgICAgICAgICJjYWJsZSI6ICJyZWd1bGFyIgogICAgICAgIH0sCiAg
ICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWUwXHUwNWQ3IFx1MDVkMFx1MDVl
YSB7bWljfSAxIFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZGUte2RvbmdsZX0sIFx1MDVlOVx1MDVl
MFx1MDVkOVx1MDVkNFx1MDVkZCBcdTA1ZTJcdTA1ZGMgXHUwNWQ0XHUwNWU5XHUwNWQ1XHUwNWRj
XHUwNWQ3XHUwNWRmLCBcdTA1ZDFcdTA1ZGNcdTA1ZDkgXHUwNWQ3XHUwNWU0XHUwNWU2XHUwNWQ5
XHUwNWRkIFx1MDVkMVx1MDVkOVx1MDVlMFx1MDVkOVx1MDVkNFx1MDVkZC4iLAogICAgICAgICAg
IndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1
MDVlOFx1MDVlNyBcdTA1ZDlcdTA1ZThcdTA1ZDlcdTA1ZDNcdTA1ZDQsIFx1MDVlNlx1MDVlMlx1
MDVkMyBcdTA1ZDBcdTA1ZDdcdTA1ZThcdTA1ZDkgXHUwNWU2XHUwNWUyXHUwNWQzLiBcdTA1ZDBc
dTA1ZGQge21pY30gXHUwNWQ0XHUwNWVhXHUwNWQwXHUwNWU0XHUwNWUxLCBcdTA1ZThcdTA1ZTlc
dTA1ZDVcdTA1ZGQgXHUwNWQxXHUwNWQ0XHUwNWUyXHUwNWU4XHUwNWQ1XHUwNWVhIFx1MDVkNVx1
MDVkNFx1MDVlMlx1MDVkY1x1MDVkNCBcdTA1ZGMtMy45MCBWIFx1MDVkY1x1MDVlNFx1MDVlMFx1
MDVkOSBcdTA1ZGJcdTA1ZGMgXHUwNWQzXHUwNWQxXHUwNWU4IFx1MDVkMFx1MDVkN1x1MDVlOC4i
LAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJlYWNo
IjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkYlx1MDVkNVx1MDVkNVx1MDVk
ZiBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVkYlx1MDVkYSBcdTA1
ZTlcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiBcdTA1
ZGVcdTA1ZThcdTA1ZDBcdTA1ZDQge3ZhbHVlfSBWIChcdTAwYjEwLjAyKS4iLAogICAgICAgICAg
IndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1
MDVkMVx1MDVkNlx1MDVkZVx1MDVkZiBcdTA1ZDRcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDhcdTA1
ZDQgXHUwNWQ0XHUwNWUxXHUwNWVhXHUwNWRiXHUwNWRjIFx1MDVlMlx1MDVkYyBcdTA1ZGVcdTA1
ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZDVcdTA1ZDZcdTA1
ZGJcdTA1ZDVcdTA1ZTggXHUwNWUyXHUwNWU4XHUwNWRhIFx1MDVkZVx1MDVkZVx1MDVkNVx1MDVl
Nlx1MDVlMi4gXHUwNWQxXHUwNWUxXHUwNWQ1XHUwNWUzIFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVk
MyBcdTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDUgKG1BKSBcdTA1ZDVcdTA1ZDBcdTA1ZWEgXHUwNWQ0
XHUwNWRlXHUwNWVhXHUwNWQ3IFx1MDVkZVx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1
MDVkZVx1MDVkOFx1MDVlOCBCIChWKS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAg
ICB9CiAgICAgIF0sCiAgICAgICJmaW5pc2giOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQi
OiAiXHUwNWQ0XHUwNWQ3XHUwNWQ2XHUwNWU4IFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1
ZTRcdTA1ZTcgXHUwNWRjLTMuOTAgVi4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAg
ICB9CiAgICAgIF0KICAgIH0sCiAgICB7CiAgICAgICJpZCI6ICJiMDItbGlwby1zYWciLAogICAg
ICAic3RhZ2UiOiA2LAogICAgICAidGl0bGUiOiAiXHUwNWUxXHUwNWQ1XHUwNWRjXHUwNWRjXHUw
NWVhIExpUG8gXHUwNWU3XHUwNWQ4XHUwNWUwXHUwNWQ0OiBcdTA1ZTlcdTA1ZTdcdTA1ZDlcdTA1
ZTJcdTA1ZWEgXHUwNWRlXHUwNWVhXHUwNWQ3IFx1MDVkMVx1MDVlNFx1MDVlOFx1MDVlNlx1MDVk
OSBcdTA1ZTlcdTA1ZDlcdTA1ZDNcdTA1ZDVcdTA1ZTgiLAogICAgICAid2h5IjogIlx1MDVkY1x1
MDVlMVx1MDVkNVx1MDVkY1x1MDVkY1x1MDVkNCBcdTA1ZTdcdTA1ZDhcdTA1ZTBcdTA1ZDQgXHUw
NWQ5XHUwNWU5IFx1MDVkNFx1MDVlYVx1MDVlMFx1MDVkMlx1MDVkM1x1MDVkNVx1MDVlYSBcdTA1
ZTRcdTA1ZTBcdTA1ZDlcdTA1ZGVcdTA1ZDlcdTA1ZWEsIFx1MDVkNVx1MDVlNFx1MDVlOFx1MDVl
Nlx1MDVkOSBcdTA1ZTlcdTA1ZDlcdTA1ZDNcdTA1ZDVcdTA1ZTggXHUwNWRlXHUwNWQ1XHUwNWU4
XHUwNWQ5XHUwNWQzXHUwNWQ5XHUwNWRkIFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZGVcdTA1ZWFc
dTA1ZDcgXHUwNWRjXHUwNWU4XHUwNWQyXHUwNWUyLiBcdTA1ZGVcdTA1ZThcdTA1ZDBcdTA1ZDQg
XHUwNWQwXHUwNWRkIFx1MDVkNFx1MDVlMVx1MDVkNVx1MDVkY1x1MDVkY1x1MDVkNCBcdTA1ZTlc
dTA1ZDFcdTA1ZDdcdTA1ZThcdTA1ZTBcdTA1ZDUgXHUwNWVhXHUwNWQwXHUwNWVhXHUwNWQ3XHUw
NWRjIFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZGNcdTA1ZDVcdTA1ZDcgXHUwNWQxXHUwNWQ0XHUw
NWUxXHUwNWU0XHUwNWU3IFx1MDVkMlx1MDVkMVx1MDVkNVx1MDVkNC4iLAogICAgICAibW9kZSI6
ICJwb3dlciIsCiAgICAgICJyZWNvcmQiOiB0cnVlLAogICAgICAic2V0dGxlX3MiOiA1LAogICAg
ICAiZ2VhciI6IFsKICAgICAgICAiXHUwNWUxXHUwNWQ1XHUwNWRjXHUwNWRjXHUwNWVhIExpUG8g
XHUwNWU3XHUwNWQ4XHUwNWUwXHUwNWQ0IiwKICAgICAgICAiXHUwNWUxXHUwNWU3XHUwNWQ1XHUw
NWU0ICsgXHUwNWU0XHUwNWU4XHUwNWQ1XHUwNWQxIiwKICAgICAgICAiXHUwNWRlXHUwNWQ1XHUw
NWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIgKFx1MDVkZVx1MDVlYVx1MDVkNyki
CiAgICAgIF0sCiAgICAgICJzZXR1cCI6IFsKICAgICAgICAie21pY30gXHUwNWUyXHUwNWRjIFx1
MDVlMVx1MDVkNVx1MDVkY1x1MDVkY1x1MDVlYSBMaVBvLCBcdTA1ZTFcdTA1ZTdcdTA1ZDVcdTA1
ZTQgXHUwNWQ1XHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4
IEIgXHUwNWUyXHUwNWRjIFx1MDVkNFx1MDVlNFx1MDVkM1x1MDVkOVx1MDVkZCwge2RvbmdsZX0g
XHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkMFx1MDVkN1x1MDVkMy4iCiAgICAgIF0sCiAgICAgICJw
YXJhbXMiOiB7CiAgICAgICAgImxpbmsiOiAiZXNwbm93IiwKICAgICAgICAic3JjIjogInRvbmUi
LAogICAgICAgICJyYXRlIjogMTYwMDAsCiAgICAgICAgImNvZGVjIjogImFkcGNtIiwKICAgICAg
ICAiZnJhbWVfbXMiOiAyMCwKICAgICAgICAiY3B1IjogMjQwCiAgICAgIH0sCiAgICAgICJzd2Vl
cCI6IHsKICAgICAgICAia2V5IjogInR4cHdyIiwKICAgICAgICAidmFsdWVzIjogWwogICAgICAg
ICAgOCwKICAgICAgICAgIDE0LAogICAgICAgICAgMjAKICAgICAgICBdCiAgICAgIH0sCiAgICAg
ICJzdGVwX3MiOiAyMCwKICAgICAgInNpZ25hbCI6ICJub25lIiwKICAgICAgIm1ldHJpY3MiOiBb
CiAgICAgICAgImxvc3NfcGN0IiwKICAgICAgICAiZHJvcG91dHMiLAogICAgICAgICJkcm9wb3V0
X21heF9tcyIKICAgICAgXSwKICAgICAgIm1hbnVhbCI6IFsKICAgICAgICAiViIsCiAgICAgICAg
IlZfc2FnIiwKICAgICAgICAibm90ZXMiCiAgICAgIF0sCiAgICAgICJwcmVwIjogWwogICAgICAg
IHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkYlx1MDVkMVx1MDVkNCBcdTA1ZDBcdTA1ZWEgXHUw
NWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1
ZDVcdTA1ZTBcdTA1ZWFcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkN1x1MDVkNVx1MDVkOFx1MDVk
OSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUwNWQ1XHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4
XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgXHUwNWRlLXttaWN9LiIsCiAgICAgICAgICAid2Fp
dCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ3
XHUwNWQxXHUwNWU4IFx1MDVlMVx1MDVkNVx1MDVkY1x1MDVkY1x1MDVlYSBMaVBvIChcdTA1ZThc
dTA1ZTlcdTA1ZDVcdTA1ZGQgXHUwNWQxXHUwNWQ0XHUwNWUyXHUwNWU4XHUwNWQ1XHUwNWVhIFx1
MDVkM1x1MDVkMlx1MDVkZCBcdTA1ZDUtbUFoKTogXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1
MDVkYy1CQVQrLCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWRjLUJBVFx1MjIxMiBcdTA1
ZTlcdTA1ZGMge21pY30uIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAg
ICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0
XHUwNWRiXHUwNWQxXHUwNWRjIFx1MDVkNFx1MDVkN1x1MDVlYVx1MDVkNVx1MDVkYSBcdTA1ZGVc
dTA1ZDdcdTA1ZDFcdTA1ZTggXHUwNWQwXHUwNWVhIHttaWN9IFx1MDVkYy1CQi4iLAogICAgICAg
ICAgIndhaXQiOiAibmV4dCIsCiAgICAgICAgICAiY2FibGUiOiAiY3V0IgogICAgICAgIH0sCiAg
ICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQwXHUwNWRkIFx1MDVkYlx1MDVkMVx1MDVk
YyBVU0IgXHUwNWRlXHUwNWQ3XHUwNWQ1XHUwNWQxXHUwNWU4IFx1MDVkYy17bWljfSwgXHUwNWUw
XHUwNWVhXHUwNWU3IFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNS4iLAogICAgICAgICAgIndhaXQi
OiAibWljX3VzYl9vZmYiLAogICAgICAgICAgImNhYmxlIjogInJlZ3VsYXIiCiAgICAgICAgfSwK
ICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1
ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQjogXHUwNWQ3XHUwNWQ1XHUwNWQyXHUwNWQ0IFx1MDVlMlx1
MDVkYyBWIERDLiBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1
MDVlMlx1MDVkYyBCQVQrLCBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWU5XHUwNWQ3XHUwNWQ1XHUw
NWU4IFx1MDVlMlx1MDVkYyBCQVRcdTIyMTIgXHUwNWU5XHUwNWRjIHttaWN9LiIsCiAgICAgICAg
ICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAi
XHUwNWQ0XHUwNWUwXHUwNWQ3IFx1MDVkMFx1MDVlYSB7bWljfSAxIFx1MDVkZVx1MDVkOFx1MDVl
OCBcdTA1ZGUte2RvbmdsZX0sIFx1MDVlOVx1MDVlMFx1MDVkOVx1MDVkNFx1MDVkZCBcdTA1ZTJc
dTA1ZGMgXHUwNWQ0XHUwNWU5XHUwNWQ1XHUwNWRjXHUwNWQ3XHUwNWRmLCBcdTA1ZDFcdTA1ZGNc
dTA1ZDkgXHUwNWQ3XHUwNWU0XHUwNWU2XHUwNWQ5XHUwNWRkIFx1MDVkMVx1MDVkOVx1MDVlMFx1
MDVkOVx1MDVkNFx1MDVkZC4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAog
ICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVlNFx1MDVlOFx1MDVkNVx1MDVkMSBcdTA1
ZDRcdTA1ZTFcdTA1ZTdcdTA1ZDVcdTA1ZTQgXHUwNWQxXHUwNWUyXHUwNWU4XHUwNWQ1XHUwNWU1
IDE6IFx1MDVkNFx1MDVlN1x1MDVlNlx1MDVkNCBcdTA1ZTJcdTA1ZGMgQkFUKywgXHUwNWVhXHUw
NWU0XHUwNWUxXHUwNWUwXHUwNWQ5XHUwNWVhIFx1MDVkNFx1MDVkMFx1MDVkM1x1MDVkZVx1MDVk
NCBcdTA1ZTJcdTA1ZGMgQkFUXHUyMjEyLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAg
ICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWUyXHUwNWU4XHUwNWQ1XHUw
NWU1IDE6IERDIGNvdXBsaW5nLCAxIFYvZGl2LiBcdTA1ZTZcdTA1ZDlcdTA1ZTggXHUwNWQ0XHUw
NWQ2XHUwNWRlXHUwNWRmOiAyIG1zL2Rpdi4gXHUwNWQ4XHUwNWU4XHUwNWQ5XHUwNWQyXHUwNWU4
OiBGYWxsaW5nLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwK
ICAgICAgImVhY2giOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWU3XHUwNWU4
XHUwNWQwIFx1MDVkMFx1MDVlYSBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVc
dTA1ZDhcdTA1ZTggQiBcdTA1ZDVcdTA1ZDZcdTA1ZGJcdTA1ZDVcdTA1ZTggXHUwNWQwXHUwNWQ1
XHUwNWVhXHUwNWQ1IChcdTA1ZGVcdTA1ZWFcdTA1ZDcgXHUwNWRlXHUwNWUwXHUwNWQ1XHUwNWQ3
XHUwNWQ0LCBWKS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAg
IHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkYlx1MDVkNVx1MDVkNVx1MDVkZiBcdTA1ZDBcdTA1
ZWEgXHUwNWU4XHUwNWRlXHUwNWVhIFx1MDVkNFx1MDVkOFx1MDVlOFx1MDVkOVx1MDVkMlx1MDVl
OCBcdTA1ZGMtMC4wNSBWIFx1MDVkZVx1MDVlYVx1MDVkN1x1MDVlYSBcdTA1ZGNcdTA1ZGVcdTA1
ZWFcdTA1ZDcgXHUwNWQ0XHUwNWQ2XHUwNWQ0IFx1MDVkNVx1MDVkY1x1MDVkN1x1MDVlNSBTaW5n
bGUuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAg
ICAgICAidGV4dCI6ICJcdTA1ZDBcdTA1ZDdcdTA1ZThcdTA1ZDkgXHUwNWQ0XHUwNWQ0XHUwNWU3
XHUwNWRjXHUwNWQ4XHUwNWQ0IFx1MDVlN1x1MDVlOFx1MDVkMCBcdTA1ZDFcdTA1ZTFcdTA1ZTdc
dTA1ZDVcdTA1ZTQgXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMFx1MDVlN1x1MDVkNVx1MDVkM1x1
MDVkNCBcdTA1ZDRcdTA1ZTBcdTA1ZGVcdTA1ZDVcdTA1ZGJcdTA1ZDQgXHUwNWQxXHUwNWQ5XHUw
NWQ1XHUwNWVhXHUwNWU4IFx1MDVkNVx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkMyBcdTA1ZDEtVl9z
YWcuIFx1MDVkMFx1MDVkZCBcdTA1ZGNcdTA1ZDAgXHUwNWUwXHUwNWVhXHUwNWU0XHUwNWUxLCBc
dTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDMgXHUwNWQwXHUwNWVhIFx1MDVkZVx1MDVlYVx1MDVkNyBc
dTA1ZDRcdTA1ZGVcdTA1ZTBcdTA1ZDVcdTA1ZDdcdTA1ZDQgXHUwNWQ1XHUwNWQxXHUwNWQ0XHUw
NWUyXHUwNWU4XHUwNWQ1XHUwNWVhIFwiXHUwNWRjXHUwNWQwIFx1MDVlMFx1MDVlYVx1MDVlNFx1
MDVlMVwiLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAg
ICAgImZpbmlzaCI6IFsKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZTBcdTA1ZWFc
dTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVkNVx1MDVkY1x1MDVkY1x1MDVkNCBc
dTA1ZGUte21pY30gXHUwNWQ1XHUwNWQ0XHUwNWQ3XHUwNWQ2XHUwNWU4IFx1MDVkMFx1MDVlYSBc
dTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUwNWQzXHUwNWU4XHUwNWRhIFx1MDVkZVx1MDVkNVx1
MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIFx1MDVkY1x1MDVlNFx1MDVlMFx1
MDVkOSBcdTA1ZDRcdTA1ZDFcdTA1ZDNcdTA1ZDlcdTA1ZTdcdTA1ZDQgXHUwNWQ0XHUwNWQxXHUw
NWQwXHUwNWQ0LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXQog
ICAgfSwKICAgIHsKICAgICAgImlkIjogImIwMy1jaGFyZ2UtY3VycmVudCIsCiAgICAgICJzdGFn
ZSI6IDYsCiAgICAgICJ0aXRsZSI6ICJcdTA1ZDZcdTA1ZThcdTA1ZGQgXHUwNWQ4XHUwNWUyXHUw
NWQ5XHUwNWUwXHUwNWQ0IFx1MDVkM1x1MDVlOFx1MDVkYSBVU0IiLAogICAgICAid2h5IjogIlx1
MDVkYlx1MDVkZVx1MDVkNCBcdTA1ZGVcdTA1ZDRcdTA1ZTgge21pY30gXHUwNWQ4XHUwNWQ1XHUw
NWUyXHUwNWRmIFx1MDVlMVx1MDVkNVx1MDVkY1x1MDVkY1x1MDVkNCwgXHUwNWQ1XHUwNWQwXHUw
NWRkIFx1MDVkNFx1MDVkOFx1MDVlMlx1MDVkOVx1MDVlMFx1MDVkNCBcdTA1ZGVcdTA1ZGJcdTA1
ZTBcdTA1ZDlcdTA1ZTFcdTA1ZDQgXHUwNWU4XHUwNWUyXHUwNWU5IFx1MDVkY1x1MDVkMFx1MDVk
NVx1MDVkM1x1MDVkOVx1MDVkNSAoXHUwNWRlXHUwNWU5XHUwNWQ1XHUwNWQ1XHUwNWQ5XHUwNWRk
IFx1MDVkMFx1MDVlYSBcdTA1ZThcdTA1ZTZcdTA1ZTRcdTA1ZWEgXHUwNWQ0XHUwNWU4XHUwNWUy
XHUwNWU5IFx1MDVkYy1tMDEpLiIsCiAgICAgICJtb2RlIjogInVzYiIsCiAgICAgICJyZWNvcmQi
OiB0cnVlLAogICAgICAic2V0dGxlX3MiOiAxNSwKICAgICAgImdlYXIiOiBbCiAgICAgICAgIlx1
MDVlMVx1MDVkNVx1MDVkY1x1MDVkY1x1MDVlYSBMaVBvIFx1MDVkN1x1MDVkY1x1MDVlN1x1MDVk
OVx1MDVlYSAoMy42IFx1MDVlMlx1MDVkMyAzLjggVikiLAogICAgICAgICJcdTA1ZGVcdTA1ZDVc
dTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSAoXHUwNWQ2XHUwNWU4XHUwNWRk
KSIsCiAgICAgICAgIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1
MDVlOCBCIChcdTA1ZGVcdTA1ZWFcdTA1ZDcpIiwKICAgICAgICAiXHUwNWRiXHUwNWQxXHUwNWRj
IFVTQiBcdTA1ZThcdTA1ZDJcdTA1ZDlcdTA1ZGMiCiAgICAgIF0sCiAgICAgICJzZXR1cCI6IFsK
ICAgICAgICAiTGlQbyBcdTA1ZDdcdTA1ZGNcdTA1ZTdcdTA1ZDlcdTA1ZWEgXHUwNWQzXHUwNWU4
XHUwNWRhIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBB
IFx1MDVlMlx1MDVkYyBCQVQsIHttaWN9IFx1MDVkMVx1MDVkYlx1MDVkMVx1MDVkYyBVU0IgXHUw
NWU4XHUwNWQyXHUwNWQ5XHUwNWRjIChcdTA1ZGNcdTA1ZDAgXHUwNWQ0XHUwNWQ3XHUwNWVhXHUw
NWQ1XHUwNWRhKS4iCiAgICAgIF0sCiAgICAgICJwYXJhbXMiOiB7CiAgICAgICAgImxpbmsiOiAi
dXNiIiwKICAgICAgICAic3JjIjogIm1pYyIsCiAgICAgICAgInJhdGUiOiAxNjAwMCwKICAgICAg
ICAiY29kZWMiOiAicGNtMTYiLAogICAgICAgICJnYWluIjogMTIsCiAgICAgICAgInJhZGlvIjog
MAogICAgICB9LAogICAgICAic3dlZXAiOiBudWxsLAogICAgICAic3RlcF9zIjogMjAsCiAgICAg
ICJzaWduYWwiOiAic2lsZW5jZSIsCiAgICAgICJtZXRyaWNzIjogWwogICAgICAgICJmbG9vcl9k
YmZzIiwKICAgICAgICAibGV2ZWxfZGJmcyIsCiAgICAgICAgInRlbXBfYyIKICAgICAgXSwKICAg
ICAgIm1hbnVhbCI6IFsKICAgICAgICAibUFfYXZnIiwKICAgICAgICAiViIsCiAgICAgICAgIm5v
dGVzIgogICAgICBdLAogICAgICAicHJlcCI6IFsKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6
ICJcdTA1ZTBcdTA1ZWFcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVkYlx1MDVkMVx1MDVk
YyBcdTA1ZDRcdTA1ZDdcdTA1ZWFcdTA1ZDVcdTA1ZGEgXHUwNWRlLXttaWN9LiBcdTA1ZDRcdTA1
ZDFcdTA1ZDNcdTA1ZDlcdTA1ZTdcdTA1ZDQgXHUwNWQ0XHUwNWQ2XHUwNWQ1IFx1MDVlNlx1MDVl
OFx1MDVkOVx1MDVkYlx1MDVkNCA1IFYgXHUwNWRlXHUwNWRiXHUwNWQxXHUwNWRjIFx1MDVlOFx1
MDVkMlx1MDVkOVx1MDVkYy4iLAogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vZmYiLAogICAg
ICAgICAgImNhYmxlIjogImN1dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0
IjogIlx1MDVkYlx1MDVkMVx1MDVkNCBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUw
NWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZDVcdTA1ZTBcdTA1ZWFcdTA1
ZTcgXHUwNWQwXHUwNWVhIFx1MDVkN1x1MDVkNVx1MDVkOFx1MDVkOSBcdTA1ZDRcdTA1ZTFcdTA1
ZTRcdTA1ZTcgXHUwNWRlLXttaWN9LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAg
IH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4
XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEE6IFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1
ZDNcdTA1ZDVcdTA1ZGQgXHUwNWRjXHUwNWU5XHUwNWU3XHUwNWUyIG1BLCBcdTA1ZTlcdTA1ZDdc
dTA1ZDVcdTA1ZTggXHUwNWRjLUNPTSwgXHUwNWQ3XHUwNWQ1XHUwNWQyXHUwNWQ0IFx1MDVlMlx1
MDVkYyBtQSBEQy4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAg
IHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZTlcdTA1
ZGMgXHUwNWQ0XHUwNWUxXHUwNWQ1XHUwNWRjXHUwNWRjXHUwNWQ0IFx1MDVkMFx1MDVkYyBcdTA1
ZTlcdTA1ZTdcdTA1ZTIgbUEgXHUwNWU5XHUwNWRjIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1
MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBLiBDT00gXHUwNWU5XHUwNWRjIFx1MDVkZVx1MDVkNVx1
MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIFx1MDVkMFx1MDVkYyBCQVQrIFx1
MDVlOVx1MDVkYyB7bWljfS4gXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVlOVx1MDVkYyBc
dTA1ZDRcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZDQgXHUwNWQwXHUwNWRjIEJBVFx1MjIx
Mi4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAg
ICAgICJ0ZXh0IjogIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1
MDVlOCBCOiBcdTA1ZDdcdTA1ZDVcdTA1ZDJcdTA1ZDQgXHUwNWUyXHUwNWRjIFYgREMuIFx1MDVk
N1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWUyXHUwNWRjIEJBVCss
IFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWUyXHUwNWRj
IEJBVFx1MjIxMiBcdTA1ZTlcdTA1ZGMge21pY30uIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQi
CiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDFcdTA1
ZTggXHUwNWQwXHUwNWVhIHttaWN9IFx1MDVkMVx1MDVkYlx1MDVkMVx1MDVkYyBVU0IgXHUwNWU4
XHUwNWQyXHUwNWQ5XHUwNWRjIFx1MDVkYy1CQi4iLAogICAgICAgICAgIndhaXQiOiAibWljX3Vz
Yl9vbiIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVl
MFx1MDVkNyBcdTA1ZDBcdTA1ZWEge21pY30gXHUwNWUyXHUwNWRjIFx1MDVlMVx1MDVlNFx1MDVk
NVx1MDVkMiBcdTA1ZDBcdTA1ZDUgXHUwNWRlXHUwNWQyXHUwNWQxXHUwNWVhIFx1MDVkZVx1MDVl
N1x1MDVkNVx1MDVlNFx1MDVkY1x1MDVlYSwgXHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVkNFx1MDVk
ZVx1MDVkOVx1MDVlN1x1MDVlOFx1MDVkNVx1MDVlNFx1MDVkNVx1MDVkZiBcdTA1ZGJcdTA1ZGNc
dTA1ZTRcdTA1ZDkgXHUwNWRlXHUwNWUyXHUwNWRjXHUwNWQ0LiIsCiAgICAgICAgICAid2FpdCI6
ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRiXHUw
NWQxXHUwNWQ0IFx1MDVkZVx1MDVkNlx1MDVkMlx1MDVkZiBcdTA1ZDVcdTA1ZGVcdTA1ZDBcdTA1
ZDVcdTA1ZDVcdTA1ZThcdTA1ZTgsIFx1MDVkNFx1MDVlOVx1MDVlYVx1MDVlNyBcdTA1ZDRcdTA1
ZWFcdTA1ZThcdTA1ZDBcdTA1ZDVcdTA1ZWEgXHUwNWQxLUJCLCBcdTA1ZDVcdTA1ZDBcdTA1ZGMg
XHUwNWVhXHUwNWQzXHUwNWQxXHUwNWU4IFx1MDVkMVx1MDVkNlx1MDVkZVx1MDVkZiBcdTA1ZDRc
dTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDhcdTA1ZDQuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQi
CiAgICAgICAgfQogICAgICBdLAogICAgICAiZWFjaCI6IFsKICAgICAgICB7CiAgICAgICAgICAi
dGV4dCI6ICJcdTA1ZDFcdTA1ZDZcdTA1ZGVcdTA1ZGYgXHUwNWQ0XHUwNWQ0XHUwNWU3XHUwNWRj
XHUwNWQ4XHUwNWQ0IFx1MDVlN1x1MDVlOFx1MDVkMCBcdTA1ZDBcdTA1ZWEgXHUwNWRlXHUwNWQ1
XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgKFx1MDVkOVx1MDVkYlx1MDVk
NVx1MDVkYyBcdTA1ZGNcdTA1ZDRcdTA1ZDVcdTA1ZTRcdTA1ZDlcdTA1ZTIgXHUwNWUyXHUwNWRk
IFx1MDVkZVx1MDVkOVx1MDVlMFx1MDVkNVx1MDVlMSwgXHUwNWQ2XHUwNWQ0IFx1MDVlYVx1MDVl
N1x1MDVkOVx1MDVkZikgXHUwNWQ1XHUwNWQ2XHUwNWRiXHUwNWQ1XHUwNWU4IFx1MDVkZVx1MDVk
ZVx1MDVkNVx1MDVlNlx1MDVlMi4gXHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQzIFx1MDVkMFx1MDVl
YSBcdTA1ZDRcdTA1ZTJcdTA1ZThcdTA1ZGEgXHUwNWQxXHUwNWRjXHUwNWQ5IFx1MDVkZVx1MDVk
OVx1MDVlMFx1MDVkNVx1MDVlMSBcdTA1ZDVcdTA1ZDBcdTA1ZWEgViBcdTA1ZGVcdTA1ZGVcdTA1
ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQi4iLAogICAgICAgICAgIndh
aXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJmaW5pc2giOiBbCiAgICAgICAg
ewogICAgICAgICAgInRleHQiOiAiXHUwNWUwXHUwNWVhXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1
ZDRcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWQ0XHUwNWU4XHUwNWQyXHUwNWQ5XHUwNWRjIFx1MDVk
NVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZDQgXHUwNWRl
LXttaWN9LiIsCiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29mZiIKICAgICAgICB9LAogICAg
ICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVkN1x1MDVkNlx1MDVlOCBcdTA1ZDBc
dTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVkM1x1MDVlOFx1MDVkYSBcdTA1ZGVc
dTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZDBcdTA1ZGMg
QkFUKy9CQVRcdTIyMTIgXHUwNWQ1XHUwNWQ0XHUwNWQzXHUwNWRjXHUwNWU3IFx1MDVkMFx1MDVk
NVx1MDVlYVx1MDVkNS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIsCiAgICAgICAgICAiY2Fi
bGUiOiAiY3V0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ3
XHUwNWQxXHUwNWU4IFx1MDVlOVx1MDVkNVx1MDVkMSBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWRi
XHUwNWQxXHUwNWRjIFx1MDVkNFx1MDVkN1x1MDVlYVx1MDVkNVx1MDVkYSBcdTA1ZGMte21pY30u
IiwKICAgICAgICAgICJ3YWl0IjogIm1pY191c2Jfb24iLAogICAgICAgICAgImNhYmxlIjogImN1
dCIKICAgICAgICB9CiAgICAgIF0KICAgIH0sCiAgICB7CiAgICAgICJpZCI6ICJiMDQtc29hay0z
MG1pbiIsCiAgICAgICJzdGFnZSI6IDYsCiAgICAgICJ0aXRsZSI6ICJcdTA1ZDlcdTA1ZTZcdTA1
ZDlcdTA1ZDFcdTA1ZDVcdTA1ZWEgXHUwNWQwXHUwNWU4XHUwNWQ1XHUwNWRiXHUwNWQ0OiAzMCBc
dTA1ZDNcdTA1ZTdcdTA1ZDVcdTA1ZWEgXHUwNWU5XHUwNWQ5XHUwNWQzXHUwNWQ1XHUwNWU4IiwK
ICAgICAgIndoeSI6ICJcdTA1ZDNcdTA1ZGNcdTA1ZDlcdTA1ZTRcdTA1ZWEgXHUwNWQ2XHUwNWQ5
XHUwNWRiXHUwNWU4XHUwNWQ1XHUwNWRmLCBcdTA1ZDRcdTA1ZWFcdTA1ZDdcdTA1ZGVcdTA1ZGVc
dTA1ZDVcdTA1ZWEgXHUwNWQ1XHUwNWUwXHUwNWU0XHUwNWQ5XHUwNWRjXHUwNWQ1XHUwNWVhIFx1
MDVlOVx1MDVkZVx1MDVkNVx1MDVlNFx1MDVkOVx1MDVlMlx1MDVkNVx1MDVlYSBcdTA1ZThcdTA1
ZTcgXHUwNWQwXHUwNWQ3XHUwNWU4XHUwNWQ5IFx1MDVkNlx1MDVkZVx1MDVkZi4gaGVhcCBcdTA1
ZDVcdTA1ZDhcdTA1ZGVcdTA1ZTRcdTA1ZThcdTA1ZDhcdTA1ZDVcdTA1ZThcdTA1ZDQgXHUwNWQx
XHUwNWUxXHUwNWQ1XHUwNWUzIFx1MDVkZVx1MDVkNVx1MDVkYyBcdTA1ZDRcdTA1ZDRcdTA1ZWFc
dTA1ZDdcdTA1ZGNcdTA1ZDQuIiwKICAgICAgIm1vZGUiOiAicG93ZXIiLAogICAgICAicmVjb3Jk
IjogdHJ1ZSwKICAgICAgInNldHRsZV9zIjogMTUsCiAgICAgICJnZWFyIjogWwogICAgICAgICJc
dTA1ZTFcdTA1ZTRcdTA1ZTciLAogICAgICAgICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1
ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSAoXHUwNWQ2XHUwNWU4XHUwNWRkKSIsCiAgICAgICAgIlx1
MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIChcdTA1ZGVc
dTA1ZWFcdTA1ZDcpIgogICAgICBdLAogICAgICAic2V0dXAiOiBbCiAgICAgICAgIlx1MDVlMVx1
MDVlNFx1MDVlNyBcdTA1ZDNcdTA1ZThcdTA1ZGEgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUw
NWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEsIHtkb25nbGV9IFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1
ZDBcdTA1ZDdcdTA1ZDMsIDMwIFx1MDVkM1x1MDVlN1x1MDVkNVx1MDVlYSBcdTA1ZDFcdTA1ZGNc
dTA1ZDkgXHUwNWRjXHUwNWQyXHUwNWUyXHUwNWVhLiIKICAgICAgXSwKICAgICAgInBhcmFtcyI6
IHsKICAgICAgICAibGluayI6ICJlc3Bub3ciLAogICAgICAgICJzcmMiOiAidG9uZSIsCiAgICAg
ICAgInJhdGUiOiAxNjAwMCwKICAgICAgICAiY29kZWMiOiAiYWRwY20iLAogICAgICAgICJmcmFt
ZV9tcyI6IDIwLAogICAgICAgICJ0eHB3ciI6IDE0LAogICAgICAgICJjcHUiOiAyNDAKICAgICAg
fSwKICAgICAgInN3ZWVwIjogbnVsbCwKICAgICAgInN0ZXBfcyI6IDE4MDAsCiAgICAgICJzaWdu
YWwiOiAibm9uZSIsCiAgICAgICJtZXRyaWNzIjogWwogICAgICAgICJsb3NzX3BjdCIsCiAgICAg
ICAgImRyb3BvdXRzIiwKICAgICAgICAiZHJvcG91dF9tYXhfbXMiLAogICAgICAgICJqaXR0ZXJf
bXMiLAogICAgICAgICJrYnBzIiwKICAgICAgICAidGVtcF9jIiwKICAgICAgICAiaGVhcCIsCiAg
ICAgICAgInJzc2lfbWluIgogICAgICBdLAogICAgICAibWFudWFsIjogWwogICAgICAgICJtQV9h
dmciLAogICAgICAgICJWIiwKICAgICAgICAibm90ZXMiCiAgICAgIF0sCiAgICAgICJwcmVwIjog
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
MDVkOVx1MDVkNFx1MDVkZC4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAg
ICAgIF0sCiAgICAgICJlYWNoIjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVk
NFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkOFx1MDVkNCBcdTA1ZTBcdTA1ZGVcdTA1ZTlcdTA1ZGJc
dTA1ZWEgMzAgXHUwNWQzXHUwNWU3XHUwNWQ1XHUwNWVhLiBcdTA1ZDBcdTA1ZGMgXHUwNWVhXHUw
NWQ5XHUwNWQyXHUwNWUyIFx1MDVkMVx1MDVkYlx1MDVkY1x1MDVkNVx1MDVkZCBcdTA1ZDVcdTA1
ZDBcdTA1ZGMgXHUwNWVhXHUwNWRiXHUwNWQxXHUwNWQ0IFx1MDVkMFx1MDVlYSBCQiBcdTA1ZDBc
dTA1ZDUgXHUwNWVhXHUwNWRiXHUwNWUwXHUwNWQ5XHUwNWUxIFx1MDVkMFx1MDVkNVx1MDVlYVx1
MDVkNSBcdTA1ZGNcdTA1ZTlcdTA1ZDlcdTA1ZTBcdTA1ZDQuIiwKICAgICAgICAgICJ3YWl0Ijog
Im5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDFcdTA1
ZDNcdTA1ZTdcdTA1ZDQgXHUwNWQ0XHUwNWQwXHUwNWQ3XHUwNWU4XHUwNWQ1XHUwNWUwXHUwNWQ0
IFx1MDVlN1x1MDVlOFx1MDVkMCBcdTA1ZDBcdTA1ZWEgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4
XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgXHUwNWQ1LUIgXHUwNWQ1XHUwNWQ0XHUwNWU3XHUw
NWRjXHUwNWQzIFx1MDVkMVx1MDVlMVx1MDVkNVx1MDVlMyBtQSBcdTA1ZDUtVi4iLAogICAgICAg
ICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJmaW5pc2giOiBbXQog
ICAgfSwKICAgIHsKICAgICAgImlkIjogImIwNS11bml0LXRvLXVuaXQiLAogICAgICAic3RhZ2Ui
OiA2LAogICAgICAidGl0bGUiOiAiXHUwNWQ5XHUwNWQ3XHUwNWQ5XHUwNWQzXHUwNWQ0IFx1MDVk
ZVx1MDVkNVx1MDVkYyBcdTA1ZDlcdTA1ZDdcdTA1ZDlcdTA1ZDNcdTA1ZDQgKFx1MDVkYlx1MDVk
YyBcdTA1ZGNcdTA1ZDVcdTA1ZDcgU2Vuc2UpIiwKICAgICAgIndoeSI6ICJcdTA1ZDRcdTA1ZDBc
dTA1ZGQgXHUwNWQ0XHUwNWVhXHUwNWQ1XHUwNWU2XHUwNWQwXHUwNWQ1XHUwNWVhIFx1MDVlOVx1
MDVkOVx1MDVkOVx1MDVkYlx1MDVkNVx1MDVlYSBcdTA1ZGNcdTA1ZDNcdTA1ZDJcdTA1ZGQgXHUw
NWQwXHUwNWQ1IFx1MDVkY1x1MDVkY1x1MDVkNVx1MDVkNyBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1
ZTZcdTA1ZDlcdTA1ZTRcdTA1ZDkuIFx1MDVkZVx1MDVlOFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVk
ZCBcdTA1ZDFcdTA1ZDNcdTA1ZDlcdTA1ZDVcdTA1ZTcgXHUwNWQwXHUwNWQ1XHUwNWVhXHUwNWQ0
IFx1MDVkMVx1MDVkM1x1MDVkOVx1MDVlN1x1MDVkNCBcdTA1ZTJcdTA1ZGMgXHUwNWRiXHUwNWRj
IFx1MDVkY1x1MDVkNVx1MDVkNyBTZW5zZS4iLAogICAgICAibW9kZSI6ICJwb3dlciIsCiAgICAg
ICJyZWNvcmQiOiB0cnVlLAogICAgICAic2V0dGxlX3MiOiAxNSwKICAgICAgImdlYXIiOiBbCiAg
ICAgICAgIlx1MDVlMVx1MDVlNFx1MDVlNyIsCiAgICAgICAgIlx1MDVkZVx1MDVkNVx1MDVkY1x1
MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIChcdTA1ZDZcdTA1ZThcdTA1ZGQpIiwKICAg
ICAgICAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIg
KFx1MDVkZVx1MDVlYVx1MDVkNykiLAogICAgICAgICJcdTA1ZThcdTA1ZGVcdTA1ZTdcdTA1ZDVc
dTA1ZGMgXHUwNWU5XHUwNWRjIEJCIgogICAgICBdLAogICAgICAic2V0dXAiOiBbCiAgICAgICAg
Ilx1MDVlOFx1MDVkOVx1MDVlNlx1MDVkNCBcdTA1ZDBcdTA1ZDdcdTA1ZWEgXHUwNWRjXHUwNWRi
XHUwNWRjIFx1MDVkY1x1MDVkNVx1MDVkNyBTZW5zZS4gXHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVk
M1x1MDVlOFx1MDVkYSBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhc
dTA1ZTggQSwgMzAgXHUwNWUxXCJcdTA1ZGUgXHUwNWRlXHUwNWQ0XHUwNWU4XHUwNWRlXHUwNWU3
XHUwNWQ1XHUwNWRjIFx1MDVlOVx1MDVkYyBCQi4iCiAgICAgIF0sCiAgICAgICJwYXJhbXMiOiB7
CiAgICAgICAgImxpbmsiOiAiZXNwbm93IiwKICAgICAgICAic3JjIjogIm1pYyIsCiAgICAgICAg
InJhdGUiOiAxNjAwMCwKICAgICAgICAiY29kZWMiOiAicGNtMTYiLAogICAgICAgICJmcmFtZV9t
cyI6IDIwLAogICAgICAgICJ0eHB3ciI6IDE0LAogICAgICAgICJnYWluIjogMTIsCiAgICAgICAg
ImNoIjogNgogICAgICB9LAogICAgICAic3dlZXAiOiBudWxsLAogICAgICAic3RlcF9zIjogMTAs
CiAgICAgICJzaWduYWwiOiAic3dlZXAiLAogICAgICAibWV0cmljcyI6IFsKICAgICAgICAiZnIi
LAogICAgICAgICJsZXZlbF9kYmZzIiwKICAgICAgICAiZmxvb3JfZGJmcyIsCiAgICAgICAgInNu
cl9kYiIsCiAgICAgICAgImRjIiwKICAgICAgICAicnNzaV9hdmciLAogICAgICAgICJ0ZW1wX2Mi
CiAgICAgIF0sCiAgICAgICJtYW51YWwiOiBbCiAgICAgICAgIm1BX2F2ZyIsCiAgICAgICAgIlYi
LAogICAgICAgICJub3RlcyIKICAgICAgXSwKICAgICAgInByZXAiOiBbCiAgICAgICAgewogICAg
ICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWU4XHUwNWQ5XHUwNWU2XHUwNWQ0IFx1MDVkNFx1MDVk
Nlx1MDVkNSBcdTA1ZDRcdTA1ZDlcdTA1ZDAgXHUwNWRjXHUwNWRjXHUwNWQ1XHUwNWQ3IFx1MDVk
MFx1MDVkN1x1MDVkMy4gXHUwNWRjXHUwNWRjXHUwNWQ1XHUwNWQ3IFx1MDVkNFx1MDVkMVx1MDVk
MDogXHUwNWQ0XHUwNWQ3XHUwNWRjXHUwNWUzIFx1MDVkY1x1MDVkNVx1MDVkNywgXHUwNWU2XHUw
NWU4XHUwNWQ1XHUwNWQxIFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNSBcdTA1ZDFcdTA1ZGVcdTA1
ZTFcdTA1ZGEgXCJcdTA1ZGNcdTA1ZDVcdTA1ZDdcdTA1ZDVcdTA1ZWEgXHUwNWQ1XHUwNWU2XHUw
NWU4XHUwNWQ5XHUwNWQxXHUwNWQ0XCIgXHUwNWQ1XHUwNWQ0XHUwNWU4XHUwNWU1IFx1MDVlOVx1
MDVkNVx1MDVkMS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAg
IHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkYlx1MDVkMVx1MDVkNCBcdTA1ZDBcdTA1ZWEgXHUw
NWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoT1VU
UFVUIE9GRikuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7
CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGJcdTA1ZDVcdTA1ZDVcdTA1ZGYgXHUwNWQxXHUwNWUx
XHUwNWU0XHUwNWU3IDMuOTAgViBcdTA1ZDVcdTA1ZDRcdTA1ZDJcdTA1ZDFcdTA1ZGNcdTA1ZWEg
XHUwNWQ2XHUwNWU4XHUwNWRkIDAuNTAgQS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAg
ICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkZVx1MDVkNVx1MDVkY1x1
MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBOiBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQw
XHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVkY1x1MDVlOVx1MDVlN1x1MDVlMiBtQSwgXHUwNWQ3XHUw
NWQ1XHUwNWQ4IFx1MDVlOVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZGNcdTA1ZTlcdTA1ZTdcdTA1
ZTIgQ09NLiBcdTA1ZDdcdTA1ZDVcdTA1ZDJcdTA1ZDQgXHUwNWUyXHUwNWRjIG1BIERDLiIsCiAg
ICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRl
eHQiOiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZTlc
dTA1ZGMgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3ICgrKSBcdTA1ZDBcdTA1ZGMgXHUwNWU5XHUw
NWU3XHUwNWUyIG1BIFx1MDVlOVx1MDVkYyBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlc
dTA1ZGVcdTA1ZDhcdTA1ZTggQS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9
LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZGUt
Q09NIFx1MDVlOVx1MDVkYyBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1
ZDhcdTA1ZTggQSBcdTA1ZDBcdTA1ZGMgXHUwNWU0XHUwNWQzIEJBVCsgXHUwNWQxXHUwNWQyXHUw
NWQxIHttaWN9LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAg
ewogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVlOVx1MDVkN1x1MDVk
NVx1MDVlOCBcdTA1ZTlcdTA1ZGMgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChcdTIyMTIpIFx1
MDVkMFx1MDVkYyBcdTA1ZTRcdTA1ZDMgQkFUXHUyMjEyIFx1MDVkMVx1MDVkMlx1MDVkMSB7bWlj
fS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAg
ICAgICJ0ZXh0IjogIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1
MDVlOCBCOiBcdTA1ZDdcdTA1ZDVcdTA1ZDJcdTA1ZDQgXHUwNWUyXHUwNWRjIFYgREMuIFx1MDVk
N1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWUyXHUwNWRjIEJBVCss
IFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWUyXHUwNWRj
IEJBVFx1MjIxMiBcdTA1ZTlcdTA1ZGMge21pY30uIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQi
CiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1
ZDAgXHUwNWU5XHUwNWQ0XHUwNWRiXHUwNWQxXHUwNWRjIFx1MDVkNFx1MDVkN1x1MDVlYVx1MDVk
NVx1MDVkYSBcdTA1ZGVcdTA1ZDdcdTA1ZDFcdTA1ZTggXHUwNWQwXHUwNWVhIHttaWN9IFx1MDVk
Yy1CQi4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIsCiAgICAgICAgICAiY2FibGUiOiAiY3V0
IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQwXHUwNWRkIFx1
MDVkYlx1MDVkMVx1MDVkYyBVU0IgXHUwNWRlXHUwNWQ3XHUwNWQ1XHUwNWQxXHUwNWU4IFx1MDVk
Yy17bWljfSwgXHUwNWUwXHUwNWVhXHUwNWU3IFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNS4iLAog
ICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vZmYiLAogICAgICAgICAgImNhYmxlIjogInJlZ3Vs
YXIiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZDNc
dTA1ZGNcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBc
dTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBPTikuIFx1MDVkZVx1MDVkNVx1MDVkY1x1
MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIFx1MDVlNlx1MDVlOFx1MDVkOVx1MDVkYSBc
dTA1ZGNcdTA1ZDRcdTA1ZThcdTA1ZDBcdTA1ZDVcdTA1ZWEgMy44NSBcdTA1ZTJcdTA1ZDMgMy45
NSBWLiIsCiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29uIiwKICAgICAgICAgICJjYWJsZSI6
ICJjdXQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1
ZDNcdTA1ZGNcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVl
YSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBPTikuIFx1MDVkZVx1MDVkNVx1MDVk
Y1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIFx1MDVlNlx1MDVlOFx1MDVkOVx1MDVk
YSBcdTA1ZGNcdTA1ZDRcdTA1ZThcdTA1ZDBcdTA1ZDVcdTA1ZWEgMy44NSBcdTA1ZTJcdTA1ZDMg
My45NSBWLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IiwKICAgICAgICAgICJjYWJsZSI6ICJy
ZWd1bGFyIgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUw
NWUwXHUwNWQ3IFx1MDVkMFx1MDVlYSB7bWljfSAzMCBcdTA1ZTFcIlx1MDVkZSBcdTA1ZGVcdTA1
ZDVcdTA1ZGMgXHUwNWQ0XHUwNWU4XHUwNWRlXHUwNWU3XHUwNWQ1XHUwNWRjIFx1MDVlOVx1MDVk
YyBCQiwgXHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVkNFx1MDVkZVx1MDVkOVx1MDVlN1x1MDVlOFx1
MDVkNVx1MDVlNFx1MDVkNVx1MDVkZiBcdTA1ZTRcdTA1ZDVcdTA1ZTBcdTA1ZDQgXHUwNWRjXHUw
NWU4XHUwNWRlXHUwNWU3XHUwNWQ1XHUwNWRjLiBcdTA1ZTJcdTA1ZDVcdTA1ZTZcdTA1ZGVcdTA1
ZWEgQkIgXHUwNWUyXHUwNWRjIDUwJSwgXHUwNWQ1XHUwNWQwXHUwNWRjIFx1MDVlYVx1MDVlOVx1
MDVlMFx1MDVkNCBcdTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDQgXHUwNWUyXHUwNWQzIFx1MDVlMVx1
MDVkNVx1MDVlMyBcdTA1ZDRcdTA1ZDFcdTA1ZDNcdTA1ZDlcdTA1ZTdcdTA1ZDQuIiwKICAgICAg
ICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6
ICJcdTA1ZDRcdTA1ZTBcdTA1ZDcgXHUwNWQwXHUwNWVhIHttaWN9IDEgXHUwNWRlXHUwNWQ4XHUw
NWU4IFx1MDVkZS17ZG9uZ2xlfSwgXHUwNWU5XHUwNWUwXHUwNWQ5XHUwNWQ0XHUwNWRkIFx1MDVl
Mlx1MDVkYyBcdTA1ZDRcdTA1ZTlcdTA1ZDVcdTA1ZGNcdTA1ZDdcdTA1ZGYsIFx1MDVkMVx1MDVk
Y1x1MDVkOSBcdTA1ZDdcdTA1ZTRcdTA1ZTZcdTA1ZDlcdTA1ZGQgXHUwNWQxXHUwNWQ5XHUwNWUw
XHUwNWQ5XHUwNWQ0XHUwNWRkLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0K
ICAgICAgXSwKICAgICAgImVhY2giOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUw
NWQxXHUwNWQ2XHUwNWRlXHUwNWRmIFx1MDVkNFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkOFx1MDVk
NCBcdTA1ZDRcdTA1ZTFcdTA1ZWFcdTA1ZGJcdTA1ZGMgXHUwNWUyXHUwNWRjIFx1MDVkZVx1MDVk
NVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIFx1MDVkNVx1MDVkNlx1MDVk
Ylx1MDVkNVx1MDVlOCBcdTA1ZTJcdTA1ZThcdTA1ZGEgXHUwNWRlXHUwNWRlXHUwNWQ1XHUwNWU2
XHUwNWUyLiBcdTA1ZDFcdTA1ZTFcdTA1ZDVcdTA1ZTMgXHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQz
IFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNSAobUEpIFx1MDVkNVx1MDVkMFx1MDVlYSBcdTA1ZDRc
dTA1ZGVcdTA1ZWFcdTA1ZDcgXHUwNWRlXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUw
NWRlXHUwNWQ4XHUwNWU4IEIgKFYpLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAg
IH0KICAgICAgXSwKICAgICAgImZpbmlzaCI6IFtdCiAgICB9LAogICAgewogICAgICAiaWQiOiAi
YjA2LWxvdy1wb3dlci1wcm9maWxlIiwKICAgICAgInN0YWdlIjogNiwKICAgICAgInRpdGxlIjog
Ilx1MDVlNFx1MDVlOFx1MDVkNVx1MDVlNFx1MDVkOVx1MDVkYyBcdTA1ZDdcdTA1ZTFcdTA1ZGJc
dTA1ZDVcdTA1ZTBcdTA1ZDkgXHUwNWRlXHUwNWRjXHUwNWQwIFx1MDVkMS0xMCBcdTA1ZGVcdTA1
ZDhcdTA1ZTgiLAogICAgICAid2h5IjogIlx1MDVkYlx1MDVkYyBcdTA1ZDRcdTA1ZDRcdTA1ZDJc
dTA1ZDNcdTA1ZThcdTA1ZDVcdTA1ZWEgXHUwNWQ0XHUwNWQ3XHUwNWUxXHUwNWRiXHUwNWQ1XHUw
NWUwXHUwNWQ5XHUwNWQ1XHUwNWVhIFx1MDVkOVx1MDVkN1x1MDVkMyAoODAgTUh6LCBBRFBDTSwg
XHUwNWRlXHUwNWUxXHUwNWQyXHUwNWU4XHUwNWVhIDYwLCA4IGRCbSk6IFx1MDVkNlx1MDVlOFx1
MDVkZCBcdTA1ZGVcdTA1ZDVcdTA1ZGMgXHUwNWQwXHUwNWQ1XHUwNWQxXHUwNWQzXHUwNWRmIFx1
MDVkNVx1MDVkMFx1MDVkOVx1MDVkYlx1MDVkNVx1MDVlYS4gXHUwNWRlXHUwNWU5XHUwNWQ1XHUw
NWQ1XHUwNWQ5XHUwNWRkIFx1MDVkYy1yMDkgXHUwNWQxXHUwNWU2XHUwNWUyXHUwNWQzIDIwIGRC
bS4iLAogICAgICAibW9kZSI6ICJyYWRpbyIsCiAgICAgICJyZWNvcmQiOiB0cnVlLAogICAgICAi
c2V0dGxlX3MiOiAxNSwKICAgICAgImdlYXIiOiBbCiAgICAgICAgIlx1MDVlMVx1MDVkNVx1MDVk
Y1x1MDVkY1x1MDVlYSBMaVBvIFx1MDVlN1x1MDVkOFx1MDVlMFx1MDVkNCIsCiAgICAgICAgIlx1
MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIChcdTA1ZDZc
dTA1ZThcdTA1ZGQpIiwKICAgICAgICAiXHUwNWUxXHUwNWU4XHUwNWQ4IFx1MDVkZVx1MDVkM1x1
MDVkOVx1MDVkM1x1MDVkNCIKICAgICAgXSwKICAgICAgInNldHVwIjogWwogICAgICAgICJ7bWlj
fSBcdTA1ZTJcdTA1ZGMgTGlQbyBcdTA1ZDNcdTA1ZThcdTA1ZGEgXHUwNWRlXHUwNWQ1XHUwNWRj
XHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEsIDEwIFx1MDVkZVx1MDVkOFx1MDVlOCBc
dTA1ZGUte2RvbmdsZX0sIFx1MDVkMFx1MDVlYVx1MDVkNCBcdTA1ZGVcdTA1ZDNcdTA1ZDFcdTA1
ZTggXHUwNWRlXHUwNWRlXHUwNWQ4XHUwNWU4LiIKICAgICAgXSwKICAgICAgInBhcmFtcyI6IHsK
ICAgICAgICAibGluayI6ICJlc3Bub3ciLAogICAgICAgICJzcmMiOiAibWljIiwKICAgICAgICAi
cmF0ZSI6IDE2MDAwLAogICAgICAgICJjb2RlYyI6ICJhZHBjbSIsCiAgICAgICAgImZyYW1lX21z
IjogNjAsCiAgICAgICAgInR4cHdyIjogOCwKICAgICAgICAiY3B1IjogODAsCiAgICAgICAgImdh
aW4iOiAxMiwKICAgICAgICAibGVkIjogMAogICAgICB9LAogICAgICAic3dlZXAiOiBudWxsLAog
ICAgICAic3RlcF9zIjogMjAsCiAgICAgICJzaWduYWwiOiAic3BlZWNoIiwKICAgICAgIm1ldHJp
Y3MiOiBbCiAgICAgICAgImxvc3NfcGN0IiwKICAgICAgICAiZHJvcG91dHMiLAogICAgICAgICJq
aXR0ZXJfbXMiLAogICAgICAgICJyc3NpX2F2ZyIsCiAgICAgICAgImxldmVsX2RiZnMiCiAgICAg
IF0sCiAgICAgICJtYW51YWwiOiBbCiAgICAgICAgIm1BX2F2ZyIsCiAgICAgICAgImRpc3RhbmNl
X20iLAogICAgICAgICJyYXRpbmciLAogICAgICAgICJub3RlcyIKICAgICAgXSwKICAgICAgInBy
ZXAiOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWUwXHUwNWVhXHUwNWU3IFx1
MDVkMFx1MDVlYSBcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWQ0LVVTQiBcdTA1ZDVcdTA1ZDBcdTA1
ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVkZS17bWljfS4iLAogICAgICAgICAgIndh
aXQiOiAibWljX3VzYl9vZmYiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6
ICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQTogXHUw
NWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZGNcdTA1ZTlcdTA1
ZTdcdTA1ZTIgbUEsIFx1MDVlOVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZGMtQ09NLCBcdTA1ZDdc
dTA1ZDVcdTA1ZDJcdTA1ZDQgXHUwNWUyXHUwNWRjIG1BIERDLiIsCiAgICAgICAgICAid2FpdCI6
ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQwXHUw
NWQzXHUwNWQ1XHUwNWRkIFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1
ZGNcdTA1ZDQgXHUwNWQwXHUwNWRjIFx1MDVlOVx1MDVlN1x1MDVlMiBtQSBcdTA1ZTlcdTA1ZGMg
XHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEuIENPTSBc
dTA1ZTlcdTA1ZGMgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUw
NWU4IEEgXHUwNWQwXHUwNWRjIEJBVCsgXHUwNWU5XHUwNWRjIHttaWN9LiIsCiAgICAgICAgICAi
d2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUw
NWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1ZDVcdTA1
ZGNcdTA1ZGNcdTA1ZDQgXHUwNWQwXHUwNWRjIEJBVFx1MjIxMiBcdTA1ZTlcdTA1ZGMge21pY30u
IiwKICAgICAgICAgICJ3YWl0IjogIm1pY19saW5rIgogICAgICAgIH0sCiAgICAgICAgewogICAg
ICAgICAgInRleHQiOiAiXHUwNWQ1XHUwNWQzXHUwNWQwIFx1MDVlOVx1MDVkNFx1MDVkMFx1MDVl
MFx1MDVkOFx1MDVlMFx1MDVkNCBcdTA1ZDRcdTA1ZDdcdTA1ZDlcdTA1ZTZcdTA1ZDVcdTA1ZTBc
dTA1ZDlcdTA1ZWEgXHUwNWRlXHUwNWQ3XHUwNWQ1XHUwNWQxXHUwNWU4XHUwNWVhIFx1MDVkYy17
bWljfSAoXHUwNWRlXHUwNWQ3XHUwNWQxXHUwNWU4IFUuRkwgXHUwNWRjXHUwNWQ3XHUwNWQ1XHUw
NWU1IFx1MDVlMlx1MDVkMyBcdTA1ZDRcdTA1ZTFcdTA1ZDVcdTA1ZTMpLiIsCiAgICAgICAgICAi
d2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUw
NWQ0XHUwNWUwXHUwNWQ3IFx1MDVkMFx1MDVlYSB7bWljfSBcdTA1ZDVcdTA1ZDBcdTA1ZWEgXHUw
NWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgMTAgXHUwNWRl
XHUwNWQ4XHUwNWU4IFx1MDVkZS17ZG9uZ2xlfSwgXHUwNWQxXHUwNWQyXHUwNWQ1XHUwNWQxXHUw
NWQ0IDEgXHUwNWRlXHUwNWQ4XHUwNWU4LCBcdTA1ZTdcdTA1ZDUgXHUwNWU4XHUwNWQwXHUwNWQ5
XHUwNWQ5XHUwNWQ0LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAg
XSwKICAgICAgImVhY2giOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRjXHUw
NWQ3XHUwNWU1IFwiXHUwNWQ0XHUwNWQxXHUwNWQwXCIgXHUwNWQ1XHUwNWRjXHUwNWRhIFx1MDVk
Yy17bWljfSAoXHUwNWQ5XHUwNWU5IDE1IFx1MDVlOVx1MDVlMFx1MDVkOVx1MDVkNVx1MDVlYSku
IFx1MDVlMlx1MDVkZVx1MDVkNVx1MDVkMyAxIFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZGVcdTA1
ZGVcdTA1ZTBcdTA1ZDUsIFx1MDVlNFx1MDVlMFx1MDVkOVx1MDVkZCBcdTA1ZDBcdTA1ZGNcdTA1
ZDlcdTA1ZDUuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7
CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDFcdTA1ZDZcdTA1ZGVcdTA1ZGYgXHUwNWQ0XHUwNWQ0
XHUwNWU3XHUwNWRjXHUwNWQ4XHUwNWQ0IFx1MDVlN1x1MDVlOFx1MDVkMCBcdTA1ZDFcdTA1ZTdc
dTA1ZDVcdTA1ZGMgXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVkZVx1MDVlMVx1MDVlNFx1MDVlOFx1
MDVkOVx1MDVkZCAxIFx1MDVlMlx1MDVkMyAyMCBcdTA1ZDVcdTA1ZDRcdTA1ZTFcdTA1ZWFcdTA1
ZGJcdTA1ZGMgXHUwNWUyXHUwNWRjIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVk
ZVx1MDVkOFx1MDVlOCBBLiBcdTA1ZDdcdTA1ZDZcdTA1ZDVcdTA1ZTgsIFx1MDVkNFx1MDVlN1x1
MDVkY1x1MDVkMyBtQSBcdTA1ZDUtMTAgXHUwNWQxXHUwNWRlXHUwNWU4XHUwNWQ3XHUwNWU3LCBc
dTA1ZDRcdTA1ZDBcdTA1ZDZcdTA1ZGYgXHUwNWQ1XHUwNWVhXHUwNWRmIFx1MDVlNlx1MDVkOVx1
MDVkNVx1MDVkZi4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0s
CiAgICAgICJmaW5pc2giOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWUwXHUw
NWVhXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1
ZDQgXHUwNWRlLXttaWN9IFx1MDVkNVx1MDVkNFx1MDVkN1x1MDVkNlx1MDVlOCBcdTA1ZDBcdTA1
ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVkY1x1MDVlNFx1MDVkM1x1MDVkOVx1MDVk
ZCBcdTA1ZGNcdTA1ZTRcdTA1ZTBcdTA1ZDkgXHUwNWQ0XHUwNWQxXHUwNWQzXHUwNWQ5XHUwNWU3
XHUwNWQ0IFx1MDVkNFx1MDVkMVx1MDVkMFx1MDVkNC4iLAogICAgICAgICAgIndhaXQiOiAibmV4
dCIKICAgICAgICB9CiAgICAgIF0KICAgIH0KICBdCn0K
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
