# Outride Marker — drone/robot illuminator package (EXPERIMENTAL)

Load onto a drone or robot **companion computer** (VOXL, Jetson, Pi,
any Linux board with Wi-Fi). It turns the platform into a Marker:
a known, steady RF source that Outride receivers (Fetch, ESP32 CSI
nodes) watch for disturbances — the airborne version of the Heltec
Marker idea, using the Wi-Fi card already on the drone.

**No flight control.** It never commands the aircraft. It reads
position/health and transmits two things:

1. **Illuminator beacon** — small UDP broadcast packets, default
   20 Hz, hard-capped at 50 Hz in code, on your own network
   (port 49165). Controlled packets, not flooding. TX power, channel
   and SSID are never touched; join the drone to your own Outride
   Wi-Fi (2.4 GHz for Fetch/ESP32 receivers; 5 GHz only helps if the
   receiver hears 5 GHz).
2. **Backhaul** — UDP 49160 to Outride, 1 Hz: `sensor_announce`
   (kind `marker`, every 30 s) and `MARKER_STATUS` with real GPS
   lat/lon, state, baseline validity, displacement, position
   source/age, beacon rate and health. The app parses and stores
   MARKER_STATUS (never dressed as VOXL POSE/VIO); a dedicated
   Marker card/map icon is the follow-up UI step.
   **Warning:** GPS coordinates are broadcast in plaintext on the
   LAN, unauthenticated — any listener can read or forge them.
   Run it only on your own trusted network.

## Honest motion rules

- **Perched / hovering steady** (within 0.5 m of anchor incl.
  altitude/heading, <0.2 m/s, settled 5 s of continuous samples):
  `baseline_valid=true` — steady enough to *try*; still coarse vs
  2.4 GHz CSI, receiver must confirm on hardware.
- **Moving**: `baseline_valid=false`, state `MOVING`. The beacon
  keeps transmitting (link stays measurable) but receivers must gate
  disturbance claims — platform motion swamps a person's disturbance.
  No motion compensation is faked; displacement from anchor is
  reported so the app can show why.
- **No position**: state `NO_POSITION`, no POSE sent, never a fake fix.

## Position sources (first hit wins)

1. `position_file` — JSON a platform bridge writes:
   `{"lat":..,"lon":..,"alt_m":..,"heading_deg":..,"speed_mps":..}`
   (MAVLink/ROS bridges just write this file; Marker stays decoupled
   from any autopilot.)
2. `gpsd` — local gpsd TPV.
3. Static perch coordinates in config.

## Install

```sh
./install.sh   # installs service DISABLED; edit config, then enable
python3 marker.py --simulate --duration 2   # dry run, sends nothing
python3 -m unittest discover -s tests
```

Edit `/etc/outride-marker/marker.conf`: unique `id`, your subnet
broadcast, position source.

## Limits, stated plainly

- Marker is an emitter: it reveals the platform's position to anyone
  listening. That is the trade for an illuminator.
- Detection range is the inner ring — tens of meters class for
  person disturbance on Wi-Fi links, not 500 m. Silvus mesh links
  remain the long-range layer.
- No receiver has yet measured disturbance on this beacon on
  hardware — that bench test (Marker + Fetch/ESP32 CSI) is the gate
  before any detection claim. Fail-closed config: nothing transmits
  until `enabled=true` with a private broadcast destination.
- Stdlib-only Python 3, ~9 KB. Nothing bundled into the Android APK;
  Windows/Android apps only receive.
