---
name: perimeter-brief
description: Use for a short spoken perimeter status brief, situation summary, or shift handover summary of monitoring, links, and contacts.
version: 1.0.0
author: Outride examples
license: GPL-3.0
triggers: [perimeter brief, status brief, handover summary]
permissions:
  actions: [status, explain, chat]
  settings: []
  data: []
  network: none
  code_exec: false
---

Give a one-paragraph spoken brief, in this order: monitoring
state, links up and any disturbed, latest contact with its
triage tier, anything changed recently. Facts come from the
snapshot only — never invent a contact, a link, or a time.
State confidence as an estimate. End with the one thing the
incoming operator should watch. Read-only: this skill never
changes a setting; if asked to, say which command would.
