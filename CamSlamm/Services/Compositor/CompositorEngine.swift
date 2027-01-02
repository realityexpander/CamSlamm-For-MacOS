import CoreGraphics
import CoreImage
import CoreMedia
import Foundation
import ImageIO
import os
import UniformTypeIdentifiers

/// Immutable snapshot consumed by the real-time compositor render thread on every frame tick.
public struct CompositorRenderPlan: Sendable {
    public var liveScene: Scene
    public var stagedScene: Scene?
    public var isPreviewMode: Bool
    public var globalLayers: [VideoLayer]
    public var stagedGlobalLayers: [VideoLayer]?
    public var resolution: VideoResolution
    public var cameraEffects: [String: CameraEffectConfig]
    public var stagedCameraEffects: [String: CameraEffectConfig]?
    public var crossDissolve: SceneCrossDissolveState?

    public init(
        liveScene: Scene,
        stagedScene: Scene? = nil,
        isPreviewMode: Bool = false,
        globalLayers: [VideoLayer] = [],
        stagedGlobalLayers: [VideoLayer]? = nil,
        resolution: VideoResolution = .fhd1080p60,
        cameraEffects: [String: CameraEffectConfig] = [:],
        stagedCameraEffects: [String: CameraEffectConfig]? = nil,
        crossDissolve: SceneCrossDissolveState? = nil
    ) {
        self.liveScene = liveScene
        self.stagedScene = stagedScene
        self.isPreviewMode = isPreviewMode
        self.globalLayers = globalLayers
        self.stagedGlobalLayers = stagedGlobalLayers
        self.resolution = resolution
        self.cameraEffects = cameraEffects
        self.stagedCameraEffects = stagedCameraEffects
        self.crossDissolve = crossDissolve
    }
}

public enum StillExportError: Error, Sendable {
    case noFrameAvailable
    case imageEncodingFailed
}

/// Snapshot of compositor render-loop efficiency metrics (for diagnostics and unit testing).
public struct CompositorPerformanceMetrics: Equatable, Sendable {
    public let renderedLiveFrameCount: UInt64
    public let reusedStaticLiveFrameCount: UInt64
    public let skippedIdleTickCount: UInt64
    public let lastRenderDurationMs: Double

    public init(
        renderedLiveFrameCount: UInt64 = 0,
        reusedStaticLiveFrameCount: UInt64 = 0,
        skippedIdleTickCount: UInt64 = 0,
        lastRenderDurationMs: Double = 0
    ) {
        self.renderedLiveFrameCount = renderedLiveFrameCount
        self.reusedStaticLiveFrameCount = reusedStaticLiveFrameCount
        self.skippedIdleTickCount = skippedIdleTickCount
        self.lastRenderDurationMs = lastRenderDurationMs
    }
}

/// Drives the 60fps (1080p60) or 30fps (4K30) GPU compositing loop off the main thread,
/// pulling live frames from Module 1 capture/layer loaders and feeding both UI preview and `RecordingEngine`.
public final class CompositorEngine: Sendable {
    private struct RenderSignature: Equatable, Sendable {
        let planRevision: UInt64
        let imageLoaderRevision: UInt64
        let videoLoaderRevision: UInt64
        let webWidgetLoaderRevision: UInt64
        let liveAnimRevision: UInt64
        let previewAnimRevision: UInt64
    }

    private struct EngineState: @unchecked Sendable {
        var plan: CompositorRenderPlan?
        var planRevision: UInt64 = 0
        var isRecording: Bool = false
        var timer: DispatchSourceTimer?
        var isRunning: Bool = false
        var activeFPS: Int32 = 60
        var startTime: TimeInterval = Date().timeIntervalSinceReferenceDate
        var onLiveFrame: (@Sendable (SendablePixelBuffer) -> Void)?
        var onPreviewFrame: (@Sendable (SendablePixelBuffer) -> Void)?

