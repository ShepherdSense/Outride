# Rebase notes — LR20 Fetch app wiring (2347aa7 + 59f2668) onto Outride v0.32.0

Branch: `feature/lr20-fetch-v0320`, base `v0.32.0` (04c4cb0).
Fix source: local repo `~/workspace/outride-lr20-fetch-build`,
branch `feature/lr20-fetch-app-wiring`, commits 2347aa7 + 59f2668,
whose base was v0.30.1 (ef91eac). Cherry-picked (not rebased): the fix
branch has only two commits on an old base, and cherry-pick keeps the
v0.32.0 history linear and the two fix commits identifiable.

## Resolution rule (throughout)

Preserve ALL v0.32.0 content by default (VOXL integration, map-pack 404
fix, Windows sluggishness fix, warm-amber theme, motion layer, tripwire
notifications, Hungarian stitching, Freezed sensor events). The fix's
behavior wins ONLY where the LR20 wiring requires it: Add Radio
blank-address path, FetchDriver BINARY ingest, trust gating, SENSOR BUS
auto-add, UNTRUSTED surfacing. The fix commit is a 114-file sync from a
working tree (`rf_sentry`) whose state diverges from v0.30.1 in many
places unrelated to LR20; those sync-drift hunks were reverted wherever
they removed v0.32.0 content.

## Cherry-pick 1: 2347aa7 — conflicts (17 files)

### Resolved to v0.32.0 (HEAD) — no fix behavior lost

- `.github/workflows/build-apps.yml` — fix deleted it; v0.32.0 keeps it.
  Kept. (Fix deletion was sync drift; the workflow builds the apps.)
- `lib/services/sensor_event.dart`, `lib/services/sensor_event.freezed.dart`
  — fix deleted both; v0.32.0 keeps them and `GenericSensorDriver` still
  dispatches through `SensorEvent.parseEvent` (which delegates to
  `SensorProtocol.parseUdpJson`, so the trust flag flows through).
  Kept.
- `lib/widgets/animated_value_text.dart` — fix deleted it; still imported
  by v0.32.0 `events_list_screen`, `radios_links_screen`,
  `sensors_screen`. Kept.
- `assets/icon/outride_icon_1024.png` — both sides added (rename of
  `shepherd_icon_1024.png`); kept the v0.32.0 bytes.
  `assets/icon/cooper_icon_linkedin_1024.png` — v0.32.0 addition, kept.
  `assets/icon/shepherd_icon_1024.png` — deleted by both, stays deleted.
- `pubspec.yaml` / `pubspec.lock` — fix set version `0.29.7-experimental`
  and REMOVED `freezed_annotation`, `fl_chart`,
  `flutter_local_notifications`, `permission_handler` (+ dev dep
  `freezed`). v0.32.0 keeps all of those and adds `mqtt_client`
  (Meshtastic MQTT tap). Kept v0.32.0 entirely; the LR20 wiring needs
  no new dependency.
- `lib/services/build_age.dart` — fix `buildDate` 2026-11-23; v0.32.0
  cut date is 2026-12-01. Kept v0.32.0. (`test/build_age_test.dart`
  likewise kept at the v0.32.0 date.)
- `lib/services/experimental_build.dart` — fix `kExperimentalVersion`
  `0.29.7-experimental` / base `0.29.7`; v0.32.0 is `0.32.0` / `0.32.0`.
  Kept v0.32.0.
- `CHANGELOG.md` — kept the v0.32.0 entry; added an "Unreleased" LR20
  rebase entry on top (see bottom of this file for the entry text).
- `README.md` — kept v0.32.0 (latest-release v0.31.0 row + version
  table); the fix's side was the stale v0.29.7 text.
- `test/picture_sensors_test.dart` — kept the v0.32.0 grid tests (11
  cards incl. VOXL); the fix's side tested the old 7-row layout.
