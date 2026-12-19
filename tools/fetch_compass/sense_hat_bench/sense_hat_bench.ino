// Bench test: Sense HAT wired direct to ESP32-S3 (see header).
// LEDs UP (az~+1g), mark which HAT edge is ball front.
// Serial 115200: scan, then FUSED JSON (bridge-forwardable).
// 'c' = 60 s cal (rotate all orientations, away from steel),
// then 'n' with front at TRUE north (phone compass): applies
// mounting yaw in RAM so heading reads +9.2 (magnetic) there.
// Declination const below is Fayetteville; edit if elsewhere.
#include "../fetch_sense_hat_compass.h"
FetchSenseHatCompass compass;
const float DECLINATION_DEG = -9.2f; // Fayetteville NC
// Purple LED matrix, LOW brightness: HAT 5V LED rail (pins 2/4) is
// NOT connected, matrix back-powers from 3V3. R3/B5 of 31 keeps
// regulator load + magnetometer disturbance minimal. Calibrate
// with LEDs in this state. ATtiny 0x46 framebuffer: 192 bytes,
// 64 pixels x R,G,B 5-bit (0-31).
void purpleLeds() {
  Wire1.setBufferSize(256);
  Wire1.beginTransmission(0x46);
  for (int i = 0; i < 64; i++) { Wire1.write(3); Wire1.write(0); Wire1.write(5); }
  Serial.println(Wire1.endTransmission() == 0 ? "LEDs purple (low)" : "LED ATtiny 0x46 no ACK");
}
void setup() {
  Serial.begin(115200); delay(500);
  Wire1.begin(1, 2); // SDA=GPIO1 SCL=GPIO2 (GPIO7/8 = BMI160 bus, untouched)
  pinMode(1, INPUT_PULLUP); pinMode(2, INPUT_PULLUP); // weak internal, diagnostic only; 4.7k external still required
  Serial.println("Wire1 scan GPIO1/2 (expect 1c 46 5c 5f 6a, 39=V2 colour; no 69, BMI160 is on GPIO7/8):");
  for (uint8_t a = 1; a < 127; a++) {
    Wire1.beginTransmission(a);
    if (Wire1.endTransmission() == 0) Serial.printf(" 0x%02X", a);
  }
  Serial.println();
  purpleLeds();
  Serial.println(compass.begin() ? "LSM9DS1 OK" : "LSM9DS1 NOT FOUND - check 3V3/GND, HAT pin3 SDA->GPIO1, pin5 SCL->GPIO2, 4.7k pullups to 3V3");
}
void calibrate() {
  float mn[3] = {1e9,1e9,1e9}, mx[3] = {-1e9,-1e9,-1e9};
  compass.hard[0]=compass.hard[1]=compass.hard[2]=0;
  compass.soft[0]=compass.soft[1]=compass.soft[2]=1;
  Serial.println("CAL: rotate slowly all orientations 60s...");
  int samples = 0;
  for (int i = 0; i < 1200; i++) {
    float m[3]; if (compass.readMagUt(m)) { samples++;
      for (int k = 0; k < 3; k++) { mn[k]=min(mn[k],m[k]); mx[k]=max(mx[k],m[k]); } }
    delay(50);
  }
  for (int k = 0; k < 3; k++)
    if (samples < 100 || mx[k]-mn[k] < 40 || mx[k]-mn[k] > 160) {
      Serial.printf("CAL FAILED samples=%d range%d=%.1f - rotate fully, away from steel\n",
                    samples, k, mx[k]-mn[k]);
      compass.calibrated = false; return; }
  float range[3], avg = 0;
  for (int k = 0; k < 3; k++) { range[k]=mx[k]-mn[k]; avg+=range[k]/3;
    compass.hard[k]=(mx[k]+mn[k])/2; }
  for (int k = 0; k < 3; k++) compass.soft[k]=avg/range[k];
  compass.calibrated = true;
  Serial.printf("hard={%.2f,%.2f,%.2f} soft={%.3f,%.3f,%.3f}\n",
    compass.hard[0],compass.hard[1],compass.hard[2],
    compass.soft[0],compass.soft[1],compass.soft[2]);
}
void loop() {
  if (Serial.available()) {
    char c = Serial.read();
    if (c == 'c') calibrate();
    if (c == 'n') { float sum=0; int n=0;
      for (int i=0;i<40;i++){ float d,f,q;
        if (compass.heading(d,f,q)) { float e=fmodf(d+180,360)-180; sum+=e; n++; }
        delay(50); }
      if (n>10) { float avg=sum/n; // facing TRUE north: want -DECLINATION
        compass.mountingYawDeg = fmodf(compass.mountingYawDeg - DECLINATION_DEG - avg + 360, 360);
        Serial.printf("yaw applied in RAM: mountingYawDeg=%.1f (paste into firmware; cal hard/soft above too)\n",
                      compass.mountingYawDeg); }
      else Serial.println("n FAILED: no stable heading (calibrate first)"); }
  }
  float d, f, q;
  if (compass.heading(d, f, q))
    Serial.printf("{\"event\":\"FUSED\",\"heading_mag_deg\":%.1f,\"declination_deg\":%.1f,\"mag_field_ut\":%.1f,\"compass_quality\":%.2f}\n",
                  d, DECLINATION_DEG, f, q);
  else { float a[3]; compass.readAccelG(a);
    Serial.printf("no heading (gate) accel=%.2f,%.2f,%.2f g (flat LEDs-up az~+1)\n",a[0],a[1],a[2]); }
  delay(250);
}