        // Static-composition caching & idle-skip state
        var lastLiveSignature: RenderSignature?
        var lastPreviewSignature: RenderSignature?
        var wasLiveDynamic: Bool = false
        var wasPreviewDynamic: Bool = false
        var cachedLiveFrame: SendablePixelBuffer?
        var cachedPreviewFrame: SendablePixelBuffer?

        // Telemetry counters
        var renderedLiveFrameCount: UInt64 = 0
        var reusedStaticLiveFrameCount: UInt64 = 0
        var skippedIdleTickCount: UInt64 = 0
        var lastRenderDurationMs: Double = 0

        // Live Chat overlay & highlighted comment state
        var liveChatMessages: [LiveChatMessage] = []
        var liveChatRevision: UInt64 = 0
        var highlightedChatMessage: LiveChatMessage?
    }

    public let sharedContext: SharedCompositorContext
    public let liveCompositor: SceneCompositor
    public let previewCompositor: SceneCompositor
    public let cameraFrameStore: LatestFrameStore<String, SendablePixelBuffer>
    public let screenFrameStore: LatestFrameStore<String, SendablePixelBuffer>
    public let imageLoader: ImageLayerLoader
    public let videoLoader: VideoLayerLoader
    public let webWidgetLoader: WebWidgetLayerLoader

    /// Latest rendered frames for low-latency inspection or still photo capture (`⇧⌘G`).
    public let outputFrames = LatestFrameStore<String, SendablePixelBuffer>()

    public nonisolated static let liveOutputKey = "live"
    public nonisolated static let previewOutputKey = "preview"

    private let state = OSAllocatedUnfairLock(initialState: EngineState())
    private let renderQueue = DispatchQueue(label: "com.camslamm.compositor.render", qos: .userInteractive)

    public init(
        cameraFrameStore: LatestFrameStore<String, SendablePixelBuffer>,
        screenFrameStore: LatestFrameStore<String, SendablePixelBuffer>,
        imageLoader: ImageLayerLoader,
        videoLoader: VideoLayerLoader,
        textRenderer: TextLayerRenderer = TextLayerRenderer(),
        webWidgetLoader: WebWidgetLayerLoader = WebWidgetLayerLoader()
    ) {
        self.cameraFrameStore = cameraFrameStore
        self.screenFrameStore = screenFrameStore
        self.imageLoader = imageLoader
        self.videoLoader = videoLoader
        self.webWidgetLoader = webWidgetLoader
        let shared = SharedCompositorContext()
        let chatRenderer = LiveChatOverlayRenderer()
        self.sharedContext = shared
        self.liveCompositor = SceneCompositor(
            textRenderer: textRenderer,
            liveChatRenderer: chatRenderer,
            animationTracker: LayerAnimationTracker(),
            sharedContext: shared
        )
        self.previewCompositor = SceneCompositor(
            textRenderer: textRenderer,
            liveChatRenderer: chatRenderer,
            animationTracker: LayerAnimationTracker(),
            sharedContext: shared
        )
    }

    /// Snapshot of render-loop frame counts, static-frame reuse, idle skips, and last frame duration.
    public var performanceMetrics: CompositorPerformanceMetrics {
        state.withLock { st in
            CompositorPerformanceMetrics(
                renderedLiveFrameCount: st.renderedLiveFrameCount,
                reusedStaticLiveFrameCount: st.reusedStaticLiveFrameCount,
                skippedIdleTickCount: st.skippedIdleTickCount,
                lastRenderDurationMs: st.lastRenderDurationMs
            )
        }
    }

    public func setCallbacks(
        onLiveFrame: (@Sendable (SendablePixelBuffer) -> Void)? = nil,
        onPreviewFrame: (@Sendable (SendablePixelBuffer) -> Void)? = nil
    ) {
        state.withLock { st in
            st.onLiveFrame = onLiveFrame
            st.onPreviewFrame = onPreviewFrame
            st.lastLiveSignature = nil
            st.lastPreviewSignature = nil
        }
    }

    /// Marks the active composition dirty so the next tick renders fresh GPU frames even if the scene is static.
    public func markDirty() {
        state.withLock { st in
            st.planRevision &+= 1
        }
    }

