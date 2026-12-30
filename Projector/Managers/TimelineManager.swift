import Foundation
import SwiftTimecodeCore
import Combine
import AVFoundation

/// Manages timeline state and CRUD operations for video reels and audio clips.
///
/// This manager is the central authority for timeline data, handling all modifications
/// to video reels, audio clips, and timeline configuration. It provides change tracking
/// for document save state and callbacks for syncing with other components.
///
/// ## Overview
///
/// Use `TimelineManager` to:
/// - Add, remove, and reorder video reels
/// - Add, remove, and reorder audio clips
/// - Configure timeline bounds and frame rate
/// - Track unsaved changes for document management
///
/// ## Architecture
///
/// ```
/// ┌─────────────────────────────────────────────────────────────────────────┐
/// │                         SwiftUI Views                                    │
/// │  ContentView, MultiTrackTimelineView                                    │
/// │  - Use @ObservedObject var timelineManager: TimelineManager             │
/// └─────────────────────────────────────────────────────────────────────────┘
///                               │
///                               ▼
/// ┌─────────────────────────────────────────────────────────────────────────┐
/// │                    TimelineManager (this file)                           │
/// │  - @MainActor for UI thread safety                                       │
/// │  - @Published timeline, currentFrame, hasChanges                         │
/// │  - CRUD operations for reels and clips                                   │
/// │  - Change tracking and callbacks                                         │
/// └─────────────────────────────────────────────────────────────────────────┘
///                               │
///                               ▼
/// ┌─────────────────────────────────────────────────────────────────────────┐
/// │                      Timeline Model                                      │
/// │  - Timeline, VideoReel, AudioLane, AudioClip                            │
/// │  - TimelineConfig with frame rate and bounds                            │
/// └─────────────────────────────────────────────────────────────────────────┘
/// ```
///
/// ## Thread Safety
///
/// This class is confined to the main thread via `@MainActor`. All timeline
/// modifications happen on the main thread for SwiftUI compatibility.
///
/// ## Change Tracking
///
/// The manager tracks whether the timeline has unsaved changes via `hasChanges`.
/// Call `markClean()` after saving to reset this flag.
///
/// ## Example
///
/// ```swift
/// // Add a video reel
/// let reel = try await timelineManager.addVideoReel(from: videoURL, at: 0)
///
/// // Add an audio lane
/// let lane = timelineManager.addAudioLane(name: "Audio 1")
///
/// // Add an audio clip to the lane
/// let clip = try await timelineManager.addAudioClip(from: audioURL, toLane: lane.id, at: 0)
///
/// // Check for unsaved changes
/// if timelineManager.hasChanges {
///     // Prompt user to save
/// }
/// ```
@MainActor
final class TimelineManager: ObservableObject {
    // MARK: - Published Properties

    /// The master timeline
    @Published var timeline: Timeline {
        didSet {
            markDirty()
            scheduleExtractionScan()
        }
    }

    /// Changes only when opening/replacing a project, including reopening the
    /// same file. Edits and snapshot undo keep this identity.
    @Published private(set) var documentSessionID = UUID()

    func replaceProjectTimeline(_ replacement: Timeline) {
        documentSessionID = UUID()
        // What was repointed belongs to the project being left.
        repointedReels.removeAll()
        repointedClips.removeAll()
        failedExtractionClipIds.removeAll()
        timeline = replacement
    }

    /// Current playhead position in timeline frames
    @Published var currentFrame: Int = 0

    /// Whether timeline has unsaved changes
    @Published private(set) var hasChanges: Bool = false

    // MARK: - Callbacks

    /// Called when the timeline is modified
    var onTimelineChanged: (() -> Void)?

    /// Additional observers used by logic-layer consumers.
    ///
    /// `onTimelineChanged` is retained for the presentation layer, while this
    /// collection prevents one subsystem from overwriting another subsystem's
    /// callback.
    private var timelineChangeObservers: [UUID: () -> Void] = [:]

    // MARK: - Constants

    /// Default padding in minutes added when auto-extending the timeline.
    ///
    /// This provides workspace at the end of content.
    static let defaultPaddingMinutes: Double = 20.0

    // MARK: - Initialization

    init(timeline: Timeline = .empty) {
        self.timeline = timeline
    }

    // MARK: - Change Tracking

    private func markDirty() {
        if !isApplyingQuietChange {
            hasChanges = true
        }
        onTimelineChanged?()
        for observer in timelineChangeObservers.values {
            observer()
        }
    }

    /// Registers an additional timeline-change observer.
    ///
    /// - Parameter observer: Closure invoked after the timeline changes.
    /// - Returns: A token used to remove the observer.
    func addTimelineChangeObserver(_ observer: @escaping () -> Void) -> UUID {
        let id = UUID()
        timelineChangeObservers[id] = observer
        return id
    }

    /// Removes a previously registered timeline-change observer.
    ///
    /// - Parameter id: Token returned by ``addTimelineChangeObserver(_:)``.
    func removeTimelineChangeObserver(id: UUID) {
        timelineChangeObservers.removeValue(forKey: id)
    }

    func markClean() {
        hasChanges = false
    }

    /// Set while a change that is not the user's edit is being applied, so it
    /// does not leave the project showing unsaved changes.
    private var isApplyingQuietChange = false

    // MARK: - Undo That Keeps File Repoints

    /// Where a reel or clip was pointed since the project was opened.
    private struct Repoint {
        let url: URL
        let bookmark: Data?
    }

    private var repointedReels: [UUID: Repoint] = [:]
    private var repointedClips: [UUID: Repoint] = [:]

    /// Restores a snapshot taken before an edit, for undo, without undoing file moves.
    ///
    /// An undo snapshot is the whole timeline as it was. Optimize, copy-in and
    /// relink all repoint reels and clips at a different file *after* that, and
    /// restoring the snapshot verbatim points them back at the old one - which
    /// is a file the user may have moved aside, trashed, or never had again
    /// (an unplugged drive). The edit is undone; where the media lives is not
    /// an edit and is kept.
    ///
    /// Extracted audio already made for a clip is kept too, and any track whose
    /// extracted file is gone (a deleted reel's) is re-extracted afterwards.
    ///
    /// - Parameter snapshot: The timeline to return to.
    func restoreTimeline(_ snapshot: Timeline) {
        var restored = snapshot

        for index in restored.videoReels.indices {
            if let repoint = repointedReels[restored.videoReels[index].id] {
                restored.videoReels[index].sourceURL = repoint.url
                restored.videoReels[index].sourceBookmark = repoint.bookmark
            }
        }

        let current = Dictionary(
            timeline.audioLanes.flatMap(\.clips).map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        for laneIndex in restored.audioLanes.indices {
            for clipIndex in restored.audioLanes[laneIndex].clips.indices {
                var clip = restored.audioLanes[laneIndex].clips[clipIndex]
                if let repoint = repointedClips[clip.id] {
                    clip.sourceURL = repoint.url
                    clip.sourceBookmark = repoint.bookmark
                }
                if clip.extractedAudioURL == nil,
                   let kept = current[clip.id]?.extractedAudioURL,
                   FileManager.default.fileExists(atPath: kept.path) {
                    clip.extractedAudioURL = kept
                }
                restored.audioLanes[laneIndex].clips[clipIndex] = clip
            }
        }

        // An undo is worth another try at anything that failed before.
        failedExtractionClipIds.removeAll()
        timeline = restored
        reextractMissingTracks()
    }

    // MARK: - Extracted Audio Tracks

    /// One audio track that has to be (re)made from its video.
    struct TrackExtractionRequest: Equatable {
        let clipId: UUID
        let sourceURL: URL
        let trackIndex: Int
        let displayName: String
    }

    /// Writes a track out. The shipped value is ``AudioTrackExtractor``; tests
    /// replace it so no media is needed.
    var trackExtractor: @Sendable (URL, Int, UUID) async throws -> URL = { source, track, clipId in
        try await AudioTrackExtractor.extractTrack(from: source, trackIndex: track, clipId: clipId)
    }

    /// Called on the main actor once a clip's extracted audio exists again, so
    /// playback can drop whatever it loaded (or skipped) for that clip.
    var onExtractedTrackReady: ((UUID) -> Void)?

    /// Called once per pass with a message when tracks could not be extracted.
    var onTrackExtractionFailed: ((String) -> Void)?

    private var extractionsInFlight: Set<UUID> = []
    private var failedExtractionClipIds: Set<UUID> = []
    private var extractionScanPending = false
    private var extractionTasks: [UUID: Task<Void, Never>] = [:]

    /// Clips on audio track 2 or later of a video whose extracted file is not there.
    ///
    /// Track 1 plays from the video itself and a split clip owns its own mono
    /// file, so neither is listed. A clip whose video cannot be read is left to
    /// the missing-file flow, and one already being extracted or already failed
    /// is not asked for again.
    func clipsNeedingExtraction() -> [TrackExtractionRequest] {
        var requests: [TrackExtractionRequest] = []
        for lane in timeline.audioLanes {
            for clip in lane.clips {
                guard clip.sourceType == .videoTrack,
                      (clip.sourceTrackIndex ?? 0) > 0,
                      clip.sourceChannel == nil,
                      !extractionsInFlight.contains(clip.id),
                      !failedExtractionClipIds.contains(clip.id) else { continue }
                if let extracted = clip.extractedAudioURL,
                   FileManager.default.fileExists(atPath: extracted.path) {
                    continue
                }
                guard MissingFileResolutionService.isReachable(clip.sourceURL) else { continue }
                requests.append(TrackExtractionRequest(
                    clipId: clip.id,
                    sourceURL: clip.sourceURL,
                    trackIndex: clip.sourceTrackIndex ?? 0,
                    displayName: clip.displayName
                ))
            }
        }
        return requests
    }

    /// Looks for missing extractions after the current change settles.
    ///
    /// Deferred a turn so it never runs inside the property observer that asked,
    /// and so a burst of edits makes one pass.
    private func scheduleExtractionScan() {
        guard !extractionScanPending else { return }
        extractionScanPending = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.extractionScanPending = false
            self.reextractMissingTracks()
        }
    }

