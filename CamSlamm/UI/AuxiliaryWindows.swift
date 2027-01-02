import AppKit
import AVFoundation
import CoreImage
import os
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 1. Scenes Window

private enum SceneListRowTarget: Hashable, Sendable {
    case scene(UUID)
    case folderHeader(UUID)
    case topLevelFooter
    case trashTarget
}

private struct SceneRowFramesPreferenceKey: PreferenceKey {
    static let defaultValue: [SceneListRowTarget: CGRect] = [:]
    static func reduce(value: inout [SceneListRowTarget: CGRect], nextValue: () -> [SceneListRowTarget: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

private struct SceneDropTarget: Equatable {
    let folderID: UUID?
    let beforeSceneID: UUID?
    let indicatorY: CGFloat?
    let highlightedFolderID: UUID?
}

@MainActor
private final class SceneDragModifierMonitor {
    private struct MonitorBox: @unchecked Sendable {
        var flagsToken: Any?
        var keyToken: Any?
    }

    private nonisolated let box = OSAllocatedUnfairLock(initialState: MonitorBox())

    func install(
        onOptionChanged: @escaping @MainActor (Bool) -> Void,
        onEscape: @escaping @MainActor () -> Void
    ) {
        remove()
        let flagsToken = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { event in
            let isOpt = event.modifierFlags.contains(.option)
            MainActor.assumeIsolated {
                onOptionChanged(isOpt)
            }
            return event
        }
        let keyToken = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 {
                MainActor.assumeIsolated {
                    onEscape()
                }
                return nil
            }
            return event
        }
        box.withLockUnchecked { state in
            state.flagsToken = flagsToken
            state.keyToken = keyToken
        }
    }

    func remove() {
        let (f, k) = box.withLockUnchecked { state -> (Any?, Any?) in
            let pair = (state.flagsToken, state.keyToken)
            state.flagsToken = nil
            state.keyToken = nil
            return pair
        }
        if let f { NSEvent.removeMonitor(f) }
        if let k { NSEvent.removeMonitor(k) }
    }

    deinit {
        let (f, k) = box.withLockUnchecked { state -> (Any?, Any?) in
            let pair = (state.flagsToken, state.keyToken)
            state.flagsToken = nil
            state.keyToken = nil
            return pair
        }
        if let f { NSEvent.removeMonitor(f) }
        if let k { NSEvent.removeMonitor(k) }
    }
}

@MainActor
private final class SceneHotkeyCaptureMonitor {
    private struct MonitorBox: @unchecked Sendable {
        var token: Any?
    }

    private nonisolated let box = OSAllocatedUnfairLock(initialState: MonitorBox())

    func start(
        onCaptured: @escaping @MainActor (SoundEffectHotkey) -> Void,
        onCancel: @escaping @MainActor () -> Void
    ) {
        stop()
        let token = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 {
                MainActor.assumeIsolated { onCancel() }
                return nil
            }
            if let hotkey = KeyboardShortcutMonitor.makeSoundHotkey(
                keyCode: event.keyCode,
                modifierFlags: event.modifierFlags,
                charactersIgnoringModifiers: event.charactersIgnoringModifiers
            ) {
                MainActor.assumeIsolated { onCaptured(hotkey) }
                return nil
            }
            return nil
        }
        box.withLockUnchecked { $0.token = token }
    }

    func stop() {
        let token = box.withLockUnchecked { state -> Any? in
            let current = state.token
            state.token = nil
            return current
        }
        if let token { NSEvent.removeMonitor(token) }
    }

    deinit {
        let token = box.withLockUnchecked { state -> Any? in
            let current = state.token
            state.token = nil
            return current
        }
        if let token { NSEvent.removeMonitor(token) }
    }
}

private struct IdentifiableSceneID: Identifiable {
    let id: UUID
}

public struct ScenesWindowView: View {
    @Bindable var appState: AppState
    @State private var scenePendingDelete: Scene?
    @State private var hotkeyEditingScene: IdentifiableSceneID?
    @State private var renamingFolderID: UUID?
    @State private var folderRenameDraft: String = ""
    @State private var renamingSceneID: UUID?
    @State private var sceneRenameDraft: String = ""
    @State private var showDuplicateSceneNameAlert: Bool = false

    // Multi-selection state
    @State private var selectedSceneIDs: Set<UUID> = []
    @State private var selectionAnchorSceneID: UUID?

    // Drag & Drop state
    @State private var rowFrames: [SceneListRowTarget: CGRect] = [:]
    @State private var draggingSceneID: UUID?
    @State private var dragLocation: CGPoint = .zero
    @State private var isOptionCopyDrag: Bool = false
    @State private var isHoveringTrashDrop: Bool = false
    @State private var currentDropTarget: SceneDropTarget?
    @State private var dragModifierMonitor = SceneDragModifierMonitor()

    public init(appState: AppState) {
        self.appState = appState
    }

    private var searchQuery: String {
        appState.activeSceneSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var filteredScenes: [Scene] {
        guard !searchQuery.isEmpty else { return appState.activeProfile.scenes }
        return appState.activeProfile.scenes.filter { $0.name.localizedCaseInsensitiveContains(searchQuery) }
    }

    private var topLevelScenes: [Scene] {
        let validFolderIDs = Set(appState.activeProfile.sceneFolders.map(\.id))
        return filteredScenes.filter { scene in
            guard let fid = scene.folderID else { return true }
            return !validFolderIDs.contains(fid)
        }
    }

    private func scenes(in folder: SceneFolder) -> [Scene] {
        filteredScenes.filter { $0.folderID == folder.id }
    }

    private var visibleScenesInOrder: [Scene] {
        var result: [Scene] = topLevelScenes
        for folder in appState.activeProfile.sceneFolders where folder.isExpanded || !searchQuery.isEmpty {
            result.append(contentsOf: scenes(in: folder))
        }
        return result
    }

    private var effectiveSelectedSceneIDs: Set<UUID> {
        let validIDs = Set(appState.activeProfile.scenes.map(\.id))
        let pruned = selectedSceneIDs.intersection(validIDs)
        return pruned.isEmpty ? [appState.editableScene.id] : pruned
    }

    private var effectiveSelectedScenes: [Scene] {
        let ids = effectiveSelectedSceneIDs
        let matched = appState.activeProfile.scenes.filter { ids.contains($0.id) }
        return matched.isEmpty ? [appState.editableScene] : matched
    }

    private func draggedSceneIDs(for draggedID: UUID) -> Set<UUID> {
        if effectiveSelectedSceneIDs.contains(draggedID) && effectiveSelectedSceneIDs.count > 1 {
            return effectiveSelectedSceneIDs
        }
        return [draggedID]
    }

    private func openTransitionsPanel(for scene: Scene) {
        selectedSceneIDs = [scene.id]
        selectionAnchorSceneID = scene.id
        if appState.editableScene.id != scene.id {
            appState.selectScene(scene)
        }
        appState.sceneTransitionsPanelSceneID = scene.id
        FloatingPanelManager.shared.showPanel(id: CamSlammWindowID.sceneTransitions, appState: appState)
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack {
                TextField("Search Scenes...", text: $appState.activeSceneSearchText)
                    .textFieldStyle(.roundedBorder)
            }
            .padding(10)

            Divider()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(topLevelScenes) { scene in
                        sceneRow(scene, indented: false)
                    }

                    ForEach(appState.activeProfile.sceneFolders) { folder in
                        let children = scenes(in: folder)
                        if searchQuery.isEmpty || !children.isEmpty {
                            folderHeaderRow(folder, sceneCount: children.count)
                            if folder.isExpanded || !searchQuery.isEmpty {
                                ForEach(children) { scene in
                                    sceneRow(scene, indented: true)
                                }
                            }
                        }
                    }

                    // Bottom drop zone so scenes inside folders can always be dragged back to top-level
                    if draggingSceneID != nil {
                        HStack {
                            Spacer()
                            Text("Drop here for Top Level")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                        .frame(height: 26)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(
                                    (!isHoveringTrashDrop && currentDropTarget?.folderID == nil && currentDropTarget?.beforeSceneID == nil)
                                        ? Color.accentColor
                                        : Color.secondary.opacity(0.25),
                                    style: StrokeStyle(lineWidth: 1, dash: [4, 3])
                                )
                        )
                        .padding(.top, 4)
                        .background(
                            GeometryReader { geo in
                                Color.clear.preference(
                                    key: SceneRowFramesPreferenceKey.self,
                                    value: [.topLevelFooter: geo.frame(in: .named("scenesList"))]
                                )
                            }
                        )
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
            }

            Divider()

            HStack(spacing: 8) {
                Button {
                    appState.createEmptyScene()
                    selectedSceneIDs = [appState.editableScene.id]
                    selectionAnchorSceneID = appState.editableScene.id
                } label: {
                    Image(systemName: "plus")
                }
                .help("New Empty Scene (⌘B)")

                Button {
                    appState.duplicateCurrentScene()
                    selectedSceneIDs = [appState.editableScene.id]
                    selectionAnchorSceneID = appState.editableScene.id
                } label: {
                    Image(systemName: "plus.square.on.square")
                }
                .help("Duplicate Current Scene (⌘D)")

                Button {
                    appState.createSceneFolder()
                } label: {
                    Image(systemName: "folder.badge.plus")
                }
                .help("New Scene Folder")

                Menu {
                    Button("Save Selected Scene(s) as File(s)…") {
                        appState.exportScenesAsFiles(effectiveSelectedScenes)
                    }
                    Button("Export Shareable Scene Folder...") {
                        appState.exportShareableSceneFolder(effectiveSelectedScenes.first ?? appState.editableScene)
                    }
                    Button("Load Scene File(s)...") {
                        appState.loadSceneFiles()
                    }
                    Divider()
                    Button("Save All Scenes as Files...") {
                        appState.exportScenesAsFiles(appState.activeProfile.scenes)
                    }
                } label: {
                    Image(systemName: "doc")
                }
                .help("Save or Load Scene Files")

                Spacer()

                Button(role: .destructive) {
                    scenePendingDelete = appState.editableScene
                } label: {
                    Image(systemName: "trash")
                        .foregroundStyle(isHoveringTrashDrop ? Color.white : (appState.activeProfile.scenes.count <= 1 ? Color.secondary.opacity(0.4) : Color.primary))
                        .padding(4)
                        .background(
                            RoundedRectangle(cornerRadius: 5)
                                .fill(isHoveringTrashDrop ? Color.red : Color.clear)
                        )
                }
                .disabled(appState.activeProfile.scenes.count <= 1)
                .help("Delete Current Scene (or drag scene(s) here to delete immediately)")
                .background(
                    GeometryReader { geo in
                        Color.clear.preference(
                            key: SceneRowFramesPreferenceKey.self,
                            value: [.trashTarget: geo.frame(in: .named("scenesList"))]
                        )
                    }
                )
            }
            .padding(8)
        }
        .coordinateSpace(name: "scenesList")
        .onPreferenceChange(SceneRowFramesPreferenceKey.self) { frames in
            rowFrames = frames
        }
        .overlay(alignment: .topLeading) {
            // Dividing-line drop insertion indicator
            if draggingSceneID != nil, !isHoveringTrashDrop, let y = currentDropTarget?.indicatorY {
                HStack(spacing: 0) {
                    Circle()
                        .fill(isOptionCopyDrag ? Color.green : Color.accentColor)
                        .frame(width: 6, height: 6)
                    Rectangle()
                        .fill(isOptionCopyDrag ? Color.green : Color.accentColor)
                        .frame(height: 2)
                }
                .padding(.horizontal, 8)
                .offset(y: max(0, y - 3))
                .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .topLeading) {
            // Floating drag badge (red trash on hover, green "+" on Option-copy, or scene name)
            if let draggedID = draggingSceneID,
               let draggedScene = appState.activeProfile.scenes.first(where: { $0.id == draggedID }) {
                let count = draggedSceneIDs(for: draggedID).count
                HStack(spacing: 6) {
                    if isHoveringTrashDrop && !isOptionCopyDrag {
                        Image(systemName: "trash.fill")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(.white)
                    } else if isOptionCopyDrag {
                        Image(systemName: "plus.circle.fill")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white, .green)
                    } else {
                        Image(systemName: iconForSourceMode(draggedScene.sourceMode))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Text(
                        (isHoveringTrashDrop && !isOptionCopyDrag)
                            ? (count > 1 ? "Delete \(count) Scenes" : "Delete \(draggedScene.name)")
                            : (isOptionCopyDrag ? "Copy \(draggedScene.name)" : (count > 1 ? "\(count) Scenes" : draggedScene.name))
                    )
                    .font(.caption.weight(.medium))
                    .foregroundStyle((isHoveringTrashDrop && !isOptionCopyDrag) ? Color.white : Color.primary)
                    .lineLimit(1)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill((isHoveringTrashDrop && !isOptionCopyDrag) ? AnyShapeStyle(Color.red) : AnyShapeStyle(.ultraThinMaterial))
                        .shadow(color: .black.opacity(0.25), radius: 4, y: 2)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(
                            (isHoveringTrashDrop && !isOptionCopyDrag)
                                ? Color.red
                                : (isOptionCopyDrag ? Color.green : Color.accentColor),
                            lineWidth: 1
                        )
                )
                .offset(x: max(8, dragLocation.x + 12), y: max(4, dragLocation.y - 14))
                .allowsHitTesting(false)
            }
        }
        .frame(minWidth: 280, minHeight: 340)
        .onAppear {
            if selectedSceneIDs.isEmpty {
                selectedSceneIDs = [appState.editableScene.id]
                selectionAnchorSceneID = appState.editableScene.id
            }
        }
        .onChange(of: appState.editableScene.id) { _, newID in
            if !selectedSceneIDs.contains(newID) {
                selectedSceneIDs = [newID]
                selectionAnchorSceneID = newID
            }
        }
        .onDisappear {
            cancelSceneDrag()
        }
        .sheet(item: $hotkeyEditingScene) { item in
            SceneHotkeySheet(appState: appState, sceneID: item.id)
        }
        .alert(
            "Delete Scene?",
            isPresented: Binding(
                get: { scenePendingDelete != nil },
                set: { if !$0 { scenePendingDelete = nil } }
            ),
            presenting: scenePendingDelete
        ) { target in
            Button("Cancel", role: .cancel) {
                scenePendingDelete = nil
            }
            Button("OK") {
                let id = target.id
                scenePendingDelete = nil
                appState.deleteScene(id: id)
                selectedSceneIDs.remove(id)
            }
            .keyboardShortcut(.defaultAction)
        } message: { target in
            Text("Are you sure you want to delete \(target.name)?")
        }
        .alert("Scene name exists, choose another name.", isPresented: $showDuplicateSceneNameAlert) {
            Button("OK") {
                showDuplicateSceneNameAlert = false
            }
            .keyboardShortcut(.defaultAction)
        }
    }

    @ViewBuilder
    private func folderHeaderRow(_ folder: SceneFolder, sceneCount: Int) -> some View {
        let isDropHighlighted = !isHoveringTrashDrop && currentDropTarget?.highlightedFolderID == folder.id
        HStack(spacing: 6) {
            Button {
                appState.toggleSceneFolderExpanded(id: folder.id)
            } label: {
                Image(systemName: folder.isExpanded ? "chevron.down" : "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 12)
            }
            .buttonStyle(.plain)

            Image(systemName: "folder.fill")
                .font(.caption)
                .foregroundStyle(.secondary)

            if renamingFolderID == folder.id {
                TextField("Folder Name", text: $folderRenameDraft, onCommit: {
                    appState.renameSceneFolder(id: folder.id, name: folderRenameDraft)
                    renamingFolderID = nil
                })
                .textFieldStyle(.roundedBorder)
                .font(.subheadline)
                .onExitCommand {
                    renamingFolderID = nil
                }
            } else {
                Text(folder.name)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
            }

            Spacer()

            Text("\(sceneCount)")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Capsule().fill(Color.secondary.opacity(0.15)))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isDropHighlighted ? (isOptionCopyDrag ? Color.green.opacity(0.18) : Color.accentColor.opacity(0.18)) : Color.secondary.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(
                    isDropHighlighted ? (isOptionCopyDrag ? Color.green : Color.accentColor) : Color.clear,
                    lineWidth: 1.5
                )
        )
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            folderRenameDraft = folder.name
            renamingFolderID = folder.id
        }
        .onTapGesture {
            appState.toggleSceneFolderExpanded(id: folder.id)
        }
        .contextMenu {
            Button("Rename Folder...") {
                folderRenameDraft = folder.name
                renamingFolderID = folder.id
            }
            Button("Delete Folder", role: .destructive) {
                appState.deleteSceneFolder(id: folder.id)
            }
        }
        .background(
            GeometryReader { geo in
                Color.clear.preference(
                    key: SceneRowFramesPreferenceKey.self,
                    value: [.folderHeader(folder.id): geo.frame(in: .named("scenesList"))]
                )
            }
        )
    }

    private func handleSceneTap(_ scene: Scene) {
        let flags = NSEvent.modifierFlags
        if flags.contains(.command) {
            var next = effectiveSelectedSceneIDs
            if next.contains(scene.id) {
                if next.count > 1 {
                    next.remove(scene.id)
                }
            } else {
                next.insert(scene.id)
                appState.selectScene(scene)
            }
            selectedSceneIDs = next
            selectionAnchorSceneID = scene.id
        } else if flags.contains(.shift) {
            let ordered = visibleScenesInOrder
            let anchorID = selectionAnchorSceneID ?? appState.editableScene.id
            if let aIdx = ordered.firstIndex(where: { $0.id == anchorID }),
               let bIdx = ordered.firstIndex(where: { $0.id == scene.id }) {
                let lo = min(aIdx, bIdx)
                let hi = max(aIdx, bIdx)
                selectedSceneIDs = Set(ordered[lo...hi].map(\.id))
            } else {
                selectedSceneIDs = [scene.id]
            }
            appState.selectScene(scene)
        } else {
            selectedSceneIDs = [scene.id]
            selectionAnchorSceneID = scene.id
            appState.selectScene(scene)
        }
    }

    private func commitSceneRename(for scene: Scene) {
        let result = appState.renameScene(id: scene.id, newName: sceneRenameDraft)
        switch result {
        case .renamed, .unchanged, .empty:
            renamingSceneID = nil
        case .duplicate:
            showDuplicateSceneNameAlert = true
            // Keep renamingSceneID active so the user can enter a unique name or press Esc to cancel
        }
    }

    @ViewBuilder
    private func sceneRow(_ scene: Scene, indented: Bool) -> some View {
        let isActive = scene.id == appState.editableScene.id
        let isSelected = effectiveSelectedSceneIDs.contains(scene.id)
        let isBeingDragged = draggingSceneID.map { draggedSceneIDs(for: $0).contains(scene.id) } ?? false
        let isRenaming = renamingSceneID == scene.id

        HStack(spacing: 6) {
            Image(systemName: iconForSourceMode(scene.sourceMode))
                .foregroundStyle(.secondary)
                .frame(width: 16)

            if isRenaming {
                TextField("Scene Name", text: $sceneRenameDraft, onCommit: {
                    commitSceneRename(for: scene)
                })
                .textFieldStyle(.roundedBorder)
                .font(.subheadline)
                .onChange(of: sceneRenameDraft) { _, newVal in
                    if newVal.count > AppState.maxLayerNameLength {
                        sceneRenameDraft = String(newVal.prefix(AppState.maxLayerNameLength))
                    }
                }
                .onExitCommand {
                    renamingSceneID = nil
                }
            } else {
                Text(scene.name)
                    .fontWeight(isActive ? .semibold : .regular)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            Button {
                openTransitionsPanel(for: scene)
            } label: {
                Image(systemName: "rectangle.on.rectangle.angled")
                    .font(.caption)
                    .foregroundStyle(scene.hasTransition ? Color.accentColor : Color.secondary.opacity(0.65))
            }
            .buttonStyle(.borderless)
            .help(transitionHelpText(for: scene))

            Button {
                hotkeyEditingScene = IdentifiableSceneID(id: scene.id)
            } label: {
                Text(scene.hotkey?.displayString ?? "⌘")
                    .font(.caption2.monospaced())
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 4)
                            .fill(scene.hotkey != nil ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.14))
                    )
                    .foregroundStyle(scene.hotkey != nil ? Color.primary : Color.secondary)
            }
            .buttonStyle(.plain)
            .help(scene.hotkey.map { "Scene Hotkey: \($0.displayString) (Click to change)" } ?? "Set Scene Hotkey…")

            Button {
                appState.toggleLockScene(id: scene.id)
            } label: {
                Image(systemName: scene.isLocked ? "lock.fill" : "lock.open")
                    .font(.caption)
                    .foregroundStyle(scene.isLocked ? Color.orange : Color.secondary.opacity(0.65))
            }
            .buttonStyle(.borderless)
            .help(scene.isLocked ? "Unlock Scene" : "Lock Scene")
        }
        .padding(.leading, indented ? 24 : 8)
        .padding(.trailing, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(
                    isActive
                        ? Color.accentColor.opacity(0.24)
                        : (isSelected ? Color.accentColor.opacity(0.14) : Color.clear)
                )
        )
        .opacity(isBeingDragged && !isOptionCopyDrag ? 0.4 : 1.0)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            guard !isRenaming else { return }
            openTransitionsPanel(for: scene)
        }
        .onTapGesture {
            guard !isRenaming else { return }
            handleSceneTap(scene)
        }
        .highPriorityGesture(
            DragGesture(minimumDistance: 5, coordinateSpace: .named("scenesList"))
                .onChanged { value in
                    guard !isRenaming else { return }
                    if draggingSceneID == nil {
                        beginSceneDrag(sceneID: scene.id, location: value.location)
                    }
                    dragLocation = value.location
                    let optHeld = NSEvent.modifierFlags.contains(.option)
                    if isOptionCopyDrag != optHeld {
                        isOptionCopyDrag = optHeld
                        updateDragCursor(optionHeld: optHeld)
                    }
                    let overTrash: Bool = {
                        guard !optHeld, let trashRect = rowFrames[.trashTarget] else { return false }
                        return trashRect.insetBy(dx: -10, dy: -10).contains(value.location)
                    }()
                    isHoveringTrashDrop = overTrash
                    currentDropTarget = overTrash ? nil : computeDropTarget(at: value.location, draggingID: scene.id)
                }
                .onEnded { value in
                    guard let draggedID = draggingSceneID else { return }
                    let finalOption = NSEvent.modifierFlags.contains(.option) || isOptionCopyDrag
                    let overTrash: Bool = {
                        guard !finalOption, let trashRect = rowFrames[.trashTarget] else { return false }
                        return trashRect.insetBy(dx: -10, dy: -10).contains(value.location)
                    }()
                    let target = overTrash ? nil : (computeDropTarget(at: value.location, draggingID: draggedID) ?? currentDropTarget)
                    let idsToTrash = draggedSceneIDs(for: draggedID)
                    cancelSceneDrag()
                    if overTrash {
                        appState.deleteScenes(ids: idsToTrash)
                        selectedSceneIDs.subtract(idsToTrash)
                        if selectedSceneIDs.isEmpty {
                            selectedSceneIDs = [appState.editableScene.id]
                        }
                    } else if let target {
                        if finalOption {
                            appState.copyScene(
                                id: draggedID,
                                toFolderID: target.folderID,
                                beforeSceneID: target.beforeSceneID
                            )
                        } else {
                            appState.moveScene(
                                id: draggedID,
                                toFolderID: target.folderID,
                                beforeSceneID: target.beforeSceneID
                            )
                        }
                    }
                }
        )
        .contextMenu {
            Button("Rename Scene...") {
                sceneRenameDraft = scene.name
                renamingSceneID = scene.id
            }
            Button("Set Transition...") {
                openTransitionsPanel(for: scene)
            }
            Button("Set Hotkey...") {
                hotkeyEditingScene = IdentifiableSceneID(id: scene.id)
            }
            Divider()
            Button("Save Selected Scene(s) as File(s)…") {
                let toExport = effectiveSelectedSceneIDs.contains(scene.id) ? effectiveSelectedScenes : [scene]
                appState.exportScenesAsFiles(toExport)
            }
            Button("Export Shareable Scene Folder...") {
                appState.exportShareableSceneFolder(scene)
            }
            Button("Load Scene File(s)...") {
                appState.loadSceneFiles()
            }
            Button("Save All Scenes as Files...") {
                appState.exportScenesAsFiles(appState.activeProfile.scenes)
            }
            Divider()
            if !appState.activeProfile.sceneFolders.isEmpty {
                Menu("Move to Folder") {
                    if scene.folderID != nil {
                        Button("Top Level (No Folder)") {
                            appState.moveScene(id: scene.id, toFolderID: nil)
                        }
                        Divider()
                    }
                    ForEach(appState.activeProfile.sceneFolders) { folder in
                        Button(folder.name) {
                            appState.moveScene(id: scene.id, toFolderID: folder.id)
                        }
                        .disabled(scene.folderID == folder.id)
                    }
                }
            }
            Button(scene.isLocked ? "Unlock Scene" : "Lock Scene") {
                appState.toggleLockScene(id: scene.id)
            }
            Button("Duplicate Scene") {
                appState.selectScene(scene)
                appState.duplicateCurrentScene()
            }
            Button("Delete Scene...", role: .destructive) {
                scenePendingDelete = scene
            }
            .disabled(appState.activeProfile.scenes.count <= 1)
        }
        .background(
            GeometryReader { geo in
                Color.clear.preference(
                    key: SceneRowFramesPreferenceKey.self,
                    value: [.scene(scene.id): geo.frame(in: .named("scenesList"))]
                )
            }
        )
    }

    private func beginSceneDrag(sceneID: UUID, location: CGPoint) {
        draggingSceneID = sceneID
        dragLocation = location
        isHoveringTrashDrop = false
        let optHeld = NSEvent.modifierFlags.contains(.option)
        isOptionCopyDrag = optHeld
        updateDragCursor(optionHeld: optHeld)
        dragModifierMonitor.install(
            onOptionChanged: { isOpt in
                self.isOptionCopyDrag = isOpt
                self.updateDragCursor(optionHeld: isOpt)
            },
            onEscape: {
                self.cancelSceneDrag()
            }
        )
    }

    private func cancelSceneDrag() {
        dragModifierMonitor.remove()
        draggingSceneID = nil
        currentDropTarget = nil
        isOptionCopyDrag = false
        isHoveringTrashDrop = false
        NSCursor.arrow.set()
    }

    private func updateDragCursor(optionHeld: Bool) {
        if optionHeld {
            NSCursor.dragCopy.set()
        } else {
            NSCursor.closedHand.set()
        }
    }

    private func computeDropTarget(at point: CGPoint, draggingID: UUID) -> SceneDropTarget? {
        // 1. Check if hovering over a folder header (drop directly into that folder)
        for folder in appState.activeProfile.sceneFolders {
            if let rect = rowFrames[.folderHeader(folder.id)],
               point.y >= rect.minY && point.y <= rect.maxY {
                return SceneDropTarget(
                    folderID: folder.id,
                    beforeSceneID: nil,
                    indicatorY: nil,
                    highlightedFolderID: folder.id
                )
            }
        }

        // 2. Check if hovering over the bottom top-level drop zone
        if let footerRect = rowFrames[.topLevelFooter], point.y >= footerRect.minY {
            return SceneDropTarget(
                folderID: nil,
                beforeSceneID: nil,
                indicatorY: footerRect.minY,
                highlightedFolderID: nil
            )
        }

        // 3. Find the closest visible scene row
        var visibleEntries: [(scene: Scene, rect: CGRect)] = []
        for scene in topLevelScenes {
            if let rect = rowFrames[.scene(scene.id)] {
                visibleEntries.append((scene, rect))
            }
        }
        for folder in appState.activeProfile.sceneFolders where folder.isExpanded || !searchQuery.isEmpty {
            for scene in scenes(in: folder) {
                if let rect = rowFrames[.scene(scene.id)] {
                    visibleEntries.append((scene, rect))
                }
            }
        }
        visibleEntries.sort { $0.rect.minY < $1.rect.minY }

        guard !visibleEntries.isEmpty else {
            return SceneDropTarget(folderID: nil, beforeSceneID: nil, indicatorY: nil, highlightedFolderID: nil)
        }

        // Match row by vertical center
        for idx in visibleEntries.indices {
            let entry = visibleEntries[idx]
            if point.y < entry.rect.midY {
                return SceneDropTarget(
                    folderID: entry.scene.folderID,
                    beforeSceneID: entry.scene.id,
                    indicatorY: entry.rect.minY,
                    highlightedFolderID: nil
                )
            }
            let isLastInGroup = (idx + 1 == visibleEntries.count)
                || (visibleEntries[idx + 1].scene.folderID != entry.scene.folderID)
            if point.y <= entry.rect.maxY + 4 {
                let nextSceneID = isLastInGroup ? nil : visibleEntries[idx + 1].scene.id
                return SceneDropTarget(
                    folderID: entry.scene.folderID,
                    beforeSceneID: nextSceneID,
                    indicatorY: entry.rect.maxY,
                    highlightedFolderID: nil
                )
            }
        }

        let last = visibleEntries.last!
        return SceneDropTarget(
            folderID: last.scene.folderID,
            beforeSceneID: nil,
            indicatorY: last.rect.maxY,
            highlightedFolderID: nil
        )
    }

    private func transitionHelpText(for scene: Scene) -> String {
        var parts: [String] = []
        if scene.inTransition.isActive {
            parts.append("In: \(scene.inTransition.kind.displayName(for: .in)) (\(SceneTransitionConfig.formatDuration(scene.inTransition.durationSeconds))s)")
        }
        if scene.outTransition.isActive {
            parts.append("Out: \(scene.outTransition.kind.displayName(for: .out)) (\(SceneTransitionConfig.formatDuration(scene.outTransition.durationSeconds))s)")
        }
        return parts.isEmpty ? "Set Transition…" : "Set Transition (\(parts.joined(separator: ", ")))"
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

// MARK: - Scene Hotkey Sheet

private struct SceneHotkeySheet: View {
    @Bindable var appState: AppState
    let sceneID: UUID
    @Environment(\.dismiss) private var dismiss

    @State private var isRecording: Bool = false
    @State private var captureMonitor = SceneHotkeyCaptureMonitor()
    @State private var initialHotkey: SoundEffectHotkey? = nil
    @State private var didCaptureInitialHotkey: Bool = false
    @State private var pendingConflictHotkey: SoundEffectHotkey?
    @State private var pendingConflict: HotkeyConflict?
    @State private var showOverrideConfirmation: Bool = false

    private var scene: Scene? {
        appState.activeProfile.scenes.first(where: { $0.id == sceneID })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Image(systemName: "keyboard")
                    .font(.title3)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Scene Activation Hotkey")
                        .font(.headline)
                    Text(scene?.name ?? "Scene")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            Divider()

            HStack(spacing: 10) {
                Text("Current Key:")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                Text(scene?.hotkey?.displayString ?? "None")
                    .font(.body.monospaced().weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(Color.secondary.opacity(0.14))
                    )

                Spacer()

                if scene?.hotkey != nil {
                    Button("Clear") {
                        stopRecording()
                        clearConflict()
                        appState.setSceneHotkey(id: sceneID, hotkey: nil)
                    }
                    .controlSize(.small)
                }

                Button(isRecording ? "Press Keys… (Esc to Cancel)" : "Set Key…") {
                    if isRecording {
                        stopRecording()
                    } else {
                        startRecording()
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(isRecording ? .orange : .accentColor)
            }

            if let conflict = pendingConflict, let candidate = pendingConflictHotkey {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(conflict.warningMessage(for: candidate))
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if conflict.isUserAssigned {
                        HStack {
                            Spacer()
                            Button("Override") {
                                showOverrideConfirmation = true
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.orange)
                        }
                    }
                }
                .padding(10)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color.orange.opacity(0.12))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(Color.orange.opacity(0.4), lineWidth: 1)
                )
            }

            Text("Tip: Use ⌘⌥ and a number or letter (for example, ⌘⌥1 or ⌘⌥A) to avoid conflicts with built-in shortcuts.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) {
                    stopRecording()
                    clearConflict()
                    if didCaptureInitialHotkey {
                        _ = appState.setSceneHotkey(id: sceneID, hotkey: initialHotkey, overrideConflict: true)
                    }
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button("Done") {
                    stopRecording()
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(18)
        .frame(width: 440)
        .onAppear {
            if !didCaptureInitialHotkey {
                initialHotkey = scene?.hotkey
                didCaptureInitialHotkey = true
            }
        }
        .onDisappear {
            stopRecording()
        }
        .alert(
            "Override Hotkey?",
            isPresented: $showOverrideConfirmation
        ) {
            Button("Cancel", role: .cancel) {
                showOverrideConfirmation = false
            }
            Button("Remove & Assign") {
                if let candidate = pendingConflictHotkey {
                    _ = appState.setSceneHotkey(id: sceneID, hotkey: candidate, overrideConflict: true)
                    clearConflict()
                }
                showOverrideConfirmation = false
            }
            .keyboardShortcut(.defaultAction)
        } message: {
            if let conflict = pendingConflict {
                Text("Remove hot key from \(conflict.itemName)?")
            }
        }
    }

    private func startRecording() {
        clearConflict()
        isRecording = true
        appState.hotkeyMonitor.isCapturingCustomHotkey = true
        captureMonitor.start(
            onCaptured: { captured in
                stopRecording()
                if let conflict = appState.setSceneHotkey(id: sceneID, hotkey: captured, overrideConflict: false) {
                    pendingConflictHotkey = captured
                    pendingConflict = conflict
                } else {
                    clearConflict()
                }
            },
            onCancel: {
                stopRecording()
            }
        )
    }

    private func stopRecording() {
        captureMonitor.stop()
        isRecording = false
        appState.hotkeyMonitor.isCapturingCustomHotkey = false
    }

    private func clearConflict() {
        pendingConflictHotkey = nil
        pendingConflict = nil
    }
}

// MARK: - Scene Transition Dialog (In / Out + SS.s Stepper + Live Preview)

private struct TransitionSecondsTextField: NSViewRepresentable {
    let value: TimeInterval
    let isDisabled: Bool
    let onChange: (TimeInterval, Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.delegate = context.coordinator
        field.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        field.alignment = .right
        field.bezelStyle = .roundedBezel
        field.isBordered = true
        field.isEditable = !isDisabled
        field.isEnabled = !isDisabled
        field.lineBreakMode = .byClipping
        field.usesSingleLineMode = true
        field.stringValue = SceneTransitionConfig.formatDuration(value)
        return field
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        context.coordinator.parent = self
        nsView.isEditable = !isDisabled
        nsView.isEnabled = !isDisabled
        let formatted = SceneTransitionConfig.formatDuration(value)
        if nsView.currentEditor() == nil {
            if nsView.stringValue != formatted {
                nsView.stringValue = formatted
            }
        } else if context.coordinator.didJustStepWithArrow,
                  let editor = nsView.currentEditor() {
            nsView.stringValue = formatted
            editor.string = formatted
            context.coordinator.didJustStepWithArrow = false
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: TransitionSecondsTextField
        var didJustStepWithArrow: Bool = false

        init(parent: TransitionSecondsTextField) {
            self.parent = parent
        }

        private func commitParsedValue(from raw: String, field: NSTextField) {
            if let parsed = SceneTransitionConfig.parseDuration(raw) {
                let formatted = SceneTransitionConfig.formatDuration(parsed)
                field.stringValue = formatted
                parent.onChange(parsed, true)
            } else {
                field.stringValue = SceneTransitionConfig.formatDuration(parent.value)
            }
        }

        private func step(up: Bool, shiftHeld: Bool, field: NSTextField) {
            let base = SceneTransitionConfig.parseDuration(field.stringValue) ?? parent.value
            let next = SceneTransitionConfig.stepDuration(base, up: up, shiftHeld: shiftHeld)
            let formatted = SceneTransitionConfig.formatDuration(next)
            didJustStepWithArrow = true
            field.stringValue = formatted
            field.currentEditor()?.string = formatted
            parent.onChange(next, true)
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField,
                  let parsed = SceneTransitionConfig.parseDuration(field.stringValue) else { return }
            if abs(parsed - parent.value) > 0.0001 {
                parent.onChange(parsed, false)
            }
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            commitParsedValue(from: field.stringValue, field: field)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard let field = control as? NSTextField else { return false }
            let shiftHeld = NSEvent.modifierFlags.contains(.shift)
            switch commandSelector {
            case #selector(NSResponder.moveUp(_:)),
                 #selector(NSResponder.moveUpAndModifySelection(_:)):
                step(up: true, shiftHeld: shiftHeld, field: field)
                return true
            case #selector(NSResponder.moveDown(_:)),
                 #selector(NSResponder.moveDownAndModifySelection(_:)):
                step(up: false, shiftHeld: shiftHeld, field: field)
                return true
            case #selector(NSResponder.insertNewline(_:)):
                commitParsedValue(from: field.stringValue, field: field)
                return false
            default:
                return false
            }
        }
    }
}

/// Zero-lag, scrubbable linear progress bar synced directly to display refresh rate (bypasses NSProgressIndicator smoothing).
private struct TransitionScrubProgressBar: View {
    let progress: Double
    let onScrub: (Double) -> Void

    var body: some View {
        let clamped = max(0.0, min(1.0, progress))
        GeometryReader { geo in
            let width = max(1.0, geo.size.width)
            let knobDiameter: CGFloat = 12.0
            let usableWidth = max(1.0, width - knobDiameter)
            let knobX = (knobDiameter * 0.5) + CGFloat(clamped) * usableWidth
            let fillWidth = max(0.0, min(width, knobX))

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.secondary.opacity(0.24))
                    .frame(height: 6)

                Capsule()
                    .fill(Color.accentColor)
                    .frame(width: fillWidth, height: 6)

                Circle()
                    .fill(Color.white)
                    .overlay(Circle().stroke(Color.accentColor, lineWidth: 1.5))
                    .shadow(color: Color.black.opacity(0.25), radius: 1.5, y: 0.5)
                    .frame(width: knobDiameter, height: knobDiameter)
                    .position(x: knobX, y: geo.size.height * 0.5)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let raw = (value.location.x - knobDiameter * 0.5) / usableWidth
                        let fraction = max(0.0, min(1.0, Double(raw)))
                        onScrub(fraction)
                    }
            )
            .transaction { tx in
                tx.animation = nil
            }
        }
        .frame(height: 18)
    }
}

public struct SceneTransitionsSettingsWindowView: View {
    @Bindable var appState: AppState

    @State private var lockedSceneID: UUID?
    @State private var baselineIn: SceneTransitionConfig = .none
    @State private var baselineOut: SceneTransitionConfig = .none
    @State private var draftIn: SceneTransitionConfig = .none
    @State private var draftOut: SceneTransitionConfig = .none
    @State private var previewPhase: SceneTransitionPhase = .in
    @State private var previewStartTime: TimeInterval = Date().timeIntervalSinceReferenceDate
    @State private var isPlayingPreview: Bool = false
    @State private var previewProgress: Double = 1.0
    @State private var isPromptingUnapplied: Bool = false

    public init(appState: AppState) {
        self.appState = appState
    }

    private var lockedScene: Scene? {
        guard let id = lockedSceneID else { return nil }
        return appState.activeProfile.scenes.first(where: { $0.id == id })
    }

    private var isDirty: Bool {
        draftIn != baselineIn || draftOut != baselineOut
    }

    private var activePreviewConfig: SceneTransitionConfig {
        previewPhase == .in ? draftIn : draftOut
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let scene = lockedScene {
                // Header
                HStack(spacing: 10) {
                    Image(systemName: "rectangle.on.rectangle.angled")
                        .font(.title3)
                        .foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Scene Transitions")
                            .font(.headline)
                        Text(scene.name)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }

                Divider()

                // In & Out Transition Controls
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 10) {
                    GridRow {
                        Text("In Transition:")
                            .font(.subheadline.weight(.medium))
                            .frame(width: 96, alignment: .trailing)

                        Picker("", selection: Binding(
                            get: { draftIn.kind },
                            set: { newKind in
                                draftIn.kind = newKind
                                if newKind != .none && draftIn.durationSeconds <= 0.0001 {
                                    draftIn.durationSeconds = 0.5
                                }
                                triggerPreview(phase: .in)
                            }
                        )) {
                            ForEach(SceneTransitionKind.allCases, id: \.self) { kind in
                                Text(kind.displayName(for: .in)).tag(kind)
                            }
                        }
                        .labelsHidden()
                        .frame(minWidth: 130, maxWidth: 160)

                        HStack(spacing: 4) {
                            TransitionSecondsTextField(
                                value: draftIn.durationSeconds,
                                isDisabled: draftIn.kind == .none
                            ) { newDuration, replay in
                                draftIn.durationSeconds = newDuration
                                if replay {
                                    triggerPreview(phase: .in)
                                }
                            }
                            .frame(width: 66, height: 22)
                            Text("sec")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        Button("Preview") {
                            triggerPreview(phase: .in)
                        }
                        .controlSize(.small)
                    }

                    GridRow {
                        Text("Out Transition:")
                            .font(.subheadline.weight(.medium))
                            .frame(width: 96, alignment: .trailing)

                        Picker("", selection: Binding(
                            get: { draftOut.kind },
                            set: { newKind in
                                draftOut.kind = newKind
                                if newKind != .none && draftOut.durationSeconds <= 0.0001 {
                                    draftOut.durationSeconds = 0.5
                                }
                                triggerPreview(phase: .out)
                            }
                        )) {
                            ForEach(SceneTransitionKind.allCases, id: \.self) { kind in
                                Text(kind.displayName(for: .out)).tag(kind)
                            }
                        }
                        .labelsHidden()
                        .frame(minWidth: 130, maxWidth: 160)

                        HStack(spacing: 4) {
                            TransitionSecondsTextField(
                                value: draftOut.durationSeconds,
                                isDisabled: draftOut.kind == .none
                            ) { newDuration, replay in
                                draftOut.durationSeconds = newDuration
                                if replay {
                                    triggerPreview(phase: .out)
                                }
                            }
                            .frame(width: 66, height: 22)
                            Text("sec")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        Button("Preview") {
                            triggerPreview(phase: .out)
                        }
                        .controlSize(.small)
                    }
                }

                // Live Real-Time Transition Preview (resizable)
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Picker("Preview", selection: $previewPhase) {
                            Text("In Transition").tag(SceneTransitionPhase.in)
                            Text("Out Transition").tag(SceneTransitionPhase.out)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 220)
                        .onChange(of: previewPhase) { _, newPhase in
                            triggerPreview(phase: newPhase)
                        }

                        Spacer()

                        Button {
                            triggerPreview(phase: previewPhase)
                        } label: {
                            Label("Replay", systemImage: "arrow.counterclockwise")
                        }
                        .controlSize(.small)
                    }

                    TimelineView(.animation(paused: !isPlayingPreview)) { context in
                        let now = context.date.timeIntervalSinceReferenceDate
                        let cfg = activePreviewConfig
                        let duration = cfg.isActive ? cfg.durationSeconds : 0.0
                        let rawProgress: Double = {
                            guard duration > 0 else { return 1.0 }
                            if isPlayingPreview {
                                return max(0.0, min(1.0, (now - previewStartTime) / duration))
                            }
                            return max(0.0, min(1.0, previewProgress))
                        }()
                        let easedProgress = TransitionEasing.easeInOut.evaluate(rawProgress)
                        let clampedElapsed = rawProgress * duration
                        let transitionLabel = cfg.isActive
                            ? "\(cfg.kind.displayName(for: previewPhase)) • \(SceneTransitionConfig.formatDuration(cfg.durationSeconds))s"
                            : "Cut"

                        VStack(spacing: 6) {
                            GeometryReader { geo in
                                let size = geo.size
                                let transform = SceneTransitionTransform.evaluate(
                                    kind: cfg.kind,
                                    phase: previewPhase,
                                    progress: easedProgress,
                                    size: size,
                                    yAxisPointsUp: false
                                )

                                ZStack {
                                    // Underlying card: A (Outgoing) for In Transition; B (Incoming) for Out Transition
                                    previewSceneCard(
                                        title: previewPhase == .in ? "A" : "B",
                                        subtitle: previewPhase == .in ? "Outgoing" : "Incoming",
                                        colors: [Color(red: 0.16, green: 0.18, blue: 0.25), Color(red: 0.24, green: 0.22, blue: 0.36)]
                                    )

                                    // Animated card: B (Incoming) for In Transition; A (Outgoing) for Out Transition
                                    previewSceneCard(
                                        title: previewPhase == .in ? "B" : "A",
                                        subtitle: transitionLabel,
                                        colors: [Color(red: 0.09, green: 0.42, blue: 0.72), Color(red: 0.07, green: 0.58, blue: 0.56)]
                                    )
                                    .offset(x: transform.offsetX, y: transform.offsetY)
                                    .opacity(Double(transform.opacity))
                                }
                                .frame(width: size.width, height: size.height)
                                .clipped()
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8)
                                        .strokeBorder(Color.secondary.opacity(0.35), lineWidth: 1)
                                )
                                .transaction { tx in
                                    tx.animation = nil
                                }
                            }
                            .aspectRatio(16.0 / 9.0, contentMode: .fit)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)

                            // Hide progress bar for Cut transitions
                            if cfg.isActive {
                                HStack(spacing: 8) {
                                    TransitionScrubProgressBar(progress: rawProgress) { scrubbed in
                                        isPlayingPreview = false
                                        previewProgress = scrubbed
                                    }

                                    Text("\(String(format: "%.1f", clampedElapsed))s / \(SceneTransitionConfig.formatDuration(duration))s")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                        .frame(width: 96, alignment: .trailing)
                                }
                            }
                        }
                        .onChange(of: rawProgress >= 1.0) { _, finished in
                            if finished && isPlayingPreview {
                                previewProgress = 1.0
                                isPlayingPreview = false
                            }
                        }
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color.secondary.opacity(0.08))
                )

                Text("Time format: SS.s (0.0–60.0 sec). Use ↑/↓ for ±0.1s and ⇧↑/⇧↓ for ±1.0s.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Divider()

                HStack(spacing: 8) {
                    Button("Revert ⌘R") {
                        revertEdits()
                    }
                    .disabled(!isDirty)

                    Spacer()

                    Button("Discard - esc") {
                        discardAndClose()
                    }

                    Button("Apply ⇧⏎") {
                        applyAndClose()
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "rectangle.on.rectangle.angled")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text("No scene selected.")
                        .font(.headline)
                    Text("Select a scene in the Scenes panel to edit its transitions.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(16)
        .frame(minWidth: 440, minHeight: 430)
        .onAppear {
            let initialID = appState.sceneTransitionsPanelSceneID ?? appState.editableScene.id
            loadScene(id: initialID)
            installPanelHandlers()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notification in
            guard let win = notification.object as? NSWindow,
                  win.identifier?.rawValue == CamSlammWindowID.sceneTransitions else { return }
            installPanelHandlers()
        }
        .onChange(of: appState.sceneTransitionsPanelSceneID) { _, newID in
            guard let newID else { return }
            handleSceneTargetChange(to: newID)
        }
        .onChange(of: appState.editableScene.id) { _, newID in
            handleSceneTargetChange(to: newID)
        }
        .onChange(of: lockedScene?.name) { _, _ in
            updatePanelTitle()
        }
        .onChange(of: appState.undoRevision) { _, _ in
            if let id = lockedSceneID {
                reloadFromStore(id: id)
            }
        }
    }

    private func installPanelHandlers() {
        FloatingPanelManager.shared.setShouldCloseHandler(for: CamSlammWindowID.sceneTransitions) {
            if isDirty {
                resolveUnappliedEditsForCurrentScene()
            }
            return true
        }
        FloatingPanelManager.shared.setKeyDownHandler(for: CamSlammWindowID.sceneTransitions) { event in
            let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if event.keyCode == 53 && flags.isEmpty {
                discardAndClose()
                return true
            }
            if (event.keyCode == 36 || event.keyCode == 76) && flags == .shift {
                applyAndClose()
                return true
            }
            if flags == .command && event.charactersIgnoringModifiers?.lowercased() == "r" {
                revertEdits()
                return true
            }
            return false
        }
    }

    private func handleSceneTargetChange(to newID: UUID) {
        guard newID != lockedSceneID else { return }
        guard appState.activeProfile.scenes.contains(where: { $0.id == newID }) else { return }
        if isDirty {
            resolveUnappliedEditsForCurrentScene()
        }
        loadScene(id: newID)
    }

    private func resolveUnappliedEditsForCurrentScene() {
        guard !isPromptingUnapplied, let prevID = lockedSceneID else { return }
        isPromptingUnapplied = true
        defer { isPromptingUnapplied = false }

        let sceneName = appState.activeProfile.scenes.first(where: { $0.id == prevID })?.name ?? "Scene"
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Unapplied Transition Edits"
        alert.informativeText = "There are unapplied transition edits for scene \(sceneName). Do you want to Discard or Apply them?"
        alert.addButton(withTitle: "Apply")
        alert.addButton(withTitle: "Discard")
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            appState.setSceneTransitions(id: prevID, inTransition: draftIn, outTransition: draftOut)
            baselineIn = draftIn
            baselineOut = draftOut
        } else {
            draftIn = baselineIn
            draftOut = baselineOut
        }
    }

    private func loadScene(id: UUID) {
        lockedSceneID = id
        appState.sceneTransitionsPanelSceneID = id
        reloadFromStore(id: id)
        updatePanelTitle()
    }

    private func reloadFromStore(id: UUID) {
        guard let current = appState.activeProfile.scenes.first(where: { $0.id == id }) else { return }
        baselineIn = current.inTransition
        baselineOut = current.outTransition
        draftIn = current.inTransition
        draftOut = current.outTransition
        if !draftIn.isActive && draftOut.isActive {
            previewPhase = .out
        } else {
            previewPhase = .in
        }
        triggerPreview(phase: previewPhase)
    }

    private func updatePanelTitle() {
        if let name = lockedScene?.name {
            FloatingPanelManager.shared.setPanelTitle("Scene Transitions for \(name)", for: CamSlammWindowID.sceneTransitions)
        } else {
            FloatingPanelManager.shared.setPanelTitle("Scene Transitions", for: CamSlammWindowID.sceneTransitions)
        }
    }

    private func revertEdits() {
        draftIn = baselineIn
        draftOut = baselineOut
        triggerPreview(phase: previewPhase)
    }

    private func discardAndClose() {
        draftIn = baselineIn
        draftOut = baselineOut
        FloatingPanelManager.shared.closePanel(id: CamSlammWindowID.sceneTransitions)
    }

    private func applyAndClose() {
        if let id = lockedSceneID {
            appState.setSceneTransitions(id: id, inTransition: draftIn, outTransition: draftOut)
            baselineIn = draftIn
            baselineOut = draftOut
        }
        FloatingPanelManager.shared.closePanel(id: CamSlammWindowID.sceneTransitions)
    }

    @ViewBuilder
    private func previewSceneCard(title: String, subtitle: String, colors: [Color]) -> some View {
        ZStack {
            LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
            VStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 32, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white.opacity(0.9))
                    .lineLimit(1)
            }
            .padding(10)
        }
    }

    private func triggerPreview(phase: SceneTransitionPhase) {
        previewPhase = phase
        previewStartTime = Date().timeIntervalSinceReferenceDate
        let cfg = (phase == .in) ? draftIn : draftOut
        previewProgress = cfg.isActive ? 0.0 : 1.0
        isPlayingPreview = cfg.isActive
    }
}

// MARK: - 2. Compositing Window (Multi-Selection + Dividing-Line Drag & Drop)

private struct LayerRowKey: Hashable, Sendable {
    let id: UUID
    let scope: OverlayScope
}

private struct LayerRowFramesPreferenceKey: PreferenceKey {
    static let defaultValue: [LayerRowKey: CGRect] = [:]
    static func reduce(value: inout [LayerRowKey: CGRect], nextValue: () -> [LayerRowKey: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

private struct DropInsertionIndicator: Equatable {
    let scope: OverlayScope
    let displayIndex: Int
    let lineY: CGFloat
    let minX: CGFloat
    let width: CGFloat
}

private enum CompositingDragSession: Equatable {
    case pendingClickOrReorder(
        layerID: UUID,
        scope: OverlayScope,
        wasSelected: Bool,
        commandPressed: Bool
    )
    case shiftSelecting(
        startID: UUID,
        scope: OverlayScope
    )
    case reordering(
        draggedIDs: Set<UUID>,
        scope: OverlayScope,
        primaryName: String
    )
}

@MainActor
private final class DragEscapeMonitor {
    private struct MonitorBox: @unchecked Sendable {
        var token: Any?
    }

    private nonisolated let box = OSAllocatedUnfairLock(initialState: MonitorBox())

    func install(onEscape: @escaping @MainActor () -> Void) {
        remove()
        let token = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 { // Escape key
                MainActor.assumeIsolated {
                    onEscape()
                }
                return nil
            }
            return event
        }
        box.withLockUnchecked { $0.token = token }
    }

    func remove() {
        let token = box.withLockUnchecked { state -> Any? in
            let current = state.token
            state.token = nil
            return current
        }
        if let token {
            NSEvent.removeMonitor(token)
        }
    }

    deinit {
        let token = box.withLockUnchecked { state -> Any? in
            let current = state.token
            state.token = nil
            return current
        }
        if let token {
            NSEvent.removeMonitor(token)
        }
    }
}

private struct SectionFramesPreferenceKey: PreferenceKey {
    static let defaultValue: [OverlayScope: CGRect] = [:]
    static func reduce(value: inout [OverlayScope: CGRect], nextValue: () -> [OverlayScope: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

private struct DesktopPickerRequest: Identifiable {
    let id = UUID()
    let retargetLayerID: UUID?
    let retargetScope: OverlayScope
}

private struct LayerTargetRequest: Identifiable {
    let id = UUID()
    let layerID: UUID
    let scope: OverlayScope
}

/// Caches compact `56×36` mini-previews for Compositing layer rows:
/// - Static images: scaled image
/// - Animated GIFs: 50% middle frame + `isGIF` flag
/// - Movies: `AVAssetImageGenerator` poster frame
/// - Live cameras: refreshed at 1 fps while the Compositing panel is visible
@Observable
@MainActor
private final class LayerMiniPreviewStore {
    struct MediaThumbnail {
        let bookmarkHash: Int
        let cgImage: CGImage
        let isAnimatedGIF: Bool
    }

    var mediaThumbnails: [UUID: MediaThumbnail] = [:]
    var cameraThumbnails: [String: CGImage] = [:]

    @ObservationIgnored private var inFlightMediaKeys: Set<String> = []
    @ObservationIgnored private nonisolated static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    func refresh(appState: AppState) {
        let allLayers = appState.editableScene.layers + appState.activeProfile.globalLayers

        // 1. Live camera thumbnails (called on a 1.0s cadence -> 1 update/sec)
        var cameraIDs = Set<String>()
        for layer in allLayers {
            if case .camera(let deviceID) = layer.sourceType {
                cameraIDs.insert(deviceID)
            }
        }
        var updatedCams: [String: CGImage] = [:]
        for deviceID in cameraIDs {
            if let frame = appState.cameraManager.frameStore.frame(for: deviceID),
               let cg = Self.makeMiniCGImage(from: CIImage(cvPixelBuffer: frame.pixelBuffer)) {
                updatedCams[deviceID] = cg
            }
        }
        cameraThumbnails = updatedCams

        // 2. Image / GIF / Movie thumbnails (cached per layerID + bookmarkHash)
        for layer in allLayers {
            switch layer.sourceType {
            case .image(let bookmark):
                let hash = bookmark.hashValue
                if let existing = mediaThumbnails[layer.id], existing.bookmarkHash == hash {
                    continue
                }
                if let cachedAsset = appState.imageLoader.cachedAsset(for: layer.id),
                   let midCI = cachedAsset.middleFrameImage,
                   let cg = Self.makeMiniCGImage(from: midCI) {
                    mediaThumbnails[layer.id] = MediaThumbnail(
                        bookmarkHash: hash,
                        cgImage: cg,
                        isAnimatedGIF: cachedAsset.isAnimatedGIF
                    )
                    continue
                }
                let flightKey = "img:\(layer.id.uuidString):\(hash)"
                guard !inFlightMediaKeys.contains(flightKey) else { continue }
                inFlightMediaKeys.insert(flightKey)
                let layerID = layer.id
                Task.detached(priority: .utility) {
                    let result: (CGImage, Bool)? = (try? BookmarkHelper.withResolvedBookmark(bookmark) { url -> (CGImage, Bool)? in
                        let ext = url.pathExtension.lowercased()
                        if ext == "gif", let asset = try? AnimatedGIFLoader.load(from: url),
                           let midCI = asset.middleFrameImage,
                           let cg = Self.makeMiniCGImage(from: midCI) {
                            return (cg, asset.isAnimatedGIF)
                        }
                        if let ci = CIImage(contentsOf: url),
                           let cg = Self.makeMiniCGImage(from: ci) {
                            return (cg, false)
                        }
                        return nil
                    })?.value
                    await MainActor.run {
                        self.inFlightMediaKeys.remove(flightKey)
                        if let (cg, isGIF) = result {
                            self.mediaThumbnails[layerID] = MediaThumbnail(
                                bookmarkHash: hash,
                                cgImage: cg,
                                isAnimatedGIF: isGIF
                            )
                        }
                    }
                }

            case .video(let bookmark, _):
                let hash = bookmark.hashValue
                if let existing = mediaThumbnails[layer.id], existing.bookmarkHash == hash {
                    continue
                }
                let flightKey = "vid:\(layer.id.uuidString):\(hash)"
                guard !inFlightMediaKeys.contains(flightKey) else { continue }
                inFlightMediaKeys.insert(flightKey)
                let layerID = layer.id
                Task.detached(priority: .utility) {
                    let cg: CGImage? = (try? BookmarkHelper.withResolvedBookmark(bookmark) { url -> CGImage? in
                        let asset = AVURLAsset(url: url)
                        let generator = AVAssetImageGenerator(asset: asset)
                        generator.appliesPreferredTrackTransform = true
                        generator.maximumSize = CGSize(width: 96, height: 64)
                        let targetTime = CMTime(seconds: 0.5, preferredTimescale: 600)
                        if let img = try? generator.copyCGImage(at: targetTime, actualTime: nil) {
                            return img
                        }
                        return try? generator.copyCGImage(at: .zero, actualTime: nil)
                    })?.value
                    await MainActor.run {
                        self.inFlightMediaKeys.remove(flightKey)
                        if let cg {
                            self.mediaThumbnails[layerID] = MediaThumbnail(
                                bookmarkHash: hash,
                                cgImage: cg,
                                isAnimatedGIF: false
                            )
                        }
                    }
                }

            default:
                break
            }
        }
    }

    private nonisolated static func makeMiniCGImage(from ciImage: CIImage) -> CGImage? {
        let extent = ciImage.extent
        guard extent.width > 0, extent.height > 0 else { return nil }
        let maxDim: CGFloat = 64
        let scale = min(1.0, maxDim / max(extent.width, extent.height))
        let scaled = scale < 0.99
            ? ciImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            : ciImage
        return Self.ciContext.createCGImage(scaled, from: scaled.extent)
    }
}

public struct OverlaysWindowView: View {
    @Bindable var appState: AppState
    @State private var rowFrames: [LayerRowKey: CGRect] = [:]
    @State private var sectionFrames: [OverlayScope: CGRect] = [:]
    @State private var dragSession: CompositingDragSession?
    @State private var dropIndicator: DropInsertionIndicator?
    @State private var dragPointerLocation: CGPoint = .zero
    @State private var isDragCancelled: Bool = false
    @State private var isPointerOutsideWindow: Bool = false
    @State private var isOptionCopyActive: Bool = false
    @State private var trashButtonFrame: CGRect = .zero
    @State private var isHoveringTrashDuringDrag: Bool = false
    @State private var externalDropTargetScope: OverlayScope?
    @State private var escapeMonitor = DragEscapeMonitor()
    @State private var desktopPickerRequest: DesktopPickerRequest?
    @State private var hotkeyEditingLayer: LayerTargetRequest?
    @State private var settingsEditingLayer: LayerTargetRequest?
    @State private var miniPreviewStore = LayerMiniPreviewStore()
    @State private var renamingLayerKey: LayerRowKey?
    @State private var renameDraftText: String = ""
    @State private var didCancelRename: Bool = false
    @State private var isShowingRenameAlert: Bool = false
    @FocusState private var isSearchFieldFocused: Bool
    @FocusState private var isRenameFieldFocused: Bool

    public init(appState: AppState) {
        self.appState = appState
    }

    private var isFiltering: Bool {
        !appState.activeOverlaySearchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var canDeleteSelection: Bool {
        appState.selectedLayersInDisplayOrder.contains(where: { !$0.isLocked })
    }

    public var body: some View {
        GeometryReader { windowGeo in
            let windowBounds = CGRect(origin: .zero, size: windowGeo.size)

            ZStack(alignment: .topLeading) {
                VStack(spacing: 0) {
                    TextField("Search Layers...", text: $appState.activeOverlaySearchText)
                        .textFieldStyle(.roundedBorder)
                        .focused($isSearchFieldFocused)
                        .onChange(of: isSearchFieldFocused) { _, focused in
                            appState.isSearchLayersFocused = focused
                        }
                        .padding(10)

                    Divider()

                    ZStack {
                        Color.clear
                            .contentShape(Rectangle())
                            .onTapGesture {
                                isSearchFieldFocused = false
                                appState.clearLayerSelection()
                            }

                        ScrollView {
                            VStack(alignment: .leading, spacing: 10) {
                                layerSection(
                                    title: "SHOW IN CURRENT SCENE",
                                    emptyText: "No layers in \(appState.editableScene.name)",
                                    layers: filtered(appState.editableScene.layers),
                                    scope: .scene,
                                    windowBounds: windowBounds
                                )

                                layerSection(
                                    title: "SHOW IN ALL SCENES",
                                    emptyText: "No global layers",
                                    layers: filtered(appState.activeProfile.globalLayers),
                                    scope: .global,
                                    windowBounds: windowBounds
                                )

                                Color.clear
                                    .frame(minHeight: 60)
                                    .contentShape(Rectangle())
                                    .onTapGesture {
                                        appState.clearLayerSelection()
                                    }
                                    .contextMenu {
                                        addLayerContextMenuItems(for: .global)
                                    }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                        }
                    }

                    if appState.selectedLayerIDs.count > 1 {
                        Divider()
                        HStack {
                            Label("\(appState.selectedLayerIDs.count) Layers Selected", systemImage: "square.stack.3d.up")
                                .font(.caption.bold())
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Clear") {
                                appState.clearLayerSelection()
                            }
                            .buttonStyle(.borderless)
                            .font(.caption)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                    } else if let selected = appState.selectedLayer {
                        Divider()
                        OverlayInspectorSection(
                            appState: appState,
                            layer: selected,
                            scope: appState.selectedLayerScope,
                            onUpdate: { updated in
                                appState.updateLayer(updated, scope: appState.selectedLayerScope)
                            },
                            onChangeDesktopSource: {
                                desktopPickerRequest = DesktopPickerRequest(
                                    retargetLayerID: selected.id,
                                    retargetScope: appState.selectedLayerScope
                                )
                            },
                            onOpenTextSettings: {
                                presentTextStyleDialog(for: selected, scope: appState.selectedLayerScope)
                            }
                        )
                    }

                    Divider()

                    // Bottom Action Bar (Text, Rectangle, Camera, Desktop, Graphic, Video | Delete)
                    HStack(spacing: 8) {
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
                                appState.addShapeOverlay(scope: .scene, shapeKind: .rectangle)
                            }
                            Button("Add Rectangle Shape (All Scenes)") {
                                appState.addShapeOverlay(scope: .global, shapeKind: .rectangle)
                            }
                            Divider()
                            Button("Add Circle / Oval Shape (Current Scene)") {
                                appState.addShapeOverlay(scope: .scene, shapeKind: .circle)
                            }
                            Button("Add Circle / Oval Shape (All Scenes)") {
                                appState.addShapeOverlay(scope: .global, shapeKind: .circle)
                            }
                        } label: {
                            Image(systemName: "rectangle.fill")
                        }
                        .help("Add Rectangle or Circle / Oval Shape Layer")

                        Menu {
                            Button("Add Live Chat (Current Scene)") {
                                appState.addLiveChatOverlay(scope: .scene)
                            }
                            Button("Add Live Chat (All Scenes)") {
                                appState.addLiveChatOverlay(scope: .global)
                            }
                            Divider()
                            Button("Open Live Comments Panel…") {
                                FloatingPanelManager.shared.showPanel(id: CamSlammWindowID.liveComments, appState: appState)
                            }
                        } label: {
                            Image(systemName: "bubble.left.and.text.bubble.right")
                        }
                        .help("Add Scrolling Live Chat Layer or Open Live Comments")

                        Menu {
                            Button("Add Web Widget URL (Current Scene)") {
                                let layer = appState.addWebWidgetOverlay(scope: .scene)
                                FloatingPanelManager.shared.openObjectSettings(for: layer, scope: .scene, appState: appState)
                            }
                            Button("Add Web Widget URL (All Scenes)") {
                                let layer = appState.addWebWidgetOverlay(scope: .global)
                                FloatingPanelManager.shared.openObjectSettings(for: layer, scope: .global, appState: appState)
                            }
                            Divider()
                            Button("Choose Local HTML Widget (Current Scene)…") {
                                appState.chooseLocalWebWidgetFile(scope: .scene)
                            }
                            Button("Choose Local HTML Widget (All Scenes)…") {
                                appState.chooseLocalWebWidgetFile(scope: .global)
                            }
                        } label: {
                            Image(systemName: "globe")
                        }
                        .help("Add Web Widget Layer (Ecamm / OBS HTML-JS Widget)")

                        Menu {
                            if appState.cameraManager.availableCameras.isEmpty {
                                Text("No Cameras Detected")
                                Button("Refresh Cameras") {
                                    Task { await appState.refreshPermissionsAndDevices() }
                                }
                            } else {
                                ForEach(appState.cameraManager.availableCameras) { cam in
                                    Button("Add \(cam.name) (Current Scene)") {
                                        appState.addCameraPiPOverlay(deviceID: cam.id, scope: .scene)
                                    }
                                }
                                Divider()
                                Menu("Show in All Scenes") {
                                    ForEach(appState.cameraManager.availableCameras) { cam in
                                        Button("Add \(cam.name) (All Scenes)") {
                                            appState.addCameraPiPOverlay(deviceID: cam.id, scope: .global)
                                        }
                                    }
                                }
                            }
                        } label: {
                            Image(systemName: "video.fill")
                        }
                        .help("Add Camera Picture-in-Picture (⌘⇧P)")

                        Button {
                            desktopPickerRequest = DesktopPickerRequest(
                                retargetLayerID: nil,
                                retargetScope: .scene
                            )
                        } label: {
                            Image(systemName: "display")
                        }
                        .help("Add Desktop or Application Window Layer")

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

                        Button {
                            appState.addVideoOverlayFromPanel(scope: .scene)
                        } label: {
                            Image(systemName: "film.stack")
                        }
                        .help("Add Video Playback Layer (.mp4/.mov/ProRes 4444)")

                        Spacer()

                        if appState.hasAnyMissingMedia {
                            Button {
                                appState.recheckMediaLinks(promptIfStillMissing: true)
                            } label: {
                                Label("Recheck Media Links", systemImage: "arrow.triangle.2.circlepath")
                            }
                            .controlSize(.small)
                            .help("Re-verify all media and sound links and reconcile missing files")
                        }

                        Button(role: .destructive) {
                            appState.deleteSelectedLayer()
                        } label: {
                            Image(systemName: isHoveringTrashDuringDrag ? "trash.fill" : "trash")
                                .foregroundStyle(isHoveringTrashDuringDrag ? Color.red : Color.primary)
                        }
                        .background(
                            GeometryReader { trashGeo in
                                Color.clear
                                    .onAppear {
                                        trashButtonFrame = trashGeo.frame(in: .named("compositingWindow"))
                                    }
                                    .onChange(of: trashGeo.frame(in: .named("compositingWindow"))) { _, newFrame in
                                        trashButtonFrame = newFrame
                                    }
                            }
                        )
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(isHoveringTrashDuringDrag ? Color.red.opacity(0.22) : Color.clear)
                        )
                        .disabled(!canDeleteSelection && dragSession == nil)
                        .help("Delete Selected Layer(s) (⌦) or Drag a Layer Here")
                    }
                    .padding(8)
                }

                // Drop Target Dividing Line overlay
                if let indicator = dropIndicator, !isDragCancelled, !isPointerOutsideWindow {
                    HStack(spacing: 0) {
                        Circle()
                            .fill(isOptionCopyActive ? Color.green : Color.accentColor)
                            .frame(width: 7, height: 7)
                        Rectangle()
                            .fill(isOptionCopyActive ? Color.green : Color.accentColor)
                            .frame(height: 2.5)
                    }
                    .frame(width: max(40, indicator.width))
                    .offset(x: indicator.minX, y: indicator.lineY - 3.5)
                    .allowsHitTesting(false)
                }

                // Floating drag badge showing layer count (or Copy / Cancel hint)
                if case .reordering(let ids, _, let primaryName) = dragSession, !isDragCancelled {
                    HStack(spacing: 6) {
                        Image(systemName: isPointerOutsideWindow
                              ? "xmark.circle.fill"
                              : (isOptionCopyActive ? "plus.circle.fill" : "line.3.horizontal"))
                            .foregroundStyle(isPointerOutsideWindow
                                             ? .red
                                             : (isOptionCopyActive ? .green : .accentColor))
                        Text(
                            isPointerOutsideWindow
                                ? "Release to Cancel"
                                : (isOptionCopyActive
                                   ? (ids.count > 1 ? "Copy \(ids.count) Layers" : "Copy \(primaryName)")
                                   : (ids.count > 1 ? "Move \(ids.count) Layers" : primaryName))
                        )
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.regularMaterial, in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.primary.opacity(0.15), lineWidth: 1))
                    .shadow(radius: 4)
                    .position(
                        x: max(70, min(windowBounds.width - 70, dragPointerLocation.x)),
                        y: max(20, min(windowBounds.height - 20, dragPointerLocation.y - 18))
                    )
                    .allowsHitTesting(false)
                }
            }
            .coordinateSpace(name: "compositingWindow")
            .onPreferenceChange(LayerRowFramesPreferenceKey.self) { frames in
                rowFrames = frames
            }
            .onPreferenceChange(SectionFramesPreferenceKey.self) { frames in
                sectionFrames = frames
            }
            .onDisappear {
                escapeMonitor.remove()
                appState.isSearchLayersFocused = false
            }
        }
        .frame(minWidth: 380, minHeight: 460)
        .task {
            while !Task.isCancelled {
                miniPreviewStore.refresh(appState: appState)
                try? await Task.sleep(for: .seconds(1))
            }
        }
        .sheet(item: $desktopPickerRequest) { request in
            DesktopSourcePickerSheet(
                appState: appState,
                isRetargeting: request.retargetLayerID != nil,
                initialScope: request.retargetScope,
                onConfirm: { source, chosenScope in
                    if let retargetID = request.retargetLayerID {
                        appState.updateDesktopOverlaySource(
                            layerID: retargetID,
                            scope: request.retargetScope,
                            source: source
                        )
                    } else {
                        appState.addDesktopOverlay(source: source, scope: chosenScope)
                    }
                    desktopPickerRequest = nil
                },
                onCancel: {
                    desktopPickerRequest = nil
                }
            )
        }
        .sheet(item: $hotkeyEditingLayer) { request in
            LayerHotkeySheet(appState: appState, layerID: request.layerID, scope: request.scope)
        }
        .sheet(item: $settingsEditingLayer) { request in
            LayerObjectSettingsSheet(appState: appState, layerID: request.layerID, scope: request.scope)
        }
        .onAppear {
            consumePendingLayerSettingsRequest()
            appState.refreshMediaLinkHealth()
        }
        .onChange(of: appState.pendingLayerSettingsRequest) { _, _ in
            consumePendingLayerSettingsRequest()
        }
    }

    private func consumePendingLayerSettingsRequest() {
        guard let req = appState.pendingLayerSettingsRequest else { return }
        appState.pendingLayerSettingsRequest = nil
        if let layer = appState.layer(withID: req.layerID, scope: req.scope) {
            openObjectSettings(for: layer, scope: req.scope)
        }
    }

    @ViewBuilder
    private func layerSection(
        title: String,
        emptyText: String,
        layers: [VideoLayer],
        scope: OverlayScope,
        windowBounds: CGRect
    ) -> some View {
        let isExternalDropTargeted = externalDropTargetScope == scope

        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)
                .contentShape(Rectangle())
                .onTapGesture {
                    isSearchFieldFocused = false
                    appState.clearLayerSelection()
                }

            if layers.isEmpty {
                Text(emptyText)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        isSearchFieldFocused = false
                        appState.clearLayerSelection()
                    }
            } else {
                ForEach(layers) { layer in
                    overlayRow(layer: layer, scope: scope, windowBounds: windowBounds)
                }
            }
        }
        .padding(4)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(isExternalDropTargeted ? Color.accentColor.opacity(0.10) : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(
                    isExternalDropTargeted ? Color.accentColor : Color.clear,
                    style: StrokeStyle(lineWidth: 1.5, dash: [5, 3])
                )
        )
        .background(
            GeometryReader { geo in
                Color.clear.preference(
                    key: SectionFramesPreferenceKey.self,
                    value: [scope: geo.frame(in: .named("compositingWindow"))]
                )
            }
        )
        .onDrop(
            of: StudioDropHandler.supportedDropTypes,
            isTargeted: Binding(
                get: { externalDropTargetScope == scope },
                set: { targeted in
                    if targeted {
                        externalDropTargetScope = scope
                    } else if externalDropTargetScope == scope {
                        externalDropTargetScope = nil
                    }
                }
            )
        ) { providers in
            StudioDropHandler.handleDrop(
                providers: providers,
                onCameraID: { deviceID in
                    appState.addCameraPiPOverlay(deviceID: deviceID, scope: scope)
                },
                onFileURLs: { urls in
                    appState.addDroppedMediaFiles(urls: urls, scope: scope)
                }
            )
        }
        .contentShape(Rectangle())
        .contextMenu {
            addLayerContextMenuItems(for: scope)
        }
    }

    @ViewBuilder
    private func addLayerContextMenuItems(for scope: OverlayScope) -> some View {
        Button("Add Text Layer") {
            appState.addTextOverlay(scope: scope, lowerThird: false)
        }
        Button("Add Lower-Third") {
            appState.addTextOverlay(scope: scope, lowerThird: true)
        }
        Button("Add Rectangle Shape") {
            appState.addShapeOverlay(scope: scope)
        }
        Button("Add Live Chat Layer") {
            appState.addLiveChatOverlay(scope: scope)
        }
        Button("Add Web Widget Layer…") {
            let layer = appState.addWebWidgetOverlay(scope: scope)
            FloatingPanelManager.shared.openObjectSettings(for: layer, scope: scope, appState: appState)
        }
        Divider()
        if appState.cameraManager.availableCameras.isEmpty {
            Button("Refresh Cameras") {
                Task { await appState.refreshPermissionsAndDevices() }
            }
        } else if appState.cameraManager.availableCameras.count == 1,
                  let cam = appState.cameraManager.availableCameras.first {
            Button("Add Camera (\(cam.name))") {
                appState.addCameraPiPOverlay(deviceID: cam.id, scope: scope)
            }
        } else {
            Menu("Add Camera") {
                ForEach(appState.cameraManager.availableCameras) { cam in
                    Button(cam.name) {
                        appState.addCameraPiPOverlay(deviceID: cam.id, scope: scope)
                    }
                }
            }
        }
        Button("Add Desktop or Application Window…") {
            desktopPickerRequest = DesktopPickerRequest(
                retargetLayerID: nil,
                retargetScope: scope
            )
        }
        Button("Add Image / Animated GIF…") {
            appState.addImageOrGIFOverlayFromPanel(scope: scope)
        }
        Button("Add Video File…") {
            appState.addVideoOverlayFromPanel(scope: scope)
        }
        if appState.hasCopiedOverlay {
            Divider()
            Button("Paste Layer (⌘V)") {
                appState.selectedLayerScope = scope
                appState.pasteAsOverlay()
            }
        }
    }

    private func filtered(_ layers: [VideoLayer]) -> [VideoLayer] {
        let sorted = layers.sorted { $0.zIndex > $1.zIndex }
        let query = appState.activeOverlaySearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return sorted }
        return sorted.filter { $0.name.localizedCaseInsensitiveContains(query) }
    }

    private func beginRename(layer: VideoLayer, scope: OverlayScope) {
        isSearchFieldFocused = false
        didCancelRename = false
        renameDraftText = layer.name
        renamingLayerKey = LayerRowKey(id: layer.id, scope: scope)
        Task { @MainActor in
            isRenameFieldFocused = true
        }
    }

    private func commitRename(layer: VideoLayer, scope: OverlayScope) {
        let key = LayerRowKey(id: layer.id, scope: scope)
        guard renamingLayerKey == key, !isShowingRenameAlert else { return }
        if didCancelRename {
            didCancelRename = false
            renamingLayerKey = nil
            isRenameFieldFocused = false
            return
        }

        let result = appState.renameLayer(id: layer.id, scope: scope, newName: renameDraftText)
        switch result {
        case .renamed, .unchanged:
            renamingLayerKey = nil
            isRenameFieldFocused = false
        case .duplicate:
            isShowingRenameAlert = true
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Layer name exists, choose another name."
            alert.addButton(withTitle: "OK")
            alert.runModal()
            isShowingRenameAlert = false
            // Stay in Rename Layer mode so the user can enter a unique name or press Esc to cancel.
            renamingLayerKey = key
            Task { @MainActor in
                isRenameFieldFocused = true
            }
        case .empty:
            // Layer must have at least 1 character in its name — stay in Rename mode.
            renamingLayerKey = key
            Task { @MainActor in
                isRenameFieldFocused = true
            }
        }
    }

    private func cancelRename() {
        didCancelRename = true
        renamingLayerKey = nil
        isRenameFieldFocused = false
    }

    private func overlayRow(
        layer: VideoLayer,
        scope: OverlayScope,
        windowBounds: CGRect
    ) -> some View {
        let rowKey = LayerRowKey(id: layer.id, scope: scope)
        let isRenaming = renamingLayerKey == rowKey
        let isSelected = appState.isLayerSelected(layer.id, scope: scope)
        let isBeingDragged: Bool = {
            if case .reordering(let ids, let dragScope, _) = dragSession, !isDragCancelled {
                return dragScope == scope && ids.contains(layer.id)
            }
            return false
        }()

        let hasSettings = hasObjectSettings(for: layer.sourceType)

        return HStack(spacing: 6) {
            // Left draggable region: 1. Grab + 2. B&W Type Icon + 3. Mini Preview + 4. Layer Name
            HStack(spacing: 6) {
                // 1. Grab 3-lines icon (fixed width so all columns align vertically)
                Image(systemName: "line.3.horizontal")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .opacity(isFiltering ? 0 : 1)
                    .frame(width: 12, alignment: .center)

                // 2. Simplified B&W Object-type Icon (fixed width)
                Image(systemName: iconForLayer(layer.sourceType))
                    .font(.caption)
                    .foregroundStyle(.primary.opacity(0.75))
                    .frame(width: 16, alignment: .center)

                // 3. Mini Preview (fixed 28×18)
                miniPreviewView(for: layer)
                    .frame(width: 28, height: 18)

                // 4. Layer Name
                if isRenaming {
                    TextField("Layer Name", text: $renameDraftText)
                        .textFieldStyle(.roundedBorder)
                        .font(.body)
                        .focused($isRenameFieldFocused)
                        .onChange(of: renameDraftText) { _, newValue in
                            if newValue.count > AppState.maxLayerNameLength {
                                renameDraftText = String(newValue.prefix(AppState.maxLayerNameLength))
                            }
                        }
                        .onSubmit {
                            commitRename(layer: layer, scope: scope)
                        }
                        .onExitCommand {
                            cancelRename()
                        }
                        .onKeyPress(.escape) {
                            cancelRename()
                            return .handled
                        }
                        .onChange(of: isRenameFieldFocused) { _, focused in
                            if !focused && !isShowingRenameAlert && renamingLayerKey == rowKey {
                                commitRename(layer: layer, scope: scope)
                            }
                        }
                } else {
                    Text(layer.name)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .opacity(layer.isVisible ? 1.0 : 0.55)
                }

                Spacer(minLength: 2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .named("compositingWindow"))
                    .onChanged { value in
                        guard !isRenaming else { return }
                        handleRowDragChanged(
                            layer: layer,
                            scope: scope,
                            value: value,
                            windowBounds: windowBounds
                        )
                    }
                    .onEnded { value in
                        guard !isRenaming else { return }
                        handleRowDragEnded(
                            value: value,
                            windowBounds: windowBounds
                        )
                    }
            )

            // 4b. Inline Play / Pause / Stop for Movie & Animated GIF layers
            mediaPlaybackControls(for: layer)

            // 5. Lock / Unlock icon (strictly B&W monochrome, fixed width 20)
            Button {
                appState.toggleLayerLock(id: layer.id, scope: scope)
            } label: {
                Image(systemName: layer.isLocked ? "lock.fill" : "lock.open")
                    .symbolRenderingMode(.monochrome)
                    .font(.caption)
                    .foregroundStyle(layer.isLocked ? Color.primary : Color.secondary.opacity(0.55))
                    .frame(width: 20, height: 18, alignment: .center)
            }
            .buttonStyle(.plain)
            .help(layer.isLocked ? "Unlock Layer" : "Lock Layer")

            // 6. Gear Settings icon (strictly B&W monochrome, fixed width 20)
            Button {
                openObjectSettings(for: layer, scope: scope)
            } label: {
                Image(systemName: "gearshape")
                    .symbolRenderingMode(.monochrome)
                    .font(.caption)
                    .foregroundStyle(hasSettings ? Color.primary.opacity(0.85) : Color.secondary.opacity(0.2))
                    .frame(width: 20, height: 18, alignment: .center)
            }
            .buttonStyle(.plain)
            .disabled(!hasSettings)
            .help(hasSettings ? "Layer Object Settings…" : "No Object Settings")

            // 6b. Layer Transitions icon (monochrome app.translucent, accent-tinted when In or Out transition is active)
            Button {
                openLayerTransitions(for: layer, scope: scope)
            } label: {
                Image(systemName: "app.translucent")
                    .symbolRenderingMode(.monochrome)
                    .font(.caption)
                    .foregroundStyle(layer.hasActiveTransition ? Color.accentColor : Color.secondary.opacity(0.6))
                    .frame(width: 20, height: 18, alignment: .center)
            }
            .buttonStyle(.plain)
            .help(layerTransitionTooltip(for: layer))

            // 6c. Layer Actions icon (monochrome dock.arrow.down.rectangle, accent-tinted when an action is configured)
            Button {
                openLayerActions(for: layer, scope: scope)
            } label: {
                Image(systemName: "dock.arrow.down.rectangle")
                    .symbolRenderingMode(.monochrome)
                    .font(.caption)
                    .foregroundStyle(layer.hasConfiguredAction ? Color.accentColor : Color.secondary.opacity(0.6))
                    .frame(width: 20, height: 18, alignment: .center)
            }
            .buttonStyle(.plain)
            .help(layerActionTooltip(for: layer))

            // 7. Visible / Invisible Eye icon (strictly B&W monochrome, fixed width 20)
            Button {
                appState.toggleLayerVisibility(id: layer.id, scope: scope)
            } label: {
                Image(systemName: layer.isVisible ? "eye" : "eye.slash")
                    .symbolRenderingMode(.monochrome)
                    .font(.caption)
                    .foregroundStyle(layer.isVisible ? Color.primary : Color.secondary.opacity(0.5))
                    .frame(width: 20, height: 18, alignment: .center)
            }
            .buttonStyle(.plain)
            .help(layer.isVisible ? "Hide Layer" : "Show Layer")

            // 8. Hot Key icon ⌘ / assigned key (fixed width 48 so right column aligns vertically)
            Button {
                hotkeyEditingLayer = LayerTargetRequest(layerID: layer.id, scope: scope)
            } label: {
                Text(layer.hotkey?.displayString ?? "⌘")
                    .font(.caption2.monospaced())
                    .lineLimit(1)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
                    .frame(width: 48, alignment: .center)
                    .background(
                        RoundedRectangle(cornerRadius: 4)
                            .fill(layer.hotkey != nil ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.12))
                    )
                    .foregroundStyle(layer.hotkey != nil ? Color.primary : Color.secondary)
            }
            .buttonStyle(.plain)
            .help(layer.hotkey.map { "Layer Hot Key: \($0.displayString) (Click to change)" } ?? "Set Layer Hot Key…")
        }
        .padding(.vertical, 5)
        .padding(.horizontal, 8)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isSelected ? Color.accentColor.opacity(0.16) : Color(nsColor: .controlBackgroundColor).opacity(0.6))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(isSelected ? Color.accentColor : Color.primary.opacity(0.06), lineWidth: isSelected ? 1.5 : 1)
        )
        .opacity(isBeingDragged ? 0.45 : 1.0)
        .background(
            GeometryReader { geo in
                Color.clear.preference(
                    key: LayerRowFramesPreferenceKey.self,
                    value: [rowKey: geo.frame(in: .named("compositingWindow"))]
                )
            }
        )
        .contextMenu {
            Button("Rename Layer...") {
                beginRename(layer: layer, scope: scope)
            }
            Button("Layer Transitions...") {
                openLayerTransitions(for: layer, scope: scope)
            }
            Button("Layer Actions...") {
                openLayerActions(for: layer, scope: scope)
            }
            Button(layer.isLocked ? "Unlock Layer" : "Lock Layer") {
                appState.toggleLayerLock(id: layer.id, scope: scope)
            }
            Divider()
            Button("Cut (⌘X)") {
                if !appState.isLayerSelected(layer.id, scope: scope) {
                    appState.setLayerSelection(ids: [layer.id], primaryID: layer.id, anchorID: layer.id, scope: scope)
                }
                appState.cutSelectedOverlay()
            }
            .disabled(layer.isLocked)
            Button("Copy (⌘C)") {
                if !appState.isLayerSelected(layer.id, scope: scope) {
                    appState.setLayerSelection(ids: [layer.id], primaryID: layer.id, anchorID: layer.id, scope: scope)
                }
                appState.copySelectedOverlay()
            }
            Button("Paste (⌘V)") {
                appState.selectedLayerScope = scope
                appState.pasteAsOverlay()
            }
            .disabled(!appState.hasCopiedOverlay)
            Divider()
            Button("Duplicate") {
                if !appState.isLayerSelected(layer.id, scope: scope) {
                    appState.setLayerSelection(ids: [layer.id], primaryID: layer.id, anchorID: layer.id, scope: scope)
                }
                appState.duplicateSelectedLayer()
            }
            Button("Delete", role: .destructive) {
                if !appState.isLayerSelected(layer.id, scope: scope) {
                    appState.setLayerSelection(ids: [layer.id], primaryID: layer.id, anchorID: layer.id, scope: scope)
                }
                appState.deleteSelectedLayer()
            }
            .disabled(layer.isLocked)
        }
    }

    private func openLayerTransitions(for layer: VideoLayer, scope: OverlayScope) {
        if appState.selectedLayerID != layer.id || appState.selectedLayerScope != scope {
            appState.setLayerSelection(ids: [layer.id], primaryID: layer.id, anchorID: layer.id, scope: scope)
        }
        FloatingPanelManager.shared.showPanel(id: CamSlammWindowID.layerTransitions, appState: appState)
    }

    private func openLayerActions(for layer: VideoLayer, scope: OverlayScope) {
        if appState.selectedLayerID != layer.id || appState.selectedLayerScope != scope {
            appState.setLayerSelection(ids: [layer.id], primaryID: layer.id, anchorID: layer.id, scope: scope)
        }
        FloatingPanelManager.shared.showPanel(id: CamSlammWindowID.layerActions, appState: appState)
    }

    private func layerActionTooltip(for layer: VideoLayer) -> String {
        guard layer.hasConfiguredAction else {
            return "Layer Actions…"
        }
        var triggers: [String] = []
        if layer.actionConfig.triggerOnOptionClick {
            triggers.append("Option-Click")
        }
        if layer.actionConfig.eventTrigger != .none {
            triggers.append(layer.actionConfig.eventTrigger.displayName)
        }
        return "Layer Actions (\(triggers.joined(separator: " / ")))"
    }

    private func layerTransitionTooltip(for layer: VideoLayer) -> String {
        var parts: [String] = []
        if layer.enterTransition.isActive {
            parts.append("In: \(layerTransitionSummary(layer.enterTransition, phase: .in))")
        }
        if layer.exitTransition.isActive {
            parts.append("Out: \(layerTransitionSummary(layer.exitTransition, phase: .out))")
        }
        if parts.isEmpty {
            return "Layer Transitions…"
        }
        return "Layer Transitions (\(parts.joined(separator: " • ")))"
    }

    private func layerTransitionSummary(_ transition: LayerTransition, phase: LayerTransitionPhase) -> String {
        guard transition.isActive else { return "None" }
        let dur = LayerTransition.formatDuration(transition.effectiveDuration)
        switch transition.effectKind {
        case .none:
            return "None"
        case .fade:
            return "Fade \(dur)s"
        case .slide:
            let dir = phase == .in ? "From \(transition.slideEdge.displayName)" : "To \(transition.slideEdge.displayName)"
            return "Slide \(dir) \(dur)s"
        }
    }

    // MARK: - Selection & Drag-Reorder Gesture State Machine

    private func handleRowDragChanged(
        layer: VideoLayer,
        scope: OverlayScope,
        value: DragGesture.Value,
        windowBounds: CGRect
    ) {
        dragPointerLocation = value.location
        isOptionCopyActive = NSEvent.modifierFlags.contains(.option)

        if dragSession == nil {
            isSearchFieldFocused = false
            let flags = NSEvent.modifierFlags
            let shiftPressed = flags.contains(.shift)
            let commandPressed = flags.contains(.command)
            isDragCancelled = false
            isPointerOutsideWindow = false

            if shiftPressed {
                appState.handleLayerClick(
                    id: layer.id,
                    scope: scope,
                    commandPressed: false,
                    shiftPressed: true
                )
                dragSession = .shiftSelecting(startID: layer.id, scope: scope)
                return
            }

            let wasSelected = appState.isLayerSelected(layer.id, scope: scope)
            dragSession = .pendingClickOrReorder(
                layerID: layer.id,
                scope: scope,
                wasSelected: wasSelected,
                commandPressed: commandPressed
            )
            return
        }

        switch dragSession {
        case .shiftSelecting(let startID, let dragScope):
            if let hitID = hitLayerID(atY: value.location.y, scope: dragScope) {
                appState.extendShiftSelection(to: hitID, startingFrom: startID, scope: dragScope)
            }

        case .pendingClickOrReorder(let layerID, let dragScope, let wasSelected, let commandPressed):
            let distance = hypot(value.translation.width, value.translation.height)
            guard distance >= 5, !isFiltering, !commandPressed else { return }

            // Dragging an unselected layer moves just that 1 layer; dragging a selected layer moves all selected layers.
            let draggedIDs: Set<UUID> = wasSelected && appState.selectedLayerScope == dragScope
                ? appState.selectedLayerIDs
                : [layerID]

            dragSession = .reordering(
                draggedIDs: draggedIDs,
                scope: dragScope,
                primaryName: layer.name
            )
            escapeMonitor.install {
                isDragCancelled = true
                dropIndicator = nil
            }
            updateDropIndicator(at: value.location, sourceScope: dragScope, windowBounds: windowBounds)

        case .reordering(_, let dragScope, _):
            guard !isDragCancelled else { return }
            let overTrash = !trashButtonFrame.isEmpty && trashButtonFrame.insetBy(dx: -8, dy: -8).contains(value.location)
            if !overTrash,
               !windowBounds.isEmpty,
               !windowBounds.contains(value.location),
               FinderDragExportHelper.supportsFinderDragOut(for: layer) {
                escapeMonitor.remove()
                dragSession = nil
                dropIndicator = nil
                isPointerOutsideWindow = false
                isHoveringTrashDuringDrag = false
                _ = FinderDragExportHelper.beginLayerFinderDragSession(for: layer)
                return
            }
            updateDropIndicator(at: value.location, sourceScope: dragScope, windowBounds: windowBounds)

        case .none:
            break
        }
    }

    private func handleRowDragEnded(
        value: DragGesture.Value,
        windowBounds: CGRect
    ) {
        escapeMonitor.remove()
        let copyRequested = NSEvent.modifierFlags.contains(.option) || isOptionCopyActive
        defer {
            dragSession = nil
            dropIndicator = nil
            isDragCancelled = false
            isPointerOutsideWindow = false
            isOptionCopyActive = false
            isHoveringTrashDuringDrag = false
        }

        guard let session = dragSession else { return }

        switch session {
        case .pendingClickOrReorder(let layerID, let scope, _, let commandPressed):
            let clickCount = NSApp.currentEvent?.clickCount ?? 1
            appState.handleLayerClick(
                id: layerID,
                scope: scope,
                commandPressed: commandPressed,
                shiftPressed: false
            )
            if !commandPressed, clickCount >= 2,
               let layer = appState.layer(withID: layerID, scope: scope),
               hasObjectSettings(for: layer.sourceType) {
                openObjectSettings(for: layer, scope: scope)
            }

        case .shiftSelecting:
            break

        case .reordering(let draggedIDs, let sourceScope, _):
            let droppedOnTrash = !trashButtonFrame.isEmpty && trashButtonFrame.insetBy(dx: -8, dy: -8).contains(value.location)
            if droppedOnTrash && !isDragCancelled {
                appState.deleteLayers(ids: draggedIDs, scope: sourceScope)
                return
            }
            let inside = windowBounds.contains(value.location)
            guard !isDragCancelled, inside, let indicator = dropIndicator else {
                return
            }
            appState.transferLayers(
                ids: draggedIDs,
                fromScope: sourceScope,
                toScope: indicator.scope,
                toDisplayIndex: indicator.displayIndex,
                copy: copyRequested
            )
        }
    }

    private func updateDropIndicator(at location: CGPoint, sourceScope: OverlayScope, windowBounds: CGRect) {
        let overTrash = !trashButtonFrame.isEmpty && trashButtonFrame.insetBy(dx: -8, dy: -8).contains(location)
        isHoveringTrashDuringDrag = overTrash
        if overTrash {
            dropIndicator = nil
            isPointerOutsideWindow = false
            return
        }
        let inside = windowBounds.contains(location)
        isPointerOutsideWindow = !inside
        guard inside else {
            dropIndicator = nil
            return
        }

        // Determine target scope from section frames ("Current Scene" is above "Show In All Scenes")
        let targetScope: OverlayScope
        if let sceneRect = sectionFrames[.scene], let globalRect = sectionFrames[.global] {
            if location.y <= sceneRect.maxY {
                targetScope = .scene
            } else if location.y >= globalRect.minY {
                targetScope = .global
            } else {
                let midpoint = (sceneRect.maxY + globalRect.minY) * 0.5
                targetScope = location.y <= midpoint ? .scene : .global
            }
        } else {
            targetScope = sourceScope
        }

        let ordered = appState.layersInDisplayOrder(scope: targetScope)
        let measured: [(index: Int, rect: CGRect)] = ordered.enumerated().compactMap { idx, item in
            guard let rect = rowFrames[LayerRowKey(id: item.id, scope: targetScope)] else { return nil }
            return (idx, rect)
        }

        if measured.isEmpty {
            // Allow dropping into an empty target section
            if let sectionRect = sectionFrames[targetScope] {
                dropIndicator = DropInsertionIndicator(
                    scope: targetScope,
                    displayIndex: 0,
                    lineY: sectionRect.maxY - 6,
                    minX: sectionRect.minX + 6,
                    width: max(40, sectionRect.width - 12)
                )
            } else {
                dropIndicator = nil
            }
            return
        }

        var chosenIndex = measured.count
        var lineY = measured.last!.rect.maxY + 2
        let minX = measured[0].rect.minX
        let width = measured[0].rect.width

        for i in measured.indices {
            let rect = measured[i].rect
            if location.y < rect.midY {
                chosenIndex = measured[i].index
                if i == 0 {
                    lineY = rect.minY - 2
                } else {
                    lineY = (measured[i - 1].rect.maxY + rect.minY) * 0.5
                }
                break
            }
        }

        dropIndicator = DropInsertionIndicator(
            scope: targetScope,
            displayIndex: chosenIndex,
            lineY: lineY,
            minX: minX,
            width: width
        )
    }

    private func hitLayerID(atY y: CGFloat, scope: OverlayScope) -> UUID? {
        let ordered = appState.layersInDisplayOrder(scope: scope)
        let measured: [(id: UUID, rect: CGRect)] = ordered.compactMap { item in
            guard let rect = rowFrames[LayerRowKey(id: item.id, scope: scope)] else { return nil }
            return (item.id, rect)
        }
        guard !measured.isEmpty else { return nil }
        if let direct = measured.first(where: { y >= $0.rect.minY && y <= $0.rect.maxY }) {
            return direct.id
        }
        if y < measured.first!.rect.minY { return measured.first!.id }
        if y > measured.last!.rect.maxY { return measured.last!.id }
        return measured.min(by: { abs($0.rect.midY - y) < abs($1.rect.midY - y) })?.id
    }

    private func iconForLayer(_ source: SourceType) -> String {
        switch source {
        case .camera: return "video"
        case .screenShare(let displayHint):
            if let displayHint, displayHint.hasPrefix(ScreenCaptureManager.windowKeyPrefix) {
                return "macwindow"
            }
            return "display"
        case .image: return "photo"
        case .video: return "film"
        case .text: return "textformat"
        case .shape: return "rectangle"
        case .liveChat: return "bubble.left.and.text.bubble.right"
        case .webWidget: return "globe"
        }
    }

    private func hasObjectSettings(for source: SourceType) -> Bool {
        switch source {
        case .camera, .video, .screenShare, .text, .liveChat, .webWidget:
            return true
        case .image, .shape:
            return false
        }
    }

    private func openObjectSettings(for layer: VideoLayer, scope: OverlayScope) {
        switch layer.sourceType {
        case .camera(let deviceID):
            appState.selectedCameraEffectsDeviceID = deviceID
            FloatingPanelManager.shared.showPanel(id: CamSlammWindowID.cameraEffects, appState: appState)
        case .screenShare:
            desktopPickerRequest = DesktopPickerRequest(retargetLayerID: layer.id, retargetScope: scope)
        case .video:
            if appState.selectedLayerID != layer.id || appState.selectedLayerScope != scope {
                appState.setLayerSelection(ids: [layer.id], primaryID: layer.id, anchorID: layer.id, scope: scope)
            }
            FloatingPanelManager.shared.showPanel(id: CamSlammWindowID.movieSettings, appState: appState)
        case .text:
            presentTextStyleDialog(for: layer, scope: scope)
        case .liveChat:
            FloatingPanelManager.shared.showPanel(id: CamSlammWindowID.liveComments, appState: appState)
        case .webWidget:
            if appState.selectedLayerID != layer.id || appState.selectedLayerScope != scope {
                appState.setLayerSelection(ids: [layer.id], primaryID: layer.id, anchorID: layer.id, scope: scope)
            }
            FloatingPanelManager.shared.showPanel(id: CamSlammWindowID.webWidgetSettings, appState: appState)
        case .image, .shape:
            break
        }
    }

    private func presentTextStyleDialog(for layer: VideoLayer, scope: OverlayScope) {
        guard case .text = layer.sourceType else { return }
        if appState.selectedLayerID != layer.id || appState.selectedLayerScope != scope {
            appState.setLayerSelection(ids: [layer.id], primaryID: layer.id, anchorID: layer.id, scope: scope)
        }
        FloatingPanelManager.shared.showPanel(id: CamSlammWindowID.textSettings, appState: appState)
    }

    @ViewBuilder
    private func mediaPlaybackControls(for layer: VideoLayer) -> some View {
        switch layer.sourceType {
        case .video:
            let status = appState.videoLoader.playbackStatus(for: layer.id)
            HStack(spacing: 3) {
                switch status {
                case .stopped:
                    Button {
                        appState.videoLoader.play(layerID: layer.id)
                    } label: {
                        Image(systemName: "play.fill")
                            .symbolRenderingMode(.monochrome)
                            .font(.caption2)
                            .frame(width: 16, height: 18)
                    }
                    .buttonStyle(.plain)
                    .help("Play Movie")
                case .playing:
                    Button {
                        appState.videoLoader.pause(layerID: layer.id)
                    } label: {
                        Image(systemName: "pause.fill")
                            .symbolRenderingMode(.monochrome)
                            .font(.caption2)
                            .frame(width: 16, height: 18)
                    }
                    .buttonStyle(.plain)
                    .help("Pause Movie")
                    Button {
                        appState.videoLoader.stop(layerID: layer.id)
                    } label: {
                        Image(systemName: "stop.fill")
                            .symbolRenderingMode(.monochrome)
                            .font(.caption2)
                            .frame(width: 16, height: 18)
                    }
                    .buttonStyle(.plain)
                    .help("Stop Movie")
                case .paused:
                    Button {
                        appState.videoLoader.play(layerID: layer.id)
                    } label: {
                        Image(systemName: "play.fill")
                            .symbolRenderingMode(.monochrome)
                            .font(.caption2)
                            .frame(width: 16, height: 18)
                    }
                    .buttonStyle(.plain)
                    .help("Resume Movie")
                    Button {
                        appState.videoLoader.stop(layerID: layer.id)
                    } label: {
                        Image(systemName: "stop.fill")
                            .symbolRenderingMode(.monochrome)
                            .font(.caption2)
                            .frame(width: 16, height: 18)
                    }
                    .buttonStyle(.plain)
                    .help("Stop Movie")
                }
            }

        case .image:
            if appState.imageLoader.cachedAsset(for: layer.id)?.isAnimatedGIF == true {
                let status = appState.imageLoader.gifPlaybackStatus(for: layer.id)
                HStack(spacing: 3) {
                    switch status {
                    case .stopped:
                        Button {
                            appState.imageLoader.playOrResumeGIF(layerID: layer.id)
                        } label: {
                            Image(systemName: "play.fill")
                                .symbolRenderingMode(.monochrome)
                                .font(.caption2)
                                .frame(width: 16, height: 18)
                        }
                        .buttonStyle(.plain)
                        .help("Play GIF")
                    case .playing:
                        Button {
                            appState.imageLoader.pauseGIF(layerID: layer.id)
                        } label: {
                            Image(systemName: "pause.fill")
                                .symbolRenderingMode(.monochrome)
                                .font(.caption2)
                                .frame(width: 16, height: 18)
                        }
                        .buttonStyle(.plain)
                        .help("Pause GIF")
                        Button {
                            appState.imageLoader.stopGIF(layerID: layer.id)
                        } label: {
                            Image(systemName: "stop.fill")
                                .symbolRenderingMode(.monochrome)
                                .font(.caption2)
                                .frame(width: 16, height: 18)
                        }
                        .buttonStyle(.plain)
                        .help("Stop / Restart GIF")
                    case .paused:
                        Button {
                            appState.imageLoader.playOrResumeGIF(layerID: layer.id)
                        } label: {
                            Image(systemName: "play.fill")
                                .symbolRenderingMode(.monochrome)
                                .font(.caption2)
                                .frame(width: 16, height: 18)
                        }
                        .buttonStyle(.plain)
                        .help("Resume GIF")
                        Button {
                            appState.imageLoader.stopGIF(layerID: layer.id)
                        } label: {
                            Image(systemName: "stop.fill")
                                .symbolRenderingMode(.monochrome)
                                .font(.caption2)
                                .frame(width: 16, height: 18)
                        }
                        .buttonStyle(.plain)
                        .help("Restart GIF")
                    }
                }
            }

        default:
            EmptyView()
        }
    }

    @ViewBuilder
    private func miniPreviewView(for layer: VideoLayer) -> some View {
        switch layer.sourceType {
        case .shape(let fillColorHex):
            let fillNSColor = TextLayerRenderer.parseHexColor(fillColorHex) ?? .systemBlue
            if layer.shapeKind == .circle {
                Ellipse()
                    .fill(Color(nsColor: fillNSColor))
                    .overlay(
                        Ellipse()
                            .strokeBorder(Color.primary.opacity(0.35), lineWidth: 0.75)
                    )
            } else {
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color(nsColor: fillNSColor))
                    .overlay(
                        RoundedRectangle(cornerRadius: 3)
                            .strokeBorder(Color.primary.opacity(0.35), lineWidth: 0.75)
                    )
            }

        case .screenShare(let displayHint):
            let isWindow = displayHint?.hasPrefix(ScreenCaptureManager.windowKeyPrefix) ?? false
            ZStack {
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color.secondary.opacity(0.14))
                Image(systemName: isWindow ? "macwindow" : "display")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.8))
            }
            .overlay(
                RoundedRectangle(cornerRadius: 3)
                    .strokeBorder(Color.primary.opacity(0.2), lineWidth: 0.5)
            )

        case .camera(let deviceID):
            ZStack {
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color.black.opacity(0.35))
                if let cg = miniPreviewStore.cameraThumbnails[deviceID] {
                    Image(decorative: cg, scale: 1.0)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 28, height: 18)
                        .clipped()
                } else {
                    Image(systemName: "video")
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 3))
            .overlay(
                RoundedRectangle(cornerRadius: 3)
                    .strokeBorder(Color.primary.opacity(0.25), lineWidth: 0.5)
            )

        case .image:
            let thumb = miniPreviewStore.mediaThumbnails[layer.id]
            ZStack(alignment: .bottomTrailing) {
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color.black.opacity(0.25))
                if let thumb {
                    Image(decorative: thumb.cgImage, scale: 1.0)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 28, height: 18)
                        .clipped()
                } else {
                    Image(systemName: "photo")
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if thumb?.isAnimatedGIF == true {
                    Text("GIF")
                        .font(.system(size: 6, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 2)
                        .padding(.vertical, 0.5)
                        .background(Color.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 2))
                        .padding(1)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 3))
            .overlay(
                RoundedRectangle(cornerRadius: 3)
                    .strokeBorder(Color.primary.opacity(0.25), lineWidth: 0.5)
            )

        case .video:
            let thumb = miniPreviewStore.mediaThumbnails[layer.id]
            ZStack {
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color.black.opacity(0.35))
                if let thumb {
                    Image(decorative: thumb.cgImage, scale: 1.0)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 28, height: 18)
                        .clipped()
                } else {
                    Image(systemName: "film")
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 3))
            .overlay(
                RoundedRectangle(cornerRadius: 3)
                    .strokeBorder(Color.primary.opacity(0.25), lineWidth: 0.5)
            )

        case .text:
            ZStack {
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color.secondary.opacity(0.14))
                Text("Aa")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.primary.opacity(0.8))
            }
            .overlay(
                RoundedRectangle(cornerRadius: 3)
                    .strokeBorder(Color.primary.opacity(0.2), lineWidth: 0.5)
            )

        case .liveChat:
            ZStack {
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color.blue.opacity(0.22))
                Image(systemName: "bubble.left.and.text.bubble.right.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(Color.blue)
            }
            .overlay(
                RoundedRectangle(cornerRadius: 3)
                    .strokeBorder(Color.blue.opacity(0.45), lineWidth: 0.5)
            )

        case .webWidget:
            ZStack {
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color.purple.opacity(0.22))
                Image(systemName: "globe")
                    .font(.system(size: 9))
                    .foregroundStyle(Color.purple)
            }
            .overlay(
                RoundedRectangle(cornerRadius: 3)
                    .strokeBorder(Color.purple.opacity(0.45), lineWidth: 0.5)
            )
        }
    }
}

// MARK: - Layer Visibility Hotkey Sheet

private struct LayerHotkeySheet: View {
    @Bindable var appState: AppState
    let layerID: UUID
    let scope: OverlayScope
    @Environment(\.dismiss) private var dismiss

    @State private var isRecording: Bool = false
    @State private var captureMonitor = SceneHotkeyCaptureMonitor()
    @State private var pendingConflictHotkey: SoundEffectHotkey?
    @State private var pendingConflict: HotkeyConflict?
    @State private var showOverrideConfirmation: Bool = false

    private var layer: VideoLayer? {
        let source = scope == .global ? appState.activeProfile.globalLayers : appState.editableScene.layers
        return source.first(where: { $0.id == layerID })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Image(systemName: "command")
                    .font(.title3)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Layer Visibility Hot Key")
                        .font(.headline)
                    Text(layer?.name ?? "Layer")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            Divider()

            HStack(spacing: 10) {
                Text("Current Key:")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                Text(layer?.hotkey?.displayString ?? "None")
                    .font(.body.monospaced().weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(Color.secondary.opacity(0.14))
                    )

                Spacer()

                if layer?.hotkey != nil {
                    Button("Clear") {
                        stopRecording()
                        clearConflict()
                        appState.setLayerHotkey(id: layerID, scope: scope, hotkey: nil)
                    }
                    .controlSize(.small)
                }

                Button(isRecording ? "Press Keys… (Esc to Cancel)" : "Set Key…") {
                    if isRecording {
                        stopRecording()
                    } else {
                        startRecording()
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(isRecording ? .orange : .accentColor)
            }

            if let conflict = pendingConflict, let candidate = pendingConflictHotkey {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(conflict.warningMessage(for: candidate))
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if conflict.isUserAssigned {
                        HStack {
                            Spacer()
                            Button("Override") {
                                showOverrideConfirmation = true
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.orange)
                        }
                    }
                }
                .padding(10)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color.orange.opacity(0.12))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(Color.orange.opacity(0.4), lineWidth: 1)
                )
            }

            Text("Tip: Use ⌘⌥ and a letter or number to toggle this layer's visibility without conflicting with built-in shortcuts.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()

            HStack {
                Spacer()
                Button("Done") {
                    stopRecording()
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 440)
        .onDisappear {
            stopRecording()
        }
        .alert("Override Hotkey?", isPresented: $showOverrideConfirmation) {
            Button("Cancel", role: .cancel) {
                showOverrideConfirmation = false
            }
            Button("Remove & Assign") {
                if let candidate = pendingConflictHotkey {
                    _ = appState.setLayerHotkey(id: layerID, scope: scope, hotkey: candidate, overrideConflict: true)
                    clearConflict()
                }
                showOverrideConfirmation = false
            }
            .keyboardShortcut(.defaultAction)
        } message: {
            if let conflict = pendingConflict {
                Text("Remove hot key from \(conflict.itemName)?")
            }
        }
    }

    private func startRecording() {
        clearConflict()
        isRecording = true
        appState.hotkeyMonitor.isCapturingCustomHotkey = true
        captureMonitor.start(
            onCaptured: { captured in
                stopRecording()
                if let conflict = appState.setLayerHotkey(id: layerID, scope: scope, hotkey: captured, overrideConflict: false) {
                    pendingConflictHotkey = captured
                    pendingConflict = conflict
                } else {
                    clearConflict()
                }
            },
            onCancel: {
                stopRecording()
            }
        )
    }

    private func stopRecording() {
        captureMonitor.stop()
        isRecording = false
        appState.hotkeyMonitor.isCapturingCustomHotkey = false
    }

    private func clearConflict() {
        pendingConflictHotkey = nil
        pendingConflict = nil
    }
}

// MARK: - Layer Object Settings Sheet (Video Playback & Text Style)

private struct MovieTransportControlsView: View {
    let videoLoader: VideoLayerLoader
    let layerID: UUID

    @State private var currentSeconds: TimeInterval = 0
    @State private var durationSeconds: TimeInterval = 0
    @State private var isPlaying: Bool = false

    private func formatTime(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        let mins = total / 60
        let secs = total % 60
        return String(format: "%d:%02d", mins, secs)
    }

    private func syncFromLoader() {
        durationSeconds = videoLoader.durationSeconds(for: layerID)
        currentSeconds = videoLoader.currentPositionSeconds(for: layerID)
        isPlaying = videoLoader.playbackStatus(for: layerID) == .playing
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Playback")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text("\(formatTime(currentSeconds)) / \(formatTime(durationSeconds))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Slider(
                value: Binding(
                    get: { min(max(0, currentSeconds), max(1, durationSeconds)) },
                    set: { newPos in
                        currentSeconds = newPos
                        videoLoader.seek(layerID: layerID, to: newPos)
                    }
                ),
                in: 0...max(1, durationSeconds)
            )
            .disabled(durationSeconds <= 0.05)

            HStack(spacing: 8) {
                Button {
                    videoLoader.rewind(layerID: layerID)
                    syncFromLoader()
                } label: {
                    Label("Rewind", systemImage: "backward.end.fill")
                }
                .controlSize(.small)

                Button {
                    videoLoader.togglePlayPause(layerID: layerID)
                    syncFromLoader()
                } label: {
                    Label(isPlaying ? "Pause" : "Play", systemImage: isPlaying ? "pause.fill" : "play.fill")
                }
                .controlSize(.small)

                Button {
                    videoLoader.stop(layerID: layerID)
                    syncFromLoader()
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                }
                .controlSize(.small)
            }
        }
        .onAppear { syncFromLoader() }
        .task(id: layerID) {
            while !Task.isCancelled {
                syncFromLoader()
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }
}

private struct LayerObjectSettingsSheet: View {
    @Bindable var appState: AppState
    let layerID: UUID
    let scope: OverlayScope
    @Environment(\.dismiss) private var dismiss
    @Environment(\.self) private var environment

    private var layer: VideoLayer? {
        let source = scope == .global ? appState.activeProfile.globalLayers : appState.editableScene.layers
        return source.first(where: { $0.id == layerID })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Image(systemName: "gearshape.fill")
                    .font(.title3)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Layer Settings")
                        .font(.headline)
                    Text(layer?.name ?? "Layer")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            Divider()

            if let layer {
                switch layer.sourceType {
                case .video(let bookmark, let options):
                    VStack(alignment: .leading, spacing: 10) {
                        MovieTransportControlsView(videoLoader: appState.videoLoader, layerID: layer.id)
                        Divider()
                        Toggle("Auto-Play When Visible", isOn: videoOptionBinding(layer: layer, bookmark: bookmark, options: options, keyPath: \.autoPlay))
                        Toggle("Loop Playback", isOn: videoOptionBinding(layer: layer, bookmark: bookmark, options: options, keyPath: \.loop))
                        Toggle("Hide When Finished", isOn: videoOptionBinding(layer: layer, bookmark: bookmark, options: options, keyPath: \.hideOnFinish))
                        Toggle("Reset to Start When Shown", isOn: videoOptionBinding(layer: layer, bookmark: bookmark, options: options, keyPath: \.resetOnShow))
                        Toggle("Mute Video Audio", isOn: videoOptionBinding(layer: layer, bookmark: bookmark, options: options, keyPath: \.isMuted))
                    }

                case .text(let content, let style):
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("Font Size")
                                .frame(width: 90, alignment: .leading)
                            Slider(value: Binding(
                                get: { Double(style.fontSize) },
                                set: { newSize in
                                    var updatedStyle = style
                                    updatedStyle.fontSize = CGFloat(newSize)
                                    var copy = layer
                                    copy.sourceType = .text(content: content, style: updatedStyle)
                                    appState.updateLayer(copy, scope: scope)
                                }
                            ), in: 12...144)
                            Text("\(Int(style.fontSize.rounded())) pt")
                                .font(.caption.monospacedDigit())
                                .frame(width: 44, alignment: .trailing)
                        }

                        HStack {
                            Text("Text Color")
                                .frame(width: 90, alignment: .leading)
                            let textNS = TextLayerRenderer.parseHexColor(style.textColorHex) ?? .white
                            ColorPicker("", selection: Binding(
                                get: { Color(nsColor: textNS) },
                                set: { newColor in
                                    let r = newColor.resolve(in: environment)
                                    var updatedStyle = style
                                    updatedStyle.textColorHex = TextLayerRenderer.hexString(
                                        red: CGFloat(r.red),
                                        green: CGFloat(r.green),
                                        blue: CGFloat(r.blue),
                                        alpha: CGFloat(r.opacity)
                                    )
                                    var copy = layer
                                    copy.sourceType = .text(content: content, style: updatedStyle)
                                    appState.updateLayer(copy, scope: scope)
                                }
                            ), supportsOpacity: true)
                            .labelsHidden()
                            Spacer()
                        }

                        HStack {
                            Text("Background")
                                .frame(width: 90, alignment: .leading)
                            let bgNS = style.backgroundColorHex.flatMap { TextLayerRenderer.parseHexColor($0) } ?? NSColor.black.withAlphaComponent(0.65)
                            ColorPicker("", selection: Binding(
                                get: { Color(nsColor: bgNS) },
                                set: { newColor in
                                    let r = newColor.resolve(in: environment)
                                    var updatedStyle = style
                                    updatedStyle.backgroundColorHex = TextLayerRenderer.hexString(
                                        red: CGFloat(r.red),
                                        green: CGFloat(r.green),
                                        blue: CGFloat(r.blue),
                                        alpha: CGFloat(r.opacity)
                                    )
                                    var copy = layer
                                    copy.sourceType = .text(content: content, style: updatedStyle)
                                    appState.updateLayer(copy, scope: scope)
                                }
                            ), supportsOpacity: true)
                            .labelsHidden()
                            Spacer()
                        }

                        Toggle("Lower-Third Style", isOn: Binding(
                            get: { style.isLowerThird },
                            set: { val in
                                var updatedStyle = style
                                updatedStyle.isLowerThird = val
                                var copy = layer
                                copy.sourceType = .text(content: content, style: updatedStyle)
                                appState.updateLayer(copy, scope: scope)
                            }
                        ))
                    }

                default:
                    Text("No additional settings for this layer type.")
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            HStack {
                Spacer()
                Button("Done") {
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 360)
    }

    private func videoOptionBinding(
        layer: VideoLayer,
        bookmark: Data,
        options: VideoPlaybackOptions,
        keyPath: WritableKeyPath<VideoPlaybackOptions, Bool>
    ) -> Binding<Bool> {
        Binding(
            get: { options[keyPath: keyPath] },
            set: { newVal in
                var updated = options
                updated[keyPath: keyPath] = newVal
                var copy = layer
                copy.sourceType = .video(bookmark: bookmark, options: updated)
                appState.updateLayer(copy, scope: scope)
            }
        )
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
                    .onKeyPress(keys: [.upArrow, .downArrow]) { keyPress in
                        let direction = keyPress.key == .upArrow ? 1 : -1
                        let next = NumericStepperMath.steppedValue(
                            current: value,
                            direction: direction,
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
    @Bindable var appState: AppState
    let layer: VideoLayer
    let scope: OverlayScope
    let onUpdate: (VideoLayer) -> Void
    let onChangeDesktopSource: () -> Void
    var onOpenTextSettings: (() -> Void)? = nil

    @Environment(\.self) private var environment

    private var currentBorderNSColor: NSColor {
        layer.borderColorHex.flatMap { TextLayerRenderer.parseHexColor($0) } ?? .white
    }

    private var canvasPixelSize: CGSize {
        appState.activeProfile.resolution.pixelSize
    }

    var body: some View {
        let sizeBox = LayerGeometryMath.sizePixels(for: layer.frame, canvasSize: canvasPixelSize)
        let cropBox = LayerGeometryMath.cropPixels(for: layer.cropInsets, frame: layer.frame, canvasSize: canvasPixelSize)
        let layerPx = LayerGeometryMath.layerPixelSize(for: layer.frame, canvasSize: canvasPixelSize)
        let canvasW = max(1, Int(canvasPixelSize.width.rounded()))
        let canvasH = max(1, Int(canvasPixelSize.height.rounded()))

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("Inspect (\(scope == .global ? "All Scenes" : "Current Scene")): \(layer.name)")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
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
                // Size inline X / Y / W / H + Size... draggable modal dialog
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Size")
                            .font(.caption.bold())
                        Spacer()
                        Button("Size...") {
                            presentSizeDialog()
                        }
                        .controlSize(.mini)
                    }

                    HStack(spacing: 5) {
                        let maxExtentX = canvasW * LayerGeometryMath.maxCanvasExtentMultiplier
                        let maxExtentY = canvasH * LayerGeometryMath.maxCanvasExtentMultiplier
                        inlinePixelField(label: "X", value: sizeBox.left, range: -maxExtentX...maxExtentX) { newVal in
                            var copy = layer
                            copy.frame = LayerGeometryMath.translatingLocation(frame: layer.frame, canvasSize: canvasPixelSize, x: newVal)
                            onUpdate(copy)
                        }
                        inlinePixelField(label: "Y", value: sizeBox.top, range: -maxExtentY...maxExtentY) { newVal in
                            var copy = layer
                            copy.frame = LayerGeometryMath.translatingLocation(frame: layer.frame, canvasSize: canvasPixelSize, y: newVal)
                            onUpdate(copy)
                        }
                        inlinePixelField(label: "W", value: sizeBox.width, range: 1...maxExtentX) { newVal in
                            var copy = layer
                            copy.frame = LayerGeometryMath.updatingSize(frame: layer.frame, canvasSize: canvasPixelSize, width: newVal)
                            onUpdate(copy)
                        }
                        inlinePixelField(label: "H", value: sizeBox.height, range: 1...maxExtentY) { newVal in
                            var copy = layer
                            copy.frame = LayerGeometryMath.updatingSize(frame: layer.frame, canvasSize: canvasPixelSize, height: newVal)
                            onUpdate(copy)
                        }
                    }
                }

                // Crop inline X / Y / W / H + Crop... draggable modal dialog
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Crop")
                            .font(.caption.bold())
                        Spacer()
                        Button("Crop...") {
                            presentCropDialog()
                        }
                        .controlSize(.mini)
                    }

                    HStack(spacing: 5) {
                        inlinePixelField(label: "X", value: cropBox.left, range: 0...layerPx.width) { newVal in
                            var copy = layer
                            copy.cropInsets = LayerGeometryMath.updatingCrop(crop: layer.cropInsets, frame: layer.frame, canvasSize: canvasPixelSize, left: newVal)
                            onUpdate(copy)
                        }
                        inlinePixelField(label: "Y", value: cropBox.top, range: 0...layerPx.height) { newVal in
                            var copy = layer
                            copy.cropInsets = LayerGeometryMath.updatingCrop(crop: layer.cropInsets, frame: layer.frame, canvasSize: canvasPixelSize, top: newVal)
                            onUpdate(copy)
                        }
                        inlinePixelField(label: "W", value: cropBox.width, range: 1...layerPx.width) { newVal in
                            var copy = layer
                            copy.cropInsets = LayerGeometryMath.updatingCrop(crop: layer.cropInsets, frame: layer.frame, canvasSize: canvasPixelSize, width: newVal)
                            onUpdate(copy)
                        }
                        inlinePixelField(label: "H", value: cropBox.height, range: 1...layerPx.height) { newVal in
                            var copy = layer
                            copy.cropInsets = LayerGeometryMath.updatingCrop(crop: layer.cropInsets, frame: layer.frame, canvasSize: canvasPixelSize, height: newVal)
                            onUpdate(copy)
                        }
                    }
                }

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
                    Text("Border Color").font(.caption).frame(width: 72, alignment: .leading)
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
                    HStack(spacing: 6) {
                        TextField("Overlay Text", text: Binding(
                            get: { content },
                            set: { newText in
                                var copy = layer
                                var updatedStyle = style
                                updatedStyle.richTextRTFData = nil
                                copy.sourceType = .text(content: newText, style: updatedStyle)
                                onUpdate(copy)
                            }
                        ))
                        .textFieldStyle(.roundedBorder)

                        Button {
                            onOpenTextSettings?()
                        } label: {
                            Image(systemName: "gearshape")
                                .symbolRenderingMode(.monochrome)
                                .font(.body)
                                .foregroundStyle(Color.primary.opacity(0.85))
                                .frame(width: 24, height: 22)
                        }
                        .buttonStyle(.borderless)
                        .help("Text Style Settings…")
                    }
                }

                if layer.sourceType.supportsChromaKey {
                    let ck = layer.chromaKey
                    let keyNSColor = TextLayerRenderer.parseHexColor(ck.keyColorHex) ?? NSColor(srgbRed: 0, green: 0.694, blue: 0.251, alpha: 1)
                    HStack(spacing: 6) {
                        Toggle("Green Screen", isOn: Binding(
                            get: { ck.isEnabled },
                            set: { enabled in
                                var copy = layer
                                copy.chromaKey.isEnabled = enabled
                                onUpdate(copy)
                            }
                        ))
                        .toggleStyle(.checkbox)
                        .font(.caption)

                        ColorPicker("", selection: Binding(
                            get: { Color(nsColor: keyNSColor) },
                            set: { newColor in
                                let resolved = newColor.resolve(in: environment)
                                let hex = ChromaKeyConfig.sanitizedOpaqueHex(TextLayerRenderer.hexString(
                                    red: CGFloat(resolved.red),
                                    green: CGFloat(resolved.green),
                                    blue: CGFloat(resolved.blue),
                                    alpha: 1.0
                                ))
                                var copy = layer
                                copy.chromaKey.keyColorHex = hex
                                onUpdate(copy)
                            }
                        ), supportsOpacity: false)
                        .labelsHidden()
                        .help("Key Color (no transparency allowed)")

                        Slider(
                            value: Binding(
                                get: { Double(ck.fadeLevel) },
                                set: { val in
                                    var copy = layer
                                    copy.chromaKey.fadeLevel = CGFloat(val.rounded())
                                    onUpdate(copy)
                                }
                            ),
                            in: 0...100
                        )
                        .disabled(!ck.isEnabled)
                        .help("Fade Level (Chroma Key cutoff)")

                        Button("Settings…") {
                            presentChromaKeyDialog()
                        }
                        .controlSize(.small)
                    }
                }

                if layer.sourceType.supportsLayerDropShadow {
                    let ds = layer.dropShadow
                    let shadowNS = TextLayerRenderer.parseHexColor(ds.colorHex) ?? .black
                    HStack(spacing: 8) {
                        Toggle("Drop Shadow", isOn: Binding(
                            get: { ds.isEnabled },
                            set: { enabled in
                                appState.recordUndoSnapshot()
                                var updated = layer
                                updated.dropShadow.isEnabled = enabled
                                appState.updateLayer(updated, scope: scope, persist: true)
                            }
                        ))
                        .toggleStyle(.checkbox)
                        .font(.caption.weight(.medium))

                        RoundedRectangle(cornerRadius: 3)
                            .fill(Color(nsColor: shadowNS))
                            .frame(width: 16, height: 14)
                            .overlay(
                                RoundedRectangle(cornerRadius: 3)
                                    .strokeBorder(Color.secondary.opacity(0.45), lineWidth: 0.75)
                            )

                        Text("\(Int(ds.offset.rounded()))px • \(Int(ds.intensity.rounded()))%")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)

                        Spacer()

                        Button {
                            presentDropShadowDialog()
                        } label: {
                            Image(systemName: "gearshape")
                                .font(.caption)
                        }
                        .buttonStyle(.borderless)
                        .help("Open Drop Shadow Settings")
                    }
                }

                if case .screenShare(let displayHint) = layer.sourceType {
                    HStack(spacing: 8) {
                        Image(systemName: (displayHint?.hasPrefix(ScreenCaptureManager.windowKeyPrefix) ?? false) ? "macwindow" : "display")
                            .foregroundStyle(.secondary)
                        Text(layer.name)
                            .font(.caption)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer()
                        Button("Change Desktop / Window…") {
                            onChangeDesktopSource()
                        }
                        .controlSize(.small)
                    }
                }
            }
            .disabled(layer.isLocked)
            .opacity(layer.isLocked ? 0.55 : 1.0)
        }
        .padding(10)
    }

    private func presentDropShadowDialog() {
        if appState.selectedLayerID != layer.id || appState.selectedLayerScope != scope {
            appState.setLayerSelection(ids: [layer.id], primaryID: layer.id, anchorID: layer.id, scope: scope)
        }
        FloatingPanelManager.shared.showPanel(id: CamSlammWindowID.dropShadowSettings, appState: appState)
    }

    private func presentChromaKeyDialog() {
        appState.greenScreenPanelCameraID = nil
        if appState.selectedLayerID != layer.id || appState.selectedLayerScope != scope {
            appState.setLayerSelection(ids: [layer.id], primaryID: layer.id, anchorID: layer.id, scope: scope)
        }
        FloatingPanelManager.shared.showPanel(id: CamSlammWindowID.greenScreen, appState: appState)
    }

    private func inlinePixelField(
        label: String,
        value: Int,
        range: ClosedRange<Int>,
        onChange: @escaping (Int) -> Void
    ) -> some View {
        HStack(spacing: 3) {
            Text(label)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 11, alignment: .trailing)
            PixelStepperTextField(value: value, range: range, onChange: onChange)
                .frame(minWidth: 40, maxWidth: .infinity, minHeight: 21, maxHeight: 21)
        }
    }

    private func presentCropDialog() {
        if appState.selectedLayerID != layer.id || appState.selectedLayerScope != scope {
            appState.setLayerSelection(ids: [layer.id], primaryID: layer.id, anchorID: layer.id, scope: scope)
        }
        FloatingPanelManager.shared.showPanel(id: CamSlammWindowID.cropSettings, appState: appState)
    }

    private func presentSizeDialog() {
        if appState.selectedLayerID != layer.id || appState.selectedLayerScope != scope {
            appState.setLayerSelection(ids: [layer.id], primaryID: layer.id, anchorID: layer.id, scope: scope)
        }
        FloatingPanelManager.shared.showPanel(id: CamSlammWindowID.sizeSettings, appState: appState)
    }
}

// MARK: - Arrow-Steppable Pixel Text Field (`↑`/`↓` ±1, `⇧↑`/`⇧↓` ±10)

private struct PixelStepperTextField: NSViewRepresentable {
    let value: Int
    let range: ClosedRange<Int>
    let onChange: (Int) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.delegate = context.coordinator
        field.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        field.alignment = .right
        field.bezelStyle = .roundedBezel
        field.isBordered = true
        field.isEditable = true
        field.lineBreakMode = .byClipping
        field.usesSingleLineMode = true
        field.stringValue = "\(value)"
        return field
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        context.coordinator.parent = self
        let formatted = "\(value)"
        if nsView.currentEditor() == nil {
            if nsView.stringValue != formatted {
                nsView.stringValue = formatted
            }
        } else if context.coordinator.didJustStepWithArrow,
                  let editor = nsView.currentEditor() {
            nsView.stringValue = formatted
            editor.string = formatted
            context.coordinator.didJustStepWithArrow = false
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: PixelStepperTextField
        var didJustStepWithArrow: Bool = false

        init(parent: PixelStepperTextField) {
            self.parent = parent
        }

        private func commitParsedValue(from raw: String, field: NSTextField) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if let parsed = Int(trimmed) {
                let clamped = min(max(parsed, parent.range.lowerBound), parent.range.upperBound)
                if clamped != parent.value {
                    parent.onChange(clamped)
                }
                field.stringValue = "\(clamped)"
            } else {
                field.stringValue = "\(parent.value)"
            }
        }

        private func step(up: Bool, shiftHeld: Bool, field: NSTextField) {
            let current = Int(field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)) ?? parent.value
            let delta = (shiftHeld ? 10 : 1) * (up ? 1 : -1)
            let next = min(max(current + delta, parent.range.lowerBound), parent.range.upperBound)
            didJustStepWithArrow = true
            field.stringValue = "\(next)"
            field.currentEditor()?.string = "\(next)"
            if next != parent.value {
                parent.onChange(next)
            }
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            commitParsedValue(from: field.stringValue, field: field)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard let field = control as? NSTextField else { return false }
            let event = NSApp.currentEvent
            let shiftHeld = event?.modifierFlags.contains(.shift) ?? false

            if let keyCode = event?.keyCode, event?.type == .keyDown {
                if keyCode == 126 { // Up Arrow
                    step(up: true, shiftHeld: shiftHeld, field: field)
                    return true
                }
                if keyCode == 125 { // Down Arrow
                    step(up: false, shiftHeld: shiftHeld, field: field)
                    return true
                }
            }

            switch commandSelector {
            case #selector(NSResponder.moveUp(_:)):
                step(up: true, shiftHeld: false, field: field)
                return true
            case #selector(NSResponder.moveUpAndModifySelection(_:)):
                step(up: true, shiftHeld: true, field: field)
                return true
            case #selector(NSResponder.moveDown(_:)):
                step(up: false, shiftHeld: false, field: field)
                return true
            case #selector(NSResponder.moveDownAndModifySelection(_:)):
                step(up: false, shiftHeld: true, field: field)
                return true
            case #selector(NSResponder.insertNewline(_:)):
                commitParsedValue(from: field.stringValue, field: field)
                return true
            default:
                return false
            }
        }
    }
}

// MARK: - Draggable Modal Panel Presenter & Live Crop / Size Dialogs

@MainActor
private final class ModalShortcutBridge {
    var onOK: (() -> Void)?
    var onCancel: (() -> Void)?
    var onReset: (() -> Void)?
}

@MainActor
private enum DraggableModalPanelPresenter {
    final class CloseDelegate: NSObject, NSWindowDelegate {
        var didDismissExplicitly: Bool = false
        let onCancelClose: @MainActor () -> Void

        init(onCancelClose: @escaping @MainActor () -> Void) {
            self.onCancelClose = onCancelClose
        }

        func windowShouldClose(_ sender: NSWindow) -> Bool {
            if !didDismissExplicitly {
                onCancelClose()
                NSApp.stopModal(withCode: .cancel)
            }
            return true
        }
    }

    static func present<Content: View>(
        title: String,
        contentSize: NSSize,
        allowReturnInTextView: Bool = false,
        onCancelClose: @escaping @MainActor () -> Void,
        @ViewBuilder content: @escaping (@escaping @MainActor (Bool) -> Void, ModalShortcutBridge) -> Content
    ) {
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: contentSize),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        panel.title = title
        panel.isFloatingPanel = false
        panel.worksWhenModal = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.isMovableByWindowBackground = false
        panel.level = .modalPanel

        let delegate = CloseDelegate(onCancelClose: onCancelClose)
        panel.delegate = delegate

        let shortcuts = ModalShortcutBridge()

        let dismiss: @MainActor (Bool) -> Void = { accepted in
            delegate.didDismissExplicitly = true
            NSApp.stopModal(withCode: accepted ? .OK : .cancel)
            panel.orderOut(nil)
        }

        let hosting = NSHostingController(rootView: content(dismiss, shortcuts))
        panel.contentViewController = hosting
        panel.setContentSize(contentSize)
        panel.center()
        panel.makeKeyAndOrderFront(nil)

        let keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let cleanMods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if event.keyCode == 53 && cleanMods.isEmpty { // Esc -> Cancel
                MainActor.assumeIsolated {
                    panel.makeFirstResponder(nil)
                    shortcuts.onCancel?()
                }
                return nil
            }
            if (event.keyCode == 36 || event.keyCode == 76) && cleanMods == .command { // ⌘⏎ -> OK (always)
                MainActor.assumeIsolated {
                    panel.makeFirstResponder(nil)
                    shortcuts.onOK?()
                }
                return nil
            }
            if (event.keyCode == 36 || event.keyCode == 76) && cleanMods.isEmpty { // Return / Enter -> OK
                let isMultiLineTextView: Bool = MainActor.assumeIsolated {
                    if allowReturnInTextView,
                       let tv = panel.firstResponder as? NSTextView,
                       !tv.isFieldEditor {
                        return true
                    }
                    return false
                }
                if !isMultiLineTextView {
                    MainActor.assumeIsolated {
                        panel.makeFirstResponder(nil)
                        shortcuts.onOK?()
                    }
                    return nil
                }
            }
            if event.keyCode == 15 && cleanMods == .command { // ⌘R -> Reset (keep dialog open)
                MainActor.assumeIsolated {
                    panel.makeFirstResponder(nil)
                    shortcuts.onReset?()
                }
                return nil
            }
            return event
        }
        defer {
            if let keyMonitor {
                NSEvent.removeMonitor(keyMonitor)
            }
        }

        NSApp.runModal(for: panel)
        panel.delegate = nil
    }
}

// MARK: - Resizable Text Settings Floating Panel

@MainActor
public final class RichTextEditorController {
    weak var textView: NSTextView?

    /// Reliably resolves a font for `family` at `size`, preserving Bold/Italic traits from `oldFont` if supported.
    public static func resolveFont(family: String, size: CGFloat, preservingTraitsFrom oldFont: NSFont?) -> NSFont {
        let clampedSize = max(10, min(240, size))
        let descriptor = NSFontDescriptor(fontAttributes: [.family: family])
        var resolved = NSFont(descriptor: descriptor, size: clampedSize)
            ?? NSFont(name: family, size: clampedSize)
            ?? NSFont.systemFont(ofSize: clampedSize)

        if let oldFont {
            let manager = NSFontManager.shared
            let oldTraits = manager.traits(of: oldFont)
            if oldTraits.contains(.boldFontMask) {
                let bolded = manager.convert(resolved, toHaveTrait: .boldFontMask)
                if bolded.familyName == resolved.familyName {
                    resolved = bolded
                }
            }
            if oldTraits.contains(.italicFontMask) {
                let italicized = manager.convert(resolved, toHaveTrait: .italicFontMask)
                if italicized.familyName == resolved.familyName {
                    resolved = italicized
                }
            }
        }
        return resolved
    }

    func currentSelectionAttributes() -> [NSAttributedString.Key: Any] {
        guard let tv = textView else { return [:] }
        let range = tv.selectedRange()
        if let storage = tv.textStorage, storage.length > 0 {
            let idx = min(range.location, max(0, storage.length - 1))
            return storage.attributes(at: idx, effectiveRange: nil)
        }
        return tv.typingAttributes
    }

    func applyFontFamily(_ family: String) {
        guard let tv = textView, let storage = tv.textStorage else { return }
        let targetRange = effectiveRange(in: tv)
        storage.beginEditing()
        if targetRange.length > 0 {
            storage.enumerateAttribute(.font, in: targetRange) { value, subRange, _ in
                let oldFont = value as? NSFont
                let size = oldFont?.pointSize ?? 36
                let newFont = Self.resolveFont(family: family, size: size, preservingTraitsFrom: oldFont)
                storage.addAttribute(.font, value: newFont, range: subRange)
            }
        }
        storage.endEditing()
        let curFont = tv.typingAttributes[.font] as? NSFont
        tv.typingAttributes[.font] = Self.resolveFont(
            family: family,
            size: curFont?.pointSize ?? 36,
            preservingTraitsFrom: curFont
        )
        tv.didChangeText()
    }

    func applyFontSize(_ size: CGFloat) {
        guard let tv = textView, let storage = tv.textStorage else { return }
        let clamped = max(10, min(240, size))
        let targetRange = effectiveRange(in: tv)
        let manager = NSFontManager.shared
        storage.beginEditing()
        if targetRange.length > 0 {
            storage.enumerateAttribute(.font, in: targetRange) { value, subRange, _ in
                let oldFont = (value as? NSFont) ?? NSFont.systemFont(ofSize: clamped)
                let newFont = manager.convert(oldFont, toSize: clamped)
                storage.addAttribute(.font, value: newFont, range: subRange)
            }
        }
        storage.endEditing()
        if let curFont = tv.typingAttributes[.font] as? NSFont {
            tv.typingAttributes[.font] = manager.convert(curFont, toSize: clamped)
        }
        tv.didChangeText()
    }

    public static func steppedFontFamily(current: String, in families: [String], delta: Int) -> String {
        guard !families.isEmpty else { return current }
        let count = families.count
        guard let idx = families.firstIndex(of: current) else {
            return delta >= 0 ? families[0] : families[count - 1]
        }
        let nextIdx = ((idx + delta) % count + count) % count
        return families[nextIdx]
    }

    public static func hasItalic(in attrs: [NSAttributedString.Key: Any]) -> Bool {
        if let obliqueness = attrs[.obliqueness] as? NSNumber, obliqueness.doubleValue > 0.01 {
            return true
        }
        if let font = attrs[.font] as? NSFont {
            if NSFontManager.shared.traits(of: font).contains(.italicFontMask) {
                return true
            }
            if font.fontDescriptor.symbolicTraits.contains(.italic) {
                return true
            }
        }
        return false
    }

    public static func applyItalic(to font: NSFont, enable: Bool) -> (font: NSFont, obliqueness: CGFloat?) {
        let manager = NSFontManager.shared
        if enable {
            let converted = manager.convert(font, toHaveTrait: .italicFontMask)
            if manager.traits(of: converted).contains(.italicFontMask)
                || converted.fontDescriptor.symbolicTraits.contains(.italic) {
                return (converted, nil)
            }
            let italicDesc = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(.italic))
            if let descFont = NSFont(descriptor: italicDesc, size: font.pointSize),
               (manager.traits(of: descFont).contains(.italicFontMask)
                || descFont.fontDescriptor.symbolicTraits.contains(.italic)) {
                return (descFont, nil)
            }
            // Fallback for fonts without a dedicated italic member (e.g. system UI or display fonts).
            return (font, 0.22)
        } else {
            var unitalic = manager.convert(font, toNotHaveTrait: .italicFontMask)
            if manager.traits(of: unitalic).contains(.italicFontMask)
                || unitalic.fontDescriptor.symbolicTraits.contains(.italic) {
                var traits = unitalic.fontDescriptor.symbolicTraits
                traits.remove(.italic)
                let plainDesc = unitalic.fontDescriptor.withSymbolicTraits(traits)
                if let descFont = NSFont(descriptor: plainDesc, size: unitalic.pointSize) {
                    unitalic = descFont
                }
            }
            return (unitalic, nil)
        }
    }

    func toggleTrait(_ trait: NSFontTraitMask) {
        guard let tv = textView, let storage = tv.textStorage else { return }
        let targetRange = effectiveRange(in: tv)
        let manager = NSFontManager.shared
        let currentAttrs = currentSelectionAttributes()
        let curFont = (currentAttrs[.font] as? NSFont) ?? NSFont.systemFont(ofSize: 36)

        if trait == .italicFontMask {
            let currentlyItalic = Self.hasItalic(in: currentAttrs)
            let enable = !currentlyItalic
            storage.beginEditing()
            if targetRange.length > 0 {
                storage.enumerateAttribute(.font, in: targetRange) { value, subRange, _ in
                    let oldFont = (value as? NSFont) ?? curFont
                    let result = Self.applyItalic(to: oldFont, enable: enable)
                    storage.addAttribute(.font, value: result.font, range: subRange)
                    if let obliq = result.obliqueness {
                        storage.addAttribute(.obliqueness, value: NSNumber(value: Double(obliq)), range: subRange)
                    } else {
                        storage.removeAttribute(.obliqueness, range: subRange)
                    }
                }
            }
            storage.endEditing()
            if let typingFont = tv.typingAttributes[.font] as? NSFont {
                let result = Self.applyItalic(to: typingFont, enable: enable)
                tv.typingAttributes[.font] = result.font
                if let obliq = result.obliqueness {
                    tv.typingAttributes[.obliqueness] = NSNumber(value: Double(obliq))
                } else {
                    tv.typingAttributes.removeValue(forKey: .obliqueness)
                }
            }
            tv.didChangeText()
            return
        }

        let hasTrait = manager.traits(of: curFont).contains(trait)
        storage.beginEditing()
        if targetRange.length > 0 {
            storage.enumerateAttribute(.font, in: targetRange) { value, subRange, _ in
                let oldFont = (value as? NSFont) ?? curFont
                let converted = hasTrait
                    ? manager.convert(oldFont, toNotHaveTrait: trait)
                    : manager.convert(oldFont, toHaveTrait: trait)
                storage.addAttribute(.font, value: converted, range: subRange)
            }
        }
        storage.endEditing()
        if let typingFont = tv.typingAttributes[.font] as? NSFont {
            tv.typingAttributes[.font] = hasTrait
                ? manager.convert(typingFont, toNotHaveTrait: trait)
                : manager.convert(typingFont, toHaveTrait: trait)
        }
        tv.didChangeText()
    }

    func toggleUnderline() {
        guard let tv = textView, let storage = tv.textStorage else { return }
        let targetRange = effectiveRange(in: tv)
        let currentVal = (currentSelectionAttributes()[.underlineStyle] as? Int) ?? 0
        let nextVal = currentVal == 0 ? NSUnderlineStyle.single.rawValue : 0
        storage.beginEditing()
        if targetRange.length > 0 {
            if nextVal == 0 {
                storage.removeAttribute(.underlineStyle, range: targetRange)
            } else {
                storage.addAttribute(.underlineStyle, value: nextVal, range: targetRange)
            }
        }
        storage.endEditing()
        if nextVal == 0 {
            tv.typingAttributes.removeValue(forKey: .underlineStyle)
        } else {
            tv.typingAttributes[.underlineStyle] = nextVal
        }
        tv.didChangeText()
    }

    func toggleStrikethrough() {
        guard let tv = textView, let storage = tv.textStorage else { return }
        let targetRange = effectiveRange(in: tv)
        let currentVal = (currentSelectionAttributes()[.strikethroughStyle] as? Int) ?? 0
        let nextVal = currentVal == 0 ? NSUnderlineStyle.single.rawValue : 0
        storage.beginEditing()
        if targetRange.length > 0 {
            if nextVal == 0 {
                storage.removeAttribute(.strikethroughStyle, range: targetRange)
            } else {
                storage.addAttribute(.strikethroughStyle, value: nextVal, range: targetRange)
            }
        }
        storage.endEditing()
        if nextVal == 0 {
            tv.typingAttributes.removeValue(forKey: .strikethroughStyle)
        } else {
            tv.typingAttributes[.strikethroughStyle] = nextVal
        }
        tv.didChangeText()
    }

    func applyTextColor(_ color: NSColor) {
        guard let tv = textView, let storage = tv.textStorage else { return }
        let targetRange = effectiveRange(in: tv)
        storage.beginEditing()
        if targetRange.length > 0 {
            storage.addAttribute(.foregroundColor, value: color, range: targetRange)
        }
        storage.endEditing()
        tv.typingAttributes[.foregroundColor] = color
        tv.didChangeText()
    }

    func applyBlockParagraph(alignment: TextAlignmentOption, lineHeightMultiple: CGFloat) {
        guard let tv = textView, let storage = tv.textStorage else { return }
        let pStyle = NSMutableParagraphStyle()
        switch alignment {
        case .leading: pStyle.alignment = .left
        case .center: pStyle.alignment = .center
        case .trailing: pStyle.alignment = .right
        }
        pStyle.lineHeightMultiple = max(0.8, min(2.5, lineHeightMultiple))
        let fullRange = NSRange(location: 0, length: storage.length)
        storage.beginEditing()
        if fullRange.length > 0 {
            storage.addAttribute(.paragraphStyle, value: pStyle, range: fullRange)
        }
        storage.endEditing()
        tv.typingAttributes[.paragraphStyle] = pStyle
        tv.didChangeText()
    }

    func replaceContents(with attributed: NSAttributedString) {
        guard let tv = textView, let storage = tv.textStorage else { return }
        storage.setAttributedString(attributed)
    }

    func openEmojiPicker() {
        if let tv = textView, let win = tv.window {
            win.makeKeyAndOrderFront(nil)
            win.makeFirstResponder(tv)
        }
        NSApp.orderFrontCharacterPalette(nil)
    }

    private func effectiveRange(in tv: NSTextView) -> NSRange {
        let sel = tv.selectedRange()
        if sel.length > 0 {
            return sel
        }
        return NSRange(location: 0, length: tv.textStorage?.length ?? 0)
    }
}

/// Custom NSTextView that paints the layer's background color tightly around the rendered text
/// (union of all line fragments for multi-line text) rather than filling the entire editor box.
private final class TightBackgroundTextView: NSTextView {
    var textBackgroundColor: NSColor? = nil {
        didSet { needsDisplay = true }
    }
    var backgroundCornerRadius: CGFloat = 10 {
        didSet { needsDisplay = true }
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard let bgColor = textBackgroundColor,
              let lm = layoutManager,
              let tc = textContainer,
              let storage = textStorage,
              storage.length > 0 else { return }

        lm.ensureLayout(for: tc)
        let glyphRange = lm.glyphRange(for: tc)
        guard glyphRange.length > 0 else { return }

        var unionRect = NSRect.null
        lm.enumerateLineFragments(forGlyphRange: glyphRange) { _, usedRect, _, _, _ in
            if !usedRect.isEmpty {
                unionRect = unionRect.isNull ? usedRect : unionRect.union(usedRect)
            }
        }
        guard !unionRect.isNull else { return }

        let origin = textContainerOrigin
        let padX: CGFloat = 10
        let padY: CGFloat = 6
        let boxRect = NSRect(
            x: unionRect.minX + origin.x - padX,
            y: unionRect.minY + origin.y - padY,
            width: unionRect.width + padX * 2,
            height: unionRect.height + padY * 2
        )
        let path = NSBezierPath(roundedRect: boxRect, xRadius: backgroundCornerRadius, yRadius: backgroundCornerRadius)
        bgColor.setFill()
        path.fill()
    }
}

private struct RichTextEditorView: NSViewRepresentable {
    let initialAttributedString: NSAttributedString
    let textBackgroundColor: NSColor?
    let backgroundCornerRadius: CGFloat
    let controller: RichTextEditorController
    let onContentChanged: (String, Data?) -> Void
    let onSelectionChanged: ([NSAttributedString.Key: Any]) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.drawsBackground = false
        scroll.borderType = .noBorder

        let tv = TightBackgroundTextView()
        tv.isRichText = true
        tv.allowsUndo = true
        tv.isEditable = true
        tv.isSelectable = true
        tv.usesFontPanel = true
        tv.drawsBackground = false
        tv.insertionPointColor = .white
        tv.textContainerInset = NSSize(width: 14, height: 10)
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = true
        tv.textBackgroundColor = textBackgroundColor
        tv.backgroundCornerRadius = backgroundCornerRadius
        tv.delegate = context.coordinator

        tv.textStorage?.setAttributedString(initialAttributedString)
        controller.textView = tv
        scroll.documentView = tv

        DispatchQueue.main.async {
            onSelectionChanged(controller.currentSelectionAttributes())
        }
        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        if let tv = nsView.documentView as? TightBackgroundTextView {
            controller.textView = tv
            tv.textBackgroundColor = textBackgroundColor
            tv.backgroundCornerRadius = backgroundCornerRadius
            tv.needsDisplay = true
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: RichTextEditorView

        init(parent: RichTextEditorView) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let tv = notification.object as? NSTextView,
                  let storage = tv.textStorage else { return }
            tv.needsDisplay = true
            let plain = storage.string
            let rtf = TextLayerRenderer.encodeRTF(from: storage)
            parent.onContentChanged(plain, rtf)
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            parent.onSelectionChanged(parent.controller.currentSelectionAttributes())
        }
    }
}

private struct WYSIWYGFontPopUpButton: NSViewRepresentable {
    let families: [String]
    let selection: String
    let onSelect: (String) -> Void

    @MainActor
    final class Coordinator: NSObject {
        var onSelect: (String) -> Void
        var populatedFamilies: [String] = []

        init(onSelect: @escaping (String) -> Void) {
            self.onSelect = onSelect
        }

        @objc func selectionChanged(_ sender: NSPopUpButton) {
            guard let title = sender.selectedItem?.representedObject as? String
                    ?? sender.selectedItem?.title else { return }
            onSelect(title)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onSelect: onSelect)
    }

    func makeNSView(context: Context) -> NSPopUpButton {
        let popUp = NSPopUpButton(frame: .zero, pullsDown: false)
        popUp.controlSize = .regular
        popUp.target = context.coordinator
        popUp.action = #selector(Coordinator.selectionChanged(_:))
        popUp.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        populateMenu(popUp, families: families, coordinator: context.coordinator)
        selectItem(in: popUp, family: selection)
        return popUp
    }

    func updateNSView(_ nsView: NSPopUpButton, context: Context) {
        context.coordinator.onSelect = onSelect
        if context.coordinator.populatedFamilies != families {
            populateMenu(nsView, families: families, coordinator: context.coordinator)
        }
        selectItem(in: nsView, family: selection)
    }

    private func populateMenu(_ popUp: NSPopUpButton, families: [String], coordinator: Coordinator) {
        let menu = NSMenu()
        for family in families {
            let item = NSMenuItem(title: family, action: nil, keyEquivalent: "")
            item.representedObject = family
            let previewFont = RichTextEditorController.resolveFont(family: family, size: 13, preservingTraitsFrom: nil)
            item.attributedTitle = NSAttributedString(
                string: family,
                attributes: [.font: previewFont]
            )
            menu.addItem(item)
        }
        popUp.menu = menu
        coordinator.populatedFamilies = families
    }

    private func selectItem(in popUp: NSPopUpButton, family: String) {
        if let idx = families.firstIndex(of: family) {
            if popUp.indexOfSelectedItem != idx {
                popUp.selectItem(at: idx)
            }
        }
    }
}

public enum TextEditorBackdropPreferences {
    public static let useCheckerboardKey = "com.camslamm.textEditorUseCheckerboard"
    public static let backdropColorHexKey = "com.camslamm.textEditorBackdropColorHex"
    public static let defaultBackdropColorHex = "#1C1F29FF"

    public static func resolvedBackdropNSColor(from hex: String) -> NSColor {
        if let parsed = TextLayerRenderer.parseHexColor(hex) {
            let srgb = parsed.usingColorSpace(.sRGB) ?? parsed
            return NSColor(
                srgbRed: srgb.redComponent,
                green: srgb.greenComponent,
                blue: srgb.blueComponent,
                alpha: 1.0
            )
        }
        return NSColor(srgbRed: 0.11, green: 0.12, blue: 0.16, alpha: 1.0)
    }

    public static func sanitizedHex(from color: NSColor) -> String {
        let srgb = color.usingColorSpace(.sRGB) ?? color
        return TextLayerRenderer.hexString(
            red: srgb.redComponent,
            green: srgb.greenComponent,
            blue: srgb.blueComponent,
            alpha: 1.0
        )
    }
}

private struct CheckerboardBackdropView: View {
    var tileSize: CGFloat = 10

    var body: some View {
        Canvas { context, size in
            let lightColor = Color.white
            let darkColor = Color(white: 0.80)
            let cols = Int(ceil(size.width / tileSize))
            let rows = Int(ceil(size.height / tileSize))
            for row in 0..<rows {
                for col in 0..<cols {
                    let rect = CGRect(
                        x: CGFloat(col) * tileSize,
                        y: CGFloat(row) * tileSize,
                        width: tileSize,
                        height: tileSize
                    )
                    let isLight = (row + col).isMultiple(of: 2)
                    context.fill(Path(rect), with: .color(isLight ? lightColor : darkColor))
                }
            }
        }
        .allowsHitTesting(false)
    }
}

public struct TextSettingsWindowView: View {
    @Bindable var appState: AppState
    @Environment(\.self) private var environment

    @AppStorage(TextEditorBackdropPreferences.useCheckerboardKey) private var editorUseCheckerboard: Bool = false
    @AppStorage(TextEditorBackdropPreferences.backdropColorHexKey) private var editorBackdropColorHex: String = TextEditorBackdropPreferences.defaultBackdropColorHex

    @State private var controller = RichTextEditorController()
    @State private var snapshotLayer: VideoLayer? = nil
    @State private var snapshotScope: OverlayScope = .scene
    @State private var draftContent: String = ""
    @State private var draftStyle: TextOverlayStyle = TextOverlayStyle()
    @State private var hasUnsavedChanges: Bool = false

    @State private var selectedFontFamily: String = "Helvetica Neue"
    @State private var selectedFontSize: Int = 48
    @State private var isBold: Bool = false
    @State private var isItalic: Bool = false
    @State private var isUnderline: Bool = false
    @State private var isStrikethrough: Bool = false
    @State private var selectionColor: Color = .white
    @State private var hasBackgroundBox: Bool = true
    @State private var bgBaseColor: Color = .black
    @State private var bgOpacityPercent: Double = 67
    @State private var isLoadingLayer: Bool = false
    @State private var textEditUndoHistory: [(content: String, style: TextOverlayStyle)] = []

    private let availableFontFamilies: [String] = {
        let families = NSFontManager.shared.availableFontFamilies.sorted()
        return families.isEmpty ? ["Helvetica Neue", "Avenir Next", "Georgia", "Futura", "Menlo"] : families
    }()

    public init(appState: AppState) {
        self.appState = appState
    }

    private var selectedTextLayerFromAppState: VideoLayer? {
        guard let selected = appState.selectedLayer,
              case .text = selected.sourceType else {
            return nil
        }
        return selected
    }

    /// Sticky text layer: remains displayed even if the user selects a non-text layer,
    /// as long as the text layer still exists in the scene/global overlays.
    private var displayedTextLayer: VideoLayer? {
        guard let snap = snapshotLayer,
              let live = appState.layer(withID: snap.id, scope: snapshotScope),
              case .text = live.sourceType else {
            return nil
        }
        return live
    }

    private var previewBgColor: Color {
        guard hasBackgroundBox else { return .clear }
        return bgBaseColor.opacity(bgOpacityPercent / 100.0)
    }

    public var body: some View {
        Group {
            if let layer = displayedTextLayer {
                editorBody(for: layer)
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "textformat")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text("No text layer selected. Select a text layer to edit its text.")
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 500, minHeight: 420)
        .onAppear {
            loadCurrentSelection(promptIfDirty: false)
            updatePanelTitle()
            installPanelHandlers()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notification in
            guard let win = notification.object as? NSWindow,
                  win.identifier?.rawValue == CamSlammWindowID.textSettings else { return }
            installPanelHandlers()
            if !hasUnsavedChanges {
                loadCurrentSelection(promptIfDirty: false, forceReloadSameLayer: true)
            }
            updatePanelTitle()
        }
        .onChange(of: appState.selectedLayerID) { _, _ in
            loadCurrentSelection(promptIfDirty: true)
            updatePanelTitle()
        }
        .onChange(of: appState.selectedLayerScope) { _, _ in
            loadCurrentSelection(promptIfDirty: true)
            updatePanelTitle()
        }
        .onChange(of: displayedTextLayer?.name) { _, _ in
            updatePanelTitle()
        }
        .onChange(of: appState.undoRevision) { _, _ in
            reloadAfterGlobalUndo()
        }
    }

    private func installPanelHandlers() {
        FloatingPanelManager.shared.setShouldCloseHandler(for: CamSlammWindowID.textSettings) {
            resolveUnsavedChangesIfNeeded()
            return true
        }
        FloatingPanelManager.shared.setKeyDownHandler(for: CamSlammWindowID.textSettings) { event in
            let cleanMods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if event.keyCode == 53 && cleanMods.isEmpty { // Esc -> Discard & close
                discardAndClose()
                return true
            }
            if (event.keyCode == 36 || event.keyCode == 76) && cleanMods == .shift { // Shift-Return -> Apply & close
                applyAndClose()
                return true
            }
            if event.keyCode == 6 && cleanMods == .command { // ⌘Z -> Synchronized Undo
                performSynchronizedUndo()
                return true
            }
            return false
        }
    }

    private func editorBody(for layer: VideoLayer) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            // Row 1: WYSIWYG Font Family + Up/Down wrap-around steppers + right-aligned Emoji & Symbols
            HStack(alignment: .bottom, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Font Family")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 4) {
                        WYSIWYGFontPopUpButton(
                            families: availableFontFamilies,
                            selection: selectedFontFamily,
                            onSelect: { newFamily in
                                applyFontFamilySelection(newFamily)
                            }
                        )
                        .frame(minWidth: 180, maxWidth: 260, minHeight: 24, maxHeight: 24)

                        Button {
                            stepFontFamily(delta: -1)
                        } label: {
                            Image(systemName: "chevron.up")
                                .font(.caption2.weight(.semibold))
                                .frame(width: 22, height: 22)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("Previous font (wraps around)")

                        Button {
                            stepFontFamily(delta: 1)
                        } label: {
                            Image(systemName: "chevron.down")
                                .font(.caption2.weight(.semibold))
                                .frame(width: 22, height: 22)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("Next font (wraps around)")
                    }
                }

                Spacer(minLength: 8)

                Button {
                    controller.openEmojiPicker()
                } label: {
                    Label("Emoji & Symbols", systemImage: "face.smiling")
                }
                .help("Open macOS Emoji & Symbols (⌘⌃Space)")
            }

            // Row 2: Selection Formatting Bar (Size, B/I/U/S, Color, Alignment)
            HStack(spacing: 8) {
                Text("Size")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                PixelStepperTextField(
                    value: selectedFontSize,
                    range: 10...240,
                    onChange: { newSize in
                        selectedFontSize = newSize
                        draftStyle.fontSize = CGFloat(newSize)
                        controller.applyFontSize(CGFloat(newSize))
                        markDirtyAndEmitLive()
                    }
                )
                .frame(width: 48, height: 22)

                Text("pt")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Divider().frame(height: 18)

                HStack(spacing: 3) {
                    styleToggleButton("B", active: isBold, weight: .bold) {
                        controller.toggleTrait(.boldFontMask)
                        syncSelectionState(controller.currentSelectionAttributes())
                    }
                    styleToggleButton("I", active: isItalic, italic: true) {
                        controller.toggleTrait(.italicFontMask)
                        syncSelectionState(controller.currentSelectionAttributes())
                    }
                    styleToggleButton("U", active: isUnderline, underline: true) {
                        controller.toggleUnderline()
                        syncSelectionState(controller.currentSelectionAttributes())
                    }
                    styleToggleButton("S", active: isStrikethrough, strikethrough: true) {
                        controller.toggleStrikethrough()
                        syncSelectionState(controller.currentSelectionAttributes())
                    }
                }

                Divider().frame(height: 18)

                ColorPicker("", selection: Binding(
                    get: { selectionColor },
                    set: { newColor in
                        selectionColor = newColor
                        let resolved = newColor.resolve(in: environment)
                        let ns = NSColor(srgbRed: CGFloat(resolved.red), green: CGFloat(resolved.green), blue: CGFloat(resolved.blue), alpha: 1.0)
                        draftStyle.textColorHex = TextLayerRenderer.hexString(from: ns)
                        controller.applyTextColor(ns)
                        markDirtyAndEmitLive()
                    }
                ), supportsOpacity: false)
                .labelsHidden()
                .help("Text color for highlighted selection")

                Divider().frame(height: 18)

                Picker("", selection: Binding(
                    get: { draftStyle.alignment },
                    set: { newAlign in
                        draftStyle.alignment = newAlign
                        controller.applyBlockParagraph(alignment: newAlign, lineHeightMultiple: draftStyle.lineHeightMultiple)
                        markDirtyAndEmitLive()
                    }
                )) {
                    Image(systemName: "text.alignleft").tag(TextAlignmentOption.leading)
                    Image(systemName: "text.aligncenter").tag(TextAlignmentOption.center)
                    Image(systemName: "text.alignright").tag(TextAlignmentOption.trailing)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 108)

                Spacer(minLength: 8)

                Text("Background Preview:")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("Checkerboard", isOn: $editorUseCheckerboard)
                    .toggleStyle(.checkbox)
                    .font(.caption)
                    .help("Show a Photoshop-style white and grey checkerboard behind the text content box")

                ColorPicker(
                    "Color",
                    selection: Binding(
                        get: {
                            Color(nsColor: TextEditorBackdropPreferences.resolvedBackdropNSColor(from: editorBackdropColorHex))
                        },
                        set: { newColor in
                            let resolved = newColor.resolve(in: environment)
                            let ns = NSColor(
                                srgbRed: CGFloat(resolved.red),
                                green: CGFloat(resolved.green),
                                blue: CGFloat(resolved.blue),
                                alpha: 1.0
                            )
                            editorBackdropColorHex = TextEditorBackdropPreferences.sanitizedHex(from: ns)
                            if editorUseCheckerboard {
                                editorUseCheckerboard = false
                            }
                        }
                    ),
                    supportsOpacity: false
                )
                .font(.caption)
                .help("Pick a preview background color for the text content box (editor preview only)")
            }
            .padding(6)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.08)))

            // Resizable Rich Text Editor Area
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Text Content — \(layer.name)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if hasUnsavedChanges {
                        Text("Unapplied edits")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                }
                ZStack {
                    if editorUseCheckerboard {
                        CheckerboardBackdropView(tileSize: 10)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    } else {
                        RoundedRectangle(cornerRadius: 8)
                            .fill(Color(nsColor: TextEditorBackdropPreferences.resolvedBackdropNSColor(from: editorBackdropColorHex)))
                    }
                    let tightBgNSColor: NSColor? = {
                        guard hasBackgroundBox else { return nil }
                        let resolved = bgBaseColor.resolve(in: environment)
                        return NSColor(
                            srgbRed: CGFloat(resolved.red),
                            green: CGFloat(resolved.green),
                            blue: CGFloat(resolved.blue),
                            alpha: CGFloat(max(0, min(1, bgOpacityPercent / 100.0)))
                        )
                    }()
                    RichTextEditorView(
                        initialAttributedString: TextLayerRenderer.makeAttributedString(
                            content: draftContent,
                            style: draftStyle,
                            includeShadow: false
                        ),
                        textBackgroundColor: tightBgNSColor,
                        backgroundCornerRadius: draftStyle.isLowerThird ? 6 : 10,
                        controller: controller,
                        onContentChanged: { plain, rtf in
                            guard !isLoadingLayer else { return }
                            draftContent = plain
                            draftStyle.richTextRTFData = rtf
                            markDirtyAndEmitLive()
                        },
                        onSelectionChanged: { attrs in
                            syncSelectionState(attrs)
                        }
                    )
                    .id(layer.id)
                    .padding(6)
                }
                .frame(minHeight: 110, maxHeight: .infinity)
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(Color.secondary.opacity(0.3), lineWidth: 1)
                )
            }

            // Block Styling (Line Height, Background Box, Drop Shadow)
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 6) {
                            Text("Line Height")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Slider(
                                value: Binding(
                                    get: { Double(draftStyle.lineHeightMultiple) },
                                    set: { val in
                                        draftStyle.lineHeightMultiple = CGFloat(val)
                                        controller.applyBlockParagraph(alignment: draftStyle.alignment, lineHeightMultiple: draftStyle.lineHeightMultiple)
                                        markDirtyAndEmitLive()
                                    }
                                ),
                                in: 0.8...2.2
                            )
                            Text(String(format: "%.2f", draftStyle.lineHeightMultiple))
                                .font(.caption.monospacedDigit())
                                .frame(width: 34, alignment: .trailing)
                        }

                        Toggle("Drop Shadow", isOn: Binding(
                            get: { draftStyle.hasDropShadow },
                            set: { val in
                                draftStyle.hasDropShadow = val
                                markDirtyAndEmitLive()
                            }
                        ))
                        .toggleStyle(.checkbox)
                        .font(.caption)
                    }
                    .frame(maxWidth: .infinity)

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Toggle("Background Box", isOn: Binding(
                                get: { hasBackgroundBox },
                                set: { val in
                                    hasBackgroundBox = val
                                    updateBackgroundHex()
                                }
                            ))
                            .toggleStyle(.checkbox)
                            .font(.caption)

                            Spacer()

                            ColorPicker("", selection: Binding(
                                get: { bgBaseColor },
                                set: { newCol in
                                    bgBaseColor = newCol
                                    updateBackgroundHex()
                                }
                            ), supportsOpacity: false)
                            .labelsHidden()
                            .disabled(!hasBackgroundBox)
                        }

                        HStack(spacing: 6) {
                            Text("Opacity")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Slider(
                                value: Binding(
                                    get: { bgOpacityPercent },
                                    set: { val in
                                        bgOpacityPercent = val.rounded()
                                        updateBackgroundHex()
                                    }
                                ),
                                in: 0...100
                            )
                            .disabled(!hasBackgroundBox)
                            Text("\(Int(bgOpacityPercent))%")
                                .font(.caption.monospacedDigit())
                                .frame(width: 34, alignment: .trailing)
                        }
                    }
                    .frame(maxWidth: .infinity)
                }

                if draftStyle.hasDropShadow {
                    Divider()
                    HStack(spacing: 10) {
                        shadowStepperField(
                            label: "Angle",
                            suffix: "°",
                            value: Int(draftStyle.shadowAngleDegrees.rounded()),
                            range: 0...360
                        ) { newVal in
                            draftStyle.shadowAngleDegrees = CGFloat(newVal)
                            markDirtyAndEmitLive()
                        }

                        shadowStepperField(
                            label: "Size",
                            suffix: "px",
                            value: Int(draftStyle.shadowBlurRadius.rounded()),
                            range: 0...50
                        ) { newVal in
                            draftStyle.shadowBlurRadius = CGFloat(newVal)
                            markDirtyAndEmitLive()
                        }

                        shadowStepperField(
                            label: "Offset",
                            suffix: "px",
                            value: Int(draftStyle.shadowOffsetDistance.rounded()),
                            range: 0...50
                        ) { newVal in
                            draftStyle.shadowOffsetDistance = CGFloat(newVal)
                            markDirtyAndEmitLive()
                        }

                        shadowStepperField(
                            label: "Intensity",
                            suffix: "%",
                            value: Int(draftStyle.shadowIntensity.rounded()),
                            range: 0...200
                        ) { newVal in
                            draftStyle.shadowIntensity = CGFloat(newVal)
                            markDirtyAndEmitLive()
                        }
                    }
                }
            }
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.08)))

            Divider()

            // Footer: Revert (keeps panel open), Discard (reverts & closes), Apply ⇧⏎ (commits & closes)
            HStack(spacing: 8) {
                Button("Revert ⌘R") {
                    revertChanges()
                }
                .keyboardShortcut("r", modifiers: [.command])
                .disabled(!hasUnsavedChanges)
                .help("Revert to settings when Text Settings was opened (keeps panel open)")

                Spacer()

                Button("Discard - esc") {
                    discardAndClose()
                }
                .help("Revert all changes and close Text Settings (Esc)")

                Button("Apply ⇧⏎") {
                    applyAndClose()
                }
                .buttonStyle(.borderedProminent)
                .help("Apply changes and close Text Settings (Shift-Return)")
            }
        }
        .padding(14)
    }

    private func updatePanelTitle() {
        if let layer = displayedTextLayer {
            FloatingPanelManager.shared.setPanelTitle("Text Settings for Layer \(layer.name)", for: CamSlammWindowID.textSettings)
        } else {
            FloatingPanelManager.shared.setPanelTitle("Text Settings", for: CamSlammWindowID.textSettings)
        }
    }

    private func shadowStepperField(
        label: String,
        suffix: String,
        value: Int,
        range: ClosedRange<Int>,
        onChange: @escaping (Int) -> Void
    ) -> some View {
        HStack(spacing: 3) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            PixelStepperTextField(value: value, range: range, onChange: onChange)
                .frame(width: 44, height: 22)
            Text(suffix)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private func applyFontFamilySelection(_ newFamily: String) {
        selectedFontFamily = newFamily
        draftStyle.fontName = newFamily
        controller.applyFontFamily(newFamily)
        markDirtyAndEmitLive()
    }

    private func stepFontFamily(delta: Int) {
        let next = RichTextEditorController.steppedFontFamily(
            current: selectedFontFamily,
            in: availableFontFamilies,
            delta: delta
        )
        applyFontFamilySelection(next)
    }

    private func styleToggleButton(
        _ title: String,
        active: Bool,
        weight: Font.Weight = .regular,
        italic: Bool = false,
        underline: Bool = false,
        strikethrough: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: weight))
                .italic(italic)
                .underline(underline)
                .strikethrough(strikethrough)
                .frame(width: 24, height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(active ? Color.accentColor : Color.secondary.opacity(0.12))
                )
                .foregroundStyle(active ? Color.white : Color.primary)
        }
        .buttonStyle(.plain)
    }

    private func applyStateToEditor(content: String, style: TextOverlayStyle) {
        isLoadingLayer = true
        defer { isLoadingLayer = false }

        draftContent = content
        draftStyle = style

        let baseFont = RichTextEditorController.resolveFont(family: style.fontName, size: style.fontSize, preservingTraitsFrom: nil)
        if let fam = baseFont.familyName, availableFontFamilies.contains(fam) {
            selectedFontFamily = fam
        } else if let first = availableFontFamilies.first {
            selectedFontFamily = first
        }
        selectedFontSize = Int(style.fontSize.rounded())
        let txtNS = TextLayerRenderer.parseHexColor(style.textColorHex) ?? .white
        selectionColor = Color(nsColor: txtNS)

        if let bgHex = style.backgroundColorHex, let bgNS = TextLayerRenderer.parseHexColor(bgHex) {
            let srgb = bgNS.usingColorSpace(.sRGB) ?? bgNS
            hasBackgroundBox = true
            bgBaseColor = Color(nsColor: NSColor(srgbRed: srgb.redComponent, green: srgb.greenComponent, blue: srgb.blueComponent, alpha: 1.0))
            bgOpacityPercent = Double(srgb.alphaComponent * 100.0).rounded()
        } else {
            hasBackgroundBox = false
            bgBaseColor = .black
            bgOpacityPercent = 67
        }

        let attr = TextLayerRenderer.makeAttributedString(content: content, style: style, includeShadow: false)
        controller.replaceContents(with: attr)
        syncSelectionState(controller.currentSelectionAttributes())
    }

    private func loadCurrentSelection(promptIfDirty: Bool, forceReloadSameLayer: Bool = false) {
        let nextTextLayer = selectedTextLayerFromAppState
        let nextScope = appState.selectedLayerScope

        // Sticky behavior: if user selects a non-text layer (or clears selection),
        // keep the current text layer active as long as it still exists.
        guard let target = nextTextLayer, case .text(let content, let style) = target.sourceType else {
            if let currentSnap = snapshotLayer,
               appState.layer(withID: currentSnap.id, scope: snapshotScope) != nil {
                return
            }
            snapshotLayer = nil
            textEditUndoHistory = []
            hasUnsavedChanges = false
            return
        }

        // If still on the exact same text layer and not forcing a clean reload, keep current draft.
        if !forceReloadSameLayer,
           let currentSnap = snapshotLayer,
           currentSnap.id == target.id,
           snapshotScope == nextScope {
            return
        }

        // Switching to a DIFFERENT text layer while current text layer has unapplied edits.
        if promptIfDirty,
           let currentSnap = snapshotLayer,
           (currentSnap.id != target.id || snapshotScope != nextScope) {
            resolveUnsavedChangesIfNeeded()
        }

        snapshotLayer = target
        snapshotScope = nextScope
        hasUnsavedChanges = false
        textEditUndoHistory = [(content, style)]
        applyStateToEditor(content: content, style: style)
    }

    private func performSynchronizedUndo() {
        guard let snap = snapshotLayer else {
            appState.undo()
            return
        }
        if textEditUndoHistory.count > 1 {
            textEditUndoHistory.removeLast()
            if let prev = textEditUndoHistory.last {
                applyStateToEditor(content: prev.content, style: prev.style)
                var updated = snap
                updated.sourceType = .text(content: prev.content, style: prev.style)
                appState.updateLayer(updated, scope: snapshotScope, persist: false)
                hasUnsavedChanges = textEditUndoHistory.count > 1
            }
        } else {
            appState.undo()
        }
    }

    private func reloadAfterGlobalUndo() {
        guard let snap = snapshotLayer else {
            loadCurrentSelection(promptIfDirty: false)
            updatePanelTitle()
            return
        }
        guard let live = appState.layer(withID: snap.id, scope: snapshotScope),
              case .text(let content, let style) = live.sourceType else {
            snapshotLayer = nil
            textEditUndoHistory = []
            hasUnsavedChanges = false
            updatePanelTitle()
            return
        }
        snapshotLayer = live
        hasUnsavedChanges = false
        textEditUndoHistory = [(content, style)]
        applyStateToEditor(content: content, style: style)
        updatePanelTitle()
    }

    private func resolveUnsavedChangesIfNeeded() {
        guard hasUnsavedChanges, let snap = snapshotLayer else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "There are unapplied text edits for layer \(snap.name). Do you want to Discard or Apply the text edits?"
        alert.addButton(withTitle: "Apply")
        alert.addButton(withTitle: "Discard")
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            applyChanges()
        } else {
            revertChanges()
        }
    }

    private func applyChanges() {
        guard let snap = snapshotLayer else { return }
        if hasUnsavedChanges {
            // Restore pre-edit snapshot briefly so Undo captures the pre-edit state cleanly.
            appState.updateLayer(snap, scope: snapshotScope, persist: false)
            appState.recordUndoSnapshot()
            var committed = snap
            committed.sourceType = .text(content: draftContent, style: draftStyle)
            appState.updateLayer(committed, scope: snapshotScope, persist: true)
            snapshotLayer = committed
            textEditUndoHistory = [(draftContent, draftStyle)]
            hasUnsavedChanges = false
        }
    }

    private func applyAndClose() {
        applyChanges()
        FloatingPanelManager.shared.closePanel(id: CamSlammWindowID.textSettings)
    }

    private func discardAndClose() {
        revertChanges()
        FloatingPanelManager.shared.closePanel(id: CamSlammWindowID.textSettings)
    }

    private func revertChanges() {
        guard let snap = snapshotLayer, case .text(let initialContent, let initialStyle) = snap.sourceType else {
            hasUnsavedChanges = false
            return
        }
        applyStateToEditor(content: initialContent, style: initialStyle)
        textEditUndoHistory = [(initialContent, initialStyle)]
        appState.updateLayer(snap, scope: snapshotScope, persist: true)
        hasUnsavedChanges = false
    }

    private func syncSelectionState(_ attrs: [NSAttributedString.Key: Any]) {
        if let font = attrs[.font] as? NSFont {
            if let fam = font.familyName, availableFontFamilies.contains(fam) {
                selectedFontFamily = fam
            }
            selectedFontSize = Int(font.pointSize.rounded())
            let traits = NSFontManager.shared.traits(of: font)
            isBold = traits.contains(.boldFontMask)
        }
        isItalic = RichTextEditorController.hasItalic(in: attrs)
        isUnderline = ((attrs[.underlineStyle] as? Int) ?? 0) != 0
        isStrikethrough = ((attrs[.strikethroughStyle] as? Int) ?? 0) != 0
        if let color = attrs[.foregroundColor] as? NSColor {
            selectionColor = Color(nsColor: color)
        }
    }

    private func updateBackgroundHex() {
        if hasBackgroundBox {
            let resolved = bgBaseColor.resolve(in: environment)
            draftStyle.backgroundColorHex = TextLayerRenderer.hexString(
                red: CGFloat(resolved.red),
                green: CGFloat(resolved.green),
                blue: CGFloat(resolved.blue),
                alpha: CGFloat(bgOpacityPercent / 100.0)
            )
        } else {
            draftStyle.backgroundColorHex = nil
        }
        markDirtyAndEmitLive()
    }

    private func markDirtyAndEmitLive() {
        guard !isLoadingLayer, let snap = snapshotLayer else { return }
        hasUnsavedChanges = true
        if let last = textEditUndoHistory.last {
            if last.content != draftContent || last.style != draftStyle {
                textEditUndoHistory.append((draftContent, draftStyle))
                if textEditUndoHistory.count > 50 {
                    textEditUndoHistory.removeFirst()
                }
            }
        } else {
            textEditUndoHistory = [(draftContent, draftStyle)]
        }
        var updated = snap
        updated.sourceType = .text(content: draftContent, style: draftStyle)
        appState.updateLayer(updated, scope: snapshotScope, persist: false)
    }
}

public struct LayerCropSettingsWindowView: View {
    @Bindable var appState: AppState

    @State private var snapshotLayer: VideoLayer? = nil
    @State private var snapshotScope: OverlayScope = .scene
    @State private var draftCrop: LayerCropInsets = .zero
    @State private var hasUnsavedChanges: Bool = false
    @State private var isLoadingLayer: Bool = false

    public init(appState: AppState) {
        self.appState = appState
    }

    private var canvasSize: CGSize {
        appState.effectiveOutputResolution.pixelSize
    }

    private var displayedLayer: VideoLayer? {
        guard let snap = snapshotLayer,
              let live = appState.layer(withID: snap.id, scope: snapshotScope) else {
            return nil
        }
        return live
    }

    public var body: some View {
        Group {
            if let layer = displayedLayer {
                editorBody(for: layer)
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "crop")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text("No layer selected. Select a layer to edit its crop.")
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 460, minHeight: 400)
        .onAppear {
            loadCurrentSelection(promptIfDirty: false)
            updatePanelTitle()
            installPanelHandlers()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notification in
            guard let win = notification.object as? NSWindow,
                  win.identifier?.rawValue == CamSlammWindowID.cropSettings else { return }
            installPanelHandlers()
            if !hasUnsavedChanges {
                loadCurrentSelection(promptIfDirty: false, forceReloadSameLayer: true)
            }
            updatePanelTitle()
        }
        .onChange(of: appState.selectedLayerID) { _, _ in
            loadCurrentSelection(promptIfDirty: true)
            updatePanelTitle()
        }
        .onChange(of: appState.selectedLayerScope) { _, _ in
            loadCurrentSelection(promptIfDirty: true)
            updatePanelTitle()
        }
        .onChange(of: displayedLayer?.name) { _, _ in
            updatePanelTitle()
        }
        .onChange(of: appState.undoRevision) { _, _ in
            reloadAfterGlobalUndo()
        }
    }

    private func installPanelHandlers() {
        FloatingPanelManager.shared.setShouldCloseHandler(for: CamSlammWindowID.cropSettings) {
            resolveUnsavedChangesIfNeeded()
            return true
        }
        FloatingPanelManager.shared.setKeyDownHandler(for: CamSlammWindowID.cropSettings) { event in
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

    private func editorBody(for layer: VideoLayer) -> some View {
        let layerPx = LayerGeometryMath.layerPixelSize(for: layer.frame, canvasSize: canvasSize)
        let box = LayerGeometryMath.cropPixels(for: draftCrop, frame: layer.frame, canvasSize: canvasSize)
        let aspect = CGFloat(layerPx.width) / CGFloat(max(1, layerPx.height))

        return VStack(alignment: .leading, spacing: 14) {
            GeometryReader { geo in
                let maxW = max(40, geo.size.width)
                let maxH = max(40, geo.size.height)
                let previewW = min(maxW, maxH * aspect)
                let previewH = previewW / max(0.05, aspect)
                let c = draftCrop.clamped()
                let cropX = previewW * c.left
                let cropY = previewH * c.top
                let cropW = max(6, previewW * (1.0 - c.left - c.right))
                let cropH = max(6, previewH * (1.0 - c.top - c.bottom))

                ZStack {
                    Color.black.opacity(0.28)
                        .clipShape(RoundedRectangle(cornerRadius: 8))

                    ZStack(alignment: .topLeading) {
                        Rectangle()
                            .fill(Color.secondary.opacity(0.28))
                            .overlay(
                                Rectangle()
                                    .strokeBorder(Color.white.opacity(0.35), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                            )

                        Rectangle()
                            .fill(Color.accentColor.opacity(0.35))
                            .overlay(
                                Rectangle()
                                    .strokeBorder(Color.yellow, lineWidth: 2)
                            )
                            .frame(width: cropW, height: cropH)
                            .offset(x: cropX, y: cropY)
                    }
                    .frame(width: previewW, height: previewH)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(height: 165)

            HStack {
                Text("Layer: \(layerPx.width) × \(layerPx.height) px")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                if hasUnsavedChanges {
                    Text("Unapplied edits")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
                Text("Visible: \(box.width) × \(box.height) px")
                    .font(.caption.monospacedDigit().weight(.medium))
            }

            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 8) {
                GridRow {
                    labeledField("Top", value: box.top, range: 0...layerPx.height) { val in
                        updateDraftCrop(LayerGeometryMath.updatingCrop(crop: draftCrop, frame: layer.frame, canvasSize: canvasSize, top: val))
                    }
                    labeledField("Left", value: box.left, range: 0...layerPx.width) { val in
                        updateDraftCrop(LayerGeometryMath.updatingCrop(crop: draftCrop, frame: layer.frame, canvasSize: canvasSize, left: val))
                    }
                }
                GridRow {
                    labeledField("Bottom", value: box.bottom, range: 0...layerPx.height) { val in
                        updateDraftCrop(LayerGeometryMath.updatingCrop(crop: draftCrop, frame: layer.frame, canvasSize: canvasSize, bottom: val))
                    }
                    labeledField("Right", value: box.right, range: 0...layerPx.width) { val in
                        updateDraftCrop(LayerGeometryMath.updatingCrop(crop: draftCrop, frame: layer.frame, canvasSize: canvasSize, right: val))
                    }
                }
                GridRow {
                    labeledField("Width", value: box.width, range: 1...layerPx.width) { val in
                        updateDraftCrop(LayerGeometryMath.updatingCrop(crop: draftCrop, frame: layer.frame, canvasSize: canvasSize, width: val))
                    }
                    labeledField("Height", value: box.height, range: 1...layerPx.height) { val in
                        updateDraftCrop(LayerGeometryMath.updatingCrop(crop: draftCrop, frame: layer.frame, canvasSize: canvasSize, height: val))
                    }
                }
            }

            Divider()

            HStack(spacing: 8) {
                Button("Revert ⌘R") {
                    revertChanges()
                }
                .keyboardShortcut("r", modifiers: [.command])
                .disabled(!hasUnsavedChanges)

                Button("Clear Crop") {
                    updateDraftCrop(.zero)
                }
                .disabled(draftCrop.isZero)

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

    private func updatePanelTitle() {
        if let layer = displayedLayer {
            FloatingPanelManager.shared.setPanelTitle("Crop for Layer \(layer.name)", for: CamSlammWindowID.cropSettings)
        } else {
            FloatingPanelManager.shared.setPanelTitle("Crop", for: CamSlammWindowID.cropSettings)
        }
    }

    private func loadCurrentSelection(promptIfDirty: Bool, forceReloadSameLayer: Bool = false) {
        guard let target = appState.selectedLayer else {
            if let currentSnap = snapshotLayer,
               appState.layer(withID: currentSnap.id, scope: snapshotScope) != nil {
                return
            }
            snapshotLayer = nil
            hasUnsavedChanges = false
            return
        }
        let nextScope = appState.selectedLayerScope
        if !forceReloadSameLayer,
           let currentSnap = snapshotLayer,
           currentSnap.id == target.id,
           snapshotScope == nextScope {
            return
        }
        if promptIfDirty,
           let currentSnap = snapshotLayer,
           (currentSnap.id != target.id || snapshotScope != nextScope) {
            resolveUnsavedChangesIfNeeded()
        }
        isLoadingLayer = true
        snapshotLayer = target
        snapshotScope = nextScope
        draftCrop = target.cropInsets.clamped()
        hasUnsavedChanges = false
        isLoadingLayer = false
    }

    private func reloadAfterGlobalUndo() {
        guard let snap = snapshotLayer else {
            loadCurrentSelection(promptIfDirty: false)
            updatePanelTitle()
            return
        }
        guard let live = appState.layer(withID: snap.id, scope: snapshotScope) else {
            snapshotLayer = nil
            hasUnsavedChanges = false
            updatePanelTitle()
            return
        }
        isLoadingLayer = true
        snapshotLayer = live
        draftCrop = live.cropInsets.clamped()
        hasUnsavedChanges = false
        isLoadingLayer = false
        updatePanelTitle()
    }

    private func resolveUnsavedChangesIfNeeded() {
        guard hasUnsavedChanges, let snap = snapshotLayer else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "There are unapplied crop edits for layer \(snap.name). Do you want to Discard or Apply the edits?"
        alert.addButton(withTitle: "Apply")
        alert.addButton(withTitle: "Discard")
        if alert.runModal() == .alertFirstButtonReturn {
            applyChanges()
        } else {
            revertChanges()
        }
    }

    private func updateDraftCrop(_ updated: LayerCropInsets) {
        guard !isLoadingLayer, let snap = snapshotLayer else { return }
        let clamped = updated.clamped()
        draftCrop = clamped
        hasUnsavedChanges = true
        var liveCopy = appState.layer(withID: snap.id, scope: snapshotScope) ?? snap
        liveCopy.cropInsets = clamped
        appState.updateLayer(liveCopy, scope: snapshotScope, persist: false)
    }

    private func applyChanges() {
        guard let snap = snapshotLayer else { return }
        if hasUnsavedChanges {
            appState.updateLayer(snap, scope: snapshotScope, persist: false)
            appState.recordUndoSnapshot()
            var committed = snap
            committed.cropInsets = draftCrop.clamped()
            appState.updateLayer(committed, scope: snapshotScope, persist: true)
            snapshotLayer = committed
            hasUnsavedChanges = false
        }
    }

    private func applyAndClose() {
        NSApp.keyWindow?.makeFirstResponder(nil)
        applyChanges()
        FloatingPanelManager.shared.closePanel(id: CamSlammWindowID.cropSettings)
    }

    private func discardAndClose() {
        NSApp.keyWindow?.endEditing(for: nil)
        revertChanges()
        FloatingPanelManager.shared.closePanel(id: CamSlammWindowID.cropSettings)
    }

    private func revertChanges() {
        guard let snap = snapshotLayer else {
            hasUnsavedChanges = false
            return
        }
        isLoadingLayer = true
        draftCrop = snap.cropInsets.clamped()
        isLoadingLayer = false
        appState.updateLayer(snap, scope: snapshotScope, persist: true)
        hasUnsavedChanges = false
    }

    private func labeledField(
        _ title: String,
        value: Int,
        range: ClosedRange<Int>,
        onChange: @escaping (Int) -> Void
    ) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.caption)
                .frame(width: 48, alignment: .trailing)
            PixelStepperTextField(value: value, range: range, onChange: onChange)
                .frame(width: 90, height: 22)
            Text("px")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }
}

public struct LayerSizeSettingsWindowView: View {
    @Bindable var appState: AppState

    @State private var snapshotLayer: VideoLayer? = nil
    @State private var snapshotScope: OverlayScope = .scene
    @State private var draftFrame: CGRect = .zero
    @State private var lockAspectRatio: Bool = true
    @State private var lockedRatio: CGFloat = 16.0 / 9.0
    @State private var hasUnsavedChanges: Bool = false
    @State private var isLoadingLayer: Bool = false
    @State private var isShiftPressed: Bool = false
    @State private var shiftMonitorToken: Any? = nil

    public init(appState: AppState) {
        self.appState = appState
    }

    private var canvasSize: CGSize {
        appState.effectiveOutputResolution.pixelSize
    }

    private var displayedLayer: VideoLayer? {
        guard let snap = snapshotLayer,
              let live = appState.layer(withID: snap.id, scope: snapshotScope) else {
            return nil
        }
        return live
    }

    public var body: some View {
        Group {
            if let layer = displayedLayer {
                editorBody(for: layer)
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "aspectratio")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text("No layer selected. Select a layer to edit its size and position.")
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 470, minHeight: 580)
        .onAppear {
            loadCurrentSelection(promptIfDirty: false)
            updatePanelTitle()
            appState.isInSizeMode = true
            appState.finishSizeModeHandler = { applyAndClose() }
            installPanelHandlers()
            startShiftMonitor()
        }
        .onDisappear {
            appState.isInSizeMode = false
            appState.finishSizeModeHandler = nil
            stopShiftMonitor()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notification in
            guard let win = notification.object as? NSWindow,
                  win.identifier?.rawValue == CamSlammWindowID.sizeSettings else { return }
            appState.isInSizeMode = true
            appState.finishSizeModeHandler = { applyAndClose() }
            installPanelHandlers()
            startShiftMonitor()
            isShiftPressed = NSEvent.modifierFlags.contains(.shift)
            if !hasUnsavedChanges {
                loadCurrentSelection(promptIfDirty: false, forceReloadSameLayer: true)
            }
            updatePanelTitle()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { notification in
            guard let win = notification.object as? NSWindow,
                  win.identifier?.rawValue == CamSlammWindowID.sizeSettings else { return }
            isShiftPressed = false
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { notification in
            guard let win = notification.object as? NSWindow,
                  win.identifier?.rawValue == CamSlammWindowID.sizeSettings else { return }
            appState.isInSizeMode = false
            appState.finishSizeModeHandler = nil
            stopShiftMonitor()
        }
        .onChange(of: appState.selectedLayerID) { _, _ in
            loadCurrentSelection(promptIfDirty: true)
            updatePanelTitle()
        }
        .onChange(of: appState.selectedLayerScope) { _, _ in
            loadCurrentSelection(promptIfDirty: true)
            updatePanelTitle()
        }
        .onChange(of: displayedLayer?.name) { _, _ in
            updatePanelTitle()
        }
        .onChange(of: appState.undoRevision) { _, _ in
            reloadAfterGlobalUndo()
        }
    }

    private func installPanelHandlers() {
        FloatingPanelManager.shared.setShouldCloseHandler(for: CamSlammWindowID.sizeSettings) {
            resolveUnsavedChangesIfNeeded()
            return true
        }
        FloatingPanelManager.shared.setKeyDownHandler(for: CamSlammWindowID.sizeSettings) { event in
            let cleanMods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if event.keyCode == 53 && cleanMods.isEmpty { // Esc -> Discard & close
                discardAndClose()
                return true
            }
            if (event.keyCode == 36 || event.keyCode == 76) && cleanMods == .shift { // Shift-Return -> Apply & close
                applyAndClose()
                return true
            }
            if cleanMods == .command && event.charactersIgnoringModifiers?.lowercased() == "r" {
                revertChanges()
                return true
            }
            return false
        }
    }

    private func startShiftMonitor() {
        isShiftPressed = NSEvent.modifierFlags.contains(.shift)
        guard shiftMonitorToken == nil else { return }
        shiftMonitorToken = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { event in
            let shifted = event.modifierFlags.contains(.shift)
            MainActor.assumeIsolated {
                isShiftPressed = shifted
            }
            return event
        }
    }

    private func stopShiftMonitor() {
        if let token = shiftMonitorToken {
            NSEvent.removeMonitor(token)
            shiftMonitorToken = nil
        }
        isShiftPressed = false
    }

    private func editorBody(for layer: VideoLayer) -> some View {
        let cw = max(1, Int(canvasSize.width.rounded()))
        let ch = max(1, Int(canvasSize.height.rounded()))
        let maxExtentX = cw * LayerGeometryMath.maxCanvasExtentMultiplier
        let maxExtentY = ch * LayerGeometryMath.maxCanvasExtentMultiplier
        let box = LayerGeometryMath.sizePixels(for: draftFrame, canvasSize: canvasSize)
        let canvasAspect = CGFloat(cw) / CGFloat(ch)

        return VStack(alignment: .leading, spacing: 12) {
            GeometryReader { geo in
                let maxW = max(40, geo.size.width)
                let maxH = max(40, geo.size.height)
                let previewW = min(maxW, maxH * canvasAspect)
                let previewH = previewW / max(0.1, canvasAspect)

                let rectX = previewW * draftFrame.minX
                let rectY = previewH * draftFrame.minY
                let rectW = max(6, previewW * draftFrame.width)
                let rectH = max(6, previewH * draftFrame.height)

                ZStack {
                    Color.black.opacity(0.28)
                        .clipShape(RoundedRectangle(cornerRadius: 8))

                    ZStack(alignment: .topLeading) {
                        Rectangle()
                            .fill(Color.black.opacity(0.65))
                            .overlay(
                                Rectangle()
                                    .strokeBorder(Color.white.opacity(0.35), lineWidth: 1)
                            )

                        Rectangle()
                            .fill(Color.accentColor.opacity(0.4))
                            .overlay(
                                Rectangle()
                                    .strokeBorder(Color.accentColor, lineWidth: 2)
                            )
                            .frame(width: rectW, height: rectH)
                            .offset(x: rectX, y: rectY)
                    }
                    .frame(width: previewW, height: previewH)
                    .clipped()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(height: 155)

            HStack {
                Text("Canvas: \(cw) × \(ch) px")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                if hasUnsavedChanges {
                    Text("Unapplied edits")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
                Text("(\(box.left), \(box.top)) — \(box.width) × \(box.height) px")
                    .font(.caption.monospacedDigit().weight(.medium))
            }

            // Location (Top-Left): stacked X/Y on the left, 4-way nudge cluster + Put Center on the right
            VStack(alignment: .leading, spacing: 8) {
                Text("Location (Top-Left)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                HStack(alignment: .top, spacing: 14) {
                    VStack(alignment: .leading, spacing: 8) {
                        labeledField("X", value: box.left, range: -maxExtentX...maxExtentX) { val in
                            updateDraftFrame(LayerGeometryMath.translatingLocation(frame: draftFrame, canvasSize: canvasSize, x: val))
                        }
                        labeledField("Y", value: box.top, range: -maxExtentY...maxExtentY) { val in
                            updateDraftFrame(LayerGeometryMath.translatingLocation(frame: draftFrame, canvasSize: canvasSize, y: val))
                        }
                    }

                    Spacer(minLength: 8)

                    VStack(alignment: .trailing, spacing: 8) {
                        VStack(spacing: 2) {
                            nudgeButton(systemImage: "chevron.up", dx: 0, dy: -1, help: "Nudge up 1 px (Shift-click: 10 px)")
                            HStack(spacing: 2) {
                                nudgeButton(systemImage: "chevron.left", dx: -1, dy: 0, help: "Nudge left 1 px (Shift-click: 10 px)")
                                Text(isShiftPressed ? "10px" : "1px")
                                    .font(.system(size: 9, weight: .medium).monospacedDigit())
                                    .foregroundStyle(isShiftPressed ? Color.accentColor : Color.secondary)
                                    .frame(width: 28, height: 22)
                                nudgeButton(systemImage: "chevron.right", dx: 1, dy: 0, help: "Nudge right 1 px (Shift-click: 10 px)")
                            }
                            nudgeButton(systemImage: "chevron.down", dx: 0, dy: 1, help: "Nudge down 1 px (Shift-click: 10 px)")
                        }
                        .help("Nudge 1 px (Shift-click moves 10 px)")

                        Button("Put Center") {
                            updateDraftFrame(LayerGeometryMath.centeringFrame(frame: draftFrame))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("Center the layer in the middle of the recordable canvas")
                    }
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.08)))

            // Size section wrapped in matching light-colored rounded container with Lock Aspect Ratio inside
            VStack(alignment: .leading, spacing: 10) {
                Text("Size")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 8) {
                    GridRow {
                        labeledField("Top", value: box.top, range: -maxExtentY...maxExtentY) { val in
                            updateDraftFrame(LayerGeometryMath.updatingSize(
                                frame: draftFrame,
                                canvasSize: canvasSize,
                                top: val,
                                lockAspectRatio: lockAspectRatio,
                                aspectRatio: lockedRatio
                            ))
                        }
                        labeledField("Left", value: box.left, range: -maxExtentX...maxExtentX) { val in
                            updateDraftFrame(LayerGeometryMath.updatingSize(
                                frame: draftFrame,
                                canvasSize: canvasSize,
                                left: val,
                                lockAspectRatio: lockAspectRatio,
                                aspectRatio: lockedRatio
                            ))
                        }
                    }
                    GridRow {
                        labeledField("Bottom", value: box.bottom, range: -maxExtentY...maxExtentY) { val in
                            updateDraftFrame(LayerGeometryMath.updatingSize(
                                frame: draftFrame,
                                canvasSize: canvasSize,
                                bottom: val,
                                lockAspectRatio: lockAspectRatio,
                                aspectRatio: lockedRatio
                            ))
                        }
                        labeledField("Right", value: box.right, range: -maxExtentX...maxExtentX) { val in
                            updateDraftFrame(LayerGeometryMath.updatingSize(
                                frame: draftFrame,
                                canvasSize: canvasSize,
                                right: val,
                                lockAspectRatio: lockAspectRatio,
                                aspectRatio: lockedRatio
                            ))
                        }
                    }
                    GridRow {
                        labeledField("Width", value: box.width, range: 1...maxExtentX) { val in
                            updateDraftFrame(LayerGeometryMath.updatingSize(
                                frame: draftFrame,
                                canvasSize: canvasSize,
                                width: val,
                                lockAspectRatio: lockAspectRatio,
                                aspectRatio: lockedRatio
                            ))
                        }
                        labeledField("Height", value: box.height, range: 1...maxExtentY) { val in
                            updateDraftFrame(LayerGeometryMath.updatingSize(
                                frame: draftFrame,
                                canvasSize: canvasSize,
                                height: val,
                                lockAspectRatio: lockAspectRatio,
                                aspectRatio: lockedRatio
                            ))
                        }
                    }
                }

                Toggle("Lock Aspect Ratio", isOn: Binding(
                    get: { lockAspectRatio },
                    set: { enabled in
                        lockAspectRatio = enabled
                        if enabled {
                            let currentBox = LayerGeometryMath.sizePixels(for: draftFrame, canvasSize: canvasSize)
                            lockedRatio = max(0.05, CGFloat(currentBox.width) / CGFloat(max(1, currentBox.height)))
                        }
                    }
                ))
                .toggleStyle(.checkbox)
                .font(.callout)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.08)))

            Divider()

            HStack(spacing: 8) {
                Button("Revert ⌘R") {
                    revertChanges()
                }
                .keyboardShortcut("r", modifiers: [.command])
                .disabled(!hasUnsavedChanges)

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

    private func updatePanelTitle() {
        if let layer = displayedLayer {
            FloatingPanelManager.shared.setPanelTitle("Size & Position for Layer \(layer.name)", for: CamSlammWindowID.sizeSettings)
        } else {
            FloatingPanelManager.shared.setPanelTitle("Size & Position", for: CamSlammWindowID.sizeSettings)
        }
    }

    private func loadCurrentSelection(promptIfDirty: Bool, forceReloadSameLayer: Bool = false) {
        guard let target = appState.selectedLayer else {
            if let currentSnap = snapshotLayer,
               appState.layer(withID: currentSnap.id, scope: snapshotScope) != nil {
                return
            }
            snapshotLayer = nil
            hasUnsavedChanges = false
            return
        }
        let nextScope = appState.selectedLayerScope
        if !forceReloadSameLayer,
           let currentSnap = snapshotLayer,
           currentSnap.id == target.id,
           snapshotScope == nextScope {
            return
        }
        if promptIfDirty,
           let currentSnap = snapshotLayer,
           (currentSnap.id != target.id || snapshotScope != nextScope) {
            resolveUnsavedChangesIfNeeded()
        }
        isLoadingLayer = true
        snapshotLayer = target
        snapshotScope = nextScope
        draftFrame = target.frame
        let box = LayerGeometryMath.sizePixels(for: target.frame, canvasSize: canvasSize)
        lockedRatio = max(0.05, CGFloat(box.width) / CGFloat(max(1, box.height)))
        hasUnsavedChanges = false
        isLoadingLayer = false
    }

    private func reloadAfterGlobalUndo() {
        guard let snap = snapshotLayer else {
            loadCurrentSelection(promptIfDirty: false)
            updatePanelTitle()
            return
        }
        guard let live = appState.layer(withID: snap.id, scope: snapshotScope) else {
            snapshotLayer = nil
            hasUnsavedChanges = false
            updatePanelTitle()
            return
        }
        isLoadingLayer = true
        snapshotLayer = live
        draftFrame = live.frame
        let box = LayerGeometryMath.sizePixels(for: live.frame, canvasSize: canvasSize)
        lockedRatio = max(0.05, CGFloat(box.width) / CGFloat(max(1, box.height)))
        hasUnsavedChanges = false
        isLoadingLayer = false
        updatePanelTitle()
    }

    private func resolveUnsavedChangesIfNeeded() {
        guard hasUnsavedChanges, let snap = snapshotLayer else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "There are unapplied size edits for layer \(snap.name). Do you want to Discard or Apply the edits?"
        alert.addButton(withTitle: "Apply")
        alert.addButton(withTitle: "Discard")
        if alert.runModal() == .alertFirstButtonReturn {
            applyChanges()
        } else {
            revertChanges()
        }
    }

    private func updateDraftFrame(_ updated: CGRect) {
        guard !isLoadingLayer, let snap = snapshotLayer else { return }
        draftFrame = updated
        hasUnsavedChanges = true
        var liveCopy = appState.layer(withID: snap.id, scope: snapshotScope) ?? snap
        liveCopy.frame = updated
        appState.updateLayer(liveCopy, scope: snapshotScope, persist: false)
    }

    private func applyChanges() {
        guard let snap = snapshotLayer else { return }
        if hasUnsavedChanges {
            appState.updateLayer(snap, scope: snapshotScope, persist: false)
            appState.recordUndoSnapshot()
            var committed = snap
            committed.frame = draftFrame
            appState.updateLayer(committed, scope: snapshotScope, persist: true)
            snapshotLayer = committed
            hasUnsavedChanges = false
        }
    }

    private func applyAndClose() {
        // Flush any active pixel text field so pending typed numbers commit before saving.
        NSApp.keyWindow?.makeFirstResponder(nil)
        applyChanges()
        FloatingPanelManager.shared.closePanel(id: CamSlammWindowID.sizeSettings)
    }

    private func discardAndClose() {
        // Abort any active pixel text field editing without committing before reverting.
        NSApp.keyWindow?.endEditing(for: nil)
        revertChanges()
        FloatingPanelManager.shared.closePanel(id: CamSlammWindowID.sizeSettings)
    }

    private func revertChanges() {
        guard let snap = snapshotLayer else {
            hasUnsavedChanges = false
            return
        }
        isLoadingLayer = true
        draftFrame = snap.frame
        let box = LayerGeometryMath.sizePixels(for: snap.frame, canvasSize: canvasSize)
        lockedRatio = max(0.05, CGFloat(box.width) / CGFloat(max(1, box.height)))
        isLoadingLayer = false
        appState.updateLayer(snap, scope: snapshotScope, persist: true)
        hasUnsavedChanges = false
    }

    private func nudgeButton(systemImage: String, dx: Int, dy: Int, help: String) -> some View {
        Button {
            let multiplier = (isShiftPressed || NSEvent.modifierFlags.contains(.shift)) ? 10 : 1
            updateDraftFrame(
                LayerGeometryMath.nudgingLocation(
                    frame: draftFrame,
                    canvasSize: canvasSize,
                    dxPixels: dx * multiplier,
                    dyPixels: dy * multiplier
                )
            )
        } label: {
            Image(systemName: systemImage)
                .font(.caption2.weight(.semibold))
                .frame(width: 22, height: 18)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .focusEffectDisabled()
        .help(help)
    }

    private func labeledField(
        _ title: String,
        value: Int,
        range: ClosedRange<Int>,
        onChange: @escaping (Int) -> Void
    ) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.caption)
                .frame(width: 48, alignment: .trailing)
            PixelStepperTextField(value: value, range: range, onChange: onChange)
                .frame(width: 90, height: 22)
            Text("px")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }
}

public struct MovieLayerSettingsWindowView: View {
    @Bindable var appState: AppState

    @State private var snapshotLayer: VideoLayer? = nil
    @State private var snapshotScope: OverlayScope = .scene
    @State private var draftBookmark: Data = Data()
    @State private var draftOptions: VideoPlaybackOptions = VideoPlaybackOptions()
    @State private var hasUnsavedChanges: Bool = false
    @State private var isLoadingLayer: Bool = false

    public init(appState: AppState) {
        self.appState = appState
    }

    private var selectedVideoLayerFromAppState: VideoLayer? {
        guard let selected = appState.selectedLayer,
              case .video = selected.sourceType else {
            return nil
        }
        return selected
    }

    private var displayedVideoLayer: VideoLayer? {
        guard let snap = snapshotLayer,
              let live = appState.layer(withID: snap.id, scope: snapshotScope),
              case .video = live.sourceType else {
            return nil
        }
        return live
    }

    public var body: some View {
        Group {
            if let layer = displayedVideoLayer {
                editorBody(for: layer)
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "film")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text("No movie layer selected. Select a movie layer to edit its playback settings.")
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 420, minHeight: 350)
        .onAppear {
            loadCurrentSelection(promptIfDirty: false)
            updatePanelTitle()
            installPanelHandlers()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notification in
            guard let win = notification.object as? NSWindow,
                  win.identifier?.rawValue == CamSlammWindowID.movieSettings else { return }
            installPanelHandlers()
            if !hasUnsavedChanges {
                loadCurrentSelection(promptIfDirty: false, forceReloadSameLayer: true)
            }
            updatePanelTitle()
        }
        .onChange(of: appState.selectedLayerID) { _, _ in
            loadCurrentSelection(promptIfDirty: true)
            updatePanelTitle()
        }
        .onChange(of: appState.selectedLayerScope) { _, _ in
            loadCurrentSelection(promptIfDirty: true)
            updatePanelTitle()
        }
        .onChange(of: displayedVideoLayer?.name) { _, _ in
            updatePanelTitle()
        }
        .onChange(of: appState.undoRevision) { _, _ in
            reloadAfterGlobalUndo()
        }
    }

    private func installPanelHandlers() {
        FloatingPanelManager.shared.setShouldCloseHandler(for: CamSlammWindowID.movieSettings) {
            resolveUnsavedChangesIfNeeded()
            return true
        }
        FloatingPanelManager.shared.setKeyDownHandler(for: CamSlammWindowID.movieSettings) { event in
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

    private func editorBody(for layer: VideoLayer) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            MovieTransportControlsView(videoLoader: appState.videoLoader, layerID: layer.id)

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Toggle("Auto-Play When Visible", isOn: $draftOptions.autoPlay)
                Toggle("Loop Playback", isOn: $draftOptions.loop)
                Toggle("Hide When Finished", isOn: $draftOptions.hideOnFinish)
                Toggle("Reset to Start When Shown", isOn: $draftOptions.resetOnShow)
                Toggle("Mute Video Audio", isOn: $draftOptions.isMuted)
            }

            Spacer(minLength: 4)
            Divider()

            HStack(spacing: 8) {
                Button("Revert ⌘R") {
                    revertChanges()
                }
                .keyboardShortcut("r", modifiers: [.command])
                .disabled(!hasUnsavedChanges)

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
        .padding(14)
        .onChange(of: draftOptions) { _, _ in
            markDirtyAndEmitLive()
        }
    }

    private func updatePanelTitle() {
        if let layer = displayedVideoLayer {
            FloatingPanelManager.shared.setPanelTitle("Movie Settings for Layer \(layer.name)", for: CamSlammWindowID.movieSettings)
        } else {
            FloatingPanelManager.shared.setPanelTitle("Movie Settings", for: CamSlammWindowID.movieSettings)
        }
    }

    private func loadCurrentSelection(promptIfDirty: Bool, forceReloadSameLayer: Bool = false) {
        guard let target = selectedVideoLayerFromAppState,
              case .video(let bookmark, let options) = target.sourceType else {
            if let currentSnap = snapshotLayer,
               appState.layer(withID: currentSnap.id, scope: snapshotScope) != nil {
                return
            }
            snapshotLayer = nil
            hasUnsavedChanges = false
            return
        }
        let nextScope = appState.selectedLayerScope
        if !forceReloadSameLayer,
           let currentSnap = snapshotLayer,
           currentSnap.id == target.id,
           snapshotScope == nextScope {
            return
        }
        if promptIfDirty,
           let currentSnap = snapshotLayer,
           (currentSnap.id != target.id || snapshotScope != nextScope) {
            resolveUnsavedChangesIfNeeded()
        }
        isLoadingLayer = true
        snapshotLayer = target
        snapshotScope = nextScope
        draftBookmark = bookmark
        draftOptions = options
        hasUnsavedChanges = false
        isLoadingLayer = false
    }

    private func reloadAfterGlobalUndo() {
        guard let snap = snapshotLayer else {
            loadCurrentSelection(promptIfDirty: false)
            updatePanelTitle()
            return
        }
        guard let live = appState.layer(withID: snap.id, scope: snapshotScope),
              case .video(let bookmark, let options) = live.sourceType else {
            snapshotLayer = nil
            hasUnsavedChanges = false
            updatePanelTitle()
            return
        }
        isLoadingLayer = true
        snapshotLayer = live
        draftBookmark = bookmark
        draftOptions = options
        hasUnsavedChanges = false
        isLoadingLayer = false
        updatePanelTitle()
    }

    private func resolveUnsavedChangesIfNeeded() {
        guard hasUnsavedChanges, let snap = snapshotLayer else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "There are unapplied movie edits for layer \(snap.name). Do you want to Discard or Apply the edits?"
        alert.addButton(withTitle: "Apply")
        alert.addButton(withTitle: "Discard")
        if alert.runModal() == .alertFirstButtonReturn {
            applyChanges()
        } else {
            revertChanges()
        }
    }

    private func markDirtyAndEmitLive() {
        guard !isLoadingLayer, let snap = snapshotLayer else { return }
        hasUnsavedChanges = true
        var updated = snap
        updated.sourceType = .video(bookmark: draftBookmark, options: draftOptions)
        appState.updateLayer(updated, scope: snapshotScope, persist: false)
    }

    private func applyChanges() {
        guard let snap = snapshotLayer else { return }
        if hasUnsavedChanges {
            appState.updateLayer(snap, scope: snapshotScope, persist: false)
            appState.recordUndoSnapshot()
            var committed = snap
            committed.sourceType = .video(bookmark: draftBookmark, options: draftOptions)
            appState.updateLayer(committed, scope: snapshotScope, persist: true)
            snapshotLayer = committed
            hasUnsavedChanges = false
        }
    }

    private func applyAndClose() {
        applyChanges()
        FloatingPanelManager.shared.closePanel(id: CamSlammWindowID.movieSettings)
    }

    private func discardAndClose() {
        revertChanges()
        FloatingPanelManager.shared.closePanel(id: CamSlammWindowID.movieSettings)
    }

    private func revertChanges() {
        guard let snap = snapshotLayer,
              case .video(let bookmark, let options) = snap.sourceType else {
            hasUnsavedChanges = false
            return
        }
        isLoadingLayer = true
        draftBookmark = bookmark
        draftOptions = options
        isLoadingLayer = false
        appState.updateLayer(snap, scope: snapshotScope, persist: true)
        hasUnsavedChanges = false
    }
}

// MARK: - Desktop / Application Window Picker Dialog

private struct DesktopSourcePickerSheet: View {
    @Bindable var appState: AppState
    let isRetargeting: Bool
    let initialScope: OverlayScope
    let onConfirm: (ShareableDesktopSource, OverlayScope) -> Void
    let onCancel: () -> Void

    @State private var selectedTab: DesktopSourceKind = .display
    @State private var selectedSourceID: String?
    @State private var chosenScope: OverlayScope
    @State private var windowSearchText: String = ""

    init(
        appState: AppState,
        isRetargeting: Bool,
        initialScope: OverlayScope,
        onConfirm: @escaping (ShareableDesktopSource, OverlayScope) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.appState = appState
        self.isRetargeting = isRetargeting
        self.initialScope = initialScope
        self.onConfirm = onConfirm
        self.onCancel = onCancel
        self._chosenScope = State(initialValue: initialScope)
    }

    private var displayedSources: [ShareableDesktopSource] {
        switch selectedTab {
        case .display:
            return appState.screenCaptureManager.shareableDisplays
        case .window:
            let all = appState.screenCaptureManager.shareableWindows
            let query = windowSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty else { return all }
            return all.filter {
                $0.title.localizedCaseInsensitiveContains(query)
                    || $0.subtitle.localizedCaseInsensitiveContains(query)
            }
        }
    }

    private var selectedSource: ShareableDesktopSource? {
        guard let selectedSourceID else { return nil }
        return appState.screenCaptureManager.shareableDisplays.first(where: { $0.id == selectedSourceID })
            ?? appState.screenCaptureManager.shareableWindows.first(where: { $0.id == selectedSourceID })
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Image(systemName: selectedTab == .display ? "display.2" : "macwindow.on.rectangle")
                    .font(.title3)
                    .foregroundStyle(Color.accentColor)
                Text(isRetargeting ? "Change Desktop or Window Source" : "Add Desktop or Application Window")
                    .font(.headline)
                Spacer()
                Button {
                    Task { await appState.screenCaptureManager.refreshShareableSources() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.bordered)
                .disabled(appState.screenCaptureManager.isRefreshingSources)
                .help("Refresh available desktops and application windows")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()

            // Source Type Tabs
            VStack(spacing: 10) {
                Picker("Source Type", selection: $selectedTab) {
                    Text("Desktops (\(appState.screenCaptureManager.shareableDisplays.count))")
                        .tag(DesktopSourceKind.display)
                    Text("Application Windows (\(appState.screenCaptureManager.shareableWindows.count))")
                        .tag(DesktopSourceKind.window)
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                if selectedTab == .window {
                    TextField("Search Application Windows...", text: $windowSearchText)
                        .textFieldStyle(.roundedBorder)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 8)

            // Source List
            Group {
                if appState.screenCaptureManager.isRefreshingSources && displayedSources.isEmpty {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("Scanning connected displays and open windows…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if displayedSources.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: selectedTab == .display ? "display.trianglebadge.exclamationmark" : "macwindow")
                            .font(.system(size: 28))
                            .foregroundStyle(.secondary)
                        Text(selectedTab == .display
                             ? "No desktops available."
                             : (windowSearchText.isEmpty ? "No shareable application windows found." : "No windows match \"\(windowSearchText)\"."))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        if let errorMsg = appState.screenCaptureManager.lastErrorMessage {
                            Text(errorMsg)
                                .font(.caption2)
                                .foregroundStyle(.orange)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 24)
                        }
                        if appState.screenCaptureManager.shareableDisplays.isEmpty {
                            Button("Open Screen Recording Settings…") {
                                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                                    NSWorkspace.shared.open(url)
                                }
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 6) {
                            ForEach(displayedSources) { source in
                                let isSelected = selectedSourceID == source.id
                                HStack(spacing: 10) {
                                    Image(systemName: source.kind == .display ? "display" : "macwindow")
                                        .font(.title3)
                                        .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                                        .frame(width: 24)

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(source.title)
                                            .font(.body.weight(.medium))
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                        Text(source.subtitle)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }

                                    Spacer()

                                    if isSelected {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(Color.accentColor)
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8)
                                .background(
                                    RoundedRectangle(cornerRadius: 8)
                                        .fill(isSelected ? Color.accentColor.opacity(0.16) : Color(nsColor: .controlBackgroundColor).opacity(0.65))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8)
                                        .strokeBorder(isSelected ? Color.accentColor : Color.primary.opacity(0.08), lineWidth: isSelected ? 1.5 : 1)
                                )
                                .contentShape(Rectangle())
                                .onTapGesture(count: 2) {
                                    selectedSourceID = source.id
                                    onConfirm(source, chosenScope)
                                }
                                .onTapGesture {
                                    selectedSourceID = source.id
                                }
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                    }
                }
            }

            Divider()

            // Footer
            HStack(alignment: .bottom, spacing: 12) {
                if !isRetargeting {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Show In")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Picker("Show In", selection: $chosenScope) {
                            Text("Current Scene").tag(OverlayScope.scene)
                            Text("All Scenes").tag(OverlayScope.global)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                    }
                }

                Spacer()

                Button("Cancel", role: .cancel) {
                    onCancel()
                }
                .keyboardShortcut(.cancelAction)

                Button(isRetargeting ? "Use Selected" : "Add Layer") {
                    if let source = selectedSource {
                        onConfirm(source, chosenScope)
                    }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(selectedSource == nil)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .frame(minWidth: 440, idealWidth: 520, maxWidth: .infinity, minHeight: 360, idealHeight: 460, maxHeight: .infinity)
        .background(ResizableSheetAccessor())
        .task {
            await appState.screenCaptureManager.refreshShareableSources()
            if selectedSourceID == nil {
                selectedSourceID = appState.screenCaptureManager.shareableDisplays.first?.id
            }
        }
        .onChange(of: selectedTab) { _, _ in
            if let first = displayedSources.first, selectedSource?.kind != selectedTab {
                selectedSourceID = first.id
            }
        }
    }
}

private struct ResizableSheetAccessor: NSViewRepresentable {
    func makeNSView(context: Context) -> ResizableSheetHostView {
        ResizableSheetHostView()
    }

    func updateNSView(_ nsView: ResizableSheetHostView, context: Context) {
        nsView.enableResizeIfNeeded()
    }
}

private final class ResizableSheetHostView: NSView {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        enableResizeIfNeeded()
    }

    func enableResizeIfNeeded() {
        guard let window else { return }
        if !window.styleMask.contains(.resizable) {
            window.styleMask.insert(.resizable)
        }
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
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text("⚠️")
                        Text("Feedback / echo detected between system audio and mic. Use headphones, enable Echo Cancellation, or mute mic.")
                            .font(.caption)
                    }
                    let hasMicWithoutAEC = appState.editableScene.audioMix.contains {
                        !appState.isEchoCancellationEnabled(for: $0.id)
                    }
                    if hasMicWithoutAEC {
                        Button("Enable Echo Cancellation") {
                            appState.enableEchoCancellationForActiveMicrophones()
                        }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.yellow.opacity(0.2), in: RoundedRectangle(cornerRadius: 8))
            }

            // Master Output Meter + Master Mix Gain/Mute
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Master Mix")
                        .font(.headline)
                    Spacer()
                    Text(appState.isMasterMixMuted ? "MUTED" : String(format: "%.1f dB", appState.audioSnapshot.masterLevel.rmsDB))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }

                MasterMixMeterBar(level: appState.audioSnapshot.masterLevel)

                HStack(spacing: 8) {
                    SquareMuteButton(isMuted: appState.isMasterMixMuted) {
                        appState.setMasterMix(gain: appState.masterMixGain, isMuted: !appState.isMasterMixMuted)
                    }

                    Slider(value: Binding(
                        get: { Double(appState.masterMixGain * 100.0) },
                        set: { appState.setMasterMix(gain: Float($0 / 100.0), isMuted: appState.isMasterMixMuted) }
                    ), in: 0...200)

                    PixelStepperTextField(
                        value: Int((appState.masterMixGain * 100.0).rounded()),
                        range: 0...200,
                        onChange: { pct in
                            appState.setMasterMix(gain: Float(pct) / 100.0, isMuted: appState.isMasterMixMuted)
                        }
                    )
                    .frame(width: 46, height: 22)

                    Text("%")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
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
                    let aecEnabled = appState.isEchoCancellationEnabled(for: mic.id)
                    let aecMode = appState.audioCaptureManager.echoCancellationModes[mic.id] ?? .off

                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            Toggle(mic.name, isOn: Binding(
                                get: { isEnabled },
                                set: { enabled in
                                    toggleMic(mic.id, enabled: enabled)
                                }
                            ))
                            Spacer(minLength: 4)
                            if isEnabled {
                                let isPrimary = appState.isPrimaryMicrophone(deviceID: mic.id)
                                Button {
                                    appState.setPrimaryMicrophone(deviceID: mic.id)
                                } label: {
                                    HStack(spacing: 3) {
                                        Image(systemName: isPrimary ? "star.fill" : "star")
                                            .font(.caption2)
                                        Text("Primary")
                                            .font(.caption2.weight(.semibold))
                                    }
                                }
                                .buttonStyle(.bordered)
                                .tint(isPrimary ? Color.accentColor : Color.secondary)
                                .controlSize(.small)
                                .help(isPrimary ? "Primary microphone (used for ⌘⇧M mute & muted warnings)" : "Set as the sole Primary microphone")
                            }
                        }

                        if isEnabled {
                            AudioMeterBar(level: meter)

                            HStack(spacing: 8) {
                                SquareMuteButton(isMuted: mixCfg.isMuted) {
                                    updateMic(mic.id, gain: mixCfg.gain, isMuted: !mixCfg.isMuted)
                                }

                                Slider(value: Binding(
                                    get: { Double(mixCfg.gain * 100.0) },
                                    set: { updateMic(mic.id, gain: Float($0 / 100.0), isMuted: mixCfg.isMuted) }
                                ), in: 0...200)

                                PixelStepperTextField(
                                    value: Int((mixCfg.gain * 100.0).rounded()),
                                    range: 0...200,
                                    onChange: { pct in
                                        updateMic(mic.id, gain: Float(pct) / 100.0, isMuted: mixCfg.isMuted)
                                    }
                                )
                                .frame(width: 46, height: 22)

                                Text("%")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }

                            HStack(spacing: 6) {
                                Toggle("Echo Cancellation", isOn: Binding(
                                    get: { aecEnabled },
                                    set: { enabled in
                                        appState.setMicrophoneEchoCancellation(deviceID: mic.id, enabled: enabled)
                                    }
                                ))
                                .controlSize(.small)
                                .font(.caption)
                                .help("Cancel speaker echo on this microphone (saved per microphone in this profile). Automatically uses 48 kHz Bluetooth/multi-mic safe AEC when needed.")

                                if aecEnabled && aecMode == .softwareReference {
                                    Text("48 kHz Safe")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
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
                HStack(spacing: 8) {
                    Slider(value: Binding(
                        get: { Double(appState.editableScene.systemAudioGain * 100.0) },
                        set: { val in
                            _ = appState.presentation.updateEditableScene(ignoreLock: true) { $0.systemAudioGain = Float(val / 100.0) }
                            Task { await appState.syncHardwareForActiveScene() }
                        }
                    ), in: 0...200)

                    PixelStepperTextField(
                        value: Int((appState.editableScene.systemAudioGain * 100.0).rounded()),
                        range: 0...200,
                        onChange: { pct in
                            _ = appState.presentation.updateEditableScene(ignoreLock: true) { $0.systemAudioGain = Float(pct) / 100.0 }
                            Task { await appState.syncHardwareForActiveScene() }
                        }
                    )
                    .frame(width: 46, height: 22)

                    Text("%")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            Toggle("Headphone Monitor", isOn: Binding(
                get: { appState.isHeadphoneMonitoringEnabled },
                set: { appState.setHeadphoneMonitoring($0) }
            ))
        }
        .padding(12)
        .frame(minWidth: 340, minHeight: 420)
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

/// Square custom MUTE toggle: background fill when unmuted, inverted primary foreground fill when muted.
private struct SquareMuteButton: View {
    let isMuted: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text("MUTE")
                .font(.system(size: 9, weight: .bold, design: .rounded))
                .foregroundStyle(isMuted ? Color(nsColor: .windowBackgroundColor) : Color.primary)
                .frame(width: 36, height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 3)
                        .fill(isMuted ? Color.primary : Color(nsColor: .windowBackgroundColor))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 3)
                        .strokeBorder(Color.primary.opacity(isMuted ? 1.0 : 0.45), lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .help(isMuted ? "Unmute" : "Mute")
    }
}

/// Segmented Master Mix meter showing Green (0–70%), Yellow (70–85%), and Red (85–100%) zones with vertical dividers.
private struct MasterMixMeterBar: View {
    let level: AudioMeterLevel

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let activeWidth = max(0, min(w, w * CGFloat(level.normalizedRMS)))
            ZStack(alignment: .leading) {
                // Dimmed zone track (0–70% Green, 70–85% Yellow, 85–100% Red)
                HStack(spacing: 0) {
                    Rectangle().fill(Color.green.opacity(0.22)).frame(width: w * 0.70)
                    Rectangle().fill(Color.yellow.opacity(0.25)).frame(width: w * 0.15)
                    Rectangle().fill(Color.red.opacity(0.25)).frame(width: w * 0.15)
                }

                // Active level fill clipped to current RMS level
                HStack(spacing: 0) {
                    Rectangle().fill(Color.green).frame(width: w * 0.70)
                    Rectangle().fill(Color.yellow).frame(width: w * 0.15)
                    Rectangle().fill(Color.red).frame(width: w * 0.15)
                }
                .mask(
                    HStack(spacing: 0) {
                        Rectangle().frame(width: activeWidth)
                        Spacer(minLength: 0)
                    }
                )

                // Vertical section divider lines at 70% and 85%
                Rectangle()
                    .fill(Color.primary.opacity(0.55))
                    .frame(width: 1)
                    .offset(x: w * 0.70)
                Rectangle()
                    .fill(Color.primary.opacity(0.55))
                    .frame(width: 1)
                    .offset(x: w * 0.85)
            }
            .clipShape(RoundedRectangle(cornerRadius: 3))
            .overlay(
                RoundedRectangle(cornerRadius: 3)
                    .strokeBorder(Color.primary.opacity(0.2), lineWidth: 0.5)
            )
        }
        .frame(height: 12)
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
    @State private var previewImages: [String: CGImage] = [:]

    private static let thumbnailCIContext = CIContext(options: [.cacheIntermediates: false])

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

                Button("Split Screen All (⌘⌥A)") {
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
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 150))], spacing: 10) {
                    ForEach(Array(appState.cameraManager.availableCameras.enumerated()), id: \.element.id) { idx, cam in
                        let isActive = appState.editableScene.primaryCameraDeviceIDs.contains(cam.id)
                        VStack(alignment: .leading, spacing: 6) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 8)
                                    .fill(Color.black)

                                if let cgImage = previewImages[cam.id] {
                                    Image(decorative: cgImage, scale: 1.0)
                                        .resizable()
                                        .scaledToFill()
                                } else {
                                    VStack(spacing: 4) {
                                        Image(systemName: "video.slash")
                                            .font(.callout)
                                            .foregroundStyle(.secondary)
                                        Text("NO SIGNAL")
                                            .font(.caption.monospaced().weight(.bold))
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .aspectRatio(16 / 9, contentMode: .fit)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .strokeBorder(isActive ? Color.accentColor : Color.primary.opacity(0.15), lineWidth: isActive ? 2 : 1)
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
                        .draggable(StudioDropHandler.cameraPayload(for: cam.id)) {
                            Label(cam.name, systemImage: "video.fill")
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(.regularMaterial, in: Capsule())
                        }
                        .help("Click to switch camera, or drag onto the Composite canvas or Compositing panel")
                    }
                }
            }
            Spacer()
        }
        .padding(12)
        .frame(minWidth: 340, minHeight: 260)
        .onAppear {
            appState.isCameraSwitcherVisible = true
            Task { await appState.syncHardwareForActiveScene() }
        }
        .onDisappear {
            appState.isCameraSwitcherVisible = false
            previewImages.removeAll()
            Task { await appState.syncHardwareForActiveScene() }
        }
        .task {
            while !Task.isCancelled {
                refreshCameraPreviews()
                try? await Task.sleep(for: .milliseconds(66))
            }
        }
    }

    private func refreshCameraPreviews() {
        let cameras = appState.cameraManager.availableCameras
        var updated: [String: CGImage] = [:]
        for cam in cameras {
            if let frame = appState.cameraManager.frameStore.frame(for: cam.id),
               let cgImage = makePreviewThumbnail(from: frame.pixelBuffer) {
                updated[cam.id] = cgImage
            }
        }
        previewImages = updated
    }

    private func makePreviewThumbnail(from pixelBuffer: CVPixelBuffer) -> CGImage? {
        let raw = CIImage(cvPixelBuffer: pixelBuffer)
        let extent = raw.extent
        guard extent.width > 0, extent.height > 0 else { return nil }
        let targetWidth: CGFloat = 320
        let scale = min(1.0, targetWidth / extent.width)
        let scaled = scale < 0.99
            ? raw.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            : raw
        return Self.thumbnailCIContext.createCGImage(scaled, from: scaled.extent)
    }
}

// MARK: - 5. Camera Effects Window

private enum DigitalZoomApplyMode: String, CaseIterable, Identifiable {
    case immediate = "Immediate"
    case onApply = "On Apply"
    var id: String { rawValue }
}

public struct CameraEffectsWindowView: View {
    @Bindable var appState: AppState
    @State private var selectedCameraID: String = ""
    @State private var isDigitalZoomExpanded: Bool = true
    @State private var isPictureSettingsExpanded: Bool = true
    @State private var zoomApplyMode: DigitalZoomApplyMode = .immediate
    @State private var openedEffect: CameraEffectConfig = CameraEffectConfig()
    @State private var draftEffect: CameraEffectConfig = CameraEffectConfig()
    @State private var loadedCameraKey: String = ""
    @State private var dragStartPan: CGPoint? = nil
    @State private var previewImage: NSImage? = nil

    private nonisolated static let previewCIContext = CIContext(options: [.useSoftwareRenderer: false])

    public init(appState: AppState) {
        self.appState = appState
    }

    private var effectiveCameraID: String {
        if let requested = appState.selectedCameraEffectsDeviceID, !requested.isEmpty {
            return requested
        }
        if !selectedCameraID.isEmpty { return selectedCameraID }
        return appState.editableScene.primaryCameraDeviceIDs.first
            ?? appState.cameraManager.availableCameras.first?.id
            ?? ""
    }

    private var committedEffect: CameraEffectConfig {
        appState.effectiveCameraEffect(for: effectiveCameraID)
    }

    private var hasUnappliedChanges: Bool {
        draftEffect != openedEffect
    }

    public var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if appState.cameraManager.availableCameras.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "video.slash")
                                .font(.largeTitle)
                                .foregroundStyle(.secondary)
                            Text("Connect a webcam to adjust camera effects.")
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, minHeight: 220)
                    } else {
                        cameraPickerBar
                        Divider()
                        digitalZoomSection
                        Divider()
                        pictureSettingsSection
                        Divider()
                        greenScreenSection
                        Divider()
                        effectsAndOrientationSection
                    }
                }
                .padding(12)
            }

            if !appState.cameraManager.availableCameras.isEmpty {
                Divider()
                HStack(spacing: 8) {
                    Button("Reset All") {
                        resetAllEffects()
                    }
                    .help("Reset all camera effects to default values")

                    Button("Revert") {
                        revertToOpened()
                    }
                    .disabled(!hasUnappliedChanges)
                    .help("Revert all changes back to before this panel was opened")

                    Spacer()

                    Button("Apply ⇧⏎") {
                        applyDraftPermanently()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!hasUnappliedChanges)
                    .help("Commit camera effects permanently (Shift-Return)")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            }
        }
        .frame(minWidth: 340, minHeight: 500)
        .onAppear {
            appState.isCameraEffectsVisible = true
            if !effectiveCameraID.isEmpty {
                appState.selectedCameraEffectsDeviceID = effectiveCameraID
            }
            loadSnapshotsFromCommitted(force: true)
            installPanelHandlers()
            Task { await appState.syncHardwareForActiveScene() }
        }
        .onDisappear {
            // If user closed panel with unapplied Immediate live preview, restore openedEffect
            if hasUnappliedChanges && zoomApplyMode == .immediate && !effectiveCameraID.isEmpty {
                appState.updateCameraEffect(openedEffect, for: effectiveCameraID, recordUndo: false)
            }
            appState.isCameraEffectsVisible = false
            Task { await appState.syncHardwareForActiveScene() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notification in
            guard let win = notification.object as? NSWindow,
                  win.identifier?.rawValue == CamSlammWindowID.cameraEffects else { return }
            appState.isCameraEffectsVisible = true
            installPanelHandlers()
        }
        .onChange(of: effectiveCameraID) { oldID, newID in
            if hasUnappliedChanges && zoomApplyMode == .immediate && !oldID.isEmpty {
                appState.updateCameraEffect(openedEffect, for: oldID, recordUndo: false)
            }
            if !newID.isEmpty {
                appState.selectedCameraEffectsDeviceID = newID
            }
            loadSnapshotsFromCommitted(force: true)
            Task { await appState.syncHardwareForActiveScene() }
        }
        .onChange(of: appState.editableScene.id) { _, _ in
            loadSnapshotsFromCommitted(force: true)
        }
        .onChange(of: appState.undoRevision) { _, _ in
            loadSnapshotsFromCommitted(force: true)
        }
        .onChange(of: committedEffect.chromaKey) { _, newCK in
            // Keep compact Green Screen summary synced when edited via Green Screen Settings panel
            if draftEffect.chromaKey != newCK {
                draftEffect.chromaKey = newCK
                openedEffect.chromaKey = newCK
            }
        }
        .onChange(of: zoomApplyMode) { _, newMode in
            guard !effectiveCameraID.isEmpty else { return }
            if newMode == .immediate {
                // Show current draft live on main canvas (still uncommitted until Apply)
                appState.updateCameraEffect(draftEffect, for: effectiveCameraID, recordUndo: false)
            } else {
                // In On Apply mode, main canvas reflects only the last committed state
                appState.updateCameraEffect(openedEffect, for: effectiveCameraID, recordUndo: false)
            }
        }
        .task(id: effectiveCameraID) {
            while !Task.isCancelled {
                refreshLivePreview()
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    // MARK: - Camera Picker

    private var cameraPickerBar: some View {
        HStack(spacing: 8) {
            Text("Camera")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Picker("", selection: Binding(
                get: { effectiveCameraID },
                set: {
                    selectedCameraID = $0
                    appState.selectedCameraEffectsDeviceID = $0
                }
            )) {
                ForEach(appState.cameraManager.availableCameras) { cam in
                    Text(cam.name).tag(cam.id)
                }
            }
            .labelsHidden()
        }
    }

    // MARK: - Digital Zoom Section

    private var digitalZoomSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        isDigitalZoomExpanded.toggle()
                    }
                } label: {
                    Image(systemName: isDigitalZoomExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 14, height: 14)
                }
                .buttonStyle(.plain)

                Toggle("", isOn: Binding(
                    get: { draftEffect.isDigitalZoomEnabled },
                    set: { enabled in updateDraft { $0.isDigitalZoomEnabled = enabled } }
                ))
                .labelsHidden()
                .toggleStyle(.checkbox)
                .tint(.yellow)

                Text("Digital Zoom")
                    .font(.headline)

                Spacer(minLength: 4)

                Picker("", selection: $zoomApplyMode) {
                    ForEach(DigitalZoomApplyMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)
                .frame(width: 146)
            }

            if isDigitalZoomExpanded {
                HStack(spacing: 8) {
                    Image(systemName: "person.crop.rectangle")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .frame(width: 16)

                    Slider(
                        value: Binding(
                            get: { Double(draftEffect.zoom) },
                            set: { val in updateDraft { $0.zoom = max(1.0, min(4.0, CGFloat(val))) } }
                        ),
                        in: 1.0...4.0
                    )
                    .disabled(!draftEffect.isDigitalZoomEnabled)

                    Image(systemName: "person.crop.rectangle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(.primary)
                        .frame(width: 18)

                    PixelStepperTextField(
                        value: Int((draftEffect.zoom * 100.0).rounded()),
                        range: 100...400,
                        onChange: { pct in
                            updateDraft { $0.zoom = max(1.0, min(4.0, CGFloat(pct) / 100.0)) }
                        }
                    )
                    .frame(width: 46, height: 22)
                    .disabled(!draftEffect.isDigitalZoomEnabled)

                    Text("%")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                // Live 16:9 camera preview reflecting ALL draft effects (including in On Apply mode)
                GeometryReader { geo in
                    ZStack {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color.black.opacity(0.85))
                        if let img = previewImage {
                            Image(nsImage: img)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                                .frame(width: geo.size.width, height: geo.size.height)
                                .clipped()
                        } else {
                            VStack(spacing: 4) {
                                Image(systemName: "video")
                                    .font(.title3)
                                    .foregroundStyle(.secondary)
                                Text("Waiting for camera feed…")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                    .overlay(
                        RoundedRectangle(cornerRadius: 4)
                            .stroke(Color.primary.opacity(0.2), lineWidth: 1)
                    )
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 2)
                            .onChanged { value in
                                guard draftEffect.isDigitalZoomEnabled, draftEffect.zoom > 1.001 else { return }
                                if dragStartPan == nil {
                                    dragStartPan = CGPoint(x: draftEffect.panX, y: draftEffect.panY)
                                }
                                let start = dragStartPan ?? .zero
                                let dx = -value.translation.width / max(40, geo.size.width * 0.5)
                                let dy = -value.translation.height / max(40, geo.size.height * 0.5)
                                updateDraft {
                                    $0.panX = max(-1.0, min(1.0, start.x + dx))
                                    $0.panY = max(-1.0, min(1.0, start.y + dy))
                                }
                            }
                            .onEnded { _ in
                                dragStartPan = nil
                            }
                    )
                    .onTapGesture(count: 2) {
                        guard draftEffect.isDigitalZoomEnabled else { return }
                        updateDraft {
                            $0.panX = 0
                            $0.panY = 0
                        }
                    }
                }
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .help("Drag to pan when zoomed in. Double-click to center.")
            }
        }
    }

    // MARK: - Picture Settings Section

    private var pictureSettingsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        isPictureSettingsExpanded.toggle()
                    }
                } label: {
                    Image(systemName: isPictureSettingsExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 14, height: 14)
                }
                .buttonStyle(.plain)

                Text("Picture Settings")
                    .font(.headline)

                Spacer()

                Button("Reset") {
                    updateDraft { $0.resetPictureSettings() }
                }
                .controlSize(.small)
            }

            if isPictureSettingsExpanded {
                pictureSliderRow(
                    title: "Brightness",
                    keyPath: \.brightness,
                    leftIcon: AnyView(
                        Image(systemName: "sun.min")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    ),
                    rightIcon: AnyView(
                        Image(systemName: "sun.max.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(.primary)
                    )
                )

                pictureSliderRow(
                    title: "Temperature",
                    keyPath: \.temperature,
                    leftIcon: AnyView(
                        Circle()
                            .fill(Color(red: 0.42, green: 0.62, blue: 0.98))
                            .overlay(Circle().stroke(Color.primary.opacity(0.25), lineWidth: 0.5))
                            .frame(width: 12, height: 12)
                    ),
                    rightIcon: AnyView(
                        Circle()
                            .fill(Color(red: 0.98, green: 0.80, blue: 0.36))
                            .overlay(Circle().stroke(Color.primary.opacity(0.25), lineWidth: 0.5))
                            .frame(width: 12, height: 12)
                    )
                )

                pictureSliderRow(
                    title: "Tint",
                    keyPath: \.tint,
                    leftIcon: AnyView(
                        Circle()
                            .fill(Color(red: 0.94, green: 0.44, blue: 0.94))
                            .overlay(Circle().stroke(Color.primary.opacity(0.25), lineWidth: 0.5))
                            .frame(width: 12, height: 12)
                    ),
                    rightIcon: AnyView(
                        Circle()
                            .fill(Color(red: 0.48, green: 0.94, blue: 0.52))
                            .overlay(Circle().stroke(Color.primary.opacity(0.25), lineWidth: 0.5))
                            .frame(width: 12, height: 12)
                    )
                )

                pictureSliderRow(
                    title: "Saturation",
                    keyPath: \.saturation,
                    leftIcon: AnyView(
                        Circle()
                            .fill(Color.gray.opacity(0.7))
                            .overlay(Circle().stroke(Color.primary.opacity(0.25), lineWidth: 0.5))
                            .frame(width: 12, height: 12)
                    ),
                    rightIcon: AnyView(
                        Circle()
                            .fill(
                                AngularGradient(
                                    colors: [.red, .yellow, .green, .cyan, .blue, .purple, .red],
                                    center: .center
                                )
                            )
                            .overlay(Circle().stroke(Color.primary.opacity(0.25), lineWidth: 0.5))
                            .frame(width: 12, height: 12)
                    )
                )

                pictureSliderRow(
                    title: "Gamma",
                    keyPath: \.gamma,
                    leftIcon: AnyView(
                        Image(systemName: "circle.lefthalf.filled")
                            .font(.system(size: 12))
                            .foregroundStyle(.primary)
                    ),
                    rightIcon: AnyView(
                        Image(systemName: "circle.righthalf.filled")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    )
                )
            }
        }
    }

    private func pictureSliderRow(
        title: String,
        keyPath: WritableKeyPath<CameraEffectConfig, CGFloat>,
        leftIcon: AnyView,
        rightIcon: AnyView
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.subheadline)
                .padding(.leading, 22)

            HStack(spacing: 6) {
                leftIcon
                    .frame(width: 16, alignment: .center)

                Slider(
                    value: Binding(
                        get: { Double(draftEffect[keyPath: keyPath]) },
                        set: { newVal in
                            updateDraft { $0[keyPath: keyPath] = CGFloat(newVal.rounded()) }
                        }
                    ),
                    in: -100...100
                )

                rightIcon
                    .frame(width: 16, alignment: .center)

                PixelStepperTextField(
                    value: Int(draftEffect[keyPath: keyPath].rounded()),
                    range: -100...100,
                    onChange: { newVal in
                        updateDraft { $0[keyPath: keyPath] = CGFloat(newVal) }
                    }
                )
                .frame(width: 46, height: 22)
            }
        }
    }

    // MARK: - Green Screen (Chroma Key) Summary Section

    private var greenScreenSection: some View {
        let keyNS = TextLayerRenderer.parseHexColor(draftEffect.chromaKey.keyColorHex)
            ?? NSColor(srgbRed: 0, green: 0.694, blue: 0.251, alpha: 1.0)
        return HStack(spacing: 8) {
            Toggle("", isOn: Binding(
                get: { draftEffect.chromaKey.isEnabled },
                set: { enabled in updateDraft { $0.chromaKey.isEnabled = enabled } }
            ))
            .labelsHidden()
            .toggleStyle(.checkbox)

            Text("Green Screen")
                .font(.headline)

            Circle()
                .fill(Color(nsColor: keyNS))
                .overlay(Circle().stroke(Color.primary.opacity(0.35), lineWidth: 1))
                .frame(width: 14, height: 14)
                .help("Current key color: \(draftEffect.chromaKey.keyColorHex)")

            Text(draftEffect.chromaKey.isEnabled ? draftEffect.chromaKey.mode.displayName : "Off")
                .font(.caption)
                .foregroundStyle(.secondary)

            Spacer()

            Button {
                appState.greenScreenPanelCameraID = effectiveCameraID
                FloatingPanelManager.shared.showPanel(id: CamSlammWindowID.greenScreen, appState: appState)
            } label: {
                Image(systemName: "gearshape")
                    .symbolRenderingMode(.monochrome)
                    .font(.body)
            }
            .buttonStyle(.borderless)
            .help("Open Green Screen Settings panel for this camera")
        }
    }

    // MARK: - Effects & Orientation Section

    private var effectsAndOrientationSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Effects & Orientation")
                .font(.headline)

            HStack(spacing: 16) {
                Toggle("Black and White", isOn: boolBinding(\.isBlackAndWhite))
                    .toggleStyle(.checkbox)

                Toggle("Sepia Tone", isOn: boolBinding(\.isSepiaTone))
                    .toggleStyle(.checkbox)
            }

            VStack(alignment: .leading, spacing: 6) {
                Toggle("Blur Effect", isOn: boolBinding(\.isBlurEnabled))
                    .toggleStyle(.checkbox)

                HStack(spacing: 8) {
                    Text("Amount")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 48, alignment: .leading)

                    Slider(
                        value: Binding(
                            get: { Double(draftEffect.blurAmount) },
                            set: { newVal in updateDraft { $0.blurAmount = CGFloat(newVal.rounded()) } }
                        ),
                        in: 0...100
                    )
                    .disabled(!draftEffect.isBlurEnabled)

                    PixelStepperTextField(
                        value: Int(draftEffect.blurAmount.rounded()),
                        range: 0...100,
                        onChange: { newVal in updateDraft { $0.blurAmount = CGFloat(newVal) } }
                    )
                    .frame(width: 46, height: 22)
                    .disabled(!draftEffect.isBlurEnabled)
                }
            }

            Toggle("Mirror Horizontally", isOn: boolBinding(\.isMirrored))
                .toggleStyle(.checkbox)

            HStack(spacing: 8) {
                Button {
                    updateDraft { $0.rotate90Degrees() }
                } label: {
                    Label("Rotate (\(draftEffect.rotationDegrees)°)", systemImage: "rotate.right")
                        .frame(maxWidth: .infinity)
                }
                .help("Rotate camera image 90° clockwise")

                Button {
                    appState.applyCameraEffectToAllScenes(draftEffect, for: effectiveCameraID)
                    openedEffect = draftEffect
                } label: {
                    Text("Apply to All Scenes")
                        .frame(maxWidth: .infinity)
                }
                .help("Apply these camera effects to every scene in the current profile")
            }
        }
    }

    // MARK: - Helpers

    private func boolBinding(_ keyPath: WritableKeyPath<CameraEffectConfig, Bool>) -> Binding<Bool> {
        Binding(
            get: { draftEffect[keyPath: keyPath] },
            set: { newVal in updateDraft { $0[keyPath: keyPath] = newVal } }
        )
    }

    private func loadSnapshotsFromCommitted(force: Bool) {
        let key = "\(appState.editableScene.id.uuidString):\(effectiveCameraID)"
        guard force || loadedCameraKey != key else { return }
        loadedCameraKey = key
        let current = committedEffect
        openedEffect = current
        draftEffect = current
    }

    private func updateDraft(_ mutate: (inout CameraEffectConfig) -> Void) {
        mutate(&draftEffect)
        if zoomApplyMode == .immediate && !effectiveCameraID.isEmpty {
            appState.updateCameraEffect(draftEffect, for: effectiveCameraID, recordUndo: false)
        }
    }

    private func resetAllEffects() {
        updateDraft { $0 = CameraEffectConfig() }
    }

    private func revertToOpened() {
        draftEffect = openedEffect
        if zoomApplyMode == .immediate && !effectiveCameraID.isEmpty {
            appState.updateCameraEffect(openedEffect, for: effectiveCameraID, recordUndo: false)
        }
    }

    private func applyDraftPermanently() {
        guard !effectiveCameraID.isEmpty else { return }
        if hasUnappliedChanges {
            appState.updateCameraEffect(openedEffect, for: effectiveCameraID, recordUndo: false)
            appState.updateCameraEffect(draftEffect, for: effectiveCameraID, recordUndo: true)
            openedEffect = draftEffect
        }
    }

    private func installPanelHandlers() {
        FloatingPanelManager.shared.setKeyDownHandler(for: CamSlammWindowID.cameraEffects) { event in
            let cleanMods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if event.keyCode == 53 && cleanMods.isEmpty { // Esc -> Discard & close
                NSApp.keyWindow?.endEditing(for: nil)
                revertToOpened()
                FloatingPanelManager.shared.closePanel(id: CamSlammWindowID.cameraEffects)
                return true
            }
            if (event.keyCode == 36 || event.keyCode == 76) && cleanMods == .shift { // Shift-Return -> Apply & close
                NSApp.keyWindow?.makeFirstResponder(nil)
                applyDraftPermanently()
                FloatingPanelManager.shared.closePanel(id: CamSlammWindowID.cameraEffects)
                return true
            }
            return false
        }
    }

    private func refreshLivePreview() {
        let camID = effectiveCameraID
        guard !camID.isEmpty,
              let frame = appState.cameraManager.frameStore.frame(for: camID) else {
            previewImage = nil
            return
        }
        let rawImage = CIImage(cvPixelBuffer: frame.pixelBuffer)
        let processed = appState.compositorEngine.liveCompositor.applyCameraEffects(rawImage, effect: draftEffect)
        let ext = processed.extent
        guard ext.width > 1, ext.height > 1 else { return }
        // Downscale to thumbnail size (~360px wide) for lightweight 10fps UI preview.
        let targetWidth: CGFloat = 360
        let scale = min(1.0, targetWidth / ext.width)
        let scaled = scale < 0.99
            ? processed.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            : processed
        let outExt = scaled.extent
        guard let cgImage = Self.previewCIContext.createCGImage(scaled, from: outExt) else { return }
        previewImage = NSImage(cgImage: cgImage, size: NSSize(width: outExt.width, height: outExt.height))
    }
}

// MARK: - Shared Green Screen (Chroma Key) Controls & Settings Modal

private struct ChromaKeyControlsView: View {
    @Binding var config: ChromaKeyConfig
    @Environment(\.self) private var environment

    private var currentKeyNSColor: NSColor {
        TextLayerRenderer.parseHexColor(config.keyColorHex)
            ?? NSColor(srgbRed: 0, green: 0.694, blue: 0.251, alpha: 1.0)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Mode: Transparent vs. Blur Background
            Picker("", selection: Binding(
                get: { config.mode },
                set: { newMode in
                    config.mode = newMode
                    config.isEnabled = true
                }
            )) {
                ForEach(ChromaKeyMode.allCases, id: \.self) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)

            // Key Color (no alpha) + Green / Blue defaults + Eyedropper
            HStack(spacing: 6) {
                Text("Key Color")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                ColorPicker("", selection: Binding(
                    get: { Color(nsColor: currentKeyNSColor) },
                    set: { newColor in
                        let resolved = newColor.resolve(in: environment)
                        config.keyColorHex = ChromaKeyConfig.sanitizedOpaqueHex(TextLayerRenderer.hexString(
                            red: CGFloat(resolved.red),
                            green: CGFloat(resolved.green),
                            blue: CGFloat(resolved.blue),
                            alpha: 1.0
                        ))
                        config.isEnabled = true
                    }
                ), supportsOpacity: false)
                .labelsHidden()

                Button {
                    config.keyColorHex = ChromaKeyConfig.defaultGreenHex
                    config.isEnabled = true
                } label: {
                    HStack(spacing: 3) {
                        Circle().fill(Color(red: 0, green: 0.694, blue: 0.251)).frame(width: 8, height: 8)
                        Text("Green")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    config.keyColorHex = ChromaKeyConfig.defaultBlueHex
                    config.isEnabled = true
                } label: {
                    HStack(spacing: 3) {
                        Circle().fill(Color(red: 0, green: 0.278, blue: 0.733)).frame(width: 8, height: 8)
                        Text("Blue")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer(minLength: 2)

                Button {
                    sampleKeyColorWithEyedropper()
                } label: {
                    Image(systemName: "eyedropper")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Pick key color from screen")
            }

            chromaSliderRow(title: "Fade Level", value: $config.fadeLevel)
            chromaSliderRow(title: "Smoothness", value: $config.smoothness)
            chromaSliderRow(title: "Spill Supp.", value: $config.spillSuppression)

            if config.mode == .blurBackground {
                chromaSliderRow(title: "Blur Level", value: $config.blurAmount)
            }

            Toggle("Cap output to 1080p30 while active", isOn: $config.capOutputTo1080p30)
                .toggleStyle(.checkbox)
                .font(.caption)
        }
    }

    private func chromaSliderRow(title: String, value: Binding<CGFloat>) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 68, alignment: .leading)

            Slider(
                value: Binding(
                    get: { Double(value.wrappedValue) },
                    set: {
                        value.wrappedValue = CGFloat($0.rounded())
                        if !config.isEnabled { config.isEnabled = true }
                    }
                ),
                in: 0...100
            )

            PixelStepperTextField(
                value: Int(value.wrappedValue.rounded()),
                range: 0...100,
                onChange: { newVal in
                    value.wrappedValue = CGFloat(newVal)
                    if !config.isEnabled { config.isEnabled = true }
                }
            )
            .frame(width: 46, height: 22)
        }
    }

    private func sampleKeyColorWithEyedropper() {
        let sampler = NSColorSampler()
        sampler.show { sampled in
            guard let sampled else { return }
            let srgb = sampled.usingColorSpace(.sRGB) ?? sampled
            config.keyColorHex = ChromaKeyConfig.sanitizedOpaqueHex(TextLayerRenderer.hexString(
                red: srgb.redComponent,
                green: srgb.greenComponent,
                blue: srgb.blueComponent,
                alpha: 1.0
            ))
            config.isEnabled = true
        }
    }
}

public struct GreenScreenSettingsWindowView: View {
    @Bindable var appState: AppState

    @State private var snapshotLayer: VideoLayer? = nil
    @State private var snapshotScope: OverlayScope = .scene
    @State private var snapshotCameraID: String? = nil
    @State private var snapshotCameraEffect: CameraEffectConfig? = nil
    @State private var draftConfig: ChromaKeyConfig = ChromaKeyConfig()
    @State private var hasUnsavedChanges: Bool = false
    @State private var isLoadingLayer: Bool = false

    public init(appState: AppState) {
        self.appState = appState
    }

    private var isCameraEffectMode: Bool {
        snapshotCameraID != nil
    }

    private func cameraDisplayName(for deviceID: String) -> String {
        appState.cameraManager.availableCameras.first(where: { $0.id == deviceID })?.name ?? deviceID
    }

    private var selectedChromaLayerFromAppState: VideoLayer? {
        guard let selected = appState.selectedLayer,
              selected.sourceType.supportsChromaKey else {
            return nil
        }
        return selected
    }

    /// Sticky green screen layer: remains displayed even if the user selects a non-green-screen layer,
    /// as long as the layer still exists in the scene/global overlays.
    private var displayedChromaLayer: VideoLayer? {
        guard !isCameraEffectMode,
              let snap = snapshotLayer,
              let live = appState.layer(withID: snap.id, scope: snapshotScope),
              live.sourceType.supportsChromaKey else {
            return nil
        }
        return live
    }

    private var hasActiveTarget: Bool {
        isCameraEffectMode || displayedChromaLayer != nil
    }

    public var body: some View {
        Group {
            if hasActiveTarget {
                editorBody
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "person.and.background.dotted")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text("No green screen layer selected. Select a camera, movie, GIF, image, or desktop layer.")
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 420, minHeight: 380)
        .onAppear {
            loadCurrentTarget(promptIfDirty: false)
            updatePanelTitle()
            installPanelHandlers()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notification in
            guard let win = notification.object as? NSWindow,
                  win.identifier?.rawValue == CamSlammWindowID.greenScreen else { return }
            installPanelHandlers()
            if !hasUnsavedChanges {
                loadCurrentTarget(promptIfDirty: false, forceReloadSameTarget: true)
            }
            updatePanelTitle()
        }
        .onChange(of: appState.greenScreenPanelCameraID) { _, _ in
            loadCurrentTarget(promptIfDirty: true)
            updatePanelTitle()
        }
        .onChange(of: appState.selectedLayerID) { _, _ in
            if appState.greenScreenPanelCameraID == nil {
                loadCurrentTarget(promptIfDirty: true)
                updatePanelTitle()
            }
        }
        .onChange(of: appState.selectedLayerScope) { _, _ in
            if appState.greenScreenPanelCameraID == nil {
                loadCurrentTarget(promptIfDirty: true)
                updatePanelTitle()
            }
        }
        .onChange(of: displayedChromaLayer?.name) { _, _ in
            updatePanelTitle()
        }
        .onChange(of: appState.undoRevision) { _, _ in
            reloadAfterGlobalUndo()
        }
    }

    private func installPanelHandlers() {
        FloatingPanelManager.shared.setShouldCloseHandler(for: CamSlammWindowID.greenScreen) {
            resolveUnsavedChangesIfNeeded()
            return true
        }
        FloatingPanelManager.shared.setKeyDownHandler(for: CamSlammWindowID.greenScreen) { event in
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

    private var editorBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Toggle("Enable Green Screen", isOn: $draftConfig.isEnabled)
                    .toggleStyle(.checkbox)
                    .font(.headline)
                Spacer()
                if hasUnsavedChanges {
                    Text("Unapplied edits")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
            }

            Divider()

            ScrollView {
                ChromaKeyControlsView(config: $draftConfig)
                    .padding(.vertical, 2)
            }

            Divider()

            // Footer: Revert ⌘R (keeps panel open), Discard - esc (reverts & closes), Apply ⇧⏎ (commits & closes)
            HStack(spacing: 8) {
                Button("Revert ⌘R") {
                    revertChanges()
                }
                .keyboardShortcut("r", modifiers: [.command])
                .disabled(!hasUnsavedChanges)
                .help("Revert to settings when Green Screen Settings was opened (keeps panel open)")

                Spacer()

                Button("Discard - esc") {
                    discardAndClose()
                }
                .help("Revert all changes and close Green Screen Settings (Esc)")

                Button("Apply ⇧⏎") {
                    applyAndClose()
                }
                .buttonStyle(.borderedProminent)
                .help("Apply changes and close Green Screen Settings (Shift-Return)")
            }
        }
        .padding(14)
        .onChange(of: draftConfig) { _, _ in
            markDirtyAndEmitLive()
        }
    }

    private func updatePanelTitle() {
        if let camID = snapshotCameraID {
            let camName = cameraDisplayName(for: camID)
            FloatingPanelManager.shared.setPanelTitle("Camera Effect for \(camName)", for: CamSlammWindowID.greenScreen)
        } else if let layer = displayedChromaLayer {
            FloatingPanelManager.shared.setPanelTitle("Green Screen Settings for Layer \(layer.name)", for: CamSlammWindowID.greenScreen)
        } else {
            FloatingPanelManager.shared.setPanelTitle("Green Screen Settings", for: CamSlammWindowID.greenScreen)
        }
    }

    private func loadCurrentTarget(promptIfDirty: Bool, forceReloadSameTarget: Bool = false) {
        if let requestedCamID = appState.greenScreenPanelCameraID, !requestedCamID.isEmpty {
            if !forceReloadSameTarget, snapshotCameraID == requestedCamID {
                return
            }
            if promptIfDirty, snapshotCameraID != requestedCamID {
                resolveUnsavedChangesIfNeeded()
            }
            let currentEffect = appState.effectiveCameraEffect(for: requestedCamID)
            isLoadingLayer = true
            snapshotLayer = nil
            snapshotCameraID = requestedCamID
            snapshotCameraEffect = currentEffect
            draftConfig = currentEffect.chromaKey
            hasUnsavedChanges = false
            isLoadingLayer = false
            return
        }

        // Layer mode
        let nextChromaLayer = selectedChromaLayerFromAppState
        let nextScope = appState.selectedLayerScope

        guard let target = nextChromaLayer else {
            if let currentSnap = snapshotLayer,
               appState.layer(withID: currentSnap.id, scope: snapshotScope) != nil {
                return
            }
            if snapshotCameraID != nil {
                if promptIfDirty { resolveUnsavedChangesIfNeeded() }
                snapshotCameraID = nil
                snapshotCameraEffect = nil
            }
            snapshotLayer = nil
            hasUnsavedChanges = false
            return
        }

        if !forceReloadSameTarget,
           snapshotCameraID == nil,
           let currentSnap = snapshotLayer,
           currentSnap.id == target.id,
           snapshotScope == nextScope {
            return
        }

        if promptIfDirty {
            let switchingFromCam = snapshotCameraID != nil
            let switchingLayer = snapshotLayer.map { $0.id != target.id || snapshotScope != nextScope } ?? false
            if switchingFromCam || switchingLayer {
                resolveUnsavedChangesIfNeeded()
            }
        }

        isLoadingLayer = true
        snapshotCameraID = nil
        snapshotCameraEffect = nil
        snapshotLayer = target
        snapshotScope = nextScope
        draftConfig = target.chromaKey
        hasUnsavedChanges = false
        isLoadingLayer = false
    }

    private func reloadAfterGlobalUndo() {
        if let camID = snapshotCameraID {
            let liveEffect = appState.effectiveCameraEffect(for: camID)
            isLoadingLayer = true
            snapshotCameraEffect = liveEffect
            draftConfig = liveEffect.chromaKey
            hasUnsavedChanges = false
            isLoadingLayer = false
            updatePanelTitle()
            return
        }
        guard let snap = snapshotLayer else {
            loadCurrentTarget(promptIfDirty: false)
            updatePanelTitle()
            return
        }
        guard let live = appState.layer(withID: snap.id, scope: snapshotScope),
              live.sourceType.supportsChromaKey else {
            snapshotLayer = nil
            hasUnsavedChanges = false
            updatePanelTitle()
            return
        }
        isLoadingLayer = true
        snapshotLayer = live
        draftConfig = live.chromaKey
        hasUnsavedChanges = false
        isLoadingLayer = false
        updatePanelTitle()
    }

    private func resolveUnsavedChangesIfNeeded() {
        guard hasUnsavedChanges else { return }
        let targetName: String
        if let camID = snapshotCameraID {
            targetName = "Camera Effect for \(cameraDisplayName(for: camID))"
        } else if let snap = snapshotLayer {
            targetName = "layer \(snap.name)"
        } else {
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "There are unapplied green screen edits for \(targetName). Do you want to Discard or Apply the edits?"
        alert.addButton(withTitle: "Apply")
        alert.addButton(withTitle: "Discard")
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            applyChanges()
        } else {
            revertChanges()
        }
    }

    private func applyChanges() {
        if let camID = snapshotCameraID, let snapEffect = snapshotCameraEffect {
            if hasUnsavedChanges {
                appState.updateCameraEffect(snapEffect, for: camID, recordUndo: false)
                var committed = appState.effectiveCameraEffect(for: camID)
                committed.chromaKey = draftConfig
                appState.updateCameraEffect(committed, for: camID, recordUndo: true)
                snapshotCameraEffect = committed
                hasUnsavedChanges = false
            }
            return
        }
        guard let snap = snapshotLayer else { return }
        if hasUnsavedChanges {
            appState.updateLayer(snap, scope: snapshotScope, persist: false)
            appState.recordUndoSnapshot()
            var committed = snap
            committed.chromaKey = draftConfig
            appState.updateLayer(committed, scope: snapshotScope, persist: true)
            snapshotLayer = committed
            hasUnsavedChanges = false
        }
    }

    private func applyAndClose() {
        applyChanges()
        FloatingPanelManager.shared.closePanel(id: CamSlammWindowID.greenScreen)
    }

    private func discardAndClose() {
        revertChanges()
        FloatingPanelManager.shared.closePanel(id: CamSlammWindowID.greenScreen)
    }

    private func revertChanges() {
        if let camID = snapshotCameraID, let snapEffect = snapshotCameraEffect {
            isLoadingLayer = true
            draftConfig = snapEffect.chromaKey
            isLoadingLayer = false
            appState.updateCameraEffect(snapEffect, for: camID, recordUndo: false)
            hasUnsavedChanges = false
            return
        }
        guard let snap = snapshotLayer else {
            hasUnsavedChanges = false
            return
        }
        isLoadingLayer = true
        draftConfig = snap.chromaKey
        isLoadingLayer = false
        appState.updateLayer(snap, scope: snapshotScope, persist: true)
        hasUnsavedChanges = false
    }

    private func markDirtyAndEmitLive() {
        guard !isLoadingLayer else { return }
        if let camID = snapshotCameraID {
            hasUnsavedChanges = true
            var updated = appState.effectiveCameraEffect(for: camID)
            updated.chromaKey = draftConfig
            appState.updateCameraEffect(updated, for: camID, recordUndo: false)
            return
        }
        guard let snap = snapshotLayer else { return }
        hasUnsavedChanges = true
        var updated = snap
        updated.chromaKey = draftConfig
        appState.updateLayer(updated, scope: snapshotScope, persist: false)
    }
}

// MARK: - Sticky Floating Drop Shadow Settings Panel (Non-Text Composite Layers)

public struct LayerDropShadowSettingsWindowView: View {
    @Bindable var appState: AppState

    @State private var snapshotLayer: VideoLayer?
    @State private var snapshotScope: OverlayScope = .scene
    @State private var draftConfig: LayerDropShadowConfig = LayerDropShadowConfig()
    @State private var hasUnsavedChanges: Bool = false
    @State private var isLoadingLayer: Bool = false
    @State private var isPromptingUnapplied: Bool = false

    public init(appState: AppState) {
        self.appState = appState
    }

    private var lockedLayer: VideoLayer? {
        guard let snap = snapshotLayer else { return nil }
        return appState.layer(withID: snap.id, scope: snapshotScope)
    }

    private var activeSelectedCompatibleLayer: (layer: VideoLayer, scope: OverlayScope)? {
        guard let id = appState.selectedLayerID,
              let layer = appState.layer(withID: id, scope: appState.selectedLayerScope),
              layer.sourceType.supportsLayerDropShadow else {
            return nil
        }
        return (layer, appState.selectedLayerScope)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let current = lockedLayer {
                HStack(spacing: 8) {
                    Image(systemName: "shadow")
                        .font(.title3)
                        .foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Drop Shadow")
                            .font(.headline)
                        Text(current.name)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Toggle("Enabled", isOn: Binding(
                        get: { draftConfig.isEnabled },
                        set: { newVal in
                            draftConfig.isEnabled = newVal
                            markDirtyAndEmitLive()
                        }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                }

                Divider()

                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 10) {
                    GridRow {
                        Text("Color:")
                            .font(.subheadline)
                            .frame(width: 76, alignment: .trailing)

                        HStack(spacing: 10) {
                            ColorPicker(
                                "",
                                selection: Binding(
                                    get: {
                                        Color(nsColor: TextLayerRenderer.parseHexColor(draftConfig.colorHex) ?? .black)
                                    },
                                    set: { newColor in
                                        let ns = NSColor(newColor).usingColorSpace(.sRGB) ?? .black
                                        let opaque = NSColor(
                                            srgbRed: ns.redComponent,
                                            green: ns.greenComponent,
                                            blue: ns.blueComponent,
                                            alpha: 1.0
                                        )
                                        draftConfig.colorHex = AppState.normalizedOpaqueHex(TextLayerRenderer.hexString(from: opaque))
                                        markDirtyAndEmitLive()
                                    }
                                ),
                                supportsOpacity: false
                            )
                            .labelsHidden()

                            Text(draftConfig.colorHex)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        .gridCellColumns(2)
                    }

                    GridRow {
                        Text("Angle:")
                            .font(.subheadline)
                            .frame(width: 76, alignment: .trailing)
                        Slider(value: Binding(
                            get: { draftConfig.angle },
                            set: { val in
                                draftConfig.angle = val.rounded()
                                markDirtyAndEmitLive()
                            }
                        ), in: 0...360)
                        HStack(spacing: 3) {
                            PixelStepperTextField(value: Int(draftConfig.angle.rounded()), range: 0...360) { newVal in
                                draftConfig.angle = Double(newVal)
                                markDirtyAndEmitLive()
                            }
                            .frame(width: 52, height: 22)
                            Text("°")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    GridRow {
                        Text("Size / Blur:")
                            .font(.subheadline)
                            .frame(width: 76, alignment: .trailing)
                        Slider(value: Binding(
                            get: { draftConfig.blurRadius },
                            set: { val in
                                draftConfig.blurRadius = val.rounded()
                                markDirtyAndEmitLive()
                            }
                        ), in: 0...100)
                        HStack(spacing: 3) {
                            PixelStepperTextField(value: Int(draftConfig.blurRadius.rounded()), range: 0...100) { newVal in
                                draftConfig.blurRadius = Double(newVal)
                                markDirtyAndEmitLive()
                            }
                            .frame(width: 52, height: 22)
                            Text("px")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    GridRow {
                        Text("Offset:")
                            .font(.subheadline)
                            .frame(width: 76, alignment: .trailing)
                        Slider(value: Binding(
                            get: { draftConfig.offset },
                            set: { val in
                                draftConfig.offset = val.rounded()
                                markDirtyAndEmitLive()
                            }
                        ), in: 0...100)
                        HStack(spacing: 3) {
                            PixelStepperTextField(value: Int(draftConfig.offset.rounded()), range: 0...100) { newVal in
                                draftConfig.offset = Double(newVal)
                                markDirtyAndEmitLive()
                            }
                            .frame(width: 52, height: 22)
                            Text("px")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    GridRow {
                        Text("Intensity:")
                            .font(.subheadline)
                            .frame(width: 76, alignment: .trailing)
                        Slider(value: Binding(
                            get: { draftConfig.intensity },
                            set: { val in
                                draftConfig.intensity = val.rounded()
                                markDirtyAndEmitLive()
                            }
                        ), in: 0...200)
                        HStack(spacing: 3) {
                            PixelStepperTextField(value: Int(draftConfig.intensity.rounded()), range: 0...200) { newVal in
                                draftConfig.intensity = Double(newVal)
                                markDirtyAndEmitLive()
                            }
                            .frame(width: 52, height: 22)
                            Text("%")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .disabled(!draftConfig.isEnabled)
                .opacity(draftConfig.isEnabled ? 1.0 : 0.55)

                Spacer(minLength: 4)

                Divider()

                HStack(spacing: 8) {
                    Button("Revert ⌘R") {
                        revertChanges()
                    }
                    .disabled(!hasUnsavedChanges)

                    Spacer()

                    Button("Discard - esc") {
                        discardAndClose()
                    }

                    Button("Apply ⇧⏎") {
                        applyAndClose()
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "shadow")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text("No compatible layer selected.")
                        .font(.headline)
                    Text("Select any non-text layer in Compositing to edit its drop shadow. (Text layers use Drop Shadow inside Text Settings.)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(16)
        .frame(minWidth: 400, minHeight: 330)
        .onAppear {
            if let initial = activeSelectedCompatibleLayer {
                loadLayer(initial.layer, scope: initial.scope)
            } else {
                updatePanelTitle()
            }
            installPanelHandlers()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notification in
            guard let win = notification.object as? NSWindow,
                  win.identifier?.rawValue == CamSlammWindowID.dropShadowSettings else { return }
            installPanelHandlers()
        }
        .onChange(of: appState.selectedLayerID) { _, _ in
            handleSelectionChange()
        }
        .onChange(of: appState.selectedLayerScope) { _, _ in
            handleSelectionChange()
        }
        .onChange(of: lockedLayer?.name) { _, _ in
            updatePanelTitle()
        }
        .onChange(of: appState.undoRevision) { _, _ in
            if let current = lockedLayer {
                loadLayer(current, scope: snapshotScope)
            }
        }
    }

    private func installPanelHandlers() {
        FloatingPanelManager.shared.setShouldCloseHandler(for: CamSlammWindowID.dropShadowSettings) {
            if hasUnsavedChanges {
                resolveUnappliedEditsForCurrentLayer()
            }
            return true
        }
        FloatingPanelManager.shared.setKeyDownHandler(for: CamSlammWindowID.dropShadowSettings) { event in
            let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if event.keyCode == 53 && flags.isEmpty {
                discardAndClose()
                return true
            }
            if (event.keyCode == 36 || event.keyCode == 76) && flags == .shift {
                applyAndClose()
                return true
            }
            if flags == .command && event.charactersIgnoringModifiers?.lowercased() == "r" {
                revertChanges()
                return true
            }
            return false
        }
    }

    private func handleSelectionChange() {
        // Sticky behavior: selecting a text layer or clearing selection keeps the current layer locked & editable.
        guard let next = activeSelectedCompatibleLayer else { return }
        if snapshotLayer?.id == next.layer.id && snapshotScope == next.scope {
            return
        }
        if hasUnsavedChanges {
            resolveUnappliedEditsForCurrentLayer()
        }
        loadLayer(next.layer, scope: next.scope)
    }

    private func resolveUnappliedEditsForCurrentLayer() {
        guard !isPromptingUnapplied, let snap = snapshotLayer else { return }
        isPromptingUnapplied = true
        defer { isPromptingUnapplied = false }

        let layerName = lockedLayer?.name ?? snap.name
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Unapplied Drop Shadow Edits"
        alert.informativeText = "There are unapplied drop shadow edits for layer \(layerName). Do you want to Discard or Apply them?"
        alert.addButton(withTitle: "Apply")
        alert.addButton(withTitle: "Discard")
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            applyChanges()
        } else {
            revertChanges()
        }
    }

    private func loadLayer(_ layer: VideoLayer, scope: OverlayScope) {
        isLoadingLayer = true
        snapshotLayer = layer
        snapshotScope = scope
        draftConfig = layer.dropShadow
        hasUnsavedChanges = false
        isLoadingLayer = false
        updatePanelTitle()
    }

    private func updatePanelTitle() {
        if let name = lockedLayer?.name ?? snapshotLayer?.name {
            FloatingPanelManager.shared.setPanelTitle("Drop Shadow for Layer \(name)", for: CamSlammWindowID.dropShadowSettings)
        } else {
            FloatingPanelManager.shared.setPanelTitle("Drop Shadow", for: CamSlammWindowID.dropShadowSettings)
        }
    }

    private func applyChanges() {
        guard let snap = snapshotLayer else { return }
        // Briefly restore snapshot so recordUndoSnapshot captures the pre-edit state cleanly
        appState.updateLayer(snap, scope: snapshotScope, persist: false)
        appState.recordUndoSnapshot()
        var committed = snap
        committed.dropShadow = draftConfig
        appState.updateLayer(committed, scope: snapshotScope, persist: true)
        snapshotLayer = committed
        hasUnsavedChanges = false
    }

    private func applyAndClose() {
        applyChanges()
        FloatingPanelManager.shared.closePanel(id: CamSlammWindowID.dropShadowSettings)
    }

    private func discardAndClose() {
        revertChanges()
        FloatingPanelManager.shared.closePanel(id: CamSlammWindowID.dropShadowSettings)
    }

    private func revertChanges() {
        guard let snap = snapshotLayer else {
            hasUnsavedChanges = false
            return
        }
        isLoadingLayer = true
        draftConfig = snap.dropShadow
        isLoadingLayer = false
        appState.updateLayer(snap, scope: snapshotScope, persist: true)
        hasUnsavedChanges = false
    }

    private func markDirtyAndEmitLive() {
        guard !isLoadingLayer, let snap = snapshotLayer else { return }
        hasUnsavedChanges = true
        var updated = snap
        updated.dropShadow = draftConfig
        appState.updateLayer(updated, scope: snapshotScope, persist: false)
    }
}

// MARK: - Sticky Floating Layer Transitions Settings Panel

private struct LayerTransitionSecondsTextField: NSViewRepresentable {
    let value: TimeInterval
    let isDisabled: Bool
    let onChange: (TimeInterval, Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.delegate = context.coordinator
        field.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        field.alignment = .right
        field.bezelStyle = .roundedBezel
        field.isBordered = true
        field.isEditable = !isDisabled
        field.isEnabled = !isDisabled
        field.lineBreakMode = .byClipping
        field.usesSingleLineMode = true
        field.stringValue = LayerTransition.formatDuration(value)
        return field
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        context.coordinator.parent = self
        nsView.isEditable = !isDisabled
        nsView.isEnabled = !isDisabled
        let formatted = LayerTransition.formatDuration(value)
        if nsView.currentEditor() == nil {
            if nsView.stringValue != formatted {
                nsView.stringValue = formatted
            }
        } else if context.coordinator.didJustStepWithArrow,
                  let editor = nsView.currentEditor() {
            nsView.stringValue = formatted
            editor.string = formatted
            context.coordinator.didJustStepWithArrow = false
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: LayerTransitionSecondsTextField
        var didJustStepWithArrow: Bool = false

        init(parent: LayerTransitionSecondsTextField) {
            self.parent = parent
        }

        private func commitParsedValue(from raw: String, field: NSTextField) {
            if let parsed = LayerTransition.parseDuration(raw) {
                let formatted = LayerTransition.formatDuration(parsed)
                field.stringValue = formatted
                parent.onChange(parsed, true)
            } else {
                field.stringValue = LayerTransition.formatDuration(parent.value)
            }
        }

        private func step(up: Bool, shiftHeld: Bool, field: NSTextField) {
            let base = LayerTransition.parseDuration(field.stringValue) ?? parent.value
            let next = LayerTransition.stepDuration(base, up: up, shiftHeld: shiftHeld)
            let formatted = LayerTransition.formatDuration(next)
            didJustStepWithArrow = true
            field.stringValue = formatted
            field.currentEditor()?.string = formatted
            parent.onChange(next, true)
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField,
                  let parsed = LayerTransition.parseDuration(field.stringValue) else { return }
            if abs(parsed - parent.value) > 0.0001 {
                parent.onChange(parsed, false)
            }
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            commitParsedValue(from: field.stringValue, field: field)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard let field = control as? NSTextField else { return false }
            let shiftHeld = NSEvent.modifierFlags.contains(.shift)
            switch commandSelector {
            case #selector(NSResponder.moveUp(_:)),
                 #selector(NSResponder.moveUpAndModifySelection(_:)):
                step(up: true, shiftHeld: shiftHeld, field: field)
                return true
            case #selector(NSResponder.moveDown(_:)),
                 #selector(NSResponder.moveDownAndModifySelection(_:)):
                step(up: false, shiftHeld: shiftHeld, field: field)
                return true
            case #selector(NSResponder.insertNewline(_:)):
                commitParsedValue(from: field.stringValue, field: field)
                return false
            default:
                return false
            }
        }
    }
}

/// Live stage preview showing an SF Symbols Car icon inside a blue rounded square on a black background,
/// with a zero-lag scrubbable progress bar synced directly to display refresh rate.
private struct LayerTransitionCarPreviewView: View {
    let transition: LayerTransition
    let phase: LayerTransitionPhase
    let startTime: TimeInterval
    @Binding var isPlaying: Bool
    let onReplay: () -> Void

    @State private var scrubProgress: Double = 1.0

    var body: some View {
        TimelineView(.animation(paused: !isPlaying)) { context in
            let now = context.date.timeIntervalSinceReferenceDate
            let duration = transition.isActive ? transition.effectiveDuration : 0.0
            let rawProgress: Double = {
                guard duration > 0 else { return 1.0 }
                if isPlaying {
                    return max(0.0, min(1.0, (now - startTime) / duration))
                }
                return max(0.0, min(1.0, scrubProgress))
            }()
            let clampedElapsed = rawProgress * duration
            let evaluated = LayerAnimationState.previewTransform(
                for: transition,
                phase: phase,
                rawProgress: rawProgress
            )

            VStack(spacing: 6) {
                GeometryReader { geo in
                    let stageSize = geo.size
                    let boxSide = max(36.0, min(56.0, min(stageSize.width * 0.24, stageSize.height * 0.54)))
                    let travelX = (stageSize.width + boxSide) * 0.5
                    let travelY = (stageSize.height + boxSide) * 0.5
                    let offsetX = evaluated.normalizedTranslation.dx * travelX
                    let offsetY = evaluated.normalizedTranslation.dy * travelY

                    ZStack {
                        Color.black

                        // Subtle center guide crosshair so overshoot past center is clearly visible
                        Circle()
                            .strokeBorder(Color.white.opacity(0.12), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                            .frame(width: boxSide + 8, height: boxSide + 8)

                        // Blue rounded square containing SF Symbols Car icon
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [
                                        Color(red: 0.14, green: 0.52, blue: 0.98),
                                        Color(red: 0.06, green: 0.36, blue: 0.84)
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(Color.white.opacity(0.35), lineWidth: 1)
                            )
                            .overlay(
                                Image(systemName: "car.fill")
                                    .font(.system(size: boxSide * 0.46, weight: .semibold))
                                    .foregroundStyle(Color.white)
                            )
                            .frame(width: boxSide, height: boxSide)
                            .offset(x: offsetX, y: offsetY)
                            .opacity(evaluated.shouldRender ? Double(evaluated.alphaMultiplier) : 0.0)
                    }
                    .frame(width: stageSize.width, height: stageSize.height)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(Color.secondary.opacity(0.35), lineWidth: 1)
                    )
                    .transaction { tx in
                        tx.animation = nil
                    }
                }
                .frame(minHeight: 96, maxHeight: 136)

                if transition.isActive {
                    HStack(spacing: 8) {
                        Button {
                            scrubProgress = 0.0
                            onReplay()
                        } label: {
                            Label("Replay", systemImage: "arrow.counterclockwise")
                        }
                        .controlSize(.small)

                        TransitionScrubProgressBar(progress: rawProgress) { scrubbed in
                            isPlaying = false
                            scrubProgress = scrubbed
                        }

                        Text("\(LayerTransition.formatDuration(clampedElapsed))s / \(LayerTransition.formatDuration(duration))s")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 96, alignment: .trailing)
                    }
                }
            }
            .onChange(of: startTime) { _, _ in
                scrubProgress = 0.0
            }
            .onChange(of: rawProgress >= 1.0) { _, finished in
                if finished && isPlaying {
                    scrubProgress = 1.0
                    isPlaying = false
                }
            }
        }
    }
}

public struct LayerTransitionsSettingsWindowView: View {
    private struct CurveEditorRequest: Identifiable {
        let id = UUID()
        let phase: LayerTransitionPhase
        let initialCurve: CubicBezierCurve
        let effectKind: LayerTransitionEffectKind
        let slideEdge: SlideEdge
        let duration: TimeInterval
    }

    private enum CurvePresetDialogKind {
        case save(phase: LayerTransitionPhase, curve: CubicBezierCurve, suggestedName: String)
        case rename(phase: LayerTransitionPhase, preset: TransitionCurvePreset)
        case delete(phase: LayerTransitionPhase, initialPresetID: UUID?)
    }

    private struct CurvePresetDialogRequest: Identifiable {
        let id = UUID()
        let kind: CurvePresetDialogKind
    }

    @Bindable var appState: AppState

    @State private var snapshotLayer: VideoLayer?
    @State private var snapshotScope: OverlayScope = .scene
    @State private var baselineIn: LayerTransition = .none
    @State private var baselineOut: LayerTransition = .none
    @State private var draftIn: LayerTransition = .none
    @State private var draftOut: LayerTransition = .none

    // Preserved sub-settings when toggling Effect -> None -> Slide/Fade
    @State private var inSlideEdge: SlideEdge = .left
    @State private var outSlideEdge: SlideEdge = .right
    @State private var inDuration: TimeInterval = LayerTransition.defaultDuration
    @State private var outDuration: TimeInterval = LayerTransition.defaultDuration
    @State private var inEasing: TransitionEasing = .easeOut
    @State private var outEasing: TransitionEasing = .easeIn
    @State private var inSelectedPresetID: UUID?
    @State private var outSelectedPresetID: UUID?

    @State private var inPreviewStartTime: TimeInterval = Date().timeIntervalSinceReferenceDate
    @State private var outPreviewStartTime: TimeInterval = Date().timeIntervalSinceReferenceDate
    @State private var isPlayingInPreview: Bool = false
    @State private var isPlayingOutPreview: Bool = false

    @State private var curveEditorRequest: CurveEditorRequest?
    @State private var presetDialogRequest: CurvePresetDialogRequest?
    @State private var lastImportedCurveName: String?

    @State private var isLoadingLayer: Bool = false
    @State private var isPromptingUnapplied: Bool = false

    public init(appState: AppState) {
        self.appState = appState
    }

    private var lockedLayer: VideoLayer? {
        guard let snap = snapshotLayer else { return nil }
        return appState.layer(withID: snap.id, scope: snapshotScope)
    }

    private var activeSelectedLayer: (layer: VideoLayer, scope: OverlayScope)? {
        guard let id = appState.selectedLayerID,
              let layer = appState.layer(withID: id, scope: appState.selectedLayerScope) else {
            return nil
        }
        return (layer, appState.selectedLayerScope)
    }

    private var isDirty: Bool {
        draftIn != baselineIn || draftOut != baselineOut
    }

    private func activePreset(for phase: LayerTransitionPhase) -> TransitionCurvePreset? {
        let selectedID = (phase == .in) ? inSelectedPresetID : outSelectedPresetID
        guard let id = selectedID else { return nil }
        return appState.transitionCurvePresets.first(where: { $0.id == id })
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let current = lockedLayer {
                // Header
                HStack(spacing: 10) {
                    Image(systemName: "app.translucent")
                        .font(.title3)
                        .foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Layer Transitions")
                            .font(.headline)
                        Text(current.name)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    if isDirty {
                        Text("Unapplied edits")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(Color.orange)
                    }
                }

                Divider()

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        transitionSection(
                            title: "In Transition",
                            phase: .in,
                            transition: draftIn,
                            slideEdge: inSlideEdge,
                            duration: inDuration,
                            easing: inEasing,
                            activePreset: activePreset(for: .in),
                            previewStartTime: inPreviewStartTime,
                            isPlayingPreview: $isPlayingInPreview,
                            onEffectChanged: { newKind in
                                if newKind != .none && inDuration <= 0.0001 {
                                    inDuration = LayerTransition.defaultDuration
                                }
                                draftIn = LayerTransition.make(
                                    kind: newKind,
                                    edge: inSlideEdge,
                                    duration: inDuration,
                                    easing: inEasing
                                )
                                markDirtyAndEmitLive()
                                triggerPreview(phase: .in)
                            },
                            onSlideEdgeChanged: { newEdge in
                                inSlideEdge = newEdge
                                draftIn = LayerTransition.make(
                                    kind: .slide,
                                    edge: newEdge,
                                    duration: inDuration,
                                    easing: inEasing
                                )
                                markDirtyAndEmitLive()
                                triggerPreview(phase: .in)
                            },
                            onDurationChanged: { newDur, replay in
                                inDuration = newDur
                                if draftIn.effectKind != .none {
                                    draftIn = LayerTransition.make(
                                        kind: draftIn.effectKind,
                                        edge: inSlideEdge,
                                        duration: newDur,
                                        easing: inEasing
                                    )
                                    markDirtyAndEmitLive()
                                    if replay {
                                        triggerPreview(phase: .in)
                                    }
                                }
                            },
                            onEasingChanged: { newEasing, presetID in
                                applyEasing(newEasing, presetID: presetID, phase: .in)
                            },
                            onReplay: {
                                triggerPreview(phase: .in)
                            }
                        )

                        transitionSection(
                            title: "Out Transition",
                            phase: .out,
                            transition: draftOut,
                            slideEdge: outSlideEdge,
                            duration: outDuration,
                            easing: outEasing,
                            activePreset: activePreset(for: .out),
                            previewStartTime: outPreviewStartTime,
                            isPlayingPreview: $isPlayingOutPreview,
                            onEffectChanged: { newKind in
                                if newKind != .none && outDuration <= 0.0001 {
                                    outDuration = LayerTransition.defaultDuration
                                }
                                draftOut = LayerTransition.make(
                                    kind: newKind,
                                    edge: outSlideEdge,
                                    duration: outDuration,
                                    easing: outEasing
                                )
                                markDirtyAndEmitLive()
                                triggerPreview(phase: .out)
                            },
                            onSlideEdgeChanged: { newEdge in
                                outSlideEdge = newEdge
                                draftOut = LayerTransition.make(
                                    kind: .slide,
                                    edge: newEdge,
                                    duration: outDuration,
                                    easing: outEasing
                                )
                                markDirtyAndEmitLive()
                                triggerPreview(phase: .out)
                            },
                            onDurationChanged: { newDur, replay in
                                outDuration = newDur
                                if draftOut.effectKind != .none {
                                    draftOut = LayerTransition.make(
                                        kind: draftOut.effectKind,
                                        edge: outSlideEdge,
                                        duration: newDur,
                                        easing: outEasing
                                    )
                                    markDirtyAndEmitLive()
                                    if replay {
                                        triggerPreview(phase: .out)
                                    }
                                }
                            },
                            onEasingChanged: { newEasing, presetID in
                                applyEasing(newEasing, presetID: presetID, phase: .out)
                            },
                            onReplay: {
                                triggerPreview(phase: .out)
                            }
                        )
                    }
                    .padding(.vertical, 2)
                }

                Text("Time format: SS.ss (0.00–60.00 sec). Use ↑/↓ for ±0.10s and ⇧↑/⇧↓ for ±1.00s.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Divider()

                HStack(spacing: 8) {
                    Button("Revert ⌘R") {
                        revertChanges()
                    }
                    .disabled(!isDirty)

                    Spacer()

                    Button("Discard - esc") {
                        discardAndClose()
                    }

                    Button("Apply ⇧⏎") {
                        applyAndClose()
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "app.translucent")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text("No layer selected.")
                        .font(.headline)
                    Text("Select a layer in the Compositing panel to configure its In and Out transitions.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(16)
        .frame(minWidth: 480, minHeight: 560)
        .sheet(item: $curveEditorRequest) { request in
            CubicBezierCurveEditorSheet(
                phase: request.phase,
                initialCurve: request.initialCurve,
                effectKind: request.effectKind,
                slideEdge: request.slideEdge,
                duration: request.duration,
                onApply: { editedCurve in
                    // Editing a custom curve sets the Custom Curve item to "Custom - Cubic-Bezier (A, B, C, D)".
                    applyEasing(.custom(editedCurve), presetID: nil, phase: request.phase)
                    curveEditorRequest = nil
                },
                onCancel: {
                    curveEditorRequest = nil
                }
            )
        }
        .sheet(item: $presetDialogRequest) { request in
            switch request.kind {
            case .save(let phase, let curve, let suggestedName):
                CurvePresetNameSheet(
                    title: "Save Curve as Preset",
                    message: "Enter a unique name for cubic-bezier(\(curve.formattedParameters)). Presets are saved globally across all profiles.",
                    initialName: suggestedName,
                    confirmLabel: "Save Preset",
                    onSubmit: { rawName in
                        let saved = try appState.saveTransitionCurvePreset(name: rawName, curve: curve)
                        lastImportedCurveName = nil
                        applyEasing(.custom(saved.curve), presetID: saved.id, phase: phase)
                        presetDialogRequest = nil
                    },
                    onCancel: {
                        presetDialogRequest = nil
                    }
                )
            case .rename(_, let preset):
                CurvePresetNameSheet(
                    title: "Rename Curve Preset",
                    message: "Enter a new unique name for \"\(preset.name)\".",
                    initialName: preset.name,
                    confirmLabel: "Rename",
                    onSubmit: { rawName in
                        _ = try appState.renameTransitionCurvePreset(id: preset.id, newName: rawName)
                        presetDialogRequest = nil
                    },
                    onCancel: {
                        presetDialogRequest = nil
                    }
                )
            case .delete(_, let initialPresetID):
                CurvePresetDeleteSheet(
                    presets: appState.transitionCurvePresets,
                    initialPresetID: initialPresetID,
                    onDelete: { idToDelete in
                        appState.deleteTransitionCurvePreset(id: idToDelete)
                        if inSelectedPresetID == idToDelete {
                            inSelectedPresetID = nil
                        }
                        if outSelectedPresetID == idToDelete {
                            outSelectedPresetID = nil
                        }
                        presetDialogRequest = nil
                    },
                    onCancel: {
                        presetDialogRequest = nil
                    }
                )
            }
        }
        .onAppear {
            if let initial = activeSelectedLayer {
                loadLayer(initial.layer, scope: initial.scope)
            } else {
                updatePanelTitle()
            }
            installPanelHandlers()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notification in
            guard let win = notification.object as? NSWindow,
                  win.identifier?.rawValue == CamSlammWindowID.layerTransitions else { return }
            installPanelHandlers()
            if !isDirty {
                if let current = activeSelectedLayer {
                    if snapshotLayer?.id != current.layer.id || snapshotScope != current.scope {
                        loadLayer(current.layer, scope: current.scope)
                    } else {
                        updatePanelTitle()
                    }
                } else {
                    updatePanelTitle()
                }
            } else {
                handleSelectionChange()
            }
        }
        .onChange(of: appState.selectedLayerID) { _, _ in
            handleSelectionChange()
        }
        .onChange(of: appState.selectedLayerScope) { _, _ in
            handleSelectionChange()
        }
        .onChange(of: lockedLayer?.name) { _, _ in
            updatePanelTitle()
        }
        .onChange(of: appState.undoRevision) { _, _ in
            if let current = lockedLayer {
                loadLayer(current, scope: snapshotScope)
            }
        }
    }

    private func applyEasing(_ newEasing: TransitionEasing, presetID: UUID?, phase: LayerTransitionPhase) {
        switch phase {
        case .in:
            inEasing = newEasing
            inSelectedPresetID = presetID
            if draftIn.effectKind != .none {
                draftIn = LayerTransition.make(
                    kind: draftIn.effectKind,
                    edge: inSlideEdge,
                    duration: inDuration,
                    easing: newEasing
                )
                markDirtyAndEmitLive()
                triggerPreview(phase: .in)
            }
        case .out:
            outEasing = newEasing
            outSelectedPresetID = presetID
            if draftOut.effectKind != .none {
                draftOut = LayerTransition.make(
                    kind: draftOut.effectKind,
                    edge: outSlideEdge,
                    duration: outDuration,
                    easing: newEasing
                )
                markDirtyAndEmitLive()
                triggerPreview(phase: .out)
            }
        }
    }

    private func openCurveEditor(for phase: LayerTransitionPhase) {
        let easing = (phase == .in) ? inEasing : outEasing
        let transition = (phase == .in) ? draftIn : draftOut
        let edge = (phase == .in) ? inSlideEdge : outSlideEdge
        let duration = (phase == .in) ? inDuration : outDuration
        curveEditorRequest = CurveEditorRequest(
            phase: phase,
            initialCurve: easing.controlPoints,
            effectKind: transition.effectKind == .none ? .slide : transition.effectKind,
            slideEdge: edge,
            duration: max(0.20, duration)
        )
    }

    private func loadCurveFromFile(for phase: LayerTransitionPhase) {
        let panel = NSOpenPanel()
        panel.title = "Load Transition Curve from File"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        var contentTypes: [UTType] = [.json, .plainText]
        if let customType = UTType(filenameExtension: TransitionCurvePresetFile.fileExtension) {
            contentTypes.insert(customType, at: 0)
        }
        panel.allowedContentTypes = contentTypes

        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let loaded = try appState.importTransitionCurveFile(from: url)
            lastImportedCurveName = loaded.name
            let matched = appState.transitionCurvePresets.first {
                $0.name.lowercased() == loaded.name.lowercased() && $0.curve.approximatelyEquals(loaded.curve)
            }
            applyEasing(.custom(loaded.curve), presetID: matched?.id, phase: phase)
        } catch {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Unable to Load Curve File"
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: "OK")
            alert.runModal()
        }
    }

    private func saveCurveToFile(for phase: LayerTransitionPhase) {
        let easing = (phase == .in) ? inEasing : outEasing
        let preset = activePreset(for: phase)
        let defaultName = preset?.name ?? (easing.isCustom ? "Custom Curve" : easing.displayName)
        let sanitized = defaultName
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let filenameBase = sanitized.isEmpty ? "CustomCurve" : sanitized

        let panel = NSSavePanel()
        panel.title = "Save Transition Curve to File"
        panel.nameFieldStringValue = "\(filenameBase).\(TransitionCurvePresetFile.fileExtension)"
        if let customType = UTType(filenameExtension: TransitionCurvePresetFile.fileExtension) {
            panel.allowedContentTypes = [customType]
        } else {
            panel.allowedContentTypes = [.json]
        }
        panel.canCreateDirectories = true

        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try appState.exportTransitionCurveFile(name: defaultName, curve: easing.controlPoints, to: url)
        } catch {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Unable to Save Curve File"
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: "OK")
            alert.runModal()
        }
    }

    private func curveMenuDisplayTitle(easing: TransitionEasing, activePreset: TransitionCurvePreset?) -> String {
        if let preset = activePreset {
            return preset.name
        }
        return easing.displayName
    }

    @ViewBuilder
    private func transitionSection(
        title: String,
        phase: LayerTransitionPhase,
        transition: LayerTransition,
        slideEdge: SlideEdge,
        duration: TimeInterval,
        easing: TransitionEasing,
        activePreset: TransitionCurvePreset?,
        previewStartTime: TimeInterval,
        isPlayingPreview: Binding<Bool>,
        onEffectChanged: @escaping (LayerTransitionEffectKind) -> Void,
        onSlideEdgeChanged: @escaping (SlideEdge) -> Void,
        onDurationChanged: @escaping (TimeInterval, Bool) -> Void,
        onEasingChanged: @escaping (TransitionEasing, UUID?) -> Void,
        onReplay: @escaping () -> Void
    ) -> some View {
        let effectKind = transition.effectKind
        let isEffectNone = (effectKind == .none)
        let menuTitle = curveMenuDisplayTitle(easing: easing, activePreset: activePreset)

        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(sectionSummaryBadge(transition: transition, phase: phase, activePreset: activePreset))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow {
                    Text("Effect:")
                        .font(.subheadline)
                        .frame(width: 112, alignment: .trailing)

                    HStack(spacing: 10) {
                        Picker("", selection: Binding(
                            get: { effectKind },
                            set: { onEffectChanged($0) }
                        )) {
                            ForEach(LayerTransitionEffectKind.allCases, id: \.self) { kind in
                                Text(kind.displayName).tag(kind)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 118)

                        Spacer(minLength: 4)

                        Text("Duration:")
                            .font(.subheadline)

                        LayerTransitionSecondsTextField(
                            value: duration,
                            isDisabled: isEffectNone,
                            onChange: onDurationChanged
                        )
                        .frame(width: 68, height: 22)

                        Text("sec")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if effectKind == .slide {
                    GridRow {
                        Text(phase == .in ? "Slide In From:" : "Slide Out To:")
                            .font(.subheadline)
                            .frame(width: 112, alignment: .trailing)

                        HStack(spacing: 6) {
                            ForEach(SlideEdge.allCases, id: \.self) { edge in
                                let isActive = (slideEdge == edge)
                                Button {
                                    onSlideEdgeChanged(edge)
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: edge.symbolName)
                                            .font(.caption.weight(.semibold))
                                        Text(edge.displayName)
                                            .font(.caption)
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(
                                        RoundedRectangle(cornerRadius: 6)
                                            .fill(isActive ? Color.accentColor : Color.secondary.opacity(0.14))
                                    )
                                    .foregroundStyle(isActive ? Color.white : Color.primary)
                                }
                                .buttonStyle(.plain)
                                .help(phase == .in ? "Slide In From \(edge.displayName)" : "Slide Out To \(edge.displayName)")
                            }
                        }
                    }
                }

                GridRow {
                    Text("Transition Curve:")
                        .font(.subheadline)
                        .frame(width: 112, alignment: .trailing)

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Menu {
                                // Built-in curves
                                ForEach(TransitionEasing.allCases, id: \.self) { builtIn in
                                    Button {
                                        onEasingChanged(builtIn, nil)
                                    } label: {
                                        HStack {
                                            Text(builtIn.displayName)
                                            if activePreset == nil && easing == builtIn {
                                                Image(systemName: "checkmark")
                                            }
                                        }
                                    }
                                }

                                // Custom curve entry when active and not bound to a named preset
                                if easing.isCustom && activePreset == nil {
                                    Divider()
                                    Button {
                                        onEasingChanged(easing, nil)
                                    } label: {
                                        HStack {
                                            Text(easing.displayName)
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }

                                // Saved Global Named Presets
                                if !appState.transitionCurvePresets.isEmpty {
                                    Divider()
                                    ForEach(appState.transitionCurvePresets) { preset in
                                        Button {
                                            onEasingChanged(.custom(preset.curve), preset.id)
                                        } label: {
                                            HStack {
                                                Text(preset.name)
                                                if activePreset?.id == preset.id {
                                                    Image(systemName: "checkmark")
                                                }
                                            }
                                        }
                                    }
                                }

                                Divider()

                                Button("Save Curve as Preset...") {
                                    let suggested = lastImportedCurveName ?? activePreset?.name ?? ""
                                    presetDialogRequest = CurvePresetDialogRequest(
                                        kind: .save(phase: phase, curve: easing.controlPoints, suggestedName: suggested)
                                    )
                                }

                                Button("Rename Curve...") {
                                    if let preset = activePreset {
                                        presetDialogRequest = CurvePresetDialogRequest(
                                            kind: .rename(phase: phase, preset: preset)
                                        )
                                    }
                                }
                                .disabled(activePreset == nil)

                                Button("Delete Curve Preset...") {
                                    presetDialogRequest = CurvePresetDialogRequest(
                                        kind: .delete(
                                            phase: phase,
                                            initialPresetID: activePreset?.id ?? appState.transitionCurvePresets.first?.id
                                        )
                                    )
                                }
                                .disabled(appState.transitionCurvePresets.isEmpty)

                                Divider()

                                Button("Load Curve from file...") {
                                    loadCurveFromFile(for: phase)
                                }

                                Button("Save Curve to file...") {
                                    saveCurveToFile(for: phase)
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    Text(menuTitle)
                                        .font(.subheadline)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Spacer(minLength: 4)
                                    Image(systemName: "chevron.up.chevron.down")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .frame(minWidth: 230, maxWidth: .infinity, alignment: .leading)
                                .background(
                                    RoundedRectangle(cornerRadius: 6)
                                        .fill(Color(nsColor: .controlBackgroundColor))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6)
                                        .strokeBorder(Color.secondary.opacity(0.35), lineWidth: 1)
                                )
                            }
                            .menuStyle(.borderlessButton)
                            .disabled(isEffectNone)
                            .opacity(isEffectNone ? 0.5 : 1.0)

                            Button {
                                openCurveEditor(for: phase)
                            } label: {
                                Image(systemName: "gearshape")
                                    .symbolRenderingMode(.monochrome)
                                    .font(.subheadline)
                                    .foregroundStyle(isEffectNone ? Color.secondary.opacity(0.4) : Color.primary)
                                    .frame(width: 24, height: 24)
                                    .background(
                                        RoundedRectangle(cornerRadius: 6)
                                            .fill(Color.secondary.opacity(0.12))
                                    )
                            }
                            .buttonStyle(.plain)
                            .disabled(isEffectNone)
                            .help("Edit Custom Cubic-Bezier Curve…")
                        }

                        if !isEffectNone {
                            Text(activePreset.map { "Preset \"\($0.name)\" • cubic-bezier(\($0.curve.formattedParameters))" } ?? easing.summaryDescription)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                }
            }

            LayerTransitionCarPreviewView(
                transition: transition,
                phase: phase,
                startTime: previewStartTime,
                isPlaying: isPlayingPreview,
                onReplay: onReplay
            )
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color.secondary.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color.secondary.opacity(0.18), lineWidth: 1)
        )
    }

    private func sectionSummaryBadge(
        transition: LayerTransition,
        phase: LayerTransitionPhase,
        activePreset: TransitionCurvePreset?
    ) -> String {
        guard transition.isActive else { return "None (Instant)" }
        let dur = LayerTransition.formatDuration(transition.effectiveDuration)
        let curveLabel = activePreset?.name ?? transition.easing.displayName
        switch transition.effectKind {
        case .none:
            return "None (Instant)"
        case .fade:
            return "Fade • \(dur)s • \(curveLabel)"
        case .slide:
            let dir = phase == .in ? "In From \(transition.slideEdge.displayName)" : "Out To \(transition.slideEdge.displayName)"
            return "Slide \(dir) • \(dur)s • \(curveLabel)"
        }
    }

    private func installPanelHandlers() {
        FloatingPanelManager.shared.setShouldCloseHandler(for: CamSlammWindowID.layerTransitions) {
            if isDirty {
                resolveUnappliedEditsForCurrentLayer()
            }
            return true
        }
        FloatingPanelManager.shared.setKeyDownHandler(for: CamSlammWindowID.layerTransitions) { event in
            // Let modal sheets handle their own Escape / Return shortcuts.
            if curveEditorRequest != nil || presetDialogRequest != nil {
                return false
            }
            let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if event.keyCode == 53 && flags.isEmpty {
                discardAndClose()
                return true
            }
            if (event.keyCode == 36 || event.keyCode == 76) && flags == .shift {
                applyAndClose()
                return true
            }
            if flags == .command && event.charactersIgnoringModifiers?.lowercased() == "r" {
                revertChanges()
                return true
            }
            return false
        }
    }

    private func handleSelectionChange() {
        // Sticky behavior: clearing selection keeps the current layer locked & editable.
        guard let next = activeSelectedLayer else { return }
        if snapshotLayer?.id == next.layer.id && snapshotScope == next.scope {
            return
        }
        guard FloatingPanelManager.shared.isPanelVisible(CamSlammWindowID.layerTransitions) else {
            if !isDirty {
                loadLayer(next.layer, scope: next.scope)
            }
            return
        }
        if isDirty {
            guard !isPromptingUnapplied else { return }
            isPromptingUnapplied = true
            // Defer modal alert to next main-actor turn so AppKit finishes any DragGesture / mouse-tracking event cleanly.
            Task { @MainActor in
                await Task.yield()
                resolveUnappliedEditsForCurrentLayer(alreadyClaimedPrompt: true)
                if let latestTarget = activeSelectedLayer {
                    loadLayer(latestTarget.layer, scope: latestTarget.scope)
                }
            }
        } else {
            loadLayer(next.layer, scope: next.scope)
        }
    }

    private func resolveUnappliedEditsForCurrentLayer(alreadyClaimedPrompt: Bool = false) {
        if !alreadyClaimedPrompt {
            guard !isPromptingUnapplied else { return }
            isPromptingUnapplied = true
        }
        defer { isPromptingUnapplied = false }
        guard snapshotLayer != nil else { return }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Unapplied Layer Transition Edits"
        alert.informativeText = "There are unapplied Layer Transition edits. Do you want to apply them?"
        alert.addButton(withTitle: "Apply")
        alert.addButton(withTitle: "Discard")
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            applyChanges()
        } else {
            revertChanges()
        }
    }

    private func loadLayer(_ layer: VideoLayer, scope: OverlayScope) {
        isLoadingLayer = true
        snapshotLayer = layer
        snapshotScope = scope
        baselineIn = layer.enterTransition
        baselineOut = layer.exitTransition
        draftIn = layer.enterTransition
        draftOut = layer.exitTransition
        syncSubControls(fromIn: layer.enterTransition, out: layer.exitTransition)
        isLoadingLayer = false
        updatePanelTitle()
        if draftIn.isActive {
            triggerPreview(phase: .in)
        } else {
            isPlayingInPreview = false
        }
        if draftOut.isActive {
            triggerPreview(phase: .out)
        } else {
            isPlayingOutPreview = false
        }
    }

    private func syncSubControls(fromIn enter: LayerTransition, out exit: LayerTransition) {
        if enter.effectKind == .slide {
            inSlideEdge = enter.slideEdge
        }
        inDuration = enter.isActive ? LayerTransition.clampDuration(enter.effectiveDuration) : LayerTransition.defaultDuration
        inEasing = enter.effectKind == .none ? .easeOut : enter.easing
        inSelectedPresetID = appState.matchingTransitionCurvePreset(for: inEasing)?.id

        if exit.effectKind == .slide {
            outSlideEdge = exit.slideEdge
        }
        outDuration = exit.isActive ? LayerTransition.clampDuration(exit.effectiveDuration) : LayerTransition.defaultDuration
        outEasing = exit.effectKind == .none ? .easeIn : exit.easing
        outSelectedPresetID = appState.matchingTransitionCurvePreset(for: outEasing)?.id
    }

    private func updatePanelTitle() {
        if let name = lockedLayer?.name ?? snapshotLayer?.name {
            FloatingPanelManager.shared.setPanelTitle("Layer Transitions for Layer \(name)", for: CamSlammWindowID.layerTransitions)
        } else {
            FloatingPanelManager.shared.setPanelTitle("Layer Transitions", for: CamSlammWindowID.layerTransitions)
        }
    }

    private func triggerPreview(phase: LayerTransitionPhase) {
        let now = Date().timeIntervalSinceReferenceDate
        switch phase {
        case .in:
            inPreviewStartTime = now
            isPlayingInPreview = draftIn.isActive
        case .out:
            outPreviewStartTime = now
            isPlayingOutPreview = draftOut.isActive
        }
    }

    private func applyChanges() {
        guard let snap = snapshotLayer else { return }
        let latest = appState.layer(withID: snap.id, scope: snapshotScope) ?? snap
        var restored = latest
        restored.enterTransition = baselineIn
        restored.exitTransition = baselineOut
        appState.updateLayer(restored, scope: snapshotScope, persist: false)
        appState.recordUndoSnapshot()

        var committed = latest
        committed.enterTransition = draftIn
        committed.exitTransition = draftOut
        appState.updateLayer(committed, scope: snapshotScope, persist: true)
        snapshotLayer = committed
        baselineIn = draftIn
        baselineOut = draftOut
    }

    private func applyAndClose() {
        applyChanges()
        FloatingPanelManager.shared.closePanel(id: CamSlammWindowID.layerTransitions)
    }

    private func discardAndClose() {
        revertChanges()
        FloatingPanelManager.shared.closePanel(id: CamSlammWindowID.layerTransitions)
    }

    private func revertChanges() {
        guard let snap = snapshotLayer else { return }
        isLoadingLayer = true
        draftIn = baselineIn
        draftOut = baselineOut
        syncSubControls(fromIn: baselineIn, out: baselineOut)
        isLoadingLayer = false

        let latest = appState.layer(withID: snap.id, scope: snapshotScope) ?? snap
        var restored = latest
        restored.enterTransition = baselineIn
        restored.exitTransition = baselineOut
        appState.updateLayer(restored, scope: snapshotScope, persist: true)
    }

    private func markDirtyAndEmitLive() {
        guard !isLoadingLayer, let snap = snapshotLayer else { return }
        let latest = appState.layer(withID: snap.id, scope: snapshotScope) ?? snap
        var updated = latest
        updated.enterTransition = draftIn
        updated.exitTransition = draftOut
        appState.updateLayer(updated, scope: snapshotScope, persist: false)
    }
}

// MARK: - Interactive Cubic-Bezier Curve Editor & Curve Preset Sheets

private struct BezierCoordinateTextField: NSViewRepresentable {
    let value: Double
    let isX: Bool
    let onChange: (Double, Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.delegate = context.coordinator
        field.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        field.alignment = .right
        field.bezelStyle = .roundedBezel
        field.isBordered = true
        field.lineBreakMode = .byClipping
        field.usesSingleLineMode = true
        field.stringValue = String(format: "%.2f", value)
        return field
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        context.coordinator.parent = self
        let formatted = String(format: "%.2f", value)
        if nsView.currentEditor() == nil {
            if nsView.stringValue != formatted {
                nsView.stringValue = formatted
            }
        } else if context.coordinator.didJustStepWithArrow,
                  let editor = nsView.currentEditor() {
            nsView.stringValue = formatted
            editor.string = formatted
            context.coordinator.didJustStepWithArrow = false
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: BezierCoordinateTextField
        var didJustStepWithArrow: Bool = false

        init(parent: BezierCoordinateTextField) {
            self.parent = parent
        }

        private func commitParsedValue(from raw: String, field: NSTextField) {
            if let parsed = CubicBezierCurve.parseCoordinate(raw, isX: parent.isX) {
                let formatted = String(format: "%.2f", parsed)
                field.stringValue = formatted
                parent.onChange(parsed, true)
            } else {
                field.stringValue = String(format: "%.2f", parent.value)
            }
        }

        private func step(up: Bool, shiftHeld: Bool, field: NSTextField) {
            let base = CubicBezierCurve.parseCoordinate(field.stringValue, isX: parent.isX) ?? parent.value
            let next = CubicBezierCurve.stepCoordinate(base, up: up, shiftHeld: shiftHeld, isX: parent.isX)
            let formatted = String(format: "%.2f", next)
            didJustStepWithArrow = true
            field.stringValue = formatted
            field.currentEditor()?.string = formatted
            parent.onChange(next, true)
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField,
                  let parsed = CubicBezierCurve.parseCoordinate(field.stringValue, isX: parent.isX) else { return }
            if abs(parsed - parent.value) > 0.0001 {
                parent.onChange(parsed, false)
            }
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            commitParsedValue(from: field.stringValue, field: field)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard let field = control as? NSTextField else { return false }
            let shiftHeld = NSEvent.modifierFlags.contains(.shift)
            switch commandSelector {
            case #selector(NSResponder.moveUp(_:)),
                 #selector(NSResponder.moveUpAndModifySelection(_:)):
                step(up: true, shiftHeld: shiftHeld, field: field)
                return true
            case #selector(NSResponder.moveDown(_:)),
                 #selector(NSResponder.moveDownAndModifySelection(_:)):
                step(up: false, shiftHeld: shiftHeld, field: field)
                return true
            case #selector(NSResponder.insertNewline(_:)):
                commitParsedValue(from: field.stringValue, field: field)
                return false
            default:
                return false
            }
        }
    }
}

/// Interactive 2D cubic-bezier graph with fixed endpoints `(0, 0)` / `(1, 1)` and 2 draggable handles
/// `P1 (A, B)` & `P2 (C, D)` supporting overshoot headroom (`y ∈ [-1.0, 2.0]`).
private struct CubicBezierGraphCanvas: View {
    @Binding var curve: CubicBezierCurve
    let onDragEnded: () -> Void

    @State private var activeHandle: Int? = nil

    private let minY: Double = CubicBezierCurve.minY // -1.0
    private let maxY: Double = CubicBezierCurve.maxY // +2.0
    private let paddingX: CGFloat = 28
    private let paddingY: CGFloat = 18

    private func screenPoint(x: Double, y: Double, in size: CGSize) -> CGPoint {
        let plotW = max(1, size.width - paddingX * 2)
        let plotH = max(1, size.height - paddingY * 2)
        let px = paddingX + CGFloat(x) * plotW
        let normalizedY = (y - minY) / (maxY - minY)
        let py = paddingY + CGFloat(1.0 - normalizedY) * plotH
        return CGPoint(x: px, y: py)
    }

    private func curveCoordinates(for location: CGPoint, in size: CGSize) -> (x: Double, y: Double) {
        let plotW = max(1, size.width - paddingX * 2)
        let plotH = max(1, size.height - paddingY * 2)
        let rawX = Double((location.x - paddingX) / plotW)
        let rawNormY = 1.0 - Double((location.y - paddingY) / plotH)
        let rawY = minY + rawNormY * (maxY - minY)
        return (
            CubicBezierCurve.clampX(CubicBezierCurve.roundHundredths(rawX)),
            CubicBezierCurve.clampY(CubicBezierCurve.roundHundredths(rawY))
        )
    }

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let p0 = screenPoint(x: 0, y: 0, in: size)
            let p1 = screenPoint(x: curve.x1, y: curve.y1, in: size)
            let p2 = screenPoint(x: curve.x2, y: curve.y2, in: size)
            let p3 = screenPoint(x: 1, y: 1, in: size)
            let unitTopLeft = screenPoint(x: 0, y: 1, in: size)
            let unitBottomRight = screenPoint(x: 1, y: 0, in: size)
            let unitRect = CGRect(
                x: unitTopLeft.x,
                y: unitTopLeft.y,
                width: max(0, unitBottomRight.x - unitTopLeft.x),
                height: max(0, unitBottomRight.y - unitTopLeft.y)
            )

            ZStack(alignment: .topLeading) {
                Color(red: 0.08, green: 0.09, blue: 0.12)

                // Shaded [0, 1] x [0, 1] normal range box (above = Overshoot, below = Anticipation)
                Rectangle()
                    .fill(Color.white.opacity(0.05))
                    .frame(width: unitRect.width, height: unitRect.height)
                    .position(x: unitRect.midX, y: unitRect.midY)

                // Grid lines & diagonal linear reference
                Path { path in
                    // Horizontal lines at y = 1.0 and y = 0.0
                    path.move(to: CGPoint(x: paddingX, y: unitTopLeft.y))
                    path.addLine(to: CGPoint(x: size.width - paddingX, y: unitTopLeft.y))
                    path.move(to: CGPoint(x: paddingX, y: unitBottomRight.y))
                    path.addLine(to: CGPoint(x: size.width - paddingX, y: unitBottomRight.y))
                    // Vertical lines at x = 0.0, 0.5, 1.0
                    for gx in [0.0, 0.5, 1.0] {
                        let topPt = screenPoint(x: gx, y: maxY, in: size)
                        let botPt = screenPoint(x: gx, y: minY, in: size)
                        path.move(to: topPt)
                        path.addLine(to: botPt)
                    }
                }
                .stroke(Color.white.opacity(0.16), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))

                // Linear diagonal reference
                Path { path in
                    path.move(to: p0)
                    path.addLine(to: p3)
                }
                .stroke(Color.white.opacity(0.14), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))

                // Zone captions
                Text("Overshoot (> 1.0)")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.38))
                    .position(x: paddingX + 52, y: (paddingY + unitTopLeft.y) * 0.5)

                Text("Anticipation (< 0.0)")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.38))
                    .position(x: paddingX + 58, y: (unitBottomRight.y + size.height - paddingY) * 0.5)

                // Handle tangent lines
                Path { path in
                    path.move(to: p0)
                    path.addLine(to: p1)
                }
                .stroke(Color.cyan.opacity(0.75), lineWidth: 1.5)

                Path { path in
                    path.move(to: p3)
                    path.addLine(to: p2)
                }
                .stroke(Color.orange.opacity(0.75), lineWidth: 1.5)

                // Sampled cubic-bezier curve
                Path { path in
                    let steps = 64
                    for i in 0...steps {
                        let u = Double(i) / Double(steps)
                        let pt = curve.samplePoint(at: u)
                        let sp = screenPoint(x: Double(pt.x), y: Double(pt.y), in: size)
                        if i == 0 {
                            path.move(to: sp)
                        } else {
                            path.addLine(to: sp)
                        }
                    }
                }
                .stroke(Color(red: 0.25, green: 0.65, blue: 1.0), style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))

                // Fixed endpoints (0, 0) & (1, 1)
                Circle()
                    .fill(Color.white)
                    .overlay(Circle().stroke(Color.black.opacity(0.6), lineWidth: 1.5))
                    .frame(width: 9, height: 9)
                    .position(p0)

                Circle()
                    .fill(Color.white)
                    .overlay(Circle().stroke(Color.black.opacity(0.6), lineWidth: 1.5))
                    .frame(width: 9, height: 9)
                    .position(p3)

                // Draggable Handle P1 (A, B)
                Circle()
                    .fill(Color.cyan)
                    .overlay(Circle().stroke(Color.white, lineWidth: activeHandle == 1 ? 2.5 : 1.5))
                    .frame(width: 14, height: 14)
                    .shadow(radius: 2)
                    .position(p1)

                // Draggable Handle P2 (C, D)
                Circle()
                    .fill(Color.orange)
                    .overlay(Circle().stroke(Color.white, lineWidth: activeHandle == 2 ? 2.5 : 1.5))
                    .frame(width: 14, height: 14)
                    .shadow(radius: 2)
                    .position(p2)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if activeHandle == nil {
                            let d1 = hypot(value.startLocation.x - p1.x, value.startLocation.y - p1.y)
                            let d2 = hypot(value.startLocation.x - p2.x, value.startLocation.y - p2.y)
                            activeHandle = (d1 <= d2) ? 1 : 2
                        }
                        let coords = curveCoordinates(for: value.location, in: size)
                        if activeHandle == 1 {
                            curve = CubicBezierCurve(x1: coords.x, y1: coords.y, x2: curve.x2, y2: curve.y2)
                        } else if activeHandle == 2 {
                            curve = CubicBezierCurve(x1: curve.x1, y1: curve.y1, x2: coords.x, y2: coords.y)
                        }
                    }
                    .onEnded { _ in
                        activeHandle = nil
                        onDragEnded()
                    }
            )
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.secondary.opacity(0.35), lineWidth: 1)
            )
        }
        .frame(height: 220)
    }
}

private struct CubicBezierCurveEditorSheet: View {
    let phase: LayerTransitionPhase
    let initialCurve: CubicBezierCurve
    let effectKind: LayerTransitionEffectKind
    let slideEdge: SlideEdge
    let duration: TimeInterval
    let onApply: (CubicBezierCurve) -> Void
    let onCancel: () -> Void

    @State private var draftCurve: CubicBezierCurve
    @State private var previewStartTime: TimeInterval = Date().timeIntervalSinceReferenceDate
    @State private var isPlayingPreview: Bool = true

    init(
        phase: LayerTransitionPhase,
        initialCurve: CubicBezierCurve,
        effectKind: LayerTransitionEffectKind,
        slideEdge: SlideEdge,
        duration: TimeInterval,
        onApply: @escaping (CubicBezierCurve) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.phase = phase
        self.initialCurve = initialCurve
        self.effectKind = effectKind
        self.slideEdge = slideEdge
        self.duration = duration
        self.onApply = onApply
        self.onCancel = onCancel
        self._draftCurve = State(initialValue: initialCurve)
    }

    private var previewTransition: LayerTransition {
        LayerTransition.make(
            kind: effectKind == .none ? .slide : effectKind,
            edge: slideEdge,
            duration: max(0.25, duration),
            easing: .custom(draftCurve)
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Custom Cubic-Bezier Curve")
                        .font(.headline)
                    Text("\(phase == .in ? "In Transition" : "Out Transition") • Custom - Cubic-Bezier (\(draftCurve.formattedParameters))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            // Quick starting curve seeds
            HStack(spacing: 6) {
                Text("Start from:")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ForEach(TransitionEasing.allCases, id: \.self) { preset in
                    Button(preset.displayName) {
                        draftCurve = preset.controlPoints
                        triggerPreview()
                    }
                    .controlSize(.mini)
                }
            }

            CubicBezierGraphCanvas(curve: $draftCurve) {
                triggerPreview()
            }

            // 4 Cubic-Bezier numeric control inputs (A, B, C, D)
            HStack(spacing: 12) {
                coordinateField(label: "A (x1)", color: Color.cyan, value: draftCurve.x1, isX: true) { newVal, replay in
                    draftCurve = CubicBezierCurve(x1: newVal, y1: draftCurve.y1, x2: draftCurve.x2, y2: draftCurve.y2)
                    if replay { triggerPreview() }
                }
                coordinateField(label: "B (y1)", color: Color.cyan, value: draftCurve.y1, isX: false) { newVal, replay in
                    draftCurve = CubicBezierCurve(x1: draftCurve.x1, y1: newVal, x2: draftCurve.x2, y2: draftCurve.y2)
                    if replay { triggerPreview() }
                }
                coordinateField(label: "C (x2)", color: Color.orange, value: draftCurve.x2, isX: true) { newVal, replay in
                    draftCurve = CubicBezierCurve(x1: draftCurve.x1, y1: draftCurve.y1, x2: newVal, y2: draftCurve.y2)
                    if replay { triggerPreview() }
                }
                coordinateField(label: "D (y2)", color: Color.orange, value: draftCurve.y2, isX: false) { newVal, replay in
                    draftCurve = CubicBezierCurve(x1: draftCurve.x1, y1: draftCurve.y1, x2: draftCurve.x2, y2: newVal)
                    if replay { triggerPreview() }
                }
            }

            Text("Drag P1 (cyan) & P2 (orange) handles or edit A–D (A/C: 0.00…1.00, B/D: -1.00…2.00 for overshoot). ↑/↓ ±0.01, ⇧↑/⇧↓ ±0.10.")
                .font(.caption2)
                .foregroundStyle(.secondary)

            LayerTransitionCarPreviewView(
                transition: previewTransition,
                phase: phase,
                startTime: previewStartTime,
                isPlaying: $isPlayingPreview,
                onReplay: { triggerPreview() }
            )

            Divider()

            HStack(spacing: 8) {
                Button("Reset") {
                    draftCurve = initialCurve
                    triggerPreview()
                }
                .disabled(draftCurve == initialCurve)

                Spacer()

                Button("Cancel") {
                    onCancel()
                }
                .keyboardShortcut(.cancelAction)

                Button("Apply") {
                    onApply(draftCurve)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 500)
        .onAppear {
            triggerPreview()
        }
    }

    @ViewBuilder
    private func coordinateField(
        label: String,
        color: Color,
        value: Double,
        isX: Bool,
        onChange: @escaping (Double, Bool) -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Circle()
                    .fill(color)
                    .frame(width: 7, height: 7)
                Text(label)
                    .font(.caption.weight(.medium))
            }
            BezierCoordinateTextField(value: value, isX: isX, onChange: onChange)
                .frame(height: 22)
        }
        .frame(maxWidth: .infinity)
    }

    private func triggerPreview() {
        previewStartTime = Date().timeIntervalSinceReferenceDate
        isPlayingPreview = true
    }
}

private struct CurvePresetNameSheet: View {
    let title: String
    let message: String
    let confirmLabel: String
    let onSubmit: (String) throws -> Void
    let onCancel: () -> Void

    @State private var nameText: String
    @State private var errorMessage: String?

    init(
        title: String,
        message: String,
        initialName: String,
        confirmLabel: String,
        onSubmit: @escaping (String) throws -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.title = title
        self.message = message
        self.confirmLabel = confirmLabel
        self.onSubmit = onSubmit
        self.onCancel = onCancel
        self._nameText = State(initialValue: initialName)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.headline)
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)

            TextField("Curve Preset Name", text: $nameText)
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    attemptSubmit()
                }

            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(Color.red)
            }

            HStack {
                Spacer()
                Button("Cancel") {
                    onCancel()
                }
                .keyboardShortcut(.cancelAction)
                Button(confirmLabel) {
                    attemptSubmit()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 360)
    }

    private func attemptSubmit() {
        do {
            try onSubmit(nameText)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct CurvePresetDeleteSheet: View {
    let presets: [TransitionCurvePreset]
    let onDelete: (UUID) -> Void
    let onCancel: () -> Void

    @State private var selectedID: UUID?

    init(
        presets: [TransitionCurvePreset],
        initialPresetID: UUID?,
        onDelete: @escaping (UUID) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.presets = presets
        self.onDelete = onDelete
        self.onCancel = onCancel
        self._selectedID = State(initialValue: initialPresetID ?? presets.first?.id)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Delete Curve Preset")
                .font(.headline)
            Text("Choose a global transition curve preset to delete. Existing layers using these coordinates will keep their custom curve values.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Picker("Preset", selection: $selectedID) {
                ForEach(presets) { preset in
                    Text("\(preset.name) (\(preset.curve.formattedParameters))").tag(Optional(preset.id))
                }
            }
            .labelsHidden()

            HStack {
                Spacer()
                Button("Cancel") {
                    onCancel()
                }
                .keyboardShortcut(.cancelAction)
                Button("Delete", role: .destructive) {
                    if let id = selectedID {
                        onDelete(id)
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(selectedID == nil)
            }
        }
        .padding(16)
        .frame(width: 380)
    }
}

// MARK: - Sticky Floating Layer Actions Settings Panel

public struct LayerActionsSettingsWindowView: View {
    @Bindable var appState: AppState

    @State private var snapshotLayer: VideoLayer?
    @State private var snapshotScope: OverlayScope = .scene
    @State private var baselineConfig: LayerActionConfig = LayerActionConfig()
    @State private var draftConfig: LayerActionConfig = LayerActionConfig()
    @State private var isLoadingLayer: Bool = false
    @State private var isPromptingUnapplied: Bool = false

    public init(appState: AppState) {
        self.appState = appState
    }

    private var lockedLayer: VideoLayer? {
        guard let snap = snapshotLayer else { return nil }
        return appState.layer(withID: snap.id, scope: snapshotScope)
    }

    private var activeSelectedLayer: (layer: VideoLayer, scope: OverlayScope)? {
        guard let id = appState.selectedLayerID,
              let layer = appState.layer(withID: id, scope: appState.selectedLayerScope) else {
            return nil
        }
        return (layer, appState.selectedLayerScope)
    }

    private var isDirty: Bool {
        draftConfig != baselineConfig
    }

    private var availableLayersInScene: [VideoLayer] {
        var result: [VideoLayer] = []
        var seen: Set<UUID> = []
        for layer in appState.editableScene.layers {
            if seen.insert(layer.id).inserted {
                result.append(layer)
            }
        }
        for layer in appState.activeProfile.globalLayers {
            if seen.insert(layer.id).inserted {
                result.append(layer)
            }
        }
        return result
    }

    private var otherScenesInProfile: [Scene] {
        appState.activeProfile.scenes.filter { $0.id != appState.editableScene.id }
    }

    private func isMissingTransition(for current: VideoLayer) -> Bool {
        switch draftConfig.eventTrigger {
        case .atEndOfInTransition:
            return !current.enterTransition.isActive
        case .atEndOfOutTransition:
            return !current.exitTransition.isActive
        default:
            return false
        }
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let current = lockedLayer {
                // Header
                HStack(spacing: 10) {
                    Image(systemName: "dock.arrow.down.rectangle")
                        .font(.title3)
                        .foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Layer Actions")
                            .font(.headline)
                        Text(current.name)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    if isDirty {
                        Text("Unapplied edits")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(Color.orange)
                    }
                }

                Divider()

                // Triggers Section
                VStack(alignment: .leading, spacing: 10) {
                    Toggle("When Object is Option-Clicked", isOn: Binding(
                        get: { draftConfig.triggerOnOptionClick },
                        set: { newValue in
                            draftConfig.triggerOnOptionClick = newValue
                            markDirtyAndEmitLive()
                        }
                    ))
                    .toggleStyle(.checkbox)

                    Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 10) {
                        GridRow {
                            Text("Perform action when:")
                                .font(.subheadline)
                                .frame(width: 136, alignment: .trailing)

                            let triggers = LayerActionEventTrigger.availableTriggers(
                                supportsPlaybackEnd: appState.supportsPlaybackEndTrigger(for: current)
                            )
                            Picker("", selection: Binding(
                                get: {
                                    triggers.contains(draftConfig.eventTrigger) ? draftConfig.eventTrigger : .none
                                },
                                set: { newTrigger in
                                    draftConfig.eventTrigger = newTrigger
                                    markDirtyAndEmitLive()
                                }
                            )) {
                                ForEach(triggers, id: \.self) { trigger in
                                    Text(trigger.displayName).tag(trigger)
                                }
                            }
                            .labelsHidden()
                            .frame(maxWidth: .infinity)
                        }
                    }

                    if isMissingTransition(for: current) {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(Color.orange)
                            Text("Transition missing.")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Color.primary)
                            Spacer()
                            Button("Set Transition…") {
                                FloatingPanelManager.shared.showPanel(id: CamSlammWindowID.layerTransitions, appState: appState)
                            }
                            .controlSize(.small)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(
                            RoundedRectangle(cornerRadius: 8)
                                .fill(Color.orange.opacity(0.16))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .strokeBorder(Color.orange.opacity(0.45), lineWidth: 1)
                        )
                    }
                }

                Divider()

                // Action Section
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 10) {
                    GridRow {
                        Text("Action to perform:")
                            .font(.subheadline)
                            .frame(width: 136, alignment: .trailing)

                        Picker("", selection: Binding(
                            get: { draftConfig.action.category },
                            set: { newCategory in
                                draftConfig.action = defaultAction(for: newCategory, currentLayer: current)
                                markDirtyAndEmitLive()
                            }
                        )) {
                            ForEach(LayerActionKindCategory.allCases, id: \.self) { category in
                                Text(category.displayName).tag(category)
                            }
                        }
                        .labelsHidden()
                        .frame(maxWidth: .infinity)
                    }

                    switch draftConfig.action {
                    case .optionClickLayer(let targetID):
                        GridRow {
                            Text("Target Layer:")
                                .font(.subheadline)
                                .frame(width: 136, alignment: .trailing)

                            let layers = availableLayersInScene
                            if layers.isEmpty {
                                Text("No layers in scene")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                Picker("", selection: Binding(
                                    get: { targetID },
                                    set: { newID in
                                        draftConfig.action = .optionClickLayer(targetLayerID: newID)
                                        markDirtyAndEmitLive()
                                    }
                                )) {
                                    ForEach(layers) { candidate in
                                        Text(candidate.name).tag(candidate.id)
                                    }
                                }
                                .labelsHidden()
                                .frame(maxWidth: .infinity)
                            }
                        }

                    case .hideLayer(let targetID):
                        GridRow {
                            Text("Target Layer:")
                                .font(.subheadline)
                                .frame(width: 136, alignment: .trailing)

                            let normalized: UUID? = (targetID == current.id) ? nil : targetID
                            let otherLayers = availableLayersInScene.filter { $0.id != current.id }
                            Picker("", selection: Binding<UUID?>(
                                get: { normalized },
                                set: { newID in
                                    draftConfig.action = .hideLayer(targetLayerID: newID)
                                    markDirtyAndEmitLive()
                                }
                            )) {
                                Text("This Layer - \(current.name)").tag(Optional<UUID>.none)
                                ForEach(otherLayers) { candidate in
                                    Text(candidate.name).tag(Optional(candidate.id))
                                }
                            }
                            .labelsHidden()
                            .frame(maxWidth: .infinity)
                        }

                    case .showLayer(let targetID):
                        GridRow {
                            Text("Target Layer:")
                                .font(.subheadline)
                                .frame(width: 136, alignment: .trailing)

                            let normalized: UUID? = (targetID == current.id) ? nil : targetID
                            let otherLayers = availableLayersInScene.filter { $0.id != current.id }
                            Picker("", selection: Binding<UUID?>(
                                get: { normalized },
                                set: { newID in
                                    draftConfig.action = .showLayer(targetLayerID: newID)
                                    markDirtyAndEmitLive()
                                }
                            )) {
                                Text("This Layer - \(current.name)").tag(Optional<UUID>.none)
                                ForEach(otherLayers) { candidate in
                                    Text(candidate.name).tag(Optional(candidate.id))
                                }
                            }
                            .labelsHidden()
                            .frame(maxWidth: .infinity)
                        }

                    case .goToScene(let targetSceneID):
                        GridRow {
                            Text("Target Scene:")
                                .font(.subheadline)
                                .frame(width: 136, alignment: .trailing)

                            let scenes = otherScenesInProfile
                            if scenes.isEmpty {
                                Text("No other scenes in this profile")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                Picker("", selection: Binding(
                                    get: {
                                        scenes.contains(where: { $0.id == targetSceneID })
                                            ? targetSceneID
                                            : (scenes.first?.id ?? targetSceneID)
                                    },
                                    set: { newSceneID in
                                        draftConfig.action = .goToScene(targetSceneID: newSceneID)
                                        markDirtyAndEmitLive()
                                    }
                                )) {
                                    ForEach(scenes) { scene in
                                        Text(scene.name).tag(scene.id)
                                    }
                                }
                                .labelsHidden()
                                .frame(maxWidth: .infinity)
                            }
                        }

                    case .none, .goToNextScene, .goToPreviousScene, .togglePauseRecording, .endRecording:
                        EmptyView()
                    }
                }

                Spacer(minLength: 4)

                Text("Option-click an object on the canvas to run its action without selecting it. Press ⌘. to stop all transitions, actions, and sound effects.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Divider()

                HStack(spacing: 8) {
                    Button("Revert ⌘R") {
                        revertChanges()
                    }
                    .disabled(!isDirty)

                    Spacer()

                    Button("Discard - esc") {
                        discardAndClose()
                    }

                    Button("Apply ⇧⏎") {
                        applyAndClose()
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "dock.arrow.down.rectangle")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text("No layer selected.")
                        .font(.headline)
                    Text("Select a layer in the Compositing panel to configure its Layer Actions.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(16)
        .frame(minWidth: 440, minHeight: 360)
        .onAppear {
            if let initial = activeSelectedLayer {
                loadLayer(initial.layer, scope: initial.scope)
            } else {
                updatePanelTitle()
            }
            installPanelHandlers()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notification in
            guard let win = notification.object as? NSWindow,
                  win.identifier?.rawValue == CamSlammWindowID.layerActions else { return }
            installPanelHandlers()
            if !isDirty {
                if let current = activeSelectedLayer {
                    if snapshotLayer?.id != current.layer.id || snapshotScope != current.scope {
                        loadLayer(current.layer, scope: current.scope)
                    } else {
                        updatePanelTitle()
                    }
                } else {
                    updatePanelTitle()
                }
            } else {
                handleSelectionChange()
            }
        }
        .onChange(of: appState.selectedLayerID) { _, _ in
            handleSelectionChange()
        }
        .onChange(of: appState.selectedLayerScope) { _, _ in
            handleSelectionChange()
        }
        .onChange(of: lockedLayer?.name) { _, _ in
            updatePanelTitle()
        }
        .onChange(of: appState.undoRevision) { _, _ in
            if let current = lockedLayer {
                loadLayer(current, scope: snapshotScope)
            }
        }
    }

    private func defaultAction(for category: LayerActionKindCategory, currentLayer: VideoLayer) -> LayerActionKind {
        switch category {
        case .none:
            return .none
        case .optionClickLayer:
            let firstOther = availableLayersInScene.first(where: { $0.id != currentLayer.id }) ?? currentLayer
            return .optionClickLayer(targetLayerID: firstOther.id)
        case .hideLayer:
            return .hideLayer(targetLayerID: nil)
        case .showLayer:
            return .showLayer(targetLayerID: nil)
        case .goToScene:
            let firstOtherSceneID = otherScenesInProfile.first?.id ?? UUID()
            return .goToScene(targetSceneID: firstOtherSceneID)
        case .goToNextScene:
            return .goToNextScene
        case .goToPreviousScene:
            return .goToPreviousScene
        case .togglePauseRecording:
            return .togglePauseRecording
        case .endRecording:
            return .endRecording
        }
    }

    private func installPanelHandlers() {
        FloatingPanelManager.shared.setShouldCloseHandler(for: CamSlammWindowID.layerActions) {
            if isDirty {
                resolveUnappliedEditsForCurrentLayer()
            }
            return true
        }
        FloatingPanelManager.shared.setKeyDownHandler(for: CamSlammWindowID.layerActions) { event in
            let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if event.keyCode == 53 && flags.isEmpty {
                discardAndClose()
                return true
            }
            if (event.keyCode == 36 || event.keyCode == 76) && flags == .shift {
                applyAndClose()
                return true
            }
            if flags == .command && event.charactersIgnoringModifiers?.lowercased() == "r" {
                revertChanges()
                return true
            }
            return false
        }
    }

    private func handleSelectionChange() {
        // Sticky behavior: clearing selection keeps the current layer locked & editable.
        guard let next = activeSelectedLayer else { return }
        if snapshotLayer?.id == next.layer.id && snapshotScope == next.scope {
            return
        }
        guard FloatingPanelManager.shared.isPanelVisible(CamSlammWindowID.layerActions) else {
            if !isDirty {
                loadLayer(next.layer, scope: next.scope)
            }
            return
        }
        if isDirty {
            guard !isPromptingUnapplied else { return }
            isPromptingUnapplied = true
            // Defer modal alert to next main-actor turn so AppKit finishes any DragGesture / mouse-tracking event cleanly.
            Task { @MainActor in
                await Task.yield()
                resolveUnappliedEditsForCurrentLayer(alreadyClaimedPrompt: true)
                if let latestTarget = activeSelectedLayer {
                    loadLayer(latestTarget.layer, scope: latestTarget.scope)
                }
            }
        } else {
            loadLayer(next.layer, scope: next.scope)
        }
    }

    private func resolveUnappliedEditsForCurrentLayer(alreadyClaimedPrompt: Bool = false) {
        if !alreadyClaimedPrompt {
            guard !isPromptingUnapplied else { return }
            isPromptingUnapplied = true
        }
        defer { isPromptingUnapplied = false }
        guard snapshotLayer != nil else { return }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Unapplied Layer Action Edits"
        alert.informativeText = "There are unapplied Layer Action edits. Do you want to apply them?"
        alert.addButton(withTitle: "Apply")
        alert.addButton(withTitle: "Discard")
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            applyChanges()
        } else {
            revertChanges()
        }
    }

    private func loadLayer(_ layer: VideoLayer, scope: OverlayScope) {
        isLoadingLayer = true
        snapshotLayer = layer
        snapshotScope = scope
        baselineConfig = layer.actionConfig
        draftConfig = layer.actionConfig
        isLoadingLayer = false
        updatePanelTitle()
    }

    private func updatePanelTitle() {
        if let name = lockedLayer?.name ?? snapshotLayer?.name {
            FloatingPanelManager.shared.setPanelTitle("Layer Actions for Layer \(name)", for: CamSlammWindowID.layerActions)
        } else {
            FloatingPanelManager.shared.setPanelTitle("Layer Actions", for: CamSlammWindowID.layerActions)
        }
    }

    private func applyChanges() {
        guard let snap = snapshotLayer else { return }
        let latest = appState.layer(withID: snap.id, scope: snapshotScope) ?? snap
        var restored = latest
        restored.actionConfig = baselineConfig
        appState.updateLayer(restored, scope: snapshotScope, persist: false)
        appState.recordUndoSnapshot()

        var committed = latest
        committed.actionConfig = draftConfig
        appState.updateLayer(committed, scope: snapshotScope, persist: true)
        snapshotLayer = committed
        baselineConfig = draftConfig
    }

    private func applyAndClose() {
        applyChanges()
        FloatingPanelManager.shared.closePanel(id: CamSlammWindowID.layerActions)
    }

    private func discardAndClose() {
        revertChanges()
        FloatingPanelManager.shared.closePanel(id: CamSlammWindowID.layerActions)
    }

    private func revertChanges() {
        guard let snap = snapshotLayer else { return }
        isLoadingLayer = true
        draftConfig = baselineConfig
        isLoadingLayer = false

        let latest = appState.layer(withID: snap.id, scope: snapshotScope) ?? snap
        var restored = latest
        restored.actionConfig = baselineConfig
        appState.updateLayer(restored, scope: snapshotScope, persist: true)
    }

    private func markDirtyAndEmitLive() {
        guard !isLoadingLayer, let snap = snapshotLayer else { return }
        let latest = appState.layer(withID: snap.id, scope: snapshotScope) ?? snap
        var updated = latest
        updated.actionConfig = draftConfig
        appState.updateLayer(updated, scope: snapshotScope, persist: false)
    }
}

// MARK: - Live Monitor Panel (Strictly Locked to Published / Live Feed)

public enum LiveMonitorPanelGeometry {
    public static let minWidth: CGFloat = 320
    public static let headerHeight: CGFloat = 32

    public static func constrainedContentSize(
        forProposedWidth width: CGFloat,
        outputAspect: CGFloat
    ) -> CGSize {
        let clampedW = max(minWidth, width.rounded())
        let safeAspect = max(0.2, outputAspect)
        let videoH = (clampedW / safeAspect).rounded()
        return CGSize(width: clampedW, height: videoH + headerHeight)
    }
}

public struct LiveMonitorWindowView: View {
    @Bindable var appState: AppState

    public init(appState: AppState) {
        self.appState = appState
    }

    private var feedStatusLabel: String {
        appState.presentation.isPreviewMode ? "Previewing" : "Published"
    }

    private var feedStatusIcon: String {
        appState.presentation.isPreviewMode ? "eye.fill" : "checkmark.circle.fill"
    }

    private var feedStatusColor: Color {
        appState.presentation.isPreviewMode ? Color.orange : Color.green
    }

    private var recordingStatusLabel: String {
        switch appState.recordingSnapshot.state {
        case .idle:
            return "Not Recording"
        case .recording:
            return "Recording"
        case .paused:
            return "Paused"
        case .finalizing:
            return "Saving..."
        }
    }

    private var recordingStatusIcon: String {
        switch appState.recordingSnapshot.state {
        case .idle:
            return "circle"
        case .recording:
            return "record.circle.fill"
        case .paused:
            return "pause.circle.fill"
        case .finalizing:
            return "arrow.triangle.2.circlepath"
        }
    }

    private var recordingStatusColor: Color {
        switch appState.recordingSnapshot.state {
        case .idle, .finalizing:
            return Color.secondary
        case .recording:
            return Color.red
        case .paused:
            return Color.orange
        }
    }

    public var body: some View {
        let outputPx = appState.effectiveOutputResolution.pixelSize
        let aspect = outputPx.width / max(1, outputPx.height)

        VStack(spacing: 0) {
            // Top status bar: Previewing / Published • Not Recording / Recording / Paused + Cue Preview audio checkbox
            HStack(spacing: 6) {
                HStack(spacing: 4) {
                    Image(systemName: feedStatusIcon)
                        .font(.caption)
                        .foregroundStyle(feedStatusColor)
                    Text(feedStatusLabel)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(feedStatusColor)
                }

                Text("•")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                HStack(spacing: 4) {
                    Image(systemName: recordingStatusIcon)
                        .font(.caption)
                        .foregroundStyle(recordingStatusColor)
                    Text(recordingStatusLabel)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(recordingStatusColor)
                }

                Spacer(minLength: 6)

                Toggle(isOn: Binding(
                    get: { appState.cuePreviewAudioToHeadphones },
                    set: { appState.setCuePreviewAudioToHeadphones($0) }
                )) {
                    Label("Cue Preview audio to headphones", systemImage: "headphones")
                        .font(.caption2)
                        .lineLimit(1)
                }
                .toggleStyle(.checkbox)
                .controlSize(.small)
                .help("Route staged Preview Mode audio to headphones only without affecting the recorded Live feed")
            }
            .padding(.horizontal, 10)
            .frame(height: LiveMonitorPanelGeometry.headerHeight)
            .background(.bar)

            Divider()

            // Strictly locked Published / Live recording feed (never shows staged Preview edits)
            ZStack {
                Color.black

                if !appState.hasLiveMonitorFrame {
                    if appState.presentation.liveScene.sourceMode == .blank {
                        Color(nsColor: TextLayerRenderer.parseHexColor(appState.presentation.liveScene.blankColorHex) ?? .black)
                    } else {
                        VStack(spacing: 6) {
                            Image(systemName: "tv")
                                .font(.title2)
                                .foregroundStyle(.secondary)
                            Text(appState.presentation.liveScene.name)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                LivePreviewLayerView(controller: appState.liveMonitorSurfaceController)
                    .opacity(appState.hasLiveMonitorFrame ? 1 : 0)
                    .allowsHitTesting(false)

                if let warningText = appState.liveAudioMuteWarningMessage {
                    VStack {
                        Spacer()
                        Button {
                            FloatingPanelManager.shared.showPanel(id: CamSlammWindowID.soundLevels, appState: appState)
                        } label: {
                            HStack(spacing: 6) {
                                Text(warningText)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(Color.yellow)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5)
                            .background(
                                Capsule()
                                    .fill(Color.black.opacity(0.84))
                                    .overlay(
                                        Capsule()
                                            .strokeBorder(Color.yellow.opacity(0.45), lineWidth: 1)
                                    )
                            )
                        }
                        .buttonStyle(.plain)
                        .help("Click to open Sound Levels Window")
                        .padding(.bottom, 10)
                    }
                }
            }
            .aspectRatio(aspect, contentMode: .fit)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)
        }
        .frame(minWidth: LiveMonitorPanelGeometry.minWidth)
        .onAppear {
            appState.setLiveMonitorActive(true)
        }
        .onDisappear {
            appState.setLiveMonitorActive(false)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notification in
            guard let win = notification.object as? NSWindow,
                  win.identifier?.rawValue == CamSlammWindowID.liveMonitor else { return }
            appState.setLiveMonitorActive(true)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { notification in
            guard let win = notification.object as? NSWindow,
                  win.identifier?.rawValue == CamSlammWindowID.liveMonitor else { return }
            appState.setLiveMonitorActive(false)
        }
    }
}



