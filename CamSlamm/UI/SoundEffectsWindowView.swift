import AppKit
import os
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Drag & Drop Helper for Sound Effects (Finder Audio Files/Folders + Internal 1-Level Folder Moves)

public enum SoundEffectsDropHelper {
    public nonisolated static let internalSoundPrefix = "camslamm-sfx:"
    public nonisolated static let supportedDropTypes: [UTType] = [.fileURL, .plainText]

    public nonisolated static func internalPayload(for soundID: UUID) -> String {
        "\(internalSoundPrefix)\(soundID.uuidString)"
    }

    public nonisolated static func parseInternalSoundID(from text: String) -> UUID? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(internalSoundPrefix) else { return nil }
        let raw = String(trimmed.dropFirst(internalSoundPrefix.count))
        return UUID(uuidString: raw)
    }

    @MainActor
    public static func handleDrop(
        providers: [NSItemProvider],
        onInternalSoundID: @escaping @MainActor (UUID) -> Void,
        onFinderURLs: @escaping @MainActor ([URL]) -> Void
    ) -> Bool {
        var matchedAny = false

        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
                matchedAny = true
                _ = provider.loadObject(ofClass: String.self) { text, _ in
                    if let text, let soundID = parseInternalSoundID(from: text) {
                        Task { @MainActor in
                            onInternalSoundID(soundID)
                        }
                    } else if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                        _ = provider.loadObject(ofClass: URL.self) { url, _ in
                            guard let url else { return }
                            Task { @MainActor in
                                onFinderURLs([url])
                            }
                        }
                    }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                matchedAny = true
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    Task { @MainActor in
                        onFinderURLs([url])
                    }
                }
            }
        }

        return matchedAny
    }
}

// MARK: - Sound Effects Floating Panel

private struct SoundOptionsSheetItem: Identifiable {
    let id: UUID
}

public struct SoundEffectsWindowView: View {
    @Bindable var appState: AppState

    @State private var optionsTarget: SoundOptionsSheetItem?
    @State private var isTopLevelDropTargeted: Bool = false
    @State private var targetedFolderID: UUID?

    @State private var renamingSoundID: UUID?
    @State private var renamingFolderID: UUID?
    @State private var renameDraftText: String = ""
    @State private var didCancelRename: Bool = false
    @FocusState private var isRenameFocused: Bool

    public init(appState: AppState) {
        self.appState = appState
    }

