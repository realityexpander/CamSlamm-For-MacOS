import AppKit
import SwiftUI

public struct PendingLayerSettingsRequest: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let layerID: UUID
    public let scope: OverlayScope

    public init(id: UUID = UUID(), layerID: UUID, scope: OverlayScope) {
        self.id = id
        self.layerID = layerID
        self.scope = scope
    }
}

/// Utility panel subclass that ignores `Esc` (`cancelOperation(_:)`) so only `⌘W` or the close button closes floating panels,
/// while optionally letting a panel (such as Text Settings) intercept key-down events (e.g. `⇧⏎` and `Esc`).
private final class NonEscClosablePanel: NSPanel {
    var onKeyDown: (@MainActor (NSEvent) -> Bool)?

    override func cancelOperation(_ sender: Any?) {
        // Intentionally ignored: only ⌘W, explicit panel Esc Discard handlers, or clicking the close button should close panels.
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown,
           isKeyWindow,
           attachedSheet == nil,
           let onKeyDown,
           onKeyDown(event) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .rightMouseDown {
            makeKeyAndOrderFront(nil)
        }
        if event.type == .keyDown,
           attachedSheet == nil,
           let onKeyDown,
           onKeyDown(event) {
            return
        }
        super.sendEvent(event)
    }
}

/// Manages CamSlamm's thin-titlebar floating utility panels (`NSPanel` with `.utilityWindow`),
/// keeping them floating above the main studio window and other windows while preserving
/// full keyboard focus and window-layout persistence.
@MainActor
public final class FloatingPanelManager: NSObject, NSWindowDelegate {
    public static let shared = FloatingPanelManager()

    public static let floatingWindowIDs: Set<String> = [
        CamSlammWindowID.scenes,
        CamSlammWindowID.overlays,
        CamSlammWindowID.soundLevels,
        CamSlammWindowID.soundEffects,
        CamSlammWindowID.cameraSwitcher,
        CamSlammWindowID.cameraEffects,
        CamSlammWindowID.textSettings,
        CamSlammWindowID.greenScreen,
        CamSlammWindowID.cropSettings,
        CamSlammWindowID.sizeSettings,
        CamSlammWindowID.movieSettings,
        CamSlammWindowID.dropShadowSettings,
        CamSlammWindowID.layerTransitions,
        CamSlammWindowID.layerActions,
        CamSlammWindowID.sceneTransitions,
        CamSlammWindowID.liveMonitor,
        CamSlammWindowID.liveComments,
        CamSlammWindowID.webWidgetSettings
    ]

    private var panels: [String: NonEscClosablePanel] = [:]
    private var shouldCloseHandlers: [String: @MainActor () -> Bool] = [:]
    private var keyDownHandlers: [String: @MainActor (NSEvent) -> Bool] = [:]
    private weak var liveMonitorAppState: AppState?

    private override init() {
        super.init()
    }

    public func isFloatingPanel(_ id: String) -> Bool {
        Self.floatingWindowIDs.contains(id)
    }

    public func isPanelVisible(_ id: String) -> Bool {
        panels[id]?.isVisible ?? false
    }

    public func setPanelTitle(_ title: String, for id: String) {
        panels[id]?.title = title
    }

    public func setShouldCloseHandler(for id: String, handler: (@MainActor () -> Bool)?) {
        if let handler {
            shouldCloseHandlers[id] = handler
        } else {
            shouldCloseHandlers.removeValue(forKey: id)
        }
    }

    public func setKeyDownHandler(for id: String, handler: (@MainActor (NSEvent) -> Bool)?) {
        if let handler {
            keyDownHandlers[id] = handler
        } else {
            keyDownHandlers.removeValue(forKey: id)
        }
        panels[id]?.onKeyDown = handler
    }

    public func hasKeyDownHandler(for id: String) -> Bool {
        keyDownHandlers[id] != nil
    }

    /// Dispatches a keyDown event directly to the front-most floating panel's registered key handler
    /// (for example `Esc` to Discard or `Shift-Return` to Apply) before menus, field editors, or
    /// canvas hotkeys can consume it.
    public func handleKeyDownEvent(_ event: NSEvent, in keyWindow: NSWindow?) -> Bool {
        guard let window = keyWindow,
              window.isVisible,
              window.attachedSheet == nil,
              let id = window.identifier?.rawValue,
              let handler = keyDownHandlers[id] else {
            return false
        }
        return handler(event)
    }

    public func closePanel(id: String) {
        panels[id]?.orderOut(nil)
    }

    public static func hasObjectSettings(for source: SourceType) -> Bool {
        switch source {
        case .camera, .video, .screenShare, .text, .liveChat, .webWidget:
            return true
        case .image, .shape:
            return false
        }
    }

