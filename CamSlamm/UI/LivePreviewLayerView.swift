import AppKit
import CoreVideo
import IOSurface
import QuartzCore
import SwiftUI

/// Drives a dedicated `CALayer` directly from `IOSurface`-backed `CVPixelBuffer` frames
/// without `CIContext.createCGImage` GPU→CPU readbacks or `@Observable` SwiftUI view diffing.
@MainActor
public final class LivePreviewSurfaceController {
    private weak var hostedView: LivePreviewSurfaceNSView?
    private var latestFrame: SendablePixelBuffer?

    /// Total frames presented to the attached `CALayer` (for diagnostics and unit testing).
    public private(set) var presentedFrameCount: UInt64 = 0
    /// Total frames skipped because the Main Window was occluded (hidden/minimized).
    public private(set) var droppedOccludedFrameCount: UInt64 = 0

    public init() {}

    /// Presents `frame` zero-copy to the attached `CALayer` (skipping draw when the window is occluded).
    public func present(_ frame: SendablePixelBuffer) {
        latestFrame = frame
        guard let view = hostedView else { return }
        if let window = view.window, !window.occlusionState.contains(.visible) {
            droppedOccludedFrameCount &+= 1
            return
        }
        view.display(frame: frame)
        presentedFrameCount &+= 1
    }

    /// Re-presents the latest retained frame when a window becomes visible after occlusion.
    fileprivate func refreshAttachedViewIfNeeded() {
        guard let frame = latestFrame, let view = hostedView else { return }
        if let window = view.window, !window.occlusionState.contains(.visible) {
            return
        }
        view.display(frame: frame)
        presentedFrameCount &+= 1
    }

    fileprivate func attach(view: LivePreviewSurfaceNSView) {
        hostedView = view
        view.controller = self
        if let frame = latestFrame {
            view.display(frame: frame)
            presentedFrameCount &+= 1
        }
    }

    fileprivate func detach(view: LivePreviewSurfaceNSView) {
        if hostedView === view {
            hostedView = nil
        }
    }

    /// Clears the retained frame and empties the preview layer.
    public func clear() {
        latestFrame = nil
        hostedView?.clear()
    }
}

/// Zero-copy `NSViewRepresentable` video canvas backed by an `IOSurface`-fed `CALayer`.
struct LivePreviewLayerView: NSViewRepresentable {
    let controller: LivePreviewSurfaceController

    func makeNSView(context: Context) -> LivePreviewSurfaceNSView {
        let view = LivePreviewSurfaceNSView(frame: .zero)
        controller.attach(view: view)
        return view
    }

    func updateNSView(_ nsView: LivePreviewSurfaceNSView, context: Context) {
        if nsView.controller !== controller {
            controller.attach(view: nsView)
        }
    }

    static func dismantleNSView(_ nsView: LivePreviewSurfaceNSView, coordinator: ()) {
        nsView.controller?.detach(view: nsView)
        nsView.clear()
    }
}

/// AppKit host view whose backing `CALayer.contents` is updated directly with the frame's `IOSurface`.
final class LivePreviewSurfaceNSView: NSView {
    weak var controller: LivePreviewSurfaceController?
    private var retainedFrame: SendablePixelBuffer?
    nonisolated(unsafe) private var occlusionObserver: NSObjectProtocol?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        configureLayer(layer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let observer = occlusionObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    override func makeBackingLayer() -> CALayer {
        let backing = CALayer()
        configureLayer(backing)
        return backing
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil, let observer = occlusionObserver {
            NotificationCenter.default.removeObserver(observer)
            occlusionObserver = nil
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let observer = occlusionObserver {
            NotificationCenter.default.removeObserver(observer)
            occlusionObserver = nil
        }
        guard let window else { return }
        occlusionObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let win = self.window, win.occlusionState.contains(.visible) else { return }
                self.controller?.refreshAttachedViewIfNeeded()
            }
        }
        if window.occlusionState.contains(.visible) {
            controller?.refreshAttachedViewIfNeeded()
        }
    }

    func display(frame: SendablePixelBuffer) {
        // Retain the pixel buffer while displayed so CVPixelBufferPool never recycles an in-use surface.
        retainedFrame = frame
        guard let targetLayer = layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let surface = CVPixelBufferGetIOSurface(frame.pixelBuffer)?.takeUnretainedValue() {
            targetLayer.contents = surface
        }
        CATransaction.commit()
    }

    func clear() {
        retainedFrame = nil
        guard let targetLayer = layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        targetLayer.contents = nil
        CATransaction.commit()
    }

    private func configureLayer(_ targetLayer: CALayer?) {
        guard let targetLayer else { return }
        targetLayer.contentsGravity = .resizeAspect
        targetLayer.backgroundColor = NSColor.black.cgColor
        targetLayer.isOpaque = true
        targetLayer.magnificationFilter = .linear
        targetLayer.minificationFilter = .trilinear
    }
}
