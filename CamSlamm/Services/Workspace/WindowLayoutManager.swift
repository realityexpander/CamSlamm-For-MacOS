import AppKit
import Foundation
import Observation

public enum CamSlammWindowID {
    public static let main = "main-studio"
    public static let scenes = "scenes-panel"
    public static let overlays = "overlays-panel"
    public static let soundLevels = "sound-levels-panel"
    public static let soundEffects = "sound-effects-panel"
    public static let cameraSwitcher = "camera-switcher-panel"
    public static let cameraEffects = "camera-effects-panel"
    public static let textSettings = "text-settings-panel"
    public static let greenScreen = "green-screen-panel"
    public static let cropSettings = "crop-settings-panel"
    public static let sizeSettings = "size-settings-panel"
    public static let movieSettings = "movie-settings-panel"
    public static let dropShadowSettings = "drop-shadow-settings-panel"
    public static let layerTransitions = "layer-transitions-panel"
    public static let layerActions = "layer-actions-panel"
    public static let sceneTransitions = "scene-transitions-panel"
    public static let liveMonitor = "live-monitor-panel"
    public static let liveComments = "live-comments-panel"
    public static let webWidgetSettings = "web-widget-settings-panel"
    public static let uploadQueue = "upload-queue-panel"
    public static let preferences = "preferences-panel"
    public static let profileInfo = "profile-info-panel"
}

public struct SavedWindowLayout: Identifiable, Codable, Sendable, Equatable {
    public var id: UUID
    public var name: String
    public var framesByTitle: [String: CGRect]

    public init(id: UUID = UUID(), name: String, framesByTitle: [String: CGRect]) {
        self.id = id
        self.name = name
        self.framesByTitle = framesByTitle
    }
}

/// Manages `Window -> Window Layout -> New Window Layout` and `Window -> Move All Windows To`.
@Observable
@MainActor
public final class WindowLayoutManager {
    private static let defaultsKey = "com.camslamm.savedWindowLayouts"

    public private(set) var savedLayouts: [SavedWindowLayout] = []
    @ObservationIgnored private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        loadLayouts()
    }

    public func loadLayouts() {
        guard let data = defaults.data(forKey: Self.defaultsKey),
              let decoded = try? JSONDecoder().decode([SavedWindowLayout].self, from: data) else {
            savedLayouts = []
            return
        }
        savedLayouts = decoded
    }

    @discardableResult
    public func saveCurrentLayout(name: String) -> SavedWindowLayout {
        var frames: [String: CGRect] = [:]
        for window in NSApp.windows where window.isVisible && !window.title.isEmpty {
            frames[window.title] = window.frame
        }
        let layout = SavedWindowLayout(name: name, framesByTitle: frames)
        savedLayouts.removeAll { $0.name == name }
        savedLayouts.append(layout)
        persistLayouts()
        return layout
    }

    public func applyLayout(_ layout: SavedWindowLayout) {
        for window in NSApp.windows {
            if let rect = layout.framesByTitle[window.title] {
                window.setFrame(rect, display: true, animate: true)
            }
        }
    }

    public func deleteLayout(id: UUID) {
        savedLayouts.removeAll { $0.id == id }
        persistLayouts()
    }

    /// Moves all visible CamSlamm windows onto `targetScreen`, preserving relative offsets.
    public func moveAllWindows(to targetScreen: NSScreen) {
        let visibleFrame = targetScreen.visibleFrame
        let windows = NSApp.windows.filter { $0.isVisible }
        guard !windows.isEmpty else { return }

        // Compute bounding box of current windows and shift to target screen center.
        var unionRect = windows[0].frame
        for win in windows.dropFirst() {
            unionRect = unionRect.union(win.frame)
        }

        let dx = visibleFrame.midX - unionRect.midX
        let dy = visibleFrame.midY - unionRect.midY

        for win in windows {
            var newFrame = win.frame.offsetBy(dx: dx, dy: dy)
            // Keep window within target screen visible bounds.
            newFrame.origin.x = max(visibleFrame.minX, min(newFrame.origin.x, visibleFrame.maxX - newFrame.width))
            newFrame.origin.y = max(visibleFrame.minY, min(newFrame.origin.y, visibleFrame.maxY - newFrame.height))
            win.setFrame(newFrame, display: true, animate: true)
        }
    }

    private func persistLayouts() {
        if let data = try? JSONEncoder().encode(savedLayouts) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
    }
}