    public func openObjectSettings(for layer: VideoLayer, scope: OverlayScope, appState: AppState) {
        switch layer.sourceType {
        case .camera(let deviceID):
            appState.selectedCameraEffectsDeviceID = deviceID
            showPanel(id: CamSlammWindowID.cameraEffects, appState: appState)
        case .text:
            if appState.selectedLayerID != layer.id || appState.selectedLayerScope != scope {
                appState.setLayerSelection(ids: [layer.id], primaryID: layer.id, anchorID: layer.id, scope: scope)
            }
            showPanel(id: CamSlammWindowID.textSettings, appState: appState)
        case .video:
            if appState.selectedLayerID != layer.id || appState.selectedLayerScope != scope {
                appState.setLayerSelection(ids: [layer.id], primaryID: layer.id, anchorID: layer.id, scope: scope)
            }
            showPanel(id: CamSlammWindowID.movieSettings, appState: appState)
        case .screenShare:
            if appState.selectedLayerID != layer.id || appState.selectedLayerScope != scope {
                appState.setLayerSelection(ids: [layer.id], primaryID: layer.id, anchorID: layer.id, scope: scope)
            }
            showPanel(id: CamSlammWindowID.overlays, appState: appState)
            appState.pendingLayerSettingsRequest = PendingLayerSettingsRequest(layerID: layer.id, scope: scope)
        case .liveChat:
            showPanel(id: CamSlammWindowID.liveComments, appState: appState)
        case .webWidget:
            if appState.selectedLayerID != layer.id || appState.selectedLayerScope != scope {
                appState.setLayerSelection(ids: [layer.id], primaryID: layer.id, anchorID: layer.id, scope: scope)
            }
            showPanel(id: CamSlammWindowID.webWidgetSettings, appState: appState)
        case .image, .shape:
            break
        }
    }

    public func windowShouldClose(_ sender: NSWindow) -> Bool {
        if let id = sender.identifier?.rawValue,
           let handler = shouldCloseHandlers[id] {
            return handler()
        }
        return true
    }

