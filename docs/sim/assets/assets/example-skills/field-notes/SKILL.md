---
name: field-notes
description: Use when the operator asks about site field notes, local landmarks, gate routines, or anything in the bundled reference notes.
version: 1.0.0
author: Outride examples
license: GPL-3.0
triggers: [field notes, site notes, gate routine]
permissions:
  actions: [status, explain, chat]
  settings: []
  data: [references/]
  network: none
  code_exec: false
---

Answer from the bundled reference notes and cite them like
[field-notes: references/site-notes.md]. If the notes do not
cover the question, say so plainly instead of guessing —
local routines are exactly the kind of thing that must not
be invented. Read-only: never change settings or monitoring.
Replace the reference file with your own site notes before
sharing this pack; the example content is a template.
