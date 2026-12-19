import configparser, json, os, sys, tempfile, time, unittest
sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
from marker import Marker, BaselineTracker, clamp_rate, validate_dest, read_position_file

BASE = dict(enabled="true", id="drone1", broadcast="192.168.1.255",
            backhaul_host="192.168.1.255", static_lat="35.0", static_lon="-79.0")
def cfg(**kw):
    c = configparser.ConfigParser(interpolation=None)
    c["marker"] = {**BASE, **kw}; return c
POS = {"lat": 35.0, "lon": -79.0, "alt_m": 10, "heading_deg": 90, "speed_mps": 0}

class TestMarker(unittest.TestCase):
    def test_rate_cap(self):
        self.assertEqual(clamp_rate(20), 20.0)
        for bad in (0, 51): 
            with self.assertRaises(ValueError): clamp_rate(bad)
    def test_fail_closed(self):
        with self.assertRaises(ValueError): Marker(cfg(enabled="false"), simulate=True)
        with self.assertRaises(ValueError): Marker(cfg(broadcast="8.8.8.8"), simulate=True)
        with self.assertRaises(ValueError): Marker(cfg(id="x"*40), simulate=True)
        with self.assertRaises(ValueError): Marker(cfg(static_lon=""), simulate=True)
    def test_dest(self):
        self.assertEqual(validate_dest("192.168.1.255"), "192.168.1.255")
        with self.assertRaises(ValueError): validate_dest("example.com")
    def test_baseline_axes(self):
        t = BaselineTracker()
        self.assertFalse(t.update(POS, 0)["baseline_valid"])
        for i in range(1, 7): t.update(POS, i)
        self.assertTrue(t.update(POS, 6)["baseline_valid"])
        self.assertEqual(t.update({**POS, "alt_m": 12}, 7)["state"], "MOVING")
        t2 = BaselineTracker(); [t2.update(POS, i) for i in range(7)]
        self.assertEqual(t2.update({**POS, "heading_deg": 130}, 7)["state"], "MOVING")
        t3 = BaselineTracker(); t3.update(POS, 0)
        self.assertFalse(t3.update(POS, 100)["baseline_valid"])  # continuity gap
    def test_stale_file_rejected(self):
        with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as f:
            json.dump({"lat": 35, "lon": -79, "t": time.time()-60}, f); path = f.name
        self.assertIsNone(read_position_file(path))
        with open(path, "w") as f: json.dump({"lat": 35, "lon": -79, "speed_mps": "fast"}, f)
        p = read_position_file(path)
        self.assertIsNotNone(p); self.assertIsNone(p["speed_mps"])  # bad type -> None, no crash
    def test_no_pose_and_status(self):
        m = Marker(cfg(), simulate=True)
        pos = m.position(); state = m.tracker.update(pos, 0)
        m.beacon_once(state); m.report_once(pos, state, announce=True)
        self.assertFalse(any(p.get("obs") == "POSE" for _, _, p in m.sent))
        st = [p for _, _, p in m.sent if p.get("obs") == "MARKER_STATUS"][0]
        self.assertEqual(st["pos_source"], "static")
        self.assertIn(49165, [port for _, port, _ in m.sent])

if __name__ == "__main__": unittest.main()
