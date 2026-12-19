// Wi-Fi CSI/RSSI people-disturbance experiment, SPARE ESP32-S3.
// Bench only, defensive sensing only. Independent-review fixes in.
//
// HONEST LIMITS
// - ESP32-S3 is 2.4 GHz ONLY. No 5/6 GHz pulse/join/sense, ever,
//   on this chip. 5 GHz CSI needs ESP32-C5, Pi+Nexmon, or
//   Linux+Intel AX200/210 (see README).
// - "Pulse" = TX a packet, measure CSI on the other radio's
//   REPLY frame (MAC ACKs carry no CSI). Here: DNS query to
//   gateway:53, reply is a data frame. One antenna cannot hear
//   its own echo. Zone = Fresnel cigar between the two radios.
// - Disturbance score only: not imaging/count/range/bearing.
//   Still person fades into baseline.
//
// Serial 115200: mode sta|sniff, ch 1-11, rate 1-100, thr F,
// floor F, base (empty room, still), show, help
// STA filters CSI to AP BSSID; sniff locks to first strong MAC
// seen (one path only) - send 'unlock' to re-lock.
#include <WiFi.h>
#include <WiFiUdp.h>
#include <Preferences.h>
#include "esp_wifi.h"
#include "csi_score.h"

const char* SSID = "CHANGE_ME";   // do not commit real password
const char* PASS = "CHANGE_ME";

CsiScorer scorer;
WiFiUDP udp;
int cfgChannel = 6, cfgRateHz = 30;      // tuned 2026-12-16, 3 adults
float cfgThr = 1.4f, cfgFloor = 0.8f;    // peak 16.6 vs median 2.7
Preferences prefs;
static void saveCfg() {
  prefs.begin("csi", false);
  prefs.putInt("rate", cfgRateHz); prefs.putFloat("thr", cfgThr);
  prefs.putFloat("floor", cfgFloor); prefs.end();
}
static void loadCfg() {
  prefs.begin("csi", true);
  cfgRateHz = constrain(prefs.getInt("rate", cfgRateHz), 1, 100);
  cfgThr = prefs.getFloat("thr", cfgThr); if (!isfinite(cfgThr) || cfgThr < 1.0f) cfgThr = 1.4f;
  cfgFloor = prefs.getFloat("floor", cfgFloor); if (!isfinite(cfgFloor) || cfgFloor < 0.0f) cfgFloor = 0.8f;
  prefs.end();
}
bool sniffMode = false;
uint8_t lockMac[6] = {0}; bool haveLock = false;
uint32_t lastPing = 0, lastPrint = 0, framesAtPrint = 0;
volatile uint32_t frames = 0, dropped = 0;

// Callback (WiFi task): filter + copy amplitudes to ring only.
struct Sample { float amps[52]; int8_t rssi; };
static Sample ring[32];
static volatile uint8_t ringHead = 0, ringTail = 0;

static void csiCb(void*, wifi_csi_info_t* info) {
  if (!info || !info->buf || info->len < 128) return; // LLTF 64 pairs
  if (!haveLock) { memcpy(lockMac, info->mac, 6); haveLock = true; }
  else if (memcmp(lockMac, info->mac, 6) != 0) return; // one path
  uint8_t next = (ringHead + 1) % 32;
  if (next == ringTail) { dropped++; return; }
  Sample& s = ring[ringHead];
  int start = info->first_word_invalid ? 2 : 0; // skip garbage bins
  int out = 0;
  // LLTF bins: keep 52 valid (skip guard/DC): indices 6..31,33..58 of 64
  for (int i = 6; i < 59 && out < 52; i++) {
    if (i == 32) continue;
    int idx = i + start; if (idx >= 64) break;
    float im = (int8_t)info->buf[2 * idx];     // buf is [imag, real]
    float re = (int8_t)info->buf[2 * idx + 1];
    s.amps[out++] = sqrtf(re * re + im * im);
  }
  if (out < 40) return;
  while (out < 52) s.amps[out++] = s.amps[out - 1];
  s.rssi = info->rx_ctrl.rssi;
  ringHead = next; frames++;
}

static bool enableCsi() {
  wifi_csi_config_t cfg = {};
  cfg.lltf_en = true; cfg.htltf_en = false; cfg.stbc_htltf2_en = false;
  cfg.ltf_merge_en = true; cfg.channel_filter_en = false;
  esp_err_t e1 = esp_wifi_set_csi_config(&cfg);
  esp_err_t e2 = esp_wifi_set_csi_rx_cb(csiCb, nullptr);
  esp_err_t e3 = esp_wifi_set_csi(true);
  if (e1 || e2 || e3) Serial.printf("CSI enable err %d %d %d (core CSI off?)\n", e1, e2, e3);
  return !(e1 || e2 || e3);
}

static void startSta() {
  sniffMode = false; scorer.reset(); haveLock = false;
  esp_wifi_set_promiscuous(false);
  WiFi.mode(WIFI_STA); WiFi.setSleep(false);
  WiFi.begin(SSID, PASS);
  Serial.printf("joining %s (2.4 GHz only)...\n", SSID);
  uint32_t t0 = millis();
  while (WiFi.status() != WL_CONNECTED && millis() - t0 < 20000) delay(250);
  if (WiFi.status() != WL_CONNECTED) { Serial.println("JOIN FAILED"); return; }
  memcpy(lockMac, WiFi.BSSID(), 6); haveLock = true;
  Serial.printf("joined ch=%d rssi=%d gw=%s\n", WiFi.channel(), WiFi.RSSI(),
                WiFi.gatewayIP().toString().c_str());
  enableCsi(); udp.begin(49161);
}

