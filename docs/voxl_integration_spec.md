# VOXL / Modal AI Sensor Integration Spec

Status: SPEC — build in progress on `feature/voxl-sensor` (from v0.31.0 line
`140efe2`). No publish. No release/tag/branch push until Jeremy decides.

## 1. Goal

Integrate Modal AI's VOXL perception stack into Outride as a **sensor feed**,
so a VOXL-equipped drone (Starling 2 / Starling 2 Max / Stinger, or any
VOXL 2 / VOXL 2 Mini board) becomes one more sensing node for the team:
its cameras' object detections and its VIO pose flow into Outride's
Sensor Protocol, corroborate tracks at track/confidence level, and show
up under the **Drone** section (Sensors grid card + Drone tab panel).

Jeremy's vision for this build: **plug-and-play native integration** — when
someone plugs a system into Outride it should just connect and work, no
fiddling. This integration is also the **TEMPLATE pattern** later sensor
integrations follow (see `sensor_integration_template.md`).

## 2. Hard boundaries

- **Defensive-only, perception-only.** Consume VOXL PERCEPTION data only:
  object detections, VIO pose, camera availability/status. No flight
  control, no piloting commands, no autonomy commands to the drone,
  nothing weapon-related. Outride sends nothing to the aircraft — the
  Drone tab's existing "VIEWER ONLY" rule extends to VOXL.
- **No video stream in v1.** Detections (objects/tracks with confidence)
  are the team-visible camera output. Live video streaming is explicitly
  out of scope; if a cheap path appears, note it as a follow-up, do not
  build it.
- **Never veto.** VOXL corroborates/upgrades only. The RF tripwire stays
  detection authority. A VOXL detection can raise a track's displayed
  confidence; absence of a detection means nothing (occlusion, night,
  facing away, model blind spot).
- **No vendoring of ModalAI code.** Outride gains only new Dart code
  written for this integration. The bridge is written fresh against the
  documented interface (see §3). Before ANY vendoring, verify the LICENSE
  file of each repo touched (§9).
- **Excluded by design:** `voxl-nano-tracker` — it can command vehicle yaw
  (VFC / AOI yaw tracking). Never consume it, never command through it.
  `voxl-tflite-server` is the perception source: ModalAI documents it as
  **display-only — it never influences flight**.
- **Do not touch** the v0.30.0 branch/finish or the v0.31.0 release/tag/
  fix loop. This branch is feature work only.

## 3. Verified VOXL facts (docs.modalai.com, checked 2026-12-01)

Sources: `docs.modalai.com/voxl-tflite-server/`,
`docs.modalai.com/ai-detection-setup-guide/`,
`docs.modalai.com/voxl-open-vins-pipes/`,
`docs.modalai.com/flying-with-vio/`, `docs.modalai.com/mpa/`,
`docs.modalai.com/voxl-sdk/`. SDK 1.8.1 is the current doc version
(1.8.0 released 2026-10-12).

### 3.1 Detection source — voxl-tflite-server

- Runs LiteRT (TensorFlow Lite) models on the QRB5165 (GPU/NNAPI/CPU
  delegates). YOLOv5/v8/v11, MobileNet-SSD, EfficientNet, FastDepth,
  DeepLab supported. Config: `/etc/modalai/voxl-tflite-server.conf`
  via the `voxl-configure-tflite` wizard. One model + one camera per
  server instance; multiple instances via distinct `output_pipe_prefix`.
- Publishes one packed struct per detection on the MPA metadata pipe
  `<output_pipe_prefix>_tflite_data` (default `mobilenet_tflite_data`;
  un-prefixed `tflite_data` when `allow_multiple` is false):

```c
typedef struct ai_detection_t {
    uint32_t magic_number;
    int64_t  timestamp_ns;
    uint32_t class_id;
    int32_t  frame_id;
    char     class_name[BUF_LEN];
    char     cam[BUF_LEN];
    float    class_confidence;
    float    detection_confidence;
    float    x_min;
    float    y_min;
    float    x_max;
    float    y_max;
} __attribute__((packed)) ai_detection_t;
```

- Verify detections flow on the board with
  `voxl-inspect-detections tflite_data -a` (add prefix if set) and in
  `voxl-portal`. Detection thresholds are compile-time constants
  (YOLOv8/v11 score 0.45 / confidence 0.25 / NMS 0.5; SSD/MobileNet 0.6).
