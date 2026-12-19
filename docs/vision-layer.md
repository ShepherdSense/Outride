# Vision layer — chat harness (Dec 9, 2026)

**Status: wired in the page + unit-test verified, untested live — no
live OAK run, no live detector run here.** The feed is attached in
`ChatHarnessPage._buildController` (`VisionService` + `OakBridgeFeed`,
started, passed as `vision:` to the controller). Everything below
is `dart analyze` + unit-test verified only. The first live run is
tonight's OAK-D Pro test.

## What it is

The seeing beside the talker: a detector hands the Qwen talker
per-frame {COCO class, confidence, bounding box} and the harness
turns boxes into "what + direction" — identify WHAT it is and the
DIRECTION it's coming from (heading / inbound-outbound), NOT
distance. Motion-triggered visual detection as another layer.
Corroboration only — vision never creates a tripwire event, never
upgrades or downgrades a detection; the RF tripwire stays detection
authority. Object class only, never a person.

## Files

| File | What |
|---|---|
| `lib/services/chat_vision.dart` | Vision layer: `VisionDetection`, `VisionFeed`, `VisionMotionTrigger`, `VisionDetector` seam + `RfDetrConfig`, `VisionMotionTracker` (inbound/outbound), `VisionNarrator`, `VisionService` (person filter at ingest). **Ported (Dec 10, 2026):** `VisionCameraInfo` + `VisionCameraState` (camera registry), `parseVisionCameraAnnounceJson` (bridge `sensor_announce` incl. detector health), freshness-gated `visionConnected` (60 s) + latched `visionEverConnected`, per-camera `cameraStatusFor` / `cameraDetailFor`, `visionIntegrationSummary` (gone-quiet with since-when + N2 every-fresh-camera failing check), fleet fields on `VisionDetection.fleetFields()` (8 keys). Staleness aligned to **60 s** (`visionDetectionStaleAfter`). |
| `lib/services/oak_bridge_feed.dart` | Client for the Python DepthAI bridge: `OakBridgeParser` (Sensor Protocol datagrams) + `OakBridgeFeed` (shared UDP 49160 hub + status endpoint). **Ported:** parses `sensor_announce` camera announces (incl. detector health) off the same hub and exposes them on `cameraAnnounces`; MOTION passes `simulated` + `model` through; optional `cameraHeadingDeg` stamps the detection heading. |
| `lib/services/uvc_camera_feed.dart` | Live UVC discovery (`FfiUvcDiscovery` via `flutter_ffi_uvc` ^1.3.1) + `UvcCameraFeed` (open/preview/poll/motion-gate/detect); cameras are listed, frames stream only when a detector exists (none yet). **Ported:** each UVC feed announces its camera on `cameraAnnounces` (once on listen + 30 s heartbeat, so the announce stays inside the 60 s freshness horizon); detector health is unknown on this path, never claimed ok. |
| `lib/services/chat_harness_app.dart` | **Ported:** `AppStateChatSurface` takes an optional `vision:` (`VisionService`); `integrations()` prepends the vision entry from `VisionService.visionIntegrationSummary()` — gone-quiet detail with last-announce age, error when any fresh camera's detector is failing. |
| `test/chat_vision_test.dart` | 31 tests: bearing/heading math, range-null rule, person filter, motion gating, bridge parser vs canned `--simulate` set, unavailable fallbacks, chat hook. **+ 35 port tests:** freshness gating incl. the 60 s boundary, gone-quiet reporting, N2, fleet fields, detector health, camera status/detail, announce parsing, feed announce wiring, surface integrations entry. |
| `lib/services/chat_harness.dart` (hook only) | Optional `vision` on `ChatHarnessController`; vision line in the status reply ("what do you see"); `vision` key in the Qwen model snapshot. Wired Dec 9, 2026 (coordinator): `ChatStatusSnapshot` carries `vision` / `visionConnected` / `visionEverConnected` / `cameras` (combined types: `List<VisionDetection>`, `bool`, `bool`, `List<VisionCameraState>`), controller getters `visionConnected` / `visionCameras`, and the `camera_status` Jev action with `_cameraAnswer()`. |
| `lib/screens/chat_harness_screen.dart` (wiring) | Page builds the `VisionService`, attaches `OakBridgeFeed`, starts it, discovers UVC cameras and attaches one feed per camera, passes `vision:` to the controller, stops/disposes it on page dispose |

