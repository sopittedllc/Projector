import Foundation

/// Timestamped trace of the MTC chase path, for diagnosing start and stop
/// behaviour against a real DAW.
///
/// `NSLog` for the same reason `midiLog` uses it: stdout is fully buffered when
/// redirected to a file, so `print` output disappears exactly when it is being
/// collected. Capture with:
///
/// ```
/// Projector.app/Contents/MacOS/Projector > trace.log 2>&1
/// ```
@inline(__always)
func syncTrace(_ message: @autoclosure () -> String) {
    #if DEBUG
    NSLog(">>> [SYNC] \(message())")
    #endif
}

@preconcurrency import AVFoundation
import os
import Combine
import SwiftTimecodeCore
import AudioToolbox

// MARK: - PlaybackEngine

/// Multi-reel playback engine with timeline support.
///
/// `PlaybackEngine` manages seamless video reel switching and multiple audio clip playback
/// across a unified timeline. It handles the complexity of multi-asset playback including
/// gap handling, preloading, and audio routing through a matrix mixer.
///
/// ## Architecture
///
/// ```
/// ┌─────────────────────────────────────────────────────────────────┐
/// │                    TransportActor                               │
/// │  (bridges PlaybackEngine to TransportServiceProtocol)           │
/// └─────────────────────────────────────────────────────────────────┘
///                               │
///                               ▼
/// ┌─────────────────────────────────────────────────────────────────┐
/// │              PlaybackEngine (this file)                         │
/// │  - Multi-reel video playback with seamless transitions          │
/// │  - Gap handling (timer-based frame advancement)                 │
/// │  - Audio routing via AVAudioEngine + MatrixMixer                │
/// │  - Preloading for smooth reel transitions                       │
/// └─────────────────────────────────────────────────────────────────┘
///                               │
///                 ┌─────────────┼─────────────┐
///                 ▼             ▼             ▼
/// ┌───────────────────┐ ┌────────────┐ ┌──────────────┐
/// │     AVPlayer      │ │ AVAudioEngine│ │   Timeline  │
/// │ (video playback)  │ │ (audio routing) │ │  (data model)│
/// └───────────────────┘ └────────────┘ └──────────────┘
/// ```
///
/// ## Thread Safety
///
/// This class is `@MainActor`-isolated for safe SwiftUI observation. Heavy operations
/// like audio extraction run on background queues. The audio engine uses its own
/// internal dispatch queues for buffer processing.
///
/// ## Video Playback
///
/// Video reels are loaded from the timeline and played via AVPlayer. When approaching
/// a reel boundary (within 5 seconds), the next reel is preloaded for seamless transition.
/// Gaps between reels are handled by a timer that advances the frame counter.
///
/// ## Audio Routing
///
/// Audio clips are played through an AVAudioEngine graph:
/// ```
/// PlayerNode -> RateConverter -> MatrixMixer -> MainMixer -> OutputNode
/// ```
///
/// The MatrixMixer allows flexible channel routing (e.g., mono to specific outputs,
/// stereo to channels 3-4, etc.) for multi-channel audio interfaces.
///
/// ## Usage
///
/// ```swift
/// let engine = PlaybackEngine(timeline: project.timeline)
///
/// // Load and play
/// try await engine.loadReel(videoReel)
/// engine.play()
///
/// // Seek to timecode
/// engine.seekToFrame(1000)
///
/// // Configure audio output
/// engine.setAudioOutputDevice(deviceUID)
/// ```
@MainActor
final class PlaybackEngine: ObservableObject {
    // MARK: - Published Properties

    /// Primary video player (current reel)
    @Published private(set) var currentPlayer: AVPlayer?

    /// Name of the codec blocking playback, when the current reel cannot be decoded.
    ///
    /// Set whenever loading a reel fails for want of a decoder, and cleared on any
    /// successful load. Published because the failure is otherwise invisible: seven of
    /// the nine callers of ``loadReel(_:)`` cannot surface a thrown error, so without
    /// this the picture just goes black and nothing says why.
    @Published private(set) var unplayableCodecName: String?

    /// Display name of the reel whose media could not be loaded, or `nil` when the
    /// current reel is loaded.
    ///
    /// Set by every failed ``loadReel(_:)`` - a missing file, an unreadable one, or
    /// one with no decoder - after the previous player has been released, so the
    /// picture can never be the last reel's playing in the missing one's place.
    /// Cleared by the next successful load or preloaded switch. When the cause is a
    /// missing decoder, ``unplayableCodecName`` is also set and the view shows that
    /// explanation in preference to this one.
    @Published private(set) var offlineReelName: String?

    /// Whether playback is active
    @Published private(set) var isPlaying = false

    /// Current position on the master timeline (in frames)
    ///
    /// Every seek, MTC jump, gap-timer tick and playback advance assigns
    /// this, so `didSet` is the one place that reconciles automated lane
    /// volume with position - see ``applyAutomationGainIfNeeded()``.
    @Published private(set) var currentFrame: Int = 0 {
        didSet { applyAutomationGainIfNeeded() }
    }

    /// Current timecode based on timeline position
    @Published private(set) var currentTimecode: Timecode

    /// Duration of the timeline in frames
    @Published private(set) var durationFrames: Int = 0

    /// Whether video is currently in a gap (no reel at current position)
    @Published private(set) var isInGap = false

    /// Active video reel at current position (nil if in gap)
    @Published private(set) var activeReel: VideoReel?

    /// Has any content loaded
    @Published private(set) var hasContent = false

    /// User has manually stopped - overrides MTC auto-play until user plays or MTC restarts
    @Published private(set) var transportOverride = false

    /// Whether we're in MTC sync mode (following external timecode)
    @Published private(set) var isMTCSynced = false

    // MARK: - Audio Metering

    /// Left channel meter level (0.0-1.0, RMS normalized)
    @Published private(set) var meterLevelLeft: Float = 0

    /// Right channel meter level (0.0-1.0, RMS normalized)
    @Published private(set) var meterLevelRight: Float = 0

    /// Whether audio metering is enabled
    @Published private(set) var isMeteringEnabled = false

    /// Target frame from MTC (for drift calculation)
    private var mtcTargetFrame: Int = 0

    /// Last time playback was corrected to the incoming MTC position.
    private var lastMTCResyncTime: Date = .distantPast

    /// Minimum interval between corrective seeks to prevent seek storms.
    private let minimumMTCResyncInterval: TimeInterval = 0.25

    /// When a position last arrived from MTC.
    ///
    /// Drift correction is only meaningful against timecode that is still
    /// coming in; see `handleTimeUpdate`.
    private var lastMTCArrival: Date = .distantPast

    /// A timeline frame and the host time at which the transport is at it.
    struct ClockPairing: Equatable {
        /// A timeline frame, unclamped: may lie before the timeline in a pre-roll.
        let frame: Int
        /// `mach_absolute_time` units.
        let hostTime: UInt64
    }

    /// The last trustworthy pairing of a timeline frame with host time.
    ///
    /// The chase lock supplies one - when the receiver predicts the transport
    /// reaches a timecode - even when the lock could not be scheduled because
    /// its reel was not loaded. Anything that has to start *later* than the
    /// lock, such as a reel that had to load first, projects from it instead of
    /// starting from wherever it happens to be when it is ready.
    ///
    /// Dropped by ``invalidateChasePairing()`` whenever the transport may have
    /// moved other than by rolling: locate, dropout, stop, a reading that
    /// disagrees with it, a project unloading.
    private var chasePairing: ClockPairing?

    /// Whether a chase pairing is held. A test seam.
    var hasChasePairing: Bool { chasePairing != nil }

    /// The frame and time of the latest tick of the gap clock.
    private var gapPairing: ClockPairing?

    /// The reel an MTC-driven load is in flight for.
    private var mtcLoadingReelId: UUID?

    /// How many reel loads MTC has started. A test seam: a reading arrives
    /// every 50ms and must not start one each while the first is in flight.
    private(set) var mtcReelLoadsStarted = 0

    /// Whether the decoder has been primed for an imminent `play()`.
    ///
    /// Cleared wherever the position changes, because a seek discards what
    /// `preroll(atRate:)` filled.
    private var hasPrerolled = false

    /// Whether picture is paused because timecode went quiet, as opposed to
    /// because the transport stopped.
    ///
    /// A hold is reversible and cheap: the player keeps its item and position,
    /// so resuming is a `play()` on primed pipelines rather than a reload.
    private var isPictureParked = false

    /// A predicted lock has armed both media clocks and `.sync` must not start
    /// them a second time.
    private var hasScheduledChaseLock = false

    /// A reel's first frame held on screen while the transport pre-rolls into it.
    ///
    /// A DAW starts timecode ahead of where it was parked - a second, here -
    /// so pressing play at the head of picture puts timecode *before* the first
    /// reel. That used to read as a gap: the viewer went black, the chase lock
    /// found no reel to schedule, and picture was started late by a seek once
    /// timecode reached it. Now the reel the transport is rolling into stays on
    /// its first frame and is scheduled to start there. See
    /// ``prerollReel(before:)``.
    private var prerollHold: PrerollHold?

    /// Identifies the pending scheduled start of a pre-rolled reel.
    ///
    /// Separate from ``prerollHold`` because the hold ends when timecode
    /// reaches the reel, which can be just before the start is issued; the
    /// start must still happen then. Anything that stops or moves the
    /// transport clears this, and a start whose token no longer matches is
    /// dropped.
    private var prerollStartToken: UUID?

    /// The single roll decision used by both picture and audio.
    var shouldMediaRoll: Bool {
        isPlaying && !isPictureParked
    }

    /// Where picture was parked, and when.
    private var parkedAtFrame = 0
    private var parkedAt: Date = .distantPast

    /// Consecutive timecode updates that have advanced from the parked frame at
    /// roughly real time.
    ///
    /// Evidence that the transport is actually rolling, rather than one stray
    /// position. A single update cannot un-park picture, because a single
    /// update is exactly what a receiver draining its pre-stop position looks
    /// like.
    private var advancesWhileParked = 0

    /// Timecode seen moving in real time while picture is parked.
    ///
    /// Kept apart from the parked frame: a transport can locate in one place
    /// and roll on in another, and measuring its motion only from the locate
    /// meant such a pass was never believed - picture stayed frozen until the
    /// DAW stopped.
    private struct RollEvidence {
        /// The first reading of the run.
        let first: ClockPairing
        /// The reading that arrived with the least delay, which is the best
        /// statement of where the transport is.
        var best: ClockPairing
        /// The newest frame reported.
        var latestFrame: Int
    }

    /// The current run of real-time readings, if picture is parked. See ``RollEvidence``.
    private var rollEvidence: RollEvidence?

    /// The chase pairing picture was running to when it was parked.
    ///
    /// Exact where ``RollEvidence`` is good to about a frame, so it is used
    /// again if the transport turns out never to have moved.
    private var pairingBeforePark: ClockPairing?

    /// How far, in frames, the evidence may sit from ``pairingBeforePark`` for
    /// that to still describe the transport.
    private static let unmovedTransportFrames = 2.5

    /// How far, in frames, a run of readings may stray from real time and still
    /// be a transport rolling. Wide enough for readings two frames apart that
    /// arrive late, and tight enough that a slow jog is not taken for one.
    private static let rollEvidenceToleranceFrames = 2.5

    /// How many consecutive advancing updates release a park.
    private static let advancesToUnpark = 2

    /// How long a park must stand before advancing timecode can release it.
    ///
    /// Advance alone cannot tell a rolling transport from a stopping one. After
    /// a locate the receiver drains, and the drain *walks forward from the
    /// locate* - traced as three frames in 84ms, which is real-time motion by
    /// any arithmetic. Nothing in the timecode distinguishes it.
    ///
    /// What distinguishes them is that a stopped transport stops sending.
    /// Measured against a DAW, timecode ceased about 130ms after the locate, so
    /// outlasting the drain is the test, and the dwell is what performs it: only
    /// a transport still producing timecode at the far end of this is really
    /// rolling.
    ///
    /// The cost is a locate mid-playback freezing picture for this long before
    /// resuming. That is rare, and small next to replaying a second of the reel
    /// on every stop.
    private static let parkDwellBeforeUnpark: TimeInterval = 0.25

    /// A position the transport located to, which outranks MTC until timecode
    /// agrees with it.
    ///
    /// Nil when no locate is outstanding. See ``noteLocate(toFrame:)``.
    private var pendingLocateFrame: Int?

    /// When ``pendingLocateFrame`` was issued.
    private var pendingLocateAt: Date = .distantPast

    /// How long a locate outranks MTC that disagrees with it.
    ///
    /// Long enough to cover a receiver freewheeling out its pre-stop position -
    /// measured at under 20ms - and short enough that a locate the DAW never
    /// followed through on cannot wedge tracking.
    private static let locateAuthorityWindow: TimeInterval = 0.5

    /// How near a locate MTC must land to count as having caught up.
    ///
    /// A DAW resumes timecode a frame or two either side of where it located,
    /// so this cannot be exact.
    private static let locateAgreementFrames = 5

    /// Whether a timecode frame is physically reachable from a recent locate.
    ///
    /// Kept pure so the DAW's observed locate/drain sequence can be regression
    /// tested without constructing AVFoundation players.
    static func acceptsMTCFrame(
        _ frame: Int,
        afterLocate locate: Int,
        elapsed: TimeInterval,
        framesPerSecond: Double
    ) -> Bool {
        let couldHaveAdvanced = Int(max(0, elapsed) * framesPerSecond)
        let lowest = locate - locateAgreementFrames
        let highest = locate + couldHaveAdvanced + locateAgreementFrames
        return frame >= lowest && frame <= highest
    }

    /// Whether movement after a hold is consistent with real-time rolling.
    static func isRollingAfterHold(
        from parkedFrame: Int,
        to reportedFrame: Int,
        elapsed: TimeInterval,
        framesPerSecond: Double
    ) -> Bool {
        let expected = max(0, elapsed) * framesPerSecond
        let advanced = Double(reportedFrame - parkedFrame)
        return advanced >= 1
            && abs(advanced - expected) <= Double(locateAgreementFrames)
    }

    #if DEBUG
    /// Trace-only: when `play()` was last called, to measure time to first picture.
    private var tracePlayStart: Date?

    /// Trace-only: last video frame seen, to detect the first that moves.
    private var traceLastVideoFrame = -1
    #endif

    /// Whether MTC has driven the position since sync was last established.
    ///
    /// Guards the settle on stop, so the `.idle` that Combine delivers the
    /// instant the app subscribes cannot seek a freshly-opened project to
    /// frame zero.
    private var hasReceivedMTC = false

    /// How stale the last MTC position may be and still be worth correcting to.
    ///
    /// A full timecode assembles every two frames, and the sink feeding
    /// `syncToMTC` is throttled at 50ms, so anything still arriving is well
    /// under this. Past it, the receiver is freewheeling and `mtcTargetFrame`
    /// has stopped moving - correcting to it would be correcting to a position
    /// the DAW has left.
    private static let mtcStaleAfter: TimeInterval = 0.2

    /// How far MTC must jump *forward* before it is read as a locate rather
    /// than the timeline running.
    ///
    /// Generous on purpose: seeking on every small forward discrepancy would
    /// stall the decoder mid-playback, which is the failure this threshold was
    /// introduced to prevent. Locates that arrive as MTC Full Frame no longer
    /// depend on it - `MIDISyncActor` raises those as locates - so this only has
    /// to catch a DAW that shuttles by sending running timecode.
    private static let mtcForwardLocateFrames = 10

    /// How far MTC must run *backwards* before it is read as a locate.
    ///
    /// Small, because running timecode never goes backwards. Two frames is
    /// there to absorb rounding when an incoming rate is converted into the
    /// project's, not to tolerate real movement.
    private static let mtcBackwardLocateFrames = 2

    /// The longest pre-roll treated as leading into the reel after it.
    ///
    /// DAW pre-roll settings run to a few seconds. Timecode further than this
    /// ahead of a reel is the transport sitting in a gap, which shows black.
    private static let maxPrerollSeconds: Double = 10

    /// How long before a pre-rolled reel's start the start is issued.
    ///
    /// The start itself is timed by `setRate(_:time:atHostTime:)`, so this only
    /// has to land comfortably ahead of it on a busy main thread. Issuing it
    /// a whole pre-roll early would instead have the player run *from* an
    /// earlier item time to arrive on schedule, which shows the frames before
    /// the reel's in-point.
    private static let prerollStartLeadSeconds: Double = 0.25

    /// How many frames past a reading the chase pairing may disagree with it
    /// before the pairing is dropped.
    ///
    /// A reading is a whole timecode assembled every two frames and published
    /// through a 50ms throttle, so it is itself up to about three frames behind
    /// the transport. A pairing further out than this is not that jitter: the
    /// transport has been located, or its clock has drifted from ours.
    private static let chasePairingAgreementFrames = 5.0

    /// How many frames ahead of now a projected picture start is aimed.
    ///
    /// `setRate(_:time:atHostTime:)` with a host time in the future starts the
    /// timebase immediately at the position the transport is at *now*, so this
    /// is not a delay: it only keeps the named host time from being in the past
    /// by the time the call lands.
    private static let projectedStartLeadFrames = 2.0

    /// How long a freshly loaded reel is given to become ready to play.
    private static let itemReadyTimeout: TimeInterval = 2.0

    /// How often a loading item is checked for being ready.
    private static let itemReadyPollNanoseconds: UInt64 = 5_000_000

    /// How far ahead of the playhead clips are loaded and given their start.
    ///
    /// Longer than the 30 frames between audio syncs, so every clip is seen by
    /// at least one sync with time to spare to load it - a load takes tens to
    /// hundreds of milliseconds - before its start comes.
    private static let audioLookAheadSeconds = 3.0

    /// The least lead, in milliseconds, worth scheduling a clip's start with.
    ///
    /// Closer than this the start would be in the past by the time it reached
    /// the render thread, and the clip is started from the playhead instead.
    private static let minimumAudioStartLeadMilliseconds = 30.0

    /// Frames between audio syncs while rolling.
    private static let audioSyncIntervalFrames = 30

    /// Meter decay coefficient for smooth falloff
    private let meterDecay: Float = 0.9

    /// Whether meter tap is installed
    private var meterTapInstalled = false

    /// Latest levels measured on the render thread, waiting to be published.
    private let meterLevels = MeterLevelStore()

    /// Drains ``meterLevels`` onto the main actor.
    private var meterPublishTimer: Timer?

    /// How often the published meter levels are refreshed.
    ///
    /// 30 per second: smooth to the eye, and an order of magnitude fewer published
    /// changes than one per audio buffer.
    private let meterPublishInterval: TimeInterval = 1.0 / 30.0

    // MARK: - Timeline Reference

    /// The timeline being played back
    var timeline: Timeline {
        didSet {
            updateTimelineProperties()
        }
    }

    /// Convenience: frame rate from timeline config
    var frameRate: TimecodeFrameRate {
        timeline.config.frameRate
    }

    /// Convenience: current time in seconds
    var currentTime: Double {
        Double(currentFrame) / frameRate.fps
    }

    /// Convenience: duration in seconds
    var duration: Double {
        Double(durationFrames) / frameRate.fps
    }

    // MARK: - Private Properties

    /// Secondary video player for preloading next reel
    private(set) var preloadPlayer: AVPlayer?

    /// Asset cache for loaded video files
    private var assetCache: [UUID: AVAsset] = [:]

    /// Audio engine for routed playback
    private let audioEngine = AVAudioEngine()

    /// Audio players for active clips
    private var audioPlayers: [UUID: AudioClipPlayback] = [:]

    /// Base gains and volume envelopes for the currently loaded timeline.
    ///
    /// Rebuilt in ``updateTimelineProperties()`` on every ``timeline``
    /// assignment - see ``AutomationGainTable`` for why a per-frame hook
    /// needs this precomputed rather than reading the timeline directly.
    /// The `.empty` timeline here is a placeholder overwritten by that
    /// rebuild before `init` returns; it exists only so the property has a
    /// value during Swift's stored-property initialization order.
    private var automationGains = AutomationGainTable(timeline: .empty)

    #if DEBUG
    /// Measurement seam for the plan's §3.3 gate: records `(hostTime,
    /// frame, clipId, linear volume)` for every player
    /// ``applyAutomationGainIfNeeded()`` sets. `nil` by default, so a
    /// project with no automation - or a normal run outside a test - pays
    /// nothing for it. A test or a debug session assigns a closure to
    /// capture the trajectory of a fade, step, seek, MTC jump, or
    /// output-mapping change against the intended envelope.
    var automationGainTrace: ((_ hostTime: TimeInterval, _ frame: Int, _ clipId: UUID, _ volume: Float) -> Void)?
    #endif

    /// Time observer for periodic updates
    private var timeObserver: Any?

    /// Display link for frame-accurate updates
    private var displayLink: CVDisplayLink?

    /// Current reel ID being played
    private(set) var currentReelId: UUID?

    /// Where the reel in ``offlineReelName`` was looked for.
    ///
    /// A relink keeps the reel's id and changes only its `sourceURL`, so the id
    /// alone cannot say that the failed reel has since been replaced.
    private var offlineReelSourceURL: URL?

    /// ID of reel being preloaded
    private var preloadingReelId: UUID?

    /// The preload in flight, kept so a project change can cancel it.
    private var preloadTask: Task<Void, Never>?

    /// Which project the engine is playing, counted by ``unloadProject(holdTransport:)``.
    ///
    /// Work that suspends and then writes per-project state - loading a reel or
    /// an audio clip, a seek completing - captures this before it starts and
    /// drops its result if it has moved. Comparing ids is not enough: reopening
    /// the same project gives the same ids, so a result from the project that
    /// was closed would pass for one from the project now open.
    private var projectGeneration = 0

    /// Playback rate (1.0 = normal)
    private var playbackRate: Float = 1.0

    /// Whether we're currently seeking
    private var isSeeking = false

    /// Selected audio output device UID
    private var audioOutputDeviceUID: String?

    /// Selected audio output device ID
    private var audioOutputDeviceID: AudioDeviceID?

    /// Output channel count for selected device
    private var audioOutputChannelCount: Int = 2

    /// Output sample rate for selected device
    private var audioOutputSampleRate: Double = 48000

    /// Cached output format
    private var audioOutputFormat: AVAudioFormat?

    /// Clips currently being loaded, each with the token of the load that owns it.
    ///
    /// A token rather than a flag so a load that was superseded - the clip
    /// invalidated while it ran - can tell, when it finishes, that it is no
    /// longer the one wanted. As a flag, the second load cleared it for the
    /// first as well, and both installed a player: two copies of one clip, the
    /// extra one reachable from nothing and so never paused.
    private var audioLoadTokens: [UUID: UUID] = [:]

    /// Clips that failed to load with timestamp (for retry cooldown)
    private var failedClipCooldowns: [UUID: Date] = [:]

    /// Cooldown duration before retrying a failed clip load (seconds)
    private let failedClipRetryCooldown: TimeInterval = 2.0

    /// Pending seek request (coalesced)
    private var pendingSeekFrame: Int?

    /// Sample rate change listener block (held for cleanup)
    #if DEBUG
    /// Counts missed IO deadlines on the output device. See
    /// ``ProcessorOverloadMonitor`` - this is the measurement the CoreAudio
    /// investigation runs on.
    private let overloadMonitor = ProcessorOverloadMonitor()
    #endif

    private nonisolated(unsafe) var sampleRateListenerBlock: AudioObjectPropertyListenerBlock?

    /// Dispatch queue for sample rate change notifications
    private let sampleRateListenerQueue = DispatchQueue(
        label: "com.projector.samplerate-listener"
    )

    /// Pending reconfiguration, waiting for the device's rate to stop moving.
    private var sampleRateSettleTask: Task<Void, Never>?

    /// Pending release of the output device after a spell with nothing playing.
    private var idleReleaseTask: Task<Void, Never>?

    /// Callback for frame position updates (used by TransportActor)
    var onFrameUpdate: ((Int) async -> Void)?

    // MARK: - Constants

    /// Seconds before reel boundary to start preloading
    private let preloadThreshold: Double = 5.0

    /// Sendable wrapper for AVAssetExportSession used in legacy export.
    private struct ExportSessionBox: @unchecked Sendable {
        let session: AVAssetExportSession
    }

    /// Carries a main-actor completion through AVFoundation's legacy callback.
    ///
    /// This box does not synchronize the closure. Its narrow unchecked
    /// conformance is valid because the AVFoundation callback never invokes or
    /// reads `completion` directly; it transfers the box into a `Task` and the
    /// closure is read and invoked only after entering `MainActor`.
    private final class SeekCompletionBox: @unchecked Sendable {
        let completion: () -> Void
        init(_ completion: @escaping () -> Void) { self.completion = completion }
    }

    /// State container for an actively playing audio clip.
    ///
    /// Keeps sandbox access to a file open for as long as it is needed.
    ///
    /// Audio used to be copied into the app's container before playback, so
    /// access to the user's media only had to last the length of that copy.
    /// Playing straight from the source means the file is read again on every
    /// seek, so access has to live as long as the open file - which is what this
    /// ties it to.
    final class SecurityScopedAccess {
        /// The URL access was granted for, which a bookmark may have relocated.
        let url: URL
        private let didStart: Bool

