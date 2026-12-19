// Bench test: ARK SAM GPS Mini Rev1.0 -> ESP32-S3 (see header
// ../fetch_ark_sam_compass.h for wiring). Arrow = ball front.
// Serial 115200: Wire1 scan (expect 1e), then FUSED JSON
// (bridge-forwardable, same shape as Sense HAT bench +
// fix/sats/lat/lon; lat/lon null unless GPS fix).
// Keys: 'c' 60s cal (rotate all orientations, away from
// steel; refuses bad cal), 'n' front at TRUE north (phone
// compass) applies mounting yaw in RAM, 'f' flip mirrorX
// if heading DECREASES on a clockwise flat turn.
// Accel: BMI160 on Wire GPIO8/7 @0x69 if present (tilt
// comp); else flat assumption a=(0,0,1), quality capped
// 0.15 (below orient threshold) and a warning printed - keep board flat then.
// GPS: SAM-M10Q NMEA 9600, RX=GPIO41 TX=GPIO42, GGA+RMC.
#include "../fetch_ark_sam_compass.h"
FetchArkSamCompass compass;
const float DECLINATION_DEG = -9.2f; // Fayetteville NC
HardwareSerial Gps(1);
bool bmiOk = false;
struct GpsState {
  bool fix = false; int sats = 0;
  double lat = 0, lon = 0; char date[11] = "";
  uint32_t lastFixMs = 0, lastSeenMs = 0; bool seen = false;
} gps;

bool bmiRd(uint8_t reg, uint8_t *b, int n) {
  Wire.beginTransmission(0x69); Wire.write(reg);
  if (Wire.endTransmission(false)) return false;
  if (Wire.requestFrom(0x69, n) != n) return false;
  for (int i = 0; i < n; i++) b[i] = Wire.read();
  return true;
}
bool bmiWr(uint8_t reg, uint8_t v) {
  Wire.beginTransmission(0x69); Wire.write(reg); Wire.write(v);
  return Wire.endTransmission() == 0;
}
// BMI160: CHIP_ID 0x00=0xD1, CMD 0x7E=0x11 accel normal,
// ACC_RANGE 0x41=0x03 (+-2g, 16384 LSB/g), data 0x12..0x17.
bool bmiAccelG(float a[3]);
bool bmiBegin() {
  Wire.begin(8, 7); // SDA=GPIO8 SCL=GPIO7 (existing Fetch bus)
  uint8_t id;
  if (!bmiRd(0x00, &id, 1) || id != 0xD1) return false;
  if (!bmiWr(0x41, 0x03) || !bmiWr(0x7E, 0x11)) return false;
  delay(10);
  float a[3]; // verify live accel, not just ACKs
  if (!bmiAccelG(a)) return false;
  float n = sqrtf(a[0]*a[0]+a[1]*a[1]+a[2]*a[2]);
  return n > 0.7f && n < 1.3f;
}
bool bmiAccelG(float a[3]) {
  uint8_t b[6];
  if (!bmiRd(0x12, b, 6)) return false;
  for (int i = 0; i < 3; i++) {
    int16_t v = (int16_t)(b[2 * i] | (b[2 * i + 1] << 8));
    a[i] = v / 16384.0f;
  }
  return true;
}

