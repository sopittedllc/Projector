//
//  OptimizationViewModel.swift
//  Projector
//
//  ViewModel bridging OptimizationSheetView to MediaOptimizationService.
//

import Foundation
import Combine

// MARK: - OptimizationViewModel

/// ViewModel for the media optimization sheet.
///
/// Manages the optimization workflow:
/// 1. Analysis: Scan files and estimate savings
/// 2. Configuration: User chooses options
/// 3. Optimization: Transcode with progress reporting
/// 4. Verification: Show preserved frame rates and sample rates
@MainActor
final class OptimizationViewModel: ObservableObject {

    // MARK: - State

    /// Current state of the optimization workflow
    enum State: Equatable {
        case idle
        case analyzing
        case ready
        case optimizing
        case complete
        case error(String)
    }

    // MARK: - Published Properties

    /// Current workflow state
    @Published public private(set) var state: State = .idle

    /// Analysis results (available when state == .ready)
    @Published public private(set) var analysisResult: ProjectAnalysisResult = .empty

    /// Current optimization progress (available when state == .optimizing)
    @Published public private(set) var progress: OptimizationProgress?

    /// Optimization result (available when state == .complete)
    @Published public private(set) var result: OptimizationResult?

    /// Time when optimization started (for time remaining calculation)
    private var optimizationStartTime: Date?

    /// Whether to show the cleanup dialog after optimization completes
    @Published public var showCleanupDialog: Bool = false

    /// Selected cleanup action (nil = keep originals, which is default)
    @Published public var cleanupAction: CleanupAction? = nil

    /// Cleanup action options
    enum CleanupAction {
        case deleteOriginals
        case moveToRawFolder
    }


    /// IDs of items selected for optimization
    @Published public var selectedItemIds: Set<UUID> = []

    /// Whether imported media is still being copied into the project.
    ///
    /// Optimizing waits: an item mid-copy still names the user's original on an
    /// outside drive, and optimizing it could move or trash that file.
    @Published public private(set) var isMediaCopying = false

    // MARK: - Dependencies

    private let service: MediaOptimizationServiceProtocol
    private let mediaLibrary: ProjectMediaLibrary
    private let timelineManager: TimelineManager?

    /// The project document (observed for fileURL changes after save)
    /// Note: Not weak because we need it to persist for the lifetime of the ViewModel
    private let projectDocument: ProjectDocument

    private var optimizationTask: Task<Void, Never>?

    private var copyStatusSubscription: AnyCancellable?

    // MARK: - Initialization

    /// Creates an optimization view model.
    ///
    /// - Parameters:
    ///   - service: The optimization service (actor)
    ///   - mediaLibrary: The project's media library
    ///   - projectDocument: The project document (used to get fileURL, which updates after save)
    ///   - timelineManager: Optional timeline manager for updating references
    ///   - mediaCopyIn: Optional copy-in coordinator; optimizing is unavailable while it is copying
    init(
        service: MediaOptimizationServiceProtocol,
        mediaLibrary: ProjectMediaLibrary,
        projectDocument: ProjectDocument,
        timelineManager: TimelineManager? = nil,
        mediaCopyIn: MediaCopyInCoordinator? = nil
    ) {
        self.service = service
        self.mediaLibrary = mediaLibrary
        self.projectDocument = projectDocument
        self.timelineManager = timelineManager

        if let mediaCopyIn {
            isMediaCopying = mediaCopyIn.isCopying
            // Reads the emitted status, not `mediaCopyIn.isCopying`: a `@Published`
            // publishes before the property holds its new value.
            copyStatusSubscription = mediaCopyIn.$status
                .map { status -> Bool in
                    if case .copying = status { return true }
                    return false
                }
                .removeDuplicates()
                .sink { [weak self] isCopying in
                    self?.isMediaCopying = isCopying
                }
        }
    }

    /// The project file URL (nil if project not saved yet)
    /// Computed from projectDocument to reflect saves that happen while sheet is open
    var projectURL: URL? {
        projectDocument.fileURL
    }

