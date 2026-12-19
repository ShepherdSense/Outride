"""Tests for the OAK-D Pro + DepthAI bridge (pure helpers, no hardware).

Run from this directory:  python3 -m unittest test_oak_bridge -v

Stdlib only — no depthai install needed. The live DepthAI pipeline
constructor (build_pipeline) needs a camera + depthai>=3.0 and is NOT
covered here; it follows the official Luxonis v3 spatial-detection
example call-for-call and is verified on first hardware run instead.
Everything that decides what goes on the wire IS covered here.
"""

import json
import math
import socket
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import oak_bridge as bridge


def _det(**overrides):
    kwargs = dict(label="airplane", confidence=0.82,
                  xmin=0.48, ymin=0.30, xmax=0.56, ymax=0.36,
                  x_mm=9000.0, y_mm=-1500.0, z_mm=120000.0)
    kwargs.update(overrides)
    return bridge.SpatialDetection(**kwargs)


def _kwargs(**overrides):
    kwargs = dict(sensor_id="hub:oak-d:field-1", zone="air",
                  heading_deg=0.0, hfov_deg=69.0,
                  depth_min_mm=700, depth_max_mm=12000)
    kwargs.update(overrides)
    return kwargs


class BearingTest(unittest.TestCase):
    def test_dead_ahead_is_heading(self):
        self.assertAlmostEqual(
            bridge.bearing_from_spatial(0.0, 5000.0, 90.0), 90.0)

    def test_right_is_heading_plus_90(self):
        self.assertAlmostEqual(
            bridge.bearing_from_spatial(5000.0, 0.0, 0.0), 90.0)

    def test_left_wraps(self):
        self.assertAlmostEqual(
            bridge.bearing_from_spatial(-5000.0, 0.0, 0.0), 270.0)

    def test_behind(self):
        self.assertAlmostEqual(
            bridge.bearing_from_spatial(0.0, -5000.0, 10.0), 190.0)

    def test_box_centre_is_heading(self):
        self.assertAlmostEqual(
            bridge.bearing_from_box(0.5, 69.0, 45.0), 45.0)

    def test_box_right_edge(self):
        # Centre of the right half: 0.75 -> +17.25 deg at 69 deg HFOV.
        self.assertAlmostEqual(
            bridge.bearing_from_box(0.75, 69.0, 0.0), 17.25)

    def test_box_bearing_wraps(self):
        self.assertAlmostEqual(
            bridge.bearing_from_box(0.0, 69.0, 350.0), 315.5)


class RangeTest(unittest.TestCase):
    def test_3d_distance(self):
        # 3-4-5 triangle in mm -> 5 m.
        self.assertAlmostEqual(
            bridge.range_from_spatial(3000.0, 0.0, 4000.0), 5.0)

    def test_depth_window(self):
        self.assertTrue(bridge.depth_is_valid(700, 700, 12000))
        self.assertTrue(bridge.depth_is_valid(12000, 700, 12000))
        self.assertFalse(bridge.depth_is_valid(699, 700, 12000))
        self.assertFalse(bridge.depth_is_valid(12001, 700, 12000))
        self.assertFalse(bridge.depth_is_valid(0, 700, 12000))
        self.assertFalse(bridge.depth_is_valid(float("nan"), 700, 12000))
        self.assertFalse(bridge.depth_is_valid(float("inf"), 700, 12000))


class LabelTest(unittest.TestCase):
    def test_coco_ids(self):
        # YOLO 0-indexed order (DepthAI zoo): 0=person, not class-0.
        self.assertEqual(bridge.label_for_id(0), "person")
        self.assertEqual(bridge.label_for_id(2), "car")
        self.assertEqual(bridge.label_for_id(4), "airplane")
        self.assertEqual(bridge.label_for_id(14), "bird")
        self.assertEqual(bridge.label_for_id(16), "dog")
        self.assertEqual(bridge.label_for_id(79), "toothbrush")
        self.assertEqual(len(bridge.COCO_LABELS), 80)

    def test_unknown_id_passes_through(self):
        self.assertEqual(bridge.label_for_id(999), "class-999")

    def test_custom_map_wins(self):
        self.assertEqual(
            bridge.label_for_id(0, {"0": "Quadcopter"}), "quadcopter")
        self.assertEqual(
            bridge.label_for_id(4, {"4": "Fixed-Wing Drone"}),
            "fixed-wing drone")

    def test_sanitise(self):
        self.assertEqual(bridge.sanitise_label("  Fixed-Wing Drone! "),
                         "fixed-wing drone")
        self.assertEqual(bridge.sanitise_label(""), "unknown")
        self.assertEqual(bridge.sanitise_label("!!!"), "unknown")
        self.assertEqual(len(bridge.sanitise_label("x" * 100)), 48)


