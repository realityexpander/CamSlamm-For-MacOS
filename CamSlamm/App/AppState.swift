import AppKit
import CoreGraphics
import CoreMedia
import Foundation
import Observation
import os
import UniformTypeIdentifiers

public enum OverlayScope: Sendable, Equatable {
    case global // "SHOW IN ALL SCENES"
    case scene  // "SHOW IN CURRENT SCENE"
}

/// Central `@Observable @MainActor` coordinator wiring Modules 1–4 into CamSlamm's multi-window SwiftUI workspace.
@Observable
@MainActor
public final class AppState {
    // MARK: - Persisted Domain State

    public var profiles: [Profile] = []
    public var activeProfileID: UUID
    public var selectedLayerID: UUID?
    public var selectedLayerScope: OverlayScope = .scene
    public var lastPlayedVideoBookmark: Data?

    // MARK: - Live UI State

    public private(set) var previewImage: CGImage?
    public private(set) var audioSnapshot: AudioMixerSnapshot = .empty
    public private(set) var recordingSnapshot: RecordingStatusSnapshot = .idle
    public var isChromeHiddenByToggle: Bool = false
    public var isFnHeld: Bool = false
    public var showPaywallSheet: Bool = false
    public var showPermissionsSheet: Bool = false
    public private(set) var screenRecordingGranted: Bool = false
    public var statusBannerMessage: String?
    public var isHeadphoneMonitoringEnabled: Bool = false
    public var activeSceneSearchText: String = ""
    public var activeOverlaySearchText: String = ""
    public private(set) var hasCopiedOverlay: Bool = false

    public var isChromeHidden: Bool {
        isChromeHiddenByToggle || isFnHeld
    }

    public var hasEssentialPermissions: Bool {
        cameraManager.authorizationStatus == .authorized &&
        audioCaptureManager.authorizationStatus == .authorized
    }

    // MARK: - Subsystem Services

    @ObservationIgnored public let store: JSONStore
    @ObservationIgnored public let audioMixer: AudioMixerEngine
    @ObservationIgnored public let cameraManager: CameraCaptureManager
    @ObservationIgnored public let audioCaptureManager: AudioCaptureManager
    @ObservationIgnored public let screenCaptureManager: ScreenCaptureManager
    @ObservationIgnored public let imageLoader: ImageLayerLoader
    @ObservationIgnored public let videoLoader: VideoLayerLoader
    @ObservationIgnored public let textRenderer: TextLayerRenderer
    @ObservationIgnored public let compositorEngine: CompositorEngine
    @ObservationIgnored public let recordingEngine: RecordingEngine
    @ObservationIgnored public let oauthManager: GoogleOAuthManager
    @ObservationIgnored public let uploadQueueManager: UploadQueueManager
    @ObservationIgnored public let subscriptionManager: SubscriptionManager
    @ObservationIgnored public let windowLayoutManager: WindowLayoutManager
    @ObservationIgnored public let hotkeyMonitor: KeyboardShortcutMonitor
    public let presentation: ScenePresentationController

    @ObservationIgnored private let startHardwareEnabled: Bool
    @ObservationIgnored private var undoStack: [[Profile]] = []
    @ObservationIgnored private var redoStack: [[Profile]] = []
    @ObservationIgnored private var copiedLayer: VideoLayer?
    @ObservationIgnored private nonisolated let previewBusy = OSAllocatedUnfairLock<Bool>(initialState: false)

    // MARK: - Init

    public init(
        store: JSONStore = JSONStore(),
        startHardware: Bool = true
    ) {
        self.startHardwareEnabled = startHardware
        self.store = store
        self.audioMixer = AudioMixerEngine()
        self.cameraManager = CameraCaptureManager()
        self.audioCaptureManager = AudioCaptureManager(mixer: audioMixer)
        self.screenCaptureManager = ScreenCaptureManager(mixer: audioMixer)
        self.imageLoader = ImageLayerLoader()
        self.videoLoader = VideoLayerLoader(mixer: audioMixer)
        self.textRenderer = TextLayerRenderer()
        self.compositorEngine = CompositorEngine(
            cameraFrameStore: cameraManager.frameStore,
            screenFrameStore: screenCaptureManager.frameStore,
            imageLoader: imageLoader,
            videoLoader: videoLoader,
            textRenderer: textRenderer
        )
        self.recordingEngine = RecordingEngine(store: store)

        let oauthConfig = GoogleOAuthConfig.fromMainBundle()
            ?? GoogleOAuthConfig(clientID: "CONFIGURE_CLIENT_ID.apps.googleusercontent.com")
        self.oauthManager = GoogleOAuthManager(config: oauthConfig)
        self.uploadQueueManager = UploadQueueManager(store: store, oauthManager: oauthManager)
        self.subscriptionManager = SubscriptionManager(startListening: startHardware)
        self.windowLayoutManager = WindowLayoutManager()
        self.hotkeyMonitor = KeyboardShortcutMonitor()

        let defaultScene = Scene(name: "Main Camera", sourceMode: .camera)
        let defaultProfile = Profile(name: "Default Channel", scenes: [defaultScene])
        self.profiles = [defaultProfile]
        self.activeProfileID = defaultProfile.id
        self.presentation = ScenePresentationController(initialScene: defaultScene)

        wireCallbacks()
        if startHardware {
            startEngines()
        }
    }