    /// Whether the project has been saved (required for optimization)
    var isProjectSaved: Bool {
        projectURL != nil
    }

    /// The "Optimized Media" folder URL (sibling of the .projector file)
    /// Structure: ProjectFolder/Optimized Media/ (not inside .projector package)
    ///
    /// Named by ``ProjectFolders`` rather than spelled here, because copying media in
    /// asks whether a file is already in one of these folders. If the two spellings
    /// drifted, optimized output would read as external media again.
    var optimizedMediaFolderURL: URL? {
        ProjectFolders.optimizedMediaFolder(forProjectAt: projectURL)
    }

    /// The "Raw Files" folder URL (sibling of the .projector file)
    /// Structure: ProjectFolder/Raw Files/ (not inside .projector package)
    var rawFilesFolderURL: URL? {
        ProjectFolders.rawFilesFolder(forProjectAt: projectURL)
    }

    /// Total size of original files that were optimized (for cleanup dialog)
    var totalOriginalFilesSize: UInt64 {
        guard let result = result else { return 0 }
        return result.successfulItems.reduce(0) { $0 + $1.originalSize }
    }

    // MARK: - Computed Properties

    /// Formatted total original size
    var totalOriginalSizeFormatted: String {
        ByteCountFormatter.string(fromByteCount: Int64(analysisResult.totalOriginalSize), countStyle: .file)
    }

    /// Formatted estimated optimized size
    var totalOptimizedSizeFormatted: String {
        ByteCountFormatter.string(fromByteCount: Int64(analysisResult.estimatedOptimizedSize), countStyle: .file)
    }

    /// Formatted estimated savings
    var savingsFormatted: String {
        ByteCountFormatter.string(fromByteCount: Int64(analysisResult.estimatedSavings), countStyle: .file)
    }

    /// Savings percentage as string (e.g., "80%")
    var savingsPercentageFormatted: String {
        String(format: "%.0f%%", analysisResult.savingsPercentage * 100)
    }

    /// Number of items that need optimization
    var itemsNeedingOptimizationCount: Int {
        analysisResult.itemsNeedingOptimization.count
    }

    /// Items that are both selected and need optimization
    var selectedItemsToOptimize: [MediaAnalysisItem] {
        analysisResult.itemsNeedingOptimization.filter { selectedItemIds.contains($0.id) }
    }

    /// Number of selected items
    var selectedCount: Int {
        selectedItemsToOptimize.count
    }

    /// Whether all optimizable items are selected
    var allSelected: Bool {
        let optimizableIds = Set(analysisResult.itemsNeedingOptimization.map { $0.id })
        return !optimizableIds.isEmpty && optimizableIds.isSubset(of: selectedItemIds)
    }

    /// Total size of selected items
    var selectedTotalSize: UInt64 {
        selectedItemsToOptimize.reduce(0) { $0 + $1.originalSize }
    }

    /// Estimated size after optimization for selected items
    var selectedEstimatedSize: UInt64 {
        selectedItemsToOptimize.reduce(0) { $0 + $1.estimatedOptimizedSize }
    }

    /// Estimated savings for selected items
    var selectedSavings: UInt64 {
        guard selectedEstimatedSize < selectedTotalSize else { return 0 }
        return selectedTotalSize - selectedEstimatedSize
    }

    /// Formatted selected savings
    var selectedSavingsFormatted: String {
        ByteCountFormatter.string(fromByteCount: Int64(selectedSavings), countStyle: .file)
    }

    /// Whether optimization can start (requires saved project and selected items)
    var canOptimize: Bool {
        state == .ready && !selectedItemsToOptimize.isEmpty && isProjectSaved && !isMediaCopying
    }

    /// Reason why optimization cannot start
    var cannotOptimizeReason: String? {
        if !isProjectSaved {
            return "Save your project first to enable optimization"
        }
        if isMediaCopying {
            return MediaCopyInConstants.optimizeBlockedHelp
        }
        if selectedItemsToOptimize.isEmpty {
            return "Select files to optimize"
        }
        return nil
    }

