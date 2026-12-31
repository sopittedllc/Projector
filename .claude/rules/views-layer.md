---
paths:
  - "Projector/Views/**/*.swift"
---

# Views

**Layer**: no CoreMIDI or CoreAudio. AVFoundation only for `AVPlayerLayer`.

**Before adding anything, read the parent view.** What already does this job there? Say whether the
change adds to it or replaces it. A suggestion banner once shipped beside a button that already did the same thing.

**Performance**
- View bodies are pure: no side effects, no sorting, no heavy work.
- No single-tap gestures inside scrolling content: they delay trackpad scrolling. No nested ScrollViews.
- `.drawingGroup()` for complex graphics such as waveforms.
- Never `.id()` on a view that loads asynchronously. It is destroyed on every change and never finishes
  loading; change `.frame()` instead.

**Layout**: `Spacing.*` and the constants in `LayoutConstants.swift`, never literal numbers (`scripts/ui-audit.sh`
finds them). Controls need edge padding, headers line up between panels, empty states are centred with
`.frame(maxWidth: .infinity)`. Icon-only controls need `.help()` and an accessibility label.

**After a change**: `scripts/qa.sh fast` with the hidden suites that cover it, then look at the screenshots.
Tell the user only what needs their eyes or hands.
