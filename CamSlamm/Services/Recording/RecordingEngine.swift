import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import os
import UniformTypeIdentifiers

public enum RecordingState: String, Sendable, Equatable {
    case idle
    case recording
    case paused
    case finalizing
}

public enum RecordingError: Error, Sendable {
    case alreadyRecording
    case notRecording
    case cannotAddVideoInput
    case cannotAddAudioInput
    case failedToStartWriting(String)
    case writerFailed(String)
    case missingOutputDirectory
}

public struct RecordingCompletionResult: Sendable {
    public let fileURL: URL
    public let durationSeconds: TimeInterval
    public let fileSizeBytes: Int64
    public let queueItem: UploadQueueItem
    public let refreshedFolderBookmark: Data?

    public init(
        fileURL: URL,
        durationSeconds: TimeInterval,
        fileSizeBytes: Int64,
        queueItem: UploadQueueItem,
        refreshedFolderBookmark: Data?
    ) {
        self.fileURL = fileURL
        self.durationSeconds = durationSeconds
        self.fileSizeBytes = fileSizeBytes
        self.queueItem = queueItem
        self.refreshedFolderBookmark = refreshedFolderBookmark
    }
}

public struct RecordingStatusSnapshot: Sendable, Equatable {
    public let state: RecordingState
    public let elapsedRecordingSeconds: TimeInterval
    public let appendedVideoFrames: Int
    public let appendedAudioBlocks: Int

    public static let idle = RecordingStatusSnapshot(
        state: .idle,
        elapsedRecordingSeconds: 0,
        appendedVideoFrames: 0,
        appendedAudioBlocks: 0
    )
}

/// Hardware-accelerated `AVAssetWriter` recording engine outputting crash-safe fragmented `.mov`
/// (or optional `.mp4`) with Pause/Resume timestamp continuity and automatic `.draft` `UploadQueueItem` creation.
public final class RecordingEngine: Sendable {
    private final class ActiveSession: @unchecked Sendable {
        let profile: Profile
        let fileURL: URL
        let securityScopedDirectoryURL: URL?
        let didStartAccessingDirectory: Bool
        let refreshedFolderBookmark: Data?
        let writer: AVAssetWriter
        let videoInput: AVAssetWriterInput
        let pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor
        let audioInput: AVAssetWriterInput

        var state: RecordingState = .recording
        var hasStartedSession: Bool = false
        var sessionStartPTS: CMTime = .invalid
        var pauseStartHostTime: CMTime?
        var totalPausedDuration: CMTime = .zero
        var lastVideoPTS: CMTime = .invalid
        var lastAudioPTS: CMTime = .invalid
        var appendedVideoFrames: Int = 0
        var appendedAudioBlocks: Int = 0
        var capturedCameraFrame: SendablePixelBuffer?

        init(
            profile: Profile,
            fileURL: URL,
            securityScopedDirectoryURL: URL?,
            didStartAccessingDirectory: Bool,
            refreshedFolderBookmark: Data?,
            writer: AVAssetWriter,
            videoInput: AVAssetWriterInput,
            pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor,
            audioInput: AVAssetWriterInput
        ) {
            self.profile = profile
            self.fileURL = fileURL
            self.securityScopedDirectoryURL = securityScopedDirectoryURL
            self.didStartAccessingDirectory = didStartAccessingDirectory
            self.refreshedFolderBookmark = refreshedFolderBookmark
            self.writer = writer
            self.videoInput = videoInput
            self.pixelBufferAdaptor = pixelBufferAdaptor
            self.audioInput = audioInput
        }

        func releaseSecurityScopeIfNeeded() {
            if didStartAccessingDirectory, let dir = securityScopedDirectoryURL {
                dir.stopAccessingSecurityScopedResource()
            }
        }

        var recordedDurationSeconds: TimeInterval {
            guard hasStartedSession, sessionStartPTS.isValid else { return 0 }
            let latestPTS: CMTime
            if lastVideoPTS.isValid && lastAudioPTS.isValid {
                latestPTS = CMTimeMaximum(lastVideoPTS, lastAudioPTS)
            } else if lastVideoPTS.isValid {
                latestPTS = lastVideoPTS
            } else if lastAudioPTS.isValid {
                latestPTS = lastAudioPTS
            } else {
                return 0
            }
            let diff = CMTimeSubtract(latestPTS, sessionStartPTS)
            return max(0, CMTimeGetSeconds(diff))
        }
    }

