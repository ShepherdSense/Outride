"""Train OUR decision head. Two backbones:

--backbone hash (default): hashed n-gram features + linear
  Choice/Noul/Score heads (numpy). CPU smoke path; proves the
  pipeline end to end and gives a floor the real head must beat.
--backbone deberta (default real backbone, small-but-mighty):
  microsoft/deberta-v3-large (Microsoft, US; MIT; 435M encoder)
  FROZEN, mean-pooled last hidden state -> PyTorch MLP heads.
  Encoder, not decoder: bidirectional classification is the job.
--backbone granite350: ibm-granite/granite-4.0-350m-base
  (IBM, US; Apache-2.0; 352M decoder, ~15T training tokens).
--backbone olmo2: allenai/OLMo-2-0425-1B (Allen Institute for
  AI, Seattle; Apache-2.0; named 1B, 1.48B actual, fully open
  training data) -- larger provenance-first comparator.
  No Chinese-origin backbone (Jeremy, 2026-12-15). This is the
  NanoJev-architecture path (MIT pipeline pattern, reimplemented
  here; upstream games checkpoint is never used). Needs torch +
  transformers + the base weights on the Windows hub; not run
  in CI. Only the head trains -- backbone stays frozen so the
  artifact we ship is small, auditable, and ours.

Checkpoint (hash): JSON weights the stdlib shim can serve.
Checkpoint (real backbone): .pt state dict + label list.
"""
import argparse, json, math, sys
from pathlib import Path
sys.path.insert(0, str(Path(__file__).parent))
from common import DIM, LABELS, featurize

def load(path):
    return [json.loads(l) for l in open(path) if l.strip()]

def softmax(xs):
    m = max(xs); ex = [math.exp(x - m) for x in xs]; s = sum(ex)
    return [e / s for e in ex]

def train_hash(rows, epochs=30, lr=0.5, l2=1e-4):
    """Multinomial logistic heads: choice(|LABELS|), noul(2), score(3)."""
    import numpy as np
    rng = np.random.default_rng(7)
    heads = {name: rng.normal(0, 0.01, (n, DIM))
             for name, n in [("choice", len(LABELS)), ("noul", 2), ("score", 3)]}
    bias = {name: np.zeros(n) for name, n in
            [("choice", len(LABELS)), ("noul", 2), ("score", 3)]}
    targets = {"choice": lambda r: LABELS.index(r["label"]),
               "noul": lambda r: r["is_command"],
               "score": lambda r: r["addressedness"]}
    feats = [featurize(r["input"], r["state"]) for r in rows]
    for epoch in range(epochs):
        order = rng.permutation(len(rows))
        for i in order:
            idx = list(feats[i].keys()); val = np.array([feats[i][k] for k in idx])
            for name, W in heads.items():
                logits = W[:, idx] @ val + bias[name]
                p = np.exp(logits - logits.max()); p /= p.sum()
                g = p; g[targets[name](rows[i])] -= 1
                W[:, idx] -= lr * (np.outer(g, val) + l2 * W[:, idx])
                bias[name] -= lr * g
    return {name: {"W": [[round(float(x), 6) for x in row] for row in heads[name]],
                   "b": [round(float(x), 6) for x in bias[name]]}
            for name in heads}

def predict_hash(ckpt, text, state=None):
    f = featurize(text, state)
    out = {}
    temps = ckpt.get("temperature", {})
    for name, head in ckpt["heads"].items():
        t = temps.get(name, 1.0)
        logits = [(head["b"][j] + sum(head["W"][j][k] * v for k, v in f.items())) / t
                  for j in range(len(head["b"]))]
        out[name] = softmax(logits)
    return out

