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

public enum PreferencesTab: String, CaseIterable, Identifiable, Sendable {
    case profiles
    case recording
    case youtube
    case aiThumbnails
    case subscription

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .profiles: return "Profiles"
        case .recording: return "Recording"
        case .youtube: return "YouTube"
        case .aiThumbnails: return "AI & Thumbnails"
        case .subscription: return "Subscription"
        }
    }

    public var systemImage: String {
        switch self {
        case .profiles: return "person.2.crop.square.stack"
        case .recording: return "record.circle"
        case .youtube: return "play.rectangle.fill"
        case .aiThumbnails: return "sparkles"
        case .subscription: return "creditcard"
        }
    }
}

/// Central `@Observable @MainActor` coordinator wiring Modules 1–4 into CamSlamm's multi-window SwiftUI workspace.
@Observable
@MainActor
public final class AppState {
    public static let subscriptionRequiredMessage = "Subscription is required for continued use of CamSlamm."

    // MARK: - Persisted Domain State

    public var profiles: [Profile] = []
    public var activeProfileID: UUID
    public var inspectedProfileID: UUID?
    public var selectedLayerID: UUID? {
        didSet {
            guard !isSyncingSelection else { return }
            isSyncingSelection = true
            defer { isSyncingSelection = false }
            if let id = selectedLayerID {
                if selectedLayerScopesByID[id] == nil {
                    selectedLayerScopesByID = [id: selectedLayerScope]
                    selectedLayerIDs = [id]
                    selectionAnchorLayerID = id
                }
            } else {
                selectedLayerScopesByID = [:]
                selectedLayerIDs = []
                selectionAnchorLayerID = nil
            }
            if let cropID = croppingLayerID,
               (cropID != selectedLayerID || croppingLayerScope != selectedLayerScope) {
                exitCropMode(commit: true)
            }
        }
    }
    public var selectedLayerIDs: Set<UUID> = []
    /// Per-layer scope mapping enabling cross-scope multi-selection across Current Scene (`.scene`) and All Scenes (`.global`).
    public var selectedLayerScopesByID: [UUID: OverlayScope] = [:]
    public var selectionAnchorLayerID: UUID?
    public var selectedLayerScope: OverlayScope = .scene {
        didSet {
            guard !isSyncingSelection else { return }
            if let id = selectedLayerID, selectedLayerScopesByID.count == 1, selectedLayerScopesByID[id] != nil {
                selectedLayerScopesByID[id] = selectedLayerScope
            }
        }
    }
    public var croppingLayerID: UUID?
    public var croppingLayerScope: OverlayScope?
    public private(set) var cropPreEditSnapshot: LayerCropInsets?
    public var lastPlayedVideoBookmark: Data?

    public var isInCropMode: Bool {
        croppingLayerID != nil
    }

    public var isInSizeMode: Bool = false
    @ObservationIgnored public var finishSizeModeHandler: (@MainActor () -> Void)?

    public func finishSizeMode() {
        if let handler = finishSizeModeHandler {
            handler()
        } else {
            isInSizeMode = false
            FloatingPanelManager.shared.closePanel(id: CamSlammWindowID.sizeSettings)
        }
    }

    public var hasCompositeLayerSelection: Bool {
        editableScene.sourceMode == .videoFile && !selectedLayerIDs.isEmpty
    }

    public var selectedLayersAllHidden: Bool {
        let selected = selectedLayersInDisplayOrder
        return !selected.isEmpty && selected.allSatisfy { !$0.isVisible }
    }

    // MARK: - Live UI State

    public private(set) var previewImage: CGImage?
    /// One-time flag flipped when the first composited frame arrives so `LiveCanvasView` hides its fallback backdrop without 60fps SwiftUI diffing.
    public private(set) var hasLivePreviewFrame: Bool = false
    /// Zero-copy `IOSurface` preview controller driving `LivePreviewLayerView`'s `CALayer` directly off the `@Observable` graph.
    @ObservationIgnored public let previewSurfaceController = LivePreviewSurfaceController()
    /// One-time flag flipped when the first live-monitor frame arrives for `LiveMonitorWindowView`.
    public private(set) var hasLiveMonitorFrame: Bool = false
    /// Zero-copy `IOSurface` controller strictly locked to the Published/Live recording feed (`onLiveFrame`).
    @ObservationIgnored public let liveMonitorSurfaceController = LivePreviewSurfaceController()
    public private(set) var audioSnapshot: AudioMixerSnapshot = .empty
    public private(set) var recordingSnapshot: RecordingStatusSnapshot = .idle
    public private(set) var streamSnapshot: StreamStatusSnapshot = .idle
    public var showStreamSetupSheet: Bool = false
    public var showEndStreamConfirmation: Bool = false
    public var autoStartSpeedTestInSetupSheet: Bool = false
    public var streamSpeedTestResult: StreamSpeedTestResult?
    public var streamSpeedTestProgress: StreamSpeedTestProgress?
    public var isTestingStreamConnection: Bool = false
    public var streamSpeedTestError: String?
    public private(set) var activeYouTubeLiveSession: YouTubeLiveBroadcastSession?
    public private(set) var liveConcurrentViewers: Int?
    public private(set) var liveChatMessages: [LiveChatMessage] = []
    public private(set) var highlightedChatMessage: LiveChatMessage?
    public private(set) var activeLiveChatID: String?
    public private(set) var isPollingLiveChat: Bool = false
    public var liveChatStatusMessage: String?
    public var isChromeHiddenByToggle: Bool = false
    public var isFnHeld: Bool = false
    public var showPaywallSheet: Bool = false
    public var showPermissionsSheet: Bool = false
    public var selectedPreferencesTab: PreferencesTab = .profiles
    public var showSubscriptionRequiredAlert: Bool = false
    public var pendingOpenPreferencesRequest: Int = 0
    public var pendingLayerSettingsRequest: PendingLayerSettingsRequest?
    /// When non-nil, the Green Screen Settings floating panel targets this camera's CameraEffectConfig instead of a compositing layer.
    public var greenScreenPanelCameraID: String?
    /// Tracks the scene ID targeted by the sticky Scene Transitions floating panel.
    public var sceneTransitionsPanelSceneID: UUID?
    /// Most recently completed live layer transition event (used by Layer Actions triggers).
    public private(set) var lastCompletedLayerTransitionEvent: LayerTransitionCompletionEvent?
    public private(set) var screenRecordingGranted: Bool = false
    public var statusBannerMessage: String?
    public var isHeadphoneMonitoringEnabled: Bool = false
    /// When true during Preview Mode, staged preview-only audio sources are cued to headphones without entering the recorded live mix.
    public var cuePreviewAudioToHeadphones: Bool = UserDefaults.standard.bool(forKey: "com.camslamm.cuePreviewAudioToHeadphones")
    public var activeSceneSearchText: String = ""
    public var activeOverlaySearchText: String = ""
    public var activeSoundEffectSearchText: String = ""
    public private(set) var hasCopiedOverlay: Bool = false
    public var isSearchLayersFocused: Bool = false
    public var isCameraSwitcherVisible: Bool = false
    public var isCameraEffectsVisible: Bool = false
    public var selectedCameraEffectsDeviceID: String? = nil
    public var masterMixGain: Float = 1.0
    public var isMasterMixMuted: Bool = false
    public private(set) var configuredAIProviders: [AIImageProvider] = []
    public var thumbnailPromptPresets: [ThumbnailPromptPreset] {
        activeProfile.thumbnailPromptPresets
    }
    /// Globally persisted custom cubic-bezier transition curve presets (shared across all profiles).
    public private(set) var transitionCurvePresets: [TransitionCurvePreset] = []

    @ObservationIgnored public var openWindowHandler: (@MainActor (String) -> Void)?

    public var isChromeHidden: Bool {
        isChromeHiddenByToggle || isFnHeld
    }

    public var hasEssentialPermissions: Bool {
        cameraManager.authorizationStatus == .authorized &&
        audioCaptureManager.authorizationStatus == .authorized
    }

    // MARK: - Subsystem Services

    private struct EmptyAPIKeyStorage: APIKeyStorage {
        func loadAPIKey(for provider: AIImageProvider) throws -> String? { nil }
        func saveAPIKey(_ key: String, for provider: AIImageProvider) throws {}
        func deleteAPIKey(for provider: AIImageProvider) throws {}
    }

    @ObservationIgnored public let store: JSONStore
    @ObservationIgnored public let apiKeyStorage: any APIKeyStorage
    @ObservationIgnored public let audioMixer: AudioMixerEngine
    @ObservationIgnored public let cameraManager: CameraCaptureManager
    @ObservationIgnored public let audioCaptureManager: AudioCaptureManager
    @ObservationIgnored public let screenCaptureManager: ScreenCaptureManager
    @ObservationIgnored public let imageLoader: ImageLayerLoader
    @ObservationIgnored public let videoLoader: VideoLayerLoader
    @ObservationIgnored public let textRenderer: TextLayerRenderer
    @ObservationIgnored public let webWidgetLoader: WebWidgetLayerLoader
    @ObservationIgnored public let compositorEngine: CompositorEngine
    @ObservationIgnored public let recordingEngine: RecordingEngine
    @ObservationIgnored public let liveStreamingEngine: LiveStreamingEngine
    @ObservationIgnored public let youtubeLiveService: YouTubeLiveService
    @ObservationIgnored public let streamConnectionTester: StreamConnectionTester
    @ObservationIgnored public let oauthManager: GoogleOAuthManager
    @ObservationIgnored public let uploadQueueManager: UploadQueueManager
    @ObservationIgnored public let subscriptionManager: SubscriptionManager
    @ObservationIgnored public let windowLayoutManager: WindowLayoutManager
    @ObservationIgnored public let hotkeyMonitor: KeyboardShortcutMonitor
    public let soundEffectsEngine: SoundEffectsEngine
    public let presentation: ScenePresentationController

    @ObservationIgnored private let startHardwareEnabled: Bool
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private static let lastActiveProfileKey = "com.camslamm.lastActiveProfileID"
    @ObservationIgnored private var isSyncingSelection: Bool = false
    @ObservationIgnored private var undoStack: [[Profile]] = []
    @ObservationIgnored private var redoStack: [[Profile]] = []
    @ObservationIgnored private var previewLiveGlobalLayers: [VideoLayer]?
    @ObservationIgnored private var previewPreProfilesSnapshot: [Profile]?
    @ObservationIgnored private var previewPreUndoStack: [[Profile]]?
    @ObservationIgnored private var previewPreRedoStack: [[Profile]]?
    @ObservationIgnored private var copiedLayers: [VideoLayer] = []
    @ObservationIgnored private var actionGeneration: UInt64 = 0
    @ObservationIgnored private var pendingActionTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var didStartCoRecordingForStream: Bool = false
    @ObservationIgnored private var inMemoryStreamKeys: [UUID: String] = [:]
    @ObservationIgnored private var streamSpeedTestTask: Task<Void, Never>?
    @ObservationIgnored private var liveViewerPollingTask: Task<Void, Never>?
    @ObservationIgnored private var liveChatPollingTask: Task<Void, Never>?
    @ObservationIgnored private var seenLiveChatMessageIDs: Set<String> = []
    @ObservationIgnored private var liveChatNextPageToken: String?
    @ObservationIgnored private var sampleChatCounter: Int = 0
    @ObservationIgnored private nonisolated let previewBusy = OSAllocatedUnfairLock<Bool>(initialState: false)
    @ObservationIgnored private nonisolated let liveMonitorBusy = OSAllocatedUnfairLock<Bool>(initialState: false)
    @ObservationIgnored private nonisolated let isLiveMonitorActive = OSAllocatedUnfairLock<Bool>(initialState: false)
    public private(set) var executedLayerActionLog: [UUID] = []
    public static let maxLayerActionChainDepth: Int = 8

    /// Cached broken-link snapshot across all scenes, global layers, sound effects, and Finder-linked sound folders.
    public private(set) var mediaLinkHealth: MediaLinkHealthSnapshot = MediaLinkHealthSnapshot()
    @ObservationIgnored private var authorizedMediaSearchFolders: [URL] = []

    public var hasAnyMissingMedia: Bool {
        mediaLinkHealth.hasAnyMissingMedia
    }

    public var hasPendingLayerActions: Bool {
        !pendingActionTasks.isEmpty
    }

    // MARK: - Init

