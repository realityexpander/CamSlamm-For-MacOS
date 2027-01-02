import AppKit
import SwiftUI

public struct MainStudioWindowView: View {
    @Bindable var appState: AppState
    @Environment(\.openWindow) private var openWindow

    public init(appState: AppState) {
        self.appState = appState
    }

    public var body: some View {
        VStack(spacing: 0) {
            if !appState.isChromeHidden {
                topToolbar
                Divider()
            }

            LiveCanvasView(appState: appState)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(white: 0.12))

            if !appState.isChromeHidden {
                Divider()
                bottomControlBar
            }
        }
        .frame(minWidth: 920, minHeight: 580)
        .sheet(isPresented: $appState.showPaywallSheet) {
            PaywallView(subscriptionManager: appState.subscriptionManager)
        }
        .sheet(isPresented: $appState.showPermissionsSheet) {
            PermissionsSheetView(appState: appState)
        }
        .sheet(isPresented: $appState.showStreamSetupSheet) {
            StreamSetupSheetView(appState: appState)
        }
        .alert("End Live Stream?", isPresented: $appState.showEndStreamConfirmation) {
            Button("Keep Streaming", role: .cancel) {}
            Button("End Stream", role: .destructive) {
                appState.confirmEndLiveStream()
            }
        } message: {
            Text(
                appState.streamSnapshot.isCoRecordingLocal
                    ? "Ending the live stream will disconnect viewers immediately and save your local recording to the Upload Queue."
                    : "Ending the live stream will disconnect viewers immediately."
            )
        }
        .onAppear {
            appState.openWindowHandler = { [openWindow] windowID in
                openWindow(id: windowID)
            }
            AppUpdateChecker.shared.checkForUpdatesInBackgroundOnLaunch()
        }
        .onChange(of: appState.pendingOpenPreferencesRequest) { _, _ in
            openWindow(id: CamSlammWindowID.preferences)
        }
        .task {
            await appState.bootstrap()
        }
        .background(
            MainWindowNonClosableAccessor(
                title: "CamSlamm • \(appState.activeProfile.name) • \(appState.effectiveOutputResolution.titleDisplayString)"
            )
        )
    }

    // MARK: - Top Toolbar (Ecamm-Parity Order)

    private var topToolbar: some View {
        HStack(spacing: 12) {
            // Top Left: Active Scene Selector dropdown
            Menu {
                ForEach(appState.activeProfile.scenes) { scene in
                    sceneMenuButton(for: scene)
                }
                Divider()
                Button("Previous Scene") {
                    appState.selectPreviousScene()
                }
                .keyboardShortcut(.leftArrow, modifiers: [.command])

                Button("Next Scene") {
                    appState.selectNextScene()
                }
                .keyboardShortcut(.rightArrow, modifiers: [.command])

                Button("Last Scene Used") {
                    appState.selectLastUsedScene()
                }
                .keyboardShortcut(.delete, modifiers: [.command])

                Divider()
                Button("New Empty Scene") {
                    appState.createEmptyScene()
                }
                .keyboardShortcut("b", modifiers: [.command])

                Button("Open Scenes Window") {
                    FloatingPanelManager.shared.showPanel(id: CamSlammWindowID.scenes, appState: appState)
                }
                .keyboardShortcut("[", modifiers: [.option, .command])
            } label: {
                Label(appState.editableScene.name, systemImage: "rectangle.stack")
                    .lineLimit(1)
                    .frame(minWidth: 150, alignment: .leading)
            }
            .menuStyle(.borderedButton)

            Spacer()

            // Top Center: Primary Source Mode segmented switcher with per-tab shortcut tooltips
            HStack(spacing: 2) {
                sourceModeTabButton(title: "Blank", icon: nil, mode: .blank, help: "Blank Mode (⌘⇧B)")
                sourceModeTabButton(title: "Camera", icon: "video.fill", mode: .camera, help: "Camera Mode (⌘L)")
                sourceModeTabButton(title: "Screen", icon: "display", mode: .screenShare, help: "Screen Share Mode (⌘S)")
                sourceModeTabButton(title: "Composite", icon: "square.3.layers.3d", mode: .videoFile, help: "Composite Mode (⌘⇧C)")
            }
            .padding(2)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.secondary.opacity(0.16)))
            .frame(maxWidth: 410)

            Spacer()

            // Top Right: Panel toggle buttons matching Ecamm's toolbar order
            HStack(spacing: 6) {
                toolbarPanelButton(icon: "rectangle.stack", help: "Scenes (⌘⌥[)", id: CamSlammWindowID.scenes)
                toolbarPanelButton(icon: "waveform", help: "Sound Levels (⌘')", id: CamSlammWindowID.soundLevels)
                toolbarPanelButton(icon: "music.note.list", help: "Sound Effects (⌘=)", id: CamSlammWindowID.soundEffects)
                toolbarPanelButton(icon: "square.3.layers.3d", help: "Compositing (⌘⌥])", id: CamSlammWindowID.overlays)
                toolbarPanelButton(icon: "video.fill", help: "Camera Switcher (⌘⇧;)", id: CamSlammWindowID.cameraSwitcher)
                toolbarPanelButton(icon: "camera.filters", help: "Camera Effects (⌘;)", id: CamSlammWindowID.cameraEffects)
                toolbarPanelButton(icon: "tray.and.arrow.up", help: "Upload Queue (⌘⇧U)", id: CamSlammWindowID.uploadQueue)
                toolbarPanelButton(icon: "gearshape", help: "Preferences (⌘,)", id: CamSlammWindowID.preferences)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
    }

    @ViewBuilder
    private func sceneMenuButton(for scene: Scene) -> some View {
        let base = Button {
            appState.selectScene(scene)
        } label: {
            HStack {
                Text(scene.name)
                if scene.id == appState.editableScene.id {
                    Image(systemName: "checkmark")
                }
            }
        }
        if let hotkey = scene.hotkey,
           let shortcut = Self.swiftUIKeyboardShortcut(for: hotkey) {
            base.keyboardShortcut(shortcut)
        } else {
            base
        }
    }

    internal static func swiftUIKeyboardShortcut(for hotkey: SoundEffectHotkey) -> KeyboardShortcut? {
        var modifiers: EventModifiers = []
        if (hotkey.modifierMask & SoundEffectHotkey.commandBit) != 0 { modifiers.insert(.command) }
        if (hotkey.modifierMask & SoundEffectHotkey.optionBit) != 0 { modifiers.insert(.option) }
        if (hotkey.modifierMask & SoundEffectHotkey.shiftBit) != 0 { modifiers.insert(.shift) }
        if (hotkey.modifierMask & SoundEffectHotkey.controlBit) != 0 { modifiers.insert(.control) }

        let keyEquivalent: KeyEquivalent?
        switch hotkey.keyCode {
        case 36, 76: keyEquivalent = .return
        case 48:     keyEquivalent = .tab
        case 49:     keyEquivalent = .space
        case 51:     keyEquivalent = .delete
        case 53:     keyEquivalent = .escape
        case 117:    keyEquivalent = .deleteForward
        case 123:    keyEquivalent = .leftArrow
        case 124:    keyEquivalent = .rightArrow
        case 125:    keyEquivalent = .downArrow
        case 126:    keyEquivalent = .upArrow
        default:
            let lowered = hotkey.keyLabel.lowercased()
            if lowered.count == 1, let ch = lowered.first {
                keyEquivalent = KeyEquivalent(ch)
            } else {
                keyEquivalent = nil
            }
        }
        guard let keyEquivalent else { return nil }
        return KeyboardShortcut(keyEquivalent, modifiers: modifiers)
    }

    private func sourceModeTabButton(
        title: String,
        icon: String?,
        mode: SceneSourceMode,
        help: String
    ) -> some View {
        let isSelected = appState.editableScene.sourceMode == mode
        return Button {
            appState.setSourceMode(mode)
        } label: {
            HStack(spacing: 4) {
                if let icon {
                    Image(systemName: icon)
                        .font(.caption)
                }
                Text(title)
                    .font(.callout.weight(isSelected ? .semibold : .regular))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(isSelected ? Color.accentColor : Color.clear)
            )
            .foregroundStyle(isSelected ? Color.white : Color.primary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func toolbarPanelButton(icon: String, help: String, id: String) -> some View {
        Button {
            if FloatingPanelManager.shared.isFloatingPanel(id) {
                FloatingPanelManager.shared.showPanel(id: id, appState: appState)
            } else {
                openWindow(id: id)
            }
        } label: {
            Image(systemName: icon)
                .frame(width: 24, height: 22)
        }
        .buttonStyle(.bordered)
        .help(help)
    }

    // MARK: - Bottom Recording & Profile Bar

    private var streamHealthPill: some View {
        let snap = appState.streamSnapshot
        let healthColor: Color = {
            switch snap.health {
            case .good: return Color.green
            case .fair: return Color.yellow
            case .poor: return Color.red
            }
        }()

        return HStack(spacing: 6) {
            switch snap.state {
            case .connecting:
                Circle()
                    .fill(Color.orange)
                    .frame(width: 8, height: 8)
                Text("Connecting…")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.orange)

            case .reconnecting(let attempt, let maxAttempts):
                Circle()
                    .fill(Color.orange)
                    .frame(width: 8, height: 8)
                Text("Reconnecting \(attempt)/\(maxAttempts)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.orange)

            case .live:
                Text("LIVE")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color.red, in: RoundedRectangle(cornerRadius: 4))

                Text(Self.formatDuration(snap.elapsedSeconds))
                    .font(.system(.caption, design: .monospaced).weight(.semibold))

                if let viewers = appState.liveConcurrentViewers {
                    HStack(spacing: 3) {
                        Image(systemName: "eye.fill")
                            .font(.caption2)
                        Text("\(viewers)")
                            .font(.system(.caption, design: .monospaced).weight(.semibold))
                    }
                    .foregroundStyle(.secondary)
                }

                Circle()
                    .fill(healthColor)
                    .frame(width: 8, height: 8)

                Text(snap.health.rawValue)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(healthColor)

                if let watchURL = appState.activeYouTubeLiveSession?.watchURL {
                    Button {
                        NSWorkspace.shared.open(watchURL)
                    } label: {
                        Image(systemName: "arrow.up.right.square")
                            .font(.caption)
                    }
                    .buttonStyle(.plain)
                    .help("Open Live Broadcast on YouTube")
                }

            case .stopping:
                Circle()
                    .fill(Color.secondary)
                    .frame(width: 8, height: 8)
                Text("Ending…")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

            case .idle, .failed:
                EmptyView()
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color.primary.opacity(0.08), in: Capsule())
        .help(
            "Bitrate: \(snap.currentVideoBitrateKbps) / \(snap.targetVideoBitrateKbps) kbps • \(snap.effectiveFPS) fps • Dropped frames: \(snap.droppedFrames) • RTT: \(Int(snap.estimatedRTTMs.rounded())) ms"
        )
    }

    private var bottomControlBar: some View {
        HStack(spacing: 14) {
            // Recording controls: Record when idle; Pause/Resume (⌘P) + End Recording (⌘⌥N) while recording
            if appState.recordingSnapshot.state == .idle {
                Button {
                    appState.startRecording()
                } label: {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(Color.red)
                            .frame(width: 10, height: 10)
                        Text("Record")
                            .fontWeight(.semibold)
                        Text("⌘⌥⇧N")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                }
                .buttonStyle(.bordered)
                .help("Start Recording (⌘⌥⇧N)")
            } else {
                Button {
                    appState.togglePauseRecording()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: appState.recordingSnapshot.state == .paused ? "play.fill" : "pause.fill")
                        Text(appState.recordingSnapshot.state == .paused ? "Resume" : "Pause")
                            .fontWeight(.semibold)
                        Text("⌘P")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                }
                .buttonStyle(.bordered)
                .help("Pause / Resume Recording (⌘P)")

                Button {
                    appState.endRecording()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "stop.fill")
                            .foregroundStyle(.red)
                        Text("End Recording")
                            .fontWeight(.semibold)
                        Text("⌘⌥N")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                }
                .buttonStyle(.bordered)
                .help("End Recording (⌘⌥N)")
            }

            // Recording timer
            Text(Self.formatDuration(appState.recordingSnapshot.elapsedRecordingSeconds))
                .font(.system(.body, design: .monospaced).weight(.semibold))
                .foregroundStyle(appState.recordingSnapshot.state == .recording ? Color.red : Color.secondary)

            Divider()
                .frame(height: 18)

            // Live Streaming controls: Go Live when idle; Stream Health Pill + End Stream while active
            if !appState.streamSnapshot.state.isActive {
                Button {
                    appState.showStreamSetupSheet = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "dot.radiowaves.left.and.right")
                            .foregroundStyle(Color.red)
                        Text("Go Live")
                            .fontWeight(.semibold)
                        Text("⌘⌥⇧L")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                }
                .buttonStyle(.bordered)
                .help("Go Live... (⌘⌥⇧L)")
            } else {
                streamHealthPill

                Button {
                    appState.requestEndLiveStream()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "stop.fill")
                            .foregroundStyle(Color.red)
                        Text("End Stream")
                            .fontWeight(.semibold)
                        Text("⌘⌥L")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                }
                .buttonStyle(.bordered)
                .help("End Live Stream (⌘⌥L)")
            }

            if let muteWarning = appState.audioMuteWarningMessage {
                Button {
                    FloatingPanelManager.shared.showPanel(id: CamSlammWindowID.soundLevels, appState: appState)
                } label: {
                    Text(muteWarning)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.orange)
                        .lineLimit(1)
                }
                .buttonStyle(.plain)
                .help("Click to open Sound Levels Window")
            }

            if let message = appState.statusBannerMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer()

            // Active YouTube Profile selector
            Menu {
                ForEach(appState.profiles) { profile in
                    Button {
                        appState.selectProfile(id: profile.id)
                    } label: {
                        HStack {
                            if let channel = profile.youtubeChannel {
                                Text("\(profile.name) (\(channel.channelTitle))")
                            } else {
                                Text(profile.name)
                            }
                            if profile.id == appState.activeProfileID {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
                Divider()
                Button("New Profile...") {
                    let created = appState.createProfile(name: "Profile \(appState.profiles.count + 1)")
                    appState.inspectedProfileID = created.id
                    openWindow(id: CamSlammWindowID.profileInfo)
                }
                Button("Profile Information...") {
                    appState.inspectedProfileID = appState.activeProfileID
                    openWindow(id: CamSlammWindowID.profileInfo)
                }
                Button("Duplicate Current Profile") {
                    _ = appState.duplicateProfile(id: appState.activeProfileID)
                }
                Divider()
                Button("Save Profile to file...") {
                    appState.exportActiveProfileToFile()
                }
                Button("Open Profile from file...") {
                    appState.importProfileFromFile()
                }
                Divider()
                Button("Manage Profiles & YouTube...") {
                    appState.openPreferences(tab: .profiles)
                    openWindow(id: CamSlammWindowID.preferences)
                }
            } label: {
                Label(
                    appState.activeProfile.name,
                    systemImage: "person.crop.circle"
                )
            }
            .menuStyle(.borderedButton)

            // Live Monitor button (SF Symbols "tv") to the left of Queue
            Button {
                FloatingPanelManager.shared.showPanel(id: CamSlammWindowID.liveMonitor, appState: appState)
            } label: {
                Image(systemName: "tv")
            }
            .buttonStyle(.bordered)
            .help("Show Live Monitor Window (⌘E)")

            // Upload Queue badge button
            Button {
                openWindow(id: CamSlammWindowID.uploadQueue)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "tray.and.arrow.up.fill")
                    Text("Queue (\(appState.uploadQueueManager.pendingCount))")
                }
            }
            .buttonStyle(.bordered)

            // Preview Mode / Cancel Edits / Publish controls
            if appState.presentation.isPreviewMode {
                Button {
                    appState.cancelPreviewMode()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "eye")
                        Text("Cancel Edits ⌘-esc")
                    }
                }
                .buttonStyle(.bordered)
                .tint(.orange)
                .help("Cancel Preview Mode and revert all edits (⌘-esc)")

                Button {
                    appState.publishPreviewMode()
                } label: {
                    HStack(spacing: 5) {
                        Text("Publish")
                            .fontWeight(.semibold)
                        Text("⌘⏎")
                            .font(.caption.weight(.semibold))
                            .opacity(0.9)
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .help("Publish staged edits live (⌘⏎)")
            } else {
                Button {
                    appState.enterPreviewMode()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "eye")
                        Text("Preview")
                        Text("⌘⏎")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.bordered)
                .help("Enter Preview Mode to stage edits off-recording (⌘⏎)")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private static func formatDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return String(format: "%02d:%02d:%02d", h, m, s)
    }
}