class Rotate180Test(unittest.TestCase):
    def test_box_and_spatial_flip(self):
        det = _det(xmin=0.1, ymin=0.2, xmax=0.3, ymax=0.6,
                   x_mm=1000.0, y_mm=-500.0, z_mm=5000.0)
        r = bridge.rotate_detection_180(det)
        self.assertAlmostEqual(r.xmin, 0.7); self.assertAlmostEqual(r.xmax, 0.9)
        self.assertAlmostEqual(r.ymin, 0.4); self.assertAlmostEqual(r.ymax, 0.8)
        self.assertEqual((r.x_mm, r.y_mm, r.z_mm), (-1000.0, 500.0, 5000.0))

    def test_rotate_default_off_and_opt_in(self):
        self.assertFalse(bridge.parse_args([]).rotate_180)
        self.assertTrue(bridge.parse_args(["--rotate-180"]).rotate_180)


class DatagramTest(unittest.TestCase):
    def test_distant_detection_has_no_range(self):
        """The honest airspace case: RGB detection at 120 m, stereo dead.

        MOTION + BEARING only. A fabricated RANGE would be a lie about
        a distance the stereo pair cannot measure.
        """
        datagrams = bridge.detection_to_datagrams(_det(), **_kwargs())
        verbs = [d["obs"] for d in datagrams]
        self.assertEqual(verbs, ["MOTION", "BEARING"])
        motion = datagrams[0]
        self.assertEqual(motion["type"], "sensor_obs")
        self.assertEqual(motion["sensor"], "hub:oak-d:field-1")
        self.assertEqual(motion["zone"], "air")
        self.assertEqual(motion["zone_label"], "airplane")
        self.assertAlmostEqual(motion["confidence"], 0.82)
        # No lat/lon ever: a single camera cannot locate the target.
        self.assertNotIn("lat", motion)
        self.assertNotIn("lon", motion)
        bearing = datagrams[1]
        # Depth is out of the stereo window (120 m >> 12 m), so the
        # bearing falls back to the box centre: 0.52 -> +1.38 deg.
        self.assertAlmostEqual(bearing["bearing_deg"], 1.38, places=2)

    def test_near_detection_has_range_and_bearing(self):
        det = _det(label="person", confidence=0.93,
                   xmin=0.30, ymin=0.40, xmax=0.38, ymax=0.85,
                   x_mm=-850.0, y_mm=200.0, z_mm=5000.0)
        datagrams = bridge.detection_to_datagrams(det, **_kwargs())
        self.assertEqual([d["obs"] for d in datagrams],
                         ["MOTION", "RANGE", "BEARING"])
        rng = datagrams[1]
        self.assertAlmostEqual(
            rng["dist_m"],
            math.sqrt(850.0**2 + 200.0**2 + 5000.0**2) / 1000.0, places=3)
        self.assertAlmostEqual(
            rng["angle_deg"],
            math.degrees(math.atan2(-850.0, 5000.0)) % 360.0, places=2)
        self.assertAlmostEqual(datagrams[2]["bearing_deg"],
                               rng["angle_deg"], places=2)

    def test_heading_rotates_bearing(self):
        det = _det(x_mm=0.0, y_mm=0.0, z_mm=5000.0)
        datagrams = bridge.detection_to_datagrams(
            det, **_kwargs(heading_deg=90.0))
        self.assertAlmostEqual(datagrams[2]["bearing_deg"], 90.0)

    def test_no_depth_falls_back_to_box_bearing(self):
        det = _det(x_mm=None, y_mm=None, z_mm=None)
        datagrams = bridge.detection_to_datagrams(det, **_kwargs())
        self.assertEqual([d["obs"] for d in datagrams],
                         ["MOTION", "BEARING"])
        # Box centre 0.52 -> +1.38 deg at 69 deg HFOV.
        self.assertAlmostEqual(datagrams[1]["bearing_deg"], 1.38, places=2)

    def test_bad_confidence_rejected(self):
        for bad in (float("nan"), float("inf"), -0.1, 1.1):
            with self.assertRaises(ValueError, msg=f"conf={bad}"):
                bridge.detection_to_datagrams(_det(confidence=bad),
                                              **_kwargs())

    def test_bad_box_rejected(self):
        with self.assertRaises(ValueError):
            bridge.detection_to_datagrams(
                _det(xmin=0.6, xmax=0.5), **_kwargs())
        with self.assertRaises(ValueError):
            bridge.detection_to_datagrams(
                _det(xmin=float("nan")), **_kwargs())

    def test_deterministic_timestamp(self):
        datagrams = bridge.detection_to_datagrams(
            _det(), timestamp=1796100000.0, **_kwargs())
        self.assertEqual(datagrams[0]["t"], 1796100000.0)


