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
    var cols = new List<string> { "run", "test", "stage", "title", "time", "tx_board", "rx_board", "step", "round", "sweep_key", "sweep_value", "link", "config" };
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
dCgod2hhdCA/ICfXqdeS15nXkNeUICgnICsgd2hhdCArICcpOiAnIDogJycpICsgZS5tZXNzYWdl
LCB0cnVlKTsgcmV0dXJuIG51bGw7IH0gfQovLyBjYXJkIHRleHQ6IHttaWN9L3tkb25nbGV9IC0+
IGNvbG91cmVkIGNoaXBzLCB7dmFsdWV9IC0+IHRoZSBzdGVwIHZhbHVlOyBMYXRpbi9udW1iZXIg
cnVucyBpc29sYXRlZCAoYmlkaSkKZnVuY3Rpb24gZ3RleHQocywgdmFsdWUpIHsKICByZXR1cm4g
U3RyaW5nKHMgPT0gbnVsbCA/ICcnIDogcykuc3BsaXQoLyhce21pY1x9fFx7ZG9uZ2xlXH18XHt2
YWx1ZVx9KS8pLm1hcCgocCkgPT4KICAgIHAgPT09ICd7bWljfScgPyBiZENoaXAoJ3R4JykgOiBw
ID09PSAne2RvbmdsZX0nID8gYmRDaGlwKCdyeCcpIDogcCA9PT0gJ3t2YWx1ZX0nID8gJzxiZGkg
Y2xhc3M9Im51bSI+JyArIGVzYyh2YWx1ZSA9PSBudWxsID8gJycgOiB2YWx1ZSkgKyAnPC9iZGk+
JyA6IGJpZGkocCkpLmpvaW4oJycpOwp9Ci8vIGluLXBhZ2UgZGlhbG9nIChubyBhbGVydC9jb25m
aXJtL3Byb21wdCkKZnVuY3Rpb24gYXNrKG1zZywgb2tUZXh0LCBjYW5jZWxUZXh0LCBkYW5nZXIp
IHsKICByZXR1cm4gbmV3IFByb21pc2UoKHJlcykgPT4gewogICAgJCgnZGxnTXNnJykuaW5uZXJI
VE1MID0gbXNnOwogICAgJCgnZGxnQnRucycpLmlubmVySFRNTCA9ICc8YnV0dG9uIGNsYXNzPSIn
ICsgKGRhbmdlciA/ICdzdG9wYnRuJyA6ICdwcmknKSArICciIGlkPSJkbGdPayIgc3R5bGU9ImZv
bnQtc2l6ZToxNHB4O3BhZGRpbmc6NnB4IDE2cHgiPicgKyBlc2Mob2tUZXh0IHx8ICfXkNeZ16nX
ldeoJykgKyAnPC9idXR0b24+PGJ1dHRvbiBpZD0iZGxnTm8iIHN0eWxlPSJmb250LXNpemU6MTRw
eDtwYWRkaW5nOjZweCAxNnB4Ij4nICsgZXNjKGNhbmNlbFRleHQgfHwgJ9eR15nXmNeV15wnKSAr
ICc8L2J1dHRvbj4nOwogICAgJCgnZGxnJykuY2xhc3NMaXN0LmFkZCgnb24nKTsKICAgIGNvbnN0
IGRvbmUgPSAodikgPT4geyAkKCdkbGcnKS5jbGFzc0xpc3QucmVtb3ZlKCdvbicpOyBkb2N1bWVu
dC5yZW1vdmVFdmVudExpc3RlbmVyKCdrZXlkb3duJywga2QpOyByZXModik7IH07CiAgICBjb25z
dCBrZCA9IChlKSA9PiB7IGlmIChlLmtleSA9PT0gJ0VzY2FwZScpIGRvbmUoZmFsc2UpOyB9Owog
ICAgZG9jdW1lbnQuYWRkRXZlbnRMaXN0ZW5lcigna2V5ZG93bicsIGtkKTsKICAgICQoJ2RsZ09r
Jykub25jbGljayA9ICgpID0+IGRvbmUodHJ1ZSk7ICQoJ2RsZ05vJykub25jbGljayA9ICgpID0+
IGRvbmUoZmFsc2UpOwogICAgJCgnZGxnTm8nKS5mb2N1cygpOwogIH0pOwp9CmZ1bmN0aW9uIGZt
dE51bSh2LCBrZXkpIHsKICBpZiAodiA9PT0gdW5kZWZpbmVkIHx8IHYgPT09IG51bGwgfHwgdiA9
PT0gJycpIHJldHVybiAn4oCUJzsKICBpZiAodHlwZW9mIHYgPT09ICdzdHJpbmcnKSB7IGNvbnN0
IG4gPSBOdW1iZXIodik7IGlmICh2LnRyaW0oKSAhPT0gJycgJiYgaXNGaW5pdGUobikpIHYgPSBu
OyBlbHNlIHJldHVybiBlc2Modik7IH0KICBpZiAoIWlzTnVtKHYpKSByZXR1cm4gZXNjKEpTT04u
c3RyaW5naWZ5KHYpKTsKICBpZiAoa2V5ID09PSAnaGVhcCcpIHJldHVybiAoTWF0aC5hYnModikg
PiA0MDk2ID8gdiAvIDEwMjQgOiB2KS50b0ZpeGVkKDApOyAvLyBieXRlcyAoWFNUQSAvIHYwLjEg
aG9zdCkgb3IgS0IgKEgxMykKICBjb25zdCBhID0gTWF0aC5hYnModik7CiAgY29uc3QgZCA9IGEg
Pj0gMTAwID8gMCA6IGEgPj0gMTAgPyAxIDogYSA+PSAxID8gMiA6IDM7CiAgcmV0dXJuICgrdi50
b0ZpeGVkKGQpKS50b1N0cmluZygpLnJlcGxhY2UoJy0nLCAn4oiSJyk7Cn0KZnVuY3Rpb24gbWV0
cmljVmFsKG1ldHJpY3MsIGtleSkgewogIGlmICghbWV0cmljcykgcmV0dXJuIHVuZGVmaW5lZDsK
ICBsZXQgdiA9IHBpY2sobWV0cmljcywga2V5LCBjYW1lbChrZXkpKTsKICBpZiAodiA9PT0gdW5k
ZWZpbmVkKSB7CiAgICBjb25zdCBhbGlhcyA9IHsgc25yX2RiOiAnc25yJywgdGhkX3BjdDogJ3Ro
ZCcsIGxvc3NfcGN0OiAnbG9zcycsIGZsb29yX2RiZnM6ICdmbG9vcicsIGxldmVsX2RiZnM6ICds
ZXZlbCcsIHBlYWtfZGJmczogJ3BlYWsnLCB0ZW1wX2M6ICd0ZW1wJyB9OwogICAgaWYgKGFsaWFz
W2tleV0pIHYgPSBtZXRyaWNzW2FsaWFzW2tleV1dOwogICAgaWYgKHYgPT09IHVuZGVmaW5lZCAm
JiBrZXkuc3RhcnRzV2l0aCgncnNzaV8nKSAmJiBtZXRyaWNzLnJzc2kgJiYgdHlwZW9mIG1ldHJp
Y3MucnNzaSA9PT0gJ29iamVjdCcpIHYgPSBtZXRyaWNzLnJzc2lba2V5LnNsaWNlKDUpXTsKICB9
CiAgcmV0dXJuIHY7Cn0KZnVuY3Rpb24gZm10RnIoZnIpIHsKICBpZiAoIWZyKSByZXR1cm4gJ+KA
lCc7CiAgbGV0IHB0cyA9IFtdOwogIGlmIChBcnJheS5pc0FycmF5KGZyKSkgcHRzID0gZnIubWFw
KChwKSA9PiBBcnJheS5pc0FycmF5KHApID8gcCA6IFtwaWNrKHAsICdoeicsICdmJywgJ2ZyZXEn
KSwgcGljayhwLCAnZGInLCAnZEInLCAndicpXSk7CiAgZWxzZSBpZiAodHlwZW9mIGZyID09PSAn
b2JqZWN0JykgcHRzID0gT2JqZWN0LmtleXMoZnIpLm1hcCgoaykgPT4gW051bWJlcihrKSwgZnJb
a11dKTsKICBwdHMgPSBwdHMuZmlsdGVyKChwKSA9PiBwWzBdICE9IG51bGwpLnNvcnQoKGEsIGIp
ID0+IGFbMF0gLSBiWzBdKTsKICBpZiAoIXB0cy5sZW5ndGgpIHJldHVybiAn4oCUJzsKICByZXR1
cm4gJzxkaXYgY2xhc3M9ImZyIj4nICsgcHRzLm1hcCgocCkgPT4gKHBbMF0gPj0gMTAwMCA/IChw
WzBdIC8gMTAwMCkgKyAnaycgOiBwWzBdKSArICc6ICcgKyBmbXROdW0oTnVtYmVyKHBbMV0pKSAp
LmpvaW4oJyDCtyAnKSArICc8L2Rpdj4nOwp9Ci8vIHJldHVybnMgcGxhaW4gdGV4dCAoY2FsbGVy
cyBlc2NhcGUpOyBsYWJlbCBIZWJyZXcsIHZhbHVlIGlzb2xhdGVkIGJ5IHRoZSBjaGlwIG1hcmt1
cApmdW5jdGlvbiBjZmdDaGlwKGssIHYpIHsgcmV0dXJuIChDRkdfTEFCRUxba10gfHwgaykgKyAn
OiAnICsgY2ZnVmFsKGssIHYpOyB9CmZ1bmN0aW9uIGNmZ0NoaXBIdG1sKGssIHYsIGNscykgeyBy
ZXR1cm4gJzxzcGFuIGNsYXNzPSJjaGlwJyArIChjbHMgPyAnICcgKyBjbHMgOiAnJykgKyAnIj4n
ICsgZXNjKENGR19MQUJFTFtrXSB8fCBrKSArICc6IDxiZGk+JyArIGVzYyhjZmdWYWwoaywgdikp
ICsgJzwvYmRpPjwvc3Bhbj4nOyB9CmZ1bmN0aW9uIGZtdFRpbWUodCkgewogIGlmICghdCkgcmV0
dXJuICfigJQnOwogIGNvbnN0IGQgPSBuZXcgRGF0ZSh0KTsgaWYgKGlzTmFOKGQpKSByZXR1cm4g
ZXNjKHQpOwogIGNvbnN0IHAgPSAobikgPT4gU3RyaW5nKG4pLnBhZFN0YXJ0KDIsICcwJyk7CiAg
cmV0dXJuIHAoZC5nZXREYXRlKCkpICsgJy4nICsgcChkLmdldE1vbnRoKCkgKyAxKSArICcgJyAr
IHAoZC5nZXRIb3VycygpKSArICc6JyArIHAoZC5nZXRNaW51dGVzKCkpOwp9CgovKiA9PT09PSBt
b2RlbCA9PT09PSAqLwpjb25zdCBTID0geyBjYXQ6IHsgc3RhZ2VzOiBbXSwgdGVzdHM6IFtdIH0s
IGJ5SWQ6IHt9LCBzdGF0ZTogbnVsbCwgcnVuczogW10sIGRvbmU6IHt9LCBzZWw6IG51bGwsIHNl
bFJ1bjoge30sIHNjcmVlbjogJ3Rlc3RzJywgb3Blbjoge30sIHVuaXRzOiB7fSwgcmVzT3Blbjog
e30sIHNldHRpbmdzOiBudWxsIH07CgpmdW5jdGlvbiBub3JtUnVucyhyKSB7CiAgbGV0IHJ1bnMg
PSBBcnJheS5pc0FycmF5KHIpID8gciA6IChyICYmIChyLnJ1bnMgfHwgci5yZXN1bHRzIHx8IHIu
aXRlbXMpKSB8fCBbXTsKICBpZiAociAmJiByLmRvbmUgJiYgdHlwZW9mIHIuZG9uZSA9PT0gJ29i
amVjdCcpIE9iamVjdC5hc3NpZ24oUy5kb25lLCByLmRvbmUpOwogIHJldHVybiBydW5zLm1hcCgo
eCkgPT4gKHsKICAgIHJhdzogeCwKICAgIGlkOiBwaWNrKHgsICdydW5JZCcsICdpZCcsICdkaXIn
LCAncGF0aCcpLAogICAgdGVzdElkOiBwaWNrKHgsICd0ZXN0SWQnLCAndGVzdCcpLAogICAgdGlt
ZTogcGljayh4LCAnc3RhcnRlZCcsICd0aW1lJywgJ3N0YXJ0JywgJ3RzJyksCiAgICBib2FyZDog
cGljayh4LCAnYm9hcmROaWNrJywgJ3R4TmljaycpIHx8ICh4LmJvYXJkcyAmJiB4LmJvYXJkcy50
eCAmJiAoeC5ib2FyZHMudHgubmljayB8fCAoeC5ib2FyZHMudHgucG9ydCA9PT0gJ3JhZGlvJyA/
ICfXk9eo15og15TXk9eV16DXktecJyA6IHguYm9hcmRzLnR4LnBvcnQpKSkgfHwgKHgudHggJiYg
eC50eC5uaWNrKSB8fCAodHlwZW9mIHguYm9hcmQgPT09ICdzdHJpbmcnID8geC5ib2FyZCA6ICcn
KSB8fCAnJywKICAgIHN0YXR1czogcGljayh4LCAnc3RhdGUnLCAnc3RhdHVzJykgfHwgJycsCiAg
ICBub3RlczogeC5ub3RlcyB8fCAnJywKICAgIHN3ZWVwS2V5OiBwaWNrKHgsICdzd2VlcEtleScp
IHx8ICh4LnN3ZWVwICYmIHguc3dlZXAua2V5KSB8fCAoQXJyYXkuaXNBcnJheSh4LnN0ZXBzKSAm
JiB4LnN0ZXBzWzBdICYmIHguc3RlcHNbMF0ua2V5KSB8fCBudWxsLAogICAgc3RlcHM6IChBcnJh
eS5pc0FycmF5KHguc3RlcHMpID8geC5zdGVwcyA6IFtdKS5tYXAobm9ybVN0ZXApCiAgfSkpLnNv
cnQoKGEsIGIpID0+IFN0cmluZyhiLnRpbWUgfHwgJycpLmxvY2FsZUNvbXBhcmUoU3RyaW5nKGEu
dGltZSB8fCAnJykpKTsKfQpmdW5jdGlvbiBub3JtU3RlcChzLCBpKSB7CiAgcmV0dXJuIHsKICAg
IHJhdzogcywKICAgIGk6IHBpY2socywgJ24nLCAnc3RlcCcsICdpbmRleCcpID8/IChpICsgMSks
CiAgICBlcnI6IHMuZXJyIHx8ICcnLAogICAgdmFsdWU6IHBpY2socywgJ3ZhbHVlJywgJ3N3ZWVw
VmFsdWUnLCAneCcpLAogICAgY2ZnOiBzLmNmZyB8fCBzLmNvbmZpZyB8fCB7fSwKICAgIG1ldHJp
Y3M6IHMubWV0cmljcyB8fCBzLmF1dG8gfHwge30sCiAgICBmaWVsZHM6IHMubWFudWFsIHx8IHMu
ZmllbGRzIHx8IHt9LAogICAgd2F2OiBwaWNrKHMsICd3YXYnLCAnZmlsZScsICd3YXZGaWxlJykK
ICB9Owp9CmZ1bmN0aW9uIGJvYXJkcygpIHsgcmV0dXJuIChTLnN0YXRlICYmIFMuc3RhdGUuYm9h
cmRzKSB8fCBbXTsgfQpmdW5jdGlvbiBib2FyZEJ5KHJvbGUpIHsgcmV0dXJuIGJvYXJkcygpLmZp
bmQoKGIpID0+IChiLnJvbGUgfHwgKGIuc3RhICYmIGIuc3RhLnJvbGUpKSA9PT0gcm9sZSk7IH0K
ZnVuY3Rpb24gdHhJbmZvKCkgewogIGNvbnN0IHR4ID0gYm9hcmRCeSgndHgnKTsgaWYgKHR4KSBy
ZXR1cm4geyBiOiB0eCwgc3RhOiB0eC5zdGEgfHwge30sIHZpYTogJycgfTsKICBjb25zdCByeCA9
IGJvYXJkQnkoJ3J4Jyk7IGNvbnN0IHJzID0gcnggJiYgcnguc3RhOwogIGNvbnN0IHJlbGF5ZWQg
PSAocnggJiYgcngucmVtb3RlKSB8fCAocnMgJiYgKHJzLnR4IHx8IHJzLnR4U3RhIHx8IHJzLnBl
ZXJTdGEpKTsKICBpZiAocmVsYXllZCkgcmV0dXJuIHsgYjogbnVsbCwgc3RhOiByZWxheWVkLCB2
aWE6ICfXk9eo15og15TXk9eV16DXktecJyB9OwogIHJldHVybiB7IGI6IG51bGwsIHN0YTogbnVs
bCwgdmlhOiAnJyB9Owp9CmZ1bmN0aW9uIGFjdGl2ZVJ1bigpIHsgY29uc3QgciA9IFMuc3RhdGUg
JiYgUy5zdGF0ZS5ydW47IHJldHVybiByICYmIChyLmFjdGl2ZSAhPT0gZmFsc2UpICYmICghci5z
dGF0ZSB8fCByLnN0YXRlID09PSAncnVubmluZycpICYmIHBpY2sociwgJ3Rlc3RJZCcsICd0ZXN0
JykgPyByIDogbnVsbDsgfQoKLyogPT09PT0gbmF2ID09PT09ICovCmRvY3VtZW50LnF1ZXJ5U2Vs
ZWN0b3JBbGwoJyNzaWRlIGEnKS5mb3JFYWNoKChhKSA9PiBhLm9uY2xpY2sgPSAoKSA9PiBzaG93
KGEuZGF0YXNldC5zKSk7CmZ1bmN0aW9uIHNob3cocykgewogIFMuc2NyZWVuID0gczsKICBkb2N1
bWVudC5xdWVyeVNlbGVjdG9yQWxsKCcjc2lkZSBhJykuZm9yRWFjaCgoYSkgPT4gYS5jbGFzc0xp
c3QudG9nZ2xlKCdvbicsIGEuZGF0YXNldC5zID09PSBzKSk7CiAgZG9jdW1lbnQucXVlcnlTZWxl
Y3RvckFsbCgnLnNjcicpLmZvckVhY2goKHgpID0+IHguY2xhc3NMaXN0LnRvZ2dsZSgnb24nLCB4
LmlkID09PSAncy0nICsgcykpOwogIGlmIChzID09PSAncmVzdWx0cycpIGxvYWRSZXN1bHRzKCku
dGhlbihyZW5kZXJSZXN1bHRzKTsKICBpZiAocyA9PT0gJ2JvYXJkcycpIHJlbmRlckJvYXJkcygp
OwogIGlmIChzID09PSAnbGl2ZScpIHsgcmVuZGVyTGl2ZUNmZygpOyBkcmF3TGl2ZSgpOyB9CiAg
aWYgKHMgPT09ICdzZXR0aW5ncycpIHJlbmRlclNldHRpbmdzKCk7CiAgaWYgKHMgPT09ICd0ZXN0
cycpIHsgcmVuZGVyVHJlZSgpOyByZW5kZXJEZXRhaWwoKTsgfQogIGxvY2F0aW9uLmhhc2ggPSBz
Owp9CmNvbnN0IFNDUkVFTlMgPSBbJ3Rlc3RzJywgJ2JvYXJkcycsICdsaXZlJywgJ3Jlc3VsdHMn
LCAnc2V0dGluZ3MnXTsKCi8qID09PT09IHNldHRpbmdzIHNjcmVlbiAoVTcpID09PT09ICovCmFz
eW5jIGZ1bmN0aW9uIGxvYWRTZXR0aW5ncygpIHsgY29uc3QgciA9IGF3YWl0IHNhZmUoYXBpLnNl
dHRpbmdzKCksICfXmNei15nXoNeqINeU15TXkteT16jXldeqJyk7IGlmIChyKSBTLnNldHRpbmdz
ID0geyBjYWJsZTogci5jYWJsZSB8fCAnY3V0JyB9OyB9CmZ1bmN0aW9uIHJlbmRlclNldHRpbmdz
KCkgewogIGNvbnN0IGMgPSBjYWJsZSgpOyBjb25zdCBzdCA9IFMuc3RhdGUgfHwge307CiAgbGV0
IGggPSAnPGgxPteb15HXnCDXlC1VU0Ig16nXnCDXlCcgKyBiZENoaXAoJ3R4JykgKyAnPC9oMT48
ZGl2IGNsYXNzPSJtdSBzbSIgc3R5bGU9Im1hcmdpbi1ib3R0b206NnB4Ij7XkNek16nXqCDXnNeU
15fXnNeZ16Mg15HXm9ecINeo15LXoiwg15LXnSDXkdeQ157XpteiINeR15PXmden15QuPC9kaXY+
JzsKICBoICs9ICc8ZGl2IGNsYXNzPSJvcHQnICsgKGMgPT09ICdjdXQnID8gJyBvbicgOiAnJykg
KyAnIiBkYXRhLWNhYmxlPSJjdXQiPjxpbnB1dCB0eXBlPSJyYWRpbyIgbmFtZT0iY2FiIicgKyAo
YyA9PT0gJ2N1dCcgPyAnIGNoZWNrZWQnIDogJycpICsgJz48ZGl2PjxiPteX16rXldeaPC9iPiAo
15HXqNeZ16jXqiDXnteX15PXnCk8ZGl2IGNsYXNzPSJzbSI+15vXkdecINep15TXl9eV15gg15TX
kNeT15XXnSAoNSBWKSDXqdec15Ug15fXqteV15o6INeg16rXldeg15nXnSDXoteV15HXqNeZ150s
INeU15fXqdee15wg157XkteZ16Ig16jXpyDXnteU16HXpNenLiDXlNeb15HXnCDXoNep15DXqCDX
nteX15XXkdeoINeb15wg15TXltee158g15XXnNeQINee16DXqten15nXnSDXm9ec15XXnS48L2Rp
dj48L2Rpdj48L2Rpdj4nOwogIGggKz0gJzxkaXYgY2xhc3M9Im9wdCcgKyAoYyA9PT0gJ3JlZ3Vs
YXInID8gJyBvbicgOiAnJykgKyAnIiBkYXRhLWNhYmxlPSJyZWd1bGFyIj48aW5wdXQgdHlwZT0i
cmFkaW8iIG5hbWU9ImNhYiInICsgKGMgPT09ICdyZWd1bGFyJyA/ICcgY2hlY2tlZCcgOiAnJykg
KyAnPjxkaXY+PGI+16jXkteZ15w8L2I+PGRpdiBjbGFzcz0ic20iPteb15HXnCBVU0Ig16jXkteZ
15wuINeU15DXpNec15nXp9em15nXlCDXqteS15nXkyDXnteq15kg15zXl9eR16gg15XXnteq15kg
15zXoNeq16csINeV16rXlteU15Qg15zXkdeTINep16LXqdeZ16og15DXqiDXlteULjwvZGl2Pjwv
ZGl2PjwvZGl2Pic7CiAgaCArPSAnPGRpdiBjbGFzcz0icm93IiBzdHlsZT0ibWFyZ2luOjEwcHgg
MCAyMnB4Ij48YnV0dG9uIGlkPSJiQ2FibGUiPteU16jXpSDXkdeT15nXp9eqINeb15HXnDwvYnV0
dG9uPjxzcGFuIGNsYXNzPSJtdSBzbSI+157XldeV15PXkCDXqdeU15vXkdecINeU15fXqteV15og
15HXkNee16og157XoteR15nXqCDXoNeq15XXoNeZ150g15HXnNeZIDUgVi48L3NwYW4+PC9kaXY+
JzsKICBpZiAoc3QuZGVtbykgewogICAgY29uc3Qgc20gPSBzaW1TdGF0ZSgpOwogICAgaCArPSAn
PGgxPteh15nXnteV15zXpteZ15QgKNee16bXkSDXlNeT15LXnteUKTwvaDE+PGRpdiBjbGFzcz0i
bXUgc20iIHN0eWxlPSJtYXJnaW4tYm90dG9tOjhweCI+15DXmdefINec15XXl9eV16og15DXnteZ
16rXmdeZ150uINeU15vXpNeq15XXqNeZ150g157Xk9ee15nXnSDXkNeqINee15Qg16nXlNeZ15PX
mdeZ150g16nXnNeaINei15XXqdeV16ouPC9kaXY+PGRpdiBjbGFzcz0ic2ltIj4nICsKICAgICAg
JzxidXR0b24gZGF0YS1zaW09InVzYiIgY2xhc3M9IicgKyAoc20udXNiID8gJ29uJyA6ICcnKSAr
ICciIHN0eWxlPSJmb250LXNpemU6MTNweDtwYWRkaW5nOjRweCAxMnB4Ij5VU0Ig16nXnCDXlNee
15nXp9eo15XXpNeV1586ICcgKyAoc20udXNiID8gJ9ee15fXldeR16gnIDogJ9ee16DXldeq16cn
KSArICc8L2J1dHRvbj4nICsKICAgICAgJzxidXR0b24gZGF0YS1zaW09InN1cHBseSIgY2xhc3M9
IicgKyAoc20uc3VwcGx5ID8gJ29uJyA6ICcnKSArICciIHN0eWxlPSJmb250LXNpemU6MTNweDtw
YWRkaW5nOjRweCAxMnB4Ij7Xodek16c6ICcgKyAoc20uc3VwcGx5ID8gJ9eT15XXnNenJyA6ICfX
m9eR15XXmScpICsgJzwvYnV0dG9uPjwvZGl2Pic7CiAgfQogICQoJ3NldFBhZCcpLmlubmVySFRN
TCA9IGg7CiAgd2lyZVNpbSgkKCdzZXRQYWQnKSk7CiAgZG9jdW1lbnQucXVlcnlTZWxlY3RvckFs
bCgnW2RhdGEtY2FibGVdJykuZm9yRWFjaCgobykgPT4gby5vbmNsaWNrID0gYXN5bmMgKCkgPT4g
ewogICAgY29uc3QgdiA9IG8uZGF0YXNldC5jYWJsZTsgaWYgKHYgPT09IGNhYmxlKCkpIHJldHVy
bjsKICAgIGNvbnN0IHIgPSBhd2FpdCBzYWZlKGFwaS5zZXRTZXR0aW5ncyh7IGNhYmxlOiB2IH0p
LCAn16nXnteZ16jXqiDXlNeU15LXk9eo15QnKTsKICAgIGlmIChyKSB7IFMuc2V0dGluZ3MgPSB7
IC4uLihTLnNldHRpbmdzIHx8IHt9KSwgY2FibGU6IHIuY2FibGUgfHwgdiB9OyB0b2FzdCh2ID09
PSAnY3V0JyA/ICfXm9eR15wg15fXqteV15o6INec15Ag16bXqNeZ15og15zXl9eR16gg15XXnNeg
16rXpycgOiAn15vXkdecINeo15LXmdecOiDXlNeQ16TXnNeZ16fXpteZ15Qg16rXkteZ15Mg157X
qteZINec15fXkdeoINeV15zXoNeq16cnKTsgfQogICAgcmVuZGVyU2V0dGluZ3MoKTsKICB9KTsK
ICAkKCdiQ2FibGUnKS5vbmNsaWNrID0gKCkgPT4geyBpZiAoIVMuYnlJZFsneDAwLWNhYmxlLWNo
ZWNrJ10pIHsgdG9hc3QoJ9eR15PXmden16og15TXm9eR15wg15zXkCDXoNee16bXkNeUINeR16jX
qdeZ157XqiDXlNeR15PXmden15XXqicsIHRydWUpOyByZXR1cm47IH0gUy5zZWwgPSAneDAwLWNh
YmxlLWNoZWNrJzsgc2hvdygndGVzdHMnKTsgfTsKfQoKLyogPT09PT0gdG9wIGJhciA9PT09PSAq
LwpmdW5jdGlvbiByZW5kZXJUb3AoKSB7CiAgY29uc3Qgc3QgPSBTLnN0YXRlIHx8IHt9OwogIGNv
bnN0IHQgPSB0eEluZm8oKTsgY29uc3QgcnggPSBib2FyZEJ5KCdyeCcpOwogIGNvbnN0IHRzID0g
dC5zdGEgfHwge307CiAgY29uc3QgdHhPayA9ICEhKHQuYiA/IHQuYi5vayAhPT0gZmFsc2UgOiB0
LnN0YSk7CiAgY29uc3QgbGsgPSB0cy5saW5rIHx8ICh0cy5jZmcgJiYgdHMuY2ZnLmxpbmspOwog
IGNvbnN0IHR4UGFydHMgPSBbdC5iID8gdC5iLm5pY2sgfHwgdC5iLnBvcnQgOiAnJywgdC5iICYm
IHQuYi5uaWNrID8gdC5iLnBvcnQgOiAnJywgbGsgPyAoTElOS19OQU1FW2xrXSB8fCBsaykgOiAn
JywgaXNOdW0odHMudGVtcEMpID8gZm10TnVtKHRzLnRlbXBDKSArICcgwrBDJyA6ICcnLCB0LnZp
YV0uZmlsdGVyKEJvb2xlYW4pOwogICQoJ3N0VHgnKS5pbm5lckhUTUwgPSAnPHNwYW4gY2xhc3M9
ImRvdCAnICsgKHR4T2sgPyAnb24nIDogJycpICsgJyI+PC9zcGFuPicgKyBiZENoaXAoJ3R4Jykg
KyAnPHNwYW4+JyArICh0eFBhcnRzLmxlbmd0aCA/IHR4UGFydHMubWFwKCh4KSA9PiAnPGJkaT4n
ICsgZXNjKHgpICsgJzwvYmRpPicpLmpvaW4oJyDCtyAnKSA6ICfXnNeQINeg16jXkNeUJykgKyAn
PC9zcGFuPic7CiAgY29uc3QgcnMgPSAocnggJiYgcnguc3RhKSB8fCB7fTsKICAkKCdzdFJ4Jyku
aW5uZXJIVE1MID0gJzxzcGFuIGNsYXNzPSJkb3QgJyArIChyeCAmJiByeC5vayAhPT0gZmFsc2Ug
PyAnb24nIDogJycpICsgJyI+PC9zcGFuPicgKyBiZENoaXAoJ3J4JykgKyAnPHNwYW4+JyArCiAg
ICAocnggPyBbcngubmljayB8fCByeC5wb3J0LCByeC5uaWNrID8gcngucG9ydCA6ICcnLCBycy5w
ZWVyID8gKHJzLnBlZXIgPT09ICdjb25uZWN0ZWQnID8gJ9ee15fXldeR16gg15zXnteZ16fXqNeV
16TXldefJyA6IHJzLnBlZXIgPT09ICdzZWFyY2hpbmcnID8gJ9ee15fXpNepINee15nXp9eo15XX
pNeV158nIDogJ9eR15zXmSDXnteZ16fXqNeV16TXldefJykgOiAnJ10uZmlsdGVyKEJvb2xlYW4p
Lm1hcCgoeCkgPT4gJzxiZGk+JyArIGVzYyh4KSArICc8L2JkaT4nKS5qb2luKCcgwrcgJykgOiAn
15zXkCDXnteX15XXkdeoJykgKyAnPC9zcGFuPic7CiAgY29uc3QgbG9zcyA9IGxvc3NQY3QocnMp
OwogICQoJ3N0TGluaycpLmlubmVySFRNTCA9IHJ4ICYmIHJzLnBlZXIgPT09ICdjb25uZWN0ZWQn
ID8gJ9en15zXmdeY15QgPGJkaSBjbGFzcz0ibnVtIj4nICsgZm10TnVtKHJzLnJzc2kpICsgJyBk
Qm08L2JkaT4gwrcg15DXldeR15PXnyA8YmRpIGNsYXNzPSJudW0iPicgKyBmbXROdW0obG9zcykg
KyAnICU8L2JkaT4gwrcg16fXpteRIDxiZGkgY2xhc3M9Im51bSI+JyArIGZtdE51bShycy5rYnBz
KSArICcga2JwczwvYmRpPicgOiAnJzsKICBsZXQgZGggPSAnJzsKICBpZiAoc3QuZGVtbykgewog
ICAgY29uc3Qgc20gPSBzaW1TdGF0ZSgpOwogICAgZGggPSAnPHNwYW4gY2xhc3M9InNpbSI+PHNw
YW4gY2xhc3M9ImJhZGdlIj7XlNeT15LXnteUPC9zcGFuPjxzcGFuIGNsYXNzPSJtdSB4cyI+16HX
mdee15XXnNem15nXlDo8L3NwYW4+PGJ1dHRvbiBkYXRhLXNpbT0idXNiIiBjbGFzcz0iJyArIChz
bS51c2IgPyAnb24nIDogJycpICsgJyI+VVNCINep15wg15TXnteZ16fXqNeV16TXldefOiAnICsg
KHNtLnVzYiA/ICfXnteX15XXkdeoJyA6ICfXnteg15XXqtenJykgKyAnPC9idXR0b24+JyArCiAg
ICAgICc8YnV0dG9uIGRhdGEtc2ltPSJzdXBwbHkiIGNsYXNzPSInICsgKHNtLnN1cHBseSA/ICdv
bicgOiAnJykgKyAnIj7Xodek16c6ICcgKyAoc20uc3VwcGx5ID8gJ9eT15XXnNenJyA6ICfXm9eR
15XXmScpICsgJzwvYnV0dG9uPjwvc3Bhbj4nOwogIH0KICBpZiAoJCgnc3REZW1vJykuaW5uZXJI
VE1MICE9PSBkaCkgeyAkKCdzdERlbW8nKS5pbm5lckhUTUwgPSBkaDsgd2lyZVNpbSgkKCdzdERl
bW8nKSk7IH0KICAkKCd2ZXInKS50ZXh0Q29udGVudCA9IHN0LnZlcnNpb24gPyAndicgKyBzdC52
ZXJzaW9uIDogJyc7Cn0KLy8gZGVtbyBzaW11bGF0aW9uIHN0YXRlOiBob3N0IG1heSByZXBvcnQg
aXQgYXMgc3RhdGUuc2ltIHt1c2Isc3VwcGx5fTsgZWxzZSByZW1lbWJlciB3aGF0IHdlIHNlbnQK
Y29uc3QgU0lNID0geyB1c2I6IHRydWUsIHN1cHBseTogdHJ1ZSB9OwpmdW5jdGlvbiBzaW1TdGF0
ZSgpIHsgY29uc3QgcyA9IFMuc3RhdGUgJiYgUy5zdGF0ZS5zaW07IHJldHVybiBzICYmIHR5cGVv
ZiBzID09PSAnb2JqZWN0JyA/IHsgdXNiOiAhIXMudXNiLCBzdXBwbHk6ICEhcy5zdXBwbHkgfSA6
IFNJTTsgfQpmdW5jdGlvbiB3aXJlU2ltKHJvb3QpIHsKICByb290LnF1ZXJ5U2VsZWN0b3JBbGwo
J1tkYXRhLXNpbV0nKS5mb3JFYWNoKChiKSA9PiBiLm9uY2xpY2sgPSBhc3luYyAoKSA9PiB7CiAg
ICBjb25zdCBrID0gYi5kYXRhc2V0LnNpbTsgY29uc3Qgb24gPSAhc2ltU3RhdGUoKVtrXTsKICAg
IGNvbnN0IHIgPSBhd2FpdCBzYWZlKGsgPT09ICd1c2InID8gYXBpLmRlbW9Vc2Iob24pIDogYXBp
LmRlbW9TdXBwbHkob24pLCAn16HXmdee15XXnNem15nXlCcpOwogICAgaWYgKHIpIHsgU0lNW2td
ID0gb247IGlmIChTLnN0YXRlICYmIFMuc3RhdGUuc2ltKSBTLnN0YXRlLnNpbVtrXSA9IG9uOyB0
b2FzdChrID09PSAndXNiJyA/IChvbiA/ICdVU0Ig16nXnCDXlNee15nXp9eo15XXpNeV158g15fX
ldeR16ggKNeh15nXnteV15zXpteZ15QpJyA6ICdVU0Ig16nXnCDXlNee15nXp9eo15XXpNeV158g
16DXldeq16cgKNeh15nXnteV15zXpteZ15QpJykgOiAob24gPyAn15TXodek16cg15TXldeT15zX
pyAo16HXmdee15XXnNem15nXlCknIDogJ9eU16HXpNenINeb15XXkdeUICjXodeZ157Xldec16bX
mdeUKScpKTsgfQogICAgcG9sbCgpOwogIH0pOwp9CmNvbnN0IGxvc3NIaXN0ID0ge307CmZ1bmN0
aW9uIGxvc3NQY3Qoc3RhKSB7CiAgaWYgKCFzdGEpIHJldHVybiB1bmRlZmluZWQ7CiAgaWYgKGlz
TnVtKHN0YS5sb3NzUGN0KSkgcmV0dXJuIHN0YS5sb3NzUGN0OwogIGNvbnN0IHJ4ID0gc3RhLnJ4
UGt0cywgbG8gPSBzdGEubG9zdFBrdHM7IGlmICghaXNOdW0ocngpIHx8ICFpc051bShsbykpIHJl
dHVybiB1bmRlZmluZWQ7CiAgY29uc3QgcHJldiA9IGxvc3NIaXN0LnA7IGxvc3NIaXN0LnAgPSB7
IHJ4LCBsbyB9OwogIGlmIChwcmV2ICYmIHJ4ID49IHByZXYucnggJiYgbG8gPj0gcHJldi5sbykg
eyBjb25zdCBkID0gKHJ4IC0gcHJldi5yeCkgKyAobG8gLSBwcmV2LmxvKTsgaWYgKGQgPiAwKSB7
IGxvc3NIaXN0LnYgPSAxMDAgKiAobG8gLSBwcmV2LmxvKSAvIGQ7IHJldHVybiBsb3NzSGlzdC52
OyB9IHJldHVybiBsb3NzSGlzdC52OyB9CiAgcmV0dXJuIHJ4ICsgbG8gPiAwID8gMTAwICogbG8g
LyAocnggKyBsbykgOiAwOwp9CgovKiA9PT09PSB0ZXN0cyBzY3JlZW4gPT09PT0gKi8KZnVuY3Rp
b24gcmVuZGVyVHJlZSgpIHsKICBjb25zdCBlbCA9ICQoJ3RyZWUnKTsgbGV0IGggPSAnJzsKICBj
b25zdCBhciA9IGFjdGl2ZVJ1bigpOyBjb25zdCBhclRlc3QgPSBhciAmJiBwaWNrKGFyLCAndGVz
dElkJywgJ3Rlc3QnKTsKICBmb3IgKGNvbnN0IHN0IG9mIFMuY2F0LnN0YWdlcykgewogICAgY29u
c3QgdHMgPSBTLmNhdC50ZXN0cy5maWx0ZXIoKHQpID0+IFN0cmluZyh0LnN0YWdlKSA9PT0gU3Ry
aW5nKHN0LmlkKSkuc29ydCgoYSwgYikgPT4gKGEubmVlZHNfZ2VhciA/IDEgOiAwKSAtIChiLm5l
ZWRzX2dlYXIgPyAxIDogMCkpOwogICAgY29uc3QgZG4gPSB0cy5maWx0ZXIoKHQpID0+IFMuZG9u
ZVt0LmlkXSkubGVuZ3RoOwogICAgY29uc3Qgb3BlbiA9IFMub3BlbltzdC5pZF0gIT09IHVuZGVm
aW5lZCA/IFMub3BlbltzdC5pZF0gOiAodHMuc29tZSgodCkgPT4gdC5pZCA9PT0gUy5zZWwgfHwg
dC5pZCA9PT0gYXJUZXN0KSk7CiAgICBoICs9ICc8ZGl2IGNsYXNzPSJzdGciPjxkaXYgY2xhc3M9
ImgiIGRhdGEtc3Q9IicgKyBlc2Moc3QuaWQpICsgJyI+JyArIChvcGVuID8gJ+KWvicgOiAn4pa4
JykgKyAnIDxiPicgKyBlc2Moc3QubmFtZSkgKyAnPC9iPiA8c3BhbiBjbGFzcz0ibnVtIHhzIj4n
ICsgZG4gKyAnLycgKyB0cy5sZW5ndGggKyAnPC9zcGFuPjwvZGl2Pic7CiAgICBpZiAob3Blbikg
Zm9yIChjb25zdCB0IG9mIHRzKSB7CiAgICAgIGggKz0gJzxkaXYgY2xhc3M9InRpJyArIChTLnNl
bCA9PT0gdC5pZCA/ICcgb24nIDogJycpICsgJyIgZGF0YS10PSInICsgZXNjKHQuaWQpICsgJyI+
PHNwYW4gY2xhc3M9ImNrIj4nICsgKFMuZG9uZVt0LmlkXSA/ICfinJMnIDogJycpICsgJzwvc3Bh
bj48c3Bhbj4nICsgYmlkaSh0LnRpdGxlKSArIChhclRlc3QgPT09IHQuaWQgPyAnIDxzcGFuIGNs
YXNzPSJtdSI+wrcg16jXpTwvc3Bhbj4nIDogJycpICsgKHQubmVlZHNfZ2VhciA/ICcgPHNwYW4g
Y2xhc3M9Im11IHhzIiB0aXRsZT0iJyArIGVzYyh0Lm5lZWRzX2dlYXIpICsgJyI+wrcg15PXldeo
16kg16bXmdeV15M8L3NwYW4+JyA6ICcnKSArICc8L3NwYW4+PC9kaXY+JzsKICAgIH0KICAgIGgg
Kz0gJzwvZGl2Pic7CiAgfQogIGVsLmlubmVySFRNTCA9IGg7CiAgZWwucXVlcnlTZWxlY3RvckFs
bCgnLmgnKS5mb3JFYWNoKCh4KSA9PiB4Lm9uY2xpY2sgPSAoKSA9PiB7IGNvbnN0IGlkID0geC5k
YXRhc2V0LnN0OyBjb25zdCB0cyA9IFMuY2F0LnRlc3RzLmZpbHRlcigodCkgPT4gU3RyaW5nKHQu
c3RhZ2UpID09PSBpZCk7IGNvbnN0IGN1ciA9IFMub3BlbltpZF0gIT09IHVuZGVmaW5lZCA/IFMu
b3BlbltpZF0gOiB0cy5zb21lKCh0KSA9PiB0LmlkID09PSBTLnNlbCk7IFMub3BlbltpZF0gPSAh
Y3VyOyByZW5kZXJUcmVlKCk7IH0pOwogIGVsLnF1ZXJ5U2VsZWN0b3JBbGwoJy50aScpLmZvckVh
Y2goKHgpID0+IHgub25jbGljayA9ICgpID0+IHsgUy5zZWwgPSB4LmRhdGFzZXQudDsgcmVuZGVy
VHJlZSgpOyByZW5kZXJEZXRhaWwoKTsgfSk7Cn0KZnVuY3Rpb24gcnVuc0Zvcih0ZXN0SWQpIHsg
cmV0dXJuIFMucnVucy5maWx0ZXIoKHIpID0+IHIudGVzdElkID09PSB0ZXN0SWQpOyB9CmZ1bmN0
aW9uIHN0ZXBDb2xLZXkodCwgcnVuKSB7IHJldHVybiAodC5zd2VlcCAmJiB0LnN3ZWVwLmtleSkg
fHwgKHJ1biAmJiBydW4uc3dlZXBLZXkpIHx8IG51bGw7IH0KZnVuY3Rpb24gY2FibGUoKSB7IHJl
dHVybiAoUy5zZXR0aW5ncyAmJiBTLnNldHRpbmdzLmNhYmxlKSB8fCAoUy5zdGF0ZSAmJiBTLnN0
YXRlLnNldHRpbmdzICYmIFMuc3RhdGUuc2V0dGluZ3MuY2FibGUpIHx8ICdjdXQnOyB9Ci8vIFVJ
LXNpZGUgcHJlZmxpZ2h0LCBtaXJyb3JzIHRoZSBob3N0J3MgKHNwZWMgIkJlZm9yZSB0aGUgcnVu
Iik7IHRoZSBob3N0IHN0aWxsIGhhcyB0aGUgZmluYWwgd29yZApmdW5jdGlvbiBydW5CbG9jayh0
KSB7CiAgY29uc3QgYXIgPSBhY3RpdmVSdW4oKTsgaWYgKGFyKSByZXR1cm4gcGljayhhciwgJ3Rl
c3RJZCcsICd0ZXN0JykgPT09IHQuaWQgPyAnJyA6ICfXkdeT15nXp9eUINeQ15fXqNeqINeo16bX
lCDXoteb16nXmdeVLic7CiAgY29uc3QgcnggPSBib2FyZEJ5KCdyeCcpOyBjb25zdCBzdCA9IFMu
c3RhdGUgfHwge307CiAgaWYgKCFTLnN0YXRlKSByZXR1cm4gJ9eQ15nXnyDXl9eZ15HXldeoINec
16rXldeb16DXlC4nOwogIGlmICghcngpIHJldHVybiAn15TXk9eV16DXktecINec15Ag157Xl9eV
15HXqC4g15fXkdeoINeQ15XXqteVINeRLVVTQiAo15zXqdeV16DXmdeqICLXnNeV15fXldeqINeV
16bXqNeZ15HXlCIpLic7CiAgY29uc3QgZncgPSByeC5mdyB8fCAocnguc3RhICYmIHJ4LnN0YS5m
dyk7IGlmIChzdC5md0V4cGVjdGVkICYmIGZ3ICYmIGZ3ICE9PSBzdC5md0V4cGVjdGVkKSByZXR1
cm4gJ9eS16jXodeqINeU16rXldeb16DXlCDXkdeT15XXoNeS15wg15nXqdeg15QuINem16jXldeR
INeQ15XXqteVINee15fXk9epLic7CiAgY29uc3QgbW9kZSA9IHQubW9kZSB8fCAncmFkaW8nOyBj
b25zdCB0eCA9IGJvYXJkQnkoJ3R4Jyk7CiAgaWYgKHQuaWQgIT09ICd4MDAtY2FibGUtY2hlY2sn
ICYmIChtb2RlID09PSAndXNiJyB8fCAobW9kZSA9PT0gJ3Bvd2VyJyAmJiBjYWJsZSgpID09PSAn
Y3V0JykpICYmICF0eCkgcmV0dXJuICfXlNee15nXp9eo15XXpNeV158g15zXkCDXoNeo15DXlCDX
kS1VU0IuINeU15PXnNenINeQ16og15TXodek16cg15XXkdeT15XXpyDXqdeU15vXkdecINee15fX
ldeR16guJzsKICBpZiAobW9kZSA9PT0gJ3JhZGlvJyAmJiAhKHQucHJlcCB8fCBbXSkuc29tZSgo
YykgPT4gYy53YWl0ID09PSAnbWljX2xpbmsnKSAmJiAhKHJ4LnN0YSAmJiByeC5zdGEucGVlciA9
PT0gJ2Nvbm5lY3RlZCcpKSByZXR1cm4gJ9eU157Xmden16jXldek15XXnyDXnNeQINee15fXldeR
16gg15zXk9eV16DXktecINeR16jXk9eZ15UuJzsKICByZXR1cm4gJyc7Cn0KZnVuY3Rpb24gc3Rl
cFZhbHVlVGV4dCh0LCBnKSB7CiAgaWYgKGcudmFsdWUgPT09IHVuZGVmaW5lZCB8fCBnLnZhbHVl
ID09PSBudWxsIHx8IGcudmFsdWUgPT09ICcnKSByZXR1cm4gJyc7CiAgY29uc3QgayA9IHQuc3dl
ZXAgJiYgdC5zd2VlcC5rZXk7IHJldHVybiBrID8gY2ZnVmFsKGssIGcudmFsdWUpIDogU3RyaW5n
KGcudmFsdWUpICsgKHQubWFudWFsX3N3ZWVwICYmIE1BTlVBTFt0Lm1hbnVhbF9zd2VlcC5maWVs
ZF0gJiYgTUFOVUFMW3QubWFudWFsX3N3ZWVwLmZpZWxkXVsxXSAhPT0gJ9eY16fXodeYJyA/ICcg
JyArIE1BTlVBTFt0Lm1hbnVhbF9zd2VlcC5maWVsZF1bMV0gOiAnJyk7Cn0KZnVuY3Rpb24gZ3Vp
ZGVLZXkoYXIpIHsgY29uc3QgZyA9IGFyICYmIGFyLmd1aWRlOyByZXR1cm4gZyA/IEpTT04uc3Ry
aW5naWZ5KFtwaWNrKGFyLCAnaWQnLCAncnVuSWQnKSwgZy5jYXJkLCBnLmtpbmQsIGcud2FpdCwg
Zy50ZXh0LCBnLmVyciwgZy5zdGVwLCBnLnJvdW5kXSkgOiAnJzsgfQpjb25zdCBHID0geyBrZXk6
ICcnLCBwcmV2OiBudWxsLCBva1VudGlsOiAwLCBva1RleHQ6ICcnIH07CgpmdW5jdGlvbiByZW5k
ZXJEZXRhaWwoKSB7CiAgY29uc3QgdCA9IFMuYnlJZFtTLnNlbF07IGNvbnN0IGVsID0gJCgnZGV0
Jyk7CiAgaWYgKCF0KSB7IGVsLmlubmVySFRNTCA9ICc8ZGl2IGNsYXNzPSJlbXB0eSI+15HXl9eo
INeR15PXmden15Qg157XlNeo16nXmdee15QuPC9kaXY+JzsgcmV0dXJuOyB9CiAgY29uc3QgYXIg
PSBhY3RpdmVSdW4oKTsgY29uc3QgcnVubmluZyA9IGFyICYmIHBpY2soYXIsICd0ZXN0SWQnLCAn
dGVzdCcpID09PSB0LmlkOwogIGNvbnN0IHJ1bnMgPSBydW5zRm9yKHQuaWQpOwogIGxldCBydW4g
PSBudWxsOwogIGlmIChydW5uaW5nKSBydW4gPSBydW5zLmZpbmQoKHIpID0+IFN0cmluZyhyLmlk
KSA9PT0gU3RyaW5nKHBpY2soYXIsICdpZCcsICdydW5JZCcpKSkgfHwgbnVsbDsKICBlbHNlIHsg
Y29uc3Qgd2FudCA9IFMuc2VsUnVuW3QuaWRdOyBydW4gPSBydW5zLmZpbmQoKHIpID0+IHIuaWQg
PT09IHdhbnQpIHx8IHJ1bnNbMF0gfHwgbnVsbDsgfQogIGxldCBoID0gJzxkaXYgY2xhc3M9Imdj
YXJkIiBpZD0iZ2NhcmQiPicgKyAocnVubmluZyA/IGd1aWRlSHRtbCh0LCBhcikgOiBiZWZvcmVI
dG1sKHQpKSArICc8L2Rpdj4nOwogIC8vIGJlbG93IHRoZSBjYXJkOiBwYXN0IHJ1bnMgKyBjb2xs
YXBzZWQgcmVzdWx0cyArIGRvbmUgbWFyawogIGggKz0gJzxkaXYgY2xhc3M9ImJlbG93IHJvdyBz
bSI+JzsKICBpZiAoIXJ1bm5pbmcgJiYgcnVucy5sZW5ndGgpIGggKz0gJzxzcGFuIGNsYXNzPSJt
dSI+16jXmdem15Q6PC9zcGFuPjxzZWxlY3QgaWQ9InJ1blNlbCI+JyArIHJ1bnMubWFwKChyKSA9
PiAnPG9wdGlvbiB2YWx1ZT0iJyArIGVzYyhyLmlkKSArICciJyArIChydW4gJiYgci5pZCA9PT0g
cnVuLmlkID8gJyBzZWxlY3RlZCcgOiAnJykgKyAnPicgKyBlc2MoZm10VGltZShyLnRpbWUpKSAr
IChyLmJvYXJkID8gJyDCtyAnICsgZXNjKHIuYm9hcmQpIDogJycpICsgJyDCtyAnICsgci5zdGVw
cy5sZW5ndGggKyAnINem16LXk9eZ150nICsgKHIuc3RhdHVzICYmIHIuc3RhdHVzICE9PSAnZG9u
ZScgPyAnIMK3ICcgKyBlc2MoU1RBVFVTX05BTUVbci5zdGF0dXNdIHx8IHIuc3RhdHVzKSA6ICcn
KSArICc8L29wdGlvbj4nKS5qb2luKCcnKSArICc8L3NlbGVjdD4nOwogIGggKz0gJzxzcGFuIHN0
eWxlPSJmbGV4OjEiPjwvc3Bhbj48bGFiZWwgY2xhc3M9InJvdyI+PGlucHV0IHR5cGU9ImNoZWNr
Ym94IiBpZD0iY0RvbmUiJyArIChTLmRvbmVbdC5pZF0gPyAnIGNoZWNrZWQnIDogJycpICsgJz4g
16HXntefINeb15HXldem16I8L2xhYmVsPjwvZGl2Pic7CiAgaWYgKHJ1bikgewogICAgY29uc3Qg
b3BlbiA9IFMucmVzT3Blblt0LmlkXSA/ICcgb3BlbicgOiAnJzsKICAgIGggKz0gJzxkZXRhaWxz
IGNsYXNzPSJyZXMiIGlkPSJyZXNEZXQiJyArIG9wZW4gKyAnPjxzdW1tYXJ5Pteq15XXpteQ15XX
qiDXlNeR15PXmden15QgPHNwYW4gY2xhc3M9Im51bSI+KCcgKyBydW4uc3RlcHMubGVuZ3RoICsg
Jyk8L3NwYW4+PC9zdW1tYXJ5Pic7CiAgICBoICs9IHJ1bi5zdGVwcy5sZW5ndGggPyBzdGVwVGFi
bGUodCwgcnVuKSA6ICc8ZGl2IGNsYXNzPSJlbXB0eSI+16LXldeTINeQ15nXnyDXptei15PXmded
LjwvZGl2Pic7CiAgICBoICs9ICc8ZGl2IHN0eWxlPSJtYXJnaW4tdG9wOjEwcHgiPjxkaXYgY2xh
c3M9Im11IHNtIj7XlNei16jXldeqINec16jXmdem15Q8L2Rpdj48dGV4dGFyZWEgaWQ9InJ1bk5v
dGVzIiByb3dzPSIyIiBzdHlsZT0id2lkdGg6MTAwJSI+JyArIGVzYyhydW4ubm90ZXMpICsgJzwv
dGV4dGFyZWE+PC9kaXY+PC9kZXRhaWxzPic7CiAgfQogIGVsLmlubmVySFRNTCA9IGg7CiAgd2ly
ZUd1aWRlKHQsIGFyLCBydW5uaW5nKTsKICBjb25zdCBycyA9ICQoJ3J1blNlbCcpOyBpZiAocnMp
IHJzLm9uY2hhbmdlID0gKCkgPT4geyBTLnNlbFJ1blt0LmlkXSA9IHJzLnZhbHVlOyByZW5kZXJE
ZXRhaWwoKTsgfTsKICBjb25zdCByZCA9ICQoJ3Jlc0RldCcpOyBpZiAocmQpIHJkLm9udG9nZ2xl
ID0gKCkgPT4geyBTLnJlc09wZW5bdC5pZF0gPSByZC5vcGVuOyB9OwogICQoJ2NEb25lJykub25j
aGFuZ2UgPSBhc3luYyAoZSkgPT4geyBjb25zdCB2ID0gZS50YXJnZXQuY2hlY2tlZDsgY29uc3Qg
ciA9IGF3YWl0IHNhZmUoYXBpLmRvbmUodC5pZCwgdiksICfXodeZ157XldefJyk7IGlmIChyKSB7
IFMuZG9uZVt0LmlkXSA9IHY7IHJlbmRlclRyZWUoKTsgfSBlbHNlIGUudGFyZ2V0LmNoZWNrZWQg
PSAhdjsgfTsKICBjb25zdCBybiA9ICQoJ3J1bk5vdGVzJyk7IGlmIChybikgcm4ub25jaGFuZ2Ug
PSBhc3luYyAoKSA9PiB7IGNvbnN0IHIgPSBhd2FpdCBzYWZlKGFwaS5zdGVwKHJ1bi5pZCwgMCwg
eyBub3Rlczogcm4udmFsdWUgfSksICfXqdee15nXqNeqINeU16LXqNeV16onKTsgaWYgKHIpIHsg
cnVuLm5vdGVzID0gcm4udmFsdWU7IHRvYXN0KCfXlNeU16LXqNeV16og16DXqdee16jXlScpOyB9
IH07CiAgd2lyZVN0ZXBUYWJsZShlbCwgdCwgcnVuKTsKfQpmdW5jdGlvbiBiZWZvcmVIdG1sKHQp
IHsKICBsZXQgaCA9ICc8ZGl2IGNsYXNzPSJnaGVhZCI+PGgxPicgKyBiaWRpKHQudGl0bGUpICsg
JzwvaDE+PHNwYW4gY2xhc3M9Im11IHhzIGx0ciI+JyArIGVzYyh0LmlkKSArICc8L3NwYW4+PC9k
aXY+JzsKICBoICs9ICc8ZGl2IGNsYXNzPSJ3aHkiIHN0eWxlPSJmb250LXNpemU6MTRweCI+JyAr
IGd0ZXh0KHQud2h5KSArICc8L2Rpdj4nOwogIGggKz0gJzxkbCBjbGFzcz0iZ3NlYyI+JzsKICBp
ZiAodC5uZWVkc19nZWFyKSBoICs9ICc8ZHQ+15PXldeo16kg16bXmdeV15M8L2R0PjxkZCBjbGFz
cz0id2FybiI+JyArIGJpZGkodC5uZWVkc19nZWFyKSArICcgKNei15XXkyDXkNeZ158g15zXmi4g
15DXpNep16gg15zXk9ec15Ig16LXnCDXlNeR15PXmden15Qg15TXlteVKTwvZGQ+JzsKICBpZiAo
dC5nZWFyICYmIHQuZ2Vhci5sZW5ndGgpIGggKz0gJzxkdD7XotecINeU16nXldec15fXnzwvZHQ+
PGRkIGNsYXNzPSJnZWFyIj4nICsgdC5nZWFyLm1hcCgoZykgPT4gJzxzcGFuPicgKyBiaWRpKGcp
ICsgJzwvc3Bhbj4nKS5qb2luKCcnKSArICc8L2RkPic7CiAgaWYgKHQubW9kZSkgaCArPSAnPGR0
PteQ15nXpNeUICcgKyBiZENoaXAoJ3R4JykgKyAnPC9kdD48ZGQ+JyArIGVzYyhNT0RFX05BTUVb
dC5tb2RlXSB8fCB0Lm1vZGUpICsgKHQubW9kZSA9PT0gJ3Bvd2VyJyA/ICcgwrcg15vXkdecIDxi
PicgKyAoY2FibGUoKSA9PT0gJ2N1dCcgPyAn15fXqteV15onIDogJ9eo15LXmdecJykgKyAnPC9i
PicgOiAnJykgKyAnPC9kZD4nOwogIGNvbnN0IHBzID0gT2JqZWN0LmtleXModC5wYXJhbXMgfHwg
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
YWJsZWQnIDogJycpICsgJz7XlNeq15fXnDwvYnV0dG9uPicgKyAod2h5ID8gJzxzcGFuIGNsYXNz
PSJyZWFzb24iPicgKyBndGV4dCh3aHkpICsgJzwvc3Bhbj4nIDogJzxzcGFuIGNsYXNzPSJtdSBz
bSI+JyArICgodC5wcmVwIHx8IFtdKS5sZW5ndGggPyAn15TXkNek15zXmden16bXmdeUINeq15LX
mdeTINec15og157XlCDXnNei16nXldeqLCDXptei15Mg15DXl9eo15kg16bXoteTLicgOiAnJykg
KyAnPC9zcGFuPicpICsgJzwvZGl2Pic7CiAgcmV0dXJuIGg7Cn0KZnVuY3Rpb24gZ3VpZGVIdG1s
KHQsIGFyKSB7CiAgY29uc3QgZyA9IGFyLmd1aWRlIHx8IHt9OwogIGxldCBoID0gJzxkaXYgY2xh
c3M9ImdoZWFkIj48aDE+JyArIGJpZGkodC50aXRsZSkgKyAnPC9oMT48YnV0dG9uIGNsYXNzPSJz
dG9wYnRuIiBpZD0iYlN0b3AiPtei16bXldeoINeR15PXmden15Q8L2J1dHRvbj48L2Rpdj4nOwog
IGNvbnN0IHBhcnRzID0gW107CiAgaWYgKGlzTnVtKGcuc3RlcCkgJiYgZy5zdGVwID4gMCkgcGFy
dHMucHVzaCgn16bXoteTIDxiZGkgY2xhc3M9Im51bSI+JyArIGcuc3RlcCArICc8L2JkaT4g157X
qteV15ogPGJkaSBjbGFzcz0ibnVtIj4nICsgKGcuc3RlcHMgfHwgJz8nKSArICc8L2JkaT4nKTsK
ICBlbHNlIHBhcnRzLnB1c2goJ9eU15vXoNeUJyk7CiAgaWYgKGlzTnVtKGcucm91bmRzKSAmJiBn
LnJvdW5kcyA+IDEpIHBhcnRzLnB1c2goJ9eh15HXkSA8YmRpIGNsYXNzPSJudW0iPicgKyAoZy5y
b3VuZCB8fCAxKSArICc8L2JkaT4g157XqteV15ogPGJkaSBjbGFzcz0ibnVtIj4nICsgZy5yb3Vu
ZHMgKyAnPC9iZGk+Jyk7CiAgY29uc3QgdnQgPSBzdGVwVmFsdWVUZXh0KHQsIGcpOyBpZiAodnQg
JiYgZy5zdGVwID4gMCkgcGFydHMucHVzaCgn16LXqNeaIDxiZGkgY2xhc3M9Im51bSI+JyArIGVz
Yyh2dCkgKyAnPC9iZGk+Jyk7CiAgaCArPSAnPGRpdiBjbGFzcz0iZ3Byb2ciPicgKyBwYXJ0cy5q
b2luKCc8c3BhbiBjbGFzcz0ic2VwIj7Ctzwvc3Bhbj4nKSArICc8L2Rpdj4nOwogIGNvbnN0IHBj
dCA9IGlzTnVtKGcuY2FyZCkgJiYgaXNOdW0oZy5vZikgJiYgZy5vZiA+IDAgPyBNYXRoLm1pbigx
MDAsIDEwMCAqIChnLmNhcmQgLSAxKSAvIGcub2YpIDogMDsKICBoICs9ICc8ZGl2IGNsYXNzPSJn
YmFyIj48aSBzdHlsZT0id2lkdGg6JyArIHBjdC50b0ZpeGVkKDApICsgJyUiPjwvaT48L2Rpdj4n
OwogIGlmICghYXIuZ3VpZGUpIHsgLy8gaG9zdCB3aXRob3V0IGd1aWRlICh2MC4xKSBvciBiZXR3
ZWVuIGNhcmRzCiAgICBoICs9ICc8ZGl2IGNsYXNzPSJnd2FpdCI+PHNwYW4gY2xhc3M9InNwaW4i
Pjwvc3Bhbj4nICsgZXNjKFBIQVNFX05BTUVbYXIucGhhc2VdIHx8ICfXoteV15HXk+KApicpICsg
JzwvZGl2Pic7CiAgICByZXR1cm4gaDsKICB9CiAgaWYgKEcub2tVbnRpbCA+IERhdGUubm93KCkp
IHsgLy8g4pyTIGZvciB0aGUgYXV0byB3YWl0IHRoYXQganVzdCBoYXBwZW5lZAogICAgaCArPSAn
PGRpdiBjbGFzcz0iZ3RleHQgc20iIHN0eWxlPSJvcGFjaXR5Oi42Ij4nICsgZ3RleHQoRy5va1By
ZXZUZXh0LCBnLnZhbHVlKSArICc8L2Rpdj48ZGl2IGNsYXNzPSJnd2FpdCI+PHNwYW4gY2xhc3M9
Im9rbWFyayI+4pyTPC9zcGFuPjxzcGFuPicgKyBlc2MoRy5va1RleHQpICsgJzwvc3Bhbj48L2Rp
dj4nOwogICAgcmV0dXJuIGg7CiAgfQogIGNvbnN0IGJpZyA9IChnLmtpbmQgPT09ICdpbnB1dCcg
fHwgZy5raW5kID09PSAnZXJyb3InKSA/ICcgc20nIDogJyc7CiAgaWYgKGcua2luZCA9PT0gJ2Vy
cm9yJykgaCArPSAnPGRpdiBjbGFzcz0iZ2VyciI+JyArIGd0ZXh0KGcuZXJyIHx8ICfXntep15TX
lSDXlNep16rXkdepJykgKyAnPC9kaXY+JzsKICBjb25zdCBvbmx5UmF0aW5nID0gZy5raW5kID09
PSAnaW5wdXQnICYmIChnLmZpZWxkcyB8fCBbXSkuaW5jbHVkZXMoJ3JhdGluZycpICYmIChnLmZp
ZWxkcyB8fCBbXSkuZXZlcnkoKHgpID0+IHggPT09ICdyYXRpbmcnIHx8IHggPT09ICdub3Rlcycp
OwogIGggKz0gJzxkaXYgY2xhc3M9Imd0ZXh0JyArIGJpZyArICciPicgKyAob25seVJhdGluZyA/
ICfXlNeQ15bXnyDXnNeU16fXnNeY15Qg15XXqtefINem15nXldefINep157Xmdei15Qg154tMSAo
15LXqNeV16IpINei15MgNSAo157XpteV15nXnykuJyA6IGd0ZXh0KGcudGV4dCwgZy52YWx1ZSkp
ICsgJzwvZGl2Pic7CiAgaWYgKGcua2luZCA9PT0gJ25leHQnKSBoICs9ICc8ZGl2IGNsYXNzPSJn
YWN0Ij48YnV0dG9uIGNsYXNzPSJwcmkgZ2JpZyIgaWQ9ImdOZXh0Ij7XlNeR15A8L2J1dHRvbj48
L2Rpdj4nOwogIGVsc2UgaWYgKGcua2luZCA9PT0gJ2F1dG8nKSB7CiAgICBpZiAoZy5tZXQpIGgg
Kz0gJzxkaXYgY2xhc3M9Imd3YWl0Ij48c3BhbiBjbGFzcz0ib2ttYXJrIj7inJM8L3NwYW4+PHNw
YW4+JyArIGVzYyhXQUlUX0RPTkVbZy53YWl0XSB8fCAn15HXldem16InKSArICc8L3NwYW4+PC9k
aXY+JzsKICAgIGVsc2UgaCArPSAnPGRpdiBjbGFzcz0iZ3dhaXQiPjxzcGFuIGNsYXNzPSJzcGlu
Ij48L3NwYW4+PHNwYW4+JyArIGVzYyhXQUlUX05BTUVbZy53YWl0XSB8fCAn157Xnteq15nXn+KA
picpICsgJzwvc3Bhbj48L2Rpdj4nICsgKFMuc3RhdGUgJiYgUy5zdGF0ZS5kZW1vICYmIGcud2Fp
dCAhPT0gJ2NvbmZpZycgPyAnPGRpdiBjbGFzcz0ibXUgc20iIHN0eWxlPSJtYXJnaW4tdG9wOjEw
cHgiPteR15TXk9eS157XlDog15TXqdeq157XqSDXkdeb16TXqteV16jXmSDXlNeh15nXnteV15zX
pteZ15Qg15HXpNehINeU16LXnNeZ15XXny48L2Rpdj4nIDogJycpOwogIH0gZWxzZSBpZiAoZy5r
aW5kID09PSAnY291bnRkb3duJykgewogICAgaCArPSAnPGRpdiBjbGFzcz0iY2QiIGlkPSJnQ2Qi
PicgKyAoaXNOdW0oZy5zZWNzTGVmdCkgPyBNYXRoLmNlaWwoZy5zZWNzTGVmdCkgOiAn4oCmJykg
KyAnPHNtYWxsPtep16DXmdeV16o8L3NtYWxsPjwvZGl2Pic7CiAgfSBlbHNlIGlmIChnLmtpbmQg
PT09ICdpbnB1dCcpIHsKICAgIC8vIHdoYXQgdGhpcyBzdGVwIGp1c3QgbWVhc3VyZWQgKyBpdHMg
cmVjb3JkaW5nLCBzbyB0aGUgb3duZXIgY2FuIGxpc3RlbiBiZWZvcmUgZ2l2aW5nIHRoZSAxLTUg
c2NvcmUKICAgIGNvbnN0IHJ1biA9IFMucnVucy5maW5kKChyKSA9PiBTdHJpbmcoci5pZCkgPT09
IFN0cmluZyhwaWNrKGFyLCAnaWQnLCAncnVuSWQnKSkpOwogICAgY29uc3QgbHMgPSBydW4gJiYg
cnVuLnN0ZXBzLmxlbmd0aCA/IHJ1bi5zdGVwc1tydW4uc3RlcHMubGVuZ3RoIC0gMV0gOiBudWxs
OwogICAgaWYgKGxzKSB7CiAgICAgIGNvbnN0IG12ID0gKHQubWV0cmljcyB8fCBbXSkuZmlsdGVy
KChtKSA9PiBtICE9PSAnZnInICYmIG1ldHJpY1ZhbChscy5tZXRyaWNzLCBtKSAhPT0gdW5kZWZp
bmVkICYmIG1ldHJpY1ZhbChscy5tZXRyaWNzLCBtKSAhPT0gbnVsbCkuc2xpY2UoMCwgNSkKICAg
ICAgICAubWFwKChtKSA9PiBlc2MoKE1FVFJJQ1NbbV0gfHwgW21dKVswXSkgKyAnIDxiZGkgY2xh
c3M9Im51bSI+JyArIGZtdE51bShtZXRyaWNWYWwobHMubWV0cmljcywgbSksIG0pICsgJyAnICsg
ZXNjKChNRVRSSUNTW21dIHx8IFtdKVsxXSB8fCAnJykgKyAnPC9iZGk+Jyk7CiAgICAgIGlmICht
di5sZW5ndGggfHwgbHMud2F2KSBoICs9ICc8ZGl2IGNsYXNzPSJyb3cgc20iIHN0eWxlPSJnYXA6
MTRweDttYXJnaW46NnB4IDAgMTBweDtmbGV4LXdyYXA6d3JhcCI+JyArIChscy53YXYgPyAnPGJ1
dHRvbiBpZD0iZ1BsYXkiIGRhdGEtd2F2PSInICsgZXNjKGxzLndhdikgKyAnIiBzdHlsZT0icGFk
ZGluZzo2cHggMTRweCI+4pa2INeg15LXnyDXkNeqINeU15TXp9ec15jXlDwvYnV0dG9uPicgOiAn
JykgKyBtdi5tYXAoKHgpID0+ICc8c3BhbiBjbGFzcz0ibXUiPicgKyB4ICsgJzwvc3Bhbj4nKS5q
b2luKCcnKSArICc8L2Rpdj4nOwogICAgfQogICAgaCArPSAnPGRpdiBjbGFzcz0iZ2Zvcm0iPicg
KyAoZy5maWVsZHMgfHwgW10pLm1hcCgoZikgPT4geyBjb25zdCBtID0gTUFOVUFMW2ZdIHx8IFtm
LCAnJ107IGNvbnN0IHR4dCA9IG1bMV0gPT09ICfXmNen16HXmCc7CiAgICAgIHJldHVybiAnPGxh
YmVsPjxzcGFuPicgKyBlc2MobVswXSkgKyAodHh0ID8gJycgOiAnIDxzcGFuIGNsYXNzPSJ1biI+
KDxiZGk+JyArIGVzYyhtWzFdKSArICc8L2JkaT4pPC9zcGFuPicpICsgJzwvc3Bhbj48aW5wdXQg
ZGF0YS1nZj0iJyArIGVzYyhmKSArICciJyArIChscyAmJiBscy5maWVsZHNbZl0gIT09IHVuZGVm
aW5lZCAmJiBscy5maWVsZHNbZl0gIT09IG51bGwgJiYgbHMuZmllbGRzW2ZdICE9PSAnJyA/ICcg
dmFsdWU9IicgKyBlc2MobHMuZmllbGRzW2ZdKSArICciJyA6ICcnKSArICh0eHQgPyAnIHN0eWxl
PSJkaXJlY3Rpb246cnRsO3RleHQtYWxpZ246cmlnaHQiJyA6ICcgaW5wdXRtb2RlPSJkZWNpbWFs
IicpICsgJz48L2xhYmVsPic7IH0pLmpvaW4oJycpICsgJzwvZGl2Pic7CiAgICBoICs9ICc8ZGl2
IGNsYXNzPSJnYWN0Ij48YnV0dG9uIGNsYXNzPSJwcmkgZ2JpZyIgaWQ9ImdTYXZlIj7Xqdee15XX
qCDXldeU157XqdeaPC9idXR0b24+PHNwYW4gY2xhc3M9Im11IHNtIiBpZD0iZ0Zvcm1FcnIiPjwv
c3Bhbj48L2Rpdj4nOwogIH0gZWxzZSBpZiAoZy5raW5kID09PSAnZXJyb3InKSB7CiAgICBoICs9
ICc8ZGl2IGNsYXNzPSJnYWN0Ij48YnV0dG9uIGNsYXNzPSJwcmkgZ2JpZyIgaWQ9ImdSZXRyeSI+
16DXodeUINep15XXkTwvYnV0dG9uPjxidXR0b24gaWQ9ImdTa2lwIiBzdHlsZT0icGFkZGluZzo5
cHggMThweCI+15PXnNeSINei15wg15TXptei15M8L2J1dHRvbj4nICsKICAgICAgKHQuaWQgPT09
ICd4MDAtY2FibGUtY2hlY2snICYmIGNhYmxlKCkgPT09ICdjdXQnID8gJzxidXR0b24gaWQ9ImdS
ZWd1bGFyIiBzdHlsZT0icGFkZGluZzo5cHggMThweCI+16LXkdeV16gg15zXm9eR15wg16jXkteZ
15w8L2J1dHRvbj4nIDogJycpICsgJzwvZGl2Pic7CiAgfSBlbHNlIGggKz0gJzxkaXYgY2xhc3M9
Imd3YWl0Ij48c3BhbiBjbGFzcz0ic3BpbiI+PC9zcGFuPtee157XqteZ15/igKY8L2Rpdj4nOwog
IHJldHVybiBoOwp9CmZ1bmN0aW9uIHdpcmVHdWlkZSh0LCBhciwgcnVubmluZykgewogIGNvbnN0
IGJSID0gJCgnYlJ1bicpOyBpZiAoYlIpIGJSLm9uY2xpY2sgPSBhc3luYyAoKSA9PiB7IGJSLmRp
c2FibGVkID0gdHJ1ZTsgY29uc3QgciA9IGF3YWl0IHNhZmUoYXBpLnJ1bih0LmlkKSwgJ9eU15TX
qNem15QnKTsgaWYgKCFyKSBiUi5kaXNhYmxlZCA9IGZhbHNlOyBwb2xsKCk7IH07CiAgY29uc3Qg
YlMgPSAkKCdiU3RvcCcpOyBpZiAoYlMpIGJTLm9uY2xpY2sgPSBhc3luYyAoKSA9PiB7IGlmICgh
YXdhaXQgYXNrKCfXnNei16bXldeoINeQ16og15TXkdeT15nXp9eUPyDXnteUINep15vXkdeoINeg
157Xk9eTINeg16nXnteoLicsICfXotem15XXqCcsICfXlNee16nXmiDXkdeR15PXmden15QnLCB0
cnVlKSkgcmV0dXJuOyBjb25zdCByID0gYXdhaXQgc2FmZShhcGkuc3RvcCgpLCAn15TXotem15nX
qNeUJyk7IGlmIChyKSB0b2FzdCgn15TXkdeT15nXp9eUINeg16LXpteo15QnKTsgcG9sbCgpOyB9
OwogIGNvbnN0IG9uZSA9IChpZCwgZm4sIHdoYXQpID0+IHsgY29uc3QgYiA9ICQoaWQpOyBpZiAo
YikgYi5vbmNsaWNrID0gYXN5bmMgKCkgPT4geyBkb2N1bWVudC5xdWVyeVNlbGVjdG9yQWxsKCcj
Z2NhcmQgYnV0dG9uJykuZm9yRWFjaCgoeCkgPT4geC5kaXNhYmxlZCA9IHRydWUpOyBjb25zdCBy
ID0gYXdhaXQgc2FmZShmbigpLCB3aGF0KTsgaWYgKCFyKSBkb2N1bWVudC5xdWVyeVNlbGVjdG9y
QWxsKCcjZ2NhcmQgYnV0dG9uJykuZm9yRWFjaCgoeCkgPT4geC5kaXNhYmxlZCA9IGZhbHNlKTsg
cG9sbCgpOyB9OyB9OwogIG9uZSgnZ05leHQnLCAoKSA9PiBhcGkubmV4dCgpLCAn15TXntei15HX
qCcpOwogIG9uZSgnZ1JldHJ5JywgKCkgPT4gYXBpLnJldHJ5KCksICfXoNeh15Qg16nXldeRJyk7
CiAgb25lKCdnU2tpcCcsICgpID0+IGFwaS5za2lwKCksICfXlNeT15nXnNeV15InKTsKICBjb25z
dCBnciA9ICQoJ2dSZWd1bGFyJyk7IGlmIChncikgZ3Iub25jbGljayA9IGFzeW5jICgpID0+IHsg
Y29uc3QgciA9IGF3YWl0IHNhZmUoYXBpLnNldFNldHRpbmdzKHsgY2FibGU6ICdyZWd1bGFyJyB9
KSwgJ9ep15nXoNeV15kg15TXm9eR15wnKTsgaWYgKCFyKSByZXR1cm47IFMuc2V0dGluZ3MgPSB7
IC4uLihTLnNldHRpbmdzIHx8IHt9KSwgY2FibGU6ICdyZWd1bGFyJyB9OyBhd2FpdCBzYWZlKGFw
aS5zdG9wKCksICfXlNei16bXmdeo15QnKTsgdG9hc3QoJ9ei15HXqNeqINec15vXkdecINeo15LX
mdecLiDXlNeQ16TXnNeZ16fXpteZ15Qg16rXkteZ15Mg157XqteZINec15fXkdeoINeV15zXoNeq
16cuJyk7IHBvbGwoKTsgfTsKICBjb25zdCBncCA9ICQoJ2dQbGF5Jyk7IGlmIChncCkgZ3Aub25j
bGljayA9ICgpID0+IHsgY29uc3QgdyA9IGdwLmRhdGFzZXQud2F2OyBjb25zdCBwID0gJCgncGxh
eWVyJyk7IHAuc3JjID0gYXBpLndhdlVybCh3LmluZGV4T2YoJy8nKSA8IDAgPyBwaWNrKGFyLCAn
aWQnLCAncnVuSWQnKSArICcvJyArIHcgOiB3KTsgcC5wbGF5KCkuY2F0Y2goKGUpID0+IHRvYXN0
KCfXlNeg15LXmdeg15Qg16DXm9ep15zXlDogJyArIGUubWVzc2FnZSwgdHJ1ZSkpOyB9OwogIGNv
bnN0IGdzID0gJCgnZ1NhdmUnKTsgaWYgKGdzKSB7CiAgICBjb25zdCBpbnB1dHMgPSBbLi4uZG9j
dW1lbnQucXVlcnlTZWxlY3RvckFsbCgnW2RhdGEtZ2ZdJyldOwogICAgaWYgKGlucHV0c1swXSkg
aW5wdXRzWzBdLmZvY3VzKCk7CiAgICBpbnB1dHMuZm9yRWFjaCgoaSwgaykgPT4gaS5vbmtleWRv
d24gPSAoZSkgPT4geyBpZiAoZS5rZXkgPT09ICdFbnRlcicpIHsgaWYgKGlucHV0c1trICsgMV0p
IGlucHV0c1trICsgMV0uZm9jdXMoKTsgZWxzZSBncy5jbGljaygpOyB9IH0pOwogICAgZ3Mub25j
bGljayA9IGFzeW5jICgpID0+IHsKICAgICAgY29uc3QgZiA9IHt9OyBsZXQgYmFkID0gJyc7CiAg
ICAgIGZvciAoY29uc3QgaSBvZiBpbnB1dHMpIHsgbGV0IHYgPSBpLnZhbHVlLnRyaW0oKS5yZXBs
YWNlKCcsJywgJy4nKTsgY29uc3QgdHh0ID0gKE1BTlVBTFtpLmRhdGFzZXQuZ2ZdIHx8IFtdKVsx
XSA9PT0gJ9eY16fXodeYJzsKICAgICAgICBpZiAodiA9PT0gJycpIHsgYmFkID0gJ9ee15zXkCDX
kNeqICcgKyAoTUFOVUFMW2kuZGF0YXNldC5nZl0gfHwgW2kuZGF0YXNldC5nZl0pWzBdOyBpLmZv
Y3VzKCk7IGJyZWFrOyB9CiAgICAgICAgaWYgKCF0eHQpIHsgaWYgKCFpc0Zpbml0ZShOdW1iZXIo
dikpKSB7IGJhZCA9IChNQU5VQUxbaS5kYXRhc2V0LmdmXSB8fCBbaS5kYXRhc2V0LmdmXSlbMF0g
KyAnOiDXpteo15nXmiDXnteh16TXqCc7IGkuZm9jdXMoKTsgYnJlYWs7IH0gdiA9IE51bWJlcih2
KTsgfQogICAgICAgIGlmIChpLmRhdGFzZXQuZ2YgPT09ICdyYXRpbmcnICYmICEodiA+PSAxICYm
IHYgPD0gNSkpIHsgYmFkID0gJ9em15nXldefINep157Xmdei15Q6INee16HXpNeoINeeLTEg16LX
kyA1JzsgaS5mb2N1cygpOyBicmVhazsgfQogICAgICAgIGZbaS5kYXRhc2V0LmdmXSA9IHY7IH0K
ICAgICAgaWYgKGJhZCkgeyAkKCdnRm9ybUVycicpLnRleHRDb250ZW50ID0gYmFkOyAkKCdnRm9y
bUVycicpLmNsYXNzTmFtZSA9ICdyZWFzb24nOyByZXR1cm47IH0KICAgICAgZ3MuZGlzYWJsZWQg
PSB0cnVlOyBjb25zdCByID0gYXdhaXQgc2FmZShhcGkubmV4dChmKSwgJ9eU16nXnteZ16jXlCcp
OyBpZiAoIXIpIGdzLmRpc2FibGVkID0gZmFsc2U7IGVsc2UgdG9hc3QoJ9eg16nXnteoJyk7IHBv
bGwoKTsKICAgIH07CiAgfQp9CmZ1bmN0aW9uIHVwZGF0ZUNvdW50ZG93bihhcikgewogIGNvbnN0
IGVsID0gJCgnZ0NkJyk7IGNvbnN0IGcgPSBhciAmJiBhci5ndWlkZTsgaWYgKCFlbCB8fCAhZyB8
fCAhaXNOdW0oZy5zZWNzTGVmdCkpIHJldHVybjsKICBlbC5pbm5lckhUTUwgPSBNYXRoLmNlaWwo
Zy5zZWNzTGVmdCkgKyAnPHNtYWxsPtep16DXmdeV16o8L3NtYWxsPic7CiAgY29uc3QgYmFyID0g
ZG9jdW1lbnQucXVlcnlTZWxlY3RvcignI2djYXJkIC5nYmFyPmknKTsgaWYgKGJhciAmJiBpc051
bShnLmNhcmQpICYmIGcub2YpIGJhci5zdHlsZS53aWR0aCA9IE1hdGgubWluKDEwMCwgMTAwICog
KGcuY2FyZCAtIDEpIC8gZy5vZikudG9GaXhlZCgwKSArICclJzsKfQpmdW5jdGlvbiBzdGVwVGFi
bGUodCwgcnVuKSB7CiAgY29uc3QgYXIgPSBhY3RpdmVSdW4oKTsgY29uc3QgY3VyU3RlcCA9IGFy
ICYmIHBpY2soYXIsICdzdGVwJywgJ2N1cicpOwogIGNvbnN0IHNrID0gc3RlcENvbEtleSh0LCBy
dW4pOwogIGNvbnN0IG1zID0gdC5tYW51YWxfc3dlZXA7CiAgY29uc3QgbWFudWFsID0gKHQubWFu
dWFsIHx8IFtdKS5maWx0ZXIoKG0pID0+IG0gIT09ICdyYXRpbmcnICYmIG0gIT09ICdub3Rlcycp
OwogIGNvbnN0IGhhc1JhdGluZyA9ICh0Lm1hbnVhbCB8fCBbXSkuaW5jbHVkZXMoJ3JhdGluZycp
IHx8IHJ1bi5zdGVwcy5zb21lKChzKSA9PiBzLndhdik7IC8vIGxpc3RlbmluZyBzY29yZSBvbmx5
IHdoZXJlIHRoZXJlIGlzIHNvbWV0aGluZyB0byBoZWFyCiAgY29uc3QgaGFzTm90ZXMgPSAodC5t
YW51YWwgfHwgW10pLmluY2x1ZGVzKCdub3RlcycpIHx8ICEhbXM7CiAgbGV0IGggPSAnPHRhYmxl
IGNsYXNzPSJzdCI+PHRoZWFkPjx0cj48dGg+IzwvdGg+JzsKICBjb25zdCBoYXNSb3VuZCA9IHJ1
bi5zdGVwcy5zb21lKChzKSA9PiBpc051bShzLnJhdy5yb3VuZCkgJiYgcy5yYXcucm91bmQgPiAx
KTsKICBpZiAoaGFzUm91bmQpIGggKz0gJzx0aD7XodeR15E8L3RoPic7CiAgaWYgKHNrKSBoICs9
ICc8dGg+JyArIGVzYyhDRkdfTEFCRUxbc2tdIHx8IHNrKSArIChDRkdfVU5JVFtza10gPyAnPHNw
YW4gY2xhc3M9InUiPicgKyBDRkdfVU5JVFtza10gKyAnPC9zcGFuPicgOiAnJykgKyAnPC90aD4n
OwogIC8vIEhlYnJldyB1bml0IGxhYmVscyB3aW4gb3ZlciB0aGUgaG9zdCB1bml0cyBtYXAgKGhv
c3QgbWFwIG9ubHkgZm9yIG1ldHJpY3Mgd2UgZG8gbm90IGtub3cpCiAgZm9yIChjb25zdCBtIG9m
IHQubWV0cmljcykgaCArPSAnPHRoPicgKyBlc2MoKE1FVFJJQ1NbbV0gfHwgW21dKVswXSkgKyAn
PHNwYW4gY2xhc3M9InUiPjxiZGk+JyArIGVzYygoTUVUUklDU1ttXSB8fCBbXSlbMV0gfHwgUy51
bml0c1ttXSB8fCAnJykgKyAnPC9iZGk+PC9zcGFuPjwvdGg+JzsKICBmb3IgKGNvbnN0IG0gb2Yg
bWFudWFsKSBoICs9ICc8dGg+JyArIGVzYygoTUFOVUFMW21dIHx8IFttXSlbMF0pICsgJyDinI48
c3BhbiBjbGFzcz0idSI+PGJkaT4nICsgZXNjKChNQU5VQUxbbV0gfHwgWycnLCAnJ10pWzFdKSAr
ICc8L2JkaT48L3NwYW4+PC90aD4nOwogIGlmIChoYXNSYXRpbmcpIGggKz0gJzx0aD7Xqdee15nX
oteUPHNwYW4gY2xhc3M9InUiPjEtNTwvc3Bhbj48L3RoPic7CiAgaWYgKGhhc05vdGVzKSBoICs9
ICc8dGg+15TXoteo15XXqiDinI48L3RoPic7CiAgaCArPSAnPC90cj48L3RoZWFkPjx0Ym9keT4n
OwogIHJ1bi5zdGVwcy5mb3JFYWNoKChzLCBpZHgpID0+IHsKICAgIGNvbnN0IHdhcm4gPSBzLnJh
dy53YXJuIHx8ICcnOwogICAgaCArPSAnPHRyJyArIChjdXJTdGVwID09PSBzLmkgJiYgYXIgPyAn
IGNsYXNzPSJjdXIiJyA6ICcnKSArICcgZGF0YS1zdGVwPSInICsgZXNjKHMuaSkgKyAnIj48dGQg
Y2xhc3M9Im11IiBzdHlsZT0id2hpdGUtc3BhY2U6bm93cmFwIj4nICsgKGlkeCArIDEpICsKICAg
ICAgKHMuZXJyID8gJzxkaXYgY2xhc3M9InhzIGZsYmFkIiBzdHlsZT0id2hpdGUtc3BhY2U6bm9y
bWFsO21heC13aWR0aDoxODBweCI+JyArIGJpZGkocy5lcnIpICsgJzwvZGl2PicgOiAnJykgKyAo
d2FybiA/ICc8ZGl2IGNsYXNzPSJ4cyB3YXJuIiBzdHlsZT0id2hpdGUtc3BhY2U6bm9ybWFsO21h
eC13aWR0aDoxODBweCI+JyArIGJpZGkod2FybikgKyAnPC9kaXY+JyA6ICcnKSArICc8L3RkPic7
CiAgICBpZiAoaGFzUm91bmQpIGggKz0gJzx0ZCBjbGFzcz0ibiI+JyArIGVzYyhzLnJhdy5yb3Vu
ZCB8fCAxKSArICc8L3RkPic7CiAgICBpZiAoc2spIGggKz0gJzx0ZCBjbGFzcz0ibiI+JyArIGVz
YyhjZmdWYWwoc2ssIHMudmFsdWUgIT09IHVuZGVmaW5lZCAmJiBzLnZhbHVlICE9PSBudWxsID8g
cy52YWx1ZSA6IHMuY2ZnW3NrXSkpICsgJzwvdGQ+JzsKICAgIGZvciAoY29uc3QgbSBvZiB0Lm1l
dHJpY3MpIGggKz0gbSA9PT0gJ2ZyJyA/ICc8dGQ+JyArIGZtdEZyKG1ldHJpY1ZhbChzLm1ldHJp
Y3MsICdmcicpKSArICc8L3RkPicgOiAnPHRkIGNsYXNzPSJuIj4nICsgZm10TnVtKG1ldHJpY1Zh
bChzLm1ldHJpY3MsIG0pLCBtKSArICc8L3RkPic7CiAgICBmb3IgKGNvbnN0IG0gb2YgbWFudWFs
KSB7CiAgICAgIGxldCB2ID0gcy5maWVsZHNbbV07IGlmICh2ID09PSB1bmRlZmluZWQgfHwgdiA9
PT0gbnVsbCkgdiA9ICcnOwogICAgICBjb25zdCBkbCA9IG1zICYmIG1zLmZpZWxkID09PSBtID8g
JyBsaXN0PSJkbC0nICsgZXNjKG0pICsgJyIgcGxhY2Vob2xkZXI9IicgKyBlc2MobXMudmFsdWVz
W2lkeF0gIT09IHVuZGVmaW5lZCA/IG1zLnZhbHVlc1tpZHhdIDogJycpICsgJyInIDogJyc7CiAg
ICAgIGNvbnN0IHR4dCA9IG0gPT09ICdvYnN0YWNsZSc7CiAgICAgIGggKz0gJzx0ZD48aW5wdXQg
ZGF0YS1mPSInICsgbSArICciIHZhbHVlPSInICsgZXNjKHYpICsgJyInICsgKHR4dCA/ICcgY2xh
c3M9InciJyA6ICcgaW5wdXRtb2RlPSJkZWNpbWFsIiBjbGFzcz0ibnVtIicpICsgZGwgKyAnPjwv
dGQ+JzsKICAgIH0KICAgIGlmIChoYXNSYXRpbmcpIHsKICAgICAgY29uc3QgciA9IHMuZmllbGRz
LnJhdGluZzsKICAgICAgaCArPSAnPHRkIHN0eWxlPSJ3aGl0ZS1zcGFjZTpub3dyYXAiPicgKyAo
cy53YXYgPyAnPGJ1dHRvbiBjbGFzcz0ieHMiIGRhdGEtcGxheT0iJyArIGVzYyhzLndhdikgKyAn
IiB0aXRsZT0i16DXktefINeQ16og15TXlNen15zXmNeUINep15wg15TXptei15MiPuKWtiDXoNeS
1588L2J1dHRvbj4gJyA6ICcnKSArCiAgICAgICAgJzxzZWxlY3QgZGF0YS1mPSJyYXRpbmciPjxv
cHRpb24gdmFsdWU9IiI+PC9vcHRpb24+JyArIFsxLCAyLCAzLCA0LCA1XS5tYXAoKG4pID0+ICc8
b3B0aW9uJyArIChTdHJpbmcocikgPT09IFN0cmluZyhuKSA/ICcgc2VsZWN0ZWQnIDogJycpICsg
Jz4nICsgbiArICc8L29wdGlvbj4nKS5qb2luKCcnKSArICc8L3NlbGVjdD48L3RkPic7CiAgICB9
CiAgICBpZiAoaGFzTm90ZXMpIHsKICAgICAgbGV0IHYgPSBzLmZpZWxkcy5ub3RlczsgaWYgKHYg
PT0gbnVsbCkgdiA9ICcnOwogICAgICBjb25zdCBkbCA9IG1zICYmIG1zLmZpZWxkID09PSAnbm90
ZXMnID8gJyBsaXN0PSJkbC1ub3RlcyIgcGxhY2Vob2xkZXI9IicgKyBlc2MobXMudmFsdWVzW2lk
eF0gIT09IHVuZGVmaW5lZCA/IG1zLnZhbHVlc1tpZHhdIDogJycpICsgJyInIDogJyc7CiAgICAg
IGggKz0gJzx0ZD48aW5wdXQgY2xhc3M9InciIGRhdGEtZj0ibm90ZXMiIHZhbHVlPSInICsgZXNj
KHYpICsgJyInICsgZGwgKyAnPjwvdGQ+JzsKICAgIH0KICAgIGggKz0gJzwvdHI+JzsKICB9KTsK
ICBoICs9ICc8L3Rib2R5PjwvdGFibGU+JzsKICBpZiAobXMpIGggKz0gJzxkYXRhbGlzdCBpZD0i
ZGwtJyArIGVzYyhtcy5maWVsZCkgKyAnIj4nICsgbXMudmFsdWVzLm1hcCgodikgPT4gJzxvcHRp
b24gdmFsdWU9IicgKyBlc2ModikgKyAnIj4nKS5qb2luKCcnKSArICc8L2RhdGFsaXN0Pic7CiAg
cmV0dXJuIGg7Cn0KZnVuY3Rpb24gd2lyZVN0ZXBUYWJsZShlbCwgdCwgcnVuKSB7CiAgaWYgKCFy
dW4pIHJldHVybjsKICBlbC5xdWVyeVNlbGVjdG9yQWxsKCd0YWJsZS5zdCB0cltkYXRhLXN0ZXBd
JykuZm9yRWFjaCgodHIpID0+IHsKICAgIGNvbnN0IHN0ZXAgPSB0ci5kYXRhc2V0LnN0ZXA7IGNv
bnN0IHN0ZXBOID0gaXNGaW5pdGUoTnVtYmVyKHN0ZXApKSA/IE51bWJlcihzdGVwKSA6IHN0ZXA7
CiAgICB0ci5xdWVyeVNlbGVjdG9yQWxsKCdbZGF0YS1mXScpLmZvckVhY2goKGlucCkgPT4gewog
ICAgICBjb25zdCBzYXZlID0gYXN5bmMgKCkgPT4gewogICAgICAgIGNvbnN0IGYgPSBpbnAuZGF0
YXNldC5mOyBsZXQgdiA9IGlucC52YWx1ZS50cmltKCk7CiAgICAgICAgaWYgKGlucC5wbGFjZWhv
bGRlciAmJiB2ID09PSAnJyAmJiBkb2N1bWVudC5hY3RpdmVFbGVtZW50ICE9PSBpbnApIHJldHVy
bjsKICAgICAgICBpZiAodiAhPT0gJycgJiYgZiAhPT0gJ25vdGVzJyAmJiBmICE9PSAnb2JzdGFj
bGUnICYmIGlzRmluaXRlKE51bWJlcih2KSkpIHYgPSBOdW1iZXIodik7CiAgICAgICAgY29uc3Qg
cyA9IHJ1bi5zdGVwcy5maW5kKCh4KSA9PiBTdHJpbmcoeC5pKSA9PT0gU3RyaW5nKHN0ZXApKTsg
aWYgKHMpIHMuZmllbGRzW2ZdID0gdjsKICAgICAgICBjb25zdCBvayA9IGF3YWl0IHNhZmUoYXBp
LnN0ZXAocnVuLmlkLCBzdGVwTiwgeyBbZl06IHYgfSksICfXqdee15nXqNeUJyk7CiAgICAgICAg
aWYgKG9rKSB7IGlucC5zdHlsZS5ib3JkZXJDb2xvciA9ICd2YXIoLS1vayknOyBzZXRUaW1lb3V0
KCgpID0+IGlucC5zdHlsZS5ib3JkZXJDb2xvciA9ICcnLCA4MDApOyB9CiAgICAgIH07CiAgICAg
IGlucC5hZGRFdmVudExpc3RlbmVyKCdjaGFuZ2UnLCBzYXZlKTsKICAgICAgaWYgKGlucC50YWdO
YW1lID09PSAnSU5QVVQnICYmIGlucC5wbGFjZWhvbGRlcikgaW5wLmFkZEV2ZW50TGlzdGVuZXIo
J2RibGNsaWNrJywgKCkgPT4geyBpZiAoIWlucC52YWx1ZSkgeyBpbnAudmFsdWUgPSBpbnAucGxh
Y2Vob2xkZXI7IHNhdmUoKTsgfSB9KTsKICAgIH0pOwogICAgdHIucXVlcnlTZWxlY3RvckFsbCgn
W2RhdGEtcGxheV0nKS5mb3JFYWNoKChiKSA9PiBiLm9uY2xpY2sgPSAoKSA9PiB7IGNvbnN0IHAg
PSAkKCdwbGF5ZXInKTsgcC5zcmMgPSBhcGkud2F2VXJsKGIuZGF0YXNldC5wbGF5LmluZGV4T2Yo
Jy8nKSA8IDAgPyBydW4uaWQgKyAnLycgKyBiLmRhdGFzZXQucGxheSA6IGIuZGF0YXNldC5wbGF5
KTsgcC5wbGF5KCkuY2F0Y2goKGUpID0+IHRvYXN0KCfXlNeg15LXmdeg15Qg16DXm9ep15zXlDog
JyArIGUubWVzc2FnZSwgdHJ1ZSkpOyB9KTsKICB9KTsKfQoKLyogPT09PT0gYm9hcmRzIHNjcmVl
biA9PT09PSAqLwpsZXQgZmxhc2hMb2dPcGVuID0ge307CmZ1bmN0aW9uIGZsYXNoQnVzeSgpIHsg
Y29uc3QgZmwgPSBTLnN0YXRlICYmIFMuc3RhdGUuZmxhc2g7IGNvbnN0IGEgPSBBcnJheS5pc0Fy
cmF5KGZsKSA/IGZsIDogZmwgPyBbZmxdIDogW107IHJldHVybiBhLnNvbWUoKGYpID0+IGYgJiYg
IWYuZG9uZSk7IH0KZnVuY3Rpb24gcmVuZGVyQm9hcmRzKCkgewogIGNvbnN0IHN0ID0gUy5zdGF0
ZSB8fCB7fTsgY29uc3QgYnMgPSBib2FyZHMoKTsKICBjb25zdCBleHAgPSBzdC5md0V4cGVjdGVk
OwogIGNvbnN0IG1pc20gPSBicy5maWx0ZXIoKGIpID0+IChiLmZ3IHx8IChiLnN0YSAmJiBiLnN0
YS5mdykpICYmIGV4cCAmJiAoYi5mdyB8fCBiLnN0YS5mdykgIT09IGV4cCk7CiAgJCgnZndCYW5u
ZXInKS5pbm5lckhUTUwgPSBtaXNtLmxlbmd0aCA/ICc8ZGl2IGNsYXNzPSJiYW5uZXIiPteS16jX
odeqINeU16rXldeb16DXlCDXkdec15XXlyDXqdeV16DXlCDXnteS16jXodeqINeU15DXpNec15nX
p9em15nXlCAoPGJkaT4nICsgZXNjKGV4cCkgKyAnPC9iZGk+KTogJyArIG1pc20ubWFwKChiKSA9
PiAoYmRDaGlwKGIucm9sZSB8fCAoYi5zdGEgJiYgYi5zdGEucm9sZSkpIHx8ICcnKSArICcgPGJk
aT4nICsgZXNjKGIubmljayB8fCBiLnBvcnQpICsgJzwvYmRpPicpLmpvaW4oJywgJykgKyAnLiDX
pteo15XXkSDXnteX15PXqSDXkdeQ15XXqteVINeq16TXp9eZ15MuPC9kaXY+JyA6ICcnOwogIGNv
bnN0IGZsID0gc3QuZmxhc2ggfHwgbnVsbDsKICBjb25zdCBmbGFzaGVzID0gQXJyYXkuaXNBcnJh
eShmbCkgPyBmbCA6IGZsID8gW2ZsXSA6IFtdOwogIGNvbnN0IGhhc1J4ID0gISFib2FyZEJ5KCdy
eCcpLCBoYXNUeCA9ICEhYm9hcmRCeSgndHgnKTsKICAvLyBVNTogZmlyc3QgcnVuIC8gbWlzc2lu
ZyBib2FyZHM6IHRocmVlIG51bWJlcmVkIHN0ZXBzCiAgJCgnZmlyc3RSdW4nKS5pbm5lckhUTUwg
PSAhaGFzUnggPyAnPGgxIHN0eWxlPSJtYXJnaW4tYm90dG9tOjRweCI+JyArICfXqdec15XXqdeU
INem16LXk9eZ150g15vXk9eZINec15TXqteX15nXnCcgKyAnPC9oMT48b2wgY2xhc3M9InN0ZXBz
MyI+JyArCiAgICAnPGxpPjxzcGFuPteX15HXqCDXkNeqICcgKyBiZENoaXAoJ3J4JykgKyAnICg8
YmRpPlhJQU8gRVNQMzItUzM8L2JkaT4g15TXqNeS15nXnCwg157Xk9eR16fXlCDXm9eX15XXnNeU
KSDXkS1VU0IuINeU15XXkCDXmdeV16TXmdeiINeb15DXnyDXm9ec15XXly4nICsgKGhhc1J4ID8g
JyA8c3BhbiBjbGFzcz0iZmxvayI+4pyTPC9zcGFuPicgOiAnJykgKyAnPC9zcGFuPjwvbGk+JyAr
CiAgICAnPGxpPjxzcGFuPtec15fXpSDXkNem15zXlSA8Yj7Xpteo15XXkSDXm9eT15XXoNeS15w8
L2I+INeV15fXm9eUINecLeKcky4nICsgKGhhc1J4ID8gJyA8c3BhbiBjbGFzcz0iZmxvayI+4pyT
PC9zcGFuPicgOiAnJykgKyAnPC9zcGFuPjwvbGk+JyArCiAgICAnPGxpPjxzcGFuPteX15HXqCDX
kNeqICcgKyBiZENoaXAoJ3R4JykgKyAnICg8YmRpPlhJQU8gRVNQMzItUzMgU2Vuc2U8L2JkaT4s
INee15PXkden15Qg15DXk9eV157XlCkg15XXnNeX16UgPGI+16bXqNeV15Eg15vXnteZ16fXqNeV
16TXldefPC9iPi4nICsgKGhhc1R4ID8gJyA8c3BhbiBjbGFzcz0iZmxvayI+4pyTPC9zcGFuPicg
OiAnJykgKyAnPC9zcGFuPjwvbGk+PC9vbD4nIDogJyc7CiAgaWYgKCFicy5sZW5ndGgpIHsgJCgn
Y2FyZHMnKS5pbm5lckhUTUwgPSAnPGRpdiBjbGFzcz0iZW1wdHkiPtei15XXkyDXnNeQINeg157X
pteQINeQ16Mg15zXldeXLiDXm9eR15wgVVNCINei150g16DXqteV16DXmdedICjXnNeQINeb15HX
nCDXmNei15nXoNeUINeR15zXkdeTKS48L2Rpdj4nOyByZXR1cm47IH0KICBjb25zdCBlZGl0aW5n
ID0gZG9jdW1lbnQuYWN0aXZlRWxlbWVudCAmJiBkb2N1bWVudC5hY3RpdmVFbGVtZW50LmRhdGFz
ZXQgJiYgZG9jdW1lbnQuYWN0aXZlRWxlbWVudC5kYXRhc2V0Lm5pY2s7CiAgaWYgKGVkaXRpbmcp
IHJldHVybjsKICBjb25zdCBidXN5ID0gZmxhc2hCdXN5KCk7CiAgbGV0IGggPSAnJzsKICBmb3Ig
KGNvbnN0IGIgb2YgYnMpIHsKICAgIGNvbnN0IHN0YSA9IGIuc3RhIHx8IHt9OwogICAgY29uc3Qg
cm9sZSA9IGIucm9sZSB8fCBzdGEucm9sZSB8fCAnJzsKICAgIGNvbnN0IGZ3ID0gYi5mdyB8fCBz
dGEuZncgfHwgJyc7CiAgICBjb25zdCBrbm93biA9ICEhKGZ3IHx8IHJvbGUpOwogICAgY29uc3Qg
bW9kZWwgPSBiLm1vZGVsID09PSAnUzMgU2Vuc2UnID8gJzxiZGk+WElBTyBFU1AzMi1TMyBTZW5z
ZTwvYmRpPicgOiBiLm1vZGVsID09PSAnUzMnID8gJzxiZGk+WElBTyBFU1AzMi1TMzwvYmRpPicg
OiAnPGJkaT5FU1AzMjwvYmRpPiAnICsgKGtub3duID8gJycgOiAnPHNwYW4gY2xhc3M9Im11Ij7X
kdec15kg15TXqteV15vXoNeUINep15zXoNeVPC9zcGFuPicpOwogICAgY29uc3QgZiA9IGZsYXNo
ZXMuZmluZCgoeCkgPT4geCAmJiB4LnBvcnQgPT09IGIucG9ydCk7CiAgICBoICs9ICc8ZGl2IGNs
YXNzPSJjYXJkJyArIChrbm93biA/ICcnIDogJyB1bmsnKSArICciPjxkaXYgY2xhc3M9InQiPjxz
cGFuIGNsYXNzPSJkb3QgJyArIChiLm9rID09PSBmYWxzZSA/ICcnIDoga25vd24gPyAnb24nIDog
J3dhJykgKyAnIj48L3NwYW4+JyArIChiZENoaXAocm9sZSkgfHwgJzxzcGFuIGNsYXNzPSJtdSI+
15zXldeXINeX15PXqTwvc3Bhbj4nKSArICc8c3BhbiBjbGFzcz0ibHRyIG11Ij4nICsgZXNjKGIu
cG9ydCkgKyAnPC9zcGFuPiDCtyAnICsgbW9kZWwgKyAnPC9kaXY+JzsKICAgIGggKz0gJzxkaXYg
Y2xhc3M9Im1ldGEiPk1BQyA8c3BhbiBjbGFzcz0ibHRyIj4nICsgZXNjKGIubWFjIHx8IHN0YS5t
YWMgfHwgJ+KAlCcpICsgJzwvc3Bhbj4gwrcg15LXqNeh15QgPHNwYW4gY2xhc3M9Imx0ciI+JyAr
IGVzYyhmdyB8fCAn4oCUJykgKyAnPC9zcGFuPicgKwogICAgICAoc3RhLmxpbmsgfHwgKHN0YS5j
ZmcgJiYgc3RhLmNmZy5saW5rKSA/ICcgwrcgPGJkaT4nICsgZXNjKExJTktfTkFNRVtzdGEubGlu
ayB8fCBzdGEuY2ZnLmxpbmtdIHx8ICcnKSArICc8L2JkaT4nIDogJycpICsgKGlzTnVtKHN0YS50
ZW1wQykgPyAnIMK3IDxzcGFuIGNsYXNzPSJudW0iPicgKyBmbXROdW0oc3RhLnRlbXBDKSArICcg
wrBDPC9zcGFuPicgOiAnJykgKyAnPC9kaXY+JzsKICAgIGggKz0gJzxkaXYgY2xhc3M9InJvdyBz
bSI+15vXmdeg15XXmSA8aW5wdXQgZGF0YS1uaWNrPSInICsgZXNjKGIubWFjIHx8ICcnKSArICci
IHZhbHVlPSInICsgZXNjKGIubmljayB8fCAnJykgKyAnIiBzdHlsZT0id2lkdGg6MTQwcHgiJyAr
IChiLm1hYyA/ICcnIDogJyBkaXNhYmxlZCcpICsgJz48L2Rpdj4nOwogICAgY29uc3QgZGlzID0g
YnVzeSA/ICcgZGlzYWJsZWQgdGl0bGU9Item16jXmdeR15Qg16jXpteUIicgOiAnJzsKICAgIGgg
Kz0gJzxkaXYgY2xhc3M9InJvdyIgc3R5bGU9Im1hcmdpbi10b3A6OHB4Ij48YnV0dG9uIGRhdGEt
Zmw9InJ4IiBkYXRhLXBvcnQ9IicgKyBlc2MoYi5wb3J0KSArICciJyArIChyb2xlID09PSAncngn
ID8gJyBjbGFzcz0icHJpIicgOiAnJykgKyBkaXMgKyAnPtem16jXldeRINeb15PXldeg15LXnDwv
YnV0dG9uPjxidXR0b24gZGF0YS1mbD0idHgiIGRhdGEtcG9ydD0iJyArIGVzYyhiLnBvcnQpICsg
JyInICsgKHJvbGUgPT09ICd0eCcgPyAnIGNsYXNzPSJwcmkiJyA6ICcnKSArIGRpcyArICc+16bX
qNeV15Eg15vXnteZ16fXqNeV16TXldefPC9idXR0b24+JyArCiAgICAgIChrbm93biA/ICc8YnV0
dG9uIGRhdGEtc3c9IicgKyAocm9sZSA9PT0gJ3R4JyA/ICdyeCcgOiAndHgnKSArICciIGRhdGEt
cG9ydD0iJyArIGVzYyhiLnBvcnQpICsgJyInICsgZGlzICsgJz7XlNeX15zXoyDXqtek16fXmdeT
PC9idXR0b24+JyA6ICcnKSArICc8L2Rpdj4nOwogICAgaWYgKGYpIHsKICAgICAgY29uc3QgcGN0
ID0gaXNOdW0oZi5wY3QpID8gZi5wY3QgOiAwOyBjb25zdCBsb2cgPSBBcnJheS5pc0FycmF5KGYu
bG9nKSA/IGYubG9nLmpvaW4oJ1xuJykgOiAoZi5sb2cgfHwgJycpOwogICAgICBjb25zdCByZXMg
PSBmLmRvbmUgPyAoZi5vayA/ICc8c3BhbiBjbGFzcz0iZmxvayI+4pyTINeU16bXqNeZ15HXlCDX
lNem15zXmdeX15QuINeU15zXldeXINeU15XXkCDXoteb16nXmdeVICcgKyBiZENoaXAoZi5yb2xl
KSArICc8L3NwYW4+JyA6ICc8c3BhbiBjbGFzcz0iZmxiYWQiPuKclyDXlNem16jXmdeR15Qg16DX
m9ep15zXlDogJyArIGJpZGkoZi5lcnIgfHwgJ9ep15LXmdeQ15Qg15zXkCDXmdeT15XXoteUJykg
KyAnPC9zcGFuPicpIDogJzxzcGFuPtem15XXqNeR4oCmPC9zcGFuPjxzcGFuIGNsYXNzPSJudW0i
PicgKyBwY3QudG9GaXhlZCgwKSArICclPC9zcGFuPjxkaXYgY2xhc3M9InByb2ciPjxpIHN0eWxl
PSJ3aWR0aDonICsgcGN0ICsgJyUiPjwvaT48L2Rpdj4nOwogICAgICBoICs9ICc8ZGl2IGNsYXNz
PSJyb3cgc20iIHN0eWxlPSJtYXJnaW4tdG9wOjhweCI+JyArIHJlcyArICc8YSBkYXRhLWxvZz0i
JyArIGVzYyhiLnBvcnQpICsgJyI+15zXldeSICcgKyAoZmxhc2hMb2dPcGVuW2IucG9ydF0gPyAn
4pa+JyA6ICfil4InKSArICc8L2E+PC9kaXY+JzsKICAgICAgaWYgKGZsYXNoTG9nT3BlbltiLnBv
cnRdKSBoICs9ICc8cHJlIGNsYXNzPSJsb2ciPicgKyBlc2MobG9nKSArICc8L3ByZT4nOwogICAg
fQogICAgY29uc3QgbGcgPSBiLmxvZyB8fCBbXTsKICAgIGlmIChsZy5sZW5ndGgpIGggKz0gJzxk
ZXRhaWxzIHN0eWxlPSJtYXJnaW4tdG9wOjZweCI+PHN1bW1hcnkgY2xhc3M9Im11IHNtIj7XlNeV
15PXoteV16og157XlNec15XXlyAoJyArIGxnLmxlbmd0aCArICcpPC9zdW1tYXJ5PjxwcmUgY2xh
c3M9ImxvZyI+JyArIGVzYyhsZy5tYXAoKHgpID0+IHR5cGVvZiB4ID09PSAnc3RyaW5nJyA/IHgg
OiBKU09OLnN0cmluZ2lmeSh4KSkuam9pbignXG4nKSkgKyAnPC9wcmU+PC9kZXRhaWxzPic7CiAg
ICBoICs9ICc8L2Rpdj4nOwogIH0KICBjb25zdCBvcGVuRGV0ID0gWy4uLmRvY3VtZW50LnF1ZXJ5
U2VsZWN0b3JBbGwoJyNjYXJkcyBkZXRhaWxzJyldLm1hcCgoZCwgaSkgPT4gZC5vcGVuID8gaSA6
IC0xKS5maWx0ZXIoKGkpID0+IGkgPj0gMCk7CiAgJCgnY2FyZHMnKS5pbm5lckhUTUwgPSBoOwog
IGRvY3VtZW50LnF1ZXJ5U2VsZWN0b3JBbGwoJyNjYXJkcyBkZXRhaWxzJykuZm9yRWFjaCgoZCwg
aSkgPT4geyBpZiAob3BlbkRldC5pbmNsdWRlcyhpKSkgZC5vcGVuID0gdHJ1ZTsgfSk7CiAgZG9j
dW1lbnQucXVlcnlTZWxlY3RvckFsbCgnW2RhdGEtbmlja10nKS5mb3JFYWNoKChpKSA9PiBpLm9u
Y2hhbmdlID0gYXN5bmMgKCkgPT4geyBjb25zdCByID0gYXdhaXQgc2FmZShhcGkubmljayhpLmRh
dGFzZXQubmljaywgaS52YWx1ZS50cmltKCkpLCAn16nXnteZ16jXqiDXlNeb15nXoNeV15knKTsg
aWYgKHIpIHRvYXN0KCfXlNeb15nXoNeV15kg16DXqdee16gnKTsgcG9sbCgpOyB9KTsKICBkb2N1
bWVudC5xdWVyeVNlbGVjdG9yQWxsKCdbZGF0YS1mbF0nKS5mb3JFYWNoKCh4KSA9PiB4Lm9uY2xp
Y2sgPSBhc3luYyAoKSA9PiB7CiAgICBpZiAoIWF3YWl0IGFzaygn15zXpteo15XXkSDXkNeqIDxi
ZGk+JyArIGVzYyh4LmRhdGFzZXQucG9ydCkgKyAnPC9iZGk+INebJyArIGJkQ2hpcCh4LmRhdGFz
ZXQuZmwpICsgJz8g15bXlCDXnNeV16fXlyDXkdei16jXmiDXk9en15QuJywgJ9em16jXldeRJywg
J9eR15nXmNeV15wnKSkgcmV0dXJuOwogICAgZG9jdW1lbnQucXVlcnlTZWxlY3RvckFsbCgnW2Rh
dGEtZmxdLFtkYXRhLXN3XScpLmZvckVhY2goKGIpID0+IGIuZGlzYWJsZWQgPSB0cnVlKTsKICAg
IGZsYXNoTG9nT3Blblt4LmRhdGFzZXQucG9ydF0gPSBmYWxzZTsKICAgIGNvbnN0IHIgPSBhd2Fp
dCBzYWZlKGFwaS5mbGFzaCh4LmRhdGFzZXQucG9ydCwgeC5kYXRhc2V0LmZsKSwgJ9eU16bXqNeZ
15HXlCcpOwogICAgaWYgKCFyKSBkb2N1bWVudC5xdWVyeVNlbGVjdG9yQWxsKCdbZGF0YS1mbF0s
W2RhdGEtc3ddJykuZm9yRWFjaCgoYikgPT4gYi5kaXNhYmxlZCA9IGZhbHNlKTsKICAgIHBvbGwo
KTsKICB9KTsKICBkb2N1bWVudC5xdWVyeVNlbGVjdG9yQWxsKCdbZGF0YS1zd10nKS5mb3JFYWNo
KCh4KSA9PiB4Lm9uY2xpY2sgPSBhc3luYyAoKSA9PiB7CiAgICBpZiAoIWF3YWl0IGFzaygn15zX
lNeX15zXmdejINeQ16og15TXqtek16fXmdeTINep15wgPGJkaT4nICsgZXNjKHguZGF0YXNldC5w
b3J0KSArICc8L2JkaT4g15wnICsgYmRDaGlwKHguZGF0YXNldC5zdykgKyAnPyDXlNec15XXlyDX
mdeQ16rXl9ecLicsICfXlNeX15zXoycsICfXkdeZ15jXldecJykpIHJldHVybjsKICAgIGNvbnN0
IG9rID0gYXdhaXQgc2FmZShhcGkuY21kKHguZGF0YXNldC5wb3J0LCAncm9sZSAnICsgeC5kYXRh
c2V0LnN3KSwgJ9eU15fXnNek16og15TXqtek16fXmdeTJykgJiYgYXdhaXQgc2FmZShhcGkuY21k
KHguZGF0YXNldC5wb3J0LCAnc2F2ZScpLCAn15TXqdee15nXqNeUJykgJiYgYXdhaXQgc2FmZShh
cGkuY21kKHguZGF0YXNldC5wb3J0LCAncmVib290JyksICfXlNeQ16rXl9eV15wnKTsKICAgIGlm
IChvaykgdG9hc3QoJ9eU16rXpNen15nXkyDXlNeV15fXnNejLCDXlNec15XXlyDXnteQ16rXl9ec
Jyk7IHBvbGwoKTsKICB9KTsKICBkb2N1bWVudC5xdWVyeVNlbGVjdG9yQWxsKCdbZGF0YS1sb2dd
JykuZm9yRWFjaCgoeCkgPT4geC5vbmNsaWNrID0gKCkgPT4geyBmbGFzaExvZ09wZW5beC5kYXRh
c2V0LmxvZ10gPSAhZmxhc2hMb2dPcGVuW3guZGF0YXNldC5sb2ddOyByZW5kZXJCb2FyZHMoKTsg
fSk7Cn0KLyogPT09PT0gbGl2ZSBzY3JlZW4gPT09PT0gKi8KY29uc3QgaGlzdCA9IHsgcnNzaTog
W10sIGxvc3M6IFtdLCBrYnBzOiBbXSB9OyAvLyBbdE1zLCB2XQpmdW5jdGlvbiBwdXNoSGlzdCgp
IHsKICBjb25zdCByeCA9IGJvYXJkQnkoJ3J4Jyk7IGNvbnN0IHJzID0gcnggJiYgcnguc3RhOyBp
ZiAoIXJzKSByZXR1cm47CiAgY29uc3Qgbm93ID0gRGF0ZS5ub3coKTsKICBjb25zdCBhZGQgPSAo
aywgdikgPT4geyBpZiAoaXNOdW0odikpIHsgaGlzdFtrXS5wdXNoKFtub3csIHZdKTsgd2hpbGUg
KGhpc3Rba10ubGVuZ3RoICYmIG5vdyAtIGhpc3Rba11bMF1bMF0gPiA2MDAwMCkgaGlzdFtrXS5z
aGlmdCgpOyB9IH07CiAgYWRkKCdyc3NpJywgcnMucnNzaSk7IGFkZCgnbG9zcycsIFMubGFzdExv
c3MpOyBhZGQoJ2ticHMnLCBycy5rYnBzKTsKfQpmdW5jdGlvbiBsaXZlQ2ZnTm93KCkgeyBjb25z
dCB0ID0gdHhJbmZvKCk7IHJldHVybiAodC5zdGEgJiYgdC5zdGEuY2ZnKSB8fCB7fTsgfQpmdW5j
dGlvbiByZW5kZXJMaXZlQ2ZnKCkgewogIGNvbnN0IGNmZyA9IGxpdmVDZmdOb3coKTsKICBpZiAo
ZG9jdW1lbnQuYWN0aXZlRWxlbWVudCAmJiBkb2N1bWVudC5hY3RpdmVFbGVtZW50LmRhdGFzZXQg
JiYgZG9jdW1lbnQuYWN0aXZlRWxlbWVudC5kYXRhc2V0LmNrKSByZXR1cm47CiAgbGV0IGggPSAn
JzsKICBmb3IgKGNvbnN0IGsgb2YgT2JqZWN0LmtleXMoQ0ZHKSkgewogICAgY29uc3QgY3VyID0g
Y2ZnW2tdOwogICAgY29uc3QgdmFscyA9IENGR1trXS5zbGljZSgpOyBpZiAoY3VyICE9PSB1bmRl
ZmluZWQgJiYgIXZhbHMubWFwKFN0cmluZykuaW5jbHVkZXMoU3RyaW5nKGN1cikpKSB2YWxzLnB1
c2goY3VyKTsKICAgIGggKz0gJzxsYWJlbD4nICsgZXNjKENGR19MQUJFTFtrXSB8fCBrKSArICc8
c2VsZWN0IGRhdGEtY2s9IicgKyBrICsgJyI+JyArIChjdXIgPT09IHVuZGVmaW5lZCA/ICc8b3B0
aW9uIHZhbHVlPSIiPuKAlDwvb3B0aW9uPicgOiAnJykgKwogICAgICB2YWxzLm1hcCgodikgPT4g
JzxvcHRpb24gdmFsdWU9IicgKyBlc2ModikgKyAnIicgKyAoU3RyaW5nKHYpID09PSBTdHJpbmco
Y3VyKSA/ICcgc2VsZWN0ZWQnIDogJycpICsgJz4nICsgZXNjKGNmZ1ZhbChrLCB2KSkgKyAnPC9v
cHRpb24+Jykuam9pbignJykgKyAnPC9zZWxlY3Q+PC9sYWJlbD4nOwogIH0KICAkKCdsaXZlQ2Zn
JykuaW5uZXJIVE1MID0gaDsKICBkb2N1bWVudC5xdWVyeVNlbGVjdG9yQWxsKCdbZGF0YS1ja10n
KS5mb3JFYWNoKChzKSA9PiBzLm9uY2hhbmdlID0gYXN5bmMgKCkgPT4gewogICAgY29uc3QgayA9
IHMuZGF0YXNldC5jaywgdiA9IHMudmFsdWU7CiAgICBjb25zdCB3YXJuID0gTElWRV9XQVJOW2td
ICYmIExJVkVfV0FSTltrXSh2KTsKICAgIGlmICh3YXJuICYmICFhd2FpdCBhc2sod2FybiwgJ9ep
15zXlycsICfXkdeZ15jXldecJykpIHsgcmVuZGVyTGl2ZUNmZygpOyByZXR1cm47IH0KICAgIHNl
bmRDZmcoaywgdik7CiAgfSk7CiAgY29uc3QgdCA9IHR4SW5mbygpOyBjb25zdCByeCA9IGJvYXJk
QnkoJ3J4Jyk7CiAgY29uc3QgbGluayA9IGNmZy5saW5rIHx8ICh0LnN0YSAmJiB0LnN0YS5saW5r
KTsKICAkKCdsaXZlVmlhJykuaW5uZXJIVE1MID0gKGxpbmsgJiYgbGluayAhPT0gJ3VzYicgJiYg
cngpID8gJ9eU15LXk9eo15XXqiDXoNep15zXl9eV16og15wnICsgYmRDaGlwKCd0eCcpICsgJyDX
k9eo15ogJyArIGJkQ2hpcCgncngnKSArICcuJyA6IHQuYiA/ICfXlNeS15PXqNeV16og16DXqdec
15fXldeqINeZ16nXmdeo15XXqiDXnCcgKyBiZENoaXAoJ3R4JykgKyAnINeRLVVTQi4nIDogYmRD
aGlwKCd0eCcpICsgJyDXnNeQINeg16jXkNeULiDXkNeZ158g15zXkNefINec16nXnNeV15cuJzsK
ICAkKCdsaXZlV2FybicpLmlubmVySFRNTCA9IGNmZy5zbGVlcCAmJiBjZmcuc2xlZXAgIT09ICdu
b25lJyA/ICfXqdeZ150g15zXkTogJyArIGJkQ2hpcCgndHgnKSArICcg15HXntem15EgJyArIGVz
YyhjZmdWYWwoJ3NsZWVwJywgY2ZnLnNsZWVwKSkgKyAnLiDXkdeW157XnyDXlNep15nXoNeUINeQ
15nXnyDXkNeV15PXmdeVINeV15DXmdefINen16nXqC4nIDogY2ZnLnJhZGlvID09PSAwIHx8IGNm
Zy5yYWRpbyA9PT0gJzAnID8gJ9ep15nXnSDXnNeROiDXlNeo15PXmdeVINep15wgJyArIGJkQ2hp
cCgndHgnKSArICcg15vXkdeV15kuJyA6ICcnOwp9CmNvbnN0IExJVkVfV0FSTiA9IHsKICBzbGVl
cDogKHYpID0+IHYgIT09ICdub25lJyA/ICfXlNee15nXp9eo15XXpNeV158g15nXmdeb16DXoSDX
nCcgKyBlc2MoY2ZnVmFsKCdzbGVlcCcsIHYpKSArICcuINeR15bXntefINeU15bXlCDXkNeZ158g
15DXldeT15nXlSDXldeQ15nXnyDXp9ep16gsINeV15TXldeQINeZ16rXoteV16jXqCDXnNeR15Mu
JyA6ICcnLAogIGxpbms6ICh2KSA9PiAn15TXl9ec16TXqiDXlNen15nXqdeV16gg15wtPGJkaT4n
ICsgZXNjKExJTktfTkFNRVt2XSB8fCB2KSArICc8L2JkaT4g157XoNeq16fXqiDXkNeqINeU16fX
qdeoINec15vXnteUINep16DXmdeV16ouINeQ150g15TXnteZ16fXqNeV16TXldefINec15Ag15fX
ldeW16gg16rXldeaIDIwINep16DXmdeV16og15TXldeQINeX15XXlteoINec15HXkyDXnNeU15LX
k9eo15Qg15TXp9eV15PXnteqLicsCiAgcmFkaW86ICh2KSA9PiBTdHJpbmcodikgPT09ICcwJyA/
ICfXm9eZ15HXldeZINeU16jXk9eZ15Ug157XoNeq16cg15DXqiDXlNee15nXp9eo15XXpNeV158g
157XlNeT15XXoNeS15wuINeQ150g15TXldeQINec15Ag157Xl9eV15HXqCDXkS1VU0IsINeq16bX
mNeo15og15zXl9eR16gg15DXldeq15Ug15vXk9eZINec15TXk9ec15nXpyDXqdeV15EuJyA6ICcn
LAogIGNoOiAoKSA9PiAn16nXmdeg15XXmSDXoteo15XXpSDXnteg16rXpyDXkNeqINeU16fXqdeo
INec15vXnteUINep16DXmdeV16ouJywgYmxlX3BoeTogKCkgPT4gJ9ep15nXoNeV15kg16fXpteR
IEJMRSDXnteg16rXpyDXkNeqINeU16fXqdeoINec15vXnteUINep16DXmdeV16ouJwp9Owphc3lu
YyBmdW5jdGlvbiBzZW5kQ2ZnKGssIHYpIHsKICBjb25zdCB0ID0gdHhJbmZvKCk7IGNvbnN0IHJ4
ID0gYm9hcmRCeSgncngnKTsgY29uc3QgY2ZnID0gbGl2ZUNmZ05vdygpOwogIGNvbnN0IGxpbmsg
PSBjZmcubGluayB8fCAodC5zdGEgJiYgdC5zdGEubGluaykgfHwgJ3VzYic7CiAgY29uc3Qgdmlh
UnggPSByeCAmJiAobGluayAhPT0gJ3VzYicgfHwgIXQuYik7CiAgY29uc3Qgd2hhdCA9ICfXqdec
15nXl9eqICcgKyAoQ0ZHX0xBQkVMW2tdIHx8IGspOwogIHRyeSB7CiAgICBpZiAodmlhUngpIHsK
ICAgICAgYXdhaXQgYXBpLmNtZChyeC5wb3J0LCAndHggc2V0ICcgKyBrICsgJyAnICsgdik7IGF3
YWl0IGFwaS5jbWQocngucG9ydCwgJ3R4IGFwcGx5Jyk7CiAgICAgIGlmIChrID09PSAnbGluaycg
fHwgayA9PT0gJ2NoJyB8fCBrID09PSAnYmxlX3BoeScpIHsgLy8gY29vcmRpbmF0ZWQgc3dpdGNo
OiBtaWMgZmlyc3QsIHRoZW4gdGhlIGRvbmdsZSBmb2xsb3dzCiAgICAgICAgYXdhaXQgbmV3IFBy
b21pc2UoKHIpID0+IHNldFRpbWVvdXQociwgODAwKSk7CiAgICAgICAgYXdhaXQgYXBpLmNtZChy
eC5wb3J0LCAnc2V0ICcgKyBrICsgJyAnICsgdik7IGF3YWl0IGFwaS5jbWQocngucG9ydCwgJ2Fw
cGx5Jyk7CiAgICAgIH0KICAgIH0gZWxzZSBpZiAodC5iKSB7CiAgICAgIGF3YWl0IGFwaS5jbWQo
dC5iLnBvcnQsICdzZXQgJyArIGsgKyAnICcgKyB2KTsgYXdhaXQgYXBpLmNtZCh0LmIucG9ydCwg
J2FwcGx5Jyk7CiAgICAgIGlmIChyeCAmJiAoayA9PT0gJ2xpbmsnIHx8IGsgPT09ICdjaCcgfHwg
ayA9PT0gJ2JsZV9waHknKSkgeyBhd2FpdCBhcGkuY21kKHJ4LnBvcnQsICdzZXQgJyArIGsgKyAn
ICcgKyB2KTsgYXdhaXQgYXBpLmNtZChyeC5wb3J0LCAnYXBwbHknKTsgfQogICAgfSBlbHNlIHsg
dG9hc3QoJ9eU157Xmden16jXldek15XXnyDXnNeQINeg16jXkNeULiDXkNeZ158g15zXkNefINec
16nXnNeV15cuJywgdHJ1ZSk7IHJldHVybjsgfQogIH0gY2F0Y2ggKGUpIHsgdG9hc3Qod2hhdCAr
ICcg16DXm9ep15zXlDogJyArIGUubWVzc2FnZSwgdHJ1ZSk7IHJldHVybjsgfQogIHRvYXN0KChD
RkdfTEFCRUxba10gfHwgaykgKyAnOiAnICsgY2ZnVmFsKGssIHYpICsgJyDXoNep15zXly4g15TX
oteo15og15zXntei15zXlCDXmdeq16LXk9eb158g15vXqdeU157Xmden16jXldek15XXnyDXmdeQ
16nXqC4nKTsKfQpmdW5jdGlvbiBsaXZlU3QoKSB7IHJldHVybiAoUy5zdGF0ZSAmJiBTLnN0YXRl
LmxpdmUpIHx8IHt9OyB9CmZ1bmN0aW9uIHJlbmRlckxpdmVTdGF0cygpIHsKICBjb25zdCByeCA9
IGJvYXJkQnkoJ3J4Jyk7IGNvbnN0IHJzID0gKHJ4ICYmIHJ4LnN0YSkgfHwge307IGNvbnN0IHRz
ID0gdHhJbmZvKCkuc3RhIHx8IHt9OwogIGNvbnN0IGl0ZW1zID0gW1sn16LXldem157XqiDXp9ec
15nXmNeUJywgcnMucnNzaSwgJ2RCbSddLCBbJ9eQ15XXkdeT158nLCBTLmxhc3RMb3NzLCAnJSdd
LCBbJ9en16bXkScsIHJzLmticHMsICdrYnBzJ10sIFsn16jXmdem15XXkycsIHJzLmppdHRlck1z
LCAnbXMnXSwgWyfXltee158g15TXnNeV15ot15fXlteV16gnLCBycy5ydHRNcywgJ21zJ10sCiAg
ICBbJ9eo157XlCcsIGlzTnVtKEwucm1zKSA/IEwucm1zIDogbGl2ZVN0KCkubGV2ZWxEYiwgJ2RC
RlMnXSwgWyfXqdeZ15AnLCBpc051bShMLnBlYWspID8gTC5wZWFrIDogbGl2ZVN0KCkucGVha0Ri
LCAnZEJGUyddLCBbJ9eY157XpFwnINee15nXp9eo15XXpNeV158nLCB0cy50ZW1wQywgJ8KwQydd
LCBbJ9ep16LXldefINee16LXkdeTJywgdHMuY3B1TWh6LCAnTUh6J10sIFsn15bXmdeb16jXldef
INek16DXldeZJywgaXNOdW0odHMuaGVhcCkgPyAodHMuaGVhcCA+IDQwOTYgPyB0cy5oZWFwIC8g
MTAyNCA6IHRzLmhlYXApIDogdW5kZWZpbmVkLCAnS0InXV07CiAgJCgnbGl2ZVN0YXRzJykuaW5u
ZXJIVE1MID0gaXRlbXMubWFwKCh4KSA9PiAnPGRpdiBjbGFzcz0ic3RhdCI+PGRpdiBjbGFzcz0i
diI+JyArIGZtdE51bSh4WzFdKSArICcgPHNwYW4gY2xhc3M9InhzIG11Ij4nICsgeFsyXSArICc8
L3NwYW4+PC9kaXY+PGRpdiBjbGFzcz0iayI+JyArIHhbMF0gKyAnPC9kaXY+PC9kaXY+Jykuam9p
bignJyk7CiAgJCgnYnRuUmVjJykudGV4dENvbnRlbnQgPSAoUy5zdGF0ZSAmJiBTLnN0YXRlLmxp
dmUgJiYgUy5zdGF0ZS5saXZlLnJlYykgPyAn4o+5INei16bXldeoINeU16fXnNeY15QnIDogJ+KP
uiDXlNen15zXmCBXQVYnOwp9CmZ1bmN0aW9uIHNpemVDYW52YXMoYykgewogIGNvbnN0IGRwciA9
IHdpbmRvdy5kZXZpY2VQaXhlbFJhdGlvIHx8IDE7IGNvbnN0IHcgPSBjLmNsaWVudFdpZHRoIHx8
IDMwMDsgY29uc3QgaCA9IHBhcnNlSW50KGMuZ2V0QXR0cmlidXRlKCdoZWlnaHQnKSwgMTApOwog
IGlmIChjLndpZHRoICE9PSBNYXRoLnJvdW5kKHcgKiBkcHIpKSB7IGMud2lkdGggPSBNYXRoLnJv
dW5kKHcgKiBkcHIpOyBjLnN0eWxlLmhlaWdodCA9IGggKyAncHgnOyB9CiAgYy5faCA9IGg7IGNv
bnN0IGcgPSBjLmdldENvbnRleHQoJzJkJyk7IGcuc2V0VHJhbnNmb3JtKGMud2lkdGggLyB3LCAw
LCAwLCBjLndpZHRoIC8gdywgMCwgMCk7IGcuZGlyZWN0aW9uID0gJ2x0cic7IHJldHVybiBbZywg
dywgaF07Cn0KZnVuY3Rpb24gZHJhd1NlcmllcyhjLCBwdHMsIHVuaXQpIHsKICBjb25zdCBbZywg
dywgaF0gPSBzaXplQ2FudmFzKGMpOyBnLmNsZWFyUmVjdCgwLCAwLCB3LCBoKTsKICBjb25zdCBu
b3cgPSBEYXRlLm5vdygpOyBjb25zdCBMMCA9IDM0LCBSMCA9IDYsIFQwID0gOCwgQjAgPSAxNjsK
ICBnLmZvbnQgPSAnMTBweCBzeXN0ZW0tdWknOyBnLmZpbGxTdHlsZSA9ICcjNmM3YjkwJzsgZy5z
dHJva2VTdHlsZSA9ICcjMWUyOTNhJzsgZy5saW5lV2lkdGggPSAxOwogIGlmICghcHRzLmxlbmd0
aCkgeyBnLmZpbGxUZXh0KCfXkNeZ158g16DXqteV16DXmdedJywgdyAvIDIgLSAyMCwgaCAvIDIp
OyByZXR1cm47IH0KICBsZXQgbG8gPSBNYXRoLm1pbiguLi5wdHMubWFwKChwKSA9PiBwWzFdKSks
IGhpID0gTWF0aC5tYXgoLi4ucHRzLm1hcCgocCkgPT4gcFsxXSkpOwogIGlmIChoaSAtIGxvIDwg
MSkgeyBoaSArPSAwLjU7IGxvIC09IDAuNTsgfQogIGNvbnN0IG5vbm5lZyA9IGxvID49IDA7IGNv
bnN0IHBhZCA9IChoaSAtIGxvKSAqIDAuMTsgbG8gLT0gcGFkOyBoaSArPSBwYWQ7IGlmIChub25u
ZWcgJiYgbG8gPCAwKSBsbyA9IDA7CiAgY29uc3QgWCA9ICh0KSA9PiBMMCArICh3IC0gTDAgLSBS
MCkgKiAoMSAtIChub3cgLSB0KSAvIDYwMDAwKSwgWSA9ICh2KSA9PiBUMCArIChoIC0gVDAgLSBC
MCkgKiAoMSAtICh2IC0gbG8pIC8gKGhpIC0gbG8pKTsKICBnLnRleHRBbGlnbiA9ICdyaWdodCc7
CiAgZm9yIChsZXQgaSA9IDA7IGkgPD0gMzsgaSsrKSB7IGNvbnN0IHYgPSBsbyArIChoaSAtIGxv
KSAqIGkgLyAzOyBjb25zdCB5ID0gWSh2KTsgZy5iZWdpblBhdGgoKTsgZy5tb3ZlVG8oTDAsIHkp
OyBnLmxpbmVUbyh3IC0gUjAsIHkpOyBnLnN0cm9rZSgpOyBnLmZpbGxUZXh0KGZtdE51bSh2KS5y
ZXBsYWNlKCfiiJInLCAnLScpLCBMMCAtIDQsIHkgKyAzKTsgfQogIGcudGV4dEFsaWduID0gJ2Nl
bnRlcic7IGZvciAoY29uc3QgcyBvZiBbNjAsIDMwLCAwXSkgZy5maWxsVGV4dChzID8gJy0nICsg
cyArICdzJyA6ICcwJywgWChub3cgLSBzICogMTAwMCksIGggLSAzKTsKICBnLnN0cm9rZVN0eWxl
ID0gU0VSSUVTWzBdOyBnLmxpbmVXaWR0aCA9IDEuNTsgZy5iZWdpblBhdGgoKTsKICBwdHMuZm9y
RWFjaCgocCwgaSkgPT4gaSA/IGcubGluZVRvKFgocFswXSksIFkocFsxXSkpIDogZy5tb3ZlVG8o
WChwWzBdKSwgWShwWzFdKSkpOyBnLnN0cm9rZSgpOwogIGcudGV4dEFsaWduID0gJ2xlZnQnOyBn
LmZpbGxTdHlsZSA9ICcjY2ZkOGUzJzsgZy5maWxsVGV4dChmbXROdW0ocHRzW3B0cy5sZW5ndGgg
LSAxXVsxXSkucmVwbGFjZSgn4oiSJywgJy0nKSArICcgJyArIHVuaXQsIEwwICsgNCwgVDAgKyA4
KTsKfQpjb25zdCBMID0geyBidWY6IG5ldyBGbG9hdDMyQXJyYXkoMCksIHJhdGU6IDE2MDAwLCBz
aW5jZTogMCwgcm1zOiB1bmRlZmluZWQsIHBlYWs6IHVuZGVmaW5lZCwgbGlzdGVuOiBmYWxzZSwg
YWM6IG51bGwsIHQ6IDAsIGJ1c3k6IGZhbHNlIH07CmZ1bmN0aW9uIHBjbUZyb21BbnkoeCkgewog
IGlmICgheCkgcmV0dXJuIG51bGw7CiAgaWYgKEFycmF5LmlzQXJyYXkoeCkpIHJldHVybiBJbnQx
NkFycmF5LmZyb20oeCk7CiAgaWYgKHR5cGVvZiB4ID09PSAnc3RyaW5nJykgeyBjb25zdCBiID0g
YXRvYih4KTsgY29uc3QgbiA9IGIubGVuZ3RoID4+IDE7IGNvbnN0IGEgPSBuZXcgSW50MTZBcnJh
eShuKTsgZm9yIChsZXQgaSA9IDA7IGkgPCBuOyBpKyspIHsgY29uc3QgdiA9IGIuY2hhckNvZGVB
dCgyICogaSkgfCAoYi5jaGFyQ29kZUF0KDIgKiBpICsgMSkgPDwgOCk7IGFbaV0gPSB2ID4gMzI3
NjcgPyB2IC0gNjU1MzYgOiB2OyB9IHJldHVybiBhOyB9CiAgcmV0dXJuIG51bGw7Cn0KYXN5bmMg
ZnVuY3Rpb24gcHVsbFBjbSgpIHsKICBpZiAoTC5idXN5KSByZXR1cm47IEwuYnVzeSA9IHRydWU7
CiAgdHJ5IHsKICAgIGNvbnN0IHIgPSBhd2FpdCBhcGkubGl2ZVBjbShMLnNpbmNlKTsKICAgIGlm
ICghcikgcmV0dXJuOwogICAgY29uc3QgbnggPSBwaWNrKHIsICduZXh0JywgJ3NlcScsICdzaW5j
ZScsICduJyk7IGlmIChueCAhPT0gdW5kZWZpbmVkKSBMLnNpbmNlID0gbng7CiAgICBpZiAoaXNO
dW0oci5yYXRlKSkgTC5yYXRlID0gci5yYXRlOwogICAgbGV0IGNodW5rcyA9IHIuY2h1bmtzIHx8
IHIucGNtIHx8IHIuZGF0YSB8fCByLnNhbXBsZXMgfHwgW107CiAgICBpZiAoIUFycmF5LmlzQXJy
YXkoY2h1bmtzKSB8fCAoY2h1bmtzLmxlbmd0aCAmJiB0eXBlb2YgY2h1bmtzWzBdID09PSAnbnVt
YmVyJykpIGNodW5rcyA9IFtjaHVua3NdOwogICAgZm9yIChjb25zdCBjIG9mIGNodW5rcykgewog
ICAgICBjb25zdCBhID0gcGNtRnJvbUFueShjICYmIHR5cGVvZiBjID09PSAnb2JqZWN0JyAmJiAh
QXJyYXkuaXNBcnJheShjKSA/IHBpY2soYywgJ3BjbScsICdkYXRhJywgJ2I2NCcsICdzYW1wbGVz
JykgOiBjKTsKICAgICAgaWYgKGMgJiYgaXNOdW0oYy5yYXRlKSkgTC5yYXRlID0gYy5yYXRlOwog
ICAgICBpZiAoIWEgfHwgIWEubGVuZ3RoKSBjb250aW51ZTsKICAgICAgY29uc3QgZiA9IG5ldyBG
bG9hdDMyQXJyYXkoYS5sZW5ndGgpOyBmb3IgKGxldCBpID0gMDsgaSA8IGEubGVuZ3RoOyBpKysp
IGZbaV0gPSBhW2ldIC8gMzI3Njg7CiAgICAgIGNvbnN0IGtlZXAgPSBNYXRoLm1pbihMLnJhdGUg
KiAyLCBMLmJ1Zi5sZW5ndGggKyBmLmxlbmd0aCk7IGNvbnN0IG5iID0gbmV3IEZsb2F0MzJBcnJh
eShrZWVwKTsKICAgICAgY29uc3Qgb2xkID0gTC5idWYuc3ViYXJyYXkoTWF0aC5tYXgoMCwgTC5i
dWYubGVuZ3RoIC0gKGtlZXAgLSBmLmxlbmd0aCkpKTsgbmIuc2V0KG9sZCwgMCk7IG5iLnNldChm
LnN1YmFycmF5KE1hdGgubWF4KDAsIGYubGVuZ3RoIC0ga2VlcCkpLCBvbGQubGVuZ3RoKTsgTC5i
dWYgPSBuYjsKICAgICAgaWYgKEwubGlzdGVuKSBwbGF5Q2h1bmsoZik7CiAgICAgIGxldCBzID0g
MCwgcCA9IDA7IGZvciAoY29uc3QgdiBvZiBmKSB7IHMgKz0gdiAqIHY7IGNvbnN0IGF2ID0gTWF0
aC5hYnModik7IGlmIChhdiA+IHApIHAgPSBhdjsgfQogICAgICBMLnJtcyA9IDEwICogTWF0aC5s
b2cxMChzIC8gZi5sZW5ndGggKyAxZS0xMik7IEwucGVhayA9IDIwICogTWF0aC5sb2cxMChwICsg
MWUtOSk7CiAgICB9CiAgfSBjYXRjaCAoZSkgeyAvKiBob3N0IG1heSBub3Qgc3RyZWFtIHlldCAq
LyB9IGZpbmFsbHkgeyBMLmJ1c3kgPSBmYWxzZTsgfQp9CmZ1bmN0aW9uIHBsYXlDaHVuayhmKSB7
CiAgaWYgKCFMLmFjKSByZXR1cm47CiAgY29uc3QgYiA9IEwuYWMuY3JlYXRlQnVmZmVyKDEsIGYu
bGVuZ3RoLCBMLnJhdGUpOyBiLmNvcHlUb0NoYW5uZWwoZiwgMCk7CiAgY29uc3QgcyA9IEwuYWMu
Y3JlYXRlQnVmZmVyU291cmNlKCk7IHMuYnVmZmVyID0gYjsgcy5jb25uZWN0KEwuYWMuZGVzdGlu
YXRpb24pOwogIGNvbnN0IG5vdyA9IEwuYWMuY3VycmVudFRpbWU7IGlmIChMLnQgPCBub3cgKyAw
LjA1IHx8IEwudCA+IG5vdyArIDEuMCkgTC50ID0gbm93ICsgMC4xNTsKICBzLnN0YXJ0KEwudCk7
IEwudCArPSBiLmR1cmF0aW9uOwp9CmZ1bmN0aW9uIGRyYXdXYXZlKCkgewogIGNvbnN0IGMgPSAk
KCdjdldhdmUnKTsgY29uc3QgW2csIHcsIGhdID0gc2l6ZUNhbnZhcyhjKTsgZy5jbGVhclJlY3Qo
MCwgMCwgdywgaCk7CiAgY29uc3QgdnUgPSA0NjsgY29uc3QgVyA9IHcgLSB2dSAtIDg7CiAgZy5z
dHJva2VTdHlsZSA9ICcjMWUyOTNhJzsgZy5iZWdpblBhdGgoKTsgZy5tb3ZlVG8oMCwgaCAvIDIp
OyBnLmxpbmVUbyhXLCBoIC8gMik7IGcuc3Ryb2tlKCk7CiAgY29uc3QgbiA9IE1hdGgubWluKEwu
YnVmLmxlbmd0aCwgTWF0aC5yb3VuZChMLnJhdGUgKiAwLjA4KSk7IGNvbnN0IGEgPSBMLmJ1Zi5z
dWJhcnJheShMLmJ1Zi5sZW5ndGggLSBuKTsKICBpZiAobikgewogICAgZy5zdHJva2VTdHlsZSA9
IFNFUklFU1swXTsgZy5saW5lV2lkdGggPSAxOyBnLmJlZ2luUGF0aCgpOwogICAgY29uc3Qgc3Rl
cCA9IG4gLyBXOwogICAgZm9yIChsZXQgeCA9IDA7IHggPCBXOyB4KyspIHsgbGV0IG1uID0gMSwg
bXggPSAtMTsgY29uc3QgczAgPSBNYXRoLmZsb29yKHggKiBzdGVwKSwgczEgPSBNYXRoLm1heChz
MCArIDEsIE1hdGguZmxvb3IoKHggKyAxKSAqIHN0ZXApKTsgZm9yIChsZXQgaSA9IHMwOyBpIDwg
czEgJiYgaSA8IG47IGkrKykgeyBjb25zdCB2ID0gYVtpXTsgaWYgKHYgPCBtbikgbW4gPSB2OyBp
ZiAodiA+IG14KSBteCA9IHY7IH0gaWYgKG1uID4gbXgpIGNvbnRpbnVlOyBnLm1vdmVUbyh4ICsg
LjUsIGggLyAyIC0gbXggKiBoIC8gMik7IGcubGluZVRvKHggKyAuNSwgaCAvIDIgLSBtbiAqIGgg
LyAyICsgLjUpOyB9CiAgICBnLnN0cm9rZSgpOwogIH0gZWxzZSB7IGcuZmlsbFN0eWxlID0gJyM2
YzdiOTAnOyBnLmZvbnQgPSAnMTFweCBzeXN0ZW0tdWknOyBnLmZpbGxUZXh0KCfXkNeZ158g15DX
ldeT15nXlSDXl9eZJywgVyAvIDIgLSAzMCwgaCAvIDIgLSA2KTsgfQogIC8vIFZVIChzY2FsZSAt
NjAuLjAgZEJGUykKICBjb25zdCB4MCA9IHcgLSB2dTsgZy5maWxsU3R5bGUgPSAnIzBmMTUxZic7
IGcuZmlsbFJlY3QoeDAsIDQsIDE0LCBoIC0gOCk7CiAgY29uc3QgWWQgPSAoZCkgPT4gNCArICho
IC0gOCkgKiAoTWF0aC5taW4oMCwgTWF0aC5tYXgoLTYwLCBkKSkgLyAtNjApOwogIGlmIChpc051
bShMLnJtcykpIHsgZy5maWxsU3R5bGUgPSAnIzRhNmZhOCc7IGcuZmlsbFJlY3QoeDAsIFlkKEwu
cm1zKSwgMTQsIGggLSA0IC0gWWQoTC5ybXMpKTsgfQogIGlmIChpc051bShMLnBlYWspKSB7IGcu
ZmlsbFN0eWxlID0gJyNjMGM4ZDQnOyBnLmZpbGxSZWN0KHgwLCBZZChMLnBlYWspLCAxNCwgMik7
IH0KICBnLmZpbGxTdHlsZSA9ICcjNmM3YjkwJzsgZy5mb250ID0gJzlweCBzeXN0ZW0tdWknOyBn
LnRleHRBbGlnbiA9ICdsZWZ0JzsKICBmb3IgKGNvbnN0IGQgb2YgWzAsIC0yMCwgLTQwLCAtNjBd
KSBnLmZpbGxUZXh0KFN0cmluZyhkKSwgeDAgKyAxNywgWWQoZCkgKyAzKTsKfQpmdW5jdGlvbiBk
cmF3TGl2ZSgpIHsKICBpZiAoUy5zY3JlZW4gIT09ICdsaXZlJykgcmV0dXJuOwogIGRyYXdXYXZl
KCk7IGRyYXdTZXJpZXMoJCgnY3ZSc3NpJyksIGhpc3QucnNzaSwgJ2RCbScpOyBkcmF3U2VyaWVz
KCQoJ2N2TG9zcycpLCBoaXN0Lmxvc3MsICclJyk7IGRyYXdTZXJpZXMoJCgnY3ZLYnBzJyksIGhp
c3Qua2JwcywgJ2ticHMnKTsgcmVuZGVyTGl2ZVN0YXRzKCk7Cn0KJCgnYnRuTGlzdGVuJykub25j
bGljayA9ICgpID0+IHsKICBMLmxpc3RlbiA9ICFMLmxpc3RlbjsKICBpZiAoTC5saXN0ZW4gJiYg
IUwuYWMpIHsgdHJ5IHsgTC5hYyA9IG5ldyAod2luZG93LkF1ZGlvQ29udGV4dCB8fCB3aW5kb3cu
d2Via2l0QXVkaW9Db250ZXh0KSgpOyB9IGNhdGNoIChlKSB7IHRvYXN0KCdXZWJBdWRpbyDXnNeQ
INeW157XmdefJyk7IEwubGlzdGVuID0gZmFsc2U7IH0gfQogIGlmIChMLmFjICYmIEwuYWMuc3Rh
dGUgPT09ICdzdXNwZW5kZWQnKSBMLmFjLnJlc3VtZSgpOwogICQoJ2J0bkxpc3RlbicpLnRleHRD
b250ZW50ID0gTC5saXN0ZW4gPyAn8J+UhyDXlNek16HXpyDXqdee15nXoteUJyA6ICfwn5SKINep
157XoiDXkdeo157Xp9eV15zXmdedJzsKfTsKJCgnYnRuUmVjJykub25jbGljayA9IGFzeW5jICgp
ID0+IHsgY29uc3Qgb24gPSAhKFMuc3RhdGUgJiYgUy5zdGF0ZS5saXZlICYmIFMuc3RhdGUubGl2
ZS5yZWMpOyBjb25zdCByID0gYXdhaXQgc2FmZShhcGkubGl2ZVJlYyhvbiksICfXlNeU16fXnNeY
15QnKTsgaWYgKHIpIHRvYXN0KG9uID8gJ9ee16fXnNeZ15gnIDogJ9eU15TXp9ec15jXlCDXoNep
157XqNeUJyk7IHBvbGwoKTsgfTsKJCgnYnRuU25hcCcpLm9uY2xpY2sgPSBhc3luYyAoKSA9PiB7
IGNvbnN0IHIgPSBhd2FpdCBzYWZlKGFwaS5zbmFwc2hvdCgkKCdzbmFwTm90ZXMnKS52YWx1ZSks
ICfXqdee15nXqNeqINem15nXnNeV150g15TXntem15EnKTsgaWYgKHIpIHsgJCgnc25hcE5vdGVz
JykudmFsdWUgPSAnJzsgdG9hc3QoJ9eg16nXnteoLiDXkNek16nXqCDXnNek16rXldeXINeQ15XX
qteVINeR15zXqdeV16DXmdeqINeq15XXpteQ15XXqi4nKTsgfSB9OwoKLyogPT09PT0gcmVzdWx0
cyBzY3JlZW4gPT09PT0gKi8KYXN5bmMgZnVuY3Rpb24gbG9hZFJlc3VsdHMoKSB7IGNvbnN0IHIg
PSBhd2FpdCBzYWZlKGFwaS5yZXN1bHRzKCksICfXqteV16bXkNeV16onKTsgaWYgKHIpIFMucnVu
cyA9IG5vcm1SdW5zKHIpOyB9CmZ1bmN0aW9uIHJlbmRlclJlc3VsdHMoKSB7CiAgY29uc3QgZnMg
PSAkKCdmU3RhZ2UnKSwgZnQgPSAkKCdmVGVzdCcpLCBmYiA9ICQoJ2ZCb2FyZCcpOwogIGNvbnN0
IGtlZXAgPSBbZnMudmFsdWUsIGZ0LnZhbHVlLCBmYi52YWx1ZV07CiAgZnMuaW5uZXJIVE1MID0g
JzxvcHRpb24gdmFsdWU9IiI+15vXnCDXlNep15zXkdeZ1508L29wdGlvbj4nICsgUy5jYXQuc3Rh
Z2VzLm1hcCgocykgPT4gJzxvcHRpb24gdmFsdWU9IicgKyBlc2Mocy5pZCkgKyAnIj4nICsgZXNj
KHMuaWQgKyAnIMK3ICcgKyBzLm5hbWUpICsgJzwvb3B0aW9uPicpLmpvaW4oJycpOwogIGNvbnN0
IHRlc3RJZHMgPSBbLi4ubmV3IFNldChTLnJ1bnMubWFwKChyKSA9PiByLnRlc3RJZCkpXTsKICBm
dC5pbm5lckhUTUwgPSAnPG9wdGlvbiB2YWx1ZT0iIj7Xm9ecINeU15HXk9eZ16fXldeqPC9vcHRp
b24+JyArIHRlc3RJZHMubWFwKChpZCkgPT4gJzxvcHRpb24gdmFsdWU9IicgKyBlc2MoaWQpICsg
JyI+JyArIGVzYyhTLmJ5SWRbaWRdID8gUy5ieUlkW2lkXS50aXRsZSA6IGlkKSArICc8L29wdGlv
bj4nKS5qb2luKCcnKTsKICBjb25zdCBiZHMgPSBbLi4ubmV3IFNldChTLnJ1bnMubWFwKChyKSA9
PiByLmJvYXJkKS5maWx0ZXIoQm9vbGVhbikpXTsKICBmYi5pbm5lckhUTUwgPSAnPG9wdGlvbiB2
YWx1ZT0iIj7Xm9ecINeU15zXldeX15XXqjwvb3B0aW9uPicgKyBiZHMubWFwKChiKSA9PiAnPG9w
dGlvbj4nICsgZXNjKGIpICsgJzwvb3B0aW9uPicpLmpvaW4oJycpOwogIGZzLnZhbHVlID0ga2Vl
cFswXTsgZnQudmFsdWUgPSB0ZXN0SWRzLmluY2x1ZGVzKGtlZXBbMV0pID8ga2VlcFsxXSA6ICcn
OyBmYi52YWx1ZSA9IGJkcy5pbmNsdWRlcyhrZWVwWzJdKSA/IGtlZXBbMl0gOiAnJzsKICBjb25z
dCByb3dzID0gUy5ydW5zLmZpbHRlcigocikgPT4gewogICAgY29uc3QgdCA9IFMuYnlJZFtyLnRl
c3RJZF07CiAgICBpZiAoZnMudmFsdWUgJiYgKCF0IHx8IFN0cmluZyh0LnN0YWdlKSAhPT0gZnMu
dmFsdWUpKSByZXR1cm4gZmFsc2U7CiAgICBpZiAoZnQudmFsdWUgJiYgci50ZXN0SWQgIT09IGZ0
LnZhbHVlKSByZXR1cm4gZmFsc2U7CiAgICBpZiAoZmIudmFsdWUgJiYgci5ib2FyZCAhPT0gZmIu
dmFsdWUpIHJldHVybiBmYWxzZTsKICAgIHJldHVybiB0cnVlOwogIH0pOwogIFMuY21wU2VsID0g
Uy5jbXBTZWwgfHwge307CiAgY29uc3QgY2sgPSBjbXBLZXkoKTsKICAkKCdydW5zQm9keScpLmlu
bmVySFRNTCA9IHJvd3MubGVuZ3RoID8gcm93cy5tYXAoKHIpID0+IHsKICAgIGNvbnN0IHQgPSBT
LmJ5SWRbci50ZXN0SWRdOwogICAgY29uc3QgY2ZnID0gKHIuc3RlcHNbMF0gJiYgci5zdGVwc1sw
XS5jZmcpIHx8ICh0ICYmIHQucGFyYW1zKSB8fCB7fTsKICAgIGNvbnN0IHN3ayA9IHN0ZXBDb2xL
ZXkodCB8fCB7fSwgcik7IGNvbnN0IHJhZGlvT2ZmID0gU3RyaW5nKGNmZy5yYWRpbykgPT09ICcw
JyAmJiBzd2sgIT09ICdyYWRpbyc7IC8vIHJhZGlvIG9mZjogdHggcG93ZXIgLyByYWRpbyBsaW5r
IG1lYW4gbm90aGluZwogICAgY29uc3QgY3MgPSBbJ2xpbmsnLCAnY29kZWMnLCAncmF0ZScsICd0
eHB3ciddLmZpbHRlcigoaykgPT4gY2ZnW2tdICE9PSB1bmRlZmluZWQgJiYgayAhPT0gc3drICYm
ICEocmFkaW9PZmYgJiYgKGsgPT09ICd0eHB3cicgfHwgKGsgPT09ICdsaW5rJyAmJiBjZmcubGlu
ayAhPT0gJ3VzYicpKSkpLm1hcCgoaykgPT4gY2ZnQ2hpcChrLCBjZmdba10pKS5jb25jYXQocmFk
aW9PZmYgPyBbJ9eo15PXmdeVINeb15HXldeZJ10gOiBbXSkuY29uY2F0KHN3ayA/IFsn157Xqdeq
16DXlDogJyArIChDRkdfTEFCRUxbc3drXSB8fCBzd2spXSA6IFtdKS5qb2luKCcgwrcgJyk7CiAg
ICBjb25zdCBydCA9IHIuc3RlcHMubWFwKChzKSA9PiBzLmZpZWxkcy5yYXRpbmcpLmZpbHRlcigo
dikgPT4gdiAhPT0gdW5kZWZpbmVkICYmIHYgIT09IG51bGwgJiYgdiAhPT0gJycpOwogICAgY29u
c3Qgb3RoZXIgPSBjayAhPT0gbnVsbCAmJiAhUy5jbXBTZWxbci5pZF0gJiYgeEtleU9mKHIpICE9
PSBjazsKICAgIGNvbnN0IHN0YWdlID0gdCA/IChTLmNhdC5zdGFnZXMuZmluZCgoeCkgPT4gU3Ry
aW5nKHguaWQpID09PSBTdHJpbmcodC5zdGFnZSkpIHx8IHt9KS5uYW1lIHx8IHQuc3RhZ2UgOiAn
4oCUJzsKICAgIHJldHVybiAnPHRyPjx0ZD48aW5wdXQgdHlwZT0iY2hlY2tib3giIGRhdGEtY21w
PSInICsgZXNjKHIuaWQpICsgJyInICsgKFMuY21wU2VsW3IuaWRdID8gJyBjaGVja2VkJyA6ICcn
KSArIChvdGhlciA/ICcgZGlzYWJsZWQgdGl0bGU9Item15nXqCBYINep15XXoNeUINee15TXqNeZ
16bXldeqINep16HXmdee16DXqiInIDogJycpICsgJz48L3RkPjx0ZCBjbGFzcz0ibnVtIj4nICsg
ZXNjKGZtdFRpbWUoci50aW1lKSkgKyAnPC90ZD48dGQ+PGEgZGF0YS1vcGVuPSInICsgZXNjKHIu
aWQpICsgJyI+JyArIGJpZGkodCA/IHQudGl0bGUgOiAn16bXmdec15XXnSDXntem15EgKNeX15kp
JykgKyAnPC9hPjwvdGQ+PHRkPicgKyBlc2Moc3RhZ2UpICsKICAgICAgJzwvdGQ+PHRkIHN0eWxl
PSJ3aGl0ZS1zcGFjZTpub3dyYXAiPicgKyBiZENoaXAoJ3R4JykgKyAoci5ib2FyZCA/ICcgPGJk
aT4nICsgZXNjKHIuYm9hcmQpICsgJzwvYmRpPicgOiAnJykgKyAnPC90ZD48dGQgY2xhc3M9Im51
bSI+JyArIHIuc3RlcHMubGVuZ3RoICsgJzwvdGQ+PHRkIGNsYXNzPSJtdSI+JyArIGJpZGkoY3Mp
ICsgJzwvdGQ+PHRkIGNsYXNzPSJudW0iPicgKyBlc2MocnQuam9pbignIMK3ICcpIHx8ICfigJQn
KSArICc8L3RkPjx0ZCBjbGFzcz0ibXUiIHN0eWxlPSJtYXgtd2lkdGg6MjAwcHg7b3ZlcmZsb3c6
aGlkZGVuO3RleHQtb3ZlcmZsb3c6ZWxsaXBzaXM7d2hpdGUtc3BhY2U6bm93cmFwIiB0aXRsZT0i
JyArIGVzYyhyLm5vdGVzKSArICciPicgKyBiaWRpKHIubm90ZXMgfHwgJycpICsgJzwvdGQ+PHRk
IGNsYXNzPSJtdSI+JyArIGVzYyhTVEFUVVNfTkFNRVtyLnN0YXR1c10gfHwgci5zdGF0dXMpICsg
JzwvdGQ+PC90cj4nOwogIH0pLmpvaW4oJycpIDogJzx0cj48dGQgY29sc3Bhbj0iMTAiIGNsYXNz
PSJlbXB0eSI+15DXmdefINeq15XXpteQ15XXqi48L3RkPjwvdHI+JzsKICBkb2N1bWVudC5xdWVy
eVNlbGVjdG9yQWxsKCdbZGF0YS1jbXBdJykuZm9yRWFjaCgoYykgPT4gYy5vbmNoYW5nZSA9ICgp
ID0+IHsKICAgIGNvbnN0IHIgPSBTLnJ1bnMuZmluZCgoeCkgPT4gU3RyaW5nKHguaWQpID09PSBj
LmRhdGFzZXQuY21wKTsgY29uc3QgayA9IGNtcEtleSgpOwogICAgaWYgKGMuY2hlY2tlZCAmJiBr
ICE9PSBudWxsICYmIHIgJiYgeEtleU9mKHIpICE9PSBrKSB7IGMuY2hlY2tlZCA9IGZhbHNlOyB0
b2FzdCgn15DXpNep16gg15zXlNep15XXldeqINeo16cg16jXmdem15XXqiDXotedINeQ15XXqteV
INem15nXqCBYJywgdHJ1ZSk7IHJldHVybjsgfQogICAgUy5jbXBTZWxbYy5kYXRhc2V0LmNtcF0g
PSBjLmNoZWNrZWQ7IHJlbmRlclJlc3VsdHMoKTsKICB9KTsKICBkb2N1bWVudC5xdWVyeVNlbGVj
dG9yQWxsKCdbZGF0YS1vcGVuXScpLmZvckVhY2goKGEpID0+IGEub25jbGljayA9ICgpID0+IHsg
Y29uc3QgciA9IFMucnVucy5maW5kKCh4KSA9PiBTdHJpbmcoeC5pZCkgPT09IGEuZGF0YXNldC5v
cGVuKTsgaWYgKCFyKSByZXR1cm47IGlmICghUy5ieUlkW3IudGVzdElkXSkgeyBvcGVuUnVuTW9k
YWwocik7IHJldHVybjsgfSBTLnNlbCA9IHIudGVzdElkOyBTLnNlbFJ1bltyLnRlc3RJZF0gPSBy
LmlkOyBTLnJlc09wZW5bci50ZXN0SWRdID0gdHJ1ZTsgc2hvdygndGVzdHMnKTsgcmVuZGVyVHJl
ZSgpOyByZW5kZXJEZXRhaWwoKTsgfSk7CiAgW2ZzLCBmdCwgZmJdLmZvckVhY2goKHgpID0+IHgu
b25jaGFuZ2UgPSByZW5kZXJSZXN1bHRzKTsKICAkKCdjc3ZMaW5rJykuaHJlZiA9IGFwaS5jc3ZV
cmwoKTsKICByZW5kZXJDbXBNZXRyaWNzKCk7IGRyYXdDb21wYXJlKCk7Cn0KZnVuY3Rpb24gY21w
UnVucygpIHsgcmV0dXJuIFMucnVucy5maWx0ZXIoKHIpID0+IFMuY21wU2VsICYmIFMuY21wU2Vs
W3IuaWRdKTsgfQovLyB4IGtleSBvZiBhIHJ1biBmb3IgY29tcGFyZTogc3dlZXAga2V5LCBlbHNl
IG1hbnVhbC1zd2VlcCBmaWVsZCwgZWxzZSBzdGVwIG51bWJlcgpmdW5jdGlvbiB4S2V5T2Yocikg
eyBjb25zdCB0ID0gUy5ieUlkW3IudGVzdElkXSB8fCB7fTsgcmV0dXJuIHN0ZXBDb2xLZXkodCwg
cikgfHwgKHQubWFudWFsX3N3ZWVwICYmICdtOicgKyB0Lm1hbnVhbF9zd2VlcC5maWVsZCkgfHwg
JyMnOyB9CmZ1bmN0aW9uIGNtcEtleSgpIHsgY29uc3QgYyA9IGNtcFJ1bnMoKTsgcmV0dXJuIGMu
bGVuZ3RoID8geEtleU9mKGNbMF0pIDogbnVsbDsgfQovLyBzbmFwc2hvdCAvIHVua25vd24tdGVz
dCBydW46IGdlbmVyaWMgcmVhZC1vbmx5IHZpZXcKZnVuY3Rpb24gb3BlblJ1bk1vZGFsKHIpIHsK
ICBjb25zdCBtayA9IFsuLi5uZXcgU2V0KHIuc3RlcHMuZmxhdE1hcCgocykgPT4gT2JqZWN0Lmtl
eXMocy5tZXRyaWNzIHx8IHt9KSkpXS5maWx0ZXIoKG0pID0+IE1FVFJJQ1NbbV0gJiYgci5zdGVw
cy5zb21lKChzKSA9PiBzLm1ldHJpY3MgJiYgcy5tZXRyaWNzW21dICE9PSBudWxsICYmIHMubWV0
cmljc1ttXSAhPT0gdW5kZWZpbmVkKSk7IC8vIEhlYnJldy1uYW1lZCBtZXRyaWNzIHdpdGggYSB2
YWx1ZSBvbmx5CiAgbGV0IGggPSAnPGRpdiBjbGFzcz0icm93Ij48aDEgc3R5bGU9ImZsZXg6MSI+
16bXmdec15XXnSDXntem15EgwrcgPGJkaSBjbGFzcz0ibnVtIj4nICsgZXNjKGZtdFRpbWUoci50
aW1lKSkgKyAnPC9iZGk+PC9oMT48YnV0dG9uIGlkPSJybUNsb3NlIj7XodeS15XXqDwvYnV0dG9u
PjwvZGl2Pic7CiAgaWYgKHIubm90ZXMpIGggKz0gJzxkaXYgY2xhc3M9IndoeSI+JyArIGJpZGko
ci5ub3RlcykgKyAnPC9kaXY+JzsKICBjb25zdCBjZmcgPSAoci5zdGVwc1swXSAmJiByLnN0ZXBz
WzBdLmNmZykgfHwge307CiAgaCArPSAnPGRpdiBjbGFzcz0iY2hpcHMiPicgKyBPYmplY3Qua2V5
cyhjZmcpLmZpbHRlcigoaykgPT4gQ0ZHX0xBQkVMW2tdKS5tYXAoKGspID0+IGNmZ0NoaXBIdG1s
KGssIGNmZ1trXSkpLmpvaW4oJycpICsgJzwvZGl2Pic7CiAgaCArPSAnPHRhYmxlIGNsYXNzPSJz
dCI+PHRoZWFkPjx0cj48dGg+IzwvdGg+JyArIG1rLm1hcCgobSkgPT4gJzx0aD4nICsgZXNjKChN
RVRSSUNTW21dIHx8IFttXSlbMF0pICsgJzxzcGFuIGNsYXNzPSJ1Ij48YmRpPicgKyBlc2MoKE1F
VFJJQ1NbbV0gfHwgW10pWzFdIHx8IFMudW5pdHNbbV0gfHwgJycpICsgJzwvYmRpPjwvc3Bhbj48
L3RoPicpLmpvaW4oJycpICsgJzx0aD48L3RoPjwvdHI+PC90aGVhZD48dGJvZHk+JyArCiAgICBy
LnN0ZXBzLm1hcCgocywgaSkgPT4gJzx0cj48dGQgY2xhc3M9Im11Ij4nICsgKGkgKyAxKSArICc8
L3RkPicgKyBtay5tYXAoKG0pID0+IG0gPT09ICdmcicgPyAnPHRkPicgKyBmbXRGcihzLm1ldHJp
Y3MuZnIpICsgJzwvdGQ+JyA6ICc8dGQgY2xhc3M9Im4iPicgKyBmbXROdW0ocy5tZXRyaWNzW21d
LCBtKSArICc8L3RkPicpLmpvaW4oJycpICsgJzx0ZD4nICsgKHMud2F2ID8gJzxidXR0b24gY2xh
c3M9InhzIiBkYXRhLW1wbGF5PSInICsgZXNjKHMud2F2KSArICciPuKWtiDXoNeS1588L2J1dHRv
bj4nIDogJycpICsgJzwvdGQ+PC90cj4nKS5qb2luKCcnKSArICc8L3Rib2R5PjwvdGFibGU+JzsK
ICAkKCdydW5Nb2RhbEluJykuaW5uZXJIVE1MID0gaDsgJCgncnVuTW9kYWwnKS5jbGFzc0xpc3Qu
YWRkKCdvbicpOwogIGNvbnN0IGNsb3NlID0gKCkgPT4gJCgncnVuTW9kYWwnKS5jbGFzc0xpc3Qu
cmVtb3ZlKCdvbicpOwogICQoJ3JtQ2xvc2UnKS5vbmNsaWNrID0gY2xvc2U7ICQoJ3J1bk1vZGFs
Jykub25jbGljayA9IChlKSA9PiB7IGlmIChlLnRhcmdldCA9PT0gJCgncnVuTW9kYWwnKSkgY2xv
c2UoKTsgfTsKICAkKCdydW5Nb2RhbEluJykucXVlcnlTZWxlY3RvckFsbCgnW2RhdGEtbXBsYXld
JykuZm9yRWFjaCgoYikgPT4gYi5vbmNsaWNrID0gKCkgPT4geyBjb25zdCBwID0gJCgncGxheWVy
Jyk7IHAuc3JjID0gYXBpLndhdlVybChiLmRhdGFzZXQubXBsYXkuaW5kZXhPZignLycpIDwgMCA/
IHIuaWQgKyAnLycgKyBiLmRhdGFzZXQubXBsYXkgOiBiLmRhdGFzZXQubXBsYXkpOyBwLnBsYXko
KS5jYXRjaCgoZSkgPT4gdG9hc3QoJ9eU16DXkteZ16DXlCDXoNeb16nXnNeUOiAnICsgZS5tZXNz
YWdlLCB0cnVlKSk7IH0pOwp9CmZ1bmN0aW9uIHJlbmRlckNtcE1ldHJpY3MoKSB7CiAgY29uc3Qg
c2VsID0gJCgnY01ldHJpYycpOyBjb25zdCBrZWVwID0gc2VsLnZhbHVlOyBjb25zdCBrcyA9IG5l
dyBTZXQoKTsKICBmb3IgKGNvbnN0IHIgb2YgY21wUnVucygpKSBmb3IgKGNvbnN0IHMgb2Ygci5z
dGVwcykgZm9yIChjb25zdCBrIG9mIE9iamVjdC5rZXlzKHMubWV0cmljcyB8fCB7fSkpIGlmIChr
ICE9PSAnZnInICYmIGlzTnVtKE51bWJlcihzLm1ldHJpY3Nba10pKSkga3MuYWRkKGspOwogIGZv
ciAoY29uc3QgciBvZiBjbXBSdW5zKCkpIGZvciAoY29uc3QgcyBvZiByLnN0ZXBzKSBmb3IgKGNv
bnN0IGsgb2YgT2JqZWN0LmtleXMocy5maWVsZHMgfHwge30pKSBpZiAoayAhPT0gJ25vdGVzJyAm
JiBrICE9PSAnb2JzdGFjbGUnICYmIHMuZmllbGRzW2tdICE9PSAnJyAmJiBpc0Zpbml0ZShOdW1i
ZXIocy5maWVsZHNba10pKSkga3MuYWRkKCdmOicgKyBrKTsKICAvLyBvbmx5IG1ldHJpY3Mgd2l0
aCBhIEhlYnJldyBuYW1lIChubyByYXcga2V5cyBsaWtlICJzZWNvbmRzIiksIHRoZSB0ZXN0J3Mg
b3duIG1ldHJpY3MgZmlyc3QgKHNvIHRoZSBkZWZhdWx0IGlzIG1lYW5pbmdmdWwpCiAgY29uc3Qg
b3duID0gW107IGZvciAoY29uc3QgciBvZiBjbXBSdW5zKCkpIHsgY29uc3QgdCA9IFMuYnlJZFty
LnRlc3RJZF0gfHwge307IGZvciAoY29uc3QgbSBvZiAodC5tZXRyaWNzIHx8IFtdKSkgb3duLnB1
c2gobSk7IGZvciAoY29uc3QgbSBvZiAodC5tYW51YWwgfHwgW10pKSBvd24ucHVzaCgnZjonICsg
bSk7IH0KICBjb25zdCBsaXN0ID0gWy4uLm5ldyBTZXQob3duLmNvbmNhdChbLi4ua3NdKSldLmZp
bHRlcigoaykgPT4ga3MuaGFzKGspICYmIChrLnN0YXJ0c1dpdGgoJ2Y6JykgPyBNQU5VQUxbay5z
bGljZSgyKV0gOiBNRVRSSUNTW2tdKSk7CiAgc2VsLmlubmVySFRNTCA9IGxpc3QubGVuZ3RoID8g
bGlzdC5tYXAoKGspID0+IHsgY29uc3QgbSA9IGsuc3RhcnRzV2l0aCgnZjonKSA/IE1BTlVBTFtr
LnNsaWNlKDIpXSA6IE1FVFJJQ1Nba107IHJldHVybiAnPG9wdGlvbiB2YWx1ZT0iJyArIGVzYyhr
KSArICciPicgKyBlc2MoKG0gPyBtWzBdICsgJyAoJyArIG1bMV0gKyAnKScgOiBrKSkgKyAnPC9v
cHRpb24+JzsgfSkuam9pbignJykgOiAnPG9wdGlvbiB2YWx1ZT0iIj7Xodee158g16jXmdem15XX
qiDXkdeY15HXnNeUPC9vcHRpb24+JzsKICBpZiAobGlzdC5pbmNsdWRlcyhrZWVwKSkgc2VsLnZh
bHVlID0ga2VlcDsKICBzZWwub25jaGFuZ2UgPSBkcmF3Q29tcGFyZTsKfQpmdW5jdGlvbiBkcmF3
Q29tcGFyZSgpIHsKICBjb25zdCBjID0gJCgnY3ZDbXAnKTsgY29uc3QgW2csIHcsIGhdID0gc2l6
ZUNhbnZhcyhjKTsgZy5jbGVhclJlY3QoMCwgMCwgdywgaCk7CiAgY29uc3Qga2V5ID0gJCgnY01l
dHJpYycpLnZhbHVlOyBjb25zdCBydW5zID0gY21wUnVucygpOwogIGcuZm9udCA9ICcxMXB4IHN5
c3RlbS11aSc7IGcuZmlsbFN0eWxlID0gJyM2YzdiOTAnOwogIGlmICgha2V5IHx8ICFydW5zLmxl
bmd0aCkgeyBnLnRleHRBbGlnbiA9ICdjZW50ZXInOyBnLmZpbGxUZXh0KCfXodee158g16jXmdem
15XXqiDXkdeY15HXnNeUINeV15HXl9eoINee15PXkycsIHcgLyAyLCBoIC8gMik7ICQoJ2NtcExl
Z2VuZCcpLmlubmVySFRNTCA9ICcnOyByZXR1cm47IH0KICBjb25zdCBnZXQgPSAocykgPT4ga2V5
LnN0YXJ0c1dpdGgoJ2Y6JykgPyBOdW1iZXIocy5maWVsZHNba2V5LnNsaWNlKDIpXSkgOiBOdW1i
ZXIobWV0cmljVmFsKHMubWV0cmljcywga2V5KSk7CiAgY29uc3Qgc2VyaWVzID0gcnVucy5tYXAo
KHIpID0+IHsKICAgIGNvbnN0IHQgPSBTLmJ5SWRbci50ZXN0SWRdOyBjb25zdCBzayA9IHN0ZXBD
b2xLZXkodCB8fCB7fSwgcik7IGNvbnN0IG1zID0gdCAmJiB0Lm1hbnVhbF9zd2VlcDsKICAgIHJl
dHVybiB7IHIsIHB0czogci5zdGVwcy5tYXAoKHMsIGkpID0+IHsKICAgICAgbGV0IHggPSBzLnZh
bHVlICE9PSB1bmRlZmluZWQgPyBzLnZhbHVlIDogc2sgPyBzLmNmZ1tza10gOiB1bmRlZmluZWQ7
CiAgICAgIGlmICh4ID09PSB1bmRlZmluZWQgJiYgbXMpIHggPSBzLmZpZWxkc1ttcy5maWVsZF0g
IT09IHVuZGVmaW5lZCAmJiBzLmZpZWxkc1ttcy5maWVsZF0gIT09ICcnID8gcy5maWVsZHNbbXMu
ZmllbGRdIDogdW5kZWZpbmVkOwogICAgICBpZiAoeCA9PT0gdW5kZWZpbmVkKSB4ID0gaSArIDE7
CiAgICAgIHJldHVybiBbeCwgZ2V0KHMpXTsKICAgIH0pLmZpbHRlcigocCkgPT4gaXNOdW0ocFsx
XSkpIH07CiAgfSk7CiAgY29uc3QgeHMgPSBbXTsgZm9yIChjb25zdCBzIG9mIHNlcmllcykgZm9y
IChjb25zdCBwIG9mIHMucHRzKSBpZiAoIXhzLm1hcChTdHJpbmcpLmluY2x1ZGVzKFN0cmluZyhw
WzBdKSkpIHhzLnB1c2gocFswXSk7CiAgY29uc3QgbnVtZXJpYyA9IHhzLmV2ZXJ5KCh4KSA9PiBp
c0Zpbml0ZShOdW1iZXIoeCkpKTsKICBpZiAobnVtZXJpYykgeHMuc29ydCgoYSwgYikgPT4gTnVt
YmVyKGEpIC0gTnVtYmVyKGIpKTsKICBjb25zdCB5cyA9IHNlcmllcy5mbGF0TWFwKChzKSA9PiBz
LnB0cy5tYXAoKHApID0+IHBbMV0pKTsKICBpZiAoIXlzLmxlbmd0aCkgeyBnLnRleHRBbGlnbiA9
ICdjZW50ZXInOyBnLmZpbGxUZXh0KCfXkNeZ158g16LXqNeb15nXnSDXnNee15PXkyDXlNeW15Qn
LCB3IC8gMiwgaCAvIDIpOyByZXR1cm47IH0KICBsZXQgbG8gPSBNYXRoLm1pbiguLi55cyksIGhp
ID0gTWF0aC5tYXgoLi4ueXMpOyBpZiAoaGkgLSBsbyA8IDFlLTkpIHsgaGkgKz0gMTsgbG8gLT0g
MTsgfSBjb25zdCBubiA9IGxvID49IDA7IGNvbnN0IHBkID0gKGhpIC0gbG8pICogMC4wODsgbG8g
LT0gcGQ7IGhpICs9IHBkOyBpZiAobm4gJiYgbG8gPCAwKSBsbyA9IDA7CiAgY29uc3QgTDAgPSA0
OCwgUjAgPSAxNCwgVDAgPSAyMiwgQjAgPSAyNDsKICBjb25zdCB4TWluID0gbnVtZXJpYyA/IE51
bWJlcih4c1swXSkgOiAwLCB4TWF4ID0gbnVtZXJpYyA/IE51bWJlcih4c1t4cy5sZW5ndGggLSAx
XSkgOiB4cy5sZW5ndGggLSAxOwogIGNvbnN0IFggPSAoeCkgPT4geyBjb25zdCB2ID0gbnVtZXJp
YyA/IE51bWJlcih4KSA6IHhzLm1hcChTdHJpbmcpLmluZGV4T2YoU3RyaW5nKHgpKTsgcmV0dXJu
IEwwICsgKHcgLSBMMCAtIFIwKSAqICh4TWF4ID09PSB4TWluID8gMC41IDogKHYgLSB4TWluKSAv
ICh4TWF4IC0geE1pbikpOyB9OwogIGNvbnN0IFkgPSAodikgPT4gVDAgKyAoaCAtIFQwIC0gQjAp
ICogKDEgLSAodiAtIGxvKSAvIChoaSAtIGxvKSk7CiAgZy5zdHJva2VTdHlsZSA9ICcjMWUyOTNh
JzsgZy5saW5lV2lkdGggPSAxOyBnLnRleHRBbGlnbiA9ICdyaWdodCc7CiAgZm9yIChsZXQgaSA9
IDA7IGkgPD0gNDsgaSsrKSB7IGNvbnN0IHYgPSBsbyArIChoaSAtIGxvKSAqIGkgLyA0OyBnLmJl
Z2luUGF0aCgpOyBnLm1vdmVUbyhMMCwgWSh2KSk7IGcubGluZVRvKHcgLSBSMCwgWSh2KSk7IGcu
c3Ryb2tlKCk7IGcuZmlsbFRleHQoZm10TnVtKHYpLnJlcGxhY2UoJ+KIkicsICctJyksIEwwIC0g
NSwgWSh2KSArIDQpOyB9CiAgZy50ZXh0QWxpZ24gPSAnY2VudGVyJzsgZm9yIChjb25zdCB4IG9m
IHhzKSBnLmZpbGxUZXh0KFN0cmluZyh4KSwgWCh4KSwgaCAtIDcpOwogIGNvbnN0IG0gPSBrZXku
c3RhcnRzV2l0aCgnZjonKSA/IE1BTlVBTFtrZXkuc2xpY2UoMildIDogTUVUUklDU1trZXldOwog
IGcudGV4dEFsaWduID0gJ2xlZnQnOyBnLmZpbGxUZXh0KG0gPyBtWzFdIDogJycsIDQsIDExKTsK
ICBjb25zdCB4azAgPSB4S2V5T2Yoc2VyaWVzWzBdLnIpOyBjb25zdCB4ayA9IHhrMCA9PT0gJyMn
ID8gJ9ee16HXpNeoINem16LXkycgOiB4azAuc3RhcnRzV2l0aCgnbTonKSA/IChNQU5VQUxbeGsw
LnNsaWNlKDIpXSB8fCBbeGswLnNsaWNlKDIpXSlbMF0gOiAoQ0ZHX0xBQkVMW3hrMF0gfHwgeGsw
KTsKICBnLnRleHRBbGlnbiA9ICdyaWdodCc7IGcuZmlsbFRleHQoJ9em15nXqCBYOiAnICsgeGss
IHcgLSBSMCwgMTEpOwogIHNlcmllcy5mb3JFYWNoKChzLCBpKSA9PiB7CiAgICBjb25zdCBwdHMg
PSBzLnB0cy5zbGljZSgpLnNvcnQoKGEsIGIpID0+IFgoYVswXSkgLSBYKGJbMF0pKTsKICAgIGcu
c3Ryb2tlU3R5bGUgPSBnLmZpbGxTdHlsZSA9IFNFUklFU1tpICUgU0VSSUVTLmxlbmd0aF07IGcu
bGluZVdpZHRoID0gMS42OyBnLmJlZ2luUGF0aCgpOwogICAgcHRzLmZvckVhY2goKHAsIGopID0+
IGogPyBnLmxpbmVUbyhYKHBbMF0pLCBZKHBbMV0pKSA6IGcubW92ZVRvKFgocFswXSksIFkocFsx
XSkpKTsgZy5zdHJva2UoKTsKICAgIGZvciAoY29uc3QgcCBvZiBwdHMpIHsgZy5iZWdpblBhdGgo
KTsgZy5hcmMoWChwWzBdKSwgWShwWzFdKSwgMi42LCAwLCA3KTsgZy5maWxsKCk7IH0KICB9KTsK
ICAkKCdjbXBMZWdlbmQnKS5pbm5lckhUTUwgPSBzZXJpZXMubWFwKChzLCBpKSA9PiB7IGNvbnN0
IHQgPSBTLmJ5SWRbcy5yLnRlc3RJZF07IHJldHVybiAnPHNwYW4+PGkgc3R5bGU9ImJhY2tncm91
bmQ6JyArIFNFUklFU1tpICUgU0VSSUVTLmxlbmd0aF0gKyAnIj48L2k+PGJkaT4nICsgZXNjKCh0
ID8gdC5pZCA6IHMuci50ZXN0SWQgfHwgJycpICsgJyDCtyAnICsgZm10VGltZShzLnIudGltZSkg
KyAocy5yLmJvYXJkID8gJyDCtyAnICsgcy5yLmJvYXJkIDogJycpKSArICc8L2JkaT48L3NwYW4+
JzsgfSkuam9pbignJyk7Cn0KCi8qID09PT09IHBvbGxpbmcgPT09PT0gKi8KbGV0IGxhc3RSdW5L
ZXkgPSAnJzsKYXN5bmMgZnVuY3Rpb24gcG9sbCgpIHsKICBsZXQgc3Q7CiAgdHJ5IHsgc3QgPSBh
d2FpdCBhcGkuc3RhdGUoKTsgfSBjYXRjaCAoZSkgeyAkKCdzdFR4JykuaW5uZXJIVE1MID0gJzxz
cGFuIGNsYXNzPSJkb3QiPjwvc3Bhbj48c3Bhbj7XkNeZ158g15fXmdeR15XXqCDXnNeq15XXm9eg
15QgKDEyNy4wLjAuMSk8L3NwYW4+JzsgcmV0dXJuOyB9CiAgUy5zdGF0ZSA9IHN0IHx8IHt9Owog
IGlmIChTLnN0YXRlLmRvbmUgJiYgdHlwZW9mIFMuc3RhdGUuZG9uZSA9PT0gJ29iamVjdCcpIE9i
amVjdC5hc3NpZ24oUy5kb25lLCBTLnN0YXRlLmRvbmUpOwogIGlmIChTLnN0YXRlLnVuaXRzICYm
IHR5cGVvZiBTLnN0YXRlLnVuaXRzID09PSAnb2JqZWN0JykgUy51bml0cyA9IFMuc3RhdGUudW5p
dHM7CiAgY29uc3QgcnggPSBib2FyZEJ5KCdyeCcpOyBTLmxhc3RMb3NzID0gbG9zc1BjdChyeCAm
JiByeC5zdGEpOwogIHB1c2hIaXN0KCk7IHJlbmRlclRvcCgpOwogIGlmIChTLnN0YXRlLnNldHRp
bmdzICYmIFMuc3RhdGUuc2V0dGluZ3MuY2FibGUgJiYgIVMuc2V0dGluZ3MpIFMuc2V0dGluZ3Mg
PSB7IGNhYmxlOiBTLnN0YXRlLnNldHRpbmdzLmNhYmxlIH07CiAgY29uc3QgYXIgPSBhY3RpdmVS
dW4oKTsKICBjb25zdCBnayA9IGd1aWRlS2V5KGFyKTsKICBjb25zdCBrZXkgPSBhciA/IEpTT04u
c3RyaW5naWZ5KFtwaWNrKGFyLCAnaWQnLCAncnVuSWQnKSwgcGljayhhciwgJ3Rlc3RJZCcsICd0
ZXN0JyksIHBpY2soYXIsICdzdGVwJyksIGFyLmd1aWRlID8gJycgOiBwaWNrKGFyLCAncGhhc2Un
LCAnc3RhdHVzJyksIGFyLm1zZyB8fCAnJywgZ2tdKSA6ICcnOwogIGNvbnN0IGJsb2NrS2V5ID0g
Uy5zZWwgJiYgUy5ieUlkW1Muc2VsXSAmJiAhYXIgPyBydW5CbG9jayhTLmJ5SWRbUy5zZWxdKSA6
ICcnOwogIGlmIChrZXkgIT09IGxhc3RSdW5LZXkgfHwgYmxvY2tLZXkgIT09IGxhc3RCbG9jayB8
fCAoYXIgJiYgYXIuZ3VpZGUgJiYgYXIuZ3VpZGUubWV0ICYmICFHLm1ldFNob3duKSkgewogICAg
Y29uc3QgZW5kZWQgPSBsYXN0UnVuS2V5ICYmICFhcjsKICAgIC8vIGF1dG8gd2FpdCBqdXN0IGhh
cHBlbmVkIChjYXJkIG1vdmVkIG9uIGZyb20ga2luZCBhdXRvKTogc2hvdyBhIHNob3J0IOKckyBm
aXJzdAogICAgaWYgKEcucHJldiAmJiBHLnByZXYua2luZCA9PT0gJ2F1dG8nICYmIEcucHJldi5y
dW5JZCA9PT0gcGljayhhciB8fCB7fSwgJ2lkJywgJ3J1bklkJykgJiYgZ2sgJiYgZ2sgIT09IEcu
a2V5ICYmICFHLnByZXYubWV0KSB7CiAgICAgIEcub2tVbnRpbCA9IERhdGUubm93KCkgKyA5MDA7
IEcub2tUZXh0ID0gV0FJVF9ET05FW0cucHJldi53YWl0XSB8fCAn15HXldem16InOyBHLm9rUHJl
dlRleHQgPSBHLnByZXYudGV4dDsKICAgICAgc2V0VGltZW91dCgoKSA9PiB7IGlmIChTLnNjcmVl
biA9PT0gJ3Rlc3RzJykgcmVuZGVyRGV0YWlsKCk7IH0sIDk1MCk7CiAgICB9CiAgICBHLmtleSA9
IGdrOyBHLnByZXYgPSBhciAmJiBhci5ndWlkZSA/IHsgLi4uYXIuZ3VpZGUsIHJ1bklkOiBwaWNr
KGFyLCAnaWQnLCAncnVuSWQnKSB9IDogbnVsbDsgRy5tZXRTaG93biA9ICEhKGFyICYmIGFyLmd1
aWRlICYmIGFyLmd1aWRlLm1ldCk7CiAgICBjb25zdCBzdGVwc0NoYW5nZWQgPSBhciAmJiBhci5n
dWlkZSAmJiAoYXIuZ3VpZGUua2luZCA9PT0gJ2lucHV0JyB8fCBhci5ndWlkZS5raW5kID09PSAn
bmV4dCcgfHwgYXIuZ3VpZGUua2luZCA9PT0gJ2F1dG8nKTsKICAgIGxhc3RSdW5LZXkgPSBrZXk7
IGxhc3RCbG9jayA9IGJsb2NrS2V5OwogICAgaWYgKGVuZGVkIHx8IHN0ZXBzQ2hhbmdlZCkgYXdh
aXQgbG9hZFJlc3VsdHMoKTsKICAgIGlmIChlbmRlZCAmJiBTLnNlbCkgeyBjb25zdCByID0gcnVu
c0ZvcihTLnNlbClbMF07IGlmIChyKSB7IGNvbnN0IHR0ID0gUy5ieUlkW1Muc2VsXTsgdG9hc3Qo
ci5zdGF0dXMgPT09ICdkb25lJyA/ICfXlNeR15PXmden15Qg15TXodeq15nXmdee15Q6ICcgKyAo
dHQgPyB0dC50aXRsZSA6ICcnKSA6IHIuc3RhdHVzID09PSAnZmFpbGVkJyA/ICfXlNeR15PXmden
15Qg16DXm9ep15zXlCDXkdeb15wg15TXptei15PXmdedJyA6ICfXlNeR15PXmden15Qg16DXotem
16jXlCcsIHIuc3RhdHVzID09PSAnZmFpbGVkJyk7IH0gfQogICAgaWYgKFMuc2NyZWVuID09PSAn
dGVzdHMnKSB7IHJlbmRlclRyZWUoKTsgY29uc3QgYWUgPSBkb2N1bWVudC5hY3RpdmVFbGVtZW50
OyBpZiAoIShhZSAmJiBhZS5jbG9zZXN0ICYmIChhZS5jbG9zZXN0KCd0YWJsZS5zdCcpIHx8IGFl
LmNsb3Nlc3QoJyNydW5Ob3RlcycpKSkpIHJlbmRlckRldGFpbCgpOyB9CiAgfSBlbHNlIGlmIChT
LnNjcmVlbiA9PT0gJ3Rlc3RzJykgdXBkYXRlQ291bnRkb3duKGFyKTsKICBpZiAoUy5zY3JlZW4g
PT09ICdib2FyZHMnKSByZW5kZXJCb2FyZHMoKTsKICBpZiAoUy5zY3JlZW4gPT09ICdsaXZlJykg
cmVuZGVyTGl2ZUNmZygpOwogIGlmIChTLnNjcmVlbiA9PT0gJ3NldHRpbmdzJyAmJiBzdC5kZW1v
KSB7IGNvbnN0IHNtID0gc2ltU3RhdGUoKTsgY29uc3QgayA9IHNtLnVzYiArICcsJyArIHNtLnN1
cHBseSArICcsJyArIGNhYmxlKCk7IGlmIChrICE9PSBwb2xsLnNldEtleSkgeyBwb2xsLnNldEtl
eSA9IGs7IHJlbmRlclNldHRpbmdzKCk7IH0gfQp9CmxldCBsYXN0QmxvY2sgPSAnJzsKYXN5bmMg
ZnVuY3Rpb24gaW5pdCgpIHsKICBjb25zdCBjYXQgPSBhd2FpdCBzYWZlKGFwaS5jYXRhbG9nKCks
ICfXp9eY15zXldeSJyk7CiAgaWYgKGNhdCkgeyBTLmNhdCA9IHsgc3RhZ2VzOiBjYXQuc3RhZ2Vz
IHx8IFtdLCB0ZXN0czogY2F0LnRlc3RzIHx8IFtdIH07IGZvciAoY29uc3QgdCBvZiBTLmNhdC50
ZXN0cykgUy5ieUlkW3QuaWRdID0gdDsgfQogIGF3YWl0IFByb21pc2UuYWxsKFtsb2FkUmVzdWx0
cygpLCBsb2FkU2V0dGluZ3MoKV0pOwogIFMuc2VsID0gUy5jYXQudGVzdHMubGVuZ3RoID8gKFMu
Y2F0LnRlc3RzLmZpbmQoKHQpID0+ICFTLmRvbmVbdC5pZF0pIHx8IFMuY2F0LnRlc3RzWzBdKS5p
ZCA6IG51bGw7CiAgcmVuZGVyVHJlZSgpOyByZW5kZXJEZXRhaWwoKTsKICBhd2FpdCBwb2xsKCk7
IHJlbmRlckRldGFpbCgpOyAvLyBzdGF0ZSBhcnJpdmVkOiBkcm9wIHRoZSAibm8gY29ubmVjdGlv
biIgYmxvY2sKICBjb25zdCBhciA9IGFjdGl2ZVJ1bigpOyBpZiAoYXIpIHsgUy5zZWwgPSBwaWNr
KGFyLCAndGVzdElkJywgJ3Rlc3QnKTsgcmVuZGVyVHJlZSgpOyByZW5kZXJEZXRhaWwoKTsgfQog
IGNvbnN0IGggPSBsb2NhdGlvbi5oYXNoLnNsaWNlKDEpOwogIGlmIChTQ1JFRU5TLmluY2x1ZGVz
KGgpKSBzaG93KGgpOwogIGVsc2UgaWYgKFMuc3RhdGUgJiYgIWJvYXJkQnkoJ3J4JykpIHNob3co
J2JvYXJkcycpOyAvLyBVNTogZmlyc3QgcnVuIHdpdGggbm8gYm9hcmRzCiAgd2luZG93LmFkZEV2
ZW50TGlzdGVuZXIoJ2hhc2hjaGFuZ2UnLCAoKSA9PiB7IGNvbnN0IHggPSBsb2NhdGlvbi5oYXNo
LnNsaWNlKDEpOyBpZiAoeCAhPT0gUy5zY3JlZW4gJiYgU0NSRUVOUy5pbmNsdWRlcyh4KSkgc2hv
dyh4KTsgfSk7CiAgc2V0SW50ZXJ2YWwocG9sbCwgMTAwMCk7CiAgc2V0SW50ZXJ2YWwoKCkgPT4g
eyBpZiAoUy5zY3JlZW4gPT09ICdsaXZlJyB8fCBMLmxpc3RlbikgcHVsbFBjbSgpOyB9LCAyMDAp
OwogIHNldEludGVydmFsKGRyYXdMaXZlLCAyNTApOwogIHdpbmRvdy5hZGRFdmVudExpc3RlbmVy
KCdyZXNpemUnLCAoKSA9PiB7IGRyYXdMaXZlKCk7IGlmIChTLnNjcmVlbiA9PT0gJ3Jlc3VsdHMn
KSBkcmF3Q29tcGFyZSgpOyB9KTsKfQppbml0KCk7Cjwvc2NyaXB0Pgo8L2JvZHk+CjwvaHRtbD4K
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
NWQ0XHUwNWQzXHUwNWRjXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1
ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChPVVRQVVQgT04pLiBcdTA1ZGVcdTA1
ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiBcdTA1ZTZcdTA1ZThcdTA1
ZDlcdTA1ZGEgXHUwNWRjXHUwNWQ0XHUwNWU4XHUwNWQwXHUwNWQ1XHUwNWVhIDMuODUgXHUwNWUy
XHUwNWQzIDMuOTUgVi4iLAogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vbiIsCiAgICAgICAg
ICAiY2FibGUiOiAiY3V0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAi
XHUwNWQ0XHUwNWQzXHUwNWRjXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlc
dTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChPVVRQVVQgT04pLiBcdTA1ZGVc
dTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiBcdTA1ZTZcdTA1ZThc
dTA1ZDlcdTA1ZGEgXHUwNWRjXHUwNWQ0XHUwNWU4XHUwNWQwXHUwNWQ1XHUwNWVhIDMuODUgXHUw
NWUyXHUwNWQzIDMuOTUgVi4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIsCiAgICAgICAgICAi
Y2FibGUiOiAicmVndWxhciIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJlYWNoIjogWwogICAg
ICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkMVx1MDVkNlx1MDVkZVx1MDVkZiBcdTA1ZDRc
dTA1ZTFcdTA1ZTRcdTA1ZDlcdTA1ZThcdTA1ZDQgKDEwIFx1MDVlOVx1MDVlMFx1MDVkOVx1MDVk
NVx1MDVlYSkgXHUwNWQ0XHUwNWUxXHUwNWVhXHUwNWRiXHUwNWRjIFx1MDVlMlx1MDVkYyBcdTA1
ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZDVcdTA1
ZDZcdTA1ZGJcdTA1ZDVcdTA1ZTggXHUwNWUyXHUwNWU4XHUwNWRhIFx1MDVkZVx1MDVkZVx1MDVk
NVx1MDVlNlx1MDVlMi4gXHUwNWQxXHUwNWUxXHUwNWQ1XHUwNWUzIFx1MDVkNFx1MDVlN1x1MDVk
Y1x1MDVkMyBcdTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDUgKG1BKSBcdTA1ZDVcdTA1ZDBcdTA1ZWEg
XHUwNWQ0XHUwNWRlXHUwNWVhXHUwNWQ3IFx1MDVkZVx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1
MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIChWKS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIK
ICAgICAgICB9CiAgICAgIF0sCiAgICAgICJmaW5pc2giOiBbCiAgICAgICAgewogICAgICAgICAg
InRleHQiOiAiXHUwNWUwXHUwNWVhXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZGJcdTA1
ZDFcdTA1ZGMgXHUwNWQ0XHUwNWQ3XHUwNWVhXHUwNWQ1XHUwNWRhIFx1MDVkZS17bWljfS4iLAog
ICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vZmYiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAg
ICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZTFcdTA1ZWFcdTA1ZGJcdTA1ZGMgXHUwNWUyXHUwNWRj
IFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIDEwIFx1
MDVlOVx1MDVlMFx1MDVkOVx1MDVkNVx1MDVlYS4gXHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQzIFx1
MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZGVcdTA1ZGVcdTA1ZDVcdTA1ZTZcdTA1ZTIgXHUwNWQxXHUw
NWQ0XHUwNWUyXHUwNWU4XHUwNWQ1XHUwNWVhIFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZTZcdTA1
ZTJcdTA1ZDMgXHUwNWQxXHUwNWQ4XHUwNWQxXHUwNWRjXHUwNWVhIFx1MDVkNFx1MDVlYVx1MDVk
NVx1MDVlNlx1MDVkMFx1MDVkNVx1MDVlYSAoXCJcdTA1ZDFcdTA1ZGNcdTA1ZDkgXHUwNWRiXHUw
NWQxXHUwNWRjOiAuLi4gbUFcIikuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAg
fSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDFcdTA1ZTggXHUwNWU5
XHUwNWQ1XHUwNWQxIFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWQ0
XHUwNWQ3XHUwNWVhXHUwNWQ1XHUwNWRhIFx1MDVkYy17bWljfS4iLAogICAgICAgICAgIndhaXQi
OiAibWljX3VzYl9vbiIKICAgICAgICB9CiAgICAgIF0KICAgIH0sCiAgICB7CiAgICAgICJpZCI6
ICJwMDEtYmFzZWxpbmUtcmFkaW8tb2ZmIiwKICAgICAgInN0YWdlIjogMSwKICAgICAgInRpdGxl
IjogIlx1MDVkNlx1MDVlOFx1MDVkZCBcdTA1ZDFcdTA1ZTFcdTA1ZDlcdTA1ZTE6IFx1MDVlOFx1
MDVkM1x1MDVkOVx1MDVkNSBcdTA1ZGJcdTA1ZDFcdTA1ZDVcdTA1ZDksIFx1MDVkMVx1MDVkY1x1
MDVkOSBcdTA1ZTlcdTA1ZDlcdTA1ZDNcdTA1ZDVcdTA1ZTgiLAogICAgICAid2h5IjogIlx1MDVk
Ylx1MDVkZVx1MDVkNCB7bWljfSBcdTA1ZTZcdTA1ZDVcdTA1ZThcdTA1ZGEgXHUwNWRiXHUwNWU5
XHUwNWQ0XHUwNWU4XHUwNWQzXHUwNWQ5XHUwNWQ1IFx1MDVkNVx1MDVkNFx1MDVkMFx1MDVkNVx1
MDVkM1x1MDVkOVx1MDVkNSBcdTA1ZGJcdTA1ZDFcdTA1ZDVcdTA1ZDlcdTA1ZDlcdTA1ZGQuIFx1
MDVkNlx1MDVkNSBcdTA1ZTBcdTA1ZTdcdTA1ZDVcdTA1ZDNcdTA1ZWEgXHUwNWQ0XHUwNWQwXHUw
NWU0XHUwNWUxIFx1MDVlOVx1MDVkYlx1MDVkYyBcdTA1ZGVcdTA1ZDNcdTA1ZDlcdTA1ZDNcdTA1
ZWEgXHUwNWQ2XHUwNWU4XHUwNWRkIFx1MDVkMFx1MDVkN1x1MDVlOFx1MDVlYSBcdTA1ZTBcdTA1
ZGVcdTA1ZDNcdTA1ZDNcdTA1ZWEgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ0LiIsCiAgICAgICJt
b2RlIjogInBvd2VyIiwKICAgICAgInJlY29yZCI6IGZhbHNlLAogICAgICAic2V0dGxlX3MiOiAx
NSwKICAgICAgImdlYXIiOiBbCiAgICAgICAgIlx1MDVlMVx1MDVlNFx1MDVlNyIsCiAgICAgICAg
Ilx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIChcdTA1
ZDZcdTA1ZThcdTA1ZGQpIiwKICAgICAgICAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5
XHUwNWRlXHUwNWQ4XHUwNWU4IEIgKFx1MDVkZVx1MDVlYVx1MDVkNykiCiAgICAgIF0sCiAgICAg
ICJzZXR1cCI6IFsKICAgICAgICAiXHUwNWUxXHUwNWU0XHUwNWU3IDMuOTAgViBcdTA1ZDNcdTA1
ZThcdTA1ZGEgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4
IEEgXHUwNWQwXHUwNWRjIEJBVCsvQkFUXHUyMjEyLCBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhc
dTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiBcdTA1ZTJcdTA1ZGMgXHUwNWQ0XHUwNWU0XHUwNWQz
XHUwNWQ5XHUwNWRkLiIKICAgICAgXSwKICAgICAgInBhcmFtcyI6IHsKICAgICAgICAibGluayI6
ICJ1c2IiLAogICAgICAgICJyYWRpbyI6IDAsCiAgICAgICAgInN0cmVhbSI6IDAsCiAgICAgICAg
ImNwdSI6IDI0MCwKICAgICAgICAibGVkIjogMCwKICAgICAgICAic3JjIjogInNpbGVuY2UiCiAg
ICAgIH0sCiAgICAgICJzd2VlcCI6IG51bGwsCiAgICAgICJzdGVwX3MiOiAxMCwKICAgICAgInNp
Z25hbCI6ICJub25lIiwKICAgICAgIm1ldHJpY3MiOiBbCiAgICAgICAgInRlbXBfYyIsCiAgICAg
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
dXQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZDNc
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
ZWd1bGFyIgogICAgICAgIH0KICAgICAgXSwKICAgICAgImVhY2giOiBbCiAgICAgICAgewogICAg
ICAgICAgInRleHQiOiAiXHUwNWQxXHUwNWQ2XHUwNWRlXHUwNWRmIFx1MDVkNFx1MDVlMVx1MDVl
NFx1MDVkOVx1MDVlOFx1MDVkNCAoMTAgXHUwNWU5XHUwNWUwXHUwNWQ5XHUwNWQ1XHUwNWVhKSBc
dTA1ZDRcdTA1ZTFcdTA1ZWFcdTA1ZGJcdTA1ZGMgXHUwNWUyXHUwNWRjIFx1MDVkZVx1MDVkNVx1
MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIFx1MDVkNVx1MDVkNlx1MDVkYlx1
MDVkNVx1MDVlOCBcdTA1ZTJcdTA1ZThcdTA1ZGEgXHUwNWRlXHUwNWRlXHUwNWQ1XHUwNWU2XHUw
NWUyLiBcdTA1ZDFcdTA1ZTFcdTA1ZDVcdTA1ZTMgXHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQzIFx1
MDVkMFx1MDVkNVx1MDVlYVx1MDVkNSAobUEpIFx1MDVkNVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1
ZGVcdTA1ZWFcdTA1ZDcgXHUwNWRlXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRl
XHUwNWQ4XHUwNWU4IEIgKFYpLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0K
ICAgICAgXSwKICAgICAgImZpbmlzaCI6IFtdCiAgICB9LAogICAgewogICAgICAiaWQiOiAicDAy
LWNwdS1taHotaWRsZSIsCiAgICAgICJzdGFnZSI6IDEsCiAgICAgICJ0aXRsZSI6ICJcdTA1ZDZc
dTA1ZThcdTA1ZGQgXHUwNWRlXHUwNWQ1XHUwNWRjIFx1MDVlYVx1MDVkM1x1MDVlOCBDUFUgKFx1
MDVlOFx1MDVkM1x1MDVkOVx1MDVkNSBcdTA1ZGJcdTA1ZDFcdTA1ZDVcdTA1ZDkpIiwKICAgICAg
IndoeSI6ICJcdTA1ZGJcdTA1ZGVcdTA1ZDQgXHUwNWQ3XHUwNWQ1XHUwNWUxXHUwNWRiXHUwNWVh
IFx1MDVkNFx1MDVkNVx1MDVlOFx1MDVkM1x1MDVlYSBcdTA1ZTlcdTA1ZTJcdTA1ZDVcdTA1ZGYg
XHUwNWQ0LUNQVSBcdTA1ZGJcdTA1ZTlcdTA1ZDBcdTA1ZDlcdTA1ZGYgXHUwNWU4XHUwNWQzXHUw
NWQ5XHUwNWQ1LiBcdTA1ZTdcdTA1ZDVcdTA1ZDFcdTA1ZTIgXHUwNWQwXHUwNWRkIFx1MDVkY1x1
MDVkNFx1MDVlOVx1MDVlYVx1MDVkZVx1MDVlOSBcdTA1ZDEtODAgXHUwNWQwXHUwNWQ1IDE2MCBN
SHogXHUwNWQxXHUwNWU0XHUwNWU4XHUwNWQ1XHUwNWU0XHUwNWQ5XHUwNWRjIFx1MDVkN1x1MDVl
MVx1MDVkYlx1MDVkNVx1MDVlMFx1MDVkOS4iLAogICAgICAibW9kZSI6ICJwb3dlciIsCiAgICAg
ICJyZWNvcmQiOiBmYWxzZSwKICAgICAgInNldHRsZV9zIjogMTUsCiAgICAgICJnZWFyIjogWwog
ICAgICAgICJcdTA1ZTFcdTA1ZTRcdTA1ZTciLAogICAgICAgICJcdTA1ZGVcdTA1ZDVcdTA1ZGNc
dTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSAoXHUwNWQ2XHUwNWU4XHUwNWRkKSIsCiAg
ICAgICAgIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBC
IChcdTA1ZGVcdTA1ZWFcdTA1ZDcpIgogICAgICBdLAogICAgICAic2V0dXAiOiBbCiAgICAgICAg
Ilx1MDVkYlx1MDVkZVx1MDVkNSBwMDE6IFx1MDVlMVx1MDVlNFx1MDVlNyAzLjkwIFYgXHUwNWQz
XHUwNWU4XHUwNWRhIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1
MDVlOCBBLCBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTgg
QiBcdTA1ZTJcdTA1ZGMgXHUwNWQ0XHUwNWU0XHUwNWQzXHUwNWQ5XHUwNWRkLiIKICAgICAgXSwK
ICAgICAgInBhcmFtcyI6IHsKICAgICAgICAibGluayI6ICJ1c2IiLAogICAgICAgICJyYWRpbyI6
IDAsCiAgICAgICAgInN0cmVhbSI6IDAsCiAgICAgICAgImxlZCI6IDAsCiAgICAgICAgInNyYyI6
ICJzaWxlbmNlIgogICAgICB9LAogICAgICAic3dlZXAiOiB7CiAgICAgICAgImtleSI6ICJjcHUi
LAogICAgICAgICJ2YWx1ZXMiOiBbCiAgICAgICAgICA4MCwKICAgICAgICAgIDE2MCwKICAgICAg
ICAgIDI0MAogICAgICAgIF0KICAgICAgfSwKICAgICAgInN0ZXBfcyI6IDEwLAogICAgICAic2ln
bmFsIjogIm5vbmUiLAogICAgICAibWV0cmljcyI6IFsKICAgICAgICAidGVtcF9jIgogICAgICBd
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
ICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWQzXHUwNWRjXHUwNWU3IFx1MDVk
MFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0
XHUwNWU3IChPVVRQVVQgT04pLiBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVc
dTA1ZDhcdTA1ZTggQiBcdTA1ZTZcdTA1ZThcdTA1ZDlcdTA1ZGEgXHUwNWRjXHUwNWQ0XHUwNWU4
XHUwNWQwXHUwNWQ1XHUwNWVhIDMuODUgXHUwNWUyXHUwNWQzIDMuOTUgVi4iLAogICAgICAgICAg
IndhaXQiOiAibWljX3VzYl9vbiIsCiAgICAgICAgICAiY2FibGUiOiAiY3V0IgogICAgICAgIH0s
CiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWQzXHUwNWRjXHUwNWU3IFx1
MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUw
NWU0XHUwNWU3IChPVVRQVVQgT04pLiBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1
ZGVcdTA1ZDhcdTA1ZTggQiBcdTA1ZTZcdTA1ZThcdTA1ZDlcdTA1ZGEgXHUwNWRjXHUwNWQ0XHUw
NWU4XHUwNWQwXHUwNWQ1XHUwNWVhIDMuODUgXHUwNWUyXHUwNWQzIDMuOTUgVi4iLAogICAgICAg
ICAgIndhaXQiOiAibmV4dCIsCiAgICAgICAgICAiY2FibGUiOiAicmVndWxhciIKICAgICAgICB9
CiAgICAgIF0sCiAgICAgICJlYWNoIjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1
MDVkMVx1MDVkNlx1MDVkZVx1MDVkZiBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZDlcdTA1ZThcdTA1
ZDQgKDEwIFx1MDVlOVx1MDVlMFx1MDVkOVx1MDVkNVx1MDVlYSkgXHUwNWQ0XHUwNWUxXHUwNWVh
XHUwNWRiXHUwNWRjIFx1MDVlMlx1MDVkYyBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlc
dTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZDVcdTA1ZDZcdTA1ZGJcdTA1ZDVcdTA1ZTggXHUwNWUy
XHUwNWU4XHUwNWRhIFx1MDVkZVx1MDVkZVx1MDVkNVx1MDVlNlx1MDVlMi4gXHUwNWQxXHUwNWUx
XHUwNWQ1XHUwNWUzIFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkMyBcdTA1ZDBcdTA1ZDVcdTA1ZWFc
dTA1ZDUgKG1BKSBcdTA1ZDVcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWRlXHUwNWVhXHUwNWQ3IFx1
MDVkZVx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIChW
KS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJm
aW5pc2giOiBbXQogICAgfSwKICAgIHsKICAgICAgImlkIjogInAwMy1ib290LWlucnVzaCIsCiAg
ICAgICJzdGFnZSI6IDEsCiAgICAgICJ0aXRsZSI6ICJcdTA1ZDRcdTA1ZDNcdTA1ZGNcdTA1ZTdc
dTA1ZDQ6IFx1MDVlOVx1MDVlN1x1MDVkOVx1MDVlMlx1MDVlYSBcdTA1ZGVcdTA1ZWFcdTA1ZDcg
XHUwNWQ1XHUwNWQ2XHUwNWRlXHUwNWRmIFx1MDVlMlx1MDVkMyBcdTA1ZDdcdTA1ZDlcdTA1ZDFc
dTA1ZDVcdTA1ZTgiLAogICAgICAid2h5IjogIlx1MDVkMVx1MDVkNFx1MDVkM1x1MDVkY1x1MDVl
N1x1MDVkNCBcdTA1ZDRcdTA1ZThcdTA1ZDNcdTA1ZDlcdTA1ZDUgXHUwNWUyXHUwNWQ1XHUwNWU5
XHUwNWQ0IFx1MDVkYlx1MDVkOVx1MDVkNVx1MDVkYyBcdTA1ZDVcdTA1ZGVcdTA1ZDVcdTA1ZTlc
dTA1ZGEgXHUwNWU0XHUwNWU4XHUwNWU1IFx1MDVkNlx1MDVlOFx1MDVkZCBcdTA1ZTlcdTA1ZGVc
dTA1ZDVcdTA1ZThcdTA1ZDlcdTA1ZDMgXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVkZVx1MDVlYVx1
MDVkNyBcdTA1ZGNcdTA1ZThcdTA1ZDJcdTA1ZTIuIFx1MDVkMFx1MDVkZCBcdTA1ZDRcdTA1ZTlc
dTA1ZTdcdTA1ZDlcdTA1ZTJcdTA1ZDQgXHUwNWUyXHUwNWRlXHUwNWQ1XHUwNWU3XHUwNWQ0LCBc
dTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZDQgXHUwNWU3XHUwNWQ4XHUwNWUwXHUwNWQ0IFx1
MDVlYVx1MDVkMFx1MDVlYVx1MDVkN1x1MDVkYyBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWRjXHUw
NWQ1XHUwNWQ3IFx1MDVkMVx1MDVkY1x1MDVkNVx1MDVkY1x1MDVkMFx1MDVkNDsgXHUwNWQ2XHUw
NWQ0IFx1MDVlN1x1MDVkNVx1MDVkMVx1MDVlMiBcdTA1ZDBcdTA1ZDlcdTA1ZDZcdTA1ZDUgXHUw
NWUxXHUwNWQ1XHUwNWRjXHUwNWRjXHUwNWQ0IFx1MDVkZVx1MDVlMVx1MDVlNFx1MDVkOVx1MDVl
N1x1MDVkNC4iLAogICAgICAibW9kZSI6ICJwb3dlciIsCiAgICAgICJyZWNvcmQiOiB0cnVlLAog
ICAgICAic2V0dGxlX3MiOiAyLAogICAgICAicmVwZWF0IjogMywKICAgICAgImdlYXIiOiBbCiAg
ICAgICAgIlx1MDVlMVx1MDVlNFx1MDVlNyIsCiAgICAgICAgIlx1MDVlMVx1MDVlN1x1MDVkNVx1
MDVlNCArIFx1MDVlNFx1MDVlOFx1MDVkNVx1MDVkMSIsCiAgICAgICAgIlx1MDVkZVx1MDVkNVx1
MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIChcdTA1ZGVcdTA1ZWFcdTA1ZDcp
IgogICAgICBdLAogICAgICAic2V0dXAiOiBbCiAgICAgICAgIlx1MDVlMVx1MDVlNFx1MDVlNyAz
LjkwIFYgXHUwNWUyXHUwNWRjIEJBVCsvQkFUXHUyMjEyLCBcdTA1ZTFcdTA1ZTdcdTA1ZDVcdTA1
ZTQgXHUwNWUyXHUwNWRjIFx1MDVkNFx1MDVlNFx1MDVkM1x1MDVkOVx1MDVkZCwge2RvbmdsZX0g
XHUwNWQxLUJCLiIKICAgICAgXSwKICAgICAgInBhcmFtcyI6IHsKICAgICAgICAibGluayI6ICJl
c3Bub3ciLAogICAgICAgICJyYWRpbyI6IDEsCiAgICAgICAgInN0cmVhbSI6IDEsCiAgICAgICAg
InR4cHdyIjogMjAsCiAgICAgICAgImNwdSI6IDI0MAogICAgICB9LAogICAgICAic3dlZXAiOiBu
dWxsLAogICAgICAic3RlcF9zIjogMTAsCiAgICAgICJzaWduYWwiOiAibm9uZSIsCiAgICAgICJt
ZXRyaWNzIjogWwogICAgICAgICJyc3NpX2F2ZyIsCiAgICAgICAgImxvc3NfcGN0IgogICAgICBd
LAogICAgICAibWFudWFsIjogWwogICAgICAgICJWX3NhZyIsCiAgICAgICAgIm5vdGVzIgogICAg
ICBdLAogICAgICAicHJlcCI6IFsKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGJc
dTA1ZDFcdTA1ZDQgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBc
dTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBPRkYpLiIsCiAgICAgICAgICAid2FpdCI6
ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRiXHUw
NWQ1XHUwNWQ1XHUwNWRmIFx1MDVkMVx1MDVlMVx1MDVlNFx1MDVlNyAzLjkwIFYgXHUwNWQ1XHUw
NWQ0XHUwNWQyXHUwNWQxXHUwNWRjXHUwNWVhIFx1MDVkNlx1MDVlOFx1MDVkZCAwLjUwIEEuIiwK
ICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAi
dGV4dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVl
OVx1MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKCspIFx1MDVkMFx1MDVkYyBCQVQrIFx1
MDVkMVx1MDVkMlx1MDVkMSB7bWljfS4gXHUwNWQwXHUwNWRkIFx1MDVkZVx1MDVkNVx1MDVkY1x1
MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIFx1MDVlMlx1MDVkM1x1MDVkOVx1MDVkOVx1
MDVkZiBcdTA1ZDFcdTA1ZDhcdTA1ZDVcdTA1ZTggXHUwNWRlXHUwNWQxXHUwNWQzXHUwNWQ5XHUw
NWU3XHUwNWQ0IFx1MDVlN1x1MDVkNVx1MDVkM1x1MDVkZVx1MDVlYSwgXHUwNWQ0XHUwNWU5XHUw
NWQwXHUwNWU4IFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNS4iLAogICAgICAgICAgIndhaXQiOiAi
bmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVk
NVx1MDVkOCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWU5XHUwNWRjIFx1MDVkNFx1MDVl
MVx1MDVlNFx1MDVlNyAoXHUyMjEyKSBcdTA1ZDBcdTA1ZGMgXHUwNWU0XHUwNWQzIEJBVFx1MjIx
MiBcdTA1ZDFcdTA1ZDJcdTA1ZDEge21pY30uIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAg
ICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAg
XHUwNWU5XHUwNWQ0XHUwNWRiXHUwNWQxXHUwNWRjIFx1MDVkNFx1MDVkN1x1MDVlYVx1MDVkNVx1
MDVkYSBcdTA1ZGVcdTA1ZDdcdTA1ZDFcdTA1ZTggXHUwNWQwXHUwNWVhIHttaWN9IFx1MDVkYy1C
Qi4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIsCiAgICAgICAgICAiY2FibGUiOiAiY3V0Igog
ICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRlXHUwNWQ1XHUwNWRj
XHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEI6IFx1MDVkN1x1MDVkNVx1MDVkMlx1MDVk
NCBcdTA1ZTJcdTA1ZGMgViBEQy4gXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkMFx1MDVkM1x1MDVk
NVx1MDVkZCBcdTA1ZTJcdTA1ZGMgQkFUKywgXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVlOVx1MDVk
N1x1MDVkNVx1MDVlOCBcdTA1ZTJcdTA1ZGMgQkFUXHUyMjEyIFx1MDVlOVx1MDVkYyB7bWljfS4i
LAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAg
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
ICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZTBcdTA1ZDcgXHUwNWQwXHUwNWVhIHttaWN9IDEgXHUw
NWRlXHUwNWQ4XHUwNWU4IFx1MDVkZS17ZG9uZ2xlfSwgXHUwNWU5XHUwNWUwXHUwNWQ5XHUwNWQ0
XHUwNWRkIFx1MDVlMlx1MDVkYyBcdTA1ZDRcdTA1ZTlcdTA1ZDVcdTA1ZGNcdTA1ZDdcdTA1ZGYs
IFx1MDVkMVx1MDVkY1x1MDVkOSBcdTA1ZDdcdTA1ZTRcdTA1ZTZcdTA1ZDlcdTA1ZGQgXHUwNWQx
XHUwNWQ5XHUwNWUwXHUwNWQ5XHUwNWQ0XHUwNWRkLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0
IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWU0XHUwNWU4XHUw
NWQ1XHUwNWQxIFx1MDVkNFx1MDVlMVx1MDVlN1x1MDVkNVx1MDVlNCBcdTA1ZDFcdTA1ZTJcdTA1
ZThcdTA1ZDVcdTA1ZTUgMTogXHUwNWQ0XHUwNWU3XHUwNWU2XHUwNWQ0IFx1MDVlMlx1MDVkYyBC
QVQrLCBcdTA1ZWFcdTA1ZTRcdTA1ZTFcdTA1ZTBcdTA1ZDlcdTA1ZWEgXHUwNWQ0XHUwNWQwXHUw
NWQzXHUwNWRlXHUwNWQ0IFx1MDVlMlx1MDVkYyBCQVRcdTIyMTIuIFx1MDVkNFx1MDVlNFx1MDVl
OFx1MDVkNVx1MDVkMSBcdTA1ZTJcdTA1ZGMgeDEgKFx1MDVkMFx1MDVkNSBcdTA1ZDRcdTA1ZDJc
dTA1ZDNcdTA1ZTggXHUwNWQxXHUwNWUxXHUwNWU3XHUwNWQ1XHUwNWU0IHgxMCBcdTA1ZDBcdTA1
ZGQgXHUwNWQ0XHUwNWU0XHUwNWU4XHUwNWQ1XHUwNWQxIFx1MDVlMlx1MDVkYyB4MTApLiIsCiAg
ICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRl
eHQiOiAiXHUwNWUyXHUwNWU4XHUwNWQ1XHUwNWU1IDE6IERDIGNvdXBsaW5nLCAxIFYvZGl2LiBc
dTA1ZTZcdTA1ZDlcdTA1ZTggXHUwNWQ0XHUwNWQ2XHUwNWRlXHUwNWRmOiAyIG1zL2Rpdi4iLAog
ICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0
ZXh0IjogIlx1MDVkOFx1MDVlOFx1MDVkOVx1MDVkMlx1MDVlODogXHUwNWUyXHUwNWU4XHUwNWQ1
XHUwNWU1IDEsIEZhbGxpbmcgKFx1MDVkOVx1MDVlOFx1MDVkOVx1MDVkM1x1MDVkNCksIFx1MDVl
OFx1MDVkZVx1MDVkNCAzLjcwIFYuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAg
fSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZGVcdTA1ZDdcdTA1ZTlc
dTA1ZDEgXHUwNWU5XHUwNWQ1XHUwNWRlXHUwNWU4IFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZDRc
dTA1ZDJcdTA1ZDNcdTA1ZThcdTA1ZDQgXHUwNWQxLXttaWN9LCBcdTA1ZGJcdTA1ZGEgXHUwNWU5
XHUwNWQwXHUwNWQ3XHUwNWU4XHUwNWQ5IFx1MDVkYlx1MDVkOVx1MDVkMVx1MDVkNVx1MDVkOSBc
dTA1ZDRcdTA1ZDVcdTA1ZDAgXHUwNWUyXHUwNWQ1XHUwNWRjXHUwNWQ0IFx1MDVkOVx1MDVlOVx1
MDVlOCBcdTA1ZGNcdTA1ZTlcdTA1ZDlcdTA1ZDNcdTA1ZDVcdTA1ZTguIiwKICAgICAgICAgICJ3
YWl0IjogIm5leHQiCiAgICAgICAgfQogICAgICBdLAogICAgICAiZWFjaCI6IFsKICAgICAgICB7
CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGJcdTA1ZDFcdTA1ZDQgXHUwNWQwXHUwNWVhIFx1MDVk
OVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcuIiwKICAg
ICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4
dCI6ICJcdTA1ZDRcdTA1ZGVcdTA1ZWFcdTA1ZGYgMyBcdTA1ZTlcdTA1ZTBcdTA1ZDlcdTA1ZDVc
dTA1ZWEgXHUwNWQ1XHUwNWRjXHUwNWQ3XHUwNWU1IFNpbmdsZSBcdTA1ZDFcdTA1ZTFcdTA1ZTdc
dTA1ZDVcdTA1ZTQuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAg
ICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZDNcdTA1ZGNcdTA1ZTcgXHUwNWQwXHUw
NWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1
ZTcuIFx1MDVkNFx1MDVkZVx1MDVkN1x1MDVlOVx1MDVkMSBcdTA1ZGVcdTA1ZDVcdTA1ZDNcdTA1
ZDMgXHUwNWRiXHUwNWRlXHUwNWQ0IFx1MDVkNlx1MDVkZVx1MDVkZiBcdTA1ZTJcdTA1ZDMgXHUw
NWU5LXtkb25nbGV9IFx1MDVlOVx1MDVkNVx1MDVkZVx1MDVlMiBcdTA1ZDBcdTA1ZWEge21pY30u
IiwKICAgICAgICAgICJ3YWl0IjogIm1pY19saW5rIgogICAgICAgIH0sCiAgICAgICAgewogICAg
ICAgICAgInRleHQiOiAiXHUwNWU3XHUwNWU4XHUwNWQwIFx1MDVkMVx1MDVlMVx1MDVlN1x1MDVk
NVx1MDVlNCBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUwXHUwNWU3XHUwNWQ1XHUwNWQzXHUwNWQ0
IFx1MDVkNFx1MDVlMFx1MDVkZVx1MDVkNVx1MDVkYlx1MDVkNCBcdTA1ZDFcdTA1ZDlcdTA1ZDVc
dTA1ZWFcdTA1ZTggXHUwNWQwXHUwNWQ3XHUwNWU4XHUwNWQ5IFx1MDVkNFx1MDVlMlx1MDVkY1x1
MDVkOVx1MDVkOVx1MDVkNCBcdTA1ZGMtMy45IFYuIFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkMyBc
dTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDQgXHUwNWQxLVZfc2FnLiBcdTA1ZDBcdTA1ZGQgXHUwNWQ0
XHUwNWUxXHUwNWU3XHUwNWQ1XHUwNWU0IFx1MDVkY1x1MDVkMCBcdTA1ZTBcdTA1ZWFcdTA1ZTRc
dTA1ZTEsIFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkMyAzLjcwIFx1MDVkNVx1MDVkMVx1MDVkNFx1
MDVlMlx1MDVlOFx1MDVkNVx1MDVlYSBcIlx1MDVkY1x1MDVkMCBcdTA1ZTBcdTA1ZWFcdTA1ZTRc
dTA1ZTFcIi4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAg
ICAgICJmaW5pc2giOiBbXQogICAgfSwKICAgIHsKICAgICAgImlkIjogInAwNC1zdHJlYW0tZHV0
eSIsCiAgICAgICJzdGFnZSI6IDEsCiAgICAgICJ0aXRsZSI6ICJcdTA1ZDZcdTA1ZThcdTA1ZGQ6
IFx1MDVkZVx1MDVkN1x1MDVkNVx1MDVkMVx1MDVlOCBcdTA1ZDFcdTA1ZGNcdTA1ZDkgXHUwNWQw
XHUwNWQ1XHUwNWQzXHUwNWQ5XHUwNWQ1IFx1MDVkZVx1MDVkNVx1MDVkYyBcdTA1ZTlcdTA1ZDlc
dTA1ZDNcdTA1ZDVcdTA1ZTggXHUwNWU4XHUwNWU2XHUwNWQ5XHUwNWUzIiwKICAgICAgIndoeSI6
ICJcdTA1ZGVcdTA1ZTRcdTA1ZThcdTA1ZDlcdTA1ZDMgXHUwNWQxXHUwNWQ5XHUwNWRmIFx1MDVk
ZVx1MDVkNCBcdTA1ZTlcdTA1ZTJcdTA1ZDVcdTA1ZGNcdTA1ZDQgXHUwNWRjXHUwNWQ0XHUwNWQ3
XHUwNWQ2XHUwNWQ5XHUwNWU3IFx1MDVlN1x1MDVkOVx1MDVlOVx1MDVkNVx1MDVlOCBcdTA1ZThc
dTA1ZDNcdTA1ZDlcdTA1ZDUgXHUwNWU0XHUwNWVhXHUwNWQ1XHUwNWQ3IFx1MDVkY1x1MDVkMVx1
MDVkOVx1MDVkZiBcdTA1ZGVcdTA1ZDQgXHUwNWU5XHUwNWUyXHUwNWQ1XHUwNWRjXHUwNWQ0IFx1
MDVkY1x1MDVlOVx1MDVkM1x1MDVlOCBcdTA1ZDBcdTA1ZDVcdTA1ZDNcdTA1ZDlcdTA1ZDUgXHUw
NWRiXHUwNWRjIFx1MDVkNFx1MDVkNlx1MDVkZVx1MDVkZi4gXHUwNWU3XHUwNWQ1XHUwNWQxXHUw
NWUyIFx1MDVkYlx1MDVkZVx1MDVkNCBcdTA1ZTlcdTA1ZDVcdTA1ZDVcdTA1ZDQgXHUwNWRjXHUw
NWUyXHUwNWU2XHUwNWQ1XHUwNWU4IFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTlcdTA1ZDlcdTA1
ZDNcdTA1ZDVcdTA1ZTggXHUwNWQxXHUwNWU5XHUwNWU3XHUwNWQ4LiIsCiAgICAgICJtb2RlIjog
InBvd2VyIiwKICAgICAgInJlY29yZCI6IHRydWUsCiAgICAgICJzZXR0bGVfcyI6IDE1LAogICAg
ICAiZ2VhciI6IFsKICAgICAgICAiXHUwNWUxXHUwNWU0XHUwNWU3IiwKICAgICAgICAiXHUwNWRl
XHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgKFx1MDVkNlx1MDVl
OFx1MDVkZCkiLAogICAgICAgICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVc
dTA1ZDhcdTA1ZTggQiAoXHUwNWRlXHUwNWVhXHUwNWQ3KSIKICAgICAgXSwKICAgICAgInNldHVw
IjogWwogICAgICAgICJcdTA1ZTFcdTA1ZTRcdTA1ZTcgMy45MCBWIFx1MDVkM1x1MDVlOFx1MDVk
YSBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSwgXHUw
NWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIgXHUwNWUyXHUw
NWRjIFx1MDVkNFx1MDVlNFx1MDVkM1x1MDVkOVx1MDVkZCwge2RvbmdsZX0gXHUwNWRlXHUwNWQ4
XHUwNWU4IFx1MDVkMFx1MDVkN1x1MDVkMy4iCiAgICAgIF0sCiAgICAgICJwYXJhbXMiOiB7CiAg
ICAgICAgImxpbmsiOiAiZXNwbm93IiwKICAgICAgICAicmF0ZSI6IDE2MDAwLAogICAgICAgICJj
b2RlYyI6ICJhZHBjbSIsCiAgICAgICAgImZyYW1lX21zIjogMjAsCiAgICAgICAgInR4cHdyIjog
MTQsCiAgICAgICAgImNwdSI6IDI0MCwKICAgICAgICAibGVkIjogMCwKICAgICAgICAic3JjIjog
InRvbmUiCiAgICAgIH0sCiAgICAgICJzd2VlcCI6IHsKICAgICAgICAia2V5IjogInN0cmVhbSIs
CiAgICAgICAgInZhbHVlcyI6IFsKICAgICAgICAgIDAsCiAgICAgICAgICAxCiAgICAgICAgXQog
ICAgICB9LAogICAgICAic3RlcF9zIjogMjAsCiAgICAgICJzaWduYWwiOiAibm9uZSIsCiAgICAg
ICJtZXRyaWNzIjogWwogICAgICAgICJrYnBzIiwKICAgICAgICAibG9zc19wY3QiLAogICAgICAg
ICJyc3NpX2F2ZyIKICAgICAgXSwKICAgICAgIm1hbnVhbCI6IFsKICAgICAgICAibUFfYXZnIiwK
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
ImN1dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVk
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
XSwKICAgICAgImZpbmlzaCI6IFtdCiAgICB9LAogICAgewogICAgICAiaWQiOiAicDA1LXNsZWVw
LWN1cnJlbnRzIiwKICAgICAgInN0YWdlIjogMSwKICAgICAgInRpdGxlIjogIlx1MDVkNlx1MDVl
OFx1MDVkZVx1MDVkOSBcdTA1ZTlcdTA1ZDlcdTA1ZTBcdTA1ZDQ6IGxpZ2h0IFx1MDVkZVx1MDVk
NVx1MDVkYyBkZWVwIiwKICAgICAgIndoeSI6ICJcdTA1ZGJcdTA1ZGVcdTA1ZDQge21pY30gXHUw
NWU2XHUwNWQ1XHUwNWU4XHUwNWRhIFx1MDVkYlx1MDVlOVx1MDVkNFx1MDVkNVx1MDVkMCBcdTA1
ZDlcdTA1ZTlcdTA1ZGYuIFx1MDVlN1x1MDVkNVx1MDVkMVx1MDVlMiBcdTA1ZGJcdTA1ZGVcdTA1
ZDQgXHUwNWQ2XHUwNWRlXHUwNWRmIFx1MDVkNFx1MDVkZVx1MDVlYVx1MDVlMFx1MDVkNCBcdTA1
ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZDQgXHUwNWUwXHUwNWQ1XHUwNWVhXHUwNWUwXHUwNWVh
IFx1MDVkNVx1MDVkMFx1MDVkZCBcdTA1ZTlcdTA1ZDVcdTA1ZDVcdTA1ZDQgXHUwNWRjXHUwNWQ5
XHUwNWU5XHUwNWQ1XHUwNWRmIFx1MDVkMVx1MDVkOVx1MDVkZiBcdTA1ZTlcdTA1ZDlcdTA1ZDNc
dTA1ZDVcdTA1ZThcdTA1ZDlcdTA1ZGQuIiwKICAgICAgIm1vZGUiOiAicG93ZXIiLAogICAgICAi
cmVjb3JkIjogZmFsc2UsCiAgICAgICJzZXR0bGVfcyI6IDUsCiAgICAgICJuZWVkc191c2JfdW5w
bHVnIjogdHJ1ZSwKICAgICAgImdlYXIiOiBbCiAgICAgICAgIlx1MDVlMVx1MDVlNFx1MDVlNyIs
CiAgICAgICAgIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVl
OCBBIChcdTA1ZDZcdTA1ZThcdTA1ZGQpIiwKICAgICAgICAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUw
NWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIgKFx1MDVkZVx1MDVlYVx1MDVkNykiLAogICAg
ICAgICJcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQyXHUwNWU5XHUwNWU4IFx1MDVlMlx1MDVkZCBc
dTA1ZWFcdTA1ZTRcdTA1ZTFcdTA1ZTBcdTA1ZDlcdTA1ZDVcdTA1ZWEgXHUwNWVhXHUwNWUwXHUw
NWQ5XHUwNWRmIgogICAgICBdLAogICAgICAic2V0dXAiOiBbCiAgICAgICAgIlx1MDVkZVx1MDVk
NVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIFx1MDVlMlx1MDVkYyBcdTAw
YjVBIFx1MDVkMVx1MDVkOFx1MDVkNVx1MDVlOCwgXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkMlx1
MDVlOVx1MDVlOCBcdTA1ZDFcdTA1ZGVcdTA1ZTdcdTA1ZDFcdTA1ZDlcdTA1ZGMgXHUwNWQwXHUw
NWRjXHUwNWQ5XHUwNWQ1LiBVU0IgXHUwNWRlXHUwNWUwXHUwNWQ1XHUwNWVhXHUwNWU3IFx1MDVk
MVx1MDVkNlx1MDVkZVx1MDVkZiBcdTA1ZDRcdTA1ZGVcdTA1ZDNcdTA1ZDlcdTA1ZDNcdTA1ZDQu
IgogICAgICBdLAogICAgICAicGFyYW1zIjogewogICAgICAgICJsaW5rIjogImVzcG5vdyIsCiAg
ICAgICAgInN0cmVhbSI6IDEsCiAgICAgICAgImxlZCI6IDAsCiAgICAgICAgImNwdSI6IDI0MAog
ICAgICB9LAogICAgICAic3dlZXAiOiB7CiAgICAgICAgImtleSI6ICJzbGVlcCIsCiAgICAgICAg
InZhbHVlcyI6IFsKICAgICAgICAgICJsaWdodDo5MCIsCiAgICAgICAgICAiZGVlcDo5MCIKICAg
ICAgICBdCiAgICAgIH0sCiAgICAgICJzdGVwX3MiOiA0MCwKICAgICAgInNpZ25hbCI6ICJub25l
IiwKICAgICAgIm1ldHJpY3MiOiBbCiAgICAgICAgInRlbXBfYyIKICAgICAgXSwKICAgICAgIm1h
bnVhbCI6IFsKICAgICAgICAidUFfc2xlZXAiLAogICAgICAgICJWIiwKICAgICAgICAibm90ZXMi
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
IHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZDdcdTA1ZDVcdTA1
ZDggXHUwNWQyXHUwNWU5XHUwNWU4OiBcdTA1ZWFcdTA1ZTRcdTA1ZTFcdTA1ZTBcdTA1ZDlcdTA1
ZWEgXHUwNWQwXHUwNWQ3XHUwNWVhIFx1MDVlMlx1MDVkYyBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUw
NWQ0XHUwNWU0XHUwNWRjXHUwNWQ1XHUwNWUxIFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1
ZTRcdTA1ZTcsIFx1MDVkNFx1MDVlOVx1MDVlMFx1MDVkOVx1MDVkOVx1MDVkNCBcdTA1ZTJcdTA1
ZGMgQkFUKy4gXHUwNWUyXHUwNWRiXHUwNWU5XHUwNWQ5XHUwNWQ1IFx1MDVkNFx1MDVkNlx1MDVl
OFx1MDVkZCBcdTA1ZTJcdTA1ZDVcdTA1ZDFcdTA1ZTggXHUwNWQxXHUwNWQyXHUwNWU5XHUwNWU4
IFx1MDVkNVx1MDVkY1x1MDVkMCBcdTA1ZDFcdTA1ZGVcdTA1ZDMuIiwKICAgICAgICAgICJ3YWl0
IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGJc
dTA1ZDFcdTA1ZDQgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBc
dTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUwNWRjXHUwNWU0XHUwNWUwXHUwNWQ5IFx1MDVkNFx1
MDVkN1x1MDVkY1x1MDVlNFx1MDVlYSBcdTA1ZDhcdTA1ZDVcdTA1ZDVcdTA1ZDcgKFx1MDVkZVx1
MDVlMlx1MDVkMVx1MDVlOCBcdTA1ZDhcdTA1ZDVcdTA1ZDVcdTA1ZDcgXHUwNWRlXHUwNWUwXHUw
NWVhXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZGVcdTA1ZDMgXHUwNWRjXHUwNWU4XHUw
NWQyXHUwNWUyKS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAg
IHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVk
ZVx1MDVkOFx1MDVlOCBBOiBcdTA1ZDRcdTA1ZTJcdTA1ZDFcdTA1ZTggXHUwNWQwXHUwNWVhIFx1
MDVkNFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDRcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUw
NWRjXHUwNWU5XHUwNWU3XHUwNWUyIFx1MDBiNUEgKFx1MDVkMFx1MDVkZCBcdTA1ZDlcdTA1ZTkg
XHUwNWU5XHUwNWU3XHUwNWUyIFx1MDVlMFx1MDVlNFx1MDVlOFx1MDVkMykgXHUwNWQ1XHUwNWUx
XHUwNWQ1XHUwNWQxXHUwNWQxIFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZDdcdTA1ZDVcdTA1ZDJc
dTA1ZDQgXHUwNWRjLVx1MDBiNUEgREMuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAg
ICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZDNcdTA1ZGNcdTA1
ZTcgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1
ZTFcdTA1ZTRcdTA1ZTcuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfQogICAg
ICBdLAogICAgICAiZWFjaCI6IFsKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDVc
dTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWQyXHUwNWU5XHUwNWU4IFx1MDVkZVx1MDVkN1x1
MDVkNVx1MDVkMVx1MDVlOC4gXHUwNWQ0XHUwNWQ1XHUwNWQwIFx1MDVkN1x1MDVkOVx1MDVkOVx1
MDVkMSBcdTA1ZGNcdTA1ZDRcdTA1ZDlcdTA1ZDVcdTA1ZWEgXHUwNWRlXHUwNWQ3XHUwNWQ1XHUw
NWQxXHUwNWU4IFx1MDVkYlx1MDVlOS17bWljfSBcdTA1ZTJcdTA1ZTguIiwKICAgICAgICAgICJ3
YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1
ZDFcdTA1ZTZcdTA1ZTJcdTA1ZDMgXHUwNWQ0XHUwNWQ2XHUwNWQ0IHttaWN9IFx1MDVkOVx1MDVk
OVx1MDVlOFx1MDVkM1x1MDVkZCBcdTA1ZGMtOTAgXHUwNWU5XHUwNWUwXHUwNWQ5XHUwNWQ1XHUw
NWVhLiBcdTA1ZGJcdTA1ZTlcdTA1ZWFcdTA1ZDVcdTA1ZTRcdTA1ZDlcdTA1ZTIgXHUwNWQ0XHUw
NWUxXHUwNWU0XHUwNWQ5XHUwNWU4XHUwNWQ0IFx1MDVkY1x1MDVkMFx1MDVkN1x1MDVkNVx1MDVl
OCwgXHUwNWQ0XHUwNWUxXHUwNWU4IFx1MDVkMFx1MDVlYSBcdTA1ZWFcdTA1ZTRcdTA1ZTFcdTA1
ZTBcdTA1ZDlcdTA1ZWEgXHUwNWQ0XHUwNWQyXHUwNWU5XHUwNWU4IFx1MDVkZS1CQVQrLiIsCiAg
ICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRl
eHQiOiAiXHUwNWQxXHUwNWQ2XHUwNWRlXHUwNWRmIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVkOVx1
MDVlOFx1MDVkNCAoNDAgXHUwNWU5XHUwNWUwXHUwNWQ5XHUwNWQ1XHUwNWVhKSBcdTA1ZTdcdTA1
ZThcdTA1ZDAgXHUwNWQwXHUwNWVhIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVk
ZVx1MDVkOFx1MDVlOCBBIFx1MDVkNVx1MDVkNlx1MDVkYlx1MDVkNVx1MDVlOCBcdTA1ZDBcdTA1
ZWEgXHUwNWQ0XHUwNWUyXHUwNWU4XHUwNWRhIFx1MDVkNFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVk
MSAoXHUwMGI1QSkuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAg
ICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDFcdTA1ZTFcdTA1ZDVcdTA1ZTMgXHUwNWQ0XHUw
NWUxXHUwNWU0XHUwNWQ5XHUwNWU4XHUwNWQ0IFx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZDBcdTA1
ZWEgXHUwNWQ0XHUwNWQyXHUwNWU5XHUwNWU4IFx1MDVkMVx1MDVkN1x1MDVkNlx1MDVlOFx1MDVk
NCwgXHUwNWQ1XHUwNWU4XHUwNWU3IFx1MDVkMFx1MDVkNiBcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1
ZDMgXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMlx1MDVlOFx1MDVkYS4gXHUwNWRiXHUwNWRhIHtt
aWN9IFx1MDVkOVx1MDVlYVx1MDVlMlx1MDVkNVx1MDVlOFx1MDVlOCBcdTA1ZDFcdTA1ZGNcdTA1
ZDkgXHUwNWRjXHUwNWQ0XHUwNWQ5XHUwNWVhXHUwNWU3XHUwNWUyLiIsCiAgICAgICAgICAid2Fp
dCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImZpbmlzaCI6IFsKICAgICAgICB7
CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWQy
XHUwNWU5XHUwNWU4IFx1MDVkZVx1MDVkN1x1MDVkNVx1MDVkMVx1MDVlOCBcdTA1ZDVcdTA1ZGJc
dTA1ZDFcdTA1ZDQgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBc
dTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAg
ICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1
ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQTogXHUwNWQ0XHUwNWQ3XHUwNWQ2XHUwNWU4IFx1
MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQ0XHUwNWQwXHUwNWQzXHUw
NWQ1XHUwNWRkIFx1MDVkY1x1MDVlOVx1MDVlN1x1MDVlMiBtQSBcdTA1ZDVcdTA1ZDRcdTA1ZDdc
dTA1ZDVcdTA1ZDJcdTA1ZDQgXHUwNWRjLW1BIERDLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0
IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWUxXHUw
NWU4IFx1MDVkMFx1MDVlYSBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQ0XHUwNWQyXHUwNWU5XHUw
NWU4IFx1MDVkNVx1MDVkNFx1MDVkM1x1MDVkY1x1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUw
NWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNy4iLAogICAgICAg
ICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0KICAgIH0sCiAgICB7CiAgICAgICJp
ZCI6ICJwMDYtYmF0LXZzLXVzYi1wYXRoIiwKICAgICAgInN0YWdlIjogMSwKICAgICAgInRpdGxl
IjogIlx1MDVkZVx1MDVlMVx1MDVkY1x1MDVkNVx1MDVkYyBcdTA1ZDRcdTA1ZDZcdTA1ZTBcdTA1
ZDQ6IEJBVCBcdTA1ZGVcdTA1ZDVcdTA1ZGMgVVNCIDUgViIsCiAgICAgICJ3aHkiOiAiXHUwNWQ0
XHUwNWRlXHUwNWQ4XHUwNWUyXHUwNWRmIFx1MDVkNVx1MDVkNFx1MDVkZVx1MDVkNVx1MDVkNVx1
MDVlMVx1MDVlYSBcdTA1ZGVcdTA1ZWFcdTA1ZTBcdTA1ZDRcdTA1ZDJcdTA1ZDlcdTA1ZGQgXHUw
NWQwXHUwNWQ3XHUwNWU4XHUwNWVhIFx1MDVkYlx1MDVlOVx1MDVkZVx1MDVkNlx1MDVkOVx1MDVl
MFx1MDVkOVx1MDVkZCBcdTA1ZGUtVVNCLiBcdTA1ZGVcdTA1ZTlcdTA1ZDVcdTA1ZDVcdTA1ZDQg
XHUwNWU2XHUwNWU4XHUwNWQ5XHUwNWRiXHUwNWQ0IFx1MDVkNVx1MDVlOFx1MDVlNlx1MDVlNFx1
MDVlYSBcdTA1ZThcdTA1ZTJcdTA1ZTkgXHUwNWQxXHUwNWU5XHUwNWUwXHUwNWQ5IFx1MDVkNFx1
MDVkZVx1MDVlMVx1MDVkY1x1MDVkNVx1MDVkY1x1MDVkOVx1MDVkZCwgXHUwNWQ1XHUwNWU3XHUw
NWQ1XHUwNWQxXHUwNWUyIFx1MDVkMFx1MDVkZCBcdTA1ZDRcdTA1ZDZcdTA1ZTBcdTA1ZWEgVVNC
IFx1MDVkZVx1MDVkYlx1MDVlMFx1MDVkOVx1MDVlMVx1MDVkNCBcdTA1ZThcdTA1ZTJcdTA1ZTkg
XHUwNWRjXHUwNWQwXHUwNWQ1XHUwNWQzXHUwNWQ5XHUwNWQ1LiIsCiAgICAgICJtb2RlIjogInJh
ZGlvIiwKICAgICAgInJlY29yZCI6IHRydWUsCiAgICAgICJzZXR0bGVfcyI6IDUsCiAgICAgICJn
ZWFyIjogWwogICAgICAgICJcdTA1ZTFcdTA1ZTRcdTA1ZTciLAogICAgICAgICJcdTA1ZGVcdTA1
ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSAoXHUwNWQ2XHUwNWU4XHUw
NWRkKSIsCiAgICAgICAgIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVk
OFx1MDVlOCBCIChcdTA1ZGVcdTA1ZWFcdTA1ZDcpIiwKICAgICAgICAiXHUwNWRlXHUwNWQzIFx1
MDVkNlx1MDVlOFx1MDVkZCBVU0IgKFVTQiB0ZXN0ZXIpIiwKICAgICAgICAiXHUwNWRiXHUwNWQx
XHUwNWRjIFVTQiBcdTA1ZThcdTA1ZDJcdTA1ZDlcdTA1ZGMiCiAgICAgIF0sCiAgICAgICJzZXR1
cCI6IFsKICAgICAgICAiXHUwNWU2XHUwNWUyXHUwNWQzIFx1MDVlOFx1MDVkMFx1MDVlOVx1MDVk
NVx1MDVkZjogXHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVlMlx1MDVkYyBCQVQuIFx1MDVlNlx1MDVl
Mlx1MDVkMyBcdTA1ZTlcdTA1ZTBcdTA1ZDk6IFx1MDVkYlx1MDVkMVx1MDVkYyBVU0IgXHUwNWU4
XHUwNWQyXHUwNWQ5XHUwNWRjIFx1MDVkM1x1MDVlOFx1MDVkYSBcdTA1ZGVcdTA1ZDMgVVNCLiB7
ZG9uZ2xlfSAzIFx1MDVkZVx1MDVkOFx1MDVlOC4iCiAgICAgIF0sCiAgICAgICJwYXJhbXMiOiB7
CiAgICAgICAgImxpbmsiOiAiZXNwbm93IiwKICAgICAgICAicmF0ZSI6IDE2MDAwLAogICAgICAg
ICJjb2RlYyI6ICJwY20xNiIsCiAgICAgICAgImZyYW1lX21zIjogMjAsCiAgICAgICAgInR4cHdy
IjogMTQsCiAgICAgICAgInNyYyI6ICJtaWMiLAogICAgICAgICJnYWluIjogMTIKICAgICAgfSwK
ICAgICAgInN3ZWVwIjogbnVsbCwKICAgICAgIm1hbnVhbF9zd2VlcCI6IHsKICAgICAgICAiZmll
bGQiOiAibm90ZXMiLAogICAgICAgICJ2YWx1ZXMiOiBbCiAgICAgICAgICAiXHUwNWUxXHUwNWQ1
XHUwNWRjXHUwNWRjXHUwNWQ0OiBcdTA1ZTFcdTA1ZTRcdTA1ZTcgMy45MCBWIFx1MDVlMlx1MDVk
YyBCQVQiLAogICAgICAgICAgIlVTQjogXHUwNWRiXHUwNWQxXHUwNWRjIFx1MDVlOFx1MDVkMlx1
MDVkOVx1MDVkYyA1IFYiCiAgICAgICAgXQogICAgICB9LAogICAgICAic3RlcF9zIjogMjAsCiAg
ICAgICJzaWduYWwiOiAic2lsZW5jZSIsCiAgICAgICJtZXRyaWNzIjogWwogICAgICAgICJmbG9v
cl9kYmZzIiwKICAgICAgICAibGV2ZWxfZGJmcyIsCiAgICAgICAgInBlYWtfZGJmcyIsCiAgICAg
ICAgImxvc3NfcGN0IgogICAgICBdLAogICAgICAibWFudWFsIjogWwogICAgICAgICJtQV9hdmci
LAogICAgICAgICJWIiwKICAgICAgICAibm90ZXMiCiAgICAgIF0sCiAgICAgICJwcmVwIjogWwog
ICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVlMFx1MDVlYVx1MDVlNyBcdTA1ZDBcdTA1
ZWEgXHUwNWRiXHUwNWQxXHUwNWRjIFx1MDVkNC1VU0IgXHUwNWRlLXttaWN9LiIsCiAgICAgICAg
ICAid2FpdCI6ICJtaWNfdXNiX29mZiIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0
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
ICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZTBcdTA1ZDcgXHUwNWQwXHUwNWVh
IHttaWN9IDMgXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkZS17ZG9uZ2xlfSBcdTA1ZTJcdTA1ZGMg
XHUwNWUxXHUwNWU0XHUwNWQ1XHUwNWQyLCBcdTA1ZTdcdTA1ZDUgXHUwNWU4XHUwNWQwXHUwNWQ5
XHUwNWQ5XHUwNWQ0IFx1MDVkMVx1MDVkOVx1MDVlMFx1MDVkOVx1MDVkNFx1MDVkZC4iLAogICAg
ICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0
IjogIlx1MDVkNFx1MDVkM1x1MDVkY1x1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUw
NWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNy4iLAogICAgICAgICAgIndh
aXQiOiAibWljX2xpbmsiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJc
dTA1ZGJcdTA1ZDFcdTA1ZDQgXHUwNWRlXHUwNWQ2XHUwNWQyXHUwNWRmIFx1MDVkNVx1MDVkZVx1
MDVkMFx1MDVkNVx1MDVkNVx1MDVlOFx1MDVlOCwgXHUwNWQ0XHUwNWU5XHUwNWVhXHUwNWU3IFx1
MDVkNFx1MDVlYVx1MDVlOFx1MDVkMFx1MDVkNVx1MDVlYSBcdTA1ZDEtQkIsIFx1MDVkNVx1MDVk
MFx1MDVkYyBcdTA1ZWFcdTA1ZDNcdTA1ZDFcdTA1ZTggXHUwNWQxXHUwNWQ2XHUwNWRlXHUwNWRm
IFx1MDVkNFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkOFx1MDVkNC4iLAogICAgICAgICAgIndhaXQi
OiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJlYWNoIjogWwogICAgICAgIHsKICAg
ICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVkNlx1MDVlMFx1MDVkNCBcdTA1ZDFcdTA1ZTZcdTA1
ZTJcdTA1ZDMgXHUwNWQ0XHUwNWQ2XHUwNWQ0OiB7dmFsdWV9LiIsCiAgICAgICAgICAid2FpdCI6
ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQxXHUw
NWU2XHUwNWUyXHUwNWQzIFwiVVNCXCIgXHUwNWQxXHUwNWRjXHUwNWQxXHUwNWQzOiBcdTA1ZGJc
dTA1ZDFcdTA1ZDQgXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZDVc
dTA1ZTBcdTA1ZWFcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVkN1x1MDVkNVx1MDVkOFx1
MDVkOVx1MDVkZCBcdTA1ZGUtQkFUKyBcdTA1ZDUtQkFUXHUyMjEyLiBcdTA1ZDFcdTA1ZTZcdTA1
ZTJcdTA1ZDMgXCJcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZDRcIiBcdTA1ZDNcdTA1ZGNc
dTA1ZDIuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAg
ICAgICAgICAidGV4dCI6ICJcdTA1ZDFcdTA1ZTZcdTA1ZTJcdTA1ZDMgXCJVU0JcIiBcdTA1ZDFc
dTA1ZGNcdTA1ZDFcdTA1ZDM6IFx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZDBcdTA1ZWEge21pY30g
XHUwNWQxXHUwNWRiXHUwNWQxXHUwNWRjIFVTQiBcdTA1ZThcdTA1ZDJcdTA1ZDlcdTA1ZGMgXHUw
NWQzXHUwNWU4XHUwNWRhIFx1MDVkZVx1MDVkMyBcdTA1ZDQtVVNCIFx1MDVkY1x1MDVkZVx1MDVk
OFx1MDVlMlx1MDVkZiBcdTA1ZDBcdTA1ZDUgXHUwNWRjLUJCLiBcdTA1ZDFcdTA1ZTZcdTA1ZTJc
dTA1ZDMgXCJcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZDRcIiBcdTA1ZDVcdTA1ZDNcdTA1
ZDAgXHUwNWU5XHUwNWQwXHUwNWQ5XHUwNWRmIFx1MDVkYlx1MDVkMVx1MDVkYyBVU0IuIiwKICAg
ICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4
dCI6ICJcdTA1ZDRcdTA1ZGVcdTA1ZWFcdTA1ZGYgXHUwNWU5LXtkb25nbGV9IFx1MDVkOVx1MDVl
OVx1MDVkZVx1MDVlMiBcdTA1ZDBcdTA1ZWEge21pY30uIiwKICAgICAgICAgICJ3YWl0IjogIm1p
Y19saW5rIgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQxXHUw
NWQ2XHUwNWRlXHUwNWRmIFx1MDVkNFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkOFx1MDVkNCBcdTA1
ZTdcdTA1ZThcdTA1ZDAgXHUwNWQ2XHUwNWU4XHUwNWRkOiBcdTA1ZGVcdTA1ZGVcdTA1ZDVcdTA1
ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZDFcdTA1ZTZcdTA1ZTJcdTA1
ZDMgXCJcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZDRcIiwgXHUwNWRlXHUwNWRlXHUwNWQz
IFx1MDVkNC1VU0IgXHUwNWQxXHUwNWU2XHUwNWUyXHUwNWQzIFwiVVNCXCIuIFx1MDVkNFx1MDVl
N1x1MDVkY1x1MDVkMyBtQSBcdTA1ZDVcdTA1ZGVcdTA1ZWFcdTA1ZDcuIiwKICAgICAgICAgICJ3
YWl0IjogIm5leHQiCiAgICAgICAgfQogICAgICBdLAogICAgICAiZmluaXNoIjogWwogICAgICAg
IHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVlMFx1MDVlYVx1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUw
NWRiXHUwNWQxXHUwNWRjIFx1MDVkNC1VU0IgXHUwNWQ0XHUwNWU4XHUwNWQyXHUwNWQ5XHUwNWRj
IFx1MDVkZS17bWljfS4iLAogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vZmYiCiAgICAgICAg
fSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZDdcdTA1ZDZcdTA1ZTgg
XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZDNcdTA1ZThcdTA1ZGEg
XHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgXHUwNWQw
XHUwNWRjIEJBVCsvQkFUXHUyMjEyIFx1MDVkNVx1MDVkNFx1MDVkM1x1MDVkY1x1MDVlNyBcdTA1
ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDUuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAg
fQogICAgICBdLAogICAgICAibmVlZHNfZ2VhciI6ICJcdTA1ZGVcdTA1ZDMgVVNCIChVU0IgdGVz
dGVyKSIKICAgIH0sCiAgICB7CiAgICAgICJpZCI6ICJtMDEtc2VsZi1ub2lzZSIsCiAgICAgICJz
dGFnZSI6IDIsCiAgICAgICJ0aXRsZSI6ICJcdTA1ZThcdTA1ZTJcdTA1ZTkgXHUwNWUyXHUwNWU2
XHUwNWRlXHUwNWQ5IFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZGVcdTA1ZDlcdTA1ZTdcdTA1ZThc
dTA1ZDVcdTA1ZTRcdTA1ZDVcdTA1ZGYiLAogICAgICAid2h5IjogIlx1MDVlOFx1MDVlNlx1MDVl
NFx1MDVlYSBcdTA1ZDRcdTA1ZThcdTA1ZTJcdTA1ZTkgXHUwNWU5XHUwNWRjIFx1MDVkNFx1MDVk
ZVx1MDVkOVx1MDVlN1x1MDVlOFx1MDVkNVx1MDVlNFx1MDVkNVx1MDVkZiBcdTA1ZDFcdTA1ZDdc
dTA1ZDNcdTA1ZTggXHUwNWU5XHUwNWU3XHUwNWQ4LiBcdTA1ZDZcdTA1ZDQgXHUwNWQ0XHUwNWQy
XHUwNWQxXHUwNWQ1XHUwNWRjIFx1MDVkNFx1MDVlYVx1MDVkN1x1MDVlYVx1MDVkNVx1MDVkZiBc
dTA1ZGNcdTA1ZGJcdTA1ZGMgU05SIFx1MDVlOVx1MDVlMFx1MDVkZVx1MDVkM1x1MDVkNVx1MDVk
MyBcdTA1ZDBcdTA1ZDdcdTA1ZTggXHUwNWRiXHUwNWRhLiIsCiAgICAgICJtb2RlIjogInVzYiIs
CiAgICAgICJyZWNvcmQiOiB0cnVlLAogICAgICAic2V0dGxlX3MiOiAyLAogICAgICAiZ2VhciI6
IFsKICAgICAgICAiXHUwNWUxXHUwNWU0XHUwNWQ1XHUwNWQyIFx1MDVkMFx1MDVkNSBcdTA1ZGVc
dTA1ZDJcdTA1ZDFcdTA1ZWEiCiAgICAgIF0sCiAgICAgICJzZXR1cCI6IFsKICAgICAgICAie21p
Y30gXHUwNWQxLVVTQiwgXHUwNWU4XHUwNWQzXHUwNWQ5XHUwNWQ1IFx1MDVkYlx1MDVkMVx1MDVk
NVx1MDVkOSwgXHUwNWQ3XHUwNWQzXHUwNWU4IFx1MDVlOVx1MDVlN1x1MDVkOC4iCiAgICAgIF0s
CiAgICAgICJwYXJhbXMiOiB7CiAgICAgICAgImxpbmsiOiAidXNiIiwKICAgICAgICAic3JjIjog
Im1pYyIsCiAgICAgICAgInJhdGUiOiAxNjAwMCwKICAgICAgICAiY29kZWMiOiAicGNtMTYiLAog
ICAgICAgICJmcmFtZV9tcyI6IDIwLAogICAgICAgICJnYWluIjogMTIsCiAgICAgICAgInJhZGlv
IjogMAogICAgICB9LAogICAgICAic3dlZXAiOiBudWxsLAogICAgICAic3RlcF9zIjogMTUsCiAg
ICAgICJzaWduYWwiOiAic2lsZW5jZSIsCiAgICAgICJtZXRyaWNzIjogWwogICAgICAgICJmbG9v
cl9kYmZzIiwKICAgICAgICAibGV2ZWxfZGJmcyIsCiAgICAgICAgInBlYWtfZGJmcyIsCiAgICAg
ICAgImRjIgogICAgICBdLAogICAgICAibWFudWFsIjogWwogICAgICAgICJub3RlcyIKICAgICAg
XSwKICAgICAgInByZXAiOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ1XHUw
NWQzXHUwNWQwIFx1MDVlOVx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZGVcdTA1ZDZcdTA1
ZDlcdTA1ZGYgXHUwNWQwXHUwNWVhIHttaWN9OiAzLjkwIFYsIFx1MDVkNFx1MDVkMlx1MDVkMVx1
MDVkY1x1MDVkNCAwLjUwIEEsIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVkNCBcdTA1ZDNc
dTA1ZDVcdTA1ZGNcdTA1ZTdcdTA1ZWEsIFx1MDVkN1x1MDVkNVx1MDVkOFx1MDVkOVx1MDVkZCBc
dTA1ZTJcdTA1ZGMgQkFUKy9CQVRcdTIyMTIuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiLAog
ICAgICAgICAgImNhYmxlIjogImN1dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0
ZXh0IjogIlx1MDVkNVx1MDVkM1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZGJcdTA1ZDFcdTA1ZGMg
XHUwNWQ0XHUwNWQ3XHUwNWVhXHUwNWQ1XHUwNWRhIFx1MDVkZVx1MDVkN1x1MDVkMVx1MDVlOCBc
dTA1ZDBcdTA1ZWEge21pY30gXHUwNWRjLUJCLiIsCiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNi
X29uIiwKICAgICAgICAgICJjYWJsZSI6ICJjdXQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAg
ICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDFcdTA1ZTggXHUwNWQwXHUwNWVhIHttaWN9IFx1MDVk
MVx1MDVkYlx1MDVkMVx1MDVkYyBVU0IgXHUwNWRjLUJCLiIsCiAgICAgICAgICAid2FpdCI6ICJt
aWNfdXNiX29uIiwKICAgICAgICAgICJjYWJsZSI6ICJyZWd1bGFyIgogICAgICAgIH0sCiAgICAg
ICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWUwXHUwNWQ3IFx1MDVkMFx1MDVlYSB7
bWljfSBcdTA1ZTJcdTA1ZGMgXHUwNWUxXHUwNWU0XHUwNWQ1XHUwNWQyIFx1MDVkMFx1MDVkNSBc
dTA1ZGVcdTA1ZDJcdTA1ZDFcdTA1ZWEgXHUwNWRlXHUwNWU3XHUwNWQ1XHUwNWU0XHUwNWRjXHUw
NWVhLCBcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWQ0XHUwNWRlXHUwNWQ5XHUwNWU3XHUwNWU4XHUw
NWQ1XHUwNWU0XHUwNWQ1XHUwNWRmIFx1MDVkYlx1MDVkY1x1MDVlNFx1MDVkOSBcdTA1ZGVcdTA1
ZTJcdTA1ZGNcdTA1ZDQuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAg
ICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGJcdTA1ZDFcdTA1ZDQgXHUwNWRlXHUwNWQ2
XHUwNWQyXHUwNWRmIFx1MDVkNVx1MDVkZVx1MDVkMFx1MDVkNVx1MDVkNVx1MDVlOFx1MDVlOCwg
XHUwNWQ0XHUwNWU5XHUwNWVhXHUwNWU3IFx1MDVkNFx1MDVlYVx1MDVlOFx1MDVkMFx1MDVkNVx1
MDVlYSBcdTA1ZDEtQkIsIFx1MDVkNVx1MDVkMFx1MDVkYyBcdTA1ZWFcdTA1ZDNcdTA1ZDFcdTA1
ZTggXHUwNWQxXHUwNWQ2XHUwNWRlXHUwNWRmIFx1MDVkNFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVk
OFx1MDVkNC4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAg
ICAgICJlYWNoIjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkY1x1MDVkN1x1
MDVlNSBcIlx1MDVkNFx1MDVkMVx1MDVkMFwiIFx1MDVkNVx1MDVlOVx1MDVkZVx1MDVkNVx1MDVl
OCBcdTA1ZTJcdTA1ZGMgXHUwNWU5XHUwNWU3XHUwNWQ4IDE1IFx1MDVlOVx1MDVlMFx1MDVkOVx1
MDVkNVx1MDVlYS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0s
CiAgICAgICJmaW5pc2giOiBbXQogICAgfSwKICAgIHsKICAgICAgImlkIjogIm0wMi1nYWluLWNs
aXBwaW5nIiwKICAgICAgInN0YWdlIjogMiwKICAgICAgInRpdGxlIjogIlx1MDVkNFx1MDVkMlx1
MDVkMVx1MDVlOCBcdTA1ZDNcdTA1ZDlcdTA1ZDJcdTA1ZDlcdTA1ZDhcdTA1ZGNcdTA1ZDksIFx1
MDVlOFx1MDVkNVx1MDVkNVx1MDVkOVx1MDVkNCBcdTA1ZDUtREMiLAogICAgICAid2h5IjogIlx1
MDVkZVx1MDVkNVx1MDVlNlx1MDVkMCBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWQ0XHUwNWQyXHUw
NWQxXHUwNWU4IFx1MDVlOVx1MDVkMVx1MDVkNSBcdTA1ZDRcdTA1ZDhcdTA1ZDVcdTA1ZGYgXHUw
NWQ3XHUwNWQ2XHUwNWU3IFx1MDVkNVx1MDVkMVx1MDVlOFx1MDVkNVx1MDVlOCBcdTA1ZDFcdTA1
ZGNcdTA1ZDkgXHUwNWU4XHUwNWQ1XHUwNWQ1XHUwNWQ5XHUwNWQ0LiBcdTA1ZTdcdTA1ZDVcdTA1
ZDFcdTA1ZTIgXHUwNWQwXHUwNWVhIFx1MDVlMlx1MDVlOFx1MDVkYSBcdTA1ZDQtZ2FpbiBcdTA1
ZGNcdTA1ZGJcdTA1ZGMgXHUwNWU5XHUwNWQwXHUwNWU4IFx1MDVkNFx1MDVkMVx1MDVkM1x1MDVk
OVx1MDVlN1x1MDVkNVx1MDVlYS4iLAogICAgICAibW9kZSI6ICJ1c2IiLAogICAgICAicmVjb3Jk
IjogdHJ1ZSwKICAgICAgInNldHRsZV9zIjogMiwKICAgICAgImdlYXIiOiBbCiAgICAgICAgIlx1
MDVlOFx1MDVkZVx1MDVlN1x1MDVkNVx1MDVkYyBcdTA1ZTlcdTA1ZGMgQkIiLAogICAgICAgICJc
dTA1ZTFcdTA1ZThcdTA1ZDJcdTA1ZGMiCiAgICAgIF0sCiAgICAgICJzZXR1cCI6IFsKICAgICAg
ICAie21pY30gXHUwNWQxLVVTQiwgMzAgXHUwNWUxXCJcdTA1ZGUgXHUwNWRlXHUwNWQ1XHUwNWRj
IFx1MDVkNFx1MDVlOFx1MDVkZVx1MDVlN1x1MDVkNVx1MDVkYyBcdTA1ZTlcdTA1ZGMgQkIuIgog
ICAgICBdLAogICAgICAicGFyYW1zIjogewogICAgICAgICJsaW5rIjogInVzYiIsCiAgICAgICAg
InNyYyI6ICJtaWMiLAogICAgICAgICJyYXRlIjogMTYwMDAsCiAgICAgICAgImNvZGVjIjogInBj
bTE2IiwKICAgICAgICAiZnJhbWVfbXMiOiAyMCwKICAgICAgICAicmFkaW8iOiAwCiAgICAgIH0s
CiAgICAgICJzd2VlcCI6IHsKICAgICAgICAia2V5IjogImdhaW4iLAogICAgICAgICJ2YWx1ZXMi
OiBbCiAgICAgICAgICAwLAogICAgICAgICAgNiwKICAgICAgICAgIDEyLAogICAgICAgICAgMTgs
CiAgICAgICAgICAyNCwKICAgICAgICAgIDMwCiAgICAgICAgXQogICAgICB9LAogICAgICAic3Rl
cF9zIjogOCwKICAgICAgInNpZ25hbCI6ICJ0b25lMWsiLAogICAgICAibWV0cmljcyI6IFsKICAg
ICAgICAibGV2ZWxfZGJmcyIsCiAgICAgICAgInBlYWtfZGJmcyIsCiAgICAgICAgImNsaXAiLAog
ICAgICAgICJzbnJfZGIiLAogICAgICAgICJ0aGRfcGN0IiwKICAgICAgICAiZGMiCiAgICAgIF0s
CiAgICAgICJtYW51YWwiOiBbCiAgICAgICAgInJhdGluZyIsCiAgICAgICAgIm5vdGVzIgogICAg
ICBdLAogICAgICAicHJlcCI6IFsKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDVc
dTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVkZVx1MDVkNlx1
MDVkOVx1MDVkZiBcdTA1ZDBcdTA1ZWEge21pY306IDMuOTAgViwgXHUwNWQ0XHUwNWQyXHUwNWQx
XHUwNWRjXHUwNWQ0IDAuNTAgQSwgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWQ0IFx1MDVk
M1x1MDVkNVx1MDVkY1x1MDVlN1x1MDVlYSwgXHUwNWQ3XHUwNWQ1XHUwNWQ4XHUwNWQ5XHUwNWRk
IFx1MDVlMlx1MDVkYyBCQVQrL0JBVFx1MjIxMi4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIs
CiAgICAgICAgICAiY2FibGUiOiAiY3V0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAg
InRleHQiOiAiXHUwNWQ1XHUwNWQzXHUwNWQwIFx1MDVlOVx1MDVkNFx1MDVkYlx1MDVkMVx1MDVk
YyBcdTA1ZDRcdTA1ZDdcdTA1ZWFcdTA1ZDVcdTA1ZGEgXHUwNWRlXHUwNWQ3XHUwNWQxXHUwNWU4
IFx1MDVkMFx1MDVlYSB7bWljfSBcdTA1ZGMtQkIuIiwKICAgICAgICAgICJ3YWl0IjogIm1pY191
c2Jfb24iLAogICAgICAgICAgImNhYmxlIjogImN1dCIKICAgICAgICB9LAogICAgICAgIHsKICAg
ICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZDBcdTA1ZWEge21pY30gXHUw
NWQxXHUwNWRiXHUwNWQxXHUwNWRjIFVTQiBcdTA1ZGMtQkIuIiwKICAgICAgICAgICJ3YWl0Ijog
Im1pY191c2Jfb24iLAogICAgICAgICAgImNhYmxlIjogInJlZ3VsYXIiCiAgICAgICAgfSwKICAg
ICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZTBcdTA1ZDcgXHUwNWQwXHUwNWVh
IHttaWN9IDMwIFx1MDVlMVwiXHUwNWRlIFx1MDVkZVx1MDVkNVx1MDVkYyBcdTA1ZDRcdTA1ZThc
dTA1ZGVcdTA1ZTdcdTA1ZDVcdTA1ZGMgXHUwNWU5XHUwNWRjIEJCLCBcdTA1ZDdcdTA1ZDVcdTA1
ZTggXHUwNWQ0XHUwNWRlXHUwNWQ5XHUwNWU3XHUwNWU4XHUwNWQ1XHUwNWU0XHUwNWQ1XHUwNWRm
IFx1MDVlNFx1MDVkNVx1MDVlMFx1MDVkNCBcdTA1ZGNcdTA1ZThcdTA1ZGVcdTA1ZTdcdTA1ZDVc
dTA1ZGMuIFx1MDVlMlx1MDVkNVx1MDVlNlx1MDVkZVx1MDVlYSBCQiBcdTA1ZTJcdTA1ZGMgNTAl
LCBcdTA1ZDVcdTA1ZDBcdTA1ZGMgXHUwNWVhXHUwNWU5XHUwNWUwXHUwNWQ0IFx1MDVkMFx1MDVk
NVx1MDVlYVx1MDVkNCBcdTA1ZTJcdTA1ZDMgXHUwNWUxXHUwNWQ1XHUwNWUzIFx1MDVkNFx1MDVk
MVx1MDVkM1x1MDVkOVx1MDVlN1x1MDVkNC4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAg
ICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkZVx1MDVlMlx1MDVkYlx1
MDVlOVx1MDVkOVx1MDVkNSBcdTA1ZDBcdTA1ZGMgXHUwNWVhXHUwNWQ2XHUwNWQ5XHUwNWQ2IFx1
MDVkM1x1MDVkMVx1MDVlOCBcdTA1ZTJcdTA1ZDMgXHUwNWUxXHUwNWQ1XHUwNWUzIFx1MDVkNFx1
MDVkMVx1MDVkM1x1MDVkOVx1MDVlN1x1MDVkNC4gXHUwNWRjXHUwNWQ3XHUwNWU1IFwiXHUwNWQ0
XHUwNWQxXHUwNWQwXCIuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfQogICAg
ICBdLAogICAgICAiZmluaXNoIjogW10KICAgIH0sCiAgICB7CiAgICAgICJpZCI6ICJtMDMtbWF4
LWxldmVsIiwKICAgICAgInN0YWdlIjogMiwKICAgICAgInRpdGxlIjogIlx1MDVlOFx1MDVkZVx1
MDVkNCBcdTA1ZGVcdTA1ZTdcdTA1ZTFcdTA1ZDlcdTA1ZGVcdTA1ZGNcdTA1ZDlcdTA1ZWEgXHUw
NWRjXHUwNWU0XHUwNWUwXHUwNWQ5IFx1MDVlMlx1MDVkOVx1MDVkNVx1MDVkNVx1MDVlYSIsCiAg
ICAgICJ3aHkiOiAiXHUwNWRiXHUwNWRlXHUwNWQ0IFx1MDVlN1x1MDVlOFx1MDVkNVx1MDVkMSBc
dTA1ZDVcdTA1ZDdcdTA1ZDZcdTA1ZTcgXHUwNWQwXHUwNWU0XHUwNWU5XHUwNWU4IFx1MDVkY1x1
MDVkNFx1MDVlOVx1MDVkZVx1MDVkOVx1MDVlMiBcdTA1ZGNcdTA1ZGVcdTA1ZDlcdTA1ZTdcdTA1
ZThcdTA1ZDVcdTA1ZTRcdTA1ZDVcdTA1ZGYgXHUwNWQxXHUwNWQ0XHUwNWQyXHUwNWQxXHUwNWU4
IDAgXHUwNWRjXHUwNWU0XHUwNWUwXHUwNWQ5IFx1MDVlOVx1MDVkNFx1MDVkNVx1MDVkMCBcdTA1
ZGVcdTA1ZWFcdTA1ZTJcdTA1ZDVcdTA1ZDVcdTA1ZWEuIFx1MDVlN1x1MDVkNVx1MDVkMVx1MDVl
MiBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWRlXHUwNWU4XHUwNWQ3XHUwNWU3IFx1MDVkNFx1MDVk
ZVx1MDVkOVx1MDVlMFx1MDVkOVx1MDVkZVx1MDVkY1x1MDVkOSBcdTA1ZGVcdTA1ZDRcdTA1ZTRc
dTA1ZDQuIiwKICAgICAgIm1vZGUiOiAidXNiIiwKICAgICAgInJlY29yZCI6IHRydWUsCiAgICAg
ICJzZXR0bGVfcyI6IDIsCiAgICAgICJnZWFyIjogWwogICAgICAgICJcdTA1ZThcdTA1ZGVcdTA1
ZTdcdTA1ZDVcdTA1ZGMgXHUwNWU5XHUwNWRjIEJCIiwKICAgICAgICAiXHUwNWUxXHUwNWU4XHUw
NWQyXHUwNWRjIgogICAgICBdLAogICAgICAic2V0dXAiOiBbCiAgICAgICAgInttaWN9IFx1MDVk
MS1VU0IsIGdhaW4gMCwgXHUwNWQ0XHUwNWU4XHUwNWRlXHUwNWU3XHUwNWQ1XHUwNWRjIFx1MDVl
OVx1MDVkYyBCQiBcdTA1ZDFcdTA1ZTJcdTA1ZDVcdTA1ZTZcdTA1ZGVcdTA1ZDQgXHUwNWU3XHUw
NWQxXHUwNWQ1XHUwNWUyXHUwNWQ0LiIKICAgICAgXSwKICAgICAgInBhcmFtcyI6IHsKICAgICAg
ICAibGluayI6ICJ1c2IiLAogICAgICAgICJzcmMiOiAibWljIiwKICAgICAgICAicmF0ZSI6IDE2
MDAwLAogICAgICAgICJjb2RlYyI6ICJwY20xNiIsCiAgICAgICAgImdhaW4iOiAwLAogICAgICAg
ICJyYWRpbyI6IDAKICAgICAgfSwKICAgICAgInN3ZWVwIjogbnVsbCwKICAgICAgIm1hbnVhbF9z
d2VlcCI6IHsKICAgICAgICAiZmllbGQiOiAiZGlzdGFuY2VfbSIsCiAgICAgICAgInZhbHVlcyI6
IFsKICAgICAgICAgIDAuNSwKICAgICAgICAgIDAuMiwKICAgICAgICAgIDAuMSwKICAgICAgICAg
IDAuMDUKICAgICAgICBdCiAgICAgIH0sCiAgICAgICJzdGVwX3MiOiA2LAogICAgICAic2lnbmFs
IjogInRvbmUxayIsCiAgICAgICJtZXRyaWNzIjogWwogICAgICAgICJsZXZlbF9kYmZzIiwKICAg
ICAgICAicGVha19kYmZzIiwKICAgICAgICAiY2xpcCIsCiAgICAgICAgInRoZF9wY3QiCiAgICAg
IF0sCiAgICAgICJtYW51YWwiOiBbCiAgICAgICAgImRpc3RhbmNlX20iLAogICAgICAgICJub3Rl
cyIKICAgICAgXSwKICAgICAgInByZXAiOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAi
XHUwNWQ1XHUwNWQzXHUwNWQwIFx1MDVlOVx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZGVc
dTA1ZDZcdTA1ZDlcdTA1ZGYgXHUwNWQwXHUwNWVhIHttaWN9OiAzLjkwIFYsIFx1MDVkNFx1MDVk
Mlx1MDVkMVx1MDVkY1x1MDVkNCAwLjUwIEEsIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVk
NCBcdTA1ZDNcdTA1ZDVcdTA1ZGNcdTA1ZTdcdTA1ZWEsIFx1MDVkN1x1MDVkNVx1MDVkOFx1MDVk
OVx1MDVkZCBcdTA1ZTJcdTA1ZGMgQkFUKy9CQVRcdTIyMTIuIiwKICAgICAgICAgICJ3YWl0Ijog
Im5leHQiLAogICAgICAgICAgImNhYmxlIjogImN1dCIKICAgICAgICB9LAogICAgICAgIHsKICAg
ICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVkM1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZGJcdTA1
ZDFcdTA1ZGMgXHUwNWQ0XHUwNWQ3XHUwNWVhXHUwNWQ1XHUwNWRhIFx1MDVkZVx1MDVkN1x1MDVk
MVx1MDVlOCBcdTA1ZDBcdTA1ZWEge21pY30gXHUwNWRjLUJCLiIsCiAgICAgICAgICAid2FpdCI6
ICJtaWNfdXNiX29uIiwKICAgICAgICAgICJjYWJsZSI6ICJjdXQiCiAgICAgICAgfSwKICAgICAg
ICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDFcdTA1ZTggXHUwNWQwXHUwNWVhIHtt
aWN9IFx1MDVkMVx1MDVkYlx1MDVkMVx1MDVkYyBVU0IgXHUwNWRjLUJCLiIsCiAgICAgICAgICAi
d2FpdCI6ICJtaWNfdXNiX29uIiwKICAgICAgICAgICJjYWJsZSI6ICJyZWd1bGFyIgogICAgICAg
IH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWUyXHUwNWQ1XHUwNWU2XHUwNWRl
XHUwNWVhIEJCIFx1MDVlMlx1MDVkYyA4MCUsIFx1MDVkNVx1MDVkMFx1MDVkYyBcdTA1ZWFcdTA1
ZTlcdTA1ZTBcdTA1ZDQgXHUwNWQwXHUwNWQ1XHUwNWVhXHUwNWQ0IFx1MDVlMlx1MDVkMyBcdTA1
ZTFcdTA1ZDVcdTA1ZTMgXHUwNWQ0XHUwNWQxXHUwNWQzXHUwNWQ5XHUwNWU3XHUwNWQ0LiIsCiAg
ICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImVhY2giOiBb
CiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWUwXHUwNWQ3IFx1MDVkMFx1
MDVlYSBcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWQ0XHUwNWRlXHUwNWQ5XHUwNWU3XHUwNWU4XHUw
NWQ1XHUwNWU0XHUwNWQ1XHUwNWRmIFx1MDVlOVx1MDVkYyB7bWljfSB7dmFsdWV9IFx1MDVkZVx1
MDVkOFx1MDVlOCBcdTA1ZGVcdTA1ZDRcdTA1ZThcdTA1ZGVcdTA1ZTdcdTA1ZDVcdTA1ZGMgXHUw
NWU5XHUwNWRjIEJCLCBcdTA1ZTRcdTA1ZDVcdTA1ZTBcdTA1ZDQgXHUwNWQwXHUwNWRjXHUwNWQ5
XHUwNWQ1LiBcdTA1ZGVcdTA1ZDNcdTA1ZDVcdTA1ZDMgXHUwNWQxXHUwNWUxXHUwNWU4XHUwNWQy
XHUwNWRjLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAg
ICAgImZpbmlzaCI6IFtdCiAgICB9LAogICAgewogICAgICAiaWQiOiAibTA0LWZyZXEtcmVzcG9u
c2UiLAogICAgICAic3RhZ2UiOiAyLAogICAgICAidGl0bGUiOiAiXHUwNWVhXHUwNWQyXHUwNWQ1
XHUwNWQxXHUwNWVhIFx1MDVlYVx1MDVkM1x1MDVlOCAoMTAwIEh6IFx1MDVlMlx1MDVkMyA4IGtI
eikiLAogICAgICAid2h5IjogIlx1MDVkMFx1MDVkOVx1MDVkYSBcdTA1ZDRcdTA1ZGVcdTA1ZDlc
dTA1ZTdcdTA1ZThcdTA1ZDVcdTA1ZTRcdTA1ZDVcdTA1ZGYgXHUwNWQ1XHUwNWQ0XHUwNWRlXHUw
NWUxXHUwNWUwXHUwNWRmIFx1MDVkZVx1MDVlMlx1MDVlNlx1MDVkMVx1MDVkOVx1MDVkZCBcdTA1
ZDBcdTA1ZWEgXHUwNWQ0XHUwNWU2XHUwNWRjXHUwNWQ5XHUwNWRjLiBcdTA1ZDRcdTA1ZTlcdTA1
ZDVcdTA1ZDVcdTA1ZDBcdTA1ZWFcdTA1ZDkgXHUwNWQxXHUwNWQ5XHUwNWRmIFx1MDVkY1x1MDVk
NVx1MDVkN1x1MDVkNVx1MDVlYSBcdTA1ZDVcdTA1ZDRcdTA1ZDJcdTA1ZDNcdTA1ZThcdTA1ZDVc
dTA1ZWEgKFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNSBcdTA1ZThcdTA1ZGVcdTA1ZTdcdTA1ZDVc
dTA1ZGMpLCBcdTA1ZGNcdTA1ZDAgXHUwNWRlXHUwNWQzXHUwNWQ5XHUwNWQzXHUwNWQ0IFx1MDVk
ZVx1MDVkNVx1MDVkN1x1MDVkY1x1MDVkOFx1MDVlYS4iLAogICAgICAibW9kZSI6ICJ1c2IiLAog
ICAgICAicmVjb3JkIjogdHJ1ZSwKICAgICAgInNldHRsZV9zIjogMiwKICAgICAgImdlYXIiOiBb
CiAgICAgICAgIlx1MDVlOFx1MDVkZVx1MDVlN1x1MDVkNVx1MDVkYyBcdTA1ZTlcdTA1ZGMgQkIi
LAogICAgICAgICJcdTA1ZTFcdTA1ZThcdTA1ZDJcdTA1ZGMiCiAgICAgIF0sCiAgICAgICJzZXR1
cCI6IFsKICAgICAgICAie21pY30gXHUwNWQxLVVTQiwgXHUwNWU3XHUwNWU2XHUwNWQxIDQ0MTAw
LCAzMCBcdTA1ZTFcIlx1MDVkZSBcdTA1ZGVcdTA1ZDRcdTA1ZThcdTA1ZGVcdTA1ZTdcdTA1ZDVc
dTA1ZGMgXHUwNWU5XHUwNWRjIEJCLiIKICAgICAgXSwKICAgICAgInBhcmFtcyI6IHsKICAgICAg
ICAibGluayI6ICJ1c2IiLAogICAgICAgICJzcmMiOiAibWljIiwKICAgICAgICAicmF0ZSI6IDQ0
MTAwLAogICAgICAgICJjb2RlYyI6ICJwY20xNiIsCiAgICAgICAgImdhaW4iOiAxMiwKICAgICAg
ICAicmFkaW8iOiAwCiAgICAgIH0sCiAgICAgICJzd2VlcCI6IG51bGwsCiAgICAgICJzdGVwX3Mi
OiA4LAogICAgICAic2lnbmFsIjogInN3ZWVwIiwKICAgICAgIm1ldHJpY3MiOiBbCiAgICAgICAg
ImZyIiwKICAgICAgICAibGV2ZWxfZGJmcyIKICAgICAgXSwKICAgICAgIm1hbnVhbCI6IFsKICAg
ICAgICAibm90ZXMiCiAgICAgIF0sCiAgICAgICJwcmVwIjogWwogICAgICAgIHsKICAgICAgICAg
ICJ0ZXh0IjogIlx1MDVkNVx1MDVkM1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1
ZTcgXHUwNWRlXHUwNWQ2XHUwNWQ5XHUwNWRmIFx1MDVkMFx1MDVlYSB7bWljfTogMy45MCBWLCBc
dTA1ZDRcdTA1ZDJcdTA1ZDFcdTA1ZGNcdTA1ZDQgMC41MCBBLCBcdTA1ZDlcdTA1ZTZcdTA1ZDlc
dTA1ZDBcdTA1ZDQgXHUwNWQzXHUwNWQ1XHUwNWRjXHUwNWU3XHUwNWVhLCBcdTA1ZDdcdTA1ZDVc
dTA1ZDhcdTA1ZDlcdTA1ZGQgXHUwNWUyXHUwNWRjIEJBVCsvQkFUXHUyMjEyLiIsCiAgICAgICAg
ICAid2FpdCI6ICJuZXh0IiwKICAgICAgICAgICJjYWJsZSI6ICJjdXQiCiAgICAgICAgfSwKICAg
ICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0
XHUwNWRiXHUwNWQxXHUwNWRjIFx1MDVkNFx1MDVkN1x1MDVlYVx1MDVkNVx1MDVkYSBcdTA1ZGVc
dTA1ZDdcdTA1ZDFcdTA1ZTggXHUwNWQwXHUwNWVhIHttaWN9IFx1MDVkYy1CQi4iLAogICAgICAg
ICAgIndhaXQiOiAibWljX3VzYl9vbiIsCiAgICAgICAgICAiY2FibGUiOiAiY3V0IgogICAgICAg
IH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVk
MFx1MDVlYSB7bWljfSBcdTA1ZDFcdTA1ZGJcdTA1ZDFcdTA1ZGMgVVNCIFx1MDVkYy1CQi4iLAog
ICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vbiIsCiAgICAgICAgICAiY2FibGUiOiAicmVndWxh
ciIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVlMFx1
MDVkNyBcdTA1ZDBcdTA1ZWEge21pY30gMzAgXHUwNWUxXCJcdTA1ZGUgXHUwNWRlXHUwNWQ1XHUw
NWRjIFx1MDVkNFx1MDVlOFx1MDVkZVx1MDVlN1x1MDVkNVx1MDVkYyBcdTA1ZTlcdTA1ZGMgQkIs
IFx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZDRcdTA1ZGVcdTA1ZDlcdTA1ZTdcdTA1ZThcdTA1ZDVc
dTA1ZTRcdTA1ZDVcdTA1ZGYgXHUwNWU0XHUwNWQ1XHUwNWUwXHUwNWQ0IFx1MDVkY1x1MDVlOFx1
MDVkZVx1MDVlN1x1MDVkNVx1MDVkYy4gXHUwNWUyXHUwNWQ1XHUwNWU2XHUwNWRlXHUwNWVhIEJC
IFx1MDVlMlx1MDVkYyA1MCUsIFx1MDVkNVx1MDVkMFx1MDVkYyBcdTA1ZWFcdTA1ZTlcdTA1ZTBc
dTA1ZDQgXHUwNWQwXHUwNWQ1XHUwNWVhXHUwNWQ0IFx1MDVlMlx1MDVkMyBcdTA1ZTFcdTA1ZDVc
dTA1ZTMgXHUwNWQ0XHUwNWQxXHUwNWQzXHUwNWQ5XHUwNWU3XHUwNWQ0LiIsCiAgICAgICAgICAi
d2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUw
NWRlXHUwNWUyXHUwNWRiXHUwNWU5XHUwNWQ5XHUwNWQ1IFx1MDVkMFx1MDVkYyBcdTA1ZWFcdTA1
ZDZcdTA1ZDlcdTA1ZDYgXHUwNWQzXHUwNWQxXHUwNWU4IFx1MDVlMlx1MDVkMyBcdTA1ZTFcdTA1
ZDVcdTA1ZTMgXHUwNWQ0XHUwNWQxXHUwNWQzXHUwNWQ5XHUwNWU3XHUwNWQ0LiBcdTA1ZGNcdTA1
ZDdcdTA1ZTUgXCJcdTA1ZDRcdTA1ZDFcdTA1ZDBcIi4iLAogICAgICAgICAgIndhaXQiOiAibmV4
dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJmaW5pc2giOiBbXQogICAgfSwKICAgIHsKICAg
ICAgImlkIjogIm0wNS1taWMtb3JpZW50YXRpb24iLAogICAgICAic3RhZ2UiOiAyLAogICAgICAi
dGl0bGUiOiAiXHUwNWRiXHUwNWQ5XHUwNWQ1XHUwNWQ1XHUwNWRmIFx1MDVkNFx1MDVkZVx1MDVk
OVx1MDVlN1x1MDVlOFx1MDVkNVx1MDVlNFx1MDVkNVx1MDVkZiBcdTA1ZGVcdTA1ZDVcdTA1ZGMg
XHUwNWQ0XHUwNWRlXHUwNWU3XHUwNWQ1XHUwNWU4IiwKICAgICAgIndoeSI6ICJcdTA1ZDRcdTA1
ZGVcdTA1ZDlcdTA1ZTdcdTA1ZThcdTA1ZDVcdTA1ZTRcdTA1ZDVcdTA1ZGYgXHUwNWQ0XHUwNWQ1
XHUwNWQwIFx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZDFcdTA1ZTZcdTA1ZDMgXHUwNWQwXHUwNWQ3
XHUwNWQzIFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZGNcdTA1ZDVcdTA1ZDcuIFx1MDVkZVx1MDVk
NVx1MDVkM1x1MDVkMyBcdTA1ZGJcdTA1ZGVcdTA1ZDQgXHUwNWU4XHUwNWRlXHUwNWQ0IFx1MDVk
NVx1MDVkMlx1MDVkNVx1MDVkNVx1MDVkZiBcdTA1ZDBcdTA1ZDVcdTA1ZDFcdTA1ZDNcdTA1ZDlc
dTA1ZGQgXHUwNWRiXHUwNWU5XHUwNWQ0XHUwNWQ1XHUwNWQwIFx1MDVlNFx1MDVkNVx1MDVlMFx1
MDVkNCBcdTA1ZDRcdTA1ZTZcdTA1ZDlcdTA1ZDNcdTA1ZDQgXHUwNWQwXHUwNWQ1IFx1MDVkMFx1
MDVkN1x1MDVkNVx1MDVlOFx1MDVkNCwgXHUwNWRiXHUwNWRlXHUwNWQ1IFx1MDVkMVx1MDVkYlx1
MDVkOVx1MDVlMS4iLAogICAgICAibW9kZSI6ICJ1c2IiLAogICAgICAicmVjb3JkIjogdHJ1ZSwK
ICAgICAgInNldHRsZV9zIjogMiwKICAgICAgImdlYXIiOiBbCiAgICAgICAgIlx1MDVlOFx1MDVk
ZVx1MDVlN1x1MDVkNVx1MDVkYyBcdTA1ZTlcdTA1ZGMgQkIiLAogICAgICAgICJcdTA1ZTFcdTA1
ZThcdTA1ZDJcdTA1ZGMiCiAgICAgIF0sCiAgICAgICJzZXR1cCI6IFsKICAgICAgICAie21pY30g
XHUwNWQxLVVTQiwgNTAgXHUwNWUxXCJcdTA1ZGUgXHUwNWRlXHUwNWQ0XHUwNWU4XHUwNWRlXHUw
NWU3XHUwNWQ1XHUwNWRjIFx1MDVlOVx1MDVkYyBCQi4iCiAgICAgIF0sCiAgICAgICJwYXJhbXMi
OiB7CiAgICAgICAgImxpbmsiOiAidXNiIiwKICAgICAgICAic3JjIjogIm1pYyIsCiAgICAgICAg
InJhdGUiOiAxNjAwMCwKICAgICAgICAiY29kZWMiOiAicGNtMTYiLAogICAgICAgICJnYWluIjog
MTIsCiAgICAgICAgInJhZGlvIjogMAogICAgICB9LAogICAgICAic3dlZXAiOiBudWxsLAogICAg
ICAibWFudWFsX3N3ZWVwIjogewogICAgICAgICJmaWVsZCI6ICJub3RlcyIsCiAgICAgICAgInZh
bHVlcyI6IFsKICAgICAgICAgICIwXHUwMGIwIiwKICAgICAgICAgICI5MFx1MDBiMCIsCiAgICAg
ICAgICAiMTgwXHUwMGIwIgogICAgICAgIF0KICAgICAgfSwKICAgICAgInN0ZXBfcyI6IDgsCiAg
ICAgICJzaWduYWwiOiAic3dlZXAiLAogICAgICAibWV0cmljcyI6IFsKICAgICAgICAibGV2ZWxf
ZGJmcyIsCiAgICAgICAgImZyIiwKICAgICAgICAic25yX2RiIgogICAgICBdLAogICAgICAibWFu
dWFsIjogWwogICAgICAgICJub3RlcyIKICAgICAgXSwKICAgICAgInByZXAiOiBbCiAgICAgICAg
ewogICAgICAgICAgInRleHQiOiAiXHUwNWQ1XHUwNWQzXHUwNWQwIFx1MDVlOVx1MDVkNFx1MDVl
MVx1MDVlNFx1MDVlNyBcdTA1ZGVcdTA1ZDZcdTA1ZDlcdTA1ZGYgXHUwNWQwXHUwNWVhIHttaWN9
OiAzLjkwIFYsIFx1MDVkNFx1MDVkMlx1MDVkMVx1MDVkY1x1MDVkNCAwLjUwIEEsIFx1MDVkOVx1
MDVlNlx1MDVkOVx1MDVkMFx1MDVkNCBcdTA1ZDNcdTA1ZDVcdTA1ZGNcdTA1ZTdcdTA1ZWEsIFx1
MDVkN1x1MDVkNVx1MDVkOFx1MDVkOVx1MDVkZCBcdTA1ZTJcdTA1ZGMgQkFUKy9CQVRcdTIyMTIu
IiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiLAogICAgICAgICAgImNhYmxlIjogImN1dCIKICAg
ICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVkM1x1MDVkMCBc
dTA1ZTlcdTA1ZDRcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWQ0XHUwNWQ3XHUwNWVhXHUwNWQ1XHUw
NWRhIFx1MDVkZVx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZDBcdTA1ZWEge21pY30gXHUwNWRjLUJC
LiIsCiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29uIiwKICAgICAgICAgICJjYWJsZSI6ICJj
dXQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDFc
dTA1ZTggXHUwNWQwXHUwNWVhIHttaWN9IFx1MDVkMVx1MDVkYlx1MDVkMVx1MDVkYyBVU0IgXHUw
NWRjLUJCLiIsCiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29uIiwKICAgICAgICAgICJjYWJs
ZSI6ICJyZWd1bGFyIgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUw
NWQ0XHUwNWUwXHUwNWQ3IFx1MDVkMFx1MDVlYSB7bWljfSA1MCBcdTA1ZTFcIlx1MDVkZSBcdTA1
ZGVcdTA1ZDVcdTA1ZGMgXHUwNWQ0XHUwNWU4XHUwNWRlXHUwNWU3XHUwNWQ1XHUwNWRjIFx1MDVl
OVx1MDVkYyBCQiwgXHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVkNFx1MDVkZVx1MDVkOVx1MDVlN1x1
MDVlOFx1MDVkNVx1MDVlNFx1MDVkNVx1MDVkZiBcdTA1ZTRcdTA1ZDVcdTA1ZTBcdTA1ZDQgXHUw
NWRjXHUwNWU4XHUwNWRlXHUwNWU3XHUwNWQ1XHUwNWRjLiBcdTA1ZTJcdTA1ZDVcdTA1ZTZcdTA1
ZGVcdTA1ZWEgQkIgXHUwNWUyXHUwNWRjIDUwJSwgXHUwNWQ1XHUwNWQwXHUwNWRjIFx1MDVlYVx1
MDVlOVx1MDVlMFx1MDVkNCBcdTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDQgXHUwNWUyXHUwNWQzIFx1
MDVlMVx1MDVkNVx1MDVlMyBcdTA1ZDRcdTA1ZDFcdTA1ZDNcdTA1ZDlcdTA1ZTdcdTA1ZDQuIiwK
ICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfQogICAgICBdLAogICAgICAiZWFjaCI6
IFsKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZTFcdTA1ZDVcdTA1ZDFcdTA1ZDEg
XHUwNWQwXHUwNWVhIHttaWN9IFx1MDVkMVx1MDVkZVx1MDVlN1x1MDVkNVx1MDVkZCBcdTA1ZGMt
e3ZhbHVlfTogMFx1MDBiMCA9IFx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZDRcdTA1ZGVcdTA1ZDlc
dTA1ZTdcdTA1ZThcdTA1ZDVcdTA1ZTRcdTA1ZDVcdTA1ZGYgXHUwNWRlXHUwNWQ1XHUwNWRjIFx1
MDVkNFx1MDVlOFx1MDVkZVx1MDVlN1x1MDVkNVx1MDVkYywgOTBcdTAwYjAgPSBcdTA1ZDRcdTA1
ZTZcdTA1ZDMsIDE4MFx1MDBiMCA9IFx1MDVkNFx1MDVkMlx1MDVkMSBcdTA1ZGNcdTA1ZThcdTA1
ZGVcdTA1ZTdcdTA1ZDVcdTA1ZGMuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAg
fQogICAgICBdLAogICAgICAiZmluaXNoIjogW10KICAgIH0sCiAgICB7CiAgICAgICJpZCI6ICJt
MDYtc3BlZWNoLTFtIiwKICAgICAgInN0YWdlIjogMiwKICAgICAgInRpdGxlIjogIlx1MDVkM1x1
MDVkOVx1MDVkMVx1MDVkNVx1MDVlOCBcdTA1ZGVcdTA1ZGVcdTA1ZDhcdTA1ZTg6IFx1MDVkNFx1
MDVkMFx1MDVkNlx1MDVlMFx1MDVkNCIsCiAgICAgICJ3aHkiOiAiXHUwNWU2XHUwNWQ5XHUwNWQ1
XHUwNWRmIFx1MDVkMFx1MDVkNVx1MDVkNlx1MDVkZiBcdTA1ZGNcdTA1ZDNcdTA1ZDlcdTA1ZDFc
dTA1ZDVcdTA1ZTggXHUwNWQwXHUwNWRlXHUwNWQ5XHUwNWVhXHUwNWQ5IFx1MDVkMVx1MDVkZVx1
MDVlOFx1MDVkN1x1MDVlNyBcdTA1ZTlcdTA1ZDlcdTA1ZGVcdTA1ZDVcdTA1ZTkgXHUwNWU4XHUw
NWQyXHUwNWQ5XHUwNWRjLiBcdTA1ZDRcdTA1ZGVcdTA1ZTFcdTA1ZTRcdTA1ZThcdTA1ZDlcdTA1
ZGQgXHUwNWRjXHUwNWQwIFx1MDVlYVx1MDVkNVx1MDVlNFx1MDVlMVx1MDVkOVx1MDVkZCBcdTA1
ZDRcdTA1ZGJcdTA1ZDVcdTA1ZGMuIiwKICAgICAgIm1vZGUiOiAidXNiIiwKICAgICAgInJlY29y
ZCI6IHRydWUsCiAgICAgICJzZXR0bGVfcyI6IDIsCiAgICAgICJnZWFyIjogWwogICAgICAgICJc
dTA1ZTFcdTA1ZThcdTA1ZDJcdTA1ZGMgXHUwNWQwXHUwNWQ1IFx1MDVlMVx1MDVlOFx1MDVkOCBc
dTA1ZGVcdTA1ZDNcdTA1ZDlcdTA1ZDNcdTA1ZDQiCiAgICAgIF0sCiAgICAgICJzZXR1cCI6IFsK
ICAgICAgICAie21pY30gXHUwNWQxLVVTQiwgXHUwNWQwXHUwNWVhXHUwNWQ0IFx1MDVkZVx1MDVk
M1x1MDVkMVx1MDVlOCBcdTA1ZGVcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWQwXHUwNWQ3XHUwNWQz
LiIKICAgICAgXSwKICAgICAgInBhcmFtcyI6IHsKICAgICAgICAibGluayI6ICJ1c2IiLAogICAg
ICAgICJzcmMiOiAibWljIiwKICAgICAgICAicmF0ZSI6IDE2MDAwLAogICAgICAgICJjb2RlYyI6
ICJwY20xNiIsCiAgICAgICAgImdhaW4iOiAxMiwKICAgICAgICAicmFkaW8iOiAwCiAgICAgIH0s
CiAgICAgICJzd2VlcCI6IG51bGwsCiAgICAgICJzdGVwX3MiOiAxNSwKICAgICAgInNpZ25hbCI6
ICJzcGVlY2giLAogICAgICAibWV0cmljcyI6IFsKICAgICAgICAibGV2ZWxfZGJmcyIsCiAgICAg
ICAgInBlYWtfZGJmcyIsCiAgICAgICAgImZsb29yX2RiZnMiLAogICAgICAgICJjbGlwIgogICAg
ICBdLAogICAgICAibWFudWFsIjogWwogICAgICAgICJkaXN0YW5jZV9tIiwKICAgICAgICAicmF0
aW5nIiwKICAgICAgICAibm90ZXMiCiAgICAgIF0sCiAgICAgICJwcmVwIjogWwogICAgICAgIHsK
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
NFx1MDVlMFx1MDVkNyBcdTA1ZDBcdTA1ZWEge21pY30gXHUwNWUyXHUwNWRjIFx1MDVlMVx1MDVl
NFx1MDVkNVx1MDVkMiBcdTA1ZDBcdTA1ZDUgXHUwNWRlXHUwNWQyXHUwNWQxXHUwNWVhIFx1MDVk
ZVx1MDVlN1x1MDVkNVx1MDVlNFx1MDVkY1x1MDVlYSwgXHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVk
NFx1MDVkZVx1MDVkOVx1MDVlN1x1MDVlOFx1MDVkNVx1MDVlNFx1MDVkNVx1MDVkZiBcdTA1ZGJc
dTA1ZGNcdTA1ZTRcdTA1ZDkgXHUwNWRlXHUwNWUyXHUwNWRjXHUwNWQ0LiIsCiAgICAgICAgICAi
d2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImVhY2giOiBbCiAgICAgICAg
ewogICAgICAgICAgInRleHQiOiAiXHUwNWU5XHUwNWQxIDEgXHUwNWRlXHUwNWQ4XHUwNWU4IFx1
MDVkZS17bWljfSwgXHUwNWU0XHUwNWUwXHUwNWQ5XHUwNWRkIFx1MDVkMFx1MDVkY1x1MDVkOVx1
MDVkNS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAg
ICAgICAgICJ0ZXh0IjogIlx1MDVkYlx1MDVlOVx1MDVkNFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVk
OFx1MDVkNCBcdTA1ZGVcdTA1ZWFcdTA1ZDdcdTA1ZDlcdTA1ZGNcdTA1ZDQsIFx1MDVlN1x1MDVl
OFx1MDVkMCBcdTA1ZDFcdTA1ZTdcdTA1ZDVcdTA1ZGMgXHUwNWU4XHUwNWQyXHUwNWQ5XHUwNWRj
IFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZGVcdTA1ZTFcdTA1ZTRcdTA1ZThcdTA1ZDlcdTA1ZGQg
MSBcdTA1ZTJcdTA1ZDMgMjAuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwK
ICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDBcdTA1ZDdcdTA1ZThcdTA1ZDkgXHUw
NWQ0XHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQ4XHUwNWQ0IFx1MDVkNFx1MDVkMFx1MDVkNlx1MDVk
ZiBcdTA1ZGNcdTA1ZDQgXHUwNWQ1XHUwNWVhXHUwNWRmIFx1MDVlNlx1MDVkOVx1MDVkNVx1MDVk
ZiAxIFx1MDVlMlx1MDVkMyA1ICg1ID0gXHUwNWRiXHUwNWRlXHUwNWQ1IFx1MDVkY1x1MDVlOVx1
MDVkZVx1MDVkNVx1MDVlMiBcdTA1ZDFcdTA1ZDdcdTA1ZDNcdTA1ZTgpLiIsCiAgICAgICAgICAi
d2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImZpbmlzaCI6IFtdCiAgICB9
LAogICAgewogICAgICAiaWQiOiAibTA3LXJhZGlvLW5vaXNlLXR4cHdyIiwKICAgICAgInN0YWdl
IjogMiwKICAgICAgInRpdGxlIjogIlx1MDVlOFx1MDVlMlx1MDVlOSBcdTA1ZThcdTA1ZDNcdTA1
ZDlcdTA1ZDUgXHUwNWU5XHUwNWUwXHUwNWRiXHUwNWUwXHUwNWUxIFx1MDVkY1x1MDVkZVx1MDVk
OVx1MDVlN1x1MDVlOFx1MDVkNVx1MDVlNFx1MDVkNVx1MDVkZiAodHhwd3IpIiwKICAgICAgIndo
eSI6ICJcdTA1ZTRcdTA1ZThcdTA1ZTZcdTA1ZDkgXHUwNWQ0XHUwNWU5XHUwNWQ5XHUwNWQzXHUw
NWQ1XHUwNWU4IFx1MDVkOVx1MDVkYlx1MDVkNVx1MDVkY1x1MDVkOVx1MDVkZCBcdTA1ZGNcdTA1
ZDRcdTA1ZDlcdTA1ZGJcdTA1ZTBcdTA1ZTEgXHUwNWRjXHUwNWQwXHUwNWQ1XHUwNWQzXHUwNWQ5
XHUwNWQ1IFx1MDVkYlx1MDVkNlx1MDVkZVx1MDVkNlx1MDVkNVx1MDVkZC4gXHUwNWQxXHUwNWQ1
XHUwNWQzXHUwNWU3IFx1MDVkMFx1MDVkZCBcdTA1ZThcdTA1ZTZcdTA1ZTRcdTA1ZWEgXHUwNWQ0
XHUwNWU4XHUwNWUyXHUwNWU5IFx1MDVlMlx1MDVkNVx1MDVkY1x1MDVkNCBcdTA1ZTJcdTA1ZGQg
XHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVkNFx1MDVlOVx1MDVkOVx1MDVkM1x1MDVkNVx1
MDVlOCwgXHUwNWQ1XHUwNWU3XHUwNWQ1XHUwNWQxXHUwNWUyIFx1MDVkMFx1MDVkZCBcdTA1ZTZc
dTA1ZThcdTA1ZDlcdTA1ZGEgXHUwNWUxXHUwNWQ5XHUwNWUwXHUwNWQ1XHUwNWRmIFx1MDVkMFx1
MDVkNSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUwNWUwXHUwNWRlXHUwNWQ1XHUwNWRhLiIs
CiAgICAgICJtb2RlIjogInBvd2VyIiwKICAgICAgInJlY29yZCI6IHRydWUsCiAgICAgICJzZXR0
bGVfcyI6IDUsCiAgICAgICJnZWFyIjogWwogICAgICAgICJcdTA1ZTFcdTA1ZTRcdTA1ZTciLAog
ICAgICAgICJcdTA1ZTFcdTA1ZTRcdTA1ZDVcdTA1ZDIgXHUwNWQwXHUwNWQ1IFx1MDVkZVx1MDVk
Mlx1MDVkMVx1MDVlYSIKICAgICAgXSwKICAgICAgInNldHVwIjogWwogICAgICAgICJ7bWljfSBc
dTA1ZTJcdTA1ZGMgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3LCB7ZG9uZ2xlfSBcdTA1ZGVcdTA1
ZDhcdTA1ZTggXHUwNWQwXHUwNWQ3XHUwNWQzLCBcdTA1ZDdcdTA1ZDNcdTA1ZTggXHUwNWU5XHUw
NWU3XHUwNWQ4LiIKICAgICAgXSwKICAgICAgInBhcmFtcyI6IHsKICAgICAgICAibGluayI6ICJl
c3Bub3ciLAogICAgICAgICJzcmMiOiAibWljIiwKICAgICAgICAicmF0ZSI6IDE2MDAwLAogICAg
ICAgICJjb2RlYyI6ICJwY20xNiIsCiAgICAgICAgImZyYW1lX21zIjogMjAsCiAgICAgICAgImdh
aW4iOiAyNAogICAgICB9LAogICAgICAic3dlZXAiOiB7CiAgICAgICAgImtleSI6ICJ0eHB3ciIs
CiAgICAgICAgInZhbHVlcyI6IFsKICAgICAgICAgIDIsCiAgICAgICAgICA4LAogICAgICAgICAg
MTQsCiAgICAgICAgICAyMAogICAgICAgIF0KICAgICAgfSwKICAgICAgInN0ZXBfcyI6IDEwLAog
ICAgICAic2lnbmFsIjogInNpbGVuY2UiLAogICAgICAibWV0cmljcyI6IFsKICAgICAgICAiZmxv
b3JfZGJmcyIsCiAgICAgICAgImxldmVsX2RiZnMiLAogICAgICAgICJwZWFrX2RiZnMiLAogICAg
ICAgICJyc3NpX2F2ZyIsCiAgICAgICAgImxvc3NfcGN0IgogICAgICBdLAogICAgICAibWFudWFs
IjogWwogICAgICAgICJyYXRpbmciLAogICAgICAgICJub3RlcyIKICAgICAgXSwKICAgICAgInBy
ZXAiOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRiXHUwNWQxXHUwNWQ0IFx1
MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUw
NWU0XHUwNWU3IChPVVRQVVQgT0ZGKS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAg
ICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkYlx1MDVkNVx1MDVkNVx1MDVk
ZiBcdTA1ZDFcdTA1ZTFcdTA1ZTRcdTA1ZTcgMy45MCBWIFx1MDVkNVx1MDVkNFx1MDVkMlx1MDVk
MVx1MDVkY1x1MDVlYSBcdTA1ZDZcdTA1ZThcdTA1ZGQgMC41MCBBLiIsCiAgICAgICAgICAid2Fp
dCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ3
XHUwNWQ1XHUwNWQ4IFx1MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZTlcdTA1ZGMgXHUwNWQ0
XHUwNWUxXHUwNWU0XHUwNWU3ICgrKSBcdTA1ZDBcdTA1ZGMgQkFUKyBcdTA1ZDFcdTA1ZDJcdTA1
ZDEge21pY30uIFx1MDVkMFx1MDVkZCBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1
ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZTJcdTA1ZDNcdTA1ZDlcdTA1ZDlcdTA1ZGYgXHUwNWQxXHUw
NWQ4XHUwNWQ1XHUwNWU4IFx1MDVkZVx1MDVkMVx1MDVkM1x1MDVkOVx1MDVlN1x1MDVkNCBcdTA1
ZTdcdTA1ZDVcdTA1ZDNcdTA1ZGVcdTA1ZWEsIFx1MDVkNFx1MDVlOVx1MDVkMFx1MDVlOCBcdTA1
ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDUuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAg
fSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWU5
XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcg
KFx1MjIxMikgXHUwNWQwXHUwNWRjIFx1MDVlNFx1MDVkMyBCQVRcdTIyMTIgXHUwNWQxXHUwNWQy
XHUwNWQxIHttaWN9LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAg
ICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ1XHUwNWQzXHUwNWQwIFx1MDVlOVx1MDVkNFx1
MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZDRcdTA1ZDdcdTA1ZWFcdTA1ZDVcdTA1ZGEgXHUwNWRlXHUw
NWQ3XHUwNWQxXHUwNWU4IFx1MDVkMFx1MDVlYSB7bWljfSBcdTA1ZGMtQkIuIiwKICAgICAgICAg
ICJ3YWl0IjogIm5leHQiLAogICAgICAgICAgImNhYmxlIjogImN1dCIKICAgICAgICB9LAogICAg
ICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVkM1x1MDVkY1x1MDVlNyBcdTA1ZDBc
dTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1
MDVlNyAoT1VUUFVUIE9OKS4iLAogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vbiIsCiAgICAg
ICAgICAiY2FibGUiOiAiY3V0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQi
OiAiXHUwNWQ0XHUwNWQzXHUwNWRjXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1
ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChPVVRQVVQgT04pLiIsCiAg
ICAgICAgICAid2FpdCI6ICJuZXh0IiwKICAgICAgICAgICJjYWJsZSI6ICJyZWd1bGFyIgogICAg
ICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWUwXHUwNWQ3IFx1
MDVkMFx1MDVlYSB7bWljfSAxIFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZGUte2RvbmdsZX0sIFx1
MDVlOVx1MDVlMFx1MDVkOVx1MDVkNFx1MDVkZCBcdTA1ZTJcdTA1ZGMgXHUwNWQ0XHUwNWU5XHUw
NWQ1XHUwNWRjXHUwNWQ3XHUwNWRmLCBcdTA1ZDFcdTA1ZGNcdTA1ZDkgXHUwNWQ3XHUwNWU0XHUw
NWU2XHUwNWQ5XHUwNWRkIFx1MDVkMVx1MDVkOVx1MDVlMFx1MDVkOVx1MDVkNFx1MDVkZC4iLAog
ICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0
ZXh0IjogIlx1MDVkNFx1MDVlMFx1MDVkNyBcdTA1ZDBcdTA1ZWEge21pY30gXHUwNWUyXHUwNWRj
IFx1MDVlMVx1MDVlNFx1MDVkNVx1MDVkMiBcdTA1ZDBcdTA1ZDUgXHUwNWRlXHUwNWQyXHUwNWQx
XHUwNWVhIFx1MDVkZVx1MDVlN1x1MDVkNVx1MDVlNFx1MDVkY1x1MDVlYSwgXHUwNWQ3XHUwNWQ1
XHUwNWU4IFx1MDVkNFx1MDVkZVx1MDVkOVx1MDVlN1x1MDVlOFx1MDVkNVx1MDVlNFx1MDVkNVx1
MDVkZiBcdTA1ZGJcdTA1ZGNcdTA1ZTRcdTA1ZDkgXHUwNWRlXHUwNWUyXHUwNWRjXHUwNWQ0LiIs
CiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAg
InRleHQiOiAiXHUwNWRiXHUwNWQxXHUwNWQ0IFx1MDVkZVx1MDVkNlx1MDVkMlx1MDVkZiBcdTA1
ZDVcdTA1ZGVcdTA1ZDBcdTA1ZDVcdTA1ZDVcdTA1ZThcdTA1ZTgsIFx1MDVkNFx1MDVlOVx1MDVl
YVx1MDVlNyBcdTA1ZDRcdTA1ZWFcdTA1ZThcdTA1ZDBcdTA1ZDVcdTA1ZWEgXHUwNWQxLUJCLCBc
dTA1ZDVcdTA1ZDBcdTA1ZGMgXHUwNWVhXHUwNWQzXHUwNWQxXHUwNWU4IFx1MDVkMVx1MDVkNlx1
MDVkZVx1MDVkZiBcdTA1ZDRcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDhcdTA1ZDQuIiwKICAgICAg
ICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfQogICAgICBdLAogICAgICAiZWFjaCI6IFsKICAg
ICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZTlcdTA1ZGVcdTA1ZDVcdTA1ZTggXHUwNWUy
XHUwNWRjIFx1MDVlOVx1MDVlN1x1MDVkOCBcdTA1ZDFcdTA1ZDZcdTA1ZGVcdTA1ZGYgXHUwNWQ0
XHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQ4XHUwNWQ0LiBcdTA1ZDBcdTA1ZDdcdTA1ZThcdTA1ZDlc
dTA1ZDQgXHUwNWQ0XHUwNWQwXHUwNWQ2XHUwNWRmOiBcdTA1ZDZcdTA1ZGVcdTA1ZDZcdTA1ZDVc
dTA1ZGQgXHUwNWU5XHUwNWRjIDUwIEh6IChcdTA1ZTdcdTA1ZTZcdTA1ZDEgXHUwNWQ0XHUwNWRl
XHUwNWUxXHUwNWQyXHUwNWU4XHUwNWQ1XHUwNWVhKSA9IFx1MDVlOFx1MDVlMlx1MDVlOSBcdTA1
ZGVcdTA1ZDRcdTA1ZThcdTA1ZDNcdTA1ZDlcdTA1ZDUuIiwKICAgICAgICAgICJ3YWl0IjogIm5l
eHQiCiAgICAgICAgfQogICAgICBdLAogICAgICAiZmluaXNoIjogW10KICAgIH0sCiAgICB7CiAg
ICAgICJpZCI6ICJtMDgtcmFkaW8tb25vZmYtdXNiIiwKICAgICAgInN0YWdlIjogMiwKICAgICAg
InRpdGxlIjogIlx1MDVlOFx1MDVlMlx1MDVlOSBcdTA1ZGVcdTA1ZDlcdTA1ZTdcdTA1ZThcdTA1
ZDVcdTA1ZTRcdTA1ZDVcdTA1ZGY6IFx1MDVlOFx1MDVkM1x1MDVkOVx1MDVkNSBcdTA1ZGJcdTA1
ZDFcdTA1ZDVcdTA1ZDkgXHUwNWRlXHUwNWQ1XHUwNWRjIFx1MDVkM1x1MDVkNVx1MDVkY1x1MDVl
NyAoXHUwNWQzXHUwNWU4XHUwNWRhIFVTQikiLAogICAgICAid2h5IjogIlx1MDVkMFx1MDVkNVx1
MDVlYVx1MDVkNSBcdTA1ZGVcdTA1ZTFcdTA1ZGNcdTA1ZDVcdTA1ZGMgVVNCLCBcdTA1ZThcdTA1
ZTcgXHUwNWQ0XHUwNWU4XHUwNWQzXHUwNWQ5XHUwNWQ1IFx1MDVkZVx1MDVlOVx1MDVlYVx1MDVl
MFx1MDVkNCAoXHUwNWQzXHUwNWQ1XHUwNWRjXHUwNWU3IFx1MDVkMVx1MDVkNFx1MDVkZVx1MDVl
YVx1MDVlMFx1MDVkNCkuIFx1MDVkZVx1MDVlNFx1MDVlOFx1MDVkOVx1MDVkMyBcdTA1ZThcdTA1
ZTJcdTA1ZTkgXHUwNWU5XHUwNWQxXHUwNWQwIFx1MDVkZVx1MDVkNFx1MDVlOFx1MDVkM1x1MDVk
OVx1MDVkNSBcdTA1ZGVcdTA1ZThcdTA1ZTJcdTA1ZTkgXHUwNWU5XHUwNWRjIFx1MDVkNFx1MDVk
Y1x1MDVkNVx1MDVkNyBcdTA1ZTJcdTA1ZTZcdTA1ZGVcdTA1ZDUuIiwKICAgICAgIm1vZGUiOiAi
dXNiIiwKICAgICAgInJlY29yZCI6IHRydWUsCiAgICAgICJzZXR0bGVfcyI6IDUsCiAgICAgICJn
ZWFyIjogWwogICAgICAgICJcdTA1ZTFcdTA1ZTRcdTA1ZDVcdTA1ZDIgXHUwNWQwXHUwNWQ1IFx1
MDVkZVx1MDVkMlx1MDVkMVx1MDVlYSIKICAgICAgXSwKICAgICAgInNldHVwIjogWwogICAgICAg
ICJ7bWljfSBcdTA1ZDEtVVNCLCBnYWluIDI0LCBcdTA1ZDdcdTA1ZDNcdTA1ZTggXHUwNWU5XHUw
NWU3XHUwNWQ4LiIKICAgICAgXSwKICAgICAgInBhcmFtcyI6IHsKICAgICAgICAibGluayI6ICJ1
c2IiLAogICAgICAgICJzcmMiOiAibWljIiwKICAgICAgICAicmF0ZSI6IDE2MDAwLAogICAgICAg
ICJjb2RlYyI6ICJwY20xNiIsCiAgICAgICAgImdhaW4iOiAyNAogICAgICB9LAogICAgICAic3dl
ZXAiOiB7CiAgICAgICAgImtleSI6ICJyYWRpbyIsCiAgICAgICAgInZhbHVlcyI6IFsKICAgICAg
ICAgIDAsCiAgICAgICAgICAxCiAgICAgICAgXQogICAgICB9LAogICAgICAic3RlcF9zIjogMTAs
CiAgICAgICJzaWduYWwiOiAic2lsZW5jZSIsCiAgICAgICJtZXRyaWNzIjogWwogICAgICAgICJm
bG9vcl9kYmZzIiwKICAgICAgICAibGV2ZWxfZGJmcyIsCiAgICAgICAgInBlYWtfZGJmcyIsCiAg
ICAgICAgImRjIgogICAgICBdLAogICAgICAibWFudWFsIjogWwogICAgICAgICJub3RlcyIKICAg
ICAgXSwKICAgICAgInByZXAiOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ1
XHUwNWQzXHUwNWQwIFx1MDVlOVx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZGVcdTA1ZDZc
dTA1ZDlcdTA1ZGYgXHUwNWQwXHUwNWVhIHttaWN9OiAzLjkwIFYsIFx1MDVkNFx1MDVkMlx1MDVk
MVx1MDVkY1x1MDVkNCAwLjUwIEEsIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVkNCBcdTA1
ZDNcdTA1ZDVcdTA1ZGNcdTA1ZTdcdTA1ZWEsIFx1MDVkN1x1MDVkNVx1MDVkOFx1MDVkOVx1MDVk
ZCBcdTA1ZTJcdTA1ZGMgQkFUKy9CQVRcdTIyMTIuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQi
LAogICAgICAgICAgImNhYmxlIjogImN1dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAg
ICJ0ZXh0IjogIlx1MDVkNVx1MDVkM1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZGJcdTA1ZDFcdTA1
ZGMgXHUwNWQ0XHUwNWQ3XHUwNWVhXHUwNWQ1XHUwNWRhIFx1MDVkZVx1MDVkN1x1MDVkMVx1MDVl
OCBcdTA1ZDBcdTA1ZWEge21pY30gXHUwNWRjLUJCLiIsCiAgICAgICAgICAid2FpdCI6ICJtaWNf
dXNiX29uIiwKICAgICAgICAgICJjYWJsZSI6ICJjdXQiCiAgICAgICAgfSwKICAgICAgICB7CiAg
ICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDFcdTA1ZTggXHUwNWQwXHUwNWVhIHttaWN9IFx1
MDVkMVx1MDVkYlx1MDVkMVx1MDVkYyBVU0IgXHUwNWRjLUJCLiIsCiAgICAgICAgICAid2FpdCI6
ICJtaWNfdXNiX29uIiwKICAgICAgICAgICJjYWJsZSI6ICJyZWd1bGFyIgogICAgICAgIH0sCiAg
ICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWUwXHUwNWQ3IFx1MDVkMFx1MDVl
YSB7bWljfSBcdTA1ZTJcdTA1ZGMgXHUwNWUxXHUwNWU0XHUwNWQ1XHUwNWQyIFx1MDVkMFx1MDVk
NSBcdTA1ZGVcdTA1ZDJcdTA1ZDFcdTA1ZWEgXHUwNWRlXHUwNWU3XHUwNWQ1XHUwNWU0XHUwNWRj
XHUwNWVhLCBcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWQ0XHUwNWRlXHUwNWQ5XHUwNWU3XHUwNWU4
XHUwNWQ1XHUwNWU0XHUwNWQ1XHUwNWRmIFx1MDVkYlx1MDVkY1x1MDVlNFx1MDVkOSBcdTA1ZGVc
dTA1ZTJcdTA1ZGNcdTA1ZDQuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwK
ICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGJcdTA1ZDFcdTA1ZDQgXHUwNWRlXHUw
NWQ2XHUwNWQyXHUwNWRmIFx1MDVkNVx1MDVkZVx1MDVkMFx1MDVkNVx1MDVkNVx1MDVlOFx1MDVl
OCwgXHUwNWQ0XHUwNWU5XHUwNWVhXHUwNWU3IFx1MDVkNFx1MDVlYVx1MDVlOFx1MDVkMFx1MDVk
NVx1MDVlYSBcdTA1ZDEtQkIsIFx1MDVkNVx1MDVkMFx1MDVkYyBcdTA1ZWFcdTA1ZDNcdTA1ZDFc
dTA1ZTggXHUwNWQxXHUwNWQ2XHUwNWRlXHUwNWRmIFx1MDVkNFx1MDVkNFx1MDVlN1x1MDVkY1x1
MDVkOFx1MDVkNC4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0s
CiAgICAgICJlYWNoIjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVlOVx1MDVk
ZVx1MDVkNVx1MDVlOCBcdTA1ZTJcdTA1ZGMgXHUwNWU5XHUwNWU3XHUwNWQ4IFx1MDVkMVx1MDVk
Nlx1MDVkZVx1MDVkZiBcdTA1ZDRcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDhcdTA1ZDQuIFx1MDVk
Y1x1MDVkN1x1MDVlNSBcIlx1MDVkNFx1MDVkMVx1MDVkMFwiLiIsCiAgICAgICAgICAid2FpdCI6
ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImZpbmlzaCI6IFtdCiAgICB9LAogICAg
ewogICAgICAiaWQiOiAibTA5LWRpZ2l0YWwtZmxvb3IiLAogICAgICAic3RhZ2UiOiAyLAogICAg
ICAidGl0bGUiOiAiXHUwNWU4XHUwNWU2XHUwNWU0XHUwNWQ0IFx1MDVkM1x1MDVkOVx1MDVkMlx1
MDVkOVx1MDVkOFx1MDVkY1x1MDVkOVx1MDVlYTogXHUwNWU5XHUwNWU3XHUwNWQ4IFx1MDVkNVx1
MDVkOFx1MDVkNVx1MDVkZiBcdTA1ZTRcdTA1ZTBcdTA1ZDlcdTA1ZGVcdTA1ZDkgXHUwNWQzXHUw
NWU4XHUwNWRhIFx1MDVkNFx1MDVlOFx1MDVkM1x1MDVkOVx1MDVkNSIsCiAgICAgICJ3aHkiOiAi
XHUwNWRlXHUwNWU3XHUwNWQ1XHUwNWU4IFx1MDVlNFx1MDVlMFx1MDVkOVx1MDVkZVx1MDVkOSBc
dTA1ZDFcdTA1ZGNcdTA1ZDkgXHUwNWQwXHUwNWU3XHUwNWQ1XHUwNWUxXHUwNWQ4XHUwNWQ5XHUw
NWU3XHUwNWQ0IFx1MDVkZVx1MDVlOFx1MDVkMFx1MDVkNCBcdTA1ZGVcdTA1ZDQgXHUwNWQ0XHUw
NWU3XHUwNWQ5XHUwNWU5XHUwNWQ1XHUwNWU4IFx1MDVkNVx1MDVkNFx1MDVlN1x1MDVkNVx1MDVk
M1x1MDVlNyBcdTA1ZTJcdTA1ZDVcdTA1ZTlcdTA1ZDlcdTA1ZGQgXHUwNWRjXHUwNWQxXHUwNWQz
LiBcdTA1ZGJcdTA1ZGMgXHUwNWU4XHUwNWUyXHUwNWU5IFx1MDVkYlx1MDVkMFx1MDVkZiBcdTA1
ZGNcdTA1ZDAgXHUwNWQxXHUwNWQwIFx1MDVkZVx1MDVkNFx1MDVkZVx1MDVkOVx1MDVlN1x1MDVl
OFx1MDVkNVx1MDVlNFx1MDVkNVx1MDVkZi4iLAogICAgICAibW9kZSI6ICJ1c2IiLAogICAgICAi
cmVjb3JkIjogdHJ1ZSwKICAgICAgInNldHRsZV9zIjogNSwKICAgICAgImdlYXIiOiBbXSwKICAg
ICAgInNldHVwIjogWwogICAgICAgICJ7bWljfSBcdTA1ZDEtVVNCIFx1MDVkY1x1MDVlOVx1MDVk
Y1x1MDVkOVx1MDVkOFx1MDVkNCwgXHUwNWQwXHUwNWQ1XHUwNWQzXHUwNWQ5XHUwNWQ1IFx1MDVk
MVx1MDVlOFx1MDVkM1x1MDVkOVx1MDVkNSBcdTA1ZGMte2RvbmdsZX0gXHUwNWRlXHUwNWQ4XHUw
NWU4IFx1MDVkMFx1MDVkN1x1MDVkMy4iCiAgICAgIF0sCiAgICAgICJwYXJhbXMiOiB7CiAgICAg
ICAgImxpbmsiOiAiZXNwbm93IiwKICAgICAgICAicmF0ZSI6IDE2MDAwLAogICAgICAgICJjb2Rl
YyI6ICJwY20xNiIsCiAgICAgICAgImZyYW1lX21zIjogMjAsCiAgICAgICAgInR4cHdyIjogMTQs
CiAgICAgICAgImdhaW4iOiAwCiAgICAgIH0sCiAgICAgICJzd2VlcCI6IHsKICAgICAgICAia2V5
IjogInNyYyIsCiAgICAgICAgInZhbHVlcyI6IFsKICAgICAgICAgICJzaWxlbmNlIiwKICAgICAg
ICAgICJ0b25lIgogICAgICAgIF0KICAgICAgfSwKICAgICAgInN0ZXBfcyI6IDEwLAogICAgICAi
c2lnbmFsIjogIm5vbmUiLAogICAgICAibWV0cmljcyI6IFsKICAgICAgICAibGV2ZWxfZGJmcyIs
CiAgICAgICAgImZsb29yX2RiZnMiLAogICAgICAgICJzbnJfZGIiLAogICAgICAgICJ0aGRfcGN0
IiwKICAgICAgICAibG9zc19wY3QiLAogICAgICAgICJkcm9wb3V0cyIKICAgICAgXSwKICAgICAg
Im1hbnVhbCI6IFsKICAgICAgICAibm90ZXMiCiAgICAgIF0sCiAgICAgICJwcmVwIjogWwogICAg
ICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVkM1x1MDVkMCBcdTA1ZTlcdTA1ZDRc
dTA1ZTFcdTA1ZTRcdTA1ZTcgXHUwNWRlXHUwNWQ2XHUwNWQ5XHUwNWRmIFx1MDVkMFx1MDVlYSB7
bWljfTogMy45MCBWLCBcdTA1ZDRcdTA1ZDJcdTA1ZDFcdTA1ZGNcdTA1ZDQgMC41MCBBLCBcdTA1
ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZDQgXHUwNWQzXHUwNWQ1XHUwNWRjXHUwNWU3XHUwNWVh
LCBcdTA1ZDdcdTA1ZDVcdTA1ZDhcdTA1ZDlcdTA1ZGQgXHUwNWUyXHUwNWRjIEJBVCsvQkFUXHUy
MjEyLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IiwKICAgICAgICAgICJjYWJsZSI6ICJjdXQi
CiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1
ZDAgXHUwNWU5XHUwNWQ0XHUwNWRiXHUwNWQxXHUwNWRjIFx1MDVkNFx1MDVkN1x1MDVlYVx1MDVk
NVx1MDVkYSBcdTA1ZGVcdTA1ZDdcdTA1ZDFcdTA1ZTggXHUwNWQwXHUwNWVhIHttaWN9IFx1MDVk
Yy1CQi4iLAogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vbiIsCiAgICAgICAgICAiY2FibGUi
OiAiY3V0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUw
NWQxXHUwNWU4IFx1MDVkMFx1MDVlYSB7bWljfSBcdTA1ZDFcdTA1ZGJcdTA1ZDFcdTA1ZGMgVVNC
IFx1MDVkYy1CQi4iLAogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vbiIsCiAgICAgICAgICAi
Y2FibGUiOiAicmVndWxhciIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0Ijog
Ilx1MDVkNFx1MDVlMFx1MDVkNyBcdTA1ZDBcdTA1ZWEge21pY30gMSBcdTA1ZGVcdTA1ZDhcdTA1
ZTggXHUwNWRlLXtkb25nbGV9LCBcdTA1ZTlcdTA1ZTBcdTA1ZDlcdTA1ZDRcdTA1ZGQgXHUwNWUy
XHUwNWRjIFx1MDVkNFx1MDVlOVx1MDVkNVx1MDVkY1x1MDVkN1x1MDVkZiwgXHUwNWQxXHUwNWRj
XHUwNWQ5IFx1MDVkN1x1MDVlNFx1MDVlNlx1MDVkOVx1MDVkZCBcdTA1ZDFcdTA1ZDlcdTA1ZTBc
dTA1ZDlcdTA1ZDRcdTA1ZGQuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfQog
ICAgICBdLAogICAgICAiZWFjaCI6IFsKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1
ZDBcdTA1ZDlcdTA1ZGYgXHUwNWU2XHUwNWQ1XHUwNWU4XHUwNWRhIFx1MDVkMVx1MDVlOFx1MDVk
ZVx1MDVlN1x1MDVkNVx1MDVkYyBcdTA1ZDBcdTA1ZDUgXHUwNWQxXHUwNWU5XHUwNWU3XHUwNWQ4
LiBcdTA1ZGNcdTA1ZDdcdTA1ZTUgXCJcdTA1ZDRcdTA1ZDFcdTA1ZDBcIi4iLAogICAgICAgICAg
IndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJmaW5pc2giOiBbXQogICAg
fSwKICAgIHsKICAgICAgImlkIjogImMwMS1jb2RlYy04ayIsCiAgICAgICJzdGFnZSI6IDMsCiAg
ICAgICJ0aXRsZSI6ICJcdTA1ZGVcdTA1ZDhcdTA1ZThcdTA1ZDlcdTA1ZTZcdTA1ZWEgXHUwNWU3
XHUwNWQ1XHUwNWQzXHUwNWU3OiA4MDAwIEh6IiwKICAgICAgIndoeSI6ICJcdTA1ZGJcdTA1ZGVc
dTA1ZDQgXHUwNWQwXHUwNWQ5XHUwNWRiXHUwNWQ1XHUwNWVhIFx1MDVkNVx1MDVkYlx1MDVkZVx1
MDVkNCBcdTA1ZTdcdTA1ZTZcdTA1ZDEgXHUwNWUwXHUwNWVhXHUwNWQ1XHUwNWUwXHUwNWQ5XHUw
NWRkIFx1MDVkYlx1MDVkYyBcdTA1ZTdcdTA1ZDVcdTA1ZDNcdTA1ZTcgXHUwNWUwXHUwNWQ1XHUw
NWVhXHUwNWRmIFx1MDVkMVx1MDVlN1x1MDVlNlx1MDVkMSBcdTA1ZDhcdTA1ZGNcdTA1ZTRcdTA1
ZDVcdTA1ZTBcdTA1ZDkuIFx1MDVkN1x1MDVkY1x1MDVlNyAxIFx1MDVlOVx1MDVkYyBcdTA1ZDhc
dTA1ZDFcdTA1ZGNcdTA1ZWEgXHUwNWU3XHUwNWQ1XHUwNWQzXHUwNWU3IFx1MDVkZVx1MDVkNVx1
MDVkYyBcdTA1ZTdcdTA1ZTZcdTA1ZDEuIiwKICAgICAgIm1vZGUiOiAidXNiIiwKICAgICAgInJl
Y29yZCI6IHRydWUsCiAgICAgICJzZXR0bGVfcyI6IDUsCiAgICAgICJnZWFyIjogW10sCiAgICAg
ICJzZXR1cCI6IFsKICAgICAgICAie21pY30gXHUwNWQxLVVTQiBcdTA1ZGNcdTA1ZTlcdTA1ZGNc
dTA1ZDlcdTA1ZDhcdTA1ZDQsIFx1MDVkOFx1MDVkNVx1MDVkZiBcdTA1ZTRcdTA1ZTBcdTA1ZDlc
dTA1ZGVcdTA1ZDksIFx1MDVkMFx1MDVkNVx1MDVkM1x1MDVkOVx1MDVkNSBcdTA1ZDFcdTA1ZThc
dTA1ZDNcdTA1ZDlcdTA1ZDUgXHUwNWRjLXtkb25nbGV9IFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1
ZDBcdTA1ZDdcdTA1ZDMuIgogICAgICBdLAogICAgICAicGFyYW1zIjogewogICAgICAgICJsaW5r
IjogImVzcG5vdyIsCiAgICAgICAgInNyYyI6ICJ0b25lIiwKICAgICAgICAicmF0ZSI6IDgwMDAs
CiAgICAgICAgImZyYW1lX21zIjogMjAsCiAgICAgICAgInR4cHdyIjogMTQKICAgICAgfSwKICAg
ICAgInN3ZWVwIjogewogICAgICAgICJrZXkiOiAiY29kZWMiLAogICAgICAgICJ2YWx1ZXMiOiBb
CiAgICAgICAgICAicGNtMTYiLAogICAgICAgICAgInBjbTgiLAogICAgICAgICAgInVsYXciLAog
ICAgICAgICAgImFkcGNtIgogICAgICAgIF0KICAgICAgfSwKICAgICAgInN0ZXBfcyI6IDEwLAog
ICAgICAic2lnbmFsIjogIm5vbmUiLAogICAgICAibWV0cmljcyI6IFsKICAgICAgICAic25yX2Ri
IiwKICAgICAgICAidGhkX3BjdCIsCiAgICAgICAgImticHMiLAogICAgICAgICJsb3NzX3BjdCIs
CiAgICAgICAgImppdHRlcl9tcyIKICAgICAgXSwKICAgICAgIm1hbnVhbCI6IFsKICAgICAgICAi
cmF0aW5nIiwKICAgICAgICAibm90ZXMiCiAgICAgIF0sCiAgICAgICJwcmVwIjogWwogICAgICAg
IHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVkM1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1
ZTFcdTA1ZTRcdTA1ZTcgXHUwNWRlXHUwNWQ2XHUwNWQ5XHUwNWRmIFx1MDVkMFx1MDVlYSB7bWlj
fTogMy45MCBWLCBcdTA1ZDRcdTA1ZDJcdTA1ZDFcdTA1ZGNcdTA1ZDQgMC41MCBBLCBcdTA1ZDlc
dTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZDQgXHUwNWQzXHUwNWQ1XHUwNWRjXHUwNWU3XHUwNWVhLCBc
dTA1ZDdcdTA1ZDVcdTA1ZDhcdTA1ZDlcdTA1ZGQgXHUwNWUyXHUwNWRjIEJBVCsvQkFUXHUyMjEy
LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IiwKICAgICAgICAgICJjYWJsZSI6ICJjdXQiCiAg
ICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAg
XHUwNWU5XHUwNWQ0XHUwNWRiXHUwNWQxXHUwNWRjIFx1MDVkNFx1MDVkN1x1MDVlYVx1MDVkNVx1
MDVkYSBcdTA1ZGVcdTA1ZDdcdTA1ZDFcdTA1ZTggXHUwNWQwXHUwNWVhIHttaWN9IFx1MDVkYy1C
Qi4iLAogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vbiIsCiAgICAgICAgICAiY2FibGUiOiAi
Y3V0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQx
XHUwNWU4IFx1MDVkMFx1MDVlYSB7bWljfSBcdTA1ZDFcdTA1ZGJcdTA1ZDFcdTA1ZGMgVVNCIFx1
MDVkYy1CQi4iLAogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vbiIsCiAgICAgICAgICAiY2Fi
bGUiOiAicmVndWxhciIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1
MDVkNFx1MDVlMFx1MDVkNyBcdTA1ZDBcdTA1ZWEge21pY30gMSBcdTA1ZGVcdTA1ZDhcdTA1ZTgg
XHUwNWRlLXtkb25nbGV9LCBcdTA1ZTlcdTA1ZTBcdTA1ZDlcdTA1ZDRcdTA1ZGQgXHUwNWUyXHUw
NWRjIFx1MDVkNFx1MDVlOVx1MDVkNVx1MDVkY1x1MDVkN1x1MDVkZiwgXHUwNWQxXHUwNWRjXHUw
NWQ5IFx1MDVkN1x1MDVlNFx1MDVlNlx1MDVkOVx1MDVkZCBcdTA1ZDFcdTA1ZDlcdTA1ZTBcdTA1
ZDlcdTA1ZDRcdTA1ZGQuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAg
ICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGVcdTA1ZTJcdTA1ZGJcdTA1ZTlcdTA1ZDlc
dTA1ZDUgXHUwNWQwXHUwNWRjIFx1MDVlYVx1MDVkNlx1MDVkOVx1MDVkNiBcdTA1ZDNcdTA1ZDFc
dTA1ZTggXHUwNWUyXHUwNWQzIFx1MDVlMVx1MDVkNVx1MDVlMyBcdTA1ZDRcdTA1ZDFcdTA1ZDNc
dTA1ZDlcdTA1ZTdcdTA1ZDQuIFx1MDVkY1x1MDVkN1x1MDVlNSBcIlx1MDVkNFx1MDVkMVx1MDVk
MFwiLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAg
ImZpbmlzaCI6IFtdCiAgICB9LAogICAgewogICAgICAiaWQiOiAiYzAyLWNvZGVjLTE2ayIsCiAg
ICAgICJzdGFnZSI6IDMsCiAgICAgICJ0aXRsZSI6ICJcdTA1ZGVcdTA1ZDhcdTA1ZThcdTA1ZDlc
dTA1ZTZcdTA1ZWEgXHUwNWU3XHUwNWQ1XHUwNWQzXHUwNWU3OiAxNjAwMCBIeiIsCiAgICAgICJ3
aHkiOiAiXHUwNWQwXHUwNWQ1XHUwNWVhXHUwNWQ0IFx1MDVkNFx1MDVlOVx1MDVkNVx1MDVkNVx1
MDVkMFx1MDVkNCBcdTA1ZDFcdTA1ZTdcdTA1ZTZcdTA1ZDEgXHUwNWU5XHUwNWRlXHUwNWVhXHUw
NWQ1XHUwNWRiXHUwNWUwXHUwNWRmIFx1MDVkY1x1MDVkZVx1MDVkNVx1MDVlNlx1MDVlOCwgXHUw
NWRiXHUwNWQ1XHUwNWRjXHUwNWRjIFx1MDVkNlx1MDVlOFx1MDVkZCBcdTA1ZGNcdTA1ZGJcdTA1
ZGMgXHUwNWU3XHUwNWQ1XHUwNWQzXHUwNWU3LiBcdTA1ZDdcdTA1ZGNcdTA1ZTcgMiBcdTA1ZTlc
dTA1ZGMgXHUwNWQ0XHUwNWQ4XHUwNWQxXHUwNWRjXHUwNWQ0LiIsCiAgICAgICJtb2RlIjogInBv
d2VyIiwKICAgICAgInJlY29yZCI6IHRydWUsCiAgICAgICJzZXR0bGVfcyI6IDE1LAogICAgICAi
Z2VhciI6IFsKICAgICAgICAiXHUwNWUxXHUwNWU0XHUwNWU3IiwKICAgICAgICAiXHUwNWRlXHUw
NWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgKFx1MDVkNlx1MDVlOFx1
MDVkZCkiLAogICAgICAgICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1
ZDhcdTA1ZTggQiAoXHUwNWRlXHUwNWVhXHUwNWQ3KSIKICAgICAgXSwKICAgICAgInNldHVwIjog
WwogICAgICAgICJcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUwNWQzXHUwNWU4XHUwNWRhIFx1MDVkZVx1
MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBLCBcdTA1ZGVcdTA1ZDVc
dTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiBcdTA1ZTJcdTA1ZGMgXHUwNWQ0
XHUwNWU0XHUwNWQzXHUwNWQ5XHUwNWRkLCB7ZG9uZ2xlfSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUw
NWQwXHUwNWQ3XHUwNWQzLiIKICAgICAgXSwKICAgICAgInBhcmFtcyI6IHsKICAgICAgICAibGlu
ayI6ICJlc3Bub3ciLAogICAgICAgICJzcmMiOiAidG9uZSIsCiAgICAgICAgInJhdGUiOiAxNjAw
MCwKICAgICAgICAiZnJhbWVfbXMiOiAyMCwKICAgICAgICAidHhwd3IiOiAxNAogICAgICB9LAog
ICAgICAic3dlZXAiOiB7CiAgICAgICAgImtleSI6ICJjb2RlYyIsCiAgICAgICAgInZhbHVlcyI6
IFsKICAgICAgICAgICJwY20xNiIsCiAgICAgICAgICAicGNtOCIsCiAgICAgICAgICAidWxhdyIs
CiAgICAgICAgICAiYWRwY20iCiAgICAgICAgXQogICAgICB9LAogICAgICAic3RlcF9zIjogMTAs
CiAgICAgICJzaWduYWwiOiAibm9uZSIsCiAgICAgICJtZXRyaWNzIjogWwogICAgICAgICJzbnJf
ZGIiLAogICAgICAgICJ0aGRfcGN0IiwKICAgICAgICAia2JwcyIsCiAgICAgICAgImxvc3NfcGN0
IiwKICAgICAgICAiaml0dGVyX21zIgogICAgICBdLAogICAgICAibWFudWFsIjogWwogICAgICAg
ICJyYXRpbmciLAogICAgICAgICJtQV9hdmciLAogICAgICAgICJWIiwKICAgICAgICAibm90ZXMi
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
IjogIm5leHQiCiAgICAgICAgfQogICAgICBdLAogICAgICAiZWFjaCI6IFsKICAgICAgICB7CiAg
ICAgICAgICAidGV4dCI6ICJcdTA1ZDFcdTA1ZDZcdTA1ZGVcdTA1ZGYgXHUwNWQ0XHUwNWQ0XHUw
NWU3XHUwNWRjXHUwNWQ4XHUwNWQ0IFx1MDVkNFx1MDVlMVx1MDVlYVx1MDVkYlx1MDVkYyBcdTA1
ZTJcdTA1ZGMgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4
IEEgXHUwNWQ1XHUwNWQ2XHUwNWRiXHUwNWQ1XHUwNWU4IFx1MDVlMlx1MDVlOFx1MDVkYSBcdTA1
ZGVcdTA1ZGVcdTA1ZDVcdTA1ZTZcdTA1ZTIuIFx1MDVkMVx1MDVlMVx1MDVkNVx1MDVlMyBcdTA1
ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDMgXHUwNWQwXHUwNWQ1XHUwNWVhXHUwNWQ1IChtQSkgXHUwNWQ1
XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVkZVx1MDVlYVx1MDVkNyBcdTA1ZGVcdTA1ZGVcdTA1ZDVc
dTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiAoVikuIiwKICAgICAgICAgICJ3
YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1
ZDBcdTA1ZDdcdTA1ZThcdTA1ZDkgXHUwNWQ0XHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQ4XHUwNWQ0
IFx1MDVkNFx1MDVkMFx1MDVkNlx1MDVkZiBcdTA1ZGNcdTA1ZDQgXHUwNWQ1XHUwNWVhXHUwNWRm
IFx1MDVlNlx1MDVkOVx1MDVkNVx1MDVkZiAxIFx1MDVlMlx1MDVkMyA1LiIsCiAgICAgICAgICAi
d2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImZpbmlzaCI6IFtdCiAgICB9
LAogICAgewogICAgICAiaWQiOiAiYzAzLWNvZGVjLTMyayIsCiAgICAgICJzdGFnZSI6IDMsCiAg
ICAgICJ0aXRsZSI6ICJcdTA1ZGVcdTA1ZDhcdTA1ZThcdTA1ZDlcdTA1ZTZcdTA1ZWEgXHUwNWU3
XHUwNWQ1XHUwNWQzXHUwNWU3OiAzMjAwMCBIeiIsCiAgICAgICJ3aHkiOiAiXHUwNWQxXHUwNWU3
XHUwNWU2XHUwNWQxIFx1MDVkMlx1MDVkMVx1MDVkNVx1MDVkNCBwY20xNiBcdTA1ZDRcdTA1ZDVc
dTA1ZDAgNTEyIGticHMsIFx1MDVlN1x1MDVlOFx1MDVkNVx1MDVkMSBcdTA1ZGNcdTA1ZDJcdTA1
ZDFcdTA1ZDVcdTA1ZGMgXHUwNWU5XHUwNWRjIEVTUC1OT1cuIFx1MDVkZVx1MDVlOFx1MDVkMFx1
MDVkNCBcdTA1ZDBcdTA1ZDlcdTA1ZTRcdTA1ZDQgXHUwNWQ0XHUwNWU3XHUwNWQ5XHUwNWU5XHUw
NWQ1XHUwNWU4IFx1MDVkZVx1MDVlYVx1MDVkN1x1MDVkOVx1MDVkYyBcdTA1ZGNcdTA1ZDRcdTA1
ZDlcdTA1ZDdcdTA1ZTBcdTA1ZTcuIFx1MDVkN1x1MDVkY1x1MDVlNyAzIFx1MDVlOVx1MDVkYyBc
dTA1ZDRcdTA1ZDhcdTA1ZDFcdTA1ZGNcdTA1ZDQuIiwKICAgICAgIm1vZGUiOiAidXNiIiwKICAg
ICAgInJlY29yZCI6IHRydWUsCiAgICAgICJzZXR0bGVfcyI6IDUsCiAgICAgICJnZWFyIjogW10s
CiAgICAgICJzZXR1cCI6IFsKICAgICAgICAie21pY30gXHUwNWQxLVVTQiBcdTA1ZGNcdTA1ZTlc
dTA1ZGNcdTA1ZDlcdTA1ZDhcdTA1ZDQsIFx1MDVkOFx1MDVkNVx1MDVkZiBcdTA1ZTRcdTA1ZTBc
dTA1ZDlcdTA1ZGVcdTA1ZDksIFx1MDVkMFx1MDVkNVx1MDVkM1x1MDVkOVx1MDVkNSBcdTA1ZDFc
dTA1ZThcdTA1ZDNcdTA1ZDlcdTA1ZDUgXHUwNWRjLXtkb25nbGV9IFx1MDVkZVx1MDVkOFx1MDVl
OCBcdTA1ZDBcdTA1ZDdcdTA1ZDMuIgogICAgICBdLAogICAgICAicGFyYW1zIjogewogICAgICAg
ICJsaW5rIjogImVzcG5vdyIsCiAgICAgICAgInNyYyI6ICJ0b25lIiwKICAgICAgICAicmF0ZSI6
IDMyMDAwLAogICAgICAgICJmcmFtZV9tcyI6IDIwLAogICAgICAgICJ0eHB3ciI6IDE0CiAgICAg
IH0sCiAgICAgICJzd2VlcCI6IHsKICAgICAgICAia2V5IjogImNvZGVjIiwKICAgICAgICAidmFs
dWVzIjogWwogICAgICAgICAgInBjbTE2IiwKICAgICAgICAgICJwY204IiwKICAgICAgICAgICJ1
bGF3IiwKICAgICAgICAgICJhZHBjbSIKICAgICAgICBdCiAgICAgIH0sCiAgICAgICJzdGVwX3Mi
OiAxMCwKICAgICAgInNpZ25hbCI6ICJub25lIiwKICAgICAgIm1ldHJpY3MiOiBbCiAgICAgICAg
InNucl9kYiIsCiAgICAgICAgInRoZF9wY3QiLAogICAgICAgICJrYnBzIiwKICAgICAgICAibG9z
c19wY3QiLAogICAgICAgICJqaXR0ZXJfbXMiLAogICAgICAgICJkcm9wb3V0cyIKICAgICAgXSwK
ICAgICAgIm1hbnVhbCI6IFsKICAgICAgICAicmF0aW5nIiwKICAgICAgICAibm90ZXMiCiAgICAg
IF0sCiAgICAgICJwcmVwIjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1
MDVkM1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUwNWRlXHUwNWQ2XHUw
NWQ5XHUwNWRmIFx1MDVkMFx1MDVlYSB7bWljfTogMy45MCBWLCBcdTA1ZDRcdTA1ZDJcdTA1ZDFc
dTA1ZGNcdTA1ZDQgMC41MCBBLCBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZDQgXHUwNWQz
XHUwNWQ1XHUwNWRjXHUwNWU3XHUwNWVhLCBcdTA1ZDdcdTA1ZDVcdTA1ZDhcdTA1ZDlcdTA1ZGQg
XHUwNWUyXHUwNWRjIEJBVCsvQkFUXHUyMjEyLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IiwK
ICAgICAgICAgICJjYWJsZSI6ICJjdXQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAi
dGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWRiXHUwNWQxXHUwNWRj
IFx1MDVkNFx1MDVkN1x1MDVlYVx1MDVkNVx1MDVkYSBcdTA1ZGVcdTA1ZDdcdTA1ZDFcdTA1ZTgg
XHUwNWQwXHUwNWVhIHttaWN9IFx1MDVkYy1CQi4iLAogICAgICAgICAgIndhaXQiOiAibWljX3Vz
Yl9vbiIsCiAgICAgICAgICAiY2FibGUiOiAiY3V0IgogICAgICAgIH0sCiAgICAgICAgewogICAg
ICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVkMFx1MDVlYSB7bWljfSBcdTA1
ZDFcdTA1ZGJcdTA1ZDFcdTA1ZGMgVVNCIFx1MDVkYy1CQi4iLAogICAgICAgICAgIndhaXQiOiAi
bWljX3VzYl9vbiIsCiAgICAgICAgICAiY2FibGUiOiAicmVndWxhciIKICAgICAgICB9LAogICAg
ICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVlMFx1MDVkNyBcdTA1ZDBcdTA1ZWEg
e21pY30gMSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWRlLXtkb25nbGV9LCBcdTA1ZTlcdTA1ZTBc
dTA1ZDlcdTA1ZDRcdTA1ZGQgXHUwNWUyXHUwNWRjIFx1MDVkNFx1MDVlOVx1MDVkNVx1MDVkY1x1
MDVkN1x1MDVkZiwgXHUwNWQxXHUwNWRjXHUwNWQ5IFx1MDVkN1x1MDVlNFx1MDVlNlx1MDVkOVx1
MDVkZCBcdTA1ZDFcdTA1ZDlcdTA1ZTBcdTA1ZDlcdTA1ZDRcdTA1ZGQuIiwKICAgICAgICAgICJ3
YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1
ZGVcdTA1ZTJcdTA1ZGJcdTA1ZTlcdTA1ZDlcdTA1ZDUgXHUwNWQwXHUwNWRjIFx1MDVlYVx1MDVk
Nlx1MDVkOVx1MDVkNiBcdTA1ZDNcdTA1ZDFcdTA1ZTggXHUwNWUyXHUwNWQzIFx1MDVlMVx1MDVk
NVx1MDVlMyBcdTA1ZDRcdTA1ZDFcdTA1ZDNcdTA1ZDlcdTA1ZTdcdTA1ZDQuIFx1MDVkY1x1MDVk
N1x1MDVlNSBcIlx1MDVkNFx1MDVkMVx1MDVkMFwiLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0
IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImZpbmlzaCI6IFtdCiAgICB9LAogICAgewogICAg
ICAiaWQiOiAiYzA0LWNvZGVjLXNwZWVjaCIsCiAgICAgICJzdGFnZSI6IDMsCiAgICAgICJ0aXRs
ZSI6ICJcdTA1ZTdcdTA1ZDVcdTA1ZDNcdTA1ZTdcdTA1ZDlcdTA1ZGQgXHUwNWUyXHUwNWRjIFx1
MDVkM1x1MDVkOVx1MDVkMVx1MDVkNVx1MDVlOCBcdTA1ZDBcdTA1ZGVcdTA1ZDlcdTA1ZWFcdTA1
ZDkiLAogICAgICAid2h5IjogIlx1MDVkOFx1MDVkNVx1MDVkZiBcdTA1ZGNcdTA1ZDAgXHUwNWQ3
XHUwNWQ1XHUwNWU5XHUwNWUzIFx1MDVkMFx1MDVlYSBcdTA1ZGJcdTA1ZGMgXHUwNWQ0XHUwNWQw
XHUwNWU4XHUwNWQ4XHUwNWQ5XHUwNWU0XHUwNWU3XHUwNWQ4XHUwNWQ5XHUwNWRkIChcdTA1ZGNc
dTA1ZGVcdTA1ZTlcdTA1ZGMgQURQQ00gXHUwNWUyXHUwNWRjIFx1MDVlMlx1MDVkOVx1MDVlNlx1
MDVkNVx1MDVlOFx1MDVkOVx1MDVkZCkuIFx1MDVkYlx1MDVkMFx1MDVkZiBcdTA1ZGVcdTA1ZTlc
dTA1ZDVcdTA1ZDVcdTA1ZDlcdTA1ZGQgXHUwNWU3XHUwNWQ1XHUwNWQzXHUwNWU3XHUwNWQ5XHUw
NWRkIFx1MDVkMVx1MDVkMFx1MDVkNVx1MDVkNlx1MDVkZi4iLAogICAgICAibW9kZSI6ICJ1c2Ii
LAogICAgICAicmVjb3JkIjogdHJ1ZSwKICAgICAgInNldHRsZV9zIjogNSwKICAgICAgImdlYXIi
OiBbXSwKICAgICAgInNldHVwIjogWwogICAgICAgICJ7bWljfSBcdTA1ZDEtVVNCIFx1MDVkY1x1
MDVlOVx1MDVkY1x1MDVkOVx1MDVkOFx1MDVkNCwgXHUwNWQwXHUwNWQ1XHUwNWQzXHUwNWQ5XHUw
NWQ1IFx1MDVkMVx1MDVlOFx1MDVkM1x1MDVkOVx1MDVkNSBcdTA1ZGMte2RvbmdsZX0gXHUwNWRl
XHUwNWQ4XHUwNWU4IFx1MDVkMFx1MDVkN1x1MDVkMywgXHUwNWQwXHUwNWVhXHUwNWQ0IFx1MDVk
ZVx1MDVkM1x1MDVkMVx1MDVlOCBcdTA1ZGVcdTA1ZGVcdTA1ZDhcdTA1ZTguIgogICAgICBdLAog
ICAgICAicGFyYW1zIjogewogICAgICAgICJsaW5rIjogImVzcG5vdyIsCiAgICAgICAgInNyYyI6
ICJtaWMiLAogICAgICAgICJyYXRlIjogMTYwMDAsCiAgICAgICAgImZyYW1lX21zIjogMjAsCiAg
ICAgICAgInR4cHdyIjogMTQsCiAgICAgICAgImdhaW4iOiAxMgogICAgICB9LAogICAgICAic3dl
ZXAiOiB7CiAgICAgICAgImtleSI6ICJjb2RlYyIsCiAgICAgICAgInZhbHVlcyI6IFsKICAgICAg
ICAgICJwY20xNiIsCiAgICAgICAgICAicGNtOCIsCiAgICAgICAgICAidWxhdyIsCiAgICAgICAg
ICAiYWRwY20iCiAgICAgICAgXQogICAgICB9LAogICAgICAic3RlcF9zIjogMTIsCiAgICAgICJz
aWduYWwiOiAic3BlZWNoIiwKICAgICAgIm1ldHJpY3MiOiBbCiAgICAgICAgImxldmVsX2RiZnMi
LAogICAgICAgICJmbG9vcl9kYmZzIiwKICAgICAgICAia2JwcyIsCiAgICAgICAgImxvc3NfcGN0
IgogICAgICBdLAogICAgICAibWFudWFsIjogWwogICAgICAgICJyYXRpbmciLAogICAgICAgICJu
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
MDVkMFx1MDVlYSB7bWljfSAxIFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZGUte2RvbmdsZX0sIFx1
MDVlOVx1MDVlMFx1MDVkOVx1MDVkNFx1MDVkZCBcdTA1ZTJcdTA1ZGMgXHUwNWQ0XHUwNWU5XHUw
NWQ1XHUwNWRjXHUwNWQ3XHUwNWRmLCBcdTA1ZDFcdTA1ZGNcdTA1ZDkgXHUwNWQ3XHUwNWU0XHUw
NWU2XHUwNWQ5XHUwNWRkIFx1MDVkMVx1MDVkOVx1MDVlMFx1MDVkOVx1MDVkNFx1MDVkZC4iLAog
ICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0
ZXh0IjogIlx1MDVlOVx1MDVkMSAxIFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZGUte21pY30sIFx1
MDVlNFx1MDVlMFx1MDVkOVx1MDVkZCBcdTA1ZDBcdTA1ZGNcdTA1ZDlcdTA1ZDUuIiwKICAgICAg
ICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfQogICAgICBdLAogICAgICAiZWFjaCI6IFsKICAg
ICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGJcdTA1ZTlcdTA1ZDRcdTA1ZDRcdTA1ZTdc
dTA1ZGNcdTA1ZDhcdTA1ZDQgXHUwNWRlXHUwNWVhXHUwNWQ3XHUwNWQ5XHUwNWRjXHUwNWQ0LCBc
dTA1ZTdcdTA1ZThcdTA1ZDAgXHUwNWQxXHUwNWU3XHUwNWQ1XHUwNWRjIFx1MDVlOFx1MDVkMlx1
MDVkOVx1MDVkYyBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWRlXHUwNWUxXHUwNWU0XHUwNWU4XHUw
NWQ5XHUwNWRkIDEgXHUwNWUyXHUwNWQzIDIwLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0Igog
ICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQwXHUwNWQ3XHUwNWU4
XHUwNWQ5IFx1MDVkNFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkOFx1MDVkNCBcdTA1ZDRcdTA1ZDBc
dTA1ZDZcdTA1ZGYgXHUwNWQ1XHUwNWVhXHUwNWRmIFx1MDVlNlx1MDVkOVx1MDVkNVx1MDVkZiAx
IFx1MDVlMlx1MDVkMyA1LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAg
ICAgXSwKICAgICAgImZpbmlzaCI6IFtdCiAgICB9LAogICAgewogICAgICAiaWQiOiAiYzA1LXJh
dGUtcGNtMTYiLAogICAgICAic3RhZ2UiOiAzLAogICAgICAidGl0bGUiOiAiXHUwNWU3XHUwNWU2
XHUwNWQxIFx1MDVkM1x1MDVkMlx1MDVkOVx1MDVkZVx1MDVkNCBcdTA1ZTJcdTA1ZGQgcGNtMTY6
IFx1MDVlOFx1MDVkNVx1MDVkN1x1MDVkMSBcdTA1ZTRcdTA1ZTEgXHUwNWRlXHUwNWQ1XHUwNWRj
IFx1MDVlMlx1MDVkNVx1MDVkZVx1MDVlMSIsCiAgICAgICJ3aHkiOiAiXHUwNWRiXHUwNWRlXHUw
NWQ0IFx1MDVlOFx1MDVkNVx1MDVkN1x1MDVkMSBcdTA1ZTRcdTA1ZTEgXHUwNWRlXHUwNWU4XHUw
NWQ1XHUwNWQ1XHUwNWQ5XHUwNWQ3XHUwNWQ5XHUwNWRkIFx1MDVkMVx1MDVkYlx1MDVkYyBcdTA1
ZTdcdTA1ZTZcdTA1ZDEsIFx1MDVkNVx1MDVkZVx1MDVkNCBcdTA1ZDZcdTA1ZDQgXHUwNWUyXHUw
NWQ1XHUwNWRjXHUwNWQ0IFx1MDVkMVx1MDVlN1x1MDVlNlx1MDVkMSBcdTA1ZTBcdTA1ZWFcdTA1
ZDVcdTA1ZTBcdTA1ZDlcdTA1ZGQsIFx1MDVkMFx1MDVkNVx1MDVkMVx1MDVkM1x1MDVkZiBcdTA1
ZDVcdTA1ZDZcdTA1ZThcdTA1ZGQuIDQ0MTAwIFx1MDVlMlx1MDVkZCBwY20xNiBcdTA1ZDRcdTA1
ZDVcdTA1ZDAgNzA2IGticHMuIiwKICAgICAgIm1vZGUiOiAicG93ZXIiLAogICAgICAicmVjb3Jk
IjogdHJ1ZSwKICAgICAgInNldHRsZV9zIjogMTUsCiAgICAgICJnZWFyIjogWwogICAgICAgICJc
dTA1ZTFcdTA1ZTRcdTA1ZTciLAogICAgICAgICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1
ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSAoXHUwNWQ2XHUwNWU4XHUwNWRkKSIsCiAgICAgICAgIlx1
MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIChcdTA1ZGVc
dTA1ZWFcdTA1ZDcpIiwKICAgICAgICAiXHUwNWU4XHUwNWRlXHUwNWU3XHUwNWQ1XHUwNWRjIFx1
MDVlOVx1MDVkYyBCQiIKICAgICAgXSwKICAgICAgInNldHVwIjogWwogICAgICAgICJcdTA1ZTFc
dTA1ZTRcdTA1ZTcgXHUwNWQzXHUwNWU4XHUwNWRhIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1
MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBLCB7bWljfSAzMCBcdTA1ZTFcIlx1MDVkZSBcdTA1ZGVc
dTA1ZDRcdTA1ZThcdTA1ZGVcdTA1ZTdcdTA1ZDVcdTA1ZGMgXHUwNWU5XHUwNWRjIEJCLCB7ZG9u
Z2xlfSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWQwXHUwNWQ3XHUwNWQzLiIKICAgICAgXSwKICAg
ICAgInBhcmFtcyI6IHsKICAgICAgICAibGluayI6ICJlc3Bub3ciLAogICAgICAgICJzcmMiOiAi
bWljIiwKICAgICAgICAiY29kZWMiOiAicGNtMTYiLAogICAgICAgICJmcmFtZV9tcyI6IDIwLAog
ICAgICAgICJ0eHB3ciI6IDE0LAogICAgICAgICJnYWluIjogMTIKICAgICAgfSwKICAgICAgInN3
ZWVwIjogewogICAgICAgICJrZXkiOiAicmF0ZSIsCiAgICAgICAgInZhbHVlcyI6IFsKICAgICAg
ICAgIDgwMDAsCiAgICAgICAgICAxNjAwMCwKICAgICAgICAgIDIyMDUwLAogICAgICAgICAgMzIw
MDAsCiAgICAgICAgICA0NDEwMAogICAgICAgIF0KICAgICAgfSwKICAgICAgInN0ZXBfcyI6IDEw
LAogICAgICAic2lnbmFsIjogInN3ZWVwIiwKICAgICAgIm1ldHJpY3MiOiBbCiAgICAgICAgImZy
IiwKICAgICAgICAia2JwcyIsCiAgICAgICAgImxvc3NfcGN0IiwKICAgICAgICAiZHJvcG91dHMi
LAogICAgICAgICJqaXR0ZXJfbXMiCiAgICAgIF0sCiAgICAgICJtYW51YWwiOiBbCiAgICAgICAg
Im1BX2F2ZyIsCiAgICAgICAgIlYiLAogICAgICAgICJyYXRpbmciLAogICAgICAgICJub3RlcyIK
ICAgICAgXSwKICAgICAgInByZXAiOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUw
NWRiXHUwNWQxXHUwNWQ0IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1
ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChPVVRQVVQgT0ZGKS4iLAogICAgICAgICAgIndh
aXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVk
Ylx1MDVkNVx1MDVkNVx1MDVkZiBcdTA1ZDFcdTA1ZTFcdTA1ZTRcdTA1ZTcgMy45MCBWIFx1MDVk
NVx1MDVkNFx1MDVkMlx1MDVkMVx1MDVkY1x1MDVlYSBcdTA1ZDZcdTA1ZThcdTA1ZGQgMC41MCBB
LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAg
ICAgInRleHQiOiAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUw
NWU4IEE6IFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWRj
XHUwNWU5XHUwNWU3XHUwNWUyIG1BLCBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWU5XHUwNWQ3XHUw
NWQ1XHUwNWU4IFx1MDVkY1x1MDVlOVx1MDVlN1x1MDVlMiBDT00uIFx1MDVkN1x1MDVkNVx1MDVk
Mlx1MDVkNCBcdTA1ZTJcdTA1ZGMgbUEgREMuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAg
ICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1ZDgg
XHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1ZTRc
dTA1ZTcgKCspIFx1MDVkMFx1MDVkYyBcdTA1ZTlcdTA1ZTdcdTA1ZTIgbUEgXHUwNWU5XHUwNWRj
IFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBLiIsCiAg
ICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRl
eHQiOiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkZS1DT00gXHUwNWU5XHUwNWRjIFx1MDVkZVx1
MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIFx1MDVkMFx1MDVkYyBc
dTA1ZTRcdTA1ZDMgQkFUKyBcdTA1ZDFcdTA1ZDJcdTA1ZDEge21pY30uIiwKICAgICAgICAgICJ3
YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1
ZDdcdTA1ZDVcdTA1ZDggXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVlOVx1MDVkYyBcdTA1
ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKFx1MjIxMikgXHUwNWQwXHUwNWRjIFx1MDVlNFx1MDVkMyBC
QVRcdTIyMTIgXHUwNWQxXHUwNWQyXHUwNWQxIHttaWN9LiIsCiAgICAgICAgICAid2FpdCI6ICJu
ZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRlXHUwNWQ1
XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEI6IFx1MDVkN1x1MDVkNVx1MDVk
Mlx1MDVkNCBcdTA1ZTJcdTA1ZGMgViBEQy4gXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkMFx1MDVk
M1x1MDVkNVx1MDVkZCBcdTA1ZTJcdTA1ZGMgQkFUKywgXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVl
OVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZTJcdTA1ZGMgQkFUXHUyMjEyIFx1MDVlOVx1MDVkYyB7
bWljfS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAg
ICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVkM1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZGJcdTA1
ZDFcdTA1ZGMgXHUwNWQ0XHUwNWQ3XHUwNWVhXHUwNWQ1XHUwNWRhIFx1MDVkZVx1MDVkN1x1MDVk
MVx1MDVlOCBcdTA1ZDBcdTA1ZWEge21pY30gXHUwNWRjLUJCLiIsCiAgICAgICAgICAid2FpdCI6
ICJuZXh0IiwKICAgICAgICAgICJjYWJsZSI6ICJjdXQiCiAgICAgICAgfSwKICAgICAgICB7CiAg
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
fQogICAgICBdLAogICAgICAiZWFjaCI6IFsKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJc
dTA1ZDFcdTA1ZDZcdTA1ZGVcdTA1ZGYgXHUwNWQ0XHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQ4XHUw
NWQ0IFx1MDVkNFx1MDVlMVx1MDVlYVx1MDVkYlx1MDVkYyBcdTA1ZTJcdTA1ZGMgXHUwNWRlXHUw
NWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgXHUwNWQ1XHUwNWQ2XHUw
NWRiXHUwNWQ1XHUwNWU4IFx1MDVlMlx1MDVlOFx1MDVkYSBcdTA1ZGVcdTA1ZGVcdTA1ZDVcdTA1
ZTZcdTA1ZTIuIFx1MDVkMVx1MDVlMVx1MDVkNVx1MDVlMyBcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1
ZDMgXHUwNWQwXHUwNWQ1XHUwNWVhXHUwNWQ1IChtQSkgXHUwNWQ1XHUwNWQwXHUwNWVhIFx1MDVk
NFx1MDVkZVx1MDVlYVx1MDVkNyBcdTA1ZGVcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlc
dTA1ZGVcdTA1ZDhcdTA1ZTggQiAoVikuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAg
ICAgfQogICAgICBdLAogICAgICAiZmluaXNoIjogW10KICAgIH0sCiAgICB7CiAgICAgICJpZCI6
ICJjMDYtZnJhbWUtbXMiLAogICAgICAic3RhZ2UiOiAzLAogICAgICAidGl0bGUiOiAiXHUwNWQy
XHUwNWQ1XHUwNWQzXHUwNWRjIFx1MDVkZVx1MDVlMVx1MDVkMlx1MDVlOFx1MDVlYTogXHUwNWQw
XHUwNWQ1XHUwNWQxXHUwNWQzXHUwNWRmLCBcdTA1ZThcdTA1ZDlcdTA1ZTZcdTA1ZDVcdTA1ZDMg
XHUwNWQ1XHUwNWQ0XHUwNWU5XHUwNWQ0XHUwNWQ5XHUwNWQ0IiwKICAgICAgIndoeSI6ICJcdTA1
ZGVcdTA1ZTFcdTA1ZDJcdTA1ZThcdTA1ZWEgXHUwNWU3XHUwNWU2XHUwNWU4XHUwNWQ0IFx1MDVl
MFx1MDVkNVx1MDVlYVx1MDVlMFx1MDVlYSBcdTA1ZDRcdTA1ZTlcdTA1ZDRcdTA1ZDlcdTA1ZDQg
XHUwNWU3XHUwNWQ4XHUwNWUwXHUwNWQ0IFx1MDVkMFx1MDVkMVx1MDVkYyBcdTA1ZDlcdTA1ZDVc
dTA1ZWFcdTA1ZTggXHUwNWQ3XHUwNWQxXHUwNWQ5XHUwNWRjXHUwNWQ1XHUwNWVhLiBcdTA1ZGVc
dTA1ZTFcdTA1ZDJcdTA1ZThcdTA1ZWEgXHUwNWQwXHUwNWU4XHUwNWQ1XHUwNWRiXHUwNWQ0IFx1
MDVkN1x1MDVkNVx1MDVlMVx1MDVkYlx1MDVlYSBcdTA1ZDBcdTA1ZDFcdTA1ZGMgXHUwNWRiXHUw
NWRjIFx1MDVkMFx1MDVkNVx1MDVkMVx1MDVkM1x1MDVkZiBcdTA1ZGVcdTA1ZDVcdTA1ZDdcdTA1
ZTcgXHUwNWQ5XHUwNWQ1XHUwNWVhXHUwNWU4IFx1MDVkMFx1MDVkNVx1MDVkM1x1MDVkOVx1MDVk
NS4gXHUwNWU3XHUwNWQ1XHUwNWQxXHUwNWUyIFx1MDVkMFx1MDVlYSBmcmFtZV9tcy4iLAogICAg
ICAibW9kZSI6ICJwb3dlciIsCiAgICAgICJyZWNvcmQiOiB0cnVlLAogICAgICAic2V0dGxlX3Mi
OiAxNSwKICAgICAgImdlYXIiOiBbCiAgICAgICAgIlx1MDVlMVx1MDVlNFx1MDVlNyIsCiAgICAg
ICAgIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIChc
dTA1ZDZcdTA1ZThcdTA1ZGQpIiwKICAgICAgICAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUw
NWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIgKFx1MDVkZVx1MDVlYVx1MDVkNykiLAogICAgICAgICJc
dTA1ZThcdTA1ZGVcdTA1ZTdcdTA1ZDVcdTA1ZGMgXHUwNWU5XHUwNWRjIEJCIgogICAgICBdLAog
ICAgICAic2V0dXAiOiBbCiAgICAgICAgIlx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZDNcdTA1ZThc
dTA1ZGEgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEs
IHttaWN9IDMwIFx1MDVlMVwiXHUwNWRlIFx1MDVkZVx1MDVkNFx1MDVlOFx1MDVkZVx1MDVlN1x1
MDVkNVx1MDVkYyBcdTA1ZTlcdTA1ZGMgQkIsIFx1MDVlN1x1MDVkY1x1MDVkOVx1MDVlN1x1MDVk
OVx1MDVkZC4iCiAgICAgIF0sCiAgICAgICJwYXJhbXMiOiB7CiAgICAgICAgImxpbmsiOiAiZXNw
bm93IiwKICAgICAgICAic3JjIjogIm1pYyIsCiAgICAgICAgInJhdGUiOiAxNjAwMCwKICAgICAg
ICAiY29kZWMiOiAiYWRwY20iLAogICAgICAgICJ0eHB3ciI6IDE0LAogICAgICAgICJnYWluIjog
MTIKICAgICAgfSwKICAgICAgInN3ZWVwIjogewogICAgICAgICJrZXkiOiAiZnJhbWVfbXMiLAog
ICAgICAgICJ2YWx1ZXMiOiBbCiAgICAgICAgICAxMCwKICAgICAgICAgIDIwLAogICAgICAgICAg
NDAsCiAgICAgICAgICA2MAogICAgICAgIF0KICAgICAgfSwKICAgICAgInN0ZXBfcyI6IDE1LAog
ICAgICAic2lnbmFsIjogImNsaWNrcyIsCiAgICAgICJtZXRyaWNzIjogWwogICAgICAgICJsYXRl
bmN5X21zIiwKICAgICAgICAibG9zc19wY3QiLAogICAgICAgICJkcm9wb3V0cyIsCiAgICAgICAg
ImRyb3BvdXRfbWF4X21zIiwKICAgICAgICAiaml0dGVyX21zIiwKICAgICAgICAia2JwcyIKICAg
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
ICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZTBcdTA1ZDcgXHUw
NWQwXHUwNWVhIHttaWN9IDMwIFx1MDVlMVwiXHUwNWRlIFx1MDVkZVx1MDVkNVx1MDVkYyBcdTA1
ZDRcdTA1ZThcdTA1ZGVcdTA1ZTdcdTA1ZDVcdTA1ZGMgXHUwNWU5XHUwNWRjIEJCLCBcdTA1ZDdc
dTA1ZDVcdTA1ZTggXHUwNWQ0XHUwNWRlXHUwNWQ5XHUwNWU3XHUwNWU4XHUwNWQ1XHUwNWU0XHUw
NWQ1XHUwNWRmIFx1MDVlNFx1MDVkNVx1MDVlMFx1MDVkNCBcdTA1ZGNcdTA1ZThcdTA1ZGVcdTA1
ZTdcdTA1ZDVcdTA1ZGMuIFx1MDVlMlx1MDVkNVx1MDVlNlx1MDVkZVx1MDVlYSBCQiBcdTA1ZTJc
dTA1ZGMgNTAlLCBcdTA1ZDVcdTA1ZDBcdTA1ZGMgXHUwNWVhXHUwNWU5XHUwNWUwXHUwNWQ0IFx1
MDVkMFx1MDVkNVx1MDVlYVx1MDVkNCBcdTA1ZTJcdTA1ZDMgXHUwNWUxXHUwNWQ1XHUwNWUzIFx1
MDVkNFx1MDVkMVx1MDVkM1x1MDVkOVx1MDVlN1x1MDVkNC4iLAogICAgICAgICAgIndhaXQiOiAi
bmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJlYWNoIjogWwogICAgICAgIHsKICAgICAg
ICAgICJ0ZXh0IjogIlx1MDVkMFx1MDVkYyBcdTA1ZWFcdTA1ZDZcdTA1ZDlcdTA1ZDYgXHUwNWQz
XHUwNWQxXHUwNWU4IFx1MDVkMVx1MDVkNlx1MDVkZVx1MDVkZiBcdTA1ZDRcdTA1ZDRcdTA1ZTdc
dTA1ZGNcdTA1ZDhcdTA1ZDQuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwK
ICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDFcdTA1ZDZcdTA1ZGVcdTA1ZGYgXHUw
NWQ0XHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQ4XHUwNWQ0IFx1MDVkNFx1MDVlMVx1MDVlYVx1MDVk
Ylx1MDVkYyBcdTA1ZTJcdTA1ZGMgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRl
XHUwNWQ4XHUwNWU4IEEgXHUwNWQ1XHUwNWQ2XHUwNWRiXHUwNWQ1XHUwNWU4IFx1MDVlMlx1MDVl
OFx1MDVkYSBcdTA1ZGVcdTA1ZGVcdTA1ZDVcdTA1ZTZcdTA1ZTIuIFx1MDVkMVx1MDVlMVx1MDVk
NVx1MDVlMyBcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDMgXHUwNWQwXHUwNWQ1XHUwNWVhXHUwNWQ1
IChtQSkgXHUwNWQ1XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVkZVx1MDVlYVx1MDVkNyBcdTA1ZGVc
dTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiAoVikuIiwK
ICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfQogICAgICBdLAogICAgICAiZmluaXNo
IjogW10KICAgIH0sCiAgICB7CiAgICAgICJpZCI6ICJjMDctY3B1LW1oei1zdHJlYW0iLAogICAg
ICAic3RhZ2UiOiAzLAogICAgICAidGl0bGUiOiAiXHUwNWVhXHUwNWQzXHUwNWU4IENQVSBcdTA1
ZDFcdTA1ZDZcdTA1ZGVcdTA1ZGYgXHUwNWU5XHUwNWQ5XHUwNWQzXHUwNWQ1XHUwNWU4IiwKICAg
ICAgIndoeSI6ICJcdTA1ZDRcdTA1ZDBcdTA1ZGQgODAgTUh6IFx1MDVkZVx1MDVlMVx1MDVlNFx1
MDVkOVx1MDVlNyBcdTA1ZGNcdTA1ZTdcdTA1ZDlcdTA1ZDNcdTA1ZDVcdTA1ZDMgXHUwNWQ1XHUw
NWRjXHUwNWU4XHUwNWQzXHUwNWQ5XHUwNWQ1IFx1MDVkMVx1MDVkY1x1MDVkOSBcdTA1ZDBcdTA1
ZDVcdTA1ZDFcdTA1ZDNcdTA1ZGYsIFx1MDVkNVx1MDVkYlx1MDVkZVx1MDVkNCBcdTA1ZDZcdTA1
ZDQgXHUwNWQ3XHUwNWQ1XHUwNWUxXHUwNWRhIFx1MDVkMVx1MDVkNlx1MDVlOFx1MDVkZCBcdTA1
ZDFcdTA1ZTlcdTA1ZDlcdTA1ZDNcdTA1ZDVcdTA1ZTggXHUwNWQwXHUwNWRlXHUwNWQ5XHUwNWVh
XHUwNWQ5LiIsCiAgICAgICJtb2RlIjogInBvd2VyIiwKICAgICAgInJlY29yZCI6IHRydWUsCiAg
ICAgICJzZXR0bGVfcyI6IDE1LAogICAgICAiZ2VhciI6IFsKICAgICAgICAiXHUwNWUxXHUwNWU0
XHUwNWU3IiwKICAgICAgICAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUw
NWQ4XHUwNWU4IEEgKFx1MDVkNlx1MDVlOFx1MDVkZCkiLAogICAgICAgICJcdTA1ZGVcdTA1ZDVc
dTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiAoXHUwNWRlXHUwNWVhXHUwNWQ3
KSIKICAgICAgXSwKICAgICAgInNldHVwIjogWwogICAgICAgICJcdTA1ZTFcdTA1ZTRcdTA1ZTcg
XHUwNWQzXHUwNWU4XHUwNWRhIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1
MDVkOFx1MDVlOCBBLCB7ZG9uZ2xlfSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWQwXHUwNWQ3XHUw
NWQzLCBcdTA1ZDhcdTA1ZDVcdTA1ZGYgXHUwNWU0XHUwNWUwXHUwNWQ5XHUwNWRlXHUwNWQ5IFx1
MDVkMS1BRFBDTS4iCiAgICAgIF0sCiAgICAgICJwYXJhbXMiOiB7CiAgICAgICAgImxpbmsiOiAi
ZXNwbm93IiwKICAgICAgICAic3JjIjogInRvbmUiLAogICAgICAgICJyYXRlIjogMTYwMDAsCiAg
ICAgICAgImNvZGVjIjogImFkcGNtIiwKICAgICAgICAiZnJhbWVfbXMiOiAyMCwKICAgICAgICAi
dHhwd3IiOiAxNAogICAgICB9LAogICAgICAic3dlZXAiOiB7CiAgICAgICAgImtleSI6ICJjcHUi
LAogICAgICAgICJ2YWx1ZXMiOiBbCiAgICAgICAgICA4MCwKICAgICAgICAgIDE2MCwKICAgICAg
ICAgIDI0MAogICAgICAgIF0KICAgICAgfSwKICAgICAgInN0ZXBfcyI6IDE1LAogICAgICAic2ln
bmFsIjogIm5vbmUiLAogICAgICAibWV0cmljcyI6IFsKICAgICAgICAibG9zc19wY3QiLAogICAg
ICAgICJkcm9wb3V0cyIsCiAgICAgICAgImppdHRlcl9tcyIsCiAgICAgICAgInNucl9kYiIsCiAg
ICAgICAgInRlbXBfYyIsCiAgICAgICAgImhlYXAiCiAgICAgIF0sCiAgICAgICJtYW51YWwiOiBb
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
dGV4dCI6ICJcdTA1ZDRcdTA1ZDNcdTA1ZGNcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVl
Nlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBPTiku
IFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIFx1MDVl
Nlx1MDVlOFx1MDVkOVx1MDVkYSBcdTA1ZGNcdTA1ZDRcdTA1ZThcdTA1ZDBcdTA1ZDVcdTA1ZWEg
My44NSBcdTA1ZTJcdTA1ZDMgMy45NSBWLiIsCiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29u
IiwKICAgICAgICAgICJjYWJsZSI6ICJjdXQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAg
ICAidGV4dCI6ICJcdTA1ZDRcdTA1ZDNcdTA1ZGNcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkOVx1
MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBP
TikuIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIFx1
MDVlNlx1MDVlOFx1MDVkOVx1MDVkYSBcdTA1ZGNcdTA1ZDRcdTA1ZThcdTA1ZDBcdTA1ZDVcdTA1
ZWEgMy44NSBcdTA1ZTJcdTA1ZDMgMy45NSBWLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IiwK
ICAgICAgICAgICJjYWJsZSI6ICJyZWd1bGFyIgogICAgICAgIH0sCiAgICAgICAgewogICAgICAg
ICAgInRleHQiOiAiXHUwNWQ0XHUwNWUwXHUwNWQ3IFx1MDVkMFx1MDVlYSB7bWljfSAxIFx1MDVk
ZVx1MDVkOFx1MDVlOCBcdTA1ZGUte2RvbmdsZX0sIFx1MDVlOVx1MDVlMFx1MDVkOVx1MDVkNFx1
MDVkZCBcdTA1ZTJcdTA1ZGMgXHUwNWQ0XHUwNWU5XHUwNWQ1XHUwNWRjXHUwNWQ3XHUwNWRmLCBc
dTA1ZDFcdTA1ZGNcdTA1ZDkgXHUwNWQ3XHUwNWU0XHUwNWU2XHUwNWQ5XHUwNWRkIFx1MDVkMVx1
MDVkOVx1MDVlMFx1MDVkOVx1MDVkNFx1MDVkZC4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIK
ICAgICAgICB9CiAgICAgIF0sCiAgICAgICJlYWNoIjogWwogICAgICAgIHsKICAgICAgICAgICJ0
ZXh0IjogIlx1MDVkMVx1MDVkNlx1MDVkZVx1MDVkZiBcdTA1ZDRcdTA1ZDRcdTA1ZTdcdTA1ZGNc
dTA1ZDhcdTA1ZDQgXHUwNWQ0XHUwNWUxXHUwNWVhXHUwNWRiXHUwNWRjIFx1MDVlMlx1MDVkYyBc
dTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZDVc
dTA1ZDZcdTA1ZGJcdTA1ZDVcdTA1ZTggXHUwNWUyXHUwNWU4XHUwNWRhIFx1MDVkZVx1MDVkZVx1
MDVkNVx1MDVlNlx1MDVlMi4gXHUwNWQxXHUwNWUxXHUwNWQ1XHUwNWUzIFx1MDVkNFx1MDVlN1x1
MDVkY1x1MDVkMyBcdTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDUgKG1BKSBcdTA1ZDVcdTA1ZDBcdTA1
ZWEgXHUwNWQ0XHUwNWRlXHUwNWVhXHUwNWQ3IFx1MDVkZVx1MDVkZVx1MDVkNVx1MDVkY1x1MDVk
OFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIChWKS4iLAogICAgICAgICAgIndhaXQiOiAibmV4
dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJmaW5pc2giOiBbXQogICAgfSwKICAgIHsKICAg
ICAgImlkIjogInIwMS1saW5rLWNvbXBhcmUiLAogICAgICAic3RhZ2UiOiA0LAogICAgICAidGl0
bGUiOiAiXHUwNWQ0XHUwNWU5XHUwNWQ1XHUwNWQ1XHUwNWQwXHUwNWVhIFx1MDVlN1x1MDVkOVx1
MDVlOVx1MDVkNVx1MDVlODogRVNQLU5PVyAvIFVEUCAvIFRDUCAvIEJMRSIsCiAgICAgICJ3aHki
OiAiXHUwNWQwXHUwNWQ1XHUwNWVhXHUwNWQ1IFx1MDVkMFx1MDVkNVx1MDVkM1x1MDVkOVx1MDVk
NSAoQURQQ00gMTZrLCA2NCBrYnBzKSBcdTA1ZTJcdTA1ZGMgXHUwNWQwXHUwNWU4XHUwNWQxXHUw
NWUyXHUwNWVhIFx1MDVkNFx1MDVlN1x1MDVkOVx1MDVlOVx1MDVkNVx1MDVlOFx1MDVkOVx1MDVk
ZDogXHUwNWQwXHUwNWQ1XHUwNWQxXHUwNWQzXHUwNWRmLCBcdTA1ZThcdTA1ZDlcdTA1ZTZcdTA1
ZDVcdTA1ZDMsIFx1MDVkNFx1MDVlOVx1MDVkNFx1MDVkOVx1MDVkNCBcdTA1ZDVcdTA1ZDZcdTA1
ZThcdTA1ZGQgXHUwNWQ2XHUwNWQ0IFx1MDVkY1x1MDVlNlx1MDVkMyBcdTA1ZDZcdTA1ZDQuIFx1
MDVkNlx1MDVkNSBcdTA1ZDRcdTA1ZDRcdTA1ZDdcdTA1ZGNcdTA1ZDhcdTA1ZDQgXHUwNWQ0XHUw
NWRlXHUwNWU4XHUwNWRiXHUwNWQ2XHUwNWQ5XHUwNWVhIFx1MDVkMFx1MDVkOVx1MDVkNlx1MDVk
NCBcdTA1ZTdcdTA1ZDlcdTA1ZTlcdTA1ZDVcdTA1ZTggXHUwNWRjXHUwNWQxXHUwNWQ3XHUwNWQ1
XHUwNWU4LiIsCiAgICAgICJtb2RlIjogInBvd2VyIiwKICAgICAgInJlY29yZCI6IHRydWUsCiAg
ICAgICJzZXR0bGVfcyI6IDE1LAogICAgICAiZ2VhciI6IFsKICAgICAgICAiXHUwNWUxXHUwNWU0
XHUwNWU3IiwKICAgICAgICAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUw
NWQ4XHUwNWU4IEEgKFx1MDVkNlx1MDVlOFx1MDVkZCkiLAogICAgICAgICJcdTA1ZGVcdTA1ZDVc
dTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiAoXHUwNWRlXHUwNWVhXHUwNWQ3
KSIKICAgICAgXSwKICAgICAgInNldHVwIjogWwogICAgICAgICJcdTA1ZTFcdTA1ZTRcdTA1ZTcg
XHUwNWQzXHUwNWU4XHUwNWRhIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1
MDVkOFx1MDVlOCBBLCB7ZG9uZ2xlfSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWQwXHUwNWQ3XHUw
NWQzLCBcdTA1ZDhcdTA1ZDVcdTA1ZGYgXHUwNWU0XHUwNWUwXHUwNWQ5XHUwNWRlXHUwNWQ5LiIK
ICAgICAgXSwKICAgICAgInBhcmFtcyI6IHsKICAgICAgICAic3JjIjogInRvbmUiLAogICAgICAg
ICJyYXRlIjogMTYwMDAsCiAgICAgICAgImNvZGVjIjogImFkcGNtIiwKICAgICAgICAiZnJhbWVf
bXMiOiAyMCwKICAgICAgICAidHhwd3IiOiAxNCwKICAgICAgICAiY2giOiA2LAogICAgICAgICJi
bGVfcGh5IjogIjJtIiwKICAgICAgICAid2lmaV9wcyI6ICJub25lIgogICAgICB9LAogICAgICAi
c3dlZXAiOiB7CiAgICAgICAgImtleSI6ICJsaW5rIiwKICAgICAgICAidmFsdWVzIjogWwogICAg
ICAgICAgImVzcG5vdyIsCiAgICAgICAgICAidWRwIiwKICAgICAgICAgICJ0Y3AiLAogICAgICAg
ICAgImJsZSIKICAgICAgICBdCiAgICAgIH0sCiAgICAgICJzdGVwX3MiOiAyMCwKICAgICAgInNp
Z25hbCI6ICJub25lIiwKICAgICAgIm1ldHJpY3MiOiBbCiAgICAgICAgImxvc3NfcGN0IiwKICAg
ICAgICAiZHJvcG91dHMiLAogICAgICAgICJkcm9wb3V0X21heF9tcyIsCiAgICAgICAgImppdHRl
cl9tcyIsCiAgICAgICAgImticHMiLAogICAgICAgICJydHRfbXMiLAogICAgICAgICJyc3NpX2F2
ZyIKICAgICAgXSwKICAgICAgIm1hbnVhbCI6IFsKICAgICAgICAibUFfYXZnIiwKICAgICAgICAi
ViIsCiAgICAgICAgIm5vdGVzIgogICAgICBdLAogICAgICAicHJlcCI6IFsKICAgICAgICB7CiAg
ICAgICAgICAidGV4dCI6ICJcdTA1ZGJcdTA1ZDFcdTA1ZDQgXHUwNWQwXHUwNWVhIFx1MDVkOVx1
MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBP
RkYpLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAg
ICAgICAgInRleHQiOiAiXHUwNWRiXHUwNWQ1XHUwNWQ1XHUwNWRmIFx1MDVkMVx1MDVlMVx1MDVl
NFx1MDVlNyAzLjkwIFYgXHUwNWQ1XHUwNWQ0XHUwNWQyXHUwNWQxXHUwNWRjXHUwNWVhIFx1MDVk
Nlx1MDVlOFx1MDVkZCAwLjUwIEEuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAg
fSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhc
dTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQTogXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkMFx1MDVk
M1x1MDVkNVx1MDVkZCBcdTA1ZGNcdTA1ZTlcdTA1ZTdcdTA1ZTIgbUEsIFx1MDVkN1x1MDVkNVx1
MDVkOCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWRjXHUwNWU5XHUwNWU3XHUwNWUyIENP
TS4gXHUwNWQ3XHUwNWQ1XHUwNWQyXHUwNWQ0IFx1MDVlMlx1MDVkYyBtQSBEQy4iLAogICAgICAg
ICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0Ijog
Ilx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWU5XHUwNWRj
IFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoKykgXHUwNWQwXHUwNWRjIFx1MDVlOVx1MDVlN1x1
MDVlMiBtQSBcdTA1ZTlcdTA1ZGMgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRl
XHUwNWQ4XHUwNWU4IEEuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAg
ICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWRlLUNPTSBc
dTA1ZTlcdTA1ZGMgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUw
NWU4IEEgXHUwNWQwXHUwNWRjIFx1MDVlNFx1MDVkMyBCQVQrIFx1MDVkMVx1MDVkMlx1MDVkMSB7
bWljfS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAg
ICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1
ZTggXHUwNWU5XHUwNWRjIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoXHUyMjEyKSBcdTA1ZDBc
dTA1ZGMgXHUwNWU0XHUwNWQzIEJBVFx1MjIxMiBcdTA1ZDFcdTA1ZDJcdTA1ZDEge21pY30uIiwK
ICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAi
dGV4dCI6ICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTgg
QjogXHUwNWQ3XHUwNWQ1XHUwNWQyXHUwNWQ0IFx1MDVlMlx1MDVkYyBWIERDLiBcdTA1ZDdcdTA1
ZDVcdTA1ZDggXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVlMlx1MDVkYyBCQVQrLCBcdTA1
ZDdcdTA1ZDVcdTA1ZDggXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVlMlx1MDVkYyBCQVRc
dTIyMTIgXHUwNWU5XHUwNWRjIHttaWN9LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAg
ICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ1XHUwNWQzXHUwNWQwIFx1
MDVlOVx1MDVkNFx1MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZDRcdTA1ZDdcdTA1ZWFcdTA1ZDVcdTA1
ZGEgXHUwNWRlXHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVkMFx1MDVlYSB7bWljfSBcdTA1ZGMtQkIu
IiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiLAogICAgICAgICAgImNhYmxlIjogImN1dCIKICAg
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
ZDcgXHUwNWQwXHUwNWVhIHttaWN9IDEgXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkZS17ZG9uZ2xl
fSwgXHUwNWU5XHUwNWUwXHUwNWQ5XHUwNWQ0XHUwNWRkIFx1MDVlMlx1MDVkYyBcdTA1ZDRcdTA1
ZTlcdTA1ZDVcdTA1ZGNcdTA1ZDdcdTA1ZGYsIFx1MDVkMVx1MDVkY1x1MDVkOSBcdTA1ZDdcdTA1
ZTRcdTA1ZTZcdTA1ZDlcdTA1ZGQgXHUwNWQxXHUwNWQ5XHUwNWUwXHUwNWQ5XHUwNWQ0XHUwNWRk
LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImVh
Y2giOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQxXHUwNWQ2XHUwNWRlXHUw
NWRmIFx1MDVkNFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkOFx1MDVkNCBcdTA1ZDRcdTA1ZTFcdTA1
ZWFcdTA1ZGJcdTA1ZGMgXHUwNWUyXHUwNWRjIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVk
OVx1MDVkZVx1MDVkOFx1MDVlOCBBIFx1MDVkNVx1MDVkNlx1MDVkYlx1MDVkNVx1MDVlOCBcdTA1
ZTJcdTA1ZThcdTA1ZGEgXHUwNWRlXHUwNWRlXHUwNWQ1XHUwNWU2XHUwNWUyLiBcdTA1ZDFcdTA1
ZTFcdTA1ZDVcdTA1ZTMgXHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQzIFx1MDVkMFx1MDVkNVx1MDVl
YVx1MDVkNSAobUEpIFx1MDVkNVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZGVcdTA1ZWFcdTA1ZDcg
XHUwNWRlXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIg
KFYpLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAg
ImZpbmlzaCI6IFtdCiAgICB9LAogICAgewogICAgICAiaWQiOiAicjAyLWxpbmstcGNtMTYtbG9h
ZCIsCiAgICAgICJzdGFnZSI6IDQsCiAgICAgICJ0aXRsZSI6ICJcdTA1ZTdcdTA1ZDlcdTA1ZTlc
dTA1ZDVcdTA1ZThcdTA1ZDlcdTA1ZGQgXHUwNWVhXHUwNWQ3XHUwNWVhIFx1MDVlMlx1MDVkNVx1
MDVkZVx1MDVlMTogcGNtMTYgMTZrICgyNTYga2JwcykiLAogICAgICAid2h5IjogIlx1MDVlNFx1
MDVkOSA0IFx1MDVlMFx1MDVlYVx1MDVkNVx1MDVlMFx1MDVkOVx1MDVkZCBcdTA1ZGUtcjAxLiBc
dTA1ZGVcdTA1ZThcdTA1ZDBcdTA1ZDQgXHUwNWQwXHUwNWQ5XHUwNWQ2XHUwNWQ0IFx1MDVlN1x1
MDVkOVx1MDVlOVx1MDVkNVx1MDVlOCBcdTA1ZTBcdTA1ZTlcdTA1ZDFcdTA1ZTggXHUwNWU4XHUw
NWQwXHUwNWU5XHUwNWQ1XHUwNWRmIFx1MDVkYlx1MDVlOVx1MDVlN1x1MDVlNlx1MDVkMSBcdTA1
ZDRcdTA1ZTBcdTA1ZWFcdTA1ZDVcdTA1ZTBcdTA1ZDlcdTA1ZGQgXHUwNWUyXHUwNWQ1XHUwNWRj
XHUwNWQ0LiIsCiAgICAgICJtb2RlIjogInBvd2VyIiwKICAgICAgInJlY29yZCI6IHRydWUsCiAg
ICAgICJzZXR0bGVfcyI6IDE1LAogICAgICAiZ2VhciI6IFsKICAgICAgICAiXHUwNWUxXHUwNWU0
XHUwNWU3IiwKICAgICAgICAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUw
NWQ4XHUwNWU4IEEgKFx1MDVkNlx1MDVlOFx1MDVkZCkiLAogICAgICAgICJcdTA1ZGVcdTA1ZDVc
dTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiAoXHUwNWRlXHUwNWVhXHUwNWQ3
KSIKICAgICAgXSwKICAgICAgInNldHVwIjogWwogICAgICAgICJcdTA1ZTFcdTA1ZTRcdTA1ZTcg
XHUwNWQzXHUwNWU4XHUwNWRhIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1
MDVkOFx1MDVlOCBBLCB7ZG9uZ2xlfSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWQwXHUwNWQ3XHUw
NWQzLCBcdTA1ZDhcdTA1ZDVcdTA1ZGYgXHUwNWU0XHUwNWUwXHUwNWQ5XHUwNWRlXHUwNWQ5LiIK
ICAgICAgXSwKICAgICAgInBhcmFtcyI6IHsKICAgICAgICAic3JjIjogInRvbmUiLAogICAgICAg
ICJyYXRlIjogMTYwMDAsCiAgICAgICAgImNvZGVjIjogInBjbTE2IiwKICAgICAgICAiZnJhbWVf
bXMiOiAyMCwKICAgICAgICAidHhwd3IiOiAxNCwKICAgICAgICAiY2giOiA2LAogICAgICAgICJi
bGVfcGh5IjogIjJtIiwKICAgICAgICAid2lmaV9wcyI6ICJub25lIgogICAgICB9LAogICAgICAi
c3dlZXAiOiB7CiAgICAgICAgImtleSI6ICJsaW5rIiwKICAgICAgICAidmFsdWVzIjogWwogICAg
ICAgICAgImVzcG5vdyIsCiAgICAgICAgICAidWRwIiwKICAgICAgICAgICJ0Y3AiLAogICAgICAg
ICAgImJsZSIKICAgICAgICBdCiAgICAgIH0sCiAgICAgICJzdGVwX3MiOiAyMCwKICAgICAgInNp
Z25hbCI6ICJub25lIiwKICAgICAgIm1ldHJpY3MiOiBbCiAgICAgICAgImxvc3NfcGN0IiwKICAg
ICAgICAiZHJvcG91dHMiLAogICAgICAgICJkcm9wb3V0X21heF9tcyIsCiAgICAgICAgImppdHRl
cl9tcyIsCiAgICAgICAgImticHMiLAogICAgICAgICJydHRfbXMiCiAgICAgIF0sCiAgICAgICJt
YW51YWwiOiBbCiAgICAgICAgIm1BX2F2ZyIsCiAgICAgICAgIlYiLAogICAgICAgICJub3RlcyIK
ICAgICAgXSwKICAgICAgInByZXAiOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUw
NWRiXHUwNWQxXHUwNWQ0IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1
ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChPVVRQVVQgT0ZGKS4iLAogICAgICAgICAgIndh
aXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVk
Ylx1MDVkNVx1MDVkNVx1MDVkZiBcdTA1ZDFcdTA1ZTFcdTA1ZTRcdTA1ZTcgMy45MCBWIFx1MDVk
NVx1MDVkNFx1MDVkMlx1MDVkMVx1MDVkY1x1MDVlYSBcdTA1ZDZcdTA1ZThcdTA1ZGQgMC41MCBB
LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAg
ICAgInRleHQiOiAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUw
NWU4IEE6IFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWRj
XHUwNWU5XHUwNWU3XHUwNWUyIG1BLCBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWU5XHUwNWQ3XHUw
NWQ1XHUwNWU4IFx1MDVkY1x1MDVlOVx1MDVlN1x1MDVlMiBDT00uIFx1MDVkN1x1MDVkNVx1MDVk
Mlx1MDVkNCBcdTA1ZTJcdTA1ZGMgbUEgREMuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAg
ICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1ZDgg
XHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1ZTRc
dTA1ZTcgKCspIFx1MDVkMFx1MDVkYyBcdTA1ZTlcdTA1ZTdcdTA1ZTIgbUEgXHUwNWU5XHUwNWRj
IFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBLiIsCiAg
ICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRl
eHQiOiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkZS1DT00gXHUwNWU5XHUwNWRjIFx1MDVkZVx1
MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIFx1MDVkMFx1MDVkYyBc
dTA1ZTRcdTA1ZDMgQkFUKyBcdTA1ZDFcdTA1ZDJcdTA1ZDEge21pY30uIiwKICAgICAgICAgICJ3
YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1
ZDdcdTA1ZDVcdTA1ZDggXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVlOVx1MDVkYyBcdTA1
ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKFx1MjIxMikgXHUwNWQwXHUwNWRjIFx1MDVlNFx1MDVkMyBC
QVRcdTIyMTIgXHUwNWQxXHUwNWQyXHUwNWQxIHttaWN9LiIsCiAgICAgICAgICAid2FpdCI6ICJu
ZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRlXHUwNWQ1
XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEI6IFx1MDVkN1x1MDVkNVx1MDVk
Mlx1MDVkNCBcdTA1ZTJcdTA1ZGMgViBEQy4gXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkMFx1MDVk
M1x1MDVkNVx1MDVkZCBcdTA1ZTJcdTA1ZGMgQkFUKywgXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVl
OVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZTJcdTA1ZGMgQkFUXHUyMjEyIFx1MDVlOVx1MDVkYyB7
bWljfS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAg
ICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVkM1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZGJcdTA1
ZDFcdTA1ZGMgXHUwNWQ0XHUwNWQ3XHUwNWVhXHUwNWQ1XHUwNWRhIFx1MDVkZVx1MDVkN1x1MDVk
MVx1MDVlOCBcdTA1ZDBcdTA1ZWEge21pY30gXHUwNWRjLUJCLiIsCiAgICAgICAgICAid2FpdCI6
ICJuZXh0IiwKICAgICAgICAgICJjYWJsZSI6ICJjdXQiCiAgICAgICAgfSwKICAgICAgICB7CiAg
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
fSAxIFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZGUte2RvbmdsZX0sIFx1MDVlOVx1MDVlMFx1MDVk
OVx1MDVkNFx1MDVkZCBcdTA1ZTJcdTA1ZGMgXHUwNWQ0XHUwNWU5XHUwNWQ1XHUwNWRjXHUwNWQ3
XHUwNWRmLCBcdTA1ZDFcdTA1ZGNcdTA1ZDkgXHUwNWQ3XHUwNWU0XHUwNWU2XHUwNWQ5XHUwNWRk
IFx1MDVkMVx1MDVkOVx1MDVlMFx1MDVkOVx1MDVkNFx1MDVkZC4iLAogICAgICAgICAgIndhaXQi
OiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJlYWNoIjogWwogICAgICAgIHsKICAg
ICAgICAgICJ0ZXh0IjogIlx1MDVkMVx1MDVkNlx1MDVkZVx1MDVkZiBcdTA1ZDRcdTA1ZDRcdTA1
ZTdcdTA1ZGNcdTA1ZDhcdTA1ZDQgXHUwNWQ0XHUwNWUxXHUwNWVhXHUwNWRiXHUwNWRjIFx1MDVl
Mlx1MDVkYyBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTgg
QSBcdTA1ZDVcdTA1ZDZcdTA1ZGJcdTA1ZDVcdTA1ZTggXHUwNWUyXHUwNWU4XHUwNWRhIFx1MDVk
ZVx1MDVkZVx1MDVkNVx1MDVlNlx1MDVlMi4gXHUwNWQxXHUwNWUxXHUwNWQ1XHUwNWUzIFx1MDVk
NFx1MDVlN1x1MDVkY1x1MDVkMyBcdTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDUgKG1BKSBcdTA1ZDVc
dTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWRlXHUwNWVhXHUwNWQ3IFx1MDVkZVx1MDVkZVx1MDVkNVx1
MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIChWKS4iLAogICAgICAgICAgIndh
aXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJmaW5pc2giOiBbXQogICAgfSwK
ICAgIHsKICAgICAgImlkIjogInIwMy1ibGUtcGh5IiwKICAgICAgInN0YWdlIjogNCwKICAgICAg
InRpdGxlIjogIkJMRTogUEhZIDFNIFx1MDVkZVx1MDVkNVx1MDVkYyAyTSAoNSBcdTA1ZGVcdTA1
ZDhcdTA1ZTgpIiwKICAgICAgIndoeSI6ICIyTSBcdTA1ZTlcdTA1ZDVcdTA1ZGNcdTA1ZDcgXHUw
NWRlXHUwNWQ0XHUwNWU4IFx1MDVkOVx1MDVkNVx1MDVlYVx1MDVlOCBcdTA1ZDVcdTA1ZDdcdTA1
ZDVcdTA1ZTFcdTA1ZGEgXHUwNWQ2XHUwNWU4XHUwNWRkLCAxTSBcdTA1ZDdcdTA1ZTFcdTA1ZDlc
dTA1ZGYgXHUwNWQ5XHUwNWQ1XHUwNWVhXHUwNWU4IFx1MDVkMVx1MDVkZVx1MDVlOFx1MDVkN1x1
MDVlNy4gXHUwNWU3XHUwNWQ1XHUwNWQxXHUwNWUyIFx1MDVkMFx1MDVkOVx1MDVkNlx1MDVkNCBQ
SFkgXHUwNWRjXHUwNWQxXHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVkMFx1MDVkZCBcdTA1ZDRcdTA1
ZDVcdTA1ZGNcdTA1ZGJcdTA1ZDlcdTA1ZGQgXHUwNWUyXHUwNWRjIEJMRS4iLAogICAgICAibW9k
ZSI6ICJyYWRpbyIsCiAgICAgICJyZWNvcmQiOiB0cnVlLAogICAgICAic2V0dGxlX3MiOiAxMCwK
ICAgICAgImdlYXIiOiBbCiAgICAgICAgIlx1MDVlMVx1MDVlNFx1MDVlNyIsCiAgICAgICAgIlx1
MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIChcdTA1ZDZc
dTA1ZThcdTA1ZGQpIiwKICAgICAgICAiXHUwNWUxXHUwNWU4XHUwNWQ4IFx1MDVkZVx1MDVkM1x1
MDVkOVx1MDVkM1x1MDVkNCIKICAgICAgXSwKICAgICAgInNldHVwIjogWwogICAgICAgICJ7bWlj
fSBcdTA1ZTJcdTA1ZGMgXHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVlMlx1MDVkZCBcdTA1ZGVcdTA1
ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSwgNSBcdTA1ZGVcdTA1ZDhc
dTA1ZTggXHUwNWRlLXtkb25nbGV9LCBcdTA1ZDFcdTA1ZGNcdTA1ZDkgVVNCLiIKICAgICAgXSwK
ICAgICAgInBhcmFtcyI6IHsKICAgICAgICAibGluayI6ICJibGUiLAogICAgICAgICJzcmMiOiAi
dG9uZSIsCiAgICAgICAgInJhdGUiOiAxNjAwMCwKICAgICAgICAiY29kZWMiOiAiYWRwY20iLAog
ICAgICAgICJmcmFtZV9tcyI6IDIwLAogICAgICAgICJ0eHB3ciI6IDE0CiAgICAgIH0sCiAgICAg
ICJzd2VlcCI6IHsKICAgICAgICAia2V5IjogImJsZV9waHkiLAogICAgICAgICJ2YWx1ZXMiOiBb
CiAgICAgICAgICAiMW0iLAogICAgICAgICAgIjJtIgogICAgICAgIF0KICAgICAgfSwKICAgICAg
InN0ZXBfcyI6IDIwLAogICAgICAic2lnbmFsIjogIm5vbmUiLAogICAgICAibWV0cmljcyI6IFsK
ICAgICAgICAibG9zc19wY3QiLAogICAgICAgICJkcm9wb3V0cyIsCiAgICAgICAgImppdHRlcl9t
cyIsCiAgICAgICAgImticHMiLAogICAgICAgICJyc3NpX2F2ZyIsCiAgICAgICAgInJzc2lfbWlu
IgogICAgICBdLAogICAgICAibWFudWFsIjogWwogICAgICAgICJtQV9hdmciLAogICAgICAgICJk
aXN0YW5jZV9tIiwKICAgICAgICAibm90ZXMiCiAgICAgIF0sCiAgICAgICJwcmVwIjogWwogICAg
ICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVlMFx1MDVlYVx1MDVlNyBcdTA1ZDBcdTA1ZWEg
XHUwNWRiXHUwNWQxXHUwNWRjIFx1MDVkNC1VU0IgXHUwNWRlLXttaWN9LiIsCiAgICAgICAgICAi
d2FpdCI6ICJtaWNfdXNiX29mZiIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0
IjogIlx1MDVkYlx1MDVkMVx1MDVkNCBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUw
NWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoT1VUUFVUIE9GRikuIiwKICAgICAg
ICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6
ICJcdTA1ZGJcdTA1ZDVcdTA1ZDVcdTA1ZGYgXHUwNWQxXHUwNWUxXHUwNWU0XHUwNWU3IDMuOTAg
ViBcdTA1ZDVcdTA1ZDRcdTA1ZDJcdTA1ZDFcdTA1ZGNcdTA1ZWEgXHUwNWQ2XHUwNWU4XHUwNWRk
IDAuNTAgQS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsK
ICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNcdTA1ZDVc
dTA1ZGQgXHUwNWU5XHUwNWRjIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoKykgXHUwNWQwXHUw
NWRjIEJBVCsgXHUwNWQxXHUwNWQyXHUwNWQxIHttaWN9LiBcdTA1ZDBcdTA1ZGQgXHUwNWRlXHUw
NWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgXHUwNWUyXHUwNWQzXHUw
NWQ5XHUwNWQ5XHUwNWRmIFx1MDVkMVx1MDVkOFx1MDVkNVx1MDVlOCwgXHUwNWQ0XHUwNWU5XHUw
NWQwXHUwNWU4IFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNS4iLAogICAgICAgICAgIndhaXQiOiAi
bmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVk
NVx1MDVkOCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWU5XHUwNWRjIFx1MDVkNFx1MDVl
MVx1MDVlNFx1MDVlNyAoXHUyMjEyKSBcdTA1ZDBcdTA1ZGMgXHUwNWU0XHUwNWQzIEJBVFx1MjIx
MiBcdTA1ZDFcdTA1ZDJcdTA1ZDEge21pY30uIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAg
ICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZTBcdTA1ZDcg
XHUwNWQwXHUwNWVhIHttaWN9IDUgXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkZS17ZG9uZ2xlfSwg
XHUwNWU5XHUwNWUwXHUwNWQ5XHUwNWQ0XHUwNWRkIFx1MDVkMVx1MDVkMlx1MDVkNVx1MDVkMVx1
MDVkNCBcdTA1ZTlcdTA1ZDVcdTA1ZGNcdTA1ZDdcdTA1ZGYsIFx1MDVlN1x1MDVkNSBcdTA1ZThc
dTA1ZDBcdTA1ZDlcdTA1ZDlcdTA1ZDQgXHUwNWQxXHUwNWQ5XHUwNWUwXHUwNWQ5XHUwNWQ0XHUw
NWRkLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAg
ICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWQzXHUwNWRjXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1
ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3LiBcdTA1
ZDRcdTA1ZGVcdTA1ZDdcdTA1ZTlcdTA1ZDEgXHUwNWRlXHUwNWQ3XHUwNWRiXHUwNWQ0IFx1MDVl
OS17ZG9uZ2xlfSBcdTA1ZDlcdTA1ZTlcdTA1ZGVcdTA1ZTIgXHUwNWQwXHUwNWVhIHttaWN9LiIs
CiAgICAgICAgICAid2FpdCI6ICJtaWNfbGluayIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJl
YWNoIjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkMVx1MDVkNlx1MDVkZVx1
MDVkZiBcdTA1ZDRcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDhcdTA1ZDQgXHUwNWU3XHUwNWU4XHUw
NWQwIFx1MDVkMFx1MDVlYSBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1
ZDhcdTA1ZTggQSBcdTA1ZDVcdTA1ZDZcdTA1ZGJcdTA1ZDVcdTA1ZTggXHUwNWRlXHUwNWRlXHUw
NWQ1XHUwNWU2XHUwNWUyLiBcdTA1ZDFcdTA1ZTFcdTA1ZDVcdTA1ZTMgXHUwNWQ0XHUwNWU3XHUw
NWRjXHUwNWQzIG1BIFx1MDVkNS01IFx1MDVkMVx1MDVkZVx1MDVlOFx1MDVkN1x1MDVlNy4iLAog
ICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJmaW5pc2gi
OiBbXQogICAgfSwKICAgIHsKICAgICAgImlkIjogInIwNC13aWZpLXBvd2Vyc2F2ZSIsCiAgICAg
ICJzdGFnZSI6IDQsCiAgICAgICJ0aXRsZSI6ICJcdTA1ZDdcdTA1ZDlcdTA1ZTFcdTA1ZGJcdTA1
ZDVcdTA1ZGYgXHUwNWQ3XHUwNWU5XHUwNWRlXHUwNWRjIFx1MDVlOVx1MDVkYyBXaUZpOiBub25l
IC8gbWluIC8gbWF4IiwKICAgICAgIndoeSI6ICJQb3dlci1zYXZlIFx1MDVkN1x1MDVkNVx1MDVl
MVx1MDVkYSBcdTA1ZDZcdTA1ZThcdTA1ZGQgXHUwNWQwXHUwNWQxXHUwNWRjIFx1MDVkZVx1MDVl
Mlx1MDVkYlx1MDVkMSBcdTA1ZDdcdTA1ZDFcdTA1ZDlcdTA1ZGNcdTA1ZDVcdTA1ZWEuIFx1MDVk
ZVx1MDVkNVx1MDVkM1x1MDVkMyBcdTA1ZGJcdTA1ZGVcdTA1ZDQgXHUwNWQ3XHUwNWQ1XHUwNWUx
XHUwNWRiXHUwNWQ5XHUwNWRkIFx1MDVkNVx1MDVkZVx1MDVkNCBcdTA1ZDZcdTA1ZDQgXHUwNWUy
XHUwNWQ1XHUwNWU5XHUwNWQ0IFx1MDVkY1x1MDVlOFx1MDVkOVx1MDVlNlx1MDVkNVx1MDVkMyBc
dTA1ZDVcdTA1ZGNcdTA1ZDBcdTA1ZDVcdTA1ZDFcdTA1ZDNcdTA1ZGYgXHUwNWQxXHUwNWU5XHUw
NWQ5XHUwNWQzXHUwNWQ1XHUwNWU4IFx1MDVlOFx1MDVlNlx1MDVkOVx1MDVlMyBcdTA1ZDEtVURQ
LiIsCiAgICAgICJtb2RlIjogInBvd2VyIiwKICAgICAgInJlY29yZCI6IHRydWUsCiAgICAgICJz
ZXR0bGVfcyI6IDE1LAogICAgICAiZ2VhciI6IFsKICAgICAgICAiXHUwNWUxXHUwNWU0XHUwNWU3
IiwKICAgICAgICAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUw
NWU4IEEgKFx1MDVkNlx1MDVlOFx1MDVkZCkiLAogICAgICAgICJcdTA1ZGVcdTA1ZDVcdTA1ZGNc
dTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiAoXHUwNWRlXHUwNWVhXHUwNWQ3KSIKICAg
ICAgXSwKICAgICAgInNldHVwIjogWwogICAgICAgICJcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUwNWQz
XHUwNWU4XHUwNWRhIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1
MDVlOCBBLCB7ZG9uZ2xlfSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWQwXHUwNWQ3XHUwNWQzLCBV
RFAuIgogICAgICBdLAogICAgICAicGFyYW1zIjogewogICAgICAgICJsaW5rIjogInVkcCIsCiAg
ICAgICAgInNyYyI6ICJ0b25lIiwKICAgICAgICAicmF0ZSI6IDE2MDAwLAogICAgICAgICJjb2Rl
YyI6ICJhZHBjbSIsCiAgICAgICAgImZyYW1lX21zIjogMjAsCiAgICAgICAgInR4cHdyIjogMTQs
CiAgICAgICAgImNoIjogNgogICAgICB9LAogICAgICAic3dlZXAiOiB7CiAgICAgICAgImtleSI6
ICJ3aWZpX3BzIiwKICAgICAgICAidmFsdWVzIjogWwogICAgICAgICAgIm5vbmUiLAogICAgICAg
ICAgIm1pbiIsCiAgICAgICAgICAibWF4IgogICAgICAgIF0KICAgICAgfSwKICAgICAgInN0ZXBf
cyI6IDIwLAogICAgICAic2lnbmFsIjogIm5vbmUiLAogICAgICAibWV0cmljcyI6IFsKICAgICAg
ICAibG9zc19wY3QiLAogICAgICAgICJqaXR0ZXJfbXMiLAogICAgICAgICJkcm9wb3V0cyIsCiAg
ICAgICAgImRyb3BvdXRfbWF4X21zIiwKICAgICAgICAicnR0X21zIiwKICAgICAgICAia2JwcyIK
ICAgICAgXSwKICAgICAgIm1hbnVhbCI6IFsKICAgICAgICAibUFfYXZnIiwKICAgICAgICAiViIs
CiAgICAgICAgIm5vdGVzIgogICAgICBdLAogICAgICAicHJlcCI6IFsKICAgICAgICB7CiAgICAg
ICAgICAidGV4dCI6ICJcdTA1ZGJcdTA1ZDFcdTA1ZDQgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVl
Nlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBPRkYp
LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAg
ICAgInRleHQiOiAiXHUwNWRiXHUwNWQ1XHUwNWQ1XHUwNWRmIFx1MDVkMVx1MDVlMVx1MDVlNFx1
MDVlNyAzLjkwIFYgXHUwNWQ1XHUwNWQ0XHUwNWQyXHUwNWQxXHUwNWRjXHUwNWVhIFx1MDVkNlx1
MDVlOFx1MDVkZCAwLjUwIEEuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwK
ICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1
ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQTogXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkMFx1MDVkM1x1
MDVkNVx1MDVkZCBcdTA1ZGNcdTA1ZTlcdTA1ZTdcdTA1ZTIgbUEsIFx1MDVkN1x1MDVkNVx1MDVk
OCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWRjXHUwNWU5XHUwNWU3XHUwNWUyIENPTS4g
XHUwNWQ3XHUwNWQ1XHUwNWQyXHUwNWQ0IFx1MDVlMlx1MDVkYyBtQSBEQy4iLAogICAgICAgICAg
IndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1
MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWU5XHUwNWRjIFx1
MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoKykgXHUwNWQwXHUwNWRjIFx1MDVlOVx1MDVlN1x1MDVl
MiBtQSBcdTA1ZTlcdTA1ZGMgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUw
NWQ4XHUwNWU4IEEuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAg
ICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWRlLUNPTSBcdTA1
ZTlcdTA1ZGMgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4
IEEgXHUwNWQwXHUwNWRjIFx1MDVlNFx1MDVkMyBCQVQrIFx1MDVkMVx1MDVkMlx1MDVkMSB7bWlj
fS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAg
ICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTgg
XHUwNWU5XHUwNWRjIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoXHUyMjEyKSBcdTA1ZDBcdTA1
ZGMgXHUwNWU0XHUwNWQzIEJBVFx1MjIxMiBcdTA1ZDFcdTA1ZDJcdTA1ZDEge21pY30uIiwKICAg
ICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4
dCI6ICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQjog
XHUwNWQ3XHUwNWQ1XHUwNWQyXHUwNWQ0IFx1MDVlMlx1MDVkYyBWIERDLiBcdTA1ZDdcdTA1ZDVc
dTA1ZDggXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVlMlx1MDVkYyBCQVQrLCBcdTA1ZDdc
dTA1ZDVcdTA1ZDggXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVlMlx1MDVkYyBCQVRcdTIy
MTIgXHUwNWU5XHUwNWRjIHttaWN9LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAg
IH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ1XHUwNWQzXHUwNWQwIFx1MDVl
OVx1MDVkNFx1MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZDRcdTA1ZDdcdTA1ZWFcdTA1ZDVcdTA1ZGEg
XHUwNWRlXHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVkMFx1MDVlYSB7bWljfSBcdTA1ZGMtQkIuIiwK
ICAgICAgICAgICJ3YWl0IjogIm5leHQiLAogICAgICAgICAgImNhYmxlIjogImN1dCIKICAgICAg
ICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVkM1x1MDVkY1x1MDVl
NyBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVl
MVx1MDVlNFx1MDVlNyAoT1VUUFVUIE9OKS4gXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5
XHUwNWRlXHUwNWQ4XHUwNWU4IEIgXHUwNWU2XHUwNWU4XHUwNWQ5XHUwNWRhIFx1MDVkY1x1MDVk
NFx1MDVlOFx1MDVkMFx1MDVkNVx1MDVlYSAzLjg1IFx1MDVlMlx1MDVkMyAzLjk1IFYuIiwKICAg
ICAgICAgICJ3YWl0IjogIm1pY191c2Jfb24iLAogICAgICAgICAgImNhYmxlIjogImN1dCIKICAg
ICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVkM1x1MDVkY1x1
MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVkNFx1
MDVlMVx1MDVlNFx1MDVlNyAoT1VUUFVUIE9OKS4gXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUw
NWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIgXHUwNWU2XHUwNWU4XHUwNWQ5XHUwNWRhIFx1MDVkY1x1
MDVkNFx1MDVlOFx1MDVkMFx1MDVkNVx1MDVlYSAzLjg1IFx1MDVlMlx1MDVkMyAzLjk1IFYuIiwK
ICAgICAgICAgICJ3YWl0IjogIm5leHQiLAogICAgICAgICAgImNhYmxlIjogInJlZ3VsYXIiCiAg
ICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZTBcdTA1ZDcg
XHUwNWQwXHUwNWVhIHttaWN9IDEgXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkZS17ZG9uZ2xlfSwg
XHUwNWU5XHUwNWUwXHUwNWQ5XHUwNWQ0XHUwNWRkIFx1MDVlMlx1MDVkYyBcdTA1ZDRcdTA1ZTlc
dTA1ZDVcdTA1ZGNcdTA1ZDdcdTA1ZGYsIFx1MDVkMVx1MDVkY1x1MDVkOSBcdTA1ZDdcdTA1ZTRc
dTA1ZTZcdTA1ZDlcdTA1ZGQgXHUwNWQxXHUwNWQ5XHUwNWUwXHUwNWQ5XHUwNWQ0XHUwNWRkLiIs
CiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImVhY2gi
OiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWQ2XHUwNWU4XHUwNWRk
IFx1MDVkYlx1MDVkMFx1MDVkZiBcdTA1ZTdcdTA1ZDVcdTA1ZTRcdTA1ZTZcdTA1ZTBcdTA1ZDku
IFx1MDVkMVx1MDVkNlx1MDVkZVx1MDVkZiBcdTA1ZDRcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDhc
dTA1ZDQgXHUwNWQ0XHUwNWUxXHUwNWVhXHUwNWRiXHUwNWRjIFx1MDVlMlx1MDVkYyBcdTA1ZGVc
dTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSAxNSBcdTA1ZTlcdTA1
ZTBcdTA1ZDlcdTA1ZDVcdTA1ZWEgXHUwNWQ1XHUwNWQ0XHUwNWUyXHUwNWU4XHUwNWRhIFx1MDVk
ZVx1MDVkZVx1MDVkNVx1MDVlNlx1MDVlMi4gXHUwNWQxXHUwNWUxXHUwNWQ1XHUwNWUzIFx1MDVk
NFx1MDVlN1x1MDVkY1x1MDVkMyBtQSBcdTA1ZDUtVi4iLAogICAgICAgICAgIndhaXQiOiAibmV4
dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJmaW5pc2giOiBbXQogICAgfSwKICAgIHsKICAg
ICAgImlkIjogInIwNS1jaGFubmVsIiwKICAgICAgInN0YWdlIjogNCwKICAgICAgInRpdGxlIjog
Ilx1MDVlMlx1MDVlOFx1MDVkNVx1MDVlNTogMSAvIDYgLyAxMSIsCiAgICAgICJ3aHkiOiAiXHUw
NWU4XHUwNWU5XHUwNWVhXHUwNWQ1XHUwNWVhIFdpRmkgXHUwNWU5XHUwNWRjIFx1MDVlOVx1MDVk
Ylx1MDVlMFx1MDVkOVx1MDVkZCBcdTA1ZDlcdTA1ZDVcdTA1ZTlcdTA1ZDFcdTA1ZDVcdTA1ZWEg
XHUwNWQxXHUwNWUyXHUwNWU4XHUwNWQ1XHUwNWU2XHUwNWQ5XHUwNWRkIFx1MDVkZVx1MDVlMVx1
MDVkNVx1MDVkOVx1MDVkZVx1MDVkOVx1MDVkZC4gXHUwNWRlXHUwNWU4XHUwNWQwXHUwNWQ0IFx1
MDVkYlx1MDVkZVx1MDVkNCBcdTA1ZDRcdTA1ZTJcdTA1ZDVcdTA1ZGVcdTA1ZTEgXHUwNWQxXHUw
NWRiXHUwNWRjIFx1MDVlMlx1MDVlOFx1MDVkNVx1MDVlNSBcdTA1ZTRcdTA1ZDVcdTA1ZDJcdTA1
ZTIsIFx1MDVkNVx1MDVlN1x1MDVkNVx1MDVkMVx1MDVlMiBcdTA1ZTJcdTA1ZThcdTA1ZDVcdTA1
ZTUgXHUwNWQxXHUwNWU4XHUwNWQ5XHUwNWU4XHUwNWVhIFx1MDVkZVx1MDVkN1x1MDVkM1x1MDVk
Yy4iLAogICAgICAibW9kZSI6ICJyYWRpbyIsCiAgICAgICJyZWNvcmQiOiB0cnVlLAogICAgICAi
c2V0dGxlX3MiOiAxMCwKICAgICAgImdlYXIiOiBbCiAgICAgICAgIlx1MDVlMVx1MDVlNFx1MDVl
NyIsCiAgICAgICAgIlx1MDVkOFx1MDVkY1x1MDVlNFx1MDVkNVx1MDVkZiBcdTA1ZTJcdTA1ZGQg
XHUwNWQwXHUwNWU0XHUwNWRjXHUwNWQ5XHUwNWU3XHUwNWU2XHUwNWQ5XHUwNWQ5XHUwNWVhIFdp
RmkgQW5hbHl6ZXIiCiAgICAgIF0sCiAgICAgICJzZXR1cCI6IFsKICAgICAgICAie21pY30gXHUw
NWUyXHUwNWRjIFx1MDVlMVx1MDVlNFx1MDVlNywgNSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWRl
LXtkb25nbGV9LCBcdTA1ZDFcdTA1ZGNcdTA1ZDkgVVNCLiIKICAgICAgXSwKICAgICAgInBhcmFt
cyI6IHsKICAgICAgICAibGluayI6ICJlc3Bub3ciLAogICAgICAgICJzcmMiOiAidG9uZSIsCiAg
ICAgICAgInJhdGUiOiAxNjAwMCwKICAgICAgICAiY29kZWMiOiAiYWRwY20iLAogICAgICAgICJm
cmFtZV9tcyI6IDIwLAogICAgICAgICJ0eHB3ciI6IDE0CiAgICAgIH0sCiAgICAgICJzd2VlcCI6
IHsKICAgICAgICAia2V5IjogImNoIiwKICAgICAgICAidmFsdWVzIjogWwogICAgICAgICAgMSwK
ICAgICAgICAgIDYsCiAgICAgICAgICAxMQogICAgICAgIF0KICAgICAgfSwKICAgICAgInN0ZXBf
cyI6IDIwLAogICAgICAic2lnbmFsIjogIm5vbmUiLAogICAgICAibWV0cmljcyI6IFsKICAgICAg
ICAibG9zc19wY3QiLAogICAgICAgICJkcm9wb3V0cyIsCiAgICAgICAgImppdHRlcl9tcyIsCiAg
ICAgICAgInJzc2lfYXZnIiwKICAgICAgICAicnR0X21zIgogICAgICBdLAogICAgICAibWFudWFs
IjogWwogICAgICAgICJub3RlcyIKICAgICAgXSwKICAgICAgInByZXAiOiBbCiAgICAgICAgewog
ICAgICAgICAgInRleHQiOiAiXHUwNWU0XHUwNWVhXHUwNWQ3IFx1MDVkMVx1MDVkOFx1MDVkY1x1
MDVlNFx1MDVkNVx1MDVkZiBcdTA1ZDBcdTA1ZTRcdTA1ZGNcdTA1ZDlcdTA1ZTdcdTA1ZTZcdTA1
ZDlcdTA1ZDlcdTA1ZWEgV2lGaSBBbmFseXplciBcdTA1ZDVcdTA1ZTFcdTA1ZTRcdTA1ZDVcdTA1
ZTggXHUwNWRiXHUwNWRlXHUwNWQ0IFx1MDVlOFx1MDVlOVx1MDVlYVx1MDVkNVx1MDVlYSBcdTA1
ZDlcdTA1ZTkgXHUwNWQxXHUwNWUyXHUwNWU4XHUwNWQ1XHUwNWU2XHUwNWQ5XHUwNWRkIDEsIDYg
XHUwNWQ1LTExLiBcdTA1ZWFcdTA1ZThcdTA1ZTlcdTA1ZDVcdTA1ZGQgXHUwNWQxXHUwNWQ0XHUw
NWUyXHUwNWU4XHUwNWQ1XHUwNWVhIFx1MDVlOVx1MDVkYyBcdTA1ZGJcdTA1ZGMgXHUwNWU2XHUw
NWUyXHUwNWQzLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAg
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
OiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWUyXHUwNWU4XHUwNWQ1XHUwNWU1
IFx1MDVkMVx1MDVlNlx1MDVlMlx1MDVkMyBcdTA1ZDRcdTA1ZDZcdTA1ZDQ6IHt2YWx1ZX0uIFx1
MDVkNFx1MDVlN1x1MDVkY1x1MDVkMyBcdTA1ZDFcdTA1ZDRcdTA1ZTJcdTA1ZThcdTA1ZDVcdTA1
ZWEgXHUwNWRiXHUwNWRlXHUwNWQ0IFx1MDVlOFx1MDVlOVx1MDVlYVx1MDVkNVx1MDVlYSBcdTA1
ZThcdTA1ZDBcdTA1ZDlcdTA1ZWEgXHUwNWQxXHUwNWUyXHUwNWU4XHUwNWQ1XHUwNWU1IFx1MDVk
NFx1MDVkNlx1MDVkNC4gXHUwNWRjXHUwNWQ3XHUwNWU1IFwiXHUwNWQ0XHUwNWQxXHUwNWQwXCIu
IiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfQogICAgICBdLAogICAgICAiZmlu
aXNoIjogW10sCiAgICAgICJuZWVkc19nZWFyIjogIlx1MDVkOFx1MDVkY1x1MDVlNFx1MDVkNVx1
MDVkZiBcdTA1ZTJcdTA1ZGQgV2lGaSBBbmFseXplciIKICAgIH0sCiAgICB7CiAgICAgICJpZCI6
ICJyMDYtY29uZ2VzdGlvbiIsCiAgICAgICJzdGFnZSI6IDQsCiAgICAgICJ0aXRsZSI6ICJcdTA1
ZTJcdTA1ZDVcdTA1ZGVcdTA1ZTEgXHUwNWQxXHUwNWUyXHUwNWU4XHUwNWQ1XHUwNWU1OiBcdTA1
ZTlcdTA1ZTdcdTA1ZDggXHUwNWRlXHUwNWQ1XHUwNWRjIFx1MDVkNFx1MDVkNlx1MDVlOFx1MDVk
ZVx1MDVlYSBcdTA1ZDVcdTA1ZDlcdTA1ZDNcdTA1ZDBcdTA1ZDUiLAogICAgICAid2h5IjogIlx1
MDVkZVx1MDVkNCBcdTA1ZTdcdTA1ZDVcdTA1ZThcdTA1ZDQgXHUwNWRjXHUwNWQwXHUwNWQ1XHUw
NWQzXHUwNWQ5XHUwNWQ1IFx1MDVkYlx1MDVlOVx1MDVkZVx1MDVkYlx1MDVlOVx1MDVkOVx1MDVl
OCBcdTA1ZDBcdTA1ZDdcdTA1ZTggXHUwNWQxXHUwNWQwXHUwNWQ1XHUwNWVhXHUwNWQ1IFx1MDVl
Mlx1MDVlOFx1MDVkNVx1MDVlNSBcdTA1ZGVcdTA1ZTJcdTA1ZGVcdTA1ZDlcdTA1ZTEgXHUwNWQw
XHUwNWVhIFx1MDVkNFx1MDVkMFx1MDVkNVx1MDVkNVx1MDVkOVx1MDVlOCwgXHUwNWRiXHUwNWRl
XHUwNWQ1IFx1MDVkMVx1MDVkMVx1MDVkOVx1MDVlYSBcdTA1ZDBcdTA1ZDUgXHUwNWQxXHUwNWRl
XHUwNWU5XHUwNWU4XHUwNWQzLiIsCiAgICAgICJtb2RlIjogInJhZGlvIiwKICAgICAgInJlY29y
ZCI6IHRydWUsCiAgICAgICJzZXR0bGVfcyI6IDEwLAogICAgICAiZ2VhciI6IFsKICAgICAgICAi
XHUwNWUxXHUwNWU0XHUwNWU3IiwKICAgICAgICAiXHUwNWQ4XHUwNWRjXHUwNWU0XHUwNWQ1XHUw
NWRmIiwKICAgICAgICAiXHUwNWU4XHUwNWQwXHUwNWQ1XHUwNWQ4XHUwNWU4IFx1MDVkMFx1MDVk
NSBob3RzcG90IFx1MDVkMVx1MDVlMlx1MDVlOFx1MDVkNVx1MDVlNSA2IgogICAgICBdLAogICAg
ICAic2V0dXAiOiBbCiAgICAgICAgInttaWN9IFx1MDVlMlx1MDVkYyBcdTA1ZTFcdTA1ZTRcdTA1
ZTcsIDUgXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkZS17ZG9uZ2xlfSwgXHUwNWUyXHUwNWU4XHUw
NWQ1XHUwNWU1IDYsIFx1MDVkOFx1MDVkY1x1MDVlNFx1MDVkNVx1MDVkZiBcdTA1ZGVcdTA1ZDZc
dTA1ZThcdTA1ZDlcdTA1ZGQgXHUwNWQ1XHUwNWQ5XHUwNWQzXHUwNWQwXHUwNWQ1LiIKICAgICAg
XSwKICAgICAgInBhcmFtcyI6IHsKICAgICAgICAibGluayI6ICJlc3Bub3ciLAogICAgICAgICJz
cmMiOiAidG9uZSIsCiAgICAgICAgInJhdGUiOiAxNjAwMCwKICAgICAgICAiY29kZWMiOiAiYWRw
Y20iLAogICAgICAgICJmcmFtZV9tcyI6IDIwLAogICAgICAgICJ0eHB3ciI6IDE0LAogICAgICAg
ICJjaCI6IDYKICAgICAgfSwKICAgICAgInN3ZWVwIjogbnVsbCwKICAgICAgIm1hbnVhbF9zd2Vl
cCI6IHsKICAgICAgICAiZmllbGQiOiAibm90ZXMiLAogICAgICAgICJ2YWx1ZXMiOiBbCiAgICAg
ICAgICAiXHUwNWU5XHUwNWU3XHUwNWQ4IiwKICAgICAgICAgICJcdTA1ZTJcdTA1ZDVcdTA1ZGVc
dTA1ZTEgXHUwNWQ1XHUwNWQ5XHUwNWQzXHUwNWQwXHUwNWQ1IgogICAgICAgIF0KICAgICAgfSwK
ICAgICAgInN0ZXBfcyI6IDMwLAogICAgICAic2lnbmFsIjogIm5vbmUiLAogICAgICAibWV0cmlj
cyI6IFsKICAgICAgICAibG9zc19wY3QiLAogICAgICAgICJkcm9wb3V0cyIsCiAgICAgICAgImRy
b3BvdXRfbWF4X21zIiwKICAgICAgICAiaml0dGVyX21zIiwKICAgICAgICAicnR0X21zIgogICAg
ICBdLAogICAgICAibWFudWFsIjogWwogICAgICAgICJub3RlcyIKICAgICAgXSwKICAgICAgInBy
ZXAiOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ1XHUwNWQzXHUwNWQwIFx1
MDVlOVx1MDVkNFx1MDVlOFx1MDVkMFx1MDVkNVx1MDVkOFx1MDVlOCBcdTA1ZDBcdTA1ZDUgXHUw
NWQ0LWhvdHNwb3QgXHUwNWUyXHUwNWQ1XHUwNWQxXHUwNWQzIFx1MDVkMVx1MDVlMlx1MDVlOFx1
MDVkNVx1MDVlNSA2IChcdTA1ZDFcdTA1ZDNcdTA1ZDVcdTA1ZTcgXHUwNWQxLVdpRmkgQW5hbHl6
ZXIpLiBcdTA1ZDBcdTA1ZGQgXHUwNWRjXHUwNWQwLCBcdTA1ZDRcdTA1ZDFcdTA1ZDNcdTA1ZDlc
dTA1ZTdcdTA1ZDQgXHUwNWU0XHUwNWQ3XHUwNWQ1XHUwNWVhIFx1MDVkZVx1MDVkOVx1MDVkOVx1
MDVlNlx1MDVkMlx1MDVlYTogXHUwNWU4XHUwNWU5XHUwNWQ1XHUwNWRkIFx1MDVkMVx1MDVkNFx1
MDVlMlx1MDVlOFx1MDVkNVx1MDVlYS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAg
ICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVlMFx1MDVlYVx1MDVlNyBcdTA1
ZDBcdTA1ZWEgXHUwNWRiXHUwNWQxXHUwNWRjIFx1MDVkNC1VU0IgXHUwNWRlLXttaWN9LiIsCiAg
ICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29mZiIKICAgICAgICB9LAogICAgICAgIHsKICAgICAg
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
XHUwNWQzXHUwNWQ5XHUwNWQ5XHUwNWRmIFx1MDVkMVx1MDVkOFx1MDVkNVx1MDVlOCwgXHUwNWQ0
XHUwNWU5XHUwNWQwXHUwNWU4IFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNS4iLAogICAgICAgICAg
IndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1
MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWU5XHUwNWRjIFx1
MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoXHUyMjEyKSBcdTA1ZDBcdTA1ZGMgXHUwNWU0XHUwNWQz
IEJBVFx1MjIxMiBcdTA1ZDFcdTA1ZDJcdTA1ZDEge21pY30uIiwKICAgICAgICAgICJ3YWl0Ijog
Im5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1
ZTBcdTA1ZDcgXHUwNWQwXHUwNWVhIHttaWN9IDUgXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkZS17
ZG9uZ2xlfSwgXHUwNWU5XHUwNWUwXHUwNWQ5XHUwNWQ0XHUwNWRkIFx1MDVkMVx1MDVkMlx1MDVk
NVx1MDVkMVx1MDVkNCBcdTA1ZTlcdTA1ZDVcdTA1ZGNcdTA1ZDdcdTA1ZGYsIFx1MDVlN1x1MDVk
NSBcdTA1ZThcdTA1ZDBcdTA1ZDlcdTA1ZDlcdTA1ZDQgXHUwNWQxXHUwNWQ5XHUwNWUwXHUwNWQ5
XHUwNWQ0XHUwNWRkLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAg
ICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWQzXHUwNWRjXHUwNWU3IFx1MDVkMFx1
MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUw
NWU3LiBcdTA1ZDRcdTA1ZGVcdTA1ZDdcdTA1ZTlcdTA1ZDEgXHUwNWRlXHUwNWQ3XHUwNWRiXHUw
NWQ0IFx1MDVlOS17ZG9uZ2xlfSBcdTA1ZDlcdTA1ZTlcdTA1ZGVcdTA1ZTIgXHUwNWQwXHUwNWVh
IHttaWN9LiIsCiAgICAgICAgICAid2FpdCI6ICJtaWNfbGluayIKICAgICAgICB9CiAgICAgIF0s
CiAgICAgICJlYWNoIjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkZVx1MDVl
Nlx1MDVkMSBcdTA1ZDFcdTA1ZTZcdTA1ZTJcdTA1ZDMgXHUwNWQ0XHUwNWQ2XHUwNWQ0OiB7dmFs
dWV9LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAg
ICAgICAgInRleHQiOiAiXHUwNWQxXHUwNWU2XHUwNWUyXHUwNWQzIFwiXHUwNWUyXHUwNWQ1XHUw
NWRlXHUwNWUxIFx1MDVkNVx1MDVkOVx1MDVkM1x1MDVkMFx1MDVkNVwiOiBcdTA1ZDRcdTA1ZTBc
dTA1ZDcgXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVkOFx1MDVkY1x1MDVlNFx1MDVkNVx1MDVkZiAx
IFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZGUte2RvbmdsZX0gXHUwNWQ1XHUwNWQ0XHUwNWU0XHUw
NWUyXHUwNWRjIFx1MDVkMVx1MDVkNSBcdTA1ZDVcdTA1ZDlcdTA1ZDNcdTA1ZDBcdTA1ZDUgNEsg
XHUwNWQxXHUwNWQ5XHUwNWQ1XHUwNWQ4XHUwNWQ5XHUwNWQ1XHUwNWQxLiBcdTA1ZDFcdTA1ZTZc
dTA1ZTJcdTA1ZDMgXCJcdTA1ZTlcdTA1ZTdcdTA1ZDhcIjogXHUwNWUyXHUwNWU2XHUwNWQ1XHUw
NWU4IFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZDVcdTA1ZDVcdTA1ZDlcdTA1ZDNcdTA1ZDBcdTA1
ZDUuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfQogICAgICBdLAogICAgICAi
ZmluaXNoIjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVlMlx1MDVlNlx1MDVk
NVx1MDVlOCBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWQ1XHUwNWQ1XHUwNWQ5XHUwNWQzXHUwNWQw
XHUwNWQ1IFx1MDVkMVx1MDVkOFx1MDVkY1x1MDVlNFx1MDVkNVx1MDVkZi4iLAogICAgICAgICAg
IndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJuZWVkc19nZWFyIjogIlx1
MDVlOFx1MDVkMFx1MDVkNVx1MDVkOFx1MDVlOCBcdTA1ZDBcdTA1ZDUgaG90c3BvdCBcdTA1ZDFc
dTA1ZTJcdTA1ZThcdTA1ZDVcdTA1ZTUgNiIKICAgIH0sCiAgICB7CiAgICAgICJpZCI6ICJyMDct
bGF0ZW5jeS1jbGlja3MiLAogICAgICAic3RhZ2UiOiA0LAogICAgICAidGl0bGUiOiAiXHUwNWQ0
XHUwNWU5XHUwNWQ0XHUwNWQ5XHUwNWQ0IFx1MDVkZVx1MDVlN1x1MDVlNlx1MDVkNCBcdTA1ZGNc
dTA1ZTdcdTA1ZTZcdTA1ZDQgKFx1MDVlN1x1MDVkY1x1MDVkOVx1MDVlN1x1MDVkOVx1MDVkZCki
LAogICAgICAid2h5IjogIkJCIFx1MDVkZVx1MDVlOVx1MDVkZVx1MDVkOVx1MDVlMiBcdTA1ZTdc
dTA1ZGNcdTA1ZDlcdTA1ZTcgXHUwNWQ1XHUwNWRlXHUwNWQ1XHUwNWQzXHUwNWQzIFx1MDVkZVx1
MDVlYVx1MDVkOSBcdTA1ZDRcdTA1ZDVcdTA1ZDAgXHUwNWQ3XHUwNWQ1XHUwNWQ2XHUwNWU4IFx1
MDVkM1x1MDVlOFx1MDVkYSBcdTA1ZDRcdTA1ZGVcdTA1ZDlcdTA1ZTdcdTA1ZThcdTA1ZDVcdTA1
ZTRcdTA1ZDVcdTA1ZGYgXHUwNWQ1XHUwNWQ0XHUwNWU4XHUwNWQzXHUwNWQ5XHUwNWQ1LiBcdTA1
ZDRcdTA1ZTZcdTA1ZTJcdTA1ZDMgXHUwNWQ0XHUwNWU4XHUwNWQwXHUwNWU5XHUwNWQ1XHUwNWRm
IChVU0IsIFx1MDVkMVx1MDVkY1x1MDVkOSBcdTA1ZThcdTA1ZDNcdTA1ZDlcdTA1ZDUpIFx1MDVk
NFx1MDVkNVx1MDVkMCBcdTA1ZDRcdTA1ZDFcdTA1ZTFcdTA1ZDlcdTA1ZTEgXHUwNWU5XHUwNWRl
XHUwNWU0XHUwNWQ3XHUwNWQ5XHUwNWVhXHUwNWQ5XHUwNWRkIFx1MDVkZVx1MDVkYlx1MDVkYyBc
dTA1ZTdcdTA1ZDlcdTA1ZTlcdTA1ZDVcdTA1ZTguIiwKICAgICAgIm1vZGUiOiAidXNiIiwKICAg
ICAgInJlY29yZCI6IHRydWUsCiAgICAgICJzZXR0bGVfcyI6IDEwLAogICAgICAiZ2VhciI6IFsK
ICAgICAgICAiXHUwNWU4XHUwNWRlXHUwNWU3XHUwNWQ1XHUwNWRjIFx1MDVlOVx1MDVkYyBCQiIs
CiAgICAgICAgIlx1MDVlMVx1MDVlOFx1MDVkMlx1MDVkYyIKICAgICAgXSwKICAgICAgInNldHVw
IjogWwogICAgICAgICJ7bWljfSBcdTA1ZDEtVVNCLCAyMCBcdTA1ZTFcIlx1MDVkZSBcdTA1ZGVc
dTA1ZDRcdTA1ZThcdTA1ZGVcdTA1ZTdcdTA1ZDVcdTA1ZGMgXHUwNWU5XHUwNWRjIEJCLCB7ZG9u
Z2xlfSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWQwXHUwNWQ3XHUwNWQzLiIKICAgICAgXSwKICAg
ICAgInBhcmFtcyI6IHsKICAgICAgICAic3JjIjogIm1pYyIsCiAgICAgICAgInJhdGUiOiAxNjAw
MCwKICAgICAgICAiY29kZWMiOiAiYWRwY20iLAogICAgICAgICJmcmFtZV9tcyI6IDIwLAogICAg
ICAgICJ0eHB3ciI6IDE0LAogICAgICAgICJnYWluIjogMTIsCiAgICAgICAgImJsZV9waHkiOiAi
Mm0iLAogICAgICAgICJ3aWZpX3BzIjogIm5vbmUiCiAgICAgIH0sCiAgICAgICJzd2VlcCI6IHsK
ICAgICAgICAia2V5IjogImxpbmsiLAogICAgICAgICJ2YWx1ZXMiOiBbCiAgICAgICAgICAidXNi
IiwKICAgICAgICAgICJlc3Bub3ciLAogICAgICAgICAgInVkcCIsCiAgICAgICAgICAidGNwIiwK
ICAgICAgICAgICJibGUiCiAgICAgICAgXQogICAgICB9LAogICAgICAic3RlcF9zIjogMTUsCiAg
ICAgICJzaWduYWwiOiAiY2xpY2tzIiwKICAgICAgIm1ldHJpY3MiOiBbCiAgICAgICAgImxhdGVu
Y3lfbXMiLAogICAgICAgICJydHRfbXMiLAogICAgICAgICJqaXR0ZXJfbXMiLAogICAgICAgICJs
b3NzX3BjdCIKICAgICAgXSwKICAgICAgIm1hbnVhbCI6IFsKICAgICAgICAibm90ZXMiCiAgICAg
IF0sCiAgICAgICJwcmVwIjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1
MDVkM1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUwNWRlXHUwNWQ2XHUw
NWQ5XHUwNWRmIFx1MDVkMFx1MDVlYSB7bWljfTogMy45MCBWLCBcdTA1ZDRcdTA1ZDJcdTA1ZDFc
dTA1ZGNcdTA1ZDQgMC41MCBBLCBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZDQgXHUwNWQz
XHUwNWQ1XHUwNWRjXHUwNWU3XHUwNWVhLCBcdTA1ZDdcdTA1ZDVcdTA1ZDhcdTA1ZDlcdTA1ZGQg
XHUwNWUyXHUwNWRjIEJBVCsvQkFUXHUyMjEyLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IiwK
ICAgICAgICAgICJjYWJsZSI6ICJjdXQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAi
dGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWRiXHUwNWQxXHUwNWRj
IFx1MDVkNFx1MDVkN1x1MDVlYVx1MDVkNVx1MDVkYSBcdTA1ZGVcdTA1ZDdcdTA1ZDFcdTA1ZTgg
XHUwNWQwXHUwNWVhIHttaWN9IFx1MDVkYy1CQi4iLAogICAgICAgICAgIndhaXQiOiAibWljX3Vz
Yl9vbiIsCiAgICAgICAgICAiY2FibGUiOiAiY3V0IgogICAgICAgIH0sCiAgICAgICAgewogICAg
ICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVkMFx1MDVlYSB7bWljfSBcdTA1
ZDFcdTA1ZGJcdTA1ZDFcdTA1ZGMgVVNCIFx1MDVkYy1CQi4iLAogICAgICAgICAgIndhaXQiOiAi
bWljX3VzYl9vbiIsCiAgICAgICAgICAiY2FibGUiOiAicmVndWxhciIKICAgICAgICB9LAogICAg
ICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVlMFx1MDVkNyBcdTA1ZDBcdTA1ZWEg
e21pY30gMSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWRlLXtkb25nbGV9LCBcdTA1ZTlcdTA1ZTBc
dTA1ZDlcdTA1ZDRcdTA1ZGQgXHUwNWUyXHUwNWRjIFx1MDVkNFx1MDVlOVx1MDVkNVx1MDVkY1x1
MDVkN1x1MDVkZiwgXHUwNWQxXHUwNWRjXHUwNWQ5IFx1MDVkN1x1MDVlNFx1MDVlNlx1MDVkOVx1
MDVkZCBcdTA1ZDFcdTA1ZDlcdTA1ZTBcdTA1ZDlcdTA1ZDRcdTA1ZGQuIiwKICAgICAgICAgICJ3
YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1
ZDRcdTA1ZTBcdTA1ZDcgXHUwNWQwXHUwNWVhIHttaWN9IDIwIFx1MDVlMVwiXHUwNWRlIFx1MDVk
ZVx1MDVkNVx1MDVkYyBcdTA1ZDRcdTA1ZThcdTA1ZGVcdTA1ZTdcdTA1ZDVcdTA1ZGMgXHUwNWU5
XHUwNWRjIEJCLCBcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWQ0XHUwNWRlXHUwNWQ5XHUwNWU3XHUw
NWU4XHUwNWQ1XHUwNWU0XHUwNWQ1XHUwNWRmIFx1MDVlNFx1MDVkNVx1MDVlMFx1MDVkNCBcdTA1
ZGNcdTA1ZThcdTA1ZGVcdTA1ZTdcdTA1ZDVcdTA1ZGMuIFx1MDVlMlx1MDVkNVx1MDVlNlx1MDVk
ZVx1MDVlYSBCQiBcdTA1ZTJcdTA1ZGMgNTAlLCBcdTA1ZDVcdTA1ZDBcdTA1ZGMgXHUwNWVhXHUw
NWU5XHUwNWUwXHUwNWQ0IFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNCBcdTA1ZTJcdTA1ZDMgXHUw
NWUxXHUwNWQ1XHUwNWUzIFx1MDVkNFx1MDVkMVx1MDVkM1x1MDVkOVx1MDVlN1x1MDVkNC4iLAog
ICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0
ZXh0IjogIlx1MDVkZVx1MDVlMlx1MDVkYlx1MDVlOVx1MDVkOVx1MDVkNSBcdTA1ZDBcdTA1ZGMg
XHUwNWVhXHUwNWQ2XHUwNWQ5XHUwNWQ2IFx1MDVkM1x1MDVkMVx1MDVlOCBcdTA1ZTJcdTA1ZDMg
XHUwNWUxXHUwNWQ1XHUwNWUzIFx1MDVkNFx1MDVkMVx1MDVkM1x1MDVkOVx1MDVlN1x1MDVkNC4g
XHUwNWRjXHUwNWQ3XHUwNWU1IFwiXHUwNWQ0XHUwNWQxXHUwNWQwXCIuIiwKICAgICAgICAgICJ3
YWl0IjogIm5leHQiCiAgICAgICAgfQogICAgICBdLAogICAgICAiZmluaXNoIjogW10KICAgIH0s
CiAgICB7CiAgICAgICJpZCI6ICJyMDgtcmVjb25uZWN0IiwKICAgICAgInN0YWdlIjogNCwKICAg
ICAgInRpdGxlIjogIlx1MDVkNlx1MDVkZVx1MDVkZiBcdTA1ZDdcdTA1ZDlcdTA1ZDFcdTA1ZDVc
dTA1ZTggXHUwNWRlXHUwNWQ3XHUwNWQzXHUwNWU5IFx1MDVkMFx1MDVkN1x1MDVlOFx1MDVkOSBc
dTA1ZGJcdTA1ZDlcdTA1ZDFcdTA1ZDVcdTA1ZDkiLAogICAgICAid2h5IjogIlx1MDVkYlx1MDVk
ZVx1MDVkNCBcdTA1ZDZcdTA1ZGVcdTA1ZGYgXHUwNWQ0XHUwNWQwXHUwNWQ1XHUwNWQzXHUwNWQ5
XHUwNWQ1IFx1MDVlMFx1MDVlMlx1MDVkY1x1MDVkZCBcdTA1ZGJcdTA1ZTkte21pY30gXHUwNWUw
XHUwNWRiXHUwNWQxXHUwNWQ0IFx1MDVkNVx1MDVlMFx1MDVkM1x1MDVkY1x1MDVlNyAoXHUwNWUx
XHUwNWQ1XHUwNWRjXHUwNWRjXHUwNWQ0IFx1MDVlOFx1MDVkNVx1MDVlNFx1MDVlNFx1MDVlYSwg
XHUwNWQwXHUwNWQ5XHUwNWU0XHUwNWQ1XHUwNWUxKS4gXHUwNWQ0XHUwNWQ0XHUwNWU0XHUwNWUx
XHUwNWU3XHUwNWQ0IFx1MDVkNFx1MDVkMFx1MDVlOFx1MDVkNVx1MDVkYlx1MDVkNCBcdTA1ZDFc
dTA1ZTZcdTA1ZTJcdTA1ZDMgXHUwNWQ0XHUwNWQ5XHUwNWQwIFx1MDVkNlx1MDVkZVx1MDVkZiBc
dTA1ZDRcdTA1ZDdcdTA1ZDlcdTA1ZDFcdTA1ZDVcdTA1ZTggXHUwNWRlXHUwNWQ3XHUwNWQzXHUw
NWU5IFx1MDVkY1x1MDVkYlx1MDVkYyBcdTA1ZTdcdTA1ZDlcdTA1ZTlcdTA1ZDVcdTA1ZTguIiwK
ICAgICAgIm1vZGUiOiAicG93ZXIiLAogICAgICAicmVjb3JkIjogdHJ1ZSwKICAgICAgInNldHRs
ZV9zIjogMTAsCiAgICAgICJnZWFyIjogWwogICAgICAgICJcdTA1ZTFcdTA1ZTRcdTA1ZTciCiAg
ICAgIF0sCiAgICAgICJzZXR1cCI6IFsKICAgICAgICAie21pY30gXHUwNWUyXHUwNWRjIFx1MDVl
MVx1MDVlNFx1MDVlNywge2RvbmdsZX0gXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkMFx1MDVkN1x1
MDVkMy4gXHUwNWQ0XHUwNWQ0XHUwNWQyXHUwNWQzXHUwNWU4XHUwNWQ0IFx1MDVlMFx1MDVlOVx1
MDVkZVx1MDVlOFx1MDVlYSBcdTA1ZDEte21pY30gXHUwNWRiXHUwNWRhIFx1MDVlOVx1MDVkNFx1
MDVkNVx1MDVkMCBcdTA1ZDdcdTA1ZDVcdTA1ZDZcdTA1ZTggXHUwNWRjXHUwNWQwXHUwNWQ1XHUw
NWVhXHUwNWQ1IFx1MDVlN1x1MDVkOVx1MDVlOVx1MDVkNVx1MDVlOC4iCiAgICAgIF0sCiAgICAg
ICJwYXJhbXMiOiB7CiAgICAgICAgInNyYyI6ICJ0b25lIiwKICAgICAgICAicmF0ZSI6IDE2MDAw
LAogICAgICAgICJjb2RlYyI6ICJhZHBjbSIsCiAgICAgICAgImZyYW1lX21zIjogMjAsCiAgICAg
ICAgInR4cHdyIjogMTQsCiAgICAgICAgImJsZV9waHkiOiAiMm0iLAogICAgICAgICJ3aWZpX3Bz
IjogIm5vbmUiCiAgICAgIH0sCiAgICAgICJzd2VlcCI6IHsKICAgICAgICAia2V5IjogImxpbmsi
LAogICAgICAgICJ2YWx1ZXMiOiBbCiAgICAgICAgICAiZXNwbm93IiwKICAgICAgICAgICJ1ZHAi
LAogICAgICAgICAgInRjcCIsCiAgICAgICAgICAiYmxlIgogICAgICAgIF0KICAgICAgfSwKICAg
ICAgInN0ZXBfcyI6IDMwLAogICAgICAic2lnbmFsIjogIm5vbmUiLAogICAgICAibWV0cmljcyI6
IFsKICAgICAgICAiZHJvcG91dF9tYXhfbXMiLAogICAgICAgICJkcm9wb3V0cyIsCiAgICAgICAg
Imxvc3NfcGN0IgogICAgICBdLAogICAgICAibWFudWFsIjogWwogICAgICAgICJub3RlcyIKICAg
ICAgXSwKICAgICAgInByZXAiOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRi
XHUwNWQxXHUwNWQ0IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEg
XHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChPVVRQVVQgT0ZGKS4iLAogICAgICAgICAgIndhaXQi
OiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkYlx1
MDVkNVx1MDVkNVx1MDVkZiBcdTA1ZDFcdTA1ZTFcdTA1ZTRcdTA1ZTcgMy45MCBWIFx1MDVkNVx1
MDVkNFx1MDVkMlx1MDVkMVx1MDVkY1x1MDVlYSBcdTA1ZDZcdTA1ZThcdTA1ZGQgMC41MCBBLiIs
CiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAg
InRleHQiOiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1
ZTlcdTA1ZGMgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3ICgrKSBcdTA1ZDBcdTA1ZGMgQkFUKyBc
dTA1ZDFcdTA1ZDJcdTA1ZDEge21pY30uIFx1MDVkMFx1MDVkZCBcdTA1ZGVcdTA1ZDVcdTA1ZGNc
dTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZTJcdTA1ZDNcdTA1ZDlcdTA1ZDlc
dTA1ZGYgXHUwNWQxXHUwNWQ4XHUwNWQ1XHUwNWU4IFx1MDVkZVx1MDVkMVx1MDVkM1x1MDVkOVx1
MDVlN1x1MDVkNCBcdTA1ZTdcdTA1ZDVcdTA1ZDNcdTA1ZGVcdTA1ZWEsIFx1MDVkNFx1MDVlOVx1
MDVkMFx1MDVlOCBcdTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDUuIiwKICAgICAgICAgICJ3YWl0Ijog
Im5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1
ZDVcdTA1ZDggXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1
ZTFcdTA1ZTRcdTA1ZTcgKFx1MjIxMikgXHUwNWQwXHUwNWRjIFx1MDVlNFx1MDVkMyBCQVRcdTIy
MTIgXHUwNWQxXHUwNWQyXHUwNWQxIHttaWN9LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0Igog
ICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ1XHUwNWQzXHUwNWQw
IFx1MDVlOVx1MDVkNFx1MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZDRcdTA1ZDdcdTA1ZWFcdTA1ZDVc
dTA1ZGEgXHUwNWRlXHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVkMFx1MDVlYSB7bWljfSBcdTA1ZGMt
QkIuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiLAogICAgICAgICAgImNhYmxlIjogImN1dCIK
ICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVkM1x1MDVk
Y1x1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQwXHUwNWVhIFx1MDVk
NFx1MDVlMVx1MDVlNFx1MDVlNyAoT1VUUFVUIE9OKS4iLAogICAgICAgICAgIndhaXQiOiAibWlj
X3VzYl9vbiIsCiAgICAgICAgICAiY2FibGUiOiAiY3V0IgogICAgICAgIH0sCiAgICAgICAgewog
ICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWQzXHUwNWRjXHUwNWU3IFx1MDVkMFx1MDVlYSBc
dTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChP
VVRQVVQgT04pLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IiwKICAgICAgICAgICJjYWJsZSI6
ICJyZWd1bGFyIgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0
XHUwNWUwXHUwNWQ3IFx1MDVkMFx1MDVlYSB7bWljfSAxIFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1
ZGUte2RvbmdsZX0sIFx1MDVlOVx1MDVlMFx1MDVkOVx1MDVkNFx1MDVkZCBcdTA1ZTJcdTA1ZGMg
XHUwNWQ0XHUwNWU5XHUwNWQ1XHUwNWRjXHUwNWQ3XHUwNWRmLCBcdTA1ZDFcdTA1ZGNcdTA1ZDkg
XHUwNWQ3XHUwNWU0XHUwNWU2XHUwNWQ5XHUwNWRkIFx1MDVkMVx1MDVkOVx1MDVlMFx1MDVkOVx1
MDVkNFx1MDVkZC4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAg
IHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVkZVx1MDVkN1x1MDVlOVx1MDVkMSBcdTA1
ZTlcdTA1ZDVcdTA1ZGVcdTA1ZTggXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVkNFx1MDVkMlx1MDVk
M1x1MDVlOFx1MDVkNCBcdTA1ZDEte21pY30gXHUwNWQxXHUwNWRiXHUwNWRjIFx1MDVlNlx1MDVl
Mlx1MDVkMywgXHUwNWRiXHUwNWRhIFx1MDVlOVx1MDVkMFx1MDVkN1x1MDVlOFx1MDVkOSBcdTA1
ZGJcdTA1ZDlcdTA1ZDFcdTA1ZDVcdTA1ZDkgXHUwNWQ0XHUwNWQ1XHUwNWQwIFx1MDVkN1x1MDVk
NVx1MDVkNlx1MDVlOCBcdTA1ZGNcdTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDUgXHUwNWU3XHUwNWQ5
XHUwNWU5XHUwNWQ1XHUwNWU4LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0K
ICAgICAgXSwKICAgICAgImVhY2giOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUw
NWQxXHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQ4XHUwNWQ0IFx1MDVkNFx1MDVkMVx1MDVkMFx1MDVk
NCAoMzAgXHUwNWU5XHUwNWUwXHUwNWQ5XHUwNWQ1XHUwNWVhKTogXHUwNWUxXHUwNWU0XHUwNWQ1
XHUwNWU4IDUgXHUwNWU5XHUwNWUwXHUwNWQ5XHUwNWQ1XHUwNWVhIFx1MDVkZVx1MDVlYVx1MDVk
N1x1MDVkOVx1MDVkY1x1MDVlYVx1MDVkNCwgXHUwNWRiXHUwNWQxXHUwNWQ0IFx1MDVkMFx1MDVl
YSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3
LCBcdTA1ZTFcdTA1ZTRcdTA1ZDVcdTA1ZTggXHUwNWU5XHUwNWUwXHUwNWQ5XHUwNWQ5XHUwNWQ0
IFx1MDVkMFx1MDVkN1x1MDVlYSBcdTA1ZDVcdTA1ZDRcdTA1ZDNcdTA1ZGNcdTA1ZTcgXHUwNWU5
XHUwNWQ1XHUwNWQxLiBcdTA1ZDBcdTA1ZGMgXHUwNWVhXHUwNWQ5XHUwNWQyXHUwNWUyIFx1MDVk
MS17ZG9uZ2xlfS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAg
IHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkMFx1MDVkZCBcdTA1ZDRcdTA1ZDBcdTA1ZDVcdTA1
ZDNcdTA1ZDlcdTA1ZDUgXHUwNWRjXHUwNWQwIFx1MDVkN1x1MDVkNlx1MDVlOCBcdTA1ZTJcdTA1
ZDMgXHUwNWUxXHUwNWQ1XHUwNWUzIFx1MDVkNFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkOFx1MDVk
NCwgXHUwNWU4XHUwNWU5XHUwNWQ1XHUwNWRkIFx1MDVkMVx1MDVkNFx1MDVlMlx1MDVlOFx1MDVk
NVx1MDVlYSBcIlx1MDVkY1x1MDVkMCBcdTA1ZDdcdTA1ZDZcdTA1ZThcIi4iLAogICAgICAgICAg
IndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJmaW5pc2giOiBbXQogICAg
fSwKICAgIHsKICAgICAgImlkIjogInIwOS10eHB3ci1jdXJyZW50IiwKICAgICAgInN0YWdlIjog
NCwKICAgICAgInRpdGxlIjogIlx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZTlcdTA1ZDlc
dTA1ZDNcdTA1ZDVcdTA1ZTggXHUwNWRlXHUwNWQ1XHUwNWRjIFx1MDVkNlx1MDVlOFx1MDVkZCAo
XHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkMFx1MDVkN1x1MDVkMykiLAogICAgICAid2h5IjogIlx1
MDVkYlx1MDVkZVx1MDVkNCBcdTA1ZGJcdTA1ZGMgZEJtIFx1MDVlMlx1MDVkNVx1MDVkY1x1MDVk
NCBcdTA1ZDFcdTA1ZDZcdTA1ZThcdTA1ZGQuIFx1MDVkMVx1MDVkOVx1MDVkN1x1MDVkMyBcdTA1
ZTJcdTA1ZGQgYTA0IFx1MDVlN1x1MDVkNVx1MDVkMVx1MDVlMiBcdTA1ZDBcdTA1ZWEgXHUwNWQ0
XHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVkNFx1MDVlMFx1MDVkZVx1MDVkNVx1MDVkYSBc
dTA1ZDFcdTA1ZDlcdTA1ZDVcdTA1ZWFcdTA1ZTggXHUwNWU5XHUwNWU5XHUwNWQ1XHUwNWQ1XHUw
NWQ0IFx1MDVkY1x1MDVlOVx1MDVkM1x1MDVlOCBcdTA1ZDFcdTA1ZDUuIiwKICAgICAgIm1vZGUi
OiAicG93ZXIiLAogICAgICAicmVjb3JkIjogdHJ1ZSwKICAgICAgInNldHRsZV9zIjogMTUsCiAg
ICAgICJnZWFyIjogWwogICAgICAgICJcdTA1ZTFcdTA1ZTRcdTA1ZTciLAogICAgICAgICJcdTA1
ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSAoXHUwNWQ2XHUw
NWU4XHUwNWRkKSIsCiAgICAgICAgIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVk
ZVx1MDVkOFx1MDVlOCBCIChcdTA1ZGVcdTA1ZWFcdTA1ZDcpIgogICAgICBdLAogICAgICAic2V0
dXAiOiBbCiAgICAgICAgIlx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZDNcdTA1ZThcdTA1ZGEgXHUw
NWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEsIHtkb25nbGV9
IFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZDBcdTA1ZDdcdTA1ZDMsIFx1MDVkMFx1MDVlMFx1MDVk
OFx1MDVlMFx1MDVkNCBcdTA1ZGVcdTA1ZDdcdTA1ZDVcdTA1ZDFcdTA1ZThcdTA1ZWEuIgogICAg
ICBdLAogICAgICAicGFyYW1zIjogewogICAgICAgICJsaW5rIjogImVzcG5vdyIsCiAgICAgICAg
InNyYyI6ICJ0b25lIiwKICAgICAgICAicmF0ZSI6IDE2MDAwLAogICAgICAgICJjb2RlYyI6ICJh
ZHBjbSIsCiAgICAgICAgImZyYW1lX21zIjogMjAsCiAgICAgICAgImNoIjogNgogICAgICB9LAog
ICAgICAic3dlZXAiOiB7CiAgICAgICAgImtleSI6ICJ0eHB3ciIsCiAgICAgICAgInZhbHVlcyI6
IFsKICAgICAgICAgIDIsCiAgICAgICAgICA1LAogICAgICAgICAgOCwKICAgICAgICAgIDExLAog
ICAgICAgICAgMTQsCiAgICAgICAgICAxNywKICAgICAgICAgIDIwCiAgICAgICAgXQogICAgICB9
LAogICAgICAic3RlcF9zIjogMTUsCiAgICAgICJzaWduYWwiOiAibm9uZSIsCiAgICAgICJtZXRy
aWNzIjogWwogICAgICAgICJyc3NpX2F2ZyIsCiAgICAgICAgInJzc2lfbWluIiwKICAgICAgICAi
bG9zc19wY3QiLAogICAgICAgICJqaXR0ZXJfbXMiCiAgICAgIF0sCiAgICAgICJtYW51YWwiOiBb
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
dGV4dCI6ICJcdTA1ZDRcdTA1ZDNcdTA1ZGNcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVl
Nlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBPTiku
IFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIFx1MDVl
Nlx1MDVlOFx1MDVkOVx1MDVkYSBcdTA1ZGNcdTA1ZDRcdTA1ZThcdTA1ZDBcdTA1ZDVcdTA1ZWEg
My44NSBcdTA1ZTJcdTA1ZDMgMy45NSBWLiIsCiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29u
IiwKICAgICAgICAgICJjYWJsZSI6ICJjdXQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAg
ICAidGV4dCI6ICJcdTA1ZDRcdTA1ZDNcdTA1ZGNcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkOVx1
MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBP
TikuIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIFx1
MDVlNlx1MDVlOFx1MDVkOVx1MDVkYSBcdTA1ZGNcdTA1ZDRcdTA1ZThcdTA1ZDBcdTA1ZDVcdTA1
ZWEgMy44NSBcdTA1ZTJcdTA1ZDMgMy45NSBWLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IiwK
ICAgICAgICAgICJjYWJsZSI6ICJyZWd1bGFyIgogICAgICAgIH0sCiAgICAgICAgewogICAgICAg
ICAgInRleHQiOiAiXHUwNWQ1XHUwNWQzXHUwNWQwIFx1MDVlOVx1MDVkNFx1MDVkMFx1MDVlMFx1
MDVkOFx1MDVlMFx1MDVkNCBcdTA1ZDRcdTA1ZDdcdTA1ZDlcdTA1ZTZcdTA1ZDVcdTA1ZTBcdTA1
ZDlcdTA1ZWEgXHUwNWRlXHUwNWQ3XHUwNWQ1XHUwNWQxXHUwNWU4XHUwNWVhIFx1MDVkYy17bWlj
fSAoXHUwNWRlXHUwNWQ3XHUwNWQxXHUwNWU4IFUuRkwgXHUwNWRjXHUwNWQ3XHUwNWQ1XHUwNWU1
IFx1MDVlMlx1MDVkMyBcdTA1ZDRcdTA1ZTFcdTA1ZDVcdTA1ZTMpLiIsCiAgICAgICAgICAid2Fp
dCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ1
XHUwNWQzXHUwNWQwIFx1MDVlOVx1MDVkMlx1MDVkZCBcdTA1ZGMte2RvbmdsZX0gXHUwNWRlXHUw
NWQ3XHUwNWQ1XHUwNWQxXHUwNWU4XHUwNWVhIFx1MDVkMFx1MDVlMFx1MDVkOFx1MDVlMFx1MDVk
NCBcdTA1ZDdcdTA1ZDlcdTA1ZTZcdTA1ZDVcdTA1ZTBcdTA1ZDlcdTA1ZWEsIFx1MDVlMlx1MDVk
NVx1MDVkZVx1MDVkM1x1MDVlYSBcdTA1ZDBcdTA1ZTBcdTA1ZGJcdTA1ZDlcdTA1ZWEuIFx1MDVk
NFx1MDVkOVx1MDVkMCBcdTA1ZTBcdTA1ZTlcdTA1ZDBcdTA1ZThcdTA1ZWEgXHUwNWRlXHUwNWQ3
XHUwNWQ1XHUwNWQxXHUwNWU4XHUwNWVhIFx1MDVkMVx1MDVkYlx1MDVkYyBcdTA1ZDRcdTA1ZDFc
dTA1ZDNcdTA1ZDlcdTA1ZTdcdTA1ZDVcdTA1ZWEuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQi
CiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZTBcdTA1
ZDcgXHUwNWQwXHUwNWVhIHttaWN9IDEgXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkZS17ZG9uZ2xl
fSwgXHUwNWU5XHUwNWUwXHUwNWQ5XHUwNWQ0XHUwNWRkIFx1MDVlMlx1MDVkYyBcdTA1ZDRcdTA1
ZTlcdTA1ZDVcdTA1ZGNcdTA1ZDdcdTA1ZGYsIFx1MDVkMVx1MDVkY1x1MDVkOSBcdTA1ZDdcdTA1
ZTRcdTA1ZTZcdTA1ZDlcdTA1ZGQgXHUwNWQxXHUwNWQ5XHUwNWUwXHUwNWQ5XHUwNWQ0XHUwNWRk
LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImVh
Y2giOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQxXHUwNWQ2XHUwNWRlXHUw
NWRmIFx1MDVkNFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkOFx1MDVkNCBcdTA1ZDRcdTA1ZTFcdTA1
ZWFcdTA1ZGJcdTA1ZGMgXHUwNWUyXHUwNWRjIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVk
OVx1MDVkZVx1MDVkOFx1MDVlOCBBIFx1MDVkNVx1MDVkNlx1MDVkYlx1MDVkNVx1MDVlOCBcdTA1
ZTJcdTA1ZThcdTA1ZGEgXHUwNWRlXHUwNWRlXHUwNWQ1XHUwNWU2XHUwNWUyLiBcdTA1ZDFcdTA1
ZTFcdTA1ZDVcdTA1ZTMgXHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQzIFx1MDVkMFx1MDVkNVx1MDVl
YVx1MDVkNSAobUEpIFx1MDVkNVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZGVcdTA1ZWFcdTA1ZDcg
XHUwNWRlXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIg
KFYpLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAg
ImZpbmlzaCI6IFtdCiAgICB9LAogICAgewogICAgICAiaWQiOiAiYTAxLXJhbmdlLWVzcG5vdyIs
CiAgICAgICJzdGFnZSI6IDUsCiAgICAgICJ0aXRsZSI6ICJcdTA1ZDhcdTA1ZDVcdTA1ZDVcdTA1
ZDcgXHUwNWU3XHUwNWQ1IFx1MDVlOFx1MDVkMFx1MDVkOVx1MDVkOVx1MDVkNDogRVNQLU5PVyIs
CiAgICAgICJ3aHkiOiAiXHUwNWQ5XHUwNWUyXHUwNWQzIFx1MDVkNFx1MDVkZVx1MDVkNVx1MDVl
Nlx1MDVlOCAxMCBcdTA1ZTJcdTA1ZDMgMTUgXHUwNWRlXHUwNWQ4XHUwNWU4LCBcdTA1ZDBcdTA1
ZDFcdTA1ZGMgXHUwNWUyXHUwNWRkIFx1MDVkMFx1MDVlMFx1MDVkOFx1MDVlMFx1MDVkNCBcdTA1
ZDdcdTA1ZDlcdTA1ZTZcdTA1ZDVcdTA1ZTBcdTA1ZDlcdTA1ZWEgXHUwNWQ0XHUwNWQ4XHUwNWQ1
XHUwNWQ1XHUwNWQ3IFx1MDVkMFx1MDVlOFx1MDVkNVx1MDVkYSBcdTA1ZDFcdTA1ZDRcdTA1ZThc
dTA1ZDFcdTA1ZDQuIFx1MDVkZVx1MDVkNVx1MDVkM1x1MDVkMyBSU1NJIFx1MDVkNVx1MDVkMFx1
MDVkNVx1MDVkMVx1MDVkM1x1MDVkZiBcdTA1ZTJcdTA1ZDMgMTAwIFx1MDVkZVx1MDVkOFx1MDVl
OCBcdTA1ZGJcdTA1ZDNcdTA1ZDkgXHUwNWRjXHUwNWRlXHUwNWU2XHUwNWQ1XHUwNWQwIFx1MDVk
MFx1MDVkOVx1MDVlNFx1MDVkNCBcdTA1ZDZcdTA1ZDQgXHUwNWUwXHUwNWU5XHUwNWQxXHUwNWU4
IFx1MDVkNVx1MDVkZVx1MDVkNCBcdTA1ZDRcdTA1ZGVcdTA1ZThcdTA1ZDVcdTA1ZDVcdTA1ZDcu
IiwKICAgICAgIm1vZGUiOiAicmFkaW8iLAogICAgICAicmVjb3JkIjogdHJ1ZSwKICAgICAgInNl
dHRsZV9zIjogNSwKICAgICAgImdlYXIiOiBbCiAgICAgICAgIlx1MDVlMVx1MDVkNVx1MDVkY1x1
MDVkY1x1MDVlYSBMaVBvIFx1MDVlN1x1MDVkOFx1MDVlMFx1MDVkNCIsCiAgICAgICAgIlx1MDVl
MVx1MDVlOFx1MDVkOCBcdTA1ZGVcdTA1ZDNcdTA1ZDlcdTA1ZDNcdTA1ZDQgXHUwNWQwXHUwNWQ1
IFx1MDVlNlx1MDVlMlx1MDVkM1x1MDVkOVx1MDVkZCAoXHUwNWU2XHUwNWUyXHUwNWQzIFx1MjI0
OCAwLjc1IFx1MDVkZVx1MDVkOFx1MDVlOCkiLAogICAgICAgICJcdTA1ZDdcdTA1ZTZcdTA1ZDVc
dTA1ZDFcdTA1ZDQgXHUwNWQwXHUwNWQ1IFx1MDVkYlx1MDVkOVx1MDVlMVx1MDVkMCIKICAgICAg
XSwKICAgICAgInNldHVwIjogWwogICAgICAgICJ7bWljfSBcdTA1ZTJcdTA1ZGMgXHUwNWUxXHUw
NWQ1XHUwNWRjXHUwNWRjXHUwNWVhIExpUG8sIFx1MDVkMVx1MDVkN1x1MDVkNVx1MDVlNSBcdTA1
ZDFcdTA1ZTdcdTA1ZDUgXHUwNWU4XHUwNWQwXHUwNWQ5XHUwNWQ5XHUwNWQ0LiBcdTA1ZTJcdTA1
ZGQgXHUwNWQwXHUwNWUwXHUwNWQ4XHUwNWUwXHUwNWQ0IFx1MDVkNFx1MDVkOFx1MDVkNVx1MDVk
NVx1MDVkNyBcdTA1ZDBcdTA1ZThcdTA1ZDVcdTA1ZGEsIFx1MDVkZVx1MDVlMVx1MDVkM1x1MDVl
OFx1MDVkNVx1MDVkZiBcdTA1ZGNcdTA1ZDAgXHUwNWQ5XHUwNWUxXHUwNWU0XHUwNWQ5XHUwNWU3
LiB7ZG9uZ2xlfSBcdTA1ZDEtQkIgXHUwNWRjXHUwNWQwIFx1MDVkNlx1MDVkNi4iCiAgICAgIF0s
CiAgICAgICJwYXJhbXMiOiB7CiAgICAgICAgImxpbmsiOiAiZXNwbm93IiwKICAgICAgICAic3Jj
IjogInRvbmUiLAogICAgICAgICJyYXRlIjogMTYwMDAsCiAgICAgICAgImNvZGVjIjogImFkcGNt
IiwKICAgICAgICAiZnJhbWVfbXMiOiAyMCwKICAgICAgICAidHhwd3IiOiAyMCwKICAgICAgICAi
Y2giOiA2CiAgICAgIH0sCiAgICAgICJzd2VlcCI6IG51bGwsCiAgICAgICJtYW51YWxfc3dlZXAi
OiB7CiAgICAgICAgImZpZWxkIjogImRpc3RhbmNlX20iLAogICAgICAgICJ2YWx1ZXMiOiBbCiAg
ICAgICAgICA1LAogICAgICAgICAgMTAsCiAgICAgICAgICAyMCwKICAgICAgICAgIDQwLAogICAg
ICAgICAgNzAsCiAgICAgICAgICAxMDAKICAgICAgICBdCiAgICAgIH0sCiAgICAgICJzdGVwX3Mi
OiAyMCwKICAgICAgInNpZ25hbCI6ICJub25lIiwKICAgICAgIm1ldHJpY3MiOiBbCiAgICAgICAg
InJzc2lfYXZnIiwKICAgICAgICAicnNzaV9taW4iLAogICAgICAgICJsb3NzX3BjdCIsCiAgICAg
ICAgImRyb3BvdXRzIiwKICAgICAgICAiZHJvcG91dF9tYXhfbXMiLAogICAgICAgICJqaXR0ZXJf
bXMiCiAgICAgIF0sCiAgICAgICJtYW51YWwiOiBbCiAgICAgICAgImRpc3RhbmNlX20iLAogICAg
ICAgICJyYXRpbmciLAogICAgICAgICJub3RlcyIKICAgICAgXSwKICAgICAgInByZXAiOiBbCiAg
ICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWUwXHUwNWVhXHUwNWU3IFx1MDVkMFx1MDVl
YSBcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWQ0LVVTQiBcdTA1ZGUte21pY30uIiwKICAgICAgICAg
ICJ3YWl0IjogIm1pY191c2Jfb2ZmIgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRl
eHQiOiAiXHUwNWUwXHUwNWVhXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRc
dTA1ZTcgXHUwNWRlLXttaWN9IChcdTA1ZDBcdTA1ZGQgXHUwNWRlXHUwNWQ3XHUwNWQ1XHUwNWQx
XHUwNWU4KS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsK
ICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZTFcdTA1ZDVcdTA1ZGNc
dTA1ZGNcdTA1ZWEgTGlQbyBcdTA1ZDhcdTA1ZTJcdTA1ZDVcdTA1ZTBcdTA1ZDQgKFx1MDVkZVx1
MDVlMlx1MDVkYyAzLjggVikgXHUwNWRjLXttaWN9OiBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQg
XHUwNWRjLUJBVCssIFx1MDVlOVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZGMtQkFUXHUyMjEyLiIs
CiAgICAgICAgICAid2FpdCI6ICJtaWNfbGluayIKICAgICAgICB9LAogICAgICAgIHsKICAgICAg
ICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVkM1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZDBcdTA1ZTBc
dTA1ZDhcdTA1ZTBcdTA1ZDQgXHUwNWQ0XHUwNWQ3XHUwNWQ5XHUwNWU2XHUwNWQ1XHUwNWUwXHUw
NWQ5XHUwNWVhIFx1MDVkZVx1MDVkN1x1MDVkNVx1MDVkMVx1MDVlOFx1MDVlYSBcdTA1ZGMte21p
Y30gKFx1MDVkZVx1MDVkN1x1MDVkMVx1MDVlOCBVLkZMIFx1MDVkY1x1MDVkN1x1MDVkNVx1MDVl
NSBcdTA1ZTJcdTA1ZDMgXHUwNWQ0XHUwNWUxXHUwNWQ1XHUwNWUzKS4iLAogICAgICAgICAgIndh
aXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVk
NVx1MDVkM1x1MDVkMCBcdTA1ZTlcdTA1ZDJcdTA1ZGQgXHUwNWRjLXtkb25nbGV9IFx1MDVkZVx1
MDVkN1x1MDVkNVx1MDVkMVx1MDVlOFx1MDVlYSBcdTA1ZDBcdTA1ZTBcdTA1ZDhcdTA1ZTBcdTA1
ZDQgXHUwNWQ3XHUwNWQ5XHUwNWU2XHUwNWQ1XHUwNWUwXHUwNWQ5XHUwNWVhLCBcdTA1ZTJcdTA1
ZDVcdTA1ZGVcdTA1ZDNcdTA1ZWEgXHUwNWQwXHUwNWUwXHUwNWRiXHUwNWQ5XHUwNWVhLiBcdTA1
ZDRcdTA1ZDlcdTA1ZDAgXHUwNWUwXHUwNWU5XHUwNWQwXHUwNWU4XHUwNWVhIFx1MDVkZVx1MDVk
N1x1MDVkNVx1MDVkMVx1MDVlOFx1MDVlYSBcdTA1ZDFcdTA1ZGJcdTA1ZGMgXHUwNWQ0XHUwNWQx
XHUwNWQzXHUwNWQ5XHUwNWU3XHUwNWQ1XHUwNWVhLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0
IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWU5XHUwNWQ5XHUw
NWRkIFx1MDVkMFx1MDVlYSBCQiBcdTA1ZDFcdTA1ZGVcdTA1ZTdcdTA1ZDVcdTA1ZGQgXHUwNWU3
XHUwNWQxXHUwNWQ1XHUwNWUyIFx1MDVkMVx1MDVkN1x1MDVkNVx1MDVlNSAoXHUwNWQ3XHUwNWU2
XHUwNWU4LCBcdTA1ZDdcdTA1ZTBcdTA1ZDlcdTA1ZDQgXHUwNWQwXHUwNWQ1IFx1MDVlOVx1MDVk
MVx1MDVkOVx1MDVkYyBcdTA1ZDBcdTA1ZThcdTA1ZDVcdTA1ZGEpLCB7ZG9uZ2xlfSBcdTA1ZGVc
dTA1ZDdcdTA1ZDVcdTA1ZDFcdTA1ZTggXHUwNWQxXHUwNWQ1IFx1MDVkNVx1MDVkZVx1MDVkNVx1
MDVkMlx1MDVkMVx1MDVkNCAxIFx1MDVkZVx1MDVkOFx1MDVlOC4iLAogICAgICAgICAgIndhaXQi
OiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJlYWNoIjogWwogICAgICAgIHsKICAg
ICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVlMFx1MDVkNyBcdTA1ZDBcdTA1ZWEge21pY30ge3Zh
bHVlfSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWRlLXtkb25nbGV9LCBcdTA1ZDFcdTA1ZDJcdTA1
ZDVcdTA1ZDFcdTA1ZDQgMSBcdTA1ZGVcdTA1ZDhcdTA1ZTggKFx1MDVkYlx1MDVkOVx1MDVlMVx1
MDVkMCBcdTA1ZDBcdTA1ZDUgXHUwNWQ3XHUwNWU2XHUwNWQ1XHUwNWQxXHUwNWQ0KSwgXHUwNWQw
XHUwNWUwXHUwNWQ4XHUwNWUwXHUwNWQ0IFx1MDVkMFx1MDVlMFx1MDVkYlx1MDVkOVx1MDVlYS4g
XHUwNWRlXHUwNWUyXHUwNWRjIDIwIFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZGVcdTA1ZDVcdTA1
ZWFcdTA1ZTggXHUwNWRjXHUwNWRlXHUwNWQzXHUwNWQ1XHUwNWQzIFx1MDVkMVx1MDVlNlx1MDVl
Mlx1MDVkM1x1MDVkOVx1MDVkZC4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9
LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkNlx1MDVkNVx1MDVlOCBc
dTA1ZGMtQkIgXHUwNWQ1XHUwNWRjXHUwNWQ3XHUwNWU1IFwiXHUwNWQ0XHUwNWQxXHUwNWQwXCIu
IFx1MDVkMFx1MDVkN1x1MDVlOFx1MDVkOSBcdTA1ZDRcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDhc
dTA1ZDQgXHUwNWQ0XHUwNWQwXHUwNWQ2XHUwNWRmIFx1MDVkNVx1MDVlYVx1MDVkZiBcdTA1ZTZc
dTA1ZDlcdTA1ZDVcdTA1ZGYgMSBcdTA1ZTJcdTA1ZDMgNSBcdTA1ZGNcdTA1ZTRcdTA1ZDkgXHUw
NWQ0XHUwNWU3XHUwNWQ4XHUwNWQ5XHUwNWUyXHUwNWQ1XHUwNWVhLiBcdTA1ZDBcdTA1ZGQgXHUw
NWQwXHUwNWQ5XHUwNWRmIFx1MDVlN1x1MDVlOVx1MDVlOCBcdTA1ZDFcdTA1ZGJcdTA1ZGNcdTA1
ZGMgKFx1MDVkMFx1MDVkNVx1MDVkMVx1MDVkM1x1MDVkZiAxMDAlKSwgXHUwNWRjXHUwNWQ3XHUw
NWU1IFwiXHUwNWUyXHUwNWU2XHUwNWQ1XHUwNWU4IFx1MDVkMVx1MDVkM1x1MDVkOVx1MDVlN1x1
MDVkNFwiOiBcdTA1ZDRcdTA1ZDhcdTA1ZDVcdTA1ZDVcdTA1ZDcgXHUwNWQ0XHUwNWQ1XHUwNWQw
IFx1MDVkNFx1MDVlNlx1MDVlMlx1MDVkMyBcdTA1ZDRcdTA1ZTdcdTA1ZDVcdTA1ZDNcdTA1ZGQu
IiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfQogICAgICBdLAogICAgICAiZmlu
aXNoIjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVlMFx1MDVlYVx1MDVlNyBc
dTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWQ1XHUwNWRjXHUwNWRjXHUwNWQ0IFx1MDVkZS17
bWljfSBcdTA1ZDVcdTA1ZDRcdTA1ZDdcdTA1ZDZcdTA1ZTggXHUwNWQwXHUwNWVhIFx1MDVkNFx1
MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZGNcdTA1ZTRcdTA1ZDNcdTA1ZDlcdTA1ZGQgXHUwNWRjXHUw
NWU0XHUwNWUwXHUwNWQ5IFx1MDVkNFx1MDVkMVx1MDVkM1x1MDVkOVx1MDVlN1x1MDVkNCBcdTA1
ZDRcdTA1ZDFcdTA1ZDBcdTA1ZDQuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAg
fQogICAgICBdCiAgICB9LAogICAgewogICAgICAiaWQiOiAiYTAyLXJhbmdlLXVkcCIsCiAgICAg
ICJzdGFnZSI6IDUsCiAgICAgICJ0aXRsZSI6ICJcdTA1ZDhcdTA1ZDVcdTA1ZDVcdTA1ZDcgXHUw
NWU3XHUwNWQ1IFx1MDVlOFx1MDVkMFx1MDVkOVx1MDVkOVx1MDVkNDogV2lGaSBVRFAiLAogICAg
ICAid2h5IjogIlx1MDVkOVx1MDVlMlx1MDVkMyBcdTA1ZDRcdTA1ZGVcdTA1ZDVcdTA1ZTZcdTA1
ZTggMTAgXHUwNWUyXHUwNWQzIDE1IFx1MDVkZVx1MDVkOFx1MDVlOCwgXHUwNWQwXHUwNWQxXHUw
NWRjIFx1MDVlMlx1MDVkZCBcdTA1ZDBcdTA1ZTBcdTA1ZDhcdTA1ZTBcdTA1ZDQgXHUwNWQ3XHUw
NWQ5XHUwNWU2XHUwNWQ1XHUwNWUwXHUwNWQ5XHUwNWVhIFx1MDVkNFx1MDVkOFx1MDVkNVx1MDVk
NVx1MDVkNyBcdTA1ZDBcdTA1ZThcdTA1ZDVcdTA1ZGEgXHUwNWQxXHUwNWQ0XHUwNWU4XHUwNWQx
XHUwNWQ0LiBcdTA1ZGVcdTA1ZDVcdTA1ZDNcdTA1ZDMgUlNTSSBcdTA1ZDVcdTA1ZDBcdTA1ZDVc
dTA1ZDFcdTA1ZDNcdTA1ZGYgXHUwNWUyXHUwNWQzIDEwMCBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUw
NWRiXHUwNWQzXHUwNWQ5IFx1MDVkY1x1MDVkZVx1MDVlNlx1MDVkNVx1MDVkMCBcdTA1ZDBcdTA1
ZDlcdTA1ZTRcdTA1ZDQgXHUwNWQ2XHUwNWQ0IFx1MDVlMFx1MDVlOVx1MDVkMVx1MDVlOCBcdTA1
ZDVcdTA1ZGVcdTA1ZDQgXHUwNWQ0XHUwNWRlXHUwNWU4XHUwNWQ1XHUwNWQ1XHUwNWQ3LiIsCiAg
ICAgICJtb2RlIjogInJhZGlvIiwKICAgICAgInJlY29yZCI6IHRydWUsCiAgICAgICJzZXR0bGVf
cyI6IDUsCiAgICAgICJnZWFyIjogWwogICAgICAgICJcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNc
dTA1ZWEgTGlQbyBcdTA1ZTdcdTA1ZDhcdTA1ZTBcdTA1ZDQiLAogICAgICAgICJcdTA1ZTFcdTA1
ZThcdTA1ZDggXHUwNWRlXHUwNWQzXHUwNWQ5XHUwNWQzXHUwNWQ0IFx1MDVkMFx1MDVkNSBcdTA1
ZTZcdTA1ZTJcdTA1ZDNcdTA1ZDlcdTA1ZGQgKFx1MDVlNlx1MDVlMlx1MDVkMyBcdTIyNDggMC43
NSBcdTA1ZGVcdTA1ZDhcdTA1ZTgpIiwKICAgICAgICAiXHUwNWQ3XHUwNWU2XHUwNWQ1XHUwNWQx
XHUwNWQ0IFx1MDVkMFx1MDVkNSBcdTA1ZGJcdTA1ZDlcdTA1ZTFcdTA1ZDAiCiAgICAgIF0sCiAg
ICAgICJzZXR1cCI6IFsKICAgICAgICAie21pY30gXHUwNWUyXHUwNWRjIFx1MDVlMVx1MDVkNVx1
MDVkY1x1MDVkY1x1MDVlYSBMaVBvLCBcdTA1ZDFcdTA1ZDdcdTA1ZDVcdTA1ZTUgXHUwNWQxXHUw
NWU3XHUwNWQ1IFx1MDVlOFx1MDVkMFx1MDVkOVx1MDVkOVx1MDVkNC4gXHUwNWUyXHUwNWRkIFx1
MDVkMFx1MDVlMFx1MDVkOFx1MDVlMFx1MDVkNCBcdTA1ZDRcdTA1ZDhcdTA1ZDVcdTA1ZDVcdTA1
ZDcgXHUwNWQwXHUwNWU4XHUwNWQ1XHUwNWRhLCBcdTA1ZGVcdTA1ZTFcdTA1ZDNcdTA1ZThcdTA1
ZDVcdTA1ZGYgXHUwNWRjXHUwNWQwIFx1MDVkOVx1MDVlMVx1MDVlNFx1MDVkOVx1MDVlNy4ge2Rv
bmdsZX0gXHUwNWQxLUJCIFx1MDVkY1x1MDVkMCBcdTA1ZDZcdTA1ZDYuIgogICAgICBdLAogICAg
ICAicGFyYW1zIjogewogICAgICAgICJsaW5rIjogInVkcCIsCiAgICAgICAgInNyYyI6ICJ0b25l
IiwKICAgICAgICAicmF0ZSI6IDE2MDAwLAogICAgICAgICJjb2RlYyI6ICJhZHBjbSIsCiAgICAg
ICAgImZyYW1lX21zIjogMjAsCiAgICAgICAgInR4cHdyIjogMjAsCiAgICAgICAgImNoIjogNiwK
ICAgICAgICAid2lmaV9wcyI6ICJub25lIgogICAgICB9LAogICAgICAic3dlZXAiOiBudWxsLAog
ICAgICAibWFudWFsX3N3ZWVwIjogewogICAgICAgICJmaWVsZCI6ICJkaXN0YW5jZV9tIiwKICAg
ICAgICAidmFsdWVzIjogWwogICAgICAgICAgNSwKICAgICAgICAgIDEwLAogICAgICAgICAgMjAs
CiAgICAgICAgICA0MCwKICAgICAgICAgIDcwLAogICAgICAgICAgMTAwCiAgICAgICAgXQogICAg
ICB9LAogICAgICAic3RlcF9zIjogMjAsCiAgICAgICJzaWduYWwiOiAibm9uZSIsCiAgICAgICJt
ZXRyaWNzIjogWwogICAgICAgICJyc3NpX2F2ZyIsCiAgICAgICAgInJzc2lfbWluIiwKICAgICAg
ICAibG9zc19wY3QiLAogICAgICAgICJkcm9wb3V0cyIsCiAgICAgICAgImRyb3BvdXRfbWF4X21z
IiwKICAgICAgICAiaml0dGVyX21zIiwKICAgICAgICAicnR0X21zIgogICAgICBdLAogICAgICAi
bWFudWFsIjogWwogICAgICAgICJkaXN0YW5jZV9tIiwKICAgICAgICAicmF0aW5nIiwKICAgICAg
ICAibm90ZXMiCiAgICAgIF0sCiAgICAgICJwcmVwIjogWwogICAgICAgIHsKICAgICAgICAgICJ0
ZXh0IjogIlx1MDVlMFx1MDVlYVx1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWRiXHUwNWQxXHUwNWRj
IFx1MDVkNC1VU0IgXHUwNWRlLXttaWN9LiIsCiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29m
ZiIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVlMFx1MDVlYVx1
MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVkZS17bWljfSAo
XHUwNWQwXHUwNWRkIFx1MDVkZVx1MDVkN1x1MDVkNVx1MDVkMVx1MDVlOCkuIiwKICAgICAgICAg
ICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJc
dTA1ZDdcdTA1ZDFcdTA1ZTggXHUwNWUxXHUwNWQ1XHUwNWRjXHUwNWRjXHUwNWVhIExpUG8gXHUw
NWQ4XHUwNWUyXHUwNWQ1XHUwNWUwXHUwNWQ0IChcdTA1ZGVcdTA1ZTJcdTA1ZGMgMy44IFYpIFx1
MDVkYy17bWljfTogXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVkYy1CQVQrLCBcdTA1ZTlc
dTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWRjLUJBVFx1MjIxMi4iLAogICAgICAgICAgIndhaXQiOiAi
bWljX2xpbmsiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDVc
dTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWQwXHUwNWUwXHUwNWQ4XHUwNWUwXHUwNWQ0IFx1
MDVkNFx1MDVkN1x1MDVkOVx1MDVlNlx1MDVkNVx1MDVlMFx1MDVkOVx1MDVlYSBcdTA1ZGVcdTA1
ZDdcdTA1ZDVcdTA1ZDFcdTA1ZThcdTA1ZWEgXHUwNWRjLXttaWN9IChcdTA1ZGVcdTA1ZDdcdTA1
ZDFcdTA1ZTggVS5GTCBcdTA1ZGNcdTA1ZDdcdTA1ZDVcdTA1ZTUgXHUwNWUyXHUwNWQzIFx1MDVk
NFx1MDVlMVx1MDVkNVx1MDVlMykuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAg
fSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5
XHUwNWQyXHUwNWRkIFx1MDVkYy17ZG9uZ2xlfSBcdTA1ZGVcdTA1ZDdcdTA1ZDVcdTA1ZDFcdTA1
ZThcdTA1ZWEgXHUwNWQwXHUwNWUwXHUwNWQ4XHUwNWUwXHUwNWQ0IFx1MDVkN1x1MDVkOVx1MDVl
Nlx1MDVkNVx1MDVlMFx1MDVkOVx1MDVlYSwgXHUwNWUyXHUwNWQ1XHUwNWRlXHUwNWQzXHUwNWVh
IFx1MDVkMFx1MDVlMFx1MDVkYlx1MDVkOVx1MDVlYS4gXHUwNWQ0XHUwNWQ5XHUwNWQwIFx1MDVl
MFx1MDVlOVx1MDVkMFx1MDVlOFx1MDVlYSBcdTA1ZGVcdTA1ZDdcdTA1ZDVcdTA1ZDFcdTA1ZThc
dTA1ZWEgXHUwNWQxXHUwNWRiXHUwNWRjIFx1MDVkNFx1MDVkMVx1MDVkM1x1MDVkOVx1MDVlN1x1
MDVkNVx1MDVlYS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAg
IHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVlOVx1MDVkOVx1MDVkZCBcdTA1ZDBcdTA1ZWEgQkIg
XHUwNWQxXHUwNWRlXHUwNWU3XHUwNWQ1XHUwNWRkIFx1MDVlN1x1MDVkMVx1MDVkNVx1MDVlMiBc
dTA1ZDFcdTA1ZDdcdTA1ZDVcdTA1ZTUgKFx1MDVkN1x1MDVlNlx1MDVlOCwgXHUwNWQ3XHUwNWUw
XHUwNWQ5XHUwNWQ0IFx1MDVkMFx1MDVkNSBcdTA1ZTlcdTA1ZDFcdTA1ZDlcdTA1ZGMgXHUwNWQw
XHUwNWU4XHUwNWQ1XHUwNWRhKSwge2RvbmdsZX0gXHUwNWRlXHUwNWQ3XHUwNWQ1XHUwNWQxXHUw
NWU4IFx1MDVkMVx1MDVkNSBcdTA1ZDVcdTA1ZGVcdTA1ZDVcdTA1ZDJcdTA1ZDFcdTA1ZDQgMSBc
dTA1ZGVcdTA1ZDhcdTA1ZTguIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfQog
ICAgICBdLAogICAgICAiZWFjaCI6IFsKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1
ZDRcdTA1ZTBcdTA1ZDcgXHUwNWQwXHUwNWVhIHttaWN9IHt2YWx1ZX0gXHUwNWRlXHUwNWQ4XHUw
NWU4IFx1MDVkZS17ZG9uZ2xlfSwgXHUwNWQxXHUwNWQyXHUwNWQ1XHUwNWQxXHUwNWQ0IDEgXHUw
NWRlXHUwNWQ4XHUwNWU4IChcdTA1ZGJcdTA1ZDlcdTA1ZTFcdTA1ZDAgXHUwNWQwXHUwNWQ1IFx1
MDVkN1x1MDVlNlx1MDVkNVx1MDVkMVx1MDVkNCksIFx1MDVkMFx1MDVlMFx1MDVkOFx1MDVlMFx1
MDVkNCBcdTA1ZDBcdTA1ZTBcdTA1ZGJcdTA1ZDlcdTA1ZWEuIFx1MDVkZVx1MDVlMlx1MDVkYyAy
MCBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWRlXHUwNWQ1XHUwNWVhXHUwNWU4IFx1MDVkY1x1MDVk
ZVx1MDVkM1x1MDVkNVx1MDVkMyBcdTA1ZDFcdTA1ZTZcdTA1ZTJcdTA1ZDNcdTA1ZDlcdTA1ZGQu
IiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAg
ICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDZcdTA1ZDVcdTA1ZTggXHUwNWRjLUJCIFx1MDVkNVx1MDVk
Y1x1MDVkN1x1MDVlNSBcIlx1MDVkNFx1MDVkMVx1MDVkMFwiLiBcdTA1ZDBcdTA1ZDdcdTA1ZThc
dTA1ZDkgXHUwNWQ0XHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQ4XHUwNWQ0IFx1MDVkNFx1MDVkMFx1
MDVkNlx1MDVkZiBcdTA1ZDVcdTA1ZWFcdTA1ZGYgXHUwNWU2XHUwNWQ5XHUwNWQ1XHUwNWRmIDEg
XHUwNWUyXHUwNWQzIDUgXHUwNWRjXHUwNWU0XHUwNWQ5IFx1MDVkNFx1MDVlN1x1MDVkOFx1MDVk
OVx1MDVlMlx1MDVkNVx1MDVlYS4gXHUwNWQwXHUwNWRkIFx1MDVkMFx1MDVkOVx1MDVkZiBcdTA1
ZTdcdTA1ZTlcdTA1ZTggXHUwNWQxXHUwNWRiXHUwNWRjXHUwNWRjIChcdTA1ZDBcdTA1ZDVcdTA1
ZDFcdTA1ZDNcdTA1ZGYgMTAwJSksIFx1MDVkY1x1MDVkN1x1MDVlNSBcIlx1MDVlMlx1MDVlNlx1
MDVkNVx1MDVlOCBcdTA1ZDFcdTA1ZDNcdTA1ZDlcdTA1ZTdcdTA1ZDRcIjogXHUwNWQ0XHUwNWQ4
XHUwNWQ1XHUwNWQ1XHUwNWQ3IFx1MDVkNFx1MDVkNVx1MDVkMCBcdTA1ZDRcdTA1ZTZcdTA1ZTJc
dTA1ZDMgXHUwNWQ0XHUwNWU3XHUwNWQ1XHUwNWQzXHUwNWRkLiIsCiAgICAgICAgICAid2FpdCI6
ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImZpbmlzaCI6IFsKICAgICAgICB7CiAg
ICAgICAgICAidGV4dCI6ICJcdTA1ZTBcdTA1ZWFcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkNFx1
MDVlMVx1MDVkNVx1MDVkY1x1MDVkY1x1MDVkNCBcdTA1ZGUte21pY30gXHUwNWQ1XHUwNWQ0XHUw
NWQ3XHUwNWQ2XHUwNWU4IFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUw
NWRjXHUwNWU0XHUwNWQzXHUwNWQ5XHUwNWRkIFx1MDVkY1x1MDVlNFx1MDVlMFx1MDVkOSBcdTA1
ZDRcdTA1ZDFcdTA1ZDNcdTA1ZDlcdTA1ZTdcdTA1ZDQgXHUwNWQ0XHUwNWQxXHUwNWQwXHUwNWQ0
LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXQogICAgfSwKICAg
IHsKICAgICAgImlkIjogImEwMy1yYW5nZS1ibGUiLAogICAgICAic3RhZ2UiOiA1LAogICAgICAi
dGl0bGUiOiAiXHUwNWQ4XHUwNWQ1XHUwNWQ1XHUwNWQ3IFx1MDVlN1x1MDVkNSBcdTA1ZThcdTA1
ZDBcdTA1ZDlcdTA1ZDlcdTA1ZDQ6IEJMRSAyTSIsCiAgICAgICJ3aHkiOiAiXHUwNWQ5XHUwNWUy
XHUwNWQzIFx1MDVkNFx1MDVkZVx1MDVkNVx1MDVlNlx1MDVlOCAxMCBcdTA1ZTJcdTA1ZDMgMTUg
XHUwNWRlXHUwNWQ4XHUwNWU4LCBcdTA1ZDBcdTA1ZDFcdTA1ZGMgXHUwNWUyXHUwNWRkIFx1MDVk
MFx1MDVlMFx1MDVkOFx1MDVlMFx1MDVkNCBcdTA1ZDdcdTA1ZDlcdTA1ZTZcdTA1ZDVcdTA1ZTBc
dTA1ZDlcdTA1ZWEgXHUwNWQ0XHUwNWQ4XHUwNWQ1XHUwNWQ1XHUwNWQ3IFx1MDVkMFx1MDVlOFx1
MDVkNVx1MDVkYSBcdTA1ZDFcdTA1ZDRcdTA1ZThcdTA1ZDFcdTA1ZDQuIFx1MDVkZVx1MDVkNVx1
MDVkM1x1MDVkMyBSU1NJIFx1MDVkNVx1MDVkMFx1MDVkNVx1MDVkMVx1MDVkM1x1MDVkZiBcdTA1
ZTJcdTA1ZDMgMTAwIFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZGJcdTA1ZDNcdTA1ZDkgXHUwNWRj
XHUwNWRlXHUwNWU2XHUwNWQ1XHUwNWQwIFx1MDVkMFx1MDVkOVx1MDVlNFx1MDVkNCBcdTA1ZDZc
dTA1ZDQgXHUwNWUwXHUwNWU5XHUwNWQxXHUwNWU4IFx1MDVkNVx1MDVkZVx1MDVkNCBcdTA1ZDRc
dTA1ZGVcdTA1ZThcdTA1ZDVcdTA1ZDVcdTA1ZDcuIiwKICAgICAgIm1vZGUiOiAicmFkaW8iLAog
ICAgICAicmVjb3JkIjogdHJ1ZSwKICAgICAgInNldHRsZV9zIjogNSwKICAgICAgImdlYXIiOiBb
CiAgICAgICAgIlx1MDVlMVx1MDVkNVx1MDVkY1x1MDVkY1x1MDVlYSBMaVBvIFx1MDVlN1x1MDVk
OFx1MDVlMFx1MDVkNCIsCiAgICAgICAgIlx1MDVlMVx1MDVlOFx1MDVkOCBcdTA1ZGVcdTA1ZDNc
dTA1ZDlcdTA1ZDNcdTA1ZDQgXHUwNWQwXHUwNWQ1IFx1MDVlNlx1MDVlMlx1MDVkM1x1MDVkOVx1
MDVkZCAoXHUwNWU2XHUwNWUyXHUwNWQzIFx1MjI0OCAwLjc1IFx1MDVkZVx1MDVkOFx1MDVlOCki
LAogICAgICAgICJcdTA1ZDdcdTA1ZTZcdTA1ZDVcdTA1ZDFcdTA1ZDQgXHUwNWQwXHUwNWQ1IFx1
MDVkYlx1MDVkOVx1MDVlMVx1MDVkMCIKICAgICAgXSwKICAgICAgInNldHVwIjogWwogICAgICAg
ICJ7bWljfSBcdTA1ZTJcdTA1ZGMgXHUwNWUxXHUwNWQ1XHUwNWRjXHUwNWRjXHUwNWVhIExpUG8s
IFx1MDVkMVx1MDVkN1x1MDVkNVx1MDVlNSBcdTA1ZDFcdTA1ZTdcdTA1ZDUgXHUwNWU4XHUwNWQw
XHUwNWQ5XHUwNWQ5XHUwNWQ0LiBcdTA1ZTJcdTA1ZGQgXHUwNWQwXHUwNWUwXHUwNWQ4XHUwNWUw
XHUwNWQ0IFx1MDVkNFx1MDVkOFx1MDVkNVx1MDVkNVx1MDVkNyBcdTA1ZDBcdTA1ZThcdTA1ZDVc
dTA1ZGEsIFx1MDVkZVx1MDVlMVx1MDVkM1x1MDVlOFx1MDVkNVx1MDVkZiBcdTA1ZGNcdTA1ZDAg
XHUwNWQ5XHUwNWUxXHUwNWU0XHUwNWQ5XHUwNWU3LiB7ZG9uZ2xlfSBcdTA1ZDEtQkIgXHUwNWRj
XHUwNWQwIFx1MDVkNlx1MDVkNi4iCiAgICAgIF0sCiAgICAgICJwYXJhbXMiOiB7CiAgICAgICAg
ImxpbmsiOiAiYmxlIiwKICAgICAgICAic3JjIjogInRvbmUiLAogICAgICAgICJyYXRlIjogMTYw
MDAsCiAgICAgICAgImNvZGVjIjogImFkcGNtIiwKICAgICAgICAiZnJhbWVfbXMiOiAyMCwKICAg
ICAgICAidHhwd3IiOiAyMCwKICAgICAgICAiYmxlX3BoeSI6ICIybSIKICAgICAgfSwKICAgICAg
InN3ZWVwIjogbnVsbCwKICAgICAgIm1hbnVhbF9zd2VlcCI6IHsKICAgICAgICAiZmllbGQiOiAi
ZGlzdGFuY2VfbSIsCiAgICAgICAgInZhbHVlcyI6IFsKICAgICAgICAgIDUsCiAgICAgICAgICAx
MCwKICAgICAgICAgIDIwLAogICAgICAgICAgNDAsCiAgICAgICAgICA3MCwKICAgICAgICAgIDEw
MAogICAgICAgIF0KICAgICAgfSwKICAgICAgInN0ZXBfcyI6IDIwLAogICAgICAic2lnbmFsIjog
Im5vbmUiLAogICAgICAibWV0cmljcyI6IFsKICAgICAgICAicnNzaV9hdmciLAogICAgICAgICJy
c3NpX21pbiIsCiAgICAgICAgImxvc3NfcGN0IiwKICAgICAgICAiZHJvcG91dHMiLAogICAgICAg
ICJkcm9wb3V0X21heF9tcyIsCiAgICAgICAgImppdHRlcl9tcyIKICAgICAgXSwKICAgICAgIm1h
bnVhbCI6IFsKICAgICAgICAiZGlzdGFuY2VfbSIsCiAgICAgICAgInJhdGluZyIsCiAgICAgICAg
Im5vdGVzIgogICAgICBdLAogICAgICAicHJlcCI6IFsKICAgICAgICB7CiAgICAgICAgICAidGV4
dCI6ICJcdTA1ZTBcdTA1ZWFcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkYlx1MDVkMVx1MDVkYyBc
dTA1ZDQtVVNCIFx1MDVkZS17bWljfS4iLAogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vZmYi
CiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZTBcdTA1ZWFcdTA1
ZTcgXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZGUte21pY30gKFx1
MDVkMFx1MDVkZCBcdTA1ZGVcdTA1ZDdcdTA1ZDVcdTA1ZDFcdTA1ZTgpLiIsCiAgICAgICAgICAi
d2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUw
NWQ3XHUwNWQxXHUwNWU4IFx1MDVlMVx1MDVkNVx1MDVkY1x1MDVkY1x1MDVlYSBMaVBvIFx1MDVk
OFx1MDVlMlx1MDVkNVx1MDVlMFx1MDVkNCAoXHUwNWRlXHUwNWUyXHUwNWRjIDMuOCBWKSBcdTA1
ZGMte21pY306IFx1MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZGMtQkFUKywgXHUwNWU5XHUw
NWQ3XHUwNWQ1XHUwNWU4IFx1MDVkYy1CQVRcdTIyMTIuIiwKICAgICAgICAgICJ3YWl0IjogIm1p
Y19saW5rIgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ1XHUw
NWQzXHUwNWQwIFx1MDVlOVx1MDVkNFx1MDVkMFx1MDVlMFx1MDVkOFx1MDVlMFx1MDVkNCBcdTA1
ZDRcdTA1ZDdcdTA1ZDlcdTA1ZTZcdTA1ZDVcdTA1ZTBcdTA1ZDlcdTA1ZWEgXHUwNWRlXHUwNWQ3
XHUwNWQ1XHUwNWQxXHUwNWU4XHUwNWVhIFx1MDVkYy17bWljfSAoXHUwNWRlXHUwNWQ3XHUwNWQx
XHUwNWU4IFUuRkwgXHUwNWRjXHUwNWQ3XHUwNWQ1XHUwNWU1IFx1MDVlMlx1MDVkMyBcdTA1ZDRc
dTA1ZTFcdTA1ZDVcdTA1ZTMpLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0s
CiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ1XHUwNWQzXHUwNWQwIFx1MDVlOVx1
MDVkMlx1MDVkZCBcdTA1ZGMte2RvbmdsZX0gXHUwNWRlXHUwNWQ3XHUwNWQ1XHUwNWQxXHUwNWU4
XHUwNWVhIFx1MDVkMFx1MDVlMFx1MDVkOFx1MDVlMFx1MDVkNCBcdTA1ZDdcdTA1ZDlcdTA1ZTZc
dTA1ZDVcdTA1ZTBcdTA1ZDlcdTA1ZWEsIFx1MDVlMlx1MDVkNVx1MDVkZVx1MDVkM1x1MDVlYSBc
dTA1ZDBcdTA1ZTBcdTA1ZGJcdTA1ZDlcdTA1ZWEuIFx1MDVkNFx1MDVkOVx1MDVkMCBcdTA1ZTBc
dTA1ZTlcdTA1ZDBcdTA1ZThcdTA1ZWEgXHUwNWRlXHUwNWQ3XHUwNWQ1XHUwNWQxXHUwNWU4XHUw
NWVhIFx1MDVkMVx1MDVkYlx1MDVkYyBcdTA1ZDRcdTA1ZDFcdTA1ZDNcdTA1ZDlcdTA1ZTdcdTA1
ZDVcdTA1ZWEuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7
CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZTlcdTA1ZDlcdTA1ZGQgXHUwNWQwXHUwNWVhIEJCIFx1
MDVkMVx1MDVkZVx1MDVlN1x1MDVkNVx1MDVkZCBcdTA1ZTdcdTA1ZDFcdTA1ZDVcdTA1ZTIgXHUw
NWQxXHUwNWQ3XHUwNWQ1XHUwNWU1IChcdTA1ZDdcdTA1ZTZcdTA1ZTgsIFx1MDVkN1x1MDVlMFx1
MDVkOVx1MDVkNCBcdTA1ZDBcdTA1ZDUgXHUwNWU5XHUwNWQxXHUwNWQ5XHUwNWRjIFx1MDVkMFx1
MDVlOFx1MDVkNVx1MDVkYSksIHtkb25nbGV9IFx1MDVkZVx1MDVkN1x1MDVkNVx1MDVkMVx1MDVl
OCBcdTA1ZDFcdTA1ZDUgXHUwNWQ1XHUwNWRlXHUwNWQ1XHUwNWQyXHUwNWQxXHUwNWQ0IDEgXHUw
NWRlXHUwNWQ4XHUwNWU4LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAg
ICAgXSwKICAgICAgImVhY2giOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0
XHUwNWUwXHUwNWQ3IFx1MDVkMFx1MDVlYSB7bWljfSB7dmFsdWV9IFx1MDVkZVx1MDVkOFx1MDVl
OCBcdTA1ZGUte2RvbmdsZX0sIFx1MDVkMVx1MDVkMlx1MDVkNVx1MDVkMVx1MDVkNCAxIFx1MDVk
ZVx1MDVkOFx1MDVlOCAoXHUwNWRiXHUwNWQ5XHUwNWUxXHUwNWQwIFx1MDVkMFx1MDVkNSBcdTA1
ZDdcdTA1ZTZcdTA1ZDVcdTA1ZDFcdTA1ZDQpLCBcdTA1ZDBcdTA1ZTBcdTA1ZDhcdTA1ZTBcdTA1
ZDQgXHUwNWQwXHUwNWUwXHUwNWRiXHUwNWQ5XHUwNWVhLiBcdTA1ZGVcdTA1ZTJcdTA1ZGMgMjAg
XHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkZVx1MDVkNVx1MDVlYVx1MDVlOCBcdTA1ZGNcdTA1ZGVc
dTA1ZDNcdTA1ZDVcdTA1ZDMgXHUwNWQxXHUwNWU2XHUwNWUyXHUwNWQzXHUwNWQ5XHUwNWRkLiIs
CiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAg
InRleHQiOiAiXHUwNWQ3XHUwNWQ2XHUwNWQ1XHUwNWU4IFx1MDVkYy1CQiBcdTA1ZDVcdTA1ZGNc
dTA1ZDdcdTA1ZTUgXCJcdTA1ZDRcdTA1ZDFcdTA1ZDBcIi4gXHUwNWQwXHUwNWQ3XHUwNWU4XHUw
NWQ5IFx1MDVkNFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkOFx1MDVkNCBcdTA1ZDRcdTA1ZDBcdTA1
ZDZcdTA1ZGYgXHUwNWQ1XHUwNWVhXHUwNWRmIFx1MDVlNlx1MDVkOVx1MDVkNVx1MDVkZiAxIFx1
MDVlMlx1MDVkMyA1IFx1MDVkY1x1MDVlNFx1MDVkOSBcdTA1ZDRcdTA1ZTdcdTA1ZDhcdTA1ZDlc
dTA1ZTJcdTA1ZDVcdTA1ZWEuIFx1MDVkMFx1MDVkZCBcdTA1ZDBcdTA1ZDlcdTA1ZGYgXHUwNWU3
XHUwNWU5XHUwNWU4IFx1MDVkMVx1MDVkYlx1MDVkY1x1MDVkYyAoXHUwNWQwXHUwNWQ1XHUwNWQx
XHUwNWQzXHUwNWRmIDEwMCUpLCBcdTA1ZGNcdTA1ZDdcdTA1ZTUgXCJcdTA1ZTJcdTA1ZTZcdTA1
ZDVcdTA1ZTggXHUwNWQxXHUwNWQzXHUwNWQ5XHUwNWU3XHUwNWQ0XCI6IFx1MDVkNFx1MDVkOFx1
MDVkNVx1MDVkNVx1MDVkNyBcdTA1ZDRcdTA1ZDVcdTA1ZDAgXHUwNWQ0XHUwNWU2XHUwNWUyXHUw
NWQzIFx1MDVkNFx1MDVlN1x1MDVkNVx1MDVkM1x1MDVkZC4iLAogICAgICAgICAgIndhaXQiOiAi
bmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJmaW5pc2giOiBbCiAgICAgICAgewogICAg
ICAgICAgInRleHQiOiAiXHUwNWUwXHUwNWVhXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1
ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZDQgXHUwNWRlLXttaWN9IFx1MDVkNVx1MDVkNFx1MDVk
N1x1MDVkNlx1MDVlOCBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVk
Y1x1MDVlNFx1MDVkM1x1MDVkOVx1MDVkZCBcdTA1ZGNcdTA1ZTRcdTA1ZTBcdTA1ZDkgXHUwNWQ0
XHUwNWQxXHUwNWQzXHUwNWQ5XHUwNWU3XHUwNWQ0IFx1MDVkNFx1MDVkMVx1MDVkMFx1MDVkNC4i
LAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0KICAgIH0sCiAgICB7
CiAgICAgICJpZCI6ICJhMDQtdHhwd3ItMTBtIiwKICAgICAgInN0YWdlIjogNSwKICAgICAgInRp
dGxlIjogIlx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZTlcdTA1ZDlcdTA1ZDNcdTA1ZDVc
dTA1ZTggXHUwNWQxLTEwIFx1MDVkZVx1MDVkOFx1MDVlOCIsCiAgICAgICJ3aHkiOiAiXHUwNWQ0
XHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVkNFx1MDVlMFx1MDVkZVx1MDVkNVx1MDVkYSBc
dTA1ZDFcdTA1ZDlcdTA1ZDVcdTA1ZWFcdTA1ZTggXHUwNWU5XHUwNWUyXHUwNWQ1XHUwNWQzIFx1
MDVkZVx1MDVkN1x1MDVkNlx1MDVkOVx1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWU3XHUw
NWQ5XHUwNWU5XHUwNWQ1XHUwNWU4IFx1MDVkMS0xMCBcdTA1ZGVcdTA1ZDhcdTA1ZTguIFx1MDVk
Nlx1MDVkNCBcdTA1ZDRcdTA1ZDdcdTA1ZDlcdTA1ZTFcdTA1ZGJcdTA1ZDVcdTA1ZGYgXHUwNWQx
XHUwNWQ2XHUwNWU4XHUwNWRkIFx1MDVkMVx1MDVkY1x1MDVkOSBcdTA1ZGNcdTA1ZDBcdTA1ZDFc
dTA1ZDMgXHUwNWQwXHUwNWQ1XHUwNWQzXHUwNWQ5XHUwNWQ1LiIsCiAgICAgICJtb2RlIjogInJh
ZGlvIiwKICAgICAgInJlY29yZCI6IHRydWUsCiAgICAgICJzZXR0bGVfcyI6IDE1LAogICAgICAi
Z2VhciI6IFsKICAgICAgICAiXHUwNWUxXHUwNWQ1XHUwNWRjXHUwNWRjXHUwNWVhIExpUG8gXHUw
NWU3XHUwNWQ4XHUwNWUwXHUwNWQ0IiwKICAgICAgICAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4
XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgKFx1MDVkNlx1MDVlOFx1MDVkZCkiLAogICAgICAg
ICJcdTA1ZTFcdTA1ZThcdTA1ZDggXHUwNWRlXHUwNWQzXHUwNWQ5XHUwNWQzXHUwNWQ0IgogICAg
ICBdLAogICAgICAic2V0dXAiOiBbCiAgICAgICAgInttaWN9IFx1MDVlMlx1MDVkYyBMaVBvIFx1
MDVkM1x1MDVlOFx1MDVkYSBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1
ZDhcdTA1ZTggQSwgMTAgXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkZS17ZG9uZ2xlfS4iCiAgICAg
IF0sCiAgICAgICJwYXJhbXMiOiB7CiAgICAgICAgImxpbmsiOiAiZXNwbm93IiwKICAgICAgICAi
c3JjIjogInRvbmUiLAogICAgICAgICJyYXRlIjogMTYwMDAsCiAgICAgICAgImNvZGVjIjogImFk
cGNtIiwKICAgICAgICAiZnJhbWVfbXMiOiAyMCwKICAgICAgICAiY2giOiA2CiAgICAgIH0sCiAg
ICAgICJzd2VlcCI6IHsKICAgICAgICAia2V5IjogInR4cHdyIiwKICAgICAgICAidmFsdWVzIjog
WwogICAgICAgICAgMjAsCiAgICAgICAgICAxNywKICAgICAgICAgIDE0LAogICAgICAgICAgMTEs
CiAgICAgICAgICA4LAogICAgICAgICAgNSwKICAgICAgICAgIDIKICAgICAgICBdCiAgICAgIH0s
CiAgICAgICJzdGVwX3MiOiAyMCwKICAgICAgInNpZ25hbCI6ICJub25lIiwKICAgICAgIm1ldHJp
Y3MiOiBbCiAgICAgICAgInJzc2lfYXZnIiwKICAgICAgICAicnNzaV9taW4iLAogICAgICAgICJs
b3NzX3BjdCIsCiAgICAgICAgImRyb3BvdXRzIiwKICAgICAgICAiaml0dGVyX21zIgogICAgICBd
LAogICAgICAibWFudWFsIjogWwogICAgICAgICJtQV9hdmciLAogICAgICAgICJub3RlcyIKICAg
ICAgXSwKICAgICAgInByZXAiOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWUw
XHUwNWVhXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWQ0LVVTQiBc
dTA1ZDVcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVkZS17bWljfS4i
LAogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vZmYiCiAgICAgICAgfSwKICAgICAgICB7CiAg
ICAgICAgICAidGV4dCI6ICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1
ZDhcdTA1ZTggQTogXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBc
dTA1ZGNcdTA1ZTlcdTA1ZTdcdTA1ZTIgbUEsIFx1MDVlOVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1
ZGMtQ09NLCBcdTA1ZDdcdTA1ZDVcdTA1ZDJcdTA1ZDQgXHUwNWUyXHUwNWRjIG1BIERDLiIsCiAg
ICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRl
eHQiOiAiXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZTFc
dTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZDQgXHUwNWQwXHUwNWRjIFx1MDVlOVx1MDVlN1x1MDVlMiBt
QSBcdTA1ZTlcdTA1ZGMgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4
XHUwNWU4IEEuIENPTSBcdTA1ZTlcdTA1ZGMgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5
XHUwNWRlXHUwNWQ4XHUwNWU4IEEgXHUwNWQwXHUwNWRjIEJBVCsgXHUwNWU5XHUwNWRjIHttaWN9
LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAg
ICAgInRleHQiOiAiXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVlOVx1MDVkYyBcdTA1ZDRc
dTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZDQgXHUwNWQwXHUwNWRjIEJBVFx1MjIxMiBcdTA1
ZTlcdTA1ZGMge21pY30uIiwKICAgICAgICAgICJ3YWl0IjogIm1pY19saW5rIgogICAgICAgIH0s
CiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ1XHUwNWQzXHUwNWQwIFx1MDVlOVx1
MDVkNFx1MDVkMFx1MDVlMFx1MDVkOFx1MDVlMFx1MDVkNCBcdTA1ZDRcdTA1ZDdcdTA1ZDlcdTA1
ZTZcdTA1ZDVcdTA1ZTBcdTA1ZDlcdTA1ZWEgXHUwNWRlXHUwNWQ3XHUwNWQ1XHUwNWQxXHUwNWU4
XHUwNWVhIFx1MDVkYy17bWljfSAoXHUwNWRlXHUwNWQ3XHUwNWQxXHUwNWU4IFUuRkwgXHUwNWRj
XHUwNWQ3XHUwNWQ1XHUwNWU1IFx1MDVlMlx1MDVkMyBcdTA1ZDRcdTA1ZTFcdTA1ZDVcdTA1ZTMp
LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAg
ICAgInRleHQiOiAiXHUwNWQ1XHUwNWQzXHUwNWQwIFx1MDVlOVx1MDVkMlx1MDVkZCBcdTA1ZGMt
e2RvbmdsZX0gXHUwNWRlXHUwNWQ3XHUwNWQ1XHUwNWQxXHUwNWU4XHUwNWVhIFx1MDVkMFx1MDVl
MFx1MDVkOFx1MDVlMFx1MDVkNCBcdTA1ZDdcdTA1ZDlcdTA1ZTZcdTA1ZDVcdTA1ZTBcdTA1ZDlc
dTA1ZWEsIFx1MDVlMlx1MDVkNVx1MDVkZVx1MDVkM1x1MDVlYSBcdTA1ZDBcdTA1ZTBcdTA1ZGJc
dTA1ZDlcdTA1ZWEuIFx1MDVkNFx1MDVkOVx1MDVkMCBcdTA1ZTBcdTA1ZTlcdTA1ZDBcdTA1ZThc
dTA1ZWEgXHUwNWRlXHUwNWQ3XHUwNWQ1XHUwNWQxXHUwNWU4XHUwNWVhIFx1MDVkMVx1MDVkYlx1
MDVkYyBcdTA1ZDRcdTA1ZDFcdTA1ZDNcdTA1ZDlcdTA1ZTdcdTA1ZDVcdTA1ZWEuIiwKICAgICAg
ICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6
ICJcdTA1ZDRcdTA1ZTBcdTA1ZDcgXHUwNWQwXHUwNWVhIHttaWN9IFx1MDVkNVx1MDVkMFx1MDVl
YSBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSAxMCBc
dTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWRlLXtkb25nbGV9LCBcdTA1ZDFcdTA1ZDJcdTA1ZDVcdTA1
ZDFcdTA1ZDQgMSBcdTA1ZGVcdTA1ZDhcdTA1ZTgsIFx1MDVlN1x1MDVkNSBcdTA1ZThcdTA1ZDBc
dTA1ZDlcdTA1ZDlcdTA1ZDQuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfQog
ICAgICBdLAogICAgICAiZWFjaCI6IFsKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1
ZGNcdTA1ZDdcdTA1ZTUgXCJcdTA1ZDRcdTA1ZDFcdTA1ZDBcIiBcdTA1ZDVcdTA1ZGNcdTA1ZGEg
XHUwNWQwXHUwNWRjIHttaWN9IChcdTA1ZDlcdTA1ZTkgXHUwNWRjXHUwNWRhIDE1IFx1MDVlOVx1
MDVlMFx1MDVkOVx1MDVkNVx1MDVlYSkuIFx1MDVkMVx1MDVkNlx1MDVkZVx1MDVkZiBcdTA1ZDRc
dTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDhcdTA1ZDQgKDIwIFx1MDVlOVx1MDVlMFx1MDVkOVx1MDVk
NVx1MDVlYSkgXHUwNWQ0XHUwNWUxXHUwNWVhXHUwNWRiXHUwNWRjIFx1MDVlMlx1MDVkYyBcdTA1
ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZDVcdTA1
ZDZcdTA1ZGJcdTA1ZDVcdTA1ZTggXHUwNWRlXHUwNWRlXHUwNWQ1XHUwNWU2XHUwNWUyLiBcdTA1
ZDBcdTA1ZDdcdTA1ZTggXHUwNWRiXHUwNWRhIFx1MDVkN1x1MDVkNlx1MDVkNVx1MDVlOCBcdTA1
ZGMtQkIgXHUwNWQ1XHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQzIFx1MDVkMFx1MDVlYSBcdTA1ZDQt
bUEuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfQogICAgICBdLAogICAgICAi
ZmluaXNoIjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVlMFx1MDVlYVx1MDVl
NyBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWQ1XHUwNWRjXHUwNWRjXHUwNWQ0IFx1MDVk
ZS17bWljfSBcdTA1ZDVcdTA1ZDRcdTA1ZDdcdTA1ZDZcdTA1ZTggXHUwNWQwXHUwNWVhIFx1MDVk
NFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZGNcdTA1ZTRcdTA1ZDNcdTA1ZDlcdTA1ZGQgXHUwNWRj
XHUwNWU0XHUwNWUwXHUwNWQ5IFx1MDVkNFx1MDVkMVx1MDVkM1x1MDVkOVx1MDVlN1x1MDVkNCBc
dTA1ZDRcdTA1ZDFcdTA1ZDBcdTA1ZDQuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAg
ICAgfQogICAgICBdCiAgICB9LAogICAgewogICAgICAiaWQiOiAiYTA1LWFudGVubmEtb25vZmYi
LAogICAgICAic3RhZ2UiOiA1LAogICAgICAidGl0bGUiOiAiXHUwNWQwXHUwNWUwXHUwNWQ4XHUw
NWUwXHUwNWQ0IFx1MDVkN1x1MDVkOVx1MDVlNlx1MDVkNVx1MDVlMFx1MDVkOVx1MDVlYTogXHUw
NWRlXHUwNWQ3XHUwNWQ1XHUwNWQxXHUwNWU4XHUwNWVhIFx1MDVkZVx1MDVkNVx1MDVkYyBcdTA1
ZGVcdTA1ZTBcdTA1ZDVcdTA1ZWFcdTA1ZTdcdTA1ZWEgKDIgZEJtKSIsCiAgICAgICJ3aHkiOiAi
XHUwNWRiXHUwNWRlXHUwNWQ0IGRCIFx1MDVkNFx1MDVkMFx1MDVlMFx1MDVkOFx1MDVlMFx1MDVk
NCBcdTA1ZDRcdTA1ZDdcdTA1ZDlcdTA1ZTZcdTA1ZDVcdTA1ZTBcdTA1ZDlcdTA1ZWEgXHUwNWUw
XHUwNWQ1XHUwNWVhXHUwNWUwXHUwNWVhLiBcdTA1ZThcdTA1ZTcgXHUwNWQxLTIgZEJtIFx1MDVk
NVx1MDVkY1x1MDVkNlx1MDVkZVx1MDVkZiBcdTA1ZTdcdTA1ZTZcdTA1ZTgsIFx1MDVkYlx1MDVk
OSBcdTA1ZTlcdTA1ZDlcdTA1ZDNcdTA1ZDVcdTA1ZTggXHUwNWQ3XHUwNWQ2XHUwNWU3IFx1MDVk
MVx1MDVkY1x1MDVkOSBcdTA1ZDBcdTA1ZTBcdTA1ZDhcdTA1ZTBcdTA1ZDQgXHUwNWRlXHUwNWQ3
XHUwNWQ2XHUwNWQ5XHUwNWU4IFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZGNcdTA1ZTlc
dTA1ZDFcdTA1ZDEuIiwKICAgICAgIm1vZGUiOiAicG93ZXIiLAogICAgICAicmVjb3JkIjogdHJ1
ZSwKICAgICAgInNldHRsZV9zIjogNSwKICAgICAgImdlYXIiOiBbCiAgICAgICAgIlx1MDVlMVx1
MDVlNFx1MDVlNyIKICAgICAgXSwKICAgICAgInNldHVwIjogWwogICAgICAgICJ7bWljfSBcdTA1
ZTJcdTA1ZGMgXHUwNWUxXHUwNWU0XHUwNWU3LCB7ZG9uZ2xlfSBcdTA1ZGVcdTA1ZDhcdTA1ZTgg
XHUwNWQwXHUwNWQ3XHUwNWQzLCB0eHB3ciAyIFx1MDVkMVx1MDVkY1x1MDVkMVx1MDVkMy4gXHUw
NWQ0XHUwNWQ0XHUwNWQyXHUwNWQzXHUwNWU4XHUwNWQ0IFx1MDVlMFx1MDVlOVx1MDVkZVx1MDVl
OFx1MDVlYSBcdTA1ZDEte21pY30gXHUwNWRjXHUwNWU0XHUwNWUwXHUwNWQ5IFx1MDVkYlx1MDVk
YyBcdTA1ZGJcdTA1ZDlcdTA1ZDFcdTA1ZDVcdTA1ZDkuIgogICAgICBdLAogICAgICAicGFyYW1z
IjogewogICAgICAgICJsaW5rIjogImVzcG5vdyIsCiAgICAgICAgInNyYyI6ICJ0b25lIiwKICAg
ICAgICAicmF0ZSI6IDE2MDAwLAogICAgICAgICJjb2RlYyI6ICJhZHBjbSIsCiAgICAgICAgImZy
YW1lX21zIjogMjAsCiAgICAgICAgInR4cHdyIjogMiwKICAgICAgICAiY2giOiA2CiAgICAgIH0s
CiAgICAgICJzd2VlcCI6IG51bGwsCiAgICAgICJtYW51YWxfc3dlZXAiOiB7CiAgICAgICAgImZp
ZWxkIjogIm5vdGVzIiwKICAgICAgICAidmFsdWVzIjogWwogICAgICAgICAgIlx1MDVlMlx1MDVk
ZCBcdTA1ZDBcdTA1ZTBcdTA1ZDhcdTA1ZTBcdTA1ZDQiLAogICAgICAgICAgIlx1MDVkMVx1MDVk
Y1x1MDVkOSBcdTA1ZDBcdTA1ZTBcdTA1ZDhcdTA1ZTBcdTA1ZDQiCiAgICAgICAgXQogICAgICB9
LAogICAgICAic3RlcF9zIjogOCwKICAgICAgInNpZ25hbCI6ICJub25lIiwKICAgICAgIm1ldHJp
Y3MiOiBbCiAgICAgICAgInJzc2lfYXZnIiwKICAgICAgICAicnNzaV9taW4iLAogICAgICAgICJs
b3NzX3BjdCIKICAgICAgXSwKICAgICAgIm1hbnVhbCI6IFsKICAgICAgICAiZGlzdGFuY2VfbSIs
CiAgICAgICAgIm5vdGVzIgogICAgICBdLAogICAgICAicHJlcCI6IFsKICAgICAgICB7CiAgICAg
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
Mlx1MDVkM1x1MDVkOVx1MDVkOVx1MDVkZiBcdTA1ZDFcdTA1ZDhcdTA1ZDVcdTA1ZTggXHUwNWRl
XHUwNWQxXHUwNWQzXHUwNWQ5XHUwNWU3XHUwNWQ0IFx1MDVlN1x1MDVkNVx1MDVkM1x1MDVkZVx1
MDVlYSwgXHUwNWQ0XHUwNWU5XHUwNWQwXHUwNWU4IFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNS4i
LAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAg
ICJ0ZXh0IjogIlx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUw
NWU5XHUwNWRjIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyAoXHUyMjEyKSBcdTA1ZDBcdTA1ZGMg
XHUwNWU0XHUwNWQzIEJBVFx1MjIxMiBcdTA1ZDFcdTA1ZDJcdTA1ZDEge21pY30uIiwKICAgICAg
ICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6
ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWRiXHUwNWQxXHUwNWRjIFx1MDVk
NFx1MDVkN1x1MDVlYVx1MDVkNVx1MDVkYSBcdTA1ZGVcdTA1ZDdcdTA1ZDFcdTA1ZTggXHUwNWQw
XHUwNWVhIHttaWN9IFx1MDVkYy1CQi4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIsCiAgICAg
ICAgICAiY2FibGUiOiAiY3V0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQi
OiAiXHUwNWQ0XHUwNWQzXHUwNWRjXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1
ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChPVVRQVVQgT04pLiIsCiAg
ICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29uIiwKICAgICAgICAgICJjYWJsZSI6ICJjdXQiCiAg
ICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZDNcdTA1ZGNc
dTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRc
dTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBPTikuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQi
LAogICAgICAgICAgImNhYmxlIjogInJlZ3VsYXIiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAg
ICAgICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWQwXHUwNWUw
XHUwNWQ4XHUwNWUwXHUwNWQ0IFx1MDVkNFx1MDVkN1x1MDVkOVx1MDVlNlx1MDVkNVx1MDVlMFx1
MDVkOVx1MDVlYSBcdTA1ZGVcdTA1ZDdcdTA1ZDVcdTA1ZDFcdTA1ZThcdTA1ZWEgXHUwNWRjLXtt
aWN9IChcdTA1ZGVcdTA1ZDdcdTA1ZDFcdTA1ZTggVS5GTCBcdTA1ZGNcdTA1ZDdcdTA1ZDVcdTA1
ZTUgXHUwNWUyXHUwNWQzIFx1MDVkNFx1MDVlMVx1MDVkNVx1MDVlMykuIiwKICAgICAgICAgICJ3
YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1
ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQyXHUwNWRkIFx1MDVkYy17ZG9uZ2xlfSBcdTA1ZGVc
dTA1ZDdcdTA1ZDVcdTA1ZDFcdTA1ZThcdTA1ZWEgXHUwNWQwXHUwNWUwXHUwNWQ4XHUwNWUwXHUw
NWQ0IFx1MDVkN1x1MDVkOVx1MDVlNlx1MDVkNVx1MDVlMFx1MDVkOVx1MDVlYSwgXHUwNWUyXHUw
NWQ1XHUwNWRlXHUwNWQzXHUwNWVhIFx1MDVkMFx1MDVlMFx1MDVkYlx1MDVkOVx1MDVlYS4gXHUw
NWQ0XHUwNWQ5XHUwNWQwIFx1MDVlMFx1MDVlOVx1MDVkMFx1MDVlOFx1MDVlYSBcdTA1ZGVcdTA1
ZDdcdTA1ZDVcdTA1ZDFcdTA1ZThcdTA1ZWEgXHUwNWQxXHUwNWRiXHUwNWRjIFx1MDVkNFx1MDVk
MVx1MDVkM1x1MDVkOVx1MDVlN1x1MDVkNVx1MDVlYS4iLAogICAgICAgICAgIndhaXQiOiAibmV4
dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVlMFx1
MDVkNyBcdTA1ZDBcdTA1ZWEge21pY30gMSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWRlLXtkb25n
bGV9LCBcdTA1ZTlcdTA1ZTBcdTA1ZDlcdTA1ZDRcdTA1ZGQgXHUwNWUyXHUwNWRjIFx1MDVkNFx1
MDVlOVx1MDVkNVx1MDVkY1x1MDVkN1x1MDVkZiwgXHUwNWQxXHUwNWRjXHUwNWQ5IFx1MDVkN1x1
MDVlNFx1MDVlNlx1MDVkOVx1MDVkZCBcdTA1ZDFcdTA1ZDlcdTA1ZTBcdTA1ZDlcdTA1ZDRcdTA1
ZGQuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAg
ICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZGVcdTA1ZDdcdTA1ZTlcdTA1ZDEgXHUwNWU5XHUwNWQ1
XHUwNWRlXHUwNWU4IHR4cHdyIDIgXHUwNWQxLXttaWN9LCBcdTA1ZGJcdTA1ZGEgXHUwNWU5XHUw
NWQyXHUwNWRkIFx1MDVkMFx1MDVkN1x1MDVlOFx1MDVkOSBcdTA1ZGJcdTA1ZDlcdTA1ZDFcdTA1
ZDVcdTA1ZDkgXHUwNWQ0XHUwNWQ1XHUwNWQwIFx1MDVlMlx1MDVkNVx1MDVkY1x1MDVkNCBcdTA1
ZDFcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUwNWUwXHUwNWRlXHUwNWQ1XHUwNWRhLiIsCiAg
ICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImVhY2giOiBb
CiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRlXHUwNWU2XHUwNWQxIFx1MDVkNFx1
MDVkMFx1MDVlMFx1MDVkOFx1MDVlMFx1MDVkNCBcdTA1ZDFcdTA1ZTZcdTA1ZTJcdTA1ZDMgXHUw
NWQ0XHUwNWQ2XHUwNWQ0OiB7dmFsdWV9LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAg
ICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRiXHUwNWQxXHUwNWQ0IFx1
MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUw
NWU0XHUwNWU3LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAg
ewogICAgICAgICAgInRleHQiOiAiXHUwNWQxXHUwNWU2XHUwNWUyXHUwNWQzIFwiXHUwNWQxXHUw
NWRjXHUwNWQ5IFx1MDVkMFx1MDVlMFx1MDVkOFx1MDVlMFx1MDVkNFwiOiBcdTA1ZTBcdTA1ZWFc
dTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkZVx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZDQtVS5GTCBc
dTA1ZDFcdTA1ZGVcdTA1ZTlcdTA1ZDlcdTA1ZGJcdTA1ZDQgXHUwNWQ5XHUwNWU5XHUwNWU4XHUw
NWQ0IFx1MDVkY1x1MDVkZVx1MDVlMlx1MDVkY1x1MDVkNCwgXHUwNWQxXHUwNWUyXHUwNWQzXHUw
NWQ5XHUwNWUwXHUwNWQ1XHUwNWVhLiBcdTA1ZDFcdTA1ZTZcdTA1ZTJcdTA1ZDMgXCJcdTA1ZTJc
dTA1ZGQgXHUwNWQwXHUwNWUwXHUwNWQ4XHUwNWUwXHUwNWQ0XCI6IFx1MDVkNVx1MDVkM1x1MDVk
MCBcdTA1ZTlcdTA1ZDRcdTA1ZDlcdTA1ZDAgXHUwNWRlXHUwNWQ3XHUwNWQ1XHUwNWQxXHUwNWU4
XHUwNWVhLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewog
ICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWQzXHUwNWRjXHUwNWU3IFx1MDVkMFx1MDVlYSBc
dTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3LiIs
CiAgICAgICAgICAid2FpdCI6ICJtaWNfbGluayIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJm
aW5pc2giOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRiXHUwNWQxXHUwNWQ0
IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUx
XHUwNWU0XHUwNWU3LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAg
ICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVkMFx1MDVlYSBc
dTA1ZDRcdTA1ZDBcdTA1ZTBcdTA1ZDhcdTA1ZTBcdTA1ZDQgXHUwNWQxXHUwNWQ3XHUwNWQ2XHUw
NWU4XHUwNWQ0IFx1MDVkYy17bWljfTogXHUwNWQ0XHUwNWUwXHUwNWQ3IFx1MDVkMFx1MDVlYSBc
dTA1ZDRcdTA1ZGVcdTA1ZDdcdTA1ZDFcdTA1ZTggXHUwNWQ5XHUwNWU5XHUwNWU4IFx1MDVkNVx1
MDVkY1x1MDVkN1x1MDVlNSBcdTA1ZTJcdTA1ZDMgXHUwNWU3XHUwNWRjXHUwNWQ5XHUwNWU3LiIs
CiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAg
InRleHQiOiAiXHUwNWQ0XHUwNWQzXHUwNWRjXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1
ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3LiIsCiAgICAgICAg
ICAid2FpdCI6ICJtaWNfbGluayIKICAgICAgICB9CiAgICAgIF0KICAgIH0sCiAgICB7CiAgICAg
ICJpZCI6ICJhMDYtYW50ZW5uYS1vcmllbnRhdGlvbiIsCiAgICAgICJzdGFnZSI6IDUsCiAgICAg
ICJ0aXRsZSI6ICJcdTA1ZGJcdTA1ZDlcdTA1ZDVcdTA1ZDVcdTA1ZGYgXHUwNWQ0XHUwNWQwXHUw
NWUwXHUwNWQ4XHUwNWUwXHUwNWQ0IFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZGVcdTA1ZDlcdTA1
ZTdcdTA1ZThcdTA1ZDVcdTA1ZTRcdTA1ZDVcdTA1ZGYiLAogICAgICAid2h5IjogIlx1MDVkMFx1
MDVlMFx1MDVkOFx1MDVlMFx1MDVkNCBcdTA1ZTlcdTA1ZDhcdTA1ZDVcdTA1ZDdcdTA1ZDQgXHUw
NWRjXHUwNWQwIFx1MDVlN1x1MDVkNVx1MDVlOFx1MDVlMFx1MDVlYSBcdTA1ZTlcdTA1ZDVcdTA1
ZDVcdTA1ZDQgXHUwNWRjXHUwNWRiXHUwNWRjIFx1MDVkNFx1MDVkYlx1MDVkOVx1MDVkNVx1MDVk
NVx1MDVlMFx1MDVkOVx1MDVkZC4gXHUwNWRlXHUwNWQ1XHUwNWU2XHUwNWQwIFx1MDVkMFx1MDVl
YSBcdTA1ZDRcdTA1ZGJcdTA1ZDlcdTA1ZDVcdTA1ZDVcdTA1ZGYgXHUwNWQ0XHUwNWQyXHUwNWU4
XHUwNWQ1XHUwNWUyLCBcdTA1ZGJcdTA1ZDkgXHUwNWQ2XHUwNWQ0IFx1MDVkZVx1MDVkNCBcdTA1
ZTlcdTA1ZDlcdTA1ZTdcdTA1ZThcdTA1ZDQgXHUwNWQxXHUwNWU5XHUwNWQ5XHUwNWRlXHUwNWQ1
XHUwNWU5LiIsCiAgICAgICJtb2RlIjogInJhZGlvIiwKICAgICAgInJlY29yZCI6IHRydWUsCiAg
ICAgICJzZXR0bGVfcyI6IDUsCiAgICAgICJnZWFyIjogWwogICAgICAgICJcdTA1ZTFcdTA1ZDVc
dTA1ZGNcdTA1ZGNcdTA1ZWEgTGlQbyBcdTA1ZTdcdTA1ZDhcdTA1ZTBcdTA1ZDQiLAogICAgICAg
ICJcdTA1ZTFcdTA1ZThcdTA1ZDggXHUwNWRlXHUwNWQzXHUwNWQ5XHUwNWQzXHUwNWQ0IgogICAg
ICBdLAogICAgICAic2V0dXAiOiBbCiAgICAgICAgInttaWN9IFx1MDVlMlx1MDVkYyBcdTA1ZTFc
dTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZWEgTGlQbywgMTAgXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVk
ZS17ZG9uZ2xlfSwgXHUwNWU3XHUwNWQ1IFx1MDVlOFx1MDVkMFx1MDVkOVx1MDVkOVx1MDVkNC4i
CiAgICAgIF0sCiAgICAgICJwYXJhbXMiOiB7CiAgICAgICAgImxpbmsiOiAiZXNwbm93IiwKICAg
ICAgICAic3JjIjogInRvbmUiLAogICAgICAgICJyYXRlIjogMTYwMDAsCiAgICAgICAgImNvZGVj
IjogImFkcGNtIiwKICAgICAgICAiZnJhbWVfbXMiOiAyMCwKICAgICAgICAidHhwd3IiOiA4LAog
ICAgICAgICJjaCI6IDYKICAgICAgfSwKICAgICAgInN3ZWVwIjogbnVsbCwKICAgICAgIm1hbnVh
bF9zd2VlcCI6IHsKICAgICAgICAiZmllbGQiOiAibm90ZXMiLAogICAgICAgICJ2YWx1ZXMiOiBb
CiAgICAgICAgICAiMFx1MDBiMCIsCiAgICAgICAgICAiOTBcdTAwYjAiLAogICAgICAgICAgIjE4
MFx1MDBiMCIsCiAgICAgICAgICAiXHUwNWU5XHUwNWQ1XHUwNWRiXHUwNWQxIgogICAgICAgIF0K
ICAgICAgfSwKICAgICAgInN0ZXBfcyI6IDE1LAogICAgICAic2lnbmFsIjogIm5vbmUiLAogICAg
ICAibWV0cmljcyI6IFsKICAgICAgICAicnNzaV9hdmciLAogICAgICAgICJyc3NpX21pbiIsCiAg
ICAgICAgImxvc3NfcGN0IiwKICAgICAgICAiZHJvcG91dHMiCiAgICAgIF0sCiAgICAgICJtYW51
YWwiOiBbCiAgICAgICAgImRpc3RhbmNlX20iLAogICAgICAgICJub3RlcyIKICAgICAgXSwKICAg
ICAgInByZXAiOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWUwXHUwNWVhXHUw
NWU3IFx1MDVkMFx1MDVlYSBcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWQ0LVVTQiBcdTA1ZGUte21p
Y30uIiwKICAgICAgICAgICJ3YWl0IjogIm1pY191c2Jfb2ZmIgogICAgICAgIH0sCiAgICAgICAg
ewogICAgICAgICAgInRleHQiOiAiXHUwNWUwXHUwNWVhXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1
ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUwNWRlLXttaWN9IChcdTA1ZDBcdTA1ZGQgXHUwNWRlXHUw
NWQ3XHUwNWQ1XHUwNWQxXHUwNWU4KS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAg
ICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1
ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZWEgTGlQbyBcdTA1ZDhcdTA1ZTJcdTA1ZDVcdTA1ZTBc
dTA1ZDQgKFx1MDVkZVx1MDVlMlx1MDVkYyAzLjggVikgXHUwNWRjLXttaWN9OiBcdTA1ZDBcdTA1
ZDNcdTA1ZDVcdTA1ZGQgXHUwNWRjLUJBVCssIFx1MDVlOVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1
ZGMtQkFUXHUyMjEyLiIsCiAgICAgICAgICAid2FpdCI6ICJtaWNfbGluayIKICAgICAgICB9LAog
ICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVkM1x1MDVkMCBcdTA1ZTlcdTA1
ZDRcdTA1ZDBcdTA1ZTBcdTA1ZDhcdTA1ZTBcdTA1ZDQgXHUwNWQ0XHUwNWQ3XHUwNWQ5XHUwNWU2
XHUwNWQ1XHUwNWUwXHUwNWQ5XHUwNWVhIFx1MDVkZVx1MDVkN1x1MDVkNVx1MDVkMVx1MDVlOFx1
MDVlYSBcdTA1ZGMte21pY30gKFx1MDVkZVx1MDVkN1x1MDVkMVx1MDVlOCBVLkZMIFx1MDVkY1x1
MDVkN1x1MDVkNVx1MDVlNSBcdTA1ZTJcdTA1ZDMgXHUwNWQ0XHUwNWUxXHUwNWQ1XHUwNWUzKS4i
LAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAg
ICJ0ZXh0IjogIlx1MDVkNVx1MDVkM1x1MDVkMCBcdTA1ZTlcdTA1ZDJcdTA1ZGQgXHUwNWRjLXtk
b25nbGV9IFx1MDVkZVx1MDVkN1x1MDVkNVx1MDVkMVx1MDVlOFx1MDVlYSBcdTA1ZDBcdTA1ZTBc
dTA1ZDhcdTA1ZTBcdTA1ZDQgXHUwNWQ3XHUwNWQ5XHUwNWU2XHUwNWQ1XHUwNWUwXHUwNWQ5XHUw
NWVhLCBcdTA1ZTJcdTA1ZDVcdTA1ZGVcdTA1ZDNcdTA1ZWEgXHUwNWQwXHUwNWUwXHUwNWRiXHUw
NWQ5XHUwNWVhLiBcdTA1ZDRcdTA1ZDlcdTA1ZDAgXHUwNWUwXHUwNWU5XHUwNWQwXHUwNWU4XHUw
NWVhIFx1MDVkZVx1MDVkN1x1MDVkNVx1MDVkMVx1MDVlOFx1MDVlYSBcdTA1ZDFcdTA1ZGJcdTA1
ZGMgXHUwNWQ0XHUwNWQxXHUwNWQzXHUwNWQ5XHUwNWU3XHUwNWQ1XHUwNWVhLiIsCiAgICAgICAg
ICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAi
XHUwNWQ0XHUwNWUwXHUwNWQ3IFx1MDVkMFx1MDVlYSB7bWljfSAxMCBcdTA1ZGVcdTA1ZDhcdTA1
ZTggXHUwNWRlLXtkb25nbGV9LCBcdTA1ZDFcdTA1ZDJcdTA1ZDVcdTA1ZDFcdTA1ZDQgMSBcdTA1
ZGVcdTA1ZDhcdTA1ZTgsIFx1MDVlN1x1MDVkNSBcdTA1ZThcdTA1ZDBcdTA1ZDlcdTA1ZDlcdTA1
ZDQuIHtkb25nbGV9IFx1MDVkY1x1MDVkMCBcdTA1ZDZcdTA1ZDYuIiwKICAgICAgICAgICJ3YWl0
IjogIm5leHQiCiAgICAgICAgfQogICAgICBdLAogICAgICAiZWFjaCI6IFsKICAgICAgICB7CiAg
ICAgICAgICAidGV4dCI6ICJcdTA1ZTFcdTA1ZDVcdTA1ZDFcdTA1ZDEgXHUwNWQwXHUwNWVhIHtt
aWN9IFx1MDVkMVx1MDVkZVx1MDVlN1x1MDVkNVx1MDVkZCBcdTA1ZGMte3ZhbHVlfTogMFx1MDBi
MCA9IFx1MDVlNFx1MDVlMFx1MDVkOSBcdTA1ZDRcdTA1ZDBcdTA1ZTBcdTA1ZDhcdTA1ZTBcdTA1
ZDQgXHUwNWRjLXtkb25nbGV9LCA5MFx1MDBiMCA9IFx1MDVlNlx1MDVkMywgMTgwXHUwMGIwID0g
XHUwNWQyXHUwNWQxLCBcIlx1MDVlOVx1MDVkNVx1MDVkYlx1MDVkMVwiID0gXHUwNWQwXHUwNWQ1
XHUwNWU0XHUwNWU3XHUwNWQ5IFx1MDVlMlx1MDVkYyBcdTA1ZDRcdTA1ZGJcdTA1ZDlcdTA1ZTFc
dTA1ZDAuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAg
ICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDZcdTA1ZDVcdTA1ZTggXHUwNWRjLUJCIFx1MDVk
NVx1MDVkY1x1MDVkN1x1MDVlNSBcIlx1MDVkNFx1MDVkMVx1MDVkMFwiLiIsCiAgICAgICAgICAi
d2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImZpbmlzaCI6IFsKICAgICAg
ICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZTBcdTA1ZWFcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1
MDVkNFx1MDVlMVx1MDVkNVx1MDVkY1x1MDVkY1x1MDVkNCBcdTA1ZGUte21pY30gXHUwNWQ1XHUw
NWQ0XHUwNWQ3XHUwNWQ2XHUwNWU4IFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1
ZTcgXHUwNWRjXHUwNWU0XHUwNWQzXHUwNWQ5XHUwNWRkIFx1MDVkY1x1MDVlNFx1MDVlMFx1MDVk
OSBcdTA1ZDRcdTA1ZDFcdTA1ZDNcdTA1ZDlcdTA1ZTdcdTA1ZDQgXHUwNWQ0XHUwNWQxXHUwNWQw
XHUwNWQ0LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXQogICAg
fSwKICAgIHsKICAgICAgImlkIjogImEwNy1ib2R5LWJsb2NraW5nIiwKICAgICAgInN0YWdlIjog
NSwKICAgICAgInRpdGxlIjogIlx1MDVkN1x1MDVlMVx1MDVkOVx1MDVkZVx1MDVlYSBcdTA1ZDJc
dTA1ZDVcdTA1ZTMiLAogICAgICAid2h5IjogIlx1MDVkMlx1MDVkNVx1MDVlMyBcdTA1ZDBcdTA1
ZDNcdTA1ZGQgXHUwNWQxXHUwNWQ1XHUwNWRjXHUwNWUyIDIuNCBHSHosIFx1MDVkNS17bWljfSBc
dTA1ZDlcdTA1ZDRcdTA1ZDlcdTA1ZDQgXHUwNWUyXHUwNWRjIFx1MDVkMFx1MDVkM1x1MDVkZC4g
XHUwNWRlXHUwNWQ1XHUwNWQzXHUwNWQzIFx1MDVkYlx1MDVkZVx1MDVkNCBcdTA1ZDlcdTA1ZDMg
XHUwNWQwXHUwNWQ1IFx1MDVkMlx1MDVkNVx1MDVlMyBcdTA1ZGVcdTA1ZDVcdTA1ZThcdTA1ZDlc
dTA1ZDNcdTA1ZDlcdTA1ZGQsIFx1MDVkNVx1MDVlN1x1MDVkNVx1MDVkMVx1MDVlMiBcdTA1ZGVc
dTA1ZThcdTA1ZDVcdTA1ZDVcdTA1ZDcgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVlMFx1
MDVkM1x1MDVlOFx1MDVlOS4iLAogICAgICAibW9kZSI6ICJyYWRpbyIsCiAgICAgICJyZWNvcmQi
OiB0cnVlLAogICAgICAic2V0dGxlX3MiOiAyMCwKICAgICAgImdlYXIiOiBbCiAgICAgICAgIlx1
MDVlMVx1MDVkNVx1MDVkY1x1MDVkY1x1MDVlYSBMaVBvIFx1MDVlN1x1MDVkOFx1MDVlMFx1MDVk
NCIsCiAgICAgICAgIlx1MDVlMVx1MDVlOFx1MDVkOCBcdTA1ZGVcdTA1ZDNcdTA1ZDlcdTA1ZDNc
dTA1ZDQiCiAgICAgIF0sCiAgICAgICJzZXR1cCI6IFsKICAgICAgICAie21pY30gXHUwNWUyXHUw
NWRjIFx1MDVlMVx1MDVkNVx1MDVkY1x1MDVkY1x1MDVlYSBMaVBvLCAxMCBcdTA1ZGVcdTA1ZDhc
dTA1ZTggXHUwNWRlLXtkb25nbGV9LCBcdTA1ZTdcdTA1ZDUgXHUwNWU4XHUwNWQwXHUwNWQ5XHUw
NWQ5XHUwNWQ0LiIKICAgICAgXSwKICAgICAgInBhcmFtcyI6IHsKICAgICAgICAibGluayI6ICJl
c3Bub3ciLAogICAgICAgICJzcmMiOiAidG9uZSIsCiAgICAgICAgInJhdGUiOiAxNjAwMCwKICAg
ICAgICAiY29kZWMiOiAiYWRwY20iLAogICAgICAgICJmcmFtZV9tcyI6IDIwLAogICAgICAgICJ0
eHB3ciI6IDgsCiAgICAgICAgImNoIjogNgogICAgICB9LAogICAgICAic3dlZXAiOiBudWxsLAog
ICAgICAibWFudWFsX3N3ZWVwIjogewogICAgICAgICJmaWVsZCI6ICJvYnN0YWNsZSIsCiAgICAg
ICAgInZhbHVlcyI6IFsKICAgICAgICAgICJcdTA1ZDdcdTA1ZDVcdTA1ZTRcdTA1ZTlcdTA1ZDki
LAogICAgICAgICAgIlx1MDVkOVx1MDVkMyBcdTA1ZTFcdTA1ZDVcdTA1ZDJcdTA1ZThcdTA1ZWEi
LAogICAgICAgICAgIlx1MDVkYlx1MDVkOVx1MDVlMSBcdTA1ZGVcdTA1ZDVcdTA1ZGMiLAogICAg
ICAgICAgIlx1MDVkYlx1MDVkOVx1MDVlMSBcdTA1ZDJcdTA1ZDEgXHUwNWRjXHUwNWQzXHUwNWQ1
XHUwNWUwXHUwNWQyXHUwNWRjIgogICAgICAgIF0KICAgICAgfSwKICAgICAgInN0ZXBfcyI6IDIw
LAogICAgICAic2lnbmFsIjogIm5vbmUiLAogICAgICAibWV0cmljcyI6IFsKICAgICAgICAicnNz
aV9hdmciLAogICAgICAgICJyc3NpX21pbiIsCiAgICAgICAgImxvc3NfcGN0IiwKICAgICAgICAi
ZHJvcG91dHMiLAogICAgICAgICJkcm9wb3V0X21heF9tcyIKICAgICAgXSwKICAgICAgIm1hbnVh
bCI6IFsKICAgICAgICAib2JzdGFjbGUiLAogICAgICAgICJkaXN0YW5jZV9tIiwKICAgICAgICAi
cmF0aW5nIiwKICAgICAgICAibm90ZXMiCiAgICAgIF0sCiAgICAgICJwcmVwIjogWwogICAgICAg
IHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVlMFx1MDVlYVx1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUw
NWRiXHUwNWQxXHUwNWRjIFx1MDVkNC1VU0IgXHUwNWRlLXttaWN9LiIsCiAgICAgICAgICAid2Fp
dCI6ICJtaWNfdXNiX29mZiIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0Ijog
Ilx1MDVlMFx1MDVlYVx1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3
IFx1MDVkZS17bWljfSAoXHUwNWQwXHUwNWRkIFx1MDVkZVx1MDVkN1x1MDVkNVx1MDVkMVx1MDVl
OCkuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAg
ICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDFcdTA1ZTggXHUwNWUxXHUwNWQ1XHUwNWRjXHUwNWRj
XHUwNWVhIExpUG8gXHUwNWQ4XHUwNWUyXHUwNWQ1XHUwNWUwXHUwNWQ0IChcdTA1ZGVcdTA1ZTJc
dTA1ZGMgMy44IFYpIFx1MDVkYy17bWljfTogXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVk
Yy1CQVQrLCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWRjLUJBVFx1MjIxMi4iLAogICAg
ICAgICAgIndhaXQiOiAibWljX2xpbmsiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAi
dGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWQwXHUwNWUwXHUwNWQ4
XHUwNWUwXHUwNWQ0IFx1MDVkNFx1MDVkN1x1MDVkOVx1MDVlNlx1MDVkNVx1MDVlMFx1MDVkOVx1
MDVlYSBcdTA1ZGVcdTA1ZDdcdTA1ZDVcdTA1ZDFcdTA1ZThcdTA1ZWEgXHUwNWRjLXttaWN9IChc
dTA1ZGVcdTA1ZDdcdTA1ZDFcdTA1ZTggVS5GTCBcdTA1ZGNcdTA1ZDdcdTA1ZDVcdTA1ZTUgXHUw
NWUyXHUwNWQzIFx1MDVkNFx1MDVlMVx1MDVkNVx1MDVlMykuIiwKICAgICAgICAgICJ3YWl0Ijog
Im5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDVcdTA1
ZDNcdTA1ZDAgXHUwNWU5XHUwNWQyXHUwNWRkIFx1MDVkYy17ZG9uZ2xlfSBcdTA1ZGVcdTA1ZDdc
dTA1ZDVcdTA1ZDFcdTA1ZThcdTA1ZWEgXHUwNWQwXHUwNWUwXHUwNWQ4XHUwNWUwXHUwNWQ0IFx1
MDVkN1x1MDVkOVx1MDVlNlx1MDVkNVx1MDVlMFx1MDVkOVx1MDVlYSwgXHUwNWUyXHUwNWQ1XHUw
NWRlXHUwNWQzXHUwNWVhIFx1MDVkMFx1MDVlMFx1MDVkYlx1MDVkOVx1MDVlYS4gXHUwNWQ0XHUw
NWQ5XHUwNWQwIFx1MDVlMFx1MDVlOVx1MDVkMFx1MDVlOFx1MDVlYSBcdTA1ZGVcdTA1ZDdcdTA1
ZDVcdTA1ZDFcdTA1ZThcdTA1ZWEgXHUwNWQxXHUwNWRiXHUwNWRjIFx1MDVkNFx1MDVkMVx1MDVk
M1x1MDVkOVx1MDVlN1x1MDVkNVx1MDVlYS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAg
ICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVlMVx1MDVkZVx1MDVkZiBc
dTA1ZTJcdTA1ZGMgXHUwNWQ0XHUwNWU4XHUwNWU2XHUwNWU0XHUwNWQ0IFx1MDVlMFx1MDVlN1x1
MDVkNVx1MDVkM1x1MDVkNCAxMCBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWRlLXtkb25nbGV9LCBc
dTA1ZTdcdTA1ZDUgXHUwNWU4XHUwNWQwXHUwNWQ5XHUwNWQ5XHUwNWQ0LiIsCiAgICAgICAgICAi
d2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImVhY2giOiBbCiAgICAgICAg
ewogICAgICAgICAgInRleHQiOiAiXHUwNWRlXHUwNWU2XHUwNWQxIFx1MDVkMVx1MDVlNlx1MDVl
Mlx1MDVkMyBcdTA1ZDRcdTA1ZDZcdTA1ZDQ6IHt2YWx1ZX0uIFx1MDVkY1x1MDVkN1x1MDVlNSBc
Ilx1MDVkNFx1MDVkMVx1MDVkMFwiIFx1MDVkNVx1MDVkOVx1MDVlOSBcdTA1ZGNcdTA1ZGEgMjAg
XHUwNWU5XHUwNWUwXHUwNWQ5XHUwNWQ1XHUwNWVhIFx1MDVkY1x1MDVkNFx1MDVkMlx1MDVkOVx1
MDVlMjogXHUwNWUyXHUwNWRlXHUwNWQ1XHUwNWQzIDEwIFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1
ZGUte2RvbmdsZX0gXHUwNWUyXHUwNWRkIHttaWN9IFx1MDVkMVx1MDVkZVx1MDVlNlx1MDVkMSBc
dTA1ZDRcdTA1ZDZcdTA1ZDQuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwK
ICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZTJcdTA1ZGVcdTA1ZDVcdTA1ZDMgXHUw
NWQxXHUwNWRjXHUwNWQ5IFx1MDVkY1x1MDVkNlx1MDVkNVx1MDVkNiBcdTA1ZTJcdTA1ZDMgXHUw
NWU5XHUwNWQ0XHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQ4XHUwNWQ0IFx1MDVlMFx1MDVkMlx1MDVk
ZVx1MDVlOFx1MDVlYSAoMjAgXHUwNWU5XHUwNWUwXHUwNWQ5XHUwNWQ1XHUwNWVhKSwgXHUwNWQ1
XHUwNWQwXHUwNWQ2IFx1MDVkN1x1MDVkNlx1MDVkNVx1MDVlOCBcdTA1ZGMtQkIuIiwKICAgICAg
ICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfQogICAgICBdLAogICAgICAiZmluaXNoIjogWwog
ICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVlMFx1MDVlYVx1MDVlNyBcdTA1ZDBcdTA1
ZWEgXHUwNWQ0XHUwNWUxXHUwNWQ1XHUwNWRjXHUwNWRjXHUwNWQ0IFx1MDVkZS17bWljfSBcdTA1
ZDVcdTA1ZDRcdTA1ZDdcdTA1ZDZcdTA1ZTggXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVl
NFx1MDVlNyBcdTA1ZGNcdTA1ZTRcdTA1ZDNcdTA1ZDlcdTA1ZGQgXHUwNWRjXHUwNWU0XHUwNWUw
XHUwNWQ5IFx1MDVkNFx1MDVkMVx1MDVkM1x1MDVkOVx1MDVlN1x1MDVkNCBcdTA1ZDRcdTA1ZDFc
dTA1ZDBcdTA1ZDQuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfQogICAgICBd
CiAgICB9LAogICAgewogICAgICAiaWQiOiAiYTA4LXdhbGxzIiwKICAgICAgInN0YWdlIjogNSwK
ICAgICAgInRpdGxlIjogIlx1MDVlN1x1MDVkOVx1MDVlOFx1MDVkNVx1MDVlYSBcdTA1ZDVcdTA1
ZGVcdTA1ZGJcdTA1ZTlcdTA1ZDVcdTA1ZGNcdTA1ZDlcdTA1ZGQiLAogICAgICAid2h5IjogIlx1
MDVkYlx1MDVkZVx1MDVkNCBcdTA1ZGJcdTA1ZGMgXHUwNWUxXHUwNWQ1XHUwNWQyIFx1MDVlN1x1
MDVkOVx1MDVlOCBcdTA1ZGVcdTA1ZDVcdTA1ZThcdTA1ZDlcdTA1ZDMsIFx1MDVkYlx1MDVkM1x1
MDVkOSBcdTA1ZGNcdTA1ZDNcdTA1ZTJcdTA1ZWEgXHUwNWQwXHUwNWRkIDEwIFx1MDVlMlx1MDVk
MyAxNSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWRlXHUwNWQ3XHUwNWQ2XHUwNWQ5XHUwNWU3XHUw
NWQ5XHUwNWRkIFx1MDVkMlx1MDVkZCBcdTA1ZDFcdTA1ZDlcdTA1ZGYgXHUwNWQ3XHUwNWQzXHUw
NWU4XHUwNWQ5XHUwNWRkLiIsCiAgICAgICJtb2RlIjogInJhZGlvIiwKICAgICAgInJlY29yZCI6
IHRydWUsCiAgICAgICJzZXR0bGVfcyI6IDUsCiAgICAgICJnZWFyIjogWwogICAgICAgICJcdTA1
ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZWEgTGlQbyBcdTA1ZTdcdTA1ZDhcdTA1ZTBcdTA1ZDQi
LAogICAgICAgICJcdTA1ZTFcdTA1ZThcdTA1ZDggXHUwNWRlXHUwNWQzXHUwNWQ5XHUwNWQzXHUw
NWQ0IgogICAgICBdLAogICAgICAic2V0dXAiOiBbCiAgICAgICAgInttaWN9IFx1MDVlMlx1MDVk
YyBcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZWEgTGlQbywgXHUwNWRlXHUwNWQ1XHUwNWQ2
XHUwNWQ2IFx1MDVkMVx1MDVkOVx1MDVkZiBcdTA1ZDdcdTA1ZDNcdTA1ZThcdTA1ZDlcdTA1ZGQu
IHtkb25nbGV9IFx1MDVkMS1CQiBcdTA1ZGNcdTA1ZDAgXHUwNWQ2XHUwNWQ2LiIKICAgICAgXSwK
ICAgICAgInBhcmFtcyI6IHsKICAgICAgICAibGluayI6ICJlc3Bub3ciLAogICAgICAgICJzcmMi
OiAidG9uZSIsCiAgICAgICAgInJhdGUiOiAxNjAwMCwKICAgICAgICAiY29kZWMiOiAiYWRwY20i
LAogICAgICAgICJmcmFtZV9tcyI6IDIwLAogICAgICAgICJ0eHB3ciI6IDIwLAogICAgICAgICJj
aCI6IDYKICAgICAgfSwKICAgICAgInN3ZWVwIjogbnVsbCwKICAgICAgIm1hbnVhbF9zd2VlcCI6
IHsKICAgICAgICAiZmllbGQiOiAib2JzdGFjbGUiLAogICAgICAgICJ2YWx1ZXMiOiBbCiAgICAg
ICAgICAiXHUwNWU3XHUwNWQ1IFx1MDVlOFx1MDVkMFx1MDVkOVx1MDVkOVx1MDVkNCIsCiAgICAg
ICAgICAiXHUwNWQzXHUwNWRjXHUwNWVhIFx1MDVlMlx1MDVlNSIsCiAgICAgICAgICAiXHUwNWU3
XHUwNWQ5XHUwNWU4IFx1MDVkMlx1MDVkMVx1MDVlMSIsCiAgICAgICAgICAiXHUwNWU3XHUwNWQ5
XHUwNWU4IFx1MDVkMVx1MDVkY1x1MDVkNVx1MDVlN1x1MDVkOVx1MDVkZCIsCiAgICAgICAgICAi
MiBcdTA1ZTdcdTA1ZDlcdTA1ZThcdTA1ZDVcdTA1ZWEiCiAgICAgICAgXQogICAgICB9LAogICAg
ICAic3RlcF9zIjogMjAsCiAgICAgICJzaWduYWwiOiAibm9uZSIsCiAgICAgICJtZXRyaWNzIjog
WwogICAgICAgICJyc3NpX2F2ZyIsCiAgICAgICAgInJzc2lfbWluIiwKICAgICAgICAibG9zc19w
Y3QiLAogICAgICAgICJkcm9wb3V0cyIsCiAgICAgICAgImRyb3BvdXRfbWF4X21zIgogICAgICBd
LAogICAgICAibWFudWFsIjogWwogICAgICAgICJvYnN0YWNsZSIsCiAgICAgICAgImRpc3RhbmNl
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
dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVkM1x1
MDVkMCBcdTA1ZTlcdTA1ZDJcdTA1ZGQgXHUwNWRjLXtkb25nbGV9IFx1MDVkZVx1MDVkN1x1MDVk
NVx1MDVkMVx1MDVlOFx1MDVlYSBcdTA1ZDBcdTA1ZTBcdTA1ZDhcdTA1ZTBcdTA1ZDQgXHUwNWQ3
XHUwNWQ5XHUwNWU2XHUwNWQ1XHUwNWUwXHUwNWQ5XHUwNWVhLCBcdTA1ZTJcdTA1ZDVcdTA1ZGVc
dTA1ZDNcdTA1ZWEgXHUwNWQwXHUwNWUwXHUwNWRiXHUwNWQ5XHUwNWVhLiBcdTA1ZDRcdTA1ZDlc
dTA1ZDAgXHUwNWUwXHUwNWU5XHUwNWQwXHUwNWU4XHUwNWVhIFx1MDVkZVx1MDVkN1x1MDVkNVx1
MDVkMVx1MDVlOFx1MDVlYSBcdTA1ZDFcdTA1ZGJcdTA1ZGMgXHUwNWQ0XHUwNWQxXHUwNWQzXHUw
NWQ5XHUwNWU3XHUwNWQ1XHUwNWVhLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAg
IH0KICAgICAgXSwKICAgICAgImVhY2giOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAi
XHUwNWQ0XHUwNWUwXHUwNWQ3IFx1MDVkMFx1MDVlYSB7bWljfSBcdTA1ZGJcdTA1ZGEgXHUwNWU5
XHUwNWQxXHUwNWQ5XHUwNWUwXHUwNWQ1IFx1MDVkY1x1MDVkMVx1MDVkOVx1MDVkZiB7ZG9uZ2xl
fSBcdTA1ZDlcdTA1ZTk6IHt2YWx1ZX0uIFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNSBcdTA1ZDJc
dTA1ZDVcdTA1ZDFcdTA1ZDQgXHUwNWQ1XHUwNWQwXHUwNWQ1XHUwNWVhXHUwNWQ0IFx1MDVkMFx1
MDVkNVx1MDVlOFx1MDVkOVx1MDVkOVx1MDVlMFx1MDVkOFx1MDVlNlx1MDVkOVx1MDVkNCBcdTA1
ZDFcdTA1ZGJcdTA1ZGMgXHUwNWQ0XHUwNWU2XHUwNWUyXHUwNWQzXHUwNWQ5XHUwNWRkLiIsCiAg
ICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRl
eHQiOiAiXHUwNWRlXHUwNWQzXHUwNWQ1XHUwNWQzIFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZGVc
dTA1ZThcdTA1ZDdcdTA1ZTcgXHUwNWQxXHUwNWUxXHUwNWU4XHUwNWQ4LCBcdTA1ZDdcdTA1ZDZc
dTA1ZDVcdTA1ZTggXHUwNWRjLUJCIFx1MDVkNVx1MDVkY1x1MDVkN1x1MDVlNSBcIlx1MDVkNFx1
MDVkMVx1MDVkMFwiLiBcdTA1ZDBcdTA1ZDdcdTA1ZThcdTA1ZDkgXHUwNWQ0XHUwNWQ0XHUwNWU3
XHUwNWRjXHUwNWQ4XHUwNWQ0IFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkMyBcdTA1ZDBcdTA1ZWEg
XHUwNWQ0XHUwNWRlXHUwNWU4XHUwNWQ3XHUwNWU3LiBcdTA1ZDBcdTA1ZGQgXHUwNWQ0XHUwNWQw
XHUwNWQ1XHUwNWQxXHUwNWQzXHUwNWRmIDEwMCUsIFx1MDVlOFx1MDVlOVx1MDVkNVx1MDVkZCBc
dTA1ZDVcdTA1ZDRcdTA1ZGVcdTA1ZTlcdTA1ZGEuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQi
CiAgICAgICAgfQogICAgICBdLAogICAgICAiZmluaXNoIjogWwogICAgICAgIHsKICAgICAgICAg
ICJ0ZXh0IjogIlx1MDVlMFx1MDVlYVx1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUw
NWQ1XHUwNWRjXHUwNWRjXHUwNWQ0IFx1MDVkZS17bWljfSBcdTA1ZDVcdTA1ZDRcdTA1ZDdcdTA1
ZDZcdTA1ZTggXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZGNcdTA1
ZTRcdTA1ZDNcdTA1ZDlcdTA1ZGQgXHUwNWRjXHUwNWU0XHUwNWUwXHUwNWQ5IFx1MDVkNFx1MDVk
MVx1MDVkM1x1MDVkOVx1MDVlN1x1MDVkNCBcdTA1ZDRcdTA1ZDFcdTA1ZDBcdTA1ZDQuIiwKICAg
ICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfQogICAgICBdCiAgICB9LAogICAgewogICAg
ICAiaWQiOiAiYTA5LWRvbmdsZS1wbGFjZW1lbnQiLAogICAgICAic3RhZ2UiOiA1LAogICAgICAi
dGl0bGUiOiAiXHUwNWRlXHUwNWQ5XHUwNWU3XHUwNWQ1XHUwNWRkIFx1MDVkNFx1MDVkM1x1MDVk
NVx1MDVlMFx1MDVkMlx1MDVkYzogXHUwNWQ5XHUwNWU5XHUwNWQ5XHUwNWU4XHUwNWQ1XHUwNWVh
IFx1MDVkMS1CQiBcdTA1ZGVcdTA1ZDVcdTA1ZGMgXHUwNWRiXHUwNWQxXHUwNWRjIFx1MDVkZVx1
MDVkMFx1MDVlOFx1MDVkOVx1MDVkYSIsCiAgICAgICJ3aHkiOiAiXHUwNWQ0XHUwNWRlXHUwNWQ3
XHUwNWU5XHUwNWQxIFx1MDVkN1x1MDVkNVx1MDVlMVx1MDVkZCBcdTA1ZDVcdTA1ZGVcdTA1ZThc
dTA1ZTJcdTA1ZDlcdTA1ZTkgMi40IEdIei4gXHUwNWRlXHUwNWQ1XHUwNWQzXHUwNWQzIFx1MDVk
Ylx1MDVkZVx1MDVkNCBcdTA1ZGJcdTA1ZDFcdTA1ZGMgVVNCIFx1MDVkZVx1MDVkMFx1MDVlOFx1
MDVkOVx1MDVkYSBcdTA1ZTlcdTA1ZGVcdTA1ZDVcdTA1ZTZcdTA1ZDlcdTA1ZDAgXHUwNWQwXHUw
NWVhIHtkb25nbGV9IFx1MDVkZVx1MDVkNFx1MDVlNlx1MDVkYyBcdTA1ZGVcdTA1ZDVcdTA1ZTFc
dTA1ZDlcdTA1ZTMuIiwKICAgICAgIm1vZGUiOiAicmFkaW8iLAogICAgICAicmVjb3JkIjogdHJ1
ZSwKICAgICAgInNldHRsZV9zIjogNSwKICAgICAgImdlYXIiOiBbCiAgICAgICAgIlx1MDVlMVx1
MDVkNVx1MDVkY1x1MDVkY1x1MDVlYSBMaVBvIFx1MDVlN1x1MDVkOFx1MDVlMFx1MDVkNCIsCiAg
ICAgICAgIlx1MDVlMVx1MDVlOFx1MDVkOCBcdTA1ZGVcdTA1ZDNcdTA1ZDlcdTA1ZDNcdTA1ZDQi
LAogICAgICAgICJcdTA1ZGJcdTA1ZDFcdTA1ZGMgVVNCIFx1MDVkZVx1MDVkMFx1MDVlOFx1MDVk
OVx1MDVkYSAxIFx1MDVkZVx1MDVkOFx1MDVlOCIKICAgICAgXSwKICAgICAgInNldHVwIjogWwog
ICAgICAgICJ7bWljfSBcdTA1ZTJcdTA1ZGMgXHUwNWUxXHUwNWQ1XHUwNWRjXHUwNWRjXHUwNWVh
IExpUG8sIDEwIFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZGUte2RvbmdsZX0sIFx1MDVlN1x1MDVk
NSBcdTA1ZThcdTA1ZDBcdTA1ZDlcdTA1ZDlcdTA1ZDQuIgogICAgICBdLAogICAgICAicGFyYW1z
IjogewogICAgICAgICJsaW5rIjogImVzcG5vdyIsCiAgICAgICAgInNyYyI6ICJ0b25lIiwKICAg
ICAgICAicmF0ZSI6IDE2MDAwLAogICAgICAgICJjb2RlYyI6ICJhZHBjbSIsCiAgICAgICAgImZy
YW1lX21zIjogMjAsCiAgICAgICAgInR4cHdyIjogOCwKICAgICAgICAiY2giOiA2CiAgICAgIH0s
CiAgICAgICJzd2VlcCI6IG51bGwsCiAgICAgICJtYW51YWxfc3dlZXAiOiB7CiAgICAgICAgImZp
ZWxkIjogIm5vdGVzIiwKICAgICAgICAidmFsdWVzIjogWwogICAgICAgICAgIlVTQiBcdTA1ZDlc
dTA1ZTlcdTA1ZDlcdTA1ZTgiLAogICAgICAgICAgIlx1MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZGVc
dTA1ZDBcdTA1ZThcdTA1ZDlcdTA1ZGEgMSBcdTA1ZGVcdTA1ZDhcdTA1ZTgiCiAgICAgICAgXQog
ICAgICB9LAogICAgICAic3RlcF9zIjogMjAsCiAgICAgICJzaWduYWwiOiAibm9uZSIsCiAgICAg
ICJtZXRyaWNzIjogWwogICAgICAgICJyc3NpX2F2ZyIsCiAgICAgICAgInJzc2lfbWluIiwKICAg
ICAgICAibG9zc19wY3QiLAogICAgICAgICJkcm9wb3V0cyIKICAgICAgXSwKICAgICAgIm1hbnVh
bCI6IFsKICAgICAgICAibm90ZXMiCiAgICAgIF0sCiAgICAgICJwcmVwIjogWwogICAgICAgIHsK
ICAgICAgICAgICJ0ZXh0IjogIlx1MDVlMFx1MDVlYVx1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWRi
XHUwNWQxXHUwNWRjIFx1MDVkNC1VU0IgXHUwNWRlLXttaWN9LiIsCiAgICAgICAgICAid2FpdCI6
ICJtaWNfdXNiX29mZiIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1
MDVlMFx1MDVlYVx1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IFx1
MDVkZS17bWljfSAoXHUwNWQwXHUwNWRkIFx1MDVkZVx1MDVkN1x1MDVkNVx1MDVkMVx1MDVlOCku
IiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAg
ICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDFcdTA1ZTggXHUwNWUxXHUwNWQ1XHUwNWRjXHUwNWRjXHUw
NWVhIExpUG8gXHUwNWQ4XHUwNWUyXHUwNWQ1XHUwNWUwXHUwNWQ0IChcdTA1ZGVcdTA1ZTJcdTA1
ZGMgMy44IFYpIFx1MDVkYy17bWljfTogXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVkYy1C
QVQrLCBcdTA1ZTlcdTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWRjLUJBVFx1MjIxMi4iLAogICAgICAg
ICAgIndhaXQiOiAibWljX2xpbmsiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4
dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWQwXHUwNWUwXHUwNWQ4XHUw
NWUwXHUwNWQ0IFx1MDVkNFx1MDVkN1x1MDVkOVx1MDVlNlx1MDVkNVx1MDVlMFx1MDVkOVx1MDVl
YSBcdTA1ZGVcdTA1ZDdcdTA1ZDVcdTA1ZDFcdTA1ZThcdTA1ZWEgXHUwNWRjLXttaWN9IChcdTA1
ZGVcdTA1ZDdcdTA1ZDFcdTA1ZTggVS5GTCBcdTA1ZGNcdTA1ZDdcdTA1ZDVcdTA1ZTUgXHUwNWUy
XHUwNWQzIFx1MDVkNFx1MDVlMVx1MDVkNVx1MDVlMykuIiwKICAgICAgICAgICJ3YWl0IjogIm5l
eHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDVcdTA1ZDNc
dTA1ZDAgXHUwNWU5XHUwNWQyXHUwNWRkIFx1MDVkYy17ZG9uZ2xlfSBcdTA1ZGVcdTA1ZDdcdTA1
ZDVcdTA1ZDFcdTA1ZThcdTA1ZWEgXHUwNWQwXHUwNWUwXHUwNWQ4XHUwNWUwXHUwNWQ0IFx1MDVk
N1x1MDVkOVx1MDVlNlx1MDVkNVx1MDVlMFx1MDVkOVx1MDVlYSwgXHUwNWUyXHUwNWQ1XHUwNWRl
XHUwNWQzXHUwNWVhIFx1MDVkMFx1MDVlMFx1MDVkYlx1MDVkOVx1MDVlYS4gXHUwNWQ0XHUwNWQ5
XHUwNWQwIFx1MDVlMFx1MDVlOVx1MDVkMFx1MDVlOFx1MDVlYSBcdTA1ZGVcdTA1ZDdcdTA1ZDVc
dTA1ZDFcdTA1ZThcdTA1ZWEgXHUwNWQxXHUwNWRiXHUwNWRjIFx1MDVkNFx1MDVkMVx1MDVkM1x1
MDVkOVx1MDVlN1x1MDVkNVx1MDVlYS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAg
ICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVlMFx1MDVkNyBcdTA1
ZDBcdTA1ZWEge21pY30gMTAgXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkZS17ZG9uZ2xlfSwgXHUw
NWQxXHUwNWQyXHUwNWQ1XHUwNWQxXHUwNWQ0IDEgXHUwNWRlXHUwNWQ4XHUwNWU4LCBcdTA1ZTdc
dTA1ZDUgXHUwNWU4XHUwNWQwXHUwNWQ5XHUwNWQ5XHUwNWQ0LiB7ZG9uZ2xlfSBcdTA1ZGNcdTA1
ZDAgXHUwNWQ2XHUwNWQ2LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAg
ICAgXSwKICAgICAgImVhY2giOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRl
XHUwNWQ5XHUwNWU3XHUwNWQ1XHUwNWRkIHtkb25nbGV9IFx1MDVkMVx1MDVlNlx1MDVlMlx1MDVk
MyBcdTA1ZDRcdTA1ZDZcdTA1ZDQ6IHt2YWx1ZX0uIFx1MDVkMVx1MDVlNlx1MDVlMlx1MDVkMyBc
Ilx1MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZGVcdTA1ZDBcdTA1ZThcdTA1ZDlcdTA1ZGFcIjogXHUw
NWUwXHUwNWVhXHUwNWU3IFx1MDVkMFx1MDVlYSB7ZG9uZ2xlfSwgXHUwNWQ3XHUwNWQxXHUwNWU4
IFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNSBcdTA1ZGNcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWRl
XHUwNWQwXHUwNWU4XHUwNWQ5XHUwNWRhIDEgXHUwNWRlXHUwNWQ4XHUwNWU4LCBcdTA1ZDRcdTA1
ZTBcdTA1ZDcgXHUwNWQwXHUwNWQ1XHUwNWVhXHUwNWQ1IFx1MDVkZVx1MDVkNVx1MDVkMlx1MDVk
MVx1MDVkNCwgXHUwNWQ1XHUwNWQ3XHUwNWRiXHUwNWQ0IDEwIFx1MDVlOVx1MDVlMFx1MDVkOVx1
MDVkNVx1MDVlYS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAg
IHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVkZVx1MDVlYVx1MDVkZiBcdTA1ZTkte2Rv
bmdsZX0gXHUwNWQ5XHUwNWU5XHUwNWRlXHUwNWUyIFx1MDVkMFx1MDVlYSB7bWljfS4iLAogICAg
ICAgICAgIndhaXQiOiAibWljX2xpbmsiCiAgICAgICAgfQogICAgICBdLAogICAgICAiZmluaXNo
IjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVkN1x1MDVkNlx1MDVl
OCBcdTA1ZDBcdTA1ZWEge2RvbmdsZX0gXHUwNWQ5XHUwNWU5XHUwNWQ5XHUwNWU4XHUwNWQ1XHUw
NWVhIFx1MDVkYy1CQiBcdTA1ZDBcdTA1ZGQgXHUwNWVhXHUwNWU4XHUwNWU2XHUwNWQ0LCBcdTA1
ZDVcdTA1ZDRcdTA1ZGVcdTA1ZWFcdTA1ZGYgXHUwNWU5XHUwNWQ5XHUwNWQ1XHUwNWU0XHUwNWQ5
XHUwNWUyLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewog
ICAgICAgICAgInRleHQiOiAiXHUwNWUwXHUwNWVhXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZDRc
dTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZDQgXHUwNWRlLXttaWN9IFx1MDVkNVx1MDVkNFx1
MDVkN1x1MDVkNlx1MDVlOCBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IFx1
MDVkY1x1MDVlNFx1MDVkM1x1MDVkOVx1MDVkZCBcdTA1ZGNcdTA1ZTRcdTA1ZTBcdTA1ZDkgXHUw
NWQ0XHUwNWQxXHUwNWQzXHUwNWQ5XHUwNWU3XHUwNWQ0IFx1MDVkNFx1MDVkMVx1MDVkMFx1MDVk
NC4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJu
ZWVkc19nZWFyIjogIlx1MDVkYlx1MDVkMVx1MDVkYyBVU0IgXHUwNWRlXHUwNWQwXHUwNWU4XHUw
NWQ5XHUwNWRhIDEgXHUwNWRlJyIKICAgIH0sCiAgICB7CiAgICAgICJpZCI6ICJiMDEtYnJvd25v
dXQtc3dlZXAiLAogICAgICAic3RhZ2UiOiA2LAogICAgICAidGl0bGUiOiAiXHUwNWRlXHUwNWVh
XHUwNWQ3IFx1MDVlMVx1MDVkNVx1MDVkY1x1MDVkY1x1MDVkNCBcdTA1ZDlcdTA1ZDVcdTA1ZThc
dTA1ZDM6IDQuMiBcdTA1ZTJcdTA1ZDMgMi44IFYiLAogICAgICAid2h5IjogIlx1MDVkMFx1MDVk
OVx1MDVlNFx1MDVkNCBcdTA1ZDRcdTA1ZDBcdTA1ZDVcdTA1ZDNcdTA1ZDlcdTA1ZDUgXHUwNWQ1
XHUwNWQ0XHUwNWU3XHUwNWQ5XHUwNWU5XHUwNWQ1XHUwNWU4IFx1MDVkZVx1MDVlYVx1MDVkN1x1
MDVkOVx1MDVkY1x1MDVkOVx1MDVkZCBcdTA1ZGNcdTA1ZDRcdTA1ZDlcdTA1ZTRcdTA1ZDJcdTA1
ZTIgXHUwNWQ1XHUwNWQwXHUwNWQ5XHUwNWU0XHUwNWQ0IFx1MDVkNFx1MDVkY1x1MDVkNVx1MDVk
NyBcdTA1ZGVcdTA1ZWFcdTA1ZDBcdTA1ZTRcdTA1ZTEuIFx1MDVlN1x1MDVkNVx1MDVkMVx1MDVl
MiBcdTA1ZGVcdTA1ZWFcdTA1ZDcgXHUwNWUwXHUwNWQ5XHUwNWVhXHUwNWQ1XHUwNWU3IFx1MDVk
NVx1MDVlMFx1MDVlNFx1MDVkNyBcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZDQgXHUwNWU5
XHUwNWQ5XHUwNWRlXHUwNWQ1XHUwNWU5XHUwNWQ5LiIsCiAgICAgICJtb2RlIjogInBvd2VyIiwK
ICAgICAgInJlY29yZCI6IHRydWUsCiAgICAgICJzZXR0bGVfcyI6IDE1LAogICAgICAiZ2VhciI6
IFsKICAgICAgICAiXHUwNWUxXHUwNWU0XHUwNWU3IiwKICAgICAgICAiXHUwNWRlXHUwNWQ1XHUw
NWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgKFx1MDVkNlx1MDVlOFx1MDVkZCki
LAogICAgICAgICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1
ZTggQiAoXHUwNWRlXHUwNWVhXHUwNWQ3KSIKICAgICAgXSwKICAgICAgInNldHVwIjogWwogICAg
ICAgICJcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUwNWQzXHUwNWU4XHUwNWRhIFx1MDVkZVx1MDVkNVx1
MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBLCBcdTA1ZGVcdTA1ZDVcdTA1ZGNc
dTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiBcdTA1ZTJcdTA1ZGMgXHUwNWQ0XHUwNWU0
XHUwNWQzXHUwNWQ5XHUwNWRkLCB7ZG9uZ2xlfSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWQwXHUw
NWQ3XHUwNWQzLiIKICAgICAgXSwKICAgICAgInBhcmFtcyI6IHsKICAgICAgICAibGluayI6ICJl
c3Bub3ciLAogICAgICAgICJzcmMiOiAidG9uZSIsCiAgICAgICAgInJhdGUiOiAxNjAwMCwKICAg
ICAgICAiY29kZWMiOiAiYWRwY20iLAogICAgICAgICJmcmFtZV9tcyI6IDIwLAogICAgICAgICJ0
eHB3ciI6IDIwLAogICAgICAgICJjcHUiOiAyNDAKICAgICAgfSwKICAgICAgInN3ZWVwIjogbnVs
bCwKICAgICAgIm1hbnVhbF9zd2VlcCI6IHsKICAgICAgICAiZmllbGQiOiAiViIsCiAgICAgICAg
InZhbHVlcyI6IFsKICAgICAgICAgIDQuMiwKICAgICAgICAgIDMuOSwKICAgICAgICAgIDMuNywK
ICAgICAgICAgIDMuNSwKICAgICAgICAgIDMuNCwKICAgICAgICAgIDMuMywKICAgICAgICAgIDMu
MiwKICAgICAgICAgIDMuMSwKICAgICAgICAgIDMsCiAgICAgICAgICAyLjksCiAgICAgICAgICAy
LjgKICAgICAgICBdCiAgICAgIH0sCiAgICAgICJzdGVwX3MiOiAxNSwKICAgICAgInNpZ25hbCI6
ICJub25lIiwKICAgICAgIm1ldHJpY3MiOiBbCiAgICAgICAgImxvc3NfcGN0IiwKICAgICAgICAi
ZHJvcG91dHMiLAogICAgICAgICJzbnJfZGIiLAogICAgICAgICJ0aGRfcGN0IiwKICAgICAgICAi
dGVtcF9jIiwKICAgICAgICAicnNzaV9hdmciCiAgICAgIF0sCiAgICAgICJtYW51YWwiOiBbCiAg
ICAgICAgIlYiLAogICAgICAgICJtQV9hdmciLAogICAgICAgICJub3RlcyIKICAgICAgXSwKICAg
ICAgInByZXAiOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRiXHUwNWQxXHUw
NWQ0IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUw
NWUxXHUwNWU0XHUwNWU3IChPVVRQVVQgT0ZGKS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIK
ICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkYlx1MDVkNVx1MDVk
NVx1MDVkZiBcdTA1ZDFcdTA1ZTFcdTA1ZTRcdTA1ZTcgMy45MCBWIFx1MDVkNVx1MDVkNFx1MDVk
Mlx1MDVkMVx1MDVkY1x1MDVlYSBcdTA1ZDZcdTA1ZThcdTA1ZGQgMC41MCBBLiIsCiAgICAgICAg
ICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAi
XHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEE6IFx1MDVk
N1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWRjXHUwNWU5XHUwNWU3
XHUwNWUyIG1BLCBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1
MDVkY1x1MDVlOVx1MDVlN1x1MDVlMiBDT00uIFx1MDVkN1x1MDVkNVx1MDVkMlx1MDVkNCBcdTA1
ZTJcdTA1ZGMgbUEgREMuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAg
ICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQwXHUwNWQz
XHUwNWQ1XHUwNWRkIFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKCspIFx1
MDVkMFx1MDVkYyBcdTA1ZTlcdTA1ZTdcdTA1ZTIgbUEgXHUwNWU5XHUwNWRjIFx1MDVkZVx1MDVk
NVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBLiIsCiAgICAgICAgICAid2Fp
dCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ3
XHUwNWQ1XHUwNWQ4IFx1MDVkZS1DT00gXHUwNWU5XHUwNWRjIFx1MDVkZVx1MDVkNVx1MDVkY1x1
MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIFx1MDVkMFx1MDVkYyBcdTA1ZTRcdTA1ZDMg
QkFUKyBcdTA1ZDFcdTA1ZDJcdTA1ZDEge21pY30uIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQi
CiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1
ZDggXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1
ZTRcdTA1ZTcgKFx1MjIxMikgXHUwNWQwXHUwNWRjIFx1MDVlNFx1MDVkMyBCQVRcdTIyMTIgXHUw
NWQxXHUwNWQyXHUwNWQxIHttaWN9LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAg
IH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4
XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEI6IFx1MDVkN1x1MDVkNVx1MDVkMlx1MDVkNCBcdTA1
ZTJcdTA1ZGMgViBEQy4gXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkMFx1MDVkM1x1MDVkNVx1MDVk
ZCBcdTA1ZTJcdTA1ZGMgQkFUKywgXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVlOVx1MDVkN1x1MDVk
NVx1MDVlOCBcdTA1ZTJcdTA1ZGMgQkFUXHUyMjEyIFx1MDVlOVx1MDVkYyB7bWljfS4iLAogICAg
ICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0
IjogIlx1MDVkNVx1MDVkM1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUw
NWQ0XHUwNWQ3XHUwNWVhXHUwNWQ1XHUwNWRhIFx1MDVkZVx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1
ZDBcdTA1ZWEge21pY30gXHUwNWRjLUJCLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IiwKICAg
ICAgICAgICJjYWJsZSI6ICJjdXQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4
dCI6ICJcdTA1ZDRcdTA1ZDNcdTA1ZGNcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1
MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBPTikuIFx1
MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIFx1MDVlNlx1
MDVlOFx1MDVkOVx1MDVkYSBcdTA1ZGNcdTA1ZDRcdTA1ZThcdTA1ZDBcdTA1ZDVcdTA1ZWEgMy44
NSBcdTA1ZTJcdTA1ZDMgMy45NSBWLiIsCiAgICAgICAgICAid2FpdCI6ICJtaWNfdXNiX29uIiwK
ICAgICAgICAgICJjYWJsZSI6ICJjdXQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAi
dGV4dCI6ICJcdTA1ZDRcdTA1ZDNcdTA1ZGNcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVl
Nlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKE9VVFBVVCBPTiku
IFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBCIFx1MDVl
Nlx1MDVlOFx1MDVkOVx1MDVkYSBcdTA1ZGNcdTA1ZDRcdTA1ZThcdTA1ZDBcdTA1ZDVcdTA1ZWEg
My44NSBcdTA1ZTJcdTA1ZDMgMy45NSBWLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IiwKICAg
ICAgICAgICJjYWJsZSI6ICJyZWd1bGFyIgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAg
InRleHQiOiAiXHUwNWQ0XHUwNWUwXHUwNWQ3IFx1MDVkMFx1MDVlYSB7bWljfSAxIFx1MDVkZVx1
MDVkOFx1MDVlOCBcdTA1ZGUte2RvbmdsZX0sIFx1MDVlOVx1MDVlMFx1MDVkOVx1MDVkNFx1MDVk
ZCBcdTA1ZTJcdTA1ZGMgXHUwNWQ0XHUwNWU5XHUwNWQ1XHUwNWRjXHUwNWQ3XHUwNWRmLCBcdTA1
ZDFcdTA1ZGNcdTA1ZDkgXHUwNWQ3XHUwNWU0XHUwNWU2XHUwNWQ5XHUwNWRkIFx1MDVkMVx1MDVk
OVx1MDVlMFx1MDVkOVx1MDVkNFx1MDVkZC4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAg
ICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVlOFx1MDVlNyBcdTA1ZDlc
dTA1ZThcdTA1ZDlcdTA1ZDNcdTA1ZDQsIFx1MDVlNlx1MDVlMlx1MDVkMyBcdTA1ZDBcdTA1ZDdc
dTA1ZThcdTA1ZDkgXHUwNWU2XHUwNWUyXHUwNWQzLiBcdTA1ZDBcdTA1ZGQge21pY30gXHUwNWQ0
XHUwNWVhXHUwNWQwXHUwNWU0XHUwNWUxLCBcdTA1ZThcdTA1ZTlcdTA1ZDVcdTA1ZGQgXHUwNWQx
XHUwNWQ0XHUwNWUyXHUwNWU4XHUwNWQ1XHUwNWVhIFx1MDVkNVx1MDVkNFx1MDVlMlx1MDVkY1x1
MDVkNCBcdTA1ZGMtMy45MCBWIFx1MDVkY1x1MDVlNFx1MDVlMFx1MDVkOSBcdTA1ZGJcdTA1ZGMg
XHUwNWQzXHUwNWQxXHUwNWU4IFx1MDVkMFx1MDVkN1x1MDVlOC4iLAogICAgICAgICAgIndhaXQi
OiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJlYWNoIjogWwogICAgICAgIHsKICAg
ICAgICAgICJ0ZXh0IjogIlx1MDVkYlx1MDVkNVx1MDVkNVx1MDVkZiBcdTA1ZDBcdTA1ZWEgXHUw
NWQ0XHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVkYlx1MDVkYSBcdTA1ZTlcdTA1ZGVcdTA1ZDVcdTA1
ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiBcdTA1ZGVcdTA1ZThcdTA1ZDBcdTA1
ZDQge3ZhbHVlfSBWIChcdTAwYjEwLjAyKS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAg
ICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkMVx1MDVkNlx1MDVkZVx1
MDVkZiBcdTA1ZDRcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDhcdTA1ZDQgXHUwNWQ0XHUwNWUxXHUw
NWVhXHUwNWRiXHUwNWRjIFx1MDVlMlx1MDVkYyBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1
ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZDVcdTA1ZDZcdTA1ZGJcdTA1ZDVcdTA1ZTggXHUw
NWUyXHUwNWU4XHUwNWRhIFx1MDVkZVx1MDVkZVx1MDVkNVx1MDVlNlx1MDVlMi4gXHUwNWQxXHUw
NWUxXHUwNWQ1XHUwNWUzIFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkMyBcdTA1ZDBcdTA1ZDVcdTA1
ZWFcdTA1ZDUgKG1BKSBcdTA1ZDVcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWRlXHUwNWVhXHUwNWQ3
IFx1MDVkZVx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBC
IChWKS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAg
ICJmaW5pc2giOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWQ3XHUw
NWQ2XHUwNWU4IFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUwNWRjLTMu
OTAgVi4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0KICAgIH0s
CiAgICB7CiAgICAgICJpZCI6ICJiMDItbGlwby1zYWciLAogICAgICAic3RhZ2UiOiA2LAogICAg
ICAidGl0bGUiOiAiXHUwNWUxXHUwNWQ1XHUwNWRjXHUwNWRjXHUwNWVhIExpUG8gXHUwNWU3XHUw
NWQ4XHUwNWUwXHUwNWQ0OiBcdTA1ZTlcdTA1ZTdcdTA1ZDlcdTA1ZTJcdTA1ZWEgXHUwNWRlXHUw
NWVhXHUwNWQ3IFx1MDVkMVx1MDVlNFx1MDVlOFx1MDVlNlx1MDVkOSBcdTA1ZTlcdTA1ZDlcdTA1
ZDNcdTA1ZDVcdTA1ZTgiLAogICAgICAid2h5IjogIlx1MDVkY1x1MDVlMVx1MDVkNVx1MDVkY1x1
MDVkY1x1MDVkNCBcdTA1ZTdcdTA1ZDhcdTA1ZTBcdTA1ZDQgXHUwNWQ5XHUwNWU5IFx1MDVkNFx1
MDVlYVx1MDVlMFx1MDVkMlx1MDVkM1x1MDVkNVx1MDVlYSBcdTA1ZTRcdTA1ZTBcdTA1ZDlcdTA1
ZGVcdTA1ZDlcdTA1ZWEsIFx1MDVkNVx1MDVlNFx1MDVlOFx1MDVlNlx1MDVkOSBcdTA1ZTlcdTA1
ZDlcdTA1ZDNcdTA1ZDVcdTA1ZTggXHUwNWRlXHUwNWQ1XHUwNWU4XHUwNWQ5XHUwNWQzXHUwNWQ5
XHUwNWRkIFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZGVcdTA1ZWFcdTA1ZDcgXHUwNWRjXHUwNWU4
XHUwNWQyXHUwNWUyLiBcdTA1ZGVcdTA1ZThcdTA1ZDBcdTA1ZDQgXHUwNWQwXHUwNWRkIFx1MDVk
NFx1MDVlMVx1MDVkNVx1MDVkY1x1MDVkY1x1MDVkNCBcdTA1ZTlcdTA1ZDFcdTA1ZDdcdTA1ZThc
dTA1ZTBcdTA1ZDUgXHUwNWVhXHUwNWQwXHUwNWVhXHUwNWQ3XHUwNWRjIFx1MDVkMFx1MDVlYSBc
dTA1ZDRcdTA1ZGNcdTA1ZDVcdTA1ZDcgXHUwNWQxXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IFx1
MDVkMlx1MDVkMVx1MDVkNVx1MDVkNC4iLAogICAgICAibW9kZSI6ICJwb3dlciIsCiAgICAgICJy
ZWNvcmQiOiB0cnVlLAogICAgICAic2V0dGxlX3MiOiA1LAogICAgICAiZ2VhciI6IFsKICAgICAg
ICAiXHUwNWUxXHUwNWQ1XHUwNWRjXHUwNWRjXHUwNWVhIExpUG8gXHUwNWU3XHUwNWQ4XHUwNWUw
XHUwNWQ0IiwKICAgICAgICAiXHUwNWUxXHUwNWU3XHUwNWQ1XHUwNWU0ICsgXHUwNWU0XHUwNWU4
XHUwNWQ1XHUwNWQxIiwKICAgICAgICAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUw
NWRlXHUwNWQ4XHUwNWU4IEIgKFx1MDVkZVx1MDVlYVx1MDVkNykiCiAgICAgIF0sCiAgICAgICJz
ZXR1cCI6IFsKICAgICAgICAie21pY30gXHUwNWUyXHUwNWRjIFx1MDVlMVx1MDVkNVx1MDVkY1x1
MDVkY1x1MDVlYSBMaVBvLCBcdTA1ZTFcdTA1ZTdcdTA1ZDVcdTA1ZTQgXHUwNWQ1XHUwNWRlXHUw
NWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIgXHUwNWUyXHUwNWRjIFx1
MDVkNFx1MDVlNFx1MDVkM1x1MDVkOVx1MDVkZCwge2RvbmdsZX0gXHUwNWRlXHUwNWQ4XHUwNWU4
IFx1MDVkMFx1MDVkN1x1MDVkMy4iCiAgICAgIF0sCiAgICAgICJwYXJhbXMiOiB7CiAgICAgICAg
ImxpbmsiOiAiZXNwbm93IiwKICAgICAgICAic3JjIjogInRvbmUiLAogICAgICAgICJyYXRlIjog
MTYwMDAsCiAgICAgICAgImNvZGVjIjogImFkcGNtIiwKICAgICAgICAiZnJhbWVfbXMiOiAyMCwK
ICAgICAgICAiY3B1IjogMjQwCiAgICAgIH0sCiAgICAgICJzd2VlcCI6IHsKICAgICAgICAia2V5
IjogInR4cHdyIiwKICAgICAgICAidmFsdWVzIjogWwogICAgICAgICAgOCwKICAgICAgICAgIDE0
LAogICAgICAgICAgMjAKICAgICAgICBdCiAgICAgIH0sCiAgICAgICJzdGVwX3MiOiAyMCwKICAg
ICAgInNpZ25hbCI6ICJub25lIiwKICAgICAgIm1ldHJpY3MiOiBbCiAgICAgICAgImxvc3NfcGN0
IiwKICAgICAgICAiZHJvcG91dHMiLAogICAgICAgICJkcm9wb3V0X21heF9tcyIKICAgICAgXSwK
ICAgICAgIm1hbnVhbCI6IFsKICAgICAgICAiViIsCiAgICAgICAgIlZfc2FnIiwKICAgICAgICAi
bm90ZXMiCiAgICAgIF0sCiAgICAgICJwcmVwIjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0
IjogIlx1MDVkYlx1MDVkMVx1MDVkNCBcdTA1ZDBcdTA1ZWEgXHUwNWQ5XHUwNWU2XHUwNWQ5XHUw
NWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNyBcdTA1ZDVcdTA1ZTBcdTA1ZWFcdTA1
ZTcgXHUwNWQwXHUwNWVhIFx1MDVkN1x1MDVkNVx1MDVkOFx1MDVkOSBcdTA1ZDRcdTA1ZTFcdTA1
ZTRcdTA1ZTcgXHUwNWQ1XHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4
XHUwNWU4IEEgXHUwNWRlLXttaWN9LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAg
IH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVl
MVx1MDVkNVx1MDVkY1x1MDVkY1x1MDVlYSBMaVBvIChcdTA1ZThcdTA1ZTlcdTA1ZDVcdTA1ZGQg
XHUwNWQxXHUwNWQ0XHUwNWUyXHUwNWU4XHUwNWQ1XHUwNWVhIFx1MDVkM1x1MDVkMlx1MDVkZCBc
dTA1ZDUtbUFoKTogXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVkYy1CQVQrLCBcdTA1ZTlc
dTA1ZDdcdTA1ZDVcdTA1ZTggXHUwNWRjLUJBVFx1MjIxMiBcdTA1ZTlcdTA1ZGMge21pY30uIiwK
ICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAi
dGV4dCI6ICJcdTA1ZDVcdTA1ZDNcdTA1ZDAgXHUwNWU5XHUwNWQ0XHUwNWRiXHUwNWQxXHUwNWRj
IFx1MDVkNFx1MDVkN1x1MDVlYVx1MDVkNVx1MDVkYSBcdTA1ZGVcdTA1ZDdcdTA1ZDFcdTA1ZTgg
XHUwNWQwXHUwNWVhIHttaWN9IFx1MDVkYy1CQi4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIs
CiAgICAgICAgICAiY2FibGUiOiAiY3V0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAg
InRleHQiOiAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4
IEI6IFx1MDVkN1x1MDVkNVx1MDVkMlx1MDVkNCBcdTA1ZTJcdTA1ZGMgViBEQy4gXHUwNWQ3XHUw
NWQ1XHUwNWQ4IFx1MDVkMFx1MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZTJcdTA1ZGMgQkFUKywgXHUw
NWQ3XHUwNWQ1XHUwNWQ4IFx1MDVlOVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZTJcdTA1ZGMgQkFU
XHUyMjEyIFx1MDVlOVx1MDVkYyB7bWljfS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAg
ICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNFx1MDVlMFx1MDVkNyBc
dTA1ZDBcdTA1ZWEge21pY30gMSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWRlLXtkb25nbGV9LCBc
dTA1ZTlcdTA1ZTBcdTA1ZDlcdTA1ZDRcdTA1ZGQgXHUwNWUyXHUwNWRjIFx1MDVkNFx1MDVlOVx1
MDVkNVx1MDVkY1x1MDVkN1x1MDVkZiwgXHUwNWQxXHUwNWRjXHUwNWQ5IFx1MDVkN1x1MDVlNFx1
MDVlNlx1MDVkOVx1MDVkZCBcdTA1ZDFcdTA1ZDlcdTA1ZTBcdTA1ZDlcdTA1ZDRcdTA1ZGQuIiwK
ICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAi
dGV4dCI6ICJcdTA1ZTRcdTA1ZThcdTA1ZDVcdTA1ZDEgXHUwNWQ0XHUwNWUxXHUwNWU3XHUwNWQ1
XHUwNWU0IFx1MDVkMVx1MDVlMlx1MDVlOFx1MDVkNVx1MDVlNSAxOiBcdTA1ZDRcdTA1ZTdcdTA1
ZTZcdTA1ZDQgXHUwNWUyXHUwNWRjIEJBVCssIFx1MDVlYVx1MDVlNFx1MDVlMVx1MDVlMFx1MDVk
OVx1MDVlYSBcdTA1ZDRcdTA1ZDBcdTA1ZDNcdTA1ZGVcdTA1ZDQgXHUwNWUyXHUwNWRjIEJBVFx1
MjIxMi4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAg
ICAgICAgICJ0ZXh0IjogIlx1MDVlMlx1MDVlOFx1MDVkNVx1MDVlNSAxOiBEQyBjb3VwbGluZywg
MSBWL2Rpdi4gXHUwNWU2XHUwNWQ5XHUwNWU4IFx1MDVkNFx1MDVkNlx1MDVkZVx1MDVkZjogMiBt
cy9kaXYuIFx1MDVkOFx1MDVlOFx1MDVkOVx1MDVkMlx1MDVlODogRmFsbGluZy4iLAogICAgICAg
ICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJlYWNoIjogWwogICAg
ICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVlN1x1MDVlOFx1MDVkMCBcdTA1ZDBcdTA1ZWEg
XHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIgXHUwNWQ1
XHUwNWQ2XHUwNWRiXHUwNWQ1XHUwNWU4IFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVkNSAoXHUwNWRl
XHUwNWVhXHUwNWQ3IFx1MDVkZVx1MDVlMFx1MDVkNVx1MDVkN1x1MDVkNCwgVikuIiwKICAgICAg
ICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6
ICJcdTA1ZGJcdTA1ZDVcdTA1ZDVcdTA1ZGYgXHUwNWQwXHUwNWVhIFx1MDVlOFx1MDVkZVx1MDVl
YSBcdTA1ZDRcdTA1ZDhcdTA1ZThcdTA1ZDlcdTA1ZDJcdTA1ZTggXHUwNWRjLTAuMDUgViBcdTA1
ZGVcdTA1ZWFcdTA1ZDdcdTA1ZWEgXHUwNWRjXHUwNWRlXHUwNWVhXHUwNWQ3IFx1MDVkNFx1MDVk
Nlx1MDVkNCBcdTA1ZDVcdTA1ZGNcdTA1ZDdcdTA1ZTUgU2luZ2xlLiIsCiAgICAgICAgICAid2Fp
dCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQw
XHUwNWQ3XHUwNWU4XHUwNWQ5IFx1MDVkNFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkOFx1MDVkNCBc
dTA1ZTdcdTA1ZThcdTA1ZDAgXHUwNWQxXHUwNWUxXHUwNWU3XHUwNWQ1XHUwNWU0IFx1MDVkMFx1
MDVlYSBcdTA1ZDRcdTA1ZTBcdTA1ZTdcdTA1ZDVcdTA1ZDNcdTA1ZDQgXHUwNWQ0XHUwNWUwXHUw
NWRlXHUwNWQ1XHUwNWRiXHUwNWQ0IFx1MDVkMVx1MDVkOVx1MDVkNVx1MDVlYVx1MDVlOCBcdTA1
ZDVcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDMgXHUwNWQxLVZfc2FnLiBcdTA1ZDBcdTA1ZGQgXHUw
NWRjXHUwNWQwIFx1MDVlMFx1MDVlYVx1MDVlNFx1MDVlMSwgXHUwNWQ0XHUwNWU3XHUwNWRjXHUw
NWQzIFx1MDVkMFx1MDVlYSBcdTA1ZGVcdTA1ZWFcdTA1ZDcgXHUwNWQ0XHUwNWRlXHUwNWUwXHUw
NWQ1XHUwNWQ3XHUwNWQ0IFx1MDVkNVx1MDVkMVx1MDVkNFx1MDVlMlx1MDVlOFx1MDVkNVx1MDVl
YSBcIlx1MDVkY1x1MDVkMCBcdTA1ZTBcdTA1ZWFcdTA1ZTRcdTA1ZTFcIi4iLAogICAgICAgICAg
IndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0sCiAgICAgICJmaW5pc2giOiBbCiAgICAg
ICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWUwXHUwNWVhXHUwNWU3IFx1MDVkMFx1MDVlYSBc
dTA1ZDRcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZDQgXHUwNWRlLXttaWN9IFx1MDVkNVx1
MDVkNFx1MDVkN1x1MDVkNlx1MDVlOCBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUw
NWU3IFx1MDVkM1x1MDVlOFx1MDVkYSBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1
ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZGNcdTA1ZTRcdTA1ZTBcdTA1ZDkgXHUwNWQ0XHUwNWQxXHUw
NWQzXHUwNWQ5XHUwNWU3XHUwNWQ0IFx1MDVkNFx1MDVkMVx1MDVkMFx1MDVkNC4iLAogICAgICAg
ICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9CiAgICAgIF0KICAgIH0sCiAgICB7CiAgICAgICJp
ZCI6ICJiMDMtY2hhcmdlLWN1cnJlbnQiLAogICAgICAic3RhZ2UiOiA2LAogICAgICAidGl0bGUi
OiAiXHUwNWQ2XHUwNWU4XHUwNWRkIFx1MDVkOFx1MDVlMlx1MDVkOVx1MDVlMFx1MDVkNCBcdTA1
ZDNcdTA1ZThcdTA1ZGEgVVNCIiwKICAgICAgIndoeSI6ICJcdTA1ZGJcdTA1ZGVcdTA1ZDQgXHUw
NWRlXHUwNWQ0XHUwNWU4IHttaWN9IFx1MDVkOFx1MDVkNVx1MDVlMlx1MDVkZiBcdTA1ZTFcdTA1
ZDVcdTA1ZGNcdTA1ZGNcdTA1ZDQsIFx1MDVkNVx1MDVkMFx1MDVkZCBcdTA1ZDRcdTA1ZDhcdTA1
ZTJcdTA1ZDlcdTA1ZTBcdTA1ZDQgXHUwNWRlXHUwNWRiXHUwNWUwXHUwNWQ5XHUwNWUxXHUwNWQ0
IFx1MDVlOFx1MDVlMlx1MDVlOSBcdTA1ZGNcdTA1ZDBcdTA1ZDVcdTA1ZDNcdTA1ZDlcdTA1ZDUg
KFx1MDVkZVx1MDVlOVx1MDVkNVx1MDVkNVx1MDVkOVx1MDVkZCBcdTA1ZDBcdTA1ZWEgXHUwNWU4
XHUwNWU2XHUwNWU0XHUwNWVhIFx1MDVkNFx1MDVlOFx1MDVlMlx1MDVlOSBcdTA1ZGMtbTAxKS4i
LAogICAgICAibW9kZSI6ICJ1c2IiLAogICAgICAicmVjb3JkIjogdHJ1ZSwKICAgICAgInNldHRs
ZV9zIjogMTUsCiAgICAgICJnZWFyIjogWwogICAgICAgICJcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1
ZGNcdTA1ZWEgTGlQbyBcdTA1ZDdcdTA1ZGNcdTA1ZTdcdTA1ZDlcdTA1ZWEgKDMuNiBcdTA1ZTJc
dTA1ZDMgMy44IFYpIiwKICAgICAgICAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUw
NWRlXHUwNWQ4XHUwNWU4IEEgKFx1MDVkNlx1MDVlOFx1MDVkZCkiLAogICAgICAgICJcdTA1ZGVc
dTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiAoXHUwNWRlXHUwNWVh
XHUwNWQ3KSIsCiAgICAgICAgIlx1MDVkYlx1MDVkMVx1MDVkYyBVU0IgXHUwNWU4XHUwNWQyXHUw
NWQ5XHUwNWRjIgogICAgICBdLAogICAgICAic2V0dXAiOiBbCiAgICAgICAgIkxpUG8gXHUwNWQ3
XHUwNWRjXHUwNWU3XHUwNWQ5XHUwNWVhIFx1MDVkM1x1MDVlOFx1MDVkYSBcdTA1ZGVcdTA1ZDVc
dTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZTJcdTA1ZGMgQkFULCB7
bWljfSBcdTA1ZDFcdTA1ZGJcdTA1ZDFcdTA1ZGMgVVNCIFx1MDVlOFx1MDVkMlx1MDVkOVx1MDVk
YyAoXHUwNWRjXHUwNWQwIFx1MDVkNFx1MDVkN1x1MDVlYVx1MDVkNVx1MDVkYSkuIgogICAgICBd
LAogICAgICAicGFyYW1zIjogewogICAgICAgICJsaW5rIjogInVzYiIsCiAgICAgICAgInNyYyI6
ICJtaWMiLAogICAgICAgICJyYXRlIjogMTYwMDAsCiAgICAgICAgImNvZGVjIjogInBjbTE2IiwK
ICAgICAgICAiZ2FpbiI6IDEyLAogICAgICAgICJyYWRpbyI6IDAKICAgICAgfSwKICAgICAgInN3
ZWVwIjogbnVsbCwKICAgICAgInN0ZXBfcyI6IDIwLAogICAgICAic2lnbmFsIjogInNpbGVuY2Ui
LAogICAgICAibWV0cmljcyI6IFsKICAgICAgICAiZmxvb3JfZGJmcyIsCiAgICAgICAgImxldmVs
X2RiZnMiLAogICAgICAgICJ0ZW1wX2MiCiAgICAgIF0sCiAgICAgICJtYW51YWwiOiBbCiAgICAg
ICAgIm1BX2F2ZyIsCiAgICAgICAgIlYiLAogICAgICAgICJub3RlcyIKICAgICAgXSwKICAgICAg
InByZXAiOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWUwXHUwNWVhXHUwNWU3
IFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZGJcdTA1ZDFcdTA1ZGMgXHUwNWQ0XHUwNWQ3XHUwNWVh
XHUwNWQ1XHUwNWRhIFx1MDVkZS17bWljfS4gXHUwNWQ0XHUwNWQxXHUwNWQzXHUwNWQ5XHUwNWU3
XHUwNWQ0IFx1MDVkNFx1MDVkNlx1MDVkNSBcdTA1ZTZcdTA1ZThcdTA1ZDlcdTA1ZGJcdTA1ZDQg
NSBWIFx1MDVkZVx1MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZThcdTA1ZDJcdTA1ZDlcdTA1ZGMuIiwK
ICAgICAgICAgICJ3YWl0IjogIm1pY191c2Jfb2ZmIiwKICAgICAgICAgICJjYWJsZSI6ICJjdXQi
CiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGJcdTA1ZDFcdTA1
ZDQgXHUwNWQwXHUwNWVhIFx1MDVkOVx1MDVlNlx1MDVkOVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1
ZTFcdTA1ZTRcdTA1ZTcgXHUwNWQ1XHUwNWUwXHUwNWVhXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1
ZDdcdTA1ZDVcdTA1ZDhcdTA1ZDkgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IFx1MDVkZS17bWlj
fS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAg
ICAgICJ0ZXh0IjogIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1
MDVlOCBBOiBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVk
Y1x1MDVlOVx1MDVlN1x1MDVlMiBtQSwgXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVkYy1D
T00sIFx1MDVkN1x1MDVkNVx1MDVkMlx1MDVkNCBcdTA1ZTJcdTA1ZGMgbUEgREMuIiwKICAgICAg
ICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6
ICJcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUwNWU5XHUwNWRjIFx1MDVkNFx1MDVlMVx1MDVk
NVx1MDVkY1x1MDVkY1x1MDVkNCBcdTA1ZDBcdTA1ZGMgXHUwNWU5XHUwNWU3XHUwNWUyIG1BIFx1
MDVlOVx1MDVkYyBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1
ZTggQS4gQ09NIFx1MDVlOVx1MDVkYyBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1
ZGVcdTA1ZDhcdTA1ZTggQSBcdTA1ZDBcdTA1ZGMgQkFUKyBcdTA1ZTlcdTA1ZGMge21pY30uIFx1
MDVlOVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZTlcdTA1ZGMgXHUwNWQ0XHUwNWUxXHUwNWQ1XHUw
NWRjXHUwNWRjXHUwNWQ0IFx1MDVkMFx1MDVkYyBCQVRcdTIyMTIuIiwKICAgICAgICAgICJ3YWl0
IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGVc
dTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQjogXHUwNWQ3XHUwNWQ1
XHUwNWQyXHUwNWQ0IFx1MDVlMlx1MDVkYyBWIERDLiBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWQw
XHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVlMlx1MDVkYyBCQVQrLCBcdTA1ZDdcdTA1ZDVcdTA1ZDgg
XHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVlMlx1MDVkYyBCQVRcdTIyMTIgXHUwNWU5XHUw
NWRjIHttaWN9LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAg
ewogICAgICAgICAgInRleHQiOiAiXHUwNWQ3XHUwNWQxXHUwNWU4IFx1MDVkMFx1MDVlYSB7bWlj
fSBcdTA1ZDFcdTA1ZGJcdTA1ZDFcdTA1ZGMgVVNCIFx1MDVlOFx1MDVkMlx1MDVkOVx1MDVkYyBc
dTA1ZGMtQkIuIiwKICAgICAgICAgICJ3YWl0IjogIm1pY191c2Jfb24iCiAgICAgICAgfSwKICAg
ICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZTBcdTA1ZDcgXHUwNWQwXHUwNWVh
IHttaWN9IFx1MDVlMlx1MDVkYyBcdTA1ZTFcdTA1ZTRcdTA1ZDVcdTA1ZDIgXHUwNWQwXHUwNWQ1
IFx1MDVkZVx1MDVkMlx1MDVkMVx1MDVlYSBcdTA1ZGVcdTA1ZTdcdTA1ZDVcdTA1ZTRcdTA1ZGNc
dTA1ZWEsIFx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZDRcdTA1ZGVcdTA1ZDlcdTA1ZTdcdTA1ZThc
dTA1ZDVcdTA1ZTRcdTA1ZDVcdTA1ZGYgXHUwNWRiXHUwNWRjXHUwNWU0XHUwNWQ5IFx1MDVkZVx1
MDVlMlx1MDVkY1x1MDVkNC4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAog
ICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkYlx1MDVkMVx1MDVkNCBcdTA1ZGVcdTA1
ZDZcdTA1ZDJcdTA1ZGYgXHUwNWQ1XHUwNWRlXHUwNWQwXHUwNWQ1XHUwNWQ1XHUwNWU4XHUwNWU4
LCBcdTA1ZDRcdTA1ZTlcdTA1ZWFcdTA1ZTcgXHUwNWQ0XHUwNWVhXHUwNWU4XHUwNWQwXHUwNWQ1
XHUwNWVhIFx1MDVkMS1CQiwgXHUwNWQ1XHUwNWQwXHUwNWRjIFx1MDVlYVx1MDVkM1x1MDVkMVx1
MDVlOCBcdTA1ZDFcdTA1ZDZcdTA1ZGVcdTA1ZGYgXHUwNWQ0XHUwNWQ0XHUwNWU3XHUwNWRjXHUw
NWQ4XHUwNWQ0LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwK
ICAgICAgImVhY2giOiBbCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQxXHUwNWQ2
XHUwNWRlXHUwNWRmIFx1MDVkNFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkOFx1MDVkNCBcdTA1ZTdc
dTA1ZThcdTA1ZDAgXHUwNWQwXHUwNWVhIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1
MDVkZVx1MDVkOFx1MDVlOCBBIChcdTA1ZDlcdTA1ZGJcdTA1ZDVcdTA1ZGMgXHUwNWRjXHUwNWQ0
XHUwNWQ1XHUwNWU0XHUwNWQ5XHUwNWUyIFx1MDVlMlx1MDVkZCBcdTA1ZGVcdTA1ZDlcdTA1ZTBc
dTA1ZDVcdTA1ZTEsIFx1MDVkNlx1MDVkNCBcdTA1ZWFcdTA1ZTdcdTA1ZDlcdTA1ZGYpIFx1MDVk
NVx1MDVkNlx1MDVkYlx1MDVkNVx1MDVlOCBcdTA1ZGVcdTA1ZGVcdTA1ZDVcdTA1ZTZcdTA1ZTIu
IFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkMyBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUyXHUwNWU4
XHUwNWRhIFx1MDVkMVx1MDVkY1x1MDVkOSBcdTA1ZGVcdTA1ZDlcdTA1ZTBcdTA1ZDVcdTA1ZTEg
XHUwNWQ1XHUwNWQwXHUwNWVhIFYgXHUwNWRlXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5
XHUwNWRlXHUwNWQ4XHUwNWU4IEIuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAg
fQogICAgICBdLAogICAgICAiZmluaXNoIjogWwogICAgICAgIHsKICAgICAgICAgICJ0ZXh0Ijog
Ilx1MDVlMFx1MDVlYVx1MDVlNyBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWRiXHUwNWQxXHUwNWRj
IFx1MDVkNFx1MDVlOFx1MDVkMlx1MDVkOVx1MDVkYyBcdTA1ZDVcdTA1ZDBcdTA1ZWEgXHUwNWQ0
XHUwNWUxXHUwNWQ1XHUwNWRjXHUwNWRjXHUwNWQ0IFx1MDVkZS17bWljfS4iLAogICAgICAgICAg
IndhaXQiOiAibWljX3VzYl9vZmYiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4
dCI6ICJcdTA1ZDRcdTA1ZDdcdTA1ZDZcdTA1ZTggXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVlMVx1
MDVlNFx1MDVlNyBcdTA1ZDNcdTA1ZThcdTA1ZGEgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUw
NWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgXHUwNWQwXHUwNWRjIEJBVCsvQkFUXHUyMjEyIFx1MDVk
NVx1MDVkNFx1MDVkM1x1MDVkY1x1MDVlNyBcdTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDUuIiwKICAg
ICAgICAgICJ3YWl0IjogIm5leHQiLAogICAgICAgICAgImNhYmxlIjogImN1dCIKICAgICAgICB9
LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkN1x1MDVkMVx1MDVlOCBcdTA1ZTlc
dTA1ZDVcdTA1ZDEgXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVkYlx1MDVkMVx1MDVkYyBcdTA1ZDRc
dTA1ZDdcdTA1ZWFcdTA1ZDVcdTA1ZGEgXHUwNWRjLXttaWN9LiIsCiAgICAgICAgICAid2FpdCI6
ICJtaWNfdXNiX29uIiwKICAgICAgICAgICJjYWJsZSI6ICJjdXQiCiAgICAgICAgfQogICAgICBd
CiAgICB9LAogICAgewogICAgICAiaWQiOiAiYjA0LXNvYWstMzBtaW4iLAogICAgICAic3RhZ2Ui
OiA2LAogICAgICAidGl0bGUiOiAiXHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWQxXHUwNWQ1XHUwNWVh
IFx1MDVkMFx1MDVlOFx1MDVkNVx1MDVkYlx1MDVkNDogMzAgXHUwNWQzXHUwNWU3XHUwNWQ1XHUw
NWVhIFx1MDVlOVx1MDVkOVx1MDVkM1x1MDVkNVx1MDVlOCIsCiAgICAgICJ3aHkiOiAiXHUwNWQz
XHUwNWRjXHUwNWQ5XHUwNWU0XHUwNWVhIFx1MDVkNlx1MDVkOVx1MDVkYlx1MDVlOFx1MDVkNVx1
MDVkZiwgXHUwNWQ0XHUwNWVhXHUwNWQ3XHUwNWRlXHUwNWRlXHUwNWQ1XHUwNWVhIFx1MDVkNVx1
MDVlMFx1MDVlNFx1MDVkOVx1MDVkY1x1MDVkNVx1MDVlYSBcdTA1ZTlcdTA1ZGVcdTA1ZDVcdTA1
ZTRcdTA1ZDlcdTA1ZTJcdTA1ZDVcdTA1ZWEgXHUwNWU4XHUwNWU3IFx1MDVkMFx1MDVkN1x1MDVl
OFx1MDVkOSBcdTA1ZDZcdTA1ZGVcdTA1ZGYuIGhlYXAgXHUwNWQ1XHUwNWQ4XHUwNWRlXHUwNWU0
XHUwNWU4XHUwNWQ4XHUwNWQ1XHUwNWU4XHUwNWQ0IFx1MDVkMVx1MDVlMVx1MDVkNVx1MDVlMyBc
dTA1ZGVcdTA1ZDVcdTA1ZGMgXHUwNWQ0XHUwNWQ0XHUwNWVhXHUwNWQ3XHUwNWRjXHUwNWQ0LiIs
CiAgICAgICJtb2RlIjogInBvd2VyIiwKICAgICAgInJlY29yZCI6IHRydWUsCiAgICAgICJzZXR0
bGVfcyI6IDE1LAogICAgICAiZ2VhciI6IFsKICAgICAgICAiXHUwNWUxXHUwNWU0XHUwNWU3IiwK
ICAgICAgICAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4
IEEgKFx1MDVkNlx1MDVlOFx1MDVkZCkiLAogICAgICAgICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1
ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiAoXHUwNWRlXHUwNWVhXHUwNWQ3KSIKICAgICAg
XSwKICAgICAgInNldHVwIjogWwogICAgICAgICJcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUwNWQzXHUw
NWU4XHUwNWRhIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVl
OCBBLCB7ZG9uZ2xlfSBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWQwXHUwNWQ3XHUwNWQzLCAzMCBc
dTA1ZDNcdTA1ZTdcdTA1ZDVcdTA1ZWEgXHUwNWQxXHUwNWRjXHUwNWQ5IFx1MDVkY1x1MDVkMlx1
MDVlMlx1MDVlYS4iCiAgICAgIF0sCiAgICAgICJwYXJhbXMiOiB7CiAgICAgICAgImxpbmsiOiAi
ZXNwbm93IiwKICAgICAgICAic3JjIjogInRvbmUiLAogICAgICAgICJyYXRlIjogMTYwMDAsCiAg
ICAgICAgImNvZGVjIjogImFkcGNtIiwKICAgICAgICAiZnJhbWVfbXMiOiAyMCwKICAgICAgICAi
dHhwd3IiOiAxNCwKICAgICAgICAiY3B1IjogMjQwCiAgICAgIH0sCiAgICAgICJzd2VlcCI6IG51
bGwsCiAgICAgICJzdGVwX3MiOiAxODAwLAogICAgICAic2lnbmFsIjogIm5vbmUiLAogICAgICAi
bWV0cmljcyI6IFsKICAgICAgICAibG9zc19wY3QiLAogICAgICAgICJkcm9wb3V0cyIsCiAgICAg
ICAgImRyb3BvdXRfbWF4X21zIiwKICAgICAgICAiaml0dGVyX21zIiwKICAgICAgICAia2JwcyIs
CiAgICAgICAgInRlbXBfYyIsCiAgICAgICAgImhlYXAiLAogICAgICAgICJyc3NpX21pbiIKICAg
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
ICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZTBcdTA1ZDcgXHUw
NWQwXHUwNWVhIHttaWN9IDEgXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkZS17ZG9uZ2xlfSwgXHUw
NWU5XHUwNWUwXHUwNWQ5XHUwNWQ0XHUwNWRkIFx1MDVlMlx1MDVkYyBcdTA1ZDRcdTA1ZTlcdTA1
ZDVcdTA1ZGNcdTA1ZDdcdTA1ZGYsIFx1MDVkMVx1MDVkY1x1MDVkOSBcdTA1ZDdcdTA1ZTRcdTA1
ZTZcdTA1ZDlcdTA1ZGQgXHUwNWQxXHUwNWQ5XHUwNWUwXHUwNWQ5XHUwNWQ0XHUwNWRkLiIsCiAg
ICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImVhY2giOiBb
CiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ0XHUwNWQ0XHUwNWU3XHUwNWRjXHUw
NWQ4XHUwNWQ0IFx1MDVlMFx1MDVkZVx1MDVlOVx1MDVkYlx1MDVlYSAzMCBcdTA1ZDNcdTA1ZTdc
dTA1ZDVcdTA1ZWEuIFx1MDVkMFx1MDVkYyBcdTA1ZWFcdTA1ZDlcdTA1ZDJcdTA1ZTIgXHUwNWQx
XHUwNWRiXHUwNWRjXHUwNWQ1XHUwNWRkIFx1MDVkNVx1MDVkMFx1MDVkYyBcdTA1ZWFcdTA1ZGJc
dTA1ZDFcdTA1ZDQgXHUwNWQwXHUwNWVhIEJCIFx1MDVkMFx1MDVkNSBcdTA1ZWFcdTA1ZGJcdTA1
ZTBcdTA1ZDlcdTA1ZTEgXHUwNWQwXHUwNWQ1XHUwNWVhXHUwNWQ1IFx1MDVkY1x1MDVlOVx1MDVk
OVx1MDVlMFx1MDVkNC4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAg
ICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkMVx1MDVkM1x1MDVlN1x1MDVkNCBcdTA1ZDRc
dTA1ZDBcdTA1ZDdcdTA1ZThcdTA1ZDVcdTA1ZTBcdTA1ZDQgXHUwNWU3XHUwNWU4XHUwNWQwIFx1
MDVkMFx1MDVlYSBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1
ZTggQSBcdTA1ZDUtQiBcdTA1ZDVcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDMgXHUwNWQxXHUwNWUx
XHUwNWQ1XHUwNWUzIG1BIFx1MDVkNS1WLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAg
ICAgIH0KICAgICAgXSwKICAgICAgImZpbmlzaCI6IFtdCiAgICB9LAogICAgewogICAgICAiaWQi
OiAiYjA1LXVuaXQtdG8tdW5pdCIsCiAgICAgICJzdGFnZSI6IDYsCiAgICAgICJ0aXRsZSI6ICJc
dTA1ZDlcdTA1ZDdcdTA1ZDlcdTA1ZDNcdTA1ZDQgXHUwNWRlXHUwNWQ1XHUwNWRjIFx1MDVkOVx1
MDVkN1x1MDVkOVx1MDVkM1x1MDVkNCAoXHUwNWRiXHUwNWRjIFx1MDVkY1x1MDVkNVx1MDVkNyBT
ZW5zZSkiLAogICAgICAid2h5IjogIlx1MDVkNFx1MDVkMFx1MDVkZCBcdTA1ZDRcdTA1ZWFcdTA1
ZDVcdTA1ZTZcdTA1ZDBcdTA1ZDVcdTA1ZWEgXHUwNWU5XHUwNWQ5XHUwNWQ5XHUwNWRiXHUwNWQ1
XHUwNWVhIFx1MDVkY1x1MDVkM1x1MDVkMlx1MDVkZCBcdTA1ZDBcdTA1ZDUgXHUwNWRjXHUwNWRj
XHUwNWQ1XHUwNWQ3IFx1MDVkNFx1MDVlMVx1MDVlNFx1MDVlNlx1MDVkOVx1MDVlNFx1MDVkOS4g
XHUwNWRlXHUwNWU4XHUwNWQ5XHUwNWU2XHUwNWQ5XHUwNWRkIFx1MDVkMVx1MDVkM1x1MDVkOVx1
MDVkNVx1MDVlNyBcdTA1ZDBcdTA1ZDVcdTA1ZWFcdTA1ZDQgXHUwNWQxXHUwNWQzXHUwNWQ5XHUw
NWU3XHUwNWQ0IFx1MDVlMlx1MDVkYyBcdTA1ZGJcdTA1ZGMgXHUwNWRjXHUwNWQ1XHUwNWQ3IFNl
bnNlLiIsCiAgICAgICJtb2RlIjogInBvd2VyIiwKICAgICAgInJlY29yZCI6IHRydWUsCiAgICAg
ICJzZXR0bGVfcyI6IDE1LAogICAgICAiZ2VhciI6IFsKICAgICAgICAiXHUwNWUxXHUwNWU0XHUw
NWU3IiwKICAgICAgICAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4
XHUwNWU4IEEgKFx1MDVkNlx1MDVlOFx1MDVkZCkiLAogICAgICAgICJcdTA1ZGVcdTA1ZDVcdTA1
ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQiAoXHUwNWRlXHUwNWVhXHUwNWQ3KSIs
CiAgICAgICAgIlx1MDVlOFx1MDVkZVx1MDVlN1x1MDVkNVx1MDVkYyBcdTA1ZTlcdTA1ZGMgQkIi
CiAgICAgIF0sCiAgICAgICJzZXR1cCI6IFsKICAgICAgICAiXHUwNWU4XHUwNWQ5XHUwNWU2XHUw
NWQ0IFx1MDVkMFx1MDVkN1x1MDVlYSBcdTA1ZGNcdTA1ZGJcdTA1ZGMgXHUwNWRjXHUwNWQ1XHUw
NWQ3IFNlbnNlLiBcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUwNWQzXHUwNWU4XHUwNWRhIFx1MDVkZVx1
MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBLCAzMCBcdTA1ZTFcIlx1
MDVkZSBcdTA1ZGVcdTA1ZDRcdTA1ZThcdTA1ZGVcdTA1ZTdcdTA1ZDVcdTA1ZGMgXHUwNWU5XHUw
NWRjIEJCLiIKICAgICAgXSwKICAgICAgInBhcmFtcyI6IHsKICAgICAgICAibGluayI6ICJlc3Bu
b3ciLAogICAgICAgICJzcmMiOiAibWljIiwKICAgICAgICAicmF0ZSI6IDE2MDAwLAogICAgICAg
ICJjb2RlYyI6ICJwY20xNiIsCiAgICAgICAgImZyYW1lX21zIjogMjAsCiAgICAgICAgInR4cHdy
IjogMTQsCiAgICAgICAgImdhaW4iOiAxMiwKICAgICAgICAiY2giOiA2CiAgICAgIH0sCiAgICAg
ICJzd2VlcCI6IG51bGwsCiAgICAgICJzdGVwX3MiOiAxMCwKICAgICAgInNpZ25hbCI6ICJzd2Vl
cCIsCiAgICAgICJtZXRyaWNzIjogWwogICAgICAgICJmciIsCiAgICAgICAgImxldmVsX2RiZnMi
LAogICAgICAgICJmbG9vcl9kYmZzIiwKICAgICAgICAic25yX2RiIiwKICAgICAgICAiZGMiLAog
ICAgICAgICJyc3NpX2F2ZyIsCiAgICAgICAgInRlbXBfYyIKICAgICAgXSwKICAgICAgIm1hbnVh
bCI6IFsKICAgICAgICAibUFfYXZnIiwKICAgICAgICAiViIsCiAgICAgICAgIm5vdGVzIgogICAg
ICBdLAogICAgICAicHJlcCI6IFsKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRc
dTA1ZThcdTA1ZDlcdTA1ZTZcdTA1ZDQgXHUwNWQ0XHUwNWQ2XHUwNWQ1IFx1MDVkNFx1MDVkOVx1
MDVkMCBcdTA1ZGNcdTA1ZGNcdTA1ZDVcdTA1ZDcgXHUwNWQwXHUwNWQ3XHUwNWQzLiBcdTA1ZGNc
dTA1ZGNcdTA1ZDVcdTA1ZDcgXHUwNWQ0XHUwNWQxXHUwNWQwOiBcdTA1ZDRcdTA1ZDdcdTA1ZGNc
dTA1ZTMgXHUwNWRjXHUwNWQ1XHUwNWQ3LCBcdTA1ZTZcdTA1ZThcdTA1ZDVcdTA1ZDEgXHUwNWQw
XHUwNWQ1XHUwNWVhXHUwNWQ1IFx1MDVkMVx1MDVkZVx1MDVlMVx1MDVkYSBcIlx1MDVkY1x1MDVk
NVx1MDVkN1x1MDVkNVx1MDVlYSBcdTA1ZDVcdTA1ZTZcdTA1ZThcdTA1ZDlcdTA1ZDFcdTA1ZDRc
IiBcdTA1ZDVcdTA1ZDRcdTA1ZThcdTA1ZTUgXHUwNWU5XHUwNWQ1XHUwNWQxLiIsCiAgICAgICAg
ICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAi
XHUwNWRiXHUwNWQxXHUwNWQ0IFx1MDVkMFx1MDVlYSBcdTA1ZDlcdTA1ZTZcdTA1ZDlcdTA1ZDBc
dTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUwNWU3IChPVVRQVVQgT0ZGKS4iLAogICAgICAgICAg
IndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1
MDVkYlx1MDVkNVx1MDVkNVx1MDVkZiBcdTA1ZDFcdTA1ZTFcdTA1ZTRcdTA1ZTcgMy45MCBWIFx1
MDVkNVx1MDVkNFx1MDVkMlx1MDVkMVx1MDVkY1x1MDVlYSBcdTA1ZDZcdTA1ZThcdTA1ZGQgMC41
MCBBLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAg
ICAgICAgInRleHQiOiAiXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4
XHUwNWU4IEE6IFx1MDVkN1x1MDVkNVx1MDVkOCBcdTA1ZDBcdTA1ZDNcdTA1ZDVcdTA1ZGQgXHUw
NWRjXHUwNWU5XHUwNWU3XHUwNWUyIG1BLCBcdTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWU5XHUwNWQ3
XHUwNWQ1XHUwNWU4IFx1MDVkY1x1MDVlOVx1MDVlN1x1MDVlMiBDT00uIFx1MDVkN1x1MDVkNVx1
MDVkMlx1MDVkNCBcdTA1ZTJcdTA1ZGMgbUEgREMuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQi
CiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDdcdTA1ZDVcdTA1
ZDggXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1
ZTRcdTA1ZTcgKCspIFx1MDVkMFx1MDVkYyBcdTA1ZTlcdTA1ZTdcdTA1ZTIgbUEgXHUwNWU5XHUw
NWRjIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBLiIs
CiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAg
InRleHQiOiAiXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkZS1DT00gXHUwNWU5XHUwNWRjIFx1MDVk
ZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIFx1MDVkMFx1MDVk
YyBcdTA1ZTRcdTA1ZDMgQkFUKyBcdTA1ZDFcdTA1ZDJcdTA1ZDEge21pY30uIiwKICAgICAgICAg
ICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJc
dTA1ZDdcdTA1ZDVcdTA1ZDggXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1MDVlOVx1MDVkYyBc
dTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgKFx1MjIxMikgXHUwNWQwXHUwNWRjIFx1MDVlNFx1MDVk
MyBCQVRcdTIyMTIgXHUwNWQxXHUwNWQyXHUwNWQxIHttaWN9LiIsCiAgICAgICAgICAid2FpdCI6
ICJuZXh0IgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWRlXHUw
NWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEI6IFx1MDVkN1x1MDVkNVx1
MDVkMlx1MDVkNCBcdTA1ZTJcdTA1ZGMgViBEQy4gXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkMFx1
MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZTJcdTA1ZGMgQkFUKywgXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1
MDVlOVx1MDVkN1x1MDVkNVx1MDVlOCBcdTA1ZTJcdTA1ZGMgQkFUXHUyMjEyIFx1MDVlOVx1MDVk
YyB7bWljfS4iLAogICAgICAgICAgIndhaXQiOiAibmV4dCIKICAgICAgICB9LAogICAgICAgIHsK
ICAgICAgICAgICJ0ZXh0IjogIlx1MDVkNVx1MDVkM1x1MDVkMCBcdTA1ZTlcdTA1ZDRcdTA1ZGJc
dTA1ZDFcdTA1ZGMgXHUwNWQ0XHUwNWQ3XHUwNWVhXHUwNWQ1XHUwNWRhIFx1MDVkZVx1MDVkN1x1
MDVkMVx1MDVlOCBcdTA1ZDBcdTA1ZWEge21pY30gXHUwNWRjLUJCLiIsCiAgICAgICAgICAid2Fp
dCI6ICJuZXh0IiwKICAgICAgICAgICJjYWJsZSI6ICJjdXQiCiAgICAgICAgfSwKICAgICAgICB7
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
bWljfSAzMCBcdTA1ZTFcIlx1MDVkZSBcdTA1ZGVcdTA1ZDVcdTA1ZGMgXHUwNWQ0XHUwNWU4XHUw
NWRlXHUwNWU3XHUwNWQ1XHUwNWRjIFx1MDVlOVx1MDVkYyBCQiwgXHUwNWQ3XHUwNWQ1XHUwNWU4
IFx1MDVkNFx1MDVkZVx1MDVkOVx1MDVlN1x1MDVlOFx1MDVkNVx1MDVlNFx1MDVkNVx1MDVkZiBc
dTA1ZTRcdTA1ZDVcdTA1ZTBcdTA1ZDQgXHUwNWRjXHUwNWU4XHUwNWRlXHUwNWU3XHUwNWQ1XHUw
NWRjLiBcdTA1ZTJcdTA1ZDVcdTA1ZTZcdTA1ZGVcdTA1ZWEgQkIgXHUwNWUyXHUwNWRjIDUwJSwg
XHUwNWQ1XHUwNWQwXHUwNWRjIFx1MDVlYVx1MDVlOVx1MDVlMFx1MDVkNCBcdTA1ZDBcdTA1ZDVc
dTA1ZWFcdTA1ZDQgXHUwNWUyXHUwNWQzIFx1MDVlMVx1MDVkNVx1MDVlMyBcdTA1ZDRcdTA1ZDFc
dTA1ZDNcdTA1ZDlcdTA1ZTdcdTA1ZDQuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAg
ICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZTBcdTA1ZDcgXHUw
NWQwXHUwNWVhIHttaWN9IDEgXHUwNWRlXHUwNWQ4XHUwNWU4IFx1MDVkZS17ZG9uZ2xlfSwgXHUw
NWU5XHUwNWUwXHUwNWQ5XHUwNWQ0XHUwNWRkIFx1MDVlMlx1MDVkYyBcdTA1ZDRcdTA1ZTlcdTA1
ZDVcdTA1ZGNcdTA1ZDdcdTA1ZGYsIFx1MDVkMVx1MDVkY1x1MDVkOSBcdTA1ZDdcdTA1ZTRcdTA1
ZTZcdTA1ZDlcdTA1ZGQgXHUwNWQxXHUwNWQ5XHUwNWUwXHUwNWQ5XHUwNWQ0XHUwNWRkLiIsCiAg
ICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImVhY2giOiBb
CiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQxXHUwNWQ2XHUwNWRlXHUwNWRmIFx1
MDVkNFx1MDVkNFx1MDVlN1x1MDVkY1x1MDVkOFx1MDVkNCBcdTA1ZDRcdTA1ZTFcdTA1ZWFcdTA1
ZGJcdTA1ZGMgXHUwNWUyXHUwNWRjIFx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1MDVkOVx1MDVk
ZVx1MDVkOFx1MDVlOCBBIFx1MDVkNVx1MDVkNlx1MDVkYlx1MDVkNVx1MDVlOCBcdTA1ZTJcdTA1
ZThcdTA1ZGEgXHUwNWRlXHUwNWRlXHUwNWQ1XHUwNWU2XHUwNWUyLiBcdTA1ZDFcdTA1ZTFcdTA1
ZDVcdTA1ZTMgXHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQzIFx1MDVkMFx1MDVkNVx1MDVlYVx1MDVk
NSAobUEpIFx1MDVkNVx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZGVcdTA1ZWFcdTA1ZDcgXHUwNWRl
XHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEIgKFYpLiIs
CiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImZpbmlz
aCI6IFtdCiAgICB9LAogICAgewogICAgICAiaWQiOiAiYjA2LWxvdy1wb3dlci1wcm9maWxlIiwK
ICAgICAgInN0YWdlIjogNiwKICAgICAgInRpdGxlIjogIlx1MDVlNFx1MDVlOFx1MDVkNVx1MDVl
NFx1MDVkOVx1MDVkYyBcdTA1ZDdcdTA1ZTFcdTA1ZGJcdTA1ZDVcdTA1ZTBcdTA1ZDkgXHUwNWRl
XHUwNWRjXHUwNWQwIFx1MDVkMS0xMCBcdTA1ZGVcdTA1ZDhcdTA1ZTgiLAogICAgICAid2h5Ijog
Ilx1MDVkYlx1MDVkYyBcdTA1ZDRcdTA1ZDRcdTA1ZDJcdTA1ZDNcdTA1ZThcdTA1ZDVcdTA1ZWEg
XHUwNWQ0XHUwNWQ3XHUwNWUxXHUwNWRiXHUwNWQ1XHUwNWUwXHUwNWQ5XHUwNWQ1XHUwNWVhIFx1
MDVkOVx1MDVkN1x1MDVkMyAoODAgTUh6LCBBRFBDTSwgXHUwNWRlXHUwNWUxXHUwNWQyXHUwNWU4
XHUwNWVhIDYwLCA4IGRCbSk6IFx1MDVkNlx1MDVlOFx1MDVkZCBcdTA1ZGVcdTA1ZDVcdTA1ZGMg
XHUwNWQwXHUwNWQ1XHUwNWQxXHUwNWQzXHUwNWRmIFx1MDVkNVx1MDVkMFx1MDVkOVx1MDVkYlx1
MDVkNVx1MDVlYS4gXHUwNWRlXHUwNWU5XHUwNWQ1XHUwNWQ1XHUwNWQ5XHUwNWRkIFx1MDVkYy1y
MDkgXHUwNWQxXHUwNWU2XHUwNWUyXHUwNWQzIDIwIGRCbS4iLAogICAgICAibW9kZSI6ICJyYWRp
byIsCiAgICAgICJyZWNvcmQiOiB0cnVlLAogICAgICAic2V0dGxlX3MiOiAxNSwKICAgICAgImdl
YXIiOiBbCiAgICAgICAgIlx1MDVlMVx1MDVkNVx1MDVkY1x1MDVkY1x1MDVlYSBMaVBvIFx1MDVl
N1x1MDVkOFx1MDVlMFx1MDVkNCIsCiAgICAgICAgIlx1MDVkZVx1MDVkNVx1MDVkY1x1MDVkOFx1
MDVkOVx1MDVkZVx1MDVkOFx1MDVlOCBBIChcdTA1ZDZcdTA1ZThcdTA1ZGQpIiwKICAgICAgICAi
XHUwNWUxXHUwNWU4XHUwNWQ4IFx1MDVkZVx1MDVkM1x1MDVkOVx1MDVkM1x1MDVkNCIKICAgICAg
XSwKICAgICAgInNldHVwIjogWwogICAgICAgICJ7bWljfSBcdTA1ZTJcdTA1ZGMgTGlQbyBcdTA1
ZDNcdTA1ZThcdTA1ZGEgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4
XHUwNWU4IEEsIDEwIFx1MDVkZVx1MDVkOFx1MDVlOCBcdTA1ZGUte2RvbmdsZX0sIFx1MDVkMFx1
MDVlYVx1MDVkNCBcdTA1ZGVcdTA1ZDNcdTA1ZDFcdTA1ZTggXHUwNWRlXHUwNWRlXHUwNWQ4XHUw
NWU4LiIKICAgICAgXSwKICAgICAgInBhcmFtcyI6IHsKICAgICAgICAibGluayI6ICJlc3Bub3ci
LAogICAgICAgICJzcmMiOiAibWljIiwKICAgICAgICAicmF0ZSI6IDE2MDAwLAogICAgICAgICJj
b2RlYyI6ICJhZHBjbSIsCiAgICAgICAgImZyYW1lX21zIjogNjAsCiAgICAgICAgInR4cHdyIjog
OCwKICAgICAgICAiY3B1IjogODAsCiAgICAgICAgImdhaW4iOiAxMiwKICAgICAgICAibGVkIjog
MAogICAgICB9LAogICAgICAic3dlZXAiOiBudWxsLAogICAgICAic3RlcF9zIjogMjAsCiAgICAg
ICJzaWduYWwiOiAic3BlZWNoIiwKICAgICAgIm1ldHJpY3MiOiBbCiAgICAgICAgImxvc3NfcGN0
IiwKICAgICAgICAiZHJvcG91dHMiLAogICAgICAgICJqaXR0ZXJfbXMiLAogICAgICAgICJyc3Np
X2F2ZyIsCiAgICAgICAgImxldmVsX2RiZnMiCiAgICAgIF0sCiAgICAgICJtYW51YWwiOiBbCiAg
ICAgICAgIm1BX2F2ZyIsCiAgICAgICAgImRpc3RhbmNlX20iLAogICAgICAgICJyYXRpbmciLAog
ICAgICAgICJub3RlcyIKICAgICAgXSwKICAgICAgInByZXAiOiBbCiAgICAgICAgewogICAgICAg
ICAgInRleHQiOiAiXHUwNWUwXHUwNWVhXHUwNWU3IFx1MDVkMFx1MDVlYSBcdTA1ZGJcdTA1ZDFc
dTA1ZGMgXHUwNWQ0LVVTQiBcdTA1ZDVcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUwNWUxXHUwNWU0XHUw
NWU3IFx1MDVkZS17bWljfS4iLAogICAgICAgICAgIndhaXQiOiAibWljX3VzYl9vZmYiCiAgICAg
ICAgfSwKICAgICAgICB7CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1
ZDhcdTA1ZDlcdTA1ZGVcdTA1ZDhcdTA1ZTggQTogXHUwNWQ3XHUwNWQ1XHUwNWQ4IFx1MDVkMFx1
MDVkM1x1MDVkNVx1MDVkZCBcdTA1ZGNcdTA1ZTlcdTA1ZTdcdTA1ZTIgbUEsIFx1MDVlOVx1MDVk
N1x1MDVkNVx1MDVlOCBcdTA1ZGMtQ09NLCBcdTA1ZDdcdTA1ZDVcdTA1ZDJcdTA1ZDQgXHUwNWUy
XHUwNWRjIG1BIERDLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0sCiAgICAg
ICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQwXHUwNWQzXHUwNWQ1XHUwNWRkIFx1MDVlOVx1
MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZDQgXHUwNWQwXHUwNWRjIFx1
MDVlOVx1MDVlN1x1MDVlMiBtQSBcdTA1ZTlcdTA1ZGMgXHUwNWRlXHUwNWQ1XHUwNWRjXHUwNWQ4
XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEuIENPTSBcdTA1ZTlcdTA1ZGMgXHUwNWRlXHUwNWQ1
XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEgXHUwNWQwXHUwNWRjIEJBVCsg
XHUwNWU5XHUwNWRjIHttaWN9LiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0s
CiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWU5XHUwNWQ3XHUwNWQ1XHUwNWU4IFx1
MDVlOVx1MDVkYyBcdTA1ZDRcdTA1ZTFcdTA1ZDVcdTA1ZGNcdTA1ZGNcdTA1ZDQgXHUwNWQwXHUw
NWRjIEJBVFx1MjIxMiBcdTA1ZTlcdTA1ZGMge21pY30uIiwKICAgICAgICAgICJ3YWl0IjogIm1p
Y19saW5rIgogICAgICAgIH0sCiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ1XHUw
NWQzXHUwNWQwIFx1MDVlOVx1MDVkNFx1MDVkMFx1MDVlMFx1MDVkOFx1MDVlMFx1MDVkNCBcdTA1
ZDRcdTA1ZDdcdTA1ZDlcdTA1ZTZcdTA1ZDVcdTA1ZTBcdTA1ZDlcdTA1ZWEgXHUwNWRlXHUwNWQ3
XHUwNWQ1XHUwNWQxXHUwNWU4XHUwNWVhIFx1MDVkYy17bWljfSAoXHUwNWRlXHUwNWQ3XHUwNWQx
XHUwNWU4IFUuRkwgXHUwNWRjXHUwNWQ3XHUwNWQ1XHUwNWU1IFx1MDVlMlx1MDVkMyBcdTA1ZDRc
dTA1ZTFcdTA1ZDVcdTA1ZTMpLiIsCiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0s
CiAgICAgICAgewogICAgICAgICAgInRleHQiOiAiXHUwNWQ1XHUwNWQzXHUwNWQwIFx1MDVlOVx1
MDVkMlx1MDVkZCBcdTA1ZGMte2RvbmdsZX0gXHUwNWRlXHUwNWQ3XHUwNWQ1XHUwNWQxXHUwNWU4
XHUwNWVhIFx1MDVkMFx1MDVlMFx1MDVkOFx1MDVlMFx1MDVkNCBcdTA1ZDdcdTA1ZDlcdTA1ZTZc
dTA1ZDVcdTA1ZTBcdTA1ZDlcdTA1ZWEsIFx1MDVlMlx1MDVkNVx1MDVkZVx1MDVkM1x1MDVlYSBc
dTA1ZDBcdTA1ZTBcdTA1ZGJcdTA1ZDlcdTA1ZWEuIFx1MDVkNFx1MDVkOVx1MDVkMCBcdTA1ZTBc
dTA1ZTlcdTA1ZDBcdTA1ZThcdTA1ZWEgXHUwNWRlXHUwNWQ3XHUwNWQ1XHUwNWQxXHUwNWU4XHUw
NWVhIFx1MDVkMVx1MDVkYlx1MDVkYyBcdTA1ZDRcdTA1ZDFcdTA1ZDNcdTA1ZDlcdTA1ZTdcdTA1
ZDVcdTA1ZWEuIiwKICAgICAgICAgICJ3YWl0IjogIm5leHQiCiAgICAgICAgfSwKICAgICAgICB7
CiAgICAgICAgICAidGV4dCI6ICJcdTA1ZDRcdTA1ZTBcdTA1ZDcgXHUwNWQwXHUwNWVhIHttaWN9
IFx1MDVkNVx1MDVkMFx1MDVlYSBcdTA1ZGVcdTA1ZDVcdTA1ZGNcdTA1ZDhcdTA1ZDlcdTA1ZGVc
dTA1ZDhcdTA1ZTggQSAxMCBcdTA1ZGVcdTA1ZDhcdTA1ZTggXHUwNWRlLXtkb25nbGV9LCBcdTA1
ZDFcdTA1ZDJcdTA1ZDVcdTA1ZDFcdTA1ZDQgMSBcdTA1ZGVcdTA1ZDhcdTA1ZTgsIFx1MDVlN1x1
MDVkNSBcdTA1ZThcdTA1ZDBcdTA1ZDlcdTA1ZDlcdTA1ZDQuIiwKICAgICAgICAgICJ3YWl0Ijog
Im5leHQiCiAgICAgICAgfQogICAgICBdLAogICAgICAiZWFjaCI6IFsKICAgICAgICB7CiAgICAg
ICAgICAidGV4dCI6ICJcdTA1ZGNcdTA1ZDdcdTA1ZTUgXCJcdTA1ZDRcdTA1ZDFcdTA1ZDBcIiBc
dTA1ZDVcdTA1ZGNcdTA1ZGEgXHUwNWRjLXttaWN9IChcdTA1ZDlcdTA1ZTkgMTUgXHUwNWU5XHUw
NWUwXHUwNWQ5XHUwNWQ1XHUwNWVhKS4gXHUwNWUyXHUwNWRlXHUwNWQ1XHUwNWQzIDEgXHUwNWRl
XHUwNWQ4XHUwNWU4IFx1MDVkZVx1MDVkZVx1MDVlMFx1MDVkNSwgXHUwNWU0XHUwNWUwXHUwNWQ5
XHUwNWRkIFx1MDVkMFx1MDVkY1x1MDVkOVx1MDVkNS4iLAogICAgICAgICAgIndhaXQiOiAibmV4
dCIKICAgICAgICB9LAogICAgICAgIHsKICAgICAgICAgICJ0ZXh0IjogIlx1MDVkMVx1MDVkNlx1
MDVkZVx1MDVkZiBcdTA1ZDRcdTA1ZDRcdTA1ZTdcdTA1ZGNcdTA1ZDhcdTA1ZDQgXHUwNWU3XHUw
NWU4XHUwNWQwIFx1MDVkMVx1MDVlN1x1MDVkNVx1MDVkYyBcdTA1ZDBcdTA1ZWEgXHUwNWQ0XHUw
NWRlXHUwNWUxXHUwNWU0XHUwNWU4XHUwNWQ5XHUwNWRkIDEgXHUwNWUyXHUwNWQzIDIwIFx1MDVk
NVx1MDVkNFx1MDVlMVx1MDVlYVx1MDVkYlx1MDVkYyBcdTA1ZTJcdTA1ZGMgXHUwNWRlXHUwNWQ1
XHUwNWRjXHUwNWQ4XHUwNWQ5XHUwNWRlXHUwNWQ4XHUwNWU4IEEuIFx1MDVkN1x1MDVkNlx1MDVk
NVx1MDVlOCwgXHUwNWQ0XHUwNWU3XHUwNWRjXHUwNWQzIG1BIFx1MDVkNS0xMCBcdTA1ZDFcdTA1
ZGVcdTA1ZThcdTA1ZDdcdTA1ZTcsIFx1MDVkNFx1MDVkMFx1MDVkNlx1MDVkZiBcdTA1ZDVcdTA1
ZWFcdTA1ZGYgXHUwNWU2XHUwNWQ5XHUwNWQ1XHUwNWRmLiIsCiAgICAgICAgICAid2FpdCI6ICJu
ZXh0IgogICAgICAgIH0KICAgICAgXSwKICAgICAgImZpbmlzaCI6IFsKICAgICAgICB7CiAgICAg
ICAgICAidGV4dCI6ICJcdTA1ZTBcdTA1ZWFcdTA1ZTcgXHUwNWQwXHUwNWVhIFx1MDVkNFx1MDVl
MVx1MDVkNVx1MDVkY1x1MDVkY1x1MDVkNCBcdTA1ZGUte21pY30gXHUwNWQ1XHUwNWQ0XHUwNWQ3
XHUwNWQ2XHUwNWU4IFx1MDVkMFx1MDVlYSBcdTA1ZDRcdTA1ZTFcdTA1ZTRcdTA1ZTcgXHUwNWRj
XHUwNWU0XHUwNWQzXHUwNWQ5XHUwNWRkIFx1MDVkY1x1MDVlNFx1MDVlMFx1MDVkOSBcdTA1ZDRc
dTA1ZDFcdTA1ZDNcdTA1ZDlcdTA1ZTdcdTA1ZDQgXHUwNWQ0XHUwNWQxXHUwNWQwXHUwNWQ0LiIs
CiAgICAgICAgICAid2FpdCI6ICJuZXh0IgogICAgICAgIH0KICAgICAgXQogICAgfQogIF0KfQo=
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
