import AppKit
import SwiftUI

// MARK: - 1. Scenes Window

public struct ScenesWindowView: View {
    @Bindable var appState: AppState

    public init(appState: AppState) {
        self.appState = appState
    }

    private var filteredScenes: [Scene] {
        let query = appState.activeSceneSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return appState.activeProfile.scenes }
        return appState.activeProfile.scenes.filter { $0.name.localizedCaseInsensitiveContains(query) }
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack {
                TextField("Search Scenes...", text: $appState.activeSceneSearchText)
                    .textFieldStyle(.roundedBorder)
                Button {
                    appState.toggleLockCurrentScene()
                } label: {
                    Image(systemName: appState.editableScene.isLocked ? "lock.fill" : "lock.open")
                }
                .help("Lock / Unlock Current Scene (⇧⌘L)")
            }
            .padding(10)

            Divider()

            List {
                ForEach(filteredScenes) { scene in
                    HStack {
                        Image(systemName: iconForSourceMode(scene.sourceMode))
                            .foregroundStyle(.secondary)
                        Text(scene.name)
                            .fontWeight(scene.id == appState.editableScene.id ? .semibold : .regular)
                        Spacer()
                        if scene.isLocked {
                            Image(systemName: "lock.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                    .listRowBackground(
                        scene.id == appState.editableScene.id ? Color.accentColor.opacity(0.2) : Color.clear
                    )
                    .onTapGesture {
                        appState.selectScene(scene)
                    }
                }
            }

            Divider()

            HStack {
                Button {
                    appState.createEmptyScene()
                } label: {
                    Image(systemName: "plus")
                }
                .help("New Empty Scene (⌘B)")

                Button {
                    appState.duplicateCurrentScene()
                } label: {
                    Image(systemName: "plus.square.on.square")
                }
                .help("Duplicate Current Scene (⌘D)")

                Spacer()

                Button(role: .destructive) {
                    appState.deleteScene(id: appState.editableScene.id)
                } label: {
                    Image(systemName: "trash")
                }
                .disabled(appState.activeProfile.scenes.count <= 1)
                .help("Delete Current Scene")
            }
            .padding(8)
        }
        .frame(minWidth: 260, minHeight: 340)
    }

    private func iconForSourceMode(_ mode: SceneSourceMode) -> String {
        switch mode {
        case .blank: return "rectangle.dashed"
        case .camera: return "video"
        case .screenShare: return "display"
        case .videoFile: return "film"
        }
    }
}

// MARK: - 2. Compositing Window (SHOW IN ALL SCENES + SHOW IN CURRENT SCENE)

public struct OverlaysWindowView: View {
    @Bindable var appState: AppState
    @State private var dropTargetLayerID: UUID?

    public init(appState: AppState) {
        self.appState = appState
    }

