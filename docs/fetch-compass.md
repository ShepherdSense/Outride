# Fetch true compass — hardware required
Current stack has NO magnetometer (BMI160 = accel/gyro only; no
BMM150/QMC5883/HMC5883/LIS3MDL in inventory/BOM). Radar cannot
auto-turn until this is fitted. Software is ready and waiting.
## Option A: Raspberry Pi Sense HAT (Jeremy has one, Dec 16)
Yes — wire direct to ESP32-S3, no Pi. Sensors are 3.3V I2C.
Sense HAT 40-pin header, physical pin numbers:
  pin 1  3V3 -> S3 3V3     pin 3  SDA -> S3 GPIO1
  pin 5  SCL -> S3 GPIO2   pin 6  GND -> S3 GND (common ground)
Second I2C bus (Wire1) on GPIO1/2 per Jeremy Dec 16, so the
GPIO7/8 bus stays BMI160-only. GPIO1/2 carry no strapping,
PSRAM, JTAG or Fetch reservation. Other-side pins NOT to use:
GPIO35/36/37 = octal PSRAM on the N16R8 (wiring there crashes
it), GPIO0/GPIO45 = strapping (boot mode / flash voltage; an
I2C pullup on GPIO45 can select 1.8V flash), GPIO41/42 = Fetch
GPS, GPIO39/40 = JTAG (usable, no need), GPIO38/48 = onboard
RGB LED on common devkits, GPIO47/21 = free spares.
DO NOT connect pins 2/4 (5V, LED-matrix rail only) and do not
wire ID-EEPROM pins 27/28. Bus addresses: LSM9DS1 mag 0x1C,
accel/gyro 0x6A, ATtiny LED/joystick 0x46, LPS25H 0x5C,
HTS221 0x5F (BMI160 0x69 is on the other bus now). Pullups:
the HAT main bus relies on the Pi's 1.8k pullups; S3 internals
are weak (~45k) and no BMI160 breakout shares this bus, so
4.7k GPIO1->3V3 and GPIO2->3V3 are REQUIRED (never to 5V). WARNINGS: power off while wiring;
never power HAT from Pi and S3 at once (regulator backfeed);
pin 1 is the square-pad/silkscreen end of the header — count
carefully, mirrored counting puts 3V3 on the wrong pin. With
5V unconnected the LED matrix back-powers through 3V3 and
lights: pins 2/4 sit live just under 3.3V (don't short them),
LED current loads the S3 3V3 regulator (brownout risk with
LoRa — measure/watch it) and disturbs the magnetometer, so
calibrate in the exact state it will run, never write to 0x46.
Board LEDs-up (az~+1g), mark the HAT edge that is ball front. HAT is bench/compass-proof size, too big
for the ball; LIS3MDL below remains the in-ball part.
Driver: tools/fetch_compass/fetch_sense_hat_compass.h (LSM9DS1
mag + its own accel for tilt comp, mag axes mapped
(-my,-mx,mz) into accel frame). Bench sketch:
tools/fetch_compass/sense_hat_bench/ — I2C scan (expect
1c 46 5c 5f 6a; 0x39 = V2 colour sensor, expected), then in
one session: 'c' 60s cal outdoors/away from steel (refuses
bad cal), 'n' with front at TRUE north (phone compass —
applies yaw in RAM so magnetic heading reads ~+9.2 there;
do NOT zero it, Outride WMM applies declination), verify
N/E/S/W within ~5deg, tilt 30deg at a DIAGONAL heading and
confirm it holds. Sketch emits event:FUSED + declination, so
the serial bridge forwards it and the radar auto-turns; real
Fetch firmware should merge heading into its FUSED+GPS event
instead of the declination const. Uncalibrated quality 0.15
never orients the radar. Same wire format as LIS3MDL path,
so no Outride change/deploy needed.
## Buy (exact)
Adafruit LIS3MDL Triple-axis Magnetometer STEMMA QT, Product 4479
($12.50 listed Dec 16) — or any genuine LIS3MDL breakout, 3.3V.
Avoid "HMC5883L" listings (discontinued, usually QMC clones).
## Wire (4 wires, existing I2C bus)
VIN->ESP32-S3 3V3, GND->GND, SCL->GPIO7, SDA->GPIO8.
Address 0x1C (BMI160 is 0x69 — no clash). INT/DO unconnected.
Mount: chip X=ball right, Y=ball front, as far as possible
from LiPo, LoRa module/antenna feed, steel screws; no motors in
ball. Keep >2cm from battery/LoRa if shell allows, twisted I2C pair.
## Firmware
tools/fetch_compass/fetch_compass.h: begin(), tilt-compensated
heading with BMI160 accel, hard/soft-iron cal constants in NVS.
Emit in FUSED JSON: heading_mag_deg, mag_field_ut, compass_quality,
plus lat/lon/fix when GPS fixed. Outride (trusted bench path; unauthenticated LoRa heading is display-only until link auth) computes WMM2025
declination from GPS+date -> TRUE heading, auto-rotates radar,
accel no longer invalidates. If ball computes true itself, send
heading_true_deg + declination_deg instead.
## Calibrate
Outdoors/away from steel: slow figure-8 + full rotations all axes
~60s, min/max -> hard/soft iron, verify against phone true compass
at N/E/S/W within ~5deg, then throw test: heading must settle to
landed facing with no dial tap.
