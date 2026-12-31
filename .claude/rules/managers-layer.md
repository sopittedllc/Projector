---
paths:
  - "Projector/Managers/**/*.swift"
---

# Managers

- No SwiftUI imports.
- MIDI and transport state lives in Swift actors. Never process MIDI on `@MainActor`.
- Real-time callbacks never block, allocate or lock.
- Every `throws` call is handled. Public API has DocC comments.
- Changes to timecode, chase or transport need `scripts/qa.sh fast QA1Chase QA7Race QA8Flood QA9Stray25 QA10MidRoll`.