    private var isFiltering: Bool {
        !appState.activeOverlaySearchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var body: some View {
        VStack(spacing: 0) {
            TextField("Search Layers...", text: $appState.activeOverlaySearchText)
                .textFieldStyle(.roundedBorder)
                .padding(10)

            Divider()

            List {
                Section("SHOW IN ALL SCENES") {
                    let globals = filtered(appState.activeProfile.globalLayers)
                    if globals.isEmpty {
                        Text("No global layers")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .onTapGesture { appState.clearLayerSelection() }
                    } else {
                        ForEach(globals) { layer in
                            overlayRow(layer: layer, scope: .global)
                        }
                    }
                }

                Section("SHOW IN CURRENT SCENE") {
                    let locals = filtered(appState.editableScene.layers)
                    if locals.isEmpty {
                        Text("No layers in \(appState.editableScene.name)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .onTapGesture { appState.clearLayerSelection() }
                    } else {
                        ForEach(locals) { layer in
                            overlayRow(layer: layer, scope: .scene)
                        }
                    }
                }
            }
            .onTapGesture {
                appState.clearLayerSelection()
            }

            if let selected = appState.selectedLayer {
                Divider()
                OverlayInspectorSection(
                    layer: selected,
                    scope: appState.selectedLayerScope,
                    onUpdate: { updated in
                        appState.updateLayer(updated, scope: appState.selectedLayerScope)
                    }
                )
            }

            Divider()

            // Bottom Action Bar (Image/GIF, Text, Shape, Video, Camera | Paste, Duplicate, Delete)
            HStack(spacing: 8) {
                Menu {
                    Button("Add Image / Animated GIF to Current Scene") {
                        appState.addImageOrGIFOverlayFromPanel(scope: .scene)
                    }
                    Button("Add Image / Animated GIF to All Scenes") {
                        appState.addImageOrGIFOverlayFromPanel(scope: .global)
                    }
                } label: {
                    Image(systemName: "photo.badge.plus")
                }
                .help("Add Image or Animated GIF Layer")

                Menu {
                    Button("Add Text Layer (Current Scene)") {
                        appState.addTextOverlay(scope: .scene, lowerThird: false)
                    }
                    Button("Add Lower-Third (Current Scene)") {
                        appState.addTextOverlay(scope: .scene, lowerThird: true)
                    }
                    Button("Add Global Text (All Scenes)") {
                        appState.addTextOverlay(scope: .global, lowerThird: false)
                    }
                } label: {
                    Image(systemName: "textformat")
                }
                .help("Add Text / Lower-Third Layer")

                Menu {
                    Button("Add Rectangle Shape (Current Scene)") {
                        appState.addShapeOverlay(scope: .scene)
                    }
                    Button("Add Rectangle Shape (All Scenes)") {
                        appState.addShapeOverlay(scope: .global)
                    }
                } label: {
                    Image(systemName: "rectangle.fill")
                }
                .help("Add Rectangle Shape Layer")

                Button {
                    appState.addVideoOverlayFromPanel(scope: .scene)
                } label: {
                    Image(systemName: "film.stack")
                }
                .help("Add Video Playback Layer (.mp4/.mov/ProRes 4444)")

                Button {
                    appState.addCameraPiPOverlay(scope: .scene)
                } label: {
                    Image(systemName: "video.fill")
                }
                .help("Add Camera Picture-in-Picture (⇧⌘P)")

                Spacer()

                Button {
                    appState.pasteAsOverlay()
                } label: {
                    Image(systemName: "doc.on.clipboard")
                }
                .disabled(!appState.hasCopiedOverlay)
                .help("Paste Layer (⌘V)")

                Button {
                    appState.duplicateSelectedLayer()
                } label: {
                    Image(systemName: "plus.square.on.square")
                }
                .disabled(appState.selectedLayerID == nil)
                .help("Duplicate Selected Layer")

                Button(role: .destructive) {
                    appState.deleteSelectedLayer()
                } label: {
                    Image(systemName: "trash")
                }
                .disabled(appState.selectedLayerID == nil || appState.selectedLayer?.isLocked == true)
                .help("Delete Selected Layer")
            }
            .padding(8)
        }
        .frame(minWidth: 340, minHeight: 460)
    }

    private func filtered(_ layers: [VideoLayer]) -> [VideoLayer] {
        let sorted = layers.sorted { $0.zIndex > $1.zIndex }
        let query = appState.activeOverlaySearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return sorted }
        return sorted.filter { $0.name.localizedCaseInsensitiveContains(query) }
    }

    private func overlayRow(layer: VideoLayer, scope: OverlayScope) -> some View {
        let isSelected = appState.selectedLayerID == layer.id && appState.selectedLayerScope == scope
        let isDropTarget = dropTargetLayerID == layer.id

        return HStack(spacing: 8) {
            if !isFiltering {
                Image(systemName: "line.3.horizontal")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            Image(systemName: iconForLayer(layer.sourceType))
                .foregroundStyle(.secondary)
            Text(layer.name)
                .lineLimit(1)
            Spacer()
            Button {
                appState.toggleLayerLock(id: layer.id, scope: scope)
            } label: {
                Image(systemName: layer.isLocked ? "lock.fill" : "lock.open")
                    .font(.caption)
                    .foregroundStyle(layer.isLocked ? .orange : .secondary)
            }
            .buttonStyle(.plain)
            .help(layer.isLocked ? "Unlock Layer" : "Lock Layer")

            Button {
                appState.toggleLayerVisibility(id: layer.id, scope: scope)
            } label: {
                Image(systemName: layer.isVisible ? "eye" : "eye.slash")
                    .foregroundStyle(layer.isVisible ? .primary : .secondary)
            }
            .buttonStyle(.plain)
            .help(layer.isVisible ? "Hide Layer" : "Show Layer")
        }
        .padding(.vertical, 3)
        .padding(.horizontal, 4)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(isSelected ? Color.accentColor : Color.clear, lineWidth: 1.5)
        )
        .overlay(alignment: .top) {
            if isDropTarget {
                Capsule()
                    .fill(Color.accentColor)
                    .frame(height: 2.5)
                    .offset(y: -2)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if isSelected {
                appState.clearLayerSelection()
            } else {
                appState.selectedLayerID = layer.id
                appState.selectedLayerScope = scope
            }
        }
        .draggable(layer.id.uuidString) {
            HStack(spacing: 6) {
                Image(systemName: iconForLayer(layer.sourceType))
                Text(layer.name)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
        }
        .dropDestination(for: String.self) { items, _ in
            dropTargetLayerID = nil
            guard !isFiltering,
                  let raw = items.first,
                  let draggedID = UUID(uuidString: raw),
                  draggedID != layer.id else {
                return false
            }
            appState.moveLayer(draggedID: draggedID, toTargetID: layer.id, scope: scope)
            return true
        } isTargeted: { targeted in
            if !isFiltering {
                dropTargetLayerID = targeted ? layer.id : (dropTargetLayerID == layer.id ? nil : dropTargetLayerID)
            }
        }
        .contextMenu {
            Button(layer.isLocked ? "Unlock Layer" : "Lock Layer") {
                appState.toggleLayerLock(id: layer.id, scope: scope)
            }
            Divider()
            Button("Cut (⌘X)") {
                appState.selectedLayerID = layer.id
                appState.selectedLayerScope = scope
                appState.cutSelectedOverlay()
            }
            .disabled(layer.isLocked)
            Button("Copy (⌘C)") {
                appState.selectedLayerID = layer.id
                appState.selectedLayerScope = scope
                appState.copySelectedOverlay()
            }
            Button("Paste (⌘V)") {
                appState.selectedLayerScope = scope
                appState.pasteAsOverlay()
            }
            .disabled(!appState.hasCopiedOverlay)
            Divider()
            Button("Duplicate") {
                appState.selectedLayerID = layer.id
                appState.selectedLayerScope = scope
                appState.duplicateSelectedLayer()
            }
            Button("Delete", role: .destructive) {
                appState.selectedLayerID = layer.id
                appState.selectedLayerScope = scope
                appState.deleteSelectedLayer()
            }
            .disabled(layer.isLocked)
        }
    }

    private func iconForLayer(_ source: SourceType) -> String {
        switch source {
        case .camera: return "video"
        case .screenShare: return "display"
        case .image: return "photo"
        case .video: return "film"
        case .text: return "textformat"
        case .shape: return "rectangle.fill"
        }
    }
}

public enum NumericStepperMath {
    public static func steppedValue(
        current: Double,
        direction: Int,
        shiftPressed: Bool,
        range: ClosedRange<Double>
    ) -> Double {
        let step = Double(shiftPressed ? 10 : 1) * Double(direction)
        let rounded = (current + step).rounded()
        return min(range.upperBound, max(range.lowerBound, rounded))
    }
}

private struct NumericSliderRow: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let suffix: String

    @State private var textValue: String = ""
    @FocusState private var isFocused: Bool

    init(
        title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        suffix: String = ""
    ) {
        self.title = title
        self._value = value
        self.range = range
        self.suffix = suffix
        self._textValue = State(initialValue: "\(Int(value.wrappedValue.rounded()))")
    }

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.caption)
                .frame(width: 54, alignment: .leading)

            Slider(value: $value, in: range)

            HStack(spacing: 2) {
                TextField("", text: $textValue)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption.monospacedDigit())
                    .multilineTextAlignment(.trailing)
                    .frame(width: 48)
                    .focused($isFocused)
                    .onSubmit {
                        commitText()
                    }
                    .onChange(of: isFocused) { _, focused in
                        if !focused {
                            commitText()
                        }
                    }
                    .onKeyPress(.upArrow) { keyPress in
                        let next = NumericStepperMath.steppedValue(
                            current: value,
                            direction: 1,
                            shiftPressed: keyPress.modifiers.contains(.shift),
                            range: range
                        )
                        value = next
                        textValue = "\(Int(next.rounded()))"
                        return .handled
                    }
                    .onKeyPress(.downArrow) { keyPress in
                        let next = NumericStepperMath.steppedValue(
                            current: value,
                            direction: -1,
                            shiftPressed: keyPress.modifiers.contains(.shift),
                            range: range
                        )
                        value = next
                        textValue = "\(Int(next.rounded()))"
                        return .handled
                    }

                if !suffix.isEmpty {
                    Text(suffix)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(width: 12, alignment: .leading)
                }
            }
        }
        .onChange(of: value) { _, newVal in
            let formatted = "\(Int(newVal.rounded()))"
            if textValue != formatted {
                textValue = formatted
            }
        }
    }

    private func commitText() {
        let cleaned = textValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if let parsed = Double(cleaned) {
            let clamped = min(range.upperBound, max(range.lowerBound, parsed))
            value = clamped
            textValue = "\(Int(clamped.rounded()))"
        } else {
            textValue = "\(Int(value.rounded()))"
        }
    }
}

