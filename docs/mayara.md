# Mayara marine-radar ARPA ingest (EXPERIMENTAL)

Added 2026-12-12. Receive-only, default off, corroboration-only.
**Not hardware-verified** — no live Mayara server or marine radar
has been tested against this code yet.

## What Mayara is

[Mayara](https://github.com/MarineYachtRadar/mayara-server)
(Apache-2.0) translates proprietary marine-radar network protocols
(Navico BR24/3G/4G/HALO, Raymarine Quantum/RD/HD, Furuno DRS-NXT,
Garmin HD/xHD/Fantom, ONWA, Koden — see its README for the
tested vs awaiting-validation split) into the Signal K Radar API.
It runs on Windows/macOS/Linux (including Raspberry Pi) alongside
the brand's own MFD; it does not replace it. Its software ARPA
tracker (IMM/Kalman) computes course, speed, CPA, and TCPA, and is
enabled server-side with `--targets arpa`.

## Protocol (verified 2026-12-12)

Sources: mayara-server README + DEVELOPER.md, and the Signal K
Radar API documentation v3.4.0 (Mayara is the reference provider;
response shapes are kept in lockstep with signalk-server).

- Default port **6502**.
- `GET /signalk/v2/api/vessels/self/radars` →
  `{"version":"3.4.0","radars":{"nav1034A":{"brand":"Navico",
  "model":"HALO","name":"HALO 034A","radarIpAddress":"192.168.1.50"}}}`
- `GET /signalk/v2/api/vessels/self/radars/{id}/targets` → array of
  `{"id":1,"status":"tracking","position":{"bearing":0.789,
  "distance":1852,"latitude":52.3702,"longitude":4.8952},
  "motion":{"course":3.14159,"speed":3.34},
  "danger":{"cpa":150,"tcpa":324},"acquisition":"auto",
  "sourceZone":1,"firstSeen":"...","lastSeen":"..."}`.
  Units: meters, radians [0, 2π), m/s, seconds. `motion`,
  `danger`, `position.latitude/longitude`, and `sourceZone` are
  omitted when unknown. States: `acquiring → tracking → lost`.
  ARPA is optional in the API; a server without it answers **501**.
- Documented but **not used** by this v1 transport: the Signal K
  delta WebSocket `ws://{host}/signalk/v1/stream` (subscribe
  `radars.*.targets.*`; same target objects; final `null` value =
  deleted) and the binary protobuf spoke stream
  `.../radars/{id}/spokes`. REST polling was chosen because it is
  provably GET-only and cross-platform (ADOS precedent).

### Unverified

- Whether target polling alone keeps ARPA active: the Radar API
  docs say a provider may treat spoke-stream subscribers as
  "someone is watching" and let an unwatched radar stand down.
  Until proven on hardware, run Mayara's own GUI or the brand MFD
  alongside Outride.
- Real target cadence, position accuracy, and behavior with
  dual-range radars (`--merge-targets` shares targets between
  ranges server-side).
- The target schema carries **no AIS association field** in
  v3.4.0, so dark-vessel cross-checking is done Outride-side
  (below), not read from Mayara.

## Defensive boundary

Outride issues **GET requests only**, to the two read routes
above. It never PUTs a control (power/range/gain/transmit), never
POSTs a MARPA acquisition, never DELETEs a target, and never opens
the spoke stream. Redirects are refused; bodies are capped at
1 MiB. There is no code path that can task, tune, or transmit
through the radar.

## Fusion mapping

- Only `tracking` targets with a geographic position vote.
  `acquiring` is not yet ARPA-confirmed; `lost` is stale;
  bearing/distance-only targets (radar position unknown upstream)
  are counted and shown, never voted — projecting them from
  Outride's GPS would assume co-location.
- A vote joins the cooperative candidate pool: **+0.10 class,
  freshness-weighted (60 s window), one cooperative vote per
  Outride track total** across AryaOS/Sparrow/AIRSPACE/sentinel/
  ADOS/Mayara. It corroborates/upgrades only — never originates
  or vetoes a track; the RF tripwire stays detection authority.
- Coincidence radius floors at 300 m for this lane (ARPA
  centroids are vessel-scale; the 50 m drone default would almost
  never coincide).
- No `sensor_obs` MOTION emission (same reasoning as the
  cooperative lane: it would read as camera motion and export as
  EO evidence that does not exist).

## Dark-vessel logic

An ARPA track is cross-checked against fresh AIS positions from
the AryaOS lane (500 m, 5 min window — both sources are coarse):

- **matched** — an AIS identity claim coincides. A claim, never
  verified identity.
- **dark candidate** — fresh `tracking` track, AIS source enabled
  **and its listener actually bound/listening**, nothing heard
  matches: "no matching AIS/cooperative identity heard —
  unidentified/dark candidate, not an identification." Receiver
  range, small craft, buoys, and clutter all look like this.
  Never an identification claim, never a veto. Acquiring, lost,
  or stale tracks are never counted dark.
- **unchecked** — no AIS/cooperative source enabled, its listener
  not actually listening, or the track has no position / is not
  fresh-and-tracking. A radar-only (or deaf) setup never labels
  everything dark.

## Simulated mode

With Mayara enabled **and** simulated mode on, the feed
synthesizes four deterministic ARPA tracks around the GPS origin
(three positioned, one bearing-only, one still acquiring), every
one flagged and named **SIMULATED**, and touches no network. This
exercises the fusion lane without a radar. With no GPS origin, no
synthetic tracks are produced.

## Going live — what Jeremy needs

1. A supported marine radar on Ethernet (e.g. Navico HALO,
   Raymarine Quantum, Furuno DRS-NXT — full list in Mayara's
   README; Garmin and some Furuno/Raymarine models are
   implemented but awaiting real-hardware validation upstream).
2. mayara-server running on a host on the same network as the
   radar and Outride (Windows/macOS/Linux/Raspberry Pi; prebuilt
   binaries upstream), started with ARPA enabled:
   `mayara-server --targets arpa` (auto-discovers radars; brand's
   MFD can stay connected).
3. In Outride Settings: enable **MAYARA MARINE RADAR**, set the
   host (e.g. `192.168.1.20:6502`).
4. For dark-candidate flagging, also enable the AryaOS
   cooperative lane with an AIS source feeding it.
5. Keep Mayara's GUI or the MFD open alongside until the
   unwatched-radar caveat above is settled on real hardware.