    // MARK: - Active Profile & Scene Accessors

    public var activeProfileIndex: Int {
        profiles.firstIndex(where: { $0.id == activeProfileID }) ?? 0
    }

    public var activeProfile: Profile {
        get {
            guard !profiles.isEmpty else {
                return Profile(name: "Default Channel", scenes: [Scene(name: "Main Camera")])
            }
            return profiles[activeProfileIndex]
        }
        set {
            guard !profiles.isEmpty else {
                profiles = [newValue]
                activeProfileID = newValue.id
                return
            }
            profiles[activeProfileIndex] = newValue
            syncRenderPlan()
            persistProfilesAsync()
        }
    }

    public var editableScene: Scene {
        presentation.editableScene
    }

    public var selectedLayer: VideoLayer? {
        guard let id = selectedLayerID else { return nil }
        switch selectedLayerScope {
        case .global:
            return activeProfile.globalLayers.first(where: { $0.id == id })
        case .scene:
            return editableScene.layers.first(where: { $0.id == id })
        }
    }

    // MARK: - Lifecycle & Persistence

    public func bootstrap() async {
        do {
            let loaded = try await store.loadProfiles()
            if !loaded.isEmpty {
                profiles = loaded
                activeProfileID = loaded[0].id
                if let firstScene = loaded[0].scenes.first {
                    presentation.selectScene(firstScene)
                }
            }
            try await uploadQueueManager.load()
            preloadActiveAssets()
            if startHardwareEnabled {
                await refreshPermissionsAndDevices()
                if !hasEssentialPermissions {
                    showPermissionsSheet = true
                }
            } else {
                syncRenderPlan()
                await syncHardwareForActiveScene()
            }
        } catch {
            statusBannerMessage = "Loaded defaults (\(error.localizedDescription))"
        }
    }

    // MARK: - Permissions & Device Auto-Selection

    public func refreshPermissionsAndDevices() async {
        cameraManager.refreshDevices()
        audioCaptureManager.refreshDevices()
        screenRecordingGranted = CGPreflightScreenCaptureAccess()
        autoSelectPrimaryCameraIfNeeded()
        syncRenderPlan()
        await syncHardwareForActiveScene()
    }

    public func requestCameraPermission() async {
        _ = await cameraManager.requestPermissionAndRefresh()
        autoSelectPrimaryCameraIfNeeded()
        syncRenderPlan()
        await syncHardwareForActiveScene()
    }

    public func requestMicrophonePermission() async {
        _ = await audioCaptureManager.requestPermissionAndRefresh()
        await syncHardwareForActiveScene()
    }

    public func requestScreenRecordingPermission() {
        _ = CGRequestScreenCaptureAccess()
        screenRecordingGranted = CGPreflightScreenCaptureAccess()
    }

    /// Ensures a scene in `.camera` mode automatically binds to the first detected camera
    /// if none is currently selected (or if a previously saved device ID is no longer connected).
    public func autoSelectPrimaryCameraIfNeeded() {
        guard editableScene.sourceMode == .camera,
              let firstCam = cameraManager.availableCameras.first else {
            return
        }
        let availableIDs = Set(cameraManager.availableCameras.map(\.id))
        let hasValidSelection = editableScene.primaryCameraDeviceIDs.contains(where: { availableIDs.contains($0) })
        guard !hasValidSelection else { return }

        let updated = presentation.updateEditableScene(ignoreLock: true) { scene in
            scene.primaryCameraDeviceIDs = [firstCam.id]
        }
        if updated {
            commitEditableSceneIntoProfileIfLive()
        }
    }

    public func startEngines() {
        audioMixer.start()
        compositorEngine.start()
        hotkeyMonitor.onAction = { [weak self] action in
            self?.handleCanvasHotkey(action)
        }
        hotkeyMonitor.onFnHoldChanged = { [weak self] held in
            self?.isFnHeld = held
        }
        hotkeyMonitor.start()
        syncRenderPlan()
    }

    public func stopEngines() {
        hotkeyMonitor.stop()
        compositorEngine.stop()
        audioMixer.stop()
        cameraManager.stopAllCameras()
        audioCaptureManager.stopAllMicrophones()
    }

    // MARK: - Undo / Redo

    public var canUndo: Bool { !undoStack.isEmpty }
    public var canRedo: Bool { !redoStack.isEmpty }

    public func recordUndoSnapshot() {
        undoStack.append(profiles)
        if undoStack.count > 40 {
            undoStack.removeFirst()
        }
        redoStack.removeAll()
    }

    public func undo() {
        guard let previous = undoStack.popLast() else { return }
        redoStack.append(profiles)
        profiles = previous
        reconcileActiveSceneAfterProfileMutation()
        syncRenderPlan()
        persistProfilesAsync()
    }