    private struct LockState: @unchecked Sendable {
        var session: ActiveSession?
        var snapshot: RecordingStatusSnapshot = .idle
        var onStatusChanged: (@Sendable (RecordingStatusSnapshot) -> Void)?
    }

    private let lockState = OSAllocatedUnfairLock(initialState: LockState())
    private let writerQueue = DispatchQueue(label: "com.camslamm.recording.writer", qos: .userInitiated)
    private let store: JSONStore

    public init(store: JSONStore = JSONStore()) {
        self.store = store
    }

    public var status: RecordingStatusSnapshot {
        lockState.withLock { $0.snapshot }
    }

    public func setOnStatusChanged(_ handler: (@Sendable (RecordingStatusSnapshot) -> Void)?) {
        lockState.withLock { $0.onStatusChanged = handler }
    }

    /// Starts a new recording session for `profile`.
    /// Uses `explicitOutputDirectory` if provided; otherwise resolves `profile.outputFolderBookmark`.
    @discardableResult
    public func startRecording(
        profile: Profile,
        explicitOutputDirectory: URL? = nil,
        fileNamePrefix: String = "CamSlamm"
    ) throws -> URL {
        let alreadyActive = lockState.withLockUnchecked { $0.session != nil }
        guard !alreadyActive else {
            throw RecordingError.alreadyRecording
        }

        let directoryURL: URL
        var securityScopedDir: URL?
        var didStartAccess = false
        var refreshedBookmark: Data?

        if let explicitOutputDirectory {
            try FileManager.default.createDirectory(at: explicitOutputDirectory, withIntermediateDirectories: true)
            directoryURL = explicitOutputDirectory
        } else if let folderBookmark = profile.outputFolderBookmark {
            var isStale = false
            let resolved = try URL(
                resolvingBookmarkData: folderBookmark,
                options: .withSecurityScope,
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
            didStartAccess = resolved.startAccessingSecurityScopedResource()
            securityScopedDir = resolved
            refreshedBookmark = isStale ? try? BookmarkHelper.createBookmark(for: resolved) : nil
            directoryURL = resolved
        } else {
            throw RecordingError.missingOutputDirectory
        }

        do {
            let fileURL = Self.makeOutputFileURL(
                in: directoryURL,
                prefix: fileNamePrefix,
                container: profile.container
            )
            let fileType: AVFileType = (profile.container == .movFragmented) ? .mov : .mp4
            let writer = try AVAssetWriter(outputURL: fileURL, fileType: fileType)

            // Crash-safe fragmented .mov: flush playable moof fragments every 2 seconds.
            if profile.container == .movFragmented {
                writer.movieFragmentInterval = CMTime(seconds: 2.0, preferredTimescale: 600)
            }
            writer.shouldOptimizeForNetworkUse = false

            let videoSettings = Self.makeVideoSettings(resolution: profile.resolution, codec: profile.codec)
            let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
            videoInput.expectsMediaDataInRealTime = true
            guard writer.canAdd(videoInput) else {
                throw RecordingError.cannotAddVideoInput
            }
            writer.add(videoInput)

            let size = profile.resolution.pixelSize
            let sourcePixelBufferAttributes: [String: Int] = [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
                kCVPixelBufferWidthKey as String: Int(size.width),
                kCVPixelBufferHeightKey as String: Int(size.height)
            ]
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(
                assetWriterInput: videoInput,
                sourcePixelBufferAttributes: sourcePixelBufferAttributes
            )

            let audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: AudioCanonicalFormat.sampleRate,
                AVNumberOfChannelsKey: AudioCanonicalFormat.channelCount,
                AVEncoderBitRateKey: 192_000
            ]
            let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            audioInput.expectsMediaDataInRealTime = true
            guard writer.canAdd(audioInput) else {
                throw RecordingError.cannotAddAudioInput
            }
            writer.add(audioInput)

            guard writer.startWriting() else {
                let message = writer.error?.localizedDescription ?? "Unknown AVAssetWriter error"
                throw RecordingError.failedToStartWriting(message)
            }

            let session = ActiveSession(
                profile: profile,
                fileURL: fileURL,
                securityScopedDirectoryURL: securityScopedDir,
                didStartAccessingDirectory: didStartAccess,
                refreshedFolderBookmark: refreshedBookmark,
                writer: writer,
                videoInput: videoInput,
                pixelBufferAdaptor: adaptor,
                audioInput: audioInput
            )

            let initialSnapshot = RecordingStatusSnapshot(
                state: .recording,
                elapsedRecordingSeconds: 0,
                appendedVideoFrames: 0,
                appendedAudioBlocks: 0
            )
            let callback = lockState.withLockUnchecked { st -> (@Sendable (RecordingStatusSnapshot) -> Void)? in
                st.session = session
                st.snapshot = initialSnapshot
                return st.onStatusChanged
            }
            callback?(initialSnapshot)
            return fileURL
        } catch {
            if didStartAccess, let securityScopedDir {
                securityScopedDir.stopAccessingSecurityScopedResource()
            }
            throw error
        }
    }