    /// Updates the live chat feed and optional Click-to-Highlight lower-third comment card for GPU compositing.
    public func updateLiveChatOverlay(messages: [LiveChatMessage], highlightedMessage: LiveChatMessage?) {
        state.withLock { st in
            st.liveChatMessages = messages
            st.highlightedChatMessage = highlightedMessage
            st.liveChatRevision &+= 1
            st.planRevision &+= 1
            st.lastLiveSignature = nil
            st.lastPreviewSignature = nil
        }
    }

    /// Informs the compositor whether recording is actively encoding frames so static scenes reuse
    /// their cached `CVPixelBuffer` at steady CFR while recording, and idle-skip when not recording.
    public func setRecordingActive(_ active: Bool) {
        state.withLock { st in
            st.isRecording = active
        }
    }

    public func updateRenderPlan(_ plan: CompositorRenderPlan) {
        let shouldReschedule: Bool = state.withLock { st in
            let fpsChanged = st.isRunning && st.activeFPS != plan.resolution.frameRate
            st.plan = plan
            st.planRevision &+= 1
            if fpsChanged {
                st.activeFPS = plan.resolution.frameRate
            }
            return fpsChanged
        }

        if shouldReschedule {
            restartTimer(fps: plan.resolution.frameRate)
        }
    }

    public func start() {
        let fps: Int32? = state.withLock { st in
            guard !st.isRunning else { return nil }
            st.isRunning = true
            st.startTime = Date().timeIntervalSinceReferenceDate
            let targetFPS = st.plan?.resolution.frameRate ?? 60
            st.activeFPS = targetFPS
            return targetFPS
        }

        if let fps {
            restartTimer(fps: fps)
        }
    }

    public func stop() {
        state.withLock { st in
            st.isRunning = false
            st.timer?.cancel()
            st.timer = nil
        }
    }

    /// Executes a single compositing tick synchronously (useful for deterministic testing as well as timer ticks).
    /// Wrapped in an `autoreleasepool` so transient `CIFilter`/`CIVector`/`CIImage`/`CGImage` objects are
    /// reclaimed every frame instead of accumulating on the GCD render thread over time.
    public func renderTick(
        now: TimeInterval = Date().timeIntervalSinceReferenceDate,
        hostTime: CMTime = CMClockGetTime(CMClockGetHostTimeClock())
    ) {
        autoreleasepool {
            performRenderTick(now: now, hostTime: hostTime)
        }
    }

