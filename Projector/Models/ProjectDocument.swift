import Foundation
import SwiftTimecodeCore
import Combine

/// Represents a saveable Projector project document
@MainActor
final class ProjectDocument: ObservableObject {
    /// Successful security-scope acquisitions for the current document.
    private var activeSecurityScopedURLs: [URL] = []
    // MARK: - Published Properties

    /// Whether the project has unsaved changes
    @Published private(set) var hasUnsavedChanges: Bool = false

    /// The project file URL (nil if never saved)
    @Published private(set) var fileURL: URL?

    /// The project display name
    var displayName: String {
        if let url = fileURL {
            return url.deletingPathExtension().lastPathComponent
        }
        return "Untitled Projector Project"
    }

    // MARK: - Project State

    /// The master timeline with video reels and audio lanes
    @Published var timeline: Timeline {
        didSet {
            // Extracted audio is a cache the project remakes on open; storing a
            // fresh one is not a change the user made.
            guard !timeline.isEqualIgnoringExtractedAudio(to: oldValue) else { return }
            markDirty()
        }
    }

    /// Media library containing all imported media files
    @Published var mediaLibrary: [MediaItem] = [] {
        didSet { markDirty() }
    }

    /// Window sizes and panel states for this project.
    ///
    /// Deliberately does NOT call `markDirty()`: resizing a window or
    /// collapsing a panel shouldn't leave the project showing unsaved changes
    /// or prompt to save on quit. The layout rides along with the next real
    /// save instead.
    @Published var uiState: ProjectUIState = .default

    /// Security-scoped bookmark to the folder that holds the `.projector` package.
    ///
    /// Opening a project grants the sandbox the package and nothing around it, but
    /// "Optimized Media" and "Raw Files" are written *beside* the package. This
    /// bookmark is how a reopened project gets that folder back; without it only the
    /// folder most recently saved into was writable, so optimizing worked straight
    /// after a save and failed with a permission error after a reopen.
    private var projectFolderBookmark: Data?

    // MARK: - Initialization

    init() {
        self.timeline = .empty
    }

    // MARK: - Change Tracking

    /// Mark the document as having unsaved changes
    func markDirty() {
        hasUnsavedChanges = true
    }

    /// Mark the document as saved (no unsaved changes)
    func markClean() {
        hasUnsavedChanges = false
    }

    /// Reset to a new empty project
    func newProject() {
        releaseSecurityScopedResources()
        fileURL = nil
        projectFolderBookmark = nil
        timeline = .empty
        mediaLibrary = []
        uiState = .default
        hasUnsavedChanges = false
    }

    /// Update the stored UI state without marking the document dirty.
    func updateUIState(_ mutate: (inout ProjectUIState) -> Void) {
        var state = uiState
        mutate(&state)
        guard state != uiState else { return }
        uiState = state
    }

    // MARK: - Serialization

    /// Project data structure
    struct ProjectData: Codable {
        var version: Int = 2
        var timeline: Timeline
        var mediaLibrary: [MediaItem]
        /// Optional so projects written before UI state existed still decode -
        /// a synthesized decoder throws on a missing non-optional key.
        var uiState: ProjectUIState?
        /// Optional for the same reason: projects saved before it existed.
        var projectFolderBookmark: Data?
    }

