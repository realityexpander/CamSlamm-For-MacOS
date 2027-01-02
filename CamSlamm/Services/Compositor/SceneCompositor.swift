import AppKit
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import Metal
import os

public extension VideoResolution {
    var pixelSize: CGSize {
        switch self {
        case .fhd1080p30: return CGSize(width: 1920, height: 1080)
        case .fhd1080p60: return CGSize(width: 1920, height: 1080)
        case .uhd4K30: return CGSize(width: 3840, height: 2160)
        case .youtubeShort1080x1920p30: return CGSize(width: 1080, height: 1920)
        case .youtubeShort1080x1920p60: return CGSize(width: 1080, height: 1920)
        }
    }

    var frameRate: Int32 {
        switch self {
        case .fhd1080p30: return 30
        case .fhd1080p60: return 60
        case .uhd4K30: return 30
        case .youtubeShort1080x1920p30: return 30
        case .youtubeShort1080x1920p60: return 60
        }
    }
}

/// Snapshot of source media frames supplied to `SceneCompositor` for a single render tick.
public struct CompositorFrameInput: Sendable {
    public var cameraFrames: [String: SendablePixelBuffer]
    public var screenFrame: SendablePixelBuffer?
    public var screenLayerFrames: [String: SendablePixelBuffer]
    public var primaryVideoFrame: SendablePixelBuffer?
    public var videoLayerFrames: [UUID: SendablePixelBuffer]
    public var imageAssets: [UUID: MediaImageAsset]
    public var cameraEffects: [String: CameraEffectConfig]
    public var elapsedTime: TimeInterval
    /// Absolute reference timestamp used to evaluate scene switch transitions (`nil` falls back to `elapsedTime`).
    public var currentTime: TimeInterval?
    public var liveChatMessages: [LiveChatMessage]
    public var liveChatRevision: UInt64
    public var highlightedChatMessage: LiveChatMessage?
    public var webWidgetImages: [UUID: SendableCIImage]

    public init(
        cameraFrames: [String: SendablePixelBuffer] = [:],
        screenFrame: SendablePixelBuffer? = nil,
        screenLayerFrames: [String: SendablePixelBuffer] = [:],
        primaryVideoFrame: SendablePixelBuffer? = nil,
        videoLayerFrames: [UUID: SendablePixelBuffer] = [:],
        imageAssets: [UUID: MediaImageAsset] = [:],
        cameraEffects: [String: CameraEffectConfig] = [:],
        elapsedTime: TimeInterval = 0,
        currentTime: TimeInterval? = nil,
        liveChatMessages: [LiveChatMessage] = [],
        liveChatRevision: UInt64 = 0,
        highlightedChatMessage: LiveChatMessage? = nil,
        webWidgetImages: [UUID: SendableCIImage] = [:]
    ) {
        self.cameraFrames = cameraFrames
        self.screenFrame = screenFrame
        self.screenLayerFrames = screenLayerFrames
        self.primaryVideoFrame = primaryVideoFrame
        self.videoLayerFrames = videoLayerFrames
        self.imageAssets = imageAssets
        self.cameraEffects = cameraEffects
        self.elapsedTime = elapsedTime
        self.currentTime = currentTime
        self.liveChatMessages = liveChatMessages
        self.liveChatRevision = liveChatRevision
        self.highlightedChatMessage = highlightedChatMessage
        self.webWidgetImages = webWidgetImages
    }
}

public enum CompositorError: Error, Sendable {
    case pixelBufferPoolCreationFailed(CVReturn)
    case pixelBufferAllocationFailed(CVReturn)
}

/// Thread-safe wrapper for a single shared Metal-backed `CIContext` reused across live & preview compositors.
public final class SharedCompositorContext: @unchecked Sendable {
    public let ciContext: CIContext
    public let colorSpace: CGColorSpace
    public let isMetalBacked: Bool

    public init() {
        let colorSpace = CGColorSpace(name: CGColorSpace.itur_709) ?? CGColorSpaceCreateDeviceRGB()
        let options: [CIContextOption: Any] = [
            .workingColorSpace: colorSpace,
            .outputColorSpace: colorSpace,
            .cacheIntermediates: false,
            .priorityRequestLow: false
        ]

        if let mtlDevice = MTLCreateSystemDefaultDevice() {
            self.ciContext = CIContext(mtlDevice: mtlDevice, options: options)
            self.isMetalBacked = true
        } else {
            self.ciContext = CIContext(options: options)
            self.isMetalBacked = false
        }
        self.colorSpace = colorSpace
    }
}

/// Snapshot of static-layer rasterization cache activity for diagnostics and unit tests.
public struct StaticLayerCacheStats: Equatable, Sendable {
    public let hits: UInt64
    public let misses: UInt64
    public let entryCount: Int

    public init(hits: UInt64, misses: UInt64, entryCount: Int) {
        self.hits = hits
        self.misses = misses
        self.entryCount = entryCount
    }
}

/// GPU-accelerated Core Image + Metal 60fps scene compositor backed by a reusable `CVPixelBufferPool`.
public final class SceneCompositor: Sendable {
    private struct PoolState: @unchecked Sendable {
        var resolution: VideoResolution?
        var pixelBufferPool: CVPixelBufferPool?
    }

    private struct StaticLayerCacheKey: Hashable, Sendable {
        let canvasWidth: Int
        let canvasHeight: Int
        let sourceType: SourceType
        let frameX: Double
        let frameY: Double
        let frameW: Double
        let frameH: Double
        let cropInsets: LayerCropInsets
        let cornerRadius: Double
        let borderWidth: Double
        let borderColorHex: String?
        let rotationDegrees: Double
        let shapeKind: LayerShapeKind
        let chromaKey: ChromaKeyConfig
        let dropShadow: LayerDropShadowConfig
        let sourceImageObjectID: ObjectIdentifier?
    }

    private struct StaticLayerCacheEntry: Sendable {
        let key: StaticLayerCacheKey
        let image: SendableCIImage
    }

    private struct StaticLayerCacheStorage: Sendable {
        var entriesByLayerID: [UUID: StaticLayerCacheEntry] = [:]
        var hits: UInt64 = 0
        var misses: UInt64 = 0
    }

    private struct RoundedRectMaskKey: Hashable, Sendable {
        let width: Int
        let height: Int
        let radiusTenths: Int
    }

    private struct BorderImageKey: Hashable, Sendable {
        let width: Int
        let height: Int
        let radiusTenths: Int
        let borderWidthTenths: Int
        let red255: Int
        let green255: Int
        let blue255: Int
        let alpha255: Int
    }

    private struct CircleShapeKey: Hashable, Sendable {
        let width: Int
        let height: Int
        let red255: Int
        let green255: Int
        let blue255: Int
        let alpha255: Int
    }

    private static let maxUtilityCacheEntries: Int = 64
    private static let roundedRectMaskCache = OSAllocatedUnfairLock<[RoundedRectMaskKey: SendableCIImage]>(initialState: [:])
    private static let borderImageCache = OSAllocatedUnfairLock<[BorderImageKey: SendableCIImage]>(initialState: [:])
    private static let circleShapeCache = OSAllocatedUnfairLock<[CircleShapeKey: SendableCIImage]>(initialState: [:])

