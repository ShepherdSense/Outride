# voxl-outride-bridge

Read-only perception bridge: a VOXL 2 / VOXL 2 Mini board's cameras
and VIO become one more Outride sensor. `voxl-tflite-server`
detections and `voxl-open-vins-server` VIO pose flow into Outride's
Sensor Protocol as UDP 49160 JSON; the app shows them on the Sensors
grid card (`VOXL / Modal AI`) and the Drone tab panel, and uses them
for upgrade-only track corroboration.

**Defensive-only, perception-only.** This program READS two MPA
pipes and SENDS UDP. It never writes to a control pipe, never sends
`set_cam` or any command, never talks MAVLink, never touches the
autopilot. Outride sends nothing to the aircraft.

> **Sandbox honesty:** the mapping unit (`voxl_translate.c`) is
> host-tested here (`make test`, 30 checks, system gcc). The full
> bridge binary **CANNOT be compile-checked in this sandbox — there
> is no voxl-cross toolchain here.** It is compile-checked on the
> VOXL board / in the voxl-cross image as bench step 2 below. Do
> not claim otherwise.

## Files

| file | role |
|---|---|
| `voxl-outride-bridge.c` | bridge main: MPA subscriptions, UDP, config, rate limits, dedup |
| `voxl_translate.c` / `.h` | pipe-independent mapping (structs → Sensor Protocol JSON) |
| `test_harness.c` | host test: canned structs → exact JSON (see `make test`) |
| `stub_headers/pipe_interfaces/` | host-test stubs of the SDK headers (NOT the SDK) |
| `voxl-outride-bridge.conf.example` | config template |
| `voxl-outride-bridge.service` | systemd unit |
| `Makefile` | board build + host test |

## What it reads — and nothing else

- MPA pipe `<tflite_pipe>` (default `mobilenet_tflite_data`):
  one `ai_detection_t` per detection → `DETECT`.
- MPA pipe `<vio_pipe>` (default `ov`): `vio_data_t` → `POSE`.
- Nothing else. No control pipes, no MAVLink, no autopilot.

On a missing pipe the bridge logs and keeps running without that
feed (the libmodal-pipe simple helper auto-reconnects when the
server appears). Degrade, never crash.

## Mapping (spec §5–§6)

- **Bearing (ESTIMATE):** box center `cx = (x_min + x_max) / 2`
  in NORMALIZED 0..1 frame coordinates; `bearing_rel =
  (cx - 0.5) * hfov_deg`; `bearing_deg = (heading + bearing_rel)
  % 360` when heading is known, else omitted. Pinhole
  approximation — no lens-distortion correction in v1.
- **Range:** `dist_m` is always null in v1 (no depth source).
  Never estimated from box size.
- **Rate limits:** at most one DETECT per (label, camera) per
  second; POSE at most 2 Hz; STATUS + announce every 30 s.
- **Confidence floor:** detections below `min_confidence`
  (default 0.5) are not forwarded.
- **VIO position is LOCAL-FRAME** (meters relative to takeoff,
  FRD) — it is NOT GPS and is never presented as lat/lon.

## Install (on the VOXL board)

```sh
# 1. Build with the voxl-cross image (see "Build" below), then copy
#    the binary, config and unit to the board — or build on the board
#    if it has the SDK dev packages.
# 2. Install:
sudo make install
# 3. Edit the config: sensor id, camera HFOV(s), app IP (or leave
#    the broadcast default — then this step is a no-op on a shared LAN).
sudo nano /etc/modalai/voxl-outride-bridge.conf
# 4. Make sure the perception servers are running, then enable:
sudo systemctl enable --now voxl-outride-bridge
```

## Build

```sh
# In the voxl-cross docker image (or on the board with the SDK):
make            # cross-compiles voxl-outride-bridge (ARM64)
make install    # installs binary + config + unit (on the board)

# Host test — runs in this sandbox with system gcc, no SDK:
make test       # builds + runs test_harness (30 checks)
```

If `make` fails on the board, check first: SDK headers present
(`modal_pipe_client.h`, `pipe_interfaces/ai_detection_t.h`,
`pipe_interfaces/vio_data_t.h`), `libmodal_pipe` linkable
(`-lmodal_pipe`), and the `CROSS`/`SDK_INC`/`SDK_LIB` variables
at the top of the Makefile. The API used is the documented MPA
client API (`pipe_client_set_simple_helper_cb` /
`pipe_client_open` / `pipe_client_close_all`); if the installed
SDK's signatures differ, the board build is where that surfaces —
fix the call sites against the installed headers, don't guess.

