---
name: projector-per-frame-rerender-is-load-bearing
description: ContentView (@StateObject) and TimelineAccordionView (@ObservedObject) observe PlaybackEngine, so the "isolated" timeline re-renders every frame, and MultiTrackTimelineView depends on that by accident.
metadata:
  type: project
---

As of 2026-12-29: `MultiTrackTimelineView` declares `let playbackEngine` ("NOT observed")
so only `PlayheadView` re-renders per frame. But `ContentView` (`@StateObject playbackEngine`)
and `TimelineAccordionView` (`@ObservedObject playbackEngine`, only passes it through)
subscribe to every `@Published` change, so the whole chain re-evaluates at frame rate.

**Why it matters:** `MultiTrackTimelineView` reads `playbackEngine.currentFrame` in its body and
uses `.onChangeCompat(of: playbackEngine.currentFrame)` for `scrollPlayheadIntoViewIfNeeded()` and
`updateActiveAudioClipIds()`, and bakes `isEditingText` into `.onTimelineKey(isEnabled:)`. These only
work because the parent re-renders; a naive "stop observing in the parent" perf fix would silently
break playhead follow. Fix both together.

**How to apply:** when reviewing any perf change to these views, check those three dependencies.
