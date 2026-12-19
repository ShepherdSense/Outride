"""Fail if trial config points anywhere cloud. LAN/loopback only."""
from __future__ import annotations

import ipaddress
import os
import re
import sys
from pathlib import Path

HERE = Path(__file__).parent
CLOUD_MARKERS = ("livekit.cloud", "api.openai", "anthropic", "deepgram",
                 "use_external_ip: true", "turn:")


def check() -> list[str]:
    problems = []
    env_file = HERE / ".env"
    if env_file.exists():
        for line in env_file.read_text().splitlines():
            if "=" in line and not line.strip().startswith("#"):
                k, v = line.split("=", 1)
                os.environ.setdefault(k.strip(), v.strip())
    files = [p for p in HERE.iterdir() if p.is_file() and p.name not in (".env", "airgap_check.py", "test_trial.py", "README.md", ".env.example")]
    dart = HERE.parent.parent / "lib/experimental/livekit/livekit_trial_tile.dart"
    if dart.exists():
        files.append(dart)
    for path in files:
        name = path.name
        text = path.read_text(errors="ignore").lower()
        for marker in CLOUD_MARKERS:
            # comments explaining no-cloud are fine; flag only assignments
            for line in text.splitlines():
                if marker in line and not line.strip().startswith("#"):
                    problems.append(f"{name}: cloud marker {marker!r}: "
                                    f"{line.strip()}")
    url = os.environ.get("LIVEKIT_URL", "ws://127.0.0.1:7880")
    host = re.sub(r"^wss?://", "", url).split(":")[0].split("/")[0]
    try:
        ip = ipaddress.ip_address(host)
        if str(ip) == '0.0.0.0' or not (ip.is_private or ip.is_loopback) or ip.is_reserved:
            problems.append(f"LIVEKIT_URL host {host} is not LAN/loopback")
    except ValueError:
        if host not in ("localhost",):
            problems.append(f"LIVEKIT_URL host {host!r} not an IP/localhost")
    return problems


if __name__ == "__main__":
    probs = check()
    if probs:
        print("AIR-GAP CHECK FAILED"); [print(" -", p) for p in probs]
        sys.exit(1)
    print("air-gap check passed: LAN/loopback only, no cloud endpoints")
