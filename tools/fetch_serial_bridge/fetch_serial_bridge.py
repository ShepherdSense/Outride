#!/usr/bin/env python3
"""Fetch serial bridge — bench link between the ball and Outride.

Reads the Fetch ball's JSON lines from its USB serial port and forwards
the parsed fused events (and GPS heartbeats) as UDP JSON to Outride's
ingestion port (49160), where the Fetch driver picks them up. This is
the BENCH bridge: no LoRa yet. Later the LoRa link carries the same
JSON and this script goes away — no app change needed.

What it forwards (and ONLY this):
  {"event":"FUSED", ...}   fused event, all five tripwires
  {"gps":"status", ...}    10 s GPS heartbeat

Everything else the ball prints (stage banners, alive lines, ESP-ROM
boot text, malformed lines) is skipped and counted, never forwarded
and never crashes the bridge. The packet sent is the parsed event
re-serialized as compact JSON — never a raw line, never anything the
ball didn't say.

Listen-only on the Outride side: the bridge only SENDS datagrams to
localhost by default. It never opens a listening socket and never
talks back to the ball.

Usage:
  python3 fetch_serial_bridge.py --port auto            # find board, survive replug
  python3 fetch_serial_bridge.py --port COM8            # Windows bench
  python3 fetch_serial_bridge.py --port /dev/ttyUSB0   # Linux bench
  python3 fetch_serial_bridge.py --file sample.txt --dry-run
  python3 fetch_serial_bridge.py --file sample.txt --host 127.0.0.1

Options:
  --port      serial port (e.g. COM8). Requires pyserial.
  --baud      serial baud, default 115200 (matches the sketch).
  --host      UDP destination, default 127.0.0.1 (localhost only).
  --udp-port  UDP destination port, default 49160 (Outride nodes).
  --file      replay mode: read lines from a file instead of serial.
              No pyserial needed; for bench checks.
  --dry-run   print what would be sent, send nothing.
  --verbose   print every forwarded event (default: summary only).

Requires: Python 3.8+; pyserial only for --port mode
(`pip install pyserial`).
"""

import argparse
import json
import socket
import sys
import time

DEFAULT_BAUD = 115200
DEFAULT_HOST = "127.0.0.1"
DEFAULT_UDP_PORT = 49160


def is_fetch_message(obj):
    """True when a parsed JSON value is a Fetch fused event or a GPS
    heartbeat. Anything else belongs to another consumer (or is a
    stage banner) and is never forwarded."""
    if not isinstance(obj, dict):
        return False
    event = obj.get("event")
    if event is not None:
        return isinstance(event, str) and event.upper() == "FUSED"
    gps = obj.get("gps")
    if gps is not None:
        return isinstance(gps, str) and gps.lower() == "status"
    return False


def _reject_constant(name):
    """json.loads parse_constant: Python accepts non-standard NaN /
    Infinity tokens by default and re-emits them — Dart's jsonDecode
    rejects them, so the datagram would die silently on arrival
    (not even counted malformed). Reject such lines here instead,
    so they land in `skipped`."""
    raise ValueError(f"non-standard JSON constant: {name}")


def handle_line(line, send, stats, verbose):
    """Parse one serial line; forward it when it is a Fetch message.

    Returns True when a packet was (or would be, under --dry-run) sent.
    Never raises: a malformed line is counted and skipped.
    """
    line = line.strip()
    if not line:
        return False
    try:
        obj = json.loads(line, parse_constant=_reject_constant)
    except (ValueError, TypeError):
        stats["skipped"] += 1
        return False
    if not is_fetch_message(obj):
        stats["skipped"] += 1
        return False
    # Re-serialize the PARSED object: the packet is canonical JSON of
    # what the ball said — never a raw line, never added fields.
    packet = json.dumps(obj, separators=(",", ":")).encode("utf-8")
    send(packet)
    stats["forwarded"] += 1
    if verbose:
        trips = [k for k in ("accel_trip", "mic_trip", "mmwave_trip",
                             "ble_trip", "wifi_trip") if obj.get(k) is True]
        print(f"-> {obj.get('event', 'GPS')} trips={trips or ['none']}",
              flush=True)
    return True


def open_serial(port, baud):
    """Open the serial port. Raises a plain RuntimeError with an
    install hint when pyserial is missing."""
    try:
        import serial
    except ImportError:
        raise RuntimeError(
            "pyserial is not installed — run: pip install pyserial\n"
            "Then re-run with --port. (--file mode needs no pyserial.)"
        )
    return serial.Serial(port, baud, timeout=1)


def run_file(path, send, stats, verbose):
    with open(path, "r", encoding="utf-8", errors="replace") as f:
        for line in f:
            handle_line(line, send, stats, verbose)
    return stats


# USB-serial chips the Fetch bench boards use: CH343 (ESP32-S3
# board, VID 1A86 PID 55D3), CH340 (1A86:7523), CP210x (10C4:EA60).
_FETCH_USB_IDS = {(0x1A86, 0x55D3), (0x1A86, 0x7523), (0x10C4, 0xEA60)}


