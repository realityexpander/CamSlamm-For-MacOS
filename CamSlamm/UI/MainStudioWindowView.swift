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
                .background(Color.black)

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
        .task {
            await appState.bootstrap()
        }
    }

    // MARK: - Top Toolbar (Ecamm-Parity Order)

    private var topToolbar: some View {
        HStack(spacing: 12) {
            // Top Left: Active Scene Selector dropdown
            Menu {
                ForEach(appState.activeProfile.scenes) { scene in
                    Button {
                        appState.selectScene(scene)
                    } label: {
                        HStack {
                            Text(scene.name)
                            if scene.id == appState.editableScene.id {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
                Divider()
                Button("New Empty Scene (⌘B)") {
                    appState.createEmptyScene()
                }
                Button("Open Scenes Window") {
                    FloatingPanelManager.shared.showPanel(id: CamSlammWindowID.scenes, appState: appState)
                }
            } label: {
                Label(appState.editableScene.name, systemImage: "rectangle.stack")
                    .lineLimit(1)
                    .frame(minWidth: 150, alignment: .leading)
            }
            .menuStyle(.borderedButton)

            Spacer()

            // Top Center: Primary Source Mode segmented switcher
            Picker("Source Mode", selection: Binding(
                get: { appState.editableScene.sourceMode },
                set: { appState.setSourceMode($0) }
            )) {
                Text("Blank").tag(SceneSourceMode.blank)
                Text("Camera").tag(SceneSourceMode.camera)
                Text("Screen").tag(SceneSourceMode.screenShare)
                Text("Composite").tag(SceneSourceMode.videoFile)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 340)

            Spacer()

            // Top Right: Panel toggle buttons matching Ecamm's toolbar order
            HStack(spacing: 6) {
                toolbarPanelButton(icon: "waveform", help: "Sound Levels (⌘=)", id: CamSlammWindowID.soundLevels)
                toolbarPanelButton(icon: "square.3.layers.3d", help: "Compositing (⌘])", id: CamSlammWindowID.overlays)
                toolbarPanelButton(icon: "video.fill", help: "Camera Switcher (⇧⌘;)", id: CamSlammWindowID.cameraSwitcher)
                toolbarPanelButton(icon: "camera.filters", help: "Camera Effects", id: CamSlammWindowID.cameraEffects)
                toolbarPanelButton(icon: "tray.and.arrow.up", help: "Upload Queue (⇧⌘U)", id: CamSlammWindowID.uploadQueue)
                toolbarPanelButton(icon: "gearshape", help: "Preferences (⌘,)", id: CamSlammWindowID.preferences)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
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

    private var bottomControlBar: some View {
        HStack(spacing: 14) {
            // Record / Stop button
            Button {
                appState.toggleRecording()
            } label: {
                HStack(spacing: 6) {
                    Circle()
                        .fill(appState.recordingSnapshot.state == .idle ? Color.red : Color.white)
                        .frame(width: 10, height: 10)
                    Text(appState.recordingSnapshot.state == .idle ? "Record" : "Stop")
                        .fontWeight(.semibold)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
            }
            .buttonStyle(.borderedProminent)
            .tint(appState.recordingSnapshot.state == .idle ? .red : .gray)
            .help("Start / Stop Recording (⌥⇧⌘N)")

            // Pause / Resume button (active while recording)
            if appState.recordingSnapshot.state == .recording || appState.recordingSnapshot.state == .paused {
                Button {
                    appState.togglePauseRecording()
                } label: {
                    Label(
                        appState.recordingSnapshot.state == .paused ? "Resume" : "Pause",
                        systemImage: appState.recordingSnapshot.state == .paused ? "play.fill" : "pause.fill"
                    )
                }
                .buttonStyle(.bordered)
                .help("Pause / Resume Recording (⌘P)")
            }

            // Recording timer
            Text(Self.formatDuration(appState.recordingSnapshot.elapsedRecordingSeconds))
                .font(.system(.body, design: .monospaced).weight(.semibold))
                .foregroundStyle(appState.recordingSnapshot.state == .recording ? .red : .secondary)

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
                    let created = appState.createProfile(name: "Channel \(appState.profiles.count + 1)")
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
                Button("Save Profile...") {
                    appState.exportActiveProfileToFile()
                }
                Button("Open Profile...") {
                    appState.importProfileFromFile()
                }
                Divider()
                Button("Manage Profiles & YouTube...") {
                    openWindow(id: CamSlammWindowID.preferences)
                }
            } label: {
                Label(
                    appState.activeProfile.name,
                    systemImage: "person.crop.circle"
                )
            }
            .menuStyle(.borderedButton)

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

            // Preview Mode / Publish controls
            Button {
                appState.presentation.togglePreviewMode()
                appState.syncRenderPlan()
            } label: {
                Label(
                    appState.presentation.isPreviewMode ? "Previewing" : "Preview",
                    systemImage: "eye"
                )
            }
            .buttonStyle(.bordered)
            .tint(appState.presentation.isPreviewMode ? .orange : nil)
            .help("Enter or Leave Preview Mode (⌘↵)")

            if appState.presentation.isPreviewMode {
                Button("Publish") {
                    appState.publishPreviewMode()
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .help("Publish Preview Mode (↵)")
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
    @State private var snapCenterX: Bool = false
    @State private var snapCenterY: Bool = false

    var body: some View {
        GeometryReader { outer in
            let fitted = fittedAspectRect(in: outer.size, aspect: 16.0 / 9.0)

            ZStack(alignment: .topLeading) {
                // Live GPU-composited image or dark studio backdrop
                Group {
                    if let cgImage = appState.previewImage {
                        Image(decorative: cgImage, scale: 1.0)
                            .resizable()
                            .interpolation(.medium)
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
                .frame(width: fitted.width, height: fitted.height)

                // Screen Share re-pick prompt (non-blocking)
                if appState.editableScene.sourceMode == .screenShare && appState.screenCaptureManager.needsSelection {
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
                    Text("PREVIEW MODE — Press Return (↵) to Publish Live")
                        .font(.caption.bold())
                        .foregroundStyle(.black)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Color.orange, in: Capsule())
                        .padding(10)
                }

                // Snap alignment guides while dragging
                if snapCenterX {
                    Rectangle()
                        .fill(Color.yellow.opacity(0.85))
                        .frame(width: 1, height: fitted.height)
                        .offset(x: fitted.width * 0.5)
                }
                if snapCenterY {
                    Rectangle()
                        .fill(Color.yellow.opacity(0.85))
                        .frame(width: fitted.width, height: 1)
                        .offset(y: fitted.height * 0.5)
                }

                // Interactive overlay selection boxes (hidden when fn chrome-hide is active)
                if !appState.isChromeHidden {
                    let allEditable: [(layer: VideoLayer, scope: OverlayScope)] =
                        appState.editableScene.layers.filter(\.isVisible).sorted { $0.zIndex < $1.zIndex }.map { ($0, .scene) } +
                        appState.activeProfile.globalLayers.filter(\.isVisible).sorted { $0.zIndex < $1.zIndex }.map { ($0, .global) }

                    ForEach(allEditable, id: \.layer.id) { entry in
                        OverlayHandleBox(
                            layer: entry.layer,
                            scope: entry.scope,
                            canvasSize: fitted.size,
                            isSelected: appState.isLayerSelected(entry.layer.id, scope: entry.scope),
                            onSelect: {
                                appState.handleLayerClick(
                                    id: entry.layer.id,
                                    scope: entry.scope,
                                    commandPressed: NSEvent.modifierFlags.contains(.command),
                                    shiftPressed: NSEvent.modifierFlags.contains(.shift)
                                )
                            },
                            onDragBegan: {
                                appState.recordUndoSnapshot()
                            },
                            onUpdateFrame: { newFrame, snappedX, snappedY in
                                snapCenterX = snappedX
                                snapCenterY = snappedY
                                var updated = entry.layer
                                updated.frame = newFrame
                                appState.updateLayer(updated, scope: entry.scope, persist: false)
                            },
                            onDragEnded: {
                                snapCenterX = false
                                snapCenterY = false
                                appState.finishLayerDrag()
                            }
                        )
                    }
                }
            }
            .coordinateSpace(name: "liveCanvas")
            .frame(width: fitted.width, height: fitted.height)
            .clipped()
            .position(x: outer.size.width * 0.5, y: outer.size.height * 0.5)
            .onTapGesture {
                appState.clearLayerSelection()
            }
        }
    }

    private func fittedAspectRect(in container: CGSize, aspect: CGFloat) -> CGRect {
        guard container.width > 0, container.height > 0 else { return .zero }
        let w = min(container.width, container.height * aspect)
        let h = w / aspect
        return CGRect(x: 0, y: 0, width: w, height: h)
    }
}

private struct OverlayHandleBox: View {
    let layer: VideoLayer
    let scope: OverlayScope
    let canvasSize: CGSize
    let isSelected: Bool
    let onSelect: () -> Void
    let onDragBegan: () -> Void
    let onUpdateFrame: (CGRect, Bool, Bool) -> Void
    let onDragEnded: () -> Void

    @State private var dragStartFrame: CGRect?
    @State private var resizeStartFrame: CGRect?

    var body: some View {
        let rect = CGRect(
            x: layer.frame.minX * canvasSize.width,
            y: layer.frame.minY * canvasSize.height,
            width: max(24, layer.frame.width * canvasSize.width),
            height: max(24, layer.frame.height * canvasSize.height)
        )

        ZStack(alignment: .bottomTrailing) {
            Rectangle()
                .fill(Color.clear)
                .contentShape(Rectangle())
                .overlay(
                    Rectangle()
                        .strokeBorder(
                            isSelected ? (layer.isLocked ? Color.orange : Color.accentColor) : Color.white.opacity(0.25),
                            style: StrokeStyle(lineWidth: isSelected ? 2 : 1, dash: (isSelected && !layer.isLocked) ? [] : [4, 4])
                        )
                )
                .gesture(
                    DragGesture(minimumDistance: 2, coordinateSpace: .named("liveCanvas"))
                        .onChanged { value in
                            guard !layer.isLocked else {
                                onSelect()
                                return
                            }
                            if dragStartFrame == nil {
                                onSelect()
                                onDragBegan()
                                dragStartFrame = layer.frame
                            }
                            let start = dragStartFrame ?? layer.frame

                            let dx = value.translation.width / max(1, canvasSize.width)
                            let dy = value.translation.height / max(1, canvasSize.height)
                            var newX = max(0, min(1.0 - start.width, start.origin.x + dx))
                            var newY = max(0, min(1.0 - start.height, start.origin.y + dy))

                            // Snap to canvas center within 1.5% threshold
                            let snapThreshold: CGFloat = 0.015
                            var snappedX = false
                            var snappedY = false
                            if abs((newX + start.width * 0.5) - 0.5) < snapThreshold {
                                newX = 0.5 - start.width * 0.5
                                snappedX = true
                            }
                            if abs((newY + start.height * 0.5) - 0.5) < snapThreshold {
                                newY = 0.5 - start.height * 0.5
                                snappedY = true
                            }

                            onUpdateFrame(CGRect(x: newX, y: newY, width: start.width, height: start.height), snappedX, snappedY)
                        }
                        .onEnded { _ in
                            guard !layer.isLocked else { return }
                            dragStartFrame = nil
                            onDragEnded()
                        }
                )
                .onTapGesture {
                    onSelect()
                }

            if isSelected && layer.isLocked {
                Image(systemName: "lock.fill")
                    .font(.caption2)
                    .foregroundStyle(.white)
                    .padding(4)
                    .background(Color.orange, in: Circle())
                    .offset(x: 6, y: 6)
            } else if isSelected {
                Circle()
                    .fill(Color.accentColor)
                    .frame(width: 12, height: 12)
                    .overlay(Circle().stroke(Color.white, lineWidth: 1.5))
                    .offset(x: 5, y: 5)
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .named("liveCanvas"))
                            .onChanged { value in
                                if resizeStartFrame == nil {
                                    onDragBegan()
                                    resizeStartFrame = layer.frame
                                }
                                let start = resizeStartFrame ?? layer.frame

                                let dw = value.translation.width / max(1, canvasSize.width)
                                let dh = value.translation.height / max(1, canvasSize.height)
                                let newW = max(0.05, min(1.0 - start.origin.x, start.width + dw))
                                let newH = max(0.05, min(1.0 - start.origin.y, start.height + dh))
                                onUpdateFrame(CGRect(origin: start.origin, size: CGSize(width: newW, height: newH)), false, false)
                            }
                            .onEnded { _ in
                                resizeStartFrame = nil
                                onDragEnded()
                            }
                    )
            }
        }
        .frame(width: rect.width, height: rect.height)
        .offset(x: rect.minX, y: rect.minY)
    }
}
