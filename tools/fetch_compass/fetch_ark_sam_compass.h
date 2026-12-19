// Fetch compass via ARK SAM GPS Mini Rev1.0 magnetometer:
// ST IIS2MDC, I2C 0x1E, WHO_AM_I 0x40 at reg 0x4F.
// Wiring (verified Dec 16, power OFF while wiring):
//   ARK 5V -> ESP32-S3 5V/VBUS (NOT 3V3: board regulates down)
//   ARK GND -> GND (common ground)
//   MAG SDA -> GPIO1, MAG SCL -> GPIO2 (Wire1, 2nd bus;
//     GPIO7/8 stay BMI160-only)
//   4.7k pull-ups GPIO1->3V3 and GPIO2->3V3 (NEVER to 5V:
//     IIS2MDC Vdd_IO max 3.6V operating, abs max 4.8V)
//   GPS TX -> GPIO41 (S3 RX), GPS RX -> GPIO42 (S3 TX), 9600
//   PPS / RESETn unconnected. Board arrow -> ball front.
// Register map verified against ST IIS2MDC datasheet
// (DocID030986): WHO_AM_I 0x4F=0x40, CFG_REG_A 0x60
// (COMP_TEMP_EN b7 must be 1, LP b4, ODR[3:2] 10=50Hz,
// MD[1:0] 00=continuous), CFG_REG_B 0x61 (OFF_CANC b1,
// LPF b0), CFG_REG_C 0x62 (BDU b4, BLE b3=0 little-endian,
// I2C_DIS b5 must stay 0), STATUS 0x67 (Zyxda b3),
// OUTX_L..OUTZ_H 0x68..0x6D, sensitivity 1.5 mgauss/LSB
// = 0.15 uT/LSB, range +-49.152 gauss typ.
// Sources: ST datasheet via manuals.plus mirror
// (manuals.plus/m/0e09a086...), PX4 iis2mdc driver
// (same init: COMP_TEMP_EN|ODR, OFF_CANC, BDU, 1.5mG/LSB).
// AXIS ASSUMPTION (bench-verify!): mapped frame is
// x=right, y=front (arrow), z=up, and raw IIS2MDC axes are
// ASSUMED to already read in that frame when the board is
// flat arrow-front. ARK silkscreen/package orientation was
// NOT hardware-verified. Bench check: rotate clockwise
// (viewed from above) flat: heading must INCREASE ~90deg
// per quarter turn. If it decreases, set mirrorX=true
// (bench key 'f'). If N reads ~180 off, 'n' yaw fixes it.
// If tilt at a diagonal heading breaks it, axis perm/sign
// in mapRaw() is wrong for this board - fix there, one place.
// Frame accel: x=right, y=front, z=up; az~+1g flat (BMI160).
#pragma once
#include <Wire.h>
#include <math.h>
struct FetchArkSamCompass {
  TwoWire *bus = &Wire1; // dedicated MAG bus, GPIO1/2
  bool ok = false, calibrated = false, mirrorX = false;
  float hard[3] = {0, 0, 0}, soft[3] = {1, 1, 1}; // uT, mapped
  float mountingYawDeg = 0; // ball front vs board arrow
  static constexpr uint8_t ADDR = 0x1E;
  bool rd(uint8_t reg, uint8_t *buf, int n) {
    bus->beginTransmission(ADDR); bus->write(n > 1 ? (reg | 0x80) : reg); // MSB=auto-inc (datasheet 6.1.1)
    if (bus->endTransmission(false)) return false;
    if (bus->requestFrom(ADDR, n) != n) return false;
    for (int i = 0; i < n; i++) buf[i] = bus->read();
    return true;
  }
  bool wr(uint8_t reg, uint8_t v) {
    bus->beginTransmission(ADDR); bus->write(reg); bus->write(v);
    return bus->endTransmission() == 0;
  }
  bool begin() {
    ok = false; bus->begin(1, 2); // Wire1 SDA=GPIO1 SCL=GPIO2
    uint8_t id;
    if (!rd(0x4F, &id, 1) || id != 0x40) return false; // WHO_AM_I
    ok = wr(0x62, 0x10) &&  // CFG_REG_C BDU, BLE=0, I2C_DIS=0
         wr(0x61, 0x03) &&  // CFG_REG_B OFF_CANC + LPF
         wr(0x60, 0x88);    // CFG_REG_A COMP_TEMP_EN, HR, 50Hz, cont
    return ok;
  }
  void mapRaw(const float raw[3], float mapped[3]) const {
    mapped[0] = mirrorX ? -raw[0] : raw[0]; // right (assumed)
    mapped[1] = raw[1];                     // front/arrow (assumed)
    mapped[2] = raw[2];                     // up (assumed)
  }
  bool readMagUt(float m[3]) { // mapped frame, calibrated, uT
    uint8_t st;
    if (!rd(0x67, &st, 1) || !(st & 0x08)) return false; // Zyxda
    uint8_t b[6];
    if (!rd(0x68, b, 6)) return false; // OUTX_L..OUTZ_H (rd sets auto-inc)
    float raw[3];
    for (int i = 0; i < 3; i++) {
      int16_t v = (int16_t)(b[2 * i] | (b[2 * i + 1] << 8));
      raw[i] = v * 0.15f; // 1.5 mgauss/LSB -> uT
    }
    float mapped[3]; mapRaw(raw, mapped);
    for (int i = 0; i < 3; i++) m[i] = (mapped[i] - hard[i]) * soft[i];
    return true;
  }
  // Tilt-compensated magnetic heading of ball front, degrees.
  // Same projection as Sense HAT / LIS3MDL headers (BMI160
  // accel pattern: caller supplies accel in g, x=right
  // y=front z=up, az~+1g flat).
  static bool tiltHeading(const float a[3], const float m[3],
                          float &magDeg, float &fieldUt) {
    float an = sqrtf(a[0]*a[0] + a[1]*a[1] + a[2]*a[2]);
    if (an < 0.85f || an > 1.15f) return false; // throw/roll
    fieldUt = sqrtf(m[0]*m[0] + m[1]*m[1] + m[2]*m[2]);
    if (fieldUt < 15 || fieldUt > 75) return false; // steel/magnet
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
  bool heading(const float a[3], float &magDeg, float &fieldUt,
               float &quality) {
    quality = 0; if (!ok) return false;
    float m[3];
    if (!readMagUt(m)) return false;
    if (!tiltHeading(a, m, magDeg, fieldUt)) return false;
    magDeg = fmodf(magDeg + fmodf(mountingYawDeg, 360.0f) + 720.0f, 360.0f);
    quality = calibrated ? 0.9f : 0.15f; // <0.2: no orient uncal
    if (fieldUt < 25 || fieldUt > 65) quality *= 0.6f;
    float upness = a[2] / sqrtf(a[0]*a[0]+a[1]*a[1]+a[2]*a[2]);
    if (upness < 0.87f) quality *= 0.6f; // >30deg tilt: noisier
    return true;
  }
};
// Emit in FUSED JSON: heading_mag_deg, mag_field_ut,
// compass_quality, fix/sats/lat/lon (lat/lon null unless fix).
// Outride WMM2025 -> TRUE (Fayetteville declination ~-9.2deg,
// magnetic heading reads ~+9.2 facing true north; do NOT
// zero that out in firmware).
// Cal: rotate all orientations away from steel ~60 s, min/max
// per mapped axis, hard=(max+min)/2, soft=avgRange/range, NVS.
