import AppKit
import SwiftUI

/// Manages CamSlamm's thin-titlebar floating utility panels (`NSPanel` with `.utilityWindow`),
/// keeping them floating above the main studio window and other windows while preserving
/// full keyboard focus and window-layout persistence.
@MainActor
public final class FloatingPanelManager {
    public static let shared = FloatingPanelManager()

    public static let floatingWindowIDs: Set<String> = [
        CamSlammWindowID.scenes,
        CamSlammWindowID.overlays,
        CamSlammWindowID.soundLevels,
        CamSlammWindowID.soundEffects,
        CamSlammWindowID.cameraSwitcher,
        CamSlammWindowID.cameraEffects
    ]

    private var panels: [String: NSPanel] = [:]

    private init() {}

    public func isFloatingPanel(_ id: String) -> Bool {
        Self.floatingWindowIDs.contains(id)
    }

    public func showPanel(id: String, appState: AppState) {
        if let existing = panels[id] {
            existing.makeKeyAndOrderFront(nil)
            return
        }

        guard let descriptor = panelDescriptor(for: id, appState: appState) else {
            return
        }

        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: descriptor.defaultSize),
            styleMask: [.titled, .closable, .resizable, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        panel.title = descriptor.title
        panel.identifier = NSUserInterfaceItemIdentifier(id)
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = true
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        panel.contentViewController = NSHostingController(rootView: descriptor.rootView)
        panel.setContentSize(descriptor.defaultSize)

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
                defaultSize: NSSize(width: 340, height: 380),
                rootView: AnyView(CameraEffectsWindowView(appState: appState))
            )
        default:
            return nil
        }
    }
}