- `lib/services/generic_sensor_driver.dart` — kept the v0.32.0 driver:
  VOXL `sensor_announce` handling + DETECT/POSE/VOXL_STATUS verbs via
  the `SensorEvent` exhaustive dispatch, VOXL map pruning. The fix's
  replacement dispatch (direct `SensorProtocol` parsing) would have
  DROPPED the whole VOXL integration. It is not needed for LR20:
  `SensorEvent.parseEvent` delegates BINARY to
  `SensorProtocol.parseUdpJson`, which (after 59f2668) carries the
  `untrusted` flag, and the 59f2668 trust gate is applied to `_ingest`
  (see cherry-pick 2). The fix's `_csiGateState` whitespace join was
  also discarded.

### Merged by hand — v0.32.0 structure, fix behavior ported in

- `lib/screens/settings.dart` — v0.32.0 moved Radios out of Settings
  into `RadiosNetworksScreen`; the fix's `_addRadio` + inline Radios
  section belong to the old layout. Kept HEAD's navigation tile and
  dropped the fix's `_addRadio` from Settings; the fix's behavior was
  PORTED into `lib/screens/radios_networks_screen.dart` instead (see
  below). Also restored two v0.32.0 pieces the fix's clean hunks had
  removed: the `_fetchNotificationsEnabled` field + sync + the "Fetch
  trip notifications — EXPERIMENTAL" section, and the footer tagline
  `OUTRIDE — PROTECT THE HERD.` (the fix had reverted it to
  `FIRST OUT. FIRST TO KNOW.`; 59f2668 fixes the same line).
- `lib/screens/sensors_screen.dart` — v0.32.0 rewrote this as an
  11-card grid (incl. VOXL card); the fix's side is the old 7-row
  layout. The cherry-pick merge also produced a duplicated
  `_SensorsScreenState` class outside the marked conflicts, so the
  file was restored to HEAD wholesale and the fix's ONE behavior
  ported in: the Fetch Ball card's status pill reads
  `Connected · UNTRUSTED` when `state.fetchDriver?.hasUntrustedEvents`
  is true (new optional `statusNote` on `_SensorCard`, rendered by
  `_statusPill`). The fix's Bench row was NOT ported: the bench
  screen/services exist in the tree (see "new files" below) but are
  unlinked from the v0.32.0 Sensors grid — no v0.32.0 card pointed
  there, and adding one is outside the LR20 scope.

### Ported to `lib/screens/radios_networks_screen.dart` (v0.32.0 home of Add Radio)

- `_addRadio`: blank address now accepted for `addresslessDriverIds`
  (fetch/sensor/esp32/camera); address-requiring drivers still get
  the "Enter the radio address (IP)" snackbar. Adding FETCH also adds
  SENSOR BUS once (only when no `sensor` config exists) with the
  "SENSOR BUS added too — Fetch corroboration rides the sensor bus."
  snackbar. Poll interval uses `widget.state.settings.pollInterval`
  (v0.32.0 form has no per-add interval field, unlike the fix's
  Settings form).
- Driver dropdown `onChanged`: switching to an addressless driver
  clears any stale address (fix behavior).
