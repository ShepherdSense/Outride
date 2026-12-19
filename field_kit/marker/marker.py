#!/usr/bin/env python3
"""Outride Marker — EXPERIMENTAL drone/robot illuminator package.

Defensive own-signal only: small rate-capped UDP broadcast packets on
the operator's own private Wi-Fi network so Outride receivers can
measure disturbances on that known link. Never jams/deauths/spoofs/
scans, never changes TX power/channel, no flight control.
Receiver disturbance measurement on this beacon is UNPROVEN on
hardware until bench-tested. Stdlib only.
"""
import argparse, configparser, ipaddress, json, math, os, re, socket, sys, threading, time, uuid
from collections import deque

MAX_BEACON_HZ = 50.0
BACKHAUL_PORT = 49160
BEACON_PORT = 49165
MAX_POS_AGE_S = 5.0

def clamp_rate(hz):
    if not (0 < hz <= MAX_BEACON_HZ):
        raise ValueError(f"beacon_hz must be in (0,{MAX_BEACON_HZ}], got {hz}")
    return float(hz)

def _num(v):
    if isinstance(v, bool) or v is None: return None
    try: f = float(v)
    except (TypeError, ValueError): return None
    return f if math.isfinite(f) else None

def _valid_latlon(lat, lon):
    return lat is not None and lon is not None and -90 <= lat <= 90 \
        and -180 <= lon <= 180 and not (lat == 0 and lon == 0)

def haversine_m(lat1, lon1, lat2, lon2):
    r = 6371000.0
    p1, p2 = math.radians(lat1), math.radians(lat2)
    dp, dl = math.radians(lat2-lat1), math.radians(lon2-lon1)
    a = min(1.0, math.sin(dp/2)**2 + math.cos(p1)*math.cos(p2)*math.sin(dl/2)**2)
    return 2*r*math.asin(math.sqrt(a))

def validate_dest(host):
    """Only private / broadcast IPv4 destinations. Fail closed."""
    try: ip = ipaddress.ip_address(host)
    except ValueError: raise ValueError(f"destination must be an IP literal, got {host!r}")
    if not (ip.is_private or ip.is_loopback or str(ip)=="255.255.255.255"):
        raise ValueError(f"destination {host} is not private/broadcast — refusing")
    return host

class BaselineTracker:
    """Hover/perch baseline. Tight, honest: any axis motion invalidates.
    Radius 0.5 m / speed 0.2 m/s are still coarse vs 2.4 GHz CSI —
    baseline_valid means 'steady enough to try', receiver must confirm."""
    def __init__(self, radius_m=0.5, settle_s=5.0, max_speed_mps=0.2,
                 max_alt_delta_m=0.5, max_heading_delta_deg=10.0):
        self.radius_m, self.settle_s = radius_m, settle_s
        self.max_speed_mps, self.max_alt_delta_m = max_speed_mps, max_alt_delta_m
        self.max_heading_delta_deg = max_heading_delta_deg
        self.anchor = None; self.since = None; self.last_t = None
    def update(self, pos, now):
        if not pos:
            self.anchor = None; self.since = None; self.last_t = now
            return {"state": "NO_POSITION", "baseline_valid": False, "displacement_m": None}
        if self.last_t is not None and now - self.last_t > 2.0:
            self.anchor = None  # continuity gap: settle restarts
        self.last_t = now
        if self.anchor is None:
            self.anchor, self.since = dict(pos), now
        a = self.anchor
        disp = haversine_m(a["lat"], a["lon"], pos["lat"], pos["lon"])
        alt_d = abs((pos.get("alt_m") or 0) - (a.get("alt_m") or 0)) \
            if pos.get("alt_m") is not None and a.get("alt_m") is not None else 0.0
        hdg_d = 0.0
        if pos.get("heading_deg") is not None and a.get("heading_deg") is not None:
            hdg_d = abs((pos["heading_deg"] - a["heading_deg"] + 180) % 360 - 180)
        speed = pos.get("speed_mps")
        moving = disp > self.radius_m or alt_d > self.max_alt_delta_m \
            or hdg_d > self.max_heading_delta_deg \
            or (speed is not None and speed > self.max_speed_mps)
        if moving:
            self.anchor, self.since = dict(pos), now
            return {"state": "MOVING", "baseline_valid": False,
                    "displacement_m": round(disp, 2)}
        settled = (now - self.since) >= self.settle_s
        return {"state": "PERCHED_OR_HOVER" if settled else "SETTLING",
                "baseline_valid": settled, "displacement_m": round(disp, 2)}

