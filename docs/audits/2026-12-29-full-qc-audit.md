# Full QC audit, 2026-12-29

> **Update, same day:** the findings below are fixed and shipped in 2026.12.30, except the ones listed under
> "Left open". The user's symptom ("the playhead would seek its way to current timecode") matches drop-frame timecode
> into a non-drop project, reproduced with a real `MTCReceiver`: see A4. The failing full-screen test was a fault in the
> test, not the app. Found while fixing:
>
> - A reel that had to load under rolling timecode stayed about 2 frames late. Fixed.
> - A WAV's BWF stamp counts real samples, but was converted at 24 per second in NTSC projects: a stem stamped
>   01:00:00:00 landed 3.6 s late at 23.976. In the shipped build too. Fixed.
>
> **Left open:** WAV stems become AAC when optimized (product decision); the 200 ms audio drift threshold; the main
> window re-evaluating per frame (cost unmeasured); literal paddings; scrubbing is not blocked while a DAW drives;
> timeline Cut/Copy/Paste (ignored, as before: there is no real clipboard).
> **Not tested:** a real DAW, MIDI hot-plug, audio device change, any UI by hand.

Scope: `main` at 452619f (same as GitHub, same as the installed 2026.12.01.1) plus the uncommitted
2026-12-01 work (pre-roll hold, saved timeline zoom). No app code was changed.

Evidence levels:
- **Reproduced**: a test drove the real `PlaybackEngine` and failed. Code is at the end of this file.
- **Read**: the code path was checked by the main session, not run.
- **Reported**: found by a clare review; not independently checked.

## Test suite

614 tests on the working tree: 612 passed, 1 skipped, 1 failed.
`PlayerPresentationTests.testFullScreenUsesSourceDisplayAndClosesWithoutCreatingPopOut` compared two
different displays (two were attached). Not diagnosed: app bug or test setup.

`xcode-select` points at CommandLineTools, so `xcodebuild` (and `scripts/build-release.sh`) fails unless
`DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer` is set.

Not done: no runtime product test (cecilia), no real DAW, no hardware changes.

## A. Playback

| # | Problem | Where | In shipped app | Evidence |
|---|---|---|---|---|
| A1 | Picture freezes on the reel's first frame when timecode rolls in from more than 10 s ahead of the loaded reel. The hold branch clears `isInGap`, so the "leaving gap" seek+play never fires. | `PlaybackEngine.swift` `syncToMTC` pre-roll hold branch | No, uncommitted only | Reproduced; HEAD passes |
| A2 | Audio clips that begin during playback start up to 30 frames late with their head missing (placed at 40, started at 62). `syncAudioClips` runs every 30 frames with no look-ahead. | `handleTimeUpdate` | Yes | Reproduced |
| A3 | Under MTC, audio stops when picture ends, and audio-only stretches never start. The gap branch syncs audio only on a jump. | `syncToMTC` gap branch | Yes | Reproduced |
| A4 | Timecode at another rate maps to the wrong place: 01:00:00:00 at 25 fps on a 24 fps project lands at frame 3840 instead of 240. Rates that count differently (drop-frame against non-drop) are worse: every reading arrives as a locate, a seek every 50 ms. Locates are parsed at 24/25/29.97d/30, so 48/50/60 fps projects are exposed too. | `TimelineConfig.frame(for:)`, `ContentView+Setup.swift` timecode sink, `MIDISyncActor` locate parsing | Yes | Conversion reproduced; repeated seeks Read |
| A5 | Audio tracks 2+ of a multi-track video live only in the temp folder and are never re-extracted. Once the file is gone the lane is silent, with no error. | `AudioTrackExtractor`, `AudioClip.init(from:)`, `loadAudioClip` | Yes | Read |
| A6 | With "System Default" output, the engine pins whichever device was default at launch. Changing the default or unplugging is not followed until wake or a manual choice. | `updateAudioOutputDeviceSettings`, `AudioOutputManager` listener | Yes | Read |
| A7 | MMC Stop returns to the timeline start instead of stopping in place. Only affects DAWs that send MMC Stop. | `ContentView+Setup.swift:20`, `PlaybackEngine.stop()` | Yes | Read |
| A8 | Lip-sync offsets under 200 ms are never corrected while rolling. | `syncAudioPlayer` | Yes | Read |
| A9 | A clip invalidated while its first load is in flight can play twice, and the extra copy survives Pause. | `loadAudioClip`, `invalidateAudioClip` | Yes | Read |
| A10 | Main window and timeline re-evaluate on every frame. Playhead auto-follow depends on this, so both must change together. | `ContentView.swift:12`, `TimelineAccordionView.swift:22`, `MultiTrackTimelineView.swift:467` | Yes | Reported, cost not measured |