- **Coordinate convention NOT fully pinned by the docs page**: `x_min` /
  `y_min` / `x_max` / `y_max` are the detection box in the frame. The
  bridge SHALL determine the convention (normalized 0..1 vs pixels)
  from the installed `voxl-tflite-server` source / headers on the board
  at build time and record it in the bridge README. v1 assumes
  normalized 0..1 (as used by the voxl-portal overlay); the bench step
  (§10) verifies it against a known target before trusting bearings.
- ROS path (alternative consumer, not v1): `voxl-mpa-to-ros` publishes
  `AiDetectionMsg` on ROS topic `tflite_data` automatically when the
  server runs.

### 3.2 Pose source — voxl-open-vins-server (VIO)

- Primary VIO output pipe: `/run/mpa/ov`, publishing `vio_data_t`
  (`pipe_interfaces/vio_data_t.h`): `timestamp_ns`,
  `T_imu_wrt_vio` (position), `R_imu_to_vio` (rotation),
  `vel_imu_wrt_vio`, `quality`, `state`
  (`VIO_STATE_INITIALIZING` / `VIO_STATE_OK` / `VIO_STATE_FAILED`),
  `error_code`, `n_feature_points`. Legacy QVIO pipe is `qvio`;
  current SKUs run Open-VINS as primary (`vio_pipe: "ov"` in
  `voxl-vision-hub.conf`).
- **VIO position is LOCAL-FRAME** (meters relative to the VIO origin /
  takeoff, FRD conventions) — it is NOT GPS. The bridge and the app
  MUST NEVER present VIO coordinates as latitude/longitude or plot
  them on the map as a GPS fix. GPS position, when the aircraft has
  it, is a separate source (PX4/MAVLink) and is a follow-up, not v1.
- `voxl-vision-hub` subscribes to the same pipe for flight; the bridge
  is an additional read-only subscriber (MPA supports many clients per
  pipe).

### 3.3 Cameras

- `voxl-camera-server` publishes one MPA pipe per enabled camera
  (e.g. `hires_small_color`, `tracking_front`). The tflite instance's
  `input_pipe` names the camera feeding detection. Camera availability
  in v1 = the camera(s) named in the bridge config + tflite running
  state, reported in the STATUS heartbeat (§5.3).

### 3.4 What the bridge reads — and nothing else

- MPA pipes: `<prefix>_tflite_data` (detections), `/run/mpa/ov` (VIO
  pose). Read-only subscriptions via libmodal-pipe. The bridge NEVER
  writes to a control pipe, NEVER sends `set_cam` or any command, NEVER
  talks MAVLink to the autopilot. If a pipe is absent, the bridge logs
  and keeps running without that feed (degrade, never crash).

## 4. Architecture

```
VOXL 2 board (Linux ARM64, on the drone)
  voxl-tflite-server ── MPA pipe *_tflite_data ──┐
  voxl-open-vins-server ── MPA pipe /run/mpa/ov ──┤
                                                  ▼
                                   field_kit/voxl_bridge/
                                   voxl-outride-bridge (C, libmodal-pipe)
                                     read-only pipe subscriptions
                                     maps structs → Sensor Protocol JSON
                                     UDP → app IP (or subnet broadcast)
                                                  │
                                                  ▼ UDP 49160
Outride app (Flutter, Windows/Android)
  NodeUdpHub (shared 49160 listener)
    → GenericSensorDriver._onDatagram
        → SensorEvent.parseEvent (DETECT / POSE / VOXL_STATUS)
        → SensorObservation store (DETECT) + VOXL node state
          (POSE / STATUS / announce)
    → AppState.voxlNodes / latestVoxlDetections
        → Sensors grid card "VOXL / Modal AI" (EXPERIMENTAL)
        → DroneTab VOXL perception panel
        → corroborationFor() upgrade-only → confidence merger
```

No VOXL SDK code runs inside the Flutter app. The SDK runs on the
board; Outride only ever sees UDP 49160 JSON. That is the whole
integration seam, and it is the template: **any future sensor = a bridge
speaking Sensor Protocol JSON + a typed verb + a card**.

## 5. Wire format (Sensor Protocol additions)

