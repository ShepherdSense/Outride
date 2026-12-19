# Operator reference (computer / Android / iPhone) -> Fetch directionality

Design + build, Dec 16 2026. YOLO scratched; this is geometry, not ML.

## What a connected device can honestly give
- **GPS both ends** (operator device + ball, both fresh fixes): real
  bearing/distance ball -> operator. Drawn as cyan OP square at rim,
  labelled with metres/degrees. This is the only true compass
  geometry in the system.
- **Device heading alone** (computer compass/phone compass): a
  reference arrow only. It does NOT orient the ball — no
  magnetometer in the ball, throw orientation unknown. Label says so.
- **Placement heading**: operator places/aims the ball front on a
  known heading, records `ball_front_heading_deg` from the phone/
  computer compass beside the ball. Front sector becomes that
  heading ±60°, LOW confidence. Any accel trip after the reference
  (ball moved/kicked/rolled) invalidates it on screen. A thrown
  ball gets no sector heading until re-aimed after landing.
- **Second ball / meshed Fetch**: already plotted at real GPS
  bearing; two balls tripping narrows where a person can be, but
  sector labels stay LOW — no triangulation claim from zone data.

## Wire
UDP 49160 JSON `operator_ref` (see lib/services/operator_reference.dart).
Same JSON is the LoRa downlink frame to Fetch: compact, ~120 bytes,
10 s cadence max (airtime), gateway = LR20/computer LoRa serial.
Downlink is default OFF in the bridge (`--lora-port` explicit).
Fetch firmware does not yet parse it — ball-side use (echo/ack,
future heading-relative reporting) is a firmware follow-up; today
Outride consumes it and the bridge can transmit it to the gateway.

## Sources
- Computer: GPS puck NMEA (`--nmea-port`) or manual (`--manual`).
- Android: no in-app Outride emitter yet — any UDP sender/companion
  to the bridge `--listen-udp`, source=android. In-app EUD emitter
  is a follow-up, not built.
- iPhone: no Outride build; any UDP sender/companion emitting the
  JSON to the bridge `--listen-udp`, source=iphone. TRUE COMPASS
  REQUIRED: phone compass is magnetic, so send
  `heading_reference:"magnetic"` + `declination_deg` (east
  positive) or pre-converted `*_true_deg`; magnetic without
  declination never orients the radar. Bridge flags:
  `--heading-reference magnetic --declination DEG`.
- Stale (>60 s) or fix=false: no marker, no sector heading. Never
  last-known-forever.

## Run (Alien)
python tools/operator_ref_bridge/operator_ref_bridge.py --listen-udp 49161  # unauthenticated LAN input: trusted network only
python tools/operator_ref_bridge/operator_ref_bridge.py --manual LAT LON HDG --ball-front-heading HDG
