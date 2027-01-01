import AppKit
import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import MediaToolbox
import os
import QuartzCore

private struct SendableBox<Value>: @unchecked Sendable {
    let value: Value
}

// MARK: - Animated GIF & Static Image Assets

public struct AnimatedGIFAsset: Sendable {
    public let frames: [SendableCIImage]
    public let frameDurations: [TimeInterval]
    public let cumulativeEndTimes: [TimeInterval]
    public let totalDuration: TimeInterval

    public init(frames: [SendableCIImage], frameDurations: [TimeInterval]) {
        self.frames = frames
        self.frameDurations = frameDurations
        var ends: [TimeInterval] = []
        ends.reserveCapacity(frameDurations.count)
        var running: TimeInterval = 0
        for d in frameDurations {
            running += d
            ends.append(running)
        }
        self.cumulativeEndTimes = ends
        self.totalDuration = running
    }

    /// Returns the frame image corresponding to `elapsedTime` within the looping GIF timeline.
    public func frame(at elapsedTime: TimeInterval) -> CIImage? {
        guard !frames.isEmpty else { return nil }
        guard frames.count > 1, totalDuration > 0 else {
            return frames.first?.image
        }

        let wrapped = elapsedTime.truncatingRemainder(dividingBy: totalDuration)
        let positiveTime = wrapped >= 0 ? wrapped : wrapped + totalDuration

        // Binary search cumulativeEndTimes for O(log N) frame lookup at 60fps.
        var low = 0
        var high = cumulativeEndTimes.count - 1
        while low < high {
            let mid = (low + high) / 2
            if positiveTime < cumulativeEndTimes[mid] {
                high = mid
            } else {
                low = mid + 1
            }
        }
        return frames[min(low, frames.count - 1)].image
    }
}

public enum MediaImageAsset: Sendable {
    case staticImage(SendableCIImage)
    case animatedGIF(AnimatedGIFAsset)

    public var isAnimatedGIF: Bool {
        if case .animatedGIF = self { return true }
        return false
    }

    /// Returns the static image or the 50% middle frame of an animated GIF (for compact UI mini-previews).
    public var middleFrameImage: CIImage? {
        switch self {
        case .staticImage(let wrapped):
            return wrapped.image
        case .animatedGIF(let gif):
            guard !gif.frames.isEmpty else { return nil }
            return gif.frames[gif.frames.count / 2].image
        }
    }

    public func image(at elapsedTime: TimeInterval) -> CIImage? {
        switch self {
        case .staticImage(let wrapped):
            return wrapped.image
        case .animatedGIF(let gif):
            return gif.frame(at: elapsedTime)
        }
    }
}

public enum MediaLoaderError: Error, Sendable {
    case unreadableImageData
    case unreadableImageSource
    case bookmarkResolutionFailed
}

/// Decodes animated GIFs frame-by-frame via `ImageIO` (`CGImageSource`) with per-frame timing.
public enum AnimatedGIFLoader {
    public static func load(from data: Data) throws -> MediaImageAsset {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            throw MediaLoaderError.unreadableImageSource
        }
        return try decode(source: source)
    }

    public static func load(from url: URL) throws -> MediaImageAsset {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            throw MediaLoaderError.unreadableImageSource
        }
        return try decode(source: source)
    }

    private static func decode(source: CGImageSource) throws -> MediaImageAsset {
        let count = CGImageSourceGetCount(source)
        guard count > 0 else {
            throw MediaLoaderError.unreadableImageData
        }

        if count == 1 {
            guard let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                throw MediaLoaderError.unreadableImageData
            }
            return .staticImage(SendableCIImage(image: CIImage(cgImage: cgImage)))
        }

        var frames: [SendableCIImage] = []
        var durations: [TimeInterval] = []
        frames.reserveCapacity(count)
        durations.reserveCapacity(count)

        for index in 0..<count {
            guard let cgImage = CGImageSourceCreateImageAtIndex(source, index, nil) else { continue }
            frames.append(SendableCIImage(image: CIImage(cgImage: cgImage)))
            durations.append(frameDuration(at: index, in: source))
        }

        guard !frames.isEmpty else {
            throw MediaLoaderError.unreadableImageData
        }
        if frames.count == 1 {
            return .staticImage(frames[0])
        }
        return .animatedGIF(AnimatedGIFAsset(frames: frames, frameDurations: durations))
    }

    private static func frameDuration(at index: Int, in source: CGImageSource) -> TimeInterval {
        let defaultDelay: TimeInterval = 0.1
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] else {
            return defaultDelay
        }

        let gifDict = properties[kCGImagePropertyGIFDictionary] as? [CFString: Any]
        let unclamped = gifDict?[kCGImagePropertyGIFUnclampedDelayTime] as? Double
        let clamped = gifDict?[kCGImagePropertyGIFDelayTime] as? Double
        let delay = unclamped ?? clamped ?? defaultDelay

        // Per browser / GIF specification, delays below 20 ms default to 100 ms.
        return delay < 0.02 ? defaultDelay : delay
    }
}