    /// Current item being processed (for progress display)
    var currentItemName: String {
        progress?.currentItemName ?? ""
    }

    /// Current item progress (0.0 - 1.0)
    var currentItemProgress: Double {
        progress?.currentItemProgress ?? 0
    }

    /// Overall progress (0.0 - 1.0)
    var overallProgress: Double {
        progress?.overallProgress ?? 0
    }

    /// Progress text (e.g., "Optimizing: interview.mov (1 of 3)")
    var progressText: String {
        guard let p = progress else { return "" }
        return "Optimizing: \(p.currentItemName) (\(p.currentItemIndex + 1) of \(p.totalItems))"
    }

    /// Estimated time remaining in seconds (nil if not enough data)
    var estimatedTimeRemaining: TimeInterval? {
        guard let startTime = optimizationStartTime,
              let p = progress,
              p.overallProgress > 0.01 else {  // Need at least 1% progress for meaningful estimate
            return nil
        }

        let elapsed = Date().timeIntervalSince(startTime)
        let progressRate = p.overallProgress / elapsed  // Progress per second
        let remainingProgress = 1.0 - p.overallProgress

        guard progressRate > 0 else { return nil }
        return remainingProgress / progressRate
    }

    /// Formatted time remaining (e.g., "2:33 remaining" or "45s remaining")
    var timeRemainingFormatted: String? {
        guard let remaining = estimatedTimeRemaining else { return nil }

        if remaining < 5 {
            return "Almost done..."
        } else if remaining < 60 {
            let seconds = Int(remaining)
            return "\(seconds)s remaining"
        } else if remaining < 3600 {
            let minutes = Int(remaining / 60)
            let seconds = Int(remaining.truncatingRemainder(dividingBy: 60))
            return String(format: "%d:%02d remaining", minutes, seconds)
        } else {
            let hours = Int(remaining / 3600)
            let minutes = Int((remaining / 60).truncatingRemainder(dividingBy: 60))
            let seconds = Int(remaining.truncatingRemainder(dividingBy: 60))
            return String(format: "%d:%02d:%02d remaining", hours, minutes, seconds)
        }
    }

    /// Elapsed time since optimization started
    var elapsedTimeFormatted: String? {
        guard let startTime = optimizationStartTime else { return nil }
        let elapsed = Date().timeIntervalSince(startTime)

        if elapsed < 60 {
            return "\(Int(elapsed)) sec"
        } else if elapsed < 3600 {
            let minutes = Int(elapsed / 60)
            let seconds = Int(elapsed.truncatingRemainder(dividingBy: 60))
            return "\(minutes):\(String(format: "%02d", seconds))"
        } else {
            let hours = Int(elapsed / 3600)
            let minutes = Int((elapsed / 60).truncatingRemainder(dividingBy: 60))
            let seconds = Int(elapsed.truncatingRemainder(dividingBy: 60))
            return "\(hours):\(String(format: "%02d", minutes)):\(String(format: "%02d", seconds))"
        }
    }

    // MARK: - Actions

    /// Start analyzing the project's media files
    func analyze() {
        guard state == .idle || state == .ready || state.isError else {
            debugPrint("OptimizationViewModel.analyze: skipped - current state: \(state)")
            return
        }

        debugPrint("OptimizationViewModel.analyze: starting analysis")
        state = .analyzing
        analysisResult = .empty
        selectedItemIds = []

        Task {
            do {
                let items = mediaLibrary.items
                debugPrint("OptimizationViewModel.analyze: analyzing \(items.count) items")
                let result = try await service.analyzeProject(mediaItems: items)
                self.analysisResult = result
                // Auto-select all items that need optimization
                self.selectedItemIds = Set(result.itemsNeedingOptimization.map { $0.id })
                debugPrint("OptimizationViewModel.analyze: complete - \(result.itemsNeedingOptimization.count) items need optimization")
                self.state = .ready
            } catch {
                debugPrint("OptimizationViewModel.analyze: error - \(error.localizedDescription)")
                self.state = .error("Analysis failed: \(error.localizedDescription)")
            }
        }
    }