// MARK: - Interactive 16:9 Live Preview Canvas (Drag, Resize Handles & Snap Guides)

private struct LiveCanvasView: View {
    @Bindable var appState: AppState
    @State private var alignmentGuides: [AlignmentGuideLine] = []
    @State private var isDropTargeted: Bool = false
    @State private var showBlankColorSheet: Bool = false

    var body: some View {
        GeometryReader { outer in
            let canvasPx = appState.effectiveOutputResolution.pixelSize
            let fitted = fittedAspectRect(in: outer.size, aspect: canvasPx.width / max(1, canvasPx.height))
            let sourceMode = appState.editableScene.sourceMode
            let isCompositeMode = sourceMode == .videoFile
            let showRecordingFrameHairline = !appState.isChromeHidden

            ZStack {
                // Clickable non-recorded outer border area clears layer selection
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture {
                        clearMainWindowFocus()
                        appState.clearLayerSelection()
                    }

                ZStack(alignment: .topLeading) {
                    // Recorded canvas base contrasting with the dark gray outer borders
                    Color.black
                        .frame(width: fitted.width, height: fitted.height)

                    // Live zero-copy GPU-composited IOSurface layer or dark studio backdrop
                    ZStack {
                        if !appState.hasLivePreviewFrame {
                            if sourceMode == .blank {
                                Color(nsColor: TextLayerRenderer.parseHexColor(appState.editableScene.blankColorHex) ?? .black)
                            } else {
                                ZStack {
                                    Color(white: 0.08)
                                    VStack(spacing: 8) {
                                        Image(systemName: "video.badge.waveform")
                                            .font(.system(size: 40))
                                            .foregroundStyle(.secondary)
                                        Text(appState.editableScene.name)
                                            .font(.headline)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }

                        LivePreviewLayerView(controller: appState.previewSurfaceController)
                            .opacity(appState.hasLivePreviewFrame ? 1 : 0)
                            .allowsHitTesting(false)
                    }
                    .frame(width: fitted.width, height: fitted.height)

                // Screen Share re-pick prompt (non-blocking)
                if sourceMode == .screenShare && appState.screenCaptureManager.needsSelection {
                    VStack(spacing: 10) {
                        Text("Screen Share Not Selected")
                            .font(.headline)
                            .foregroundStyle(.white)
                        Button("Select Window or Display") {
                            appState.screenCaptureManager.presentContentPicker()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .padding(18)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                    .frame(width: fitted.width, height: fitted.height)
                }

                // Preview Mode indicator banner
                if appState.presentation.isPreviewMode && !appState.isChromeHidden {
                    Text("PREVIEW MODE — Press ⌘⏎ to Publish Live, or ⌘-esc to revert all edits")
                        .font(.caption.bold())
                        .foregroundStyle(.black)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Color.orange, in: Capsule())
                        .padding(10)
                }

                // Interactive overlay selection boxes (only in Composite mode; never included in GPU-recorded frames)
                let showOverlayBoxes = isCompositeMode && !appState.isChromeHidden

                if showOverlayBoxes {
                    let allEditable: [(layer: VideoLayer, scope: OverlayScope)] =
                        appState.activeProfile.globalLayers.filter(\.isVisible).sorted { $0.zIndex < $1.zIndex }.map { ($0, .global) } +
                        appState.editableScene.layers.filter(\.isVisible).sorted { $0.zIndex < $1.zIndex }.map { ($0, .scene) }

                    // Pass 1: Object bodies (z-order)
                    ForEach(allEditable, id: \.layer.id) { entry in
                        OverlayBodyBox(
                            appState: appState,
                            layer: entry.layer,
                            scope: entry.scope,
                            canvasSize: fitted.size,
                            isSelected: appState.isLayerSelected(entry.layer.id, scope: entry.scope),
                            isCropping: appState.isLayerInCropMode(entry.layer.id, scope: entry.scope),
                            onSelect: {
                                clearMainWindowFocus()
                                appState.handleCanvasLayerClick(
                                    id: entry.layer.id,
                                    scope: entry.scope,
                                    commandPressed: NSEvent.modifierFlags.contains(.command),
                                    shiftPressed: NSEvent.modifierFlags.contains(.shift),
                                    preserveMultiSelectionIfAlreadySelected: false
                                )
                            },
                            onSelectForDrag: {
                                clearMainWindowFocus()
                                appState.handleCanvasLayerClick(
                                    id: entry.layer.id,
                                    scope: entry.scope,
                                    commandPressed: NSEvent.modifierFlags.contains(.command),
                                    shiftPressed: NSEvent.modifierFlags.contains(.shift),
                                    preserveMultiSelectionIfAlreadySelected: true
                                )
                            },
                            onDragBegan: {
                                clearMainWindowFocus()
                                appState.recordUndoSnapshot()
                            },
                            onUpdateFrames: { framesByID, scopesByID in
                                appState.updateScopedLayerFrames(framesByID, scopesByID: scopesByID, persist: false)
                                alignmentGuides = computeAlignmentGuides(
                                    activeIDs: Set(framesByID.keys),
                                    overrideFrames: framesByID,
                                    overrideCrops: [:],
                                    mode: .drag
                                )
                            },
                            onDragEnded: {
                                alignmentGuides = []
                                appState.finishLayerDrag()
                            }
                        )
                    }

                    // Pass 2: Selection handles & edges rendered ABOVE all object bodies so intersecting
                    // unselected objects never steal handle/edge clicks when Shift is not held.
                    let selectedEditable = allEditable.filter {
                        appState.isLayerSelected($0.layer.id, scope: $0.scope) ||
                        appState.isLayerInCropMode($0.layer.id, scope: $0.scope)
                    }
                    ForEach(selectedEditable, id: \.layer.id) { entry in
                        OverlaySelectionHandlesView(
                            appState: appState,
                            layer: entry.layer,
                            scope: entry.scope,
                            canvasSize: fitted.size,
                            isSelected: appState.isLayerSelected(entry.layer.id, scope: entry.scope),
                            isCropping: appState.isLayerInCropMode(entry.layer.id, scope: entry.scope),
                            onShiftToggle: {
                                clearMainWindowFocus()
                                appState.handleCanvasLayerClick(
                                    id: entry.layer.id,
                                    scope: entry.scope,
                                    commandPressed: NSEvent.modifierFlags.contains(.command),
                                    shiftPressed: true
                                )
                            },
                            onDragBegan: {
                                clearMainWindowFocus()
                                appState.recordUndoSnapshot()
                            },
                            onUpdateFrames: { framesByID, scopesByID in
                                appState.updateScopedLayerFrames(framesByID, scopesByID: scopesByID, persist: false)
                                alignmentGuides = computeAlignmentGuides(
                                    activeIDs: Set(framesByID.keys),
                                    overrideFrames: framesByID,
                                    overrideCrops: [:],
                                    mode: .resizeOrCrop
                                )
                            },
                            onUpdateCrops: { cropsByID, scopesByID in
                                appState.updateScopedLayerCrops(cropsByID, scopesByID: scopesByID, persist: false)
                                alignmentGuides = computeAlignmentGuides(
                                    activeIDs: Set(cropsByID.keys),
                                    overrideFrames: [:],
                                    overrideCrops: cropsByID,
                                    mode: .resizeOrCrop
                                )
                            },
                            onDragEnded: {
                                alignmentGuides = []
                                appState.finishLayerDrag()
                            }
                        )
                    }
                }

                // Alignment-indicator hint lines (solid yellow for canvas center; 50% transparent dashed for peer objects)
                if !alignmentGuides.isEmpty && isCompositeMode {
                    ForEach(alignmentGuides, id: \.self) { guide in
                        alignmentGuideShape(for: guide, in: fitted.size)
                    }
                    .allowsHitTesting(false)
                }
                }
                .coordinateSpace(name: "liveCanvas")
                .frame(width: fitted.width, height: fitted.height)
                .clipped()
                .overlay {
                    if isDropTargeted && isCompositeMode {
                        Rectangle()
                            .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2.5, dash: [8, 4]))
                            .background(Color.accentColor.opacity(0.08))
                            .allowsHitTesting(false)
                    } else if showRecordingFrameHairline {
                        Rectangle()
                            .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
                            .allowsHitTesting(false)
                    }
                }
                .onDrop(
                    of: StudioDropHandler.supportedDropTypes,
                    delegate: CanvasDropDelegate(
                        appState: appState,
                        canvasSize: fitted.size,
                        isEnabled: isCompositeMode,
                        isTargeted: $isDropTargeted
                    )
                )
                .onTapGesture(count: 2) {
                    clearMainWindowFocus()
                    if sourceMode == .camera {
                        FloatingPanelManager.shared.showPanel(id: CamSlammWindowID.cameraSwitcher, appState: appState)
                    }
                }
                .onTapGesture {
                    clearMainWindowFocus()
                    appState.clearLayerSelection()
                }
                .contextMenu {
                    switch sourceMode {
                    case .blank:
                        Button("Set Blank Color...") {
                            showBlankColorSheet = true
                        }
                    case .camera:
                        Button("Show Camera Effects") {
                            FloatingPanelManager.shared.showPanel(id: CamSlammWindowID.cameraEffects, appState: appState)
                        }
                        Button("Show Switcher") {
                            FloatingPanelManager.shared.showPanel(id: CamSlammWindowID.cameraSwitcher, appState: appState)
                        }
                    case .screenShare:
                        Button("Choose different screen or window...") {
                            appState.screenCaptureManager.presentContentPicker()
                        }
                        Button("Stop sharing screen / window", role: .destructive) {
                            appState.stopPrimaryScreenShare()
                        }
                        .disabled(appState.screenCaptureManager.needsSelection)
                    case .videoFile:
                        EmptyView()
                    }
                }
            }
            .frame(width: outer.size.width, height: outer.size.height)
            .sheet(isPresented: $showBlankColorSheet) {
                BlankColorPickerSheet(appState: appState)
            }
        }
    }

    private func fittedAspectRect(in container: CGSize, aspect: CGFloat) -> CGRect {
        guard container.width > 0, container.height > 0 else { return .zero }
        let w = min(container.width, container.height * aspect)
        let h = w / aspect
        return CGRect(x: 0, y: 0, width: w, height: h)
    }

    private func computeAlignmentGuides(
        activeIDs: Set<UUID>,
        overrideFrames: [UUID: CGRect],
        overrideCrops: [UUID: LayerCropInsets],
        mode: AlignmentGuideInteractionMode
    ) -> [AlignmentGuideLine] {
        let visibleLayers =
            appState.activeProfile.globalLayers.filter(\.isVisible) +
            appState.editableScene.layers.filter(\.isVisible)

        var activeRects: [CGRect] = []
        var peerRects: [CGRect] = []
        for item in visibleLayers {
            let frame = overrideFrames[item.id] ?? item.frame
            let crop = overrideCrops[item.id] ?? item.cropInsets
            let visible = crop.visibleCanvasFrame(for: frame)
            if activeIDs.contains(item.id) {
                activeRects.append(visible)
            } else {
                peerRects.append(visible)
            }
        }
        return LayerAlignmentGuideCalculator.guides(
            activeRects: activeRects,
            peerRects: peerRects,
            mode: mode
        )
    }

    @ViewBuilder
    private func alignmentGuideShape(for guide: AlignmentGuideLine, in canvasSize: CGSize) -> some View {
        let isVertical = guide.axis == .vertical
        let pos = isVertical
            ? guide.normalizedPosition * canvasSize.width
            : guide.normalizedPosition * canvasSize.height

        switch guide.style {
        case .canvasCenterSolid:
            if isVertical {
                Rectangle()
                    .fill(Color.yellow.opacity(0.85))
                    .frame(width: 1, height: canvasSize.height)
                    .offset(x: pos)
            } else {
                Rectangle()
                    .fill(Color.yellow.opacity(0.85))
                    .frame(width: canvasSize.width, height: 1)
                    .offset(y: pos)
            }
        case .peerDashed:
            Path { path in
                if isVertical {
                    path.move(to: CGPoint(x: pos, y: 0))
                    path.addLine(to: CGPoint(x: pos, y: canvasSize.height))
                } else {
                    path.move(to: CGPoint(x: 0, y: pos))
                    path.addLine(to: CGPoint(x: canvasSize.width, y: pos))
                }
            }
            .stroke(
                Color.yellow.opacity(0.5),
                style: StrokeStyle(lineWidth: 1, dash: [6, 4])
            )
            .frame(width: canvasSize.width, height: canvasSize.height)
        }
    }

    private func clearMainWindowFocus() {
        NSApp.keyWindow?.makeFirstResponder(nil)
    }
}

private struct BlankColorPickerSheet: View {
    @Bindable var appState: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var initialHex: String = "#000000"
    @State private var selectedColor: Color = .black
    @State private var currentHex: String = "#000000"

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "paintpalette")
                    .font(.title3)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Set Blank Color")
                        .font(.headline)
                    Text("Choose an opaque background color for Blank mode.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            Divider()

            HStack(spacing: 14) {
                RoundedRectangle(cornerRadius: 8)
                    .fill(selectedColor)
                    .frame(width: 72, height: 48)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(Color.secondary.opacity(0.4), lineWidth: 1)
                    )

                VStack(alignment: .leading, spacing: 6) {
                    ColorPicker(
                        "Blank Color:",
                        selection: Binding(
                            get: { selectedColor },
                            set: { newColor in
                                let ns = NSColor(newColor).usingColorSpace(.sRGB) ?? .black
                                let opaque = NSColor(
                                    srgbRed: ns.redComponent,
                                    green: ns.greenComponent,
                                    blue: ns.blueComponent,
                                    alpha: 1.0
                                )
                                let hex = AppState.normalizedOpaqueHex(TextLayerRenderer.hexString(from: opaque))
                                selectedColor = Color(nsColor: opaque)
                                currentHex = hex
                                appState.setBlankColorHex(hex, recordUndo: false)
                            }
                        ),
                        supportsOpacity: false
                    )
                    Text(currentHex)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button("Color Picker...") {
                    openStandardColorPanel()
                }
                .controlSize(.small)
            }

            Divider()

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) {
                    appState.setBlankColorHex(initialHex, recordUndo: false)
                    NSColorPanel.shared.close()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button("OK") {
                    // Revert briefly so recordUndoSnapshot captures the pre-edit color, then commit
                    let finalHex = currentHex
                    appState.setBlankColorHex(initialHex, recordUndo: false)
                    appState.setBlankColorHex(finalHex, recordUndo: true)
                    NSColorPanel.shared.close()
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(18)
        .frame(width: 380)
        .onAppear {
            let startHex = AppState.normalizedOpaqueHex(appState.editableScene.blankColorHex)
            initialHex = startHex
            currentHex = startHex
            let ns = TextLayerRenderer.parseHexColor(startHex) ?? .black
            selectedColor = Color(nsColor: ns)
            openStandardColorPanel()
        }
        .onDisappear {
            NSColorPanel.shared.showsAlpha = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSColorPanel.colorDidChangeNotification)) { _ in
            let ns = NSColorPanel.shared.color.usingColorSpace(.sRGB) ?? .black
            let opaque = NSColor(
                srgbRed: ns.redComponent,
                green: ns.greenComponent,
                blue: ns.blueComponent,
                alpha: 1.0
            )
            let hex = AppState.normalizedOpaqueHex(TextLayerRenderer.hexString(from: opaque))
            if hex != currentHex {
                selectedColor = Color(nsColor: opaque)
                currentHex = hex
                appState.setBlankColorHex(hex, recordUndo: false)
            }
        }
    }

    private func openStandardColorPanel() {
        let panel = NSColorPanel.shared
        panel.showsAlpha = false
        if let ns = TextLayerRenderer.parseHexColor(currentHex) {
            panel.color = ns
        }
        panel.orderFront(nil)
    }
}

private struct CanvasDropDelegate: DropDelegate {
    let appState: AppState
    let canvasSize: CGSize
    let isEnabled: Bool
    @Binding var isTargeted: Bool

