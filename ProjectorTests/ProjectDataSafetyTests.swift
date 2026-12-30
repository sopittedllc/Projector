//
//  ProjectDataSafetyTests.swift
//  ProjectorTests
//
//  Project data and media: extracted audio tracks that come back on their own,
//  undo that keeps files where they were moved to, relinking, optimizing,
//  Broadcast Wave timecode, and imports that outlive the project they began in.
//  Fixtures are generated; none names real material.
//

import AVFoundation
import XCTest
@testable import Projector

// MARK: - Helpers

@MainActor
private func makeReadableFile(named name: String = UUID().uuidString, ext: String = "mov") throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(name).\(ext)")
    try Data(repeating: 0x11, count: 64).write(to: url)
    return url
}

/// A clip that belongs to track `trackIndex` of a video.
private func videoTrackClip(
    id: UUID = UUID(),
    source: URL,
    trackIndex: Int,
    extracted: URL? = nil,
    start: Int = 0,
    duration: Int = 240
) -> AudioClip {
    AudioClip(
        id: id,
        sourceURL: source,
        timelineStartFrame: start,
        durationFrames: duration,
        sourceType: .videoTrack,
        sourceTrackIndex: trackIndex,
        extractedAudioURL: extracted
    )
}

private func timeline(with clips: [AudioClip], reels: [VideoReel] = []) -> Timeline {
    var lane = AudioLane(name: "Video audio")
    clips.forEach { lane.addClip($0) }
    return Timeline(config: .default, videoReels: reels, audioLanes: [lane])
}

/// Writes a file where the extractor would, so cleanup treats it as its own.
private func makeManagedExtractedFile(for clipId: UUID, track: Int) throws -> URL {
    let name = "multitrack-\(clipId.uuidString.prefix(8))-track\(track).caf"
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
    try Data(repeating: 0x22, count: 32).write(to: url)
    return url
}

// MARK: - Extracted tracks (items 1 and 13)

@MainActor
final class ExtractedTrackRecoveryTests: XCTestCase {

    private var manager: TimelineManager!
    private var document: ProjectDocument!
    private var source: URL!
    private var created: [URL] = []

    override func setUpWithError() throws {
        manager = TimelineManager()
        document = ProjectDocument()
        source = try makeReadableFile()
        created = [source]
        // The same hook the app installs: the manager's timeline reaches the document.
        manager.onTimelineChanged = { [manager, document] in
            document!.timeline = manager!.timeline
        }
    }

    override func tearDownWithError() throws {
        created.forEach { try? FileManager.default.removeItem(at: $0) }
    }

    private func install(_ timeline: Timeline) {
        manager.replaceProjectTimeline(timeline)
        manager.markClean()
        document.markClean()
    }

    /// An extractor that writes a stand-in file where the real one would.
    private func fakeExtractor(calls: @escaping @Sendable () -> Void = {}) -> @Sendable (URL, Int, UUID) async throws -> URL {
        { _, track, clipId in
            calls()
            let url = try makeManagedExtractedFile(for: clipId, track: track)
            return url
        }
    }

    func testMissingTrackIsExtractedAgainWithoutMarkingTheProjectChanged() async throws {
        let clipId = UUID()
        install(timeline(with: [videoTrackClip(id: clipId, source: source, trackIndex: 2)]))
        manager.trackExtractor = fakeExtractor()
        var ready: [UUID] = []
        manager.onExtractedTrackReady = { ready.append($0) }

        manager.reextractMissingTracks()
        await manager.waitForExtractions()

        let clip = try XCTUnwrap(manager.timeline.audioLanes.first?.clips.first)
        let url = try XCTUnwrap(clip.extractedAudioURL, "The clip should name its remade file")
        created.append(url)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(ready, [clipId], "Playback is told the clip's audio exists again")
        XCTAssertFalse(manager.hasChanges, "Remaking a cache is not an edit")
        XCTAssertFalse(document.hasUnsavedChanges, "The document must not show unsaved changes")
    }

    func testTracksThatAreNotMissingAreLeftAlone() async throws {
        let present = try makeManagedExtractedFile(for: UUID(), track: 1)
        created.append(present)
        let plain = videoTrackClip(source: source, trackIndex: 0)
        let hasFile = videoTrackClip(source: source, trackIndex: 1, extracted: present)
        install(timeline(with: [plain, hasFile]))

        XCTAssertTrue(manager.clipsNeedingExtraction().isEmpty)
    }

