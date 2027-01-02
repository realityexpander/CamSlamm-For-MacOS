import AppKit
import SwiftUI

@main
struct CamSlammApp: App {
    @State private var appState = AppState()

    var body: some SwiftUI.Scene {
        // Main Studio Window (single instance, non-closable)
        Window("CamSlamm", id: CamSlammWindowID.main) {
            MainStudioWindowView(appState: appState)
        }
        .commands {
            CamSlammCommands(appState: appState)
            CamSlammStreamCommands(appState: appState)
            CamSlammHelpCommands()
        }

        // Note: Scenes, Compositing, Sound Levels, Camera Switcher, and Camera Effects
        // are managed as thin-titlebar floating NSPanels via FloatingPanelManager.

        Window("Upload Queue", id: CamSlammWindowID.uploadQueue) {
            UploadQueueWindowView(appState: appState)
        }
        .defaultSize(width: 880, height: 580)

        Window("Preferences", id: CamSlammWindowID.preferences) {
            PreferencesWindowView(appState: appState)
        }
        .windowStyle(.titleBar)
        .defaultSize(width: 700, height: 500)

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
        CommandGroup(after: .appInfo) {
            Button("Check for Update...") {
                AppUpdateChecker.shared.presentCheckForUpdatesUI()
            }
        }

        // Remove "New CamSlamm Window" since Main Studio is a single non-closable window.
        CommandGroup(replacing: .newItem) {}

        // Replace macOS File -> Save so ⌘S cleanly triggers Screen Share Mode.
        CommandGroup(replacing: .saveItem) {
            Button("Start Recording") {
                appState.startRecording()
            }
            .keyboardShortcut("n", modifiers: [.option, .shift, .command])
            .disabled(appState.recordingSnapshot.state != .idle)

            Button("End Recording") {
                appState.endRecording()
            }
            .keyboardShortcut("n", modifiers: [.option, .command])
            .disabled(appState.recordingSnapshot.state == .idle)

            Button(appState.recordingSnapshot.state == .paused ? "Resume Recording" : "Pause Recording") {
                appState.togglePauseRecording()
            }
            .keyboardShortcut("p", modifiers: [.command])
            .disabled(appState.recordingSnapshot.state == .idle)

            Divider()

            Button(appState.presentation.isPreviewMode ? "Publish Preview Mode" : "Enter Preview Mode") {
                if appState.presentation.isPreviewMode {
                    appState.publishPreviewMode()
                } else {
                    appState.enterPreviewMode()
                }
            }
            .keyboardShortcut(.return, modifiers: [.command])

            Button("Cancel Preview Edits") {
                appState.cancelPreviewMode()
            }
            .keyboardShortcut(.escape, modifiers: [.command])
            .disabled(!appState.presentation.isPreviewMode)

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
                let created = appState.createProfile(name: "Profile \(appState.profiles.count + 1)")
                appState.inspectedProfileID = created.id
                openWindow(id: CamSlammWindowID.profileInfo)
            }
            Button("Choose Profile...") {
                appState.openPreferences(tab: .profiles)
                openWindow(id: CamSlammWindowID.preferences)
            }
            Button("Save Profile to file...") {
                appState.exportActiveProfileToFile()
            }
            Button("Open Profile from file...") {
                appState.importProfileFromFile()
            }

            Divider()

            Button("Recheck Media Links") {
                appState.recheckMediaLinks(promptIfStillMissing: true)
            }

            Divider()

            Button("Close Window") {
                if let key = NSApp.keyWindow,
                   key.identifier?.rawValue != CamSlammWindowID.main,
                   key.styleMask.contains(.closable) {
                    key.performClose(nil)
                }
            }
            .keyboardShortcut("w", modifiers: [.command])
        }

