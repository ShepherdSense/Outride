#include <cstdio>
#include <cmath>
#include "../wifi_csi_experiment/csi_score.h"
int main() {
  CsiScorer s; float amps[52];
  // still room: near-constant amplitudes
  for (int t = 0; t < 200; t++) {  // enough full-window scores for median baseline
    for (int i = 0; i < 52; i++) amps[i] = 20 + (i % 5) + ((t + i) % 2) * 0.1f;
    s.push(amps, 52, -55);
  }
  float still = s.lastScore; s.learnBaseline();
  bool stillMotion = s.motion(2.0f, 0.5f);
  // walking: amplitudes swing per subcarrier over time
  for (int t = 0; t < 30; t++) {
    for (int i = 0; i < 52; i++)
      amps[i] = 20 + 12 * sinf(t * 0.7f + i * 0.35f);
    s.push(amps, 52, -58);
  }
  float walk = s.lastScore; bool walkMotion = s.motion(2.0f, 0.5f);
  printf("still=%.3f base=%.3f samples=%d motion=%d walk=%.3f motion=%d rssi=%d\n",
         still, s.baseline, s.scoreCount, stillMotion, walk, walkMotion, s.rssiEma);
  if (stillMotion || !walkMotion || walk < still * 5 || s.scoreCount < 150 || s.baseline > still * 3 + 0.1f) { puts("FAIL"); return 1; }
  puts("PASS"); return 0;
}
