import SwiftUI
import UniformTypeIdentifiers

// MARK: - File Handling
extension ContentView {
    // MARK: - Project Loading

    /// Load the video reels after project is opened (and missing files resolved)
    func loadProjectReels() {
        // Audio tracks 2+ of a video live in the temp folder, which does not
        // survive. Opening, or relinking a missing video, is when they come back.
        timelineManager.reextractMissingTracks()

        if let firstReel = timelineManager.timeline.sortedVideoReels.first {
            Task {
                do {
                    try await playbackEngine.loadReel(firstReel)

                    // Prime thumbnail cache for all reels
                    for reel in timelineManager.timeline.videoReels {
                        await generateThumbnail(for: reel)
                    }
                } catch {
                    // Reopening a project whose reel needs a codec the Mac lacks is
                    // the same story as importing one: the video area explains it, so
                    // a generic alert on top would only be noise.
                    showUnlessMissingDecoder(error)
                }
            }
        }
    }

    // MARK: - Media Item Deletion

    /// Remove media items from the project and register undo.
    func handleDeleteMediaItems(_ items: [MediaItem]) {
        guard !items.isEmpty else { return }

        let previousTimeline = timelineManager.timeline
        let previousItems = mediaLibrary.exportItems()
        let reelsToPrewarm = previousTimeline.videoReels

        undoManager?.registerUndo(withTarget: timelineManager) { _ in
            // Keeps files repointed since, and reaches the document's copy of
            // the library so the next save does not drop what came back.
            timelineManager.restoreTimeline(previousTimeline)
            mediaLibrary.restoreItems(previousItems)
            syncTimelineToPlaybackEngine()
            for reel in reelsToPrewarm {
                thumbnailCache.prewarm(for: reel)
            }
        }
        undoManager?.setActionName(items.count == 1 ? "Remove Media Item" : "Remove Media Items")

        for item in items {
            removeMediaItem(item)
        }
    }

    /// Remove a media item from the project and clean up timeline references.
    private func removeMediaItem(_ item: MediaItem) {
        // Remove any video reels that reference this item.
        let reelsToRemove = timelineManager.timeline.videoReels.filter { $0.sourceURL == item.url }
        for reel in reelsToRemove {
            timelineManager.removeVideoReel(id: reel.id)
            thumbnailCache.remove(reelId: reel.id)
        }

        // Remove any audio clips that reference this item.
        for lane in timelineManager.timeline.audioLanes {
            let clipsToRemove = lane.clips.filter { $0.sourceURL == item.url }
            for clip in clipsToRemove {
                waveformCache.cancelGeneration(for: clip.id)
                waveformCache.removeCachedWaveform(for: clip.id)
                timelineManager.removeAudioClip(clipId: clip.id, fromLane: lane.id)
            }
        }

        mediaLibrary.removeItem(id: item.id)
    }

    // MARK: - Open Media Panel

    /// Called from menu File > Open Media
    func openMediaFile() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [
            .movie,
            .mpeg4Movie,
            .quickTimeMovie,
            .audio,
            .mp3,
            .wav,
            UTType(filenameExtension: "mov")!,
            UTType(filenameExtension: "mp4")!,
            UTType(filenameExtension: "m4v")!,
            UTType(filenameExtension: "aif")!,
            UTType(filenameExtension: "aiff")!
        ]

        panel.begin { response in
            if response == .OK {
                Task { @MainActor in
                    let urls = panel.urls.filter { ProjectMediaLibrary.isSupported(url: $0) }
                    let (newURLs, duplicateNames) = self.mediaImportCoordinator.partitionDuplicateMediaURLs(urls)

                    if !duplicateNames.isEmpty {
                        self.mediaImportCoordinator.duplicateMediaNames = duplicateNames
                        self.mediaImportCoordinator.showDuplicateMediaAlert = true
                    }

                    // Separate videos and audio
                    var videoURLs: [URL] = []
                    var audioURLs: [URL] = []

                    for url in newURLs {
                        if let mediaType = ProjectMediaLibrary.mediaType(for: url) {
                            switch mediaType {
                            case .video:
                                videoURLs.append(url)
                            case .audio:
                                audioURLs.append(url)
                            }
                        }
                    }

                    // Use batch handling for consistent timecode dialog
                    if !videoURLs.isEmpty || !audioURLs.isEmpty {
                        self.handleMixedBatchDrop(videoURLs: videoURLs, audioURLs: audioURLs, atFrame: 0)
                    }
                    // Auto-expand timeline
                    self.timelineViewModel.expandIfNeeded()
                }
            }
        }
    }

    // MARK: - Media Import Coordinator Setup

    /// Wire up callbacks for the media import coordinator
    func setupMediaImportCoordinatorCallbacks() {
        // Extracted audio tracks are made after import, and again whenever a
        // project, relink or undo brings back a clip whose file is gone.
        let engine = playbackEngine
        timelineManager.onExtractedTrackReady = { clipId in
            engine.invalidateAudioClip(id: clipId)
        }
        timelineManager.onTrackExtractionFailed = { [self] message in
            alerts.show(.error(message))
        }

        mediaImportCoordinator.onImportVideo = { [self] url, atFrame in
            await addVideoToTimeline(url: url, atFrame: atFrame)
            reportFilesPlacedWithoutTimecode()
        }

        // Batch video import with timecode detection
        mediaImportCoordinator.onImportVideos = { [self] urls, atFrame in
            handleVideoDropOnTimeline(urls, atFrame, false)
        }

        mediaImportCoordinator.onImportAudio = { [self] url, laneId, atFrame in
            let clip = await addAudioToTimeline(url: url, laneId: laneId, atFrame: atFrame)
            reportFilesPlacedWithoutTimecode()
            return clip
        }

        // Batch audio import with timecode detection
        mediaImportCoordinator.onImportAudios = { [self] urls, laneId, atFrame in
            // Get the lane index from the lane ID
            let laneIndex = timelineManager.timeline.audioLanes.firstIndex { $0.id == laneId } ?? 0
            handleAudioDropOnTimeline(laneIndex, urls, atFrame, false)
        }

        // Unified batch import for mixed video/audio files
        mediaImportCoordinator.onImportMixedBatch = { [self] videoURLs, audioURLs, atFrame in
            handleMixedBatchDrop(videoURLs: videoURLs, audioURLs: audioURLs, atFrame: atFrame)
        }

        mediaImportCoordinator.onCreateAudioLane = { [self] in
            let laneNumber = timelineManager.timeline.audioLanes.count + 1
            return timelineManager.addAudioLane(name: "Audio \(laneNumber)")
        }

        mediaImportCoordinator.onExpandTimeline = { [self] in
            timelineViewModel.expandIfNeeded()
        }
    }
}
