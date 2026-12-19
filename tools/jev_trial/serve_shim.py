"""Localhost/LAN /v1/systemone shim for the Jev shadow trial.

Stdlib only for the hash checkpoint. Binds 127.0.0.1 by default;
pass --host <LAN IP> on the Windows hub so a phone (thin client,
no model on device) can reach it. Never bind a public interface:
operator words stay on the local network. Answers are
renormalized over the candidates the app offered -- an
unoffered label can never be returned.
"""
import argparse, json, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
sys.path.insert(0, str(Path(__file__).parent))
from common import LABELS
from train_head import predict_hash

def validate_bind_host(host):
    """Loopback / RFC1918 / .local only. Refuses 0.0.0.0 and
    public binds in code, not just in the docstring: operator
    words stay on the local network."""
    h = host.strip().lower()
    if h in ("localhost", "::1") or h.endswith(".local"):
        return host
    parts = h.split(".")
    if len(parts) == 4 and all(p.isdigit() and 0 <= int(p) <= 255
                               for p in parts):
        a, b = int(parts[0]), int(parts[1])
        if a in (127, 10) or (a == 172 and 16 <= b <= 31) \
                or (a == 192 and b == 168):
            return host
    raise SystemExit(
        f"refusing to bind {host!r}: loopback/LAN only "
        "(no 0.0.0.0, no public interface)")

MAX_BODY = 65536

class Shim:
    def __init__(self, checkpoint):
        self.ckpt = json.loads(Path(checkpoint).read_text())
        assert self.ckpt["labels"] == LABELS, "checkpoint label drift"

    def decide(self, req):
        state = req.get("state", {})
        text = state.get("input", "")
        p = predict_hash(self.ckpt, text, state)
        answers = {}
        for qid, q in req.get("questions", {}).items():
            if q["type"] == "choice":
                offered = list(q["criteria"].keys())
                raw = {k: (p["choice"][LABELS.index(k)] if k in LABELS else 0.0)
                       for k in offered}
                s = sum(raw.values()) or 1.0
                probs = {k: v / s for k, v in raw.items()}
                answers[qid] = {"choice": max(probs, key=probs.get),
                                "probabilities": probs}
            elif q["type"] == "noul":
                answers[qid] = {"noul": p["noul"][1]}
            elif q["type"] == "score":
                answers[qid] = {"probabilities":
                                {str(i): v for i, v in enumerate(p["score"])}}
        return {"model": f"jev-head:{self.ckpt['backbone']}", "answers": answers}

def make_handler(shim):
    class H(BaseHTTPRequestHandler):
        def log_message(self, *a): pass
        def do_GET(self):
            body = b'{"ok":true}' if self.path == "/healthz" else b'{}'
            self.send_response(200 if self.path == "/healthz" else 404)
            self.send_header("content-type", "application/json"); self.end_headers()
            self.wfile.write(body)
        def do_POST(self):
            if self.path != "/v1/systemone":
                self.send_response(404); self.end_headers(); return
            try:
                length = int(self.headers.get("content-length") or 0)
                if length <= 0 or length > MAX_BODY:
                    raise ValueError(f"bad content-length {length}")
                req = json.loads(self.rfile.read(length))
                body = json.dumps(shim.decide(req)).encode()
                self.send_response(200)
            except Exception as e:  # fail loud to caller; app fails open
                body = json.dumps({"error": str(e)}).encode()
                self.send_response(400)
            self.send_header("content-type", "application/json"); self.end_headers()
            self.wfile.write(body)
    return H

if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--checkpoint", default=str(Path(__file__).parent / "checkpoint.json"))
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=8791)
    a = ap.parse_args()
    validate_bind_host(a.host)
    print(f"jev shim on http://{a.host}:{a.port}/v1/systemone (shadow only)")
    HTTPServer((a.host, a.port), make_handler(Shim(a.checkpoint))).serve_forever()