private struct OverlayInspectorSection: View {
    let layer: VideoLayer
    let scope: OverlayScope
    let onUpdate: (VideoLayer) -> Void

    @Environment(\.self) private var environment

    private var currentBorderNSColor: NSColor {
        layer.borderColorHex.flatMap { TextLayerRenderer.parseHexColor($0) } ?? .white
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Inspector (\(scope == .global ? "All Scenes" : "Current Scene"))")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
                if layer.isLocked {
                    Label("Locked", systemImage: "lock.fill")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.orange)
                }
                Spacer()
                Text("z:\(layer.zIndex)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }

            Group {
                NumericSliderRow(
                    title: "Opacity",
                    value: Binding(
                        get: { Double(layer.opacity * 100.0) },
                        set: { val in
                            var copy = layer
                            copy.opacity = CGFloat(val / 100.0)
                            onUpdate(copy)
                        }
                    ),
                    range: 0...100,
                    suffix: "%"
                )

                if case .shape(let fillColorHex) = layer.sourceType {
                    let currentFill = TextLayerRenderer.parseHexColor(fillColorHex) ?? .systemBlue
                    HStack(spacing: 8) {
                        Text("Fill").font(.caption).frame(width: 54, alignment: .leading)
                        ColorPicker(
                            "Fill Color",
                            selection: Binding(
                                get: { Color(nsColor: currentFill) },
                                set: { newColor in
                                    let resolved = newColor.resolve(in: environment)
                                    var copy = layer
                                    copy.sourceType = .shape(fillColorHex: TextLayerRenderer.hexString(
                                        red: CGFloat(resolved.red),
                                        green: CGFloat(resolved.green),
                                        blue: CGFloat(resolved.blue),
                                        alpha: CGFloat(resolved.opacity)
                                    ))
                                    onUpdate(copy)
                                }
                            ),
                            supportsOpacity: true
                        )
                        .labelsHidden()
                        Spacer()
                    }
                }

                NumericSliderRow(
                    title: "Radius",
                    value: Binding(
                        get: { Double(layer.cornerRadius) },
                        set: { val in
                            var copy = layer
                            copy.cornerRadius = CGFloat(val)
                            onUpdate(copy)
                        }
                    ),
                    range: 0...120
                )

                NumericSliderRow(
                    title: "Border",
                    value: Binding(
                        get: { Double(layer.borderWidth) },
                        set: { val in
                            var copy = layer
                            copy.borderWidth = CGFloat(val)
                            if copy.borderColorHex == nil { copy.borderColorHex = "#FFFFFFFF" }
                            onUpdate(copy)
                        }
                    ),
                    range: 0...20
                )

                HStack(spacing: 8) {
                    Text("Color").font(.caption).frame(width: 54, alignment: .leading)
                    ColorPicker(
                        "Border Color",
                        selection: Binding(
                            get: { Color(nsColor: currentBorderNSColor) },
                            set: { newColor in
                                let resolved = newColor.resolve(in: environment)
                                var copy = layer
                                copy.borderColorHex = TextLayerRenderer.hexString(
                                    red: CGFloat(resolved.red),
                                    green: CGFloat(resolved.green),
                                    blue: CGFloat(resolved.blue),
                                    alpha: CGFloat(resolved.opacity)
                                )
                                onUpdate(copy)
                            }
                        ),
                        supportsOpacity: true
                    )
                    .labelsHidden()
                    Spacer()
                }

                NumericSliderRow(
                    title: "Rotate",
                    value: Binding(
                        get: { Double(layer.rotationDegrees) },
                        set: { val in
                            var copy = layer
                            copy.rotationDegrees = CGFloat(val)
                            onUpdate(copy)
                        }
                    ),
                    range: -180...180,
                    suffix: "°"
                )

                if case .text(let content, let style) = layer.sourceType {
                    TextField("Overlay Text", text: Binding(
                        get: { content },
                        set: { newText in
                            var copy = layer
                            copy.sourceType = .text(content: newText, style: style)
                            onUpdate(copy)
                        }
                    ))
                    .textFieldStyle(.roundedBorder)
                }
            }
            .disabled(layer.isLocked)
            .opacity(layer.isLocked ? 0.55 : 1.0)
        }
        .padding(10)
    }
}