        /// Resolve a clip's media, preferring its bookmark.
        ///
        /// - Parameter clip: Clip whose source is being opened.
        init(for clip: AudioClip) {
            var resolved = clip.sourceURL
            if let bookmarkData = clip.sourceBookmark {
                var isStale = false
                if let bookmarked = try? URL(
                    resolvingBookmarkData: bookmarkData,
                    options: .withSecurityScope,
                    relativeTo: nil,
                    bookmarkDataIsStale: &isStale
                ) {
                    resolved = bookmarked
                }
            }
            url = resolved
            didStart = resolved.startAccessingSecurityScopedResource()
        }

        /// Initialize with a plain URL (no security-scoped access needed).
        ///
        /// Used for extracted audio files in the app's temporary directory,
        /// which are already inside the sandbox.
        init(localURL: URL) {
            url = localURL
            didStart = false
        }

        deinit {
            if didStart {
                url.stopAccessingSecurityScopedResource()
            }
        }
    }

    /// A start a clip's player has been scheduled with.
    struct PendingAudioStart: Equatable {
        /// Timeline frame the player begins at.
        let frame: Int
        /// When it begins, in `mach_absolute_time` units.
        let hostTime: UInt64
    }

    /// Holds the audio graph and scheduling state for a single clip.
    ///
    /// Every read and mutation occurs through the main-actor-isolated playback
    /// engine. Declaring that confinement directly avoids claiming the mutable
    /// graph state is safe to use from arbitrary concurrent executors.
    @MainActor
    private final class AudioClipPlayback {
        let clipId: UUID
        let player: AVAudioPlayerNode
        let rateConverter: AVAudioMixerNode
        let matrixMixer: AVAudioUnit

        /// Gain stage for the part of the clip's level above unity.
        ///
        /// `AVAudioPlayerNode.volume` stops at 1.0, and a lane level of up to
        /// +12 dB has to come from somewhere: this EQ has no active bands, so
        /// its `globalGain` is a pure gain. See ``applyGain(_:to:)``.
        let levelBoost: AVAudioUnitEQ

        /// The boost last written to ``levelBoost``, so the per-frame path
        /// assigns it only when it changes.
        var appliedBoostDB: Float = 0

        let audioFile: AVAudioFile
        let inputChannelCount: Int

        /// One side of a hard-panned source, if this lane carries only that.
        ///
        /// The file read is the ordinary stereo one; the side is selected in the
        /// matrix mixer, so splitting costs no extra file on disk.
        let isolatedChannel: Int?

        /// Sandbox access to the media, held for as long as the file is open.
        ///
        /// Audio is read straight from the user's video now, so access cannot be
        /// released after opening the way a one-shot extraction could - the file
        /// is read again on every seek.
        let mediaAccess: SecurityScopedAccess?

        var outputMappingId: UUID?
        var outputChannelOffset: Int
        var outputChannelCount: Int
        var scheduledSourceTime: Double?

        /// When this player is set to begin, if that instant has not come yet.
        ///
        /// `AVAudioPlayerNode.play(at:)` reports `isPlaying` the moment it is
        /// called, and until the start instant its `playerTime` is *negative*
        /// - measured, not documented - so nothing about the node says "not
        /// started yet" except this. The drift check reads a negative player
        /// time as a clip that is a long way behind and reschedules it from
        /// the playhead, which throws away the very start it was given.
        var pendingStart: PendingAudioStart?

        /// Whether the player is waiting for a start it was scheduled with.
        ///
        /// Compared against the clock each time rather than cleared by a timer,
        /// so there is nothing to forget to clear.
        var isWaitingToStart: Bool {
            guard let pendingStart else { return false }
            return DispatchTime.now().rawValue < pendingStart.hostTime
        }

        init(
            clipId: UUID,
            player: AVAudioPlayerNode,
            rateConverter: AVAudioMixerNode,
            matrixMixer: AVAudioUnit,
            levelBoost: AVAudioUnitEQ,
            audioFile: AVAudioFile,
            inputChannelCount: Int,
            isolatedChannel: Int?,
            mediaAccess: SecurityScopedAccess?,
            outputMappingId: UUID?,
            outputChannelOffset: Int,
            outputChannelCount: Int
        ) {
            self.clipId = clipId
            self.player = player
            self.rateConverter = rateConverter
            self.matrixMixer = matrixMixer
            self.levelBoost = levelBoost
            self.audioFile = audioFile
            self.inputChannelCount = inputChannelCount
            self.isolatedChannel = isolatedChannel
            self.mediaAccess = mediaAccess
            self.outputMappingId = outputMappingId
            self.outputChannelOffset = outputChannelOffset
            self.outputChannelCount = outputChannelCount
            self.scheduledSourceTime = nil
        }
    }

    // MARK: - Initialization

    /// Creates a new playback engine for the given timeline.
    ///
    /// Initializes the audio engine and configures output settings immediately
    /// for responsive playback when play is first pressed.
    ///
    /// - Parameter timeline: The timeline to play back (default is empty).
    init(timeline: Timeline = .empty) {
        self.timeline = timeline
        self.currentTimecode = timeline.config.startTimecode
        updateTimelineProperties()
        updateAudioOutputDeviceSettings()

        // Nothing touches the hardware here.
        //
        // Holding an interface open around the clock is not free on real
        // hardware. Projector kept an IO proc on the user's interface from
        // launch, through system sleep, and out the other side - so every wake,
        // where the interface re-locks its clock and CoreAudio re-establishes
        // the IO, arrived as an audible click through the monitors of a machine
        // nobody was using. The device is now opened when something needs it and
        // released when nothing has for a while.
        //
        // Building the graph is not the cheap half of that: reading
        // `audioEngine.outputNode` is what instantiates the IO unit, and the
        // call underneath it - `AudioDeviceCreateIOProcID` - is a synchronous
        // round trip to coreaudiod. On a Thunderbolt interface shared with a DAW
        // it has been measured at 324ms, and seen not to return at all. Doing
        // that here put it inside `ContentView.init()`, so the app hung while
        // SwiftUI was still building the window and before the user had asked
        // for any audio whatsoever.
    }

    // MARK: - Public Methods

    /// Loads a video reel and prepares it for playback.
    ///
    /// Creates an AVPlayer for the reel, caches the asset, and sets up time observation.
    /// The previous player (if any) is paused and its observer removed.
    ///
    /// When the load fails the previous player is released as well, before the error
    /// is rethrown. Callers catch the error and seek anyway, and a surviving player
    /// would be seeked to this reel's time and played: the last reel's picture under
    /// the missing one's timecode. See ``offlineReelName``.
    ///
    /// - Parameter reel: The video reel to load.
    /// - Throws: ``PlaybackEngineError.notPlayable`` if the asset cannot be played.
    func loadReel(_ reel: VideoReel) async throws {
        let generation = projectGeneration
        // A missing file is named as such rather than reported as a codec
        // problem, which is what `isPlayable == false` would otherwise read as.
        guard FileManager.default.fileExists(atPath: reel.sourceURL.path) else {
            logOfflineOnce(reel, "Media offline: \(reel.sourceURL.lastPathComponent) not found")
            takeReelOffline(reel, codecName: nil)
            throw PlaybackEngineError.notPlayable
        }

        let asset: AVAsset
        do {
            asset = try await getAsset(for: reel)
            let isPlayable = try await asset.load(.isPlayable)
            guard isPlayable else {
                // Name the codec before giving up, so the UI can say which format is
                // missing rather than showing an unexplained black frame.
                let support = try? await VideoCodecSupport.inspect(asset)
                let codecName = support?.displayName ?? reel.displayName
                // The awaits above let the playhead move on. Only the reel that is
                // still wanted may take the picture offline - a late failure for a
                // reel the user has left must not tear down the one that loaded.
                guard generation == projectGeneration, isReelStillWanted(reel) else { throw PlaybackEngineError.notPlayable }
                logOfflineOnce(reel, "Cannot decode \(codecName) in \(reel.displayName)")
                takeReelOffline(reel, codecName: codecName)
                throw PlaybackEngineError.notPlayable
            }
        } catch PlaybackEngineError.notPlayable {
            throw PlaybackEngineError.notPlayable
        } catch {
            guard generation == projectGeneration, isReelStillWanted(reel) else { throw error }
            logOfflineOnce(reel, "Media offline: \(reel.displayName): \(error.localizedDescription)")
            takeReelOffline(reel, codecName: nil)
            throw error
        }

        // A late success for a reel that is no longer wanted must not replace the
        // player of the one that is. The asset stays cached for when it is.
        guard generation == projectGeneration else {
            // The project was closed while this loaded; nothing of it may be kept.
            return
        }
        guard isReelStillWanted(reel) else {
            assetCache[reel.id] = asset
            return
        }
        // Another load of this reel won the race: replacing its player would
        // discard the seek already issued on it.
        if currentReelId == reel.id, currentPlayer != nil {
            assetCache[reel.id] = asset
            return
        }
        loggedOfflineKeys = loggedOfflineKeys.filter { $0.reelId != reel.id }
        stopGapPlayback()  // A real player takes over from an offline reel's clock.
        unplayableCodecName = nil
        offlineReelName = nil
        offlineReelSourceURL = nil

        // Create player
        let playerItem = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: playerItem)
        player.automaticallyWaitsToMinimizeStalling = false
        player.isMuted = true
        hasPrerolled = false

        // Cache asset
        assetCache[reel.id] = asset

        // Update current player
        removeTimeObserver()
        currentPlayer?.pause()
        currentPlayer = player
        currentReelId = reel.id
        activeReel = reel
        isInGap = false
        hasContent = true