    func testClipWhoseVideoIsMissingIsNotAttempted() {
        let gone = URL(fileURLWithPath: "/nonexistent/\(UUID().uuidString).mov")
        install(timeline(with: [videoTrackClip(source: gone, trackIndex: 1)]))

        XCTAssertTrue(manager.clipsNeedingExtraction().isEmpty, "The missing-file flow owns this one")
    }

    func testFailureIsReportedOnceAndNotRetriedOnEveryEdit() async throws {
        struct Boom: LocalizedError { var errorDescription: String? { "writer failed" } }
        install(timeline(with: [videoTrackClip(source: source, trackIndex: 1)]))
        var attempts = 0
        manager.trackExtractor = { _, _, _ in attempts += 1; throw Boom() }
        var messages: [String] = []
        manager.onTrackExtractionFailed = { messages.append($0) }

        manager.reextractMissingTracks()
        await manager.waitForExtractions()
        // An ordinary edit afterwards must not start the same doomed extraction again.
        manager.timeline.config = manager.timeline.config
        manager.reextractMissingTracks()
        await manager.waitForExtractions()

        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(messages.count, 1)
        XCTAssertTrue(messages[0].contains("writer failed"))
        XCTAssertNil(manager.timeline.audioLanes.first?.clips.first?.extractedAudioURL)
    }

    func testResultForAClipThatIsGoneIsDiscarded() async throws {
        install(timeline(with: [videoTrackClip(source: source, trackIndex: 1)]))
        var produced: URL?
        manager.trackExtractor = { [weak manager] _, track, clipId in
            let url = try makeManagedExtractedFile(for: clipId, track: track)
            produced = url
            // The reel is deleted while its audio is still being made.
            await MainActor.run { manager?.timeline.audioLanes = [] }
            return url
        }

        manager.reextractMissingTracks()
        await manager.waitForExtractions()

        let url = try XCTUnwrap(produced)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "Nothing refers to it, so it is removed")
    }

    // MARK: Deleting and undoing

    func testRemovingAClipDeletesItsOwnExtractedFileOnly() throws {
        let clipId = UUID()
        let ours = try makeManagedExtractedFile(for: clipId, track: 1)
        // A user's file that a hand-edited project names as extracted audio.
        let users = FileManager.default.temporaryDirectory.appendingPathComponent("interview-\(UUID().uuidString).caf")
        try Data([1, 2, 3]).write(to: users)
        created += [ours, users]
        let other = videoTrackClip(source: source, trackIndex: 1, extracted: users)
        install(timeline(with: [videoTrackClip(id: clipId, source: source, trackIndex: 1, extracted: ours), other]))
        let laneId = try XCTUnwrap(manager.timeline.audioLanes.first?.id)

        manager.removeAudioClip(clipId: clipId, fromLane: laneId)
        manager.removeAudioClip(clipId: other.id, fromLane: laneId)

        XCTAssertFalse(FileManager.default.fileExists(atPath: ours.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: users.path), "Only the extractor's own files are ever deleted")
    }

    func testUndoingADeleteBringsTheExtractedTrackBack() async throws {
        let clipId = UUID()
        let extracted = try makeManagedExtractedFile(for: clipId, track: 1)
        created.append(extracted)
        install(timeline(with: [videoTrackClip(id: clipId, source: source, trackIndex: 1, extracted: extracted)]))
        let snapshot = manager.timeline
        let laneId = try XCTUnwrap(snapshot.audioLanes.first?.id)
        manager.trackExtractor = fakeExtractor()

        manager.removeAudioClip(clipId: clipId, fromLane: laneId)
        XCTAssertFalse(FileManager.default.fileExists(atPath: extracted.path))

        manager.restoreTimeline(snapshot)
        await manager.waitForExtractions()

        let restored = try XCTUnwrap(manager.timeline.audioLanes.first?.clips.first)
        let url = try XCTUnwrap(restored.extractedAudioURL)
        created.append(url)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "Undo must not leave the track silent")
    }
}

// MARK: - Undo and repointed files (item 4)

@MainActor
final class UndoKeepsRepointsTests: XCTestCase {

    func testRestoreKeepsWhereFilesWereMovedButUndoesTheEdit() throws {
        let original = URL(fileURLWithPath: "/Volumes/Outside/take.mov")
        let copy = URL(fileURLWithPath: "/Projects/Cut/Media/take.mov")
        let reel = VideoReel(sourceURL: original, timelineStartFrame: 0, durationFrames: 240)
        let clip = videoTrackClip(source: original, trackIndex: 0)
        let manager = TimelineManager(timeline: timeline(with: [clip], reels: [reel]))
        let snapshot = manager.timeline

        // An edit after the snapshot, then the copy landing.
        manager.moveVideoReel(id: reel.id, to: 480)
        manager.updateVideoReelURL(id: reel.id, newURL: copy)
        let laneId = try XCTUnwrap(manager.timeline.audioLanes.first?.id)
        manager.updateAudioClipURL(clipId: clip.id, inLane: laneId, newURL: copy)

        manager.restoreTimeline(snapshot)

        let restoredReel = try XCTUnwrap(manager.timeline.videoReels.first)
        XCTAssertEqual(restoredReel.timelineStartFrame, 0, "The edit is undone")
        XCTAssertEqual(restoredReel.sourceURL.path, copy.path, "The file stays where it was moved to")
        XCTAssertEqual(manager.timeline.audioLanes.first?.clips.first?.sourceURL.path, copy.path)
    }