    /// Extracts every track ``clipsNeedingExtraction()`` lists, one after another.
    ///
    /// Uses the extraction service the import uses. The result is stored without
    /// marking the project changed: the extracted file is a cache the project
    /// can always remake, not something the user did.
    ///
    /// - Returns: The running pass, or `nil` when nothing needed extracting.
    @discardableResult
    func reextractMissingTracks() -> Task<Void, Never>? {
        let requests = clipsNeedingExtraction()
        guard !requests.isEmpty else { return nil }
        requests.forEach { extractionsInFlight.insert($0.clipId) }

        let extractor = trackExtractor
        let passId = UUID()
        let task = Task { @MainActor [weak self] in
            defer { self?.extractionTasks[passId] = nil }
            var failures: [(name: String, reason: String)] = []
            for request in requests {
                do {
                    let url = try await extractor(request.sourceURL, request.trackIndex, request.clipId)
                    self?.finishExtraction(request, url: url)
                } catch {
                    self?.extractionsInFlight.remove(request.clipId)
                    self?.failedExtractionClipIds.insert(request.clipId)
                    diagnosticLog(.error, .media,
                        "Could not extract audio track \(request.trackIndex + 1) of \(request.sourceURL.lastPathComponent): \(error.localizedDescription)")
                    failures.append((request.displayName, error.localizedDescription))
                }
            }
            guard let self, !failures.isEmpty else { return }
            let noun = failures.count == 1 ? "audio track" : "audio tracks"
            let detail = failures.map { "\($0.name): \($0.reason)" }.joined(separator: "\n")
            self.onTrackExtractionFailed?(
                "Projector could not prepare \(failures.count) \(noun) for playback. "
                + "They will stay silent until the project is reopened.\n\n\(detail)"
            )
        }
        extractionTasks[passId] = task
        return task
    }

    /// Waits for every extraction pass started so far. For tests.
    func waitForExtractions() async {
        for task in Array(extractionTasks.values) { await task.value }
    }

    /// Stores one finished extraction, or discards it if its clip is gone.
    private func finishExtraction(_ request: TrackExtractionRequest, url: URL) {
        extractionsInFlight.remove(request.clipId)
        let stillThere = timeline.audioLanes.contains { $0.clips.contains { $0.id == request.clipId } }
        guard stillThere else {
            if AudioTrackExtractor.isManagedExtractedFile(url) {
                try? FileManager.default.removeItem(at: url)
            }
            return
        }
        isApplyingQuietChange = true
        updateExtractedAudioURL(clipId: request.clipId, url: url)
        isApplyingQuietChange = false
        onExtractedTrackReady?(request.clipId)
    }

    // MARK: - Timecode Formatting

    /// Format a timeline frame number as a timecode string
    ///
    /// Adds the timeline start offset to convert from relative frame to absolute timecode.
    ///
    /// - Parameter frame: The frame number relative to timeline start (0-based)
    /// - Returns: Formatted timecode string (e.g., "01:00:00:00")
    func formatTimecode(forFrame frame: Int) -> String {
        let startFrames = timeline.config.startTimecode.frameCount.wholeFrames
        let absoluteFrame = startFrames + frame
        let rate = timeline.config.frameRate

        // Use SwiftTimecodeCore to format
        let tc = Timecode(.frames(absoluteFrame), at: rate, by: .clamping)
        return tc.stringValue()
    }

    // MARK: - Timeline Configuration

    /// Update the timeline configuration.
    ///
    /// If the start timecode changes, all content (video reels and audio clips)
    /// is shifted to maintain their absolute timecode positions.
    ///
    /// A frame-rate change is not a start change. `TimelineConfig.setFrameRate`
    /// re-expresses the same start timecode at the new rate, which changes its
    /// frame *count* - 01:26:02:00 is 123888 frames at 24 and 129050 at 25 -
    /// and comparing raw counts read that as the start moving 5162 frames
    /// earlier. Every clip was shifted by that much, so a stem placed at frame
    /// 0 before the first reel arrived ended up 3:26 before the timeline began,
    /// drawn under the track headers. The two starts are compared on one grid
    /// instead, and existing content is re-gridded to the new rate so it keeps
    /// its real time.
    ///
    /// - Parameter config: The new timeline configuration
    func updateConfig(_ config: TimelineConfig) {
        let oldConfig = timeline.config
        if config.frameRate != oldConfig.frameRate {
            regridContent(from: oldConfig.frameRate, to: config.frameRate)
        }

        let oldStartFrames = Timecode(
            .components(oldConfig.startTimecode.components),
            at: config.frameRate,
            by: .clamping
        ).frameCount.wholeFrames
        let newStartFrames = config.startTimecode.frameCount.wholeFrames
        let delta = oldStartFrames - newStartFrames

        timeline.config = config

        // If start timecode changed, shift all content to maintain absolute timecode positions
        if delta != 0 {
            shiftAllContent(by: delta)
        }
    }

    /// Re-express every frame position on the timeline at a new frame rate.
    ///
    /// A clip ten seconds in is at frame 240 at 24 fps and frame 250 at 25.
    /// Without this the number would stay 240 and the clip would move 0.4
    /// seconds earlier. Audio lengths and in-points are frame counts on the
    /// same grid and move with it; a reel's length is in its source's frames
    /// and is left alone.
    ///
    /// The ratio is between *counting grids* - 24 for both 23.976 and 24, 30
    /// for both 29.97 and 30 - not between real rates, the same rule as
    /// `EmbeddedTimecodeResult.convertedFrames(to:)`. Timecode addresses frames
    /// by count, so switching within a pulldown pair changes nothing; scaling by
    /// the real ratio there would slide content ~7 seconds at the two-hour mark.
    ///
    /// Rounding is monotonic, so order and sign are preserved; two positions a
    /// fraction of a frame apart can land on one frame, which is the grid's
    /// resolution and not a defect.
    ///
    /// - Parameters:
    ///   - oldRate: The rate the positions are currently expressed at.
    ///   - newRate: The rate to express them at.
    private func regridContent(from oldRate: TimecodeFrameRate, to newRate: TimecodeFrameRate) {
        let ratio = newRate.fps.rounded() / oldRate.fps.rounded()
        guard ratio != 1 else { return }
        func regrid(_ frames: Int) -> Int { Int((Double(frames) * ratio).rounded()) }

        for i in timeline.videoReels.indices {
            timeline.videoReels[i].timelineStartFrame = regrid(timeline.videoReels[i].timelineStartFrame)
        }
        for laneIndex in timeline.audioLanes.indices {
            for clipIndex in timeline.audioLanes[laneIndex].clips.indices {
                var clip = timeline.audioLanes[laneIndex].clips[clipIndex]
                clip.timelineStartFrame = regrid(clip.timelineStartFrame)
                clip.durationFrames = regrid(clip.durationFrames)
                clip.sourceStartFrame = regrid(clip.sourceStartFrame)
                timeline.audioLanes[laneIndex].clips[clipIndex] = clip
            }
            // A node's timecode must survive a frame-rate change exactly
            // like a clip's does - same transform, same reasoning.
            timeline.audioLanes[laneIndex].automation?.mapFrames(regrid)
        }
    }

