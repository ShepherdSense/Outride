#!/usr/bin/env python3
"""Operator reference bridge: computer / Android / iPhone GPS+heading
-> Outride UDP 49160, and optionally downlink to Fetch over LoRa.

Sources (pick one):
  --manual LAT LON HEADING [--ball-front-heading DEG]
  --nmea-port COMx [--heading DEG]   computer GPS puck (GGA/RMC)
  --listen-udp PORT                  phone (Android/iPhone) sends
                                     operator_ref JSON to this port;
                                     bridge re-emits to Outride and,
                                     if enabled, to LoRa. Phone apps:
                                     any UDP sender / companion that
                                     emits the JSON in docs; Android
                                     EUD Outride emits source=android.
LoRa downlink (default OFF, explicit flag, own ball only):
  --lora-port COMx   writes one compact JSON line per emit to the
                     LR20/LoRa serial gateway for Fetch. Cadence
                     default 10 s: a ~120-byte frame is seconds of
                     airtime at low SF settings -- do not spam it.
True compass required: --heading-reference magnetic requires
--declination DEG (east positive); bridge converts to true
before emitting. Magnetic without declination is refused.
Honesty: heading is the DEVICE heading. It does not orient the
ball. ball_front_heading_deg is only for a placed/aimed ball and
is invalidated in Outride by any accel trip after it was sent.
"""
import argparse, json, socket, sys, time

def emit(msg, udp, lora):
    line = json.dumps(msg, separators=(",", ":"))
    udp and udp.sendto(line.encode(), ("127.0.0.1", 49160))
    if lora:
        lora.write((line + "\n").encode()); lora.flush()
    print(line, flush=True)