    func testPlainSnapshotAssignmentWouldHaveRestoredTheOldPath() {
        // The behaviour restoreTimeline exists to avoid, pinned so it is not mistaken for a no-op.
        let original = URL(fileURLWithPath: "/Volumes/Outside/take.mov")
        let reel = VideoReel(sourceURL: original, timelineStartFrame: 0, durationFrames: 240)
        let manager = TimelineManager(timeline: Timeline(videoReels: [reel]))
        let snapshot = manager.timeline
        manager.updateVideoReelURL(id: reel.id, newURL: URL(fileURLWithPath: "/Projects/Cut/Media/take.mov"))

        manager.timeline = snapshot

        XCTAssertEqual(manager.timeline.videoReels.first?.sourceURL.path, original.path)
    }

    func testRecordIsResetWhenAnotherProjectIsOpened() {
        let original = URL(fileURLWithPath: "/Volumes/Outside/take.mov")
        let reel = VideoReel(sourceURL: original, timelineStartFrame: 0, durationFrames: 240)
        let manager = TimelineManager(timeline: Timeline(videoReels: [reel]))
        manager.updateVideoReelURL(id: reel.id, newURL: URL(fileURLWithPath: "/Projects/Cut/Media/take.mov"))

        // The same reel id appears in the next project (reopening the same file).
        manager.replaceProjectTimeline(Timeline(videoReels: [reel]))
        manager.restoreTimeline(Timeline(videoReels: [reel]))

        XCTAssertEqual(manager.timeline.videoReels.first?.sourceURL.path, original.path,
                       "A repoint from the closed project must not leak into the open one")
    }
}

// MARK: - Removing reels with their audio (item 10)

@MainActor
final class RemoveReelsWithAudioTests: XCTestCase {

    func testLinkedAudioAndOwnedLanesGoWithTheReelAndOthersStay() throws {
        let source = URL(fileURLWithPath: "/Projects/Cut/Media/reel.mov")
        let reel = VideoReel(sourceURL: source, timelineStartFrame: 0, durationFrames: 240)
        let linked = videoTrackClip(source: source, trackIndex: 0)
        let music = AudioClip(
            sourceURL: URL(fileURLWithPath: "/Projects/Cut/Media/music.wav"),
            timelineStartFrame: 0, durationFrames: 240
        )

        var videoLane = AudioLane(name: "Reel audio")
        videoLane.addClip(linked)
        var musicLane = AudioLane(name: "Music")
        musicLane.addClip(music)
        let userEmptyLane = AudioLane(name: "Mine, empty on purpose")
        var owned = AudioLane(name: "Owned by the reel")
        owned.ownerVideoReelId = reel.id

        let manager = TimelineManager(timeline: Timeline(
            videoReels: [reel], audioLanes: [videoLane, musicLane, userEmptyLane, owned]
        ))

        manager.removeVideoReelsWithAudio(ids: [reel.id])

        XCTAssertTrue(manager.timeline.videoReels.isEmpty)
        let names = manager.timeline.audioLanes.map(\.name)
        XCTAssertEqual(names, ["Music", "Mine, empty on purpose"],
                       "The reel's audio lane and owned lane go; an unrelated lane and an empty lane the user made stay")
        XCTAssertEqual(manager.timeline.audioLanes.first?.clips.map(\.id), [music.id])
    }
}

// MARK: - Document dirtiness (items 1 and 5)

@MainActor
final class DocumentDirtinessTests: XCTestCase {

    func testOnlyAnExtractedPathChangingDoesNotMarkTheDocument() {
        let document = ProjectDocument()
        let source = URL(fileURLWithPath: "/x/reel.mov")
        document.timeline = timeline(with: [videoTrackClip(source: source, trackIndex: 1)])
        document.markClean()

        var changed = document.timeline
        changed.audioLanes[0].clips[0].extractedAudioURL = URL(fileURLWithPath: "/tmp/multitrack-aaaa-track1.caf")
        document.timeline = changed

        XCTAssertFalse(document.hasUnsavedChanges)
    }