class SenderTest(unittest.TestCase):
    def test_send_detection_udp_loopback(self):
        """End to end: detection -> UDP-shaped JSON payloads.

        Uses a recording fake socket: this sandbox blocks real UDP
        sendto (EPERM on loopback), so the payload bytes are captured
        instead of transmitted and parsed back as JSON.
        """
        sent_payloads = []

        class FakeSocket:
            def sendto(self, payload, addr):
                sent_payloads.append((payload, addr))
                return len(payload)

            def close(self):
                pass

        sender = bridge.UdpSender("127.0.0.1", 49160,
                                  sock=FakeSocket())
        try:
            det = _det(label="person", confidence=0.93,
                       xmin=0.30, ymin=0.40, xmax=0.38, ymax=0.85,
                       x_mm=-850.0, y_mm=200.0, z_mm=5000.0)
            sent = sender.send_detection(det, **_kwargs())
            self.assertEqual(sent, 3)
            self.assertEqual(sender.sent, 3)
            self.assertEqual(sender.dropped, 0)
            received = [json.loads(p.decode()) for p, _ in sent_payloads]
            self.assertEqual([d["obs"] for d in received],
                             ["MOTION", "RANGE", "BEARING"])
            for (payload, addr), datagram in zip(sent_payloads, received):
                self.assertEqual(addr, ("127.0.0.1", 49160))
                self.assertEqual(datagram["type"], "sensor_obs")
        finally:
            sender.close()

    def test_bad_detection_dropped_not_sent(self):
        sender = bridge.UdpSender("127.0.0.1", 49160)
        try:
            sent = sender.send_detection(_det(confidence=2.0), **_kwargs())
            self.assertEqual(sent, 0)
            self.assertEqual(sender.dropped, 1)
            self.assertIsNotNone(sender.last_error)
        finally:
            sender.close()


class SimulateTest(unittest.TestCase):
    def test_simulate_set_shape(self):
        dets = bridge.simulate_detections()
        self.assertEqual(len(dets), 3)
        # First: distant aircraft, depth out of window.
        self.assertFalse(bridge.depth_is_valid(
            dets[0].z_mm, 700, 12000))
        # Second: near person, depth valid.
        self.assertTrue(bridge.depth_is_valid(
            dets[1].z_mm, 700, 12000))
        for det in dets:
            datagrams = bridge.detection_to_datagrams(det, **_kwargs())
            self.assertEqual(datagrams[0]["obs"], "MOTION")