    public let sharedContext: SharedCompositorContext
    private let poolState = OSAllocatedUnfairLock(initialState: PoolState())
    private let staticLayerCache = OSAllocatedUnfairLock(initialState: StaticLayerCacheStorage())
    private let textRenderer: TextLayerRenderer
    private let liveChatRenderer: LiveChatOverlayRenderer
    public let animationTracker: LayerAnimationTracker

    public init(
        textRenderer: TextLayerRenderer = TextLayerRenderer(),
        liveChatRenderer: LiveChatOverlayRenderer = LiveChatOverlayRenderer(),
        animationTracker: LayerAnimationTracker = LayerAnimationTracker(),
        sharedContext: SharedCompositorContext? = nil
    ) {
        self.textRenderer = textRenderer
        self.liveChatRenderer = liveChatRenderer
        self.animationTracker = animationTracker
        self.sharedContext = sharedContext ?? SharedCompositorContext()
    }

    public var isMetalBacked: Bool {
        sharedContext.isMetalBacked
    }

    /// Returns static-layer bitmap cache hit/miss counts and active entry count.
    public var staticLayerCacheStats: StaticLayerCacheStats {
        staticLayerCache.withLock { store in
            StaticLayerCacheStats(
                hits: store.hits,
                misses: store.misses,
                entryCount: store.entriesByLayerID.count
            )
        }
    }

    /// Clears all pre-rendered static layer bitmaps and shared mask/border/shape caches.
    public func clearStaticLayerCaches() {
        staticLayerCache.withLock { store in
            store.entriesByLayerID.removeAll()
        }
        Self.roundedRectMaskCache.withLock { $0.removeAll() }
        Self.borderImageCache.withLock { $0.removeAll() }
        Self.circleShapeCache.withLock { $0.removeAll() }
    }

    /// Renders `scene` + `globalLayers` ("Show in All Scenes") + optional scene cross-dissolve
    /// into a pooled `32BGRA` `CVPixelBuffer` ready for preview display or `AVAssetWriter` encoding.
    public func renderFrame(
        scene: Scene,
        globalLayers: [VideoLayer],
        resolution: VideoResolution,
        input: CompositorFrameInput,
        crossDissolve: SceneCrossDissolveState? = nil,
        hostTime: CMTime = CMClockGetTime(CMClockGetHostTimeClock())
    ) throws -> SendablePixelBuffer {
        let canvasSize = resolution.pixelSize
        let canvasRect = CGRect(origin: .zero, size: canvasSize)

        let compositedImage = buildCompositeCIImage(
            scene: scene,
            globalLayers: globalLayers,
            canvasSize: canvasSize,
            input: input,
            crossDissolve: crossDissolve
        )
        .cropped(to: canvasRect)

        let pixelBuffer = try dequeuePixelBuffer(for: resolution)
        sharedContext.ciContext.render(
            compositedImage,
            to: pixelBuffer,
            bounds: canvasRect,
            colorSpace: sharedContext.colorSpace
        )

        return SendablePixelBuffer(pixelBuffer: pixelBuffer, hostTime: hostTime)
    }

    /// Converts a composited `SendablePixelBuffer` into a `CGImage` for SwiftUI preview or still photo export (`⇧⌘G`).
    public func makeCGImage(from frame: SendablePixelBuffer) -> CGImage? {
        let ciImage = CIImage(cvPixelBuffer: frame.pixelBuffer)
        return sharedContext.ciContext.createCGImage(ciImage, from: ciImage.extent)
    }

    /// Builds the full Core Image graph for a scene + optional cross-dissolve + global layers.
    /// "Show in All Scenes" (`globalLayers`) are composited below "Show in Current Scene" (`scene.layers`).
    public func buildCompositeCIImage(
        scene: Scene,
        globalLayers: [VideoLayer],
        canvasSize: CGSize,
        input: CompositorFrameInput,
        crossDissolve: SceneCrossDissolveState? = nil
    ) -> CIImage {
        let canvasRect = CGRect(origin: .zero, size: canvasSize)
        var sceneImage = buildSingleSceneImage(
            scene: scene,
            globalLayers: globalLayers,
            canvasSize: canvasSize,
            input: input
        )

        if let dissolve = crossDissolve {
            let transitionNow = input.currentTime ?? input.elapsedTime
            let progress = dissolve.progress(at: transitionNow)
            if progress < 1.0 {
                let outgoingImage = buildSingleSceneImage(
                    scene: dissolve.outgoingScene,
                    globalLayers: globalLayers,
                    canvasSize: canvasSize,
                    input: input
                )
                sceneImage = blendSceneTransition(
                    from: outgoingImage,
                    to: sceneImage,
                    state: dissolve,
                    now: transitionNow,
                    canvasRect: canvasRect
                )
            }
        }

        return sceneImage.cropped(to: canvasRect)
    }

    // MARK: - Single Scene Composition

    private func buildSingleSceneImage(
        scene: Scene,
        globalLayers: [VideoLayer],
        canvasSize: CGSize,
        input: CompositorFrameInput
    ) -> CIImage {
        let canvasRect = CGRect(origin: .zero, size: canvasSize)
        var canvas = CIImage(color: .black).cropped(to: canvasRect)

        // 1. Primary Source Mode background
        if let primary = renderPrimarySource(for: scene, canvasSize: canvasSize, input: input) {
            canvas = primary.composited(over: canvas)
        }

        // Composite layers (both global "Show in All Scenes" and scene layers) are only rendered in Composite (.videoFile) mode.
        if scene.sourceMode == .videoFile {
            // 2. "Show in All Scenes" global layers (bottom-most overlay group)
            let sortedGlobals = globalLayers.sorted { $0.zIndex < $1.zIndex }
            for layer in sortedGlobals {
                if let renderedLayer = renderLayer(layer, canvasSize: canvasSize, input: input) {
                    canvas = renderedLayer.composited(over: canvas)
                }
            }

            // 3. "Show in Current Scene" layers (composited above all global layers)
            let sortedLayers = scene.layers.sorted { $0.zIndex < $1.zIndex }
            for layer in sortedLayers {
                if let renderedLayer = renderLayer(layer, canvasSize: canvasSize, input: input) {
                    canvas = renderedLayer.composited(over: canvas)
                }
            }
        }

        // 4. Click-to-Highlight Live Comment Card (lower-third, visible across all source modes)
        if let highlighted = input.highlightedChatMessage,
           let cardImage = liveChatRenderer.renderHighlightCard(message: highlighted, canvasSize: canvasSize) {
            canvas = cardImage.composited(over: canvas)
        }

        return canvas.cropped(to: canvasRect)
    }