    func testARealEditStillMarksTheDocument() {
        let document = ProjectDocument()
        document.timeline = timeline(with: [videoTrackClip(source: URL(fileURLWithPath: "/x/reel.mov"), trackIndex: 1)])
        document.markClean()

        var changed = document.timeline
        changed.audioLanes[0].clips[0].timelineStartFrame += 1
        document.timeline = changed

        XCTAssertTrue(document.hasUnsavedChanges)
    }

    func testInstallingAnEmptyTimelineOverAnEmptyOneIsNotAnEdit() {
        let document = ProjectDocument()
        document.newProject()
        document.timeline = .empty
        XCTAssertFalse(document.hasUnsavedChanges, "File > New must not open showing unsaved changes")
    }
}

// MARK: - Media library undo and imports (items 3 and 12)

@MainActor
final class MediaLibraryRestoreTests: XCTestCase {

    func testUndoneRemovalReachesTheDocumentsCopy() {
        let library = ProjectMediaLibrary()
        let document = ProjectDocument()
        library.onLibraryChanged = { document.mediaLibrary = library.exportItems() }
        let kept = MediaItem(url: URL(fileURLWithPath: "/m/a.mov"), type: .video, duration: 1)
        let removed = MediaItem(url: URL(fileURLWithPath: "/m/b.mov"), type: .video, duration: 1)
        library.load(items: [kept, removed])
        document.mediaLibrary = library.exportItems()
        let before = library.exportItems()

        library.removeItem(id: removed.id)
        XCTAssertEqual(document.mediaLibrary.map(\.id), [kept.id])

        library.restoreItems(before)

        XCTAssertEqual(library.items.map(\.id), [kept.id, removed.id])
        XCTAssertEqual(document.mediaLibrary.map(\.id), [kept.id, removed.id],
                       "The next save must not drop what undo brought back")
    }

    func testRestoreKeepsAnItemsCurrentFileWhenItWasRepointedMeanwhile() {
        let library = ProjectMediaLibrary()
        let kept = MediaItem(url: URL(fileURLWithPath: "/outside/a.mov"), type: .video, duration: 1)
        let removed = MediaItem(url: URL(fileURLWithPath: "/outside/b.mov"), type: .video, duration: 1)
        library.load(items: [kept, removed])
        let before = library.exportItems()

        library.removeItem(id: removed.id)
        library.updateItemURL(id: kept.id, newURL: URL(fileURLWithPath: "/project/Media/a.mov"))
        library.restoreItems(before)

        XCTAssertEqual(library.item(withId: kept.id)?.url.path, "/project/Media/a.mov")
        XCTAssertNotNil(library.item(withId: removed.id))
    }

    func testImportFinishingAfterAnotherProjectLoadedDoesNotLandInIt() async throws {
        let wav = try TestAudioFileFactory.makeSineWaveFile(duration: 0.5)
        defer { try? FileManager.default.removeItem(at: wav) }
        let library = ProjectMediaLibrary()

        let importing = Task { @MainActor in try await library.importFile(from: wav) }
        await Task.yield()
        library.load(items: []) // another project opened while the file was being read

        do {
            _ = try await importing.value
            XCTFail("The import belongs to a project that is gone")
        } catch is CancellationError {
            // expected
        }
        XCTAssertTrue(library.items.isEmpty)
    }

    func testReelAddedAfterAnotherProjectOpenedIsRefused() async throws {
        let wav = try TestAudioFileFactory.makeSineWaveFile(duration: 0.5)
        defer { try? FileManager.default.removeItem(at: wav) }
        var lane = AudioLane(name: "A")
        lane.colorIndex = 0
        let manager = TimelineManager(timeline: Timeline(audioLanes: [lane]))

        let adding = Task { @MainActor in try await manager.addAudioClip(from: wav, toLane: lane.id, at: 0) }
        await Task.yield()
        manager.replaceProjectTimeline(Timeline(audioLanes: [lane]))

        do {
            _ = try await adding.value
            XCTFail("A clip for the old project must not be added to the new one")
        } catch is CancellationError {
            // expected
        }
        XCTAssertEqual(manager.timeline.audioLanes.first?.clips.count, 0)
    }
}

// MARK: - Relinking (item 7)

@MainActor
final class RelinkEveryReferenceTests: XCTestCase {

