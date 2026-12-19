# Home page ↔ ML seam

The home page (tab 0, `lib/screens/picture_screen.dart` + `lib/widgets/home_device_list.dart`)
and the ML build (drone-type classification + false-alarm filtering, branch
`feature/ml-drone-type-noise-filter`) are parallel work on separate branches.
They share NO code: the home page does not import anything from the ML
branch, and the ML side does not import anything from the home page. This
doc is the contract between them — what the home page guarantees, and what
it expects back.

## What the home page guarantees to the ML side

1. **One fused picture, one entry point.** `AppState.start()` is still the
   only way a session begins. Start resets the tracker, clears history,
   rebuilds the tripwire, and starts every enabled poller
   (`lib/state/app_state.dart`, `start()`). The home page's START button
   calls exactly that — no second start path exists.
2. **Every connected device is visible in one list.** `AppState.homeDevices`
   (via `HomeDiscovery`, `lib/services/home_discovery.dart`) is the merged
   device list: radio configs, `sensor_announce` devices (VOXL today, any
   kind tomorrow), remembered devices, LAN-scan hits, BLE sightings,
   Wi-Fi APs in view, tunnels. Each entry carries `familyId`, `address`,
   `role`, `transport`, `port` (real values only), `status`, and `reason`.
   The ML side can read this list to know what is feeding the picture —
   it never needs its own discovery.
3. **Devices that appear after launch join automatically.**
   `HomeDiscovery` callbacks (`onAnnounce`, `onFetchTraffic`,
   `onCandidate`) add the SENSOR BUS ingest path when it is missing and
   `AppState.addRadio` restarts polling when already running and not
   simulated, so a new driver's observations flow into the existing
   fusion path with no tap. Note: auto-add itself is NOT gated on
   simulated mode — an announce or Fetch traffic heard while
   simulated still adds the SENSOR BUS / FETCH config. A live ball
   near a sim session therefore auto-adds a real config; that is an
   open call for Jeremy (Dec 2026), not an assumption — do not
   "fix" it unilaterally.
4. **Fusion inputs are typed and bounded.** Observations arrive as
   `SensorObservation` (`lib/models/sensor_observation.dart`) via
   `GenericSensorDriver.observationsSince` / `latestPerSensor`, VOXL
   DETECT/POSE via `AppState.voxlNodes` / `latestVoxlDetections`, and RF
   link samples via the pollers. The ML side reads these; it never
   re-parses UDP datagrams.
5. **Detection authority never moves.** The RF tripwire (`Tripwire`) is
   the only thing that can declare a detection. Everything else —
   sensors, VOXL, FETCH, ML — corroborates or upgrades, never vetoes.
   The home page never shows an ML label as a detection.

## What the home page expects back from the ML side

1. **Corroboration only.** A classifier output (drone-type label +
   confidence, false-alarm verdict) may raise or lower a track's
   displayed confidence and may annotate an event. It must never
   create a track, never clear a tripwire alert, and never suppress
   an alert the tripwire raised. A missing/unloaded model degrades
   to "no ML label", never to a different detection.
2. **Labels, not verdicts, in the UI.** Where an ML label is shown it
   is labelled as a model estimate (e.g. "ML: POSSIBLE FIXED-WING
   0.62"), next to the tripwire state, never in place of it.
3. **No new discovery, no new transport.** The ML side does not open
   sockets, scan, or add devices. If it needs a feed it does not
   have, that is a home-page/discovery gap to file — not a side
   channel to build.
4. **No dependency from the home page.** The home page compiles and
   runs with the ML branch absent (it does today). Any ML hook the
   home page eventually calls must be a nullable, default-off
   interface owned by AppState — never an import of ML files.

## Deliberately out of scope for this seam

- Model format, training data, on-device runtime (TFLite or other):
  the ML branch owns those choices.
- Any chat/harness surface: separate branch, separate contract.
- Any change to the tripwire thresholds or the fusion weights: the
  ML branch proposes, the home page does not pre-approve.
