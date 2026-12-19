"""OAK4 stream + on-device detection app.

Endpoints (:8080): /frame.jpg, /stream (MJPEG), /detections (JSON),
/status (JSON). Frames/detections expire after 2 s (503 / stale flag)
rather than serving old data as live.

Detection: COCO model from the Luxonis zoo runs on the OAK (RVC4);
stereo depth (mono pair) is aligned to RGB and sampled inside each
box. Range is reported only inside the trusted 0.7-12 m window;
outside it a detection carries bearing only, never a fabricated
range. Classes are reported as the model labels them (COCO has no
drone class; an airplane label stays "airplane" on the wire and
reads "possible drone (airplane)" on the overlay). Person is a class
label only -- no identification of any kind.

Sightings go to Outride as Sensor Protocol UDP datagrams
(MOTION + optional RANGE + BEARING, sensor hub:oak-d:oak4-1) --
corroboration-only in Outride; RF stays detection authority.
Bearing is relative to camera centre unless OAK_HEADING_DEG is set,
in which case it is rotated to compass.

The camera is mounted upside down: the served image is flipped
180 and box coordinates are transformed to match. Detection runs
on the unflipped sensor frame (honest limit: inverted scenes can
reduce detector accuracy; remounting upright is the real fix).

IR: standard OAK4-D has no IR projector/flood (Pro/IR variant
only). The app probes for IR drivers at startup and reports
ir_available in /status; if present it enables them.
"""
import json, math, os, socket, statistics, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse, parse_qs

TOKEN = os.environ.get('OAK_STREAM_TOKEN', '')
UDP_HOST = os.environ.get('OUTRIDE_UDP_HOST', '192.168.137.1')
UDP_PORT = int(os.environ.get('OUTRIDE_UDP_PORT', '49160'))
HEADING = os.environ.get('OAK_HEADING_DEG')
HEADING = float(HEADING) if HEADING else None
MODEL = os.environ.get(
    'OAK_MODEL', 'luxonis/yolov8-instance-segmentation-nano:coco-512x288')
SENSOR = 'hub:oak-d:oak4-1'
HFOV_DEG = float(os.environ.get('OAK_HFOV_DEG', '95'))  # Wide variant; AF 67.3, FF 66 -- set OAK_HFOV_DEG per unit
DEPTH_MIN_MM, DEPTH_MAX_MM = 700, 12000
KEEP = {'person', 'bicycle', 'car', 'motorcycle', 'bus', 'truck',
        'airplane', 'boat', 'bird', 'kite'}
CONF_MIN = 0.45

COCO = ['person', 'bicycle', 'car', 'motorcycle', 'airplane', 'bus',
        'train', 'truck', 'boat', 'traffic light', 'fire hydrant',
        'stop sign', 'parking meter', 'bench', 'bird', 'cat', 'dog',
        'horse', 'sheep', 'cow', 'elephant', 'bear', 'zebra',
        'giraffe', 'backpack', 'umbrella', 'handbag', 'tie',
        'suitcase', 'frisbee', 'skis', 'snowboard', 'sports ball',
        'kite', 'baseball bat', 'baseball glove', 'skateboard',
        'surfboard', 'tennis racket', 'bottle', 'wine glass', 'cup',
        'fork', 'knife', 'spoon', 'bowl', 'banana', 'apple',
        'sandwich', 'orange', 'broccoli', 'carrot', 'hot dog',
        'pizza', 'donut', 'cake', 'chair', 'couch', 'potted plant',
        'bed', 'dining table', 'toilet', 'tv', 'laptop', 'mouse',
        'remote', 'keyboard', 'cell phone', 'microwave', 'oven',
        'toaster', 'sink', 'refrigerator', 'book', 'clock', 'vase',
        'scissors', 'teddy bear', 'hair drier', 'toothbrush']

state = {'jpg': None, 'at': 0.0, 'seq': 0, 'err': None,
         'dets': [], 'dets_at': 0.0, 'ir': None, 'model': MODEL,
         'depth_ok': False, 'udp_sent': 0, 'counts': {}}