    /// Stores a clean primary camera frame for optional AI thumbnail generation if enabled on the profile.
    public func captureThumbnailCameraFrameIfNeeded(_ frame: SendablePixelBuffer) {
        writerQueue.async { [self] in
            guard let session = self.lockState.withLockUnchecked({ $0.session }) else { return }
            if session.capturedCameraFrame == nil {
                session.capturedCameraFrame = frame
            }
        }
    }

    public func pauseRecording(at hostTime: CMTime = CMClockGetTime(CMClockGetHostTimeClock())) {
        writerQueue.async { [self] in
            guard let session = self.lockState.withLockUnchecked({ $0.session }),
                  session.state == .recording else { return }
            session.state = .paused
            session.pauseStartHostTime = hostTime
            self.publishSnapshot(for: session)
        }
    }

    public func resumeRecording(at hostTime: CMTime = CMClockGetTime(CMClockGetHostTimeClock())) {
        writerQueue.async { [self] in
            guard let session = self.lockState.withLockUnchecked({ $0.session }),
                  session.state == .paused else { return }
            if let pauseStart = session.pauseStartHostTime {
                let pausedInterval = CMTimeSubtract(hostTime, pauseStart)
                if CMTimeCompare(pausedInterval, .zero) > 0 {
                    session.totalPausedDuration = CMTimeAdd(session.totalPausedDuration, pausedInterval)
                }
            }
            session.pauseStartHostTime = nil
            session.state = .recording
            self.publishSnapshot(for: session)
        }
    }

    /// Appends a composited `32BGRA` video frame on the writer queue with pause-adjusted monotonic PTS.
    public func appendVideoFrame(_ frame: SendablePixelBuffer) {
        writerQueue.async { [self] in
            guard let session = self.lockState.withLockUnchecked({ $0.session }),
                  session.state == .recording,
                  session.writer.status == .writing else {
                return
            }

            let adjustedPTS = CMTimeSubtract(frame.hostTime, session.totalPausedDuration)
            if !session.hasStartedSession {
                session.writer.startSession(atSourceTime: adjustedPTS)
                session.sessionStartPTS = adjustedPTS
                session.hasStartedSession = true
            }

            // Enforce strictly increasing timestamps for AVAssetWriter.
            if session.lastVideoPTS.isValid && CMTimeCompare(adjustedPTS, session.lastVideoPTS) <= 0 {
                return
            }

            if session.videoInput.isReadyForMoreMediaData {
                if session.pixelBufferAdaptor.append(frame.pixelBuffer, withPresentationTime: adjustedPTS) {
                    session.lastVideoPTS = adjustedPTS
                    session.appendedVideoFrames += 1
                    self.publishSnapshot(for: session)
                }
            }
        }
    }

    /// Appends a mixed 48 kHz stereo audio block on the writer queue with pause-adjusted monotonic PTS.
    public func appendAudioBlock(_ block: MixedAudioBlock) {
        writerQueue.async { [self] in
            guard let session = self.lockState.withLockUnchecked({ $0.session }),
                  session.state == .recording,
                  session.writer.status == .writing,
                  session.hasStartedSession else {
                return
            }

            let adjustedPTS = CMTimeSubtract(block.hostTime, session.totalPausedDuration)
            if CMTimeCompare(adjustedPTS, session.sessionStartPTS) < 0 {
                return
            }
            if session.lastAudioPTS.isValid && CMTimeCompare(adjustedPTS, session.lastAudioPTS) <= 0 {
                return
            }

            let adjustedBlock = MixedAudioBlock(
                interleavedSamples: block.interleavedSamples,
                frameCount: block.frameCount,
                hostTime: adjustedPTS,
                masterLevel: block.masterLevel,
                sourceLevels: block.sourceLevels,
                feedbackStatus: block.feedbackStatus
            )
            guard session.audioInput.isReadyForMoreMediaData,
                  let sampleBuffer = AudioMixerEngine.makeCMSampleBuffer(from: adjustedBlock) else {
                return
            }

            if session.audioInput.append(sampleBuffer) {
                session.lastAudioPTS = adjustedPTS
                session.appendedAudioBlocks += 1
            }
        }
    }