    private func renderPrimarySource(
        for scene: Scene,
        canvasSize: CGSize,
        input: CompositorFrameInput
    ) -> CIImage? {
        let canvasRect = CGRect(origin: .zero, size: canvasSize)

        switch scene.sourceMode {
        case .blank:
            let nsColor = (TextLayerRenderer.parseHexColor(scene.blankColorHex) ?? .black)
                .usingColorSpace(.sRGB) ?? .black
            let ciColor = CIColor(
                red: nsColor.redComponent,
                green: nsColor.greenComponent,
                blue: nsColor.blueComponent,
                alpha: 1.0
            )
            return CIImage(color: ciColor).cropped(to: canvasRect)

        case .camera:
            let ids = scene.primaryCameraDeviceIDs
            guard !ids.isEmpty else { return nil }
            return renderCameraGrid(deviceIDs: ids, in: canvasRect, input: input)

        case .screenShare:
            guard let screenFrame = input.screenFrame else { return nil }
            let image = CIImage(cvPixelBuffer: screenFrame.pixelBuffer)
            return scaleAspectFit(image, into: canvasRect)

        case .videoFile:
            guard let videoFrame = input.primaryVideoFrame else { return nil }
            let image = CIImage(cvPixelBuffer: videoFrame.pixelBuffer)
            return scaleAspectFit(image, into: canvasRect)
        }
    }

    /// Renders 1..N cameras into an aspect-filled full canvas, side-by-side split-screen, or balanced grid.
    private func renderCameraGrid(
        deviceIDs: [String],
        in canvasRect: CGRect,
        input: CompositorFrameInput
    ) -> CIImage? {
        let count = deviceIDs.count
        guard count > 0 else { return nil }

        let (cols, rows): (Int, Int) = switch count {
        case 1: (1, 1)
        case 2: (2, 1)
        case 3, 4: (2, 2)
        default:
            {
                let c = Int(ceil(sqrt(Double(count))))
                let r = Int(ceil(Double(count) / Double(c)))
                return (c, r)
            }()
        }

        let cellW = canvasRect.width / CGFloat(cols)
        let cellH = canvasRect.height / CGFloat(rows)
        var composite: CIImage?

        for (index, deviceID) in deviceIDs.enumerated() {
            guard let frame = input.cameraFrames[deviceID] else { continue }
            let col = index % cols
            let rowFromTop = index / cols
            let rowFromBottom = (rows - 1) - rowFromTop

            let cellRect = CGRect(
                x: canvasRect.minX + CGFloat(col) * cellW,
                y: canvasRect.minY + CGFloat(rowFromBottom) * cellH,
                width: cellW,
                height: cellH
            )

            let rawImage = CIImage(cvPixelBuffer: frame.pixelBuffer)
            let effect = input.cameraEffects[deviceID] ?? CameraEffectConfig()
            let processed = applyCameraEffects(rawImage, effect: effect)
            let fitted = scaleAspectFill(processed, into: cellRect)
            composite = composite.map { fitted.composited(over: $0) } ?? fitted
        }

        return composite
    }

    // MARK: - Layer Rendering (Transform, Corner Radius, Border, Rotation, Animation)

    private func renderLayer(
        _ layer: VideoLayer,
        canvasSize: CGSize,
        input: CompositorFrameInput
    ) -> CIImage? {
        let anim = animationTracker.evaluate(layer: layer, at: input.elapsedTime)
        guard anim.shouldRender else { return nil }

        let effectiveAlpha = max(0, min(1, layer.opacity * anim.alphaMultiplier))
        guard effectiveAlpha > 0.001 else { return nil }

        var rendered: CIImage
        if let cacheKey = staticLayerCacheKey(for: layer, canvasSize: canvasSize, input: input) {
            if let cached = lookupStaticLayerCache(layerID: layer.id, key: cacheKey) {
                rendered = cached
            } else {
                guard let built = buildPreparedLayerImage(layer, canvasSize: canvasSize, input: input) else {
                    return nil
                }
                rendered = rasterizeAndCacheStaticLayer(built, layerID: layer.id, key: cacheKey)
            }
        } else {
            guard let built = buildPreparedLayerImage(layer, canvasSize: canvasSize, input: input) else {
                return nil
            }
            rendered = built
        }

        // Apply slide animation translation (invert dy for Core Image Y-up).
        if anim.normalizedTranslation != .zero {
            let tx = anim.normalizedTranslation.dx * canvasSize.width
            let ty = -anim.normalizedTranslation.dy * canvasSize.height
            rendered = rendered.transformed(by: CGAffineTransform(translationX: tx, y: ty))
        }

        // Apply opacity * fade multiplier via CIColorMatrix.
        if effectiveAlpha < 0.999 {
            rendered = applyAlpha(rendered, alpha: effectiveAlpha)
        }

        return rendered
    }

    /// Returns a deterministic cache key for layers whose source pixels do not change every frame
    /// (`.text`, `.shape`, and non-animated `.image`), or `nil` for live/animated layers.
    private func staticLayerCacheKey(
        for layer: VideoLayer,
        canvasSize: CGSize,
        input: CompositorFrameInput
    ) -> StaticLayerCacheKey? {
        let sourceObjectID: ObjectIdentifier?
        switch layer.sourceType {
        case .text, .shape:
            sourceObjectID = nil
        case .image:
            guard case .staticImage(let wrapped) = input.imageAssets[layer.id] else {
                return nil
            }
            sourceObjectID = ObjectIdentifier(wrapped.image)
        case .camera, .screenShare, .video, .liveChat, .webWidget:
            return nil
        }

        return StaticLayerCacheKey(
            canvasWidth: Int(canvasSize.width.rounded()),
            canvasHeight: Int(canvasSize.height.rounded()),
            sourceType: layer.sourceType,
            frameX: Double(layer.frame.origin.x),
            frameY: Double(layer.frame.origin.y),
            frameW: Double(layer.frame.size.width),
            frameH: Double(layer.frame.size.height),
            cropInsets: layer.cropInsets.clamped(),
            cornerRadius: Double(layer.cornerRadius),
            borderWidth: Double(layer.borderWidth),
            borderColorHex: layer.borderColorHex,
            rotationDegrees: Double(layer.rotationDegrees),
            shapeKind: layer.shapeKind,
            chromaKey: layer.chromaKey,
            dropShadow: layer.dropShadow,
            sourceImageObjectID: sourceObjectID
        )
    }

    private func lookupStaticLayerCache(layerID: UUID, key: StaticLayerCacheKey) -> CIImage? {
        staticLayerCache.withLock { store in
            if let entry = store.entriesByLayerID[layerID], entry.key == key {
                store.hits &+= 1
                return entry.image.image
            }
            store.misses &+= 1
            return nil
        }
    }

    /// Rasterizes a prepared static layer (including crop, corner-radius mask, border, rotation, chroma key,
    /// and GPU drop shadow) into a single pre-rendered `CGImage`-backed `CIImage` so subsequent frames
    /// skip rebuilding the filter chain and re-evaluating `CIGaussianBlur`.
    private func rasterizeAndCacheStaticLayer(
        _ prepared: CIImage,
        layerID: UUID,
        key: StaticLayerCacheKey
    ) -> CIImage {
        let rasterExtent = prepared.extent.integral
        let cachedImage: CIImage
        if !rasterExtent.isNull,
           !rasterExtent.isInfinite,
           !rasterExtent.isEmpty,
           rasterExtent.width <= 8192,
           rasterExtent.height <= 8192,
           let cgImage = sharedContext.ciContext.createCGImage(prepared, from: rasterExtent) {
            cachedImage = CIImage(cgImage: cgImage)
                .transformed(by: CGAffineTransform(translationX: rasterExtent.minX, y: rasterExtent.minY))
        } else {
            cachedImage = prepared
        }

        let wrapped = SendableCIImage(image: cachedImage)
        staticLayerCache.withLock { store in
            if store.entriesByLayerID.count >= Self.maxUtilityCacheEntries,
               store.entriesByLayerID[layerID] == nil {
                store.entriesByLayerID.removeAll(keepingCapacity: true)
            }
            store.entriesByLayerID[layerID] = StaticLayerCacheEntry(key: key, image: wrapped)
        }
        return cachedImage
    }