    public func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        guard sender.identifier?.rawValue == CamSlammWindowID.liveMonitor else {
            return frameSize
        }
        let outputPx = liveMonitorAppState?.effectiveOutputResolution.pixelSize ?? CGSize(width: 1920, height: 1080)
        let aspect = outputPx.width / max(1, outputPx.height)
        let chromeDeltaH = sender.frame.height - sender.contentLayoutRect.height
        let contentSize = LiveMonitorPanelGeometry.constrainedContentSize(
            forProposedWidth: frameSize.width,
            outputAspect: aspect
        )
        return NSSize(width: contentSize.width, height: contentSize.height + chromeDeltaH)
    }

    public func showPanel(id: String, appState: AppState) {
        if id == CamSlammWindowID.liveMonitor {
            liveMonitorAppState = appState
            appState.setLiveMonitorActive(true)
        }
        if let existing = panels[id] {
            existing.onKeyDown = keyDownHandlers[id]
            existing.makeKeyAndOrderFront(nil)
            return
        }

        guard let descriptor = panelDescriptor(for: id, appState: appState) else {
            return
        }

        let panel = NonEscClosablePanel(
            contentRect: NSRect(origin: .zero, size: descriptor.defaultSize),
            styleMask: [.titled, .closable, .resizable, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        panel.title = descriptor.title
        panel.identifier = NSUserInterfaceItemIdentifier(id)
        panel.delegate = self
        panel.onKeyDown = keyDownHandlers[id]
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = true
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        panel.contentViewController = NSHostingController(rootView: descriptor.rootView)
        panel.setContentSize(descriptor.defaultSize)
        if id == CamSlammWindowID.liveMonitor {
            let outputPx = appState.effectiveOutputResolution.pixelSize
            let aspect = outputPx.width / max(1, outputPx.height)
            panel.contentMinSize = LiveMonitorPanelGeometry.constrainedContentSize(
                forProposedWidth: LiveMonitorPanelGeometry.minWidth,
                outputAspect: aspect
            )
        }

        let autosaveName = "CamSlammFloatingPanel.\(id)"
        if !panel.setFrameUsingName(autosaveName) {
            panel.center()
        }
        panel.setFrameAutosaveName(autosaveName)

        panels[id] = panel
        panel.makeKeyAndOrderFront(nil)
    }

    private struct PanelDescriptor {
        let title: String
        let defaultSize: NSSize
        let rootView: AnyView
    }

    private func panelDescriptor(for id: String, appState: AppState) -> PanelDescriptor? {
        switch id {
        case CamSlammWindowID.scenes:
            return PanelDescriptor(
                title: "Scenes",
                defaultSize: NSSize(width: 280, height: 420),
                rootView: AnyView(ScenesWindowView(appState: appState))
            )
        case CamSlammWindowID.overlays:
            return PanelDescriptor(
                title: "Compositing",
                defaultSize: NSSize(width: 340, height: 540),
                rootView: AnyView(OverlaysWindowView(appState: appState))
            )
        case CamSlammWindowID.soundLevels:
            return PanelDescriptor(
                title: "Sound Levels",
                defaultSize: NSSize(width: 320, height: 440),
                rootView: AnyView(SoundLevelsWindowView(appState: appState))
            )
        case CamSlammWindowID.soundEffects:
            return PanelDescriptor(
                title: "Sound Effects",
                defaultSize: NSSize(width: 360, height: 500),
                rootView: AnyView(SoundEffectsWindowView(appState: appState))
            )
        case CamSlammWindowID.cameraSwitcher:
            return PanelDescriptor(
                title: "Camera Switcher",
                defaultSize: NSSize(width: 380, height: 300),
                rootView: AnyView(CameraSwitcherWindowView(appState: appState))
            )
        case CamSlammWindowID.cameraEffects:
            return PanelDescriptor(
                title: "Camera Effects",
                defaultSize: NSSize(width: 350, height: 680),
                rootView: AnyView(CameraEffectsWindowView(appState: appState))
            )
        case CamSlammWindowID.textSettings:
            return PanelDescriptor(
                title: "Text Settings",
                defaultSize: NSSize(width: 560, height: 460),
                rootView: AnyView(TextSettingsWindowView(appState: appState))
            )
        case CamSlammWindowID.greenScreen:
            return PanelDescriptor(
                title: "Green Screen Settings",
                defaultSize: NSSize(width: 450, height: 450),
                rootView: AnyView(GreenScreenSettingsWindowView(appState: appState))
            )
        case CamSlammWindowID.cropSettings:
            return PanelDescriptor(
                title: "Crop",
                defaultSize: NSSize(width: 480, height: 420),
                rootView: AnyView(LayerCropSettingsWindowView(appState: appState))
            )
        case CamSlammWindowID.sizeSettings:
            return PanelDescriptor(
                title: "Size & Position",
                defaultSize: NSSize(width: 480, height: 600),
                rootView: AnyView(LayerSizeSettingsWindowView(appState: appState))
            )
        case CamSlammWindowID.movieSettings:
            return PanelDescriptor(
                title: "Movie Settings",
                defaultSize: NSSize(width: 440, height: 380),
                rootView: AnyView(MovieLayerSettingsWindowView(appState: appState))
            )
        case CamSlammWindowID.dropShadowSettings:
            return PanelDescriptor(
                title: "Drop Shadow",
                defaultSize: NSSize(width: 420, height: 350),
                rootView: AnyView(LayerDropShadowSettingsWindowView(appState: appState))
            )
        case CamSlammWindowID.layerTransitions:
            return PanelDescriptor(
                title: "Layer Transitions",
                defaultSize: NSSize(width: 540, height: 660),
                rootView: AnyView(LayerTransitionsSettingsWindowView(appState: appState))
            )
        case CamSlammWindowID.layerActions:
            return PanelDescriptor(
                title: "Layer Actions",
                defaultSize: NSSize(width: 470, height: 390),
                rootView: AnyView(LayerActionsSettingsWindowView(appState: appState))
            )
        case CamSlammWindowID.sceneTransitions:
            return PanelDescriptor(
                title: "Scene Transitions",
                defaultSize: NSSize(width: 480, height: 500),
                rootView: AnyView(SceneTransitionsSettingsWindowView(appState: appState))
            )
        case CamSlammWindowID.liveMonitor:
            let outputPx = appState.effectiveOutputResolution.pixelSize
            let aspect = outputPx.width / max(1, outputPx.height)
            let defaultSize = LiveMonitorPanelGeometry.constrainedContentSize(forProposedWidth: 480, outputAspect: aspect)
            return PanelDescriptor(
                title: "Live Monitor",
                defaultSize: defaultSize,
                rootView: AnyView(LiveMonitorWindowView(appState: appState))
            )
        case CamSlammWindowID.liveComments:
            return PanelDescriptor(
                title: "Live Comments",
                defaultSize: NSSize(width: 390, height: 520),
                rootView: AnyView(LiveCommentsPanelView(appState: appState))
            )
        case CamSlammWindowID.webWidgetSettings:
            return PanelDescriptor(
                title: "Web Widget Settings",
                defaultSize: NSSize(width: 480, height: 470),
                rootView: AnyView(WebWidgetSettingsWindowView(appState: appState))
            )
        default:
            return nil
        }
    }
}