// MARK: - 3. Sound Levels Window

public struct SoundLevelsWindowView: View {
    @Bindable var appState: AppState

    public init(appState: AppState) {
        self.appState = appState
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if appState.audioSnapshot.feedbackStatus.isFeedbackDetected {
                HStack(spacing: 8) {
                    Text("⚠️")
                    Text("Feedback / echo detected between system audio and mic. Use headphones or mute mic.")
                        .font(.caption)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.yellow.opacity(0.2), in: RoundedRectangle(cornerRadius: 8))
            }

            // Master Output Meter
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Master Mix")
                        .font(.headline)
                    Spacer()
                    Text(String(format: "%.1f dB", appState.audioSnapshot.masterLevel.rmsDB))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                AudioMeterBar(level: appState.audioSnapshot.masterLevel)
            }

            Divider()

            // Microphones (Multi-USB Mic Support)
            Text("Microphones")
                .font(.subheadline.bold())

            if appState.audioCaptureManager.availableMicrophones.isEmpty {
                Text("No microphones detected")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(appState.audioCaptureManager.availableMicrophones) { mic in
                    let isEnabled = appState.editableScene.audioMix.contains(where: { $0.id == mic.id })
                    let mixCfg = appState.editableScene.audioMix.first(where: { $0.id == mic.id })
                        ?? AudioSourceMixConfig(id: mic.id)
                    let meter = appState.audioSnapshot.sourceLevels[AudioSourceKind.microphone(deviceID: mic.id).key]
                        ?? .silence

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Toggle(mic.name, isOn: Binding(
                                get: { isEnabled },
                                set: { enabled in
                                    toggleMic(mic.id, enabled: enabled)
                                }
                            ))
                            Spacer()
                            if isEnabled {
                                Button {
                                    updateMic(mic.id, gain: mixCfg.gain, isMuted: !mixCfg.isMuted)
                                } label: {
                                    Image(systemName: mixCfg.isMuted ? "mic.slash.fill" : "mic.fill")
                                        .foregroundStyle(mixCfg.isMuted ? .red : .primary)
                                }
                                .buttonStyle(.plain)
                            }
                        }

                        if isEnabled {
                            AudioMeterBar(level: meter)
                            Slider(value: Binding(
                                get: { Double(mixCfg.gain) },
                                set: { updateMic(mic.id, gain: Float($0), isMuted: mixCfg.isMuted) }
                            ), in: 0...2.0)
                        }
                    }
                }
            }

            Divider()

            // ScreenCaptureKit System Audio
            VStack(alignment: .leading, spacing: 6) {
                Toggle("System Audio (Zoom / Meet / Apps)", isOn: Binding(
                    get: { appState.editableScene.includeSystemAudio },
                    set: { enabled in
                        _ = appState.presentation.updateEditableScene(ignoreLock: true) { $0.includeSystemAudio = enabled }
                        Task { await appState.syncHardwareForActiveScene() }
                    }
                ))
                let sysMeter = appState.audioSnapshot.sourceLevels[AudioSourceKind.systemAudio.key] ?? .silence
                AudioMeterBar(level: sysMeter)
                Slider(value: Binding(
                    get: { Double(appState.editableScene.systemAudioGain) },
                    set: { val in
                        _ = appState.presentation.updateEditableScene(ignoreLock: true) { $0.systemAudioGain = Float(val) }
                        Task { await appState.syncHardwareForActiveScene() }
                    }
                ), in: 0...2.0)
            }

            Spacer()

            Toggle("Headphone Monitor", isOn: Binding(
                get: { appState.isHeadphoneMonitoringEnabled },
                set: { appState.setHeadphoneMonitoring($0) }
            ))
        }
        .padding(12)
        .frame(minWidth: 300, minHeight: 380)
    }

    private func toggleMic(_ id: String, enabled: Bool) {
        _ = appState.presentation.updateEditableScene(ignoreLock: true) { scene in
            if enabled {
                if !scene.audioMix.contains(where: { $0.id == id }) {
                    scene.audioMix.append(AudioSourceMixConfig(id: id))
                }
            } else {
                scene.audioMix.removeAll { $0.id == id }
            }
        }
        Task { await appState.syncHardwareForActiveScene() }
    }

    private func updateMic(_ id: String, gain: Float, isMuted: Bool) {
        _ = appState.presentation.updateEditableScene(ignoreLock: true) { scene in
            if let idx = scene.audioMix.firstIndex(where: { $0.id == id }) {
                scene.audioMix[idx].gain = gain
                scene.audioMix[idx].isMuted = isMuted
            }
        }
        appState.audioMixer.updateGain(gain, isMuted: isMuted, for: .microphone(deviceID: id))
    }
}