        setupTimeObserver()
    }

    /// Whether `reel` is still the one the transport wants, after an `await`.
    ///
    /// The callers run ``loadReel(_:)`` in unstructured Tasks, so by the time a load
    /// resolves the playhead may be on another reel or in a gap.
    private func isReelStillWanted(_ reel: VideoReel) -> Bool {
        timeline.videoReel(at: currentFrame)?.id == reel.id || activeReel?.id == reel.id
    }

    /// Identifies one offline transition: a reel and the file it pointed at.
    private struct OfflineLogKey: Hashable {
        let reelId: UUID
        let sourceURL: URL
    }

    /// Offline transitions already logged. Play and MTC lock retry the load every
    /// time, and each retry would otherwise log the same failure again.
    private var loggedOfflineKeys: Set<OfflineLogKey> = []

    /// Logs an offline transition once per reel and source URL.
    private func logOfflineOnce(_ reel: VideoReel, _ message: String) {
        let key = OfflineLogKey(reelId: reel.id, sourceURL: reel.sourceURL)
        guard loggedOfflineKeys.insert(key).inserted else { return }
        diagnosticLog(.error, .playback, message)
    }

    /// Whether the picture is an offline reel that nothing is playing: no player,
    /// and the active reel is the one that failed.
    private var isRollingOfflineReel: Bool {
        currentPlayer == nil && offlineReelName != nil
            && currentReelId != nil && activeReel?.id == currentReelId
    }

    /// Keeps the clock running over an offline reel, as it does over a gap, so audio
    /// and the playhead continue while the picture says MEDIA OFFLINE. Under MTC the
    /// external timecode drives position instead.
    private func resumeClockOnOfflineReel() {
        guard isPlaying, !isMTCSynced, isRollingOfflineReel else { return }
        startGapPlayback()
    }

    /// The one failure path for ``loadReel(_:)``: releases the player of whatever
    /// reel was loaded before and records that `reel` is the one that is offline.
    ///
    /// `currentReelId` is set to the failed reel on purpose. The per-frame callers
    /// (``syncToMTC(_:)``, the seek path) reload only when the reel they want is not
    /// `currentReelId`, so leaving it on the old reel would retry the load, and fail
    /// it, on every timecode frame. A relink or replacement clears it again - see
    /// ``retryOfflineReelIfSourceChanged()``.
    ///
    /// - Parameters:
    ///   - reel: The reel that failed to load.
    ///   - codecName: The missing decoder's name, or `nil` when the media is
    ///     missing or unreadable.
    private func takeReelOffline(_ reel: VideoReel, codecName: String?) {
        removeTimeObserver()
        currentPlayer?.pause()
        currentPlayer = nil
        currentReelId = reel.id
        activeReel = reel
        isInGap = false
        hasPrerolled = false
        assetCache.removeValue(forKey: reel.id)
        unplayableCodecName = codecName
        offlineReelName = reel.displayName
        offlineReelSourceURL = reel.sourceURL
    }

    /// Starts playback from the current position.
    ///
    /// If the playhead is on a video reel, that reel is loaded (if needed) and playback begins.
    /// If the playhead is in a gap, a timer advances the frame counter at the timeline's frame rate.
    /// Active audio clips are also started and synchronized.
    func play() {
        // Transport transitions only. Seeks are deliberately not logged: they
        // fire continuously while the playhead is dragged and would flush the
        // ring buffer of everything that led up to the problem.
        diagnosticLog(.info, .playback, "Play from frame \(currentFrame)")
        transportOverride = false  // Clear override when user plays
        resetSeekState()

        // An explicit Play releases a locate/dropout hold just as MTC lock
        // does. Otherwise picture starts below while shouldMediaRoll keeps
        // every audio player paused until external timecode arrives.
        isPictureParked = false
        advancesWhileParked = 0

        if let reel = timeline.videoReel(at: currentFrame) {
            isInGap = false
            activeReel = reel
            isPlaying = true

            if currentPlayer == nil || currentReelId != reel.id {
                Task {
                    do {
                        try await loadReel(reel)
                    } catch {
                        debugPrint("PlaybackEngine.play: Failed to load reel '\(reel.sourceURL.lastPathComponent)': \(error)")
                    }
                    seekWithinReel(reel, timelineFrame: currentFrame, resumeAfterSeek: true) {}
                    resumeClockOnOfflineReel()
                }
            } else {
                currentPlayer?.play()
            }
        } else {
            // No video reel at this frame - advance time in a gap
            // This also handles the "no content" case - timeline still tracks position
            isInGap = true
            activeReel = nil
            isPlaying = true
            currentPlayer?.pause()
            startGapPlayback()
        }

        // Start audio clips (if any)
        startActiveAudioClips()
    }

    /// Pauses playback at the current position.
    ///
    /// Pauses video playback, stops gap timer, and stops all audio clips.
    func pause() {
        diagnosticLog(.info, .playback, "Pause at frame \(currentFrame)")
        currentPlayer?.pause()
        isPlaying = false
        resetSeekState()
        stopGapPlayback()
        stopAllAudioClips()
        invalidateChasePairing()
        parkOnCurrentFrame()
        scheduleIdleDeviceRelease()
    }

    /// Settle the picture onto the frame the position readout names.
    ///
    /// Stopping leaves the two a frame apart. The readout comes from sampling
    /// the player's clock and truncating to a frame; the picture is whatever
    /// the video output last presented, and the two are not quite simultaneous
    /// - measured on a 23.976 reel, a stop at 01:30:20:02 left frame 43683
    /// (01:30:20:03) on screen.
    ///
    /// A frame of disagreement between what the transport says and what is on
    /// the monitor is exactly the thing this app must not do: a spotting
    /// session writes hit points off that number. Seeking to the reported frame
    /// makes them identical by construction, and seeks land exactly - see
    /// ``VideoReel/sourceCMTime(at:)``.
    ///
    /// Only when parked. During playback the two are expected to differ by
    /// roughly the display latency, and correcting that would fight the player.
    private func parkOnCurrentFrame() {
        guard !isPlaying, let reel = activeReel else { return }
        seekWithinReel(reel, timelineFrame: currentFrame, resumeAfterSeek: false) {}
    }

    /// Toggles between play and pause states.
    func togglePlayback() {
        if isPlaying {
            pause()
        } else {
            play()
        }
    }

    /// Stops playback and returns to the start of the timeline.
    ///
    /// Sets `transportOverride` to prevent MTC auto-play until user manually plays
    /// or MTC sync restarts (goes idle then syncs again).
    func stop() {
        transportOverride = true  // User stopped - override MTC auto-play
        pause()
        seekToFrame(0)
    }

    /// Clears the transport override flag.
    ///
    /// Called when MTC goes idle (stop received) so that a new MTC sync session
    /// can trigger auto-play again.
    func clearTransportOverride() {
        transportOverride = false
    }

    // MARK: - Audio Metering

    /// Enables audio metering by installing a tap on the main mixer.
    ///
    /// When enabled, `meterLevelLeft` and `meterLevelRight` are updated
    /// in real-time with RMS audio levels (0.0-1.0).
    func enableMetering() {
        guard !isMeteringEnabled else { return }
        isMeteringEnabled = true
        installMeterTap()
        startMeterPublishing()
    }

    /// Disables audio metering and removes the tap.
    func disableMetering() {
        guard isMeteringEnabled else { return }
        isMeteringEnabled = false
        stopMeterPublishing()
        removeMeterTap()
        meterLevels.reset()
        meterLevelLeft = 0
        meterLevelRight = 0
    }

    /// Publish whatever the render thread last measured, and decay from there.
    ///
    /// Runs only while metering is on, so nothing ticks for a project sitting idle.
    private func startMeterPublishing() {
        stopMeterPublishing()

        let timer = Timer.scheduledTimer(
            withTimeInterval: meterPublishInterval,
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.publishMeterLevels()
            }
        }
        // `.common` so the meters keep moving while a menu is open or the window
        // is being dragged, matching the gap timer above.
        RunLoop.main.add(timer, forMode: .common)
        meterPublishTimer = timer
    }

    private func stopMeterPublishing() {
        meterPublishTimer?.invalidate()
        meterPublishTimer = nil
    }

    /// Move the newest measurement into the published properties.
    ///
    /// Rising levels are taken immediately; falling ones decay, which is what makes
    /// a meter readable rather than flickering. Only changes worth seeing are
    /// published, so a silent passage does not invalidate the view thirty times a
    /// second.
    private func publishMeterLevels() {
        guard isMeteringEnabled else { return }

        let measured = meterLevels.take()
        let meterThreshold: Float = 0.01

        let newLeft = measured.left > meterLevelLeft
            ? measured.left
            : max(0, meterLevelLeft * meterDecay)
        let newRight = measured.right > meterLevelRight
            ? measured.right
            : max(0, meterLevelRight * meterDecay)

        if abs(newLeft - meterLevelLeft) > meterThreshold {
            meterLevelLeft = newLeft
        }
        if abs(newRight - meterLevelRight) > meterThreshold {
            meterLevelRight = newRight
        }
    }

    /// Installs the audio meter tap on the main mixer node.
    private func installMeterTap() {
        guard !meterTapInstalled else { return }

        let mainMixer = audioEngine.mainMixerNode
        let format = mainMixer.outputFormat(forBus: 0)

        // Only install if we have a valid format
        guard format.channelCount > 0, format.sampleRate > 0 else {
            debugPrint("PlaybackEngine: Cannot install meter tap - invalid format")
            return
        }

        // Buffer size: ~20ms at the current sample rate for responsive metering
        let bufferSize = AVAudioFrameCount(format.sampleRate * 0.02)

        // Captures the level store, never `self`.
        //
        // A `[weak self]` load is not real-time safe: reading a weak reference
        // takes the Swift runtime's side-table lock, on the render thread, once
        // per buffer. Capturing the store strongly means the closure touches no
        // reference counting at all - and creates no cycle, because the store
        // holds nothing.
        let levels = meterLevels
        mainMixer.installTap(onBus: 0, bufferSize: bufferSize, format: format) { buffer, _ in
            PlaybackEngine.measure(buffer, into: levels)
        }

        meterTapInstalled = true
        debugPrint("PlaybackEngine: Meter tap installed (\(format.channelCount) channels, \(format.sampleRate)Hz)")
    }

    // A second, Debug-only tap used to live on this same node and bus, measuring
    // which output channels carried signal. It is gone, and must not come back in
    // that form, for two reasons.
    //
    // **A node allows one tap per bus.** It targeted `mainMixerNode` bus 0 - the
    // bus this meter already uses - so the two clobbered each other, and
    // `removeMeterTap()` cleared only this one's flag while the other stayed
    // installed behind a `static` of its own.
    //
    // **It did forbidden work on the render thread.** Per buffer it looped
    // channels x frames (32 x 4096 = 131,072 samples on the aggregate device),
    // then allocated - `String(format:)`, array append - and called `debugPrint`,
    // which is `NSLog`: a lock and file I/O inside a real-time callback. That is
    // the textbook cause of the overload CoreAudio was reporting,
    // `HALS_OverloadMessage: Overload possibly due to client timeout`, and it was
    // compiled into Debug builds only - which is to say into every build used for
    // testing.
    //
    // If per-channel signal reporting is wanted again: reuse `processMeterBuffer`
    // below, which copies out and does its work off the audio thread.

    /// Removes the audio meter tap from the main mixer node.
    private func removeMeterTap() {
        guard meterTapInstalled else { return }

        audioEngine.mainMixerNode.removeTap(onBus: 0)
        meterTapInstalled = false
        debugPrint("PlaybackEngine: Meter tap removed")
    }

    /// Processes an audio buffer to calculate RMS meter levels.
    ///
    /// - Parameter buffer: The audio buffer from the meter tap
    private nonisolated static func measure(_ buffer: AVAudioPCMBuffer, into levels: MeterLevelStore) {
        guard let floatData = buffer.floatChannelData else { return }

        let channelCount = Int(buffer.format.channelCount)
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0, channelCount > 0 else { return }

        // Calculate RMS for left channel (or mono)
        var leftRMS: Float = 0
        let leftChannel = floatData[0]
        for i in 0..<frameLength {
            let sample = leftChannel[i]
            leftRMS += sample * sample
        }
        leftRMS = sqrt(leftRMS / Float(frameLength))

        // Calculate RMS for right channel (if stereo+)
        var rightRMS: Float = 0
        if channelCount >= 2 {
            let rightChannel = floatData[1]
            for i in 0..<frameLength {
                let sample = rightChannel[i]
                rightRMS += sample * sample
            }
            rightRMS = sqrt(rightRMS / Float(frameLength))
        } else {
            rightRMS = leftRMS // Mono: use same level for both
        }

        // Convert to normalized 0-1 scale with soft compression
        // RMS of full-scale sine is ~0.707, so we normalize accordingly
        let normalizedLeft = min(1.0, leftRMS * 1.414)
        let normalizedRight = min(1.0, rightRMS * 1.414)

        // Handed over by writing two floats under a lock, and **not** by starting a
        // task.
        //
        // This runs on the render thread. `Task { @MainActor ... }` allocates and
        // enqueues, roughly fifty times a second while anything plays, and
        // allocation is precisely what a real-time callback may not do - the same
        // mistake, in milder form, as the debug tap that was overloading CoreAudio
        // from this very node. Two float stores under an uncontended lock allocate
        // nothing and cannot block for meaningful time.
        //
        // The main side drains it on a timer, which also makes the decay a function
        // of elapsed time rather than of how many buffers happened to arrive.
        levels.store(left: normalizedLeft, right: normalizedRight)
    }

    /// Sets MTC sync mode.
    ///
    /// When synced, the playback engine follows external MTC position.
    /// Timeline position is updated via `syncToMTC()` calls from MTC timecode observer.
    func setMTCSynced(_ synced: Bool, controlPlayback: Bool = true) {
        let wasSynced = isMTCSynced
        syncTrace("setMTCSynced(\(synced), controlPlayback: \(controlPlayback)) wasSynced=\(wasSynced) currentFrame=\(currentFrame) mtcTarget=\(mtcTargetFrame) rate=\(currentPlayer?.rate ?? -1) item=\(currentPlayer?.currentItem?.status.rawValue ?? -1)")
        isMTCSynced = synced

        if synced {
            // MTC is active. Position is now driven by incoming timecode even
            // when the user has disabled automatic transport control.
            stopGapPlayback()  // Don't run our own timer - MTC drives position
            mtcTargetFrame = currentFrame  // Initialize target to current position

            guard controlPlayback else {
                // preSync: MTC is arriving but lock is not declared yet. This is
                // the only warning we get that play is imminent, so spend it
                // priming the decoder.
                prerollForImminentPlay()
                return
            }

            transportOverride = false
            isPlaying = true

            if hasScheduledChaseLock {
                // `.sync` confirms the preSync schedule. Starting either media
                // path here would replace the shared host-time start with two
                // unrelated immediate starts.
                hasScheduledChaseLock = false
                if isPictureParked {
                    // Lock is the transport saying it is rolling, which
                    // outranks a park here exactly as it does on the unarmed
                    // path below. Late, but not waiting on the unpark dwell.
                    syncTrace("lock confirmed; releasing park")
                    unparkPicture(at: nil, reportedFrame: currentFrame)
                } else {
                    syncTrace("lock confirmed; media already armed")
                }
                return
            }

            // Lock is the transport saying it is rolling, which outranks a park
            // wherever the playhead is. Clearing it only when a loaded reel was
            // under the playhead left a roll from a gap parked for the whole
            // pass: locate ahead of a reel, wait, play, and neither picture nor
            // audio ever started. `releaseParkIfRolling` cannot catch it, since
            // it counts from the locate and the wait is not motion.
            isPictureParked = false
            advancesWhileParked = 0

            // Timecode has not reached the reel it is pre-rolling into, and no
            // start was scheduled for it: picture stays on its first frame and
            // `syncToMTC` starts it when timecode arrives. Playing here would
            // roll the reel while the transport is still seconds before it.
            if isHoldingWithoutScheduledStart {
                syncTrace("lock during an unscheduled pre-roll hold; picture waits for timecode")
                return
            }

            // Start the picture at the current position.
            //
            // This is deliberately not guarded on "did we just become synced".
            // MTC always arrives as freewheeling -> pre-sync -> sync, and the
            // first two call this with `controlPlayback: false`, which sets
            // `isMTCSynced` and returns early. By the time the locked `.sync`
            // arrives the transition has already happened, so a
            // was-not-synced-before check never fired: the audio started (it has
            // no such guard) and the picture never did.
            //
            // It also has to run for `activeReel`, which `handleTimeUpdate`
            // requires before it will advance the timeline at all. `syncToMTC`
            // only assigns it when the reel *changes*, so a reel already loaded
            // from import left it nil and the clock never moved.
            //
            // Written to be idempotent, so repeating it on a later sync event
            // costs nothing.
            if let reel = timeline.videoReel(at: currentFrame) {
                isInGap = false
                activeReel = reel

                if currentPlayer == nil || currentReelId != reel.id {
                    syncTrace("lock: reel not loaded (player=\(currentPlayer == nil ? "nil" : "set")) -> loadReel + start")
                    beginMTCReelLoad(reel)
                } else if currentPlayer?.rate == 0 {
                    // From the pairing when there is one: whatever time has gone
                    // since the lock, `play()` would begin that late, for good.
                    if startPictureProjected(of: reel) {
                        syncTrace("lock: started picture projected from the chase pairing")
                    } else {
                        syncTrace("lock: calling play() at frame \(currentFrame), primed=\(hasPrerolled)")
                        currentPlayer?.play()
                    }
                    hasPrerolled = false
                    #if DEBUG
                    tracePlayStart = Date()
                    #endif
                } else {
                    syncTrace("lock: player already rolling at rate \(currentPlayer?.rate ?? -1)")
                }
            }

            // Start audio clips
            startActiveAudioClips()
        } else {
            if controlPlayback {
                // MTC stopped and automatic pause is enabled.
                isPlaying = false
                stopGapPlayback()
                stopAllAudioClips()
                currentPlayer?.pause()
                hasScheduledChaseLock = false
                cancelPrerollStart()
                invalidateChasePairing()
                settleAtLastMTCPosition(wasSynced: wasSynced)
            } else if isPlaying && (isInGap || isRollingOfflineReel) {
                cancelPrerollStart()
                invalidateChasePairing()
                // Continue manual playback on the internal clock after MTC ends.
                startGapPlayback()
            }
        }
    }

    /// Primes the decoder so the `play()` at lock starts on the first frame.

    ///
    /// `AVPlayer.play()` on a paused item is not instant: the render pipelines
    /// are empty and have to fill before a frame appears. That cost lands
    /// exactly where it is most visible - between the DAW rolling and picture
    /// moving - and it is what remains of the start lag after the receiver's
    /// lock preroll was cut from 8 frames to 2.
    ///
    /// `preroll(atRate:)` exists for this: it fills those pipelines ahead of
    /// time. preSync is the right moment because MTC is already arriving and
    /// lock is a known couple of frames away.
    ///
    /// Guarded rather than called on every preSync event: prerolling is only
    /// valid once the item is ready, is wasted while the player is already
    /// rolling, and a seek discards it - so `hasPrerolled` is cleared wherever
    /// the position changes.
    private func prerollForImminentPlay() {
        guard !hasPrerolled else { syncTrace("preroll skipped: already primed"); return }
        guard let player = currentPlayer else { syncTrace("preroll skipped: no player"); return }
        guard player.rate == 0 else { syncTrace("preroll skipped: already rolling"); return }
        guard player.currentItem?.status == .readyToPlay else {
            syncTrace("preroll skipped: item status \(player.currentItem?.status.rawValue ?? -1)")
            return
        }

        hasPrerolled = true
        let started = Date()
        player.preroll(atRate: 1.0) { done in
            syncTrace("preroll finished=\(done) after \(Int(Date().timeIntervalSince(started) * 1000))ms")
        }
    }

    /// Pauses picture because timecode has gone quiet, keeping everything else.
    ///
    /// Not a stop: `isPlaying` and `isMTCSynced` are untouched, so if timecode
    /// was only interrupted this reverses in one `play()`. Priming while held
    /// makes that resume immediate.
    /// Milliseconds between now and a `mach_absolute_time` value.
    ///
    /// `DispatchTime.rawValue` is in mach units, not nanoseconds - on this
    /// machine one unit is 41.667ns (`mach_timebase_info` numer 125, denom 3).
    /// Dividing the raw difference by a million reports a lead 41x shorter than
    /// it is, which is exactly the mistake that made an 83ms lead read as 2ms
    /// and a 41ms lead read as zero.
    ///
    /// - Parameter hostTime: A `mach_absolute_time` value.
    /// - Returns: Milliseconds until it, negative if already past.
    nonisolated static func millisecondsUntil(hostTime: UInt64) -> Double {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let ticks = Double(hostTime) - Double(DispatchTime.now().rawValue)
        return ticks * Double(timebase.numer) / Double(timebase.denom) / 1_000_000
    }

    /// Schedules playback to begin exactly at a predicted lock.
    ///
    /// This is the chase proper, and it replaces starting playback when `.sync`
    /// arrives. `.sync` means the lock instant has *already passed*, so starting
    /// there is late by construction and no sync policy can fix it - which is
    /// why shortening `lockFrames` from 8 to 2 reduced the late start without
    /// removing it. MIDIKit's own reference receiver schedules playback on
    /// `preSync` and does nothing at `.sync`, for this reason.
    ///
    /// `AVPlayer.setRate(_:time:atHostTime:)` is the documented API for it. Per
    /// AVPlayer.h: "The current item's timebase is adjusted so that its time
    /// will be (or was) itemTime when host time is (or was) hostClockTime...
    /// if hostClockTime is in the future, the timebase will immediately start
    /// running at the requested rate from an earlier time so that it will reach
    /// the requested itemTime at the requested hostClockTime." That is precisely
    /// a chase: picture starts now and *arrives* in sync, instead of starting
    /// late and being dragged into place by corrective seeks.
    ///
    /// Requires `automaticallyWaitsToMinimizeStalling == false`, which the
    /// player is constructed with - AVPlayer.h raises `NSInvalidArgument`
    /// otherwise.
    ///
    /// - Parameter lock: When the transport reaches a timecode, and which.
    func scheduleChaseLock(_ lock: MTCChaseLock) {
        let frame = timeline.config.frame(for: lock.timecode)

        // Each reason is recorded to the diagnostic log (kept in release
        // builds) as well as `syncTrace`: a lock that plays nothing otherwise
        // leaves no trace, and the MTC readout still shows a healthy timecode.
        // `preSync` arrives once per lock attempt, so this is not per-frame.
        let tc = lock.timecode.stringValue()

        // A new lock replaces whatever an earlier one scheduled.
        cancelPrerollStart()

        // Noted before anything below can decline the lock: a reel that is not
        // loaded yet still has to be started *on* this timeline when it is.
        recordChasePairing(frame: frame, hostTime: lock.hostTime)

        let isOutOfRange = frame < 0 || frame >= timeline.config.durationFrames
        if isOutOfRange || timeline.videoReel(at: frame) == nil,
           let upcoming = prerollReel(before: frame) {
            schedulePrerollStart(of: upcoming, lock: lock, lockFrame: frame)
            return
        }

        guard !isOutOfRange, let reel = timeline.videoReel(at: frame) else {
            syncTrace("chase lock not schedulable for \(tc): no reel at frame \(frame)")
            let range = timeline.pictureFrameRange.map {
                "picture runs frames \($0.lowerBound)..<\($0.upperBound)"
            } ?? "timeline has no reels"
            diagnosticLog(.warning, .midi, "Chase lock at \(tc) not played: no reel at frame \(frame) (\(range))")
            return
        }
        // Not a fault: a locate onto a different reel is handled by the reel
        // switch, which starts playback itself.
        guard reel.id == currentReelId else {
            syncTrace("chase lock not schedulable for \(tc): reel is not the current reel")
            diagnosticLog(.info, .midi, "Chase lock at \(tc) deferred: reel \(reel.displayName) is not the current reel")
            return
        }
        guard let itemTime = reel.sourceCMTime(at: frame) else {
            syncTrace("chase lock not schedulable for \(tc): no source time")
            diagnosticLog(.warning, .midi, "Chase lock at \(tc) not played: frame \(frame) has no source time in reel \(reel.displayName)")
            return
        }
        guard let player = currentPlayer else {
            syncTrace("chase lock not schedulable for \(tc): no player")
            diagnosticLog(.warning, .midi, "Chase lock at \(tc) not played: no player for reel \(reel.displayName)")
            return
        }
        guard player.currentItem?.status == .readyToPlay else {
            syncTrace("chase lock not schedulable for \(tc): player item not ready")
            diagnosticLog(.warning, .midi, "Chase lock at \(tc) not played: player item for reel \(reel.displayName) is not ready")
            return
        }

        // The receiver's lock time is `DispatchTime.rawValue`, and
        // `CMClockMakeHostTimeFromSystemUnits` is documented as converting
        // "from the units of mach_absolute_time". Same clock, so this is the
        // whole conversion.
        let hostTime = CMClockMakeHostTimeFromSystemUnits(lock.hostTime)

        let leadMs = Self.millisecondsUntil(hostTime: lock.hostTime)
        syncTrace("CHASE LOCK: \(lock.timecode.stringValue()) (frame \(frame)) lead \(String(format: "%.1f", leadMs))ms")

        isPictureParked = false
        advancesWhileParked = 0
        isPlaying = true
        activeReel = reel
        isInGap = false
        currentFrame = frame
        mtcTargetFrame = frame
        updateCurrentTimecode()

        player.setRate(1.0, time: itemTime, atHostTime: hostTime)
        hasPrerolled = false

        hasScheduledChaseLock = true

        startActiveAudioClips(atHostTime: lock.hostTime)
    }

    // MARK: - Pre-roll Into a Reel

    /// The loaded reel that timecode at `frame` is pre-rolling into, if any.
    ///
    /// Only the reel already in the player qualifies. That is the case this
    /// exists for - parked on a reel's first frame, the DAW backs up by its
    /// pre-roll before rolling - and it is the only reel whose first frame is
    /// on screen to hold. Any other reel loads through the reel switch as
    /// before.
    ///
    /// - Parameter frame: Unclamped timeline frame of the incoming timecode.
    /// - Returns: The current reel, when `frame` is in no reel and that reel
    ///   starts no more than ``maxPrerollSeconds`` after it.
    private func prerollReel(before frame: Int) -> VideoReel? {
        guard frame < timeline.config.durationFrames,
              timeline.videoReel(at: frame) == nil,
              let reelId = currentReelId,
              currentPlayer != nil,
              let reel = timeline.sortedVideoReels.first(where: { $0.timelineStartFrame > frame }),
              reel.id == reelId else { return nil }
        let maxFrames = Int(Self.maxPrerollSeconds * timeline.config.frameRate.fps)
        guard reel.timelineStartFrame - frame <= maxFrames else { return nil }

        // A clip sounding in the pre-roll is not a still frame's business: the
        // hold stops every player and nothing syncs audio until timecode reaches
        // the reel, so the clip would be silent through the span it covers.
        // Treated as a gap instead, which keeps audio running.
        let span = max(frame, 0)..<reel.timelineStartFrame
        let hasAudioInSpan = timeline.audioLanes.contains { lane in
            lane.clips.contains { $0.timelineStartFrame < span.upperBound && $0.timelineEndFrame > span.lowerBound }
        }
        guard !hasAudioInSpan else { return nil }
        return reel
    }

    /// Holds `reel` on its first frame and schedules it to start exactly when
    /// the transport reaches it.
    ///
    /// The lock gives the host time of `lockFrame`; the reel's start is that
    /// plus the pre-roll's length at the timeline rate. Picture and audio are
    /// both started against that one host time, as a normal chase lock does.
    ///
    /// - Parameters:
    ///   - reel: The reel being pre-rolled into (from ``prerollReel(before:)``).
    ///   - lock: The predicted lock.
    ///   - lockFrame: Unclamped timeline frame of the lock.
    private func schedulePrerollStart(of reel: VideoReel, lock: MTCChaseLock, lockFrame: Int) {
        let tc = lock.timecode.stringValue()
        guard let player = currentPlayer,
              player.currentItem?.status == .readyToPlay,
              let itemTime = reel.sourceCMTime(at: reel.timelineStartFrame) else {
            diagnosticLog(.warning, .midi, "Chase lock at \(tc) not played: reel \(reel.displayName) is not ready to pre-roll into")
            return
        }

        let prerollFrames = reel.timelineStartFrame - lockFrame
        let prerollSeconds = Double(prerollFrames) / timeline.config.frameRate.fps
        let startHostTime = lock.hostTime + Self.machTicks(seconds: prerollSeconds)
        syncTrace("CHASE LOCK: \(tc) (frame \(lockFrame)) pre-rolls \(prerollFrames) frames into \(reel.displayName)")
        diagnosticLog(.info, .midi, "Chase lock at \(tc) pre-rolls \(prerollFrames) frames into reel \(reel.displayName)")

        isPictureParked = false
        advancesWhileParked = 0
        isPlaying = true
        isInGap = false
        activeReel = reel
        currentFrame = reel.timelineStartFrame
        mtcTargetFrame = reel.timelineStartFrame
        updateCurrentTimecode()
        prerollHold = PrerollHold(reelId: reel.id, startFrame: reel.timelineStartFrame, lockFrame: lockFrame)
        hasScheduledChaseLock = true

        // On the first frame and still, until the start below.
        player.pause()
        player.seek(to: itemTime, toleranceBefore: .zero, toleranceAfter: .zero)
        hasPrerolled = false

        let token = UUID()
        prerollStartToken = token
        let secondsUntilStart = Self.millisecondsUntil(hostTime: startHostTime) / 1000
        let delay = max(0, secondsUntilStart - Self.prerollStartLeadSeconds)
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            self?.startPrerolledReel(token: token, reelId: reel.id, itemTime: itemTime, hostTime: startHostTime)
        }
    }

    /// Issues the scheduled start of a pre-rolled reel, unless something has
    /// stopped or moved the transport since it was scheduled.
    private func startPrerolledReel(token: UUID, reelId: UUID, itemTime: CMTime, hostTime: UInt64) {
        guard prerollStartToken == token else { return }
        prerollStartToken = nil
        guard isPlaying, !isPictureParked, currentReelId == reelId, let player = currentPlayer else {
            syncTrace("pre-roll start dropped: transport no longer rolling into the reel")
            return
        }
        syncTrace("pre-roll start: \(String(format: "%.1f", Self.millisecondsUntil(hostTime: hostTime)))ms ahead")
        player.setRate(1.0, time: itemTime, atHostTime: CMClockMakeHostTimeFromSystemUnits(hostTime))
        prerollHold?.hasIssuedStart = true
        startActiveAudioClips(atHostTime: hostTime)
    }

    /// Whether picture is held on a reel's first frame with nothing set to start it.
    private var isHoldingWithoutScheduledStart: Bool {
        guard let prerollHold else { return false }
        return prerollStartToken == nil && !prerollHold.hasIssuedStart
    }

    /// Forgets a pre-roll hold and any start it scheduled.
    private func cancelPrerollStart() {
        prerollHold = nil
        prerollStartToken = nil
    }

    /// `mach_absolute_time` units in `seconds`.
    ///
    /// The inverse of the conversion in ``millisecondsUntil(hostTime:)``: mach
    /// units are not nanoseconds on Apple silicon.
    nonisolated static func machTicks(seconds: Double) -> UInt64 {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let nanoseconds = max(0, seconds) * 1_000_000_000
        return UInt64(nanoseconds * Double(timebase.denom) / Double(timebase.numer))
    }

    /// Holds picture where timecode left it, on the receiver reporting a dropout.
    ///
    /// Called when the MTC receiver leaves `.sync` for `.freewheeling`, which
    /// MIDIKit declares 50ms after the last quarter-frame on its own queue -
    /// the one measurement of "timecode stopped" that a busy main thread
    /// cannot fake. The receiver then spends `dropOutFrames` freewheeling
    /// before declaring idle, and without this hold picture rolls through all
    /// of it and the settle snaps it back.
    ///
    /// Reversible: if quarter-frames resume, ``releaseParkIfRolling`` lets
    /// picture go again once timecode has proved the transport is moving.
    ///
    /// A park already in place is left where it is. A locate parks first - it
    /// arrives with the stop, this transition ~130ms later - and the flushed
    /// quarter-frames in between move `mtcTargetFrame` a few frames past the
    /// locate. Re-parking there would settle picture on the flush instead of
    /// the locate, the three-frame hop after every stop.
    func holdForTimecodeDropout() {
        guard isMTCSynced, !hasScheduledChaseLock, !isPictureParked else { return }
        parkPicture(at: mtcTargetFrame, reason: "freewheeling")
    }

    /// Stops picture and holds it at `frame`, without tearing the transport down.
    ///
    /// ## Why picture parks instead of coasting
    ///
    /// Three separate mechanisms used to move picture on a single stop: the
    /// locate seeked it back, the player then rolled on from there because a
    /// seek does not stop a playing item, and the settle dragged it back again
    /// 300ms later. Traced against a DAW, one stop moved picture to 19052,
    /// replayed forward to 19055, and snapped back - the stutter, and the
    /// reason the settle sometimes landed on a different frame from the one the
    /// transport had located to.
    ///
    /// Parking makes position a single decision. Picture moves when the
    /// transport is demonstrably rolling and at no other time, so a locate
    /// leaves it exactly where the locate said.
    ///
    /// The park is cheap and reversible - the item stays loaded, positioned and
    /// primed - which is what lets it be this eager without costing anything
    /// when timecode merely hiccups.
    ///
    /// - Parameters:
    ///   - frame: Where picture is being held.
    ///   - reason: For the trace only.
    private func parkPicture(at frame: Int, reason: String) {
        // The frame observer checks silence once per displayed frame. A hold is
        // an edge, not a heartbeat: re-entering it would continuously reset the
        // dwell clock and make a recovered MTC feed wait longer than intended.
        if isPictureParked, parkedAtFrame == frame {
            return
        }
        if !isPictureParked { pairingBeforePark = chasePairing }
        invalidateChasePairing()
        isPictureParked = true
        parkedAtFrame = frame
        parkedAt = Date()
        cancelPrerollStart()
        advancesWhileParked = 0
        rollEvidence = nil

        if let player = currentPlayer, player.rate != 0 {
            syncTrace("PARK at \(frame) (\(reason))")
            player.pause()
        }
        pauseAllAudioClips()
        prerollForImminentPlay()
    }

    /// Releases a park once timecode has proved the transport is rolling.
    ///
    /// Requires ``advancesToUnpark`` consecutive updates that advance from the
    /// parked frame at roughly real time. One update is not evidence: a receiver
    /// draining its pre-stop position produces exactly one, and acting on it is
    /// what restarted picture behind a stop.
    ///
    /// A transport that located here and rolls somewhere else is believed too,
    /// once the locate has lost its authority and timecode has kept real time
    /// for a whole dwell of its own.
    ///
    /// - Parameter frame: The frame the newest timecode reports.
    private func releaseParkIfRolling(reportedFrame frame: Int) {
        guard isPictureParked else { return }

        let elapsed = Date().timeIntervalSince(parkedAt)
        let runLength = noteRollEvidence(frame: frame)

        // Let the drain finish before believing anything it says.
        guard elapsed >= Self.parkDwellBeforeUnpark else { return }

        let advanced = Double(frame - parkedAtFrame)

        // Rolling means moving forward, by about as much as the clock did.
        let isRolling = Self.isRollingAfterHold(
            from: parkedAtFrame,
            to: frame,
            elapsed: elapsed,
            framesPerSecond: timeline.config.frameRate.fps
        )

        let isRollingElsewhere = elapsed >= Self.locateAuthorityWindow
            && runLength >= Self.parkDwellBeforeUnpark

        guard isRolling || isRollingElsewhere else {
            advancesWhileParked = 0
            return
        }

        advancesWhileParked += 1
        guard advancesWhileParked >= Self.advancesToUnpark else { return }

        syncTrace("UNPARK: timecode advancing (\(Int(advanced)) frames in \(Int(elapsed * 1000))ms)")
        unparkPicture(at: rollEvidence?.best, reportedFrame: frame)
    }

    /// Adds a reading to the run of real-time ones, or starts a new run with it.
    ///
    /// - Parameter frame: The frame the newest timecode reports.
    /// - Returns: How long the run has lasted, in seconds.
    private func noteRollEvidence(frame: Int) -> TimeInterval {
        let reading = ClockPairing(frame: frame, hostTime: DispatchTime.now().rawValue)
        guard var evidence = rollEvidence, frame >= evidence.latestFrame,
              abs(projectedFrame(from: evidence.first, at: reading.hostTime) - Double(frame))
                <= Self.rollEvidenceToleranceFrames else {
            rollEvidence = RollEvidence(first: reading, best: reading, latestFrame: frame)
            return 0
        }
        if Double(frame) > projectedFrame(from: evidence.best, at: reading.hostTime) {
            evidence.best = reading
        }
        evidence.latestFrame = frame
        rollEvidence = evidence
        return Self.seconds(from: evidence.first.hostTime, to: reading.hostTime)
    }

    /// Clears a park and resumes picture if the transport is rolling.
    ///
    /// Picture stood still while the transport did not, so a plain `play()`
    /// would run as many frames behind as the park was long, for the rest of
    /// the pass: too little for drift correction to act on, enough to see.
    ///
    /// Only a loaded reel the transport is inside is started. Anywhere else, the
    /// caller goes on to load the right reel, or to treat the position as a gap.
    ///
    /// - Parameters:
    ///   - pairing: Where the transport is, when that is known.
    ///   - frame: The frame the newest timecode reports.
    private func unparkPicture(at pairing: ClockPairing?, reportedFrame frame: Int) {
        guard isPictureParked else { return }
        isPictureParked = false
        advancesWhileParked = 0
        rollEvidence = nil
        let before = pairingBeforePark
        pairingBeforePark = nil

        guard isPlaying else { return }
        if var pairing {
            if let before,
               abs(projectedFrame(from: before, at: pairing.hostTime) - Double(pairing.frame)) <= Self.unmovedTransportFrames {
                pairing = before
            }
            chasePairing = pairing
        }
        guard let reel = timeline.videoReel(at: frame), reel.id == currentReelId else {
            // Not from here: the playhead is still where picture was parked.
            lastAudioSyncFrame = -1
            return
        }
        if startPictureProjected(of: reel) {
            syncAudioClips()
            return
        }
        if let player = currentPlayer, player.rate == 0 {
            player.play()
            hasPrerolled = false
        }
        syncAudioClips()
    }

    /// Puts picture on the last frame MTC actually reported, once it has stopped.
    ///
    /// Freewheeling lets picture run past the DAW's stop point - up to
    /// `dropOutFrames`, 417ms at 24fps - so without this the reel sits ten
    /// frames beyond the hit the operator stopped on, while the timeline readout
    /// (driven by `syncToMTC`, not by the player) correctly shows the stop
    /// point. One seek settles the two onto each other.
    ///
    /// Deliberately one move at the end rather than continuous correction during
    /// the freewheel, which is what produced the replaying stutter.
    ///
    /// - Parameter wasSynced: Whether MTC was driving before this call. Combine
    ///   delivers `.idle` the moment the app subscribes, and without this a
    ///   freshly-opened project would be seeked to frame zero before any DAW had
    ///   said anything.
    private func settleAtLastMTCPosition(wasSynced: Bool) {
        // A park that was never released is the resting position. Timecode
        // that arrived after the park but never proved the transport rolling
        // - the two or three frames a DAW flushes after a locate - moved
        // `mtcTargetFrame` past the locate without ever moving picture, and
        // settling on it hopped picture three frames after every stop. The
        // park rule already decided that burst was not motion; the settle
        // has to agree with it.
        let restingFrame = isPictureParked ? parkedAtFrame : mtcTargetFrame
        isPictureParked = false
        guard wasSynced, hasReceivedMTC, let reel = activeReel else {
            syncTrace("settle skipped: wasSynced=\(wasSynced) hasReceivedMTC=\(hasReceivedMTC) reel=\(activeReel == nil ? "nil" : "set")")
            return
        }
        syncTrace("SETTLE to \(restingFrame) (mtc \(mtcTargetFrame))")
        hasReceivedMTC = false

        mtcTargetFrame = restingFrame
        currentFrame = restingFrame
        updateCurrentTimecode()
        seekWithinReel(reel, timelineFrame: restingFrame, resumeAfterSeek: false) {}
    }

    private func resetSeekState() {
        isSeeking = false
        pendingSeekFrame = nil
    }

    /// Seeks to a specific timeline frame.
    ///
    /// The frame is clamped to valid range. If playing, playback resumes after the seek completes.
    /// Rapid seek requests are coalesced to avoid overwhelming the player.
    ///
    /// - Parameter frame: Target frame number (0-based).
    func seekToFrame(_ frame: Int) {
        // Use timeline.config.durationFrames directly (not cached durationFrames)
        // so we always have the current duration, even after timeline extension
        let clampedFrame = max(0, min(frame, timeline.config.durationFrames - 1))
        cancelPrerollStart()
        invalidateChasePairing()
        currentFrame = clampedFrame
        updateCurrentTimecode()

        // Notify TransportActor of frame update
        if let onFrameUpdate = onFrameUpdate {
            Task { await onFrameUpdate(currentFrame) }
        }

        pendingSeekFrame = clampedFrame
        performPendingSeekIfNeeded()
    }

    /// Seeks to a specific timecode.
    ///
    /// Converts the timecode to a frame number using the timeline configuration.
    ///
    /// - Parameter timecode: Target timecode.
    func seekToTimecode(_ timecode: Timecode) {
        let frame = timeline.config.frame(for: timecode)
        noteLocate(toFrame: frame)
        seekToFrame(frame)
    }

    /// Records that the transport explicitly located somewhere.
    ///
    /// ## Why a locate has to outrank timecode
    ///
    /// Stopping sends two things down two independent channels, and they
    /// disagree. Traced against a DAW, one stop produced three positions in
    /// 18ms: an MMC Locate to the play-start, then the MTC receiver freewheeling
    /// out the *pre-stop* position 29 frames later, then timecode from the
    /// located position. Picture was yanked back, forward, and back again - the
    /// jitter on every stop.
    ///
    /// A locate is an instruction; the timecode arriving just after it is the
    /// receiver draining. So the locate wins until timecode agrees with it,
    /// which is self-clearing: normal tracking resumes the moment MTC lands
    /// within ``locateAgreementFrames``, or after
    /// ``locateAuthorityWindow`` if it never does.
    ///
    /// `mtcTargetFrame` moves too, so the settle at idle lands on the frame the
    /// transport located to. Without that it settled on the last *MTC* frame -
    /// three frames adrift of the DAW, on every stop.
    ///
    /// - Parameter frame: The timeline frame the transport located to.
    private func noteLocate(toFrame frame: Int) {
        pendingLocateFrame = frame
        pendingLocateAt = Date()
        mtcTargetFrame = frame

        // Park, so picture stops where the locate put it. A seek does not stop
        // a rolling item, so without this the locate is only where picture
        // *passes through* on its way onward - which is what replayed a second
        // of the reel on every stop.
        //
        // If the transport located and kept rolling, timecode says so within a
        // couple of updates and the park releases. Preferring to stop and be
        // corrected is the right way round: a needless pause of 80ms is
        // invisible, and a needless replay is the bug being fixed.
        parkPicture(at: frame, reason: "locate")
    }

    // MARK: - Following the MIDI Receiver

    /// What to do with a timecode reading the receiver has published.
    enum MTCReadingAction: Equatable {
        /// Track it: it is running timecode this timeline can follow.
        case follow
        /// Leave position and picture where they are.
        case hold
    }

    /// Decides what a published timecode reading does to the transport.
    ///
    /// Only running timecode moves the playhead, and only while the receiver
    /// is chasing. Everything else is held:
    ///
    /// - A reading at a rate this timeline cannot follow - drop-frame against
    ///   non-drop, say. It used to be read as a locate. The receiver reports
    ///   that state as "not synced", so every reading, every 50ms, seeked the
    ///   playhead to wherever the foreign frame count landed - the readout
    ///   running off the end of the timeline and the picture frozen.
    /// - A reading while the receiver is not chasing. A Full Frame is a locate
    ///   and arrives as one: ``MIDISyncActor`` raises it as an MMC `.locate`,
    ///   which ``execute(_:)`` seeks to. Inferring "this is a locate" from
    ///   "not synced" instead made every running reading that raced ahead of
    ///   the state change a seek.
    ///
    /// Decided from the reading's own frame rate, not from the receiver's
    /// state: the two arrive down unordered paths, so a mismatched stream's
    /// first readings can be published before the state that names the
    /// mismatch.
    ///
    /// - Parameters:
    ///   - readingRate: Frame rate of the published timecode.
    ///   - projectRate: Frame rate of this timeline.
    ///   - isMTCSynced: Whether the engine is following the receiver.
    /// - Returns: Whether to track the reading or hold.
    nonisolated static func action(
        forReadingAt readingRate: TimecodeFrameRate,
        projectRate: TimecodeFrameRate,
        isMTCSynced: Bool
    ) -> MTCReadingAction {
        guard readingRate.isCompatible(with: projectRate) else { return .hold }
        return isMTCSynced ? .follow : .hold
    }

    /// Applies a timecode reading published by the MIDI receiver.
    ///
    /// The one place the reading is acted on; see
    /// ``action(forReadingAt:projectRate:isMTCSynced:)``.
    ///
    /// - Parameter timecode: The latest timecode the receiver published.
    func receiveMTCReading(_ timecode: Timecode) {
        switch Self.action(
            forReadingAt: timecode.frameRate,
            projectRate: timeline.config.frameRate,
            isMTCSynced: isMTCSynced
        ) {
        case .follow:
            syncToMTC(timecode)
        case .hold:
            syncTrace("MTC reading \(timecode.stringValue()) held")
        }
    }

    /// Applies a change of the receiver's sync state.
    ///
    /// - Parameters:
    ///   - state: The state the receiver has entered.
    ///   - previous: The state it left.
    func receiveMTCState(_ state: MTCSyncState, after previous: MTCSyncState) {
        switch state {
        case .sync:
            // Always. Following the DAW is what the app is for - this was a
            // toggle, and a slave that ignores its master is not a mode worth
            // offering.
            setMTCSynced(true, controlPlayback: true)
        case .freewheeling where previous == .sync:
            // Quarter-frames stopped while locked: the DAW has stopped or is
            // about to say where it went. Hold picture where timecode left it
            // rather than rolling out the dropout.
            setMTCSynced(true, controlPlayback: false)
            holdForTimecodeDropout()
        case .preSync, .freewheeling:
            // Track incoming timecode while acquiring/freewheeling, but do not
            // generate an additional transport transition.
            setMTCSynced(true, controlPlayback: false)
        case .idle, .incompatibleFrameRate:
            setMTCSynced(false, controlPlayback: true)
        }
    }

    /// Carries out a transport command the DAW sent over MMC.
    ///
    /// - Parameter command: The decoded command.
    func execute(_ command: MMCCommand) {
        switch command {
        case .stop:
            // Where it stopped, not the timeline head: a DAW's Stop leaves its
            // own playhead in place, and `stop()` is the user's own Stop that
            // also rewinds and suppresses MTC auto-play.
            pause()
        case .play, .deferredPlay:
            play()
        case .pause:
            pause()
        case .locate(let timecode):
            seekToTimecode(timecode)
        case .fastForward, .rewind:
            break
        }
    }

    /// Syncs to an MTC timecode received from external sync.
    ///
    /// MINIMAL approach: Just update timeline position for display purposes.
    /// Let video play naturally - only seek for MAJOR drift (transport jump, reel change).
    /// This prevents the constant seeking that causes stuttering.
    ///
    /// - Parameter timecode: MTC timecode from external source.
    func syncToMTC(_ timecode: Timecode) {
        lastMTCArrival = Date()
        hasReceivedMTC = true

        let mtcFrame = timeline.config.frame(for: timecode)

        // A reading the chase pairing does not predict means the transport has
        // moved some other way than rolling - located, or drifted off our clock
        // - and every start reckoned from the pairing would be wrong.
        if let pairing = chasePairing {
            let predicted = projectedFrame(from: pairing, at: DispatchTime.now().rawValue)
            if abs(predicted - Double(mtcFrame)) > Self.chasePairingAgreementFrames {
                syncTrace("chase pairing dropped: predicts \(predicted), reading \(mtcFrame)")
                let hadWaitingStarts = audioPlayers.values.contains { $0.pendingStart != nil }
                invalidateChasePairing()
                if hadWaitingStarts { requestAudioSync() }
            }
        }

        // Timecode outside the timeline is not on any reel.
        //
        // This used to be clamped onto the nearest edge and then looked up like
        // any other frame. The first reel always starts at frame 0, so timecode
        // *before* the timeline landed on it: the overlay named the reel, the
        // gap flag stayed clear, and because the jump test below needs a
        // previous target above zero, nothing seeked - the player kept whatever
        // frame it had while the readout correctly said there was no picture.
        //
        // So only the number is clamped (the playhead and readout still need a
        // position to show); whether a reel is under it is decided from the
        // unclamped frame, and out of range means a gap.
        let isOutOfRange = mtcFrame < 0 || mtcFrame >= timeline.config.durationFrames
        let targetFrame = max(0, min(mtcFrame, timeline.config.durationFrames - 1))

        // Pre-rolling into a reel whose start is already scheduled.
        //
        // Checked ahead of the locate guard: the DAW located to the pre-roll
        // point, but the clamp above reads every pre-roll frame before the
        // timeline as frame 0, which that guard would take for a drain and drop.
        // The real (unclamped) frame is the one that says the transport is
        // rolling towards the reel.
        // A hold with no scheduled start is waiting for timecode to arrive, not
        // for a host time: when it does, the reel has to be started like one
        // coming out of a gap.
        let wasHoldingUnscheduled = isHoldingWithoutScheduledStart

        if let hold = prerollHold, prerollStartToken != nil {
            if mtcFrame < hold.startFrame,
               mtcFrame >= hold.lockFrame - Self.mtcBackwardLocateFrames {
                lastMTCArrival = Date()
                mtcTargetFrame = hold.startFrame
                return
            }
            // Reached the reel, or located somewhere else entirely. Either way
            // timecode decides from here; the locate it rolled out of is spent.
            prerollHold = nil
            if mtcFrame >= hold.startFrame {
                pendingLocateFrame = nil
            } else {
                cancelPrerollStart()
            }
        }

        // A locate outstanding? Then timecode that disagrees with it is the
        // receiver draining its pre-stop position, not the transport's opinion.
        //
        // The test cannot be "does one message agree", which is what it was
        // first written as. A DAW sends a Full Frame *at* the locate and then
        // keeps draining the old position behind it, so the very first message
        // agrees, the guard drops, and the drain that follows arrives
        // unguarded - traced as 13:20 (agreeing), then 16:02, then 16:22, whose
        // 19-frame step read as a fresh locate and seeked picture forward three
        // seconds with playback resumed.
        //
        // So the guard holds for the whole window, and what it admits is
        // anything the transport could actually be doing from the locate:
        // sitting on it, or playing forward from it. The drain is neither -
        // it is wherever picture happened to be when the locate was issued.
        if let locate = pendingLocateFrame {
            if Date().timeIntervalSince(pendingLocateAt) > Self.locateAuthorityWindow {
                pendingLocateFrame = nil
            } else {
                let elapsed = Date().timeIntervalSince(pendingLocateAt)
                guard Self.acceptsMTCFrame(
                    targetFrame,
                    afterLocate: locate,
                    elapsed: elapsed,
                    framesPerSecond: timeline.config.frameRate.fps
                ) else {
                    syncTrace("ignoring drain \(targetFrame) after locate \(locate)")
                    return
                }
            }
        }

        // Tell a locate apart from the timeline simply running.
        //
        // Running MTC advances a frame or two per update and never goes
        // backwards, so distance alone is a workable signal - but it has to be
        // measured in both directions. The forward threshold was the only test,
        // written as `abs(...) > 10`, which quietly gave a scrub *backwards* the
        // same 10-frame dead zone as one forwards. Rolling the DAW back a few
        // frames to re-check a hit therefore moved the readout and left the
        // picture where it was.
        //
        // Backwards gets a much smaller allowance because it has no legitimate
        // cause during playback; the couple of frames it does get absorb the
        // rounding when an incoming rate is converted into the project's.
        let previousMtcTarget = mtcTargetFrame
        let mtcJump = targetFrame - previousMtcTarget
        let isDiscontinuousJump = previousMtcTarget > 0 && (
            mtcJump > Self.mtcForwardLocateFrames ||
            mtcJump < -Self.mtcBackwardLocateFrames
        )

        releaseParkIfRolling(reportedFrame: targetFrame)

        // Update MTC target (used by time observer for drift detection)
        mtcTargetFrame = targetFrame

        // The transport moved, so starts reckoned before the move are wrong.
        // A pairing still held agrees with this reading, and so do its starts.
        if isDiscontinuousJump, chasePairing == nil {
            cancelWaitingAudioStarts()
        }

        // Handle gap transitions
        let targetReel = isOutOfRange ? nil : timeline.videoReel(at: targetFrame)
        if targetReel == nil, let upcoming = prerollReel(before: mtcFrame) {
            // Pre-roll ahead of the loaded reel: hold its first frame rather than
            // going black. The chase lock schedules the start; until it does,
            // picture stays still.
            if prerollHold?.reelId != upcoming.id {
                currentPlayer?.pause()
                stopAllAudioClips()
            }
            prerollHold = PrerollHold(
                reelId: upcoming.id,
                startFrame: upcoming.timelineStartFrame,
                lockFrame: prerollHold?.lockFrame ?? mtcFrame,
                hasIssuedStart: prerollHold?.reelId == upcoming.id && prerollHold?.hasIssuedStart == true
            )
            isInGap = false
            activeReel = nil
            currentFrame = upcoming.timelineStartFrame
            mtcTargetFrame = upcoming.timelineStartFrame
            updateCurrentTimecode()
            if let onFrameUpdate = onFrameUpdate {
                Task { await onFrameUpdate(currentFrame) }
            }
            return
        }
        // Past this point timecode is not holding on a reel's first frame.
        prerollHold = nil

        if targetReel == nil {
            // MTC is in a gap (or outside the timeline altogether)
            let isEnteringGap = !isInGap
            if isEnteringGap {
                isInGap = true
                activeReel = nil
                currentPlayer?.pause()
            }
            currentFrame = targetFrame
            updateCurrentTimecode()

            // Notify TransportActor of frame update
            if let onFrameUpdate = onFrameUpdate {
                Task { await onFrameUpdate(currentFrame) }
            }

            // Audio carries on through a gap. Entering one used to stop every
            // player, and only a jump synced them again, so a clip that ran past
            // the end of picture went silent with it and one that began inside
            // the gap never started. The sync keeps what still covers the
            // playhead, drops the rest and starts what has come due.
            //
            // Nothing else drives audio here: `handleTimeUpdate` needs a reel.
            let framesSinceLastAudioSync = abs(currentFrame - lastAudioSyncFrame)
            if isEnteringGap || isDiscontinuousJump || framesSinceLastAudioSync >= Self.audioSyncIntervalFrames
                || lastAudioSyncFrame < 0 {
                syncAudioClips()
                lastAudioSyncFrame = currentFrame
            }
            return
        }

        // Check for reel transitions - this REQUIRES a seek
        if let reel = targetReel, reel.id != currentReelId {
            isInGap = false
            activeReel = reel
            currentFrame = targetFrame
            updateCurrentTimecode()

            // Notify TransportActor of frame update
            if let onFrameUpdate = onFrameUpdate {
                Task { await onFrameUpdate(currentFrame) }
            }

            beginMTCReelLoad(reel)
            return
        }

        // Same reel - only seek if MTC jumped discontinuously (user clicked timeline)
        //
        // `activeReel` is refreshed here as well as on a reel change: timecode
        // arrives while the receiver is still freewheeling, before the locked
        // sync that would otherwise set it, and `handleTimeUpdate` will not
        // advance the timeline without it.
        //
        // Coming out of a gap onto the reel the player already holds needs a
        // seek too. The player was paused where it stood when the gap began,
        // and nothing moved it since, so without this the reel resumes from a
        // stale frame - the jump test cannot see it, because the gap's clamped
        // target may sit right beside the new one.
        let isLeavingGap = isInGap || wasHoldingUnscheduled
        isInGap = false
        activeReel = targetReel
        currentFrame = targetFrame
        updateCurrentTimecode()

        if isDiscontinuousJump || isLeavingGap {
            // MTC jumped discontinuously - user clicked timeline, seek to new position
            if let reel = activeReel {
                seekWithinReel(reel, timelineFrame: targetFrame, resumeAfterSeek: true) { [weak self] in
                    self?.syncAudioClips()
                }
            }
        }
        // For continuous MTC (normal playback): video plays naturally, no seeking
    }

    // MARK: - Loading a Reel Under Timecode

    /// Starts loading the reel timecode has rolled into, unless that is already under way.
    ///
    /// Called for every reading while the reel is missing, which is every 50ms:
    /// each used to start a load of its own, and each seeked to the frame it was
    /// started with when it finished - all of them stale but the last.
    ///
    /// - Parameter reel: The reel the transport is in.
    private func beginMTCReelLoad(_ reel: VideoReel) {
        guard mtcLoadingReelId != reel.id else { return }
        mtcLoadingReelId = reel.id
        mtcReelLoadsStarted += 1
        let generation = projectGeneration

        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.loadReel(reel)
            } catch {
                debugPrint("PlaybackEngine.beginMTCReelLoad: Failed to load reel '\(reel.sourceURL.lastPathComponent)': \(error)")
            }
            if self.mtcLoadingReelId == reel.id { self.mtcLoadingReelId = nil }
            guard generation == self.projectGeneration else { return }
            await self.startLoadedReelUnderMTC(reel, generation: generation)
        }
    }

    /// Puts a reel that has just loaded where timecode is, and starts it if the
    /// transport is rolling.
    ///
    /// Aimed at where timecode is *now*, not where it was when the load began.
    ///
    /// - Parameters:
    ///   - reel: The reel that loaded.
    ///   - generation: The project it was loaded for.
    private func startLoadedReelUnderMTC(_ reel: VideoReel, generation: Int) async {
        guard currentReelId == reel.id, let player = currentPlayer, let item = player.currentItem else { return }

        let deadline = Date().addingTimeInterval(Self.itemReadyTimeout)
        while item.status == .unknown, Date() < deadline {
            try? await Task.sleep(nanoseconds: Self.itemReadyPollNanoseconds)
        }

        guard generation == projectGeneration, currentPlayer === player, currentReelId == reel.id,
              isMTCSynced, timeline.videoReel(at: mtcTargetFrame)?.id == reel.id else { return }

        if startPictureProjected(of: reel) {
            syncAudioClips()
            return
        }
        seekWithinReel(reel, timelineFrame: mtcTargetFrame, resumeAfterSeek: true) { [weak self] in
            self?.syncAudioClips()
        }
    }

    /// Starts picture where the transport is, by projecting from the chase pairing.
    ///
    /// `play()` and a seek start picture from where it *is* when they land, which
    /// for a reel that had to load is a few frames after the transport left -
    /// and, with nothing to correct it, a few frames late for good. This asks
    /// the player for the position the transport will be at a moment from now,
    /// which is what `setRate(_:time:atHostTime:)` is for.
    ///
    /// - Parameter reel: The loaded reel.
    /// - Returns: Whether picture was started. `false` leaves it for the caller
    ///   to start the ordinary way: no usable pairing, the item not ready, or the
    ///   transport not rolling.
    private func startPictureProjected(of reel: VideoReel) -> Bool {
        guard let player = currentPlayer, player.currentItem?.status == .readyToPlay,
              reel.id == currentReelId, isPlaying, isMTCSynced, !isPictureParked,
              let pairing = trustedChasePairing() else { return false }

        let fps = timeline.config.frameRate.fps
        let aimedHost = Self.hostTime(DispatchTime.now().rawValue, plus: Self.projectedStartLeadFrames / fps)
        let aimedFrame = Int(projectedFrame(from: pairing, at: aimedHost).rounded(.up))
        guard let itemTime = reel.sourceCMTime(at: aimedFrame) else { return false }

        let frameHost = Self.hostTime(pairing.hostTime, plus: Double(aimedFrame - pairing.frame) / fps)
        player.setRate(1.0, time: itemTime, atHostTime: CMClockMakeHostTimeFromSystemUnits(frameHost))
        hasPrerolled = false
        return true
    }

    /// Legacy method - redirects to syncToMTC
    func seekToMTC(_ timecode: Timecode) {
        syncToMTC(timecode)
    }

    /// Steps forward by one frame.
    func stepForward() {
        seekToFrame(currentFrame + 1)
    }

    /// Steps backward by one frame.
    func stepBackward() {
        seekToFrame(currentFrame - 1)
    }

    /// Sets the audio output device for both video and audio playback.
    ///
    /// Updates the AVPlayer audio device and reconfigures the audio engine
    /// to use the specified device's channel count and sample rate.
    ///
    /// - Parameter deviceUID: CoreAudio device UID, or `nil` for system default.
    func setAudioOutputDevice(_ deviceUID: String?) {
        audioOutputDeviceUID = deviceUID
        currentPlayer?.audioOutputDeviceUniqueID = deviceUID
        preloadPlayer?.audioOutputDeviceUniqueID = deviceUID
        updateAudioOutputDeviceSettings()

        debugPrint("setAudioOutputDevice: UID=\(deviceUID ?? "nil"), DeviceID=\(audioOutputDeviceID ?? 0), Channels=\(audioOutputChannelCount)")
        diagnosticLog(.info, .audio, "Output device set: UID=\(deviceUID ?? "none"), channels=\(audioOutputChannelCount)")

        reconfigureAudioEngineForOutputChange()
    }

    // MARK: - Private Methods - Video

    /// Get or load asset for a reel
    /// Security-scoped access is managed by TimelineManager.addVideoReel and stays active
    /// until the reel is removed from the timeline
    private func getAsset(for reel: VideoReel) async throws -> AVAsset {
        if let cached = assetCache[reel.id] {
            return cached
        }

        // Use source URL directly - security access is managed by TimelineManager
        debugPrint("getAsset: using source URL for \(reel.displayName)")
        let asset = AVAsset(url: reel.sourceURL)
        assetCache[reel.id] = asset
        return asset
    }

    /// Whether a seek is currently in progress (prevents overlapping seeks)
    private var isSeekingVideo = false

    /// A seek asked for while another was still landing.
    ///
    /// It keeps everything it was asked with. It used to keep only the frame and
    /// be replayed against the reel of the seek that finished, so when the
    /// player had been replaced in between - a reel switch under rolling
    /// timecode - the new reel's seek was aimed at the old reel, refused, and
    /// lost: the new reel sat on its first frame.
    private struct PendingVideoSeek {
        let reel: VideoReel
        let frame: Int
        let resumeAfterSeek: Bool
        let completion: () -> Void
    }

    /// The seek waiting for the one in flight. Only the newest is kept.
    private var pendingVideoSeek: PendingVideoSeek?

    /// Moves the picture of `reel` to a timeline frame.
    ///
    /// Internal for tests, which need to hold a seek in flight while the
    /// player is swapped.
    ///
    /// A request that arrives while a seek is landing is kept and replayed when
    /// it lands; a newer one replaces it. The completion of a replaced request
    /// runs at once - its work is subsumed by the request that replaced it -
    /// and the completion of the kept one runs when that seek lands, or at once
    /// if its reel has gone by then.
    ///
    /// - Parameters:
    ///   - reel: The reel the frame belongs to. Ignored unless it is the loaded one.
    ///   - timelineFrame: Timeline frame to land on.
    ///   - resumeAfterSeek: Whether to play once landed, if the transport is rolling.
    ///   - completion: Called once the request has been dealt with.
    func seekWithinReel(
        _ reel: VideoReel,
        timelineFrame: Int,
        resumeAfterSeek: Bool,
        completion: @escaping () -> Void
    ) {
        // The player must be this reel's. `activeReel` is assigned ahead of the
        // load that makes `currentPlayer` match it, and a seek in that window -
        // a pause parking the picture, say - would otherwise drive the previous
        // reel's player to this reel's source time.
        guard reel.id == currentReelId,
              let sourceTime = reel.sourceCMTime(at: timelineFrame),
              let player = currentPlayer else {
            completion()
            return
        }

        // Coalesce rapid seeks - if seek in progress, queue this one
        if isSeekingVideo {
            pendingVideoSeek?.completion()
            pendingVideoSeek = PendingVideoSeek(
                reel: reel,
                frame: timelineFrame,
                resumeAfterSeek: resumeAfterSeek,
                completion: completion
            )
            return
        }

        syncTrace("seek -> frame \(timelineFrame), resume=\(resumeAfterSeek), isPlaying=\(isPlaying)")
        isSeekingVideo = true
        let completionBox = SeekCompletionBox(completion)
        let generation = projectGeneration
        pendingVideoSeek = nil
        hasPrerolled = false  // A seek discards the primed pipelines.

        // Exact, on the source's own frame grid. A 600-tick CMTime cannot land
        // on an NTSC frame boundary - one 23.976 frame is 25.025 ticks - which
        // left every seek a frame either side of where it was asked for.
        let time = sourceTime

        // Use frame-duration tolerance for smoother seeking during playback
        // Zero tolerance is too aggressive and can cause stalls
        let frameDuration = reel.sourceFrameDuration
        let tolerance = isMTCSynced ? frameDuration : .zero

        player.seek(to: time, toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] completed in
            Task { @MainActor in
                guard let self else { return }

                // A seek on the closed project's player: its bookkeeping has been
                // reset, and clearing or acting on it now would corrupt the new one.
                guard generation == self.projectGeneration else {
                    completionBox.completion()
                    return
                }

                self.isSeekingVideo = false

                // Check for pending seek. It is replayed against its own reel,
                // which `seekWithinReel` refuses if that is no longer the
                // loaded one - and then its completion must still run.
                if let pending = self.pendingVideoSeek {
                    self.pendingVideoSeek = nil
                    if pending.reel.id == self.currentReelId {
                        self.seekWithinReel(
                            pending.reel,
                            timelineFrame: pending.frame,
                            resumeAfterSeek: pending.resumeAfterSeek,
                            completion: pending.completion
                        )
                    } else {
                        pending.completion()
                    }
                } else if completed && resumeAfterSeek && self.isPlaying
                            && !self.isPictureParked {
                    // Not while held: timecode has gone quiet, and a seek
                    // completing is no reason to start picture moving again.
                    self.currentPlayer?.play()
                } else if completed, self.isMTCSynced, !self.isPlaying {
                    // Re-prime after landing, because the seek just threw away
                    // whatever preSync primed.
                    //
                    // The trace showed this losing half the prerolls: a DAW
                    // rolling from somewhere other than the playhead sends a
                    // position that reads as a locate, so the order was
                    // preroll -> seek (discards it) -> play, and `play()` found
                    // the pipelines empty again. Priming here instead means the
                    // preroll survives to the lock that follows.
                    self.prerollForImminentPlay()
                }
                completionBox.completion()
            }
        }
    }

    /// Check if we need to preload the next reel
    private func checkPreload() {
        guard let currentReel = activeReel else { return }

        // Calculate time until end of current reel
        let framesUntilEnd = currentReel.timelineEndFrame - currentFrame
        let secondsUntilEnd = Double(framesUntilEnd) / frameRate.fps

        if secondsUntilEnd <= preloadThreshold {
            // Find next reel
            if let nextReel = timeline.sortedVideoReels.first(where: {
                $0.timelineStartFrame >= currentReel.timelineEndFrame
            }), nextReel.id != preloadingReelId {
                preloadReel(nextReel)
            }
        }
    }

    /// Preload a reel for seamless transition
    ///
    /// Internal for tests, which swap the player on demand.
    func preloadReel(_ reel: VideoReel) {
        preloadingReelId = reel.id
        let generation = projectGeneration

        preloadTask?.cancel()
        preloadTask = Task {
            do {
                let asset = try await getAsset(for: reel)
                let isPlayable = try await asset.load(.isPlayable)

                guard isPlayable else { return }

                let playerItem = AVPlayerItem(asset: asset)
                let player = AVPlayer(playerItem: playerItem)
                player.automaticallyWaitsToMinimizeStalling = false
                player.isMuted = true

                await MainActor.run {
                    // A project change while the asset loaded would otherwise
                    // install the old project's player and hold its movie open.
                    guard !Task.isCancelled,
                          generation == self.projectGeneration,
                          self.preloadingReelId == reel.id else { return }
                    self.preloadPlayer = player
                }
            } catch {
                debugPrint("PlaybackEngine: Failed to preload reel: \(error)")
            }
        }
    }

    /// Switch to the preloaded player
    ///
    /// Internal for tests; the engine itself calls it when a reel ends.
    func switchToPreloadedPlayer(_ reel: VideoReel) {
        guard let preload = preloadPlayer, preloadingReelId == reel.id else { return }

        // Pause current
        currentPlayer?.pause()
        removeTimeObserver()

        // Swap players
        stopGapPlayback()
        currentPlayer = preload
        currentReelId = reel.id
        activeReel = reel
        unplayableCodecName = nil
        offlineReelName = nil
        offlineReelSourceURL = nil
        preloadPlayer = nil
        preloadingReelId = nil

        setupTimeObserver()

        // Start playback if we were playing
        if isPlaying {
            currentPlayer?.play()
        }
    }

    // MARK: - Private Methods - Gap Handling

    /// Timer for advancing time during gaps
    private var gapTimer: Timer?

    /// Start advancing time during a gap
    private func startGapPlayback() {
        stopGapPlayback()
        gapPairing = ClockPairing(frame: currentFrame, hostTime: DispatchTime.now().rawValue)

        // Create timer that fires at frame rate on main run loop
        let interval = 1.0 / frameRate.fps
        gapTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            guard let self else { return }
            MainActor.assumeIsolated {
                self.advanceFrameInGap()
            }
        }
        // Ensure timer fires during tracking (scrolling, dragging)
        RunLoop.main.add(gapTimer!, forMode: .common)
    }

    /// Stop gap playback timer
    private func stopGapPlayback() {
        gapTimer?.invalidate()
        gapTimer = nil
        gapPairing = nil
    }

    /// Advance one frame during gap playback
    private func advanceFrameInGap() {
        guard isPlaying, isInGap || isRollingOfflineReel else {
            stopGapPlayback()
            return
        }

        currentFrame += 1
        gapPairing = ClockPairing(frame: currentFrame, hostTime: DispatchTime.now().rawValue)
        updateCurrentTimecode()

        if let reel = timeline.videoReel(at: currentFrame),
           isRollingOfflineReel, reel.id == currentReelId {
            // Still on the offline reel: the clock just keeps running.
        } else if let reel = timeline.videoReel(at: currentFrame) {
            // Exited the gap, or the offline reel, onto a reel to load.
            isInGap = false
            stopGapPlayback()

            // Load and play the reel
            Task {
                do {
                    try await loadReel(reel)
                } catch {
                    debugPrint("PlaybackEngine.advanceGapTime: Failed to load reel '\(reel.sourceURL.lastPathComponent)': \(error)")
                }
                seekWithinReel(reel, timelineFrame: currentFrame, resumeAfterSeek: isPlaying) {}
                resumeClockOnOfflineReel()
            }
        } else if !isInGap {
            // Ran off the end of the offline reel into a gap.
            isInGap = true
            activeReel = nil
        }

        // Sync audio clips while advancing without video
        syncAudioClips()

        // Check if we've reached the end
        if currentFrame >= durationFrames {
            pause()
        }
    }

    // MARK: - Private Methods - Audio

    /// Start playing active audio clips at current position
    private func startActiveAudioClips(atHostTime hostTime: UInt64? = nil) {
        let activeClips = timeline.audioClipsAtPlayhead(at: currentFrame)
        let totalClips = timeline.audioLanes.flatMap { $0.clips }.count

        debugPrint("startActiveAudioClips: frame=\(currentFrame), activeClips=\(activeClips.count), totalClips=\(totalClips), lanes=\(timeline.audioLanes.count)")

        // Clips about to begin are loaded and given their start whether or not
        // anything is sounding yet.
        defer { prepareUpcomingAudioClips() }

        guard !activeClips.isEmpty else {
            debugPrint("startActiveAudioClips: no active clips at current frame")
            return
        }

        for (lane, clip) in activeClips {
            debugPrint("startActiveAudioClips: loading clip \(clip.id) from lane \(lane.name)")
            if let playback = audioPlayers[clip.id] {
                if let hostTime {
                    scheduleAudioPlayback(
                        playback,
                        clip: clip,
                        lane: lane,
                        shouldPlay: shouldMediaRoll,
                        atHostTime: hostTime
                    )
                } else {
                    syncAudioPlayer(
                        playback,
                        for: clip,
                        lane: lane,
                        shouldPlay: shouldMediaRoll
                    )
                }
            } else {
                loadAudioClip(clip, lane: lane)
            }
        }
    }

    /// Load an audio clip for playback
    private func loadAudioClip(_ clip: AudioClip, lane: AudioLane) {
        // Prevent duplicate load attempts while async loading is in progress
        guard audioLoadTokens[clip.id] == nil else {
            return
        }

        // Check cooldown for previously failed clips
        if let failedAt = failedClipCooldowns[clip.id] {
            let elapsed = Date().timeIntervalSince(failedAt)
            if elapsed < failedClipRetryCooldown {
                return // Still in cooldown, skip this attempt
            }
            // Cooldown expired, clear it and retry
            failedClipCooldowns.removeValue(forKey: clip.id)
        }

        // For video tracks 1+, we need an extracted audio file.
        // AVAudioFile can only read track 0 from a video container.
        // If extraction hasn't completed yet, skip loading - we'll retry when invalidated.
        let trackIndex = clip.sourceTrackIndex ?? 0
        if clip.sourceType == .videoTrack && trackIndex > 0 {
            if let extractedURL = clip.extractedAudioURL,
               FileManager.default.fileExists(atPath: extractedURL.path) {
                debugPrint("loadAudioClip: using extracted file for track \(trackIndex)")
            } else {
                // Extraction not complete - skip for now, will be invalidated when ready
                debugPrint("loadAudioClip: track \(trackIndex) not yet extracted, skipping")
                return
            }
        }

        let loadToken = UUID()
        audioLoadTokens[clip.id] = loadToken

        debugPrint("loadAudioClip: starting for clip \(clip.id), sourceType=\(clip.sourceType), trackIndex=\(trackIndex)")
        let clipSnapshot = clip
        let laneSnapshot = lane
        let generation = projectGeneration
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            do {
                // Determine which URL to read from:
                // - For video track 0: read directly from video container
                // - For video tracks 1+: read from extracted CAF file
                // - For audio files: read from source URL
                let access: SecurityScopedAccess
                let trackIdx = clipSnapshot.sourceTrackIndex ?? 0
                if clipSnapshot.sourceType == .videoTrack && trackIdx > 0,
                   let extractedURL = clipSnapshot.extractedAudioURL {
                    // Extracted files are in the app's temp directory - no security scope needed
                    access = SecurityScopedAccess(localURL: extractedURL)
                } else {
                    // Read straight from the media, video container included -
                    // `AVAudioFile` opens those directly, and a seek into one costs
                    // about two milliseconds. Copying the audio out first bought
                    // nothing except a second copy of every reel on disk.
                    access = SecurityScopedAccess(for: clipSnapshot)
                }

                let audioFile = try AVAudioFile(forReading: access.url)
                let playback = try await self.buildAudioPlayback(
                    for: clipSnapshot,
                    lane: laneSnapshot,
                    audioFile: audioFile,
                    mediaAccess: access
                )
                await MainActor.run {
                    // A stale result belongs to a project that was closed - maybe
                    // one since reopened, where the clip id is valid again. Its
                    // nodes are detached directly: the id's slot may by now hold
                    // the new project's player, and the loading flag is the new
                    // load's to clear.
                    guard generation == self.projectGeneration else {
                        self.discardAudioPlayback(playback)
                        return
                    }
                    // Superseded: the clip was invalidated while this loaded, and
                    // a newer load may be running for it. Installing this one as
                    // well would leave two players for the clip.
                    guard self.audioLoadTokens[clipSnapshot.id] == loadToken else {
                        self.discardAudioPlayback(playback)
                        return
                    }
                    self.audioLoadTokens.removeValue(forKey: clipSnapshot.id)
                    // The timeline can be replaced while the file loads; a clip
                    // from the old one must not be started under the new.
                    let stillInTimeline = self.timeline.audioLanes.contains { lane in
                        lane.clips.contains { $0.id == clipSnapshot.id }
                    }
                    guard stillInTimeline else {
                        self.audioPlayers[clipSnapshot.id] = playback
                        self.removeAudioPlayback(id: clipSnapshot.id)
                        return
                    }
                    self.audioPlayers[clipSnapshot.id] = playback
                    self.failedClipCooldowns.removeValue(forKey: clipSnapshot.id) // Clear any previous failure
                    if clipSnapshot.isActive(at: self.currentFrame) {
                        self.scheduleAudioPlayback(
                            playback,
                            clip: clipSnapshot,
                            lane: laneSnapshot,
                            shouldPlay: self.shouldMediaRoll
                        )
                    } else {
                        // Loaded ahead of its start: give it that start.
                        self.armAudioStart(playback, clip: clipSnapshot, lane: laneSnapshot)
                    }
                }
            } catch {
                debugPrint("PlaybackEngine: Failed to load audio clip: \(error)")
                diagnosticLog(.error, .audio, "Failed to load audio clip: \(error.localizedDescription)")
                await MainActor.run {
                    guard generation == self.projectGeneration,
                          self.audioLoadTokens[clipSnapshot.id] == loadToken else { return }
                    self.audioLoadTokens.removeValue(forKey: clipSnapshot.id)
                    self.failedClipCooldowns[clipSnapshot.id] = Date() // Start cooldown
                }
            }
        }
    }

    /// Stop all audio clips
    private func stopAllAudioClips() {
        for playback in audioPlayers.values {
            playback.player.stop()
            // `stop()` clears the scheduled start along with everything else.
            playback.pendingStart = nil
        }
    }

    /// Holds every audio node without clearing its scheduled region.
    ///
    /// A node still waiting for its scheduled start is stopped instead:
    /// pausing it and resuming with `play()` would start it at once rather than
    /// at the instant it was given, so it is re-armed later from a fresh clock.
    private func pauseAllAudioClips() {
        for playback in audioPlayers.values where playback.player.isPlaying {
            if playback.isWaitingToStart {
                cancelAudioStart(playback)
            } else {
                playback.player.pause()
            }
        }
    }

    /// Drops a scheduled start and what was scheduled with it.
    private func cancelAudioStart(_ playback: AudioClipPlayback) {
        playback.player.stop()
        playback.pendingStart = nil
        playback.scheduledSourceTime = nil
    }

    /// Drops every start still waiting, leaving the clips loaded.
    private func cancelWaitingAudioStarts() {
        for playback in audioPlayers.values where playback.pendingStart != nil {
            cancelAudioStart(playback)
        }
    }

    /// Drops the starts of clips that have moved or gone since they were given.
    private func revalidateAudioStarts() {
        var hasCancelled = false
        for (id, playback) in audioPlayers {
            guard let pending = playback.pendingStart else { continue }
            let clip = timeline.audioLanes.lazy.flatMap { $0.clips }.first { $0.id == id }
            // By what would sound at that frame, not merely whether the clip
            // covers it: nudged a few frames, it still does, out of place.
            if clip?.sourceTime(at: pending.frame, masterFrameRate: frameRate) != playback.scheduledSourceTime {
                cancelAudioStart(playback)
                hasCancelled = true
            }
        }
        if hasCancelled { requestAudioSync() }
    }

    /// Has the next tick sync audio instead of waiting out the interval.
    ///
    /// For when a start was cancelled with the transport still rolling: the
    /// clip may be due before the interval is up, and would come in late.
    private func requestAudioSync() {
        lastAudioSyncFrame = -1
    }

    // MARK: Clip starts

    #if PROJECTOR_QA
    /// The clip's player node, for the hidden-app tests to tap.
    func qaPlayer(_ id: UUID) -> AVAudioPlayerNode? { audioPlayers[id]?.player }

    /// Mutes the engine for the hidden-app tests.
    func qaSilence() { audioEngine.mainMixerNode.outputVolume = 0 }
    #endif

    /// Whether the clip's player is playing. A test seam.
    func audioClipIsPlaying(_ id: UUID) -> Bool {
        audioPlayers[id]?.player.isPlaying ?? false
    }

    /// Whether the clip's player holds a start that has not come yet. A test seam.
    func audioClipIsWaitingToStart(_ id: UUID) -> Bool {
        audioPlayers[id]?.isWaitingToStart ?? false
    }

    /// The host time a clip's player was scheduled to begin at. A test seam.
    func audioClipStartHostTime(_ id: UUID) -> UInt64? {
        audioPlayers[id]?.pendingStart?.hostTime
    }

    /// Where, in the clip's source, its player is now rendering. A test seam.
    ///
    /// The source time scheduling began from plus how long the player has run,
    /// so it says what is *audible* rather than what was asked for.
    /// - Returns: Seconds into the source, `nil` if the clip is not playing.
    func audioClipSourceSeconds(_ id: UUID) -> Double? {
        guard let playback = audioPlayers[id],
              let base = playback.scheduledSourceTime,
              let nodeTime = playback.player.lastRenderTime,
              let playerTime = playback.player.playerTime(forNodeTime: nodeTime) else { return nil }
        return base + Double(playerTime.sampleTime) / playerTime.sampleRate
    }

    /// How many player nodes are attached to the audio engine. A test seam:
    /// a player that nothing refers to is still attached, and still sounds.
    var attachedAudioPlayerCount: Int {
        audioEngine.attachedNodes.filter { $0 is AVAudioPlayerNode }.count
    }

    /// Clips that begin within the look-ahead after the playhead.
    private func upcomingAudioClips() -> [(lane: AudioLane, clip: AudioClip)] {
        let lookAhead = Int(Self.audioLookAheadSeconds * frameRate.fps)
        var result: [(lane: AudioLane, clip: AudioClip)] = []
        for lane in timeline.audioLanes {
            for clip in lane.clips
            where clip.timelineStartFrame > currentFrame && clip.timelineStartFrame <= currentFrame + lookAhead {
                result.append((lane: lane, clip: clip))
            }
        }
        return result
    }

    /// Loads the clips that are about to begin and schedules each to start on
    /// its first frame.
    ///
    /// ## Why this exists
    ///
    /// Clips used to be noticed by the audio sync, which runs every 30 frames
    /// and only looked at what was under the playhead. A clip placed at frame 40
    /// was found at 62, loaded then, and started from 22 frames in - late by
    /// most of a second with its head missing.
    ///
    /// Now the player is loaded ahead, given its start with `play(at:)` for the
    /// host time its first frame falls on, and left to begin by itself.
    private func prepareUpcomingAudioClips() {
        for (lane, clip) in upcomingAudioClips() {
            if let playback = audioPlayers[clip.id] {
                armAudioStart(playback, clip: clip, lane: lane)
            } else {
                loadAudioClip(clip, lane: lane)
            }
        }
    }

    /// Schedules a loaded clip to begin on its first frame.
    ///
    /// Does nothing unless the transport is rolling, a clock to reckon the host
    /// time by exists, and the start is far enough ahead to be honoured. A clip
    /// that cannot be armed is started by the sync once it is under the
    /// playhead, as before.
    private func armAudioStart(_ playback: AudioClipPlayback, clip: AudioClip, lane: AudioLane) {
        guard shouldMediaRoll, !playback.isWaitingToStart,
              let hostTime = hostTime(reaching: clip.timelineStartFrame),
              Self.millisecondsUntil(hostTime: hostTime) >= Self.minimumAudioStartLeadMilliseconds else { return }
        scheduleAudioPlayback(
            playback,
            clip: clip,
            lane: lane,
            shouldPlay: true,
            atHostTime: hostTime,
            atTimelineFrame: clip.timelineStartFrame
        )
    }

    // MARK: Timeline clock

    /// `base` moved by `seconds`, which may be negative.
    private static func hostTime(_ base: UInt64, plus seconds: Double) -> UInt64 {
        seconds >= 0
            ? base &+ machTicks(seconds: seconds)
            : base &- machTicks(seconds: -seconds)
    }

    /// Seconds from `earlier` to `later`, both `mach_absolute_time` units.
    private static func seconds(from earlier: UInt64, to later: UInt64) -> Double {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let ticks = Double(later) - Double(earlier)
        return ticks * Double(timebase.numer) / Double(timebase.denom) / 1_000_000_000
    }

    /// The timeline frame the transport is at, as a continuous value, and the
    /// host time that was true at.
    ///
    /// Whichever clock is driving: the chase pairing under MTC, the gap clock
    /// in a gap, the player's own clock when picture is playing locally.
    private func timelineClock() -> (frame: Double, hostTime: UInt64)? {
        // Picture rolling in step with timecode is as good a clock once the
        // pairing has been dropped, which a long roll's clock drift does.
        if isMTCSynced, let pairing = trustedChasePairing() {
            return (Double(pairing.frame), pairing.hostTime)
        }
        guard !isSeekingVideo, !isPictureParked else { return nil }
        if gapTimer != nil, let pairing = gapPairing {
            return (Double(pairing.frame), pairing.hostTime)
        }
        guard let player = currentPlayer, let reel = activeReel,
              player.rate != 0, player.currentItem?.status == .readyToPlay else { return nil }
        let itemTime = player.currentTime()
        guard itemTime.isNumeric else { return nil }
        let host = DispatchTime.now().rawValue
        let sourceFrame = itemTime.seconds / reel.sourceFrameDuration.seconds
        return (sourceFrame - Double(reel.sourceStartFrame) + Double(reel.timelineStartFrame), host)
    }

    /// The host time at which the transport reaches a timeline frame.
    ///
    /// - Returns: `nil` when no clock is running to say.
    private func hostTime(reaching frame: Int) -> UInt64? {
        guard let clock = timelineClock() else { return nil }
        return Self.hostTime(clock.hostTime, plus: (Double(frame) - clock.frame) / timeline.config.frameRate.fps)
    }

    /// The chase pairing, if it can still be relied on.
    ///
    /// Held only while chasing and while timecode is still arriving: a quiet
    /// transport has stopped being the clock the pairing was taken from.
    private func trustedChasePairing() -> ClockPairing? {
        guard let pairing = chasePairing, isMTCSynced,
              Date().timeIntervalSince(lastMTCArrival) < Self.mtcStaleAfter else { return nil }
        return pairing
    }

    /// Notes when the transport reaches a frame. See ``chasePairing``.
    private func recordChasePairing(frame: Int, hostTime: UInt64) {
        chasePairing = ClockPairing(frame: frame, hostTime: hostTime)
    }

    /// Forgets the chase pairing, and the audio starts that were reckoned from it.
    ///
    /// Starts are dropped even without a pairing: they may have been reckoned
    /// from the player's clock, and that has moved too.
    private func invalidateChasePairing() {
        chasePairing = nil
        cancelWaitingAudioStarts()
    }

    /// Where the pairing says the transport is at a host time, in frames.
    private func projectedFrame(from pairing: ClockPairing, at hostTime: UInt64) -> Double {
        Double(pairing.frame) + Self.seconds(from: pairing.hostTime, to: hostTime) * timeline.config.frameRate.fps
    }

    /// Sync audio clips to current position
    ///
    /// The player set follows the *playhead*, not the mix. A muted or
    /// un-soloed lane keeps its player and runs at zero gain - see
    /// ``playbackGain(for:lane:)`` - so that unmuting is heard on the next
    /// buffer instead of costing a reload.
    private func syncAudioClips() {
        // Get currently active clips
        let activeClips = timeline.audioClipsAtPlayhead(at: currentFrame)
        let upcoming = upcomingAudioClips()
        // Players for clips about to begin are kept: they were loaded for it,
        // and may be holding a start.
        let keepIds = Set(activeClips.map { $0.clip.id }).union(upcoming.map { $0.clip.id })

        // Remove clips that are neither active nor about to be
        for id in Array(audioPlayers.keys) {
            if !keepIds.contains(id) {
                removeAudioPlayback(id: id)
            }
        }

        // Seek active clips
        for (lane, clip) in activeClips {
            if let playback = audioPlayers[clip.id] {
                syncAudioPlayer(playback, for: clip, lane: lane, shouldPlay: shouldMediaRoll)
            } else {
                loadAudioClip(clip, lane: lane)
            }
        }

        for (lane, clip) in upcoming {
            if let playback = audioPlayers[clip.id] {
                armAudioStart(playback, clip: clip, lane: lane)
            } else {
                loadAudioClip(clip, lane: lane)
            }
        }
    }

    /// The gain a clip's player should run at, with mute, solo and volume
    /// automation folded in.
    ///
    /// Silence is zero gain rather than a torn-down player. `removeAudioPlayback`
    /// detaches the player, the rate converter and the matrix mixer, and
    /// rebuilding them reads the file again on a background load - so silencing
    /// a lane used to be instant while un-silencing it waited for that reload.
    /// A player held at zero gain keeps its scheduled position, and restoring
    /// the gain is heard on the next buffer.
    ///
    /// Reads ``automationGains`` rather than recomputing mute/solo/volume
    /// here, so this and ``applyAutomationGainIfNeeded()`` agree on the
    /// gain a clip plays at by construction. The one exception is a clip
    /// added within the same timeline mutation that produced the current
    /// `timeline`, before ``updateTimelineProperties()``'s rebuild of
    /// ``automationGains`` runs - `automationGains.knowsClip(_:)` is `false`
    /// for it, and this falls back to the pre-automation formula (mute and
    /// `Timeline.isLaneAudible(_:)` only, no envelope) so that clip is never
    /// silenced by a stale table.
    ///
    /// - Parameters:
    ///   - clip: The clip being played.
    ///   - lane: The lane it belongs to.
    /// - Returns: Zero if the clip or its lane is silenced, otherwise the
    ///   product of clip and lane volume, attenuated by the lane's volume
    ///   automation (if any) at ``currentFrame``.
    private func playbackGain(for clip: AudioClip, lane: AudioLane) -> Float {
        guard automationGains.knowsClip(clip.id) else {
            guard !clip.isMuted, timeline.isLaneAudible(lane) else { return 0 }
            return clip.volume * lane.volume
        }
        return automationGains.gain(forClip: clip.id, at: currentFrame)
    }

    /// Writes a clip's total gain to its player and level-boost stage.
    ///
    /// Gain up to unity goes on `AVAudioPlayerNode.volume`, which is
    /// documented 0...1 only; whatever is above unity goes to the clip's EQ
    /// `globalGain`. See ``LaneLevel/splitPlaybackGain(totalLinear:)``. Each
    /// is assigned only when it differs, because this runs on every frame for
    /// an automated lane.
    ///
    /// - Parameters:
    ///   - totalLinear: The clip's whole gain.
    ///   - playback: The loaded clip to apply it to.
    private func applyGain(_ totalLinear: Float, to playback: AudioClipPlayback) {
        let split = LaneLevel.splitPlaybackGain(totalLinear: totalLinear)
        if playback.player.volume != split.playerVolume {
            playback.player.volume = split.playerVolume
        }
        if playback.appliedBoostDB != split.boostDB {
            playback.levelBoost.globalGain = split.boostDB
            playback.appliedBoostDB = split.boostDB
        }
    }

    /// Reconciles automated lane volume with ``currentFrame``.
    ///
    /// Called from `currentFrame`'s `didSet`, so this runs on every seek,
    /// MTC jump, gap-timer tick and playback advance. It must stay cheap on
    /// that path: no timeline traversal (``automationGains`` already has
    /// what it needs), no file or routing work, and no scheduling - it only
    /// ever writes `AVAudioPlayerNode.volume` on players that are already
    /// loaded and already scheduled.
    ///
    /// This is frame-stepped (one update per `currentFrame` change, e.g.
    /// ~41.7 ms at 24 fps on the main queue), not sample-accurate - see the
    /// plan's §3.3 measurement gate for what that costs and when a scheduled-
    /// ramp approach would be needed instead.
    private func applyAutomationGainIfNeeded() {
        guard automationGains.hasAutomation else { return }

        let loadedAutomatedClipIds = automationGains.automatedClipIds().filter { audioPlayers[$0] != nil }
        guard !loadedAutomatedClipIds.isEmpty else { return }

        let frame = currentFrame
        let gains = automationGains.gains(at: frame, forClips: loadedAutomatedClipIds)
        for clipId in loadedAutomatedClipIds {
            guard let playback = audioPlayers[clipId], let gain = gains[clipId] else { continue }
            applyGain(gain, to: playback)
            #if DEBUG
            automationGainTrace?(ProcessInfo.processInfo.systemUptime, frame, clipId, gain)
            #endif
        }
    }

    /// Re-apply gain and routing to every loaded player, without rescheduling.
    ///
    /// The counterpart to ``syncAudioClips()`` for changes that alter how the
    /// loaded clips sound rather than which clips are loaded. It touches no
    /// scheduling and does no drift arithmetic, so it is cheap enough to run on
    /// every mixer change - which is what makes pressing Solo audible now
    /// rather than at the next throttled sync.
    private func applyMixToLoadedPlayers() {
        for lane in timeline.audioLanes {
            for clip in lane.clips {
                guard let playback = audioPlayers[clip.id] else { continue }
                applyOutputMappingIfNeeded(playback, lane: lane)
                applyGain(playbackGain(for: clip, lane: lane), to: playback)
            }
        }
    }

    private func syncAudioPlayer(_ playback: AudioClipPlayback, for clip: AudioClip, lane: AudioLane, shouldPlay: Bool) {
        // Before the routing below, not after: matrix crosspoints written to a
        // stopped engine are discarded when it starts. Starting here means a
        // lane whose output changed while paused is routed correctly on the
        // first buffer, instead of playing its first frames to wherever it was
        // pointed before.
        if shouldPlay {
            ensureAudioEngineRunning()
        }
        applyOutputMappingIfNeeded(playback, lane: lane)
        applyGain(playbackGain(for: clip, lane: lane), to: playback)

        // A player holding a start is left alone until it comes: its player time
        // is negative until then, which reads as a clip far behind the playhead
        // and would be "corrected" by throwing the start away.
        if playback.isWaitingToStart {
            if !shouldPlay { cancelAudioStart(playback) }
            return
        }
        playback.pendingStart = nil

        guard let sourceTime = clip.sourceTime(at: currentFrame, masterFrameRate: frameRate) else { return }

        let currentSeconds: Double? = {
            guard let nodeTime = playback.player.lastRenderTime,
                  let playerTime = playback.player.playerTime(forNodeTime: nodeTime) else {
                return nil
            }
            let scheduledBase = playback.scheduledSourceTime ?? sourceTime
            return scheduledBase + (Double(playerTime.sampleTime) / playerTime.sampleRate)
        }()

        guard let currentSeconds else {
            scheduleAudioPlayback(playback, clip: clip, lane: lane, shouldPlay: shouldPlay)
            return
        }

        let drift = abs(currentSeconds - sourceTime)
        let driftThreshold = shouldPlay ? 0.2 : 0.01

        if isSeeking || drift > driftThreshold {
            scheduleAudioPlayback(playback, clip: clip, lane: lane, shouldPlay: shouldPlay)
        }

        if shouldPlay, !playback.player.isPlaying {
            ensureAudioEngineRunning()
            playback.player.play()
        } else if !shouldPlay, playback.player.isPlaying {
            playback.player.pause()
        }
    }

    /// Calculates sample position with NTSC-accurate rounding.
    ///
    /// Standard truncation of `Double(frame) / fps * sampleRate` loses fractional
    /// samples at NTSC rates (29.97, 59.94). This method rounds to nearest sample
    /// for more accurate positioning.
    ///
    /// - Parameters:
    ///   - sourceTime: Time in seconds from clip start
    ///   - sampleRate: Audio file sample rate (e.g., 48000 Hz)
    /// - Returns: Sample position rounded to nearest sample
    ///
    /// ## NTSC Frame Rate Math
    ///
    /// At 29.97 fps with 48kHz audio:
    /// - Samples per frame = 48000 / 29.97 = 1601.6016...
    /// - Frame 1000: truncate(33.3667s * 48000) = 1,601,600
    /// - Frame 1000: round(33.3667s * 48000) = 1,601,602
    ///
    /// Rounding distributes the error symmetrically rather than always losing samples.
    private func samplePosition(sourceTime: Double, sampleRate: Double) -> AVAudioFramePosition {
        let exactSamples = sourceTime * sampleRate
        return AVAudioFramePosition(exactSamples.rounded())
    }

    /// Calculates sample count with NTSC-accurate rounding.
    ///
    /// - Parameters:
    ///   - seconds: Duration in seconds
    ///   - sampleRate: Audio file sample rate
    /// - Returns: Sample count rounded to nearest sample
    private func sampleCount(seconds: Double, sampleRate: Double) -> AVAudioFramePosition {
        let exactSamples = seconds * sampleRate
        return AVAudioFramePosition(exactSamples.rounded())
    }

    private func scheduleAudioPlayback(
        _ playback: AudioClipPlayback,
        clip: AudioClip,
        lane: AudioLane,
        shouldPlay: Bool,
        atHostTime hostTime: UInt64? = nil,
        atTimelineFrame timelineFrame: Int? = nil
    ) {
        // The frame the schedule begins from: the playhead, or - for a clip given
        // its start ahead of time - the clip's own first frame.
        let startTimelineFrame = timelineFrame ?? currentFrame
        guard let sourceTime = clip.sourceTime(at: startTimelineFrame, masterFrameRate: frameRate) else {
            debugPrint("SCHEDULE: clip \(clip.id) not active at frame \(startTimelineFrame) - nothing scheduled")
            return
        }

        let file = playback.audioFile
        let sampleRate = file.processingFormat.sampleRate

        // Use rounded sample positions for NTSC frame rate accuracy
        // Truncation at 29.97 fps loses ~0.6 samples/frame, causing drift over time
        let startFrame = samplePosition(sourceTime: sourceTime, sampleRate: sampleRate)
        let remainingSeconds = Double(max(0, clip.timelineEndFrame - startTimelineFrame)) / frameRate.fps
        let maxFrames = sampleCount(seconds: remainingSeconds, sampleRate: sampleRate)
        let availableFrames = max(0, file.length - startFrame)
        let frameCount = AVAudioFrameCount(min(Double(availableFrames), Double(maxFrames)))

        debugPrint("SCHEDULE: lane=\(lane.name) sourceTime=\(String(format: "%.3f", sourceTime))s "
                   + "startFrame=\(startFrame) fileLength=\(file.length) available=\(availableFrames) "
                   + "maxFrames=\(maxFrames) frameCount=\(frameCount) shouldPlay=\(shouldPlay) "
                   + "vol=\(clip.volume * lane.volume)")

        guard frameCount > 0 else {
            debugPrint("SCHEDULE: NOTHING SCHEDULED for lane \(lane.name) - frameCount is 0")
            return
        }

        playback.player.stop()
        playback.pendingStart = nil
        applyGain(playbackGain(for: clip, lane: lane), to: playback)
        playback.player.scheduleSegment(file, startingFrame: startFrame, frameCount: frameCount, at: nil)
        playback.scheduledSourceTime = sourceTime
        if shouldPlay {
            ensureAudioEngineRunning()
            // CRITICAL: Configure MatrixMixer routing AFTER engine is running
            // Parameters set before engine.start() cause silent output
            configureMatrixMixerRouting(
                playback.matrixMixer,
                inputChannelCount: playback.inputChannelCount,
                outputOffset: playback.outputChannelOffset,
                outputCount: playback.outputChannelCount,
                isolatedChannel: playback.isolatedChannel
            )
            if let hostTime {
                playback.player.play(at: AVAudioTime(hostTime: hostTime))
                playback.pendingStart = PendingAudioStart(frame: startTimelineFrame, hostTime: hostTime)
            } else {
                playback.player.play()
                playback.pendingStart = nil
            }
        }
    }

    private func buildAudioPlayback(
        for clip: AudioClip,
        lane: AudioLane,
        audioFile: AVAudioFile,
        mediaAccess: SecurityScopedAccess?
    ) async throws -> AudioClipPlayback {
        await configureAudioEngineOffMainThread()

        let player = AVAudioPlayerNode()
        let rateConverter = AVAudioMixerNode()
        let levelBoost = AVAudioUnitEQ(numberOfBands: 1)
        levelBoost.bands[0].bypass = true
        let matrixMixer = try await makeMatrixMixer()
        let inputFormat = audioFile.processingFormat

        // Use SOURCE sample rate for internal audio chain to maintain sync
        // The final mixer->output connection handles device rate conversion
        // Using device rate internally causes timing drift with video
        let sourceSampleRate = max(8000, inputFormat.sampleRate)
        let intermediateFormat = AVAudioFormat(
            standardFormatWithSampleRate: sourceSampleRate,
            channels: inputFormat.channelCount
        ) ?? inputFormat

        // Create multi-channel output format for MatrixMixer -> MainMixer connection
        // This must use the device's channel count to enable routing to outputs 3-6
        let desiredOutputChannels = AVAudioChannelCount(max(2, audioOutputChannelCount))
        debugPrint("buildAudioPlayback: audioOutputChannelCount=\(audioOutputChannelCount), desiredOutputChannels=\(desiredOutputChannels), sourceSampleRate=\(sourceSampleRate)")

        // For >2 channels, AVAudioFormat requires a channel layout
        // Use Unknown layout tag for multi-output audio interfaces (DiscreteInOrder causes silent output)
        let multiChannelOutputFormat: AVAudioFormat
        if desiredOutputChannels > 2 {
            // Create channel layout with Unknown tag - works best for multi-output interfaces
            let layoutTag = kAudioChannelLayoutTag_Unknown | UInt32(desiredOutputChannels)
            if let channelLayout = AVAudioChannelLayout(layoutTag: layoutTag) {
                let format = AVAudioFormat(standardFormatWithSampleRate: sourceSampleRate, channelLayout: channelLayout)
                multiChannelOutputFormat = format
                debugPrint("Created \(desiredOutputChannels)-channel format with Unknown layout at \(sourceSampleRate)Hz")
            } else {
                // Fallback: try using the main mixer's output format
                let mixerFormat = audioEngine.mainMixerNode.outputFormat(forBus: 0)
                if mixerFormat.channelCount >= desiredOutputChannels {
                    multiChannelOutputFormat = mixerFormat
                    debugPrint("Using mainMixerNode format: \(mixerFormat.channelCount) channels")
                } else {
                    multiChannelOutputFormat = intermediateFormat
                    debugPrint("WARNING: Falling back to intermediate format (\(intermediateFormat.channelCount) channels)")
                }
            }
        } else {
            multiChannelOutputFormat = AVAudioFormat(
                standardFormatWithSampleRate: sourceSampleRate,
                channels: desiredOutputChannels
            ) ?? intermediateFormat
        }

        audioEngine.attach(player)
        audioEngine.attach(levelBoost)
        audioEngine.attach(rateConverter)
        audioEngine.attach(matrixMixer)

        // Debug: log format information
        debugPrint("Audio formats - Source: \(inputFormat.sampleRate)Hz/\(inputFormat.channelCount)ch, " +
              "Chain: \(intermediateFormat.sampleRate)Hz/\(intermediateFormat.channelCount)ch, " +
              "MultiCh: \(multiChannelOutputFormat.sampleRate)Hz/\(multiChannelOutputFormat.channelCount)ch")

        // Player -> LevelBoost -> RateConverter: the EQ carries any gain above
        // unity (the player node cannot), the mixer handles sample rate conversion
        audioEngine.connect(player, to: levelBoost, format: inputFormat)
        audioEngine.connect(levelBoost, to: rateConverter, format: inputFormat)

        // RateConverter -> MatrixMixer: intermediate format with correct sample rate
        audioEngine.connect(rateConverter, to: matrixMixer, format: intermediateFormat)

        // MatrixMixer -> MainMixer: use full device channel count for multi-channel routing
        audioEngine.connect(matrixMixer, to: audioEngine.mainMixerNode, format: multiChannelOutputFormat)

        let inputChannelCount = Int(inputFormat.channelCount)

        // NOTE: MatrixMixer routing is configured in scheduleAudioPlayback() AFTER engine starts
        // Setting parameters before engine.start() causes silent output

        let playback = AudioClipPlayback(
            clipId: clip.id,
            player: player,
            rateConverter: rateConverter,
            matrixMixer: matrixMixer,
            levelBoost: levelBoost,
            audioFile: audioFile,
            inputChannelCount: inputChannelCount,
            isolatedChannel: clip.sourceChannel?.channelIndex,
            mediaAccess: mediaAccess,
            outputMappingId: lane.outputMappingId,
            outputChannelOffset: lane.outputChannelOffset,
            outputChannelCount: lane.outputChannelCount
        )
        return playback
    }

    /// Drop a clip's loaded audio so it is read again from its current file.
    ///
    /// Players are cached by clip id, and a clip whose `extractedAudioURL`
    /// changes keeps the same id - so without this it plays whatever file it was
    /// first loaded from, forever. That bites when a hard-panned video is split:
    /// the new lanes exist before their per-channel files are written, load the
    /// whole stereo track in the meantime, and would then keep playing both
    /// sides on both lanes even after the mono files arrive.
    ///
    /// Also clears the failure cooldown, since a clip that could not be loaded
    /// from the old file deserves an immediate try at the new one.
    ///
    /// - Parameter id: The clip whose audio source changed.
    func invalidateAudioClip(id: UUID) {
        removeAudioPlayback(id: id)
        failedClipCooldowns.removeValue(forKey: id)
        // Disowns a load in flight, so that when it lands it discards itself.
        audioLoadTokens.removeValue(forKey: id)
    }

    private func removeAudioPlayback(id: UUID) {
        guard let playback = audioPlayers[id] else { return }
        discardAudioPlayback(playback)
        audioPlayers.removeValue(forKey: id)
    }

    /// Stops a playback and detaches its nodes, without touching ``audioPlayers``.
    private func discardAudioPlayback(_ playback: AudioClipPlayback) {
        playback.player.stop()
        audioEngine.detach(playback.player)
        audioEngine.detach(playback.levelBoost)
        audioEngine.detach(playback.rateConverter)
        audioEngine.detach(playback.matrixMixer)
    }

    private func applyOutputMappingIfNeeded(_ playback: AudioClipPlayback, lane: AudioLane) {
        let mappingChanged = playback.outputMappingId != lane.outputMappingId
            || playback.outputChannelOffset != lane.outputChannelOffset
            || playback.outputChannelCount != lane.outputChannelCount

        guard mappingChanged else { return }

        // A stopped engine drops whatever is written to its crosspoints, so the
        // change is left un-applied rather than recorded as done - the next sync
        // sees it as still pending and routes it once the engine is live.
        guard audioEngine.isRunning else { return }

        playback.outputMappingId = lane.outputMappingId
        playback.outputChannelOffset = lane.outputChannelOffset
        playback.outputChannelCount = lane.outputChannelCount

        configureMatrixMixerRouting(
            playback.matrixMixer,
            inputChannelCount: playback.inputChannelCount,
            outputOffset: lane.outputChannelOffset,
            outputCount: lane.outputChannelCount,
            isolatedChannel: playback.isolatedChannel
        )
    }

    private func makeMatrixMixer() async throws -> AVAudioUnit {
        let description = AudioComponentDescription(
            componentType: kAudioUnitType_Mixer,
            componentSubType: kAudioUnitSubType_MatrixMixer,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        return try await AVAudioUnit.instantiate(with: description, options: [])
    }

    /// Configures the matrix mixer crosspoints for channel routing
    ///
    /// - Parameters:
    ///   - matrixMixer: The AUMatrixMixer audio unit to configure
    ///   - inputChannelCount: Number of input channels from the audio source
    ///   - outputOffset: The starting output channel index (e.g., 2 for outputs 3-4)
    ///   - outputCount: Number of output channels to route to
    ///   - isolatedChannel: A single input channel to take, ignoring the rest.
    ///     Set for a lane holding one side of a hard-panned source, which reads
    ///     the ordinary stereo file and selects its half here rather than
    ///     playing a mono copy written to disk for the purpose.
    private func configureMatrixMixerRouting(
        _ matrixMixer: AVAudioUnit,
        inputChannelCount: Int,
        outputOffset: Int,
        outputCount: Int,
        isolatedChannel: Int? = nil
    ) {
        let audioUnit = matrixMixer.audioUnit
        let totalOutputChannels = max(2, audioOutputChannelCount)
        var status: OSStatus

        debugPrint("configureMatrixMixerRouting: engine.isRunning=\(audioEngine.isRunning), inputs=\(inputChannelCount), outputs=\(totalOutputChannels)")

        // Set global volume
        status = AudioUnitSetParameter(audioUnit, kMatrixMixerParam_Volume,
                              kAudioUnitScope_Global, 0xFFFF_FFFF, 1.0, 0)
        if status != noErr { debugPrint("MatrixMixer global volume error: \(status)") }

        // Set input channel volumes
        for i in 0..<inputChannelCount {
            status = AudioUnitSetParameter(audioUnit, kMatrixMixerParam_Volume,
                                  kAudioUnitScope_Input, UInt32(i), 1.0, 0)
            if status != noErr { debugPrint("MatrixMixer input[\(i)] volume error: \(status)") }
        }

        // Set output channel volumes
        for i in 0..<totalOutputChannels {
            status = AudioUnitSetParameter(audioUnit, kMatrixMixerParam_Volume,
                                  kAudioUnitScope_Output, UInt32(i), 1.0, 0)
            if status != noErr { debugPrint("MatrixMixer output[\(i)] volume error: \(status)") }
        }

        // Clear all crosspoints first (silence)
        for inputCh in 0..<inputChannelCount {
            for outputCh in 0..<totalOutputChannels {
                let crossPoint = UInt32((inputCh << 16) | outputCh)
                status = AudioUnitSetParameter(audioUnit, kMatrixMixerParam_Volume,
                                      kAudioUnitScope_Global, crossPoint, 0.0, 0)
                if status != noErr { debugPrint("MatrixMixer crosspoint[\(inputCh)->\(outputCh)] clear error: \(status)") }
            }
        }

        // Set desired routing crosspoints
        let availableOutputs = totalOutputChannels - outputOffset
        let outputsToFill = min(outputCount, availableOutputs)

        func setCrosspoint(input inputCh: Int, output outputCh: Int) {
            let crossPoint = UInt32((inputCh << 16) | outputCh)
            let result = AudioUnitSetParameter(audioUnit, kMatrixMixerParam_Volume,
                                               kAudioUnitScope_Global, crossPoint, 1.0, 0)
            if result != noErr { debugPrint("MatrixMixer crosspoint[\(inputCh)->\(outputCh)] set error: \(result)") }
        }

        if let isolatedChannel, isolatedChannel < inputChannelCount {
            // One side of a hard-panned source, taken straight from the stereo
            // file. Only this input is given a crosspoint, so the other side is
            // simply never mixed in - the same result an extracted mono file
            // gave, without writing one.
            //
            // It feeds every output channel, which is what un-pans it: a side
            // that was hard left comes back centred.
            for offset in 0..<outputsToFill {
                setCrosspoint(input: isolatedChannel, output: outputOffset + offset)
            }
            debugPrint("MatrixMixer configured: input \(isolatedChannel) only -> outputs "
                       + "\(outputOffset)-\(outputOffset + outputsToFill - 1) (isolated, duplicated)")
        } else if inputChannelCount == 1 && outputsToFill > 1 {
            // A mono source feeds every channel of its output rather than only
            // the first. Mapping straight down the diagonal would send it to the
            // left of a stereo pair and leave the right silent, so the lane would
            // play hard left through no choice of the user's.
            for offset in 0..<outputsToFill {
                setCrosspoint(input: 0, output: outputOffset + offset)
            }
            debugPrint("MatrixMixer configured: mono input -> outputs \(outputOffset)-\(outputOffset + outputsToFill - 1) (duplicated)")
        } else {
            let channelsToMap = min(inputChannelCount, outputsToFill)
            for i in 0..<channelsToMap {
                setCrosspoint(input: i, output: outputOffset + i)
            }
            debugPrint("MatrixMixer configured: \(inputChannelCount) inputs -> outputs \(outputOffset)-\(outputOffset + channelsToMap - 1)")
        }
    }

    /// Where the blocking CoreAudio device calls run.
    ///
    /// Serial: two threads opening the same output unit is not something
    /// CoreAudio owes us an answer for.
    private nonisolated static let deviceQueue = DispatchQueue(
        label: "com.projector.audio-device",
        qos: .userInitiated
    )

    /// The in-flight open, if the device is being opened right now.
    ///
    /// Doubles as the flag that keeps the synchronous paths off the engine while
    /// that is happening - see `configureAudioEngineIfNeeded`.
    private var outputDeviceOpening: Task<Void, Never>?

    /// Builds the engine graph, opening the output device off the main thread.
    ///
    /// The open is the expensive half - `audioEngine.outputNode` instantiates
    /// the IO unit, and `AudioDeviceCreateIOProcID` beneath it is a synchronous
    /// round trip to coreaudiod. Importing a reel with audio used to make that
    /// call on the main thread, so dropping media on the timeline could hang the
    /// app on hardware that was busy: measured at 324ms on an idle Thunderbolt
    /// interface, and observed not to return at all on a contended one.
    ///
    /// Once the unit exists the rest of the build is cheap, so it finishes on
    /// the main actor where the engine's state lives.
    ///
    /// - Note: Concurrent callers share one open rather than racing into two.
    private func configureAudioEngineOffMainThread() async {
        guard audioOutputFormat == nil else { return }

        if let existing = outputDeviceOpening {
            await existing.value
            return
        }

        // The open and the build both belong to the task, so that a caller which
        // merely waited for it resumes to a finished engine.
        //
        // Doing the build in the *caller* instead looks equivalent and is not:
        // two clips load together, and whichever waiter resumed first found
        // `outputDeviceOpening` still set - the flag is cleared by the caller
        // that owns it, which had not run yet - so its build was skipped by the
        // very guard meant to protect it, and it attached its nodes to an engine
        // with no output connection.
        let engine = audioEngine
        let opening = Task { @MainActor [weak self] in
            await withCheckedContinuation { continuation in
                Self.deviceQueue.async {
                    _ = engine.outputNode
                    continuation.resume()
                }
            }
            guard let self else { return }
            self.outputDeviceOpening = nil
            self.configureAudioEngineIfNeeded()
        }
        outputDeviceOpening = opening
        await opening.value
    }

    private func configureAudioEngineIfNeeded() {
        guard audioOutputFormat == nil else { return }
        // The device is being opened off the main thread; that path finishes the
        // build itself. Touching the engine now would be a second thread in the
        // output unit, and would block here for exactly as long as the open.
        guard outputDeviceOpening == nil else { return }
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        let outputNode = audioEngine.outputNode
        applyAudioOutputDevice()

        // Query node format for sample rate only - don't trust its channel count
        // The node format reflects current state, not device capability
        let outputNodeFormat = outputNode.inputFormat(forBus: 0)
        if outputNodeFormat.channelCount > 0, outputNodeFormat.sampleRate > 0 {
            audioOutputSampleRate = outputNodeFormat.sampleRate
        }

        // Always use device-queried channel count from audioOutputChannelCount
        // Don't overwrite with node format - it may report 2ch even for 6ch devices
        audioOutputFormat = makeOutputFormat()

        debugPrint("configureAudioEngineIfNeeded: Using \(audioOutputChannelCount) channels at \(audioOutputSampleRate)Hz")

        audioEngine.disconnectNodeOutput(audioEngine.mainMixerNode)
        audioEngine.connect(audioEngine.mainMixerNode, to: outputNode, format: audioOutputFormat)
    }

    private func ensureAudioEngineRunning() {
        cancelIdleDeviceRelease()
        // Nothing to start until the open finishes; the clip that asked for it
        // schedules itself again once it has.
        guard outputDeviceOpening == nil else { return }
        configureAudioEngineIfNeeded()
        guard !audioEngine.isRunning else { return }

        // Device before start, not after.
        //
        // `kAudioOutputUnitProperty_CurrentDevice` on a unit that is already
        // running makes the HAL tear the IO down and re-establish it on the new
        // device - a second open and close of hardware that was about to be
        // opened anyway. Setting it first means one open.
        applyAudioOutputDevice()

        do {
            try audioEngine.start()
            verifyOutputDevice()
            synchronizeOutputFormatIfNeeded()
        } catch {
            debugPrint("PlaybackEngine: Failed to start audio engine: \(error)")
        }
    }

    /// Confirms the running engine is on the device it was pointed at.
    ///
    /// Checked rather than re-asserted. Setting the device again unconditionally
    /// is what used to happen here, and it cost an open and close of the
    /// interface on every start whether or not anything was wrong. Re-assertion
    /// is kept for the case where the check actually fails, which is also the
    /// only case worth a line in the log.
    private func verifyOutputDevice() {
        guard let intended = audioOutputDeviceID,
              let audioUnit = audioEngine.outputNode.audioUnit else { return }

        var current = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioUnitGetProperty(
            audioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &current,
            &size
        )

        guard status == noErr, current != intended else { return }

        debugPrint("PlaybackEngine: Engine started on device \(current), expected \(intended) - reasserting")
        applyAudioOutputDevice()
    }

    private func synchronizeOutputFormatIfNeeded() {
        guard audioPlayers.isEmpty else { return }
        let nodeFormat = audioEngine.outputNode.inputFormat(forBus: 0)
        guard nodeFormat.channelCount > 0 else { return }

        let needsUpdate = audioOutputFormat?.channelCount != nodeFormat.channelCount
            || audioOutputFormat?.sampleRate != nodeFormat.sampleRate
        guard needsUpdate else { return }

        audioEngine.stop()
        audioEngine.disconnectNodeOutput(audioEngine.mainMixerNode)
        audioOutputChannelCount = Int(nodeFormat.channelCount)
        audioOutputSampleRate = nodeFormat.sampleRate
        audioOutputFormat = nodeFormat
        audioEngine.connect(audioEngine.mainMixerNode, to: audioEngine.outputNode, format: nodeFormat)

        applyAudioOutputDevice()
        do {
            try audioEngine.start()
            verifyOutputDevice()
        } catch {
            debugPrint("PlaybackEngine: Failed to restart audio engine: \(error)")
        }
    }

    private func applyAudioOutputDevice() {
        guard let deviceID = audioOutputDeviceID else { return }
        guard let audioUnit = audioEngine.outputNode.audioUnit else { return }
        var outputDeviceID = deviceID
        let status = AudioUnitSetProperty(
            audioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &outputDeviceID,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        if status != noErr {
            debugPrint("PlaybackEngine: Failed to set output device: \(status)")
        }
    }

    private func makeOutputFormat() -> AVAudioFormat {
        let channels = max(1, audioOutputChannelCount)
        let sampleRate = max(8000, audioOutputSampleRate)

        // For > 2 channels, we must use a channel layout
        // kAudioChannelLayoutTag_Unknown works best for multi-output interfaces
        if channels > 2 {
            let layoutTag = kAudioChannelLayoutTag_Unknown | UInt32(channels)
            if let channelLayout = AVAudioChannelLayout(layoutTag: layoutTag) {
                let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channelLayout: channelLayout)
                debugPrint("makeOutputFormat: Created \(channels)-channel format with Unknown layout")
                return format
            }
            debugPrint("WARNING: makeOutputFormat failed to create \(channels)-channel layout")
        }

        // Try to create format with requested parameters, fall back to safe defaults
        if let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: AVAudioChannelCount(channels)) {
            debugPrint("makeOutputFormat: Created \(format.channelCount)-channel standard format")
            return format
        }

        // Fallback: try 48kHz stereo (most universally supported)
        if let fallbackFormat = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2) {
            debugPrint("WARNING: makeOutputFormat failed for \(channels)ch/\(sampleRate)Hz, using 48kHz stereo fallback")
            return fallbackFormat
        }

        // Last resort: try 44.1kHz stereo
        if let lastResort = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2) {
            debugPrint("WARNING: makeOutputFormat using 44.1kHz stereo as last resort")
            return lastResort
        }

        // Final fallback: try 44.1kHz mono (should always work)
        if let monoFormat = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1) {
            debugPrint("CRITICAL: makeOutputFormat using 44.1kHz mono as emergency fallback")
            return monoFormat
        }

        // This should truly never happen - log and return a manually constructed format
        debugPrint("CRITICAL: All standard AVAudioFormat initializers failed - CoreAudio may be corrupted")
        // Construct format directly from AudioStreamBasicDescription as absolute last resort
        var asbd = AudioStreamBasicDescription(
            mSampleRate: 44100,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        // Force unwrap is safe here - we're using known-valid ASBD parameters
        return AVAudioFormat(streamDescription: &asbd)!
    }

    private func updateAudioOutputDeviceSettings() {
        // Remove any existing sample rate listener before changing devices
        removeSampleRateListener()

        if let uid = audioOutputDeviceUID, let deviceID = outputDeviceLookup.deviceForUID(uid) {
            audioOutputDeviceID = deviceID
        } else {
            audioOutputDeviceID = outputDeviceLookup.systemDefault()
            if audioOutputDeviceUID != nil {
                debugPrint("WARNING: Device '\(audioOutputDeviceUID!)' not found, using system default")
            }
        }

        if let deviceID = audioOutputDeviceID {
            let queriedChannels = outputChannelCount(for: deviceID)
            audioOutputChannelCount = max(1, queriedChannels)
            audioOutputSampleRate = outputSampleRate(for: deviceID) ?? audioOutputSampleRate
            debugPrint("updateAudioOutputDeviceSettings: DeviceID=\(deviceID), QueriedChannels=\(queriedChannels), FinalChannels=\(audioOutputChannelCount)")

            // Set up listener for sample rate changes on this device
            setupSampleRateListener(for: deviceID)
        } else {
            audioOutputChannelCount = 2
            audioOutputSampleRate = 48000
            debugPrint("updateAudioOutputDeviceSettings: No device, defaulting to 2 channels")
        }
    }

    /// Sets up a CoreAudio property listener for sample rate changes on the specified device.
    ///
    /// When the device's sample rate changes (e.g., user changes it in Audio MIDI Setup,
    /// or the device switches to match an incoming digital signal), this listener triggers
    /// a reconfiguration of the audio engine to maintain correct playback.
    ///
    /// - Parameter deviceID: The CoreAudio device ID to monitor
    ///
    /// ## Sample Rate Handling
    ///
    /// Sample rate changes must be
    /// detected and handled to prevent:
    /// - Audio playback at wrong speed
    /// - Buffer underruns from mismatched rates
    /// - Timing drift with video
    private func setupSampleRateListener(for deviceID: AudioDeviceID) {
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        sampleRateListenerBlock = { [weak self] _, _ in
            Task { @MainActor in
                guard let self else { return }
                self.handleSampleRateChange()
            }
        }

        let status = AudioObjectAddPropertyListenerBlock(
            deviceID,
            &propertyAddress,
            sampleRateListenerQueue,
            sampleRateListenerBlock!
        )

        if status != noErr {
            debugPrint("PlaybackEngine: Failed to add sample rate listener: \(status)")
        } else {
            debugPrint("PlaybackEngine: Sample rate listener installed for device \(deviceID)")
        }

        // Same moment, same device: start counting missed deadlines.
        #if DEBUG
        overloadMonitor.start(deviceID: deviceID)
        #endif
    }

    /// Removes the sample rate change listener from the current device.
    ///
    /// Must be called before changing devices or during cleanup to prevent
    /// dangling callbacks to deallocated objects.
    private func removeSampleRateListener() {
        guard let deviceID = audioOutputDeviceID,
              let listenerBlock = sampleRateListenerBlock else { return }

        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let status = AudioObjectRemovePropertyListenerBlock(
            deviceID,
            &propertyAddress,
            sampleRateListenerQueue,
            listenerBlock
        )

        if status != noErr {
            debugPrint("PlaybackEngine: Failed to remove sample rate listener: \(status)")
        }

        sampleRateListenerBlock = nil
    }

    /// Handles a sample rate change notification from CoreAudio.
    ///
    /// Queries the new sample rate and reconfigures the audio engine if it differs
    /// from the cached rate. This ensures playback continues at the correct speed
    /// when the device's sample rate changes.
    private func handleSampleRateChange() {
        // Coalesced, not followed report by report. An interface re-locking its
        // clock - on wake, or when a digital source appears - announces the rate
        // several times as it settles, and following each one stopped and
        // restarted the engine, re-opening the device every time. On hardware
        // that mutes its outputs across a clock change that is a burst of
        // clicks, and it arrives exactly when the user is not there to explain
        // it. One reconfiguration, once the reports stop.
        sampleRateSettleTask?.cancel()
        sampleRateSettleTask = Task { [weak self] in
            guard let delay = self?.sampleRateSettleDelay else { return }
            try? await Task.sleep(nanoseconds: UInt64(delay * Double(NSEC_PER_SEC)))
            guard !Task.isCancelled else { return }
            self?.applySettledSampleRate()
        }
    }

    /// Follows the device to the rate it settled on.
    private func applySettledSampleRate() {
        guard let deviceID = audioOutputDeviceID else { return }

        let newSampleRate = outputSampleRate(for: deviceID) ?? audioOutputSampleRate
        guard newSampleRate != audioOutputSampleRate else { return }

        debugPrint("PlaybackEngine: Sample rate changed from \(audioOutputSampleRate) to \(newSampleRate)")
        audioOutputSampleRate = newSampleRate

        // Reconfigure the audio engine with the new sample rate
        reconfigureAudioEngineForOutputChange()
    }

    // MARK: - Holding the Device

    /// How long the device is given to settle before the engine follows it.
    ///
    /// Long enough to cover the several reports an interface makes while
    /// re-locking, short enough that a deliberate rate change in Audio MIDI
    /// Setup still takes effect while the user is looking at it.
    private let sampleRateSettleDelay: TimeInterval = 0.75

    /// How long the engine keeps the device open with nothing playing.
    ///
    /// A minute, rather than releasing on the instant playback stops: a
    /// spotting session stops and starts constantly, and re-opening the
    /// interface between takes would put the click into the working day
    /// instead of taking it out of the morning.
    private let idleDeviceReleaseDelay: TimeInterval = 60

    /// Releases the output device once nothing has played for a while.
    ///
    /// Started when playback stops, cancelled the moment anything needs the
    /// engine again.
    private func scheduleIdleDeviceRelease() {
        idleReleaseTask?.cancel()
        idleReleaseTask = Task { [weak self] in
            guard let delay = self?.idleDeviceReleaseDelay else { return }
            try? await Task.sleep(nanoseconds: UInt64(delay * Double(NSEC_PER_SEC)))
            guard !Task.isCancelled else { return }
            self?.releaseAudioDeviceIfIdle()
        }
    }

    private func cancelIdleDeviceRelease() {
        idleReleaseTask?.cancel()
        idleReleaseTask = nil
    }

    /// Stops the engine, and with it the app's hold on the interface.
    ///
    /// The graph is left connected and `audioOutputFormat` intact, so the next
    /// play restarts rather than rebuilds - the delay is one engine start, not
    /// a reconfiguration.
    ///
    /// - Note: This releases the *engine's* hold. A loaded reel's `AVPlayer`
    ///   keeps its own connection to the device, so a session sitting on a
    ///   parked reel still has one client on the interface.
    private func releaseAudioDeviceIfIdle() {
        idleReleaseTask = nil
        guard !isPlaying, audioEngine.isRunning else { return }

        audioEngine.stop()
        diagnosticLog(.info, .audio, "Audio device released after \(Int(idleDeviceReleaseDelay))s idle")
    }

    // MARK: - System Sleep

    /// Releases the audio device before the system sleeps.
    ///
    /// Called from the app layer, which owns the `NSWorkspace` notification.
    ///
    /// Sleeping while holding an IO proc is what made the interface click on the
    /// following morning's wake: the device went away and came back underneath a
    /// client that never let go, and CoreAudio re-established the IO on hardware
    /// that was still re-locking its clock.
    func prepareForSystemSleep() {
        // Pause first: it schedules an idle release of its own, which this then
        // cancels as redundant - the device is being released here and now.
        if isPlaying { pause() }
        stopAllAudioClips()
        cancelIdleDeviceRelease()
        sampleRateSettleTask?.cancel()

        guard audioEngine.isRunning else { return }
        audioEngine.stop()
        diagnosticLog(.info, .audio, "Audio device released for system sleep")
    }

    /// Re-resolves the audio device after the system wakes.
    ///
    /// The engine is deliberately left stopped - the device is opened again by
    /// the next thing that plays, not by the wake itself.
    ///
    /// Re-resolving matters beyond the click: an `AudioDeviceID` is not stable
    /// across re-enumeration, so the cached one can name a device that no longer
    /// exists. Everything keyed to it - the sample rate listener, the device set
    /// on the output unit - would then be pointed at nothing.
    func resumeAfterSystemWake() {
        updateAudioOutputDeviceSettings()
        diagnosticLog(.info, .audio, "Audio device re-resolved after system wake: \(audioOutputDeviceID ?? 0)")
    }

    private func reconfigureAudioEngineForOutputChange() {
        let wasPlaying = isPlaying
        stopAllAudioClips()
        audioEngine.stop()
        audioEngine.reset()
        audioOutputFormat = nil

        for id in Array(audioPlayers.keys) {
            removeAudioPlayback(id: id)
        }

        if wasPlaying {
            startActiveAudioClips()
        }
    }

    private static func exportAudioLegacy(_ export: AVAssetExportSession) async throws {
        let box = ExportSessionBox(session: export)
        try await withCheckedThrowingContinuation { continuation in
            box.session.exportAsynchronously {
                switch box.session.status {
                case .completed:
                    continuation.resume(returning: ())
                case .failed:
                    continuation.resume(throwing: box.session.error ?? PlaybackEngineError.audioExtractionFailed)
                case .cancelled:
                    continuation.resume(throwing: PlaybackEngineError.audioExtractionFailed)
                case .unknown, .waiting, .exporting:
                    continuation.resume(throwing: PlaybackEngineError.audioExtractionFailed)
                @unknown default:
                    continuation.resume(throwing: PlaybackEngineError.audioExtractionFailed)
                }
            }
        }
    }

    private func deviceID(for uid: String) -> AudioDeviceID? {
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var propertySize: UInt32 = 0
        let status = AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress,
            0,
            nil,
            &propertySize
        )

        guard status == noErr, propertySize > 0 else { return nil }

        let deviceCount = Int(propertySize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = Array(repeating: AudioDeviceID(0), count: deviceCount)

        let fetchStatus = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress,
            0,
            nil,
            &propertySize,
            &deviceIDs
        )

        guard fetchStatus == noErr else { return nil }

        for deviceID in deviceIDs {
            if uid == deviceUID(for: deviceID) {
                return deviceID
            }
        }
        return nil
    }

    private func deviceUID(for deviceID: AudioDeviceID) -> String? {
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var propertySize = UInt32(MemoryLayout<Unmanaged<CFString>>.size)
        var uid: Unmanaged<CFString>?
        let status = AudioObjectGetPropertyData(deviceID, &propertyAddress, 0, nil, &propertySize, &uid)
        guard status == noErr, let uidValue = uid?.takeRetainedValue() else { return nil }
        return uidValue as String
    }

    /// How the engine looks up output devices. Replaceable by a test.
    struct OutputDeviceLookup {
        /// The device with a UID, if it is present.
        var deviceForUID: (String) -> AudioDeviceID?
        /// The system default output device.
        var systemDefault: () -> AudioDeviceID?
    }

    /// The lookup in use. CoreAudio unless a test replaces it.
    lazy var outputDeviceLookup = OutputDeviceLookup(
        deviceForUID: { [unowned self] in self.deviceID(for: $0) },
        systemDefault: { [unowned self] in self.defaultOutputDeviceID() }
    )

    /// How many times the engine has been rebuilt for a different output
    /// device. A test seam.
    private(set) var outputDeviceChangeCount = 0

    /// The device the selection means right now: the chosen one if it is
    /// present, otherwise the system default.
    private func resolveOutputDeviceID() -> AudioDeviceID? {
        if let uid = audioOutputDeviceUID, let chosen = outputDeviceLookup.deviceForUID(uid) {
            return chosen
        }
        return outputDeviceLookup.systemDefault()
    }

    /// Follows the device list or the system default having changed.
    ///
    /// The engine pinned whichever device was default when it was configured,
    /// so with "System Default" selected a changed default - or the unplugging
    /// of the device it had pinned - was not followed until wake or a manual
    /// choice. A chosen device that disappears resolves to the default, and
    /// resolves back to itself when it returns.
    ///
    /// Does nothing when the selection still means the same device: a rebuild
    /// stops the engine and re-opens the interface, which is not free, and the
    /// list changes for reasons that have nothing to do with the output.
    func outputDevicesDidChange() {
        guard resolveOutputDeviceID() != audioOutputDeviceID else { return }
        outputDeviceChangeCount += 1
        diagnosticLog(.info, .audio, "Output device changed under the selection; reconfiguring")
        updateAudioOutputDeviceSettings()
        reconfigureAudioEngineForOutputChange()
    }

    private func defaultOutputDeviceID() -> AudioDeviceID? {
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(0)
        var propertySize = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress,
            0,
            nil,
            &propertySize,
            &deviceID
        )
        return status == noErr ? deviceID : nil
    }

    private func outputChannelCount(for deviceID: AudioDeviceID) -> Int {
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )

        var propertySize: UInt32 = 0
        let status = AudioObjectGetPropertyDataSize(deviceID, &propertyAddress, 0, nil, &propertySize)
        guard status == noErr, propertySize > 0 else { return 0 }

        let bufferListPointer = UnsafeMutableRawPointer.allocate(
            byteCount: Int(propertySize),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { bufferListPointer.deallocate() }

        let result = AudioObjectGetPropertyData(deviceID, &propertyAddress, 0, nil, &propertySize, bufferListPointer)
        guard result == noErr else { return 0 }

        let audioBufferList = bufferListPointer.assumingMemoryBound(to: AudioBufferList.self)
        let buffers = UnsafeMutableAudioBufferListPointer(audioBufferList)
        return buffers.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private func outputSampleRate(for deviceID: AudioDeviceID) -> Double? {
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var sampleRate = Float64(0)
        var propertySize = UInt32(MemoryLayout<Float64>.size)
        let status = AudioObjectGetPropertyData(deviceID, &propertyAddress, 0, nil, &propertySize, &sampleRate)
        return status == noErr ? sampleRate : nil
    }

    // MARK: - Private Methods - Time Observation

    /// Setup time observer for current player
    private func setupTimeObserver() {
        guard let player = currentPlayer else { return }

        // Use a standard video timescale (600 is common for 24/30/60fps content)
        // Observer fires once per frame at the timeline's frame rate
        let interval = CMTime(seconds: 1.0 / frameRate.fps, preferredTimescale: 600)

        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] _ in
            guard let self else { return }
            MainActor.assumeIsolated {
                self.handleTimeUpdate()
            }
        }
    }

    /// Remove time observer
    private func removeTimeObserver() {
        if let observer = timeObserver {
            currentPlayer?.removeTimeObserver(observer)
            timeObserver = nil
        }
    }

    /// Frame counter for throttled audio sync
    private var lastAudioSyncFrame: Int = -1

    /// Handle periodic time update
    ///
    /// IMPORTANT: This fires at frame rate (24-60 fps). Keep it minimal to avoid stuttering.
    /// Do NOT manipulate player.rate or seek frequently - that causes micro-stalls.
    private func handleTimeUpdate() {
        guard !isSeeking, let reel = activeReel, let player = currentPlayer else { return }

        // In MTC sync mode, let video play naturally while correcting drift at
        // the user-configured frame threshold. Corrections are rate-limited to
        // avoid repeated seeks while a decoder is settling.
        if isMTCSynced {
            // Correct only against timecode that is still arriving.
            //
            // This is what made stopping stutter. When the DAW stops, MTC stops,
            // and the receiver spends `dropOutFrames` freewheeling before it
            // reports idle - 10 frames, 417ms at 24fps. Through all of it
            // `isMTCSynced` stays true and `isPlaying` stays true, so picture
            // kept rolling while `mtcTargetFrame` sat frozen on the last frame
            // received. Drift grew past the threshold, this seeked *backwards*
            // to that frozen frame and resumed, picture ran ahead again, and it
            // seeked back again - replaying the same short stretch until idle
            // finally arrived.
            //
            // Freewheeling means "ride it out", not "snap back to a position the
            // DAW has left".
            //
            // But riding it out cannot mean free-running either. Traced against a
            // DAW, picture ran 285ms past the stop - seven frames - before idle
            // was declared, and the settle then snapped those seven frames back.
            // That snap was the stutter: the overshoot was being corrected
            // instead of prevented.
            //
            // So picture is *held* once timecode goes quiet, and released the
            // moment it returns - see ``holdForTimecodeDropout()``. Quiet used
            // to be inferred here, from how long ago `syncToMTC` last ran.
            // That measures main-queue delivery, not the transport: on the
            // first play after a drop the main thread is busy scheduling
            // audio and drawing waveforms, delivery stalled past the window
            // with the DAW rolling, and picture was parked, released 315ms
            // later and dragged six frames forward by a drift seek. The
            // receiver measures the real gap on its own queue and reports it
            // as `.freewheeling`; that is the signal now.
            let mtcAge = Date().timeIntervalSince(lastMTCArrival)
            guard mtcAge < Self.mtcStaleAfter else { return }

            // Use integer arithmetic to avoid floating-point drift over time.
            // Frame = time * fps = (value/timescale) * (num/denom) = (value * num) / (timescale * denom)
            let playerTime = player.currentTime()
            let sourceFrame = Int(
                Int64(playerTime.value) * Int64(reel.sourceFrameRate.rationalNumerator) /
                (Int64(playerTime.timescale) * Int64(reel.sourceFrameRate.rationalDenominator))
            )
            let videoFrame = (sourceFrame - reel.sourceStartFrame) + reel.timelineStartFrame

            let absDrift = abs(videoFrame - mtcTargetFrame)
            let driftThreshold = max(1, AppSettings.shared.syncDriftThreshold)
            let now = Date()
            let canResync = now.timeIntervalSince(lastMTCResyncTime) >= minimumMTCResyncInterval

            if absDrift > driftThreshold && canResync && !isSeekingVideo {
                syncTrace("DRIFT CORRECT: video=\(videoFrame) target=\(mtcTargetFrame) drift=\(absDrift) threshold=\(driftThreshold)")
                lastMTCResyncTime = now
                seekWithinReel(reel, timelineFrame: mtcTargetFrame, resumeAfterSeek: true) {}
            }

            // Audio shares the chase position instead of free-running forever
            // from its initial lock. `syncAudioPlayer` only reschedules beyond
            // its 200ms rolling threshold, so this once-per-second check is
            // cheap when aligned and repairs genuine long-take drift.
            let framesSinceLastAudioSync = abs(currentFrame - lastAudioSyncFrame)
            if framesSinceLastAudioSync >= Self.audioSyncIntervalFrames || lastAudioSyncFrame < 0 {
                syncAudioClips()
                lastAudioSyncFrame = currentFrame
            }

            #if DEBUG
            // Frame-by-frame ground truth for what picture actually does, so the
            // stop transition can be read instead of inferred. Only logs on
            // change, so a parked picture costs one line, not one per frame.
            if videoFrame != traceLastVideoFrame {
                syncTrace("pic \(videoFrame) | mtc \(mtcTargetFrame) | rate \(currentPlayer?.rate ?? -1) | parked \(isPictureParked)")
            }

            // Kept out of release entirely: `handleTimeUpdate` fires at frame
            // rate, and measurement scaffolding has no business there.
            if let started = tracePlayStart, videoFrame != traceLastVideoFrame {
                syncTrace("first picture movement \(Int(Date().timeIntervalSince(started) * 1000))ms after play()")
                tracePlayStart = nil
            }
            traceLastVideoFrame = videoFrame
            #endif
            return
        }

        // Not in MTC mode - video position drives timeline position
        // Use integer arithmetic to avoid floating-point drift over time.
        let playerTime = player.currentTime()
        let sourceFrame = Int(
            Int64(playerTime.value) * Int64(reel.sourceFrameRate.rationalNumerator) /
            (Int64(playerTime.timescale) * Int64(reel.sourceFrameRate.rationalDenominator))
        )
        let videoFrame = (sourceFrame - reel.sourceStartFrame) + reel.timelineStartFrame

        // Only while rolling. Stopped, the transport's own frame is the truth:
        // it was put there by an exact seek or a typed position, whereas this
        // re-derives it from the player's clock, which is quantised to the
        // item's timescale. A parked frame at 23.976 lands 0.07 ticks below its
        // boundary in a 600 timescale, so truncation reports the frame before -
        // the readout would drift a frame behind the picture every time the
        // transport stopped.
        if videoFrame != currentFrame, isPlaying {
            let previousFrame = currentFrame
            currentFrame = max(0, videoFrame)
            updateCurrentTimecode()

            // Notify TransportActor of frame update
            if let onFrameUpdate = onFrameUpdate {
                Task { await onFrameUpdate(currentFrame) }
            }

            // Check for reel boundary
            if currentFrame >= reel.timelineEndFrame {
                handleReelEnd()
            }

            // Check for preload
            checkPreload()

            // Throttle audio sync - only sync every ~30 frames to reduce load
            let framesSinceLastSync = abs(currentFrame - lastAudioSyncFrame)
            let isSignificantJump = abs(currentFrame - previousFrame) > 5
            if framesSinceLastSync >= Self.audioSyncIntervalFrames || isSignificantJump || lastAudioSyncFrame < 0 {
                syncAudioClips()
                lastAudioSyncFrame = currentFrame
            }
        }
    }

    /// Handle reaching end of current reel
    private func handleReelEnd() {
        guard let currentReel = activeReel else { return }

        // Check if there's a next reel
        if let nextReel = timeline.sortedVideoReels.first(where: {
            $0.timelineStartFrame == currentReel.timelineEndFrame
        }) {
            // Seamless transition to next reel
            if preloadingReelId == nextReel.id, preloadPlayer != nil {
                switchToPreloadedPlayer(nextReel)
            } else {
                // Need to load the next reel
                Task {
                    do {
                        try await loadReel(nextReel)
                    } catch {
                        debugPrint("PlaybackEngine.handleReelEnd: Failed to load next reel '\(nextReel.sourceURL.lastPathComponent)': \(error)")
                    }
                    if isPlaying {
                        currentPlayer?.play()
                    }
                    resumeClockOnOfflineReel()
                }
            }
        } else {
            // Entering a gap
            isInGap = true
            activeReel = nil
            currentPlayer?.pause()

            if isPlaying {
                startGapPlayback()
            }
        }
    }

    /// Update current timecode from frame
    private func updateCurrentTimecode() {
        currentTimecode = timeline.config.timecode(at: currentFrame)
    }

    private func performPendingSeekIfNeeded() {
        guard !isSeeking, let targetFrame = pendingSeekFrame else { return }
        pendingSeekFrame = nil

        let wasPlaying = isPlaying
        if wasPlaying {
            currentPlayer?.pause()
            stopGapPlayback()
            stopAllAudioClips()
        }

        isSeeking = true

        performSeek(to: targetFrame) { [weak self] in
            guard let self else { return }
            self.isSeeking = false

            if self.pendingSeekFrame != nil {
                self.performPendingSeekIfNeeded()
                return
            }

            // `shouldMediaRoll`, not `isPlaying`: a locate parks picture and
            // then seeks to the located frame, and under MTC `isPlaying` is
            // still true throughout. Resuming here on `isPlaying` alone undid
            // the park - traced as `rate 1.0 | parked true`, picture rolling
            // on from the locate point until the receiver declared idle. That
            // was the rewind-then-replay on every stop.
            if wasPlaying, self.shouldMediaRoll {
                if self.isInGap {
                    self.startGapPlayback()
                } else if self.isRollingOfflineReel {
                    self.resumeClockOnOfflineReel()
                } else {
                    self.currentPlayer?.play()
                }
            }

            self.syncAudioClips()
        }
    }

    private func performSeek(to frame: Int, completion: @escaping () -> Void) {
        if let reel = timeline.videoReel(at: frame) {
            isInGap = false
            activeReel = reel

            if reel.id != currentReelId {
                Task { [weak self] in
                    guard let self else { return }
                    do {
                        try await self.loadReel(reel)
                    } catch {
                        debugPrint("PlaybackEngine.seek: Failed to load reel '\(reel.sourceURL.lastPathComponent)': \(error)")
                    }
                    self.seekWithinReel(reel, timelineFrame: frame, resumeAfterSeek: false, completion: completion)
                }
            } else {
                seekWithinReel(reel, timelineFrame: frame, resumeAfterSeek: false, completion: completion)
            }
        } else {
            isInGap = true
            activeReel = nil
            currentPlayer?.pause()
            completion()
        }
    }

    /// How the timeline currently says its loaded clips should sound.
    ///
    /// Gain and routing only. Clip positions, lane order and timeline length are
    /// deliberately absent: those change which clips are *loaded*, which is
    /// ``syncAudioClips()``'s job on the periodic path, and folding them in here
    /// would re-walk the audio graph on every clip drag.
    private struct MixState: Equatable {

        /// One lane's contribution, in timeline order.
        struct LaneMix: Equatable {
            let id: UUID
            let isMuted: Bool
            let isSolo: Bool
            let isOutputDisabled: Bool
            let volume: Float
            let outputMappingId: UUID?
            let outputChannelOffset: Int
            let outputChannelCount: Int
            let clips: [ClipMix]
            /// So a committed automation edit - or removing the last
            /// envelope - is diffed here like any other mixer change and
            /// reaches ``applyMixToLoadedPlayers()`` immediately, at the
            /// current playhead, rather than waiting for the next throttled
            /// sync (plan §3.4).
            ///
            /// This is the *effective* envelope - `nil` unless the lane is
            /// standalone - and not the stored one: a lane that becomes
            /// linked keeps its stored envelope but stops being automated,
            /// and diffing the stored value would call that "no change" and
            /// leave a loaded player holding the last attenuation.
            let effectiveAutomation: VolumeAutomation?
        }

        /// The part of a clip that decides how loud it is.
        struct ClipMix: Equatable {
            let id: UUID
            let isMuted: Bool
            let volume: Float
        }

        let lanes: [LaneMix]

        init(_ timeline: Timeline) {
            let standaloneIds = Set(timeline.standaloneAudioLanes.map(\.id))
            lanes = timeline.audioLanes.map { lane in
                LaneMix(
                    id: lane.id,
                    isMuted: lane.isMuted,
                    isSolo: lane.isSolo,
                    isOutputDisabled: lane.isOutputDisabled,
                    volume: lane.volume,
                    outputMappingId: lane.outputMappingId,
                    outputChannelOffset: lane.outputChannelOffset,
                    outputChannelCount: lane.outputChannelCount,
                    clips: lane.clips.map {
                        ClipMix(id: $0.id, isMuted: $0.isMuted, volume: $0.volume)
                    },
                    effectiveAutomation: standaloneIds.contains(lane.id) ? lane.automation : nil
                )
            }
        }
    }

    /// The mix as of the last timeline change, so the next one can be compared.
    ///
    /// `nil` until the first change after `init`, which seeds it without
    /// applying anything - there is no audio graph to walk yet.
    private var lastMixState: MixState?

    /// Update timeline properties when timeline changes
    private func updateTimelineProperties() {
        durationFrames = timeline.config.durationFrames
        hasContent = !timeline.videoReels.isEmpty || timeline.audioLanes.contains { !$0.clips.isEmpty }
        currentTimecode = timeline.config.timecode(at: currentFrame)
        isInGap = timeline.videoReel(at: currentFrame) == nil
        if isInGap && timeline.videoReels.isEmpty {
            activeReel = nil
        }

        // Mute and solo have to be heard now, not at the next scheduled sync.
        //
        // `handleTimeUpdate` reconciles audio every 30 frames - a deliberate
        // throttle, because it runs at frame rate and rebuilding players on
        // every tick stutters playback. But it was also the *only* thing that
        // noticed a solo: the toggle reached this engine immediately and then
        // sat here until the throttle came round, so pressing S was heard up to
        // 30 frames - well over a second - later.
        //
        // The throttle is right for playback advancing and wrong for a user
        // pressing a button, so a mixer change skips it. Applying the mix
        // reschedules nothing, so this stays cheap even under a dragged fader.
        //
        // The gain table is rebuilt first, before the `MixState` diff below:
        // `applyMixToLoadedPlayers()` reads gains through `playbackGain(for:lane:)`,
        // which reads `automationGains`, so an automation edit must be in the
        // table *before* that call runs or it would apply the previous gain
        // for one more pass.
        automationGains = AutomationGainTable(timeline: timeline)

        let mix = MixState(timeline)
        defer { lastMixState = mix }
        if let lastMixState, lastMixState != mix {
            applyMixToLoadedPlayers()
        }

        // Clean up asset cache for removed reels
        let currentReelIds = Set(timeline.videoReels.map(\.id))
        for reelId in Array(assetCache.keys) where !currentReelIds.contains(reelId) {
            assetCache.removeValue(forKey: reelId)
        }

        // Before the retry below: that clears `currentReelId` and starts its own
        // load, so running second would start a duplicate.
        loadReelUnderRestingPlayhead()
        retryOfflineReelIfSourceChanged()
        removeAudioPlayersNotInTimeline()
        revalidateAudioStarts()
    }

    /// Loads the reel under a parked playhead when a timeline change put it there.
    ///
    /// Moving the playhead loads the reel it lands on; a timeline edit that moves
    /// a reel under a playhead that stays put - a first import snapping to the
    /// timeline start - did not, and the viewer stayed black until the next seek.
    /// This takes the same path a seek does, which already coalesces repeats.
    ///
    /// Not while playing: the gap clock and MTC sync pick up reels themselves.
    /// Not during `init`, where `lastMixState` is still `nil` and no caller is
    /// waiting on a picture. A reel that failed to load is not retried here:
    /// ``takeReelOffline(_:codecName:)`` leaves its id in ``currentReelId``.
    private func loadReelUnderRestingPlayhead() {
        guard lastMixState != nil, !isPlaying,
              let reel = timeline.videoReel(at: currentFrame),
              reel.id != currentReelId else { return }
        pendingSeekFrame = currentFrame
        performPendingSeekIfNeeded()
    }

    /// Lets a reel that failed to load try again once the timeline no longer
    /// points at the file that failed.
    ///
    /// Relinking keeps the reel's id and changes its `sourceURL`; the
    /// `currentReelId` check that stops a failed load being retried on every
    /// frame would block it for good. So a changed source clears the failure and,
    /// if the reel is under the playhead, loads it once. That load fails again, and
    /// goes back offline, if the new file is no better. A reel that has left the
    /// timeline altogether - another project was opened - just has its offline
    /// state dropped. Nothing here repeats on a timer.
    private func retryOfflineReelIfSourceChanged() {
        guard offlineReelName != nil, currentPlayer == nil,
              let failedId = currentReelId else { return }

        guard let reel = timeline.videoReels.first(where: { $0.id == failedId }) else {
            offlineReelName = nil
            offlineReelSourceURL = nil
            unplayableCodecName = nil
            currentReelId = nil
            if activeReel?.id == failedId { activeReel = nil }
            return
        }
        guard reel.sourceURL != offlineReelSourceURL else { return }

        currentReelId = nil
        offlineReelName = nil
        offlineReelSourceURL = nil
        unplayableCodecName = nil
        assetCache.removeValue(forKey: failedId)
        if activeReel?.id == failedId { stopGapPlayback() }
        guard timeline.videoReel(at: currentFrame)?.id == failedId else { return }

        let resume = isPlaying
        Task { [weak self] in
            guard let self else { return }
            try? await self.loadReel(reel)
            self.seekWithinReel(reel, timelineFrame: self.currentFrame, resumeAfterSeek: resume) {}
            self.resumeClockOnOfflineReel()
        }
    }

    /// Stops and detaches the audio players whose clips are no longer in the
    /// timeline.
    ///
    /// ``syncAudioClips()`` already drops players that are not under the
    /// playhead, but it runs from the playback clock, and replacing the timeline
    /// - opening another project - can leave nothing to drive that clock. The old
    /// project's audio would then play on under the new one.
    private func removeAudioPlayersNotInTimeline() {
        let clipIds = Set(timeline.audioLanes.flatMap { $0.clips.map(\.id) })
        for id in Array(audioPlayers.keys) where !clipIds.contains(id) {
            removeAudioPlayback(id: id)
        }
    }

    // MARK: - Cleanup

    /// Cleans up all resources before deallocation.
    ///
    /// Stops all playback, releases audio engine resources, clears caches,
    /// removes CoreAudio property listeners, and deletes temporary audio extraction files.
    ///
    /// - Important: Call this method before the engine is deallocated to ensure
    ///   proper resource cleanup. The `deinit` cannot access `@MainActor` properties.
    func cleanup() {
        // Stop gap timer
        gapTimer?.invalidate()
        gapTimer = nil

        // Remove time observer from player
        if let observer = timeObserver, let player = currentPlayer {
            player.removeTimeObserver(observer)
        }
        timeObserver = nil

        // Remove meter tap
        removeMeterTap()
        isMeteringEnabled = false

        // Remove sample rate change listener before releasing audio engine
        removeSampleRateListener()

        #if DEBUG
        overloadMonitor.stop()
        #endif

        // Stop and clean up audio engine
        audioEngine.stop()

        // Clear caches. Nothing is extracted to disk any more, so there are no
        // temporary files to delete alongside them.
        assetCache.removeAll()
        audioPlayers.removeAll()
        failedClipCooldowns.removeAll()

        // Logged because "did teardown actually run?" is the question a CoreAudio
        // investigation starts with, and for a long time the answer here was no -
        // this method had no callers at all.
        diagnosticLog(.info, .playback, "Audio engine released on teardown")
    }

    /// Releases everything that belongs to the project being closed.
    ///
    /// ## Why replacing the timeline is not enough
    ///
    /// ``updateTimelineProperties()`` reconciles the engine with a new timeline
    /// by dropping what no longer matches, and the one thing it drops on an
    /// empty timeline is ``activeReel``. The player is not among them. So a new
    /// or opened project inherited the previous project's `AVPlayer`, still
    /// holding its movie open and still showing its paused frame - the video
    /// view draws `currentPlayer` the moment the timeline has content, which is
    /// before the first reel of the new project has finished loading.
    ///
    /// Call this *before* assigning the new ``timeline``, so the old one is
    /// still there for anything that reads it on the way out.
    ///
    /// ## What it leaves alone
    ///
    /// The audio engine, output device, meter tap and sample-rate listener live
    /// as long as the app does; ``cleanup()`` is the teardown that releases
    /// them. ``transportOverride`` is untouched unless asked for: opening a
    /// project never set it, while a *new* project always has, because
    /// ``stop()`` was what reset playback there.
    ///
    /// - Parameter holdTransport: When `true`, sets ``transportOverride`` as
    ///   `stop()` does, so MTC cannot auto-play the new project until the user
    ///   plays or sync restarts. Defaults to `false`.
    func unloadProject(holdTransport: Bool = false) {
        // Anything still in flight for the old project is now stale.
        projectGeneration += 1
        preloadTask?.cancel()
        preloadTask = nil

        // Gap clock first: it advances `currentFrame` and would race the reset.
        stopGapPlayback()

        // The observer is registered on the player being released, so it has to
        // come off before the player goes.
        removeTimeObserver()
        currentPlayer?.pause()
        currentPlayer = nil
        preloadPlayer?.pause()
        preloadPlayer = nil
        preloadingReelId = nil
        currentReelId = nil
        activeReel = nil
        assetCache.removeAll()

        unplayableCodecName = nil
        offlineReelName = nil
        offlineReelSourceURL = nil
        loggedOfflineKeys.removeAll()

        // Seek, park and locate state describes a position in the old project.
        resetSeekState()
        isSeekingVideo = false
        pendingVideoSeek = nil
        isPictureParked = false
        parkedAtFrame = 0
        advancesWhileParked = 0
        rollEvidence = nil
        pairingBeforePark = nil
        hasScheduledChaseLock = false
        cancelPrerollStart()
        chasePairing = nil
        gapPairing = nil
        mtcLoadingReelId = nil
        pendingLocateFrame = nil
        mtcTargetFrame = 0
        hasPrerolled = false
        lastAudioSyncFrame = -1

        // Audio players are keyed by the old project's clip ids. Removed before
        // `currentFrame` moves, because that assignment reconciles automation
        // gain against whatever players are still attached.
        stopAllAudioClips()
        for id in Array(audioPlayers.keys) {
            removeAudioPlayback(id: id)
        }
        audioLoadTokens.removeAll()
        failedClipCooldowns.removeAll()

        isPlaying = false
        isInGap = false
        currentFrame = 0
        if holdTransport { transportOverride = true }

        // The transport follows the playhead, and it was at the old project's.
        if let onFrameUpdate = onFrameUpdate {
            Task { await onFrameUpdate(currentFrame) }
        }

        // pause() arranged this for the old New Project path; with nothing left
        // playing, the audio device should be let go after the usual delay.
        scheduleIdleDeviceRelease()

        diagnosticLog(.info, .playback, "Project unloaded: players, caches and transport state released")
    }

    deinit {
        // Note: MainActor-isolated properties cannot be accessed in deinit.
        // The cleanup() method should be called before deallocation.
        // The audio engine and timer will be cleaned up automatically when released.
    }
}

