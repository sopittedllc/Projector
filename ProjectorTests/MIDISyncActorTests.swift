//
//  MIDISyncActorTests.swift
//  ProjectorTests
//
//  Tests for MIDISyncActor - MIDI Time Code and Machine Control sync
//
//  Note: MIDISyncActor has complex dependencies on CoreMIDI and MIDIKit.
//  Full testing requires MIDI hardware or virtual ports. These tests
//  focus on protocol conformance and state management.
//

import XCTest
import Combine
import AVFoundation
import MIDIKitCore
import MIDIKitSync
@testable import Projector
import SwiftTimecodeCore

final class MIDISyncActorTests: XCTestCase {

    // MARK: - Protocol Conformance Tests

    func testMIDISyncActorConformsToProtocol() {
        // This test verifies MIDISyncServiceProtocol conformance at compile time
        func useProtocol<T: MIDISyncServiceProtocol>(_ service: T) async {
            // Verify protocol methods exist
            _ = service.syncStateStream
            await service.selectInput(nil)
            await service.refreshAvailableInputs()
            await service.setLocalFrameRate(.fps24)
            await service.updateLocalPlaybackFrame(0)
        }

        // Test passes if compilation succeeds
    }

    // MARK: - MIDISyncState Tests

    func testMIDISyncStateEmpty() {
        // Given: Empty state
        let state = MIDISyncState.empty

        // Then: State has expected empty values
        XCTAssertTrue(state.availableInputs.isEmpty, "Should have no available inputs")
    }

    // MARK: - Timecode Frame Rate Tests

    func testSupportedFrameRates() {
        // Verify common frame rates are supported
        let frameRates: [TimecodeFrameRate] = [
            .fps23_976,
            .fps24,
            .fps25,
            .fps29_97,
            .fps29_97d,
            .fps30,
            .fps30d
        ]

        XCTAssertEqual(frameRates.count, 7, "Should have 7 common frame rates")
    }

    // MARK: - State Stream Tests

    func testStateStreamBroadcastsToMultipleSubscribers() async {
        let actor = MIDISyncActor()
        let firstReady = expectation(description: "First subscriber receives initial state")
        let secondReady = expectation(description: "Second subscriber receives initial state")
        let firstUpdated = expectation(description: "First subscriber receives update")
        let secondUpdated = expectation(description: "Second subscriber receives update")

        let firstTask = Task {
            var receivedInitialState = false
            for await state in actor.syncStateStream {
                if !receivedInitialState {
                    receivedInitialState = true
                    firstReady.fulfill()
                }
                if state.localFrameRate == .fps25 {
                    firstUpdated.fulfill()
                    break
                }
            }
        }

        let secondTask = Task {
            var receivedInitialState = false
            for await state in actor.syncStateStream {
                if !receivedInitialState {
                    receivedInitialState = true
                    secondReady.fulfill()
                }
                if state.localFrameRate == .fps25 {
                    secondUpdated.fulfill()
                    break
                }
            }
        }

        await fulfillment(of: [firstReady, secondReady], timeout: 1.0)
        await actor.setLocalFrameRate(.fps25)
        await fulfillment(of: [firstUpdated, secondUpdated], timeout: 1.0)

        firstTask.cancel()
        secondTask.cancel()
        await actor.stop()
    }
}


// MARK: - What a published reading does

final class MTCReadingActionTests: XCTestCase {

    func testRunningTimecodeIsFollowedOnlyWhileChasing() {
        XCTAssertEqual(
            PlaybackEngine.action(forReadingAt: .fps24, projectRate: .fps24, isMTCSynced: true), .follow)
        XCTAssertEqual(
            PlaybackEngine.action(forReadingAt: .fps24, projectRate: .fps24, isMTCSynced: false), .hold,
            "Not chasing: a Full Frame arrives as an MMC locate, so a reading is never one")
    }

    /// Whatever the receiver's state says, a rate the project cannot follow is held:
    /// the first readings can be published before the state that names the mismatch.
    func testAForeignRateIsHeldInEitherOrder() {
        for isSynced in [true, false] {
            XCTAssertEqual(
                PlaybackEngine.action(forReadingAt: .fps29_97d, projectRate: .fps24, isMTCSynced: isSynced), .hold)
        }
    }

