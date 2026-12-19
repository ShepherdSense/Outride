import json, sys, threading, unittest, urllib.request
from http.server import HTTPServer
from pathlib import Path
sys.path.insert(0, str(Path(__file__).parent))
from common import LABELS, explicit_intent, offered_candidates
from train_head import predict_hash, train_hash
from serve_shim import Shim, make_handler, validate_bind_host
from audit_calibration import audit_shadow_log, threshold_sweep
import tempfile

ROWS = [
    {"input": "quiet it down a little", "label": "sensitivity_down",
     "is_command": 1, "addressedness": 2, "state": {"polling": True}},
    {"input": "cooper buddy hold on", "label": "none_of_these",
     "is_command": 0, "addressedness": 0, "state": {"polling": True}},
    {"input": "how are the links looking", "label": "status",
     "is_command": 1, "addressedness": 2, "state": {"polling": True}},
] * 20

class JevTrialTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.ckpt = {"backbone": "hash-ngram", "labels": LABELS,
                    "heads": train_hash(ROWS, epochs=15)}
        cls.tmp = tempfile.mkdtemp()
        cls.path = f"{cls.tmp}/checkpoint.json"
        Path(cls.path).write_text(json.dumps(cls.ckpt))

    def test_labels_exclude_forbidden(self):
        self.assertNotIn("run_dart", LABELS)
        self.assertFalse(any("trusted" in l or "arcgis" in l for l in LABELS))

    def test_shim_renormalizes_over_offered_only(self):
        shim = Shim(self.path)
        out = shim.decide({"state": {"input": "quiet it down"},
            "questions": {"intent": {"type": "choice", "instructions": "x",
                "criteria": {"status": "s", "none_of_these": "n"}},
                "is_command": {"type": "noul", "instructions": "x",
                "criteria": {"true": "t", "false": "f"}}}})
        probs = out["answers"]["intent"]["probabilities"]
        self.assertEqual(set(probs), {"status", "none_of_these"})
        self.assertAlmostEqual(sum(probs.values()), 1.0)

    def test_http_round_trip(self):
        srv = HTTPServer(("127.0.0.1", 0), make_handler(Shim(self.path)))
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        url = f"http://127.0.0.1:{srv.server_port}/v1/systemone"
        body = urllib.request.urlopen(urllib.request.Request(url,
            data=json.dumps({"state": {"input": "how are the links"},
                "questions": {"intent": {"type": "choice",
                    "instructions": "x",
                    "criteria": {"status": "s", "help": "h"}}}}).encode(),
            headers={"content-type": "application/json"})).read()
        self.assertIn(json.loads(body)["answers"]["intent"]["choice"],
                      {"status", "help"})
        srv.shutdown()

    def test_shadow_log_audit_asserts_never_executed(self):
        p = f"{self.tmp}/shadow.jsonl"
        Path(p).write_text(json.dumps(
            {"verdict": "shadow_would_act", "would_execute": False}) + "\n")
        self.assertTrue(audit_shadow_log(p)["would_execute_all_false"])
        Path(p).write_text(json.dumps(
            {"verdict": "x", "would_execute": True}) + "\n")
        with self.assertRaises(AssertionError):
            audit_shadow_log(p)

    def test_threshold_sweep_shape(self):
        out = threshold_sweep(
            lambda r: predict_hash(self.ckpt, r["input"], r["state"]), ROWS)
        self.assertIn("precision", out)

    def test_bind_host_lan_only(self):
        for ok in ("127.0.0.1", "192.168.1.50", "10.0.0.5",
                   "172.16.0.9", "hub.local", "localhost"):
            self.assertEqual(validate_bind_host(ok), ok)
        for bad in ("0.0.0.0", "8.8.8.8", "172.32.0.1",
                    "192.168.999.1", "example.com", ""):
            with self.assertRaises(SystemExit, msg=bad):
                validate_bind_host(bad)

    def test_offered_candidates_from_input_not_label(self):
        # Whole-word naming: "scotch" offers no CoT settings and
        # "phone" does not offer tile 1:1 (substring "one");
        # phone-tier is legitimately named by the word phone.
        self.assertNotIn("set_tile_one_to_one_on",
                         offered_candidates("phone home"))
        self.assertTrue(all(not c.startswith("set_")
                            for c in offered_candidates("scotch tape")))
        named = offered_candidates("kill the cot emit thing")
        self.assertIn("set_cot_emit_enabled_off", named)
        self.assertNotIn("set_simulated_mode_off", named)
        self.assertLessEqual(len(named), 24)

    def test_explicit_intent_gate(self):
        self.assertFalse(explicit_intent(
            "sensitivity_down", "the sensitivity of this chili"))
        self.assertTrue(explicit_intent(
            "sensitivity_down", "quiet it down a little"))
        self.assertTrue(explicit_intent(
            "set_cot_emit_enabled_off", "kill the cot emit thing"))
        self.assertTrue(explicit_intent("status", "anything"))

if __name__ == "__main__":
    unittest.main()