    func testOneLocatedFileFixesTheItemTheReelAndItsAudio() throws {
        let missing = URL(fileURLWithPath: "/Volumes/Gone/reel_01.mov")
        let found = try makeReadableFile(named: "found-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: found) }

        let item = MediaItem(url: missing, type: .video, duration: 10)
        let library = ProjectMediaLibrary(items: [item])
        let reel = VideoReel(mediaItemId: item.id, sourceURL: missing, timelineStartFrame: 0, durationFrames: 240)
        let manager = TimelineManager(timeline: timeline(
            with: [videoTrackClip(source: missing, trackIndex: 0), videoTrackClip(source: missing, trackIndex: 1)],
            reels: [reel]
        ))
        let service = MissingFileResolutionService(mediaLibrary: library, timelineManager: manager, projectDocument: ProjectDocument())
        XCTAssertTrue(service.checkForMissingFiles())
        XCTAssertEqual(service.missingFiles.count, 4, "item, reel and two clips all name the one path")

        service.relink(path: missing.path, to: found)

        XCTAssertEqual(library.items.first?.url.path, found.path)
        XCTAssertEqual(manager.timeline.videoReels.first?.sourceURL.path, found.path)
        XCTAssertEqual(manager.timeline.audioLanes.first?.clips.map(\.sourceURL.path), [found.path, found.path])
        XCTAssertEqual(service.missingFiles.count, 1, "Only the entry being answered is left; the others no longer need finding")
    }
}

// MARK: - Copy-in across Save As (item 11)

@MainActor
final class CopyInSaveAsTests: XCTestCase {

    func testItemAttachedWhileCopyingStillFollowsTheCopyAfterSaveAs() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("CopyInSaveAs-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let firstPackage = root.appendingPathComponent("A/A.projector")
        let secondPackage = root.appendingPathComponent("B/B.projector")
        let sources = root.appendingPathComponent("Elsewhere")
        try FileManager.default.createDirectory(at: firstPackage.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: secondPackage.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
        let source = sources.appendingPathComponent("take.mov")
        try Data(repeating: 0x42, count: 2048).write(to: source)

        let first = MediaItem(url: source, type: .video, duration: 10)
        let second = MediaItem(url: source, type: .video, duration: 10)
        let library = ProjectMediaLibrary(items: [first, second])
        let manager = TimelineManager()
        let document = ProjectDocument()
        try document.save(to: firstPackage)
        let coordinator = MediaCopyInCoordinator(mediaLibrary: library, timelineManager: manager, projectDocument: document)

        var fired = false
        coordinator.afterCopyHook = {
            guard !fired else { return }
            fired = true
            // A second item names the file while its copy is being made...
            coordinator.enqueue(second)
            // ...and the project is saved somewhere else before the copy is settled.
            try? document.save(to: secondPackage)
        }

        coordinator.enqueue(first)
        await coordinator.waitUntilIdle()

        let landed = ProjectFolders.mediaFolder(forProjectAt: secondPackage).appendingPathComponent("take.mov").standardizedFileURL.path
        XCTAssertTrue(FileManager.default.fileExists(atPath: landed))
        XCTAssertEqual(library.items.map { $0.url.standardizedFileURL.path }, [landed, landed],
                       "Both items follow the copy made in the new folder")
    }
}

// MARK: - Optimize (items 6 and 8)

private actor CancellingOptimizer: MediaOptimizationServiceProtocol {
    let analysis: ProjectAnalysisResult
    let outcome: Error

    init(analysis: ProjectAnalysisResult, outcome: Error) {
        self.analysis = analysis
        self.outcome = outcome
    }

    func analyzeProject(mediaItems: [MediaItem]) async throws -> ProjectAnalysisResult { analysis }

    func optimizeMedia(
        items: [MediaAnalysisItem],
        options: OptimizationOptions,
        progressHandler: @escaping @Sendable (OptimizationProgress) async -> Void
    ) async throws -> OptimizationResult { throw outcome }

    func cancel() async {}
}

@MainActor
final class CancelledOptimizeTests: XCTestCase {