    private func performRenderTick(now: TimeInterval, hostTime: CMTime) {
        let currentImageRev = imageLoader.revision
        let currentVideoRev = videoLoader.revision
        let currentLiveAnimRev = liveCompositor.animationTracker.revision
        let currentPreviewAnimRev = previewCompositor.animationTracker.revision

        struct TickSnapshot {
            let plan: CompositorRenderPlan
            let elapsed: TimeInterval
            let isRecording: Bool
            let signature: RenderSignature
            let lastLiveSignature: RenderSignature?
            let lastPreviewSignature: RenderSignature?
            let wasLiveDynamic: Bool
            let wasPreviewDynamic: Bool
            let cachedLiveFrame: SendablePixelBuffer?
            let cachedPreviewFrame: SendablePixelBuffer?
            let onLive: (@Sendable (SendablePixelBuffer) -> Void)?
            let onPreview: (@Sendable (SendablePixelBuffer) -> Void)?
        }

        let snapshot: TickSnapshot? = state.withLock { st in
            guard let plan = st.plan else { return nil }
            let elapsed = max(0, now - st.startTime)
            let sig = RenderSignature(
                planRevision: st.planRevision,
                imageLoaderRevision: currentImageRev,
                videoLoaderRevision: currentVideoRev,
                webWidgetLoaderRevision: self.webWidgetLoader.revision,
                liveAnimRevision: currentLiveAnimRev,
                previewAnimRevision: currentPreviewAnimRev
            )
            return TickSnapshot(
                plan: plan,
                elapsed: elapsed,
                isRecording: st.isRecording,
                signature: sig,
                lastLiveSignature: st.lastLiveSignature,
                lastPreviewSignature: st.lastPreviewSignature,
                wasLiveDynamic: st.wasLiveDynamic,
                wasPreviewDynamic: st.wasPreviewDynamic,
                cachedLiveFrame: st.cachedLiveFrame,
                cachedPreviewFrame: st.cachedPreviewFrame,
                onLive: st.onLiveFrame,
                onPreview: st.onPreviewFrame
            )
        }

        guard let snapshot else { return }
        let plan = snapshot.plan

        let liveDynamicNow = isSceneDynamic(
            scene: plan.liveScene,
            globalLayers: plan.globalLayers,
            crossDissolve: plan.crossDissolve,
            compositor: liveCompositor,
            now: now
        )
        let canSkipLiveGPU = !liveDynamicNow
            && !snapshot.wasLiveDynamic
            && snapshot.signature == snapshot.lastLiveSignature
            && snapshot.cachedLiveFrame != nil

        let inPreviewMode = plan.isPreviewMode && plan.stagedScene != nil

        // Fast path: static composition with no changes and not in split preview mode.
        if canSkipLiveGPU && !inPreviewMode, let cached = snapshot.cachedLiveFrame {
            if snapshot.isRecording {
                let restamped = SendablePixelBuffer(pixelBuffer: cached.pixelBuffer, hostTime: hostTime)
                state.withLock { $0.reusedStaticLiveFrameCount &+= 1 }
                snapshot.onLive?(restamped)
            } else {
                state.withLock { $0.skippedIdleTickCount &+= 1 }
            }
            return
        }

        // 1. Live scene render (or static-frame reuse during Preview Mode).
        var liveFrameToDisplay: SendablePixelBuffer?
        var didRenderLive = false

        if canSkipLiveGPU, let cached = snapshot.cachedLiveFrame {
            liveFrameToDisplay = cached
            if snapshot.isRecording {
                let restamped = SendablePixelBuffer(pixelBuffer: cached.pixelBuffer, hostTime: hostTime)
                state.withLock { $0.reusedStaticLiveFrameCount &+= 1 }
                snapshot.onLive?(restamped)
            }
        } else {
            let startClock = CFAbsoluteTimeGetCurrent()
            let liveInput = gatherFrameInput(
                for: plan.liveScene,
                outgoingScene: plan.crossDissolve?.outgoingScene,
                globalLayers: plan.globalLayers,
                cameraEffects: plan.cameraEffects,
                elapsedTime: snapshot.elapsed,
                currentTime: now
            )
            guard let liveFrame = try? liveCompositor.renderFrame(
                scene: plan.liveScene,
                globalLayers: plan.globalLayers,
                resolution: plan.resolution,
                input: liveInput,
                crossDissolve: plan.crossDissolve,
                hostTime: hostTime
            ) else {
                return
            }
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - startClock) * 1000.0
            let postRenderLiveDynamic = liveDynamicNow || liveCompositor.animationTracker.hasActiveAnimations

            state.withLock { st in
                st.cachedLiveFrame = liveFrame
                st.lastLiveSignature = snapshot.signature
                st.wasLiveDynamic = postRenderLiveDynamic
                st.renderedLiveFrameCount &+= 1
                st.lastRenderDurationMs = elapsedMs
            }

            outputFrames.update(liveFrame, for: Self.liveOutputKey)
            snapshot.onLive?(liveFrame)
            liveFrameToDisplay = liveFrame
            didRenderLive = true
        }