Checked and fine: crossing from one reel to the next under MTC (picture stayed within 2 frames);
reels whose rate differs from the project (caught at import).

## B. Data safety

| # | Problem | Evidence |
|---|---|---|
| B1 | File > New > Save on an untitled project resets the project even if the save failed. | Read |
| B2 | Undoing "Remove Media Items" restores the panel but not the saved copy; the next save drops them unless another library change happens first. | Read |
| B3 | Undo restores a whole-timeline snapshot, so undoing an edit made before Optimize or copy-in points reels back at the old files, which may be gone. | Reported |
| B4 | Quit/close > Save on an untitled project moves on after 0.5 s whether or not a save happened. | Reported |
| B5 | Deleting a multi-track video deletes its extracted audio; undo cannot bring it back. | Read |
| B6 | Optimize turns WAV stems into AAC and loses their timecode stamp. | Reported, may be intended |

## C. Other

All Reported unless marked.

- WAV/BWF timecode is read on a fixed 24 fps grid, so stems in 25/30 fps projects can land about a frame early.
- Cmd+S twice on an untitled project queues a second Save sheet.
- First save of a never-zoomed project re-frames the timeline (uncommitted zoom work).
- Cmd+Z in a text field undoes the timeline; Cut/Copy/Paste do nothing on clips.
- Cancelling Optimize discards references to items already finished.
- Relinking a reel does not relink its audio.
- Optimize checks free space on the system disk, not the project's disk.
- MIDI devices connected after launch do not appear; "no input" still follows the virtual port.
- Changing the project frame rate removes reels but leaves their audio.
- UI checklist: 16 literal paddings, 86 literal frames, 55 literal corner radii, no CoreMIDI/CoreAudio imports in Views.

## Fix order

1. A1, before the uncommitted work is committed or shipped.
2. A2, A3, A4 together: same functions, and the tests below become regression tests.
3. B1, B2.
4. A5, A6, then the rest.

## Reproduction tests

Append to `PlaybackEngineTests.swift`. Test C and D need a probe in `PlaybackEngine`:
`func auditPlaying(_ id: UUID) -> Bool { audioPlayers[id]?.player.isPlaying ?? false }`