    func validateDrop(info: DropInfo) -> Bool {
        isEnabled && info.hasItemsConforming(to: StudioDropHandler.supportedDropTypes)
    }

    func dropEntered(info: DropInfo) {
        if isEnabled {
            isTargeted = true
        }
    }

    func dropExited(info: DropInfo) {
        isTargeted = false
    }

    func performDrop(info: DropInfo) -> Bool {
        isTargeted = false
        guard isEnabled else { return false }

        let normX = max(0, min(1, info.location.x / max(1, canvasSize.width)))
        let normY = max(0, min(1, info.location.y / max(1, canvasSize.height)))
        let dropCenter = CGPoint(x: normX, y: normY)
        let providers = info.itemProviders(for: StudioDropHandler.supportedDropTypes)

        return StudioDropHandler.handleDrop(
            providers: providers,
            onCameraID: { deviceID in
                let size = CGSize(width: 0.26, height: 0.28)
                let frame = CGRect(
                    x: max(0, min(1.0 - size.width, dropCenter.x - size.width * 0.5)),
                    y: max(0, min(1.0 - size.height, dropCenter.y - size.height * 0.5)),
                    width: size.width,
                    height: size.height
                )
                appState.addCameraPiPOverlay(deviceID: deviceID, scope: .scene, frame: frame)
            },
            onFileURLs: { urls in
                appState.addDroppedMediaFiles(urls: urls, scope: .scene, dropCenter: dropCenter)
            }
        )
    }
}

// MARK: - 8-Anchor Layer Resize Geometry (Corners + Edges with Shift & Option Constraints)

public enum LayerResizeAnchor: CaseIterable, Sendable {
    case topLeft, topRight, bottomLeft, bottomRight
    case top, bottom, left, right

