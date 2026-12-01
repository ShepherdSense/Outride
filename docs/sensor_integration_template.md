# Sensor Integration Template

Status: TEMPLATE — the pattern every new Outride sensor follows.
Worked example: `voxl_integration_spec.md` (VOXL / Modal AI, first
sensor built to this template, 2026-12-01).

Jeremy's rule for all of it: **plug-and-play native integration** — when
someone plugs a system into Outride it should just connect and work, no
fiddling. A new sensor is done when the operator's only job is
physically connecting it (and, for a bridge, one install + one config
file); the app side registers itself.

## The pattern (7 steps, in order)

### 1. Typed Sensor Protocol verb(s)

- New `obs` verb(s) in `lib/services/sensor_protocol.dart`, following
  the CSI / WIND precedent: a typed model, a `parse*UdpJson` that
  never throws, a `*ParseResult` return type, fail-safe defaults
  (missing data ⇒ feature OFF / no opinion, never a confident wrong
  answer).
- Add the verb to `isKnownVerb`. Unknown verbs are skipped per the §1c
  parser contract — a future sensor must not break today's app.
- `toUdpJson` / `toLine` round-trip (UDP-JSON-only is acceptable for
  typed models, like CSI/WIND — record it in the spec).
- Update `docs/sensor_protocol_spec.md` in the same change.

### 2. Typed event variant

- New `@freezed` variant(s) in `lib/services/sensor_event.dart`;
  `parseEvent` dispatch; `toUdpJson()` arms. Update the file's header
  comment (verb count).

### 3. Driver ingest — one listener, exhaustive dispatch

- Ingest goes through `GenericSensorDriver._onDatagram` →
  `SensorEvent.parseEvent` → exhaustive `event.when(...)`. The
  exhaustiveness is load-bearing: a new verb must not silently fall
  through. Add the arm; store per-sensor latest state in maps with
  `latest*()` / `live*()` accessors and `@visibleForTesting` ingest
  hooks, same shape as CSI/WIND.
- The wire comes in on the shared `NodeUdpHub` UDP 49160 listener.
  No sensor gets its own port.

### 4. AppState: live-data-only status

- Node state in `AppState` (last-seen timestamps per sensor).
- Status derivation from live data only, never a placeholder:
  Connected = fresh data within the staleness horizon (30 s default);
  Standby = known/configured but stale; Off = never seen.
- Corroboration is upgrade-only (`corroborationFor`, boost >= 0,
  assert-enforced). No veto/suppress pathway anywhere. Silence is the
  safe default when geometry or inputs are missing.

### 5. GUI: Sensors grid card + instrument home

- One card in `lib/screens/sensors_screen.dart`: icon + name + short
  description + status pill, one colour per sensor (natural/brand
  colour, must not collide with an existing card). Tapping the card
  opens the sensor's instrument screen unchanged.
- New, unverified-on-hardware sensors are `experimental: true`
  (hidden while the Experimental sensors toggle is OFF) until a
  hardware bench verifies them — then the flag comes off in a
  follow-up change, not silently.
- Honest copy everywhere: estimates labeled estimates, absence is
  null/empty-state text (never zero-filled), no capability claims the
  sensor cannot prove.

### 6. Bridge: the sensor speaks Sensor Protocol JSON

- If the sensor cannot speak UDP 49160 JSON itself, ship a small
  bridge program (in `field_kit/<name>_bridge/`) that runs on or next
  to the sensor, reads the sensor's native interface read-only, and
  emits Sensor Protocol JSON. The bridge:
  - reads ONLY (never writes control / command channels to the
    sensor or its host system);
  - sends a `sensor_announce` datagram (`{"type":"sensor_announce",
    "kind":"<kind>","sensor":"<id>",...}`) on start + every 30 s to
    UDP 49160 (default: subnet broadcast, so no app-IP config is
    needed on a shared LAN) — this is the plug-and-play registration;
  - sends a STATUS heartbeat at the same cadence (capabilities,
    running state, model/version);
  - rate-limits its observations (no 30–60 Hz firehoses into the app);
  - degrades, never crashes, when a native feed is absent.
- No sensor SDK code is vendored or linked into the Flutter app. The
  SDK runs on the sensor's host; Outride only ever sees UDP JSON.
  Any bridge dependency's license is recorded in the integration spec
  BEFORE vendoring anything; if a license is unclear or incompatible,
  consume via the protocol only.

### 7. Docs, tests, review — before reporting done

- Integration spec in `docs/` (this template's §1–§6 instantiated for
  the sensor) + bridge README (install, config, verify, bench steps).
- `CHANGELOG.md` entry with honest scope ("experimental,
  unverified on hardware" until the bench passes).
- Tests: protocol parse + round-trip + malformed cases; event
  variants; corroboration (aligned / misaligned / no-input /
  never-negative); driver routing + announce + staleness; GUI card +
  instrument panel widget tests. Full suite green +
  `flutter analyze` clean.
- Independent code review (fresh subagent, protocol in
  `~/workspace/custom-skills/code-review/SKILL.md`); BLOCKING and
  SHOULD-FIX items fixed; suite + analyze re-run after fixes.
- Hardware bench steps written in the spec (the builder marks them
  NOT DONE here; Jeremy runs them on real hardware).

## Design rules that never bend

- **Defensive-only.** Perception/sensing data in; no commands out to
  any vehicle, weapon, jammer, or flight controller. Outride sends
  nothing to the sensed system.
- **Never-subtractive.** A new sensor never deletes or downgrades a
  detection on its own. Corroboration upgrades; the RF tripwire stays
  detection authority.
- **Honesty contract.** Estimates labeled estimates. "Consistent with,
  never confirmed" where required. No identity claims from sensing
  data. No imagery/person-shape claims from non-imaging sensors.
- **Fail-safe defaults.** Missing input ⇒ feature off / no opinion.
- **No silent failures.** Socket binds, parse errors, missing feeds:
  surface or log, never vanish.
- **Never-subtractive to the codebase either.** New verbs must not
  break existing parsers (lenient §1c contract); new cards must not
  disturb existing cards' status logic.
