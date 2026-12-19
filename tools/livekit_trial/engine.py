"""Deterministic engine core for the LiveKit trial.

This occupies the LLM slot: transcript in, reply + optional action out.
Consequential actions never execute on first mention — they return a
confirmation prompt and only execute after an explicit confirm utterance.
No model, no network, no ambient-speech setting changes: a command must
match a known pattern exactly enough to name its target.
"""
from __future__ import annotations

import re
import time
from dataclasses import dataclass, field

CONSEQUENTIAL = {"set_sensitivity", "start_perimeter", "stop_perimeter",
                 "set_alert_volume"}
READ_ONLY = {"status", "contacts", "help"}


@dataclass
class Reply:
    text: str
    action: str | None = None
    args: dict = field(default_factory=dict)
    needs_confirm: bool = False
    executed: bool = False


class DeterministicEngine:
    def __init__(self, confirm_ttl_s: float = 30.0) -> None:
        self._pending: Reply | None = None
        self._pending_at = 0.0
        self._pending_speaker: str | None = None
        self._ttl = confirm_ttl_s

    def handle(self, transcript: str, speaker: str | None = None) -> Reply:
        t = " ".join(transcript.strip().lower().strip(' .!?').split())
        if self._pending is not None and time.monotonic() - self._pending_at > self._ttl:
            self._pending = None
            return Reply('That confirmation expired. Nothing changed.')
        if self._pending is not None:
            if t in {"confirm", "yes confirm", "confirmed"} and speaker == self._pending_speaker:
                p, self._pending = self._pending, None
                # Trial scaffold: confirmed intent is recorded, NOT yet
                # applied to Outride settings. Say so plainly.
                return Reply(f"Confirmed (trial: not yet applied to "
                             f"Outride). {p.text}", p.action, p.args,
                             executed=False)
            if t in {"cancel", "no", "never mind", "abort"}:
                self._pending = None
                return Reply("Cancelled. Nothing changed.")
            return Reply("I have a pending change. Say confirm or cancel.")
        m = re.fullmatch(r"set sensitivity (?:to )?(\d{1,3})", t)
        if m:
            v = int(m.group(1))
            if not 0 <= v <= 100:
                return Reply('Sensitivity must be between 0 and 100.')
            return self._gate(Reply(f'Set sensitivity to {v}?',
                'set_sensitivity', {'value': v}), speaker)
        if t in {"start perimeter", "start monitoring"}:
            return self._gate(Reply("Start perimeter monitoring?", "start_perimeter"), speaker)
        if t in {"stop perimeter", "stop monitoring"}:
            return self._gate(Reply("Stop perimeter monitoring?", "stop_perimeter"), speaker)
        if t in {"status", "what is your status", "report status"}:
            return Reply("Outride running. Deterministic engine online.",
                         "status", executed=True)
        if t in {"help", "what can you do"}:
            return Reply("Say status, or set sensitivity to a number. "
                         "Changes always ask you to confirm first.",
                         "help", executed=True)
        return Reply("I don't have a way to act on that yet.")

    def _gate(self, reply: Reply, speaker: str | None = None) -> Reply:
        if reply.action in CONSEQUENTIAL:
            reply.needs_confirm = True
            self._pending = reply
            self._pending_at = time.monotonic()
            self._pending_speaker = speaker
        else:
            reply.executed = True
        return reply