- Addressless hint under the address row: "NO ADDRESS NEEDED — THIS
  DRIVER LISTENS ON UDP 49160." plus the SENSOR BUS sentence ONLY for
  FETCH (59f2668 fix #5).

## Cherry-pick 1: 2347aa7 — clean-applied changes REVERTED to v0.32.0

These applied without conflict but remove v0.32.0 (= v0.30.1, untouched
between v0.30.1 and v0.32.0) content. Each was reverted to the v0.32.0
version; the fix carries no LR20 behavior in them.

- `lib/main.dart` — fix inlined `AppTopBar` into main (dropping the
  widget) and added an EXPERIMENTAL pill. Restored v0.32.0's main
  (AppTopBar + SIMULATED/LIVE pill). The EXPERIMENTAL pill is not LR20
  behavior.
- `lib/theme.dart` — fix reverted the warm-amber accent (Jeremy's
  2026-11-25 pick) to transparent-purple buttons and DELETED
  `OutrideColors.accent`. Restored v0.32.0's theme wholesale.
- `lib/screens/events_list_screen.dart` — fix removed the motion layer
  (`AnimatedValueText`, `SlideInRow`, `_TriageButton`). Restored.
- `lib/screens/picture_screen.dart` — fix removed `LiveDot` /
  `AnimatedSwitcher` and reworded the start/stop comment to the old
  purple style. Restored.
- `lib/screens/radios_links_screen.dart` — fix removed
  `LinkDipSeriesCard` (FL Chart dip history) + `TripStateIndicator` +
  `AnimatedValueText`. Restored.
- `lib/services/tripwire.dart` — fix removed the `TripState` enum +
  `stateFor()` + transitions (v0.30.0 explicit alert lifecycle).
  Restored.
- `lib/services/track_stitcher.dart` — fix removed `checkHandoffs()`
  (Hungarian batch) + the `withProbabilities` test seam. Restored
  v0.32.0's version; the fix's `app_state` per-driver `checkHandoff`
  loop calls the single-driver form, which v0.32.0's stitcher still
  has.
- `windows/flutter/generated_plugin_registrant.cc`,
  `windows/flutter/generated_plugins.cmake`,
  `android/app/src/main/java/io/flutter/plugins/GeneratedPluginRegistrant.java`,
  `android/gradlew` — fix dropped `flutter_local_notifications`,
  `patrol`, `permission_handler` registrations (its tree lacked those
  plugins). Restored v0.32.0's generated files; tripwire notifications
  needs the notifications plugin.
- `docs/sim/main.dart.js`, `docs/sim/flutter_bootstrap.js`,
  `docs/sim/version.json`,
  `docs/sim/assets/fonts/MaterialIcons-Regular.otf` — fix regenerated
  the web sim from its v0.30.1-era tree, which would regress the
  v0.32.0 sim (VOXL / map-pack / sluggishness fixes). Reverted to the
  v0.32.0 sim artifact. (The sim is a build artifact; it is NOT
  rebuilt in this rebase.)

## Cherry-pick 1: 2347aa7 — the 18 deleted files (11 lib + 7 test)

The fix deleted these relative to v0.30.1. ALL were still present in
v0.32.0 AND still imported/used there, so ALL were restored to their
v0.32.0 versions. None of the deletions is required by the LR20 fix:
the fix's own code paths do not depend on their absence (the
`generic_sensor_driver` rewrite that dropped the `sensor_event`
import was itself reverted in favor of the v0.32.0 driver; the
`fusion_bench_association` Hungarian inlining coexists with a
restored `hungarian.dart` since it no longer imports it).

Lib (11): `lib/services/hungarian.dart` (imported by
`fusion_bench_association.dart`, `track_stitcher.dart`),
`lib/services/sensor_event.dart` + `sensor_event.freezed.dart`
(imported by `generic_sensor_driver.dart`),
`lib/services/tripwire_notifications.dart` (imported by `app_state.dart`),
`lib/widgets/animated_value_text.dart`, `lib/widgets/app_top_bar.dart`
(imported by `main.dart`), `lib/widgets/link_dip_series_chart.dart`,
`lib/widgets/live_dot.dart`, `lib/widgets/outride_motion.dart`,
`lib/widgets/slide_in_row.dart`, `lib/widgets/trip_state_indicator.dart`
(all imported by v0.32.0 screens/widgets).
Tests (7): `test/link_dip_series_chart_test.dart`,
`test/outride_motion_test.dart`, `test/sensor_event_test.dart`,
`test/top_bar_pills_desktop_test.dart`,
`test/track_stitcher_hungarian_test.dart`,
`test/tripwire_notifications_test.dart`, `test/tripwire_state_test.dart`.
Also restored (same reason, non-code): `.github/workflows/build-apps.yml`,
`docs/.nojekyll`, `docs/lora_key_refresh_spec.md`,
`docs/lora_psk_codec_spec.md`, `docs/shepherd_cot_output_spec.md`.

## Cherry-pick 1: 2347aa7 — clean-applied changes KEPT

- `lib/services/fetch_driver.dart` — LR20 BINARY ingest
  (`lr20:fetch-ball` sensor_obs → same event store, UNTRUSTED,
  `lr20IngestedCount` / `hasUntrustedEvents`, rewritten setup hint).
