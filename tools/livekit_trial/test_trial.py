import os
import unittest

from airgap_check import check
from engine import DeterministicEngine
from mint_token import mint


class EngineTest(unittest.TestCase):
    def test_consequential_needs_confirm(self):
        e = DeterministicEngine()
        r = e.handle("set sensitivity to 70")
        self.assertTrue(r.needs_confirm)
        self.assertFalse(r.executed)
        r2 = e.handle("confirm")
        self.assertFalse(r2.executed)  # trial: recorded, not applied
        self.assertEqual(r2.args["value"], 70)

    def test_cancel_changes_nothing(self):
        e = DeterministicEngine()
        e.handle("stop perimeter")
        self.assertIn("Cancelled", e.handle("cancel").text)

    def test_ambient_speech_no_action(self):
        e = DeterministicEngine()
        r = e.handle("the sensitivity of this thing is crazy")
        self.assertIsNone(r.action)
        self.assertFalse(r.executed)

    def test_status_read_only(self):
        self.assertTrue(DeterministicEngine().handle("status").executed)


class TokenTest(unittest.TestCase):
    def test_mint_shape(self):
        t = mint("k", "s" * 32, "eud-1", "outride-trial")
        self.assertEqual(t.count("."), 2)


class AirgapTest(unittest.TestCase):
    def test_config_clean(self):
        os.environ["LIVEKIT_URL"] = "ws://192.168.1.50:7880"
        self.assertEqual(check(), [])

    def test_public_url_rejected(self):
        os.environ["LIVEKIT_URL"] = "ws://8.8.8.8:7880"
        self.assertTrue(check())


if __name__ == "__main__":
    unittest.main()