    /// Move the timeline's start to a frame currently on the timeline.
    ///
    /// Used by "Set Timeline Start to Region": the region's own timecode becomes
    /// the timeline's start, which is how a reel delivered at 01:00:00:00 is made
    /// to begin where the picture does.
    ///
    /// Content keeps its absolute timecode, so everything shifts back by the same
    /// amount and the region lands on frame 0 - `updateConfig` performs that
    /// shift. The end timecode moves with the start, so the timeline's duration
    /// is unchanged rather than being silently shortened by the difference.
    ///
    /// - Parameter frame: A frame relative to the current start. Frame 0 is a
    ///   no-op, since the timeline already starts there.
    func setTimelineStart(toFrame frame: Int) {
        guard frame != 0 else { return }

        var config = timeline.config
        // Read before mutating: `durationFrames` is derived from both ends, so
        // reading it after moving the start would give the wrong span.
        let durationFrames = config.durationFrames
        let newStartFrames = config.startTimecode.frameCount.wholeFrames + frame

        config.startTimecode = Timecode(.frames(newStartFrames), at: config.frameRate, by: .clamping)
        config.endTimecode = Timecode(
            .frames(newStartFrames + durationFrames),
            at: config.frameRate,
            by: .clamping
        )
        updateConfig(config)
    }

    /// Set the frame rate for the timeline.
    ///
    /// Goes through ``TimelineConfig/setFrameRate(_:)``, so the bounds are
    /// re-expressed at the new rate instead of being left holding timecodes
    /// built at the old one.
    ///
    /// - Parameter frameRate: The rate to express the timeline at.
    func setFrameRate(_ frameRate: TimecodeFrameRate) {
        var config = timeline.config
        config.setFrameRate(frameRate)
        // Through `updateConfig`, so content is re-gridded with the bounds.
        updateConfig(config)
    }

    /// Set the timeline bounds.
    ///
    /// When the start timecode changes, all content (video reels and audio clips)
    /// is shifted to maintain their absolute timecode positions.
    ///
    /// - Parameters:
    ///   - start: The new start timecode
    ///   - end: The new end timecode
    func setTimelineBounds(start: Timecode, end: Timecode) {
        let oldStartFrames = timeline.config.startTimecode.frameCount.wholeFrames
        let newStartFrames = start.frameCount.wholeFrames
        let delta = oldStartFrames - newStartFrames

        var config = timeline.config
        config.startTimecode = start
        config.endTimecode = end
        timeline.config = config

        // If start timecode changed, shift all content to maintain absolute timecode positions
        if delta != 0 {
            shiftAllContent(by: delta)
        }
    }

    /// Slide all content so the earliest item sits on frame 0, leaving the start alone.
    ///
    /// For content with no timecode of its own (see ``Timeline/hasAnchoredContent``),
    /// where the head of the programme should be the head of the timeline.
    /// Relative spacing is preserved, and automation moves with the clips.
    /// A no-op for an empty timeline or when content already starts at frame 0.
    func slideContentToTimelineStart() {
        guard let earliest = timeline.earliestContentFrame, earliest != 0 else { return }
        shiftAllContent(by: -earliest)
    }

    /// Outcome of ``applyStartTimecode(_:)``.
    enum StartTimecodeResult: Equatable {
        /// The new start was taken.
        case applied
        /// The start was not changed because it falls after content that has
        /// its own timecode.
        ///
        /// - Parameter firstContent: The timecode the earliest content sits at.
        case refused(firstContent: Timecode)
    }

    /// Set the timeline's start timecode, deciding what happens to the content.
    ///
    /// - Content exists and none of it is anchored (all placed without
    ///   timecode): its position is only relative to the timeline, so it rides
    ///   with the start in both directions. Its frame numbers do not change at
    ///   all - only the start and end move - so every offset from the start,
    ///   including a deliberate gap before the first item, is kept and the
    ///   content's displayed timecode shifts by the change in start.
    /// - Otherwise (anchored or mixed content, or an empty timeline): content
    ///   keeps its absolute timecode. A start after the earliest content is
    ///   refused, since it would renumber that content.
    ///
    /// An unchanged start is a no-op in every case. The end moves with the
    /// start, so duration is preserved. Mixed timelines deliberately take the
    /// second rule.
    ///
    /// - Parameter newStart: The requested start, expressed at the timeline's frame rate.
    /// - Returns: ``StartTimecodeResult/applied``, or the refusal with the first content's timecode.
    @discardableResult
    func applyStartTimecode(_ newStart: Timecode) -> StartTimecodeResult {
        var config = timeline.config
        let rate = config.frameRate
        let newStartFrames = newStart.frameCount.wholeFrames
        guard newStartFrames != config.startTimecode.frameCount.wholeFrames else { return .applied }

        let durationFrames = config.durationFrames
        let newEnd = Timecode(.frames(newStartFrames + durationFrames), at: rate, by: .clamping)

        guard let earliest = timeline.earliestContentFrame else {
            setTimelineBounds(start: newStart, end: newEnd)
            return .applied
        }

        if !timeline.hasAnchoredContent {
            config.startTimecode = newStart
            config.endTimecode = newEnd
            timeline.config = config
            return .applied
        }

        let earliestAbsolute = config.startTimecode.frameCount.wholeFrames + earliest
        if newStartFrames > earliestAbsolute {
            return .refused(firstContent: Timecode(.frames(earliestAbsolute), at: rate, by: .clamping))
        }
        setTimelineBounds(start: newStart, end: newEnd)
        return .applied
    }

    /// Make the timeline begin where freshly imported content does.
    ///
    /// `TimelineConfig.default` starts at 00:59:50:00 to leave pre-roll, so
    /// anchored content pulls the head of the timeline to the head of the
    /// programme instead of leaving dead space before the picture. Placement
    /// never goes before frame 0, so the `earliest != 0` guard makes this
    /// idempotent and safe after every import; the anchored branch uses the same
    /// shift as Set Timeline Start to Region, so content keeps its absolute
    /// timecode.
    ///
    /// The decision, kept here so it can be tested:
    /// - No content, or the earliest item already on frame 0: nothing to do.
    /// - Anchored content: move the start to meet it, so content keeps its
    ///   absolute timecode.
    /// - Nothing anchored and the timeline was empty before the import: the
    ///   frame is only where the cursor was dropped, so slide the content to
    ///   frame 0 and leave the start alone.
    /// - Nothing anchored on a timeline that already had content: leave start
    ///   and content alone, so a gap the user left on purpose survives.
    ///
    /// - Parameter wasEmptyBeforeImport: Whether the timeline held nothing
    ///   before this import began. A caller without that knowledge passes `false`.
    func snapTimelineStartToContent(wasEmptyBeforeImport: Bool) {
        guard let earliest = timeline.earliestContentFrame, earliest != 0 else { return }
        if timeline.hasAnchoredContent {
            setTimelineStart(toFrame: earliest)
        } else if wasEmptyBeforeImport {
            slideContentToTimelineStart()
        }
    }

    /// Shift all video reels and audio clips by the specified frame delta.
    ///
    /// Used when timeline start changes to maintain absolute timecode positions.
    ///
    /// - Parameter delta: Number of frames to shift (positive = later, negative = earlier)
    private func shiftAllContent(by delta: Int) {
        // Shift video reels
        for i in timeline.videoReels.indices {
            timeline.videoReels[i].timelineStartFrame += delta
        }

        // Shift audio clips in all lanes
        for laneIndex in timeline.audioLanes.indices {
            for clipIndex in timeline.audioLanes[laneIndex].clips.indices {
                timeline.audioLanes[laneIndex].clips[clipIndex].timelineStartFrame += delta
            }
            // Same shift as clips, so a node's absolute timecode is
            // preserved (plan §2.6); reversible, including negative results.
            timeline.audioLanes[laneIndex].automation?.mapFrames { $0 + delta }
        }
    }

    private func extendTimelineIfNeeded(toEndFrame endFrame: Int) {
        let clampedEndFrame = max(0, endFrame)
        var config = timeline.config
        let desiredEndFrames = config.startTimecode.frameCount.wholeFrames + clampedEndFrame
        if desiredEndFrames > config.endTimecode.frameCount.wholeFrames {
            config.endTimecode = Timecode(.frames(desiredEndFrames), at: config.frameRate, by: .clamping)
            timeline.config = config
        }
    }

    /// Extend the timeline to at least the specified end frame.
    ///
    /// Use this to add padding after clips so users have room to drop more media.
    ///
    /// - Parameter endFrame: The minimum end frame (relative to timeline start)
    func extendTimeline(toEndFrame endFrame: Int) {
        extendTimelineIfNeeded(toEndFrame: endFrame)
    }