def parse_nmea(line):
    # $GPGGA / $GNGGA lat/lon + quality; $GPRMC heading = course.
    p = line.strip().split(",")
    try:
        if p[0].endswith("GGA") and len(p) > 6 and p[6] not in ("0", ""):
            la = float(p[2]); lo = float(p[4])
            lat = int(la // 100) + (la % 100) / 60
            lon = int(lo // 100) + (lo % 100) / 60
            if p[3] == "S": lat = -lat
            if p[5] == "W": lon = -lon
            return {"fix": True, "lat": lat, "lon": lon}
        if p[0].endswith("RMC") and len(p) > 8 and p[2] == "A" and p[8]:
            return {"heading_deg": float(p[8])}
    except (ValueError, IndexError):
        pass
    return None

def self_test():
    assert parse_nmea("$GPGGA,120000,3500.000,N,07900.000,W,1,08,1.0,100,M,,M,,")["lat"] == 35.0
    assert parse_nmea("$GPRMC,120000,A,3500.000,N,07900.000,W,0.0,90.0,161226,,,A")["heading_deg"] == 90.0
    assert parse_nmea("garbage") is None
    print("self-test ok")

def main():
    a = argparse.ArgumentParser()
    a.add_argument("--manual", nargs=3, type=float, metavar=("LAT","LON","HEADING"))
    a.add_argument("--ball-front-heading", type=float)
    a.add_argument("--heading-reference", default="true",
                   choices=["true", "magnetic"])
    a.add_argument("--declination", type=float,
                   help="magnetic declination deg, east positive; "
                        "required with --heading-reference magnetic")
    a.add_argument("--source", default="computer",
                   choices=["computer","android","iphone","manual"])
    a.add_argument("--nmea-port"); a.add_argument("--heading", type=float)
    a.add_argument("--listen-udp", type=int)
    a.add_argument("--lora-port", help="explicit LoRa downlink serial port (default off)")
    a.add_argument("--interval", type=float, default=10.0)
    a.add_argument("--max-input-age", type=float, default=60.0)
    a.add_argument("--once", action="store_true")
    a.add_argument("--dry-run", action="store_true", help="print only, no UDP/LoRa send")
    a.add_argument("--self-test", action="store_true")
    args = a.parse_args()
    if args.self_test:
        self_test(); return
    if args.heading_reference == "magnetic" and args.declination is None:
        a.error("true compass required: magnetic heading needs "
                "--declination DEG (east positive)")
    def true_hdg(h):
        if h is None: return None
        return (h + (args.declination or 0)
                if args.heading_reference == "magnetic" else h) % 360
    if args.interval < 2:
        a.error("--interval floor is 2 s (LoRa airtime / spam guard)")
    if args.lora_port:
        print("WARNING: LoRa downlink broadcasts operator GPS in "
              "plaintext to anyone listening", flush=True)
    udp = None if args.dry_run else socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    lora = None
    if args.lora_port:
        import serial  # pyserial, only needed for LoRa/NMEA serial
        lora = serial.Serial(args.lora_port, 115200, timeout=1)
    state = {"type": "operator_ref", "source": args.source, "fix": False}
    if args.ball_front_heading is not None:
        state["ball_front_heading_true_deg"] = true_hdg(args.ball_front_heading)
        state["ball_front_heading_at"] = int(time.time())
    if args.manual:
        if not (-90 <= args.manual[0] <= 90 and -180 <= args.manual[1] <= 180):
            a.error("--manual lat/lon out of range")
        state.update(fix=True, lat=args.manual[0], lon=args.manual[1],
                     heading_true_deg=true_hdg(args.manual[2]))
    if args.listen_udp:
        rx = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        rx.bind(("0.0.0.0", args.listen_udp)); rx.settimeout(1)
        print(f"listening for phone operator_ref on udp/{args.listen_udp}", flush=True)
        last = 0; last_input = 0
        while True:
            try:
                data, _ = rx.recvfrom(4096)
                j = json.loads(data)
                if j.get("type") == "operator_ref":
                    j = {k: j[k] for k in
                         ("type","source","fix","lat","lon","heading_deg",
                          "heading_true_deg","heading_reference",
                          "declination_deg","ball_front_heading_deg",
                          "ball_front_heading_true_deg",
                          "ball_front_heading_at",
                          "accuracy_m") if k in j}
                    # True compass: convert phone magnetic here so
                    # downstream only ever sees true headings.
                    if j.get("heading_reference") == "magnetic":
                        d = j.get("declination_deg", args.declination)
                        if d is None:
                            j.pop("heading_deg", None)
                            j.pop("ball_front_heading_deg", None)
                        else:
                            for src, dst in (("heading_deg","heading_true_deg"),
                                             ("ball_front_heading_deg",
                                              "ball_front_heading_true_deg")):
                                if src in j:
                                    v = j.pop(src)
                                    if dst not in j and isinstance(v,(int,float)) and isinstance(d,(int,float)):
                                        j[dst] = (v + d) % 360
                    last_input = time.time()
                    # Stamp placement time first-seen, preserve it
                    # across phone refreshes (moved-ball guard).
                    if ("ball_front_heading_deg" in j or
                        "ball_front_heading_true_deg" in j) and "ball_front_heading_at" not in j:
                        j["ball_front_heading_at"] = state.get(
                            "ball_front_heading_at", int(time.time()))
                    # Replace, don't accumulate: keys the phone
                    # stopped sending must not re-emit as current.
                    for k in ("heading_deg","heading_true_deg",
                              "heading_reference","declination_deg",
                              "ball_front_heading_deg",
                              "ball_front_heading_true_deg",
                              "ball_front_heading_at","lat","lon",
                              "fix","accuracy_m"):
                        state.pop(k, None)
                    state.update(j)
            except (socket.timeout, ValueError, TypeError):
                pass
            if time.time() - last >= args.interval and "lat" in state:
                # Stale phone input must not re-emit as fresh.
                if time.time() - last_input > args.max_input_age:
                    state = {"type": "operator_ref",
                             "source": state.get("source", "manual"),
                             "fix": False}
                state["t"] = int(time.time()); emit(state, udp, lora); last = time.time()
                if args.once: return
    elif args.nmea_port:
        import serial
        ser = serial.Serial(args.nmea_port, 9600, timeout=1)
        if args.heading is not None: state["heading_true_deg"] = true_hdg(args.heading)
        last = 0; last_input = 0
        while True:
            line = ser.readline().decode(errors="ignore")
            if ("GGA" in line and ",0," in line) or ("RMC" in line and ",V," in line):
                state["fix"] = False
            got = parse_nmea(line)
            if got:
                state.update(got); last_input = time.time()
            if time.time() - last_input > args.max_input_age:
                state["fix"] = False
            if state.get("fix") and time.time() - last >= args.interval:
                state["t"] = int(time.time()); emit(state, udp, lora); last = time.time()
                if args.once: return
    elif args.manual:
        while True:
            state["t"] = int(time.time()); emit(state, udp, lora)
            if args.once: return
            time.sleep(args.interval)
    else:
        a.error("pick --manual, --nmea-port, or --listen-udp")

if __name__ == "__main__":
    main()
