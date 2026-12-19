## Outride v0.33.0 — Protect the herd

- **MapLibre maps, both platforms** — USGS satellite/topo basemaps, DEM hillshade, SAT/TOPO toggle, whole-CONUS opening view with live GPS dot, offline auto-download of the current area (SAT+TOPO). Old tile-pack stack removed. Windows home is a whole-screen draggable/zoomable map with glass status tiles and ALERTS/HUNT toggles; Android mission UI, Cooper adaptive icon, nav-dock inset fixed.
- **New GUIs** — Windows Obsidian-style charcoal/purple glass shell, ribbon-only; Android mission-control UI. Android freeze fixed (single ONNX Runtime).
- **Deterministic control harness** — plain-language commands, confirm-first consequential changes, Whisper English STT, skills + review-gated skill packs, Jev shadow-only (default off). Loaded-model AI off.
- **Cameras list-first** — ACTIVATE/DEACTIVATE tiles, OAK-D Pro / OAK4-D, PiCam, EUD camera modes (experimental). Object-class only.
- **Fetch** — radar fused dot/trail, honest distinct-transmitter count, compass rotation software-ready (magnetometer not fitted), LoRa orientation design-only, CSI/vitals bench-only.
- **Integrations (receive/corroboration-only)** — Mayara marine-radar ARPA, AryaOS CoT, Sparrow/AIRSPACE/remoteid-sentinel/ADOS feeds (cooperative feeds default off), vision bridge, universal plug-in detection.
- **Crash log + watchdog**, frame-coalesced notifications, map repaint isolation.
- **Web sim + Android sim** updated: https://shepherdsense.github.io/Outride/sim/ and https://shepherdsense.github.io/Outride/sim-android/

Downloads: `outride-windows.zip` (unzip and run; unsigned — SmartScreen → More info → Run anyway), `outride-android.apk` (debug build; grant location for GPS).
Defensive-only: sensor ingest only, no jamming/deauth/offensive transmit, no identification.