    private var searchQuery: String {
        appState.activeSoundEffectSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var topLevelSounds: [SoundEffectItem] {
        let folderIDs = Set(appState.activeProfile.soundEffectFolders.map(\.id))
        let items = appState.activeProfile.soundEffects.filter { item in
            guard let fid = item.folderID else { return true }
            return !folderIDs.contains(fid)
        }
        return filterSounds(items)
    }

    private func sounds(in folder: SoundEffectFolder) -> [SoundEffectItem] {
        let items = appState.activeProfile.soundEffects.filter { $0.folderID == folder.id }
        return filterSounds(items)
    }

    private func filterSounds(_ items: [SoundEffectItem]) -> [SoundEffectItem] {
        guard !searchQuery.isEmpty else { return items }
        return items.filter {
            $0.name.localizedCaseInsensitiveContains(searchQuery)
                || ($0.hotkey?.displayString.localizedCaseInsensitiveContains(searchQuery) ?? false)
        }
    }

    private var anySoundActive: Bool {
        appState.soundEffectsEngine.playbackStates.values.contains { $0.status != .stopped }
    }

    public var body: some View {
        VStack(spacing: 0) {
            // Search Bar
            HStack(spacing: 8) {
                TextField("Search Sound Effects...", text: $appState.activeSoundEffectSearchText)
                    .textFieldStyle(.roundedBorder)
            }
            .padding(10)

            Divider()

            // Main List (1-Level Folders + Top-Level Sounds)
            if appState.activeProfile.soundEffectFolders.isEmpty && appState.activeProfile.soundEffects.isEmpty {
                emptyDropView
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        // 1-Level Folders Section
                        if !appState.activeProfile.soundEffectFolders.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("FOLDERS")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 4)

                                ForEach(appState.activeProfile.soundEffectFolders) { folder in
                                    folderSectionView(folder: folder)
                                }
                            }
                        }

                        // Top-Level Sounds Section
                        topLevelSectionView
                    }
                    .padding(10)
                }
            }

            Divider()

            // Bottom Action Bar
            HStack(spacing: 8) {
                Button {
                    appState.addSoundEffectsFromPanel(intoFolderID: nil)
                } label: {
                    Label("Add Sound", systemImage: "waveform.badge.plus")
                }
                .help("Add Sound Effect Files from Finder")

                Button {
                    let created = appState.createSoundEffectFolder()
                    beginFolderRename(created)
                } label: {
                    Label("New Folder", systemImage: "folder.badge.plus")
                }
                .help("Create a 1-Level Sound Effects Folder")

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

                if anySoundActive {
                    Button {
                        for item in appState.activeProfile.soundEffects {
                            appState.soundEffectsEngine.stop(itemID: item.id, resetPosition: item.trimStartSeconds)
                        }
                    } label: {
                        Image(systemName: "stop.fill")
                    }
                    .help("Stop All Playing Sound Effects")
                }
            }
            .padding(8)
        }
        .frame(minWidth: 340, minHeight: 420)
        .onAppear {
            appState.refreshMediaLinkHealth()
        }
        .sheet(item: $optionsTarget) { target in
            if let liveItem = appState.activeProfile.soundEffects.first(where: { $0.id == target.id }) {
                SoundEffectOptionsSheet(
                    appState: appState,
                    item: liveItem,
                    onClose: {
                        optionsTarget = nil
                    }
                )
            }
        }
    }

    // MARK: - Empty Drop Placeholder

    private var emptyDropView: some View {
        VStack(spacing: 12) {
            Image(systemName: "speaker.wave.2.bubble")
                .font(.system(size: 34))
                .foregroundStyle(isTopLevelDropTargeted ? Color.accentColor : .secondary)
            Text("No Sound Effects Yet")
                .font(.headline)
            Text("Drag & drop audio files (MP3, WAV, AIFF, M4A, CAF) or a folder of sounds from Finder.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            HStack(spacing: 10) {
                Button("Add Sound Effects…") {
                    appState.addSoundEffectsFromPanel(intoFolderID: nil)
                }
                .buttonStyle(.borderedProminent)

                Button("New Folder") {
                    let created = appState.createSoundEffectFolder()
                    beginFolderRename(created)
                }
                .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(isTopLevelDropTargeted ? Color.accentColor.opacity(0.10) : Color.clear)
                .padding(8)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(
                    isTopLevelDropTargeted ? Color.accentColor : Color.primary.opacity(0.10),
                    style: StrokeStyle(lineWidth: isTopLevelDropTargeted ? 2 : 1, dash: [6, 4])
                )
                .padding(8)
        )
        .onDrop(of: SoundEffectsDropHelper.supportedDropTypes, isTargeted: $isTopLevelDropTargeted) { providers in
            SoundEffectsDropHelper.handleDrop(
                providers: providers,
                onInternalSoundID: { soundID in
                    appState.moveSoundEffect(id: soundID, toFolderID: nil)
                },
                onFinderURLs: { urls in
                    appState.addDroppedSoundEffectURLs(urls, intoFolderID: nil)
                }
            )
        }
    }

    // MARK: - 1-Level Folder View

    @ViewBuilder
    private func folderSectionView(folder: SoundEffectFolder) -> some View {
        let folderSounds = sounds(in: folder)
        let totalInFolder = appState.activeProfile.soundEffects.filter { $0.folderID == folder.id }.count
        let isDropTarget = targetedFolderID == folder.id
        let isRenamingThisFolder = renamingFolderID == folder.id
        let isExpanded = folder.isExpanded || !searchQuery.isEmpty

        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Button {
                    appState.toggleSoundEffectFolderExpanded(id: folder.id)
                } label: {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 14)
                }
                .buttonStyle(.plain)

                Image(systemName: isExpanded ? "folder.fill" : "folder")
                    .foregroundStyle(Color.accentColor)

                if isRenamingThisFolder {
                    TextField("Folder Name", text: $renameDraftText)
                        .textFieldStyle(.roundedBorder)
                        .font(.subheadline)
                        .focused($isRenameFocused)
                        .onSubmit {
                            commitFolderRename(folder)
                        }
                        .onExitCommand {
                            cancelRename()
                        }
                        .onKeyPress(.escape) {
                            cancelRename()
                            return .handled
                        }
                        .onChange(of: isRenameFocused) { _, focused in
                            if !focused && renamingFolderID == folder.id {
                                commitFolderRename(folder)
                            }
                        }
                } else {
                    Text(folder.name)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                }

                Spacer()

                Text("\(totalInFolder)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Color.secondary.opacity(0.15), in: Capsule())

                Button {
                    appState.addSoundEffectsFromPanel(intoFolderID: folder.id)
                } label: {
                    Image(systemName: "plus")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .help("Add Sounds to \"\(folder.name)\"")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(isDropTarget ? Color.accentColor.opacity(0.18) : Color(nsColor: .controlBackgroundColor).opacity(0.75))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(
                        isDropTarget ? Color.accentColor : Color.primary.opacity(0.08),
                        style: StrokeStyle(lineWidth: isDropTarget ? 1.5 : 1, dash: isDropTarget ? [5, 3] : [])
                    )
            )
            .contentShape(Rectangle())
            .onTapGesture {
                if !isRenamingThisFolder {
                    appState.toggleSoundEffectFolderExpanded(id: folder.id)
                }
            }
            .onDrag {
                let allFolderSounds = appState.activeProfile.soundEffects.filter { $0.folderID == folder.id }
                return FinderDragExportHelper.makeSoundFolderItemProvider(for: folder, sounds: allFolderSounds)
            } preview: {
                Label(folder.name, systemImage: "folder.fill")
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.regularMaterial, in: Capsule())
            }
            .contextMenu {
                Button("Add Sounds to Folder…") {
                    appState.addSoundEffectsFromPanel(intoFolderID: folder.id)
                }
                Button("Rename Folder...") {
                    beginFolderRename(folder)
                }
                Divider()
                Button("Delete Folder (Keep Sounds at Top Level)") {
                    appState.deleteSoundEffectFolder(id: folder.id, deleteContainedSounds: false)
                }
                Button("Delete Folder & Contained Sounds", role: .destructive) {
                    appState.deleteSoundEffectFolder(id: folder.id, deleteContainedSounds: true)
                }
            }

            if appState.mediaLinkHealth.missingSoundFolderIDs.contains(folder.id) {
                HStack(spacing: 8) {
                    Text("⚠️ Missing sound folder: \(folder.sourceFolderName ?? folder.name)")
                        .font(.caption)
                        .foregroundStyle(Color.orange)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("Locate Sound Folder...") {
                        appState.locateMissingSoundEffectFolder(id: folder.id)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.orange.opacity(0.12))
                )
            }

            if isExpanded {
                VStack(alignment: .leading, spacing: 4) {
                    if folderSounds.isEmpty {
                        Text(searchQuery.isEmpty ? "Drop audio files here" : "No matching sounds")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .padding(.leading, 24)
                            .padding(.vertical, 4)
                    } else {
                        ForEach(folderSounds) { item in
                            soundRowView(item: item)
                                .padding(.leading, 16)
                        }
                    }
                }
            }
        }
        .onDrop(
            of: SoundEffectsDropHelper.supportedDropTypes,
            isTargeted: Binding(
                get: { targetedFolderID == folder.id },
                set: { targeted in
                    if targeted {
                        targetedFolderID = folder.id
                    } else if targetedFolderID == folder.id {
                        targetedFolderID = nil
                    }
                }
            )
        ) { providers in
            SoundEffectsDropHelper.handleDrop(
                providers: providers,
                onInternalSoundID: { soundID in
                    appState.moveSoundEffect(id: soundID, toFolderID: folder.id)
                },
                onFinderURLs: { urls in
                    appState.addDroppedSoundEffectURLs(urls, intoFolderID: folder.id)
                }
            )
        }
    }

    // MARK: - Top-Level Sounds Section

    private var topLevelSectionView: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("TOP LEVEL SOUNDS")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)

            if topLevelSounds.isEmpty {
                Text(searchQuery.isEmpty ? "Drop audio files here for top-level access" : "No matching top-level sounds")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 10)
            } else {
                ForEach(topLevelSounds) { item in
                    soundRowView(item: item)
                }
            }
        }
        .padding(4)
        .frame(maxWidth: .infinity, minHeight: 60, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(isTopLevelDropTargeted ? Color.accentColor.opacity(0.10) : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(
                    isTopLevelDropTargeted ? Color.accentColor : Color.clear,
                    style: StrokeStyle(lineWidth: 1.5, dash: [5, 3])
                )
        )
        .onDrop(of: SoundEffectsDropHelper.supportedDropTypes, isTargeted: $isTopLevelDropTargeted) { providers in
            SoundEffectsDropHelper.handleDrop(
                providers: providers,
                onInternalSoundID: { soundID in
                    appState.moveSoundEffect(id: soundID, toFolderID: nil)
                },
                onFinderURLs: { urls in
                    appState.addDroppedSoundEffectURLs(urls, intoFolderID: nil)
                }
            )
        }
    }

    // MARK: - Individual Sound Row

    @ViewBuilder
    private func soundRowView(item: SoundEffectItem) -> some View {
        let snap = appState.soundEffectsEngine.snapshot(for: item)
        let isPlaying = snap.status == .playing
        let isPaused = snap.status == .paused
        let isRenamingThisSound = renamingSoundID == item.id
        let trimSpan = max(0.01, item.trimEndSeconds - item.trimStartSeconds)
        let progress = max(0.0, min(1.0, (snap.currentPositionSeconds - item.trimStartSeconds) / trimSpan))

        VStack(spacing: 4) {
            HStack(spacing: 8) {
                // Play / Pause button
                Button {
                    appState.soundEffectsEngine.togglePlayPause(for: item)
                } label: {
                    Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(isPlaying ? Color.white : Color.accentColor)
                        .frame(width: 26, height: 26)
                        .background(
                            Circle()
                                .fill(isPlaying ? Color.accentColor : Color.accentColor.opacity(0.15))
                        )
                }
                .buttonStyle(.plain)
                .help(isPlaying ? "Pause Sound" : (isPaused ? "Resume Sound" : "Play Sound"))

                if isPlaying || isPaused {
                    Button {
                        appState.soundEffectsEngine.stop(itemID: item.id, resetPosition: item.trimStartSeconds)
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Stop & Reset to Start Trim")
                }

                // Name + Metadata (Double-click opens Options panel)
                VStack(alignment: .leading, spacing: 2) {
                    if isRenamingThisSound {
                        TextField("Sound Name", text: $renameDraftText)
                            .textFieldStyle(.roundedBorder)
                            .font(.body)
                            .focused($isRenameFocused)
                            .onSubmit {
                                commitSoundRename(item)
                            }
                            .onExitCommand {
                                cancelRename()
                            }
                            .onKeyPress(.escape) {
                                cancelRename()
                                return .handled
                            }
                            .onChange(of: isRenameFocused) { _, focused in
                                if !focused && renamingSoundID == item.id {
                                    commitSoundRename(item)
                                }
                            }
                    } else {
                        Text(item.name)
                            .font(.body.weight(.medium))
                            .lineLimit(1)
                    }

                    HStack(spacing: 6) {
                        Text(SoundTimecodeFormatter.format(trimSpan))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Text("•")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                        Text("\(Int((item.volume * 100).rounded()))%")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(item.isMuted ? .tertiary : .secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    if !isRenamingThisSound {
                        optionsTarget = SoundOptionsSheetItem(id: item.id)
                    }
                }

                // User-assignable Hot-Key badge (click to open Options & assign)
                Button {
                    optionsTarget = SoundOptionsSheetItem(id: item.id)
                } label: {
                    Text(item.hotkey?.displayString ?? "Key")
                        .font(.caption2.monospaced().weight(.semibold))
                        .foregroundStyle(item.hotkey != nil ? Color.accentColor : .secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(
                            RoundedRectangle(cornerRadius: 5)
                                .fill(item.hotkey != nil ? Color.accentColor.opacity(0.16) : Color.secondary.opacity(0.12))
                        )
                }
                .buttonStyle(.plain)
                .help(item.hotkey != nil
                      ? "Hot Key: \(item.hotkey!.displayString) (Click to edit options)"
                      : "Assign Hot Key & Trim Options (Double-click row)")

                // Mute button
                Button {
                    appState.toggleSoundEffectMute(id: item.id)
                } label: {
                    Image(systemName: item.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .foregroundStyle(item.isMuted ? .red : .secondary)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help(item.isMuted ? "Unmute Sound" : "Mute Sound")
            }

            if isPlaying || isPaused {
                GeometryReader { barGeo in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.secondary.opacity(0.2))
                        Capsule()
                            .fill(isPaused ? Color.orange : Color.accentColor)
                            .frame(width: barGeo.size.width * progress)
                    }
                }
                .frame(height: 3)
            }

            if appState.mediaLinkHealth.missingSoundIDs.contains(item.id) {
                HStack(spacing: 8) {
                    Text("⚠️ Missing sound: \(item.expectedFileName)")
                        .font(.caption)
                        .foregroundStyle(Color.orange)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("Locate Sound...") {
                        appState.locateMissingSoundEffect(id: item.id)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(isPlaying
                      ? Color.accentColor.opacity(0.12)
                      : Color(nsColor: .controlBackgroundColor).opacity(0.6))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(
                    isPlaying ? Color.accentColor : Color.primary.opacity(0.07),
                    lineWidth: isPlaying ? 1.5 : 1
                )
        )
        .onDrag {
            FinderDragExportHelper.makeSoundItemProvider(for: item)
        } preview: {
            Label(item.name, systemImage: "waveform")
                .font(.caption.weight(.medium))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.regularMaterial, in: Capsule())
        }
        .contextMenu {
            Button("Sound Options…") {
                optionsTarget = SoundOptionsSheetItem(id: item.id)
            }
            Button(isPlaying ? "Pause" : "Play") {
                appState.soundEffectsEngine.togglePlayPause(for: item)
            }
            if isPlaying || isPaused {
                Button("Stop / Reset") {
                    appState.soundEffectsEngine.stop(itemID: item.id, resetPosition: item.trimStartSeconds)
                }
            }
            Button(item.isMuted ? "Unmute" : "Mute") {
                appState.toggleSoundEffectMute(id: item.id)
            }
            Divider()
            Button("Rename Sound...") {
                beginSoundRename(item)
            }
            Menu("Move to") {
                Button {
                    appState.moveSoundEffect(id: item.id, toFolderID: nil)
                } label: {
                    HStack {
                        Text("Top Level")
                        if item.folderID == nil {
                            Image(systemName: "checkmark")
                        }
                    }
                }
                if !appState.activeProfile.soundEffectFolders.isEmpty {
                    Divider()
                    ForEach(appState.activeProfile.soundEffectFolders) { folder in
                        Button {
                            appState.moveSoundEffect(id: item.id, toFolderID: folder.id)
                        } label: {
                            HStack {
                                Text(folder.name)
                                if item.folderID == folder.id {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
            }
            Divider()
            Button("Delete", role: .destructive) {
                appState.deleteSoundEffect(id: item.id)
            }
        }
    }

    // MARK: - Inline Rename Helpers

    private func beginSoundRename(_ item: SoundEffectItem) {
        didCancelRename = false
        renamingFolderID = nil
        renameDraftText = item.name
        renamingSoundID = item.id
        Task { @MainActor in
            isRenameFocused = true
        }
    }

    private func commitSoundRename(_ item: SoundEffectItem) {
        guard renamingSoundID == item.id else { return }
        renamingSoundID = nil
        isRenameFocused = false
        guard !didCancelRename else {
            didCancelRename = false
            return
        }
        appState.renameSoundEffect(id: item.id, newName: renameDraftText)
    }

    private func beginFolderRename(_ folder: SoundEffectFolder) {
        didCancelRename = false
        renamingSoundID = nil
        renameDraftText = folder.name
        renamingFolderID = folder.id
        Task { @MainActor in
            isRenameFocused = true
        }
    }

    private func commitFolderRename(_ folder: SoundEffectFolder) {
        guard renamingFolderID == folder.id else { return }
        renamingFolderID = nil
        isRenameFocused = false
        guard !didCancelRename else {
            didCancelRename = false
            return
        }
        appState.renameSoundEffectFolder(id: folder.id, newName: renameDraftText)
    }

    private func cancelRename() {
        didCancelRename = true
        renamingSoundID = nil
        renamingFolderID = nil
        isRenameFocused = false
    }
}

// MARK: - Double-Click Sound Effect Options Sheet

@MainActor
private final class HotkeyCaptureMonitor {
    private struct MonitorBox: @unchecked Sendable {
        var token: Any?
    }

    private nonisolated let box = OSAllocatedUnfairLock(initialState: MonitorBox())

    func start(
        onCaptured: @escaping @MainActor (SoundEffectHotkey) -> Void,
        onClear: @escaping @MainActor () -> Void,
        onCancel: @escaping @MainActor () -> Void
    ) {
        stop()
        let token = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 { // Escape cancels recording
                MainActor.assumeIsolated {
                    onCancel()
                }
                return nil
            }
            let mask = KeyboardShortcutMonitor.modifierMask(from: event.modifierFlags)
            if (event.keyCode == 51 || event.keyCode == 117) && mask == 0 {
                MainActor.assumeIsolated {
                    onClear()
                }
                return nil
            }
            if let hotkey = KeyboardShortcutMonitor.makeSoundHotkey(
                keyCode: event.keyCode,
                modifierFlags: event.modifierFlags,
                charactersIgnoringModifiers: event.charactersIgnoringModifiers
            ) {
                MainActor.assumeIsolated {
                    onCaptured(hotkey)
                }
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

private struct SoundEffectOptionsSheet: View {
    @Bindable var appState: AppState
    let item: SoundEffectItem
    let onClose: () -> Void

    @State private var nameText: String
    @State private var startTimeText: String
    @State private var stopTimeText: String
    @State private var volumePercentText: String
    @State private var isRecordingHotkey: Bool = false
    @State private var hotkeyCapture = HotkeyCaptureMonitor()

    @FocusState private var isStartFocused: Bool
    @FocusState private var isStopFocused: Bool
    @FocusState private var isVolumeFocused: Bool

    init(appState: AppState, item: SoundEffectItem, onClose: @escaping () -> Void) {
        self.appState = appState
        self.item = item
        self.onClose = onClose
        self._nameText = State(initialValue: item.name)
        self._startTimeText = State(initialValue: SoundTimecodeFormatter.format(item.trimStartSeconds))
        self._stopTimeText = State(initialValue: SoundTimecodeFormatter.format(item.trimEndSeconds))
        self._volumePercentText = State(initialValue: "\(Int((item.volume * 100.0).rounded()))")
    }

    private var snap: SoundEffectPlaybackSnapshot {
        appState.soundEffectsEngine.snapshot(for: item)
    }

    private var trimmedDuration: TimeInterval {
        max(0, item.trimEndSeconds - item.trimStartSeconds)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Header + Live Audition Play/Pause
            HStack(spacing: 12) {
                Image(systemName: "waveform.circle.fill")
                    .font(.title)
                    .foregroundStyle(Color.accentColor)

                VStack(alignment: .leading, spacing: 2) {
                    TextField("Sound Effect Name", text: $nameText)
                        .textFieldStyle(.roundedBorder)
                        .font(.headline)
                        .onSubmit {
                            appState.renameSoundEffect(id: item.id, newName: nameText)
                        }
                    Text("File Duration: \(SoundTimecodeFormatter.format(item.durationSeconds))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button {
                    appState.soundEffectsEngine.togglePlayPause(for: item)
                } label: {
                    Label(
                        snap.status == .playing ? "Pause" : (snap.status == .paused ? "Resume" : "Preview"),
                        systemImage: snap.status == .playing ? "pause.fill" : "play.fill"
                    )
                }
                .buttonStyle(.borderedProminent)
            }

            Divider()

            // 1. Trimming Section (Double-ended slider + HH:MM:SS.mm Start & Stop boxes)
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Trimming")
                        .font(.subheadline.bold())
                    Spacer()
                    Text("Length: \(SoundTimecodeFormatter.format(trimmedDuration))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Button("Reset Trim") {
                        applyTrim(start: 0, end: item.durationSeconds, editingStart: true, recordUndo: true)
                    }
                    .controlSize(.small)
                    .disabled(item.trimStartSeconds <= 0.001 && abs(item.trimEndSeconds - item.durationSeconds) <= 0.001)
                }

                DoubleEndedTrimSlider(
                    startSeconds: item.trimStartSeconds,
                    endSeconds: item.trimEndSeconds,
                    durationSeconds: item.durationSeconds,
                    playheadSeconds: snap.status == .stopped ? nil : snap.currentPositionSeconds,
                    onChange: { newStart, newEnd, editingStart in
                        applyTrim(start: newStart, end: newEnd, editingStart: editingStart, recordUndo: false)
                    },
                    onCommit: {
                        appState.recordUndoSnapshot()
                    }
                )
                .frame(height: 30)

                HStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Start (HH:MM:SS.mm)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("00:00:00.00", text: $startTimeText)
                            .textFieldStyle(.roundedBorder)
                            .font(.body.monospacedDigit())
                            .focused($isStartFocused)
                            .onSubmit {
                                commitStartTimeText()
                            }
                            .onChange(of: isStartFocused) { _, focused in
                                if !focused {
                                    commitStartTimeText()
                                }
                            }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Stop (HH:MM:SS.mm)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("00:00:00.00", text: $stopTimeText)
                            .textFieldStyle(.roundedBorder)
                            .font(.body.monospacedDigit())
                            .focused($isStopFocused)
                            .onSubmit {
                                commitStopTimeText()
                            }
                            .onChange(of: isStopFocused) { _, focused in
                                if !focused {
                                    commitStopTimeText()
                                }
                            }
                    }
                }
            }

            Divider()

            // 2. Sound Level (0% to 100%) & 3. Mute Checkbox
            VStack(alignment: .leading, spacing: 10) {
                Text("Audio Output")
                    .font(.subheadline.bold())

                HStack(spacing: 10) {
                    Text("Sound Level")
                        .font(.caption)
                        .frame(width: 80, alignment: .leading)

                    Slider(
                        value: Binding(
                            get: { Double(item.volume * 100.0) },
                            set: { newPercent in
                                var copy = item
                                copy.volume = Float(newPercent / 100.0)
                                appState.updateSoundEffect(copy, recordUndo: false)
                                volumePercentText = "\(Int(newPercent.rounded()))"
                            }
                        ),
                        in: 0...100
                    )

                    HStack(spacing: 2) {
                        TextField("100", text: $volumePercentText)
                            .textFieldStyle(.roundedBorder)
                            .font(.caption.monospacedDigit())
                            .multilineTextAlignment(.trailing)
                            .frame(width: 48)
                            .focused($isVolumeFocused)
                            .onSubmit {
                                commitVolumePercentText()
                            }
                            .onChange(of: isVolumeFocused) { _, focused in
                                if !focused {
                                    commitVolumePercentText()
                                }
                            }
                            .onKeyPress(keys: [.upArrow, .downArrow]) { keyPress in
                                let dir = keyPress.key == .upArrow ? 1 : -1
                                let next = NumericStepperMath.steppedValue(
                                    current: Double(item.volume * 100.0),
                                    direction: dir,
                                    shiftPressed: keyPress.modifiers.contains(.shift),
                                    range: 0...100
                                )
                                var copy = item
                                copy.volume = Float(next / 100.0)
                                appState.updateSoundEffect(copy, recordUndo: true)
                                volumePercentText = "\(Int(next.rounded()))"
                                return .handled
                            }
                        Text("%")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                Toggle(
                    "Mute Sound Effect",
                    isOn: Binding(
                        get: { item.isMuted },
                        set: { muted in
                            var copy = item
                            copy.isMuted = muted
                            appState.updateSoundEffect(copy, recordUndo: true)
                        }
                    )
                )
                .toggleStyle(.checkbox)
            }

            Divider()

            // 4. Display and Set Hot Key
            VStack(alignment: .leading, spacing: 8) {
                Text("Hot Key")
                    .font(.subheadline.bold())

                HStack(spacing: 10) {
                    Text(isRecordingHotkey
                         ? "Press Shortcut… (Esc to Cancel)"
                         : (item.hotkey?.displayString ?? "None Assigned"))
                        .font(.system(.body, design: .monospaced).weight(.semibold))
                        .foregroundStyle(isRecordingHotkey
                                         ? Color.orange
                                         : (item.hotkey != nil ? Color.accentColor : .secondary))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .frame(minWidth: 150)
                        .background(
                            RoundedRectangle(cornerRadius: 7)
                                .fill(isRecordingHotkey
                                      ? Color.orange.opacity(0.14)
                                      : Color(nsColor: .controlBackgroundColor))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7)
                                .strokeBorder(
                                    isRecordingHotkey ? Color.orange : Color.primary.opacity(0.14),
                                    lineWidth: isRecordingHotkey ? 1.5 : 1
                                )
                        )

                    Button(isRecordingHotkey ? "Cancel" : "Set Hot Key…") {
                        if isRecordingHotkey {
                            stopHotkeyCapture()
                        } else {
                            startHotkeyCapture()
                        }
                    }
                    .buttonStyle(.bordered)

                    if item.hotkey != nil && !isRecordingHotkey {
                        Button("Clear") {
                            appState.setSoundEffectHotkey(id: item.id, hotkey: nil)
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                    }

                    Spacer()
                }
            }

            Spacer(minLength: 4)

            Divider()

            // Footer
            HStack {
                Spacer()
                Button("Done") {
                    commitPendingEdits()
                    stopHotkeyCapture()
                    onClose()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(18)
        .frame(minWidth: 460, idealWidth: 500, minHeight: 410)
        .onChange(of: item.trimStartSeconds) { _, newStart in
            if !isStartFocused {
                startTimeText = SoundTimecodeFormatter.format(newStart)
            }
        }
        .onChange(of: item.trimEndSeconds) { _, newEnd in
            if !isStopFocused {
                stopTimeText = SoundTimecodeFormatter.format(newEnd)
            }
        }
        .onDisappear {
            stopHotkeyCapture()
        }
    }

    // MARK: - Trim & Input Helpers

    private func applyTrim(start: TimeInterval, end: TimeInterval, editingStart: Bool, recordUndo: Bool) {
        let clamped = SoundTimecodeFormatter.clampTrimRange(
            start: start,
            end: end,
            duration: item.durationSeconds,
            editingStart: editingStart
        )
        var copy = item
        copy.trimStartSeconds = clamped.start
        copy.trimEndSeconds = clamped.end
        appState.updateSoundEffect(copy, recordUndo: recordUndo)
        if !isStartFocused {
            startTimeText = SoundTimecodeFormatter.format(clamped.start)
        }
        if !isStopFocused {
            stopTimeText = SoundTimecodeFormatter.format(clamped.end)
        }
    }

    private func commitStartTimeText() {
        if let parsed = SoundTimecodeFormatter.parse(startTimeText) {
            applyTrim(start: parsed, end: item.trimEndSeconds, editingStart: true, recordUndo: true)
        }
        startTimeText = SoundTimecodeFormatter.format(item.trimStartSeconds)
    }

    private func commitStopTimeText() {
        if let parsed = SoundTimecodeFormatter.parse(stopTimeText) {
            applyTrim(start: item.trimStartSeconds, end: parsed, editingStart: false, recordUndo: true)
        }
        stopTimeText = SoundTimecodeFormatter.format(item.trimEndSeconds)
    }

    private func commitVolumePercentText() {
        let cleaned = volumePercentText.trimmingCharacters(in: .whitespacesAndNewlines)
        if let parsed = Double(cleaned) {
            let clamped = min(100.0, max(0.0, parsed))
            var copy = item
            copy.volume = Float(clamped / 100.0)
            appState.updateSoundEffect(copy, recordUndo: true)
            volumePercentText = "\(Int(clamped.rounded()))"
        } else {
            volumePercentText = "\(Int((item.volume * 100.0).rounded()))"
        }
    }

    private func commitPendingEdits() {
        appState.renameSoundEffect(id: item.id, newName: nameText)
        commitStartTimeText()
        commitStopTimeText()
        commitVolumePercentText()
    }

    private func startHotkeyCapture() {
        isRecordingHotkey = true
        appState.hotkeyMonitor.isCapturingCustomHotkey = true
        hotkeyCapture.start(
            onCaptured: { captured in
                appState.setSoundEffectHotkey(id: item.id, hotkey: captured)
                stopHotkeyCapture()
            },
            onClear: {
                appState.setSoundEffectHotkey(id: item.id, hotkey: nil)
                stopHotkeyCapture()
            },
            onCancel: {
                stopHotkeyCapture()
            }
        )
    }

    private func stopHotkeyCapture() {
        hotkeyCapture.stop()
        isRecordingHotkey = false
        appState.hotkeyMonitor.isCapturingCustomHotkey = false
    }
}

// MARK: - Double-Ended Range Slider for Start & Stop Trimming

private struct DoubleEndedTrimSlider: View {
    let startSeconds: TimeInterval
    let endSeconds: TimeInterval
    let durationSeconds: TimeInterval
    let playheadSeconds: TimeInterval?
    let onChange: (_ start: TimeInterval, _ end: TimeInterval, _ editingStart: Bool) -> Void
    let onCommit: () -> Void

    @State private var didBeginStartDrag: Bool = false
    @State private var didBeginEndDrag: Bool = false

    private let thumbDiameter: CGFloat = 16

    var body: some View {
        GeometryReader { geo in
            let safeDuration = max(0.05, durationSeconds)
            let usableWidth = max(1, geo.size.width - thumbDiameter)
            let startFrac = CGFloat(max(0, min(1, startSeconds / safeDuration)))
            let endFrac = CGFloat(max(0, min(1, endSeconds / safeDuration)))
            let startX = thumbDiameter * 0.5 + startFrac * usableWidth
            let endX = thumbDiameter * 0.5 + endFrac * usableWidth
            let midY = geo.size.height * 0.5

            ZStack(alignment: .leading) {
                // Full duration background track
                Capsule()
                    .fill(Color.secondary.opacity(0.22))
                    .frame(height: 6)
                    .padding(.horizontal, thumbDiameter * 0.5)

                // Active trimmed range fill
                Capsule()
                    .fill(Color.accentColor)
                    .frame(width: max(4, endX - startX), height: 6)
                    .offset(x: startX)

                // Live playhead tick while previewing
                if let playheadSeconds {
                    let playFrac = CGFloat(max(0, min(1, playheadSeconds / safeDuration)))
                    let playX = thumbDiameter * 0.5 + playFrac * usableWidth
                    RoundedRectangle(cornerRadius: 1)
                        .fill(Color.white)
                        .frame(width: 2, height: 18)
                        .shadow(radius: 1)
                        .position(x: playX, y: midY)
                }

                // Start handle (left)
                ZStack {
                    Color.clear
                        .frame(width: 24, height: 24)
                        .contentShape(Circle())
                    Circle()
                        .fill(Color.white)
                        .frame(width: thumbDiameter, height: thumbDiameter)
                        .overlay(Circle().stroke(Color.accentColor, lineWidth: 2.5))
                        .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
                }
                .gesture(
                    DragGesture(minimumDistance: 0, coordinateSpace: .named("trimTrack"))
                        .onChanged { value in
                            if !didBeginStartDrag {
                                didBeginStartDrag = true
                                onCommit()
                            }
                            let clampedX = max(0, min(usableWidth, value.location.x - thumbDiameter * 0.5))
                            let candidateSeconds = TimeInterval(clampedX / usableWidth) * safeDuration
                            onChange(candidateSeconds, endSeconds, true)
                        }
                        .onEnded { _ in
                            didBeginStartDrag = false
                        }
                )
                .help("Trim Start: \(SoundTimecodeFormatter.format(startSeconds))")
                .position(x: startX, y: midY)
                .zIndex(startFrac > 0.85 ? 3 : 2)

                // Stop handle (right)
                ZStack {
                    Color.clear
                        .frame(width: 24, height: 24)
                        .contentShape(Circle())
                    Circle()
                        .fill(Color.white)
                        .frame(width: thumbDiameter, height: thumbDiameter)
                        .overlay(Circle().stroke(Color.accentColor, lineWidth: 2.5))
                        .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
                }
                .gesture(
                    DragGesture(minimumDistance: 0, coordinateSpace: .named("trimTrack"))
                        .onChanged { value in
                            if !didBeginEndDrag {
                                didBeginEndDrag = true
                                onCommit()
                            }
                            let clampedX = max(0, min(usableWidth, value.location.x - thumbDiameter * 0.5))
                            let candidateSeconds = TimeInterval(clampedX / usableWidth) * safeDuration
                            onChange(startSeconds, candidateSeconds, false)
                        }
                        .onEnded { _ in
                            didBeginEndDrag = false
                        }
                )
                .help("Trim Stop: \(SoundTimecodeFormatter.format(endSeconds))")
                .position(x: endX, y: midY)
                .zIndex(2)
            }
            .coordinateSpace(name: "trimTrack")
        }
    }
}
