"""Generate labeled training data from the parser corpus + sim states.

Labels come from intent templates (paraphrases the deterministic
parser does NOT already catch -- the decider only ever sees
ParsedUnknown), ambient-speech negatives, and randomized coarse
sim states. Split is by template family: held-out phrasings land
in test, so test accuracy measures paraphrase generalization,
not template memorization. Synthetic data: see README limits.
"""
import argparse, hashlib, json, random, re, sys
from pathlib import Path
sys.path.insert(0, str(Path(__file__).parent))
from common import BOOL_SETTINGS, EXCLUDED_SETTINGS, LABELS

# intent -> paraphrase templates ({s}=setting words). Deliberately
# NOT the exact phrases the rule parser handles.
TEMPLATES = {
 "status": ["how are the links looking", "whats the picture right now",
   "anything going on out there", "give me the rundown",
   "how we looking", "how are things out on the mesh", "sitrep on the mesh"],
 "camera_status": ["whats that camera seeing", "hows the eye doing",
   "what is the camera picking up", "camera check"],
 "autopilot_report": ["been tuning things behind my back",
   "autopilot been busy lately", "did you tune anything yourself"],
 "help": ["what all can i say to you", "remind me of the commands",
   "how do i talk to this thing"],
 "explain_alert": ["that last trip what set it off", "why did that trip",
   "walk me through that last trip", "what does that verdict mean"],
 "explain_capabilities": ["where do your abilities end",
   "where does your ability end", "what cant you do"],
 "start_monitoring": ["lets get watching", "fire it up and watch",
   "begin watching the links", "get the tripwire going"],
 "stop_monitoring": ["wind things down", "lets call it a day on the watch",
   "shut the watch down", "we are done monitoring for now"],
 "sensitivity_up": ["make it jumpier", "i want it catching more",
   "tighten it up a notch", "catch the faint ones too", "alert me more"],
 "sensitivity_down": ["quiet it down a little", "its too jumpy",
   "calm it down", "fewer alerts please", "ignore the faint ones"],
 "undo": ["take that back", "revert that last change", "undo that please"],
 "speak_test": ["say something so i can hear you", "voice check please",
   "test your voice"],
 "view_all": ["show me everything again", "unfilter the view",
   "bring back all the tracks"],
 # Ambient speech: talking to Cooper / Courtney / the printer /
 # the room. Label none_of_these, is_command=0, addressedness=0.
 "none_of_these": ["cooper buddy hold on", "not you im talking to the printer",
   "this chili needs more salt", "courtney did you see my keys",
   "oh my gosh stop doing this", "the sensitivity of this recipe is tricky",
   "whats the weather doing tomorrow", "hold on buddy not yet",
   "that dog is something else", "turn the tv down would you",
   "i need to stop at the store later", "start the truck its cold out"],
}
# Non-canonical forms only: "switch X on" / "turn X off" are
# already caught by the rule parser, so the decider would never
# see them in the app and training on them would lie about the
# input distribution. (Review 2026-12-15: base templates above
# were each checked against ChatIntentParser and the 9 it
# already caught were replaced; setting forms use the same
# non-canonical style.)
SETTING_TEMPLATES = [
    ("kill the {s} thing", "off"), ("bring {s} back", "on"),
    ("can we do without {s}", "off"),
    ("miss having {s} around", "on"),
    ("{s} is bugging me lose it", "off"),
    ("wish {s} was running again", "on"),
]

def dart_bool_settings(repo):
    src = (Path(repo) / "lib/services/chat_harness.dart").read_text()
    specs = re.findall(r"'([a-z0-9_]+)':\s*ChatSettingSpec\(\s*label: '([^']+)', type: '(\w+)'", src)
    return {k: label for k, label, t in specs if t == "bool"}, {k for k, _, _ in specs}

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--repo", default=str(Path(__file__).resolve().parents[2]))
    ap.add_argument("--out", default=str(Path(__file__).parent / "data"))
    ap.add_argument("--per-template", type=int, default=40)
    ap.add_argument("--seed", type=int, default=7)
    a = ap.parse_args()
    rng = random.Random(a.seed)
    bool_specs, all_specs = dart_bool_settings(a.repo)
    offered = set(bool_specs) - EXCLUDED_SETTINGS
    if offered != set(BOOL_SETTINGS):
        sys.exit(f"BOOL_SETTINGS drift vs Dart specs: {sorted(offered ^ set(BOOL_SETTINGS))}")
    rows = []
    def add(text, label, family):
        ambient = label == "none_of_these"
        rows.append({
            "input": text, "label": label, "family": family,
            "is_command": 0 if ambient else 1,
            "addressedness": 0 if ambient else rng.choice([1, 2, 2]),
            "state": {"polling": rng.random() < 0.8,
                      "simulated": rng.random() < 0.3,
                      "drivers": rng.randint(0, 4),
                      "links": rng.randint(0, 12),
                      "disturbed_links": rng.randint(0, 3),
                      "has_events": rng.random() < 0.5},
        })
    prefixes = ["", "hey ", "outride ", "please ", "uh "]
    for label, temps in TEMPLATES.items():
        for ti, t in enumerate(temps):
            for _ in range(a.per_template):
                add(rng.choice(prefixes) + t, label, f"{label}:{ti}")
    # Words the operator would say. "remote id" itself is caught
    # by the parser's cooperative-explain route, so those two
    # settings are named by a word that still offers the
    # candidate in-app (remote / sentinel) without tripping it.
    word_overrides = {"remote_id_enabled": "remote receiver",
                      "remote_id_sentinel_enabled": "sentinel receiver"}
    for key in BOOL_SETTINGS:
        words = word_overrides.get(
            key, key.replace("_enabled", "").replace("_", " "))
        for ti, (t, fixed) in enumerate(SETTING_TEMPLATES):
            for _ in range(a.per_template // 2):
                d = fixed or rng.choice(["on", "off"])
                add(t.format(s=words, d=d), f"set_{key}_{d}", f"setting:{ti}")
    rng.shuffle(rows)
    # Hold out whole template families (~20%) for test.
    families = sorted({r["family"] for r in rows})
    bucket = lambda f: int(hashlib.md5(f"{a.seed}:{f}".encode()).hexdigest(), 16) % 5
    test_fams = {f for f in families if bucket(f) == 0}
    val_fams = {f for f in families if bucket(f) == 1}
    splits = {"train": [], "val": [], "test": []}
    for r in rows:
        if r["family"] in test_fams:
            splits["test"].append(r)
        elif r["family"] in val_fams:
            splits["val"].append(r)
        else:
            splits["train"].append(r)
    out = Path(a.out); out.mkdir(parents=True, exist_ok=True)
    for name, part in splits.items():
        with open(out / f"{name}.jsonl", "w") as f:
            for r in part:
                f.write(json.dumps(r) + "\n")
        print(name, len(part))
    print("labels", len(LABELS), "test families", len(test_fams))

if __name__ == "__main__":
    main()