    public var horizontalSign: CGFloat {
        switch self {
        case .topLeft, .bottomLeft, .left: return -1
        case .topRight, .bottomRight, .right: return 1
        case .top, .bottom: return 0
        }
    }

    public var verticalSign: CGFloat {
        switch self {
        case .topLeft, .topRight, .top: return -1
        case .bottomLeft, .bottomRight, .bottom: return 1
        case .left, .right: return 0
        }
    }

    public var isCorner: Bool {
        horizontalSign != 0 && verticalSign != 0
    }
}

public enum LayerResizeMath {
    public static let minimumNormalizedSize: CGFloat = 0.05

    /// Computes a new normalized (0...1) layer frame given a drag translation in canvas points.
    /// - `lockAspectRatio` (Shift): preserves the layer's visual pixel aspect ratio from `startFrame`.
    /// - `fromCenter` (Option): scales symmetrically around `startFrame`'s center point.
    public static func resizedFrame(
        startFrame: CGRect,
        translation: CGSize,
        canvasSize: CGSize,
        anchor: LayerResizeAnchor,
        lockAspectRatio: Bool,
        fromCenter: Bool
    ) -> CGRect {
        let canvasW = max(1, canvasSize.width)
        let canvasH = max(1, canvasSize.height)

        let startPx = CGRect(
            x: startFrame.minX * canvasW,
            y: startFrame.minY * canvasH,
            width: max(1, startFrame.width * canvasW),
            height: max(1, startFrame.height * canvasH)
        )
        let minW = minimumNormalizedSize * canvasW
        let minH = minimumNormalizedSize * canvasH
        let aspect = startPx.width / max(1, startPx.height)

        let hSign = anchor.horizontalSign
        let vSign = anchor.verticalSign
        let multiplier: CGFloat = fromCenter ? 2.0 : 1.0

        var newW = startPx.width + (hSign * translation.width * multiplier)
        var newH = startPx.height + (vSign * translation.height * multiplier)

        if lockAspectRatio {
            if anchor.isCorner {
                let scaleW = newW / startPx.width
                let scaleH = newH / startPx.height
                let relDeltaW = abs(translation.width) / startPx.width
                let relDeltaH = abs(translation.height) / startPx.height
                let chosenScale = relDeltaW >= relDeltaH ? scaleW : scaleH
                let minScale = max(minW / startPx.width, minH / startPx.height)
                let clampedScale = max(minScale, chosenScale)
                newW = startPx.width * clampedScale
                newH = startPx.height * clampedScale
            } else if hSign != 0 {
                newW = max(minW, newW)
                newH = newW / aspect
                if newH < minH {
                    newH = minH
                    newW = newH * aspect
                }
            } else if vSign != 0 {
                newH = max(minH, newH)
                newW = newH * aspect
                if newW < minW {
                    newW = minW
                    newH = newW / aspect
                }
            }
        } else {
            newW = max(minW, newW)
            newH = max(minH, newH)
        }

        var newX: CGFloat
        var newY: CGFloat

        if fromCenter {
            newX = startPx.midX - newW * 0.5
            newY = startPx.midY - newH * 0.5
        } else {
            if hSign < 0 {
                newX = startPx.maxX - newW
            } else if hSign > 0 {
                newX = startPx.minX
            } else {
                newX = startPx.midX - newW * 0.5
            }

            if vSign < 0 {
                newY = startPx.maxY - newH
            } else if vSign > 0 {
                newY = startPx.minY
            } else {
                newY = startPx.midY - newH * 0.5
            }
        }

        let maxNorm = CGFloat(LayerGeometryMath.maxCanvasExtentMultiplier)
        let normW = max(minimumNormalizedSize, min(maxNorm, newW / canvasW))
        let normH = max(minimumNormalizedSize, min(maxNorm, newH / canvasH))
        let normX = max(-maxNorm, min(maxNorm, newX / canvasW))
        let normY = max(-maxNorm, min(maxNorm, newY / canvasH))

        return CGRect(x: normX, y: normY, width: normW, height: normH)
    }