    /// Rates that share whole seconds are placed by clock address, so they are followed.
    func testACompatibleForeignRateIsFollowed() {
        XCTAssertEqual(
            PlaybackEngine.action(forReadingAt: .fps25, projectRate: .fps24, isMTCSynced: true), .follow)
    }

    func testOnlyAHardwareInputThatIsPresentAndUnconnectedNeedsConnecting() {
        let available = ["TO PROJECTOR", "Interface"]
        XCTAssertTrue(MIDISyncActor.shouldReconnect(selected: "Interface", available: available, connected: nil))
        XCTAssertFalse(MIDISyncActor.shouldReconnect(selected: "Interface", available: available, connected: "Interface"),
                       "A working connection is not torn down")
        XCTAssertFalse(MIDISyncActor.shouldReconnect(selected: "Interface", available: ["TO PROJECTOR"], connected: nil),
                       "Unplugged")
        XCTAssertFalse(MIDISyncActor.shouldReconnect(selected: "TO PROJECTOR", available: available, connected: nil))
        XCTAssertFalse(MIDISyncActor.shouldReconnect(selected: nil, available: available, connected: nil))
    }
}

// MARK: - View model publishes only what changed

@MainActor
final class MIDISyncViewModelPublishingTests: XCTestCase {

    private final class FakeService: MIDISyncServiceProtocol, @unchecked Sendable {
        let stream: AsyncStream<MIDISyncState>
        let continuation: AsyncStream<MIDISyncState>.Continuation
        init() { (stream, continuation) = AsyncStream.makeStream(bufferingPolicy: .unbounded) }
        var syncStateStream: AsyncStream<MIDISyncState> { stream }
        func setChaseLockHandler(_ handler: (@MainActor @Sendable (MTCChaseLock) -> Void)?) async {}
        func setMMCCommandHandler(_ handler: (@MainActor @Sendable (MMCCommand) -> Void)?) async {}
        func selectInput(_ name: String?) async {}
        func refreshAvailableInputs() async {}
        func setLocalFrameRate(_ frameRate: TimecodeFrameRate) async {}
        func updateLocalPlaybackFrame(_ frame: Int) async {}
    }

    func testAnUnchangedStateAnnouncesNothingAndAChangeAnnouncesOnce() async throws {
        let service = FakeService()
        let viewModel = MIDISyncViewModel(service: service)
        var announcements = 0
        let cancellable = viewModel.objectWillChange.sink { announcements += 1 }
        defer { cancellable.cancel() }

        func state(_ mtc: MTCSyncState) -> MIDISyncState {
            MIDISyncState(
                mtcState: mtc, mtcTimecode: nil, isReceivingMTC: false, lastMMCCommand: nil,
                selectedInputName: "TO PROJECTOR", availableInputs: ["TO PROJECTOR"], localFrameRate: .fps24)
        }

        service.continuation.yield(state(.idle))
        try await Task.sleep(nanoseconds: 100_000_000)
        let afterFirst = announcements
        XCTAssertGreaterThan(afterFirst, 0, "The first state differs from the defaults")

        for _ in 0..<5 { service.continuation.yield(state(.idle)) }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(announcements, afterFirst, "The same state again must not re-evaluate every observer")

        service.continuation.yield(state(.preSync))
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(announcements, afterFirst + 1, "One property changed, so one announcement")
        XCTAssertEqual(viewModel.mtcState, .preSync)
    }
}

// MARK: - Driven by the real receiver

/// Everything between a DAW's MTC and the engine, wired as `ContentView+Setup`
/// wires it, fed by MIDIKit's own generator through the real `MTCReceiver`.
///
/// Reels are short generated movies and every audio file is silent.
@MainActor
final class MTCReceiverDrivenTests: XCTestCase {

    private final class Counter: @unchecked Sendable { var value = 0 }

    @MainActor
    private final class Rig {
        let engine: PlaybackEngine
        let actor = MIDISyncActor()
        let viewModel: MIDISyncViewModel
        let generator: MTCGenerator
        let seeks = Counter()
        private var bag = Set<AnyCancellable>()

