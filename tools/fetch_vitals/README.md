# Fetch vitals / through-wall heartbeat — evaluation 2026-12-17

Goal (Jeremy): detect people behind walls/doors by heartbeat, as
well as the YouTube Short claim. Short itself was not readable
(title only: heartbeat sensor build); treated as CLAIMED.

## Honest physics

- Heartbeat chest motion ~0.1-0.5 mm at 0.8-2 Hz; breathing
  mm-cm at 0.1-0.5 Hz, 10-100x stronger. Every real system
  measures breathing easily and heartbeat marginally, still
  subject, facing sensor, 20-60 s integration.
- Walls: drywall/wood door pass 2.4 GHz and 24 GHz with loss;
  60 GHz is heavily attenuated by walls (short wavelength,
  ~5 mm) — 60 GHz vitals modules are same-room, ≤1.5 m devices.
  Brick/concrete/metal door kills all of these at hobby power.
  Through-wall heartbeat at metres is research/military radar
  territory (high power, big aperture, long dwell), not a
  ball-sized sensor. Nobody honest sells it for $25.
- What IS achievable in Fetch form factor:
  1. Same room, still person ≤1.5 m: breathing + heartbeat
     (60 GHz module).
  2. Same room ≤6 m / through a wood door or drywall at short
     range: presence + breathing rhythm (LD2420 micro-motion +
     Wi-Fi CSI), heartbeat NOT reliably.
  3. Behind wall, moving person: disturbance/presence only
     (CSI already proven in house 2026-12-16).

## Existing Fetch sensors

- HLK-LD2420 (24 GHz FMCW, in Fetch): presence/micro-motion
  ≤6 m, motion ≤8 m, ±60°, 0.7 m gates, UART range + OT1.
  Firmware outputs presence/range/gate energy, NOT phase —
  no heartbeat number can be extracted from its outputs.
  Gate-energy time series could feed respiration estimation.
- Wi-Fi CSI (ESP32-S3, proven disturbance 2026-12-16):
  literature respiration 91% detection to 8 m single-antenna
  (SA-WiSense, ESP32); heartbeat via ML in controlled setups
  (PulseFi) — fragile, per-room training, still subject.
  We fuse CSI breathing only; CSI bpm is never reported.
- INMP441 mic: breathing rhythm corroboration at close range
  in quiet; heartbeat through air at distance = no.

## Recommendation — buy this exact one

**Seeed Studio XIAO 60GHz mmWave Breathing and Heartbeat
Sensor — MR60BHA2, SKU 114993387** (~$25 Seeed US warehouse /
$30 Mouser, checked 2026-12-17). 58-62 GHz FMCW, ADT6101P,
presence ≤6 m, breathing+heartbeat 0.4-1.5 m to chest, UART,
vendor-claimed 90% accuracy, sleep/still use. Same silicon
family as bare Hi-Link HLK-LD6002 (~$12 LCSC, 25x31.5 mm,
3.3 V >1 A, UART 1382400) — bare module is the ball-fit
option once bench-proven; kit first for bench truth.
NOT LD6002B (3D presence) or LD6002C (fall) — mutually
exclusive firmware, no vitals.
Stronger/longer: TI IWR6843ISK + MMWAVEICBOOST — vitals to
5 m with people tracking, still/seated 20 s+, but bench EVM
size/power/cost, not ball-fit. Only if 1.5 m proves too short.

## Built

`fetch_vitals.h` — pure estimator + fusion, host-tested:
Goertzel band scan, detrend, motion gate, respiration-harmonic
masking, SNR gates (heart stricter), fusion levels
0 none / 1 possible person / 2 +breathing / 3 +heartbeat.
CSI bpm deliberately never fused. Synthetic tests pass
(resp 15/min, heart 72 bpm clean; harmonics invent no bpm;
walking and noise claim nothing). Synthetic ≠ real accuracy.

## Bench proof still owed (needs hardware + Jeremy)

1. MR60BHA2 kit on bench: still subject 0.5/1.0/1.5 m vs
   pulse oximeter + counted breaths, 60 s each.
2. Through wood door / drywall at 1-3 m: expect presence +
   breathing maybe, heartbeat no — measure, don't assume.
3. CSI respiration: still subject in board-router path,
   30 s windows, counted-breath reference.
4. Only then wire into Fetch firmware/Outride voice
   ("possible person, breathing about N a minute").

## Home-size range (Jeremy, 2026-12-17)

Single-family home = 10-20 m across, 2-4 walls between rooms.
No single ball-sized sensor does heartbeat through that:
- 60 GHz: wall loss kills it; same-room ≤1.5 m vitals only.
- 24 GHz LD2420: presence through 1 drywall/wood door at
  short range plausible, unproven; 2+ walls / 10 m+ no.
- 2.4 GHz CSI: best wall penetration we own; disturbance
  proven in-house; respiration needs still subject in the
  TX-RX path, heartbeat not reliable at home range.
Realistic home architecture = multiple Fetch nodes, one per
room/zone, meshed (LoRa/Wi-Fi), each doing presence+breathing
in its room; heartbeat only where a 60 GHz node is within
1.5 m of a still person (bed/chair). Coverage by placement,
not by one stronger sensor. TI IWR6843 class extends vitals
to ~5 m same-room, still not whole-home through walls.

Review 2026-12-17: SNR gates raised (resp 18, heart 30;
noise FP 2/100 seeds), harmonics 2x-8x masked, sliding
window, fusion requires still+SNR, mic corroboration only.
Remaining before firmware wiring: uniform resampling of CSI
timestamps, absolute amplitude floor per source, motion
metric band-limited, ESP32 static allocation + Hann
precompute, bench proof vs reference. Heartbeat stays -1
until bench-proven.