- `lib/services/radio_driver.dart` — new `addresslessDriverIds`
  (`fetch`, `sensor`, `esp32`, `camera`).
- `lib/models/fetch_event.dart` — `tryParseBinaryJson`, five-trip-bool
  rule, fix = lat/lon present, BFI never read.
- `lib/screens/fetch_screen.dart` — UNTRUSTED chip + LR20/SENSOR BUS
  status rows + rewritten setup hint.
- `lib/state/app_state.dart` — KEPT the fix's additions
  (`sensorBusDriver` / `hasSensorBusDriver` / `hasSensorBusConfig`,
  bench recorder + feed server/client fields and hooks, per-driver
  `checkHandoff` loop, `kIsExperimentalBuild` web-sim exemption,
  `resolveSimulatedMode(isExperimentalBuild:)` calls) AND RESTORED the
  v0.32.0 pieces the fix's sync had deleted: the
  `tripwire_notifications.dart` import, `tripwireStateFor()`,
  `fetchNotificationsEnabled` + `_tripwireNotifier` / `tripwireNotifier`
  getter / `tripwireNotifierForTest` + `setFetchNotificationsEnabled`
  + its persistence in the voice-settings load/save + the notification
  channel in `_maybeAnnounceFetchTrips`. (The fix's deleted
  `feedServerStatus` field was re-added by the fix itself in the bench
  block, so it is present.)