All three verbs ride the existing UDP 49160 JSON envelope
(`{"type":"sensor_obs", ...}`). Parsers are lenient by design: malformed
lines/datagrams are logged and skipped, never thrown. Unknown verbs are
skipped per the §1c parser contract.

### 5.1 DETECT — one object detection

```json
{"type":"sensor_obs","obs":"DETECT","sensor":"voxl2_starling",
 "label":"person","confidence":0.82,
 "bearing_deg":137.0,"bearing_rel_deg":12.5,
 "dist_m":null,"cam":"hires_small_color","t":1796000000.0}
```

- `sensor`: VOXL node id, `voxl2_<airframe>` by default (bridge config
  overrides). Max 48 chars, same `_id` rule as every verb.
- `label`: model class name, sanitized (trimmed, max 48 chars, no
  control characters). The class comes from the model's labels file
  (e.g. COCO `person`, `car`); it is a **model label, never an identity
  claim**. The UI shows it as `MODEL: person`, never as a confirmed
  identification.
- `confidence`: `detection_confidence` from `ai_detection_t`, 0..1,
  clamped. Required; a detection without a finite confidence is
  dropped (malformed, counted).
- `bearing_deg`: absolute bearing (deg clockwise from north) of the
  detection, when the drone's heading is known. Null when unknown —
  never zero-filled. Bearing derivation (§6.1) is an ESTIMATE; the UI
  and docs say so.
- `bearing_rel_deg`: bearing relative to the drone's forward axis
  (deg, -180..180; positive = right/starboard). Always present when a
  box is present. Lets the team use the detection even before heading
  is known.
- `dist_m`: range to the detected object in meters. **Null in v1**
  (no depth source configured — see §6.2). Present only when a depth
  source (FAST_DEPTH model, stereo/TOF) is configured; then it is a
  real measurement, never an estimate from box size.
- `cam`: camera pipe name the detection came from (from `ai_detection_t.cam`).
- `t`: unix seconds; receive time otherwise (same rule as every verb).
- `lat`/`lon`: the DRONE's position at detection time, when the bridge
  knows it (GPS when available; otherwise OMITTED — never the VIO
  local frame smuggled into lat/lon).

### 5.2 POSE — the drone's own VIO pose

```json
{"type":"sensor_obs","obs":"POSE","sensor":"voxl2_starling",
 "x_m":12.4,"y_m":-3.1,"z_m":8.0,
 "heading_deg":137.0,"speed_mps":2.3,
 "quality":0.85,"state":"OK","t":1796000000.0}
```

- `x_m`/`y_m`/`z_m`: VIO local-frame position in meters (FRD: x
  forward, y right, z down — record the convention in the bridge
  README from the installed headers; the app stores the values as
  delivered and labels them "relative to takeoff"). Required, finite.
- `heading_deg`: drone heading clockwise from north, when known
  (from VIO yaw + takeoff alignment, or PX4 heading when available).
  Null when unknown. **Fail-safe default:** the bridge sends no
  absolute heading until `heading_offset_deg` (the takeoff compass
  heading) is explicitly set in the bridge config — a default of
  0.0 is never assumed, because VIO yaw + 0 would be presented as
  north-referenced when it is not. Until configured, DETECTs carry
  the nose-relative bearing only.
- `speed_mps`: |velocity| from `vel_imu_wrt_vio`. Optional, >= 0.
- `quality`: `vio_data_t.quality`, 0..1. Required for the pose to
  count as usable; below 0.5 the app treats the pose as DEGRADED
  (shown, never used for corroboration geometry).
- `state`: `OK` / `INITIALIZING` / `FAILED` (from `vio_data_t.state`).
  Only `OK` poses feed corroboration geometry. `FAILED` poses are
  stored as "VIO failed" status and never used for geometry.
- POSE is the sensor's position, not a track: it updates where the
  VOXL node is, so DETECT bearings can be resolved against tracks.
  It never creates a track by itself.

### 5.3 VOXL_STATUS — bridge heartbeat (every 30 s + on start)

```json
{"type":"sensor_obs","obs":"VOXL_STATUS","sensor":"voxl2_starling",
 "cameras":["hires_small_color"],"tflite_running":true,
 "model":"yolov11n","sdk":"1.8.1","t":1796000000.0}
```