    /// Shrink the timeline to fit content plus padding.
    ///
    /// Called after content deletion. Finds the rightmost content and sets
    /// the timeline end to that position plus standard padding. Never shrinks
    /// below the default 2-hour minimum.
    func shrinkTimelineToContent() {
        let config = timeline.config

        // Find rightmost content frame
        let videoEnd = timeline.videoReels.map { $0.timelineEndFrame }.max() ?? 0
        let audioEnd = timeline.audioLanes.flatMap { $0.clips }.map { $0.timelineEndFrame }.max() ?? 0
        let rightmostContent = max(videoEnd, audioEnd)

        // Calculate minimum duration (at least default 2 hours, or content + padding)
        let paddingFrames = Int(Self.defaultPaddingMinutes * 60.0 * config.frameRate.fps)
        let minimumDuration = 2 * 60 * 60 * Int(config.frameRate.fps)  // 2 hours in frames
        let targetEnd = max(minimumDuration, rightmostContent + paddingFrames)

        // Only shrink if current duration is larger
        if targetEnd < config.durationFrames {
            var newConfig = config
            newConfig.endTimecode = Timecode(
                .frames(config.startTimecode.frameCount.wholeFrames + targetEnd),
                at: config.frameRate,
                by: .clamping
            )
            timeline.config = newConfig
        }
    }

    // MARK: - Video Reel Operations

    /// Active security-scoped URLs that should not be released until reel removal
    private var activeSecurityScopedURLs: [UUID: URL] = [:]