    public init(
        store: JSONStore = JSONStore(),
        defaults: UserDefaults = .standard,
        startHardware: Bool = true,
        subscriptionManager: SubscriptionManager? = nil,
        apiKeyStorage: (any APIKeyStorage)? = nil
    ) {
        self.startHardwareEnabled = startHardware
        self.defaults = defaults
        self.store = store
        let resolvedKeyStorage: any APIKeyStorage = apiKeyStorage
            ?? (startHardware ? KeychainAPIKeyStorage() : EmptyAPIKeyStorage())
        self.apiKeyStorage = resolvedKeyStorage
        self.configuredAIProviders = resolvedKeyStorage.configuredProviders()
        self.audioMixer = AudioMixerEngine()
        self.cameraManager = CameraCaptureManager()
        self.audioCaptureManager = AudioCaptureManager(mixer: audioMixer)
        self.screenCaptureManager = ScreenCaptureManager(mixer: audioMixer)
        self.imageLoader = ImageLayerLoader()
        self.videoLoader = VideoLayerLoader(mixer: audioMixer)
        self.textRenderer = TextLayerRenderer()
        self.webWidgetLoader = WebWidgetLayerLoader()
        self.compositorEngine = CompositorEngine(
            cameraFrameStore: cameraManager.frameStore,
            screenFrameStore: screenCaptureManager.frameStore,
            imageLoader: imageLoader,
            videoLoader: videoLoader,
            textRenderer: textRenderer,
            webWidgetLoader: webWidgetLoader
        )
        self.recordingEngine = RecordingEngine(store: store)
        self.liveStreamingEngine = LiveStreamingEngine()
        self.youtubeLiveService = YouTubeLiveService()
        self.streamConnectionTester = StreamConnectionTester()

        let oauthConfig = GoogleOAuthConfig.fromMainBundle()
            ?? GoogleOAuthConfig(clientID: "CONFIGURE_CLIENT_ID.apps.googleusercontent.com")
        self.oauthManager = GoogleOAuthManager(config: oauthConfig)
        self.uploadQueueManager = UploadQueueManager(store: store, oauthManager: oauthManager)
        self.subscriptionManager = subscriptionManager ?? SubscriptionManager(startListening: startHardware, defaults: defaults)
        self.windowLayoutManager = WindowLayoutManager()
        self.hotkeyMonitor = KeyboardShortcutMonitor()
        self.soundEffectsEngine = SoundEffectsEngine(mixer: audioMixer, enableHardwareOutput: startHardware)

        let defaultScene = Scene(
            name: "Main Camera",
            hotkey: SoundEffectHotkey.defaultSceneNumberHotkeys.first,
            sourceMode: .camera
        )
        let defaultProfile = Profile(name: "Default Channel", scenes: [defaultScene])
        self.profiles = [defaultProfile]
        self.activeProfileID = defaultProfile.id
        self.presentation = ScenePresentationController(initialScene: defaultScene)
        self.transitionCurvePresets = Self.loadGlobalTransitionCurvePresets(from: defaults)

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

    public var inspectedProfile: Profile {
        if let id = inspectedProfileID, let match = profiles.first(where: { $0.id == id }) {
            return match
        }
        return activeProfile
    }

    public func updateProfile(_ updated: Profile) {
        guard let idx = profiles.firstIndex(where: { $0.id == updated.id }) else { return }
        profiles[idx] = updated
        if updated.id == activeProfileID {
            syncRenderPlan()
        }
        persistProfilesAsync()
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

    public var selectedScopedLayersInDisplayOrder: [(layer: VideoLayer, scope: OverlayScope)] {
        let sceneSelected = layersInDisplayOrder(scope: .scene)
            .filter { selectedLayerScopesByID[$0.id] == .scene }
            .map { ($0, OverlayScope.scene) }
        let globalSelected = layersInDisplayOrder(scope: .global)
            .filter { selectedLayerScopesByID[$0.id] == .global }
            .map { ($0, OverlayScope.global) }
        return selectedLayerScope == .global ? (globalSelected + sceneSelected) : (sceneSelected + globalSelected)
    }

    public var selectedLayersInDisplayOrder: [VideoLayer] {
        selectedScopedLayersInDisplayOrder.map(\.layer)
    }

    public func layersInDisplayOrder(scope: OverlayScope) -> [VideoLayer] {
        let source = scope == .global ? activeProfile.globalLayers : editableScene.layers
        return source.sorted { $0.zIndex > $1.zIndex }
    }

    // MARK: - Lifecycle & Persistence

    public func bootstrap() async {
        do {
            let loaded = try await store.loadProfiles()
            if !loaded.isEmpty {
                profiles = loaded
                if let savedIDString = defaults.string(forKey: Self.lastActiveProfileKey),
                   let savedID = UUID(uuidString: savedIDString),
                   let matched = loaded.first(where: { $0.id == savedID }) {
                    activeProfileID = matched.id
                    if let firstScene = matched.scenes.first {
                        presentation.selectScene(firstScene)
                    }
                } else {
                    activeProfileID = loaded[0].id
                    if let firstScene = loaded[0].scenes.first {
                        presentation.selectScene(firstScene)
                    }
                }
            }
            try await uploadQueueManager.load()
            await loadThumbnailPresets()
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
        hotkeyMonitor.onCustomKeyDown = { [weak self] keyCode, modifierMask, isRepeat in
            self?.handleCustomHotkey(keyCode: keyCode, modifierMask: modifierMask, isRepeat: isRepeat) ?? false
        }
        hotkeyMonitor.onFnHoldChanged = { [weak self] held in
            self?.isFnHeld = held
        }
        hotkeyMonitor.start()
        syncRenderPlan()
    }

    public func stopEngines() {
        streamSpeedTestTask?.cancel()
        streamSpeedTestTask = nil
        liveViewerPollingTask?.cancel()
        liveViewerPollingTask = nil
        liveChatPollingTask?.cancel()
        liveChatPollingTask = nil
        liveStreamingEngine.stopStream()
        webWidgetLoader.stopAll()
        hotkeyMonitor.stop()
        soundEffectsEngine.stopAll()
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

    public private(set) var undoRevision: Int = 0

    public func undo() {
        guard let previous = undoStack.popLast() else { return }
        redoStack.append(profiles)
        profiles = previous
        reconcileActiveSceneAfterProfileMutation()
        syncRenderPlan()
        persistProfilesAsync()
        undoRevision &+= 1
    }

    public func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(profiles)
        profiles = next
        reconcileActiveSceneAfterProfileMutation()
        syncRenderPlan()
        persistProfilesAsync()
        undoRevision &+= 1
    }

    // MARK: - Profiles

    public func selectProfile(id: UUID) {
        guard let target = profiles.first(where: { $0.id == id }) else { return }
        soundEffectsEngine.stopAll()
        activeProfileID = target.id
        defaults.set(target.id.uuidString, forKey: Self.lastActiveProfileKey)
        if let firstScene = target.scenes.first {
            presentation.selectScene(firstScene)
        }
        clearLayerSelection()
        preloadActiveAssets()
        syncRenderPlan()
        Task { await syncHardwareForActiveScene() }
    }

    @discardableResult
    public func createProfile(name: String) -> Profile {
        recordUndoSnapshot()
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmed.isEmpty ? "Profile \(profiles.count + 1)" : trimmed
        let scene = Scene(
            name: "Main Camera",
            hotkey: SoundEffectHotkey.defaultSceneNumberHotkeys.first,
            sourceMode: .camera
        )
        let profile = Profile(name: finalName, scenes: [scene])
        profiles.append(profile)
        selectProfile(id: profile.id)
        persistProfilesAsync()
        return profile
    }

    public func renameProfile(id: UUID, name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let idx = profiles.firstIndex(where: { $0.id == id }),
              profiles[idx].name != trimmed else { return }
        recordUndoSnapshot()
        profiles[idx].name = trimmed
        persistProfilesAsync()
    }

    @discardableResult
    public func duplicateProfile(id: UUID) -> Profile? {
        guard let original = profiles.first(where: { $0.id == id }) else { return nil }
        recordUndoSnapshot()
        var copy = StudioDocumentExporter.cloneWithFreshIDs(original, clearYouTubeLink: true)
        copy.name = "\(original.name) Copy"
        profiles.append(copy)
        selectProfile(id: copy.id)
        persistProfilesAsync()
        return copy
    }

    public func deleteProfile(id: UUID) {
        guard profiles.count > 1,
              let idx = profiles.firstIndex(where: { $0.id == id }) else { return }
        recordUndoSnapshot()
        try? oauthManager.disconnectProfile(profileID: id)
        profiles.remove(at: idx)
        if activeProfileID == id, let fallback = profiles.first {
            selectProfile(id: fallback.id)
        }
        persistProfilesAsync()
    }

    // MARK: - Portable Profile & Scene File Save / Open

    @discardableResult
    public func importProfile(from data: Data) throws -> Profile {
        let imported = try StudioDocumentExporter.decodeProfile(from: data, regenerateIDs: true)
        recordUndoSnapshot()
        profiles.append(imported)
        selectProfile(id: imported.id)
        persistProfilesAsync()
        statusBannerMessage = "Opened profile \"\(imported.name)\"."
        return imported
    }

    @discardableResult
    public func importSceneCollection(
        from data: Data,
        replaceExisting: Bool,
        searchRootFolder: URL? = nil
    ) throws -> [Scene] {
        var decoded = try StudioDocumentExporter.decodeSceneCollection(from: data, regenerateIDs: true)
        var totalRelinked = 0
        if let root = searchRootFolder {
            decoded.scenes = decoded.scenes.map { scene in
                guard SceneMediaSharingService.hasUnresolvedMedia(in: scene) else { return scene }
                let result = SceneMediaSharingService.relinkSceneMedia(scene: scene, searchRootFolder: root)
                totalRelinked += result.relinkedCount
                return result.scene
            }
        }
        recordUndoSnapshot()
        var profile = activeProfile
        if replaceExisting {
            profile.scenes = decoded.scenes
            if !decoded.globalLayers.isEmpty {
                profile.globalLayers = decoded.globalLayers
            }
        } else {
            profile.scenes.append(contentsOf: decoded.scenes)
            if !decoded.globalLayers.isEmpty {
                let baseZ = (profile.globalLayers.map(\.zIndex).max() ?? 0)
                let offsetGlobals = decoded.globalLayers.enumerated().map { idx, layer -> VideoLayer in
                    var copy = layer
                    copy.zIndex = baseZ + idx + 1
                    return copy
                }
                profile.globalLayers.append(contentsOf: offsetGlobals)
            }
        }
        activeProfile = profile
        if let first = decoded.scenes.first {
            selectScene(first)
        }
        preloadActiveAssets()
        let relinkSuffix = totalRelinked > 0 ? " (auto-linked \(totalRelinked) media file(s))" : ""
        statusBannerMessage = "\(replaceExisting ? "Loaded" : "Added") \(decoded.scenes.count) scene(s)\(relinkSuffix)."
        return decoded.scenes
    }

    @discardableResult
    public func importScene(from data: Data, searchRootFolder: URL? = nil) throws -> Scene {
        var imported = try StudioDocumentExporter.decodeScene(from: data, regenerateIDs: true)
        var relinkedCount = 0
        if let root = searchRootFolder, SceneMediaSharingService.hasUnresolvedMedia(in: imported) {
            let result = SceneMediaSharingService.relinkSceneMedia(scene: imported, searchRootFolder: root)
            imported = result.scene
            relinkedCount = result.relinkedCount
        }
        recordUndoSnapshot()
        var profile = activeProfile
        profile.scenes.append(imported)
        activeProfile = profile
        selectScene(imported)
        preloadActiveAssets()
        let relinkSuffix = relinkedCount > 0 ? " (auto-linked \(relinkedCount) media file(s))" : ""
        statusBannerMessage = "Opened scene \"\(imported.name)\"\(relinkSuffix)."
        return imported
    }

    /// Exports the target scene as a self-contained shareable folder containing `<SceneName>.camslammscene`
    /// plus copies of Images/GIFs/Local Web Widgets and either full copies or native Finder Aliases for Movies
    /// (controlled by the "Include Full Movie Files" checkbox, defaulting to ON).
    public func exportShareableSceneFolder(_ scene: Scene? = nil) {
        let target = scene ?? editableScene
        let panel = NSOpenPanel()
        panel.title = "Export Shareable Scene Folder for \"\(target.name)\""
        panel.prompt = "Export Folder"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false

        let accessoryContainer = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 34))
        let includeMoviesCheckbox = NSButton(
            checkboxWithTitle: "Include Full Movie Files (uncheck to export Movie Aliases)",
            target: nil,
            action: nil
        )
        includeMoviesCheckbox.state = .on
        includeMoviesCheckbox.frame = NSRect(x: 12, y: 7, width: 380, height: 20)
        includeMoviesCheckbox.sizeToFit()
        accessoryContainer.frame.size.width = max(320, includeMoviesCheckbox.frame.width + 24)
        accessoryContainer.addSubview(includeMoviesCheckbox)
        panel.accessoryView = accessoryContainer

        guard panel.runModal() == .OK, let parentURL = panel.url else { return }
        let includeFullMovies = (includeMoviesCheckbox.state == .on)

        do {
            let result = try SceneMediaSharingService.exportShareableSceneFolder(
                scene: target,
                toParentFolder: parentURL,
                includeFullMovieFiles: includeFullMovies
            )
            var parts: [String] = []
            if result.copiedAssetCount > 0 { parts.append("\(result.copiedAssetCount) copied file(s)") }
            if result.movieAliasCount > 0 { parts.append("\(result.movieAliasCount) movie alias(es)") }
            if !result.missingFileNames.isEmpty { parts.append("\(result.missingFileNames.count) missing") }
            let detail = parts.isEmpty ? "" : " (\(parts.joined(separator: ", ")))"
            statusBannerMessage = "Exported shareable folder \"\(result.folderURL.lastPathComponent)\"\(detail)."
        } catch {
            statusBannerMessage = "Export shareable scene folder failed: \(error.localizedDescription)"
        }
    }

    /// Relinks any unresolved media in the given imported scene IDs using `folderURL` (top-level + 1 subfolder deep).
    @discardableResult
    public func relinkImportedScenes(sceneIDs: [UUID], usingFolder folderURL: URL) -> Int {
        registerAuthorizedMediaSearchFolder(folderURL)
        guard !sceneIDs.isEmpty else { return 0 }
        let idSet = Set(sceneIDs)
        var profile = activeProfile
        var totalRelinked = 0
        for idx in profile.scenes.indices where idSet.contains(profile.scenes[idx].id) {
            let res = SceneMediaSharingService.relinkSceneMedia(scene: profile.scenes[idx], searchRootFolder: folderURL)
            if res.relinkedCount > 0 {
                profile.scenes[idx] = res.scene
                totalRelinked += res.relinkedCount
            }
        }
        if totalRelinked > 0 {
            activeProfile = profile
            if let current = profile.scenes.first(where: { $0.id == editableScene.id }) {
                selectScene(current)
            }
            preloadActiveAssets()
            Task { await syncHardwareForActiveScene() }
        } else {
            refreshMediaLinkHealth()
        }
        return totalRelinked
    }

    // MARK: - Missing Media Health, Locate, Smart Sibling Relink & Recheck Media Links (Build 80)

    public func registerAuthorizedMediaSearchFolder(_ folderURL: URL) {
        let standardized = folderURL.standardizedFileURL
        if !authorizedMediaSearchFolders.contains(where: { $0.standardizedFileURL.path == standardized.path }) {
            authorizedMediaSearchFolders.append(standardized)
        }
    }

    /// Re-evaluates cached broken links for the active profile (all scenes, global layers, sounds, and Finder-linked sound folders).
    @discardableResult
    public func refreshMediaLinkHealth() -> MediaLinkHealthSnapshot {
        let snapshot = SceneMediaSharingService.inspectMediaLinkHealth(profile: activeProfile)
        if mediaLinkHealth != snapshot {
            mediaLinkHealth = snapshot
        }
        return snapshot
    }

    /// Opens an `NSOpenPanel` filtered to the missing layer's media type (Movie, Image, GIF, or Web Widget),
    /// relinks that layer, and runs Smart Sibling Relink on the chosen file's parent folder.
    public func locateMissingLayerMedia(layerID: UUID, scope: OverlayScope) {
        guard let layer = layer(withID: layerID, scope: scope) else { return }
        let info = mediaLinkHealth.missingLayersByID[layerID] ?? SceneMediaSharingService.missingMediaInfo(for: layer)
        let kind = info?.kind ?? .image

        let panel = NSOpenPanel()
        panel.title = "Locate \(kind.rawValue): \(info?.fileName ?? layer.name)"
        panel.prompt = "Locate"
        panel.allowedContentTypes = kind.allowedContentTypes
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let chosenURL = panel.url else { return }

        let siblingRelinked = relinkMissingLayer(layerID: layerID, scope: scope, toFileURL: chosenURL)
        let siblingNote = siblingRelinked > 0 ? " (+ \(siblingRelinked) other missing file(s) auto-linked from the same folder)" : ""
        statusBannerMessage = "Linked \"\(chosenURL.lastPathComponent)\"\(siblingNote)."
    }

    /// Relinks a single layer to `fileURL` and runs Smart Sibling Relink on `fileURL`'s parent folder.
    /// Returns the number of *additional* sibling items relinked automatically.
    @discardableResult
    public func relinkMissingLayer(layerID: UUID, scope: OverlayScope, toFileURL rawURL: URL) -> Int {
        let url = BookmarkHelper.resolvingAliasIfNeeded(rawURL)
        guard var targetLayer = layer(withID: layerID, scope: scope),
              let freshBookmark = try? BookmarkHelper.createBookmark(for: url) else {
            return 0
        }

        recordUndoSnapshot()
        switch targetLayer.sourceType {
        case .image:
            targetLayer.sourceType = .image(bookmark: freshBookmark)
            targetLayer.originalFileName = url.lastPathComponent
            _ = try? imageLoader.loadImage(for: targetLayer.id, bookmark: freshBookmark)
        case .video(_, let options):
            targetLayer.sourceType = .video(bookmark: freshBookmark, options: options)
            targetLayer.originalFileName = url.lastPathComponent
            _ = try? videoLoader.loadVideo(for: targetLayer.id, bookmark: freshBookmark, options: options)
        case .webWidget(var cfg):
            cfg.localFileBookmark = freshBookmark
            cfg.localFileName = url.lastPathComponent
            targetLayer.sourceType = .webWidget(cfg)
            targetLayer.originalFileName = url.lastPathComponent
        case .camera, .screenShare, .text, .shape, .liveChat:
            return 0
        }
        updateLayer(targetLayer, scope: scope, persist: true, allowLockedEdit: true)

        // Smart Sibling Relink: check the chosen file's parent folder for any other missing media
        let parentDir = url.deletingLastPathComponent()
        registerAuthorizedMediaSearchFolder(parentDir)
        let siblingCount = applySmartSiblingRelink(inFolder: parentDir)
        refreshMediaLinkHealth()
        Task { await syncHardwareForActiveScene() }
        return siblingCount
    }

    /// Opens an `NSOpenPanel` for audio files, relinks the missing sound effect, and runs Smart Sibling Relink.
    public func locateMissingSoundEffect(id: UUID) {
        guard let item = activeProfile.soundEffects.first(where: { $0.id == id }) else { return }
        let panel = NSOpenPanel()
        panel.title = "Locate Sound: \(item.expectedFileName)"
        panel.prompt = "Locate"
        panel.allowedContentTypes = [.audio]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let chosenURL = panel.url else { return }

        let siblingRelinked = relinkMissingSoundEffect(id: id, toFileURL: chosenURL)
        let siblingNote = siblingRelinked > 0 ? " (+ \(siblingRelinked) other missing file(s) auto-linked from the same folder)" : ""
        statusBannerMessage = "Linked sound \"\(chosenURL.lastPathComponent)\"\(siblingNote)."
    }

    /// Relinks a single Sound Effect to `fileURL` and runs Smart Sibling Relink on its parent folder.
    /// Returns the number of *additional* sibling items relinked automatically.
    @discardableResult
    public func relinkMissingSoundEffect(id: UUID, toFileURL rawURL: URL) -> Int {
        let url = BookmarkHelper.resolvingAliasIfNeeded(rawURL)
        var profile = activeProfile
        guard let idx = profile.soundEffects.firstIndex(where: { $0.id == id }),
              let freshBookmark = try? BookmarkHelper.createBookmark(for: url) else {
            return 0
        }

        recordUndoSnapshot()
        profile.soundEffects[idx].bookmark = freshBookmark
        profile.soundEffects[idx].originalFileName = url.lastPathComponent
        if let duration = SoundEffectsEngine.inspectAudioDuration(at: url) {
            profile.soundEffects[idx].durationSeconds = max(0.05, duration)
            if profile.soundEffects[idx].trimEndSeconds > duration {
                profile.soundEffects[idx].trimEndSeconds = duration
            }
        }
        activeProfile = profile

        let parentDir = url.deletingLastPathComponent()
        registerAuthorizedMediaSearchFolder(parentDir)
        let siblingCount = applySmartSiblingRelink(inFolder: parentDir)
        refreshMediaLinkHealth()
        return siblingCount
    }

    /// Opens an `NSOpenPanel` for directories, relinks a Finder-linked Sound Folder, and reconciles missing sounds inside it.
    public func locateMissingSoundEffectFolder(id: UUID) {
        guard let folder = activeProfile.soundEffectFolders.first(where: { $0.id == id }) else { return }
        let panel = NSOpenPanel()
        panel.title = "Locate Sound Folder: \(folder.sourceFolderName ?? folder.name)"
        panel.prompt = "Locate Folder"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let chosenFolder = panel.url else { return }

        let relinkedInside = relinkMissingSoundEffectFolder(id: id, toFolderURL: chosenFolder)
        let detail = relinkedInside > 0 ? " and auto-linked \(relinkedInside) missing file(s)" : ""
        statusBannerMessage = "Linked sound folder \"\(chosenFolder.lastPathComponent)\"\(detail)."
    }

    /// Relinks a Finder-linked Sound Folder to `folderURL` and reconciles missing sounds/media inside `folderURL`.
    @discardableResult
    public func relinkMissingSoundEffectFolder(id: UUID, toFolderURL folderURL: URL) -> Int {
        var profile = activeProfile
        guard let idx = profile.soundEffectFolders.firstIndex(where: { $0.id == id }),
              let freshBookmark = try? BookmarkHelper.createBookmark(for: folderURL) else {
            return 0
        }

        recordUndoSnapshot()
        profile.soundEffectFolders[idx].sourceFolderBookmark = freshBookmark
        profile.soundEffectFolders[idx].sourceFolderName = folderURL.lastPathComponent
        activeProfile = profile

        registerAuthorizedMediaSearchFolder(folderURL)
        let relinkedCount = applySmartSiblingRelink(inFolder: folderURL)
        refreshMediaLinkHealth()
        return relinkedCount
    }

    @discardableResult
    private func applySmartSiblingRelink(inFolder folderURL: URL) -> Int {
        let res = SceneMediaSharingService.relinkProfileMedia(profile: activeProfile, searchRootFolder: folderURL)
        if res.relinkedCount > 0 {
            activeProfile = res.profile
            if let updatedEditable = res.profile.scenes.first(where: { $0.id == editableScene.id }) {
                selectScene(updatedEditable)
            }
            preloadActiveAssets()
        }
        mediaLinkHealth = res.remainingHealth
        return res.relinkedCount
    }

    /// Re-verifies all media & sound bookmarks, scans previously authorized folders (top-level + 1 subfolder deep),
    /// and if `promptIfStillMissing` is `true` and broken links remain, offers a single folder picker to reconcile all remaining items.
    @discardableResult
    public func recheckMediaLinks(promptIfStillMissing: Bool = true) -> Int {
        var totalRelinked = 0

        // 1. Re-verify existing bookmarks (files moved back into place, reconnected drives, synced folders)
        var health = refreshMediaLinkHealth()
        if !health.hasAnyMissingMedia {
            preloadActiveAssets()
            statusBannerMessage = "All media links are valid."
            return 0
        }

        // 2. Scan previously authorized folders automatically
        for folder in authorizedMediaSearchFolders {
            guard health.hasAnyMissingMedia else { break }
            let count = applySmartSiblingRelink(inFolder: folder)
            totalRelinked += count
            health = mediaLinkHealth
        }

        if !health.hasAnyMissingMedia {
            statusBannerMessage = totalRelinked > 0
                ? "Rechecked media links: auto-linked \(totalRelinked) missing file(s)."
                : "All media links are valid."
            return totalRelinked
        }

        // 3. If still missing and interactive, offer a single folder picker to reconcile all remaining missing files
        if promptIfStillMissing {
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = "\(health.totalMissingCount) Media Link(s) Still Missing"
            alert.informativeText = "Choose a folder containing your media or sound files (top-level or one subfolder deep) to automatically reconcile all remaining broken links."
            alert.addButton(withTitle: "Choose Folder to Search…")
            alert.addButton(withTitle: "Cancel")
            if alert.runModal() == .alertFirstButtonReturn {
                let panel = NSOpenPanel()
                panel.title = "Choose Folder to Recheck Media Links"
                panel.prompt = "Recheck Folder"
                panel.canChooseFiles = false
                panel.canChooseDirectories = true
                panel.allowsMultipleSelection = false
                if panel.runModal() == .OK, let chosenFolder = panel.url {
                    registerAuthorizedMediaSearchFolder(chosenFolder)
                    totalRelinked += applySmartSiblingRelink(inFolder: chosenFolder)
                    health = mediaLinkHealth
                }
            }
        }

        if totalRelinked > 0 && !health.hasAnyMissingMedia {
            statusBannerMessage = "Rechecked media links: all \(totalRelinked) missing file(s) restored."
        } else if totalRelinked > 0 {
            statusBannerMessage = "Linked \(totalRelinked) file(s); \(health.totalMissingCount) still missing."
        } else {
            statusBannerMessage = "\(health.totalMissingCount) missing media link(s) remaining."
        }
        return totalRelinked
    }

    private func promptToRelinkUnresolvedMediaIfNeeded(for importedScenes: [Scene], suggestedFolder: URL) {
        let unresolvedIDs = importedScenes
            .filter { SceneMediaSharingService.hasUnresolvedMedia(in: $0) }
            .map(\.id)
        guard !unresolvedIDs.isEmpty else { return }

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Auto-Link Shared Scene Media?"
        alert.informativeText = "Some media files in the opened scene(s) could not be accessed automatically (macOS sandbox requires folder permission). Choose the shared folder to automatically match Images, Movies, GIFs, and Web Widgets at the top level or one folder deep."
        alert.addButton(withTitle: "Choose Shared Folder…")
        alert.addButton(withTitle: "Skip")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let folderPanel = NSOpenPanel()
        folderPanel.title = "Choose Shared Scene Folder to Auto-Link Media"
        folderPanel.prompt = "Link Media"
        folderPanel.directoryURL = suggestedFolder
        folderPanel.canChooseFiles = false
        folderPanel.canChooseDirectories = true
        folderPanel.allowsMultipleSelection = false
        guard folderPanel.runModal() == .OK, let chosenFolder = folderPanel.url else { return }

        let relinked = relinkImportedScenes(sceneIDs: unresolvedIDs, usingFolder: chosenFolder)
        if relinked > 0 {
            statusBannerMessage = "Auto-linked \(relinked) media file(s) from \"\(chosenFolder.lastPathComponent)\"."
        } else {
            statusBannerMessage = "No matching media files found in \"\(chosenFolder.lastPathComponent)\"."
        }
    }

    public func exportActiveProfileToFile() {
        exportProfileToFile(activeProfile)
    }

    public func exportProfileToFile(_ profile: Profile) {
        let panel = NSSavePanel()
        panel.title = "Save Profile"
        panel.allowedContentTypes = [StudioDocumentExporter.profileContentType, .json]
        let baseName = StudioDocumentExporter.sanitizedFilename(profile.name, fallback: "CamSlammProfile")
        panel.nameFieldStringValue = "\(baseName).\(CamSlammProfileDocument.fileExtension)"
        guard panel.runModal() == .OK, let url = panel.url else { return }

        do {
            let data = try StudioDocumentExporter.encodeProfile(profile)
            try data.write(to: url, options: .atomic)
            statusBannerMessage = "Saved profile to \(url.lastPathComponent)."
        } catch {
            statusBannerMessage = "Save profile failed: \(error.localizedDescription)"
        }
    }

    public func importProfileFromFile() {
        let panel = NSOpenPanel()
        panel.title = "Open Profile"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [StudioDocumentExporter.profileContentType, .json]
        guard panel.runModal() == .OK, let url = panel.url else { return }

        do {
            let data = try Data(contentsOf: url)
            _ = try importProfile(from: data)
        } catch {
            statusBannerMessage = "Open profile failed: \(error.localizedDescription)"
        }
    }

    public func exportAllScenesToFile() {
        let profile = activeProfile
        let panel = NSSavePanel()
        panel.title = "Save All Scenes"
        panel.allowedContentTypes = [StudioDocumentExporter.sceneCollectionContentType, .json]
        let baseName = StudioDocumentExporter.sanitizedFilename("\(profile.name) Scenes", fallback: "CamSlammScenes")
        panel.nameFieldStringValue = "\(baseName).\(CamSlammSceneCollectionDocument.fileExtension)"
        guard panel.runModal() == .OK, let url = panel.url else { return }

        do {
            let data = try StudioDocumentExporter.encodeSceneCollection(
                profileName: profile.name,
                scenes: profile.scenes,
                globalLayers: profile.globalLayers
            )
            try data.write(to: url, options: .atomic)
            statusBannerMessage = "Saved \(profile.scenes.count) scene(s) to \(url.lastPathComponent)."
        } catch {
            statusBannerMessage = "Save scenes failed: \(error.localizedDescription)"
        }
    }

    public func importAllScenesFromFile(replaceExisting: Bool? = nil) {
        let panel = NSOpenPanel()
        panel.title = "Open Scenes"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [StudioDocumentExporter.sceneCollectionContentType, .json]
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let shouldReplace: Bool
        if let explicit = replaceExisting {
            shouldReplace = explicit
        } else {
            let alert = NSAlert()
            alert.messageText = "Open Scenes into \"\(activeProfile.name)\""
            alert.informativeText = "Choose whether to add these scenes to your current profile or replace all existing scenes."
            alert.addButton(withTitle: "Add to Current Profile")
            alert.addButton(withTitle: "Replace Existing Scenes")
            alert.addButton(withTitle: "Cancel")
            let response = alert.runModal()
            if response == .alertThirdButtonReturn { return }
            shouldReplace = (response == .alertSecondButtonReturn)
        }

        do {
            let data = try Data(contentsOf: url)
            let parentDir = url.deletingLastPathComponent()
            let imported = try importSceneCollection(from: data, replaceExisting: shouldReplace, searchRootFolder: parentDir)
            promptToRelinkUnresolvedMediaIfNeeded(for: imported, suggestedFolder: parentDir)
        } catch {
            statusBannerMessage = "Open scenes failed: \(error.localizedDescription)"
        }
    }

    public func exportSceneToFile(_ scene: Scene? = nil) {
        let target = scene ?? editableScene
        let panel = NSSavePanel()
        panel.title = "Save Scene"
        panel.allowedContentTypes = [StudioDocumentExporter.sceneContentType, .json]
        let baseName = StudioDocumentExporter.sanitizedFilename(target.name, fallback: "CamSlammScene")
        panel.nameFieldStringValue = "\(baseName).\(CamSlammSceneDocument.fileExtension)"
        guard panel.runModal() == .OK, let url = panel.url else { return }

        do {
            let data = try StudioDocumentExporter.encodeScene(target)
            try data.write(to: url, options: .atomic)
            statusBannerMessage = "Saved scene \"\(target.name)\" to \(url.lastPathComponent)."
        } catch {
            statusBannerMessage = "Save scene failed: \(error.localizedDescription)"
        }
    }

    public func importSingleSceneFromFile() {
        let panel = NSOpenPanel()
        panel.title = "Open Scene"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [StudioDocumentExporter.sceneContentType, .json]
        guard panel.runModal() == .OK, let url = panel.url else { return }

        do {
            let data = try Data(contentsOf: url)
            let parentDir = url.deletingLastPathComponent()
            let imported = try importScene(from: data, searchRootFolder: parentDir)
            promptToRelinkUnresolvedMediaIfNeeded(for: [imported], suggestedFolder: parentDir)
        } catch {
            statusBannerMessage = "Open scene failed: \(error.localizedDescription)"
        }
    }

    /// Exports 1 scene via `NSSavePanel`, or multiple scenes as individual `.camslammscene` files in a chosen folder.
    public func exportScenesAsFiles(_ scenes: [Scene]) {
        let targets = scenes.isEmpty ? [editableScene] : scenes
        if targets.count == 1, let single = targets.first {
            exportSceneToFile(single)
            return
        }

        let panel = NSOpenPanel()
        panel.title = "Choose Folder to Save \(targets.count) Scene Files"
        panel.prompt = "Save Here"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let dirURL = panel.url else { return }

        var savedCount = 0
        var usedNames: Set<String> = []
        do {
            for scene in targets {
                let rawBase = StudioDocumentExporter.sanitizedFilename(scene.name, fallback: "CamSlammScene")
                var candidate = rawBase
                var suffix = 2
                while usedNames.contains(candidate.lowercased()) {
                    candidate = "\(rawBase)-\(suffix)"
                    suffix += 1
                }
                usedNames.insert(candidate.lowercased())
                let fileURL = dirURL.appendingPathComponent("\(candidate).\(CamSlammSceneDocument.fileExtension)")
                let data = try StudioDocumentExporter.encodeScene(scene)
                try data.write(to: fileURL, options: .atomic)
                savedCount += 1
            }
            statusBannerMessage = "Saved \(savedCount) scene file(s) to \(dirURL.lastPathComponent)."
        } catch {
            statusBannerMessage = "Save scene files failed: \(error.localizedDescription)"
        }
    }

    /// Loads one or more `.camslammscene` files (and also supports `.camslammscenes` collection files).
    public func loadSceneFiles() {
        let panel = NSOpenPanel()
        panel.title = "Load Scene File(s)"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [
            StudioDocumentExporter.sceneContentType,
            StudioDocumentExporter.sceneCollectionContentType,
            .json
        ]
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }

        var loadedScenes: [Scene] = []
        var lastError: String?
        for url in panel.urls {
            do {
                let data = try Data(contentsOf: url)
                let parentDir = url.deletingLastPathComponent()
                if let single = try? importScene(from: data, searchRootFolder: parentDir) {
                    loadedScenes.append(single)
                } else {
                    let imported = try importSceneCollection(from: data, replaceExisting: false, searchRootFolder: parentDir)
                    loadedScenes.append(contentsOf: imported)
                }
            } catch {
                lastError = error.localizedDescription
            }
        }
        if !loadedScenes.isEmpty {
            statusBannerMessage = "Loaded \(loadedScenes.count) scene(s)."
            if let firstDir = panel.urls.first?.deletingLastPathComponent() {
                promptToRelinkUnresolvedMediaIfNeeded(for: loadedScenes, suggestedFolder: firstDir)
            }
        } else if let lastError {
            statusBannerMessage = "Load scene file(s) failed: \(lastError)"
        }
    }

    // MARK: - Scenes (⌘B, ⌘D, ⇧⌘L, ⌘←, ⌘→, ⌘⌫)

    public func selectScene(_ scene: Scene) {
        let wasPreview = presentation.isPreviewMode
        let outgoingLiveScene = presentation.liveScene
        presentation.selectScene(scene)
        clearLayerSelection()
        preloadActiveAssets()
        syncRenderPlan()
        Task { await syncHardwareForActiveScene() }
        if !wasPreview && outgoingLiveScene.id != scene.id {
            scheduleSceneLifecycleActions(outgoingScene: outgoingLiveScene, incomingScene: scene)
        }
    }

    public func nextAvailableSceneDefaultHotkey(for profile: Profile? = nil) -> SoundEffectHotkey? {
        let p = profile ?? activeProfile
        let used = p.scenes.compactMap(\.hotkey) + p.soundEffects.compactMap(\.hotkey)
        return SoundEffectHotkey.nextAvailableSceneDefaultHotkey(usedHotkeys: used)
    }

    public func createEmptyScene() {
        recordUndoSnapshot()
        var profile = activeProfile
        let scene = Scene(
            name: "Scene \(profile.scenes.count + 1)",
            hotkey: nextAvailableSceneDefaultHotkey(for: profile),
            sourceMode: .blank
        )
        profile.scenes.append(scene)
        activeProfile = profile
        selectScene(scene)
    }

    public func duplicateCurrentScene() {
        recordUndoSnapshot()
        var profile = activeProfile
        var copy = editableScene
        copy.id = UUID()
        copy.name = "\(copy.name) Copy"
        copy.isLocked = false
        copy.hotkey = nextAvailableSceneDefaultHotkey(for: profile)
        copy.layers = copy.layers.map { layer in
            var l = layer
            l.id = UUID()
            return l
        }
        profile.scenes.append(copy)
        activeProfile = profile
        selectScene(copy)
    }

    // MARK: - Scene Folders & Drag/Drop Reorder / Option-Copy

    @discardableResult
    public func createSceneFolder(name: String? = nil) -> SceneFolder {
        recordUndoSnapshot()
        var profile = activeProfile
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let folderName = trimmed.isEmpty ? "Folder \(profile.sceneFolders.count + 1)" : trimmed
        let folder = SceneFolder(name: folderName, isExpanded: true)
        profile.sceneFolders.append(folder)
        activeProfile = profile
        return folder
    }

    public func renameSceneFolder(id: UUID, name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var profile = activeProfile
        guard let idx = profile.sceneFolders.firstIndex(where: { $0.id == id }),
              profile.sceneFolders[idx].name != trimmed else { return }
        recordUndoSnapshot()
        profile.sceneFolders[idx].name = trimmed
        activeProfile = profile
    }

    public func toggleSceneFolderExpanded(id: UUID) {
        var profile = activeProfile
        guard let idx = profile.sceneFolders.firstIndex(where: { $0.id == id }) else { return }
        profile.sceneFolders[idx].isExpanded.toggle()
        activeProfile = profile
    }

    public func deleteSceneFolder(id: UUID) {
        var profile = activeProfile
        guard profile.sceneFolders.contains(where: { $0.id == id }) else { return }
        recordUndoSnapshot()
        for idx in profile.scenes.indices where profile.scenes[idx].folderID == id {
            profile.scenes[idx].folderID = nil
        }
        profile.sceneFolders.removeAll { $0.id == id }
        if editableScene.folderID == id {
            _ = presentation.updateEditableScene(ignoreLock: true) { $0.folderID = nil }
        }
        activeProfile = profile
    }

    /// Moves a scene to a target folder (`nil` for top-level) and optional insertion position (`beforeSceneID`).
    public func moveScene(id: UUID, toFolderID folderID: UUID?, beforeSceneID: UUID? = nil) {
        var profile = activeProfile
        guard let sourceIdx = profile.scenes.firstIndex(where: { $0.id == id }) else { return }
        if let folderID, !profile.sceneFolders.contains(where: { $0.id == folderID }) { return }
        if beforeSceneID == id && profile.scenes[sourceIdx].folderID == folderID { return }

        recordUndoSnapshot()
        var scene = profile.scenes.remove(at: sourceIdx)
        scene.folderID = folderID

        if let beforeSceneID,
           let targetIdx = profile.scenes.firstIndex(where: { $0.id == beforeSceneID }) {
            profile.scenes.insert(scene, at: targetIdx)
        } else if let folderID,
                  let lastInFolder = profile.scenes.lastIndex(where: { $0.folderID == folderID }) {
            profile.scenes.insert(scene, at: lastInFolder + 1)
        } else {
            profile.scenes.append(scene)
        }

        if editableScene.id == id {
            _ = presentation.updateEditableScene(ignoreLock: true) { $0.folderID = folderID }
        }
        activeProfile = profile
    }