        // Preferences (⌘,), Studio Permissions & Subscription / Free Trial Status
        CommandGroup(replacing: .appSettings) {
            Button("Preferences...") {
                appState.openPreferences()
                openWindow(id: CamSlammWindowID.preferences)
            }
            .keyboardShortcut(",", modifiers: [.command])

            Button("Studio Permissions...") {
                appState.showPermissionsSheet = true
            }

            Divider()

            if let statusTitle = appState.subscriptionManager.menuStatusItemTitle {
                Button(statusTitle) {
                    appState.openPreferences(tab: .subscription)
                    openWindow(id: CamSlammWindowID.preferences)
                }
            }

            Button(appState.subscriptionManager.menuActionItemTitle) {
                appState.openPreferences(tab: .subscription)
                openWindow(id: CamSlammWindowID.preferences)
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

            Button("Delete") {
                if NSApp.keyWindow?.firstResponder is NSTextView {
                    NSApp.sendAction(#selector(NSResponder.deleteForward(_:)), to: nil, from: nil)
                } else {
                    appState.deleteSelectedLayer()
                }
            }
            .keyboardShortcut(.deleteForward, modifiers: [])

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
            .keyboardShortcut("d", modifiers: [.command])
            .disabled(appState.selectedLayerIDs.isEmpty)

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

            Button(appState.isInSizeMode ? "Finish Size" : "Finish Crop") {
                if let responder = NSApp.keyWindow?.firstResponder,
                   (responder is NSText || responder is NSTextView || responder is NSTextField) {
                    NSApp.sendAction(#selector(NSResponder.insertNewline(_:)), to: nil, from: nil)
                } else if appState.isInSizeMode {
                    appState.finishSizeMode()
                } else if appState.isInCropMode {
                    appState.exitCropMode(commit: true)
                }
            }
            .keyboardShortcut(.return, modifiers: [])
            .disabled(!appState.isInCropMode && !appState.isInSizeMode)

            Button(
                appState.isInCropMode
                    ? "Revert Crop"
                    : (!appState.selectedLayerIDs.isEmpty
                        ? (appState.selectedLayerIDs.count > 1 ? "Deselect Layers" : "Deselect Layer")
                        : (appState.presentation.isPreviewMode ? "Cancel Preview Edits" : "Deselect Layer"))
            ) {
                if let responder = NSApp.keyWindow?.firstResponder,
                   (responder is NSText || responder is NSTextView || responder is NSTextField) {
                    NSApp.sendAction(#selector(NSResponder.cancelOperation(_:)), to: nil, from: nil)
                } else if appState.isInCropMode {
                    appState.revertCropMode()
                } else if !appState.selectedLayerIDs.isEmpty {
                    appState.clearLayerSelection()
                } else if appState.presentation.isPreviewMode {
                    appState.cancelPreviewMode()
                } else {
                    appState.clearLayerSelection()
                }
            }
            .keyboardShortcut(.escape, modifiers: [])
            .disabled(!appState.isInCropMode && !appState.presentation.isPreviewMode && appState.selectedLayerIDs.isEmpty)

            Button("Make Layer Larger") {
                appState.resizeSelectedOverlay(scaleFactor: 1.1)
            }
            .keyboardShortcut("=", modifiers: [.shift, .command])

            Button("Make Layer Smaller") {
                appState.resizeSelectedOverlay(scaleFactor: 0.9)
            }
            .keyboardShortcut("-", modifiers: [.command])

            Divider()

            let layerNoun = appState.selectedLayerIDs.count > 1 ? "Layers" : "Layer"
            let canEditCompositeLayers = appState.hasCompositeLayerSelection

            Button("Move \(layerNoun) Up") {
                appState.moveSelectedLayersUp()
            }
            .keyboardShortcut("[", modifiers: [.command])
            .disabled(!canEditCompositeLayers)

            Button("Move \(layerNoun) Down") {
                appState.moveSelectedLayersDown()
            }
            .keyboardShortcut("]", modifiers: [.command])
            .disabled(!canEditCompositeLayers)

            Button("Send \(layerNoun) to Front") {
                appState.sendSelectedLayersToFront()
            }
            .keyboardShortcut("[", modifiers: [.shift, .command])
            .disabled(!canEditCompositeLayers)

            Button("Send \(layerNoun) to Back") {
                appState.sendSelectedLayersToBack()
            }
            .keyboardShortcut("]", modifiers: [.shift, .command])
            .disabled(!canEditCompositeLayers)

            Button("\(appState.selectedLayersAllHidden ? "Show" : "Hide") \(layerNoun)") {
                appState.toggleHideSelectedLayers()
            }
            .keyboardShortcut("h", modifiers: [.shift, .command])
            .disabled(!canEditCompositeLayers)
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

            Button("Save Current Scene to File...") {
                appState.exportSceneToFile()
            }
            Button("Export Shareable Scene Folder...") {
                appState.exportShareableSceneFolder()
            }
            Button("Open Scene from File...") {
                appState.importSingleSceneFromFile()
            }

            Divider()

            Button("Save All Scenes to File...") {
                appState.exportAllScenesToFile()
            }
            Button("Open Scenes from File...") {
                appState.importAllScenesFromFile()
            }
        }

        // Source Menu
        CommandMenu("Source") {
            Button {
                appState.setSourceMode(.blank)
            } label: {
                Label("Blank Mode", systemImage: "rectangle.inset.filled")
            }
            .keyboardShortcut("b", modifiers: [.shift, .command])

            Button {
                appState.setSourceMode(.camera)
            } label: {
                Label("Camera Mode", systemImage: "video.fill")
            }
            .keyboardShortcut("l", modifiers: [.command])

            Button {
                appState.setSourceMode(.screenShare)
            } label: {
                Label("Screen Share Mode", systemImage: "display")
            }
            .keyboardShortcut("s", modifiers: [.command])

            Button {
                appState.setSourceMode(.videoFile)
            } label: {
                Label("Composite Mode", systemImage: "square.3.layers.3d")
            }
            .keyboardShortcut("c", modifiers: [.shift, .command])

            Divider()

            Button("Composite → Choose Video File...") { appState.choosePrimaryVideoFile() }
                .keyboardShortcut("o", modifiers: [.command])

            Button("Composite → Play Most Recent Video") { appState.playMostRecentVideoFile() }
                .keyboardShortcut("r", modifiers: [.command])

            Button("Composite → Resume Last Video") { appState.togglePrimaryVideoPlayPause() }
                .keyboardShortcut("r", modifiers: [.option, .command])
        }

        // Camera & Sound Menu
        CommandMenu("Camera & Sound") {
            Button {
                FloatingPanelManager.shared.showPanel(id: CamSlammWindowID.cameraSwitcher, appState: appState)
            } label: {
                Label("Show Camera Switcher Window", systemImage: "video.fill")
            }
            .keyboardShortcut(";", modifiers: [.shift, .command])

            Button {
                FloatingPanelManager.shared.showPanel(id: CamSlammWindowID.cameraEffects, appState: appState)
            } label: {
                Label("Show Camera Effects Window", systemImage: "camera.filters")
            }
            .keyboardShortcut(";", modifiers: [.command])

            Button("Select All Cameras (Split Screen)") { appState.selectAllCamerasSplitScreen() }
                .keyboardShortcut("a", modifiers: [.option, .command])

            Button {
                appState.addCameraPiPOverlay(scope: .scene)
            } label: {
                Label("Add Camera Picture-in-Picture", systemImage: "pip")
            }
            .keyboardShortcut("p", modifiers: [.shift, .command])

            Divider()

            Button {
                FloatingPanelManager.shared.showPanel(id: CamSlammWindowID.soundEffects, appState: appState)
            } label: {
                Label("Show Sound Effects Window", systemImage: "music.note.list")
            }

            Button {
                FloatingPanelManager.shared.showPanel(id: CamSlammWindowID.soundLevels, appState: appState)
            } label: {
                Label("Show Sound Levels Window", systemImage: "waveform")
            }

            Divider()

            Button(appState.isMasterMixMuted ? "Unmute Master Mix Audio" : "Mute Master Mix Audio") {
                appState.toggleMuteMasterMix()
            }
            .keyboardShortcut("m", modifiers: [.option, .command])

            Button(appState.isPrimaryMicMuted ? "Unmute Primary Mic Audio" : "Mute Primary Mic Audio") {
                appState.toggleMutePrimaryMic()
            }
            .keyboardShortcut("m", modifiers: [.shift, .command])

            Button("Stop Sound Effect, Actions & Transitions") { appState.stopAllActionsAndTransitions() }
                .keyboardShortcut(".", modifiers: [.command])

            Button("Pause / Continue Recent Sound Effect") { appState.togglePauseMostRecentSoundEffect() }
                .keyboardShortcut(".", modifiers: [.option, .command])
        }

        // Window Panels, Window Layout & Move All Windows To
        CommandGroup(after: .windowList) {
            Divider()

            Button {
                FloatingPanelManager.shared.showPanel(id: CamSlammWindowID.scenes, appState: appState)
            } label: {
                Label("Scenes Window", systemImage: "rectangle.stack")
            }
            .keyboardShortcut("[", modifiers: [.option, .command])

            Button {
                FloatingPanelManager.shared.showPanel(id: CamSlammWindowID.overlays, appState: appState)
            } label: {
                Label("Compositing Window", systemImage: "square.3.layers.3d")
            }
            .keyboardShortcut("]", modifiers: [.option, .command])

            Button {
                FloatingPanelManager.shared.showPanel(id: CamSlammWindowID.soundLevels, appState: appState)
            } label: {
                Label("Sound Levels Window", systemImage: "waveform")
            }
            .keyboardShortcut("'", modifiers: [.command])

            Button {
                FloatingPanelManager.shared.showPanel(id: CamSlammWindowID.soundEffects, appState: appState)
            } label: {
                Label("Sound Effects Window", systemImage: "music.note.list")
            }
            .keyboardShortcut("=", modifiers: [.command])

            Button {
                FloatingPanelManager.shared.showPanel(id: CamSlammWindowID.textSettings, appState: appState)
            } label: {
                Label("Text Settings Window", systemImage: "character.textbox")
            }
            .keyboardShortcut("t", modifiers: [.command])

            Button {
                FloatingPanelManager.shared.showPanel(id: CamSlammWindowID.liveMonitor, appState: appState)
            } label: {
                Label("Live Monitor Window", systemImage: "tv")
            }
            .keyboardShortcut("e", modifiers: [.command])

            Button("Live Comments Window") {
                FloatingPanelManager.shared.showPanel(id: CamSlammWindowID.liveComments, appState: appState)
            }
                .keyboardShortcut("c", modifiers: [.option, .command])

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

private struct CamSlammStreamCommands: Commands {
    @Bindable var appState: AppState

    var body: some Commands {
        CommandMenu("Stream") {
            Button("Go Live...") {
                appState.showStreamSetupSheet = true
            }
            .keyboardShortcut("l", modifiers: [.option, .shift, .command])
            .disabled(appState.streamSnapshot.state.isActive)

            Button("End Stream...") {
                appState.requestEndLiveStream()
            }
            .keyboardShortcut("l", modifiers: [.option, .command])
            .disabled(!appState.streamSnapshot.state.isActive)

            Divider()

            Button("Test Connection...") {
                appState.openStreamConnectionTest()
            }
            .keyboardShortcut("t", modifiers: [.option, .command])
            .disabled(appState.streamSnapshot.state.isActive)

            Divider()

            Button("Show Live Comments") {
                FloatingPanelManager.shared.showPanel(id: CamSlammWindowID.liveComments, appState: appState)
            }
        }
    }
}

private struct CamSlammHelpCommands: Commands {
    var body: some Commands {
        CommandGroup(replacing: .help) {
            Button("CamSlamm Help") {
                if let url = URL(string: "https://realityexpander.github.io/CamSlamm-For-MacOS/USER_DOCS.html") {
                    NSWorkspace.shared.open(url)
                }
            }
            .keyboardShortcut("?", modifiers: [.command])
        }
    }
}
