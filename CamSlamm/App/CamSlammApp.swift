import AppKit
import SwiftUI

@main
struct CamSlammApp: App {
    @State private var appState = AppState()

    var body: some SwiftUI.Scene {
        // Main Studio Window
        WindowGroup("CamSlamm", id: CamSlammWindowID.main) {
            MainStudioWindowView(appState: appState)
        }
        .commands {
            CamSlammCommands(appState: appState)
        }

        // Auxiliary Floating Windows (float above Main Studio and other windows)
        Window("Scenes", id: CamSlammWindowID.scenes) {
            ScenesWindowView(appState: appState)
                .floatingStudioWindow()
        }
        .defaultSize(width: 280, height: 420)

        Window("Compositing", id: CamSlammWindowID.overlays) {
            OverlaysWindowView(appState: appState)
                .floatingStudioWindow()
        }
        .defaultSize(width: 340, height: 540)

        Window("Sound Levels", id: CamSlammWindowID.soundLevels) {
            SoundLevelsWindowView(appState: appState)
                .floatingStudioWindow()
        }
        .defaultSize(width: 320, height: 440)

        Window("Camera Switcher", id: CamSlammWindowID.cameraSwitcher) {
            CameraSwitcherWindowView(appState: appState)
                .floatingStudioWindow()
        }
        .defaultSize(width: 380, height: 300)

        Window("Camera Effects", id: CamSlammWindowID.cameraEffects) {
            CameraEffectsWindowView(appState: appState)
                .floatingStudioWindow()
        }
        .defaultSize(width: 340, height: 380)

        Window("Upload Queue", id: CamSlammWindowID.uploadQueue) {
            UploadQueueWindowView(appState: appState)
        }
        .defaultSize(width: 820, height: 540)

        Window("Preferences", id: CamSlammWindowID.preferences) {
            PreferencesWindowView(appState: appState)
        }
        .defaultSize(width: 600, height: 460)

        Window("Profile Information", id: CamSlammWindowID.profileInfo) {
            ProfileInformationWindowView(appState: appState)
        }
        .defaultSize(width: 520, height: 500)
    }
}

private struct CamSlammCommands: Commands {
    @Bindable var appState: AppState
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        // Replace macOS File -> Save so ⌘S cleanly triggers Screen Share Mode.
        CommandGroup(replacing: .saveItem) {
            Button("Start / Stop Recording") {
                appState.toggleRecording()
            }
            .keyboardShortcut("n", modifiers: [.option, .shift, .command])

            Button(appState.recordingSnapshot.state == .paused ? "Resume Recording" : "Pause Recording") {
                appState.togglePauseRecording()
            }
            .keyboardShortcut("p", modifiers: [.command])

            Divider()

            Button("Enter or Leave Preview Mode") {
                appState.presentation.togglePreviewMode()
                appState.syncRenderPlan()
            }
            .keyboardShortcut(.return, modifiers: [.command])

            Button("Save Still Photo Frame...") {
                appState.saveStillPhotoFrame()
            }
            .keyboardShortcut("g", modifiers: [.shift, .command])

            Button("Open Upload Queue") {
                openWindow(id: CamSlammWindowID.uploadQueue)
            }
            .keyboardShortcut("u", modifiers: [.shift, .command])

            Divider()

            Button("New Profile...") {
                let created = appState.createProfile(name: "Channel \(appState.profiles.count + 1)")
                appState.inspectedProfileID = created.id
                openWindow(id: CamSlammWindowID.profileInfo)
            }
            Button("Save Profile...") {
                appState.exportActiveProfileToFile()
            }
            Button("Open Profile...") {
                appState.importProfileFromFile()
            }
        }

        // Preferences (⌘,) & Studio Permissions
        CommandGroup(replacing: .appSettings) {
            Button("Preferences...") {
                openWindow(id: CamSlammWindowID.preferences)
            }
            .keyboardShortcut(",", modifiers: [.command])

            Button("Studio Permissions...") {
                appState.showPermissionsSheet = true
            }
        }

        // Edit Menu (Undo/Redo, Overlay Copy/Paste, Sizing ⇧⌘= / ⌘-)
        CommandGroup(replacing: .undoRedo) {
            Button("Undo") { appState.undo() }
                .keyboardShortcut("z", modifiers: [.command])
                .disabled(!appState.canUndo)

            Button("Redo") { appState.redo() }
                .keyboardShortcut("z", modifiers: [.shift, .command])
                .disabled(!appState.canRedo)
        }

