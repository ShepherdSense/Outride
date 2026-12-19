import unittest

from airspace_bridge import datagram_for, parse_row, run_lines


class FakeSink:
    def __init__(self):
        self.sent = []

    def send(self, obj):
        self.sent.append(obj)


class TestAirspaceBridge(unittest.TestCase):
    def test_positioned_row(self):
        row = parse_row(
            "RID,123456,1581F5FHJ229R00N3K7P,35.100000,-79.000000,"
            "80.0,9.0,270.0,35.090000,-79.010000,-71")
        self.assertIsNotNone(row)
        d = datagram_for(row, now=1000.0)
        self.assertEqual(d["type"], "cooperative_track")
        self.assertEqual(d["feed"], "airspace")
        self.assertEqual(d["identity"], "1581F5FHJ229R00N3K7P")
        self.assertEqual(d["trust"], "ungraded")

    def test_id_only_not_forwarded(self):
        row = parse_row(
            "RID,123,RID SOURCE,0.000000,0.000000,0.0,0.0,0.0,"
            "0.000000,0.000000,-80")
        self.assertIsNotNone(row)
        self.assertIsNone(datagram_for(row))

    def test_basic_id_with_comma_right_anchored(self):
        row = parse_row(
            "RID,1,ACME, INC 42,35.1,-79.0,10,1,90,0,0,-60")
        self.assertEqual(row["basic_id"], "ACME, INC 42")
        self.assertAlmostEqual(row["lat"], 35.1)

    def test_garbage_rejected(self):
        self.assertIsNone(parse_row("hello"))
        self.assertIsNone(parse_row("RID,1,X,999,-79,0,0,0,0,0,-60"))
        self.assertIsNone(parse_row("RID,1,X,35,-79,0,0,720,0,0,-60"))
        self.assertIsNone(parse_row("RID,1,X,nan,-79,0,0,0,0,0,-60"))

    def test_run_lines_stats(self):
        sink = FakeSink()
        stats = run_lines([
            "RID,1,ABC,35.1,-79.0,10,1,90,0,0,-60",
            "RID,2,RID SOURCE,0,0,0,0,0,0,0,-80",
            "noise",
        ], sink)
        self.assertEqual(stats["forwarded"], 1)
        self.assertEqual(stats["id_only"], 1)
        self.assertEqual(len(sink.sent), 1)


if __name__ == "__main__":
    unittest.main()