static void startSniff() {
  sniffMode = true; scorer.reset(); haveLock = false;
  WiFi.mode(WIFI_STA); WiFi.disconnect(false); esp_wifi_start(); delay(200); // disconnect(true) powers Wi-Fi off -> CSI/promiscuous fail 12289
  esp_err_t e1 = esp_wifi_set_promiscuous(true);
  esp_err_t e2 = esp_wifi_set_channel(cfgChannel, WIFI_SECOND_CHAN_NONE);
  if (e1 || e2) Serial.printf("sniff err promisc=%d ch=%d\n", e1, e2);
  enableCsi();
  Serial.printf("sniff ch=%d, locks to first MAC (ambient, no TX)\n", cfgChannel);
}

static void show() {
  Serial.printf("mode=%s ch=%d rate=%d thr=%.2f floor=%.2f base=%.3f lock=%02x:%02x:%02x:%02x:%02x:%02x\n",
    sniffMode ? "sniff" : "sta", sniffMode ? cfgChannel : WiFi.channel(),
    cfgRateHz, cfgThr, cfgFloor, scorer.baseline,
    lockMac[0], lockMac[1], lockMac[2], lockMac[3], lockMac[4], lockMac[5]);
}

// Onboard RGB LED purple (Jeremy). S3 DevKit RGB is GPIO48
// (RGB_BUILTIN when core defines it); low brightness idle,
// brighter purple on motion so the board visibly reacts.
#ifndef RGB_BUILTIN
#define RGB_BUILTIN 48
#endif
static void ledPurple(bool motion) {
  if (motion) neopixelWrite(RGB_BUILTIN, 90, 0, 140);
  else neopixelWrite(RGB_BUILTIN, 28, 0, 45);
}

void setup() {
  ledPurple(false);
  Serial.begin(115200); Serial.setTimeout(50); delay(500);
  loadCfg();  // persisted rate/thr/floor (NVS), tuned defaults first boot
  Serial.println("WiFi CSI experiment - S3 is 2.4 GHz ONLY, no 5 GHz");
  Serial.println("mode sta|sniff, ch, rate, thr, floor, base, unlock, show, help");
  if (strcmp(SSID, "CHANGE_ME") == 0) startSniff(); else startSta();
  show();
}

void loop() {
  while (ringTail != ringHead) {           // scoring in loop, not callback
    Sample s = ring[ringTail]; ringTail = (ringTail + 1) % 32;
    scorer.push(s.amps, 52, s.rssi);
  }
  if (Serial.available()) {
    String line = Serial.readStringUntil('\n'); line.trim();
    if (line == "mode sta") startSta();
    else if (line == "mode sniff") startSniff();
    else if (line == "unlock") { haveLock = false; scorer.reset(); }
    else if (line.startsWith("ch ")) {
      cfgChannel = constrain(line.substring(3).toInt(), 1, 11);
      if (sniffMode) startSniff(); else Serial.println("sta ch = AP ch");
    } else if (line.startsWith("rate ")) { cfgRateHz = constrain(line.substring(5).toInt(), 1, 100); scorer.reset(); saveCfg(); }
    else if (line.startsWith("thr ")) { float v=line.substring(4).toFloat(); if (isfinite(v)) { cfgThr=max(1.0f,v); saveCfg(); } }
    else if (line.startsWith("floor ")) { float v=line.substring(6).toFloat(); if (isfinite(v)) { cfgFloor=max(0.0f,v); saveCfg(); } }
    else if (line == "base") {
      if (scorer.emaSamples < 150) Serial.printf("warm-up: %d/150 still frames, hold still\n", scorer.emaSamples);
      else { scorer.learnBaseline(); Serial.printf("baseline=%.3f\n", scorer.baseline); }
    }
    else if (line == "defaults") { cfgRateHz=30; cfgThr=1.4f; cfgFloor=0.8f; scorer.reset(); saveCfg(); show(); }
    else if (line == "show" || line == "help") show();
    else if (line.length()) Serial.println("unknown command, try help");
  }
  uint32_t now = millis();
  if (!sniffMode && WiFi.status() == WL_CONNECTED &&
      now - lastPing >= (uint32_t)(1000 / cfgRateHz)) {
    lastPing = now;
    // DNS query (gateway:53) -> data-frame reply carrying CSI
    static const uint8_t dns[] = {0x12,0x34,0x01,0x00,0,1,0,0,0,0,0,0,
      1,'a',0,0,1,0,1};
    udp.beginPacket(WiFi.gatewayIP(), 53);
    udp.write(dns, sizeof(dns)); udp.endPacket();
  }
  if (now - lastPrint >= 500) {
    uint32_t f = frames;
    Serial.printf("CSI score=%.3f base=%.3f motion=%d rssi=%d fps=%lu dropped=%lu\n",
      scorer.lastScore, scorer.baseline, scorer.motion(cfgThr, cfgFloor) ? 1 : 0,
      scorer.rssiEma, (unsigned long)((f - framesAtPrint) * 2),
      (unsigned long)dropped);
    framesAtPrint = f; lastPrint = now;
    ledPurple(scorer.motion(cfgThr, cfgFloor));
  }
}