- `cameras`: camera pipe names feeding detection (from bridge config).
- `tflite_running`: whether `voxl-tflite-server` is running.
- `model`: model file / architecture in use. `sdk`: VOXL SDK version.
- The STATUS heartbeat is also what keeps the card out of "stale":
  a node that announced but sends nothing for > 30 s reads Standby.

### 5.4 sensor_announce — plug-and-play registration

```json
{"type":"sensor_announce","kind":"voxl","sensor":"voxl2_starling",
 "model":"Starling 2 Max","cameras":["hires_small_color"],
 "sdk":"1.8.1","t":1796000000.0}
```

- Sent by the bridge on start and every 30 s, to the app IP on
  UDP 49160 (default: subnet broadcast `255.255.255.255:49160` so no
  app-IP configuration is needed on a shared LAN).
- `type` is `sensor_announce`, NOT `sensor_obs` — it is registration,
  not a measurement. The UDP listener handles it before the
  `sensor_obs` dispatch; a malformed announce is dropped silently,
  never counted malformed, never thrown.
- On first announce the app registers the node (no operator action in
  the app). The card appears and reads Standby; it reads Connected
  once DETECT / POSE / STATUS traffic arrives fresh (§7).

## 6. Mapping rules (bridge side)

### 6.1 Bearing from a 2D box (ESTIMATE — label it as such)

1. Box center `cx = (x_min + x_max) / 2` in the frame's normalized
   coordinates (convention verified per §3.1).
2. Relative bearing `bearing_rel = (cx - 0.5) * hfov_deg`, where
   `hfov_deg` is the horizontal field of view of the camera feeding
   detection, from the bridge config (camera datasheet /
   voxl-camera-server config). Positive = right of nose.
3. Absolute bearing `bearing_deg = (heading_deg + bearing_rel) % 360`
   when heading is known; otherwise null (and `bearing_rel_deg` still
   sent). This is a pinhole approximation — no lens-distortion
   correction in v1; the docs and UI call it an estimate.
4. Detections with `detection_confidence` below the bridge's floor
   (default 0.5; config-overridable, never below the model's own
   threshold) are not forwarded. The floor is recorded in the bridge
   config and shown in the Drone tab panel.

### 6.2 Range

v1 sends `dist_m: null` always. Range needs a depth source:
FAST_DEPTH model instance, stereo disparity, or TOF. That is a
follow-up (recorded in §11), not v1. Never estimate range from box
size — a "person" box has no known size.

### 6.3 Deduplication / rate

- The bridge forwards at most one DETECT per (sensor, label, camera)
  per second (configurable); the tflite server can run 30+ fps and the
  app must not drown in duplicates. Each forwarded detection is a
  fresh measurement (new `t`, new box), not a re-send. **Ordering:**
  the dedup slot is stamped ONLY when translation succeeds — a
  detection dropped by translation (below the confidence floor, bad
  box, bad magic) never occupies the slot, or the first valid
  detection inside the window would be dropped too.
- POSE is forwarded at most 2 Hz (VIO publishes ~60 Hz; the app needs
  position, not a 60 Hz stream). STATUS/announce at 30 s cadence.
- Bridge config values are validated at startup and fail fast with a
  clear stderr message: 0 < `hfov_deg` ≤ 180 (per-camera overrides
  likewise), `detect/pose_min_interval_ms` ≥ 0,
  `announce_interval_s` > 0, `app_port` 1..65535,
  0 ≤ `min_confidence` ≤ 1.
- UDP send errors are logged unconditionally, throttled to at most
  one line per minute, so a dead network / wrong app IP is visible
  without journal spam.

## 7. App-side changes

### 7.1 Protocol — `lib/services/sensor_protocol.dart`

- Add verbs `DETECT`, `POSE`, `VOXL_STATUS` to `isKnownVerb`.
- `parseUdpJson`: new `DETECT` case → `SensorObservation` with
  `type: SensorObsType.detect` (see §7.2). Validate: label non-empty,
  confidence finite 0..1, bearings finite when present, `dist_m`
  finite > 0 when present. Reuse the existing `t` / `lat` / `lon`
  handling verbatim.