    /// Applies the same canvas-space handle/edge drag translation to every selected layer frame.
    public static func resizedFrames(
        startFrames: [UUID: CGRect],
        translation: CGSize,
        canvasSize: CGSize,
        anchor: LayerResizeAnchor,
        lockAspectRatio: Bool,
        fromCenter: Bool
    ) -> [UUID: CGRect] {
        var result: [UUID: CGRect] = [:]
        result.reserveCapacity(startFrames.count)
        for (id, startFrame) in startFrames {
            result[id] = resizedFrame(
                startFrame: startFrame,
                translation: translation,
                canvasSize: canvasSize,
                anchor: anchor,
                lockAspectRatio: lockAspectRatio,
                fromCenter: fromCenter
            )
        }
        return result
    }
}

// MARK: - Alignment-Indicator Hint Lines (Canvas Center Solid + Peer Center/Edge 50% Dashed)

public enum AlignmentGuideAxis: String, Sendable, Hashable {
    case vertical
    case horizontal
}

public enum AlignmentGuideStyle: String, Sendable, Hashable {
    case canvasCenterSolid
    case peerDashed
}

public struct AlignmentGuideLine: Equatable, Hashable, Sendable {
    public let axis: AlignmentGuideAxis
    public let normalizedPosition: CGFloat
    public let style: AlignmentGuideStyle

    public init(axis: AlignmentGuideAxis, normalizedPosition: CGFloat, style: AlignmentGuideStyle) {
        self.axis = axis
        self.normalizedPosition = normalizedPosition
        self.style = style
    }
}

public enum AlignmentGuideInteractionMode: Sendable {
    case drag
    case resizeOrCrop
}

public enum LayerAlignmentGuideCalculator {
    public static let defaultMatchThreshold: CGFloat = 0.008
    private static let deduplicationTolerance: CGFloat = 0.002

    /// Computes alignment-indicator hint lines for one or more active (cropped) layer rects
    /// against both the recordable canvas center (`0.5`, solid) and all visible peer layers'
    /// cropped rects (50% transparent dashed):
    /// - `.drag`: solid canvas-center lines + dashed peer center matches.
    /// - `.resizeOrCrop`: solid canvas-center lines + dashed peer center AND peer edge matches
    ///   across all actively resized/cropped objects.
    public static func guides(
        activeRects: [CGRect],
        peerRects: [CGRect],
        mode: AlignmentGuideInteractionMode,
        threshold: CGFloat = defaultMatchThreshold
    ) -> [AlignmentGuideLine] {
        var solidLines: [AlignmentGuideLine] = []
        var dashedLines: [AlignmentGuideLine] = []

        func appendUnique(_ candidate: AlignmentGuideLine, to list: inout [AlignmentGuideLine]) {
            guard candidate.normalizedPosition >= 0.0, candidate.normalizedPosition <= 1.0 else { return }
            if !list.contains(where: {
                $0.axis == candidate.axis &&
                abs($0.normalizedPosition - candidate.normalizedPosition) <= deduplicationTolerance
            }) {
                list.append(candidate)
            }
        }

        for active in activeRects {
            // 1. Canvas center alignment (solid line at 0.5)
            if abs(active.midX - 0.5) <= threshold {
                appendUnique(
                    AlignmentGuideLine(axis: .vertical, normalizedPosition: 0.5, style: .canvasCenterSolid),
                    to: &solidLines
                )
            }
            if abs(active.midY - 0.5) <= threshold {
                appendUnique(
                    AlignmentGuideLine(axis: .horizontal, normalizedPosition: 0.5, style: .canvasCenterSolid),
                    to: &solidLines
                )
            }

            // 2. Peer object alignments (50% transparent dashed lines)
            for peer in peerRects {
                // Matched centers (both drag and resize/crop)
                if abs(active.midX - peer.midX) <= threshold {
                    appendUnique(
                        AlignmentGuideLine(axis: .vertical, normalizedPosition: peer.midX, style: .peerDashed),
                        to: &dashedLines
                    )
                }
                if abs(active.midY - peer.midY) <= threshold {
                    appendUnique(
                        AlignmentGuideLine(axis: .horizontal, normalizedPosition: peer.midY, style: .peerDashed),
                        to: &dashedLines
                    )
                }

                // Matched edges (and edge-to-center / center-to-edge) while resizing or cropping
                if mode == .resizeOrCrop {
                    let activeVerticalTargets = [active.minX, active.maxX]
                    let peerVerticalTargets = [peer.minX, peer.midX, peer.maxX]
                    for aX in activeVerticalTargets {
                        for pX in peerVerticalTargets where abs(aX - pX) <= threshold {
                            appendUnique(
                                AlignmentGuideLine(axis: .vertical, normalizedPosition: pX, style: .peerDashed),
                                to: &dashedLines
                            )
                        }
                    }

                    let activeHorizontalTargets = [active.minY, active.maxY]
                    let peerHorizontalTargets = [peer.minY, peer.midY, peer.maxY]
                    for aY in activeHorizontalTargets {
                        for pY in peerHorizontalTargets where abs(aY - pY) <= threshold {
                            appendUnique(
                                AlignmentGuideLine(axis: .horizontal, normalizedPosition: pY, style: .peerDashed),
                                to: &dashedLines
                            )
                        }
                    }
                }
            }
        }

        // Avoid stacking a dashed peer line directly on top of an active solid canvas-center line
        let filteredDashed = dashedLines.filter { dashed in
            !solidLines.contains(where: {
                $0.axis == dashed.axis &&
                abs($0.normalizedPosition - dashed.normalizedPosition) <= deduplicationTolerance
            })
        }
        return solidLines + filteredDashed
    }
}

public enum LayerCropMath {
    /// Computes updated normalized `LayerCropInsets` for a corner or edge drag translation in canvas points.
    /// Inward drag increases crop inset; outward drag reveals cropped area back to 0.
    public static func croppedInsets(
        startCrop: LayerCropInsets,
        startFrame: CGRect,
        translation: CGSize,
        canvasSize: CGSize,
        anchor: LayerResizeAnchor
    ) -> LayerCropInsets {
        let layerW = max(1, startFrame.width * max(1, canvasSize.width))
        let layerH = max(1, startFrame.height * max(1, canvasSize.height))
        let dxNorm = translation.width / layerW
        let dyNorm = translation.height / layerH

        var c = startCrop.clamped()
        let maxSum = LayerCropInsets.maxSingleInset

        if anchor.horizontalSign < 0 {
            let maxLeft = max(0, maxSum - c.right)
            c.left = max(0, min(maxLeft, c.left + dxNorm))
        } else if anchor.horizontalSign > 0 {
            let maxRight = max(0, maxSum - c.left)
            c.right = max(0, min(maxRight, c.right - dxNorm))
        }

        if anchor.verticalSign < 0 {
            let maxTop = max(0, maxSum - c.bottom)
            c.top = max(0, min(maxTop, c.top + dyNorm))
        } else if anchor.verticalSign > 0 {
            let maxBottom = max(0, maxSum - c.top)
            c.bottom = max(0, min(maxBottom, c.bottom - dyNorm))
        }

        return c.clamped()
    }