def _clean_pos(d, source, age_s):
    lat, lon = _num(d.get("lat")), _num(d.get("lon"))
    if not _valid_latlon(lat, lon) or age_s is None or age_s > MAX_POS_AGE_S:
        return None
    return {"lat": lat, "lon": lon, "alt_m": _num(d.get("alt_m")),
            "heading_deg": _num(d.get("heading_deg")),
            "speed_mps": _num(d.get("speed_mps")),
            "accuracy_m": _num(d.get("accuracy_m")),
            "source": source, "age_s": round(age_s, 2)}

def read_position_file(path, now=None):
    now = time.time() if now is None else now
    try:
        mtime = os.path.getmtime(path)
        with open(path) as f: d = json.load(f)
    except Exception:
        return None
    t = _num(d.get("t"))
    age = now - t if t is not None else now - mtime
    return _clean_pos(d, "file", age)

def read_gpsd(host="127.0.0.1", port=2947, timeout=1.5):
    try:
        with socket.create_connection((host, port), timeout=timeout) as s:
            s.settimeout(timeout)
            s.sendall(b'?WATCH={"enable":true,"json":true}\n')
            buf = b""; end = time.time() + timeout
            while time.time() < end:
                chunk = s.recv(4096)
                if not chunk: break
                buf += chunk
                for line in buf.split(b"\n"):
                    try: d = json.loads(line)
                    except Exception: continue
                    if d.get("class") == "TPV" and (_num(d.get("mode")) or 0) >= 2:
                        return _clean_pos(
                            {"lat": d.get("lat"), "lon": d.get("lon"),
                             "alt_m": d.get("altHAE", d.get("alt")),
                             "heading_deg": d.get("track"), "speed_mps": d.get("speed"),
                             "accuracy_m": d.get("eph")}, "gpsd", 0.0)
    except Exception:
        pass
    return None

def health():
    h = {"uptime_s": None, "thermal_c": None}
    try:
        with open("/proc/uptime") as f: h["uptime_s"] = round(float(f.read().split()[0]), 1)
    except Exception: pass
    try:
        with open("/sys/class/thermal/thermal_zone0/temp") as f:
            h["thermal_c"] = round(int(f.read())/1000, 1)
    except Exception: pass
    return h

