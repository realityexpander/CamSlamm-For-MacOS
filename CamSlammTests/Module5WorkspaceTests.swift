import AppKit
import AVFoundation
import CoreImage
import os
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

        // Unmodified Return is no longer consumed (Publish now uses ⌘⏎ via SwiftUI commands)
        XCTAssertNil(
            KeyboardShortcutMonitor.resolveAction(charactersIgnoringModifiers: "\r", keyCode: 36, modifierFlags: [])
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

        // Command-Escape (⌘-esc, keyCode 53) -> cancelPreviewMode
        XCTAssertEqual(
            KeyboardShortcutMonitor.resolveAction(charactersIgnoringModifiers: "\u{1B}", keyCode: 53, modifierFlags: .command),
            .cancelPreviewMode
        )
        // Unmodified Escape (keyCode 53) -> deselectAllLayers (Build 68)
        XCTAssertEqual(
            KeyboardShortcutMonitor.resolveAction(charactersIgnoringModifiers: "\u{1B}", keyCode: 53, modifierFlags: []),
            .deselectAllLayers
        )

        // Other Command-modified keys must NOT be swallowed by unmodified monitor (handled by SwiftUI .commands)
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

    @MainActor
    func testProfilesAndPortableDocumentExportImport() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CamSlammProfileDocTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let suiteName = "com.camslamm.tests.profiles.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = AppState(store: JSONStore(baseDirectory: tempDir), defaults: defaults, startHardware: false)
        let second = state.createProfile(name: "Podcast Channel")
        XCTAssertEqual(state.profiles.count, 2)
        XCTAssertEqual(state.activeProfileID, second.id)

        state.renameProfile(id: second.id, name: "Tech Podcast")
        XCTAssertEqual(state.activeProfile.name, "Tech Podcast")

        state.addShapeOverlay(scope: .scene, fillColorHex: "#112233FF")
        state.createEmptyScene()
        XCTAssertEqual(state.activeProfile.scenes.count, 2)

        // 1. Export & import Profile document (regenerates UUIDs)
        let profileData = try StudioDocumentExporter.encodeProfile(state.activeProfile)
        let importedProfile = try state.importProfile(from: profileData)
        XCTAssertNotEqual(importedProfile.id, second.id)
        XCTAssertEqual(importedProfile.name, "Tech Podcast")
        XCTAssertEqual(importedProfile.scenes.count, 2)
        XCTAssertEqual(state.profiles.count, 3)

        // 2. Export & import Single Scene document
        let singleScene = try XCTUnwrap(state.activeProfile.scenes.first)
        let singleSceneData = try StudioDocumentExporter.encodeScene(singleScene)
        let importedScene = try state.importScene(from: singleSceneData)
        XCTAssertNotEqual(importedScene.id, singleScene.id)
        XCTAssertEqual(state.activeProfile.scenes.count, 3)

        // 3. Export & import All Scenes document (Append and Replace)
        let collectionData = try StudioDocumentExporter.encodeSceneCollection(
            profileName: state.activeProfile.name,
            scenes: state.activeProfile.scenes,
            globalLayers: state.activeProfile.globalLayers
        )
        let appended = try state.importSceneCollection(from: collectionData, replaceExisting: false)
        XCTAssertEqual(appended.count, 3)
        XCTAssertEqual(state.activeProfile.scenes.count, 6)

        let replaced = try state.importSceneCollection(from: collectionData, replaceExisting: true)
        XCTAssertEqual(replaced.count, 3)
        XCTAssertEqual(state.activeProfile.scenes.count, 3)

        // 4. Duplicate & Delete profile (always retains >= 1)
        let duplicated = try XCTUnwrap(state.duplicateProfile(id: importedProfile.id))
        XCTAssertNil(duplicated.youtubeChannel)
        XCTAssertEqual(state.profiles.count, 4)

        state.deleteProfile(id: duplicated.id)
        XCTAssertEqual(state.profiles.count, 3)
    }

    @MainActor
    func testMultiSelectionAndGapCollapsingLayerReorder() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CamSlammMultiSelectTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = AppState(store: JSONStore(baseDirectory: tempDir), startHardware: false)
        for i in 1...5 {
            state.addShapeOverlay(scope: .scene, fillColorHex: "#112233FF")
            if var layer = state.selectedLayer {
                layer.name = "Layer \(i)"
                state.updateLayer(layer, scope: .scene, persist: false)
            }
        }
        // Display order (zIndex descending): [Layer 5, Layer 4, Layer 3, Layer 2, Layer 1]
        let ordered = state.layersInDisplayOrder(scope: .scene)
        XCTAssertEqual(ordered.map(\.name), ["Layer 5", "Layer 4", "Layer 3", "Layer 2", "Layer 1"])

        // Click away deselects all
        state.clearLayerSelection()
        XCTAssertTrue(state.selectedLayerIDs.isEmpty)

        // Shift + click-drag starting from no selection extends contiguous range
        state.handleLayerClick(id: ordered[1].id, scope: .scene, commandPressed: false, shiftPressed: true)
        state.extendShiftSelection(to: ordered[3].id, startingFrom: ordered[1].id, scope: .scene)
        XCTAssertEqual(state.selectedLayerIDs, Set([ordered[1].id, ordered[2].id, ordered[3].id]))

        // Plain click on already-selected layer keeps it selected
        state.handleLayerClick(id: ordered[2].id, scope: .scene, commandPressed: false, shiftPressed: false)
        XCTAssertTrue(state.selectedLayerIDs.contains(ordered[2].id))

        // Command-click toggles selection on/off
        state.clearLayerSelection()
        state.handleLayerClick(id: ordered[0].id, scope: .scene, commandPressed: true, shiftPressed: false)
        state.handleLayerClick(id: ordered[3].id, scope: .scene, commandPressed: true, shiftPressed: false)
        XCTAssertEqual(state.selectedLayerIDs, Set([ordered[0].id, ordered[3].id]))
        state.handleLayerClick(id: ordered[0].id, scope: .scene, commandPressed: true, shiftPressed: false)
        XCTAssertEqual(state.selectedLayerIDs, Set([ordered[3].id]))

        // Re-select non-contiguous [Layer 5 (idx 0), Layer 2 (idx 3)] with a gap, lock Layer 5,
        // and drag them to dividing line index 2 (between Layer 4 and Layer 3) -> collapses gap!
        state.handleLayerClick(id: ordered[0].id, scope: .scene, commandPressed: true, shiftPressed: false)
        state.toggleLayerLock(id: ordered[0].id, scope: .scene)
        state.moveLayers(ids: state.selectedLayerIDs, toDisplayIndex: 2, scope: .scene)

        let afterCollapse = state.layersInDisplayOrder(scope: .scene)
        XCTAssertEqual(afterCollapse.map(\.name), ["Layer 4", "Layer 5", "Layer 2", "Layer 3", "Layer 1"])

        // Dragging a single unselected layer ("Layer 1", idx 4) to top (idx 0) moves only that layer
        let layer1ID = try XCTUnwrap(afterCollapse.last?.id)
        state.moveLayers(ids: [layer1ID], toDisplayIndex: 0, scope: .scene)
        let afterSingle = state.layersInDisplayOrder(scope: .scene)
        XCTAssertEqual(afterSingle.map(\.name), ["Layer 1", "Layer 4", "Layer 5", "Layer 2", "Layer 3"])
    }

    @MainActor
    func testInspectedProfileEditingUpdatesNonActiveProfile() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CamSlammInspectedProfileTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = AppState(store: JSONStore(baseDirectory: tempDir), startHardware: false)
        let firstID = state.activeProfileID
        let second = state.createProfile(name: "Secondary Channel")
        XCTAssertEqual(state.activeProfileID, second.id)

        // Inspect the first (non-active) profile and update its name & YouTube channel
        state.inspectedProfileID = firstID
        XCTAssertEqual(state.inspectedProfile.id, firstID)

        var edited = state.inspectedProfile
        edited.name = "Main Studio Renamed"
        edited.youtubeChannel = YouTubeChannelConfig(channelID: "UC_MAIN_123", channelTitle: "Main YT")
        state.updateProfile(edited)

        XCTAssertEqual(state.inspectedProfile.name, "Main Studio Renamed")
        XCTAssertEqual(state.inspectedProfile.youtubeChannel?.channelTitle, "Main YT")
        // Active profile remains unchanged
        XCTAssertEqual(state.activeProfile.name, "Secondary Channel")
    }

    @MainActor
    func testSelectAllAndPasteLayerWithSearchFocused() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CamSlammPasteAndSelectAllTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = AppState(store: JSONStore(baseDirectory: tempDir), startHardware: false)
        state.addShapeOverlay(scope: .scene, fillColorHex: "#FF0000FF")
        state.addShapeOverlay(scope: .scene, fillColorHex: "#00FF00FF")
        let initialCount = state.layersInDisplayOrder(scope: .scene).count
        XCTAssertEqual(initialCount, 2)

        // Select All selects every layer in the active scope
        state.clearLayerSelection()
        XCTAssertTrue(state.selectedLayerIDs.isEmpty)
        state.selectAllLayers(scope: .scene)
        XCTAssertEqual(state.selectedLayerIDs.count, 2)

        // Copy the 2 selected layers, simulate Search Layers focus, and paste them (2 + 2 = 4)
        state.copySelectedOverlay()
        XCTAssertTrue(state.hasCopiedOverlay)
        state.isSearchLayersFocused = true
        XCTAssertTrue(state.isSearchLayersFocused && state.hasCopiedOverlay)
        state.pasteAsOverlay()
        XCTAssertEqual(state.layersInDisplayOrder(scope: .scene).count, 4)

        // Cut removes the selected layer and keeps it on the clipboard
        state.cutSelectedOverlay()
        XCTAssertEqual(state.layersInDisplayOrder(scope: .scene).count, 2)
        XCTAssertTrue(state.hasCopiedOverlay)
    }

    func testLayerResizeMathCornersEdgesAndModifiers() {
        let canvas = CGSize(width: 1600, height: 900)
        // 320 x 180 px box centered at (800, 450) -> 16:9 pixel aspect ratio (1.777...)
        let start = CGRect(x: 0.4, y: 0.4, width: 0.2, height: 0.2)

        // 1. Top-left corner drag inward keeps bottom-right corner anchored
        let tl = LayerResizeMath.resizedFrame(
            startFrame: start,
            translation: CGSize(width: 80, height: 45),
            canvasSize: canvas,
            anchor: .topLeft,
            lockAspectRatio: false,
            fromCenter: false
        )
        XCTAssertEqual(tl.maxX, start.maxX, accuracy: 0.001)
        XCTAssertEqual(tl.maxY, start.maxY, accuracy: 0.001)
        XCTAssertEqual(tl.width, 0.15, accuracy: 0.001)
        XCTAssertEqual(tl.height, 0.15, accuracy: 0.001)

        // 2. Right edge drag with Shift locks aspect ratio
        let rightShift = LayerResizeMath.resizedFrame(
            startFrame: start,
            translation: CGSize(width: 160, height: 0), // +0.1 normalized width (1.5x)
            canvasSize: canvas,
            anchor: .right,
            lockAspectRatio: true,
            fromCenter: false
        )
        XCTAssertEqual(rightShift.minX, start.minX, accuracy: 0.001)
        XCTAssertEqual(rightShift.width, 0.3, accuracy: 0.001)
        XCTAssertEqual(rightShift.height, 0.3, accuracy: 0.001)

        // 3. Bottom-right corner with Option scales symmetrically from center
        let brOption = LayerResizeMath.resizedFrame(
            startFrame: start,
            translation: CGSize(width: 80, height: 45),
            canvasSize: canvas,
            anchor: .bottomRight,
            lockAspectRatio: false,
            fromCenter: true
        )
        XCTAssertEqual(brOption.midX, start.midX, accuracy: 0.001)
        XCTAssertEqual(brOption.midY, start.midY, accuracy: 0.001)
        XCTAssertEqual(brOption.width, 0.3, accuracy: 0.001)
        XCTAssertEqual(brOption.height, 0.3, accuracy: 0.001)

        // 4. Top-right corner with Shift + Option locks aspect and preserves center
        let trBoth = LayerResizeMath.resizedFrame(
            startFrame: start,
            translation: CGSize(width: 80, height: -10),
            canvasSize: canvas,
            anchor: .topRight,
            lockAspectRatio: true,
            fromCenter: true
        )
        XCTAssertEqual(trBoth.midX, start.midX, accuracy: 0.001)
        XCTAssertEqual(trBoth.midY, start.midY, accuracy: 0.001)
        let resultingAspect = (trBoth.width * canvas.width) / (trBoth.height * canvas.height)
        let originalAspect = (start.width * canvas.width) / (start.height * canvas.height)
        XCTAssertEqual(resultingAspect, originalAspect, accuracy: 0.01)
    }

    @MainActor
    func testLayerZOrderHelpers() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CamSlammZOrderTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = AppState(store: JSONStore(baseDirectory: tempDir), startHardware: false)
        for name in ["A", "B", "C"] {
            state.addShapeOverlay(scope: .scene)
            if var layer = state.selectedLayer {
                layer.name = name
                state.updateLayer(layer, scope: .scene, persist: false)
            }
        }
        // Display order (top/front first): [C, B, A]
        let initial = state.layersInDisplayOrder(scope: .scene)
        XCTAssertEqual(initial.map(\.name), ["C", "B", "A"])
        let idA = initial[2].id
        let idC = initial[0].id

        state.sendLayerToFront(id: idA, scope: .scene)
        XCTAssertEqual(state.layersInDisplayOrder(scope: .scene).map(\.name), ["A", "C", "B"])

        state.moveLayerDown(id: idA, scope: .scene)
        XCTAssertEqual(state.layersInDisplayOrder(scope: .scene).map(\.name), ["C", "A", "B"])

        state.moveLayerUp(id: idA, scope: .scene)
        XCTAssertEqual(state.layersInDisplayOrder(scope: .scene).map(\.name), ["A", "C", "B"])

        state.sendLayerToBack(id: idC, scope: .scene)
        XCTAssertEqual(state.layersInDisplayOrder(scope: .scene).map(\.name), ["A", "B", "C"])
    }

    @MainActor
    func testHandleLayerDoubleClickSelectionSemantics() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CamSlammDoubleClickTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = AppState(store: JSONStore(baseDirectory: tempDir), startHardware: false)
        for _ in 1...3 {
            state.addShapeOverlay(scope: .scene)
        }
        let ordered = state.layersInDisplayOrder(scope: .scene)
        let firstID = ordered[0].id
        let secondID = ordered[1].id
        let thirdID = ordered[2].id

        // 1. Double-clicking an unselected layer selects it
        state.clearLayerSelection()
        state.handleLayerDoubleClick(id: secondID, scope: .scene)
        XCTAssertEqual(state.selectedLayerIDs, [secondID])
        XCTAssertEqual(state.selectedLayerID, secondID)

        // 2. Double-clicking an already-selected layer inside a multi-selection leaves selection completely unchanged
        state.setLayerSelection(ids: [firstID, secondID], primaryID: firstID, anchorID: firstID, scope: .scene)
        state.handleLayerClick(id: secondID, scope: .scene, commandPressed: false, shiftPressed: false)
        state.handleLayerDoubleClick(id: secondID, scope: .scene)
        XCTAssertEqual(state.selectedLayerIDs, [firstID, secondID])
        XCTAssertEqual(state.selectedLayerID, firstID)

        // 3. Double-clicking a different unselected layer replaces selection with that layer
        state.handleLayerDoubleClick(id: thirdID, scope: .scene)
        XCTAssertEqual(state.selectedLayerIDs, [thirdID])
        XCTAssertEqual(state.selectedLayerID, thirdID)
    }

    @MainActor
    func testDesktopAndWindowOverlayCreationAndRetargeting() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CamSlammDesktopOverlayTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = AppState(store: JSONStore(baseDirectory: tempDir), startHardware: false)

        // 1. Add a 16:9 display source
        let displaySource = ShareableDesktopSource(
            id: ScreenCaptureManager.displayKey(for: 1),
            kind: .display,
            title: "Desktop 1 — Studio Display",
            subtitle: "2560 × 1440",
            pixelSize: CGSize(width: 2560, height: 1440),
            displayID: 1
        )
        state.addDesktopOverlay(source: displaySource, scope: .scene)
        let added = try XCTUnwrap(state.selectedLayer)
        XCTAssertEqual(added.name, "Desktop 1 — Studio Display")
        XCTAssertEqual(added.sourceType, .screenShare(displayHint: "display:1"))
        // Aspect ratio on 16:9 canvas matches 16:9 display
        let visualAspect = (added.frame.width * 16.0) / (added.frame.height * 9.0)
        XCTAssertEqual(visualAspect, 16.0 / 9.0, accuracy: 0.01)

        // 2. Retarget the same layer to a 4:3 application window without losing position/border
        var styled = added
        styled.borderWidth = 4
        styled.cornerRadius = 12
        state.updateLayer(styled, scope: .scene, persist: false)

        let windowSource = ShareableDesktopSource(
            id: ScreenCaptureManager.windowKey(for: 42),
            kind: .window,
            title: "Safari — YouTube",
            subtitle: "Safari • 1200 × 900",
            appName: "Safari",
            bundleIdentifier: "com.apple.Safari",
            pixelSize: CGSize(width: 1200, height: 900),
            windowID: 42
        )
        state.updateDesktopOverlaySource(layerID: added.id, scope: .scene, source: windowSource)
        let updated = try XCTUnwrap(state.selectedLayer)
        XCTAssertEqual(updated.name, "Safari — YouTube")
        XCTAssertEqual(updated.sourceType, .screenShare(displayHint: "window:42"))
        XCTAssertEqual(updated.borderWidth, 4)
        XCTAssertEqual(updated.cornerRadius, 12)
        XCTAssertTrue(ScreenCaptureManager.isPerLayerSourceKey("display:1"))
        XCTAssertTrue(ScreenCaptureManager.isPerLayerSourceKey("window:42"))
        XCTAssertFalse(ScreenCaptureManager.isPerLayerSourceKey(ScreenCaptureManager.screenFrameKey))
    }

    @MainActor
    func testRenameCrossScopeTransferAndDropClassification() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CamSlammBuild14Tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = AppState(store: JSONStore(baseDirectory: tempDir), startHardware: false)
        state.addShapeOverlay(scope: .scene)
        let layer = try XCTUnwrap(state.selectedLayer)

        // 1. Rename layer (trims whitespace, ignores blank)
        state.renameLayer(id: layer.id, scope: .scene, newName: "  Hero Banner  ")
        XCTAssertEqual(state.selectedLayer?.name, "Hero Banner")
        state.renameLayer(id: layer.id, scope: .scene, newName: "   ")
        XCTAssertEqual(state.selectedLayer?.name, "Hero Banner")

        // 2. Move layer from Current Scene to empty Show In All Scenes
        state.transferLayers(ids: [layer.id], fromScope: .scene, toScope: .global, toDisplayIndex: 0, copy: false)
        XCTAssertTrue(state.layersInDisplayOrder(scope: .scene).isEmpty)
        XCTAssertEqual(state.layersInDisplayOrder(scope: .global).map(\.name), ["Hero Banner"])
        XCTAssertEqual(state.selectedLayerScope, .global)

        // 3. Option-Copy layer from Show In All Scenes back to Current Scene
        state.transferLayers(ids: [layer.id], fromScope: .global, toScope: .scene, toDisplayIndex: 0, copy: true)
        XCTAssertEqual(state.layersInDisplayOrder(scope: .global).count, 1)
        XCTAssertEqual(state.layersInDisplayOrder(scope: .scene).count, 1)
        XCTAssertNotEqual(
            state.layersInDisplayOrder(scope: .global).first?.id,
            state.layersInDisplayOrder(scope: .scene).first?.id
        )

        // 4. Explicit camera deviceID + drop frame
        let dropFrame = CGRect(x: 0.2, y: 0.2, width: 0.26, height: 0.28)
        state.addCameraPiPOverlay(deviceID: "usb-cam-2", scope: .scene, frame: dropFrame)
        let camLayer = try XCTUnwrap(state.selectedLayer)
        XCTAssertEqual(camLayer.sourceType, .camera(deviceID: "usb-cam-2"))
        XCTAssertEqual(camLayer.frame.origin.x, 0.2, accuracy: 0.001)

        // 5. Finder media classification & Camera Switcher drag payload parsing
        XCTAssertEqual(AppState.classifyDroppedMediaURL(URL(fileURLWithPath: "/tmp/logo.png")), .image)
        XCTAssertEqual(AppState.classifyDroppedMediaURL(URL(fileURLWithPath: "/tmp/party.gif")), .image)
        XCTAssertEqual(AppState.classifyDroppedMediaURL(URL(fileURLWithPath: "/tmp/intro.mov")), .video)
        XCTAssertEqual(AppState.classifyDroppedMediaURL(URL(fileURLWithPath: "/tmp/clip.mp4")), .video)
        XCTAssertNil(AppState.classifyDroppedMediaURL(URL(fileURLWithPath: "/tmp/notes.txt")))

        let payload = StudioDropHandler.cameraPayload(for: "cam-abc")
        XCTAssertEqual(StudioDropHandler.parseCameraDeviceID(from: payload), "cam-abc")
        XCTAssertNil(StudioDropHandler.parseCameraDeviceID(from: "plain text"))
    }

    func testSoundTimecodeFormatterAndTrimClamping() {
        XCTAssertEqual(SoundTimecodeFormatter.format(0), "00:00:00.00")
        XCTAssertEqual(SoundTimecodeFormatter.format(5.25), "00:00:05.25")
        XCTAssertEqual(SoundTimecodeFormatter.format(3661.78), "01:01:01.78")
        XCTAssertEqual(SoundTimecodeFormatter.format(59.999), "00:01:00.00")

        XCTAssertEqual(SoundTimecodeFormatter.parse("01:02:03.45") ?? -1, 3723.45, accuracy: 0.001)
        XCTAssertEqual(SoundTimecodeFormatter.parse("02:10.50") ?? -1, 130.50, accuracy: 0.001)
        XCTAssertEqual(SoundTimecodeFormatter.parse("7.25") ?? -1, 7.25, accuracy: 0.001)
        XCTAssertNil(SoundTimecodeFormatter.parse(""))
        XCTAssertNil(SoundTimecodeFormatter.parse("-00:00:05.00"))
        XCTAssertNil(SoundTimecodeFormatter.parse("invalid"))

        let clampedStartEdit = SoundTimecodeFormatter.clampTrimRange(
            start: 9.8,
            end: 5.0,
            duration: 10.0,
            editingStart: true,
            minimumGap: 0.05
        )
        XCTAssertEqual(clampedStartEdit.end, 5.0, accuracy: 0.001)
        XCTAssertEqual(clampedStartEdit.start, 4.95, accuracy: 0.001)

        let clampedStopEdit = SoundTimecodeFormatter.clampTrimRange(
            start: 4.0,
            end: 2.0,
            duration: 10.0,
            editingStart: false,
            minimumGap: 0.05
        )
        XCTAssertEqual(clampedStopEdit.start, 4.0, accuracy: 0.001)
        XCTAssertEqual(clampedStopEdit.end, 4.05, accuracy: 0.001)
    }

    @MainActor
    func testSoundEffectsOneLevelFoldersHotkeysAndPlayPause() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CamSlammSoundEffectsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = AppState(store: JSONStore(baseDirectory: tempDir), startHardware: false)

        // 1. Create 1-level folder and add sounds at top level & inside folder
        let stingers = state.createSoundEffectFolder(name: "Stingers")
        XCTAssertEqual(state.activeProfile.soundEffectFolders.map(\.name), ["Stingers"])

        let sfx1 = SoundEffectItem(
            name: "Airhorn",
            bookmark: Data("airhorn".utf8),
            folderID: nil,
            durationSeconds: 8.0
        )
        let sfx2 = SoundEffectItem(
            name: "Applause",
            bookmark: Data("applause".utf8),
            folderID: stingers.id,
            durationSeconds: 12.0
        )
        state.addSoundEffectItem(sfx1)
        state.addSoundEffectItem(sfx2)
        XCTAssertEqual(state.activeProfile.soundEffects.count, 2)
        XCTAssertNil(state.activeProfile.soundEffects[0].folderID)
        XCTAssertEqual(state.activeProfile.soundEffects[1].folderID, stingers.id)

        // Invalid folderID falls back to top-level (strictly 1-level structure)
        state.moveSoundEffect(id: sfx1.id, toFolderID: UUID())
        XCTAssertNil(state.activeProfile.soundEffects[0].folderID)

        // Move top-level sound into Stingers, then delete folder keeping sounds at top level
        state.moveSoundEffect(id: sfx1.id, toFolderID: stingers.id)
        XCTAssertEqual(state.activeProfile.soundEffects[0].folderID, stingers.id)
        state.deleteSoundEffectFolder(id: stingers.id, deleteContainedSounds: false)
        XCTAssertTrue(state.activeProfile.soundEffectFolders.isEmpty)
        XCTAssertTrue(state.activeProfile.soundEffects.allSatisfy { $0.folderID == nil })

        // 2. Options update: Trim, Volume (0-100%), Mute, and Hotkey assignment + deduplication
        let hotkey = try XCTUnwrap(KeyboardShortcutMonitor.makeSoundHotkey(
            keyCode: 18, // "1"
            modifierFlags: [.option],
            charactersIgnoringModifiers: "1"
        ))
        XCTAssertEqual(hotkey.displayString, "⌥1")

        var edited = state.activeProfile.soundEffects[0]
        edited.trimStartSeconds = 1.25
        edited.trimEndSeconds = 4.75
        edited.volume = 0.65
        edited.isMuted = true
        edited.hotkey = hotkey
        state.updateSoundEffect(edited)

        let updated1 = state.activeProfile.soundEffects[0]
        XCTAssertEqual(updated1.trimStartSeconds, 1.25, accuracy: 0.001)
        XCTAssertEqual(updated1.trimEndSeconds, 4.75, accuracy: 0.001)
        XCTAssertEqual(updated1.volume, 0.65, accuracy: 0.001)
        XCTAssertTrue(updated1.isMuted)
        XCTAssertEqual(updated1.hotkey, hotkey)

        // Assigning the same hotkey to sfx2 clears it from sfx1
        state.setSoundEffectHotkey(id: sfx2.id, hotkey: hotkey)
        XCTAssertNil(state.activeProfile.soundEffects[0].hotkey)
        XCTAssertEqual(state.activeProfile.soundEffects[1].hotkey, hotkey)

        // 3. Global hotkey dispatch toggles Play -> Pause and ignores key-repeats
        XCTAssertEqual(state.soundEffectsEngine.snapshot(for: state.activeProfile.soundEffects[1]).status, .stopped)
        XCTAssertTrue(state.handleSoundEffectHotkey(keyCode: 18, modifierMask: SoundEffectHotkey.optionBit, isRepeat: false))
        XCTAssertEqual(state.soundEffectsEngine.snapshot(for: state.activeProfile.soundEffects[1]).status, .playing)

        // Key-repeat is consumed without toggling off
        XCTAssertTrue(state.handleSoundEffectHotkey(keyCode: 18, modifierMask: SoundEffectHotkey.optionBit, isRepeat: true))
        XCTAssertEqual(state.soundEffectsEngine.snapshot(for: state.activeProfile.soundEffects[1]).status, .playing)

        // Next non-repeat press pauses playback
        XCTAssertTrue(state.handleSoundEffectHotkey(keyCode: 18, modifierMask: SoundEffectHotkey.optionBit, isRepeat: false))
        XCTAssertEqual(state.soundEffectsEngine.snapshot(for: state.activeProfile.soundEffects[1]).status, .paused)

        // 4. Profile clone remaps 1-level folder UUIDs cleanly
        let folder2 = state.createSoundEffectFolder(name: "Intro FX")
        state.moveSoundEffect(id: sfx1.id, toFolderID: folder2.id)
        let cloned = StudioDocumentExporter.cloneWithFreshIDs(state.activeProfile)
        let clonedFolderID = try XCTUnwrap(cloned.soundEffectFolders.first?.id)
        XCTAssertNotEqual(clonedFolderID, folder2.id)
        XCTAssertEqual(cloned.soundEffects.first?.folderID, clonedFolderID)

        // 5. Internal drag payload round-trip
        let sfxPayload = SoundEffectsDropHelper.internalPayload(for: sfx1.id)
        XCTAssertEqual(SoundEffectsDropHelper.parseInternalSoundID(from: sfxPayload), sfx1.id)
    }

    // MARK: - Preferences Tabs, 7-Day Trial, Cancelled Subscription & Gating

    @MainActor
    func testPreferencesTabsSubscriptionTrialAndProGating() throws {
        // 1. Preferences tab order, titles, icons, and >= 600px expansion guarantee
        XCTAssertEqual(
            PreferencesTab.allCases.map(\.title),
            ["Profiles", "Recording", "YouTube", "AI & Thumbnails", "Subscription"]
        )
        XCTAssertTrue(PreferencesTab.allCases.allSatisfy { !$0.systemImage.isEmpty })
        XCTAssertLessThanOrEqual(PreferencesWindowView.collapsedTabThresholdWidth, 600)

        // 2. Legal links
        XCTAssertEqual(
            SubscriptionManager.privacyPolicyURL.absoluteString,
            "https://realityexpander.github.io/CamSlamm-For-MacOS/CamSlamm-Privacy-Policy.html"
        )
        XCTAssertEqual(
            SubscriptionManager.termsOfUseURL.absoluteString,
            "https://realityexpander.github.io/CamSlamm-For-MacOS/CamSlamm-Terms-of-Service.html"
        )

        // 3. Deterministic 7-day local free trial progression
        var utcCalendar = Calendar(identifier: .gregorian)
        utcCalendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let startDate = try XCTUnwrap(utcCalendar.date(from: DateComponents(year: 2026, month: 12, day: 28, hour: 12, minute: 0)))
        let clock = OSAllocatedUnfairLock(initialState: startDate)
        let trialStorage = InMemoryTrialDateStorage()

        let subManager = SubscriptionManager(
            startListening: false,
            trialStorage: trialStorage,
            nowProvider: { clock.withLock { $0 } }
        )
        XCTAssertEqual(trialStorage.storedDate, startDate)
        XCTAssertTrue(subManager.isLocalTrialActive)
        XCTAssertTrue(subManager.canRecordAndUpload)
        XCTAssertEqual(subManager.localTrialDaysRemaining, 7)

        let expectedExpString = SubscriptionManager.formatExpirationDate(subManager.localTrialExpirationDate)
        XCTAssertEqual(
            subManager.menuStatusItemTitle,
            "7 days left on free trial, Expires \(expectedExpString)"
        )
        XCTAssertEqual(subManager.menuActionItemTitle, "Purchase Subscription...")

        // Advance to 6 days + 20 hours (4 hours remaining -> 1 day left)
        clock.withLock { $0 = startDate.addingTimeInterval(6 * 86_400 + 20 * 3_600) }
        subManager.touchEvaluationDate()
        XCTAssertTrue(subManager.canRecordAndUpload)
        XCTAssertEqual(subManager.localTrialDaysRemaining, 1)
        XCTAssertEqual(
            subManager.menuStatusItemTitle,
            "1 day left on free trial, Expires \(expectedExpString)"
        )

        // Advance past 7 days -> local trial expired
        clock.withLock { $0 = startDate.addingTimeInterval(7 * 86_400 + 60) }
        subManager.touchEvaluationDate()
        XCTAssertFalse(subManager.isLocalTrialActive)
        XCTAssertFalse(subManager.canRecordAndUpload)
        XCTAssertEqual(subManager.localTrialDaysRemaining, 0)
        XCTAssertEqual(
            subManager.menuStatusItemTitle,
            "0 days left on free trial, Expires \(expectedExpString)"
        )
        XCTAssertEqual(subManager.menuActionItemTitle, "Purchase Subscription...")

        // 4. Pro feature gating when expired triggers alert & opens Preferences -> Subscription
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CamSlammSubscriptionTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = AppState(
            store: JSONStore(baseDirectory: tempDir),
            startHardware: false,
            subscriptionManager: subManager
        )
        var openedWindows: [String] = []
        state.openWindowHandler = { id in
            openedWindows.append(id)
        }

        XCTAssertEqual(AppState.subscriptionRequiredMessage, "Subscription is required for continued use of CamSlamm.")
        state.startRecording()
        XCTAssertEqual(state.recordingSnapshot.state, .idle)
        XCTAssertTrue(state.showSubscriptionRequiredAlert)
        XCTAssertEqual(state.selectedPreferencesTab, .subscription)

        state.acknowledgeSubscriptionRequiredAlert()
        XCTAssertFalse(state.showSubscriptionRequiredAlert)
        XCTAssertEqual(state.selectedPreferencesTab, .subscription)
        XCTAssertEqual(openedWindows, [CamSlammWindowID.preferences])

        // Still photo capture also gates when expired
        state.selectedPreferencesTab = .profiles
        state.saveStillPhotoFrame()
        XCTAssertTrue(state.showSubscriptionRequiredAlert)
        XCTAssertEqual(state.selectedPreferencesTab, .subscription)
        state.acknowledgeSubscriptionRequiredAlert()

        // 5. Cancelled StoreKit subscription with 12 days remaining
        let now = clock.withLock { $0 }
        let futureSubEnd = now.addingTimeInterval(12 * 86_400 - 300)
        subManager.applySimulatedStoreKitState(
            isSubscribed: true,
            willAutoRenew: false,
            isIntroTrial: false,
            expirationDate: futureSubEnd
        )
        XCTAssertTrue(subManager.isCancelledWithRemainingTime)
        XCTAssertEqual(subManager.subscriptionDaysRemaining, 12)
        XCTAssertTrue(subManager.canRecordAndUpload)
        XCTAssertEqual(subManager.menuStatusItemTitle, "12 days remaining on subscription")
        XCTAssertEqual(subManager.menuActionItemTitle, "Renew Subscription...")
        XCTAssertTrue(state.requireProAccess())

        // 6. Renewed / active auto-renewing paid subscription
        subManager.applySimulatedStoreKitState(
            isSubscribed: true,
            willAutoRenew: true,
            isIntroTrial: false,
            expirationDate: futureSubEnd
        )
        XCTAssertFalse(subManager.isCancelledWithRemainingTime)
        XCTAssertTrue(subManager.canRecordAndUpload)
        XCTAssertNil(subManager.menuStatusItemTitle)
        XCTAssertEqual(subManager.menuActionItemTitle, "Manage Subscription...")
    }

    @MainActor
    func testPreviewModeStagingCancelPublishAndLiveUndo() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CamSlammPreviewModeTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = AppState(store: JSONStore(baseDirectory: tempDir), startHardware: false)

        // 1. Not in Preview Mode: edits apply live and Undo reverts them
        state.addTextOverlay(scope: .scene)
        XCTAssertEqual(state.presentation.liveScene.layers.count, 1)
        XCTAssertTrue(state.canUndo)

        state.undo()
        XCTAssertEqual(state.presentation.liveScene.layers.count, 0)

        // Add one baseline global layer and one baseline scene layer
        state.addTextOverlay(scope: .scene)
        state.addTextOverlay(scope: .global)
        let baselineGlobalID = try XCTUnwrap(state.activeProfile.globalLayers.first?.id)
        XCTAssertEqual(state.presentation.liveScene.layers.count, 1)
        XCTAssertEqual(state.activeProfile.globalLayers.count, 1)

        // 2. Enter Preview Mode -> stage scene + global edits -> liveScene stays untouched
        state.enterPreviewMode()
        XCTAssertTrue(state.presentation.isPreviewMode)

        state.addTextOverlay(scope: .scene)
        state.addTextOverlay(scope: .global)
        XCTAssertEqual(state.editableScene.layers.count, 2)
        XCTAssertEqual(state.presentation.liveScene.layers.count, 1)
        XCTAssertEqual(state.activeProfile.globalLayers.count, 2)

        // 3. Cancel Edits (Esc) reverts BOTH scene and global edits
        state.cancelPreviewMode()
        XCTAssertFalse(state.presentation.isPreviewMode)
        XCTAssertEqual(state.presentation.liveScene.layers.count, 1)
        XCTAssertEqual(state.editableScene.layers.count, 1)
        XCTAssertEqual(state.activeProfile.globalLayers.count, 1)
        XCTAssertEqual(state.activeProfile.globalLayers.first?.id, baselineGlobalID)

        // 4. Enter Preview Mode again -> stage edits -> Publish (⌘⏎) commits live and is undoable
        state.enterPreviewMode()
        state.addTextOverlay(scope: .scene)
        state.addTextOverlay(scope: .global)
        state.publishPreviewMode()

        XCTAssertFalse(state.presentation.isPreviewMode)
        XCTAssertEqual(state.presentation.liveScene.layers.count, 2)
        XCTAssertEqual(state.activeProfile.globalLayers.count, 2)

        // Undo reverts the entire published batch cleanly
        state.undo()
        XCTAssertEqual(state.presentation.liveScene.layers.count, 1)
        XCTAssertEqual(state.activeProfile.globalLayers.count, 1)

        // 5. Command-Escape (⌘-esc -> .cancelPreviewMode) cancels Preview Mode and reverts staged edits
        state.enterPreviewMode()
        state.addTextOverlay(scope: .scene)
        XCTAssertEqual(state.editableScene.layers.count, 2)
        if let action = KeyboardShortcutMonitor.resolveAction(
            charactersIgnoringModifiers: "\u{1B}",
            keyCode: 53,
            modifierFlags: .command
        ) {
            state.handleCanvasHotkey(action)
        }
        XCTAssertFalse(state.presentation.isPreviewMode)
        XCTAssertEqual(state.editableScene.layers.count, 1)
    }

    // MARK: - Build 29: Non-Destructive Layer Crop Insets, Crop Math & Crop Mode Lifecycle

    @MainActor
    func testBuild29LayerCropInsetsMathAndCropModeLifecycle() throws {
        // 1. LayerCropInsets clamping & visible canvas frame
        let overClamped = LayerCropInsets(top: 0.7, left: 0.6, right: 0.6, bottom: 0.5).clamped()
        XCTAssertLessThanOrEqual(overClamped.left + overClamped.right, LayerCropInsets.maxSingleInset + 0.0001)
        XCTAssertLessThanOrEqual(overClamped.top + overClamped.bottom, LayerCropInsets.maxSingleInset + 0.0001)

        let baseFrame = CGRect(x: 0.2, y: 0.2, width: 0.5, height: 0.4)
        let insets = LayerCropInsets(top: 0.25, left: 0.1, right: 0.2, bottom: 0.25)
        let visible = insets.visibleCanvasFrame(for: baseFrame)
        XCTAssertEqual(visible.minX, 0.25, accuracy: 0.0001)
        XCTAssertEqual(visible.minY, 0.30, accuracy: 0.0001)
        XCTAssertEqual(visible.width, 0.35, accuracy: 0.0001)
        XCTAssertEqual(visible.height, 0.20, accuracy: 0.0001)

        // 2. LayerCropMath edge & corner drag calculations
        let canvasSize = CGSize(width: 1000, height: 1000)
        // Layer is 500x400 px on canvas; dragging topLeft inward by (+50, +40) => left=0.1, top=0.1
        let cornerCropped = LayerCropMath.croppedInsets(
            startCrop: .zero,
            startFrame: baseFrame,
            translation: CGSize(width: 50, height: 40),
            canvasSize: canvasSize,
            anchor: .topLeft
        )
        XCTAssertEqual(cornerCropped.left, 0.1, accuracy: 0.0001)
        XCTAssertEqual(cornerCropped.top, 0.1, accuracy: 0.0001)
        XCTAssertEqual(cornerCropped.right, 0.0, accuracy: 0.0001)
        XCTAssertEqual(cornerCropped.bottom, 0.0, accuracy: 0.0001)

        // Dragging bottomRight inward by (-100, -80) => right=0.2, bottom=0.2
        let brCropped = LayerCropMath.croppedInsets(
            startCrop: cornerCropped,
            startFrame: baseFrame,
            translation: CGSize(width: -100, height: -80),
            canvasSize: canvasSize,
            anchor: .bottomRight
        )
        XCTAssertEqual(brCropped.left, 0.1, accuracy: 0.0001)
        XCTAssertEqual(brCropped.top, 0.1, accuracy: 0.0001)
        XCTAssertEqual(brCropped.right, 0.2, accuracy: 0.0001)
        XCTAssertEqual(brCropped.bottom, 0.2, accuracy: 0.0001)

        // Dragging right edge outward past 0 clamps cleanly to 0
        let uncappedRight = LayerCropMath.croppedInsets(
            startCrop: brCropped,
            startFrame: baseFrame,
            translation: CGSize(width: 500, height: 0),
            canvasSize: canvasSize,
            anchor: .right
        )
        XCTAssertEqual(uncappedRight.right, 0.0, accuracy: 0.0001)

        // 3. AppState Crop Mode: Edit Crop -> mutate -> Revert Crop restores pre-edit crop; deselect commits & exits
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CamSlammCropModeTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = AppState(store: JSONStore(baseDirectory: tempDir), startHardware: false)
        state.addTextOverlay(scope: .scene)
        let layerID = try XCTUnwrap(state.editableScene.layers.first?.id)

        // Enter crop mode, apply crop, then Revert Crop -> returns to .zero
        state.beginCropMode(for: layerID, scope: .scene)
        XCTAssertTrue(state.isLayerInCropMode(layerID, scope: .scene))

        var edited = try XCTUnwrap(state.editableScene.layers.first)
        edited.cropInsets = LayerCropInsets(top: 0.15, left: 0.2, right: 0.1, bottom: 0.05)
        state.updateLayer(edited, scope: .scene, persist: false)
        XCTAssertEqual(state.editableScene.layers.first?.cropInsets.left, 0.2)

        state.revertCropMode()
        XCTAssertFalse(state.isInCropMode)
        XCTAssertEqual(state.editableScene.layers.first?.cropInsets, .zero)

        // Enter crop mode again, apply crop, then deselect -> keeps crop and exits crop mode
        state.beginCropMode(for: layerID, scope: .scene)
        var editedAgain = try XCTUnwrap(state.editableScene.layers.first)
        let keptCrop = LayerCropInsets(top: 0.1, left: 0.15, right: 0.1, bottom: 0.15)
        editedAgain.cropInsets = keptCrop
        state.updateLayer(editedAgain, scope: .scene, persist: false)

        state.clearLayerSelection()
        XCTAssertFalse(state.isInCropMode)
        XCTAssertEqual(state.editableScene.layers.first?.cropInsets, keptCrop)
    }

    // MARK: - Build 30: Inspect Panel & Dialog Size/Crop Pixel Conversions & Aspect Lock

    func testBuild30LayerGeometryMathSizeCropAndAspectLock() {
        let canvas = CGSize(width: 1920, height: 1080)

        // 1. Size pixels round-trip & edge updates
        let initialFrame = LayerGeometryMath.frame(fromSizeX: 192, y: 108, width: 960, height: 540, canvasSize: canvas)
        let box = LayerGeometryMath.sizePixels(for: initialFrame, canvasSize: canvas)
        XCTAssertEqual(box, LayerPixelBox(top: 108, left: 192, right: 1152, bottom: 648, width: 960, height: 540))

        // Updating right edge updates width while keeping left anchored
        let widenedFrame = LayerGeometryMath.updatingSize(frame: initialFrame, canvasSize: canvas, right: 1392)
        let widenedBox = LayerGeometryMath.sizePixels(for: widenedFrame, canvasSize: canvas)
        XCTAssertEqual(widenedBox.left, 192)
        XCTAssertEqual(widenedBox.width, 1200)
        XCTAssertEqual(widenedBox.right, 1392)

        // Updating width with Lock Aspect Ratio scales height proportionally (16:9)
        let aspectLockedFrame = LayerGeometryMath.updatingSize(
            frame: initialFrame,
            canvasSize: canvas,
            width: 640,
            lockAspectRatio: true,
            aspectRatio: 16.0 / 9.0
        )
        let lockedBox = LayerGeometryMath.sizePixels(for: aspectLockedFrame, canvasSize: canvas)
        XCTAssertEqual(lockedBox.width, 640)
        XCTAssertEqual(lockedBox.height, 360)

        // 2. Crop pixels conversion & synced width/height updates
        // Layer is 960x540 px; crop left=96, top=54, right=96, bottom=54 => visible 768x432
        let cropped1 = LayerGeometryMath.updatingCrop(
            crop: .zero,
            frame: initialFrame,
            canvasSize: canvas,
            top: 54,
            left: 96,
            right: 96,
            bottom: 54
        )
        let cropBox1 = LayerGeometryMath.cropPixels(for: cropped1, frame: initialFrame, canvasSize: canvas)
        XCTAssertEqual(cropBox1, LayerPixelBox(top: 54, left: 96, right: 96, bottom: 54, width: 768, height: 432))

        // Setting visible Width = 500 keeps left=96 and adjusts right = 960 - 96 - 500 = 364
        let cropped2 = LayerGeometryMath.updatingCrop(
            crop: cropped1,
            frame: initialFrame,
            canvasSize: canvas,
            width: 500
        )
        let cropBox2 = LayerGeometryMath.cropPixels(for: cropped2, frame: initialFrame, canvasSize: canvas)
        XCTAssertEqual(cropBox2.left, 96)
        XCTAssertEqual(cropBox2.width, 500)
        XCTAssertEqual(cropBox2.right, 364)

        // Clamping prevents invisible 0-px crop
        let extremeCrop = LayerGeometryMath.updatingCrop(
            crop: .zero,
            frame: initialFrame,
            canvasSize: canvas,
            top: 5000,
            left: 5000
        )
        let extremeBox = LayerGeometryMath.cropPixels(for: extremeCrop, frame: initialFrame, canvasSize: canvas)
        XCTAssertGreaterThan(extremeBox.width, 0)
        XCTAssertGreaterThan(extremeBox.height, 0)
    }

    // MARK: - Build 32: Scene Folders, Drag/Drop Move & Option-Copy, Default & Custom Scene Hotkeys

    @MainActor
    func testBuild32SceneFoldersOptionCopyAndSceneHotkeys() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CamSlammBuild32Tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = AppState(store: JSONStore(baseDirectory: tempDir), startHardware: false)

        // 1. Default Scene 1 gets ⌘⌥1, subsequent scenes increment 2..9, 0 and stop at 0
        XCTAssertEqual(state.activeProfile.scenes.first?.hotkey?.displayString, "⌘⌥1")
        for _ in 0..<10 {
            state.createEmptyScene()
        }
        let assignedDisplays = state.activeProfile.scenes.map { $0.hotkey?.displayString }
        XCTAssertEqual(
            assignedDisplays,
            ["⌘⌥1", "⌘⌥2", "⌘⌥3", "⌘⌥4", "⌘⌥5", "⌘⌥6", "⌘⌥7", "⌘⌥8", "⌘⌥9", "⌘⌥0", nil]
        )

        // 2. Folder CRUD, drag/drop move into & out of folder, reorder, and Option-drag copy
        let folder = state.createSceneFolder(name: "Intros")
        XCTAssertEqual(state.activeProfile.sceneFolders.map(\.name), ["Intros"])

        let scene1 = state.activeProfile.scenes[0]
        let scene2 = state.activeProfile.scenes[1]
        state.moveScene(id: scene2.id, toFolderID: folder.id)
        XCTAssertEqual(state.activeProfile.scenes.first(where: { $0.id == scene2.id })?.folderID, folder.id)

        // Reorder scene1 before scene2 inside folder
        state.moveScene(id: scene1.id, toFolderID: folder.id, beforeSceneID: scene2.id)
        let folderScenes = state.activeProfile.scenes.filter { $0.folderID == folder.id }
        XCTAssertEqual(folderScenes.map(\.id), [scene1.id, scene2.id])

        // Option-drag copy into top-level
        let copied = try XCTUnwrap(state.copyScene(id: scene1.id, toFolderID: nil, beforeSceneID: nil))
        XCTAssertNotEqual(copied.id, scene1.id)
        XCTAssertNil(copied.folderID)
        XCTAssertEqual(copied.name, "\(scene1.name) Copy")

        // Delete folder ungroups its scenes back to top-level
        state.deleteSceneFolder(id: folder.id)
        XCTAssertTrue(state.activeProfile.sceneFolders.isEmpty)
        XCTAssertNil(state.activeProfile.scenes.first(where: { $0.id == scene1.id })?.folderID)
        XCTAssertNil(state.activeProfile.scenes.first(where: { $0.id == scene2.id })?.folderID)

        // 3. Hotkey conflict detection: built-in cannot be overridden; user-assigned can be overridden
        let builtInCmdW = SoundEffectHotkey(
            keyCode: 13,
            modifierMask: SoundEffectHotkey.commandBit,
            keyLabel: "W"
        )
        let builtInConflict = state.setSceneHotkey(id: scene2.id, hotkey: builtInCmdW, overrideConflict: true)
        XCTAssertEqual(builtInConflict, .builtIn(description: "Close Window"))
        XCTAssertEqual(state.activeProfile.scenes.first(where: { $0.id == scene2.id })?.hotkey?.displayString, "⌘⌥2")

        // Conflict with another scene (scene1 holds ⌘⌥1)
        let cmdOpt1 = try XCTUnwrap(SoundEffectHotkey.defaultSceneNumberHotkeys.first)
        let sceneConflict = state.setSceneHotkey(id: scene2.id, hotkey: cmdOpt1, overrideConflict: false)
        XCTAssertEqual(sceneConflict, .scene(id: scene1.id, name: scene1.name))

        // Override removes hotkey from scene1 and assigns it to scene2
        let overrideResult = state.setSceneHotkey(id: scene2.id, hotkey: cmdOpt1, overrideConflict: true)
        XCTAssertNil(overrideResult)
        XCTAssertNil(state.activeProfile.scenes.first(where: { $0.id == scene1.id })?.hotkey)
        XCTAssertEqual(state.activeProfile.scenes.first(where: { $0.id == scene2.id })?.hotkey, cmdOpt1)

        // 4. Unified custom hotkey activation switches to scene2
        state.selectScene(scene1)
        XCTAssertEqual(state.editableScene.id, scene1.id)
        let handled = state.handleCustomHotkey(
            keyCode: cmdOpt1.keyCode,
            modifierMask: cmdOpt1.modifierMask,
            isRepeat: false
        )
        XCTAssertTrue(handled)
        XCTAssertEqual(state.editableScene.id, scene2.id)
    }

    // MARK: - Build 33: Per-Scene In/Out Transitions, SS.s Duration Stepper & Compositor Rendering

    @MainActor
    func testBuild33PerSceneInOutTransitionsMathAndCompositor() throws {
        // 1. Duration formatting, parsing, clamping (0.0...60.0), and arrow stepping (±0.1 / Shift ±1.0)
        XCTAssertEqual(SceneTransitionConfig.formatDuration(0.0), "0.0")
        XCTAssertEqual(SceneTransitionConfig.formatDuration(10.5), "10.5")
        XCTAssertEqual(SceneTransitionConfig.formatDuration(60.0), "60.0")
        XCTAssertEqual(SceneTransitionConfig.formatDuration(75.0), "60.0")
        XCTAssertEqual(SceneTransitionConfig.formatDuration(-3.2), "0.0")

        XCTAssertEqual(SceneTransitionConfig.parseDuration("10.5"), 10.5)
        XCTAssertEqual(SceneTransitionConfig.parseDuration("2.5s"), 2.5)
        XCTAssertEqual(SceneTransitionConfig.parseDuration("99.9"), 60.0)
        XCTAssertEqual(SceneTransitionConfig.parseDuration("-1.0"), 0.0)
        XCTAssertNil(SceneTransitionConfig.parseDuration("abc"))

        XCTAssertEqual(SceneTransitionConfig.stepDuration(1.0, up: true, shiftHeld: false), 1.1, accuracy: 0.0001)
        XCTAssertEqual(SceneTransitionConfig.stepDuration(1.0, up: false, shiftHeld: false), 0.9, accuracy: 0.0001)
        XCTAssertEqual(SceneTransitionConfig.stepDuration(1.0, up: true, shiftHeld: true), 2.0, accuracy: 0.0001)
        XCTAssertEqual(SceneTransitionConfig.stepDuration(0.5, up: false, shiftHeld: true), 0.0, accuracy: 0.0001)
        XCTAssertEqual(SceneTransitionConfig.stepDuration(59.6, up: true, shiftHeld: true), 60.0, accuracy: 0.0001)

        // 2. SceneTransitionTransform math for Slide Left/Right/Up/Down and Fade in Core Image (+Y up) & SwiftUI (+Y down)
        let size = CGSize(width: 1920, height: 1080)
        let slideLeftInStart = SceneTransitionTransform.evaluate(kind: .slideLeft, phase: .in, progress: 0.0, size: size, yAxisPointsUp: true)
        XCTAssertEqual(slideLeftInStart.offsetX, 1920, accuracy: 0.01)
        let slideLeftOutEnd = SceneTransitionTransform.evaluate(kind: .slideLeft, phase: .out, progress: 1.0, size: size, yAxisPointsUp: true)
        XCTAssertEqual(slideLeftOutEnd.offsetX, -1920, accuracy: 0.01)

        let slideRightInStart = SceneTransitionTransform.evaluate(kind: .slideRight, phase: .in, progress: 0.0, size: size, yAxisPointsUp: true)
        XCTAssertEqual(slideRightInStart.offsetX, -1920, accuracy: 0.01)
        let slideRightOutEnd = SceneTransitionTransform.evaluate(kind: .slideRight, phase: .out, progress: 1.0, size: size, yAxisPointsUp: true)
        XCTAssertEqual(slideRightOutEnd.offsetX, 1920, accuracy: 0.01)

        let slideUpInCI = SceneTransitionTransform.evaluate(kind: .slideUp, phase: .in, progress: 0.0, size: size, yAxisPointsUp: true)
        XCTAssertEqual(slideUpInCI.offsetY, -1080, accuracy: 0.01)
        let slideUpInSwiftUI = SceneTransitionTransform.evaluate(kind: .slideUp, phase: .in, progress: 0.0, size: size, yAxisPointsUp: false)
        XCTAssertEqual(slideUpInSwiftUI.offsetY, 1080, accuracy: 0.01)

        let slideDownOutCI = SceneTransitionTransform.evaluate(kind: .slideDown, phase: .out, progress: 1.0, size: size, yAxisPointsUp: true)
        XCTAssertEqual(slideDownOutCI.offsetY, -1080, accuracy: 0.01)

        let fadeInMid = SceneTransitionTransform.evaluate(kind: .fade, phase: .in, progress: 0.5, size: size, yAxisPointsUp: true)
        XCTAssertEqual(fadeInMid.opacity, 0.5, accuracy: 0.001)
        let fadeOutMid = SceneTransitionTransform.evaluate(kind: .fade, phase: .out, progress: 0.25, size: size, yAxisPointsUp: true)
        XCTAssertEqual(fadeOutMid.opacity, 0.75, accuracy: 0.001)

        // 3. ScenePresentationController & AppState: cut when none, active transition when In/Out set
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CamSlammBuild33Tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = AppState(store: JSONStore(baseDirectory: tempDir), startHardware: false)
        state.createEmptyScene()
        let sceneA = state.activeProfile.scenes[0]
        let sceneB = state.activeProfile.scenes[1]

        // No transitions configured -> switching scenes cuts cleanly
        state.selectScene(sceneA)
        XCTAssertNil(state.presentation.activeCrossDissolve)

        // Configure Out transition on Scene A (0.8s Slide Left) and In transition on Scene B (1.4s Fade In)
        let outCfg = SceneTransitionConfig(kind: .slideLeft, durationSeconds: 0.8)
        let inCfg = SceneTransitionConfig(kind: .fade, durationSeconds: 1.4)
        state.setSceneTransitions(id: sceneA.id, inTransition: .none, outTransition: outCfg)
        state.setSceneTransitions(id: sceneB.id, inTransition: inCfg, outTransition: .none)

        let updatedA = try XCTUnwrap(state.activeProfile.scenes.first(where: { $0.id == sceneA.id }))
        let updatedB = try XCTUnwrap(state.activeProfile.scenes.first(where: { $0.id == sceneB.id }))
        XCTAssertEqual(updatedA.outTransition, outCfg)
        XCTAssertEqual(updatedB.inTransition, inCfg)

        // Switch A -> B triggers combined transition with duration = max(0.8, 1.4) = 1.4s
        state.selectScene(updatedB)
        let active = try XCTUnwrap(state.presentation.activeCrossDissolve)
        XCTAssertEqual(active.outgoingScene.id, updatedA.id)
        XCTAssertEqual(active.outTransition, outCfg)
        XCTAssertEqual(active.inTransition, inCfg)
        XCTAssertEqual(active.duration, 1.4, accuracy: 0.001)

        // 4. SceneCompositor renders In/Out transition mid-frame cleanly
        let compositor = SceneCompositor()
        let transitionState = SceneCrossDissolveState(
            outgoingScene: updatedA,
            startTime: 100.0,
            outTransition: outCfg,
            inTransition: inCfg
        )
        let frame = try compositor.renderFrame(
            scene: updatedB,
            globalLayers: [],
            resolution: .fhd1080p60,
            input: CompositorFrameInput(elapsedTime: 0.5, currentTime: 100.5),
            crossDissolve: transitionState
        )
        XCTAssertEqual(frame.width, 1920)
        XCTAssertEqual(frame.height, 1080)

        // Undo reverts sceneB's transition back to SceneTransitionConfig.none
        state.undo()
        XCTAssertEqual(
            state.activeProfile.scenes.first(where: { $0.id == sceneB.id })?.inTransition,
            SceneTransitionConfig.none
        )
    }

    // MARK: - Build 34: Per-Mic Per-Profile Echo Cancellation (VPIO), Live Hot-Swap & Fallback

    @MainActor
    func testBuild34PerMicEchoCancellationHotSwapFallbackAndPersistence() async throws {
        final class FakeMicHandle: MicrophoneCaptureHandle, @unchecked Sendable {
            let echoCancellationEnabled: Bool
            private let lock = OSAllocatedUnfairLock(initialState: (started: 0, stopped: 0))

            init(echoCancellationEnabled: Bool) {
                self.echoCancellationEnabled = echoCancellationEnabled
            }

            var startCount: Int { lock.withLock { $0.started } }
            var stopCount: Int { lock.withLock { $0.stopped } }

            func start() { lock.withLock { $0.started += 1 } }
            func stop() { lock.withLock { $0.stopped += 1 } }
        }

        // 1. AudioCaptureManager live hot-swap & automatic fallback when VPIO fails
        let mixer = AudioMixerEngine()
        var createdHandles: [(id: String, aec: Bool, handle: FakeMicHandle)] = []
        let failingVPIODeviceID = "mic-virtual-no-vpio"

        let captureManager = AudioCaptureManager(mixer: mixer) { deviceID, aec, _ in
            if deviceID == failingVPIODeviceID && aec {
                throw AudioCaptureError.voiceProcessingUnavailable(deviceID)
            }
            let handle = FakeMicHandle(echoCancellationEnabled: aec)
            createdHandles.append((deviceID, aec, handle))
            return handle
        }

        // Start mic1 with AEC off
        try await captureManager.startMicrophone(deviceID: "mic-usb-1", gain: 1.0, isMuted: false, echoCancellationEnabled: false)
        XCTAssertTrue(captureManager.activeMicrophoneIDs.contains("mic-usb-1"))
        XCTAssertFalse(captureManager.activeEchoCancellationDeviceIDs.contains("mic-usb-1"))
        XCTAssertEqual(createdHandles.count, 1)
        XCTAssertEqual(createdHandles[0].handle.startCount, 1)

        // Hot-swap mic1 to AEC on -> stops raw handle, starts VPIO handle
        try await captureManager.startMicrophone(deviceID: "mic-usb-1", gain: 1.0, isMuted: false, echoCancellationEnabled: true)
        XCTAssertEqual(createdHandles[0].handle.stopCount, 1)
        XCTAssertEqual(createdHandles.count, 2)
        XCTAssertTrue(createdHandles[1].aec)
        XCTAssertEqual(createdHandles[1].handle.startCount, 1)
        XCTAssertTrue(captureManager.activeEchoCancellationDeviceIDs.contains("mic-usb-1"))
        XCTAssertFalse(captureManager.echoCancellationFallbackDeviceIDs.contains("mic-usb-1"))

        // Stop mic1 so failingVPIODeviceID attempts VPIO directly -> falls back cleanly to 48 kHz Software Reference AEC
        captureManager.stopMicrophone(deviceID: "mic-usb-1")
        try await captureManager.startMicrophone(deviceID: failingVPIODeviceID, gain: 1.0, isMuted: false, echoCancellationEnabled: true)
        XCTAssertTrue(captureManager.activeMicrophoneIDs.contains(failingVPIODeviceID))
        XCTAssertFalse(captureManager.activeEchoCancellationDeviceIDs.contains(failingVPIODeviceID))
        XCTAssertTrue(captureManager.echoCancellationFallbackDeviceIDs.contains(failingVPIODeviceID))
        XCTAssertEqual(captureManager.echoCancellationModes[failingVPIODeviceID], .softwareReference)
        XCTAssertTrue(mixer.isSoftwareEchoCancellationEnabled(for: .microphone(deviceID: failingVPIODeviceID)))

        // Calling syncMicrophones with same AEC map does not redundantly recreate fallback mic
        let countBeforeSync = createdHandles.count
        await captureManager.syncMicrophones(
            configs: [AudioSourceMixConfig(id: failingVPIODeviceID)],
            echoCancellationByDeviceID: [failingVPIODeviceID: true]
        )
        XCTAssertEqual(createdHandles.count, countBeforeSync)

        captureManager.stopAllMicrophones()
        XCTAssertTrue(captureManager.activeMicrophoneIDs.isEmpty)
        XCTAssertTrue(captureManager.activeEchoCancellationDeviceIDs.isEmpty)
        XCTAssertTrue(captureManager.echoCancellationFallbackDeviceIDs.isEmpty)

        // 2. AVAudioPCMBuffer mono 24 kHz -> canonical 48 kHz interleaved stereo conversion
        let mono24kFormat = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 24_000,
            channels: 1,
            interleaved: false
        ))
        let pcmBuffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: mono24kFormat, frameCapacity: 240))
        pcmBuffer.frameLength = 240
        if let ch0 = pcmBuffer.floatChannelData?[0] {
            for i in 0..<240 {
                ch0[i] = 0.5
            }
        }
        let stereo48k = try XCTUnwrap(AudioCaptureManager.extractCanonicalStereoFloat32(from: pcmBuffer))
        // 240 frames @ 24 kHz -> 480 frames @ 48 kHz -> 960 stereo Float32 samples
        XCTAssertEqual(stereo48k.count, 960)
        XCTAssertEqual(stereo48k[0], 0.5, accuracy: 0.001)
        XCTAssertEqual(stereo48k[1], 0.5, accuracy: 0.001)

        // 3. Per-profile persistence, scene-switch preservation, Undo, and 1-click enable helper
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CamSlammBuild34Tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = AppState(store: JSONStore(baseDirectory: tempDir), startHardware: false)
        XCTAssertFalse(state.isEchoCancellationEnabled(for: "mic-usb-1"))

        state.setMicrophoneEchoCancellation(deviceID: "mic-usb-1", enabled: true)
        XCTAssertTrue(state.isEchoCancellationEnabled(for: "mic-usb-1"))

        // Persists across scene switches within the profile
        state.createEmptyScene()
        XCTAssertTrue(state.isEchoCancellationEnabled(for: "mic-usb-1"))

        // Round-trip Codable preserves microphoneEchoCancellation
        let encoded = try JSONEncoder().encode(state.activeProfile)
        let decoded = try JSONDecoder().decode(Profile.self, from: encoded)
        XCTAssertTrue(decoded.isEchoCancellationEnabled(for: "mic-usb-1"))
        XCTAssertFalse(decoded.isEchoCancellationEnabled(for: "mic-other"))

        // 1-click enable for active scene microphones + Undo
        _ = state.presentation.updateEditableScene(ignoreLock: true) { scene in
            scene.audioMix = [AudioSourceMixConfig(id: "mic-a"), AudioSourceMixConfig(id: "mic-b")]
        }
        state.enableEchoCancellationForActiveMicrophones()
        XCTAssertTrue(state.isEchoCancellationEnabled(for: "mic-a"))
        XCTAssertTrue(state.isEchoCancellationEnabled(for: "mic-b"))

        state.undo()
        XCTAssertFalse(state.isEchoCancellationEnabled(for: "mic-a"))
        XCTAssertFalse(state.isEchoCancellationEnabled(for: "mic-b"))
    }

    // MARK: - Build 35: Multi-Mic 48 kHz Bluetooth-Safe Software Reference AEC

    @MainActor
    func testBuild35SoftwareReferenceAECBluetoothAndMultiMicSafety() async throws {
        // 1. SoftwareEchoCanceller cancels delayed multi-tap speaker echo by >= 15 dB at 48 kHz
        let canceller = SoftwareEchoCanceller()
        let blockFrames = 480 // 10 ms @ 48 kHz
        let totalBlocks = 80  // 800 ms
        let totalFrames = blockFrames * totalBlocks

        // Deterministic broadband pseudo-random far-end reference
        var seed: UInt64 = 0x1234_5678_9ABC_DEF0
        var refMono = [Float](repeating: 0, count: totalFrames)
        for i in 0..<totalFrames {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let norm = Float(Int32(truncatingIfNeeded: seed >> 33)) / Float(Int32.max)
            refMono[i] = norm * 0.45
        }

        // Simulated room acoustic path: 5.0 ms (240 samples) primary + 11.0 ms (528 samples) reflection
        var micMono = [Float](repeating: 0, count: totalFrames)
        for i in 0..<totalFrames {
            var echo: Float = 0
            if i >= 240 { echo += 0.50 * refMono[i - 240] }
            if i >= 528 { echo += 0.18 * refMono[i - 528] }
            micMono[i] = echo
        }

        var inputEchoEnergySecondHalf: Double = 0
        var outputResidualEnergySecondHalf: Double = 0

        for b in 0..<totalBlocks {
            let base = b * blockFrames
            var micStereo = [Float](repeating: 0, count: blockFrames * 2)
            var refStereo = [Float](repeating: 0, count: blockFrames * 2)
            for i in 0..<blockFrames {
                let m = micMono[base + i]
                let r = refMono[base + i]
                micStereo[i * 2] = m
                micStereo[i * 2 + 1] = m
                refStereo[i * 2] = r
                refStereo[i * 2 + 1] = r
            }

            canceller.process(
                micInterleavedStereo: &micStereo,
                referenceInterleavedStereo: refStereo,
                frameCount: blockFrames
            )

            if b >= totalBlocks / 2 {
                for i in 0..<blockFrames {
                    let orig = Double(micMono[base + i])
                    let res = Double(micStereo[i * 2])
                    XCTAssertTrue(res.isFinite)
                    inputEchoEnergySecondHalf += orig * orig
                    outputResidualEnergySecondHalf += res * res
                }
            }
        }

        let erleDB = 10.0 * log10(max(1e-12, inputEchoEnergySecondHalf) / max(1e-12, outputResidualEnergySecondHalf))
        XCTAssertGreaterThan(erleDB, 15.0, "Expected SoftwareEchoCanceller ERLE > 15 dB, got \(erleDB) dB")

        // 2. Pure near-end speech with silent far-end passes through unattenuated
        canceller.reset()
        let silenceRef = [Float](repeating: 0, count: blockFrames * 2)
        var nearInEnergy: Double = 0
        var nearOutEnergy: Double = 0
        for b in 0..<10 {
            var nearStereo = [Float](repeating: 0, count: blockFrames * 2)
            for i in 0..<blockFrames {
                let t = Double(b * blockFrames + i) / 48_000.0
                let s = Float(sin(2.0 * .pi * 440.0 * t) * 0.4)
                nearStereo[i * 2] = s
                nearStereo[i * 2 + 1] = s
                if b >= 2 { nearInEnergy += Double(s * s) }
            }
            canceller.process(
                micInterleavedStereo: &nearStereo,
                referenceInterleavedStereo: silenceRef,
                frameCount: blockFrames
            )
            if b >= 2 {
                for i in 0..<blockFrames {
                    let out = Double(nearStereo[i * 2])
                    nearOutEnergy += out * out
                }
            }
        }
        let preservationRatio = sqrt(nearOutEnergy / max(1e-12, nearInEnergy))
        XCTAssertGreaterThan(preservationRatio, 0.95)
        XCTAssertLessThan(preservationRatio, 1.05)

        // 3. Bluetooth & Multi-Mic automatic routing in AudioCaptureManager
        final class RoutingFakeHandle: MicrophoneCaptureHandle, @unchecked Sendable {
            let echoCancellationEnabled: Bool
            private let lock = OSAllocatedUnfairLock(initialState: 0)
            init(echoCancellationEnabled: Bool) { self.echoCancellationEnabled = echoCancellationEnabled }
            func start() { lock.withLock { $0 += 1 } }
            func stop() { lock.withLock { $0 -= 1 } }
        }

        let mixer = AudioMixerEngine()
        var factoryCalls: [(id: String, vpioRequested: Bool)] = []
        let capture = AudioCaptureManager(
            mixer: mixer,
            handleFactory: { deviceID, aec, _ in
                factoryCalls.append((deviceID, aec))
                return RoutingFakeHandle(echoCancellationEnabled: aec)
            },
            bluetoothDetector: { deviceID in
                deviceID == "mic-airpods"
            }
        )

        // Bluetooth mic -> NEVER requests VPIO; uses 48 kHz Software Reference AEC
        try await capture.startMicrophone(deviceID: "mic-airpods", gain: 1.0, isMuted: false, echoCancellationEnabled: true)
        XCTAssertEqual(capture.echoCancellationModes["mic-airpods"], .softwareReference)
        XCTAssertFalse(capture.activeEchoCancellationDeviceIDs.contains("mic-airpods"))
        XCTAssertEqual(factoryCalls.last?.vpioRequested, false)
        XCTAssertTrue(mixer.isSoftwareEchoCancellationEnabled(for: .microphone(deviceID: "mic-airpods")))

        // 1st wired USB mic -> uses Native VPIO
        try await capture.startMicrophone(deviceID: "mic-usb-1", gain: 1.0, isMuted: false, echoCancellationEnabled: true)
        XCTAssertEqual(capture.echoCancellationModes["mic-usb-1"], .nativeVoiceProcessing)
        XCTAssertTrue(capture.activeEchoCancellationDeviceIDs.contains("mic-usb-1"))
        XCTAssertFalse(mixer.isSoftwareEchoCancellationEnabled(for: .microphone(deviceID: "mic-usb-1")))

        // 2nd simultaneous USB mic -> automatically routes to 48 kHz Software Reference AEC (no VPIO contention)
        try await capture.startMicrophone(deviceID: "mic-usb-2", gain: 1.0, isMuted: false, echoCancellationEnabled: true)
        XCTAssertEqual(capture.echoCancellationModes["mic-usb-2"], .softwareReference)
        XCTAssertFalse(capture.activeEchoCancellationDeviceIDs.contains("mic-usb-2"))
        XCTAssertEqual(factoryCalls.last?.vpioRequested, false)
        XCTAssertTrue(mixer.isSoftwareEchoCancellationEnabled(for: .microphone(deviceID: "mic-usb-2")))

        // Zero-dropout in-place toggle off for Bluetooth mic (does not recreate hardware capture handle)
        let callsBeforeToggle = factoryCalls.count
        try await capture.startMicrophone(deviceID: "mic-airpods", gain: 1.0, isMuted: false, echoCancellationEnabled: false)
        XCTAssertEqual(factoryCalls.count, callsBeforeToggle)
        XCTAssertEqual(capture.echoCancellationModes["mic-airpods"], .off)
        XCTAssertFalse(mixer.isSoftwareEchoCancellationEnabled(for: .microphone(deviceID: "mic-airpods")))

        capture.stopAllMicrophones()
        XCTAssertTrue(capture.echoCancellationModes.isEmpty)
    }

    // MARK: - Build 36: Layer Hotkeys, Cross-Entity Conflicts, Visibility Toggle & 50% GIF Middle Frame

    @MainActor
    func testBuild36LayerHotkeysConflictsVisibilityToggleAndGIFMiddleFrame() throws {
        // 1. MediaImageAsset.middleFrameImage returns 50% middle frame for GIFs
        let f0 = SendableCIImage(image: CIImage(color: .red).cropped(to: CGRect(x: 0, y: 0, width: 10, height: 10)))
        let f1 = SendableCIImage(image: CIImage(color: .green).cropped(to: CGRect(x: 0, y: 0, width: 20, height: 20)))
        let f2 = SendableCIImage(image: CIImage(color: .blue).cropped(to: CGRect(x: 0, y: 0, width: 30, height: 30)))
        let gifAsset = MediaImageAsset.animatedGIF(AnimatedGIFAsset(frames: [f0, f1, f2], frameDurations: [0.1, 0.1, 0.1]))
        XCTAssertTrue(gifAsset.isAnimatedGIF)
        XCTAssertEqual(gifAsset.middleFrameImage?.extent.width, 20)

        let staticAsset = MediaImageAsset.staticImage(f0)
        XCTAssertFalse(staticAsset.isAnimatedGIF)
        XCTAssertEqual(staticAsset.middleFrameImage?.extent.width, 10)

        // 2. Layer hotkey assignment, conflict detection (built-in / scene / layer), override, and visibility toggle
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CamSlammBuild36Tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = AppState(store: JSONStore(baseDirectory: tempDir), startHardware: false)
        state.addTextOverlay(scope: .scene)
        state.addShapeOverlay(scope: .global)

        let sceneLayer = try XCTUnwrap(state.editableScene.layers.first)
        let globalLayer = try XCTUnwrap(state.activeProfile.globalLayers.first)
        XCTAssertTrue(sceneLayer.isVisible)
        XCTAssertTrue(globalLayer.isVisible)

        // Built-in ⌘W cannot be overridden
        let cmdW = SoundEffectHotkey(keyCode: 13, modifierMask: SoundEffectHotkey.commandBit, keyLabel: "W")
        XCTAssertEqual(
            state.setLayerHotkey(id: sceneLayer.id, scope: .scene, hotkey: cmdW, overrideConflict: true),
            .builtIn(description: "Close Window")
        )

        // Assign ⌘⌥K to sceneLayer (⌘⌥L is now reserved for built-in End Stream)
        let cmdOptK = SoundEffectHotkey(
            keyCode: 40,
            modifierMask: SoundEffectHotkey.commandBit | SoundEffectHotkey.optionBit,
            keyLabel: "K"
        )
        XCTAssertNil(state.setLayerHotkey(id: sceneLayer.id, scope: .scene, hotkey: cmdOptK))
        XCTAssertEqual(state.editableScene.layers.first(where: { $0.id == sceneLayer.id })?.hotkey, cmdOptK)

        // Round-trip Codable preserves VideoLayer.hotkey
        let encodedLayer = try JSONEncoder().encode(try XCTUnwrap(state.editableScene.layers.first(where: { $0.id == sceneLayer.id })))
        let decodedLayer = try JSONDecoder().decode(VideoLayer.self, from: encodedLayer)
        XCTAssertEqual(decodedLayer.hotkey, cmdOptK)

        // Assigning ⌘⌥K to globalLayer detects conflict with sceneLayer; override moves it
        let layerConflict = state.setLayerHotkey(id: globalLayer.id, scope: .global, hotkey: cmdOptK, overrideConflict: false)
        XCTAssertEqual(layerConflict, .layer(id: sceneLayer.id, name: sceneLayer.name))

        XCTAssertNil(state.setLayerHotkey(id: globalLayer.id, scope: .global, hotkey: cmdOptK, overrideConflict: true))
        XCTAssertNil(state.editableScene.layers.first(where: { $0.id == sceneLayer.id })?.hotkey)
        XCTAssertEqual(state.activeProfile.globalLayers.first(where: { $0.id == globalLayer.id })?.hotkey, cmdOptK)

        // Pressing ⌘⌥K toggles globalLayer visibility (and ignores key repeat)
        XCTAssertTrue(state.handleCustomHotkey(keyCode: cmdOptK.keyCode, modifierMask: cmdOptK.modifierMask, isRepeat: false))
        XCTAssertEqual(state.activeProfile.globalLayers.first(where: { $0.id == globalLayer.id })?.isVisible, false)

        XCTAssertTrue(state.handleCustomHotkey(keyCode: cmdOptK.keyCode, modifierMask: cmdOptK.modifierMask, isRepeat: true))
        XCTAssertEqual(state.activeProfile.globalLayers.first(where: { $0.id == globalLayer.id })?.isVisible, false)

        XCTAssertTrue(state.handleCustomHotkey(keyCode: cmdOptK.keyCode, modifierMask: cmdOptK.modifierMask, isRepeat: false))
        XCTAssertEqual(state.activeProfile.globalLayers.first(where: { $0.id == globalLayer.id })?.isVisible, true)
    }

    @MainActor
    func testBuild37CameraEffectsPipelineRotateAndApplyToAllScenes() throws {
        // 1. Legacy CameraEffectConfig JSON decodes cleanly with backward-compatible defaults
        let legacyJSON = """
        {
            "zoom": 2.0,
            "panX": 0.25,
            "panY": -0.25,
            "cropTop": 0.0,
            "cropBottom": 0.0,
            "cropLeft": 0.0,
            "cropRight": 0.0,
            "isMirrored": true
        }
        """.data(using: .utf8)!
        let decodedLegacy = try JSONDecoder().decode(CameraEffectConfig.self, from: legacyJSON)
        XCTAssertTrue(decodedLegacy.isDigitalZoomEnabled, "Legacy zoom > 1.0 should default isDigitalZoomEnabled to true")
        XCTAssertEqual(decodedLegacy.zoom, 2.0, accuracy: 0.001)
        XCTAssertEqual(decodedLegacy.brightness, 0.0, accuracy: 0.001)
        XCTAssertEqual(decodedLegacy.rotationQuarterTurns, 0)
        XCTAssertFalse(decodedLegacy.isBlackAndWhite)
        XCTAssertFalse(decodedLegacy.isSepiaTone)
        XCTAssertFalse(decodedLegacy.isBlurEnabled)

        // 2. SceneCompositor.applyCameraEffects: Digital Zoom gating, 90° rotation, Picture Settings, B&W, Sepia, Blur
        let compositor = SceneCompositor()
        let baseImage = CIImage(color: CIColor(red: 0.8, green: 0.3, blue: 0.2, alpha: 1.0))
            .cropped(to: CGRect(x: 0, y: 0, width: 320, height: 180))

        // Disabled digital zoom preserves full extent even if zoom == 2.0
        var disabledZoom = CameraEffectConfig(isDigitalZoomEnabled: false, zoom: 2.0)
        let unzoomed = compositor.applyCameraEffects(baseImage, effect: disabledZoom)
        XCTAssertEqual(unzoomed.extent.width, 320, accuracy: 0.5)
        XCTAssertEqual(unzoomed.extent.height, 180, accuracy: 0.5)

        // Enabled digital zoom crops to 1/zoom extent
        disabledZoom.isDigitalZoomEnabled = true
        let zoomed = compositor.applyCameraEffects(baseImage, effect: disabledZoom)
        XCTAssertEqual(zoomed.extent.width, 160, accuracy: 0.5)
        XCTAssertEqual(zoomed.extent.height, 90, accuracy: 0.5)

        // Rotate 90° swaps width & height and normalizes origin to (0, 0)
        var rotatedEffect = CameraEffectConfig()
        rotatedEffect.rotate90Degrees()
        XCTAssertEqual(rotatedEffect.rotationDegrees, 90)
        let rotated = compositor.applyCameraEffects(baseImage, effect: rotatedEffect)
        XCTAssertEqual(rotated.extent.origin.x, 0, accuracy: 0.5)
        XCTAssertEqual(rotated.extent.origin.y, 0, accuracy: 0.5)
        XCTAssertEqual(rotated.extent.width, 180, accuracy: 0.5)
        XCTAssertEqual(rotated.extent.height, 320, accuracy: 0.5)

        // Picture Settings + B&W + Sepia + Blur preserve finite extent
        let styledEffect = CameraEffectConfig(
            brightness: 25,
            temperature: -30,
            tint: 15,
            saturation: 40,
            gamma: -20,
            isBlackAndWhite: true,
            isSepiaTone: true,
            isBlurEnabled: true,
            blurAmount: 35,
            rotationQuarterTurns: 2
        )
        let styled = compositor.applyCameraEffects(baseImage, effect: styledEffect)
        XCTAssertEqual(styled.extent.width, 320, accuracy: 0.5)
        XCTAssertEqual(styled.extent.height, 180, accuracy: 0.5)

        // 3. Per-scene camera effects + Apply to All Scenes + Undo
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CamSlammBuild37Tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = AppState(store: JSONStore(baseDirectory: tempDir), startHardware: false)
        let sceneA = state.editableScene
        state.createEmptyScene()
        let sceneB = state.editableScene
        state.selectScene(sceneA)

        let camID = "test-cam-1"
        var customEffect = CameraEffectConfig(
            isDigitalZoomEnabled: true,
            zoom: 1.75,
            brightness: 20,
            isBlackAndWhite: true,
            isBlurEnabled: true,
            blurAmount: 45,
            rotationQuarterTurns: 1
        )
        state.updateCameraEffect(customEffect, for: camID, recordUndo: true)

        // Scene A has customEffect; Scene B still has default
        XCTAssertEqual(state.effectiveCameraEffect(for: camID, in: state.editableScene), customEffect)
        let sceneBLoaded = try XCTUnwrap(state.activeProfile.scenes.first(where: { $0.id == sceneB.id }))
        XCTAssertEqual(state.effectiveCameraEffect(for: camID, in: sceneBLoaded), CameraEffectConfig())

        // Apply to All Scenes propagates to every scene and profile default
        customEffect.resetPictureSettings()
        XCTAssertEqual(customEffect.brightness, 0)
        state.applyCameraEffectToAllScenes(customEffect, for: camID)
        for scene in state.activeProfile.scenes {
            XCTAssertEqual(state.effectiveCameraEffect(for: camID, in: scene), customEffect)
        }
        XCTAssertEqual(state.activeProfile.cameraEffects[camID], customEffect)

        // Undo reverts Apply to All Scenes
        state.undo()
        let sceneBAfterUndo = try XCTUnwrap(state.activeProfile.scenes.first(where: { $0.id == sceneB.id }))
        XCTAssertEqual(state.effectiveCameraEffect(for: camID, in: sceneBAfterUndo), CameraEffectConfig())
    }

    @MainActor
    func testBuild38CrossDissolveRecentSFXMasterMuteAndShortcuts() throws {
        // 1. Cross Dissolve model, Codable, and SceneTransitionTransform
        let cfg = SceneTransitionConfig(kind: .crossDissolve, durationSeconds: 2.5)
        XCTAssertTrue(cfg.isActive)
        XCTAssertEqual(cfg.kind.displayName(for: .in), "Cross Dissolve")
        XCTAssertEqual(cfg.kind.shortLabel, "Cross Dissolve")
        let encoded = try JSONEncoder().encode(cfg)
        let decoded = try JSONDecoder().decode(SceneTransitionConfig.self, from: encoded)
        XCTAssertEqual(decoded, cfg)

        let midIn = SceneTransitionTransform.evaluate(
            kind: .crossDissolve,
            phase: .in,
            progress: 0.5,
            size: CGSize(width: 1920, height: 1080),
            yAxisPointsUp: true
        )
        XCTAssertEqual(midIn.opacity, 0.5, accuracy: 0.001)
        XCTAssertEqual(midIn.offsetX, 0, accuracy: 0.001)

        // 2. KeyboardShortcutMonitor ⌘. and ⌘⌥. + built-in conflict checks for ⌘[, ⌘;, ⌘., ⌘⌥.
        XCTAssertEqual(
            KeyboardShortcutMonitor.resolveAction(charactersIgnoringModifiers: ".", keyCode: 47, modifierFlags: [.command]),
            .stopRecentSoundEffect
        )
        XCTAssertEqual(
            KeyboardShortcutMonitor.resolveAction(charactersIgnoringModifiers: ".", keyCode: 47, modifierFlags: [.command, .option]),
            .togglePauseRecentSoundEffect
        )
        XCTAssertNotNil(AppState.builtInHotkeyConflictDescription(keyCode: 33, modifierMask: SoundEffectHotkey.commandBit))
        XCTAssertNotNil(AppState.builtInHotkeyConflictDescription(keyCode: 41, modifierMask: SoundEffectHotkey.commandBit))
        XCTAssertNotNil(AppState.builtInHotkeyConflictDescription(keyCode: 47, modifierMask: SoundEffectHotkey.commandBit))
        XCTAssertNotNil(AppState.builtInHotkeyConflictDescription(
            keyCode: 47,
            modifierMask: SoundEffectHotkey.commandBit | SoundEffectHotkey.optionBit
        ))

        // 3. Recent Sound Effect stop & pause/continue + Master Mix mute/gain
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CamSlammBuild38Tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = AppState(store: JSONStore(baseDirectory: tempDir), startHardware: false)
        let sfx1 = SoundEffectItem(name: "Intro", bookmark: Data("intro".utf8), folderID: nil, durationSeconds: 5.0)
        let sfx2 = SoundEffectItem(name: "Stinger", bookmark: Data("stinger".utf8), folderID: nil, durationSeconds: 4.0)
        state.addSoundEffectItem(sfx1)
        state.addSoundEffectItem(sfx2)

        state.soundEffectsEngine.play(item: sfx1)
        state.soundEffectsEngine.play(item: sfx2)
        XCTAssertEqual(state.soundEffectsEngine.mostRecentSoundEffectID, sfx2.id)

        // ⌘⌥. pauses sfx2, then resumes sfx2
        state.togglePauseMostRecentSoundEffect()
        XCTAssertEqual(state.soundEffectsEngine.snapshot(for: sfx2).status, .paused)
        state.togglePauseMostRecentSoundEffect()
        XCTAssertEqual(state.soundEffectsEngine.snapshot(for: sfx2).status, .playing)

        // ⌘. stops sfx2
        state.stopMostRecentSoundEffect()
        XCTAssertEqual(state.soundEffectsEngine.snapshot(for: sfx2).status, .stopped)

        // Master Mix gain & mute update cleanly and silence output when muted
        state.setMasterMix(gain: 1.5, isMuted: true)
        XCTAssertEqual(state.masterMixGain, 1.5, accuracy: 0.001)
        XCTAssertTrue(state.isMasterMixMuted)
        state.setMasterMix(gain: 0.85, isMuted: false)
        XCTAssertEqual(state.masterMixGain, 0.85, accuracy: 0.001)
        XCTAssertFalse(state.isMasterMixMuted)
    }

    @MainActor
    func testBuild39CircleShapeDragToTrashAndGIFPlayback() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CamSlammBuild39Tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = AppState(store: JSONStore(baseDirectory: tempDir), startHardware: false)

        // 1. Circle / Oval shape creation & backward-compatible Codable
        state.addShapeOverlay(scope: .scene, fillColorHex: "#FF0000FF", shapeKind: .circle)
        let circleLayer = try XCTUnwrap(state.editableScene.layers.first(where: { $0.shapeKind == .circle }))
        XCTAssertEqual(circleLayer.name, "Circle 1")
        let encoded = try JSONEncoder().encode(circleLayer)
        let decoded = try JSONDecoder().decode(VideoLayer.self, from: encoded)
        XCTAssertEqual(decoded.shapeKind, .circle)

        // 2. deleteLayers(ids:scope:) removes layer without confirmation & supports Undo
        state.deleteLayers(ids: [circleLayer.id], scope: .scene)
        XCTAssertFalse(state.editableScene.layers.contains(where: { $0.id == circleLayer.id }))
        state.undo()
        XCTAssertTrue(state.editableScene.layers.contains(where: { $0.id == circleLayer.id }))

        // 3. GIF playback controls: pause, resume, stop, and startOrRestartGIF
        let gifID = UUID()
        let loader = state.imageLoader
        loader.playOrResumeGIF(layerID: gifID, now: 100.0)
        XCTAssertEqual(loader.gifPlaybackStatus(for: gifID), .playing)
        loader.pauseGIF(layerID: gifID, now: 102.5)
        XCTAssertEqual(loader.gifPlaybackStatus(for: gifID), .paused)
        XCTAssertEqual(loader.effectiveGIFElapsedTime(for: gifID, now: 110.0), 2.5, accuracy: 0.001)
        loader.playOrResumeGIF(layerID: gifID, now: 110.0)
        XCTAssertEqual(loader.gifPlaybackStatus(for: gifID), .playing)
        XCTAssertEqual(loader.effectiveGIFElapsedTime(for: gifID, now: 111.0), 3.5, accuracy: 0.001)
        loader.stopGIF(layerID: gifID, now: 120.0)
        XCTAssertEqual(loader.gifPlaybackStatus(for: gifID), .stopped)
        XCTAssertEqual(loader.effectiveGIFElapsedTime(for: gifID, now: 125.0), 0.0, accuracy: 0.001)
        loader.startOrRestartGIF(layerID: gifID, now: 130.0)
        XCTAssertEqual(loader.gifPlaybackStatus(for: gifID), .playing)
        XCTAssertEqual(loader.effectiveGIFElapsedTime(for: gifID, now: 130.5), 0.5, accuracy: 0.001)
    }

    @MainActor
    func testBuild40RichTextOverlayStyleRTFRoundTripAndRendering() throws {
        // 1. Legacy TextOverlayStyle JSON decodes cleanly with backward-compatible defaults
        let legacyJSON = """
        {
            "fontName": "HelveticaNeue-Bold",
            "fontSize": 42,
            "textColorHex": "#FFFFFF",
            "backgroundColorHex": "#000000AA",
            "horizontalPadding": 20,
            "verticalPadding": 10,
            "alignment": "center",
            "isLowerThird": false
        }
        """.data(using: .utf8)!
        let decodedLegacy = try JSONDecoder().decode(TextOverlayStyle.self, from: legacyJSON)
        XCTAssertNil(decodedLegacy.richTextRTFData)
        XCTAssertEqual(decodedLegacy.lineHeightMultiple, 1.15, accuracy: 0.001)
        XCTAssertTrue(decodedLegacy.hasDropShadow)

        // 2. Multi-font, mixed-size, mixed-style NSAttributedString encodes to RTF and renders cleanly
        let rich = NSMutableAttributedString(
            string: "LIVE ",
            attributes: [
                .font: NSFont.boldSystemFont(ofSize: 48),
                .foregroundColor: NSColor.white
            ]
        )
        rich.append(NSAttributedString(
            string: "CamSlamm",
            attributes: [
                .font: NSFont(name: "Georgia", size: 28) ?? NSFont.systemFont(ofSize: 28),
                .foregroundColor: NSColor.systemYellow,
                .underlineStyle: NSUnderlineStyle.single.rawValue
            ]
        ))
        let rtfData = try XCTUnwrap(TextLayerRenderer.encodeRTF(from: rich))

        let styled = TextOverlayStyle(
            fontName: "Helvetica Neue",
            fontSize: 48,
            textColorHex: "#FFFFFFFF",
            backgroundColorHex: "#00000099",
            alignment: .center,
            richTextRTFData: rtfData,
            lineHeightMultiple: 1.35,
            hasDropShadow: true
        )

        // Round-trip Codable preserves richTextRTFData, lineHeightMultiple, hasDropShadow
        let encoded = try JSONEncoder().encode(styled)
        let decoded = try JSONDecoder().decode(TextOverlayStyle.self, from: encoded)
        XCTAssertEqual(decoded.richTextRTFData, rtfData)
        XCTAssertEqual(decoded.lineHeightMultiple, 1.35, accuracy: 0.001)
        XCTAssertTrue(decoded.hasDropShadow)

        // TextLayerRenderer renders non-empty CIImage from RTF rich text
        let renderer = TextLayerRenderer()
        let rendered = try XCTUnwrap(renderer.render(content: "LIVE CamSlamm", style: decoded))
        XCTAssertGreaterThan(rendered.image.extent.width, 40)
        XCTAssertGreaterThan(rendered.image.extent.height, 20)
    }

    @MainActor
    func testBuild41FontFamilyResolutionAndTextSettingsPanelRegistration() {
        // 1. Text Settings is registered as a floating utility panel
        XCTAssertTrue(FloatingPanelManager.shared.isFloatingPanel(CamSlammWindowID.textSettings))

        // 2. Font family resolution reliably switches families and preserves point size & bold traits
        let boldBase = NSFont.boldSystemFont(ofSize: 32)
        let georgia = RichTextEditorController.resolveFont(family: "Georgia", size: 32, preservingTraitsFrom: boldBase)
        XCTAssertEqual(georgia.familyName, "Georgia")
        XCTAssertEqual(georgia.pointSize, 32, accuracy: 0.1)
        XCTAssertTrue(NSFontManager.shared.traits(of: georgia).contains(.boldFontMask))

        let courier = RichTextEditorController.resolveFont(family: "Courier", size: 24, preservingTraitsFrom: nil)
        XCTAssertEqual(courier.familyName, "Courier")
        XCTAssertEqual(courier.pointSize, 24, accuracy: 0.1)
    }

    @MainActor
    func testBuild42GreenScreenChromaKeyBlurBackgroundAnd1080p30Cap() throws {
        // 1. ChromaKeyConfig opaque hex sanitization (alpha disallowed) & SourceType support
        XCTAssertEqual(ChromaKeyConfig.sanitizedOpaqueHex("#00B14080"), "#00B140")
        XCTAssertEqual(ChromaKeyConfig.sanitizedOpaqueHex("#0047bb"), "#0047BB")
        XCTAssertEqual(ChromaKeyConfig.sanitizedOpaqueHex("invalid"), ChromaKeyConfig.defaultGreenHex)

        XCTAssertTrue(SourceType.camera(deviceID: "cam1").supportsChromaKey)
        XCTAssertTrue(SourceType.screenShare(displayHint: nil).supportsChromaKey)
        XCTAssertTrue(SourceType.image(bookmark: Data()).supportsChromaKey)
        XCTAssertTrue(SourceType.video(bookmark: Data(), options: VideoPlaybackOptions()).supportsChromaKey)
        XCTAssertFalse(SourceType.text(content: "Hi", style: TextOverlayStyle()).supportsChromaKey)
        XCTAssertFalse(SourceType.shape(fillColorHex: "#FFFFFF").supportsChromaKey)

        // 2. SceneCompositor.applyChromaKey: green becomes transparent, red stays opaque, blur mode stays opaque
        let compositor = SceneCompositor()
        let ciContext = CIContext(options: [.useSoftwareRenderer: false])

        func centerAlpha(of image: CIImage) -> UInt8 {
            var rgba = [UInt8](repeating: 0, count: 4)
            ciContext.render(
                image,
                toBitmap: &rgba,
                rowBytes: 4,
                bounds: CGRect(x: 16, y: 16, width: 1, height: 1),
                format: .RGBA8,
                colorSpace: CGColorSpace(name: CGColorSpace.sRGB)
            )
            return rgba[3]
        }

        let greenImage = CIImage(color: CIColor(red: 0.0, green: 0.694, blue: 0.251, alpha: 1.0))
            .cropped(to: CGRect(x: 0, y: 0, width: 32, height: 32))
        let redImage = CIImage(color: CIColor(red: 0.85, green: 0.15, blue: 0.15, alpha: 1.0))
            .cropped(to: CGRect(x: 0, y: 0, width: 32, height: 32))

        let transparentCfg = ChromaKeyConfig(
            isEnabled: true,
            mode: .transparent,
            keyColorHex: ChromaKeyConfig.defaultGreenHex,
            fadeLevel: 40,
            smoothness: 15,
            spillSuppression: 35
        )
        let keyedGreen = compositor.applyChromaKey(greenImage, config: transparentCfg)
        let keyedRed = compositor.applyChromaKey(redImage, config: transparentCfg)
        XCTAssertLessThan(centerAlpha(of: keyedGreen), 10, "Chroma green pixel should be keyed transparent")
        XCTAssertGreaterThan(centerAlpha(of: keyedRed), 245, "Foreground red pixel should remain opaque")

        let blurBgCfg = ChromaKeyConfig(
            isEnabled: true,
            mode: .blurBackground,
            keyColorHex: ChromaKeyConfig.defaultGreenHex,
            fadeLevel: 40,
            smoothness: 15,
            spillSuppression: 35,
            blurAmount: 50
        )
        let blurredGreen = compositor.applyChromaKey(greenImage, config: blurBgCfg)
        XCTAssertGreaterThan(centerAlpha(of: blurredGreen), 245, "Blur Background mode should remain opaque")

        // 3. 1080p30 output cap on AppState.effectiveOutputResolution
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CamSlammBuild42Tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = AppState(store: JSONStore(baseDirectory: tempDir), startHardware: false)
        var profile = state.activeProfile
        profile.resolution = .uhd4K30
        state.activeProfile = profile
        XCTAssertEqual(state.effectiveOutputResolution, .uhd4K30)

        // Adding a visible layer with Green Screen + capOutputTo1080p30 caps output to 1080p30
        state.addCameraPiPOverlay(deviceID: "cam-gs", scope: .scene)
        var pipLayer = try XCTUnwrap(state.editableScene.layers.first)
        pipLayer.chromaKey = ChromaKeyConfig(isEnabled: true, mode: .transparent, capOutputTo1080p30: true)
        state.updateLayer(pipLayer, scope: .scene)
        XCTAssertEqual(state.effectiveOutputResolution, .fhd1080p30)
        XCTAssertEqual(VideoResolution.fhd1080p30.pixelSize, CGSize(width: 1920, height: 1080))
        XCTAssertEqual(VideoResolution.fhd1080p30.frameRate, 30)

        // Unchecking cap restores 4K30
        pipLayer.chromaKey.capOutputTo1080p30 = false
        state.updateLayer(pipLayer, scope: .scene)
        XCTAssertEqual(state.effectiveOutputResolution, .uhd4K30)
    }

    @MainActor
    func testBuild43TextDropShadowItalicFontSteppingAndObjectSettings() throws {
        // 1. TextOverlayStyle backward-compatible Codable for expanded Drop Shadow
        let legacyJSON = """
        {
          "fontName": "HelveticaNeue-Bold",
          "fontSize": 48,
          "textColorHex": "#FFFFFF",
          "horizontalPadding": 20,
          "verticalPadding": 10,
          "alignment": "leading",
          "isLowerThird": false,
          "lineHeightMultiple": 1.15,
          "hasDropShadow": true
        }
        """.data(using: .utf8)!
        let decodedLegacy = try JSONDecoder().decode(TextOverlayStyle.self, from: legacyJSON)
        XCTAssertTrue(decodedLegacy.hasDropShadow)
        XCTAssertEqual(decodedLegacy.shadowAngleDegrees, 90)
        XCTAssertEqual(decodedLegacy.shadowBlurRadius, 6)
        XCTAssertEqual(decodedLegacy.shadowOffsetDistance, 2)
        XCTAssertEqual(decodedLegacy.shadowIntensity, 75)

        var customStyle = TextOverlayStyle(
            hasDropShadow: true,
            shadowAngleDegrees: 180,
            shadowBlurRadius: 12,
            shadowOffsetDistance: 8,
            shadowIntensity: 180
        )
        let roundTrip = try JSONDecoder().decode(TextOverlayStyle.self, from: JSONEncoder().encode(customStyle))
        XCTAssertEqual(roundTrip, customStyle)

        // 2. TextLayerRenderer.makeDropShadow geometry & boosted >100% render
        let shadow180 = TextLayerRenderer.makeDropShadow(style: customStyle, intensityFraction: 1.0)
        XCTAssertEqual(shadow180.shadowOffset.width, -8, accuracy: 0.01)
        XCTAssertEqual(shadow180.shadowOffset.height, 0, accuracy: 0.01)
        XCTAssertEqual(shadow180.shadowBlurRadius, 12, accuracy: 0.01)

        customStyle.shadowAngleDegrees = 90
        let shadow90 = TextLayerRenderer.makeDropShadow(style: customStyle, intensityFraction: 0.75)
        XCTAssertEqual(shadow90.shadowOffset.width, 0, accuracy: 0.01)
        XCTAssertEqual(shadow90.shadowOffset.height, -8, accuracy: 0.01)

        let renderer = TextLayerRenderer()
        let rendered = renderer.render(content: "Shadow Test", style: customStyle, maxWidth: 800)
        XCTAssertNotNil(rendered)

        // 3. Wrap-around font stepping (Up / Down)
        let families = ["Avenir", "Georgia", "Helvetica Neue", "Menlo"]
        XCTAssertEqual(RichTextEditorController.steppedFontFamily(current: "Avenir", in: families, delta: -1), "Menlo")
        XCTAssertEqual(RichTextEditorController.steppedFontFamily(current: "Menlo", in: families, delta: 1), "Avenir")
        XCTAssertEqual(RichTextEditorController.steppedFontFamily(current: "Georgia", in: families, delta: 1), "Helvetica Neue")
        XCTAssertEqual(RichTextEditorController.steppedFontFamily(current: "Georgia", in: families, delta: -1), "Avenir")

        // 4. Italic toggle (native italic or obliqueness fallback) + turn off
        let baseFont = NSFont.systemFont(ofSize: 32)
        let italicResult = RichTextEditorController.applyItalic(to: baseFont, enable: true)
        var attrs: [NSAttributedString.Key: Any] = [.font: italicResult.font]
        if let obliq = italicResult.obliqueness {
            attrs[.obliqueness] = NSNumber(value: Double(obliq))
        }
        XCTAssertTrue(RichTextEditorController.hasItalic(in: attrs), "System font must become italic via trait or obliqueness")

        let unitalicResult = RichTextEditorController.applyItalic(to: italicResult.font, enable: false)
        let plainAttrs: [NSAttributedString.Key: Any] = [.font: unitalicResult.font]
        XCTAssertFalse(RichTextEditorController.hasItalic(in: plainAttrs), "Un-italicizing must clear italic state")

        // 5. FloatingPanelManager.hasObjectSettings classification
        XCTAssertTrue(FloatingPanelManager.hasObjectSettings(for: .text(content: "Hi", style: TextOverlayStyle())))
        XCTAssertTrue(FloatingPanelManager.hasObjectSettings(for: .camera(deviceID: "cam-1")))
        XCTAssertTrue(FloatingPanelManager.hasObjectSettings(for: .video(bookmark: Data(), options: VideoPlaybackOptions())))
        XCTAssertTrue(FloatingPanelManager.hasObjectSettings(for: .screenShare(displayHint: nil)))
        XCTAssertFalse(FloatingPanelManager.hasObjectSettings(for: .image(bookmark: Data())))
        XCTAssertFalse(FloatingPanelManager.hasObjectSettings(for: .shape(fillColorHex: "#FFFFFF")))
    }

    @MainActor
    func testBuild44UniqueLayerNamesUndoRevisionAndGreenScreenPanel() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CamSlammBuild44Tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = AppState(store: JSONStore(baseDirectory: tempDir), startHardware: false)

        // 1. Per-type numbering starting at 1
        state.addShapeOverlay(scope: .scene, shapeKind: .rectangle)
        state.addShapeOverlay(scope: .scene, shapeKind: .rectangle)
        state.addShapeOverlay(scope: .scene, shapeKind: .circle)
        state.addTextOverlay(scope: .scene, lowerThird: false)
        state.addTextOverlay(scope: .scene, lowerThird: false)

        let names = state.editableScene.layers.map(\.name)
        XCTAssertTrue(names.contains("Rectangle 1"))
        XCTAssertTrue(names.contains("Rectangle 2"))
        XCTAssertTrue(names.contains("Circle 1"))
        XCTAssertTrue(names.contains("Text Overlay 1"))
        XCTAssertTrue(names.contains("Text Overlay 2"))

        // 2. Rename validation: empty rejected, duplicate rejected (case-insensitive), 128-char clamp
        let rect1 = try XCTUnwrap(state.editableScene.layers.first(where: { $0.name == "Rectangle 1" }))
        XCTAssertEqual(state.renameLayer(id: rect1.id, scope: .scene, newName: "   "), .empty)
        XCTAssertEqual(state.renameLayer(id: rect1.id, scope: .scene, newName: "rectangle 2"), .duplicate)
        XCTAssertEqual(state.layer(withID: rect1.id, scope: .scene)?.name, "Rectangle 1")

        let overlong = String(repeating: "A", count: 150)
        let renamedResult = state.renameLayer(id: rect1.id, scope: .scene, newName: overlong)
        XCTAssertEqual(renamedResult, .renamed(String(repeating: "A", count: 128)))
        XCTAssertEqual(state.layer(withID: rect1.id, scope: .scene)?.name.count, 128)

        // 3. undoRevision increments on undo() and redo()
        let revBefore = state.undoRevision
        state.undo()
        XCTAssertEqual(state.undoRevision, revBefore + 1)
        XCTAssertEqual(state.layer(withID: rect1.id, scope: .scene)?.name, "Rectangle 1")
        state.redo()
        XCTAssertEqual(state.undoRevision, revBefore + 2)

        // 4. Green Screen panel registered as floating panel
        XCTAssertTrue(FloatingPanelManager.shared.isFloatingPanel(CamSlammWindowID.greenScreen))
    }

    @MainActor
    func testBuild45StickyPanelsVerticalResolutionsAndCameraGreenScreenMode() throws {
        // 1. YouTube Short 1080x1920 9:16 Vertical resolutions (30fps & 60fps)
        XCTAssertEqual(VideoResolution.youtubeShort1080x1920p30.pixelSize, CGSize(width: 1080, height: 1920))
        XCTAssertEqual(VideoResolution.youtubeShort1080x1920p30.frameRate, 30)
        XCTAssertEqual(VideoResolution.youtubeShort1080x1920p60.pixelSize, CGSize(width: 1080, height: 1920))
        XCTAssertEqual(VideoResolution.youtubeShort1080x1920p60.frameRate, 60)

        let encoded30 = try JSONEncoder().encode(VideoResolution.youtubeShort1080x1920p30)
        XCTAssertEqual(try JSONDecoder().decode(VideoResolution.self, from: encoded30), .youtubeShort1080x1920p30)
        let encoded60 = try JSONEncoder().encode(VideoResolution.youtubeShort1080x1920p60)
        XCTAssertEqual(try JSONDecoder().decode(VideoResolution.self, from: encoded60), .youtubeShort1080x1920p60)

        // 2. Sticky floating panels registered in FloatingPanelManager
        XCTAssertTrue(FloatingPanelManager.shared.isFloatingPanel(CamSlammWindowID.cropSettings))
        XCTAssertTrue(FloatingPanelManager.shared.isFloatingPanel(CamSlammWindowID.sizeSettings))
        XCTAssertTrue(FloatingPanelManager.shared.isFloatingPanel(CamSlammWindowID.movieSettings))
        XCTAssertTrue(FloatingPanelManager.shared.isFloatingPanel(CamSlammWindowID.greenScreen))
        XCTAssertTrue(FloatingPanelManager.shared.isFloatingPanel(CamSlammWindowID.textSettings))

        // 3. Green Screen panel camera effect target mode on AppState
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CamSlammBuild45Tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = AppState(store: JSONStore(baseDirectory: tempDir), startHardware: false)
        XCTAssertNil(state.greenScreenPanelCameraID)
        state.greenScreenPanelCameraID = "cam-studio-1"
        XCTAssertEqual(state.greenScreenPanelCameraID, "cam-studio-1")
        state.greenScreenPanelCameraID = nil
        XCTAssertNil(state.greenScreenPanelCameraID)
    }

    func testBuild46ScheduledReleaseDateAndAIMetadataDraftPersistence() throws {
        // 1. YouTubePrivacyStatus.scheduled maps to API "private" + ISO-8601 UTC publishAt
        XCTAssertEqual(YouTubePrivacyStatus.scheduled.apiPrivacyValue, "private")
        XCTAssertEqual(YouTubePrivacyStatus.private.apiPrivacyValue, "private")
        XCTAssertEqual(YouTubePrivacyStatus.unlisted.apiPrivacyValue, "unlisted")
        XCTAssertEqual(YouTubePrivacyStatus.public.apiPrivacyValue, "public")

        let fixedDate = Date(timeIntervalSince1970: 1_800_000_000) // 2027-01-15T08:00:00Z
        let iso = YouTubeUploadMetadata.iso8601PublishAt(from: fixedDate)
        XCTAssertEqual(iso, "2027-01-15T08:00:00Z")

        // 2. UploadQueueItem Codable round-trip for scheduledPublishAt + AI draft fields
        var item = UploadQueueItem(
            profileID: UUID(),
            videoFileBookmark: Data([0x01]),
            durationSeconds: 120,
            fileSizeBytes: 10_000_000,
            title: "My Video",
            description: "Desc",
            privacyStatus: .scheduled,
            scheduledPublishAt: fixedDate,
            transcript: "Full spoken transcript here.",
            aiDraftTitle: "AI Draft Title",
            aiDraftDescription: "AI Draft Description",
            aiDraftSynopsis: "AI Draft Synopsis"
        )
        let decoded = try JSONDecoder().decode(UploadQueueItem.self, from: JSONEncoder().encode(item))
        XCTAssertEqual(decoded.privacyStatus, .scheduled)
        XCTAssertEqual(decoded.scheduledPublishAt, fixedDate)
        XCTAssertEqual(decoded.aiDraftTitle, "AI Draft Title")
        XCTAssertEqual(decoded.aiDraftDescription, "AI Draft Description")
        XCTAssertEqual(decoded.aiDraftSynopsis, "AI Draft Synopsis")
        XCTAssertEqual(decoded.transcript, "Full spoken transcript here.")

        // 3. draftSnapshot includes scheduledPublishAt only when .scheduled, and excludes aiDraft* / transcript
        let snap1 = item.draftSnapshot
        XCTAssertEqual(snap1.scheduledPublishAt, fixedDate)
        item.aiDraftTitle = "Mutated AI Draft"
        XCTAssertEqual(item.draftSnapshot, snap1)

        item.privacyStatus = .private
        XCTAssertNil(item.draftSnapshot.scheduledPublishAt)
    }

    @MainActor
    func testBuild47AutoThumbnailPromptHierarchyAndPromptBuilder() throws {
        // 1. Default prompt script is non-empty and embedded when customAutoPromptScript is nil
        XCTAssertFalse(AIThumbnailGenerator.defaultAutoThumbnailPromptScript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        let template = ThumbnailTemplate()
        let defaultBuilt = AIThumbnailGenerator.buildAutoGenerateThumbnailPrompt(
            topic: "Build 47 Demo",
            transcriptSummary: "Fast Swift tips",
            hasAttachedTranscriptFile: true,
            template: template,
            hasReferenceImage: false,
            hasCameraFrame: false,
            customAutoPromptScript: nil
        )
        XCTAssertTrue(defaultBuilt.contains(AIThumbnailGenerator.defaultAutoThumbnailPromptScript))

        // Custom prompt script replaces the default script
        let customBuilt = AIThumbnailGenerator.buildAutoGenerateThumbnailPrompt(
            topic: "Build 47 Demo",
            transcriptSummary: "Fast Swift tips",
            hasAttachedTranscriptFile: false,
            template: template,
            hasReferenceImage: false,
            hasCameraFrame: false,
            customAutoPromptScript: "CUSTOM_AUTO_THUMBNAIL_SCRIPT_XYZ"
        )
        XCTAssertTrue(customBuilt.contains("CUSTOM_AUTO_THUMBNAIL_SCRIPT_XYZ"))
        XCTAssertFalse(customBuilt.contains(AIThumbnailGenerator.defaultAutoThumbnailPromptScript))

        // 2. Four-level hierarchy (Video -> Profile -> Global -> App Default) independently per provider
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CamSlammBuild47Tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = AppState(store: JSONStore(baseDirectory: tempDir), startHardware: false)
        defer {
            state.setGlobalAutoThumbnailPrompt("", for: .gemini)
            state.setGlobalAutoThumbnailPrompt("", for: .openAI)
        }
        state.setGlobalAutoThumbnailPrompt("", for: .gemini)
        state.setGlobalAutoThumbnailPrompt("", for: .openAI)

        var item = UploadQueueItem(
            profileID: state.activeProfile.id,
            videoFileBookmark: Data([0x01]),
            durationSeconds: 60,
            fileSizeBytes: 1_000_000,
            title: "Video A"
        )

        // Level 4: App Default
        XCTAssertEqual(
            state.effectiveAutoThumbnailPrompt(for: .gemini, profile: state.activeProfile, item: item),
            AIThumbnailGenerator.defaultAutoThumbnailPromptScript
        )
        XCTAssertEqual(
            state.effectiveAutoThumbnailPrompt(for: .openAI, profile: state.activeProfile, item: item),
            AIThumbnailGenerator.defaultAutoThumbnailPromptScript
        )

        // Level 3: Global override for Gemini does not affect OpenAI
        state.setGlobalAutoThumbnailPrompt("GLOBAL_GEMINI_PROMPT", for: .gemini)
        XCTAssertEqual(
            state.effectiveAutoThumbnailPrompt(for: .gemini, profile: state.activeProfile, item: item),
            "GLOBAL_GEMINI_PROMPT"
        )
        XCTAssertEqual(
            state.effectiveAutoThumbnailPrompt(for: .openAI, profile: state.activeProfile, item: item),
            AIThumbnailGenerator.defaultAutoThumbnailPromptScript
        )

        // Level 2: Profile override beats Global for Gemini, still leaves OpenAI at default
        state.setProfileAutoThumbnailPrompt("PROFILE_GEMINI_PROMPT", for: .gemini)
        XCTAssertEqual(
            state.effectiveAutoThumbnailPrompt(for: .gemini, profile: state.activeProfile, item: item),
            "PROFILE_GEMINI_PROMPT"
        )
        XCTAssertEqual(
            state.effectiveAutoThumbnailPrompt(for: .openAI, profile: state.activeProfile, item: item),
            AIThumbnailGenerator.defaultAutoThumbnailPromptScript
        )

        // Level 1: Video override beats Profile & Global
        item.customAutoThumbnailPrompts = [
            AIImageProvider.gemini.rawValue: "VIDEO_GEMINI_PROMPT",
            AIImageProvider.openAI.rawValue: "VIDEO_OPENAI_PROMPT"
        ]
        XCTAssertEqual(
            state.effectiveAutoThumbnailPrompt(for: .gemini, profile: state.activeProfile, item: item),
            "VIDEO_GEMINI_PROMPT"
        )
        XCTAssertEqual(
            state.effectiveAutoThumbnailPrompt(for: .openAI, profile: state.activeProfile, item: item),
            "VIDEO_OPENAI_PROMPT"
        )

        // 3. Codable round-trip for Profile.autoThumbnailPrompts and UploadQueueItem.customAutoThumbnailPrompts
        let decodedProfile = try JSONDecoder().decode(Profile.self, from: JSONEncoder().encode(state.activeProfile))
        XCTAssertEqual(decodedProfile.autoThumbnailPrompts[AIImageProvider.gemini.rawValue], "PROFILE_GEMINI_PROMPT")
        let decodedItem = try JSONDecoder().decode(UploadQueueItem.self, from: JSONEncoder().encode(item))
        XCTAssertEqual(decodedItem.customAutoThumbnailPrompts?[AIImageProvider.gemini.rawValue], "VIDEO_GEMINI_PROMPT")
        XCTAssertEqual(decodedItem.customAutoThumbnailPrompts?[AIImageProvider.openAI.rawValue], "VIDEO_OPENAI_PROMPT")
    }

    @MainActor
    func testBuild48SceneRenameMultiDeleteAndTransitionsPanel() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CamSlammBuild48Tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = AppState(store: JSONStore(baseDirectory: tempDir), startHardware: false)
        state.createEmptyScene()
        state.createEmptyScene()
        XCTAssertEqual(state.activeProfile.scenes.count, 3)

        let scene1 = state.activeProfile.scenes[0]
        let scene2 = state.activeProfile.scenes[1]
        let scene3 = state.activeProfile.scenes[2]

        // 1. Unique scene rename validation (empty, case-insensitive duplicate, 128-char clamp, undo)
        XCTAssertEqual(state.renameScene(id: scene2.id, newName: "   "), .empty)
        XCTAssertEqual(state.renameScene(id: scene2.id, newName: scene1.name.uppercased()), .duplicate)
        XCTAssertEqual(state.activeProfile.scenes[1].name, scene2.name)

        let overlong = String(repeating: "S", count: 150)
        let renamed = state.renameScene(id: scene2.id, newName: overlong)
        XCTAssertEqual(renamed, .renamed(String(repeating: "S", count: 128)))
        XCTAssertEqual(state.activeProfile.scenes[1].name.count, 128)

        state.undo()
        XCTAssertEqual(state.activeProfile.scenes[1].name, scene2.name)

        // 2. Multi-scene delete (undoable, always preserves at least 1 scene)
        let deletedCount = state.deleteScenes(ids: [scene1.id, scene2.id, scene3.id])
        XCTAssertEqual(deletedCount, 2)
        XCTAssertEqual(state.activeProfile.scenes.count, 1)
        XCTAssertEqual(state.activeProfile.scenes.first?.id, scene1.id)

        state.undo()
        XCTAssertEqual(state.activeProfile.scenes.count, 3)

        // 3. Scene Transitions registered as a sticky floating panel
        XCTAssertTrue(FloatingPanelManager.shared.isFloatingPanel(CamSlammWindowID.sceneTransitions))
        state.sceneTransitionsPanelSceneID = scene2.id
        XCTAssertEqual(state.sceneTransitionsPanelSceneID, scene2.id)
    }

    @MainActor
    func testBuild50AppUpdateCheckerVersionComparisonAndParsing() throws {
        // 1. Semantic version comparison
        XCTAssertTrue(AppUpdateChecker.isVersion("0.1.2", newerThan: "0.1.1"))
        XCTAssertTrue(AppUpdateChecker.isVersion("0.2.0", newerThan: "0.1.9"))
        XCTAssertTrue(AppUpdateChecker.isVersion("1.0", newerThan: "0.9.9"))
        XCTAssertTrue(AppUpdateChecker.isVersion("0.1.1.1", newerThan: "0.1.1"))
        XCTAssertFalse(AppUpdateChecker.isVersion("0.1.1", newerThan: "0.1.1"))
        XCTAssertFalse(AppUpdateChecker.isVersion("0.1.0", newerThan: "0.1.1"))

        // 2. iTunes Lookup API JSON parsing
        let json = """
        {
          "resultCount": 1,
          "results": [
            {
              "version": "0.2.0",
              "trackId": 6740001234,
              "releaseNotes": "New sticky panels & performance improvements.",
              "trackViewUrl": "https://apps.apple.com/us/app/camslamm/id6740001234"
            }
          ]
        }
        """.data(using: .utf8)!
        let info = try XCTUnwrap(AppUpdateChecker.parseLookupResponse(json))
        XCTAssertEqual(info.version, "0.2.0")
        XCTAssertEqual(info.trackId, 6740001234)
        XCTAssertEqual(info.releaseNotes, "New sticky panels & performance improvements.")

        // 3. App Store macappstore:// URL generation
        let storeURL = AppUpdateChecker.appStoreURL(forTrackID: info.trackId, fallback: info.trackViewUrl)
        XCTAssertEqual(storeURL.absoluteString, "macappstore://apps.apple.com/app/id6740001234")

        // Empty results returns nil cleanly
        let emptyJSON = #"{"resultCount":0,"results":[]}"#.data(using: .utf8)!
        XCTAssertNil(try AppUpdateChecker.parseLookupResponse(emptyJSON))
    }

    @MainActor
    func testBuild51DefaultProfileNaming() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CamSlammBuild51Tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = AppState(store: JSONStore(baseDirectory: tempDir), startHardware: false)
        let created = state.createProfile(name: "")
        XCTAssertEqual(created.name, "Profile \(state.profiles.count)")
    }

    @MainActor
    func testBuild52StillPhotoDefaultFilename() {
        XCTAssertEqual(
            AppState.stillPhotoDefaultFilename(forProfileName: "Man Free World"),
            "CamSlamm_Frame_Man_Free_World.png"
        )
        XCTAssertEqual(
            AppState.stillPhotoDefaultFilename(forProfileName: "   "),
            "CamSlamm_Frame.png"
        )
    }

    @MainActor
    func testBuild53BlankColorAndSourceModeBehavior() throws {
        // 1. Opaque hex normalization strips alpha and uppercases
        XCTAssertEqual(AppState.normalizedOpaqueHex("#1a2b3c80"), "#1A2B3C")
        XCTAssertEqual(AppState.normalizedOpaqueHex("ff00aa"), "#FF00AA")
        XCTAssertEqual(AppState.normalizedOpaqueHex("bad"), "#000000")

        // 2. Scene.blankColorHex Codable round-trip
        let scene = Scene(name: "Blank Scene", sourceMode: .blank, blankColorHex: "#112233")
        let decoded = try JSONDecoder().decode(Scene.self, from: JSONEncoder().encode(scene))
        XCTAssertEqual(decoded.blankColorHex, "#112233")

        // 3. AppState.setBlankColorHex updates editable scene + supports undo; leaving Composite clears selection
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CamSlammBuild53Tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = AppState(store: JSONStore(baseDirectory: tempDir), startHardware: false)
        XCTAssertEqual(state.editableScene.blankColorHex, "#000000")

        state.setSourceMode(.videoFile)
        state.addShapeOverlay(scope: .scene, shapeKind: .rectangle)
        XCTAssertFalse(state.selectedLayerIDs.isEmpty)

        state.setSourceMode(.blank)
        XCTAssertTrue(state.selectedLayerIDs.isEmpty)

        state.setBlankColorHex("#224466", recordUndo: true)
        XCTAssertEqual(state.editableScene.blankColorHex, "#224466")

        state.undo()
        XCTAssertEqual(state.editableScene.blankColorHex, "#000000")
    }

    @MainActor
    func testBuild54LayerDropShadowModelAndStickyPanel() throws {
        // 1. SourceType.supportsLayerDropShadow: true for all non-text layers, false for text
        XCTAssertTrue(SourceType.camera(deviceID: "cam-1").supportsLayerDropShadow)
        XCTAssertTrue(SourceType.screenShare(displayHint: nil).supportsLayerDropShadow)
        XCTAssertTrue(SourceType.image(bookmark: Data()).supportsLayerDropShadow)
        XCTAssertTrue(SourceType.video(bookmark: Data(), options: VideoPlaybackOptions()).supportsLayerDropShadow)
        XCTAssertTrue(SourceType.shape(fillColorHex: "#FFFFFF").supportsLayerDropShadow)
        XCTAssertFalse(SourceType.text(content: "Hello", style: TextOverlayStyle()).supportsLayerDropShadow)

        // 2. LayerDropShadowConfig Codable round-trip on VideoLayer
        let shadow = LayerDropShadowConfig(
            isEnabled: true,
            colorHex: "#112233",
            angle: 135,
            blurRadius: 24,
            offset: 12,
            intensity: 150
        )
        let layer = VideoLayer(name: "Shape 1", sourceType: .shape(fillColorHex: "#FF0000"), dropShadow: shadow)
        let decoded = try JSONDecoder().decode(VideoLayer.self, from: JSONEncoder().encode(layer))
        XCTAssertEqual(decoded.dropShadow, shadow)

        // 3. Sticky Drop Shadow panel registered in FloatingPanelManager
        XCTAssertTrue(FloatingPanelManager.shared.isFloatingPanel(CamSlammWindowID.dropShadowSettings))
    }

    @MainActor
    func testBuild55LayerTransitionsCubicBezierCompletionAndStickyPanel() throws {
        // 1. All 6 TransitionEasing cubic-bezier curves: boundaries, shape, and Overshoot > 1.0 mid-curve
        XCTAssertEqual(TransitionEasing.allCases.count, 6)
        for easing in TransitionEasing.allCases {
            XCTAssertEqual(easing.evaluate(0.0), 0.0, accuracy: 1e-6)
            XCTAssertEqual(easing.evaluate(1.0), 1.0, accuracy: 1e-6)
        }
        XCTAssertEqual(TransitionEasing.linear.evaluate(0.5), 0.5, accuracy: 1e-6)
        XCTAssertGreaterThan(TransitionEasing.ease.evaluate(0.5), 0.5)
        XCTAssertGreaterThan(TransitionEasing.easeOut.evaluate(0.5), 0.5)
        XCTAssertLessThan(TransitionEasing.easeIn.evaluate(0.5), 0.5)
        XCTAssertEqual(TransitionEasing.easeInOut.evaluate(0.5), 0.5, accuracy: 1e-6)
        XCTAssertGreaterThan(TransitionEasing.overshoot.evaluate(0.55), 1.0)
        XCTAssertEqual(TransitionEasing.overshoot.evaluate(1.0), 1.0, accuracy: 1e-6)

        // 2. Overshoot Slide translation is NOT clamped to 0...1, whereas Fade opacity IS clamped to 0...1
        let overshootSlideIn = LayerTransition.slide(edge: .left, duration: 1.0, easing: .overshoot)
        let slideMid = LayerAnimationState.previewTransform(for: overshootSlideIn, phase: .in, rawProgress: 0.55)
        XCTAssertGreaterThan(slideMid.normalizedTranslation.dx, 0.0, "Slide In From Left with Overshoot should pass target (> 0)")
        XCTAssertEqual(slideMid.alphaMultiplier, 1.0, accuracy: 1e-6)

        let overshootFadeIn = LayerTransition.fade(duration: 1.0, easing: .overshoot)
        let fadeMid = LayerAnimationState.previewTransform(for: overshootFadeIn, phase: .in, rawProgress: 0.55)
        XCTAssertLessThanOrEqual(fadeMid.alphaMultiplier, 1.0)
        XCTAssertGreaterThanOrEqual(fadeMid.alphaMultiplier, 0.0)

        // 3. SS.ss duration formatting, parsing, clamping, and stepping
        XCTAssertEqual(LayerTransition.formatDuration(0.0), "0.00")
        XCTAssertEqual(LayerTransition.formatDuration(1.25), "1.25")
        XCTAssertEqual(LayerTransition.formatDuration(75.0), "60.00")
        XCTAssertEqual(LayerTransition.parseDuration("2.5s"), 2.5)
        XCTAssertEqual(LayerTransition.stepDuration(0.50, up: true, shiftHeld: false), 0.60)
        XCTAssertEqual(LayerTransition.stepDuration(0.50, up: true, shiftHeld: true), 1.50)

        // 4. Backward-compatible Codable round-trip on LayerTransition and VideoLayer
        let enter = LayerTransition.slide(edge: .bottom, duration: 0.75, easing: .overshoot)
        let exit = LayerTransition.fade(duration: 0.45, easing: .ease)
        let layer = VideoLayer(
            name: "Car Overlay 1",
            sourceType: .shape(fillColorHex: "#1E88E5"),
            enterTransition: enter,
            exitTransition: exit
        )
        let decodedLayer = try JSONDecoder().decode(VideoLayer.self, from: JSONEncoder().encode(layer))
        XCTAssertEqual(decodedLayer.enterTransition, enter)
        XCTAssertEqual(decodedLayer.exitTransition, exit)
        XCTAssertTrue(decodedLayer.hasActiveTransition)

        // Legacy string-encoded TransitionEasing remains decodable
        let legacyEasing = try JSONDecoder().decode(TransitionEasing.self, from: Data("\"easeInOut\"".utf8))
        XCTAssertEqual(legacyEasing, .easeInOut)

        // 5. LayerAnimationTracker completion callback fires on In and Out completion (for Build 57 Layer Actions)
        let tracker = LayerAnimationTracker()
        let recordedEvents = OSAllocatedUnfairLock<[LayerTransitionCompletionEvent]>(initialState: [])
        tracker.setOnTransitionCompleted { event in
            recordedEvents.withLock { $0.append(event) }
        }

        var animLayer = VideoLayer(
            name: "Animated Layer",
            sourceType: .shape(fillColorHex: "#FFFFFF"),
            isVisible: false,
            enterTransition: .slide(edge: .left, duration: 0.5, easing: .overshoot),
            exitTransition: .fade(duration: 0.4, easing: .easeOut)
        )
        _ = tracker.evaluate(layer: animLayer, at: 0.0)
        animLayer.isVisible = true
        _ = tracker.evaluate(layer: animLayer, at: 1.0) // start In
        _ = tracker.evaluate(layer: animLayer, at: 1.25) // mid In
        _ = tracker.evaluate(layer: animLayer, at: 1.6) // finish In

        animLayer.isVisible = false
        _ = tracker.evaluate(layer: animLayer, at: 2.0) // start Out
        _ = tracker.evaluate(layer: animLayer, at: 2.5) // finish Out

        let events = recordedEvents.withLock { $0 }
        XCTAssertEqual(events, [
            LayerTransitionCompletionEvent(layerID: animLayer.id, phase: .in),
            LayerTransitionCompletionEvent(layerID: animLayer.id, phase: .out)
        ])

        // 6. Sticky Layer Transitions panel registered in FloatingPanelManager
        XCTAssertTrue(FloatingPanelManager.shared.isFloatingPanel(CamSlammWindowID.layerTransitions))
    }

    @MainActor
    func testBuild56CustomCubicBezierGlobalPresetsAndFileIO() throws {
        // 1. Custom curve displayName formatting, clamping, overshoot & anticipation evaluation
        let customCurve = CubicBezierCurve(x1: 0.25, y1: -0.40, x2: 0.65, y2: 1.65)
        let customEasing = TransitionEasing.custom(customCurve)
        XCTAssertEqual(customEasing.displayName, "Custom - Cubic-Bezier (0.25, -0.40, 0.65, 1.65)")
        XCTAssertEqual(customEasing.evaluate(0.0), 0.0, accuracy: 1e-6)
        XCTAssertEqual(customEasing.evaluate(1.0), 1.0, accuracy: 1e-6)
        XCTAssertLessThan(customEasing.evaluate(0.15), 0.0, "Negative y1 should produce anticipation (< 0.0)")
        XCTAssertGreaterThan(customEasing.evaluate(0.75), 1.0, "y2 > 1.0 should produce overshoot (> 1.0)")

        // Clamping bounds: x in [0, 1], y in [-1, 2]
        let clamped = CubicBezierCurve(x1: -0.5, y1: -2.5, x2: 1.8, y2: 3.5)
        XCTAssertEqual(clamped, CubicBezierCurve(x1: 0.0, y1: -1.0, x2: 1.0, y2: 2.0))

        // CSS parsing and coordinate stepping
        XCTAssertEqual(
            CubicBezierCurve.parseCSSString("cubic-bezier(0.34, 1.56, 0.64, 1.00)"),
            CubicBezierCurve(x1: 0.34, y1: 1.56, x2: 0.64, y2: 1.0)
        )
        XCTAssertEqual(CubicBezierCurve.stepCoordinate(0.50, up: true, shiftHeld: false, isX: true), 0.51)
        XCTAssertEqual(CubicBezierCurve.stepCoordinate(0.50, up: true, shiftHeld: true, isX: false), 0.60)

        // 2. Backward-compatible Codable round-trip (built-in strings + custom object on VideoLayer)
        let legacyBuiltIn = try JSONDecoder().decode(TransitionEasing.self, from: Data("\"overshoot\"".utf8))
        XCTAssertEqual(legacyBuiltIn, .overshoot)
        let reencodedBuiltIn = String(data: try JSONEncoder().encode(TransitionEasing.easeOut), encoding: .utf8)
        XCTAssertEqual(reencodedBuiltIn, "\"easeOut\"")

        let customSlide = LayerTransition.slide(edge: .right, duration: 0.85, easing: customEasing)
        let layer = VideoLayer(
            name: "Custom Curve Layer",
            sourceType: .shape(fillColorHex: "#1E88E5"),
            enterTransition: customSlide,
            exitTransition: .none
        )
        let decodedLayer = try JSONDecoder().decode(VideoLayer.self, from: JSONEncoder().encode(layer))
        XCTAssertEqual(decodedLayer.enterTransition, customSlide)
        XCTAssertEqual(decodedLayer.enterTransition.easing, customEasing)

        // 3. Global TransitionCurvePreset persistence, unique naming, rename, delete across AppState instances
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CamSlammBuild56Tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let suiteName = "com.camslamm.tests.build56.\(UUID().uuidString)"
        let testDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { testDefaults.removePersistentDomain(forName: suiteName) }

        let state1 = AppState(store: JSONStore(baseDirectory: tempDir), defaults: testDefaults, startHardware: false)
        XCTAssertTrue(state1.transitionCurvePresets.isEmpty)

        // Empty and built-in name collisions are rejected
        XCTAssertThrowsError(try state1.saveTransitionCurvePreset(name: "   ", curve: customCurve)) { err in
            XCTAssertEqual(err as? TransitionCurvePresetError, .emptyName)
        }
        XCTAssertThrowsError(try state1.saveTransitionCurvePreset(name: "linear", curve: customCurve)) { err in
            XCTAssertEqual(err as? TransitionCurvePresetError, .duplicateName("linear"))
        }

        // Save, duplicate check, match, rename
        let saved = try state1.saveTransitionCurvePreset(name: "Snappy Bounce", curve: customCurve)
        XCTAssertEqual(state1.transitionCurvePresets.count, 1)
        XCTAssertEqual(state1.matchingTransitionCurvePreset(for: customEasing)?.id, saved.id)

        XCTAssertThrowsError(try state1.saveTransitionCurvePreset(name: "snappy bounce", curve: customCurve)) { err in
            XCTAssertEqual(err as? TransitionCurvePresetError, .duplicateName("snappy bounce"))
        }

        let renamed = try state1.renameTransitionCurvePreset(id: saved.id, newName: "Elastic Pop")
        XCTAssertEqual(renamed.name, "Elastic Pop")

        // Verify global persistence in a fresh AppState instance
        let state2 = AppState(store: JSONStore(baseDirectory: tempDir), defaults: testDefaults, startHardware: false)
        XCTAssertEqual(state2.transitionCurvePresets.count, 1)
        XCTAssertEqual(state2.transitionCurvePresets.first?.name, "Elastic Pop")
        XCTAssertEqual(state2.transitionCurvePresets.first?.curve, customCurve)

        // 4. .camslammcurve file export & import + CSS text fallback + invalid file rejection
        let curveFileURL = tempDir.appendingPathComponent("ElasticPop.\(TransitionCurvePresetFile.fileExtension)")
        try state2.exportTransitionCurveFile(name: "Elastic Pop", curve: customCurve, to: curveFileURL)
        let imported = try state2.importTransitionCurveFile(from: curveFileURL)
        XCTAssertEqual(imported.name, "Elastic Pop")
        XCTAssertEqual(imported.curve, customCurve)

        let cssFileURL = tempDir.appendingPathComponent("Springy.txt")
        try Data("cubic-bezier(0.34, 1.56, 0.64, 1.00)".utf8).write(to: cssFileURL)
        let importedCSS = try state2.importTransitionCurveFile(from: cssFileURL)
        XCTAssertEqual(importedCSS.name, "Springy")
        XCTAssertEqual(importedCSS.curve, TransitionEasing.overshoot.controlPoints)

        let badFileURL = tempDir.appendingPathComponent("Broken.camslammcurve")
        try Data("not valid curve data".utf8).write(to: badFileURL)
        XCTAssertThrowsError(try state2.importTransitionCurveFile(from: badFileURL)) { err in
            XCTAssertEqual(err as? TransitionCurvePresetError, .invalidCurveFile)
        }

        // Delete persists globally
        state2.deleteTransitionCurvePreset(id: saved.id)
        XCTAssertTrue(state2.transitionCurvePresets.isEmpty)
        let state3 = AppState(store: JSONStore(baseDirectory: tempDir), defaults: testDefaults, startHardware: false)
        XCTAssertTrue(state3.transitionCurvePresets.isEmpty)
    }

    @MainActor
    func testBuild57LayerActionsEngineLoopProtectionStopAllAndStickyPanel() throws {
        // 1. LayerActionConfig Codable round-trip & missing-transition detection
        let targetLayerID = UUID()
        let targetSceneID = UUID()
        let cfg = LayerActionConfig(
            triggerOnOptionClick: true,
            eventTrigger: .atEndOfInTransition,
            action: .optionClickLayer(targetLayerID: targetLayerID)
        )
        let decodedCfg = try JSONDecoder().decode(LayerActionConfig.self, from: JSONEncoder().encode(cfg))
        XCTAssertEqual(decodedCfg, cfg)
        XCTAssertTrue(decodedCfg.isConfigured)

        var missingTransLayer = VideoLayer(
            name: "Trigger Layer",
            sourceType: .shape(fillColorHex: "#FFFFFF"),
            enterTransition: .none,
            exitTransition: .none,
            actionConfig: cfg
        )
        XCTAssertTrue(missingTransLayer.hasMissingTransitionForAction)
        missingTransLayer.enterTransition = .fade(duration: 0.3, easing: .easeOut)
        XCTAssertFalse(missingTransLayer.hasMissingTransitionForAction)

        let goToSceneCfg = LayerActionConfig(
            triggerOnOptionClick: false,
            eventTrigger: .afterSceneOpened,
            action: .goToScene(targetSceneID: targetSceneID)
        )
        let encodedLayer = try JSONEncoder().encode(
            VideoLayer(name: "Scene Jump", sourceType: .shape(fillColorHex: "#000000"), actionConfig: goToSceneCfg)
        )
        let decodedLayer = try JSONDecoder().decode(VideoLayer.self, from: encodedLayer)
        XCTAssertEqual(decodedLayer.actionConfig, goToSceneCfg)

        // 2. AppState setup with 3 scenes for boundary, rename resilience, hide/show, loop protection & Stop All tests
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CamSlammBuild57Tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = AppState(store: JSONStore(baseDirectory: tempDir), startHardware: false)
        let scene1ID = state.editableScene.id
        state.createEmptyScene()
        let scene2ID = state.editableScene.id
        state.createEmptyScene()
        let scene3ID = state.editableScene.id

        // Start on Scene 1 (top of list)
        state.selectScene(try XCTUnwrap(state.activeProfile.scenes.first(where: { $0.id == scene1ID })))
        state.setSourceMode(.videoFile)

        // Add Layer A & Layer B to Scene 1
        state.addShapeOverlay(scope: .scene, shapeKind: .rectangle)
        let layerAID = try XCTUnwrap(state.editableScene.layers.last?.id)
        state.addShapeOverlay(scope: .scene, shapeKind: .circle)
        let layerBID = try XCTUnwrap(state.editableScene.layers.last?.id)

        // Configure Layer A -> Go to Scene 2 (by UUID), then rename Scene 2 & Layer B -> UUID links preserved!
        var layerA = try XCTUnwrap(state.layer(withID: layerAID, scope: .scene))
        layerA.actionConfig = LayerActionConfig(
            triggerOnOptionClick: true,
            eventTrigger: .none,
            action: .goToScene(targetSceneID: scene2ID)
        )
        state.updateLayer(layerA, scope: .scene, persist: true)

        XCTAssertEqual(state.renameScene(id: scene2ID, newName: "Renamed Scene Two"), .renamed("Renamed Scene Two"))
        XCTAssertEqual(state.renameLayer(id: layerBID, scope: .scene, newName: "Renamed Circle"), .renamed("Renamed Circle"))

        state.executeLayerAction(for: layerAID, scope: .scene)
        XCTAssertEqual(state.editableScene.id, scene2ID)
        XCTAssertEqual(state.editableScene.name, "Renamed Scene Two")

        // 3. Go to Previous / Next Scene boundary no-ops (top & bottom of scene list)
        state.selectScene(try XCTUnwrap(state.activeProfile.scenes.first(where: { $0.id == scene1ID })))
        layerA = try XCTUnwrap(state.layer(withID: layerAID, scope: .scene))
        layerA.actionConfig = LayerActionConfig(triggerOnOptionClick: true, action: .goToPreviousScene)
        state.updateLayer(layerA, scope: .scene, persist: true)
        state.executeLayerAction(for: layerAID, scope: .scene)
        XCTAssertEqual(state.editableScene.id, scene1ID, "Go to Previous Scene at top of list must be a no-op")

        layerA.actionConfig = LayerActionConfig(triggerOnOptionClick: true, action: .goToNextScene)
        state.updateLayer(layerA, scope: .scene, persist: true)
        state.executeLayerAction(for: layerAID, scope: .scene)
        XCTAssertEqual(state.editableScene.id, scene2ID)

        // Move to Scene 3 (bottom of list) and verify Go to Next Scene is a no-op
        state.selectScene(try XCTUnwrap(state.activeProfile.scenes.first(where: { $0.id == scene3ID })))
        state.setSourceMode(.videoFile)
        state.addShapeOverlay(scope: .scene, shapeKind: .rectangle)
        let bottomLayerID = try XCTUnwrap(state.editableScene.layers.last?.id)
        var bottomLayer = try XCTUnwrap(state.layer(withID: bottomLayerID, scope: .scene))
        bottomLayer.actionConfig = LayerActionConfig(triggerOnOptionClick: true, action: .goToNextScene)
        state.updateLayer(bottomLayer, scope: .scene, persist: true)
        state.executeLayerAction(for: bottomLayerID, scope: .scene)
        XCTAssertEqual(state.editableScene.id, scene3ID, "Go to Next Scene at bottom of list must be a no-op")

        // 4. Hide / Show layer semantics & Cyclic optionClickLayer loop protection on Scene 1
        state.selectScene(try XCTUnwrap(state.activeProfile.scenes.first(where: { $0.id == scene1ID })))
        layerA = try XCTUnwrap(state.layer(withID: layerAID, scope: .scene))
        var layerB = try XCTUnwrap(state.layer(withID: layerBID, scope: .scene))
        XCTAssertTrue(layerB.isVisible)

        layerA.actionConfig = LayerActionConfig(triggerOnOptionClick: true, action: .hideLayer(targetLayerID: layerBID))
        state.updateLayer(layerA, scope: .scene, persist: true)
        state.executeLayerAction(for: layerAID, scope: .scene)
        XCTAssertEqual(state.layer(withID: layerBID, scope: .scene)?.isVisible, false)

        layerA.actionConfig = LayerActionConfig(triggerOnOptionClick: true, action: .showLayer(targetLayerID: layerBID))
        state.updateLayer(layerA, scope: .scene, persist: true)
        state.executeLayerAction(for: layerAID, scope: .scene)
        XCTAssertEqual(state.layer(withID: layerBID, scope: .scene)?.isVisible, true)

        // Cyclic Option-Click chain: A -> B -> A must terminate cleanly without infinite recursion
        layerA = try XCTUnwrap(state.layer(withID: layerAID, scope: .scene))
        layerB = try XCTUnwrap(state.layer(withID: layerBID, scope: .scene))
        layerA.actionConfig = LayerActionConfig(triggerOnOptionClick: true, action: .optionClickLayer(targetLayerID: layerBID))
        layerB.actionConfig = LayerActionConfig(triggerOnOptionClick: true, action: .optionClickLayer(targetLayerID: layerAID))
        state.updateLayer(layerA, scope: .scene, persist: true)
        state.updateLayer(layerB, scope: .scene, persist: true)

        let countBeforeCycle = state.executedLayerActionLog.count
        state.executeLayerAction(for: layerAID, scope: .scene)
        XCTAssertEqual(state.executedLayerActionLog.count - countBeforeCycle, 2, "Cyclic A -> B -> A chain should stop cleanly after visiting each once")

        // 5. stopAllActionsAndTransitions() cancels active cross-dissolve & pending delayed scene actions
        var scene1 = try XCTUnwrap(state.activeProfile.scenes.first(where: { $0.id == scene1ID }))
        scene1.outTransition = SceneTransitionConfig(kind: .fade, exactDurationSeconds: 5.0)
        state.setSceneTransitions(id: scene1ID, inTransition: .none, outTransition: scene1.outTransition)

        var scene2 = try XCTUnwrap(state.activeProfile.scenes.first(where: { $0.id == scene2ID }))
        scene2.layers = [
            VideoLayer(
                name: "Delayed Scene Opener",
                sourceType: .shape(fillColorHex: "#FFFFFF"),
                actionConfig: LayerActionConfig(eventTrigger: .afterSceneOpened, action: .goToNextScene)
            )
        ]
        var prof = state.activeProfile
        if let idx = prof.scenes.firstIndex(where: { $0.id == scene2ID }) {
            prof.scenes[idx] = scene2
        }
        state.activeProfile = prof

        state.selectScene(scene2)
        XCTAssertNotNil(state.presentation.activeCrossDissolve)
        XCTAssertTrue(state.hasPendingLayerActions)

        state.stopAllActionsAndTransitions()
        XCTAssertNil(state.presentation.activeCrossDissolve)
        XCTAssertFalse(state.hasPendingLayerActions)

        // 6. Sticky Layer Actions panel registered in FloatingPanelManager
        XCTAssertTrue(FloatingPanelManager.shared.isFloatingPanel(CamSlammWindowID.layerActions))
    }

    @MainActor
    func testBuild58ScrubbableTransitionPreviewAndPanelVisibility() {
        // 1. Scrubbing LayerTransition previewTransform across 0.0 -> 1.0 (both In and Out, Fade and Slide)
        let fadeIn = LayerTransition.fade(duration: 1.0, easing: .linear)
        XCTAssertEqual(LayerAnimationState.previewTransform(for: fadeIn, phase: .in, rawProgress: 0.0).alphaMultiplier, 0.0, accuracy: 1e-6)
        XCTAssertEqual(LayerAnimationState.previewTransform(for: fadeIn, phase: .in, rawProgress: 0.25).alphaMultiplier, 0.25, accuracy: 1e-6)
        XCTAssertEqual(LayerAnimationState.previewTransform(for: fadeIn, phase: .in, rawProgress: 0.50).alphaMultiplier, 0.50, accuracy: 1e-6)
        XCTAssertEqual(LayerAnimationState.previewTransform(for: fadeIn, phase: .in, rawProgress: 1.0).alphaMultiplier, 1.0, accuracy: 1e-6)

        let slideOutRight = LayerTransition.slide(edge: .right, duration: 1.0, easing: .linear)
        XCTAssertEqual(LayerAnimationState.previewTransform(for: slideOutRight, phase: .out, rawProgress: 0.0).normalizedTranslation.dx, 0.0, accuracy: 1e-6)
        XCTAssertEqual(LayerAnimationState.previewTransform(for: slideOutRight, phase: .out, rawProgress: 0.5).normalizedTranslation.dx, 0.5, accuracy: 1e-6)
        XCTAssertEqual(LayerAnimationState.previewTransform(for: slideOutRight, phase: .out, rawProgress: 1.0).normalizedTranslation.dx, 1.0, accuracy: 1e-6)

        // 2. Scrubbing SceneTransitionTransform across 0.0 -> 1.0
        let size = CGSize(width: 320, height: 180)
        let sceneStart = SceneTransitionTransform.evaluate(kind: .slideLeft, phase: .in, progress: 0.0, size: size, yAxisPointsUp: false)
        let sceneMid = SceneTransitionTransform.evaluate(kind: .slideLeft, phase: .in, progress: 0.5, size: size, yAxisPointsUp: false)
        let sceneEnd = SceneTransitionTransform.evaluate(kind: .slideLeft, phase: .in, progress: 1.0, size: size, yAxisPointsUp: false)
        XCTAssertEqual(sceneStart.offsetX, 320, accuracy: 1e-6)
        XCTAssertEqual(sceneMid.offsetX, 160, accuracy: 1e-6)
        XCTAssertEqual(sceneEnd.offsetX, 0, accuracy: 1e-6)

        // 3. FloatingPanelManager.isPanelVisible returns false for unopened panels
        XCTAssertFalse(FloatingPanelManager.shared.isPanelVisible(CamSlammWindowID.layerTransitions))
        XCTAssertFalse(FloatingPanelManager.shared.isPanelVisible(CamSlammWindowID.layerActions))
        XCTAssertFalse(FloatingPanelManager.shared.isPanelVisible(CamSlammWindowID.sceneTransitions))
    }

    @MainActor
    func testBuild59CompositorPerformanceCachingAndIdleSkip() throws {
        // 1. CompositorEngine shares a single Metal CIContext across live and preview compositors
        let cameraStore = LatestFrameStore<String, SendablePixelBuffer>()
        let screenStore = LatestFrameStore<String, SendablePixelBuffer>()
        let imageLoader = ImageLayerLoader()
        let videoLoader = VideoLayerLoader()
        let engine = CompositorEngine(
            cameraFrameStore: cameraStore,
            screenFrameStore: screenStore,
            imageLoader: imageLoader,
            videoLoader: videoLoader
        )
        XCTAssertTrue(
            engine.liveCompositor.sharedContext === engine.previewCompositor.sharedContext,
            "liveCompositor and previewCompositor must share a single Metal CIContext"
        )

        // 2. SceneCompositor static layer rasterization cache hits on unchanged static layers and invalidates on edits
        let compositor = SceneCompositor(sharedContext: engine.sharedContext)
        compositor.clearStaticLayerCaches()

        var shapeLayer = VideoLayer(
            name: "Cached Circle",
            sourceType: .shape(fillColorHex: "#3366FF"),
            frame: CGRect(x: 0.1, y: 0.1, width: 0.25, height: 0.25),
            cornerRadius: 16,
            borderWidth: 4,
            borderColorHex: "#FFFFFF",
            shapeKind: .circle,
            dropShadow: LayerDropShadowConfig(isEnabled: true, colorHex: "#000000", angle: 45, blurRadius: 12, offset: 8, intensity: 80)
        )
        let textLayer = VideoLayer(
            name: "Cached Title",
            sourceType: .text(content: "Build 59 Fast", style: TextOverlayStyle()),
            frame: CGRect(x: 0.4, y: 0.2, width: 0.4, height: 0.15)
        )
        var staticScene = Scene(name: "Static Composite", sourceMode: .videoFile, layers: [shapeLayer, textLayer])

        _ = try compositor.renderFrame(
            scene: staticScene,
            globalLayers: [],
            resolution: .fhd1080p60,
            input: CompositorFrameInput(elapsedTime: 0.0)
        )
        let statsAfterFirst = compositor.staticLayerCacheStats
        XCTAssertEqual(statsAfterFirst.misses, 2)
        XCTAssertEqual(statsAfterFirst.hits, 0)
        XCTAssertEqual(statsAfterFirst.entryCount, 2)

        // Repeated render hits cache for both static layers
        _ = try compositor.renderFrame(
            scene: staticScene,
            globalLayers: [],
            resolution: .fhd1080p60,
            input: CompositorFrameInput(elapsedTime: 0.1)
        )
        let statsAfterSecond = compositor.staticLayerCacheStats
        XCTAssertEqual(statsAfterSecond.misses, 2)
        XCTAssertEqual(statsAfterSecond.hits, 2)

        // Changing opacity still hits the pre-rendered static layer cache (alpha is applied post-cache)
        shapeLayer.opacity = 0.5
        staticScene.layers = [shapeLayer, textLayer]
        _ = try compositor.renderFrame(
            scene: staticScene,
            globalLayers: [],
            resolution: .fhd1080p60,
            input: CompositorFrameInput(elapsedTime: 0.2)
        )
        let statsAfterOpacity = compositor.staticLayerCacheStats
        XCTAssertEqual(statsAfterOpacity.misses, 2)
        XCTAssertEqual(statsAfterOpacity.hits, 4)

        // Editing frame invalidates only that layer and replaces its entry without growing cache size
        shapeLayer.frame = CGRect(x: 0.2, y: 0.15, width: 0.25, height: 0.25)
        staticScene.layers = [shapeLayer, textLayer]
        _ = try compositor.renderFrame(
            scene: staticScene,
            globalLayers: [],
            resolution: .fhd1080p60,
            input: CompositorFrameInput(elapsedTime: 0.3)
        )
        let statsAfterMove = compositor.staticLayerCacheStats
        XCTAssertEqual(statsAfterMove.misses, 3)
        XCTAssertEqual(statsAfterMove.hits, 5)
        XCTAssertEqual(statsAfterMove.entryCount, 2)

        // 3. CompositorEngine skips redundant GPU ticks when static & idle, re-renders on edit, and reuses cached buffer when recording
        let liveCallbackCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let previewCallbackCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let lastPreviewFrame = OSAllocatedUnfairLock<SendablePixelBuffer?>(initialState: nil)
        engine.setCallbacks(
            onLiveFrame: { _ in liveCallbackCount.withLock { $0 += 1 } },
            onPreviewFrame: { frame in
                previewCallbackCount.withLock { $0 += 1 }
                lastPreviewFrame.withLock { $0 = frame }
            }
        )

        var oneLayer = VideoLayer(
            name: "Single Static Layer",
            sourceType: .shape(fillColorHex: "#FF5500"),
            frame: CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5),
            enterTransition: .fade(duration: 0.5, easing: .linear),
            exitTransition: .fade(duration: 0.5, easing: .linear)
        )
        var singleLayerScene = Scene(name: "Single Layer", sourceMode: .videoFile, layers: [oneLayer])
        engine.setRecordingActive(false)
        engine.updateRenderPlan(CompositorRenderPlan(liveScene: singleLayerScene, resolution: .fhd1080p60))
        let baseNow = Date().timeIntervalSinceReferenceDate + 10.0

        // Tick 1 renders the static scene once
        engine.renderTick(now: baseNow)
        XCTAssertEqual(engine.performanceMetrics.renderedLiveFrameCount, 1)
        XCTAssertEqual(engine.performanceMetrics.skippedIdleTickCount, 0)
        XCTAssertEqual(previewCallbackCount.withLock { $0 }, 1)

        // Next 5 ticks are static + idle -> 0 GPU re-renders, 5 skipped ticks
        for i in 1...5 {
            engine.renderTick(now: baseNow + Double(i) * 0.016)
        }
        XCTAssertEqual(engine.performanceMetrics.renderedLiveFrameCount, 1)
        XCTAssertEqual(engine.performanceMetrics.skippedIdleTickCount, 5)
        XCTAssertEqual(previewCallbackCount.withLock { $0 }, 1)

        // Editing the layer triggers an immediate fresh render
        oneLayer.frame = CGRect(x: 0.3, y: 0.3, width: 0.4, height: 0.4)
        singleLayerScene.layers = [oneLayer]
        engine.updateRenderPlan(CompositorRenderPlan(liveScene: singleLayerScene, resolution: .fhd1080p60))
        engine.renderTick(now: baseNow + 1.0)
        XCTAssertEqual(engine.performanceMetrics.renderedLiveFrameCount, 2)
        XCTAssertEqual(previewCallbackCount.withLock { $0 }, 2)

        // While recording a static composition, GPU render is skipped but cached CVPixelBuffer is re-emitted to onLiveFrame
        let liveBeforeRecord = liveCallbackCount.withLock { $0 }
        engine.setRecordingActive(true)
        for i in 1...3 {
            engine.renderTick(now: baseNow + 1.0 + Double(i) * 0.016)
        }
        XCTAssertEqual(engine.performanceMetrics.renderedLiveFrameCount, 2)
        XCTAssertEqual(engine.performanceMetrics.reusedStaticLiveFrameCount, 3)
        XCTAssertEqual(liveCallbackCount.withLock { $0 } - liveBeforeRecord, 3)

        // Active layer transition keeps rendering every tick until settled, then resumes idle skip
        engine.setRecordingActive(false)
        oneLayer.isVisible = false
        singleLayerScene.layers = [oneLayer]
        engine.updateRenderPlan(CompositorRenderPlan(liveScene: singleLayerScene, resolution: .fhd1080p60))
        engine.renderTick(now: baseNow + 2.0) // starts 0.5s fade-out -> hasActiveAnimations == true
        XCTAssertTrue(engine.liveCompositor.animationTracker.hasActiveAnimations)
        let rendersAtTransitionStart = engine.performanceMetrics.renderedLiveFrameCount
        engine.renderTick(now: baseNow + 2.25) // mid-transition -> must render
        XCTAssertEqual(engine.performanceMetrics.renderedLiveFrameCount, rendersAtTransitionStart + 1)
        engine.renderTick(now: baseNow + 2.60) // finishes transition -> renders final hidden frame
        XCTAssertFalse(engine.liveCompositor.animationTracker.hasActiveAnimations)
        let rendersAfterTransitionEnd = engine.performanceMetrics.renderedLiveFrameCount
        let skipsBeforeSettle = engine.performanceMetrics.skippedIdleTickCount
        engine.renderTick(now: baseNow + 2.70) // settle frame after dynamic phase
        engine.renderTick(now: baseNow + 2.80) // now cleanly idle-skipped!
        XCTAssertGreaterThan(engine.performanceMetrics.skippedIdleTickCount, skipsBeforeSettle)
        XCTAssertLessThanOrEqual(engine.performanceMetrics.renderedLiveFrameCount, rendersAfterTransitionEnd + 1)

        // Dynamic camera scene renders on every tick without skipping
        let camScene = Scene(name: "Live Cam", sourceMode: .camera, primaryCameraDeviceIDs: ["cam-1"])
        engine.updateRenderPlan(CompositorRenderPlan(liveScene: camScene, resolution: .fhd1080p60))
        let rendersBeforeCam = engine.performanceMetrics.renderedLiveFrameCount
        engine.renderTick(now: baseNow + 3.0)
        engine.renderTick(now: baseNow + 3.016)
        engine.renderTick(now: baseNow + 3.032)
        XCTAssertEqual(engine.performanceMetrics.renderedLiveFrameCount, rendersBeforeCam + 3)

        // 4. LivePreviewSurfaceController presents IOSurface-backed frames cleanly on MainActor
        let surfaceController = LivePreviewSurfaceController()
        let latestBuf = try XCTUnwrap(lastPreviewFrame.withLock { $0 })
        XCTAssertNotNil(CVPixelBufferGetIOSurface(latestBuf.pixelBuffer), "Composited CVPixelBuffer must be IOSurface-backed for zero-copy preview")
        surfaceController.present(latestBuf)
        surfaceController.clear()
    }

    @MainActor
    func testBuild60AppMenusContextMenuAndMultiLayerActions() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CamSlammBuild60Tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = AppState(store: JSONStore(baseDirectory: tempDir), startHardware: false)
        state.setSourceMode(.videoFile)

        // Add 3 layers in Composite mode: A (bottom), B (middle), C (top)
        state.addShapeOverlay(scope: .scene, shapeKind: .rectangle)
        let idA = try XCTUnwrap(state.editableScene.layers.last?.id)
        state.addShapeOverlay(scope: .scene, shapeKind: .rectangle)
        let idB = try XCTUnwrap(state.editableScene.layers.last?.id)
        state.addShapeOverlay(scope: .scene, shapeKind: .rectangle)
        let idC = try XCTUnwrap(state.editableScene.layers.last?.id)

        // Display order is front-to-back: [C, B, A]
        XCTAssertEqual(state.layersInDisplayOrder(scope: .scene).map(\.id), [idC, idB, idA])
        XCTAssertTrue(state.hasCompositeLayerSelection)

        // 1. Multi-layer Move Up / Down & Send to Front / Back
        state.setLayerSelection(ids: [idB, idA], primaryID: idB, anchorID: idB, scope: .scene)
        state.moveSelectedLayersUp()
        XCTAssertEqual(state.layersInDisplayOrder(scope: .scene).map(\.id), [idB, idA, idC])

        state.sendSelectedLayersToBack()
        XCTAssertEqual(state.layersInDisplayOrder(scope: .scene).map(\.id), [idC, idB, idA])

        state.sendSelectedLayersToFront()
        XCTAssertEqual(state.layersInDisplayOrder(scope: .scene).map(\.id), [idB, idA, idC])

        state.moveSelectedLayersDown()
        XCTAssertEqual(state.layersInDisplayOrder(scope: .scene).map(\.id), [idC, idB, idA])

        // 2. Hide Layer works even when locked, and toggleHideSelectedLayers hides then shows
        state.toggleLayerLock(id: idA, scope: .scene)
        XCTAssertEqual(state.layer(withID: idA, scope: .scene)?.isLocked, true)
        state.hideLayers(ids: [idA], scope: .scene)
        XCTAssertEqual(state.layer(withID: idA, scope: .scene)?.isVisible, false, "Hide Layer must hide even locked layers")

        state.setLayerSelection(ids: [idA, idB], primaryID: idA, anchorID: idA, scope: .scene)
        XCTAssertFalse(state.selectedLayersAllHidden)
        state.toggleHideSelectedLayers() // B is still visible -> hides both
        XCTAssertTrue(state.selectedLayersAllHidden)
        XCTAssertEqual(state.layer(withID: idA, scope: .scene)?.isVisible, false)
        XCTAssertEqual(state.layer(withID: idB, scope: .scene)?.isVisible, false)

        state.toggleHideSelectedLayers() // both hidden -> shows both (including locked A)
        XCTAssertFalse(state.selectedLayersAllHidden)
        XCTAssertEqual(state.layer(withID: idA, scope: .scene)?.isVisible, true)
        XCTAssertEqual(state.layer(withID: idB, scope: .scene)?.isVisible, true)

        // 3. Composite-mode gating disables Edit layer actions outside .videoFile mode
        state.setSourceMode(.camera)
        XCTAssertFalse(state.hasCompositeLayerSelection)
        state.setSourceMode(.videoFile)
        state.setLayerSelection(ids: [idA], primaryID: idA, anchorID: idA, scope: .scene)
        XCTAssertTrue(state.hasCompositeLayerSelection)

        // 4. Finish Size handler hook
        var didFinishSize = false
        state.isInSizeMode = true
        state.finishSizeModeHandler = {
            didFinishSize = true
            state.isInSizeMode = false
        }
        state.finishSizeMode()
        XCTAssertTrue(didFinishSize)
        XCTAssertFalse(state.isInSizeMode)

        // 5. Built-in keyboard shortcut conflict table reflects Build 60 remaps
        let cmd = SoundEffectHotkey.commandBit
        let opt = SoundEffectHotkey.optionBit
        let shift = SoundEffectHotkey.shiftBit
        XCTAssertEqual(AppState.builtInHotkeyConflictDescription(keyCode: 17, modifierMask: cmd), "Text Settings Window")
        XCTAssertEqual(AppState.builtInHotkeyConflictDescription(keyCode: 17, modifierMask: shift | cmd), "Transcribe & Draft Metadata")
        XCTAssertEqual(AppState.builtInHotkeyConflictDescription(keyCode: 33, modifierMask: opt | cmd), "Scenes Window")
        XCTAssertEqual(AppState.builtInHotkeyConflictDescription(keyCode: 30, modifierMask: opt | cmd), "Compositing Window")
        XCTAssertEqual(AppState.builtInHotkeyConflictDescription(keyCode: 39, modifierMask: cmd), "Sound Levels Window")
        XCTAssertEqual(AppState.builtInHotkeyConflictDescription(keyCode: 24, modifierMask: cmd), "Sound Effects Window")
        XCTAssertEqual(AppState.builtInHotkeyConflictDescription(keyCode: 33, modifierMask: cmd), "Move Layer Up")
        XCTAssertEqual(AppState.builtInHotkeyConflictDescription(keyCode: 30, modifierMask: cmd), "Move Layer Down")
        XCTAssertEqual(AppState.builtInHotkeyConflictDescription(keyCode: 33, modifierMask: shift | cmd), "Send Layer to Front")
        XCTAssertEqual(AppState.builtInHotkeyConflictDescription(keyCode: 30, modifierMask: shift | cmd), "Send Layer to Back")
        XCTAssertEqual(AppState.builtInHotkeyConflictDescription(keyCode: 4, modifierMask: shift | cmd), "Hide / Show Layer")
    }

    @MainActor
    func testBuild61QueuePerProfilePresetsRenameAndAutoNaming() throws {
        // 1. Collision-free auto-naming per section
        XCTAssertEqual(
            QueuePresetNameGenerator.nextUniqueName(prefix: "AI Thumbnail Prompt", existingNames: []),
            "AI Thumbnail Prompt 1"
        )
        XCTAssertEqual(
            QueuePresetNameGenerator.nextUniqueName(
                prefix: "AI Thumbnail Prompt",
                existingNames: ["ai thumbnail prompt 1", "AI Thumbnail Prompt 2"]
            ),
            "AI Thumbnail Prompt 3"
        )
        XCTAssertEqual(
            QueuePresetNameGenerator.nextUniqueName(
                prefix: "Video Title",
                existingNames: ["Video Title 1", "Video Title 3"]
            ),
            "Video Title 2"
        )

        // 2. Per-profile isolation for all 4 sections (Video Title, AI Thumbnail Prompt, Tags, Video Content Description)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CamSlammBuild61Tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = AppState(store: JSONStore(baseDirectory: tempDir), startHardware: false)
        let profileA = state.activeProfile
        let profileB = state.createProfile(name: "Second Channel")

        // Save one preset per section in Profile A
        let titleA = try state.saveVideoTitlePreset(name: "Video Title 1", titleText: "Episode Title", forProfileID: profileA.id)
        let thumbA = try state.saveThumbnailPreset(name: "AI Thumbnail Prompt 1", promptDescription: "Bold text left", images: [], forProfileID: profileA.id)
        let tagsA = try state.saveVideoTagsPreset(name: "Tags 1", tags: ["swift", "macos"], forProfileID: profileA.id)
        let descA = try state.saveVideoDescriptionPreset(name: "Video Content Description 1", descriptionText: "Welcome back!", forProfileID: profileA.id)

        // Profile B must remain completely isolated and allow saving the exact same names
        let reloadedB = try XCTUnwrap(state.profiles.first(where: { $0.id == profileB.id }))
        XCTAssertTrue(reloadedB.videoTitlePresets.isEmpty)
        XCTAssertTrue(reloadedB.thumbnailPromptPresets.isEmpty)
        XCTAssertTrue(reloadedB.videoTagsPresets.isEmpty)
        XCTAssertTrue(reloadedB.videoDescriptionPresets.isEmpty)

        _ = try state.saveVideoTitlePreset(name: "Video Title 1", titleText: "Channel B Title", forProfileID: profileB.id)
        _ = try state.saveThumbnailPreset(name: "AI Thumbnail Prompt 1", promptDescription: "Channel B Thumb", images: [], forProfileID: profileB.id)
        _ = try state.saveVideoTagsPreset(name: "Tags 1", tags: ["podcast"], forProfileID: profileB.id)
        _ = try state.saveVideoDescriptionPreset(name: "Video Content Description 1", descriptionText: "Channel B Desc", forProfileID: profileB.id)

        // 3. Rename presets & enforce case-insensitive uniqueness per section within the same profile
        let titleA2 = try state.saveVideoTitlePreset(name: "Video Title 2", titleText: "Second", forProfileID: profileA.id)
        XCTAssertThrowsError(
            try state.renameVideoTitlePreset(id: titleA.id, newName: "  video title 2 ", forProfileID: profileA.id)
        )
        let renamedTitle = try state.renameVideoTitlePreset(id: titleA.id, newName: "Weekly Title", forProfileID: profileA.id)
        XCTAssertEqual(renamedTitle.name, "Weekly Title")

        let thumbA2 = try state.saveThumbnailPreset(name: "AI Thumbnail Prompt 2", promptDescription: "Alt", images: [], forProfileID: profileA.id)
        XCTAssertThrowsError(
            try state.renameThumbnailPreset(id: thumbA.id, newName: "ai thumbnail prompt 2", forProfileID: profileA.id)
        )
        let renamedThumb = try state.renameThumbnailPreset(id: thumbA.id, newName: "Hero Thumbnail", forProfileID: profileA.id)
        XCTAssertEqual(renamedThumb.name, "Hero Thumbnail")

        let tagsA2 = try state.saveVideoTagsPreset(name: "Tags 2", tags: ["dev"], forProfileID: profileA.id)
        XCTAssertThrowsError(
            try state.renameVideoTagsPreset(id: tagsA.id, newName: "TAGS 2", forProfileID: profileA.id)
        )
        let renamedTags = try state.renameVideoTagsPreset(id: tagsA.id, newName: "Dev Tags", forProfileID: profileA.id)
        XCTAssertEqual(renamedTags.name, "Dev Tags")

        let descA2 = try state.saveVideoDescriptionPreset(name: "Video Content Description 2", descriptionText: "Alt desc", forProfileID: profileA.id)
        XCTAssertThrowsError(
            try state.renameVideoDescriptionPreset(id: descA.id, newName: "video content description 2", forProfileID: profileA.id)
        )
        let renamedDesc = try state.renameVideoDescriptionPreset(id: descA.id, newName: "Main Desc", forProfileID: profileA.id)
        XCTAssertEqual(renamedDesc.name, "Main Desc")

        // 4. Default Video Title preset resolves via Profile.effectiveDefaultVideoTitle and clears on delete
        state.setDefaultVideoTitlePresetID(titleA.id, forProfileID: profileA.id)
        let updatedA = try XCTUnwrap(state.profiles.first(where: { $0.id == profileA.id }))
        XCTAssertEqual(updatedA.effectiveDefaultVideoTitle, "Episode Title")
        state.deleteVideoTitlePreset(id: titleA.id, forProfileID: profileA.id)
        let afterDeleteA = try XCTUnwrap(state.profiles.first(where: { $0.id == profileA.id }))
        XCTAssertNil(afterDeleteA.defaultVideoTitlePresetID)
        XCTAssertEqual(afterDeleteA.effectiveDefaultVideoTitle, "")
        XCTAssertEqual(afterDeleteA.videoTitlePresets.map(\.id), [titleA2.id])
        XCTAssertEqual(afterDeleteA.thumbnailPromptPresets.map(\.id), [thumbA.id, thumbA2.id])
        XCTAssertEqual(afterDeleteA.videoTagsPresets.map(\.id), [tagsA.id, tagsA2.id])
        XCTAssertEqual(afterDeleteA.videoDescriptionPresets.map(\.id), [descA.id, descA2.id])
    }

    @MainActor
    func testBuild62TimestampsGeminiModelAndGlobalMetadataPrompt() throws {
        // 1. Transcription timestamp formatting ([MM:SS] and [HH:MM:SS])
        XCTAssertEqual(AppleSpeechTranscriptionService.formatTimestamp(0), "[00:00]")
        XCTAssertEqual(AppleSpeechTranscriptionService.formatTimestamp(85.4), "[01:25]")
        XCTAssertEqual(AppleSpeechTranscriptionService.formatTimestamp(3723), "[01:02:03]")

        let formatted = AppleSpeechTranscriptionService.formatTimestampedSegments([
            (timestamp: 0.0, text: "Hello"),
            (timestamp: 1.2, text: "everyone."),
            (timestamp: 18.0, text: "Next"),
            (timestamp: 19.5, text: "topic.")
        ])
        XCTAssertEqual(formatted, "[00:00] Hello everyone.\n[00:18] Next topic.")

        // 2. Gemini default model updated off deprecated gemini-2.5-flash + fallback models present
        XCTAssertEqual(BYOKMetadataDrafter.defaultGeminiModel, "gemini-3.5-flash-lite")
        XCTAssertFalse(BYOKMetadataDrafter.fallbackGeminiModels.isEmpty)

        // 3. Default prompt includes chapter timestamp instructions & custom prompt templating works with or without placeholder
        let defaultPrompt = BYOKMetadataDrafter.buildPrompt(
            transcript: "[00:00] Intro\n[01:10] Demo",
            channelConfig: nil
        )
        XCTAssertTrue(defaultPrompt.contains("[00:00] Intro"))
        XCTAssertTrue(defaultPrompt.contains("Chapters:"))

        let customWithPlaceholder = BYOKMetadataDrafter.buildPrompt(
            transcript: "[00:00] Hello",
            channelConfig: nil,
            customPromptTemplate: "Custom Header:\n{{TRANSCRIPT}}"
        )
        XCTAssertEqual(customWithPlaceholder, "Custom Header:\n[00:00] Hello")

        let customWithoutPlaceholder = BYOKMetadataDrafter.buildPrompt(
            transcript: "[00:00] Hello",
            channelConfig: nil,
            customPromptTemplate: "Always return strict JSON."
        )
        XCTAssertTrue(customWithoutPlaceholder.contains("Always return strict JSON."))
        XCTAssertTrue(customWithoutPlaceholder.contains("[00:00] Hello"))

        // 4. Global metadata prompt persists across profiles and resets cleanly to App Default
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CamSlammBuild62Tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = AppState(store: JSONStore(baseDirectory: tempDir), startHardware: false)
        defer { state.setGlobalMetadataDraftPrompt(nil) }

        state.setGlobalMetadataDraftPrompt("Global custom metadata prompt {{TRANSCRIPT}}")
        XCTAssertEqual(state.globalMetadataDraftPrompt, "Global custom metadata prompt {{TRANSCRIPT}}")
        XCTAssertEqual(state.effectiveMetadataDraftPrompt, "Global custom metadata prompt {{TRANSCRIPT}}")

        // Resetting to App Default clears the override
        state.setGlobalMetadataDraftPrompt(BYOKMetadataDrafter.defaultMetadataPromptTemplate)
        XCTAssertNil(state.globalMetadataDraftPrompt)
        XCTAssertEqual(state.effectiveMetadataDraftPrompt, BYOKMetadataDrafter.defaultMetadataPromptTemplate)
    }

    func testBuild63KeyboardShortcutOrderStandardization() {
        let cmd = SoundEffectHotkey.commandBit
        let opt = SoundEffectHotkey.optionBit
        let shift = SoundEffectHotkey.shiftBit
        let ctrl = SoundEffectHotkey.controlBit

        // Canonical order: Command (⌘) -> Option (⌥) -> Shift (⇧) -> Control (⌃) -> Character
        XCTAssertEqual(
            SoundEffectHotkey(keyCode: 45, modifierMask: ctrl | shift | opt | cmd, keyLabel: "N").displayString,
            "⌘⌥⇧⌃N"
        )
        XCTAssertEqual(
            SoundEffectHotkey(keyCode: 45, modifierMask: opt | shift | cmd, keyLabel: "N").displayString,
            "⌘⌥⇧N"
        )
        XCTAssertEqual(
            SoundEffectHotkey(keyCode: 17, modifierMask: shift | cmd, keyLabel: "T").displayString,
            "⌘⇧T"
        )
        XCTAssertEqual(
            SoundEffectHotkey(keyCode: 33, modifierMask: opt | cmd, keyLabel: "[").displayString,
            "⌘⌥["
        )
        XCTAssertEqual(
            SoundEffectHotkey(keyCode: 49, modifierMask: ctrl | cmd, keyLabel: "Space").displayString,
            "⌘⌃Space"
        )
        XCTAssertEqual(
            SoundEffectHotkey(keyCode: 4, modifierMask: ctrl | opt, keyLabel: "H").displayString,
            "⌥⌃H"
        )
    }

    func testBuild64TextEditorBackdropPreferences() {
        // Default hex resolves to opaque dark slate
        let defaultColor = TextEditorBackdropPreferences.resolvedBackdropNSColor(
            from: TextEditorBackdropPreferences.defaultBackdropColorHex
        )
        XCTAssertEqual(defaultColor.alphaComponent, 1.0, accuracy: 0.001)
        XCTAssertEqual(TextEditorBackdropPreferences.sanitizedHex(from: defaultColor), "#1C1F29FF")

        // Custom 6-digit hex parses and normalizes to opaque 8-digit hex
        let greenColor = TextEditorBackdropPreferences.resolvedBackdropNSColor(from: "#00FF88")
        XCTAssertEqual(TextEditorBackdropPreferences.sanitizedHex(from: greenColor), "#00FF88FF")

        // Semi-transparent 8-digit hex is forced opaque for editor backdrop
        let semiTransparent = TextEditorBackdropPreferences.resolvedBackdropNSColor(from: "#33669940")
        XCTAssertEqual(semiTransparent.alphaComponent, 1.0, accuracy: 0.001)
        XCTAssertEqual(TextEditorBackdropPreferences.sanitizedHex(from: semiTransparent), "#336699FF")

        // Invalid hex falls back safely to default dark slate
        let fallback = TextEditorBackdropPreferences.resolvedBackdropNSColor(from: "not-a-color")
        XCTAssertEqual(TextEditorBackdropPreferences.sanitizedHex(from: fallback), "#1C1F29FF")
    }

    @MainActor
    func testBuild65CanvasMultiSelectResizeCropNudgeAndSizeLocation() {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("camslamm_build65_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = AppState(store: JSONStore(baseDirectory: tempDir), startHardware: false)
        state.setSourceMode(.videoFile)

        // Add 3 layers in Composite mode (2 unlocked, 1 locked)
        state.addShapeOverlay(scope: .scene, shapeKind: .rectangle)
        var layer1 = state.selectedLayer!
        layer1.name = "Box 1"
        layer1.frame = CGRect(x: 0.10, y: 0.10, width: 0.20, height: 0.20)
        state.updateLayer(layer1, scope: .scene, persist: false)

        state.addShapeOverlay(scope: .scene, shapeKind: .rectangle)
        var layer2 = state.selectedLayer!
        layer2.name = "Box 2"
        layer2.frame = CGRect(x: 0.40, y: 0.30, width: 0.25, height: 0.25)
        state.updateLayer(layer2, scope: .scene, persist: false)

        state.addShapeOverlay(scope: .scene, shapeKind: .rectangle)
        var layer3 = state.selectedLayer!
        layer3.name = "Locked Box"
        layer3.frame = CGRect(x: 0.70, y: 0.60, width: 0.15, height: 0.15)
        layer3.isLocked = true
        state.updateLayer(layer3, scope: .scene, persist: false)

        // 1. Canvas Shift-click toggle selection
        state.handleCanvasLayerClick(id: layer1.id, scope: .scene, commandPressed: false, shiftPressed: false)
        XCTAssertEqual(state.selectedLayerIDs, [layer1.id])

        // Shift-click unselected adds to selection
        state.handleCanvasLayerClick(id: layer2.id, scope: .scene, commandPressed: false, shiftPressed: true)
        XCTAssertEqual(state.selectedLayerIDs, [layer1.id, layer2.id])

        state.handleCanvasLayerClick(id: layer3.id, scope: .scene, commandPressed: false, shiftPressed: true)
        XCTAssertEqual(state.selectedLayerIDs, [layer1.id, layer2.id, layer3.id])

        // Shift-click selected removes from selection
        state.handleCanvasLayerClick(id: layer1.id, scope: .scene, commandPressed: false, shiftPressed: true)
        XCTAssertEqual(state.selectedLayerIDs, [layer2.id, layer3.id])

        // Re-select layer1 + layer2 + layer3 for multi-nudge test
        state.handleCanvasLayerClick(id: layer1.id, scope: .scene, commandPressed: false, shiftPressed: true)
        XCTAssertEqual(state.selectedLayerIDs, [layer1.id, layer2.id, layer3.id])

        // 2. Multi-object nudge moves all selected unlocked layers by same delta and leaves locked untouched
        state.nudgeSelectedOverlay(dx: 0.05, dy: 0.02)
        let nudged1 = state.layer(withID: layer1.id, scope: .scene)!
        let nudged2 = state.layer(withID: layer2.id, scope: .scene)!
        let nudged3 = state.layer(withID: layer3.id, scope: .scene)!
        XCTAssertEqual(nudged1.frame.origin.x, 0.15, accuracy: 0.0001)
        XCTAssertEqual(nudged1.frame.origin.y, 0.12, accuracy: 0.0001)
        XCTAssertEqual(nudged2.frame.origin.x, 0.45, accuracy: 0.0001)
        XCTAssertEqual(nudged2.frame.origin.y, 0.32, accuracy: 0.0001)
        XCTAssertEqual(nudged3.frame.origin.x, 0.70, accuracy: 0.0001)
        XCTAssertEqual(nudged3.frame.origin.y, 0.60, accuracy: 0.0001)

        // 3. Multi-object resize: +10 px wider and +20 px taller from bottomRight applies to both objects
        let canvas = CGSize(width: 1920, height: 1080)
        let startFrames: [UUID: CGRect] = [
            layer1.id: CGRect(x: 100.0 / 1920.0, y: 100.0 / 1080.0, width: 200.0 / 1920.0, height: 150.0 / 1080.0),
            layer2.id: CGRect(x: 500.0 / 1920.0, y: 300.0 / 1080.0, width: 300.0 / 1920.0, height: 200.0 / 1080.0)
        ]
        let resized = LayerResizeMath.resizedFrames(
            startFrames: startFrames,
            translation: CGSize(width: 10, height: 20),
            canvasSize: canvas,
            anchor: .bottomRight,
            lockAspectRatio: false,
            fromCenter: false
        )
        XCTAssertEqual(resized[layer1.id]!.width * canvas.width, 210, accuracy: 0.5)
        XCTAssertEqual(resized[layer1.id]!.height * canvas.height, 170, accuracy: 0.5)
        XCTAssertEqual(resized[layer2.id]!.width * canvas.width, 310, accuracy: 0.5)
        XCTAssertEqual(resized[layer2.id]!.height * canvas.height, 220, accuracy: 0.5)

        // 4. Multi-object crop applies to all selected objects
        let startCrops: [UUID: LayerCropInsets] = [
            layer1.id: .zero,
            layer2.id: .zero
        ]
        let cropped = LayerCropMath.croppedInsetsMap(
            startCrops: startCrops,
            startFrames: startFrames,
            translation: CGSize(width: -20, height: 0),
            canvasSize: canvas,
            anchor: .right
        )
        XCTAssertEqual(cropped[layer1.id]!.right, 20.0 / 200.0, accuracy: 0.001)
        XCTAssertEqual(cropped[layer2.id]!.right, 20.0 / 300.0, accuracy: 0.001)

        // 5. Size Panel Location translation & 1 px / 10 px nudging preserves size and allows off-canvas coordinates (Build 77)
        let baseFrame = LayerGeometryMath.frame(fromSizeX: 100, y: 200, width: 400, height: 300, canvasSize: canvas)
        let moved = LayerGeometryMath.translatingLocation(frame: baseFrame, canvasSize: canvas, x: 1800, y: 900)
        let movedBox = LayerGeometryMath.sizePixels(for: moved, canvasSize: canvas)
        XCTAssertEqual(movedBox.left, 1800)
        XCTAssertEqual(movedBox.top, 900)
        XCTAssertEqual(movedBox.width, 400)
        XCTAssertEqual(movedBox.height, 300)

        let nudged1px = LayerGeometryMath.nudgingLocation(frame: baseFrame, canvasSize: canvas, dxPixels: 1, dyPixels: -1)
        let box1px = LayerGeometryMath.sizePixels(for: nudged1px, canvasSize: canvas)
        XCTAssertEqual(box1px.left, 101)
        XCTAssertEqual(box1px.top, 199)
        XCTAssertEqual(box1px.width, 400)
        XCTAssertEqual(box1px.height, 300)

        let nudged10px = LayerGeometryMath.nudgingLocation(frame: baseFrame, canvasSize: canvas, dxPixels: -10, dyPixels: 10)
        let box10px = LayerGeometryMath.sizePixels(for: nudged10px, canvasSize: canvas)
        XCTAssertEqual(box10px.left, 90)
        XCTAssertEqual(box10px.top, 210)
    }

    @MainActor
    func testBuild66PreviewCancelRevertAndStartEndRecordingShortcuts() {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("camslamm_build66_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = AppState(store: JSONStore(baseDirectory: tempDir), startHardware: false)
        state.setSourceMode(.videoFile)

        // Verify ⌘-esc resolves to cancelPreviewMode
        let action = KeyboardShortcutMonitor.resolveAction(
            charactersIgnoringModifiers: "\u{1b}",
            keyCode: 53,
            modifierFlags: .command
        )
        XCTAssertEqual(action, .cancelPreviewMode)

        // Enter Preview Mode, make a staged edit, then cancel via ⌘-esc action -> all edits reverted
        let initialLayerCount = state.editableScene.layers.count
        state.enterPreviewMode()
        XCTAssertTrue(state.presentation.isPreviewMode)
        state.addShapeOverlay(scope: .scene, shapeKind: .rectangle)
        XCTAssertEqual(state.editableScene.layers.count, initialLayerCount + 1)

        state.handleCanvasHotkey(.cancelPreviewMode)
        XCTAssertFalse(state.presentation.isPreviewMode)
        XCTAssertEqual(state.editableScene.layers.count, initialLayerCount)

        // Verify separate Start Recording (⌘⌥⇧N) and End Recording (⌘⌥N) built-in shortcuts
        let cmd = SoundEffectHotkey.commandBit
        let opt = SoundEffectHotkey.optionBit
        let shift = SoundEffectHotkey.shiftBit
        XCTAssertEqual(
            AppState.builtInHotkeyConflictDescription(keyCode: 45, modifierMask: opt | shift | cmd),
            "Start Recording"
        )
        XCTAssertEqual(
            AppState.builtInHotkeyConflictDescription(keyCode: 45, modifierMask: opt | cmd),
            "End Recording"
        )
    }

    @MainActor
    func testBuild67LiveMonitorGeometryAndPreviewAudioCueIsolation() throws {
        // 1. Live Monitor panel is registered as a floating panel
        XCTAssertTrue(FloatingPanelManager.floatingWindowIDs.contains(CamSlammWindowID.liveMonitor))

        // 2. Resizable down to 320 pt width while retaining 16:9 aspect ratio + header height
        let minSize = LiveMonitorPanelGeometry.constrainedContentSize(forProposedWidth: 200, outputAspect: 16.0 / 9.0)
        XCTAssertEqual(minSize.width, 320, accuracy: 0.5)
        XCTAssertEqual(minSize.height, 180 + LiveMonitorPanelGeometry.headerHeight, accuracy: 0.5)

        let largeSize = LiveMonitorPanelGeometry.constrainedContentSize(forProposedWidth: 640, outputAspect: 16.0 / 9.0)
        XCTAssertEqual(largeSize.width, 640, accuracy: 0.5)
        XCTAssertEqual(largeSize.height, 360 + LiveMonitorPanelGeometry.headerHeight, accuracy: 0.5)

        // 3. Preview-only audio never leaks into recorded live master, but cues to headphones when enabled
        let mixer = AudioMixerEngine()
        let previewVideoID = UUID()
        let previewSource = AudioSourceKind.videoLayer(layerID: previewVideoID)
        let samples = [Float](repeating: 0.4, count: 480 * 2)

        try mixer.setPreviewAudioRouting(
            previewOnlySourceKeys: [previewSource.key],
            cueToHeadphones: true,
            startOutputEngine: false
        )
        mixer.ingestInterleavedStereo(samples, source: previewSource)
        let block = mixer.mixNextBlock(frameCount: 480)

        // Recorded live master must remain completely silent
        let masterPeak = block.interleavedSamples.map { abs($0) }.max() ?? 0
        XCTAssertEqual(masterPeak, 0, accuracy: 0.0001)

        // Headphone monitor buffer must receive the cued preview audio
        let monitorOut = mixer.readMonitorBufferForTesting(frameCount: 480)
        let monitorPeak = monitorOut.map { abs($0) }.max() ?? 0
        XCTAssertGreaterThan(monitorPeak, 0.25)

        // 4. Disabling cueToHeadphones silences headphone monitor while keeping live master silent
        try mixer.setPreviewAudioRouting(
            previewOnlySourceKeys: [previewSource.key],
            cueToHeadphones: false,
            startOutputEngine: false
        )
        mixer.ingestInterleavedStereo(samples, source: previewSource)
        let block2 = mixer.mixNextBlock(frameCount: 480)
        XCTAssertEqual(block2.interleavedSamples.map { abs($0) }.max() ?? 0, 0, accuracy: 0.0001)
        let monitorOut2 = mixer.readMonitorBufferForTesting(frameCount: 480)
        XCTAssertEqual(monitorOut2.map { abs($0) }.max() ?? 0, 0, accuracy: 0.0001)
    }

    @MainActor
    func testBuild68ExclusiveSingleClickEscDeselectAndTitleResolution() {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("camslamm_build68_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = AppState(store: JSONStore(baseDirectory: tempDir), startHardware: false)
        state.setSourceMode(.videoFile)

        state.addShapeOverlay(scope: .scene, shapeKind: .rectangle)
        let id1 = state.selectedLayer!.id
        state.addShapeOverlay(scope: .scene, shapeKind: .rectangle)
        let id2 = state.selectedLayer!.id

        // Shift-click adds both to selection
        state.handleCanvasLayerClick(id: id1, scope: .scene, commandPressed: false, shiftPressed: true)
        XCTAssertEqual(state.selectedLayerIDs, [id1, id2])

        // Single unmodified click on an already-selected layer deselects all others and selects only that layer
        state.handleCanvasLayerClick(id: id1, scope: .scene, commandPressed: false, shiftPressed: false)
        XCTAssertEqual(state.selectedLayerIDs, [id1])

        // Shift-click adds id2 back, then unmodified Escape deselects all layers
        state.handleCanvasLayerClick(id: id2, scope: .scene, commandPressed: false, shiftPressed: true)
        XCTAssertEqual(state.selectedLayerIDs, [id1, id2])

        let escAction = KeyboardShortcutMonitor.resolveAction(
            charactersIgnoringModifiers: "\u{1b}",
            keyCode: 53,
            modifierFlags: []
        )
        XCTAssertEqual(escAction, .deselectAllLayers)
        state.handleCanvasHotkey(.deselectAllLayers)
        XCTAssertTrue(state.selectedLayerIDs.isEmpty)

        // Verify Main Window title resolution formatting
        XCTAssertEqual(VideoResolution.fhd1080p30.titleDisplayString, "1080p 30fps")
        XCTAssertEqual(VideoResolution.fhd1080p60.titleDisplayString, "1080p 60fps")
        XCTAssertEqual(VideoResolution.uhd4K30.titleDisplayString, "4K 30fps")
        XCTAssertEqual(VideoResolution.youtubeShort1080x1920p30.titleDisplayString, "1080×1920 30fps")
        XCTAssertEqual(VideoResolution.youtubeShort1080x1920p60.titleDisplayString, "1080×1920 60fps")
    }

    @MainActor
    func testBuild69PrimaryMicDesignationMutedFlagAndLiveMonitorShortcut() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("camslamm_build69_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = AppState(store: JSONStore(baseDirectory: tempDir), startHardware: false)

        // Configure 2 enabled microphones in the active scene
        state.presentation.updateEditableScene(ignoreLock: true) { scene in
            scene.audioMix = [
                AudioSourceMixConfig(id: "mic-a", gain: 1.0, isMuted: false),
                AudioSourceMixConfig(id: "mic-b", gain: 1.0, isMuted: false)
            ]
        }

        // Default primary mic falls back to first enabled mic ("mic-a")
        XCTAssertTrue(state.isPrimaryMicrophone(deviceID: "mic-a"))
        XCTAssertFalse(state.isPrimaryMicrophone(deviceID: "mic-b"))
        XCTAssertFalse(state.isPrimaryMicMuted)

        // Designate "mic-b" as the sole Primary microphone
        state.setPrimaryMicrophone(deviceID: "mic-b")
        XCTAssertFalse(state.isPrimaryMicrophone(deviceID: "mic-a"))
        XCTAssertTrue(state.isPrimaryMicrophone(deviceID: "mic-b"))

        // toggleMutePrimaryMic toggles "mic-b" (not "mic-a") and raises isPrimaryMicMuted / isLivePrimaryMicMuted
        state.toggleMutePrimaryMic()
        XCTAssertTrue(state.isPrimaryMicMuted)
        XCTAssertTrue(state.isLivePrimaryMicMuted)
        XCTAssertFalse(state.editableScene.audioMix.first(where: { $0.id == "mic-a" })!.isMuted)
        XCTAssertTrue(state.editableScene.audioMix.first(where: { $0.id == "mic-b" })!.isMuted)

        // Unmuting clears the warning flag
        state.toggleMutePrimaryMic()
        XCTAssertFalse(state.isPrimaryMicMuted)
        XCTAssertFalse(state.isLivePrimaryMicMuted)

        // Verify Scene primaryMicrophoneDeviceID Codable round-trip
        let encoded = try JSONEncoder().encode(state.editableScene)
        let decoded = try JSONDecoder().decode(Scene.self, from: encoded)
        XCTAssertEqual(decoded.primaryMicrophoneDeviceID, "mic-b")

        // Verify Live Monitor Window built-in shortcut (⌘E, keyCode 14 — updated in Build 71)
        let cmd = SoundEffectHotkey.commandBit
        XCTAssertEqual(
            AppState.builtInHotkeyConflictDescription(keyCode: 14, modifierMask: cmd),
            "Live Monitor Window"
        )
    }

    @MainActor
    func testBuild70CrossScopeMultiSelectionZOrderNudgeHideAndDelete() {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("camslamm_build70_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = AppState(store: JSONStore(baseDirectory: tempDir), startHardware: false)
        state.setSourceMode(.videoFile)

        // Create 2 Current Scene layers (sceneA on top, sceneB behind) and 2 All Scenes layers (globalA on top, globalB behind)
        state.addShapeOverlay(scope: .scene, shapeKind: .rectangle)
        var sceneB = state.selectedLayer!
        sceneB.name = "Scene B"
        sceneB.frame = CGRect(x: 0.10, y: 0.10, width: 0.20, height: 0.20)
        state.updateLayer(sceneB, scope: .scene, persist: false)

        state.addShapeOverlay(scope: .scene, shapeKind: .rectangle)
        var sceneA = state.selectedLayer!
        sceneA.name = "Scene A"
        sceneA.frame = CGRect(x: 0.30, y: 0.10, width: 0.20, height: 0.20)
        state.updateLayer(sceneA, scope: .scene, persist: false)

        state.addShapeOverlay(scope: .global, shapeKind: .rectangle)
        var globalB = state.selectedLayer!
        globalB.name = "Global B"
        globalB.frame = CGRect(x: 0.10, y: 0.40, width: 0.20, height: 0.20)
        state.updateLayer(globalB, scope: .global, persist: false)

        state.addShapeOverlay(scope: .global, shapeKind: .rectangle)
        var globalA = state.selectedLayer!
        globalA.name = "Global A"
        globalA.frame = CGRect(x: 0.30, y: 0.40, width: 0.20, height: 0.20)
        state.updateLayer(globalA, scope: .global, persist: false)

        // 1. Cross-scope Shift-click selects sceneB (.scene) AND globalB (.global) simultaneously
        state.handleCanvasLayerClick(id: sceneB.id, scope: .scene, commandPressed: false, shiftPressed: false)
        state.handleCanvasLayerClick(id: globalB.id, scope: .global, commandPressed: false, shiftPressed: true)
        XCTAssertTrue(state.isLayerSelected(sceneB.id, scope: .scene))
        XCTAssertTrue(state.isLayerSelected(globalB.id, scope: .global))
        XCTAssertEqual(state.selectedLayerIDs, [sceneB.id, globalB.id])

        // 2. Send to Front stays within each layer's respective section
        state.sendSelectedLayersToFront()
        XCTAssertEqual(state.layersInDisplayOrder(scope: .scene).first?.id, sceneB.id)
        XCTAssertEqual(state.layersInDisplayOrder(scope: .global).first?.id, globalB.id)

        // 3. Move Down stays within each layer's respective section
        state.moveSelectedLayersDown()
        XCTAssertEqual(state.layersInDisplayOrder(scope: .scene).last?.id, sceneB.id)
        XCTAssertEqual(state.layersInDisplayOrder(scope: .global).last?.id, globalB.id)

        // 4. Nudge moves BOTH selected layers across both scopes by the same delta
        state.nudgeSelectedOverlay(dx: 0.05, dy: 0.04)
        let nudgedSceneB = state.layer(withID: sceneB.id, scope: .scene)!
        let nudgedGlobalB = state.layer(withID: globalB.id, scope: .global)!
        XCTAssertEqual(nudgedSceneB.frame.origin.x, 0.15, accuracy: 0.0001)
        XCTAssertEqual(nudgedSceneB.frame.origin.y, 0.14, accuracy: 0.0001)
        XCTAssertEqual(nudgedGlobalB.frame.origin.x, 0.15, accuracy: 0.0001)
        XCTAssertEqual(nudgedGlobalB.frame.origin.y, 0.44, accuracy: 0.0001)

        // 5. Toggle hide hides both layers across both scopes, then restores both
        state.toggleHideSelectedLayers()
        XCTAssertFalse(state.layer(withID: sceneB.id, scope: .scene)!.isVisible)
        XCTAssertFalse(state.layer(withID: globalB.id, scope: .global)!.isVisible)
        state.toggleHideSelectedLayers()
        XCTAssertTrue(state.layer(withID: sceneB.id, scope: .scene)!.isVisible)
        XCTAssertTrue(state.layer(withID: globalB.id, scope: .global)!.isVisible)

        // 6. Delete removes both selected layers from their respective scopes while leaving others intact
        state.deleteSelectedLayer()
        XCTAssertNil(state.layer(withID: sceneB.id, scope: .scene))
        XCTAssertNil(state.layer(withID: globalB.id, scope: .global))
        XCTAssertNotNil(state.layer(withID: sceneA.id, scope: .scene))
        XCTAssertNotNil(state.layer(withID: globalA.id, scope: .global))
        XCTAssertTrue(state.selectedLayerIDs.isEmpty)
    }

    @MainActor
    func testBuild71AppMenuCompositeAndLiveMonitorShortcuts() {
        let cmd = SoundEffectHotkey.commandBit
        let shift = SoundEffectHotkey.shiftBit

        XCTAssertEqual(
            AppState.builtInHotkeyConflictDescription(keyCode: 8, modifierMask: shift | cmd),
            "Composite Mode"
        )
        XCTAssertEqual(
            AppState.builtInHotkeyConflictDescription(keyCode: 14, modifierMask: cmd),
            "Live Monitor Window"
        )
        XCTAssertNil(
            AppState.builtInHotkeyConflictDescription(keyCode: 14, modifierMask: shift | cmd)
        )
    }

    // MARK: - Build 72: Core Live Streaming Pipeline (RTMP/RTMPS, ABR, AAC, Config & Shortcuts)

    func testBuild72RTMPEndpointParsing() throws {
        let yt = try RTMPEndpoint.parse("rtmps://a.rtmps.youtube.com/live2")
        XCTAssertEqual(yt.scheme, "rtmps")
        XCTAssertEqual(yt.host, "a.rtmps.youtube.com")
        XCTAssertEqual(yt.port, 443)
        XCTAssertTrue(yt.useTLS)
        XCTAssertEqual(yt.app, "live2")
        XCTAssertEqual(yt.tcUrl, "rtmps://a.rtmps.youtube.com/live2")

        let twitch = try RTMPEndpoint.parse("rtmp://live.twitch.tv/app/")
        XCTAssertEqual(twitch.scheme, "rtmp")
        XCTAssertEqual(twitch.host, "live.twitch.tv")
        XCTAssertEqual(twitch.port, 1935)
        XCTAssertFalse(twitch.useTLS)
        XCTAssertEqual(twitch.app, "app")
        XCTAssertEqual(twitch.tcUrl, "rtmp://live.twitch.tv/app")

        let customPort = try RTMPEndpoint.parse("rtmps://live-api-s.facebook.com:443/rtmp")
        XCTAssertEqual(customPort.port, 443)
        XCTAssertTrue(customPort.useTLS)
        XCTAssertEqual(customPort.app, "rtmp")
        XCTAssertEqual(customPort.tcUrl, "rtmps://live-api-s.facebook.com:443/rtmp")

        XCTAssertThrowsError(try RTMPEndpoint.parse("https://youtube.com/live2"))
        XCTAssertThrowsError(try RTMPEndpoint.parse("rtmp://example.com/"))
        XCTAssertThrowsError(try RTMPEndpoint.parse(""))
    }

    func testBuild72AMF0FLVMuxerAndRTMPChunkFramer() {
        let encoded = AMF0Codec.encode([
            .string("connect"),
            .number(1.0),
            .object([
                ("app", .string("live2")),
                ("fpad", .boolean(false)),
                ("audioCodecs", .number(1024))
            ]),
            .null
        ])
        let decoded = AMF0Codec.decodeAll(encoded)
        XCTAssertEqual(decoded.count, 4)
        XCTAssertEqual(decoded[0], .string("connect"))
        XCTAssertEqual(decoded[1], .number(1.0))
        XCTAssertEqual(decoded[2].objectValue?["app"], .string("live2"))
        XCTAssertEqual(decoded[2].objectValue?["fpad"], .boolean(false))
        XCTAssertEqual(decoded[2].objectValue?["audioCodecs"], .number(1024))
        XCTAssertEqual(decoded[3], .null)

        // FLV AAC sequence header for 48 kHz stereo AAC-LC must match 0xAF 0x00 0x11 0x90
        let aacSeq = FLVMuxer.makeAACSequenceHeader(sampleRate: 48_000, channels: 2)
        XCTAssertEqual(Array(aacSeq), [0xAF, 0x00, 0x11, 0x90])

        let aacRaw = FLVMuxer.makeAACAudioPayload(rawAACFrame: Data([0xDE, 0xAD, 0xBE, 0xEF]))
        XCTAssertEqual(Array(aacRaw), [0xAF, 0x01, 0xDE, 0xAD, 0xBE, 0xEF])

        // FLV AVC sequence header & NALU tag framing
        let fakeSPS = Data([0x67, 0x64, 0x00, 0x28, 0xAC, 0xD9])
        let fakePPS = Data([0x68, 0xEE, 0x3C, 0x80])
        let avcSeq = FLVMuxer.makeAVCSequenceHeader(sps: fakeSPS, pps: fakePPS)
        XCTAssertEqual(Array(avcSeq.prefix(11)), [0x17, 0x00, 0x00, 0x00, 0x00, 0x01, 0x64, 0x00, 0x28, 0xFF, 0xE1])

        let keyPayload = FLVMuxer.makeAVCVideoPayload(avccData: Data([0x00, 0x00, 0x00, 0x02, 0x65, 0x88]), isKeyframe: true)
        XCTAssertEqual(keyPayload[0], 0x17)
        XCTAssertEqual(keyPayload[1], 0x01)

        let interPayload = FLVMuxer.makeAVCVideoPayload(avccData: Data([0x00, 0x00, 0x00, 0x01, 0x41]), isKeyframe: false)
        XCTAssertEqual(interPayload[0], 0x27)

        // onMetaData script tag decodes cleanly via AMF0Codec
        let meta = FLVMuxer.makeOnMetaDataPayload(
            width: 1920,
            height: 1080,
            videoBitrateKbps: 5500,
            fps: 30,
            audioBitrateKbps: 160
        )
        let metaValues = AMF0Codec.decodeAll(meta)
        XCTAssertEqual(metaValues.count, 3)
        XCTAssertEqual(metaValues[0], .string("@setDataFrame"))
        XCTAssertEqual(metaValues[1], .string("onMetaData"))
        XCTAssertEqual(metaValues[2].objectValue?["width"], .number(1920))
        XCTAssertEqual(metaValues[2].objectValue?["audiocodecid"], .number(10))

        // RTMPChunkFramer splits payloads exceeding chunkSize using Type-3 continuation headers
        let payload = Data(repeating: 0x5A, count: 300)
        let framed = RTMPChunkFramer.frameMessage(
            chunkStreamID: 6,
            timestampMs: 120,
            messageTypeID: 9,
            messageStreamID: 1,
            payload: payload,
            chunkSize: 128
        )
        // 12-byte Type-0 header + 128 + 1-byte Type-3 + 128 + 1-byte Type-3 + 44 = 314 bytes
        XCTAssertEqual(framed.count, 12 + 128 + 1 + 128 + 1 + 44)
        XCTAssertEqual(framed[0], 6)
        XCTAssertEqual(framed[12 + 128], 0xC0 | 6)
        XCTAssertEqual(framed[12 + 128 + 1 + 128], 0xC0 | 6)
    }

    func testBuild72StreamABRControllerDegradationAndRecovery() {
        var abr = StreamABRController(
            ceilingBitrateKbps: 6_000,
            floorBitrateKbps: 1_500,
            targetFPS: 60,
            recoveryHoldSeconds: 16.0
        )
        XCTAssertEqual(abr.currentBitrateKbps, 6_000)
        XCTAssertEqual(abr.currentFPS, 60)
        XCTAssertEqual(abr.currentHealth, .good)

        // Sustained severe congestion steps bitrate down to floor and then steps FPS 60 -> 30
        var lastDecision = abr.evaluate(.init(sendBufferBytes: 2_000_000, rttMs: 950, droppedFramesDelta: 8))
        XCTAssertTrue(lastDecision.didBitrateChange)
        XCTAssertLessThan(lastDecision.videoBitrateKbps, 6_000)
        XCTAssertEqual(lastDecision.health, .poor)

        for _ in 0..<8 {
            lastDecision = abr.evaluate(.init(sendBufferBytes: 2_000_000, rttMs: 950, droppedFramesDelta: 8))
        }
        XCTAssertEqual(abr.currentBitrateKbps, 1_500)
        XCTAssertEqual(abr.currentFPS, 30)
        XCTAssertEqual(abr.currentHealth, .poor)

        // Clean conditions over recoveryHoldSeconds (8 ticks * 2s = 16s) restore FPS first
        for _ in 0..<8 {
            lastDecision = abr.evaluate(.init(sendBufferBytes: 8_000, rttMs: 35, droppedFramesDelta: 0, elapsedIntervalSeconds: 2.0))
        }
        XCTAssertEqual(abr.currentFPS, 60)

        // Continued clean conditions step bitrate smoothly back up to ceiling and .good health
        for _ in 0..<60 {
            lastDecision = abr.evaluate(.init(sendBufferBytes: 8_000, rttMs: 35, droppedFramesDelta: 0, elapsedIntervalSeconds: 2.0))
        }
        XCTAssertEqual(abr.currentBitrateKbps, 6_000)
        XCTAssertEqual(abr.currentHealth, .good)
    }

    @MainActor
    func testBuild72StreamConfigProfilePersistenceAndShortcuts() throws {
        // Legacy Profile JSON without streamConfig decodes with safe defaults (YouTube RTMPS, Auto, Co-Record ON)
        let profile = Profile(name: "Streaming Test", scenes: [Scene(name: "Main")])
        let encoded = try JSONEncoder().encode(profile)
        var jsonObj = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        jsonObj.removeValue(forKey: "streamConfig")
        let legacyData = try JSONSerialization.data(withJSONObject: jsonObj)
        let decoded = try JSONDecoder().decode(Profile.self, from: legacyData)
        XCTAssertEqual(decoded.streamConfig.platformPreset, .youtubeRTMPS)
        XCTAssertEqual(decoded.streamConfig.qualityPreset, .auto)
        XCTAssertTrue(decoded.streamConfig.recordLocalCopy)

        // Quality preset resolution
        let dataSaverPortrait = StreamQualityPreset.dataSaver720p.resolvedProfile(for: .youtubeShort1080x1920p30)
        XCTAssertEqual(dataSaverPortrait.width, 720)
        XCTAssertEqual(dataSaverPortrait.height, 1280)
        XCTAssertEqual(dataSaverPortrait.targetFPS, 30)
        XCTAssertEqual(dataSaverPortrait.ceilingBitrateKbps, 2_800)

        let customHD = StreamQualityPreset.hd1080p.resolvedProfile(
            for: .fhd1080p60,
            customVideoBitrateKbps: 8_500,
            audioBitrateKbps: 192
        )
        XCTAssertEqual(customHD.width, 1920)
        XCTAssertEqual(customHD.height, 1080)
        XCTAssertEqual(customHD.targetFPS, 60)
        XCTAssertEqual(customHD.ceilingBitrateKbps, 8_500)
        XCTAssertEqual(customHD.audioBitrateKbps, 192)

        // AppState stream config + in-memory stream key lifecycle + Stream menu shortcuts
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("CamSlamm_Build72_\(UUID().uuidString)")
        let state = AppState(store: JSONStore(baseDirectory: tempDir), startHardware: false)
        XCTAssertEqual(state.loadStreamKey(), "")
        state.saveStreamKey("abcd-1234-efgh-5678")
        XCTAssertEqual(state.loadStreamKey(), "abcd-1234-efgh-5678")
        state.removeStreamKey()
        XCTAssertEqual(state.loadStreamKey(), "")

        var updatedCfg = state.activeProfile.streamConfig
        updatedCfg.platformPreset = .twitchRTMP
        updatedCfg.serverURL = StreamPlatformPreset.twitchRTMP.defaultServerURL
        updatedCfg.qualityPreset = .dataSaver720p
        state.updateStreamConfig(updatedCfg)
        XCTAssertEqual(state.activeProfile.streamConfig.platformPreset, .twitchRTMP)
        XCTAssertEqual(state.activeProfile.streamConfig.qualityPreset, .dataSaver720p)

        // Validation rejects empty stream key before starting
        XCTAssertThrowsError(try state.startLiveStream(config: updatedCfg, streamKey: "   "))

        // Built-in Stream shortcuts: ⌘⌥⇧L (Go Live) and ⌘⌥L (End Stream)
        let cmd = SoundEffectHotkey.commandBit
        let opt = SoundEffectHotkey.optionBit
        let shift = SoundEffectHotkey.shiftBit
        XCTAssertEqual(
            AppState.builtInHotkeyConflictDescription(keyCode: 37, modifierMask: opt | shift | cmd),
            "Go Live"
        )
        XCTAssertEqual(
            AppState.builtInHotkeyConflictDescription(keyCode: 37, modifierMask: opt | cmd),
            "End Stream"
        )
    }

    func testBuild72HardwareAACStreamEncoderProducesValidPackets() throws {
        let collected = OSAllocatedUnfairLock<[EncodedAudioPacket]>(initialState: [])
        let expectation = XCTestExpectation(description: "Hardware AAC encoder emits at least 1 packet")

        let encoder = try HardwareAACStreamEncoder(bitrateKbps: 160) { packet in
            let count = collected.withLock { list -> Int in
                list.append(packet)
                return list.count
            }
            if count == 1 {
                expectation.fulfill()
            }
        }
        defer { encoder.stop() }

        // Feed 3 x 480-frame (1440 frames >= 1024) 48 kHz stereo sine wave blocks
        let frameCount = 480
        var samples = [Float](repeating: 0, count: frameCount * 2)
        for i in 0..<frameCount {
            let v = sinf(2.0 * Float.pi * 440.0 * Float(i) / 48_000.0) * 0.25
            samples[i * 2] = v
            samples[i * 2 + 1] = v
        }

        for idx in 0..<3 {
            let block = MixedAudioBlock(
                interleavedSamples: samples,
                frameCount: frameCount,
                hostTime: CMTime(value: CMTimeValue(idx * frameCount), timescale: 48_000),
                masterLevel: .silence,
                sourceLevels: [:],
                feedbackStatus: .clear
            )
            encoder.encode(block: block)
        }

        wait(for: [expectation], timeout: 5.0)
        let packets = collected.withLock { $0 }
        XCTAssertGreaterThanOrEqual(packets.count, 1)
        XCTAssertGreaterThan(packets[0].rawAACData.count, 0)
        XCTAssertEqual(packets[0].timestampMs, 0)
    }

    // MARK: - Build 73: One-Click YouTube Live & Pre-Stream Connection Speed Test

    func testBuild73StreamConnectionTesterBandwidthAndJitterRecommendations() {
        let fiber = StreamConnectionTester.evaluate(uploadMbps: 22.0, rttMs: 18, jitterMs: 4)
        XCTAssertEqual(fiber.grade, .good)
        XCTAssertEqual(fiber.recommendedQualityPreset, .auto)
        XCTAssertTrue(fiber.recommendedResolutionLabel.contains("4K 30fps"))
        XCTAssertGreaterThanOrEqual(fiber.recommendedVideoBitrateKbps, 13_000)
        XCTAssertLessThanOrEqual(fiber.recommendedVideoBitrateKbps, 15_000)

        let fastHD = StreamConnectionTester.evaluate(uploadMbps: 11.0, rttMs: 24, jitterMs: 6)
        XCTAssertEqual(fastHD.grade, .good)
        XCTAssertEqual(fastHD.recommendedQualityPreset, .hd1080p)
        XCTAssertEqual(fastHD.recommendedResolutionLabel, "1080p 60fps")
        XCTAssertGreaterThanOrEqual(fastHD.recommendedVideoBitrateKbps, 6_000)
        XCTAssertLessThanOrEqual(fastHD.recommendedVideoBitrateKbps, 8_000)

        let standardHD = StreamConnectionTester.evaluate(uploadMbps: 6.5, rttMs: 32, jitterMs: 9)
        XCTAssertEqual(standardHD.grade, .good)
        XCTAssertEqual(standardHD.recommendedQualityPreset, .hd1080p)
        XCTAssertEqual(standardHD.recommendedResolutionLabel, "1080p 30fps")

        let dataSaver = StreamConnectionTester.evaluate(uploadMbps: 3.6, rttMs: 45, jitterMs: 12)
        XCTAssertEqual(dataSaver.grade, .fair)
        XCTAssertEqual(dataSaver.recommendedQualityPreset, .dataSaver720p)
        XCTAssertEqual(dataSaver.recommendedResolutionLabel, "720p 30fps")

        let tooSlow = StreamConnectionTester.evaluate(uploadMbps: 1.8, rttMs: 65, jitterMs: 15)
        XCTAssertEqual(tooSlow.grade, .poor)
        XCTAssertEqual(tooSlow.recommendedQualityPreset, .dataSaver720p)
        XCTAssertTrue(tooSlow.summaryMessage.lowercased().contains("too low"))

        // High jitter downgrades an otherwise fast link from .good -> .fair
        let jittery = StreamConnectionTester.evaluate(uploadMbps: 20.0, rttMs: 55, jitterMs: 95)
        XCTAssertEqual(jittery.grade, .fair)
        XCTAssertTrue(jittery.summaryMessage.lowercased().contains("jitter"))

        XCTAssertEqual(StreamConnectionTester.median([30, 10, 20]), 20)
        XCTAssertEqual(StreamConnectionTester.median([10, 20, 30, 40]), 25)
        XCTAssertEqual(StreamConnectionTester.computeJitterMs([20, 30, 25]), 7.5)
    }

    func testBuild73YouTubeLiveServiceCreateBindStatsAndTransition() async throws {
        final class MockTransport: YouTubeLiveHTTPTransport, @unchecked Sendable {
            let requestedPaths = OSAllocatedUnfairLock<[String]>(initialState: [])

            func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
                let url = request.url!
                let pathAndQuery = url.path + (url.query.map { "?\($0)" } ?? "")
                requestedPaths.withLock { $0.append("\(request.httpMethod ?? "GET") \(pathAndQuery)") }
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-token")

                let json: [String: Any]
                if pathAndQuery.contains("/liveBroadcasts/bind") {
                    json = ["id": "bc_123"]
                } else if pathAndQuery.contains("/liveBroadcasts/transition") {
                    json = ["id": "bc_123", "status": ["lifeCycleStatus": "complete"]]
                } else if pathAndQuery.contains("/liveBroadcasts") {
                    json = [
                        "id": "bc_123",
                        "snippet": ["liveChatId": "chat_789"]
                    ]
                } else if pathAndQuery.contains("/liveStreams") {
                    json = [
                        "id": "st_456",
                        "cdn": [
                            "ingestionInfo": [
                                "rtmpsIngestionAddress": "rtmps://a.rtmps.youtube.com/live2",
                                "streamName": "yt-secret-key-999"
                            ]
                        ]
                    ]
                } else if pathAndQuery.contains("/videos") {
                    json = [
                        "items": [
                            [
                                "id": "bc_123",
                                "liveStreamingDetails": [
                                    "concurrentViewers": "42",
                                    "activeLiveChatId": "chat_789"
                                ]
                            ]
                        ]
                    ]
                } else {
                    json = [:]
                }

                let data = try JSONSerialization.data(withJSONObject: json)
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (data, response)
            }
        }

        let transport = MockTransport()
        let service = YouTubeLiveService(transport: transport)
        let encProfile = StreamQualityPreset.hd1080p.resolvedProfile(for: .fhd1080p60)
        let cdnFmt = YouTubeLiveService.cdnFormat(for: encProfile)
        XCTAssertEqual(cdnFmt.resolution, "1080p")
        XCTAssertEqual(cdnFmt.frameRate, "60fps")

        let session = try await service.createAndBindBroadcast(
            accessToken: "test-token",
            title: "CamSlamm Live Q&A",
            description: "Testing One-Click Live",
            privacy: .unlisted,
            encodingProfile: encProfile
        )
        XCTAssertEqual(session.broadcastID, "bc_123")
        XCTAssertEqual(session.streamID, "st_456")
        XCTAssertEqual(session.liveChatID, "chat_789")
        XCTAssertEqual(session.rtmpsURL, "rtmps://a.rtmps.youtube.com/live2")
        XCTAssertEqual(session.streamKey, "yt-secret-key-999")
        XCTAssertEqual(session.watchURL?.absoluteString, "https://youtube.com/watch?v=bc_123")

        let stats = try await service.fetchLiveBroadcastStats(accessToken: "test-token", broadcastID: "bc_123")
        XCTAssertEqual(stats.concurrentViewers, 42)
        XCTAssertEqual(stats.activeLiveChatID, "chat_789")

        try await service.transitionBroadcast(accessToken: "test-token", broadcastID: "bc_123", status: "complete")

        let calls = transport.requestedPaths.withLock { $0 }
        XCTAssertEqual(calls.count, 5)
        XCTAssertTrue(calls[0].hasPrefix("POST /youtube/v3/liveBroadcasts?"))
        XCTAssertTrue(calls[1].hasPrefix("POST /youtube/v3/liveStreams?"))
        XCTAssertTrue(calls[2].hasPrefix("POST /youtube/v3/liveBroadcasts/bind?"))
        XCTAssertTrue(calls[3].hasPrefix("GET /youtube/v3/videos?"))
        XCTAssertTrue(calls[4].hasPrefix("POST /youtube/v3/liveBroadcasts/transition?"))

        // Error classification for YouTube 403 Live errors
        let notEnabledBody = #"{"error":{"errors":[{"reason":"liveStreamingNotEnabled"}],"message":"The user is not enabled for live streaming."}}"#.data(using: .utf8)!
        XCTAssertEqual(YouTubeLiveService.classifyAPIError(statusCode: 403, data: notEnabledBody), .liveStreamingNotEnabled)

        let scopeBody = #"{"error":{"details":[{"reason":"ACCESS_TOKEN_SCOPE_INSUFFICIENT"}],"message":"Request had insufficient authentication scopes."}}"#.data(using: .utf8)!
        XCTAssertEqual(YouTubeLiveService.classifyAPIError(statusCode: 403, data: scopeBody), .insufficientPermissions)
    }

    @MainActor
    func testBuild73OAuthScopeSpeedTestApplyAndTestConnectionShortcut() throws {
        // OAuth default scopes include full YouTube Live Streaming access
        XCTAssertTrue(GoogleOAuthConfig.defaultScopes.contains("https://www.googleapis.com/auth/youtube"))

        // Legacy Build 72 StreamConfig JSON without One-Click YouTube fields decodes safely
        let legacyJSON = #"{"platformPreset":"Twitch","serverURL":"rtmp://live.twitch.tv/app","qualityPreset":"HD (1080p)","recordLocalCopy":true,"audioBitrateKbps":160}"#
        let decoded = try JSONDecoder().decode(StreamConfig.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.destinationMode, .youtubeOneClick)
        XCTAssertEqual(decoded.youtubeLivePrivacy, .unlisted)
        XCTAssertEqual(decoded.platformPreset, .twitchRTMP)

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("CamSlamm_Build73_\(UUID().uuidString)")
        let state = AppState(store: JSONStore(baseDirectory: tempDir), startHardware: false)

        // openStreamConnectionTest flags setup sheet to auto-run test
        state.openStreamConnectionTest()
        XCTAssertTrue(state.showStreamSetupSheet)
        XCTAssertTrue(state.autoStartSpeedTestInSetupSheet)

        // Applying recommended speed test settings persists qualityPreset & ceiling bitrate
        state.streamSpeedTestResult = StreamConnectionTester.evaluate(uploadMbps: 3.4, rttMs: 38, jitterMs: 9)
        state.applyRecommendedSpeedTestSettings()
        XCTAssertEqual(state.activeProfile.streamConfig.qualityPreset, .dataSaver720p)
        XCTAssertEqual(state.activeProfile.streamConfig.customVideoBitrateKbps, state.streamSpeedTestResult?.recommendedVideoBitrateKbps)

        // Built-in Stream -> Test Connection... shortcut (⌘⌥T)
        let cmd = SoundEffectHotkey.commandBit
        let opt = SoundEffectHotkey.optionBit
        XCTAssertEqual(
            AppState.builtInHotkeyConflictDescription(keyCode: 17, modifierMask: opt | cmd),
            "Test Stream Connection"
        )
    }

    // MARK: - Build 74: Live Comments Panel & YouTube Chat Overlay Layer

    func testBuild74YouTubeLiveChatPollingAndVideoIDExtraction() async throws {
        // Video ID extraction across YouTube URL variants
        XCTAssertEqual(YouTubeLiveService.extractVideoID(from: "dQw4w9WgXcQ"), "dQw4w9WgXcQ")
        XCTAssertEqual(YouTubeLiveService.extractVideoID(from: "https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=42s"), "dQw4w9WgXcQ")
        XCTAssertEqual(YouTubeLiveService.extractVideoID(from: "https://youtu.be/dQw4w9WgXcQ"), "dQw4w9WgXcQ")
        XCTAssertEqual(YouTubeLiveService.extractVideoID(from: "https://www.youtube.com/live/dQw4w9WgXcQ?si=abc"), "dQw4w9WgXcQ")
        XCTAssertEqual(YouTubeLiveService.extractVideoID(from: "https://studio.youtube.com/video/dQw4w9WgXcQ/livestreaming"), "dQw4w9WgXcQ")
        XCTAssertNil(YouTubeLiveService.extractVideoID(from: "   "))

        final class MockChatTransport: YouTubeLiveHTTPTransport, @unchecked Sendable {
            func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
                let url = request.url!
                let json: [String: Any] = [
                    "nextPageToken": "page_2",
                    "pollingIntervalMillis": 500, // Should clamp to >= 2000 ms
                    "items": [
                        [
                            "id": "msg_1",
                            "snippet": [
                                "type": "textMessageEvent",
                                "displayMessage": "Hello from chat!",
                                "publishedAt": "2027-01-02T04:00:00Z"
                            ],
                            "authorDetails": [
                                "displayName": "Mod Alex",
                                "isChatOwner": false,
                                "isChatModerator": true,
                                "isChatSponsor": true
                            ]
                        ],
                        [
                            "id": "msg_2",
                            "snippet": [
                                "type": "superChatEvent",
                                "publishedAt": "2027-01-02T04:00:05.500Z",
                                "superChatDetails": [
                                    "amountDisplayString": "$25.00",
                                    "userComment": "Awesome stream!",
                                    "tier": 4
                                ]
                            ],
                            "authorDetails": [
                                "displayName": "Super Fan",
                                "isChatOwner": false,
                                "isChatModerator": false,
                                "isChatSponsor": true
                            ]
                        ]
                    ]
                ]
                let data = try JSONSerialization.data(withJSONObject: json)
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (data, response)
            }
        }

        let service = YouTubeLiveService(transport: MockChatTransport())
        let poll = try await service.fetchLiveChatMessages(
            accessToken: "token",
            liveChatID: "chat_123",
            pageToken: "page_1"
        )
        XCTAssertEqual(poll.nextPageToken, "page_2")
        XCTAssertEqual(poll.pollingIntervalMillis, 2_000)
        XCTAssertEqual(poll.messages.count, 2)

        XCTAssertEqual(poll.messages[0].authorName, "Mod Alex")
        XCTAssertTrue(poll.messages[0].isModerator)
        XCTAssertEqual(poll.messages[0].roleBadgeLabel, "MOD")
        XCTAssertFalse(poll.messages[0].isSuperChat)

        XCTAssertEqual(poll.messages[1].authorName, "Super Fan")
        XCTAssertTrue(poll.messages[1].isSuperChat)
        XCTAssertEqual(poll.messages[1].superChatAmountDisplay, "$25.00")
        XCTAssertEqual(poll.messages[1].messageText, "Awesome stream!")
        XCTAssertEqual(poll.messages[1].superChatAccentHex, "#FFB300")
    }

    func testBuild74LiveChatOverlayRendererAndSceneCompositor() throws {
        let renderer = LiveChatOverlayRenderer()
        let config = LiveChatLayerConfig(maxVisibleMessages: 5, fontSize: 22, showTimestamps: true, showBadges: true)
        let size = CGSize(width: 480, height: 640)

        let emptyFeed = renderer.renderScrollingFeed(messages: [], revision: 1, config: config, pixelSize: size)
        XCTAssertNotNil(emptyFeed)
        XCTAssertGreaterThan(emptyFeed?.extent.width ?? 0, 0)

        let sampleMessages = [
            LiveChatMessage(id: "m1", authorName: "Host", messageText: "Welcome everyone!", isOwner: true),
            LiveChatMessage(id: "m2", authorName: "VIP", messageText: "Great show!", isSuperChat: true, superChatAmountDisplay: "$5.00", superChatAccentHex: "#FFB300")
        ]
        let feedA = try XCTUnwrap(renderer.renderScrollingFeed(messages: sampleMessages, revision: 2, config: config, pixelSize: size))
        let feedB = try XCTUnwrap(renderer.renderScrollingFeed(messages: sampleMessages, revision: 2, config: config, pixelSize: size))
        XCTAssertTrue(feedA === feedB, "Scrolling chat feed should return cached CIImage for unchanged revision & size")

        let card = try XCTUnwrap(renderer.renderHighlightCard(message: sampleMessages[1], canvasSize: CGSize(width: 1920, height: 1080)))
        XCTAssertGreaterThan(card.extent.width, 100)
        XCTAssertGreaterThan(card.extent.height, 40)

        // End-to-end GPU SceneCompositor render with both a .liveChat layer and a highlighted lower-third comment
        let chatLayer = VideoLayer(
            name: "Live Chat",
            sourceType: .liveChat(config),
            frame: CGRect(x: 0.66, y: 0.14, width: 0.31, height: 0.72),
            zIndex: 1
        )
        let scene = Scene(name: "Live Stream", sourceMode: .videoFile, layers: [chatLayer])
        let compositor = SceneCompositor()
        let frameInput = CompositorFrameInput(
            liveChatMessages: sampleMessages,
            liveChatRevision: 2,
            highlightedChatMessage: sampleMessages[1]
        )
        let renderedBuffer = try compositor.renderFrame(
            scene: scene,
            globalLayers: [],
            resolution: .fhd1080p30,
            input: frameInput
        )
        XCTAssertEqual(CVPixelBufferGetWidth(renderedBuffer.pixelBuffer), 1920)
        XCTAssertEqual(CVPixelBufferGetHeight(renderedBuffer.pixelBuffer), 1080)
    }

    @MainActor
    func testBuild74AppStateLiveCommentsToggleDedupeAndShortcuts() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("CamSlamm_Build74_\(UUID().uuidString)")
        let state = AppState(store: JSONStore(baseDirectory: tempDir), startHardware: false)

        // Add Live Chat layer and verify Codable round-trip
        let chatLayer = state.addLiveChatOverlay(scope: .scene)
        let encoded = try JSONEncoder().encode(chatLayer)
        let decoded = try JSONDecoder().decode(VideoLayer.self, from: encoded)
        XCTAssertEqual(decoded.sourceType, chatLayer.sourceType)
        XCTAssertTrue(FloatingPanelManager.hasObjectSettings(for: decoded.sourceType))
        XCTAssertTrue(FloatingPanelManager.floatingWindowIDs.contains(CamSlammWindowID.liveComments))

        // Message deduplication & sample injection
        let sample1 = state.injectSampleLiveChatMessage(isSuperChat: false)
        let sample2 = state.injectSampleLiveChatMessage(isSuperChat: true)
        XCTAssertEqual(state.liveChatMessages.count, 2)
        XCTAssertTrue(sample2.isSuperChat)
        state.appendLiveChatMessages([sample1, sample2])
        XCTAssertEqual(state.liveChatMessages.count, 2, "Duplicate message IDs must be ignored")

        // Click-to-highlight toggles ON then OFF on second click
        XCTAssertNil(state.highlightedChatMessage)
        state.toggleHighlightChatMessage(sample2)
        XCTAssertEqual(state.highlightedChatMessage?.id, sample2.id)
        state.toggleHighlightChatMessage(sample2)
        XCTAssertNil(state.highlightedChatMessage)

        state.toggleHighlightChatMessage(sample1)
        XCTAssertEqual(state.highlightedChatMessage?.id, sample1.id)
        state.clearLiveChatMessages()
        XCTAssertTrue(state.liveChatMessages.isEmpty)
        XCTAssertNil(state.highlightedChatMessage)

        // Built-in Live Comments Window shortcut (⌘⌥C)
        let cmd = SoundEffectHotkey.commandBit
        let opt = SoundEffectHotkey.optionBit
        XCTAssertEqual(
            AppState.builtInHotkeyConflictDescription(keyCode: 8, modifierMask: opt | cmd),
            "Live Comments Window"
        )
    }

    // MARK: - Build 75: Web Widget Layer (Ecamm / OBS HTML-JS Widget Support)

    func testBuild75WebWidgetConfigNormalizationAndInjectionScript() throws {
        // Clamping & Codable round-trip
        let cfg = WebWidgetLayerConfig(
            urlString: "https://streamelements.com/overlay/abc/123",
            pixelWidth: 99_999,
            pixelHeight: 10,
            targetFPS: 120,
            customCSS: ".banner { font-size: 32px; }",
            transparentBackground: true
        )
        XCTAssertEqual(cfg.pixelWidth, 3840)
        XCTAssertEqual(cfg.pixelHeight, 90)
        XCTAssertEqual(cfg.targetFPS, 30)

        let encoded = try JSONEncoder().encode(cfg)
        let decoded = try JSONDecoder().decode(WebWidgetLayerConfig.self, from: encoded)
        XCTAssertEqual(decoded, cfg)

        // URL normalization accepts https, http, bare hostnames; rejects javascript/file/empty
        XCTAssertEqual(
            WebWidgetLayerLoader.normalizedRemoteURL(from: "https://widgets.example.com/clock.html")?.absoluteString,
            "https://widgets.example.com/clock.html"
        )
        XCTAssertEqual(
            WebWidgetLayerLoader.normalizedRemoteURL(from: "http://localhost:8080/overlay")?.absoluteString,
            "http://localhost:8080/overlay"
        )
        XCTAssertEqual(
            WebWidgetLayerLoader.normalizedRemoteURL(from: "overlay.example.com/timer")?.absoluteString,
            "https://overlay.example.com/timer"
        )
        XCTAssertNil(WebWidgetLayerLoader.normalizedRemoteURL(from: "javascript:alert(1)"))
        XCTAssertNil(WebWidgetLayerLoader.normalizedRemoteURL(from: "file:///etc/passwd"))
        XCTAssertNil(WebWidgetLayerLoader.normalizedRemoteURL(from: "   "))

        // Bootstrap script includes transparent CSS, custom CSS, and Ecamm/OBS shims
        let script = WebWidgetLayerLoader.buildInjectionScript(config: cfg)
        XCTAssertTrue(script.contains("window.obsstudio"))
        XCTAssertTrue(script.contains("window.ecamm"))
        XCTAssertTrue(script.contains("background-color: transparent !important"))
        XCTAssertTrue(script.contains(".banner { font-size: 32px; }"))
    }

    @MainActor
    func testBuild75WebWidgetLayerCompositorAndAppStateIntegration() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("CamSlamm_Build75_\(UUID().uuidString)")
        let state = AppState(store: JSONStore(baseDirectory: tempDir), startHardware: false)

        let cfg = WebWidgetLayerConfig(
            urlString: "https://widgets.example.com/countdown",
            pixelWidth: 800,
            pixelHeight: 450,
            targetFPS: 15,
            transparentBackground: true
        )
        let layer = state.addWebWidgetOverlay(scope: .scene, config: cfg, name: "Countdown Widget")
        XCTAssertEqual(layer.name, "Countdown Widget")
        XCTAssertFalse(layer.sourceType.supportsChromaKey)
        XCTAssertTrue(layer.sourceType.supportsLayerDropShadow)
        XCTAssertTrue(FloatingPanelManager.hasObjectSettings(for: layer.sourceType))
        XCTAssertTrue(FloatingPanelManager.floatingWindowIDs.contains(CamSlammWindowID.webWidgetSettings))

        // Codable round-trip of VideoLayer with .webWidget
        let encodedLayer = try JSONEncoder().encode(layer)
        let decodedLayer = try JSONDecoder().decode(VideoLayer.self, from: encodedLayer)
        XCTAssertEqual(decodedLayer.sourceType, .webWidget(cfg))

        // SceneCompositor renders both placeholder (when loading) and a supplied widget frame cleanly
        let scene = Scene(name: "Widget Scene", sourceMode: .videoFile, layers: [layer])
        let compositor = SceneCompositor()
        let placeholderBuffer = try compositor.renderFrame(
            scene: scene,
            globalLayers: [],
            resolution: .fhd1080p30,
            input: CompositorFrameInput()
        )
        XCTAssertEqual(CVPixelBufferGetWidth(placeholderBuffer.pixelBuffer), 1920)
        XCTAssertEqual(CVPixelBufferGetHeight(placeholderBuffer.pixelBuffer), 1080)

        let syntheticWidgetCI = CIImage(color: CIColor(red: 0.2, green: 0.7, blue: 0.9, alpha: 0.85))
            .cropped(to: CGRect(x: 0, y: 0, width: 800, height: 450))
        let widgetBuffer = try compositor.renderFrame(
            scene: scene,
            globalLayers: [],
            resolution: .fhd1080p30,
            input: CompositorFrameInput(webWidgetImages: [layer.id: SendableCIImage(image: syntheticWidgetCI)])
        )
        XCTAssertEqual(CVPixelBufferGetWidth(widgetBuffer.pixelBuffer), 1920)
        XCTAssertEqual(CVPixelBufferGetHeight(widgetBuffer.pixelBuffer), 1080)
    }

    // MARK: - Build 76 (v0.3): Menu Icons, Master Mix Mute Warning & Right-Aligned Scene Pop-Up Shortcuts

    @MainActor
    func testBuild76AudioMuteWarningsMasterToggleAndSceneShortcuts() {
        // Warning text permutations & shortcut ordering (Master Mix first when both muted)
        XCTAssertNil(AppState.audioMuteWarningText(isPrimaryMuted: false, isMasterMuted: false))
        XCTAssertEqual(
            AppState.audioMuteWarningText(isPrimaryMuted: true, isMasterMuted: false),
            "⚠️ Primary Mic Muted (⌘⇧M)"
        )
        XCTAssertEqual(
            AppState.audioMuteWarningText(isPrimaryMuted: false, isMasterMuted: true),
            "⚠️ Master Mix Audio is Muted (⌘⌥M)"
        )
        XCTAssertEqual(
            AppState.audioMuteWarningText(isPrimaryMuted: true, isMasterMuted: true),
            "⚠️ Primary & Master Mix Audio is Muted (⌘⌥M / ⌘⇧M)"
        )

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("CamSlamm_Build76_\(UUID().uuidString)")
        let state = AppState(store: JSONStore(baseDirectory: tempDir), startHardware: false)
        XCTAssertFalse(state.isMasterMixMuted)
        XCTAssertNil(state.audioMuteWarningMessage)

        state.toggleMuteMasterMix()
        XCTAssertTrue(state.isMasterMixMuted)
        XCTAssertEqual(state.audioMuteWarningMessage, "⚠️ Master Mix Audio is Muted (⌘⌥M)")
        XCTAssertEqual(state.liveAudioMuteWarningMessage, "⚠️ Master Mix Audio is Muted (⌘⌥M)")

        state.toggleMuteMasterMix()
        XCTAssertFalse(state.isMasterMixMuted)
        XCTAssertNil(state.audioMuteWarningMessage)

        // Built-in ⌘⌥M shortcut registered for Mute / Unmute Master Mix Audio
        let cmd = SoundEffectHotkey.commandBit
        let opt = SoundEffectHotkey.optionBit
        XCTAssertEqual(
            AppState.builtInHotkeyConflictDescription(keyCode: 46, modifierMask: opt | cmd),
            "Mute / Unmute Master Mix Audio"
        )

        // Scene hotkey -> SwiftUI KeyboardShortcut conversion for native right-aligned menu column
        let sceneHotkey0 = SoundEffectHotkey(keyCode: 29, modifierMask: cmd | opt, keyLabel: "0")
        let swiftUIShortcut = MainStudioWindowView.swiftUIKeyboardShortcut(for: sceneHotkey0)
        XCTAssertNotNil(swiftUIShortcut)
        XCTAssertEqual(swiftUIShortcut?.key, "0")
        XCTAssertEqual(swiftUIShortcut?.modifiers, [.command, .option])
    }

    // MARK: - Build 77 (v0.3): Off-Canvas Layer Bounds, Alignment Hints, Size Window Overhaul & Floating Panel Esc/Shift-Return

    @MainActor
    func testBuild77OffCanvasBoundsAlignmentGuidesAspectLockAndPanelShortcuts() {
        let canvas = CGSize(width: 1920, height: 1080)

        // 1. Negative & off-canvas pixel coordinates round-trip cleanly + Put Center rescues offscreen layers
        let offscreenFrame = LayerGeometryMath.frame(fromSizeX: -240, y: -120, width: 640, height: 360, canvasSize: canvas)
        let offscreenBox = LayerGeometryMath.sizePixels(for: offscreenFrame, canvasSize: canvas)
        XCTAssertEqual(offscreenBox.left, -240)
        XCTAssertEqual(offscreenBox.top, -120)
        XCTAssertEqual(offscreenBox.right, 400)
        XCTAssertEqual(offscreenBox.bottom, 240)
        XCTAssertEqual(offscreenBox.width, 640)
        XCTAssertEqual(offscreenBox.height, 360)

        let nudgedFurtherOff = LayerGeometryMath.nudgingLocation(frame: offscreenFrame, canvasSize: canvas, dxPixels: -10, dyPixels: -10)
        let nudgedBox = LayerGeometryMath.sizePixels(for: nudgedFurtherOff, canvasSize: canvas)
        XCTAssertEqual(nudgedBox.left, -250)
        XCTAssertEqual(nudgedBox.top, -130)

        let centered = LayerGeometryMath.centeringFrame(frame: nudgedFurtherOff)
        let centeredBox = LayerGeometryMath.sizePixels(for: centered, canvasSize: canvas)
        XCTAssertEqual(centeredBox.left, (1920 - 640) / 2)
        XCTAssertEqual(centeredBox.top, (1080 - 360) / 2)
        XCTAssertEqual(centeredBox.width, 640)
        XCTAssertEqual(centeredBox.height, 360)

        // 2. Locked aspect ratio (16:9) enforced across ALL 6 size fields (top, left, bottom, right, width, height)
        let ratio16x9: CGFloat = 16.0 / 9.0
        let base = LayerGeometryMath.frame(fromSizeX: 200, y: 100, width: 640, height: 360, canvasSize: canvas)

        let byLeft = LayerGeometryMath.updatingSize(frame: base, canvasSize: canvas, left: 40, lockAspectRatio: true, aspectRatio: ratio16x9)
        let byLeftBox = LayerGeometryMath.sizePixels(for: byLeft, canvasSize: canvas)
        XCTAssertEqual(byLeftBox.right, 840) // right edge anchored
        XCTAssertEqual(byLeftBox.width, 800)
        XCTAssertEqual(byLeftBox.height, 450)

        let byTop = LayerGeometryMath.updatingSize(frame: base, canvasSize: canvas, top: -80, lockAspectRatio: true, aspectRatio: ratio16x9)
        let byTopBox = LayerGeometryMath.sizePixels(for: byTop, canvasSize: canvas)
        XCTAssertEqual(byTopBox.bottom, 460) // bottom edge anchored, top extends negative off-canvas
        XCTAssertEqual(byTopBox.height, 540)
        XCTAssertEqual(byTopBox.width, 960)

        let byBottom = LayerGeometryMath.updatingSize(frame: base, canvasSize: canvas, bottom: 820, lockAspectRatio: true, aspectRatio: ratio16x9)
        let byBottomBox = LayerGeometryMath.sizePixels(for: byBottom, canvasSize: canvas)
        XCTAssertEqual(byBottomBox.height, 720)
        XCTAssertEqual(byBottomBox.width, 1280)

        let byRight = LayerGeometryMath.updatingSize(frame: base, canvasSize: canvas, right: 1480, lockAspectRatio: true, aspectRatio: ratio16x9)
        let byRightBox = LayerGeometryMath.sizePixels(for: byRight, canvasSize: canvas)
        XCTAssertEqual(byRightBox.width, 1280)
        XCTAssertEqual(byRightBox.height, 720)

        // 3. Canvas resize & AppState nudge allow edges outside 0...1
        let resizedPastLeft = LayerResizeMath.resizedFrame(
            startFrame: CGRect(x: 0.05, y: 0.1, width: 0.3, height: 0.3),
            translation: CGSize(width: -200, height: 0),
            canvasSize: canvas,
            anchor: .left,
            lockAspectRatio: false,
            fromCenter: false
        )
        XCTAssertLessThan(resizedPastLeft.minX, 0.0)

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("CamSlamm_Build77_\(UUID().uuidString)")
        let state = AppState(store: JSONStore(baseDirectory: tempDir), startHardware: false)
        state.addTextOverlay(scope: .scene)
        let layerID = state.editableScene.layers.last!.id
        state.setLayerSelection(ids: [layerID], primaryID: layerID, anchorID: layerID, scope: .scene)
        var layer = state.layer(withID: layerID, scope: .scene)!
        layer.frame = CGRect(x: 0.01, y: 0.01, width: 0.3, height: 0.2)
        state.updateLayer(layer, scope: .scene, persist: false)
        state.nudgeSelectedOverlay(dx: -0.1, dy: -0.1)
        let nudgedLayer = state.layer(withID: layerID, scope: .scene)!
        XCTAssertLessThan(nudgedLayer.frame.minX, 0.0)
        XCTAssertLessThan(nudgedLayer.frame.minY, 0.0)

        // 4. Alignment-Indicator Hint Lines: solid canvas center + 50% dashed peer centers & edges (cropped + multi-select)
        let peerUncropped = CGRect(x: 0.10, y: 0.10, width: 0.40, height: 0.40) // full center (0.30, 0.30)
        let peerCrop = LayerCropInsets(top: 0.0, left: 0.5, right: 0.0, bottom: 0.0) // cropped visible x: 0.30...0.50, midX: 0.40
        let peerVisible = peerCrop.visibleCanvasFrame(for: peerUncropped)
        XCTAssertEqual(peerVisible.minX, 0.30, accuracy: 0.0001)
        XCTAssertEqual(peerVisible.midX, 0.40, accuracy: 0.0001)

        func hasGuide(_ guides: [AlignmentGuideLine], axis: AlignmentGuideAxis, style: AlignmentGuideStyle, pos: CGFloat) -> Bool {
            guides.contains { guide in
                guide.axis == axis && guide.style == style && abs(guide.normalizedPosition - pos) < 0.001
            }
        }

        // Drag mode: active centered vertically at canvas 0.5 AND aligned horizontally with peer's cropped midX (0.40)
        let draggedActive = CGRect(x: 0.30, y: 0.40, width: 0.20, height: 0.20) // midX=0.40, midY=0.50
        let dragGuides = LayerAlignmentGuideCalculator.guides(
            activeRects: [draggedActive],
            peerRects: [peerVisible],
            mode: .drag
        )
        XCTAssertTrue(hasGuide(dragGuides, axis: .horizontal, style: .canvasCenterSolid, pos: 0.50))
        XCTAssertTrue(hasGuide(dragGuides, axis: .vertical, style: .peerDashed, pos: 0.40))

        // Resize/Crop mode with multi-select: matches cropped peer edges AND centers across all active objects
        let activeA = CGRect(x: 0.30, y: 0.60, width: 0.15, height: 0.15) // minX matches peerVisible.minX (0.30)
        let activeB = CGRect(x: 0.50, y: 0.20, width: 0.20, height: 0.20) // minX matches peerVisible.maxX (0.50), midY matches peerVisible.midY (0.30)
        let resizeGuides = LayerAlignmentGuideCalculator.guides(
            activeRects: [activeA, activeB],
            peerRects: [peerVisible],
            mode: .resizeOrCrop
        )
        XCTAssertTrue(hasGuide(resizeGuides, axis: .vertical, style: .peerDashed, pos: 0.30))
        XCTAssertTrue(hasGuide(resizeGuides, axis: .vertical, style: .peerDashed, pos: 0.50))
        XCTAssertTrue(hasGuide(resizeGuides, axis: .horizontal, style: .peerDashed, pos: 0.30))

        // 5. FloatingPanelManager keyDown handler registration persists & routes Esc/Shift-Return cleanly
        let testPanelID = "camslamm.test.panel.\(UUID().uuidString)"
        var handledKeyCodes: [UInt16] = []
        FloatingPanelManager.shared.setKeyDownHandler(for: testPanelID) { event in
            handledKeyCodes.append(event.keyCode)
            return true
        }
        defer { FloatingPanelManager.shared.setKeyDownHandler(for: testPanelID, handler: nil) }
        XCTAssertTrue(FloatingPanelManager.shared.hasKeyDownHandler(for: testPanelID))

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.identifier = NSUserInterfaceItemIdentifier(testPanelID)
        window.orderFront(nil)
        defer { window.orderOut(nil) }

        if let escEvent = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "\u{1b}",
            charactersIgnoringModifiers: "\u{1b}",
            isARepeat: false,
            keyCode: 53
        ) {
            XCTAssertTrue(FloatingPanelManager.shared.handleKeyDownEvent(escEvent, in: window))
            XCTAssertEqual(handledKeyCodes, [53])
        }
    }

    // MARK: - Build 79 (v0.3): Shareable Scene Folders, Auto-Linking (Top + 1 Subfolder) & Bidirectional Finder Drag-and-Drop

    @MainActor
    func testBuild79ShareableSceneExportAutoLinkAndFinderDragExports() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("CamSlamm_Build79_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        // Create source media files: image, movie, local HTML widget, and audio clip
        let sourceDir = tempRoot.appendingPathComponent("SourceAssets", isDirectory: true)
        try fm.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        let imgURL = sourceDir.appendingPathComponent("logo.png")
        let movURL = sourceDir.appendingPathComponent("intro.mp4")
        let htmlURL = sourceDir.appendingPathComponent("ticker.html")
        let sfxDir = sourceDir.appendingPathComponent("MySFX", isDirectory: true)
        try fm.createDirectory(at: sfxDir, withIntermediateDirectories: true)
        let wavURL = sfxDir.appendingPathComponent("ding.wav")

        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: imgURL)
        try Data("fake-movie-payload".utf8).write(to: movURL)
        try Data("<html><body>Ticker</body></html>".utf8).write(to: htmlURL)
        try Data("RIFF0000WAVE".utf8).write(to: wavURL)

        let imgBookmark = try BookmarkHelper.createBookmark(for: imgURL)
        let movBookmark = try BookmarkHelper.createBookmark(for: movURL)
        let htmlBookmark = try BookmarkHelper.createBookmark(for: htmlURL)

        let imgLayer = VideoLayer(
            name: "Logo",
            sourceType: .image(bookmark: imgBookmark),
            originalFileName: "logo.png"
        )
        let movLayer = VideoLayer(
            name: "Intro",
            sourceType: .video(bookmark: movBookmark, options: VideoPlaybackOptions()),
            originalFileName: "intro.mp4"
        )
        let widgetLayer = VideoLayer(
            name: "Ticker",
            sourceType: .webWidget(WebWidgetLayerConfig(urlString: "", localFileBookmark: htmlBookmark, localFileName: "ticker.html")),
            originalFileName: "ticker.html"
        )
        let scene = Scene(name: "Shared Studio", layers: [imgLayer, movLayer, widgetLayer])

        // 1. Export Shareable Scene Folder WITH full movie copies (default true)
        let exportParent = tempRoot.appendingPathComponent("Exports", isDirectory: true)
        try fm.createDirectory(at: exportParent, withIntermediateDirectories: true)

        let fullResult = try SceneMediaSharingService.exportShareableSceneFolder(
            scene: scene,
            toParentFolder: exportParent,
            includeFullMovieFiles: true
        )
        XCTAssertTrue(fm.fileExists(atPath: fullResult.sceneFileURL.path))
        XCTAssertEqual(fullResult.copiedAssetCount, 3)
        XCTAssertEqual(fullResult.movieAliasCount, 0)
        XCTAssertTrue(fullResult.missingFileNames.isEmpty)

        // 2. Export Shareable Scene Folder with Movie Aliases (includeFullMovieFiles: false)
        let aliasResult = try SceneMediaSharingService.exportShareableSceneFolder(
            scene: scene,
            toParentFolder: exportParent,
            includeFullMovieFiles: false
        )
        XCTAssertEqual(aliasResult.copiedAssetCount, 2) // logo.png + ticker.html
        XCTAssertEqual(aliasResult.movieAliasCount, 1)  // intro.mp4 as Finder Alias
        let exportedMovieURL = aliasResult.folderURL
            .appendingPathComponent(SceneMediaSharingService.defaultMediaSubfolderName, isDirectory: true)
            .appendingPathComponent("intro.mp4")
        let movieAliasFlag = (try? exportedMovieURL.resourceValues(forKeys: [.isAliasFileKey]).isAliasFile) == true
        XCTAssertTrue(movieAliasFlag)

        // 3. Indexing strictly covers top-level + 1 subfolder deep (ignores depth 2+)
        let sharedRoot = tempRoot.appendingPathComponent("SharedOnOtherMac", isDirectory: true)
        let sub1 = sharedRoot.appendingPathComponent("Assets", isDirectory: true)
        let sub2 = sub1.appendingPathComponent("TooDeep", isDirectory: true)
        try fm.createDirectory(at: sub2, withIntermediateDirectories: true)
        let topImg = sharedRoot.appendingPathComponent("logo.png")
        let sub1Mov = sub1.appendingPathComponent("intro.mp4")
        let sub1HTML = sub1.appendingPathComponent("ticker.html")
        let depth2Img = sub2.appendingPathComponent("deep.png")
        try Data([1, 2, 3]).write(to: topImg)
        try Data("mov".utf8).write(to: sub1Mov)
        try Data("<html></html>".utf8).write(to: sub1HTML)
        try Data([9, 9]).write(to: depth2Img)

        let indexed = SceneMediaSharingService.indexMediaFiles(inRootFolder: sharedRoot)
        XCTAssertNotNil(SceneMediaSharingService.matchEntry(fileName: "logo.png", in: indexed))
        XCTAssertNotNil(SceneMediaSharingService.matchEntry(fileName: "intro.mp4", in: indexed))
        XCTAssertNotNil(SceneMediaSharingService.matchEntry(fileName: "ticker.html", in: indexed))
        XCTAssertNil(SceneMediaSharingService.matchEntry(fileName: "deep.png", in: indexed))

        // 4. Relink broken bookmarks (simulating scene opened on another Mac)
        let brokenData = Data("broken-bookmark-from-other-mac".utf8)
        let brokenScene = Scene(
            name: "Imported Shared",
            layers: [
                VideoLayer(name: "Logo", sourceType: .image(bookmark: brokenData), originalFileName: "logo.png"),
                VideoLayer(name: "Intro", sourceType: .video(bookmark: brokenData, options: VideoPlaybackOptions()), originalFileName: "intro.mp4"),
                VideoLayer(name: "Ticker", sourceType: .webWidget(WebWidgetLayerConfig(localFileBookmark: brokenData, localFileName: "ticker.html")), originalFileName: "ticker.html"),
                VideoLayer(name: "DeepOnly", sourceType: .image(bookmark: brokenData), originalFileName: "deep.png")
            ]
        )
        XCTAssertTrue(SceneMediaSharingService.hasUnresolvedMedia(in: brokenScene))
        let relinked = SceneMediaSharingService.relinkSceneMedia(scene: brokenScene, searchRootFolder: sharedRoot)
        XCTAssertEqual(relinked.relinkedCount, 3)
        XCTAssertEqual(relinked.stillMissingFileNames, ["deep.png"])

        // 5. Finder drag-out: copy for Image & Web Widget; native Finder Alias for Movie; copies for Sound & Sound Folder
        let dragImg = try FinderDragExportHelper.prepareLayerExportForFinder(layer: imgLayer, stagingRoot: tempRoot)
        XCTAssertEqual(dragImg.url.lastPathComponent, "logo.png")
        XCTAssertTrue(fm.fileExists(atPath: dragImg.url.path))
        XCTAssertNotEqual((try? dragImg.url.resourceValues(forKeys: [.isAliasFileKey]).isAliasFile), true)

        let dragMov = try FinderDragExportHelper.prepareLayerExportForFinder(layer: movLayer, stagingRoot: tempRoot)
        XCTAssertEqual(dragMov.utType, .aliasFile)
        XCTAssertEqual((try? dragMov.url.resourceValues(forKeys: [.isAliasFileKey]).isAliasFile), true)

        let dragWidget = try FinderDragExportHelper.prepareLayerExportForFinder(layer: widgetLayer, stagingRoot: tempRoot)
        XCTAssertEqual(dragWidget.url.lastPathComponent, "ticker.html")
        XCTAssertEqual(dragWidget.utType, .html)

        // 6. AppState: dropping .html Web Widget & Finder Sound Folder
        let storeDir = tempRoot.appendingPathComponent("Store", isDirectory: true)
        let state = AppState(store: JSONStore(baseDirectory: storeDir), startHardware: false)
        XCTAssertEqual(AppState.classifyDroppedMediaURL(htmlURL), .webWidget)
        XCTAssertTrue(state.addDroppedMediaFiles(urls: [htmlURL], scope: .scene))
        let addedWidget = state.editableScene.layers.last
        XCTAssertEqual(addedWidget?.originalFileName, "ticker.html")
        if case .webWidget(let cfg) = addedWidget?.sourceType {
            XCTAssertEqual(cfg.localFileName, "ticker.html")
            XCTAssertNotNil(cfg.localFileBookmark)
        } else {
            XCTFail("Expected .webWidget layer when dropping .html file")
        }

        let importedSoundCount = state.addDroppedSoundEffectURLs([sfxDir], intoFolderID: nil)
        XCTAssertEqual(importedSoundCount, 1)
        let linkedFolder = try XCTUnwrap(state.activeProfile.soundEffectFolders.first)
        XCTAssertTrue(linkedFolder.isFinderLinked)
        XCTAssertEqual(linkedFolder.sourceFolderName, "MySFX")
        let importedSound = try XCTUnwrap(state.activeProfile.soundEffects.first)
        XCTAssertEqual(importedSound.originalFileName, "ding.wav")

        let dragSound = try FinderDragExportHelper.prepareSoundExportForFinder(item: importedSound, stagingRoot: tempRoot)
        XCTAssertEqual(dragSound.url.lastPathComponent, "ding.wav")

        let dragFolderURL = try FinderDragExportHelper.prepareSoundFolderExportForFinder(
            folder: linkedFolder,
            sounds: [importedSound],
            stagingRoot: tempRoot
        )
        XCTAssertTrue(fm.fileExists(atPath: dragFolderURL.appendingPathComponent("ding.wav").path))
    }

    // MARK: - Build 80 (v0.3): Missing Media Overlays, Smart Sibling Relink & Recheck Media Links

    @MainActor
    func testBuild80MissingMediaDetectionSmartSiblingRelinkAndRecheck() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("CamSlamm_Build80_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        // Prepare a recovery folder containing Movie, Image, GIF, Web Widget, and Sound Folder + Sound
        let recoveryDir = tempRoot.appendingPathComponent("RecoveredMedia", isDirectory: true)
        let sfxFolder = recoveryDir.appendingPathComponent("ShowSFX", isDirectory: true)
        try fm.createDirectory(at: sfxFolder, withIntermediateDirectories: true)

        let imgURL = recoveryDir.appendingPathComponent("banner.png")
        let gifURL = recoveryDir.appendingPathComponent("sparkle.gif")
        let movURL = recoveryDir.appendingPathComponent("clip.mp4")
        let htmlURL = recoveryDir.appendingPathComponent("score.html")
        let wavURL = sfxFolder.appendingPathComponent("horn.wav")

        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: imgURL)
        try Data("GIF89a".utf8).write(to: gifURL)
        try Data("movie-bytes".utf8).write(to: movURL)
        try Data("<html></html>".utf8).write(to: htmlURL)
        try Data("RIFF0000WAVE".utf8).write(to: wavURL)

        let broken = Data("broken-bookmark".utf8)
        let imgLayer = VideoLayer(name: "Banner", sourceType: .image(bookmark: broken), originalFileName: "banner.png")
        let gifLayer = VideoLayer(name: "Sparkle", sourceType: .image(bookmark: broken), originalFileName: "sparkle.gif")
        let movLayer = VideoLayer(name: "Clip", sourceType: .video(bookmark: broken, options: VideoPlaybackOptions()), originalFileName: "clip.mp4")
        let widgetLayer = VideoLayer(
            name: "Score",
            sourceType: .webWidget(WebWidgetLayerConfig(urlString: "", localFileBookmark: broken, localFileName: "score.html")),
            originalFileName: "score.html"
        )
        let missingFolder = SoundEffectFolder(name: "ShowSFX", sourceFolderName: "ShowSFX", sourceFolderBookmark: broken)
        let missingSound = SoundEffectItem(
            name: "Horn",
            bookmark: broken,
            originalFileName: "horn.wav",
            folderID: missingFolder.id,
            durationSeconds: 1.5
        )

        let storeDir = tempRoot.appendingPathComponent("Store", isDirectory: true)
        let state = AppState(store: JSONStore(baseDirectory: storeDir), startHardware: false)
        var profile = state.activeProfile
        profile.scenes[0].layers = [imgLayer, gifLayer, movLayer, widgetLayer]
        profile.soundEffectFolders = [missingFolder]
        profile.soundEffects = [missingSound]
        state.activeProfile = profile
        state.selectScene(profile.scenes[0])

        // 1. Verify exact missing media classification, messages & Locate button labels
        let initialHealth = state.refreshMediaLinkHealth()
        XCTAssertTrue(state.hasAnyMissingMedia)
        XCTAssertEqual(initialHealth.missingLayersByID.count, 4)
        XCTAssertEqual(initialHealth.missingLayersByID[imgLayer.id]?.kind, .image)
        XCTAssertEqual(initialHealth.missingLayersByID[imgLayer.id]?.warningMessage, "⚠️ Missing Media: banner.png")
        XCTAssertEqual(initialHealth.missingLayersByID[imgLayer.id]?.kind.locateButtonTitle, "Locate Image...")

        XCTAssertEqual(initialHealth.missingLayersByID[gifLayer.id]?.kind, .gif)
        XCTAssertEqual(initialHealth.missingLayersByID[gifLayer.id]?.kind.locateButtonTitle, "Locate GIF...")

        XCTAssertEqual(initialHealth.missingLayersByID[movLayer.id]?.kind, .movie)
        XCTAssertEqual(initialHealth.missingLayersByID[movLayer.id]?.kind.locateButtonTitle, "Locate Movie...")

        XCTAssertEqual(initialHealth.missingLayersByID[widgetLayer.id]?.kind, .webWidget)
        XCTAssertEqual(initialHealth.missingLayersByID[widgetLayer.id]?.kind.locateButtonTitle, "Locate Web Widget...")

        XCTAssertTrue(initialHealth.missingSoundIDs.contains(missingSound.id))
        XCTAssertTrue(initialHealth.missingSoundFolderIDs.contains(missingFolder.id))

        // 2. Smart Sibling Relink: locating ONE file (banner.png) automatically reconciles all other missing files in the same folder + 1 subfolder deep
        let siblingRelinked = state.relinkMissingLayer(layerID: imgLayer.id, scope: .scene, toFileURL: imgURL)
        XCTAssertEqual(siblingRelinked, 5) // sparkle.gif + clip.mp4 + score.html + ShowSFX folder + horn.wav
        XCTAssertFalse(state.hasAnyMissingMedia)
        XCTAssertEqual(state.mediaLinkHealth.totalMissingCount, 0)

        // 3. Recheck Media Links: simulate a file temporarily moved away then restored, and verify non-interactive recheck
        try fm.removeItem(at: imgURL)
        _ = state.refreshMediaLinkHealth()
        XCTAssertTrue(state.hasAnyMissingMedia)
        XCTAssertNotNil(state.mediaLinkHealth.missingLayersByID[imgLayer.id])

        // Put the file back in place -> Recheck Media Links clears the missing warning
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: imgURL)
        _ = state.recheckMediaLinks(promptIfStillMissing: false)
        XCTAssertFalse(state.hasAnyMissingMedia)
    }
}