public enum MediaPlaybackStatus: String, Sendable, Equatable {
    case stopped
    case playing
    case paused
}

/// Loads and caches static images (PNG/JPEG/WebP with alpha) and animated GIFs in memory,
/// keyed by layer ID + bookmark data so edits automatically refresh.
public final class ImageLayerLoader: Sendable {
    private struct CacheEntry: Sendable {
        let bookmarkHash: Int
        let asset: MediaImageAsset
    }

    private struct GIFPlaybackEntry: Sendable {
        var status: MediaPlaybackStatus = .playing
        var startTime: TimeInterval = Date().timeIntervalSinceReferenceDate
        var pausedElapsed: TimeInterval = 0
        var lastCompletedCycle: Int = 0
    }

    private let cache = OSAllocatedUnfairLock<[UUID: CacheEntry]>(initialState: [:])
    private let gifStates = OSAllocatedUnfairLock<[UUID: GIFPlaybackEntry]>(initialState: [:])
    private let onGIFPlaybackEndedLock = OSAllocatedUnfairLock<(@Sendable (UUID) -> Void)?>(initialState: nil)
    private let revisionLock = OSAllocatedUnfairLock<UInt64>(initialState: 0)

    public init() {}

    /// Monotonically incremented whenever an image asset is loaded/evicted or GIF playback state changes.
    public var revision: UInt64 {
        revisionLock.withLock { $0 }
    }

    private func bumpRevision() {
        revisionLock.withLock { $0 &+= 1 }
    }

    public func setOnGIFPlaybackEnded(_ handler: (@Sendable (UUID) -> Void)?) {
        onGIFPlaybackEndedLock.withLock { $0 = handler }
    }

    public func gifPlaybackStatus(for layerID: UUID) -> MediaPlaybackStatus {
        gifStates.withLock { $0[layerID]?.status ?? .playing }
    }

    public func playOrResumeGIF(layerID: UUID, now: TimeInterval = Date().timeIntervalSinceReferenceDate) {
        gifStates.withLock { map in
            var entry = map[layerID] ?? GIFPlaybackEntry(status: .stopped, startTime: now, pausedElapsed: 0, lastCompletedCycle: 0)
            switch entry.status {
            case .paused:
                entry.startTime = now - entry.pausedElapsed
            case .stopped:
                entry.startTime = now
                entry.pausedElapsed = 0
                entry.lastCompletedCycle = 0
            case .playing:
                return
            }
            entry.status = .playing
            map[layerID] = entry
        }
        bumpRevision()
    }

    public func pauseGIF(layerID: UUID, now: TimeInterval = Date().timeIntervalSinceReferenceDate) {
        gifStates.withLock { map in
            var entry = map[layerID] ?? GIFPlaybackEntry(status: .playing, startTime: now, pausedElapsed: 0, lastCompletedCycle: 0)
            if entry.status == .playing {
                entry.pausedElapsed = max(0, now - entry.startTime)
                entry.status = .paused
                map[layerID] = entry
            }
        }
        bumpRevision()
    }

    public func stopGIF(layerID: UUID, now: TimeInterval = Date().timeIntervalSinceReferenceDate) {
        gifStates.withLock { map in
            map[layerID] = GIFPlaybackEntry(status: .stopped, startTime: now, pausedElapsed: 0, lastCompletedCycle: 0)
        }
        bumpRevision()
    }

    /// Starts or restarts a GIF animation from frame 0 (used by GIF layer hotkeys).
    public func startOrRestartGIF(layerID: UUID, now: TimeInterval = Date().timeIntervalSinceReferenceDate) {
        gifStates.withLock { map in
            map[layerID] = GIFPlaybackEntry(status: .playing, startTime: now, pausedElapsed: 0, lastCompletedCycle: 0)
        }
        bumpRevision()
    }