## Freshness gate — visionConnected (60 s)

Ported from the vision branch (review fix 21ceb2f, S1). `visionConnected`
is freshness-gated, NOT latched: true only while a camera announce is
fresh (60 s horizon — the bridge re-announces on a ~30 s cadence) or a
sighting is recent (detections prune at 60 s). A dead bridge reads
"gone quiet", never "CAMERA LIVE" forever:

- `VisionService.visionConnected({now})` — the gate (service-level,
  so the app surface and the controller read the same answer).
- `VisionService.visionEverConnected` — latched; tells "never
  connected" from "went quiet". A withheld person-class detection
  still latches it (the camera was live) but is never stored.
- `VisionService.visionSummaryLine()` — the status line says
  "camera feed has gone quiet — no announce or sighting in the last
  minute" once the gate closes.
- Detection staleness is aligned to the same 60 s
  (`visionDetectionStaleAfter`, was 30 s) so the connected/quiet
  boundary agrees everywhere. The tracker prunes on the same horizon.

## Integrations entry — gone-quiet + N2

`VisionService.visionIntegrationSummary()` builds the vision entry
for the integrations inventory; `AppStateChatSurface.integrations()`
prepends it (the surface takes the page's `VisionService` as an
optional `vision:` constructor argument). Statuses: `live` (detections
in view), `error` (a FRESH camera's detector is failing), `configured`
(the honest "not live"). The detail distinguishes:

- `no sightings yet` — fresh announce, nothing ever seen;
- `no sightings recently` — seen before, none recent, announce fresh;
- `camera gone quiet — last announce 2m ago, …` — announce stale,
  WITH the since-when (age of the most recent announce) and whether
  sightings were ever seen;
- `detector failing — N tick errors` — and when more than one fresh
  camera is failing, `(M cameras failing: <names>)`.

N2: the failing check runs over EVERY fresh camera, not just the
first — a second failing camera must not hide behind a healthy first
one. A stale failing announce reads gone-quiet, not error (the bridge
is gone, not just its detector).

## Detector health + camera status/detail

Detector health rides on the camera announce
(`detector: {"status": "ok"|"failing", "tick_errors": N}` — bridge:
`ok` while ticks succeed, `failing` after 3 consecutive tick
failures). Absent on older bridges = unknown, never ok. Parsed by
`parseVisionCameraAnnounceJson` (port of the vision branch's
`SensorProtocol.parseCameraAnnounceJson`) and carried on
`VisionCameraState` (`detectorStatus`, `detectorErrors`).

- `VisionService.cameraStatusFor(sensorId)` — `live` (recent
  sightings from this camera) / `connected` (announced, nothing in
  view) / `standby` (no camera, or announce stale) / `error` (fresh
  + detector failing, nothing in view). A fresh sighting beats the
  failing flag (live); a stale announce reads `standby` even when
  the last-known health was failing.
- `VisionService.cameraDetailFor(sensorId)` — `N in view`, or
  `detector failing — N tick errors` when fresh + failing, else
  `nothing in view`.

The `camera_status` Jev action itself lives in `chat_harness.dart`
— landed Dec 9, 2026 (see "Wiring — landed" below); the answer
derives status/detail from the snapshot by these same rules.

## Fleet vision fields (8)

`VisionDetection.fleetFields()` returns all eight keys the fleet hop
needs (vision branch review fix 21ceb2f, S2), always present, null
when the feed never supplied the value — never guessed:

| Key | Source in this tree |
|---|---|
| `visionLabel` | `cocoClass` |
| `visionBbox` | `bbox` as `[xmin, ymin, xmax, ymax]`, or null (OAK UDP carries no box) |
| `visionSpatial` | null — the OAK UDP path carries bearing + range, not a 3D spatial position, and one is never synthesised from them (the y component is unmeasured). The fleet hop must use `bearing_deg` + `range_mm` for geometry on this path. |
| `visionModel` | `model` (MOTION `model` field, when the bridge sends one) |
| `visionTrackId` | `trackId` (null today — no backend emits one) |
| `visionSimulated` | `simulated` (MOTION `simulated: true`) |
| `visionCamera` | `camera` (`VisionCameraInfo` JSON, stamped at ingest from the registry) |
| `visionCameraHeadingDeg` | `cameraHeadingDeg` (registry announce heading, or the feed's configured heading) |

At ingest, `VisionService` stamps a detection's `camera` +
`cameraHeadingDeg` from the registered camera when the detection's
source sensor id matches a registered camera (the feed's own values
win when already set). The fleet copy site in `fleet_service.dart`
(`_onFleetData`, the prefixed-observation rebuild — NOT this worker's
file) must copy all eight keys into the prefixed peer observation;
without that a peer's VISION sighting still arrives label-less.
Person-class detections never reach the fleet fields: they are
dropped at ingest, before storage.

## Wiring — landed Dec 9, 2026 (coordinator)

All three patches from the port are in:

1. **Snapshot fields** (`ChatStatusSnapshot`): `vision`
   (`List<VisionDetection>`), `visionConnected` / `visionEverConnected`
   (`bool`), `cameras` (`List<VisionCameraState>`) — combined
   types, not the vision branch's `ChatVisionDetection` /
   `ChatCameraInfo` (those types do not exist here). Filled in
   `AppStateChatSurface.statusSnapshot()` from the vision service;
   controller getters `visionConnected` / `visionCameras` read
   them back from the snapshot.
2. **`camera_status` Jev action**: const + `all` + arg spec +
   `_tryCameraStatus` parser (runs before `_tryStatus`) +
   executor case + `_cameraAnswer()` ported from the vision
   branch, adapted to combined types (status/detail derived in
   the answer by the same rules as
   `VisionService.cameraStatusFor` / `cameraDetailFor`).
3. **Screen wiring** (`lib/screens/chat_harness_screen.dart`):
   `surface: AppStateChatSurface(_state, vision: vision),` — so
   `integrations()` carries the vision entry. The controller
   already received `vision: vision`.

Deliberately NOT ported: a separate `vision_status` action /
`_visionAnswer`. The combined `_statusText()` already appends
the freshness-gated vision line (`visionSummaryLine()`), so
"what do you see" already answers gone-quiet through the
status path — a parallel action would duplicate it and break
the existing status-line tests.

## Tonight's OAK test steps

1. Windows field PC, OAK-D Pro plugged in. In
   `outride-open-sdk-integrations/field_kit/oak_depthai_bridge/`:
   run `RUN_OAK_BRIDGE.bat` with no arguments first — `--simulate`
   mode, no camera needed, emits the fixed set (airplane ~120 m,
   person 5 m, bird ~40 m) on UDP 49160.
2. Start Outride on the same machine (or same LAN segment — the
   bridge defaults to 127.0.0.1; point `--udp-host` at the app
   machine for a two-machine test). The app subscribes to the
   shared UDP 49160 hub (`NodeUdpHub` — the GenericSensorDriver
   already listens there; the feed does NOT bind the port itself).
3. Ask the chat "what do you see". Expected in simulate mode:
   "Vision: I can see: airplane to the NNE; bird …" — and the
   5 m person is reported only as "motion detected (class
   withheld)" if it is the only motion, never as a class, box, or
   identity.
4. Live camera: `RUN_OAK_BRIDGE.bat --archive <drone-yolo.tar>
   --instance field-1` (or `--model yolov6-nano`). Check the bridge
   status endpoint first: `GET http://127.0.0.1:49164/status`
   should show `{"service":"oak-d","detections":N,...}`.
5. Record: detections seen, bearings vs the camera's real heading,
   and whether any RANGE arrived (only inside 700 mm–12 m).

## RF-DETR seam + gap (honest)

- Config: `RfDetrConfig.nano()` (30.5M params, 384×384, 48.4 COCO
  AP, ~2.3 ms T4 TensorRT FP16) or `.small()` (32.1M, 512×512,
  53.0 AP). Mobile TFLite export is experimental/WIP per Roboflow;
  ExecuTorch/XNNPACK ~80 ms on an ARM CPU edge proxy.
- **Gap: NO verified in-app RF-DETR runtime exists for Flutter.**
  `VisionDetector` is a seam with an `UnavailableDetector` honest
  fallback — not a fake on-device RF-DETR. The live detector path
  tonight is the OAK bridge, where the model runs on the camera's
  Myriad X VPU and only detections cross the wire.
- The Dec 5 OAK-D Pro + RF-DETR hub services (head `59af0f5`) are
  docs/tests only, never run on real hardware — tonight is the
  first live test.

## UVC discovery

- Path: `flutter_ffi_uvc` ^1.3.1 (libuvc; Android + Windows; UVC
  discovery + raw frames, RGB only — NO stereo depth). OAK-D Pro
  is camera one, but ANY USB camera plugged in must be
  discoverable — hit the button, the app lists it, the operator
  talks to it.
- **Live (Dec 9, 2026, evening):** `flutter_ffi_uvc` ^1.3.1
  resolves from pub.dev and is in pubspec.yaml + pubspec.lock.
  `FfiUvcDiscovery` wraps `uvcCamera.listUsbDevices()` and the
  chat page discovers cameras at build and attaches one
  `UvcCameraFeed` per camera. A UVC camera is LISTED and its
  status line says so; frames are NOT streamed until a detector
  exists (none yet — see below), so the camera is not held open
  for zero detections. `UnavailableUvcDiscovery` remains as the
  honest fallback when the package call itself is unusable.
- Whether the OAK-D Pro's RGB stream also presents as plain UVC
  is UNVERIFIED; DepthAI-on-Android specifics are UNVERIFIED.

## Range rule (never fabricated)

`VisionDetection.rangeMm` is null unless stereo depth is valid
inside 700–12000 mm (OAK-D Pro ideal window). Without valid depth
a detection still carries a bearing (box centre + HFOV, or the
bridge's spatial bearing) — never a range. The bridge parser
re-checks the window and drops an out-of-window RANGE even if the
bridge sent one. A distant aircraft (~120 m) is MOTION + BEARING,
no RANGE — that is the honest airspace case.

## Person boundary (hard)

Person-class detections are NEVER surfaced, NEVER stored, NEVER
narrated. The filter runs once, at ingest in `VisionService` —
before storage, narration, or the Qwen snapshot — so a person can
never leak through any downstream path. A motion event with only
a person-class detection is reported as "motion detected (class
withheld)" with no class, no box, no identity. No facial
recognition, no identification — object class only. Encode in
code AND in tests (`test/chat_vision_test.dart`, "person boundary
(hard)" group).

## Chat hook

"What do you see" already routes to the status action. With a
`VisionService` attached to `ChatHarnessController`, the status
reply gains a `Vision: …` line and the Qwen snapshot gains a
`vision` key (capped at 5 person-filtered detections: class,
confidence, bearing, direction, range when known). With no vision
service attached, the reply says nothing about vision — it never
invents a sighting. Vision never touches the tripwire.

## What remains unproven live

- No live OAK run — no real DepthAI pipeline run on hardware here
  (bridge live path follows the official v3 example call-for-call
  but is unverified on a real camera).
- No live detector run — no on-device RF-DETR inference anywhere
  yet; phone GPU-delegate/NNAPI speed unverified.
- No live UVC discovery run — the package resolves and the
  discovery is wired, but no USB camera was plugged into this
  build machine; first live run is on Jeremy's Windows PC tonight.
- No on-device run of the app proven here — verification is
  `dart analyze` + unit/widget tests.
- Camera heading for compass bearings is operator-configured
  (`--heading` on the bridge); an unmeasured heading makes
  bearings relative, not compass — the app never claims otherwise.