    private func buildPreparedLayerImage(
        _ layer: VideoLayer,
        canvasSize: CGSize,
        input: CompositorFrameInput
    ) -> CIImage? {
        guard let sourceImage = resolveLayerImage(layer, canvasSize: canvasSize, input: input) else { return nil }

        // Convert normalized top-left UI rect -> Core Image bottom-left pixel rect.
        let targetW = max(2, layer.frame.width * canvasSize.width)
        let targetH = max(2, layer.frame.height * canvasSize.height)
        let targetX = layer.frame.minX * canvasSize.width
        let targetY = canvasSize.height - (layer.frame.minY + layer.frame.height) * canvasSize.height
        let targetRect = CGRect(x: targetX, y: targetY, width: targetW, height: targetH)

        // Fit source image into the full uncropped layer rect at local origin (0, 0, targetW, targetH)
        // so cropping trims edges in place without squashing or shifting the underlying media.
        let uncroppedLocalRect = CGRect(origin: .zero, size: CGSize(width: targetW, height: targetH))
        var rendered: CIImage
        switch layer.sourceType {
        case .camera:
            rendered = scaleAspectFill(sourceImage, into: uncroppedLocalRect)
        case .shape:
            rendered = sourceImage.cropped(to: uncroppedLocalRect)
        case .screenShare, .image, .video, .text, .liveChat, .webWidget:
            rendered = scaleAspectFit(sourceImage, into: uncroppedLocalRect)
        }

        // Apply non-destructive per-layer crop insets (Core Image uses bottom-left Y-up origin).
        let crop = layer.cropInsets.clamped()
        var effectiveLocalRect = uncroppedLocalRect
        var effectiveTargetRect = targetRect
        if !crop.isZero {
            let cropX = targetW * crop.left
            let cropY = targetH * crop.bottom
            let cropW = max(2, targetW * (1.0 - crop.left - crop.right))
            let cropH = max(2, targetH * (1.0 - crop.top - crop.bottom))
            let ciCropRect = CGRect(x: cropX, y: cropY, width: cropW, height: cropH)
            rendered = rendered
                .cropped(to: ciCropRect)
                .transformed(by: CGAffineTransform(translationX: -cropX, y: -cropY))
            effectiveLocalRect = CGRect(origin: .zero, size: CGSize(width: cropW, height: cropH))
            effectiveTargetRect = CGRect(
                x: targetRect.minX + cropX,
                y: targetRect.minY + cropY,
                width: cropW,
                height: cropH
            )
        }

        // Apply corner radius alpha mask around the visible (cropped) rect if requested.
        let maxRadius = min(effectiveLocalRect.width, effectiveLocalRect.height) * 0.5
        let clampedRadius = max(0, min(layer.cornerRadius, maxRadius))
        if clampedRadius > 0.5 {
            if let mask = Self.makeRoundedRectMask(size: effectiveLocalRect.size, cornerRadius: clampedRadius) {
                rendered = applyAlphaMask(image: rendered, mask: mask, extent: effectiveLocalRect)
            }
        }

        // Draw optional border overlay around the visible (cropped) rect (skip if color is transparent).
        if layer.borderWidth > 0.25 {
            let color = layer.borderColorHex.flatMap { TextLayerRenderer.parseHexColor($0) } ?? .white
            if color.alphaComponent > 0.001,
               let borderImage = Self.makeBorderImage(
                size: effectiveLocalRect.size,
                cornerRadius: clampedRadius,
                borderWidth: layer.borderWidth,
                color: color
            ) {
                rendered = borderImage.composited(over: rendered)
            }
        }

        // Move layer to its target position on canvas.
        rendered = rendered.transformed(by: CGAffineTransform(translationX: effectiveTargetRect.minX, y: effectiveTargetRect.minY))

        // Apply clockwise rotation around the visible rect center.
        if abs(layer.rotationDegrees) > 0.01 {
            let cx = effectiveTargetRect.midX
            let cy = effectiveTargetRect.midY
            let radians = -layer.rotationDegrees * .pi / 180.0
            let rotateTransform = CGAffineTransform(translationX: -cx, y: -cy)
                .concatenating(CGAffineTransform(rotationAngle: radians))
                .concatenating(CGAffineTransform(translationX: cx, y: cy))
            rendered = rendered.transformed(by: rotateTransform)
        }

        // Apply GPU drop shadow for non-text layers (respecting alpha silhouette, corner radius, chroma key, and rotation).
        if layer.sourceType.supportsLayerDropShadow && layer.dropShadow.isEnabled && layer.dropShadow.intensity > 0.01 {
            rendered = applyLayerDropShadow(rendered, config: layer.dropShadow)
        }

        return rendered
    }

    private func resolveLayerImage(_ layer: VideoLayer, canvasSize: CGSize, input: CompositorFrameInput) -> CIImage? {
        let base: CIImage?
        switch layer.sourceType {
        case .camera(let deviceID):
            guard let frame = input.cameraFrames[deviceID] else { return nil }
            let raw = CIImage(cvPixelBuffer: frame.pixelBuffer)
            let effect = input.cameraEffects[deviceID] ?? CameraEffectConfig()
            base = applyCameraEffects(raw, effect: effect)

        case .screenShare(let displayHint):
            if let key = displayHint, let specific = input.screenLayerFrames[key] {
                base = CIImage(cvPixelBuffer: specific.pixelBuffer)
            } else if let frame = input.screenFrame {
                base = CIImage(cvPixelBuffer: frame.pixelBuffer)
            } else {
                return nil
            }

        case .image:
            base = input.imageAssets[layer.id]?.image(at: input.elapsedTime)

        case .video:
            guard let frame = input.videoLayerFrames[layer.id] else { return nil }
            base = CIImage(cvPixelBuffer: frame.pixelBuffer)

        case .text(let content, let style):
            return textRenderer.render(content: content, style: style)?.image

        case .liveChat(let config):
            let targetSize = CGSize(
                width: max(120, layer.frame.width * canvasSize.width),
                height: max(120, layer.frame.height * canvasSize.height)
            )
            return liveChatRenderer.renderScrollingFeed(
                messages: input.liveChatMessages,
                revision: input.liveChatRevision,
                config: config,
                pixelSize: targetSize
            )

        case .webWidget(let config):
            if let captured = input.webWidgetImages[layer.id] {
                return captured.image
            }
            let targetSize = CGSize(
                width: max(160, layer.frame.width * canvasSize.width),
                height: max(90, layer.frame.height * canvasSize.height)
            )
            return WebWidgetLayerLoader.makePlaceholderImage(config: config, pixelSize: targetSize)

        case .shape(let fillColorHex):
            let nsColor = TextLayerRenderer.parseHexColor(fillColorHex) ?? NSColor.systemBlue
            let srgb = nsColor.usingColorSpace(.sRGB) ?? nsColor
            let ciColor = CIColor(
                red: srgb.redComponent,
                green: srgb.greenComponent,
                blue: srgb.blueComponent,
                alpha: srgb.alphaComponent
            )
            if layer.shapeKind == .circle {
                let w = max(2, Int((layer.frame.width * 512).rounded()))
                let h = max(2, Int((layer.frame.height * 512).rounded()))
                if let cachedCircle = Self.makeCircleShapeImage(width: w, height: h, color: srgb) {
                    return cachedCircle
                }
            }
            return CIImage(color: ciColor)
        }

        guard let resolved = base else { return nil }
        if layer.sourceType.supportsChromaKey && layer.chromaKey.isEnabled {
            return applyChromaKey(resolved, config: layer.chromaKey)
        }
        return resolved
    }