    public func effectiveGIFElapsedTime(for layerID: UUID, now: TimeInterval = Date().timeIntervalSinceReferenceDate) -> TimeInterval {
        let gifDuration: TimeInterval? = cache.withLock { map in
            if case .animatedGIF(let gif) = map[layerID]?.asset, gif.totalDuration > 0 {
                return gif.totalDuration
            }
            return nil
        }

        let (elapsed, didCompleteCycle): (TimeInterval, Bool) = gifStates.withLock { map in
            guard var entry = map[layerID] else {
                if gifDuration != nil {
                    map[layerID] = GIFPlaybackEntry(status: .playing, startTime: now, pausedElapsed: 0, lastCompletedCycle: 0)
                }
                return (0, false)
            }
            switch entry.status {
            case .playing:
                let currentElapsed = max(0, now - entry.startTime)
                if let total = gifDuration, total > 0 {
                    let completedCycles = Int(floor(currentElapsed / total))
                    if completedCycles > entry.lastCompletedCycle {
                        entry.lastCompletedCycle = completedCycles
                        map[layerID] = entry
                        return (currentElapsed, true)
                    }
                }
                return (currentElapsed, false)
            case .paused:
                return (entry.pausedElapsed, false)
            case .stopped:
                return (0, false)
            }
        }

        if didCompleteCycle, let handler = onGIFPlaybackEndedLock.withLock({ $0 }) {
            handler(layerID)
        }
        return elapsed
    }

    /// Loads or returns cached `MediaImageAsset` for a security-scoped image bookmark.
    /// Returns optional refreshed bookmark data if macOS flagged the bookmark as stale.
    public func loadImage(
        for layerID: UUID,
        bookmark: Data
    ) throws -> (asset: MediaImageAsset, refreshedBookmark: Data?) {
        let hash = bookmark.hashValue
        if let existing = cache.withLock({ $0[layerID] }), existing.bookmarkHash == hash {
            return (existing.asset, nil)
        }

        let (asset, refreshed) = try BookmarkHelper.withResolvedBookmark(bookmark) { url in
            try Self.decodeImageFile(at: url)
        }

        cache.withLock { map in
            map[layerID] = CacheEntry(bookmarkHash: (refreshed ?? bookmark).hashValue, asset: asset)
        }
        bumpRevision()
        return (asset, refreshed)
    }

    /// Returns cached asset without triggering disk I/O (safe to call from the 60fps render loop).
    public func cachedAsset(for layerID: UUID) -> MediaImageAsset? {
        cache.withLock { $0[layerID]?.asset }
    }

    public func preload(layerID: UUID, data: Data) throws -> MediaImageAsset {
        let asset = try AnimatedGIFLoader.load(from: data)
        cache.withLock { map in
            map[layerID] = CacheEntry(bookmarkHash: data.hashValue, asset: asset)
        }
        bumpRevision()
        return asset
    }

    public func evict(layerID: UUID) {
        cache.withLock { _ = $0.removeValue(forKey: layerID) }
        gifStates.withLock { _ = $0.removeValue(forKey: layerID) }
        bumpRevision()
    }

    public func evictAll() {
        cache.withLock { $0.removeAll() }
        gifStates.withLock { $0.removeAll() }
        bumpRevision()
    }

    private static func decodeImageFile(at url: URL) throws -> MediaImageAsset {
        let ext = url.pathExtension.lowercased()
        if ext == "gif" {
            return try AnimatedGIFLoader.load(from: url)
        }
        if let ciImage = CIImage(contentsOf: url) {
            return .staticImage(SendableCIImage(image: ciImage))
        }
        return try AnimatedGIFLoader.load(from: url)
    }
}

// MARK: - Video Playback Layer Loader (AVPlayer + AVPlayerItemVideoOutput + Audio Tap)

/// Manages `AVPlayer` + `AVPlayerItemVideoOutput` (`kCVPixelFormatType_32BGRA`) for video playback layers
/// (`.mp4` / `.mov` / ProRes 4444 alpha) with playback options and audio routing to `AudioMixerEngine`.
public final class VideoLayerLoader: Sendable {
    private final class TapContext: @unchecked Sendable {
        let source: AudioSourceKind
        let mixer: AudioMixerEngine
        var asbd = AudioStreamBasicDescription()

        init(source: AudioSourceKind, mixer: AudioMixerEngine) {
            self.source = source
            self.mixer = mixer
        }
    }

    private final class PlayerEntry: @unchecked Sendable {
        let layerID: UUID
        let bookmarkHash: Int
        let securityScopedURL: URL
        let didStartAccessing: Bool
        let player: AVPlayer
        let videoOutput: AVPlayerItemVideoOutput
        var options: VideoPlaybackOptions
        var isFinished: Bool = false
        var endObserver: NSObjectProtocol?
        let mixer: AudioMixerEngine?
        let onPlaybackEnded: (@Sendable (UUID) -> Void)?

