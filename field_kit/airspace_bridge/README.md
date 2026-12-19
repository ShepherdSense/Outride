# AIRSPACE bridge (EXPERIMENTAL)

Passive Remote ID dongle (LilyGO T-Dongle-S3, AIRSPACE firmware,
MIT) → this bridge → Outride app on UDP 49160 as
`cooperative_track` datagrams. Corroboration only; broadcasts
only — an RF-silent drone emits no Remote ID; identity is a
spoofable claim. Blind to BLE 5 extended advertising and Wi-Fi
NAN (firmware limit). Untested against live hardware.

    python3 airspace_bridge.py --port /dev/ttyACM0 --host <app-ip>
    python3 airspace_bridge.py --simulate fixtures/sample.csv
    python3 -m unittest test_airspace_bridge -v

Enable "AIRSPACE Remote ID dongle" in Outride Settings (default
off) or tap LISTEN on its home row. ID-only rows (no location
message yet) are logged, never forwarded — no honest position.