class Marker:
    def __init__(self, cfg, simulate=False):
        if not cfg.getboolean("marker", "enabled", fallback=False):
            raise ValueError("marker not enabled in config (enabled=true required)")
        self.id = cfg.get("marker", "id", fallback="")
        if not re.fullmatch(r"[A-Za-z0-9_-]{1,32}", self.id):
            raise ValueError("id must be 1-32 chars [A-Za-z0-9_-]")
        self.rate = clamp_rate(cfg.getfloat("marker", "beacon_hz", fallback=20.0))
        self.broadcast = validate_dest(cfg.get("marker", "broadcast", fallback=""))
        self.backhaul = validate_dest(cfg.get("marker", "backhaul_host", fallback=""))
        self.pos_file = cfg.get("marker", "position_file", fallback="")
        self.use_gpsd = cfg.getboolean("marker", "gpsd", fallback=False)
        self.static = None
        if cfg.has_option("marker", "static_lat") or cfg.has_option("marker", "static_lon"):
            lat = _num(cfg.get("marker", "static_lat", fallback=None))
            lon = _num(cfg.get("marker", "static_lon", fallback=None))
            if not _valid_latlon(lat, lon):
                raise ValueError("static_lat/static_lon invalid or incomplete")
            self.static = {"lat": lat, "lon": lon,
                           "alt_m": _num(cfg.get("marker", "static_alt_m", fallback=None)),
                           "heading_deg": None, "speed_mps": None,
                           "accuracy_m": None, "source": "static", "age_s": 0.0}
        if not (self.pos_file or self.use_gpsd or self.static):
            raise ValueError("no position source configured")
        self.simulate = simulate
        self.seq = 0; self.boot_id = uuid.uuid4().hex[:8]
        self.tracker = BaselineTracker()
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
        iface = cfg.get("marker", "interface_ip", fallback="")
        if iface:
            validate_dest(iface); self.sock.bind((iface, 0))
        self.sent = deque(maxlen=200)
        self.send_errors = 0
        self._pos = None; self._pos_lock = threading.Lock(); self._stop = threading.Event()

    def position(self):
        # Explicit source priority, NO silent fallback to static when a
        # live source is configured but stale/dead.
        if self.pos_file: return read_position_file(self.pos_file)
        if self.use_gpsd: return read_gpsd()
        return self.static

    def _sample_loop(self):
        while not self._stop.is_set():
            p = self.position()
            with self._pos_lock: self._pos = p
            self._stop.wait(1.0)

    def _send(self, payload, host, port):
        data = json.dumps(payload, separators=(",", ":"), allow_nan=False).encode()
        if len(data) > 512: raise ValueError("payload too large")
        if self.simulate: self.sent.append((host, port, payload)); return
        try: self.sock.sendto(data, (host, port))
        except OSError: self.send_errors += 1  # degraded, never crash-loop

    def beacon_once(self, state):
        self.seq += 1
        self._send({"type": "outride_marker_beacon", "marker": self.id,
                    "boot": self.boot_id, "seq": self.seq,
                    "t": round(time.time(), 3),
                    "baseline_valid": state["baseline_valid"]},
                   self.broadcast, BEACON_PORT)

    def report_once(self, pos, state, announce=False):
        now = round(time.time(), 3)
        if announce:
            self._send({"type": "sensor_announce", "kind": "marker",
                        "sensor": f"marker:{self.id}", "model": "Outride Marker",
                        "t": now}, self.backhaul, BACKHAUL_PORT)
        # MARKER_STATUS only — GPS position is never dressed as VOXL POSE.
        self._send({"type": "sensor_obs", "obs": "MARKER_STATUS",
                    "sensor": f"marker:{self.id}", "state": state["state"],
                    "baseline_valid": state["baseline_valid"],
                    "displacement_m": state["displacement_m"],
                    "beacon_hz": self.rate, "boot": self.boot_id,
                    "lat": pos["lat"] if pos else None,
                    "lon": pos["lon"] if pos else None,
                    "alt_m": pos.get("alt_m") if pos else None,
                    "heading_deg": pos.get("heading_deg") if pos else None,
                    "speed_mps": pos.get("speed_mps") if pos else None,
                    "pos_source": pos.get("source") if pos else None,
                    "pos_age_s": pos.get("age_s") if pos else None,
                    "pos_accuracy_m": pos.get("accuracy_m") if pos else None,
                    "send_errors": self.send_errors,
                    "health": health(), "t": now}, self.backhaul, BACKHAUL_PORT)

    def run(self, duration_s=None):
        if duration_s is not None and duration_s <= 0:
            raise ValueError("duration must be positive")
        threading.Thread(target=self._sample_loop, daemon=True).start()
        start = time.monotonic(); deadline = start
        last_report = 0.0; last_announce = -1e9
        try:
            while duration_s is None or time.monotonic() - start < duration_s:
                now_m = time.monotonic()
                with self._pos_lock: pos = self._pos
                state = self.tracker.update(pos, now_m)
                self.beacon_once(state)
                if now_m - last_report >= 1.0:
                    self.report_once(pos, state,
                                     announce=(now_m - last_announce >= 30.0))
                    if now_m - last_announce >= 30.0: last_announce = now_m
                    last_report = now_m
                deadline += 1.0 / self.rate
                delay = deadline - time.monotonic()
                if delay < -1.0: deadline = time.monotonic()  # resync, no burst catch-up
                elif delay > 0: time.sleep(delay)
        finally:
            self._stop.set()

def main(argv=None):
    ap = argparse.ArgumentParser(description="Outride Marker (experimental, defensive own-signal only)")
    ap.add_argument("--config", required=True)
    ap.add_argument("--simulate", action="store_true")
    ap.add_argument("--duration", type=float, default=None)
    a = ap.parse_args(argv)
    if not os.path.exists(a.config):
        print(f"config not found: {a.config} — refusing to transmit", file=sys.stderr)
        return 2
    cfg = configparser.ConfigParser(interpolation=None)
    cfg.read(a.config)
    if not cfg.has_section("marker"):
        print("config missing [marker] — refusing", file=sys.stderr); return 2
    m = Marker(cfg, simulate=a.simulate)
    try: m.run(a.duration)
    except KeyboardInterrupt: pass
    if a.simulate:
        for host, port, p in list(m.sent)[:20]: print(host, port, json.dumps(p))
    return 0

if __name__ == "__main__":
    sys.exit(main())