private struct AudioMeterBar: View {
    let level: AudioMeterLevel

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color.secondary.opacity(0.2))
                RoundedRectangle(cornerRadius: 3)
                    .fill(
                        LinearGradient(
                            colors: [.green, .yellow, .red],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(width: geo.size.width * CGFloat(level.normalizedRMS))
            }
        }
        .frame(height: 8)
    }
}

// MARK: - 4. Camera Switcher Window

public struct CameraSwitcherWindowView: View {
    @Bindable var appState: AppState

    public init(appState: AppState) {
        self.appState = appState
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Connected Cameras")
                    .font(.headline)
                Spacer()
                Button {
                    Task { await appState.refreshPermissionsAndDevices() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .help("Refresh Connected Cameras")

                Button("Split Screen All (⌥⌘A)") {
                    appState.selectAllCamerasSplitScreen()
                }
                .disabled(appState.cameraManager.availableCameras.count < 2)
            }

            if appState.cameraManager.availableCameras.isEmpty {
                ContentUnavailableView {
                    Label("No Cameras Detected", systemImage: "video.slash")
                } description: {
                    if appState.cameraManager.authorizationStatus != .authorized {
                        Text("Camera permission is required before macOS can expose your built-in or USB cameras.")
                    } else {
                        Text("Connect a webcam or Continuity Camera, then click Refresh.")
                    }
                } actions: {
                    if appState.cameraManager.authorizationStatus != .authorized {
                        Button("Review Permissions…") {
                            appState.showPermissionsSheet = true
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    Button("Refresh Cameras") {
                        Task { await appState.refreshPermissionsAndDevices() }
                    }
                    .buttonStyle(.bordered)
                }
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 140))], spacing: 10) {
                    ForEach(Array(appState.cameraManager.availableCameras.enumerated()), id: \.element.id) { idx, cam in
                        let isActive = appState.editableScene.primaryCameraDeviceIDs.contains(cam.id)
                        VStack(alignment: .leading, spacing: 6) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 8)
                                    .fill(Color.black.opacity(0.85))
                                    .aspectRatio(16 / 9, contentMode: .fit)
                                Image(systemName: "video.fill")
                                    .font(.title2)
                                    .foregroundStyle(isActive ? Color.accentColor : .secondary)
                            }
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .strokeBorder(isActive ? Color.accentColor : Color.clear, lineWidth: 2)
                            )