- `parseVoxlPoseUdpJson` / `parseVoxlStatusUdpJson`: new typed
  parsers following the `parseCsiUdpJson` / `parseWindUdpJson`
  precedent exactly (never throw; `*ParseResult` return types;
  fail-safe defaults: POSE with `state != OK` or `quality < 0.5` is
  still a VALID parse — usability is decided by the consumer, not the
  parser).
- `toUdpJson` / `toLine`: DETECT round-trips through both (UART form:
  `DETECT <sensor> <label> <confidence> [bearing_deg] [dist_m]`,
  bearing/dist omitted when null). POSE/STATUS are UDP-JSON-only
  (like CSI/WIND — no UART form).
- Update the file's header doc comment with the three new verbs and
  their shapes.

### 7.2 Model — `lib/models/sensor_observation.dart`

- New `SensorObsType.detect` with fields: `detectLabel` (String),
  reusing `confidence`, `bearingDeg`, `distanceM`; new
  `bearingRelDeg` (double?) and `detectCam` (String?).
- New plain model `VoxlPoseObservation` (same file or
  `lib/models/voxl_pose_observation.dart` — builder's call, follow
  the `WindObservation` precedent): sensorId, timestamp, xM/yM/zM,
  headingDeg?, speedMps?, quality, state enum
  (`VoxlVioState.ok/initializing/failed`), sensorLat/sensorLon
  (GPS only, null when unknown — never VIO).
  - `bool get isUsable => state == ok && quality >= 0.5`.
  - Staleness horizon 30 s (same as CSI/ENERGY cadence).
- New plain model `VoxlStatusObservation`: sensorId, timestamp,
  cameras, tfliteRunning, model, sdk. Staleness 60 s (30 s cadence
  + margin).
- `corroborationFor()`: new `detect` case — upgrade-only, bearing
  gate Δ ≤ 25° (same tolerance as acoustic bearing) around the
  drone-to-track bearing, scaled by the detection confidence:
  `boost = (0.05 + 0.10 * align) * confidence`, quality = align,
  note names the model label and camera. Requires a usable POSE
  (the caller supplies the drone's field position + heading; the
  model itself stays projection-free — the caller converts). If no
  usable pose is available, return `Corroboration.none` — silence is
  the safe default. If `distanceM` is present, ALSO apply the RANGE
  distance gate (±12 m, same tolerance as RANGE). Never negative,
  never a veto.
- `toZMetaPayload()`: `detect` → null (the EO arm bans
  class_name/confidence/classification/label — a model label must
  never be exported as a classification), `pose`/`status` are not
  `SensorObservation`s so nothing to map. DETECT stays local-only:
  map overlay + corroboration, never exported.

### 7.3 Typed events — `lib/services/sensor_event.dart`

- New freezed variants `SensorEvent.detect(SensorObservation)`,
  `SensorEvent.voxlPose(VoxlPoseObservation)`,
  `SensorEvent.voxlStatus(VoxlStatusObservation)`.
- `parseEvent`: dispatch `DETECT` via `parseUdpJson`, `POSE` /
  `VOXL_STATUS` via the new typed parsers (same shape as the CSI/WIND
  branches). `fromObservation` gains the `detect` case.
- `toUdpJson()`: `when()` gains the three arms; DETECT delegates to
  `SensorProtocol.toUdpJson` (byte-identical round-trip); POSE/STATUS
  emit exactly the keys their parsers accept (proven by round-trip
  tests, same as CSI/WIND).
- Update the file's header comment (eight verbs → eleven).

### 7.4 Driver — `lib/services/generic_sensor_driver.dart`

- `_onDatagram`: handle `sensor_announce` with `kind == "voxl"`
  BEFORE the `sensor_obs` dispatch (registration, §5.4). Other kinds
  are ignored (future sensors announce the same way).
- The exhaustive `event.when(...)` gains `detect` → `_ingest(o, now)`,
  `voxlPose` → `_ingestVoxlPose(o, now)`, `voxlStatus` →
  `_ingestVoxlStatus(o, now)`. The exhaustiveness is load-bearing:
  a new verb must not silently fall through.
- Store per-sensor latest pose/status maps (`_voxlPose`,
  `_voxlStatus`) with the same shape as `_csi` / `_wind`, plus
  `latestVoxlPose()` / `latestVoxlStatus()` read-only accessors and
  `liveVoxlPoseObservations(now)` freshness filtering (30 s horizon).