    /// Finalizes the recording on disk, persists a `.draft` `UploadQueueItem` via `JSONStore`, and returns the result.
    public func stopRecording() async throws -> RecordingCompletionResult {
        let session: ActiveSession = try await withCheckedThrowingContinuation { continuation in
            writerQueue.async { [self] in
                guard let active = self.lockState.withLockUnchecked({ st -> ActiveSession? in
                    guard let s = st.session else { return nil }
                    s.state = .finalizing
                    return s
                }) else {
                    continuation.resume(throwing: RecordingError.notRecording)
                    return
                }
                self.publishSnapshot(for: active)

                active.videoInput.markAsFinished()
                active.audioInput.markAsFinished()

                active.writer.finishWriting {
                    if active.writer.status == .failed {
                        let msg = active.writer.error?.localizedDescription ?? "AVAssetWriter failed to finalize"
                        active.releaseSecurityScopeIfNeeded()
                        self.clearSession()
                        continuation.resume(throwing: RecordingError.writerFailed(msg))
                    } else {
                        continuation.resume(returning: active)
                    }
                }
            }
        }

        defer {
            session.releaseSecurityScopeIfNeeded()
            clearSession()
        }

        let fileSize = (try? FileManager.default.attributesOfItem(atPath: session.fileURL.path)[.size] as? Int64) ?? 0
        let durationSeconds = await resolveFinalDuration(for: session)

        // Create security-scoped bookmark when possible; fall back to standard bookmark in non-sandboxed test runners.
        let videoBookmark: Data
        if let scoped = try? BookmarkHelper.createBookmark(for: session.fileURL) {
            videoBookmark = scoped
        } else if let standard = try? session.fileURL.bookmarkData() {
            videoBookmark = standard
        } else {
            videoBookmark = Data(session.fileURL.absoluteString.utf8)
        }

        var cameraFrameFilename: String?
        if let cameraFrame = session.capturedCameraFrame,
           session.profile.youtubeChannel?.thumbnailTemplate?.captureFrameFromCamera == true {
            cameraFrameFilename = try? await persistCameraFrameJPEG(cameraFrame)
        }

        let defaultThumbnailPreset: ThumbnailPromptPreset?
        if let defaultThumbID = session.profile.defaultThumbnailPresetID {
            if let local = session.profile.thumbnailPromptPresets.first(where: { $0.id == defaultThumbID }) {
                defaultThumbnailPreset = local
            } else {
                let legacy = (try? await store.loadThumbnailPresets()) ?? []
                defaultThumbnailPreset = legacy.first(where: { $0.id == defaultThumbID })
            }
        } else {
            defaultThumbnailPreset = nil
        }

        let recordedFilename = session.fileURL.lastPathComponent
        let queueItem = UploadQueueItem(
            profileID: session.profile.id,
            videoFileBookmark: videoBookmark,
            sourceFilename: recordedFilename,
            durationSeconds: durationSeconds,
            fileSizeBytes: fileSize,
            title: session.profile.effectiveDefaultVideoTitle,
            description: session.profile.effectiveDefaultVideoDescription,
            tags: session.profile.effectiveDefaultVideoTags,
            // Explicit privacyStatus per Nov 2026 YouTube API rules (never rely on API default).
            privacyStatus: session.profile.effectiveDefaultPrivacyStatus,
            categoryID: session.profile.effectiveDefaultCategoryID,
            thumbnailPromptDescription: defaultThumbnailPreset?.promptDescription,
            thumbnailPromptImages: defaultThumbnailPreset.flatMap { $0.images.isEmpty ? nil : $0.images },
            selectedVideoTitlePresetID: session.profile.defaultVideoTitlePresetID,
            selectedThumbnailPresetID: defaultThumbnailPreset?.id,
            selectedVideoDescriptionPresetID: session.profile.defaultVideoDescriptionPresetID,
            selectedVideoTagsPresetID: session.profile.defaultVideoTagsPresetID,
            cameraFrameFilename: cameraFrameFilename,
            status: .draft
        )

        var existingQueue = (try? await store.loadUploadQueue()) ?? []
        existingQueue.insert(queueItem, at: 0)
        try await store.saveUploadQueue(existingQueue)

        return RecordingCompletionResult(
            fileURL: session.fileURL,
            durationSeconds: durationSeconds,
            fileSizeBytes: fileSize,
            queueItem: queueItem,
            refreshedFolderBookmark: session.refreshedFolderBookmark
        )
    }