class CliTest(unittest.TestCase):
    def test_config_file_defaults(self):
        cfg = Path(__file__).resolve().parent / "config.example.json"
        args = bridge.parse_args(["--config", str(cfg)])
        self.assertEqual(args.instance, "oak-field-1")
        self.assertEqual(args.heading, 0.0)

    def test_cli_wins_over_config(self):
        cfg = Path(__file__).resolve().parent / "config.example.json"
        args = bridge.parse_args(["--config", str(cfg),
                                  "--instance", "cli-1", "--heading", "45"])
        self.assertEqual(args.instance, "cli-1")
        self.assertEqual(args.heading, 45.0)

    def test_bad_confidence_rejected(self):
        with self.assertRaises(SystemExit):
            bridge.parse_args(["--confidence", "1.5"])

    def test_bad_depth_window_rejected(self):
        with self.assertRaises(SystemExit):
            bridge.parse_args(["--depth-min-mm", "5000",
                               "--depth-max-mm", "1000"])

    def test_bad_fps_rejected(self):
        for bad in ("0", "-5"):
            with self.assertRaises(SystemExit, msg=f"fps={bad}"):
                bridge.parse_args(["--fps", bad])

    def test_model_defaults_to_yolov6_nano(self):
        args = bridge.parse_args([])
        self.assertEqual(args.model, "yolov6-nano")
        self.assertIsNone(args.archive)

    def test_archive_and_model_mutually_exclusive(self):
        with self.assertRaises(SystemExit):
            bridge.parse_args(["--archive", "drone-yolo.tar",
                               "--model", "yolov6-nano"])
        args = bridge.parse_args(["--archive", "drone-yolo.tar"])
        self.assertEqual(args.archive, "drone-yolo.tar")
        self.assertIsNone(args.model)

    def test_status_port_bind_failure_exits_2(self):
        """An occupied --status-port is a clean exit 2, not a traceback."""
        blocker = socket.socket()
        blocker.bind(("127.0.0.1", 0))
        port = blocker.getsockname()[1]
        try:
            rc = bridge.main(["--simulate", "--status-port", str(port)])
            self.assertEqual(rc, 2)
        finally:
            blocker.close()


class FakeDepthaiTest(unittest.TestCase):
    """B1 regression: DepthAI v3 queue pattern, no Device.getOutputQueue.

    Installs a stub ``depthai`` module (no camera, no SDK) that records
    which nodes are created and how the output queue is obtained, then
    runs build_pipeline + run_live against it. The stub queue raises
    KeyboardInterrupt on first get() so run_live stops immediately.
    """

    def _install_fake_dai(self):
        import types

        calls = {"created": [], "queue_kwargs": None,
                 "device_get_output_queue": False}

        class FakeInput:
            def setBlocking(self, value):
                pass

        class FakeOut:
            def createOutputQueue(self, maxSize=4, blocking=True):
                calls["queue_kwargs"] = {"maxSize": maxSize,
                                         "blocking": blocking}
                return FakeQueue()

        class FakeQueue:
            def get(self):
                raise KeyboardInterrupt  # stop the live loop at once
            def tryGet(self):
                raise KeyboardInterrupt

        class FakeNode:
            def __init__(self, kind):
                self.kind = kind
                self.input = FakeInput()
                self.out = FakeOut()

            def build(self, *args, **kwargs):
                pass

            def setConfidenceThreshold(self, value):
                pass

            def setBoundingBoxScaleFactor(self, value):
                pass

            def setDepthLowerThreshold(self, value):
                pass

            def setDepthUpperThreshold(self, value):
                pass

        class FakePipeline:
            def create(self, node_cls):
                calls["created"].append(node_cls.__name__)
                return FakeNode(node_cls.__name__)
            def start(self):
                calls["started"] = True
            def stop(self):
                calls["stopped"] = True
            def getDefaultDevice(self):
                return FakeDevice()

        class FakeDevice:
            def __init__(self, *args):
                if args:
                    raise AssertionError(
                        "Device(pipeline) is v2 API, raises on depthai 3.12")

            def __enter__(self):
                return self

            def __exit__(self, *exc):
                return False

            def getOutputQueue(self, *args, **kwargs):
                calls["device_get_output_queue"] = True
                raise AssertionError(
                    "Device.getOutputQueue must not be called in v3")

        class FakeModel:
            def __init__(self, ref):
                self.ref = ref

        dai = types.ModuleType("depthai")

        class Camera:
            pass

        class Depth:
            class Algorithm:
                AUTO = "AUTO"

        class SpatialDetectionNetwork:
            pass

        class XLinkOut:
            pass

        dai.node = types.SimpleNamespace(
            Camera=Camera, Depth=Depth,
            SpatialDetectionNetwork=SpatialDetectionNetwork,
            XLinkOut=XLinkOut)
        dai.CameraBoardSocket = types.SimpleNamespace(CAM_A="CAM_A")
        dai.NNModelDescription = FakeModel
        dai.NNArchive = FakeModel
        dai.Pipeline = FakePipeline
        dai.Device = FakeDevice

        sys.modules["depthai"] = dai
        self.addCleanup(sys.modules.pop, "depthai")
        return calls

    def test_build_pipeline_returns_spatial_and_no_xlinkout(self):
        calls = self._install_fake_dai()
        result = bridge.build_pipeline(
            archive_path=None, model_slug="yolov6-nano", confidence=0.5,
            depth_min_mm=700, depth_max_mm=12000, fps=20.0)
        self.assertEqual(len(result), 3)
        pipeline, spatial, cam = result
        self.assertEqual(spatial.kind, "SpatialDetectionNetwork")
        self.assertNotIn("XLinkOut", calls["created"])

    def test_run_live_uses_node_output_queue(self):
        calls = self._install_fake_dai()

        class FakeSocket:
            def sendto(self, payload, addr):
                return len(payload)

            def close(self):
                pass

        sender = bridge.UdpSender("127.0.0.1", 49160, sock=FakeSocket())
        args = bridge.parse_args([])
        status: dict = {"detections": 0, "last_label": None}
        with self.assertRaises(KeyboardInterrupt):
            bridge.run_live(args, sender, status)
        self.assertEqual(calls["queue_kwargs"],
                         {"maxSize": 4, "blocking": False})
        self.assertFalse(calls["device_get_output_queue"])


