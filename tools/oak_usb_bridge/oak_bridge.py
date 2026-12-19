#!/usr/bin/env python3
"""Outride Luxonis OAK-D Pro + DepthAI bridge — on-device vision as an Outride sensor.

A small host-side bridge (Python, runs on the Windows/Linux field PC next
to the camera, or on the camera itself on OAK 4 / Luxonis OS): the DepthAI
pipeline runs a detection model on the Myriad X VPU and returns spatial
detections — class + confidence + 3D position in millimetres. This bridge
translates each detection into Sensor Protocol JSON on UDP 49160, where the
Outride app ingests it through the existing GenericSensorDriver.

RECEIVE ONLY / DEFENSIVE ONLY. The camera watches; nothing here commands,
tasks, or steers anything. Every observation corroborates at track /
confidence level only — the RF tripwire stays the detection authority.
Video serves only on localhost MJPEG for the Outride tile (Dec 14).

Wire format (docs/sensor_protocol_spec.md §1b, docs/integrations/
hub_side_interface.md §"Luxonis OAK-D Pro"). Sensor id
``hub:oak-d:<instance>``. One detection yields up to three datagrams:

    {"type":"sensor_obs","obs":"MOTION","sensor":"hub:oak-d:field-1",
     "t":1796100000,"zone":"air","zone_label":"airplane","confidence":0.82}
    {"type":"sensor_obs","obs":"RANGE","sensor":"hub:oak-d:field-1",
     "t":1796100000,"dist_m":8.4,"angle_deg":12.3}
    {"type":"sensor_obs","obs":"BEARING","sensor":"hub:oak-d:field-1",
     "t":1796100000,"bearing_deg":12.3,"confidence":0.82}

* MOTION is always emitted (the RGB detection is valid even when depth
  is not). ``zone`` is the operator-configured watch zone (default
  ``"air"``); ``zone_label`` is the human class name.
* RANGE / BEARING need a valid 3D position. DepthAI spatial coordinates
  are millimetres in camera space: x right, y down, z forward. Range is
  the 3D distance; bearing is atan2(x, z) rotated by the camera's compass
  heading. When depth is out of range (stereo is near-field: 70 cm–12 m
  ideal on OAK-D Pro) the RANGE is omitted and the BEARING falls back to
  the box centre + horizontal FOV — a detection at airspace distance is
  still a bearing, never a fabricated range.
* lat/lon are NEVER emitted: a single camera cannot locate the target,
  and the hub doc forbids putting the hub box's own coordinates on a
  target observation (it would draw the target sitting on the hub).

Model note (honest scope): no stock DepthAI COCO model has a drone
class, so the bridge runs a second, dedicated drone detector
(YOLO11n ONNX, host-side, models/drone-yolo11n.onnx — see
models/README.md for provenance/license) alongside COCO. Only that
model may emit the ``drone`` label. COCO air classes (``airplane``,
``bird``, ``kite``) are displayed as "possible drone (<class>)" —
never silently renamed to drone on the wire.

DepthAI is imported lazily: everything except the live camera loop runs
on the standard library alone, so the unit tests and --simulate mode
need no camera, no SDK, and no third-party package.

Run
---
    python3 oak_bridge.py --simulate --instance bench-01
    python3 oak_bridge.py --archive yolov6-nano-drone.tar --instance field-1 \\
        --heading 0 --udp-host 127.0.0.1
    python3 oak_bridge.py --model yolov6-nano --instance field-1

Status endpoint: a tiny stdlib HTTP server on --status-port (default
49164) serves GET /status, /stream, /frame.jpg, /detections (localhost).
"""

from __future__ import annotations

import argparse
import json
import math
import socket
import sys
import threading
import time
from dataclasses import dataclass, field
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer as HTTPServer
from pathlib import Path

# ---------------------------------------------------------------------------
# Constants
# ---------------------------------------------------------------------------

DEFAULT_UDP_HOST = "127.0.0.1"
DEFAULT_UDP_PORT = 49160
DEFAULT_STATUS_PORT = 49164

# OAK-D Pro stereo depth, ideal range per the survey (lane 2, §D1).
# The node enforces these as the valid-depth window; detections outside
# it still emit MOTION (RGB is valid) but no RANGE.
DEFAULT_DEPTH_MIN_MM = 700
DEFAULT_DEPTH_MAX_MM = 12000

# DepthAI SpatialDetectionNetwork ROI scale: the depth ROI is the centre
# 50% of the detection box (Luxonis spatial-detection example).
DEFAULT_BBOX_SCALE_FACTOR = 0.5

# OAK-D Pro RGB horizontal field of view, degrees. Used only for the
# box-centre bearing fallback; measure the mounted camera if the fallback
# bearing must be better than ~a degree. (IMX378, 12 MP, full-res FOV
# is wider; the NN input crop narrows it — the configured value should
# match the pipeline's actual input FOV.)
DEFAULT_HFOV_DEG = 69.0

# COCO class names in YOLO order, 0-indexed (80 classes). Stock
# DepthAI zoo YOLO models (yolov6-nano etc.) report `label` as this
# index: 0=person, 2=car, 4=airplane, 14=bird, 15=cat, 16=dog.
# (COCO *category ids* 1..90 are a different numbering and made every
# person show as "class-0".) No drone class exists in COCO.
COCO_LABELS = dict(enumerate([
    "person", "bicycle", "car", "motorcycle", "airplane", "bus",
    "train", "truck", "boat", "traffic light", "fire hydrant",
    "stop sign", "parking meter", "bench", "bird", "cat", "dog",
    "horse", "sheep", "cow", "elephant", "bear", "zebra", "giraffe",
    "backpack", "umbrella", "handbag", "tie", "suitcase", "frisbee",
    "skis", "snowboard", "sports ball", "kite", "baseball bat",
    "baseball glove", "skateboard", "surfboard", "tennis racket",
    "bottle", "wine glass", "cup", "fork", "knife", "spoon", "bowl",
    "banana", "apple", "sandwich", "orange", "broccoli", "carrot",
    "hot dog", "pizza", "donut", "cake", "chair", "couch",
    "potted plant", "bed", "dining table", "toilet", "tv", "laptop",
    "mouse", "remote", "keyboard", "cell phone", "microwave",
    "oven", "toaster", "sink", "refrigerator", "book", "clock",
    "vase", "scissors", "teddy bear", "hair drier", "toothbrush",
]))