        init(engine: PlaybackEngine) async {
            self.engine = engine
            let actor = self.actor
            viewModel = MIDISyncViewModel(service: actor)
            generator = MTCGenerator(name: "rig") { events in
                Task { await actor.handleMIDIEvents(events) }
            }
            await actor.setChaseLockHandler { [weak engine] lock in engine?.scheduleChaseLock(lock) }
            await actor.setMMCCommandHandler { [weak engine] command in engine?.execute(command) }
            await actor.setLocalFrameRate(engine.timeline.config.frameRate)
            await actor.setupMTCReceiver()

            viewModel.$mtcState
                .removeDuplicates()
                .scan((previous: MTCSyncState.idle, current: MTCSyncState.idle)) { ($0.current, $1) }
                .sink { [weak engine] in engine?.receiveMTCState($0.current, after: $0.previous) }
                .store(in: &bag)
            viewModel.$mtcTimecode
                .compactMap { $0 }
                .removeDuplicates()
                .throttle(for: .milliseconds(50), scheduler: DispatchQueue.main, latest: true)
                .sink { [weak engine] in engine?.receiveMTCReading($0) }
                .store(in: &bag)

            let counter = seeks
            engine.onFrameUpdate = { _ in counter.value += 1 }
        }

        func stop() { generator.stop() }
    }