    // MARK: - Camera Effects & Geometry Helpers

    public func applyCameraEffects(_ image: CIImage, effect: CameraEffectConfig) -> CIImage {
        var result = image
        let extent = result.extent
        guard extent.width > 2, extent.height > 2 else { return result }

        // 1. Edge crops (clamped so remaining region is at least 10% of frame).
        let cropL = max(0, min(0.45, effect.cropLeft))
        let cropR = max(0, min(0.45, effect.cropRight))
        let cropT = max(0, min(0.45, effect.cropTop))
        let cropB = max(0, min(0.45, effect.cropBottom))

        let croppedW = max(2, extent.width * (1.0 - cropL - cropR))
        let croppedH = max(2, extent.height * (1.0 - cropT - cropB))
        let croppedRect = CGRect(
            x: extent.minX + extent.width * cropL,
            y: extent.minY + extent.height * cropB,
            width: croppedW,
            height: croppedH
        )
        result = result.cropped(to: croppedRect)
            .transformed(by: CGAffineTransform(translationX: -croppedRect.minX, y: -croppedRect.minY))

        // 2. Digital zoom (1.0...4.0) + framing pan (-1.0...1.0) when enabled.
        let zoom = max(1.0, min(4.0, effect.zoom))
        if effect.isDigitalZoomEnabled, zoom > 1.001 {
            let rExtent = result.extent
            let viewW = rExtent.width / zoom
            let viewH = rExtent.height / zoom
            let maxShiftX = (rExtent.width - viewW) * 0.5
            let maxShiftY = (rExtent.height - viewH) * 0.5
            let clampedPanX = max(-1.0, min(1.0, effect.panX))
            let clampedPanY = max(-1.0, min(1.0, effect.panY))

            let originX = (rExtent.width - viewW) * 0.5 + clampedPanX * maxShiftX
            let originY = (rExtent.height - viewH) * 0.5 - clampedPanY * maxShiftY
            let zoomRect = CGRect(x: originX, y: originY, width: viewW, height: viewH)
            result = result.cropped(to: zoomRect)
                .transformed(by: CGAffineTransform(translationX: -zoomRect.minX, y: -zoomRect.minY))
        }

        // 3. 90-degree clockwise rotation steps (0, 90, 180, 270).
        let turns = ((effect.rotationQuarterTurns % 4) + 4) % 4
        if turns != 0 {
            let angle = -CGFloat(turns) * (.pi / 2.0)
            let rotated = result.transformed(by: CGAffineTransform(rotationAngle: angle))
            let rExt = rotated.extent
            result = rotated.transformed(by: CGAffineTransform(translationX: -rExt.minX, y: -rExt.minY))
        }

        // 4. Horizontal mirror.
        if effect.isMirrored {
            let w = result.extent.width
            let mirror = CGAffineTransform(scaleX: -1, y: 1)
                .concatenating(CGAffineTransform(translationX: w, y: 0))
            result = result.transformed(by: mirror)
        }

        // 5. Picture Settings: Brightness & Saturation.
        let clampedBrightness = max(-100, min(100, effect.brightness))
        let clampedSaturation = max(-100, min(100, effect.saturation))
        if abs(clampedBrightness) > 0.01 || abs(clampedSaturation) > 0.01 {
            if let colorControls = CIFilter(name: "CIColorControls") {
                colorControls.setValue(result, forKey: kCIInputImageKey)
                colorControls.setValue(Double(clampedBrightness) / 200.0, forKey: kCIInputBrightnessKey)
                colorControls.setValue(max(0.0, 1.0 + Double(clampedSaturation) / 100.0), forKey: kCIInputSaturationKey)
                if let out = colorControls.outputImage {
                    result = out
                }
            }
        }

        // 6. Picture Settings: Temperature & Tint.
        let clampedTemp = max(-100, min(100, effect.temperature))
        let clampedTint = max(-100, min(100, effect.tint))
        if abs(clampedTemp) > 0.01 || abs(clampedTint) > 0.01 {
            if let tempFilter = CIFilter(name: "CITemperatureAndTint") {
                tempFilter.setValue(result, forKey: kCIInputImageKey)
                tempFilter.setValue(CIVector(x: 6500, y: 0), forKey: "inputNeutral")
                // Positive temperature shifts warmer (lower target Kelvin), negative shifts cooler.
                let targetKelvin = 6500.0 - Double(clampedTemp) * 30.0
                let targetTint = Double(clampedTint) * 1.5
                tempFilter.setValue(CIVector(x: targetKelvin, y: targetTint), forKey: "inputTargetNeutral")
                if let out = tempFilter.outputImage {
                    result = out
                }
            }
        }

        // 7. Picture Settings: Gamma.
        let clampedGamma = max(-100, min(100, effect.gamma))
        if abs(clampedGamma) > 0.01 {
            if let gammaFilter = CIFilter(name: "CIGammaAdjust") {
                gammaFilter.setValue(result, forKey: kCIInputImageKey)
                gammaFilter.setValue(pow(2.0, -Double(clampedGamma) / 100.0), forKey: "inputPower")
                if let out = gammaFilter.outputImage {
                    result = out
                }
            }
        }

        // 8. Black & White effect.
        if effect.isBlackAndWhite {
            if let mono = CIFilter(name: "CIPhotoEffectMono") {
                mono.setValue(result, forKey: kCIInputImageKey)
                if let out = mono.outputImage {
                    result = out
                }
            }
        }

        // 9. Sepia Tone effect.
        if effect.isSepiaTone {
            if let sepia = CIFilter(name: "CISepiaTone") {
                sepia.setValue(result, forKey: kCIInputImageKey)
                sepia.setValue(0.85, forKey: kCIInputIntensityKey)
                if let out = sepia.outputImage {
                    result = out
                }
            }
        }

        // 10. Gaussian Blur effect.
        let clampedBlur = max(0, min(100, effect.blurAmount))
        if effect.isBlurEnabled && clampedBlur > 0.01 {
            let preBlurExtent = result.extent
            if let blur = CIFilter(name: "CIGaussianBlur") {
                blur.setValue(result.clampedToExtent(), forKey: kCIInputImageKey)
                blur.setValue(Double(clampedBlur) * 0.35, forKey: kCIInputRadiusKey)
                if let out = blur.outputImage {
                    result = out.cropped(to: preBlurExtent)
                }
            }
        }

        // 11. Green Screen / Chroma Key (Transparent or Blur Background).
        if effect.chromaKey.isEnabled {
            result = applyChromaKey(result, config: effect.chromaKey)
        }

        return result
    }