- `ingestVoxlPoseForTest` / `ingestVoxlStatusForTest` test hooks,
  same pattern as the CSI/WIND hooks.
- Announce handling records the node in AppState (via the existing
  driver→AppState channel the builder finds — e.g. the poller /
  `_collectSensorObservations` path; do NOT invent a second channel).

### 7.5 AppState — `lib/state/app_state.dart`

- `Map<String, VoxlNodeState> voxlNodes` (sensor id → last announce
  + latest pose + latest status + last DETECT time + detection
  count). `VoxlNodeState` is a small plain class in the same file or
  next to the pose model — builder's call.
- Bounded latest-detections list for the Drone tab panel (last 20
  DETECT observations across VOXL nodes, newest first).
- `voxlNodes` is bounded to 200 nodes (oldest-seen evicted first),
  same bound as the driver's VOXL maps — a distinct-id announce
  storm cannot grow memory without bound on either side.
- Status derivation (live data only, never placeholder):
  - Connected: any DETECT / POSE / STATUS / announce within 30 s.
  - Standby: node announced but nothing fresh in 30 s.
  - Off: never announced.
- POSE updates the node's field position for corroboration geometry
  (the `_collectSensorObservations` / merger path uses the latest
  usable pose as the sensor position for that node's DETECTs; when no
  usable pose exists, DETECTs corroborate nothing).
- **V1 ANCHOR ASSUMPTION — the VIO origin is taken to coincide with
  the GPS origin: the drone launches from the operator's position.**
  The pose's FRD offsets are rotated into the field ENU frame by the
  pose heading (`VoxlPoseObservation.fieldOffsetMeters`), and the
  result is treated as the drone's field position. **Failure mode:**
  if the drone takes off far from the operator, DETECT bearings
  corroborate against a wrong drone position — geometry is silently
  wrong. The damage is bounded: the ±25° bearing gate (§7.2) rejects
  most misaligned corroboration, and a single DETECT can boost a
  track by at most ~0.15. The Drone tab says so in plain language
  ("CORROBORATION ASSUMES THE DRONE LAUNCHED FROM YOUR POSITION").
  A GPS position for the drone (PX4/MAVLink, §11 follow-up) removes
  the assumption entirely.

### 7.6 GUI — Sensors grid card (`lib/screens/sensors_screen.dart`)

- Eleventh card, after Camera (drone-adjacent grouping):
  - name: `VOXL / Modal AI`
  - icon: `Icons.flight` (airframe) — or `Icons.smart_toy` if the
    reviewer prefers; one icon, not two.
  - desc: `Drone cameras as a team sensor — detections + VIO pose`
    (short; the card pattern is icon + name + short description +
    status pill).
  - color: ModalAI's brand is dark blue/grey; the v0.30.1 rule is one
    colour per sensor following its natural or brand colour — use a
    steel blue distinct from Wi-Fi/Bluetooth blue
    (e.g. `0xFF7DD3FC` sky, or the reviewer's pick — must not collide
    with an existing card colour).
  - experimental: `true` (hidden while the Experimental sensors toggle
    is OFF, shown with EXPERIMENTAL tag when ON — same rule as Fetch /
    mmWave / mic / Spectrum). It stays experimental until
    hardware-verified (§10).
  - status: from AppState VOXL state (§7.5).
  - tap: opens the Drone tab (`_pushInstrument(context, 'Drone',
    DroneTab(state: state))` — same as the Camera card).
- Update the file's header comment (ten cards → eleven; name the new
  card and its experimental status).

### 7.7 GUI — Drone tab VOXL panel (`lib/screens/drone_tab.dart`)