    // MARK: - Private Helpers

    private func publishSnapshot(for session: ActiveSession) {
        let snapshot = RecordingStatusSnapshot(
            state: session.state,
            elapsedRecordingSeconds: session.recordedDurationSeconds,
            appendedVideoFrames: session.appendedVideoFrames,
            appendedAudioBlocks: session.appendedAudioBlocks
        )
        let callback = lockState.withLockUnchecked { st -> (@Sendable (RecordingStatusSnapshot) -> Void)? in
            st.snapshot = snapshot
            return st.onStatusChanged
        }
        callback?(snapshot)
    }

    private func clearSession() {
        let callback = lockState.withLockUnchecked { st -> (@Sendable (RecordingStatusSnapshot) -> Void)? in
            st.session = nil
            st.snapshot = .idle
            return st.onStatusChanged
        }
        callback?(.idle)
    }

    private func resolveFinalDuration(for session: ActiveSession) async -> TimeInterval {
        let asset = AVURLAsset(url: session.fileURL)
        if let loaded = try? await asset.load(.duration), loaded.isNumeric {
            let secs = CMTimeGetSeconds(loaded)
            if secs > 0 {
                return secs
            }
        }
        return session.recordedDurationSeconds
    }

    private func persistCameraFrameJPEG(_ frame: SendablePixelBuffer) async throws -> String? {
        let thumbnailsDir = try await store.thumbnailsDirectory()
        let filename = "camframe_\(UUID().uuidString).jpg"
        let url = thumbnailsDir.appendingPathComponent(filename, isDirectory: false)

        let ciImage = CIImage(cvPixelBuffer: frame.pixelBuffer)
        let ctx = CIContext()
        guard let cgImage = ctx.createCGImage(ciImage, from: ciImage.extent),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        let props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.9]
        CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return filename
    }

    private static func makeOutputFileURL(
        in directory: URL,
        prefix: String,
        container: RecordingContainer
    ) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let stamp = formatter.string(from: Date())
        let shortID = UUID().uuidString.prefix(4)
        let filename = "\(prefix)_\(stamp)_\(shortID).\(container.rawValue)"
        return directory.appendingPathComponent(filename, isDirectory: false)
    }

    private static func makeVideoSettings(
        resolution: VideoResolution,
        codec: VideoCodec
    ) -> [String: Any] {
        let size = resolution.pixelSize
        let fps = Int(resolution.frameRate)
        let codecType: AVVideoCodecType = (codec == .hevc) ? .hevc : .h264

        let bitrate: Int = switch (resolution, codec) {
        case (.fhd1080p30, .h264): 10_000_000
        case (.fhd1080p30, .hevc): 8_000_000
        case (.fhd1080p60, .h264): 15_000_000
        case (.fhd1080p60, .hevc): 11_500_000
        case (.uhd4K30, .h264): 35_000_000
        case (.uhd4K30, .hevc): 26_000_000
        case (.youtubeShort1080x1920p30, .h264): 10_000_000
        case (.youtubeShort1080x1920p30, .hevc): 8_000_000
        case (.youtubeShort1080x1920p60, .h264): 15_000_000
        case (.youtubeShort1080x1920p60, .hevc): 11_500_000
        }

        var compressionProps: [String: Any] = [
            AVVideoAverageBitRateKey: bitrate,
            AVVideoExpectedSourceFrameRateKey: fps,
            AVVideoMaxKeyFrameIntervalKey: fps * 2,
            AVVideoAllowFrameReorderingKey: false
        ]
        if codec == .h264 {
            compressionProps[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
        }

        return [
            AVVideoCodecKey: codecType,
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height),
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ],
            AVVideoCompressionPropertiesKey: compressionProps
        ]
    }
}