    // MARK: - Green Screen / Chroma Key Pipeline (GPU 3D Color Cube LUT)

    private struct ChromaCubeCacheKey: Hashable, Sendable {
        let keyColorHex: String
        let fadeStep: Int
        let smoothnessStep: Int
        let spillStep: Int
    }

    private static let chromaCubeCache = OSAllocatedUnfairLock<[ChromaCubeCacheKey: Data]>(initialState: [:])
    private static let chromaCubeDimension: Int = 32

    /// Applies YCbCr chroma keying with edge smoothness, spill suppression, and optional background blur.
    public func applyChromaKey(_ image: CIImage, config: ChromaKeyConfig) -> CIImage {
        guard config.isEnabled else { return image }
        let originalExtent = image.extent
        guard originalExtent.width > 1, originalExtent.height > 1 else { return image }

        let cubeData = Self.cachedChromaCubeData(for: config)
        guard let cubeFilter = CIFilter(name: "CIColorCubeWithColorSpace") else { return image }
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        cubeFilter.setValue(Self.chromaCubeDimension, forKey: "inputCubeDimension")
        cubeFilter.setValue(cubeData, forKey: "inputCubeData")
        cubeFilter.setValue(srgb, forKey: "inputColorSpace")
        cubeFilter.setValue(image, forKey: kCIInputImageKey)
        guard let keyed = cubeFilter.outputImage?.cropped(to: originalExtent) else { return image }

        switch config.mode {
        case .transparent:
            return keyed

        case .blurBackground:
            let clampedBlur = max(0, min(100, config.blurAmount))
            let blurredBg: CIImage
            if clampedBlur > 0.5, let blurFilter = CIFilter(name: "CIGaussianBlur") {
                blurFilter.setValue(image.clampedToExtent(), forKey: kCIInputImageKey)
                blurFilter.setValue(Double(clampedBlur) * 0.45, forKey: kCIInputRadiusKey)
                blurredBg = blurFilter.outputImage?.cropped(to: originalExtent) ?? image
            } else {
                blurredBg = image
            }
            return keyed.composited(over: blurredBg).cropped(to: originalExtent)
        }
    }

    private static func cachedChromaCubeData(for config: ChromaKeyConfig) -> Data {
        let key = ChromaCubeCacheKey(
            keyColorHex: ChromaKeyConfig.sanitizedOpaqueHex(config.keyColorHex),
            fadeStep: Int(max(0, min(100, config.fadeLevel)).rounded()),
            smoothnessStep: Int(max(0, min(100, config.smoothness)).rounded()),
            spillStep: Int(max(0, min(100, config.spillSuppression)).rounded())
        )
        if let cached = chromaCubeCache.withLock({ $0[key] }) {
            return cached
        }
        let generated = buildChromaCubeData(
            keyColorHex: key.keyColorHex,
            fadeLevel: Float(key.fadeStep),
            smoothness: Float(key.smoothnessStep),
            spillSuppression: Float(key.spillStep)
        )
        chromaCubeCache.withLock { map in
            if map.count > 24 {
                map.removeAll(keepingCapacity: true)
            }
            map[key] = generated
        }
        return generated
    }

