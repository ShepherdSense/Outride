// Pure scoring logic for Wi-Fi CSI experiment (host-testable).
// Input: per-subcarrier amplitudes from one received frame.
// Motion score = mean over subcarriers of rolling variance of
// mean-normalised amplitude. Still room -> low; body moving in
// the TX->RX path -> amplitudes fluctuate -> score rises.
// This is a disturbance detector, NOT imaging, NOT a count,
// NOT a bearing/range measurement.
#pragma once
#include <math.h>
#include <string.h>

struct CsiScorer {
  static const int kMaxSub = 64;
  static const int kWin = 20;
  float hist[kWin][kMaxSub];
  int nSub = 0, head = 0, filled = 0;
  float baseline = -1;      // learned still-room score
  float lastScore = 0;
  float scoreEma = -1, scoreVarEma = 0;  // slow score stats for baseline
  int emaSamples = 0;                    // full-window scores in EMA
  static const int kScoreRing = 300;     // ~6 s at 50 fps
  float scoreRing[kScoreRing]; int scoreHead = 0, scoreCount = 0;
  int rssiEma = 0; bool rssiInit = false;

  void reset() { nSub = 0; head = 0; filled = 0; baseline = -1; lastScore = 0; scoreEma = -1; scoreVarEma = 0; emaSamples = 0; scoreHead = 0; scoreCount = 0; rssiInit = false; }

  // amps: n amplitude values. Returns motion score (>=0), or -1 if unusable.
  float push(const float* amps, int n, int rssi) {
    if (n < 8) return -1;
    if (n > kMaxSub) n = kMaxSub;
    float mean = 0; for (int i = 0; i < n; i++) mean += amps[i];
    mean /= n;
    if (mean < 1e-6f) return -1;
    if (nSub != n) { nSub = n; head = 0; filled = 0; }
    for (int i = 0; i < n; i++) hist[head][i] = amps[i] / mean; // AGC-normalise
    head = (head + 1) % kWin;
    if (filled < kWin) filled++;
    if (!rssiInit) { rssiEma = rssi; rssiInit = true; }
    else rssiEma = (rssiEma * 7 + rssi) / 8;
    if (filled < 8) return -1;
    float total = 0;
    for (int s = 0; s < nSub; s++) {
      float m = 0; for (int t = 0; t < filled; t++) m += hist[t][s];
      m /= filled;
      float v = 0; for (int t = 0; t < filled; t++) { float d = hist[t][s] - m; v += d * d; }
      total += v / filled;
    }
    lastScore = (float)(total / nSub * 1000.0); // readable scale
    if (filled >= kWin) {  // baseline stats only on a full window
      emaSamples++;
      scoreRing[scoreHead] = lastScore;
      scoreHead = (scoreHead + 1) % kScoreRing;
      if (scoreCount < kScoreRing) scoreCount++;
      if (scoreEma < 0) { scoreEma = lastScore; scoreVarEma = 0; }
      else {
        float d = lastScore - scoreEma;
        scoreEma += 0.02f * d;                    // ~50-frame time constant
        scoreVarEma += 0.02f * (d * d - scoreVarEma);
      }
    }
    return lastScore;
  }

  // Baseline = 10th PERCENTILE of recent scores. A single instant
  // false-trips (bench 2026-12-16 sniff); mean+2sigma over-inflates
  // if warm-up catches a disturbance and then nothing trips (STA
  // bench same day: base 6.48 vs still median 2.90; median itself
  // hit 26.7 when warm-up overlapped sustained house motion).
  // 10th percentile tracks the still floor unless motion fills
  // >90% of the window. Still hold still during warm-up if able.
  void learnBaseline() {
    if (scoreCount < 20) { baseline = lastScore; return; }
    float tmp[kScoreRing];
    for (int i = 0; i < scoreCount; i++) tmp[i] = scoreRing[i];
    for (int i = 1; i < scoreCount; i++) {  // insertion sort, n<=300
      float v = tmp[i]; int j = i - 1;
      while (j >= 0 && tmp[j] > v) { tmp[j + 1] = tmp[j]; j--; }
      tmp[j + 1] = v;
    }
    baseline = tmp[scoreCount / 10];
  }
  // motion if score exceeds baseline*factor + floor
  bool motion(float factor, float floorScore) const {
    if (baseline < 0) return false;
    return lastScore > baseline * factor + floorScore;
  }
};
