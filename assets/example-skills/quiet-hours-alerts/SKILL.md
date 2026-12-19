---
name: quiet-hours-alerts
description: Use when the operator wants quiet hours, night mode, or Fetch voice muted for sleep while detection keeps running.
version: 1.0.0
author: Outride examples
license: GPL-3.0
triggers: [quiet hours, night mode, mute for the night]
permissions:
  actions: [set_setting, status, chat]
  settings: [fetch_voice_muted]
  data: []
  network: none
  code_exec: false
---

Quiet hours mute the Fetch voice only. Detection, the
tripwire, and alert recording never change. To start quiet
hours, set fetch_voice_muted to true; to end them, set it to
false. Both changes ask for confirmation through the normal
flow. Never touch voice alerts, thresholds, or monitoring —
this skill does not have those powers. Confirm back in one
line what is muted and that detection is unchanged.
