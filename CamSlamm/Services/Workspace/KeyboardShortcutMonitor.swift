import AppKit
import Foundation
import os

public enum CanvasHotkeyAction: Equatable, Sendable {
    case switchCamera(index: Int)            // 1–9 (no modifier)
    case toggleSplitScreenCamera(index: Int) // Shift + 1–9
    case toggleVideoPlayPause                // SPACE
    case publishPreviewMode                  // Return (↵)
    case nudgeOverlay(dx: CGFloat, dy: CGFloat) // Shift + Arrow keys
}

/// Local AppKit key-event monitor for unmodified Ecamm-parity hotkeys and `fn`-hold chrome hiding,
/// with strict focus guards so typing in text fields/search bars/sliders is never intercepted.
@MainActor
public final class KeyboardShortcutMonitor {
    private struct MonitorTokens: @unchecked Sendable {
        var keyDown: Any?
        var flagsChanged: Any?
    }

    private nonisolated let tokens = OSAllocatedUnfairLock(initialState: MonitorTokens())

    public var onAction: ((CanvasHotkeyAction) -> Void)?
    public var onFnHoldChanged: ((Bool) -> Void)?

    public init() {}

    deinit {
        let (kd, fc) = tokens.withLockUnchecked { st -> (Any?, Any?) in
            let pair = (st.keyDown, st.flagsChanged)
            st.keyDown = nil
            st.flagsChanged = nil
            return pair
        }
        if let kd { NSEvent.removeMonitor(kd) }
        if let fc { NSEvent.removeMonitor(fc) }
    }

    public func start() {
        let alreadyStarted = tokens.withLockUnchecked { $0.keyDown != nil }
        guard !alreadyStarted else { return }

        let kd = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            guard !Self.shouldIgnoreUnmodifiedHotkeys(in: NSApp.keyWindow) else {
                return event
            }
            if let action = Self.resolveAction(
                charactersIgnoringModifiers: event.charactersIgnoringModifiers,
                keyCode: event.keyCode,
                modifierFlags: event.modifierFlags
            ) {
                self.onAction?(action)
                return nil // Consume handled canvas hotkey
            }
            return event
        }

        let fc = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            let isFnPressed = event.modifierFlags.contains(.function)
            self?.onFnHoldChanged?(isFnPressed)
            return event
        }

        tokens.withLockUnchecked { st in
            st.keyDown = kd
            st.flagsChanged = fc
        }
    }

    public func stop() {
        let (kd, fc) = tokens.withLockUnchecked { st -> (Any?, Any?) in
            let pair = (st.keyDown, st.flagsChanged)
            st.keyDown = nil
            st.flagsChanged = nil
            return pair
        }
        if let kd { NSEvent.removeMonitor(kd) }
        if let fc { NSEvent.removeMonitor(fc) }
    }

    /// Focus guard: returns `true` when unmodified keys must pass through to text inputs, sliders, or auxiliary editors.
    public static func shouldIgnoreUnmodifiedHotkeys(in keyWindow: NSWindow?) -> Bool {
        guard let window = keyWindow else { return true }
        if window.attachedSheet != nil { return true }

        let blockedTitles = ["Preferences", "Upload Queue", "CamSlamm Pro"]
        if blockedTitles.contains(window.title) {
            return true
        }

        guard let responder = window.firstResponder else { return false }
        if responder is NSText || responder is NSTextView || responder is NSTextField || responder is NSSlider {
            return true
        }
        return false
    }

    /// Pure key-to-action resolver (unit-testable without live `NSEvent` synthesis).
    public static func resolveAction(
        charactersIgnoringModifiers: String?,
        keyCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags
    ) -> CanvasHotkeyAction? {
        let relevant = modifierFlags.intersection([.command, .option, .control, .shift])

        // Reject if Command, Option, or Control is held (those are handled by SwiftUI .commands menu items).
        if relevant.contains(.command) || relevant.contains(.option) || relevant.contains(.control) {
            return nil
        }

        // Shift + Arrow keys -> nudge selected overlay by 1% of canvas.
        if relevant == .shift {
            switch keyCode {
            case 123: return .nudgeOverlay(dx: -0.01, dy: 0) // Left
            case 124: return .nudgeOverlay(dx: 0.01, dy: 0)  // Right
            case 125: return .nudgeOverlay(dx: 0, dy: 0.01)  // Down
            case 126: return .nudgeOverlay(dx: 0, dy: -0.01) // Up
            default: break
            }
        }

        // Unmodified SPACE (keyCode 49) -> Video File Play / Pause.
        if relevant.isEmpty && keyCode == 49 {
            return .toggleVideoPlayPause
        }

        // Unmodified Return (keyCode 36) -> Publish Preview Mode.
        if relevant.isEmpty && keyCode == 36 {
            return .publishPreviewMode
        }

        // Number keys 1...9 (unmodified = switch camera; Shift + 1...9 = toggle split-screen camera).
        let numberKeyCodes: [UInt16: Int] = [
            18: 1, 19: 2, 20: 3, 21: 4, 23: 5, 22: 6, 26: 7, 28: 8, 25: 9
        ]
        if let digit = numberKeyCodes[keyCode] {
            if relevant.isEmpty {
                return .switchCamera(index: digit)
            } else if relevant == .shift {
                return .toggleSplitScreenCamera(index: digit)
            }
        }

        if let chars = charactersIgnoringModifiers, chars.count == 1, let digit = Int(chars), (1...9).contains(digit) {
            if relevant.isEmpty {
                return .switchCamera(index: digit)
            } else if relevant == .shift {
                return .toggleSplitScreenCamera(index: digit)
            }
        }

        return nil
    }
}
