"""AnyJev-pattern calibration audit.

Three checks, run before anyone even DISCUSSION actuation:
1. Calibration: ECE + margin-vs-accuracy on held-out data.
2. Threshold sweep at the Dart shadow thresholds: of the
   proposals that WOULD have acted, how many were right
   (precision) and how many real commands were caught (recall)?
3. Order-flip: shuffle candidate order in the request; the
   choice must not change. A head that flips with option order
   is reading position, not meaning.
Plus --shadow-log: audit real shadow entries from the app and
assert would_execute is false on every single one.
"""
import argparse, json, random, sys, urllib.request
from pathlib import Path
sys.path.insert(0, str(Path(__file__).parent))
from common import (BASE_LABELS, LABELS, explicit_intent,
                    offered_candidates)
from train_head import evaluate, load, predict_hash

# Dart DeciderChatProducer defaults -- keep in sync.
MIN_PROB, MIN_MARGIN, MIN_NOUL, MIN_SCORE = 0.55, 0.15, 0.6, 1.0

def threshold_sweep(predict, rows):
    """Mirror the app shadow verdict exactly: probabilities
    renormalized over the candidates the app would offer for
    this input (common.offered_candidates), margin on the
    renormalized distribution, noul + addressedness gates, and
    the explicit-intent gate. Scoring full-label probabilities
    here would not be the app's thresholds."""
    tp = fp = fn = 0
    for r in rows:
        p = predict(r)
        offered = offered_candidates(r["input"])
        raw = {c: p["choice"][LABELS.index(c)] for c in offered}
        total = sum(raw.values()) or 1.0
        probs = sorted((v / total for v in raw.values()), reverse=True)
        pred = max(raw, key=lambda c: raw[c] / total)
        score = sum(i * v for i, v in enumerate(p["score"]))
        would = (pred != "none_of_these" and probs[0] >= MIN_PROB
                 and probs[0] - probs[1] >= MIN_MARGIN
                 and p["noul"][1] >= MIN_NOUL and score >= MIN_SCORE
                 and explicit_intent(pred, r["input"]))
        if would and pred == r["label"]: tp += 1
        elif would: fp += 1
        elif r["label"] != "none_of_these": fn += 1
    return {"would_act_tp": tp, "would_act_fp": fp, "missed": fn,
            "precision": tp / max(1, tp + fp), "recall": tp / max(1, tp + fn)}

def order_flip_endpoint(url, rows, trials=50, seed=7):
    rng = random.Random(seed); flips = 0; n = 0
    for r in rows[:trials]:
        choices = []
        for _ in range(2):
            criteria = BASE_LABELS[:]; rng.shuffle(criteria)
            req = {"state": {"input": r["input"], **r["state"]},
                   "questions": {"intent": {"type": "choice",
                    "instructions": "pick", "criteria": {c: c for c in criteria}}}}
            body = urllib.request.urlopen(urllib.request.Request(
                url, data=json.dumps(req).encode(),
                headers={"content-type": "application/json"}), timeout=5).read()
            choices.append(json.loads(body)["answers"]["intent"]["choice"])
        n += 1; flips += choices[0] != choices[1]
    return {"trials": n, "flips": flips, "flip_rate": flips / max(1, n)}

def audit_shadow_log(path):
    rows = [json.loads(l) for l in open(path) if l.strip()]
    assert all(r.get("would_execute") is False for r in rows), \
        "SHADOW VIOLATION: an entry claims would_execute"
    verdicts = {}
    for r in rows:
        verdicts[r["verdict"]] = verdicts.get(r["verdict"], 0) + 1
    return {"entries": len(rows), "verdicts": verdicts,
            "would_execute_all_false": True}

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--data", default=str(Path(__file__).parent / "data"))
    ap.add_argument("--checkpoint", default=str(Path(__file__).parent / "checkpoint.json"))
    ap.add_argument("--endpoint", help="also order-flip this /v1/systemone URL")
    ap.add_argument("--shadow-log")
    a = ap.parse_args()
    if a.shadow_log:
        print(json.dumps(audit_shadow_log(a.shadow_log), indent=2)); return
    ckpt = json.loads(Path(a.checkpoint).read_text())
    test = load(f"{a.data}/test.jsonl")
    predict = lambda r: predict_hash(ckpt, r["input"], r["state"])
    print("test", json.dumps(evaluate(predict, test)))
    # Offered-candidate accuracy: what the app actually asks,
    # derived from the input words (never the true label).
    def offered(r):
        p = predict(r)
        cands = offered_candidates(r["input"])
        return max(cands, key=lambda c: p["choice"][LABELS.index(c)])
    acc = sum(offered(r) == r["label"] for r in test) / len(test)
    print("offered_candidate_acc", round(acc, 4))
    print("thresholds", json.dumps(threshold_sweep(predict, test)))
    if a.endpoint:
        print("order_flip", json.dumps(order_flip_endpoint(a.endpoint, test)))
    else:
        print("order_flip skipped (pass --endpoint; local head is "
              "order-invariant by construction)")

if __name__ == "__main__":
    main()