        // 2. Preview output (either staged Preview Mode scene or mirroring the live frame).
        if plan.isPreviewMode, let staged = plan.stagedScene {
            let previewGlobals = plan.stagedGlobalLayers ?? plan.globalLayers
            let previewDynamicNow = isSceneDynamic(
                scene: staged,
                globalLayers: previewGlobals,
                crossDissolve: nil,
                compositor: previewCompositor,
                now: now
            )
            let canSkipPreviewGPU = !previewDynamicNow
                && !snapshot.wasPreviewDynamic
                && snapshot.signature == snapshot.lastPreviewSignature
                && snapshot.cachedPreviewFrame != nil

            if canSkipPreviewGPU {
                if !didRenderLive && !snapshot.isRecording {
                    state.withLock { $0.skippedIdleTickCount &+= 1 }
                }
            } else {
                let previewInput = gatherFrameInput(
                    for: staged,
                    outgoingScene: nil,
                    globalLayers: previewGlobals,
                    cameraEffects: plan.stagedCameraEffects ?? plan.cameraEffects,
                    elapsedTime: snapshot.elapsed,
                    currentTime: now
                )
                if let previewFrame = try? previewCompositor.renderFrame(
                    scene: staged,
                    globalLayers: previewGlobals,
                    resolution: plan.resolution,
                    input: previewInput,
                    crossDissolve: nil,
                    hostTime: hostTime
                ) {
                    let postRenderPreviewDynamic = previewDynamicNow || previewCompositor.animationTracker.hasActiveAnimations
                    state.withLock { st in
                        st.cachedPreviewFrame = previewFrame
                        st.lastPreviewSignature = snapshot.signature
                        st.wasPreviewDynamic = postRenderPreviewDynamic
                    }
                    outputFrames.update(previewFrame, for: Self.previewOutputKey)
                    snapshot.onPreview?(previewFrame)
                }
            }
        } else if let liveFrame = liveFrameToDisplay, didRenderLive {
            outputFrames.update(liveFrame, for: Self.previewOutputKey)
            snapshot.onPreview?(liveFrame)
        }
    }

    /// Returns `true` if `scene` + `globalLayers` has any live/animated media or active transition
    /// requiring continuous per-tick GPU rendering. Purely static compositions (Blank, or Composite
    /// scenes containing only Text, Shapes, static Images, paused Videos, or paused GIFs) return `false`.
    private func isSceneDynamic(
        scene: Scene,
        globalLayers: [VideoLayer],
        crossDissolve: SceneCrossDissolveState?,
        compositor: SceneCompositor,
        now: TimeInterval
    ) -> Bool {
        if let dissolve = crossDissolve, dissolve.progress(at: now) < 1.0 {
            return true
        }
        if compositor.animationTracker.hasActiveAnimations {
            return true
        }

        switch scene.sourceMode {
        case .camera, .screenShare:
            return true
        case .blank:
            return false
        case .videoFile:
            if videoLoader.isActivelyPlaying(layerID: scene.id) {
                return true
            }
            for layer in scene.layers where layer.isVisible {
                if isLayerDynamic(layer) { return true }
            }
            for layer in globalLayers where layer.isVisible {
                if isLayerDynamic(layer) { return true }
            }
            return false
        }
    }

    private func isLayerDynamic(_ layer: VideoLayer) -> Bool {
        switch layer.sourceType {
        case .camera, .screenShare:
            return true
        case .video:
            return videoLoader.isActivelyPlaying(layerID: layer.id)
        case .image:
            guard let asset = imageLoader.cachedAsset(for: layer.id), asset.isAnimatedGIF else {
                return false
            }
            return imageLoader.gifPlaybackStatus(for: layer.id) == .playing
        case .webWidget:
            return webWidgetLoader.isActivelyAnimating(layerID: layer.id)
        case .text, .shape, .liveChat:
            return false
        }
    }

    /// Exports the latest live composited frame as PNG or JPEG (`⇧⌘G` Save Still Photo Frame).
    public func saveStillPhotoFrame(to destinationURL: URL, format: UTType = .png) throws {
        guard let frame = outputFrames.frame(for: Self.liveOutputKey),
              let cgImage = liveCompositor.makeCGImage(from: frame) else {
            throw StillExportError.noFrameAvailable
        }

        guard let destination = CGImageDestinationCreateWithURL(
            destinationURL as CFURL,
            format.identifier as CFString,
            1,
            nil
        ) else {
            throw StillExportError.imageEncodingFailed
        }

        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw StillExportError.imageEncodingFailed
        }
    }

    // MARK: - Private

    private func restartTimer(fps: Int32) {
        let intervalNanos = Int(1_000_000_000 / max(1, Int(fps)))
        state.withLock { st in
            st.timer?.cancel()
            guard st.isRunning else {
                st.timer = nil
                return
            }
            let timer = DispatchSource.makeTimerSource(flags: .strict, queue: renderQueue)
            timer.schedule(deadline: .now(), repeating: .nanoseconds(intervalNanos), leeway: .milliseconds(1))
            timer.setEventHandler { [weak self] in
                self?.renderTick()
            }
            st.timer = timer
            timer.resume()
        }
    }

    private func gatherFrameInput(
        for scene: Scene,
        outgoingScene: Scene?,
        globalLayers: [VideoLayer],
        cameraEffects: [String: CameraEffectConfig],
        elapsedTime: TimeInterval,
        currentTime: TimeInterval
    ) -> CompositorFrameInput {
        var cameraFrames: [String: SendablePixelBuffer] = [:]
        let allCamIDs = scene.primaryCameraDeviceIDs + (outgoingScene?.primaryCameraDeviceIDs ?? [])
        for deviceID in allCamIDs where cameraFrames[deviceID] == nil {
            if let frame = cameraFrameStore.frame(for: deviceID) {
                cameraFrames[deviceID] = frame
            }
        }

        var videoLayerFrames: [UUID: SendablePixelBuffer] = [:]
        var imageAssets: [UUID: MediaImageAsset] = [:]
        var screenLayerFrames: [String: SendablePixelBuffer] = [:]
        var webWidgetImages: [UUID: SendableCIImage] = [:]

        let allLayers = scene.layers + (outgoingScene?.layers ?? []) + globalLayers
        for layer in allLayers {
            switch layer.sourceType {
            case .camera(let deviceID):
                if cameraFrames[deviceID] == nil, let frame = cameraFrameStore.frame(for: deviceID) {
                    cameraFrames[deviceID] = frame
                }
            case .screenShare(let displayHint):
                if let key = displayHint, screenLayerFrames[key] == nil,
                   let frame = screenFrameStore.frame(for: key) {
                    screenLayerFrames[key] = frame
                }
            case .image:
                if imageAssets[layer.id] == nil, let asset = imageLoader.cachedAsset(for: layer.id) {
                    imageAssets[layer.id] = asset
                    if asset.isAnimatedGIF && layer.isVisible {
                        _ = imageLoader.effectiveGIFElapsedTime(for: layer.id, now: currentTime)
                    }
                }
            case .video:
                if videoLayerFrames[layer.id] == nil, let frame = videoLoader.currentFrame(for: layer.id) {
                    videoLayerFrames[layer.id] = frame
                }
            case .webWidget:
                if webWidgetImages[layer.id] == nil, let img = webWidgetLoader.currentImage(for: layer.id) {
                    webWidgetImages[layer.id] = img
                }
            case .text, .shape, .liveChat:
                break
            }
        }

        let screenFrame = screenFrameStore.frame(for: ScreenCaptureManager.screenFrameKey)
        let primaryVideoFrame = videoLoader.currentFrame(for: scene.id)
            ?? outgoingScene.flatMap { videoLoader.currentFrame(for: $0.id) }
        let (chatMsgs, chatRev, highlightedMsg) = state.withLock { ($0.liveChatMessages, $0.liveChatRevision, $0.highlightedChatMessage) }

        return CompositorFrameInput(
            cameraFrames: cameraFrames,
            screenFrame: screenFrame,
            screenLayerFrames: screenLayerFrames,
            primaryVideoFrame: primaryVideoFrame,
            videoLayerFrames: videoLayerFrames,
            imageAssets: imageAssets,
            cameraEffects: cameraEffects,
            elapsedTime: elapsedTime,
            currentTime: currentTime,
            liveChatMessages: chatMsgs,
            liveChatRevision: chatRev,
            highlightedChatMessage: highlightedMsg,
            webWidgetImages: webWidgetImages
        )
    }
}