        init(
            layerID: UUID,
            bookmarkHash: Int,
            url: URL,
            didStartAccessing: Bool,
            options: VideoPlaybackOptions,
            mixer: AudioMixerEngine?,
            onPlaybackEnded: (@Sendable (UUID) -> Void)? = nil
        ) {
            self.layerID = layerID
            self.bookmarkHash = bookmarkHash
            self.securityScopedURL = url
            self.didStartAccessing = didStartAccessing
            self.options = options
            self.mixer = mixer
            self.onPlaybackEnded = onPlaybackEnded

            let pixelBufferAttrs: [String: Int] = [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)
            ]
            self.videoOutput = AVPlayerItemVideoOutput(pixelBufferAttributes: pixelBufferAttrs)

            let asset = AVURLAsset(url: url)
            let item = AVPlayerItem(asset: asset)
            item.add(videoOutput)
            self.player = AVPlayer(playerItem: item)
            self.player.actionAtItemEnd = .none
            self.player.isMuted = options.isMuted

            if let mixer {
                mixer.registerSource(.videoLayer(layerID: layerID), gain: 1.0, isMuted: options.isMuted)
                Self.attachAudioTap(to: item, asset: asset, layerID: layerID, mixer: mixer)
            }

            self.endObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: item,
                queue: nil
            ) { [weak self] _ in
                self?.handleDidReachEnd()
            }

