import AppKit
import CoreGraphics
import CoreImage
import Foundation
import os
import WebKit

/// Captures transparent HTML/CSS/JS web widgets (Ecamm Live widgets, OBS Browser Sources,
/// StreamElements/Streamlabs overlays, and local `.html` files) via offscreen `WKWebView`
/// instances into cached `CIImage` textures consumed by `CompositorEngine` off the main thread.
public final class WebWidgetLayerLoader: @unchecked Sendable {
    private struct FrameStoreState: @unchecked Sendable {
        var imagesByLayerID: [UUID: SendableCIImage] = [:]
        var activeAnimatingLayerIDs: Set<UUID> = []
        var revision: UInt64 = 0
    }

    @MainActor
    private final class WidgetSession {
        let layerID: UUID
        var config: WebWidgetLayerConfig
        let webView: WKWebView
        var isVisible: Bool = true
        var snapshotTimer: Timer?
        var isTakingSnapshot: Bool = false
        var lastFrameHash: UInt64 = 0
        var staticFrameStreak: Int = 0
        var securityScopedURL: URL?

        init(layerID: UUID, config: WebWidgetLayerConfig, webView: WKWebView) {
            self.layerID = layerID
            self.config = config
            self.webView = webView
        }

        func releaseSecurityScope() {
            if let url = securityScopedURL {
                url.stopAccessingSecurityScopedResource()
                securityScopedURL = nil
            }
        }
    }

    private let frameStore = OSAllocatedUnfairLock(initialState: FrameStoreState())
    @MainActor private var sessions: [UUID: WidgetSession] = [:]

    public init() {}

    /// Monotonic counter incremented only when a widget produces a visually changed frame.
    public var revision: UInt64 {
        frameStore.withLock { $0.revision }
    }

    /// Thread-safe read of the latest cached widget frame for `SceneCompositor`.
    public func currentImage(for layerID: UUID) -> SendableCIImage? {
        frameStore.withLock { $0.imagesByLayerID[layerID] }
    }

    /// Returns `true` when the widget is currently animating (i.e., changing between snapshots).
    public func isActivelyAnimating(layerID: UUID) -> Bool {
        frameStore.withLock { $0.activeAnimatingLayerIDs.contains(layerID) }
    }

    /// Normalizes a user-entered remote widget URL (auto-prepending `https://` when omitted, rejecting unsafe schemes).
    public static func normalizedRemoteURL(from raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let candidate: String
        if trimmed.contains("://") {
            candidate = trimmed
        } else {
            candidate = "https://\(trimmed)"
        }

        guard let components = URLComponents(string: candidate),
              let scheme = components.scheme?.lowercased(),
              (scheme == "https" || scheme == "http"),
              let host = components.host,
              !host.isEmpty else {
            return nil
        }
        return components.url
    }

    /// Generates the injected JS/CSS bootstrap script providing transparent background styling,
    /// custom user CSS, and lightweight `window.obsstudio` / `window.ecamm` shims.
    public static func buildInjectionScript(config: WebWidgetLayerConfig) -> String {
        var cssParts: [String] = []
        if config.transparentBackground {
            cssParts.append(
                "html, body { background: transparent !important; background-color: transparent !important; margin: 0; overflow: hidden !important; }"
            )
        }
        let custom = config.customCSS.trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty {
            cssParts.append(custom)
        }
        let combinedCSS = cssParts.joined(separator: "\n")
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "`", with: "\\`")
            .replacingOccurrences(of: "$", with: "\\$")

