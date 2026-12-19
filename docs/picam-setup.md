# PiCam setup (Raspberry Pi camera -> Outride universal tile)

Outride auto-discovers the Pi on the LAN (mDNS + subnet probe of
RTSP 8554 / MJPEG 8080). Nothing to type in the app. Pick ONE
Pi-side option. RTSP (Option A) is preferred: lower latency,
hardware H.264.

## Option A — RTSP via MediaMTX (recommended)

On the Pi (Bookworm, camera enabled: `sudo raspi-config` ->
Interface Options -> Camera, then reboot):

```bash
# 1. Install MediaMTX (arm64 Pi 4/5; use armv7 build on Pi 3/Zero 2)
cd /tmp
wget https://github.com/bluenviron/mediamtx/releases/download/v1.11.3/mediamtx_v1.11.3_linux_arm64.tar.gz
tar xzf mediamtx_v1.11.3_linux_arm64.tar.gz
sudo mv mediamtx /usr/local/bin/

# 2. Config: publish path "cam" from the Pi camera (rpicam source)
sudo tee /etc/mediamtx.yml >/dev/null <<'YAML'
paths:
  cam:
    source: rpiCamera
    rpiCameraWidth: 1280
    rpiCameraHeight: 720
    rpiCameraFPS: 30
YAML

# 3. Run it (foreground test first)
mediamtx /etc/mediamtx.yml
# Stream is now rtsp://<pi-ip>:8554/cam — Outride finds it automatically.
```

Make it permanent (systemd):

```bash
sudo tee /etc/systemd/system/mediamtx.service >/dev/null <<'UNIT'
[Unit]
Description=MediaMTX PiCam RTSP
After=network-online.target
[Service]
ExecStart=/usr/local/bin/mediamtx /etc/mediamtx.yml
Restart=always
User=pi
[Install]
WantedBy=multi-user.target
UNIT
sudo systemctl enable --now mediamtx
```

Alternative without MediaMTX's rpiCamera source (any Pi):
`rpicam-vid -t 0 --width 1280 --height 720 --framerate 30 --codec h264 --inline -o - | ffmpeg -i - -c copy -f rtsp rtsp://localhost:8554/cam`
with a plain MediaMTX `paths: {cam: {}}` config.

Optional mDNS advertisement (helps discovery; subnet probe
works without it): `sudo apt install -y avahi-daemon` — the Pi
then answers as `<hostname>.local`.

## Option B — MJPEG on 8080 (simplest, higher bandwidth)

```bash
sudo apt install -y python3-picamera2
cat > ~/picam_mjpeg.py <<'PY'
from picamera2 import Picamera2
from picamera2.encoders import MJPEGEncoder
from picamera2.outputs import FileOutput
import io, socketserver
from http import server

class StreamingOutput(io.BufferedIOBase):
    def __init__(self):
        self.frame = None
        self.condition = __import__('threading').Condition()
    def write(self, buf):
        with self.condition:
            self.frame = buf
            self.condition.notify_all()

output = StreamingOutput()
class Handler(server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path != '/stream':
            self.send_error(404); return
        self.send_response(200)
        self.send_header('Content-Type', 'multipart/x-mixed-replace; boundary=FRAME')
        self.end_headers()
        while True:
            with output.condition:
                output.condition.wait()
                frame = output.frame
            self.wfile.write(b'--FRAME\r\nContent-Type: image/jpeg\r\n'
                             b'Content-Length: %d\r\n\r\n' % len(frame) + frame + b'\r\n')
    def log_message(self, *a): pass

picam2 = Picamera2()
picam2.configure(picam2.create_video_configuration(main={'size': (1280, 720)}))
picam2.start_recording(MJPEGEncoder(), FileOutput(output))
socketserver.ThreadingTCPServer(('', 8080), Handler).serve_forever()
PY
python3 ~/picam_mjpeg.py
# Stream is now http://<pi-ip>:8080/stream — Outride finds it automatically.
```

## Verify from another machine

```bash
ffprobe rtsp://<pi-ip>:8554/cam        # Option A
curl -I http://<pi-ip>:8080/stream     # Option B (200, multipart)
```

Notes: same LAN/subnet as the Outride machine; no password on
the stream (Outride does not do RTSP auth — keep it LAN-only);
fps on the tile is measured, so 30 here is a target, not a claim.