    /// Toggle selection for a specific item
    func toggleSelection(for itemId: UUID) {
        if selectedItemIds.contains(itemId) {
            selectedItemIds.remove(itemId)
        } else {
            selectedItemIds.insert(itemId)
        }
    }

    /// Check if an item is selected
    func isSelected(_ itemId: UUID) -> Bool {
        selectedItemIds.contains(itemId)
    }

    /// Select all optimizable items
    func selectAll() {
        selectedItemIds = Set(analysisResult.itemsNeedingOptimization.map { $0.id })
    }

    /// Deselect all items
    func deselectAll() {
        selectedItemIds = []
    }

    /// Start the optimization process
    func startOptimization() {
        guard canOptimize else {
            debugPrint("OptimizationViewModel.startOptimization: cannot optimize - canOptimize=false")
            return
        }

        debugPrint("OptimizationViewModel.startOptimization: starting optimization")
        state = .optimizing
        progress = nil
        result = nil
        optimizationStartTime = Date()

        let itemsToOptimize = selectedItemsToOptimize
        debugPrint("OptimizationViewModel.startOptimization: \(itemsToOptimize.count) items to optimize")

        // Ensure we have a valid optimized media folder URL
        guard let optimizedFolderURL = optimizedMediaFolderURL else {
            debugPrint("OptimizationViewModel.startOptimization: cannot optimize - no optimizedMediaFolderURL")
            state = .error("Project must be saved before optimizing media")
            return
        }

        // Use HandBrake "Very Fast 720p30" equivalent settings
        // Using quality-based encoding (like HandBrake's CRF mode)
        // Quality 0.65 ≈ CRF 23, typically yields ~1000-1200 kbps for 720p
        // This is ~50% smaller than fixed 2 Mbps bitrate mode
        let options = OptimizationOptions(
            optimizedMediaFolderURL: optimizedFolderURL,
            videoTargetWidth: 1280,
            videoTargetHeight: 720,
            audioTargetBitrate: 160_000,   // HandBrake AAC stereo
            maxFrameRate: 30.0             // Cap at 30fps, preserve lower rates
        )

        optimizationTask = Task { [weak self] in
            guard let self = self else { return }
            do {
                let result = try await self.service.optimizeMedia(
                    items: itemsToOptimize,
                    options: options,
                    progressHandler: { progress in
                        await MainActor.run { [weak self] in
                            self?.progress = progress
                        }
                    }
                )

                debugPrint("OptimizationViewModel.startOptimization: optimization complete - updating references")
                // Update media library and timeline references
                await updateReferences(from: result)

                debugPrint("OptimizationViewModel.startOptimization: setting state to complete - optimized: \(result.optimizedCount), failed: \(result.failedCount)")
                self.result = result
                if result.optimizedCount == 0 && result.failedCount > 0 {
                    self.state = .error(result.failedItems.map {
                        "\($0.displayName): \($0.errorMessage ?? "Unknown error")"
                    }.joined(separator: "\n"))
                } else {
                    self.state = .complete
                }
                self.optimizationStartTime = nil
            } catch is CancellationError {
                debugPrint("OptimizationViewModel.startOptimization: cancelled")
                self.state = .idle
                self.optimizationStartTime = nil
            } catch let cancelled as OptimizationCancelledWithResults {
                // Cancelled, but some files were already written. Keep them: point
                // the project at what finished instead of leaving it on the
                // originals with outputs nothing refers to.
                debugPrint("OptimizationViewModel.startOptimization: cancelled with \(cancelled.result.optimizedCount) finished")
                await updateReferences(from: cancelled.result)
                self.result = cancelled.result
                self.state = .idle
                self.optimizationStartTime = nil
            } catch MediaOptimizationError.cancelled {
                // The user's own cancel is not an error to show.
                debugPrint("OptimizationViewModel.startOptimization: cancelled before anything finished")
                self.state = .idle
                self.optimizationStartTime = nil
            } catch let error as MediaOptimizationError {
                debugPrint("OptimizationViewModel.startOptimization: MediaOptimizationError - \(error.localizedDescription)")
                self.state = .error(error.localizedDescription)
                self.optimizationStartTime = nil
            } catch {
                debugPrint("OptimizationViewModel.startOptimization: error - \(error.localizedDescription)")
                self.state = .error("Optimization failed: \(error.localizedDescription)")
                self.optimizationStartTime = nil
            }
        }
    }

