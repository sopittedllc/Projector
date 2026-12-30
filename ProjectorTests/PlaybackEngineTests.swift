//
//  PlaybackEngineTests.swift
//  ProjectorTests
//
//  Tests for PlaybackEngine - Video/audio playback control
//
//  Note: PlaybackEngine has complex dependencies on AVFoundation
//  and requires actual media files. These tests focus on verifying
//  public API and observable behaviors.
//

import XCTest
import AppKit
import SwiftUI
import AVFoundation
@testable import Projector
import SwiftTimecodeCore

@MainActor
final class PlaybackEngineTests: XCTestCase {

    // MARK: - Initialization Tests

    func testPlaybackEngineInitialization() {
        // Given: Empty timeline
        let timeline = Timeline.empty

        // When: Create playback engine
        let engine = PlaybackEngine(timeline: timeline)

        // Then: Engine initializes with correct defaults
        XCTAssertNotNil(engine)
        XCTAssertFalse(engine.isPlaying, "Should not be playing initially")
    }

    func testPlaybackEngineTimeline() {
        // Given: Timeline
        let timeline = Timeline.empty

        // When: Create engine and check timeline
        let engine = PlaybackEngine(timeline: timeline)

        // Then: Timeline is set
        XCTAssertEqual(engine.timeline.config.frameRate, .fps24)
    }

    // MARK: - Frame Rate Tests

    func testTimelineFrameRateDefault() {
        // Given: Engine with default timeline
        let engine = PlaybackEngine(timeline: .empty)

        // Then: Timeline frame rate is 24fps
        XCTAssertEqual(engine.timeline.config.frameRate, .fps24, "Should default to 24fps")
    }

    // MARK: - Playback State Tests

    func testInitialPlaybackState() {
        // Given: New engine
        let engine = PlaybackEngine(timeline: .empty)

        // Then: Should not be playing
        XCTAssertFalse(engine.isPlaying)
    }

    // MARK: - Current Frame Tests

    func testInitialCurrentFrame() {
        // Given: New engine
        let engine = PlaybackEngine(timeline: .empty)

        // Then: Should start at frame 0
        XCTAssertEqual(engine.currentFrame, 0)
    }

    // MARK: - External Chase Reconciliation

    func testNativePlayReleasesLocateHoldWithoutMTC() {
        let engine = PlaybackEngine(timeline: .empty)
        defer { engine.stop(); engine.cleanup() }

        engine.seekToTimecode(engine.timeline.config.startTimecode)
        engine.play()

        XCTAssertTrue(engine.isPlaying)
        XCTAssertFalse(engine.isMTCSynced)
        XCTAssertTrue(engine.shouldMediaRoll, "Native Play must allow audio after a locate, without waiting for MTC")
    }

    func testNativePlayReleasesHoldAfterNewProject() {
        let engine = PlaybackEngine(timeline: .empty)
        defer { engine.stop(); engine.cleanup() }

        engine.seekToTimecode(engine.timeline.config.startTimecode)
        // Match the playback reset performed when creating a new project.
        engine.stop()
        engine.timeline = .empty
        engine.play()

        XCTAssertTrue(engine.shouldMediaRoll, "A previous project's locate must not hold new-project audio")
    }

    func testTimecodeDropoutHoldsMediaUntilExplicitPlay() {
        let engine = PlaybackEngine(timeline: .empty)
        defer { engine.stop(); engine.cleanup() }

        engine.setMTCSynced(true)
        engine.holdForTimecodeDropout()
        XCTAssertTrue(engine.isPlaying)
        XCTAssertFalse(engine.shouldMediaRoll, "A dropout must continue holding media")

        engine.play()
        XCTAssertTrue(engine.shouldMediaRoll, "Explicit Play must release the dropout hold")
    }

    func testPreStopDrainCannotOverrideRecentLocate() {
        XCTAssertFalse(
            PlaybackEngine.acceptsMTCFrame(
                19_081,
                afterLocate: 19_052,
                elapsed: 0.018,
                framesPerSecond: 24
            )
        )
    }

    func testLocatedPositionAndRealTimeAdvanceAreAccepted() {
        XCTAssertTrue(
            PlaybackEngine.acceptsMTCFrame(
                19_052,
                afterLocate: 19_052,
                elapsed: 0.018,
                framesPerSecond: 24
            )
        )
        XCTAssertTrue(
            PlaybackEngine.acceptsMTCFrame(
                19_058,
                afterLocate: 19_052,
                elapsed: 0.25,
                framesPerSecond: 24
            )
        )
    }

    func testHoldRequiresForwardRealTimeMovementToRelease() {
        XCTAssertFalse(
            PlaybackEngine.isRollingAfterHold(
                from: 19_052,
                to: 19_052,
                elapsed: 0.25,
                framesPerSecond: 24
            )
        )
        XCTAssertTrue(
            PlaybackEngine.isRollingAfterHold(
                from: 19_052,
                to: 19_058,
                elapsed: 0.25,
                framesPerSecond: 24
            )
        )
        XCTAssertFalse(
            PlaybackEngine.isRollingAfterHold(
                from: 19_052,
                to: 19_081,
                elapsed: 0.25,
                framesPerSecond: 24
            )
        )
    }

    // MARK: - Offline Media

    private func makeReel(url: URL, name: String, start: Int = 0) -> VideoReel {
        VideoReel(sourceURL: url, timelineStartFrame: start, durationFrames: 24, name: name)
    }

