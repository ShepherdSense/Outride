// Fetch compass via Raspberry Pi Sense HAT LSM9DS1, wired direct
// to ESP32-S3 (no Pi needed). Sense HAT header (physical pins):
//   pin 1  3V3 -> S3 3V3      pin 3  SDA -> S3 GPIO1
//   pin 5  SCL -> S3 GPIO2    pin 6  GND -> S3 GND (common gnd)
// Second I2C bus (Wire1) on GPIO1/2, Jeremy's pick Dec 16:
// GPIO7/8 stay BMI160-only. GPIO1/2 = no strapping/PSRAM/JTAG/
// GPS reservation in Fetch. NEVER use GPIO35/36/37 (octal PSRAM
// on N16R8), GPIO0/45 (strapping), GPIO41/42 (Fetch GPS).
// DO NOT connect pins 2/4 (5V): sensors are 3.3V parts; 5V is
// only for the LED matrix rail. Leave ID EEPROM pins 27/28 alone.
// I2C: mag 0x1C (WHO_AM_I_M 0x3D), accel/gyro 0x6A (WHO 0x68);
// also on bus: ATtiny LED/joystick 0x46, LPS25H 0x5C, HTS221
// 0x5F. HAT main bus has no strong pullups of its own (Pi
// provides 1.8k); S3 internal pullups are weak (~45k) and this
// bus has no BMI160 breakout on it -- 4.7k pullups from SDA
// (GPIO1) and SCL (GPIO2) to 3V3 are REQUIRED.
// Frame: accel x=right, y=front (mmWave), z=up; az~+1g flat.
// LSM9DS1 mag axes are swapped/negated vs accel (SparkFun
// convention): mapped m = (-my_raw, -mx_raw, mz_raw). Verify on
// bench at N/E/S/W; set mountingYawDeg for HAT-vs-ball rotation.
#pragma once
#include <Wire.h>
#include <math.h>
struct FetchSenseHatCompass {
  TwoWire *bus = &Wire1; // dedicated HAT bus, GPIO1/2
  bool ok = false, calibrated = false;
  float hard[3] = {0, 0, 0}, soft[3] = {1, 1, 1}; // uT, mapped frame
  float mountingYawDeg = 0; // ball front vs HAT accel +Y
  bool rd(uint8_t addr, uint8_t reg, uint8_t *buf, int n) {
    bus->beginTransmission(addr); bus->write(reg);
    if (bus->endTransmission(false)) return false;
    if (bus->requestFrom(addr, n) != n) return false;
    for (int i = 0; i < n; i++) buf[i] = bus->read();
    return true;
  }
  bool wr(uint8_t addr, uint8_t reg, uint8_t v) {
    bus->beginTransmission(addr); bus->write(reg); bus->write(v);
    return bus->endTransmission() == 0;
  }
  bool begin() {
    ok = false; bus->begin(1, 2); // Wire1 SDA=GPIO1 SCL=GPIO2
    uint8_t id;
    if (!rd(0x1C, 0x0F, &id, 1) || id != 0x3D) return false;
    if (!rd(0x6A, 0x0F, &id, 1) || id != 0x68) return false;
    ok = wr(0x1C, 0x20, 0xFC) &&  // CTRL1_M TEMP_COMP ultra-high 80Hz
         wr(0x1C, 0x21, 0x00) &&  // CTRL2_M +-4 gauss
         wr(0x1C, 0x22, 0x00) &&  // CTRL3_M continuous
         wr(0x1C, 0x23, 0x0C) &&  // CTRL4_M Z ultra-high
         wr(0x1C, 0x24, 0x40) &&  // CTRL5_M BDU
         wr(0x6A, 0x20, 0x60) &&  // CTRL6_XL 119 Hz +-2g
         wr(0x6A, 0x21, 0x00) &&  // CTRL7_XL defaults
         wr(0x6A, 0x22, 0x44);    // CTRL8 BDU+IF_ADD_INC
    return ok;
  }
  bool readAccelG(float a[3]) {
    uint8_t b[6];
    if (!rd(0x6A, 0x28 | 0x80, b, 6)) return false;
    for (int i = 0; i < 3; i++) {
      int16_t v = b[2 * i] | (b[2 * i + 1] << 8);
      a[i] = v * 0.061f / 1000.0f; // mg/LSB -> g
    }
    return true;
  }
  bool readMagUt(float m[3]) { // mapped to accel frame, calibrated
    uint8_t st;
    if (!rd(0x1C, 0x27, &st, 1) || !(st & 0x08)) return false;
    uint8_t b[6];
    if (!rd(0x1C, 0x28 | 0x80, b, 6)) return false;
    float raw[3];
    for (int i = 0; i < 3; i++) {
      int16_t v = b[2 * i] | (b[2 * i + 1] << 8);
      raw[i] = v / 68.42f; // +-4G: 6842 LSB/gauss -> uT
    }
    float mapped[3] = {-raw[1], -raw[0], raw[2]};
    for (int i = 0; i < 3; i++) m[i] = (mapped[i] - hard[i]) * soft[i];
    return true;
  }
  // Tilt-compensated magnetic heading of ball front, degrees.
  static bool tiltHeading(const float a[3], const float m[3],
                          float &magDeg, float &fieldUt) {
    float an = sqrtf(a[0]*a[0] + a[1]*a[1] + a[2]*a[2]);
    if (an < 0.85f || an > 1.15f) return false; // throw/roll
    fieldUt = sqrtf(m[0]*m[0] + m[1]*m[1] + m[2]*m[2]);
    if (fieldUt < 15 || fieldUt > 75) return false;
    float u[3] = {a[0]/an, a[1]/an, a[2]/an}; // up
    float mu = m[0]*u[0] + m[1]*u[1] + m[2]*u[2];
    float mh[3]; for (int i = 0; i < 3; i++) mh[i] = m[i] - mu*u[i];
    float fh[3] = {-u[1]*u[0], 1-u[1]*u[1], -u[1]*u[2]}; // front horiz
    float rh[3] = {1-u[0]*u[0], -u[0]*u[1], -u[0]*u[2]}; // right horiz
    float fl = sqrtf(fh[0]*fh[0] + fh[1]*fh[1] + fh[2]*fh[2]);
    float rl = sqrtf(rh[0]*rh[0] + rh[1]*rh[1] + rh[2]*rh[2]);
    if (fl < 0.2f || rl < 0.2f) return false; // front/right near vertical
    // Orthonormal basis: fh/rh projections are NOT perpendicular
    // under diagonal tilt (dot=-ux*uy); using both skewed heading
    // ~8deg at 30deg diagonal tilt. fhat x up = true right-horiz.
    float fhat[3] = {fh[0]/fl, fh[1]/fl, fh[2]/fl};
    float rhat[3] = {fhat[1]*u[2]-fhat[2]*u[1],
                     fhat[2]*u[0]-fhat[0]*u[2],
                     fhat[0]*u[1]-fhat[1]*u[0]};
    float nf = mh[0]*fhat[0] + mh[1]*fhat[1] + mh[2]*fhat[2];
    float nr = mh[0]*rhat[0] + mh[1]*rhat[1] + mh[2]*rhat[2];
    if (sqrtf(nf*nf + nr*nr) < 5.0f) return false; // horiz field too weak
    magDeg = fmodf(atan2f(-nr, nf) * 180.0f / (float)M_PI + 360.0f, 360.0f);
    if (magDeg >= 359.95f) magDeg = 0; // never print 360.0
    return true;
  }
  bool heading(float &magDeg, float &fieldUt, float &quality) {
    quality = 0; if (!ok) return false;
    float a[3], m[3];
    if (!readAccelG(a) || !readMagUt(m)) return false;
    if (!tiltHeading(a, m, magDeg, fieldUt)) return false;
    magDeg = fmodf(magDeg + mountingYawDeg + 360.0f, 360.0f);
    quality = calibrated ? 0.9f : 0.15f; // <0.2: no orient uncal
    if (fieldUt < 25 || fieldUt > 65) quality *= 0.6f;
    return true;
  }
};
// Emit in FUSED JSON: heading_mag_deg, mag_field_ut,
// compass_quality (+ lat/lon/fix). Outride WMM2025 -> TRUE.
// Cal: rotate all orientations away from steel ~60 s, min/max
// per mapped axis, hard=(max+min)/2, soft=avgRange/range, NVS.
