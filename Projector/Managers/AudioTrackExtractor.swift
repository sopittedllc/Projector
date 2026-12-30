//
//  AudioTrackExtractor.swift
//  Projector
//
//  Extracts specific audio tracks from multi-track video containers.
//

import Foundation
@preconcurrency import AVFoundation

/// AVFoundation confines these objects to one extraction queue, but its legacy
/// declarations do not express that ownership to Swift's sendability checker.
private final class AudioExtractionPipeline: @unchecked Sendable {
    let reader: AVAssetReader
    let readerOutput: AVAssetReaderTrackOutput
    let writer: AVAssetWriter
    let writerInput: AVAssetWriterInput

    init(
        reader: AVAssetReader,
        readerOutput: AVAssetReaderTrackOutput,
        writer: AVAssetWriter,
        writerInput: AVAssetWriterInput
    ) {
        self.reader = reader
        self.readerOutput = readerOutput
        self.writer = writer
        self.writerInput = writerInput
    }
}

/// Extracts individual audio tracks from video files to standalone CAF files.
///
/// Video files may contain multiple discrete audio tracks (e.g., dialogue, music,
/// effects, atmosphere on separate tracks). `AVAudioFile` cannot address a specific
/// track - it always reads the first one - so tracks beyond the first must be
/// extracted to disk before playback.
///
/// Track 0 continues to be read directly from the video container (no extraction
/// needed). Only tracks 1+ are extracted.
///
/// ## Architecture
///
/// ```
/// ┌─────────────────────────────────────────────────────────────────────────┐
/// │  ContentView+Timeline                                                    │
/// │  - prepareAudioLaneIfNeeded creates clips for all tracks                │
/// │  - triggers background extraction for tracks 1+                         │
/// └─────────────────────────────────────────────────────────────────────────┘
///                                │
///                                ▼
/// ┌─────────────────────────────────────────────────────────────────────────┐
/// │  AudioTrackExtractor (this file)                                        │
/// │  - AVAssetReader reads specific track                                   │
/// │  - AVAssetWriter writes CAF file                                        │
/// └─────────────────────────────────────────────────────────────────────────┘
///                                │
///                                ▼
/// ┌─────────────────────────────────────────────────────────────────────────┐
/// │  Extracted CAF file in app's temporary directory                        │
/// │  - PlaybackEngine.loadAudioClip uses this for tracks 1+                 │
/// └─────────────────────────────────────────────────────────────────────────┘
/// ```
///
/// ## File Naming
///
/// Extracted files are named `multitrack-<clipId>-track<N>.caf` where:
/// - `clipId` is the AudioClip's UUID (first 8 characters)
/// - `N` is the track index (1, 2, 3, etc.)
///
/// This naming allows cleanup when a video reel is removed.
enum AudioTrackExtractor {

    // MARK: - Public API

    /// Extract a specific audio track from a video file.
    ///
    /// Reads the audio track at `trackIndex` from `sourceURL` and writes it to a
    /// standalone CAF file in the app's temporary directory.
    ///
    /// - Parameters:
    ///   - sourceURL: The video file containing multiple audio tracks.
    ///   - trackIndex: Which audio track to extract (0-indexed).
    ///   - clipId: The AudioClip's UUID, used for file naming.
    /// - Returns: URL to the extracted CAF file.
    /// - Throws: `ExtractionError` if extraction fails.
    static func extractTrack(
        from sourceURL: URL,
        trackIndex: Int,
        clipId: UUID
    ) async throws -> URL {
        let asset = AVURLAsset(url: sourceURL)

        // Load all audio tracks
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        guard trackIndex < audioTracks.count else {
            throw ExtractionError.trackNotFound(index: trackIndex, available: audioTracks.count)
        }

        let track = audioTracks[trackIndex]

        // Get format description for output settings
        let formatDescriptions = try await track.load(.formatDescriptions)
        guard let formatDesc = formatDescriptions.first else {
            throw ExtractionError.noFormatDescription
        }

        guard let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc)?.pointee else {
            throw ExtractionError.invalidFormat
        }

        // Create output URL
        let outputURL = outputURL(clipId: clipId, trackIndex: trackIndex)

        // Remove any existing file
        try? FileManager.default.removeItem(at: outputURL)