    private var root: URL!
    private var package: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("CancelOpt-\(UUID().uuidString)")
        package = root.appendingPathComponent("Cut/Cut.projector")
        try FileManager.default.createDirectory(at: package.deletingLastPathComponent(), withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private struct Setup {
        let viewModel: OptimizationViewModel
        let library: ProjectMediaLibrary
        let item: MediaItem
        let analysisItem: MediaAnalysisItem
    }

    private func makeViewModel(outcome: (MediaAnalysisItem, MediaItem) -> Error) throws -> Setup {
        let item = MediaItem(url: URL(fileURLWithPath: "/outside/a.mov"), type: .video, duration: 10)
        let analysisItem = MediaAnalysisItem(
            mediaItemId: item.id, sourceURL: item.url, sourceBookmark: nil, displayName: "a",
            originalSize: 1000, estimatedOptimizedSize: 100, isVideo: true, needsOptimization: true
        )
        let analysis = ProjectAnalysisResult(items: [analysisItem], totalOriginalSize: 1000, estimatedOptimizedSize: 100)
        let library = ProjectMediaLibrary(items: [item])
        let document = ProjectDocument()
        try document.save(to: package)
        let viewModel = OptimizationViewModel(
            service: CancellingOptimizer(analysis: analysis, outcome: outcome(analysisItem, item)),
            mediaLibrary: library,
            projectDocument: document,
            timelineManager: TimelineManager()
        )
        return Setup(viewModel: viewModel, library: library, item: item, analysisItem: analysisItem)
    }

    private func waitForState(_ viewModel: OptimizationViewModel, _ wanted: (OptimizationViewModel.State) -> Bool) async throws {
        for _ in 0..<200 where !wanted(viewModel.state) {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(wanted(viewModel.state), "Timed out in state \(viewModel.state)")
    }

    func testFilesFinishedBeforeACancelAreKeptAndCancelIsNotAnError() async throws {
        let optimizedURL = root.appendingPathComponent("Optimized Media/a.mov")
        let setup = try makeViewModel { analysisItem, item in
            let done = OptimizedItemResult(
                mediaItemId: item.id, displayName: "a", originalSize: 1000, optimizedSize: 100,
                originalURL: item.url, optimizedURL: optimizedURL, isVideo: true,
                frameRate: 24, sampleRate: 48000, success: true
            )
            let partial = OptimizationResult(
                itemResults: [done], optimizedCount: 1, skippedCount: 0, failedCount: 0,
                totalSavedBytes: 900, optimizedMediaFolder: optimizedURL.deletingLastPathComponent()
            )
            return OptimizationCancelledWithResults(result: partial)
        }

        setup.viewModel.analyze()
        try await waitForState(setup.viewModel) { $0 == .ready }
        setup.viewModel.startOptimization()
        try await waitForState(setup.viewModel) { $0 == .idle }

        XCTAssertFalse(setup.viewModel.state.isError)
        XCTAssertEqual(setup.library.item(withId: setup.item.id)?.url.path, optimizedURL.path,
                       "The project follows the file that finished")
        XCTAssertEqual(setup.library.item(withId: setup.item.id)?.isOptimized, true)
    }

    func testCancelWithNothingFinishedIsNotShownAsAnError() async throws {
        let setup = try makeViewModel { _, _ in MediaOptimizationError.cancelled }

        setup.viewModel.analyze()
        try await waitForState(setup.viewModel) { $0 == .ready }
        setup.viewModel.startOptimization()
        try await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(setup.viewModel.state, .idle)
        XCTAssertEqual(setup.library.item(withId: setup.item.id)?.url.path, "/outside/a.mov")
    }

    func testFreeSpaceIsReadFromTheOutputsVolumeEvenBeforeTheFolderExists() throws {
        let notYetThere = root.appendingPathComponent("Cut/Optimized Media/deeper")
        XCTAssertFalse(FileManager.default.fileExists(atPath: notYetThere.path))

        let free = try MediaOptimizationService.availableDiskSpace(forFolder: notYetThere)

        XCTAssertNotNil(free)
        XCTAssertGreaterThan(free ?? 0, 0)
    }
}

// MARK: - Broadcast Wave timecode (item 9)

final class BroadcastWaveTimecodeTests: XCTestCase {

    /// A minimal mono 16-bit WAV with a `bext` chunk.
    private func makeBWF(timeReference: UInt64, originationTime: String = "14:32:07", sampleRate: UInt32 = 48000) throws -> URL {
        func le32(_ v: UInt32) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
        func le16(_ v: UInt16) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
        func le64(_ v: UInt64) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }

        var bext = Data(count: 338)
        bext.replaceSubrange(330..<338, with: Array(originationTime.utf8.prefix(8)))
        bext.append(le64(timeReference))
        bext.append(Data(count: 602 - bext.count))

        var fmt = Data()
        fmt += le16(1) + le16(1) + le32(sampleRate) + le32(sampleRate * 2) + le16(2) + le16(16)

        let samples = Data(count: 480)
        var body = Data("WAVE".utf8)
        body += Data("fmt ".utf8) + le32(UInt32(fmt.count)) + fmt
        body += Data("bext".utf8) + le32(UInt32(bext.count)) + bext
        body += Data("data".utf8) + le32(UInt32(samples.count)) + samples

        var file = Data("RIFF".utf8) + le32(UInt32(body.count))
        file += body
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("stem-\(UUID().uuidString).wav")
        try file.write(to: url)
        return url
    }

    func testStemIsPlacedFromExactSecondsOnTheProjectsGrid() async throws {
        // One hour and 0.03 s: 0.75 of a frame at 25 fps.
        let url = try makeBWF(timeReference: 3600 * 48000 + 1440)
        defer { try? FileManager.default.removeItem(at: url) }

        let result = await EmbeddedTimecodeService().detectTimecode(from: url, bookmark: nil)

        let detected = try XCTUnwrap(result)
        XCTAssertEqual(detected.exactSeconds ?? 0, 3600.03, accuracy: 0.0001)
        XCTAssertEqual(detected.convertedFrames(to: 25), 90001, "0.75 of a frame rounds to the frame, not under it")
        XCTAssertEqual(detected.convertedFrames(to: 30), 108001)
        XCTAssertEqual(detected.convertedFrames(to: 24), 86401)
    }

    func testStemStampedOneHourLandsOnTheHourAtNTSCRates() async throws {
        // An hour of 23.976 or 29.97 non-drop timecode lasts 3603.6 seconds.
        let url = try makeBWF(timeReference: 172_972_800)
        defer { try? FileManager.default.removeItem(at: url) }

        let result = await EmbeddedTimecodeService().detectTimecode(from: url, bookmark: nil)

        let detected = try XCTUnwrap(result)
        XCTAssertEqual(detected.convertedFrames(to: 24000.0 / 1001.0), 24 * 3600)
        XCTAssertEqual(detected.convertedFrames(to: 23.976), 24 * 3600)
        XCTAssertEqual(detected.convertedFrames(to: 30000.0 / 1001.0), 30 * 3600)
    }

    func testOriginationTimeAloneIsNotATimecode() async throws {
        // Created at 14:32:07; says nothing about where the file belongs.
        let url = try makeBWF(timeReference: 0, originationTime: "14:32:07")
        defer { try? FileManager.default.removeItem(at: url) }

        let result = await EmbeddedTimecodeService().detectTimecode(from: url, bookmark: nil)

        XCTAssertNil(result)
    }

    func testResultsWithoutExactSecondsConvertAsBefore() {
        let result = EmbeddedTimecodeResult(
            timecodeFrames: 101091, formattedTimecode: "", source: .quickTimeTrack, frameRate: 24000.0 / 1001.0, isDropFrame: false
        )
        XCTAssertEqual(result.convertedFrames(to: 24.0), 101091)
    }
}

// MARK: - Extracted files of a source used twice

@MainActor
final class SharedSourceExtractionTests: XCTestCase {