        return """
        (function() {
            if (!window.obsstudio) {
                window.obsstudio = {
                    pluginVersion: '30.0.0',
                    getCurrentScene: function(cb) { if (cb) cb({ name: 'CamSlamm' }); },
                    getStatus: function(cb) { if (cb) cb({ recording: false, streaming: false }); }
                };
            }
            if (!window.ecamm) {
                window.ecamm = { host: 'CamSlamm', version: '0.2' };
            }
            var cssText = `\(combinedCSS)`;
            if (cssText.length > 0) {
                var style = document.getElementById('camslamm-widget-style');
                if (!style) {
                    style = document.createElement('style');
                    style.id = 'camslamm-widget-style';
                    (document.head || document.documentElement).appendChild(style);
                }
                style.textContent = cssText;
            }
        })();
        """
    }

    /// Synchronizes active `.webWidget` layers with offscreen `WKWebView` sessions.
    @MainActor
    public func syncWidgets(_ activeWidgets: [(id: UUID, config: WebWidgetLayerConfig, isVisible: Bool)]) {
        let desiredIDs = Set(activeWidgets.map(\.id))

        // Tear down sessions for removed layers
        for existingID in Array(sessions.keys) where !desiredIDs.contains(existingID) {
            tearDownSession(for: existingID)
        }

        for entry in activeWidgets {
            if let existing = sessions[entry.id] {
                let needsReload = existing.config != entry.config
                existing.isVisible = entry.isVisible
                if needsReload {
                    tearDownSession(for: entry.id)
                    startSession(layerID: entry.id, config: entry.config, isVisible: entry.isVisible)
                } else {
                    updateTimerState(for: existing)
                }
            } else {
                startSession(layerID: entry.id, config: entry.config, isVisible: entry.isVisible)
            }
        }
    }

    /// Forces a fresh reload of an active widget's `WKWebView`.
    @MainActor
    public func reload(layerID: UUID) {
        guard let session = sessions[layerID] else { return }
        let cfg = session.config
        let vis = session.isVisible
        tearDownSession(for: layerID)
        startSession(layerID: layerID, config: cfg, isVisible: vis)
    }

    /// Stops all offscreen `WKWebView` sessions and clears cached frames.
    @MainActor
    public func stopAll() {
        for id in Array(sessions.keys) {
            tearDownSession(for: id)
        }
        frameStore.withLock { st in
            st.imagesByLayerID.removeAll()
            st.activeAnimatingLayerIDs.removeAll()
            st.revision &+= 1
        }
    }

    // MARK: - Private Session Lifecycle

    @MainActor
    private func startSession(layerID: UUID, config: WebWidgetLayerConfig, isVisible: Bool) {
        let webConfig = WKWebViewConfiguration()
        webConfig.mediaTypesRequiringUserActionForPlayback = []
        webConfig.suppressesIncrementalRendering = false

        let userContent = WKUserContentController()
        let script = WKUserScript(
            source: Self.buildInjectionScript(config: config),
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: false
        )
        userContent.addUserScript(script)
        webConfig.userContentController = userContent

        let frame = CGRect(x: 0, y: 0, width: CGFloat(config.pixelWidth), height: CGFloat(config.pixelHeight))
        let webView = WKWebView(frame: frame, configuration: webConfig)
        webView.setValue(!config.transparentBackground, forKey: "drawsBackground")

        let session = WidgetSession(layerID: layerID, config: config, webView: webView)
        session.isVisible = isVisible

        // Load either local .html file bookmark or remote URL
        if let bookmark = config.localFileBookmark {
            var isStale = false
            if let fileURL = try? URL(
                resolvingBookmarkData: bookmark,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) {
                if fileURL.startAccessingSecurityScopedResource() {
                    session.securityScopedURL = fileURL
                }
                webView.loadFileURL(fileURL, allowingReadAccessTo: fileURL.deletingLastPathComponent())
            }
        } else if let remoteURL = Self.normalizedRemoteURL(from: config.urlString) {
            var request = URLRequest(url: remoteURL)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            webView.load(request)
        }

        sessions[layerID] = session
        updateTimerState(for: session)
    }

    @MainActor
    private func tearDownSession(for layerID: UUID) {
        guard let session = sessions.removeValue(forKey: layerID) else { return }
        session.snapshotTimer?.invalidate()
        session.snapshotTimer = nil
        session.webView.stopLoading()
        session.releaseSecurityScope()
        frameStore.withLock { st in
            st.imagesByLayerID.removeValue(forKey: layerID)
            st.activeAnimatingLayerIDs.remove(layerID)
            st.revision &+= 1
        }
    }

    @MainActor
    private func updateTimerState(for session: WidgetSession) {
        if !session.isVisible {
            session.snapshotTimer?.invalidate()
            session.snapshotTimer = nil
            frameStore.withLock { st in
                st.activeAnimatingLayerIDs.remove(session.layerID)
            }
            return
        }

        guard session.snapshotTimer == nil else { return }
        let interval = 1.0 / Double(max(1, min(30, session.config.targetFPS)))
        let layerID = session.layerID
        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.captureSnapshot(for: layerID)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        session.snapshotTimer = timer
        captureSnapshot(for: layerID)
    }

    @MainActor
    private func captureSnapshot(for layerID: UUID) {
        guard let session = sessions[layerID],
              session.isVisible,
              !session.isTakingSnapshot else {
            return
        }
        session.isTakingSnapshot = true

        let snapConfig = WKSnapshotConfiguration()
        snapConfig.rect = CGRect(
            x: 0,
            y: 0,
            width: CGFloat(session.config.pixelWidth),
            height: CGFloat(session.config.pixelHeight)
        )
        snapConfig.snapshotWidth = NSNumber(value: session.config.pixelWidth)
        snapConfig.afterScreenUpdates = false

        Task { @MainActor [weak self, weak session] in
            guard let self, let session else { return }
            defer { session.isTakingSnapshot = false }
            guard let image = try? await session.webView.takeSnapshot(configuration: snapConfig),
                  let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                return
            }

            let hash = Self.fastFrameFingerprint(cgImage)
            if hash == session.lastFrameHash && session.staticFrameStreak > 0 {
                session.staticFrameStreak += 1
                if session.staticFrameStreak >= 10 {
                    self.frameStore.withLock { st in
                        st.activeAnimatingLayerIDs.remove(layerID)
                    }
                }
                return
            }

            session.lastFrameHash = hash
            session.staticFrameStreak = 1
            let ciImage = CIImage(cgImage: cgImage)
            let wrapped = SendableCIImage(image: ciImage)
            self.frameStore.withLock { st in
                st.imagesByLayerID[layerID] = wrapped
                st.activeAnimatingLayerIDs.insert(layerID)
                st.revision &+= 1
            }
        }
    }

    /// Lightweight deterministic pixel-sampling hash so static widgets reuse their cached bitmap at ~0% compositor cost.
    private static func fastFrameFingerprint(_ cgImage: CGImage) -> UInt64 {
        guard let dataProvider = cgImage.dataProvider,
              let cfData = dataProvider.data else {
            return UInt64(cgImage.width) ^ (UInt64(cgImage.height) << 16)
        }
        let length = CFDataGetLength(cfData)
        guard length > 0, let ptr = CFDataGetBytePtr(cfData) else { return 0 }
        var hash: UInt64 = 14695981039346656037
        let sampleCount = 64
        let stride = max(1, length / sampleCount)
        var idx = 0
        while idx < length {
            hash ^= UInt64(ptr[idx])
            hash &*= 1099511628211
            idx += stride
        }
        return hash
    }

    /// Renders a crisp placeholder `CIImage` when a Web Widget layer has no URL/file configured yet or is loading.
    public static func makePlaceholderImage(config: WebWidgetLayerConfig, pixelSize: CGSize) -> CIImage? {
        let w = max(120, Int(pixelSize.width.rounded()))
        let h = max(80, Int(pixelSize.height.rounded()))
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }

        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: 1, y: -1)
        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx
        defer { NSGraphicsContext.restoreGraphicsState() }

        let bounds = CGRect(x: 0, y: 0, width: w, height: h)
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 14, yRadius: 14)
        NSColor(red: 0.14, green: 0.10, blue: 0.24, alpha: 0.72).setFill()
        path.fill()
        NSColor.systemPurple.withAlphaComponent(0.75).setStroke()
        path.lineWidth = 2
        path.stroke()

        let title = config.urlString.isEmpty && config.localFileBookmark == nil
            ? "Web Widget — Open Settings to Set URL or HTML File"
            : "Loading Web Widget…"
        let attr = NSAttributedString(
            string: title,
            attributes: [
                .font: NSFont.systemFont(ofSize: max(14, min(28, CGFloat(h) * 0.08)), weight: .semibold),
                .foregroundColor: NSColor.white
            ]
        )
        let textSize = attr.size()
        attr.draw(at: CGPoint(x: max(16, (CGFloat(w) - textSize.width) * 0.5), y: (CGFloat(h) - textSize.height) * 0.5))

        guard let cg = ctx.makeImage() else { return nil }
        return CIImage(cgImage: cg)
    }
}
