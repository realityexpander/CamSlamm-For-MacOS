import AppKit
import CoreMedia
import CoreVideo
import Foundation
import Observation
import ScreenCaptureKit

private struct SendableContentFilter: @unchecked Sendable {
    let filter: SCContentFilter
}

private struct SendableShareableContent: @unchecked Sendable {
    let content: SCShareableContent
}

public enum DesktopSourceKind: String, Codable, Hashable, Sendable {
    case display
    case window
}

public struct ShareableDesktopSource: Identifiable, Hashable, Sendable {
    public let id: String
    public let kind: DesktopSourceKind
    public let title: String
    public let subtitle: String
    public let appName: String?
    public let bundleIdentifier: String?
    public let pixelSize: CGSize
    public let displayID: CGDirectDisplayID?
    public let windowID: CGWindowID?

    public init(
        id: String,
        kind: DesktopSourceKind,
        title: String,
        subtitle: String,
        appName: String? = nil,
        bundleIdentifier: String? = nil,
        pixelSize: CGSize,
        displayID: CGDirectDisplayID? = nil,
        windowID: CGWindowID? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.subtitle = subtitle
        self.appName = appName
        self.bundleIdentifier = bundleIdentifier
        self.pixelSize = pixelSize
        self.displayID = displayID
        self.windowID = windowID
    }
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
/// Supports both a primary full-screen Screen Share stream (`screenFrameKey`) and multiple
/// independent per-layer Desktop / Application Window streams for Compositing overlays.
@Observable
@MainActor
public final class ScreenCaptureManager {
    public nonisolated static let screenFrameKey = "screenShare"
    public nonisolated static let displayKeyPrefix = "display:"
    public nonisolated static let windowKeyPrefix = "window:"

    public nonisolated static func displayKey(for displayID: CGDirectDisplayID) -> String {
        "\(displayKeyPrefix)\(displayID)"
    }

    public nonisolated static func windowKey(for windowID: CGWindowID) -> String {
        "\(windowKeyPrefix)\(windowID)"
    }

    public nonisolated static func isPerLayerSourceKey(_ key: String) -> Bool {
        key.hasPrefix(displayKeyPrefix) || key.hasPrefix(windowKeyPrefix)
    }

    /// Computes a centered normalized (0...1) initial frame on a 16:9 canvas that preserves the
    /// visual aspect ratio of the chosen display or application window.
    public nonisolated static func normalizedInitialFrame(for pixelSize: CGSize) -> CGRect {
        let canvasAspect: CGFloat = 16.0 / 9.0
        let safeW = max(1, pixelSize.width)
        let safeH = max(1, pixelSize.height)
        let sourceAspect = safeW / safeH

        var normW: CGFloat = 0.62
        var normH: CGFloat = normW * canvasAspect / sourceAspect
        if normH > 0.65 {
            normH = 0.65
            normW = normH * sourceAspect / canvasAspect
        }
        normW = max(0.15, min(0.85, normW))
        normH = max(0.15, min(0.85, normH))
        return CGRect(
            x: (1.0 - normW) * 0.5,
            y: (1.0 - normH) * 0.5,
            width: normW,
            height: normH
        )
    }

    public private(set) var isCapturing: Bool = false
    public private(set) var needsSelection: Bool = true
    public private(set) var activeContentSize: CGSize = .zero
    public private(set) var lastErrorMessage: String?
    public private(set) var shareableDisplays: [ShareableDesktopSource] = []
    public private(set) var shareableWindows: [ShareableDesktopSource] = []
    public private(set) var isRefreshingSources: Bool = false

    /// Thread-safe latest screen frame store for 60fps compositor reads.
    public let frameStore = LatestFrameStore<String, SendablePixelBuffer>()

    @ObservationIgnored public let mixer: AudioMixerEngine
    @ObservationIgnored private let picker = SandboxScreenPicker()
    @ObservationIgnored private var stream: SCStream?
    @ObservationIgnored private var currentFilter: SCContentFilter?
    @ObservationIgnored private var outputProxy: ScreenStreamOutputProxy?
    @ObservationIgnored private var targetResolution: VideoResolution = .fhd1080p60
    @ObservationIgnored private var captureSystemAudio: Bool = true