    func testFailedLoadReleasesPreviousPlayerAndNamesMissingReel() async throws {
        let goodURL = try await TestVideoFileFactory.makeBlackMovie(duration: 1)
        defer { try? FileManager.default.removeItem(at: goodURL) }
        let missingURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProjectorTest-missing-\(UUID().uuidString).mov")
        let good = makeReel(url: goodURL, name: "Reel Two")
        let missing = makeReel(url: missingURL, name: "Reel Three", start: 24)
        let engine = PlaybackEngine(timeline: Timeline(videoReels: [good, missing]))

        try await engine.loadReel(good)
        XCTAssertNotNil(engine.currentPlayer)
        XCTAssertNil(engine.offlineReelName)

        do {
            try await engine.loadReel(missing)
            XCTFail("Loading a file that does not exist must throw")
        } catch {}

        XCTAssertNil(engine.currentPlayer, "The previous reel's player must not survive a failed load")
        XCTAssertEqual(engine.offlineReelName, "Reel Three")
        XCTAssertEqual(engine.activeReel?.id, missing.id)

        try await engine.loadReel(good)
        XCTAssertNotNil(engine.currentPlayer)
        XCTAssertNil(engine.offlineReelName, "A successful load clears the offline state")
    }

    func testStaleFailureDoesNotTearDownTheLoadedPlayer() async throws {
        let goodURL = try await TestVideoFileFactory.makeBlackMovie(duration: 1)
        let garbageURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProjectorTest-garbage-\(UUID().uuidString).mov")
        try Data("not a movie".utf8).write(to: garbageURL)
        defer {
            try? FileManager.default.removeItem(at: goodURL)
            try? FileManager.default.removeItem(at: garbageURL)
        }
        let good = makeReel(url: goodURL, name: "Reel Two")
        let bad = makeReel(url: garbageURL, name: "Reel Three", start: 24)
        let engine = PlaybackEngine(timeline: Timeline(videoReels: [good, bad]))

        try await engine.loadReel(good)
        XCTAssertNotNil(engine.currentPlayer)

        // The playhead is on `good`, so a failure for `bad` is stale.
        do {
            try await engine.loadReel(bad)
            XCTFail("An unreadable file must still throw")
        } catch {}

        XCTAssertNotNil(engine.currentPlayer, "A stale failure must not release the wanted reel's player")
        XCTAssertNil(engine.offlineReelName)
        XCTAssertEqual(engine.activeReel?.id, good.id)
    }

    func testPlayingAnOfflineReelKeepsTheClockRunning() async throws {
        let missingURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProjectorTest-missing-\(UUID().uuidString).mov")
        let reel = VideoReel(sourceURL: missingURL, timelineStartFrame: 0, durationFrames: 240, name: "Reel One")
        let engine = PlaybackEngine(timeline: Timeline(videoReels: [reel]))
        defer { engine.stop(); engine.cleanup() }

        engine.play()
        try await Task.sleep(nanoseconds: 500_000_000)

        XCTAssertTrue(engine.isPlaying)
        XCTAssertEqual(engine.offlineReelName, "Reel One")
        XCTAssertGreaterThan(engine.currentFrame, 0, "An offline reel must advance the clock like a gap")
    }

