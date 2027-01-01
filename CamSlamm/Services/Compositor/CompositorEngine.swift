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

/// Drives the 60fps (1080p60) or 30fps (4K30) GPU compositing loop off the main thread,
/// pulling live frames from Module 1 capture/layer loaders and feeding both UI preview and `RecordingEngine`.
public final class CompositorEngine: Sendable {
    private struct EngineState: @unchecked Sendable {
        var plan: CompositorRenderPlan?
        var timer: DispatchSourceTimer?
        var isRunning: Bool = false
        var activeFPS: Int32 = 60
        var startTime: TimeInterval = Date().timeIntervalSinceReferenceDate
        var onLiveFrame: (@Sendable (SendablePixelBuffer) -> Void)?
        var onPreviewFrame: (@Sendable (SendablePixelBuffer) -> Void)?
    }

    public let liveCompositor: SceneCompositor
    public let previewCompositor: SceneCompositor
    public let cameraFrameStore: LatestFrameStore<String, SendablePixelBuffer>
    public let screenFrameStore: LatestFrameStore<String, SendablePixelBuffer>
    public let imageLoader: ImageLayerLoader
    public let videoLoader: VideoLayerLoader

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
        textRenderer: TextLayerRenderer = TextLayerRenderer()
    ) {
        self.cameraFrameStore = cameraFrameStore
        self.screenFrameStore = screenFrameStore
        self.imageLoader = imageLoader
        self.videoLoader = videoLoader
        self.liveCompositor = SceneCompositor(textRenderer: textRenderer, animationTracker: LayerAnimationTracker())
        self.previewCompositor = SceneCompositor(textRenderer: textRenderer, animationTracker: LayerAnimationTracker())
    }

    public func setCallbacks(
        onLiveFrame: (@Sendable (SendablePixelBuffer) -> Void)? = nil,
        onPreviewFrame: (@Sendable (SendablePixelBuffer) -> Void)? = nil
    ) {
        state.withLock { st in
            st.onLiveFrame = onLiveFrame
            st.onPreviewFrame = onPreviewFrame
        }
    }

    public func updateRenderPlan(_ plan: CompositorRenderPlan) {
        let shouldReschedule: Bool = state.withLock { st in
            let fpsChanged = st.isRunning && st.activeFPS != plan.resolution.frameRate
            st.plan = plan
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
    public func renderTick(
        now: TimeInterval = Date().timeIntervalSinceReferenceDate,
        hostTime: CMTime = CMClockGetTime(CMClockGetHostTimeClock())
    ) {
        let snapshot: (plan: CompositorRenderPlan, elapsed: TimeInterval, onLive: (@Sendable (SendablePixelBuffer) -> Void)?, onPreview: (@Sendable (SendablePixelBuffer) -> Void)?)? = state.withLock { st in
            guard let plan = st.plan else { return nil }
            let elapsed = max(0, now - st.startTime)
            return (plan, elapsed, st.onLiveFrame, st.onPreviewFrame)
        }

        guard let snapshot else { return }
        let plan = snapshot.plan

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

        outputFrames.update(liveFrame, for: Self.liveOutputKey)
        snapshot.onLive?(liveFrame)

        if plan.isPreviewMode, let staged = plan.stagedScene {
            let previewGlobals = plan.stagedGlobalLayers ?? plan.globalLayers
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
                outputFrames.update(previewFrame, for: Self.previewOutputKey)
                snapshot.onPreview?(previewFrame)
            }
        } else {
            outputFrames.update(liveFrame, for: Self.previewOutputKey)
            snapshot.onPreview?(liveFrame)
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
            case .text, .shape:
                break
            }
        }

        let screenFrame = screenFrameStore.frame(for: ScreenCaptureManager.screenFrameKey)
        let primaryVideoFrame = videoLoader.currentFrame(for: scene.id)
            ?? outgoingScene.flatMap { videoLoader.currentFrame(for: $0.id) }

        return CompositorFrameInput(
            cameraFrames: cameraFrames,
            screenFrame: screenFrame,
            screenLayerFrames: screenLayerFrames,
            primaryVideoFrame: primaryVideoFrame,
            videoLayerFrames: videoLayerFrames,
            imageAssets: imageAssets,
            cameraEffects: cameraEffects,
            elapsedTime: elapsedTime,
            currentTime: currentTime
        )
    }
}