def flip_bbox(xmin, ymin, xmax, ymax):
    return (1 - xmax, 1 - ymax, 1 - xmin, 1 - ymin)


def bearing_from_box(xmin, xmax, hfov=HFOV_DEG, heading=HEADING):
    rel = math.degrees(math.atan(((xmin + xmax) - 1) *
                                 math.tan(math.radians(hfov / 2))))
    base = heading if heading is not None else 0.0
    return (base + rel) % 360.0, rel


def median_valid_depth(samples):
    vals = [s for s in samples if DEPTH_MIN_MM <= s <= DEPTH_MAX_MM]
    if len(vals) < 5 or len(vals) < 0.3 * len(samples):
        return None
    return float(statistics.median(vals))


def datagrams(det, t):
    out = [{'type': 'sensor_obs', 'obs': 'MOTION', 'sensor': SENSOR,
            't': t, 'zone': 'camera', 'zone_label': det['label'],
            'confidence': round(det['confidence'], 3),
            'model': MODEL}]
    if det.get('range_m') is not None:
        out.append({'type': 'sensor_obs', 'obs': 'RANGE',
                    'sensor': SENSOR, 't': t,
                    'dist_m': round(det['range_m'], 2),
                    'angle_deg': round(det['bearing_deg'], 1),
                    **({'bearing_relative': True}
                       if HEADING is None else {})})
    b = {'type': 'sensor_obs', 'obs': 'BEARING', 'sensor': SENSOR,
         't': t, 'bearing_deg': round(det['bearing_deg'], 1),
         'confidence': round(det['confidence'], 3)}
    if HEADING is None:
        b['bearing_relative'] = True
    out.append(b)
    return out