                            HStack {
                                Text("\(idx + 1). \(cam.name)")
                                    .font(.caption.bold())
                                    .lineLimit(1)
                                Spacer()
                                Button {
                                    appState.toggleSplitScreenCamera(index: idx + 1)
                                } label: {
                                    Image(systemName: isActive ? "checkmark.square.fill" : "square")
                                }
                                .buttonStyle(.plain)
                                .help("Toggle in Split Screen (⇧+\(idx + 1))")
                            }
                        }
                        .onTapGesture {
                            appState.switchCamera(index: idx + 1)
                        }
                    }
                }
            }
            Spacer()
        }
        .padding(12)
        .frame(minWidth: 340, minHeight: 260)
    }
}

// MARK: - 5. Camera Effects Window

public struct CameraEffectsWindowView: View {
    @Bindable var appState: AppState
    @State private var selectedCameraID: String = ""

    public init(appState: AppState) {
        self.appState = appState
    }

    private var effectiveCameraID: String {
        if !selectedCameraID.isEmpty { return selectedCameraID }
        return appState.editableScene.primaryCameraDeviceIDs.first
            ?? appState.cameraManager.availableCameras.first?.id
            ?? ""
    }

    private var currentEffect: CameraEffectConfig {
        appState.activeProfile.cameraEffects[effectiveCameraID] ?? CameraEffectConfig()
    }

