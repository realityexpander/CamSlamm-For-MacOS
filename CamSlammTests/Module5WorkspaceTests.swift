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

    @MainActor
    func testCompositingShapeReorderCutDuplicateAndColorHex() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CamSlammCompositingTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = AppState(store: JSONStore(baseDirectory: tempDir), startHardware: false)

        // 1. Add Shape layer & verify Codable round-trip
        state.addShapeOverlay(scope: .scene, fillColorHex: "#FF3366CC")
        XCTAssertEqual(state.editableScene.layers.count, 1)
        let shapeLayer = try XCTUnwrap(state.selectedLayer)
        if case .shape(let hex) = shapeLayer.sourceType {
            XCTAssertEqual(hex, "#FF3366CC")
        } else {
            XCTFail("Expected .shape sourceType")
        }
        let encoded = try JSONEncoder().encode(shapeLayer)
        let decoded = try JSONDecoder().decode(VideoLayer.self, from: encoded)
        XCTAssertEqual(decoded.sourceType, shapeLayer.sourceType)

        // 2. Duplicate layer
        state.duplicateSelectedLayer()
        XCTAssertEqual(state.editableScene.layers.count, 2)
        let dupID = try XCTUnwrap(state.selectedLayerID)
        XCTAssertNotEqual(dupID, shapeLayer.id)

        // 3. Reorder layers (move top row to bottom)
        let sortedBefore = state.editableScene.layers.sorted { $0.zIndex > $1.zIndex }
        let topIDBefore = sortedBefore[0].id
        state.reorderLayers(fromOffsets: IndexSet(integer: 0), toOffset: 2, scope: .scene)
        let sortedAfter = state.editableScene.layers.sorted { $0.zIndex > $1.zIndex }
        XCTAssertEqual(sortedAfter.last?.id, topIDBefore)
        XCTAssertGreaterThan(sortedAfter[0].zIndex, sortedAfter[1].zIndex)

        // 4. Cut & Paste
        state.selectedLayerID = sortedAfter[0].id
        state.cutSelectedOverlay()
        XCTAssertEqual(state.editableScene.layers.count, 1)
        XCTAssertTrue(state.hasCopiedOverlay)
        state.pasteAsOverlay()
        XCTAssertEqual(state.editableScene.layers.count, 2)

        // 5. RGBA & transparent hex color round-trip
        let transparent = try XCTUnwrap(TextLayerRenderer.parseHexColor("#00000000"))
        XCTAssertEqual(transparent.alphaComponent, 0.0, accuracy: 0.001)
        XCTAssertEqual(TextLayerRenderer.hexString(from: transparent), "#00000000")

        let accent = try XCTUnwrap(TextLayerRenderer.parseHexColor("#33669980"))
        XCTAssertEqual(TextLayerRenderer.hexString(from: accent), "#33669980")
    }

    @MainActor
    func testLayerLockDragDropReorderAndNumericStepper() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CamSlammLockTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = AppState(store: JSONStore(baseDirectory: tempDir), startHardware: false)
        state.addShapeOverlay(scope: .scene, fillColorHex: "#FF0000FF")
        let firstID = try XCTUnwrap(state.selectedLayerID)
        state.addShapeOverlay(scope: .scene, fillColorHex: "#00FF00FF")
        let secondID = try XCTUnwrap(state.selectedLayerID)

        // Lock second layer
        state.toggleLayerLock(id: secondID, scope: .scene)
        XCTAssertTrue(state.selectedLayer?.isLocked == true)

        // Locked layer blocks move/edit/delete
        let originalFrame = try XCTUnwrap(state.selectedLayer?.frame)
        state.nudgeSelectedOverlay(dx: 0.1, dy: 0.1)
        XCTAssertEqual(state.selectedLayer?.frame, originalFrame)
        state.deleteSelectedLayer()
        XCTAssertEqual(state.editableScene.layers.count, 2)

        // Locked layer STILL allows drag-and-drop z-order reordering
        state.moveLayer(draggedID: secondID, toTargetID: firstID, scope: .scene)
        let sorted = state.editableScene.layers.sorted { $0.zIndex > $1.zIndex }
        XCTAssertEqual(sorted.first?.id, firstID)
        XCTAssertEqual(sorted.last?.id, secondID)

        // Deselect clears selection
        state.clearLayerSelection()
        XCTAssertNil(state.selectedLayerID)

        // Numeric stepper: ±1, Shift ±10, clamped to bounds
        XCTAssertEqual(NumericStepperMath.steppedValue(current: 50, direction: 1, shiftPressed: false, range: 0...100), 51)
        XCTAssertEqual(NumericStepperMath.steppedValue(current: 50, direction: -1, shiftPressed: false, range: 0...100), 49)
        XCTAssertEqual(NumericStepperMath.steppedValue(current: 50, direction: 1, shiftPressed: true, range: 0...100), 60)
        XCTAssertEqual(NumericStepperMath.steppedValue(current: 50, direction: -1, shiftPressed: true, range: 0...100), 40)
        XCTAssertEqual(NumericStepperMath.steppedValue(current: 95, direction: 1, shiftPressed: true, range: 0...100), 100)
        XCTAssertEqual(NumericStepperMath.steppedValue(current: -175, direction: -1, shiftPressed: true, range: -180...180), -180)
    }
}