def fit_temperature(ckpt, rows):
    """Temperature scaling per head on val (calibration, AnyJev
    pattern): a head that is 99% confident and 20% right must
    have its confidence pulled down before any threshold audit."""
    import math as _m
    targets = {"choice": lambda r: LABELS.index(r["label"]),
               "noul": lambda r: r["is_command"],
               "score": lambda r: r["addressedness"]}
    temps = {}
    for name in ckpt["heads"]:
        best = (1e18, 1.0)
        for t in [0.5, 1, 1.5, 2, 3, 4, 6, 8, 12]:
            ckpt["temperature"] = {name: t}
            nll = 0.0
            for r in rows:
                p = predict_hash(ckpt, r["input"], r["state"])[name]
                nll -= _m.log(max(1e-12, p[targets[name](r)]))
            if nll < best[0]:
                best = (nll, t)
        temps[name] = best[1]
    ckpt["temperature"] = temps
    return temps

def evaluate(predict, rows):
    correct = noul_correct = 0; ece_bins = [[0, 0.0, 0] for _ in range(10)]
    for r in rows:
        p = predict(r)
        choice = p["choice"]; pred = LABELS[max(range(len(choice)), key=lambda i: choice[i])]
        ok = pred == r["label"]; correct += ok
        noul_correct += (p["noul"][1] >= 0.5) == bool(r["is_command"])
        conf = max(choice); b = min(9, int(conf * 10))
        ece_bins[b][0] += ok; ece_bins[b][1] += conf; ece_bins[b][2] += 1
    ece = sum(abs(c / n - s / n) * n for c, s, n in ece_bins if n) / max(1, len(rows))
    return {"n": len(rows), "choice_acc": correct / len(rows),
            "noul_acc": noul_correct / len(rows), "ece": ece}

BACKBONES = {
    # key: (HF id, origin, license, params) -- all US-origin,
    # permissive license, frozen. Small-but-mighty first.
    "deberta": ("microsoft/deberta-v3-large", "Microsoft (US)",
                "MIT", "435M encoder"),
    "granite350": ("ibm-granite/granite-4.0-350m-base",
                   "IBM (US)", "Apache-2.0", "352M decoder"),
    "olmo2": ("allenai/OLMo-2-0425-1B",
              "Allen Institute for AI, Seattle (US)",
              "Apache-2.0", "1.48B decoder"),
}