// MARK: - Pre-roll Hold

/// A reel held on its first frame while timecode pre-rolls into it.
struct PrerollHold: Equatable {
    /// The reel being rolled into, which is the one in the player.
    let reelId: UUID
    /// Timeline frame where that reel's picture begins.
    let startFrame: Int
    /// Unclamped timeline frame where the pre-roll began.
    ///
    /// Timecode between this and ``startFrame`` is the transport rolling
    /// towards the reel; anything earlier is a fresh locate.
    let lockFrame: Int
    /// Whether the reel's scheduled start has been handed to the player.
    ///
    /// The start is issued a moment before the reel is reached and its token
    /// is spent then, so "no token" alone does not mean nothing was scheduled.
    var hasIssuedStart = false
}

// MARK: - Errors

/// Errors that can occur during playback operations.
enum PlaybackEngineError: LocalizedError {
    /// The video asset cannot be played (corrupt or unsupported format).
    case notPlayable

    /// The requested video reel was not found in the timeline.
    case reelNotFound

    /// Seek operation failed to complete.
    case seekFailed

    /// No audio track exists at the specified index.
    case noAudioTrack

    /// Failed to extract audio from a video file to a temporary file.
    case audioExtractionFailed

    /// Failed to instantiate an Audio Unit (e.g., MatrixMixer).
    case audioUnitInstantiationFailed

