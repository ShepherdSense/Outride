"""Laya comparator harness: same held-out set, same questions,
our head vs a Laya /v1/systemone endpoint vs dumb baselines.

Laya is the comparator, not a dependency: point --laya-url at a
Laya-served endpoint (or set LAYA_URL) and it gets scored on
identical inputs. Without it, the harness still reports our
head vs always-none and keyword baselines, and says plainly
that Laya was not run -- never a fabricated comparison.
"""
import argparse, json, os, sys, time, urllib.request
from pathlib import Path
sys.path.insert(0, str(Path(__file__).parent))
from common import BASE_LABELS, LABELS
from train_head import evaluate, load, predict_hash

def endpoint_predict(url):
    def predict(r):
        req = {"state": {"input": r["input"], **r["state"]}, "questions": {
            "intent": {"type": "choice", "instructions": "pick",
                       "criteria": {c: c for c in BASE_LABELS}},
            "is_command": {"type": "noul", "instructions": "command?",
                           "criteria": {"true": "t", "false": "f"}},
            "addressedness": {"type": "score", "instructions": "grade",
                              "criteria": ["ambient", "unclear", "clear"]}}}
        t0 = time.time()
        body = urllib.request.urlopen(urllib.request.Request(
            url, data=json.dumps(req).encode(),
            headers={"content-type": "application/json"}), timeout=10).read()
        ans = json.loads(body)["answers"]
        choice = [0.0] * len(LABELS)
        for k, v in ans["intent"]["probabilities"].items():
            if k in LABELS: choice[LABELS.index(k)] = v
        return {"choice": choice, "noul": [1 - ans["is_command"]["noul"],
                ans["is_command"]["noul"]],
                "score": [ans["addressedness"]["probabilities"][str(i)]
                          for i in range(3)],
                "_latency_s": time.time() - t0}
    return predict

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--data", default=str(Path(__file__).parent / "data"))
    ap.add_argument("--checkpoint", default=str(Path(__file__).parent / "checkpoint.json"))
    ap.add_argument("--laya-url", default=os.environ.get("LAYA_URL"))
    ap.add_argument("--limit", type=int, default=200)
    a = ap.parse_args()
    test = [r for r in load(f"{a.data}/test.jsonl")
            if r["label"] in BASE_LABELS][:a.limit]
    ckpt = json.loads(Path(a.checkpoint).read_text())
    print("ours   ", json.dumps(evaluate(
        lambda r: predict_hash(ckpt, r["input"], r["state"]), test)))
    none_pred = lambda r: {"choice": [1.0 if l == "none_of_these" else 0.0
                                      for l in LABELS],
                           "noul": [1.0, 0.0], "score": [1.0, 0, 0]}
    print("always-none", json.dumps(evaluate(none_pred, test)))
    if a.laya_url:
        lat = []
        base = endpoint_predict(a.laya_url)
        def timed(r):
            p = base(r); lat.append(p.pop("_latency_s")); return p
        print("laya   ", json.dumps(evaluate(timed, test)),
              "mean_latency_s", round(sum(lat) / max(1, len(lat)), 3))
    else:
        print("laya   NOT RUN (no --laya-url / LAYA_URL)")

if __name__ == "__main__":
    main()