def train_backbone(rows, out, backbone="deberta", epochs=30,
                   val_rows=None,
                   local_files_only=False):
    """Frozen US backbone + trainable MLP heads (hub only).

    NOTE: from_pretrained downloads the base weights from
    Hugging Face unless local_files_only / a local cache is
    used -- that is a deliberate, operator-run fetch on the hub,
    never an app download. There is no real-backbone serving
    path yet: serve_shim.py serves the hash checkpoint only; a
    sidecar server is future work, so this trainer's output
    cannot be dialed by the app today."""
    import torch
    from transformers import AutoModel, AutoTokenizer
    name, origin, license_, params = BACKBONES[backbone]
    device = "cuda" if torch.cuda.is_available() else "cpu"
    print(backbone, name, origin, license_, params,
          "device:", device)
    tok = AutoTokenizer.from_pretrained(
        name, local_files_only=local_files_only)
    dtype = torch.bfloat16 if device == "cuda" else torch.float32
    model = AutoModel.from_pretrained(
        name, dtype=dtype,
        local_files_only=local_files_only).eval().to(device)
    for p in model.parameters():
        p.requires_grad = False
    @torch.no_grad()
    def embed(texts):
        enc = tok(texts, padding=True, truncation=True,
                  max_length=128,
                  return_tensors="pt").to(device)
        h = model(**enc).last_hidden_state
        mask = enc["attention_mask"].unsqueeze(-1)
        return ((h * mask).sum(1) / mask.sum(1)).float().cpu()
    def text_of(r):
        # Same coarse state the hash backbone sees, as text.
        st = r.get("state") or {}
        suffix = " ".join(f"[state {k}={bool(st[k])}]"
                          for k in ("polling", "simulated",
                                    "has_events") if k in st)
        return (r["input"] + " " + suffix).strip()
    def embed_rows(rs):
        return torch.cat([embed([text_of(r) for r in rs[i:i+32]])
                          for i in range(0, len(rs), 32)])
    X = embed_rows(rows)
    d = X.shape[1]
    heads = torch.nn.ModuleDict({
        n: torch.nn.Sequential(torch.nn.Linear(d, 256), torch.nn.GELU(),
                               torch.nn.Linear(256, k))
        for n, k in [("choice", len(LABELS)), ("noul", 2), ("score", 3)]})
    ys = {"choice": torch.tensor([LABELS.index(r["label"]) for r in rows]),
          "noul": torch.tensor([r["is_command"] for r in rows]),
          "score": torch.tensor([r["addressedness"] for r in rows])}
    opt = torch.optim.AdamW(heads.parameters(), lr=1e-3,
                            weight_decay=1e-4)
    g = torch.Generator().manual_seed(7)
    for _ in range(epochs):
        order = torch.randperm(len(rows), generator=g)
        for i in range(0, len(rows), 64):
            idx = order[i:i+64]
            opt.zero_grad()
            loss = sum(torch.nn.functional.cross_entropy(
                heads[n](X[idx]), ys[n][idx]) for n in heads)
            loss.backward(); opt.step()
    # Val metrics + per-head temperature (calibration audit
    # parity with the hash path); never actuate on train fit.
    metrics, temps = None, {}
    if val_rows:
        Xv = embed_rows(val_rows)
        targets = {"choice": [LABELS.index(r["label"])
                              for r in val_rows],
                   "noul": [r["is_command"] for r in val_rows],
                   "score": [r["addressedness"] for r in val_rows]}
        with torch.no_grad():
            logits = {n: heads[n](Xv) for n in heads}
        for n in heads:
            y = torch.tensor(targets[n])
            temps[n] = min(
                (0.5, 1, 1.5, 2, 3, 4, 6, 8, 12),
                key=lambda t: torch.nn.functional.cross_entropy(
                    logits[n] / t, y).item())
        counter = iter(range(len(val_rows)))
        def predict(r):
            i = next(counter)
            return {n: torch.softmax(logits[n][i] / temps[n],
                                     dim=-1).tolist()
                    for n in heads}
        metrics = evaluate(predict, val_rows)
        print("val", json.dumps(metrics), "temperature", temps)
    torch.save({"backbone": name, "backbone_key": backbone,
                "origin": origin, "license": license_,
                "labels": LABELS, "device": device,
                "pooling": "masked_mean", "max_length": 128,
                "dtype": str(dtype), "state_format": "text_suffix",
                "temperature": temps, "val_metrics": metrics,
                "heads": heads.state_dict()}, out)
    print("saved", out)

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--data", default=str(Path(__file__).parent / "data"))
    ap.add_argument("--out", default=str(Path(__file__).parent / "checkpoint.json"))
    ap.add_argument("--backbone",
                    choices=["hash", *BACKBONES], default="hash")
    ap.add_argument("--epochs", type=int, default=30)
    ap.add_argument("--local-files-only", action="store_true",
                    help="real backbone: never download weights; local cache only")
    a = ap.parse_args()
    train, val = load(f"{a.data}/train.jsonl"), load(f"{a.data}/val.jsonl")
    if a.backbone != "hash":
        train_backbone(train, a.out, backbone=a.backbone,
                       epochs=a.epochs, val_rows=val,
                       local_files_only=a.local_files_only); return
    ckpt = {"backbone": "hash-ngram", "dim": DIM, "labels": LABELS,
            "heads": train_hash(train, epochs=a.epochs)}
    print("temperature", fit_temperature(ckpt, val))
    Path(a.out).write_text(json.dumps(ckpt))
    metrics = evaluate(lambda r: predict_hash(ckpt, r["input"], r["state"]), val)
    print("val", json.dumps(metrics), "saved", a.out)

if __name__ == "__main__":
    main()