```swift

// ===== AUDIT REPRO TESTS (scratch copy only) =====
@MainActor
final class AuditReproTests: XCTestCase {
    private func ready(_ e: PlaybackEngine) async throws {
        for _ in 0..<150 where e.currentPlayer?.currentItem?.status != .readyToPlay {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(e.currentPlayer?.currentItem?.status, .readyToPlay)
    }
    private func silentFile(seconds: Double) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("audit-\(UUID().uuidString).wav")
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        let f = try AVAudioFile(forWriting: url, settings: fmt.settings)
        let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(seconds * 48000))!
        b.frameLength = b.frameCapacity
        try f.write(from: b)
        return url
    }
    /// Feeds timecode at real time from `from` to `to`, a reading every 2 frames as MTC does.
    private func roll(_ e: PlaybackEngine, from: Int, to: Int, _ each: (Int) -> Void = { _ in }) async throws {
        let t0 = Date()
        var f = from
        while f <= to {
            let due = t0.addingTimeInterval(Double(f - from) / 24)
            let wait = due.timeIntervalSinceNow
            if wait > 0 { try await Task.sleep(nanoseconds: UInt64(wait * 1e9)) }
            e.syncToMTC(e.timeline.config.timecode(at: f))
            each(f)
            f += 2
        }
    }
    private func lockAt(_ e: PlaybackEngine, _ f: Int) {
        e.setMTCSynced(true, controlPlayback: false)
        e.syncToMTC(e.timeline.config.timecode(at: f))
        e.scheduleChaseLock(MTCChaseLock(hostTime: DispatchTime.now().rawValue, timecode: e.timeline.config.timecode(at: f)))
        e.setMTCSynced(true)
    }

    /// Roll into a loaded reel from more than 10 s ahead.
    func testA_rollInFromFarAhead() async throws {
        let url = try await TestVideoFileFactory.makeBlackMovie(duration: 6)
        let reel = VideoReel(sourceURL: url, timelineStartFrame: 480, durationFrames: 144, name: "R")
        let e = PlaybackEngine(timeline: Timeline(videoReels: [reel])); defer { e.cleanup() }
        e.seekToFrame(480); try await ready(e)
        lockAt(e, 100)
        for f in stride(from: 102, through: 440, by: 2) { e.syncToMTC(e.timeline.config.timecode(at: f)) }
        try await roll(e, from: 442, to: 540)
        print("AUDIT A: frame=\(e.currentFrame) rate=\(e.currentPlayer?.rate ?? -1) itemTime=\(e.currentPlayer?.currentTime().seconds ?? -1) expected=\(Double(540-480)/24) inGap=\(e.isInGap)")
        XCTAssertEqual(e.currentPlayer?.rate, 1, "picture must roll once timecode is inside the reel")
    }

    /// Same, but starting close enough to be held (control).
    func testB_crossReelBoundaryUnderMTC() async throws {
        let u1 = try await TestVideoFileFactory.makeBlackMovie(duration: 4)
        let u2 = try await TestVideoFileFactory.makeBlackMovie(duration: 4)
        let r1 = VideoReel(sourceURL: u1, timelineStartFrame: 0, durationFrames: 96, name: "R1")
        let r2 = VideoReel(sourceURL: u2, timelineStartFrame: 96, durationFrames: 96, name: "R2")
        let e = PlaybackEngine(timeline: Timeline(videoReels: [r1, r2])); defer { e.cleanup() }
        try await e.loadReel(r1); try await ready(e)
        e.seekToFrame(20); try await Task.sleep(nanoseconds: 300_000_000)
        lockAt(e, 40)
        let p1 = e.currentPlayer
        var log = ""
        try await roll(e, from: 42, to: 150) { f in
            guard f >= 92 else { return }
            let p = e.currentPlayer
            let base = p === p1 ? 0 : 96
            let pic = Int((p?.currentTime().seconds ?? -1) * 24) + base
            log += " \(f):\(p === p1 ? "R1" : "R2")/pic\(pic)/r\(p?.rate ?? -1)"
        }
        print("AUDIT B:\(log)")
    }

    /// Audio running past the end of picture while MTC rolls.
    func testC_audioPastEndOfPictureUnderMTC() async throws {
        let url = try await TestVideoFileFactory.makeBlackMovie(duration: 3)
        let wav = try silentFile(seconds: 12)
        let reel = VideoReel(sourceURL: url, timelineStartFrame: 0, durationFrames: 72, name: "R")
        let clip = AudioClip(sourceURL: wav, timelineStartFrame: 0, durationFrames: 288)
        let e = PlaybackEngine(timeline: Timeline(videoReels: [reel], audioLanes: [AudioLane(name: "Mx", clips: [clip])])); defer { e.cleanup() }
        try await e.loadReel(reel); try await ready(e)
        e.seekToFrame(10); try await Task.sleep(nanoseconds: 1_500_000_000)
        lockAt(e, 20)
        var before = false
        try await roll(e, from: 22, to: 150) { f in if f == 66 { before = e.auditPlaying(clip.id) } }
        print("AUDIT C: playing before end=\(before), after end of picture=\(e.auditPlaying(clip.id)), frame=\(e.currentFrame)")
        XCTAssertTrue(before, "control: audio plays inside the reel")
        XCTAssertTrue(e.auditPlaying(clip.id), "clip covers frame 150 and must still play")
    }

    /// A clip that begins during playback, inside a reel.
    func testD_clipStartingMidPlayback() async throws {
        let url = try await TestVideoFileFactory.makeBlackMovie(duration: 6)
        let wav = try silentFile(seconds: 4)
        let reel = VideoReel(sourceURL: url, timelineStartFrame: 0, durationFrames: 144, name: "R")
        let clip = AudioClip(sourceURL: wav, timelineStartFrame: 40, durationFrames: 90)
        let e = PlaybackEngine(timeline: Timeline(videoReels: [reel], audioLanes: [AudioLane(name: "Sfx", clips: [clip])])); defer { e.cleanup() }
        try await e.loadReel(reel); try await ready(e)
        e.play()
        var startedAt = -1
        for _ in 0..<700 {
            try await Task.sleep(nanoseconds: 5_000_000)
            if e.auditPlaying(clip.id) { startedAt = e.currentFrame; break }
        }
        print("AUDIT D: clip placed at 40, started at \(startedAt)")
        XCTAssertGreaterThan(startedAt, 0)
        XCTAssertLessThanOrEqual(startedAt, 42)
    }

    /// Timecode at another rate names the same clock time.
    func testE_locateAtAnotherRate() throws {
        let c = Timeline.empty.config
        let tc = try Timecode(.components(h: 1, m: 0, s: 0, f: 0), at: .fps25)
        print("AUDIT E: start=\(c.startTimecode.stringValue()) 01:00:00:00@25 -> \(c.frame(for: tc)); @24 -> \(c.frame(for: try Timecode(.components(h: 1), at: .fps24)))")
        XCTAssertEqual(c.frame(for: tc), 240)
    }
}
```
