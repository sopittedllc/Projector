# QC fixes plan

**Status: IMPLEMENTED, shipped in 2026.12.30; the user's runtime check is still owed.** Approved by the user on 2026-12-29 ("fix everything"), after docs/audits/2026-12-29-full-qc-audit.md.

Three packages with disjoint files. Line numbers drift; find code by name. Read the audit entry for each item.
Rules for all: no scope beyond the items; named constants; DocC; comments say why; never weaken an existing test;
every behavioural fix gets a unit test where one is possible. No client names or titles anywhere.
Read the existing comments around code you change: many guard against bugs already fixed once.

## Package 1: playback and sync

Files: `Managers/PlaybackEngine.swift`, `Models/Timeline/TimelineConfig.swift`, `Managers/MIDISyncActor.swift`,
`ViewModels/MIDISyncViewModel.swift`, `Views/ContentView+Setup.swift`, `Managers/AudioOutputManager.swift`, their tests.

1. **Every timecode treated as a locate (the user's reported bug).** Drop/non-drop mismatch puts MIDIKit's receiver in
   `.incompatibleFrameRate`; that maps to `setMTCSynced(false)`, so the `$mtcTimecode` sink calls `seekToTimecode` for
   every reading (every 50 ms). Fix: running timecode received while incompatible must not move the playhead or picture.
   Hold where it is and leave the existing mismatch warning visible. Local transport must stay usable: incompatible
   running timecode must not count as external control. A genuine Full Frame / MMC locate still seeks once.
   Extract the sink's decision into a small testable function.
   Beware ordering: the first timecode can be published before or after the state changes to incompatible; neither
   order may produce a seek from running quarter-frames. Distinguish Full Frame from quarter-frame at the source
   (MIDIKit's callback passes the message type) instead of inferring it from `isMTCSynced`. Full Frame already raises a
   `.locate` command, so the sink may not need to seek at all; check that Full Frame still works when the raw parser
   path is the only one, then remove the inference.
2. **Rate conversion (A4).** `TimelineConfig.frame(for:)` must map a timecode at another rate by clock address: same
   h:m:s, frames scaled by the ratio of nominal frame counts (25 -> 24, 24 -> 48, 30 -> 60), clamped validly, including
   drop-frame project rates. Same nominal count (23.976/24, 29.97/30) keeps the frame number. Same rate: unchanged result.
   Accept: 01:00:00:00@25 in the default 24 fps project is frame 240; out-of-range timecode still gives negative / past-end.
3. **Frozen first frame (A1).** Timecode reaching a reel whose hold had no scheduled start must seek and roll as when
   leaving a gap. Lock arriving during an unscheduled hold must not start picture before timecode reaches the reel.
   Do not hold at all when an audio clip overlaps the pre-roll span: treat it as a gap so that audio plays.
4. **Late picture on a reel that has to load.** After loading under rolling MTC, picture settles 2 frames behind for good.
   Keep the last trustworthy pairing of timeline frame and host time (the chase lock provides one, even when it could not
   be scheduled) and start with `setRate(_:time:atHostTime:)` projected from it, once the item is `.readyToPlay` and the
   transport is rolling. Invalidate the pairing on locate, dropout, stop, discontinuity, project unload. Also stop
   `syncToMTC` spawning a new load Task per reading while one for that reel is in flight, and seek to the current target
   when the load finishes rather than the one captured at the start.
   Accept: within 1 frame of timecode after 1 s.
5. **Late clip starts (A2).** A clip starting during playback must play from its first sample, within 1 frame of its start.
   Load clips starting within a short look-ahead without playing them, and start each with `play(at:)` for the host time
   its start frame falls on (from the player clock locally, from the pairing in 4 under MTC, from the gap clock in a gap).
   Pause, stop, seek, park and mix changes must cancel or preserve pre-scheduled starts correctly; `syncAudioClips` must
   not discard upcoming players, nor reschedule one waiting to start. Per-frame cost must stay trivial.
6. **Audio past picture under MTC (A3).** Entering a gap must keep clips that still cover the playhead, and clips starting
   inside a gap must start. Parking must still silence everything.
7. **Double playback (A9).** A load superseded by `invalidateAudioClip` must be discarded when it completes.
8. **Stale coalesced seek.** `seekWithinReel` replays a pending seek against the reel of the seek that finished; if the
   reel changed, it is dropped. Remember the pending seek's own reel, resume flag, and completion semantics.
9. **Default output device (A6).** With System Default selected, follow changes of the default device. When a chosen
   device disappears or returns, re-resolve. Do not reconfigure when the resolved device is unchanged.
10. **MMC Stop (A7)** stops in place (`pause()`), not at the timeline head.
11. **MIDI hot-plug.** The observed notification is never posted; use MIDIKit's setup-change handler (verify its API in the
    checkout) so a device connected later appears, and a selected one reconnects.
12. `MIDISyncViewModel` assigns only properties whose value changed.

Audit A8 (200 ms drift threshold) stays: the MTC sink's own jitter makes a tighter one cause restarts.

## Package 2: project data and media

Files: `Models/ProjectDocument.swift`, `Models/Timeline/AudioClip.swift`, `Managers/{TimelineManager,ProjectMediaLibrary,
ProjectPersistenceService,MediaOptimizationService,EmbeddedTimecodeService,MissingFileResolutionService,
AudioTrackExtractor,TemporaryAudioFiles}.swift`, `Contracts/EmbeddedTimecodeServiceProtocol.swift`,
`Coordinators/MediaCopyInCoordinator.swift`, `ViewModels/OptimizationViewModel.swift`,
`Views/ContentView+{Helpers,FileHandling,Timeline}.swift`, their tests.

1. **Extracted tracks (A5, B5).** Clips on track 2+ whose extracted file is missing are re-extracted after opening a
   project, relinking, and undo. This must not mark the project changed. Failures are logged and shown, not silent.
   Check reader/writer status so a truncated extraction is a failure.
2. **New after a failed save (B1).** Only reset when the save succeeded. An existing project whose save failed must not
   fall through to Save As.
3. **Undo of Remove Media Items (B2)** must reach the document's copy of the library.
4. **Undo and repointed files (B3).** Add `TimelineManager.restoreTimeline(_:)` for undo: it restores the snapshot but keeps
   file repoints made since (optimize, copy-in, relink), and use it in your files. `MultiTrackTimelineView`'s undo is
   switched to it by the coordinator afterwards. Reset the record on project change.
5. **File > New** must not leave the empty project marked as changed.
6. **Cancelled Optimize** keeps results already finished, and Cancel is not reported as an error.
7. **Relinking** one missing file updates every reference to that path.
8. **Free-space check** uses the output's volume.
9. **WAV/BWF timecode** placed from exact seconds on the project's grid, not via a 24 fps grid. OriginationTime is wall-clock
   creation time, not a position: do not use it as timecode.
10. **Changing project frame rate** removes the removed reels' linked audio and owned lanes too, as deleting a reel does.
11. `MediaCopyInCoordinator`: ids attached to the in-flight job survive a Save As.
12. An import still running when another project is opened must not land in the new one.
13. Deleting a reel cleans up its extracted files without breaking undo (item 1 makes re-extraction possible).

Not included: whether Optimize should convert WAV stems (B6), which is a product decision.

## Package 3: app shell and views

Files: `ProjectorApp.swift`, `Coordinators/AlertCoordinator.swift`, `Utilities/KeyPressCompat.swift`,
`Views/ContentView.swift`, `Views/Timeline/MultiTrackTimelineView.swift`, `Views/FloatingVideoPanel.swift`,
`Views/FileManager/FileManagerView.swift`, their tests.

1. **Quit/close > Save on an untitled project (B4).** Quit or close continues only after a save actually succeeded;
   cancelling the Save sheet cancels the quit/close. No fixed delays. Do not break the Sparkle relaunch path.
2. **Second Save sheet.** Save commands do nothing while a Save sheet is up or queued.
3. **Edit menu.** In a text field, Undo/Redo/Cut/Copy/Paste/Delete/Select All act on the text. Otherwise they reach the
   existing timeline / media-panel handlers, which today nothing posts to. Verify those handlers work and are not both
   triggered at once.
4. **Text-field keys.** Space, Return, Escape and arrows typed in a text field never reach the transport, including when
   playback is stopped. Evaluate focus when the key arrives, not when the view body ran.
5. **First save re-frames the timeline** (uncommitted zoom work). Saved UI state is applied only when a project is opened
   or created, not when the current one gets a file URL by saving.
6. Menu Save must not beep on success.
7. `PlayerPresentationTests.testFullScreenUsesSourceDisplayAndClosesWithoutCreatingPopOut` fails with two displays
   attached. Find out why; fix the app if it is wrong, the test if the test is.

Not included: per-frame re-evaluation of the main window (A10), whose cost has not been measured, and literal paddings.