    public var body: some View {
        Form {
            if appState.cameraManager.availableCameras.isEmpty {
                Text("Connect a webcam to adjust camera effects.")
                    .foregroundStyle(.secondary)
            } else {
                Picker("Camera", selection: Binding(
                    get: { effectiveCameraID },
                    set: { selectedCameraID = $0 }
                )) {
                    ForEach(appState.cameraManager.availableCameras) { cam in
                        Text(cam.name).tag(cam.id)
                    }
                }

                Slider(value: effectBinding(\.zoom), in: 1.0...4.0) {
                    Text(String(format: "Zoom (%.2fx)", currentEffect.zoom))
                }
                Slider(value: effectBinding(\.panX), in: -1.0...1.0) { Text("Pan X") }
                Slider(value: effectBinding(\.panY), in: -1.0...1.0) { Text("Pan Y") }
                Slider(value: effectBinding(\.cropTop), in: 0...0.45) { Text("Crop Top") }
                Slider(value: effectBinding(\.cropBottom), in: 0...0.45) { Text("Crop Bottom") }
                Slider(value: effectBinding(\.cropLeft), in: 0...0.45) { Text("Crop Left") }
                Slider(value: effectBinding(\.cropRight), in: 0...0.45) { Text("Crop Right") }

                Toggle("Mirror Horizontally", isOn: Binding(
                    get: { currentEffect.isMirrored },
                    set: { val in
                        var e = currentEffect
                        e.isMirrored = val
                        appState.updateCameraEffect(e, for: effectiveCameraID)
                    }
                ))

                Button("Reset Camera Effects") {
                    appState.updateCameraEffect(CameraEffectConfig(), for: effectiveCameraID)
                }
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 320, minHeight: 360)
    }

    private func effectBinding(_ keyPath: WritableKeyPath<CameraEffectConfig, CGFloat>) -> Binding<Double> {
        Binding(
            get: { Double(currentEffect[keyPath: keyPath]) },
            set: { newVal in
                var e = currentEffect
                e[keyPath: keyPath] = CGFloat(newVal)
                appState.updateCameraEffect(e, for: effectiveCameraID)
            }
        )
    }
}