    /// Applies the same canvas-space crop drag translation to every selected layer.
    public static func croppedInsetsMap(
        startCrops: [UUID: LayerCropInsets],
        startFrames: [UUID: CGRect],
        translation: CGSize,
        canvasSize: CGSize,
        anchor: LayerResizeAnchor
    ) -> [UUID: LayerCropInsets] {
        var result: [UUID: LayerCropInsets] = [:]
        result.reserveCapacity(startCrops.count)
        for (id, startCrop) in startCrops {
            guard let startFrame = startFrames[id] else { continue }
            result[id] = croppedInsets(
                startCrop: startCrop,
                startFrame: startFrame,
                translation: translation,
                canvasSize: canvasSize,
                anchor: anchor
            )
        }
        return result
    }
}

/// Pass 1: Renders a layer's outline, body drag (multi-select aware), tap/double-tap, and context menu.
private struct OverlayBodyBox: View {
    @Bindable var appState: AppState
    let layer: VideoLayer
    let scope: OverlayScope
    let canvasSize: CGSize
    let isSelected: Bool
    let isCropping: Bool
    let onSelect: () -> Void
    let onSelectForDrag: () -> Void
    let onDragBegan: () -> Void
    let onUpdateFrames: ([UUID: CGRect], [UUID: OverlayScope]) -> Void
    let onDragEnded: () -> Void

    @State private var dragStartFramesByID: [UUID: CGRect]? = nil
    @State private var dragStartScopesByID: [UUID: OverlayScope] = [:]

    var body: some View {
        let fullRect = CGRect(
            x: layer.frame.minX * canvasSize.width,
            y: layer.frame.minY * canvasSize.height,
            width: max(24, layer.frame.width * canvasSize.width),
            height: max(24, layer.frame.height * canvasSize.height)
        )
        let visibleNorm = layer.cropInsets.visibleCanvasFrame(for: layer.frame)
        let rect = CGRect(
            x: visibleNorm.minX * canvasSize.width,
            y: visibleNorm.minY * canvasSize.height,
            width: max(16, visibleNorm.width * canvasSize.width),
            height: max(16, visibleNorm.height * canvasSize.height)
        )

        ZStack(alignment: .topLeading) {
            // Ghost dashed outline of the full uncropped layer bounds while in Crop Mode
            if isCropping && !layer.cropInsets.isZero {
                Rectangle()
                    .strokeBorder(Color.white.opacity(0.45), style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
                    .frame(width: fullRect.width, height: fullRect.height)
                    .offset(x: fullRect.minX - rect.minX, y: fullRect.minY - rect.minY)
                    .allowsHitTesting(false)
            }

            // Main draggable body (sits on the visible cropped rect)
            Rectangle()
                .fill(Color.clear)
                .contentShape(Rectangle())
                .overlay(
                    Rectangle()
                        .strokeBorder(
                            isCropping
                                ? Color.yellow
                                : (isSelected ? (layer.isLocked ? Color.orange : Color.green) : Color.white.opacity(0.25)),
                            style: StrokeStyle(
                                lineWidth: (isCropping || isSelected) ? 2 : 1,
                                dash: (isCropping || (isSelected && !layer.isLocked)) ? [] : [4, 4]
                            )
                        )
                )
                .gesture(
                    DragGesture(minimumDistance: 2, coordinateSpace: .named("liveCanvas"))
                        .onChanged { value in
                            // Option-clicking an object on the canvas must NOT select or drag it.
                            if dragStartFramesByID == nil && NSEvent.modifierFlags.contains(.option) {
                                return
                            }
                            guard !layer.isLocked else {
                                onSelect()
                                return
                            }
                            if dragStartFramesByID == nil {
                                onSelectForDrag()
                                onDragBegan()
                                let snapshot = captureUnlockedStartFrames()
                                dragStartFramesByID = snapshot.frames
                                dragStartScopesByID = snapshot.scopes
                            }
                            guard let startFrames = dragStartFramesByID,
                                  let primaryStart = startFrames[layer.id] else { return }

                            let maxNorm = CGFloat(LayerGeometryMath.maxCanvasExtentMultiplier)
                            let dx = value.translation.width / max(1, canvasSize.width)
                            let dy = value.translation.height / max(1, canvasSize.height)
                            var newX = max(-maxNorm, min(maxNorm, primaryStart.origin.x + dx))
                            var newY = max(-maxNorm, min(maxNorm, primaryStart.origin.y + dy))

                            // Snap primary layer's visible (cropped) center to canvas center within 1.5% threshold
                            let snapThreshold: CGFloat = 0.015
                            let candidateFrame = CGRect(x: newX, y: newY, width: primaryStart.width, height: primaryStart.height)
                            let visibleCandidate = layer.cropInsets.visibleCanvasFrame(for: candidateFrame)
                            if abs(visibleCandidate.midX - 0.5) < snapThreshold {
                                newX += (0.5 - visibleCandidate.midX)
                            }
                            if abs(visibleCandidate.midY - 0.5) < snapThreshold {
                                newY += (0.5 - visibleCandidate.midY)
                            }

                            let appliedDX = newX - primaryStart.origin.x
                            let appliedDY = newY - primaryStart.origin.y

                            var updatedFrames: [UUID: CGRect] = [:]
                            updatedFrames.reserveCapacity(startFrames.count)
                            for (id, start) in startFrames {
                                let movedX = max(-maxNorm, min(maxNorm, start.origin.x + appliedDX))
                                let movedY = max(-maxNorm, min(maxNorm, start.origin.y + appliedDY))
                                updatedFrames[id] = CGRect(x: movedX, y: movedY, width: start.width, height: start.height)
                            }
                            onUpdateFrames(updatedFrames, dragStartScopesByID)
                        }
                        .onEnded { _ in
                            guard dragStartFramesByID != nil, !layer.isLocked else { return }
                            dragStartFramesByID = nil
                            dragStartScopesByID = [:]
                            onDragEnded()
                        }
                )
                .onTapGesture(count: 2) {
                    NSApp.keyWindow?.makeFirstResponder(nil)
                    if NSEvent.modifierFlags.contains(.option) {
                        if layer.actionConfig.triggerOnOptionClick {
                            appState.executeLayerAction(for: layer.id, scope: scope)
                        }
                        return
                    }
                    if appState.selectedLayerIDs.count > 1 && appState.isLayerSelected(layer.id, scope: scope) {
                        FloatingPanelManager.shared.showPanel(id: CamSlammWindowID.overlays, appState: appState)
                    } else if FloatingPanelManager.hasObjectSettings(for: layer.sourceType) {
                        ensureLayerSelected()
                        FloatingPanelManager.shared.openObjectSettings(for: layer, scope: scope, appState: appState)
                    } else {
                        appState.handleLayerDoubleClick(id: layer.id, scope: scope)
                        if appState.editableScene.sourceMode == .videoFile {
                            FloatingPanelManager.shared.showPanel(id: CamSlammWindowID.overlays, appState: appState)
                        }
                    }
                }
                .onTapGesture {
                    NSApp.keyWindow?.makeFirstResponder(nil)
                    if NSEvent.modifierFlags.contains(.option) {
                        // Option-clicking does NOT select the object; triggers configured Option-Click action if enabled.
                        if layer.actionConfig.triggerOnOptionClick {
                            appState.executeLayerAction(for: layer.id, scope: scope)
                        }
                        return
                    }
                    onSelect()
                }
                .contextMenu {
                    let isMultiSelected = isSelected && appState.selectedLayerIDs.count > 1
                    let isSingleSelection = !isMultiSelected
                    let layerNoun = isMultiSelected ? "Layers" : "Layer"

                    Button("Edit Layer") {
                        ensureLayerSelected()
                        FloatingPanelManager.shared.showPanel(id: CamSlammWindowID.overlays, appState: appState)
                    }
                    .keyboardShortcut("]", modifiers: [.option, .command])

                    if isSingleSelection && FloatingPanelManager.hasObjectSettings(for: layer.sourceType) {
                        Button("Edit Settings") {
                            ensureLayerSelected()
                            FloatingPanelManager.shared.openObjectSettings(for: layer, scope: scope, appState: appState)
                        }
                    }

                    Divider()

                    Button("Edit Size") {
                        ensureLayerSelected()
                        FloatingPanelManager.shared.showPanel(id: CamSlammWindowID.sizeSettings, appState: appState)
                    }
                    .disabled(layer.isLocked)

                    if isCropping {
                        Button("Finish Crop") {
                            appState.exitCropMode(commit: true)
                        }
                        .keyboardShortcut(.return, modifiers: [])

                        Button("Revert Crop") {
                            appState.revertCropMode()
                        }
                        .keyboardShortcut(.escape, modifiers: [])
                        Divider()
                    } else {
                        Button("Edit Crop") {
                            ensureLayerSelected()
                            appState.beginCropMode(for: layer.id, scope: scope)
                        }
                        .disabled(layer.isLocked)
                        Divider()
                    }

                    Button("Cut") {
                        ensureLayerSelected()
                        appState.cutSelectedOverlay()
                    }
                    .keyboardShortcut("x", modifiers: [.command])
                    .disabled(layer.isLocked)

                    Button("Copy") {
                        ensureLayerSelected()
                        appState.copySelectedOverlay()
                    }
                    .keyboardShortcut("c", modifiers: [.command])

                    Button("Paste") {
                        appState.pasteAsOverlay()
                    }
                    .keyboardShortcut("v", modifiers: [.command])
                    .disabled(!appState.hasCopiedOverlay)

                    Button("Duplicate") {
                        ensureLayerSelected()
                        appState.duplicateSelectedLayer()
                    }
                    .keyboardShortcut("d", modifiers: [.command])

                    Divider()

                    Button("Send \(layerNoun) to Front") {
                        if isMultiSelected {
                            appState.sendSelectedLayersToFront()
                        } else {
                            ensureLayerSelected()
                            appState.sendLayerToFront(id: layer.id, scope: scope)
                        }
                    }
                    .keyboardShortcut("[", modifiers: [.shift, .command])

                    Button("Send \(layerNoun) to Back") {
                        if isMultiSelected {
                            appState.sendSelectedLayersToBack()
                        } else {
                            ensureLayerSelected()
                            appState.sendLayerToBack(id: layer.id, scope: scope)
                        }
                    }
                    .keyboardShortcut("]", modifiers: [.shift, .command])

                    Button("Move \(layerNoun) Up") {
                        if isMultiSelected {
                            appState.moveSelectedLayersUp()
                        } else {
                            ensureLayerSelected()
                            appState.moveLayerUp(id: layer.id, scope: scope)
                        }
                    }
                    .keyboardShortcut("[", modifiers: [.command])

                    Button("Move \(layerNoun) Down") {
                        if isMultiSelected {
                            appState.moveSelectedLayersDown()
                        } else {
                            ensureLayerSelected()
                            appState.moveLayerDown(id: layer.id, scope: scope)
                        }
                    }
                    .keyboardShortcut("]", modifiers: [.command])

                    Divider()

                    Button(layer.isLocked ? "Unlock" : "Lock") {
                        appState.toggleLayerLock(id: layer.id, scope: scope)
                    }

                    Button("Hide \(layerNoun)") {
                        if isMultiSelected {
                            appState.hideSelectedLayers()
                        } else {
                            appState.hideLayers(ids: [layer.id], scope: scope)
                        }
                    }
                    .keyboardShortcut("h", modifiers: [.shift, .command])

                    Divider()

                    Button("Delete", role: .destructive) {
                        if isSelected {
                            appState.deleteSelectedLayer()
                        } else {
                            appState.deleteLayers(ids: [layer.id], scope: scope)
                        }
                    }
                    .keyboardShortcut(.deleteForward, modifiers: [])
                    .disabled(
                        isSelected
                            ? !appState.selectedLayersInDisplayOrder.contains(where: { !$0.isLocked })
                            : layer.isLocked
                    )
                }
        }
        .overlay {
            if let missing = appState.mediaLinkHealth.missingLayersByID[layer.id] {
                VStack(spacing: 6) {
                    Text(missing.warningMessage)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.white)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                    Button(missing.kind.locateButtonTitle) {
                        appState.locateMissingLayerMedia(layerID: layer.id, scope: scope)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color.black.opacity(0.82))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(Color.orange.opacity(0.85), lineWidth: 1)
                )
                .padding(6)
            }
        }
        .frame(width: rect.width, height: rect.height)
        .offset(x: rect.minX, y: rect.minY)
    }