    /// One video placed twice: removing one placement must leave the other's audio.
    func testRemovingOneReelKeepsTheExtractedAudioOfAnotherOnTheSameSource() throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("shared-\(UUID().uuidString).mov")
        func extracted() throws -> URL {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("multitrack-\(UUID().uuidString).caf")
            try Data([0]).write(to: url)
            return url
        }
        let files = [try extracted(), try extracted()]
        defer { files.forEach { try? FileManager.default.removeItem(at: $0) } }
        let reels = [0, 100].map { VideoReel(sourceURL: source, timelineStartFrame: $0, durationFrames: 50) }
        let clips = zip(reels, files).map { reel, file -> AudioClip in
            var clip = AudioClip(sourceURL: source, timelineStartFrame: reel.timelineStartFrame, durationFrames: 50)
            clip.sourceType = .videoTrack
            clip.sourceTrackIndex = 1
            clip.extractedAudioURL = file
            return clip
        }
        let manager = TimelineManager()
        manager.timeline = Timeline(videoReels: reels, audioLanes: [AudioLane(name: "A2", clips: clips)])

        manager.removeVideoReelsWithAudio(ids: [reels[0].id])

        XCTAssertFalse(FileManager.default.fileExists(atPath: files[0].path), "the removed reel's own file goes")
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[1].path), "the other placement still plays it")
    }
}

// MARK: - Extractor (item 1, reader/writer status)

final class AudioTrackExtractorTests: XCTestCase {

