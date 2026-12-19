# Cooperative feeds: Sparrow, AIRSPACE, remoteid-sentinel, ADOS

EXPERIMENTAL (2026-12-11). Four earlier open-SDK finds wired into
the test build. All receive-only, all default off, all
corroboration/upgrade only (+0.10 class, freshness-weighted, one
cooperative vote per track total, never originating, never
vetoing; the RF tripwire stays detection authority). None is
hardware-verified. Cooperative broadcasts only — an RF-silent
drone emits none of these; identity is a spoofable broadcast
claim.

## Sparrow DroneID (ghostop14/sparrow-wifi, GPL-3.0)

Decodes ASTM Remote ID + DJI DroneID broadcasts, republishes as
CoT (default UDP multicast 239.2.3.1:6969 — the existing listen
group). Enable TAK multicast output in DroneID settings, then
"Sparrow DroneID tracks" in Outride Settings or LISTEN on the
home row. Drone points corroborate; operator/home/receiver
points are counted in status and never vote; Wi-Fi SSID-only detections
(receiver position) are refused; delete events honored.
Disposition affiliation is operator opinion, never a threat
call. Outride never calls the Sparrow Agent/API; no
transmit/deauth component is touched.

## AIRSPACE (numbpill3d/airspace-remote-id, MIT)

Passive Remote ID firmware for the LilyGO T-Dongle-S3; CSV over
USB serial 115200. Run `field_kit/airspace_bridge/` on the host
with the dongle; it forwards positioned rows as
`cooperative_track` JSON on UDP 49160. Blind to BLE 5 extended
advertising and Wi-Fi NAN. ID-only rows are not forwarded.

## remoteid + remoteid-sentinel (MIT / MIT OR Apache-2.0)

Rust libraries, not daemons: decode + advisory spoof grading
from raw frames. An operator sidecar wrapping the crates writes
JSON lines into `field_kit/remoteid_sentinel_bridge/`, which
forwards graded `cooperative_track` datagrams on UDP 49160.
Suspicious/spoofed claims earn no corroboration (advisory
integrity grading; nothing is downgraded). The app also runs an
advisory consistency grader over cooperative feeds (implausible
jumps, many identities on one operator position). Decode/grade
only — the encoder/transmit path is never wired.

## Altnautica ADOS (altnautica/ADOSDroneAgent, GPL-3.0-or-later)

Companion-computer drone agent; Outride polls three read routes
GET-only (`/api/telemetry`, `/api/vision/detections/latest`,
`/api/swarm/neighbors`) on `http://<host>:8080` with the pairing
key in secure storage. No command route is ever called and
redirects are refused; the key is command-capable upstream (no
read-only scope found) and travels over plain HTTP on the LAN,
so GET-only discipline is the safety property. Positioned vision
detections near ownship corroborate; ownship/swarm are
counted in status, never voted; person detections are refused.
Set host + key in Settings; default off.

## Dedupe

One drone, one vote: Remote ID / DroneID identity claims
collapse across direct Remote ID, AryaOS, Sparrow, AIRSPACE, and
the sentinel feed; the freshest cooperative candidate is the
single +0.10-class vote for a track.
