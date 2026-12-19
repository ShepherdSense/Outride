"""Local LiveKit JWT minter — stdlib only, no cloud, no SDK."""
from __future__ import annotations

import argparse
import base64
import hashlib
import hmac
import json
import os
import time


def _b64(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def mint(api_key: str, api_secret: str, identity: str, room: str,
         ttl_s: int = 3600, can_publish: bool = True) -> str:
    now = int(time.time())
    header = {"alg": "HS256", "typ": "JWT"}
    payload = {
        "iss": api_key, "sub": identity, "nbf": now, "exp": now + ttl_s,
        "video": {"room": room, "roomJoin": True,
                  "canPublish": can_publish, "canSubscribe": True,
                  "canPublishData": True},
    }
    signing = f"{_b64(json.dumps(header).encode())}." \
              f"{_b64(json.dumps(payload).encode())}"
    sig = hmac.new(api_secret.encode(), signing.encode(),
                   hashlib.sha256).digest()
    return f"{signing}.{_b64(sig)}"


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("--identity", required=True)
    p.add_argument("--room", default="outride-trial")
    p.add_argument("--ttl", type=int, default=3600)
    a = p.parse_args()
    key = os.environ.get("LIVEKIT_API_KEY", "")
    secret = os.environ.get("LIVEKIT_API_SECRET", "")
    if not key or not secret or "change-me" in (key + secret):
        raise SystemExit("Set LIVEKIT_API_KEY/SECRET in .env first "
                         "(local only, never commit).")
    print(mint(key, secret, a.identity, a.room, a.ttl))