            if options.autoPlay {
                player.play()
            }
        }

        deinit {
            if let endObserver {
                NotificationCenter.default.removeObserver(endObserver)
            }
            player.pause()
            mixer?.unregisterSource(.videoLayer(layerID: layerID))
            if didStartAccessing {
                securityScopedURL.stopAccessingSecurityScopedResource()
            }
        }

        func handleDidReachEnd() {
            if options.loop {
                isFinished = false
                player.seek(to: .zero)
                player.play()
            } else {
                isFinished = true
                player.pause()
            }
            onPlaybackEnded?(layerID)
        }

        func updateOptions(_ newOptions: VideoPlaybackOptions) {
            options = newOptions
            player.isMuted = newOptions.isMuted
            mixer?.updateGain(1.0, isMuted: newOptions.isMuted, for: .videoLayer(layerID: layerID))
        }

        func copyCurrentPixelBuffer() -> SendablePixelBuffer? {
            if isFinished && options.hideOnFinish {
                return nil
            }
            let itemTime = videoOutput.itemTime(forHostTime: CACurrentMediaTime())
            guard videoOutput.hasNewPixelBuffer(forItemTime: itemTime) || itemTime.isValid else {
                return nil
            }
            guard let pixelBuffer = videoOutput.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: nil) else {
                return nil
            }
            let hostTime = CMClockGetTime(CMClockGetHostTimeClock())
            return SendablePixelBuffer(pixelBuffer: pixelBuffer, hostTime: hostTime)
        }

        private static func attachAudioTap(
            to item: AVPlayerItem,
            asset: AVURLAsset,
            layerID: UUID,
            mixer: AudioMixerEngine
        ) {
            let itemBox = SendableBox(value: item)
            let assetBox = SendableBox(value: asset)

            Task {
                guard let audioTrack = try? await assetBox.value.loadTracks(withMediaType: .audio).first else {
                    return
                }
                let context = TapContext(source: .videoLayer(layerID: layerID), mixer: mixer)
                let retainedPtr = Unmanaged.passRetained(context).toOpaque()

                var callbacks = MTAudioProcessingTapCallbacks(
                    version: kMTAudioProcessingTapCallbacksVersion_0,
                    clientInfo: retainedPtr,
                    init: { _, clientInfo, tapStorageOut in
                        tapStorageOut.pointee = clientInfo
                    },
                    finalize: { tap in
                        let ptr = MTAudioProcessingTapGetStorage(tap)
                        Unmanaged<TapContext>.fromOpaque(ptr).release()
                    },
                    prepare: { tap, _, processingFormat in
                        let ptr = MTAudioProcessingTapGetStorage(tap)
                        let ctx = Unmanaged<TapContext>.fromOpaque(ptr).takeUnretainedValue()
                        ctx.asbd = processingFormat.pointee
                    },
                    unprepare: nil,
                    process: { tap, numberFrames, _, bufferListInOut, numberFramesOut, flagsOut in
                        let status = MTAudioProcessingTapGetSourceAudio(
                            tap,
                            numberFrames,
                            bufferListInOut,
                            flagsOut,
                            nil,
                            numberFramesOut
                        )
                        guard status == noErr, numberFramesOut.pointee > 0 else { return }

                        let ptr = MTAudioProcessingTapGetStorage(tap)
                        let ctx = Unmanaged<TapContext>.fromOpaque(ptr).takeUnretainedValue()
                        let frames = Int(numberFramesOut.pointee)
                        let abl = UnsafeMutableAudioBufferListPointer(bufferListInOut)

                        let stereo = VideoLayerLoader.extractStereoFloat32(
                            from: abl,
                            asbd: ctx.asbd,
                            frameCount: frames
                        )
                        if !stereo.isEmpty {
                            let hostTime = CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock()))
                            ctx.mixer.ingestInterleavedStereo(stereo, source: ctx.source, hostTimeSeconds: hostTime)
                        }

                        // Zero direct AVPlayer speaker playback so audio routes cleanly through AudioMixerEngine.
                        for buffer in abl {
                            if let data = buffer.mData {
                                memset(data, 0, Int(buffer.mDataByteSize))
                            }
                        }
                    }
                )

                var tap: MTAudioProcessingTap?
                let err = MTAudioProcessingTapCreate(
                    kCFAllocatorDefault,
                    &callbacks,
                    kMTAudioProcessingTapCreationFlag_PostEffects,
                    &tap
                )
                guard err == noErr, let tap else {
                    Unmanaged<TapContext>.fromOpaque(retainedPtr).release()
                    return
                }

                let params = AVMutableAudioMixInputParameters(track: audioTrack)
                params.audioTapProcessor = tap
                let audioMix = AVMutableAudioMix()
                audioMix.inputParameters = [params]
                let mixBox = SendableBox(value: audioMix)
                await MainActor.run {
                    itemBox.value.audioMix = mixBox.value
                }
            }
        }
    }

    private let entries = OSAllocatedUnfairLock<[UUID: PlayerEntry]>(initialState: [:])
    private let latestFrames = LatestFrameStore<UUID, SendablePixelBuffer>()
    private let onPlaybackEndedLock = OSAllocatedUnfairLock<(@Sendable (UUID) -> Void)?>(initialState: nil)
    private let revisionLock = OSAllocatedUnfairLock<UInt64>(initialState: 0)
    private let mixer: AudioMixerEngine?

    public init(mixer: AudioMixerEngine? = nil) {
        self.mixer = mixer
    }

    /// Monotonically incremented whenever a video is loaded, unloaded, seeked, or changes playback state.
    public var revision: UInt64 {
        revisionLock.withLock { $0 }
    }

    private func bumpRevision() {
        revisionLock.withLock { $0 &+= 1 }
    }

    /// Returns `true` if `layerID` has a loaded video that is actively playing or still buffering its initial frame.
    public func isActivelyPlaying(layerID: UUID) -> Bool {
        guard let entry = entries.withLock({ $0[layerID] }) else { return false }
        if entry.isFinished && entry.player.rate == 0 {
            return false
        }
        if entry.player.rate > 0 || entry.player.timeControlStatus != .paused {
            return true
        }
        if entry.player.currentItem?.status == .unknown {
            return true
        }
        return false
    }

    public func setOnPlaybackEnded(_ handler: (@Sendable (UUID) -> Void)?) {
        onPlaybackEndedLock.withLock { $0 = handler }
    }

    /// Loads or updates a video playback layer from its security-scoped bookmark.
    /// Returns refreshed bookmark data if macOS flagged the bookmark as stale.
    public func loadVideo(
        for layerID: UUID,
        bookmark: Data,
        options: VideoPlaybackOptions
    ) throws -> Data? {
        let hash = bookmark.hashValue
        if let existing = entries.withLock({ $0[layerID] }), existing.bookmarkHash == hash {
            existing.updateOptions(options)
            bumpRevision()
            return nil
        }

        var isStale = false
        let url = try URL(
            resolvingBookmarkData: bookmark,
            options: .withSecurityScope,
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )
        let started = url.startAccessingSecurityScopedResource()
        let refreshed = isStale ? try? BookmarkHelper.createBookmark(for: url) : nil

        let entry = PlayerEntry(
            layerID: layerID,
            bookmarkHash: (refreshed ?? bookmark).hashValue,
            url: url,
            didStartAccessing: started,
            options: options,
            mixer: mixer,
            onPlaybackEnded: { [weak self] endedLayerID in
                self?.bumpRevision()
                if let handler = self?.onPlaybackEndedLock.withLock({ $0 }) {
                    handler(endedLayerID)
                }
            }
        )
        entries.withLock { map in
            map[layerID] = entry
        }
        bumpRevision()
        return refreshed
    }

    /// Handles visibility toggles (respects `resetOnShow` and `autoPlay`).
    public func setVisible(_ visible: Bool, for layerID: UUID) {
        guard let entry = entries.withLock({ $0[layerID] }) else { return }
        if visible {
            if entry.options.resetOnShow {
                entry.isFinished = false
                entry.player.seek(to: .zero)
            }
            if entry.options.autoPlay {
                entry.player.play()
            }
        } else {
            entry.player.pause()
        }
        bumpRevision()
    }

    public func play(layerID: UUID) {
        guard let entry = entries.withLock({ $0[layerID] }) else { return }
        if entry.isFinished {
            entry.isFinished = false
            entry.player.seek(to: .zero)
        }
        entry.player.play()
        bumpRevision()
    }

    public func pause(layerID: UUID) {
        entries.withLock { $0[layerID] }?.player.pause()
        bumpRevision()
    }

    public func togglePlayPause(layerID: UUID) {
        guard let entry = entries.withLock({ $0[layerID] }) else { return }
        if entry.player.rate > 0 {
            entry.player.pause()
            bumpRevision()
        } else {
            play(layerID: layerID)
        }
    }

    public func playbackStatus(for layerID: UUID) -> MediaPlaybackStatus {
        guard let entry = entries.withLock({ $0[layerID] }) else { return .stopped }
        if entry.player.rate > 0 {
            return .playing
        }
        let secs = entry.player.currentTime().seconds
        if entry.isFinished || !secs.isFinite || secs <= 0.05 {
            return .stopped
        }
        return .paused
    }

    public func stop(layerID: UUID) {
        guard let entry = entries.withLock({ $0[layerID] }) else { return }
        entry.player.pause()
        entry.isFinished = false
        entry.player.seek(to: .zero)
        bumpRevision()
    }

    public func rewind(layerID: UUID) {
        guard let entry = entries.withLock({ $0[layerID] }) else { return }
        entry.isFinished = false
        entry.player.seek(to: .zero)
        bumpRevision()
    }

    public func seek(layerID: UUID, to seconds: TimeInterval) {
        guard let entry = entries.withLock({ $0[layerID] }) else { return }
        let clamped = max(0, seconds)
        entry.isFinished = false
        let target = CMTime(seconds: clamped, preferredTimescale: 600)
        entry.player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        bumpRevision()
    }

    public func currentPositionSeconds(for layerID: UUID) -> TimeInterval {
        guard let entry = entries.withLock({ $0[layerID] }) else { return 0 }
        let secs = entry.player.currentTime().seconds
        return secs.isFinite && secs >= 0 ? secs : 0
    }

    public func durationSeconds(for layerID: UUID) -> TimeInterval {
        guard let entry = entries.withLock({ $0[layerID] }),
              let item = entry.player.currentItem else { return 0 }
        let secs = item.duration.seconds
        return secs.isFinite && secs > 0 ? secs : 0
    }

    public func shouldRender(layerID: UUID) -> Bool {
        guard let entry = entries.withLock({ $0[layerID] }) else { return false }
        return !(entry.isFinished && entry.options.hideOnFinish)
    }

    /// Polls the video layer for a fresh frame or falls back to the last decoded frame while visible.
    public func currentFrame(for layerID: UUID) -> SendablePixelBuffer? {
        guard let entry = entries.withLock({ $0[layerID] }) else { return nil }
        if entry.isFinished && entry.options.hideOnFinish {
            return nil
        }
        if let fresh = entry.copyCurrentPixelBuffer() {
            latestFrames.update(fresh, for: layerID)
            return fresh
        }
        return latestFrames.frame(for: layerID)
    }

    public func unload(layerID: UUID) {
        entries.withLock { _ = $0.removeValue(forKey: layerID) }
        latestFrames.removeFrame(for: layerID)
        bumpRevision()
    }

    public func unloadAll() {
        entries.withLock { $0.removeAll() }
        latestFrames.removeAll()
        bumpRevision()
    }

    fileprivate static func extractStereoFloat32(
        from abl: UnsafeMutableAudioBufferListPointer,
        asbd: AudioStreamBasicDescription,
        frameCount: Int
    ) -> [Float] {
        guard frameCount > 0, abl.count > 0 else { return [] }
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        guard isFloat && asbd.mBitsPerChannel == 32 else { return [] }

        var stereo = [Float](repeating: 0, count: frameCount * 2)
        if isNonInterleaved {
            guard let ch0 = abl[0].mData?.assumingMemoryBound(to: Float.self) else { return [] }
            let ch1 = (abl.count > 1 ? abl[1].mData?.assumingMemoryBound(to: Float.self) : nil) ?? ch0
            for i in 0..<frameCount {
                stereo[i * 2] = ch0[i]
                stereo[i * 2 + 1] = ch1[i]
            }
        } else {
            guard let data = abl[0].mData?.assumingMemoryBound(to: Float.self) else { return [] }
            let ch = max(1, Int(asbd.mChannelsPerFrame))
            for i in 0..<frameCount {
                let l = data[i * ch]
                let r = ch > 1 ? data[i * ch + 1] : l
                stereo[i * 2] = l
                stereo[i * 2 + 1] = r
            }
        }
        return stereo
    }
}