# Classes that plausibly fly. Only used to pick the default zone label
# wording in --simulate; the wire `zone` is always the configured zone.
FRAME = {"jpg": None, "at": 0.0, "dets": [], "dets_at": 0.0,
         "device": None, "ir": None, "error": None, "rotate_180": False}
AIR_LABELS = {"airplane", "bird", "kite", "quadcopter", "fixed-wing drone",
              "drone", "helicopter"}
# COCO classes that plausibly are a drone seen by a model with no
# drone class. Display-only hedge; wire label stays the COCO class.
POSSIBLE_DRONE_LABELS = {"airplane", "bird", "kite"}
DEFAULT_DRONE_MODEL = str(Path(__file__).resolve().parent /
                          "models" / "drone-yolo11n.onnx")
DEFAULT_DRONE_CONFIDENCE = 0.35


def display_label(label: str) -> str:
    """Tile/overlay wording: hedge COCO air classes, pass the rest."""
    label = sanitise_label(label)
    if label in POSSIBLE_DRONE_LABELS:
        return f"possible drone ({label})"
    return label


def overlay_text(det: dict) -> str:
    """Box caption: display label + confidence % + range when known."""
    text = display_label(det.get("label", "unknown"))
    conf = det.get("confidence")
    if isinstance(conf, (int, float)) and math.isfinite(conf):
        text += f" {round(conf * 100)}%"
    rng = det.get("range_m")
    if isinstance(rng, (int, float)) and math.isfinite(rng):
        text += f" {rng:.1f}m"
    return text


def _iou(a: dict, b: dict) -> float:
    iw = max(0.0, min(a["xmax"], b["xmax"]) - max(a["xmin"], b["xmin"]))
    ih = max(0.0, min(a["ymax"], b["ymax"]) - max(a["ymin"], b["ymin"]))
    inter = iw * ih
    union = ((a["xmax"] - a["xmin"]) * (a["ymax"] - a["ymin"]) +
             (b["xmax"] - b["xmin"]) * (b["ymax"] - b["ymin"]) - inter)
    return inter / union if union > 0 else 0.0


def nms_detections(dets: list[dict], iou_thresh: float = 0.45) -> list[dict]:
    """Greedy NMS, highest confidence first (pure, unit-tested)."""
    keep: list[dict] = []
    for det in sorted(dets, key=lambda d: -d["confidence"]):
        if all(_iou(det, k) < iou_thresh for k in keep):
            keep.append(det)
    return keep


def decode_yolo_output(rows, *, frame_w: int, frame_h: int,
                       imgsz: int = 640, conf_thresh: float = 0.35,
                       label: str = "drone") -> list[dict]:
    """Decode YOLO11 ONNX rows [cx, cy, w, h, conf] (letterboxed
    imgsz square, 114-grey pad) to normalised boxes. Pure/stdlib so
    tests need no onnxruntime; ``rows`` is any iterable of sequences."""
    scale = min(imgsz / frame_w, imgsz / frame_h)
    pad_x = (imgsz - frame_w * scale) / 2.0
    pad_y = (imgsz - frame_h * scale) / 2.0
    dets = []
    for row in rows:
        cx, cy, w, h, conf = (float(v) for v in row[:5])
        if not all(math.isfinite(v) for v in (cx, cy, w, h, conf)):
            continue
        if conf < conf_thresh or conf > 1.0 or w < 8 or h < 8:
            continue
        xmin = ((cx - w / 2) - pad_x) / scale / frame_w
        ymin = ((cy - h / 2) - pad_y) / scale / frame_h
        xmax = ((cx + w / 2) - pad_x) / scale / frame_w
        ymax = ((cy + h / 2) - pad_y) / scale / frame_h
        xmin, ymin = max(0.0, xmin), max(0.0, ymin)
        xmax, ymax = min(1.0, xmax), min(1.0, ymax)
        if xmax <= xmin or ymax <= ymin:
            continue
        # Reject frame-filling boxes: a real drone at tile distance is
        # never 60%+ of frame width; those are clutter false alarms.
        if (xmax - xmin) > 0.6 or (ymax - ymin) > 0.6:
            continue
        dets.append({"label": label, "confidence": conf,
                     "xmin": xmin, "ymin": ymin,
                     "xmax": xmax, "ymax": ymax, "range_m": None})
    return nms_detections(dets)