    /// Option-drag copy: duplicates a scene into the target folder/position with fresh IDs and next available default hotkey.
    @discardableResult
    public func copyScene(id: UUID, toFolderID folderID: UUID?, beforeSceneID: UUID? = nil) -> Scene? {
        var profile = activeProfile
        guard let source = profile.scenes.first(where: { $0.id == id }) else { return nil }
        if let folderID, !profile.sceneFolders.contains(where: { $0.id == folderID }) { return nil }

        recordUndoSnapshot()
        var copy = source
        copy.id = UUID()
        copy.name = "\(source.name) Copy"
        copy.isLocked = false
        copy.folderID = folderID
        copy.hotkey = nextAvailableSceneDefaultHotkey(for: profile)
        copy.layers = source.layers.map { layer in
            var l = layer
            l.id = UUID()
            return l
        }

        if let beforeSceneID,
           let targetIdx = profile.scenes.firstIndex(where: { $0.id == beforeSceneID }) {
            profile.scenes.insert(copy, at: targetIdx)
        } else if let folderID,
                  let lastInFolder = profile.scenes.lastIndex(where: { $0.folderID == folderID }) {
            profile.scenes.insert(copy, at: lastInFolder + 1)
        } else {
            profile.scenes.append(copy)
        }

        activeProfile = profile
        selectScene(copy)
        return copy
    }

    // MARK: - Scene Hotkeys & Conflict Detection

    /// Returns a human-readable description if `(keyCode, modifierMask)` collides with a built-in CamSlamm or macOS command shortcut.
    public static func builtInHotkeyConflictDescription(keyCode: UInt16, modifierMask: UInt32) -> String? {
        let cmd = SoundEffectHotkey.commandBit
        let opt = SoundEffectHotkey.optionBit
        let shift = SoundEffectHotkey.shiftBit
        let ctrl = SoundEffectHotkey.controlBit

        struct BuiltInEntry {
            let keyCode: UInt16
            let mask: UInt32
            let description: String
        }

        let builtIns: [BuiltInEntry] = [
            // macOS & File menu
            BuiltInEntry(keyCode: 12, mask: cmd, description: "Quit CamSlamm"),
            BuiltInEntry(keyCode: 4,  mask: cmd, description: "Hide CamSlamm"),
            BuiltInEntry(keyCode: 4,  mask: opt | cmd, description: "Hide Others"),
            BuiltInEntry(keyCode: 46, mask: cmd, description: "Minimize Window"),
            BuiltInEntry(keyCode: 13, mask: cmd, description: "Close Window"),
            BuiltInEntry(keyCode: 43, mask: cmd, description: "Preferences"),
            BuiltInEntry(keyCode: 45, mask: opt | shift | cmd, description: "Start Recording"),
            BuiltInEntry(keyCode: 45, mask: opt | cmd, description: "End Recording"),
            BuiltInEntry(keyCode: 35, mask: cmd, description: "Pause / Resume Recording"),
            BuiltInEntry(keyCode: 37, mask: opt | shift | cmd, description: "Go Live"),
            BuiltInEntry(keyCode: 37, mask: opt | cmd, description: "End Stream"),
            BuiltInEntry(keyCode: 17, mask: opt | cmd, description: "Test Stream Connection"),
            BuiltInEntry(keyCode: 8,  mask: opt | cmd, description: "Live Comments Window"),
            BuiltInEntry(keyCode: 36, mask: cmd, description: "Enter / Publish Preview Mode"),
            BuiltInEntry(keyCode: 53, mask: cmd, description: "Cancel Preview Edits"),
            BuiltInEntry(keyCode: 5,  mask: shift | cmd, description: "Save Still Photo Frame"),
            BuiltInEntry(keyCode: 32, mask: shift | cmd, description: "Open Upload Queue"),
            // Edit menu
            BuiltInEntry(keyCode: 6,  mask: cmd, description: "Undo"),
            BuiltInEntry(keyCode: 6,  mask: shift | cmd, description: "Redo"),
            BuiltInEntry(keyCode: 7,  mask: cmd, description: "Cut"),
            BuiltInEntry(keyCode: 8,  mask: cmd, description: "Copy"),
            BuiltInEntry(keyCode: 9,  mask: cmd, description: "Paste"),
            BuiltInEntry(keyCode: 0,  mask: cmd, description: "Select All"),
            BuiltInEntry(keyCode: 9,  mask: shift | cmd, description: "Paste Layer"),
            BuiltInEntry(keyCode: 9,  mask: opt | cmd, description: "Paste Layer Settings"),
            BuiltInEntry(keyCode: 9,  mask: ctrl | shift | cmd, description: "Paste Layer Text Style"),
            BuiltInEntry(keyCode: 2,  mask: cmd, description: "Duplicate Selected Layer / Scene"),
            BuiltInEntry(keyCode: 24, mask: shift | cmd, description: "Make Layer Larger"),
            BuiltInEntry(keyCode: 27, mask: cmd, description: "Make Layer Smaller"),
            BuiltInEntry(keyCode: 33, mask: cmd, description: "Move Layer Up"),
            BuiltInEntry(keyCode: 30, mask: cmd, description: "Move Layer Down"),
            BuiltInEntry(keyCode: 33, mask: shift | cmd, description: "Send Layer to Front"),
            BuiltInEntry(keyCode: 30, mask: shift | cmd, description: "Send Layer to Back"),
            BuiltInEntry(keyCode: 4,  mask: shift | cmd, description: "Hide / Show Layer"),
            // Scene menu
            BuiltInEntry(keyCode: 11, mask: cmd, description: "New Empty Scene"),
            BuiltInEntry(keyCode: 37, mask: shift | cmd, description: "Lock / Unlock Current Scene"),
            BuiltInEntry(keyCode: 123, mask: cmd, description: "Previous Scene"),
            BuiltInEntry(keyCode: 124, mask: cmd, description: "Next Scene"),
            BuiltInEntry(keyCode: 51, mask: cmd, description: "Last Used Scene"),
            // Source menu
            BuiltInEntry(keyCode: 11, mask: shift | cmd, description: "Blank Mode"),
            BuiltInEntry(keyCode: 37, mask: cmd, description: "Camera Mode"),
            BuiltInEntry(keyCode: 1,  mask: cmd, description: "Screen Share Mode"),
            BuiltInEntry(keyCode: 8,  mask: shift | cmd, description: "Composite Mode"),
            BuiltInEntry(keyCode: 31, mask: cmd, description: "Choose Video File"),
            BuiltInEntry(keyCode: 15, mask: cmd, description: "Play Most Recent Video"),
            BuiltInEntry(keyCode: 15, mask: opt | cmd, description: "Resume Last Video"),
            // Camera & Sound menu
            BuiltInEntry(keyCode: 41, mask: shift | cmd, description: "Show Camera Switcher Window"),
            BuiltInEntry(keyCode: 41, mask: cmd, description: "Show Camera Effects Window"),
            BuiltInEntry(keyCode: 0,  mask: opt | cmd, description: "Select All Cameras (Split Screen)"),
            BuiltInEntry(keyCode: 35, mask: shift | cmd, description: "Add Camera Picture-in-Picture"),
            BuiltInEntry(keyCode: 46, mask: opt | cmd, description: "Mute / Unmute Master Mix Audio"),
            BuiltInEntry(keyCode: 46, mask: shift | cmd, description: "Mute / Unmute Primary Microphone"),
            BuiltInEntry(keyCode: 47, mask: cmd, description: "Stop Recent Sound Effect"),
            BuiltInEntry(keyCode: 47, mask: opt | cmd, description: "Pause / Continue Recent Sound Effect"),
            // Window menu
            BuiltInEntry(keyCode: 33, mask: opt | cmd, description: "Scenes Window"),
            BuiltInEntry(keyCode: 30, mask: opt | cmd, description: "Compositing Window"),
            BuiltInEntry(keyCode: 39, mask: cmd, description: "Sound Levels Window"),
            BuiltInEntry(keyCode: 24, mask: cmd, description: "Sound Effects Window"),
            BuiltInEntry(keyCode: 17, mask: cmd, description: "Text Settings Window"),
            BuiltInEntry(keyCode: 14, mask: cmd, description: "Live Monitor Window"),
            BuiltInEntry(keyCode: 4,  mask: ctrl | opt, description: "Hide / Show Window Controls"),
            // Upload Queue shortcuts
            BuiltInEntry(keyCode: 17, mask: shift | cmd, description: "Transcribe & Draft Metadata"),
            BuiltInEntry(keyCode: 5,  mask: cmd, description: "Generate AI Thumbnail"),
            BuiltInEntry(keyCode: 5,  mask: opt | cmd, description: "Auto-Generate AI Thumbnail"),
            BuiltInEntry(keyCode: 1,  mask: opt | cmd, description: "Save Draft"),
            // Unmodified / Shift canvas hotkeys
            BuiltInEntry(keyCode: 49, mask: 0, description: "Toggle Video Play / Pause"),
            BuiltInEntry(keyCode: 123, mask: shift, description: "Nudge Selected Layer Left"),
            BuiltInEntry(keyCode: 124, mask: shift, description: "Nudge Selected Layer Right"),
            BuiltInEntry(keyCode: 125, mask: shift, description: "Nudge Selected Layer Down"),
            BuiltInEntry(keyCode: 126, mask: shift, description: "Nudge Selected Layer Up"),
        ]

        if let hit = builtIns.first(where: { $0.keyCode == keyCode && $0.mask == modifierMask }) {
            return hit.description
        }

        let cameraDigitCodes: [(UInt16, String)] = [
            (18, "1"), (19, "2"), (20, "3"), (21, "4"), (23, "5"),
            (22, "6"), (26, "7"), (28, "8"), (25, "9")
        ]
        if let digit = cameraDigitCodes.first(where: { $0.0 == keyCode })?.1 {
            if modifierMask == 0 {
                return "Switch Camera \(digit)"
            }
            if modifierMask == shift {
                return "Toggle Split-Screen Camera \(digit)"
            }
        }
        return nil
    }

    /// Checks whether `candidate` conflicts with any built-in shortcut, scene, layer, or sound effect.
    public func findHotkeyConflict(
        _ candidate: SoundEffectHotkey,
        excludingSceneID: UUID? = nil,
        excludingLayerID: UUID? = nil
    ) -> HotkeyConflict? {
        if let builtIn = Self.builtInHotkeyConflictDescription(
            keyCode: candidate.keyCode,
            modifierMask: candidate.modifierMask
        ) {
            return .builtIn(description: builtIn)
        }
        if let scene = activeProfile.scenes.first(where: {
            $0.id != excludingSceneID &&
            $0.hotkey?.keyCode == candidate.keyCode &&
            $0.hotkey?.modifierMask == candidate.modifierMask
        }) {
            return .scene(id: scene.id, name: scene.name)
        }
        if let layer = activeProfile.globalLayers.first(where: {
            $0.id != excludingLayerID &&
            $0.hotkey?.keyCode == candidate.keyCode &&
            $0.hotkey?.modifierMask == candidate.modifierMask
        }) {
            return .layer(id: layer.id, name: layer.name)
        }
        for scene in activeProfile.scenes {
            if let layer = scene.layers.first(where: {
                $0.id != excludingLayerID &&
                $0.hotkey?.keyCode == candidate.keyCode &&
                $0.hotkey?.modifierMask == candidate.modifierMask
            }) {
                return .layer(id: layer.id, name: layer.name)
            }
        }
        if let sfx = activeProfile.soundEffects.first(where: {
            $0.hotkey?.keyCode == candidate.keyCode &&
            $0.hotkey?.modifierMask == candidate.modifierMask
        }) {
            return .soundEffect(id: sfx.id, name: sfx.name)
        }
        return nil
    }

    private func clearConflictingUserHotkey(_ conflict: HotkeyConflict, in profile: inout Profile) {
        switch conflict {
        case .builtIn:
            break
        case .scene(let conflictID, _):
            if let cIdx = profile.scenes.firstIndex(where: { $0.id == conflictID }) {
                profile.scenes[cIdx].hotkey = nil
            }
            if editableScene.id == conflictID {
                _ = presentation.updateEditableScene(ignoreLock: true) { $0.hotkey = nil }
            }
        case .soundEffect(let conflictID, _):
            if let sIdx = profile.soundEffects.firstIndex(where: { $0.id == conflictID }) {
                profile.soundEffects[sIdx].hotkey = nil
            }
        case .layer(let conflictLayerID, _):
            for idx in profile.globalLayers.indices where profile.globalLayers[idx].id == conflictLayerID {
                profile.globalLayers[idx].hotkey = nil
            }
            for sIdx in profile.scenes.indices {
                for lIdx in profile.scenes[sIdx].layers.indices where profile.scenes[sIdx].layers[lIdx].id == conflictLayerID {
                    profile.scenes[sIdx].layers[lIdx].hotkey = nil
                }
            }
            if editableScene.layers.contains(where: { $0.id == conflictLayerID }) {
                _ = presentation.updateEditableScene(ignoreLock: true) { scene in
                    for idx in scene.layers.indices where scene.layers[idx].id == conflictLayerID {
                        scene.layers[idx].hotkey = nil
                    }
                }
            }
        }
    }

    /// Assigns or clears a hotkey for a scene. Returns a `HotkeyConflict` if blocked (or not overridden), or `nil` on success.
    @discardableResult
    public func setSceneHotkey(id: UUID, hotkey: SoundEffectHotkey?, overrideConflict: Bool = false) -> HotkeyConflict? {
        var profile = activeProfile
        guard let targetIdx = profile.scenes.firstIndex(where: { $0.id == id }) else { return nil }

        if let hotkey, let conflict = findHotkeyConflict(hotkey, excludingSceneID: id) {
            if !conflict.isUserAssigned || !overrideConflict {
                return conflict
            }
            recordUndoSnapshot()
            clearConflictingUserHotkey(conflict, in: &profile)
            profile.scenes[targetIdx].hotkey = hotkey
            if editableScene.id == id {
                _ = presentation.updateEditableScene(ignoreLock: true) { $0.hotkey = hotkey }
            }
            activeProfile = profile
            return nil
        }

        recordUndoSnapshot()
        profile.scenes[targetIdx].hotkey = hotkey
        if editableScene.id == id {
            _ = presentation.updateEditableScene(ignoreLock: true) { $0.hotkey = hotkey }
        }
        activeProfile = profile
        return nil
    }

    /// Assigns or clears a visibility-toggle hotkey for a compositing layer.
    /// Returns a `HotkeyConflict` if blocked (or not overridden), or `nil` on success.
    @discardableResult
    public func setLayerHotkey(
        id: UUID,
        scope: OverlayScope,
        hotkey: SoundEffectHotkey?,
        overrideConflict: Bool = false
    ) -> HotkeyConflict? {
        var profile = activeProfile

        if let hotkey, let conflict = findHotkeyConflict(hotkey, excludingLayerID: id) {
            if !conflict.isUserAssigned || !overrideConflict {
                return conflict
            }
            recordUndoSnapshot()
            clearConflictingUserHotkey(conflict, in: &profile)
        } else {
            recordUndoSnapshot()
        }

        switch scope {
        case .global:
            guard let idx = profile.globalLayers.firstIndex(where: { $0.id == id }) else { return nil }
            profile.globalLayers[idx].hotkey = hotkey
            activeProfile = profile
        case .scene:
            _ = presentation.updateEditableScene(ignoreLock: true) { scene in
                if let idx = scene.layers.firstIndex(where: { $0.id == id }) {
                    scene.layers[idx].hotkey = hotkey
                }
            }
            if !presentation.isPreviewMode,
               let sIdx = profile.scenes.firstIndex(where: { $0.id == editableScene.id }),
               let lIdx = profile.scenes[sIdx].layers.firstIndex(where: { $0.id == id }) {
                profile.scenes[sIdx].layers[lIdx].hotkey = hotkey
            }
            activeProfile = profile
        }
        return nil
    }

    /// Unified custom hotkey dispatcher: checks Scene hotkeys, then active Layer visibility hotkeys, then Sound Effect hotkeys.
    @discardableResult
    public func handleCustomHotkey(keyCode: UInt16, modifierMask: UInt32, isRepeat: Bool) -> Bool {
        if let matchedScene = activeProfile.scenes.first(where: {
            $0.hotkey?.keyCode == keyCode && $0.hotkey?.modifierMask == modifierMask
        }) {
            if !isRepeat {
                selectScene(matchedScene)
            }
            return true
        }
        if let matchedSceneLayer = editableScene.layers.first(where: {
            $0.hotkey?.keyCode == keyCode && $0.hotkey?.modifierMask == modifierMask
        }) {
            if !isRepeat {
                triggerLayerHotkeyAction(matchedSceneLayer, scope: .scene)
            }
            return true
        }
        if let matchedGlobalLayer = activeProfile.globalLayers.first(where: {
            $0.hotkey?.keyCode == keyCode && $0.hotkey?.modifierMask == modifierMask
        }) {
            if !isRepeat {
                triggerLayerHotkeyAction(matchedGlobalLayer, scope: .global)
            }
            return true
        }
        return handleSoundEffectHotkey(keyCode: keyCode, modifierMask: modifierMask, isRepeat: isRepeat)
    }

    public func triggerLayerHotkeyAction(_ layer: VideoLayer, scope: OverlayScope) {
        switch layer.sourceType {
        case .video:
            videoLoader.togglePlayPause(layerID: layer.id)
        case .image:
            if imageLoader.cachedAsset(for: layer.id)?.isAnimatedGIF == true {
                imageLoader.startOrRestartGIF(layerID: layer.id)
            } else {
                toggleLayerVisibility(id: layer.id, scope: scope)
            }
        default:
            toggleLayerVisibility(id: layer.id, scope: scope)
        }
    }

    // MARK: - Scene Transitions

    public func setSceneTransitions(
        id: UUID,
        inTransition: SceneTransitionConfig,
        outTransition: SceneTransitionConfig
    ) {
        var profile = activeProfile
        guard let idx = profile.scenes.firstIndex(where: { $0.id == id }) else { return }
        let clampedIn = SceneTransitionConfig(kind: inTransition.kind, durationSeconds: inTransition.durationSeconds)
        let clampedOut = SceneTransitionConfig(kind: outTransition.kind, durationSeconds: outTransition.durationSeconds)
        guard profile.scenes[idx].inTransition != clampedIn || profile.scenes[idx].outTransition != clampedOut else {
            return
        }
        recordUndoSnapshot()
        profile.scenes[idx].inTransition = clampedIn
        profile.scenes[idx].outTransition = clampedOut
        if editableScene.id == id {
            _ = presentation.updateEditableScene(ignoreLock: true) { scene in
                scene.inTransition = clampedIn
                scene.outTransition = clampedOut
            }
        }
        activeProfile = profile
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

    /// Deletes one or more scenes immediately (undoable, no confirmation — used by drag-to-trash),
    /// always preserving at least one scene in the profile.
    @discardableResult
    public func deleteScenes(ids: Set<UUID>) -> Int {
        guard activeProfile.scenes.count > 1, !ids.isEmpty else { return 0 }
        var deletable = ids.intersection(Set(activeProfile.scenes.map(\.id)))
        guard !deletable.isEmpty else { return 0 }
        if deletable.count >= activeProfile.scenes.count,
           let survivor = activeProfile.scenes.first {
            deletable.remove(survivor.id)
        }
        guard !deletable.isEmpty else { return 0 }
        recordUndoSnapshot()
        var profile = activeProfile
        let activeWasDeleted = deletable.contains(editableScene.id)
        profile.scenes.removeAll { deletable.contains($0.id) }
        activeProfile = profile
        if activeWasDeleted, let fallback = profile.scenes.first {
            selectScene(fallback)
        }
        return deletable.count
    }

    public enum SceneRenameResult: Equatable, Sendable {
        case renamed(String)
        case unchanged
        case empty
        case duplicate
    }

    public static func clampedSceneName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count > maxLayerNameLength {
            return String(trimmed.prefix(maxLayerNameLength))
        }
        return trimmed
    }

    public func isSceneNameDuplicate(_ name: String, excludingSceneID: UUID? = nil) -> Bool {
        let target = Self.clampedSceneName(name).lowercased()
        guard !target.isEmpty else { return false }
        return activeProfile.scenes.contains { scene in
            scene.id != excludingSceneID &&
            scene.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == target
        }
    }

    @discardableResult
    public func renameScene(id: UUID, newName: String) -> SceneRenameResult {
        let trimmed = Self.clampedSceneName(newName)
        guard !trimmed.isEmpty else {
            return .empty
        }
        var profile = activeProfile
        guard let idx = profile.scenes.firstIndex(where: { $0.id == id }) else {
            return .unchanged
        }
        if profile.scenes[idx].name == trimmed {
            return .unchanged
        }
        if isSceneNameDuplicate(trimmed, excludingSceneID: id) {
            return .duplicate
        }
        recordUndoSnapshot()
        profile.scenes[idx].name = trimmed
        if editableScene.id == id {
            _ = presentation.updateEditableScene(ignoreLock: true) { scene in
                scene.name = trimmed
            }
        }
        activeProfile = profile
        return .renamed(trimmed)
    }

    public func toggleLockCurrentScene() {
        recordUndoSnapshot()
        _ = presentation.updateEditableScene(ignoreLock: true) { scene in
            scene.isLocked.toggle()
        }
        commitEditableSceneIntoProfileIfLive()
    }

    public func toggleLockScene(id: UUID) {
        if editableScene.id == id {
            toggleLockCurrentScene()
            return
        }
        var profile = activeProfile
        guard let idx = profile.scenes.firstIndex(where: { $0.id == id }) else { return }
        recordUndoSnapshot()
        profile.scenes[idx].isLocked.toggle()
        activeProfile = profile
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

    public func enterPreviewMode() {
        guard !presentation.isPreviewMode else { return }
        previewLiveGlobalLayers = activeProfile.globalLayers
        previewPreProfilesSnapshot = profiles
        previewPreUndoStack = undoStack
        previewPreRedoStack = redoStack
        presentation.enterPreviewMode()
        syncRenderPlan()
    }

    public func cancelPreviewMode() {
        guard presentation.isPreviewMode else { return }
        let preProfiles = previewPreProfilesSnapshot
        let liveGlobals = previewLiveGlobalLayers
        let savedUndo = previewPreUndoStack
        let savedRedo = previewPreRedoStack

        previewLiveGlobalLayers = nil
        previewPreProfilesSnapshot = nil
        previewPreUndoStack = nil
        previewPreRedoStack = nil

        presentation.leavePreviewMode()

        if let preProfiles, !preProfiles.isEmpty {
            profiles = preProfiles
        }
        if let liveGlobals, !profiles.isEmpty {
            profiles[activeProfileIndex].globalLayers = liveGlobals
        }
        if let savedUndo { undoStack = savedUndo }
        if let savedRedo { redoStack = savedRedo }

        clearLayerSelection()
        syncRenderPlan()
        Task { await syncHardwareForActiveScene() }
    }

    public func publishPreviewMode() {
        guard presentation.isPreviewMode else { return }
        let preSnapshot = previewPreProfilesSnapshot
        let savedUndo = previewPreUndoStack

        previewLiveGlobalLayers = nil
        previewPreProfilesSnapshot = nil
        previewPreUndoStack = nil
        previewPreRedoStack = nil

        if let savedUndo {
            undoStack = savedUndo
        }
        if let preSnapshot {
            undoStack.append(preSnapshot)
            if undoStack.count > 40 {
                undoStack.removeFirst()
            }
            redoStack.removeAll()
        }

        let outgoingLiveScene = presentation.liveScene
        let published = presentation.publishPreview()
        var profile = activeProfile
        if let idx = profile.scenes.firstIndex(where: { $0.id == published.id }) {
            profile.scenes[idx] = published
        }
        activeProfile = profile
        syncRenderPlan()
        Task { await syncHardwareForActiveScene() }
        if outgoingLiveScene.id != published.id {
            scheduleSceneLifecycleActions(outgoingScene: outgoingLiveScene, incomingScene: published)
        }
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
        if mode != .videoFile {
            clearLayerSelection()
        }
        commitEditableSceneIntoProfileIfLive()
        if mode == .screenShare && screenCaptureManager.needsSelection {
            screenCaptureManager.presentContentPicker()
        }
        Task { await syncHardwareForActiveScene() }
    }

    /// Sets the opaque `#RRGGBB` fill color for Blank mode on the active scene.
    public func setBlankColorHex(_ hex: String, recordUndo: Bool = true) {
        let normalized = Self.normalizedOpaqueHex(hex)
        if recordUndo {
            recordUndoSnapshot()
        }
        let updated = presentation.updateEditableScene(ignoreLock: true) { scene in
            scene.blankColorHex = normalized
        }
        guard updated else { return }
        commitEditableSceneIntoProfileIfLive()
        syncRenderPlan()
    }

    public static func normalizedOpaqueHex(_ raw: String) -> String {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "#", with: "")
        if cleaned.count >= 6 {
            return "#\(String(cleaned.prefix(6)).uppercased())"
        }
        return "#000000"
    }

    public func stopPrimaryScreenShare() {
        Task {
            await screenCaptureManager.stopCapture()
        }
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
        let baseName = lowerThird ? "Lower Third" : "Text Overlay"
        let layer = VideoLayer(
            name: nextNumberedLayerName(baseName: baseName),
            sourceType: .text(content: lowerThird ? "Host Name — CamSlamm" : "New Text", style: style),
            frame: frame,
            zIndex: nextZIndex(in: scope)
        )
        appendLayer(layer, scope: scope)
    }

