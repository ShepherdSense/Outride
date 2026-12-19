import json
import unittest

from sentinel_bridge import datagram_for, run_lines


class FakeSink:
    def __init__(self):
        self.sent = []

    def send(self, obj):
        self.sent.append(obj)


class TestSentinelBridge(unittest.TestCase):
    def test_valid(self):
        d = datagram_for({"identity": "ABC123", "lat": 35.1,
                          "lon": -79.0, "trust": "plausible"},
                         now=1000.0)
        self.assertEqual(d["feed"], "remoteid-sentinel")
        self.assertEqual(d["trust"], "plausible")

    def test_unknown_trust_ungraded(self):
        d = datagram_for({"identity": "A", "lat": 1, "lon": 1,
                          "trust": "verified-ish"})
        self.assertEqual(d["trust"], "ungraded")

    def test_zero_position_refused(self):
        self.assertIsNone(datagram_for(
            {"identity": "A", "lat": 0, "lon": 0}))

    def test_run_lines(self):
        sink = FakeSink()
        stats = run_lines([
            json.dumps({"identity": "A", "lat": 35, "lon": -79}),
            "not json",
            json.dumps({"identity": "B", "lat": 999, "lon": 0}),
        ], sink)
        self.assertEqual(stats["forwarded"], 1)
        self.assertEqual(stats["skipped"], 2)


if __name__ == "__main__":
    unittest.main()