// --- NMEA (checksum-checked GGA/RMC, no library) ---
double nmeaCoord(const char *s, char hemi) {
  if (!s || !*s) return 0;
  double v = atof(s);
  int deg = (int)(v / 100);
  double out = deg + (v - deg * 100) / 60.0;
  return (hemi == 'S' || hemi == 'W') ? -out : out;
}
void parseNmea(char *line) {
  char *star = strchr(line, '*');
  if (!star || strlen(star) < 3) return;
  uint8_t cs = 0;
  for (char *p = line + 1; p < star; p++) cs ^= (uint8_t)*p;
  if (cs != (uint8_t)strtol(star + 1, nullptr, 16)) return;
  *star = 0;
  char *f[20]; int n = 0;
  f[n++] = line;
  for (char *p = line; *p && n < 20; p++)
    if (*p == ',') { *p = 0; f[n++] = p + 1; }
  if (n < 10) return;
  bool gga = strstr(f[0], "GGA") != nullptr;
  bool rmc = strstr(f[0], "RMC") != nullptr;
  if (!gga && !rmc) return;
  gps.seen = true; gps.lastSeenMs = millis();
  if (gga) { // time,lat,N,lon,E,quality,sats,...
    int q = atoi(f[6]);
    gps.sats = atoi(f[7]);
    if (q > 0 && *f[2] && *f[4]) {
      gps.lat = nmeaCoord(f[2], f[3][0]);
      gps.lon = nmeaCoord(f[4], f[5][0]);
      gps.fix = true; gps.lastFixMs = millis();
    } else gps.fix = false;
  } else { // time,status,lat,N,lon,E,...,date at f[9]
    if (f[2][0] == 'A' && *f[3] && *f[5]) {
      gps.lat = nmeaCoord(f[3], f[4][0]);
      gps.lon = nmeaCoord(f[5], f[6][0]);
      gps.fix = true; gps.lastFixMs = millis();
    } else if (f[2][0] == 'V') gps.fix = false;
    if (n > 9 && strlen(f[9]) == 6)
      snprintf(gps.date, sizeof(gps.date), "20%c%c-%c%c-%c%c",
               f[9][4], f[9][5], f[9][2], f[9][3], f[9][0], f[9][1]);
  }
  if (gps.lat == 0 && gps.lon == 0) gps.fix = false; // null island
}
void pumpGps() {
  static char buf[128]; static int len = 0;
  while (Gps.available()) {
    char c = Gps.read();
    if (c == '$') len = 0;
    if (len < (int)sizeof(buf) - 1) buf[len++] = c;
    if (c == '\n') { buf[len] = 0; if (buf[0] == '$') parseNmea(buf); len = 0; }
  }
  if (gps.fix && millis() - gps.lastFixMs > 5000) gps.fix = false; // stale
  if (gps.seen && millis() - gps.lastSeenMs > 5000) { gps.sats = 0; gps.date[0] = 0; }
}