// MARK: - Text / Lower-Third Layer Renderer

/// Renders `TextOverlayStyle` layers into cached `CIImage` textures for GPU compositing.
public final class TextLayerRenderer: Sendable {
    private struct CacheKey: Hashable, Sendable {
        let content: String
        let style: TextOverlayStyle
        let maxWidth: Int
    }

    private let cache = OSAllocatedUnfairLock<[CacheKey: SendableCIImage]>(initialState: [:])

    public init() {}

    public func render(
        content: String,
        style: TextOverlayStyle,
        maxWidth: CGFloat = 1600
    ) -> SendableCIImage? {
        let key = CacheKey(content: content, style: style, maxWidth: Int(maxWidth.rounded()))
        if let cached = cache.withLock({ $0[key] }) {
            return cached
        }

        guard let rendered = Self.renderImage(content: content, style: style, maxWidth: maxWidth) else {
            return nil
        }
        let wrapped = SendableCIImage(image: rendered)
        cache.withLock { map in
            if map.count > 64 {
                map.removeAll(keepingCapacity: true)
            }
            map[key] = wrapped
        }
        return wrapped
    }

    public func clearCache() {
        cache.withLock { $0.removeAll() }
    }

    public static func parseHexColor(_ hex: String) -> NSColor? {
        let cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
        guard cleaned.count == 6 || cleaned.count == 8,
              let value = UInt64(cleaned, radix: 16) else {
            return nil
        }

        if cleaned.count == 6 {
            let r = CGFloat((value & 0xFF0000) >> 16) / 255.0
            let g = CGFloat((value & 0x00FF00) >> 8) / 255.0
            let b = CGFloat(value & 0x0000FF) / 255.0
            return NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
        } else {
            let r = CGFloat((value & 0xFF000000) >> 24) / 255.0
            let g = CGFloat((value & 0x00FF0000) >> 16) / 255.0
            let b = CGFloat((value & 0x0000FF00) >> 8) / 255.0
            let a = CGFloat(value & 0x000000FF) / 255.0
            return NSColor(srgbRed: r, green: g, blue: b, alpha: a)
        }
    }

