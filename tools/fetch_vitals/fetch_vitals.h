// Fetch vitals estimator — pure, host-testable, no Arduino deps.
//
// HONEST SCOPE (2026-12-17 evaluation):
//  - Input is a 1-D micro-motion time series: CSI amplitude ratio,
//    LD2420 gate energy, or a future 60 GHz module's phase output.
//    It is NOT a medical device and never outputs identity.
//  - Respiration (0.10-0.50 Hz, chest moves mm-cm) is the robust
//    signal. Heartbeat (0.80-2.00 Hz, chest moves ~0.1-0.5 mm) is
//    10-100x weaker and sits under respiration harmonics; it is
//    reported ONLY when its spectral peak clearly beats the local
//    noise floor AND gross motion is absent. Otherwise bpm = -1.
//  - Any gross motion (walking, ball moving, fan) invalidates the
//    window. Vitals need a still subject, ~20-30 s, facing sensor.
//  - Mic envelope may corroborate breathing rhythm only. A mic at
//    arm's length does not hear a heartbeat through air; we never
//    claim bpm from audio.
#pragma once
#include <math.h>
#include <string.h>

struct VitalsEstimate {
  float resp_per_min = -1;   // -1 = not estimable this window
  float heart_bpm = -1;      // -1 = not estimable (the common case)
  float resp_snr = 0;        // peak / median band power
  float heart_snr = 0;
  float motion_rms = 0;      // detrended RMS, input units
  bool still = false;
};

struct VitalsEstimator {
  static const int kMax = 2048;      // 30 s at 50 Hz = 1500
  float buf[kMax];
  int n = 0;
  float fs = 50.0f;                  // sample rate Hz
  // Gross-motion gate in input units; tune per source. CSI ratio
  // series ~0.01 still / >0.1 walking; gate energy differs.
  float motion_gate = 0.05f;
  float resp_snr_min = 18.0f;
  float heart_snr_min = 30.0f;        // stricter: harmonics live here

  void reset(float sample_rate_hz) { n = 0; fs = sample_rate_hz; }
  void push(float x) {
    if (!(x == x) || x > 1e30f || x < -1e30f) return;  // NaN/Inf dropped
    if (n >= kMax) { int drop = kMax / 4;
      memmove(buf, buf + drop, (kMax - drop) * sizeof(float)); n -= drop; }
    buf[n++] = x;
  }

  // Goertzel power at f Hz over detrended, Hann-windowed series.
  float powerAt(const float* x, int m, float f) const {
    float w = 2.0f * 3.14159265f * f / fs;
    float cw = cosf(w), coeff = 2.0f * cw;
    float s0 = 0, s1 = 0, s2 = 0;
    for (int i = 0; i < m; i++) {
      float hann = 0.5f - 0.5f * cosf(2.0f * 3.14159265f * i / (m - 1));
      s0 = x[i] * hann + coeff * s1 - s2;
      s2 = s1; s1 = s0;
    }
    float p = s1 * s1 + s2 * s2 - coeff * s1 * s2;
    return p > 0 ? p : 0;
  }

  // Scan [f0,f1] in 0.01 Hz steps; returns peak freq, sets snr =
  // peak / median power in band. exclude_hz>0 masks +-0.03 Hz
  // around it (respiration harmonics when hunting heartbeat).
  float scanBand(const float* x, int m, float f0, float f1,
                 float& snr, float exclude_hz = -1) const {
    float powers[256]; int cnt = 0;
    float best_f = -1, best_p = -1;
    for (float f = f0; f <= f1 + 1e-6f && cnt < 256; f += 0.01f) {
      float p = powerAt(x, m, f);
      powers[cnt++] = p;
      bool masked = false;
      if (exclude_hz > 0) for (int k = 2; k <= 8; k++)
        if (fabsf(f - exclude_hz * k) < 0.08f) masked = true;
      if (!masked && p > best_p) { best_p = p; best_f = f; }
    }
    // median
    float tmp[256]; memcpy(tmp, powers, cnt * sizeof(float));
    for (int i = 1; i < cnt; i++) { float v = tmp[i]; int j = i - 1;
      while (j >= 0 && tmp[j] > v) { tmp[j + 1] = tmp[j]; j--; } tmp[j + 1] = v; }
    float med = cnt ? tmp[cnt / 2] : 0;
    snr = (med > 1e-12f && best_p > 0) ? best_p / med : 0;
    return best_f;
  }

  VitalsEstimate estimate() const {
    VitalsEstimate out;
    if (n < (int)(fs * 15)) return out;          // need >=15 s
    static float x[kMax];
    // Detrend: remove mean + linear slope (slow drift kills 0.1 Hz).
    double mean = 0; for (int i = 0; i < n; i++) mean += buf[i];
    mean /= n;
    double num = 0, den = 0, mid = (n - 1) / 2.0;
    for (int i = 0; i < n; i++) { double d = i - mid; num += d * (buf[i] - mean); den += d * d; }
    double slope = den > 0 ? num / den : 0;
    double ss = 0;
    for (int i = 0; i < n; i++) {
      x[i] = (float)(buf[i] - mean - slope * (i - mid));
      ss += (double)x[i] * x[i];
    }
    out.motion_rms = (float)sqrt(ss / n);
    out.still = out.motion_rms < motion_gate;
    if (!out.still) return out;                  // motion swamps vitals

    float rf = scanBand(x, n, 0.10f, 0.50f, out.resp_snr);
    if (rf > 0 && out.resp_snr >= resp_snr_min) out.resp_per_min = rf * 60.0f;

    // Heartbeat: mask respiration harmonics 2x,3x,4x by scanning
    // with the strongest mask first; require higher SNR.
    float hf = scanBand(x, n, 0.80f, 2.00f, out.heart_snr,
                        rf > 0 && out.resp_per_min > 0 ? rf : -1);
    bool harmonic = false;
    if (rf > 0) for (int k = 2; k <= 8; k++)
      if (fabsf(hf - rf * k) < 0.08f) harmonic = true;
    if (hf > 0 && !harmonic && out.heart_snr >= heart_snr_min)
      out.heart_bpm = hf * 60.0f;
    return out;
  }
};

// Fusion verdict across Fetch's existing sensors. Presence comes
// from LD2420 (micro-motion to ~6 m); respiration may come from
// CSI series; heartbeat only from a real vitals source (60 GHz
// module phase / TI-class radar) passing the SNR gate above.
// Confidence is capped: this upgrades "possible person" to
// "possible person, breathing ~N/min" — never identity, never a
// medical reading.
struct VitalsFusion {
  bool ld2420_present = false;
  float ld2420_range_m = -1;
  VitalsEstimate csi;          // from Wi-Fi CSI amplitude series
  VitalsEstimate radar60;      // from 60 GHz module, if fitted
  bool mic_breath_rhythm = false;  // envelope periodicity only

  // 0 none, 1 possible person, 2 +breathing, 3 +heartbeat
  int level() const {
    bool breathing = (csi.resp_per_min > 0 && csi.still && csi.resp_snr >= 18) ||
                     (radar60.resp_per_min > 0 && radar60.still);
    bool heartbeat = radar60.heart_bpm > 0 && radar60.still;  // CSI bpm never fused
    if (!ld2420_present && !breathing && !heartbeat) return 0;
    if (heartbeat && (ld2420_present || breathing)) return 3;
    if (breathing && ld2420_present) return 2;
    return 1;
  }
  float respPerMin() const {
    if (radar60.resp_per_min > 0) return radar60.resp_per_min;
    return csi.resp_per_min;
  }
  float heartBpm() const { return radar60.heart_bpm; }
};
