# EUD camera sensor (experimental)

Status: **experimental, unverified on a real EUD.** Built
2026-12-15. Dart side is unit-tested; the Android service is
compile-checked in the sandbox (javac against android.jar +
CameraX/ML Kit AARs) but has never run on a device. First real
APK build + field check on the operator's phone is the
integration test. Nothing here is deployed automatically.

## What it is

An Android phone the operator explicitly enables becomes a
camera sensor for the hub, beside USB/OAK/PiCam cameras in
Sensors → Camera:

- **Producer** (the phone): CameraX `ImageAnalysis` in a
  camera-type foreground service (`EudCameraService.java`),
  ML Kit bundled object detection on-device, MJPEG stream on
  `http://<phone-ip>:49163/stream` (`/status` JSON beside it),
  announces + sightings on UDP 49160.
- **Hub** (any platform): `EudCameraFeed` hears the
  `sensor_announce` (kind `camera`, sensor `eud:<id>`), the
  announce carries the MJPEG URL, and the tile auto-connects
  in universal cameras — no manual picking. Sightings ride the
  existing paths: `VISION` into the vision layer, `DETECT`
  into the sensor-observation store.

## Hard rules

- **Explicit operator enable only.** Default off, never
  auto-started on launch/boot, never restored from a saved
  preference. Every run starts with the operator flipping the
  switch in Sensors → Camera with the app open.
- **Persistent notification + privacy indicator** stay visible
  the whole run; the notification has a Stop action. No hidden
  mode.
- **Class only, never identity.** ML Kit's bundled detector
  returns coarse categories (fashion good, home good, food,
  place, plant) — no person class, no facial ID, and also no
  vehicle/aircraft class. Frame-difference motion is reported
  as class `motion`. A person-class label is dropped before
  any datagram is built, and the hub's VisionService person
  filter is the second wall.
- **Corroboration only.** Sightings upgrade-only corroborate
  through the existing capped paths (DETECT ≤ +0.15). They
  never create or veto a tripwire detection.
- **No range.** Monocular phone camera: `dist_m` is never
  sent, never estimated from box size. Bearing is compass
  only when the operator declares the camera heading at
  enable time; otherwise relative/unclaimed.

## Android reality: folded / screen-off

This is the part not to overclaim:

- Android 14+ only lets a **camera foreground service start
  from the foreground** with the CAMERA permission granted
  (while-in-use). Start it with the app open and screen on.
  There is no legal background start path, and this build
  does not try to find one.
- Once running, the foreground service + partial wake lock
  keep analysis/streaming going with the screen off **on many
  devices**, but OEM battery policy (aggressive killers,
  battery saver, standby buckets) can still stop it, and a
  **folded foldable may cover the rear camera or switch
  cameras**, stalling frames. The service attempts one camera
  rebind on a >10 s frame stall, then reports detector
  `failing` in its announce; the hub tile flips to
  **gone quiet** after 60 s without an announce. Screen-off /
  folded operation is best-effort, never guaranteed.
- **Battery/thermal:** continuous camera + detection +
  streaming is heavy — expect fast drain (plug in for
  anything long) and heat. At thermal *severe* the service
  cuts MJPEG to 2 fps and pauses detection; at *critical* it
  stops processing frames. Battery % and thermal state ride
  the announce and `/status`, and show on the hub tile.
- If Android kills the service it stays dead
  (`START_NOT_STICKY`) until the operator enables it again.
  The Dart controller reads the service's own status and
  reports stopped honestly instead of claiming running.

## Wire format (UDP 49160, JSON)

Announce every 15 s:

```json
{"type":"sensor_announce","kind":"camera","sensor":"eud:<id>",
 "camera":{"kind":"eud","name":"<model> (EUD)","has_depth":false,
           "has_onboard_ai":true,"hfov_deg":69.0,
           "stream_url":"http://192.168.1.50:49163/stream"},
 "heading_deg":137.0,
 "detector":{"status":"ok","tick_errors":0},
 "battery_pct":82,"thermal":"none","t":1796100000}
```

Sighting (object class): `VISION` (bbox, track id, bearing
when heading declared) + `DETECT` (label, confidence,
`bearing_rel_deg`, `bearing_deg` when heading declared,
lat/lon only when location permission was already granted
and a fresh fix exists). Motion sightings emit `VISION`
only. Canonical builders/parsers:
`lib/services/eud_camera_protocol.dart`; the Java service
mirrors them because it must emit screen-off.

Transport: LAN broadcast to 255.255.255.255:49160, plus
optional unicast to an operator-entered hub IP. The MJPEG
stream is **unauthenticated LAN HTTP** (same trust model as
the OAK bridge stream) — anyone on the segment can view it
while enabled. Max 2 stream clients, latest-frame-wins.
The hub only accepts announce stream URLs of the exact shape
`http://<host>:49163/stream`.

## Files

- `lib/services/eud_camera_protocol.dart` — wire spec, class
  map, person filter, announce parser, constraint strings.
- `lib/services/eud_camera_feed.dart` — hub discovery/liveness.
- `lib/services/eud_camera_controller.dart` — explicit enable.
- `lib/widgets/eud_camera_tile.dart` — control + hub tiles.
- `android/.../EudCameraService.java` — CameraX FGS, ML Kit,
  MJPEG server, UDP emitter.
- Hook: `UniversalCameraHub` attaches the feed;
  `camera_feed_screen.dart` gains the tiles (minimal lines —
  coordinate with PiCam work in that file).

## Verification owed on a real EUD

1. APK builds with CameraX 1.3.4 + ML Kit object-detection
   17.0.2 (first Gradle build is the integration check).
2. Enable flow: permission prompts, notification + privacy
   indicator visible, hub tile auto-connects, sightings
   narrate/coroborate, Stop from notification works.
3. Screen-off and folded behavior on the actual device/OEM;
   battery drain + thermal over 30 min.
4. Broadcast reachability on the field network (some APs
   block client broadcast — hub-IP unicast is the fallback).