class DroneDetectorTest(unittest.TestCase):
    def test_display_label_hedges_coco_air_classes(self):
        self.assertEqual(bridge.display_label("airplane"),
                         "possible drone (airplane)")
        self.assertEqual(bridge.display_label("bird"),
                         "possible drone (bird)")
        self.assertEqual(bridge.display_label("drone"), "drone")
        self.assertEqual(bridge.display_label("chair"), "chair")

    def test_overlay_text_conf_and_range(self):
        self.assertEqual(
            bridge.overlay_text({"label": "drone", "confidence": 0.87,
                                 "range_m": 3.24}), "drone 87% 3.2m")
        self.assertEqual(
            bridge.overlay_text({"label": "kite", "confidence": 0.5,
                                 "range_m": None}),
            "possible drone (kite) 50%")

    def test_decode_letterbox_and_threshold(self):
        # 854x480 frame, imgsz 640: scale .749, pad_y 140.2
        rows = [[320, 320, 64, 48, 0.9], [100, 100, 40, 40, 0.2]]
        dets = bridge.decode_yolo_output(rows, frame_w=854, frame_h=480)
        self.assertEqual(len(dets), 1)
        d = dets[0]
        self.assertEqual(d["label"], "drone")
        self.assertAlmostEqual((d["xmin"] + d["xmax"]) / 2, 0.5, places=2)
        self.assertAlmostEqual((d["ymin"] + d["ymax"]) / 2, 0.5, places=2)
        self.assertIsNone(d["range_m"])

    def test_decode_rejects_frame_filling_clutter(self):
        rows = [[320, 320, 600, 500, 0.95]]
        self.assertEqual(bridge.decode_yolo_output(
            rows, frame_w=640, frame_h=480), [])

    def test_nms_keeps_highest_confidence(self):
        dets = [{"label": "drone", "confidence": c, "xmin": 0.1,
                 "ymin": 0.1, "xmax": 0.3, "ymax": 0.3, "range_m": None}
                for c in (0.5, 0.9, 0.7)]
        keep = bridge.nms_detections(dets)
        self.assertEqual([d["confidence"] for d in keep], [0.9])

    def test_decode_rejects_bad_conf_and_tiny_box(self):
        self.assertEqual(bridge.decode_yolo_output(
            [[320, 320, 64, 48, 1.7]], frame_w=640, frame_h=480), [])
        self.assertEqual(bridge.decode_yolo_output(
            [[320, 320, 2, 2, 0.9]], frame_w=640, frame_h=480), [])

    def test_disabled_and_ttl(self):
        det = bridge.DroneDetector("")
        self.assertEqual(det.status_text, "disabled")
        det.dets = [{"label": "drone"}]
        det.dets_at = 0.0
        self.assertEqual(det.latest(ttl_s=1.0), [])

    def test_missing_model_is_honest_error(self):
        det = bridge.DroneDetector("/nonexistent/drone.onnx")
        self.assertFalse(det.available)
        self.assertIn("unavailable", det.error)
        self.assertEqual(det.latest(), [])


if __name__ == "__main__":
    unittest.main()
