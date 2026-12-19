# Wi-Fi CSI experiment (spare ESP32-S3)

Defensive sensing only. Bench experiment, not Fetch firmware.

## The honest headline
**ESP32-S3 is 2.4 GHz only.** It cannot pulse, join, or sense
5 GHz / 6 GHz Wi-Fi — no firmware changes that, the radio isn't
there. This sketch tests the *theory* (pulse -> reply CSI ->
disturbance score) at 2.4 GHz with hardware already on hand.

5 GHz CSI hardware options, when/if wanted:
- **ESP32-C5** — only dual-band ESP32 (2.4+5 GHz Wi-Fi 6, 20 MHz
  ax, VHT20 at 5 GHz). ESPectre supports it with `BAND_5G`;
  detection quality at 5 GHz is uncharacterised upstream.
- **Raspberry Pi 3B+/4/5 + Nexmon CSI** — BCM43455c0, 5 GHz
  802.11ac up to 80 MHz. GPL-3.0, firmware patching, fiddly.
- **Linux + Intel AX200/AX210 + FeitCSI** (GPL-3.0, open) or
  PicoScenes (licensed core) — widest bandwidth (160 MHz),
  2x2 MIMO, best data, not ball-sized.

## What "pulse" really means
One antenna cannot hear its own echo. The board transmits
(ping/UDP/probe), the *other* radio replies, and CSI is measured
on that reply. Sensing zone = rough cigar (Fresnel) between the
two radios. Score = subcarrier amplitude variance vs still-room
baseline. Not imaging, not a count, not range/bearing. A still
person fades into baseline — this detects *disturbance/motion*.

## Flash (at the house, spare S3 only)
1. Arduino IDE, ESP32 core 3.x, board = ESP32S3 Dev Module.
2. Edit SSID/PASS in the sketch (2.4 GHz network), or leave
   CHANGE_ME to boot into sniff mode.
3. Upload, serial 115200.

## Test plan
1. Place S3 so the walk path is *between* S3 and router.
2. Empty room, hold still 5 s, send `base`.
3. Walk the path, cross it, walk adjacent room, sit still.
   Watch `score` vs `base`, `motion`, `frames` (frame rate =
   sample rate; low frames = weak test).
4. Tune: `rate 20|50|100`, `thr 1.5|2|3`, `floor 0.2|0.5|1`.
5. `mode sniff`, `ch 1|6|11` — ambient-only comparison.
6. Log: still score, walk score, false trips/min empty,
   detection on crossing. That ratio is the verdict.

Pass bar to take it further: walk score consistently >5x still
score and near-zero empty-room trips at a fixed threshold.
Anything less = corroboration layer at best, never authority —
same rule as every other Fetch sensor.

## Repos behind this (verdicts)
- espressif/esp-csi — Apache-2.0, official examples
  (csi_send/csi_recv/csi_recv_router ping pattern). **Adopt pattern.**
- francescopace/espectre — GPLv3 (+commercial), on-device motion
  detector, S3 + C5 5 GHz. **Steal ideas; GPLv3-compatible with
  Outride, but don't vendor without review.**
- seemoo-lab/nexmon_csi — GPL-3.0, Pi 5 GHz ac CSI. **Bench only.**
- KuskoSoft/FeitCSI — GPL-3.0, AX200/210. **Bench reference.**
- ruvnet/RuView — MIT, big claims (pose/vitals), accuracy
  admitted synthetic in places. **Skip as authority.**