        // Set up reader
        let reader = try AVAssetReader(asset: asset)
        let readerOutput = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: asbd.mSampleRate,
                AVNumberOfChannelsKey: asbd.mChannelsPerFrame,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsNonInterleaved: false,
                AVLinearPCMIsBigEndianKey: false
            ]
        )
        reader.add(readerOutput)

        // Set up writer
        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .caf)
        let writerInput = AVAssetWriterInput(
            mediaType: .audio,
            outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: asbd.mSampleRate,
                AVNumberOfChannelsKey: asbd.mChannelsPerFrame,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsNonInterleaved: false,
                AVLinearPCMIsBigEndianKey: false
            ]
        )
        writer.add(writerInput)

        // Start reading and writing
        guard reader.startReading() else {
            throw ExtractionError.readerFailed(reader.error)
        }

        guard writer.startWriting() else {
            throw ExtractionError.writerFailed(writer.error)
        }

        writer.startSession(atSourceTime: .zero)
        let pipeline = AudioExtractionPipeline(
            reader: reader,
            readerOutput: readerOutput,
            writer: writer,
            writerInput: writerInput
        )

        // Anything short of a fully completed reader AND writer leaves a file
        // that looks like audio and ends early. It must never be left where
        // playback would find it, so every failure removes it.
        do {
            try await copySamples(through: pipeline)
        } catch {
            try? FileManager.default.removeItem(at: outputURL)
            throw error
        }

        debugPrint("AudioTrackExtractor: extracted track \(trackIndex) from \(sourceURL.lastPathComponent) -> \(outputURL.lastPathComponent)")
        return outputURL
    }

    /// Whether a URL is a file this extractor wrote, and so is the app's to delete.
    ///
    /// A clip's `extractedAudioURL` is read back from a saved project, so it is
    /// not trustworthy as a delete target on its own. Only a `multitrack-*.caf`
    /// sitting directly in the app's temporary directory qualifies; nothing a
    /// user owns can match.
    ///
    /// - Parameter url: The URL a clip names as its extracted audio.
    /// - Returns: `true` if the extractor could have created it.
    static func isManagedExtractedFile(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        guard name.hasPrefix("multitrack-"), url.pathExtension == "caf" else { return false }
        let folder = url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path
        let temp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL.path
        return folder == temp
    }

    /// Copies every sample from the reader to the writer and finishes the file.
    ///
    /// `copyNextSampleBuffer()` returns `nil` both at the end of the track and
    /// when the reader has failed, so the reader's status decides which it was.
    /// Treating both as "done" is how a truncated extraction used to be
    /// accepted as a complete one.
    ///
    /// - Throws: ``ExtractionError/readerFailed(_:)`` or
    ///   ``ExtractionError/writerFailed(_:)`` unless both finished completely.
    private static func copySamples(through pipeline: AudioExtractionPipeline) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            pipeline.writerInput.requestMediaDataWhenReady(on: DispatchQueue(label: "com.projector.audioExtraction")) {
                while pipeline.writerInput.isReadyForMoreMediaData {
                    guard let sampleBuffer = pipeline.readerOutput.copyNextSampleBuffer() else {
                        // End of samples, or a failed read.
                        guard pipeline.reader.status == .completed else {
                            let error = pipeline.reader.error
                            pipeline.writerInput.markAsFinished()
                            pipeline.writer.cancelWriting()
                            continuation.resume(throwing: ExtractionError.readerFailed(error))
                            return
                        }
                        pipeline.writerInput.markAsFinished()
                        pipeline.writer.finishWriting {
                            if pipeline.writer.status == .completed {
                                continuation.resume()
                            } else {
                                continuation.resume(throwing: ExtractionError.writerFailed(pipeline.writer.error))
                            }
                        }
                        return
                    }

                    guard pipeline.writerInput.append(sampleBuffer) else {
                        let error = pipeline.writer.error
                        pipeline.reader.cancelReading()
                        pipeline.writerInput.markAsFinished()
                        pipeline.writer.cancelWriting()
                        continuation.resume(throwing: ExtractionError.writerFailed(error))
                        return
                    }
                }
            }
        }
    }

    /// Delete extracted files for a specific clip.
    ///
    /// Called when a video reel is removed to clean up extracted audio.
    ///
    /// - Parameter clipId: The clip whose extracted files should be deleted.
    static func cleanupExtractedFiles(for clipId: UUID) {
        let prefix = filePrefix(for: clipId)
        let tempDir = FileManager.default.temporaryDirectory

        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: tempDir,
            includingPropertiesForKeys: nil,
            options: .skipsHiddenFiles
        ) else { return }

        for file in contents where file.lastPathComponent.hasPrefix(prefix) {
            try? FileManager.default.removeItem(at: file)
            debugPrint("AudioTrackExtractor: cleaned up \(file.lastPathComponent)")
        }
    }

    /// Delete all extracted multi-track audio files from a source URL.
    ///
    /// Called when a video reel is removed. Finds all extracted files that
    /// reference clips from this source.
    ///
    /// - Parameter sourceURL: The video file whose extracted tracks should be deleted.
    static func cleanupExtractedFiles(forSource sourceURL: URL) {
        let tempDir = FileManager.default.temporaryDirectory

        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: tempDir,
            includingPropertiesForKeys: nil,
            options: .skipsHiddenFiles
        ) else { return }

        for file in contents where file.lastPathComponent.hasPrefix("multitrack-") && file.pathExtension == "caf" {
            try? FileManager.default.removeItem(at: file)
            debugPrint("AudioTrackExtractor: cleaned up \(file.lastPathComponent)")
        }
    }

    // MARK: - Errors

    /// Errors that can occur during track extraction.
    enum ExtractionError: LocalizedError {
        case trackNotFound(index: Int, available: Int)
        case noFormatDescription
        case invalidFormat
        case readerFailed(Error?)
        case writerFailed(Error?)

        var errorDescription: String? {
            switch self {
            case let .trackNotFound(index, available):
                return "Audio track \(index) not found. File has \(available) audio track(s)."
            case .noFormatDescription:
                return "Could not read audio format description."
            case .invalidFormat:
                return "Invalid audio format in source file."
            case let .readerFailed(error):
                return "Failed to read audio: \(error?.localizedDescription ?? "unknown error")"
            case let .writerFailed(error):
                return "Failed to write audio: \(error?.localizedDescription ?? "unknown error")"
            }
        }
    }

    // MARK: - Private

    /// Generate the output URL for an extracted track.
    private static func outputURL(clipId: UUID, trackIndex: Int) -> URL {
        let filename = "\(filePrefix(for: clipId))track\(trackIndex).caf"
        return FileManager.default.temporaryDirectory.appendingPathComponent(filename)
    }

    /// File prefix for a clip's extracted tracks.
    private static func filePrefix(for clipId: UUID) -> String {
        "multitrack-\(clipId.uuidString.prefix(8))-"
    }
}
