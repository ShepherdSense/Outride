// Fetch compass: LIS3MDL (I2C 0x1C, WHO_AM_I 0x3D) + BMI160 accel.
// NOT on current stack — add module. Wire VIN->3V3 GND->GND
// SCL->GPIO7 SDA->GPIO8 (BMI160 bus @0x69, no clash).
// Frame: x=right, y=front (mmWave), z=up. Accel at rest = +up
// specific force (verify sign on bench: az~+1g flat).
#pragma once
#include <Wire.h>
#include <math.h>
struct FetchCompass {
  bool ok=false, calibrated=false;
  float hard[3]={0,0,0}, soft[3]={1,1,1};
  bool begin(){ ok=false; Wire.begin(8,7);
    Wire.beginTransmission(0x1C); Wire.write(0x0F);
    if(Wire.endTransmission(false)) return false;
    Wire.requestFrom(0x1C,1); if(!Wire.available()||Wire.read()!=0x3D) return false;
    auto w=[&](uint8_t r,uint8_t v){Wire.beginTransmission(0x1C);Wire.write(r);Wire.write(v);return Wire.endTransmission()==0;};
    ok=w(0x20,0x7C)&&w(0x21,0x00)&&w(0x22,0x00)&&w(0x23,0x0C)&&w(0x24,0x40); // BDU
    return ok; }
  bool heading(float ax,float ay,float az,float &magDeg,float &fieldUt,float &quality){
    quality=0; if(!ok) return false;
    float an=sqrtf(ax*ax+ay*ay+az*az);
    if(an<0.85f||an>1.15f) return false; // throw/roll: no tilt comp
    Wire.beginTransmission(0x1C); Wire.write(0x27);
    if(Wire.endTransmission(false)) return false;
    Wire.requestFrom(0x1C,1); if(!Wire.available()||!(Wire.read()&0x08)) return false; // ZYXDA
    Wire.beginTransmission(0x1C); Wire.write(0x28|0x80);
    if(Wire.endTransmission(false)) return false;
    Wire.requestFrom(0x1C,6); if(Wire.available()<6) return false;
    float m[3]; for(int i=0;i<3;i++){int16_t v=Wire.read()|(Wire.read()<<8); m[i]=((v/6842.0f)*100.0f-hard[i])*soft[i];}
    fieldUt=sqrtf(m[0]*m[0]+m[1]*m[1]+m[2]*m[2]);
    if(fieldUt<15||fieldUt>75) return false;
    float u[3]={ax/an,ay/an,az/an}; // up
    float mu=m[0]*u[0]+m[1]*u[1]+m[2]*u[2];
    float mh[3]; for(int i=0;i<3;i++) mh[i]=m[i]-mu*u[i]; // horizontal field
    // Project front(0,1,0)/right(1,0,0) to horizontal, heading =
    // atan2(-north·right, north·front). Facing E: north is left.
    float fh[3]={-u[1]*u[0],1-u[1]*u[1],-u[1]*u[2]};
    float rh[3]={1-u[0]*u[0],-u[0]*u[1],-u[0]*u[2]};
    float fl=sqrtf(fh[0]*fh[0]+fh[1]*fh[1]+fh[2]*fh[2]);
    float rl=sqrtf(rh[0]*rh[0]+rh[1]*rh[1]+rh[2]*rh[2]);
    if(fl<0.2f||rl<0.2f) return false; // front/right near vertical
    float nf=(mh[0]*fh[0]+mh[1]*fh[1]+mh[2]*fh[2])/fl;
    float nr=(mh[0]*rh[0]+mh[1]*rh[1]+mh[2]*rh[2])/rl;
    if(fabsf(nf)<1e-3&&fabsf(nr)<1e-3) return false;
    magDeg=fmodf(atan2f(-nr,nf)*180.0f/M_PI+360.0f,360.0f);
    quality=calibrated?0.9f:0.15f; // <0.2: Outride won't orient uncal
    if(fieldUt<25||fieldUt>65) quality*=0.6f;
    return true; }
};
// Cal: rotate all orientations away from steel, min/max per axis,
// hard=(max+min)/2 soft=avgRange/range, store NVS, calibrated=true.
