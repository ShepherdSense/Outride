// Host test: synthetic micro-motion series. Proves arithmetic and
// gating only — NOT real-world accuracy. Real proof needs a still
// subject + reference (pulse oximeter / counted breaths) on bench.
#include "../fetch_vitals.h"
#include <stdio.h>
#include <stdlib.h>
static int fails = 0;
#define CHECK(c, m) do { if (!(c)) { printf("FAIL %s\n", m); fails++; } \
                         else printf("ok   %s\n", m); } while (0)
static float noise() { return (rand() / (float)RAND_MAX - 0.5f) * 0.004f; }

int main() {
  srand(42);
  const float fs = 50.0f; const int N = 1500;  // 30 s

  { // Breathing 15/min (0.25 Hz) + heartbeat 72 bpm (1.2 Hz), still.
    VitalsEstimator e; e.reset(fs);
    for (int i = 0; i < N; i++) { float t = i / fs;
      e.push(0.02f * sinf(2 * 3.14159f * 0.25f * t) +
             0.004f * sinf(2 * 3.14159f * 1.20f * t) + noise()); }
    VitalsEstimate v = e.estimate();
    printf("resp=%.1f snr=%.1f heart=%.1f snr=%.1f rms=%.4f\n",
           v.resp_per_min, v.resp_snr, v.heart_bpm, v.heart_snr, v.motion_rms);
    CHECK(v.still, "still subject passes motion gate");
    CHECK(v.resp_per_min > 13 && v.resp_per_min < 17, "respiration ~15/min");
    CHECK(v.heart_bpm > 66 && v.heart_bpm < 78, "heartbeat ~72 bpm when clean");
  }
  { // Breathing only, strong harmonics, no heartbeat -> no fake bpm.
    VitalsEstimator e; e.reset(fs);
    for (int i = 0; i < N; i++) { float t = i / fs;
      float s = sinf(2 * 3.14159f * 0.30f * t);
      e.push(0.02f * s + 0.008f * s * s * s + noise()); }  // harmonic-rich
    VitalsEstimate v = e.estimate();
    printf("resp=%.1f heart=%.1f heart_snr=%.1f\n", v.resp_per_min, v.heart_bpm, v.heart_snr);
    CHECK(v.resp_per_min > 16 && v.resp_per_min < 20, "respiration ~18/min");
    CHECK(v.heart_bpm < 0, "no heartbeat invented from harmonics");
  }
  { // Walking: gross motion invalidates everything.
    VitalsEstimator e; e.reset(fs);
    for (int i = 0; i < N; i++) { float t = i / fs;
      e.push(0.3f * sinf(2 * 3.14159f * 1.8f * t) + noise() * 10); }
    VitalsEstimate v = e.estimate();
    CHECK(!v.still && v.resp_per_min < 0 && v.heart_bpm < 0,
          "gross motion -> no vitals claimed");
  }
  { // Empty room noise -> nothing.
    VitalsEstimator e; e.reset(fs);
    for (int i = 0; i < N; i++) e.push(noise());
    VitalsEstimate v = e.estimate();
    printf("noise resp=%.1f snr=%.1f heart=%.1f snr=%.1f\n",
           v.resp_per_min, v.resp_snr, v.heart_bpm, v.heart_snr);
    CHECK(v.resp_per_min < 0 && v.heart_bpm < 0, "noise floor -> no vitals");
  }
  { // Fusion levels + CSI bpm never fused as heartbeat.
    VitalsFusion f; f.ld2420_present = true; f.ld2420_range_m = 3.0f;
    CHECK(f.level() == 1, "LD2420 alone = possible person");
    f.csi.resp_per_min = 14; f.csi.heart_bpm = 70; f.csi.still = true; f.csi.resp_snr = 50;
    CHECK(f.level() == 2 && f.heartBpm() < 0,
          "CSI breathing upgrades; CSI bpm not fused");
    f.radar60.heart_bpm = 71; f.radar60.resp_per_min = 14; f.radar60.still = true;
    CHECK(f.level() == 3 && f.heartBpm() == 71, "60GHz heartbeat = level 3");
    VitalsFusion g; CHECK(g.level() == 0, "nothing = level 0");
  }
  { // Multi-seed noise: false-positive rate must be low.
    int fp = 0;
    for (int seed = 0; seed < 100; seed++) { srand(seed * 7919 + 1);
      VitalsEstimator e; e.reset(fs);
      for (int i = 0; i < N; i++) e.push(noise() * 3);
      VitalsEstimate v = e.estimate();
      if (v.resp_per_min > 0 || v.heart_bpm > 0) fp++; }
    printf("noise false positives %d/100\n", fp);
    CHECK(fp <= 2, "noise FP rate <=2%");
  }
  { // Clipped breathing waveform, no heartbeat -> no fake bpm.
    VitalsEstimator e; e.reset(fs);
    for (int i = 0; i < N; i++) { float t = i / fs;
      float s = sinf(2 * 3.14159f * 0.25f * t);
      if (s > 0.5f) s = 0.5f; if (s < -0.5f) s = -0.5f;
      e.push(0.03f * s + noise()); }
    VitalsEstimate v = e.estimate();
    printf("clipped resp=%.1f heart=%.1f\n", v.resp_per_min, v.heart_bpm);
    CHECK(v.heart_bpm < 0, "clipped breathing invents no bpm");
  }
  printf(fails ? "FAILURES %d\n" : "ALL PASS\n", fails);
  return fails ? 1 : 0;
}
