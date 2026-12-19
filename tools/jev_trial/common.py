"""Shared label space + featurization for the Jev shadow trial.

Mirrors lib/services/chat_decider.dart candidate ids. The head is
trained over the FULL label space; the shim renormalizes over
whichever candidates the app actually offered for that turn, so
excluded actions (run_dart, chat, secret/trust settings) can
never be returned -- they are not labels and not candidates.
"""
import hashlib, re

BASE_LABELS = [
    "none_of_these", "status", "camera_status", "autopilot_report",
    "help", "explain_alert", "explain_capabilities",
    "start_monitoring", "stop_monitoring", "sensitivity_up",
    "sensitivity_down", "undo", "speak_test", "view_all",
]

# Bool settings the decider may be offered (mirror of Dart:
# bool-only, minus jevDeciderExcludedSettings). Kept in sync by
# generate_data.py, which parses chat_harness.dart and fails if
# this list drifts from the Dart specs.
BOOL_SETTINGS = [
    "alerts_enabled", "fetch_voice_enabled", "fetch_voice_muted",
    "fetch_notifications_enabled", "wifi_vision",
    "auto_connect_silvus_usb", "remote_id_enabled",
    "cot_emit_enabled", "cot_listen_enabled", "zmeta_enabled",
    "cloudflare_auto", "cot_emit_use_multicast", "tile_one_to_one",
    "live_gps_follow", "phone_tier_enabled",
    "device_signatures_enabled", "zmeta_cloudflare_auto",
    "zmeta_heartbeat_enabled", "aryaos_enabled", "sparrow_enabled",
    "airspace_enabled", "remote_id_sentinel_enabled",
    "ados_enabled", "mayara_enabled", "sdr_auto_station",
]
EXCLUDED_SETTINGS = {
    "arcgis_api_key", "trusted_sources", "friendly_serials",
    "zmeta_ingest_url", "zmeta_ingest_fp", "zmeta_joined_platform_id",
    "zerotier_network_id", "zerotier_node_id", "zerotier_ip",
    "zmeta_target_zt", "radio_ip", "subnet", "simulated_mode",
}
LABELS = BASE_LABELS + [
    f"set_{s}_{d}" for s in BOOL_SETTINGS for d in ("on", "off")
]
assert not any(any(x in lab for x in EXCLUDED_SETTINGS) for lab in LABELS)
assert "run_dart" not in LABELS and "chat" not in LABELS

DIM = 4096  # hashed n-gram buckets (hash backbone / smoke path)

def tokens(text):
    return re.findall(r"[a-z0-9']+", text.lower())

def featurize(text, state=None):
    """Sparse hashed unigram+bigram features {index: value}."""
    toks = tokens(text)
    grams = toks + [f"{a} {b}" for a, b in zip(toks, toks[1:])]
    if state:
        # Coarse sim/app state as categorical features only.
        for k in ("polling", "simulated", "has_events"):
            if k in state:
                grams.append(f"state:{k}={bool(state[k])}")
    feats = {}
    for g in grams:
        h = int(hashlib.md5(g.encode()).hexdigest()[:8], 16) % DIM
        feats[h] = feats.get(h, 0.0) + 1.0
    n = max(1.0, sum(v * v for v in feats.values()) ** 0.5)
    return {k: v / n for k, v in feats.items()}


_GENERIC = {"enabled", "disabled", "auto", "mode"}

def offered_candidates(text):
    """Mirror of Dart jevDeciderCandidates: base intents plus
    on/off for bool settings whose name word the operator
    actually said (whole-word), capped at 24 total. The audit
    must score what the app would offer, derived from the
    input -- never from the true label."""
    words = set(tokens(text))
    out = list(BASE_LABELS)
    for key in BOOL_SETTINGS:
        if len(out) >= 24:
            break
        toks = [t for t in key.split("_")
                if len(t) >= 3 and t not in _GENERIC]
        if not any(t in words for t in toks):
            continue
        out += [f"set_{key}_on", f"set_{key}_off"]
    return out

_SENSITIVITY_PHRASES = [
    "quiet it", "quieter", "less jumpy", "more jumpy", "too jumpy",
    "calm it down", "alert less", "alert more", "fewer alerts",
    "more alerts", "more sensitive", "less sensitive",
    "sensitivity up", "sensitivity down",
]

def explicit_intent(label, text):
    """Mirror of Dart jevSettingActionHasExplicitIntent for the
    labels that have a gate (sensitivity steps, set_setting);
    other intents pass by design -- the gate exists to stop
    ambient speech changing settings, not to block paraphrases
    of read-only/report intents. Shadow-only either way."""
    t = text.lower()
    if label in ("sensitivity_up", "sensitivity_down"):
        # Dart: sensitivity up/down/higher/lower, a change-verb
        # near "sensitiv", less/more/too sensitive, or a phrase.
        # Bare "sensitivity of this chili" does NOT pass.
        return (any(ph in t for ph in _SENSITIVITY_PHRASES)
                or re.search(r"sensitiv\w*\s+(up|down|higher|lower)", t)
                or re.search(r"(turn|set|make|raise|lower|increase|"
                             r"decrease|adjust|change)[^.]{0,24}sensitiv", t)
                is not None)
    if label.startswith("set_"):
        key = label[4:].rsplit("_", 1)[0]
        words = [w for w in key.split("_") if len(w) > 2]
        return (any(w in t for w in words)
                or any(w in t for w in ("setting", "settings", "alert")))
    return True