    /// A movie with one picture track and `audioTracks` separate audio tracks.
    private func makeMovie(audioTracks: Int, headerFirst: Bool = false) async throws -> URL {
        let video = try await TestVideoFileFactory.makeBlackMovie(duration: 1)
        defer { try? FileManager.default.removeItem(at: video) }
        let composition = AVMutableComposition()
        let videoAsset = AVURLAsset(url: video)
        let range = CMTimeRange(start: .zero, duration: try await videoAsset.load(.duration))
        if let sourceVideo = try await videoAsset.loadTracks(withMediaType: .video).first,
           let track = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) {
            try track.insertTimeRange(range, of: sourceVideo, at: .zero)
        }
        var wavs: [URL] = []
        defer { wavs.forEach { try? FileManager.default.removeItem(at: $0) } }
        for index in 0..<audioTracks {
            let wav = try TestAudioFileFactory.makeSineWaveFile(duration: 1, sampleRate: 48000, frequency: 220 * Double(index + 1))
            wavs.append(wav)
            let asset = AVURLAsset(url: wav)
            if let sourceAudio = try await asset.loadTracks(withMediaType: .audio).first,
               let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
                try track.insertTimeRange(CMTimeRange(start: .zero, duration: try await asset.load(.duration)), of: sourceAudio, at: .zero)
            }
        }

        let output = FileManager.default.temporaryDirectory.appendingPathComponent("movie-\(UUID().uuidString).mov")
        let session = try XCTUnwrap(AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough))
        session.outputURL = output
        session.outputFileType = .mov
        // Index at the front, so a file cut short still opens and fails only when read.
        session.shouldOptimizeForNetworkUse = headerFirst
        await session.export()
        XCTAssertEqual(session.status, .completed, "\(String(describing: session.error))")
        return output
    }

    func testSecondTrackIsExtractedCompletely() async throws {
        let movie = try await makeMovie(audioTracks: 2)
        defer { try? FileManager.default.removeItem(at: movie) }
        let clipId = UUID()

        let url = try await AudioTrackExtractor.extractTrack(from: movie, trackIndex: 1, clipId: clipId)
        defer { try? FileManager.default.removeItem(at: url) }

        XCTAssertTrue(AudioTrackExtractor.isManagedExtractedFile(url))
        let file = try AVAudioFile(forReading: url)
        XCTAssertEqual(Double(file.length) / file.processingFormat.sampleRate, 1.0, accuracy: 0.05,
                       "A complete extraction has the whole track")
    }

    func testMissingTrackThrowsAndLeavesNothingBehind() async throws {
        let movie = try await makeMovie(audioTracks: 2)
        defer { try? FileManager.default.removeItem(at: movie) }
        let clipId = UUID()

        do {
            _ = try await AudioTrackExtractor.extractTrack(from: movie, trackIndex: 5, clipId: clipId)
            XCTFail("There is no sixth track")
        } catch AudioTrackExtractor.ExtractionError.trackNotFound {
            // expected
        }

        let name = "multitrack-\(clipId.uuidString.prefix(8))-track5.caf"
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: FileManager.default.temporaryDirectory.appendingPathComponent(name).path))
    }

    /// A source cut off mid-sample: the reader fails part way, which used to look
    /// exactly like the end of the track and was accepted as a complete extraction.
    func testTruncatedSourceFailsAndLeavesNoShortFileBehind() async throws {
        let movie = try await makeMovie(audioTracks: 2, headerFirst: true)
        defer { try? FileManager.default.removeItem(at: movie) }
        let size = try FileManager.default.attributesOfItem(atPath: movie.path)[.size] as? Int ?? 0
        let handle = try FileHandle(forUpdating: movie)
        try handle.truncate(atOffset: UInt64(size * 3 / 4))
        try handle.close()
        let clipId = UUID()
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("multitrack-\(clipId.uuidString.prefix(8))-track1.caf")
        defer { try? FileManager.default.removeItem(at: output) }

        do {
            let url = try await AudioTrackExtractor.extractTrack(from: movie, trackIndex: 1, clipId: clipId)
            // If the platform reads what is left without complaint, the file must at
            // least not be passed off as the whole second of audio.
            let file = try AVAudioFile(forReading: url)
            XCTFail("Accepted a truncated source: \(Double(file.length) / file.processingFormat.sampleRate) s")
        } catch {
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.path), "A failed extraction leaves no file for playback to find")
        }
    }

    func testOnlyTheExtractorsOwnFilesCountAsManaged() {
        let temp = FileManager.default.temporaryDirectory
        XCTAssertTrue(AudioTrackExtractor.isManagedExtractedFile(temp.appendingPathComponent("multitrack-ABCD1234-track1.caf")))
        XCTAssertFalse(AudioTrackExtractor.isManagedExtractedFile(temp.appendingPathComponent("interview.caf")))
        XCTAssertFalse(AudioTrackExtractor.isManagedExtractedFile(URL(fileURLWithPath: "/Users/someone/Music/multitrack-ABCD1234-track1.caf")))
        XCTAssertFalse(AudioTrackExtractor.isManagedExtractedFile(temp.appendingPathComponent("multitrack-ABCD1234-track1.wav")))
    }
}
