import AppKit
import Foundation
import os

public enum CanvasHotkeyAction: Equatable, Sendable {
    case switchCamera(index: Int)            // 1–9 (no modifier)
    case toggleSplitScreenCamera(index: Int) // Shift + 1–9
    case toggleVideoPlayPause                // SPACE
    case publishPreviewMode                  // ⌘⏎ (menu command)
    case cancelPreviewMode                   // ⌘-esc
    case nudgeOverlay(dx: CGFloat, dy: CGFloat) // Shift + Arrow keys
    case stopRecentSoundEffect               // ⌘.
    case togglePauseRecentSoundEffect        // ⌘⌥.
    case deselectAllLayers                   // esc (unmodified)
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
    /// Optional custom hotkey handler `(keyCode, modifierMask, isRepeat) -> consumed`.
    public var onCustomKeyDown: ((UInt16, UInt32, Bool) -> Bool)?
    /// Set to `true` while the user is recording a new hotkey in the Sound Effect Options dialog.
    public var isCapturingCustomHotkey: Bool = false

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
            if self.isCapturingCustomHotkey {
                return event
            }
            // Command-Escape (⌘-esc) cancels Preview Mode from any studio window/panel (unless a modal sheet is open).
            let cleanMods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            let isEscapeKey = event.keyCode == 53 || event.charactersIgnoringModifiers == "\u{1b}"
            if isEscapeKey && cleanMods == .command && NSApp.keyWindow?.attachedSheet == nil {
                Task { @MainActor [weak self] in
                    self?.onAction?(.cancelPreviewMode)
                }
                return nil
            }
            if event.keyCode == 47 && cleanMods == .command && NSApp.keyWindow?.attachedSheet == nil {
                self.onAction?(.stopRecentSoundEffect)
                return nil
            }
            if event.keyCode == 47 && cleanMods == [.command, .option] && NSApp.keyWindow?.attachedSheet == nil {
                self.onAction?(.togglePauseRecentSoundEffect)
                return nil
            }
            // Give the front-most floating editor panel first priority for panel shortcuts (Esc Discard, Shift-Return Apply, ⌘R Revert, etc.)
            // before menu performKeyEquivalent, text field editors, or unmodified canvas hotkeys (such as Esc -> deselectAllLayers) can steal them.
            if FloatingPanelManager.shared.handleKeyDownEvent(event, in: NSApp.keyWindow) {
                return nil
            }
            if !Self.shouldIgnoreCustomSoundHotkeys(in: NSApp.keyWindow) {
                let mask = Self.modifierMask(from: event.modifierFlags)
                if self.onCustomKeyDown?(event.keyCode, mask, event.isARepeat) == true {
                    return nil
                }
            }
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

    /// Focus guard for user-assigned Sound Effect hotkeys: passes through when editing text or when a modal sheet is open.
    public static func shouldIgnoreCustomSoundHotkeys(in keyWindow: NSWindow?) -> Bool {
        guard let window = keyWindow else { return true }
        if window.attachedSheet != nil { return true }
        if let responder = window.firstResponder,
           (responder is NSText || responder is NSTextView || responder is NSTextField) {
            return true
        }
        return false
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

    public static func modifierMask(from flags: NSEvent.ModifierFlags) -> UInt32 {
        let clean = flags.intersection([.control, .option, .shift, .command])
        var mask: UInt32 = 0
        if clean.contains(.control) { mask |= SoundEffectHotkey.controlBit }
        if clean.contains(.option)  { mask |= SoundEffectHotkey.optionBit }
        if clean.contains(.shift)   { mask |= SoundEffectHotkey.shiftBit }
        if clean.contains(.command) { mask |= SoundEffectHotkey.commandBit }
        return mask
    }

    public static func makeSoundHotkey(
        keyCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags,
        charactersIgnoringModifiers: String?
    ) -> SoundEffectHotkey? {
        // Ignore Escape (53) and bare Delete/Backspace without modifiers (reserved for cancel/clear in recorder)
        let mask = modifierMask(from: modifierFlags)
        if keyCode == 53 { return nil }
        if (keyCode == 51 || keyCode == 117) && mask == 0 { return nil }

        // Ignore pure modifier key codes
        let modifierKeyCodes: Set<UInt16> = [54, 55, 56, 57, 58, 59, 60, 61, 62, 63]
        if modifierKeyCodes.contains(keyCode) { return nil }

        guard let label = keyLabel(for: keyCode, charactersIgnoringModifiers: charactersIgnoringModifiers) else {
            return nil
        }
        return SoundEffectHotkey(keyCode: keyCode, modifierMask: mask, keyLabel: label)
    }

    public static func keyLabel(for keyCode: UInt16, charactersIgnoringModifiers: String?) -> String? {
        let specialLabels: [UInt16: String] = [
            36: "↩", 48: "⇥", 49: "Space", 51: "⌫", 76: "⌤", 117: "⌦",
            115: "Home", 119: "End", 116: "PgUp", 121: "PgDn",
            122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6",
            98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12",
            105: "F13", 107: "F14", 113: "F15", 106: "F16", 64: "F17", 79: "F18", 80: "F19", 90: "F20",
            123: "←", 124: "→", 125: "↓", 126: "↑"
        ]
        if let special = specialLabels[keyCode] {
            return special
        }
        let digitLabels: [UInt16: String] = [
            18: "1", 19: "2", 20: "3", 21: "4", 23: "5",
            22: "6", 26: "7", 28: "8", 25: "9", 29: "0"
        ]
        if let digit = digitLabels[keyCode] {
            return digit
        }
        if let chars = charactersIgnoringModifiers?.trimmingCharacters(in: .whitespacesAndNewlines),
           !chars.isEmpty {
            let scalar = chars.unicodeScalars.first!
            if !CharacterSet.controlCharacters.contains(scalar) {
                return String(chars.prefix(1)).uppercased()
            }
        }
        return nil
    }

    /// Pure key-to-action resolver (unit-testable without live `NSEvent` synthesis).
    public static func resolveAction(
        charactersIgnoringModifiers: String?,
        keyCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags
    ) -> CanvasHotkeyAction? {
        let relevant = modifierFlags.intersection([.command, .option, .control, .shift])

        // Command-Escape (⌘-esc, keyCode 53) -> Cancel Preview Mode.
        if relevant == .command && keyCode == 53 {
            return .cancelPreviewMode
        }

        // Command-. (⌘., keyCode 47) -> Stop recent sound effect.
        if relevant == .command && keyCode == 47 {
            return .stopRecentSoundEffect
        }

        // Command-Option-. (⌘⌥., keyCode 47) -> Pause / Continue recent sound effect.
        if relevant == [.command, .option] && keyCode == 47 {
            return .togglePauseRecentSoundEffect
        }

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

        // Unmodified Escape (keyCode 53) -> Deselect all selected layers.
        if relevant.isEmpty && keyCode == 53 {
            return .deselectAllLayers
        }

        // Unmodified SPACE (keyCode 49) -> Video File Play / Pause.
        if relevant.isEmpty && keyCode == 49 {
            return .toggleVideoPlayPause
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