    private func captureUnlockedStartFrames() -> (frames: [UUID: CGRect], scopes: [UUID: OverlayScope]) {
        var frames: [UUID: CGRect] = [layer.id: layer.frame]
        var scopes: [UUID: OverlayScope] = [layer.id: scope]
        if appState.isLayerSelected(layer.id, scope: scope) {
            for item in appState.selectedScopedLayersInDisplayOrder where !item.layer.isLocked {
                frames[item.layer.id] = item.layer.frame
                scopes[item.layer.id] = item.scope
            }
        }
        return (frames, scopes)
    }

    private func ensureLayerSelected() {
        if !appState.isLayerSelected(layer.id, scope: scope) {
            appState.setLayerSelection(ids: [layer.id], primaryID: layer.id, anchorID: layer.id, scope: scope)
        }
    }
}

/// Pass 2: Renders selection handles, edge resize zones, and crop brackets ABOVE all object bodies
/// so handles and edges always take priority over intersecting objects when Shift is not held.
/// Supports synchronized multi-object resizing and cropping across all selected unlocked layers.
private struct OverlaySelectionHandlesView: View {
    @Bindable var appState: AppState
    let layer: VideoLayer
    let scope: OverlayScope
    let canvasSize: CGSize
    let isSelected: Bool
    let isCropping: Bool
    let onShiftToggle: () -> Void
    let onDragBegan: () -> Void
    let onUpdateFrames: ([UUID: CGRect], [UUID: OverlayScope]) -> Void
    let onUpdateCrops: ([UUID: LayerCropInsets], [UUID: OverlayScope]) -> Void
    let onDragEnded: () -> Void

    @State private var resizeStartFramesByID: [UUID: CGRect]? = nil
    @State private var cropStartInsetsByID: [UUID: LayerCropInsets]? = nil
    @State private var cropStartFramesByID: [UUID: CGRect]? = nil
    @State private var targetScopesByID: [UUID: OverlayScope] = [:]
    @State private var isDirectModifierCropDrag: Bool = false

    /// 10% smaller than the original 12pt corner handles.
    private let handleVisualSize: CGFloat = 10.8
    private let handleHitSize: CGFloat = 18.0
    private let edgeHitThickness: CGFloat = 10.0

    var body: some View {
        let visibleNorm = layer.cropInsets.visibleCanvasFrame(for: layer.frame)
        let rect = CGRect(
            x: visibleNorm.minX * canvasSize.width,
            y: visibleNorm.minY * canvasSize.height,
            width: max(16, visibleNorm.width * canvasSize.width),
            height: max(16, visibleNorm.height * canvasSize.height)
        )

        ZStack(alignment: .topLeading) {
            // Crop Mode handles: L-shaped edge-rectangle corners + long rectangle edge bars
            if isCropping && !layer.isLocked {
                let innerW = max(12, rect.width - handleHitSize)
                let innerH = max(12, rect.height - handleHitSize)

                cropEdgeHandle(anchor: .top, hitWidth: innerW, hitHeight: handleHitSize)
                    .position(x: rect.width * 0.5, y: 0)

                cropEdgeHandle(anchor: .bottom, hitWidth: innerW, hitHeight: handleHitSize)
                    .position(x: rect.width * 0.5, y: rect.height)

                cropEdgeHandle(anchor: .left, hitWidth: handleHitSize, hitHeight: innerH)
                    .position(x: 0, y: rect.height * 0.5)

                cropEdgeHandle(anchor: .right, hitWidth: handleHitSize, hitHeight: innerH)
                    .position(x: rect.width, y: rect.height * 0.5)

                cropCornerHandle(anchor: .topLeft)
                    .position(x: 0, y: 0)

                cropCornerHandle(anchor: .topRight)
                    .position(x: rect.width, y: 0)

                cropCornerHandle(anchor: .bottomLeft)
                    .position(x: 0, y: rect.height)

                cropCornerHandle(anchor: .bottomRight)
                    .position(x: rect.width, y: rect.height)

            // Normal selection handles (with ⌘⌥-drag instant crop support)
            } else if isSelected && !layer.isLocked {
                let innerW = max(8, rect.width - handleHitSize)
                let innerH = max(8, rect.height - handleHitSize)

                edgeResizeZone(anchor: .top, width: innerW, height: edgeHitThickness)
                    .position(x: rect.width * 0.5, y: 0)

                edgeResizeZone(anchor: .bottom, width: innerW, height: edgeHitThickness)
                    .position(x: rect.width * 0.5, y: rect.height)

                edgeResizeZone(anchor: .left, width: edgeHitThickness, height: innerH)
                    .position(x: 0, y: rect.height * 0.5)

                edgeResizeZone(anchor: .right, width: edgeHitThickness, height: innerH)
                    .position(x: rect.width, y: rect.height * 0.5)

                // All 4 corner handles (solid green for Current Scene; green hollow filled with black for All Scenes)
                cornerHandle(anchor: .topLeft)
                    .position(x: 0, y: 0)

                cornerHandle(anchor: .topRight)
                    .position(x: rect.width, y: 0)

                cornerHandle(anchor: .bottomLeft)
                    .position(x: 0, y: rect.height)

                cornerHandle(anchor: .bottomRight)
                    .position(x: rect.width, y: rect.height)
            } else if isSelected && layer.isLocked {
                Image(systemName: "lock.fill")
                    .font(.caption2)
                    .foregroundStyle(.white)
                    .padding(4)
                    .background(Color.orange, in: Circle())
                    .position(x: rect.width, y: rect.height)
                    .allowsHitTesting(false)
            }
        }
        .frame(width: rect.width, height: rect.height)
        .offset(x: rect.minX, y: rect.minY)
    }