    private func settle(_ engine: PlaybackEngine) async throws {
        for _ in 0..<150 where engine.currentPlayer?.currentItem?.status != .readyToPlay {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(engine.currentPlayer?.currentItem?.status, .readyToPlay)
        try await Task.sleep(nanoseconds: 300_000_000)
    }

    private func engineWithReel(seconds: Double = 6) async throws -> (PlaybackEngine, VideoReel) {
        let url = try await TestVideoFileFactory.makeBlackMovie(duration: seconds)
        let reel = VideoReel(sourceURL: url, timelineStartFrame: 0, durationFrames: Int(seconds * 24), name: "R")
        return (PlaybackEngine(timeline: Timeline(videoReels: [reel])), reel)
    }

    // MARK: A drop-frame stream against a 24 fps project

    /// The reported bug: every reading, every 50ms, was read as a locate.
    func testMismatchedRateTimecodeNeitherMovesThePlayheadNorTakesTheTransport() async throws {
        let (engine, _) = try await engineWithReel()
        defer { engine.cleanup() }
        engine.seekToFrame(60)
        try await settle(engine)
        let rig = await Rig(engine: engine)
        rig.seeks.value = 0

        let start = try Timecode(.string("01:01:00;04"), at: .fps29_97d)
        rig.generator.start(now: start)
        try await Task.sleep(nanoseconds: 1_500_000_000)

        XCTAssertEqual(rig.viewModel.mtcState, .incompatibleFrameRate, "The mismatch warning stays up")
        XCTAssertEqual(engine.currentFrame, 60, "Timecode at a rate this project cannot follow must not move the playhead")
        XCTAssertFalse(engine.isInGap)
        XCTAssertEqual(rig.seeks.value, 0, "and must not seek at all")
        XCTAssertFalse(rig.viewModel.isExternallyControlled, "It must not lock the user out of their own transport")

        // The local transport still works while the DAW keeps sending.
        engine.play()
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertTrue(engine.isPlaying)
        XCTAssertGreaterThan(engine.currentFrame, 60 + 6, "Local playback must advance")
        rig.stop()
        engine.pause()
    }

    // MARK: Full Frame

    /// A Full Frame is a locate and seeks once, not once as a command and again as a reading.
    func testFullFrameLocatesOnce() async throws {
        let (engine, _) = try await engineWithReel()
        defer { engine.cleanup() }
        engine.seekToFrame(10)
        try await settle(engine)
        let rig = await Rig(engine: engine)
        rig.seeks.value = 0

        rig.generator.locateBehavior = .always
        rig.generator.locate(to: engine.timeline.config.timecode(at: 120))
        try await Task.sleep(nanoseconds: 500_000_000)

        XCTAssertEqual(engine.currentFrame, 120)
        XCTAssertEqual(rig.seeks.value, 1)
    }

    /// At another rate it is placed by clock address. At 29.97 drop against a 24 fps project the
    /// receiver discards the Full Frame as incompatible, so only the raw parser delivers it.
    func testFullFrameAtAnotherRateLocatesOnceByClockAddress() async throws {
        for (rate, text) in [(TimecodeFrameRate.fps25, "00:59:51:00"), (.fps29_97d, "00:59:51;00")] {
            let (engine, _) = try await engineWithReel()
            defer { engine.cleanup() }
            engine.seekToFrame(10)
            try await settle(engine)
            let rig = await Rig(engine: engine)
            rig.seeks.value = 0

            rig.generator.locateBehavior = .always
            rig.generator.locate(to: try Timecode(.string(text), at: rate))
            try await Task.sleep(nanoseconds: 500_000_000)

            XCTAssertEqual(engine.currentFrame, 24, "\(text) at \(rate) is one second after the 24 fps timeline start")
            XCTAssertEqual(rig.seeks.value, 1, "\(text) at \(rate)")
        }
    }

    // MARK: Matching rates

    /// Picture of the reel under the playhead, in timeline frames, from the player's own clock.
    private func pictureFrame(_ engine: PlaybackEngine, _ reel: VideoReel) -> Double {
        reel.sourceFrameRate.fps * (engine.currentPlayer?.currentTime().seconds ?? 0) + Double(reel.timelineStartFrame)
    }

    /// Median distance, in frames, between picture and where the DAW is.
    private func pictureError(
        _ engine: PlaybackEngine, _ reel: VideoReel, startFrame: Int, began: Date, samples: Int = 5
    ) async throws -> Double {
        var errors: [Double] = []
        for _ in 0..<samples {
            let want = Double(startFrame) + Date().timeIntervalSince(began) * 24
            errors.append(abs(pictureFrame(engine, reel) - want))
            try await Task.sleep(nanoseconds: 120_000_000)
        }
        return errors.sorted()[errors.count / 2]
    }

    /// The path that already worked, kept working: the reel is loaded and the chase is scheduled.
    func testMatchingRatesLockWithPictureOnTheTransport() async throws {
        let (engine, reel) = try await engineWithReel()
        defer { engine.cleanup() }
        engine.seekToFrame(24)
        try await settle(engine)
        let rig = await Rig(engine: engine)

        let began = Date()
        rig.generator.start(now: engine.timeline.config.timecode(at: 48))
        try await Task.sleep(nanoseconds: 1_200_000_000)

        XCTAssertTrue(engine.isMTCSynced)
        XCTAssertEqual(engine.currentPlayer?.rate, 1)
        let error = try await pictureError(engine, reel, startFrame: 48, began: began)
        XCTAssertLessThanOrEqual(error, 1.0, "picture is \(error) frames from timecode")
        rig.stop()
    }

    /// The reel had to load after timecode began: picture settled two frames behind for good.
    func testAReelThatHasToLoadStartsOnTheTransport() async throws {
        let (engine, reel) = try await engineWithReel()
        defer { engine.cleanup() }
        XCTAssertNil(engine.currentPlayer, "Nothing is loaded")
        let rig = await Rig(engine: engine)

        let began = Date()
        rig.generator.start(now: engine.timeline.config.timecode(at: 48))
        try await Task.sleep(nanoseconds: 1_300_000_000)

        XCTAssertEqual(engine.currentPlayer?.rate, 1)
        XCTAssertEqual(engine.mtcReelLoadsStarted, 1, "One load, not one per reading")
        let error = try await pictureError(engine, reel, startFrame: 48, began: began)
        XCTAssertLessThanOrEqual(error, 1.0, "picture is \(error) frames from timecode")
        rig.stop()
    }

    // MARK: MMC Stop

    func testMMCStopStopsInPlace() async throws {
        let (engine, _) = try await engineWithReel()
        defer { engine.cleanup() }
        engine.seekToFrame(48)
        try await settle(engine)
        engine.play()
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertGreaterThan(engine.currentFrame, 48)

        engine.execute(.stop)
        let stoppedAt = engine.currentFrame
        try await Task.sleep(nanoseconds: 300_000_000)

        XCTAssertFalse(engine.isPlaying)
        XCTAssertGreaterThan(stoppedAt, 0, "Not the timeline head")
        XCTAssertEqual(engine.currentFrame, stoppedAt)
        XCTAssertFalse(engine.transportOverride, "A DAW's Stop is not the user's")
    }
}