    /// Add a video reel from a file URL
    func addVideoReel(from url: URL, at timelineFrame: Int, mediaItemId: UUID? = nil) async throws -> VideoReel {
        let t0 = CFAbsoluteTimeGetCurrent()
        func elapsed() -> String { String(format: "%.3fs", CFAbsoluteTimeGetCurrent() - t0) }

        debugPrint("addVideoReel: ENTRY [T+\(elapsed())] - \(url.lastPathComponent)")

        // A different project may be opened while the file is being read; the
        // reel then belongs to the one that is gone.
        let session = documentSessionID

        // For drop URLs, we have implicit sandbox access that expires after the drop operation.
        // We must create a bookmark AND immediately resolve it to get a persistent security-scoped URL.

        // Create security-scoped bookmark from the drop URL (while we have implicit access)
        let bookmark = try url.bookmarkData(
            options: .withSecurityScope,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        debugPrint("addVideoReel: Bookmark created [T+\(elapsed())]")

        // Immediately resolve the bookmark to get a security-scoped URL
        var isStale = false
        let resolvedURL = try URL(
            resolvingBookmarkData: bookmark,
            options: .withSecurityScope,
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )
        debugPrint("addVideoReel: Resolved URL [T+\(elapsed())] stale=\(isStale)")

        // Start security-scoped access on the RESOLVED URL (not the drop URL)
        // This access persists until we explicitly stop it
        let accessStarted = resolvedURL.startAccessingSecurityScopedResource()
        debugPrint("addVideoReel: Security access started=\(accessStarted) [T+\(elapsed())]")
        guard accessStarted else {
            debugPrint("addVideoReel: FAILED to start security access")
            throw TimelineError.fileAccessDenied
        }

        // Get video metadata using the resolved URL
        let asset = AVURLAsset(url: resolvedURL)
        let duration = try await asset.load(.duration)
        debugPrint("addVideoReel: Duration loaded [T+\(elapsed())]")

        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        debugPrint("addVideoReel: Video tracks loaded [T+\(elapsed())]")

        // Determine frame rate from video.
        //
        // Nearest match, not the first within a tolerance: `allCases` leads with
        // each NTSC rate, so a first-match search read every integer rate as its
        // cousin - 24 as 23.976, 25 as 24.98, 30 as 29.97 - and put a 1000/1001
        // error into every frame-to-seconds conversion the reel takes part in.
        var frameRate = timeline.config.frameRate
        if let videoTrack = videoTracks.first {
            let nominalFrameRate = try await videoTrack.load(.nominalFrameRate)
            if let detectedRate = TimecodeFrameRate.nearest(to: Double(nominalFrameRate)) {
                frameRate = detectedRate
            }
        }
        debugPrint("addVideoReel: Frame rate determined [T+\(elapsed())]")

        let durationFrames = Int(duration.seconds * frameRate.fps)

        let reel = VideoReel(
            mediaItemId: mediaItemId,
            sourceURL: resolvedURL,  // Use the resolved security-scoped URL
            sourceBookmark: bookmark,
            timelineStartFrame: timelineFrame,
            durationFrames: durationFrames,
            sourceStartFrame: 0,
            sourceFrameRate: frameRate
        )

        guard session == documentSessionID else {
            resolvedURL.stopAccessingSecurityScopedResource()
            throw CancellationError()
        }

        // Track the RESOLVED URL for cleanup when reel is removed
        activeSecurityScopedURLs[reel.id] = resolvedURL

        timeline.addVideoReel(reel)
        extendTimelineIfNeeded(toEndFrame: reel.timelineEndFrame)
        debugPrint("addVideoReel: COMPLETE [T+\(elapsed())]")
        return reel
    }

    /// Remove a video reel by ID
    func removeVideoReel(id: UUID) {
        // Release security-scoped access when reel is removed
        if let url = activeSecurityScopedURLs.removeValue(forKey: id) {
            url.stopAccessingSecurityScopedResource()
        }
        timeline.removeVideoReel(id: id)
        shrinkTimelineToContent()
    }

    /// Remove reels together with the audio that belongs to them.
    ///
    /// A reel's own audio is the `videoTrack` clips that match it exactly, and
    /// its lanes are the ones it owns. Deleting a reel from the timeline takes
    /// both; changing the project's frame rate removes reels and must too, or
    /// their audio is left playing against no picture. Lanes this empties are
    /// removed; lanes that were already empty are not the removal's business.
    ///
    /// - Parameter ids: The reels to remove.
    func removeVideoReelsWithAudio(ids: [UUID]) {
        let reels = timeline.videoReels.filter { ids.contains($0.id) }
        guard !reels.isEmpty else { return }

        let laneIdsWithClips = Set(timeline.audioLanes.filter { !$0.clips.isEmpty }.map(\.id))

        for reel in reels {
            for lane in timeline.audioLanes {
                let linked = lane.clips.filter {
                    $0.sourceType == .videoTrack
                        && $0.sourceURL == reel.sourceURL
                        && $0.sourceStartFrame == reel.sourceStartFrame
                        && $0.durationFrames == reel.durationFrames
                        && $0.timelineStartFrame == reel.timelineStartFrame
                }
                for clip in linked {
                    removeAudioClip(clipId: clip.id, fromLane: lane.id)
                }
            }
            removeLanesOwned(byReel: reel.id, sourceURL: reel.sourceURL)
            removeVideoReel(id: reel.id)
        }

        for lane in timeline.audioLanes where lane.clips.isEmpty && laneIdsWithClips.contains(lane.id) {
            removeAudioLane(id: lane.id)
        }
    }

    /// Delete one clip's extracted file, unless the file is not ours or another clip uses it.
    ///
    /// Only files the extractor wrote, in the app's own temporary folder, are
    /// ever touched - a clip's saved path is not trusted as a place to delete.
    /// Undo is not hurt: a restored clip whose file is gone is extracted again.
    private func deleteExtractedAudio(of clip: AudioClip) {
        guard let extractedURL = clip.extractedAudioURL,
              AudioTrackExtractor.isManagedExtractedFile(extractedURL) else { return }
        let sharedWithAnother = timeline.audioLanes.contains { lane in
            lane.clips.contains { $0.id != clip.id && $0.extractedAudioURL == extractedURL }
        }
        guard !sharedWithAnother else { return }
        try? FileManager.default.removeItem(at: extractedURL)
        debugPrint("TimelineManager: cleaned up \(extractedURL.lastPathComponent)")
    }

    /// Move a video reel to a new timeline position
    func moveVideoReel(id: UUID, to newFrame: Int) {
        moveVideoReel(id: id, to: newFrame, moveLinkedAudio: true)
    }

    private func moveVideoReel(id: UUID, to newFrame: Int, moveLinkedAudio: Bool) {
        guard var reel = timeline.videoReels.first(where: { $0.id == id }) else { return }
        let oldFrame = reel.timelineStartFrame
        guard oldFrame != newFrame else { return }

        reel.timelineStartFrame = newFrame
        timeline.updateVideoReel(reel)

        // Auto-extend timeline if reel now exceeds duration
        let reelEndFrame = newFrame + reel.durationFrames
        if reelEndFrame > timeline.config.durationFrames {
            let paddingFrames = Int(Self.defaultPaddingMinutes * 60.0 * timeline.config.frameRate.fps)
            extendTimelineIfNeeded(toEndFrame: reelEndFrame + paddingFrames)
        }

        if moveLinkedAudio {
            moveLinkedAudioClips(for: reel, oldFrame: oldFrame, newFrame: newFrame, excludingClipId: nil)
        }
    }

    /// Trim a video reel (adjust in/out points)
    func trimVideoReel(id: UUID, newStartFrame: Int, newDurationFrames: Int, newSourceStartFrame: Int) {
        if var reel = timeline.videoReels.first(where: { $0.id == id }) {
            reel.timelineStartFrame = newStartFrame
            reel.durationFrames = newDurationFrames
            reel.sourceStartFrame = newSourceStartFrame
            timeline.updateVideoReel(reel)
        }
    }

    /// Rename a video reel.
    ///
    /// Passing an empty name clears the override so `displayName` falls back to
    /// the source filename, which is what an emptied rename field should mean.
    func renameVideoReel(id: UUID, name: String) {
        if var reel = timeline.videoReels.first(where: { $0.id == id }) {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            reel.name = trimmed.isEmpty ? nil : trimmed
            timeline.updateVideoReel(reel)
        }
    }

    /// Mark or unmark a reel as placed without any timecode of its own.
    ///
    /// Set by import when nothing said where the file belongs; cleared when the
    /// user states a position. See ``VideoReel/placedWithoutTimecode``.
    ///
    /// - Parameters:
    ///   - id: The reel.
    ///   - placedWithoutTimecode: The new value.
    func setVideoReelPlacedWithoutTimecode(id: UUID, _ placedWithoutTimecode: Bool) {
        guard var reel = timeline.videoReels.first(where: { $0.id == id }),
              reel.placedWithoutTimecode != placedWithoutTimecode else { return }
        reel.placedWithoutTimecode = placedWithoutTimecode
        timeline.updateVideoReel(reel)
    }

    /// Update the source URL for a video reel (used when relocating missing files)
    func updateVideoReelURL(id: UUID, newURL: URL) {
        if var reel = timeline.videoReels.first(where: { $0.id == id }) {
            reel.sourceURL = newURL
            reel.sourceBookmark = try? newURL.bookmarkData(options: .withSecurityScope)
            repointedReels[id] = Repoint(url: newURL, bookmark: reel.sourceBookmark)
            failedExtractionClipIds.removeAll()
            timeline.updateVideoReel(reel)
        }
    }

    // MARK: - Audio Lane Operations

    /// Add a new audio lane
    func addAudioLane(name: String? = nil) -> AudioLane {
        let laneNumber = timeline.audioLanes.count + 1
        let lane = AudioLane(
            name: name ?? "Audio \(laneNumber)",
            colorIndex: laneNumber % 8
        )
        timeline.addAudioLane(lane)
        return lane
    }

    /// Add a new audio lane at the top (index 0)
    func addAudioLaneAtTop(name: String? = nil) -> AudioLane {
        let laneNumber = timeline.audioLanes.count + 1
        let lane = AudioLane(
            name: name ?? "Audio \(laneNumber)",
            colorIndex: laneNumber % 8
        )
        timeline.addAudioLaneAtTop(lane)
        return lane
    }

    /// Remove an audio lane by ID
    func removeAudioLane(id: UUID) {
        timeline.removeAudioLane(id: id)
    }

    /// Move one reel's video audio onto a lane per channel.
    ///
    /// Used when a hard-panned video is split. The reel's clip is replaced by two
    /// mono clips, one per side, each appended to the shared lane for that side -
    /// created on first use and reused by every later split. Six split reels
    /// therefore produce two lanes holding six clips each, not twelve lanes, so
    /// an output is chosen once per side rather than once per reel.
    ///
    /// Only the reel's own clip moves. Reels dropped together are laid end to end
    /// and share a lane, and an earlier version replaced that whole lane - which
    /// silently destroyed the audio of every other reel on it.
    ///
    /// Each lane spans a full stereo output (`outputChannelCount` 2) even though
    /// its clips are mono. That pairing is what un-pans the split: the mixer sees
    /// one input channel and two output channels, and duplicates the input
    /// across both, so a side that was hard left comes back centred. Setting the
    /// lane to one output channel instead would map it to a single speaker and
    /// reproduce the very panning the split is meant to undo.
    ///
    /// - Parameters:
    ///   - clipId: The reel's clip on `laneId`.
    ///   - laneId: The video-audio lane currently holding that clip.
    ///   - reelId: The reel being split.
    ///   - names: Display name for each side, used when a lane is first created.
    /// - Returns: The lanes now holding the reel's audio, left then right, or
    ///   `nil` if the clip could not be found.
    @discardableResult
    func splitVideoAudioClipByChannel(
        clipId: UUID,
        inLane laneId: UUID,
        reelId: UUID,
        names: [SplitChannel: String]
    ) -> [AudioLane]? {
        guard let laneIndex = timeline.audioLanes.firstIndex(where: { $0.id == laneId }),
              let sourceClip = timeline.audioLanes[laneIndex].clips.first(where: { $0.id == clipId }) else {
            return nil
        }

        let original = timeline.audioLanes[laneIndex]
        var destinations: [AudioLane] = []

        for channel in SplitChannel.allCases {
            let clip = AudioClip(
                mediaItemId: sourceClip.mediaItemId,
                sourceURL: sourceClip.sourceURL,
                sourceBookmark: sourceClip.sourceBookmark,
                timelineStartFrame: sourceClip.timelineStartFrame,
                durationFrames: sourceClip.durationFrames,
                sourceStartFrame: sourceClip.sourceStartFrame,
                sourceType: sourceClip.sourceType,
                sourceTrackIndex: sourceClip.sourceTrackIndex,
                volume: sourceClip.volume,
                isMuted: sourceClip.isMuted,
                name: names[channel],
                channelCount: 1,
                sampleRate: sourceClip.sampleRate,
                // Cleared deliberately: the existing extraction is the whole
                // stereo track, and using it here would play both sides on both
                // lanes. The per-channel file replaces it once written.
                extractedAudioURL: nil,
                sourceFrameRate: sourceClip.sourceFrameRate,
                sourceChannel: channel
            )

            // Reuse the side's existing lane if a reel has already been split,
            // so every split reel's left channel lands on one lane and every
            // right channel on another.
            if let existing = timeline.audioLanes.first(where: { $0.splitChannel == channel }) {
                timeline.addClip(clip, toLane: existing.id)
                if let updated = timeline.audioLanes.first(where: { $0.id == existing.id }) {
                    destinations.append(updated)
                }
                continue
            }

            let lane = AudioLane(
                name: names[channel] ?? channel.conventionalRoleName,
                clips: [clip],
                isMuted: original.isMuted,
                isSolo: original.isSolo,
                volume: original.volume,
                outputChannelOffset: original.outputChannelOffset,
                outputChannelCount: 2,
                outputDeviceUID: original.outputDeviceUID,
                // Both sides inherit where the video's audio was already going.
                //
                // Splitting is a change to how the audio is *organized*, not to
                // where it comes out. Pre-assigning the pair to the DX/SFX and MX
                // roles reads as helpful, but on a large interface those roles sit
                // high in the channel list - so the video's sound left the monitor
                // path the instant it was split, which is indistinguishable from
                // playback having broken. Inheriting keeps it audible; the lane's
                // own output menu is how it gets moved.
                outputMappingId: original.outputMappingId,
                isOutputDisabled: original.isOutputDisabled,
                colorIndex: (original.colorIndex + channel.channelIndex) % 8,
                // Left unset: the lane is shared by every split reel, so no one
                // reel owns it. `splitChannel` is what marks it as video audio.
                ownerVideoReelId: nil,
                splitChannel: channel
            )
            // Placed below the lane being split rather than above it, so the
            // original keeps its index while the pair is inserted and any other
            // reel's audio still sitting on it stays put.
            timeline.insertAudioLane(lane, at: laneIndex + 1 + destinations.count)
            destinations.append(lane)
        }

        // Only this reel's clip leaves the original lane. Any other reel's audio
        // stays exactly where it was; the lane goes only once it is empty.
        guard let currentIndex = timeline.audioLanes.firstIndex(where: { $0.id == laneId }) else {
            return destinations
        }
        timeline.audioLanes[currentIndex].clips.removeAll { $0.id == clipId }
        if timeline.audioLanes[currentIndex].clips.isEmpty {
            timeline.removeAudioLane(id: laneId)
        }

        return destinations
    }


    /// Remove a reel's split audio, leaving other reels' audio in place.
    ///
    /// Called when the video goes: its split channels have no meaning without
    /// it. Split lanes are shared, so this takes the reel's clips rather than
    /// the lanes - dropping a whole lane would delete every other split reel's
    /// audio with it. A lane emptied by the removal goes too, since an empty
    /// split lane is just clutter.
    ///
    /// Lanes owned outright are still removed whole. Those come from projects
    /// saved before splits were shared, where a lane really did belong to one
    /// reel.
    ///
    /// - Parameters:
    ///   - reelId: The reel being removed.
    ///   - sourceURL: That reel's media, used to find its clips on shared lanes.
    func removeLanesOwned(byReel reelId: UUID, sourceURL: URL? = nil) {
        for lane in timeline.audioLanes where lane.ownerVideoReelId == reelId {
            timeline.removeAudioLane(id: lane.id)
        }

        guard let sourceURL else { return }
        for lane in timeline.audioLanes where lane.splitChannel != nil {
            guard let index = timeline.audioLanes.firstIndex(where: { $0.id == lane.id }) else { continue }
            timeline.audioLanes[index].clips.removeAll { $0.sourceURL == sourceURL }
            if timeline.audioLanes[index].clips.isEmpty {
                timeline.removeAudioLane(id: lane.id)
            }
        }
    }

    /// Rename an audio lane
    func renameAudioLane(id: UUID, name: String) {
        if var lane = timeline.audioLanes.first(where: { $0.id == id }) {
            lane.name = name
            timeline.updateAudioLane(lane)
        }
    }

    /// Set lane mute state
    func setLaneMuted(id: UUID, muted: Bool) {
        if var lane = timeline.audioLanes.first(where: { $0.id == id }) {
            lane.isMuted = muted
            timeline.updateAudioLane(lane)
        }
    }

    /// Set lane solo state
    func setLaneSolo(id: UUID, solo: Bool) {
        if var lane = timeline.audioLanes.first(where: { $0.id == id }) {
            lane.isSolo = solo
            timeline.updateAudioLane(lane)
        }
    }

    /// Set lane level (linear gain, clamped to `0...LaneLevel.maxLinear`)
    func setLaneVolume(id: UUID, volume: Float) {
        if var lane = timeline.audioLanes.first(where: { $0.id == id }) {
            lane.volume = LaneLevel.clampedLinear(volume)
            timeline.updateAudioLane(lane)
        }
    }

    /// Adds a volume-automation envelope to a lane and shows its sub-lane.
    ///
    /// Automation is **standalone lanes only** (plan §2.4/§2.5): a lane
    /// carrying video audio has no independent level to ride, so the guard
    /// lives here rather than only in the header well that calls this - a
    /// menu command or a future caller gets the same refusal, not just the
    /// button.
    ///
    /// If the lane already has an envelope this only shows it; it does not
    /// discard existing points, since "Add Automation" on an already-added
    /// lane is reachable from the lane menu even while the sub-lane is
    /// hidden.
    ///
    /// - Parameter id: The lane to add automation to. A no-op if the lane
    ///   does not exist or is not standalone.
    func addAutomation(toLane id: UUID) {
        guard timeline.standaloneAudioLanes.contains(where: { $0.id == id }) else { return }
        guard var lane = timeline.audioLanes.first(where: { $0.id == id }) else { return }
        if lane.automation == nil {
            lane.automation = VolumeAutomation()
        }
        lane.isAutomationShown = true
        timeline.updateAudioLane(lane)
    }

    /// Shows or hides a lane's automation sub-lane. Purely view state - the
    /// envelope, if any, is still applied to playback and export either way
    /// (plan §2.2).
    ///
    /// - Parameters:
    ///   - shown: Whether the sub-lane should be drawn.
    ///   - laneId: The lane to change.
    func setAutomationShown(_ shown: Bool, laneId: UUID) {
        if var lane = timeline.audioLanes.first(where: { $0.id == laneId }) {
            lane.isAutomationShown = shown
            timeline.updateAudioLane(lane)
        }
    }

    /// Removes a lane's automation entirely and hides its sub-lane.
    ///
    /// - Parameter id: The lane to remove automation from.
    func removeAutomation(fromLane id: UUID) {
        if var lane = timeline.audioLanes.first(where: { $0.id == id }) {
            lane.automation = nil
            lane.isAutomationShown = false
            timeline.updateAudioLane(lane)
        }
    }

    /// Replaces a lane's envelope outright.
    ///
    /// Guarded the same way as ``addAutomation(toLane:)`` - a non-standalone
    /// lane's automation cannot be edited (plan §2.4).
    ///
    /// - Parameters:
    ///   - automation: The envelope to store.
    ///   - laneId: The lane to change. A no-op if it does not exist or is
    ///     not standalone.
    func setAutomation(_ automation: VolumeAutomation, laneId: UUID) {
        guard timeline.standaloneAudioLanes.contains(where: { $0.id == laneId }) else { return }
        guard var lane = timeline.audioLanes.first(where: { $0.id == laneId }) else { return }
        lane.automation = automation
        timeline.updateAudioLane(lane)
    }

    /// Restores a previously captured envelope, for undo.
    ///
    /// Unlike ``setAutomation(_:laneId:)`` this has no standalone guard: it
    /// is used to put back whatever was there before an edit, including on
    /// a lane that has since stopped being standalone, and refusing that
    /// would make undo lossy. Restoring `nil` also hides the sub-lane, since
    /// there is nothing to show; restoring a value onto a lane that has none
    /// shows it, and otherwise leaves the lane's current shown state alone.
    ///
    /// - Parameters:
    ///   - automation: The envelope to restore, or `nil` to remove it.
    ///   - laneId: The lane to change.
    func applyAutomation(_ automation: VolumeAutomation?, laneId: UUID) {
        if var lane = timeline.audioLanes.first(where: { $0.id == laneId }) {
            // Bringing an envelope back to a lane that has none (undoing a
            // Remove, redoing an Add) shows it: the user is asking to see
            // what came back, not to be told it exists behind a strip.
            if automation != nil, lane.automation == nil {
                lane.isAutomationShown = true
            }
            lane.automation = automation
            if automation == nil {
                lane.isAutomationShown = false
            }
            timeline.updateAudioLane(lane)
        }
    }

    /// Set lane output channel offset
    func setLaneOutputOffset(id: UUID, offset: Int) {
        if var lane = timeline.audioLanes.first(where: { $0.id == id }) {
            lane.outputChannelOffset = offset
            timeline.updateAudioLane(lane)
        }
    }

    /// Set lane output device UID (nil = use global default)
    func setLaneOutputDevice(id: UUID, deviceUID: String?) {
        if var lane = timeline.audioLanes.first(where: { $0.id == id }) {
            lane.outputDeviceUID = deviceUID
            timeline.updateAudioLane(lane)
        }
    }

    /// Set lane output mapping (nil = default)
    ///
    /// `MappedAudioOutput.channelStart`, `AudioLane.outputChannelOffset` and the
    /// engine's `outputOffset` are all 0-based indices into the device's output
    /// buffer, so the mapping's channel carries across unchanged. Only the UI
    /// converts, printing `channelStart + 1` for the 1-based numbers on the
    /// hardware. Subtracting here sent every output that does not start on
    /// channel 1 a channel low - MX on "Out 3-4" reached hardware 2-3.
    func setLaneOutputMapping(id: UUID, mapping: MappedAudioOutput?) {
        if var lane = timeline.audioLanes.first(where: { $0.id == id }) {
            lane.outputMappingId = mapping?.id
            // Choosing a destination undoes None.
            lane.isOutputDisabled = false
            if let mapping = mapping {
                lane.outputChannelOffset = max(0, mapping.channelStart)
                lane.outputChannelCount = max(1, mapping.channelCount)
            } else {
                lane.outputChannelOffset = 0
                lane.outputChannelCount = 2
            }
            timeline.updateAudioLane(lane)
        }
    }

    /// Route a lane to nothing, silencing it.
    ///
    /// The lane keeps its clips, its volume and its mute state - only its
    /// destination is removed. Choosing any output through
    /// ``setLaneOutputMapping(id:mapping:)`` restores it.
    ///
    /// - Parameter id: The lane to silence.
    func disableLaneOutput(id: UUID) {
        if var lane = timeline.audioLanes.first(where: { $0.id == id }) {
            lane.isOutputDisabled = true
            lane.outputMappingId = nil
            timeline.updateAudioLane(lane)
        }
    }

    /// Reorder an audio lane to a new position.
    ///
    /// - Parameters:
    ///   - fromIndex: Source position of the lane
    ///   - toIndex: Target position for the lane
    func moveAudioLane(from fromIndex: Int, to toIndex: Int) {
        timeline.moveLane(from: fromIndex, to: toIndex)
    }

    // MARK: - Audio Lane Index-Based Convenience Methods

    /// Toggle lane mute state by index
    func toggleLaneMute(at index: Int) {
        guard index >= 0, index < timeline.audioLanes.count else { return }
        var lane = timeline.audioLanes[index]
        lane.isMuted.toggle()
        timeline.updateAudioLane(lane)
    }

    /// Toggle lane solo state by index
    func toggleLaneSolo(at index: Int) {
        guard index >= 0, index < timeline.audioLanes.count else { return }
        var lane = timeline.audioLanes[index]
        lane.isSolo.toggle()
        timeline.updateAudioLane(lane)
    }

    /// Set lane volume by index
    func setLaneVolume(at index: Int, volume: Float) {
        guard index >= 0, index < timeline.audioLanes.count else { return }
        var lane = timeline.audioLanes[index]
        lane.volume = LaneLevel.clampedLinear(volume)
        timeline.updateAudioLane(lane)
    }

    // MARK: - Audio Clip Operations

    /// Add an audio clip from a file to a lane
    func addAudioClip(from url: URL, toLane laneId: UUID, at timelineFrame: Int) async throws -> AudioClip? {
        guard timeline.audioLanes.contains(where: { $0.id == laneId }) else {
            return nil
        }
        let session = documentSessionID

        // Start security-scoped access before creating bookmark
        let didStartAccess = url.startAccessingSecurityScopedResource()
        defer {
            if didStartAccess {
                url.stopAccessingSecurityScopedResource()
            }
        }

        // Create security-scoped bookmark (while access is active)
        let bookmark = try url.bookmarkData(
            options: .withSecurityScope,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )

        // Get audio metadata
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)

        guard let audioTrack = audioTracks.first else {
            throw TimelineError.noAudioTrack
        }

        // Get channel count from audio format
        let formatDescriptions = try await audioTrack.load(.formatDescriptions)
        var channelCount = 2 // Default stereo
        var sampleRate: Double = 48000

        if let formatDesc = formatDescriptions.first {
            let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc)
            if let format = asbd?.pointee {
                channelCount = Int(format.mChannelsPerFrame)
                sampleRate = format.mSampleRate
            }
        }