- `lib/services/simulated_mode.dart` — `resolveSimulatedMode` gains
  `isExperimentalBuild` (needed by the fix's `app_state` calls).
  Additive; kept.
- `lib/services/feed_server.dart` / `feed_server_io.dart` /
  `feed_server_stub.dart` / `feed_client*.dart`, all `bench_*.dart`
  services, `lib/screens/bench_screen.dart` + their tests, `test/feed_server_test.dart`,
  `test/lr20_fetch_wiring_test.dart`, `test/top_bar_360_test.dart`,
  `experimental/README.md`, `web/index.html`, `web/manifest.json`,
  `web/favicon.png`, `web/icons/Icon-*.png`,
  `tools/stone_soup_bench/bench_plot.png`,
  `docs/outride_icon_cartoon_backup.png`,
  `docs/outride_icon_v0220_backup.png` — new files from the fix sync;
  kept (they add content, displace nothing). Note the bench screen is
  currently unlinked from the v0.32.0 Sensors grid (see
  sensors_screen note above).
- `lib/services/fusion_bench_association.dart` /
  `fusion_bench_harness.dart` — bench-only changes; kept.
- `lib/services/fleet_service.dart` — the fix's one-line change
  (`appVersion` `'0.29.7'` → `'0.29.7-experimental'`) was corrected to
  `'0.32.0'`: v0.32.0 never bumped that stale string, and
  `0.29.7-experimental` is wrong on this line.
- `lib/services/offline_map_source.dart` — tile user-agent
  `'Outride/0.29.7-experimental'` corrected to `'Outride/0.32.0'`
  (same stale-string reason).
- `test/fetch_driver_test.dart`, `test/fetch_event_test.dart`,
  `test/fetch_screen_test.dart`, `test/simulated_mode_test.dart` —
  fix's versions (carry the LR20 / experimental-param groups); kept.

## Cherry-pick 2: 59f2668 — conflicts (2 files) + clean applies

New head after this pick: 4c63c59.

- `lib/models/sensor_observation.dart` — merged both sides: kept the
  v0.32.0 VOXL DETECT fields (`detectLabel`, `bearingRelDeg`,
  `detectCam`) AND added the fix's `untrusted` field (default false)
  with its provenance comment, in both the constructor and the field
  declarations.
- `lib/screens/settings.dart` — the fix's hint/tagline hunk targeted
  the old inline Radios section, which does not exist on this line
  (radios live in `RadiosNetworksScreen`). The conflict had an empty
  HEAD side; deleted the whole block. The FETCH-only hint already
  lives in `radios_networks_screen.dart` (see above), and the tagline
  is already `PROTECT THE HERD` from the cherry-pick 1 resolution.
- Clean applies, all verified in the tree: `SensorProtocol` trust
  parsing (`trust: "untrusted"` → `untrusted: true`, absent =
  trusted), BINARY trip-bool derivation for `lr20:fetch-ball`, and
  `toUdpJson` re-emitting `trust`; `GenericSensorDriver._ingest`
  trust gate (`if (o.untrusted) return` before any virtual-link
  state) + class-doc TRUST GATE paragraph; `FleetService` fleet-hop
  copy (`untrusted: obs.untrusted`); `FetchEvent` bridge-`t` kept as
  local time (`at = bt.toLocal()`); `FeedServer` stop/start race fix
  (`_stopping` future); updated tests (`lr20_fetch_wiring_test`,
  `sensor_protocol_test`, `fleet_service_test`, `fetch_event_test`,
  `feed_server_test`).

## Verification

- `flutter pub get`: clean, no pubspec.lock change.
- `dart analyze` on the 14 touched files: clean. Whole-tree
  `dart analyze`: clean.
- `flutter test test/lr20_fetch_wiring_test.dart --concurrency=1`:
  19/19 passed (trust-gate group, Add Radio group on
  RadiosNetworksScreen, FetchScreen UNTRUSTED group).
- Full suite, first run (`--concurrency=1`, log
  `/tmp/lr20-v0320-full-suite.log`): 1,493 passed, 13 failed.
  Failure analysis — NONE was an LR20 regression:
  1. `simulated_mode_test` (5) + `top_bar_360_test` (1): the fix's
     tests assert EXPERIMENTAL-branch behavior (web opens LIVE, no
     sim lock, EXPERIMENTAL pill in main). This tree is the LIVE
     v0.32.0 line — `kIsExperimentalBuild` is `false` here, so the
     web sim lock applies and main has no pill. Reconciled by
     skipping those 6 tests when `!kIsExperimentalBuild` (assertions
     unchanged; they stay live for the experimental branch).
     `skip:` is `bool?` in this flutter_test, so no reason string.
  2. `sensor_event_test` (6 round-trips): the restored v0.32.0
     fixtures lacked the `trust` field that 59f2668's `toUdpJson`
     now emits. Reconciled by adding `'trust': 'trusted'` to the
     six legacy-verb fixtures (the test asserts the CURRENT wire
     format round-trips; CSI/WIND/DETECT encoders do not emit the
     field and were untouched).
  3. `feed_server_test` (1): hardcoded `'0.29.7-experimental'`
     version expectation vs `kExperimentalVersion` (`0.32.0` on
     this line). Reconciled by expecting `kExperimentalVersion`.
  The burst test (`stop→start burst ... recovers cleanly`) passed
  on the first run, confirming the 59f2668 feed-server race fix.
- Full suite, second run after reconciliation (log
  `/tmp/lr20-v0320-full-suite-2.log`): **1,500 passed, 0 failed,
  6 skipped** (`05:16 +1500 ~6: All tests passed!`, exit 0). The 6
  skipped are the experimental-branch-only tests above. Final head:
  1b85f8a (plus this notes commit).

## Rebase follow-up commit (test adaptation + notes)

- `test/lr20_fetch_wiring_test.dart`: the Add Radio group pumped
  `SettingsScreen` in the fix tree, but on v0.32.0 the form lives in
  `RadiosNetworksScreen`. The four form tests now pump
  `RadiosNetworksScreen` directly (`pumpRadios`); only the footer
  tagline test still pumps `SettingsScreen`. No test expectation was
  weakened — same assertions, same driver labels (verified identical
  in v0.32.0's `driverTypes`), same snackbar strings.
- `REBASE-NOTES.md` (this file) completed and committed with the
  rebase.
- No v0.32.0 file was lost to the rebase: every deletion the fix
  attempted was restored (see "the 18 deleted files" above), and the
  only v0.32.0 content deliberately not carried forward is the
  EXPERIMENTAL pill in `main.dart` (cosmetic, not LR20 behavior) and
  the Bench row link from the old Sensors layout (the bench screen
  and services are in the tree, unlinked from the v0.32.0 Sensors
  grid — see sensors_screen note above).