    private func captureUnlockedTargets() -> (frames: [UUID: CGRect], crops: [UUID: LayerCropInsets], scopes: [UUID: OverlayScope]) {
        var frames: [UUID: CGRect] = [layer.id: layer.frame]
        var crops: [UUID: LayerCropInsets] = [layer.id: layer.cropInsets]
        var scopes: [UUID: OverlayScope] = [layer.id: scope]
        if appState.isLayerSelected(layer.id, scope: scope) {
            for item in appState.selectedScopedLayersInDisplayOrder where !item.layer.isLocked {
                frames[item.layer.id] = item.layer.frame
                crops[item.layer.id] = item.layer.cropInsets
                scopes[item.layer.id] = item.scope
            }
        }
        return (frames, crops, scopes)
    }

    private func cornerHandle(anchor: LayerResizeAnchor) -> some View {
        ZStack {
            Color.clear
                .frame(width: handleHitSize, height: handleHitSize)
                .contentShape(Rectangle())
            if scope == .global {
                // Show in All Scenes: green hollow circle filled with black
                Circle()
                    .fill(Color.black)
                    .frame(width: handleVisualSize, height: handleVisualSize)
                    .overlay(Circle().stroke(Color.green, lineWidth: 2.0))
            } else {
                // Show in Current Scene: solid green circle
                Circle()
                    .fill(Color.green)
                    .frame(width: handleVisualSize, height: handleVisualSize)
                    .overlay(Circle().stroke(Color.white, lineWidth: 1.25))
            }
        }
        .onTapGesture {
            if NSEvent.modifierFlags.contains(.shift) {
                onShiftToggle()
            } else {
                NSApp.keyWindow?.makeFirstResponder(nil)
            }
        }
        .gesture(resizeOrDirectCropGesture(for: anchor))
    }

    private func edgeResizeZone(anchor: LayerResizeAnchor, width: CGFloat, height: CGFloat) -> some View {
        Color.clear
            .frame(width: width, height: height)
            .contentShape(Rectangle())
            .onTapGesture {
                if NSEvent.modifierFlags.contains(.shift) {
                    onShiftToggle()
                } else {
                    NSApp.keyWindow?.makeFirstResponder(nil)
                }
            }
            .gesture(resizeOrDirectCropGesture(for: anchor))
    }

    /// L-shaped edge-rectangle corner bracket for Crop Mode.
    private func cropCornerHandle(anchor: LayerResizeAnchor) -> some View {
        let armLen: CGFloat = 14
        let armThick: CGFloat = 4
        let hOffset: CGFloat = anchor.horizontalSign < 0 ? (armLen * 0.5 - armThick * 0.5) : -(armLen * 0.5 - armThick * 0.5)
        let vOffset: CGFloat = anchor.verticalSign < 0 ? (armLen * 0.5 - armThick * 0.5) : -(armLen * 0.5 - armThick * 0.5)

        return ZStack {
            Color.clear
                .frame(width: handleHitSize + 6, height: handleHitSize + 6)
                .contentShape(Rectangle())

            // Horizontal bar of corner bracket
            RoundedRectangle(cornerRadius: 1)
                .fill(Color.white)
                .overlay(RoundedRectangle(cornerRadius: 1).stroke(Color.black.opacity(0.75), lineWidth: 0.75))
                .frame(width: armLen, height: armThick)
                .offset(x: hOffset, y: 0)

            // Vertical bar of corner bracket
            RoundedRectangle(cornerRadius: 1)
                .fill(Color.white)
                .overlay(RoundedRectangle(cornerRadius: 1).stroke(Color.black.opacity(0.75), lineWidth: 0.75))
                .frame(width: armThick, height: armLen)
                .offset(x: 0, y: vOffset)
        }
        .gesture(cropGesture(for: anchor))
    }

    /// Long rectangle edge bar for Crop Mode.
    private func cropEdgeHandle(anchor: LayerResizeAnchor, hitWidth: CGFloat, hitHeight: CGFloat) -> some View {
        let isHorizontalEdge = (anchor == .top || anchor == .bottom)
        let barW: CGFloat = isHorizontalEdge ? min(26, max(12, hitWidth * 0.55)) : 4.5
        let barH: CGFloat = isHorizontalEdge ? 4.5 : min(26, max(12, hitHeight * 0.55))

        return ZStack {
            Color.clear
                .frame(width: hitWidth, height: hitHeight)
                .contentShape(Rectangle())
            RoundedRectangle(cornerRadius: 1.5)
                .fill(Color.white)
                .overlay(RoundedRectangle(cornerRadius: 1.5).stroke(Color.black.opacity(0.75), lineWidth: 0.75))
                .frame(width: barW, height: barH)
        }
        .gesture(cropGesture(for: anchor))
    }

    private func cropGesture(for anchor: LayerResizeAnchor) -> some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .named("liveCanvas"))
            .onChanged { value in
                if cropStartInsetsByID == nil {
                    onDragBegan()
                    let snapshot = captureUnlockedTargets()
                    cropStartFramesByID = snapshot.frames
                    cropStartInsetsByID = snapshot.crops
                    targetScopesByID = snapshot.scopes
                }
                let updated = LayerCropMath.croppedInsetsMap(
                    startCrops: cropStartInsetsByID ?? [layer.id: layer.cropInsets],
                    startFrames: cropStartFramesByID ?? [layer.id: layer.frame],
                    translation: value.translation,
                    canvasSize: canvasSize,
                    anchor: anchor
                )
                onUpdateCrops(updated, targetScopesByID)
            }
            .onEnded { _ in
                cropStartInsetsByID = nil
                cropStartFramesByID = nil
                targetScopesByID = [:]
                onDragEnded()
            }
    }

    /// Supports normal resize dragging AND instant `⌘⌥`-drag cropping without entering Crop Mode.
    private func resizeOrDirectCropGesture(for anchor: LayerResizeAnchor) -> some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .named("liveCanvas"))
            .onChanged { value in
                let flags = NSEvent.modifierFlags
                if resizeStartFramesByID == nil && cropStartInsetsByID == nil {
                    onDragBegan()
                    let snapshot = captureUnlockedTargets()
                    targetScopesByID = snapshot.scopes
                    if flags.contains([.command, .option]) {
                        isDirectModifierCropDrag = true
                        cropStartFramesByID = snapshot.frames
                        cropStartInsetsByID = snapshot.crops
                    } else {
                        isDirectModifierCropDrag = false
                        resizeStartFramesByID = snapshot.frames
                    }
                }

                if isDirectModifierCropDrag {
                    let updated = LayerCropMath.croppedInsetsMap(
                        startCrops: cropStartInsetsByID ?? [layer.id: layer.cropInsets],
                        startFrames: cropStartFramesByID ?? [layer.id: layer.frame],
                        translation: value.translation,
                        canvasSize: canvasSize,
                        anchor: anchor
                    )
                    onUpdateCrops(updated, targetScopesByID)
                } else {
                    let updated = LayerResizeMath.resizedFrames(
                        startFrames: resizeStartFramesByID ?? [layer.id: layer.frame],
                        translation: value.translation,
                        canvasSize: canvasSize,
                        anchor: anchor,
                        lockAspectRatio: flags.contains(.shift),
                        fromCenter: flags.contains(.option)
                    )
                    onUpdateFrames(updated, targetScopesByID)
                }
            }
            .onEnded { _ in
                resizeStartFramesByID = nil
                cropStartInsetsByID = nil
                cropStartFramesByID = nil
                targetScopesByID = [:]
                isDirectModifierCropDrag = false
                onDragEnded()
            }
    }
}

/// Ensures the Main Studio Window is never closable (disables close button and removes `.closable` style bit)
/// and keeps the window title bar synchronized to `CamSlamm • <PROFILE_NAME>`.
private struct MainWindowNonClosableAccessor: NSViewRepresentable {
    let title: String

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let desiredTitle = title
        DispatchQueue.main.async {
            configure(window: view.window, title: desiredTitle, clearInitialFocus: true)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        let desiredTitle = title
        DispatchQueue.main.async {
            configure(window: nsView.window, title: desiredTitle, clearInitialFocus: false)
        }
    }

    @MainActor
    private func configure(window: NSWindow?, title: String, clearInitialFocus: Bool) {
        guard let window else { return }
        window.identifier = NSUserInterfaceItemIdentifier(CamSlammWindowID.main)
        if window.title != title {
            window.title = title
        }
        if window.styleMask.contains(.closable) {
            window.styleMask.remove(.closable)
        }
        window.standardWindowButton(.closeButton)?.isEnabled = false
        if clearInitialFocus {
            window.makeFirstResponder(nil)
        }
    }
}