    /// Cancel the current optimization
    func cancel() {
        debugPrint("OptimizationViewModel.cancel: called")
        debugPrint("OptimizationViewModel.cancel: stack trace: \(Thread.callStackSymbols.prefix(10).joined(separator: "\n"))")
        optimizationTask?.cancel()
        optimizationTask = nil
        optimizationStartTime = nil
        Task {
            await service.cancel()
        }
        state = .idle
    }

    /// Reset to initial state
    func reset() {
        debugPrint("OptimizationViewModel.reset: called")
        debugPrint("OptimizationViewModel.reset: stack trace: \(Thread.callStackSymbols.prefix(10).joined(separator: "\n"))")
        cancel()
        state = .idle
        analysisResult = .empty
        progress = nil
        result = nil
        optimizationStartTime = nil
        showCleanupDialog = false
        cleanupAction = nil
    }

    /// Show the cleanup dialog
    func showCleanup() {
        showCleanupDialog = true
    }

    /// Execute the selected cleanup action
    func executeCleanup() async throws {
        guard let result = result, let action = cleanupAction else { return }

        switch action {
        case .deleteOriginals:
            try await deleteOriginalFiles(from: result)
        case .moveToRawFolder:
            try await moveOriginalFilesToRawFolder(from: result)
        }
    }

    /// Delete original files by moving them to Trash
    private func deleteOriginalFiles(from result: OptimizationResult) async throws {
        debugPrint("OptimizationViewModel.deleteOriginalFiles: moving \(result.successfulItems.count) original files to Trash")

        let fileManager = FileManager.default
        for item in result.successfulItems {
            guard isInsideProject(item.originalURL, action: "trash") else { continue }
            // Only delete if original file still exists
            guard fileManager.fileExists(atPath: item.originalURL.path) else {
                debugPrint("OptimizationViewModel.deleteOriginalFiles: skipping \(item.displayName) - file not found")
                continue
            }

            do {
                try fileManager.trashItem(at: item.originalURL, resultingItemURL: nil)
                debugPrint("OptimizationViewModel.deleteOriginalFiles: moved to Trash - \(item.displayName)")
            } catch {
                debugPrint("OptimizationViewModel.deleteOriginalFiles: failed to trash \(item.displayName) - \(error.localizedDescription)")
                throw error
            }
        }
    }

    /// Move original files to "Raw Files" folder
    private func moveOriginalFilesToRawFolder(from result: OptimizationResult) async throws {
        guard let rawFolder = rawFilesFolderURL else {
            throw MediaOptimizationError.invalidPath
        }

        debugPrint("OptimizationViewModel.moveOriginalFilesToRawFolder: moving \(result.successfulItems.count) files to Raw Files folder")

        let fileManager = FileManager.default

        // Create Raw Files folder if it doesn't exist
        if !fileManager.fileExists(atPath: rawFolder.path) {
            try fileManager.createDirectory(at: rawFolder, withIntermediateDirectories: true)
            debugPrint("OptimizationViewModel.moveOriginalFilesToRawFolder: created Raw Files folder")
        }

        for item in result.successfulItems {
            guard isInsideProject(item.originalURL, action: "move") else { continue }
            // Only move if original file still exists
            guard fileManager.fileExists(atPath: item.originalURL.path) else {
                debugPrint("OptimizationViewModel.moveOriginalFilesToRawFolder: skipping \(item.displayName) - file not found")
                continue
            }

            let destinationURL = rawFolder.appendingPathComponent(item.originalURL.lastPathComponent)

            // Handle name conflicts
            var finalURL = destinationURL
            var counter = 1
            while fileManager.fileExists(atPath: finalURL.path) {
                let filename = item.originalURL.deletingPathExtension().lastPathComponent
                let ext = item.originalURL.pathExtension
                finalURL = rawFolder.appendingPathComponent("\(filename)-\(counter).\(ext)")
                counter += 1
            }

            do {
                try fileManager.moveItem(at: item.originalURL, to: finalURL)
                debugPrint("OptimizationViewModel.moveOriginalFilesToRawFolder: moved \(item.displayName) to \(finalURL.lastPathComponent)")
            } catch {
                debugPrint("OptimizationViewModel.moveOriginalFilesToRawFolder: failed to move \(item.displayName) - \(error.localizedDescription)")
                throw error
            }
        }
    }