        let durationFrames = Int(duration.seconds * timeline.config.frameRate.fps)

        let clip = AudioClip(
            sourceURL: url,
            sourceBookmark: bookmark,
            timelineStartFrame: timelineFrame,
            durationFrames: durationFrames,
            sourceStartFrame: 0,
            sourceType: .audioFile,
            channelCount: channelCount,
            sampleRate: sampleRate
        )

        // The project this was meant for may have been replaced while the file was read.
        guard session == documentSessionID else { throw CancellationError() }

        // Explicitly notify observers before mutation to ensure SwiftUI sees the change
        objectWillChange.send()
        timeline.addClip(clip, toLane: laneId)
        extendTimelineIfNeeded(toEndFrame: clip.timelineEndFrame)
        debugPrint("TimelineManager.addAudioClip: Added clip to lane, timeline now has \(timeline.audioLanes.map { "\($0.name):\($0.clips.count)" })")
        return clip
    }

    /// Add an audio clip without creating security-scoped bookmarks (UI testing only).
    func addAudioClipForTesting(from url: URL, toLane laneId: UUID, at timelineFrame: Int) async throws -> AudioClip? {
        guard timeline.audioLanes.contains(where: { $0.id == laneId }) else {
            return nil
        }

        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)

        guard let audioTrack = audioTracks.first else {
            throw TimelineError.noAudioTrack
        }

        let formatDescriptions = try await audioTrack.load(.formatDescriptions)
        var channelCount = 2
        var sampleRate: Double = 48000

        if let formatDesc = formatDescriptions.first,
           let format = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc)?.pointee {
            channelCount = Int(format.mChannelsPerFrame)
            sampleRate = format.mSampleRate
        }

        let durationFrames = Int(duration.seconds * timeline.config.frameRate.fps)

        let clip = AudioClip(
            sourceURL: url,
            sourceBookmark: nil,
            timelineStartFrame: timelineFrame,
            durationFrames: durationFrames,
            sourceStartFrame: 0,
            sourceType: .audioFile,
            channelCount: channelCount,
            sampleRate: sampleRate
        )

        timeline.addClip(clip, toLane: laneId)
        extendTimelineIfNeeded(toEndFrame: clip.timelineEndFrame)
        return clip
    }

    /// Extract audio from a video reel and add it to a lane
    /// - Parameters:
    ///   - reelId: The video reel to extract audio from
    ///   - trackIndex: The audio track index to extract
    ///   - laneId: The lane to add the audio clip to
    ///   - preExtractedURL: Optional pre-extracted audio file URL (for immediate playback)
    func extractAudioFromReel(
        _ reelId: UUID,
        trackIndex: Int,
        toLane laneId: UUID,
        preExtractedURL: URL? = nil
    ) async throws -> AudioClip? {
        guard let reel = timeline.videoReels.first(where: { $0.id == reelId }),
              timeline.audioLanes.contains(where: { $0.id == laneId }) else {
            return nil
        }

        // Use the source URL directly - security access is managed by addVideoReel
        // and stays active until reel is removed
        let asset = AVURLAsset(url: reel.sourceURL)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)

        guard trackIndex < audioTracks.count else {
            throw TimelineError.invalidTrackIndex
        }

        let audioTrack = audioTracks[trackIndex]

        // Get channel count from audio format
        let formatDescriptions = try await audioTrack.load(.formatDescriptions)
        var channelCount = 2
        var sampleRate: Double = 48000

        if let formatDesc = formatDescriptions.first {
            let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc)
            if let format = asbd?.pointee {
                channelCount = Int(format.mChannelsPerFrame)
                sampleRate = format.mSampleRate
            }
        }

        let clip = AudioClip(
            mediaItemId: reel.mediaItemId,
            sourceURL: reel.sourceURL,
            sourceBookmark: reel.sourceBookmark,
            timelineStartFrame: reel.timelineStartFrame,
            durationFrames: reel.durationFrames,
            sourceStartFrame: reel.sourceStartFrame,
            sourceType: .videoTrack,
            sourceTrackIndex: trackIndex,
            channelCount: channelCount,
            sampleRate: sampleRate,
            extractedAudioURL: preExtractedURL,
            sourceFrameRate: reel.sourceFrameRate
        )

        timeline.addClip(clip, toLane: laneId)
        extendTimelineIfNeeded(toEndFrame: clip.timelineEndFrame)
        return clip
    }

    /// Remove an audio clip from a lane
    func removeAudioClip(clipId: UUID, fromLane laneId: UUID) {
        if let clip = timeline.audioLanes.first(where: { $0.id == laneId })?
            .clips.first(where: { $0.id == clipId }) {
            // Its extracted audio is a cache; undo remakes it if the clip returns.
            deleteExtractedAudio(of: clip)
        }
        timeline.removeClip(clipId: clipId, fromLane: laneId)
        shrinkTimelineToContent()
    }

    /// Move an audio clip to a new position
    func moveAudioClip(clipId: UUID, inLane laneId: UUID, to newFrame: Int) {
        moveAudioClip(clipId: clipId, inLane: laneId, to: newFrame, moveLinkedReel: true)
    }

    private func moveAudioClip(clipId: UUID, inLane laneId: UUID, to newFrame: Int, moveLinkedReel shouldMoveLinkedReel: Bool) {
        guard let laneIndex = timeline.audioLanes.firstIndex(where: { $0.id == laneId }),
              var clip = timeline.audioLanes[laneIndex].clips.first(where: { $0.id == clipId }) else { return }

        let oldFrame = clip.timelineStartFrame
        guard oldFrame != newFrame else { return }

        clip.timelineStartFrame = newFrame
        timeline.audioLanes[laneIndex].updateClip(clip)

        // Auto-extend timeline if clip now exceeds duration
        let clipEndFrame = newFrame + clip.durationFrames
        if clipEndFrame > timeline.config.durationFrames {
            let paddingFrames = Int(Self.defaultPaddingMinutes * 60.0 * timeline.config.frameRate.fps)
            extendTimelineIfNeeded(toEndFrame: clipEndFrame + paddingFrames)
        }

        guard shouldMoveLinkedReel, clip.sourceType == .videoTrack else { return }
        moveLinkedReel(for: clip, oldFrame: oldFrame, newFrame: newFrame)
    }

    /// Mark or unmark an audio clip as placed without any timecode of its own.
    ///
    /// Set by import when nothing said where the file belongs; cleared when the
    /// user states a position. See ``AudioClip/placedWithoutTimecode``.
    ///
    /// - Parameters:
    ///   - clipId: The clip.
    ///   - placedWithoutTimecode: The new value.
    func setAudioClipPlacedWithoutTimecode(clipId: UUID, _ placedWithoutTimecode: Bool) {
        for laneIndex in timeline.audioLanes.indices {
            guard var clip = timeline.audioLanes[laneIndex].clips.first(where: { $0.id == clipId }) else { continue }
            guard clip.placedWithoutTimecode != placedWithoutTimecode else { return }
            clip.placedWithoutTimecode = placedWithoutTimecode
            timeline.audioLanes[laneIndex].updateClip(clip)
            return
        }
    }

    /// Move an audio clip to a different lane
    func moveAudioClipToLane(clipId: UUID, fromLane: UUID, toLane: UUID, at timelineFrame: Int? = nil) {
        if let fromIndex = timeline.audioLanes.firstIndex(where: { $0.id == fromLane }),
           var clip = timeline.audioLanes[fromIndex].clips.first(where: { $0.id == clipId }) {
            // Remove from old lane
            timeline.audioLanes[fromIndex].removeClip(id: clipId)

            // Update position if specified
            if let frame = timelineFrame {
                clip.timelineStartFrame = frame
            }

            // Add to new lane
            if let toIndex = timeline.audioLanes.firstIndex(where: { $0.id == toLane }) {
                timeline.audioLanes[toIndex].addClip(clip)
            }
        }
    }

    private func moveLinkedReel(for clip: AudioClip, oldFrame: Int, newFrame: Int) {
        guard let reel = timeline.videoReels.first(where: {
            $0.sourceURL == clip.sourceURL &&
            $0.sourceStartFrame == clip.sourceStartFrame &&
            $0.durationFrames == clip.durationFrames &&
            $0.timelineStartFrame == oldFrame
        }) else { return }

        moveVideoReel(id: reel.id, to: newFrame, moveLinkedAudio: false)
        moveLinkedAudioClips(for: reel, oldFrame: oldFrame, newFrame: newFrame, excludingClipId: clip.id)
    }

    private func moveLinkedAudioClips(
        for reel: VideoReel,
        oldFrame: Int,
        newFrame: Int,
        excludingClipId: UUID?
    ) {
        for laneIndex in timeline.audioLanes.indices {
            let clips = timeline.audioLanes[laneIndex].clips
            for clip in clips where isLinked(clip, to: reel, at: oldFrame) {
                guard clip.id != excludingClipId else { continue }
                var updated = clip
                updated.timelineStartFrame = newFrame
                timeline.audioLanes[laneIndex].updateClip(updated)
            }
        }
    }

    private func isLinked(_ clip: AudioClip, to reel: VideoReel, at startFrame: Int) -> Bool {
        clip.sourceType == .videoTrack &&
        clip.sourceURL == reel.sourceURL &&
        clip.sourceStartFrame == reel.sourceStartFrame &&
        clip.durationFrames == reel.durationFrames &&
        clip.timelineStartFrame == startFrame
    }

    /// Update the source URL for an audio clip (used when relocating missing files)
    func updateAudioClipURL(clipId: UUID, inLane laneId: UUID, newURL: URL) {
        if let laneIndex = timeline.audioLanes.firstIndex(where: { $0.id == laneId }),
           var clip = timeline.audioLanes[laneIndex].clips.first(where: { $0.id == clipId }) {
            clip.sourceURL = newURL
            clip.sourceBookmark = try? newURL.bookmarkData(options: .withSecurityScope)
            repointedClips[clipId] = Repoint(url: newURL, bookmark: clip.sourceBookmark)
            failedExtractionClipIds.removeAll()
            timeline.audioLanes[laneIndex].updateClip(clip)
        }
    }

    /// Set clip mute state
    func setClipMuted(clipId: UUID, inLane laneId: UUID, muted: Bool) {
        if let laneIndex = timeline.audioLanes.firstIndex(where: { $0.id == laneId }),
           var clip = timeline.audioLanes[laneIndex].clips.first(where: { $0.id == clipId }) {
            clip.isMuted = muted
            timeline.audioLanes[laneIndex].updateClip(clip)
        }
    }

    /// Set clip volume
    func setClipVolume(clipId: UUID, inLane laneId: UUID, volume: Float) {
        if let laneIndex = timeline.audioLanes.firstIndex(where: { $0.id == laneId }),
           var clip = timeline.audioLanes[laneIndex].clips.first(where: { $0.id == clipId }) {
            clip.volume = max(0, min(1, volume))
            timeline.audioLanes[laneIndex].updateClip(clip)
        }
    }

    /// Update extracted audio URL for an audio clip (used when background extraction completes)
    func updateExtractedAudioURL(clipId: UUID, inLane laneId: UUID, extractedURL: URL) {
        if let laneIndex = timeline.audioLanes.firstIndex(where: { $0.id == laneId }),
           var clip = timeline.audioLanes[laneIndex].clips.first(where: { $0.id == clipId }) {
            clip.extractedAudioURL = extractedURL
            timeline.audioLanes[laneIndex].updateClip(clip)
        }
    }

    /// Update extracted audio URL for an audio clip by searching all lanes.
    ///
    /// Convenience method when the lane ID is not known. Used when background
    /// extraction completes for multi-track video audio.
    ///
    /// - Parameters:
    ///   - clipId: The clip to update.
    ///   - url: The extracted audio file URL.
    func updateExtractedAudioURL(clipId: UUID, url: URL) {
        for laneIndex in timeline.audioLanes.indices {
            if var clip = timeline.audioLanes[laneIndex].clips.first(where: { $0.id == clipId }) {
                clip.extractedAudioURL = url
                timeline.audioLanes[laneIndex].updateClip(clip)
                return
            }
        }
    }

    /// Trim an audio clip
    func trimAudioClip(clipId: UUID, inLane laneId: UUID, newStartFrame: Int, newDurationFrames: Int, newSourceStartFrame: Int) {
        if let laneIndex = timeline.audioLanes.firstIndex(where: { $0.id == laneId }),
           var clip = timeline.audioLanes[laneIndex].clips.first(where: { $0.id == clipId }) {
            clip.timelineStartFrame = newStartFrame
            clip.durationFrames = newDurationFrames
            clip.sourceStartFrame = newSourceStartFrame
            timeline.audioLanes[laneIndex].updateClip(clip)
        }
    }

    // MARK: - Playhead Operations

    /// Seek to a specific timeline frame
    func seekToFrame(_ frame: Int) {
        currentFrame = max(0, min(frame, timeline.config.durationFrames - 1))
    }

    /// Seek to a specific timecode
    func seekToTimecode(_ timecode: Timecode) {
        let frame = timeline.config.frame(for: timecode)
        seekToFrame(frame)
    }

    /// Get the current timecode
    var currentTimecode: Timecode {
        timeline.config.timecode(at: currentFrame)
    }

    // MARK: - Queries

    /// Get the video reel at the current playhead position
    var currentVideoReel: VideoReel? {
        timeline.videoReel(at: currentFrame)
    }

    /// Get all active audio clips at the current playhead position
    var currentAudioClips: [(lane: AudioLane, clip: AudioClip)] {
        timeline.activeAudioClips(at: currentFrame)
    }

    /// Check if the playhead is in a video gap
    var isInVideoGap: Bool {
        timeline.isVideoGap(at: currentFrame)
    }
}