    public func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(profiles)
        profiles = next
        reconcileActiveSceneAfterProfileMutation()
        syncRenderPlan()
        persistProfilesAsync()
    }

    // MARK: - Profiles

    public func selectProfile(id: UUID) {
        guard let target = profiles.first(where: { $0.id == id }) else { return }
        activeProfileID = target.id
        if let firstScene = target.scenes.first {
            presentation.selectScene(firstScene)
        }
        selectedLayerID = nil
        preloadActiveAssets()
        syncRenderPlan()
        Task { await syncHardwareForActiveScene() }
    }

    public func createProfile(name: String) {
        recordUndoSnapshot()
        let scene = Scene(name: "Main Camera", sourceMode: .camera)
        let profile = Profile(name: name, scenes: [scene])
        profiles.append(profile)
        selectProfile(id: profile.id)
        persistProfilesAsync()
    }

    // MARK: - Scenes (⌘B, ⌘D, ⇧⌘L, ⌘←, ⌘→, ⌘⌫)

    public func selectScene(_ scene: Scene) {
        presentation.selectScene(scene)
        selectedLayerID = nil
        preloadActiveAssets()
        syncRenderPlan()
        Task { await syncHardwareForActiveScene() }
    }

    public func createEmptyScene() {
        recordUndoSnapshot()
        var profile = activeProfile
        let scene = Scene(name: "Scene \(profile.scenes.count + 1)", sourceMode: .blank)
        profile.scenes.append(scene)
        activeProfile = profile
        selectScene(scene)
    }

    public func duplicateCurrentScene() {
        recordUndoSnapshot()
        var copy = editableScene
        copy.id = UUID()
        copy.name = "\(copy.name) Copy"
        copy.isLocked = false
        copy.layers = copy.layers.map { layer in
            var l = layer
            l.id = UUID()
            return l
        }
        var profile = activeProfile
        profile.scenes.append(copy)
        activeProfile = profile
        selectScene(copy)
    }

    public func deleteScene(id: UUID) {
        guard activeProfile.scenes.count > 1 else { return }
        recordUndoSnapshot()
        var profile = activeProfile
        profile.scenes.removeAll { $0.id == id }
        activeProfile = profile
        if editableScene.id == id, let fallback = profile.scenes.first {
            selectScene(fallback)
        }
    }

    public func toggleLockCurrentScene() {
        recordUndoSnapshot()
        _ = presentation.updateEditableScene(ignoreLock: true) { scene in
            scene.isLocked.toggle()
        }
        commitEditableSceneIntoProfileIfLive()
    }

    public func selectPreviousScene() {
        let scenes = activeProfile.scenes
        guard scenes.count > 1,
              let idx = scenes.firstIndex(where: { $0.id == editableScene.id }) else { return }
        let prev = (idx - 1 + scenes.count) % scenes.count
        selectScene(scenes[prev])
    }

    public func selectNextScene() {
        let scenes = activeProfile.scenes
        guard scenes.count > 1,
              let idx = scenes.firstIndex(where: { $0.id == editableScene.id }) else { return }
        let next = (idx + 1) % scenes.count
        selectScene(scenes[next])
    }

    public func selectLastUsedScene() {
        guard let lastID = presentation.lastUsedSceneID,
              let target = activeProfile.scenes.first(where: { $0.id == lastID }) else { return }
        selectScene(target)
    }

    public func publishPreviewMode() {
        guard presentation.isPreviewMode else { return }
        let published = presentation.publishPreview()
        var profile = activeProfile
        if let idx = profile.scenes.firstIndex(where: { $0.id == published.id }) {
            profile.scenes[idx] = published
        }
        activeProfile = profile
        syncRenderPlan()
        Task { await syncHardwareForActiveScene() }
    }

    // MARK: - Source Modes & Cameras

    public func setSourceMode(_ mode: SceneSourceMode) {
        recordUndoSnapshot()
        let updated = presentation.updateEditableScene { scene in
            scene.sourceMode = mode
            if mode == .camera && scene.primaryCameraDeviceIDs.isEmpty,
               let firstCam = cameraManager.availableCameras.first {
                scene.primaryCameraDeviceIDs = [firstCam.id]
            }
        }
        guard updated else { return }
        commitEditableSceneIntoProfileIfLive()
        if mode == .screenShare && screenCaptureManager.needsSelection {
            screenCaptureManager.presentContentPicker()
        }
        Task { await syncHardwareForActiveScene() }
    }

    public func switchCamera(index: Int) {
        let cameras = cameraManager.availableCameras
        guard index >= 1, index <= cameras.count else { return }
        let deviceID = cameras[index - 1].id
        recordUndoSnapshot()
        let updated = presentation.updateEditableScene { scene in
            scene.sourceMode = .camera
            scene.primaryCameraDeviceIDs = [deviceID]
        }
        guard updated else { return }
        commitEditableSceneIntoProfileIfLive()
        Task { await syncHardwareForActiveScene() }
    }

    public func toggleSplitScreenCamera(index: Int) {
        let cameras = cameraManager.availableCameras
        guard index >= 1, index <= cameras.count else { return }
        let deviceID = cameras[index - 1].id
        recordUndoSnapshot()
        let updated = presentation.updateEditableScene { scene in
            scene.sourceMode = .camera
            if let existingIdx = scene.primaryCameraDeviceIDs.firstIndex(of: deviceID) {
                if scene.primaryCameraDeviceIDs.count > 1 {
                    scene.primaryCameraDeviceIDs.remove(at: existingIdx)
                }
            } else {
                scene.primaryCameraDeviceIDs.append(deviceID)
            }
        }
        guard updated else { return }
        commitEditableSceneIntoProfileIfLive()
        Task { await syncHardwareForActiveScene() }
    }

    public func selectAllCamerasSplitScreen() {
        let ids = cameraManager.availableCameras.map(\.id)
        guard !ids.isEmpty else { return }
        recordUndoSnapshot()
        let updated = presentation.updateEditableScene { scene in
            scene.sourceMode = .camera
            scene.primaryCameraDeviceIDs = ids
        }
        guard updated else { return }
        commitEditableSceneIntoProfileIfLive()
        Task { await syncHardwareForActiveScene() }
    }

    public func choosePrimaryVideoFile() {
        guard let url = Self.openFilePanel(allowedTypes: [.movie, .mpeg4Movie, .quickTimeMovie]),
              let bookmark = try? BookmarkHelper.createBookmark(for: url) else { return }
        lastPlayedVideoBookmark = bookmark
        playPrimaryVideo(bookmark: bookmark)
    }

    public func playMostRecentVideoFile() {
        guard let bookmark = lastPlayedVideoBookmark ?? editableScene.primaryVideoBookmark else {
            choosePrimaryVideoFile()
            return
        }
        playPrimaryVideo(bookmark: bookmark)
    }

    public func togglePrimaryVideoPlayPause() {
        videoLoader.togglePlayPause(layerID: editableScene.id)
    }

    private func playPrimaryVideo(bookmark: Data) {
        recordUndoSnapshot()
        let updated = presentation.updateEditableScene { scene in
            scene.sourceMode = .videoFile
            scene.primaryVideoBookmark = bookmark
        }
        guard updated else { return }
        commitEditableSceneIntoProfileIfLive()
        _ = try? videoLoader.loadVideo(
            for: editableScene.id,
            bookmark: bookmark,
            options: VideoPlaybackOptions(autoPlay: true, loop: false, hideOnFinish: false, resetOnShow: true, isMuted: false)
        )
        syncRenderPlan()
    }

    // MARK: - Overlays (SHOW IN ALL SCENES + SHOW IN CURRENT SCENE)

    public func addTextOverlay(scope: OverlayScope = .scene, lowerThird: Bool = false) {
        recordUndoSnapshot()
        let style = TextOverlayStyle(isLowerThird: lowerThird)
        let frame = lowerThird
            ? CGRect(x: 0.04, y: 0.80, width: 0.44, height: 0.12)
            : CGRect(x: 0.25, y: 0.10, width: 0.50, height: 0.14)
        let layer = VideoLayer(
            name: lowerThird ? "Lower Third" : "Text Overlay",
            sourceType: .text(content: lowerThird ? "Host Name — CamSlamm" : "New Text", style: style),
            frame: frame,
            zIndex: nextZIndex(in: scope)
        )
        appendLayer(layer, scope: scope)
    }

    public func addImageOrGIFOverlayFromPanel(scope: OverlayScope = .scene) {
        let types: [UTType] = [.png, .jpeg, .gif, .webP]
        guard let url = Self.openFilePanel(allowedTypes: types),
              let bookmark = try? BookmarkHelper.createBookmark(for: url) else { return }
        recordUndoSnapshot()
        let layer = VideoLayer(
            name: url.lastPathComponent,
            sourceType: .image(bookmark: bookmark),
            frame: CGRect(x: 0.72, y: 0.05, width: 0.22, height: 0.22),
            zIndex: nextZIndex(in: scope)
        )
        _ = try? imageLoader.loadImage(for: layer.id, bookmark: bookmark)
        appendLayer(layer, scope: scope)
    }

    public func addVideoOverlayFromPanel(scope: OverlayScope = .scene) {
        let types: [UTType] = [.movie, .mpeg4Movie, .quickTimeMovie]
        guard let url = Self.openFilePanel(allowedTypes: types),
              let bookmark = try? BookmarkHelper.createBookmark(for: url) else { return }
        recordUndoSnapshot()
        let options = VideoPlaybackOptions()
        let layer = VideoLayer(
            name: url.lastPathComponent,
            sourceType: .video(bookmark: bookmark, options: options),
            frame: CGRect(x: 0.62, y: 0.58, width: 0.34, height: 0.34),
            zIndex: nextZIndex(in: scope)
        )
        _ = try? videoLoader.loadVideo(for: layer.id, bookmark: bookmark, options: options)
        appendLayer(layer, scope: scope)
    }

    public func addCameraPiPOverlay(scope: OverlayScope = .scene) {
        guard let device = cameraManager.availableCameras.first else { return }
        recordUndoSnapshot()
        let layer = VideoLayer(
            name: "PiP: \(device.name)",
            sourceType: .camera(deviceID: device.id),
            frame: CGRect(x: 0.70, y: 0.66, width: 0.26, height: 0.28),
            zIndex: nextZIndex(in: scope),
            cornerRadius: 16,
            borderWidth: 3,
            borderColorHex: "#FFFFFF"
        )
        appendLayer(layer, scope: scope)
        Task { await syncHardwareForActiveScene() }
    }

    public func addShapeOverlay(scope: OverlayScope = .scene, fillColorHex: String = "#2563EBFF") {
        recordUndoSnapshot()
        let layer = VideoLayer(
            name: "Rectangle",
            sourceType: .shape(fillColorHex: fillColorHex),
            frame: CGRect(x: 0.30, y: 0.30, width: 0.40, height: 0.30),
            zIndex: nextZIndex(in: scope),
            opacity: 0.9,
            cornerRadius: 0,
            borderWidth: 0,
            borderColorHex: "#FFFFFFFF"
        )
        appendLayer(layer, scope: scope)
    }

    public func appendLayer(_ layer: VideoLayer, scope: OverlayScope) {
        switch scope {
        case .global:
            var profile = activeProfile
            profile.globalLayers.append(layer)
            activeProfile = profile
        case .scene:
            _ = presentation.updateEditableScene { scene in
                scene.layers.append(layer)
            }
            commitEditableSceneIntoProfileIfLive()
        }
        selectedLayerID = layer.id
        selectedLayerScope = scope
        syncRenderPlan()
    }

    public func clearLayerSelection() {
        selectedLayerID = nil
    }

    public func updateLayer(
        _ updated: VideoLayer,
        scope: OverlayScope,
        persist: Bool = true,
        allowLockedEdit: Bool = false
    ) {
        if !allowLockedEdit, let existing = layer(withID: updated.id, scope: scope), existing.isLocked {
            return
        }
        switch scope {
        case .global:
            if !profiles.isEmpty {
                let idx = activeProfileIndex
                if let layerIdx = profiles[idx].globalLayers.firstIndex(where: { $0.id == updated.id }) {
                    profiles[idx].globalLayers[layerIdx] = updated
                    if persist {
                        persistProfilesAsync()
                    }
                }
            }
        case .scene:
            _ = presentation.updateEditableScene { scene in
                if let idx = scene.layers.firstIndex(where: { $0.id == updated.id }) {
                    scene.layers[idx] = updated
                }
            }
            if persist {
                commitEditableSceneIntoProfileIfLive()
            } else if !presentation.isPreviewMode,
                      !profiles.isEmpty,
                      let sceneIdx = profiles[activeProfileIndex].scenes.firstIndex(where: { $0.id == presentation.liveScene.id }) {
                profiles[activeProfileIndex].scenes[sceneIdx] = presentation.liveScene
            }
        }
        if case .video(_, let opts) = updated.sourceType {
            videoLoader.setVisible(updated.isVisible, for: updated.id)
            _ = opts
        }
        syncRenderPlan()
    }

    public func finishLayerDrag() {
        commitEditableSceneIntoProfileIfLive()
        persistProfilesAsync()
    }

    public func reorderLayers(fromOffsets: IndexSet, toOffset: Int, scope: OverlayScope) {
        recordUndoSnapshot()
        switch scope {
        case .global:
            var sorted = activeProfile.globalLayers.sorted { $0.zIndex > $1.zIndex }
            sorted.move(fromOffsets: fromOffsets, toOffset: toOffset)
            let count = sorted.count
            for idx in sorted.indices {
                sorted[idx].zIndex = count - idx
            }
            var profile = activeProfile
            profile.globalLayers = sorted
            activeProfile = profile
        case .scene:
            _ = presentation.updateEditableScene { scene in
                var sorted = scene.layers.sorted { $0.zIndex > $1.zIndex }
                sorted.move(fromOffsets: fromOffsets, toOffset: toOffset)
                let count = sorted.count
                for idx in sorted.indices {
                    sorted[idx].zIndex = count - idx
                }
                scene.layers = sorted
            }
            commitEditableSceneIntoProfileIfLive()
        }
        syncRenderPlan()
    }

    /// Reorders layers by dragging one layer onto another in the Compositing list (works even on locked layers).
    public func moveLayer(draggedID: UUID, toTargetID targetID: UUID, scope: OverlayScope) {
        guard draggedID != targetID else { return }
        let currentLayers: [VideoLayer] = (scope == .global ? activeProfile.globalLayers : editableScene.layers)
            .sorted { $0.zIndex > $1.zIndex }
        guard let fromIndex = currentLayers.firstIndex(where: { $0.id == draggedID }),
              let toIndex = currentLayers.firstIndex(where: { $0.id == targetID }) else {
            return
        }
        let destination = toIndex > fromIndex ? toIndex + 1 : toIndex
        reorderLayers(fromOffsets: IndexSet(integer: fromIndex), toOffset: destination, scope: scope)
    }

    public func toggleLayerLock(id: UUID, scope: OverlayScope) {
        guard var target = layer(withID: id, scope: scope) else { return }
        recordUndoSnapshot()
        target.isLocked.toggle()
        updateLayer(target, scope: scope, persist: true, allowLockedEdit: true)
    }

    public func duplicateSelectedLayer() {
        guard var copy = selectedLayer else { return }
        recordUndoSnapshot()
        copy.id = UUID()
        copy.name = "\(copy.name) Copy"
        copy.isLocked = false
        copy.frame.origin.x = min(max(0, 1.0 - copy.frame.width), copy.frame.origin.x + 0.03)
        copy.frame.origin.y = min(max(0, 1.0 - copy.frame.height), copy.frame.origin.y + 0.03)
        copy.zIndex = nextZIndex(in: selectedLayerScope)
        preloadAssetIfNeeded(for: copy)
        appendLayer(copy, scope: selectedLayerScope)
    }

    public func deleteSelectedLayer() {
        guard let id = selectedLayerID,
              let target = selectedLayer,
              !target.isLocked else { return }
        recordUndoSnapshot()
        switch selectedLayerScope {
        case .global:
            var profile = activeProfile
            profile.globalLayers.removeAll { $0.id == id }
            activeProfile = profile
        case .scene:
            _ = presentation.updateEditableScene { scene in
                scene.layers.removeAll { $0.id == id }
            }
            commitEditableSceneIntoProfileIfLive()
        }
        imageLoader.evict(layerID: id)
        videoLoader.unload(layerID: id)
        selectedLayerID = nil
        syncRenderPlan()
    }

    public func toggleLayerVisibility(id: UUID, scope: OverlayScope) {
        guard var layer = layer(withID: id, scope: scope) else { return }
        recordUndoSnapshot()
        layer.isVisible.toggle()
        updateLayer(layer, scope: scope, persist: true, allowLockedEdit: true)
    }

    public func resizeSelectedOverlay(scaleFactor: CGFloat) {
        guard var layer = selectedLayer, !layer.isLocked else { return }
        recordUndoSnapshot()
        let cx = layer.frame.midX
        let cy = layer.frame.midY
        let newW = max(0.05, min(1.0, layer.frame.width * scaleFactor))
        let newH = max(0.05, min(1.0, layer.frame.height * scaleFactor))
        layer.frame = CGRect(
            x: max(0, min(1.0 - newW, cx - newW * 0.5)),
            y: max(0, min(1.0 - newH, cy - newH * 0.5)),
            width: newW,
            height: newH
        )
        updateLayer(layer, scope: selectedLayerScope)
    }

    public func nudgeSelectedOverlay(dx: CGFloat, dy: CGFloat) {
        guard var layer = selectedLayer, !layer.isLocked else { return }
        let newX = max(0, min(1.0 - layer.frame.width, layer.frame.origin.x + dx))
        let newY = max(0, min(1.0 - layer.frame.height, layer.frame.origin.y + dy))
        layer.frame.origin = CGPoint(x: newX, y: newY)
        updateLayer(layer, scope: selectedLayerScope)
    }

    public func cutSelectedOverlay() {
        guard let current = selectedLayer, !current.isLocked else { return }
        copiedLayer = current
        hasCopiedOverlay = true
        deleteSelectedLayer()
    }

    public func copySelectedOverlay() {
        guard let current = selectedLayer else { return }
        copiedLayer = current
        hasCopiedOverlay = true
    }

    public func pasteAsOverlay() {
        guard var copy = copiedLayer else { return }
        recordUndoSnapshot()
        copy.id = UUID()
        copy.name = "\(copy.name) Copy"
        copy.isLocked = false
        copy.frame.origin.x = min(max(0, 1.0 - copy.frame.width), copy.frame.origin.x + 0.03)
        copy.frame.origin.y = min(max(0, 1.0 - copy.frame.height), copy.frame.origin.y + 0.03)
        copy.zIndex = nextZIndex(in: selectedLayerScope)
        preloadAssetIfNeeded(for: copy)
        appendLayer(copy, scope: selectedLayerScope)
    }

    private func preloadAssetIfNeeded(for layer: VideoLayer) {
        switch layer.sourceType {
        case .image(let bookmark):
            _ = try? imageLoader.loadImage(for: layer.id, bookmark: bookmark)
        case .video(let bookmark, let options):
            _ = try? videoLoader.loadVideo(for: layer.id, bookmark: bookmark, options: options)
        case .camera, .screenShare, .text, .shape:
            break
        }
    }

    public func pasteOverlaySettings() {
        guard let source = copiedLayer, var target = selectedLayer, !target.isLocked else { return }
        recordUndoSnapshot()
        target.opacity = source.opacity
        target.cornerRadius = source.cornerRadius
        target.rotationDegrees = source.rotationDegrees
        target.borderWidth = source.borderWidth
        target.borderColorHex = source.borderColorHex
        target.enterTransition = source.enterTransition
        target.exitTransition = source.exitTransition
        updateLayer(target, scope: selectedLayerScope)
    }

    public func pasteOverlayTextStyle() {
        guard let source = copiedLayer,
              case .text(_, let sourceStyle) = source.sourceType,
              var target = selectedLayer,
              !target.isLocked,
              case .text(let targetContent, _) = target.sourceType else { return }
        recordUndoSnapshot()
        target.sourceType = .text(content: targetContent, style: sourceStyle)
        updateLayer(target, scope: selectedLayerScope)
    }

    // MARK: - Audio & Camera Effects

    public func toggleMutePrimaryMic() {
        let updated = presentation.updateEditableScene(ignoreLock: true) { scene in
            if !scene.audioMix.isEmpty {
                scene.audioMix[0].isMuted.toggle()
            }
        }
        guard updated else { return }
        commitEditableSceneIntoProfileIfLive()
        audioMixer.applySceneAudioConfig(
            micConfigs: editableScene.audioMix,
            includeSystemAudio: editableScene.includeSystemAudio,
            systemAudioGain: editableScene.systemAudioGain
        )
    }

    public func setHeadphoneMonitoring(_ enabled: Bool) {
        isHeadphoneMonitoringEnabled = enabled
        do {
            try audioMixer.setHeadphoneMonitoring(enabled: enabled, assumeHeadphonesConnected: true)
        } catch {
            statusBannerMessage = "Monitor error: \(error.localizedDescription)"
        }
    }

    public func updateCameraEffect(_ effect: CameraEffectConfig, for deviceID: String) {
        var profile = activeProfile
        profile.cameraEffects[deviceID] = effect
        activeProfile = profile
    }

    // MARK: - Recording & Still Photo Export

    public func toggleRecording() {
        if recordingSnapshot.state == .idle {
            startRecording()
        } else {
            Task { await stopRecording() }
        }
    }

    public func startRecording() {
        guard subscriptionManager.canRecordAndUpload else {
            showPaywallSheet = true
            return
        }

        if activeProfile.outputFolderBookmark == nil {
            guard chooseOutputFolder() else { return }
        }

        do {
            let url = try recordingEngine.startRecording(profile: activeProfile)
            if let primaryCam = presentation.liveScene.primaryCameraDeviceIDs.first,
               let camFrame = cameraManager.latestFrame(for: primaryCam) {
                recordingEngine.captureThumbnailCameraFrameIfNeeded(camFrame)
            }
            statusBannerMessage = "Recording to \(url.lastPathComponent)"
        } catch {
            statusBannerMessage = "Could not start recording: \(error.localizedDescription)"
        }
    }

    public func togglePauseRecording() {
        if recordingSnapshot.state == .recording {
            recordingEngine.pauseRecording()
        } else if recordingSnapshot.state == .paused {
            recordingEngine.resumeRecording()
        }
    }

    public func stopRecording() async {
        do {
            let result = try await recordingEngine.stopRecording()
            if let refreshed = result.refreshedFolderBookmark {
                var profile = activeProfile
                profile.outputFolderBookmark = refreshed
                activeProfile = profile
            }
            try await uploadQueueManager.load()
            statusBannerMessage = "Saved \(result.fileURL.lastPathComponent) to Upload Queue"

            if activeProfile.autoTranscribeAfterRecording {
                let profileSnapshot = activeProfile
                Task {
                    _ = try? await uploadQueueManager.transcribeAndDraftMetadata(
                        itemID: result.queueItem.id,
                        profile: profileSnapshot,
                        metadataDrafter: BYOKMetadataDrafter()
                    )
                }
            }
        } catch {
            statusBannerMessage = "Failed to stop recording: \(error.localizedDescription)"
        }
    }

    public func saveStillPhotoFrame() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = "CamSlamm_Frame.png"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try compositorEngine.saveStillPhotoFrame(to: url, format: .png)
            statusBannerMessage = "Saved still frame to \(url.lastPathComponent)"
        } catch {
            statusBannerMessage = "Still capture failed: \(error.localizedDescription)"
        }
    }

    @discardableResult
    public func chooseOutputFolder() -> Bool {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose Recordings Folder"
        guard panel.runModal() == .OK, let url = panel.url,
              let bookmark = try? BookmarkHelper.createBookmark(for: url) else {
            return false
        }
        var profile = activeProfile
        profile.outputFolderBookmark = bookmark
        activeProfile = profile
        return true
    }

    // MARK: - Private Wiring

    private func wireCallbacks() {
        compositorEngine.setCallbacks(
            onLiveFrame: { [weak self] frame in
                self?.recordingEngine.appendVideoFrame(frame)
            },
            onPreviewFrame: { [weak self] frame in
                guard let self else { return }
                let acquired = self.previewBusy.withLock { busy -> Bool in
                    if busy { return false }
                    busy = true
                    return true
                }
                guard acquired else { return }
                let cgImage = self.compositorEngine.previewCompositor.makeCGImage(from: frame)
                Task { @MainActor [weak self] in
                    self?.previewImage = cgImage
                    self?.previewBusy.withLock { $0 = false }
                }
            }
        )

        audioMixer.setCallbacks(
            onMixedAudioBlock: { [weak self] block in
                self?.recordingEngine.appendAudioBlock(block)
            },
            onSnapshotUpdated: { [weak self] snapshot in
                Task { @MainActor [weak self] in
                    self?.audioSnapshot = snapshot
                }
            }
        )

        recordingEngine.setOnStatusChanged { [weak self] snapshot in
            Task { @MainActor [weak self] in
                self?.recordingSnapshot = snapshot
            }
        }
    }

    private func handleCanvasHotkey(_ action: CanvasHotkeyAction) {
        switch action {
        case .switchCamera(let index):
            switchCamera(index: index)
        case .toggleSplitScreenCamera(let index):
            toggleSplitScreenCamera(index: index)
        case .toggleVideoPlayPause:
            togglePrimaryVideoPlayPause()
        case .publishPreviewMode:
            publishPreviewMode()
        case .nudgeOverlay(let dx, let dy):
            nudgeSelectedOverlay(dx: dx, dy: dy)
        }
    }

    public func syncRenderPlan() {
        let plan = CompositorRenderPlan(
            liveScene: presentation.liveScene,
            stagedScene: presentation.stagedScene,
            isPreviewMode: presentation.isPreviewMode,
            globalLayers: activeProfile.globalLayers,
            resolution: activeProfile.resolution,
            cameraEffects: activeProfile.cameraEffects,
            crossDissolve: presentation.activeCrossDissolve
        )
        compositorEngine.updateRenderPlan(plan)
    }

    public func syncHardwareForActiveScene() async {
        var requiredCams = Set(presentation.liveScene.primaryCameraDeviceIDs)
        if let staged = presentation.stagedScene {
            requiredCams.formUnion(staged.primaryCameraDeviceIDs)
        }
        for layer in presentation.liveScene.layers + activeProfile.globalLayers {
            if case .camera(let deviceID) = layer.sourceType {
                requiredCams.insert(deviceID)
            }
        }
        await cameraManager.syncActiveCameras(requiredDeviceIDs: requiredCams)
        await audioCaptureManager.syncMicrophones(configs: presentation.liveScene.audioMix)
        audioMixer.applySceneAudioConfig(
            micConfigs: presentation.liveScene.audioMix,
            includeSystemAudio: presentation.liveScene.includeSystemAudio,
            systemAudioGain: presentation.liveScene.systemAudioGain
        )
        await screenCaptureManager.updateCaptureSettings(
            resolution: activeProfile.resolution,
            captureSystemAudio: presentation.liveScene.includeSystemAudio,
            systemAudioGain: presentation.liveScene.systemAudioGain
        )
    }

    private func preloadActiveAssets() {
        for layer in editableScene.layers + activeProfile.globalLayers {
            switch layer.sourceType {
            case .image(let bookmark):
                _ = try? imageLoader.loadImage(for: layer.id, bookmark: bookmark)
            case .video(let bookmark, let options):
                _ = try? videoLoader.loadVideo(for: layer.id, bookmark: bookmark, options: options)
            case .camera, .screenShare, .text, .shape:
                break
            }
        }
        if let videoBookmark = editableScene.primaryVideoBookmark {
            _ = try? videoLoader.loadVideo(
                for: editableScene.id,
                bookmark: videoBookmark,
                options: VideoPlaybackOptions(autoPlay: false, loop: false, hideOnFinish: false, resetOnShow: false, isMuted: false)
            )
        }
    }

    private func commitEditableSceneIntoProfileIfLive() {
        if !presentation.isPreviewMode {
            var profile = activeProfile
            if let idx = profile.scenes.firstIndex(where: { $0.id == presentation.liveScene.id }) {
                profile.scenes[idx] = presentation.liveScene
            }
            activeProfile = profile
        } else {
            syncRenderPlan()
        }
    }

    private func reconcileActiveSceneAfterProfileMutation() {
        if let match = activeProfile.scenes.first(where: { $0.id == presentation.liveScene.id }) {
            presentation.selectScene(match)
        } else if let first = activeProfile.scenes.first {
            presentation.selectScene(first)
        }
    }

    private func layer(withID id: UUID, scope: OverlayScope) -> VideoLayer? {
        switch scope {
        case .global:
            return activeProfile.globalLayers.first(where: { $0.id == id })
        case .scene:
            return editableScene.layers.first(where: { $0.id == id })
        }
    }

    private func nextZIndex(in scope: OverlayScope) -> Int {
        let layers = (scope == .global) ? activeProfile.globalLayers : editableScene.layers
        return (layers.map(\.zIndex).max() ?? 0) + 1
    }

    private func persistProfilesAsync() {
        let snapshot = profiles
        Task { try? await store.saveProfiles(snapshot) }
    }

    private static func openFilePanel(allowedTypes: [UTType]) -> URL? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = allowedTypes
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        return panel.runModal() == .OK ? panel.url : nil
    }
}
