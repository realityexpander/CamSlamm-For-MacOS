import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Floating settings panel for configuring a `.webWidget` layer (remote URL or local `.html` file,
/// viewport dimensions, refresh rate, transparent background, and optional custom CSS).
public struct WebWidgetSettingsWindowView: View {
    @Bindable var appState: AppState

    @State private var urlString: String = ""
    @State private var localFileBookmark: Data?
    @State private var localFileDisplayPath: String = ""
    @State private var pixelWidth: Int = 1280
    @State private var pixelHeight: Int = 720
    @State private var targetFPS: Int = 20
    @State private var transparentBackground: Bool = true
    @State private var customCSS: String = ""
    @State private var loadedLayerID: UUID?
    @State private var validationMessage: String?

    public init(appState: AppState) {
        self.appState = appState
    }

    private var activeWebWidgetLayer: VideoLayer? {
        guard let layer = appState.selectedLayer,
              case .webWidget = layer.sourceType else {
            return nil
        }
        return layer
    }

    public var body: some View {
        Group {
            if let layer = activeWebWidgetLayer {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        HStack {
                            Image(systemName: "globe")
                                .font(.title3)
                                .foregroundStyle(Color.purple)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(layer.name)
                                    .font(.headline)
                                Text("Compatible with Ecamm Live, OBS Browser Source, StreamElements & HTML/JS widgets")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }

                        Divider()

                        // Remote URL
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Widget URL (Remote)")
                                .font(.subheadline.weight(.semibold))
                            HStack(spacing: 6) {
                                TextField("https://streamelements.com/overlay/...", text: $urlString)
                                    .textFieldStyle(.roundedBorder)
                                    .onChange(of: urlString) { _, newValue in
                                        if !newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                            localFileBookmark = nil
                                            localFileDisplayPath = ""
                                        }
                                        validationMessage = nil
                                    }
                            }
                        }

                        // OR Local HTML File
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Or Local HTML Widget File")
                                .font(.subheadline.weight(.semibold))
                            HStack(spacing: 8) {
                                Button("Choose .html File…") {
                                    pickLocalHTMLFile()
                                }
                                .buttonStyle(.bordered)

                                if !localFileDisplayPath.isEmpty {
                                    Text(localFileDisplayPath)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .help(localFileDisplayPath)

                                    Spacer()

                                    Button("Clear") {
                                        localFileBookmark = nil
                                        localFileDisplayPath = ""
                                    }
                                    .buttonStyle(.borderless)
                                    .controlSize(.small)
                                } else {
                                    Text("No local file selected")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }

                        Divider()

                        // Viewport Resolution & FPS
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("Viewport Size:")
                                    .frame(width: 96, alignment: .trailing)
                                TextField("Width", value: $pixelWidth, format: .number)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 70)
                                Text("×")
                                TextField("Height", value: $pixelHeight, format: .number)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 70)
                                Menu("Presets") {
                                    Button("1920 × 1080 (Full HD)") { pixelWidth = 1920; pixelHeight = 1080 }
                                    Button("1280 × 720 (HD)") { pixelWidth = 1280; pixelHeight = 720 }
                                    Button("800 × 600 (Card)") { pixelWidth = 800; pixelHeight = 600 }
                                    Button("600 × 600 (Square)") { pixelWidth = 600; pixelHeight = 600 }
                                }
                                .menuStyle(.borderedButton)
                                .controlSize(.small)
                            }

                            HStack {
                                Text("Refresh Rate:")
                                    .frame(width: 96, alignment: .trailing)
                                Slider(
                                    value: Binding(
                                        get: { Double(targetFPS) },
                                        set: { targetFPS = Int($0.rounded()) }
                                    ),
                                    in: 1...30,
                                    step: 1
                                )
                                Text("\(targetFPS) fps")
                                    .font(.caption.monospacedDigit())
                                    .frame(width: 44, alignment: .trailing)
                            }

                            Toggle("Transparent Background (hide page backdrop & scrollbars)", isOn: $transparentBackground)
                                .padding(.leading, 102)
                        }

                        // Optional Custom CSS
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Custom CSS (Optional)")
                                .font(.subheadline.weight(.semibold))
                            TextEditor(text: $customCSS)
                                .font(.system(.caption, design: .monospaced))
                                .frame(height: 76)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6)
                                        .strokeBorder(Color.secondary.opacity(0.25), lineWidth: 1)
                                )
                        }

                        if let msg = validationMessage {
                            Text(msg)
                                .font(.caption)
                                .foregroundStyle(Color.red)
                        }

                        Divider()

                        HStack(spacing: 8) {
                            Button {
                                appState.webWidgetLoader.reload(layerID: layer.id)
                            } label: {
                                Label("Reload Widget", systemImage: "arrow.clockwise")
                            }
                            .buttonStyle(.bordered)

                            Spacer()

                            Button("Discard - esc") {
                                discardAndClose()
                            }

                            Button("Apply ⇧⏎") {
                                applyAndClose()
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                    .padding(16)
                }
                .onAppear {
                    syncFromLayer(layer)
                    installPanelHandlers()
                }
                .onChange(of: layer.id) { _, _ in
                    syncFromLayer(layer)
                }
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "globe")
                        .font(.system(size: 32))
                        .foregroundStyle(.secondary)
                    Text("No Web Widget Selected")
                        .font(.headline)
                    Text("Select a Web Widget layer in the Compositing panel to edit its URL, local HTML file, size, or custom CSS.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 460, minHeight: 430)
        .onAppear {
            installPanelHandlers()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notification in
            guard let win = notification.object as? NSWindow,
                  win.identifier?.rawValue == CamSlammWindowID.webWidgetSettings else { return }
            installPanelHandlers()
        }
    }

    private func installPanelHandlers() {
        FloatingPanelManager.shared.setKeyDownHandler(for: CamSlammWindowID.webWidgetSettings) { event in
            let cleanMods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if event.keyCode == 53 && cleanMods.isEmpty { // Esc -> Discard & close
                discardAndClose()
                return true
            }
            if (event.keyCode == 36 || event.keyCode == 76) && cleanMods == .shift { // Shift-Return -> Apply & close
                applyAndClose()
                return true
            }
            return false
        }
    }

    private func discardAndClose() {
        NSApp.keyWindow?.endEditing(for: nil)
        if let layer = activeWebWidgetLayer {
            syncFromLayer(layer)
        }
        FloatingPanelManager.shared.closePanel(id: CamSlammWindowID.webWidgetSettings)
    }

    private func applyAndClose() {
        NSApp.keyWindow?.makeFirstResponder(nil)
        if let layer = activeWebWidgetLayer {
            applyChanges(to: layer)
            guard validationMessage == nil else { return }
        }
        FloatingPanelManager.shared.closePanel(id: CamSlammWindowID.webWidgetSettings)
    }

    private func syncFromLayer(_ layer: VideoLayer) {
        guard case .webWidget(let cfg) = layer.sourceType else { return }
        loadedLayerID = layer.id
        urlString = cfg.urlString
        localFileBookmark = cfg.localFileBookmark
        if let bm = cfg.localFileBookmark {
            localFileDisplayPath = AppState.outputFolderPath(for: bm) ?? "Local HTML Widget"
        } else {
            localFileDisplayPath = ""
        }
        pixelWidth = cfg.pixelWidth
        pixelHeight = cfg.pixelHeight
        targetFPS = cfg.targetFPS
        transparentBackground = cfg.transparentBackground
        customCSS = cfg.customCSS
        validationMessage = nil
    }

    private func pickLocalHTMLFile() {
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
            validationMessage = "Could not create bookmark for \(url.lastPathComponent)."
            return
        }
        localFileBookmark = bookmark
        localFileDisplayPath = url.path
        urlString = ""
        validationMessage = nil
    }

    private func applyChanges(to layer: VideoLayer) {
        let trimmedURL = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        if localFileBookmark == nil && !trimmedURL.isEmpty && WebWidgetLayerLoader.normalizedRemoteURL(from: trimmedURL) == nil {
            validationMessage = "Please enter a valid http:// or https:// widget URL."
            return
        }
        validationMessage = nil
        let resolvedLocalFileName: String? = {
            guard localFileBookmark != nil else { return nil }
            if !localFileDisplayPath.isEmpty {
                let candidate = URL(fileURLWithPath: localFileDisplayPath).lastPathComponent
                if !candidate.isEmpty { return candidate }
            }
            if let bm = localFileBookmark {
                return UploadQueueItem.filenameFromBookmark(bm)
            }
            return nil
        }()
        var updatedLayer = layer
        updatedLayer.sourceType = .webWidget(
            WebWidgetLayerConfig(
                urlString: localFileBookmark == nil ? trimmedURL : "",
                localFileBookmark: localFileBookmark,
                localFileName: resolvedLocalFileName,
                pixelWidth: pixelWidth,
                pixelHeight: pixelHeight,
                targetFPS: targetFPS,
                customCSS: customCSS,
                transparentBackground: transparentBackground
            )
        )
        if let resolvedLocalFileName {
            updatedLayer.originalFileName = resolvedLocalFileName
        }
        appState.updateLayer(updatedLayer, scope: appState.selectedLayerScope)
    }
}