class DroneDetector:
    """Host-side YOLO11n drone detector (ONNX Runtime, worker thread).

    Runs beside the on-camera COCO model: latest frame in, drone
    detections out (TTL-checked by caller). Never blocks the camera
    loop; if onnxruntime/model is missing, ``error`` says so plainly
    and COCO-only operation continues.
    """

    def __init__(self, model_path: str, conf_thresh: float = 0.35):
        self.model_path = model_path
        self.conf_thresh = conf_thresh
        self.error: str | None = None
        self.dets: list[dict] = []
        self.dets_at = 0.0
        self.inferences = 0
        self.seq = 0
        self._thread = None
        self._last_submit = 0.0
        self._frame = None
        self._lock = threading.Lock()
        self._session = None
        if not model_path:
            self.error = "disabled"
            return
        try:
            import onnxruntime as ort  # noqa: PLC0415
            if not Path(model_path).exists():
                raise FileNotFoundError(f"drone model not found: {model_path}")
            opts = ort.SessionOptions()
            opts.intra_op_num_threads = 4
            self._session = ort.InferenceSession(
                model_path, sess_options=opts,
                providers=["CPUExecutionProvider"])
            inp = self._session.get_inputs()[0]
            out = self._session.get_outputs()[0]
            if list(inp.shape[1:]) != [3, 640, 640] or \
                    list(out.shape[1:]) != [5, 8400]:
                raise ValueError(
                    f"unexpected drone model shapes in={inp.shape} "
                    f"out={out.shape} (want [1,3,640,640]->[1,5,8400])")
            self._thread = threading.Thread(
                target=self._worker, daemon=True)
            self._thread.start()
        except Exception as exc:  # missing runtime/model: honest status
            self._session = None
            self.error = f"drone detector unavailable: {exc}"

    @property
    def available(self) -> bool:
        return (self._session is not None and self._thread is not None
                and self._thread.is_alive())

    @property
    def status_text(self) -> str:
        if self.error:
            return self.error
        if self.available:
            return f"loaded ({self.inferences} inferences)"
        return "drone detector unavailable: worker not running"

    def submit(self, frame) -> None:
        # Throttle + single-slot: never copy frames the worker will
        # only discard.
        now = time.time()
        if now - self._last_submit < 0.1:
            return
        with self._lock:
            if self._frame is not None:
                return
            self._frame = frame
            self._last_submit = now

    def latest(self, ttl_s: float = 1.5) -> list[dict]:
        if time.time() - self.dets_at > ttl_s:
            return []
        return list(self.dets)

    def _worker(self) -> None:
        try:
            import cv2  # noqa: PLC0415
            import numpy as np  # noqa: PLC0415
            name = self._session.get_inputs()[0].name
        except Exception as exc:
            self.error = f"drone detector unavailable: {exc}"
            return
        while True:
            with self._lock:
                frame, self._frame = self._frame, None
            if frame is None:
                time.sleep(0.02)
                continue
            try:
                h, w = frame.shape[:2]
                scale = min(640 / w, 640 / h)
                nw, nh = int(w * scale), int(h * scale)
                canvas = np.full((640, 640, 3), 114, dtype=np.uint8)
                canvas[(640 - nh) // 2:(640 - nh) // 2 + nh,
                       (640 - nw) // 2:(640 - nw) // 2 + nw] = \
                    cv2.resize(frame, (nw, nh))
                blob = cv2.cvtColor(canvas, cv2.COLOR_BGR2RGB)
                blob = blob.transpose(2, 0, 1)[None].astype(np.float32) / 255.0
                out = self._session.run(None, {name: blob})[0][0].T
                self.dets = decode_yolo_output(
                    out, frame_w=w, frame_h=h,
                    conf_thresh=self.conf_thresh)
                self.dets_at = time.time()
                self.inferences += 1
                self.seq += 1
                self.error = None
            except Exception as exc:
                self.error = f"drone detector error: {exc}"
                time.sleep(0.5)


# ---------------------------------------------------------------------------
# Pure helpers (stdlib only — covered by test_oak_bridge.py)
# ---------------------------------------------------------------------------

def sanitise_label(raw: str) -> str:
    """Lower-case, slug-safe label for `zone_label`; never empty."""
    cleaned = "".join(
        ch if (ch.isalnum() or ch in " -") else " " for ch in str(raw)
    ).strip().lower()
    cleaned = " ".join(cleaned.split())
    return cleaned[:48] if cleaned else "unknown"


def label_for_id(label_id: int, label_map: dict | None = None) -> str:
    """Resolve a model label id to a human name.

    ``label_map`` (operator-supplied, e.g. a custom drone model) wins;
    otherwise COCO; unknown ids pass through as ``class-<id>`` so a
    fine-tuned model's new class is never silently renamed.
    """
    if label_map:
        key = str(label_id)
        if key in label_map:
            return sanitise_label(label_map[key])
    if label_id in COCO_LABELS:
        return COCO_LABELS[label_id]
    return f"class-{label_id}"


def rotate_detection_180(det: "SpatialDetection") -> "SpatialDetection":
    """Re-express a detection for a camera mounted upside down.

    Box mirrors through frame centre; spatial x/y negate (sensor
    right/down are world left/up), z (forward/range) unchanged.
    """
    return SpatialDetection(
        label=det.label, confidence=det.confidence,
        xmin=1.0 - det.xmax, ymin=1.0 - det.ymax,
        xmax=1.0 - det.xmin, ymax=1.0 - det.ymin,
        x_mm=-det.x_mm if det.x_mm is not None else None,
        y_mm=-det.y_mm if det.y_mm is not None else None,
        z_mm=det.z_mm, track_id=det.track_id)


def bearing_from_spatial(x_mm: float, z_mm: float, heading_deg: float) -> float:
    """Compass bearing of a spatial point, degrees clockwise from north.

    DepthAI camera space: x right, y down, z forward (mm). The angle
    off the camera's forward axis is atan2(x, z); add the compass
    heading the camera faces and normalise to [0, 360).
    """
    return (math.degrees(math.atan2(x_mm, z_mm)) + heading_deg) % 360.0


def bearing_from_box(cx_norm: float, hfov_deg: float,
                     heading_deg: float) -> float:
    """Bearing from a normalised box centre x + horizontal FOV.

    Fallback when depth is invalid: the box centre's offset from the
    frame centre, scaled by the horizontal FOV. Linear in the offset —
    good to ~a degree for the narrow angles a distant target occupies.
    """
    return (heading_deg + (cx_norm - 0.5) * hfov_deg) % 360.0


def range_from_spatial(x_mm: float, y_mm: float, z_mm: float) -> float:
    """3D distance in metres from camera-space millimetres."""
    return math.sqrt(x_mm * x_mm + y_mm * y_mm + z_mm * z_mm) / 1000.0


def depth_is_valid(z_mm: float, depth_min_mm: float,
                   depth_max_mm: float) -> bool:
    """True when the stereo depth is inside the trusted window."""
    if not math.isfinite(z_mm):
        return False
    return depth_min_mm <= z_mm <= depth_max_mm


@dataclass
class SpatialDetection:
    """One DepthAI spatial detection, SDK-independent shape."""

    label: str
    confidence: float
    # Normalised box, 0..1.
    xmin: float
    ymin: float
    xmax: float
    ymax: float
    # Spatial coordinates in millimetres (camera space: x right, y down,
    # z forward). None when the node could not compute depth.
    x_mm: float | None = None
    y_mm: float | None = None
    z_mm: float | None = None
    track_id: int | None = None

    @property
    def cx_norm(self) -> float:
        return (self.xmin + self.xmax) / 2.0

    @property
    def has_depth(self) -> bool:
        return (
            self.x_mm is not None
            and self.y_mm is not None
            and self.z_mm is not None
            and all(math.isfinite(v) for v in (self.x_mm, self.y_mm, self.z_mm))
        )


def detection_to_datagrams(det: SpatialDetection, *, sensor_id: str,
                           zone: str, heading_deg: float | None, hfov_deg: float,
                           depth_min_mm: float, depth_max_mm: float,
                           timestamp: float | None = None) -> list[dict]:
    """Translate one detection into Sensor Protocol datagrams.

    Always returns the MOTION datagram. Adds RANGE + BEARING when depth
    is valid; adds a box-centre BEARING (no RANGE) when it is not.
    Raises ValueError on anything that would be a lie on the wire —
    the caller drops the detection and counts it, never sends it
    half-formed.
    """
    label = sanitise_label(det.label)
    conf = det.confidence
    if not math.isfinite(conf) or not 0.0 <= conf <= 1.0:
        raise ValueError(f"confidence out of range: {conf!r}")
    for name, value in (("xmin", det.xmin), ("ymin", det.ymin),
                        ("xmax", det.xmax), ("ymax", det.ymax)):
        if not math.isfinite(value) or not 0.0 <= value <= 1.0:
            raise ValueError(f"box {name} out of range: {value!r}")
    if det.xmax <= det.xmin or det.ymax <= det.ymin:
        raise ValueError("empty detection box")

    t = round(float(timestamp if timestamp is not None else time.time()), 3)
    base = {"type": "sensor_obs", "sensor": sensor_id, "t": t}
    datagrams = [{
        **base, "obs": "MOTION", "zone": zone,
        "zone_label": label, "confidence": round(conf, 4),
    }]

    bearing: float | None = None
    if det.has_depth and depth_is_valid(det.z_mm, depth_min_mm, depth_max_mm):  # type: ignore[arg-type]
        dist_m = range_from_spatial(det.x_mm, det.y_mm, det.z_mm)  # type: ignore[arg-type]
        if not math.isfinite(dist_m) or dist_m <= 0:
            raise ValueError(f"invalid range: {dist_m!r}")
        bearing = bearing_from_spatial(det.x_mm, det.z_mm, heading_deg or 0.0)  # type: ignore[arg-type]
        rng = {**base, "obs": "RANGE", "dist_m": round(dist_m, 3),
               "angle_deg": round(bearing, 2)}
        if heading_deg is None:
            rng["bearing_relative"] = True
        datagrams.append(rng)
    else:
        # No trustworthy depth: RGB detection only. Bearing from the box
        # centre is still honest geometry; range is omitted, never guessed.
        bearing = bearing_from_box(det.cx_norm, hfov_deg, heading_deg or 0.0)

    brg = {**base, "obs": "BEARING", "bearing_deg": round(bearing, 2),
           "confidence": round(conf, 4)}
    if heading_deg is None:
        brg["bearing_relative"] = True
    datagrams.append(brg)
    return datagrams


# ---------------------------------------------------------------------------
# UDP sender (stdlib only)
# ---------------------------------------------------------------------------

class UdpSender:
    """Validated Sensor Protocol sender with drop counting.

    A bad datagram is dropped and counted — never sent half-formed, never
    raising into the camera loop.
    """

    def __init__(self, host: str = DEFAULT_UDP_HOST,
                 port: int = DEFAULT_UDP_PORT,
                 sock: socket.socket | None = None):
        """``sock`` is a test seam: pass a fake socket to capture payloads
        without touching the network (some sandboxes block UDP)."""
        self.host = host
        self.port = port
        self.sock = sock if sock is not None else socket.socket(
            socket.AF_INET, socket.SOCK_DGRAM)
        self.sent = 0
        self.dropped = 0
        self.last_error: str | None = None

    def send_datagrams(self, datagrams: list[dict]) -> int:
        """Send already-built datagrams; returns the count sent."""
        sent = 0
        for datagram in datagrams:
            try:
                payload = json.dumps(datagram, separators=(",", ":")).encode()
                self.sock.sendto(payload, (self.host, self.port))
                sent += 1
            except (OSError, TypeError, ValueError) as exc:
                self.dropped += 1
                self.last_error = str(exc)
        self.sent += sent
        return sent

    def send_detection(self, det: SpatialDetection, **kwargs) -> int:
        """Build + validate + send one detection's datagrams."""
        try:
            datagrams = detection_to_datagrams(det, **kwargs)
        except ValueError as exc:
            self.dropped += 1
            self.last_error = str(exc)
            return 0
        return self.send_datagrams(datagrams)

    def close(self) -> None:
        try:
            self.sock.close()
        except OSError:
            pass


# ---------------------------------------------------------------------------
# DepthAI live path (lazy import — needs depthai>=3.0 + a camera)
# ---------------------------------------------------------------------------

def build_pipeline(*, archive_path: str | None, model_slug: str,
                   confidence: float, depth_min_mm: int,
                   depth_max_mm: int, fps: float = 20.0):
    """Build the DepthAI v3 spatial-detection pipeline.

    Mirrors the official Luxonis spatial-detection example
    (docs.luxonis.com, DepthAI v3, depthai 3.12.x):

        Camera (CAM_A) -> SpatialDetectionNetwork
        Depth (stereo, AUTO algorithm) -> SpatialDetectionNetwork

    There is deliberately NO XLinkOut node: in DepthAI v3 the host
    reads detections straight off the network node's output
    (``spatial.out.createOutputQueue(...)``) — ``Device.getOutputQueue``
    does not exist in v3 and an XLinkOut is legacy. Returns
    ``(pipeline, spatial)`` so the caller can create that queue.

    ``SpatialDetectionNetwork`` is the DetectionNetwork +
    SpatialLocationCalculator combination; ``spatialCoordinates`` are
    millimetres in camera space (x right, y down, z forward).

    Model source — exactly one of:
    * ``archive_path``: a local NN archive (.tar) from the Luxonis Hub
      / ModelConverter — the path for a custom-trained drone YOLO.
    * ``model_slug``: a Hub model id such as ``yolov6-nano``, resolved
      by DepthAI from the Model Zoo at pipeline start.

    NOTE (bench honesty): this constructor is the one part of the
    bridge that cannot run without a camera + depthai installed. It
    follows the official v3 example call-for-call, but the first live
    run on real hardware is still an unverified step — see README.md.
    Everything else in this file is stdlib and unit-tested.
    """
    import depthai as dai  # noqa: PLC0415  (hardware path only)

    pipeline = dai.Pipeline()

    cam_rgb = pipeline.create(dai.node.Camera)
    cam_rgb.build(dai.CameraBoardSocket.CAM_A, sensorFps=fps)

    depth = pipeline.create(dai.node.Depth)
    depth.build(dai.node.Depth.Algorithm.AUTO, fps, (640, 400))

    spatial = pipeline.create(dai.node.SpatialDetectionNetwork)
    spatial.input.setBlocking(False)
    spatial.setConfidenceThreshold(float(confidence))
    spatial.setBoundingBoxScaleFactor(DEFAULT_BBOX_SCALE_FACTOR)
    spatial.setDepthLowerThreshold(int(depth_min_mm))
    spatial.setDepthUpperThreshold(int(depth_max_mm))
    if archive_path:
        model: dai.NNModelDescription | dai.NNArchive = dai.NNArchive(
            archive_path)
    else:
        model = dai.NNModelDescription(model_slug)
    spatial.build(cam_rgb, depth, model)
    return pipeline, spatial, cam_rgb


def dai_detection_to_spatial(det, label_map: dict | None,
                             rotate_180: bool = False) -> SpatialDetection:
    """Convert one DepthAI SpatialImgDetection to the SDK-free shape."""
    coords = det.spatialCoordinates
    sp = SpatialDetection(
        label=label_for_id(int(det.label), label_map),
        confidence=float(det.confidence),
        xmin=float(det.xmin), ymin=float(det.ymin),
        xmax=float(det.xmax), ymax=float(det.ymax),
        x_mm=float(coords.x), y_mm=float(coords.y), z_mm=float(coords.z),
    )
    return rotate_detection_180(sp) if rotate_180 else sp


def run_live(args, sender: UdpSender, status: dict) -> int:
    """Run the DepthAI pipeline until Ctrl+C. Returns a process exit code."""
    import depthai as dai  # noqa: PLC0415  (hardware path only)

    label_map = _load_label_map(args.label_map)
    FRAME["rotate_180"] = bool(getattr(args, "rotate_180", False))
    sensor_id = f"hub:oak-d:{args.instance}"
    drone = DroneDetector(
        getattr(args, "drone_model", DEFAULT_DRONE_MODEL) or "",
        getattr(args, "drone_confidence", DEFAULT_DRONE_CONFIDENCE))
    status["drone_model"] = drone.model_path
    status["drone_detector"] = drone.status_text
    print(f"OAK bridge live: model={args.archive or args.model} "
          f"instance={args.instance} -> {args.udp_host}:{args.udp_port}",
          flush=True)
    last_emit = {}
    drone_emit_seq = -1
    drone_prev: list[dict] = []
    drone_streak = 0
    while True:  # auto-connect: wait/reconnect when USB OAK appears
        try:
            pipeline, spatial, cam_rgb = build_pipeline(
                archive_path=args.archive, model_slug=args.model,
                confidence=args.confidence,
                depth_min_mm=args.depth_min_mm,
                depth_max_mm=args.depth_max_mm, fps=args.fps)
            # Queues must exist before pipeline.start() in v3:
            # 'Cannot create queue after pipeline is built' otherwise.
            queue = spatial.out.createOutputQueue(
                maxSize=4, blocking=False)
            rgb_q = None
            for src in (getattr(spatial, "passthrough", None),):
                if src is not None:
                    try:
                        rgb_q = src.createOutputQueue(
                            maxSize=4, blocking=False)
                    except Exception:
                        rgb_q = None
            if rgb_q is None:
                try:
                    rgb_q = cam_rgb.requestOutput(
                        (854, 480)).createOutputQueue(
                            maxSize=4, blocking=False)
                except Exception as exc:
                    status["video_error"] = str(exc)
            # DepthAI v3: Device(pipeline) is v2 API and raises
            # incompatible-constructor on 3.12. Pipeline owns device.
            pipeline.start()
            try:
                device = pipeline.getDefaultDevice()
                FRAME["device"] = str(device.getDeviceId()) \
                    if hasattr(device, "getDeviceId") else "usb"
                FRAME["error"] = None
                status.pop("device_error", None)
                for fn in ("setIrLaserDotProjectorIntensity",
                           "setIrFloodLightIntensity"):
                    f = getattr(device, fn, None)
                    if f:
                        try:
                            if f(0.6):
                                FRAME["ir"] = True
                        except Exception:
                            pass
                try:
                    import cv2  # noqa: PLC0415
                except ImportError:
                    cv2 = None
                    status["video_error"] = "opencv not installed"
                last_frame = time.time()
                while True:
                    if time.time() - last_frame > 5:
                        raise RuntimeError('no frames 5s: reconnect')
                    got = False
                    if rgb_q is not None:
                        f = rgb_q.tryGet()
                        if f is not None and cv2 is not None:
                            got = True
                            frame = f.getCvFrame()
                            if FRAME["rotate_180"]:
                                # Operator toggled: camera upside down: rotate
                                # 180 so tile/boxes/labels read upright.
                                frame = frame[::-1, ::-1].copy()
                            if drone.available:
                                drone.submit(frame.copy())
                            live_dets = FRAME["dets"] if \
                                time.time() - FRAME["dets_at"] < 0.5 else []
                            for d in live_dets:
                                h, w = frame.shape[:2]
                                cv2.rectangle(
                                    frame,
                                    (int(d["xmin"] * w), int(d["ymin"] * h)),
                                    (int(d["xmax"] * w), int(d["ymax"] * h)),
                                    (0, 191, 255), 2)
                                cv2.putText(
                                    frame, overlay_text(d),
                                    (int(d["xmin"] * w),
                                     max(12, int(d["ymin"] * h) - 4)),
                                    cv2.FONT_HERSHEY_SIMPLEX, 0.5,
                                    (0, 191, 255), 1)
                            ok, enc = cv2.imencode(
                                ".jpg", frame,
                                [cv2.IMWRITE_JPEG_QUALITY, 75])
                            if ok:
                                FRAME["jpg"] = enc.tobytes()
                                FRAME["at"] = time.time()
                                last_frame = FRAME["at"]
                                status["frames"] = \
                                    status.get("frames", 0) + 1
                    msg = queue.tryGet()
                    if msg is not None:
                        got = True
                        dets = []
                        drone_dets = drone.latest(ttl_s=1.0)
                        for det in msg.detections:
                            status["detections"] += 1
                            try:
                                sp = dai_detection_to_spatial(
                                    det, label_map, FRAME["rotate_180"])
                            except (ValueError, TypeError,
                                    AttributeError) as exc:
                                sender.dropped += 1
                                sender.last_error = \
                                    f"bad detection: {exc}"
                                continue
                            if sp.label in POSSIBLE_DRONE_LABELS and any(
                                    _iou({"xmin": sp.xmin, "ymin": sp.ymin,
                                          "xmax": sp.xmax, "ymax": sp.ymax},
                                         dd) > 0.3
                                    for dd in drone_dets):
                                continue  # same object: drone label wins
                            dets.append({
                                "label": sp.label,
                                "confidence": sp.confidence,
                                "xmin": sp.xmin, "ymin": sp.ymin,
                                "xmax": sp.xmax, "ymax": sp.ymax,
                                "range_m": (round(
                                    range_from_spatial(
                                        sp.x_mm, sp.y_mm, sp.z_mm), 2)
                                    if sp.has_depth and depth_is_valid(
                                        sp.z_mm, args.depth_min_mm,
                                        args.depth_max_mm) else None)})
                            key = (sp.label, round(sp.xmin * 4),
                                   round(sp.ymin * 4))
                            if time.time() - last_emit.get(key, 0) >= 0.5:
                                last_emit[key] = time.time()
                                sender.send_detection(
                                sp, sensor_id=sensor_id,
                                    zone=args.zone,
                                    heading_deg=args.heading,
                                    hfov_deg=args.hfov,
                                    depth_min_mm=args.depth_min_mm,
                                    depth_max_mm=args.depth_max_mm)
                            status["last_label"] = sp.label
                        if drone.seq != drone_emit_seq:
                            # New inference: persistence streak for UDP
                            # (overlay is immediate, wire needs 2 in a row
                            # overlapping — one-frame clutter never emits).
                            drone_streak = drone_streak + 1 if (
                                drone_dets and drone_prev and any(
                                    _iou(dd, pp) > 0.2
                                    for dd in drone_dets
                                    for pp in drone_prev)) else \
                                (1 if drone_dets else 0)
                            drone_prev = drone_dets
                            emit_drone = drone_streak >= 2
                            drone_emit_seq = drone.seq
                        else:
                            emit_drone = False
                        for dd in drone_dets:
                            dets.append(dd)
                            key = ("drone", round(dd["xmin"] * 4),
                                   round(dd["ymin"] * 4))
                            if emit_drone and \
                                    time.time() - last_emit.get(key, 0) >= 0.5:
                                last_emit[key] = time.time()
                                sender.send_detection(
                                    SpatialDetection(
                                        label="drone",
                                        confidence=dd["confidence"],
                                        xmin=dd["xmin"], ymin=dd["ymin"],
                                        xmax=dd["xmax"], ymax=dd["ymax"]),
                                    sensor_id=sensor_id, zone=args.zone,
                                    heading_deg=args.heading,
                                    hfov_deg=args.hfov,
                                    depth_min_mm=args.depth_min_mm,
                                    depth_max_mm=args.depth_max_mm)
                            status["last_label"] = "drone"
                        status["drone_detector"] = drone.status_text
                        FRAME["dets"] = dets
                        FRAME["dets_at"] = time.time()
                    if not got:
                        time.sleep(0.01)
            finally:
                try:
                    pipeline.stop()
                except Exception:
                    pass
        except KeyboardInterrupt:
            raise
        except Exception as exc:  # unplugged / not yet plugged
            FRAME["device"] = None
            FRAME["jpg"] = None
            FRAME["dets"] = []
            FRAME["error"] = str(exc)
            status["device_error"] = str(exc)
            time.sleep(3)
    return 0


# ---------------------------------------------------------------------------
# Simulate mode (no camera, no SDK — benches the app side)
# ---------------------------------------------------------------------------

def simulate_detections() -> list[SpatialDetection]:
    """A fixed, deterministic detection set for --simulate.

    1. A distant aircraft at ~120 m: RGB detection only — depth is out
       of the stereo window, so the bridge must emit MOTION + BEARING
       and NO RANGE. (This is the honest airspace case.)
    2. A person at 5 m with valid stereo depth: MOTION + RANGE + BEARING.
    3. A bird crossing left-to-right at ~40 m, no depth: MOTION + BEARING.
    """
    return [
        SpatialDetection(label="airplane", confidence=0.82,
                         xmin=0.48, ymin=0.30, xmax=0.56, ymax=0.36,
                         x_mm=9000.0, y_mm=-1500.0, z_mm=120000.0),
        SpatialDetection(label="person", confidence=0.93,
                         xmin=0.30, ymin=0.40, xmax=0.38, ymax=0.85,
                         x_mm=-850.0, y_mm=200.0, z_mm=5000.0),
        SpatialDetection(label="bird", confidence=0.61,
                         xmin=0.10, ymin=0.45, xmax=0.14, ymax=0.49,
                         x_mm=-6000.0, y_mm=-800.0, z_mm=40000.0),
    ]


def run_simulate(args, sender: UdpSender, status: dict) -> int:
    """Emit the synthetic set once (or loop with --loop)."""
    sensor_id = f"hub:oak-d:{args.instance}"
    print(f"OAK bridge --simulate: instance={args.instance} "
          f"-> {args.udp_host}:{args.udp_port}", flush=True)
    while True:
        for det in simulate_detections():
            status["detections"] += 1
            sender.send_detection(
                det, sensor_id=sensor_id, zone=args.zone,
                heading_deg=args.heading, hfov_deg=args.hfov,
                depth_min_mm=args.depth_min_mm,
                depth_max_mm=args.depth_max_mm,
            )
            status["last_label"] = det.label
        print(f"sent={sender.sent} dropped={sender.dropped}", flush=True)
        if sender.dropped:
            # E.g. a sandbox that blocks UDP: the datagrams were built
            # and validated (see the unit tests); the network refused
            # them. Say so instead of failing silently.
            print(f"  last send error: {sender.last_error}", flush=True)
        if not args.loop:
            return 0
        time.sleep(args.loop_seconds)


# ---------------------------------------------------------------------------
# Config / status / CLI
# ---------------------------------------------------------------------------

def _load_label_map(path: str | None) -> dict | None:
    if not path:
        return None
    data = json.loads(Path(path).read_text(encoding="utf-8"))
    if not isinstance(data, dict):
        raise ValueError("label map must be a JSON object {\"<id>\": \"<name>\"}")
    return {str(k): str(v) for k, v in data.items()}


def _load_config(path: str | None) -> dict:
    if not path:
        return {}
    data = json.loads(Path(path).read_text(encoding="utf-8"))
    if not isinstance(data, dict):
        raise ValueError("config must be a JSON object")
    return data


class _StatusHandler(BaseHTTPRequestHandler):
    status: dict = {}

    def do_GET(self):  # noqa: N802 - stdlib handler naming
        if self.path == "/rotate" or self.path.startswith("/rotate?"):
            # Per-camera operator toggle (mounting, not a bug):
            # /rotate?on=1|0 sets, bare /rotate reports.
            from urllib.parse import parse_qs, urlparse
            on = parse_qs(urlparse(self.path).query).get("on", [None])[0]
            if on == "1":
                FRAME["rotate_180"] = True
            elif on == "0":
                FRAME["rotate_180"] = False
            body = json.dumps({"rotate_180": FRAME["rotate_180"]}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers(); self.wfile.write(body); return
        if self.path in ("/frame.jpg", "/stream", "/detections"):
            return self._video()
        if self.path != "/status":
            self.send_response(404)
            self.end_headers()
            return
        body = json.dumps({
            **self.status,
            # Tile contract (camera_feed_screen _UsbOakTile):
            "device": FRAME["device"],
            "frame_age_s": round(time.time() - FRAME["at"], 2)
            if FRAME["at"] else None,
            "bridge_error": FRAME["error"], "rotate_180": FRAME["rotate_180"],
            "uptime_s": round(time.time() - self.status.get("started", time.time()), 1),
        }).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _video(self):
        if self.path == "/detections":
            body = json.dumps({
                "detections": FRAME["dets"],
                "age_s": round(time.time() - FRAME["dets_at"], 2)
                if FRAME["dets_at"] else None,
                "device": FRAME["device"], "ir": FRAME["ir"],
                "error": FRAME["error"]}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers(); self.wfile.write(body); return
        if self.path == "/frame.jpg":
            jpg, at = FRAME["jpg"], FRAME["at"]
            if jpg is None or time.time() - at > 2:
                self.send_response(503); self.end_headers(); return
            self.send_response(200)
            self.send_header("Content-Type", "image/jpeg")
            self.send_header("Content-Length", str(len(jpg)))
            self.end_headers(); self.wfile.write(jpg); return
        self.send_response(200)
        self.send_header("Content-Type",
                         "multipart/x-mixed-replace; boundary=frame")
        self.end_headers()
        last = 0.0
        try:
            while True:
                jpg, at = FRAME["jpg"], FRAME["at"]
                if jpg is not None and at > last:
                    last = at
                    self.wfile.write(b"--frame\r\nContent-Type: "
                                     b"image/jpeg\r\nContent-Length: "
                                     + str(len(jpg)).encode()
                                     + b"\r\n\r\n" + jpg + b"\r\n")
                    self.wfile.flush()
                else:
                    time.sleep(0.02)
        except (BrokenPipeError, ConnectionResetError, OSError):
            return

    def log_message(self, *args):  # silence per-request logging
        pass


def start_status_server(port: int, status: dict) -> HTTPServer | None:
    if port <= 0:
        return None
    handler = type("Handler", (_StatusHandler,), {"status": status})
    server = HTTPServer(("127.0.0.1", port), handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Outride OAK-D Pro + DepthAI bridge (RX-only, UDP 49160).")
    parser.add_argument("--config", help="JSON config file (CLI wins on conflict)")
    parser.add_argument("--instance", default="field-1",
                        help="sensor id suffix: hub:oak-d:<instance>")
    parser.add_argument("--udp-host", default=DEFAULT_UDP_HOST)
    parser.add_argument("--udp-port", type=int, default=DEFAULT_UDP_PORT)
    parser.add_argument("--status-port", type=int, default=DEFAULT_STATUS_PORT)
    parser.add_argument("--zone", default="air",
                        help="watch-zone name carried on MOTION")
    parser.add_argument("--heading", type=float, default=None,
                        help="compass heading the camera faces, deg (0=north)")
    parser.add_argument("--hfov", type=float, default=DEFAULT_HFOV_DEG,
                        help="horizontal FOV, deg (box-centre bearing fallback)")
    parser.add_argument("--confidence", type=float, default=0.5,
                        help="DepthAI confidence threshold 0..1")
    parser.add_argument("--depth-min-mm", type=int, default=DEFAULT_DEPTH_MIN_MM)
    parser.add_argument("--depth-max-mm", type=int, default=DEFAULT_DEPTH_MAX_MM)
    parser.add_argument("--model", default=None,
                        help="Luxonis Hub model slug (used when --archive is "
                             "absent; default yolov6-nano)")
    parser.add_argument("--archive", default=None,
                        help="local DepthAI NN archive (.tar, custom model, "
                             "e.g. drone YOLO from the Luxonis Hub)")
    parser.add_argument("--fps", type=float, default=20.0,
                        help="camera / depth FPS")
    parser.add_argument("--rotate-180", action=argparse.BooleanOptionalAction,
                        default=False,
                        help="camera mounted upside down: rotate frame "
                             "and detections 180 (default off; per-camera "
                             "toggle in Outride tile / GET /rotate?on=1)")
    parser.add_argument("--drone-model", default=DEFAULT_DRONE_MODEL,
                        help="host-side YOLO drone ONNX (empty disables); "
                             "only this model may emit the drone label")
    parser.add_argument("--drone-confidence", type=float,
                        default=DEFAULT_DRONE_CONFIDENCE,
                        help="drone detector confidence threshold 0..1")
    parser.add_argument("--label-map", default=None,
                        help="JSON {\"<label id>\": \"<name>\"} for custom models")
    parser.add_argument("--simulate", action="store_true",
                        help="no camera: emit the synthetic detection set")
    parser.add_argument("--loop", action="store_true",
                        help="with --simulate, repeat the set forever")
    parser.add_argument("--loop-seconds", type=float, default=5.0)
    args = parser.parse_args(argv)
    if args.config:
        cfg = _load_config(args.config)
        # Config file supplies defaults; explicit CLI values win. The
        # parser defaults are indistinguishable from explicit values, so
        # config only fills keys the CLI left at their default — except
        # --simulate/--loop, which are flags and always win when set.
        defaults = {a.dest: a.default for a in parser._actions}
        for key, value in cfg.items():
            if key in defaults and getattr(args, key) == defaults[key]:
                setattr(args, key, value)
    if not 0.0 < args.drone_confidence <= 1.0:
        parser.error("--drone-confidence must be in (0, 1]")
    if not 0.0 < args.confidence <= 1.0:
        parser.error("--confidence must be in (0, 1]")
    if args.depth_min_mm < 0 or args.depth_max_mm <= args.depth_min_mm:
        parser.error("need 0 <= --depth-min-mm < --depth-max-mm")
    if args.fps <= 0:
        parser.error("--fps must be positive")
    if args.archive and args.model:
        parser.error("--archive and --model are mutually exclusive: "
                     "exactly one model source")
    if not args.archive and not args.model:
        args.model = "yolov6-nano"
    return args


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    status: dict = {"service": "oak-d", "instance": args.instance,
                    "rotate_180": bool(getattr(args, "rotate_180", False)),
                    "started": time.time(), "detections": 0,
                    "last_label": None}
    sender = UdpSender(args.udp_host, args.udp_port)
    try:
        server = start_status_server(args.status_port, status)
    except OSError as exc:
        print(f"error: cannot bind status port {args.status_port}: {exc}",
              file=sys.stderr)
        sender.close()
        return 2
    try:
        if args.simulate:
            return run_simulate(args, sender, status)
        return run_live(args, sender, status)
    except KeyboardInterrupt:
        print("\nstopping.", flush=True)
        return 0
    except ImportError as exc:
        print(f"DepthAI is not installed: {exc}\n"
              f"  pip install depthai>=3.0   (see README.md)", file=sys.stderr)
        return 2
    finally:
        status["sent"] = sender.sent
        status["dropped"] = sender.dropped
        status["last_error"] = sender.last_error
        sender.close()
        if server is not None:
            server.shutdown()


if __name__ == "__main__":
    raise SystemExit(main())
