# AryaOS cooperative-track ingest (EXPERIMENTAL)

Added 2026-12-11 to the chat-harness test build at Jeremy's call
("add them to the test build"). Integrated but **untested against
real AryaOS hardware** — no gateway has been run against this code.

## What AryaOS is

AryaOS 2 (github.com/snstac/aryaos, Apache-2.0) is a Raspberry Pi
gateway image that receives cooperative broadcasts — ADS-B
aircraft, AIS vessels, Remote ID drones, DJI DroneID — and
republishes them as CoT tracks for TAK. Outride's side is
receive-only: it listens on the CoT multicast group it already
ingests (default 239.2.3.1:6969, Settings → listen group/port) and
classifies the events. Outride never transmits to AryaOS and never
tasks it. No AryaOS code is vendored; this is a wire-format
consumer only, so license interaction is nil (Outride GPLv3).

## How it plugs in

- Settings switch **ARYAOS COOPERATIVE TRACKS (EXPERIMENTAL)**,
  default off. Shares the CoT listen socket with the emitter path;
  either toggle holds the socket open.
- Home page DEVICES row **AryaOS gateway** — COOPERATIVE TRACKS
  (CORROBORATION) · COT MULTICAST · PORT UDP <group>:<port> (the
  configured listen endpoint, a real value). NEEDS A TAP when off,
  FINDING while listening with nothing heard, CONNECTED with a
  track count, UNAVAILABLE with the bind error.
- Classification (`lib/services/aryaos_cot.dart`) requires
  **positive evidence** — a bare air/sea CoT type is not enough
  (any TAK user can emit one, including Outride itself; own
  `OUTRIDE-` and emitter-prefix events are excluded outright).
  Recognised: ADS-B uid `ICAO-<hex>` (WIDELY REPORTED) or explicit
  token markers, AIS type `a-u-S-X-M` (CONFIRMED default) or
  MMSI-shaped uid, Remote ID/DroneID token markers (drone type
  strings are UNREAD in primary docs — never guessed), or AryaOS
  provenance (`COT_HOST_ID=aryaos-<suffix>` in remarks, CONFIRMED)
  with a feed-tool type shape. Friendly `a-f-*`, hostile `a-h-*`,
  and ground events are refused. AIS vessels are listed but never
  vote on an air track. Identity claims are anchored to known uid
  shapes and rendered as claims, never verified identity.
- Dedupe: source + identity claim. A drone serial the direct
  Remote ID receiver already holds is excluded from corroboration
  so one broadcast never votes twice.

## Corroboration contract

Cooperative tracks **corroborate/upgrade only**: a fresh broadcast
coincident with an existing Outride track adds the same
freshness-weighted +0.10 class as emitter/vision corroboration.
They never originate a track, never create a tripwire alert, and
never veto or downgrade anything. Evidence wording is
"coincident … consistent with, not confirmed".

## Honest limits

- These are **broadcasts**. An RF-silent drone emits no ADS-B, no
  Remote ID, no DroneID — absence of a cooperative track means
  nothing and must never read as "airspace clear".
- Identity is whatever the emitter chose to send; spoofing a
  broadcast identity is trivial and this layer cannot tell.
- Classification conventions follow the AryaOS feed-tool family
  (adsbcot/aiscot/dronecot shapes) as researched 2026-12-11:
  Mesh SA multicast 239.2.3.1:6969 is the default egress
  (CONFIRMED, via COTBridge), but a gateway configured for a TAK
  Server **replaces** Mesh SA output — then this ingest hears
  nothing until a mesh/unicast lane is added on the gateway
  (COTBridge lanes accept `udp+wo://<outride-host>:<port>`).
  Drone uid/type/remarks formats are UNREAD in primary docs;
  exact conventions of a given build are unproven until a real
  gateway is on the bench. Anything unrecognised is dropped, not
  guessed at.
- Stale times are the gateway's (AIS default is 3600 s,
  CONFIRMED) — Outride applies its own observation window and
  freshness weighting instead of trusting them.