    var errorDescription: String? {
        switch self {
        case .notPlayable:
            return "The video file cannot be played."
        case .reelNotFound:
            return "The video reel could not be found."
        case .seekFailed:
            return "Failed to seek to the specified position."
        case .noAudioTrack:
            return "No audio track was found."
        case .audioExtractionFailed:
            return "Failed to extract audio from the source."
        case .audioUnitInstantiationFailed:
            return "Failed to create audio routing unit."
        }
    }
}

// MARK: - Meter Level Store

/// The handover point between the render thread and the interface.
///
/// A render callback may not allocate, and it may not wait on anything that
/// could be held for an unbounded time. It can, however, take an uncontended
/// lock around two float stores - so the audio thread writes here and the main
/// actor reads on a timer, rather than the audio thread starting a task per
/// buffer.
///
/// `os_unfair_lock` rather than a `DispatchQueue` or an `NSLock`: no allocation,
/// no priority inversion of the kind a dispatch queue can introduce, and the
/// critical section is two assignments long.
///
/// Not `Sendable`-checked by the compiler - the lock is the guarantee.
final class MeterLevelStore: @unchecked Sendable {
    private var lock = os_unfair_lock()
    private var left: Float = 0
    private var right: Float = 0

    /// Record the newest measurement. Safe to call from a render callback.
    func store(left newLeft: Float, right newRight: Float) {
        os_unfair_lock_lock(&lock)
        left = newLeft
        right = newRight
        os_unfair_lock_unlock(&lock)
    }