- New `VOXL PERCEPTION (MODAL AI)` panel below the AIRFRAME panel:
  - Node line: sensor id + model + status pill (Connected/Standby/
    Off, same `_SensorStatus` semantics as the grid).
  - Cameras line: camera pipes feeding detection + tflite model +
    running state, from latest STATUS. Empty state text when none:
    `NO VOXL NODE ANNOUNCED. START THE BRIDGE ON THE VOXL BOARD —
    SEE field_kit/voxl_bridge/README.md.`
  - Detections list: latest 5 DETECTs — `MODEL: <label> ·
    <confidence>% · <bearing>° · <cam> · <age>s AGO`. Bearing shown
    as absolute when known, else `REL <bearing_rel>° FROM NOSE`.
  - Pose line: `VIO RELATIVE TO TAKEOFF: X ..m Y ..m Z ..m ·
    QUALITY .. · STATE OK` (or `VIO FAILED — POSE NOT USABLE`).
  - Honesty banners (always visible in the panel, small type):
    `PERCEPTION DATA ONLY — NO VIDEO STREAM IN V1. DETECTIONS ARE
    MODEL LABELS, NOT CONFIRMED IDENTIFICATIONS. BEARINGS ARE
    ESTIMATES FROM CAMERA GEOMETRY. VIO POSITION IS RELATIVE TO
    TAKEOFF, NOT GPS.`
  - The existing `VIEWER ONLY — OUTRIDE SENDS NOTHING TO THE
    AIRCRAFT` footer stays and now covers VOXL too.
- No changes to the video surface, stream selection, or airframe
  selector. No new player, no new stream.

### 7.8 Docs

- `docs/sensor_protocol_spec.md`: add DETECT / POSE / VOXL_STATUS +
  `sensor_announce` to the verb reference (same format as the existing
  verbs).
- `CHANGELOG.md`: entry under the new version line, honest scope
  ("VOXL perception feed (experimental, unverified on hardware)").
- README sensors list: add VOXL only if the README enumerates the
  sensor cards — builder checks; if it does, add one honest line.

## 8. Bridge — `field_kit/voxl_bridge/`

Deliverable: `voxl-outride-bridge.c` (+ `Makefile` /
`voxl-outride-bridge.conf.example` + `README.md` + systemd unit
`voxl-outride-bridge.service`).

- C11, links libmodal-pipe (the documented MPA API) + sockets only.
  No other dependencies. Config file:
  `/etc/modalai/voxl-outride-bridge.conf` — `app_ip` (default:
  subnet broadcast), `app_port` (default 49160), `sensor_id`
  (default `voxl2_starling`), `tflite_pipe` (default
  `mobilenet_tflite_data`), `vio_pipe` (default `ov`), `hfov_deg`
  per camera, `min_confidence` (default 0.5), rate limits (§6.3).
- Read-only MPA subscriptions; never writes a control pipe, never
  sends MAVLink, never touches the autopilot. On missing pipe: log
  to stderr + journal, keep running without that feed.
- UDP JSON exactly per §5. Announce on start + every 30 s.
- **Host test harness (required):** the mapping logic
  (`ai_detection_t` → DETECT JSON, `vio_data_t` → POSE JSON) lives in
  a pipe-independent translation unit (`voxl_translate.c/.h`) with
  NO libmodal-pipe dependency, so it compiles on a host with system
  gcc against stub headers. `bridge/test_harness.c` feeds canned
  structs (including the §3.1 coordinate-convention case and a
  FAILED-VIO case) and asserts exact JSON output. The harness MUST
  pass in this sandbox; the full bridge binary is compile-checked on
  the VOXL board as a bench step (§10) — the sandbox has no
  voxl-cross toolchain.
- Bridge README documents: install (copy binary + config + systemd
  unit, `systemctl enable --now voxl-outride-bridge`), the one-time
  operator steps (§10), how to verify (`voxl-inspect-detections`,
  `journalctl -u voxl-outride-bridge`, watch the Outride card flip
  to Connected), and the license note (§9).

## 9. License findings (2026-12-01)

- VOXL SDK is open source per ModalAI's own pages ("The entire VOXL
  SDK is available in source code form… Inspect, modify and extend
  every layer", "make it open so others can build on it").
  Source: `gitlab.com/voxl-public` (voxl-sdk group) and
  `code.modalai.com`.
- **Per-component LICENSE files NOT verified from this sandbox:
  `gitlab.com` is blocked by policy for fetches here.** No ModalAI
  code is vendored, copied, or linked into Outride in this build, so
  no license decision blocks the Dart side. The bridge links
  libmodal-pipe at build time on the VOXL board (runtime link, not
  vendored); the bridge is a separate program with its own license
  header (GPLv3, matching Outride, unless Jeremy directs otherwise).