    /// Encode project to data
    func encode() throws -> Data {
        let data = ProjectData(
            version: 2,
            timeline: timeline,
            mediaLibrary: mediaLibrary,
            uiState: uiState,
            projectFolderBookmark: projectFolderBookmark
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(data)
    }

    /// Decode project from data
    func decode(from data: Data) throws {
        let decoder = JSONDecoder()
        let projectData = try decoder.decode(ProjectData.self, from: data)

        releaseSecurityScopedResources()

        timeline = projectData.timeline
        mediaLibrary = projectData.mediaLibrary
        // Projects saved before UI state existed fall back to the defaults.
        uiState = projectData.uiState ?? .default
        projectFolderBookmark = projectData.projectFolderBookmark
        if let bookmark = projectFolderBookmark {
            // Started and held like the media bookmarks, released with them.
            _ = resolveSecurityScopedBookmark(bookmark, fallback: URL(fileURLWithPath: "project folder"))
        }

        // Resolve bookmarks for timeline video reels
        resolveTimelineBookmarks()

        // Resolve bookmarks for media library
        resolveMediaLibraryBookmarks()

        hasUnsavedChanges = false
    }

    /// Resolve security-scoped bookmarks for timeline video reels
    private func resolveTimelineBookmarks() {
        for i in 0..<timeline.videoReels.count {
            if let bookmark = timeline.videoReels[i].sourceBookmark,
               let url = resolveSecurityScopedBookmark(bookmark, fallback: timeline.videoReels[i].sourceURL) {
                timeline.videoReels[i].sourceURL = url
            }
        }

        for laneIndex in 0..<timeline.audioLanes.count {
            for clipIndex in 0..<timeline.audioLanes[laneIndex].clips.count {
                if let bookmark = timeline.audioLanes[laneIndex].clips[clipIndex].sourceBookmark,
                   let url = resolveSecurityScopedBookmark(
                        bookmark,
                        fallback: timeline.audioLanes[laneIndex].clips[clipIndex].sourceURL
                   ) {
                    timeline.audioLanes[laneIndex].clips[clipIndex].sourceURL = url
                }
            }
        }
    }

    /// Resolve security-scoped bookmarks for media library items
    private func resolveMediaLibraryBookmarks() {
        for i in 0..<mediaLibrary.count {
            if let bookmark = mediaLibrary[i].bookmark,
               let url = resolveSecurityScopedBookmark(bookmark, fallback: mediaLibrary[i].url) {
                mediaLibrary[i].url = url
            }
        }
    }

    // MARK: - File Operations

    /// The filename for project data inside the package
    private static let projectDataFilename = "project.json"

    /// Save project to the specified URL (as a package directory)
    func save(to url: URL) throws {
        // Refreshed on every save, so a project moved or saved somewhere new
        // carries access to where it now lives.
        rememberProjectFolder(url.deletingLastPathComponent())
        let data = try encode()
        debugPrint("ProjectDocument.save: saving to %@", url.path)

        // Create package directory if it doesn't exist
        let fileManager = FileManager.default
        if !fileManager.fileExists(atPath: url.path) {
            try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        }

        // Write project data inside the package
        let dataURL = url.appendingPathComponent(Self.projectDataFilename)
        try data.write(to: dataURL, options: .atomic)

        fileURL = url
        hasUnsavedChanges = false
    }

    /// Save project to current file URL (must have been saved before)
    func save() throws {
        guard let url = fileURL else {
            throw ProjectError.noFileURL
        }
        try save(to: url)
    }

    /// Load project from the specified URL (package directory)
    func load(from url: URL) throws {
        debugPrint("ProjectDocument.load: loading from %@", url.path)

        // Read project data from inside the package
        let dataURL = url.appendingPathComponent(Self.projectDataFilename)
        let data = try Data(contentsOf: dataURL)

        try decode(from: data)
        recoverOptimizedFlags(projectURL: url)
        fileURL = url
    }

    /// Whether the app can create files beside the project package.
    ///
    /// `false` for an unsaved project, or for one saved before projects remembered
    /// their folder and opened without the folder grant.
    var canWriteProjectFolder: Bool {
        guard let folder = fileURL?.deletingLastPathComponent() else { return false }
        return FileManager.default.isWritableFile(atPath: folder.path)
    }

    /// Captures a bookmark to the project's folder while the app can write there.
    ///
    /// Called after opening, once any wider grant (the remembered save location) is
    /// active, so a project opened under that grant keeps its own access from then
    /// on. Not a change the user made, so the document is not marked dirty; the
    /// bookmark rides along with the next save.
    func rememberProjectFolderIfWritable() {
        guard let folder = fileURL?.deletingLastPathComponent() else { return }
        rememberProjectFolder(folder)
    }

    /// Stores a bookmark to `folder` if it is writable; otherwise keeps the previous
    /// one, so a read-only moment never replaces a working bookmark.
    private func rememberProjectFolder(_ folder: URL) {
        guard FileManager.default.isWritableFile(atPath: folder.path),
              let bookmark = try? folder.bookmarkData(options: .withSecurityScope) else { return }
        projectFolderBookmark = bookmark
    }

    /// Marks media in the project's "Optimized Media" folder as optimized.
    ///
    /// Loading once rebuilt each item without its `isOptimized` flag, and any save
    /// after that wrote the loss to disk. Where a file lives still says what it is,
    /// so projects saved in that state recover on open instead of offering their
    /// optimized media for optimizing again.
    private func recoverOptimizedFlags(projectURL: URL) {
        for i in mediaLibrary.indices where !mediaLibrary[i].isOptimized {
            if ProjectFolders.isOptimizedOutput(mediaLibrary[i].url, projectURL: projectURL) {
                mediaLibrary[i].isOptimized = true
            }
        }
    }

    // MARK: - Errors

    enum ProjectError: LocalizedError {
        case noFileURL

        var errorDescription: String? {
            switch self {
            case .noFileURL:
                return "No file URL specified. Use Save As first."
            }
        }
    }

    /// Resolves a stored bookmark and starts security-scoped access to it.
    ///
    /// Failures are logged rather than swallowed. The reference keeps its
    /// saved path either way; `MissingFileResolutionService` then finds the
    /// file unreadable and offers the Locate flow, which mints a fresh
    /// bookmark. A silent failure here used to surface later as a bare
    /// "you don't have permission to view it" on first read.
    ///
    /// - Parameters:
    ///   - bookmark: Security-scoped bookmark data saved with the project.
    ///   - fallback: The saved path, used only to name the file in the log.
    /// - Returns: The resolved URL with access started, or nil on any failure.
    private func resolveSecurityScopedBookmark(_ bookmark: Data, fallback: URL) -> URL? {
        var isStale = false
        let url: URL
        do {
            url = try URL(
                resolvingBookmarkData: bookmark,
                options: .withSecurityScope,
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
        } catch {
            diagnosticLog(.warning, .project,
                "Bookmark for \(fallback.lastPathComponent) failed to resolve: \(error.localizedDescription)")
            return nil
        }
        if isStale {
            diagnosticLog(.info, .project, "Bookmark for \(url.lastPathComponent) is stale")
        }
        guard url.startAccessingSecurityScopedResource() else {
            diagnosticLog(.warning, .project,
                "Bookmark for \(url.lastPathComponent) resolved but access was refused")
            return nil
        }
        activeSecurityScopedURLs.append(url)
        return url
    }

    private func releaseSecurityScopedResources() {
        for url in activeSecurityScopedURLs {
            url.stopAccessingSecurityScopedResource()
        }
        activeSecurityScopedURLs.removeAll()
    }

    deinit {
        for url in activeSecurityScopedURLs {
            url.stopAccessingSecurityScopedResource()
        }
    }
}

// MARK: - Extracted Audio

extension Timeline {
    /// Whether two timelines are the same apart from where clips keep their extracted audio.
    ///
    /// `extractedAudioURL` points into the app's temporary folder at a file the
    /// project can always remake. Recording one - after an import, or after a
    /// re-extraction on open - must not leave the project looking edited.
    ///
    /// - Parameter other: The timeline to compare with.
    /// - Returns: `true` if nothing differs but extracted-audio paths.
    func isEqualIgnoringExtractedAudio(to other: Timeline) -> Bool {
        if self == other { return true }
        guard config == other.config,
              videoReels == other.videoReels,
              audioLanes.count == other.audioLanes.count else { return false }

        for (lhs, rhs) in zip(audioLanes, other.audioLanes) where lhs != rhs {
            guard lhs.clips.count == rhs.clips.count else { return false }
            var lhsBare = lhs
            var rhsBare = rhs
            for index in lhsBare.clips.indices { lhsBare.clips[index].extractedAudioURL = nil }
            for index in rhsBare.clips.indices { rhsBare.clips[index].extractedAudioURL = nil }
            if lhsBare != rhsBare { return false }
        }
        return true
    }
}

// MARK: - Project UI State

/// Window geometry and panel states saved with the project, so a project
/// reopens laid out the way the user left it.
///
/// Frames are stored as plain numbers rather than `CGRect` to keep the JSON
/// readable and stable. A nil frame means "never positioned" - the window
/// falls back to its default size and centers itself.
struct ProjectUIState: Codable, Equatable {
    /// A saved window frame in screen coordinates.
    struct WindowFrame: Codable, Equatable {
        var x: Double
        var y: Double
        var width: Double
        var height: Double
    }

    // MARK: Windows

    /// Frame of the main Projector window.
    var mainWindowFrame: WindowFrame?

    /// Frame of the standalone player window.
    var playerWindowFrame: WindowFrame?

    /// Whether the player window was on screen when the project was saved.
    var playerWindowVisible: Bool

    /// Whether the player window was pinned above other apps.
    var playerWindowPinned: Bool

    // MARK: Panels

    /// Fraction of the window's flexible height the top row was given.
    ///
    /// A proportion rather than a height, so it restores correctly onto a window
    /// of any size - see rule 2 of the section authority in `SectionLayout`.
    /// Optional so projects saved before the section split still decode; those
    /// fall back to `timelineExpandedHeight`.
    var topRowShare: Double?

    /// Height of the expanded timeline accordion.
    ///
    /// Legacy. Nothing writes it any more; it is read once, on open, to
    /// reconstruct `topRowShare` for a project saved before the split existed.
    var timelineExpandedHeight: Double?

    /// Whether the timeline accordion was expanded.
    var timelineExpanded: Bool

    /// Whether the Settings accordion was expanded.
    var settingsExpanded: Bool

    /// Whether the Media panel was expanded.
    var mediaPanelExpanded: Bool

    // MARK: Timeline

    /// Timeline zoom, as the slider position (0 = whole timeline, 1 = closest).
    ///
    /// `nil` when the project has never been zoomed - including every project
    /// saved before zoom was kept - and the timeline then frames one reel on
    /// open instead of showing it as a sliver of the whole timeline.
    var timelineZoom: Double?

    /// Defaults for a brand new project.
    static let `default` = ProjectUIState(
        mainWindowFrame: nil,
        playerWindowFrame: nil,
        playerWindowVisible: false,
        playerWindowPinned: false,
        topRowShare: nil,
        timelineExpandedHeight: nil,
        timelineExpanded: true,
        settingsExpanded: false,
        mediaPanelExpanded: true,
        timelineZoom: nil
    )
}

extension ProjectUIState.WindowFrame {
    init(_ rect: CGRect) {
        self.init(
            x: Double(rect.origin.x),
            y: Double(rect.origin.y),
            width: Double(rect.size.width),
            height: Double(rect.size.height)
        )
    }

    var cgRect: CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }
}