    /// Read the newest measurement.
    ///
    /// Deliberately does *not* clear it: a meter that read zero whenever the
    /// timer happened to tick between buffers would flicker. Decay is the
    /// reader's job.
    func take() -> (left: Float, right: Float) {
        os_unfair_lock_lock(&lock)
        let values = (left, right)
        os_unfair_lock_unlock(&lock)
        return values
    }

    func reset() {
        store(left: 0, right: 0)
    }
}

#if DEBUG
// MARK: - Processor Overload Monitor

/// Counts the overloads CoreAudio reports on an output device.
///
/// ## Why this exists
///
/// An overload is a missed IO deadline. The system-wide symptom being chased is
/// `coreaudiod` growing without bound on *queued overload reports* - 92% of its
/// memory in one 2.8 GB sample - at a measured ~82 reports/sec against a device
/// running 93.75 IO cycles/sec. Nearly every cycle is late. Until now that was
/// only visible by reading `coreaudiod`'s heap hours later; this makes it a live
/// number, and answers the question that matters: does *this* engine cause
/// overloads, or does it merely play through someone else's?
///
/// ## Why the counter is a bare pointer
///
/// `kAudioDeviceProcessorOverload` is one of exactly two properties CoreAudio
/// dispatches **synchronously from the IO context** - the header says so:
///
/// > All listener blocks will be dispatched asynchronously save for those
/// > dispatched from the IO context (of which `kAudioDevicePropertyDeviceIsRunning`
/// > and `kAudioDeviceProcessorOverload` are the only examples) which will be
/// > dispatched synchronously.
///
/// So this block runs **on the render thread**, up to ~82 times a second here.
/// Anything it does must be real-time safe, which rules out the obvious
/// implementations: no `Task`, no logging, no `self` - a weak load alone takes
/// the runtime's side-table lock. It increments one `Int64` through a pointer
/// and returns. Instrumenting this the naive way would add 82 hazards per second
/// to the very thread under investigation.
///
/// It takes **no lock either**, which is a stricter rule than the meter tap
/// follows: `MeterLevelStore` (above) does take an `os_unfair_lock` per buffer.
/// That is a deliberate difference, not an inconsistency. The meter's lock is
/// uncontended in practice and guards two `Float`s that must be written
/// together, so the trade buys atomicity for a pair. Here there is a single
/// `Int64` and a rate that tolerates a lost increment, so a lock would buy
/// nothing and `os_unfair_lock` is not documented as real-time safe - it can
/// still invert priority against a lower-priority thread holding it. When the
/// cheaper option is also the safer one, take it.
///
/// The count is deliberately **not** atomic. There is one writer and one reader,
/// the value is used to compute a rate, and a lost increment is worth less than a
/// lock on the render thread.
final class ProcessorOverloadMonitor {

