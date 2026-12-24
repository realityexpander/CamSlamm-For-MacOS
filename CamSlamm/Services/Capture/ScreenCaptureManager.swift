import CoreMedia
import CoreVideo
import Foundation
import Observation
import ScreenCaptureKit

private struct SendableContentFilter: @unchecked Sendable {
    let filter: SCContentFilter
}

/// Sandbox-compliant ScreenCaptureKit picker wrapper (`SCContentSharingPicker`).
@MainActor
public final class SandboxScreenPicker: NSObject, SCContentSharingPickerObserver {
    private let picker = SCContentSharingPicker.shared
    public var onFilterSelected: ((SCContentFilter) -> Void)?
    public var onCancelled: (() -> Void)?
    public var onFailed: ((Error) -> Void)?

    public override init() {
        super.init()
    }

    public func presentPicker(for existingStream: SCStream? = nil) {
        var config = SCContentSharingPickerConfiguration()
        config.allowedPickerModes = [.singleWindow, .singleDisplay]
        config.allowsChangingSelectedContent = true

        picker.defaultConfiguration = config
        picker.isActive = true
        picker.add(self)

        if let existingStream {
            picker.present(for: existingStream)
        } else {
            picker.present()
        }
    }

    public func deactivate() {
        picker.remove(self)
        picker.isActive = false
    }

    public nonisolated func contentSharingPicker(
        _ picker: SCContentSharingPicker,
        didUpdateWith filter: SCContentFilter,
        for stream: SCStream?
    ) {
        let wrapped = SendableContentFilter(filter: filter)
        Task { @MainActor [weak self] in
            self?.onFilterSelected?(wrapped.filter)
        }
    }

    public nonisolated func contentSharingPicker(
        _ picker: SCContentSharingPicker,
        didCancelFor stream: SCStream?
    ) {
        Task { @MainActor [weak self] in
            self?.onCancelled?()
        }
    }

    public nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) {
        Task { @MainActor [weak self] in
            self?.onFailed?(error)
        }
    }
}

/// Manages sandbox-safe display/window capture + internal system audio via `ScreenCaptureKit`.
/// Because `SCContentFilter` is not `Codable` across launches, `needsSelection` starts as `true`
/// so scenes with Screen Share layers show a non-blocking re-pick prompt until selected.
@Observable
@MainActor
public final class ScreenCaptureManager {
    public static let screenFrameKey = "screenShare"

    public private(set) var isCapturing: Bool = false
    public private(set) var needsSelection: Bool = true
    public private(set) var activeContentSize: CGSize = .zero
    public private(set) var lastErrorMessage: String?

    /// Thread-safe latest screen frame store for 60fps compositor reads.
    public let frameStore = LatestFrameStore<String, SendablePixelBuffer>()

    @ObservationIgnored public let mixer: AudioMixerEngine
    @ObservationIgnored private let picker = SandboxScreenPicker()
    @ObservationIgnored private var stream: SCStream?
    @ObservationIgnored private var currentFilter: SCContentFilter?
    @ObservationIgnored private var outputProxy: ScreenStreamOutputProxy?
    @ObservationIgnored private var targetResolution: VideoResolution = .fhd1080p60
    @ObservationIgnored private var captureSystemAudio: Bool = true

    public init(mixer: AudioMixerEngine) {
        self.mixer = mixer
        configurePickerCallbacks()
    }

    public func presentContentPicker() {
        picker.presentPicker(for: stream)
    }