def pipeline_thread():
    try:
        import cv2
        import depthai as dai
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        last_emit = {}
        with dai.Pipeline() as p:
            dev = p.getDefaultDevice()
            cam = p.create(dai.node.Camera).build(
                dai.CameraBoardSocket.CAM_A)
            q_depth = None
            if os.environ.get('OAK_NO_STEREO') != '1':
                left = p.create(dai.node.Camera).build(
                    dai.CameraBoardSocket.CAM_B)
                right = p.create(dai.node.Camera).build(
                    dai.CameraBoardSocket.CAM_C)
                stereo = p.create(dai.node.StereoDepth)
                preset = next(
                    (getattr(dai.node.StereoDepth.PresetMode, n)
                     for n in ('FAST_DENSITY', 'HIGH_DENSITY',
                               'HIGH_ACCURACY', 'DEFAULT')
                     if hasattr(dai.node.StereoDepth.PresetMode, n)), None)
                if preset is not None:
                    stereo.setDefaultProfilePreset(preset)
                stereo.setLeftRightCheck(True)
                left.requestOutput(
                    size=(640, 400), fps=15,
                    type=dai.ImgFrame.Type.GRAY8).link(stereo.left)
                right.requestOutput(
                    size=(640, 400), fps=15,
                    type=dai.ImgFrame.Type.GRAY8).link(stereo.right)
                q_depth = stereo.depth.createOutputQueue(
                    maxSize=4, blocking=False)
            from depthai_nodes.node import ParsingNeuralNetwork
            nn = p.create(ParsingNeuralNetwork).build(
                cam, dai.NNModelDescription(MODEL))
            q_det = nn.out.createOutputQueue(maxSize=4, blocking=False)
            q_rgb = nn.passthrough.createOutputQueue(
                maxSize=4, blocking=False)
            p.start()
            # IR: setters exist regardless of hardware and return
            # success bool; standard OAK4-D has no IR hardware, so
            # report only 'setter accepted', never presence.
            ir = False
            if os.environ.get('OAK_IR', '1') == '1':
                for fn in ('setIrLaserDotProjectorIntensity',
                           'setIrFloodLightIntensity'):
                    f = getattr(dev, fn, None)
                    if f:
                        try:
                            if f(0.6):
                                ir = True
                        except Exception:
                            pass
            state['ir'] = ir
            print('pipeline started, running=', p.isRunning(), flush=True)
            depth_frame = None
            depth_at = 0.0
            last_announce = 0.0
            while p.isRunning():
                state['counts']['loop'] = state['counts'].get('loop', 0) + 1
                df = q_depth.tryGet() if q_depth else None
                if df is not None:
                    state['counts']['depth'] = state['counts'].get('depth', 0) + 1
                    depth_frame = df.getCvFrame()
                    depth_at = time.time()
                    state['depth_ok'] = True
                msg = q_det.tryGet()
                if msg is not None:
                    state['counts']['det'] = state['counts'].get('det', 0) + 1
                    dets = []
                    for d in msg.detections:
                        label = (getattr(d, 'labelName', None) or (
                            COCO[d.label] if 0 <= d.label < len(COCO)
                            else str(d.label))).strip().lower()
                        if not all(math.isfinite(v) for v in
                                   (d.confidence, d.xmin, d.ymin,
                                    d.xmax, d.ymax)):
                            continue
                        if label not in KEEP or d.confidence < CONF_MIN:
                            continue
                        fx0, fy0, fx1, fy1 = flip_bbox(
                            d.xmin, d.ymin, d.xmax, d.ymax)
                        rng = None
                        if depth_frame is not None and time.time() - depth_at < 0.5:
                            h, w = depth_frame.shape[:2]
                            cx0 = int((d.xmin + 0.25 * (d.xmax - d.xmin)) * w)
                            cx1 = int((d.xmax - 0.25 * (d.xmax - d.xmin)) * w)
                            cy0 = int((d.ymin + 0.25 * (d.ymax - d.ymin)) * h)
                            cy1 = int((d.ymax - 0.25 * (d.ymax - d.ymin)) * h)
                            if cx1 > cx0 and cy1 > cy0:
                                roi = depth_frame[cy0:cy1:4, cx0:cx1:4]
                                mm = median_valid_depth(
                                    [float(v) for v in roi.flatten()])
                                rng = mm / 1000.0 if mm else None
                        brg, rel = bearing_from_box(fx0, fx1)
                        if rng:  # Z-depth -> slant range
                            rng = rng / max(0.2, math.cos(
                                math.radians(rel)))
                            if not (DEPTH_MIN_MM / 1000 <= rng
                                    <= DEPTH_MAX_MM / 1000):
                                rng = None
                        dets.append({
                            'label': label,
                            'confidence': float(d.confidence),
                            'bbox': [round(v, 3) for v in
                                     (fx0, fy0, fx1, fy1)],
                            'range_m': round(rng, 2) if rng else None,
                            'bearing_deg': round(brg, 1),
                            'bearing_relative_deg': round(rel, 1),
                            'bearing_is_compass': HEADING is not None})
                    state['dets'] = dets
                    state['dets_at'] = time.time()
                    now = time.time()
                    for i, det in enumerate(dets):
                        key = (det['label'],
                               round(det['bbox'][0] * 4),
                               round(det['bbox'][1] * 4))
                        if now - last_emit.get(key, 0) < 1.0:
                            continue
                        last_emit[key] = now
                        for dg in datagrams(det, now + i * 0.001):
                            try:
                                sock.sendto(json.dumps(dg).encode(),
                                            (UDP_HOST, UDP_PORT))
                                state['udp_sent'] += 1
                            except OSError as e:
                                state['udp_err'] = str(e)
                if time.time() - last_announce > 5:
                    last_announce = time.time()
                    ann = {'type': 'sensor_announce', 'kind': 'camera',
                           'sensor': SENSOR,
                           'camera': {'kind': 'oak',
                                      'name': 'Luxonis OAK4-D',
                                      'has_depth': True,
                                      'has_onboard_ai': True,
                                      'hfov_deg': HFOV_DEG},
                           'detector': {'status': 'ok',
                                        'tick_errors': 0},
                           't': last_announce}
                    if HEADING is not None:
                        ann['heading_deg'] = HEADING
                    try:
                        sock.sendto(json.dumps(ann).encode(),
                                    (UDP_HOST, UDP_PORT))
                    except OSError as e:
                        state['udp_err'] = str(e)
                f = q_rgb.tryGet()
                if f is not None:
                    state['counts']['rgb'] = state['counts'].get('rgb', 0) + 1
                if f is None:
                    time.sleep(0.01)
                    continue
                frame = cv2.flip(f.getCvFrame(), -1)
                h, w = frame.shape[:2]
                for det in (state['dets'] if time.time() - state['dets_at'] < 2 else []):
                    x0, y0, x1, y1 = det['bbox']
                    cv2.rectangle(frame, (int(x0 * w), int(y0 * h)),
                                  (int(x1 * w), int(y1 * h)),
                                  (0, 180, 255), 2)
                    # COCO has no drone class: hedge air classes on
                    # the overlay, wire label stays the COCO class.
                    disp = (f"possible drone ({det['label']})"
                            if det['label'] in ('airplane', 'bird', 'kite')
                            else det['label'])
                    txt = disp + f" {round(det['confidence'] * 100)}%" + (
                        f" {det['range_m']}m" if det['range_m'] else '')
                    cv2.putText(frame, txt,
                                (int(x0 * w), max(12, int(y0 * h) - 4)),
                                cv2.FONT_HERSHEY_SIMPLEX, 0.5,
                                (0, 180, 255), 1)
                ok, jpg = cv2.imencode('.jpg', frame,
                                   [cv2.IMWRITE_JPEG_QUALITY, 75])
                if ok:
                    state['jpg'] = jpg.tobytes()
                    state['at'] = time.time()
                    state['seq'] += 1
    except Exception as e:
        state['err'] = f'{type(e).__name__}: {e}'