// MARK: - Errors
// TimelineError is now defined in TimelineServiceProtocol.swift

// MARK: - Audio Routing Authority
//
// One place decides how lanes follow the outputs defined in Settings. The
// dropdowns render whatever these rules produce; they never resolve routing
// themselves:
//
//  1. NAMES ARE NOT COPIED. A lane stores the mapping's identity, and the menu
//     reads the current name from Settings - so renaming "MX" to "Music" in
//     Settings retitles every lane using it, with nothing to keep in sync.
//
//  2. A LANE KEEPS ITS MAPPING WHILE THAT MAPPING EXISTS.
//
//  3. IF A MAPPING DISAPPEARS, MATCH THE CHANNELS. Switching interfaces
//     replaces every mapping with new identities, but a lane sent to channels
//     3-4 still means channels 3-4. Re-binding by channel range keeps a project
//     routed correctly across a device change.
//
//  4. OTHERWISE CLEAR IT. An unresolvable mapping shows as "NONE" rather than
//     silently routing audio somewhere the user did not choose.
//
//  5. NONE IS LEFT ALONE. A lane the user routed to None is not an unassigned
//     lane waiting to be filled in - it is silent on purpose, and no rule above
//     applies to it.

extension TimelineManager {
    /// Re-bind lanes after the set of configured outputs changes.
    ///
    /// - Parameter outputs: The outputs currently defined for the active device.
    func reconcileOutputMappings(with outputs: [MappedAudioOutput]) {
        guard !outputs.isEmpty else { return }
        let byId = Dictionary(uniqueKeysWithValues: outputs.map { ($0.id, $0) })

        for lane in timeline.audioLanes {
            // Rule 5: None is a choice, not an absence. Re-binding by channel
            // would otherwise adopt whichever output sits on the channels the
            // lane happened to keep, quietly un-silencing it.
            if lane.isOutputDisabled { continue }

            // Rule 2.
            if let id = lane.outputMappingId, byId[id] != nil { continue }

            // Rule 3: same channels, new identity. Compared the same way
            // `setLaneOutputMapping` assigns, so a lane re-binds to the output it
            // is actually playing out of.
            let match = outputs.first {
                max(0, $0.channelStart) == lane.outputChannelOffset
                    && max(1, $0.channelCount) == lane.outputChannelCount
            }

            // Rule 4 when there is no match.
            setLaneOutputMapping(id: lane.id, mapping: match)
        }
    }
}