    /// Where the render thread writes. Heap-allocated once, so the listener block
    /// captures a trivial value and touches no reference counting.
    private let counter: UnsafeMutablePointer<Int64>

    private var listenerBlock: AudioObjectPropertyListenerBlock?
    private var deviceID: AudioDeviceID?
    private var reportTimer: Timer?
    private var lastReportedCount: Int64 = 0
    private var lastReportDate = Date()

    /// How often the accumulated count is turned into a rate and logged.
    ///
    /// Five seconds, not per overload: at the observed rate, logging each one
    /// would put 82 log writes a second into the report and tell you nothing the
    /// rate does not.
    private let reportInterval: TimeInterval = 5

    /// Listener callbacks arrive on the IO thread regardless of this queue, but a
    /// queue is required to register, and it is retained until removal.
    private let listenerQueue = DispatchQueue(label: "com.projector.overloadmonitor")

    init() {
        counter = UnsafeMutablePointer<Int64>.allocate(capacity: 1)
        counter.initialize(to: 0)
    }

    deinit {
        stop()

        // The counter is deliberately **never freed**.
        //
        // `AudioObjectRemovePropertyListenerBlock` is documented to stop future
        // dispatches; nothing documents that it waits for an invocation already
        // running. This listener fires from the IO thread, so an overload arriving
        // at the same moment as `stop()` could be inside `counter.pointee += 1`
        // while this deinit continues - and freeing the page under it would be a
        // use-after-free on the render thread, the worst possible place for one.
        //
        // The cost of not freeing is eight bytes for the life of the process, in
        // Debug builds only. That is a better trade than depending on a guarantee
        // Apple does not give, and it removes the question rather than answering
        // it.
    }