    public static func hexString(from color: NSColor) -> String {
        let srgb = color.usingColorSpace(.sRGB) ?? color
        return hexString(
            red: srgb.redComponent,
            green: srgb.greenComponent,
            blue: srgb.blueComponent,
            alpha: srgb.alphaComponent
        )
    }

    public static func hexString(red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat) -> String {
        let r = Int(round(max(0, min(1, red)) * 255.0))
        let g = Int(round(max(0, min(1, green)) * 255.0))
        let b = Int(round(max(0, min(1, blue)) * 255.0))
        let a = Int(round(max(0, min(1, alpha)) * 255.0))
        return String(format: "#%02X%02X%02X%02X", r, g, b, a)
    }

    public static func encodeRTF(from attributedString: NSAttributedString) -> Data? {
        guard attributedString.length > 0 else { return nil }
        let range = NSRange(location: 0, length: attributedString.length)
        return try? attributedString.data(
            from: range,
            documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]
        )
    }

    public static func makeAttributedString(
        content: String,
        style: TextOverlayStyle,
        includeShadow: Bool = true
    ) -> NSMutableAttributedString {
        let displayText = content.isEmpty ? " " : content
        let baseFont = NSFont(name: style.fontName, size: style.fontSize)
            ?? NSFont.boldSystemFont(ofSize: style.fontSize)
        let textColor = parseHexColor(style.textColorHex) ?? .white

        let paragraphStyle = NSMutableParagraphStyle()
        switch style.alignment {
        case .leading: paragraphStyle.alignment = .left
        case .center: paragraphStyle.alignment = .center
        case .trailing: paragraphStyle.alignment = .right
        }
        paragraphStyle.lineHeightMultiple = max(0.8, min(2.5, style.lineHeightMultiple))

        let mutable: NSMutableAttributedString
        if let rtfData = style.richTextRTFData,
           let decoded = NSAttributedString(rtf: rtfData, documentAttributes: nil),
           decoded.length > 0 {
            mutable = NSMutableAttributedString(attributedString: decoded)
        } else {
            mutable = NSMutableAttributedString(
                string: displayText,
                attributes: [
                    .font: baseFont,
                    .foregroundColor: textColor
                ]
            )
        }

        let fullRange = NSRange(location: 0, length: mutable.length)
        mutable.addAttribute(.paragraphStyle, value: paragraphStyle, range: fullRange)

        if includeShadow && style.hasDropShadow && style.shadowIntensity > 0 {
            let shadow = makeDropShadow(style: style, intensityFraction: min(1.0, max(0.0, style.shadowIntensity / 100.0)))
            mutable.addAttribute(.shadow, value: shadow, range: fullRange)
        } else {
            mutable.removeAttribute(.shadow, range: fullRange)
        }

        return mutable
    }

    public static func makeDropShadow(style: TextOverlayStyle, intensityFraction: CGFloat) -> NSShadow {
        let clampedOffset = max(0, min(50, style.shadowOffsetDistance))
        let clampedBlur = max(0, min(50, style.shadowBlurRadius))
        let clampedAlpha = max(0, min(1, intensityFraction))
        let radians = style.shadowAngleDegrees * .pi / 180.0
        // AppKit non-flipped coordinates: +x is right, -y is down (so 90° casts downward).
        let dx = cos(radians) * clampedOffset
        let dy = -sin(radians) * clampedOffset

        let shadow = NSShadow()
        shadow.shadowOffset = NSSize(width: dx, height: dy)
        shadow.shadowBlurRadius = clampedBlur
        shadow.shadowColor = NSColor.black.withAlphaComponent(clampedAlpha)
        return shadow
    }

    private static func renderImage(
        content: String,
        style: TextOverlayStyle,
        maxWidth: CGFloat
    ) -> CIImage? {
        let textColor = parseHexColor(style.textColorHex) ?? .white
        let attrString = makeAttributedString(content: content, style: style, includeShadow: true)

        let shadowMargin: CGFloat = (style.hasDropShadow && style.shadowIntensity > 0)
            ? ceil(max(0, min(50, style.shadowOffsetDistance)) + max(0, min(50, style.shadowBlurRadius)) * 0.5)
            : 0
        let horizontalPad = max(0, style.horizontalPadding) + shadowMargin
        let verticalPad = max(0, style.verticalPadding) + shadowMargin
        let constrainedWidth = max(40, maxWidth - horizontalPad * 2)
        let measured = attrString.boundingRect(
            with: NSSize(width: constrainedWidth, height: 10_000),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )

        let textWidth = ceil(max(1, measured.width))
        let textHeight = ceil(max(1, measured.height))
        let accentBarWidth: CGFloat = style.isLowerThird ? 8 : 0
        let totalWidth = max(2, Int(ceil(textWidth + horizontalPad * 2 + accentBarWidth)))
        let totalHeight = max(2, Int(ceil(textHeight + verticalPad * 2)))

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: totalWidth,
            height: totalHeight,
            bitsPerComponent: 8,
            bytesPerRow: totalWidth * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        ctx.clear(CGRect(x: 0, y: 0, width: totalWidth, height: totalHeight))

        let fullRect = CGRect(x: 0, y: 0, width: CGFloat(totalWidth), height: CGFloat(totalHeight))
        if let bgHex = style.backgroundColorHex, let bgColor = parseHexColor(bgHex) {
            let radius: CGFloat = style.isLowerThird ? 6 : 12
            let path = CGPath(roundedRect: fullRect, cornerWidth: radius, cornerHeight: radius, transform: nil)
            ctx.setFillColor(bgColor.cgColor)
            ctx.addPath(path)
            ctx.fillPath()
        }

        if style.isLowerThird {
            ctx.setFillColor(textColor.cgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: accentBarWidth, height: CGFloat(totalHeight)))
        }

        // Draw NSAttributedString using NSGraphicsContext flipped to match standard text rendering.
        let nsContext = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsContext
        let drawRect = CGRect(
            x: accentBarWidth + horizontalPad,
            y: verticalPad,
            width: textWidth,
            height: textHeight
        )
        // For intensities above 100% (101–200%), draw a boosted under-pass so the shadow deepens cleanly.
        if style.hasDropShadow && style.shadowIntensity > 100 {
            let extraFraction = min(1.0, (style.shadowIntensity - 100.0) / 100.0)
            let boostString = NSMutableAttributedString(attributedString: attrString)
            let fullRange = NSRange(location: 0, length: boostString.length)
            boostString.addAttribute(.shadow, value: makeDropShadow(style: style, intensityFraction: extraFraction), range: fullRange)
            boostString.draw(with: drawRect, options: [.usesLineFragmentOrigin, .usesFontLeading])
        }
        attrString.draw(with: drawRect, options: [.usesLineFragmentOrigin, .usesFontLeading])
        NSGraphicsContext.restoreGraphicsState()

        guard let cgImage = ctx.makeImage() else { return nil }
        return CIImage(cgImage: cgImage)
    }
}