- **Before any vendoring** of ModalAI code into Outride, the builder
  (or Jeremy, on hardware) MUST read the LICENSE file of each repo
  touched and record the finding here. If a component is NOT
  GPLv3-compatible, consume it via the protocol only (no vendoring)
  — which is what this build already does.
- The struct layouts and pipe names in §3 are interface facts from
  ModalAI's public documentation; the bridge re-states them fresh
  from the docs (no copied source). Re-verify against the installed
  SDK headers (`pipe_interfaces/`) at build time on the board.

## 10. Verification plan

### 10.1 In this sandbox (builder must do all of it)

- `flutter analyze` clean; full suite green (baseline 1340 on the
  v0.31.0 line — report the new count).
- New tests: protocol (DETECT/POSE/STATUS/announce parse + round-trip
  + malformed cases), SensorEvent variants, DETECT corroboration
  (aligned/misaligned/no-pose/never-negative), driver routing +
  announce registration + staleness, GUI card + DroneTab panel
  (widget tests with the existing `playerFactory` seam).
- Bridge host harness passes with system gcc.
- Independent code review (fresh subagent, protocol in
  `~/workspace/custom-skills/code-review/SKILL.md`) — BLOCKING and
  SHOULD-FIX items fixed, suite + analyze re-run after fixes.

### 10.2 On Jeremy's hardware (bench steps — NOT done here)

1. On the VOXL board: `voxl-configure-tflite` (YOLOv11n, hires
   camera), `systemctl restart voxl-tflite-server`;
   `voxl-inspect-detections tflite_data -a` — confirm detections
   flow and note the box coordinate convention (§3.1).
2. Build the bridge with the voxl-cross image (commands in the bridge
   README), copy to the board, edit the config (sensor id, camera
   HFOV, app IP or broadcast), `systemctl enable --now
   voxl-outride-bridge`.
3. In Outride (Experimental sensors ON): the VOXL card appears and
   flips to Connected; the Drone tab panel lists cameras + model.
4. Known-target check: stand a person at a known bearing from the
   drone, confirm the DETECT bearing is within ~25° and the label
   reads `person`; confirm VIO pose moves sanely when the drone is
   carried (position relative to takeoff).
5. Negative checks: stop `voxl-tflite-server` → card goes Standby,
   never a confident wrong answer; kill VIO → pose shows FAILED,
   DETECTs stop corroborating (boost 0).

## 11. Follow-ups (NOT this build)

- Range for DETECT: FAST_DEPTH model instance / stereo / TOF depth.
- GPS position for the drone (PX4/MAVLink) so DETECTs can carry
  `lat`/`lon` and plot on the map.
- Zero-touch gap-closers (§12): bridge as an opkg package +
  `voxl-configure-outride` wizard; Outride active-scan probe for
  voxl-portal on port 80 (marker UNVERIFIED — needs hardware);
  mDNS advertisement (`_outride-voxl._udp`) + Outride mDNS listener.
- Live video in the Drone tab from the VOXL cameras (RTSP via
  voxl-streamer) — only if Jeremy asks; v1 is detections-only.
- Multi-drone: several VOXL nodes at once (the protocol already keys
  by sensor id; the panel lists nodes — mostly done, needs a
  multi-node field check).

## 12. Plug-and-play design (Jeremy's vision) — what v1 does and what it doesn't

**What the operator does by hand in v1 (three steps, all on the board,
none in the app):**

1. Build + install the bridge once (voxl-cross build, copy binary +
   config + systemd unit — commands in the bridge README).
2. Edit one config file: sensor id, camera HFOV(s), app IP (or leave
   the broadcast default — then this step is a no-op on a shared LAN).
3. `systemctl enable --now voxl-outride-bridge` (and make sure
   `voxl-tflite-server` + `voxl-open-vins-server` are running).

**What is automatic after that:** the bridge announces itself; the
Outride card registers with no tap in the app; status flips to
Connected on first data; detections + pose + cameras appear in the
Drone tab. No pairing, no keys, no per-sensor setup screen in v1 —
deliberately: the Sensor Protocol is the pairing.

**What would close the gap to zero-touch** (follow-ups, §11): an opkg
package + `voxl-configure-outride` wizard on the board (discovers the
app, writes the config, enables the service); an Outride active-scan
probe for voxl-portal; mDNS. The announce heartbeat is designed so
those later steps slot in without changing the wire format.