    public func addImageOrGIFOverlayFromPanel(scope: OverlayScope = .scene) {
        let types: [UTType] = [.png, .jpeg, .gif, .webP]
        guard let rawURL = Self.openFilePanel(allowedTypes: types) else { return }
        let url = BookmarkHelper.resolvingAliasIfNeeded(rawURL)
        guard let bookmark = try? BookmarkHelper.createBookmark(for: url) else { return }
        recordUndoSnapshot()
        let baseName = url.deletingPathExtension().lastPathComponent
        let layer = VideoLayer(
            name: nextNumberedLayerName(baseName: baseName.isEmpty ? "Image" : baseName),
            sourceType: .image(bookmark: bookmark),
            frame: CGRect(x: 0.72, y: 0.05, width: 0.22, height: 0.22),
            zIndex: nextZIndex(in: scope),
            originalFileName: url.lastPathComponent
        )
        _ = try? imageLoader.loadImage(for: layer.id, bookmark: bookmark)
        appendLayer(layer, scope: scope)
    }

    public func addVideoOverlayFromPanel(scope: OverlayScope = .scene) {
        let types: [UTType] = [.movie, .mpeg4Movie, .quickTimeMovie]
        guard let rawURL = Self.openFilePanel(allowedTypes: types) else { return }
        let url = BookmarkHelper.resolvingAliasIfNeeded(rawURL)
        guard let bookmark = try? BookmarkHelper.createBookmark(for: url) else { return }
        recordUndoSnapshot()
        let options = VideoPlaybackOptions()
        let baseName = url.deletingPathExtension().lastPathComponent
        let layer = VideoLayer(
            name: nextNumberedLayerName(baseName: baseName.isEmpty ? "Movie" : baseName),
            sourceType: .video(bookmark: bookmark, options: options),
            frame: CGRect(x: 0.62, y: 0.58, width: 0.34, height: 0.34),
            zIndex: nextZIndex(in: scope),
            originalFileName: url.lastPathComponent
        )
        _ = try? videoLoader.loadVideo(for: layer.id, bookmark: bookmark, options: options)
        appendLayer(layer, scope: scope)
    }

    public enum DroppedMediaKind: Equatable, Sendable {
        case image
        case video
        case webWidget
    }

    public nonisolated static func classifyDroppedMediaURL(_ url: URL) -> DroppedMediaKind? {
        let resolved = BookmarkHelper.resolvingAliasIfNeeded(url)
        let ext = resolved.pathExtension.lowercased()
        if let type = UTType(filenameExtension: ext) {
            if type.conforms(to: .movie) || type.conforms(to: .video) {
                return .video
            }
            if type.conforms(to: .gif) || type.conforms(to: .image) {
                return .image
            }
            if type.conforms(to: .html) {
                return .webWidget
            }
        }
        switch ext {
        case "png", "jpg", "jpeg", "gif", "heic", "heif", "tif", "tiff", "webp", "bmp":
            return .image
        case "mov", "mp4", "m4v", "avi", "mkv", "webm":
            return .video
        case "html", "htm":
            return .webWidget
        default:
            return nil
        }
    }

    @discardableResult
    public func addDroppedMediaFiles(
        urls: [URL],
        scope: OverlayScope = .scene,
        dropCenter: CGPoint? = nil
    ) -> Bool {
        var addedAny = false
        var dropOffsetIndex: CGFloat = 0

        for rawURL in urls {
            let url = BookmarkHelper.resolvingAliasIfNeeded(rawURL)
            guard let kind = Self.classifyDroppedMediaURL(url),
                  let bookmark = try? BookmarkHelper.createBookmark(for: url) else {
                continue
            }

            if !addedAny {
                recordUndoSnapshot()
            }

            let offset = dropOffsetIndex * 0.025
            switch kind {
            case .image:
                let defaultSize = CGSize(width: 0.28, height: 0.28)
                let frame = Self.centeredDropFrame(
                    size: defaultSize,
                    center: dropCenter,
                    fallbackOrigin: CGPoint(x: 0.36 + offset, y: 0.36 + offset),
                    extraOffset: offset
                )
                let layer = VideoLayer(
                    name: url.lastPathComponent,
                    sourceType: .image(bookmark: bookmark),
                    frame: frame,
                    zIndex: nextZIndex(in: scope),
                    originalFileName: url.lastPathComponent
                )
                _ = try? imageLoader.loadImage(for: layer.id, bookmark: bookmark)
                appendLayer(layer, scope: scope)
                addedAny = true
                dropOffsetIndex += 1

            case .video:
                let defaultSize = CGSize(width: 0.42, height: 0.42)
                let frame = Self.centeredDropFrame(
                    size: defaultSize,
                    center: dropCenter,
                    fallbackOrigin: CGPoint(x: 0.29 + offset, y: 0.29 + offset),
                    extraOffset: offset
                )
                let options = VideoPlaybackOptions()
                let layer = VideoLayer(
                    name: url.lastPathComponent,
                    sourceType: .video(bookmark: bookmark, options: options),
                    frame: frame,
                    zIndex: nextZIndex(in: scope),
                    originalFileName: url.lastPathComponent
                )
                _ = try? videoLoader.loadVideo(for: layer.id, bookmark: bookmark, options: options)
                appendLayer(layer, scope: scope)
                addedAny = true
                dropOffsetIndex += 1

            case .webWidget:
                let defaultSize = CGSize(width: 0.50, height: 0.50)
                let frame = Self.centeredDropFrame(
                    size: defaultSize,
                    center: dropCenter,
                    fallbackOrigin: CGPoint(x: 0.25 + offset, y: 0.25 + offset),
                    extraOffset: offset
                )
                let cfg = WebWidgetLayerConfig(
                    urlString: "",
                    localFileBookmark: bookmark,
                    localFileName: url.lastPathComponent
                )
                let layer = VideoLayer(
                    name: url.lastPathComponent,
                    sourceType: .webWidget(cfg),
                    frame: frame,
                    zIndex: nextZIndex(in: scope),
                    originalFileName: url.lastPathComponent
                )
                appendLayer(layer, scope: scope)
                addedAny = true
                dropOffsetIndex += 1
            }
        }
        return addedAny
    }

    private static func centeredDropFrame(
        size: CGSize,
        center: CGPoint?,
        fallbackOrigin: CGPoint,
        extraOffset: CGFloat
    ) -> CGRect {
        let origin: CGPoint
        if let center {
            origin = CGPoint(
                x: center.x - size.width * 0.5 + extraOffset,
                y: center.y - size.height * 0.5 + extraOffset
            )
        } else {
            origin = fallbackOrigin
        }
        let clampedX = max(0, min(1.0 - size.width, origin.x))
        let clampedY = max(0, min(1.0 - size.height, origin.y))
        return CGRect(x: clampedX, y: clampedY, width: size.width, height: size.height)
    }

    public func addCameraPiPOverlay(
        deviceID: String? = nil,
        scope: OverlayScope = .scene,
        frame: CGRect? = nil
    ) {
        let device: CameraDeviceInfo?
        if let deviceID {
            device = cameraManager.availableCameras.first(where: { $0.id == deviceID })
        } else {
            device = cameraManager.availableCameras.first
        }

        let resolvedID: String
        let resolvedName: String
        if let device {
            resolvedID = device.id
            resolvedName = device.name
        } else if let deviceID {
            resolvedID = deviceID
            resolvedName = "Camera"
        } else {
            return
        }

        recordUndoSnapshot()
        let defaultFrame = CGRect(x: 0.70, y: 0.66, width: 0.26, height: 0.28)
        let targetFrame = frame ?? defaultFrame
        let clampedFrame = CGRect(
            x: max(0, min(1.0 - targetFrame.width, targetFrame.origin.x)),
            y: max(0, min(1.0 - targetFrame.height, targetFrame.origin.y)),
            width: min(1.0, max(0.05, targetFrame.width)),
            height: min(1.0, max(0.05, targetFrame.height))
        )
        let layer = VideoLayer(
            name: nextNumberedLayerName(baseName: "PiP: \(resolvedName)"),
            sourceType: .camera(deviceID: resolvedID),
            frame: clampedFrame,
            zIndex: nextZIndex(in: scope),
            cornerRadius: 16,
            borderWidth: 3,
            borderColorHex: "#FFFFFF"
        )
        appendLayer(layer, scope: scope)
        Task { await syncHardwareForActiveScene() }
    }

    public func addShapeOverlay(
        scope: OverlayScope = .scene,
        fillColorHex: String = "#2563EBFF",
        shapeKind: LayerShapeKind = .rectangle
    ) {
        recordUndoSnapshot()
        let isCircle = shapeKind == .circle
        let layer = VideoLayer(
            name: nextNumberedLayerName(baseName: isCircle ? "Circle" : "Rectangle"),
            sourceType: .shape(fillColorHex: fillColorHex),
            frame: isCircle
                ? CGRect(x: 0.38, y: 0.28, width: 0.24, height: 0.42)
                : CGRect(x: 0.30, y: 0.30, width: 0.40, height: 0.30),
            zIndex: nextZIndex(in: scope),
            opacity: 0.9,
            cornerRadius: 0,
            borderWidth: 0,
            borderColorHex: "#FFFFFFFF",
            shapeKind: shapeKind
        )
        appendLayer(layer, scope: scope)
    }

    @discardableResult
    public func addLiveChatOverlay(
        scope: OverlayScope = .scene,
        config: LiveChatLayerConfig = LiveChatLayerConfig()
    ) -> VideoLayer {
        recordUndoSnapshot()
        let layer = VideoLayer(
            name: nextNumberedLayerName(baseName: "Live Chat"),
            sourceType: .liveChat(config),
            frame: CGRect(x: 0.66, y: 0.14, width: 0.31, height: 0.72),
            zIndex: nextZIndex(in: scope),
            opacity: 1.0,
            cornerRadius: 0,
            borderWidth: 0,
            borderColorHex: "#FFFFFFFF"
        )
        appendLayer(layer, scope: scope)
        return layer
    }