    // MARK: - Private Helpers

    func updateReferences(from result: OptimizationResult) async {
        debugPrint("OptimizationViewModel.updateReferences: updating \(result.successfulItems.count) items")
        // Remember what each item named before the swap, keyed by item rather than by the
        // analysis-time path: a copy into the project may have replaced that path.
        var previousURLs: [UUID: URL] = [:]
        for item in result.successfulItems {
            previousURLs[item.mediaItemId] = mediaLibrary.item(withId: item.mediaItemId)?.url
        }

        // Update media library URLs and mark as optimized
        for item in result.successfulItems {
            debugPrint("OptimizationViewModel.updateReferences: updating mediaItemId=\(item.mediaItemId), newURL=\(item.optimizedURL.lastPathComponent)")
            mediaLibrary.updateItemURL(
                id: item.mediaItemId,
                newURL: item.optimizedURL,
                newBookmark: try? item.optimizedURL.bookmarkData(options: .withSecurityScope),
                isOptimized: true
            )
            // Verify update
            if let updated = mediaLibrary.items.first(where: { $0.id == item.mediaItemId }) {
                debugPrint("OptimizationViewModel.updateReferences: VERIFIED - mediaItemId=\(item.mediaItemId), isOptimized=\(updated.isOptimized)")
            }
        }

        // Update timeline references if available
        guard let timelineManager = timelineManager else { return }

        for item in result.successfulItems {
            // The file to replace is whichever one the item named when the swap
            // happened. That is `originalURL` unless a copy into the project landed
            // since analysis, in which case reels have already moved to the copy.
            let replaced = Set([item.originalURL, previousURLs[item.mediaItemId]].compactMap { $0 }
                .map { MediaCopyInCoordinator.path(of: $0) })

            if item.isVideo {
                // Find and update video reels with matching source
                for reel in timelineManager.timeline.videoReels
                where replaced.contains(MediaCopyInCoordinator.path(of: reel.sourceURL)) {
                    timelineManager.updateVideoReelURL(id: reel.id, newURL: item.optimizedURL)
                }
            }
            // Video-track clips also reference the source file and must follow
            // the reel before originals can be moved or removed.
            for lane in timelineManager.timeline.audioLanes {
                for clip in lane.clips where replaced.contains(MediaCopyInCoordinator.path(of: clip.sourceURL)) {
                    timelineManager.updateAudioClipURL(clipId: clip.id, inLane: lane.id, newURL: item.optimizedURL)
                }
            }
        }
    }

    /// Whether a file is inside the project's own folders, logging when it is not.
    ///
    /// "Move originals aside" and "Delete originals" act on a path captured when the
    /// analysis ran. If that file has since been copied into the project, the path
    /// may still name the user's file on an outside drive. These actions must never
    /// touch a file outside the project.
    func isInsideProject(_ url: URL, action: String) -> Bool {
        guard let projectURL, ProjectFolders.contains(url, projectURL: projectURL) else {
            diagnosticLog(.info, .media, "Not asked to \(action) \(url.lastPathComponent): it is outside the project")
            return false
        }
        return true
    }
}

// MARK: - State Extension

extension OptimizationViewModel.State {
    var isError: Bool {
        if case .error = self { return true }
        return false
    }
}