## Verify

```sh
# Detections flow on the board:
voxl-inspect-detections tflite_data -a
# Bridge is alive and announcing:
journalctl -u voxl-outride-bridge -f
# In Outride (Experimental sensors ON): the VOXL card appears and
# flips to Connected; the Drone tab panel lists cameras + model.
```

## Unverified conventions — confirm on the bench

These are **not** pinned by ModalAI's public docs pages and must be
confirmed against the installed SDK headers + a known target before
trusting bearings (spec §3, §10.2):

1. **Box coordinates** — v1 assumes NORMALIZED 0..1 (as used by
   the voxl-portal overlay). If the installed server sends pixels,
   the bridge drops the detection (fail-safe) and the journal shows
   skips. Confirm with `voxl-inspect-detections -a` + a known
   target; if pixels, record the frame size and fix the mapping.
2. **VIO yaw** — heading comes from `R_imu_to_vio` via
   `atan2(R[1][0], R[0][0])` plus `heading_offset_deg` (the
   takeoff compass heading). Confirm the sign/reference against a
   compass: stand the drone at a known heading and check the POSE
   heading in the app. If it is mirrored/offset, fix the formula
   or the offset — do not ship a wrong heading. Until
   `heading_offset_deg` is set in the config, the bridge sends NO
   absolute heading at all (fail-safe default — bearings stay
   nose-relative).
3. **VIO_STATE_* codes** — the numeric state codes are taken from
   the installed header. Out-of-range codes fail safe (unknown
   states map to FAILED, never used for geometry) but kill
   corroboration; the bench check (VIO OK → pose usable) catches
   it. (A permutation *within* {0, 1, 2} would not be caught by
   the mapping — e.g. INITIALIZING read as OK — so the bench
   check must confirm the actual codes, not just that the
   mapping runs.)
4. **HFOV** — `hfov_deg` in the config is a placeholder (60.0)
   until set from the camera datasheet / voxl-camera-server
   config. Bearings scale linearly with it.
5. **AI_DETECTION_MAGIC_NUMBER** — the magic stamped by
   `voxl-tflite-server` into every detection. The stub headers
   carry a placeholder value (`0xABCD1234`) for the host harness
   only; the board build uses the SDK header's constant. Confirm
   the real value against the installed SDK header before
   trusting the magic check on the board.

## Bench steps (spec §10.2 — NOT done here)

1. On the board: `voxl-configure-tflite` (YOLOv11n, hires camera),
   `systemctl restart voxl-tflite-server`;
   `voxl-inspect-detections tflite_data -a` — confirm detections
   flow and note the box coordinate convention (item 1 above).
2. Build the bridge (above), copy to the board, edit the config
   (sensor id, camera HFOV, app IP or broadcast),
   `systemctl enable --now voxl-outride-bridge`.
3. In Outride (Experimental sensors ON): the VOXL card appears and
   flips to Connected; the Drone tab panel lists cameras + model.
4. Known-target check: stand a person at a known bearing from the
   drone, confirm the DETECT bearing is within ~25° and the label
   reads `person`; confirm VIO pose moves sanely when the drone is
   carried (position relative to takeoff).
5. Negative checks: stop `voxl-tflite-server` → card goes Standby,
   never a confident wrong answer; kill VIO → pose shows FAILED,
   DETECTs stop corroborating (boost 0).

## License note (spec §9)

The VOXL SDK is open source per ModalAI's own pages; per-component
LICENSE files were NOT verified from the Outride sandbox
(gitlab.com is blocked for fetches there). **No ModalAI code is
vendored, copied, or linked into Outride in this build**: the
bridge is written fresh from the documented struct layouts and
links `libmodal-pipe` only at build time on the VOXL board
(runtime link, not vendored). The bridge itself is GPLv3,
matching Outride. Before ANY vendoring of ModalAI code into
Outride, read the LICENSE file of each repo touched and record
the finding in the spec — if a component is NOT GPLv3-compatible,
consume it via the protocol only (which is what this build
already does).
