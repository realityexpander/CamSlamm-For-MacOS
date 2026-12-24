import AppKit
import XCTest
@testable import CamSlamm

final class Module5WorkspaceTests: XCTestCase {

    // MARK: - KeyboardShortcutMonitor Resolver

    @MainActor
    func testKeyboardShortcutResolverBindings() {
        // 1–9 unmodified -> switchCamera
        XCTAssertEqual(
            KeyboardShortcutMonitor.resolveAction(charactersIgnoringModifiers: "1", keyCode: 18, modifierFlags: []),
            .switchCamera(index: 1)
        )
        XCTAssertEqual(
            KeyboardShortcutMonitor.resolveAction(charactersIgnoringModifiers: "9", keyCode: 25, modifierFlags: []),
            .switchCamera(index: 9)
        )

        // Shift + 1–9 -> toggleSplitScreenCamera
        XCTAssertEqual(
            KeyboardShortcutMonitor.resolveAction(charactersIgnoringModifiers: "2", keyCode: 19, modifierFlags: .shift),
            .toggleSplitScreenCamera(index: 2)
        )

        // SPACE -> toggleVideoPlayPause
        XCTAssertEqual(
            KeyboardShortcutMonitor.resolveAction(charactersIgnoringModifiers: " ", keyCode: 49, modifierFlags: []),
            .toggleVideoPlayPause
        )

        // Return -> publishPreviewMode
        XCTAssertEqual(
            KeyboardShortcutMonitor.resolveAction(charactersIgnoringModifiers: "\r", keyCode: 36, modifierFlags: []),
            .publishPreviewMode
        )

        // Shift + Arrow keys -> nudgeOverlay
        XCTAssertEqual(
            KeyboardShortcutMonitor.resolveAction(charactersIgnoringModifiers: nil, keyCode: 123, modifierFlags: .shift),
            .nudgeOverlay(dx: -0.01, dy: 0)
        )
        XCTAssertEqual(
            KeyboardShortcutMonitor.resolveAction(charactersIgnoringModifiers: nil, keyCode: 126, modifierFlags: .shift),
            .nudgeOverlay(dx: 0, dy: -0.01)
        )

        // Command-modified keys must NOT be swallowed by unmodified monitor (handled by SwiftUI .commands)
        XCTAssertNil(
            KeyboardShortcutMonitor.resolveAction(charactersIgnoringModifiers: "s", keyCode: 1, modifierFlags: .command)
        )
        XCTAssertNil(
            KeyboardShortcutMonitor.resolveAction(charactersIgnoringModifiers: "1", keyCode: 18, modifierFlags: .command)
        )
    }

    // MARK: - AppState Scene, Global/Scene Overlays, Copy/Paste, Resize, Nudge & Undo/Redo

    @MainActor
    func testAppStateSceneAndOverlayWorkflowsAndUndoRedo() {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CamSlammAppStateTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = AppState(store: JSONStore(baseDirectory: tempDir), startHardware: false)
        XCTAssertEqual(state.activeProfile.scenes.count, 1)

        // Create & navigate scenes
        state.createEmptyScene()
        XCTAssertEqual(state.activeProfile.scenes.count, 2)
        let secondSceneID = state.editableScene.id

        state.selectPreviousScene()
        XCTAssertNotEqual(state.editableScene.id, secondSceneID)

        state.selectLastUsedScene()
        XCTAssertEqual(state.editableScene.id, secondSceneID)

        // Add both global ("SHOW IN ALL SCENES") and scene ("SHOW IN CURRENT SCENE") text overlays
        state.addTextOverlay(scope: .global, lowerThird: false)
        XCTAssertEqual(state.activeProfile.globalLayers.count, 1)

        state.addTextOverlay(scope: .scene, lowerThird: true)
        XCTAssertEqual(state.editableScene.layers.count, 1)
        let originalFrame = state.selectedLayer!.frame

        // Resize bigger & nudge
        state.resizeSelectedOverlay(scaleFactor: 1.1)
        XCTAssertGreaterThan(state.selectedLayer!.frame.width, originalFrame.width)

        let beforeNudgeX = state.selectedLayer!.frame.origin.x
        state.nudgeSelectedOverlay(dx: 0.02, dy: 0)
        XCTAssertEqual(state.selectedLayer!.frame.origin.x, beforeNudgeX + 0.02, accuracy: 1e-5)

        // Copy & Paste as Overlay
        state.copySelectedOverlay()
        state.pasteAsOverlay()
        XCTAssertEqual(state.editableScene.layers.count, 2)

        // Undo removes pasted overlay; Redo restores it
        XCTAssertTrue(state.canUndo)
        state.undo()
        XCTAssertEqual(state.editableScene.layers.count, 1)
        XCTAssertTrue(state.canRedo)
        state.redo()
        XCTAssertEqual(state.editableScene.layers.count, 2)

        // Chrome hide toggle & fn-hold behavior
        XCTAssertFalse(state.isChromeHidden)
        state.isFnHeld = true
        XCTAssertTrue(state.isChromeHidden)
        state.isFnHeld = false
        state.isChromeHiddenByToggle = true
        XCTAssertTrue(state.isChromeHidden)
    }

    // MARK: - WindowLayoutManager Persistence

    @MainActor
    func testWindowLayoutManagerSavesAndDeletesLayouts() {
        let suiteName = "com.camslamm.tests.layouts.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let manager = WindowLayoutManager(defaults: defaults)
        let saved = manager.saveCurrentLayout(name: "Dual Monitor Studio")
        XCTAssertEqual(manager.savedLayouts.count, 1)
        XCTAssertEqual(saved.name, "Dual Monitor Studio")

        let reloaded = WindowLayoutManager(defaults: defaults)
        XCTAssertEqual(reloaded.savedLayouts.count, 1)
        XCTAssertEqual(reloaded.savedLayouts.first?.name, "Dual Monitor Studio")

        reloaded.deleteLayout(id: saved.id)
        XCTAssertTrue(reloaded.savedLayouts.isEmpty)
    }
}