    func testRelinkingOfflineReelLoadsItAgain() async throws {
        let goodURL = try await TestVideoFileFactory.makeBlackMovie(duration: 1)
        defer { try? FileManager.default.removeItem(at: goodURL) }
        let missingURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProjectorTest-missing-\(UUID().uuidString).mov")
        var reel = makeReel(url: missingURL, name: "Reel One")
        let engine = PlaybackEngine(timeline: Timeline(videoReels: [reel]))

        do { try await engine.loadReel(reel) } catch {}
        XCTAssertEqual(engine.offlineReelName, "Reel One")

        // Same id, new source: what relinking does.
        reel.sourceURL = goodURL
        var relinked = engine.timeline
        relinked.videoReels = [reel]
        engine.timeline = relinked

        for _ in 0..<100 where engine.currentPlayer == nil {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertNotNil(engine.currentPlayer, "The relinked reel should load without a further seek")
        XCTAssertNil(engine.offlineReelName)
    }

    // MARK: - Reel Moved Under a Resting Playhead

    func testReelMovedUnderRestingPlayheadLoadsWithoutASeek() async throws {
        let url = try await TestVideoFileFactory.makeBlackMovie(duration: 1)
        defer { try? FileManager.default.removeItem(at: url) }
        var reel = makeReel(url: url, name: "Reel One", start: 3)
        let engine = PlaybackEngine(timeline: Timeline(videoReels: [reel]))
        defer { engine.cleanup() }

        try await engine.loadReel(reel)
        XCTAssertNil(engine.currentPlayer, "A reel off the playhead is cached, not loaded")

        // What snapping a first import to the timeline start does.
        reel.timelineStartFrame = 0
        var snapped = engine.timeline
        snapped.videoReels = [reel]
        engine.timeline = snapped

        for _ in 0..<100 where engine.currentPlayer == nil {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertNotNil(engine.currentPlayer, "The reel now under the playhead should load without a seek")
        XCTAssertEqual(engine.activeReel?.id, reel.id)
        XCTAssertFalse(engine.isInGap)
    }

    func testReelPlacedUnderPlayheadParkedOnAGapLoads() async throws {
        let url = try await TestVideoFileFactory.makeBlackMovie(duration: 1)
        defer { try? FileManager.default.removeItem(at: url) }
        let later = makeReel(url: url, name: "Reel Two", start: 48)
        let placed = makeReel(url: url, name: "Reel One")
        let engine = PlaybackEngine(timeline: Timeline(videoReels: [later]))
        defer { engine.cleanup() }
        XCTAssertTrue(engine.isInGap)

        var updated = engine.timeline
        updated.videoReels = [later, placed]
        engine.timeline = updated

        for _ in 0..<100 where engine.currentPlayer == nil {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(engine.activeReel?.id, placed.id)
        XCTAssertNotNil(engine.currentPlayer)
        XCTAssertFalse(engine.isInGap)
    }

    func testLoadingTheLoadedReelAgainKeepsItsPlayer() async throws {
        let url = try await TestVideoFileFactory.makeBlackMovie(duration: 1)
        defer { try? FileManager.default.removeItem(at: url) }
        let reel = makeReel(url: url, name: "Reel One")
        let engine = PlaybackEngine(timeline: Timeline(videoReels: [reel]))
        defer { engine.cleanup() }

        try await engine.loadReel(reel)
        let first = engine.currentPlayer
        XCTAssertNotNil(first)

        try await engine.loadReel(reel)
        XCTAssertTrue(engine.currentPlayer === first, "A second load must not replace the player and discard its seek")
    }

    func testReplacingTimelineDropsOfflineStateOfRemovedReel() async throws {
        let missingURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProjectorTest-missing-\(UUID().uuidString).mov")
        let reel = makeReel(url: missingURL, name: "Reel One")
        let engine = PlaybackEngine(timeline: Timeline(videoReels: [reel]))

        do { try await engine.loadReel(reel) } catch {}
        XCTAssertEqual(engine.offlineReelName, "Reel One")

        engine.timeline = .empty
        XCTAssertNil(engine.offlineReelName)
        XCTAssertNil(engine.currentPlayer)
    }

    // MARK: - Timecode Outside the Timeline

    func testTimecodeBeforeTimelineStartIsAGapNotTheFirstReel() {
        let reel = makeReel(url: FileManager.default.temporaryDirectory.appendingPathComponent("unused.mov"), name: "Reel One")
        let engine = PlaybackEngine(timeline: Timeline(videoReels: [reel]))
        defer { engine.cleanup() }
        XCTAssertEqual(reel.timelineStartFrame, 0)

        engine.syncToMTC(engine.timeline.config.timecode(at: -24))

        XCTAssertTrue(engine.isInGap, "Timecode before the timeline start has no picture")
        XCTAssertNil(engine.activeReel, "It must not be clamped onto the first reel")
    }

    // MARK: - Pre-roll Into a Reel

    /// An engine with `reel` loaded and its item ready, as when parked on it.
    private func engineParkedOnReel() async throws -> (PlaybackEngine, VideoReel, URL) {
        let url = try await TestVideoFileFactory.makeBlackMovie(duration: 3)
        let reel = VideoReel(sourceURL: url, timelineStartFrame: 0, durationFrames: 72, name: "Reel One")
        let engine = PlaybackEngine(timeline: Timeline(videoReels: [reel]))
        try await engine.loadReel(reel)
        for _ in 0..<100 where engine.currentPlayer?.currentItem?.status != .readyToPlay {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(engine.currentPlayer?.currentItem?.status, .readyToPlay)
        return (engine, reel, url)
    }

    /// A lock `seconds` from now at timeline frame `frame`.
    private func lock(_ engine: PlaybackEngine, frame: Int, inSeconds seconds: Double) -> MTCChaseLock {
        MTCChaseLock(
            hostTime: DispatchTime.now().rawValue + PlaybackEngine.machTicks(seconds: seconds),
            timecode: engine.timeline.config.timecode(at: frame)
        )
    }

    func testPrerollBeforeLoadedReelHoldsItsFirstFrameInsteadOfBlack() async throws {
        let (engine, reel, url) = try await engineParkedOnReel()
        defer { engine.cleanup(); try? FileManager.default.removeItem(at: url) }

        engine.syncToMTC(engine.timeline.config.timecode(at: -24))

        XCTAssertFalse(engine.isInGap, "Pre-roll into the loaded reel holds its first frame")
        XCTAssertEqual(engine.currentFrame, reel.timelineStartFrame)
        XCTAssertEqual(engine.currentPlayer?.rate, 0, "Picture stays still until the transport reaches it")
    }

    func testChaseLockInPrerollStartsTheReelWhenTimecodeReachesIt() async throws {
        let (engine, reel, url) = try await engineParkedOnReel()
        defer { engine.cleanup(); try? FileManager.default.removeItem(at: url) }
        let prerollFrames = 12  // Half a second at 24fps.

        engine.scheduleChaseLock(lock(engine, frame: -prerollFrames, inSeconds: 0.05))

        XCTAssertTrue(engine.isPlaying)
        XCTAssertFalse(engine.isInGap)
        XCTAssertEqual(engine.activeReel?.id, reel.id)
        XCTAssertEqual(engine.currentPlayer?.rate, 0, "Held on the first frame through the pre-roll")

        // Pre-roll timecode keeps the hold.
        engine.syncToMTC(engine.timeline.config.timecode(at: -6))
        XCTAssertFalse(engine.isInGap)
        XCTAssertEqual(engine.currentFrame, reel.timelineStartFrame)

        try await Task.sleep(nanoseconds: 900_000_000)
        XCTAssertEqual(engine.currentPlayer?.rate, 1, "The reel starts itself at the end of the pre-roll")
    }

    /// The exact start given to a pre-rolled reel must survive timecode reaching
    /// the reel: a seek there throws it away and restarts picture late.
    func testReachingAPrerolledReelDoesNotSeekThePictureAlreadyRolling() async throws {
        let url = try await TestVideoFileFactory.makeBlackMovie(duration: 4)
        let reel = VideoReel(sourceURL: url, timelineStartFrame: 48, durationFrames: 96, name: "R")
        let engine = PlaybackEngine(timeline: Timeline(videoReels: [reel]))
        defer { engine.cleanup() }
        engine.seekToFrame(48)
        for _ in 0..<150 where engine.currentPlayer?.currentItem?.status != .readyToPlay {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let item = try XCTUnwrap(engine.currentPlayer?.currentItem)
        let config = engine.timeline.config
        let lockFrame = 24

        engine.setMTCSynced(true, controlPlayback: false)
        engine.syncToMTC(config.timecode(at: lockFrame))
        let began = Date()
        engine.scheduleChaseLock(MTCChaseLock(
            hostTime: DispatchTime.now().rawValue, timecode: config.timecode(at: lockFrame)))
        engine.setMTCSynced(true)

        var jumpsInsideReel = 0
        var isInsideReel = false
        let observer = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.timeJumpedNotification, object: item, queue: .main
        ) { _ in MainActor.assumeIsolated { if isInsideReel { jumpsInsideReel += 1 } } }
        defer { NotificationCenter.default.removeObserver(observer) }

        for frame in stride(from: lockFrame + 2, through: 84, by: 2) {
            let wait = began.addingTimeInterval(Double(frame - lockFrame) / config.frameRate.fps).timeIntervalSinceNow
            if wait > 0 { try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
            // From a little inside, so the scheduled start's own jump is not counted.
            if frame >= reel.timelineStartFrame { isInsideReel = true }
            engine.syncToMTC(config.timecode(at: frame))
        }

        XCTAssertEqual(engine.currentPlayer?.rate, 1)
        XCTAssertEqual(jumpsInsideReel, 0, "picture was already rolling; nothing may seek it")
    }

    func testStopDuringPrerollCancelsTheScheduledStart() async throws {
        let (engine, _, url) = try await engineParkedOnReel()
        defer { engine.cleanup(); try? FileManager.default.removeItem(at: url) }

        engine.scheduleChaseLock(lock(engine, frame: -12, inSeconds: 0.05))
        engine.setMTCSynced(false, controlPlayback: true)

        try await Task.sleep(nanoseconds: 900_000_000)
        XCTAssertEqual(engine.currentPlayer?.rate, 0, "A stop before the reel is reached must not start it")
        XCTAssertFalse(engine.isPlaying)
    }

    func testTimecodeAfterTimelineEndIsAGapNotTheLastReel() {
        let reel = makeReel(url: FileManager.default.temporaryDirectory.appendingPathComponent("unused.mov"), name: "Reel One")
        let engine = PlaybackEngine(timeline: Timeline(videoReels: [reel]))
        defer { engine.cleanup() }

        engine.syncToMTC(engine.timeline.config.timecode(at: engine.timeline.config.durationFrames + 24))

        XCTAssertTrue(engine.isInGap)
        XCTAssertNil(engine.activeReel)
    }

    // MARK: - Unloading a Project

    func testReelLoadInFlightWhenProjectUnloadsInstallsNothing() async throws {
        let url = try await TestVideoFileFactory.makeBlackMovie(duration: 1)
        defer { try? FileManager.default.removeItem(at: url) }
        let reel = makeReel(url: url, name: "Reel One")
        let engine = PlaybackEngine(timeline: Timeline(videoReels: [reel]))
        defer { engine.cleanup() }

        // The load suspends on the asset; the project is closed meanwhile.
        let load = Task { try? await engine.loadReel(reel) }
        await Task.yield()
        engine.unloadProject()
        await load.value

        XCTAssertNil(engine.currentPlayer, "A load begun for the closed project must not install its player")
        XCTAssertNil(engine.activeReel)
    }

    func testNewProjectUnloadHoldsTransportOnlyWhenAsked() {
        let engine = PlaybackEngine(timeline: .empty)
        defer { engine.cleanup() }

        engine.unloadProject()
        XCTAssertFalse(engine.transportOverride, "Opening a project must not set the override")

        engine.unloadProject(holdTransport: true)
        XCTAssertTrue(engine.transportOverride, "A new project keeps the override stop() used to set")
    }

    func testUnloadProjectReleasesPlayerAndReel() async throws {
        let url = try await TestVideoFileFactory.makeBlackMovie(duration: 1)
        defer { try? FileManager.default.removeItem(at: url) }
        let reel = makeReel(url: url, name: "Reel One")
        let engine = PlaybackEngine(timeline: Timeline(videoReels: [reel]))
        defer { engine.cleanup() }

        try await engine.loadReel(reel)
        XCTAssertNotNil(engine.currentPlayer)
        XCTAssertNotNil(engine.activeReel)

        engine.unloadProject()
        engine.timeline = .empty

        XCTAssertNil(engine.currentPlayer, "The outgoing project's player must not outlive it")
        XCTAssertNil(engine.activeReel)
        XCTAssertFalse(engine.hasContent)
        XCTAssertFalse(engine.isPlaying)
        XCTAssertEqual(engine.currentFrame, 0)
        XCTAssertNil(engine.offlineReelName)
    }

}

// MARK: - Chase, Audio Starts and Seeks

/// Drives the engine with timecode at real time, the way the receiver's readings
/// arrive, against short generated movies and silent audio.
@MainActor
final class PlaybackEngineChaseTests: XCTestCase {

    private var engines: [PlaybackEngine] = []

    override func tearDown() async throws {
        engines.forEach { $0.cleanup() }
        engines = []
    }

    private func makeEngine(_ timeline: Timeline) -> PlaybackEngine {
        let engine = PlaybackEngine(timeline: timeline)
        engines.append(engine)
        return engine
    }

    private func movie(_ seconds: Double) async throws -> URL {
        try await TestVideoFileFactory.makeBlackMovie(duration: seconds)
    }

    private func reel(_ url: URL, start: Int, frames: Int, name: String = "R") -> VideoReel {
        VideoReel(sourceURL: url, timelineStartFrame: start, durationFrames: frames, name: name)
    }

    /// Silent, so nothing is heard however the test is run.
    private func silentClip(start: Int, frames: Int) throws -> AudioClip {
        let url = try TestAudioFileFactory.makeToneFile(
            duration: Double(frames) / 24 + 1, sampleRate: 48_000, frequency: 440, amplitude: 0, channels: 2)
        return AudioClip(sourceURL: url, timelineStartFrame: start, durationFrames: frames)
    }

    private func ready(_ engine: PlaybackEngine) async throws {
        for _ in 0..<150 where engine.currentPlayer?.currentItem?.status != .readyToPlay {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(engine.currentPlayer?.currentItem?.status, .readyToPlay)
        try await Task.sleep(nanoseconds: 200_000_000)
    }

    /// Feeds a timecode reading every two frames, at real time, from `from` to `to`.
    private func roll(
        _ engine: PlaybackEngine, from: Int, to: Int, _ each: (Int) -> Void = { _ in }
    ) async throws {
        let began = Date()
        var frame = from
        while frame <= to {
            let wait = began.addingTimeInterval(Double(frame - from) / 24).timeIntervalSinceNow
            if wait > 0 { try await Task.sleep(nanoseconds: UInt64(wait * 1e9)) }
            engine.syncToMTC(engine.timeline.config.timecode(at: frame))
            each(frame)
            frame += 2
        }
    }

    /// Feeds readings as fast as possible, to put the transport somewhere.
    private func jump(_ engine: PlaybackEngine, from: Int, to: Int) {
        for frame in stride(from: from, through: to, by: 2) {
            engine.syncToMTC(engine.timeline.config.timecode(at: frame))
        }
    }

    /// What the receiver does on reaching lock: preSync, then the predicted lock, then sync.
    private func lockAt(_ engine: PlaybackEngine, _ frame: Int) {
        engine.setMTCSynced(true, controlPlayback: false)
        engine.syncToMTC(engine.timeline.config.timecode(at: frame))
        engine.scheduleChaseLock(MTCChaseLock(
            hostTime: DispatchTime.now().rawValue, timecode: engine.timeline.config.timecode(at: frame)))
        engine.setMTCSynced(true)
    }

    private func picture(_ engine: PlaybackEngine, _ reel: VideoReel) -> Double {
        24 * (engine.currentPlayer?.currentTime().seconds ?? 0) + Double(reel.timelineStartFrame)
    }

    // MARK: Rolling after a locate

    /// Locate into a gap, wait, play. The locate parks picture; the lock has to release
    /// it although no reel is under the playhead, or the whole pass stays frozen.
    func testPlayingFromAGapAfterALocateStartsPictureAndAudio() async throws {
        let url = try await movie(6)
        let r = reel(url, start: 480, frames: 144)
        let clip = try silentClip(start: 490, frames: 96)
        let engine = makeEngine(Timeline(videoReels: [r], audioLanes: [AudioLane(name: "Sfx", clips: [clip])]))
        engine.seekToFrame(480)
        try await ready(engine)

        // Further ahead than a pre-roll is held for.
        engine.seekToTimecode(engine.timeline.config.timecode(at: 100))
        try await Task.sleep(nanoseconds: 1_500_000_000)
        lockAt(engine, 100)
        // Skips the frames a clock started at the locate would be at by now, which
        // would release the park as motion and hide what is being tested.
        jump(engine, from: 300, to: 440)
        try await roll(engine, from: 442, to: 530)

        XCTAssertEqual(engine.currentPlayer?.rate, 1)
        XCTAssertEqual(picture(engine, r), 530, accuracy: 3)
        XCTAssertTrue(engine.audioClipIsPlaying(clip.id))
    }

    // MARK: Rolling into a held reel (A1)

    /// Timecode that rolls in from further than the pre-roll allows is a gap until it is
    /// close; the hold that follows has no scheduled start, so reaching the reel has to start it.
    func testRollingIntoAHeldReelWithNoScheduledStartStartsPicture() async throws {
        let url = try await movie(4)
        // The lock is 300 frames short of the reel: further than the 240-frame pre-roll, so
        // nothing can be scheduled at lock and the hold that begins later has no start.
        let r = reel(url, start: 400, frames: 96)
        let engine = makeEngine(Timeline(videoReels: [r]))
        engine.seekToFrame(400)
        try await ready(engine)

        lockAt(engine, 100)
        jump(engine, from: 102, to: 396)
        XCTAssertEqual(engine.currentPlayer?.rate, 0, "Held on its first frame while timecode is still in pre-roll")
        try await roll(engine, from: 398, to: 440)

        XCTAssertEqual(engine.currentPlayer?.rate, 1, "Picture must roll once timecode is inside the reel")
        XCTAssertFalse(engine.isInGap)
        XCTAssertLessThanOrEqual(abs(picture(engine, r) - 440), 3)
    }

    /// Lock arriving while held must not start picture before timecode reaches the reel.
    func testLockDuringAnUnscheduledHoldDoesNotStartPicture() async throws {
        let url = try await movie(4)
        let r = reel(url, start: 300, frames: 96)
        let engine = makeEngine(Timeline(videoReels: [r]))
        engine.seekToFrame(300)
        try await ready(engine)

        engine.setMTCSynced(true, controlPlayback: false)
        jump(engine, from: 100, to: 200)
        engine.setMTCSynced(true)

        XCTAssertTrue(engine.isPlaying)
        XCTAssertEqual(engine.currentPlayer?.rate, 0, "Timecode is 100 frames short of the reel")

        jump(engine, from: 202, to: 296)
        try await roll(engine, from: 298, to: 322)
        XCTAssertEqual(engine.currentPlayer?.rate, 1)
    }

    /// A clip sounding in the pre-roll makes it a gap, so that its audio plays.
    func testAudioInThePrerollSpanMakesItAGapAndPlays() async throws {
        let url = try await movie(4)
        let r = reel(url, start: 300, frames: 96)
        let clip = try silentClip(start: 150, frames: 250)
        let engine = makeEngine(Timeline(videoReels: [r], audioLanes: [AudioLane(name: "Mx", clips: [clip])]))
        engine.seekToFrame(300)
        try await ready(engine)

        lockAt(engine, 100)
        try await roll(engine, from: 102, to: 172)

        XCTAssertTrue(engine.isInGap, "Held on a still frame, the clip would be silent")
        XCTAssertTrue(engine.audioClipIsPlaying(clip.id))
        let heard = try XCTUnwrap(engine.audioClipSourceSeconds(clip.id))
        XCTAssertEqual(heard, Double(172 - 150) / 24, accuracy: 2.0 / 24, "from its first sample, on time")
    }

    // MARK: Audio under timecode (A3)

    /// Audio that runs past the end of picture keeps playing.
    func testAudioContinuesPastTheEndOfPictureUnderMTC() async throws {
        let url = try await movie(3)
        let r = reel(url, start: 0, frames: 72)
        let clip = try silentClip(start: 0, frames: 200)
        let engine = makeEngine(Timeline(videoReels: [r], audioLanes: [AudioLane(name: "Mx", clips: [clip])]))
        try await engine.loadReel(r)
        engine.seekToFrame(10)
        try await ready(engine)

        lockAt(engine, 20)
        var playingBeforeTheEnd = false
        try await roll(engine, from: 22, to: 100) { frame in
            if frame == 66 { playingBeforeTheEnd = engine.audioClipIsPlaying(clip.id) }
        }

        XCTAssertTrue(engine.isInGap)
        XCTAssertTrue(playingBeforeTheEnd, "control: audio plays inside the reel")
        XCTAssertTrue(engine.audioClipIsPlaying(clip.id), "The clip covers frame 100 and must still play")
    }

    /// A clip that begins inside a gap starts, on time; parking silences it.
    func testClipStartingInsideAGapStartsUnderMTCAndParkingSilencesIt() async throws {
        let url = try await movie(3)
        let r = reel(url, start: 0, frames: 72)
        let clip = try silentClip(start: 100, frames: 60)
        let engine = makeEngine(Timeline(videoReels: [r], audioLanes: [AudioLane(name: "Sfx", clips: [clip])]))
        try await engine.loadReel(r)
        engine.seekToFrame(10)
        try await ready(engine)

        lockAt(engine, 20)
        try await roll(engine, from: 22, to: 124)

        XCTAssertTrue(engine.audioClipIsPlaying(clip.id), "It starts inside the gap")
        let heard = try XCTUnwrap(engine.audioClipSourceSeconds(clip.id))
        XCTAssertEqual(heard, Double(124 - 100) / 24, accuracy: 2.0 / 24)

        engine.holdForTimecodeDropout()
        XCTAssertFalse(engine.audioClipIsPlaying(clip.id), "A park silences everything")
    }

    // MARK: Clips that start during playback (A2)

    /// The clip is placed at 40 and used to start at the next sync, 22 frames in.
    func testClipStartingDuringPlaybackPlaysFromItsFirstSampleOnTime() async throws {
        let url = try await movie(6)
        let r = reel(url, start: 0, frames: 144)
        let clip = try silentClip(start: 40, frames: 90)
        let engine = makeEngine(Timeline(videoReels: [r], audioLanes: [AudioLane(name: "Sfx", clips: [clip])]))
        try await engine.loadReel(r)
        try await ready(engine)

        engine.play()
        for _ in 0..<800 where engine.currentFrame < 52 { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertGreaterThanOrEqual(engine.currentFrame, 52)

        let position = picture(engine, r)
        let heard = try XCTUnwrap(engine.audioClipSourceSeconds(clip.id))
        XCTAssertTrue(engine.audioClipIsPlaying(clip.id))
        XCTAssertEqual(heard, (position - 40) / 24, accuracy: 1.5 / 24,
                       "The clip is \(heard * 24) frames in at frame \(position)")
    }

    /// A start that is waiting is neither discarded nor rescheduled by the sync, and
    /// pause cancels it.
    func testWaitingStartSurvivesTheSyncAndPauseCancelsIt() async throws {
        let url = try await movie(10)
        let r = reel(url, start: 0, frames: 240)
        let clip = try silentClip(start: 70, frames: 48)
        let engine = makeEngine(Timeline(videoReels: [r], audioLanes: [AudioLane(name: "Sfx", clips: [clip])]))
        try await engine.loadReel(r)
        try await ready(engine)

        engine.play()
        for _ in 0..<600 where !engine.audioClipIsWaitingToStart(clip.id) { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(engine.audioClipIsWaitingToStart(clip.id), "Loaded ahead and scheduled")
        let host = try XCTUnwrap(engine.audioClipStartHostTime(clip.id))

        // Past the audio sync at 30 frames.
        for _ in 0..<800 where engine.currentFrame < 36 { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertGreaterThanOrEqual(engine.currentFrame, 36)
        XCTAssertTrue(engine.audioClipIsWaitingToStart(clip.id), "The sync must not discard or restart it")
        XCTAssertEqual(engine.audioClipStartHostTime(clip.id), host, "and must not reschedule it")
        XCTAssertEqual(engine.attachedAudioPlayerCount, 1)

        engine.pause()
        XCTAssertFalse(engine.audioClipIsWaitingToStart(clip.id))
        XCTAssertFalse(engine.audioClipIsPlaying(clip.id))
    }

    /// Moving a clip whose start is waiting gives it a new start at once, not at
    /// the next interval sync, by which time it may be due.
    func testMovingAClipWithAWaitingStartGivesItItsNewStart() async throws {
        let url = try await movie(10)
        let r = reel(url, start: 0, frames: 240)
        let clip = try silentClip(start: 80, frames: 48)
        let engine = makeEngine(Timeline(videoReels: [r], audioLanes: [AudioLane(name: "Sfx", clips: [clip])]))
        try await engine.loadReel(r)
        try await ready(engine)

        engine.play()
        // Just after an interval sync, so the next one is far off.
        for _ in 0..<800 where engine.currentFrame < 64 { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(engine.audioClipIsWaitingToStart(clip.id))
        let host = try XCTUnwrap(engine.audioClipStartHostTime(clip.id))

        var moved = engine.timeline
        moved.audioLanes[0].clips[0].timelineStartFrame = 84
        engine.timeline = moved
        try await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertLessThan(engine.currentFrame, 80, "Checked before the clip is due")
        XCTAssertTrue(engine.audioClipIsWaitingToStart(clip.id), "Armed again")
        XCTAssertGreaterThan(try XCTUnwrap(engine.audioClipStartHostTime(clip.id)), host)
    }

    // MARK: Double playback (A9)

    func testALoadSupersededByInvalidationIsDiscarded() async throws {
        let url = try await movie(6)
        let r = reel(url, start: 0, frames: 144)
        let clip = try silentClip(start: 0, frames: 96)
        let engine = makeEngine(Timeline(videoReels: [r], audioLanes: [AudioLane(name: "Sfx", clips: [clip])]))
        try await engine.loadReel(r)
        try await ready(engine)

        engine.play()                              // first load starts
        engine.invalidateAudioClip(id: clip.id)    // ... and is disowned
        engine.play()                              // second load starts
        try await Task.sleep(nanoseconds: 1_500_000_000)

        XCTAssertEqual(engine.attachedAudioPlayerCount, 1, "One clip, one player")
        engine.pause()
        XCTAssertFalse(engine.audioClipIsPlaying(clip.id))
    }

    // MARK: Coalesced seeks

    /// A seek asked for while another lands belongs to the reel it was asked of.
    func testCoalescedSeekLandsOnItsOwnReelAfterThePlayerWasReplaced() async throws {
        let urlA = try await movie(4)
        let urlB = try await movie(4)
        let a = reel(urlA, start: 0, frames: 96, name: "A")
        let b = reel(urlB, start: 96, frames: 96, name: "B")
        let engine = makeEngine(Timeline(videoReels: [a, b]))
        try await engine.loadReel(a)
        try await ready(engine)
        engine.preloadReel(b)
        for _ in 0..<200 where engine.preloadPlayer == nil { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertNotNil(engine.preloadPlayer)

        var completed = false
        engine.seekWithinReel(a, timelineFrame: 10, resumeAfterSeek: false) {}   // in flight on A's player
        engine.switchToPreloadedPlayer(b)                                         // B is the player now
        engine.seekWithinReel(b, timelineFrame: 96 + 48, resumeAfterSeek: false) { completed = true }
        try await Task.sleep(nanoseconds: 600_000_000)

        XCTAssertEqual(engine.currentPlayer?.currentTime().seconds ?? -1, 2.0, accuracy: 1.0 / 24,
                       "B's seek was dropped when A's landed")
        XCTAssertTrue(completed)
    }

    /// The replayed seek resumes, or not, as it was asked to - not as the one it waited for was.
    func testCoalescedSeekKeepsItsOwnResumeFlag() async throws {
        let url = try await movie(6)
        let r = reel(url, start: 0, frames: 144)
        let engine = makeEngine(Timeline(videoReels: [r]))
        try await engine.loadReel(r)
        try await ready(engine)
        engine.play()
        engine.currentPlayer?.pause()   // playing as far as the transport goes, held for the test

        engine.seekWithinReel(r, timelineFrame: 10, resumeAfterSeek: false) {}
        engine.seekWithinReel(r, timelineFrame: 40, resumeAfterSeek: true) {}
        try await Task.sleep(nanoseconds: 600_000_000)

        XCTAssertEqual(engine.currentPlayer?.rate, 1)
    }

    // MARK: Chase pairing

    func testChasePairingIsDroppedWhenTheTransportMovesOtherThanByRolling() {
        let engine = makeEngine(.empty)
        func lock() {
            engine.scheduleChaseLock(MTCChaseLock(
                hostTime: DispatchTime.now().rawValue, timecode: engine.timeline.config.timecode(at: 100)))
        }

        lock()
        XCTAssertTrue(engine.hasChasePairing, "Kept even though the lock could not be scheduled")

        engine.seekToFrame(5)
        XCTAssertFalse(engine.hasChasePairing, "locate")

        lock(); engine.pause()
        XCTAssertFalse(engine.hasChasePairing, "stop")

        lock(); engine.setMTCSynced(false)
        XCTAssertFalse(engine.hasChasePairing, "timecode ended")

        lock(); engine.unloadProject()
        XCTAssertFalse(engine.hasChasePairing, "project unloaded")

        lock(); engine.setMTCSynced(true, controlPlayback: false)
        engine.syncToMTC(engine.timeline.config.timecode(at: 100))
        XCTAssertTrue(engine.hasChasePairing, "A reading where the pairing says is no reason to drop it")
        engine.syncToMTC(engine.timeline.config.timecode(at: 400))
        XCTAssertFalse(engine.hasChasePairing, "A reading it does not predict is a discontinuity")
    }

    // MARK: Output device

    func testEngineFollowsTheDefaultDeviceOnlyWhenItChanges() {
        let engine = makeEngine(.empty)
        var defaultDevice: AudioDeviceID = 9_001
        var present: [String: AudioDeviceID] = [:]
        engine.outputDeviceLookup = PlaybackEngine.OutputDeviceLookup(
            deviceForUID: { present[$0] }, systemDefault: { defaultDevice })
        engine.setAudioOutputDevice(nil)
        let baseline = engine.outputDeviceChangeCount

        engine.outputDevicesDidChange()
        XCTAssertEqual(engine.outputDeviceChangeCount, baseline, "The list changed but the device did not")

        defaultDevice = 9_002
        engine.outputDevicesDidChange()
        XCTAssertEqual(engine.outputDeviceChangeCount, baseline + 1, "The default moved")
        engine.outputDevicesDidChange()
        XCTAssertEqual(engine.outputDeviceChangeCount, baseline + 1, "and is not followed twice")

        // A chosen device that goes away, and comes back.
        present["chosen"] = 9_003
        engine.setAudioOutputDevice("chosen")
        let chosen = engine.outputDeviceChangeCount
        present["chosen"] = nil
        engine.outputDevicesDidChange()
        XCTAssertEqual(engine.outputDeviceChangeCount, chosen + 1, "Unplugged: back to the default")
        present["chosen"] = 9_003
        engine.outputDevicesDidChange()
        XCTAssertEqual(engine.outputDeviceChangeCount, chosen + 2, "Plugged in again: the choice returns")
    }
}

@MainActor
final class PlayerPresentationTests: XCTestCase {
    func testFullScreenUsesSourceDisplayAndClosesWithoutCreatingPopOut() async throws {
        let engine = PlaybackEngine(timeline: .empty)
        let controller = PlayerWindowController()
        controller.configure(playbackEngine: engine, settings: .shared,
                             midiSyncViewModel: MIDISyncViewModel(service: MIDISyncActor()),
                             dragContext: DragContext(), onDropURLs: { _ in }, onDropProviders: { _ in false })
        defer { controller.dismissFullScreen(); controller.hide(); engine.cleanup() }
        XCTAssertFalse(NSScreen.screens.isEmpty)
        var screensExercised = 0
        for requestedScreen in NSScreen.screens {
            let source = NSWindow(contentRect: CGRect(x: requestedScreen.visibleFrame.midX - 320,
                                                     y: requestedScreen.visibleFrame.midY - 180,
                                                     width: 640, height: 360),
                                  styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            source.isReleasedWhenClosed = false
            source.orderFront(nil)
            defer { source.orderOut(nil) }
            // AppKit puts a window where it is allowed to, not always where it
            // was asked: with a second display attached, a window requested on
            // it can come up on the first (the display belongs to another Space,
            // or is not available to this process). What the app promises is
            // that full screen uses the display the *source window is on*, so
            // that is what is checked - against where the window actually landed.
            let sourceScreen = try XCTUnwrap(source.screen)
            if sourceScreen == requestedScreen { screensExercised += 1 }
            let originalFrame = source.frame
            let existingWindows = Set(NSApp.windows.filter(\.isVisible).map(ObjectIdentifier.init))
            controller.showFullScreen(from: source)
            try await Task.sleep(nanoseconds: 200_000_000)
            let surface = try XCTUnwrap(controller.fullScreenView)
            XCTAssertTrue(surface.isInFullScreenMode)
            XCTAssertEqual(surface.window?.screen, sourceScreen)
            XCTAssertEqual(surface.window?.frame, sourceScreen.frame)
            XCTAssertNil(controller.window, "Main fullscreen must never create a pop-out")
            XCTAssertFalse(controller.isPoppedOut)
            XCTAssertFalse(surface.areControlsVisible)
            XCTAssertTrue(source.isVisible)
            XCTAssertEqual(source.frame, originalFrame)
            let additionalWindows = NSApp.windows.filter { $0.isVisible && !existingWindows.contains(ObjectIdentifier($0)) }
            XCTAssertEqual(additionalWindows.count, 1, "No black shielding windows on other displays")
            surface.closeButton.performClick(nil)
            try await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertFalse(controller.isPresentingFullScreen)
            XCTAssertNil(controller.fullScreenView)
            XCTAssertNil(controller.window)
            XCTAssertTrue(source.isVisible)
        }
        XCTAssertGreaterThan(screensExercised, 0, "No display accepted the source window")
    }

    func testPopOutHasNormalChromeAndFullscreenClosesWithoutRestoringIt() async throws {
        let engine = PlaybackEngine(timeline: .empty)
        let controller = PlayerWindowController()
        controller.configure(playbackEngine: engine, settings: .shared,
                             midiSyncViewModel: MIDISyncViewModel(service: MIDISyncActor()),
                             dragContext: DragContext(), onDropURLs: { _ in }, onDropProviders: { _ in false })
        defer { controller.dismissFullScreen(); controller.hide(); engine.cleanup() }
        for screen in NSScreen.screens {
            controller.show(on: screen)
            let window = try XCTUnwrap(controller.window)
            XCTAssertEqual(window.screen, screen)
            XCTAssertEqual(window.contentView?.bounds.size, CGSize(width: 640, height: 360))
            XCTAssertTrue(window.styleMask.contains(.resizable))
            for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                XCTAssertFalse(try XCTUnwrap(window.standardWindowButton(kind)).isHidden)
            }
            let normalFrame = window.frame
            window.standardWindowButton(.zoomButton)?.performClick(nil)
            for _ in 0..<40 {
                if controller.isPresentingFullScreen && !window.isVisible { break }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            XCTAssertTrue(controller.isPresentingFullScreen)
            XCTAssertFalse(controller.isPoppedOut, "Pop-out visibility state must be false during presentation")
            XCTAssertFalse(window.isVisible, "Source window \(window.windowNumber) remains visible; controller owns \(controller.window?.windowNumber ?? -1)")
            XCTAssertEqual(controller.fullScreenView?.window?.screen, screen)
            controller.fullScreenView?.closeButton.performClick(nil)
            for _ in 0..<40 {
                if !controller.isPresentingFullScreen && !window.isVisible { break }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            XCTAssertFalse(controller.isPresentingFullScreen)
            XCTAssertFalse(window.isVisible, "Exit must not reopen the normal pop-out")
            XCTAssertEqual(window.frame, normalFrame)
            controller.show(on: screen)
            XCTAssertEqual(window.frame.size, normalFrame.size)
            window.performClose(nil)
            XCTAssertFalse(controller.isVisible)
        }
    }

    func testBothVideoSurfacesBecomeReadyWithTheSamePlayer() async throws {
        let url = try await TestVideoFileFactory.makeBlackMovie(duration: 1)
        defer { try? FileManager.default.removeItem(at: url) }
        let player = AVPlayer(url: url)
        let surfaces = [VideoSurfaceView(frame: NSRect(x: 0, y: 0, width: 320, height: 240)),
                        VideoSurfaceView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))]
        let windows = surfaces.map { surface in
            let window = NSWindow(contentRect: surface.frame, styleMask: [.borderless],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = surface
            surface.playerLayer.player = player
            window.orderFront(nil)
            return window
        }
        defer {
            player.pause()
            surfaces.forEach { $0.playerLayer.player = nil }
            windows.forEach { $0.orderOut(nil) }
        }
        player.play()
        for _ in 0..<100 {
            if surfaces.allSatisfy({ $0.playerLayer.isReadyForDisplay }) { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(surfaces[0].playerLayer.isReadyForDisplay, "Inline picture must remain available")
        XCTAssertTrue(surfaces[1].playerLayer.isReadyForDisplay, "Pop-out must display the same player")
    }

    func testPopOutSpacebarRoutesOnceToSharedTransport() throws {
        let window = PlayerVideoWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 180),
                                       styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        var toggles = 0
        window.onTogglePlayback = { toggles += 1 }
        func key(_ code: UInt16, repeating: Bool = false) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                          timestamp: 0, windowNumber: window.windowNumber,
                                          context: nil, characters: code == 49 ? " " : "\u{1b}",
                                          charactersIgnoringModifiers: code == 49 ? " " : "\u{1b}",
                                          isARepeat: repeating, keyCode: code))
        }
        window.sendEvent(try key(49))
        window.sendEvent(try key(49, repeating: true))
        XCTAssertEqual(toggles, 1)
        XCTAssertTrue(window.canBecomeKey)
    }
}