    @discardableResult
    public func addWebWidgetOverlay(
        scope: OverlayScope = .scene,
        config: WebWidgetLayerConfig = WebWidgetLayerConfig(),
        name: String? = nil
    ) -> VideoLayer {
        recordUndoSnapshot()
        let resolvedName: String
        if let custom = name?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            resolvedName = uniqueLayerName(proposed: custom)
        } else {
            resolvedName = nextNumberedLayerName(baseName: "Web Widget")
        }
        let layer = VideoLayer(
            name: resolvedName,
            sourceType: .webWidget(config),
            frame: CGRect(x: 0.10, y: 0.10, width: 0.80, height: 0.80),
            zIndex: nextZIndex(in: scope),
            opacity: 1.0,
            cornerRadius: 0,
            borderWidth: 0,
            borderColorHex: "#FFFFFFFF"
        )
        appendLayer(layer, scope: scope)
        return layer
    }

    public func chooseLocalWebWidgetFile(scope: OverlayScope = .scene) {
        let panel = NSOpenPanel()
        panel.title = "Choose Local HTML Web Widget"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.html]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let bookmark = try? url.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) else {
            statusBannerMessage = "Could not create bookmark for \(url.lastPathComponent)"
            return
        }
        let config = WebWidgetLayerConfig(
            urlString: "",
            localFileBookmark: bookmark,
            pixelWidth: 1280,
            pixelHeight: 720,
            targetFPS: 20,
            transparentBackground: true
        )
        _ = addWebWidgetOverlay(
            scope: scope,
            config: config,
            name: url.deletingPathExtension().lastPathComponent
        )
    }

    public func addDesktopOverlay(source: ShareableDesktopSource, scope: OverlayScope = .scene) {
        recordUndoSnapshot()
        let initialFrame = ScreenCaptureManager.normalizedInitialFrame(for: source.pixelSize)
        let layer = VideoLayer(
            name: uniqueLayerName(proposed: source.title),
            sourceType: .screenShare(displayHint: source.id),
            frame: initialFrame,
            zIndex: nextZIndex(in: scope),
            opacity: 1.0,
            cornerRadius: 0,
            borderWidth: 0,
            borderColorHex: "#FFFFFFFF"
        )
        appendLayer(layer, scope: scope)
        Task { await syncHardwareForActiveScene() }
    }

    public func updateDesktopOverlaySource(layerID: UUID, scope: OverlayScope, source: ShareableDesktopSource) {
        guard var existing = layer(withID: layerID, scope: scope) else { return }
        recordUndoSnapshot()
        existing.name = uniqueLayerName(proposed: source.title, excludingLayerID: layerID)
        existing.sourceType = .screenShare(displayHint: source.id)
        updateLayer(existing, scope: scope, persist: true, allowLockedEdit: true)
        Task { await syncHardwareForActiveScene() }
    }

    public static let maxLayerNameLength = 128

    public enum LayerRenameResult: Equatable, Sendable {
        case renamed(String)
        case unchanged
        case empty
        case duplicate
    }

    private func allLayerNamesInActiveScene(excludingLayerID: UUID? = nil) -> [String] {
        let combined = editableScene.layers + activeProfile.globalLayers
        return combined.compactMap { layer in
            if let excluded = excludingLayerID, layer.id == excluded { return nil }
            return layer.name
        }
    }

    public func isLayerNameDuplicate(_ candidate: String, excludingLayerID: UUID? = nil) -> Bool {
        let normalized = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return false }
        return allLayerNamesInActiveScene(excludingLayerID: excludingLayerID).contains {
            $0.caseInsensitiveCompare(normalized) == .orderedSame
        }
    }

    public static func clampedLayerName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count <= maxLayerNameLength {
            return trimmed
        }
        return String(trimmed.prefix(maxLayerNameLength))
    }

    /// Generates a unique numbered name starting at `1` for an object type (e.g. `"Rectangle 1"`, `"Rectangle 2"`).
    public func nextNumberedLayerName(baseName: String, excludingLayerID: UUID? = nil) -> String {
        let cleanBase = Self.clampedLayerName(baseName).isEmpty ? "Layer" : Self.clampedLayerName(baseName)
        var counter = 1
        while true {
            let suffix = " \(counter)"
            let maxPrefixLen = max(1, Self.maxLayerNameLength - suffix.count)
            let prefix = cleanBase.count > maxPrefixLen ? String(cleanBase.prefix(maxPrefixLen)) : cleanBase
            let candidate = "\(prefix)\(suffix)"
            if !isLayerNameDuplicate(candidate, excludingLayerID: excludingLayerID) {
                return candidate
            }
            counter += 1
        }
    }

    /// Ensures `proposed` is non-empty, <= 128 characters, and unique in the active scene.
    public func uniqueLayerName(proposed: String, excludingLayerID: UUID? = nil) -> String {
        let clamped = Self.clampedLayerName(proposed)
        let base = clamped.isEmpty ? "Layer" : clamped
        if !isLayerNameDuplicate(base, excludingLayerID: excludingLayerID) {
            return base
        }
        return nextNumberedLayerName(baseName: base, excludingLayerID: excludingLayerID)
    }

    public func appendLayer(_ layer: VideoLayer, scope: OverlayScope) {
        var uniqueLayer = layer
        uniqueLayer.name = uniqueLayerName(proposed: layer.name, excludingLayerID: layer.id)
        switch scope {
        case .global:
            var profile = activeProfile
            profile.globalLayers.append(uniqueLayer)
            activeProfile = profile
        case .scene:
            _ = presentation.updateEditableScene { scene in
                scene.layers.append(uniqueLayer)
            }
            commitEditableSceneIntoProfileIfLive()
        }
        setLayerSelection(ids: [uniqueLayer.id], primaryID: uniqueLayer.id, anchorID: uniqueLayer.id, scope: scope)
        syncRenderPlan()
    }

    public func clearLayerSelection() {
        if croppingLayerID != nil {
            exitCropMode(commit: true)
        }
        isSyncingSelection = true
        selectedLayerScopesByID = [:]
        selectedLayerIDs = []
        selectedLayerID = nil
        selectionAnchorLayerID = nil
        isSyncingSelection = false
    }

    public func isLayerInCropMode(_ id: UUID, scope: OverlayScope) -> Bool {
        croppingLayerID == id && croppingLayerScope == scope
    }

    public func beginCropMode(for id: UUID, scope: OverlayScope) {
        let layers = (scope == .global) ? activeProfile.globalLayers : editableScene.layers
        guard let layer = layers.first(where: { $0.id == id }), !layer.isLocked else { return }
        if croppingLayerID == id && croppingLayerScope == scope {
            return
        }
        if croppingLayerID != nil {
            exitCropMode(commit: true)
        }
        setLayerSelection(ids: [id], primaryID: id, anchorID: id, scope: scope)
        cropPreEditSnapshot = layer.cropInsets
        croppingLayerID = id
        croppingLayerScope = scope
    }

    public func exitCropMode(commit: Bool = true) {
        guard let cropID = croppingLayerID, let cropScope = croppingLayerScope else { return }
        let snapshot = cropPreEditSnapshot
        croppingLayerID = nil
        croppingLayerScope = nil
        cropPreEditSnapshot = nil

        if !commit, let snapshot {
            let layers = (cropScope == .global) ? activeProfile.globalLayers : editableScene.layers
            if var layer = layers.first(where: { $0.id == cropID }), layer.cropInsets != snapshot {
                layer.cropInsets = snapshot.clamped()
                updateLayer(layer, scope: cropScope, persist: true)
            }
        } else {
            finishLayerDrag()
        }
    }

    public func revertCropMode() {
        exitCropMode(commit: false)
    }

    public func selectAllLayers(scope: OverlayScope? = nil) {
        let targetScope = scope ?? selectedLayerScope
        let ordered = layersInDisplayOrder(scope: targetScope)
        guard !ordered.isEmpty else { return }
        setLayerSelection(
            ids: Set(ordered.map(\.id)),
            primaryID: ordered.first?.id,
            anchorID: ordered.first?.id,
            scope: targetScope
        )
    }

    public func isLayerSelected(_ id: UUID, scope: OverlayScope) -> Bool {
        selectedLayerScopesByID[id] == scope
    }

    public func setLayerSelection(
        ids: Set<UUID>,
        primaryID: UUID?,
        anchorID: UUID?,
        scope: OverlayScope
    ) {
        var map: [UUID: OverlayScope] = [:]
        for id in ids {
            map[id] = scope
        }
        setScopedLayerSelection(
            scopesByID: map,
            primaryID: primaryID,
            primaryScope: scope,
            anchorID: anchorID
        )
    }

    public func setScopedLayerSelection(
        scopesByID: [UUID: OverlayScope],
        primaryID: UUID?,
        primaryScope: OverlayScope?,
        anchorID: UUID?
    ) {
        if let cropID = croppingLayerID,
           let cropScope = croppingLayerScope,
           scopesByID[cropID] != cropScope {
            exitCropMode(commit: true)
        }
        isSyncingSelection = true
        selectedLayerScopesByID = scopesByID
        selectedLayerIDs = Set(scopesByID.keys)

        if let primary = primaryID, let pScope = scopesByID[primary] {
            selectedLayerID = primary
            selectedLayerScope = pScope
        } else if let fallbackScope = primaryScope,
                  let firstInScope = layersInDisplayOrder(scope: fallbackScope).first(where: { scopesByID[$0.id] == fallbackScope }) {
            selectedLayerID = firstInScope.id
            selectedLayerScope = fallbackScope
        } else if let firstScene = layersInDisplayOrder(scope: .scene).first(where: { scopesByID[$0.id] == .scene }) {
            selectedLayerID = firstScene.id
            selectedLayerScope = .scene
        } else if let firstGlobal = layersInDisplayOrder(scope: .global).first(where: { scopesByID[$0.id] == .global }) {
            selectedLayerID = firstGlobal.id
            selectedLayerScope = .global
        } else {
            selectedLayerID = nil
            if let fallbackScope = primaryScope {
                selectedLayerScope = fallbackScope
            }
        }
        selectionAnchorLayerID = anchorID
        isSyncingSelection = false
    }

    /// Standard macOS multi-selection rules with cross-scope support (Build 70):
    /// - Plain click on unselected layer: selects only that layer.
    /// - Plain click on already-selected layer: keeps it selected.
    /// - Command-click: toggles `(id, scope)` across both Current Scene and All Scenes.
    /// - Shift-click: extends contiguous range within `scope` (preserving selections in the other scope),
    ///   or adds `(id, scope)` if the anchor is in the other scope.
    public func handleLayerClick(
        id: UUID,
        scope: OverlayScope,
        commandPressed: Bool,
        shiftPressed: Bool
    ) {
        let ordered = layersInDisplayOrder(scope: scope)
        guard let clickedIndex = ordered.firstIndex(where: { $0.id == id }) else { return }

        if shiftPressed {
            var nextMap = selectedLayerScopesByID
            if let anchorID = selectionAnchorLayerID ?? selectedLayerID,
               nextMap[anchorID] == scope,
               let anchorIndex = ordered.firstIndex(where: { $0.id == anchorID }) {
                let lower = min(anchorIndex, clickedIndex)
                let upper = max(anchorIndex, clickedIndex)
                for layer in ordered[lower...upper] {
                    nextMap[layer.id] = scope
                }
                setScopedLayerSelection(
                    scopesByID: nextMap,
                    primaryID: id,
                    primaryScope: scope,
                    anchorID: ordered[anchorIndex].id
                )
            } else {
                nextMap[id] = scope
                setScopedLayerSelection(
                    scopesByID: nextMap,
                    primaryID: id,
                    primaryScope: scope,
                    anchorID: id
                )
            }
            return
        }

        if commandPressed {
            var nextMap = selectedLayerScopesByID
            if nextMap[id] == scope {
                nextMap.removeValue(forKey: id)
                let nextPrimary = ordered.first(where: { nextMap[$0.id] == scope })?.id ?? nextMap.keys.first
                let nextScope = nextPrimary.flatMap { nextMap[$0] } ?? scope
                setScopedLayerSelection(
                    scopesByID: nextMap,
                    primaryID: nextPrimary,
                    primaryScope: nextScope,
                    anchorID: nextPrimary
                )
            } else {
                nextMap[id] = scope
                setScopedLayerSelection(
                    scopesByID: nextMap,
                    primaryID: id,
                    primaryScope: scope,
                    anchorID: id
                )
            }
            return
        }

        // Plain click: clicking an already-selected layer keeps selection unchanged.
        if selectedLayerScopesByID[id] == scope {
            return
        }

        setLayerSelection(ids: [id], primaryID: id, anchorID: id, scope: scope)
    }

    /// Main Window canvas click selection rules (Build 70 — cross-scope enabled):
    /// - Shift-click (or Command-click) on a selected object: unselects that object.
    /// - Shift-click (or Command-click) on an unselected object: adds it to the set of selected objects
    ///   (even across Current Scene `.scene` and All Scenes `.global`).
    /// - Single unmodified click: deselects all other layers and selects only the clicked object
    ///   (pass `preserveMultiSelectionIfAlreadySelected: true` when starting a multi-object drag).
    public func handleCanvasLayerClick(
        id: UUID,
        scope: OverlayScope,
        commandPressed: Bool,
        shiftPressed: Bool,
        preserveMultiSelectionIfAlreadySelected: Bool = false
    ) {
        let ordered = layersInDisplayOrder(scope: scope)
        guard ordered.contains(where: { $0.id == id }) else { return }

        if shiftPressed || commandPressed {
            var nextMap = selectedLayerScopesByID
            if nextMap[id] == scope {
                nextMap.removeValue(forKey: id)
                let nextPrimary = ordered.first(where: { nextMap[$0.id] == scope })?.id ?? nextMap.keys.first
                let nextScope = nextPrimary.flatMap { nextMap[$0] } ?? scope
                setScopedLayerSelection(
                    scopesByID: nextMap,
                    primaryID: nextPrimary,
                    primaryScope: nextScope,
                    anchorID: nextPrimary
                )
            } else {
                nextMap[id] = scope
                setScopedLayerSelection(
                    scopesByID: nextMap,
                    primaryID: id,
                    primaryScope: scope,
                    anchorID: id
                )
            }
            return
        }

        if preserveMultiSelectionIfAlreadySelected,
           selectedLayerScopesByID[id] == scope {
            return
        }

        setLayerSelection(ids: [id], primaryID: id, anchorID: id, scope: scope)
    }

    /// Double-clicking a layer selects it if unselected, or leaves the current selection completely unchanged if already selected.
    public func handleLayerDoubleClick(id: UUID, scope: OverlayScope) {
        if isLayerSelected(id, scope: scope) {
            return
        }
        setLayerSelection(ids: [id], primaryID: id, anchorID: id, scope: scope)
    }

    /// Extends contiguous Shift-drag selection between the anchor layer and the layer under the cursor.
    public func extendShiftSelection(to targetID: UUID, startingFrom startID: UUID, scope: OverlayScope) {
        let ordered = layersInDisplayOrder(scope: scope)
        guard let targetIndex = ordered.firstIndex(where: { $0.id == targetID }) else { return }

        let anchorIndex: Int
        if selectedLayerScope == scope,
           let anchorID = selectionAnchorLayerID,
           let idx = ordered.firstIndex(where: { $0.id == anchorID }) {
            anchorIndex = idx
        } else if let startIdx = ordered.firstIndex(where: { $0.id == startID }) {
            anchorIndex = startIdx
        } else {
            anchorIndex = targetIndex
        }

        let lower = min(anchorIndex, targetIndex)
        let upper = max(anchorIndex, targetIndex)
        let rangeIDs = Set(ordered[lower...upper].map(\.id))
        setLayerSelection(
            ids: rangeIDs,
            primaryID: targetID,
            anchorID: ordered[anchorIndex].id,
            scope: scope
        )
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

    /// Moves one or more layers to `targetDisplayIndex` (0 = topmost/frontmost, `count` = bottommost/backmost),
    /// preserving their relative order and collapsing any gaps between selected layers. Works even on locked layers.
    public func moveLayers(ids: Set<UUID>, toDisplayIndex targetDisplayIndex: Int, scope: OverlayScope) {
        guard !ids.isEmpty else { return }
        let sorted = layersInDisplayOrder(scope: scope)
        let clampedTarget = max(0, min(sorted.count, targetDisplayIndex))

        let moving = sorted.filter { ids.contains($0.id) }
        guard !moving.isEmpty else { return }
        let remaining = sorted.filter { !ids.contains($0.id) }

        let countAboveTarget = sorted.prefix(clampedTarget).filter { ids.contains($0.id) }.count
        let insertionIndex = max(0, min(remaining.count, clampedTarget - countAboveTarget))

        var reordered = remaining
        reordered.insert(contentsOf: moving, at: insertionIndex)

        guard reordered.map(\.id) != sorted.map(\.id) else { return }

        recordUndoSnapshot()
        let total = reordered.count
        for idx in reordered.indices {
            reordered[idx].zIndex = total - idx
        }

        switch scope {
        case .global:
            var profile = activeProfile
            profile.globalLayers = reordered
            activeProfile = profile
        case .scene:
            _ = presentation.updateEditableScene { scene in
                scene.layers = reordered
            }
            commitEditableSceneIntoProfileIfLive()
        }
        syncRenderPlan()
    }

    /// Moves or copies one or more layers between `fromScope` and `toScope` at `toDisplayIndex`
    /// (0 = topmost/frontmost). Holding Option (`copy: true`) duplicates the layers into `toScope`.
    public func transferLayers(
        ids: Set<UUID>,
        fromScope: OverlayScope,
        toScope: OverlayScope,
        toDisplayIndex targetDisplayIndex: Int,
        copy: Bool
    ) {
        guard !ids.isEmpty else { return }

        if fromScope == toScope && !copy {
            moveLayers(ids: ids, toDisplayIndex: targetDisplayIndex, scope: fromScope)
            return
        }

        let sourceSorted = layersInDisplayOrder(scope: fromScope)
        let selectedSource = sourceSorted.filter { ids.contains($0.id) }
        guard !selectedSource.isEmpty else { return }

        recordUndoSnapshot()

        let itemsToInsert: [VideoLayer]
        if copy {
            itemsToInsert = selectedSource.map { original in
                var clone = original
                clone.id = UUID()
                clone.isLocked = false
                if fromScope == toScope {
                    clone.name = "\(original.name) Copy"
                    clone.frame.origin.x = min(max(0, 1.0 - clone.frame.width), clone.frame.origin.x + 0.03)
                    clone.frame.origin.y = min(max(0, 1.0 - clone.frame.height), clone.frame.origin.y + 0.03)
                }
                preloadAssetIfNeeded(for: clone)
                return clone
            }
        } else {
            itemsToInsert = selectedSource
        }

        // Remove from source scope if moving across scopes
        if !copy && fromScope != toScope {
            var remainingSource = sourceSorted.filter { !ids.contains($0.id) }
            let srcTotal = remainingSource.count
            for idx in remainingSource.indices {
                remainingSource[idx].zIndex = srcTotal - idx
            }
            setLayers(remainingSource, for: fromScope)
        }

        // Insert into destination scope at targetDisplayIndex
        var destSorted = layersInDisplayOrder(scope: toScope)
        let clampedIndex = max(0, min(destSorted.count, targetDisplayIndex))
        destSorted.insert(contentsOf: itemsToInsert, at: clampedIndex)
        let destTotal = destSorted.count
        for idx in destSorted.indices {
            destSorted[idx].zIndex = destTotal - idx
        }
        setLayers(destSorted, for: toScope)

        let insertedIDs = Set(itemsToInsert.map(\.id))
        setLayerSelection(
            ids: insertedIDs,
            primaryID: itemsToInsert.first?.id,
            anchorID: itemsToInsert.first?.id,
            scope: toScope
        )
        syncRenderPlan()
        Task { await syncHardwareForActiveScene() }
    }

    @discardableResult
    public func renameLayer(id: UUID, scope: OverlayScope, newName: String) -> LayerRenameResult {
        let trimmed = Self.clampedLayerName(newName)
        guard !trimmed.isEmpty else {
            return .empty
        }
        guard var target = layer(withID: id, scope: scope) else {
            return .unchanged
        }
        if target.name == trimmed {
            return .unchanged
        }
        if isLayerNameDuplicate(trimmed, excludingLayerID: id) {
            return .duplicate
        }
        recordUndoSnapshot()
        target.name = trimmed
        updateLayer(target, scope: scope, persist: true, allowLockedEdit: true)
        return .renamed(trimmed)
    }

    private func setLayers(_ layers: [VideoLayer], for scope: OverlayScope) {
        switch scope {
        case .global:
            var profile = activeProfile
            profile.globalLayers = layers
            activeProfile = profile
        case .scene:
            _ = presentation.updateEditableScene { scene in
                scene.layers = layers
            }
            commitEditableSceneIntoProfileIfLive()
        }
    }

    /// Reorders layers by dragging one layer onto another in the Compositing list (works even on locked layers).
    public func moveLayer(draggedID: UUID, toTargetID targetID: UUID, scope: OverlayScope) {
        guard draggedID != targetID else { return }
        let currentLayers = layersInDisplayOrder(scope: scope)
        guard let fromIndex = currentLayers.firstIndex(where: { $0.id == draggedID }),
              let toIndex = currentLayers.firstIndex(where: { $0.id == targetID }) else {
            return
        }
        let destination = toIndex > fromIndex ? toIndex + 1 : toIndex
        moveLayers(ids: [draggedID], toDisplayIndex: destination, scope: scope)
    }

    public func sendLayerToFront(id: UUID, scope: OverlayScope) {
        moveLayers(ids: [id], toDisplayIndex: 0, scope: scope)
    }

    public func sendLayerToBack(id: UUID, scope: OverlayScope) {
        let count = layersInDisplayOrder(scope: scope).count
        moveLayers(ids: [id], toDisplayIndex: count, scope: scope)
    }

    public func moveLayerUp(id: UUID, scope: OverlayScope) {
        let sorted = layersInDisplayOrder(scope: scope)
        guard let index = sorted.firstIndex(where: { $0.id == id }), index > 0 else { return }
        moveLayers(ids: [id], toDisplayIndex: index - 1, scope: scope)
    }

    public func moveLayerDown(id: UUID, scope: OverlayScope) {
        let sorted = layersInDisplayOrder(scope: scope)
        guard let index = sorted.firstIndex(where: { $0.id == id }), index + 1 < sorted.count else { return }
        moveLayers(ids: [id], toDisplayIndex: index + 2, scope: scope)
    }

    private func selectedIDs(in scope: OverlayScope) -> Set<UUID> {
        Set(selectedLayerScopesByID.compactMap { $0.value == scope ? $0.key : nil })
    }

    public func sendSelectedLayersToFront() {
        guard hasCompositeLayerSelection else { return }
        for scope in [OverlayScope.scene, OverlayScope.global] {
            let ids = selectedIDs(in: scope)
            if !ids.isEmpty {
                moveLayers(ids: ids, toDisplayIndex: 0, scope: scope)
            }
        }
    }

    public func sendSelectedLayersToBack() {
        guard hasCompositeLayerSelection else { return }
        for scope in [OverlayScope.scene, OverlayScope.global] {
            let ids = selectedIDs(in: scope)
            if !ids.isEmpty {
                let count = layersInDisplayOrder(scope: scope).count
                moveLayers(ids: ids, toDisplayIndex: count, scope: scope)
            }
        }
    }

    public func moveSelectedLayersUp() {
        guard hasCompositeLayerSelection else { return }
        for scope in [OverlayScope.scene, OverlayScope.global] {
            let ids = selectedIDs(in: scope)
            guard !ids.isEmpty else { continue }
            let sorted = layersInDisplayOrder(scope: scope)
            let indices = sorted.enumerated().compactMap { ids.contains($0.element.id) ? $0.offset : nil }
            guard let firstIdx = indices.first, firstIdx > 0 else { continue }
            moveLayers(ids: ids, toDisplayIndex: firstIdx - 1, scope: scope)
        }
    }

    public func moveSelectedLayersDown() {
        guard hasCompositeLayerSelection else { return }
        for scope in [OverlayScope.scene, OverlayScope.global] {
            let ids = selectedIDs(in: scope)
            guard !ids.isEmpty else { continue }
            let sorted = layersInDisplayOrder(scope: scope)
            let indices = sorted.enumerated().compactMap { ids.contains($0.element.id) ? $0.offset : nil }
            guard let lastIdx = indices.last, lastIdx + 1 < sorted.count else { continue }
            moveLayers(ids: ids, toDisplayIndex: lastIdx + 2, scope: scope)
        }
    }

    /// Hides the specified layers even if they are locked.
    public func hideLayers(ids: Set<UUID>, scope: OverlayScope) {
        guard !ids.isEmpty else { return }
        let targets = layersInDisplayOrder(scope: scope).filter { ids.contains($0.id) && $0.isVisible }
        guard !targets.isEmpty else { return }
        recordUndoSnapshot()
        for (idx, var layer) in targets.enumerated() {
            layer.isVisible = false
            updateLayer(layer, scope: scope, persist: idx == targets.count - 1, allowLockedEdit: true)
        }
        syncRenderPlan()
    }

    /// Hides all currently selected layers across both Current Scene and All Scenes (even if locked).
    public func hideSelectedLayers() {
        let targets = selectedScopedLayersInDisplayOrder.filter { $0.layer.isVisible }
        guard !targets.isEmpty else { return }
        recordUndoSnapshot()
        for (idx, item) in targets.enumerated() {
            var copy = item.layer
            copy.isVisible = false
            updateLayer(copy, scope: item.scope, persist: idx == targets.count - 1, allowLockedEdit: true)
        }
        syncRenderPlan()
    }

    /// Hides all selected layers if any is visible, or shows them all if every selected layer is hidden (works even on locked layers).
    public func toggleHideSelectedLayers() {
        guard hasCompositeLayerSelection else { return }
        let targets = selectedScopedLayersInDisplayOrder
        guard !targets.isEmpty else { return }
        let makeVisible = targets.allSatisfy { !$0.layer.isVisible }
        recordUndoSnapshot()
        for (idx, item) in targets.enumerated() {
            var copy = item.layer
            copy.isVisible = makeVisible
            updateLayer(copy, scope: item.scope, persist: idx == targets.count - 1, allowLockedEdit: true)
        }
        syncRenderPlan()
    }

    public func toggleLayerLock(id: UUID, scope: OverlayScope) {
        guard var target = layer(withID: id, scope: scope) else { return }
        recordUndoSnapshot()
        target.isLocked.toggle()
        updateLayer(target, scope: scope, persist: true, allowLockedEdit: true)
    }

    public func duplicateSelectedLayer() {
        let targets = selectedScopedLayersInDisplayOrder
        guard !targets.isEmpty else { return }
        recordUndoSnapshot()
        var newScopesByID: [UUID: OverlayScope] = [:]
        var lastID: UUID?
        var lastScope: OverlayScope = selectedLayerScope
        for item in targets.reversed() {
            var copy = item.layer
            copy.id = UUID()
            copy.name = "\(copy.name) Copy"
            copy.isLocked = false
            copy.frame.origin.x = min(max(0, 1.0 - copy.frame.width), copy.frame.origin.x + 0.03)
            copy.frame.origin.y = min(max(0, 1.0 - copy.frame.height), copy.frame.origin.y + 0.03)
            copy.zIndex = nextZIndex(in: item.scope)
            preloadAssetIfNeeded(for: copy)
            appendLayer(copy, scope: item.scope)
            newScopesByID[copy.id] = item.scope
            lastID = copy.id
            lastScope = item.scope
        }
        setScopedLayerSelection(
            scopesByID: newScopesByID,
            primaryID: lastID,
            primaryScope: lastScope,
            anchorID: lastID
        )
    }

    public func deleteSelectedLayer() {
        let unlockedTargets = selectedScopedLayersInDisplayOrder.filter { !$0.layer.isLocked }
        guard !unlockedTargets.isEmpty else { return }
        let sceneUnlockedIDs = Set(unlockedTargets.filter { $0.scope == .scene }.map(\.layer.id))
        let globalUnlockedIDs = Set(unlockedTargets.filter { $0.scope == .global }.map(\.layer.id))
        let allUnlockedIDs = sceneUnlockedIDs.union(globalUnlockedIDs)

        recordUndoSnapshot()
        if !globalUnlockedIDs.isEmpty {
            var profile = activeProfile
            profile.globalLayers.removeAll { globalUnlockedIDs.contains($0.id) }
            activeProfile = profile
        }
        if !sceneUnlockedIDs.isEmpty {
            _ = presentation.updateEditableScene { scene in
                scene.layers.removeAll { sceneUnlockedIDs.contains($0.id) }
            }
            commitEditableSceneIntoProfileIfLive()
        }
        for id in allUnlockedIDs {
            imageLoader.evict(layerID: id)
            videoLoader.unload(layerID: id)
        }
        var remaining = selectedLayerScopesByID
        for id in allUnlockedIDs {
            remaining.removeValue(forKey: id)
        }
        if remaining.isEmpty {
            clearLayerSelection()
        } else {
            let primary = remaining.keys.first
            let primaryScope = primary.flatMap { remaining[$0] } ?? selectedLayerScope
            setScopedLayerSelection(scopesByID: remaining, primaryID: primary, primaryScope: primaryScope, anchorID: primary)
        }
        syncRenderPlan()
        Task { await syncHardwareForActiveScene() }
    }

    /// Deletes specific unlocked layers in `scope` immediately (undoable, no confirmation — used by drag-to-trash).
    public func deleteLayers(ids: Set<UUID>, scope: OverlayScope) {
        let source = scope == .global ? activeProfile.globalLayers : editableScene.layers
        let unlockedIDs = Set(source.filter { ids.contains($0.id) && !$0.isLocked }.map(\.id))
        guard !unlockedIDs.isEmpty else { return }
        recordUndoSnapshot()
        switch scope {
        case .global:
            var profile = activeProfile
            profile.globalLayers.removeAll { unlockedIDs.contains($0.id) }
            activeProfile = profile
        case .scene:
            _ = presentation.updateEditableScene { scene in
                scene.layers.removeAll { unlockedIDs.contains($0.id) }
            }
            commitEditableSceneIntoProfileIfLive()
        }
        for id in unlockedIDs {
            imageLoader.evict(layerID: id)
            videoLoader.unload(layerID: id)
        }
        var remaining = selectedLayerScopesByID
        for id in unlockedIDs where remaining[id] == scope {
            remaining.removeValue(forKey: id)
        }
        if remaining.isEmpty {
            clearLayerSelection()
        } else {
            let primary = remaining.keys.first
            let primaryScope = primary.flatMap { remaining[$0] } ?? selectedLayerScope
            setScopedLayerSelection(scopesByID: remaining, primaryID: primary, primaryScope: primaryScope, anchorID: primary)
        }
        syncRenderPlan()
        Task { await syncHardwareForActiveScene() }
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
        let maxNorm = CGFloat(LayerGeometryMath.maxCanvasExtentMultiplier)
        let newW = max(0.05, min(maxNorm, layer.frame.width * scaleFactor))
        let newH = max(0.05, min(maxNorm, layer.frame.height * scaleFactor))
        layer.frame = CGRect(
            x: max(-maxNorm, min(maxNorm, cx - newW * 0.5)),
            y: max(-maxNorm, min(maxNorm, cy - newH * 0.5)),
            width: newW,
            height: newH
        )
        updateLayer(layer, scope: selectedLayerScope)
    }

    public func nudgeSelectedOverlay(dx: CGFloat, dy: CGFloat) {
        let targets = selectedScopedLayersInDisplayOrder.filter { !$0.layer.isLocked }
        guard !targets.isEmpty else { return }
        let maxNorm = CGFloat(LayerGeometryMath.maxCanvasExtentMultiplier)
        for (idx, item) in targets.enumerated() {
            var copy = item.layer
            let newX = max(-maxNorm, min(maxNorm, copy.frame.origin.x + dx))
            let newY = max(-maxNorm, min(maxNorm, copy.frame.origin.y + dy))
            copy.frame.origin = CGPoint(x: newX, y: newY)
            updateLayer(copy, scope: item.scope, persist: idx == targets.count - 1)
        }
    }

    public func updateLayerFrames(_ framesByID: [UUID: CGRect], scope: OverlayScope, persist: Bool = false) {
        let scopesByID = Dictionary(uniqueKeysWithValues: framesByID.keys.map { ($0, scope) })
        updateScopedLayerFrames(framesByID, scopesByID: scopesByID, persist: persist)
    }

    public func updateScopedLayerFrames(
        _ framesByID: [UUID: CGRect],
        scopesByID: [UUID: OverlayScope],
        persist: Bool = false
    ) {
        let entries = Array(framesByID)
        guard !entries.isEmpty else { return }
        for (idx, entry) in entries.enumerated() {
            guard let scope = scopesByID[entry.key],
                  var layer = layer(withID: entry.key, scope: scope),
                  !layer.isLocked else { continue }
            layer.frame = entry.value
            updateLayer(layer, scope: scope, persist: persist && idx == entries.count - 1)
        }
    }

    public func updateLayerCrops(_ cropsByID: [UUID: LayerCropInsets], scope: OverlayScope, persist: Bool = false) {
        let scopesByID = Dictionary(uniqueKeysWithValues: cropsByID.keys.map { ($0, scope) })
        updateScopedLayerCrops(cropsByID, scopesByID: scopesByID, persist: persist)
    }

    public func updateScopedLayerCrops(
        _ cropsByID: [UUID: LayerCropInsets],
        scopesByID: [UUID: OverlayScope],
        persist: Bool = false
    ) {
        let entries = Array(cropsByID)
        guard !entries.isEmpty else { return }
        for (idx, entry) in entries.enumerated() {
            guard let scope = scopesByID[entry.key],
                  var layer = layer(withID: entry.key, scope: scope),
                  !layer.isLocked else { continue }
            layer.cropInsets = entry.value.clamped()
            updateLayer(layer, scope: scope, persist: persist && idx == entries.count - 1)
        }
    }

    public func cutSelectedOverlay() {
        let unlocked = selectedLayersInDisplayOrder.filter { !$0.isLocked }
        guard !unlocked.isEmpty else { return }
        copiedLayers = unlocked
        hasCopiedOverlay = true
        deleteSelectedLayer()
    }

    public func copySelectedOverlay() {
        let targets = selectedLayersInDisplayOrder
        guard !targets.isEmpty else { return }
        copiedLayers = targets
        hasCopiedOverlay = true
    }

    public func pasteAsOverlay() {
        guard !copiedLayers.isEmpty else { return }
        recordUndoSnapshot()
        var pastedIDs: Set<UUID> = []
        var lastID: UUID?
        for original in copiedLayers.reversed() {
            var copy = original
            copy.id = UUID()
            copy.name = "\(copy.name) Copy"
            copy.isLocked = false
            copy.frame.origin.x = min(max(0, 1.0 - copy.frame.width), copy.frame.origin.x + 0.03)
            copy.frame.origin.y = min(max(0, 1.0 - copy.frame.height), copy.frame.origin.y + 0.03)
            copy.zIndex = nextZIndex(in: selectedLayerScope)
            preloadAssetIfNeeded(for: copy)
            appendLayer(copy, scope: selectedLayerScope)
            pastedIDs.insert(copy.id)
            lastID = copy.id
        }
        setLayerSelection(ids: pastedIDs, primaryID: lastID, anchorID: lastID, scope: selectedLayerScope)
        Task { await syncHardwareForActiveScene() }
    }

    private func preloadAssetIfNeeded(for layer: VideoLayer) {
        switch layer.sourceType {
        case .image(let bookmark):
            _ = try? imageLoader.loadImage(for: layer.id, bookmark: bookmark)
        case .video(let bookmark, let options):
            _ = try? videoLoader.loadVideo(for: layer.id, bookmark: bookmark, options: options)
        case .camera, .screenShare, .text, .shape, .liveChat, .webWidget:
            break
        }
    }

    public func pasteOverlaySettings() {
        guard let source = copiedLayers.first, var target = selectedLayer, !target.isLocked else { return }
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
        guard let source = copiedLayers.first,
              case .text(_, let sourceStyle) = source.sourceType,
              var target = selectedLayer,
              !target.isLocked,
              case .text(let targetContent, _) = target.sourceType else { return }
        recordUndoSnapshot()
        target.sourceType = .text(content: targetContent, style: sourceStyle)
        updateLayer(target, scope: selectedLayerScope)
    }

    // MARK: - Audio & Camera Effects

    public var isPrimaryMicMuted: Bool {
        editableScene.isPrimaryMicrophoneMuted
    }

    public var isLivePrimaryMicMuted: Bool {
        presentation.liveScene.isPrimaryMicrophoneMuted
    }

    public static func audioMuteWarningText(isPrimaryMuted: Bool, isMasterMuted: Bool) -> String? {
        switch (isPrimaryMuted, isMasterMuted) {
        case (true, true):
            return "⚠️ Primary & Master Mix Audio is Muted (⌘⌥M / ⌘⇧M)"
        case (false, true):
            return "⚠️ Master Mix Audio is Muted (⌘⌥M)"
        case (true, false):
            return "⚠️ Primary Mic Muted (⌘⇧M)"
        case (false, false):
            return nil
        }
    }

    public var audioMuteWarningMessage: String? {
        Self.audioMuteWarningText(isPrimaryMuted: isPrimaryMicMuted, isMasterMuted: isMasterMixMuted)
    }

    public var liveAudioMuteWarningMessage: String? {
        Self.audioMuteWarningText(isPrimaryMuted: isLivePrimaryMicMuted, isMasterMuted: isMasterMixMuted)
    }

    public func toggleMuteMasterMix() {
        setMasterMix(gain: masterMixGain, isMuted: !isMasterMixMuted)
    }

    public func isPrimaryMicrophone(deviceID: String) -> Bool {
        editableScene.effectivePrimaryMicrophoneID == deviceID
    }

    public func setPrimaryMicrophone(deviceID: String) {
        let updated = presentation.updateEditableScene(ignoreLock: true) { scene in
            guard scene.audioMix.contains(where: { $0.id == deviceID }) else { return }
            scene.primaryMicrophoneDeviceID = deviceID
        }
        guard updated else { return }
        commitEditableSceneIntoProfileIfLive()
    }

    public func toggleMutePrimaryMic() {
        let updated = presentation.updateEditableScene(ignoreLock: true) { scene in
            if let primaryID = scene.effectivePrimaryMicrophoneID,
               let idx = scene.audioMix.firstIndex(where: { $0.id == primaryID }) {
                scene.audioMix[idx].isMuted.toggle()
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
        soundEffectsEngine.setDirectSpeakerOutputEnabled(!enabled)
        do {
            try audioMixer.setHeadphoneMonitoring(enabled: enabled, assumeHeadphonesConnected: true)
        } catch {
            statusBannerMessage = "Monitor error: \(error.localizedDescription)"
        }
    }

    public func effectiveCameraEffect(for deviceID: String, in scene: Scene? = nil) -> CameraEffectConfig {
        let targetScene = scene ?? editableScene
        if let sceneEffect = targetScene.cameraEffects[deviceID] {
            return sceneEffect
        }
        return activeProfile.cameraEffects[deviceID] ?? CameraEffectConfig()
    }

    public func mergedCameraEffects(for scene: Scene) -> [String: CameraEffectConfig] {
        var merged = activeProfile.cameraEffects
        for (deviceID, effect) in scene.cameraEffects {
            merged[deviceID] = effect
        }
        return merged
    }

    public func updateCameraEffect(
        _ effect: CameraEffectConfig,
        for deviceID: String,
        recordUndo: Bool = false
    ) {
        guard !deviceID.isEmpty else { return }
        if recordUndo {
            recordUndoSnapshot()
        }
        _ = presentation.updateEditableScene(ignoreLock: true) { scene in
            scene.cameraEffects[deviceID] = effect
        }
        commitEditableSceneIntoProfileIfLive()
        syncRenderPlan()
    }

    public func applyCameraEffectToAllScenes(_ effect: CameraEffectConfig, for deviceID: String) {
        guard !deviceID.isEmpty else { return }
        recordUndoSnapshot()
        var profile = activeProfile
        profile.cameraEffects[deviceID] = effect
        for idx in profile.scenes.indices {
            profile.scenes[idx].cameraEffects[deviceID] = effect
        }
        presentation.updateAllPresentationScenes { scene in
            scene.cameraEffects[deviceID] = effect
        }
        activeProfile = profile
        statusBannerMessage = "Applied camera effects to all scenes."
    }

    public func isEchoCancellationEnabled(for deviceID: String) -> Bool {
        activeProfile.isEchoCancellationEnabled(for: deviceID)
    }

    public func setMicrophoneEchoCancellation(deviceID: String, enabled: Bool) {
        guard activeProfile.isEchoCancellationEnabled(for: deviceID) != enabled else { return }
        recordUndoSnapshot()
        var profile = activeProfile
        if enabled {
            profile.microphoneEchoCancellation[deviceID] = true
        } else {
            profile.microphoneEchoCancellation.removeValue(forKey: deviceID)
        }
        activeProfile = profile
        Task { await syncHardwareForActiveScene() }
    }

    public func enableEchoCancellationForActiveMicrophones() {
        let micIDs = editableScene.audioMix.map(\.id)
        let missing = micIDs.filter { !activeProfile.isEchoCancellationEnabled(for: $0) }
        guard !missing.isEmpty else { return }
        recordUndoSnapshot()
        var profile = activeProfile
        for id in missing {
            profile.microphoneEchoCancellation[id] = true
        }
        activeProfile = profile
        Task { await syncHardwareForActiveScene() }
    }

    // MARK: - Preferences Navigation & Subscription Gating

    public func openPreferences(tab: PreferencesTab? = nil) {
        if let tab {
            selectedPreferencesTab = tab
        }
        pendingOpenPreferencesRequest += 1
        openWindowHandler?(CamSlammWindowID.preferences)
        if startHardwareEnabled {
            Task { @MainActor in
                NSApp.activate()
                if let prefsWindow = NSApp.windows.first(where: {
                    $0.title == "Preferences" || ($0.identifier?.rawValue.contains(CamSlammWindowID.preferences) == true)
                }) {
                    prefsWindow.makeKeyAndOrderFront(nil)
                }
            }
        }
    }

    /// Verifies that either the 7-day free trial or a StoreKit 2 subscription is active.
    /// When expired, presents `"Subscription is required for continued use of CamSlamm."` and opens Preferences → Subscription.
    @discardableResult
    public func requireProAccess() -> Bool {
        subscriptionManager.touchEvaluationDate()
        if subscriptionManager.canRecordAndUpload {
            return true
        }
        selectedPreferencesTab = .subscription
        showSubscriptionRequiredAlert = true
        if startHardwareEnabled {
            Task { @MainActor [weak self] in
                guard let self else { return }
                let alert = NSAlert()
                alert.alertStyle = .informational
                alert.messageText = "Subscription Required"
                alert.informativeText = Self.subscriptionRequiredMessage
                alert.addButton(withTitle: "OK")
                _ = alert.runModal()
                self.acknowledgeSubscriptionRequiredAlert()
            }
        }
        return false
    }

    public func acknowledgeSubscriptionRequiredAlert() {
        showSubscriptionRequiredAlert = false
        openPreferences(tab: .subscription)
    }

    // MARK: - Recording & Still Photo Export

    public func toggleRecording() {
        if recordingSnapshot.state == .idle {
            startRecording()
        } else {
            Task { await stopRecording() }
        }
    }

    public func endRecording() {
        guard recordingSnapshot.state != .idle else { return }
        Task { await stopRecording() }
    }

    public func startRecording() {
        guard requireProAccess() else {
            return
        }

        if activeProfile.outputFolderBookmark == nil {
            guard chooseOutputFolder() else { return }
        }

        do {
            var recordingProfile = activeProfile
            recordingProfile.resolution = effectiveOutputResolution
            let url = try recordingEngine.startRecording(profile: recordingProfile)
            compositorEngine.setRecordingActive(true)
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

            if activeProfile.autoTranscribeAfterRecording && subscriptionManager.canRecordAndUpload {
                let profileSnapshot = activeProfile
                let itemID = result.queueItem.id
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    _ = try? await self.runTranscribeAndOptionalAutoThumbnail(
                        itemID: itemID,
                        profile: profileSnapshot
                    )
                }
            }
        } catch {
            statusBannerMessage = "Failed to stop recording: \(error.localizedDescription)"
        }
    }

    // MARK: - Live Streaming (RTMP / RTMPS + Co-Recording)

    public func loadStreamKey(forProfileID profileID: UUID? = nil) -> String {
        let targetID = profileID ?? activeProfileID
        if startHardwareEnabled {
            return (try? KeychainStore.loadStreamKey(forProfileID: targetID)) ?? ""
        }
        return inMemoryStreamKeys[targetID] ?? ""
    }

    public func saveStreamKey(_ key: String, forProfileID profileID: UUID? = nil) {
        let targetID = profileID ?? activeProfileID
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            removeStreamKey(forProfileID: targetID)
            return
        }
        if startHardwareEnabled {
            try? KeychainStore.saveStreamKey(trimmed, forProfileID: targetID)
        } else {
            inMemoryStreamKeys[targetID] = trimmed
        }
    }

    public func removeStreamKey(forProfileID profileID: UUID? = nil) {
        let targetID = profileID ?? activeProfileID
        if startHardwareEnabled {
            try? KeychainStore.deleteStreamKey(forProfileID: targetID)
        } else {
            inMemoryStreamKeys.removeValue(forKey: targetID)
        }
    }

    public func updateStreamConfig(_ config: StreamConfig) {
        var profile = activeProfile
        profile.streamConfig = config
        activeProfile = profile
    }

    @discardableResult
    public func startLiveStream(config: StreamConfig, streamKey: String) throws -> Bool {
        guard requireProAccess() else {
            return false
        }
        let trimmedKey = streamKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw LiveStreamError.emptyStreamKey
        }
        _ = try RTMPEndpoint.parse(config.serverURL)

        updateStreamConfig(config)
        saveStreamKey(trimmedKey)

        let shouldCoRecord = config.recordLocalCopy && recordingSnapshot.state == .idle
        try liveStreamingEngine.startStream(
            serverURL: config.serverURL,
            streamKey: trimmedKey,
            outputResolution: effectiveOutputResolution,
            config: config,
            isCoRecordingLocal: config.recordLocalCopy
        )
        compositorEngine.setRecordingActive(true)

        if shouldCoRecord {
            startRecording()
            didStartCoRecordingForStream = (recordingEngine.status.state != .idle)
        } else {
            didStartCoRecordingForStream = false
        }

        statusBannerMessage = "Connecting to \(config.platformPreset.rawValue)..."
        return true
    }

    public func requestEndLiveStream() {
        guard streamSnapshot.state.isActive else { return }
        showEndStreamConfirmation = true
    }

    public func confirmEndLiveStream() {
        showEndStreamConfirmation = false
        liveViewerPollingTask?.cancel()
        liveViewerPollingTask = nil
        liveConcurrentViewers = nil
        stopLiveChatPolling()

        let sessionToComplete = activeYouTubeLiveSession
        let profileIDForComplete = activeProfileID
        activeYouTubeLiveSession = nil

        liveStreamingEngine.stopStream()
        let isStillRecording = recordingEngine.status.state == .recording
        compositorEngine.setRecordingActive(isStillRecording)
        if didStartCoRecordingForStream {
            didStartCoRecordingForStream = false
            if recordingEngine.status.state != .idle {
                Task { await stopRecording() }
            }
        }
        statusBannerMessage = "Live stream ended"

        if let sessionToComplete {
            let oauth = oauthManager
            let ytLive = youtubeLiveService
            Task {
                if let token = try? await oauth.validAccessToken(forProfileID: profileIDForComplete) {
                    try? await ytLive.transitionBroadcast(
                        accessToken: token,
                        broadcastID: sessionToComplete.broadcastID,
                        status: "complete"
                    )
                }
            }
        }
    }

    /// One-Click YouTube Live: creates & binds a YouTube Live broadcast/stream using the active Profile's OAuth token,
    /// starts the RTMPS encoder + optional local co-recording, and begins polling live concurrent viewers.
    @discardableResult
    public func startYouTubeOneClickLiveStream(config: StreamConfig) async throws -> Bool {
        guard requireProAccess() else {
            return false
        }
        guard activeProfile.youtubeChannel != nil else {
            throw YouTubeLiveError.notConnectedToYouTube
        }
        let trimmedTitle = config.youtubeLiveTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty else {
            throw YouTubeLiveError.emptyBroadcastTitle
        }

        let profileID = activeProfileID
        let encodingProfile = config.qualityPreset.resolvedProfile(
            for: effectiveOutputResolution,
            customVideoBitrateKbps: config.customVideoBitrateKbps,
            audioBitrateKbps: config.audioBitrateKbps
        )

        let session: YouTubeLiveBroadcastSession
        do {
            let token = try await oauthManager.validAccessToken(forProfileID: profileID)
            session = try await youtubeLiveService.createAndBindBroadcast(
                accessToken: token,
                title: trimmedTitle,
                description: config.youtubeLiveDescription,
                privacy: config.youtubeLivePrivacy,
                encodingProfile: encodingProfile
            )
        } catch YouTubeLiveError.unauthorized {
            let refreshedToken = try await oauthManager.validAccessToken(forProfileID: profileID, forceRefresh: true)
            session = try await youtubeLiveService.createAndBindBroadcast(
                accessToken: refreshedToken,
                title: trimmedTitle,
                description: config.youtubeLiveDescription,
                privacy: config.youtubeLivePrivacy,
                encodingProfile: encodingProfile
            )
        }

        var updatedConfig = config
        updatedConfig.destinationMode = .youtubeOneClick
        updateStreamConfig(updatedConfig)

        let shouldCoRecord = updatedConfig.recordLocalCopy && recordingSnapshot.state == .idle
        try liveStreamingEngine.startStream(
            serverURL: session.rtmpsURL,
            streamKey: session.streamKey,
            outputResolution: effectiveOutputResolution,
            config: updatedConfig,
            isCoRecordingLocal: updatedConfig.recordLocalCopy
        )
        compositorEngine.setRecordingActive(true)
        activeYouTubeLiveSession = session
        liveConcurrentViewers = 0

        if shouldCoRecord {
            startRecording()
            didStartCoRecordingForStream = (recordingEngine.status.state != .idle)
        } else {
            didStartCoRecordingForStream = false
        }

        startLiveViewerPolling(broadcastID: session.broadcastID, profileID: profileID)
        if let chatID = session.liveChatID, !chatID.isEmpty {
            startLiveChatPolling(liveChatID: chatID, profileID: profileID)
        }
        statusBannerMessage = "Going live on YouTube: \(session.title)"
        return true
    }

    private func startLiveViewerPolling(broadcastID: String, profileID: UUID) {
        liveViewerPollingTask?.cancel()
        let oauth = oauthManager
        let ytLive = youtubeLiveService
        liveViewerPollingTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                guard !Task.isCancelled, let self, self.streamSnapshot.state.isActive else { break }
                if let token = try? await oauth.validAccessToken(forProfileID: profileID),
                   let stats = try? await ytLive.fetchLiveBroadcastStats(accessToken: token, broadcastID: broadcastID) {
                    if let viewers = stats.concurrentViewers {
                        self.liveConcurrentViewers = viewers
                    }
                    if self.activeLiveChatID == nil,
                       let discoveredChatID = stats.activeLiveChatID,
                       !discoveredChatID.isEmpty {
                        self.startLiveChatPolling(liveChatID: discoveredChatID, profileID: profileID)
                    }
                }
            }
        }
    }

    // MARK: - Live Comments & YouTube Chat Overlay

    public func startLiveChatPolling(liveChatID: String, profileID: UUID? = nil) {
        let trimmedChatID = liveChatID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedChatID.isEmpty else { return }

        liveChatPollingTask?.cancel()
        activeLiveChatID = trimmedChatID
        isPollingLiveChat = true
        liveChatNextPageToken = nil
        liveChatStatusMessage = "Connected to YouTube Live Chat"

        let targetProfileID = profileID ?? activeProfileID
        let oauth = oauthManager
        let ytLive = youtubeLiveService

        liveChatPollingTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                var nextDelayMs = 4_000
                do {
                    let token = try await oauth.validAccessToken(forProfileID: targetProfileID)
                    let poll: LiveChatPollResponse
                    do {
                        poll = try await ytLive.fetchLiveChatMessages(
                            accessToken: token,
                            liveChatID: trimmedChatID,
                            pageToken: self.liveChatNextPageToken
                        )
                    } catch YouTubeLiveError.unauthorized {
                        let refreshed = try await oauth.validAccessToken(forProfileID: targetProfileID, forceRefresh: true)
                        poll = try await ytLive.fetchLiveChatMessages(
                            accessToken: refreshed,
                            liveChatID: trimmedChatID,
                            pageToken: self.liveChatNextPageToken
                        )
                    }
                    guard !Task.isCancelled else { break }
                    self.liveChatNextPageToken = poll.nextPageToken ?? self.liveChatNextPageToken
                    nextDelayMs = poll.pollingIntervalMillis
                    self.appendLiveChatMessages(poll.messages)
                    self.liveChatStatusMessage = "Live Chat connected (\(self.liveChatMessages.count) messages)"
                } catch {
                    guard !Task.isCancelled else { break }
                    self.liveChatStatusMessage = error.localizedDescription
                    nextDelayMs = 8_000
                }
                try? await Task.sleep(for: .milliseconds(nextDelayMs))
            }
        }
    }

    public func connectLiveChat(videoURLOrID: String) async throws {
        guard activeProfile.youtubeChannel != nil else {
            throw YouTubeLiveError.notConnectedToYouTube
        }
        guard let videoID = YouTubeLiveService.extractVideoID(from: videoURLOrID) else {
            throw YouTubeLiveError.invalidResponse("Could not find a YouTube Video ID in \"\(videoURLOrID)\".")
        }
        let profileID = activeProfileID
        let stats: YouTubeLiveBroadcastStats
        do {
            let token = try await oauthManager.validAccessToken(forProfileID: profileID)
            stats = try await youtubeLiveService.fetchLiveBroadcastStats(accessToken: token, broadcastID: videoID)
        } catch YouTubeLiveError.unauthorized {
            let refreshed = try await oauthManager.validAccessToken(forProfileID: profileID, forceRefresh: true)
            stats = try await youtubeLiveService.fetchLiveBroadcastStats(accessToken: refreshed, broadcastID: videoID)
        }
        guard let chatID = stats.activeLiveChatID, !chatID.isEmpty else {
            throw YouTubeLiveError.invalidResponse("That YouTube video does not have an active Live Chat right now.")
        }
        startLiveChatPolling(liveChatID: chatID, profileID: profileID)
    }

    public func stopLiveChatPolling() {
        liveChatPollingTask?.cancel()
        liveChatPollingTask = nil
        isPollingLiveChat = false
        activeLiveChatID = nil
        liveChatNextPageToken = nil
    }

    public func appendLiveChatMessages(_ incoming: [LiveChatMessage]) {
        guard !incoming.isEmpty else { return }
        var added = false
        for msg in incoming {
            if seenLiveChatMessageIDs.insert(msg.id).inserted {
                liveChatMessages.append(msg)
                added = true
            }
        }
        if liveChatMessages.count > 250 {
            liveChatMessages.removeFirst(liveChatMessages.count - 250)
        }
        if added {
            compositorEngine.updateLiveChatOverlay(messages: liveChatMessages, highlightedMessage: highlightedChatMessage)
        }
    }

    public func toggleHighlightChatMessage(_ message: LiveChatMessage) {
        if highlightedChatMessage?.id == message.id {
            highlightedChatMessage = nil
        } else {
            highlightedChatMessage = message
        }
        compositorEngine.updateLiveChatOverlay(messages: liveChatMessages, highlightedMessage: highlightedChatMessage)
    }

    public func clearHighlightedChatMessage() {
        guard highlightedChatMessage != nil else { return }
        highlightedChatMessage = nil
        compositorEngine.updateLiveChatOverlay(messages: liveChatMessages, highlightedMessage: nil)
    }

    public func clearLiveChatMessages() {
        liveChatMessages.removeAll()
        seenLiveChatMessageIDs.removeAll()
        highlightedChatMessage = nil
        compositorEngine.updateLiveChatOverlay(messages: [], highlightedMessage: nil)
    }

    /// Injects a realistic sample comment or Super Chat so creators can preview and position their chat overlay before going live.
    @discardableResult
    public func injectSampleLiveChatMessage(isSuperChat: Bool = false) -> LiveChatMessage {
        sampleChatCounter += 1
        let sampleAuthors = ["Alex Rivera", "Maya Chen", "Jordan Taylor", "Samira Patel", "Chris Morgan"]
        let sampleTexts = [
            "Audio and video look crystal clear today!",
            "Can you show how you set up your green screen lighting?",
            "Love the new scene transitions in CamSlamm!",
            "Hello from Seattle! Excited for today's live Q&A.",
            "That picture-in-picture layout looks super clean."
        ]
        let author = sampleAuthors[(sampleChatCounter - 1) % sampleAuthors.count]
        let text = isSuperChat
            ? "Thanks for the awesome live walkthrough — keep up the great work!"
            : sampleTexts[(sampleChatCounter - 1) % sampleTexts.count]
        let msg = LiveChatMessage(
            id: "sample-\(sampleChatCounter)-\(UUID().uuidString.prefix(6))",
            authorName: author,
            messageText: text,
            publishedAt: Date(),
            isOwner: false,
            isModerator: !isSuperChat && sampleChatCounter % 3 == 0,
            isSponsor: sampleChatCounter % 2 == 0,
            isSuperChat: isSuperChat,
            superChatAmountDisplay: isSuperChat ? "$10.00" : nil,
            superChatAccentHex: isSuperChat ? "#FFB300" : nil
        )
        appendLiveChatMessages([msg])
        return msg
    }

    // MARK: - Pre-Stream Connection Speed Test

    public func openStreamConnectionTest() {
        autoStartSpeedTestInSetupSheet = true
        showStreamSetupSheet = true
    }

    public func startStreamConnectionTest() {
        streamSpeedTestTask?.cancel()
        isTestingStreamConnection = true
        streamSpeedTestError = nil
        streamSpeedTestProgress = StreamSpeedTestProgress(fractionCompleted: 0.02, statusText: "Starting connection test…")
        let tester = streamConnectionTester

        streamSpeedTestTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let result = try await tester.runSpeedTest { [weak self] progress in
                    Task { @MainActor [weak self] in
                        self?.streamSpeedTestProgress = progress
                    }
                }
                guard !Task.isCancelled else { return }
                self.streamSpeedTestResult = result
                self.isTestingStreamConnection = false
                self.streamSpeedTestProgress = nil
            } catch {
                guard !Task.isCancelled else { return }
                self.isTestingStreamConnection = false
                self.streamSpeedTestProgress = nil
                if case StreamConnectionTester.SpeedTestError.cancelled = error {
                    return
                }
                self.streamSpeedTestError = error.localizedDescription
            }
        }
    }

    public func cancelStreamConnectionTest() {
        streamSpeedTestTask?.cancel()
        streamSpeedTestTask = nil
        isTestingStreamConnection = false
        streamSpeedTestProgress = nil
    }

    public func applyRecommendedSpeedTestSettings() {
        guard let result = streamSpeedTestResult else { return }
        var cfg = activeProfile.streamConfig
        cfg.qualityPreset = result.recommendedQualityPreset
        cfg.customVideoBitrateKbps = result.recommendedVideoBitrateKbps
        updateStreamConfig(cfg)
        statusBannerMessage = "Applied recommended stream preset: \(result.recommendedResolutionLabel) (\(result.recommendedVideoBitrateKbps) kbps)"
    }

    // MARK: - AI Key Detection, Default Category & Queue Automation

    public func refreshConfiguredAIProviders() {
        configuredAIProviders = apiKeyStorage.configuredProviders()
    }

    public func effectiveAIProvider(for profile: Profile? = nil) -> AIImageProvider? {
        let target = profile ?? activeProfile
        let preferred = target.preferredAIProvider ?? target.youtubeChannel?.thumbnailTemplate?.provider
        return AIProviderResolver.resolveActiveProvider(
            configuredProviders: configuredAIProviders,
            preferred: preferred
        )
    }

    public func setPreferredAIProvider(_ provider: AIImageProvider, forProfileID profileID: UUID? = nil) {
        let targetID = profileID ?? activeProfileID
        guard var target = profiles.first(where: { $0.id == targetID }) else { return }
        target.preferredAIProvider = provider
        if var channel = target.youtubeChannel, var template = channel.thumbnailTemplate {
            template.provider = provider
            channel.thumbnailTemplate = template
            target.youtubeChannel = channel
        }
        updateProfile(target)
    }

    public func setDefaultCategoryID(_ categoryID: String?, forProfileID profileID: UUID? = nil) {
        let targetID = profileID ?? activeProfileID
        guard var target = profiles.first(where: { $0.id == targetID }) else { return }
        target.defaultCategoryID = categoryID
        if let categoryID, !categoryID.isEmpty, var channel = target.youtubeChannel {
            channel.defaultCategoryID = categoryID
            target.youtubeChannel = channel
        }
        updateProfile(target)
    }

    public func setDefaultPrivacyStatus(_ privacy: YouTubePrivacyStatus?, forProfileID profileID: UUID? = nil) {
        let targetID = profileID ?? activeProfileID
        guard var target = profiles.first(where: { $0.id == targetID }) else { return }
        target.defaultPrivacyStatus = privacy
        if let privacy, var channel = target.youtubeChannel {
            channel.defaultPrivacyStatus = privacy
            target.youtubeChannel = channel
        }
        updateProfile(target)
    }

    /// Runs transcription + BYOK metadata drafting using the resolved AI provider, and if
    /// `profile.autoGenerateThumbnailAfterTranscription` is enabled, automatically generates the AI thumbnail next.
    @discardableResult
    public func runTranscribeAndOptionalAutoThumbnail(
        itemID: UUID,
        profile: Profile,
        transcriptionService: any TranscriptionService = AppleSpeechTranscriptionService()
    ) async throws -> UploadQueueItem {
        refreshConfiguredAIProviders()
        let activeProvider = effectiveAIProvider(for: profile)
        let drafter = BYOKMetadataDrafter(apiKeyStorage: apiKeyStorage)

        var updated = try await uploadQueueManager.transcribeAndDraftMetadata(
            itemID: itemID,
            profile: profile,
            providerOverride: activeProvider,
            transcriptionService: transcriptionService,
            metadataDrafter: drafter,
            customMetadataPromptTemplate: globalMetadataDraftPrompt
        )

        // Re-fetch latest profile flag in case user toggled the checkbox while transcription was running
        let latestProfile = profiles.first(where: { $0.id == profile.id }) ?? profile
        if latestProfile.autoGenerateThumbnailAfterTranscription {
            let latestProvider = effectiveAIProvider(for: latestProfile) ?? activeProvider
            let generator = AIThumbnailGenerator(apiKeyStorage: apiKeyStorage)
            updated = try await uploadQueueManager.generateThumbnail(
                itemID: itemID,
                profile: latestProfile,
                variationCount: 1,
                providerOverride: latestProvider,
                thumbnailGenerator: generator,
                useAutoTranscriptPrompt: true
            )
        }
        return updated
    }

    private static let globalMetadataDraftPromptKey = "com.camslamm.globalMetadataDraftPrompt.v1"

    /// Globally persisted custom prompt template used by `BYOKMetadataDrafter` across all profiles (`nil` = app default).
    public var globalMetadataDraftPrompt: String? {
        let raw = defaults.string(forKey: Self.globalMetadataDraftPromptKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (raw?.isEmpty == false) ? raw : nil
    }

    public var effectiveMetadataDraftPrompt: String {
        globalMetadataDraftPrompt ?? BYOKMetadataDrafter.defaultMetadataPromptTemplate
    }

    public func setGlobalMetadataDraftPrompt(_ prompt: String?) {
        let trimmed = prompt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty || trimmed == BYOKMetadataDrafter.defaultMetadataPromptTemplate.trimmingCharacters(in: .whitespacesAndNewlines) {
            defaults.removeObject(forKey: Self.globalMetadataDraftPromptKey)
        } else {
            defaults.set(trimmed, forKey: Self.globalMetadataDraftPromptKey)
        }
    }

    private static let globalAutoThumbnailPromptsKey = "com.camslamm.globalAutoThumbnailPrompts.v1"

    public func globalAutoThumbnailPrompt(for provider: AIImageProvider) -> String? {
        let dict = defaults.dictionary(forKey: Self.globalAutoThumbnailPromptsKey) as? [String: String]
        let raw = dict?[provider.rawValue]?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (raw?.isEmpty == false) ? raw : nil
    }

    public func setGlobalAutoThumbnailPrompt(_ prompt: String, for provider: AIImageProvider) {
        var dict = (defaults.dictionary(forKey: Self.globalAutoThumbnailPromptsKey) as? [String: String]) ?? [:]
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            dict.removeValue(forKey: provider.rawValue)
        } else {
            dict[provider.rawValue] = trimmed
        }
        defaults.set(dict, forKey: Self.globalAutoThumbnailPromptsKey)
    }

    public func setProfileAutoThumbnailPrompt(_ prompt: String, for provider: AIImageProvider, profileID: UUID? = nil) {
        let targetID = profileID ?? activeProfile.id
        guard var profile = profiles.first(where: { $0.id == targetID }) else { return }
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            profile.autoThumbnailPrompts.removeValue(forKey: provider.rawValue)
        } else {
            profile.autoThumbnailPrompts[provider.rawValue] = trimmed
        }
        updateProfile(profile)
    }

    // MARK: - Global Transition Curve Presets & .camslammcurve File Exchange

    private static let globalTransitionCurvePresetsKey = "com.camslamm.globalTransitionCurvePresets.v1"

    private static func loadGlobalTransitionCurvePresets(from defaults: UserDefaults) -> [TransitionCurvePreset] {
        guard let data = defaults.data(forKey: globalTransitionCurvePresetsKey),
              let decoded = try? JSONDecoder().decode([TransitionCurvePreset].self, from: data) else {
            return []
        }
        return decoded
    }

    private func persistGlobalTransitionCurvePresets() {
        if let data = try? JSONEncoder().encode(transitionCurvePresets) {
            defaults.set(data, forKey: Self.globalTransitionCurvePresetsKey)
        }
    }

    private func isTransitionCurveNameTaken(_ candidate: String, excludingID: UUID? = nil) -> Bool {
        let lowered = candidate.lowercased()
        if TransitionEasing.allCases.contains(where: { $0.displayName.lowercased() == lowered }) {
            return true
        }
        return transitionCurvePresets.contains { preset in
            preset.id != excludingID && preset.name.lowercased() == lowered
        }
    }

    @discardableResult
    public func saveTransitionCurvePreset(name: String, curve: CubicBezierCurve) throws -> TransitionCurvePreset {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw TransitionCurvePresetError.emptyName
        }
        guard !isTransitionCurveNameTaken(trimmed) else {
            throw TransitionCurvePresetError.duplicateName(trimmed)
        }
        let preset = TransitionCurvePreset(name: trimmed, curve: curve)
        transitionCurvePresets.append(preset)
        persistGlobalTransitionCurvePresets()
        return preset
    }

    @discardableResult
    public func renameTransitionCurvePreset(id: UUID, newName: String) throws -> TransitionCurvePreset {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw TransitionCurvePresetError.emptyName
        }
        guard let idx = transitionCurvePresets.firstIndex(where: { $0.id == id }) else {
            throw TransitionCurvePresetError.presetNotFound
        }
        guard !isTransitionCurveNameTaken(trimmed, excludingID: id) else {
            throw TransitionCurvePresetError.duplicateName(trimmed)
        }
        transitionCurvePresets[idx].name = trimmed
        persistGlobalTransitionCurvePresets()
        return transitionCurvePresets[idx]
    }

    public func deleteTransitionCurvePreset(id: UUID) {
        transitionCurvePresets.removeAll { $0.id == id }
        persistGlobalTransitionCurvePresets()
    }

    public func matchingTransitionCurvePreset(for easing: TransitionEasing) -> TransitionCurvePreset? {
        guard case .custom(let curve) = easing else { return nil }
        return transitionCurvePresets.first(where: { $0.curve.approximatelyEquals(curve) })
    }

    public func exportTransitionCurveFile(name: String, curve: CubicBezierCurve, to url: URL) throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let payload = TransitionCurvePresetFile(
            name: trimmed.isEmpty ? "Custom Curve" : trimmed,
            curve: curve
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(payload)
        try data.write(to: url, options: .atomic)
    }

    public func importTransitionCurveFile(from url: URL) throws -> TransitionCurvePresetFile {
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        if let file = try? decoder.decode(TransitionCurvePresetFile.self, from: data) {
            return file
        }
        let stem = url.deletingPathExtension().lastPathComponent
        let fallbackName = stem.isEmpty ? "Imported Curve" : stem
        if let directCurve = try? decoder.decode(CubicBezierCurve.self, from: data) {
            return TransitionCurvePresetFile(name: fallbackName, curve: directCurve)
        }
        if let rawText = String(data: data, encoding: .utf8),
           let parsedCurve = CubicBezierCurve.parseCSSString(rawText) {
            return TransitionCurvePresetFile(name: fallbackName, curve: parsedCurve)
        }
        throw TransitionCurvePresetError.invalidCurveFile
    }

    /// Resolves the effective Auto-Generate AI Thumbnail prompt script for `provider`:
    /// 1. Video override -> 2. Profile default -> 3. Global default -> 4. Built-in App Default.
    public func effectiveAutoThumbnailPrompt(
        for provider: AIImageProvider,
        profile: Profile,
        item: UploadQueueItem? = nil
    ) -> String {
        if let videoPrompt = item?.customAutoThumbnailPrompts?[provider.rawValue]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !videoPrompt.isEmpty {
            return videoPrompt
        }
        if let profilePrompt = profile.autoThumbnailPrompts[provider.rawValue]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !profilePrompt.isEmpty {
            return profilePrompt
        }
        if let globalPrompt = globalAutoThumbnailPrompt(for: provider), !globalPrompt.isEmpty {
            return globalPrompt
        }
        return AIThumbnailGenerator.defaultAutoThumbnailPromptScript
    }

    @discardableResult
    public func runGenerateAIThumbnail(
        itemID: UUID,
        profile: Profile,
        variationCount: Int = 1,
        promptDescriptionOverride: String? = nil,
        promptImagesOverride: [ThumbnailPromptImageRef]? = nil,
        useAutoTranscriptPrompt: Bool = false
    ) async throws -> UploadQueueItem {
        refreshConfiguredAIProviders()
        let activeProvider = effectiveAIProvider(for: profile)
        let generator = AIThumbnailGenerator(apiKeyStorage: apiKeyStorage)
        let resolvedProvider = generator.resolveProvider(preferred: activeProvider ?? profile.preferredAIProvider)
        let item = uploadQueueManager.items.first(where: { $0.id == itemID })
        let customScript: String? = useAutoTranscriptPrompt
            ? effectiveAutoThumbnailPrompt(for: resolvedProvider, profile: profile, item: item)
            : nil
        return try await uploadQueueManager.generateThumbnail(
            itemID: itemID,
            profile: profile,
            variationCount: variationCount,
            providerOverride: activeProvider,
            thumbnailGenerator: generator,
            promptDescriptionOverride: promptDescriptionOverride,
            promptImagesOverride: promptImagesOverride,
            useAutoTranscriptPrompt: useAutoTranscriptPrompt,
            customAutoPromptScript: customScript
        )
    }

    // MARK: - AI Thumbnail Prompt Images (<= 1280x720) & Presets

    public static func makeValidatedPromptImageRef(from url: URL) throws -> ThumbnailPromptImageRef {
        let started = url.startAccessingSecurityScopedResource()
        defer {
            if started { url.stopAccessingSecurityScopedResource() }
        }
        guard let rawData = try? Data(contentsOf: url), !rawData.isEmpty else {
            throw ThumbnailPresetError.invalidImageFile(url.lastPathComponent)
        }
        _ = try ThumbnailImageProcessor.validatePromptImageDimensions(
            data: rawData,
            filename: url.lastPathComponent
        )
        let bookmark = try? BookmarkHelper.createBookmark(for: url)
        return ThumbnailPromptImageRef(filePath: url.path, bookmark: bookmark)
    }

    public func loadThumbnailPresets() async {
        let legacyPresets = (try? await store.loadThumbnailPresets()) ?? []
        guard !legacyPresets.isEmpty else { return }
        var didMigrate = false
        for idx in profiles.indices where profiles[idx].thumbnailPromptPresets.isEmpty {
            var updated = profiles[idx]
            updated.thumbnailPromptPresets = legacyPresets
            updateProfile(updated)
            didMigrate = true
        }
        if didMigrate {
            // Legacy presets are now stored per-profile.
            try? await store.saveThumbnailPresets([])
        }
    }

    @discardableResult
    public func saveThumbnailPreset(
        name: String,
        promptDescription: String,
        images: [ThumbnailPromptImageRef],
        forProfileID profileID: UUID? = nil
    ) throws -> ThumbnailPromptPreset {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw ThumbnailPresetError.emptyName
        }
        let targetID = profileID ?? activeProfileID
        guard var target = profiles.first(where: { $0.id == targetID }) else {
            throw ThumbnailPresetError.emptyName
        }
        if target.thumbnailPromptPresets.contains(where: { $0.name.caseInsensitiveCompare(trimmedName) == .orderedSame }) {
            throw ThumbnailPresetError.duplicateName(trimmedName)
        }
        if images.count > ThumbnailPromptImageRef.maxAllowedCount {
            throw ThumbnailPresetError.tooManyImages(ThumbnailPromptImageRef.maxAllowedCount)
        }
        for img in images {
            if let data = img.loadImageData() {
                _ = try ThumbnailImageProcessor.validatePromptImageDimensions(
                    data: data,
                    filename: img.oldFilename
                )
            }
        }

        let created = ThumbnailPromptPreset(
            name: trimmedName,
            promptDescription: promptDescription,
            images: images
        )
        target.thumbnailPromptPresets.append(created)
        updateProfile(target)
        return created
    }

    @discardableResult
    public func renameThumbnailPreset(
        id: UUID,
        newName: String,
        forProfileID profileID: UUID? = nil
    ) throws -> ThumbnailPromptPreset {
        let trimmedName = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw ThumbnailPresetError.emptyName
        }
        let targetID = profileID ?? activeProfileID
        guard var target = profiles.first(where: { $0.id == targetID }),
              let idx = target.thumbnailPromptPresets.firstIndex(where: { $0.id == id }) else {
            throw ThumbnailPresetError.emptyName
        }
        if target.thumbnailPromptPresets.contains(where: {
            $0.id != id && $0.name.caseInsensitiveCompare(trimmedName) == .orderedSame
        }) {
            throw ThumbnailPresetError.duplicateName(trimmedName)
        }
        target.thumbnailPromptPresets[idx].name = trimmedName
        let updated = target.thumbnailPromptPresets[idx]
        updateProfile(target)
        return updated
    }

    public func deleteThumbnailPreset(id: UUID, forProfileID profileID: UUID? = nil) {
        let targetID = profileID ?? activeProfileID
        guard var target = profiles.first(where: { $0.id == targetID }) else { return }
        target.thumbnailPromptPresets.removeAll { $0.id == id }
        if target.defaultThumbnailPresetID == id {
            target.defaultThumbnailPresetID = nil
        }
        updateProfile(target)
    }

    public func setDefaultThumbnailPresetID(_ presetID: UUID?, forProfileID profileID: UUID? = nil) {
        let targetID = profileID ?? activeProfileID
        guard var target = profiles.first(where: { $0.id == targetID }) else { return }
        target.defaultThumbnailPresetID = presetID
        updateProfile(target)
    }

    // MARK: - Per-Profile Video Title Presets

    @discardableResult
    public func saveVideoTitlePreset(
        name: String,
        titleText: String,
        forProfileID profileID: UUID? = nil
    ) throws -> VideoTitlePreset {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw VideoTitlePresetError.emptyName
        }
        let targetID = profileID ?? activeProfileID
        guard var target = profiles.first(where: { $0.id == targetID }) else {
            throw VideoTitlePresetError.emptyName
        }
        if target.videoTitlePresets.contains(where: { $0.name.caseInsensitiveCompare(trimmedName) == .orderedSame }) {
            throw VideoTitlePresetError.duplicateName(trimmedName)
        }
        let created = VideoTitlePreset(
            name: trimmedName,
            titleText: YouTubeTitleValidator.clamp(titleText)
        )
        target.videoTitlePresets.append(created)
        updateProfile(target)
        return created
    }

    @discardableResult
    public func renameVideoTitlePreset(
        id: UUID,
        newName: String,
        forProfileID profileID: UUID? = nil
    ) throws -> VideoTitlePreset {
        let trimmedName = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw VideoTitlePresetError.emptyName
        }
        let targetID = profileID ?? activeProfileID
        guard var target = profiles.first(where: { $0.id == targetID }),
              let idx = target.videoTitlePresets.firstIndex(where: { $0.id == id }) else {
            throw VideoTitlePresetError.emptyName
        }
        if target.videoTitlePresets.contains(where: {
            $0.id != id && $0.name.caseInsensitiveCompare(trimmedName) == .orderedSame
        }) {
            throw VideoTitlePresetError.duplicateName(trimmedName)
        }
        target.videoTitlePresets[idx].name = trimmedName
        let updated = target.videoTitlePresets[idx]
        updateProfile(target)
        return updated
    }

    public func deleteVideoTitlePreset(id: UUID, forProfileID profileID: UUID? = nil) {
        let targetID = profileID ?? activeProfileID
        guard var target = profiles.first(where: { $0.id == targetID }) else { return }
        target.videoTitlePresets.removeAll { $0.id == id }
        if target.defaultVideoTitlePresetID == id {
            target.defaultVideoTitlePresetID = nil
        }
        updateProfile(target)
    }

    public func setDefaultVideoTitlePresetID(_ presetID: UUID?, forProfileID profileID: UUID? = nil) {
        let targetID = profileID ?? activeProfileID
        guard var target = profiles.first(where: { $0.id == targetID }) else { return }
        target.defaultVideoTitlePresetID = presetID
        updateProfile(target)
    }

    // MARK: - Per-Profile Video Content Description Presets

    @discardableResult
    public func saveVideoDescriptionPreset(
        name: String,
        descriptionText: String,
        forProfileID profileID: UUID? = nil
    ) throws -> VideoDescriptionPreset {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw VideoDescriptionPresetError.emptyName
        }
        let targetID = profileID ?? activeProfileID
        guard var target = profiles.first(where: { $0.id == targetID }) else {
            throw VideoDescriptionPresetError.emptyName
        }
        if target.videoDescriptionPresets.contains(where: { $0.name.caseInsensitiveCompare(trimmedName) == .orderedSame }) {
            throw VideoDescriptionPresetError.duplicateName(trimmedName)
        }
        let created = VideoDescriptionPreset(
            name: trimmedName,
            descriptionText: descriptionText
        )
        target.videoDescriptionPresets.append(created)
        updateProfile(target)
        return created
    }

    @discardableResult
    public func renameVideoDescriptionPreset(
        id: UUID,
        newName: String,
        forProfileID profileID: UUID? = nil
    ) throws -> VideoDescriptionPreset {
        let trimmedName = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw VideoDescriptionPresetError.emptyName
        }
        let targetID = profileID ?? activeProfileID
        guard var target = profiles.first(where: { $0.id == targetID }),
              let idx = target.videoDescriptionPresets.firstIndex(where: { $0.id == id }) else {
            throw VideoDescriptionPresetError.emptyName
        }
        if target.videoDescriptionPresets.contains(where: {
            $0.id != id && $0.name.caseInsensitiveCompare(trimmedName) == .orderedSame
        }) {
            throw VideoDescriptionPresetError.duplicateName(trimmedName)
        }
        target.videoDescriptionPresets[idx].name = trimmedName
        let updated = target.videoDescriptionPresets[idx]
        updateProfile(target)
        return updated
    }

    public func deleteVideoDescriptionPreset(id: UUID, forProfileID profileID: UUID? = nil) {
        let targetID = profileID ?? activeProfileID
        guard var target = profiles.first(where: { $0.id == targetID }) else { return }
        target.videoDescriptionPresets.removeAll { $0.id == id }
        if target.defaultVideoDescriptionPresetID == id {
            target.defaultVideoDescriptionPresetID = nil
        }
        updateProfile(target)
    }

    public func setDefaultVideoDescriptionPresetID(_ presetID: UUID?, forProfileID profileID: UUID? = nil) {
        let targetID = profileID ?? activeProfileID
        guard var target = profiles.first(where: { $0.id == targetID }) else { return }
        target.defaultVideoDescriptionPresetID = presetID
        updateProfile(target)
    }

    // MARK: - Per-Profile Video Tags Presets

    @discardableResult
    public func saveVideoTagsPreset(
        name: String,
        tags: [String],
        forProfileID profileID: UUID? = nil
    ) throws -> VideoTagsPreset {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw VideoTagsPresetError.emptyName
        }
        let targetID = profileID ?? activeProfileID
        guard var target = profiles.first(where: { $0.id == targetID }) else {
            throw VideoTagsPresetError.emptyName
        }
        if target.videoTagsPresets.contains(where: { $0.name.caseInsensitiveCompare(trimmedName) == .orderedSame }) {
            throw VideoTagsPresetError.duplicateName(trimmedName)
        }
        let normalizedTags = tags
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let created = VideoTagsPreset(
            name: trimmedName,
            tags: normalizedTags
        )
        target.videoTagsPresets.append(created)
        updateProfile(target)
        return created
    }

    @discardableResult
    public func renameVideoTagsPreset(
        id: UUID,
        newName: String,
        forProfileID profileID: UUID? = nil
    ) throws -> VideoTagsPreset {
        let trimmedName = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw VideoTagsPresetError.emptyName
        }
        let targetID = profileID ?? activeProfileID
        guard var target = profiles.first(where: { $0.id == targetID }),
              let idx = target.videoTagsPresets.firstIndex(where: { $0.id == id }) else {
            throw VideoTagsPresetError.emptyName
        }
        if target.videoTagsPresets.contains(where: {
            $0.id != id && $0.name.caseInsensitiveCompare(trimmedName) == .orderedSame
        }) {
            throw VideoTagsPresetError.duplicateName(trimmedName)
        }
        target.videoTagsPresets[idx].name = trimmedName
        let updated = target.videoTagsPresets[idx]
        updateProfile(target)
        return updated
    }

    public func deleteVideoTagsPreset(id: UUID, forProfileID profileID: UUID? = nil) {
        let targetID = profileID ?? activeProfileID
        guard var target = profiles.first(where: { $0.id == targetID }) else { return }
        target.videoTagsPresets.removeAll { $0.id == id }
        if target.defaultVideoTagsPresetID == id {
            target.defaultVideoTagsPresetID = nil
        }
        updateProfile(target)
    }

    public func setDefaultVideoTagsPresetID(_ presetID: UUID?, forProfileID profileID: UUID? = nil) {
        let targetID = profileID ?? activeProfileID
        guard var target = profiles.first(where: { $0.id == targetID }) else { return }
        target.defaultVideoTagsPresetID = presetID
        updateProfile(target)
    }

    public static func stillPhotoDefaultFilename(forProfileName profileName: String) -> String {
        let sanitized = StudioDocumentExporter.sanitizedFilename(profileName, fallback: "")
            .replacingOccurrences(of: " ", with: "_")
            .trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        if sanitized.isEmpty {
            return "CamSlamm_Frame.png"
        }
        return "CamSlamm_Frame_\(sanitized).png"
    }

    public func saveStillPhotoFrame() {
        guard requireProAccess() else {
            return
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = Self.stillPhotoDefaultFilename(forProfileName: activeProfile.name)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try compositorEngine.saveStillPhotoFrame(to: url, format: .png)
            statusBannerMessage = "Saved still frame to \(url.lastPathComponent)"
        } catch {
            statusBannerMessage = "Still capture failed: \(error.localizedDescription)"
        }
    }

    @discardableResult
    public func chooseOutputFolder(forProfileID profileID: UUID? = nil) -> Bool {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose Recordings Folder"
        panel.canCreateDirectories = true  // Shows the "New Folder" button
        guard panel.runModal() == .OK, let url = panel.url,
              let bookmark = try? BookmarkHelper.createBookmark(for: url) else {
            return false
        }
        let targetID = profileID ?? activeProfileID
        if var target = profiles.first(where: { $0.id == targetID }) {
            target.outputFolderBookmark = bookmark
            updateProfile(target)
        }
        return true
    }

    /// Full filesystem path for a profile's output folder bookmark (nil if unset/unresolvable).
    public static func outputFolderPath(for bookmark: Data?) -> String? {
        guard let bookmark else { return nil }
        var isStale = false
        guard let url = try? URL(
            resolvingBookmarkData: bookmark,
            options: [.withSecurityScope, .withoutUI],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else { return nil }
        return url.path
    }

    // MARK: - Private Wiring

    private func wireCallbacks() {
        compositorEngine.setCallbacks(
            onLiveFrame: { [weak self] frame in
                guard let self else { return }
                self.recordingEngine.appendVideoFrame(frame)
                self.liveStreamingEngine.appendVideoFrame(frame)
                guard self.isLiveMonitorActive.withLock({ $0 }) else { return }
                let acquired = self.liveMonitorBusy.withLock { busy -> Bool in
                    if busy { return false }
                    busy = true
                    return true
                }
                guard acquired else { return }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.liveMonitorSurfaceController.present(frame)
                    if !self.hasLiveMonitorFrame {
                        self.hasLiveMonitorFrame = true
                    }
                    self.liveMonitorBusy.withLock { $0 = false }
                }
            },
            onPreviewFrame: { [weak self] frame in
                guard let self else { return }
                let acquired = self.previewBusy.withLock { busy -> Bool in
                    if busy { return false }
                    busy = true
                    return true
                }
                guard acquired else { return }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.previewSurfaceController.present(frame)
                    if !self.hasLivePreviewFrame {
                        self.hasLivePreviewFrame = true
                    }
                    self.previewBusy.withLock { $0 = false }
                }
            }
        )

        compositorEngine.liveCompositor.animationTracker.setOnTransitionCompleted { [weak self] event in
            Task { @MainActor [weak self] in
                self?.handleLayerTransitionCompleted(event)
            }
        }

        videoLoader.setOnPlaybackEnded { [weak self] layerID in
            Task { @MainActor [weak self] in
                self?.handleLayerPlaybackEnded(layerID: layerID)
            }
        }

        imageLoader.setOnGIFPlaybackEnded { [weak self] layerID in
            Task { @MainActor [weak self] in
                self?.handleLayerPlaybackEnded(layerID: layerID)
            }
        }

        audioMixer.setCallbacks(
            onMixedAudioBlock: { [weak self] block in
                self?.recordingEngine.appendAudioBlock(block)
                self?.liveStreamingEngine.appendAudioBlock(block)
            },
            onSnapshotUpdated: { [weak self] snapshot in
                Task { @MainActor [weak self] in
                    self?.audioSnapshot = snapshot
                }
            }
        )

        recordingEngine.setOnStatusChanged { [weak self] snapshot in
            let streamActive = self?.liveStreamingEngine.currentSnapshot.state.isActive ?? false
            self?.compositorEngine.setRecordingActive(snapshot.state == .recording || streamActive)
            Task { @MainActor [weak self] in
                self?.recordingSnapshot = snapshot
            }
        }

        liveStreamingEngine.setOnStatusChanged { [weak self] snapshot in
            let recordingActive = self?.recordingEngine.status.state == .recording
            self?.compositorEngine.setRecordingActive(snapshot.state.isActive || recordingActive)
            Task { @MainActor [weak self] in
                guard let self else { return }
                let previousState = self.streamSnapshot.state
                self.streamSnapshot = snapshot
                if case .live = snapshot.state, previousState != .live {
                    self.statusBannerMessage = "Live stream active"
                } else if case .failed(let message) = snapshot.state {
                    self.statusBannerMessage = "Stream error: \(message)"
                }
            }
        }
    }

    // MARK: - Layer Actions Runtime Engine, Loop Protection & ⌘. Stop All

    public func supportsPlaybackEndTrigger(for layer: VideoLayer) -> Bool {
        switch layer.sourceType {
        case .video:
            return true
        case .image(let bookmark):
            if imageLoader.cachedAsset(for: layer.id)?.isAnimatedGIF == true {
                return true
            }
            if let path = Self.outputFolderPath(for: bookmark),
               URL(fileURLWithPath: path).pathExtension.lowercased() == "gif" {
                return true
            }
            return false
        case .camera, .screenShare, .text, .shape, .liveChat, .webWidget:
            return false
        }
    }

    private func resolveLayerAndScope(id: UUID, preferredScope: OverlayScope? = nil) -> (layer: VideoLayer, scope: OverlayScope)? {
        if let preferredScope, let found = layer(withID: id, scope: preferredScope) {
            return (found, preferredScope)
        }
        if let foundScene = layer(withID: id, scope: .scene) {
            return (foundScene, .scene)
        }
        if let foundGlobal = layer(withID: id, scope: .global) {
            return (foundGlobal, .global)
        }
        return nil
    }

    public func handleLayerTransitionCompleted(_ event: LayerTransitionCompletionEvent) {
        lastCompletedLayerTransitionEvent = event
        guard let resolved = resolveLayerAndScope(id: event.layerID) else { return }
        let layer = resolved.layer
        guard !layer.hasMissingTransitionForAction else { return }

        switch (event.phase, layer.actionConfig.eventTrigger) {
        case (.in, .atEndOfInTransition), (.out, .atEndOfOutTransition):
            executeLayerAction(for: layer.id, scope: resolved.scope)
        default:
            break
        }
    }

    public func handleLayerPlaybackEnded(layerID: UUID) {
        guard let resolved = resolveLayerAndScope(id: layerID) else { return }
        let layer = resolved.layer
        guard layer.actionConfig.eventTrigger == .atEndOfPlayback,
              supportsPlaybackEndTrigger(for: layer) else {
            return
        }
        executeLayerAction(for: layer.id, scope: resolved.scope)
    }

    /// Dispatches a layer's configured action with cycle & max-depth (8 hops) loop protection.
    public func executeLayerAction(
        for layerID: UUID,
        scope: OverlayScope,
        depth: Int = 0,
        visited: Set<UUID> = []
    ) {
        guard depth < Self.maxLayerActionChainDepth, !visited.contains(layerID) else {
            return
        }
        guard let resolved = resolveLayerAndScope(id: layerID, preferredScope: scope) else {
            return
        }
        let sourceLayer = resolved.layer
        let action = sourceLayer.actionConfig.action
        guard action != .none else { return }

        executedLayerActionLog.append(sourceLayer.id)
        if executedLayerActionLog.count > 32 {
            executedLayerActionLog.removeFirst(executedLayerActionLog.count - 32)
        }

        let nextVisited = visited.union([sourceLayer.id])

        switch action {
        case .none:
            break

        case .optionClickLayer(let targetLayerID):
            guard let target = resolveLayerAndScope(id: targetLayerID, preferredScope: resolved.scope) else {
                return
            }
            executeLayerAction(
                for: target.layer.id,
                scope: target.scope,
                depth: depth + 1,
                visited: nextVisited
            )

        case .hideLayer(let targetLayerID):
            let resolvedID = targetLayerID ?? sourceLayer.id
            guard let target = resolveLayerAndScope(id: resolvedID, preferredScope: resolved.scope) else {
                return
            }
            // If already hidden, do nothing.
            guard target.layer.isVisible else { return }
            var updated = target.layer
            updated.isVisible = false
            updateLayer(updated, scope: target.scope, persist: true)
            videoLoader.setVisible(false, for: updated.id)

        case .showLayer(let targetLayerID):
            let resolvedID = targetLayerID ?? sourceLayer.id
            guard let target = resolveLayerAndScope(id: resolvedID, preferredScope: resolved.scope) else {
                return
            }
            if !target.layer.isVisible {
                var updated = target.layer
                updated.isVisible = true
                updateLayer(updated, scope: target.scope, persist: true)
                videoLoader.setVisible(true, for: updated.id)
            } else if target.layer.enterTransition.isActive {
                let now = Date().timeIntervalSinceReferenceDate
                compositorEngine.liveCompositor.animationTracker.replayEnter(
                    for: target.layer.id,
                    at: now,
                    enterTransition: target.layer.enterTransition
                )
                compositorEngine.previewCompositor.animationTracker.replayEnter(
                    for: target.layer.id,
                    at: now,
                    enterTransition: target.layer.enterTransition
                )
                syncRenderPlan()
            }

        case .goToScene(let targetSceneID):
            guard targetSceneID != editableScene.id,
                  let targetScene = activeProfile.scenes.first(where: { $0.id == targetSceneID }) else {
                return
            }
            selectScene(targetScene)

        case .goToNextScene:
            let scenes = activeProfile.scenes
            guard let idx = scenes.firstIndex(where: { $0.id == editableScene.id }),
                  idx + 1 < scenes.count else {
                // At the bottom of the list: do nothing.
                return
            }
            selectScene(scenes[idx + 1])

        case .goToPreviousScene:
            let scenes = activeProfile.scenes
            guard let idx = scenes.firstIndex(where: { $0.id == editableScene.id }),
                  idx > 0 else {
                // At the top of the list: do nothing.
                return
            }
            selectScene(scenes[idx - 1])

        case .togglePauseRecording:
            togglePauseRecording()

        case .endRecording:
            let generation = actionGeneration
            let taskID = UUID()
            let task = Task { @MainActor [weak self] in
                guard let self, !Task.isCancelled, self.actionGeneration == generation else { return }
                self.pendingActionTasks.removeValue(forKey: taskID)
                await self.stopRecording()
            }
            pendingActionTasks[taskID] = task
        }
    }

    private func scheduleSceneLifecycleActions(outgoingScene: Scene, incomingScene: Scene) {
        let outgoingSceneTriggers = outgoingScene.layers.filter {
            $0.actionConfig.eventTrigger == .afterSceneExited && $0.actionConfig.action != .none
        }
        let outgoingGlobalTriggers = activeProfile.globalLayers.filter {
            $0.actionConfig.eventTrigger == .afterSceneExited && $0.actionConfig.action != .none
        }
        let incomingSceneTriggers = incomingScene.layers.filter {
            $0.actionConfig.eventTrigger == .afterSceneOpened && $0.actionConfig.action != .none
        }
        let incomingGlobalTriggers = activeProfile.globalLayers.filter {
            $0.actionConfig.eventTrigger == .afterSceneOpened && $0.actionConfig.action != .none
        }

        guard !outgoingSceneTriggers.isEmpty || !outgoingGlobalTriggers.isEmpty ||
              !incomingSceneTriggers.isEmpty || !incomingGlobalTriggers.isEmpty else {
            return
        }

        let delaySeconds = presentation.activeCrossDissolve?.duration ?? 0.0
        let generation = actionGeneration
        let taskID = UUID()

        let task = Task { @MainActor [weak self] in
            if delaySeconds > 0.001 {
                try? await Task.sleep(for: .seconds(delaySeconds))
            }
            guard let self, !Task.isCancelled, self.actionGeneration == generation else { return }
            self.pendingActionTasks.removeValue(forKey: taskID)

            // Execute After Scene Exited triggers from outgoing scene & global layers
            for layer in outgoingSceneTriggers {
                if self.actionGeneration != generation { return }
                self.executeActionDirect(for: layer, scope: .scene)
            }
            for layer in outgoingGlobalTriggers {
                if self.actionGeneration != generation { return }
                self.executeLayerAction(for: layer.id, scope: .global)
            }

            // Execute After Scene Opened triggers on incoming scene & global layers
            for layer in incomingSceneTriggers {
                if self.actionGeneration != generation { return }
                self.executeLayerAction(for: layer.id, scope: .scene)
            }
            for layer in incomingGlobalTriggers {
                if self.actionGeneration != generation { return }
                self.executeLayerAction(for: layer.id, scope: .global)
            }
        }
        pendingActionTasks[taskID] = task
    }

    /// Executes an action for a layer snapshot from an already-exited scene.
    private func executeActionDirect(for sourceLayer: VideoLayer, scope: OverlayScope) {
        let action = sourceLayer.actionConfig.action
        guard action != .none else { return }
        switch action {
        case .optionClickLayer(let targetLayerID):
            if let target = resolveLayerAndScope(id: targetLayerID, preferredScope: scope) {
                executeLayerAction(for: target.layer.id, scope: target.scope, depth: 1, visited: [sourceLayer.id])
            }
        case .hideLayer(let targetLayerID):
            let id = targetLayerID ?? sourceLayer.id
            if let target = resolveLayerAndScope(id: id, preferredScope: scope), target.layer.isVisible {
                var updated = target.layer
                updated.isVisible = false
                updateLayer(updated, scope: target.scope, persist: true)
                videoLoader.setVisible(false, for: updated.id)
            }
        case .showLayer(let targetLayerID):
            let id = targetLayerID ?? sourceLayer.id
            if let target = resolveLayerAndScope(id: id, preferredScope: scope) {
                if !target.layer.isVisible {
                    var updated = target.layer
                    updated.isVisible = true
                    updateLayer(updated, scope: target.scope, persist: true)
                    videoLoader.setVisible(true, for: updated.id)
                }
            }
        case .goToScene(let targetSceneID):
            if targetSceneID != editableScene.id,
               let targetScene = activeProfile.scenes.first(where: { $0.id == targetSceneID }) {
                selectScene(targetScene)
            }
        case .goToNextScene:
            let scenes = activeProfile.scenes
            if let idx = scenes.firstIndex(where: { $0.id == editableScene.id }), idx + 1 < scenes.count {
                selectScene(scenes[idx + 1])
            }
        case .goToPreviousScene:
            let scenes = activeProfile.scenes
            if let idx = scenes.firstIndex(where: { $0.id == editableScene.id }), idx > 0 {
                selectScene(scenes[idx - 1])
            }
        case .togglePauseRecording:
            togglePauseRecording()
        case .endRecording:
            let generation = actionGeneration
            let taskID = UUID()
            let task = Task { @MainActor [weak self] in
                guard let self, !Task.isCancelled, self.actionGeneration == generation else { return }
                self.pendingActionTasks.removeValue(forKey: taskID)
                await self.stopRecording()
            }
            pendingActionTasks[taskID] = task
        case .none:
            break
        }
    }

    /// Global `⌘.` handler: stops the most recent sound effect AND cancels all in-flight
    /// layer/scene transitions and pending/chained layer actions.
    public func stopAllActionsAndTransitions() {
        actionGeneration &+= 1
        for (_, task) in pendingActionTasks {
            task.cancel()
        }
        pendingActionTasks.removeAll()
        presentation.cancelActiveCrossDissolve()
        compositorEngine.liveCompositor.animationTracker.cancelAll()
        compositorEngine.previewCompositor.animationTracker.cancelAll()
        syncRenderPlan()
        stopMostRecentSoundEffect()
    }

    public func handleCanvasHotkey(_ action: CanvasHotkeyAction) {
        switch action {
        case .switchCamera(let index):
            switchCamera(index: index)
        case .toggleSplitScreenCamera(let index):
            toggleSplitScreenCamera(index: index)
        case .toggleVideoPlayPause:
            togglePrimaryVideoPlayPause()
        case .publishPreviewMode:
            publishPreviewMode()
        case .cancelPreviewMode:
            cancelPreviewMode()
        case .nudgeOverlay(let dx, let dy):
            nudgeSelectedOverlay(dx: dx, dy: dy)
        case .stopRecentSoundEffect:
            stopAllActionsAndTransitions()
        case .togglePauseRecentSoundEffect:
            togglePauseMostRecentSoundEffect()
        case .deselectAllLayers:
            if isInCropMode {
                revertCropMode()
            } else if !selectedLayerIDs.isEmpty {
                clearLayerSelection()
            }
        }
    }

    /// Returns `.fhd1080p30` whenever any active camera or visible layer has Green Screen enabled
    /// with `capOutputTo1080p30 == true`; otherwise returns `activeProfile.resolution`.
    public var effectiveOutputResolution: VideoResolution {
        let liveEffects = mergedCameraEffects(for: presentation.liveScene)
        let primaryCamCapped = presentation.liveScene.primaryCameraDeviceIDs.contains { deviceID in
            if let ck = liveEffects[deviceID]?.chromaKey, ck.isEnabled && ck.capOutputTo1080p30 {
                return true
            }
            return false
        }
        if primaryCamCapped {
            return .fhd1080p30
        }
        let visibleLayers = (presentation.liveScene.layers + activeProfile.globalLayers).filter(\.isVisible)
        let layerCapped = visibleLayers.contains { layer in
            if layer.sourceType.supportsChromaKey, layer.chromaKey.isEnabled && layer.chromaKey.capOutputTo1080p30 {
                return true
            }
            if case .camera(let deviceID) = layer.sourceType,
               let ck = liveEffects[deviceID]?.chromaKey,
               ck.isEnabled && ck.capOutputTo1080p30 {
                return true
            }
            return false
        }
        return layerCapped ? .fhd1080p30 : activeProfile.resolution
    }

    public func syncRenderPlan() {
        let liveGlobals = presentation.isPreviewMode
            ? (previewLiveGlobalLayers ?? activeProfile.globalLayers)
            : activeProfile.globalLayers
        let stagedGlobals: [VideoLayer]? = presentation.isPreviewMode
            ? activeProfile.globalLayers
            : nil
        let plan = CompositorRenderPlan(
            liveScene: presentation.liveScene,
            stagedScene: presentation.stagedScene,
            isPreviewMode: presentation.isPreviewMode,
            globalLayers: liveGlobals,
            stagedGlobalLayers: stagedGlobals,
            resolution: effectiveOutputResolution,
            cameraEffects: mergedCameraEffects(for: presentation.liveScene),
            stagedCameraEffects: presentation.stagedScene.map { mergedCameraEffects(for: $0) },
            crossDissolve: presentation.activeCrossDissolve
        )
        compositorEngine.updateRenderPlan(plan)
        syncPreviewAudioCueRouting()
        syncWebWidgets()
    }

    public func syncWebWidgets() {
        guard startHardwareEnabled else { return }
        var seen = Set<UUID>()
        var active: [(id: UUID, config: WebWidgetLayerConfig, isVisible: Bool)] = []
        let allCandidateLayers =
            presentation.liveScene.layers +
            (presentation.stagedScene?.layers ?? []) +
            activeProfile.globalLayers +
            (previewLiveGlobalLayers ?? [])
        let isCompositeActive = presentation.liveScene.sourceMode == .videoFile
            || presentation.stagedScene?.sourceMode == .videoFile

        for layer in allCandidateLayers where seen.insert(layer.id).inserted {
            if case .webWidget(let cfg) = layer.sourceType {
                active.append((id: layer.id, config: cfg, isVisible: isCompositeActive && layer.isVisible))
            }
        }
        webWidgetLoader.syncWidgets(active)
    }

    public func setLiveMonitorActive(_ active: Bool) {
        isLiveMonitorActive.withLock { $0 = active }
    }

    public func setCuePreviewAudioToHeadphones(_ enabled: Bool) {
        cuePreviewAudioToHeadphones = enabled
        UserDefaults.standard.set(enabled, forKey: "com.camslamm.cuePreviewAudioToHeadphones")
        syncPreviewAudioCueRouting()
    }

    public func syncPreviewAudioCueRouting() {
        if presentation.isPreviewMode {
            let liveLayers = presentation.liveScene.layers + (previewLiveGlobalLayers ?? activeProfile.globalLayers)
            let stagedLayers = editableScene.layers + activeProfile.globalLayers
            let liveVideoIDs = Set(liveLayers.compactMap { layer -> UUID? in
                if case .video = layer.sourceType { return layer.id }
                return nil
            })
            let stagedVideoIDs = Set(stagedLayers.compactMap { layer -> UUID? in
                if case .video = layer.sourceType { return layer.id }
                return nil
            })
            let previewOnlyKeys = Set(
                stagedVideoIDs.subtracting(liveVideoIDs).map { AudioSourceKind.videoLayer(layerID: $0).key }
            )
            try? audioMixer.setPreviewAudioRouting(
                previewOnlySourceKeys: previewOnlyKeys,
                cueToHeadphones: cuePreviewAudioToHeadphones,
                startOutputEngine: startHardwareEnabled
            )
        } else {
            try? audioMixer.setPreviewAudioRouting(
                previewOnlySourceKeys: [],
                cueToHeadphones: false,
                startOutputEngine: startHardwareEnabled
            )
        }
    }

    public func syncHardwareForActiveScene() async {
        var requiredCams = Set(presentation.liveScene.primaryCameraDeviceIDs)
        if let staged = presentation.stagedScene {
            requiredCams.formUnion(staged.primaryCameraDeviceIDs)
        }
        var outgoingLayers: [VideoLayer] = []
        if let activeTransition = presentation.activeCrossDissolve,
           activeTransition.progress(at: Date().timeIntervalSinceReferenceDate) < 1.0 {
            requiredCams.formUnion(activeTransition.outgoingScene.primaryCameraDeviceIDs)
            outgoingLayers = activeTransition.outgoingScene.layers
        }
        var requiredScreenKeys: Set<String> = []
        let allActiveLayers = presentation.liveScene.layers
            + (presentation.stagedScene?.layers ?? [])
            + outgoingLayers
            + activeProfile.globalLayers
            + (previewLiveGlobalLayers ?? [])
        for layer in allActiveLayers {
            switch layer.sourceType {
            case .camera(let deviceID):
                requiredCams.insert(deviceID)
            case .screenShare(let displayHint):
                if let key = displayHint, ScreenCaptureManager.isPerLayerSourceKey(key) {
                    requiredScreenKeys.insert(key)
                }
            default:
                break
            }
        }
        if isCameraSwitcherVisible {
            requiredCams.formUnion(cameraManager.availableCameras.map(\.id))
        }
        if isCameraEffectsVisible,
           let selectedCam = selectedCameraEffectsDeviceID,
           !selectedCam.isEmpty {
            requiredCams.insert(selectedCam)
        }
        await cameraManager.syncActiveCameras(requiredDeviceIDs: requiredCams)
        await audioCaptureManager.syncMicrophones(
            configs: presentation.liveScene.audioMix,
            echoCancellationByDeviceID: activeProfile.microphoneEchoCancellation
        )
        audioMixer.applySceneAudioConfig(
            micConfigs: presentation.liveScene.audioMix,
            includeSystemAudio: presentation.liveScene.includeSystemAudio,
            systemAudioGain: presentation.liveScene.systemAudioGain
        )
        await screenCaptureManager.updateCaptureSettings(
            resolution: effectiveOutputResolution,
            captureSystemAudio: presentation.liveScene.includeSystemAudio,
            systemAudioGain: presentation.liveScene.systemAudioGain
        )
        await screenCaptureManager.syncLayerCaptures(requiredSourceKeys: requiredScreenKeys)
    }

    private func preloadActiveAssets() {
        for layer in editableScene.layers + activeProfile.globalLayers {
            switch layer.sourceType {
            case .image(let bookmark):
                _ = try? imageLoader.loadImage(for: layer.id, bookmark: bookmark)
            case .video(let bookmark, let options):
                _ = try? videoLoader.loadVideo(for: layer.id, bookmark: bookmark, options: options)
            case .camera, .screenShare, .text, .shape, .liveChat, .webWidget:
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
        refreshMediaLinkHealth()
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

    public func layer(withID id: UUID, scope: OverlayScope) -> VideoLayer? {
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

    // MARK: - Sound Effects & 1-Level Folders

    @discardableResult
    public func createSoundEffectFolder(name: String? = nil) -> SoundEffectFolder {
        recordUndoSnapshot()
        var profile = activeProfile
        let trimmed = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmed.isEmpty ? "Folder \(profile.soundEffectFolders.count + 1)" : trimmed
        let folder = SoundEffectFolder(name: finalName, isExpanded: true)
        profile.soundEffectFolders.append(folder)
        activeProfile = profile
        return folder
    }

    public func renameSoundEffectFolder(id: UUID, newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var profile = activeProfile
        guard let idx = profile.soundEffectFolders.firstIndex(where: { $0.id == id }),
              profile.soundEffectFolders[idx].name != trimmed else { return }
        recordUndoSnapshot()
        profile.soundEffectFolders[idx].name = trimmed
        activeProfile = profile
    }

    public func toggleSoundEffectFolderExpanded(id: UUID) {
        var profile = activeProfile
        guard let idx = profile.soundEffectFolders.firstIndex(where: { $0.id == id }) else { return }
        profile.soundEffectFolders[idx].isExpanded.toggle()
        activeProfile = profile
    }

    public func deleteSoundEffectFolder(id: UUID, deleteContainedSounds: Bool = false) {
        var profile = activeProfile
        guard profile.soundEffectFolders.contains(where: { $0.id == id }) else { return }
        recordUndoSnapshot()
        profile.soundEffectFolders.removeAll { $0.id == id }

        if deleteContainedSounds {
            let toRemove = profile.soundEffects.filter { $0.folderID == id }.map(\.id)
            for soundID in toRemove {
                soundEffectsEngine.removeSound(itemID: soundID)
            }
            profile.soundEffects.removeAll { $0.folderID == id }
        } else {
            for idx in profile.soundEffects.indices where profile.soundEffects[idx].folderID == id {
                profile.soundEffects[idx].folderID = nil
            }
        }
        activeProfile = profile
    }

    public func addSoundEffectsFromPanel(intoFolderID folderID: UUID? = nil) {
        let panel = NSOpenPanel()
        panel.title = "Add Sound Effects"
        panel.allowedContentTypes = [.audio, .folder]
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        _ = addDroppedSoundEffectURLs(panel.urls, intoFolderID: folderID)
    }

    /// Imports audio files (or 1-level Finder folders of audio files) dropped from Finder.
    /// Enforces strictly 1-level folder nesting.
    @discardableResult
    public func addDroppedSoundEffectURLs(_ urls: [URL], intoFolderID targetFolderID: UUID? = nil) -> Int {
        guard !urls.isEmpty else { return 0 }
        var profile = activeProfile
        let resolvedTargetFolderID: UUID? = {
            guard let id = targetFolderID,
                  profile.soundEffectFolders.contains(where: { $0.id == id }) else {
                return nil
            }
            return id
        }()

        var newFolders: [SoundEffectFolder] = []
        var newItems: [SoundEffectItem] = []

        for url in urls {
            let started = url.startAccessingSecurityScopedResource()
            defer {
                if started {
                    url.stopAccessingSecurityScopedResource()
                }
            }

            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            if isDir {
                let childURLs = (try? FileManager.default.contentsOfDirectory(
                    at: url,
                    includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles]
                )) ?? []
                let audioChildren = childURLs
                    .filter { SoundEffectsEngine.isSupportedAudioFile($0) }
                    .sorted { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }
                guard !audioChildren.isEmpty else { continue }

                // Enforce 1-level folders: if dropped onto top level, create 1 Finder-linked folder; if dropped onto an existing folder, place inside that folder.
                let destinationFolderID: UUID
                if let existingID = resolvedTargetFolderID {
                    destinationFolderID = existingID
                } else {
                    let folderName = url.lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
                    let resolvedFolderName = folderName.isEmpty ? "Imported Sounds" : folderName
                    let folderBookmark = try? BookmarkHelper.createBookmark(for: url)
                    let createdFolder = SoundEffectFolder(
                        name: resolvedFolderName,
                        isExpanded: true,
                        sourceFolderName: resolvedFolderName,
                        sourceFolderBookmark: folderBookmark
                    )
                    newFolders.append(createdFolder)
                    destinationFolderID = createdFolder.id
                }

                for child in audioChildren {
                    if let item = Self.makeSoundEffectItem(from: child, folderID: destinationFolderID) {
                        newItems.append(item)
                    }
                }
            } else {
                let resolvedURL = BookmarkHelper.resolvingAliasIfNeeded(url)
                if SoundEffectsEngine.isSupportedAudioFile(resolvedURL),
                   let item = Self.makeSoundEffectItem(from: resolvedURL, folderID: resolvedTargetFolderID) {
                    newItems.append(item)
                }
            }
        }

        guard !newItems.isEmpty || !newFolders.isEmpty else { return 0 }
        recordUndoSnapshot()
        profile.soundEffectFolders.append(contentsOf: newFolders)
        profile.soundEffects.append(contentsOf: newItems)
        if let existingID = resolvedTargetFolderID,
           let fIdx = profile.soundEffectFolders.firstIndex(where: { $0.id == existingID }) {
            profile.soundEffectFolders[fIdx].isExpanded = true
        }
        activeProfile = profile
        return newItems.count
    }

    private static func makeSoundEffectItem(from url: URL, folderID: UUID?) -> SoundEffectItem? {
        let resolvedURL = BookmarkHelper.resolvingAliasIfNeeded(url)
        guard let bookmark = try? BookmarkHelper.createBookmark(for: resolvedURL) else {
            return nil
        }
        let duration = SoundEffectsEngine.inspectAudioDuration(at: resolvedURL) ?? 1.0
        let baseName = resolvedURL.deletingPathExtension().lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        return SoundEffectItem(
            name: baseName.isEmpty ? resolvedURL.lastPathComponent : baseName,
            bookmark: bookmark,
            originalFileName: resolvedURL.lastPathComponent,
            folderID: folderID,
            durationSeconds: duration
        )
    }

    public func addSoundEffectItem(_ item: SoundEffectItem) {
        recordUndoSnapshot()
        var profile = activeProfile
        var sanitized = item
        if let folderID = sanitized.folderID,
           !profile.soundEffectFolders.contains(where: { $0.id == folderID }) {
            sanitized.folderID = nil
        }
        if let hotkey = sanitized.hotkey {
            for idx in profile.soundEffects.indices where profile.soundEffects[idx].hotkey == hotkey {
                profile.soundEffects[idx].hotkey = nil
            }
        }
        profile.soundEffects.append(sanitized)
        activeProfile = profile
    }

    public func moveSoundEffect(id: UUID, toFolderID folderID: UUID?) {
        var profile = activeProfile
        guard let idx = profile.soundEffects.firstIndex(where: { $0.id == id }) else { return }
        let validatedFolderID: UUID? = {
            guard let fid = folderID,
                  profile.soundEffectFolders.contains(where: { $0.id == fid }) else {
                return nil
            }
            return fid
        }()
        guard profile.soundEffects[idx].folderID != validatedFolderID else { return }
        recordUndoSnapshot()
        profile.soundEffects[idx].folderID = validatedFolderID
        if let fid = validatedFolderID,
           let fIdx = profile.soundEffectFolders.firstIndex(where: { $0.id == fid }) {
            profile.soundEffectFolders[fIdx].isExpanded = true
        }
        activeProfile = profile
    }

    public func renameSoundEffect(id: UUID, newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var profile = activeProfile
        guard let idx = profile.soundEffects.firstIndex(where: { $0.id == id }),
              profile.soundEffects[idx].name != trimmed else { return }
        recordUndoSnapshot()
        profile.soundEffects[idx].name = trimmed
        activeProfile = profile
    }

    public func updateSoundEffect(_ updated: SoundEffectItem, recordUndo: Bool = true) {
        var profile = activeProfile
        guard let idx = profile.soundEffects.firstIndex(where: { $0.id == updated.id }) else { return }
        if recordUndo {
            recordUndoSnapshot()
        }

        var sanitized = updated
        let clamped = SoundTimecodeFormatter.clampTrimRange(
            start: sanitized.trimStartSeconds,
            end: sanitized.trimEndSeconds,
            duration: sanitized.durationSeconds,
            editingStart: true
        )
        sanitized.trimStartSeconds = clamped.start
        sanitized.trimEndSeconds = clamped.end
        sanitized.volume = max(0.0, min(1.0, sanitized.volume))
        if let fid = sanitized.folderID,
           !profile.soundEffectFolders.contains(where: { $0.id == fid }) {
            sanitized.folderID = nil
        }

        // Ensure hotkeys remain unique within the active profile
        if let hotkey = sanitized.hotkey {
            for otherIdx in profile.soundEffects.indices where otherIdx != idx {
                if profile.soundEffects[otherIdx].hotkey?.keyCode == hotkey.keyCode &&
                    profile.soundEffects[otherIdx].hotkey?.modifierMask == hotkey.modifierMask {
                    profile.soundEffects[otherIdx].hotkey = nil
                }
            }
        }

        profile.soundEffects[idx] = sanitized
        activeProfile = profile
        soundEffectsEngine.syncItemSettings(sanitized)
    }

    public func toggleSoundEffectMute(id: UUID) {
        guard var target = activeProfile.soundEffects.first(where: { $0.id == id }) else { return }
        target.isMuted.toggle()
        updateSoundEffect(target, recordUndo: true)
    }

    public func setSoundEffectHotkey(id: UUID, hotkey: SoundEffectHotkey?) {
        guard var target = activeProfile.soundEffects.first(where: { $0.id == id }) else { return }
        target.hotkey = hotkey
        updateSoundEffect(target, recordUndo: true)
    }

    public func deleteSoundEffect(id: UUID) {
        var profile = activeProfile
        guard profile.soundEffects.contains(where: { $0.id == id }) else { return }
        recordUndoSnapshot()
        soundEffectsEngine.removeSound(itemID: id)
        profile.soundEffects.removeAll { $0.id == id }
        activeProfile = profile
    }

    @discardableResult
    public func handleSoundEffectHotkey(keyCode: UInt16, modifierMask: UInt32, isRepeat: Bool) -> Bool {
        guard let matched = activeProfile.soundEffects.first(where: {
            $0.hotkey?.keyCode == keyCode && $0.hotkey?.modifierMask == modifierMask
        }) else {
            return false
        }
        if !isRepeat {
            soundEffectsEngine.togglePlayPause(for: matched)
        }
        return true
    }

    public func stopMostRecentSoundEffect() {
        _ = soundEffectsEngine.stopMostRecent(in: activeProfile.soundEffects)
    }

    public func togglePauseMostRecentSoundEffect() {
        _ = soundEffectsEngine.togglePauseMostRecent(in: activeProfile.soundEffects)
    }

    public func setMasterMix(gain: Float, isMuted: Bool) {
        let clamped = max(0.0, min(2.0, gain))
        masterMixGain = clamped
        isMasterMixMuted = isMuted
        audioMixer.updateMasterMix(gain: clamped, isMuted: isMuted)
    }
}