    /// Begin counting overloads on a device.
    ///
    /// - Parameter deviceID: The output device in use. Passing a different device
    ///   moves the listener; passing the same one is a no-op.
    func start(deviceID newDeviceID: AudioDeviceID) {
        guard deviceID != newDeviceID else { return }
        stop()

        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDeviceProcessorOverload,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        // Captures `counter` - a pointer, copied by value - and nothing else.
        let counter = self.counter
        let block: AudioObjectPropertyListenerBlock = { _, _ in
            counter.pointee += 1
        }

        let status = AudioObjectAddPropertyListenerBlock(
            newDeviceID,
            &propertyAddress,
            listenerQueue,
            block
        )

        guard status == noErr else {
            diagnosticLog(.warning, .playback, "Overload monitor could not attach to device \(newDeviceID): \(status)")
            return
        }

        listenerBlock = block
        deviceID = newDeviceID
        counter.pointee = 0
        lastReportedCount = 0
        lastReportDate = Date()
        startReporting()

        diagnosticLog(.info, .playback, "Overload monitor watching device \(newDeviceID)")
    }

    /// Stop counting and hand the listener back.
    func stop() {
        reportTimer?.invalidate()
        reportTimer = nil

        guard let deviceID, let listenerBlock else { return }

        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDeviceProcessorOverload,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        AudioObjectRemovePropertyListenerBlock(
            deviceID,
            &propertyAddress,
            listenerQueue,
            listenerBlock
        )

        self.listenerBlock = nil
        self.deviceID = nil
    }

    private func startReporting() {
        let timer = Timer.scheduledTimer(withTimeInterval: reportInterval, repeats: true) { [weak self] _ in
            self?.report()
        }
        RunLoop.main.add(timer, forMode: .common)
        reportTimer = timer
    }

    /// Turn the count into a rate. Silent while nothing is overloading, so the
    /// report reads as a signal rather than a heartbeat.
    private func report() {
        let total = counter.pointee
        let since = lastReportedCount
        lastReportedCount = total

        let now = Date()
        let elapsed = now.timeIntervalSince(lastReportDate)
        lastReportDate = now

        let delta = total - since
        guard delta > 0, elapsed > 0 else { return }

        let rate = Double(delta) / elapsed
        diagnosticLog(
            .warning, .playback,
            String(
                format: "Audio overloads: %.1f/sec (%lld in %.1fs, %lld total) on device %u",
                rate, delta, elapsed, total, deviceID ?? 0
            )
        )
    }
}
#endif