    private struct LayerStreamEntry {
        let stream: SCStream
        let proxy: ScreenStreamOutputProxy
        let filter: SCContentFilter
    }

    @ObservationIgnored private var cachedDisplays: [CGDirectDisplayID: SCDisplay] = [:]
    @ObservationIgnored private var cachedWindows: [CGWindowID: SCWindow] = [:]
    @ObservationIgnored private var layerStreams: [String: LayerStreamEntry] = [:]

    public init(mixer: AudioMixerEngine) {
        self.mixer = mixer
        configurePickerCallbacks()
    }

    public func presentContentPicker() {
        picker.presentPicker(for: stream)
    }

    // MARK: - Shareable Desktops & Application Windows Enumeration

    public func refreshShareableSources() async {
        isRefreshingSources = true
        defer { isRefreshingSources = false }

        do {
            let wrapped = try await Self.fetchShareableContent()
            let content = wrapped.content

            // Map displayID -> localized NSScreen name when available
            var screenNamesByID: [CGDirectDisplayID: String] = [:]
            for screen in NSScreen.screens {
                if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                    let id = CGDirectDisplayID(num.uint32Value)
                    let name = screen.localizedName.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !name.isEmpty {
                        screenNamesByID[id] = name
                    }
                }
            }

            var newDisplays: [ShareableDesktopSource] = []
            var newDisplayMap: [CGDirectDisplayID: SCDisplay] = [:]
            for (index, display) in content.displays.enumerated() {
                newDisplayMap[display.displayID] = display
                let key = Self.displayKey(for: display.displayID)
                let localized = screenNamesByID[display.displayID]
                let title = localized.map { "Desktop \(index + 1) — \($0)" } ?? "Desktop \(index + 1)"
                let subtitle = "\(display.width) × \(display.height)"
                newDisplays.append(
                    ShareableDesktopSource(
                        id: key,
                        kind: .display,
                        title: title,
                        subtitle: subtitle,
                        pixelSize: CGSize(width: max(1, display.width), height: max(1, display.height)),
                        displayID: display.displayID
                    )
                )
            }

            let ownBundleID = Bundle.main.bundleIdentifier
            var newWindows: [ShareableDesktopSource] = []
            var newWindowMap: [CGWindowID: SCWindow] = [:]
            for window in content.windows {
                guard window.windowLayer == 0,
                      window.isOnScreen,
                      window.frame.width >= 80,
                      window.frame.height >= 80 else {
                    continue
                }
                if let ownBundleID, window.owningApplication?.bundleIdentifier == ownBundleID {
                    continue
                }
                let appName = window.owningApplication?.applicationName.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let rawTitle = (window.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !appName.isEmpty || !rawTitle.isEmpty else { continue }

                newWindowMap[window.windowID] = window
                let key = Self.windowKey(for: window.windowID)
                let displayTitle: String
                if !appName.isEmpty && !rawTitle.isEmpty && rawTitle != appName {
                    displayTitle = "\(appName) — \(rawTitle)"
                } else if !rawTitle.isEmpty {
                    displayTitle = rawTitle
                } else {
                    displayTitle = appName
                }
                let w = Int(window.frame.width.rounded())
                let h = Int(window.frame.height.rounded())
                let subtitle = appName.isEmpty ? "\(w) × \(h)" : "\(appName) • \(w) × \(h)"

                newWindows.append(
                    ShareableDesktopSource(
                        id: key,
                        kind: .window,
                        title: displayTitle,
                        subtitle: subtitle,
                        appName: appName.isEmpty ? nil : appName,
                        bundleIdentifier: window.owningApplication?.bundleIdentifier,
                        pixelSize: CGSize(width: max(80, window.frame.width), height: max(80, window.frame.height)),
                        windowID: window.windowID
                    )
                )
            }

            newWindows.sort { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }

            cachedDisplays = newDisplayMap
            cachedWindows = newWindowMap
            shareableDisplays = newDisplays
            shareableWindows = newWindows
            lastErrorMessage = nil
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    // MARK: - Per-Layer Desktop / Window Capture Streams

    public func syncLayerCaptures(requiredSourceKeys: Set<String>) async {
        let desired = requiredSourceKeys.filter { Self.isPerLayerSourceKey($0) }

        // Stop streams no longer needed by any active layer
        let staleKeys = Set(layerStreams.keys).subtracting(desired)
        for key in staleKeys {
            await stopLayerCapture(for: key)
        }

        // Start streams for newly referenced desktop/window layers
        for key in desired where layerStreams[key] == nil {
            await startLayerCapture(for: key)
        }
    }

    public func startLayerCapture(for sourceKey: String) async {
        guard Self.isPerLayerSourceKey(sourceKey) else { return }
        if layerStreams[sourceKey] != nil { return }

        guard let filter = await resolveContentFilter(for: sourceKey) else { return }

        let config = makeStreamConfiguration(for: filter, capturesAudio: false)
        let proxy = ScreenStreamOutputProxy(
            frameKey: sourceKey,
            frameStore: frameStore,
            mixer: mixer,
            ingestAudio: false,
            onStoppedWithError: { [weak self] message in
                Task { @MainActor [weak self] in
                    self?.handleLayerStreamStopped(sourceKey: sourceKey, errorMessage: message)
                }
            }
        )
        let newStream = SCStream(filter: filter, configuration: config, delegate: proxy)
        let videoQueue = DispatchQueue(label: "com.camslamm.screen.layer.\(sourceKey)", qos: .userInteractive)

        do {
            try newStream.addStreamOutput(proxy, type: .screen, sampleHandlerQueue: videoQueue)
            try await Self.startStream(newStream)
            layerStreams[sourceKey] = LayerStreamEntry(stream: newStream, proxy: proxy, filter: filter)
            lastErrorMessage = nil
        } catch {
            lastErrorMessage = error.localizedDescription
            frameStore.removeFrame(for: sourceKey)
        }
    }

    public func stopLayerCapture(for sourceKey: String) async {
        guard let entry = layerStreams.removeValue(forKey: sourceKey) else {
            frameStore.removeFrame(for: sourceKey)
            return
        }
        try? await Self.stopStream(entry.stream)
        frameStore.removeFrame(for: sourceKey)
    }

    public func stopAllLayerCaptures() async {
        let keys = Array(layerStreams.keys)
        for key in keys {
            await stopLayerCapture(for: key)
        }
    }

    // MARK: - Primary Screen Share Controls

    public func updateCaptureSettings(
        resolution: VideoResolution,
        captureSystemAudio: Bool,
        systemAudioGain: Float = 1.0
    ) async {
        self.targetResolution = resolution
        self.captureSystemAudio = captureSystemAudio
        mixer.registerSource(.systemAudio, gain: systemAudioGain, isMuted: !captureSystemAudio)

        if let stream, let filter = currentFilter {
            let config = makeStreamConfiguration(for: filter, capturesAudio: captureSystemAudio)
            do {
                try await Self.updateConfiguration(config, on: stream)
            } catch {
                lastErrorMessage = error.localizedDescription
            }
        }

        // Keep per-layer desktop streams aligned with target resolution ceiling
        for entry in layerStreams.values {
            let config = makeStreamConfiguration(for: entry.filter, capturesAudio: false)
            try? await Self.updateConfiguration(config, on: entry.stream)
        }
    }

    public func stopCapture() async {
        await stopAllLayerCaptures()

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

    private func resolveContentFilter(for sourceKey: String) async -> SCContentFilter? {
        if sourceKey.hasPrefix(Self.displayKeyPrefix) {
            let rawID = String(sourceKey.dropFirst(Self.displayKeyPrefix.count))
            guard let idVal = UInt32(rawID) else { return nil }
            let displayID = CGDirectDisplayID(idVal)
            if cachedDisplays[displayID] == nil {
                await refreshShareableSources()
            }
            guard let display = cachedDisplays[displayID] else { return nil }
            return SCContentFilter(display: display, excludingWindows: [])
        }

        if sourceKey.hasPrefix(Self.windowKeyPrefix) {
            let rawID = String(sourceKey.dropFirst(Self.windowKeyPrefix.count))
            guard let idVal = UInt32(rawID) else { return nil }
            let windowID = CGWindowID(idVal)
            if cachedWindows[windowID] == nil {
                await refreshShareableSources()
            }
            guard let window = cachedWindows[windowID] else { return nil }
            return SCContentFilter(desktopIndependentWindow: window)
        }

        return nil
    }

    private func handleLayerStreamStopped(sourceKey: String, errorMessage: String) {
        layerStreams.removeValue(forKey: sourceKey)
        frameStore.removeFrame(for: sourceKey)
        lastErrorMessage = errorMessage
    }

    private static func fetchShareableContent() async throws -> SendableShareableContent {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<SendableShareableContent, Error>) in
            SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { content, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let content {
                    continuation.resume(returning: SendableShareableContent(content: content))
                } else {
                    continuation.resume(throwing: NSError(
                        domain: "com.camslamm.screencapture",
                        code: -1,
                        userInfo: [NSLocalizedDescriptionKey: "No shareable desktop or window content available."]
                    ))
                }
            }
        }
    }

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

        let config = makeStreamConfiguration(for: filter, capturesAudio: captureSystemAudio)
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
            frameKey: Self.screenFrameKey,
            frameStore: frameStore,
            mixer: mixer,
            ingestAudio: true,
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

    private func makeStreamConfiguration(for filter: SCContentFilter, capturesAudio: Bool) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        let scale = CGFloat(filter.pointPixelScale)
        let rawWidth = max(640, Int((filter.contentRect.width * scale).rounded()))
        let rawHeight = max(360, Int((filter.contentRect.height * scale).rounded()))

        let maxDim: (width: Int, height: Int, fps: Int32) = switch targetResolution {
        case .fhd1080p30: (1920, 1080, 30)
        case .fhd1080p60: (1920, 1080, 60)
        case .uhd4K30: (3840, 2160, 30)
        case .youtubeShort1080x1920p30: (1080, 1920, 30)
        case .youtubeShort1080x1920p60: (1080, 1920, 60)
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
        config.capturesAudio = capturesAudio
        config.excludesCurrentProcessAudio = true
        config.sampleRate = Int(AudioCanonicalFormat.sampleRate)
        config.channelCount = AudioCanonicalFormat.channelCount
        return config
    }
}

private final class ScreenStreamOutputProxy: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let frameKey: String
    private let frameStore: LatestFrameStore<String, SendablePixelBuffer>
    private let mixer: AudioMixerEngine
    private let ingestAudio: Bool
    private let onStoppedWithError: @Sendable (String) -> Void

    init(
        frameKey: String,
        frameStore: LatestFrameStore<String, SendablePixelBuffer>,
        mixer: AudioMixerEngine,
        ingestAudio: Bool,
        onStoppedWithError: @escaping @Sendable (String) -> Void
    ) {
        self.frameKey = frameKey
        self.frameStore = frameStore
        self.mixer = mixer
        self.ingestAudio = ingestAudio
        self.onStoppedWithError = onStoppedWithError
        super.init()
    }

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        guard CMSampleBufferIsValid(sampleBuffer) else { return }

        if type == .screen {
            guard isCompleteScreenFrame(sampleBuffer),
                  let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
                return
            }
            let hostTime = CMClockGetTime(CMClockGetHostTimeClock())
            let wrapped = SendablePixelBuffer(pixelBuffer: pixelBuffer, hostTime: hostTime)
            frameStore.update(wrapped, for: frameKey)
        } else if type == .audio && ingestAudio {
            mixer.ingestSampleBuffer(sampleBuffer, source: .systemAudio)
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