void setup() {
  Serial.begin(115200); delay(500);
  Wire1.begin(1, 2); // MAG SDA=GPIO1 SCL=GPIO2
  pinMode(1, INPUT_PULLUP); pinMode(2, INPUT_PULLUP); // weak, diagnostic only; 4.7k external to 3V3 still required
  Serial.println("Wire1 scan GPIO1/2 (expect 1e = IIS2MDC mag; no 69, BMI160 is on GPIO7/8):");
  for (uint8_t a = 1; a < 127; a++) {
    Wire1.beginTransmission(a);
    if (Wire1.endTransmission() == 0) Serial.printf(" 0x%02X", a);
  }
  Serial.println();
  Serial.println(compass.begin()
    ? "IIS2MDC OK (WHO_AM_I 0x40)"
    : "IIS2MDC NOT FOUND - check ARK 5V->5V/VBUS (not 3V3), GND, SDA->GPIO1, SCL->GPIO2, 4.7k pullups to 3V3");
  bmiOk = bmiBegin();
  Serial.println(bmiOk ? "BMI160 OK (tilt comp live)"
                       : "BMI160 not found on GPIO7/8 - FLAT assumption, keep board flat, quality capped");
  Gps.setRxBufferSize(1024);
  Gps.begin(9600, SERIAL_8N1, 41, 42); // RX=GPIO41 (GPS TX), TX=GPIO42 (GPS RX)
  Serial.println("GPS NMEA 9600 on GPIO41/42; keys c=cal n=true-north-yaw f=flip-mirror");
}
void calibrate() {
  if (!compass.ok) { Serial.println("CAL refused: mag not found"); return; }
  float prevHard[3], prevSoft[3]; bool prevCal = compass.calibrated;
  for (int k=0;k<3;k++){prevHard[k]=compass.hard[k];prevSoft[k]=compass.soft[k];}
  float mn[3] = {1e9,1e9,1e9}, mx[3] = {-1e9,-1e9,-1e9};
  compass.hard[0]=compass.hard[1]=compass.hard[2]=0;
  compass.soft[0]=compass.soft[1]=compass.soft[2]=1;
  Serial.println("CAL: rotate slowly all orientations 60s, away from steel...");
  int samples = 0;
  for (int i = 0; i < 1200; i++) {
    pumpGps();
    float m[3]; if (compass.readMagUt(m)) { samples++;
      for (int k = 0; k < 3; k++) { mn[k]=min(mn[k],m[k]); mx[k]=max(mx[k],m[k]); } }
    delay(50);
  }
  for (int k = 0; k < 3; k++)
    if (samples < 100 || mx[k]-mn[k] < 40 || mx[k]-mn[k] > 160) {
      Serial.printf("CAL FAILED samples=%d range%d=%.1f uT - rotate fully, away from steel; cal NOT applied\n",
                    samples, k, mx[k]-mn[k]);
      for (int j=0;j<3;j++){compass.hard[j]=prevHard[j];compass.soft[j]=prevSoft[j];}
      compass.calibrated = prevCal; return; }
  float rmin=1e9, rmax=0;
  for (int k = 0; k < 3; k++) { rmin=min(rmin,mx[k]-mn[k]); rmax=max(rmax,mx[k]-mn[k]); }
  if (rmax / rmin > 1.6f) { // incomplete rotation / outlier axis
    Serial.printf("CAL FAILED range ratio %.2f - rotate fully all axes; previous cal kept\n", rmax/rmin);
    for (int j=0;j<3;j++){compass.hard[j]=prevHard[j];compass.soft[j]=prevSoft[j];}
    compass.calibrated = prevCal; return; }
  float range[3], avg = 0;
  for (int k = 0; k < 3; k++) { range[k]=mx[k]-mn[k]; avg+=range[k]/3;
    compass.hard[k]=(mx[k]+mn[k])/2; }
  for (int k = 0; k < 3; k++) compass.soft[k]=avg/range[k];
  compass.calibrated = true;
  Serial.printf("CAL OK hard={%.2f,%.2f,%.2f} soft={%.3f,%.3f,%.3f} mirrorX=%d (paste into firmware/NVS)\n",
    compass.hard[0],compass.hard[1],compass.hard[2],
    compass.soft[0],compass.soft[1],compass.soft[2], (int)compass.mirrorX);
}
bool currentAccel(float a[3]) {
  if (bmiOk && bmiAccelG(a)) return true;
  a[0] = 0; a[1] = 0; a[2] = 1; return false;
}
void loop() {
  pumpGps();
  if (Serial.available()) {
    char c = Serial.read();
    if (c == 'c') calibrate();
    if (c == 'f') { compass.mirrorX = !compass.mirrorX;
      compass.calibrated = false;
      Serial.printf("mirrorX=%d - RECALIBRATE with 'c' before trusting heading\n", (int)compass.mirrorX); }
    if (c == 'n') {
      float a0[3];
      if (!compass.ok || !compass.calibrated || !currentAccel(a0)) {
        Serial.println("n REFUSED: need mag OK + calibrated + real BMI160 accel (not flat assumption)");
      } else {
        double sx=0, sy=0; int n=0; // circular mean: wrap-safe
        for (int i=0;i<40;i++){ pumpGps(); float a[3],d,f,q; currentAccel(a);
          if (compass.heading(a,d,f,q)) { double r=d*M_PI/180.0; sx+=cos(r); sy+=sin(r); n++; }
          delay(50); }
        double R = n ? sqrt(sx*sx+sy*sy)/n : 0; // 1=perfectly stable
        if (n>10 && R>0.995) { float avg=atan2(sy,sx)*180.0/M_PI;
          compass.mountingYawDeg = fmodf(compass.mountingYawDeg - DECLINATION_DEG - avg + 720, 360);
          Serial.printf("yaw applied in RAM: mountingYawDeg=%.1f spreadR=%.4f (paste into firmware)\n",
                        compass.mountingYawDeg, R); }
        else Serial.printf("n FAILED: n=%d spreadR=%.4f - hold still, away from steel\n", n, R);
      } }
  }
  float a[3]; bool realAccel = currentAccel(a);
  float d, f, q;
  if (compass.heading(a, d, f, q)) {
    if (!realAccel && q > 0.15f) q = 0.15f; // flat assumption: below 0.2 orient threshold, never orients
    if (gps.fix)
      Serial.printf("{\"event\":\"FUSED\",\"heading_mag_deg\":%.1f,\"declination_deg\":%.1f,\"mag_field_ut\":%.1f,\"compass_quality\":%.2f,\"fix\":true,\"sats\":%d,\"lat\":%.6f,\"lon\":%.6f,\"date\":\"%s\"}\n",
                    d, DECLINATION_DEG, f, q, gps.sats, gps.lat, gps.lon, gps.date);
    else
      Serial.printf("{\"event\":\"FUSED\",\"heading_mag_deg\":%.1f,\"declination_deg\":%.1f,\"mag_field_ut\":%.1f,\"compass_quality\":%.2f,\"fix\":false,\"sats\":%d,\"lat\":null,\"lon\":null}\n",
                    d, DECLINATION_DEG, f, q, gps.sats);
  } else {
    Serial.printf("no heading (gate) accel=%.2f,%.2f,%.2f g gps=%s fix=%d sats=%d\n",
                  a[0],a[1],a[2], gps.seen?"seen":"none", (int)gps.fix, gps.sats);
  }
  delay(250);
}