    public func updateCaptureSettings(
        resolution: VideoResolution,
        captureSystemAudio: Bool,
        systemAudioGain: Float = 1.0
    ) async {
        self.targetResolution = resolution
        self.captureSystemAudio = captureSystemAudio
        mixer.registerSource(.systemAudio, gain: systemAudioGain, isMuted: !captureSystemAudio)

        guard let stream, let filter = currentFilter else { return }
        let config = makeStreamConfiguration(for: filter)
        do {
            try await Self.updateConfiguration(config, on: stream)
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    public func stopCapture() async {
        guard let activeStream = stream else {
            isCapturing = false
            return
        }
        do {
            try await Self.stopStream(activeStream)
        } catch {
            lastErrorMessage = error.localizedDescription
        }
        stream = nil
        outputProxy = nil
        currentFilter = nil
        isCapturing = false
        needsSelection = true
        activeContentSize = .zero
        frameStore.removeFrame(for: Self.screenFrameKey)
        picker.deactivate()
    }

    public func latestScreenFrame() -> SendablePixelBuffer? {
        frameStore.frame(for: Self.screenFrameKey)
    }

    // MARK: - Private

    private static func startStream(_ stream: SCStream) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            stream.startCapture { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    private static func stopStream(_ stream: SCStream) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            stream.stopCapture { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    private static func updateFilter(_ filter: SCContentFilter, on stream: SCStream) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            stream.updateContentFilter(filter) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    private static func updateConfiguration(_ config: SCStreamConfiguration, on stream: SCStream) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            stream.updateConfiguration(config) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    private func configurePickerCallbacks() {
        picker.onFilterSelected = { [weak self] filter in
            guard let self else { return }
            Task { @MainActor in
                await self.applySelectedFilter(filter)
            }
        }
        picker.onCancelled = { [weak self] in
            guard let self else { return }
            if self.stream == nil {
                self.needsSelection = true
            }
        }
        picker.onFailed = { [weak self] error in
            self?.lastErrorMessage = error.localizedDescription
        }
    }

    private func applySelectedFilter(_ filter: SCContentFilter) async {
        currentFilter = filter
        needsSelection = false
        lastErrorMessage = nil

        let config = makeStreamConfiguration(for: filter)
        activeContentSize = CGSize(width: config.width, height: config.height)

        if let existingStream = stream {
            do {
                try await Self.updateFilter(filter, on: existingStream)
                try await Self.updateConfiguration(config, on: existingStream)
                isCapturing = true
            } catch {
                lastErrorMessage = error.localizedDescription
            }
            return
        }

        let proxy = ScreenStreamOutputProxy(
            frameStore: frameStore,
            mixer: mixer,
            onStoppedWithError: { [weak self] message in
                Task { @MainActor [weak self] in
                    self?.handleStreamStopped(errorMessage: message)
                }
            }
        )
        let newStream = SCStream(filter: filter, configuration: config, delegate: proxy)
        let videoQueue = DispatchQueue(label: "com.camslamm.screen.video", qos: .userInteractive)
        let audioQueue = DispatchQueue(label: "com.camslamm.screen.audio", qos: .userInteractive)

        do {
            try newStream.addStreamOutput(proxy, type: .screen, sampleHandlerQueue: videoQueue)
            try newStream.addStreamOutput(proxy, type: .audio, sampleHandlerQueue: audioQueue)
            try await Self.startStream(newStream)

            self.outputProxy = proxy
            self.stream = newStream
            self.isCapturing = true
            mixer.registerSource(.systemAudio, gain: 1.0, isMuted: !captureSystemAudio)
        } catch {
            self.lastErrorMessage = error.localizedDescription
            self.isCapturing = false
            self.needsSelection = true
        }
    }

    private func handleStreamStopped(errorMessage: String) {
        stream = nil
        outputProxy = nil
        currentFilter = nil
        isCapturing = false
        needsSelection = true
        lastErrorMessage = errorMessage
        frameStore.removeFrame(for: Self.screenFrameKey)
    }

    private func makeStreamConfiguration(for filter: SCContentFilter) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        let scale = CGFloat(filter.pointPixelScale)
        let rawWidth = max(640, Int((filter.contentRect.width * scale).rounded()))
        let rawHeight = max(360, Int((filter.contentRect.height * scale).rounded()))

        let maxDim: (width: Int, height: Int, fps: Int32) = switch targetResolution {
        case .fhd1080p60: (1920, 1080, 60)
        case .uhd4K30: (3840, 2160, 30)
        }

        // Preserve aspect ratio within target canvas ceiling and keep even pixel dimensions.
        let widthRatio = Double(maxDim.width) / Double(rawWidth)
        let heightRatio = Double(maxDim.height) / Double(rawHeight)
        let fitScale = min(1.0, min(widthRatio, heightRatio))
        let fittedWidth = max(2, (Int(Double(rawWidth) * fitScale) / 2) * 2)
        let fittedHeight = max(2, (Int(Double(rawHeight) * fitScale) / 2) * 2)

        config.width = fittedWidth
        config.height = fittedHeight
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.minimumFrameInterval = CMTime(value: 1, timescale: maxDim.fps)
        config.queueDepth = 4
        config.showsCursor = true
        config.capturesAudio = captureSystemAudio
        config.excludesCurrentProcessAudio = true
        config.sampleRate = Int(AudioCanonicalFormat.sampleRate)
        config.channelCount = AudioCanonicalFormat.channelCount
        return config
    }
}

private final class ScreenStreamOutputProxy: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let frameStore: LatestFrameStore<String, SendablePixelBuffer>
    private let mixer: AudioMixerEngine
    private let onStoppedWithError: @Sendable (String) -> Void

    init(
        frameStore: LatestFrameStore<String, SendablePixelBuffer>,
        mixer: AudioMixerEngine,
        onStoppedWithError: @escaping @Sendable (String) -> Void
    ) {
        self.frameStore = frameStore
        self.mixer = mixer
        self.onStoppedWithError = onStoppedWithError
        super.init()
    }

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        guard CMSampleBufferIsValid(sampleBuffer) else { return }

        switch type {
        case .screen:
            guard isCompleteScreenFrame(sampleBuffer),
                  let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
                return
            }
            let hostTime = CMClockGetTime(CMClockGetHostTimeClock())
            let wrapped = SendablePixelBuffer(pixelBuffer: pixelBuffer, hostTime: hostTime)
            frameStore.update(wrapped, for: ScreenCaptureManager.screenFrameKey)

        case .audio:
            mixer.ingestSampleBuffer(sampleBuffer, source: .systemAudio)

        @unknown default:
            break
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onStoppedWithError(error.localizedDescription)
    }

    private func isCompleteScreenFrame(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let first = attachments.first,
              let statusRaw = first[.status] as? Int,
              let status = SCFrameStatus(rawValue: statusRaw) else {
            return true
        }
        return status == .complete
    }
}
