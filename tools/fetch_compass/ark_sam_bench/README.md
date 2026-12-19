# ARK SAM GPS Mini → Fetch (ESP32-S3) bench

Ready-to-wire, **not hardware-verified yet** (built Dec 16, 2026;
nothing flashed). Board: ARK SAM GPS Mini Rev1.0 — u-blox
SAM-M10Q GPS + ST IIS2MDC magnetometer (I2C 0x1E).

## Wiring (power OFF while wiring)

| ARK SAM | ESP32-S3 | Notes |
|---|---|---|
| 5V | 5V/VBUS | **NOT 3V3** — board regulates down |
| GND | GND | common ground |
| MAG SDA | GPIO1 | Wire1 (2nd I2C bus); GPIO7/8 stay BMI160-only |
| MAG SCL | GPIO2 | |
| GPS TX | GPIO41 | S3 RX, NMEA 9600 |
| GPS RX | GPIO42 | S3 TX |
| PPS, RESETn | — | leave unconnected |

Plus **4.7 kΩ pull-ups: GPIO1→3V3 and GPIO2→3V3. Never pull
I2C to 5V** (IIS2MDC Vdd_IO operating max 3.6 V). Mount with
the board **arrow pointing at ball front**, as far from
LiPo/LoRa/steel screws as the shell allows.

Schematic: `ark-sam-esp32s3-full-boards-pinmap.png`
(copy also in `~/workspace/your_files/fetch-ark-sam-pinmap/`).
S3 pin order varies by devkit — match silkscreen names.

## Bench sketch

`tools/fetch_compass/ark_sam_bench/ark_sam_bench.ino`
(driver: `tools/fetch_compass/fetch_ark_sam_compass.h`)
in `outride-chat-harness-build`, branch `feature/chat-harness`.

1. Flash bench sketch, open serial 115200.
2. **Expected Wire1 scan: `0x1E` only** (the mag). GPS is
   UART, not on the scan. BMI160 0x69 stays on GPIO7/8; if
   present the bench uses it for tilt compensation, else it
   assumes flat (quality capped 0.15, below the orient
   threshold — heading shown for bench only, never orients).
3. `IIS2MDC OK (WHO_AM_I 0x40)` must print.
4. **Axis check (assumption, verify!):** rotate clockwise
   viewed from above, flat — heading must *increase* ~90°
   per quarter turn. If it decreases, press `f` (mirrorX),
   then recalibrate.
5. Press `c`: rotate slowly through all orientations 60 s,
   away from steel/cars. Bad cal is refused (range/sample
   gates) and not applied.
6. Point arrow at **true north** (phone compass), press
   `n`: applies mounting yaw in RAM. Magnetic heading
   should then read ~**+9.2°** in Fayetteville (declination
   −9.2°) — do not zero it; Outride WMM2025 converts to true.
7. BMI160 frame check: flat az≈+1g; tilt arrow down → ay
   goes negative; tilt right side down → ax negative. If
   signs differ, BMI160 is rotated vs the arrow — fix axis
   mapping before trusting tilt comp. Then verify N/E/S/W within ~5°, tilt 30° at a diagonal
   heading and confirm it holds.
8. GPS: outdoors, `fix:true` with lat/lon/sats/date in the
   FUSED JSON once the SAM-M10Q locks (cold start can take
   minutes). No fix → `lat:null,lon:null`, never 0,0.

Output JSON (same shape bridge/Outride already parse):
`{"event":"FUSED","heading_mag_deg":…,"declination_deg":-9.2,"mag_field_ut":…,"compass_quality":…,"fix":…,"sats":…,"lat":…,"lon":…}`
Uncalibrated quality 0.15 never orients the radar.

## Register verification (not guessed)

ST IIS2MDC datasheet DocID030986: WHO_AM_I 0x4F=0x40;
CFG_REG_A 0x60 (COMP_TEMP_EN b7 must be 1, ODR[3:2]
10=50 Hz, MD[1:0] 00=continuous → 0x88); CFG_REG_B 0x61
(OFF_CANC b1 + LPF b0 → 0x03); CFG_REG_C 0x62 (BDU b4,
BLE=0, I2C_DIS=0 → 0x10); STATUS 0x67 Zyxda b3;
OUTX_L..OUTZ_H 0x68–0x6D; sensitivity 1.5 mgauss/LSB
(0.15 µT/LSB), ±49.152 gauss typ. Cross-checked against
PX4's iis2mdc driver init. BMI160: CHIP_ID 0x00=0xD1,
CMD 0x7E=0x11, ACC_RANGE 0x41=0x03 (±2 g), data 0x12.

## Honest limits

- Host compile only: g++ stub syntax + tilt-math test
  (N/E/S/W + gates). No arduino-cli here, **not flashed,
  not hardware-verified**: axis orientation, ARK pin
  silkscreen order, GPS baud/format on this unit, and
  pull-up need (board may already have them — extra 4.7 kΩ
  in parallel is harmless) all confirm on the bench.
- Cal/yaw live in RAM in the bench; paste printed values
  into real Fetch firmware/NVS.