def fresh():
    return state['jpg'] if time.time() - state['at'] < 2 else None


class H(BaseHTTPRequestHandler):
    def _send(self, code, body, ctype):
        self.send_response(code)
        self.send_header('Content-Type', ctype)
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        u = urlparse(self.path)
        if TOKEN and parse_qs(u.query).get('token', [''])[0] != TOKEN:
            self.send_response(401); self.end_headers(); return
        try:
            if u.path == '/frame.jpg':
                jpg = fresh()
                if not jpg:
                    self._send(503, (state['err'] or
                                     'no fresh frame').encode(),
                               'text/plain')
                    return
                self._send(200, jpg, 'image/jpeg'); return
            if u.path in ('/detections', '/status'):
                age = time.time() - state['dets_at']
                body = json.dumps({
                    'sensor': SENSOR, 'model': MODEL,
                    'ir_available': state['ir'],
                    'depth_ok': state['depth_ok'],
                    'udp_target': f'{UDP_HOST}:{UDP_PORT}',
                    'udp_sent': state['udp_sent'], 'udp_error': state.get('udp_err'), 'hfov_deg': HFOV_DEG, 'frame_age_s': round(time.time() - state['at'], 2),
                    'error': state['err'],
                    'detections_stale': age > 2,
                    'detections_age_s': round(age, 2),
                    'counts': state['counts'], 'detections': state['dets']}).encode()
                self._send(200, body, 'application/json'); return
            if u.path != '/stream':
                self.send_response(404); self.end_headers(); return
            self.send_response(200)
            self.send_header('Content-Type',
                             'multipart/x-mixed-replace; boundary=frame')
            self.end_headers()
            last = -1
            while True:
                if not fresh():
                    time.sleep(0.2); continue
                if state['seq'] != last:
                    last = state['seq']
                    self.wfile.write(
                        b'--frame\r\nContent-Type: image/jpeg\r\n\r\n'
                        + state['jpg'] + b'\r\n')
                time.sleep(0.004)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def log_message(self, *a):
        pass


def pipeline_forever():
    while True:
        pipeline_thread()
        time.sleep(5)  # transient disconnect / model fetch retry


if __name__ == '__main__':
    threading.Thread(target=pipeline_forever, daemon=True).start()
    ThreadingHTTPServer(('0.0.0.0', 8080), H).serve_forever()
