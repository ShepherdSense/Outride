#!/usr/bin/env python3
"""AIRSPACE dongle -> Outride cooperative_track bridge.

AIRSPACE (github.com/numbpill3d/airspace-remote-id, MIT) is
passive Remote ID firmware for the LilyGO T-Dongle-S3. It emits
one CSV row per live track per second over USB serial at 115200:

  RID,ms,basic_id,lat,lon,alt_m,speed_mps,heading,operator_lat,operator_lon,rssi

This bridge (original code, stdlib only) forwards positioned
rows to the Outride app as cooperative_track JSON on UDP 49160.
ID-only rows (lat/lon 0,0 = no location message yet) are logged
and NOT forwarded: there is no honest aircraft position, RSSI is
not range, and no bearing exists. Identity is a broadcast claim,
never verified. An RF-silent drone emits no Remote ID.

Usage:
  python3 airspace_bridge.py --port /dev/ttyACM0
  python3 airspace_bridge.py --port COM3 --host 192.168.1.50
  python3 airspace_bridge.py --simulate fixtures/sample.csv
  cat capture.csv | python3 airspace_bridge.py --port -
"""
import argparse
import json
import math
import socket
import sys
import time

MAX_LINE = 64 * 1024


def parse_row(line):
    """Return dict or None. Right-anchored split: basic_id may
    contain spaces (and theoretically a comma)."""
    line = line.strip()
    if not line.startswith("RID,"):
        return None
    parts = line.split(",")
    if len(parts) < 11:
        return None
    tail = parts[-8:]
    basic_id = ",".join(parts[2:-8]).strip()
    try:
        ms = int(parts[1])
        lat, lon, alt, speed, heading, op_lat, op_lon, rssi_f = (
            float(x) for x in tail
        )
    except (ValueError, OverflowError):
        return None
    if not math.isfinite(rssi_f) or rssi_f < -140 or rssi_f > 0:
        return None
    rssi = int(rssi_f)
    for v in (lat, lon, alt, speed, heading, op_lat, op_lon):
        if not math.isfinite(v):
            return None
    if abs(lat) > 90 or abs(lon) > 180 or heading >= 360 or heading < 0:
        return None
    if abs(op_lat) > 90 or abs(op_lon) > 180:
        return None
    if len(basic_id) > 64:
        basic_id = basic_id[:64]
    if alt < -1000 or alt > 20000 or speed < 0 or speed > 300:
        return None
    return {
        "ms": ms, "basic_id": basic_id, "lat": lat, "lon": lon,
        "alt_m": alt, "speed_mps": speed, "heading_deg": heading,
        "operator_lat": op_lat, "operator_lon": op_lon, "rssi": rssi,
    }


def datagram_for(row, now=None):
    """Cooperative datagram, or None for ID-only rows."""
    if row["lat"] == 0 and row["lon"] == 0:
        return None
    d = {
        "type": "cooperative_track",
        "feed": "airspace",
        "identity": row["basic_id"],
        "display_name": row["basic_id"],
        "lat": row["lat"],
        "lon": row["lon"],
        "alt_m": row["alt_m"],
        "speed_mps": row["speed_mps"],
        "heading_deg": row["heading_deg"],
        "rssi_dbm": row["rssi"],
        "protocol": "astm",
        "trust": "ungraded",
        "t": now if now is not None else time.time(),
    }
    if row["operator_lat"] != 0 or row["operator_lon"] != 0:
        d["operator_lat"] = row["operator_lat"]
        d["operator_lon"] = row["operator_lon"]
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


def bounded_lines(stream, cap=MAX_LINE):
    while True:
        line = stream.readline(cap + 1)
        if not line:
            return
        if len(line) > cap and not line.endswith("\n"):
            # Discard the rest of the over-long line.
            while True:
                chunk = stream.readline(cap + 1)
                if not chunk or chunk.endswith("\n"):
                    break
            continue
        yield line


def run_lines(lines, sink):
    stats = {"rows": 0, "forwarded": 0, "id_only": 0, "skipped": 0}
    for line in lines:
        if len(line) > MAX_LINE:
            stats["skipped"] += 1
            continue
        row = parse_row(line)
        if row is None:
            if line.strip().startswith("RID,"):
                stats["skipped"] += 1
            continue
        stats["rows"] += 1
        d = datagram_for(row)
        if d is None:
            stats["id_only"] += 1
            if stats["id_only"] % 60 == 1:
                print("ID-only row (no position yet), not forwarded",
                      file=sys.stderr)
            continue
        sink.send(d)
        stats["forwarded"] += 1
    return stats


def serial_lines(port, baud):
    # Stdlib-only serial read via termios on POSIX; on Windows use
    # a COM port through pyserial if available.
    try:
        import serial  # type: ignore
    except ImportError:
        serial = None
    if serial is not None:
        with serial.Serial(port, baud, timeout=1) as ser:
            buf = b""
            while True:
                chunk = ser.read(4096)
                if not chunk:
                    continue
                buf += chunk
                if len(buf) > MAX_LINE and b"\n" not in buf:
                    buf = b""
                    continue
                while b"\n" in buf:
                    line, buf = buf.split(b"\n", 1)
                    yield line.decode("utf-8", "replace")
        return
    import os
    import termios
    fd = os.open(port, os.O_RDONLY | os.O_NOCTTY)
    try:
        attrs = termios.tcgetattr(fd)
        attrs[4] = attrs[5] = termios.B115200
        attrs[2] |= termios.CLOCAL | termios.CREAD
        attrs[3] = 0
        termios.tcsetattr(fd, termios.TCSANOW, attrs)
        buf = b""
        while True:
            chunk = os.read(fd, 4096)
            if not chunk:
                time.sleep(0.1)
                continue
            buf += chunk
            if len(buf) > MAX_LINE and b"\n" not in buf:
                buf = b""
                continue
            while b"\n" in buf:
                line, buf = buf.split(b"\n", 1)
                yield line.decode("utf-8", "replace")
    finally:
        os.close(fd)


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--port", help="serial port, or - for stdin")
    ap.add_argument("--baud", type=int, default=115200)
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--udp-port", type=int, default=49160)
    ap.add_argument("--simulate", help="replay a CSV fixture file")
    args = ap.parse_args(argv)
    if args.baud <= 0 or not (0 < args.udp_port < 65536):
        ap.error("bad baud/udp-port")
    sink = UdpSink(args.host, args.udp_port)
    while True:
        try:
            if args.simulate:
                with open(args.simulate) as f:
                    stats = run_lines(bounded_lines(f), sink)
                print(stats, file=sys.stderr)
                return 0
            if args.port == "-":
                stats = run_lines(bounded_lines(sys.stdin), sink)
                print(stats, file=sys.stderr)
                return 0
            if not args.port:
                ap.error("--port or --simulate required")
            stats = run_lines(serial_lines(args.port, args.baud), sink)
            print(stats, file=sys.stderr)
            return 0
        except (OSError, KeyboardInterrupt) as e:
            if isinstance(e, KeyboardInterrupt):
                return 0
            if args.simulate or args.port == "-":
                print(f"error: {e}", file=sys.stderr)
                return 1
            print(f"serial error ({e}); retry in 5s", file=sys.stderr)
            time.sleep(5)


if __name__ == "__main__":
    raise SystemExit(main())