    private static func buildChromaCubeData(
        keyColorHex: String,
        fadeLevel: Float,
        smoothness: Float,
        spillSuppression: Float
    ) -> Data {
        let nsColor = TextLayerRenderer.parseHexColor(keyColorHex) ?? NSColor(srgbRed: 0, green: 0.694, blue: 0.251, alpha: 1)
        let srgbColor = nsColor.usingColorSpace(.sRGB) ?? nsColor
        let kr = Float(srgbColor.redComponent)
        let kg = Float(srgbColor.greenComponent)
        let kb = Float(srgbColor.blueComponent)

        let keyCb: Float = -0.168736 * kr - 0.331264 * kg + 0.5 * kb
        let keyCr: Float = 0.5 * kr - 0.418688 * kg - 0.081312 * kb

        // Map 0...100 UI ranges to practical YCbCr chroma radii.
        let threshold: Float = 0.02 + (fadeLevel / 100.0) * 0.48
        let feather: Float = max(0.015, (smoothness / 100.0) * 0.26)
        let spillStrength: Float = spillSuppression / 100.0
        let spillBand: Float = threshold + feather + 0.18

        let dim = chromaCubeDimension
        let denom = Float(dim - 1)
        var cube = [Float](repeating: 0, count: dim * dim * dim * 4)
        var offset = 0

        for bIdx in 0..<dim {
            let b = Float(bIdx) / denom
            for gIdx in 0..<dim {
                let g = Float(gIdx) / denom
                for rIdx in 0..<dim {
                    let r = Float(rIdx) / denom
                    let cb: Float = -0.168736 * r - 0.331264 * g + 0.5 * b
                    let cr: Float = 0.5 * r - 0.418688 * g - 0.081312 * b
                    let dist = hypotf(cb - keyCb, cr - keyCr)

                    // Smoothstep alpha from threshold -> threshold + feather.
                    let t = max(0.0, min(1.0, (dist - threshold) / feather))
                    let alpha = t * t * (3.0 - 2.0 * t)

                    var outR = r
                    var outG = g
                    var outB = b

                    // Desaturate green/blue spill near the key chroma boundary.
                    if spillStrength > 0.001 && dist < spillBand && alpha > 0.001 {
                        let spillFactor = max(0.0, min(1.0, 1.0 - (dist - threshold) / max(0.001, spillBand - threshold)))
                        let mixAmt = spillStrength * spillFactor * 0.85
                        let luma = 0.299 * r + 0.587 * g + 0.114 * b
                        outR = r + (luma - r) * mixAmt
                        outG = g + (luma - g) * mixAmt
                        outB = b + (luma - b) * mixAmt
                    }

                    // CIColorCube expects premultiplied RGBA floats.
                    cube[offset] = outR * alpha
                    cube[offset + 1] = outG * alpha
                    cube[offset + 2] = outB * alpha
                    cube[offset + 3] = alpha
                    offset += 4
                }
            }
        }

        return cube.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    private func scaleAspectFill(_ image: CIImage, into rect: CGRect) -> CIImage {
        let src = image.extent
        guard src.width > 0, src.height > 0, rect.width > 0, rect.height > 0 else { return image }

        let scale = max(rect.width / src.width, rect.height / src.height)
        let scaledW = src.width * scale
        let scaledH = src.height * scale
        let dx = rect.minX + (rect.width - scaledW) * 0.5 - src.minX * scale
        let dy = rect.minY + (rect.height - scaledH) * 0.5 - src.minY * scale

        let transform = CGAffineTransform(scaleX: scale, y: scale)
            .concatenating(CGAffineTransform(translationX: dx, y: dy))
        return image.transformed(by: transform).cropped(to: rect)
    }

    private func scaleAspectFit(_ image: CIImage, into rect: CGRect) -> CIImage {
        let src = image.extent
        guard src.width > 0, src.height > 0, rect.width > 0, rect.height > 0 else { return image }

        let scale = min(rect.width / src.width, rect.height / src.height)
        let scaledW = src.width * scale
        let scaledH = src.height * scale
        let dx = rect.minX + (rect.width - scaledW) * 0.5 - src.minX * scale
        let dy = rect.minY + (rect.height - scaledH) * 0.5 - src.minY * scale

        let transform = CGAffineTransform(scaleX: scale, y: scale)
            .concatenating(CGAffineTransform(translationX: dx, y: dy))
        return image.transformed(by: transform)
    }

    private func applyAlpha(_ image: CIImage, alpha: CGFloat) -> CIImage {
        guard let filter = CIFilter(name: "CIColorMatrix") else { return image }
        filter.setValue(image, forKey: kCIInputImageKey)
        filter.setValue(CIVector(x: 0, y: 0, z: 0, w: alpha), forKey: "inputAVector")
        return filter.outputImage ?? image
    }

    private func applySceneTransitionTransform(
        _ image: CIImage,
        transform: SceneTransitionTransform
    ) -> CIImage {
        var result = image
        if abs(transform.offsetX) > 0.01 || abs(transform.offsetY) > 0.01 {
            result = result.transformed(by: CGAffineTransform(translationX: transform.offsetX, y: transform.offsetY))
        }
        if transform.opacity < 0.9999 {
            result = applyAlpha(result, alpha: max(0.0, transform.opacity))
        }
        return result
    }

    private func blendSceneTransition(
        from outgoing: CIImage,
        to incoming: CIImage,
        state: SceneCrossDissolveState,
        now: TimeInterval,
        canvasRect: CGRect
    ) -> CIImage {
        let hasOut = state.outTransition.isActive
        let hasIn = state.inTransition.isActive

        // True cross-dissolve directly blends outgoing -> incoming without dipping through black.
        if (hasIn && state.inTransition.kind == .crossDissolve) || (hasOut && !hasIn && state.outTransition.kind == .crossDissolve) {
            let p = hasIn ? state.inProgress(at: now) : state.outProgress(at: now)
            if p >= 0.9999 {
                return incoming.cropped(to: canvasRect)
            }
            if let dissolve = CIFilter(name: "CIDissolveTransition") {
                dissolve.setValue(outgoing.cropped(to: canvasRect), forKey: kCIInputImageKey)
                dissolve.setValue(incoming.cropped(to: canvasRect), forKey: kCIInputTargetImageKey)
                dissolve.setValue(p, forKey: kCIInputTimeKey)
                if let blended = dissolve.outputImage {
                    return blended.cropped(to: canvasRect)
                }
            }
        }

        if hasIn {
            var composite = CIImage(color: .black).cropped(to: canvasRect)
            let outP = state.outProgress(at: now)
            if !hasOut || outP < 0.9999 {
                let outT = SceneTransitionTransform.evaluate(
                    kind: state.outTransition.kind,
                    phase: .out,
                    progress: outP,
                    size: canvasRect.size,
                    yAxisPointsUp: true
                )
                let transformedOut = applySceneTransitionTransform(outgoing, transform: outT)
                composite = transformedOut.composited(over: composite)
            }
            let inP = state.inProgress(at: now)
            let inT = SceneTransitionTransform.evaluate(
                kind: state.inTransition.kind,
                phase: .in,
                progress: inP,
                size: canvasRect.size,
                yAxisPointsUp: true
            )
            let transformedIn = applySceneTransitionTransform(incoming, transform: inT)
            return transformedIn.composited(over: composite).cropped(to: canvasRect)
        } else if hasOut {
            let outP = state.outProgress(at: now)
            if outP >= 0.9999 {
                return incoming.cropped(to: canvasRect)
            }
            let outT = SceneTransitionTransform.evaluate(
                kind: state.outTransition.kind,
                phase: .out,
                progress: outP,
                size: canvasRect.size,
                yAxisPointsUp: true
            )
            let transformedOut = applySceneTransitionTransform(outgoing, transform: outT)
            return transformedOut.composited(over: incoming).cropped(to: canvasRect)
        } else {
            return incoming.cropped(to: canvasRect)
        }
    }

    private func applyAlphaMask(image: CIImage, mask: CIImage, extent: CGRect) -> CIImage {
        guard let filter = CIFilter(name: "CIBlendWithAlphaMask") else { return image }
        let clearBg = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0)).cropped(to: extent)
        filter.setValue(image, forKey: kCIInputImageKey)
        filter.setValue(clearBg, forKey: kCIInputBackgroundImageKey)
        filter.setValue(mask, forKey: kCIInputMaskImageKey)
        return filter.outputImage?.cropped(to: extent) ?? image
    }

    private static func makeCircleShapeImage(width: Int, height: Int, color: NSColor) -> CIImage? {
        let srgb = color.usingColorSpace(.sRGB) ?? color
        let key = CircleShapeKey(
            width: width,
            height: height,
            red255: Int((srgb.redComponent * 255.0).rounded()),
            green255: Int((srgb.greenComponent * 255.0).rounded()),
            blue255: Int((srgb.blueComponent * 255.0).rounded()),
            alpha255: Int((srgb.alphaComponent * 255.0).rounded())
        )
        if let cached = circleShapeCache.withLock({ $0[key]?.image }) {
            return cached
        }

        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.setFillColor(
            red: srgb.redComponent,
            green: srgb.greenComponent,
            blue: srgb.blueComponent,
            alpha: srgb.alphaComponent
        )
        ctx.fillEllipse(in: rect)
        guard let cg = ctx.makeImage() else { return nil }
        let image = CIImage(cgImage: cg)
        let wrapped = SendableCIImage(image: image)
        circleShapeCache.withLock { map in
            if map.count >= maxUtilityCacheEntries {
                map.removeAll(keepingCapacity: true)
            }
            map[key] = wrapped
        }
        return image
    }

    private static func makeRoundedRectMask(size: CGSize, cornerRadius: CGFloat) -> CIImage? {
        let w = max(2, Int(ceil(size.width)))
        let h = max(2, Int(ceil(size.height)))
        let key = RoundedRectMaskKey(
            width: w,
            height: h,
            radiusTenths: Int((cornerRadius * 10.0).rounded())
        )
        if let cached = roundedRectMaskCache.withLock({ $0[key]?.image }) {
            return cached
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
        let path = CGPath(
            roundedRect: CGRect(x: 0, y: 0, width: CGFloat(w), height: CGFloat(h)),
            cornerWidth: cornerRadius,
            cornerHeight: cornerRadius,
            transform: nil
        )
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        ctx.addPath(path)
        ctx.fillPath()

        guard let cgImage = ctx.makeImage() else { return nil }
        let image = CIImage(cgImage: cgImage)
        let wrapped = SendableCIImage(image: image)
        roundedRectMaskCache.withLock { map in
            if map.count >= maxUtilityCacheEntries {
                map.removeAll(keepingCapacity: true)
            }
            map[key] = wrapped
        }
        return image
    }

    private static func makeBorderImage(
        size: CGSize,
        cornerRadius: CGFloat,
        borderWidth: CGFloat,
        color: NSColor
    ) -> CIImage? {
        let w = max(2, Int(ceil(size.width)))
        let h = max(2, Int(ceil(size.height)))
        let srgb = color.usingColorSpace(.sRGB) ?? color
        let key = BorderImageKey(
            width: w,
            height: h,
            radiusTenths: Int((cornerRadius * 10.0).rounded()),
            borderWidthTenths: Int((borderWidth * 10.0).rounded()),
            red255: Int((srgb.redComponent * 255.0).rounded()),
            green255: Int((srgb.greenComponent * 255.0).rounded()),
            blue255: Int((srgb.blueComponent * 255.0).rounded()),
            alpha255: Int((srgb.alphaComponent * 255.0).rounded())
        )
        if let cached = borderImageCache.withLock({ $0[key]?.image }) {
            return cached
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
        let inset = borderWidth * 0.5
        let rect = CGRect(x: inset, y: inset, width: max(1, CGFloat(w) - borderWidth), height: max(1, CGFloat(h) - borderWidth))
        let r = max(0, min(cornerRadius, min(rect.width, rect.height) * 0.5))
        let path = CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
        ctx.setStrokeColor(
            red: srgb.redComponent,
            green: srgb.greenComponent,
            blue: srgb.blueComponent,
            alpha: srgb.alphaComponent
        )
        ctx.setLineWidth(borderWidth)
        ctx.addPath(path)
        ctx.strokePath()

        guard let cgImage = ctx.makeImage() else { return nil }
        let image = CIImage(cgImage: cgImage)
        let wrapped = SendableCIImage(image: image)
        borderImageCache.withLock { map in
            if map.count >= maxUtilityCacheEntries {
                map.removeAll(keepingCapacity: true)
            }
            map[key] = wrapped
        }
        return image
    }

    // MARK: - CVPixelBufferPool

    private func dequeuePixelBuffer(for resolution: VideoResolution) throws -> CVPixelBuffer {
        let pool: CVPixelBufferPool = try poolState.withLockUnchecked { state in
            if state.resolution == resolution, let existing = state.pixelBufferPool {
                return existing
            }
            let newPool = try Self.createPixelBufferPool(for: resolution)
            state.resolution = resolution
            state.pixelBufferPool = newPool
            return newPool
        }

        var buffer: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer)
        guard status == kCVReturnSuccess, let pixelBuffer = buffer else {
            throw CompositorError.pixelBufferAllocationFailed(status)
        }
        return pixelBuffer
    }

    /// Renders a GPU drop shadow behind `image`, preserving its exact alpha silhouette (PNGs, GIFs, Green Screen, rounded corners, circles).
    private func applyLayerDropShadow(_ image: CIImage, config: LayerDropShadowConfig) -> CIImage {
        let clampedIntensity = max(0.0, min(200.0, config.intensity))
        guard clampedIntensity > 0.01 else { return image }

        let nsColor = (TextLayerRenderer.parseHexColor(config.colorHex) ?? .black)
            .usingColorSpace(.sRGB) ?? .black
        let shadowFill = CIImage(color: CIColor(
            red: nsColor.redComponent,
            green: nsColor.greenComponent,
            blue: nsColor.blueComponent,
            alpha: 1.0
        ))

        // Extract exact alpha silhouette tinted with shadow color (zero halo on transparent pixels).
        guard let sourceIn = CIFilter(name: "CISourceInCompositing") else { return image }
        sourceIn.setValue(shadowFill.cropped(to: image.extent), forKey: kCIInputImageKey)
        sourceIn.setValue(image, forKey: kCIInputBackgroundImageKey)
        guard var shadow = sourceIn.outputImage else { return image }

        let blurRadius = max(0.0, min(100.0, config.blurRadius))
        if blurRadius > 0.1, let blur = CIFilter(name: "CIGaussianBlur") {
            blur.setValue(shadow, forKey: kCIInputImageKey)
            blur.setValue(blurRadius, forKey: kCIInputRadiusKey)
            if let blurred = blur.outputImage {
                let pad = ceil(blurRadius * 3.0)
                shadow = blurred.cropped(to: image.extent.insetBy(dx: -pad, dy: -pad))
            }
        }

        // Scale alpha by intensity (0..100% -> 0..0.75 alpha; 100..200% -> 0.75..1.0 + boosted second pass for deeper shadow).
        let primaryAlpha = CGFloat(min(1.0, (clampedIntensity / 100.0) * 0.75))
        if let alphaMatrix = CIFilter(name: "CIColorMatrix") {
            alphaMatrix.setValue(shadow, forKey: kCIInputImageKey)
            alphaMatrix.setValue(CIVector(x: 1, y: 0, z: 0, w: 0), forKey: "inputRVector")
            alphaMatrix.setValue(CIVector(x: 0, y: 1, z: 0, w: 0), forKey: "inputGVector")
            alphaMatrix.setValue(CIVector(x: 0, y: 0, z: 1, w: 0), forKey: "inputBVector")
            alphaMatrix.setValue(CIVector(x: 0, y: 0, z: 0, w: primaryAlpha), forKey: "inputAVector")
            if let scaled = alphaMatrix.outputImage {
                shadow = scaled
            }
        }

        let radians = config.angle * .pi / 180.0
        let dist = max(0.0, min(100.0, config.offset))
        let dx = CGFloat(cos(radians) * dist)
        let dy = CGFloat(-sin(radians) * dist) // Core Image Y-up: 90° points down
        shadow = shadow.transformed(by: CGAffineTransform(translationX: dx, y: dy))

        if clampedIntensity > 100.0 {
            let extraFactor = CGFloat(min(1.0, (clampedIntensity - 100.0) / 100.0))
            if let extraMatrix = CIFilter(name: "CIColorMatrix") {
                extraMatrix.setValue(shadow, forKey: kCIInputImageKey)
                extraMatrix.setValue(CIVector(x: 1, y: 0, z: 0, w: 0), forKey: "inputRVector")
                extraMatrix.setValue(CIVector(x: 0, y: 1, z: 0, w: 0), forKey: "inputGVector")
                extraMatrix.setValue(CIVector(x: 0, y: 0, z: 1, w: 0), forKey: "inputBVector")
                extraMatrix.setValue(CIVector(x: 0, y: 0, z: 0, w: extraFactor), forKey: "inputAVector")
                if let extraShadow = extraMatrix.outputImage {
                    shadow = extraShadow.composited(over: shadow)
                }
            }
        }

        return image.composited(over: shadow)
    }

    private static func createPixelBufferPool(for resolution: VideoResolution) throws -> CVPixelBufferPool {
        let size = resolution.pixelSize
        let poolAttributes: [CFString: Any] = [
            kCVPixelBufferPoolMinimumBufferCountKey: 10
        ]
        let pixelBufferAttributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey: Int(size.width),
            kCVPixelBufferHeightKey: Int(size.height),
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any]
        ]

        var pool: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(
            kCFAllocatorDefault,
            poolAttributes as CFDictionary,
            pixelBufferAttributes as CFDictionary,
            &pool
        )
        guard status == kCVReturnSuccess, let createdPool = pool else {
            throw CompositorError.pixelBufferPoolCreationFailed(status)
        }
        return createdPool
    }
}
