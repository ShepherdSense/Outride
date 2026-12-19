#!/usr/bin/env python3
"""remoteid-sentinel sidecar -> Outride cooperative_track bridge.

remoteid (MIT) + remoteid-sentinel (MIT OR Apache-2.0) are Rust
libraries, not daemons: they decode/grade ASTM Remote ID from raw
frames a receiver supplies and emit nothing on any wire. This
bridge is the format adapter for an operator-built sidecar that
wraps those crates: the sidecar writes one JSON object per line
(decoded track + advisory trust verdict) to this bridge's stdin,
and the bridge forwards validated cooperative_track datagrams to
the Outride app on UDP 49160.

Input line shape (all identity/position fields are broadcast
claims, never verified):
  {"identity":"1581F5FHJ229R00N3K7P","lat":35.1,"lon":-79.0,
   "alt_m":80,"speed_mps":9,"heading_deg":270,"rssi_dbm":-71,
   "protocol":"astm_ble","trust":"plausible",
   "operator_lat":35.09,"operator_lon":-79.01,"t":1796100000}

Trust values: ungraded|plausible|authenticated|suspicious|spoofed.
Suspicious/spoofed claims earn no corroboration in the app
(advisory integrity grading; nothing is downgraded).
Receive-only: no capture, no transmit, no encode path.
An RF-silent drone emits no Remote ID.

Usage:
  sentinel-sidecar | python3 sentinel_bridge.py --host 192.168.1.50
  python3 sentinel_bridge.py --simulate fixtures/sample.jsonl
"""
import argparse
import json
import math
import socket
import sys
import time

TRUST = {"ungraded", "plausible", "authenticated", "suspicious", "spoofed"}


BOUNDS = {"alt_m": (-1000, 20000), "speed_mps": (0, 300),
          "heading_deg": (0, 360), "rssi_dbm": (-140, 0),
          "operator_lat": (-90, 90), "operator_lon": (-180, 180)}


def datagram_for(obj, now=None):
    if not isinstance(obj, dict):
        return None
    if isinstance(obj.get("lat"), bool) or isinstance(obj.get("lon"), bool):
        return None
    try:
        lat = float(obj["lat"])
        lon = float(obj["lon"])
    except (KeyError, TypeError, ValueError, OverflowError):
        return None
    if not (math.isfinite(lat) and math.isfinite(lon)):
        return None
    if lat == 0 and lon == 0:
        return None
    if abs(lat) > 90 or abs(lon) > 180:
        return None
    raw_id = obj.get("identity", "")
    identity = raw_id.strip()[:64] if isinstance(raw_id, str) else "" 
    trust = str(obj.get("trust", "ungraded")).strip().lower()
    if trust not in TRUST:
        trust = "ungraded"
    d = {
        "type": "cooperative_track",
        "feed": "remoteid-sentinel",
        "identity": identity,
        "display_name": identity,
        "lat": lat,
        "lon": lon,
        "protocol": str(obj.get("protocol", "astm"))[:32],
        "trust": trust,
        "t": obj["t"] if isinstance(obj.get("t"), (int, float))
        and not isinstance(obj.get("t"), bool)
        and math.isfinite(obj["t"])
        else (now if now is not None else time.time()),
    }
    for src, dst in (("alt_m", "alt_m"), ("speed_mps", "speed_mps"),
                     ("heading_deg", "heading_deg"),
                     ("rssi_dbm", "rssi_dbm"),
                     ("operator_lat", "operator_lat"),
                     ("operator_lon", "operator_lon")):
        v = obj.get(src)
        lo, hi = BOUNDS[src]
        if (isinstance(v, (int, float)) and not isinstance(v, bool)
                and math.isfinite(v) and lo <= v <= hi):
            d[dst] = v
    return d


class UdpSink:
    def __init__(self, host, port):
        self.addr = (host, port)
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.sent = 0
        self.errors = 0

    def send(self, obj):
        try:
            self.sock.sendto(json.dumps(obj).encode(), self.addr)
            self.sent += 1
        except OSError as e:
            self.errors += 1
            print(f"UDP send failed ({e})", file=sys.stderr)


MAX_LINE = 64 * 1024


def bounded_lines(stream, cap=MAX_LINE):
    while True:
        line = stream.readline(cap + 1)
        if not line:
            return
        if len(line) > cap and not line.endswith("\n"):
            while True:
                chunk = stream.readline(cap + 1)
                if not chunk or chunk.endswith("\n"):
                    break
            continue
        yield line


def run_lines(lines, sink):
    stats = {"rows": 0, "forwarded": 0, "skipped": 0}
    for line in lines:
        line = line.strip()
        if not line:
            continue
        stats["rows"] += 1
        try:
            obj = json.loads(line)
        except (ValueError, RecursionError):
            stats["skipped"] += 1
            continue
        d = datagram_for(obj)
        if d is None:
            stats["skipped"] += 1
            continue
        sink.send(d)
        stats["forwarded"] += 1
    return stats


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--udp-port", type=int, default=49160)
    ap.add_argument("--simulate", help="replay a JSONL fixture file")
    args = ap.parse_args(argv)
    if not (0 < args.udp_port < 65536):
        ap.error("bad udp-port")
    sink = UdpSink(args.host, args.udp_port)
    if args.simulate:
        with open(args.simulate) as f:
            stats = run_lines(bounded_lines(f), sink)
    else:
        stats = run_lines(bounded_lines(sys.stdin), sink)
    print(stats, file=sys.stderr)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