        CommandGroup(replacing: .pasteboard) {
            Button("Cut") {
                if let textView = NSApp.keyWindow?.firstResponder as? NSTextView {
                    if textView.selectedRange().length > 0 {
                        NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: nil)
                    } else if !appState.selectedLayerIDs.isEmpty {
                        appState.cutSelectedOverlay()
                    } else {
                        NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: nil)
                    }
                } else {
                    appState.cutSelectedOverlay()
                }
            }
            .keyboardShortcut("x", modifiers: [.command])

            Button("Copy") {
                if let textView = NSApp.keyWindow?.firstResponder as? NSTextView {
                    if textView.selectedRange().length > 0 {
                        NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil)
                    } else if !appState.selectedLayerIDs.isEmpty {
                        appState.copySelectedOverlay()
                    } else {
                        NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil)
                    }
                } else {
                    appState.copySelectedOverlay()
                }
            }
            .keyboardShortcut("c", modifiers: [.command])

            Button("Paste") {
                if NSApp.keyWindow?.firstResponder is NSTextView {
                    if appState.isSearchLayersFocused && appState.hasCopiedOverlay {
                        appState.pasteAsOverlay()
                    } else {
                        NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: nil)
                    }
                } else if appState.hasCopiedOverlay {
                    appState.pasteAsOverlay()
                }
            }
            .keyboardShortcut("v", modifiers: [.command])

            Button("Select All") {
                if NSApp.keyWindow?.firstResponder is NSTextView {
                    NSApp.sendAction(#selector(NSResponder.selectAll(_:)), to: nil, from: nil)
                } else {
                    appState.selectAllLayers()
                }
            }
            .keyboardShortcut("a", modifiers: [.command])

            Divider()

            Button("Paste Layer") {
                appState.pasteAsOverlay()
            }
            .keyboardShortcut("v", modifiers: [.shift, .command])
            .disabled(!appState.hasCopiedOverlay)

            Button("Duplicate Selected Layer") {
                appState.duplicateSelectedLayer()
            }
            .disabled(appState.selectedLayerID == nil)

            Button("Paste Layer Settings") {
                appState.pasteOverlaySettings()
            }
            .keyboardShortcut("v", modifiers: [.option, .command])
            .disabled(!appState.hasCopiedOverlay || appState.selectedLayerID == nil)

            Button("Paste Layer Text Style") {
                appState.pasteOverlayTextStyle()
            }
            .keyboardShortcut("v", modifiers: [.control, .shift, .command])
            .disabled(!appState.hasCopiedOverlay || appState.selectedLayerID == nil)

            Divider()

            Button("Deselect Layer") {
                appState.clearLayerSelection()
            }
            .keyboardShortcut(.escape, modifiers: [])
            .disabled(appState.selectedLayerID == nil)

            Button("Layer Bigger") {
                appState.resizeSelectedOverlay(scaleFactor: 1.1)
            }
            .keyboardShortcut("=", modifiers: [.shift, .command])

            Button("Layer Smaller") {
                appState.resizeSelectedOverlay(scaleFactor: 0.9)
            }
            .keyboardShortcut("-", modifiers: [.command])
        }

        // Scene Menu
        CommandMenu("Scene") {
            Button("New Empty Scene") { appState.createEmptyScene() }
                .keyboardShortcut("b", modifiers: [.command])

            Button("Duplicate Current Scene") { appState.duplicateCurrentScene() }
                .keyboardShortcut("d", modifiers: [.command])

            Button(appState.editableScene.isLocked ? "Unlock Current Scene" : "Lock Current Scene") {
                appState.toggleLockCurrentScene()
            }
            .keyboardShortcut("l", modifiers: [.shift, .command])

            Divider()

            Button("Previous Scene") { appState.selectPreviousScene() }
                .keyboardShortcut(.leftArrow, modifiers: [.command])

            Button("Next Scene") { appState.selectNextScene() }
                .keyboardShortcut(.rightArrow, modifiers: [.command])

            Button("Last Used Scene") { appState.selectLastUsedScene() }
                .keyboardShortcut(.delete, modifiers: [.command])

            Divider()

            Button("Save Current Scene...") {
                appState.exportSceneToFile()
            }
            Button("Open Scene...") {
                appState.importSingleSceneFromFile()
            }

            Divider()

            Button("Save All Scenes...") {
                appState.exportAllScenesToFile()
            }
            Button("Open Scenes...") {
                appState.importAllScenesFromFile()
            }
        }

        // Source Menu
        CommandMenu("Source") {
            Button("Blank Mode") { appState.setSourceMode(.blank) }
                .keyboardShortcut("b", modifiers: [.shift, .command])

            Button("Camera Mode") { appState.setSourceMode(.camera) }
                .keyboardShortcut("l", modifiers: [.command])

            Button("Screen Share Mode") { appState.setSourceMode(.screenShare) }
                .keyboardShortcut("s", modifiers: [.command])

            Divider()

            Button("Composite → Choose Video File...") { appState.choosePrimaryVideoFile() }
                .keyboardShortcut("o", modifiers: [.command])

            Button("Composite → Play Most Recent Video") { appState.playMostRecentVideoFile() }
                .keyboardShortcut("r", modifiers: [.command])

            Button("Composite → Resume Last Video") { appState.togglePrimaryVideoPlayPause() }
                .keyboardShortcut("r", modifiers: [.option, .command])
        }

        // Camera & Mic Menu
        CommandMenu("Camera & Mic") {
            Button("Show Camera Switcher Window") { openWindow(id: CamSlammWindowID.cameraSwitcher) }
                .keyboardShortcut(";", modifiers: [.shift, .command])

            Button("Show Camera Effects Window") { openWindow(id: CamSlammWindowID.cameraEffects) }

            Button("Select All Cameras (Split Screen)") { appState.selectAllCamerasSplitScreen() }
                .keyboardShortcut("a", modifiers: [.option, .command])

            Button("Add Camera Picture-in-Picture") { appState.addCameraPiPOverlay(scope: .scene) }
                .keyboardShortcut("p", modifiers: [.shift, .command])

            Divider()

            Button("Mute / Unmute Primary Microphone") { appState.toggleMutePrimaryMic() }
                .keyboardShortcut("m", modifiers: [.shift, .command])
        }

        // Window Panels, Window Layout & Move All Windows To
        CommandGroup(after: .windowList) {
            Divider()

            Button("Scenes Window") { openWindow(id: CamSlammWindowID.scenes) }

            Button("Compositing Window") { openWindow(id: CamSlammWindowID.overlays) }
                .keyboardShortcut("]", modifiers: [.command])

            Button("Sound Levels Window") { openWindow(id: CamSlammWindowID.soundLevels) }
                .keyboardShortcut("=", modifiers: [.command])

            Button("Hide / Show Window Controls") {
                appState.isChromeHiddenByToggle.toggle()
            }
            .keyboardShortcut("h", modifiers: [.control, .option])

            Divider()

            Menu("Window Layout") {
                Button("New Window Layout") {
                    let name = "Layout \(appState.windowLayoutManager.savedLayouts.count + 1)"
                    _ = appState.windowLayoutManager.saveCurrentLayout(name: name)
                }

                if !appState.windowLayoutManager.savedLayouts.isEmpty {
                    Divider()
                    ForEach(appState.windowLayoutManager.savedLayouts) { layout in
                        Button(layout.name) {
                            appState.windowLayoutManager.applyLayout(layout)
                        }
                    }
                }
            }

            Menu("Move All Windows To") {
                ForEach(Array(NSScreen.screens.enumerated()), id: \.offset) { idx, screen in
                    Button(screen.localizedName.isEmpty ? "Display \(idx + 1)" : screen.localizedName) {
                        appState.windowLayoutManager.moveAllWindows(to: screen)
                    }
                }
            }
        }
    }
}

// MARK: - Floating Studio Window Helper

private struct FloatingWindowAccessor: NSViewRepresentable {
    func makeNSView(context: Context) -> FloatingWindowHostView {
        FloatingWindowHostView()
    }

    func updateNSView(_ nsView: FloatingWindowHostView, context: Context) {
        nsView.configureWindowIfNeeded()
    }
}

private final class FloatingWindowHostView: NSView {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        configureWindowIfNeeded()
    }

    func configureWindowIfNeeded() {
        guard let window else { return }
        if window.level != .floating {
            window.level = .floating
        }
        window.hidesOnDeactivate = false
        window.collectionBehavior.insert(.fullScreenAuxiliary)
    }
}

private extension View {
    func floatingStudioWindow() -> some View {
        background(FloatingWindowAccessor())
    }
}