def find_fetch_ports():
    """All COM/tty ports whose USB VID:PID matches a Fetch bench
    board. Used by --port auto so plug-in needs no port hunting
    and a COM-number change after replug heals itself. Raises
    RuntimeError with the install hint when pyserial is missing
    (waiting forever would mask a broken install as "no board")."""
    try:
        from serial.tools import list_ports
    except ImportError:
        raise RuntimeError(
            "pyserial is not installed — run: pip install pyserial"
        )
    try:
        ports = list_ports.comports()
    except Exception as exc:
        print(f"port scan failed: {exc}", file=sys.stderr, flush=True)
        return []
    return [p.device for p in ports if (p.vid, p.pid) in _FETCH_USB_IDS]


def run_serial(port, baud, send, stats, verbose):
    """Read forever, reopening after unplug/replug.

    The old loop caught read errors and retried readline() on the
    SAME dead handle forever, so one unplug killed the bridge
    until someone restarted it by hand (Dec 16: Fetch plugged
    back in, nothing came up). Now a read error closes the port
    and the outer loop reopens it — with --port auto it re-finds
    the board even if Windows renumbered the COM port. Waiting
    for the board is a normal state, printed once per wait.
    """
    try:
        while True:
            candidates = find_fetch_ports() if port == "auto" else [port]
            if not candidates:
                print("Waiting for Fetch board (no CH343/CH340/CP210 "
                      "port present)…", flush=True)
                while not candidates:
                    time.sleep(2)
                    candidates = find_fetch_ports()
            # Rotate through candidates across reopen cycles: on a
            # bench with another ESP board on the same USB-serial
            # chip, locking onto the first match forever would hold
            # the wrong board and forward nothing.
            actual = candidates[stats.get("_auto_idx", 0) % len(candidates)]
            try:
                ser = open_serial(actual, baud)
            except Exception as exc:
                print(f"open {actual} failed: {exc} — retrying",
                      file=sys.stderr, flush=True)
                time.sleep(2)
                continue
            print(f"Listening on {actual} @ {baud} — Ctrl-C to stop.",
                  flush=True)
            last_data = time.monotonic()
            try:
                while True:
                    raw = ser.readline()
                    if not raw:
                        # Auto mode no-data watchdog: a silent port
                        # is probably the wrong board — move on to
                        # the next candidate instead of holding it.
                        if (port == "auto" and len(candidates) > 1
                                and time.monotonic() - last_data > 15):
                            stats["_auto_idx"] = \
                                stats.get("_auto_idx", 0) + 1
                            print(f"no data on {actual} for 15s — "
                                  "trying next candidate", flush=True)
                            break
                        continue
                    last_data = time.monotonic()
                    try:
                        line = raw.decode("utf-8", errors="replace")
                    except Exception:
                        stats["skipped"] += 1
                        continue
                    handle_line(line, send, stats, verbose)
            except Exception as exc:  # unplug / USB reset
                print(f"serial read error: {exc} — reopening",
                      file=sys.stderr, flush=True)
            finally:
                try:
                    ser.close()
                except Exception:
                    pass
            time.sleep(1)
    except KeyboardInterrupt:
        pass
    return stats


def main(argv=None):
    ap = argparse.ArgumentParser(
        description="Forward the Fetch ball's serial JSON to Outride "
                    "over UDP 49160 (bench bridge, no LoRa yet).")
    ap.add_argument("--port", help="serial port, e.g. COM8, /dev/ttyUSB0, "
                    "or auto (find the Fetch board by USB id, "
                    "reopen after unplug/replug)")
    ap.add_argument("--baud", type=int, default=DEFAULT_BAUD)
    ap.add_argument("--host", default=DEFAULT_HOST,
                    help="UDP destination (default: 127.0.0.1)")
    ap.add_argument("--udp-port", type=int, default=DEFAULT_UDP_PORT)
    ap.add_argument("--file", help="replay mode: read lines from a file")
    ap.add_argument("--dry-run", action="store_true",
                    help="print what would be sent, send nothing")
    ap.add_argument("--verbose", action="store_true",
                    help="print every forwarded event")
    args = ap.parse_args(argv)

    if args.port is None and args.file is None:
        ap.error("give --port (live ball) or --file (replay a log)")
    if args.port is not None and args.file is not None:
        ap.error("give exactly one of --port or --file")

    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    dest = (args.host, args.udp_port)
    send_errors = {"n": 0}

    def send(packet):
        if args.dry_run:
            print(f"DRY-RUN {packet.decode('utf-8', 'replace')}", flush=True)
            return
        try:
            sock.sendto(packet, dest)
        except OSError as exc:
            # A send failure (e.g. momentary network loss) must not
            # kill the bridge: count it, warn once + every 100th, keep
            # reading. If the destination is permanently unreachable
            # the operator sees the count climb in the summary.
            send_errors["n"] += 1
            if send_errors["n"] == 1 or send_errors["n"] % 100 == 0:
                print(f"send error ({send_errors['n']} so far): {exc}",
                      file=sys.stderr, flush=True)

    stats = {"forwarded": 0, "skipped": 0}
    print(f"Fetch serial bridge -> UDP {args.host}:{args.udp_port} "
          f"(dry-run={args.dry_run})", flush=True)
    try:
        if args.file is not None:
            run_file(args.file, send, stats, args.verbose)
        else:
            run_serial(args.port, args.baud, send, stats, args.verbose)
    except FileNotFoundError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2
    except RuntimeError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2
    finally:
        sock.close()
    print(f"Done. forwarded={stats['forwarded']} "
          f"skipped={stats['skipped']} "
          f"send_errors={send_errors['n']}", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
